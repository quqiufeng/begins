#!/usr/bin/env luajit
-- 微信新消息检测（LuaJIT + FFI 版，零 Python）—— 只认数据库页内容变化，
-- 不靠 OCR、不靠截图、不靠 D-Bus 通知（微信 4.x 根本不发 Notifications）。
--
-- 判据(经实测标定)：
--   message_0.* 在【空闲 95 秒零事件】，biz_message_0.* / session.* 每 10 秒就
--   有后台刷写噪声 -> 只盯 message 目录下的 message_0 和 message_fts。
--
--   再进一步，只盯两个 -wal，不盯主 .db：新消息先落 WAL，约 10 秒后 checkpoint
--   把同样那些页拷进主 .db —— 主库 body 是真变了，同一条消息被数两次。
--
--   WAL checkpoint 还会重写 32 字节文件头(seq/salt 变，帧页没换)，这不是新消息，
--   因此比较【跳过 32 字节头之后的整段 body 的 md5】，body 变了才算。
--
-- 依赖：libc（inotify/poll/socket）、libcrypto.so.3（MD5）。

local ffi = require("ffi")
local bit = require("bit")
local C = ffi.C

ffi.cdef[[
typedef unsigned long size_t;
typedef long ssize_t;
typedef unsigned int uint32_t;
typedef unsigned short sa_family_t;

int      inotify_init1(int flags);
int      inotify_add_watch(int fd, const char *pathname, uint32_t mask);
ssize_t  read(int fd, void *buf, size_t count);
long     lseek(int fd, long offset, int whence);
int      open(const char *pathname, int flags, ...);
int      close(int fd);
int      poll(void *fds, unsigned long nfds, int timeout);
int      socket(int domain, int type, int protocol);
int      connect(int fd, const void *addr, unsigned int addrlen);
ssize_t  send(int fd, const void *buf, size_t len, int flags);
ssize_t  recv(int fd, void *buf, size_t len, int flags);
int      setsockopt(int fd, int level, int optname, const void *optval, unsigned int optlen);

struct pollfd { int fd; short events; short revents; };
struct timeval { long tv_sec; long tv_usec; };
int      gettimeofday(struct timeval *tv, void *tz);
struct sockaddr_un { sa_family_t sun_family; char sun_path[108]; };

unsigned char *MD5(const unsigned char *d, size_t n, unsigned char *md);

int      mkdir(const char *pathname, unsigned int mode);
typedef struct __dirstream DIR;
struct dirent {
  unsigned long d_ino;
  long          d_off;
  unsigned short d_reclen;
  unsigned char  d_type;
  char           d_name[256];
};
DIR           *opendir(const char *name);
struct dirent *readdir(DIR *dirp);
int            closedir(DIR *dirp);
]]

local crypto = ffi.load("libcrypto.so.3")

-- ── 常量 ──────────────────────────────────────────────────────────────────
local env = os.getenv

-- 微信库根目录：4.x 在 $HOME/xwechat_files/<wxid>/db_storage/message，
-- 但「哪个用户跑微信、wxid 叫啥」各机器不同（123 是 root，125 是 box），
-- 所以不写死路径：开机扫一遍，扫不到就每 30 秒重扫（微信没登录过时目录根本不存在）。
local HOME   = env("HOME") or "/root"
local WX_ROOT = env("WX_ROOT") or (HOME .. "/xwechat_files")
-- 4.x 有时把库挪进 ~/.xwechat/xwechat_files（125 实测顶层目录只建 all_users），
-- 两个根都扫，哪个有库认哪个
local WX_ROOTS = { WX_ROOT }
do
  local alt = HOME .. "/.xwechat/xwechat_files"
  if alt ~= WX_ROOT then WX_ROOTS[#WX_ROOTS + 1] = alt end
end
local WAL_NAMES = { "message_0.db-wal", "message_fts.db-wal" }
-- 只盯 -wal：主 .db 只在 checkpoint 时变，盯它等于同一条消息数两次

local LOG    = env("WX_LOG")    or "/tmp/wx-detect.log"

-- 状态/事件默认写 /run（root 跑时），但 /run 对 box 用户只读 -> 退到 ~/.cache。
-- 四条路径都能用环境变量覆盖。绝不能拿真 WAL 做 body 变化的实验（写它 = 损坏库）。
local function writable(d)
  local p = d .. "/.wx-detect.probe"
  local f = io.open(p, "w")
  if f then f:close() os.remove(p) return true end
  return false
end
local RUNDIR = writable("/run") and "/run" or
  ((function()
      C.mkdir(HOME .. "/.cache", 493)                 -- 0755
      return HOME .. "/.cache"
    end)())
local STATE  = env("WX_STATE")  or (RUNDIR .. "/wx-detect.state")
local EVENTS = env("WX_EVENTS") or (RUNDIR .. "/wx-newmsg.jsonl")
local VFD    = env("WX_VFD")    or "/run/x98h-vfd.sock"
local REDISCOVER = tonumber(env("WX_RESCAN")) or 30  -- 找库/换库的重扫周期(秒)

local EXTRA = env("WX_EXTRA")           -- 自测用：逗号分隔的额外监听文件

local O_RDONLY    = 0
local O_NONBLOCK  = 0x800
local O_NOATIME   = 0x40000          -- aarch64/x86_64 同值
local SEEK_SET, SEEK_END = 0, 2

local IN_MODIFY, IN_CLOSE_WRITE = 0x2, 0x8
local IN_IGNORED, IN_DELETE_SELF, IN_MOVE_SELF = 0x8000, 0x400, 0x800
-- 绝不带 IN_ATTRIB(0x4)：读文件会改 atime，会把我们自己的读当成事件自激
local WATCH_MASK    = IN_MODIFY + IN_CLOSE_WRITE
local ADD_MASK      = WATCH_MASK + IN_IGNORED + IN_DELETE_SELF + IN_MOVE_SELF

local POLLIN = 0x1
local BAND = bit.band
local AF_UNIX, SOCK_STREAM = 1, 1
local SOL_SOCKET, SO_RCVTIMEO = 1, 20
local DEBOUNCE = 1.5                 -- 同一次落库的多事件合并窗口(秒)

-- ── 小工具 ────────────────────────────────────────────────────────────────
local function log(fmt, ...)
  local m = select("#", ...) > 0 and string.format(fmt, ...) or fmt
  local f = io.open(LOG, "a")
  if f then
    f:write(string.format("[%s] %s\n", os.date("%m-%d %H:%M:%S"), m))
    f:close()
  end
end

local function basename(p) return (p:match("([^/]+)$")) end
-- 日志用相对路径：两个微信号下都有 message_0.db-wal，只打 basename 分不清是哪个库
local function short(p)
  for _, root in ipairs(WX_ROOTS) do
    local r = p:gsub("^" .. root:gsub("%-", "%%-") .. "/", "")
    if r ~= p then return r end
  end
  return p
end

-- 秒级以下精度的墙钟（os.time 只有整秒，debounce 1.5s 会塌成 1 或 2）
local tvbuf = ffi.new("struct timeval")
local function mono()
  C.gettimeofday(tvbuf, nil)
  return tonumber(tvbuf.tv_sec) + tonumber(tvbuf.tv_usec) / 1e6
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function write_file(path, s)
  local f = io.open(path, "wb")
  if not f then return false end
  f:write(s)
  f:close()
  return true
end

local function file_exists(p)
  local fd = C.open(p, O_RDONLY)
  if fd >= 0 then C.close(fd) return true end
  return false
end

local function listdir(path)
  local out = {}
  local d = C.opendir(path)
  if d == nil then return out end
  while true do
    local e = C.readdir(d)
    if e == nil then break end
    local n = ffi.string(e.d_name)
    if n ~= "." and n ~= ".." then out[#out + 1] = n end
  end
  C.closedir(d)
  table.sort(out)
  return out
end

-- 扫出所有现存的 WAL：WX_BASE 给死目录就只认它，否则扫 $WX_ROOT/<wxid>/db_storage/message
local function discover()
  local out, seen = {}, {}
  local function add(base)
    local n = 0
    for _, f in ipairs(WAL_NAMES) do
      local p = base .. "/" .. f
      if not seen[p] and file_exists(p) then
        seen[p] = true
        out[#out + 1] = p
        n = n + 1
      end
    end
    return n
  end
  local base = env("WX_BASE")
  if base then add(base) end
  for _, root in ipairs(WX_ROOTS) do
    add(root .. "/all_users/db_storage/message")   -- 4.x 公共目录（新号可能落这儿）
    for _, sub in ipairs(listdir(root)) do
      add(root .. "/" .. sub .. "/db_storage/message")
    end
  end
  if EXTRA then
    for f in EXTRA:gmatch("[^,]+") do
      if not seen[f] and file_exists(f) then seen[f] = true out[#out + 1] = f end
    end
  end
  return out
end

-- ── body 哈希：跳过 32 字节 WAL header ─────────────────────────────────────
local function body_hash(path)
  local fd = C.open(path, O_RDONLY + O_NOATIME)
  if fd < 0 then fd = C.open(path, O_RDONLY) end     -- 无权限时退回普通 open
  if fd < 0 then return nil end

  local size = tonumber(C.lseek(fd, 0, SEEK_END))
  if not size or size <= 32 then
    C.close(fd)
    return size and string.format("small:%d", size) or nil
  end
  if C.lseek(fd, 32, SEEK_SET) ~= 32 then C.close(fd) return nil end

  local n = size - 32
  local buf = ffi.new("unsigned char[?]", n)
  local got = 0
  while got < n do
    local r = tonumber(C.read(fd, buf + got, n - got))
    if r <= 0 then break end
    got = got + r
  end
  C.close(fd)
  if got == 0 then return nil end

  local out = ffi.new("unsigned char[16]")
  crypto.MD5(buf, got, out)
  local t = {}
  for i = 0, 15 do t[i + 1] = string.format("%02x", out[i]) end
  return table.concat(t)
end

-- ── 面板 ──────────────────────────────────────────────────────────────────
-- 125 上没有 vfdd（/run/x98h-vfd.sock 不存在），这时静默跳过，只写事件文件；
-- 只在「有->无」切换的那一次记一行，免得每条消息刷一条 connect 失败。
local panel_seen = nil
local function panel(n)
  if not file_exists(VFD) then
    if panel_seen ~= false then
      panel_seen = false
      log("panel %s 不存在（未装 vfdd）-> 只写 %s", VFD, EVENTS)
    end
    return
  end
  panel_seen = true
  local req = string.format(
    '{"op":"show","text":"WX %d","priority":20,"duration":20}\n', n)
  local fd = C.socket(AF_UNIX, SOCK_STREAM, 0)
  if fd < 0 then log("panel FAILED: socket"); return end

  local tv = ffi.new("struct timeval", 3, 0)          -- 别卡死在没回包的 socket 上
  C.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, tv, ffi.sizeof(tv))
  C.setsockopt(fd, SOL_SOCKET, 7, tv, ffi.sizeof(tv)) -- SO_SNDTIMEO = 7

  local addr = ffi.new("struct sockaddr_un")
  addr.sun_family = AF_UNIX
  ffi.copy(addr.sun_path, VFD, #VFD)

  if C.connect(fd, addr, ffi.sizeof(addr)) ~= 0 then
    C.close(fd)
    log("panel FAILED: connect %s", VFD)
    return
  end
  C.send(fd, req, #req, 0)
  local rb = ffi.new("char[200]")
  local r = tonumber(C.recv(fd, rb, 199, 0))
  C.close(fd)
  local reply = "no-reply"
  if r and r > 0 then reply = ffi.string(rb, r):gsub("%s+$", "") end
  log("panel 'WX %d' -> %s", n, reply)
end

-- ── state（沿用 py 版的 JSON 形状，切过来时 n 不丢）────────────────────────
local function json_escape(s) return (s:gsub('\\', '\\\\'):gsub('"', '\\"')) end

local function load_state()
  local d = { day = nil, n = 0, hashes = {} }
  local s = read_file(STATE)
  if s then
    d.day = s:match('"day"%s*:%s*"([^"]*)"')
    local n = s:match('"n"%s*:%s*(%d+)')
    if n then d.n = tonumber(n) end
    for k, v in s:gmatch('"([^"]+)"%s*:%s*"(%x+)"') do d.hashes[k] = v end
  end
  local today = os.date("%Y-%m-%d")
  if d.day ~= today then d = { day = today, n = 0, hashes = {} } end
  d.day = today
  return d
end

local function save_state(d)
  local keys = {}
  for k in pairs(d.hashes) do keys[#keys + 1] = k end
  table.sort(keys)
  local p = {}
  for _, k in ipairs(keys) do
    p[#p + 1] = string.format('"%s":"%s"', json_escape(k), d.hashes[k])
  end
  local s = string.format('{"day":"%s","n":%d,"hashes":{%s}}',
                          d.day, d.n, table.concat(p, ","))
  write_file(STATE .. ".tmp", s)
  os.rename(STATE .. ".tmp", STATE)
end

-- ── 主循环 ────────────────────────────────────────────────────────────────
local function sleep_ms(ms) C.poll(nil, 0, ms) end

local function same_set(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do if a[i] ~= b[i] then return false end end
  return true
end

-- 外层 = 找库；内层 = 盯库。微信没登录/没建库时不再 return 1 退出（那会让
-- Restart=always 每 5 秒空转一次），而是原地等；微信重登换号会新建 db_storage，
-- 旧路径整个消失 -> 内层靠「重扫发现集合变了」自己解绑重建。
local function main()
  local st = load_state()
  local dirty = {}
  local pfd = ffi.new("struct pollfd[1]")
  local ibuf = ffi.new("char[65536]")
  local pending_until = 0
  local WAIT_MS = REDISCOVER * 1000
  local waiting = false

  while true do
    local files = discover()
    if #files == 0 then
      if not waiting then
        waiting = true
        log("waiting for wechat db under %s (<wxid>/db_storage/message/message_0.db-wal)"
            .. " (rescan every %ds)", table.concat(WX_ROOTS, " 或 "), REDISCOVER)
      end
      sleep_ms(WAIT_MS)
    else
      waiting = false
      local ifd = C.inotify_init1(O_NONBLOCK)
      if ifd < 0 then log("inotify_init1 failed -> exit") return 1 end

      local bywd, ok = {}, 0
      for _, p in ipairs(files) do
        local w = C.inotify_add_watch(ifd, p, ADD_MASK)
        if w > 0 then
          bywd[w] = p
          ok = ok + 1
          log("watch + %s (wd=%d)", short(p), w)
        else
          log("watch FAILED %s", p)
        end
      end

      if ok == 0 then
        C.close(ifd)
        log("no watch established on %d candidate(s) -> retry in %ds",
            #files, REDISCOVER)
        sleep_ms(WAIT_MS)
      else
        log("start watching %d/%d files", ok, #files)

        -- 基线：只给新出现的文件算哈希（重启不重算大 WAL，也不会一启动就误报），
        -- 顺手清掉已消失路径的旧哈希（换微信号时旧 wxid 目录会整个没了）
        local known = {}
        for _, p in ipairs(files) do
          known[p] = true
          if st.hashes[p] == nil then st.hashes[p] = body_hash(p) end
        end
        for p in pairs(st.hashes) do
          if not known[p] then st.hashes[p] = nil end
        end
        save_state(st)
        log("baseline body hashes recorded, n=%d", st.n)

        dirty = {}
        local live = ok
        local next_scan = mono() + REDISCOVER
        local rebind = false

        while not rebind do
          pfd[0].fd, pfd[0].events, pfd[0].revents = ifd, POLLIN, 0
          C.poll(pfd, 1, 500)                 -- 500ms 一拍，和 py 的 select 0.5 一致
          local now = mono()

          if pfd[0].revents > 0 then
            local r = tonumber(C.read(ifd, ibuf, 65536))
            if r and r > 0 then
              local i = 0
              while i + 16 <= r do
                local wd, mask, ln =
                  ffi.cast("int *", ibuf + i)[0],
                  ffi.cast("uint32_t *", ibuf + i + 4)[0],
                  ffi.cast("uint32_t *", ibuf + i + 12)[0]
                i = i + 16 + ln
                if BAND(mask, IN_IGNORED) ~= 0 then
                  log("watch lost wd=%d", wd)
                  if bywd[wd] then bywd[wd] = nil live = live - 1 end
                elseif BAND(mask, IN_DELETE_SELF) ~= 0 or BAND(mask, IN_MOVE_SELF) ~= 0 then
                  log("watch moved/deleted wd=%d", wd)
                elseif BAND(mask, WATCH_MASK) ~= 0 then
                  if bywd[wd] then
                    dirty[bywd[wd]] = true
                    pending_until = now + DEBOUNCE
                  end
                end
              end
            end
          end

          if next(dirty) and now >= pending_until then
            local changed = {}
            local keys = {}
            for p in pairs(dirty) do keys[#keys + 1] = p end
            table.sort(keys)
            for _, p in ipairs(keys) do
              local h = body_hash(p)
              if h and h ~= st.hashes[p] then
                st.hashes[p] = h
                changed[#changed + 1] = basename(p)
              end
            end
            dirty = {}
            if #changed > 0 then
              st.n = st.n + 1
              local line = string.format(
                '{"t":"%s","n":%d,"files":["%s"],"src":"db-body"}\n',
                os.date("%Y-%m-%d %H:%M:%S"), st.n, table.concat(changed, '","'))
              local f = io.open(EVENTS, "a")
              if f then f:write(line) f:close() end
              save_state(st)
              log("new message #%d via %s", st.n, table.concat(changed, ","))
              panel(st.n)
            else
              log("event(s) settled but body unchanged (checkpoint) -> ignored")
            end
          end

          if live <= 0 then
            log("all watches lost -> rediscover")
            rebind = true
          elseif now >= next_scan then
            local nf = discover()
            if not same_set(files, nf) then
              log("db set changed (%d -> %d files) -> rebind", #files, #nf)
              rebind = true
            end
            next_scan = now + REDISCOVER
          end
        end
        C.close(ifd)
      end
    end
  end
end

os.exit(main() or 0)

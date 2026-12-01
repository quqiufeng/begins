#!/opt/reader/bin/luajit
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
]]

local crypto = ffi.load("libcrypto.so.3")

-- ── 常量 ──────────────────────────────────────────────────────────────────
local env = os.getenv
local BASE  = env("WX_BASE") or
  "/root/xwechat_files/quqiufeng272097579_1782/db_storage/message"
-- 只盯 -wal：主 .db 只在 checkpoint 时变，盯它等于同一条消息数两次
local FILES = { BASE .. "/message_0.db-wal", BASE .. "/message_fts.db-wal" }

-- 四条路径都可用环境变量覆盖：换微信号改 WX_BASE 即可，自测时指到 /tmp 副本，
-- 绝不能拿真 WAL 做 body 变化的实验（写它 = 损坏微信库）
local LOG    = env("WX_LOG")    or "/tmp/wx-detect.log"
local STATE  = env("WX_STATE")  or "/run/wx-detect.state"
local EVENTS = env("WX_EVENTS") or "/run/wx-newmsg.jsonl"
local VFD    = env("WX_VFD")    or "/run/x98h-vfd.sock"

local EXTRA = env("WX_EXTRA")           -- 自测用：逗号分隔的额外监听文件
if EXTRA then
  for f in EXTRA:gmatch("[^,]+") do FILES[#FILES + 1] = f end
end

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
local function panel(n)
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
local function main()
  local ifd = C.inotify_init1(O_NONBLOCK)
  if ifd < 0 then log("inotify_init1 failed") return 1 end

  local bywd, dirty = {}, {}
  local ok = 0
  for _, p in ipairs(FILES) do
    local w = C.inotify_add_watch(ifd, p, ADD_MASK)
    if w > 0 then
      bywd[w] = p
      ok = ok + 1
      log("watch + %s (wd=%d)", basename(p), w)
    else
      log("watch FAILED %s", p)
    end
  end
  if ok == 0 then log("no watch established -> exit") return 1 end
  log("start watching %d/%d files", ok, #FILES)

  local st = load_state()
  for _, p in ipairs(FILES) do st.hashes[p] = body_hash(p) end  -- 基线，防启动即误报
  save_state(st)
  log("baseline body hashes recorded, n=%d", st.n)

  local pfd = ffi.new("struct pollfd[1]")
  pfd[0].fd, pfd[0].events = ifd, POLLIN
  local ibuf = ffi.new("char[65536]")
  local pending_until = 0

  while true do
    pfd[0].revents = 0
    C.poll(pfd, 1, 500)                       -- 500ms 一拍，和 py 的 select 0.5 一致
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
  end
end

os.exit(main() or 0)

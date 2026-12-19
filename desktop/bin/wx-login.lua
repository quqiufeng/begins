#!/usr/bin/env luajit
-- wx-login.lua —— 微信登录状态机：认状态、该点就点、然后等人、直到主界面。
-- （LuaJIT + FFI 版，取代 wx-login.py：零 Python，零 ffmpeg，零 swaymsg 子进程）
--
-- 为什么需要它：123 上微信登录有两种形态，画面完全不同，能自动化的程度也不同。
--
--   ① 扫码（QR）
--      中间一大块黑白二维码，必须人拿手机拍。程序做不了，只能把话说清楚、
--      别让窗口被挡、然后盯着画面等人扫完。
--
--   ② 点头像登录（LOGIN）
--      头像 + 绿色 Log In 按钮。点它 → 手机上点确认 → 进主界面。这一段能全自动。
--
-- 状态判定不用 OCR、不用模型，只做颜色统计：抓一帧，裁出中间的对话框，
-- 缩到 320x180，数白/绿/黑像素。四态实测分离度很大：
--
--     状态      near-white   wechat-green   中心 80x80 黑占比
--     MAIN        0.997          0           0.0002     ← 全屏灰白聊天区
--     LOGIN       0.380        0.0063         0.036     ← 绿按钮是唯一绿源
--     CONFIRM     0.395        0.0000         0.018
--     ENTERING    0.389        0.0000         0.036
--     QR          0.317        0           0.487      ← 差一个量级
--
-- 所以：green>0.0025 判 LOGIN，white>0.95 判 MAIN，中心黑占比>0.15 判 QR，其余 WAIT。
--
-- 相对老版 wx-login.py 砍掉的东西（每一条都是每轮实打实的 fork）：
--   ffmpeg    老版每帧 fork 一次 ffmpeg 做 crop+scale（bgr0 → 320x180 rgb24）。
--             现在直接读 PPM，用最近邻抽样填 320x180，统计全在 Lua 里走 FFI 指针。
--             57600 个采样点，几毫秒，还省掉读 14MB /tmp/plane.raw 的 IO。
--   swaymsg   老版 get_tree/get_outputs/seat 各 fork 一次。现在直连 i3-ipc
--             （unix socket 上 "i3-ipc" + u32 len + u32 type + JSON），一条连接走完。
--   grabplane 老版抓 /tmp/plane.raw，实测抓到的是 overlay/cursor plane（全白），
--             判据全废。现在用 grim -t ppm 抓真正的输出画面（需要 WAYLAND_DISPLAY，
--             见 ensure_wl()：从 sway socket 反推 XDG_RUNTIME_DIR 与 wayland-N）。
--   3.5s     老版脚本一进来就建 uinput 键盘并睡 3.5s（--state 也白等）。现在懒建，
--             真要按键才建。
--
-- 鼠标点击这件事有个坑，记在这里：这台机器上 uinput 造出来的指针设备 BTN_LEFT 位
-- 没被内核接受，真的按下去不会产生点击（vmoused.py 里有一模一样的遭遇）。
-- 能用的只有两条：
--     - 移动指针：sway 命令 seat seat0 cursor set X Y（绝对定位，实测 OK）
--     - 按键：uinput 键盘（ENTER/TAB 可靠）
-- 所以"点 Log In"的实际做法是：把指针放到绿按钮重心上，再发 ENTER。
-- 指针悬停会影响 Electron 内部的 hover 焦点，配合 ENTER 就是实测走通那条路。
--
-- 用法：
--     wx-login.lua                 跑完整流程（默认）
--     wx-login.lua --state         只报当前状态，不点不动
--     wx-login.lua --json          机器可读输出（整个 events 数组最后吐一次）
--     wx-login.lua --launch        微信没起时先拉起（dbus-run-session -- sway -c ...）
--     wx-login.lua --timeout 300   等主界面的总时限（秒）
--     wx-login.lua --scan-timeout  等扫码的时限（秒，默认 180）
--     wx-login.lua --dry           只算坐标不点不动（探针）
--     wx-login.lua --ppm F.ppm     不抓屏，分析现成的 PPM（自测整条判据链，
--                                  等价老版的 WX_FAKE_PLANE）
--
-- 退出码：0 到主界面 / 2 仍在扫码 / 3 仍在等手机确认 / 4 认不出 / 5 微信没运行
--
-- 环境变量：WX_OUTPUT（grim -o，默认 HDMI-A-1）、WX_GRAB（grim 路径）、
--           WX_LOG（日志，默认 /tmp/wx-login.log）、WX_KEY_DELAY（uinput 建后等待，
--           默认 3.5 秒）、SWAYSOCK / XDG_RUNTIME_DIR / WAYLAND_DISPLAY。

local ffi = require("ffi")
local C = ffi.C

ffi.cdef [[
typedef unsigned long size_t;
typedef long ssize_t;
typedef unsigned int uint32_t;
typedef unsigned char uint8_t;

struct sockaddr_un { unsigned short sun_family; char sun_path[108]; };
struct dirent {
  unsigned long d_ino; long d_off; unsigned short d_reclen;
  unsigned char d_type; char d_name[256];
};
typedef struct DIR DIR;

struct input_event {
  long tv_sec; long tv_usec;
  unsigned short type; unsigned short code; int value;
};
struct input_id {
  unsigned short bustype; unsigned short vendor;
  unsigned short product; unsigned short version;
};
struct uinput_setup {
  struct input_id id;
  char name[80];
  uint32_t ff_effects_max;
};

int socket(int domain, int type, int protocol);
int connect(int fd, const struct sockaddr_un *addr, unsigned int len);
long send(int fd, const void *buf, unsigned long n, int flags);
long recv(int fd, void *buf, unsigned long n, int flags);
int close(int fd);
DIR *opendir(const char *name);
struct dirent *readdir(DIR *d);
int closedir(DIR *d);
int usleep(unsigned int usec);

int open(const char *path, int flags, ...);
ssize_t readlink(const char *path, char *buf, size_t bufsiz);
ssize_t read(int fd, void *buf, size_t n);
ssize_t write(int fd, const void *buf, size_t n);
int ioctl(int fd, unsigned long request, unsigned long arg);
int flock(int fd, int op);

int fork(void);
int execv(const char *path, char *const argv[]);
int waitpid(int pid, int *status, int options);
int setsid(void);
int dup2(int oldfd, int newfd);
void _exit(int code);
int setenv(const char *name, const char *value, int overwrite);
int access(const char *path, int mode);

/* 解码 grabplane 出的 PNG：只用 libz.so.1 的 uncompress（IDAT 是 zlib 流） */
int uncompress(unsigned char *dest, unsigned long *destLen,
               const unsigned char *source, unsigned long sourceLen);
]]

local AF_UNIX, SOCK_STREAM = 1, 1
local O_RDONLY, O_WRONLY, O_CREAT = 0, 1, 64
local LOCK_EX, LOCK_NB = 2, 4

-- 抓屏：**只走 shot.sh**（用户口径 2026-12-17：截图都走这里）。
--
-- shot.sh 自己按「屏幕现在归谁」分档：desktop app.capture → wayland grim →
-- grabplane。这里不再自己挑 grim / grabplane，只负责给它一个输出路径。
--
-- 为什么以前会失败（别再踩）：
--   · wx-session.sh 是 `runuser -u box` 拉起来的，而 /root 是 0700 —— box 连
--     /root/shot.sh 都 stat 不到，execv 直接 ENOENT → rc=127（2026-12-10 00:19
--     「遥控点微信不自动登录」就是这个）。所以 shot.sh 现在同时落一份在
--     /opt/desktop/bin/shot.sh（box 可读可执行），这里默认用它。
--   · box 身份抓不了 grabplane（主平面在 sway 手里，GETFB 出来的 fb 走 prime
--     报 `prime: No such file or directory`），要走 sway 里的 grim —— 那条已收进
--     shot.sh 第 2 档。
--   · 已死的老写法：写死 `grim -o HDMI-A-1`（微信的 sway 里输出名随合成器变）；
--     写死 `/root/shot.sh`（除 root 外谁也执行不了）。
local SHOT = os.getenv("WX_SHOT") or "/opt/desktop/bin/shot.sh"
local LOG = os.getenv("WX_LOG") or "/tmp/wx-login.log"
local LOCKFILE = "/tmp/wx-login.lock"
-- 同目录的兄弟脚本（wxmouse.lua）：真点击要借它，见 click_login
local SCRIPT = (arg and arg[0] or "wx-login.lua"):match("^(.*)/") or "/opt/desktop/bin"
local FRAME_TMP = os.getenv("WX_TMP") or "/tmp/wx-login.png"

--------------------------------------------------------------------- 日志

local logfh = nil

local function log(fmt, ...)
  local ok, s = pcall(string.format, fmt, ...)
  if not ok then s = tostring(fmt) end
  local line = os.date("[%m-%d %H:%M:%S] ") .. s .. "\n"
  if logfh == nil then logfh = io.open(LOG, "a") end
  if logfh then logfh:write(line); logfh:flush() end
  io.stderr:write(line)
end

local function sleep(sec) C.usleep(math.floor(sec * 1000000)) end

--------------------------------------------------------------------- i3-ipc

local MAGIC = "i3-ipc"
local RUN_COMMAND, GET_OUTPUTS, GET_TREE = 0, 3, 4

local function u32le(n)
  n = math.floor(n)
  return string.char(n % 256, math.floor(n / 256) % 256,
                     math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function rd_u32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return a + b * 256 + c * 65536 + d * 16777216
end

-- 扫 /run/user/* 找 sway-ipc.<pid>.sock（不依赖 shell / glob）
local function scan_sock()
  local dirs = {}
  local xdg = os.getenv("XDG_RUNTIME_DIR")
  if xdg and xdg ~= "" then dirs[#dirs + 1] = xdg end
  local base = "/run/user"
  local d = C.opendir(base)
  if d ~= nil then
    while true do
      local e = C.readdir(d)
      if e == nil then break end
      local n = ffi.string(e.d_name)
      if n:match("^%d+$") then dirs[#dirs + 1] = base .. "/" .. n end
    end
    C.closedir(d)
  end
  dirs[#dirs + 1] = "/run/user/0"
  for _, dir in ipairs(dirs) do
    local dd = C.opendir(dir)
    if dd ~= nil then
      while true do
        local e = C.readdir(dd)
        if e == nil then break end
        local n = ffi.string(e.d_name)
        if n:match("^sway%-ipc%..*%.sock$") then
          C.closedir(dd)
          return dir .. "/" .. n
        end
      end
      C.closedir(dd)
    end
  end
  return nil
end

local function sock_connect(path)
  local fd = C.socket(AF_UNIX, SOCK_STREAM, 0)
  if fd < 0 then return nil, "socket() failed" end
  local sa = ffi.new("struct sockaddr_un")
  sa.sun_family = AF_UNIX
  if #path >= 108 then C.close(fd) return nil, "socket path too long" end
  ffi.copy(sa.sun_path, path, #path)
  if C.connect(fd, sa, ffi.sizeof(sa)) ~= 0 then
    C.close(fd)
    return nil, "connect " .. path .. " failed"
  end
  return fd
end

local RBUF = ffi.new("char[65536]")

local function ipc_send(fd, typ, payload)
  payload = payload or ""
  local msg = MAGIC .. u32le(#payload) .. u32le(typ) .. payload
  local buf = ffi.cast("const char *", msg)
  local sent = 0
  while sent < #msg do
    local n = tonumber(C.send(fd, buf + sent, #msg - sent, 0))
    if n <= 0 then return nil, "send failed" end
    sent = sent + n
  end
  return true
end

local function ipc_recv(fd)
  local acc = ""
  while #acc < 14 do
    local n = tonumber(C.recv(fd, RBUF, 65536, 0))
    if n <= 0 then return nil, "recv failed" end
    acc = acc .. ffi.string(RBUF, n)
  end
  if acc:sub(1, 6) ~= MAGIC then return nil, "bad magic" end
  local len = rd_u32(acc, 7)
  local body = acc:sub(15)
  while #body < len do
    local n = tonumber(C.recv(fd, RBUF, 65536, 0))
    if n <= 0 then return nil, "recv failed" end
    body = body .. ffi.string(RBUF, n)
  end
  return body
end

--------------------------------------------------------------------- JSON

-- 盒上没有 lua-cjson，自己写个够用的：tree 里只会出现对象/数组/字符串/数字/布尔/null。
local decode_value

local function skip_ws(s, i)
  while true do
    local c = s:byte(i)
    if c == 32 or c == 9 or c == 10 or c == 13 then i = i + 1 else return i end
  end
end

local function utf8_of(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
  end
  return string.char(0xE0 + math.floor(cp / 4096),
                     0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

local function decode_string(s, i)
  local out = {}
  i = i + 1
  while true do
    local j = s:find('[\\"]', i)
    if not j then return table.concat(out), i end
    if j > i then out[#out + 1] = s:sub(i, j - 1) end
    local c = s:byte(j)
    if c == 34 then return table.concat(out), j + 1 end
    local e = s:sub(j + 1, j + 1)
    if e == "u" then
      local cp = tonumber(s:sub(j + 2, j + 5), 16) or 63
      i = j + 6
      if cp >= 0xD800 and cp <= 0xDBFF then
        local lo = s:sub(i, i + 1)
        if lo == "\\u" then
          local cp2 = tonumber(s:sub(i + 2, i + 5), 16)
          if cp2 and cp2 >= 0xDC00 and cp2 <= 0xDFFF then
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (cp2 - 0xDC00)
            i = i + 6
          end
        end
      end
      out[#out + 1] = utf8_of(cp)
    else
      out[#out + 1] = ({ n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" })[e] or e
      i = j + 2
    end
  end
end

decode_value = function(s, i)
  i = skip_ws(s, i)
  local c = s:byte(i)
  if c == nil then return nil, i end
  if c == 123 then
    local obj = {}
    i = skip_ws(s, i + 1)
    if s:byte(i) == 125 then return obj, i + 1 end
    while true do
      i = skip_ws(s, i)
      if s:byte(i) ~= 34 then return obj, i end
      local key
      key, i = decode_string(s, i)
      i = skip_ws(s, i)
      if s:byte(i) == 58 then i = i + 1 end
      local v
      v, i = decode_value(s, i)
      obj[key] = v
      i = skip_ws(s, i)
      local d = s:byte(i)
      if d == 44 then i = i + 1
      elseif d == 125 then return obj, i + 1
      else return obj, i end
    end
  elseif c == 91 then
    local arr = {}
    i = skip_ws(s, i + 1)
    if s:byte(i) == 93 then return arr, i + 1 end
    while true do
      local v
      v, i = decode_value(s, i)
      arr[#arr + 1] = v
      i = skip_ws(s, i)
      local d = s:byte(i)
      if d == 44 then i = i + 1
      elseif d == 93 then return arr, i + 1
      else return arr, i end
    end
  elseif c == 34 then
    return decode_string(s, i)
  elseif c == 116 then return true, i + 4
  elseif c == 102 then return false, i + 5
  elseif c == 110 then return nil, i + 4
  else
    local j = i
    while true do
      local d = s:byte(j)
      if d == nil then break end
      if (d >= 48 and d <= 57) or d == 45 or d == 43 or d == 46 or d == 101 or d == 69 then
        j = j + 1
      else break end
    end
    return tonumber(s:sub(i, j - 1)), j
  end
end

local function json_decode(s)
  if not s then return nil end
  return (decode_value(s, 1))
end

-- 极简编码器，只给 --json 吐 events 用。feat 里的顺序固定，方便人看。
local FEAT_ORDER = { "white", "green", "dark", "c_black", "c_white", "trans",
                     "green_n", "green_xy" }

local function jnum(x)
  if type(x) ~= "number" then return "null" end
  if x ~= x then return "null" end
  if x == math.floor(x) and math.abs(x) < 1e15 then return string.format("%d", x) end
  if math.abs(x) >= 1e9 then return string.format("%.3f", x) end   -- 时间戳别退化成 1.79e+09
  return (string.format("%.6g", x))
end

local function jstr(s)
  s = tostring(s)
  s = s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' end
    if c == "\\" then return "\\\\" end
    if c == "\n" then return "\\n" end
    if c == "\t" then return "\\t" end
    if c == "\r" then return "\\r" end
    return string.format("\\u%04x", c:byte())
  end)
  return '"' .. s .. '"'
end

local function jenc(v)
  local t = type(v)
  if v == nil then return "null" end
  if t == "boolean" then return v and "true" or "false" end
  if t == "number" then return jnum(v) end
  if t == "string" then return jstr(v) end
  if t ~= "table" then return "null" end
  if v[1] ~= nil or next(v) == nil then
    local out = {}
    for i = 1, #v do out[i] = jenc(v[i]) end
    return "[" .. table.concat(out, ",") .. "]"
  end
  local out, seen = {}, {}
  local function put(k)
    if seen[k] then return end
    seen[k] = true
    out[#out + 1] = jstr(k) .. ":" .. jenc(v[k])
  end
  if v.white ~= nil or v.c_black ~= nil then
    for _, k in ipairs(FEAT_ORDER) do if v[k] ~= nil then put(k) end end
  end
  for _, k in ipairs({ "t", "event", "state", "feat", "code", "ok", "msg", "x", "y",
                       "attempt", "dry", "green_xy" }) do
    if v[k] ~= nil then put(k) end
  end
  local rest = {}
  for k in pairs(v) do if not seen[k] then rest[#rest + 1] = tostring(k) end end
  table.sort(rest)
  for _, k in ipairs(rest) do put(k) end
  return "{" .. table.concat(out, ",") .. "}"
end

--------------------------------------------------------------------- sway 连接

local swayfd, swaypath = nil, nil

local function sway_connect()
  local path = os.getenv("SWAYSOCK")
  if not path or path == "" then path = scan_sock() end
  if not path then return false end
  local err
  swayfd, err = sock_connect(path)
  if not swayfd then
    log("sway: %s", err)
    return false
  end
  swaypath = path
  return true
end

local function sway_talk(typ, payload)
  local function once()
    if not ipc_send(swayfd, typ, payload) then return nil end
    return (ipc_recv(swayfd))
  end
  if not swayfd and not sway_connect() then return nil end
  local body = once()
  if not body then
    C.close(swayfd)
    swayfd = nil
    -- 重连一次：sway 重载/重登会换 socket
    if sway_connect() then body = once() end
  end
  return body
end

local function sway_cmd(cmd)
  local body = sway_talk(RUN_COMMAND, cmd)
  if not body then return false end
  local r = json_decode(body)
  return type(r) == "table" and type(r[1]) == "table" and r[1].success == true
end

--------------------------------------------------------------------- 几何

-- 微信窗口：app_id 是权威判据，比看像素可靠。返回
-- {rect=..., title=..., id=..., wrect=...} 或 nil（wrect = 它所在 workspace 的矩形，
-- 摆位要按它算「左列」所以一起带出来）。
local function wechat_win()
  local body = sway_talk(GET_TREE)
  if not body then return nil end
  local tree = json_decode(body)
  if type(tree) ~= "table" then return nil end
  local hit, wrect
  local function walk(n, ws)
    if type(n) ~= "table" or hit then return end
    if n.type == "workspace" then ws = n.rect end
    if n.app_id == "wechat" or n.name == "Weixin" then hit, wrect = n, ws end
    if type(n.nodes) == "table" then
      for _, c in ipairs(n.nodes) do walk(c, ws) end
    end
    if type(n.floating_nodes) == "table" then
      for _, c in ipairs(n.floating_nodes) do walk(c, ws) end
    end
  end
  walk(tree)
  if not hit then return nil end
  return { rect = hit.rect, title = hit.name, id = hit.id, wrect = wrect }
end

-- 摆微信窗口（2026-12-17 用户口径：登录窗要在左列正中间）。
--
-- 为什么只能按**窗口宽度**分：登录页和登录后的主界面是同一扇 toplevel
-- （app_id=wechat，title=微信/Weixin 都不变），sway 的 for_window 规则认不出。
-- 但两态的窗口尺寸差得很开：登录卡片 280x380（窄），主界面铺满左半屏
-- （>=800）。所以「窄 → 左列正中，宽 → 左列整格」是稳的判据。
--
-- 只在这个窗口的矩形**真的不对**时才发 sway 命令（差 >4px），避免每轮 1s
-- 都去动它（那是被删掉的 wx-layout.lua 的老毛病：轮询每轮 resize/move，
-- 登录进主界面后界面自己没了）。
local function place_win(win)
  if not win or not win.rect or not win.id then return end
  local w, h = win.rect.width or 0, win.rect.height or 0
  local W = (win.wrect and win.wrect.width) or 0
  local H = (win.wrect and win.wrect.height) or 0
  if W < 400 or H < 400 then return end
  local tx, ty, tw, th
  if w <= 400 then
    -- 登录卡片：左列（0..W/2）正中
    tw, th = nil, nil
    tx = math.floor(W / 4 - w / 2 + 0.5)
    ty = math.floor(H / 2 - h / 2 + 0.5)
  else
    -- 主界面：左列整格（50% x 100%）
    tw, th = math.floor(W / 2), H
    tx, ty = 0, 0
  end
  local dx = math.abs((win.rect.x or 0) - tx)
  local dy = math.abs((win.rect.y or 0) - ty)
  local dw = tw and math.abs(w - tw) or 0
  local dh = th and math.abs(h - th) or 0
  if dx <= 4 and dy <= 4 and dw <= 4 and dh <= 4 then return end
  local cmd = string.format("[con_id=%d] floating enable, border none", win.id)
  if tw then
    cmd = cmd .. string.format(", resize set width %d px height %d px", tw, th)
  end
  cmd = cmd .. string.format(", move position %d %d", tx, ty)
  local ok = sway_cmd(cmd)
  log("place: %dx%d@%d,%d -> %s@%d,%d %s", w, h, win.rect.x or -1, win.rect.y or -1,
      tw and (tw .. "x" .. th) or "keep", tx, ty, ok and "ok" or "FAILED")
end

-- 登录成功那一刻 Qt 会自己把窗口撑成整屏（2560x1440），必须在退出前按回
-- 左列整格（50%x100%），否则 lite 右半栏被盖住 —— 所以收工前反复摆几次。
local function settle_main()
  for i = 1, 6 do
    local w = wechat_win()
    place_win(w)
    if w and w.rect and w.wrect and w.wrect.width >= 400
       and math.abs((w.rect.width or 0) - w.wrect.width / 2) <= 4 then
      return
    end
    sleep(0.4)
  end
end

-- grim 要 WAYLAND_DISPLAY。这里只有一条规矩：**连接一次验活**，不猜顺序、
-- 不看时间戳、不信任继承来的 env。
--
-- 为什么：socket 文件在属主进程死后会留在原地。125 上 /run/user/1000/wayland-0
-- 是 13:22 某个早已退出的合成器留下的，那之后再起的 sway 都是 wayland-1。谁按
-- glob / 目录顺序取第一个，grim 就每轮 rc=1，状态机永远判不出 LOGIN，一个键都
-- 不点 —— 2026-12-09 17:15「微信卡在登录页」卡的就是这个。
--
-- 权威顺序：① 给的 env（验活）→ ② sway 自己握着哪个 .lock → ③ 微信的
-- environ → ④ 目录里活着的、N 最大的。
local function wl_live(dir, name)
  local fd = C.socket(1, 1, 0)                -- AF_UNIX, SOCK_STREAM
  if fd < 0 then return false end
  local a = ffi.new("struct sockaddr_un")
  a.sun_family = 1
  local p = dir .. "/" .. name
  ffi.copy(a.sun_path, p)
  local ok = C.connect(fd, a, #p + 3) == 0    -- offsetof(sun_path) = 2
  C.close(fd)
  return ok
end

-- sway 进程自己握着 <dir>/wayland-N.lock 的 fd：它说哪个就是哪个
local function wl_of_pid(pid)
  if not pid then return nil end
  local buf = ffi.new("char[?]", 4096)
  for fd = 0, 255 do
    local n = C.readlink("/proc/" .. pid .. "/fd/" .. fd, buf, 4096)
    if n > 0 then
      local w = ffi.string(buf, n):match("/(wayland%-%d+)%.lock$")
      if w then return w end
    end
  end
  return nil
end

local function ensure_wl()
  -- 1) 外面的 env 先验活，活着才认（旧版无条件 return true，正是那个坑）
  local ed, en = os.getenv("XDG_RUNTIME_DIR"), os.getenv("WAYLAND_DISPLAY")
  if ed and en and wl_live(ed, en) then return true end

  local path = swaypath or os.getenv("SWAYSOCK") or scan_sock()
  local dir = path and path:match("^(.*)/[^/]+$")
  if not dir then return false end
  C.setenv("XDG_RUNTIME_DIR", dir, 1)

  -- 2) 权威：SWAYSOCK 名里带 pid，它持着哪个 wayland-N.lock 就是哪个
  local pid = path and path:match("sway%-ipc%.[%d]+%.(%d+)%.sock$")
  local w = wl_of_pid(pid and tonumber(pid))
  if w and wl_live(dir, w) then
    C.setenv("WAYLAND_DISPLAY", w, 1)
    return true
  end

  -- 3) 抄微信自己的 environ（同样验活）
  local d = C.opendir("/proc")
  if d ~= nil then
    while true do
      local e = C.readdir(d)
      if e == nil then break end
      local q = ffi.string(e.d_name)
      if q:match("^%d+$") then
        local f = io.open("/proc/" .. q .. "/comm", "r")
        local comm = f and f:read("*l") or ""
        if f then f:close() end
        if comm == "wechat" then
          local ef = io.open("/proc/" .. q .. "/environ", "rb")
          if ef then
            local blob = ef:read("*a") or ""
            ef:close()
            local env = {}
            for kv in blob:gmatch("[^%z]+") do  -- LuaJIT 模式里不能放 NUL，用 %z
              local k, v = kv:match("^([^=]+)=(.*)$")
              if k then env[k] = v end
            end
            if env.XDG_RUNTIME_DIR and env.WAYLAND_DISPLAY
              and wl_live(env.XDG_RUNTIME_DIR, env.WAYLAND_DISPLAY) then
              C.setenv("XDG_RUNTIME_DIR", env.XDG_RUNTIME_DIR, 1)
              C.setenv("WAYLAND_DISPLAY", env.WAYLAND_DISPLAY, 1)
              C.closedir(d)
              return true
            end
          end
        end
      end
    end
    C.closedir(d)
  end

  -- 4) 兜底：目录里活着的 wayland-N，N 最大的
  local best, bestn = nil, -1
  local dd = C.opendir(dir)
  if dd ~= nil then
    while true do
      local e = C.readdir(dd)
      if e == nil then break end
      local n = ffi.string(e.d_name)
      local num = n:match("^wayland%-(%d+)$")
      if num then
        num = tonumber(num)
        if num > bestn and wl_live(dir, n) then best, bestn = n, num end
      end
    end
    C.closedir(dd)
  end
  if not best then return false end
  C.setenv("WAYLAND_DISPLAY", best, 1)
  return true
end

--------------------------------------------------------------------- 子进程

-- 只有两处还留子进程：grim（抓真实画面）和拉微信。都没有 shell，直接 execv。
local function run(argv, quiet)
  local n = #argv
  local cargv = ffi.new("char *[?]", n + 1)
  for i = 1, n do cargv[i - 1] = ffi.cast("char *", argv[i]) end
  cargv[n] = nil
  local pid = C.fork()
  if pid < 0 then return 127 end
  if pid == 0 then
    if quiet then
      local devnull = C.open("/dev/null", O_WRONLY)
      if devnull >= 0 then C.dup2(devnull, 1); C.dup2(devnull, 2) end
    end
    C.execv(argv[1], cargv)
    C._exit(127)
  end
  local st = ffi.new("int[1]")
  if C.waitpid(pid, st, 0) < 0 then return 127 end
  local code = bit.rshift(st[0], 8) % 256
  return code
end

local function spawn(argv)
  local n = #argv
  local cargv = ffi.new("char *[?]", n + 1)
  for i = 1, n do cargv[i - 1] = ffi.cast("char *", argv[i]) end
  cargv[n] = nil
  local pid = C.fork()
  if pid < 0 then return nil end
  if pid == 0 then
    C.setsid()
    local devnull = C.open("/dev/null", O_WRONLY)
    if devnull >= 0 then C.dup2(devnull, 1); C.dup2(devnull, 2) end
    C.execv(argv[1], cargv)
    C._exit(127)
  end
  return pid
end

--------------------------------------------------------------------- PNG 读入

-- shot.sh / grabplane 出的是 PNG，且是 **color type 2 (RGB)、filter 0 (None)、
-- 非交错**（见 tools/chrome3/grabplane.c：每行首字节 filter=0，compress2 一次）。
-- 所以不用实现完整 PNG 解码：拼 IDAT → uncompress 一次 → 每行砍掉头 1 字节，
-- 剩下的就是连续 RGB。真遇到别的类型直接报错，不猜。
local zlib = nil
local function read_png(path)
  local fd = C.open(path, O_RDONLY)
  if fd < 0 then return nil, "open " .. path .. " failed" end
  local cap = 64 * 1024 * 1024
  local buf = ffi.new("uint8_t[?]", cap)
  local total = 0
  while total < cap do
    local n = tonumber(C.read(fd, buf + total, cap - total))
    if n <= 0 then break end
    total = total + n
  end
  C.close(fd)
  if total < 8 then return nil, "PNG 太小" end
  if not (buf[0] == 0x89 and buf[1] == 0x50 and buf[2] == 0x4E and buf[3] == 0x47) then
    return nil, "不是 PNG"
  end

  local be32 = function(o)      -- 大端 32 位
    return buf[o] * 16777216 + buf[o+1] * 65536 + buf[o+2] * 256 + buf[o+3]
  end

  local W, H, depth, ctype, interlace = nil, nil, nil, nil, nil
  local idat, idatn = ffi.new("uint8_t[?]", cap), 0
  local pos = 8
  while pos + 8 <= total do
    local len = be32(pos)
    local typ = ffi.string(buf + pos + 4, 4)
    local data = pos + 8
    if typ == "IHDR" then
      W, H = be32(data), be32(data + 4)
      depth, ctype, interlace = buf[data+8], buf[data+9], buf[data+12]
    elseif typ == "IDAT" then
      ffi.copy(idat + idatn, buf + data, len)
      idatn = idatn + len
    elseif typ == "IEND" then
      break
    end
    pos = data + len + 4
  end
  if not W then return nil, "PNG 没有 IHDR" end
  if depth ~= 8 or ctype ~= 2 or interlace ~= 0 then
    return nil, string.format("PNG 类型不支持（depth=%s ctype=%s interlace=%s）",
      tostring(depth), tostring(ctype), tostring(interlace))
  end
  if idatn == 0 then return nil, "PNG 没有 IDAT" end

  -- 盒上只有运行时库 libz.so.1（没有 -dev 的 libz.so 软链），先试带版本号的名字
  if not zlib then
    zlib = ffi.load("libz.so.1")
  end
  local stride = W * 3
  local rawsz = (stride + 1) * H
  local raw = ffi.new("uint8_t[?]", rawsz)
  local dlen = ffi.new("unsigned long[1]", rawsz)
  local rc = zlib.uncompress(raw, dlen, idat, idatn)
  if rc ~= 0 then return nil, "inflate 失败 rc=" .. rc end
  if tonumber(dlen[0]) ~= rawsz then
    return nil, string.format("解压长度不符：要 %d 得 %d", rawsz, tonumber(dlen[0]))
  end

  -- 每行头 1 字节是 filter。grabplane 自己写 PNG，恒定 filter=0；grim 走
  -- libpng，默认按行挑最优滤波（实测 filter=1 Sub / 4 Paeth 都有）。老版只认 0
  -- 并把别的值当"抓屏坏了"，于是 grim 这条路一帧也解不出来 —— 2026-12-10 00:24
  -- 每帧刷「PNG 出现 filter=1」。五种滤波这里全实现（PNG spec 9.2），
  -- 字节序仍是 RGB、bpp=3。
  local bpp = 3
  local px = ffi.new("uint8_t[?]", stride * H)
  for y = 0, H - 1 do
    local src = raw + y * (stride + 1)
    local ft = src[0]
    local cur = px + y * stride
    local up = (y > 0) and (px + (y - 1) * stride) or nil
    if ft == 0 then                                    -- None
      ffi.copy(cur, src + 1, stride)
    elseif ft == 1 then                                -- Sub
      for i = 0, stride - 1 do
        local a = (i >= bpp) and cur[i - bpp] or 0
        cur[i] = bit.band(src[1 + i] + a, 0xFF)
      end
    elseif ft == 2 then                                -- Up
      for i = 0, stride - 1 do
        local b = up and up[i] or 0
        cur[i] = bit.band(src[1 + i] + b, 0xFF)
      end
    elseif ft == 3 then                                -- Average
      for i = 0, stride - 1 do
        local a = (i >= bpp) and cur[i - bpp] or 0
        local b = up and up[i] or 0
        cur[i] = bit.band(src[1 + i] + bit.rshift(a + b, 1), 0xFF)
      end
    elseif ft == 4 then                                -- Paeth
      for i = 0, stride - 1 do
        local a = (i >= bpp) and cur[i - bpp] or 0
        local b = up and up[i] or 0
        local c = (up and i >= bpp) and up[i - bpp] or 0
        local pp = a + b - c
        local pa, pb, pc = math.abs(pp - a), math.abs(pp - b), math.abs(pp - c)
        local pr
        if pa <= pb and pa <= pc then pr = a
        elseif pb <= pc then pr = b
        else pr = c end
        cur[i] = bit.band(src[1 + i] + pr, 0xFF)
      end
    else
      return nil, "PNG 未知 filter=" .. tostring(ft)
    end
  end
  return px, W, H, 1
end

--------------------------------------------------------------------- PPM 读入

-- 只有测试钩子（--ppm 喂文件）还走这条路：grim -t ppm 出的是 P6。
-- 像素紧跟 maxval 后那一个空白字节。字节序 RGB，每像素 3 字节，行间无 padding。
local function read_ppm(path)
  local fd = C.open(path, O_RDONLY)
  if fd < 0 then return nil, "open " .. path .. " failed" end
  local st = ffi.new("uint64_t[1]")
  -- 用 lseek 拿大小：这里借 stat 太啰嗦，直接按 32MB 上限读
  local cap = 32 * 1024 * 1024
  local buf = ffi.new("uint8_t[?]", cap)
  local total = 0
  while total < cap do
    local n = tonumber(C.read(fd, buf + total, cap - total))
    if n <= 0 then break end
    total = total + n
  end
  C.close(fd)
  if total <= 0 then return nil, "read " .. path .. " empty" end

  -- 解析头
  local i = 1
  local function token()
    while i <= total do
      local c = buf[i - 1]
      if c == 35 then                       -- '#'
        while i <= total and buf[i - 1] ~= 10 do i = i + 1 end
      elseif c == 32 or c == 9 or c == 10 or c == 13 then
        i = i + 1
      else
        break
      end
    end
    local s = i
    while i <= total do
      local c = buf[i - 1]
      if c == 32 or c == 9 or c == 10 or c == 13 then break end
      i = i + 1
    end
    return ffi.string(buf + s - 1, i - s)
  end

  local magic = token()
  if magic ~= "P6" then return nil, "不是 P6 PPM（magic=" .. magic .. "）" end
  local W = tonumber(token())
  local H = tonumber(token())
  local maxv = tonumber(token())
  i = i + 1                                  -- 跳过 maxval 后那一个空白
  if not W or not H or not maxv then return nil, "PPM 头解析失败" end
  if maxv ~= 255 then return nil, "只支持 maxval=255（得到 " .. maxv .. "）" end
  if i + W * H * 3 - 1 > total then
    return nil, string.format("PPM 截断：需要 %d 字节，实际 %d", W * H * 3, total - i + 1)
  end
  return buf, W, H, i                               -- i = 第一个像素的下标(1 起)
end

--------------------------------------------------------------------- 统计

local T_MAIN, T_GREEN, T_QR = 0.95, 0.0025, 0.15
local TW, TH = 320, 180

local function round(x, d)
  local m = 10 ^ d
  return math.floor(x * m + 0.5) / m
end

-- 直接把 PPM 抽样成 320x180（最近邻）并统计，等价老版 ffmpeg 的 crop+scale。
-- 老版走 ffmpeg 的双线性，这里最近邻：四态分离度差一个量级，这点差异不影响判定。
-- 裁框：优先跟着微信窗口的 rect 走，没有窗口才退回"整屏正中"。
-- 为什么必须按 rect：主界面把微信放在左半屏（MAIN_SPLIT=0.5），右侧是 lite。
-- 裁正中 = 裁在分界线上，黑像素恒 50%，classify 就永远说 QR —— 2026-12-09
-- 17:16「已经登录还在等扫码」就是这个。跟窗口走，缩略图和点击坐标也才对得上。
local EX_CW, EX_CH = 1280, 720
local last_crop = nil                        -- { ox, oy, cw, ch } 屏幕坐标

local function crop_of(W, H, rect)
  local cw = math.min(EX_CW, W)
  local ch = math.min(EX_CH, H)
  local ox = math.floor((W - cw) / 2)
  local oy = math.floor((H - ch) / 2)
  if rect and (rect.width or 0) >= 200 and (rect.height or 0) >= 200 then
    cw = math.min(rect.width, W)
    ch = math.min(rect.height, H)
    ox = math.max(0, math.min(W - cw, math.floor(rect.x or 0)))
    oy = math.max(0, math.min(H - ch, math.floor(rect.y or 0)))
  end
  return ox, oy, cw, ch
end

local function stats(buf, W, H, base, rect)
  local ox, oy, cw, ch = crop_of(W, H, rect)
  last_crop = { ox = ox, oy = oy, cw = cw, ch = ch }
  local px = ffi.cast("const uint8_t *", buf) + (base - 1)

  local n = TW * TH
  local white, green, dark, gn, gx, gy = 0, 0, 0, 0, 0, 0
  -- 绿像素的包围盒。green_xy 是**算术平均**，散落在整屏的绿点（在线绿点、
  -- 未读圆点、绿头像）平均出来的点没有任何意义，2026-12-09 23:44 就是拿
  -- 这个平均值点到 (638,824) 把登录好的微信点出「退出登录」。
  -- 真正的登录按钮是一块**聚在一起**的矩形，散点包围盒会铺满整屏。
  local gx0, gx1, gy0, gy1 = nil, nil, nil, nil

  local bw, bh = 80, 80
  local bx0 = math.floor((TW - bw) / 2)
  local by0 = math.floor((TH - bh) / 2)
  local cb, cwhite, ct, trans = 0, 0, 0, 0

  for ty = 0, TH - 1 do
    local sy = oy + math.floor(ty * ch / TH)
    local row = sy * W
    local in_band = (ty >= by0 and ty < by0 + bh)
    local prev = nil
    for tx = 0, TW - 1 do
      local sx = ox + math.floor(tx * cw / TW)
      local p = (row + sx) * 3
      local r, g, b = px[p], px[p + 1], px[p + 2]

      if r > 235 and g > 235 and b > 235 then
        white = white + 1
      elseif g > 150 and r < 120 and b > 60 and b < 160 and g - r > 70 and g - b > 40 then
        green = green + 1
        gx = gx + tx
        gy = gy + ty
        gn = gn + 1
        if not gx0 or tx < gx0 then gx0 = tx end
        if not gx1 or tx > gx1 then gx1 = tx end
        if not gy0 or ty < gy0 then gy0 = ty end
        if not gy1 or ty > gy1 then gy1 = ty end
      end
      if r < 60 and g < 60 and b < 60 then dark = dark + 1 end

      -- 中心 80x80 方块：二维码有大量黑白翻转，其余状态基本是纯白
      if in_band and tx >= bx0 and tx < bx0 + bw then
        local gray = (r + g + b) / 3
        if gray < 80 then cb = cb + 1 end
        if gray > 170 then cwhite = cwhite + 1 end
        if prev ~= nil and math.abs(gray - prev) > 60 then trans = trans + 1 end
        prev = gray
        ct = ct + 1
      end
    end
  end

  return {
    white = round(white / n, 4),
    green = round(green / n, 5),
    dark = round(dark / n, 4),
    c_black = round(cb / math.max(ct, 1), 4),
    c_white = round(cwhite / math.max(ct, 1), 4),
    trans = trans,
    cw = cw, ch = ch,                                -- 裁框尺寸 = 微信窗口尺寸
    green_n = gn,
    green_xy = gn > 0 and { round(gx / gn, 1), round(gy / gn, 1) } or nil,
    green_bb = gx0 and { gx0, gy0, gx1, gy1 } or nil,
  }
end

-- feature -> 状态名。顺序有意义：绿色按钮比白色更专属，放最前判。
-- MAIN 的判据不能再是 white > 0.95：那是"整屏正中裁"时期的数。现在按微信窗口
-- 裁，主界面里会话列表/头像/输入区各占一块，白只有 ~0.70。真正的区分点是
-- **没有二维码那种黑白翻转**：c_black≈0（中心 80x80 纯白）且 trans≈0。
-- 二维码页即使二维码很小，中心方块也必然压着它，c_black/trans 都高，所以
-- 放在 QR 之后判也拦得住。
-- 小窗 = 登录页/扫码页，永远不是主界面。这条只能靠几何：登录卡片本身就是
-- 一张纯白底（white≈0.71）、绿色按钮只占 0.0008（低于 T_GREEN 0.0025）、
-- 中心又没有二维码（c_black=0 trans=0）——三个像素条件同时命中老的 MAIN
-- 规则，于是 2026-12-09 17:17 日志里明明停在登录页却报 state=MAIN，脚本
-- 以为已登录，既不点也不报错，人就一直等。主界面由 wx-layout fullscreen，
-- 裁框高度顶满屏幕；登录页 280x380。用尺寸分流，像素只用于分辨登录/扫码。
local function classify(f, H)
  -- 只能「绿 + 不白 + 小窗 + 聚团」才算登录页。2026-12-09 23:44 事故：已登录的主界面
  -- 也有绿色像素（在线绿点/未读圆点/绿头像），green=0.0036 刚过 T_GREEN 0.0025，
  -- 而 white 是 0.992 —— 登录页实测 white 只有 0.380。判成 LOGIN 后脚本按
  -- green_xy 去点，落在左下角头像区，**把已经登录好的微信点出「退出登录」**。
  -- 四道闸，少一条都可能把主界面当登录页去点：
  --   green   有绿色像素（按钮）
  --   white   不够白 —— 登录页 near-white 只有 ~0.38，主界面 0.72~0.99
  --   small   窗口是登录卡片（280x380），主界面由 wx-layout fullscreen 高度顶满
  --   cluster 绿像素挤在一小块 —— 散点平均出来的坐标不能点
  local small = (H and f.ch and f.ch < H * 0.6) and true or false
  local cluster = false
  if f.green_bb then
    local x0, y0, x1, y1 = f.green_bb[1], f.green_bb[2], f.green_bb[3], f.green_bb[4]
    cluster = ((x1 - x0) < TW * 0.45) and ((y1 - y0) < TH * 0.55)
  end
  if f.green > T_GREEN and f.white < 0.85 and small and cluster then return "LOGIN" end
  if f.c_black > T_QR and f.trans > 400 then return "QR" end
  if f.trans > 300 or f.c_black > 0.10 then return "QR" end
  -- 小窗里只有"看得见绿按钮"才算登录页：过渡帧/别的弹窗可能既无绿色也无二维码，
  -- 那条要判 WAIT 继续等，不能塞进 LOGIN（LOGIN 分支要去点 green_xy，
  -- 2026-12-09 17:25 就是 nil 下标崩在 click_login）。
  if H and f.ch and f.ch < H * 0.6 then
    -- 小窗也照样要聚团：过渡帧里零散绿像素平均出来的坐标同样不能点。
    if (f.green_n or 0) > 0 and cluster then return "LOGIN" end
    return "WAIT"
  end
  -- 启动白屏闸：微信刚起来那一两帧整屏近纯白（实测 white=0.9962）且色彩抖动大
  -- （trans=82）—— 那是窗口还没绘制。2026-12-09 23:53 就是这一帧被下面那条
  -- 判成 MAIN 直接退出，等登录页真正画出来脚本已经走人，现象就是「点微信不自动
  -- 点登录」。主界面实测 white≈0.72 且 trans≈0，白屏和主界面靠 white 上界分开。
  if f.white > 0.99 and f.trans > 40 then return "WAIT" end
  if f.white > 0.5 and f.trans < 100 and f.c_black < 0.05 then return "MAIN" end
  if f.white > T_MAIN then return "MAIN" end
  return "WAIT"
end

------------------------------------------------------------------- 绿色按钮

-- 抓屏原图里直接找**微信绿实心按钮**（登录按钮 #07C160 / #1AAD19 一族），
-- 返回它在屏幕上的矩形中心。不走"先裁窗口再统计占比"那套：
-- 2026-12-10 00:08 明明停在登录页（绿按钮就在 (617,546)），窗口裁框算出
-- white=0.992 直接把 `white < 0.85` 那道闸卡死 → 判 WAIT → 一个键都不点。
-- 判据只看几何：绿像素连成一块**实心矩形**（填充率 > 0.45、宽高比 1.5~8），
-- 散落的绿点（在线圆点、绿头像、终端里的绿字）填充率极低，一律不算。
local function find_green_btn(px, W, H, rect)
  local step = W > 1600 and 2 or 1
  -- 只在**微信窗口矩形**里找（2026-12-17 修）：全屏扫会被壁纸里的绿像素
  -- （高达那身青绿）和右栏 lite 的绿字一起算进包围盒 → 包围盒铺满整屏 →
  -- 「绿块尺寸不像按钮」直接返回 nil → 登录页永远判不出 LOGIN（实测
  -- white=0.857/c_black=0.14 落到 QR 分支，一个键都不点）。
  local rx0, ry0, rx1, ry1 = 0, 0, W - 1, H - 1
  if rect and (rect.width or 0) >= 40 and (rect.height or 0) >= 40 then
    rx0 = math.max(0, math.floor(rect.x or 0))
    ry0 = math.max(0, math.floor(rect.y or 0))
    rx1 = math.min(W - 1, rx0 + math.floor(rect.width) - 1)
    ry1 = math.min(H - 1, ry0 + math.floor(rect.height) - 1)
  end
  local rw, rh = rx1 - rx0 + 1, ry1 - ry0 + 1
  local x0, y0, x1, y1, n = nil, nil, nil, nil, 0
  for y = ry0, ry1, step do
    local row = y * W
    for x = rx0, rx1, step do
      local p = (row + x) * 3
      local r, g, b = px[p], px[p + 1], px[p + 2]
      -- 微信绿：G 明显高，R 很低，B 中低（#07C160 = 7,193,96）
      if g > 140 and r < 130 and b < 190 and (g - r) > 60 and (g - b) > 30 then
        n = n + 1
        if not x0 or x < x0 then x0 = x end
        if not x1 or x > x1 then x1 = x end
        if not y0 or y < y0 then y0 = y end
        if not y1 or y > y1 then y1 = y end
      end
    end
  end
  if not x0 then return nil end
  local bw, bh = x1 - x0 + 1, y1 - y0 + 1
  local cells = math.ceil(bw / step) * math.ceil(bh / step)
  local fill = n / math.max(cells, 1)
  local ratio = bw / math.max(bh, 1)
  -- 按钮尺寸随缩放变，给宽区间；纯色块所以填充率高
  -- 上限按**窗口矩形**算（不是整屏）：登录卡片只有 280 宽，按钮就有 167
  -- （60%），拿 rw*0.5（140）卡就把真按钮拒了 —— 2026-12-17 实测这一条
  -- 让 find_green_btn 返回 nil、状态机停在 QR 不点。
  if bw < 40 or bh < 14 or bw > rw or bh > rh * 0.5 then
    return nil, string.format("绿块尺寸不像按钮 %dx%d fill=%.2f", bw, bh, fill)
  end
  if fill < 0.45 then
    return nil, string.format("绿像素不成块 fill=%.2f %dx%d", fill, bw, bh)
  end
  if ratio < 1.5 or ratio > 9 then
    return nil, string.format("绿块宽高比不像按钮 %.1f (%dx%d)", ratio, bw, bh)
  end
  return {
    x = math.floor((x0 + x1) / 2), y = math.floor((y0 + y1) / 2),
    w = bw, h = bh, x0 = x0, y0 = y0, x1 = x1, y1 = y1, fill = round(fill, 2),
  }
end

local function fmt(f)
  return string.format("white=%.3f green=%.4f c_black=%.3f trans=%d",
                       f.white, f.green, f.c_black, f.trans)
end

--------------------------------------------------------------------- 抓一帧

local last_frame = nil       -- 复用缓冲，别每帧 new 32MB

-- 抓屏一律走**系统默认截图**：grim 不带 -o，抓合成器当前默认输出。
-- 2026-12-09 23:59 事故：写死 `-o HDMI-A-1`，lite-pane 那个 sway 起来之后
-- 每帧都 rc=1（登录页明明画好了），状态机永远拿到 ERROR，一个键都不发 ——
-- 现象就是「点微信不自动点登录」。默认输出名/输出集随合成器变，交给 grim 自己挑。
-- 只有默认抓失败时才退回点名抓一次（单输出场景两者等价，留着兼容老环境）。
-- 抓屏成功 = rc=0 **且** 文件真的有内容（旧图残留 / 半张图都不算）
local function shot_ok(dest)
  local fh = io.open(dest, "rb")
  if not fh then return false end
  local n = fh:seek("end")
  fh:close()
  return n and n > 1024
end

local function grab_frame(dest)
  os.remove(dest)
  -- 只调 shot.sh（它自己选档：desktop app.capture / wayland grim / grabplane）。
  -- ensure_wl() 仍然先拉一次：grim 那档要 WAYLAND_DISPLAY，shot.sh 会扫
  -- /run/user/*/wayland-*，但把 env 指好能让它少扫一圈；成本是一次 connect。
  ensure_wl()
  local rc = run({ SHOT, dest }, true)
  if rc == 0 and shot_ok(dest) then return true end
  return nil, string.format("抓屏失败：%s rc=%s", SHOT, tostring(rc))
end

local function probe_frame(W0, H0, ppm_in)
  local path = ppm_in or FRAME_TMP
  if not ppm_in then
    local ok, err = grab_frame(path)
    if not ok then return { state = "ERROR", error = err } end
  end
  -- 抓屏是 PNG，喂进来的测试文件可能是 P6：按魔数分派
  local fh = io.open(path, "rb")
  local magic = fh and fh:read(4) or ""
  if fh then fh:close() end
  local buf, W, H, base
  if magic:sub(1, 1) == "\137" then
    buf, W, H, base = read_png(path)
  else
    buf, W, H, base = read_ppm(path)
  end
  if not buf then return { state = "ERROR", error = W } end     -- 失败时 W 是错误串
  last_frame = buf
  -- 有微信窗口就按它的 rect 裁（主界面在左半屏，裁正中必误判），没有才退回正中
  local win = wechat_win()
  local f = stats(buf, W, H, base, win and win.rect or nil)
  -- 绿按钮直接在**原图**上找，坐标就是屏幕坐标，不经过裁框缩放
  local px = ffi.cast("const uint8_t *", buf) + (base - 1)
  f.btn = find_green_btn(px, W, H, win and win.rect or nil)
  local st = classify(f, H)
  -- 找到实心绿按钮 = 登录页，这条压过一切像素占比判定（占比那套在 1440p 上
  -- 已经被窗口白底带偏过一次：white=0.992 卡住 white<0.85 的闸）
  if f.btn then st = "LOGIN" end
  return { state = st, features = f, W = W, H = H }
end

--------------------------------------------------------------------- uinput 键盘

-- 一次性创建设备，整个流程共用。3.5s 的等待是实测值：更早发的事件会被丢掉。
-- 结构按内核 UAPI 的正确布局来（input_id 在前、name[80] 在后、ff_effects_max 收尾），
-- 老 py 版把 name 写在前面，靠内核宽容才活下来。
local UI_SET_EVBIT, UI_SET_KEYBIT, UI_DEV_CREATE, UI_DEV_DESTROY =
  0x40045564, 0x40045565, 0x5501, 0x5502
local EV_SYN, EV_KEY = 0, 1
local KEYS = { TAB = 15, ENTER = 28, ESC = 1, SPACE = 57 }

local KeyDev = {}
KeyDev.__index = KeyDev

function KeyDev.new(dry)
  return setmetatable({
    fd = -1,
    dry = dry,
    delay = tonumber(os.getenv("WX_KEY_DELAY") or "") or 3.5,
  }, KeyDev)
end

function KeyDev:open()
  if self.fd >= 0 then return true end
  local fd = C.open("/dev/uinput", O_WRONLY)
  if fd < 0 then
    log("uinput: 打不开 /dev/uinput")
    return false
  end
  C.ioctl(fd, UI_SET_EVBIT, EV_KEY)
  for _, code in pairs(KEYS) do C.ioctl(fd, UI_SET_KEYBIT, code) end

  local setup = ffi.new("struct uinput_setup[1]")   -- 用数组：cdata 结构体不能直接转整数
  setup[0].id.bustype = 0x03        -- BUS_USB
  setup[0].id.vendor = 0x1234
  setup[0].id.product = 0x7779
  setup[0].id.version = 1
  ffi.copy(setup[0].name, "wx-login-key", 12)
  setup[0].ff_effects_max = 0
  local rc = C.ioctl(fd, 0x405c5503,                 -- UI_DEV_SETUP
                     ffi.cast("uintptr_t", setup))
  if rc < 0 then log("uinput: UI_DEV_SETUP rc=%d（继续，老版也没设）", rc) end
  if C.ioctl(fd, UI_DEV_CREATE, 0) < 0 then
    log("uinput: UI_DEV_CREATE 失败")
    C.close(fd)
    return false
  end
  sleep(self.delay)
  self.fd = fd
  return true
end

function KeyDev:ev(t, c, v)
  local e = ffi.new("struct input_event")
  e.tv_sec, e.tv_usec = 0, 0
  e.type, e.code, e.value = t, c, v
  C.write(self.fd, e, ffi.sizeof(e))
end

function KeyDev:press(name, gap)
  gap = gap or 0.12
  if self.dry then
    log("dry: 本应按下 %s", name)
    return true
  end
  if not self:open() then return false end
  local code = KEYS[name:upper()]
  if not code then log("uinput: 不认识的键 %s", name) return false end
  self:ev(EV_KEY, code, 1)
  self:ev(EV_SYN, 0, 0)
  sleep(gap)
  self:ev(EV_KEY, code, 0)
  self:ev(EV_SYN, 0, 0)
  sleep(gap)
  return true
end

function KeyDev:close()
  if self.fd < 0 then return end
  C.ioctl(self.fd, UI_DEV_DESTROY, 0)
  C.close(self.fd)
  self.fd = -1
end

--------------------------------------------------------------------- 指针 + 点登录

-- 绝对定位。缩略图坐标 -> 屏幕坐标由调用方换算好。
local function move_pointer(W, H, x, y)
  x = math.max(0, math.min(W - 1, math.floor(x + 0.5)))
  y = math.max(0, math.min(H - 1, math.floor(y + 0.5)))
  return sway_cmd(string.format("seat seat0 cursor set %d %d", x, y))
end

-- 缩略图 tw x th 对应屏幕上的 crop 区域 (ox,oy,cw,ch)
local function click_login(W, H, f, dry)
  local sx, sy
  if f.btn then
    -- 原图实心绿块的中心，已经是屏幕坐标，不用再换算
    sx, sy = f.btn.x, f.btn.y
  else
    if not f.green_xy then return nil, "没找到绿色登录按钮" end
    local gx, gy = f.green_xy[1], f.green_xy[2]
    -- 必须用 stats 那一帧存下的裁框，否则窗口不在正中时点偏
    local c = last_crop or { ox = math.floor((W - math.min(1280, W)) / 2),
                             oy = math.floor((H - math.min(720, H)) / 2),
                             cw = math.min(1280, W), ch = math.min(720, H) }
    local ox, oy, cw, ch = c.ox, c.oy, c.cw, c.ch
    sx = ox + gx * cw / TW
    sy = oy + gy * ch / TH
  end
  if not dry then
    -- 真点击。2026-12-09 实测：微信 4.x 的「登录」按钮不吃 sway 的
    -- 「光标悬停 + uinput ENTER」那套（swaymsg cursor press 也无效），
    -- 只有 vmouse 的绝对坐标指针 + BTN_LEFT 能点进去。走 wxmouse.lua：
    -- 常驻 vmoused 在跑就直接投指令（热设备，立刻生效），没在跑它自建。
    spawn({ "/usr/local/bin/luajit", SCRIPT .. "/wxmouse.lua",
            "click", tostring(math.floor(sx + 0.5)), tostring(math.floor(sy + 0.5)) })
    sleep(0.6)
  end
  return sx, sy
end

--------------------------------------------------------------------- 启动

local function wechat_argv()
  return { "dbus-run-session", "--", "sway", "-c", "/opt/desktop/wechat.conf" }
end

-- 和桌面入口同一条命令（config.lua 的 wechat cmd），不是另起一套。
local function launch()
  local argv = wechat_argv()
  log("launch: %s", table.concat(argv, " "))
  if not spawn(argv) then return false end
  for _ = 1, 40 do
    sleep(0.5)
    if wechat_win() then return true end
  end
  return false
end

--------------------------------------------------------------------- 主流程

local EVENTS = {}

local function atexit_code(code)
  logfh = logfh and (logfh:close() or nil)
  os.exit(code)
end

local function main(argv)
  local as_json, only_state, do_launch, dry, keytest = false, false, false, false, false
  local timeout, scan_timeout, ppm_in = 240.0, 180.0, nil
  do
    local i = 1
    while argv[i] do
      local a = argv[i]
      if a == "--json" then as_json = true
      elseif a == "--state" then only_state = true
      elseif a == "--launch" then do_launch = true
      elseif a == "--dry" then dry = true
      elseif a == "--timeout" then timeout = tonumber(argv[i + 1]) or timeout; i = i + 1
      elseif a == "--scan-timeout" then scan_timeout = tonumber(argv[i + 1]) or scan_timeout; i = i + 1
      elseif a == "--ppm" then ppm_in = argv[i + 1]; i = i + 1
      elseif a == "--keytest" then keytest = true
      elseif a == "-h" or a == "--help" then
        io.write("wx-login.lua [--state|--json|--launch|--dry] [--timeout S] ",
                 "[--scan-timeout S] [--ppm F.ppm]\n")
        return 0
      end
      i = i + 1
    end
  end

  local function emit(kind, kw)
    local rec = { t = round(os.time() + (os.clock() % 1), 3), event = kind }
    for k, v in pairs(kw or {}) do rec[k] = v end
    EVENTS[#EVENTS + 1] = rec
    if not as_json then
      io.write(jenc(rec), "\n")
      io.stdout:flush()
    end
  end

  -- 单实例：另一个 wx-login 在跑会串帧，**真点击时直接退出**。
  -- 2026-12-09 事故：锁失败只警告，两个实例对着同一光标各点一下，
  -- 把已登录的微信连点回「登录页」（17:15:23 click x=680 y=824）。
  -- dry/only_state 不点屏幕，放行。
  local lk = C.open(LOCKFILE, O_WRONLY + O_CREAT, 384)      -- 0600
  if lk >= 0 and not (dry or only_state) then
    if C.flock(lk, LOCK_EX + LOCK_NB) ~= 0 then
      log("error: 另一个 wx-login 正在跑，退出（双实例互点会掉登录）")
      emit("result", { ok = false, code = 4, state = "BUSY", msg = "另一个 wx-login 在跑" })
      return 4
    end
  end

  -- 等 sway 起来：这条链路被「点微信」在 wx-session.sh 之前就拉起了，
  -- 那时 wayland-1/sway-ipc 还不存在，早退就是 code=5 NOAPP（实测踩过）。
  -- --ppm 是离线自验（喂一张现成图，本机没有 sway）：不等待
  local wait_s = ppm_in and 0 or tonumber(os.getenv("WX_WAIT") or "90")
  local sway_ok = sway_connect()
  local waited = 0
  while not sway_ok and waited < wait_s do
    sleep(1)
    waited = waited + 1
    sway_ok = sway_connect()
  end
  if waited > 0 then log("sway: 等了 %d 秒才连上", waited) end
  if not sway_ok then
    log("sway: 连不上（SWAYSOCK 找不到），微信窗口与抓屏都做不了")
  end

  -- 窗口再等一等：sway 刚起来的那 1 秒 wechat 还没 map 完，
  -- 立刻判 NOAPP 就白跑（同 sway 那条，实测踩过）。
  local win = wechat_win()
  local wwaited = 0
  local win_wait = ppm_in and 0 or 60
  while not win and wwaited < win_wait do
    sleep(1)
    wwaited = wwaited + 1
    win = wechat_win()
  end
  if wwaited > 0 and win then log("wechat 窗口等了 %d 秒", wwaited) end
  if not win and ppm_in then
    log("--ppm 离线自验：没有 sway 窗口，按整屏正中裁剪统计")
  end
  if not win and not ppm_in then
    if do_launch then
      emit("launch")
      if not launch() then
        emit("result", { ok = false, code = 5, state = "NOAPP", msg = "微信没起来" })
        return 5
      end
      win = wechat_win()
    end
    if not win then
      emit("result", { ok = false, code = 5, state = "NOAPP",
                       msg = "微信没运行（加 --launch 可拉起）" })
      return 5
    end
  end

  local key = KeyDev.new(dry)

  -- --keytest：只验证 uinput 键盘能否建成 + 按得动，不碰微信
  if keytest then
    local ok = key:open()
    local names = {}
    local d = C.opendir("/dev/input")
    if d ~= nil then
      while true do
        local e = C.readdir(d)
        if e == nil then break end
        local n = ffi.string(e.d_name)
        if n:match("^event") then names[#names + 1] = n end
      end
      C.closedir(d)
    end
    table.sort(names)
    log("keytest: open=%s events=%s", tostring(ok), table.concat(names, ","))
    key:close()
    return ok and 0 or 4
  end
  local last, st, W, H = nil, nil, nil, nil
  local main_hits = 0
  local deadline = os.time() + timeout
  local clicked = 0

  -- 阶段一：拿到一个确定的状态（必要时点 Log In）
  while os.time() < deadline do
    -- 摆位放在抓屏**之前**：微信登录页必须先在左列正中（浮窗 280x380），
    -- probe_frame 才能按它的 rect 裁出小窗 → classify 才认得出 LOGIN。
    -- 首帧若还没摆，窗口是按全屏居中的默认位置（1140,530），裁框就偏了。
    if not ppm_in then place_win(wechat_win()) end
    local s = probe_frame(W, H, ppm_in)
    if s.state == "ERROR" then
      emit("error", { msg = s.error })
      sleep(1.0)
    else
      st, W, H = s.state, s.W, s.H
      if st ~= "MAIN" then main_hits = 0 end
      local f = s.features
      if st ~= last then
        emit("state", { state = st, feat = f })
        log("state=%s %s (%dx%d)", st, fmt(f), W, H)
        last = st
      end

      if st == "MAIN" then
        -- 单帧 MAIN 不算数：过渡帧（白屏/淡入）也会命中主界面判据。连中两帧
        -- 才收工，中间隔 1 秒，真主界面稳得住，过渡帧会掉回 WAIT。
        main_hits = main_hits + 1
        if main_hits >= 2 or only_state then
          if not ppm_in then settle_main() end
          emit("result", { ok = true, code = 0, state = "MAIN", msg = "已进入主界面" })
          key:close()
          return 0
        end
        sleep(1.0)
      elseif st == "LOGIN" then
        if only_state then
          emit("result", { ok = true, code = 0, state = "LOGIN", msg = "可一键登录（未执行）" })
          key:close()
          return 0
        end
        if clicked >= 3 then
          emit("error", { msg = "点了 3 次仍是 LOGIN，停手" })
          break
        end
        clicked = clicked + 1
        local x, y = click_login(W, H, f, dry)
        emit("click", { attempt = clicked, x = round(x, 1), y = round(y, 1),
                        dry = dry, green_xy = f.green_xy })
        if dry then
          emit("result", { ok = true, code = 0, state = "LOGIN",
                           msg = "dry：只算坐标，不点不动" })
          key:close()
          return 0
        end
        -- 真点击已经在 click_login 里发完（wxmouse 绝对指针 + BTN_LEFT），
        -- 这里先等画面刷新再看状态；仍是 LOGIN 才补 ENTER（见下方兜底）。
        sleep(2.0)
        local s2 = probe_frame(W, H, ppm_in)
        if s2.state and s2.state ~= "LOGIN" and s2.state ~= "ERROR" then
          emit("state", { state = s2.state, feat = s2.features })
          st, last, W, H = s2.state, s2.state, s2.W, s2.H
          break
        end
        -- 指针兜底：2026-12-10 实测 sway 会话里 lite-vmouse 的指针事件整场被吞
        -- （sway 启动时设备已存在；热插拔才恢复；swaymsg input events 重登记无效），
        -- 而 uinput 键盘一直好使 —— LOGIN 页默认焦点就在「登录」上，直接 ENTER。
        -- 只在探测仍是 LOGIN 时补，绝不进 WAIT 页补（WAIT 页 ENTER 会点到「取消」）。
        if s2.state == "LOGIN" then
          -- box 身份打不开 /dev/uinput（root 0600），键盘只能借常驻 root vmoused：
          -- wxmouse.lua enter 投 /tmp/vmouse.cmd，由 vmoused 真发 EV_KEY。
          spawn({ "/usr/local/bin/luajit", SCRIPT .. "/wxmouse.lua", "enter" })
          sleep(2.0)
          local s3 = probe_frame(W, H, ppm_in)
          emit("enter", { msg = "指针没反应，改用键盘 ENTER", state = s3.state })
          if s3.state and s3.state ~= "LOGIN" and s3.state ~= "ERROR" then
            st, last, W, H = s3.state, s3.state, s3.W, s3.H
            break
          end
        end
      elseif st == "QR" then
        emit("scan", { msg = "画面是二维码，需要手机微信扫码" })
        if only_state then
          emit("result", { ok = true, code = 2, state = "QR", msg = "等待扫码" })
          key:close()
          return 2
        end
        -- 等人扫，盯着画面
        local sd = os.time() + scan_timeout
        local moved = false
        while os.time() < sd do
          sleep(3.0)
          local s2 = probe_frame(W, H, ppm_in)
          if s2.state and s2.state ~= "QR" and s2.state ~= "ERROR" then
            emit("state", { state = s2.state, feat = s2.features })
            st, last, W, H = s2.state, s2.state, s2.W, s2.H
            moved = true
            break
          end
        end
        if not moved then
          emit("result", { ok = false, code = 2, state = "QR",
                           msg = string.format("%.0fs 内没等到扫码", scan_timeout) })
          key:close()
          return 2
        end
        break
      elseif st == "WAIT" then
        if only_state then
          emit("result", { ok = true, code = 3, state = "WAIT", msg = "等手机确认" })
          key:close()
          return 3
        end
        sleep(1.5)
      else
        sleep(1.0)
      end
    end
  end

  -- 阶段二：等主界面（手机确认可能要几十秒）
  if st ~= "MAIN" then
    emit("wait", { state = st, msg = "等手机上点确认" })
    while os.time() < deadline do
      -- 摆位每 0.1s 一次、抓屏探测仍是 2s 一次。
      -- 登录成功那一刻 Qt 先把自己撑成主界面尺寸，位置却还停在左列正中
      -- （500,530）→ 以前摆位跟着 2s 的抓屏轮询走，用户看到的就是
      -- 「几秒后窗口才靠左对齐、中间压着 lite」（2026-12-19 报的回归）。
      for _ = 1, 20 do
        if not ppm_in then place_win(wechat_win()) end
        sleep(0.1)
      end
      local s2 = probe_frame(W, H, ppm_in)
      st = s2.state
      if st ~= last then
        emit("state", { state = st, feat = s2.features })
        last = st
      end
      if st == "MAIN" then
        if not ppm_in then settle_main() end
        emit("result", { ok = true, code = 0, state = "MAIN", msg = "已进入主界面" })
        key:close()
        return 0
      end
    end
  end

  -- 点了按钮、画面已到 MAIN：这就是成功，别报「超时」。
  -- （2026-12-09 实测踩过：break 出循环后 last=MAIN 却走到这里，ok=false 骗人）
  if st == "MAIN" then
    if not ppm_in then settle_main() end
    emit("result", { ok = true, code = 0, state = "MAIN", msg = "已进入主界面" })
    key:close()
    return 0
  end

  local codes = { MAIN = 0, QR = 2, WAIT = 3 }
  local code = codes[st] or 4
  emit("result", { ok = false, code = code, state = st,
                   msg = "超时，最后状态 " .. tostring(st) })
  key:close()
  return code
end

local argv = {}
if arg then for i = 1, #arg do argv[i] = arg[i] end end

local code = main(argv)
if not os.getenv("WX_LOGIN_JSON") then
  for _, a in ipairs(argv) do
    if a == "--json" then
      io.write(jenc({ code = code, events = EVENTS }), "\n")
      io.stdout:flush()
      break
    end
  end
end
if swayfd then C.close(swayfd) end
atexit_code(code)

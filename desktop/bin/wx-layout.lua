#!/usr/bin/env luajit
-- wx-layout.lua —— 微信窗口摆位：登录框居中，主界面全屏（LuaJIT + FFI，零子进程）
--
-- 取代已被删掉的 wx-layout.py：老版每条命令 fork 一次 `swaymsg`，一轮轮询要 3~4 个
-- 子进程；这里直接说 sway 的 i3-ipc 协议（unix socket 上 6 字节 magic "i3-ipc"
-- + u32 len + u32 type + JSON 载荷），一个常驻连接走完，逻辑与输出逐行不变。
-- 常驻内存 ~5M，只依赖 PATH 里的 luajit。
--
-- 为什么不用 sway 的 for_window fullscreen enable：
--   那条规则在 map 那一瞬执行，此时 Wayland 客户端还没报出最终 committed size
--   （实测是 280x380 的登录页），sway 把 fullscreen_mode 记成 1 但 container 的
--   rect 停在小窗；等它按 output 铺满时，登录页里的二维码/按钮被摊到 2560x1440
--   的大画布上，人眼找不着。登录框就该按自己的尺寸待在屏幕正中间。
--
-- 判据（只看窗口尺寸，不抓屏、不 OCR）：
--   小窗（w<800 且 h<600）= 登录页 → fullscreen disable + move 居中，尺寸不动
--   大窗                   = 主界面 → fullscreen enable（原来的直投体验）
-- 实测：登录页 280x380；主界面启动参数 --window-size=1280,720。
--
-- 为什么不像更老的 wx-center.py 那样 resize 1280x720：
--   登录页被 resize 后 Electron 会把内容重排，二维码周围的留白全变，登录框看着
--   是"放大"了但仍然不是它该有的样子；而且 resize 与 fullscreen 抢 configure，
--   会来回抖。这里只在尺寸真的变了的时候动手，稳定后不动。
--
-- 为什么常驻 5 分钟而不是稳定就退：
--   登录页会停很久（等人扫码）。脚本退早了，扫码完主界面起来就没人把它全屏。
--
-- 用法：
--   wx-layout.lua                  正常跑，常驻（DEADLINE=0）
--   wx-layout.lua --deadline 3     缩短观察窗口（自测用）
--   wx-layout.lua --dry            只判定不下发（探针；不改窗口状态）
-- 环境变量：WX_LAYOUT_OUT（默认 HDMI-A-1）、WX_LAYOUT_DEADLINE（默认 0=常驻）、
--           SWAYSOCK（不设则扫 /run/user/*/sway-ipc.*.sock）

local ffi = require("ffi")

ffi.cdef [[
typedef struct DIR DIR;
struct dirent {
  unsigned long d_ino;
  long d_off;
  unsigned short d_reclen;
  unsigned char d_type;
  char d_name[256];
};
struct sockaddr_un { unsigned short sun_family; char sun_path[108]; };
int socket(int domain, int type, int protocol);
int connect(int fd, const struct sockaddr_un *addr, unsigned int len);
long send(int fd, const void *buf, unsigned long n, int flags);
long recv(int fd, void *buf, unsigned long n, int flags);
int close(int fd);
DIR *opendir(const char *name);
struct dirent *readdir(DIR *d);
int closedir(DIR *d);
int usleep(unsigned int usec);
]]

local C = ffi.C
local AF_UNIX, SOCK_STREAM = 1, 1

local OUT = os.getenv("WX_LAYOUT_OUT") or "HDMI-A-1"
local SMALL_W, SMALL_H = 800, 600
-- 主界面占屏宽比例：右边那一窄条留给 lite 侧栏（foot，app_id=lite）。
-- wechat.conf 里对应一条 `[app_id=lite] ... 50 ppt ...`，两边必须是同一个数。
local MAIN_SPLIT = tonumber(os.getenv("WX_MAIN_SPLIT") or "") or 0.5

-- 参数
local DRY, DEADLINE = false, tonumber(os.getenv("WX_LAYOUT_DEADLINE") or "") or 0
do
  local i = 1
  while arg and arg[i] do
    if arg[i] == "--dry" then
      DRY = true
    elseif arg[i] == "--deadline" then
      DEADLINE = tonumber(arg[i + 1]) or DEADLINE
      i = i + 1
    end
    i = i + 1
  end
end

local function log(fmt, ...)
  print(string.format(fmt, ...))
  io.stdout:flush()
end

--------------------------------------------------------------------- i3-ipc

local MAGIC = "i3-ipc"
local RUN_COMMAND, GET_TREE = 0, 4

local function u32le(n)
  n = math.floor(n)
  return string.char(n % 256, math.floor(n / 256) % 256,
                     math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function rd_u32(s, i)
  local a, b, c, d = s:byte(i, i + 3)
  return a + b * 256 + c * 65536 + d * 16777216
end

-- 扫 /run/user/* 找 sway-ipc.<pid>.sock（不依赖 shell）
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

-- 盒上没有 lua-cjson（盒上 luajit 的 package.path 里没有），
-- 自己写个够用的解码器：tree 里只会出现对象/数组/字符串/数字/布尔/null。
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
      if cp >= 0xD800 and cp <= 0xDBFF then -- 代理对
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
  if c == 123 then -- {
    local obj, key = {}, nil
    i = skip_ws(s, i + 1)
    if s:byte(i) == 125 then return obj, i + 1 end
    while true do
      i = skip_ws(s, i)
      if s:byte(i) ~= 34 then return obj, i end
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
  elseif c == 91 then -- [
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
  elseif c == 116 then -- true
    return true, i + 4
  elseif c == 102 then -- false
    return false, i + 5
  elseif c == 110 then -- null
    return nil, i + 4
  else
    local j = i
    while true do
      local d = s:byte(j)
      if d == nil then break end
      if (d >= 48 and d <= 57) or d == 45 or d == 43 or d == 46 or d == 101 or d == 69 then
        j = j + 1
      else
        break
      end
    end
    return tonumber(s:sub(i, j - 1)), j
  end
end

local function json_decode(s)
  local v = decode_value(s, 1)
  return v
end

--------------------------------------------------------------------- 摆位

local fd = nil

local last_err_at, last_err_msg = 0, nil
local function connect_sway()
  local path = os.getenv("SWAYSOCK")
  if not path or path == "" then path = scan_sock() end
  if not path then return false end
  local err
  fd, err = sock_connect(path)
  if not fd then
    -- 限流：sway 死掉后 0.5s 一轮重连，实测刷出 2788 行同样的报错，
    -- 把 /tmp/desktop-launch.log 冲得没法看。同样的错 10 秒最多一行。
    local now = os.time()
    if err ~= last_err_msg or now - last_err_at >= 10 then
      io.stderr:write(err .. "\n")
      last_err_at, last_err_msg = now, err
    end
    return false
  end
  return true
end

local function get_tree()
  if not fd and not connect_sway() then return nil end
  local ok = ipc_send(fd, GET_TREE)
  if not ok then return nil end
  local body = ipc_recv(fd)
  if not body then
    C.close(fd)
    fd = nil
    -- 重连一次：sway 重载/重登会换 socket
    if connect_sway() then
      if ipc_send(fd, GET_TREE) then body = ipc_recv(fd) end
    end
  end
  if not body then return nil end
  return json_decode(body)
end

local function sway_cmd(cmd)
  if not fd and not connect_sway() then return false end
  if not ipc_send(fd, RUN_COMMAND, cmd) then return false end
  local body = ipc_recv(fd)
  if not body then return false end
  local r = json_decode(body)
  return type(r) == "table" and type(r[1]) == "table" and r[1].success == true
end

-- 找 (output rect, 微信 con, 有没有 lite 侧栏)
local function find(tree)
  local irect, hit, has_lite
  local function walk(n)
    if type(n) ~= "table" then return end
    if n.type == "output" and n.name == OUT and not irect then irect = n.rect end
    if n.app_id == "wechat" and not hit then hit = n end
    if n.app_id == "lite" then has_lite = true end
    if type(n.nodes) == "table" then
      for _, c in ipairs(n.nodes) do walk(c) end
    end
    if type(n.floating_nodes) == "table" then
      for _, c in ipairs(n.floating_nodes) do walk(c) end
    end
  end
  walk(tree)
  return irect, hit, has_lite
end

local end_at = DEADLINE > 0 and (os.time() + DEADLINE) or 0
local last = nil          -- 上一次成功达成的状态，只用来决定"要不要打这行日志"
local next_send = 0       -- 命令节流：最多每 2 秒下一次，别像老版那样 0.5s 刷

while DEADLINE <= 0 or os.time() < end_at do
  local tree = get_tree()
  local orect, con, has_lite = find(tree or {})
  local ow, oh = orect and orect.width, orect and orect.height
  -- 只有 lite 侧栏真在的时候才让出右边那一窄条；没有侧栏（没装 foot、或者侧栏
  -- 已经退出）微信照旧铺满全屏，别白留一条黑边。
  local colw = (has_lite and ow) and math.floor(ow * MAIN_SPLIT) or ow
  if con and con.rect and ow and oh then
    local r = con.rect
    local fs = (con.fullscreen_mode or 0) ~= 0
    local cmds = {}

    if r.width < SMALL_W and r.height < SMALL_H then
      -- 登录页：按自己的尺寸待在正中，不 resize
      local tx = math.floor((colw - r.width) / 2)
      local ty = math.floor((oh - r.height) / 2)
      if r.x ~= tx or r.y ~= ty or fs then
        if fs then cmds[#cmds + 1] = "[app_id=wechat] fullscreen disable" end
        cmds[#cmds + 1] = "[app_id=wechat] floating enable"
        cmds[#cmds + 1] = string.format("[app_id=wechat] move absolute position %d %d", tx, ty)
        if last ~= "center" then
          log("%slogin-centered %dx%d @ %d,%d (out %dx%d)", DRY and "dry: " or "",
              r.width, r.height, tx, ty, ow, oh)
          last = "center"
        end
      else
        last = "center"
      end
    else
      -- 主界面：左栏铺满高度，右侧 MAIN_SPLIT 之外留给 lite 侧栏
      -- （/opt/desktop/bin/lite-pane.sh 起的 foot，wechat.conf 里定位到右边）。
      -- 为什么不再 fullscreen：微信独占屏幕时 lite 无处可去 —— 桌面被挂起，
      -- VT1 又被 sway 的主 plane 盖着，消息只能投给看不见的 pty。
      local ww = colw
      if r.x ~= 0 or r.y ~= 0 or r.width ~= ww or r.height ~= oh or fs then
        if fs then cmds[#cmds + 1] = "[app_id=wechat] fullscreen disable" end
        cmds[#cmds + 1] = string.format("[app_id=wechat] resize set %d %d", ww, oh)
        cmds[#cmds + 1] = "[app_id=wechat] move absolute position 0 0"
        if last ~= "main" then
          log("%smain-split %dx%d @0,0 (was %dx%d @ %d,%d, out %dx%d)", DRY and "dry: " or "",
              ww, oh, r.width, r.height, r.x, r.y, ow, oh)
          last = "main"
        end
      else
        last = "main"
      end
    end

    if cmds and #cmds > 0 and not DRY and os.time() >= next_send then
      for _, c in ipairs(cmds) do sway_cmd(c) end
      next_send = os.time() + 2
    end
    if DRY and cmds and #cmds > 0 then
      log("dry: would run %d cmd(s): %s", #cmds, cmds[1])
    end
  end
  C.usleep(500000)   -- 0.5s 轮询（同老版 time.sleep(0.5)）
end

log("wx-layout exit (last=%s deadline=%d)", tostring(last), DEADLINE)
if fd then C.close(fd) end

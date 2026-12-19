#!/usr/bin/env luajit
-- vmoused.lua —— 常驻虚拟鼠标/键盘（LuaJIT + FFI，取代 vmoused.py）
--
-- 为什么必须常驻：这台机器上「每次新建 uinput 设备再点」会被 wlroots 当成新设备
-- 热插拔，指针状态随时序漂移，时灵时不灵；常驻一个设备、把它养着，点击才稳定。
-- 所以本进程只做三件事：建一次设备、盯 /tmp/vmouse.cmd、按行执行。
--
-- 指令协议（与 py 版逐字兼容，boxclick.lua 靠它）：
--   move X Y            移指针
--   click X Y           左键单击（先 move 再 press）
--   dclick X Y          左键双击
--   right X Y           右键
--   wheel X Y N         N>0 向下滚 N 格，N<0 向上
--   type  TEXT          逐字符键入 ASCII（含大写/符号 shift 处理）
--   enter               回车
-- 一行一条，追加到 /tmp/vmouse.cmd；本进程读完就把文件截断（队列即文件内容）。
--
-- 唤醒方式：inotify 盯文件 + poll(1000ms) 兜底。py 版是 0.1s 死轮询（每秒 10 次
-- open/read 一个空文件），这里改成事件驱动，空闲时一次 poll 阻塞 1 秒、零 syscall。
--
-- 用法：
--   vmoused.lua              跑常驻（日志到 stdout，启动脚本重定向到 /tmp/vmoused.log）
--   vmoused.lua --dev-check  建一次设备，打印它的 evdev 能力位，然后退出（自测用）
--   vmoused.lua --exec 'cmd' 建一次设备，执行一行指令就退出（等价单发）
--
-- 环境变量：VM_W / VM_H（屏幕尺寸，默认 2560x1440）、VM_CMD（队列文件，
--           默认 /tmp/vmouse.cmd）、VM_DELAY（设备建后等待，默认 1.2s）

local ffi = require("ffi")
local C = ffi.C

local SCRIPT = (arg and arg[0] or "vmoused.lua"):match("^(.*)/") or "."
local V = assert(loadfile(SCRIPT .. "/vmouse.lua"))()

ffi.cdef [[
typedef unsigned long size_t;
struct pollfd { int fd; short events; short revents; };
int poll(struct pollfd *fds, unsigned long nfds, int timeout);
int inotify_init1(int flags);
int inotify_add_watch(int fd, const char *path, unsigned int mask);
long read(int fd, void *buf, size_t n);
int unlink(const char *path);
int access(const char *path, int mode);
int chmod(const char *path, unsigned int mode);
int open(const char *path, int flags, unsigned int mode);
int close(int fd);
int truncate(const char *path, long len);
]]

local W        = tonumber(os.getenv("VM_W") or "") or 2560
local H        = tonumber(os.getenv("VM_H") or "") or 1440
local CMD      = os.getenv("VM_CMD") or "/tmp/vmouse.cmd"
local DELAY    = tonumber(os.getenv("VM_DELAY") or "") or 1.2
local NAME     = "lite-vmouse"

local POLLIN = 0x001
local IN_MODIFY, IN_CLOSE_WRITE, IN_ATTRIB, IN_MOVE_SELF, IN_DELETE_SELF =
  0x00000002, 0x00000008, 0x00000004, 0x00000800, 0x00000400
local O_NONBLOCK = 0x800
local O_RDONLY = 0

-- LuaJIT 是 5.1 语义：没有 string.split、没有 // 和位运算符，自己补
local function split(s, sep)
  local out = {}
  for field in (s .. (sep or " ")):gmatch("([^" .. (sep or " ") .. "]*)" .. (sep or " ")) do
    out[#out + 1] = field
  end
  -- 上面会把连续空格拆成空串，过滤掉
  local r = {}
  for _, v in ipairs(out) do if v ~= "" then r[#r + 1] = v end end
  return r
end

local bit = require("bit")
local band, rshift, bxor = bit.band, bit.rshift, bit.bxor

local t0 = os.time()
local function log(fmt, ...)
  local msg = fmt
  if select("#", ...) > 0 then msg = string.format(fmt, ...) end
  io.stdout:write(string.format("[%s +%ds] %s\n",
    os.date("%H:%M:%S"), os.time() - t0, msg))
  io.stdout:flush()
end

--------------------------------------------------------------------- 设备

local dev, derr = V.device{ name = NAME, W = W, H = H, delay = DELAY,
                           pointer = true, button = true, keys = true, wheel = true }
if not dev then
  log("设备创建失败：%s", tostring(derr))
  os.exit(1)
end

--------------------------------------------------------------------- 设备能力自检

-- 从 /proc/bus/input/devices 里捞我们这台设备，回 evdev 的 Handlers / EV / KEY / ABS。
-- 用来证明「BTN_LEFT 到底有没有被内核接受」—— 少一位不会报错，只会静默不点击。
-- 位图判定：内核把 64bit 掩码按「高位字在前」的 16 进制打印，
-- 整个字塞进 Lua double 会丢精度（2^64 远超 2^53），所以按 32bit 分段取。
local function mask_bit(mask, code)
  if not mask then return nil end
  local words = {}
  for w in mask:gmatch("%x+") do words[#words + 1] = w end
  local r = math.floor(code / 64)
  local hex = words[#words - r]
  if not hex then return false end
  if #hex > 16 then hex = hex:sub(-16) end
  hex = string.rep("0", 16 - #hex) .. hex
  local lo = tonumber(hex:sub(9, 16), 16) or 0
  local hi = tonumber(hex:sub(1, 8), 16) or 0
  local b = code % 64
  local v = lo
  if b >= 32 then v, b = hi, b - 32 end
  return band(rshift(v, b), 1) == 1
end

-- 从 /proc/bus/input/devices 里捞我们这台设备，回它的 evdev 能力位。
-- 用来证明「BTN_LEFT 到底有没有被内核接受」—— 少一位不会报错，只会静默不点击。
local function dev_caps(name)
  local f = io.open("/proc/bus/input/devices", "r")
  if not f then return nil end
  local blocks, cur = {}, nil
  for line in f:lines() do
    if line:match("^I:") then
      cur = {}
      blocks[#blocks + 1] = cur
    end
    if cur then cur[#cur + 1] = line end
  end
  f:close()
  for i = #blocks, 1, -1 do                    -- 从后往前：新设备在后面
    local b = table.concat(blocks[i], "\n")
    if b:find('N: Name="' .. name .. '"', 1, true) then
      local handlers = b:match("H: Handlers=([^\n]*)") or ""
      local node
      for n in handlers:gmatch("event(%d+)") do node = "event" .. n end
      local key = b:match("B: KEY=([^\n]*)")
      local abs = b:match("B: ABS=([^\n]*)")
      return {
        node = node, handlers = handlers,
        ev = b:match("B: EV=([^\n]*)"),
        btn_left = mask_bit(key, 0x110), btn_right = mask_bit(key, 0x111),
        abs_x = mask_bit(abs, 0x00), abs_y = mask_bit(abs, 0x01),
        key_a = mask_bit(key, 30),
      }
    end
  end
  return nil
end

do
  local caps = dev_caps(NAME)
  if caps then
    log("设备 %s 就位：%s（%s）EV=%s BTN_LEFT=%s BTN_RIGHT=%s ABS_X=%s ABS_Y=%s KEY_A=%s",
        NAME, tostring(caps.node), tostring(caps.handlers), tostring(caps.ev),
        tostring(caps.btn_left), tostring(caps.btn_right),
        tostring(caps.abs_x), tostring(caps.abs_y), tostring(caps.key_a))
  else
    log("设备 %s 就位（能力位没读出来）", NAME)
  end
end

--------------------------------------------------------------------- 执行一行

-- 命名键：只放真正要按的，别抄整个 input-event-codes.h。
-- ESC 在微信里是"关掉搜索框/收起弹层"，BACKSPACE 是删搜索词。
local NAMED_KEY = {
  ESC = 1, ESCAPE = 1, TAB = 15, BACKSPACE = 14, ENTER = 28, SPACE = 57,
  DELETE = 111, HOME = 102, END = 107, PAGEUP = 104, PAGEDOWN = 109,
  UP = 103, DOWN = 108, LEFT = 105, RIGHT = 106,
  F1 = 59, F2 = 60, F3 = 61, F4 = 62, F5 = 63, F6 = 64,
  A = 30, C = 46, V = 47, X = 45, Z = 44,
}

-- alt <键>：微信截图是 Alt+A（截图），Alt+W 之类以后要加就写在这里
local NAMED_ALT = { A = 30, S = 31, W = 17, Q = 16 }

local function execute(line)
  line = line:gsub("\r$", "")
  local verb = line:match("^(%S+)") or ""
  if verb == "type" then
    dev:type(line:sub(6))
    return true
  elseif verb == "enter" then
    dev:enter()
    return true
  elseif verb == "key" then
    local name = (line:match("^key%s+(%S+)") or ""):upper()
    local code = NAMED_KEY[name] or tonumber(name)
    if not code then return false, "不认识的键 " .. name end
    dev:tap(code, false, 0.05)
    return true
  elseif verb == "alt" then
    local name = (line:match("^alt%s+(%S+)") or ""):upper()
    local code = NAMED_ALT[name] or tonumber(name)
    if not code then return false, "alt 不认识的键 " .. name end
    dev:alt(code)
    return true
  elseif verb == "drag" then
    local a = split(line)
    local x1, y1, x2, y2 = tonumber(a[2]), tonumber(a[3]), tonumber(a[4]), tonumber(a[5])
    if not (x1 and y1 and x2 and y2) then return false, "drag 要 4 个坐标" end
    dev:drag(x1, y1, x2, y2)
    return true
  elseif verb == "down" then
    dev:down(V.BTN_LEFT)
    return true
  elseif verb == "up" then
    dev:up(V.BTN_LEFT)
    return true
  end

  local a = split(line)
  if #a < 3 then return false end
  local x, y = tonumber(a[2]), tonumber(a[3])
  if not x or not y then return false end

  if verb == "move" then
    dev:move(x, y)
  elseif verb == "click" then
    dev:click(x, y)
  elseif verb == "dclick" then
    dev:dclick(x, y)
  elseif verb == "right" then
    dev:right(x, y)
  elseif verb == "wheel" then
    dev:wheel(x, y, tonumber(a[4]) or 1)
  else
    return false
  end
  return true
end

local function drain()
  local f = io.open(CMD, "r")
  if not f then return 0 end
  local data = f:read("*a") or ""
  f:close()
  if data:match("^%s*$") then return 0 end
  local okn, badn = 0, 0
  -- 先截断，再执行。**不能**用 io.open(CMD,"w")：它带 O_CREAT，而内核
  -- fs.protected_regular=2 会让 root 在 /tmp（sticky）里以 O_CREAT 打开属 box
  -- 的文件直接 EACCES → 截断失败，同一批指令被 inotify 每一轮反复重放
  -- （2026-12-19 14:2x 实测：屏幕上鼠标自己一直点来点去）。
  -- open(O_WRONLY|O_TRUNC) 不带 O_CREAT 就不受限；退化路径用 truncate(2)。
  local tfd = C.open(CMD, 1 + 512, 0)
  if tfd >= 0 then C.close(tfd) else C.truncate(CMD, 0) end
  for line in data:gmatch("[^\n]+") do
    if line:match("%S") then
      local called, res, why = pcall(execute, line)
      if not called then
        log("指令 %q 抛错：%s", line, tostring(res)); badn = badn + 1
      elseif res then
        -- 逐条记录**真实执行的指令和坐标**：只统计条数等于没有日志。
        -- 2026-12-10 15:23 微信左下角被点出「退出登录」确认框，屏幕上
        -- 确实多出 8 次点击，但日志只有 "exec ok 1 行"，查不出是谁点的、
        -- 点的哪里，只能靠猜。以后每条都落，坐标一亮就知道落点对不对。
        log("do %s", line)
        okn = okn + 1
      else
        -- execute 明确说不认识：绝不能再报 ok，否则 "key ESC" 这种
        -- 什么都没发出去却写着 exec ok，比报错更难查。
        log("指令 %q 未执行：%s", line, tostring(why or "不认识的指令")); badn = badn + 1
      end
    end
  end
  if okn > 0 or badn > 0 then log("exec ok %d 行，失败 %d 行", okn, badn) end
  return okn, badn
end

--------------------------------------------------------------------- --exec / --dev-check

-- EVIOCGABS(abs) = _IOR('E', 0x40+abs, struct input_absinfo)，24 字节
local function read_absinfo(node, axis)
  if not node then return nil, "没有 event 节点" end
  local fd = C.open(("/dev/input/" .. node):gsub("\n", ""), 0)
  if fd < 0 then return nil, "打不开 /dev/input/" .. node end
  local info = ffi.new("struct input_absinfo[1]")
  local rc = C.ioctl(fd, 0x80184540 + axis, ffi.cast("uintptr_t", info))
  C.close(fd)
  if rc < 0 then return nil, "EVIOCGABS 失败" end
  return {
    value = info[0].value, minimum = info[0].minimum, maximum = info[0].maximum,
    fuzz = info[0].fuzz, flat = info[0].flat, resolution = info[0].resolution,
  }
end

local mode = (arg and arg[1]) or ""
if mode == "--dev-check" then
  -- 坐标空间自证：内核里这台设备的 absinfo 到底是多少。
  -- 这一步专门打老 wxmouse.py 的脸 —— 它把 max 写错槽位，absinfo 只有垃圾值。
  local caps = dev_caps(NAME)
  local node = caps and caps.node
  for _, axis in ipairs({ { 0, "X" }, { 1, "Y" } }) do
    local ai, err2 = read_absinfo(node, axis[1])
    if ai then
      log("ABS_%s absinfo: min=%d max=%d fuzz=%d flat=%d res=%d",
          axis[2], ai.minimum, ai.maximum, ai.fuzz, ai.flat, ai.resolution)
    else
      log("ABS_%s absinfo 读不到：%s", axis[2], tostring(err2))
    end
  end
  dev:move(0, 0)
  dev:move(W - 1, H - 1)
  log("dev-check: 已把指针推到四个角中的 (0,0) 与 (%d,%d)", W - 1, H - 1)
  dev:close()
  os.exit(0)
elseif mode == "--exec" then
  local line = (arg and arg[2]) or ""
  if line == "" then
    io.stderr:write("用法: vmoused.lua --exec 'click X Y'\n")
    os.exit(2)
  end
  if not execute(line) then
    io.stderr:write("不认识的指令：" .. line .. "\n")
    os.exit(2)
  end
  log("exec ok (--exec)")
  dev:close()
  os.exit(0)
end

--------------------------------------------------------------------- 常驻循环

-- 队列文件：不存在就建，存在就清空（残留指令不该被这轮吃掉）。
--
-- 必须 **0666**：往队列里写指令的是 wxmouse.lua，而它常常以 box 身份跑
-- （wx-session.sh 就是 runuser -u box）。2026-12-10 00:25 事故：root 建的 0644
-- → box 追加 EACCES → wxmouse 以为派活失败 → 回落自建设备 → 又打不开
-- /dev/uinput（要 root）→ 点击一个都没发出去，日志里却只有
-- 「点了 3 次仍是 LOGIN」。io.open 建文件受 umask 影响，所以显式 chmod。
local function ensure_cmd()
  local fd = C.open(CMD, 1 + 64 + 512, 438)   -- O_WRONLY|O_CREAT|O_TRUNC, 0666
  if fd >= 0 then C.close(fd) end
  C.chmod(CMD, 438)                            -- 438 = 0666，绕开 umask
end
ensure_cmd()
log("vmouse ready（%dx%d，队列 %s，唤醒 inotify+poll）", W, H, CMD)

local ifd = C.inotify_init1(O_NONBLOCK)
if ifd < 0 then log("inotify 不可用，退化为 1 秒轮询") end

local mask = IN_MODIFY + IN_CLOSE_WRITE + IN_ATTRIB + IN_MOVE_SELF + IN_DELETE_SELF
local function rewatch()
  if ifd < 0 then return end
  local wd = C.inotify_add_watch(ifd, CMD, mask)
  if wd < 0 then log("inotify_add_watch(%s) 失败", CMD) end
end
rewatch()

local pfd = ffi.new("struct pollfd[1]")
local buf = ffi.new("char[4096]")

while true do
  if ifd >= 0 then
    pfd[0].fd, pfd[0].events, pfd[0].revents = ifd, POLLIN, 0
    local rc = C.poll(pfd, 1, 1000)
    if rc > 0 and pfd[0].revents ~= 0 then
      C.read(ifd, buf, 4096)              -- 清空事件；内容不关心
    end
  else
    V.sleep(1.0)
  end
  drain()
  if ifd >= 0 and C.access(CMD, 0) ~= 0 then
    ensure_cmd()          -- 重建后权限也要拉回 0666，别退化成 root-only
    rewatch()
  end
end

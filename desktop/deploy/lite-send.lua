-- lite-send：把 stdin 的文本注入到某个 tty 的输入队列，末尾自动回车。
-- 盒子上 lite 跑在 fbterm 里（VT1），它的 stdin 是 fbterm 的 pty；
-- 想给它派活只能走 tty1 —— fbterm 会读 tty1 再转发进 pty。
-- TIOCSTI 需要 root（盒子 keybd/lite.sh 都是 root）且 dev.tty.legacy_tiocsti=1。
local ffi = require("ffi")
ffi.cdef[[
int open(const char *path, int flags, ...);
int ioctl(int fd, unsigned long req, ...);
int close(int fd);
int usleep(unsigned int us);
]]
local C = ffi.C
local TIOCSTI = 0x5412
local tty = arg[1] or "/dev/tty1"
local no_enter = (arg[2] == "-n")

local fd = C.open(tty, 2)  -- O_RDWR
if fd < 0 then
  io.stderr:write("lite-send: 打不开 " .. tty .. "\n")
  os.exit(1)
end

local function put(byte)
  local b = ffi.new("char[1]", byte)
  return C.ioctl(fd, TIOCSTI, b)
end

local text = io.read("a") or ""
if not no_enter then text = text:gsub("[\r\n]+$", "") .. "\n" end

local n = 0
for i = 1, #text do
  local c = text:byte(i)
  if c == 10 or c == 13 then c = 13 end           -- 回车：pty 行规程要 CR
  if put(c) < 0 then io.stderr:write("lite-send: TIOCSTI 失败 @byte " .. i .. "\n") os.exit(2) end
  n = n + 1
  C.usleep(3000)                                   -- 给 fbterm 一点时间消费
end
C.close(fd)
io.stderr:write("lite-send: 注入 " .. n .. " 字节到 " .. tty .. "\n")

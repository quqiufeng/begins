#!/usr/bin/env luajit
-- 逐键探针：进 atlas-cli TUI，按 argv 给的键序列一个一个发，每步把新增屏幕内容打出来
-- 用法：luajit /opt/atlas/probe.lua "enter" "down" "down" "enter"
--       键名：up down enter esc tab left right 或者字符串原样发（如 "1"）
local ffi = require("ffi")
ffi.cdef [[
typedef int pid_t; typedef long ssize_t; typedef unsigned long size_t;
struct pollfd { int fd; short events; short revents; };
int posix_openpt(int); int grantpt(int); int unlockpt(int); char *ptsname(int);
int open(const char *, int, ...); int close(int); pid_t fork(void); pid_t setsid(void);
int ioctl(int, unsigned long, ...); int dup2(int, int); int execvp(const char *, char *const*);
ssize_t read(int, void*, size_t); ssize_t write(int, const void*, size_t);
int poll(struct pollfd*, unsigned long, int); pid_t waitpid(pid_t, int*, int);
]]
local mfd = ffi.C.posix_openpt(0x2 + 0x100)
ffi.C.grantpt(mfd); ffi.C.unlockpt(mfd)
local spath = ffi.string(ffi.C.ptsname(mfd))
do  -- 没有窗口尺寸时不少 TUI 会算崩/直接退出
  local ws = ffi.new("unsigned short[4]", 24, 80, 0, 0)
  ffi.C.ioctl(mfd, 0x5414, ws)          -- TIOCSWINSZ
end
local pid = ffi.C.fork()
if pid == 0 then
  ffi.C.setsid()
  local s = ffi.C.open(spath, 0x2)
  ffi.C.ioctl(s, 0x540E, 0); ffi.C.dup2(s,0); ffi.C.dup2(s,1); ffi.C.dup2(s,2)
  local exe = os.getenv("EXE")
  if exe then
    local av = ffi.new("char *[4]")
    av[0] = ffi.cast("char*", "/bin/sh"); av[1] = ffi.cast("char*", "-c"); av[2] = ffi.cast("char*", exe)
    ffi.C.execvp("/bin/sh", av)
  else
    local av = ffi.new("char *[2]"); av[0] = ffi.cast("char*", "atlas-cli")
    ffi.C.execvp("atlas-cli", av)
  end
  os.exit(5)
end
local ansi = "\27%[[%d;?]*%a"
local buf = {}
local function pump(ms)
  local pfd = ffi.new("struct pollfd[1]"); pfd[0].fd, pfd[0].events = mfd, 1
  local rb = ffi.new("char[65536]")
  local n = ffi.C.poll(pfd, 1, ms or 200)
  while n > 0 do
    local r = ffi.C.read(mfd, rb, 65536)
    if r <= 0 then break end
    buf[#buf+1] = (ffi.string(rb, r):gsub(ansi, ""):gsub("\r", ""))
    n = ffi.C.poll(pfd, 1, 0)
  end
end
local function plain() return table.concat(buf) end
local function put(s) ffi.C.write(mfd, s, #s) end

local KEY = { up="\27[A", down="\27[B", right="\27[C", left="\27[D",
              enter="\r", esc="\27", tab="\t", nl="\n", space=" ",
              crlf="\r\n", kp="\27OM", kp2="\27[13~", hex="\r\0", tab2="\27[Z", altenter="\27\r", ctrlm="\r", lf2="\n\r" }
do                                            -- 等到主菜单（启动要联网校验，别急着发键）
  local stop = os.time() + 40
  while os.time() < stop do
    pump(300)
    if plain():find("主菜单", 1, true) then break end
  end
  pump(400)
end
os.execute("stty -F " .. spath .. " -icrnl -inlcr -igncr 2>/dev/null")
os.execute("stty -a -F " .. spath .. " 2>&1 | tr ';' '\\n' | grep -E 'icanon|echo|isig|opost' | tr '\\n' ' '; echo")
print("=== BOOT (" .. #plain() .. " bytes) ===")
print(plain():sub(-700))
if arg[1] == "none" then
  local m = #plain()
  for _ = 1, 16 do pump(500); local d = #plain() - m; m = m + d
    if d > 0 then print("  +" .. d .. " bytes at tick") end
  end
  print("=== IDLE done, total=" .. #plain() .. " ===")
  os.exit(0)
end

for i, k in ipairs(arg or {}) do
  local before = #plain()
  local s = KEY[k] or k
  put(s)
  pump(tonumber(os.getenv("PW") or 1200))
  local new = plain():sub(before + 1)
  local stt = ffi.new("int[1]")
  local alive = (ffi.C.waitpid(pid, stt, 1) == 0)
  local lines = {}
  for l in (new .. "\n"):gmatch("([^\n]*)\n") do
    if l:match("%S") then lines[#lines+1] = l end
  end
  print(string.format("=== [%d] key=%s raw=%d lines=%d alive=%s ===", i, k, #new, #lines, tostring(alive)))
  for j = math.max(1, #lines - 14), #lines do
    if lines[j] then print(lines[j]) end
  end
end
put("\27"); pcall(function() ffi.C.close(mfd) end)
local st = ffi.new("int[1]"); ffi.C.waitpid(pid, st, 1)

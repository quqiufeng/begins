#!/usr/bin/env luajit
-- 盒上无头登录 + 自动连代理（盒子专用，跑在 125 本机 luajit 上，不依赖 python）
-- 凭据只从 /root/.env 读：ATLAS_USER / ATLAS_PASS
-- atlas-cli 的交互菜单要求 stderr 是终端，且没有 connect 子命令，只能 fork 一个 pty 喂 TUI。
--   luajit /opt/atlas/login.lua                登录 → 连接代理（默认）
--   luajit /opt/atlas/login.lua --dump=8       只看菜单，不喂输入
--   luajit /opt/atlas/login.lua --login-only   只登录，不连代理
--   luajit /opt/atlas/login.lua --force-login  忽略磁盘缓存会话，真走一次帐号密码
--   luajit /opt/atlas/login.lua --show         把 TUI 原样打到屏幕
--   ATLAS_DRY=1 ... --connect                 连代理时只探子菜单不选节点（排错）
-- 退出码：0=已登录且（需要时）代理连上；1=TUI 超时；2=缺凭据；3=pty 失败
local ffi = require("ffi")

ffi.cdef [[
typedef int pid_t;
typedef unsigned long size_t;
typedef long ssize_t;
struct pollfd { int fd; short events; short revents; };
int   posix_openpt(int flags);
int   grantpt(int fd);
int   unlockpt(int fd);
char *ptsname(int fd);
int   open(const char *pathname, int flags, ...);
int   close(int fd);
pid_t fork(void);
pid_t setsid(void);
int   ioctl(int fd, unsigned long request, ...);
int   dup2(int oldfd, int newfd);
int   execvp(const char *file, char *const argv[]);
ssize_t read(int fd, void *buf, size_t count);
ssize_t write(int fd, const void *buf, size_t count);
int   poll(struct pollfd *fds, unsigned long nfds, int timeout);
pid_t waitpid(pid_t pid, int *status, int options);
unsigned int sleep(unsigned int seconds);
]]

local O_RDWR, O_NOCTTY = 0x2, 0x100
local TIOCSCTTY = 0x540E
local POLLIN = 0x1

local SHOW, DUMP, CONNECT, FORCE = false, nil, true, false
for _, a in ipairs(arg or {}) do
  if a == "--show" then
    SHOW = true
  elseif a == "--login-only" then
    CONNECT = false
  elseif a == "--force-login" then
    FORCE = true
  elseif a == "--connect" then
    CONNECT = true
  else
    local n = a:match("^%-%-dump=?([%d%.]*)$")
    if n then DUMP = tonumber(n) or 8 end
  end
end
local DRY = os.getenv("ATLAS_DRY") == "1"

-- ── .env 解析（只认 KEY=VALUE，去掉成对引号，不展开 $） ──────────────
local function load_env(path)
  local d = {}
  local f = io.open(path, "r")
  if not f then return d end
  for line in f:lines() do
    line = line:gsub("^%s+", ""):gsub("%s+$", "")
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local k, v = line:match("^([%w_]+)%s*=%s*(.*)$")
      if k then
        v = v:gsub("%s+$", "")
        local q = v:sub(1, 1)
        if #v >= 2 and (q == "'" or q == '"') and v:sub(-1) == q then v = v:sub(2, -2) end
        d[k] = v
      end
    end
  end
  f:close()
  return d
end

local env  = load_env(os.getenv("ATLAS_ENV") or "/root/.env")
local user, pass = env.ATLAS_USER, env.ATLAS_PASS
if not DUMP and (not user or user == "" or not pass or pass == "") then
  io.stderr:write("缺 ATLAS_USER / ATLAS_PASS（/root/.env）\n")
  os.exit(2)
end

-- ── --force-login：把磁盘缓存会话挪开，逼 atlas-cli 真走一次帐号密码 ────
-- 「已登录」来自 ~/.atlas-cli 下的会话文件（实测 a8f3d2c1，纯十六进制、无扩展名，
-- 23KB/600）。节点缓存是 *.d290，删了不影响登录态，不动它。
-- 挪开 → 菜单变「尚未登录」→ 喂邮箱/密码；登录失败再把原文件还原，
-- 免得盒子被留在「未登录 + 服务失败」两不管的状态。
local SESS_DIR = (os.getenv("ATLAS_HOME") or (os.getenv("HOME") or "/root")) .. "/.atlas-cli"
local sess_path, sess_bak
if FORCE and not DUMP then
  local p = io.popen("ls -1 '" .. SESS_DIR .. "' 2>/dev/null")
  if p then
    for name in p:lines() do
      if name:match("^[0-9a-f]+$") then sess_path = SESS_DIR .. "/" .. name break end
    end
    p:close()
  end
  if sess_path then
    sess_bak = sess_path .. ".forcelogin.bak"
    if os.rename(sess_path, sess_bak) then
      print("[atlas] 强制登录：已移走缓存会话 " .. sess_path)
    else
      sess_bak = nil
      io.stderr:write("[atlas] 强制登录：缓存会话移不动，按普通模式继续\n")
    end
  end
end

local function restore_session(why)
  if sess_bak then
    os.rename(sess_bak, sess_path)
    io.stderr:write("[atlas] 强制登录失败（" .. (why or "?") .. "），已还原缓存会话\n")
    sess_bak = nil
  end
end

-- ── 开 pty，子进程变成会话首进程后 exec atlas-cli ─────────────────────
local mfd = ffi.C.posix_openpt(O_RDWR + O_NOCTTY)
if mfd < 0 then io.stderr:write("posix_openpt 失败\n"); restore_session("pty"); os.exit(3) end
ffi.C.grantpt(mfd)
ffi.C.unlockpt(mfd)
local spath = ffi.string(ffi.C.ptsname(mfd))

local pid = ffi.C.fork()
if pid == 0 then
  ffi.C.setsid()
  local sfd = ffi.C.open(spath, O_RDWR)
  if sfd < 0 then os.exit(4) end
  ffi.C.ioctl(sfd, TIOCSCTTY, 0)
  ffi.C.dup2(sfd, 0); ffi.C.dup2(sfd, 1); ffi.C.dup2(sfd, 2)
  if sfd > 2 then ffi.C.close(sfd) end
  ffi.C.close(mfd)
  local argv = ffi.new("char *[2]")
  argv[0] = ffi.cast("char *", "atlas-cli")
  ffi.C.execvp("atlas-cli", argv)
  os.exit(5)
end

-- ── 父进程 ──────────────────────────────────────────────────────────
local ansi  = "\27%[[%d;?]*%a"
local strip = function(s) return (s:gsub(ansi, "")) end
local function put(s) ffi.C.write(mfd, s, #s) end

local pfd = ffi.new("struct pollfd[1]")
pfd[0].fd, pfd[0].events = mfd, POLLIN
local rbuf = ffi.new("char[65536]")
local buf  = {}

local function pump(ms)
  local got, n = 0, ffi.C.poll(pfd, 1, ms or 300)
  while n > 0 do
    local r = ffi.C.read(mfd, rbuf, 65536)
    if r <= 0 then return got, false end
    local chunk = ffi.string(rbuf, r)
    buf[#buf + 1] = chunk
    got = got + r
    if SHOW then io.write(strip(chunk)); io.flush() end
    n = ffi.C.poll(pfd, 1, 0)          -- 有就继续吸干净
  end
  return got, true
end

local function plain() return strip(table.concat(buf)) end

-- --dump：只读不写
if DUMP then
  local stop = os.time() + DUMP
  while os.time() < stop do pump(300) end
  print(plain())
  os.exit(0)
end

-- ── 菜单导航：解析 "> 当前项"，按名算距离再发 DOWN/UP ─────────────────
local MENU = {
  ["连接代理"] = 1, ["节点列表"] = 2, ["测速"] = 3, ["IPv6 代理"] = 4,
  ["刷新订阅"] = 5, ["退出登录"] = 6, ["检查更新"] = 7, ["退出"] = 8,
}
local DOWN, UP, ENTER = "\27[B", "\27[A", "\r"

local mark = 0                                  -- 已消费到的输出位置
local function since() return plain():sub(mark + 1) end
local function highlight()
  local name
  for n in plain():gmatch("[>]%s*([^\r\n]+)") do name = n end
  return name and name:gsub("%s+$", "")
end

local function wait_new(pat, secs, literal)
  local stop = os.time() + secs
  while os.time() < stop do
    pump(300)
    local s = since()
    if pat and ((literal and s:find(pat, 1, true)) or (not literal and s:find(pat))) then
      return true
    end
  end
  return false
end

local function goto_item(target, secs)
  secs = secs or 20
  local stop = os.time() + secs
  while os.time() < stop do
    local cur = highlight()
    local ci, ti = MENU[cur or ""], MENU[target]
    if ci and ti then
      local delta = ti - ci
      if delta == 0 then mark = #plain(); put(ENTER); return true end
      local key = delta > 0 and DOWN or UP
      for _ = 1, math.abs(delta) do put(key) end
      pump(250)
    else
      pump(300)
    end
  end
  return false
end

-- ── 登录：0=未登录菜单 1=邮箱 2=密码 3=登录中 ─────────────────────────
local stage, status = 0, "timeout"
local deadline = os.time() + 180
local logged = false

while os.time() < deadline and not logged do
  pump(300)
  local p, tail = plain(), plain():sub(-400)

  if stage == 0 and tail:find("主菜单", 1, true) then
    if p:find("已登录", 1, true) then
      logged = true
    else
      mark = #p; put(ENTER); stage = 1
    end
  elseif stage == 1 and (tail:find("邮箱", 1, true) or tail:find("Email", 1, true))
                    and #p > mark then
    mark = #p; put(user .. "\r"); stage = 2
  elseif stage == 2 and (tail:find("密码", 1, true) or tail:find("assword", 1, true))
                    and #p > mark then
    mark = #p; put(pass .. "\r"); stage = 3
  elseif stage == 3 then
    if p:find("验证码", 1, true) or p:find("aptcha", 1, true) then
      status = "need-captcha"; break
    elseif since():find("登录成功", 1, true) or since():find("已登录", 1, true) then
      print("[atlas] 登录成功")
      logged = true
    end
  end
end

if not logged then
  print(plain():sub(-800))
  print(string.format("---- login stage=%d status=%s ----", stage, status))
  restore_session(status)
  os.exit(1)
end
-- 真登录成功了：新会话已由 atlas-cli 落盘，旧的备份没用了，删掉免得越积越多
if sess_bak then
  os.remove(sess_bak)
  sess_bak = nil
  print("[atlas] 强制登录成功，缓存会话已刷新")
end
print("[atlas] 已是登录态")

if not CONNECT then
  print("---- status=ok-login-only ----")
  os.exit(0)
end

-- ── 刷新订阅（首次登录节点缓存为空，必须刷） ──────────────────────────
print("[atlas] 刷新订阅…")
local refreshed = false
if goto_item("刷新订阅") then
  local stop = os.time() + 90
  while os.time() < stop do
    pump(300)
    local s = since()
    if s:find("没有缓存", 1, true) or s:find("失败", 1, true) then break end
    if s:find("成功", 1, true) or s:find("已更新", 1, true)
       or s:find("主菜单", 1, true) and #s > 300 then
      refreshed = true; break
    end
  end
end
print("[atlas] 刷新订阅 = " .. tostring(refreshed))

-- ── 连接代理：①TUN 询问（选「否/系统代理」，不动路由）②节点列表 ───────
local ok, node = false, "未知"
local function wait_on(secs)
  local stop = os.time() + secs
  while os.time() < stop do
    pump(300)
    local s = since()
    local n = s:match("节点[:：%s]+([^\r\n]+)")
    if n then node = n:gsub("%s+$", "") end
    if s:find("[ON]", 1, true) or s:find("已连接", 1, true)
       or s:find("代理已启动", 1, true) then return true end
    if s:find("失败", 1, true) or s:find("错误", 1, true) then return false end
  end
  return false
end

if goto_item("连接代理") then
  if wait_new("TUN", 20, true) then            -- 光标默认在「否 (系统代理模式)」
    mark = #plain(); put(ENTER)
  end
  if DRY then
    pump(3000)
    print(since()); print("---- dry: TUN 之后 ----"); os.exit(0)
  end
  local got_list = wait_new("节点", 20, true)
  if got_list then
    mark = #plain(); put(ENTER)                -- 节点列表默认第一项
    ok = wait_on(45)
  end
end

print(plain():sub(-800))
print(string.format("---- status=%s node=%s ----", ok and "ok" or "connect-failed", node))

pcall(function() ffi.C.close(mfd) end)
local st = ffi.new("int[1]")
ffi.C.waitpid(pid, st, 1)
os.exit(ok and 0 or 1)

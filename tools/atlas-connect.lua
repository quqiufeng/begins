#!/usr/bin/env luajit
-- 盒上自动连接：刷新订阅 → 连接代理 → TUN 模式(是) → 自动选站点 → 校验引擎
-- atlas-cli 的 TUI 要求 stderr 是终端，且没有 connect 子命令，只能 fork 一个 pty 喂菜单。
--   luajit /opt/atlas/connect.lua            完整流程
--   luajit /opt/atlas/connect.lua --trace    每帧带时间戳打到屏幕（排错用，不喂完就看出卡哪）
--   luajit /opt/atlas/connect.lua --no-refresh  跳过刷新订阅
--   ATLAS_TUN=no        TUN 询问选「否/系统代理」而不是「是」
--   ATLAS_NODE=<关键词> 在站点列表里搜关键词，默认取第一个可用（跳过「官网」类条目）
--   ATLAS_TCOLS/TROWS   覆盖终端尺寸，默认 50x40（站点列表要一屏装下）
-- 退出码：0=已连接(TUN) 1=超时/失败 2=缺凭据 3=pty 失败
local ffi = require("ffi")

ffi.cdef [[
typedef int pid_t;
typedef unsigned long size_t;
typedef long ssize_t;
struct pollfd { int fd; short events; short revents; };
struct winsize { unsigned short ws_row, ws_col, ws_xpixel, ws_ypixel; };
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
int   setenv(const char *name, const char *value, int overwrite);
]]

local O_RDWR, O_NOCTTY = 0x2, 0x100
local TIOCSCTTY, TIOCSWINSZ = 0x540E, 0x5414

local TRACE, REFRESH = false, true
for _, a in ipairs(arg or {}) do
  if a == "--trace" then TRACE = true
  elseif a == "--no-refresh" then REFRESH = false end
end
local TUN_ON = (os.getenv("ATLAS_TUN") or "yes") ~= "no"
local NODE_KEY = os.getenv("ATLAS_NODE") or "香港 A"   -- 「自动选择」测速全超时会退回官网，直接点名真实站点
local COLS = tonumber(os.getenv("ATLAS_TCOLS")) or 50
local ROWS = tonumber(os.getenv("ATLAS_TROWS")) or 40

-- ── .env ─────────────────────────────────────────────────────────────
local function load_env(path)
  local d, f = {}, io.open(path, "r")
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

-- ── pty ──────────────────────────────────────────────────────────────
local mfd = ffi.C.posix_openpt(O_RDWR + O_NOCTTY)
if mfd < 0 then io.stderr:write("posix_openpt 失败\n"); os.exit(3) end
ffi.C.grantpt(mfd); ffi.C.unlockpt(mfd)
local spath = ffi.string(ffi.C.ptsname(mfd))

local pid
local function spawn()
  pid = ffi.C.fork()
  if pid == 0 then
    ffi.C.setsid()
    local sfd = ffi.C.open(spath, O_RDWR)
    if sfd < 0 then os.exit(4) end
    ffi.C.ioctl(sfd, TIOCSCTTY, 0)
    local ws = ffi.new("struct winsize")
    ws.ws_row, ws.ws_col = ROWS, COLS
    ffi.C.ioctl(sfd, TIOCSWINSZ, ws)
    ffi.C.dup2(sfd, 0); ffi.C.dup2(sfd, 1); ffi.C.dup2(sfd, 2)
    if sfd > 2 then ffi.C.close(sfd) end
    ffi.C.close(mfd)
    ffi.C.setenv("TERM", "xterm-256color", 1)
    local exe = os.getenv("EXE")
    local av = ffi.new("char *[4]")
    av[0] = ffi.cast("char *", "/bin/sh")
    av[1] = ffi.cast("char *", "-c")
    av[2] = ffi.cast("char *", exe or "exec atlas-cli")
    av[3] = nil
    ffi.C.execvp("/bin/sh", av)
    os.exit(5)
  end
  return pid
end
spawn()

-- ── 读循环 ───────────────────────────────────────────────────────────
local ansi  = "\27%[[%d;?]*%a"
local strip = function(s) return (s:gsub(ansi, "")) end
local function put(s) ffi.C.write(mfd, s, #s) end

local pfd = ffi.new("struct pollfd[1]")
pfd[0].fd, pfd[0].events = mfd, 0x1
local rbuf = ffi.new("char[65536]")
local buf, T0 = {}, os.time()

local function since() return strip(table.concat(buf)) end
-- 服务化后 stdout 是管道，luajit 默认 4KB 块缓冲 → journal 里一行进度都看不到（12-13 踩过，白等 7 分钟）
local function log(...)
  io.stdout:write(string.format("[+%2ds] ", os.time() - T0) .. string.format(...) .. "\n")
  io.stdout:flush()
end

local function pump(ms)
  local got = 0
  local n = ffi.C.poll(pfd, 1, ms or 300)
  while n > 0 do
    local r = ffi.C.read(mfd, rbuf, 65536)
    if r <= 0 then break end
    local chunk = ffi.string(rbuf, r)
    buf[#buf + 1] = chunk
    got = got + r
    if TRACE then io.write(string.format("[+%2ds] %s\n", os.time() - T0, strip(chunk))); io.flush() end
    n = ffi.C.poll(pfd, 1, 0)
  end
  -- 子进程死了就重开（TUI 有些动作会自行退出再起）
  local st = ffi.new("int[1]")
  if ffi.C.waitpid(pid, st, 1) == pid then
    respawns = (respawns or 0) + 1
    if respawns > 3 then
      log("进程反复退出（第 %d 次），放弃", respawns)
      os.exit(1)
    end
    log("进程退出，重启第 %d 次", respawns)
    spawn()
  end
  return got
end

-- 失败现场打印（原先叫 dump，后来新增带 tag 的 dump_fresh 时把旧名删了，
-- 但六处失败路径还在调 dump() → 全局 nil → 崩溃，现场一个字都看不到。12-13 踩过）
local function dump(n)
  for line in since():sub(-(n or 800)):gmatch("[^\r\n]+") do
    local t = line:gsub("^%s+", ""):gsub("%s+$", "")
    if t ~= "" then print("   | " .. t) end
  end
end

-- 等新输出里出现 pat（literal=true 用纯文本查）
local function wait_for(pat, secs, literal)
  local stop = os.time() + secs
  local m = #since()
  while os.time() < stop do
    pump(250)
    local s = since():sub(m + 1)
    if not pat then return true end
    if literal and s:find(pat, 1, true) then return true end
    if not literal and s:find(pat) then return true end
  end
  return false
end

-- 刷新订阅的结果文案有三种，别只认一种（12-13 实测）：
--   源有更新 → `✅ 获取到 N 个节点`
--   源没变   → `已缓存 N 个节点`
--   旧版/其它→ `成功` / `已更新`
local function wait_any(pats, secs)
  local stop = os.time() + secs
  local m = #since()
  while os.time() < stop do
    pump(250)
    local s = since():sub(m + 1)
    for _, p in ipairs(pats) do
      if s:find(p, 1, true) then return p end
    end
  end
  return false
end

local function tail(n) local s = since(); return s:sub(-(n or 900)) end
local function highlight()
  local name
  for n in since():gmatch("[>]%s*([^\r\n]+)") do name = n end
  return name and name:gsub("%s+$", "")
end

-- ── 主菜单导航（靠高亮名算距离，不用绝对计数） ────────────────────────
local MENU = {
  ["连接代理"] = 1, ["节点列表"] = 2, ["测速"] = 3, ["IPv6 代理"] = 4,
  ["刷新订阅"] = 5, ["退出登录"] = 6, ["检查更新"] = 7, ["退出"] = 8,
}
local DOWN, UP, ENTER = "\27[B", "\27[A", "\r"

local function at_menu() return since():find("主菜单", 1, true) ~= nil end

-- 发一个键并等屏幕真变了（防「发完没重绘又发一遍」导致菜单环绕跑飞）
local function step(key, wait)
  local before = highlight()
  put(key)
  local stop = os.time() + (wait or 2)
  while os.time() < stop do
    pump(150)
    if highlight() ~= before then return true end
  end
  return false
end

-- 按屏幕上菜单的**实际行序**比较方向：引擎在跑时主菜单会多一项「停止后台引擎」，
-- 静态序号表（旧 MENU）当场错位 → MENU[cur] 为 nil → 导航卡死 20s 报「导航失败」（12-13 踩过）
local function menu_pos(name)
  if not name or name == "" then return nil end
  local pos
  for line in since():gmatch("[^\r\n]+") do
    local t = line:gsub("^%s*>?%s*", ""):gsub("%s+$", "")
    if t == name then pos = (pos or 0) + 1 end   -- 取最后一次出现（滚动历史里前面还有旧帧）
  end
  return pos
end

local function goto_item(target, secs)
  local stop, misses = os.time() + (secs or 30), 0
  while os.time() < stop do
    pump(200)
    if at_menu() then
      local cur = highlight() or ""
      if cur == target then return true end
      local ci, ti = menu_pos(cur), menu_pos(target)
      local key
      if ci and ti then key = (ti > ci) and DOWN or UP
      else key = DOWN end                     -- 认不出就往下走，靠 misses 兜底
      if step(key) then misses = 0 else
        misses = misses + 1
        if misses > 2 then log("菜单不动了（cur=%s）", cur); return false end
      end
    end
  end
  -- 开机第一次跑到这里失败过（手动跑却 0s 就到位），所以把现场写清楚，别只留一句「导航失败」
  log("导航超时：target=%s cur=%s cur_pos=%s target_pos=%s menu=%s",
      target, highlight() or "?", tostring(menu_pos(highlight() or "")),
      tostring(menu_pos(target)), tostring(at_menu()))
  return false
end

-- ── 0) 等主菜单 ──────────────────────────────────────────────────────
if not wait_for("主菜单", 45, true) then
  dump(1200); log("---- 失败：没等到主菜单 ----"); os.exit(1)
end
if not since():find("已登录", 1, true) then
  log("---- 失败：未登录（先跑 login.lua） ----"); os.exit(2)
end
log("主菜单就绪")

-- ── 1) 刷新订阅（登录后缓存必失配，所以这一轮是必须的；网络慢，给足 240s）──
-- 结果文案有三种（12-13 实测）：源有更新 → `✅ 获取到 N 个节点`；源没变 → `已缓存 N 个节点`；
-- 旧版 → `成功`/`已更新`。原来只认「成功」且只等 60s，必然 false。
local function refresh_once()
  if not REFRESH then return true end
  if not goto_item("刷新订阅", 20) then log("刷新订阅：导航失败"); dump(800); return false end
  -- ENTER 会被偶发丢掉（crossterm）；发一次就干等 240s 是 12-13 卡死的真因。
  -- 每次发完 4s 内没新帧就重发，最多 4 次；一旦有反应就进 wait_any。
  log("刷新订阅：发 ENTER")
  local reacted = false
  for i = 1, 4 do
    local before = #since()
    put(ENTER)
    local stop = os.time() + 4
    while os.time() < stop do
      pump(200)
      if #since() > before then reacted = true; break end
    end
    if reacted then break end
    log("刷新订阅 ENTER 无响应（第 %d 次），重发", i)
  end
  if not reacted then dump(800); return false end
  local ok = wait_any({"已缓存", "获取到", "成功", "已更新"}, 240)
  log("刷新订阅 = %s", tostring(ok))
  if not ok then dump(800) end
  if not wait_for("主菜单", 90, true) then log("刷新后没回到主菜单"); dump(800); return false end
  return ok
end

-- ── 2) 连接代理 → 对话框链条（只认「本次按键之后的新帧」） ───────────
local D = DOWN
local function fresh() return since():sub(mark2 + 1) end
local function bump() mark2 = #since() end

-- ENTER 时灵时不灵（crossterm 偶发丢键）：发完看屏幕有没有新帧，没有就重发
local function enter_ok(tries, wait)
  for _ = 1, (tries or 4) do
    local before = #since()
    put(ENTER)
    local stop = os.time() + (wait or 2)
    while os.time() < stop do
      pump(150)
      if #since() > before then return true end
    end
    log("ENTER 无响应，重发")
  end
  return false
end

-- 等新帧里出现 pat
local function wait_fresh(pat, secs, literal)
  local stop = os.time() + secs
  while os.time() < stop do
    pump(200)
    local f = fresh()
    if literal and f:find(pat, 1, true) then return true end
    if not literal and f:find(pat) then return true end
  end
  return false
end

local function dump_fresh(tag)
  log("---- %s ----", tag)
  for line in fresh():gmatch("[^\r\n]+") do
    local t = line:gsub("^%s+", ""):gsub("%s+$", "")
    if t ~= "" then print("   | " .. t) end
  end
end

-- ── 2) 连接代理（一次尝试，返回是否连上）────────────────────────────
local function connect_once()
mark2 = #since()
if not goto_item("连接代理", 20) then log("导航失败（本轮跳过）"); dump(600); return false end
bump()
log("按下 连接代理")
if not enter_ok() then log("连接代理 ENTER 完全没反应") end

-- ①-0 没缓存节点：立刻返回，让外层去刷新订阅（别白等 25s 等一个不会来的 TUN 框）
if wait_fresh("没有缓存的节点", 8, true) then
  log("连接代理 = 没有缓存的节点（需先刷新订阅）")
  return false
end

-- ① TUN 询问
if wait_fresh("TUN", 25, true) then
  dump_fresh("TUN 询问")
  if TUN_ON then
    local h = highlight() or ""
    if h:find("否", 1, true) then put(DOWN); pump(300) end
    log("TUN 高亮 = [%s]", highlight() or "?")
  else
    log("TUN 高亮 = [%s]（保持否）", highlight() or "?")
  end
  bump()
  if not enter_ok() then log("TUN ENTER 无反应") end
else
  dump_fresh("没出现 TUN 询问")
end

-- ② 代理模式（默认 规则模式）
if wait_fresh("代理模式", 20, true) then
  dump_fresh("代理模式")
  bump()
  if not enter_ok() then log("代理模式 ENTER 无反应") end
end

-- ③ 选择节点：默认第一项「自动选择(测速选最快)」，直接 ENTER 即自动选站点
if wait_fresh("选择节点", 25, true) then
  dump_fresh("选择节点")
  local h = highlight() or ""
  if NODE_KEY then
    local moved = 0
    while moved < 40 do
      local h = highlight() or ""
      if h:find(NODE_KEY, 1, true) then break end
      if not step(DOWN) then log("列表不动了 [%s]", h); break end
      moved = moved + 1
    end
    log("下移 %d 次 → [%s]", moved, highlight() or "?")
    for _ = 1, 3 do pump(250) end                       -- 等滞后帧吃完，别在旧高亮上按 ENTER
    while not (highlight() or ""):find(NODE_KEY, 1, true) do
      if not step(DOWN) then break end
    end
    log("确认高亮 = [%s]", highlight() or "?")
  else
    log("节点高亮 = [%s]（不搬光标）", highlight() or "")
  end
  bump()
  if not enter_ok() then log("选择节点 ENTER 无反应") end
else
  dump_fresh("没出现选择节点")
end

-- ④ 等引擎起来
local ok = false
local stop = os.time() + 120
while os.time() < stop do
  pump(500)
  local f = fresh()
  if f:find("[ON]", 1, true) or f:find("已连接", 1, true)
     or f:find("连接成功", 1, true) or f:find("代理已启动", 1, true) then
    ok = true; break
  end
  local mm0 = io.popen("pgrep -c mihomo 2>/dev/null")
  local c0 = mm0 and mm0:read("*l"); if mm0 then mm0:close() end
  if tonumber(c0 or "") and tonumber(c0) > 0 then ok = true; break end
end
dump_fresh("最终")
return ok
end


-- ── 2b) 串起来：刷新 → 连接；失败回主菜单再刷一次重试（刷新网络不稳，12-13 实测）──
refresh_once()
local ok = connect_once()
for round = 2, 3 do
  if ok then break end
  -- 失败时可能停在子菜单/对话框里；wait_for 只认新增帧，靠它等「主菜单」会等不到 → 先 ESC
  put(ESC); pump(1200)
  if not wait_for("主菜单", 30, true) then put(ESC); pump(1200) end
  log("第 %d 轮重试：重新刷新订阅后再连", round)
  refresh_once()
  ok = connect_once()
end

-- ── 3) 落状态文件（给 /usr/local/bin/atlas status 读，日志是加密的读不到）──
local node, port, tun, mode = "", "", "", ""
local f2 = fresh()
local function field(pat)
  for line in f2:gmatch("[^\r\n]+") do
    if not line:find("没有缓存") and not line:find("请先登录") and not line:find("❌") then
      local v = line:match(pat)
      if v then return (v:gsub("%s+$", "")) end
    end
  end
  return ""
end
node = field("节点[:：]%s*([^\r\n]+)")
port = field("端口[:：]%s*(%d+)")
tun  = field("TUN[:：]%s*([^\r\n]+)")
mode = field("模式[:：]%s*([^\r\n]+)")
local sf = io.open("/root/.atlas-cli/atlas-state", "w")
if sf then
  sf:write(string.format("NODE=%s\nPORT=%s\nTUN=%s\nMODE=%s\nSTATE=%s\n",
    node:gsub("%s+$", ""), port, (tun:gsub("%s+$", "")), mode:gsub("%s+$", ""),
    ok and "on" or "off"))
  sf:close()
end
log("状态已写 /root/.atlas-cli/atlas-state")

-- ── 4) 校验 ─────────────────────────────────────────────────────────
local mm = io.popen("pgrep -c mihomo 2>/dev/null"); local mc = mm and mm:read("*l"); if mm then mm:close() end
log("mihomo=%s", tostring(mc))
local pf = io.open("/root/.atlas-cli/.proxy-port"); local pt = pf and pf:read("*l"); if pf then pf:close() end
log("proxy-port=[%s]", tostring(pt))
pcall(function() ffi.C.close(mfd) end)
os.exit(ok and 0 or 1)

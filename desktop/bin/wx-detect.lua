#!/usr/bin/env luajit
-- 微信新消息检测（LuaJIT + FFI + grim）—— 只认「文件传输助手」那一行的红色未读数。
--
-- 为什么不用数据库：微信 4.x 的 message_0.db 是 SQLCipher，读不出内容，只能比字节；
-- 而微信一启动/一登录就会打开库、重放 WAL、checkpoint，字节必然变，于是「刚登录那
-- 几十秒」全是误报（2026-12-10 实测：#123/#124 是空的，屏幕上根本没新消息，bridge
-- 照样 open -> 右键 -> 复制）。帧数/salt 那套也只能压窄，压不死。
--
-- 判据（2026-12-18 用户口径，照 lite helper/lib/wx_watch_daemon.lua:open_chat）：
--   一级门 = 左栏第一列第一个「微信」图标上的未读红点（rail，盒子没托盘可闪）。
--   红点连续两次采样都在后，调 `wx.lua sweep` 跑一遍：
--     双击 rail 第一个图标 → OCR 会话列各行名字 → 逐行扫红角标
--       · 目标行（文件传输助手 / File Transfer）带红 → 停，报一条新消息
--       · 别的会话带红 → 点它一下消掉一个数字（循环，直到 rail 红点全消）
--   sweep 不可用（OCR 挂了等）时退回第一行名字门兜底。
--   · 上升沿（无红 -> 有红）才报一条，红点一直在不重复报；消失后重新武装
--   · 红点要连续两次采样都在才认（防半帧/重绘瞬间的噪声）
--
-- 用法：
--   luajit wx-detect.lua            常驻（systemd 用这个）
--   luajit wx-detect.lua --probe    只抓一次，把红色统计打出来（标定/排错）
--   luajit wx-detect.lua --probe a.ppm   直接分析已有 ppm

local ffi = require("ffi")
local C = ffi.C

ffi.cdef[[
typedef unsigned long size_t;
typedef long ssize_t;
typedef unsigned int uint32_t;
typedef unsigned short sa_family_t;
int      poll(void *fds, unsigned long nfds, int timeout);
int      getpid(void);
int      socket(int domain, int type, int protocol);
int      connect(int fd, const void *addr, unsigned int addrlen);
ssize_t  send(int fd, const void *buf, size_t len, int flags);
ssize_t  recv(int fd, void *buf, size_t len, int flags);
int      setsockopt(int fd, int level, int optname, const void *optval, unsigned int optlen);
int      shutdown(int fd, int how);
struct pollfd { int fd; short events; short revents; };
struct timeval { long tv_sec; long tv_usec; };
struct sockaddr_un { sa_family_t sun_family; char sun_path[108]; };
int      mkdir(const char *pathname, unsigned int mode);
int      pipe(int fds[2]);
int      fork(void);
int      dup2(int oldfd, int newfd);
int      close(int fd);
int      read(int fd, void *buf, size_t count);
int      execlp(const char *file, const char *arg, ...);
int      fcntl(int fd, int cmd, ...);
int      gettimeofday(struct timeval *tv, void *tz);
int      waitpid(int pid, int *status, int options);
void     _exit(int status);
]]

local env = os.getenv

-- ── 常量 ──────────────────────────────────────────────────────────────────
local LOG    = env("WX_LOG")    or "/tmp/wx-detect.log"
local VFD    = env("WX_VFD")    or "/run/x98h-vfd.sock"

-- 会话列表第一行「文件传输助手」：三列布局里会话列 x 62..415，首行 y 81..145。
-- 窗口被 wechat.conf 钉在左半屏 1280x1440，用户不拖不缩放 -> 常量，不每次量。
local ROW_X, ROW_Y, ROW_W, ROW_H = 62, 81, 354, 65

-- ── 一级门：左栏第一列第一个「微信」图标上的未读红点（2026-12-18，用户口径）──
-- 盒子没有底部状态栏（没有托盘可闪），所以不抄 lite 的 SNI/tray 门，直接从
-- 左栏 rail 第一个图标的未读角标开始 —— 判据和 lite helper/lib/wxgeom.lua:rail_red
-- （也就是 wx.lua:rail_red）逐字一致：最左 80px、上半段 y<900，真红点 15x15 实心
-- n≈134；8..24px 且 n>=40 才算，照片里的碎片一律不算。
local RAIL_X, RAIL_Y, RAIL_W, RAIL_H = 0, 0, 81, 901

-- ── 一级判据：头像槽像素占比（2026-12-13，用户口径「先是用像素占比的」）──────
-- 文件传输助手是**纯微信绿方块头像**（#07C160），照片头像里没有那块绿。
-- 同一张图（125 / 2560x1440，行区 62,81 354x65）实测：
--   第 1 行 文件传输助手  头像槽绿 48.1%(804/1672)   名字区绿 0.53%
--   第 3 行 达人(照片头像) 头像槽绿  0.0%(0/1672)
-- 所以「绿只集中在头像槽」就能认出这一行，**不用 OCR、不用模型**，0ms。
-- 反例必须防：整行被选中时微信把整行刷绿（历史实测 95.6%），那时头像槽也绿
-- —— 所以名字区必须**不绿**才算数，否则判不出、退回 OCR。
-- 坐标相对行区左上角（换分辨率只改 ROW_* 和这四个）。
local AVA_X0, AVA_Y0, AVA_X1, AVA_Y1 = 4, 8, 42, 52      -- 头像槽
local NAME_X0, NAME_Y0, NAME_X1, NAME_Y1 = 45, 8, 200, 30 -- 名字（不含时间戳）
local AVA_GREEN_RATIO = 0.30      -- 头像槽绿占比 ≥30% 认（实测 48.1%，照片头像 0%）
local AVA_GREEN_MAX   = 0.05      -- ≤5% 明确不是（照片头像实测精确 0）
local NAME_GREEN_MAX  = 0.10      -- 名字区绿 ≤10% 才认（实测 0.53%；整行选中会满绿）

local POLL_MS    = tonumber(env("WX_POLL_MS")) or 1000   -- 采样周期（2026-12-19: 2000→1000，CONFIRM=2 下发现延迟 4s→2s）
-- 角标一直亮、但 bridge 那边没成功（取不到正文/投不出去）时，隔这么久再 append
-- 一条**同一个 n** 的事件行把 bridge 再叫起来一次。bridge 的游标是「成功才推进」，
-- 所以同 n 重投在没有失败的情况下是无害的空转；有失败时它就是重试开关。
-- 没有它，oneshot 的 bridge 失败一次就再也没有第二次机会（以前靠 Restart=always 兜）。
local RETRY_SEC  = tonumber(env("WX_RETRY_SEC")) or 30
local CONFIRM    = tonumber(env("WX_CONFIRM")) or 2      -- 连续几次采样都红才认
local GRAB_TIMEOUT = tonumber(env("WX_GRAB_TIMEOUT")) or 4

local function writable(d)
  local p = d .. "/.wx-detect.probe"
  local f = io.open(p, "w")
  if f then f:close() os.remove(p) return true end
  return false
end
local HOME = env("HOME") or "/root"
local RUNDIR = writable("/run") and "/run" or
  ((function() C.mkdir(HOME .. "/.cache", 493) return HOME .. "/.cache" end)())
local STATE  = env("WX_STATE")  or (RUNDIR .. "/wx-detect.state")
-- EVENTS 的默认值必须和 wx-bridge.path/service 里的"逐字节一致"（那两处写死
-- /home/box/.cache/wx-newmsg.jsonl）：以前这里是 RUNDIR，123 上 detect 以 root 跑
-- （override.conf User=root）→ writable("/run") 为真 → 写 /run/wx-newmsg.jsonl，
-- 而 inotify 盯的是 /home/box/.cache/... → 文件永远不触发、也不报错，
-- 红点亮着、bridge 一次都没被拉起（2026-12-17 排到的）。
local EVENTS = env("WX_EVENTS") or
  (writable("/home/box/.cache") and "/home/box/.cache/wx-newmsg.jsonl" or
   (RUNDIR .. "/wx-newmsg.jsonl"))

-- ── 小工具 ────────────────────────────────────────────────────────────────
local function log(fmt, ...)
  local msg = string.format("[%s] " .. fmt, os.date("%m-%d %H:%M:%S"), ...)
  io.stderr:write(msg .. "\n")
  local f = io.open(LOG, "a")
  if f then f:write(msg .. "\n") f:close() end
end

local function read_file(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function write_file(p, s)
  local f = io.open(p, "wb")
  if not f then return false end
  f:write(s) f:close() return true
end

local function sleep_ms(ms) C.poll(nil, 0, ms) end

local function now_ms()
  local tv = ffi.new("struct timeval")
  C.gettimeofday(tv, nil)
  return tonumber(tv.tv_sec) * 1000 + math.floor(tonumber(tv.tv_usec) / 1000)
end

-- ── AT-SPI 事件触发（2026-12-19，用户口径「事件驱动做首选，轮询做兜底」）──────
-- sway 里微信是 Qt 应用，无障碍事件走 at-spi 总线（org.a11y.atspi.Event.Object）。
-- 这里 fork 一个 dbus-monitor 订 TextChanged/NameChanged/ChildrenChanged 那一类
-- 「内容变了」的信号（StateChanged 是 Qt 的噪声风暴 140/s，丢掉），有信号就把
-- 主循环从 poll 里提前叫醒立刻走一遍红点门；没有信号就照旧按 POLL_MS 轮询，
-- 所以 monitor 挂了/总线没起也不影响功能（启动日志会写一行状态）。
local EV_BUDDY = "AT-SPI 事件"
local ev_fd, ev_pid, ev_tail, ev_last = nil, nil, "", 0
local ev_min_gap = 120   -- 两次事件唤醒的最小间隔，防多信号同时到达空转

local function ev_kill()
  if ev_pid then
    os.execute("kill " .. tostring(ev_pid) .. " 2>/dev/null")
    local st = ffi.new("int[1]")
    C.waitpid(ev_pid, st, 1)   -- WNOHANG，不阻塞
    ev_pid = nil
  end
  if ev_fd then C.close(ev_fd) ev_fd = nil end
  ev_tail = ""
end

local function ev_spawn()
  if ev_fd then return true end
  local fds = ffi.new("int[2]")
  if C.pipe(fds) ~= 0 then return false end
  local pid = C.fork()
  if pid < 0 then C.close(fds[0]) C.close(fds[1]) return false end
  if pid == 0 then
    C.close(fds[0])
    C.dup2(fds[1], 1)
    C.close(fds[1])
    local bus = (env("XDG_RUNTIME_DIR") or "/run/user/1000") .. "/at-spi/bus"
    C.execlp("dbus-monitor", "dbus-monitor", "--address", "unix:path=" .. bus,
             "type=signal,interface=org.a11y.atspi.Event.Object", ffi.cast("void *", nil))
    C._exit(127)
  end
  C.close(fds[1])
  ev_fd, ev_pid, ev_tail = fds[0], pid, ""
  -- O_NONBLOCK（F_SETFL=4, O_NONBLOCK=0x800）。varargs 必须显式 cast 成 int：
  -- 直接传 Lua number 会被当 double 塞进寄存器，fcntl 读到的低 32 位是 0（实测
  -- getfl 一直是 0，read 阻塞死主循环）。
  local fl = tonumber(C.fcntl(ev_fd, 3)) or 0
  local rc = C.fcntl(ev_fd, 4, ffi.cast("int", bit.bor(fl, 0x800)))
  if rc ~= 0 then
    log("%s: fcntl O_NONBLOCK 失败 rc=%d -> 不订事件，退纯轮询", EV_BUDDY, rc)
    ev_kill()
    return false
  end
  log("%s: 订阅 at-spi（pid=%d）", EV_BUDDY, pid)
  return true
end

-- 读回 monitor 的输出：返回 true = 有「内容变了」类信号
local function ev_drain()
  local buf = ffi.new("char[8192]")
  local hit = false
  for _ = 1, 8 do
    local k = C.read(ev_fd, buf, 8192)
    if k == nil or k <= 0 then break end
    ev_tail = ev_tail .. ffi.string(buf, k)
    local last = 1
    while true do
      local nl = ev_tail:find("\n", last, true)
      if not nl then break end
      local line = ev_tail:sub(last, nl - 1)
      last = nl + 1
      -- 只看信号头那一行里的 member=…
      local m = line:match("member=([A-Za-z]+)")
      if m == "TextChanged" or m == "NameChanged" or m == "ChildrenChanged" then
        hit = true
      end
    end
    ev_tail = ev_tail:sub(last)
    if #ev_tail > 8192 then ev_tail = "" end
  end
  return hit
end

-- 等下一个事件，最多 ms 毫秒（= 兜底轮询周期）。返回 true 表示被事件叫醒。
local function ev_wait(ms)
  if not ev_fd then
    if ev_pid then  -- 上一轮 monitor 挂了，收尸后重来
      local st = ffi.new("int[1]")
      C.waitpid(ev_pid, st, 1)
      ev_pid = nil
    end
    sleep_ms(ms)
    return false
  end
  local deadline = now_ms() + ms
  local pfd = ffi.new("struct pollfd[1]")
  while true do
    local left = deadline - now_ms()
    if left <= 0 then return false end
    pfd[0].fd = ev_fd
    pfd[0].events = 1     -- POLLIN
    pfd[0].revents = 0
    local rc = C.poll(pfd, 1, left)
    if rc < 0 then return false end
    if rc == 0 then return false end
    local re = pfd[0].revents
    if re == 0 then
      -- 什么都没有，重算剩余时间
    elseif bit.band(re, 1) ~= 0 then
      if ev_drain() then
        local t = now_ms()
        if t - ev_last >= ev_min_gap then
          ev_last = t
          return true
        end
      end
    end
    if bit.band(re, 24) ~= 0 then   -- POLLERR(8)|POLLHUP(16)
      log("%s: monitor 退出（revents=%d）-> 回退纯轮询", EV_BUDDY, re)
      ev_kill()
      sleep_ms(math.min(200, ms))
      return false
    end
  end
end

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function popen_ok(cmd)
  local p = io.popen(cmd .. " 2>/dev/null")
  if not p then return false end
  local out = p:read("*a") or ""
  local ok = p:close()
  return ok and true or false, out
end

-- ── 前台/后台：检测到新消息 -> 切到微信的 workspace 1 处理；未读角标消失 -> 回 desk ──
-- wx.lua 的发送链路（focus_con + 点击输入框 + wtype）要求微信真在前台，
-- 后台(desk)下会 "等 发消息 超时（库没动）"。所以检测到就切上来，处理完退回去。
local function sway_sock(way)
  local d = (way or ""):match("XDG_RUNTIME_DIR=([^ ]+)") or "/run/user/1000"
  local p = io.popen("ls " .. d .. "/sway-ipc.*.sock 2>/dev/null | head -1")
  local sock = p and (p:read("*l") or "") or ""
  if p then p:close() end
  if sock == "" then return nil end
  return d, sock
end

local function sway_ws(way, name)
  local d, sock = sway_sock(way)
  if not sock then
    log("sway_ws: 没有 sway socket，跳过切 workspace %s", name)
    return false
  end
  local cmd = string.format("XDG_RUNTIME_DIR=%s SWAYSOCK=%s timeout 5 swaymsg %s",
    shq(d), shq(sock), shq("workspace " .. name))
  local ok = popen_ok(cmd)
  log("sway_ws -> workspace %s (%s)", name, ok and "ok" or "fail")
  return ok and true or false
end

-- 微信回后台 = 直投层（desktop）的活，不是我们硬切 desk：走它的自动化口
-- click wx.hide，桌面自己决定回到哪（wx_hide -> 桌面 sway 客户端上屏 + 切 desk）。
local DSOCK = env("DESKTOP_SOCK") or "/tmp/desktop-automation.sock"
local function desk_click(id)
  local fd = C.socket(1, 1, 0)                     -- AF_UNIX, SOCK_STREAM
  if fd < 0 then return false end
  local addr = ffi.new("struct sockaddr_un")
  addr.sun_family = 1
  ffi.copy(addr.sun_path, DSOCK)
  if C.connect(fd, addr, ffi.sizeof(addr)) ~= 0 then C.close(fd); return false end
  local line = string.format('{"cmd":"click","id":"%s"}\n', id)
  C.send(fd, line, #line, 0)
  C.shutdown(fd, 1)
  local buf = ffi.new("char[?]", 65536)
  local out = ""
  while true do
    local r = C.recv(fd, buf, 65536, 0)
    if r <= 0 then break end
    out = out .. ffi.string(buf, r)
    if out:find("\n", 1, true) then break end
  end
  C.close(fd)
  return out:find('"ok":true', 1, true) ~= nil, out
end

-- ── Wayland env ───────────────────────────────────────────────────────────
-- 微信（box 用户）跑在 /run/user/1000 的 sway 上；grim 要连的就是那个 socket。
-- 写死一处、另一处就 "failed to create display"，所以先探再定。
local function pick_wayland()
  local forced = env("WX_WAYLAND")
  if forced then return forced end
  for _, d in ipairs({ "/run/user/1000", "/run/user/0" }) do
    if io.popen("test -S " .. d .. "/wayland-1 && echo yes"):read("*l") then
      local e = "XDG_RUNTIME_DIR=" .. d .. " WAYLAND_DISPLAY=wayland-1"
      local ok = popen_ok(e .. " timeout 5 grim -g '0,0 8x8' /dev/null")
      if ok then return e end
    end
  end
  return nil
end

-- ── 抓图 + PPM 解析 ───────────────────────────────────────────────────────
-- grim 只给 -g（"-g 配 -o 会被静默忽略，退回整屏 11MB"）；格式是 "x,y WxH"。
-- 没有超时它会一直等帧回调 -> 必须套 timeout。
local TMP = env("WX_TMP") or ("/tmp/wx-detect-" .. tostring(C.getpid()) .. ".ppm")

-- 启动对账要读的两个台账，都是 wx-bridge 写的，detect 只读不写：
--   BSTATE：n（已成功投出的游标）/ seq（那条消息的身份）
--   BCLAIM：<epoch>\t<n>\t<claimed|delivered|nobody>\t<正文80字>，只留最近一笔
-- 路径与 wx-bridge.lua 的默认值一致（box 用户可读，644）。
local BSTATE = env("WX_BRIDGE_STATE") or "/home/box/.cache/wx-bridge.state"
local BCLAIM = env("WX_BRIDGE_CLAIM") or "/home/box/.cache/wx-bridge.claim"

local function grab(way, x, y, w, h, out)
  return popen_ok(string.format("%s timeout %d grim -g '%d,%d %dx%d' -t ppm %s",
    way, GRAB_TIMEOUT, x, y, w, h, shq(out)))
end

-- P6 头是 "P6\n<w> <h>\n<max>\n"，maxval 后面「一个」空白才是像素数据。
local function ppm_header(d)
  local i, n, tok = 1, 0, {}
  while n < 4 do
    local s, e = d:find("[^%s]+", i)
    if not e then return nil end
    tok[#tok + 1] = d:sub(s, e)
    i, n = e + 1, n + 1
  end
  if tok[1] ~= "P6" then return nil end
  return tonumber(tok[2]), tonumber(tok[3]), i + 1
end

-- 微信绿 #07C160(7,193,96)：g 明显高、r/b 都低。
local function is_wx_green(r, g, b)
  return g >= 150 and g - r >= 80 and g - b >= 60
end

-- 某矩形里「微信绿像素」占比；矩形是相对行区左上角的。返回 ratio, hit, total
local function green_in(d, x0, y0, x1, y1)
  local w, h, off = ppm_header(d)
  if not w or not h then return nil end
  local tot, hit = 0, 0
  local ymax, xmax = math.min(h - 1, y1 - 1), math.min(w - 1, x1 - 1)
  for y = math.max(0, y0), ymax do
    local row = off + y * w * 3
    for x = math.max(0, x0), xmax do
      local i = row + x * 3
      local r, g, b = d:byte(i, i + 2)
      tot = tot + 1
      if r and is_wx_green(r, g, b) then hit = hit + 1 end
    end
  end
  if tot == 0 then return nil end
  return hit / tot, hit, tot
end

-- 一级判据：像素占比判「这一行是不是文件传输助手」。
-- true=是 / false=明确不是 / nil=判不出（整行选中、头像花、图坏了）-> 交给 OCR。
local function row_is_wanted_px(d)
  if not d or d == "" then return nil end
  local a, ah, at = green_in(d, AVA_X0, AVA_Y0, AVA_X1, AVA_Y1)
  local n = green_in(d, NAME_X0, NAME_Y0, NAME_X1, NAME_Y1)
  if not a or not n then return nil end
  if n > NAME_GREEN_MAX then return nil end        -- 整行绿底（选中）-> 判不出
  if a >= AVA_GREEN_RATIO then return true, a, ah, at end
  if a <= AVA_GREEN_MAX then return false, a, ah, at end
  return nil
end

-- 未读角标：微信红底 #FA5151（r250 g81 b81）。
-- 白字、灰时间戳、蓝/绿气泡都不满足 r-g 与 r-b 同时很大。
local function is_badge_red(r, g, b)
  return r >= 150 and r - g >= 55 and r - b >= 55 and g <= 130
end

-- 未读角标实测（2026-12-10 14:44，125 / 2560x1440，抓 62,81 354x65）：
--   红点贴在**头像右上角**，不是行的右端：屏幕 x101..115 y87..101（15x15 实心圆，
--   (250,82,82)，白数字挖掉后实心像素 146）。相对抓图区只有 x39..53 ——
--   所以判据必须扫整行；只扫右端 25% 会永远「红像素=0」（第一版就栽在这儿）。
-- ── 判据改成「红像素 / 行区面积」的比例制（2026-12-11 19:31，用户口径）──────
-- 原先是尺寸窗口（DOT_MIN_W=9 / DOT_MAX_W=28 / DOT_MIN_N=60），实测三个硬伤：
--   · DOT_MAX_W=28 把三位数角标砍死：「99+」「100+」是圆角长条，宽 30+，
--     红像素 376 个照样判 no，而且一行日志都不写；
--   · DOT_MIN_N=60 的余量是照一次渲染标定的（146/60≈2.4x），数字笔画一粗
--     掉到 50 就翻脸；
--   · 忘了角标根本不存在时它是**绝对 0**。
-- 全屏实测（125 / 2560x1440，行区 62,81 354x65 = 23010px）：
--   无角标              红=0        0.000%
--   单数字（真渲染 15x15）红=142     0.617%  ← 侧栏那个「3」同款
--   两位数（23x15）      红=185~215  0.80~0.93%
--   99+（30x15）         红=245~376  1.06~1.63%
-- 取 0.4%：单数字有 1.5x 余量，且不再给宽度设上限，三位数角标不会被砍。
-- 分母只用行区总面积，不能用绿像素：绿占比随「行是否选中」在 4.4%~95.6%
-- 之间跳（选中行绿底 95.6%、未选中行只有头像 4.4%），同一个角标按红/绿算
-- 会差 20 倍 —— 用户提的「红噪声对绿噪声」实测不可用，记在这儿防再试。
local RED_RATIO_MIN = 0.004          -- 红像素/行区面积 下限（单数字 0.617% 的 0.65 倍）
local RED_ABS_MIN = 60               -- 绝对数兜底：防小图/裁边时比例被放大
local RED_MIN_BLOB = 40              -- 单个连通块下限：滤掉照片、图标里的零散红
local DOT_GAP = 2                    -- 连通容差：抗锯齿会把圆边断成几段

-- 返回 { red=红像素数, dots={ {x0,y0,x1,y1,n}, ... } }
local function scan_red(d)
  local w, h, off = ppm_header(d)
  if not w or not h then return nil end
  local seen, pts = {}, {}
  for y = 0, h - 1 do
    local row = off + y * w * 3
    for x = 0, w - 1 do
      local i = row + x * 3
      local r, g, b = d:byte(i, i + 2)
      if r and is_badge_red(r, g, b) then pts[#pts + 1] = y * w + x end
    end
  end
  -- 连通块（容差 DOT_GAP）：角标是唯一「够方够实够小」的紧凑红块，
  -- 头像照片里的红要么面积超上限、要么形状不成块，会被下面的尺寸判定滤掉。
  local dots = {}
  for _, start in ipairs(pts) do
    if not seen[start] then
      local stack, n = { start }, 0
      local x0, y0, x1, y1 = w, h, -1, -1
      seen[start] = true
      while #stack > 0 do
        local cur = table.remove(stack)
        n = n + 1
        local cx, cy = cur % w, math.floor(cur / w)
        if cx < x0 then x0 = cx end
        if cx > x1 then x1 = cx end
        if cy < y0 then y0 = cy end
        if cy > y1 then y1 = cy end
        for dy = -DOT_GAP, DOT_GAP do
          for dx = -DOT_GAP, DOT_GAP do
            local nx, ny = cx + dx, cy + dy
            if nx >= 0 and nx < w and ny >= 0 and ny < h then
              local k = ny * w + nx
              if not seen[k] then
                local i = off + k * 3
                local r, g, b = d:byte(i, i + 2)
                if r and is_badge_red(r, g, b) then
                  seen[k] = true
                  stack[#stack + 1] = k
                end
              end
            end
          end
        end
      end
      dots[#dots + 1] = { x0 = x0, y0 = y0, x1 = x1, y1 = y1, n = n }
    end
  end
  return { red = #pts, dots = dots }
end

-- 单个红块是否够「实」。不再查宽高上限：99+/100+ 是圆角长条，宽可到 30+，
-- 原先的 DOT_MAX_W=28 就是在这儿把真角标砍掉的。
local function is_dot(d)
  return d.n >= RED_MIN_BLOB
end

-- 有红块 **且** 红像素占比达线 = 有未读角标。
-- 比例制顺带解决了「角标不见了却判成有」：无角标时 st.red 精确等于 0。
local function has_badge(st)
  if not st or st.red < RED_ABS_MIN then return false end
  if st.red / (ROW_W * ROW_H) < RED_RATIO_MIN then return false end
  for _, d in ipairs(st.dots) do
    if is_dot(d) then return true end
  end
  return false
end

-- rail 上的红点数：判据照 lite wxgeom.lua:rail_red（= wx.lua:rail_red）。
-- 真红点 15x15 n≈134；8..24px 且 n>=40 才算，照片/图标碎片不算。
local function rail_red(st)
  if not st then return 0 end
  local tot = 0
  for _, b in ipairs(st.dots) do
    local bw, bh = b.x1 - b.x0 + 1, b.y1 - b.y0 + 1
    if b.n >= 40 and bw >= 8 and bw <= 24 and bh >= 8 and bh <= 24 then
      tot = tot + 1
    end
  end
  return tot
end

-- ── 状态 ──────────────────────────────────────────────────────────────────
-- 只存 { n = 已报条数, unread = 上次采样是否红 }
-- 兼容旧格式：以前存的是 JSON {"day":..,"n":124,"hashes":{..}}，
-- 换判据后只认 n 和 unread；旧文件的 n 要接着数下去（否则 bridge 那边 n 突然归零）。
-- 主循环里用：上次 append 事件的时刻（跨 detect 重启不保留，重投一次无害）
local last_notify = 0

-- n **每次启动从 0 开始**（用户口径 2026-12-11 15:12）：detect 起来时屏幕上
-- 的红点是此刻的状态，跟上一轮数到 192 还是 500 没有任何关系；接着数只会让
-- 人对着 state 里的 192 去猜「这是第几条消息」，而它根本不是消息计数。
-- 每次运行 = 一份新的观测：红点亮着 → n=1，红点消 → 重新武装。
-- bridge 侧本来就有对齐：n < seen_n 就判「detect 重启过」把基准归零，
-- 所以这里从 0 起不会让新消息被当成旧的跳过。
-- STATE 仍然写盘，只为人工 `cat` 看「这次运行数到几」和当前红点状态。
-- seq：这条消息的**唯一身份**，不是计数。取第一次发现它的 epoch 秒，
-- 重试沿用同一个；bridge 用 seq > seen_seq 判断「这条没处理过」。
-- n 从 0 数会撞车：20:08 处理过 n=1、重启后 20:19 又数到 n=1，bridge 看
-- seen_n==1 就当旧消息吞掉（2026-12-11 20:19 实测）。seq 只增不复用，撞不上。
local function load_state()
  return { n = 0, unread = false, seq = 0 }
end

-- 往 EVENTS append 一行：wx-bridge.path 用 inotify 盯着这个文件，一写就拉起
-- wx-bridge.service 跑一遍（oneshot）。所以「有新消息」这件事只由 detect 说，
-- bridge 自己不等时间、不轮询，避免两个常驻进程互相空等。
local function notify(n, why, seq)
  last_notify = os.time()
  local line = string.format(
    '{"t":"%s","n":%d,"seq":%d,"files":[],"src":"unread-dot"}\n',
    os.date("%Y-%m-%d %H:%M:%S"), n, seq or 0)
  local f = io.open(EVENTS, "a")
  if f then f:write(line) f:close() end
  log("new message #%d（%s）", n, why)
end

local function save_state(st)
  write_file(STATE .. ".tmp", string.format("n=%d\nunread=%d\nseq=%d\n",
      st.n, st.unread and 1 or 0, st.seq or 0))
  os.rename(STATE .. ".tmp", STATE)
end

-- ── 名字门：红点只证明「第一行有未读」，不证明那是谁 ──────────────────────
-- 文件传输助手置顶是常态，但用户一置顶别人 / 拖动排序，第一行就不是它了；
-- 那时红点照样亮，bridge 却去 open 文件传输助手（那边没未读），取到的是旧正文
-- —— 看起来就是「收到消息只复制不处理」。所以红点确认后，再 OCR 认一次名字：
--   名字 = 这一行**最上面一行**里 x 最小的框（实测名字 @55,13，时间 @312,14，
--   预览正文在 y=35 的下一行，不会被当成名字）。
-- 成本：整行 354x65 OCR 实测 1.07s，**只在上升沿做一次**，红点消失才重新判。
-- 失败一律放行（OCR 挂了/抓图失败/认不出字就不拦），绝不因为认不出而把真消息丢掉。
local OCR_MOD
local function ocr()
  if OCR_MOD ~= nil then return OCR_MOD or nil end
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = src:match("^(.*)/[^/]*$") or "."
  local ok, m = pcall(dofile, dir .. "/wx-ocr.lua")
  if not ok then ok, m = pcall(dofile, "/opt/desktop/bin/wx-ocr.lua") end
  OCR_MOD = (ok and type(m) == "table" and m.available()) and m or false
  log("OCR %s", OCR_MOD and "就绪（名字门可用）"
      or ("不可用: " .. tostring(ok and m and m.error or m) .. " -> 名字门跳过"))
  return OCR_MOD or nil
end

local WANT_NAME = env("WX_WANT") or "文件传输助手 / File Transfer"
-- 少认一个字也放行（「文件传输助」「文件传输」都算）：OCR 漏字时宁可多认一条，
-- 也不要让真消息静默消失；只有明确读出**别的名字**才拦。
-- 中英双语，且口径从「文件传输」放宽成**只要带「文件」或「file」就认**
--（用户口径 2026-12-11 15:07：中文界面是「文件传输助手」，英文界面是
-- "File Transfer"/"File Transfer Assistant"，还有 OCR 把 File 读成 Fle 的情况；
--  宁可多认一条，也不要让真消息被名字门静默拦掉）。
-- 关键词逗号分隔，任一命中即认。比较前两边都去空白 + 转小写：row_name 已经
-- 去过空白，OCR 也常把 "File Transfer" 读成 "FileTransfer"，带空格比会不命中。
local WANT_LOOSE = env("WX_WANT_LOOSE") or "文件,file"

-- 名字命中哪个关键词（nil = 不是目标会话）
local function name_hit(name)
  local n = (name:lower():gsub("%s+", ""))
  for pat in WANT_LOOSE:gmatch("[^,]+") do
    local p = (pat:lower():gsub("%s+", ""))
    if p ~= "" and n:find(p, 1, true) then return p end
  end
  return nil
end

-- 名字块：y 最小那一行（容差 6px 吃掉抗锯齿/基线差），其中 x 最小者。
-- 「要有字」才算候选（2026-12-13 修）：原来纯按 x 最小取，实测红点角标和 emoji
-- 都排在名字左边 —— 2026-12-13 21:57 那条真消息就是这么被静默拦掉的：
--   [ocr] 😄 1 文件传输助手  ->  row_name 取到「😄」-> 判「不是文件传输助手」
-- 所以只有**含字母或汉字**（UTF-8 多字节 >=0x80，或 ASCII 字母）的框才配当名字，
-- 纯数字（角标「1」）和纯符号（emoji）直接跳过。
local function is_wordy(t)
  return t ~= nil and t:find("[%a\128-\255]") ~= nil
end

local function row_name(bs)
  local cand = {}
  local top = math.huge
  for _, b in ipairs(bs) do
    if is_wordy(b.text) and b.y < top then top = b.y end
  end
  if top == math.huge then return nil end
  for _, b in ipairs(bs) do
    if is_wordy(b.text) and b.y <= top + 6 then cand[#cand + 1] = b end
  end
  local best
  for _, b in ipairs(cand) do
    if not best or b.x < best.x then best = b end
  end
  return best and (best.text or ""):gsub("%s+", "") or nil
end

local ROW_PNG = env("WX_ROW_PNG") or ("/tmp/wx-detect-row-" .. tostring(C.getpid()) .. ".png")

-- true=是文件传输助手（放行）/ false=明确是别的会话（拦）/ nil=判不出（放行）
-- 两级：先像素占比（0ms，复用已抓的行区 PPM），判不出才 OCR。
local function row_is_wanted(way, d)
  local v, a = row_is_wanted_px(d)
  if v ~= nil then
    log("名字门(像素): 头像槽绿 %s -> %s", a and string.format("%.1f%%", a * 100) or "-",
        v and "是文件传输助手" or "明确不是（照片头像，没有那块绿）")
    return v
  end
  local m = ocr()
  if not m then return nil end
  if not popen_ok(string.format("%s timeout %d grim -g '%d,%d %dx%d' -t png %s",
      way, GRAB_TIMEOUT, ROW_X, ROW_Y, ROW_W, ROW_H, shq(ROW_PNG))) then
    log("名字门: 抓图失败 -> 这次放行")
    return nil
  end
  local ok, bs = pcall(m.boxes, ROW_PNG)
  os.remove(ROW_PNG)
  if not ok or type(bs) ~= "table" or #bs == 0 then
    log("名字门: OCR 无结果 -> 这次放行")
    return nil
  end
  local name = row_name(bs)
  if not name or name == "" then
    log("名字门: 没认出名字 -> 这次放行")
    return nil
  end
  local hit = name_hit(name)
  if hit then
    log("名字门: 第一行是「%s」-> 认（命中 %s）", name, hit)
    return true
  end
  log("名字门: 第一行是「%s」，不是%s -> 不报（红点在别的会话上）", name, WANT_NAME)
  return false
end

-- ── 消数字 / 认目标行：交给 wx.lua sweep（lite open_chat 口径）──────────────
-- 用户 2026-12-18 口径：参考 lite helper/lib/wx_watch_daemon.lua:open_chat，
--   「左栏红点数字 = 未读总数字，必须循环消 until 全消；目标行带红才报」。
-- 这里不再自己做名字门：调用 `wx.lua sweep [rounds]` 一次跑完
--   （双击 rail → OCR 会话列 → 目标行带红即停 / 别的红行点掉 → 重复到 rail 无红），
-- 输出一行 `sweep: <ok> (<why>) target_red=0|1 cleared=N rail=N`。
-- sweep 不可用（OCR 挂了/抓图失败/窗口不可信）时返回 scanned=false，
-- 调用方退回老的第一行名字门，绝不因为认不出而把真消息丢掉。
local SWEEP_TIMEOUT = tonumber(env("WX_SWEEP_TIMEOUT")) or 90
local SWEEP_ROUNDS  = tonumber(env("WX_SWEEP_ROUNDS")) or 10
-- 两次 sweep 的最小间隔：sweep 自己已经循环消完（rail=0）或停在目标行；
-- 它没消干净（rail>0）时隔这么久再试一次，别每 2s 点一遍微信。
local SWEEP_GAP     = tonumber(env("WX_SWEEP_GAP")) or RETRY_SEC

local function sweep(way)
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = src:match("^(.*)/[^/]*$") or "."
  local cmd = string.format("%s timeout %d luajit %s sweep %d 2>/dev/null",
      way or "", SWEEP_TIMEOUT, shq(dir .. "/wx.lua"), SWEEP_ROUNDS)
  local p = io.popen(cmd)
  if not p then return { scanned = false, why = "popen-failed" } end
  local out = p:read("*a") or ""
  p:close()
  local ok = out:match("sweep:%s*(%a+)")
  if not ok then
    return { scanned = false, why = "no-output: " .. (out:gsub("%s+", " "):sub(1, 60)) }
  end
  return {
    scanned = true,
    ok = ok == "true",
    why = out:match("sweep:%s*%a+%s*%(([^)]*)%)") or "?",
    target_red = out:match("target_red=(%d)") == "1",
    cleared = tonumber(out:match("cleared=(%d+)") or "0") or 0,
    rail = tonumber(out:match("rail=(%d+)") or "0") or 0,
  }
end

-- ── 虚拟屏提示（装了才发） ────────────────────────────────────────────────
local panel_seen = nil
local function panel(n)
  if panel_seen == nil then
    local f = io.open(VFD, "r")               -- 只是探存在性
    panel_seen = f ~= nil
    if f then f:close() end
    if not panel_seen then
      log("panel %s 不存在（未装 vfdd）-> 只写 %s", VFD, EVENTS)
    end
  end
  if not panel_seen then return end
  local fd = C.socket(1, 1, 0)
  if fd < 0 then log("panel FAILED: socket") return end
  local sa = ffi.new("struct sockaddr_un")
  sa.sun_family = 1
  ffi.copy(sa.sun_path, VFD)
  local tv = ffi.new("struct timeval", { 1, 0 })
  C.setsockopt(fd, 1, 20, tv, ffi.sizeof(tv))
  if C.connect(fd, sa, ffi.sizeof(sa)) < 0 then
    log("panel FAILED: connect %s", VFD)
    C.close(fd)
    return
  end
  local msg = string.format('{"cmd":"panel","text":"WX %d"}\n', n)
  C.send(fd, msg, #msg, 0)
  local buf = ffi.new("char[256]")
  local r = C.recv(fd, buf, 255, 0)
  C.close(fd)
  log("panel 'WX %d' -> %s", n, r > 0 and ffi.string(buf, r):gsub("%s+$", "") or "-")
end

-- ── 探针模式 ──────────────────────────────────────────────────────────────
local function probe(path)
  local d, way
  if path then
    d = read_file(path)
  else
    way = pick_wayland()
    if not way then log("probe: 找不到 wayland socket（sway/微信没起？）") return 1 end
    local out = "/tmp/wx-probe" .. tostring(os.time()) .. ".ppm"
    local ok = grab(way, RAIL_X, RAIL_Y, RAIL_W, RAIL_H, out)
    if not ok then log("probe: grim 抓图失败") return 1 end
    log("probe: %s（左栏 rail 0,%d %dx%d）", out, RAIL_Y, RAIL_W, RAIL_H)
    d = read_file(out)
  end
  if not d then log("probe: 读不到图") return 1 end
  local w, h = ppm_header(d)
  local st = scan_red(d)
  if not st then log("probe: 不是 P6 ppm") return 1 end
  log("probe: %dx%d 红色像素=%d 连通块=%d -> 左栏「微信」红点=%d",
      w, h, st.red, #st.dots, rail_red(st))
  for k, dd in ipairs(st.dots) do
    log("  dot#%d x%d..%d y%d..%d %dx%d 像素=%d%s", k, dd.x0, dd.x1, dd.y0, dd.y1,
        dd.x1 - dd.x0 + 1, dd.y1 - dd.y0 + 1, dd.n, is_dot(dd) and " <- 角标" or "")
  end
  -- 名字门：只对现场抓的图做（给了一个 ppm 路径时没有 wayland env，抓不了）
  if way then
    -- 名字门看的是会话第一行，rail 图里没有 -> 单抓一张行区
    local rowdata = ""
    local outp = "/tmp/wx-probe-row" .. tostring(os.time()) .. ".ppm"
    if grab(way, ROW_X, ROW_Y, ROW_W, ROW_H, outp) then
      rowdata = read_file(outp) or ""
      os.remove(outp)
    end
    local g = row_is_wanted(way, rowdata)
    log("probe: 名字门 = %s", g == true and "是文件传输助手 -> 会报"
        or g == false and "明确不是 -> 不报" or "判不出 -> 放行")
  else
    -- 传了 ppm 路径（离线看图）：像素那级不需要 wayland，照样能验
    local v, a = row_is_wanted_px(d)
    log("probe: 名字门(像素) = %s（头像槽绿 %s）",
        v == true and "是文件传输助手 -> 会报" or v == false and "明确不是 -> 不报"
        or "判不出 -> 该走 OCR（这里抓不了图）",
        a and string.format("%.1f%%", a * 100) or "-")
  end
  return 0
end

-- ── 启动对账 ──────────────────────────────────────────────────────────────
-- 为什么要有（2026-12-12 用户要求）：detect 每次起来 n 都从 0 数，「我这儿没有
-- 待办」**不等于**「lite 已经处理过屏幕上这条」。今天就是这么丢的：detect 因为
-- systemd 依赖环整天没起，消息一条没报，屏幕上的红点一直挂着，谁也没管。
-- 所以起来先问一句「lite 最后处理的是哪条」，再和屏幕对一下：
--   · 屏幕没有未读红点        -> 对得上，什么都不做
--   · 红点还在、第一行不是文件传输助手 -> 那是别人的未读，不报（和主循环同口径）
--   · 红点还在、是本会话      -> 这条没被处理过，用**新 seq** 重新转发最新一条
-- 新 seq 是关键：bridge 用 seq > seen_seq 判新旧，复用旧 seq 会被直接吞掉
-- （重试路径的 seq 是沿用的，所以这里必须强制拨到 bridge 游标之后）。
local function bridge_last_processed()
  local s = read_file(BSTATE) or ""
  local bn = tonumber(s:match("n=(%d+)") or "0") or 0
  local bs = tonumber(s:match("seq=(%d+)") or "0") or 0
  local epoch, cn, verdict = (read_file(BCLAIM) or ""):match("^(%d+)\t(%d+)\t([^\t\n]+)")
  return bn, bs, tonumber(epoch or "0") or 0, tonumber(cn or "0") or 0,
         verdict or "（无台账）"
end

local function startup_reconcile(way, st)
  local bn, bs, cepoch, cn, verdict = bridge_last_processed()
  local when = (cepoch > 0) and os.date("%Y-%m-%d %H:%M:%S", cepoch) or "从未"
  if not grab(way, RAIL_X, RAIL_Y, RAIL_W, RAIL_H, TMP) then
    log("对账: grim 失败，跳过（不影响正常轮询；lite 最后处理 n=%d %s @%s）",
        cn, verdict, when)
    return
  end
  local raildata = read_file(TMP) or ""
  local dots = rail_red(scan_red(raildata))
  os.remove(TMP)
  if dots == 0 then
    log("对账: lite 最后处理 n=%d（%s @%s），bridge 游标 n=%d seq=%d；"
        .. "左栏「微信」无红点 -> 对得上，不动", cn, verdict, when, bn, bs)
    return
  end
  -- 红点还在：跑一遍 sweep（lite 口径，循环消数字；别的会话的红点顺手清掉）
  local sw = sweep(way)
  local gate
  if sw.scanned and sw.why ~= "no-ocr" then
    log("对账: sweep ok=%s why=%s target_red=%s cleared=%d rail=%d",
        tostring(sw.ok), tostring(sw.why), tostring(sw.target_red), sw.cleared, sw.rail)
    gate = sw.target_red and true or false
  else
    log("对账: sweep 不可用（%s）-> 退回第一行名字门", tostring(sw.why))
    local rowdata = ""
    if grab(way, ROW_X, ROW_Y, ROW_W, ROW_H, TMP) then
      rowdata = read_file(TMP) or ""
      os.remove(TMP)
    end
    gate = row_is_wanted(way, rowdata)
  end
  if gate == false then
    log("对账: 左栏有 %d 个红点，但目标行（%s）没有红角标 -> 不报（lite 最后处理 n=%d %s @%s）",
        dots, WANT_NAME, cn, verdict, when)
    return
  end
  st.n = st.n + 1
  local sq = os.time()
  if sq <= (st.seq or 0) then sq = (st.seq or 0) + 1 end
  if sq <= bs then sq = bs + 1 end   -- 必须晚于 bridge 游标，否则被当旧消息吞掉
  st.seq, st.unread = sq, true
  save_state(st)
  log("对账: lite 最后处理 n=%d（%s @%s），屏幕还有未读 -> 重新转发最新一条"
      .. "（n=%d 新 seq=%d，bridge 游标 seq=%d）", cn, verdict, when, st.n, sq, bs)
  notify(st.n, "启动对账：未读还挂着，重新转发最新一条", st.seq)
  panel(st.n)
end


-- ── AT-SPI 主路：读会话行的未读角标 ──────────────────────────────────────
-- 微信退到 desk workspace（后台模式）时 grim 抓到的是桌面，像素红点/OCR 全瞎；
-- AT-SPI 树照样可读，后台模式只能靠这条。a11y 读不到（可用=false）才落回像素门。
local A11Y_MOD = nil
local function a11y_mod()
  if A11Y_MOD ~= nil then return A11Y_MOD or nil end
  local ok, m = pcall(dofile, "/opt/desktop/bin/wx-a11y.lua")
  A11Y_MOD = (ok and m) or false
  if not A11Y_MOD then log("a11y 加载失败 -> 退回像素红点门") end
  return A11Y_MOD or nil
end

-- 目标会话行（第一行是 File Transfer/文件传输助手 的 list item）：
-- name 由 "\n" 分段 = 名字 | Pinned to top | [未读数] | 预览 | 时间 |
local function a11y_target_row()
  local m = a11y_mod()
  if not m or not m.locate_all then return nil end
  local ok, list = pcall(m.locate_all, { app = "wechat", role = "list item",
                                         showing = true, max = 8000, depth = 30 })
  if not ok or type(list) ~= "table" or #list == 0 then return nil end
  for _, r in ipairs(list) do
    if r.cx and r.cx < 400 then
      local nm = tostring(r.name or "")
      local lines = {}
      for seg in nm:gmatch("[^\n]+") do lines[#lines + 1] = seg end
      local first = (lines[1] or ""):lower()
      if first:find("file transfer", 1, true) or lines[1] == "文件传输助手" then
        local badge, preview, when = false, "", ""
        for i, seg in ipairs(lines) do
          if i == 1 then
            -- 第一行就是会话名，不是预览
          elseif seg:match("^%s*%[%d+%+?%]%s*$") then
            badge = true
          elseif seg:match("^%d%d?:%d%d$") or seg == "Yesterday"
                 or seg:match("^%d%d:%d%d$") then
            when = seg
          elseif seg == "Pinned to top" or seg == "Mute Notifications" then
            -- 元信息，跳过
          elseif not seg:match("^%s*$") and preview == "" then
            preview = seg
          end
        end
        return { badge = badge, preview = preview, when = when }
      end
    end
  end
  return nil
end

-- ── 主循环 ────────────────────────────────────────────────────────────────
local function main()
  local st = load_state()
  log("start: row=%d,%d %dx%d poll=%dms confirm=%d n=%d unread=%d",
      ROW_X, ROW_Y, ROW_W, ROW_H, POLL_MS, CONFIRM, st.n, st.unread and 1 or 0)

  -- gate：这一轮红点的名字门结论（nil=还没判/判不出，true=认，false=明确是别的会话）。
  -- 红点一直亮时不能每 2s 都 OCR 一遍，所以判一次就缓存，红点消失才清零。
  -- warmed：OCR 预热只做一次，且**等微信起来（wayland socket 出现）之后**才做。
  -- detect 是开机就常驻的，那时候微信还没起、warmup 白读 1.1s 模型，一点用没有；
  -- 真正需要模型的时刻是「red 上升沿 -> 过名字门」，所以把预热挂在 socket 出现
  -- 那一刻：1.08s 的 dofile 从「用户发消息后的关键路径」挪到「微信刚起来的空闲
  -- 时刻」，顺带焐热 .so/词表/模型页缓存，wx-bridge 那个短命进程 dofile 同一份
  -- 文件时也快（两进程共享只读页）。
  -- 名字门不是必需的（判不出就放行），所以预热失败也不退出，只记一行。
  local way, red_run, said_noway, gate, warmed = nil, 0, false, nil, false
  local last_ev_try = 0
  -- 名字门只在 red 上升沿做一次（要抓会话第一行），红点一直亮就复用缓存。
  local last_dots = 0
  -- sweep（消数字+认目标行）上次跑的 epoch 秒；节流用。
  local last_sweep = 0
  -- 启动对账只做一次（wayland 出现 + OCR 预热之后）。做完置 true，
  -- 之后完全交给红点上升沿，不重复打扰 bridge。
  local reconciled = false
  -- 这是本进程自己切上去的前台（用户手动切的不动它，处理完也别把用户拽走）
  local fg_on = false
  local function fg_enter()
    if fg_on then return end
    if sway_ws(way, "1") then fg_on = true end
  end
  local function fg_leave()
    if not fg_on then return end
    fg_on = false
    -- 微信回后台交给直投层：它决定把桌面（或别的 app）摆上来
    local ok, raw = desk_click("wx.hide")
    log("问直投层 wx.hide -> %s", ok and "ok" or ("fail: " .. tostring(raw):gsub("\n", " "):sub(1, 120)))
    if not ok then sway_ws(way, "desk") end
  end
  while true do
    -- 没人接 wayland（微信/会话没起）就只等，不猜、不报
    if not way then
      way = pick_wayland()
      if not way then
        if not said_noway then
          log("no wayland socket（微信没起？）-> 每 %dms 重探", POLL_MS)
          said_noway = true
        end
      else
        said_noway = false
        log("wayland: %s", way)
        -- 微信刚起来，趁现在（用户还没发消息）把模型读进内存。
        -- 失败不退出：名字门判不出本来就放行。
        if not warmed then
          warmed = true
          local t0 = os.clock()
          local m = ocr()
          log("OCR 预热：%s（%.2fs）", m and "就绪" or "不可用，名字门跳过", os.clock() - t0)
        end
      end
    end

    -- 起来第一件事：和 lite 那边对一次账（只做一次，wayland 有了才能抓图）
    if way and not reconciled then
      reconciled = true
      startup_reconcile(way, st)
    end

    -- 事件源：sway 会话起来了才去订阅（总线在 /run/user/1000 里）；挂了就每 5s 重试
    if way and not ev_fd and now_ms() - (last_ev_try or 0) > 5000 then
      last_ev_try = now_ms()
      ev_spawn()
    end

    if way then
      -- 主路：AT-SPI。微信藏在后台时 grim 抓到的是桌面，像素门必漏，所以先走 a11y。
      local arow = a11y_target_row()
      if arow then
        -- key = 时间|预览|角标：角标清不掉（后台没开聊天窗）也不会重复报同一行
        local key = (arow.when or "") .. "|" .. (arow.preview or "") ..
                    "|" .. (arow.badge and "1" or "0")
        if arow.badge then
          if st.last_key ~= key then
            st.n = st.n + 1
            local sq = os.time()
            if sq <= (st.seq or 0) then sq = (st.seq or 0) + 1 end
            st.seq, st.unread, st.last_key = sq, true, key
            save_state(st)
            fg_enter()
            notify(st.n, "AT-SPI：文件传输助手未读角标 [" .. (arow.preview or "") .. "] @ " .. (arow.when or ""), st.seq)
            panel(st.n)
          elseif os.time() - last_notify >= RETRY_SEC then
            fg_enter()
            notify(st.n, string.format("AT-SPI：未读角标还在（%ds 重叫 bridge）", RETRY_SEC), st.seq)
          end
        elseif st.unread then
          st.unread, st.last_key = false, key
          save_state(st)
          log("AT-SPI：未读角标消失 -> 重新武装（已报 %d）", st.n)
          fg_leave()
        end
      else
      -- 兜底（a11y 不可用）：一级门：左栏「微信」图标上的红点数字（没有托盘可闪，从这里起手）
      if not grab(way, RAIL_X, RAIL_Y, RAIL_W, RAIL_H, TMP) then
        log("grim 失败 -> 重探 wayland")
        way = nil
      else
        local raildata = read_file(TMP) or ""
        last_dots = rail_red(scan_red(raildata))
        local red = last_dots > 0
        os.remove(TMP)
        if red then
          red_run = red_run + 1
          if red_run >= CONFIRM then
            -- 红底白字还挂着：每 SWEEP_GAP 跑一遍 sweep（消噪音数字 + 看目标行
            -- 带不带红）。目标行带红才叫 bridge；纯噪音由 sweep 自己点掉，
            -- 直到 rail 红底白字没了（red=false）逻辑才结束。
            local sw
            if os.time() - last_sweep >= SWEEP_GAP then
              last_sweep = os.time()
              sw = sweep(way)
              if sw.scanned and sw.why ~= "no-ocr" then
                log("sweep: ok=%s why=%s target_red=%s cleared=%d rail=%d",
                    tostring(sw.ok), tostring(sw.why), tostring(sw.target_red),
                    sw.cleared, sw.rail)
              else
                log("sweep 不可用（%s）-> 退回第一行名字门", tostring(sw.why))
              end
            end
            local scanned = sw and sw.scanned and sw.why ~= "no-ocr"
            local need_bridge, why_notify
            if scanned then
              need_bridge = sw.target_red
              why_notify = string.format("文件传输助手带红（sweep 清掉 %d 个噪音）",
                                         sw.cleared)
            elseif not st.unread then
              -- sweep 没跑/不可用：老的第一行名字门兜底（判不出 -> 放行）
              local rowdata = ""
              if grab(way, ROW_X, ROW_Y, ROW_W, ROW_H, TMP) then
                rowdata = read_file(TMP) or ""
                os.remove(TMP)
              end
              local g = row_is_wanted(way, rowdata)
              need_bridge = (g ~= false)
              why_notify = "名字门判不出，放行"
            else
              need_bridge = true
              why_notify = "重叫 bridge"
            end
            if not st.unread then
              if need_bridge then
                -- 上升沿：这是「有新消息」唯一的出处
                -- seq 用 epoch 秒：单调、重启不复用，bridge 靠它判新旧。
                -- 同一秒内两条会撞同一个 os.time()，强制 +1 保证严格递增。
                st.n = st.n + 1
                local sq = os.time()
                if sq <= (st.seq or 0) then sq = (st.seq or 0) + 1 end
                st.seq = sq
                st.unread = true
                save_state(st)
                notify(st.n, string.format("左栏「微信」红点 %d 个（%s）",
                         last_dots, why_notify), st.seq)
                panel(st.n)
              end
              -- need_bridge == false：红点全在噪音会话上，sweep 已点掉；
              -- rail 红底白字消失后 red=false 那一支才重新武装
            elseif os.time() - last_notify >= RETRY_SEC and need_bridge then
              -- 角标还亮着、目标行还带红 = 那条还没被 bridge 成功处理（成功的话
              -- lite 那边回话会把未读消掉）。同一个 n 再叫一次 bridge。
              notify(st.n, string.format("红点仍亮（%d 个），重叫 bridge（%ds）",
                                          last_dots, RETRY_SEC), st.seq)
            end
          end
        else
          red_run = 0
          gate = nil            -- 红点没了，下一轮红点重新过名字门
          if st.unread then
            st.unread = false
            save_state(st)
            log("未读红点消失 -> 重新武装（已报 %d）", st.n)
          end
        end
      end
      end   -- if arow then ... else（像素兜底）
    end

    -- 首选：等 AT-SPI 事件（最多 POLL_MS）；没事件就是兜底轮询照旧跑一遍。
    -- 打字时输入框每敲一个字都有 TextChanged，日志按 5s 节流，别把日志刷爆。
    if ev_wait(POLL_MS) then
      local t = os.time()
      if t - (ev_log_last or 0) >= 5 then
        ev_log_last = t
        log("事件唤醒：at-spi 内容变化 -> 立刻过红点门")
      end
    end
  end
end

-- ── 入口 ──────────────────────────────────────────────────────────────────
local arg1, arg2 = ...
if arg1 == "--probe" then
  os.exit(probe(arg2))
end
main()

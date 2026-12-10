#!/usr/bin/env luajit
-- 微信新消息检测（LuaJIT + FFI + grim）—— 只认「文件传输助手」那一行的红色未读数。
--
-- 为什么不用数据库：微信 4.x 的 message_0.db 是 SQLCipher，读不出内容，只能比字节；
-- 而微信一启动/一登录就会打开库、重放 WAL、checkpoint，字节必然变，于是「刚登录那
-- 几十秒」全是误报（2026-12-10 实测：#123/#124 是空的，屏幕上根本没新消息，bridge
-- 照样 open -> 右键 -> 复制）。帧数/salt 那套也只能压窄，压不死。
--
-- 现在的判据就是眼睛能看到的那一个：会话列表**第一行**右侧有没有**红色未读角标**
-- （微信红底白字 #FA5151）。有红 = 真有未读；没有 = 什么都没有。
--   · 只扫第一行（x 62..415, y 81..145）：文件传输助手常驻第一行（置顶）
--   · 只看行右端 25%：红点贴行右边缘，头像/名字里的红色一律不在这个带里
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
struct pollfd { int fd; short events; short revents; };
struct timeval { long tv_sec; long tv_usec; };
struct sockaddr_un { sa_family_t sun_family; char sun_path[108]; };
int      mkdir(const char *pathname, unsigned int mode);
]]

local env = os.getenv

-- ── 常量 ──────────────────────────────────────────────────────────────────
local LOG    = env("WX_LOG")    or "/tmp/wx-detect.log"
local VFD    = env("WX_VFD")    or "/run/x98h-vfd.sock"

-- 会话列表第一行「文件传输助手」：三列布局里会话列 x 62..415，首行 y 81..145。
-- 窗口被 wechat.conf 钉在左半屏 1280x1440，用户不拖不缩放 -> 常量，不每次量。
local ROW_X, ROW_Y, ROW_W, ROW_H = 62, 81, 354, 65

local POLL_MS    = tonumber(env("WX_POLL_MS")) or 2000   -- 采样周期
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
local EVENTS = env("WX_EVENTS") or (RUNDIR .. "/wx-newmsg.jsonl")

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

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function popen_ok(cmd)
  local p = io.popen(cmd .. " 2>/dev/null")
  if not p then return false end
  local out = p:read("*a") or ""
  local ok = p:close()
  return ok and true or false, out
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

-- 未读角标：微信红底 #FA5151（r250 g81 b81）。
-- 白字、灰时间戳、蓝/绿气泡都不满足 r-g 与 r-b 同时很大。
local function is_badge_red(r, g, b)
  return r >= 150 and r - g >= 55 and r - b >= 55 and g <= 130
end

-- 未读角标实测（2026-12-10 14:44，125 / 2560x1440，抓 62,81 354x65）：
--   红点贴在**头像右上角**，不是行的右端：屏幕 x101..115 y87..101（15x15 实心圆，
--   (250,82,82)，白数字挖掉后实心像素 146）。相对抓图区只有 x39..53 ——
--   所以判据必须扫整行；只扫右端 25% 会永远「红像素=0」（第一版就栽在这儿）。
local DOT_MIN_W, DOT_MAX_W = 9, 28   -- 角标 bbox 宽高范围（px）
local DOT_MIN_N = 60                 -- 角标实心像素下限（15x15 圆实测 146）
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

local function is_dot(d)
  local dw, dh = d.x1 - d.x0 + 1, d.y1 - d.y0 + 1
  return d.n >= DOT_MIN_N
     and dw >= DOT_MIN_W and dh >= DOT_MIN_W
     and dw <= DOT_MAX_W and dh <= DOT_MAX_W
end

-- 有一个「够方、够实、够小」的红块 = 有未读角标
local function has_badge(st)
  if not st then return false end
  for _, d in ipairs(st.dots) do
    if is_dot(d) then return true end
  end
  return false
end

-- ── 状态 ──────────────────────────────────────────────────────────────────
-- 只存 { n = 已报条数, unread = 上次采样是否红 }
-- 兼容旧格式：以前存的是 JSON {"day":..,"n":124,"hashes":{..}}，
-- 换判据后只认 n 和 unread；旧文件的 n 要接着数下去（否则 bridge 那边 n 突然归零）。
local function load_state()
  local s = read_file(STATE) or ""
  local n = tonumber(s:match("n=(%d+)") or s:match('"n"%s*:%s*(%d+)') or "0") or 0
  local unread = s:match("unread=(%d)") == "1" or s:match('"unread"%s*:%s*(%d)') == "1"
  return { n = n, unread = unread }
end

local function save_state(st)
  write_file(STATE .. ".tmp", string.format("n=%d\nunread=%d\n", st.n, st.unread and 1 or 0))
  os.rename(STATE .. ".tmp", STATE)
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
  local d
  if path then
    d = read_file(path)
  else
    local way = pick_wayland()
    if not way then log("probe: 找不到 wayland socket（sway/微信没起？）") return 1 end
    local out = "/tmp/wx-probe" .. tostring(os.time()) .. ".ppm"
    local ok = grab(way, ROW_X, ROW_Y, ROW_W, ROW_H, out)
    if not ok then log("probe: grim 抓图失败") return 1 end
    log("probe: %s", out)
    d = read_file(out)
  end
  if not d then log("probe: 读不到图") return 1 end
  local w, h = ppm_header(d)
  local st = scan_red(d)
  if not st then log("probe: 不是 P6 ppm") return 1 end
  log("probe: %dx%d 红色像素=%d 连通块=%d -> 未读=%s",
      w, h, st.red, #st.dots, has_badge(st) and "YES" or "no")
  for k, d in ipairs(st.dots) do
    log("  dot#%d x%d..%d y%d..%d %dx%d 像素=%d%s", k, d.x0, d.x1, d.y0, d.y1,
        d.x1 - d.x0 + 1, d.y1 - d.y0 + 1, d.n, is_dot(d) and " <- 角标" or "")
  end
  return 0
end

-- ── 主循环 ────────────────────────────────────────────────────────────────
local function main()
  local st = load_state()
  log("start: row=%d,%d %dx%d poll=%dms confirm=%d n=%d unread=%d",
      ROW_X, ROW_Y, ROW_W, ROW_H, POLL_MS, CONFIRM, st.n, st.unread and 1 or 0)

  local way, red_run, said_noway = nil, 0, false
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
      end
    end

    if way then
      if not grab(way, ROW_X, ROW_Y, ROW_W, ROW_H, TMP) then
        log("grim 失败 -> 重探 wayland")
        way = nil
      else
        local red = has_badge(scan_red(read_file(TMP) or ""))
        os.remove(TMP)
        if red then
          red_run = red_run + 1
          if red_run >= CONFIRM and not st.unread then
            st.n = st.n + 1
            st.unread = true
            save_state(st)
            local line = string.format(
              '{"t":"%s","n":%d,"files":[],"src":"unread-dot"}\n',
              os.date("%Y-%m-%d %H:%M:%S"), st.n)
            local f = io.open(EVENTS, "a")
            if f then f:write(line) f:close() end
            log("new message #%d（第一行红色未读角标）", st.n)
            panel(st.n)
          end
        else
          red_run = 0
          if st.unread then
            st.unread = false
            save_state(st)
            log("未读角标消失 -> 重新武装（已报 %d）", st.n)
          end
        end
      end
    end

    sleep_ms(POLL_MS)
  end
end

-- ── 入口 ──────────────────────────────────────────────────────────────────
local arg1, arg2 = ...
if arg1 == "--probe" then
  os.exit(probe(arg2))
end
main()

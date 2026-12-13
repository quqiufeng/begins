#!/usr/bin/env luajit
-- navinject.lua — 把 browser-nav.js 注入 chromium 每个文档（方向键选 URL / OK 进入）
--
-- 常驻：每 2s 看一次 /json/list，对每个 page target 开一条 CDP websocket，
-- 发 Page.addScriptToEvaluateOnNewDocument（之后每次导航自动注入）+ Runtime.evaluate
-- （当前这只页面立刻生效）。target 变了（chromium 重启 / 新标签）就重连重注。
--
-- 用法: luajit navinject.lua [/opt/desktop/deploy/browser-nav.js] [9222]
local bit  = require("bit")
local band = bit.band

local SRC_PATH = arg[1] or "/opt/desktop/deploy/browser-nav.js"
local PORT     = arg[2] or "9222"
local LIB_PATH = os.getenv("NAVINJECT_CDPLIB") or "/opt/desktop/deploy/cdplib.lua"
local LOG_PATH = "/tmp/navinject.log"

-- cdplib 加载时读全局 arg[3] 定 CDP 端口，先塞好
arg = { [3] = PORT }
local lib = dofile(LIB_PATH)

-- 单实例：浏览器每次启动都会把我们拉起来，重复的实例立刻退出，
-- 不要在启动命令里用 pkill -f 杀同名进程——那条命令行本身也含 "navinject.lua"，
-- 会把自己所在的 sh -c 一起杀掉（实测浏览器刚起来就被杀、退出码 0）。
local PID_PATH = "/run/navinject.pid"
local function own_pid()
	local ok, ffi = pcall(require, "ffi")
	if not ok then return nil end
	pcall(ffi.cdef, "int getpid(void);")
	return tonumber(ffi.C.getpid())
end
local function already_running()
	local f = io.open(PID_PATH, "r")
	if not f then return false end
	local pid = tonumber((f:read("*a") or ""):match("%d+"))
	f:close()
	if not pid or pid == 0 then return false end
	return os.execute("kill -0 " .. pid .. " 2>/dev/null") == 0
end

local function log(fmt, ...)
	local s = fmt:format(...)
	local f = io.open(LOG_PATH, "a")
	if f then f:write(os.date("%H:%M:%S "), s, "\n") f:close() end
end

local function read_src()
	local f = io.open(SRC_PATH, "r")
	if not f then return nil end
	local s = f:read("*a")
	f:close()
	return s
end

-- cage 0.2 冷启动竞态自愈（2026-12-13 实机确认）
-- 症状：浏览器冷启动后整页缩在左上角约 1/3，卡片和标题只有正常的一半、
--   右侧大片空白；而 DOM 量出来全对（innerWidth=2560、卡片 585px），
--   连 Page.captureScreenshot 也是完整 2560x1440，只有实际输出（grim 抓屏）是错的。
-- 原因：cage 0.2 的 view 只能贴左上角（lx/ly 写死 0，无配置项、无 IPC），
--   chromium 首个 xdg_toplevel 的 buffer 尺寸不等于输出尺寸时它不做拉伸，直接裁。
-- 修法：逼一次 surface 重配置。**只能用 Emulation 改渲染视口，绝不能碰 windowState。**
--   在 --kiosk 窗口上 setWindowBounds normal 会留下一个带标签栏的残留缓冲区，
--   cage 之后在该帧与 fullscreen 帧之间交替扫描输出，屏幕上就是「两个橙框同时亮、
--   页面上下抖 44px」——看着像双焦点，其实是两个窗口形态两张 buffer 在轮播。
--   改 windowState 这一步已实测有害，删掉；Emulation override→clear 只动渲染视口。
-- 只在 kiosk 首页做，每个 chromium 生命周期一次（alive() 掉了就清 healed）。
local healed = {}
local heal_wait = {}   -- wsurl -> 已等待的轮数（窗口还没 configure 时重连重试）

-- 一条连接 = 一个 target
local function open_target(wsurl, src, url)
	local path = wsurl:match("^wss?://[^/]+(/.*)$")
	if not path then return nil, "无法解析 ws url" end
	local ws, err = lib.ws_open(path)
	if not ws then return nil, err end

	local function rpc(id, method, params)
		local msg = { '"id":' .. id, '"method":"' .. method .. '"' }
		if params then msg[#msg + 1] = '"params":' .. params end
		ws.send_frame("{" .. table.concat(msg, ",") .. "}")
		-- 读回这一条的响应（最多等几个包，别的通知跳过）
		for _ = 1, 6 do
			local fr = ws.recv_frame()
			if not fr then return nil end
			if fr.op == 1 and fr.payload:find('"id":' .. id, 1, true) then
				return fr.payload
			end
		end
		return nil
	end

	-- 首页是我们自己的静态文件，导航 JS 就写在 browser-home.html 里（自带 keydown：
	-- e.repeat 丢弃 / 150ms 去重 / 几何最近 / 行尾换行 / Enter 点击）。
	-- 再注入一份 browser-nav.js 只会多出第二个 document.keydown：同一个键两个处理器
	-- 各 step() 一次（A→B 再 B→C），一次按键跳两格。所以首页一律不注入。
	-- 注入只服务于外网站点。
	local self_page = url and url:find("browser%-home%.html") ~= nil

	local ok_body = rpc(1, "Page.enable")
	if not ok_body then ws.close() return nil, "Page.enable 无响应" end
	if not self_page then
		local escaped = lib.jenc(src)
		local r = rpc(2, "Page.addScriptToEvaluateOnNewDocument",
			'{"source":' .. escaped .. ',"runImmediately":true}')
		-- 老版本 chromium 不认 runImmediately，参数报错就用不带它的再来一次
		if r and r:find('"error"', 1, true) then
			r = rpc(3, "Page.addScriptToEvaluateOnNewDocument", '{"source":' .. escaped .. '}')
		end
		-- 当前页面（如果是老版本浏览器没有 runImmediately，靠这条补上）
		rpc(4, "Runtime.evaluate", '{"expression":' .. escaped .. ',"returnByValue":true}')
	end

	-- 冷启动 surface 尺寸竞态自愈，见函数上方注释。
	-- 只用 Emulation 逼一次 surface 重配置，绝不碰 windowState（理由见上）。
	--
	-- **必须先等窗口被 cage configure 成满屏再动手**（2026-12-13 踩过，别删这个门限）：
	-- 本进程在 chromium 刚起、wayland 窗口还没 configure 时就会连上 CDP，那时
	-- innerWidth 是 chromium 自己的初始最小窗口（实测 532x163）。拿这个值去
	-- override→clear，等于把 532x163 钉成 surface 尺寸：页面在 532x163 里重排，
	-- 只排得下前两张卡、右边和下面全空、还带横竖滚动条，clear 之后**再也回不到
	-- 2560x1440**（DOM 之后报 2560 也没用，那尺寸没提交到 surface）。
	-- 判据：窗口 configure 好后 innerWidth 与 screen.width 一致，拿它对齐。
	if self_page and not healed[wsurl] then
		local ir = rpc(10, "Runtime.evaluate",
			'{"expression":"innerWidth+\'x\'+innerHeight+\'/\'+screen.width","returnByValue":true}')
		local a, b, c = nil, nil, nil
		if ir then a, b, c = ir:match('"value"%s*:%s*"(%d+)x(%d+)/(%d+)"') end
		local w, h, SW = tonumber(a), tonumber(b), tonumber(c)
		local ready = w and h and SW and w >= 640 and SW >= 640 and w >= SW - 32
		if ready then
			rpc(11, "Emulation.setDeviceMetricsOverride",
				'{"width":' .. (w - 1) .. ',"height":' .. (h - 1)
				.. ',"deviceScaleFactor":1,"mobile":false}')
			os.execute("sleep 0.3")
			rpc(12, "Emulation.clearDeviceMetricsOverride")
			healed[wsurl] = true
			log("heal viewport ok %sx%s (emulation, no windowState)", tostring(w), tostring(h))
		else
			heal_wait[wsurl] = (heal_wait[wsurl] or 0) + 1
			if heal_wait[wsurl] >= 8 then
				healed[wsurl] = true
				log("heal viewport give up after %d tries: innerWidth=%sx%s screen=%s",
					heal_wait[wsurl], tostring(a) or "?", tostring(b) or "?", tostring(c) or "?")
				return ws
			end
			log("heal viewport wait #%d: innerWidth=%sx%s screen=%s (窗口还没 configure)",
				heal_wait[wsurl], tostring(a) or "?", tostring(b) or "?", tostring(c) or "?")
			-- 关掉连接交给 sweep 下一轮重连重试：heal 只在 open_target 里做，
			-- 连接一旦留下就再也不会进来了（这就是之前错误尺寸被钉死的原因）。
			pcall(ws.close)
			return nil, "wait-window"
		end
	end
	return ws
end

local conns = {}   -- wsurl -> ws

local function alive()
	local p = io.popen("pgrep -x chromium >/dev/null 2>&1 && echo y")
	if not p then return false end
	local s = p:read("*a")
	p:close()
	return s and s:find("y") ~= nil
end

local function sweep(src)
	local body
	local ok, st, b = pcall(lib.http_get_json_list)
	if ok and st == "200" then body = b end
	if not body then return end
	local list = lib.jdec(body) or {}
	local seen = {}
	for _, t in ipairs(list) do
		if t.type == "page" and t.webSocketDebuggerUrl then
			local u = t.webSocketDebuggerUrl
			seen[u] = true
			if not conns[u] then
				local ws, err = open_target(u, src, t.url)
				if ws then
					conns[u] = ws
					log("inject ok %s (%s)", tostring(t.url), u:match("/devtools/page/(%w+)"))
				elseif err ~= "wait-window" then
					log("inject fail %s: %s", tostring(t.url), tostring(err))
				end
			end
		end
	end
	-- 消失的 target 收掉连接（chromium 退出/关标签时连接已断，close 无害）
	for u, ws in pairs(conns) do
		if not seen[u] then pcall(ws.close) conns[u] = nil end
	end
end

if already_running() then
	log("already running, exit")
	os.exit(0)
end
local me = own_pid()
if me then local f = io.open(PID_PATH, "w") if f then f:write(tostring(me), "\n") f:close() end end

log("start, src=%s port=%s", SRC_PATH, PORT)
local last_src = nil
while true do
	if not alive() then
		for u, ws in pairs(conns) do pcall(ws.close) conns[u] = nil end
		-- chromium 退出：下轮是新生命周期，自愈要重新允许一次
		for k in pairs(healed) do healed[k] = nil end
		for k in pairs(heal_wait) do heal_wait[k] = nil end
		os.execute("sleep 2")
	else
		local src = read_src()
		if src and src ~= last_src then
			-- 脚本内容变了（重新部署）：清掉旧连接，强制重注一遍
			if last_src then
				for u, ws in pairs(conns) do pcall(ws.close) conns[u] = nil end
			end
			last_src = src
		end
		if src then sweep(src) end
		os.execute("sleep 2")
	end
end

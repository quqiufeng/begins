#!/usr/bin/env luajit
-- warm.lua —— 在 splash 盖着屏幕的那段时间，用 CDP 把 chromium 的首页首帧逼出来。
--
-- 为什么需要它（2026-12-13 实测）：
--   splash（xdg-shell 窗口）一上去就成了 cage 里最后 map 的窗口，chromium 被压在下面。
--   chromium 被遮挡时不提交新帧 → 撤掉 splash 之后它才开始画，实测快照撤除后
--   7s 仍全黑、11s 才半张、15s 才完整（基线本来是 4.9s 完整）。等于把黑屏挪到了后面。
--
--   修法：遮挡期间主动调 Page.captureScreenshot —— 这条会强制 renderer 合成一帧，
--   不管窗口是否可见。等首页 DOM 就绪 + 截到非纯背景的图，说明真帧已经在了，
--   再撤 splash，屏上从快照直接切到真首页，中间不再有黑。
--
-- 用法: luajit warm.lua [9222] [标记文件]
--   成功 touch 标记文件；失败也 touch（带 .fail 后缀），让启动脚本永远能往下走。
local PORT = arg[1] or "9222"
local FLAG = arg[2] or "/tmp/warm-done"

arg = { [3] = PORT }
local lib = dofile(os.getenv("WARM_CDPLIB") or "/opt/desktop/deploy/cdplib.lua")

local function log(fmt, ...)
	local f = io.open("/tmp/warm.log", "a")
	if f then f:write(os.date("%H:%M:%S "), fmt:format(...), "\n") f:close() end
end

local function touch(p)
	local f = io.open(p, "w")
	if f then f:write(os.date("%s"), "\n") f:close() end
end

local ffi = require("ffi")
-- 逐条 cdef：合成一条的话，struct 重定义会把后面函数的声明一起废掉
-- （踩过：pcall 吞了 "attempt to redefine" 导致 nanosleep 未声明，整个脚本秒退）。
pcall(ffi.cdef, "struct w_timespec { long tv_sec; long tv_nsec; };")
pcall(ffi.cdef, "int clock_gettime(int, struct w_timespec *);")
pcall(ffi.cdef, "int nanosleep(const struct w_timespec *, struct w_timespec *);")

local function now_ms()
	local ts = ffi.new("struct w_timespec")
	ffi.C.clock_gettime(1, ts)   -- CLOCK_MONOTONIC
	return tonumber(ts.tv_sec) * 1000 + tonumber(ts.tv_nsec) / 1e6
end

-- 不用 os.execute("sleep 0.1")：每次都 fork 一个进程，几十次就把等待时间拉长
local function nsleep(ms)
	local ts = ffi.new("struct w_timespec", 0, ms * 1000000)
	ffi.C.nanosleep(ts, nil)
end

local T0 = now_ms()

-- 等 /json/list 里出现任意 page target。
-- 不要按 browser-home.html 认（第一版踩过）：用户开机后可能直接点进站点，
-- 那时 target 的 url 是 douyin.com 之类，按首页匹配会白等满 16s 然后放弃。
local target
for _ = 1, 160 do
	local ok, st, body = pcall(lib.http_get_json_list)
	-- st 是响应行里的字符串 "200"（cdplib 用 head:match 抓的），不是数字。
	-- 踩过：写成 st == 200 永远假 → 每一轮都当没找到，白等到 16s 超时，
	-- splash 只能靠兜底撤掉，用户看到的是「一直停在静态快照上」。
	if ok and tostring(st) == "200" and type(body) == "string" then
		local ws = body:match('"webSocketDebuggerUrl"%s*:%s*"(wss?://[^"]+)"')
		if ws then
			target = ws
			break
		end
	end
	nsleep(100)
end

if not target then
	log("TIMEOUT>16s 没有 browser-home target")
	touch(FLAG .. ".fail")
	return
end
log("target 出现 @%.0fms", now_ms() - T0)

local wsurl = target
if not wsurl then
	log("拿不到 webSocketDebuggerUrl")
	touch(FLAG .. ".fail")
	return
end

local path = wsurl:match("^wss?://[^/]+(/.*)$")
local ws, err = lib.ws_open(path)
if not ws then
	log("ws_open 失败: %s", tostring(err))
	touch(FLAG .. ".fail")
	return
end

local seq = 0
local function rpc(method, params, tries)
	seq = seq + 1
	local id = seq
	local msg = { '"id":' .. id, '"method":"' .. method .. '"' }
	if params then msg[#msg + 1] = '"params":' .. params end
	ws.send_frame("{" .. table.concat(msg, ",") .. "}")
	for _ = 1, (tries or 8) do
		local fr = ws.recv_frame()
		if not fr then return nil end
		if fr.op == 1 and fr.payload:find('"id":' .. id, 1, true) then
			return fr.payload
		end
	end
	return nil
end

rpc("Page.enable")

-- 等 DOM 就绪 + 真出一帧，然后交还给 browser-run.sh 撤 splash。
-- 判据用 requestAnimationFrame，不用 Page.captureScreenshot（第二次踩的坑）：
--   captureScreenshot 在 2560x1440 上要编码 PNG，实测等到「字节数 > 30KB」要多花
--   ~2s（DOM 就绪 1.7s → 截图 3.6s），而 rAF 在 5.15s（点击为原点）就已经 resolve，
--   说明合成器那时确实出帧了。用 rAF 撤 splash 比用截图早 ~1.9s。
local ok_dom, shot_ok, t_dom, t_shot
for i = 1, 200 do
	local r = rpc("Runtime.evaluate",
		'{"expression":"document.readyState+\'|\'+document.getElementsByTagName(\'*\').length",'
		.. '"returnByValue":true}')
	local state, cards
	if r then
		local v = r:match('"value"%s*:%s*"([^"]*)"')
		if v then state, cards = v:match("^([^|]*)|(%d+)$") end
	end
	-- 首页 7 张卡 + 外壳，元素数至少几十；外网站点只要求 DOM 完整且元素数 > 30
	if state == "complete" and tonumber(cards) and tonumber(cards) > 30 then
		if not t_dom then
			t_dom = now_ms() - T0
			log("DOM 就绪 元素=%s @%.0fms", cards, t_dom)
		end
		local r2 = rpc("Runtime.evaluate",
			'{"expression":"new Promise(r=>requestAnimationFrame(()=>r(1)))",'
			.. '"awaitPromise":true,"returnByValue":true}', 200)
		if r2 and r2:find('"result"', 1, true) and not r2:find('"error"', 1, true) then
			shot_ok = true
			t_shot = now_ms() - T0
			log("首帧已合成(rAF) @%.0fms", t_shot)
			break
		end
	end
	nsleep(100)
end

if shot_ok then
	touch(FLAG)
else
	log("没能逼出首帧（dom=%s shot=%s）", tostring(t_dom), tostring(shot_ok))
	touch(FLAG .. ".fail")
end
ws.close()

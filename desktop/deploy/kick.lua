#!/usr/bin/env luajit
-- kick.lua —— 撤掉 splash 之后，逼 chromium 提交一帧（否则屏上停在黑/旧 buffer）。
--
-- 为什么需要（2026-12-13 实测）：
--   chromium 被 splash 遮挡的那几秒里不提交帧（compositor 认为不可见）。splash 一撤，
--   cage 手里只剩 chromium 的最后一帧 —— 那是它被遮挡前的空/黑 buffer。实测撤图后
--   8s、11s 仍是纯黑，直到有外部动作（按键/改样式）打进来才出画面。
--
-- 修法：撤图后立刻在页面里把 <html> 背景在 #fbfaf7 / #fafaf6 之间切一次再复原。
--   chromium 因此产生整屏 damage，立刻合成并提交新帧。实测 1s 内从「纯黑」变成
--   「首页 + 焦点框」（md5 4731ffa5… → 41b6efca…）。
--   只做这一件事就够；同一次实验里 bringToFront / Emulation 改尺寸都不是必需的，
--   而 Emulation 那条在 kiosk 上有留下带标签栏残影的风险，所以这里不用。
--
-- 用法: luajit kick.lua [端口] [尝试次数]
local PORT = arg[1] or "9222"
local TRY = tonumber(arg[2]) or 2

arg = { [3] = PORT }
local lib = dofile(os.getenv("KICK_CDPLIB") or "/opt/desktop/deploy/cdplib.lua")

local function log(fmt, ...)
	local f = io.open("/tmp/kick.log", "a")
	if f then f:write(os.date("%H:%M:%S "), fmt:format(...), "\n") f:close() end
end

local t
for _ = 1, 40 do
	local ok, _st, body = pcall(lib.http_get_json_list)
	if ok then
		local list = lib.jdec(body) or {}
		for _, x in ipairs(list) do
			if x.type == "page" and x.webSocketDebuggerUrl then t = x break end
		end
	end
	if t then break end
	os.execute("sleep 0.25")
end
if not t then log("没找到 page target（端口 %s）", PORT) os.exit(0) end

local path = t.webSocketDebuggerUrl:match("^wss?://[^/]+(/.*)$")
local ws = lib.ws_open(path)
if not ws then log("ws 连不上") os.exit(0) end

local id = 0
local function rpc(method, params)
	id = id + 1
	ws.send_frame('{"id":' .. id .. ',"method":"' .. method .. '"'
		.. (params and ',"params":' .. params or '') .. '}')
	for _ = 1, 20 do
		local fr = ws.recv_frame()
		if not fr then return nil end
		if fr.op == 1 and fr.payload:find('"id":' .. id, 1, true) then return fr.payload end
	end
end

rpc("Runtime.enable")
local EXPR = "(function(){var h=document.documentElement;"
	.. "var cur=getComputedStyle(h).backgroundColor;"
	.. "h.style.background=(cur==='rgb(250, 250, 246)')?'#fbfaf7':'#fafaf6';"
	.. "void h.offsetHeight;return cur})()"

for i = 1, TRY do
	rpc("Runtime.evaluate", '{"returnByValue":true,"expression":"' .. EXPR .. '"}')
	log("kick #%d 已发（切换 html 背景，整屏 damage）", i)
	os.execute("sleep 0.2")
end
log("kick 完成")
os.exit(0)

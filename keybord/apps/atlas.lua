-- apps/atlas.lua — 小白云状态卡（/opt/atlas，SDl 直出）
--
-- 契约见 keybord/AGENTS 与 /root/AGENTS-newapp.md §1。
-- app 自己挂 /tmp/atlas-automation.sock（ping/list/state/click/key/call），
-- 所以这里只发 click：atlas.toggle（开关）/ atlas.refresh（刷新）/ atlas.quit。
--
-- order=23：高于 desktop(10)（桌面 socket 在 app 跑着时照样应答，不靠 order
-- 就会被它的 nav.* 吃掉按键），和 hello(22) 同档、低于 browser(25)/player(30)。
-- 长按不连发（toggle 是异步动作，连发会互相打架）。

local proc = require("proc")

local M = {
	name = "atlas",
	desc = "小白云状态卡（/tmp/atlas-automation.sock）",
	order = 23,
}

M.socket = os.getenv("ATLAS_SOCK") or "/tmp/atlas-automation.sock"

M.map = {
	OK = "toggle", ENTER = "toggle", SELECT = "toggle", SPACE = "toggle",
	["1"] = "refresh",
	BACK = "quit", ESC = "quit", EXIT = "quit", STOPCD = "quit",
	MENU = "quit", OPTION = "quit", ["C-3"] = "quit",
}

function M.repeatable() return false end

function M.detect(env)
	if not proc.cmdline("atlas.lua") then return false, "no atlas" end
	local master = proc.is_master("atlas.lua")

	if master == false then return false, "后台（不是 DRM master）" end
	local ok, r = env.sock.req(M.socket, '{"cmd":"ping"}', 300, true)

	if not ok or not r then return false, "no reply" end
	return true, "atlas up"
end

local function click(env, id)
	local body = ('{"cmd":"click","id":"%s"}'):format(id)
	local ok, r, err = env.sock.req(M.socket, body, 1500, true)

	if not ok or not r then return false, tostring(err or "no reply") end
	if r:find('"ok":%s*false') then return false, r end
	return true, id
end

function M.run(action, key, env)
	if action == "quit" then return click(env, "atlas.quit") end
	if action == "refresh" then return click(env, "atlas.refresh") end
	if action == "toggle" then return click(env, "atlas.toggle") end
	return false, "未知动作 " .. tostring(action)
end

function M.state(env)
	local ok, r = env.sock.req(M.socket, '{"cmd":"state"}', 600, true)

	if not ok or not r then return nil end
	return { raw = r }
end

return M

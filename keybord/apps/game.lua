-- apps/game.lua — 小游戏直出（/opt/game/game.lua，socket /tmp/game-automation.sock）
--
-- 与 apps/hello.lua 同构，差别只在键位语义：方向键要真的送到游戏里，
-- 所以 LEFT/RIGHT 直接发 key，不再一律当「重画」。
--
-- order=23：高于 desktop(10)（桌面 socket 在 game 跑着时照样应答，不吃按键），
-- 低于 browser(25)/player(30)。和 hello(22) 同级区间，两者不会同时在屏上。

local proc = require("proc")

local M = {
	name = "game",
	desc = "小游戏直出（/tmp/game-automation.sock）",
	order = 23,
}

M.socket = os.getenv("GAME_SOCK") or "/tmp/game-automation.sock"

M.map = {
	-- OK/ENTER/1：开始、暂停、继续、重来（由 app 内部状态机决定）
	["1"] = "ok", ENTER = "ok", KPENTER = "ok", OK = "ok", SELECT = "ok", SPACE = "ok",
	LEFT = "left", RIGHT = "right",
	-- 返回：先回标题，标题上再按才退出（退出后桌面 Restart=always 自己回来）
	BACK = "quit", ESC = "quit", EXIT = "quit", STOPCD = "quit",
	MENU = "quit", OPTION = "quit",
}

function M.repeatable() return false end

-- 前台判定：进程在 + 真的是 DRM master。debugfs 读不到时 is_master 返回 nil，
-- 此时只要 socket 活着就算前台（详见 proc.lua 头注释）。
function M.detect(env)
	if not proc.cmdline("game.lua") then return false, "no game" end
	local master = proc.is_master("game.lua")

	if master == false then return false, "后台（不是 DRM master）" end
	local ok, r = env.sock.req(M.socket, '{"cmd":"ping"}', 300, true)

	if not ok or not r then return false, "no reply" end
	return true, "game up"
end

local function send(env, body, tag)
	local ok, r, err = env.sock.req(M.socket, body, 1200, true)

	if not ok or not r then return false, tostring(err or "no reply") end
	if r:find('"ok":%s*false') then return false, r end
	return true, tag
end

function M.run(action, key, env)
	if action == "quit" then return send(env, '{"cmd":"click","id":"game.quit"}', "quit") end
	if action == "left" then return send(env, '{"cmd":"key","name":"LEFT"}', "left") end
	if action == "right" then return send(env, '{"cmd":"key","name":"RIGHT"}', "right") end
	return send(env, '{"cmd":"click","id":"game.start"}', "ok")
end

function M.state(env)
	local ok, r = env.sock.req(M.socket, '{"cmd":"state"}', 600, true)

	if not ok or not r then return nil end
	return { raw = r }
end

return M

-- apps/tetris.lua — 俄罗斯方块直出（/opt/tetris/tetris.lua，socket /tmp/tetris-automation.sock）
--
-- 与 apps/game.lua 同构，差别只在键位：方块要 ↑ 转、↓ 软降、X 反转，
-- 方向键必须真的送进游戏（不是"重画一屏"）。
--
-- order=23：高于 desktop(10)（桌面 socket 在游戏跑着时照样应答，不吃按键），
-- 低于 browser(25)/player(30)。和 hello(22)/game(23) 同级区间，不会同时在屏上。

local proc = require("proc")

local M = {
	name = "tetris",
	desc = "俄罗斯方块直出（/tmp/tetris-automation.sock）",
	order = 23,
}

-- 按键走 keybd 同进程直调（见 keybd.lua:run_action 的 app.inproc）：
-- 连发时按 fork 走会撞超时丢键，游戏必须零丢键。
M.inproc = true

M.socket = os.getenv("TETRIS_SOCK") or "/tmp/tetris-automation.sock"

-- 语义动作名，和 tetris.lua:input(action) 一一对应；键码只在这一份里出现
M.map = {
	LEFT = "left", RIGHT = "right", UP = "up", DOWN = "down",
	-- OK 直落 / 开局 / 暂停恢复（由 app 内部状态机决定）
	OK = "ok", ENTER = "ok", KPENTER = "ok", SPACE = "ok", SELECT = "ok",
	-- X 反转；遥控器"1"暂停
	X = "x", ["1"] = "1",
	-- 返回 = 退出（退出后桌面 Restart=always 自己回来）
	BACK = "quit", ESC = "quit", EXIT = "quit", STOPCD = "quit",
	MENU = "1", OPTION = "quit",
}

-- 按住连发：左/右/软降必须能一直走（遥控器按住方向键 = evdev val=2 重复）。
-- 旋转/直落/暂停/退出不能连发——一次按键只该发生一次。
local REPEAT = { left = true, right = true, down = true }

function M.repeatable(action) return REPEAT[action] == true end

function M.detect(env)
	if not proc.cmdline("tetris.lua") then return false, "no tetris" end
	local master = proc.is_master("tetris.lua")

	if master == false then return false, "后台（不是 DRM master）" end
	local ok, r = env.sock.req(M.socket, '{"cmd":"ping"}', 300, true)

	if not ok or not r then return false, "no reply" end
	return true, "tetris up"
end

local function send(env, body, tag)
	local ok, r, err = env.sock.req(M.socket, body, 1200, true)

	if not ok or not r then return false, tostring(err or "no reply") end
	if r:find('"ok":%s*false') then return false, r end
	return true, tag
end

local KEY = { left = "LEFT", right = "RIGHT", up = "UP", down = "DOWN", x = "X", ["1"] = "MENU" }

function M.run(action, key, env)
	if action == "quit" then return send(env, '{"cmd":"click","id":"tetris.quit"}', "quit") end
	local k = KEY[action]

	if k then return send(env, ('{"cmd":"key","name":"%s"}'):format(k), action) end
	return send(env, '{"cmd":"click","id":"tetris.start"}', "ok")
end

function M.state(env)
	local ok, r = env.sock.req(M.socket, '{"cmd":"state"}', 600, true)

	if not ok or not r then return nil end
	return { raw = r }
end

return M

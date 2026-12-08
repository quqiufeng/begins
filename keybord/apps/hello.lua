-- apps/hello.lua — 最小直出 app（/opt/hello，一行 hello）
--
-- 契约见 keybord/AGENTS 与 /root/AGENTS-newapp.md §1：
--   map 键名 → 动作；detect() 判活+判前台；run() 真发请求。
-- 我们的 app 自己挂 /tmp/hello-automation.sock（一行 JSON 进、一行 JSON 出），
-- 命令集 ping/list/state/click/key/call，所以这里只发 click。
--
-- order=22：高于 desktop(10)（桌面的 socket 在 hello 跑着时照样应答，不靠 order
-- 就会被它的 nav.* 吃掉按键），低于 browser(25)/player(30)。
--
-- KEY_1：遥控器上那个键实测报 KEY_1 + Ctrl（= C-1，见 keys/reader.lua）。
-- keybd 的 home_global 会把 C-1 直接交给桌面（回书架首页），所以这里
-- 两个名字都登记，真机上能到 hello 的是「1」这条；C-1 走全局主页语义。

local proc = require("proc")

local M = {
	name = "hello",
	desc = "hello 直出（/tmp/hello-automation.sock）",
	order = 22,
}

M.socket = os.getenv("HELLO_SOCK") or "/tmp/hello-automation.sock"

M.map = {
	-- KEY_1（evdev 码 2）进入/重画；C-1 是同一个物理键带 Ctrl，留给全局主页
	["1"] = "enter", ENTER = "enter", KPENTER = "enter", OK = "enter",
	SELECT = "enter", SPACE = "enter",
	-- 返回：退出 hello，桌面 Restart=always 自己回来
	BACK = "quit", ESC = "quit", EXIT = "quit", STOPCD = "quit",
	MENU = "quit", OPTION = "quit", ["C-3"] = "quit",
}

function M.repeatable() return false end

-- 前台判定：进程在 + 真的是 DRM master（socket 通 ≠ 在屏上，见 proc.lua 头注释）。
-- debugfs 读不到时 is_master 返回 nil（判不了），此时只要 socket 活着就算前台。
function M.detect(env)
	if not proc.cmdline("hello.lua") then return false, "no hello" end
	local master = proc.is_master("hello.lua")

	if master == false then return false, "后台（不是 DRM master）" end
	local ok, r = env.sock.req(M.socket, '{"cmd":"ping"}', 300, true)

	if not ok or not r then return false, "no reply" end
	return true, "hello up"
end

local function click(env, id)
	local body = ('{"cmd":"click","id":"%s"}'):format(id)
	local ok, r, err = env.sock.req(M.socket, body, 1200, true)

	if not ok or not r then return false, tostring(err or "no reply") end
	if r:find('"ok":%s*false') then return false, r end
	return true, id
end

function M.run(action, key, env)
	if action == "quit" then return click(env, "hello.quit") end
	if action == "enter" then return click(env, "hello.redraw") end
	return false, "未知动作 " .. tostring(action)
end

function M.state(env)
	local ok, r = env.sock.req(M.socket, '{"cmd":"state"}', 600, true)

	if not ok or not r then return nil end
	return { raw = r }
end

return M

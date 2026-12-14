-- apps/player.lua — 播放器（/opt/player/play.sh + 内置 pctl）自动化模块
--
-- 播放器进程自带控制口 /tmp/play.sock：一行文本命令，一行 JSON 应答。
--   status | pos | pause | resume | toggle | mute | vol <±N> | seek <秒> | quit
-- 它自己也抓 evdev 遥控（pctl.c 的 rc_thread）；keybd 抓走设备后它抓不到，
-- 会往 /tmp/play-rc.log 记一条 grab 失败继续跑，不冲突。
--
-- 摇控器上 fwd/back/fwdmore/backmore/menu 这些语义在 play.sh 里（play.sh key <动作>），
-- 这里给映射表，逐键直接走 pctl，只有 menu 才 fork 一次 play.sh。

local proc = require("proc")

local M = {
	name = "player",
	desc = "v4l2hevc 播放器（/tmp/play.sock）",
	order = 30,     -- 比 reader 高：播放器全屏独占，跑着就是它
}

M.socket = os.getenv("PLAY_SOCK") or "/tmp/play.sock"
M.play_sh = os.getenv("PLAY_SH") or "/opt/player/play.sh"

-- 键 → 动作名（和 play.sh keys 的动作名一致，方便对照文档）
M.map = {
	ENTER = "toggle", KPENTER = "toggle", OK = "toggle", SELECT = "toggle",
	SPACE = "toggle", PLAYPAUSE = "toggle", PLAY = "toggle", PAUSE = "toggle",
	RIGHT = "fwd", FASTFORWARD = "fwd", NEXTSONG = "fwd",
	LEFT = "back", REWIND = "back", PREVIOUSSONG = "back",
	UP = "fwdmore", PAGEUP = "fwdmore",
	DOWN = "backmore", PAGEDOWN = "backmore",
	VOLUMEUP = "volup", VOLUMEDOWN = "voldn", MUTE = "mute",
	MENU = "menu", OPTION = "menu", C = "menu",
	STOP = "quit", STOPCD = "quit", BACK = "quit", ESC = "quit", EXIT = "quit",
	-- ⌂ 主页：播放中按主页 = 退出播放 **并**回桌面首页（不是只退出、停在片单）。
	-- 遥控器实测报 KEY_1+Ctrl（C-1），键盘/别家遥控是 HOME/HOMEPAGE。
	-- keybd 的 home_global 只在桌面**真可达**时才把 HOME 截给桌面；播放期
	-- play.sh 用 systemctl stop desktop 停了桌面（DRM master 让给播放器），
	-- 桌面不在 → HOME 落到这里（以前落到 shell → 反而去起阅读器）。
	HOME = "home", HOMEPAGE = "home", ["C-1"] = "home",
	INFO = "status", BLUE = "status",
	["C-2"] = "mute", ["C-3"] = "menu", ["C-4"] = "volup", ["C-5"] = "voldn",
}

-- pctl 命令（不走 play.sh，零 fork，长按连发才跟得上）
-- 注意 quit 故意不在这里：pctl quit 只停播放器自己的渲染线程，play.sh 的
-- do_stop（杀进程组、放回 fbcon、清 state）不会跑——按下"返回"看着像退出，
-- 实际 ffmpeg 还在放、桌面也回不来。所以 quit 走 play.sh key quit。
local PCTL = {
	toggle = "toggle",
	mute = "mute",
	volup = "vol +10",
	voldn = "vol -10",
	-- 发语义动作而不是 seek 秒数：档位菜单在 pctl.c 里（menu_key），
	-- 它靠 fwd/back/fwdmore/backmore 这几个名字分辨「开菜单」和「选档」。
	-- 这里若还发 "seek 30"，菜单永远弹不出来。
	fwd = "fwd",
	back = "back",
	fwdmore = "fwdmore",
	backmore = "backmore",
	-- menu 也走 pctl：菜单开着时它用来取消，关着时什么都没发生。
	-- 以前 fork play.sh，那边是「没有 UI，忽略」——等于白按。
	menu = "menu",
}

function M.repeatable(action)  -- home 不连发：一次按到底就够了
	return action ~= "toggle" and action ~= "mute" and action ~= "quit"
		and action ~= "menu" and action ~= "status" and action ~= "home"
end

-- 优先走 libpctl.so（FFI 直连，零 fork）；没编进/没装上再退回 sock.lua
local P
pcall(function()
	P = require("pctl")
	if not P.ffi then P = nil end
end)

local function pctl(env, cmd)
	if P and P.socket() ~= M.socket then
		-- 播放器和 keybd 用同一个口（PLAY_SOCK/PCTL_SOCK），不一致时对齐
		P.bind(M.socket)
	end
	if P then
		local r, err = P.cmd(cmd)

		if not r then return false, err end
		if r:find('"error"') or r:find('"ok":0') or r:find('"ok": *false') then
			return false, r
		end
		return true, r:gsub("%s+$", "")
	end

	local ok, r, err = env.sock.req(M.socket, cmd, 1200)

	if not ok then return false, err end
	if not r or r == "" then return false, "empty reply" end
	if r:find('"ok":0') or r:find('"ok": *false') then return false, r end
	return true, r:gsub("%s+$", "")
end

-- 前台判定：socket 在、status 有回应，**且真的是屏幕上那个**（DRM master）。
-- 播放器退出后 play.sh 有时还没收干净，socket 仍应答；只按 socket 判前台会让
-- 遥控继续派给已不在屏上的播放器，桌面按键全失效。debugfs 读不到才退回老逻辑。
function M.detect(env)
	local ok, r = pctl(env, "status")

	if not ok or r == nil then return false, "no reply" end

	local master = proc.is_master("v4l2hevc")

	if master == false then return false, "后台（不是 DRM master）" end
	return true, "status ok"
end

-- ⌂ 主页：退出播放 + 请桌面回首页。
-- play.sh 的 do_stop 会把桌面拉起来（drm_restore），但桌面从起播时那个目录
-- （DESKTOP_START_DIR）开跑，只 quit 的话停在片单里，还得再按一次主页。
-- 所以 quit 之后等桌面自动化口就绪，补一发 nav.home。
local HOME_WAIT = 12   -- 12 × 0.2s = 2.4s：实测桌面 ~1.8s 上屏

function M.go_home(env)
	local rc = os.execute(("%s key quit >/dev/null 2>&1"):format(M.play_sh))
	local quit_ok = (rc == 0 or rc == true)
	local sock = env and env.sock
	local dsock = os.getenv("DESKTOP_AUTOMATION_SOCK") or "/tmp/desktop-automation.sock"

	if not sock or not sock.json_req then return quit_ok, "quit（没有 sock 模块，桌面自己起来后请手按主页）" end
	local err

	for _ = 1, HOME_WAIT do
		local r, e = sock.json_req(dsock, '{"cmd":"click","id":"nav.home"}', 800)

		if r then
			if r.ok == false then return quit_ok, "桌面回了 error: " .. tostring(r.error) end
			return true, "退出播放 + nav.home"
		end
		err = e
		os.execute("sleep 0.2")
	end
	return quit_ok, "退出播放 OK，桌面口没等到: " .. tostring(err)
end

function M.run(action, key, env)
	if action == "status" then
		local ok, r = pctl(env, "status")

		return ok, r
	end

	if action == "home" then return M.go_home(env) end

	if PCTL[action] then return pctl(env, PCTL[action]) end

	-- 其余交给 play.sh（menu/seek 绝对值之类，一次 fork 可接受）
	local cmd = ("%s key %s >/dev/null 2>&1"):format(M.play_sh, action)
	local rc = os.execute(cmd)

	return rc == 0 or rc == true, action
end

function M.state(env)
	local ok, r = pctl(env, "status")

	if not ok or not r then return nil end
	local dec = env.sock.decode
	return (pcall(dec, r)) and dec(r) or nil
end

return M

-- apps/desktop.lua — 桌面文件浏览器（KMSDRM UI，socket 自动化）
--
-- 桌面自己也被 SDL 抓过键，但 keybd 默认 GRAB=1 独占遥控，所以遥控必须
-- 从 keybd 派发进来：键名 → nav.* 动作 → /tmp/desktop-automation.sock。
--
-- 优先级最低（order=10）：阅读器(20)/播放器(30)在跑时它们自动胜出。
-- 桌面在外部 app 运行期间仍然活着、socket 也还在，所以 detect 只靠 ping
-- 还不够——用 order 让它永远排在 reader/player 之后。

local M = {
	name = "desktop",
	desc = "桌面文件浏览器（/opt/desktop，KMSDRM）",
	order = 10,
}

M.socket = os.getenv("DESKTOP_AUTOMATION_SOCK") or "/tmp/desktop-automation.sock"

M.map = {
	LEFT = "nav.left", RIGHT = "nav.right", UP = "nav.up", DOWN = "nav.down",
	PAGEUP = "nav.pageup", PAGEDOWN = "nav.pagedown",
	HOME = "nav.home", END = "nav.end", HOMEPAGE = "nav.home",
	-- 遥控器「⌂ 主页」键实测报 KEY_1+Ctrl（C-1），以前桌面这张表里没有它 →
	-- 按下去只记一条「该 app 无此键」，看着像主页键坏了
	["C-1"] = "nav.home",
	ENTER = "nav.ok", KPENTER = "nav.ok", OK = "nav.ok", SELECT = "nav.ok",
	SPACE = "nav.ok",
	BACK = "nav.back", ESC = "nav.back",
	REFRESH = "nav.refresh", F5 = "nav.refresh",
	EXIT = "view.quit", QUIT = "view.quit", STOPCD = "view.quit",
	-- 遥控器上的 ☰ 键实测报 KEY_3 带 Ctrl 修饰（C-3）；键盘上也认 MENU/CONTEXT_MENU
	["C-3"] = "nav.menu", MENU = "nav.menu",
	OPTION = "nav.menu", CONTEXT_MENU = "nav.menu",
	-- 上排 🔊＋/🔇 键（KEY_4/KEY_5 + Ctrl，实测键位，阅读器里也是字号±）
	["C-4"] = "nav.fontup", ["C-5"] = "nav.fontdown",
	-- 键盘 F6：字号回自动档
	F6 = "nav.fontreset",
}

-- 长按表：按住不放走这里，短按仍按 M.map 派发。
-- ☰（遥控器实测报 KEY_3+Ctrl = C-3）短按只是刷新列表，长按 0.7s 才换主题 ——
-- 换色是有副作用、会落盘的操作，不该和"刷新"共用一次点按。
M.hold = {
	["C-3"] = "nav.theme", MENU = "nav.theme", CONTEXT_MENU = "nav.theme",
}

-- 长按连发：只放行方向键（翻列表）
function M.repeatable(action)
	return action == "nav.up" or action == "nav.down"
		or action == "nav.left" or action == "nav.right"
end

-- 桌面自动化口每回一条要 ~400ms（它自己按帧 poll，QHD 下帧慢），
-- ping+brief 两个来回就是 ~800ms。keybd 是单线程：这 800ms 卡在主循环里，
-- 期间进来的按键只能排队 → 遥控器"没反应"/慢。detect 只是选焦点，
-- 1s 的陈旧度无所谓，这里做模块级缓存（0 次 socket 请求 = 0 次代价）。
local CACHE_MS = 2000
local cache = { t = -1e9, ok = false, det = "" }

function M.detect(env)
	local now

	if env.now_ms then now = env.now_ms()
	else
		local f = io.open("/proc/uptime")

		now = f and tonumber(f:read("*a"):match("([%d%.]+)")) * 1000 or 0
		if f then f:close() end
	end
	if not (env and env.force) and now - cache.t < CACHE_MS then return cache.ok, cache.det end

	-- 只发 brief：它就是"人在不在 + 当前在哪"的完整答案，成功即 up。
	-- 以前先 ping 再 brief，两次往返白等一次（state 冷启动那 150ms 就出在这）。
	-- brief 是扁平应答：盒子上没装 cjson，sock.lua 的极简解码解不出嵌套 state。
	local b, err = env.sock.json_req(M.socket, '{"cmd":"brief"}', 800)

	if not b then
		cache.t, cache.ok, cache.det = now, false, "no reply: " .. tostring(err)
		return false, cache.det
	end
	local det = "up (brief 无解析)"

	if b.preview then
		det = ("preview %s"):format(tostring(b.sel))
	else
		det = ("dir %s %s(%s/%s)"):format(tostring(b.dir),
			tostring(b.sel), tostring(b.selected), tostring(b.count))
	end
	cache.t, cache.ok, cache.det = now, true, det
	return true, det
end

local function call(env, id, ms)
	-- wx.hide/wx.show 在 sway 客户端那条路上要 swaymsg（runuser 起 pam 会话）
	-- + SDL_VideoInit("wayland") + 建窗首帧，实测 12–16s。原来一律 3000ms →
	-- 桌面正在正常干活也被判失败，keybd 退到 wx-back.sh 里 chvt，
	-- 结果是「桌面已经在 desk workspace 上屏、屏却是一片白」（VT 被切走）。
	-- 所以这两个动作单独给长超时，别的动作仍然 3s（桌面的导航应答 ~400ms）。
	local body = ('{"cmd":"click","id":"%s"}'):format(id)
	local r, err = env.sock.json_req(M.socket, body, ms or 3000)

	-- 桌面重绘/开目录时可能接了连接晚回包；连不上才算真失败（会重试一次）。
	if not r then
		if tostring(err):find("connect failed", 1, true) then
			r, err = env.sock.json_req(M.socket, body, ms or 3000)
		end
		if not r then return false, "sent (no reply: " .. tostring(err) .. ")" end
	end
	if r.ok == false then return false, tostring(r.error or "failed") end
	return true, r.result ~= nil and tostring(r.result) or "ok"
end

function M.run(action, key, env)
	-- wx.hide：微信会话里按「返回」不直通 sway（那会把微信退掉），改成让桌面
	-- 把屏幕要回来（切 VT，sway/微信原地保留，见 desktop/main.lua 的 wx_hide）。
	if action == "wx.hide" or action == "wx.show" then return call(env, action, 20000) end
	if action:find("^nav%.") or action:find("^view%.") then
		return call(env, action)
	end
	return false, "未知动作 " .. tostring(action)
end

return M

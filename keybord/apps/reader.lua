-- apps/reader.lua — native-reader 自动化模块
--
-- 和 /opt/reader/automation/reader.lua 同一套接口，只是给 keybd 用：
-- 「这个 app 在不在前台」+「键名 → 动作」+「动作怎么执行」。
--
-- 阅读器的自动化口是「一行 JSON 请求 + 半关写端 + 回一行 JSON」，
-- 所以每个动作一次连接，不要试图长连（服务端读到 EOF 才回）。
--
-- 动作名：socket 的 fn id（reader.next / app.toc / …），另有本地捷径：
--   font+ / font- / font0   改字号（读 state.font_size 再 settings.set）
--   page3 / chapter2        直接跳页 / 跳章

local proc = require("proc")

local M = {
	name = "reader",
	desc = "native-reader 阅读器（socket 自动化）",
	order = 20,
}

M.socket = os.getenv("READER_AUTOMATION_SOCK") or "/tmp/native-reader-automation.sock"

-- 阅读器自己也被 SDL 抓键；keybd 默认独占遥控（GRAB=1），所以方向键/pdf 键
-- 也要在这里映射，否则 reader 收不到（两处都映射就会翻两页，只留这一处）。
M.map = {
	-- 翻页
	RIGHT = "next", DOWN = "next", PAGEDOWN = "next", NEXTSONG = "next",
	NEXT = "next", FASTFORWARD = "next", SCROLLDOWN = "next", CHANNELDOWN = "next",
	SPACE = "next",
	LEFT = "prev", UP = "prev", PAGEUP = "prev", PREVIOUS = "prev",
	PREVIOUSSONG = "prev", REWIND = "prev", SCROLLUP = "prev", CHANNELUP = "prev",
	-- 面板
	-- OK/ENTER 是「确认」，MENU/EPG 之类是「开目录」：分开映射，否则目录
	-- 打开后按 OK 走 app.toc 会被当成「再按一次目录键」直接关掉。
	ENTER = "app.ok", KPENTER = "app.ok", OK = "app.ok", SELECT = "app.ok",
	MENU = "app.menu", EPG = "app.menu", TEXT = "app.menu", SUBTITLE = "app.menu",
	HELP = "app.menu",
	-- BACK/ESC 走「后退」：关面板 → 退全屏 → 回书库 → 退出程序。
	-- 阅读器没有别的退出键，映射成 app.toc 会让用户永远退不出来。
	BACK = "app.back", ESC = "app.back",
	HOME = "app.library", HOMEPAGE = "app.library", HOMEPAGE2 = "app.library",
	MEDIA = "app.library", ALL_APPS = "app.library",
	INFO = "app.bookmarks", BLUE = "app.bookmarks", GREEN = "bookmark.add",
	SETUP = "app.settings", OPTION = "app.settings", AUDIO = "app.settings",
	PLAYPAUSE = "app.eye", PAUSE = "app.eye", RED = "app.eye", M = "app.eye",
	C = "app.dual", YELLOW = "app.dual",
	ZOOMIN = "font+", ZOOMOUT = "font-", ZOOMRESET = "font0",
	VOLUMEUP = "font+", VOLUMEDOWN = "font-",   -- 阅读器没音频，音量键借来调字号
	TAB = "app.maximize", F11 = "app.fullscreen",
	EXIT = "app.quit", STOPCD = "app.quit",
	["1"] = "page1", ["2"] = "chapter2", ["3"] = "chapter3", ["4"] = "chapter4",
	["5"] = "chapter5", ["6"] = "chapter6", ["7"] = "chapter7", ["8"] = "chapter8",
	["9"] = "chapter9",
	-- 遥控器上排 Ctrl+数字（盒子实测）
	-- C-1（⌂ 主页）被 keybd 的 CFG.home_keys 全局截走 → 回桌面；这行只是
	-- HOME_GLOBAL=0 时的回退语义（回书架）。书架用 ESC/返回 也能到。
	["C-1"] = "app.library", ["C-2"] = "app.dual", ["C-3"] = "app.toc",
	["C-4"] = "font+", ["C-5"] = "font-",
}

-- 长按连发：只放行这些（翻页/字号）
function M.repeatable(action)
	return action == "next" or action == "prev" or action == "font+"
		or action == "font-"
end

local function call(env, fn, args)
	local body = ('{"cmd":"call","fn":"%s","args":%s}'):format(fn, args or "{}")
	local r, err = env.sock.json_req(M.socket, body, 4000)

	-- 阅读器单线程，重绘/开书时接了连接但迟迟不回包。只有"连不上"才重试
	-- （那是真没送到）；连上了却没回包 = 已收到、正在做，重试会翻两次，
	-- 报失败还会让 keybd fallback 再派发一次。所以没回包就认定成功。
	if not r then
		if tostring(err):find("connect failed", 1, true) then
			r, err = env.sock.json_req(M.socket, body, 4000)
		end
		if not r then return true, "sent (no reply: " .. tostring(err) .. ")" end
	end
	if r.ok == false then return false, tostring(r.error or "failed") end
	return true, r
end

local function state(env)
	local r = env.sock.json_req(M.socket, '{"cmd":"state"}', 4000)

	if not r then return nil end
	-- sock.json_req 会把回包里的 state 平铺到顶层（font_size / page / book …），
	-- 所以两种形状都要认，否则 font_size 恒 nil → 字号永远只写默认 24±2。
	if r.state then return r end
	return { ok = r.ok, state = r }
end

-- 前台判定：ping 通则在前台；再问一次 state 看在哪一层，
-- 让日志 / ctl state 能区分「书架」和「看书 p68/534」而不是笼统的 reader。
-- state 走同一个单线程服务、可能慢，所以超时（1.2s）就退回 ping-only，
-- 只影响打印的层级，不影响派发（层级语义仍由 app.* 自己判面板）。
function M.detect(env)
	local r = env.sock.json_req(M.socket, '{"cmd":"ping"}', 400)

	if not r or r.ok ~= true then return false, "no reply" end

	-- socket 通 ≠ 在屏幕上：被让位（drm_yield）或忘了收的阅读器照样 ping 得通，
	-- 一旦判它在前台，遥控就全派进去，屏幕上那个 app 毫无反应。
	-- 只认正在当 DRM master 的那个；debugfs 读不到才退回 ping-only。
	local master = proc.is_master("native-reader")

	if master == false then return false, "后台（不是 DRM master）" end

	local s = env.sock.json_req(M.socket, '{"cmd":"state"}', 1200)
	local st = s and (s.state or s)   -- json_req 已平铺，s.state 不一定存在

	if not st then return true, "up (state timeout)" end
	if st.library then return true, ("shelf(%s)"):format(tostring(st.count or "?")) end
	if st.chapter then
		return true, ("book c%s/p%s of %s"):format(tostring(st.chapter),
			tostring(st.page), tostring(st.pages))
	end
	return true, ("book p%s/%s"):format(tostring(st.page), tostring(st.pages))
end

function M.run(action, key, env)
	if action == "font+" or action == "font-" or action == "font0" then
		local s = state(env)
		local cur = s and s.state and tonumber(s.state.font_size) or 24
		local fs = cur

		if action == "font+" then fs = cur + 2
		elseif action == "font-" then fs = cur - 2
		else fs = 24 end
		fs = math.max(10, math.min(72, fs))
		local ok, err = call(env, "settings.set", ('{"font_size":%d}'):format(fs))

		return ok, ok and ("font_size=" .. fs) or err
	end

	if action == "bookmark.add" then
		local s = state(env)
		local page = s and s.state and s.state.page or 0
		local note = ("遥控器书签 p%s"):format(tostring(page))

		return call(env, "reader.bookmark.add", ('{"note":"%s"}'):format(note))
	end

	local page = action:match("^page(%d+)$")
	if page then return call(env, "reader.goto", ('{"page":%d}'):format(tonumber(page))) end

	local ch = action:match("^chapter(%d+)$")
	if ch then return call(env, "reader.goto", ('{"chapter":%d,"page":1}'):format(tonumber(ch))) end

	-- 没点的补前缀：next → reader.next
	if not action:find("%.") then action = "reader." .. action end
	return call(env, action, "{}")
end

function M.state(env)
	local s = state(env)

	if not s or not s.state then return nil end
	return {
		book = s.state.book,
		page = s.state.page,
		pages = s.state.pages,
		font_size = s.state.font_size,
	}
end

return M

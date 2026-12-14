-- keybd.lua — 盒子常驻遥控/键盘守护（LuaJIT，无外部依赖）
--
-- 干三件事：
--   1. 独占读 /dev/input/event*（2.4G 遥控 + 红外 + 键盘，EV_KEY）
--   2. 判断「现在前台是哪个 app」——调用 apps/<name>.lua 的 detect()
--   3. 按该 app 的 map 把键翻成动作，交给它的 run() 执行（内部调用；
--      DISPATCH=exec 时改成 fork `luajit act.lua <app> <action>`，等价 luajit -e）
--
-- 每个 app 一份自动化 lua，接口和 reader 的一致：
--   name / desc / order / map / detect(env) / run(action,key,env) / repeatable(action)
--
-- 用法：
--   luajit keybd.lua                    # 常驻
--   LEARN=1 luajit keybd.lua            # 只记按键（学码）
--   luajit keybd.lua --key OK           # 手动注入一个键（不用遥控器也能测）
--   luajit keybd.lua --apps             # 看设备/前台判定
--   GRAB=0 luajit keybd.lua             # 不独占（和 SDL app 各自的键位共存）
--
-- 控制口 /tmp/keybd.sock（一行 JSON 请求，一行 JSON 应答）：
--   {"cmd":"state"}  {"cmd":"apps"}  {"cmd":"key","name":"RIGHT"}
--   {"cmd":"focus","app":"reader"}   {"cmd":"learn","on":true}
--   {"cmd":"reload"} {"cmd":"rescan"} {"cmd":"quit"}
--   {"cmd":"pad","on":false}   # 手柄让给 SDL 游戏 / on:true 收回
--
-- 环境变量：DEVICES=名字子串(逗号分隔) EXCLUDE=Mouse,Touch GRAB=0
--           DEDUP_MS=40 REPEAT_MS=220 FOCUS_TTL=800 DISPATCH=inproc|exec
--           KEYBD_SOCK=/tmp/keybd.sock LOG=/tmp/keybd.log KEYBD_ROOT=/opt/keybord

local ROOT = os.getenv("KEYBD_ROOT") or "/opt/keybord"
package.path = ROOT .. "/?.lua;" .. package.path

local ffi = require("ffi")
local evdev = require("evdev")
local sock = require("sock")
local keynames = require("keynames")
local proc = require("proc")
local pad = require("pad")

local function num(v, d)
	local n = tonumber(v)
	return n or d
end

local CFG = {
	devices = nil,
	exclude = "Mouse,Touch,Video,HDMI",
	grab = true,
	dedup_ms = 40,
	repeat_ms = 220,
	focus_ttl = 800,
	sock = "/tmp/keybd.sock",
	log = "/tmp/keybd.log",
	appdir = ROOT .. "/apps",
	mapdir = ROOT .. "/maps",
	keydir = ROOT .. "/keys",
	dispatch = "inproc",
	learn = false,
	scan_ms = 2000,
	vkbd_hold_ms = 1500,
	-- 「主页」键全局语义：不管前台是谁，一律归桌面（回初始首页，见 press）。
	-- HOME_GLOBAL=0 关掉（排错时想按键落回各 app 自己的映射）。
	home_global = true,
	home_app = "desktop",
	-- C-1 = 遥控器上那个「⌂ 主页」键（实测报 KEY_1 + Ctrl，见 keys/reader.lua）
	home_keys = { HOME = true, HOMEPAGE = true, ["C-1"] = true },
	-- 手柄：把 EV_ABS/EV_KEY(jstk) 翻成动作名（见 pad.lua）。PAD=0 全系统不吃手柄。
	-- 游戏自己要用 SDL 读手柄时，往控制口发 {"cmd":"pad","on":false} 把设备让出去，
	-- 退出再 on。默认 true：不接游戏时手柄照样能操作桌面/阅读器/播放器。
	pad = true,
	pad_pass_ms = 80,     -- 手柄方向重放给外部合成器的最小间隔（摇杆会抖）
	hold_ms = 700,        -- app.hold 里声明的键：按住超过这个毫秒数算长按
	-- 主循环 select 的超时：长按判定只能在这一轮 select 返回后才做，
	-- 所以超时必须远小于 hold_ms，否则按 0.9s 也要等满 1.0s 才触发、
	-- 手一快抬起就被结算成短按（实测 500ms 时 0.9s 长按会漏判）。
	poll_ms = 100,
}

-- /opt/keybord/config.lua 先铺底，环境变量最后覆盖（这样 service 里 Environment= 说了算）
pcall(function()
	local c = dofile(ROOT .. "/config.lua")

	if type(c) == "table" then
		for k, v in pairs(c) do CFG[k] = v end
	end
end)

local function env_num(k, key)
	local v = os.getenv(k)

	if v and v ~= "" then CFG[key] = tonumber(v) or CFG[key] end
end

if os.getenv("DEVICES") and os.getenv("DEVICES") ~= "" then CFG.devices = os.getenv("DEVICES") end
if os.getenv("EXCLUDE") then CFG.exclude = os.getenv("EXCLUDE") end
if os.getenv("LOG") then CFG.log = os.getenv("LOG") end
if os.getenv("KEYBD_SOCK") then CFG.sock = os.getenv("KEYBD_SOCK") end
if os.getenv("DISPATCH") then CFG.dispatch = os.getenv("DISPATCH") end
if os.getenv("GRAB") then CFG.grab = os.getenv("GRAB") ~= "0" end
if os.getenv("LEARN") then CFG.learn = os.getenv("LEARN") == "1" end
if os.getenv("PAD") then CFG.pad = os.getenv("PAD") ~= "0" end
if os.getenv("HOME_GLOBAL") then CFG.home_global = os.getenv("HOME_GLOBAL") ~= "0" end
env_num("DEDUP_MS", "dedup_ms")
env_num("REPEAT_MS", "repeat_ms")
env_num("FOCUS_TTL", "focus_ttl")
CFG.appdir = ROOT .. "/apps"
CFG.mapdir = ROOT .. "/maps"
CFG.keydir = ROOT .. "/keys"

-- —— 日志 ——
local logf
local function log(fmt, ...)
	local line = ("[%s] " .. fmt .. "\n"):format(os.date("%Y-%m-%d %H:%M:%S"), ...)

	if not logf then logf = io.open(CFG.log, "a") end
	if logf then
		logf:write(line)
		logf:flush()
	else
		io.stderr:write(line)   -- 日志都开不了就退到 stderr（systemd 也是 append 同一个文件）
	end
end

local ENV = { sock = sock, log = log, cfg = CFG, root = ROOT, now_ms = evdev.now_ms }

-- —— 加载 app 模块 ——
local apps, app_by_name = {}, {}

local function merge_map(dst, src)
	if type(src) == "table" then
		for k, v in pairs(src) do dst[k] = v end
	end
end

local function ls(dir)
	local out = {}
	local p = io.popen("ls -1 " .. dir .. "/*.lua 2>/dev/null")

	if not p then return out end
	for l in p:lines() do out[#out + 1] = l end
	p:close()
	return out
end

local function load_apps()
	apps, app_by_name = {}, {}
	for _, f in ipairs(ls(CFG.appdir)) do
		local ok, m = pcall(dofile, f)

		if not ok then
			log("app load FAILED %s: %s", f, tostring(m))
		elseif type(m) == "table" and m.name then
			m.file = f
			-- /opt/keybord/maps/<app>.lua 覆盖默认键位（老 remote-map.lua 的用法）
			local mf = CFG.mapdir .. "/" .. m.name .. ".lua"
			local fh = io.open(mf)
			if fh then
				fh:close()
				local ok2, over = pcall(dofile, mf)
				if ok2 then merge_map(m.map, over); log("app %s: 覆盖键位 %s", m.name, mf) end
			end
			-- keys/<app>.lua：第二步落地的固定脚本，键码表就是唯一真源
			-- （只取数据不执行：置 _KEYBD_DATA_ONLY）
			local kf = CFG.keydir .. "/" .. m.name .. ".lua"
			local kfh = io.open(kf)
			if kfh then
				kfh:close()
				_KEYBD_DATA_ONLY = true
				local ok3, km = pcall(dofile, kf)
				_KEYBD_DATA_ONLY = nil
				if ok3 and type(km) == "table" and km.map then
					m.keysfile = kf
					merge_map(m.map, km.map())
					if km.repeatable then m.repeatable = km.repeatable end
					m.order = km.order or m.order
					log("app %s: 固定脚本 %s（%d 键）", m.name, kf, #(km.list or {}))
				else
					log("app %s: 固定脚本载入失败 %s: %s", m.name, kf, tostring(km))
				end
			end
			apps[#apps + 1] = m
			app_by_name[m.name] = m
		end
	end
	table.sort(apps, function(a, b)
		if (a.order or 0) == (b.order or 0) then return a.name < b.name end
		return (a.order or 0) > (b.order or 0)
	end)
	log("apps: %s", (function()
		local t = {}

		for _, a in ipairs(apps) do t[#t + 1] = ("%s(%d)"):format(a.name, a.order or 0) end
		return table.concat(t, " ")
	end)())
end

load_apps()

-- —— 前台判定（带缓存，避免每个键都 ping 两遍）——
local cache = { at = 0, app = nil, info = nil }
local forced = nil

local function app_of(name) return name and app_by_name[name] or nil end

local function resolve(force)
	local now = evdev.now_ms()

	if forced then
		local a = app_of(forced)

		if a then return a, "forced:" .. forced end
		log("forced app %s 不存在，忽略", forced)
		forced = nil
	end
	if not force and cache.app and now - cache.at < CFG.focus_ttl then
		return cache.app, cache.info
	end

	for _, a in ipairs(apps) do
		local ok, det, info = pcall(a.detect, ENV)

		if ok and det then
			cache.at, cache.app, cache.info = now, a, info or "up"
			return a, cache.info
		end
		if not ok then log("app %s detect 出错: %s", a.name, tostring(det)) end
	end
	cache.at, cache.app, cache.info = now, nil, "none"
	return nil, "none"
end

-- state 用这个：有旧结果就直接用，不为一条"现在前台是谁"的展示去探测。
-- H5/nginx 每秒轮询一次 state，缓存（focus_ttl=800ms）一过期就整表探测一遍
-- （desktop.detect 一次 30–100ms），单线程主循环被这几十毫秒拖住 → 按键排队。
-- 显示陈旧 1s 无所谓；按键路径仍然走 resolve()，焦点判错的风险不受影响。
local STATE_TTL = 3000   -- state 用的陈旧度上限（按键路径仍是 focus_ttl=800ms）
local function resolve_cached()
	local now = evdev.now_ms()

	if forced then return resolve(false) end
	if cache.at > 0 and now - cache.at < STATE_TTL then return cache.app, cache.info end
	return resolve(false)
end

-- —— 动作执行 ——
-- luajit 必须是绝对路径：systemd 的 PATH 不一定带 /usr/local/bin，裸 `luajit`
-- 会 sh: luajit: not found → rc=127 → 每个动作都 FAILED（表现为遥控器完全没反应）。
-- 正统位置只有 /usr/local/bin/luajit（盒上原生编），不列别的副本。
local LUAJIT = os.getenv("LUAJIT_EXE")
if not LUAJIT or LUAJIT == "" then
	for _, c in ipairs({ "/usr/local/bin/luajit", "/usr/bin/luajit" }) do
		local fh = io.open(c, "rb")
		if fh then fh:close(); LUAJIT = c; break end
	end
end
LUAJIT = LUAJIT or "luajit"

local function run_action(app, action, key)
	-- app.inproc=true：这个 app 的按键**不走 fork**，直接在 keybd 进程里调
	-- M.run。全局 DISPATCH=exec 是给播放器/阅读器那批固定脚本兜底的，但游戏
	-- 不行：连发 220ms 一次 fork，两条 fork 撞在一起时 act.lua 请求超时 →
	-- 实测按三下左只走两格（press LEFT~ ... FAILED exec act.lua）。
	-- 同进程调用顺手把 socket 的 1200ms 超时也用上，不再受 act.lua 的短超时。
	if CFG.dispatch == "exec" and not app.inproc then
		-- 真·外部进程：按键 → fork 一次 luajit -e 跑该 app 的固定脚本
		-- keys/<app>.lua 存在就把它当唯一入口（它自己查固定键码表再调 app 自动化），
		-- 没有才退回 act.lua <app> <action>（探索期的临时调法）。
		local cmd

		-- 一律套 timeout：动作进程自己卡住（对端 socket 满/没应答）时，
		-- os.execute 会把整个 keybd 主循环一起拖死——表现就是"所有按键都没反应"。
		if app.keysfile then
			-- 传「动作名」而不是键名：键→动作的映射只该有一份（apps/<app>.lua 的
			-- M.map）。以前传键名，keys/<app>.lua 表里漏一个键（比如 BACK=158）
			-- 就被当成未知动作悄悄空转，遥控器按了没反应。
			cmd = ("timeout 6 %s -e 'dofile(%q)' %q >/dev/null 2>&1")
				:format(LUAJIT, app.keysfile, action)
		else
			cmd = ("timeout 6 %s -e 'dofile(%q)' %s %q >/dev/null 2>&1")
				:format(LUAJIT, ROOT .. "/act.lua", app.name, action)
		end
		local rc = os.execute(cmd)

		return rc == 0 or rc == true, "exec " .. (app.keysfile and "keys/" .. app.name .. ".lua" or "act.lua")
	end

	local ok, res, detail = pcall(app.run, action, key, ENV)

	if not ok then return false, "lua error: " .. tostring(res) end
	return res and true or false, detail
end

local ring = {}     -- 最近按键（控制口 state 用）
local function ring_add(v)
	ring[#ring + 1] = v
	if #ring > 32 then table.remove(ring, 1) end
end

-- 一个键从"设备事件"到"app 动作"
-- 外部合成器（cage/chromium 之类自己吃 evdev 的 app）在前台时，
-- keybd 把独占设备的按键通过 uinput 虚拟键盘直通给它。
local VKBD
local EXT = { at = 0, up = false }

-- 虚拟键盘一辈子不销毁：cage 只在启动那一刻枚举一次输入设备，之后
-- 才出现的 uinput 设备有相当高的概率抓不到（实测同一盒子上时好时坏），
-- 抓不到就是"整场都没反应"——遥控按 OK 打不开网页就是这么来的。
-- 所以 keybd 起来就把设备建好，cage 每次启动都能在枚举时看见它。
local function vkbd_ensure()
	if VKBD then return VKBD end
	local fd, err = evdev.uinput_create("keybd-passthru")

	if fd then
		VKBD = fd
		log("uinput 虚拟键盘已建立（keybd 常驻，供外部合成器直通）")
	else
		log("WARN uinput 建不起来: %s", tostring(err))
	end
	return VKBD
end

-- 新合成器上来时把按键状态清零：合成器不在的那段时间里按下的键，key-up 发不出去，
-- 虚拟键盘上就变成"一直按着"，内核对它自动重复(val=2)，页面（按 e.repeat 过滤）
-- 于是把之后每一次按键都当重复丢掉——同样表现为"按 OK 没反应"。
local function vkbd_clear()
	if not VKBD then return end
	for c = 0, 255 do evdev.uinput_emit(VKBD, 1, c, 0) end
	log("uinput 虚拟键盘：按键状态已清零")
end

local function external_up()
	local now = evdev.now_ms()

	vkbd_ensure()
	if now - EXT.at < 1000 then return EXT.up end
	EXT.at = now
	-- 走 proc 扫 /proc（~5ms）：io.popen("pgrep -x cage") 一次 330–440ms，
	-- 每秒一次就把按键路径拖出 0.4s 的毛刺。
	local up = proc.comm_any({ "cage", "sway", "weston", "labwc", "kwin_wayland" })
	local was = EXT.up

	EXT.up = up
	if EXT.up and not was then vkbd_clear() end
	return EXT.up
end

-- 按键直通：外部合成器在跑时把事件重放进 uinput 虚拟键盘。
-- uinput 上没有"自动抬起"：谁发下去谁就必须发上来。控制口/脚本发键（act.lua、
-- apps/browser.lua、测试脚本）只发 val=1 是常态，漏掉抬起后内核认为该键一直按着，
-- 之后每一次按下都被当成重复(val=2)，页面里 e.repeat 一过滤就"按 OK 毫无反应"。
-- 所以这里记账 + 超时兜底（下面 vkbd_release_stale），让虚拟键盘不会卡键。
local HELD = {}
local DROP = { at = 0, n = 0 }
local function passthru(t, c, v)
	if t ~= 1 and t ~= 2 then return end
	if not VKBD or not EXT.up then
		-- 直通被丢掉时按键就"凭空消失"（遥控在浏览器里没反应）。
		-- 这是最难查的一类故障：以前完全静默，现在每 2s 汇总一条。
		DROP.n = DROP.n + 1
		local t0 = evdev.now_ms()

		if t0 - DROP.at > 2000 then
			DROP.at = t0
			log("WARN 直通丢弃 %d 个键事件（虚拟键盘=%s 合成器=%s）", DROP.n,
				VKBD and "有" or "无", EXT.up and "在跑" or "没跑")
			DROP.n = 0
		end
		return
	end
	evdev.uinput_emit(VKBD, t, c, v)
	-- 注意：这里不能写成 HELD[c] = (v == 0) and nil or now —— Lua 里
	-- `x and nil or y` 永远等于 y（nil 被 or 短路掉），抬起时反而把"按着的时间"
	-- 记成 now，于是每次松手都白记一笔，1.5s 后又补发一次幽灵抬起。
	if t == 1 then
		if v == 0 then HELD[c] = nil else HELD[c] = evdev.now_ms() end
	end
end

-- 手柄动作名 → 键盘 code（重放给外部合成器用）。BACK/MENU 不重放：
-- 一按手柄就把浏览器关掉不是用户想要的。
local PADKEY = { LEFT = 105, RIGHT = 106, UP = 103, DOWN = 108, OK = 28 }
local PADPASS = { at = 0 }

local function vkbd_release_stale()
	if not VKBD then return end
	local now = evdev.now_ms()
	for c, at in pairs(HELD) do
		if now - at > CFG.vkbd_hold_ms then
			evdev.uinput_emit(VKBD, 1, c, 0)
			HELD[c] = nil
			log("uinput 虚拟键盘：code=%d 超时补发抬起", c)
		end
	end
end

-- 长按（hold）：app.hold[name] 声明"这个键按住不放干什么"。
-- 按下先只记账、不派发；抬起（短按）派发 map 里那一层的普通动作，
-- 按住超过 CFG.hold_ms（长按）派发 hold 动作，之后抬起不再补发短按动作。
-- 只对真设备生效：控制口/命令行（act.lua、apps/*.lua、测试脚本）发键只有按下没有抬起，
-- 走这套逻辑会把动作永远挂住 —— ctl/cli 一律直接派发，行为与以前完全一致。
local HOLD = {}

local function hold_fire(h, code, what)
	local ok, detail = run_action(h.app, h.action, h.key)

	log("%s %s code=%s focus=%s -> %s %s", what, h.key, tostring(code),
		h.app.name, h.action, ok and "ok" or ("FAILED " .. tostring(detail)))
end

local function hold_tick()
	if next(HOLD) == nil then return end
	local now = evdev.now_ms()

	for code, h in pairs(HOLD) do
		if now - h.at >= CFG.hold_ms then
			HOLD[code] = nil
			hold_fire({ app = h.app, key = h.key, action = h.long }, code, "hold")
		end
	end
end

local function hold_release(code)
	local h = HOLD[code]

	if not h then return end
	HOLD[code] = nil
	if h.short then
		hold_fire({ app = h.app, key = h.key, action = h.short }, code, "short")
	else
		log("short %s code=%s focus=%s -> 无短按动作（只有长按）", h.key,
			tostring(code), h.app.name)
	end
end

-- 浏览器前台时返回键交给 app 自己处理（browser.lua 合成 158），这里绝不直通：
-- 直通的话页面会先自己退一步，browser.lua 随后读到的 url 已经是首页 → 误判"在首页"→
-- 一次 BACK 直接把 chromium 收掉（实测就是这么退进程的）。
local function back_by_app(name)
	if name ~= "BACK" and name ~= "BROWSER_BACK" and name ~= "ESC" then return false end
	local a = resolve()

	return (a and a.name == "browser") and true or false
end

-- 微信会话在跑时遥控器上的「返回」**不再直通** sway —— 而是交给桌面走
-- 「非桌面 app 返回 → 桌面接管显示器」（desktop/main.lua 的 wx_hide：先试切 VT,
-- 藏不住就结束会话让桌面拿屏）。判据是**会话进程在不在**，不是 /tmp/desktop-wx-vt：
-- 那个文件只有藏成功才写，冷启动第一次按返回会被误判成「没会话」而直通 ESC。
local WX_BACK = { BACK = true, ESC = true, BROWSER_BACK = true }
local WXCHK = { at = 0, live = false }
local function wx_session_live()
	local now = evdev.now_ms()

	if now - WXCHK.at < 1000 then return WXCHK.live end
	WXCHK.at = now
	-- [w] 防 pgrep 匹配到自己这行命令行
	local p = io.popen("pgrep -cf 'sway -c /opt/desktop/[w]echat.conf' 2>/dev/null")

	WXCHK.live = false
	if p then
		local s = p:read("*a") or ""

		p:close()
		WXCHK.live = (tonumber(s:match("%d+")) or 0) > 0
	end
	return WXCHK.live
end

-- —— 黑屏兜底：每次按键顺手查一遍"屏幕是不是没人管" ——
-- 判据两条同时成立才动手：
--   1) 前台解析落到兜底层 shell —— 说明桌面(10)/阅读器/播放器**一个都没认领**；
--   2) DRM 上没有任何 master —— 内核 debugfs clients 表里没人 master=y，
--      也就是屏幕是真黑，不是被播放器/音乐/sway 占着出图。
-- 那时把 desktop.service 拉起来。为什么需要它：desktop 自己 Restart=always，
-- 但 play.sh 起播第一步就 systemctl stop desktop（DRM master 让给播放器），
-- 退出时 do_stop → drm_restore 再 start 回来；中间任何一步炸掉（播放器被 KILL、
-- play.sh 没接住 pctl quit、ssh 断在 do_stop 里）屏幕就一直黑着，遥控器按什么
-- 都没人接 —— 用户看到的就是"盒子死了"，实际只差一次 start。
-- 反过来的地方：播放器/音乐**故意**占屏时桌面是被让出去的，抢回来会把播放抢崩，
-- 所以有 /tmp/play.desktop.stopped 或 play.sh/music.sh 在跑就一律不救。
local DESKGUARD = { at = -1e9 }
local DESK_THROTTLE_MS = 8000

-- true=没人出图（黑屏） / false=有人在当 master / nil=debugfs 判不了
local function screen_dark()
	local set = proc.drm_masters()

	if set == nil then return nil end
	for _ in pairs(set) do return false end
	return true
end

local function desk_unit_state()
	local p = io.popen("systemctl is-active desktop 2>/dev/null")

	if not p then return "" end
	local s = (p:read("*a") or ""):gsub("%s+$", "")

	p:close()
	return s
end

local function desk_yielded()
	local f = io.open("/tmp/play.desktop.stopped")

	if f then f:close() return "播放器让出中" end
	f = io.open("/tmp/play.state")
	if f then
		local s = f:read("*a") or ""

		f:close()
		if s:find("%S") then return "播放中" end
	end
	if proc.cmdline("play.sh") then return "play.sh 在跑" end
	if proc.cmdline("music.sh") then return "music.sh 在跑" end
	-- 上面四条都可能同时落空：play.sh 用 -d 起完整链后就退出（daemonize），
	-- /tmp/play.state 与新戳由新链在重开瞬间重写，seek 连按时老链还会先删戳。
	-- 那一刻唯一还在场、并且真握着 DRM 的是播放器进程本身。漏了它，keybd 在
	-- seek 重开的空窗里会判成"黑屏没人管"，把桌面拉回来抢 master ——
	-- 新链播放器拿不到 master，帧全 EACCES，起来就死（连按第 3 次必现）。
	if proc.cmdline("v4l2hevc") then return "播放器在跑" end
	if proc.cmdline("hevcplay") then return "hevcplay 在跑" end
	if proc.cmdline("ffmpeg-hw/ffmpeg") then return "播放链 ffmpeg 在跑" end
	return nil
end

local function rescue_desktop(app, key)
	if app and app.name ~= "shell" then return end
	local now = evdev.now_ms()

	if now - DESKGUARD.at < DESK_THROTTLE_MS then return end
	local busy = desk_yielded()

	if busy then return end
	local dark = screen_dark()

	if dark == false then return end          -- 有人在出图（桌面自己/播放器/sway）
	DESKGUARD.at = now
	local st = desk_unit_state()

	-- 不起 unit 只管启：Restart=always 已经在兜，这里只在"没有进程"时补一刀。
	-- --no-block 必须有：keybd 是单线程，key 处理路径上不能等 systemd 起桌面。
	if st == "active" or st == "activating" or st == "reloading" then
		if dark == nil then return end        -- 判不了黑不黑，别乱重启一个活桌面
		log("黑屏：desktop 单元=%s 但没人当 DRM master → restart（按 %s 触发）",
			st, tostring(key))
		os.execute("systemctl --no-block restart desktop >/dev/null 2>&1")
		return true
	end
	log("黑屏：desktop 单元=%s 且没人出图 → start（按 %s 触发）", st, tostring(key))
	os.execute("systemctl --no-block start desktop >/dev/null 2>&1")
	return true
end

local function press(name, code, val, devname, t)
	-- 微信会话跑着 + 遥控器「返回」：显示器交回桌面，一个事件都不往 sway 直通。
	-- 桌面活着（有窗口）时走它的 wx.hide；桌面没窗口（sway 持 card0 时它根本
	-- 起不来，连 socket 都没有）就走 wx-back.sh 自己结账 —— 不能只靠桌面，
	-- 否则按完返回什么都没发生。
	if val == 1 and WX_BACK[name] and external_up() and wx_session_live() then
		local d = app_of(CFG.home_app or "desktop")
		local ok, det = false, "no desktop app"

		if d then ok, det = run_action(d, "wx.hide", name) end
		if not ok then
			det = det or ""
			local p = io.popen("/opt/desktop/bin/wx-back.sh 2>&1")
			local out = p and (p:read("*a") or "")

			if p then p:close() end
			ok, det = true, "wx-back.sh: " .. (out:gsub("%s+$", ""))
		end
		log("press %s code=%s -> 交回显示器 %s %s", name, tostring(code),
			ok and "ok" or "FAILED", tostring(det))
		ring_add(name)
		return
	end
	if (devname == "ctl" or devname == "cli") and external_up() and not back_by_app(name) then
		passthru(1, code, val)
	end

	-- key-up 不派发动作：控制口/命令行发 value=0 只是抬起 uinput 的键。
	-- 早先这里不判 val，一次按键的动作跑两遍（BACK 退两格、OK 开两次）。
	if val == 0 then return end

	ring_add(("%s%s"):format(name, val == 2 and "~" or ""))
	if CFG.learn then
		log("LEARN %s code=%s val=%s dev=%s", name, tostring(code), tostring(val), tostring(devname))
		return
	end

	local app, why = resolve()
	-- 主页键：前台是播放器/阅读器/浏览器/music/lite 也交给桌面 ——
	-- 桌面在外部 app 运行期间只放行 busy 口子的几条命令，nav.home 就在里面：
	-- 它收掉 app 再回到 cfg.home_dir（desktop/main.lua busy()）。
	-- 但桌面必须**真的可达**才截走：播放期间 play.sh 用 systemctl stop desktop
	-- 把桌面停了（DRM master 让给播放器），socket 也没了 → nav.home 连不上，
	-- 日志里就是 "nav.home FAILED exec act.lua"，再 fallback 到 shell 去起
	-- 阅读器（2026-12-13 09:47:55）。这时 HOME 应留给前台 app：播放器的
	-- HOME = "home"（退出播放 + 回首页）。detect 走 force 绕过 2s 缓存。
	if CFG.home_global and CFG.home_keys[name] then
		local d = app_of(CFG.home_app)
		local alive = d ~= nil

		if d and d.detect then
			ENV.force = true
			local ok, det = pcall(d.detect, ENV)

			ENV.force = nil
			alive = (ok and det) and true or false
			if not alive then
				log("主页：%s 不可达（%s）→ 交给前台 %s", tostring(d.name),
					tostring(det), tostring(app and app.name or "无"))
			end
		end
		if alive then app, why = d, "global:home" end
	end
	if not app then
		log("press %s code=%s: 没有前台 app（%s）", name, tostring(code), tostring(why))
		if val == 1 then rescue_desktop(nil, name) end
		return
	end
	-- 落到兜底层 = 没人认领；顺手看看屏是不是黑的（黑就拉起桌面）。
	-- 放在派发之前：这一步只是判定 + start，真正的动作照旧交给 app。
	if val == 1 then rescue_desktop(app, name) end

	local layer = tostring(why or "up")

	local action = app.map and app.map[name]
	local hold_act = app.hold and app.hold[name]

	if hold_act and devname ~= "ctl" and devname ~= "cli" then
		if val == 1 then
			-- at 取事件时间戳：主循环被上一个动作用掉几百毫秒时，
			-- 读到事件的时刻比真正按下晚，拿它算长按会把 0.9s 算成 0.6s。
			HOLD[code] = { at = (t and evdev.ev_ms(t)) or evdev.now_ms(),
				app = app, key = name, short = action, long = hold_act }
			return
		end
		if val == 2 then return end   -- 按住不放：连发不参与，等 hold_tick 派发长按
	end
	if not action then
		log("press %s code=%s focus=%s[%s]: 该 app 无此键", name, tostring(code), app.name, layer)
		return
	end
	if val == 2 and not (app.repeatable and app.repeatable(action)) then return end

	local ok, detail = run_action(app, action, name)
	log("press %s%s code=%s focus=%s[%s] -> %s %s", name, val == 2 and "~" or "",
		tostring(code), app.name, layer, action, ok and "ok" or ("FAILED " .. tostring(detail)))

	if not ok then
		cache.at = 0
		-- 前台判定错了（比如 app 刚退出）：顺手把下一层试一次
		local nxt
		for i, a in ipairs(apps) do
			if a.name == app.name then nxt = apps[i + 1]; break end
		end
		if nxt and nxt.map and nxt.map[name] then
			local ok2, d2 = run_action(nxt, nxt.map[name], name)
			log("  fallback %s -> %s %s", nxt.name, nxt.map[name], ok2 and "ok" or tostring(d2))
		end
	end
end

-- —— 输入设备 ——
local devs, open_by_path = {}, {}
-- 手柄是否允许 keybd 抓：false = 让给外部 app（SDL 游戏用），见 ctl 的 cmd=pad
local PAD_ON = true
local MODS = { [29] = "C-", [97] = "C-", [42] = "S-", [54] = "S-",
	[56] = "A-", [100] = "A-", [125] = "M-", [126] = "M-" }
local mods = {}
local last, last_rep = {}, {}

local function scan_devices()
	local all = evdev.scan()
	-- 自己造的 uinput 虚拟键盘必须排除，否则 grab 到自己转发的事件 → 自激环路
	local real = {}

	for _, e in ipairs(all) do
		if not e.name:find("keybd-", 1, true) then real[#real + 1] = e end
	end
	local chosen = evdev.pick(real, CFG.devices, CFG.exclude)
	local seen = {}

	for _, e in ipairs(chosen) do
		-- 手柄被让出去时（游戏要 SDL 独占）连打开都不打开：keybd 一 grab，
		-- SDL 照样能枚举到设备但一个事件都收不到，静默失效最难查。
		if CFG.pad and pad.is_pad(e) and not PAD_ON then
			if open_by_path[e.dev] then
				evdev.close(open_by_path[e.dev].fd)
				open_by_path[e.dev] = nil
				for i = #devs, 1, -1 do
					if devs[i].path == e.dev then table.remove(devs, i) end
				end
				log("让出手柄 %s (%s)", e.dev, e.name)
			end
		else
			seen[e.dev] = true
			if not open_by_path[e.dev] then
			local fd, err = evdev.open(e.dev, { grab = CFG.grab })

			if fd then
				local d = { fd = fd, name = e.name, path = e.dev }

				if CFG.pad and pad.is_pad(e) then
					d.pad = pad.new(fd)
					log("open %s (%s) 手柄 grab=%s", e.dev, e.name, tostring(CFG.grab))
				else
					log("open %s (%s) grab=%s", e.dev, e.name, tostring(CFG.grab))
				end
				devs[#devs + 1] = d
				open_by_path[e.dev] = d
			else
				log("open %s 失败: %s", e.dev, tostring(err))
			end
		end
		end
	end
	-- 拔掉的设备：read 会 -1，这里顺手清理
	for i = #devs, 1, -1 do
		local d = devs[i]

		if not seen[d.path] then
			log("close %s (%s) 设备消失", d.path, d.name)
			evdev.close(d.fd)
			open_by_path[d.path] = nil
			table.remove(devs, i)
		end
	end
end

local function handle_ev(d, type, code, val, t)
	-- 真设备（不是控制口/命令行）才需要直通到 uinput 虚拟键盘。
	-- 直通必须和下面的去重共用同一次判定：早先直通是在 drain 回调里无条件做的，
	-- 一次物理按键被两个接口各报一遍时（键盘 + Consumer Control）就直通两遍，
	-- 浏览器/阅读器里表现为"按一下跳两格"，而 desktop 那一份被去重挡掉了。
	local direct = (d.name ~= "ctl" and d.name ~= "cli")

	-- 手柄：EV_ABS 是绝对状态（十字键 -1/0/1、摇杆 -32768..32767），
	-- 直接派发会连发一串动作，所以先过 pad.lua 翻成按下/抬起边沿再走 press。
	if d.pad then
		local evs = pad.translate(d.pad, type, code, val)
		local now2 = evdev.now_ms()

		for _, e in ipairs(evs) do
			local name, v = e[1], e[2]
			local kc = PADKEY[name]

			-- 外部合成器（浏览器/cage）自己吃 evdev，手柄被 keybd 抓着，
			-- 不翻成方向键重放它就当没接手柄（页面里连滚动都不行）
			if kc and direct and external_up() and now2 - PADPASS.at > CFG.pad_pass_ms then
				PADPASS.at = now2
				passthru(1, kc, v)
			end
			press(name, code, v, d.name, t)
		end
		return
	end

	if type ~= evdev.EV_KEY then
		if direct then passthru(type, code, val) end
		return
	end
	local raw = keynames[code] or ("KEY_" .. code)
	local now = evdev.now_ms()

	if MODS[code] then
		mods[code] = (val ~= 0) and true or nil
		if val == 1 then ring_add(raw) end
		if direct then passthru(type, code, val) end
		return
	end
	if val ~= 0 and val ~= 1 and val ~= 2 then return end   -- 有的遥控报天外飞仙值
	-- 只认按下(1)/连发(2)：抬起(0) 绝不能派发动作，否则一次按键翻两次页
	if val == 0 then
		if direct then passthru(type, code, 0) end
		hold_release(code)   -- 抬起：有挂着的长按键就在这里结算成短按
		return
	end

	local prefix = ""
	for _, c in ipairs({ 29, 97, 42, 54, 56, 100, 125, 126 }) do
		if mods[c] then
			local p = MODS[c]
			if not prefix:find(p, 1, true) then prefix = prefix .. p end
		end
	end
	local name = prefix .. raw

	-- 两个设备可能报同一个键（键盘接口 + Consumer Control）
	if val == 1 then
		if last[code] and now - last[code] < CFG.dedup_ms then
			log("dup 挡掉 %s code=%s +%dms dev=%s", name, tostring(code),
				now - last[code], tostring(d.name))
			return
		end
		last[code], last_rep[code] = now, nil
	elseif val == 2 then
		-- 长按连发：设备自己的重复率可能是 33ms，这里按 REPEAT_MS 压一遍。
		-- **头一个连发也要等满 REPEAT_MS**：便宜的 2.4G 遥控一按就紧跟一个
		-- repeating 帧（几毫秒后到），先前只压「连发→连发」的间隔、没压
		-- 「按下→头一个连发」，于是同一按派发两次动作 —— 桌面上就是
		-- 「按一下走两格」（2026-12-12 实测，走两格只发生在真遥控上，
		-- 控制口 ctl 一次只走一格，因为 ctl 走 press() 不经过这里）。
		if last[code] and now - last[code] < CFG.repeat_ms then return end
		if last_rep[code] and now - last_rep[code] < CFG.repeat_ms then return end
		last_rep[code] = now
	end
	if direct and back_by_app(name) then
		direct = false
		log("back 交给 app，不直通 %s", name)
	end
	if direct then passthru(type, code, val) end
	press(name, code, val, d.name, t)
end

-- —— 控制口 ——
local running = true

-- light=true 时不逐个探测 app 列表：desktop 的 detect 一次要 ~800ms
-- （桌面自动化口每请求 ~400ms 才回，ping+brief 两个来回），而 H5/nginx
-- 每秒都在问 state，这 800ms 全卡在单线程主循环里，按键就被推到 1–3s。
-- app 列表只是诊断信息，只有 cmd=apps 才值得付这笔钱。
local function ctl_state(light)
	local app, why = resolve_cached()
	local list

	if not light then
		list = {}
		for _, a in ipairs(apps) do
			local ok, det = pcall(a.detect, ENV)

			list[#list + 1] = { name = a.name, order = a.order or 0, up = ok and det and true or false }
		end
	end
	return {
		ok = true,
		focus = app and app.name or nil,
		focus_why = why,
		forced = forced or "",
		learn = CFG.learn,
		dispatch = CFG.dispatch,
		pid = tonumber((io.open("/proc/self/stat"):read("*a"):match("^(%d+)")) or 0),
		keys = table.concat(ring, ","),
		pad = CFG.pad,
		padgrab = CFG.pad and PAD_ON or false,
		pads = (function()
			local n = 0

			for _, d in ipairs(devs) do
				if d.pad then n = n + 1 end
			end
			return n
		end)(),
		apps = list,
	}
end

local function ctl_handle(cfd)
	-- 客户端写完不 half-close，sock.read 会一直等到 400ms 超时；
	-- 请求本来就以换行结尾，收到换行立刻返回（0.4s 基线就是这么来的）
	local req = sock.readline(cfd, 400)

	if not req or req == "" then sock.close(cfd); return end
	req = req:gsub("^%s+", ""):gsub("%s+$", "")

	local msg = { cmd = req }
	if req:sub(1, 1) == "{" then
		local ok, v = pcall(sock.decode, req)

		if ok and type(v) == "table" then msg = v end
	end

	local cmd = tostring(msg.cmd or "state")
	local resp

	if cmd == "state" then
		resp = ctl_state(true)
	elseif cmd == "apps" then
		resp = ctl_state()
	elseif cmd == "key" then
		-- name 必须 tostring：{"name":1} 会被 JSON 解成 number，下面 name:match
		-- 直接 attempt to index a number → 整个 keybd 主循环退出（socket 还在
		-- 但没人 accept，遥控全灭）。数字键名的 app 都靠这一行活着。
		local name = tostring(msg.name or msg.code or "")
		local val = tonumber(msg.value) or 1
		local code = tonumber(msg.code)

		if not code then
			for c, n in pairs(keynames) do
				if n == name then code = c; break end
			end
		end
		if not code then
			-- 组合键（C-1 / S-RIGHT …）：去掉修饰前缀查本键 code，
			-- 名字原样传给 press()，所以 map 里写的 C-1 能直接命中
			local base = name:match("^[CSAM]+%-(.+)$")
			if base then
				for c, n in pairs(keynames) do
					if n == base then code = c; break end
				end
			end
		end
		if not code then
			resp = { ok = false, error = "unknown key: " .. name }
		else
			press(name, code, val, "ctl")
			resp = { ok = true, key = name, code = code, value = val }
		end
	elseif cmd == "focus" then
		local a = msg.app or ""
		if a == "" or a == "auto" then
			forced = nil
			resp = { ok = true, focus = "auto" }
		else
			forced = a
			cache.at = 0
			resp = { ok = true, focus = a }
		end
	elseif cmd == "learn" then
		local on = msg.on

		if on == nil then on = true end
		CFG.learn = on and true or false
		resp = { ok = true, learn = CFG.learn }
	elseif cmd == "pad" then
		-- {"cmd":"pad","on":false} —— 游戏（SDL）要自己读手柄，把设备让出去；
		-- 退出时 on:true 收回来。on 省略 = 只查询。
		if msg.on ~= nil then
			PAD_ON = msg.on and true or false
			cache.at = 0
			vkbd_clear()
			scan_devices()
			log("手柄设备 %s", PAD_ON and "收回（keybd 翻动作）" or "让出（外部 app 自己读）")
		end
		local n = 0

		for _, d in ipairs(devs) do
			if d.pad then n = n + 1 end
		end
		resp = { ok = true, pad = CFG.pad, on = PAD_ON, pads = n }
	elseif cmd == "reload" then
		load_apps()
		cache.at = 0
		resp = { ok = true, apps = #apps }
	elseif cmd == "rescan" then
		scan_devices()
		resp = { ok = true, devices = #devs }
	elseif cmd == "quit" then
		running = false
		resp = { ok = true, bye = true }
	else
		resp = { ok = false, error = "unknown cmd: " .. cmd, cmds = "state|apps|key|focus|learn|reload|rescan|quit" }
	end

	sock.write(cfd, (sock.encode(resp) or '{"ok":false}') .. "\n")
	sock.close(cfd)
end

-- —— 一次性命令（--key / --apps），方便不用遥控器测试 ——
local function shortcuts(argv)
	local i = 1

	while argv[i] do
		local a = argv[i]

		if a == "--key" or a == "-k" then
			local name = argv[i + 1]

			if not name then print("用法: --key <键名，如 OK/RIGHT/C-1>"); os.exit(2) end
			local code
			for c, n in pairs(keynames) do
				if n == (name:gsub("^[CSA]%-", "")) then code = c; break end
			end
			if not code then print("未知键: " .. name); os.exit(2) end
			CFG.learn = false
			press(name, code, 1, "cli")
			return true
		elseif a == "--apps" or a == "--list" then
			local list = evdev.scan()

			print(("设备：%d 个，匹配 %d 个 (grab=%s)"):format(#list,
				#evdev.pick(list, CFG.devices, CFG.exclude), tostring(CFG.grab)))
			for _, e in ipairs(evdev.pick(list, CFG.devices, CFG.exclude)) do
				print(("  %-18s %s"):format(e.dev, e.name))
			end
			print("app（order 大者优先）：")
			for _, ap in ipairs(apps) do
				local ok, det, info = pcall(ap.detect, ENV)

				print(("  %-8s order=%-3d %s %-18s %s"):format(ap.name, ap.order or 0,
					(ok and det) and "UP  " or "down",
					ap.keysfile and ("keys/" .. ap.name .. ".lua") or "-",
					info and tostring(info) or ""))
			end
			return true
		elseif a == "--learn" then
			CFG.learn = true
		elseif a == "--no-grab" then
			CFG.grab = false
		elseif a == "--socket" then
			CFG.sock = argv[i + 1]
			i = i + 1
		end
		i = i + 1
	end
	return false
end

if shortcuts(arg) then os.exit(0) end

-- —— 主循环 ——
local ctl_fd, err = sock.listen(CFG.sock)

if not ctl_fd then
	log("控制口 %s 建不起来: %s", CFG.sock, tostring(err))
	os.exit(1)
end

scan_devices()
vkbd_ensure()   -- 先把虚拟键盘建好，cage 启动枚举时它就已经在设备表里
if #devs == 0 then
	log("ERROR: 没有可用输入设备（DEVICES=%s EXCLUDE=%s）", tostring(CFG.devices), CFG.exclude)
else
	log("ready learn=%s grab=%s dispatch=%s ttl=%dms", tostring(CFG.learn), tostring(CFG.grab),
		CFG.dispatch, CFG.focus_ttl)
end

local last_scan = evdev.now_ms()

while running do
	local fds = { ctl_fd }
	for _, d in ipairs(devs) do fds[#fds + 1] = d.fd end

	evdev.poll(fds, CFG.poll_ms)

	if sock.wait(ctl_fd, 0) then
		local c = sock.accept(ctl_fd)

		if c then ctl_handle(c) end
	end
	for i = #devs, 1, -1 do
		local d = devs[i]

		-- 设备消失（拔掉/虚拟键盘退出）时 read 报 ENODEV：立刻摘掉并马上重扫，
		-- 否则要等 scan_ms 才发现，期间新节点上的按键会丢。
		local _, gone = evdev.drain(d.fd, function(t, c, v, et)
			external_up()
			handle_ev(d, t, c, v, et)
		end)

		if gone then
			log("close %s (%s) 设备消失", d.path, d.name)
			evdev.close(d.fd)
			open_by_path[d.path] = nil
			table.remove(devs, i)
			last_scan = 0
		end
	end
	local now = evdev.now_ms()
	vkbd_release_stale()
	hold_tick()
	if now - last_scan >= CFG.scan_ms then
		last_scan = now
		scan_devices()
	end
end

log("exit")
for _, d in ipairs(devs) do evdev.close(d.fd) end
sock.close(ctl_fd)
os.remove(CFG.sock)

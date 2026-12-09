-- atlas.lua — 小白云（digilink / mihomo）状态卡 + 开关（直出全屏）
--
-- 五层接入（照 /root/AGENTS-newapp.md）：
--   keybd   /opt/keybord/apps/atlas.lua（OK 开关 / 1 刷新 / BACK 退出）
--   桌面    config.lua 一格（exists 门槛判 /opt/atlas/atlas.sh）
--   IPC     /tmp/atlas-automation.sock（ping/list/state/click/call）
--   HTTP    bridge.lua 的 def("atlas")（可选，没登记也能用遥控+桌面）
--   部署    tools/deploy-opt.sh 的 MANIFEST
--
-- 只读状态、只调 systemctl，不碰 mihomo 自身、不动路由/桌面。
-- 状态真源：/root/.atlas-cli/atlas-state（atlas 包装脚本写：NODE/PORT/TUN/MODE/STATE）
-- 活体判据：mihomo 进程在不在（state 文件可能过期，进程才是硬证据）。
--
-- 用法：
--   luajit /opt/atlas/atlas.lua                                        # 真机全屏
--   ATLAS_ONCE=/tmp/a.png SDL_VIDEODRIVER=dummy luajit atlas.lua        # 离屏自检
package.path = "/opt/desktop/?.lua;" .. package.path

local ffi = require("ffi")

pcall(ffi.cdef, [[
typedef struct { uint32_t format; int w; int h; int refresh_rate; void *driverdata; } SDL_DisplayMode;
int SDL_GetCurrentDisplayMode(int idx, SDL_DisplayMode *mode);
typedef struct { const char *name; uint32_t flags; uint32_t num_texture_formats;
                 uint32_t texture_formats[16]; int max_texture_width; int max_texture_height; } SDL_RendererInfo;
int SDL_GetRendererInfo(void *r, SDL_RendererInfo *info);
void SDL_PumpEvents(void);
int SDL_RenderReadPixels(void *renderer, const void *rect, unsigned int format, void *pixels, int pitch);
]])
local sdl = require("ffi.sdl2")
local ttf = require("ffi.sdl2_ttf")
local png = require("util.png")
local automation = require("core.automation")

local SOCK = os.getenv("ATLAS_SOCK") or "/tmp/atlas-automation.sock"
local STATE_FILE = os.getenv("ATLAS_STATE") or "/root/.atlas-cli/atlas-state"
local ONCE = os.getenv("ATLAS_ONCE")
local WINDOWED = os.getenv("ATLAS_WINDOWED") == "1"

local FONTS = {
	"/root/.local/share/fonts/TsangerJinKai/TsangerJinKai02-W04.ttf",
	"/root/.local/share/fonts/kami/TsangerJinKai02-W04.ttf",
	"/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
	"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
}

local function first_font()
	for _, p in ipairs(FONTS) do
		local f = io.open(p, "rb")

		if f then f:close(); return p end
	end
end

local FONT = first_font()
local C = {
	bg = 0x0E1014, panel = 0x171A21, line = 0x262B35,
	text = 0xE8E4DC, dim = 0x8A8378,
	on = 0x7BC96F, off = 0xE06C75, wait = 0xE5C07B, accent = 0x61AFEF,
}

local M = { quitting = false, w = 0, h = 0, frames = 0, redraws = 0 }
local win, ren

-- ── 外部世界 ────────────────────────────────────────────────────────────
local function read_file(p)
	local f = io.open(p, "rb")

	if not f then return nil end
	local s = f:read("*a")

	f:close()
	return s
end

local function kv(path)
	local out = {}

	for line in (read_file(path) or ""):gmatch("[^\n]+") do
		local k, v = line:match("^([%w_]+)=(.*)$")

		if k then out[k] = v end
	end
	return out
end

local function alive(pat)
	-- pgrep -x 按进程名精确匹配：mihomo / atlas-cli
	local p = io.popen("pgrep -x " .. pat .. " >/dev/null 2>&1 && echo 1 || echo 0")

	if not p then return false end
	local s = p:read("*l") or ""

	p:close()
	return s == "1"
end

-- 出口 IP：curl 要 1~10 秒，绝不能挡主循环。派子进程写文件，主循环只读结果。
local IP_RAW, IP_OUT = "/tmp/atlas-ip.json.raw", "/tmp/atlas-ip.json"
local ip_at, ip_pending = nil, false

local function ip_fetch()
	ip_pending = true
	ip_at = os.time()
	os.remove(IP_OUT)
	os.execute(("setsid sh -c 'timeout 12 curl -s --max-time 10 https://ipinfo.io/json"
		.. " > %s 2>/dev/null; mv %s %s' >/dev/null 2>&1 &"):format(IP_RAW, IP_RAW, IP_OUT))
end

local function ip_read()
	local s = read_file(IP_OUT)

	if not s then return nil end
	local ip = s:match('"ip"%s*:%s*"([^"]*)"')
	local city = s:match('"city"%s*:%s*"([^"]*)"')
	local country = s:match('"country"%s*:%s*"([^"]*)"')

	if not ip then return nil end
	if city and country then return ("%s (%s %s)"):format(ip, country, city) end
	return ip
end

-- 当前视图（每帧重算代价很小：读一个 5 行文件 + 一次 pgrep）
local S = { on = false, node = "—", port = "—", mode = "—", tun = "—", ip = nil, busy = nil, busy_at = nil }

local function refresh()
	local st = kv(STATE_FILE)

	S.on = alive("mihomo")
	S.node = st.NODE or "—"
	S.port = st.PORT or "—"
	S.mode = st.MODE or "—"
	S.tun = st.TUN or "—"
	S.ip = ip_read()
	if S.busy and (os.time() - (S.busy_at or 0) > 60) then S.busy = nil end
	if S.busy and ((S.busy == "start" and S.on) or (S.busy == "stop" and not S.on)) then
		S.busy = nil
	end
end

-- 开关：systemctl 是 oneshot，start 要 3~5 秒。扔后台，主循环继续画。
local function set_power(on)
	if on == S.on then return { ok = true, noop = true, on = on } end
	S.busy = on and "start" or "stop"
	S.busy_at = os.time()
	if on then
		os.execute("setsid sh -c 'systemctl start atlas.service' >/dev/null 2>&1 &")
	else
		os.execute("setsid sh -c 'systemctl stop atlas.service; pkill -x atlas-cli; pkill -x mihomo' >/dev/null 2>&1 &")
	end
	return { ok = true, busy = S.busy }
end

-- ── 画 ──────────────────────────────────────────────────────────────────
local function text(s, size, x, y, rgb, align)
	if FONT then
		ttf.draw(ren, FONT, s, size, x, y, rgb, align or "left")
	else
		sdl.fill(ren, x, y, #s * size * 0.6, 3, rgb)
	end
end

local function draw()
	if not ren then return end
	local W, H = M.w, M.h
	local pad = math.floor(W * 0.06)
	local big = math.max(28, math.floor(H / 12))
	local mid = math.max(18, math.floor(H / 26))
	local sml = math.max(13, math.floor(H / 40))

	sdl.clear(ren, C.bg)

	-- 顶栏
	text("小白云 · digilink", mid, pad, math.floor(H * 0.09), C.text)
	sdl.fill(ren, pad, math.floor(H * 0.09) + mid + 10, W - pad * 2, 2, C.line)

	-- 状态灯 + 大字
	local state_txt, state_col
	if S.busy then
		state_txt, state_col = (S.busy == "start" and "连接中…" or "断开中…"), C.wait
	elseif S.on then
		state_txt, state_col = "已连接", C.on
	else
		state_txt, state_col = "未连接", C.off
	end
	local cy = math.floor(H * 0.24)

	sdl.fill(ren, pad, cy + math.floor(big * 0.25), math.floor(sml * 0.8), math.floor(sml * 0.8), state_col)
	text(state_txt, big, pad + math.floor(sml * 1.6), cy, state_col)

	-- 信息行
	local rows = {
		{ "节点", S.node },
		{ "端口", S.port .. "   模式 " .. S.mode .. "   TUN " .. S.tun },
		{ "出口", S.on and (S.ip or (ip_pending and "查询中…" or "—")) or "（未连接）" },
	}
	local ry = math.floor(H * 0.46)

	for i, r in ipairs(rows) do
		local y = ry + (i - 1) * math.floor(sml * 2.4)

		text(r[1], sml, pad, y, C.dim)
		text(r[2], sml, pad + math.floor(W * 0.10), y, C.text)
	end

	-- 底栏提示
	local hint = S.busy and "请稍候…（后台在跑）"
		or (S.on and "OK 断开   1 刷新   BACK 退出" or "OK 连接   1 刷新   BACK 退出")
	text(hint, sml, pad, H - math.floor(H * 0.10), C.dim)
	sdl.fill(ren, pad, math.floor(H * 0.86), W - pad * 2, 1, C.line)
	sdl.present(ren)
end

-- ── 自检 ────────────────────────────────────────────────────────────────
local function capture(path)
	local buf = ffi.new("uint8_t[?]", M.w * M.h * 4)
	local rc = sdl.lib.SDL_RenderReadPixels(ren, nil, sdl.PIXELFORMAT_ABGR8888, buf, M.w * 4)

	if rc ~= 0 then return nil, "readpixels: " .. tostring(sdl.err()) end
	local ok, err = png.save(path, M.w, M.h, buf, M.w * 4)

	return ok and path or nil, err
end

local function main()
	if not sdl.init() then io.stderr:write("SDL_Init: " .. tostring(sdl.err()) .. "\n"); return 2 end
	local ok, e = ttf.init()

	if not ok then io.stderr:write("TTF_Init: " .. tostring(e) .. "\n"); sdl.quit(); return 2 end
	if sdl.video_driver() == "KMSDRM" then
		sdl.set_hint("SDL_HINT_KMSDRM_REQUIRE_DRM_MASTER", "1")
	end
	local DW, DH = 1280, 720
	local dm = ffi.new("SDL_DisplayMode")

	if sdl.lib.SDL_GetCurrentDisplayMode(0, dm) == 0 and dm.w > 0 and dm.h > 0 then
		DW, DH = dm.w, dm.h
	end
	local want_real = not WINDOWED and not ONCE
	win = sdl.create_window("atlas", DW, DH, {
		fullscreen = want_real, resizable = false, real_mode = want_real,
	})
	if not win then io.stderr:write("SDL_CreateWindow: " .. tostring(sdl.err()) .. "\n"); return 3 end
	ren = sdl.create_renderer(win, false)
	if not ren then io.stderr:write("SDL_CreateRenderer: " .. tostring(sdl.err()) .. "\n"); return 3 end
	M.w, M.h = sdl.output_size(ren)
	if want_real and (M.w ~= DW or M.h ~= DH) then
		io.stderr:write(("atlas: real_mode %dx%d -> %dx%d, 退桌面全屏\n"):format(DW, DH, M.w or -1, M.h or -1))
		sdl.destroy(ren, win)
		win = sdl.create_window("atlas", DW, DH, { fullscreen = true, resizable = false, real_mode = false })
		if not win then io.stderr:write("SDL_CreateWindow(2): " .. tostring(sdl.err()) .. "\n"); return 3 end
		ren = sdl.create_renderer(win, false)
		M.w, M.h = sdl.output_size(ren)
	end

	refresh()
	if S.on then ip_fetch() end
	draw()

	if ONCE then
		local p, err = capture(ONCE)

		io.stderr:write(("once: %dx%d on=%s node=%s -> %s %s\n"):format(
			M.w, M.h, tostring(S.on), tostring(S.node), tostring(p), tostring(err or "")))
		sdl.destroy(ren, win); ttf.quit(); sdl.quit()
		return p and 0 or 4
	end

	local function quit()
		M.quitting = true
		return { ok = true, quit = true }
	end
	local function toggle()
		local r = set_power(not S.on)

		M.redraws = M.redraws + 1
		refresh(); draw()
		r.on_after = S.on
		return r
	end

	local auto, aerr = automation.start(SOCK, {
		actions = function()
			return {
				"atlas.toggle", "atlas.on", "atlas.off", "atlas.refresh", "atlas.ip",
				"atlas.quit", "nav.ok", "nav.back", "view.quit",
			}
		end,
		state = function()
			return {
				name = "atlas", on = S.on, busy = S.busy, node = S.node,
				port = S.port, mode = S.mode, tun = S.tun, ip = S.ip,
				w = M.w, h = M.h, driver = sdl.video_driver(), redraws = M.redraws,
			}
		end,
		caps = {
			cmds = { ping = true, list = true, state = true, click = true, key = true, call = true },
			click = { "^atlas%.", "^nav%.", "^view%.quit$" },
			keys = { OK = true, ENTER = true, ["1"] = true, BACK = true, ESC = true, ESCAPE = true },
			calls = { "^app%." },
		},
		click = function(id)
			if id == "atlas.toggle" or id == "nav.ok" then return toggle() end
			if id == "atlas.on" then return set_power(true) end
			if id == "atlas.off" then return set_power(false) end
			if id == "atlas.refresh" then refresh(); ip_fetch(); return { ok = true, on = S.on } end
			if id == "atlas.ip" then ip_fetch(); return { ok = true, pending = true } end
			if id == "atlas.quit" or id == "nav.back" or id == "view.quit" then return quit() end
			return { ok = false, error = "unknown id: " .. tostring(id) }
		end,
		key = function(name)
			if name == "BACK" or name == "ESC" or name == "ESCAPE" then return quit() end
			if name == "1" then refresh(); ip_fetch(); return { ok = true } end
			return toggle()
		end,
		call = function(fn, args)
			if fn == "app.quit" then return quit() end
			if fn == "app.capture" then
				local p, err = capture(args.path or "/tmp/atlas.png")

				return { ok = p ~= nil, path = p, error = err }
			end
			if fn == "app.toggle" then return toggle() end
			if fn == "app.refresh" then refresh(); return { ok = true } end
			return { ok = false, error = "unknown fn: " .. tostring(fn) }
		end,
	})
	if not auto then io.stderr:write("automation: " .. tostring(aerr) .. "\n"); return 5 end

	local tick = 0

	while not M.quitting do
		sdl.lib.SDL_PumpEvents()
		auto:poll()
		if tick % 25 == 0 then refresh() end   -- 每 ~0.5 秒重读状态
		draw()
		M.frames = M.frames + 1
		tick = tick + 1
		sdl.lib.SDL_Delay(20)
	end
	auto:close()
	sdl.destroy(ren, win)
	ttf.quit()
	sdl.quit()
	return 0
end

local rc = main()

os.remove(SOCK)
os.exit(rc or 0)

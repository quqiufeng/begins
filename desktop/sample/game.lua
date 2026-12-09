-- game.lua — 小游戏骨架（单文件，直出 KMS，带自动化口 + 无头推进）
--
-- 定位：把「写一个小游戏」从零要自己造的东西全填掉 —— 帧循环 / 按键 / 状态机 /
-- 计分 / 截图 / 自动化口 / 无头跑逻辑验收。游戏规则只写在 §4 update() 里。
--
-- 五层接入照 /root/AGENTS-newapp.md，与 hello 完全同构：
--   keybd  /opt/keybord/apps/game.lua        （BACK 退、1 暂停、方向键跑）
--   桌面   /opt/desktop/config.lua 加一格 kind="game"
--   IPC    /tmp/game-automation.sock         （ping/list/state/click/key/call）
--   HTTP   /opt/remote/lua/bridge.lua  def("game")
--   部署   luajit /opt/game/game.lua
--
-- 为什么能无头跑：所有游戏状态只依赖 step(dt) 与输入，不依赖真实时间与屏幕。
--   GAME_HEADLESS=1 GAME_SECS=10 luajit game.lua    # 跑 600 步，打印终局 JSON，退出
-- 这就是「不改规则也能自动化验收」的关键：逻辑和上屏解耦。
--
-- 真机上屏的两个已踩过的坑（都写进代码里了，别删）：
--   1) 全屏必须 real_mode=true 做真 modeset（桌面 yield 时把 CRTC 的 fb 放掉了）
--   2) KMSDRM 第一轮 present 不上屏，且不 PumpEvents 就永远等不到 vblank → 补画 2 轮
--
-- 手柄：SDL GameController 直读（util/sdlpad.lua），起手把设备从 keybd 手里
-- 要过来、退出还回去；不接手柄时遥控按键照旧从自动化口进来，两条路都不缺席。
package.path = "/opt/desktop/?.lua;" .. package.path

local ffi = require("ffi")

pcall(ffi.cdef, [[
typedef struct { uint32_t format; int w; int h; int refresh_rate; void *driverdata; } SDL_DisplayMode;
int SDL_GetCurrentDisplayMode(int idx, SDL_DisplayMode *mode);
typedef struct { const char *name; uint32_t flags; uint32_t num_texture_formats;
                 uint32_t texture_formats[16]; int max_texture_width; int max_texture_height; } SDL_RendererInfo;
int SDL_GetRendererInfo(void *r, SDL_RendererInfo *info);
int SDL_RenderReadPixels(void *renderer, const void *rect, unsigned int format, void *pixels, int pitch);
void SDL_PumpEvents(void);
]])
local sdl = require("ffi.sdl2")
local ttf = require("ffi.sdl2_ttf")
local png = require("util.png")
local automation = require("core.automation")
local sdlpad = require("util.sdlpad")

local SOCK = os.getenv("GAME_SOCK") or "/tmp/game-automation.sock"
local HEADLESS = os.getenv("GAME_HEADLESS") == "1"
local SECS = tonumber(os.getenv("GAME_SECS") or "0") or 0
local CAPTURE = os.getenv("GAME_ONCE")

local FONTS = {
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
local win, ren
local M = { quitting = false, w = 0, h = 0, driver = "?" }

-- ── 1. 世界：只放数据，不放屏幕 ──────────────────────────────────────────
local W = {
	mode = "title",        -- title | playing | paused | over
	t = 0,                 -- 游戏内秒数（step 累加，非墙钟）
	score = 0,
	best = 0,
	lives = 3,
	player = { x = 0.5, vx = 0 },   -- x 归一化 0..1，屏幕无关
	blocks = {},                    -- {x=0..1, y=0..1, s=尺寸, v=速度}
	spawn_cd = 0,
	rng = 0x12345678,
}

-- 自带 LCG：要可复现的自动化（同一 seed 同一局），不碰 math.random 的全局状态
local function rnd()
	W.rng = (W.rng * 1103515245 + 12345) % 2147483648
	return W.rng / 2147483648
end

local function reset(seed)
	W.rng = seed or W.rng
	W.mode, W.t, W.score, W.lives = "playing", 0, 0, 3
	W.player.x, W.player.vx = 0.5, 0
	W.blocks, W.spawn_cd = {}, 0
end

-- ── 2. 输入：只有语义动作，没有键码（键码映射在 keybd 那层） ──────────────
local function input(action)
	if action == "left" then W.player.vx = -1.6
	elseif action == "right" then W.player.vx = 1.6
	elseif action == "ok" then
		if W.mode == "title" or W.mode == "over" then reset()
		elseif W.mode == "playing" then W.mode = "paused"
		elseif W.mode == "paused" then W.mode = "playing" end
	elseif action == "back" then
		if W.mode == "playing" or W.mode == "paused" then W.mode = "title"
		else M.quitting = true end
	end
	return { ok = true, mode = W.mode }
end

-- 2b. 手柄：SDL GameController 直读（摇杆/十字键/扳机），和上面 input() 汇到一处。
--     sdlpad 起手会往 keybd 控制口发 {"cmd":"pad","on":false} 把设备让出来，
--     退出时 on:true 收回 —— 不然桌面/阅读器的遥控跟着一起哑。
--     没手柄 / keybd 不在跑都只是 0，不报错。
local HELD = {}
local function pad_pump()
	local now = sdlpad.held()

	for act in pairs(now) do
		if not HELD[act] then
			HELD[act] = true
			-- 扳机/摇杆按键是"点一下"，直接翻成语义动作
			input(({ ltrig = "l", rtrig = "r", x = "x", y = "y",
				select = "select", start = "start" })[act] or act)
		end
	end
	for act in pairs(HELD) do
		if not now[act] then HELD[act] = nil end
	end
	sdlpad.rescan()       -- 热插拔：没打开时顺手再看一眼
end

-- ── 3. 帧：固定步长推进，与渲染完全解耦（无头也能跑） ────────────────────
-- 规则全在这里。想改玩法只改这一段，别碰渲染与自动化口。
local function step(dt)
	if W.mode ~= "playing" then return end
	W.t = W.t + dt

	local p = W.player
	p.x = math.min(1, math.max(0, p.x + p.vx * dt))
	p.vx = p.vx * 0.86            -- 松手减速（无键盘事件时自动停）

	W.spawn_cd = W.spawn_cd - dt
	if W.spawn_cd <= 0 then
		W.spawn_cd = math.max(0.22, 0.75 - W.t * 0.012)
		W.blocks[#W.blocks + 1] = { x = rnd(), y = -0.1, s = 0.05, v = 0.35 + W.t * 0.02 }
	end

	local keep = {}
	for _, b in ipairs(W.blocks) do
		b.y = b.y + b.v * dt
		local hit = math.abs(b.x - p.x) < 0.055 and b.y > 0.86 and b.y < 0.99
		if hit then
			W.lives = W.lives - 1
			W.score = math.max(0, W.score - 5)
			if W.lives <= 0 then W.mode = "over"; W.best = math.max(W.best, W.score) end
		elseif b.y < 1.1 then
			keep[#keep + 1] = b
			if b.y > 1.0 then W.score = W.score + 1 end
		end
	end
	W.blocks = keep
	-- 每帧固定加一点分，保证「活着」本身有收益，自动化能看出差别
	W.score = W.score + ((W.t * 10) % 1 < dt * 10 and 1 or 0)
end

local function snapshot()
	return {
		mode = W.mode, t = ("%.2f"):format(W.t), score = W.score, best = W.best,
		lives = W.lives, px = ("%.3f"):format(W.player.x),
		blocks = #W.blocks, driver = M.driver,
	}
end

-- ── 4. 渲染：只把世界画出来，不含任何规则 ────────────────────────────────
local function draw()
	if not ren then return end
	sdl.clear(ren, 0x0B0E13)
	local w, h, fs = M.w, M.h, math.max(14, math.floor(M.h / 40))

	-- 玩家（底部一条）
	sdl.fill(ren, math.floor(W.player.x * w) - 24, h - math.floor(h * 0.10), 48, 10, 0xE8E4DC)
	-- 落块
	for _, b in ipairs(W.blocks) do
		sdl.fill(ren, math.floor(b.x * w) - 14, math.floor(b.y * h), 28, 14, 0x6FA8DC)
	end
	-- HUD
	if FONT then
		ttf.draw(ren, FONT, ("%d"):format(W.score), fs * 2, 40, 28, 0xE8E4DC, "left")
		ttf.draw(ren, FONT, ("life %d"):format(W.lives), fs, 40, 28 + fs * 2, 0x8A8378, "left")
		if W.mode ~= "playing" then
			local msg = ({ title = "OK 开始 · BACK 退出", paused = "暂停 · OK 继续",
				over = ("结束 %d 分 · OK 重来"):format(W.score) })[W.mode]
			ttf.draw(ren, FONT, msg, fs * 2, math.floor(w / 2), math.floor(h / 2), 0xE8E4DC, "center")
		end
		ttf.draw(ren, FONT, "←/→ 移动 · OK 暂停 · BACK 返回", fs, 40, h - fs - 24, 0x6A655C, "left")
	end
	sdl.present(ren)
end

local function capture(path)
	if not ren then return nil, "无 renderer" end
	draw()   -- 先把当前世界画进 render target，再读像素（顺序反了抓到的是上一帧）
	local buf = ffi.new("uint8_t[?]", M.w * M.h * 4)
	local rc = sdl.lib.SDL_RenderReadPixels(ren, nil, sdl.PIXELFORMAT_ABGR8888, buf, M.w * 4)

	if rc ~= 0 then return nil, "readpixels: " .. tostring(sdl.err()) end
	local ok, err = png.save(path, M.w, M.h, buf, M.w * 4)

	return ok and path or nil, err
end

-- ── 5. 无头：只跑规则，不建窗口（CI / 改完规则自查） ────────────────────
if HEADLESS then
	reset(tonumber(os.getenv("GAME_SEED") or "") or 7)
	local n = math.floor(SECS / (1 / 60))
	for i = 1, n do
		if i % 90 == 0 then input(rnd() < 0.5 and "left" or "right") end
		step(1 / 60)
	end
	print(('{"headless":true,"steps":%d,"mode":"%s","score":%d,"lives":%d,"blocks":%d}')
		:format(n, W.mode, W.score, W.lives, #W.blocks))
	os.exit(W.mode == "over" or W.score > 0 and 0 or 1)
end

-- ── 6. 真机：建窗上屏 ───────────────────────────────────────────────────
local function open_screen()
	if not sdl.init() then return nil, "SDL_Init: " .. tostring(sdl.err()) end
	local ok, e = ttf.init()

	if not ok then sdl.quit(); return nil, "TTF_Init: " .. tostring(e) end
	if sdl.video_driver() == "KMSDRM" then sdl.set_hint("SDL_HINT_KMSDRM_REQUIRE_DRM_MASTER", "1") end
	local DW, DH = 1280, 720
	local dm = ffi.new("SDL_DisplayMode")
	if sdl.lib.SDL_GetCurrentDisplayMode(0, dm) == 0 and dm.w > 0 then DW, DH = dm.w, dm.h end
	local real = not CAPTURE
	win = sdl.create_window("game", DW, DH, { fullscreen = real, real_mode = real })
	if not win then return nil, "CreateWindow: " .. tostring(sdl.err()) end
	ren = sdl.create_renderer(win, false)
	if not ren then return nil, "CreateRenderer: " .. tostring(sdl.err()) end
	M.w, M.h = sdl.output_size(ren)
	M.driver = sdl.video_driver()
	if M.w ~= DW or M.h ~= DH then
		sdl.destroy(ren, win)
		win = sdl.create_window("game", DW, DH, { fullscreen = true })
		ren = sdl.create_renderer(win, false)
		M.w, M.h = sdl.output_size(ren)
	end
	return true
end

local function main()
	local ok, err = open_screen()

	if not ok then io.stderr:write(tostring(err) .. "\n"); return 2 end
	draw()
	if CAPTURE then
		local p, e2 = capture(CAPTURE)

		io.stderr:write(("once: %dx%d -> %s %s\n"):format(M.w, M.h, tostring(p), tostring(e2 or "")))
		sdl.destroy(ren, win); ttf.quit(); sdl.quit()
		return p and 0 or 4
	end

	-- 手柄（可选）：排在 automation 之前，起手先把设备从 keybd 手里要过来
	local pads = sdlpad.open()

	local auto, aerr = automation.start(SOCK, {
		actions = function()
			return { "game.start", "game.pause", "game.reset", "game.quit", "nav.back" }
		end,
		state = function()
			local info = ffi.new("SDL_RendererInfo")
			local name = M.driver
			if ren and sdl.lib.SDL_GetRendererInfo(ren, info) == 0 then name = ffi.string(info.name) end
			local s = snapshot()
			s.w, s.h, s.renderer = M.w, M.h, name
			s.pad = sdlpad.count > 0 and sdlpad.name or nil
			return s
		end,
		caps = {
			cmds = { ping = true, list = true, state = true, click = true, key = true, call = true },
			click = { "^game%.", "^nav%." },
			keys = { OK = true, ENTER = true, LEFT = true, RIGHT = true, BACK = true, ESC = true },
			calls = { "^app%.", "^game%." },
		},
		click = function(id) return input(({ ["game.start"] = "ok", ["game.pause"] = "ok",
			["game.reset"] = "ok", ["game.quit"] = "back", ["nav.back"] = "back" })[id] or "ok") end,
		key = function(name)
			if name == "LEFT" then return input("left") end
			if name == "RIGHT" then return input("right") end
			if name == "BACK" or name == "ESC" then return input("back") end
			return input("ok")
		end,
		call = function(fn, args)
			if fn == "app.quit" then M.quitting = true; return { ok = true, quit = true } end
			if fn == "app.capture" then
				local p, e3 = capture(args.path or "/tmp/game.png")

				return { ok = p ~= nil, path = p, error = e3 }
			end
			if fn == "game.reset" then reset(args and args.seed or nil); return { ok = true } end
			-- 无渲染推进：不给屏幕也要能验规则（自动化最有用的一条）
			if fn == "game.step" then
				local n = tonumber(args and args.n) or 60
				for _ = 1, n do step(1 / 60) end
				return snapshot()
			end
			if fn == "game.input" then return input(args and args.action or "ok") end
			return { ok = false, error = "unknown fn: " .. tostring(fn) }
		end,
	})
	if not auto then io.stderr:write("automation: " .. tostring(aerr) .. "\n"); return 5 end

	local frames, last, acc = 0, sdl.ticks(), 0
	while not M.quitting do
		sdl.lib.SDL_PumpEvents()          -- 不 pump 就等不到 vblank（见文件头坑 2）
		if sdlpad.count > 0 or frames % 60 == 0 then pad_pump() end
		auto:poll()
		local now = sdl.ticks()
		acc = acc + (now - last) / 1000
		last = now
		while acc >= 1 / 60 do step(1 / 60); acc = acc - 1 / 60 end
		if acc > 0.25 then acc = 0 end   -- 卡顿别补帧补到死
		draw()
		frames = frames + 1
		if frames <= 2 then draw() end   -- 第一轮 present 不上屏（见文件头坑 1）
		sdl.delay(16)
	end
	auto:close()
	sdlpad.close()
	sdl.destroy(ren, win)
	ttf.quit()
	sdl.quit()
	return 0
end

local rc = main()

os.remove(SOCK)
os.exit(rc or 0)

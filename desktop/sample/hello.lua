-- hello.lua — 最小直出 app（一行 hello）+ 自己的自动化口
--
-- 五层接入（照 /root/AGENTS-newapp.md）：
--   keybd   /opt/keybord/apps/hello.lua + keys/hello.lua   BACK 退 / 1 进(桌面侧)
--   桌面    /opt/desktop/config.lua 的 M.apps 一格（exists 门槛）
--   IPC     /tmp/hello-automation.sock（ping/list/state/click/key/call）
--   HTTP    /opt/remote/lua/bridge.lua 的 def("hello")
--   部署    /opt/hello/DEPLOY.md（本机没有 deploy-opt.sh，见该文件）
--
-- 复用桌面的 SDL2/TTF/PNG/自动化口，不自己造栈：
--   package.path 指向 /opt/desktop → require("ffi.sdl2") 等
-- 屏幕只有一条主平面：起来前桌面 launcher 已经 app.yield，自己退出即可，
-- 桌面 Restart=always 会回来。别在这里抢 master（SDL 的 hint 就够了）。
--
-- 用法：
--   luajit /opt/hello/hello.lua                       # 真机 KMSDRM 全屏
--   HELLO_ONCE=/tmp/h.png SDL_VIDEODRIVER=dummy luajit hello.lua   # 离屏画一帧+落 PNG 自检
package.path = "/opt/desktop/?.lua;" .. package.path

local ffi = require("ffi")

-- 当前显示模式（全屏真 modeset 要用它当请求尺寸）
pcall(ffi.cdef, [[
typedef struct { uint32_t format; int w; int h; int refresh_rate; void *driverdata; } SDL_DisplayMode;
int SDL_GetCurrentDisplayMode(int idx, SDL_DisplayMode *mode);
typedef struct { const char *name; uint32_t flags; uint32_t num_texture_formats;
                 uint32_t texture_formats[16]; int max_texture_width; int max_texture_height; } SDL_RendererInfo;
int SDL_GetRendererInfo(void *r, SDL_RendererInfo *info);
void SDL_PumpEvents(void);
]])
local sdl = require("ffi.sdl2")
local ttf = require("ffi.sdl2_ttf")
local png = require("util.png")
local automation = require("core.automation")

pcall(ffi.cdef, [[
int SDL_RenderReadPixels(void *renderer, const void *rect, unsigned int format, void *pixels, int pitch);
]])

local SOCK = os.getenv("HELLO_SOCK") or "/tmp/hello-automation.sock"
local TEXT = os.getenv("HELLO_TEXT") or "hello"
local ONCE = os.getenv("HELLO_ONCE")
local WINDOWED = os.getenv("HELLO_WINDOWED") == "1"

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
local M = { quitting = false, redraws = 0, w = 0, h = 0 }
local win, ren

-- 一帧：黑底 + 正中一行 hello + 右下角提示（提示只在本机有字体时画）
local function draw()
	if not ren then return end
	sdl.clear(ren, 0x000000)
	local size = math.max(24, math.floor(M.h / 6))

	if FONT then
		ttf.draw(ren, FONT, TEXT, size, math.floor(M.w / 2),
			math.floor((M.h - size) / 2), 0xE8E4DC, "center")
		ttf.draw(ren, FONT, "KEY_1/OK 重画 · BACK 退出", math.max(12, math.floor(M.h / 32)),
			40, M.h - math.floor(M.h / 16), 0x8A8378, "left")
	else
		-- 没字体也别黑屏：至少铺一块色，证明「出图的是我」
		sdl.fill(ren, 0, math.floor(M.h / 2) - 4, M.w, 8, 0xE8E4DC)
	end
	sdl.present(ren)
end

local function probe()
	-- 自报：renderer 是谁、字体在不在、中心像素是什么（查「画没画」而不是「上没上屏」）
	local info = ffi.new("SDL_RendererInfo")
	local name, flags = "?", 0
	if ren and sdl.lib.SDL_GetRendererInfo(ren, info) == 0 then
		name, flags = ffi.string(info.name), tonumber(info.flags)
	end
	local px = ffi.new("uint8_t[4]")
	local rect = ffi.new("SDL_Rect", { math.floor(M.w / 2), math.floor(M.h / 2), 1, 1 })
	local rc = ren and sdl.lib.SDL_RenderReadPixels(ren, rect, sdl.PIXELFORMAT_ABGR8888, px, 4) or -1
	return {
		name = name, flags = flags, font = FONT and "ok" or "nil",
		px = ("%02x%02x%02x%02x"):format(px[0], px[1], px[2], px[3]),
		rc = rc, driver = sdl.video_driver(),
	}
end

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
	-- 全屏必须做真 modeset（real_mode=true）：桌面 yield 时把 CRTC 上的 fb 放掉了，
	-- WINDOW_FULLSCREEN_DESKTOP 只是「沿用当前模式、不碰 CRTC」，此时没有可沿用的状态
	-- → present 全落空、屏上一直黑（实测进程活着、主平面读出来全 0）。
	-- 请求尺寸取当前模式 = 原地 modeset 到原生分辨率；模式表没有就退一档。
	local DW, DH = 1280, 720
	local dm = ffi.new("SDL_DisplayMode")
	if sdl.lib.SDL_GetCurrentDisplayMode(0, dm) == 0 and dm.w > 0 and dm.h > 0 then
		DW, DH = dm.w, dm.h
	end
	local want_real = not WINDOWED and not ONCE
	win = sdl.create_window("hello", DW, DH, {
		fullscreen = want_real, resizable = false, real_mode = want_real,
	})
	if not win then io.stderr:write("SDL_CreateWindow: " .. tostring(sdl.err()) .. "\n"); return 3 end
	ren = sdl.create_renderer(win, false)
	if not ren then io.stderr:write("SDL_CreateRenderer: " .. tostring(sdl.err()) .. "\n"); return 3 end
	M.w, M.h = sdl.output_size(ren)
	if want_real and (M.w ~= DW or M.h ~= DH) then
		-- 模式表里没这个尺寸：退一档 FULLSCREEN_DESKTOP
		io.stderr:write(("hello: real_mode %dx%d -> %dx%d, 退桌面全屏\n"):format(DW, DH, M.w or -1, M.h or -1))
		sdl.destroy(ren, win)
		win = sdl.create_window("hello", DW, DH, { fullscreen = true, resizable = false, real_mode = false })
		if not win then io.stderr:write("SDL_CreateWindow(2): " .. tostring(sdl.err()) .. "\n"); return 3 end
		ren = sdl.create_renderer(win, false)
		M.w, M.h = sdl.output_size(ren)
	end
	draw()

	if ONCE then
		local p, err = capture(ONCE)

		io.stderr:write(("once: %dx%d -> %s %s\n"):format(M.w, M.h, tostring(p), tostring(err or "")))
		sdl.destroy(ren, win); ttf.quit(); sdl.quit()
		return p and 0 or 4
	end

	local function quit()
		M.quitting = true
		return { ok = true, quit = true }
	end
	local function redraw()
		M.redraws = M.redraws + 1
		draw()
		return { ok = true, redraws = M.redraws }
	end

	local auto, aerr = automation.start(SOCK, {
		actions = function()
			return { "hello.redraw", "hello.quit", "nav.ok", "nav.back", "view.quit" }
		end,
		state = function()
			return {
				name = "hello", text = TEXT, w = M.w, h = M.h,
				redraws = M.redraws, driver = sdl.video_driver(), probe = probe(),
			}
		end,
		caps = {
			cmds = { ping = true, list = true, state = true, click = true, key = true, call = true },
			click = { "^hello%.", "^nav%.", "^view%.quit$" },
			keys = { OK = true, ENTER = true, ["1"] = true, BACK = true, ESC = true, ESCAPE = true },
			calls = { "^app%." },
		},
		click = function(id)
			if id == "hello.quit" or id == "nav.back" or id == "view.quit" then return quit() end
			return redraw()
		end,
		key = function(name)
			if name == "BACK" or name == "ESC" or name == "ESCAPE" then return quit() end
			return redraw()
		end,
		call = function(fn, args)
			if fn == "app.quit" then return quit() end
			if fn == "app.capture" then
				local p, err = capture(args.path or "/tmp/hello.png")

				return { ok = p ~= nil, path = p, error = err }
			end
			if fn == "app.redraw" then return redraw() end
			return { ok = false, error = "unknown fn: " .. tostring(fn) }
		end,
	})

	if not auto then io.stderr:write("automation: " .. tostring(aerr) .. "\n"); return 5 end

	-- KMSDRM 坑：拿到 DRM master 并 modeset 之后，第一轮 present 的帧不进扫描输出
	-- （CRTC 的 fb 换了，但读出来全 0；第二轮才真上屏）。桌面每帧重画所以看不出来，
	-- 只画一次就永远停在空白帧。这里至少补画两轮。
	local frames = 0

	while not M.quitting do
		-- KMSDRM 的页翻完成是 SDL 在处理事件时收 DRM 事件推进的：不 pump 事件，
		-- SwapWindow 发的帧就永远等不到 vblank、只有最初那张（空的）留在 CRTC 上，
		-- 表现是「进程活着、状态正常、屏上全黑」。桌面每帧 sdl.poll(ev) 所以看不出来。
		sdl.lib.SDL_PumpEvents()
		auto:poll()
		-- 每帧都重画，不要「只补两轮就停」：实测补 2 帧仍黑，而 game.lua 每帧画
		-- 就稳上屏。静态画面重画一次只是几个 quad，代价可以忽略；停手则一旦
		-- 这段空窗期落在前两帧，屏上就永远停在空白帧。
		draw()
		frames = frames + 1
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

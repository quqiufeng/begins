-- ui/window.lua — SDL 窗口/渲染器生命周期（含"把屏幕让出去"）
--
-- 桌面上要起外部 app（reader / 播放器）时，它们也要抢 DRM/KMS：
-- 所以必须先 suspend()：清纹理 → 销毁 renderer/window → SDL_QuitSubSystem(VIDEO)，
-- 等外部 app 退出再 resume() 重新 init。hooks 用来在两侧清缓存。

local M = {}
M.__index = M

function M.new(cfg, sdl, ttf)
	local self = setmetatable({ cfg = cfg, sdl = sdl, ttf = ttf, hooks = {} }, M)

	return self
end

-- open(driver)：driver 给了就按驱动名起视频子系统，nil = 老路（SDL_Init 自动挑，
-- desktop.service 里 SDL_VIDEODRIVER=kmsdrm 时就是 KMSDRM）。
-- 为什么要能指定：微信会话期间 sway 持着 DRM master，桌面抢不到也不该抢 ——
-- 改成当 sway 的 wayland 客户端（「返回」= 切 workspace，不再 chvt 偷 master）。
function M:open(driver)
	local cfg, sdl = self.cfg, self.sdl
	local d = driver or self.force_driver

	if d then
		if not sdl.init_driver(d) then
			return nil, ("SDL_VideoInit(%s): %s"):format(d, sdl.err())
		end
	else
		if not sdl.init() then return nil, "SDL_Init: " .. sdl.err() end
	end
	-- TTF 也要 init：不然 TTF_OpenFont 全返回 nil，文字静默不画
	if self.ttf then
		local ok, e = self.ttf.init()
		if not ok then sdl.quit(); return nil, e end
	end
	-- kmsdrm 上不要独占键盘（keybd 才是遥控的主人），只当普通输入源
	if sdl.video_driver() == "KMSDRM" then sdl.set_hint("SDL_HINT_KMSDRM_REQUIRE_DRM_MASTER", "1") end
	-- wayland 下让 sway 认得出自己：wechat.conf 里
	-- `assign [title="^desktop$"] desk` 把这个窗口关进 desk workspace。
	-- 判据只能用**标题**：这版 SDL2 的 wayland 后端不认 SDL_HINT_APP_ID /
	-- SDL_APP_ID（2026-12-12 探针实测，两个 hint 都设了，sway 看到的
	-- app_id 仍是进程名 "luajit"），所以这里把标题钉成小写 desktop。
	local on_wayland = d and d:lower():find("wayland", 1, true) ~= nil
	local wintitle = on_wayland and "desktop" or cfg.title
	-- wayland 下 true 全屏 = xdg_toplevel 的 fullscreen 状态，由合成器给尺寸；
	-- real_mode（按 w×h 去 DRM 模式表里找同名模式做 modeset）是 KMSDRM 专属语义，
	-- 传给 wayland 驱动只会让 SDL 去改不存在的模式表 —— 一律关掉。
	local win, real = sdl.create_window(wintitle, cfg.width, cfg.height, {
		fullscreen = cfg.fullscreen, resizable = not cfg.fullscreen,
		real_mode = cfg.fullscreen and not on_wayland,
	})

	if not win then sdl.quit(); return nil, "SDL_CreateWindow: " .. sdl.err() end
	local ren = sdl.create_renderer(win, false)

	if not ren then
		sdl.destroy(nil, win); sdl.quit()
		return nil, "SDL_CreateRenderer: " .. sdl.err()
	end
	local w, h = sdl.output_size(ren)

	if cfg.fullscreen and not on_wayland and (w ~= cfg.width or h ~= cfg.height) then
		self.me_fallback = true
		sdl.destroy(ren, win)
		win = sdl.create_window(wintitle, cfg.width, cfg.height, {
			fullscreen = true, resizable = false, real_mode = false,
		})
		ren = win and sdl.create_renderer(win, false) or nil
		if not ren then sdl.quit(); return nil, "SDL_CreateWindow(desktop fullscreen): " .. sdl.err() end
		w, h = sdl.output_size(ren)
		if self.on_mode_fallback then self.on_mode_fallback(cfg.width, cfg.height, w, h) end
	end

	self.win, self.ren = win, ren
	self.W = w or cfg.width
	self.H = h or cfg.height
	self.driver = sdl.video_driver()
	if not cfg.windowed then sdl.show_cursor(false) end
	return true
end

function M:suspend()
	if not self.ren and not self.win then return end
	if self.hooks.before_suspend then pcall(self.hooks.before_suspend) end
	if self.ttf then self.ttf.clear() end
	self.sdl.destroy(self.ren, self.win)
	self.ren, self.win = nil, nil
	self.sdl.quit_video()
end

function M:resume()
	-- 幂等：窗口还在就是"已经收回了"，不能再 open 一次（那会再建一扇窗、
	-- 多一个 master，launcher 的 detach 收尾和 wx.hide 会各收一次）。
	if self.ren then return true end
	local ok, err = self:open()

	if not ok then return false, err end
	if self.hooks.after_resume then pcall(self.hooks.after_resume) end
	return true
end

-- 窗口尺寸（resize 后要通知 grid 重算）
function M:refresh_size()
	if not self.ren then return false end
	local w, h = self.sdl.output_size(self.ren)

	if not w then return false end
	if w == self.W and h == self.H then return false end
	self.W, self.H = w, h
	return true
end

function M:present() if self.ren then self.sdl.present(self.ren) end end

function M:close()
	self:suspend()
	self.sdl.quit()
end

return M

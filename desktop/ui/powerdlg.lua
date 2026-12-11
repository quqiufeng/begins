-- ui/powerdlg.lua — 「是否重启盒子？」确认框
--
-- HOME 连按两次（main.lua 判间隔）弹这个：左「确定」右「取消」，左右键切换、
-- OK/ENTER 定、BACK/ESC 关。选中项用色块高亮，遥控器上一个 OK 就执行，
-- 中间还隔着一层确认，不会误按一下就重启。
--
-- 独立成模块是因为桌面主循环已经够长，而且验收要能单测几何（rect()）。

local M = {}
M.__index = M

local floor = math.floor

-- 第 1 项「确定」在左，第 2 项「取消」在右。弹出来默认选中「确定」：
-- 连按两次 HOME 就是奔着重启来的，一下 OK 就执行；不想重启按 LEFT 到取消。
local LABELS = { "确定", "取消" }

function M.new(cfg, sdl, ttf, theme)
	local font = (type(cfg.font_path) == "function") and cfg.font_path() or cfg.font_path

	return setmetatable({
		sdl = sdl, ttf = ttf, theme = theme, font = font,
		open = false, sel = 1,
		-- 确认后要干的活由 main.lua 注入（这样模块本身不知道怎么重启，
		-- 单测里也不会真把机器重启）
		on_confirm = nil,
	}, M)
end

function M:show()
	self.open = true
	self.sel = 1   -- 默认落「确定」
end

function M:close()
	self.open = false
end

-- 面板矩形：宽按屏宽比例，最大 620；高按字号算，别在小屏上顶到边
function M:rect(W, H)
	local w = math.min(620, floor(W * 0.42))
	local h = math.min(260, floor(H * 0.32))

	w = math.max(w, 360)
	h = math.max(h, 180)
	return { x = floor((W - w) / 2), y = floor((H - h) / 2), w = w, h = h }
end

-- 两个按钮的矩形（面板内）
function M:buttons(W, H)
	local r = self:rect(W, H)
	local pad = floor(r.w * 0.08)
	local bw = floor((r.w - pad * 3) / 2)
	local bh = math.max(52, floor(r.h * 0.28))
	local by = r.y + r.h - bh - floor(r.h * 0.12)
	local out = {}

	for i = 1, 2 do
		out[i] = { x = r.x + pad * i + bw * (i - 1), y = by, w = bw, h = bh }
	end
	return out
end

-- 返回 true 表示吃掉这个键。确认才调 on_confirm，取消/返回只是关框。
function M:key(name)
	if not self.open then return false end
	if name == "LEFT" or name == "UP" or name == "PAGEUP" then
		self.sel = 1
		return true
	elseif name == "RIGHT" or name == "DOWN" or name == "PAGEDOWN" then
		self.sel = 2
		return true
	elseif name == "OK" or name == "ENTER" then
		if self.sel == 1 then
			self.open = false
			if self.on_confirm then self.on_confirm() end
		else
			self.open = false
		end
		return true
	elseif name == "BACK" or name == "ESC" or name == "EXIT" or name == "HOME" then
		-- HOME 也当取消：框开着时再按 HOME 是想「算了」，不该又弹一层
		self.open = false
		return true
	end
	-- 其余键吞掉：框开着的时候别让方向键/OK 漏到下面的网格
	return true
end

function M:click(x, y, W, H)
	if not self.open then return false end
	local bs = self:buttons(W, H)

	for i = 1, 2 do
		local b = bs[i]

		if x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h then
			self.sel = i
			if i == 1 then
				self.open = false
				if self.on_confirm then self.on_confirm() end
			else
				self.open = false
			end
			return true
		end
	end
	return true   -- 框外点一下：也算被框吃掉（不穿透到图标）
end

function M:draw(ren, W, H)
	if not self.open then return end
	local sdl, t = self.sdl, self.theme
	local r = self:rect(W, H)

	-- 蒙一层：下面列表还在，但明显被压暗了
	sdl.fill(ren, 0, 0, W, H, t.scrim, t.dark and 190 or 150)
	sdl.fill(ren, r.x, r.y, r.w, r.h, t.panel, 255)
	-- 边框：1px 不够在电视上看，画 2px
	sdl.fill(ren, r.x, r.y, r.w, 2, t.border, 255)
	sdl.fill(ren, r.x, r.y + r.h - 2, r.w, 2, t.border, 255)
	sdl.fill(ren, r.x, r.y, 2, r.h, t.border, 255)
	sdl.fill(ren, r.x + r.w - 2, r.y, 2, r.h, t.border, 255)

	local title = "是否重启盒子？"
	local fsz = t.font_title or 30

	self.ttf.draw(ren, self.font, title, fsz, r.x + floor(r.w / 2),
		r.y + floor(r.h * 0.18), t.ink or t.text, "center")
	self.ttf.draw(ren, self.font, "重启会中断正在播放/阅读的内容", t.font_small or 16,
		r.x + floor(r.w / 2), r.y + floor(r.h * 0.18) + fsz + 14, t.muted, "center")

	local bs = self:buttons(W, H)

	for i = 1, 2 do
		local b = bs[i]
		local on = (self.sel == i)

		sdl.fill(ren, b.x, b.y, b.w, b.h, on and t.accent or t.card, on and 255 or 200)
		if not on then
			sdl.fill(ren, b.x, b.y, b.w, 1, t.border, 255)
			sdl.fill(ren, b.x, b.y + b.h - 1, b.w, 1, t.border, 255)
			sdl.fill(ren, b.x, b.y, 1, b.h, t.border, 255)
			sdl.fill(ren, b.x + b.w - 1, b.y, 1, b.h, t.border, 255)
		end
		local fg = on and (t.dark and t.ink or 0xFFFFFF) or t.text
		local bw = (b.h - (t.font_name or 22)) / 2

		self.ttf.draw(ren, self.font, LABELS[i], t.font_name or 22,
			b.x + floor(b.w / 2), b.y + floor(bw), fg, "center")
	end
end

return M

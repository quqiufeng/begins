-- tetris.lua — 俄罗斯方块（直出 KMS，单文件，带自动化口 + 无头推进）
--
-- 定位：第一份「照 game.lua 骨架真写出来」的成品游戏，同时是给小游戏作者看的样板：
--   规则只写在 §3 里；§4 只把世界画出来；控制器/自动化/无头全在边上。
--
-- 五层接入（照 /root/AGENTS-newapp.md）：
--   keybd  /opt/keybord/apps/tetris.lua     （BACK 退、1 暂停、方向键/OK 玩）
--   桌面   /opt/desktop/config.lua 一格 kind="tetris"
--   IPC    /tmp/tetris-automation.sock      （ping/list/state/click/key/call）
--   HTTP   /opt/remote/lua/bridge.lua  def("tetris")
--   部署   luajit /opt/tetris/tetris.lua
--
-- 三种跑法（都不改规则）：
--   真机   luajit /opt/tetris/tetris.lua
--   无头   TETRIS_HEADLESS=1 TETRIS_SECS=30 → 自动打 30 秒，打终局 JSON 退出
--   自检   TETRIS_SELFTEST=1               → 不建窗，验消行/踢墙/终局/可复现
--   截图   TETRIS_ONCE=/tmp/t.png TETRIS_STACK=1 → 离屏出一张带堆叠的图
--
-- 真机上屏的两个坑（和 game.lua 一样，别删）：
--   1) real_mode=true 真 modeset（桌面 yield 时把 CRTC 的 fb 放掉了）
--   2) 每帧都要 draw()+present()，第一轮 present 不上屏 → 前两帧补画
--
-- 手柄：util/sdlpad.lua（SDL GameController 直读），起手让 keybd 交出设备，
-- 退出还回去；按住有 DAS 连发（§3 自己走，不等 keybd 重复）。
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

local SOCK = os.getenv("TETRIS_SOCK") or "/tmp/tetris-automation.sock"
local HEADLESS = os.getenv("TETRIS_HEADLESS") == "1"
local SELFTEST = os.getenv("TETRIS_SELFTEST") == "1"
local SECS = tonumber(os.getenv("TETRIS_SECS") or "0") or 0
local CAPTURE = os.getenv("TETRIS_ONCE")
local STACK = os.getenv("TETRIS_STACK")
local BENCH = tonumber(os.getenv("TETRIS_BENCH") or "0") or 0   -- 离屏跑 N 帧，报 ms/帧

-- 提速（2026-12-09，改渲染路径只动这两处）：
--   * 静态内容烤成贴图：棋盘底+网格线一次 bake 后每帧 1 次 copy；7 种色块烤进**一张**图集
--     （不能每种颜色一张 —— SDL 的 GL renderer 每换一次绑定纹理就 flush 一批）。
--     满棋盘 1440p：537 次 draw/帧 → 1 次 copy_at + 77 次 copy_src，1.14ms → 0.57ms/帧，
--     且离屏截图和优化前**逐字节一致**（md5 相同，验收就得这么验）。
--   * 只有 W.dirty 才重画：静止画面原来每帧白画一遍，现在 1 级约 1.5 次/秒。
--     **前两帧无条件画**（第一轮 present 不上屏，见坑 1）—— 照抄这套的 app 别把这两帧省掉。
--   量法：TETRIS_BENCH=300 TETRIS_FULL=1 SDL_VIDEODRIVER=offscreen luajit tetris.lua
--        TETRIS_PROF=1 TETRIS_SECS=6 luajit tetris.lua   → 打「重画 n 次/秒」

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

-- ── 1. 方块：只放坐标，旋转态开局算好 ────────────────────────────────────
local BW, BH = 10, 20
local DEFS, ORDER, CELLS = {}, { "I", "O", "T", "S", "Z", "J", "L" }, {}

local function rot_cw(cells, n)          -- 箱内顺时针：(x,y) → (n-1-y, x)
	local out = {}

	for i, c in ipairs(cells) do out[i] = { n - 1 - c[2], c[1] } end
	return out
end

DEFS.I = { box = 4, color = 0x3FB8D0, cells = { { 0, 1 }, { 1, 1 }, { 2, 1 }, { 3, 1 } } }
DEFS.O = { box = 2, color = 0xE8C451, norot = true, cells = { { 0, 0 }, { 1, 0 }, { 0, 1 }, { 1, 1 } } }
DEFS.T = { box = 3, color = 0xB07CD8, cells = { { 1, 0 }, { 0, 1 }, { 1, 1 }, { 2, 1 } } }
DEFS.S = { box = 3, color = 0x6FBF73, cells = { { 1, 0 }, { 2, 0 }, { 0, 1 }, { 1, 1 } } }
DEFS.Z = { box = 3, color = 0xD96B6B, cells = { { 0, 0 }, { 1, 0 }, { 1, 1 }, { 2, 1 } } }
DEFS.J = { box = 3, color = 0x5B8FD9, cells = { { 0, 0 }, { 0, 1 }, { 1, 1 }, { 2, 1 } } }
DEFS.L = { box = 3, color = 0xE0904E, cells = { { 2, 0 }, { 0, 1 }, { 1, 1 }, { 2, 1 } } }

for t, d in pairs(DEFS) do
	local rots = { d.cells }

	for r = 2, 4 do rots[r] = d.norot and rots[1] or rot_cw(rots[r - 1], d.box) end
	CELLS[t] = rots
end

-- ── 2. 世界：只放数据，不放屏幕 ──────────────────────────────────────────
local W = {
	mode = "title",          -- title | playing | paused | over
	t = 0, score = 0, best = 0, lines = 0, level = 1, pieces = 0,
	grid = {},               -- grid[y][x] = 0|颜色，y 从 1(顶) 到 BH(底)
	piece = nil,             -- {t=, rot=1..4, x=, y=}：旋转箱左上角
	nextq = {}, bag = {},    -- 7-bag，同 seed 同一局
	grav = 0, lock = 0,      -- 重力累加 / 落地缓冲
	held = {}, rep = {},     -- 手柄按住 + DAS 计时
	rng = 0x2545F491,
}

local function rnd()
	W.rng = (W.rng * 1103515245 + 12345) % 2147483648
	return W.rng / 2147483648
end

local function empty_grid()
	local g = {}

	for y = 1, BH do
		g[y] = {}
		for x = 1, BW do g[y][x] = 0 end
	end
	return g
end

-- 7-bag：每 7 个类型各出一次，体感好、还能复现
local function bag_pull()
	if #W.bag == 0 then
		for _, t in ipairs(ORDER) do W.bag[#W.bag + 1] = t end
		for i = #W.bag, 2, -1 do
			local j = 1 + math.floor(rnd() * i)
			W.bag[i], W.bag[j] = W.bag[j], W.bag[i]
		end
	end
	return table.remove(W.bag, 1)
end

local function fill_next()
	while #W.nextq < 3 do W.nextq[#W.nextq + 1] = bag_pull() end
end

-- ── 3. 规则：碰撞/移动/锁定/消行/推进（玩法全在这段） ────────────────────
local function cells_of(p, rot, dx, dy)
	local src = CELLS[p.t][rot or p.rot]
	local out = {}

	for i, c in ipairs(src) do
		out[i] = { p.x + c[1] + (dx or 0), p.y + c[2] + (dy or 0) }
	end
	return out
end

local function fits(p, rot, dx, dy)
	local src = CELLS[p.t][rot or p.rot]
	local ox, oy = p.x + (dx or 0), p.y + (dy or 0)

	for i = 1, #src do
		local c = src[i]
		local x, y = ox + c[1], oy + c[2]

		if x < 0 or x >= BW or y >= BH then return false end
		if y >= 0 and W.grid[y + 1][x + 1] ~= 0 then return false end
	end
	return true
end

local function try_move(dx)
	local p = W.piece

	if not p or W.mode ~= "playing" then return false end
	if not fits(p, nil, dx, 0) then return false end
	W.dirty = true
	p.x = p.x + dx
	W.lock = 0
	return true
end

-- 简单踢墙：转不进去就左右挪 1/2 格、再上下试一格，够用且不会把方块顶出屏
local KICKS = { { 0, 0 }, { -1, 0 }, { 1, 0 }, { -2, 0 }, { 2, 0 }, { 0, -1 }, { 0, 1 } }
local function try_rot(dir)
	local p = W.piece

	if not p or W.mode ~= "playing" or DEFS[p.t].norot then return false end
	local nr = (p.rot - 1 + dir) % 4 + 1

	for _, k in ipairs(KICKS) do
		if fits(p, nr, k[1], k[2]) then
			p.rot, p.x, p.y = nr, p.x + k[1], p.y + k[2]
			W.lock = 0
			return true
		end
	end
	return false
end

local function drop_one()
	local p = W.piece

	if not p or not fits(p, nil, 0, 1) then return false end
	W.dirty = true
	p.y = p.y + 1
	W.lock = 0
	return true
end

local CLEAR_SCORE = { 100, 300, 500, 800 }      -- 一次消 1/2/3/4 行（下标就是行数）

local function clear_lines()
	local keep, cleared = {}, 0

	for y = BH, 1, -1 do
		local full = true

		for x = 1, BW do
			if W.grid[y][x] == 0 then full = false; break end
		end
		if full then cleared = cleared + 1 else table.insert(keep, 1, W.grid[y]) end
	end
	if cleared == 0 then return 0 end
	local rows = {}                    -- 顶上补 cleared 个空行（直接改 keep 会把老方块覆盖掉）

	for y = 1, cleared do
		rows[y] = {}
		for x = 1, BW do rows[y][x] = 0 end
	end
	for _, r in ipairs(keep) do rows[#rows + 1] = r end
	W.grid = rows
	W.lines = W.lines + cleared
	W.level = math.floor(W.lines / 10) + 1
	W.score = W.score + CLEAR_SCORE[cleared] * W.level
	return cleared
end

local function spawn(t)
	local p = { t = t, rot = 1, x = 3, y = -1 }

	if not fits(p, nil, 0, 0) then          -- 出场就顶住 = 终局
		W.piece = nil
		W.mode = "over"
		W.best = math.max(W.best, W.score)
		return false
	end
	W.piece, W.grav, W.lock = p, 0, 0
	W.pieces = W.pieces + 1
	W.dirty = true
	return true
end

local function lock_piece()
	local p = W.piece

	if not p then return end
	W.dirty = true
	local col = DEFS[p.t].color

	for _, c in ipairs(cells_of(p)) do
		local x, y = c[1], c[2]

		if y >= 0 and y < BH and x >= 0 and x < BW then W.grid[y + 1][x + 1] = col end
	end
	W.piece = nil
	clear_lines()
	fill_next()
	spawn(table.remove(W.nextq, 1))
end

local function reset(seed)
	W.rng = seed or W.rng
	W.mode, W.t, W.score, W.lines, W.level, W.pieces = "playing", 0, 0, 0, 1, 0
	W.grid, W.piece, W.nextq, W.bag = empty_grid(), nil, {}, {}
	W.grav, W.lock, W.held, W.rep = 0, 0, {}, {}
	W.dirty = true
	fill_next()
	spawn(table.remove(W.nextq, 1))
end

local function grav_iv() return math.max(0.055, 0.85 * 0.86 ^ (W.level - 1)) end

-- 按住连发（手柄/长按）：先 DAS 再 repeat，和遥控的离散按键共存
local function das(act, first, rep, dt)
	if not W.held[act] then W.rep[act] = nil; return false end
	local r = W.rep[act]

	if r == nil then W.rep[act] = first; return false end
	r = r - dt
	if r <= 0 then W.rep[act] = rep; return true end
	W.rep[act] = r
	return false
end

local function step(dt)
	if W.mode ~= "playing" then return end
	W.t = W.t + dt
	if not W.piece then return end
	-- 1) 横向 DAS
	if W.held.left and not W.held.right then
		if das("left", 0.16, 0.045, dt) then try_move(-1) end
	elseif W.held.right and not W.held.left then
		if das("right", 0.16, 0.045, dt) then try_move(1) end
	end
	-- 2) 软降连发
	if das("down", 0.09, 0.045, dt) then drop_one() end
	-- 3) 重力
	W.grav = W.grav + dt
	while W.mode == "playing" and W.grav >= grav_iv() do
		W.grav = W.grav - grav_iv()
		drop_one()
	end
	-- 4) 落地缓冲：贴底 0.16 秒内还能左右挪，之后锁死
	if W.piece and not fits(W.piece, nil, 0, 1) then
		W.lock = W.lock + dt
		if W.lock >= 0.16 then lock_piece() end
	else
		W.lock = 0
	end
end

-- ── 4. 输入：只有语义动作，键码映射在 keybd/apps/tetris.lua ──────────────
local function input(action)
	local p = W.piece

	W.dirty = true                     -- 输入一定会改画面（含暂停/结束覆盖层）
	if action == "back" then
		M.quitting = true                  -- 遥控只有 BACK 一个退出键
		return { ok = true, mode = W.mode, quit = true }
	end
	if action == "1" or action == "start" then
		if W.mode == "playing" then W.mode = "paused"
		elseif W.mode == "paused" then W.mode = "playing"
		else reset() end
		return { ok = true, mode = W.mode }
	end
	if action == "ok" then
		if W.mode == "title" or W.mode == "over" then reset()
		elseif W.mode == "paused" then W.mode = "playing"
		elseif W.mode == "playing" and p then     -- 硬降
			local n = 0

			while drop_one() do n = n + 1 end
			W.score = W.score + n * 2
			lock_piece()
		end
		return { ok = true, mode = W.mode }
	end
	if W.mode ~= "playing" then return { ok = false, mode = W.mode } end
	if action == "left" then return { ok = try_move(-1), mode = W.mode } end
	if action == "right" then return { ok = try_move(1), mode = W.mode } end
	if action == "up" or action == "rotate" then return { ok = try_rot(1), mode = W.mode } end
	if action == "x" or action == "rotate_ccw" then return { ok = try_rot(-1), mode = W.mode } end
	if action == "down" then return { ok = drop_one(), mode = W.mode } end
	return { ok = false, mode = W.mode, error = "unknown action: " .. tostring(action) }
end

-- 手柄：SDL GameController 直读，和遥控按键汇到同一个 input()
local HELD = {}
local function pad_pump()
	local now = sdlpad.held()

	for act in pairs(now) do
		W.held[act] = true
		if not HELD[act] then
			HELD[act] = true
			input(act)          -- 按下立刻走一格/转一下，连发交给 §3 的 das
		end
	end
	for act in pairs(HELD) do
		if not now[act] then HELD[act] = nil; W.held[act] = nil; W.rep[act] = nil end
	end
	sdlpad.rescan()             -- 热插拔：没打开时顺手看一眼
end

local function snapshot()
	return {
		mode = W.mode, t = ("%.2f"):format(W.t), score = W.score, lines = W.lines,
		level = W.level, pieces = W.pieces, best = W.best,
		piece = W.piece and W.piece.t or nil,
		px = W.piece and W.piece.x or nil, py = W.piece and W.piece.y or nil,
		rot = W.piece and W.piece.rot or nil,
		next = table.concat(W.nextq, ","),
		stack = #W.grid, driver = M.driver,
	}
end

-- ── 5. 渲染：只把世界画出来，不含任何规则 ────────────────────────────────
-- 观感三件事（改这里不动 §3 的规则）：
--   1) 每格 1 张预烤贴图：外描边 + 顶面高光 + 右/底暗边，格间留 1px 让网格线透出来
--   2) 整块静止底（竖向渐变 + 棋盘底 + 网格 + 右侧两张卡片）烤成**一张全屏贴图**，
--      每帧 1 次 copy_at；方块仍然每格 1 次 copy_src —— 和提速前同一套账
--   3) 右侧面板按列居中排版：卡片 = 下一个 ×3 / 分数（大号）+ 三行小字 + 升级进度条
local function ch(c, k, to)       -- 往白(to=255)或黑(to=0)混 k 比例
	local r, g, b = math.floor(c / 65536) % 256, math.floor(c / 256) % 256, c % 256

	r = math.floor(r + (to - r) * k)
	g = math.floor(g + (to - g) * k)
	b = math.floor(b + (to - b) * k)
	return r * 65536 + g * 256 + b
end

local function lighten(c, k) return ch(c, k, 255) end

local function darken(c, k) return ch(c, k, 0) end

local function mix(a, b, t)       -- 两色之间线性插值
	local ar, ag, ab = math.floor(a / 65536) % 256, math.floor(a / 256) % 256, a % 256
	local br, bg, bb = math.floor(b / 65536) % 256, math.floor(b / 256) % 256, b % 256

	return math.floor(ar + (br - ar) * t) * 65536 + math.floor(ag + (bg - ag) * t) * 256
		+ math.floor(ab + (bb - ab) * t)
end

-- 布局一次算全：棋盘居中、右侧面板按格宽定宽，分辨率变了自己适配
local function geom()
	-- 0.80 而不是 0.86：给棋盘下面两行操作提示留出真实余量（1440p 下约 57px 底边）
	local cell = math.floor(math.min((M.h * 0.80) / BH, (M.w * 0.42) / BW))

	if cell < 8 then cell = 8 end
	local bw, bh = cell * BW, cell * BH
	local gap = math.floor(cell * 1.1)
	local panel = math.floor(cell * 7.2)
	local bx = math.floor((M.w - (bw + gap + panel)) / 2)
	local by = math.floor((M.h - bh) / 2)

	local cs = math.max(8, math.floor(cell * 0.62))        -- 预览格宽
	local fs = math.max(14, math.floor(M.h / 42))
	-- 两张卡片的高度先量出来：下一个（标题 + 3 个预览）/ 分数（大号 + 三行 + 进度条）
	local next_h = math.floor(fs * 1.6 + 3 * (cs * 3 + fs * 0.5) + fs * 0.7)
	local stat_h = math.floor(fs * 10.4)        -- 标题+大号分数+三行+进度条，底留 1 行白
	local gapc = math.max(6, math.floor(cell * 0.7))
	local y0 = math.floor(by + (bh - (next_h + gapc + stat_h)) / 2)

	if y0 < by then y0 = by end
	return {
		cell = cell, bw = bw, bh = bh, bx = bx, by = by, fs = fs,
		px = bx + bw + gap, pw = panel, pcx = bx + bw + gap + math.floor(panel / 2),
		cs = cs, next_h = next_h, stat_h = stat_h,
		gapc = gapc, card_y0 = y0,                 -- 卡片落点：纯算术，缓存命中时也算得出来
	}
end

-- 色块图集：同一个格宽只烤一次，纵向排一行，之后每格 1 次 copy_src。
-- 为什么必须拼图集而不是每种颜色一张贴图：SDL 的 GL renderer 换一次绑定纹理就 flush 一批，
-- 7 种颜色 = 7 批；拼成一张后整帧的方块可能压进一批。
local ATLAS, ATLAS_OK = {}, nil
local COLORS = {}                 -- 图集里的行序（从 DEFS 收集，去重）
do
	local seen = {}

	for _, t in ipairs(ORDER) do
		local c = DEFS[t].color

		if not seen[c] then seen[c] = true; COLORS[#COLORS + 1] = c end
	end
end

local function cell_ops(x, y, c, color)
	-- c 是格宽：1px 留缝（网格线从缝里透出来）+ 外描边 + 主体 + 顶面高光 + 右下暗边
	local o = math.max(1, math.floor(c / 16))          -- 描边厚（1440p 约 3px）
	local sh = math.max(2, math.floor(c * 0.16))        -- 底暗边厚度
	local lwd = math.max(1, math.floor(c * 0.11))       -- 左缘窄高光宽
	local hi = lighten(color, 0.34)

	sdl.fill(ren, x + 1, y + 1, c - 2, c - 2, darken(color, 0.55))            -- 描边
	sdl.fill(ren, x + 1 + o, y + 1 + o, c - 2 - 2 * o, c - 2 - 2 * o, color)  -- 主体
	local ix, iy, iw = x + 1 + o, y + 1 + o, c - 2 - 2 * o

	sdl.fill(ren, ix, iy, iw, math.max(2, math.floor(c * 0.20)), hi)          -- 顶面高光
	sdl.fill(ren, ix, iy, lwd, iw, lighten(color, 0.18))                      -- 左缘高光
	-- 底/右暗边压出体积感（不是纯黑，是同色压暗，免得看着像描了一坨墨）
	sdl.fill(ren, ix, iy + iw - sh, iw, sh, darken(color, 0.34))
	sdl.fill(ren, ix + iw - lwd, iy, lwd, iw, darken(color, 0.26))
end

local function bake_atlas(c)
	local n = #COLORS
	local tex = sdl.create_target(ren, c, c * n)

	if tex == nil then return nil end
	sdl.set_target(ren, tex)
	sdl.clear(ren, 0x000000, 0)
	for i = 1, n do cell_ops(0, (i - 1) * c, c, COLORS[i]) end
	sdl.set_target(ren, nil)
	sdl.set_blend(tex, sdl.BLENDMODE_BLEND)
	local idx = {}

	for i = 1, n do idx[COLORS[i]] = i - 1 end
	return { tex = tex, idx = idx, c = c }
end

local function atlas_for(c)
	local a = ATLAS[c]

	if a then return a end
	if ATLAS_OK == false then return nil end
	a = bake_atlas(c)
	if a == nil then ATLAS_OK = false; return nil end
	-- 窗口/分辨率变过多次（每变一次多一份图集）：清掉旧的，别攒显存
	local n = 0

	for _ in pairs(ATLAS) do n = n + 1 end
	if n >= 3 then
		for _, old in pairs(ATLAS) do sdl.destroy_texture(old.tex) end
		ATLAS = {}
	end
	ATLAS[c] = a
	return a
end

local function put(px, py, c, color)
	local a = atlas_for(c)
	local row = a and a.idx[color]

	if row then sdl.copy_src(ren, a.tex, 0, row * c, c, c, px, py, c, c); return end
	cell_ops(px, py, c, color)      -- 回退（软件 renderer / 不支持 render target / 未知色）
end

-- 整块静止底：竖向渐变 → 棋盘底+网格 → 右侧两张卡片。只在布局变化时重烤。
local CHROME, CHROME_KEY

local function card(x, y, w, h, accent)
	sdl.fill(ren, x, y, w, h, 0x141A24)
	sdl.frame(ren, x, y, w, h, 0x27303F)
	sdl.fill(ren, x + 1, y + 1, w - 2, math.max(2, math.floor(h / 90)), accent or 0x2F3A4C)
end

local function bake_chrome(L)
	local w, h = M.w, M.h
	local tex = sdl.create_target(ren, w, h)

	if tex == nil then return nil end
	sdl.set_target(ren, tex)
	sdl.clear(ren, 0x090C12)
	-- 竖向渐变（24 条，bake 时一次，之后零成本）
	local bands = 24

	for i = 0, bands - 1 do
		sdl.fill(ren, 0, math.floor(h * i / bands), w, math.ceil(h / bands) + 1,
			mix(0x0A0E15, 0x171E2B, i / (bands - 1)))
	end
	-- 棋盘：外框一圈 + 深底 + 网格（网格线只画在棋盘内，边沿不外溢）
	local bx, by, bw, bh, cell = L.bx, L.by, L.bw, L.bh, L.cell
	local pad = math.max(3, math.floor(cell * 0.18))

	sdl.fill(ren, bx - pad, by - pad, bw + pad * 2, bh + pad * 2, 0x111722)
	sdl.frame(ren, bx - pad, by - pad, bw + pad * 2, bh + pad * 2, 0x2A3446)
	sdl.fill(ren, bx, by, bw, bh, 0x0C1017)
	for x = 0, BW do sdl.fill(ren, bx + x * cell, by, 1, bh, 0x1A2130) end
	for y = 0, BH do sdl.fill(ren, bx, by + y * cell, bw, 1, 0x1A2130) end
	-- 右侧两张卡片（高度/起点都在 geom 里算好了）
	card(L.px, L.card_y0, L.pw, L.next_h, 0x2F6D7A)
	card(L.px, L.card_y0 + L.next_h + L.gapc, L.pw, L.stat_h, 0x7A5E2F)
	sdl.set_target(ren, nil)
	return tex
end

local function chrome(L)
	local key = table.concat({ M.w, M.h, L.cell, L.bx, L.by, L.pw, L.cs }, ":")

	if CHROME_KEY ~= key then
		if CHROME then sdl.destroy_texture(CHROME) end
		CHROME_KEY = key
		CHROME = bake_chrome(L)
	end
	if CHROME then sdl.copy_at(ren, CHROME, 0, 0, M.w, M.h); return true end
	return false        -- 不支持 render target：退回纯色底（draw 里补棋盘与网格）
end

local function ghost_y(p)
	local dy = 0

	while fits(p, nil, 0, dy + 1) do dy = dy + 1 end
	return p.y + dy
end

local function draw_panel(L, fs)
	local cs = L.cs
	local y0 = L.card_y0
	-- ── 下一个 ×3 ──
	local ty = y0 + math.floor(fs * 0.8)

	ttf.draw(ren, FONT, "下一个", fs, L.pcx, ty, 0x8F97A6, "center")
	for i, t in ipairs(W.nextq) do
		local py = ty + fs * 1.5 + (i - 1) * (cs * 3 + fs * 0.5)
		local box = DEFS[t].box
		local ox = L.pcx - math.floor(box * cs / 2)

		-- 第一个最亮，后面两个弱化：一眼看出该处理哪个
		for _, c in ipairs(CELLS[t][1]) do
			put(ox + c[1] * cs, py + c[2] * cs, cs, i == 1 and DEFS[t].color or darken(DEFS[t].color, 0.30))
		end
	end
	-- ── 分数 / 消行 / 等级 / 最高 + 升级进度 ──
	local sy = y0 + L.next_h + L.gapc

	ttf.draw(ren, FONT, "分数", fs, L.pcx, sy + math.floor(fs * 0.5), 0x8F97A6, "center")
	ttf.draw(ren, FONT, ("%d"):format(W.score), math.floor(fs * 2.7), L.pcx,
		sy + math.floor(fs * 1.6), 0xF2EEE6, "center")
	local ry = sy + math.floor(fs * 5.0)

	ttf.draw(ren, FONT, ("消行 %d"):format(W.lines), fs, L.pcx, ry, 0xB9C0CC, "center")
	ttf.draw(ren, FONT, ("等级 %d"):format(W.level), fs, L.pcx, ry + fs * 1.3, 0xB9C0CC, "center")
	ttf.draw(ren, FONT, ("最高 %d"):format(W.best), fs, L.pcx, ry + fs * 2.6, 0x7C8492, "center")
	-- 升级进度条：每 10 行一级
	local bw2 = math.floor(L.pw * 0.64)
	local bx2 = L.pcx - math.floor(bw2 / 2)
	local by2 = ry + math.floor(fs * 4.1)
	local bar = math.max(4, math.floor(fs * 0.34))

	sdl.fill(ren, bx2, by2, bw2, bar, 0x1C2431)
	sdl.fill(ren, bx2, by2, math.floor(bw2 * ((W.lines % 10) / 10)), bar, 0x4E8CE8)
end

local function draw()
	if not ren then return end
	local w, h = M.w, M.h
	local L = geom()
	local cell, bw, bh, bx, by = L.cell, L.bw, L.bh, L.bx, L.by
	local fs = L.fs

	sdl.clear(ren, 0x090C12)
	if not chrome(L) then                 -- 不支持 render target 时的兜底
		sdl.fill(ren, bx, by, bw, bh, 0x0C1017)
		for x = 0, BW do sdl.fill(ren, bx + x * cell, by, 1, bh, 0x1A2130) end
		for y = 0, BH do sdl.fill(ren, bx, by + y * cell, bw, 1, 0x1A2130) end
	end
	-- 已落方块
	for y = 1, BH do
		local row = W.grid[y]

		if row then
			for x = 1, BW do
				local c = row[x]

				if c and c ~= 0 then put(bx + (x - 1) * cell, by + (y - 1) * cell, cell, c) end
			end
		end
	end
	-- 当前方块 + 落点幽灵
	local p = W.piece

	if p then
		local gy = ghost_y(p)
		local cells = cells_of(p)      -- 一帧只算一次（原来幽灵和本体各算一次）
		local gc = DEFS[p.t].color

		for _, c in ipairs(cells) do
			if c[2] >= 0 then                 -- 幽灵：同色压暗 + 描边，比原来的细框更醒目
				local gx, gyy = bx + c[1] * cell, by + (gy + (c[2] - p.y)) * cell

				sdl.fill(ren, gx + 2, gyy + 2, cell - 4, cell - 4, darken(gc, 0.62), 70)
				sdl.frame(ren, gx + 2, gyy + 2, cell - 4, cell - 4, lighten(gc, 0.15), 110)
			end
		end
		for _, c in ipairs(cells) do
			if c[2] >= 0 then
				local px, py = bx + c[1] * cell, by + c[2] * cell

				put(px, py, cell, gc)
				-- 本体加一圈亮边：和落定块区分开，余光扫一眼就能找到手里的块
				sdl.frame(ren, px + 1, py + 1, cell - 2, cell - 2, lighten(gc, 0.55), 120)
			end
		end
	end
	-- 面板
	if FONT then
		draw_panel(L, fs)
		-- 底部提示：放棋盘正下方居中，按屏幕余量决定画几行
		local fs2 = math.max(11, math.floor(fs * 0.60))
		local room = h - (by + bh)                       -- 棋盘下方余量
		local need = math.floor(fs2 * 3.0)
		local hy = by + bh + math.max(4, math.floor((room - need) / 2))
		if hy + need > h then hy = math.max(by + bh + 4, h - need) end
		local cxx = math.floor((bx + bx + bw) / 2)

		ttf.draw(ren, FONT, "←/→ 移动 · ↑ 旋转 · ↓ 软降 · OK 直落", fs2, cxx, hy, 0x6A7280, "center")
		ttf.draw(ren, FONT, "X 反转 · 1 暂停 · BACK 退出", fs2, cxx, hy + fs2 * 1.4, 0x6A7280, "center")
		-- 覆盖层（标题/暂停/结束）：字放在卡片里，别飘在黑里
		if W.mode ~= "playing" then
			sdl.fill(ren, 0, 0, w, h, 0x05070B, 205)
			local big = math.floor(fs * 3.2)
			local msg = ({ title = "俄罗斯方块", paused = "暂停",
				over = ("结束 · %d 分"):format(W.score) })[W.mode]
			local sub = ({ title = "OK 开始 · BACK 退出", paused = "OK/1 继续 · BACK 退出",
				over = "OK 重来 · BACK 退出" })[W.mode]
			local cw, chh = math.floor(w * 0.46), math.floor(fs * 12)
			local cx, cyy = math.floor((w - cw) / 2), math.floor(h / 2) - math.floor(chh / 2)

			sdl.fill(ren, cx, cyy, cw, chh, 0x111722, 245)
			sdl.frame(ren, cx, cyy, cw, chh, 0x2A3446)
			ttf.draw(ren, FONT, "俄罗斯方块", big, math.floor(w / 2), cyy + math.floor(fs * 1.6),
				0xF2EEE6, "center")
			ttf.draw(ren, FONT, msg, math.floor(fs * 1.8), math.floor(w / 2),
				cyy + math.floor(fs * 5.4), 0xD8DCE4, "center")
			ttf.draw(ren, FONT, sub, fs, math.floor(w / 2), cyy + math.floor(fs * 8.4),
				0x8F97A6, "center")
			if W.mode == "over" and W.best > 0 then
				ttf.draw(ren, FONT, ("最高 %d"):format(W.best), fs, math.floor(w / 2),
					cyy + math.floor(fs * 10.0), 0x6A7280, "center")
			end
		end
	end
	sdl.present(ren)
end

local function capture(path)
	if not ren then return nil, "无 renderer" end
	draw()   -- 先画再读像素（顺序反了抓到的是上一帧）
	local buf = ffi.new("uint8_t[?]", M.w * M.h * 4)
	local rc = sdl.lib.SDL_RenderReadPixels(ren, nil, sdl.PIXELFORMAT_ABGR8888, buf, M.w * 4)

	if rc ~= 0 then return nil, "readpixels: " .. tostring(sdl.err()) end
	local ok, err = png.save(path, M.w, M.h, buf, M.w * 4)

	return ok and path or nil, err
end

-- 摆一堆方块（截图/演示用；自动化也能拿它验消行）
local STACK_H = { 9, 9, 8, 8, 7, 6, 4 }   -- 从底往上每行摆几格
local function demo_stack()
	local row = BH

	for _, cnt in ipairs(STACK_H) do
		for x = 1, BW do
			if x <= cnt then W.grid[row][x] = ((x + row) % 2 == 0) and DEFS.J.color or DEFS.Z.color end
		end
		row = row - 1
	end
	for _, y in ipairs({ row, row - 1 }) do     -- 顶上两行留洞
		if y and y >= 1 then
			for x = 1, BW do
				if (x + y) % 3 ~= 0 then W.grid[y][x] = DEFS.S.color end
			end
		end
	end
end

-- ── 6. 自检：不建窗，直接验规则（改完规则先跑这个） ──────────────────────
local function selftest()
	local errs, n = {}, 0
	local function ck(name, cond, extra)
		n = n + 1
		if not cond then errs[#errs + 1] = name .. (extra and (" (" .. tostring(extra) .. ")") or "") end
	end
	-- 1) 旋转 4 次回到原状（O 不转）
	for _, t in ipairs(ORDER) do
		local a, b = {}, {}
		local four = CELLS[t][1]
		for _ = 1, 4 do four = rot_cw(four, DEFS[t].box) end
		for _, c in ipairs(CELLS[t][1]) do a[#a + 1] = c[1] .. "," .. c[2] end
		for _, c in ipairs(four) do b[#b + 1] = c[1] .. "," .. c[2] end
		table.sort(a); table.sort(b)
		ck("rot4:" .. t, table.concat(a, "|") == table.concat(b, "|"))
		ck("cellnum:" .. t, #CELLS[t][1] == 4)
	end
	-- 2) 消行 + 计分
	reset(11)
	W.piece = nil
	for x = 1, BW do W.grid[BH][x] = 0x5B8FD9 end
	local n0 = W.score
	local got = clear_lines()
	ck("clear_full_row", got == 1, got)
	ck("clear_score_up", W.score > n0, W.score - n0)
	ck("clear_row_empty", W.grid[BH][1] == 0)
	ck("lines_count", W.lines == 1, W.lines)
	-- 3) 满四行 = 800 * level
	reset(12)
	W.piece = nil
	for y = BH - 3, BH do
		for x = 1, BW do W.grid[y][x] = 0xE8C451 end
	end
	local g4 = clear_lines()
	ck("clear_four", g4 == 4, g4)
	ck("clear_four_score", W.score == 800, W.score)
	-- 4) 边界：撞墙 / 落地 / 踢墙不出界
	reset(13)
	W.piece.x = 0
	ck("wall_left", try_move(-1) == false)
	ck("wall_left_ok", try_move(1) == true)
	W.piece.x = BW - DEFS[W.piece.t].box
	ck("wall_right", try_move(1) == false)
	reset(14)
	for _ = 1, 40 do drop_one() end
	ck("floor", try_move(0) == false or fits(W.piece, nil, 0, 1) == false)
	ck("still_in_board", W.piece.y + 2 <= BH + 1, W.piece.y)
	-- 5) 旋转绝不把方块转出界
	reset(15)
	for _ = 1, 200 do
		try_rot(1)
		local bad = false

		for _, c in ipairs(cells_of(W.piece)) do
			if c[1] < 0 or c[1] >= BW then bad = true end
		end
		ck("rot_in_board", not bad)
	end
	-- 6) 硬降后落地、并且换了新方块
	reset(16)
	local t0, pc0 = W.piece.t, W.pieces
	input("ok")
	ck("harddrop_new_piece", W.pieces == pc0 + 1, W.pieces)
	ck("harddrop_score", W.score > 0, W.score)
	-- 7) 同一 seed 可复现
	local function seq(seed)
		reset(seed)
		local s = {}
		for _ = 1, 12 do s[#s + 1] = bag_pull() end
		return table.concat(s, "")
	end
	ck("seed_repro", seq(99) == seq(99))
	ck("seed_diff", seq(99) ~= seq(100))
	-- 8) 终局：堆满 → mode=over
	reset(17)
	W.piece = nil
	for y = 1, BH do
		for x = 1, BW do W.grid[y][x] = 0x5B8FD9 end
	end
	spawn("T")
	ck("gameover", W.mode == "over", W.mode)
	-- 9) 无头推进 600 步不崩
	reset(18)
	for _ = 1, 600 do step(1 / 60) end
	ck("step600", W.mode ~= nil)
	print(('{"selftest":true,"checks":%d,"fail":%d,"errors":["%s"]}'):format(
		n, #errs, table.concat(errs, '","')))
	os.exit(#errs == 0 and 0 or 1)
end

if SELFTEST then selftest() end

-- ── 7. 无头：只跑规则，不建窗口（自动打一局，看分数/消行） ───────────────
if HEADLESS then
	reset(tonumber(os.getenv("TETRIS_SEED") or "") or 7)
	local n = math.floor(SECS / (1 / 60))

	for i = 1, n do
		if i % 24 == 0 then
			local r = rnd()

			if r < 0.3 then input("left")
			elseif r < 0.6 then input("right")
			elseif r < 0.8 then input("up")
			elseif r < 0.9 then input("down")
			else input("ok") end
		end
		step(1 / 60)
	end
	print(('{"headless":true,"steps":%d,"mode":"%s","score":%d,"lines":%d,"level":%d,"pieces":%d}')
		:format(n, W.mode, W.score, W.lines, W.level, W.pieces))
	os.exit(0)
end

-- ── 8. 真机：建窗上屏 ───────────────────────────────────────────────────
local function open_screen()
	if not sdl.init() then return nil, "SDL_Init: " .. tostring(sdl.err()) end
	local ok, e = ttf.init()

	if not ok then sdl.quit(); return nil, "TTF_Init: " .. tostring(e) end
	if sdl.video_driver() == "KMSDRM" then sdl.set_hint("SDL_HINT_KMSDRM_REQUIRE_DRM_MASTER", "1") end
	local DW, DH = 1280, 720
	local dm = ffi.new("SDL_DisplayMode")
	if sdl.lib.SDL_GetCurrentDisplayMode(0, dm) == 0 and dm.w > 0 then DW, DH = dm.w, dm.h end
	-- 基准要在真分辨率下量（离屏驱动只报 1024x768，不能拿它当 125 的 1440p）
	if BENCH > 0 or CAPTURE then DW, DH = tonumber(os.getenv("TETRIS_W") or "") or 2560,
		tonumber(os.getenv("TETRIS_H") or "") or 1440 end
	local real = not CAPTURE and BENCH == 0
	win = sdl.create_window("tetris", DW, DH, { fullscreen = real, real_mode = real })
	if not win then return nil, "CreateWindow: " .. tostring(sdl.err()) end
	ren = sdl.create_renderer(win, false)
	if not ren then return nil, "CreateRenderer: " .. tostring(sdl.err()) end
	M.w, M.h = sdl.output_size(ren)
	M.driver = sdl.video_driver()
	if M.w ~= DW or M.h ~= DH then
		sdl.destroy(ren, win)
		win = sdl.create_window("tetris", DW, DH, { fullscreen = true })
		ren = sdl.create_renderer(win, false)
		M.w, M.h = sdl.output_size(ren)
	end
	return true
end

local function main()
	local ok, err = open_screen()

	if not ok then io.stderr:write(tostring(err) .. "\n"); return 2 end
	reset(tonumber(os.getenv("TETRIS_SEED") or "") or 7)
	-- 离屏基准：预热 30 帧（字形光栅/纹理缓存建好后再计时），再跑 N 帧报 ms/帧
	if BENCH > 0 then
		if STACK or os.getenv("TETRIS_FULL") then demo_stack() end
		-- 只在基准模式下统计绘制调用次数（monkeypatch，生产路径零开销）
		local calls = { clear = 0, fill = 0, frame = 0, line = 0, copy = 0, copy_at = 0, copy_src = 0, color = 0 }

		for k in pairs(calls) do
			local orig = sdl[k]

			if orig then
				sdl[k] = function(...) calls[k] = calls[k] + 1; return orig(...) end
			end
		end
		for _ = 1, 30 do draw() end
		for k in pairs(calls) do calls[k] = 0 end
		local _ = calls
		local t0 = sdl.ticks()

		for _ = 1, BENCH do draw() end
		local ms = (sdl.ticks() - t0) / BENCH

		io.stderr:write(("bench %dx%d: %.3f ms/frame (%.0f fps) %d 帧 | 调用/帧 "
			.. "clear=%d fill=%d frame=%d line=%d copy_at=%d copy_src=%d color=%d\n")
			:format(M.w, M.h, ms, 1000 / math.max(ms, 0.001), BENCH,
				calls.clear / BENCH, calls.fill / BENCH, calls.frame / BENCH,
				calls.line / BENCH, calls.copy_at / BENCH, calls.copy_src / BENCH, calls.color / BENCH))
		sdl.destroy(ren, win); ttf.quit(); sdl.quit()
		os.remove(SOCK)
		return 0
	end
	if CAPTURE then
		if STACK then demo_stack() end
		sdl.lib.SDL_PumpEvents()
		draw()
		local p, e2 = capture(CAPTURE)

		io.stderr:write(("once: %dx%d -> %s %s\n"):format(M.w, M.h, tostring(p), tostring(e2 or "")))
		sdl.destroy(ren, win); ttf.quit(); sdl.quit()
		os.remove(SOCK)
		return p and 0 or 4
	end
	-- 手柄（可选）：排在 automation 之前，起手先把设备从 keybd 手里要过来
	local _ = sdlpad.open()

	local auto, aerr = automation.start(SOCK, {
		actions = function()
			return { "tetris.start", "tetris.pause", "tetris.reset", "tetris.quit", "nav.back" }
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
			click = { "^tetris%.", "^nav%." },
			keys = { OK = true, ENTER = true, LEFT = true, RIGHT = true, UP = true,
				DOWN = true, BACK = true, ESC = true, MENU = true },
			calls = { "^app%.", "^tetris%." },
		},
		click = function(id)
			return input(({ ["tetris.start"] = "ok", ["tetris.pause"] = "1",
				["tetris.reset"] = "ok", ["tetris.quit"] = "back",
				["nav.back"] = "back" })[id] or "ok")
		end,
		key = function(name)
			if name == "LEFT" then return input("left") end
			if name == "RIGHT" then return input("right") end
			if name == "UP" then return input("up") end
			if name == "DOWN" then return input("down") end
			if name == "BACK" or name == "ESC" then return input("back") end
			if name == "MENU" then return input("1") end
			return input("ok")
		end,
		call = function(fn, args)
			args = args or {}
			if fn == "app.quit" then M.quitting = true; return { ok = true, quit = true } end
			if fn == "app.capture" then
				local p, e3 = capture(args.path or "/tmp/tetris.png")

				return { ok = p ~= nil, path = p, error = e3 }
			end
			if fn == "tetris.reset" then reset(args.seed or nil); return snapshot() end
			if fn == "tetris.step" then
				local n = tonumber(args.n) or 60

				for _ = 1, n do step(1 / 60) end
				return snapshot()
			end
			if fn == "tetris.input" then return input(args.action or "ok") end
			if fn == "tetris.state" then return snapshot() end
			if fn == "tetris.stack" then demo_stack(); return snapshot() end
			if fn == "tetris.grid" then      -- 读整个棋盘（验收消行时最有用）
				local rows = {}

				for y = 1, BH do
					local s = ""

					for x = 1, BW do s = s .. (W.grid[y][x] ~= 0 and "#" or ".") end
					rows[#rows + 1] = s
				end
				return { ok = true, rows = rows }
			end
			return { ok = false, error = "unknown fn: " .. tostring(fn) }
		end,
	})
	if not auto then io.stderr:write("automation: " .. tostring(aerr) .. "\n"); return 5 end

	local frames, last, acc, draws = 0, sdl.ticks(), 0, 0
	local start_ts = sdl.ticks()
	while not M.quitting do
		sdl.lib.SDL_PumpEvents()          -- 不 pump 就等不到 vblank（见文件头坑 2）
		if sdlpad.count > 0 or frames % 60 == 0 then pad_pump() end
		auto:poll()
		local now = sdl.ticks()

		acc = acc + (now - last) / 1000
		last = now
		while acc >= 1 / 60 do step(1 / 60); acc = acc - 1 / 60 end
		if acc > 0.25 then acc = 0 end   -- 卡顿别补帧补到死
		-- 只在画面变化时重画：俄罗斯方块绝大部分帧是静止的（1 级 0.85 秒才落一格），
		-- 每帧无脑重画等于白烧 CPU。前两帧必画 —— 第一轮 present 不上屏（见文件头坑 1）。
		if W.dirty or frames < 2 then
			draw()
			W.dirty = false
			draws = draws + 1
		end
		frames = frames + 1
		if SECS > 0 and (sdl.ticks() - start_ts) / 1000 >= SECS then break end
		sdl.delay(16)
	end
	if os.getenv("TETRIS_PROF") then
		local el = (sdl.ticks() - start_ts) / 1000

		io.stderr:write(("prof: %d 帧 / %.1f 秒，重画 %d 次 (%.1f 次/秒)\n")
			:format(frames, el, draws, draws / math.max(el, 0.001)))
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

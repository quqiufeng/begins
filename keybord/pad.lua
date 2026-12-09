-- pad.lua — 手柄（joystick 设备）→ keybd 的动作名
--
-- 为什么单独一层：遥控器/键盘全是 EV_KEY，一个 code 对一个名字；手柄还有
-- EV_ABS（十字键 HAT、摇杆），它们报的是**绝对状态**（-1/0/1 或 -32768..32767），
-- 同一方向会反复上报同一个值，直接塞进 press() 就会连发一串动作。
-- 所以这里做三件事：识别手柄、把绝对状态翻转成按下/抬起边沿、给摇杆加死区。
--
-- 动作名沿用键盘那套（LEFT/RIGHT/UP/DOWN/OK/BACK/MENU/TL/TR），
-- 好处是 apps/<app>.lua 里的 map 不用为手柄再写一份。
--
-- 检测只看名字，不只看 /proc/bus/input/devices 的 `js0` handler：
-- 盒子上 lite 自己的虚拟鼠标（lite-vmouse）也挂了 js0，按 handler 判会把它
-- 当手柄抓进来，于是鼠标被当成手柄吃掉。

local ffi = require("ffi")

pcall(ffi.cdef, [[
struct pad_absinfo { int32_t value, minimum, maximum, fuzz, flat, resolution; };
int ioctl(int fd, unsigned long req, ...);
]])

local M = {}

M.EV_KEY, M.EV_ABS = 1, 3

-- BTN_* → 动作名。304/305 是老名字 BTN_A/BTN_B，309/308 = X/Y（不同厂商
-- 把 A/B 换过位置，SDL 的 a/b 映射同理，这里按"南=确定、东=返回"取）
M.BTN = {
	[304] = "OK",     -- BTN_SOUTH / BTN_A
	[305] = "BACK",   -- BTN_EAST  / BTN_B
	[307] = "MENU",   -- BTN_NORTH / BTN_X
	[308] = "MENU",   -- BTN_WEST  / BTN_Y
	[310] = "TL",     -- BTN_TL
	[311] = "TR",     -- BTN_TR
	[314] = "MENU",   -- BTN_SELECT
	[315] = "MENU",   -- BTN_START
	-- 很多手柄（尤其 2.4G 山寨货）十字键走 BTN_DPAD_*
	[544] = "UP", [545] = "DOWN", [546] = "LEFT", [547] = "RIGHT",
	-- 拇指摇杆按键
	[317] = "OK", [318] = "BACK",
}

-- ABS 轴 → {负向名, 正向名}。16/17 = HAT0X/HAT0Y（十字键），0/1 = 左摇杆，
-- 3/4 = 右摇杆，2/5 = 扳机（模拟量，也当方向键用：左扳机=TL 语义不直观，跳过）
M.AXIS = {
	[16] = { "LEFT", "RIGHT" },
	[17] = { "UP", "DOWN" },
	[0] = { "LEFT", "RIGHT" },
	[1] = { "UP", "DOWN" },
	[3] = { "LEFT", "RIGHT" },
	[4] = { "UP", "DOWN" },
}

-- 名字里带这些就算手柄；负向匹配（鼠标/键盘/遥控）优先，避免误抓
local NO = { "mouse", "vmouse", "keyboard", "kbd", "consumer control", "meson-ir",
	"xing wei", "touch", "hdmi", "video", "gpio", "power button", "sleep button" }
local YES = { "gamepad", "game pad", "joystick", "controller", "8bitdo", "xbox",
	"dualshock", "dualsense", "playstation", "gamesir", "shanwan", "betop",
	"手柄", "joy-con", "switch pro", "wireless controller" }

local function has(s, list)
	s = (s or ""):lower()

	for _, k in ipairs(list) do
		if s:find(k, 1, true) then return true end
	end
	return false
end

function M.is_pad(dev)
	-- dev 可能是 evdev.scan() 的条目（{name=,handlers=}），也可能直接是名字串
	if type(dev) == "string" then dev = { name = dev } end
	if type(dev) ~= "table" then return false end
	local name = tostring(dev.name or "")

	if has(name, NO) then return false end
	if has(name, YES) then return true end
	-- 名字不认识时退回 handler：有 jsN 且不是鼠标类。
	-- evdev.scan() 的 handlers 是 /proc 里那一整串（"event3 js0"），不是数组，
	-- 早先按数组 ipairs 直接 bad argument #1 to 'ipairs' 把 keybd 打成崩溃重启循环。
	local hs = dev.handlers

	if type(hs) == "string" then hs = { hs } elseif type(hs) ~= "table" then hs = {} end
	for _, h in ipairs(hs) do
		if tostring(h):match("%f[%w]js%d") then return true end
	end
	return false
end

-- 摇杆死区：先问驱动要量程（EVIOCGABS），问不到就按 -32768..32767 猜。
-- 死区取量程 30%（按下）与 18%（放开）双阈值，摇杆在中位抖动时不会连发。
function M.absinfo(fd, code)
	local buf = ffi.new("struct pad_absinfo")

	if fd and ffi.C.ioctl(fd, 0x80184540 + code, buf) == 0 then
		return { min = buf.minimum, max = buf.maximum, flat = buf.flat }
	end
	return nil
end

function M.new(fd)
	return { hat = {}, axis = {}, rng = {}, fd = fd }
end

local function push(out, name, val)
	out[#out + 1] = { name, val }
end

-- 翻译一个事件。返回 { {名字,值}, ... }（0~2 条）：HAT 从一个方向直接翻到
-- 另一个方向时要先抬旧方向再按新方向，一条事件出两条动作。
-- st 是每设备状态（M.new()），负责边沿判定与死区迟滞。
function M.translate(st, type, code, val)
	local out = {}

	if type == M.EV_KEY then
		local name = M.BTN[code]

		if not name then return out end
		if val == 2 then val = 1 end          -- 设备自动重复：手柄不用连发
		push(out, name, val ~= 0 and 1 or 0)
		return out
	end
	if type ~= M.EV_ABS then return out end

	local dirs = M.AXIS[code]

	if not dirs then return out end

	local cur = 0
	if val < 0 then cur = -1 elseif val > 0 then cur = 1 end

	-- HAT（16/17）本身就是 -1/0/1，不需要死区；摇杆要
	if code ~= 16 and code ~= 17 then
		local rng = st.rng[code]

		if not rng then rng = M.absinfo(st.fd, code) or { min = -32768, max = 32767, flat = 0 } end
		local lo, hi = rng.min, rng.max
		local span = (hi - lo) > 0 and (hi - lo) or 1
		local base = math.min(math.abs(math.max(lo, 0)), math.abs(math.min(hi, 0)))  -- 中位
		local down = base + span * 0.30
		local up = base + span * 0.18

		st.rng[code] = rng

		local prev = st.axis[code] or 0

		if val >= down then cur = 1
		elseif val <= -down then cur = -1
		elseif math.abs(val) <= up then cur = 0
		else cur = prev end                    -- 迟滞：18%~30% 之间保持原状
	end

	local prev = st.hat[code] or 0

	if cur == prev then return out end
	st.hat[code] = cur
	if prev ~= 0 then push(out, dirs[prev < 0 and 1 or 2], 0) end
	if cur ~= 0 then push(out, dirs[cur < 0 and 1 or 2], 1) end
	return out
end

return M

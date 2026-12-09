-- util/sdlpad.lua — SDL2 GameController → 语义动作（直出 app 用手柄）
--
-- 为什么要有这一层：
--   1) keybd 默认 grab 所有输入设备（包括手柄），它读到 ABS/BTN 之后翻成
--      LEFT/OK 之类的动作名发给 app。这套对桌面/阅读器/播放器够用，但游戏
--      要的是"按住左就连续左"，摇杆要模拟量，还需要热插拔 —— 让 keybd 中转
--      这些都是多余的一跳。
--   2) 所以游戏起来第一件事是往 keybd 控制口发 {"cmd":"pad","on":false}，
--      把 /dev/input/event* 的手柄设备让出来（keybd 会 close 掉，grab 随之解除），
--      退出时再 on:true 收回去。keybd 没在跑 / 没接手柄也不报错，游戏照样能
--      走按键路径（keybd 翻的动作名会通过游戏自己的自动化口进来）。
--
-- 只依赖 ffi.sdl2 已经载好的 libSDL2，不新的 dlopen。
-- 手感参数（死区/触发阈值）都在下面的常量里，别散到各处：
--   STICK_DZ = 0.30   推杆超过 30% 才算方向（低于 18% 才放开，迟滞）
--   TRIG_DZ  = 0.50   扳机按到一半算按下

local ffi = require("ffi")
local sdl = require("ffi.sdl2")

pcall(ffi.cdef, [[
typedef struct SDL_GameController SDL_GameController;
typedef struct SDL_Joystick SDL_Joystick;
int SDL_InitSubSystem(uint32_t flags);
void SDL_QuitSubSystem(uint32_t flags);
int SDL_NumJoysticks(void);
int SDL_IsGameController(int index);
SDL_GameController *SDL_GameControllerOpen(int index);
const char *SDL_GameControllerName(SDL_GameController *gc);
int SDL_GameControllerGetAttached(SDL_GameController *gc);
const char *SDL_GameControllerNameForIndex(int index);
int SDL_GameControllerGetButton(SDL_GameController *gc, int button);
int16_t SDL_GameControllerGetAxis(SDL_GameController *gc, int axis);
void SDL_GameControllerUpdate(void);
void SDL_GameControllerClose(SDL_GameController *gc);
]])

local lib = sdl.lib
local M = {}

local INIT_JOYSTICK, INIT_GAMECONTROLLER = 0x200, 0x2000

-- SDL_CONTROLLER_BUTTON_*
local B = {
	A = 0, B = 1, X = 2, Y = 3, BACK = 4, GUIDE = 5, START = 6,
	LSTICK = 7, RSTICK = 8, LSHOULDER = 9, RSHOULDER = 10,
	DPUP = 11, DPDOWN = 12, DPLEFT = 13, DPRIGHT = 14,
}

-- SDL_CONTROLLER_AXIS_*
local A = { LX = 0, LY = 1, RX = 2, RY = 3, TLEFT = 4, TRIGHT = 5 }

-- 一个实体键 → 一个语义动作。动作名和 keybd/apps/<app>.lua 的 map 指同一套名字，
-- 游戏里 input(action) 不用分"这是手柄还是遥控"。
local BTN_ACT = {
	[B.A] = "ok", [B.B] = "back", [B.X] = "x", [B.Y] = "y",
	[B.START] = "start", [B.BACK] = "select", [B.GUIDE] = "select",
	[B.LSTICK] = "lstick", [B.RSTICK] = "rstick",
	[B.LSHOULDER] = "l", [B.RSHOULDER] = "r",
	[B.DPUP] = "up", [B.DPDOWN] = "down", [B.DPLEFT] = "left", [B.DPRIGHT] = "right",
}

M.STICK_DZ, M.TRIG_DZ = 0.30, 0.50
M.count, M.name, M.state = 0, "", "closed"

local gc          -- 当前打开的 SDL_GameController*
local axes = {}   -- 上一帧各轴方向（-1/0/1），做迟滞用

-- 让 keybd 把手柄设备让出/收回。keybd 不在跑不算错（返回 nil, "no keybd"）。
local function keybd_pad(on, sockpath)
	local ok, sock = pcall(require, "sock")

	if not ok then return nil, "no sock module" end
	local path = sockpath or os.getenv("KEYBD_SOCK") or "/tmp/keybd.sock"
	local sockfile = io.open(path, "r")

	if not sockfile then return nil, "no keybd" end
	sockfile:close()
	local body = ('{"cmd":"pad","on":%s}'):format(on and "true" or "false")
	local r = sock.req(path, body, 600, true)

	if not r then return nil, "no reply" end
	return r
end

M.keybd_pad = keybd_pad

function M.open(opts)
	opts = opts or {}
	if gc then return M.count end
	if opts.release ~= false then keybd_pad(false, opts.sock) end
	M.state = "init"
	if lib.SDL_InitSubSystem(bit.bor(INIT_JOYSTICK, INIT_GAMECONTROLLER)) ~= 0 then
		M.state = "no SDL joystick: " .. tostring(sdl.err())
		return 0
	end
	M.rescan()
	return M.count
end

-- 热插拔：每帧都可以调，只有没有打开时才去枚举（枚举很便宜，但没必要每帧）
function M.rescan()
	if gc then return M.count end
	local n = tonumber(lib.SDL_NumJoysticks()) or 0

	for i = 0, n - 1 do
		if lib.SDL_IsGameController(i) ~= 0 then
			local h = lib.SDL_GameControllerOpen(i)

			if h ~= nil then
				gc = h
				M.count = 1
				M.name = ffi.string(lib.SDL_GameControllerName(h) or "controller")
				M.state = "open"
				axes = {}
				return M.count
			end
		end
	end
	M.count, M.state = 0, n > 0 and "有 joystick 但不是 gamecontroller" or "没接手柄"
	return 0
end

-- 当前按住的语义动作集合：{ left=true, ok=true, ... }
-- 游戏自己用「上一帧集合」做边沿判定（要"按一下转一次"就靠它）。
function M.held()
	local t = {}

	if gc == nil or lib.SDL_GameControllerGetAttached(gc) == 0 then
		if gc ~= nil then
			lib.SDL_GameControllerClose(gc)
			gc, M.count, M.state = nil, 0, "拔出"
		end
		return t
	end
	lib.SDL_GameControllerUpdate()
	for code, act in pairs(BTN_ACT) do
		if lib.SDL_GameControllerGetButton(gc, code) ~= 0 then t[act] = true end
	end
	-- 左摇杆 = 方向键（十字键已单独映射上面）；右摇杆留给游戏自己用
	local ax, ay = lib.SDL_GameControllerGetAxis(gc, A.LX), lib.SDL_GameControllerGetAxis(gc, A.LY)

	if math.abs(ax) / 32768 >= M.STICK_DZ then
		local d = ax < 0 and -1 or 1
		t[d < 0 and "left" or "right"] = true
		axes.stick_x = d
	elseif math.abs(ax) / 32768 <= M.STICK_DZ * 0.6 then
		axes.stick_x = 0
	elseif axes.stick_x and axes.stick_x ~= 0 then
		t[axes.stick_x < 0 and "left" or "right"] = true
	end
	if math.abs(ay) / 32768 >= M.STICK_DZ then
		local d = ay < 0 and -1 or 1
		t[d < 0 and "up" or "down"] = true
		axes.stick_y = d
	elseif math.abs(ay) / 32768 <= M.STICK_DZ * 0.6 then
		axes.stick_y = 0
	elseif axes.stick_y and axes.stick_y ~= 0 then
		t[axes.stick_y < 0 and "up" or "down"] = true
	end
	-- 扳机：过一半算按下（右扳机 = 硬降，游戏自己决定要不要用）
	if lib.SDL_GameControllerGetAxis(gc, A.TRIGHT) / 32768 >= M.TRIG_DZ then t.rtrig = true end
	if lib.SDL_GameControllerGetAxis(gc, A.TLEFT) / 32768 >= M.TRIG_DZ then t.ltrig = true end
	-- 右摇杆：只给"点一下"的动作（很多手柄右摇杆容易误触，不映射方向）
	M.rx = lib.SDL_GameControllerGetAxis(gc, A.RX)
	M.ry = lib.SDL_GameControllerGetAxis(gc, A.RY)
	return t
end

function M.close(opts)
	opts = opts or {}
	if gc ~= nil then
		lib.SDL_GameControllerClose(gc)
		gc, M.count = nil, 0
	end
	if M.state ~= "closed" then
		lib.SDL_QuitSubSystem(bit.bor(INIT_JOYSTICK, INIT_GAMECONTROLLER))
		M.state = "closed"
	end
	-- 退出时把手柄还给 keybd，否则桌面/阅读器的遥控一下就全哑了
	if opts.regrab ~= false then keybd_pad(true, opts.sock) end
end

return M

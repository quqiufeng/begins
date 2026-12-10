-- vmouse.lua —— uinput 虚拟指针/键盘的 LuaJIT+FFI 实现库（vmoused.lua / wxmouse.lua 共用）
--
-- 为什么不是 .py：这台机器上要动指针的脚本就在关键路径上（点微信登录、点聊天、
-- 输入搜索词），每次 fork 一个 python3 解释器 + fcntl + struct 打包，代价远大于
-- 直接 FFI 写 24 字节的 input_event。
--
-- 老 py 版两个文件各写一份 uinput 逻辑，一个对一个错（都在真机上量过）：
--
--   vmoused.py   偏移算对了：uinput_user_dev 里 absmax 在 92，它写了 OFF_ABSMAX=92；
--                走 legacy 整块 write，内核照收。EVIOCGABS 实测
--                ABS_X 0..2559 / ABS_Y 0..1439，坐标系正确。
--                这台机器上真正能干活的指针通路就是它。
--
--   wxmouse.py   偏移全错，实测废掉：
--                  struct.pack_into('<HHHH', buf, 0, ...)  把 input_id 写到偏移 0，
--                  覆盖 name[80]；name 写到 8；absmax 写到 88 —— 那是
--                  ff_effects_max 的位置。于是
--                     内核看到的设备名 = 单个字节 0x03（C 字符串在第 2 字节被截断）
--                     EVIOCGABS: ABS_X min=0 max=0，ABS_Y min=0 max=2560
--                  即横轴范围为零（libinput 归一化除以 0，指针永远在最左），
--                  纵轴按 2560 缩放（屏幕高只有 1439，落点偏下）。
--                  wxmouse.py 之所以"看起来能点"，是因为 vmoused.py 常驻设备在
--                  同一个 seat 上顶着 —— 事件的功劳根本不是它自己的。
--
-- 本库走 UAPI 正路：UI_DEV_SETUP(struct uinput_setup) 命名，
-- UI_ABS_SETUP(struct uinput_abs_setup) 逐轴声明 absinfo，再 UI_DEV_CREATE。
-- 实测同一套环境里 EVIOCGABS 出 ABS_X 0..2559 / ABS_Y 0..1439，名字完整。
--
-- 用法：
--   local V = dofile(scriptdir .. "/vmouse.lua")
--   local d = V.device{ name = "lite-vmouse", W = 2560, H = 1440,
--                       button = true, keys = true, wheel = true }
--   d:move(x, y); d:press(V.BTN_LEFT); d:type("hello"); d:close()
--
-- 常量表 V.BTN_LEFT / V.BTN_RIGHT / V.KC['a'] … 与 evdev 一致。

local ffi = require("ffi")
local C = ffi.C

ffi.cdef [[
typedef unsigned long uintptr_t;

struct input_event {
  long tv_sec; long tv_usec;
  unsigned short type; unsigned short code; int value;
};
struct input_id {
  unsigned short bustype; unsigned short vendor;
  unsigned short product; unsigned short version;
};
struct input_absinfo {
  int value; int minimum; int maximum; int fuzz; int flat; int resolution;
};
struct uinput_setup {
  struct input_id id;
  char name[80];
  unsigned int ff_effects_max;
};
struct uinput_abs_setup {
  unsigned short code;
  struct input_absinfo absinfo;
};

int open(const char *path, int flags, ...);
int close(int fd);
long write(int fd, const void *buf, unsigned long n);
int ioctl(int fd, unsigned long request, unsigned long arg);
int usleep(unsigned int usec);
int nanosleep(const void *req, void *rem);
]]

local V = {}

--------------------------------------------------------------------- 常量

V.EV_SYN, V.EV_KEY, V.EV_REL, V.EV_ABS = 0, 1, 2, 3
V.SYN_REPORT = 0
V.REL_WHEEL  = 0x08
V.BTN_LEFT, V.BTN_RIGHT = 0x110, 0x111
V.ABS_X, V.ABS_Y = 0x00, 0x01
V.INPUT_PROP_POINTER, V.INPUT_PROP_ABSOLUTE = 0x00, 0x01
V.BUS_USB = 0x03

local O_WRONLY = 1
local UI_DEV_CREATE, UI_DEV_DESTROY = 0x5501, 0x5502
local UI_DEV_SETUP   = 0x405c5503   -- _IOW('U', 3, struct uinput_setup)     92 字节
local UI_ABS_SETUP   = 0x401c5504   -- _IOW('U', 4, struct uinput_abs_setup) 28 字节
local UI_SET_EVBIT, UI_SET_KEYBIT, UI_SET_RELBIT, UI_SET_ABSBIT, UI_SET_PROPBIT =
  0x40045564, 0x40045565, 0x40045566, 0x40045567, 0x4004556e

--------------------------------------------------------------------- 键位表

-- ASCII -> evdev keycode（US 布局，和 py 版逐条一致）
local KC = {
  a=30,b=48,c=46,d=32,e=18,f=33,g=34,h=35,i=23,j=36,k=37,l=38,
  m=50,n=49,o=24,p=25,q=16,r=19,s=31,t=20,u=22,v=47,w=17,x=45,
  y=21,z=44,
  ['1']=2,['2']=3,['3']=4,['4']=5,['5']=6,['6']=7,['7']=8,['8']=9,['9']=10,['0']=11,
  ['-']=12,['=']=13,['[']=26,[']']=27,['\\']=43,[';']=39,["'"]=40,['`']=41,
  [',']=51,['.']=52,['/']=53,[' ']=57,['\n']=28,
}
V.KC = KC
V.KC_LEFTCTRL, V.KC_LEFTSHIFT, V.KC_ENTER = 29, 42, 28
V.KC_LEFTALT = 56

-- 需要按住 shift 的字符 -> 本体
local SHIFTED = {
  ['!']='1',['@']='2',['#']='3',['$']='4',['%']='5',['^']='6',['&']='7',['*']='8',
  ['(']='9',[')']='0',['_']='-',['+']='=',['{']='[',['}']=']',['|']='\\',
  [':']=';',['"']="'",['<']=',',['>']='.',['?']='/',['~']='`',
}

--------------------------------------------------------------------- 小工具

local function sleep(s)
  if s and s > 0 then C.usleep(math.floor(s * 1e6 + 0.5)) end
end
V.sleep = sleep

local Dev = {}
Dev.__index = Dev
V.Dev = Dev

function Dev:ev(t, c, v)
  local e = ffi.new("struct input_event")
  e.tv_sec, e.tv_usec = 0, 0
  e.type, e.code, e.value = t, c, v
  return C.write(self.fd, e, ffi.sizeof(e))
end

local function syn(self)
  self:ev(V.EV_SYN, V.SYN_REPORT, 0)
end

--------------------------------------------------------------------- 建设备

-- opts: name(string) W,H(number) pointer(bool) button(bool) keys(bool) wheel(bool)
--       delay(number 建后等待，默认 0.35s；设备刚建就发事件会被丢)
function V.device(opts)
  opts = opts or {}
  local W, H = opts.W or 2560, opts.H or 1440
  local want_pointer = opts.pointer ~= false
  local want_button  = opts.button ~= false
  local want_keys    = opts.keys   ~= false
  local want_wheel   = opts.wheel  ~= false

  local fd = C.open("/dev/uinput", O_WRONLY)
  if fd < 0 then return nil, "打不开 /dev/uinput（要 root）" end

  local self = setmetatable({ fd = fd, W = W, H = H }, Dev)

  -- EV 位
  C.ioctl(fd, UI_SET_EVBIT, V.EV_KEY)
  if want_pointer then
    C.ioctl(fd, UI_SET_EVBIT, V.EV_ABS)
    C.ioctl(fd, UI_SET_PROPBIT, V.INPUT_PROP_POINTER)
    C.ioctl(fd, UI_SET_PROPBIT, V.INPUT_PROP_ABSOLUTE)
    C.ioctl(fd, UI_SET_ABSBIT, V.ABS_X)
    C.ioctl(fd, UI_SET_ABSBIT, V.ABS_Y)
  end
  if want_wheel then
    C.ioctl(fd, UI_SET_EVBIT, V.EV_REL)
    C.ioctl(fd, UI_SET_RELBIT, V.REL_WHEEL)
  end

  -- KEY 位：整张 ASCII 表 + 修饰键 + 鼠标键，全开。
  -- 少开一位的后果不是报错，是那个键静默不生效 —— 宁可开全。
  if want_keys then
    local seen = {}
    for _, code in pairs(KC) do
      if not seen[code] then seen[code] = true C.ioctl(fd, UI_SET_KEYBIT, code) end
    end
    for _, code in ipairs({ V.KC_LEFTCTRL, V.KC_LEFTSHIFT, V.KC_LEFTALT, 15, 1, 14, 111 }) do
      if not seen[code] then seen[code] = true C.ioctl(fd, UI_SET_KEYBIT, code) end
    end
    -- 方向键/编辑键也必须开位：uinput 里设备没声明过的 keybit，内核**静默丢弃**，
    -- 上层连 exec 都还报 ok，比报错难查十倍。
    -- 2026-12-10 16:1x 实测：右键菜单打开后 UP×9 / DOWN×2，三次截图逐字节相同；
    -- 同一条通道的 ESC(1)/TAB(15)/BACKSPACE(14)/字母全部生效 —— 检查发现
    -- NAMED_KEY 里明明有 UP=103，但这个设备从没 UI_SET_KEYBIT 过 103。
    -- 不再一个个挑，键盘键码 1..127 整段开。
    for code = 1, 127 do
      if not seen[code] then seen[code] = true C.ioctl(fd, UI_SET_KEYBIT, code) end
    end
  end
  if want_button then
    C.ioctl(fd, UI_SET_KEYBIT, V.BTN_LEFT)
    C.ioctl(fd, UI_SET_KEYBIT, V.BTN_RIGHT)
  end

  -- absinfo：逐轴声明范围，这是老 py 版错得最离谱的地方
  if want_pointer then
    ffi.cdef("")  -- no-op，保持 cdef 已加载
    local ok_struct = ffi.sizeof("struct uinput_abs_setup") == 28
    if ok_struct then
      for _, axis in ipairs({ { V.ABS_X, W - 1 }, { V.ABS_Y, H - 1 } }) do
        local a = ffi.new("struct uinput_abs_setup[1]")
        a[0].code = axis[1]
        a[0].absinfo.value = 0
        a[0].absinfo.minimum = 0
        a[0].absinfo.maximum = axis[2]
        a[0].absinfo.fuzz = 0
        a[0].absinfo.flat = 0
        a[0].absinfo.resolution = 0
        C.ioctl(fd, UI_ABS_SETUP, ffi.cast("uintptr_t", a))
      end
    else
      C.close(fd)
      return nil, "struct uinput_abs_setup 大小不是 28（ffi 布局异常）"
    end
  end

  local setup = ffi.new("struct uinput_setup[1]")
  setup[0].id.bustype = V.BUS_USB
  setup[0].id.vendor = 0x1234
  setup[0].id.product = 0x5678
  setup[0].id.version = 1
  local name = opts.name or "lite-vmouse"
  ffi.copy(setup[0].name, name, #name)
  setup[0].ff_effects_max = 0
  local rc = C.ioctl(fd, UI_DEV_SETUP, ffi.cast("uintptr_t", setup))
  if rc < 0 then
    C.close(fd)
    return nil, "UI_DEV_SETUP 失败 rc=" .. tostring(rc)
  end
  if C.ioctl(fd, UI_DEV_CREATE, 0) < 0 then
    C.close(fd)
    return nil, "UI_DEV_CREATE 失败"
  end

  sleep(opts.delay or 0.35)
  self.name = name
  return self
end

--------------------------------------------------------------------- 指针

function Dev:move(x, y, gap)
  if not self.W then return end
  x = math.max(0, math.min(self.W - 1, math.floor(x + 0.5)))
  y = math.max(0, math.min(self.H - 1, math.floor(y + 0.5)))
  self:ev(V.EV_ABS, V.ABS_X, x)
  self:ev(V.EV_ABS, V.ABS_Y, y)
  syn(self)
  sleep(gap or 0.12)
  return x, y
end

function Dev:press(button, gap)
  button = button or V.BTN_LEFT
  self:ev(V.EV_KEY, button, 1) syn(self)
  sleep(gap or 0.09)
  self:ev(V.EV_KEY, button, 0) syn(self)
  sleep(0.06)
end

function Dev:click(x, y)
  self:move(x, y, 0.10)
  self:press(V.BTN_LEFT)
end

function Dev:dclick(x, y)
  self:move(x, y, 0.10)
  self:press(V.BTN_LEFT, 0.06)
  self:press(V.BTN_LEFT, 0.06)
end

function Dev:right(x, y)
  self:move(x, y, 0.10)
  self:press(V.BTN_RIGHT)
end

-- 拖拽要按下和抬起分开，中间才谈得上移动。
function Dev:down(button)
  button = button or V.BTN_LEFT
  self:ev(V.EV_KEY, button, 1) syn(self)
end

function Dev:up(button)
  button = button or V.BTN_LEFT
  self:ev(V.EV_KEY, button, 0) syn(self)
end

-- 按下 -> 移到终点 -> 抬起。中间多给几帧，微信截图层的选区跟得上。
function Dev:drag(x1, y1, x2, y2)
  self:move(x1, y1, 0.15)
  self:down(V.BTN_LEFT)
  sleep(0.15)
  local steps = 8
  for i = 1, steps do
    local t = i / steps
    self:move(x1 + (x2 - x1) * t, y1 + (y2 - y1) * t, 0.04)
  end
  sleep(0.20)
  self:up(V.BTN_LEFT)
  sleep(0.15)
end

-- Alt+某键：微信截图是 Alt+A，别拿 Shift 的逻辑套
function Dev:alt(code)
  self:ev(V.EV_KEY, V.KC_LEFTALT, 1) syn(self)
  sleep(0.04)
  self:ev(V.EV_KEY, code, 1) syn(self)
  sleep(0.06)
  self:ev(V.EV_KEY, code, 0) syn(self)
  sleep(0.04)
  self:ev(V.EV_KEY, V.KC_LEFTALT, 0) syn(self)
  sleep(0.04)
end

-- n>0 向下滚 n 格，n<0 向上
function Dev:wheel(x, y, n)
  n = n or 1
  self:move(x, y, 0.08)
  local step = n > 0 and 1 or -1
  for _ = 1, math.abs(n) do
    self:ev(V.EV_REL, V.REL_WHEEL, step)
    syn(self)
    sleep(0.05)
  end
end

--------------------------------------------------------------------- 键盘

function Dev:tap(code, shift, gap)
  if shift then
    self:ev(V.EV_KEY, V.KC_LEFTSHIFT, 1) syn(self)
    sleep(0.02)
  end
  self:ev(V.EV_KEY, code, 1) syn(self)
  sleep(gap or 0.03)
  self:ev(V.EV_KEY, code, 0) syn(self)
  sleep(0.03)
  if shift then
    self:ev(V.EV_KEY, V.KC_LEFTSHIFT, 0) syn(self)
    sleep(0.02)
  end
end

function Dev:type(text)
  for i = 1, #text do
    local ch = text:sub(i, i)
    local shift = false
    if SHIFTED[ch] then
      ch, shift = SHIFTED[ch], true
    elseif ch:match("%u") then
      ch, shift = ch:lower(), true
    end
    local code = KC[ch]
    if code then self:tap(code, shift) end
  end
end

function Dev:enter() self:tap(V.KC_ENTER, false, 0.10) end

function Dev:close()
  if self.fd and self.fd >= 0 then
    C.ioctl(self.fd, UI_DEV_DESTROY, 0)
    C.close(self.fd)
    self.fd = -1
  end
end

return V

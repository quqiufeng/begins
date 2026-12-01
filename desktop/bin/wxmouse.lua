#!/opt/reader/bin/luajit
-- wxmouse.lua —— 单发虚拟鼠标/键盘（LuaJIT + FFI，取代 wxmouse.py）
--
-- 两条路径，自动挑：
--   ① 常驻 vmoused.lua 在跑 → 把指令追加到 /tmp/vmouse.cmd，等它吃完就返回。
--      设备是热的，点击立刻生效，不用再等 0.35s 建设备 + 热插拔。
--   ② 没有常驻 → 自己建一个设备，做完就 UI_DEV_DESTROY。
--
-- 用法：
--   wxmouse.lua move X Y
--   wxmouse.lua click X Y            左键单击
--   wxmouse.lua click X Y r          右键（兼容 py 版的第三个参数）
--   wxmouse.lua dclick X Y           双击
--   wxmouse.lua right X Y            右键
--   wxmouse.lua wheel X Y N          N>0 向下，N<0 向上
--   wxmouse.lua type TEXT            键入 ASCII
--   wxmouse.lua enter                回车
--   wxmouse.lua --direct click X Y   强制走自建设备（排错用）
--
-- 坐标是 2560x1440 真实像素，1:1。
-- 退出码：0 成功 / 2 参数错 / 3 设备建不出来 / 4 指令投出去但没人执行

local ffi = require("ffi")
local C = ffi.C

local SCRIPT = (arg and arg[0] or "wxmouse.lua"):match("^(.*)/") or "."
local V = assert(loadfile(SCRIPT .. "/vmouse.lua"))()

ffi.cdef [[
int access(const char *path, int mode);
]]

local W, H = 2560, 1440
local CMD = os.getenv("VM_CMD") or "/tmp/vmouse.cmd"

local argv, direct = {}, false
for i = 1, #arg do
  if arg[i] == "--direct" then direct = true else argv[#argv + 1] = arg[i] end
end

local function die(code, msg)
  io.stderr:write("wxmouse: " .. msg .. "\n")
  os.exit(code)
end

local USAGE = [[用法: wxmouse.lua move|click|dclick|right|wheel X Y [N] | type TEXT | enter
       wxmouse.lua --direct ...  强制自建设备]]

--------------------------------------------------------------------- 拼一行指令

local line
local verb = argv[1] or ""
if verb == "type" then
  local text = table.concat(argv, " ", 2)
  if text == "" then die(2, USAGE) end
  line = "type " .. text
elseif verb == "enter" then
  line = "enter"
else
  local x, y = tonumber(argv[2]), tonumber(argv[3])
  if not verb or not x or not y then die(2, USAGE) end
  x, y = math.floor(x + 0.5), math.floor(y + 0.5)
  if verb == "click" then
    line = (argv[4] == "r" and "right" or "click") .. (" %d %d"):format(x, y)
  elseif verb == "move" or verb == "dclick" or verb == "right" then
    line = ("%s %d %d"):format(verb, x, y)
  elseif verb == "wheel" then
    line = ("wheel %d %d %d"):format(x, y, tonumber(argv[4]) or 1)
  else
    die(2, "不认识的动词 " .. verb .. "\n" .. USAGE)
  end
end

--------------------------------------------------------------------- ① 交给常驻

local function daemon_alive()
  local p = io.popen("pgrep -f 'vmoused.lua' 2>/dev/null | head -1")
  if not p then return false end
  local pid = p:read("*a") or ""
  p:close()
  return pid:match("%d+") ~= nil
end

local function send_to_daemon()
  local f = io.open(CMD, "a")
  if not f then return false end
  f:write(line .. "\n")
  f:close()

  -- 轮询等队列被吃干净（vmoused 一轮 0.1s 级，正常 0.2~1s 内清空）
  for _ = 1, 80 do
    V.sleep(0.05)
    local g = io.open(CMD, "r")
    if g then
      local left = g:read("*a") or ""
      g:close()
      if left:match("^%s*$") then return true end
    else
      return true            -- 文件被删/重建，视作已消费
    end
  end
  return false
end

if not direct and daemon_alive() then
  if send_to_daemon() then
    print("ok (via vmoused)")
    os.exit(0)
  end
  io.stderr:write("wxmouse: vmoused 没吃指令，改走自建设备\n")
end

--------------------------------------------------------------------- ② 自建设备

local dev, err = V.device{ name = "lite-vmouse", W = W, H = H, delay = 0.35,
                           pointer = true, button = true, keys = true, wheel = true }
if not dev then die(3, "设备创建失败：" .. tostring(err)) end

local ok, e = pcall(function()
  if verb == "type" then
    dev:type(line:sub(6))
  elseif verb == "enter" then
    dev:enter()
  else
    local a = argv
    local x, y = tonumber(a[2]), tonumber(a[3])
    if verb == "move" then
      dev:move(x, y)
    elseif verb == "click" then
      if a[4] == "r" then dev:right(x, y) else dev:click(x, y) end
    elseif verb == "dclick" then
      dev:dclick(x, y)
    elseif verb == "right" then
      dev:right(x, y)
    elseif verb == "wheel" then
      dev:wheel(x, y, tonumber(a[4]) or 1)
    end
  end
end)
dev:close()
if not ok then die(3, "执行出错：" .. tostring(e)) end
print("ok (own device)")

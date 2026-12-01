#!/usr/bin/env luajit
-- wx.lua —— 微信操作库（LuaJIT + FFI）
--
-- 这个文件只做一件事：把「人怎么点微信」写成可复用的动作。
-- 所有坐标都是 2560x1440 真实像素，1:1，不乘缩放。
--
-- 三条实测铁律（踩过的坑，别再改回去）：
--   1. 发消息点 Send 按钮 (2518,1414)，不要用回车。
--      回车在这条通路上不生效：字进了输入框却留在里面，对面收不到。
--   2. 输入前必须先清空输入框（Ctrl+A + BackSpace），
--      否则新字会跟残留拼成「你好你好」发出去。
--   3. 中文一律用 wtype 直打，不走剪贴板。
--      wl-copy 是异步领养，粘贴时机不可控，会粘出空。
--      vmouse 的 type 走 uinput，只能 ASCII，中文打不出来。
--
-- 等待策略：不用固定 sleep。
--   · 点击/按键走 vmoused 队列，轮询队列排空（usleep 10ms）确认已执行；
--   · UI 反应靠 grim 抓一小块区域做字节比对，变了就走，没变继续抓，
--     超时才放弃。区域挑有真信号的：光标/高亮/标题/按钮颜色。
--
-- 用法：
--   wx.lua open  <会话名>        搜索并进入会话
--   wx.lua say   <会话名> <文字> 进入会话并发送一条
--   wx.lua send  <文字>          在当前会话直接发（不搜索）
--   wx.lua type  <文字>          只输入不发
--   wx.lua clear                 清空输入框
--   wx.lua click X Y             点一下（排错用）
--   wx.lua shot  OUT.png [x y w h]
--   wx.lua map                   打印坐标表

local ffi = require("ffi")
ffi.cdef [[
int usleep(unsigned int usec);
]]

local WAYLAND_ENV = "XDG_RUNTIME_DIR=/run/user/0 WAYLAND_DISPLAY=wayland-1"
local VM_CMD  = os.getenv("VM_CMD") or "/tmp/vmouse.cmd"
local TMP     = os.getenv("WX_TMP") or "/tmp/wx-lua.ppm"

-- 坐标表：全部来自实测，改了要重新量
local MAP = {
  search     = { 164,   54 },   -- 搜索框
  first_hit  = { 150,  136 },   -- 搜索结果首行
  input      = { 1163, 1394 },  -- 聊天输入框
  send       = { 2518, 1414 },  -- Send 按钮（绿色那个）
  pin_header = { 215,  104 },   -- 置顶组标题行（点它收起）
}

-- 用来判「有没有反应」的区域：{x, y, w, h}
local REGION = {
  search_box  = { 110,  35, 390,  40 },   -- 搜索框（点进去光标出现/边框变）
  hit_list    = { 100, 110, 300, 120 },   -- 搜索结果前两行（出候选就变）
  chat_header = { 310,  35, 600,  45 },   -- 会话标题（切会话就变）
  input_box   = { 380, 1300, 2100, 120 }, -- 聊天输入区（打字/清空都变）
  send_btn    = { 2440, 1385, 120,  60 }, -- Send 按钮（可用=绿，禁用=灰）
}

--------------------------------------------------------------------- 基础

local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1")
  local out = p:read("*a") or ""
  p:close()
  return out
end

local function popen_ok(cmd)
  local p = io.popen(cmd .. " >/dev/null 2>&1; echo $?")
  local code = (p:read("*a") or ""):gsub("%s+$", "")
  p:close()
  return code == "0"
end

local function die(msg)
  io.stderr:write("wx: " .. msg .. "\n")
  os.exit(1)
end

--------------------------------------------------------------------- 输入设备

-- 追加一行给常驻 vmoused，然后轮询到队列被吃干净（不是固定延时）
local function vm(line, timeout_ms)
  local f = io.open(VM_CMD, "a")
  if not f then die("打不开 " .. VM_CMD .. "（vmoused 没跑？systemctl status vmoused）") end
  f:write(line .. "\n")
  f:close()

  local spent = 0
  while spent < (timeout_ms or 4000) do
    ffi.C.usleep(10000)          -- 10ms 一次，检查队列是否已空
    spent = spent + 10
    local g = io.open(VM_CMD, "r")
    if g then
      local left = g:read("*a") or ""
      g:close()
      if left:match("^%s*$") then
        ffi.C.usleep(10000)      -- 队列空 ≠ 设备动作已完成，再让一拍
        return true
      end
    end
  end
  return false                   -- 超时，但指令已入队
end

local M = {}

function M.click(x, y)   return vm(string.format("click %d %d", x, y)) end
function M.key(name)     return vm("key " .. name:upper()) end

-- 中文/任意文本：交给 wtype（zwp_virtual_keyboard_v1）
-- wtype 没有 -f，只认参数，所以按单引号规则转义后拼进命令。
local function shq(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

function M.type(text)
  return popen_ok(WAYLAND_ENV .. " wtype " .. shq(text))
end

-- 清空输入框：Ctrl+A 全选 + BackSpace
function M.clear()
  local ok = popen_ok(WAYLAND_ENV .. " wtype -M ctrl -k a -m ctrl -k BackSpace")
  return ok
end

--------------------------------------------------------------------- 像素判据

-- 注意：grim 的 -g 一旦和 -o 同时出现就会被静默忽略（退回整屏 11MB），
-- 而且几何格式是 "x,y WxH"，不是 "WxH+X+Y"。这里只用 -g，不写 -o。
local function grab(x, y, w, h, out)
  return popen_ok(string.format("%s grim -g '%d,%d %dx%d' -t ppm %s",
    WAYLAND_ENV, x, y, w, h, out))
end

local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local d = f:read("*a")
  f:close()
  return d
end

-- 抓一块区域，返回内容（用于比对）
local function snap(region, out)
  out = out or TMP
  if not grab(region[1], region[2], region[3], region[4], out) then return nil end
  return slurp(out)
end

-- 等一块区域的内容相对 base 发生变化；变了返回 true
function M.wait_change(region, base, timeout_ms, label)
  local spent = 0
  local cur
  while spent < (timeout_ms or 3000) do
    cur = snap(region)
    if cur and base and cur ~= base then return true end
    if not base and cur then return true end
    ffi.C.usleep(20000)
    spent = spent + 20
  end
  if label then
    io.stderr:write(string.format("wx: 等 %s 超时（%dms）\n", label, timeout_ms or 3000))
  end
  return false
end

-- 先拍基线，再执行动作，再等变化。动作和判据绑在一起，省得调用方写错。
local function act_and_wait(fn, region, timeout_ms, label)
  local base = snap(region)
  fn()
  return M.wait_change(region, base, timeout_ms, label)
end
M.act_and_wait = act_and_wait

--------------------------------------------------------------------- 动作

-- 进入会话：点搜索框 → 清空 → 打字 → 下键高亮 → 回车
function M.open(name)
  if not name or name == "" then die("open 需要一个会话名") end

  -- 1. 点搜索框，等它真的活过来
  local ok_search = act_and_wait(function() M.click(MAP.search[1], MAP.search[2]) end,
    REGION.search_box, 2500, "搜索框获得焦点")
  if not ok_search then
    -- 框可能已经是激活态（之前点过），像素不变也算通过，继续走
    io.stderr:write("wx: 搜索框无视觉变化，按已激活继续\n")
  end

  -- 2. 清掉旧搜索词，输入新词
  M.clear()
  M.type(name)

  -- 3. 等候选列表出来（列表区像素变了说明搜到了）
  M.wait_change(REGION.hit_list, nil, 2000, "搜索结果")   -- nil=只保证抓得到

  -- 4. 让首条高亮，再回车进会话。直接回车选不中，必须先 DOWN。
  M.key("DOWN")
  local in_chat = act_and_wait(function() M.key("ENTER") end,
    REGION.chat_header, 4000, "切到会话")
  return in_chat
end

-- 只发不搜：点输入框 → 清空 → 打字 → 点 Send
function M.send(text)
  if not text or text == "" then die("send 需要文字") end

  act_and_wait(function() M.click(MAP.input[1], MAP.input[2]) end,
    REGION.input_box, 2000, "输入框获得焦点")

  M.clear()
  M.type(text)

  -- Send 按钮从灰变绿 = 字进去了，可发
  local armed = act_and_wait(function() end, REGION.send_btn, 2500, "Send 按钮可用")
  if not armed then
    -- 拍一次当前状态给上层看，别静默失败
    io.stderr:write("wx: Send 按钮无变化，仍尝试点击\n")
  end

  -- 点 Send（不是回车），再等输入框被清空 = 真的发出去了
  local base_input = snap(REGION.input_box)
  M.click(MAP.send[1], MAP.send[2])
  local cleared = M.wait_change(REGION.input_box, base_input, 3000, "输入框清空")
  return cleared
end

-- 搜 + 发
function M.say(name, text)
  M.open(name)
  return M.send(text)
end

M.map = MAP
M.region = REGION

--------------------------------------------------------------------- CLI

local argv = { ... }
local sub = argv[1]

if sub == "open" then
  local ok = M.open(argv[2] or "")
  print(ok and "open ok" or "open 未确认（标题未变）")
elseif sub == "say" then
  local name, text = argv[2], argv[3]
  if not (name and text) then die("用法: wx.lua say <会话名> <文字>") end
  M.open(name)
  local ok = M.send(text)
  print(ok and "say ok" or "say 未确认（输入框未清空）")
elseif sub == "send" then
  local ok = M.send(argv[2] or "")
  print(ok and "send ok" or "send 未确认")
elseif sub == "type" then
  print(M.type(argv[2] or "") and "type ok" or "type 失败")
elseif sub == "clear" then
  print(M.clear() and "clear ok" or "clear 失败")
elseif sub == "click" then
  local x, y = tonumber(argv[2]), tonumber(argv[3])
  if not (x and y) then die("用法: wx.lua click X Y") end
  print(M.click(x, y) and "click ok" or "click 超时")
elseif sub == "shot" then
  local out = argv[2] or "/tmp/wx-shot.png"
  if argv[3] then
    local x, y, w, h = tonumber(argv[3]), tonumber(argv[4]), tonumber(argv[5]), tonumber(argv[6])
    print(popen_ok(string.format("%s grim -o HDMI-A-1 -g %dx%d+%d,%d %s",
      WAYLAND_ENV, w, h, x, y, out)) and ("shot " .. out) or "shot 失败")
  else
    print(popen_ok(WAYLAND_ENV .. " grim -o HDMI-A-1 " .. out) and ("shot " .. out) or "shot 失败")
  end
elseif sub == "map" then
  for k, v in pairs(MAP) do
    print(string.format("%-11s %d %d", k, v[1], v[2]))
  end
else
  print([[
用法:
  wx.lua open  <会话名>         搜索并进入会话
  wx.lua say   <会话名> <文字>  进入会话并发送
  wx.lua send  <文字>           当前会话直接发
  wx.lua type  <文字>           只输入
  wx.lua clear                  清空输入框
  wx.lua click X Y              点一下
  wx.lua shot  OUT.png [x y w h]
  wx.lua map                    打印坐标表]])
end

return M

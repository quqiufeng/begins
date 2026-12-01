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
--   wx.lua send  <会话名> <文字> 搜索进会话并发送（唯一发消息入口，必搜）
--   wx.lua say   <会话名> <文字> 同上，旧名字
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

-- 坐标表：优先读 wx-calib.lua 生成的 wx-map.lua（屏幕换了就重跑校准）。
-- 下面这组是 2026-12-01T13:54 那次校准在 2560x1440 上的快照，故意跟 wx-map.lua
-- 完全一致 —— 它只是「校准表丢了/读不到」时的等价替身，不是另一套手量数。
-- 以前这里是手量的 164,54 / 150,136 / 215,104，和校准表是两套数，
-- 一次都没被真正用过，还容易让人以为有两组真值在打架。
local MAP = {
  search     = { 110,   57 },   -- 搜索框
  first_hit  = { 167,  148 },   -- 会话列表首行（ESC 关掉搜索下拉之后）
  input      = { 1152, 1403 },  -- 聊天输入框
  send       = { 2513, 1409 },  -- Send 按钮（绿色那个）
  pin_title  = { 140,  104 },   -- 收起态顶部 "NN pinned chats" 标题行（点它展开）
  pin_hide   = { 167, 1302 },   -- 展开态底部 "Hide pinned chats"（点它收起）
  tool_file  = { 503,  1409 },  -- 工具栏第三个图标：文件夹（发文件/图片）
  dlg_name   = { 1220,  872 },  -- GTK 选择框底部 File name 输入框
}

do
  local p = os.getenv("WX_MAP") or "/opt/desktop/deploy/wx-map.lua"
  local f = loadfile(p)
  if f then
    local ok, m = pcall(f)
    if ok and type(m) == "table" then
      for k, v in pairs(m) do
        if type(k) == "string" and type(v) == "table" and #v == 2 then MAP[k] = v end
      end
      MAP._source = p
    end
  end
end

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
function M.dclick(x, y)  return vm(string.format("dclick %d %d", x, y)) end
function M.alt(name)     return vm("alt " .. name:upper()) end

-- 拖拽：按下 → 分步移动 → 抬起。截图选区就是这么划出来的，
-- 一步跳到终点会被微信截图层当成「点了一下」，出不来选框。
function M.drag(x1, y1, x2, y2)
  return vm(string.format("drag %d %d %d %d", x1, y1, x2, y2), 6000)
end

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
-- grim 没有超时：撞上 wechat 大重绘时它会一直等帧回调，整个脚本就死在这。
-- 所以每次抓图都套 timeout，抓超时就算这次没抓到（只用于 shot/snap 调试）。
local GRAB_TIMEOUT = tonumber(os.getenv("WX_GRAB_TIMEOUT") or "2")

local function grab(x, y, w, h, out)
  return popen_ok(string.format("%s timeout %d grim -g '%d,%d %dx%d' -t ppm %s",
    WAYLAND_ENV, GRAB_TIMEOUT, x, y, w, h, out))
end

local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local d = f:read("*a")
  f:close()
  return d
end

-- WX_TRACE=1 时把每步实际耗时打到 stderr（找「卡在哪一步」用）
local TRACE = os.getenv("WX_TRACE") == "1"
local function trace(fmt, ...)
  if TRACE then io.stderr:write(string.format("wx[trace]: " .. fmt, ...)) end
end
M.trace = trace

-- 抓一块区域，返回内容（用于 shot 调试；send/open 已不用像素判据）
local function snap(region, out)
  out = out or TMP
  if not grab(region[1], region[2], region[3], region[4], out) then return nil end
  return slurp(out)
end
M.snap = snap

-- 一块区域里「彩色像素」占比：max(R,G,B)-min(R,G,B) > 28 就算彩色。
-- 只用来判置顶组展开/收起，不参与任何「事情有没有做成」的确认（那是 WAL 的活）。
-- 实测 2026-12-01 2560x1440，顶部 (60,90 260x30)：
--   收起 = "NN pinned chats" 灰字  color=0.0000
--   展开 = 第一条置顶的彩色头像  color=0.0179
local function color_ratio(region)
  local d = snap(region, TMP)
  if not d then return nil end
  local w, h, off = d:match("^P6%s+(%d+)%s+(%d+)%s+%d+%s()")
  if not w then return nil end
  w, h, off = tonumber(w), tonumber(h), tonumber(off)
  local n = w * h
  if n <= 0 or #d < off + n * 3 - 1 then return nil end
  local col, i = 0, off
  for _ = 1, n do
    local r, g, b = d:byte(i, i + 2)
    local mx = r > g and (r > b and r or b) or (g > b and g or b)
    local mn = r < g and (r < b and r or b) or (g < b and g or b)
    if mx - mn > 28 then col = col + 1 end
    i = i + 3
  end
  return col / n
end

--------------------------------------------------------------------- 写库判据

-- 为什么不拿截图当判据：画面静止时 sway 不提交新帧，grim 的 screencopy 永远等
-- 不到帧回调，会卡死在 poll 里（连 timeout 都拽不回来），整个脚本就死在那。
-- 微信的每个真实动作都会写 WAL：进会话会写，发消息一定会写。
-- 所以确认「事情真的发生了」只看 message_0.db-wal / message_fts.db-wal 变没变。
local WX_HOME = os.getenv("WX_HOME") or "/root/xwechat_files"

local function find_wals()
  local out = sh("ls " .. WX_HOME .. "/*/db_storage/message/message_0.db-wal " ..
                 WX_HOME .. "/*/db_storage/message/message_fts.db-wal 2>/dev/null")
  local list = {}
  for line in out:gmatch("[^\r\n]+") do list[#list + 1] = line end
  return list
end

-- 状态 = 每个 wal 的「大小|纳秒时间戳」拼起来。大小和时间都要，只看 mtime 会同秒漏掉。
function M.wal_state()
  local files = find_wals()
  if #files == 0 then return nil end
  local out = sh("stat -c '%s|%y' " .. table.concat(files, " ") .. " 2>/dev/null")
  if out == "" then return nil end
  return out
end

-- 等库被写：base 是动作前的状态。变了返回 true
function M.wait_wal(base, timeout_ms, label)
  local spent, t0 = 0, os.time()
  while spent < (timeout_ms or 3000) do
    local cur = M.wal_state()
    if cur and cur ~= base then
      trace("写库 %-16s %ds", label or "?", os.time() - t0)
      return true
    end
    ffi.C.usleep(120000)
    spent = spent + 120
  end
  if label then
    io.stderr:write(string.format("wx: 等 %s 超时（%dms，库没动）\n", label, timeout_ms or 3000))
  end
  return false
end

-- 先记库状态，再执行动作，再等库被写。动作和判据绑在一起。
local function act_and_wal(fn, timeout_ms, label)
  local base = M.wal_state()
  fn()
  return M.wait_wal(base, timeout_ms, label)
end
M.act_and_wal = act_and_wal

-- 发文件/图片不吃这套判据：实测 2026-12-01 15:06 发图成功后，
-- message_0.db-wal 纹丝不动（还停在 15:03:57），真正被写的是
-- session/session.db-wal。文字消息写 message 库，附件写 session 库，
-- 两个库分开盯，别混用一个判据。
local SESSION_WAL = WX_HOME .. "/*/db_storage/session/session.db-wal"

function M.session_wal_state()
  local out = sh("stat -c '%s|%y' " .. SESSION_WAL .. " 2>/dev/null")
  if out == "" then return nil end
  return out
end

--------------------------------------------------------------------- 动作

-- 进入会话：点搜索框 → 清空 → 打字 → 下键高亮 → 回车
-- 置顶组必须先收起，否则整个左侧列表被第一组撑满：
-- 展开时常用会话（File Transfer）被挤到屏幕最底 y≈1356，只剩半行，
-- 后面所有「点会话首行」的坐标全部落空。2026-12-01 用户两次指出这一点。
-- 判据只抓顶部那一行（PIN_TOP）：展开=彩色头像，收起="NN pinned chats" 灰字。
-- 判据拿不到就返回 nil、不点 —— 宁可不收，也不能在不知道状态时乱点
-- （展开态下点 pin_title 位置会切到某条会话，就是以前「没执行还报 ok」的翻版）。
local PIN_TOP  = {  60,   90, 260,  30 }
local PIN_HIDE = 0.008

-- "Hide pinned chats" 的 y 不能写死：它贴着列表底部，列表滚一动它就跟着动。
-- 2026-12-01 实测同一个会话集，y 一次在 1302、一次在 1397，写死就是碰运气。
-- 这一行只有灰色图标+灰字（没有彩色头像），所以扫 dark（sum<140）而不是 color：
-- 底部那块区域内，从下往上第一个 dark 明显抬头的横带就是它。
-- 实测 y=1300..1430 逐 10px：1330..1359 = 最后一条置顶(dark .09，但有彩色)，
-- 1410..1419 = Hide 行(dark .0665)，中间 1370..1389 是空白(dark 0)。
local PIN_SCAN = {  20, 1300, 340, 130 }
local PIN_DARK = 0.030

local function find_pin_hide()
  local d = snap(PIN_SCAN, TMP)
  if not d then return nil end
  local w, h, off = d:match("^P6%s+(%d+)%s+(%d+)%s+%d+%s()")
  if not w then return nil end
  w, h, off = tonumber(w), tonumber(h), tonumber(off)
  if #d < off + w * h * 3 - 1 then return nil end

  local BAND = 10
  local function dark_at(y0, y1)
    local dark = 0
    for y = y0, y1 - 1 do
      local base = off + y * w * 3
      for x = 0, w - 1, 2 do
        local i = base + x * 3
        local r, g, b = d:byte(i, i + 2)
        local mx = r > g and (r > b and r or b) or (g > b and g or b)
        if mx < 140 then dark = dark + 1 end
      end
    end
    return dark / (math.floor((w + 1) / 2) * (y1 - y0))
  end

  for y = h - BAND, 0, -BAND do          -- 从下往上，第一个「有灰字」的带
    if dark_at(y, y + BAND) >= PIN_DARK then
      return PIN_SCAN[2] + y + BAND / 2, PIN_SCAN[1] + math.floor(w / 2)
    end
  end
  return nil
end

function M.pin_state()
  local r = color_ratio(PIN_TOP)
  if not r then return nil end
  return r <= PIN_HIDE and "collapsed" or "expanded", r
end

function M.hide_pinned()
  local st, r = M.pin_state()
  if not st then
    trace("置顶组状态判不出来（抓图失败），跳过收起")
    return nil
  end
  if st == "collapsed" then
    trace("置顶组已收起 (color=%.4f)", r)
    return true
  end
  local hy, hx = find_pin_hide()
  if not hy then
    die("找不到 \"Hide pinned chats\" 那一行（底部扫描没有灰字）")
    return false
  end
  trace("Hide pinned chats 落点 %d,%d", hx, hy)
  M.click(hx, hy)
  ffi.C.usleep(700000)
  local st2, r2 = M.pin_state()
  if st2 == "collapsed" then
    trace("置顶组已收起 (color %.4f -> %.4f)", r, r2)
    return true
  end
  die(string.format("置顶组没收起（color %.4f -> %s）", r, st2 and string.format("%.4f", r2) or "?"))
  return false
end

function M.open(name)
  if not name or name == "" then die("open 需要一个会话名") end

  M.hide_pinned()                           -- 置顶组先收起，否则列表首行坐标全落空
  M.click(MAP.search[1], MAP.search[2])     -- 搜索框
  ffi.C.usleep(200000)
  M.clear()                                 -- 清掉上次残留的搜索词
  M.type(name)
  ffi.C.usleep(600000)                      -- 等候选列表刷出来

  -- 关键：搜索词一敲下去，微信会弹出一整列「搜索建议」大下拉，
  -- 它把左侧会话列表整个盖住。此时点 MAP.first_hit 命中的是建议行
  -- （"Internet search results" 下面那条绿字放大镜），点了不进会话，
  -- 症状就是 open 返回 true 但右侧仍是空占位图。2026-12-01 实测。
  -- 所以先 ESC 把下拉收掉，露出真实会话列表，再点列表首行。
  -- 只能按一次：下拉开着时 ESC = 关下拉（2026-12-01 实测，按完列表恢复、
  -- 后续发送正常）；但 ESC 连按两下会弹退出登录框（wx-calib.lua 也记着这条），
  -- 所以这里绝不放循环、不做重试。
  M.key("ESC")
  ffi.C.usleep(400000)
  M.click(MAP.first_hit[1], MAP.first_hit[2])
  ffi.C.usleep(600000)
  return true
end

-- 内部：把字打进「当前」会话并点 Send。不搜索，不对外。
-- 判据：点完 Send 后库被写 = 消息真的落到会话里了（不是「输入框看起来空了」）
local function send_here(text)
  if not text or text == "" then die("发消息需要文字") end

  M.click(MAP.input[1], MAP.input[2])       -- 聊天输入框
  ffi.C.usleep(200000)
  M.clear()                                 -- 否则新字跟残留拼成「你好你好」
  M.type(text)
  ffi.C.usleep(200000)
  return act_and_wal(function() M.click(MAP.send[1], MAP.send[2]) end, 4000, "发消息")
end

-- 发消息 = 先搜索进会话，再打开发。没有「当前会话直接发」这条捷径：
-- 用户明确要求每次发消息都走完整搜索流程（点搜索框 → 清空 → 输入会话名 →
-- 点首条结果 → 点输入框 → 清空 → 输入 → 点 Send）。
-- 「会话已经开着所以不用搜」看着省事，实际省掉的正是最容易出错、也最该验的那段。
function M.send(name, text)
  if not (name and name ~= "") then die("send 需要会话名（每次都要走搜索）") end
  M.open(name)
  return send_here(text)
end

M.say = M.send   -- say 是 send 的旧名字，保留兼容

-- 发文件 / 发图片：同一个入口，微信按扩展名自己决定出图片气泡还是文件气泡。
-- 流程（2026-12-01 实测走通）：
--   点工具栏第三个图标（文件夹）→ GTK3 FileChooser 起来 → 点底部 File name
--   输入框 → 清空 → 打绝对路径 → 回车。
-- 为什么按回车不点 Open：回车跟 Open 等价，而且不受主题尺寸/按钮位置影响；
-- 为什么先点 File name：对话框刚起来时焦点在文件列表，直接打字会被
-- 列表的「按首字母跳转」吃掉。
-- 路径必须绝对：FileChooser 的 File name 认绝对路径，相对路径会落到 /root 下找不到。
function M.send_file(name, path)
  if not (name and name ~= "") then die("send_file 需要会话名（每次都要走搜索）") end
  if not (path and path ~= "") then die("send_file 需要文件路径") end
  if path:sub(1, 1) ~= "/" then die("send_file 只收绝对路径：" .. path) end
  local fh = io.open(path, "rb")
  if not fh then die("文件读不到（不存在或没权限）：" .. path) end
  fh:close()

  M.open(name)

  -- 第一段：挑文件。GTK 对话框回车只是把文件挂进输入框（草稿），
  -- 这一步写的是 session 库，**不代表发出**。别拿它当成功。
  local sbase = M.session_wal_state()
  M.click(MAP.tool_file[1], MAP.tool_file[2])   -- 文件夹图标
  ffi.C.usleep(1200000)                         -- 等 GTK 对话框画完
  M.click(MAP.dlg_name[1], MAP.dlg_name[2])     -- File name 输入框
  ffi.C.usleep(200000)
  M.clear()
  M.type(path)
  ffi.C.usleep(400000)                          -- 等自动补全，太早回车会吃半截路径
  M.key("ENTER")

  local spent = 0
  local attached = false
  while spent < 8000 do
    local cur = M.session_wal_state()
    if cur and cur ~= sbase then attached = true break end
    ffi.C.usleep(150000)
    spent = spent + 150
  end
  if not attached then
    io.stderr:write("wx: 文件没挂上（session 库没动，检查 dlg_name 坐标）\n")
    return false
  end

  -- 第二段：点 Send 才是真发。判据换成 message 库（挂草稿不写它）。
  return act_and_wal(function() M.click(MAP.send[1], MAP.send[2]) end, 15000, "发文件")
end

M.file = M.send_file
M.image = M.send_file

-- 发截图：Alt+A 唤起微信截图 → 拖出选区 → 双击确认 → 图片落进输入框 → 点 Send。
-- 和发文件是两条完全不同的通路，别混：
--   · 发文件走 GTK FileChooser（回车挂草稿，写 session 库）；
--   · 截图走微信自己的截图层（不需要文件，双击直接把整屏塞进输入框），
--     只有点 Send 才写 message 库 —— 所以判据仍然只看 message 库。
--
-- 全屏双击，不划选区：微信窗口是独占的（wlroots 全屏 + 独占输入 grab），
-- 在截图层上拖拽划选区实测不生效（松手后选框退回 "Select" 提示），
-- 双击任意点 = 选中整个屏幕，这条路稳。
function M.screenshot(name)
  M.open(name)
  ffi.C.usleep(500000)                   -- 会话切换动画收尾

  M.alt("A")                             -- 唤起微信截图
  ffi.C.usleep(1200000)                  -- 等截图层铺满全屏，太早点下去是在选会话

  M.dclick(1280, 720)                    -- 双击 = 全屏，图片直接进输入框
  ffi.C.usleep(1500000)                  -- 等缩略图挂进输入框、Send 变绿

  return act_and_wal(function() M.click(MAP.send[1], MAP.send[2]) end, 15000, "发截图")
end

M.map = MAP
M.region = REGION

--------------------------------------------------------------------- CLI

local argv = { ... }
local sub = argv[1]

if sub == "open" then
  local ok = M.open(argv[2] or "")
  print(ok and "open ok" or "open 未确认（标题未变）")
elseif sub == "say" or sub == "send" then
  local name, text = argv[2], argv[3]
  if not (name and text) then die("用法: wx.lua " .. sub .. " <会话名> <文字>（每次都走搜索）") end
  local ok = M.send(name, text)
  print(ok and (sub .. " ok") or (sub .. " 未确认（库没写）"))
elseif sub == "file" or sub == "image" then
  local name, path = argv[2], argv[3]
  if not (name and path) then die("用法: wx.lua " .. sub .. " <会话名> <绝对路径>") end
  local ok = M.send_file(name, path)
  print(ok and (sub .. " ok") or (sub .. " 未确认（session 库没动）"))
elseif sub == "snap" then
  local name = argv[2]
  if not (name and name ~= "") then die("用法: wx.lua snap <会话名>") end
  local ok = M.screenshot(name)
  print(ok and "snap ok" or "snap 未确认（message 库没写）")
elseif sub == "type" then
  print(M.type(argv[2] or "") and "type ok" or "type 失败")
elseif sub == "key" then
  local k = argv[2] or ""
  if k == "" then die("用法: wx.lua key DOWN|ENTER|ESC|TAB|...") end
  print(M.key(k) and ("key " .. k .. " ok") or ("key " .. k .. " 超时"))
elseif sub == "clear" then
  print(M.clear() and "clear ok" or "clear 失败")
elseif sub == "dclick" then
  local x, y = tonumber(argv[2]), tonumber(argv[3])
  if not (x and y) then die("用法: wx.lua dclick X Y") end
  print(M.dclick(x, y) and "dclick ok" or "dclick 超时")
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
elseif sub == "pin" then
  local st, r = M.pin_state()
  print(string.format("置顶组 %s (color=%s)", st or "判不出",
    r and string.format("%.4f", r) or "?"))
  if argv[2] == "hide" then
    print(M.hide_pinned() and "已收起" or "未收起")
  end
elseif sub == "map" then
  if MAP._source then print("来源 " .. MAP._source) else print("来源 内置兜底") end
  local ks = {}
  for k, v in pairs(MAP) do
    if type(v) == "table" and #v == 2 then ks[#ks + 1] = k end
  end
  table.sort(ks)
  for _, k in ipairs(ks) do
    print(string.format("%-11s %d %d", k, MAP[k][1], MAP[k][2]))
  end
else
  print([[
用法:
  wx.lua open  <会话名>         搜索并进入会话
  wx.lua send  <会话名> <文字>  搜索进会话并发送（每次都走搜索）
  wx.lua say   <会话名> <文字>  同 send
  wx.lua file  <会话名> <路径>  搜索进会话并发文件/图片
  wx.lua image <会话名> <路径>  同 file
  wx.lua snap  <会话名>         搜索进会话，Alt+A 双击全屏截图发过去
  wx.lua type  <文字>           只输入
  wx.lua clear                  清空输入框
  wx.lua key   DOWN|ENTER|ESC   按键
  wx.lua pin   [hide]           看/收起置顶组
  wx.lua click X Y              点一下
  wx.lua dclick X Y             双击
  wx.lua shot  OUT.png [x y w h]
  wx.lua map                    打印坐标表]])
end

return M

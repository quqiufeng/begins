#!/usr/bin/env luajit
-- wx.lua —— 微信操作库（LuaJIT + FFI）
--
-- 这个文件只做一件事：把「人怎么点微信」写成可复用的动作。
-- 所有坐标都是 2560x1440 真实像素，1:1，不乘缩放。
--
-- 四条实测铁律（踩过的坑，别再改回去）：
--   1. 发消息点 Send 按钮 (2513,1409)，不要用回车。
--      回车在这条通路上不生效：字进了输入框却留在里面，对面收不到。
--   2. 输入前必须先清空输入框（Ctrl+A + BackSpace），
--      否则新字会跟残留拼成「你好你好」发出去。
--   3. 中文一律用 wtype 直打，不走剪贴板。
--      wl-copy 是异步领养，粘贴时机不可控，会粘出空。
--      vmouse 的 type 走 uinput，只能 ASCII，中文打不出来。
--   4. 整串 "File Transfer" 在本地一条都不命中，只出互联网建议，点了也进不去。
--      要么搜 "trans"/"Transfer"，要么按空格切词退化成最后一个词再搜；
--      命中行按绿色图标动态找 y（不写死：Features 段在顶部时 y≈140，
--      前面插了 Service Accounts 就漂到 260 多），点 (150,y) 进会话。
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
--   wx.lua copy                  复制最末一条消息正文（右键 -> 菜单第一项 Copy）
--   wx.lua click X Y             点一下（排错用）
--   wx.lua shot  OUT.png [x y w h]
--   wx.lua map                   打印坐标表
--
-- 示例：给「文件传输助手」发消息（盒子上微信是英文版，会话名写 File Transfer）
--
--   luajit /opt/desktop/bin/wx.lua send "File Transfer" "hello hello"
--
--   输出（WX_TRACE=1 才有 trace 行）：
--     wx[trace]: search "File Transfer" -> 本地会话行 y=264
--     wx[trace]: 写库 发消息        0s
--     send ok
--
--   一条命令做完这些事：点搜索框 -> 清空 -> 打字 -> 在下拉里按绿色图标找到
--   本地会话行 -> 点进去 -> 点输入框 -> 清空 -> 打字 -> 点 Send -> 确认库被写。
--   判据是数据库写入，不是「输入框看起来空了」。
--
--   注意：盒子是英文界面，会话名必须是 "File Transfer"；
--   写「文件传输助手」搜不到（那是中文版的显示名）。

local ffi = require("ffi")
ffi.cdef [[
int usleep(unsigned int usec);
]]

-- wayland socket 不固定：合成器以谁的身份跑就在谁的 /run/user/<uid>/ 下。
-- root 自己起的 cage/sway 在 /run/user/0，微信（runuser -u box）起的在
-- /run/user/1000。写死一处，另一处 grim 就直接 "failed to create display"。
-- 光看 socket 文件存在不够（残留的死 socket 也在），要真抓一帧才算活。
-- WX_WAYLAND 可以整串覆盖（排错用）。
local function pick_wayland()
  local forced = os.getenv("WX_WAYLAND")
  if forced then return forced end
  for _, d in ipairs({ "/run/user/1000", "/run/user/0" }) do
    if io.popen("test -S " .. d .. "/wayland-1 && echo yes"):read("*l") then
      local env = "XDG_RUNTIME_DIR=" .. d .. " WAYLAND_DISPLAY=wayland-1"
      local p = io.popen(env .. " timeout 5 grim -g '0,0 8x8' /dev/null 2>/dev/null && echo yes")
      local ok = p:read("*l")
      p:close()
      if ok then return env end
    end
  end
  return "XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1"
end
-- WX_TRACE=1 时把每步实际耗时打到 stderr（找「卡在哪一步」用）
local TRACE = os.getenv("WX_TRACE") == "1"
local function trace(fmt, ...)
  if TRACE then io.stderr:write(string.format("wx[trace]: " .. fmt, ...)) end
end

local WAYLAND_ENV = pick_wayland()

-- ---- 窗口几何：坐标表是 2560x1440 全屏量的，微信现在常驻左分栏 ------------
-- 2026-12-09 实测的死法：wx-layout 把微信摆成 1280x1440 左栏后，
--   · MAP.send=(2513,1409) 整个落在窗口外 → 点在 lite 侧栏上，WAL 不动，
--     恒报「send 未确认」；
--   · CHAT={430,60,2120,1230} 右边界 2550 > 1280 → grim 直接 "invalid geometry"，
--     grab 返回 nil → last_bubble 拿不到气泡 → copy 恒「未命中」，
--     新消息（例：用户发的 1+1=）根本取不到正文，也就没投给 lite。
-- 所以所有坐标都按「校准尺寸 → 当前窗口矩形」换算：
--   左栏（会话列表/搜索框/首行卡片）是固定像素宽，原样平移；
--   右边聊天区/输入框/Send 按钮随窗口缩放。
-- 窗口矩形走 sway IPC 现问，问不到就退回校准尺寸（全屏时等价于原行为）。
local CAL_W, CAL_H = 2560, 1440
local SIDEBAR = 430
local WIN

-- 必须逐个「真连一下」挑活的 socket：sway 重启会留死 socket，
-- 2026-12-09 实测 /run/user/1000 下同时有 .1000.607898.sock（死）和
-- .1000.693378.sock（活），原来 `ls | head -1` 永远选中死那个 →
-- swaymsg 空输出 → win_rect 返回 nil → 回退成全屏 2560x1440 →
-- 对小窗/别的东西做全屏 OCR + 像素扫描，CPU 打满直到被超时杀掉。
local function sway_sock()
  local sk = os.getenv("SWAYSOCK")
  if sk and sk ~= "" then return sk end
  for _, d in ipairs({ "/run/user/1000", "/run/user/0" }) do
    local p = io.popen("ls " .. d .. "/sway-ipc.*.sock 2>/dev/null")
    local all = (p:read("*a") or "")
    p:close()
    for sock in all:gmatch("[^\n]+") do
      local q = io.popen(string.format("SWAYSOCK=%s timeout 2 swaymsg -t get_version >/dev/null 2>&1 && echo yes", sock))
      local ok = q:read("*l")
      q:close()
      if ok then return sock end
    end
  end
  return nil
end

-- 从 sway 的树里挑 app_id 命中 app 的那个节点矩形。
-- sway 的 JSON 里 rect 出现在 app_id 之前，所以「记住最近一个 rect」即可；
-- 打印是带缩进的，模式里一律 %s* 容忍空白。
local function win_rect(app)
  local sk = sway_sock()
  if not sk then return nil end
  local p = io.popen(string.format("SWAYSOCK=%s timeout 3 swaymsg -t get_tree 2>/dev/null", sk))
  local j = p:read("*a") or ""
  p:close()
  if j == "" then return nil end

  local rects, i = {}, 1
  while true do
    local s, e, x, y, w, h = j:find('"rect":%s*{%s*"x":%s*(-?%d+),%s*"y":%s*(-?%d+),%s*"width":%s*(%d+),%s*"height":%s*(%d+)', i)
    if not s then break end
    rects[#rects + 1] = { pos = s, x = tonumber(x), y = tonumber(y), w = tonumber(w), h = tonumber(h) }
    i = e + 1
  end

  i = 1
  local best
  while true do
    local s, e, name = j:find('"app_id":%s*"([^"]*)"', i)
    if not s then break end
    if name == app then
      -- 先按「离 app_id 最近的前一个 rect」配对（sway 的 JSON 里 rect 在
      -- app_id 之前，且同一个节点有 rect/deco_rect/window_rect）。不能直接取
      -- 「全局最大 rect」—— 那样会挑到输出节点自己的 2560x1440。
      local near
      for _, r in ipairs(rects) do
        if r.pos < s and (not near or r.pos > near.pos) then near = r end
      end
      -- 配对之后再在该 app 的多个窗口里挑面积最大的：登录窗 280x380、
      -- 小弹窗 330x312 都不是主窗口，2026-12-09 就是撞上小弹窗算错聊天区。
      if near and near.w > 100 and near.h > 100 then
        if not best or near.w * near.h > best.w * best.h then best = near end
      end
    end
    i = e + 1
  end
  return best
end

local function win()
  if WIN then return WIN end
  -- 问不到窗口就认定 0x0（下面 main_ok 会拦），绝不回退成全屏：
  -- 全屏等于「照校准表在未知画面上瞎点」，2026-12-09 就是靠这个吃到 lite 终端。
  WIN = win_rect(os.getenv("WX_APP_ID") or "wechat") or { x = 0, y = 0, w = 0, h = 0 }
  trace("窗口 %dx%d @%d,%d", WIN.w, WIN.h, WIN.x, WIN.y)
  return WIN
end

-- 主窗口判据：比这更小的一定是登录窗/弹窗，不是主界面。
-- 照小窗换算聊天区会抓到窗口外的别的东西（2026-12-09 实测抓到 lite 自己的
-- 终端，把终端文字当「新消息」投给 lite，回了一句莫名其妙的脏话）。
local MAIN_MIN_W, MAIN_MIN_H = 900, 600

local function main_ok()
  local r = win()
  return r.w >= MAIN_MIN_W and r.h >= MAIN_MIN_H
end

local function not_main()
  local r = win()
  return string.format("微信不在主界面（当前最大 wechat 窗口 %dx%d，多半停在登录窗/弹窗），先扫码登录",
    r.w, r.h)
end

local function sx(v)
  local r = win()
  if v <= SIDEBAR then return r.x + v end
  return r.x + SIDEBAR + math.floor((v - SIDEBAR) * (r.w - SIDEBAR) / (CAL_W - SIDEBAR) + 0.5)
end

local function sy(v)
  local r = win()
  return r.y + math.floor(v * r.h / CAL_H + 0.5)
end

-- 校准坐标里的矩形 -> 当前窗口里的 {x, y, w, h}
local function rect(x0, y0, x1, y1)
  local nx0, ny0, nx1, ny1 = sx(x0), sy(y0), sx(x1), sy(y1)
  return { nx0, ny0, nx1 - nx0, ny1 - ny0 }
end
local VM_CMD  = os.getenv("VM_CMD") or "/tmp/vmouse.cmd"
local TMP     = os.getenv("WX_TMP") or "/tmp/wx-lua.ppm"

-- 发出去的回信要留一笔账：这条消息下一秒会出现在微信库里，wx-detect 会把它当成
-- 「新消息 n+1」，wx-bridge 再把它当指令投给自己 → 回复自己的回复，无限套娃。
-- 光靠「内容相同就去重」不行（用户明确要求连发两句一样的话不能吞），必须由
-- 发送方记账、接收方认领：只有「我方刚发出去的那一句」才丢，别的照收。
local SENT = os.getenv("WX_SENT") or "/home/box/.cache/wx-sent.jsonl"

local function record_out(text)
  local f = io.open(SENT, "a")
  if not f then return end
  -- 一行一笔：<epoch>\t<正文>；正文里的换行/回车折成字面 \n，读回时还原。
  f:write(string.format("%d\t%s\n", os.time(), (text:gsub("[\r\n]", "\n"):gsub("\n", "\\n"))))
  f:close()
  -- 只留最近 40 笔，文件不会长到要排序才认得出来。
  local g = io.open(SENT, "r")
  if not g then return end
  local lines = {}
  for line in g:lines() do lines[#lines + 1] = line end
  g:close()
  if #lines > 40 then
    local h = io.open(SENT, "w")
    if h then
      for i = #lines - 39, #lines do h:write(lines[i], "\n") end
      h:close()
    end
  end
end

-- 坐标表：优先读 wx-calib.lua 生成的 wx-map.lua（屏幕换了就重跑校准）。
-- 下面这组是 2026-12-01T13:54 那次校准在 2560x1440 上的快照，故意跟 wx-map.lua
-- 完全一致 —— 它只是「校准表丢了/读不到」时的等价替身，不是另一套手量数。
-- 以前这里是手量的 164,54 / 150,136 / 215,104，和校准表是两套数，
-- 一次都没被真正用过，还容易让人以为有两组真值在打架。
local MAP = {
  search     = { 110,   57 },   -- 搜索框
  -- 搜索词打完、按过一次 DOWN 之后，列表首行的落点。
  -- 实测值，故意不叫 first_hit：wx-map.lua 里校准器 OCR 出来的 first_hit
  -- 是「没搜索、没高亮」时的文字框中心（167,126），按下去点在建议行/空白上，
  -- 和这里是两个不同的界面状态。所以另起名字，并在读表后强制成实测值。
  list_first = { 200,  224 },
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

-- 校准表不认识 list_first，上面那段循环不会动它；这里再钉一次实测值，
-- 防止以后有人把 first_hit 改名回来又把它带偏。
MAP.list_first = { 200, 224 }

-- 用来判「有没有反应」的区域：{x, y, w, h}
local REGION = {
  search_box  = { 110,  35, 390,  40 },   -- 搜索框（点进去光标出现/边框变）
  hit_list    = { 100, 110, 300, 120 },   -- 搜索结果前两行（出候选就变）
  chat_header = { 310,  35, 600,  45 },   -- 会话标题（切会话就变）
  input_box   = { 380, 1300, 2100, 120 }, -- 聊天输入区（打字/清空都变）
  send_btn    = { 2440, 1385, 120,  60 }, -- Send 按钮（可用=绿，禁用=灰）
}
-- 上面是 2560x1440 的校准值；实际抓图前统一过 rect() 换成当前窗口坐标
for k, r in pairs(REGION) do REGION[k] = rect(r[1], r[2], r[1] + r[3], r[2] + r[4]) end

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
M.trace = trace   -- trace 定义在文件前部（窗口几何那节要用）

function M.click(x, y)   return vm(string.format("click %d %d", x, y)) end
function M.key(name)     return vm("key " .. name:upper()) end
function M.dclick(x, y)  return vm(string.format("dclick %d %d", x, y)) end
function M.right(x, y)   return vm(string.format("right %d %d", x, y)) end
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


-- 抓一块区域，返回内容（用于 shot 调试；send/open 已不用像素判据）
local function snap(region, out)
  out = out or TMP
  if not grab(region[1], region[2], region[3], region[4], out) then return nil end
  return slurp(out)
end
M.snap = snap

--------------------------------------------------------------------- OCR 认字

-- 盒上跑的就是 lite 本机那套 PP-OCRv4：
--   源码 ~/.local/share/lite/helper/ocrsrc/ocr_simple.c
--   交叉编译 aarch64 → /opt/desktop/lib/libocr_simple.so（RUNPATH=$ORIGIN，
--   同目录放 libonnxruntime.so.1.20.1），模型在 /opt/desktop/models。
-- 用途：把所有「猜像素」的判据换成「认字」——搜索下拉里的本地会话行、
-- 最末气泡、右键菜单的 Copy 行。库/模型缺失时各调用点退回原像素判据，
-- 不是二选一的死路。
local OCR_MOD
local function ocr()
  if OCR_MOD ~= nil then return OCR_MOD or nil end
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = src:match("^(.*)/[^/]*$") or "."
  local ok, m = pcall(dofile, dir .. "/wx-ocr.lua")
  OCR_MOD = (ok and type(m) == "table" and m.available()) and m or false
  trace("OCR %s\n", OCR_MOD and "就绪" or ("不可用: " .. tostring(ok and m and m.error or m)))
  return OCR_MOD or nil
end

-- 抓一块区域做 OCR，返回的框坐标已换成屏幕坐标（b.sx/b.sy 是左上角）。
-- 用 grim 直接剪裁：整屏 2560x1440 识别要 6s，一条竖栏 0.3-0.8s。
local function ocr_boxes(X, Y, W, H, tag)
  local m = ocr()
  if not m then return nil end
  local out = "/tmp/wx-ocr-" .. (tag or "r") .. ".png"
  if not popen_ok(string.format("%s timeout %d grim -g '%d,%d %dx%d' %s",
      WAYLAND_ENV, GRAB_TIMEOUT, X, Y, W, H, out)) then return nil end
  local ok, bs = pcall(m.boxes, out)
  if not ok or not bs or #bs == 0 then return nil end
  for _, b in ipairs(bs) do
    b.sx, b.sy = b.x + X, b.y + Y
  end
  return bs
end

--------------------------------------------------------------------- 写库判据

-- 为什么不拿截图当判据：画面静止时 sway 不提交新帧，grim 的 screencopy 永远等
-- 不到帧回调，会卡死在 poll 里（连 timeout 都拽不回来），整个脚本就死在那。
-- 微信的每个真实动作都会写 WAL：进会话会写，发消息一定会写。
-- 所以确认「事情真的发生了」只看 message_0.db-wal / message_fts.db-wal 变没变。
-- 微信库根目录：微信跑在 box 用户下，库在 /home/box/xwechat_files；
-- 老版本跑 root 时才是 /root/xwechat_files。早先这里写死 /root/xwechat_files，
-- 而盒上是 box 用户 → 所有 stat 落空 → wal_state() 恒 nil → wait_wal 永远
-- 「库没动」，发消息明明成功也报「send 未确认（库没写）」，白白重发。
local function detect_wx_home()
  local env = os.getenv("WX_HOME")
  if env then return env end
  for _, p in ipairs({ "/home/box/xwechat_files", "/root/xwechat_files" }) do
    if sh("ls " .. p .. "/*/db_storage/message/message_0.db-wal 2>/dev/null") ~= "" then
      return p
    end
  end
  return "/home/box/xwechat_files"
end
local WX_HOME = detect_wx_home()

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
--
-- 判据（顶部那条=灰字还是彩色头像）和落点（底部 Hide 行的 y 是活的）全在
-- wx-pin.lua，这里只负责抓图。以前两边各写一份同参数实现，改一边忘一边就是
-- 两套真值打架 —— 「状态判不出来还去点」的老病根就是这么来的。
-- 判据拿不到就返回 nil、不点：宁可不收，也不能在不知道状态时乱点。
local pin = dofile(os.getenv("WX_PIN") or "/opt/desktop/bin/wx-pin.lua")

function M.pin_state()
  local d = snap(pin.TOP, TMP)
  if not d then return nil end
  return pin.state(d, pin.TOP)
end

-- 返回 hx, hy；扫不到就 nil（调用方必须当失败处理，不许拿默认值顶上）
function M.pin_hide_point()
  local d = snap(pin.SCAN, TMP)
  if not d then return nil end
  return pin.find_hide(d, pin.SCAN)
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
  local hx, hy = M.pin_hide_point()
  if not hx then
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

--------------------------------------------------------------------- 搜本地会话行

-- 搜索下拉里那条「本地会话」行的判据是绿色圆角图标（File Transfer 是纯绿块）。
-- 为什么不能写死 y：下拉顶部先排 Service Accounts / Features，命中落在哪一段
-- 取决于是公众号还是会话，y 会从 140 漂到 200 多。所以抓一条竖带自己找。
-- 区域只取 x>=88（左栏工具栏那个绿图标在 x=40，必须排除），y 只到 336（下拉高）。
local ROW_X, ROW_Y, ROW_W, ROW_H = 88, 96, 270, 240

-- P6 头是 "P6\n<w> <h>\n<max>\n"，第四个头字段（maxval）后面还有「一个」空白
-- 才是像素数据。find 循环结束时 i 已经落在那个空白上，必须再 +1 跳过它。
-- 少跳这一字节的后果不是小偏移：每行都错 1 个像素、且整体偏 1 字节，绿色判据
-- 恒为 0，last_bubble 永远返回 nil（copy 一直报「聊天区没找到气泡」的死因）。
local function ppm_body(d)
  local i, n = 1, 0
  while n < 4 do
    local _, e = d:find("[^%s]+", i)
    if not e then return nil end
    i, n = e + 1, n + 1
  end
  return i + 1
end

local function is_green(r, g, b)
  return g > 140 and g > r + 55 and g > b + 45
end

local function find_local_row_px()
  local out = "/tmp/wx-row.ppm"
  -- ROW_* 是 2560x1440 校准坐标，grim 收的是绝对屏幕坐标：窗口被 wx-layout
  -- 摆到 x=853、或缩成 853x1440 时，直接拿 ROW_X/ROW_Y 去抓会抓到聊天区/别的窗口。
  local rr = rect(ROW_X, ROW_Y, ROW_X + ROW_W, ROW_Y + ROW_H)
  if not grab(rr[1], rr[2], rr[3], rr[4], out) then return nil end
  local d = slurp(out)
  if not d then return nil end
  local i = ppm_body(d)
  if not i then return nil end

  local rowbytes = ROW_W * 3
  local first, last
  for yy = 0, ROW_H - 1 do
    local cnt = 0
    for xx = 0, ROW_W - 1 do
      local o = i + yy * rowbytes + xx * 3
      if is_green(d:byte(o), d:byte(o + 1), d:byte(o + 2)) then cnt = cnt + 1 end
    end
    if cnt >= 20 then
      if not first then first = yy end
      last = yy
    elseif first and cnt < 6 then
      break                              -- 绿块结束，第一个簇就是它
    end
  end
  if not first then return nil end
  -- 区域顶已换算到屏幕坐标，簇内偏移才加得对（原来加 ROW_Y 是校准空间，
  -- 窗口一挪 y 就整体偏出去）。
  return rr[2] + math.floor((first + last) / 2)
end

--------------------------------------------------------------------- 读消息正文

-- 读最末一条消息的正文：右键气泡 -> 点菜单第一项 Copy（英文版就是 Copy）
-- -> 从 Wayland 剪贴板读回来。不用 OCR，不碰 SQLCipher 库。
--
-- 两个位置都不写死：
--   · 最末气泡：抓聊天区下半屏，从底部往上找第一段「绿色/纯白」行（绿=我方，
--     255 白=对方；背景是 249，差 6，能分开），点它的水平和竖直中点；
--   · Copy 那一行：右键菜单贴着气泡往上弹，顶边随右键点漂（实测差 12px）。
--     判据不是坐标而是「颜色上下文」—— 菜单文字的背景是卡片白(≈247)，
--     聊天气泡里文字的背景是绿色或纯白，所以「有暗像素 + 上下 9px 是 247」
--     只可能是菜单行；第一处命中的簇就是第一项 Copy。
--
-- 复制前先往剪贴板塞哨兵，读回来还是哨兵就等于「没复制成功」，
-- 不靠「看起来点了」下结论。
local CLIP_SENTINEL = "wx-copy-sentinel"

local function clip_get()
  local p = io.popen(WAYLAND_ENV .. " timeout 3 wl-paste -n 2>/dev/null")
  local t = p:read("*a") or ""
  p:close()
  return t
end

-- wl-copy 必须带超时：它是「把内容交给合成器的剪贴板服务端」的异步领养，
-- 服务端不 ack 时进程会一直挂着，io.popen 就永远等 —— 2026-12-09 实测：
-- `wx.lua copy` rc=124（被外层 110s 杀），bridge 同步 popen 跟着堵死半小时，
-- state 里正文被 2>&1 混进的 `[ocr] …` 日志顶替，投给 lite 的指令成了垃圾。
local function clip_set(s)
  return popen_ok(WAYLAND_ENV .. " timeout 5 wl-copy -n " .. shq(s) .. " >/dev/null 2>&1")
end

-- 聊天区：避开右侧头像列和底部输入框（输入框 y≈1360 起）
-- 聊天正文整块：x 从左侧会话列表右边（~430）到窗口右边，y 从标题栏下方到输入框上方。
-- 早先这里写的是 { 900, 980, 1600, 370 }——那是照着「长会话、消息贴底」量出来的，
-- 短会话（只有两三条）消息贴在顶部 y≈130，整块区域里根本没有气泡，
-- OCR 和像素双路都返回 nil，copy 永远报「聊天区没找到气泡」。
-- 取整块再用「最靠下的一条」当最新，长会话/短会话都对。
local function chat() return rect(430, 60, 2550, 1290) end

local function last_bubble_px()
  local c = chat()
  local X, Y, W, H = c[1], c[2], c[3], c[4]
  local out = "/tmp/wx-last.ppm"
  if not grab(X, Y, W, H, out) then return nil end
  local d = slurp(out)
  if not d then return nil end
  local i = ppm_body(d)
  if not i then return nil end

  local rowbytes = W * 3
  local function row(yy)
    local cnt, sx = 0, 0
    for xx = 0, W - 1 do
      local o = i + yy * rowbytes + xx * 3
      local r, g, b = d:byte(o), d:byte(o + 1), d:byte(o + 2)
      if is_green(r, g, b) or (r > 251 and g > 251 and b > 251) then
        cnt = cnt + 1; sx = sx + xx
      end
    end
    return cnt, (cnt > 0) and math.floor(sx / cnt) or nil
  end

  -- 阈值不能写死。原来定 cnt>=60 是照着「copytest-1705」那种长消息量的，
  -- 结果短消息（"test" 最宽一行只有 52 个绿像素）整段被跳过，于是往上找到
  -- 倒数第二条，copy 读回来的永远是上一条。
  -- 改成：逐行只要见到绿色/纯白就算进气泡（背景是 249 灰，不会误中），
  -- 靠「连续行」把同一个气泡攒成一段；段内最宽一行还要够宽（>=24）才认，
  -- 免得把图标、绿点之类的小色块当气泡。
  local MIN_ROW, MIN_WIDE, GAP = 15, 24, 10
  local top, bottom, midx, nrow, gap, wide = nil, nil, 0, 0, 0, 0
  for yy = H - 1, 0, -1 do
    local cnt, mx = row(yy)
    if cnt >= MIN_ROW then
      if not bottom then bottom = yy end
      top, gap = yy, 0
      midx, nrow = midx + mx, nrow + 1
      if cnt > wide then wide = cnt end
    elseif bottom then
      gap = gap + 1
      if gap > GAP then break end        -- 气泡之间的空档，不是同一个气泡了
    end
  end
  if not bottom or nrow == 0 or wide < MIN_WIDE then return nil end
  return X + math.floor(midx / nrow), Y + math.floor((top + bottom) / 2)
end

-- 右键菜单搜索窗：必须**围着点击点**截，不能只往上截。
-- 早先写成「x-160, y-H」只截点击点上方 360px，实测微信的菜单是贴着气泡
-- **往下**弹的（点 2490,339，菜单第一项「复制」在 y≈404），窗口上沿 y=0、
-- 下沿 360，正好把整张菜单切在外面：
--   · OCR 窗口里没有「复制」；
--   · 像素路只看到聊天背景和一小条阴影（card grp 340..359 就是窗口底边），
--     「选中卡片」永远选中底边那条，点下去点到聊天背景，菜单直接被关掉。
-- 于是 copy 恒失败，还误以为是气泡定位的问题。
-- 现在以点击点为中心上下各留一段，整块贴在屏内。
local MENU_W, MENU_H, MENU_DX, MENU_DY = 380, 560, 200, 140
local function menu_win(x, y)
  local SW, SH = 2560, 1440
  local X, Y = x - MENU_DX, y - MENU_DY
  -- 抓图区域必须整块落在屏内。越界不会报错，grim 会把超出的一截补成纯黑，
  -- 而纯黑正好满足下面「暗像素」的判据：median x 落进黑边 → card() 恒 false
  -- → 第一项永远找不到，最后在聊天区某行误命中，点下去点到菜单中间。
  if X + MENU_W > SW then X = SW - MENU_W end
  if Y + MENU_H > SH then Y = SH - MENU_H end
  if X < 0 then X = 0 end
  if Y < 0 then Y = 0 end
  return X, Y, MENU_W, MENU_H
end

-- 右键菜单第一项（Copy）的 y。x 沿用右键点的 x —— 菜单一定盖住它。
local function menu_first_item_px(x, y)
  local X, Y, W, H = menu_win(x, y)

  local out = "/tmp/wx-menu.ppm"
  if not grab(X, Y, W, H, out) then return nil end
  local d = slurp(out)
  if not d then return nil end
  local i = ppm_body(d)
  if not i then return nil end

  local rowbytes = W * 3
  local function at(xx, yy)
    local o = i + yy * rowbytes + xx * 3
    return d:byte(o), d:byte(o + 1), d:byte(o + 2)
  end
  -- 菜单卡片的底色是 247，聊天区背景是 249，气泡是 255/绿。
  -- 这里必须卡死在 247 附近「且排除 249」，早先写成 243..251 把聊天背景也
  -- 算成卡片，结果聊天气泡的文字行先被命中，first 落在窗口顶部，
  -- 点下去点的是聊天背景，菜单直接被关掉。
  local function card(xx, yy)
    if xx < 0 or xx >= W or yy < 0 or yy >= H then return false end
    local r, g, b = at(xx, yy)
    return r >= 244 and r <= 248 and g >= 244 and g <= 248 and b >= 244 and b <= 248
  end

  -- 找出卡片的纵向范围。注意不能「遇到 gap 就 break」：卡片里 Search 和
  -- Forward 之间有一条分隔线，那一行 247 不足 60 个像素，早先直接 break
  -- 结果只看到窗口顶上一条 9 行的阴影，卡片根本没扫到。
  -- 正确做法：先把 >=60 的行收成组，间距 <=6 行（分隔线）的组并起来，
  -- 再取高度最大的那一组当卡片（阴影组只有几行，自然落选）。
  local rows = {}
  for yy = 0, H - 1 do
    local c = 0
    for xx = 0, W - 1 do if card(xx, yy) then c = c + 1 end end
    rows[yy] = c
  end
  local gs, cur = {}, nil
  for yy = 0, H - 1 do
    if rows[yy] >= 60 then
      if not cur then cur = { top = yy, bot = yy } end
      cur.bot = yy
    elseif cur then
      gs[#gs + 1] = cur; cur = nil
    end
  end
  if cur then gs[#gs + 1] = cur end
  local mg = {}
  for _, g in ipairs(gs) do
    local last = mg[#mg]
    if last and g.top - last.bot - 1 <= 6 then last.bot = g.bot
    else mg[#mg + 1] = { top = g.top, bot = g.bot } end
  end
  local ctop, cbot
  for _, g in ipairs(mg) do
    if not ctop or (g.bot - g.top) > (cbot - ctop) then ctop, cbot = g.top, g.bot end
  end
  if not ctop then return nil end
  if os.getenv("WX_TRACE") then
    for _, g in ipairs(mg) do
      io.stderr:write(string.format("wx[trace]:   card grp %d..%d h=%d\n", Y + g.top, Y + g.bot, g.bot - g.top + 1))
    end
    io.stderr:write(string.format("wx[trace]:   选中卡片 %d..%d\n", Y + ctop, Y + cbot))
  end

  -- 卡片左右边界：同一行里 247 的最外两列。暗像素只在卡片内部找，
  -- 否则窗口右侧/下方的任何深色（黑边、头像、缩略图）都会把 median 拽出去。
  local midy = math.floor((ctop + cbot) / 2)
  local clo, chi
  for xx = 0, W - 1 do
    if card(xx, midy) then clo = clo or xx; chi = xx end
  end
  if not clo or chi - clo < 60 then return nil end

  -- 卡片内第一簇暗像素就是第一项（Copy）。
  local first, last
  for yy = ctop, cbot do
    local xs = {}
    for xx = clo + 4, chi - 4 do
      local r, g, b = at(xx, yy)
      if (r + g + b) / 3 < 150 then xs[#xs + 1] = xx end
    end
    local mx = xs[math.floor(#xs / 2) + 1]
    if #xs >= 4 and mx and card(mx, yy - 8) and card(mx, yy + 8) then
      if not first then first = yy end
      last = yy
    elseif first then
      break                              -- 第一项的上下沿之间不会断开
    end
  end
  if not first then return nil end
  if os.getenv("WX_TRACE") then
    io.stderr:write(string.format("wx[trace]:   卡片 x %d..%d，第一项 y %d..%d\n",
      X + clo, X + chi, Y + first, Y + last))
  end
  return Y + math.floor((first + last) / 2), X + math.floor((clo + chi) / 2)
end

--------------------------------------------------------------------- OCR 优先版

-- 搜索下拉里「本地会话行」：OCR 认字，认不出再退回绿色像素。
--
-- 下拉长这样（2026-12-09 实测，搜 File Transfer）：
--   y≈ 87  ✗ Internet search results        <- 互联网入口，跳过
--   y≈121  🔍 File Transfer                 <- 本地会话行，就是它
--   y≈155  🔍 file transfer文件传输助手      <- 以下全是搜索建议，点了也进不去
--   y≈189  🔍 file transfer什么意思
--   ...
-- 判据 = 「包含查询词的最上面一块」。不能取最下面：建议行一大把，
-- 取最后一个永远落在建议上。也不能只认 y>=140：会话行就在 121，
-- 之前正是被这条下界切掉，才误点成 y=360 的「file transfer文件」。
-- 起点 y=100 只跳过搜索框自己的回显（y≈57）。
local function find_local_row(q)
  local rr = rect(ROW_X, 100, 430, 500)
  local bs = ocr_boxes(rr[1], rr[2], rr[3], rr[4], "row")
  if bs then
    local ql = q:lower():gsub("%s+", " ")
    local best
    for _, b in ipairs(bs) do
      local t = b.text:lower():gsub("%s+", " ")
      local is_internet = t:find("internet", 1, true) or t:find("search results", 1, true)
      if not is_internet and t:find(ql, 1, true) then
        if not best or b.sy < best.sy then best = b end
      end
    end
    if best then
      local y = best.sy + math.floor(best.h / 2)
      trace("OCR 命中会话行 %q y=%d", best.text, y)
      return y
    end
    trace("OCR 没认到 %q，退回像素判据", q)
  end
  return find_local_row_px()
end

-- 最末气泡：OCR 取聊天区最靠下的一块文字（排除居中时间戳 HH:MM），
-- 点它的中心。比像素稳 —— 浅色气泡、图片消息、短消息「test」都能认。
local TIME_ONLY = "^%d?%d:%d%d$"
local function last_bubble()
  local c = chat()
  local bs = ocr_boxes(c[1], c[2], c[3], c[4], "bubble")
  if bs then
    local best
    for _, b in ipairs(bs) do
      local t = b.text:gsub("%s+", "")
      if t ~= "" and not t:match(TIME_ONLY) then
        if not best or (b.sy + b.h) > (best.sy + best.h) then best = b end
      end
    end
    if best then
      trace("OCR 最末气泡 %q @ %d,%d", best.text, best.sx + math.floor(best.w / 2), best.sy + math.floor(best.h / 2))
      return best.sx + math.floor(best.w / 2), best.sy + math.floor(best.h / 2)
    end
    trace("OCR 聊天区没认出文字，退回像素判据")
  end
  return last_bubble_px()
end

-- 右键菜单第一项：直接认 "Copy"/"复制"，认不到再退回 247 卡片色判据。
local function menu_first_item(x, y)
  local X, Y, W, H = menu_win(x, y)
  local bs = ocr_boxes(X, Y, W, H, "menu")
  if bs then
    for _, b in ipairs(bs) do
      local t = b.text:gsub("%s+", "")
      if t:lower() == "copy" or t == "复制" then
        trace("OCR 菜单 Copy 行 %d,%d", b.sx + math.floor(b.w / 2), b.sy + math.floor(b.h / 2))
        return b.sy + math.floor(b.h / 2), b.sx + math.floor(b.w / 2)
      end
    end
    trace("OCR 菜单里没认到 Copy，退回卡片色判据")
  end
  return menu_first_item_px(x, y)
end

-- 单次尝试。返回正文（失败返回 nil）。多行消息保留原样，不做 trim 之外的改动。
local function copy_once()
  if not main_ok() then trace("%s", not_main()) return nil end
  local x, y = last_bubble()
  if not x then
    trace("聊天区没找到气泡")
    return nil
  end
  trace("最末气泡 %d,%d", x, y)

  clip_set(CLIP_SENTINEL)
  M.right(x, y)

  -- 菜单是异步画的，不是点完就在。实测 150ms 时 grim 抓到的还是旧画面
  -- （PPM 甚至没写完整），250ms 才稳定命中，固定 sleep 就是在赌机器快慢。
  -- 改成轮询抓，直到真的看见卡片里的第一项，最多约 1.6s。
  local cy, cx
  for _ = 1, 8 do
    ffi.C.usleep(150000)
    cy, cx = menu_first_item(x, y)
    if cy then break end
  end
  if not cy then
    trace("右键菜单第一项没找到")
    M.key("ESC")
    return nil
  end
  trace("菜单 Copy 行 %d,%d", cx, cy)

  M.click(cx, cy)
  ffi.C.usleep(300000)

  local t = clip_get()
  if t == "" or t:find(CLIP_SENTINEL, 1, true) then
    trace("剪贴板还是哨兵，复制没生效")
    return nil
  end
  return (t:gsub("\n$", ""))
end

-- 取正文：单次失败就整条丢消息（bridge 只会记「copy 未命中」），而失败多半是
-- 右键菜单那一下 OCR 没认出 Copy 行、或剪贴板还没落 —— 都是重试一次就好的偶发。
-- 所以整体重试 3 次，中间把可能残留的菜单 ESC 掉再等一拍。
-- 注意别把「确实没新消息」当成失败重试：那条路径是 last_bubble 返回 nil，
-- 重试只会多花 1 秒，然后照样返回 nil，不冤枉。
function M.copy_last()
  for i = 1, 3 do
    local t = copy_once()
    if t ~= nil then
      if i > 1 then trace("第 %d 次取正文成功", i) end
      return t
    end
    if i < 3 then
      M.key("ESC")            -- 收掉可能还挂着的右键菜单
      ffi.C.usleep(400000)
      trace("取正文第 %d 次失败，重试", i)
    end
  end
  return nil
end

-- 进会话。2026-12-01 16:40 实测（别再改回去）：
--   · 整串 "File Transfer" / "filehelper" 本地一条都不命中，只出互联网建议，
--     点了按什么都没用 —— 这就是之前一直进不去会话的真正原因；
--   · 搜 "trans" / "Transfer" 时 Features 段第一条才是本地会话行（绿色图标），
--     点它就是真的进会话，右侧标题跟着变成 File Transfer；
--   · 不再需要先收起置顶组：搜索下拉盖住整个左栏，置顶组在不在展开都无关；
--   · 不再需要 DOWN + 点首行：那是「点在一块空白上」的旧路径。
-- 名字别名：脚本这边惯用英文 "File Transfer"，盒子上会话叫「文件传输助手」。
-- 不归一的话快速路径永远认不上，白多打一轮字。
local ALIAS = {
  ["file transfer"] = "文件传输助手",
  ["filetransfer"]  = "文件传输助手",
  ["filehelper"]    = "文件传输助手",
}
local function canon(s)
  s = s:lower():gsub("%s+", " ")
  return ALIAS[s] or s
end

-- 会话名对得上：互相包含即可（"这就是大叔" vs "这就是大叔-吃货对接"）。
local function name_hit(text, name)
  local t, n = canon(text), canon(name)
  return t:find(n, 1, true) ~= nil or n:find(t, 1, true) ~= nil
end

-- 快速路径：会话列表第一行就是目标就直接点。
-- 文件传输助手已被置顶成第一条（用户 2026-12-09 改的），为它跑整套搜索纯属
-- 绕远，而且搜索下拉里那条英文 "File Transfer" 点下去，下拉收起来了、会话却
-- 不切（右侧标题还停在上一个会话）——微信这个下拉的行不吃合成的点击。
-- 直接点列表第一行没这个坑，还省掉打字 + 等下拉那 1s。
-- 会话切没切，看右侧标题栏（聊天区顶栏就是会话名），比数像素稳：
-- 占位图那块浅灰（约 240）和白底（249）差得不多，早先按「非底色像素占比」
-- 判定恒为 0，怎么写都判成没选中。
local HEADER = { 430, 30, 500, 60 }
local function header_is(name)
  local bs = ocr_boxes(HEADER[1], HEADER[2], HEADER[3], HEADER[4], "hdr")
  if not bs then return false end
  for _, b in ipairs(bs) do
    if name_hit(b.text, name) then return true end
  end
  return false
end

local FIRST = rect(ROW_X, 84, ROW_X + 420, 84 + 104)  -- 首行卡片的标题带（已换算到当前窗口）

function M.open(name)
  if not name or name == "" then die("open 需要一个会话名") end
  if not main_ok() then die(not_main()) end

  -- 已经是这个会话就直接回，别再点行。
  -- 每次点会话行都会让微信把右侧重新载入（转圈、旧气泡全部消失），
  -- 打字落在没渲染完的空窗上 → 发不出去 → WAL 不动 → send 报「未确认」，
  -- 而屏幕上看起来什么都没发生。send 每次都调 open，所以这条路径必须廉价。
  if header_is(name) then
    trace("已经在 %q 里，不重复点行", name)
    return true
  end

  local bs = ocr_boxes(FIRST[1], FIRST[2], FIRST[3], FIRST[4], "first")
  if bs then
    for _, b in ipairs(bs) do
      if name_hit(b.text, name) then
        local y = b.sy + math.floor(b.h / 2)
        -- x 取行中段（300）：120 压在头像/标题左边缘上，实测点下去只有行高亮、
        -- 右侧照旧停在双气泡占位。
        -- 要「点一次 → 验一次」，不能点一次就 return true：vm 走 /dev/uinput，
        -- 微信窗口没焦点时首击只把指针/焦点交过去，右边的会话根本没切；
        -- 早先这里打完一次就报 ok，后面 send 打在空窗上，WAL 不动还看不出原因。
        -- 也不能靠「连点两下」代替重试：相邻两次会被当成双击。
        for i = 1, 3 do
          trace("第一行就是 %q y=%d，点第 %d 次", b.text, y, i)
          M.click(sx(300), y)
          for _ = 1, 4 do
            ffi.C.usleep(400000)
            if header_is(name) then return true end
          end
        end
        trace("点了第一行三次右侧标题仍是别的，退回搜索")
        break
      end
    end
    trace("第一行不是 %q，走搜索", name)
  end

  -- 整串搜不到就退化成最后一个词（"File Transfer" -> "Transfer"）
  local tries = { name }
  local tail = name:match("([%w_%-]+)%s*$")
  if tail and tail ~= name and #tail >= 3 then tries[#tries + 1] = tail end

  local y
  for _, q in ipairs(tries) do
    M.click(sx(MAP.search[1]), sy(MAP.search[2]))
    ffi.C.usleep(180000)
    M.clear()
    M.type(q)
    ffi.C.usleep(900000)                 -- 等下拉刷出来
    y = find_local_row(q)
    if y then
      trace("search %q -> 本地会话行 y=%d", q, y)
      break
    end
    trace("search %q -> 下拉里没有本地会话行", q)
  end
  if not y then
    die("搜索下拉里没有本地会话行：" .. name)
    return false
  end

  M.click(sx(150), y)
  ffi.C.usleep(800000)
  return true
end

-- 内部：把字打进「当前」会话并点 Send。不搜索，不对外。
-- 判据：点完 Send 后库被写 = 消息真的落到会话里了（不是「输入框看起来空了」）
local function send_here(text)
  if not text or text == "" then die("发消息需要文字") end

  M.click(sx(MAP.input[1]), sy(MAP.input[2]))       -- 聊天输入框
  ffi.C.usleep(200000)
  M.clear()                                 -- 否则新字跟残留拼成「你好你好」
  M.type(text)
  ffi.C.usleep(200000)
  -- 回车发送，不点 Send 按钮。
  -- 坐标表里 send/send_btn 是 2560x1440 全屏那份快照（send=2513,1409）；一旦微信
  -- 被 wx-layout 摆成左侧分栏（1280x1440），那个点整个落在窗口外 —— 点在 lite
  -- 侧栏上，WAL 不动，于是恒报「send 未确认」，而屏幕上看不出任何异常。
  -- 回车没有坐标，窗口多大都对：输入框有焦点时 Enter 就是发送。
  local ok = act_and_wal(function() M.key("ENTER") end, 4000, "发消息")
  -- 成功与否都要记账：WAL 没确认不等于没发出去（历史上真发生过「报未确认但
  -- 消息已落地」），漏记一笔就会让 bridge 把自己的回信当指令，套娃从这里开始。
  record_out(text)
  return ok
end

-- 发消息 = 先搜索进会话，再打开发。没有「当前会话直接发」这条捷径：
-- 用户明确要求每次发消息都走完整搜索流程（点搜索框 → 清空 → 输入会话名 →
-- 点首条结果 → 点输入框 → 清空 → 输入 → 点 Send）。
-- 「会话已经开着所以不用搜」看着省事，实际省掉的正是最容易出错、也最该验的那段。
function M.send(name, text)
  if not (name and name ~= "") then die("send 需要会话名（每次都要走搜索）") end
  if not main_ok() then die(not_main()) end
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

  -- 第一段：挑文件。GTK 对话框回车只是把文件挂进输入框（草稿），**不代表发出**。
  M.click(sx(MAP.tool_file[1]), sy(MAP.tool_file[2]))   -- 文件夹图标
  ffi.C.usleep(2500000)                         -- 等 GTK 对话框画完（实测 1.2s 不够，会点空）
  M.click(sx(MAP.dlg_name[1]), sy(MAP.dlg_name[2]))     -- File name 输入框
  ffi.C.usleep(500000)                          -- 等焦点真落到输入框
  M.clear()
  M.type(path)
  ffi.C.usleep(400000)                          -- 等自动补全，太早回车会吃半截路径
  M.key("ENTER")

  -- 不再拿 session 库当"挂上了"的判据：实测挂附件根本不写它
  -- （16:32 发 tbl.md，session.db-wal 的 size|mtime 一动没动，文件却已经躺在
  -- 输入框里、Send 已变绿）。这个软检查只会把成功报成失败，误杀整条流程。
  -- 真正的判据只有一个：点完 Send 后 message 库写没写。
  ffi.C.usleep(2500000)                         -- GTK 关窗 + 缩略图挂进输入框

  -- 第二段：点 Send 才是真发。判据换成 message 库（挂草稿不写它）。
  return act_and_wal(function() M.click(sx(MAP.send[1]), sy(MAP.send[2])) end, 15000, "发文件")
end

M.file = M.send_file
M.image = M.send_file

-- 发截图：用盒上现成的 grim，不走微信自带的截图层。
-- 微信截图键（Alt+A / 剪刀图标）在 sway 下唤不起来：实测截图层不出现，
-- 后面那个"双击全屏"会落回聊天列表，Send 永远不绿，15s 超时。
-- 盒上也没有 xdg-desktop-portal（Exported=false），微信拿不到屏幕。
-- 所以：grim 截图 → 落到本地文件 → 走和发图片同一条通路（GTK 挂草稿 → 点 Send）。
-- 可选 region = { x, y, w, h }（物理像素，盒上 HDMI-A-1 是 2560x1440），不给就整屏。
function M.screenshot(name, region)
  if not main_ok() then die(not_main()) end
  local out = string.format("/tmp/wx-snap-%d.png", os.time())
  local cmd
  if region and region[3] and region[4] then
    cmd = string.format("%s grim -o HDMI-A-1 -g %dx%d+%d,%d %s",
      WAYLAND_ENV, region[3], region[4], region[1], region[2], out)
  else
    cmd = WAYLAND_ENV .. " grim -o HDMI-A-1 " .. out
  end
  if not popen_ok(cmd) then
    io.stderr:write("wx: grim 截图失败\n")
    return false
  end
  return M.send_file(name, out)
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
  if not (name and name ~= "") then die("用法: wx.lua snap <会话名> [x y w h]") end
  local region
  if argv[6] then
    region = { tonumber(argv[3]), tonumber(argv[4]), tonumber(argv[5]), tonumber(argv[6]) }
  end
  local ok = M.screenshot(name, region)
  print(ok and "snap ok" or "snap 未确认（message 库没写）")
elseif sub == "copy" then
  local t = M.copy_last()
  if t then
    print(t)
  else
    io.stderr:write("wx: 没复制到正文\n")
    os.exit(1)
  end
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
elseif sub == "ocr" then
  -- wx.lua ocr [x y w h] [关键词]  —— 认字（不给区域=整屏）
  local x, y, w, h = tonumber(argv[2]), tonumber(argv[3]), tonumber(argv[4]), tonumber(argv[5])
  local kw = argv[6]
  if not (x and y and w and h) then
    x, y, w, h = 0, 0, 2560, 1440
    kw = argv[2]
  end
  local bs = ocr_boxes(x, y, w, h, "cli")
  if not bs then
    io.stderr:write("wx: OCR 不可用或没认出文字\n")
    os.exit(1)
  end
  for _, b in ipairs(bs) do
    if not kw or b.text:lower():find(kw:lower(), 1, true) then
      print(string.format("%d %d %d %d\t%s", b.sx, b.sy, b.w, b.h, b.text))
    end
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
  wx.lua snap  <会话名> [x y w h]  grim 截图（不给区域=整屏）发过去
  wx.lua type  <文字>           只输入
  wx.lua clear                  清空输入框
  wx.lua key   DOWN|ENTER|ESC   按键
  wx.lua copy                   复制最末一条消息正文（右键 -> 菜单第一项 Copy）
  wx.lua pin   [hide]           看/收起置顶组
  wx.lua click X Y              点一下
  wx.lua dclick X Y             双击
  wx.lua shot  OUT.png [x y w h]
  wx.lua map                    打印坐标表]])
end

return M

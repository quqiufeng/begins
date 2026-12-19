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
--      (150,y) 进会话。
--
-- 等待策略：不用固定 sleep。
--   · 点击/按键走 vmoused 队列，轮询队列排空（usleep 10ms）确认已执行；
--   · UI 反应靠 grim 抓一小块区域做字节比对，变了就走，没变继续抓，
--     超时才放弃。区域挑有真信号的：光标/高亮/标题/按钮颜色。
--
-- 用法：
--   wx.lua open  [会话名]        进会话（点列表第一行；省略=文件传输助手）
--   wx.lua send  <会话名> <文字> 进会话并发送（唯一发消息入口）
--   wx.lua say   <会话名> <文字> 同上，旧名字
--   wx.lua type  <文字>          只输入不发
--   wx.lua clear                 清空输入框
--   wx.lua copy  [会话名]        复制最末一条正文（省略=文件传输助手，自带进会话）
--   wx.lua click X Y [区]        点一下（区：chat/row/input/bar，默认 chat；没有整窗放行）
--   wx.lua shot  OUT.png [x y w h]
--   wx.lua map                   打印坐标表
--
-- 示例：给「文件传输助手」发消息
--
--   luajit /opt/desktop/bin/wx.lua send "文件传输助手" "hello hello"
--
--   一条命令做完这些事：点会话列表第一行（目标必须置顶，或已经是当前会话）
--   -> 点输入框 -> 清空 -> 打字 -> 点 Send -> 确认库被写。
--   判据是数据库写入，不是「输入框看起来空了」。
--
--   不再走搜索框：搜索下拉不吃合成点击、整串英文一条不命中，早先那套
--   「点搜索框 -> 打字 -> 下拉里找本地会话行」从来没稳定工作过，已删。

local ffi = require("ffi")
-- open 声明成变参：带 O_CREAT 时要给 mode（见下方的几何共享页）。
ffi.cdef [[
int usleep(unsigned int usec);
typedef long ssize_t;
int open(const char *path, int flags, ...);
ssize_t read(int fd, void *buf, size_t count);
int close(int fd);
int flock(int fd, int op);
int getpid(void);
int getuid(void);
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
-- dbg 的**前向声明**：trace 要顺带记进同一本账本（见下），而 dbg 的实体在下面
-- 才定义（它要用 DBG_PATH/DBG_ON 那两个 local）。Lua 的 local 必须先声明后使用，
-- 所以这里先占个名字，定义处改成 `dbg = function`（不能写 `local function dbg`，
-- 那会另起一个新 local，把这里这个前向声明的槽位晾着）。
local dbg
local function trace(fmt, ...)
  if TRACE then io.stderr:write(string.format("wx[trace]: " .. fmt, ...)) end
  -- 2026-12-11 15:4x：trace 只走 stderr，而三条真实通路里**两条拿不到** ——
  -- bridge 由 systemd 拉起、service 没设 WX_TRACE（=0），所以 copy_last 放弃、
  -- open 没进去、气泡没找到这些外层判据在账本里**一个字都没有**，事后只能靠数
  -- ENTER 猜。现在 trace 一律顺带写进 dbg 账本，前缀 [t] 区分；账本里每行都带
  -- 时间+pid，和 vmoused journal 交叉比对时照样能钉到人。
  if dbg then
    local ok, s = pcall(string.format, fmt, ...)
    if not ok then s = tostring(fmt) end
    dbg("[t] %s", (s:gsub("\n+$", "")))
  end
end

-- 常驻调试账本（2026-12-10 22:2x）。trace 走 stderr，可在两条真实通路上都拿不到：
--   · wx-bridge 用 systemctl/子进程跑，stderr 进 journal，且 WX_TRACE 默认不开；
--   · lite 里 popen 跑，stderr 被 2>&1 混进正文（历史事故：OCR 日志顶替了消息）。
-- 于是「点错人了」事后无据可查，只能靠猜。这里再开一条**永远记、只追加**的账本：
--   /tmp/wx-debug.log（WX_DBG 可改路径，WX_DBG=0 关掉）
-- 每行带 时间 pid 步骤名：谁（哪个进程）在什么时候点/发了什么、几何多少、
-- 判据给了什么数。与 vmoused 的 journal 交叉比对，就能把「这是我的点击 vs
-- 别人的点击」分开 —— 点掉微信那次就是分不开才查了三小时。
-- 路径按 uid 分开：wx.lua 有两个身份在跑（root 的 lite/终端、box 的 bridge），
-- 共用一个 /tmp 文件时后写的会被 fs.protected_regular 挡成 Permission denied ——
-- 和 wx-ocr-first.png 同一个坑。uid 进文件名，两边各写各的，谁都不挡谁。
local DBG_PATH = os.getenv("WX_DBG") or string.format("/tmp/wx-debug-%d.log", ffi.C.getuid())
local DBG_ON   = DBG_PATH ~= "0"
local DBG_PID  = ffi.C.getpid()
dbg = function(fmt, ...)
  if not DBG_ON then return end
  local ok, s = pcall(string.format, fmt, ...)
  if not ok then s = tostring(fmt) end
  -- 只留最近 2000 行：出问题翻最近的，别让日志长到 fs 满。
  local f = io.open(DBG_PATH, "a")
  if not f then return end
  -- 带日期：只有 HH:MM:SS 时，跨天翻账本分不清「11 号 12:03」还是「昨天 12:03」，
  -- 而 bridge 的 journal 是带日期的，两边对不上就没法交叉比对。
  f:write(string.format("%s p%d %s\n", os.date("%Y-%m-%d %H:%M:%S"), DBG_PID, s))
  f:close()
end
local function dbg_rotate(max_lines)
  if not DBG_ON then return end
  max_lines = max_lines or 2000
  local f = io.open(DBG_PATH, "r")
  if not f then return end
  local lines = {}
  for line in f:lines() do lines[#lines + 1] = line end
  f:close()
  if #lines <= max_lines then return end
  local g = io.open(DBG_PATH, "w")
  if not g then return end
  for i = #lines - max_lines + 1, #lines do g:write(lines[i], "\n") end
  g:close()
end
dbg_rotate()   -- 每次启动顺手压一次

local WAYLAND_ENV = pick_wayland()

-- ---- 窗口几何：坐标表是 2560x1440 全屏量的，微信现在常驻左分栏 ------------
-- 2026-12-09 实测的死法：wx-layout 把微信摆成 1280x1440 左栏后，
--   · 校准表的 send=(2513,1409) 整个落在窗口外 → 点在 lite 侧栏上，WAL 不动，
--     恒报「send 未确认」；
--   · CHAT={430,60,2120,1230} 右边界 2550 > 1280 → grim 直接 "invalid geometry"，
--     grab 返回 nil → last_bubble 拿不到气泡 → copy 恒「未命中」，
--     新消息（例：用户发的 1+1=）根本取不到正文，也就没投给 lite。
-- 所以所有坐标都按「校准尺寸 → 当前窗口矩形」换算：
--   左栏（会话列表/搜索框/首行卡片）是固定像素宽，原样平移；
--   右边聊天区/输入框/Send 按钮随窗口缩放。
-- 窗口矩形走 sway IPC 现问，问不到就退回校准尺寸（全屏时等价于原行为）。
-- 屏幕尺寸 / 微信窗体尺寸：一律 FFI 现问，不写死。
-- 121 是 3840x2160 的电视、123/125 是 2560x1440 的显示器；微信在 wechat.conf 里
-- 跟 lite 对半分，所以窗体宽 = 屏宽/2、高 = 屏高。
-- 早先这里写死 2560x1440，换屏（或被平铺成 1/3 屏）之后整套坐标全偏 —— OCR 抓到
-- 空白区域还以为是掉登录。现在屏幕尺寸读 DRM 的 sysfs，读不到再问 sway output。
local function fread_head(path, n)
  local fd = ffi.C.open(path, 0)            -- O_RDONLY
  if fd < 0 then return nil end
  local buf = ffi.new("char[?]", n + 1)
  local got = ffi.C.read(fd, buf, n)
  ffi.C.close(fd)
  if not got or got <= 0 then return nil end
  return ffi.string(buf, got)
end

local function screen_size()
  -- /sys/class/drm/<card>-<connector>/modes 每行一个模式，第一行是首选模式。
  for _, card in ipairs({ "card0", "card1", "card2" }) do
    for _, conn in ipairs({ "HDMI-A-1", "HDMI-A-2", "DP-1", "DP-2", "DSI-1", "Virtual-1" }) do
      local s = fread_head("/sys/class/drm/" .. card .. "-" .. conn .. "/modes", 64)
      if s then
        local w, h = s:match("(%d+)x(%d+)")
        if w then return tonumber(w), tonumber(h), "drm" end
      end
    end
  end
  -- 退路：问 sway 当前输出的 rect（合成器自己知道铺在哪块屏上）。
  local sk = os.getenv("SWAYSOCK")
  if not sk then
    for _, d in ipairs({ "/run/user/1000", "/run/user/0" }) do
      local p = io.popen("ls " .. d .. "/sway-ipc.*.sock 2>/dev/null | head -1")
      local s = (p:read("*l") or ""):gsub("%s+$", "")
      p:close()
      if s ~= "" then sk = s; break end
    end
  end
  if sk then
    local p = io.popen(string.format("SWAYSOCK=%s timeout 3 swaymsg -t get_outputs 2>/dev/null", sk))
    local j = p:read("*a") or ""
    p:close()
    local w, h = j:match('"current_mode":%s*{%s*"width":%s*(%d+),%s*"height":%s*(%d+)')
    if w then return tonumber(w), tonumber(h), "sway" end
    w, h = j:match('"rect":%s*{%s*"x":%s*-?%d+,%s*"y":%s*-?%d+,%s*"width":%s*(%d+),%s*"height":%s*(%d+)')
    if w then return tonumber(w), tonumber(h), "sway-rect" end
  end
  return 0, 0, "none"
end

local SCRW, SCRH, SCR_SRC = screen_size()
-- 校准基准：wx-map.lua 里记录的 w/h（那次校准的屏幕），读不到就等当前屏幕。
local CAL_W, CAL_H = SCRW, SCRH
-- 微信窗体：屏幕一半宽 × 整屏高（wechat.conf 左微信右 lite 各占一半）。
-- 这是唯一该有的「尺寸常量」—— 它由屏幕算出来，不是写死的数字。
local PANE_W, PANE_H = math.floor(SCRW / 2), SCRH
local WIN

-- 必须逐个「真连一下」挑活的 socket：sway 重启会留死 socket，
-- 2026-12-09 实测 /run/user/1000 下同时有 .1000.607898.sock（死）和
-- .1000.693378.sock（活），原来 `ls | head -1` 永远选中死那个 →
-- swaymsg 空输出 → win_rect 返回 nil → 按 PANE_W×PANE_H（屏宽/2 × 屏高，
-- 本机 1280x1440）当矩形用的同时做整屏 OCR + 像素扫描，CPU 打满直到被超时杀掉。
-- 注：以前这里写「回退成全屏 2560x1440」，那是旧值，早改成屏宽/2 了，注释没跟上。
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
local RECT_CANDS   -- win_rect 填，geo 用来「哪扇量得出底栏用哪扇」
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

  -- 窗口标题：sway 里 name 也出现在 app_id 之前，同样记位置再配对。
  local names, m = {}, 1
  while true do
    local s, e, nm = j:find('"name":%s*"([^"]*)"', m)
    if not s then break end
    names[#names + 1] = { pos = s, name = nm }
    m = e + 1
  end

  local cands, i = {}, 1
  while true do
    local s, e, aid = j:find('"app_id":%s*"([^"]*)"', i)
    if not s then break end
    if aid == app then
      -- 先按「离 app_id 最近的前一个 rect」配对（sway 的 JSON 里 rect 在
      -- app_id 之前，且同一个节点有 rect/deco_rect/window_rect）。不能直接取
      -- 「全局最大 rect」—— 那样会挑到输出节点自己的 2560x1440。
      local near
      for _, r in ipairs(rects) do
        if r.pos < s and (not near or r.pos > near.pos) then near = r end
      end
      local nm
      for _, n in ipairs(names) do
        if n.pos < s and (not nm or n.pos > nm.pos) then nm = n end
      end
      -- 这个节点是不是键盘焦点所在：sway 把 `"focused": true` 写在节点里，
      -- 而节点区间 = 本节点 app_id 到下一个 app_id 之间。多看这一个字段就够分辨
      -- 「真界面（你正在看的那扇）」和「常驻空壳」——同尺寸、同名、同 app_id 时
      -- 光靠面积和名字分不出来（2026-12-10 反复挑错就是这么来的）。
      local zone = j:sub(e + 1, (j:find('"app_id"%s*:', e + 1) or (#j + 1)) - 1)
      local is_foc = zone:find('"focused":%s*true') ~= nil
      -- 小窗（登录窗 280x380、小弹窗 330x312）不是主窗口，2026-12-09 撞过。
      if near and near.w > 100 and near.h > 100 then
        cands[#cands + 1] = { rect = near, name = (nm and nm.name) or "", focused = is_foc }
      end
    end
    i = e + 1
  end

  -- 焦点判据：focused 只认「名字不是 app_id」的那扇。2026-12-10 19:2x 实测反例：
  -- 三格里 focused=true 偏偏挂在 name="wechat" 的空壳上（真界面 name="微信" 是
  -- focused=false），只看 focused 会把基准钉到空壳上，比原来更糟。
  local foc
  for _, c in ipairs(cands) do
    if c.focused and c.name ~= app then foc = c end
  end
  if foc then best = foc end
  -- 同一 app 多扇 toplevel 时挑面积最大的 —— 但微信 4.x 会多开一扇「同名空窗」
  -- （app_id=wechat、name=wechat、同尺寸、画面全白，2026-12-10 实测 grim 只有
  -- 19KB vs 真窗 326KB），面积打平时先挑的那个可能是空的。所以面积接近时优先
  -- 「名字不是 app_id 的那个」= 真界面（真界面标题是「微信」/会话名）。
  local best
  for _, c in ipairs(cands) do
    local area = c.rect.w * c.rect.h
    if not best then
      best = c
    else
      local barea = best.rect.w * best.rect.h
      if area > barea then
        if best.name ~= app or c.name == app or area > barea * 1.1 then best = c end
      elseif barea - area <= math.max(1, math.floor(barea * 0.1)) then
        if best.name == app and c.name ~= app then best = c end
      end
    end
  end
  -- 候选排序：焦点那扇优先（geo() 按这个顺序试量底栏），其次名字不是 app_id 的
  -- （真界面「微信」/会话名），再其次面积大的。
  -- 微信 4.x 常驻一扇 app_id=wechat、name=wechat 的空壳 toplevel，两扇同尺寸时
  -- 谁在前纯粹看 sway 树顺序 —— 早先直接取「best」就会隔几次挑到空壳（实测同一
  -- 个界面这轮报 @853,0、下一轮报 @0,0），落点整体平移 853px，点中底部图标左边
  -- 那一格（收藏/剪刀），2026-12-10 就是这么点到「收藏」的。
  table.sort(cands, function(a, b)
    local af, bf = (a.focused and a.name ~= app), (b.focused and b.name ~= app)
    if af ~= bf then return af end
    local an, bn = (a.name ~= app), (b.name ~= app)
    if an ~= bn then return an end
    return a.rect.w * a.rect.h > b.rect.w * b.rect.h
  end)
  RECT_CANDS = cands
  return best and best.rect
end

-- 该 app 的所有 toplevel（主窗 + 它弹出来的独立窗）。
-- 为什么要这个：发文件会弹出 GTK FileChooser，它在 sway 里是**另一扇窗**
-- （app_id 仍是 wechat，name="选择文件"），被平铺成半屏 853x1440，和主窗口
-- 的尺寸毫无关系。2026-12-10 的坑：拿主窗口 rect 的等比缩放去算对话框里
-- "File name" 输入框的位置，点空了 → 路径打进聊天框 → 回车把路径当文字发了出去。
local function win_list(app)
  local sk = sway_sock()
  if not sk then return {} end
  local p = io.popen(string.format("SWAYSOCK=%s timeout 3 swaymsg -t get_tree 2>/dev/null", sk))
  local j = p:read("*a") or ""
  p:close()
  if j == "" then return {} end

  local out, i = {}, 1
  while true do
    local s, e, name = j:find('"name":%s*"([^"]*)"', i)
    if not s then break end
    out[#out + 1] = { name = name, pos = s }
    i = e + 1
  end
  -- app_id 的位置用来配对：sway 先输出该节点的 name，再输出 app_id
  local res = {}
  i = 1
  while true do
    local s, e, aid = j:find('"app_id":%s*"([^"]*)"', i)
    if not s then break end
    if aid == app then
      local nm, np
      for _, n in ipairs(out) do
        if n.pos < s and (not np or n.pos > np) then nm, np = n.name, n.pos end
      end
      res[#res + 1] = nm or ""
    end
    i = e + 1
  end
  return res
end

-- GTK 选择框起来没有：wechat 多出一扇 name 含"选择文件/打开"的窗。
-- 只认这个，**绝不用坐标猜**（见上面那张坑的注释）。
local function dlg_up(app)
  app = app or os.getenv("WX_APP_ID") or "wechat"
  local names = win_list(app)
  -- 以前这里写 `if #names >= 2 then return true end`，把「多一扇窗」直接当对话框。
  -- 微信 4.x 常驻一扇同名的空白 toplevel（见 win_rect 的注释），于是对话框判定
  -- 恒为真 —— 所以只能按标题认，不能数窗口个数。
  -- ⚠ 123 盒是英文 UI（LANG=en_US.UTF-8），对话框标题是 "Select File"，
  -- 只认中文名会永远判「没弹出来」——13:49 实测：对话框明明开着（sway 树里
  -- floating_con 'Select File' wechat 617x412），dlg_up 却恒 false，四个底栏图标
  -- 全点一遍然后报「选择文件对话框没起来」。中文/英文标题都认。
  for _, nm in ipairs(names) do
    if nm:find("选择文件", 1, true) or nm:find("打开文件", 1, true) or nm:find("另存为", 1, true)
      or nm:find("Select File", 1, true) or nm:find("Open File", 1, true) or nm:find("Save As", 1, true) then
      return true
    end
  end
  -- 名字都不认识时的形状判据（跟 dlg_cancel 的 find_dlg_rect 同一套）：
  -- sway 里对话框是 floating_con、app_id=wechat、比主窗小。
  local sk = sway_sock()
  if not sk then return false end
  local p = io.popen(string.format("SWAYSOCK=%s timeout 3 swaymsg -t get_tree 2>/dev/null", sk))
  local j = p:read("*a") or ""
  p:close()
  for id in j:gmatch('"id":%s*(%d+),%s*"type":%s*"floating_con"') do
    local at = j:find('"id":%s*' .. id, 1)
    local seg = at and j:sub(at, at + 2000) or ""
    local w, h = seg:match('"rect":%s*{%s*"x":%s*-?%d+,%s*"y":%s*-?%d+,%s*"width":%s*(%d+),%s*"height":%s*(%d+)')
    if w and seg:find('"app_id":%s*"wechat"') and tonumber(w) < math.floor(PANE_W * 0.9) then
      return true
    end
  end
  return false
end

-- 等对话框出现（want=true）或消失（want=false）。轮询 sway 树，不 sleep 死等。
local function wait_dlg(want, timeout_ms)
  local spent = 0
  while spent < (timeout_ms or 6000) do
    if dlg_up() == want then
      trace("对话框 %s（%dms）", want and "已出现" or "已关闭", spent)
      return true
    end
    ffi.C.usleep(150000)
    spent = spent + 150
  end
  return dlg_up() == want
end

local function win()
  -- 这里**绝不缓存**（2026-12-10 19:2x，用户当场点破「动态都可以」的原因）：
  -- 旧代码第一行是 `if WIN then return WIN end`，而 wx.lua 的一次调用是**链式**
  -- 的——open → 点行 → 截图 → 右键 → DOWN → ENTER 全在同一个进程里跑完，
  -- 于是第一次问到的矩形被冻住整条链。偏偏这期间 sway 会重排：lite-pane 的
  -- foot 一 map，两格变三格，微信从 @0,0 1280 宽挪到 @853 853 宽。缓存的
  -- 1280 基准配上新的窗口位置，落点整体平移 853px，末尾几下正好落在左栏底部
  -- （☰ → 设置 → 账号与存储 → 退出登录）。而 `luajit -e 'loadfile(...)("map")'`
  -- 每条都是新进程，每次重新问 sway，拿到的永远是当下真值 —— 这就是「动态调用
  -- 都对、wx.lua 一跑就把微信点退出」的全部差别。
  -- 代价是每步多一次 `swaymsg -t get_tree`（实测 30~80ms），链式一条命令多几百毫秒，
  -- 换「落点永远基于此刻的窗口」，值。
  local app = os.getenv("WX_APP_ID") or "wechat"
  -- 尺寸一律由屏幕算：FFI 读到的屏宽/2 × 屏高（wechat.conf 左微信右 lite 各占一半），
  -- 全文件没有任何写死的像素尺寸。位置取 sway 报的真实 x/y（换屏/多输出/被挤到
  -- 右边时都对），sway 报不到才贴 0,0。
  -- 为什么不拿 sway 的 w/h 当尺寸：sway 树里可能多出格子（微信 4.x 常驻一扇同名
  -- 空白 toplevel），它报的宽可能是 853 而不是 1280，照着点就偏出半屏。
  local r = win_rect(app)
  -- 尺寸一律用 sway 报的**真实矩形**。以前强制 w=屏宽/2：当微信只占了半屏时
  -- grim 会向右多截一块（把 lite 那栏、甚至另一扇空壳窗截进来），geo() 于是在
  -- 别的东西上「量出」侧栏线和 2 个假图标 —— 落点全偏。真实矩形下窗口内坐标
  -- 加 r.x/r.y 就是屏幕坐标，多平铺一格也不影响。
  --
  -- 拿不到矩形时**绝不静默回退**（2026-12-10 17:0x）：旧代码把 PANE_W×PANE_H
  -- 当窗口用、照样做换算和点击，还会 `if WIN then return WIN end` 把这个猜测
  -- 缓存成「量过了」。本机屏宽/2 恰好等于真值所以看不出错，换屏/窗口不在 0,0/
  -- 多输出时就是整套假坐标，而窗口边界附近正好是「☰→设置→(670,550)」和
  -- 退出登录确认框「确定(366,755)/取消(486,755)」的地盘 —— 猜的落点能点掉它。
  -- 现在：回退只用来算「窗口该多大」给 trace 看，trusted=false，click_in_range
  -- 一律拒发，且不缓存（下次调用重新问 sway，动画/映射间隙过去就能恢复）。
  if not r then
    trace("！sway 没报 %s 的窗口矩形：尺寸按屏宽/2 猜成 %dx%d @0,0，"
      .. "但 trusted=false，本轮一个坐标都不点", app, PANE_W, PANE_H)
    dbg("win 不可信！sway 没报 %s 矩形，程序猜成 %dx%d @0,0", app, PANE_W, PANE_H)
    return { x = 0, y = 0, w = PANE_W, h = PANE_H, trusted = false }
  end
  WIN = { x = r.x, y = r.y, w = r.w, h = r.h, trusted = true }
  trace("窗口 %dx%d @%d,%d（屏幕 %dx%d/%s，屏宽/2 应为 %dx%d）",
    WIN.w, WIN.h, WIN.x, WIN.y, SCRW, SCRH, SCR_SRC, PANE_W, PANE_H)
  dbg("win %dx%d @%d,%d 屏 %dx%d 来源 %s", WIN.w, WIN.h, WIN.x, WIN.y, SCRW, SCRH, SCR_SRC)
  if r and math.abs(r.w - PANE_W) > PANE_W * 0.05 then
    trace("！sway 报宽 %d ≠ 屏宽/2 %d：微信多占/少占了一格，按实测矩形算坐标", r.w, PANE_W)
  end
  -- 窗口几何一律不碰：宽度是 wechat.conf + lite-pane(foot) 两栏决定的，
  -- 微信自己只填进 sway 给的格子。外面再 resize/move 会打乱分栏（2026-12-10
  -- 加过一段「钉成屏宽/2」，把窗口从 853 拉到 1280、连带落点全偏 → 点出边界、
  -- 手滑点到界面按钮弹出的确认框）。这里只读尺寸，用来换算坐标。
  return WIN
end

-- 主窗口判据：比这更小的一定是登录窗/弹窗，不是主界面。
-- 照小窗换算聊天区会抓到窗口外的别的东西（2026-12-09 实测抓到 lite 自己的
-- 终端，把终端文字当「新消息」投给 lite，回了一句莫名其妙的脏话）。
-- 别再拿「全屏宽度」当判据。这个值先后写死过 900 / 720，都是照「微信独占
-- 一屏」想的；用户一旦平铺（2560 分三栏 → 853、再分 → 640），main_ok 恒假，
-- open/copy 一步不跑就 die 成「先扫码登录」，看起来像掉登录，其实是判据错。
-- 唯一要挡的是登录窗（实测 280x380）和小弹窗（330x312），400x500 就够，
-- 而且和窗口怎么摆无关。
local MAIN_MIN_W, MAIN_MIN_H = 400, 500

local function main_ok()
  local r = win()
  return r.w >= MAIN_MIN_W and r.h >= MAIN_MIN_H
end

local function not_main()
  local r = win()
  return string.format("微信不在主界面（当前最大 wechat 窗口 %dx%d，多半停在登录窗/弹窗），先扫码登录",
    r.w, r.h)
end

-- 校准坐标 → 窗口坐标：**只加偏移，不做任何缩放**。
--
-- 微信 UI 不是等比缩放的：侧栏定宽（2560 上 430、1280 上 418）、会话行高定死
-- （行 1 中心 y=113、行距 60，跟窗口大小无关）、底栏图标定距贴左。所以
-- 「坐标 × r.w/CAL_W」这个假设从根上就是错的：
--   窗口被 sway 平铺成 1280 宽时，sx(88)→44，首行带子跑到 x=44..254，
--   而名字文字实际在 x=117 —— 带子左半截落在头像和空白上，
--   认不出「文件传输助手」→ open 报「第一行不是…」，或者认出别的行 → 点错会话。
-- 这就是「第一行永远点不对」的唯一原因。屏幕/窗口多大都跟它无关。
-- 贴右边界的元素（发送按钮）不走这里，走 geo() 实测。
local function sx(v)
  local r = win()
  return r.x + math.floor(v + 0.5)
end

local function sy(v)
  local r = win()
  return r.y + math.floor(v + 0.5)
end

-- 校准坐标里的矩形 -> 当前窗口里的 {x, y, w, h}
local function rect(x0, y0, x1, y1)
  local nx0, ny0, nx1, ny1 = sx(x0), sy(y0), sx(x1), sy(y1)
  return { nx0, ny0, nx1 - nx0, ny1 - ny0 }
end
local VM_CMD  = os.getenv("VM_CMD") or "/tmp/vmouse.cmd"
-- 临时文件名必须按进程唯一：wx.lua 有两个身份在跑（root 的 lite/终端、box 的
-- wx-bridge），共用 /tmp/wx-ocr-first.png 时后写的会被 fs.protected_regular 挡成
-- "Permission denied"（root 也照样写不动 box 的文件），grim 直接返回 1 →
-- OCR 拿不到图 → 认不出第一行，看起来就像「点不对」。
local UID_SUF = string.format(".%d.%d", os.time() % 1000000, math.random(1000, 9999))
local TMP     = os.getenv("WX_TMP") or ("/tmp/wx-lua" .. UID_SUF .. ".ppm")

-- 发出去的回信要留一笔账：这条消息下一秒会出现在微信库里，wx-detect 会把它当成
-- 「新消息 n+1」，wx-bridge 再把它当指令投给自己 → 回复自己的回复，无限套娃。
-- 光靠「内容相同就去重」不行（用户明确要求连发两句一样的话不能吞），必须由
-- 发送方记账、接收方认领：只有「我方刚发出去的那一句」才丢，别的照收。
local SENT = os.getenv("WX_SENT") or "/home/box/.cache/wx-sent.jsonl"

-- 出向日志：detect 只认第一行红点，而红点是**别人**发来的才有的 —— lite 自己回的
-- 那句永远不产生红点，于是整条出向链路（wx.lua 发送成功没成功）在任何一本日志里
-- 都是空白：翻 wx-bridge.log 只看到入向一句、没有反面的回答，事后核对根本不知道
-- 「这句到底回没回、回的是什么、几点回的」。所以发送方自己往同一本日志补一行，
-- 只换 tag（wx-send），tail 一次就能按时间把一问一答对齐。
local BLOG = os.getenv("WX_BRIDGE_LOG") or "/home/box/.cache/wx-bridge.log"

local function slog(fmt, ...)
  local ok, s = pcall(string.format, fmt, ...)
  if not ok then s = tostring(fmt) end
  local f = io.open(BLOG, "a")
  if not f then return end
  f:write(string.format("[wx-send %s] %s\n", os.date("%Y-%m-%d %H:%M:%S"), s))
  f:close()
end

local function record_out(text, label)
  -- label 给了就用它当正文：图片记 [图片]、文件记 [文件] 名字。
  -- 以前附件压根不记账（send_file 从来没调过 record_out），账本里只有文字，
  -- 事后翻不出「那一刻发的是图还是一句话」。
  local body = label or tostring(text)
  local f = io.open(SENT, "a")
  if not f then return end
  -- 一行一笔：<epoch>\t<YYYY-mm-dd HH:MM:SS>\t<正文>
  -- 正文里的换行/回车折成字面 \n，读回时还原。第二列是给人看的：
  -- 只有 epoch 时每次查账都得自己换算，还容易和别的机器的时区混。
  f:write(string.format("%d\t%s\t%s\n", os.time(),
    os.date("%Y-%m-%d %H:%M:%S"), (body:gsub("[\r\n]", "\n"):gsub("\n", "\\n"))))
  f:close()
  -- 同一笔也进调试账本：那里有 pid/几何，能把「这是我的发送」和别人的点击分开。
  local one = body:gsub("%s+", " ")
  if #one > 120 then one = one:sub(1, 120) .. "…（" .. #body .. "B）" end
  dbg("发送 → %s", one)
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

-- ── 几何：唯一真值，坐标全是**窗口内**坐标 ----------------------------------
-- 微信被 wechat.conf 钉在左半屏（屏宽/2 x 整屏高，1280x1440），运行期没人拖、
-- 没人缩放，所以位置是常量，不每次截图量。数字全部来自 docs/wechat.md：
--   §3   三列分隔线 x=1/61/401/1279、搜索框中心 (220,56)、首行中心 y=113、行高 65；
--   §4.4 底栏图标行中心 y=H-32、x=430/466/502/538/588（2026-12-17 a11y+像素双测，
--        旧值 446/481/518/553/603 系统性偏右 15px）、Send (1233,1408)、输入框往上 8px；
--   这些常量现在只当**兜底**：首选是 AT-SPI 结构定位（wx-a11y.lua），见 §14。
--   §5.1 聊天正文抓图范围（标题栏下 → 输入框上）。
-- 旧的两套真值已删：
--   · MAP（2560x1440 校准表）—— 其中 send=(2513,1409) 整个落在 1280 窗口外，
--     点下去打在 lite 侧栏上、WAL 不动，恒报「send 未确认」；input/tool_file 同理。
--   · REGION（同样 2560 坐标系）—— 定义了换算，却从来没人读过。
-- wx-calib.lua 还能生成 wx-map.lua，但这里不再读它：坐标恒定，读一张会漂的表
-- 只会多一个出错源。要核对常量与真实界面对不对得上，用 `wx.lua probe`。
local G = {
  -- §3 三列
  RAIL_W   = 61,     -- 功能列宽
  LIST_X0  = 62,     -- 会话列内沿
  LIST_X1  = 398,    -- 会话列右沿（2026-12-17 实测：侧栏线 401 - 3px 线宽）
  LIST_W   = 357,    -- 会话列宽（可拖，最小 160）
  SB       = 401,    -- 聊天区左沿（2026-12-17 实测 401；旧值 418 偏右 17px）
  -- §3 搜索框 / 首行
  SEARCH_X = 220,    -- 搜索框中心 x（窗口内）
  SEARCH_Y = 56,     -- 搜索框中心 y
  ROW1_Y   = 113,    -- 会话行 1 中心 y
  ROW_H    = 65,     -- 行高 = 行距（81..145 → 146..210）
  ROW_HALF = 26,     -- 标题带半高：只圈一行，跨两行会把落点顺到下一行
  HDR_PAD  = 8,      -- 会话标题带：聊天区左沿 + 8
  HDR_Y    = 16,     -- 标题带 y
  HDR_H    = 88,     -- 标题带高
  -- §4.4 底栏（y 全部按窗口下沿算，窗口多高都对）
  ICON_DY  = 32,     -- 图标行中心 = 窗底 - 32
  ICON_X   = { 430, 466, 502, 538, 588 },  -- 表情/收藏/文件夹/剪刀/麦克风（实测 12-17）
  BAR_N    = 5,      -- 图标个数（剪刀下拉箭头算在剪刀里）
  SEND_X   = 1234,   -- Send 按钮中心 x（1280 宽时；别直接用，见 SEND_DX）
  VOICE_X  = 1187,   -- 语音/键盘圆图标（1280 宽时）
  SEND_DX  = 46,     -- Send/语音都贴着聊天区右沿：x = 窗右沿 - 46（1280-1234）
  INPUT_UP = 8,      -- 输入框中心 = 图标行往上 8px
  -- §5.1 聊天正文抓图范围（窗口内）
  CHAT_TOP = 60,     -- 上沿：标题栏下
  CHAT_PAD = 12,     -- 左沿：聊天区左沿 + 12（避开头像列）
  CHAT_R   = 10,     -- 右沿：窗右 - 10
  CHAT_BOT = 150,    -- 下沿：窗底 - 150（输入框上边框 y=1299）
}
local ICON_FILE = 3  -- G.ICON_X 里文件夹的下标（发文件/图片）

-- 前向声明：geo() 定义在下面，但 click_in_range（更靠前）就要问它「侧栏线到底
-- 在哪」。G 里那些常量是 **1280x1440 窗口**下量出来的，窗口被平铺成 853 时
-- 侧栏线不是 418 —— 以前拿 418 当边界，等于把「会话列」判宽 162px，
-- 落点校验和气泡定位一起偏，最后打到左栏底部 ☰（设置→账号与存储→退出登录）。
-- 所以：几何只认实测，量不出来就一个点都不发。
local geo, sb_now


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

-- 串行闸门（2026-12-10 20:1x）：所有鼠标/键盘都往同一个 /tmp/vmouse.cmd 队列追加，
-- vmoused 按行顺序执行。两个 wx.lua 进程同时点（bridge 的 copy 撞上人工 luajit -e）
-- 时，两边的「右键→DOWN→ENTER」会在同一队列里交错，落点全乱 —— 那次
-- 「确认框一直挂着，最后一下点到确定、微信被登出」就是这么来的。
-- 用 flock 按**进程**持有：每个 wx.lua 都是短命进程，第一次注入时拿锁，退出即释放，
-- 拿不到就排队等（默认 20s），等不到宁可死掉也不插队点。
local LOCK_PATH = os.getenv("WX_LOCK") or "/tmp/vmouse.lock"
local LOCK_WAIT = tonumber(os.getenv("WX_LOCK_WAIT") or "20000")
local lock_fd, lock_held = nil, false
local function lock_take()
  if lock_held then return end
  local f = io.open(LOCK_PATH, "a")
  if f then f:close() end
  -- O_CLOEXEC 是**必须**的：以前这里是 open(path, 0)，没有 CLOEXEC，于是锁 fd
  -- 被 io.popen 起的每一个子进程继承（wl-copy / grim / wl-paste / OCR）。
  -- 2026-12-11 14:2x 实测：一次 `wl-copy` 不认 SIGTERM（timeout 5 只发 TERM），
  -- 它父进程早死了，这个孤儿 wl-copy 仍攥着继承来的 flock →
  -- 之后每一次 copy 都「等 20000ms 仍拿不到注入锁」直接退出，
  -- bridge 侧表现就是「有消息、剪贴板也有字，但一条都没投出去」。
  -- 锁只属于 wx.lua 本进程，任何子进程都不该带着它跑。
  local fd = ffi.C.open(LOCK_PATH, 0x80000)    -- O_RDONLY|O_CLOEXEC
  if fd < 0 then die("打不开锁文件 " .. LOCK_PATH) end
  local spent = 0
  while ffi.C.flock(fd, 2 + 4) ~= 0 do         -- LOCK_EX|LOCK_NB
    if spent >= LOCK_WAIT then
      ffi.C.close(fd)
      die(string.format("等 %dms 仍拿不到注入锁 %s：另一个 wx 正在点击，本进程不插队",
        LOCK_WAIT, LOCK_PATH))
    end
    ffi.C.usleep(100000)
    spent = spent + 100
  end
  lock_fd, lock_held = fd, true
end

-- 放下注入锁。锁只该罩住「一串注入」那几秒；OCR / a11y 扫树 / 等界面这些
-- 长活儿（盒上实测 10~27s）攥着不放，别的 wx 进程（bridge 的 send）就会在
-- vm() 里干等 LOCK_WAIT —— 2026-12-19 日志实证：sweep 13:00:18 双击 rail 后
-- 带着锁 OCR 了 27s，13:00:34 的 send 一直等到 13:00:49 才打出 click（15s 空档）。
local function lock_release()
  if lock_fd then
    ffi.C.flock(lock_fd, 8)      -- LOCK_UN
    ffi.C.close(lock_fd)
  end
  lock_fd, lock_held = nil, false
end

-- 追加一行给常驻 vmoused，然后轮询到队列被吃干净（不是固定延时）
local function vm(line, timeout_ms)
  lock_take()
  -- 不能直接用 io.open(path,"a")：那带 O_CREAT，而内核 fs.protected_regular=2
  -- 会让 root 在 /tmp（sticky）里 O_CREAT 打开属 box 的文件直接 EACCES
  -- （2026-12-19 14:15 实测：wx-bridge 跑 root、detect 跑 box 建的文件 →
  -- 「打不开 /tmp/vmouse.cmd」有消息取不到正文）。已有文件走 r+ 追加，
  -- 只有文件真不存在时才 O_CREAT 自建。
  local f = io.open(VM_CMD, "r+")
  if f then f:seek("end") else f = io.open(VM_CMD, "a") end
  if not f then die("打不开 " .. VM_CMD .. "（vmoused 没跑？systemctl status vmoused）") end
  f:write(line .. "\n")
  f:close()
  dbg("vm> %s", line)            -- 每一条注入都记账：这是「谁点的」唯一凭据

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
  dbg("vm! %s 超时 %dms（指令已入队，队列没排空）", line, timeout_ms or 4000)
  return false                   -- 超时，但指令已入队
end

local M = {}

-- 选择文件对话框是否开着（调试/外部脚本可用）：wx.lua dlg_up
M.dlg_up = function() return dlg_up() end
M.trace = trace   -- trace 定义在文件前部（窗口几何那节要用）

-- 左键统一守卫（2026-12-10 15:36 点出「退出登录」之后定的死规矩）。
-- 左键打出去收不回来，所以**所有**左键都从这里过一遍，允许落在哪由 tag 决定：
--   chat  聊天正文（默认）      row  会话行（open 专用）
--   input 聊天输入框            bar  底栏：图标/Send/语音
-- 越界就**丢弃**，绝不夹边界 —— 夹边界正是「右键 +5,+5 被屏幕边缘推回、
-- 落到第 3 项」那类事故的来源。
--
-- 这里原先还有第五个 tag `menu`，含义是「整扇窗口全放行」，只给 CLI 的
-- `wx.lua click X Y` 手动调试口用。2026-12-10 17:3x 把它删掉了，理由是它
-- 本身不是校验而是装饰：tag 由调用方自报，谁想点哪儿就报个能过的 tag，
-- 于是四个「退出登录」真坐标（☰ / 设置 / 670,550 / 确认框 366,755）全都
-- 在窗口内、全都算合格 —— 校验一句话都没拦，反而让我以为有兜底。
-- 现在没有「任意像素」这条路：CLI 的 click/dclick 也必须报 tag，可用的只有
-- 上面四个语义区，☰ 和对话框按钮一个都不在里面。
-- 退出登录到底在哪（2026-12-10 16:54–16:56 逐帧实测，journalctl -u vmoused
-- 九条指令 + 九张截图一一对应）：左栏左下 ☰(30,1404) 开出的菜单只有
-- 聊天文件/聊天记录管理/锁定/意见反馈/设置 五项，**里面没有退出登录**；
-- 真正入口是 设置(100,1391) → 左栏「账号与存储」→ 账号行右侧按钮 (670,550)
-- → 确认框「确定」(366,755) /「取消」(486,755)。
-- 所以误点左栏底部本身不会直接退出，但它会开出「☰ → 设置」这条路，
-- 退出登录就挂在路尽头 —— 后面任何一次算错的落点都能点掉它。照样一次都不许点。
-- rail = 最左 60px 竖栏**上半段**的七个 tab（聊天/通讯录/收藏/朋友圈/视频号/
-- 搜一搜/小程序，y 97..421）。底部 Mobile/More 那两枚（More 就是 ☰，
-- 「☰ → 设置 → 账号与存储 → 退出登录」的源头）**故意不在 rail 里** ——
-- click_in_range 的 rail 分支把 y 卡在 r.y+900 以内。
local CLICK_TAGS = { chat = true, row = true, input = true, bar = true, rail = true }

local function click_in_range(x, y, tag)
  local r = win()
  -- 矩形不可信（sway 没报窗口，win() 只给了个猜的框）→ 一律不发。
  -- 这是最后一道闸：宁可这一轮什么都不做，也不许拿猜的坐标去点。
  if r.trusted == false then
    trace("！丢弃 %s %d,%d：窗口矩形不可信（sway 没报），不点", tag, x, y)
    dbg("拒发 %s %d,%d：窗口矩形不可信", tag, x, y)
    return false
  end
  local sbm = sb_now()
  if not sbm then
    trace("！丢弃 %s %d,%d：侧栏线没量出来（几何不可用），不点", tag, x, y)
    dbg("拒发 %s %d,%d：侧栏线没量出来", tag, x, y)
    return false
  end
  local xmin, xmax = r.x + sbm + 8, r.x + r.w - 4
  local ok
  if tag == "row" then
    ok = x >= r.x + 8 and x <= r.x + sbm - 8
         and y >= r.y and y <= r.y + r.h - 56
  elseif tag == "bar" then
    ok = x >= r.x and x <= r.x + r.w
         and y >= r.y + r.h - 56 and y <= r.y + r.h
  elseif tag == "rail" then
    -- 左栏 tab 带：x 在最左 80px、y 在窗顶到 r.y+900（底部 Mobile/More/☰ 排除）。
    ok = x >= r.x and x <= r.x + 80 and y >= r.y and y <= r.y + 900
  elseif tag == "input" then
    -- 输入框带：原先卡 h-72..h-24（=1368..1416）是照像素常量写的；a11y 实测输入框
    -- 是 [421,1308 842x79]（中心 1347 = h-93），落在老带外面会被闸门丢掉 → 下限放到 h-200。
    ok = x >= xmin and x <= xmax
         and y >= r.y + r.h - 200 and y <= r.y + r.h - 24
  else
    ok = x >= xmin and x <= xmax
         and y >= r.y + G.HDR_H and y <= r.y + r.h - 56
  end
  if not ok then
    trace("！丢弃 %s 左键 %d,%d：不在允许区域（窗口 %dx%d @%d,%d）",
      tag, x, y, r.w, r.h, r.x, r.y)
    dbg("拒发 %s %d,%d：不在允许区域（窗口 %dx%d @%d,%d 侧栏线 %d）",
      tag, x, y, r.w, r.h, r.x, r.y, sbm)
  else
    dbg("放行 %s %d,%d", tag, x, y)
  end
  return ok
end

function M.click(x, y, tag)
  tag = CLICK_TAGS[tag] and tag or "chat"
  if not click_in_range(x, y, tag) then return false end
  return vm(string.format("click %d %d", x, y))
end
-- ESC 是唯一的「一按就把微信登出」的键（12-17 两次实测：ESC 打到微信主窗，
-- 2s 后 sway 树里就挂出「Log out?」floating_con）。所以 ESC 也要过闸：
-- 只在**真有模态浮窗**（选择文件 / 确认框）时才发，那时 ESC 的语义是「关掉这层」；
-- 没浮窗时这一发 ESC 落在主窗上 = 退出登录，一个键都不许发。
-- 闸必须 fail-closed：sway 树读不到（sock 不在/超时）就当「没有浮窗」拒发。
local esc_gate  -- 在 find_dlg_rect 之后赋值（工具在那节才定义）

function M.key(name)
  local k = name:upper()
  if k == "ESC" and esc_gate and not esc_gate() then
    trace("ESC 被闸拦下：窗口里没有模态浮窗（ESC 打在微信主窗上就是「退出登录」）")
    dbg("ESC 被闸拦下（无浮窗）—— 不发")
    return false
  end
  return vm("key " .. k)
end
-- 双击走同一套 tag，默认聊天列（它只在 CLI 排错路径上用，但闸门一致）
function M.dclick(x, y, tag)
  tag = CLICK_TAGS[tag] and tag or "chat"
  if not click_in_range(x, y, tag) then return false end
  return vm(string.format("dclick %d %d", x, y))
end
-- 右键同样只有一处调用（copy_once），也走聊天正文区判据：右键只该点在气泡上。
-- 落到侧栏/底栏会弹出「头像/更多」那类菜单 —— 那些菜单的第一项就是「退出登录」，
-- 只要菜单开得出来，后面任何一次算错坐标的左键都可能把它点掉。不开这个头。
function M.right(x, y)
  if not click_in_range(x, y, "chat") then return false end
  return vm(string.format("right %d %d", x, y))
end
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

-- 粘贴：先 wl-copy 进剪贴板，再 Ctrl+V。
-- 为什么不用 M.type 逐字符打：GTK FileChooser 的 Name 框带自动补全，
-- wtype 一个字一个字地喂，路径里出现 `/` 或 `.` 时会弹出补全候选并抢焦点，
-- 后半截打进去就丢/乱，回车换来的是一扇不关的对话框（2026-12-10 实测）。
-- 用户给的做法就是这一条：对话框弹出 → 粘完整路径 → 回车。
function M.paste(text)
  if not popen_ok("wl-copy " .. shq(text)) then return false end
  ffi.C.usleep(120000)          -- 剪贴板所有权移交要一拍
  return popen_ok(WAYLAND_ENV .. " wtype -M ctrl -k v -m ctrl")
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
--
-- 2026-12-11 14:2x：这个 2 是**错的**，而且错在最贵的地方 —— wx-detect 每 TICK
-- 也在抓图，微信重绘时同一扇窗口 grim 实测 0.75~2.0s（15 次里 2 次顶到 2.01s 被
-- timeout 砍掉）。copy_once 一轮至少要两张（右键前底片 + 菜单后高亮），单张 13%
-- 的墙 → 一次取正文动辄 25%+ 直接死在「右键前底片拍不到，不按 ENTER」，
-- bridge 那边表现就是「收到消息了、剪贴板也有字，就是没投出去（只复制不处理）」，
-- 连试 20 轮全败。抓不到图重来一张远比丢一条消息便宜：预算放到 6s，
-- 并且失败当场重拍一次（不重拍的话 TICK 里 3 次重试也全是同一堵墙）。
local GRAB_TIMEOUT = tonumber(os.getenv("WX_GRAB_TIMEOUT") or "6")

local function grab(x, y, w, h, out)
  local cmd = string.format("%s timeout %d grim -g '%d,%d %dx%d' -t ppm %s",
    WAYLAND_ENV, GRAB_TIMEOUT, x, y, w, h, out)
  for i = 1, 2 do
    if popen_ok(cmd) then return true end
    if i == 1 then trace("抓图 %d,%d %dx%d 第 1 次没抓到（grim 超时/失败），重拍", x, y, w, h) end
  end
  return false
end

local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local d = f:read("*a")
  f:close()
  return d
end

-- 调试截图：任何时候想「看一眼当时屏幕上是什么」就调它。
-- 落 /tmp/wx-dbg-<tag>-<pid>-<n>.png，返回路径（失败 nil）。
-- 用 PNG 不用 PPM：出问题的是人，人要看图 —— 2560x1440 的 PPM 有 11MB，
-- 转一次还得再等 ffmpeg。grim 直接出 PNG。
-- 截图开关：一张 grim 实测 0.8~1.5s，copy 一次两张，最多多花 3s（COPY_TIMEOUT=75
-- 的预算里放得下）。嫌慢就 WX_DBG_SHOT=0 只留文字账本。
local DBG_SHOT = DBG_ON and os.getenv("WX_DBG_SHOT") ~= "0"
local DBG_SHOT_N = 0
local function dbg_shot(tag, x, y, w, h)
  if not DBG_SHOT then return nil end
  DBG_SHOT_N = DBG_SHOT_N + 1
  local out = string.format("/tmp/wx-dbg-%s-p%d-%d.png", tag, DBG_PID, DBG_SHOT_N)
  local geom
  if w and h then
    geom = string.format("-g '%d,%d %dx%d'", x, y, w, h)
  else
    geom = ""                      -- 不给区域 = 整屏
  end
  local ok = popen_ok(string.format("%s timeout %d grim %s %s 2>/dev/null",
    WAYLAND_ENV, GRAB_TIMEOUT, geom, out))
  if not ok then dbg("shot %s 失败", tag) return nil end
  dbg("shot %s → %s", tag, out)
  return out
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
-- 用途：把所有「猜像素」的判据换成「认字」——会话列表第一行、右侧标题、
-- 最末气泡、右键菜单的 Copy 行。库/模型缺失时各调用点退回原像素判据，
-- 不是二选一的死路。
local OCR_MOD
local function ocr()
  if OCR_MOD ~= nil then return OCR_MOD or nil end
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = src:match("^(.*)/[^/]*$") or "."
  -- 现在 wx.lua 与 wx-ocr.lua 同在 /opt/desktop/bin（2026-12-10 之前 wx.lua
  -- 还部署在 /opt/wechat/bin，那时只认同目录 → OCR 恒不可用，header_is 判不出
  -- 会话、首行也点不成）。保留同目录优先 + 退到 desktop 那份的双兜底：
  -- 把这一整个目录搬到别处跑（如从仓库直接跑）时 OCR 仍然可用，
  -- 模型是全路径 /opt/desktop/models，与脚本位置无关。
  local ok, m = pcall(dofile, dir .. "/wx-ocr.lua")
  if not ok then ok, m = pcall(dofile, "/opt/desktop/bin/wx-ocr.lua") end
  OCR_MOD = (ok and type(m) == "table" and m.available()) and m or false
  trace("OCR %s\n", OCR_MOD and "就绪" or ("不可用: " .. tostring(ok and m and m.error or m)))
  return OCR_MOD or nil
end

-- ── AT-SPI 无障碍结构定位（照 lite helper/a11y.lua 搬来的 wx-a11y.lua）---------
-- 与「截图扫像素」互补：Qt 把每个控件（底栏图标/Send/左栏 tab/按钮）以
-- role+name+屏幕矩形挂在无障碍树上，按控件名直接拿矩形比扫像素稳得多，也不随
-- 语言/字号/列宽漂移（123 是英文 UI：Send File / Send / Emoji 都是英文名）。
-- 三条硬前提：微信带 QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1（wx-run.sh 导出）、
-- 盒上有 at-spi2-core、root 侧连 box 的 at-spi 总线（wx-a11y.lua 自动指，否则
-- apps=0）。拿不到就返回 nil，调用方**照旧回退**到像素/常量路径。
local A11Y_MOD
local function a11y()
  if A11Y_MOD ~= nil then return A11Y_MOD or nil end
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = src:match("^(.*)/[^/]*$") or "."
  local ok, m = pcall(dofile, dir .. "/wx-a11y.lua")
  if not ok then ok, m = pcall(dofile, "/opt/desktop/bin/wx-a11y.lua") end
  A11Y_MOD = (ok and type(m) == "table" and m.locate) and m or false
  trace("a11y %s\n", A11Y_MOD and "就绪" or ("不可用: " .. tostring(ok and (m and m.error or m) or m)))
  return A11Y_MOD or nil
end

-- 按控件名查矩形（**真实屏幕像素**）：names 是候选名数组（英文/中文两套），
-- role 是 role 子串（默认 button：Qt 上登录窗是 "button"，主窗可能是
-- "push button"，两边都含 button）。只认 showing 的，隐藏的同名控件不参与。
-- 返回 { x,y,w,h,cx,cy,name }；找不到返回 nil。
-- 深度**必须给到 30**：微信 4.1 的聊天区控件（底栏 5 个图标 / Send / 输入框 /
-- 会话标题）挂在无障碍树 13~20 层，卡在 12 层就只剩左栏 tab —— 表现是「a11y
-- 里找不到 Send File」，然后退回像素路径（2026-12-17 实测，见 docs/wechat.md §14）。
-- 快照复用窗口：整棵树一次 ~2.2s（D-Bus 延迟主导），一个窗口内所有查询共用
-- 快照（header_is / list_item_a11y / bar_pt_a11y / input_pt 都不再各扫一遍）。
local A11Y_TTL = 15000

local function a11y_rect(names, opts)
  local m = a11y()
  if not m then return nil end
  opts = opts or {}
  if type(names) == "string" then names = { names } end
  for _, nm in ipairs(names) do
    local rr = m.locate({ app = opts.app or "wechat", role = opts.role or "button",
                          name = nm, showing = true, exact = opts.exact,
                          ttl_ms = opts.ttl_ms or A11Y_TTL,
                          max = opts.max or 8000, depth = opts.depth or 30 })
    if rr and rr.cx and rr.cx > 0 and rr.cy and rr.cy > 0 then return rr, nm end
  end
  return nil
end

-- 同 role 的所有 showing 节点（按屏幕区域自己筛；比如输入框的 name 是当前会话名）
local function a11y_all(opts)
  local m = a11y()
  if not m or not m.locate_all then return nil end
  opts = opts or {}
  local list = m.locate_all({ app = opts.app or "wechat", role = opts.role,
                              name = opts.name, exact = opts.exact, showing = true,
                              ttl_ms = opts.ttl_ms or A11Y_TTL,
                              max = opts.max or 8000, depth = opts.depth or 30 })
  return list
end

-- 抓一块区域做 OCR，返回的框坐标已换成屏幕坐标（b.sx/b.sy 是左上角）。
-- 用 grim 直接剪裁：整屏 2560x1440 识别要 6s，一条竖栏 0.3-0.8s。
local function ocr_boxes(X, Y, W, H, tag)
  local m = ocr()
  if not m then return nil end
  local out = "/tmp/wx-ocr-" .. (tag or "r") .. UID_SUF .. ".png"
  if not popen_ok(string.format("%s timeout %d grim -g '%d,%d %dx%d' %s",
      WAYLAND_ENV, GRAB_TIMEOUT, X, Y, W, H, out)) then return nil end
  local ok, bs = pcall(m.boxes, out)
  if not ok or not bs or #bs == 0 then return nil end
  for _, b in ipairs(bs) do
    b.sx, b.sy = b.x + X, b.y + Y
  end
  return bs
end

--------------------------------------------------------------------- 几何实测
-- 一个窗口抓一次 ppm，从画面上量出侧栏分隔线、底栏图标、工具栏行高。
-- 为什么不用「校准坐标 × 比例」：微信界面根本不是等比缩放的 ——
--   · 侧栏基本定宽（2560 上 430、1280 上 418）；
--   · 底栏图标定距左贴（2560 上文件夹在 x=503，1280 上在 446，等比算给 251）；
--   · 发送按钮贴右边距（2560 上离右边 47，1280 上 53）。
-- 三条规则各不相同，任何单一比例都会偏。实测就没有这些假设：换屏、换分辨率、
-- 被 sway 平铺成别的宽度，量出来的都是当下真实的像素。
local GEO

-- 侧栏线只有一个来源：实测。量不出来就返回 nil，调用方必须拒发点/拒抓图。
-- 以前这里是「窗口约等于 1280 就直接用 G.SB=418」，窗口平铺成 853 时那条捷径
-- 把 418 当成侧栏线，于是会话列被多判 162px、聊天区左沿整体右移 162px。
sb_now = function()
  local g = geo()
  if g and g.sb then return g.sb end
  return nil
end

local function win_ppm(rr)
  -- rr：可选，geo() 要逐扇候选窗试量时必须指定是哪一扇；不给就问 sway 要焦点那扇。
  local r = rr or win()
  local out = "/tmp/wx-geo" .. UID_SUF .. ".ppm"
  if not popen_ok(string.format("%s timeout %d grim -g '%d,%d %dx%d' -t ppm %s",
      WAYLAND_ENV, GRAB_TIMEOUT, r.x, r.y, r.w, r.h, out)) then return nil end
  local f = io.open(out, "rb")
  if not f then return nil end
  local d = f:read("*a")
  f:close()
  local toks, i = {}, 1
  while #toks < 4 do
    local _, e = d:find("[^%s]+", i)
    if not e then return nil end
    toks[#toks + 1] = d:sub(i, e)
    i = e + 1
  end
  return { d = d, i0 = i + 1, w = r.w, h = r.h,
           px = function(img, x, y)
             local o = img.i0 + y * img.w * 3 + x * 3
             return img.d:byte(o), img.d:byte(o + 1), img.d:byte(o + 2)
           end }
end

-- 侧栏分隔线：侧栏灰(≈230) → 聊天白(≈250) 的一次跳变。多行投票防被头像/文字干扰。
local function sidebar_x(img)
  local votes = {}
  for k = 3, 7 do
    local y = math.floor(img.h * k / 10)
    local lo, hi = math.floor(img.w * 0.12), math.floor(img.w * 0.7)
    local prev = img.px(img, lo, y)
    for x = lo + 1, hi do
      local v = img.px(img, x, y)
      if v >= prev + 8 then
        votes[x] = (votes[x] or 0) + 1
        break
      end
      prev = v
    end
  end
  local best, n = nil, 0
  for x, c in pairs(votes) do
    if c > n or (c == n and best and x < best) then best, n = x, c end
  end
  return best
end

-- 底栏：先在靠近窗口底部的若干行里找「暗像素最多」的那行（图标行），
-- 再把该行上的暗像素按列聚成簇 —— 每簇就是一个图标，顺序从左到右。
local function toolbar(img, sb)
  local x0, x1 = sb + 4, math.min(img.w - 4, sb + 420)
  if x1 <= x0 then return nil end
  local besty, bestn = nil, 0
  -- 只在贴底的窄带里找图标行。窗口是「半屏宽 × 整屏高」(1280x1440)，h-200
  -- 那条带会把聊天正文也圈进来：正文行能暗到 97 个像素，比图标行（约 20 个）
  -- 暗得多，"取最暗一行"就取到最后一条气泡（2026-12-10 13:40 实测
  -- ty=1240、icons=1 → geo 判"量不到几何"，probe/send 一起瞎）。图标行中心
  -- 恒在窗底 -32（G.ICON_DY），字形上下各 10px，h-64 起扫足够且不含正文。
  for y = math.max(img.h - 64, 1), img.h - 3 do
    local n = 0
    for x = x0, x1, 2 do
      if img.px(img, x, y) < 170 then n = n + 1 end
    end
    if n > bestn then bestn, besty = n, y end
  end
  if not besty or bestn < 6 then return nil end
  -- 在图标行上下各取几行做「列投影」，簇边界更稳
  local cols = {}
  -- 下界夹到 img.h-1：besty 可能落在最后一行（img.h-3），besty+10 越界后
  -- img.px 返回 nil -> `nil < 170` 直接报错（2026-12-19 窗口挪到 640,0 后
  -- 缓存键不匹配、重测几何时踩到，sweep 整个崩掉）。
  for x = x0, x1 do
    local n = 0
    for y = math.max(besty - 10, 0), math.min(besty + 10, img.h - 1) do
      if img.px(img, x, y) < 170 then n = n + 1 end
    end
    cols[x] = n
  end
  local icons, cur = {}, nil
  for x = x0, x1 do
    if cols[x] >= 1 then
      cur = cur or { a = x, b = x }
      cur.b = x
    elseif cur then
      if cur.b - cur.a >= 8 then                      -- 过滤 1-2px 噪点
        icons[#icons + 1] = math.floor((cur.a + cur.b) / 2)
      end
      cur = nil
    end
  end
  if cur and cur.b - cur.a >= 8 then
    icons[#icons + 1] = math.floor((cur.a + cur.b) / 2)
  end
  return besty, icons
end

-- 实测结果（窗口内坐标），全程缓存：一次会话量一次就够。
-- 量一次几何。**必须重试**：微信每次被点会话行都会重载右侧面板，
-- 那一刻整个聊天区是一片空白 —— 底栏图标全没了。早先第一版就在这里量到
-- sb=418 但 toolbar=nil，还把这个半成品缓存下来，于是后面「底栏 1 个图标全试过」
-- 恒失败、图片永远发不出去。所以：量不全不算数，等它重绘完再量。

-- 几何落盘缓存（2026-12-11）：GEO 只是**进程内**缓存，而 wx.lua 的真实调用形态
-- 是一条命令一个进程（wx-bridge -> `timeout 75 luajit dynamic.lua`），进程一退
-- GEO 就没了。于是每条新消息都要重新抓一张整窗图、逐像素扫一遍才拿到侧栏线/
-- 底栏图标 —— 实测 16.1s 里有 1.7s 纯花在这一步（grim#1 14.85 -> grim#2 16.57，
-- 中间没有一次 swaymsg，全是 Lua 里扫像素）。
-- 用户口径：「各种尺寸就启动的时候调用一次就可以了」。所以按**窗口真实矩形**
-- （x,y,w,h，sway 报的）分条落盘：同一尺寸量一次就够，之后任何进程读文件即可；
-- 窗口被拖、被平铺成别的宽度、换屏 → 矩形变了 → 键不命中 → 自己重新量一条。
-- 只认「量全」的样本（有工具栏行且图标数 > 0），跟 GEO 的缓存条件一致；
-- 落盘值再做一次合理性检查（侧栏线必须在窗口内、图标不能超出右沿），
-- 坏样本直接丢掉重测，绝不让一条脏记录带偏落点（那条的后果是点进退出登录）。
-- 强制重测：WX_GEO_REFRESH=1。
-- 跨进程共享走 ffi mmap(MAP_SHARED)：一条命令一个进程（见上），但几何是
-- **跨进程只读**的数据 —— 谁先量到谁写，后来的进程直接映射同一页读走。
-- 文件只当 backing store（一个 4KB 页，常驻 page cache，读它不碰磁盘），
-- 不再有 open/read/parse：拿到指针就是 cdata，比读文本少一次系统调用和一次
-- 字符串切分。用户口径：「有缓存就可以了，lua 是单线程的」。
--
-- 布局（全 int32，一页装得下）：
--   wgeo_map_t { magic, ver, pad[6] }  + 8 * wgeo_rec_t
--   wgeo_rec_t { x,y,w,h, sb,ty,n, seq, icons[16], crc }
-- 键 = 窗口真实矩形 (x,y,w,h)。窗口换尺寸/换屏/被平铺 → 键不命中 → 自己量一条；
-- 8 条槽按 seq 淘汰最旧的，多分辨率并存。
--
-- 写序：先写字段，**最后**写 crc（x86 store 有序）。读者只认 crc 对得上的记录，
-- 于是两个进程撞同一槽时最坏结果是「读不到 → 重量一次（1.5s）」，
-- 绝不会拿半截字段去算落点（那后果是点进退出登录）。单线程进程内没有别的风险：
-- GEO 一旦填上就再也不进这段代码。
local GEO_MM     = os.getenv("WX_GEO_MM") or "/home/box/.cache/wx-geo.mm"
local GEO_REFRESH = os.getenv("WX_GEO_REFRESH") == "1"
local GEO_SLOTS   = 8
local GEO_ICONS   = 16
local GEO_MAGIC   = 0x5747454F            -- 'WGEO'（普通数字：uint32 字段跟
local GEO_VER     = 1                    --   int64 cdata 比较恒 false，用数字）

ffi.cdef[[
typedef struct {
  int32_t  x, y, w, h, sb, ty, n, seq;
  int32_t  icons[16];
  uint32_t crc;
} wgeo_rec_t;
typedef struct {
  uint32_t  magic, ver, pad[6];
  wgeo_rec_t rec[8];
} wgeo_map_t;
int ftruncate(int fd, long length);
void *mmap(void *addr, size_t length, int prot, int flags, int fd, long offset);
int munmap(void *addr, size_t length);
char *strerror(int e);
]]

local GEO_O_RDWR, GEO_O_CREAT, GEO_O_RDONLY = 2, 0x40, 0
local GEO_PROT_RW, GEO_PROT_R     = 3, 1        -- PROT_READ|PROT_WRITE / PROT_READ
local GEO_MAP_SHARED              = 1

local geo_map_p, geo_map_w, geo_ro_dead   -- 映射指针、是否可写、只读路径已确认没有文件

local function geo_detach()
  if geo_map_p then ffi.C.munmap(geo_map_p, ffi.sizeof("wgeo_map_t")) end
  geo_map_p, geo_map_w = nil, nil
end

-- 读：只 mmap 一页，不读文件内容。失败一律返回 false（退化成「每次都量」，不报错死）。
-- 注意**不能把失败一律记住**：同一个进程里先 geo_load（只读、文件还没建 → 失败）
-- 再 geo_save（要写、本该 O_CREAT 建出来）是正常顺序，记住只读失败就会让
-- 保存永远走不到 open（2026-12-11 20:32 踩到：errno 显示 Success 而文件根本没建）。
local function geo_attach(want_write)
  if geo_map_p then
    if want_write and not geo_map_w then geo_detach()   -- 只读映射升可写：重开一次
    else return geo_map_p, geo_map_w end
  elseif geo_ro_dead and not want_write then
    return false, false
  end
  local size = ffi.sizeof("wgeo_map_t")
  local fd
  if want_write then
    -- 第三个参数必须 ffi.cast 成 int：cdef 里 open 是 `...`，LuaJIT 对变参
    -- 位置的 Lua number 一律按 double 传，mode=384 到内核手里变成 0
    -- → 文件落成 `----------`（2026-12-11 20:31 实测踩到）。
    fd = ffi.C.open(GEO_MM, bit.bor(GEO_O_RDWR, GEO_O_CREAT), ffi.cast("int", 384)) -- 0600
  end
  if not fd or fd < 0 then
    fd = ffi.C.open(GEO_MM, GEO_O_RDONLY)
  end
  if not fd or fd < 0 then
    local e = ffi.string(ffi.C.strerror(ffi.errno()))
    if not want_write then
      geo_ro_dead = true                         -- 只读且没文件：本进程不再试（省日志）
    else
      trace("几何缓存：%s 建不了/开不了可写（%s），本进程仍用刚量到的值", GEO_MM, e)
    end
    return false, false
  end
  local prot = GEO_PROT_R
  if want_write then
    if ffi.C.ftruncate(fd, size) == 0 then prot = GEO_PROT_RW end
  end
  local p = ffi.C.mmap(nil, size, prot, GEO_MAP_SHARED, fd, 0)
  ffi.C.close(fd)
  if p == nil or ffi.cast("intptr_t", p) == -1 then
    return false, false
  end
  geo_map_p = ffi.cast("wgeo_map_t *", p)
  geo_map_w = (prot == GEO_PROT_RW)
  if geo_map_w and geo_map_p.magic ~= GEO_MAGIC then
    -- 首次使用（或别人写过一半）：初始化头，记录的 crc 全 0 → 读者一律不认。
    ffi.fill(geo_map_p.rec, ffi.sizeof("wgeo_rec_t") * GEO_SLOTS)
    geo_map_p.ver   = GEO_VER
    geo_map_p.magic = GEO_MAGIC
  end
  return geo_map_p, geo_map_w
end

-- FNV-1a over rec 的前 96 字节（x..seq 共 8 个 int32 + 16 个 icons）
local geo_crc_off = 4 * 8 + 4 * GEO_ICONS      -- 96
local function geo_crc(rec)
  local b = ffi.cast("const uint8_t *", rec)
  local h = 0x811C9DC5
  for i = 0, geo_crc_off - 1 do
    h = bit.bxor(h, b[i])
    h = bit.tobit(h * 0x01000193)
  end
  return h
end

local function geo_key(r)
  if not (r and r.trusted ~= false) then return nil end
  return r.x, r.y, r.w, r.h
end

local function geo_plausible(g, r)
  if not (g and g.sb and g.toolbar_y and #(g.icons or {}) > 0) then return false end
  if g.sb < 100 or g.sb >= r.w - 100 then return false end
  if g.toolbar_y < r.h / 2 or g.toolbar_y >= r.h then return false end
  for _, x in ipairs(g.icons) do
    if x < g.sb or x >= r.w then return false end
  end
  return true
end

local function geo_load(r)
  if GEO_REFRESH then return nil end
  local kx, ky, kw, kh = geo_key(r)
  if not kx then return nil end
  local m = geo_attach(false)
  if not m or m.magic ~= GEO_MAGIC then return nil end
  for i = 0, GEO_SLOTS - 1 do
    local rec = m.rec[i]
    if rec.n > 0 and rec.n <= GEO_ICONS and rec.crc == geo_crc(rec)
       and rec.x == kx and rec.y == ky and rec.w == kw and rec.h == kh then
      local g = { w = kw, h = kh, sb = rec.sb,
                  toolbar_y = rec.ty, icons = {} }
      for j = 0, rec.n - 1 do g.icons[#g.icons + 1] = rec.icons[j] end
      if geo_plausible(g, r) then
        trace("几何缓存：共享页 slot %d 命中（%d,%d,%d,%d → sb=%d ty=%d）",
          i, kx, ky, kw, kh, g.sb, g.toolbar_y)
        return g
      end
      trace("几何缓存：%d,%d,%d,%d 那条不可信（sb=%d ty=%d %d 个图标），丢掉重测",
        kx, ky, kw, kh, rec.sb, rec.ty, rec.n)
      return nil
    end
  end
  return nil
end

local function geo_save(r, g)
  local kx, ky, kw, kh = geo_key(r)
  if not kx then return end
  if not geo_plausible(g, r) then
    trace("几何缓存：本次样本不合格，不写共享页")
    return
  end
  local m, w = geo_attach(true)
  if not m or not w or m.magic ~= GEO_MAGIC then
    trace("几何缓存：%s 映射不可写（权限？），本进程仍用刚量到的值", GEO_MM)
    return
  end
  -- 先找同键槽；没有就找空槽；都满淘汰 seq 最小的（最旧）。
  local slot, oldest, oldest_seq
  local maxseq = 0
  for i = 0, GEO_SLOTS - 1 do
    local rec = m.rec[i]
    if rec.seq > maxseq then maxseq = rec.seq end
    if rec.n == 0 and rec.crc == 0 and not slot then slot = i end
    if rec.x == kx and rec.y == ky and rec.w == kw and rec.h == kh then slot = i end
    if not oldest_seq or rec.seq < oldest_seq then oldest, oldest_seq = i, rec.seq end
  end
  if not slot then slot = oldest or 0 end
  local rec = m.rec[slot]
  rec.crc = 0                                  -- 先作废，写一半时读者不会认
  rec.x, rec.y, rec.w, rec.h = kx, ky, kw, kh
  rec.sb, rec.ty, rec.n       = g.sb, g.toolbar_y, #g.icons
  rec.seq                     = maxseq + 1
  for j = 0, GEO_ICONS - 1 do
    rec.icons[j] = g.icons[j + 1] or 0
  end
  rec.crc = geo_crc(rec)                        -- 最后一步，提交
  trace("几何缓存：共享页 slot %d 已提交（%d,%d,%d,%d → sb=%d ty=%d 图标 %d 个）",
    slot, kx, ky, kw, kh, g.sb, g.toolbar_y, #g.icons)
end

function geo()
  if GEO then return GEO end
  -- §3/§4.4 固定锚点先行：窗口被 wechat.conf 钉在左半屏（1280x1440），用户不拖
  -- 不缩放，侧栏线 418、图标行中心 = 窗底-32、图标 x 全固定 → **不截图、不 OCR**。
  -- 只有窗口不是那份钉死的尺寸（tb_ok 假）才退回下面逐像素实测。
  -- 2026-12-10 21:2x 删掉「窗口≈1280 就用 G 常量」这段捷径。它是所有「落点偏到
  -- 左栏底部 → ☰ → 退出登录」的总源头：捷径一旦命中，侧栏线就永远是 418，
  -- 而窗口实际多宽没人再看。现在**每次都实测**（结果进程内缓存，一次会话量一次）。
  local r0
  do
    local r = win()
    if r and r.trusted == false then return nil end
    r0 = r
  end
  -- 同一窗口矩形量过一次就直接用文件里那条，不再抓图扫像素（见上面 GEO_CACHE）。
  do
    local g = geo_load(r0)
    if g then
      trace("几何：命中落盘缓存（窗口 %dx%d @%d,%d）侧栏线 x=%d 工具栏 y=%s 底栏 %d 个",
        g.w, g.h, r0.x, r0.y, g.sb, tostring(g.toolbar_y), #g.icons)
      GEO = g
      return g
    end
  end
  local sb, ty, icons, w, h
  local mrect                    -- 真正量出结果的那扇窗（落盘缓存的键用它）
  -- 量到侧栏线但量不出底栏图标的那扇窗（见下面「量不全只清底栏」的注释）。
  local sb_only
  -- 候选窗逐个试：同一进程可能有两扇 toplevel（空壳 + 真界面），只有真界面
  -- 量得出侧栏线和底栏图标。**哪扇量得出来就用哪扇**，别信 sway 报的先后。
  local cands = { { x = (WIN and WIN.x) or 0, y = (WIN and WIN.y) or 0,
                   w = (WIN and WIN.w) or PANE_W, h = (WIN and WIN.h) or PANE_H } }
  for _, c in ipairs(RECT_CANDS or {}) do
    local dup = false
    for _, d in ipairs(cands) do if d.x == c.rect.x and d.y == c.rect.y then dup = true end end
    if not dup then cands[#cands + 1] = { x = c.rect.x, y = c.rect.y, w = c.rect.w, h = c.rect.h } end
  end
  for ci, cd in ipairs(cands) do
   -- 尺寸必须用 sway 报的真实矩形。这里曾经写死 w = PANE_W（屏宽/2 = 1280）：
   -- 微信被平铺成 853 宽时，geo() 一进去就把 win() 的 853 改写成 1280，
   -- 之后再没人知道窗口右沿其实在 853+853=1706 之前。copy_once 的落点校验
   -- 用 r.x + r.w - 4 当右界，于是「1186 落在窗口内」被判为合法 —— 那一下
   -- 右键打在**相邻那扇微信窗的会话列**里，会话列底部就是左栏 ☰。
   -- （此处原先写「菜单第一项是退出登录」，2026-12-10 16:5x 实测推翻：☰ 菜单
   -- 只有聊天文件/聊天记录管理/锁定/意见反馈/设置，退出登录在 设置→账号与存储 里。）
   -- 不往 WIN 里写：WIN 只由 win() 填（它每次都重新问 sway）。这里用量到的这扇
   -- cd 直接去抓图，免得「候选窗」和「win() 认为的主窗」互相顶。
   if ci > 1 then trace("几何：第 1 扇量不出底栏，换第 %d 扇 @%d,%d", ci, cd.x, cd.y) end
   -- 上一帧的原始数据，用来判「面板到底有没有在重绘」。
   local prev_d
   for attempt = 1, 10 do
    local img = win_ppm(cd)
    if img then
     -- 两帧**逐字节相同** = 屏幕根本没在变，后面几次重拍只会拿到同一张图。
     -- 2026-12-11 20:11 实测：grim 一张整窗 1.2~2.0s，10 次白等 12~20s；
     -- 20:06 那次首次 copy 就栽在「聊天区没开会话」上 —— geo() 被调了 4 次，
     -- 每次 10 张全空图 ≈ 13s，合计 56s（那次 copy 总耗时 69s）。
     -- 不丢成功路径：真在重绘时（动画/贴图）每帧都不同，照样试到第 10 次；
     -- 账本里「第 3 次量才成功」那种情况，前 3 帧互不相同，不受影响。
     if img.d == prev_d then
       trace("几何：第 %d 帧和第 %d 帧完全相同（屏幕没在重绘）-> 不再重拍", attempt, attempt - 1)
       break
     end
     prev_d = img.d
      w, h = img.w, img.h
      sb = sb or sidebar_x(img)
      if sb then
        ty, icons = toolbar(img, sb)
        if ty and #icons > 0 then
          if attempt > 1 then trace("几何：第 %d 次量才成功（前几次面板在重绘）", attempt) end
          break
        end
      end
    end
    if attempt < 10 then ffi.C.usleep(200000) end
   end
   if ty and #(icons or {}) >= 2 then mrect = cd; break end   -- 这扇窗量全了，就用它
   -- 量不全**只**清底栏，别把已量到的侧栏线一起丢掉。
   -- 2026-12-10 22:0x 实测：微信没打开任何会话时聊天区是空的，微信根本不渲染
   -- 输入栏和图标行 → toolbar() 恒 nil（整条 y=h-64..h-3 的 x=sb+4..sb+420
   -- 一个暗像素都没有）→ 原先那行把 sb 一起清成 nil → geo() 返回 nil →
   -- sb_now() 为 nil → open() 静默 return nil → copy_last 放弃 →
   -- wx-bridge 连挂两条「取不到正文（copy 未命中）」。而 open 只需要侧栏线
   -- 定位第 1 行，底栏跟它没关系。
   if sb and not sb_only then sb_only = { w = w, h = h, sb = sb } end
   sb, ty, icons = nil, nil, nil
  end
  if not sb then
    if sb_only then
      trace("实测：只有侧栏线 x=%d（底栏图标行不存在，聊天区大概没开会话），不缓存", sb_only.sb)
      return { w = sb_only.w, h = sb_only.h, sb = sb_only.sb, icons = {} }
    end
    return nil
  end
  -- 只缓存量全的结果；量不全也返回（让调用方退到校准表），但不落缓存，
  -- 下次进来重新量，避免一次坏样本污染整条会话。
  local g = { w = w, h = h, sb = sb, toolbar_y = ty, icons = icons or {} }
  if ty and #g.icons > 0 then
    GEO = g
    -- 只有「量和缓存键是同一扇窗」才落盘，免得把候选窗的几何记到主窗键下。
    if mrect and r0 and mrect.x == r0.x and mrect.y == r0.y
       and mrect.w == r0.w and mrect.h == r0.h then
      geo_save(r0, g)
    end
  end
  trace("实测：窗口 %dx%d 侧栏线 x=%d 工具栏 y=%s 底栏图标 %d 个%s",
    g.w, g.h, g.sb, tostring(ty), #g.icons,
    (#g.icons > 0 and (" 首个 x=" .. g.icons[1]) or ""))
  return g
end

-- 底栏图标行：常量在 G（docs/wechat.md §4.4），这里只剩「窗宽对不对得上」的判据。
-- 窗口还是 wechat.conf 那一格（屏宽/2）才认常量；被人手动拖过就走实测 geo()。
local function tb_ok(r)
  -- 判据不是「宽度等于屏宽/2」：G 里的底栏常量全是**窗口内**坐标，跟窗口多宽
  -- 无关（图标 446..603、输入区从侧栏 418 起）。只要窗口右沿还容得下最右那个
  -- 图标，常量就有效。以前按「宽 == 屏宽/2」判，微信被平铺成 853 时判假，
  -- 于是每次都要退到 geo() 截图实测 —— 而 geo() 自己又把窗口改写成 1280，
  -- 两个错叠起来才把落点送到左栏底部（☰ → 设置 → 账号与存储里的退出登录）。
  local last = G.ICON_X[#G.ICON_X]
  return r.w >= last + 40 and r.w > G.SB + 40
end

-- 输入框：底栏图标行往上 8px、聊天区水平中央。输入区很大，几个像素无所谓；
-- 关键是「在聊天区里、不在侧栏」。
local function input_pt()
  local r = win()
  -- ① AT-SPI：输入框是聊天区底部那条 role="text" 的节点，name 就是当前会话名
  --    （123 实测 text "File Transfer" [421,1308 842x79] → 中心 842,1347）。
  --    name 事先不知道，所以取全部 text 节点再按屏幕区域筛：cx 在侧栏线右侧、
  --    cy 贴在窗底 40..200px 这条里（输入区在底栏上面）。
  local list = a11y_all({ role = "text" })
  if list then
    local sbm = sb_now() or G.SB
    for _, rr in ipairs(list) do
      if rr.cx > r.x + sbm and rr.cx < r.x + r.w
         and rr.cy > r.y + r.h - 200 and rr.cy < r.y + r.h - 40 then
        trace("输入框走 a11y → %d,%d (%s)", rr.cx, rr.cy, tostring(rr.name))
        return rr.cx, rr.cy
      end
    end
  end
  local g = geo()
  if g and g.toolbar_y then
    return r.x + g.sb + math.floor((g.w - g.sb) / 2), r.y + g.toolbar_y - 8
  end
  -- 常量与实测都不可用时按定义算：聊天区水平中央、图标行往上 INPUT_UP。
  -- 宽度用真实窗宽（r.w），不是屏宽/2 —— 窗口只在 853 宽时两者差 427px。
  return r.x + G.SB + math.floor((r.w - G.SB) / 2), r.y + r.h - G.ICON_DY - G.INPUT_UP
end

-- 文件夹图标：底栏从左数第 3 个。微信 4.1 实测次序是
-- 1=表情 2=收藏 3=文件夹 4=剪刀(截图) 5=麦克风 —— 早先注释写「2=文件」，
-- 照它点第 2 簇点中的是**收藏**（2026-12-10 用户当场指出）。
-- 早先还按校准表比例算过，1280 窗口里算成 x=251 —— 落在会话列表里，点下去是切会话。
-- 现在直接给常量：窗口钉死在半屏，位置恒定，一次点击到位。
-- 底栏图标名 = Qt 无障碍树里 button 的 name，**123 上实测**（英文 UI，
-- LANG=en_US.UTF-8；中文 UI 的候选名并排放在后面当兜底）。2026-12-17 实测原样：
--   [417,1395 28x28] button "Send Sticker(Alt+E)"         → 中心 431,1409
--   [453,1395 28x28] button "Send Favorites​Item"（带零宽空格）→ 467,1409
--   [489,1395 28x28] button "Send File"                    → 503,1409
--   [525,1395 26x28] button "Screenshot(Alt+A)"            → 538,1409
--   [575,1395 28x28] button "Voice Input (Hold Ctrl+Super)"→ 589,1409
-- 注意 "Screenshot" 也命中旁边那个 "Hide window screenshot"，所以候选名写全
-- "Screenshot(Alt+A)"；"Send File" 别退化成 "File"（会命中别的）。
--
-- 控件名随 UI 语言变，但**中英文就是一一对应的翻译**（123 英文 UI：Contacts，
-- 中文 UI：通讯录）——所以只写一对「英文 = 中文」，候选取 { 英文, 中文 }，
-- 不堆同义别称（"Emoji"/"文件"/"Favorites" 这类自造兜底名全删了，靠不住还误导）。
local EN_ZH = {
  ["Weixin"] = "微信",
  ["Contacts"] = "通讯录",
  ["Favorites"] = "收藏",
  ["Moments"] = "朋友圈",
  ["Channels"] = "视频号",
  ["Search"] = "搜一搜",
  ["Mini Programs Panel"] = "小程序",
  ["Mobile"] = "手机",
  ["More"] = "更多",
  ["Send Sticker"] = "表情",
  ["Send Favorites"] = "收藏",
  ["Send File"] = "发送文件",
  ["Screenshot(Alt+A)"] = "截图",
  ["Voice Input"] = "语音输入",
  ["Send"] = "发送",
}
local function en_zh(en)
  local zh = EN_ZH[en]
  if zh then return { en, zh } end
  return { en }
end
local BAR_NAMES = {
  [1] = en_zh("Send Sticker"),
  [2] = en_zh("Send Favorites"),
  [3] = en_zh("Send File"),
  [4] = en_zh("Screenshot(Alt+A)"),
  [5] = en_zh("Voice Input"),
}
-- Send 按钮：树上叫 "Send"（[1208,1395 51x27] → 中心 1233,1408）。必须 exact，
-- 子串 "Send" 会先命中 "Send Sticker"。
local SEND_NAMES = en_zh("Send")

-- 用 AT-SPI 结构定位底栏第 i 个图标，返回**屏幕坐标**；拿不到返回 nil。
-- 判据再加一道闸：矩形必须落在聊天区内（x > 侧栏线）且贴着窗底
-- （cy > 窗底 - 120），免得同名控件出现在别处（比如菜单里的「Send File…」）。
local function bar_pt_a11y(i)
  local names = BAR_NAMES[i]
  if not names then return nil end
  local rr = a11y_rect(names, { role = "button" })
  if not rr then return nil end
  local r = win()
  if not r then return nil end
  local sbm = sb_now() or G.SB
  if rr.cx <= r.x + sbm or rr.cx >= r.x + r.w then
    trace("a11y：图标 %d「%s」落在聊天区外 (%d,%d)，不认", i, rr.name, rr.cx, rr.cy)
    return nil
  end
  if rr.cy < r.y + r.h - 120 or rr.cy > r.y + r.h then
    trace("a11y：图标 %d「%s」不在底栏带内 (%d,%d)，不认", i, rr.name, rr.cx, rr.cy)
    return nil
  end
  return rr.cx, rr.cy, rr
end

-- 左栏导航（rail）：屏幕最左那条 60px 竖栏上的七个 tab。AT-SPI 里位置：
--   button "Weixin"     [1,97  60x36]   聊天
--   button "Contacts"   [1,145 60x36]   通讯录
--   button "Favorites"  [1,193 60x36]   收藏
--   button "Moments"    [1,241 60x36]   朋友圈
--   button "Channels"   [1,289 60x36]   视频号
--   button "Search"     [1,337 60x36]   搜一搜
--   button "Mini Programs Panel" [1,385 60x36]  小程序
--   button "Mobile" [1,1339] / "More" [13,1387]  底部两枚
-- （123 英文 UI 实测 2026-12-17；中文是同一个控件名的翻译，走 EN_ZH）
local RAIL_NAMES = {
  chat      = en_zh("Weixin"),
  contacts  = en_zh("Contacts"),
  favorites = en_zh("Favorites"),
  moments   = en_zh("Moments"),
  channels  = en_zh("Channels"),
  search    = en_zh("Search"),
  mini      = en_zh("Mini Programs Panel"),
  mobile    = en_zh("Mobile"),
  more      = en_zh("More"),
}
-- 用 AT-SPI 结构定位左栏 rail 上的一枚 tab，返回屏幕坐标 + 矩形；拿不到 nil。
-- 闸：矩形必须在**最左 80px**（r.x..r.x+80）且宽 <= 80 —— 左栏以外同名按钮
-- （菜单里的 Contacts…）不算，见 docs/wechat.md §14.9。
local function rail_pt_a11y(key)
  key = tostring(key or ""):lower()
  local names = RAIL_NAMES[key] or { key }
  local rr = a11y_rect(names, { role = "button" })
  if not rr then return nil end
  local r = win()
  if not r then return nil end
  if rr.cx < r.x or rr.cx > r.x + 80 or rr.w > 80 then
    trace("a11y：rail「%s」不在最左 80px 内 (%d,%d %dx%d)，不认", key, rr.x, rr.y, rr.w, rr.h)
    return nil
  end
  return rr.cx, rr.cy, rr
end

-- Send 按钮：AT-SPI 结构定位（exact 名，防 "Send Sticker" 抢命中）。
-- 现在发文字走回车、不点它，留着给 probe 与「回车失灵」时兜底。
local function send_pt_a11y()
  local rr = a11y_rect(SEND_NAMES, { role = "button", exact = true })
  if not rr then return nil end
  local r = win()
  if not r then return nil end
  local sbm = sb_now() or G.SB
  if rr.cx <= r.x + sbm or rr.cx >= r.x + r.w then return nil end
  if rr.cy < r.y + r.h - 120 or rr.cy > r.y + r.h then return nil end
  return rr.cx, rr.cy, rr
end

local function tool_file_pt()
  local r = win()
  -- ① AT-SPI 结构定位（首选）：按控件名拿矩形，不扫像素、不碰常量
  local ax, ay = bar_pt_a11y(ICON_FILE)
  if ax then
    trace("文件夹图标走 a11y → %d,%d", ax, ay)
    return ax, ay
  end
  -- ② 像素实测（win_ppm + 列聚簇）
  local g = geo()
  if g and g.toolbar_y and g.icons[ICON_FILE] then
    return r.x + g.icons[ICON_FILE], r.y + g.toolbar_y
  end
  -- ③ 最后才用常量（窗口钉死 1280x1440 时才准）
  return r.x + G.ICON_X[ICON_FILE], r.y + r.h - G.ICON_DY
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

--------------------------------------------------------------------- 搜本地会话行

-- 会话列表首行卡片的 x 起点（左栏 88，工具栏绿图标在 40，别混）。
local ROW_X = 88

-- 取消息的落点永远是「文件传输助手」，它常驻列表第一行，不需要谁报名字。
-- open/copy 的名字参数因此可以省：省了就用它。别的会话要显式给名。
local DEFAULT_CHAT = "文件传输助手"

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
  -- timeout -k：wl-paste 挂住时 TERM 不认也得死（见下面 clip_set 的注释）
  local p = io.popen(WAYLAND_ENV .. " timeout -k 1 3 wl-paste -n 2>/dev/null")
  local t = p:read("*a") or ""
  p:close()
  return t
end

-- wl-copy 必须带超时：它是「把内容交给合成器的剪贴板服务端」的异步领养，
-- 服务端不 ack 时进程会一直挂着，io.popen 就永远等 —— 2026-12-09 实测：
-- `wx.lua copy` rc=124（被外层 110s 杀），bridge 同步 popen 跟着堵死半小时，
-- state 里正文被 2>&1 混进的 `[ocr] …` 日志顶替，投给 lite 的指令成了垃圾。
local function clip_set(s)
  -- -k 1：wl-copy 不认 SIGTERM 是真的（2026-12-11 14:2x 抓到一个孤儿 wl-copy
  -- 活着、攥着从父进程继承的 flock，害得后面每次 copy 都拿不到注入锁）。
  -- 只发 TERM 等于没杀，1s 后补 KILL 才真收得干净。
  return popen_ok(WAYLAND_ENV .. " timeout -k 1 5 wl-copy -n " .. shq(s) .. " >/dev/null 2>&1")
end

-- 聊天区：避开右侧头像列和底部输入框（输入框 y≈1360 起）
-- 聊天正文整块：x 从左侧会话列表右边（~430）到窗口右边，y 从标题栏下方到输入框上方。
-- 早先这里写的是 { 900, 980, 1600, 370 }——那是照着「长会话、消息贴底」量出来的，
-- 短会话（只有两三条）消息贴在顶部 y≈130，整块区域里根本没有气泡，
-- OCR 和像素双路都返回 nil，copy 永远报「聊天区没找到气泡」。
-- 取整块再用「最靠下的一条」当最新，长会话/短会话都对。
-- 范围 = 窗口内：左 SB+12（避开头像列）、右 窗右-10、上 60（标题栏下）、
-- 下 窗底-150（输入框上边框 y=1299 = 1440-141）。窗口多高多宽都跟着走。
local function chat()
  local r = win()
  local x0 = (sb_now() or G.SB) + G.CHAT_PAD
  return { r.x + x0, r.y + G.CHAT_TOP,
           math.max(120, r.w - x0 - G.CHAT_R), math.max(120, r.h - G.CHAT_TOP - G.CHAT_BOT) }
end

-- 最末一条消息的落点：**一次截屏、两路判据，取更靠下的那条**。
--
-- 为什么要两路：微信里我方消息头像在右边（窗右 64px），对方消息头像在左列、
-- 右边那块是空白。早先是「头像路命中就 return，后面两路永远轮不到」，于是
-- 最后一条若是对方发来的，头像路从下往上扫到的第一段是**上一条我方消息**，
-- copy 读回的旧文本与上一轮相同，bridge 判定「没新消息」→ 新消息静默漏掉。
-- 现在两路都算出来，按段的下沿比大小：谁在上面谁是旧消息。
--
-- 为什么合成一次截屏：grim 单帧 1.1~1.5s 是**固定延迟、与分辨率无关**，
-- 分成两次 grim 就白花 1.2s；而头像列本来就在聊天区截图范围内，只要按 x
-- 划一条分界 AVL —— 左边扫气泡色（绿/纯白），右边 AV_W 宽扫头像。
--
-- §5.1/§5.6 实测（1280x1440，2026-12-10）：聊天背景恒 (250,250,250)；
-- 头像矩形 36x36 恒在 x1221..1256，头像内与背景同色的像素只占 1.5%
-- （全在圆角抗锯齿边），最稀一行仍有 31 个非背景像素（阈值 AV_MINROW=20）；
-- 绿气泡右沿只到 x1206，与头像列差 10px 不重叠。
local AV_W      = 64    -- 头像列宽（气泡右沿在窗右-73，取 64 截不到气泡）
local AV_HMIN   = 25    -- 头像高度下限（35 是常态，缩略图/圆角会差一两像素）
local AV_HMAX   = 45    -- 上限：再高说明两段被并成一段了
local AV_MINROW = 20    -- 一行里至少这么多个非灰底像素才算「这行有头像」
local AV_GAP    = 4     -- 段内允许的断行（圆角、白衣服会断一两行）
-- 头像左沿往左多少 = 气泡正文区。实测（2026-12-10 14:51，125）：
--   「1+1=」气泡屏幕 x1140..1212，头像左沿 1221，气泡右沿距头像左沿只有 9px。
--   早先写 100（假设气泡很宽）→ 落点 1121 掉到气泡左边的空白区，
--   **右键不弹菜单**，menu_win 抓到的是页面别的灰块（1432..1438 高 7），
--   copy 恒失败、bridge 全记「取不到正文」。
--   取 35：头像左沿-35 落在最短气泡（约 72px 宽）的中心偏右，长气泡更不可能落空。
local AV_DX     = 35    -- 头像左沿往左这么多 = 气泡正文区

local function last_msg_px()
  local r = win()
  local c = chat()
  local X, Y, W, H = c[1], c[2], c[3], c[4]
  local AVL = (r.x + r.w - AV_W) - X        -- 头像列左界（图内坐标）
  if AVL < 120 or AVL >= W - 20 then AVL = W - AV_W end   -- 窗比预期窄时的兜底
  if W < 120 or H < 120 then return nil end

  local out = "/tmp/wx-last" .. UID_SUF .. ".ppm"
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
  -- 头像里有天空、白衣服这类近白块，所以不能判「暗」，只能判「不是中性灰」：
  -- 纯白头像(255,255,255) 与灰底(250,250,250) 差 5，够开；再要求三通道相等才算底，
  -- 偏色的底也漏不过去。
  local function head(xx, yy)
    local rr, g, b = at(xx, yy)
    if rr > 240 and g > 240 and b > 240 then
      return not (math.abs(rr - g) < 5 and math.abs(g - b) < 5)
    end
    return true
  end


  -- 路二：气泡色（绿=我方，纯白=对方）。只在头像列左边扫，免得把头像里的
  -- 白块算成气泡、把落点 x 平均到头像上。
  local function bubble_pt()
    -- 阈值不能写死。原来定 cnt>=60 是照着「copytest-1705」那种长消息量的，
    -- 结果短消息（"test" 最宽一行只有 52 个绿像素）整段被跳过，于是往上找到
    -- 倒数第二条，copy 读回来的永远是上一条。
    -- 改成：逐行只要见到绿色/纯白就算进气泡（背景是 250 灰，不会误中），
    -- 靠「连续行」把同一个气泡攒成一段；段内最宽一行还要够宽（>=24）才认，
    -- 免得把图标、绿点之类的小色块当气泡。
    local MIN_ROW, MIN_WIDE, GAP = 15, 24, 10
    local top, bottom, midx, nrow, gap, wide = nil, nil, 0, 0, 0, 0
    for yy = H - 1, 0, -1 do
      local n, sx = 0, 0
      for xx = 0, AVL - 1 do
        local rr, g, b = at(xx, yy)
        -- 2026-12-11：原来只认对方纯白气泡（>251），把绿气泡（is_green）排除掉，
        -- 理由是「最后一条常常是我的回复」。但「文件传输助手」这个会话里
        -- **手机发来的消息同步下来也是右侧绿气泡**，白气泡一个都没有
        -- （实测整块聊天区纯白像素最多的一行只有 3 个），于是 bubble_pt 恒空、
        -- last_bubble 恒 nil、copy 永远取不到正文。
        -- 改成绿/白都认：取最靠下那一段就是屏幕上的最新一条。
        -- 回声（我自己刚发出去的回复）由 bridge 按正文内容去重，不靠颜色分敌我。
        if (rr > 251 and g > 251 and b > 251) or is_green(rr, g, b) then
          n = n + 1; sx = sx + xx
        end
      end
      if n >= MIN_ROW then
        if not bottom then bottom = yy end
        top, gap = yy, 0
        midx, nrow = midx + math.floor(sx / n), nrow + 1
        if n > wide then wide = n end
      elseif bottom then
        gap = gap + 1
        if gap > GAP then break end        -- 气泡之间的空档，不是同一个气泡了
      end
    end
    if not bottom or nrow == 0 or wide < MIN_WIDE then return nil end
    return X + math.floor(midx / nrow), Y + math.floor((top + bottom) / 2), Y + bottom
  end

  -- 最靠下的那一段气泡（绿或白）= 屏幕上的最新一条消息。
  local bx, by, bb = bubble_pt()
  if bx then
    trace("最新消息气泡 下沿 %d → %d,%d", bb, bx, by)
    return bx, by
  end
  return nil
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
  local SW, SH = SCRW, SCRH      -- 屏尺寸来自 FFI，不写死
  local X, Y = x - MENU_DX, y - MENU_DY
  -- 抓图区域必须整块落在屏内。越界不会报错，grim 会把超出的一截补成纯黑，
  -- 而纯黑正好满足下面「暗像素」的判据：median x 落进黑边 → card() 恒 false
  -- → 第一项永远找不到，最后在聊天区某行误命中，点下去点到菜单中间。
  if X + MENU_W > SW then X = SW - MENU_W end
  if Y + MENU_H > SH then Y = SH - MENU_H end
  if X < 0 then X = 0 end
  if Y < 0 then Y = 0 end
  dbg("menu_win 点击点 %d,%d → 抓图 %dx%d @%d,%d", x, y, MENU_W, MENU_H, X, Y)
  return X, Y, MENU_W, MENU_H
end


--------------------------------------------------------------------- 落点三级

local TIME_ONLY = "^%d?%d:%d%d$"

-- 最末气泡落点：只剩像素一路（2026-12-11 按用户要求删掉 OCR 兜底）。
--   last_msg_px 里只有 bubble_pt：绿/白气泡都认，取最靠下那一段 = 最新一条。
local function last_bubble()
  local x, y = last_msg_px()
  if not x then
    trace("气泡路没命中，本轮不点（OCR 兜底已按用户要求移除）")
    return nil
  end

  -- 铁律（2026-12-10 15:01 / 15:24 两次把落点送进左栏底部的真凶）：
  -- 落点必须落在**聊天列**里，否则一次都不点。
  -- 抓下来的 wx-ocr-menu.*.png 显示的整块是会话列表（顶部还是「魔声&这是个
  -- 吃货 沟通群」「丰主播（抖学）」那些行），由 menu_win 的 X=x-200=20 反推
  -- 落点 x≈220 —— 也就是气泡定位偏进了左栏。而会话列表底部就是 ☰，
  -- 点开是 设置 → 账号与存储 → 退出登录 这条链（2026-12-10 16:5x 实测），
  -- 这跟菜单认没认出无关：只要右键/左键的**坐标本身**在左栏底部，
  -- 菜单弹不弹都是在拿微信赌运气。
  -- 三级路径（头像/气泡/OCR）都可能偏，所以校验放在出口统一做一次。
  local r = win()
  local sbm = sb_now()
  if not sbm then return nil end
  local xmin, xmax = r.x + sbm + 8, r.x + r.w - 4
  -- y 必须也在聊天列里：上界是聊天区顶，下界取输入框上边框（chat() 的底）。
  -- 只卡 x 不够 —— 左栏底部 ☰(30,1404) 和底栏图标都在 y≈1400 一带，
  -- x 落在聊天列、y 偏到底栏，照样会开出 ☰ → 设置 → 退出登录 那条路。
  local c = chat()
  local ymin, ymax = c[2], c[2] + c[4] - 8
  if x < xmin or x > xmax or y < ymin or y > ymax then
    trace("落点 %d,%d 掉出聊天列（x %d..%d, y %d..%d），本轮不点",
      x, y, xmin, xmax, ymin, ymax)
    return nil
  end
  return x, y
end

-- 右键菜单第一项：**像素优先，OCR 只做兜底**（用户口径 2026-12-10）。
-- 为什么翻过来：菜单卡片底色恒 247、第一项就是最上面那簇暗像素，判据与文案无关，
-- 一轮只要 1s grim + 扫一小块；而 OCR 要加载 dict（6623 字）再跑一遍，实测 2~4s，
-- 菜单第一项「高亮条」判据（键盘路径的门禁，2026-12-10 16:4x 实测）。
-- 为什么还要判：ENTER 在微信里带着输入框焦点就是「发送消息」，菜单没弹出来时
-- 按下去就等于替人发一条，绝不能赌。所以 ENTER 前必须看见高亮条。
-- 高亮色实测 #01c376 / #00c275（r≈0 g≈195 b≈118）；我方绿气泡是 #9df29f
-- （r≈157），r<60 一刀就把它排掉；底栏发送按钮的绿只有 47px 宽、语音波形更窄，
-- 而高亮条是整条。实测高亮条只有 152px 宽（#01c376，y 1071..1102，x 1135..1286）：
-- 菜单开在聊天列右缘，被窗口边界裁掉一半。所以门限取 100，不能像先前那样给 200，
-- 否则菜单明明弹出来了也永远判不中。
-- 返回高亮的屏幕 y 与该行绿像素数；判不出返回 nil。
-- 右键**之前**先在同一个矩形拍一张底片。为什么必须有这张：
-- 「看到品牌绿就按 ENTER」这个判据是假的 —— 设置页「账号与存储」右边那颗
-- 「退出登录」按钮、确认框的「确定」按钮，用的就是同一个 #01c376。屏幕若停在
-- 设置页/确认框上，右键点不出菜单，menu_highlight_y 却照样扫到一大片绿、
-- 判成「菜单已弹出」，ENTER 就把那颗绿按钮按了 —— 这就是 wx.lua 一跑微信就
-- 退出的机制。颜色本身分不出「菜单高亮条」和「绿色按钮」，只有「这块画面
-- 变了没有」能分：真弹出菜单，整个 380x560 区域必被卡片盖掉一大片。
local function menu_snap(x, y, out)
  local X, Y, W, H = menu_win(x, y)
  if not grab(X, Y, W, H, out) then return nil end
  local d = slurp(out)
  if not d then return nil end
  local i = ppm_body(d)
  if not i then return nil end
  return d, i, X, Y, W, H
end

local function menu_highlight_y(x, y, before)
  local X, Y, W, H = menu_win(x, y)
  local out = "/tmp/wx-menu" .. UID_SUF .. ".ppm"
  if not grab(X, Y, W, H, out) then return nil end
  local d = slurp(out)
  if not d then return nil end
  local i = ppm_body(d)
  if not i then return nil end
  local rowbytes = W * 3

  -- 「右键前后变没变」提前算：它不只用来判菜单弹没弹，还要当成
  -- 「这次失败该不该按 ESC」的唯一依据回给调用方（见 copy_once 收场逻辑）。
  -- 以前的顺序是先判颜色/形状、最后才判变化量，于是「菜单压根没弹」和
  -- 「弹了但不认」对外是同一个 nil，调用方一律 ESC —— 菜单没弹时那一发 ESC
  -- 打给的是微信窗口本体。这是 wx.lua 里唯一还能动到微信的按键。
  local appeared, changed_pct = false, 0
  if before and before[1] and before[2] and #before[1] >= W * H * 3 then
    local bd, bi = before[1], before[2]
    local changed, total = 0, W * H
    for p = 0, total - 1 do
      local o, q = i + p * 3, bi + p * 3
      local dr = d:byte(o) - bd:byte(q)
      local dg = d:byte(o + 1) - bd:byte(q + 1)
      local db = d:byte(o + 2) - bd:byte(q + 2)
      if dr > 24 or dr < -24 or dg > 24 or dg < -24 or db > 24 or db < -24 then
        changed = changed + 1
      end
    end
    -- 门限别照抄旧注释的「盖掉整块一半以上」。2026-12-11 15:19 实测：380x560
    -- 的抓图矩形里右键菜单只占 13.48%（changed=28676/212800），旧门限 15% 于是
    -- 判成「菜单没弹出」→ 一个键都不按 → copy 恒失败 → bridge 每轮「取正文失败
    -- 3 次全败」，游标停在 0，新消息永远进不来。抖动只有零点几个百分点，8% 够。
    changed_pct = changed * 100 / total
    appeared = changed_pct >= 8
  end
  local best, besty = 0, nil
  local band_l, band_r = nil, nil     -- 最宽那一行里绿像素的左右沿（判宽度用）
  for yy = 0, H - 1 do
    local n, o, l, r = 0, i + yy * rowbytes, nil, nil
    for xx = 0, W - 1 do
      local rr, g, b = d:byte(o), d:byte(o + 1), d:byte(o + 2)
      if rr < 60 and g > 170 and b > 60 and b < 160 then
        n = n + 1
        if not l then l = xx end
        r = xx
      end
      o = o + 3
    end
    if n > best then best, besty, band_l, band_r = n, yy, l, r end
  end

  -- 判据一：颜色与量（沿用实测：#01c376，高亮条 #01c376 单行 100~152 px）
  if not (besty and best >= 100) then
    if os.getenv("WX_TRACE") then
      io.stderr:write(string.format("wx[trace]:   菜单区没扫到高亮条（最绿的一行只有 %d px）\n", best))
    end
    dbg("高亮 未命中：最绿一行只有 %dpx 变化 %.1f%% 窗 %dx%d @%d,%d",
      best, changed_pct, W, H, X, Y)
    return nil, appeared
  end

  -- 判据二：形状。菜单项高亮条是**窄长条**（实测伸出 152 px、被窗口右缘裁掉半截），
  -- 而设置页的绿按钮是 167x35 的实心块、底栏发送键更小。宽度超过 220 或绿像素
  -- 铺满整行 → 那是一整片绿色区域（对话框/按钮/背景），不是菜单项。
  local span = (band_l and band_r) and (band_r - band_l + 1) or 0
  if span > 220 then
    trace("菜单区最绿的一行宽 %d px（>220），像按钮/背景不像菜单项，不认", span)
    dbg("高亮 否决：最绿行宽 %dpx > 220（像按钮/背景）", span)
    return nil, appeared
  end

  -- 判据三：**画面必须真的变了**。右键前那张底片里同一位置若有绿（说明屏幕本来
  -- 就停在设置页/确认框那种带绿控件的界面），且变化量极小 → 菜单没弹出。
  -- 变化量在上面已经算好（appeared / changed_pct）：这里只做判决，并把
  -- 「弹没弹」这唯一一条信息随 nil 一起回给调用方 —— 见 copy_once 的收场。
  if before then
    if not appeared then
      trace("右键前后菜单区只变了 %.1f%%（<15%%），判定菜单没弹出，不按 ENTER", changed_pct)
      return nil, false
    end
    trace("菜单区变化 %.1f%%，菜单确实弹出", changed_pct)
  end

  trace("菜单高亮条 y=%d（该行绿 %d px，宽 %d，区域 %dx%d @%d,%d）",
    Y + besty, best, span, W, H, X, Y)
  dbg("高亮 命中 y=%d 绿 %dpx 宽 %d 变化 %.1f%% 窗 %dx%d @%d,%d",
    Y + besty, best, span, changed_pct, W, H, X, Y)
  return Y + besty, best
end

-- 单次尝试。返回正文（失败返回 nil）。多行消息保留原样，不做 trim 之外的改动。
local function copy_once()
  if not main_ok() then
    local why = not_main()
    trace("%s", why)
    dbg("copy 收：%s（窗口 %dx%d @%d,%d）", why, win().w, win().h, win().x, win().y)
    return nil
  end
  local x, y = last_bubble()
  if not x then
    trace("聊天区没找到气泡")
    dbg("copy 收：聊天区没找到气泡")
    return nil
  end
  trace("最末气泡 %d,%d", x, y)
  local w0 = win()
  dbg("copy 起：气泡 %d,%d 窗口 %dx%d @%d,%d 屏 %dx%d",
    x, y, w0.w, w0.h, w0.x, w0.y, SCRW, SCRH)
  dbg_shot("copy-pre", x - 620, y - 700, 1240, 1100)   -- 落点周围前后各留一段

  clip_set(CLIP_SENTINEL)

  -- 右键前先在菜单将要出现的那块矩形拍底片（见 menu_highlight_y 判据三）。
  -- 拿不到就 fail closed：没有底片就没法区分「菜单弹出」和「屏幕本来就停在
  -- 带绿色按钮的设置页/确认框」，这一轮宁可不复制。
  local before_out = "/tmp/wx-menu-before" .. UID_SUF .. ".ppm"
  local bd, bi = menu_snap(x, y, before_out)
  if not bd then
    trace("拍不到右键前的底片（grim 失败），本轮不做，不按 ENTER")
    dbg("copy 收：右键前底片拍不到（grim 失败），不按 ENTER")
    return nil
  end

  if not M.right(x, y) then
    trace("右键 %d,%d 被判据挡下（不在聊天列），本轮不做", x, y)
    dbg("copy 收：右键被挡（落点不在聊天列）")
    return nil
  end
  dbg("copy 右键已发 %d,%d，等 400ms 让菜单画出来", x, y)

  -- 键盘路径（用户口径 2026-12-10 16:4x）：菜单弹出来后不用认字、不用算菜单项
  -- 坐标，选中第一项再 ENTER —— 第一项恒为「复制」。
  -- 实测（125/文件传输助手，逐帧截图核对）：右键后菜单「没有」默认选中项，
  -- 按一次 DOWN 就停在首项「复制」（再 DOWN 才是「放大阅读」）；按 UP 反而
  -- 从末尾回绕，落「删除」（红字）。所以这里只按一次 DOWN，不按 UP、不数项。
  -- 顺序自顶向下：复制→放大阅读→翻译→搜一搜→转发→收藏→多选→提醒→引用→删除。
  -- 早先这条路完全失效，根因不在微信：uinput 设备没声明 103/108 这些 keybit，
  -- 内核静默丢弃、vmoused 却照样记 exec ok（见 vmouse.lua 的键位声明修复）。
  ffi.C.usleep(400000)          -- 等菜单画出来（异步）
  dbg_shot("copy-menu", x - 420, y - 640, 1060, 1060)   -- 菜单弹出来了，先留证
  M.key("DOWN")
  ffi.C.usleep(300000)

  -- 门禁：必须看见第一项高亮条才按 ENTER。菜单没弹出时 UP 只落在聊天区（无害），
  -- 但 ENTER 会顶着输入框焦点把内容发出去 —— 那一发就撤不回，绝不上赌。
  local hl_y, appeared = menu_highlight_y(x, y, { bd, bi })
  if not hl_y then
    -- 这一发 ESC 曾经是无条件的，是 wx.lua 里唯一还能动到微信本体的按键：
    -- 菜单根本没弹出来时（右键落在空白/别处、或抓图拿到冻帧），ESC 打给的是
    -- 微信窗口 —— 首页搜索框被清、独立聊天窗关掉，登录页直接被关掉。
    -- 现在只有「菜单确实弹过」才按；没弹就一个键都不发，留着的那点残影由
    -- 下一轮的右键顺手清掉（比盲按 ESC 便宜得多）。
    if appeared then
      -- 2026-12-17 18:18 实测：ESC 打在微信主窗上就是「退出登录」——
      -- 单发一条 `wx.lua key ESC`，2s 后 sway 树里就挂出 floating_con
      -- 330x231 @1115,604（You won't be notified… Log out?）。所以这里
      -- **一个键都不按**：菜单残影留给下一次点击/右键顺手收掉，绝不拿 ESC 收场。
      trace("菜单弹了但不认（无高亮条／形状不对），不按 ENTER、也不发 ESC，本轮不做")
      dbg("copy 收：菜单弹了但不认 → 不按任何键（ESC 会触发退出登录框，见 /tmp/wx-dbg-menu-*）")
      dbg_shot("copy-unrecog", x - 420, y - 640, 1060, 1060)
    else
      trace("菜单没弹出（画面没变），一个键都不按：不 ESC、不 ENTER，本轮不做")
      dbg("copy 收：菜单没弹出（画面没变）→ 一个键都不按")
    end
    return nil
  end
  dbg("copy 高亮 y=%d → ENTER", hl_y)
  M.key("ENTER")

  -- ENTER 之后剪贴板是**异步**落到 wl-copy 服务端的：固定睡 400ms 再读一次，
  -- 微信重绘/OCR 抢 CPU 时那一下读到哨兵的概率不低，copy_once 就返回 nil，
  -- 调用方看到的是「复制没生效」——而屏幕上菜单已经点了「复制」。
  -- 改成最多等 1.5s：每 300ms 读一次，读到非哨兵立刻返回。
  local t = ""
  for i = 1, 5 do
    ffi.C.usleep(300000)
    t = clip_get()
    if t ~= "" and not t:find(CLIP_SENTINEL, 1, true) then
      if i > 1 then trace("剪贴板第 %d 次读到内容（%dB）", i, #t) end
      break
    end
  end
  if t == "" or t:find(CLIP_SENTINEL, 1, true) then
    trace("剪贴板还是哨兵，复制没生效（等了 1.5s）")
    dbg("copy 收：剪贴板还是哨兵（等 1.5s、读 5 次）")
    return nil
  end
  t = t:gsub("\n$", "")
  -- 「到底复制到什么」必须落盘（2026-12-11 15:4x 用户点名要）：这条成功路径以前
  -- 一行日志都不打，只能靠 dbg 里数了几次 ENTER 猜，n=187/n=2 那几条到底取到没取到
  -- 全靠推理，还推错过一次。这里记字节数 + 前 60 字（换行压成空格，防日志炸行）。
  dbg("copy 收：成功 %dB %q", #t, t:gsub("[\r\n]", " "):sub(1, 60))
  return t
end

-- 取正文：单次失败就整条丢消息（bridge 只会记「copy 未命中」），而失败多半是
-- 右键菜单那一下 OCR 没认出 Copy 行、或剪贴板还没落 —— 都是重试一次就好的偶发。
-- 所以整体重试 3 次，中间把可能残留的菜单 ESC 掉再等一拍。
-- 注意别把「确实没新消息」当成失败重试：那条路径是 last_bubble 返回 nil，
-- 重试只会多花 1 秒，然后照样返回 nil，不冤枉。
-- header_is / name_hit 定义在下面（第一个要用它的地方是 open），但 copy_last
-- 比它们早：Lua 的 local 必须先声明后使用，所以这里先把名字占住，下面改成赋值。
local header_is
local last_msg_a11y
local voice_try      -- 语音气泡（a11y 名形如 Audio2"sec）→ 右键「转换为文字」取转写

function M.copy_last(name)
  -- copy 不再要求调用方先 open：文件传输助手常驻第一行，自己进去就行。
  -- 已经在里面时 open 只做一次标题 OCR 就返回（header_is 命中），
  -- 不会重复点行把右侧重新载入 —— send 那条「点了行→空窗」的坑就是这么来的。
  if not name or name == "" then name = DEFAULT_CHAT end

  -- 快路（2026-12-17）：人已经在目标会话里时，AT-SPI 直接读聊天区最后一条
  -- 气泡的 name —— 一次树扫描，零点击、零按键、零剪贴板，也不会把右键菜单
  -- 那一串 right/DOWN/ESC 打进微信本体。读不到（总线没起/树里没气泡）才落回
  -- 下面那条右键复制的老路，老路只做兜底。
  if header_is(name) then
    for i = 1, 2 do
      local t = last_msg_a11y(name)
      if t and t ~= "" then
        trace("copy a11y 直读（%dB）：%s", #t, t:gsub("[\r\n]", " "):sub(1, 60))
        if voice_try then t = voice_try(t) end   -- nil = 语音转了但没看到转写，别拿 Audio2"sec 冒充正文
        if t and t ~= "" then return t end
      end
      if i < 2 then ffi.C.usleep(500000) end
    end
    trace("copy a11y 没读到气泡，落回右键复制")
  end

  -- 12-11 用户要求：复制前先拆弹。挂着的「退出登录」确认框是独立浮窗
  -- （floating_con 330x214 @1115,613），后面 open 点第一行、copy 右键/左键
  -- 都可能落进那块区域，命中的是同色绿钮「确定」→ 当场登出。这条路实测 3s
  -- （无框时读一次 sway 树就返回 absent，一个键都不发），所以每轮 copy 前都跑。
  -- 放在 open 之前：open 那一下点击同样会踩到浮窗。
  local cx = M.cancel_exist()
  if cx == "failed" then
    trace("copy 前确认框拆不掉（ESC 两发仍在），本轮不做任何点击")
    return nil
  end
  if cx == "cancelled" then
    trace("copy 前拆掉了一个挂着的确认框")
    ffi.C.usleep(300000)
  end

  if not header_is(name) then
    if not M.open(name) then
      -- 2026-12-10 16:0x：这里原先是「照旧去抓末气泡」—— open 明明没进去，
      -- 聊天区还是空的，last_bubble 却在空聊天区里瞎定位，落点直接压到底栏，
      -- 落点被压到左栏底部 ☰ 一带，等于把「☰ → 设置 → 账号与存储 → 退出登录」
      -- 这条路摆到屏幕上。进不去就没有正文可取，本轮直接放弃。
      trace("copy 前没进到 %q，不做任何抓取与点击", name)
      return nil
    end
  end

  -- 快路（进会话之后再试一次）：上面那次是「人已经在会话里」才跑；
  -- 刚 open 进来时 header_is 在前，所以这里补一发 AT-SPI 直读，命中就不碰键鼠。
  do
    -- open 刚点完行：聊天区重载完 AT-SPI 树里才有新气泡，缓存的快照是点之前的
    -- （那时还是旧会话/空聊天区）。等一拍、强制重扫一次（ttl=0），别直接落右键。
    local t
    for i = 1, 2 do
      if i > 1 then ffi.C.usleep(600000) end
      t = last_msg_a11y(name, 0)
      if t and t ~= "" then break end
    end
    if t and t ~= "" then
      trace("copy a11y 直读（open 后，%dB）：%s", #t, t:gsub("[\r\n]", " "):sub(1, 60))
      if voice_try then t = voice_try(t) end   -- nil = 语音转了但没看到转写，别拿 Audio2"sec 冒充正文
      if t and t ~= "" then return t end
    end
    trace("copy a11y 没读到气泡（open 后），落回右键复制")
  end
  -- 重试上限 2 轮 = 最多 4 次鼠标事件（2 次右键 + 2 次左键）。
  -- 早先是 3 轮，而且每轮内部还套着 8 次轮询 × 10 次重拍，一次 copy 能点出
  -- 几十下；中途被打断就会有一串没人接管的点击落到界面上。用户给的预算是
  -- 「右键 + 左键 + 一次重试」，一次重试本身就要自己的右键 + 左键，所以取 2 轮。
  for i = 1, 2 do
    local t = copy_once()
    if t ~= nil then
      if i > 1 then trace("第 %d 轮取正文成功", i) end
      if voice_try then t = voice_try(t) end   -- nil = 语音转了但没看到转写，别拿 Audio2"sec 冒充正文
      if t and t ~= "" then return t end
    end
    if i < 2 then
      -- 这里原先无条件补一发 ESC 去收右键菜单。菜单真挂着的场合 copy_once 自己
      -- 已经按过 ESC（appeared 分支）；剩下的场合 ESC 打在微信主窗上，把微信
      -- 弹成「Log out?」确认框（2026-12-17 18:05 事故）。宁可留着残影让下一轮
      -- 的右键顺手清掉，也不盲按键。
      ffi.C.usleep(400000)
      trace("取正文第 %d 次失败，重试", i)
    end
  end
  return nil
end

-- 进会话：只点会话列表第一行，不走搜索。
-- 会话名对得上：互相包含即可（"这就是大叔" vs "这就是大叔-吃货对接"）。
-- 别名表：微信 UI 语言跟系统 locale 走。123 上是 en_US.UTF-8 → 置顶的
-- 「文件传输助手」在列表和标题栏里都画成 "File Transfer"（2026-12-17 实测：
-- wx-bridge 报「会话列表里没认出 "文件传输助手"（OCR 结果：15 行）」）。
local NAME_ALIAS = {
  ["文件传输助手"] = { "file transfer", "filetransfer" },
}
-- 会话列表行：AT-SPI 里 `list "Chats"` 的每个 `list item` 名字是
-- 「会话名 + Pinned to top + 预览 + 时间」（123 实测：
--   list item "File Transfer Pinned to top [Photo]  14:11 "
--   list item "出国冲浪群5👀 Pinned to top 小助手: 好了 14:37 Mute Notifications "
-- ），会话名一定在最前面 → 用**前缀**比对，不用 name_hit 的双向 find
-- （双向 find 会让「abc」命中别人预览里的 abc，点错人）。
local function list_item_name_match(item_name, want)
  local t = tostring(item_name or ""):lower()
  -- 去掉可能的前导未读数/标记
  t = t:gsub("^%s*%d+%s+", "")
  local names = { want:lower() }
  for _, a in ipairs(NAME_ALIAS[want] or {}) do names[#names + 1] = a:lower() end
  for _, n in ipairs(names) do
    if n ~= "" and t:sub(1, #n) == n then return true end
  end
  return false
end

local function list_item_a11y(name)
  local list = a11y_all({ role = "list item", depth = 30, max = 8000 })
  if not list then return nil end
  local r = win()
  if not r then return nil end
  local sbm = sb_now() or G.SB
  for _, rr in ipairs(list) do
    -- 只要会话列表（左栏）里的行：聊天区消息气泡也是 list item
    if rr.cx > r.x and rr.cx < r.x + sbm and rr.cy > r.y + 70
       and list_item_name_match(rr.name, name) then
      return rr
    end
  end
  return nil
end

-- 聊天区的消息气泡在 AT-SPI 里也是 `list item`，name 就是消息正文
-- （123 实测：list item "ping 1803"、list item "#lite: 杭州今天（12/17）小雨…"、
--  list item "Image"；左栏会话行的 cx < 侧栏，用 cx 区分）。
-- 这就是 copy 的**快路**：零点击、零按键、零剪贴板 —— 早先右键菜单那条路
-- 要发 right/DOWN/ENTER，菜单认不出来还会补发 ESC，ESC 打到主窗上把微信
-- 弹成「Log out?」确认框（2026-12-17 18:05 实测：菜单那条盲 ESC 之后
-- floating_con 330x231 就挂上来了）。结构里有正文就别再碰键鼠。
last_msg_a11y = function(name, ttl)
  local list = a11y_all({ role = "list item", depth = 30, max = 8000,
                          ttl_ms = ttl or A11Y_TTL })
  if not list then return nil end
  local r = win()
  if not r then return nil end
  local sbm = sb_now() or G.SB
  local best, besty
  for _, rr in ipairs(list) do
    -- 只要聊天区（右半边）的气泡；跳过纯时间戳（"18:03" / "昨天 13:35"）
    if rr.cx > r.x + sbm and rr.cy > r.y + 70 and rr.cy < r.y + r.h then
      local t = tostring(rr.name or "")
      if t ~= "" and not t:match("^%s*[%d:：%s%dAPMapm昨天星期周年月日%.]+%s*$") then
        if not besty or rr.cy >= besty then best, besty = t, rr.cy end
      end
    end
  end
  return best
end

-- 语音消息（2026-12-17 用户点明）：a11y 读到的最末气泡 name 就是 `Audio2"sec"`
-- 这种形状（123 实测：list item [401,1130 878x55] "Audio2\"sec"，表示 2 秒语音），
-- 它**没有正文文字**。见到这个形状就说明缺一步：右键气泡 → 菜单首项
-- Audio to Text（中文 UI 叫「转换为文字」）→ ENTER，等微信把转写贴到 a11y 里。
-- 菜单形状和 copy 那条路一样（没有默认选中项，先 DOWN 一次再 ENTER），
-- 所以这里直接复用 M.right / M.key，不新写一套键鼠。
local function is_voice_text(t)
  return type(t) == "string" and t:match('^%s*Audio%s*%d+[%d%.]*"*%s*sec"*%s*$') ~= nil
end

-- 转文字之后，微信把转写**拼在同一个 list item 的 name 尾巴上**（123 实测：
-- "Audio2\"sec" → "Audio2\"sec今天星期几？"），所以要按这个形状剥前缀。
local function voice_suffix(t)
  if type(t) ~= "string" then return nil end
  local rest = t:match('^%s*Audio%s*%d+[%d%.]*"*%s*sec"*%s*(.+)$')
  if rest and rest:match("%S") then return (rest:gsub("^%s+", "")) end
  return nil
end

voice_try = function(cur)
  -- 已经转过文字的气泡（name 长成 Audio2"sec今天星期几？）：剥掉前缀直接用，
  -- 不必再右键一次。
  local done = voice_suffix(cur)
  if done then
    trace("语音消息：a11y 里已有转写（%dB）：%s", #done, done:gsub("[\r\n]", " "):sub(1, 60))
    return done
  end
  if not is_voice_text(cur) then return cur end
  local m = a11y()
  if not m then return cur end
  local r = win()
  if not r then return cur end
  local sbm = sb_now() or G.SB
  local function chat_items()
    local list = a11y_all({ role = "list item", depth = 30, max = 8000, ttl_ms = 0 })
    local out, vx, vy, vr = {}, nil, nil, nil
    if not list then return out end
    for _, rr in ipairs(list) do
      if rr.cx > r.x + sbm and rr.cy > r.y + 70 and rr.cy < r.y + r.h then
        local t = tostring(rr.name or "")
        if t ~= "" then
          out[t] = true
          if is_voice_text(t) and (not vy or rr.cy >= vy) then
            vx, vy, vr = rr.cx, rr.cy, rr
          end
        end
      end
    end
    return out, vx, vy, vr
  end
  local before, vx, vy, vrect = chat_items()
  if not vx then
    trace("语音消息：a11y 里没找到它的气泡矩形，不做转换")
    return cur
  end
  -- a11y 的 list item 横跨整个聊天区（实测 878 宽），中心 (840,1157) 落在气泡
  -- 左边的空白里，右键那里什么都不弹。真气泡占右端（123 实测 2" 绿气泡中心
  -- 1177,1157 ≈ 矩形右缘 -105）。**只打右端**：2026-12-17 试过「左端兜底」，
  -- 落到左栏会话列表，DOWN+ENTER 直接开出了「退出登录」确认框 —— 一个键都不许
  -- 落到侧栏，所以 px 必须明明白白落在聊天区里。
  local px = vrect.x + vrect.w - 105
  if px < r.x + sbm + 80 then
    trace("语音消息：气泡矩形太靠左（px=%d），不点，宁可不转文字", px)
    return cur
  end
  if not M.right(px, vy) then
    trace("语音消息：右键 %d,%d 被落点判据挡下", px, vy)
    return cur
  end
  ffi.C.usleep(400000)
  M.key("DOWN")
  ffi.C.usleep(300000)
  M.key("ENTER")
  -- 转写在本地做，实测 1~3s 后气泡边上多出一条文字 item；轮询 6 次 × 500ms
  for i = 1, 6 do
    ffi.C.usleep(500000)
    local after = chat_items()
    local cand
    for t in pairs(after) do
      if not before[t] then
        local vs = voice_suffix(t)
        if vs then cand = vs
        elseif not is_voice_text(t)
           and not t:match("^%s*[%d:：%s%dAPMapm昨天星期周年月日%.]+%s*$") then
          cand = t
        end
      end
    end
    if cand then
      trace("语音消息转文字（%dB）：%s", #cand, cand:gsub("[\r\n]", " "):sub(1, 60))
      return cand
    end
  end
  trace("语音消息：转了但 3s 内没在 a11y 里看到转写文字，本轮不给正文")
  return nil
end

local function name_hit(text, name)
  if not text or not name or text == "" or name == "" then return false end
  local t = text:lower()
  local names = { name:lower() }
  for _, a in ipairs(NAME_ALIAS[name] or {}) do names[#names + 1] = a end
  for _, n in ipairs(names) do
    if t:find(n, 1, true) ~= nil or n:find(t, 1, true) ~= nil then return true end
  end
  return false
end

-- 会话列表第一行就是目标就直接点（唯一路径）。
-- 目标必须置顶成第一条（文件传输助手已经是）；点第一行不吃搜索下拉那个坑。
-- 会话切没切，看右侧标题栏（聊天区顶栏就是会话名），比数像素稳：
-- 占位图那块浅灰（约 240）和白底（249）差得不多，早先按「非底色像素占比」
-- 判定恒为 0，怎么写都判成没选中。
-- 会话标题带：校准坐标 {430,30,500,60}，必须过 rect() 换成当前窗口坐标。
-- 2026-12-10 的坑：这里是全文件唯一漏了换算的区域，窗口不在 0 起点、或不是
-- 校准宽度时，它一直按屏幕绝对坐标 430,30 截图 → 抓到空白/别处 → header_is
-- 恒假 → 「已经在会话里」永远判定不成立 → 每次 open 都重点一次行（右侧重新
-- 载入、旧气泡消失），后面 send 打在没渲染完的空窗上。
-- 标题带不能用 2560 的全屏校准坐标：微信在 1280 列布局里侧栏基本定宽，
-- 按比例缩过去正好落在标题**上方**的空白 → OCR 读空 → header_is 恒假 →
-- 每次 open 都重新点行、右侧重载、send 打在空窗上（2026-12-10 实拍确认：
-- 标题文字在窗口 y=47..63，而 rect() 缩放给的带子是 y=15..45，一个像素不沾）。
-- 所以按窗口实测：侧栏右边界 + 固定内边距，纵向 20..100 覆盖顶栏。
local function header_rect()
  local r = win()
  local sbm = sb_now() or G.SB
  local x = r.x + sbm + G.HDR_PAD
  local w = math.max(120, math.min(r.w - sbm - G.HDR_PAD * 2, 700))
  return { x, r.y + G.HDR_Y, w, G.HDR_H }
end

function header_is(name, ttl)
  -- ① AT-SPI：会话标题是聊天区顶部那条 role="label"（123 实测
  --    label "File Transfer" [417,47 78x19]）。结构定位零截图、零 OCR，
  --    wait_header 那种 250ms 轮询才跑得动（OCR 一次 0.6~1.2s，轮两下就超时）。
  do
    -- 走快照（A11Y_TTL=1000ms）：整棵树一次 ~2.2s，同窗口内的第二问 2ms。
    -- wait_header 250ms 一轮就靠这个复用才跑得动（否则第一轮就超时）。
    local list = a11y_all({ role = "label", ttl_ms = ttl or A11Y_TTL })
    if list then
      local r = win()
      local sbm = sb_now() or G.SB
      local hit, seen = false, 0
      for _, rr in ipairs(list) do
        if r and rr.cy >= r.y and rr.cy <= r.y + G.HDR_Y + G.HDR_H + 24
           and rr.cx > r.x + sbm and rr.cx < r.x + r.w then
          seen = seen + 1
          if name_hit(rr.name or "", name) then hit = true end
        end
      end
      -- 有标题 label 就按它判（省掉一次 OCR）；一条都没扫到才退 OCR
      if seen > 0 then
        trace("标题走 a11y：seen=%d hit=%s", seen, tostring(hit))
        return hit
      end
    end
  end
  -- ② 像素兜底：OCR 顶栏带
  local HR = header_rect()
  local bs = ocr_boxes(HR[1], HR[2], HR[3], HR[4], "hdr")
  if not bs then return false end
  for _, b in ipairs(bs) do
    if name_hit(b.text, name) then return true end
  end
  return false
end

-- 点完行只等一次 500ms 就判标题，是「open 偶发进不去」的唯一病根：
-- 微信点行后右栏要整段重载（历史消息、头像、滚到底），1280x1440 全高窗口实测
-- 1.2~2.0s 才把会话标题画出来（2026-12-10 21:2x 实测：点 200,113 后
-- 500ms 判 = 没进去，等 2s 判 = 已在里面）。
-- 判定太早的后果不只是「报失败」：open 会补点第二下，而同一行两次点击在微信里
-- 就是双击，**双击会单开一扇独立会话窗把主窗顶掉** —— 后面所有落点全错位。
-- 所以改成：点一下，然后轮询标题直到超时；无论结果如何都绝不在一次判定里补第二下。
local function wait_header(name, ms)
  -- 点完行后右栏要 1.2~2.0s 才画出标题：先让 600ms 再扫。
  -- 必须 ttl=0 强制重扫（缓存的快照里标题还是旧的，会永远看不到变化），
  -- 一次整树扫 ~1s，所以步长 500ms 而不是 250ms。
  ffi.C.usleep(600000)
  local spent, step = 0, 500000
  while true do
    if header_is(name, 0) then return true end
    if spent >= (ms or 4000) * 1000 then return false end
    ffi.C.usleep(step)
    spent = spent + step
  end
end

-- 首行卡片的标题带。数字是 2026-12-10 07:39 微信**真在主界面**时实测的（盒子登录态
-- 未掉、会话列表没滚动，2560x1440 全屏 grim + 盒上 wx-ocr.lua）：
--   行 1「文件传输助手」 框 y=88  h=51 → 中心 113
--   行 2「出国冲浪群 5D」框 y=140 h=67 → 中心 173      行距 ≈ 60
-- 补（2026-12-10 13:00，1280x1440 单窗口 grim 逐像素扫）：上面 y/h 是 **OCR 认出的文字框**，
-- 不是行矩形。行矩形（整绿高亮带）实测 y=81..145 高 65、x=62..415，中心同样是 113；
-- 搜索框 y=44..69 中心 (220,56)，搜索框底 69 → 行顶 81 是固定 12px。行→行距 65。
-- 详细表格见 docs/wechat.md §3（含三列宽度 60 / 357 / 862、第二列最小 160）。
-- 带子只圈行 1：中心 G.ROW1_Y(113) ± G.ROW_HALF(26) = 87..139，落在行 1 的 88..139 里，
-- 一个像素都不进行 2（140 起）。
-- 为什么必须只圈一行：下面认名字用的是 name_hit，但「框中心 → 点击 y」用的是**整带
-- 吐出来的框**；带子跨两行时 OCR 会把两行都吐出来，一旦首行没识别出目标名，落点就
-- 顺到第二行去 —— 这正是「发微信消息点到第二行」的由来。
-- 行坐标只有一份真值：G.ROW1_Y / G.ROW_H（上面 G 里，docs/wechat.md §3.4）。
-- 早先那套「校准表 list_first=(200,224)」是「打完搜索词 + DOWN 之后」搜索结果首行的
-- 落点，另一个界面状态；open 早就不搜索了，已随校准表一起删掉。


-- 真实主窗口的 con_id（sway 节点 id）。微信 4.x 除了真界面还常驻一扇
-- app_id=wechat、name=wechat 的空壳（实测 grim 19KB vs 真窗 278KB），
-- 两扇尺寸一样时按面积挑不出来，只能按名字排除空壳（真界面 name=「微信」）。
local function main_con()
  local APP = os.getenv("WX_APP_ID") or "wechat"
  local sk = sway_sock()
  if not sk then return nil end
  local p = io.popen(string.format("SWAYSOCK=%s timeout 3 swaymsg -t get_tree 2>/dev/null", sk))
  local j = p:read("*a") or ""
  p:close()
  local ids, names, i = {}, {}, 1
  while true do
    local s, e, id = j:find('"id":%s*(%d+)', i)
    if not s then break end
    ids[#ids + 1] = { pos = s, id = tonumber(id) }
    i = e + 1
  end
  i = 1
  while true do
    local s, e, nm = j:find('"name":%s*"([^"]*)"', i)
    if not s then break end
    names[#names + 1] = { pos = s, name = nm }
    i = e + 1
  end
  local best
  i = 1
  while true do
    local s, e, aid = j:find('"app_id":%s*"([^"]*)"', i)
    if not s then break end
    if aid == APP then
      local id, nm
      for _, v in ipairs(ids) do if v.pos < s and (not id or v.pos > id.pos) then id = v end end
      for _, v in ipairs(names) do if v.pos < s and (not nm or v.pos > nm.pos) then nm = v end end
      local name = (nm and nm.name) or ""
      -- 空壳就是 name 和 app_id 一字不差的那些。
      if id and name ~= APP and name ~= "" then
        if not best then best = id.id end
      end
    end
    i = e + 1
  end
  return best
end

-- 会话列表区（换算到当前窗口坐标）：标题带下面一点，到窗口下沿之前。
-- 用 OCR 一整栏扫一遍的成本实测 0.3~0.8s（grim 只剪这一栏），比整屏 6s 便宜。
-- 会话列 62..415；OCR 带子取名字文字那一竖条（左边让开头像，右边让开滚动条）。
-- 纵向：首行顶 81 上方留 5px，往下盖住可见行（最多 760 高）。
local function list_rect()
  local r = win()
  return { r.x + G.LIST_X0 + 30, r.y + G.ROW1_Y - G.ROW_H,
           math.max(120, G.LIST_W - 50), math.min(760, r.h - G.ROW1_Y) }
end

-- 扫会话列表，返回「名字 → 行中心 y（屏幕坐标）」的候选表。
-- 行 1 不是固定的：微信按最后消息时间排序，别的会话来了新消息就顶到第一行
-- （2026-12-10 实测：给「达人 我是个大叔」那条会话发过消息之后它一直在行 1，
-- 文件传输助手掉到行 2）。所以「点第一行」不是「点文件传输助手」——以前
-- 靠这个假设发错过三条测试消息到真人会话里。
local function list_rows()
  local LR = list_rect()
  local bs = ocr_boxes(LR[1], LR[2], LR[3], LR[4], "list")
  if not bs then return nil end
  local rows = {}
  for _, b in ipairs(bs) do
    local t = (b.text or ""):gsub("%s+", "")
    -- 时间戳（12:09）不是会话名，但它也落在行里 —— 直接按时间形状剔掉。
    if t ~= "" and not t:match("^%d%d?:%d%d$") and b.w >= 24 then
      rows[#rows + 1] = { text = t, y = b.sy + math.floor(b.h / 2), x = b.sx }
    end
  end
  table.sort(rows, function(a, b) return a.y < b.y end)
  return rows
end

------------------------------------------------------------------ 取消「退出登录」
-- 用户口径（2026-12-11 12:4x）：屏上挂着「退出登录后将无法收到新消息，确定退出
-- 登录？」时，**不许用鼠标点「取消」**。那个框的「确定」是 green 按钮，和菜单
-- 高亮条、发送键同一种绿（#01c376）；落点差一格就点成「确定」，微信当场登出 ——
-- 12-10 16:56、12-11 12:48 两次掉登录都是这么掉的。收掉它的唯一稳手段是键盘
-- ESC：Qt 模态框的 ESC 语义恒定是「取消」，与窗口多宽、被平铺成几栏、按钮压在
-- 哪个像素全无关。
--
-- 三处不能省：
--   1. **先要焦点**。ESC 是键盘事件，只给焦点窗口。wx.lua 由 bridge/后台拉起时
--      焦点不在微信，那发 ESC 会落到别的窗口（同一发 ESC 在 12-11 12:5x 关掉过
--      微信主窗）。所以先 main_con + focus，再按键，顺序反了就是盲打。
--   2. **认字才按键**。只有窗口中间那条带子里 OCR 出「无法收到」「确定退出登录」
--      这种**模态框独有**的字样才按 ESC。设置页「账号与存储」里也有「退出登录」
--      三个字，但它不在这条带子里、也不带问句 —— 认字认的是问句。
--   3. **认不出就一个键都不发**（返回 "absent"）。不许「顺手按一下」——
--      盲 ESC 在微信里的语义是「关掉当前这层」，退到底就是关主窗。
local EXIST_PAT = { "无法收到", "确定退出登录", "确定退出" }

-- 确认框恒居中（12-10 实测：853 宽的窗口里 确定(366,755)/取消(486,755)，
-- 中轴 426 = w/2），所以按比例取中间一条带子，与分辨率/平铺栏数无关。
--
-- 2026-12-11 14:3x 实测**两条中心都要扫**：微信窗 1280x1440 贴 @0,0（左半屏），
-- 屏 2560x1440，而这个确认框是**按整屏居中**画的（框 x 1135..1422、中心 1278 ≈ 屏宽/2），
-- 它整个落在微信窗中间带 x 243..1036 之外 → 只扫窗口带时 OCR 一片空白，
-- cancel_exist 返回 "absent"、一个键都不发，框就一直挂在那儿。
-- 所以：先窗口中心带（旧行为，窄窗/单栏时对），不在再扫屏中心带。
local function exist_band_win(r, grow)
  local w = math.floor(r.w * 0.62)
  local h = math.floor(r.h * (grow and 0.34 or 0.18))
  return r.x + math.floor((r.w - w) / 2), r.y + math.floor((r.h - h) / 2), w, h
end

local function exist_band_screen(grow)
  local w = math.floor(SCRW * 0.62)
  local h = math.floor(SCRH * (grow and 0.34 or 0.18))
  return math.floor((SCRW - w) / 2), math.floor((SCRH - h) / 2), w, h
end

-- 认这条带子里有没有「退出登录」问句。返回 命中的整行文字 / nil，第二个值给账本。
local function exist_hit(r, grow, tag, on_screen)
  local x, y, w, h
  if on_screen then
    x, y, w, h = exist_band_screen(grow)
  else
    x, y, w, h = exist_band_win(r, grow)
  end
  local bs = ocr_boxes(x, y, w, h, tag)
  if not bs then return nil end
  local acc = {}
  for _, b in ipairs(bs) do
    local t = (b.text or ""):gsub("%s+", "")
    if t ~= "" then acc[#acc + 1] = t end
  end
  local s = table.concat(acc, "")
  for _, p in ipairs(EXIST_PAT) do
    if s:find(p, 1, true) then return s end
  end
  return nil, s
end

-- 把键盘焦点交给某扇窗（主窗/浮窗都用它）。
local function focus_con(cid)
  local sk = sway_sock()
  if not (cid and sk) then return false end
  os.execute(string.format("SWAYSOCK=%s timeout 3 swaymsg '[con_id=%d] focus' >/dev/null 2>&1", sk, cid))
  ffi.C.usleep(300000)
  return true
end

-- 把键盘焦点交给微信真实主窗（和 open 同一段逻辑，抽出来给 cancel_exist 用）。
local function focus_wx()
  return focus_con(main_con())
end

-- 「退出登录」确认框在 sway 里**不是主窗的一部分**：12-11 14:35 实测树里是
--   con '微信'            1280x1440 @0,0      （主窗）
--   floating_con 'wechat'  330x214  @1115,613 （确认框，按**整屏**居中画的）
-- 两个后果都踩过：焦点给主窗时 ESC 全打给主窗、框纹丝不动（14:33 返回 absent 前那次）；
-- OCR 按「窗口中间带」x243..1036 扫，框在 1135..1422 → 一片空白 → 误判 absent。
-- 所以先认这扇浮窗：只认比窗口窄一半的，别把整屏浮窗当成确认框。
-- 返回 con_id, 树是否读到。只认 app_id=wechat 的小浮窗：
-- 不校验 app_id 的话，屏上任何一个别人的小浮窗（播放器、通知）都会被当确认框，
-- 然后 focus 它 + ESC —— 等于替别的程序按键。
local function find_dlg_con(r)
  local sk = sway_sock()
  if not sk then return nil, false end
  local p = io.popen(string.format("SWAYSOCK=%s timeout 3 swaymsg -t get_tree 2>/dev/null", sk))
  local j = p:read("*a") or ""
  p:close()
  if j == "" then return nil, false end
  local lim = math.floor(r.w * 0.5)
  for id in j:gmatch('"id":%s*(%d+),%s*"type":%s*"floating_con"') do
    local at = j:find('"id":%s*' .. id, 1)
    local seg = at and j:sub(at, at + 2000) or ""
    local w, h = seg:match('"width":%s*(%d+),%s*"height":%s*(%d+)')
    -- 注意：这里第三个参数**不能**给 true。给了 true 就是 plain find，%s* 被当
    -- 字面量去匹配，永远 nil → is_wx 恒 false → 「浮窗永远不存在」→ cancel_exist
    -- 恒返回 absent，一个键都不发，框就一直挂着。2026-12-11 15:17 实测：
    -- 树里 floating_con id=8 330x214，plain_find=nil，pattern_find=1260。
    local is_wx = seg:find('"app_id":%s*"wechat"') ~= nil
    if is_wx and w and tonumber(w) < lim and tonumber(h) < r.h then
      return tonumber(id), true
    end
  end
  return nil, true   -- 树读到了，就是没有微信浮窗
end

-- 同上，但把浮窗的矩形一起带出来（按整屏居中画的那扇 330x231 框）。
-- 返回 id, rect{x,y,w,h}, tree_ok —— 2026-12-17 实测浮动窗：
--   rect {"x":1115,"y":604,"width":330,"height":231}（屏 2560x1440，中心 1280,719）
local function find_dlg_rect(r)
  local sk = sway_sock()
  if not sk then return nil, nil, false end
  local p = io.popen(string.format("SWAYSOCK=%s timeout 3 swaymsg -t get_tree 2>/dev/null", sk))
  local j = p:read("*a") or ""
  p:close()
  if j == "" then return nil, nil, false end
  local lim = math.floor(r.w * 0.5)
  for id in j:gmatch('"id":%s*(%d+),%s*"type":%s*"floating_con"') do
    local at = j:find('"id":%s*' .. id, 1)
    local seg = at and j:sub(at, at + 2000) or ""
    local x, y, w, h = seg:match('"rect":%s*{%s*"x":%s*(-?%d+),%s*"y":%s*(-?%d+),%s*"width":%s*(%d+),%s*"height":%s*(%d+)')
    local is_wx = seg:find('"app_id":%s*"wechat"') ~= nil
    if is_wx and w and tonumber(w) < lim and tonumber(h) < r.h then
      return tonumber(id), { x = tonumber(x), y = tonumber(y),
                             w = tonumber(w), h = tonumber(h) }, true
    end
  end
  return nil, nil, true
end

-- ESC 闸的实现（M.key 里 forward 声明过）：有微信浮窗才放行。
esc_gate = function()
  local r = win()
  if not r then return false end
  local id, rect, tree_ok = find_dlg_rect(r)
  if not tree_ok then return false end        -- 树读不到 → 当他没有浮窗
  return id ~= nil and rect ~= nil
end

-- 点掉那扇居中确认框的「Cancel / 取消」按钮（2026-12-17 加的）。
-- 为什么不走 cancel_exist 的 ESC：ESC 要靠焦点，焦点给不了就两发都没用；
-- 而这个框**按整屏居中**画（屏 2560x1440 → 中心 1280,719），尺寸固定 330x231，
-- 按钮位置也就固定：框内 (0.679, 0.686)。所以**先按几何点直接点**（~1s），
-- OCR 只留作兜底（6s，13:47 实测）。实测框 rect 1115,604 330x231 时：
--   几何点 1339,762；OCR 出 "Cancel" 框 x=201 y=149 w=47 h=18（框内坐标）→ 1339,762，
--   两条路落在同一个像素上（互相对得上，所以几何点可以不认字）。
-- 不动点：坐标只来自「sway 树给的浮窗矩形 + 该矩形内 OCR 认出的按钮框」，
-- 所以不走 M.click 那套 tag 白名单（chat/row/input/bar 是给主窗分区的，
-- 对话框落在整屏中央，本来就不在里面）——但出处必须落在浮窗矩形内，越界就丢弃。
-- 返回：
--   "cancelled" 点完浮窗没了
--   "absent"    树里就没有微信浮窗（一个鼠标事件都没发）
--   "failed"    点了两发浮窗还在
--   nil         前置条件不成立（窗口矩形不可信 / sway 树读不到），什么都没发
function M.dlg_cancel()
  local r = win()
  if not r.trusted then
    dbg("dlg_cancel：窗口矩形不可信，一个事件都不发")
    return nil
  end
  local function dlg_now() return find_dlg_rect(r) end
  local id, dr, tree_ok = dlg_now()
  if not tree_ok then
    dbg("dlg_cancel：读不到 sway 树，不盲点")
    return nil
  end
  if not id then
    dbg("dlg_cancel：树里没有微信浮窗 → 判定无框，一个事件都不发")
    return "absent"
  end
  dbg("dlg_cancel：浮窗 con_id=%d rect %dx%d @%d,%d", id, dr.w, dr.h, dr.x, dr.y)

  -- 先点几何点：这个框**按整屏居中**画、尺寸固定，Cancel 按钮就在框内
  -- (0.679, 0.686) 处（实测 1339,762 vs 1115,604 330x231），不用 OCR 也准，
  -- 一次点击 ~1s；OCR 那条路要 6s（13:47:25→13:47:31 实测）。
  -- OCR 只当兜底：几何点没点掉（换了语言/DPI/按钮挪位）再去认字。
  local function point_in(dr_, fx, fy)
    local x = dr_.x + math.floor(dr_.w * fx)
    local y = dr_.y + math.floor(dr_.h * fy)
    if x < dr_.x or x > dr_.x + dr_.w or y < dr_.y or y > dr_.y + dr_.h then
      dbg("dlg_cancel：算出的点 %d,%d 不在浮窗 %dx%d @%d,%d 内 → 丢弃",
        x, y, dr_.w, dr_.h, dr_.x, dr_.y)
      return nil
    end
    return x, y
  end

  local function hit(px, py, tag)
    for i = 1, 2 do
      dbg("dlg_cancel：%s第 %d 次点 %d,%d", tag, i, px, py)
      vm(string.format("click %d %d", px, py))
      ffi.C.usleep(600000)
      if not dlg_now() then
        dbg("dlg_cancel：%s第 %d 次点击后浮窗消失 → 已取消", tag, i)
        return true
      end
      dbg("dlg_cancel：%s第 %d 次点击后浮窗还在", tag, i)
    end
    return false
  end

  local px, py = point_in(dr, 0.679, 0.686)
  if px and hit(px, py, "几何点 ") then return "cancelled" end

  -- 兜底：在浮窗矩形里认「Cancel / 取消」这几个字再点
  local ox, oy
  local bs = ocr_boxes(dr.x, dr.y, dr.w, dr.h, "dlgcancel")
  if bs then
    for _, b in ipairs(bs) do
      local t = (b.text or ""):gsub("%s+", ""):lower()
      if t == "cancel" or t == "取消" or t:find("cancel", 1, true) or t:find("取消", 1, true) then
        ox = b.sx + math.floor((b.w or 0) / 2)
        oy = b.sy + math.floor((b.h or 0) / 2)
        dbg("dlg_cancel：OCR 认出按钮 %q → %d,%d", b.text, ox, oy)
        break
      end
    end
  else
    dbg("dlg_cancel：OCR 不可用（这扇框只有 330x231，本来很快）")
  end
  if ox and ox >= dr.x and ox <= dr.x + dr.w and oy >= dr.y and oy <= dr.y + dr.h then
    if hit(ox, oy, "OCR 点 ") then return "cancelled" end
  end
  dbg("dlg_cancel：两轮点击都没收掉 → 交调用方")
  return "failed"
end

-- 取消「退出登录」确认框。返回：
--   "cancelled" 确实挂着框，ESC 后认不出问句了（已取消）
--   "absent"    屏上没有这个框 —— 一个键都没发
--   "failed"    按了 ESC 框还在（多半焦点没要过来，见账本）
--   nil         前置条件不成立（窗口不可信 / OCR 不可用 / 不在主界面），一个键都没发
function M.cancel_exist()
  local r = win()
  if not r.trusted then
    trace("cancel_exist：窗口矩形不可信，一个键都不发")
    dbg("cancel_exist：窗口矩形不可信，一个键都不发")
    return nil
  end
  if not main_ok() then
    trace("cancel_exist：微信不在主界面（%dx%d），没有可取消的确认框", r.w, r.h)
    dbg("cancel_exist：微信不在主界面（%dx%d），没有可取消的确认框", r.w, r.h)
    return nil
  end
  -- 路 A：树里有微信小浮窗 = 确认框在。焦点必须给**它**，给主窗等于没给。
  local dlg, tree_ok = find_dlg_con(r)
  if dlg then
    -- 改走几何点 Cancel（dlg_cancel）：框按整屏居中画、尺寸固定，Cancel 就在
    -- 框内 (0.679,0.686)，一次点击 0.9s 就收掉（12-17 18:12 实测 cancelled）。
    -- 原先那套「把焦点交给浮窗再 ESC」两发 ESC 常常收不掉，而且 ESC 落到主窗
    -- 上会把微信又弹出一个 Log out? 框 —— 现在这条路一个键都不按。
    dbg("cancel_exist：sway 浮窗 con_id=%d → 几何点 Cancel（不发 ESC）", dlg)
    local res = M.dlg_cancel()
    if res == "cancelled" then
      dbg("cancel_exist：dlg_cancel 收掉了确认框")
      return "cancelled"
    end
    dbg("cancel_exist：dlg_cancel 返回 %s（浮窗还在？）", tostring(res))
    return res and res ~= "absent" and "failed" or nil
  end

  -- 树读到了、里面就是没有微信浮窗 → 没框，直接返回。
  -- 别退去 OCR 兜底：带子 OCR 在这盒上一次 ~14s（12-11 14:42 实测两次共 28s 才出
  -- absent），而框按**整屏**居中画、根本不在窗口中间带里，扫了也白扫。
  if tree_ok then
    dbg("cancel_exist：sway 树里没有微信浮窗 → 判定无框，一个键都不发")
    return "absent"
  end

  -- 路 B：只有拿不到 sway 树时才退回认字（窗口中间带，不扫屏带：那是
  -- 1587x490 的大图，一次十几秒，12-11 14:40 四个带子跑完直接 90s 超时 rc=124）。
  if not ocr() then
    trace("cancel_exist：拿不到 sway 树且 OCR 不可用，认不出框就不按 ESC（盲按会关掉聊天窗/主窗）")
    dbg("cancel_exist：拿不到 sway 树（sock=%s）且 OCR 不可用，不按键", tostring(sway_sock()))
    return nil
  end
  local hit = exist_hit(r, false, "exist")
  if not hit then hit = exist_hit(r, true, "exist2") end        -- 跨行框，多扫一圈
  if not hit then
    dbg("cancel_exist：没认出「退出登录」问句 → 一个键都不发")
    return "absent"
  end
  dbg("cancel_exist：认出确认框（%s）→ 走几何点 Cancel（不发 ESC）", hit)

  -- 路 B 也不发 ESC：ESC 打在微信主窗上正是「弹出退出登录框」的那个键
  -- （12-17 18:18 实测）。dlg_cancel 的几何点不依赖 sway 树也能算——
  -- 框按整屏居中画、330x231 固定尺寸，所以这条兜底路一样能收。
  local res = M.dlg_cancel()
  if res == "cancelled" then
    dbg("cancel_exist：dlg_cancel 收掉了确认框（路 B）")
    return "cancelled"
  end
  dbg("cancel_exist：dlg_cancel 返回 %s（路 B）", tostring(res))
  return res and res ~= "absent" and "failed" or nil
end

function M.open(name)
  if not name or name == "" then name = DEFAULT_CHAT end
  if not main_ok() then die(not_main()) end

  -- 已经在里面就一次都不点：重点行会让右侧重新载入，send 打在没渲染完的空窗上。
  if header_is(name) then
    trace("open %q：已在会话里，不点", name)
    return true
  end

  -- 把键盘焦点交给真实主窗口（wtype 是往焦点窗口打字的），再认行。
  local cid = main_con()
  local sk = sway_sock()
  if cid and sk then
    os.execute(string.format("SWAYSOCK=%s timeout 3 swaymsg '[con_id=%d] focus' >/dev/null 2>&1", sk, cid))
    ffi.C.usleep(150000)
  end

  -- ① AT-SPI 结构定位（首选）：会话列表里按**行名前缀**找到那一行，点它中心。
  --    不靠「置顶第一行」的固定行位，也不 OCR：行被顶掉/重排/列表滚动了都还在。
  --    点击 x 取行内 120px（原 sb*0.45 那个位置，落在会话名上而不是头像）。
  local a11y_tried = false
  do
    local rr = list_item_a11y(name)
    if rr then
      local px = rr.x + math.min(120, math.floor(rr.w / 2))
      trace("open %q：a11y 命中 list item %q [%d,%d %dx%d] → 点 %d,%d",
        name, rr.name, rr.x, rr.y, rr.w, rr.h, px, rr.cy)
      a11y_tried = true
      M.click(px, rr.cy, "row")
      if wait_header(name) then
        trace("open %q：a11y 点中，标题已对上", name)
        return true
      end
      -- 已经点过一行了：下面两条路（固定第 1 行 / OCR 候选）都会再点一次，
      -- 同一行两下 = 双击 → 微信单开一扇独立会话窗把主窗顶掉（§9.1）。
      -- 所以这里直接判失败，不补第二下，让人来看日志。
      trace("open %q：a11y 点了 %q 但标题没对上，不补第二下，直接报失败", name, rr.name)
      return false
    else
      trace("open %q：a11y 会话列表里没这一行（退像素/OCR 认名）", name)
    end
  end

  -- 文件传输助手是置顶的第一行，行位固定（§3：行矩形 y=81..145，中心 113），
  -- **不管屏幕多大、窗口多宽，相对左上角的位置不变** → 直接点，不截图、不 OCR。
  -- 只有它没置顶/被顶掉了才会标题不对，那时再退到下面 OCR 认名那条路。
  if name == DEFAULT_CHAT then
    local r = win()
    local sbm = sb_now()
    if not sbm then
      trace("open %q：侧栏线量不出来（geo 为 nil），一个像素都不点", name)
      return nil
    end
    local clickx = r.x + math.floor(sbm * 0.45)
    M.click(clickx, r.y + G.ROW1_Y, "row")
    if wait_header(name) then
      trace("open %q：直接点第 1 行 y=%d", name, r.y + G.ROW1_Y)
      return true
    end
    trace("open %q：第 1 行不是它（标题 OCR 不对），退到认名", name)
  end

  local rows = list_rows()
  local cands = {}
  if rows then
    for _, r in ipairs(rows) do
      if name_hit(r.text, name) then cands[#cands + 1] = r end
    end
  end
  -- 认不出就**什么都不点**然后报错。以前这里退回「点行 1」，而列表第一行是按
  -- 最后消息时间排的 —— 2026-12-10 就这么把三条测试消息发进了真人会话
  -- 「达人 我是个大叔」。点错人的代价远大于失败一次：宁可不发。
  if #cands == 0 then
    die(string.format("会话列表里没认出 %q（OCR 结果：%s）", name,
      rows and (#rows .. " 行") or "抓图失败"))
  end

  local sb = (geo() or {}).sb or 418
  local clickx = win().x + math.min(math.floor(sb * 0.45), sb - 40)
  -- 每个候选点一下、轮询标题最多 2.5s（wait_header）再判：间隔这么长，
  -- 绝不可能是双击；同一行更不会再补第二下（补第二下会单开独立窗顶掉主窗）。
  for i = 1, math.min(#cands, 2) do
    local r = cands[i]
    M.click(clickx, r.y, "row")
    if wait_header(name) then
      trace("open %q：点中「%s」y=%d", name, r.text, r.y)
      return true
    end
    trace("open %q：点「%s」y=%d 后标题不对，再试下一个", name, r.text, r.y)
  end
  trace("open %q：没进去（列表：%s）", name, rows and #rows or -1)
  return false
end

-- 内部：把字打进「当前」会话并点 Send。不搜索，不对外。
-- 判据：点完 Send 后库被写 = 消息真的落到会话里了（不是「输入框看起来空了」）
local function send_here(text, name)
  if not text or text == "" then die("发消息需要文字") end
  -- 谁、发了什么：正文进账本要等 ENTER 之后（成败都记），这里先记一行意图，
  -- 免得「打进去了但回车没发」这种事在日志里完全看不见。
  dbg("发文字 → %s：%s", name or "(当前会话)",
    #text > 120 and (text:sub(1, 120) .. "…（" .. #text .. "B）") or (text:gsub("%s+", " ")))

  local ix, iy = input_pt()
  M.click(ix, iy, "input")                          -- 聊天输入框（实测，不是比例算的）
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
  slog("发出 文字 → %s：%s%s", name or "(当前会话)",
    #text > 120 and (text:sub(1, 120) .. "…（" .. #text .. "B）") or (text:gsub("%s+", " ")),
    ok and "" or "（WAL 未确认）")
  -- 成功与否都要记账：WAL 没确认不等于没发出去（历史上真发生过「报未确认但
  -- 消息已落地」），漏记一笔就会让 bridge 把自己的回信当指令，套娃从这里开始。
  record_out(text)
  return ok
end

-- 发消息 = 先 open 进会话（点列表第一行，已在就直接用），再点输入框打字发。
-- open 内部已经验过「右侧标题就是目标」，所以这里不用再验一遍。
function M.send(name, text)
  if not (name and name ~= "") then die("send 需要会话名") end
  if not main_ok() then die(not_main()) end
  M.open(name)
  return send_here(text, name)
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
  if not (name and name ~= "") then die("send_file 需要会话名") end
  if not (path and path ~= "") then die("send_file 需要文件路径") end
  if path:sub(1, 1) ~= "/" then die("send_file 只收绝对路径：" .. path) end
  local fh = io.open(path, "rb")
  if not fh then die("文件读不到（不存在或没权限）：" .. path) end
  fh:close()

  M.open(name)

  -- 第一段：点工具栏文件夹图标，等 GTK 选择框起来。
  -- 对话框一起来，"文件名"输入框**自动带焦点且内容全选**（实测两次都一样），
  -- 所以直接打字即可覆盖。绝不点坐标：那扇窗被 sway 平铺成 853x1440，和主窗口
  -- 的等比缩放无关，dlg_name 缩放后落在文件列表上，点空后路径就打进了聊天框，
  -- 回车把路径当文字发了出去（2026-12-10 连发两条 "/tmp/gh-trending.png"）。
  -- 先点实测的文件夹簇（第 3 个）；没起来就把其余图标挨个试一遍（搜索跳过收藏）——
  -- 图标次序随微信版本变，与其断言「第 2 簇一定是文件夹」，不如点错了自己纠正。
  -- 只在「对话框没起来」时才会往下试，正常路径仍是一次点击。
  -- 候选表优先用常量（窗口固定，位置恒定）：第 1 个就是文件夹本身，后面几个是
  -- 「微信换了图标次序」时的自纠错位。窗口被拉过（tb_ok 假）才退回实测几何。
  local r0 = win()
  local cand = {}
  do
    local fx, fy = tool_file_pt()
    cand[1] = { fx, fy }
    if tb_ok(r0) then
      for i = 1, G.BAR_N do
        if i ~= ICON_FILE and i ~= 2 then            -- 跳过收藏（2），第 3 个已排第 1
          cand[#cand + 1] = { r0.x + G.ICON_X[i], r0.y + r0.h - G.ICON_DY }
        end
      end
    else
      local g = geo()
      if g and g.toolbar_y then
        for i, cx in ipairs(g.icons) do
          if i ~= 2 and i ~= ICON_FILE then cand[#cand + 1] = { r0.x + cx, r0.y + g.toolbar_y } end
        end
      end
    end
  end
  local opened = false
  for i, pt in ipairs(cand) do
    M.click(pt[1], pt[2], "bar")
    if wait_dlg(true, i == 1 and 5000 or 2500) then
      if i > 1 then trace("修正：第 %d 个图标才是文件夹（原先点第 2 个没反应）", i) end
      opened = true
      break
    end
    -- 这里原先补一发 ESC 去收「万一点开的是别的小面板」。ESC 打在微信主窗上
    -- 就是「退出登录」（12-17 18:18 实测：单发一条 key ESC → 2s 后浮窗
    -- 330x231 @1115,604 挂上来）。对话框没起来时焦点就在主窗 → 一个键都不按，
    -- 直接试下一个图标；残影由下一击点击收掉。
  end
  if not opened then
    die("选择文件对话框没起来（底栏 " .. #cand .. " 个图标全试过），什么都没发")
  end
  -- 直接粘整条绝对路径（对话框起来时 Name 框已带焦点且全选），不用 click、不用清空。
  -- 不逐字符打：自动补全会抢焦点把后半截路径吃掉，回车换来一扇不关的对话框。
  -- 粘路径 → 回车，**要 Name 框拿到焦点**。
  -- 对话框「出现了」≠「能打字了」：GTK 先画窗、焦点却停在文件列表上 —— 2026-12-17
  -- 实测三轮粘贴全落空（1200/2500/4000 全超时，最后 ESC 收场），就是这条：
  -- 「Name 框自动带焦点」这个前提不成立（或焦点被列表抢走）。
  -- 现在结构定位：AT-SPI 里那条 role="text" name="File name:" 的节点就是 Name 框
  -- （对话框里其它 text 节点只有它和目录 label）。先 SetFocus action（不碰坐标），
  -- 再 Ctrl+A 清空再粘 —— 实测 SetFocus 有效（action[0]=SetFocus 返回 true），
  -- 但粘进去是**追加**的，不清会叠出 "/tmp/cur2.pnnng/tmp/cur2.png"。
  local function dlg_name_entry()
    -- ttl 4s：对话框开着的时候小部件不变，而 focus/回读每轮都问它 ——
    -- 用 1s 默认值每轮都要重扫整棵树（2.2s/轮，17:17 实测三轮 = 60s 才发出去）。
    local list = a11y_all({ role = "text", ttl_ms = 4000 })
    if not list then return nil end
    for _, rr in ipairs(list) do
      local nm = (rr.name or ""):lower()
      if nm:find("file name", 1, true) or nm:find("文件名", 1, true) then return rr end
    end
    return nil
  end
  local function focus_name_box()
    local mm = a11y()
    local e = dlg_name_entry()
    if not (mm and e and e.path) then return false end
    local out = mm.run({ action = "act", app = "wechat", path = e.path,
                         match = "SetFocus", depth = 30, max = 8000 })
    trace("File name 框 SetFocus：%s", tostring(out))
    if tostring(out):find("返回 true", 1, true) then return true end
    -- action 不行才点它：a11y 给的坐标在 Wayland 下是**窗口相对**的
    -- （dialog 节点报 [0,0 617x412]，浮窗实际在 971,514），必须加浮窗原点。
    local _, dr, tok = find_dlg_rect(win())
    if not (tok and dr) then return false end
    local px, py = dr.x + e.cx, dr.y + e.cy
    if px < dr.x or px > dr.x + dr.w or py < dr.y or py > dr.y + dr.h then return false end
    trace("点 File name 框 %d,%d（浮窗 @%d,%d）→ 回读：%s", px, py, dr.x, dr.y,
      tostring(mm.run({ action = "text", app = "wechat", path = e.path })))
    vm(string.format("click %d %d", px, py))
    return true
  end
  local function name_box_text()
    local mm = a11y()
    local e = dlg_name_entry()
    if not (mm and e and e.path) then return nil end
    local s = mm.run({ action = "text", app = "wechat", path = e.path })
    if type(s) ~= "string" or s:sub(1, 4) == "a11y" then return nil end
    return s
  end
  ffi.C.usleep(1200000)
  focus_name_box()
  local closed = false
  for _, wms in ipairs({ 1200, 2500, 4000 }) do
    ffi.C.usleep(300000)
    M.clear()                                   -- Ctrl+A + BackSpace：不叠字
    if not M.paste(path) then M.type(path) end
    ffi.C.usleep(500000)                        -- 等自动补全吞下整条路径
    local got = name_box_text()
    trace("File name 框回读：%q（要 %q）", tostring(got), path)
    M.key("ENTER")
    if wait_dlg(false, 4000) then closed = true; break end
    trace("路径没吃进去（等了 %dms），重试", wms)
    focus_name_box()
  end
  -- 判据只有一个：那扇窗关了 = 文件真挂进草稿区了。没关就是没挂上，
  -- 这时按 ENTER 会把半截路径发出去，必须先 ESC 收场再报错。
  if not closed then
    -- 只有那扇对话框**确实还在**才发 ESC（收的是对话框，不是主窗）。
    -- 对话框已经没了还发 ESC = 打到微信主窗 = 弹退出登录确认框。
    if wait_dlg(true, 800) then
      M.key("ESC")
      die("选择文件对话框没关（路径没被接受？），已 ESC，未发送")
    end
    die("选择文件对话框已不在（路径可能已吃进去？），不发 ESC，未发送")
  end
  ffi.C.usleep(600000)                          -- 缩略图挂进输入框、Send 变绿

  -- 第二段：回车才是真发（和 send_here 同一条路，不吃窗口尺寸）。
  -- 判据：message 库或 session 库任一被写。附件历史上只动 session 库，
  -- 文字消息动 message 库，所以两个一起盯。
  local base = (M.wal_state() or "") .. "##" .. (M.session_wal_state() or "")
  -- 账本正文：图片就写 [图片]，别的附件写 [文件] 名字。
  -- 附件以前一笔都不记（record_out 只在文字通路里调过），所以事后看账本
  -- 完全不知道「那一刻发给文件传输助手的是一张图」，只能去翻微信窗口。
  local ext = (path:match("%.([%w]+)$") or ""):lower()
  local label
  if ext == "png" or ext == "jpg" or ext == "jpeg" or ext == "gif"
     or ext == "webp" or ext == "bmp" or ext == "heic" then
    label = "[图片]"
  else
    label = "[文件] " .. (path:match("([^/]+)$") or path)
  end
  dbg("发附件 → %s：%s（%s）", name, label, path)
  M.key("ENTER")
  record_out(path, label)
  local spent = 0
  while spent < 15000 do
    local cur = (M.wal_state() or "") .. "##" .. (M.session_wal_state() or "")
    if cur ~= base then
      trace("发文件确认 %s", "写库")
      slog("发出 附件 → %s：%s（%s）", name, label, path)
      return true
    end
    ffi.C.usleep(150000)
    spent = spent + 150
  end
  io.stderr:write("wx: 等 发文件 超时（15000ms，库没动）\n")
  slog("发出 附件 → %s：%s（%s）失败：15s 库没动", name, label, path)
  return false
end

------------------------------------------------------------------ 消红点
-- 用户 2026-12-17：最左那栏（rail 的聊天 tab）上挂着未读红点，淡红点来源是
-- Service Accounts / Official Accounts / 群 这些会话行，不是普通消息。
-- sweep：抓一张窗内 PPM（win_ppm）→ 量 rail 上有没有红点 → 量会话列表
-- 每行头像右上角的红点 → 逐行点开（row tag 左键，点开就等于把该行未读清掉）
-- → 再量一次 rail 红点还在不在。
-- 全程只读像素 + 发左键，**不碰键盘**（ESC 落主窗就是「退出登录」）。
local function is_red_px(R, G, B)
  return R and R > 165 and G and G < 105 and B and B < 105
end

-- 扫一块区域里的红色像素团：连通域（4 邻接），返回 {x0,x1,y0,y1,n,x,y}。
-- 必须带包围盒：会话行头像**照片本身**也有成片红色（23:41 实测那一版按 y 聚类
-- 只要 n>=8 就把头像当红点，连点了十几行会话）。真红点是 8x8 实心圆、n≈44。
local function red_blobs(img, x0, x1, y0, y1)
  x1 = math.min(x1, img.w - 1)
  y1 = math.min(y1, img.h - 1)
  local W = x1 - x0 + 1
  if W <= 0 or y1 < y0 then return {} end
  local Hh = y1 - y0 + 1
  local mark = {}
  local function isred(ix, iy)
    local k = iy * W + ix
    if mark[k] ~= nil then return false end
    local R, G, B = img.px(img, x0 + ix, y0 + iy)
    return is_red_px(R, G, B)
  end
  local out = {}
  for iy = 0, Hh - 1 do
    for ix = 0, W - 1 do
      local k = iy * W + ix
      if mark[k] == nil then
        local R, G, B = img.px(img, x0 + ix, y0 + iy)
        if is_red_px(R, G, B) then
          local st, pts = { { ix, iy } }, 0
          mark[k] = true
          local bx0, bx1, by0, by1, sx, sy = ix, ix, iy, iy, 0, 0
          while #st > 0 do
            local q = table.remove(st)
            local qx, qy = q[1], q[2]
            pts = pts + 1; sx = sx + qx; sy = sy + qy
            if qx < bx0 then bx0 = qx end; if qx > bx1 then bx1 = qx end
            if qy < by0 then by0 = qy end; if qy > by1 then by1 = qy end
            for _, d in ipairs({ { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }) do
              local nx, ny = qx + d[1], qy + d[2]
              if nx >= 0 and nx < W and ny >= 0 and ny < Hh then
                local nk = ny * W + nx
                if mark[nk] == nil and isred(nx, ny) then
                  mark[nk] = true
                  st[#st + 1] = { nx, ny }
                end
              end
            end
          end
          out[#out + 1] = { x0 = x0 + bx0, x1 = x0 + bx1, y0 = y0 + by0, y1 = y0 + by1,
                            n = pts, x = x0 + sx / pts, y = y0 + sy / pts,
                            w = bx1 - bx0 + 1, h = by1 - by0 + 1 }
        end
      end
    end
  end
  return out
end

-- rail 上的红点：最左 80px、上半段（和 click_in_range 的 rail 闸同一条）。
-- 实测 15x15、n≈134（头像照片里偶尔的碎片 n<8 不算）。
local function rail_red(img)
  local tot = 0
  for _, b in ipairs(red_blobs(img, 0, 80, 0, 900)) do
    if b.n >= 40 and b.w >= 8 and b.w <= 24 and b.h >= 8 and b.h <= 24 then
      tot = tot + 1
    end
  end
  return tot
end

-- 一行的红角标（头像右上角 15x15 红底白字，和 rail 上那个同色）。
-- 只认「紧凑小块」：n>=40 且 w<=40 h<=26（头像照片里的大片红色被尺寸筛掉）。
-- 面积占比照 wx-detect.lua 的实测阈值：>=60 px 且 >=0.4%（行区 354x65）。
local function row_badge(img, ry0)
  local rx0 = G.LIST_X0
  local rx1 = math.min(G.LIST_X0 + 353, img.w - 1)
  local ry1 = math.min(ry0 + G.ROW_H - 1, img.h - 1)
  if ry1 <= ry0 or rx1 <= rx0 then return false, 0 end
  local nb = 0
  for _, b in ipairs(red_blobs(img, rx0, rx1, ry0, ry1)) do
    if b.n >= 40 and b.w <= 40 and b.h <= 26 then nb = nb + b.n end
  end
  local area = (rx1 - rx0 + 1) * G.ROW_H
  -- 2026-12-19：纯红点（不带数字的角标，实测 n≈52..59、8x8..13x14）也算带红。
  -- 旧门槛 nb>=60 且占比>=0.4%（≈92px）只对 15x15 带数字的角标成立，纯红点全漏
  -- → sweep 判「列内无红」→ 再双击 rail → 落回已打开的会话（看着像"点不中"）。
  return (nb >= 40 and nb / area >= 0.0015), nb
end

-- 文件传输助手的头像槽是微信绿 #07C160（wx-detect 实测占比 48%，照片头像 0%）。
-- 加这一层是因为 23:54 出过事：OCR 把「File Transfer」切头读成 "ansfe"，is_target
-- 认不出 -> 真·目标行被当噪音点掉，红消了 bridge 永远等不到。像素认头像不依赖
-- 识别质量，名字认不出时它兜底。
local function is_wx_green(r, g, b)
  return g >= 150 and g - r >= 80 and g - b >= 60
end
local function row_green_ratio(img, x0, y0, x1, y1)
  local tot, hit = 0, 0
  x1 = math.min(x1, img.w - 1); y1 = math.min(y1, img.h - 1)
  for y = y0, y1 do
    for x = x0, x1 do
      local r, g, b = img.px(img, x, y)
      tot = tot + 1
      if r and is_wx_green(r, g, b) then hit = hit + 1 end
    end
  end
  if tot == 0 then return nil end
  return hit / tot
end
-- 返回 true=是文件传输助手（绿头像）/ false=明确不是 / nil=判不出（整行选中）
local function row_is_filetransfer(img, ry0)
  local ax0, ay0 = G.LIST_X0 + 4, ry0 + 8
  local a = row_green_ratio(img, ax0, ay0, G.LIST_X0 + 42, ry0 + 52)
  local n = row_green_ratio(img, G.LIST_X0 + 45, ry0 + 8, G.LIST_X0 + 200, ry0 + 30)
  if not a or not n then return nil end
  if n > 0.10 then return nil end      -- 整行绿底（选中行）-> 判不出
  if a >= 0.30 then return true end
  if a <= 0.05 then return false end
  return nil
end

-- 返回 ok(bool), why(string), info{table}
-- 用户 2026-12-18 口径：参考 lite helper/lib/wx_watch_daemon.lua:open_chat
--   · 左栏（rail）第一个「微信」图标上的红底白字数字 = 全部未读总和；
--     **一定要消到红底白字没有（rail_red==0）逻辑才算结束**；
--   · 每轮：OCR 会话列各行名字（上半行，名字+时间戳不混）、逐行扫红角标；
--     · 非目标行（公众号/小程序/群聊…噪音）带红 → 点它一下去掉数字（一轮一个）
--       → 继续循环，直到没有噪音红；
--     · 只剩目标行（文件传输助手 / File Transfer）带红 → 停，info.target_red=true，
--       交给 bridge 进对话框走指令执行逻辑（它回话后红点自己会消）；
--     · 列内无红但 rail 还挂 → 再双击 rail 第一个图标进下一层。
-- sweep 只在成功消干净（rail 红底白字没了）或目标行带红时才返回；
-- 其余情况（超过 max_rounds 还挂着红）返回 ok=false -> detect 隔 SWEEP_GAP 再试。
function M.sweep(max_rounds)
  max_rounds = tonumber(max_rounds) or 20
  local r = win()
  if not r then return false, "no-window" end
  if r.trusted == false then return false, "window-untrusted" end
  local sbm = sb_now()
  if not sbm then return false, "no-geometry" end
  local row_y0 = G.ROW1_Y - math.floor(G.ROW_H / 2)   -- 首行顶（113-32=81）
  local entered = false
  local info = { target_red = false, cleared = 0, rail = 0 }

  local function rail_dclick(why)
    -- 落点：AT-SPI 结构定位「Weixin」那枚 tab（盒上实测 rect [1,97 60x36]，中心
    -- 31,115 落在图标墨迹里：y=115 ink=26，y=141 只有 6 = 背景）。别再自己拿像素
    -- 扫「跳过头像的下一条带」：1280 窗里头像和微信图标粘成一条（45..145），逐带法
    -- 会取到 cy=210 = 收藏 → 点错 tab（lite 的 rail_point 在它自己的几何上才行）。
    local px, py = rail_pt_a11y("chat")
    local how = "a11y"
    if not px then px, py, how = r.x + 37, r.y + 115, "const" end
    if not M.dclick(px, py, "rail") then
      trace("sweep：双击 rail 被闸拦下（%s，%d,%d via %s）", why, px, py, how)
      return false
    end
    entered = true
    trace("sweep：双击 rail 第一个图标（%s，%d,%d via %s）", why, px, py, how)
    ffi.C.usleep(900000)
    lock_release()      -- 别攥着锁做后面的 OCR / 像素扫（见 lock_release 注释）
    return true
  end

  -- OCR 会话列名字（只取行上半部，别被消息预览里的「文件传输助手」骗了）。
  -- 按行懒加载（2026-12-19）：以前一次 OCR 整列 20 行（310x1300），盒上实测
  -- 10~27s，而且这整个进程同时攥着注入锁 → 别的进程干等 15s。现在只在真要
  -- 判某一行时才 OCR 那一行（310x65，约 0.5s），命中后进 names 缓存。
  local function read_names(img)
    local nrows = math.max(1, math.min(20, math.floor((img.h - row_y0) / G.ROW_H)))
    local ocr_x = G.LIST_X0 + 44
    local ocr_w = G.LIST_X1 - G.LIST_X0 - 44
    local cache = {}
    return setmetatable(cache, { __index = function(t, i)
      local acc = ""
      if type(i) == "number" and i >= 0 and i < nrows then
        local ry = row_y0 + i * G.ROW_H
        local bs = ocr_boxes(r.x + ocr_x, r.y + ry, ocr_w, G.ROW_H, "sweep")
        if bs then
          for _, b in ipairs(bs) do
            if b.sx >= r.x + ocr_x then
              local rel = b.sy - (r.y + ry)
              local s = (b.text or ""):lower():gsub("%s+", "")
              if s ~= "" and rel >= 0 and rel < G.ROW_H * 0.55 then
                acc = acc .. s
              end
            end
          end
        end
      end
      t[i] = acc
      return acc
    end })
  end
  -- 目标行认法：名字里任何一段关键词还在就算；OCR 认不出时用头像像素兜底
  local function target_row(img, names, i)
    local n = (names and names[i]) or ""
    for _, k in ipairs({ "文件", "file", "transfer", "传输" }) do
      if n:find(k, 1, true) then return true end
    end
    if row_is_filetransfer(img, row_y0 + i * G.ROW_H) == true then return true end
    return false
  end

  local ok, why = true, "clean"
  for round = 1, max_rounds do
    local img0 = win_ppm(r)
    if not img0 then ok, why = false, "grab-failed"; break end
    info.rail = rail_red(img0)
    if info.rail == 0 then
      trace("sweep：左栏没有红点（第 %d 轮）", round)
      ok, why = true, "clean"; break
    end
    trace("sweep：第 %d 轮，左栏有 %d 个红点", round, info.rail)
    -- ⓪ 绕过微信 bug（2026-12-19 用户口径）：双击 rail「微信」常常无操作、
    --    既定位不到文件传输助手、又把未读数字直接消掉。所以本轮先不双击：
    --    直接看第二列第二行（搜索框下第 2 格）——是文件传输助手且带红底白字
    --    → 直接交 bridge（它自己 M.open 进对话框），不点任何行。
    -- 只查首行（搜索框下第 1 格）和它下面那一格：目标行不在前两格就别指望
    -- 这一步能省，直接走双击 rail 的正路。以前的坑：只查 i=1（第 2 格）时，
    -- 文件传输助手正好在第 1 格就漏判 → 白双击一次 rail（2026-12-19 14:27）。
    do
      local names0 = nil
      for i = 0, 1 do
        local hasb, nb = row_badge(img0, row_y0 + i * G.ROW_H)
        if hasb then
          names0 = names0 or read_names(img0)
          if names0 and target_row(img0, names0, i) then
            info.target_red = true
            trace("sweep：第 %d 轮 第 %d 行「%s」是文件传输助手且带红 n=%d -> 交 bridge（不双击 rail）",
                  round, i + 1, names0[i] or "?", nb)
            ok, why = true, string.format("target-red row=%d n=%d", i + 1, nb)
            break
          end
        end
      end
      if info.target_red then break end
    end
    -- ① 双击 rail 第一个图标（聊天 tab，红点画在它右上角）→ 最新会话顶到第二列首行
    if not rail_dclick("进会话列表") then ok, why = false, "dclick-blocked"; break end
    local img = win_ppm(r)
    if not img then ok, why = false, "grab-failed"; break end
    -- ② OCR 会话列名字（第 1 行按用户口径优先判；整列 ≤20 行是兜底：lite 实测服务
    -- 通知能排到第 13 行，只看第 1 行会永远扫不到它那份红角标 → still-red）。
    if not ocr() then ok, why = false, "no-ocr"; break end
    local names = read_names(img)
    local nrows = math.max(1, math.min(20, math.floor((img.h - row_y0) / G.ROW_H)))
    local is_target = function(i) return target_row(img, names, i) end
    -- 这一行是不是当前已打开的会话（微信给选中行铺绿底）——已打开的会话没有红角标
    local function row_open(i)
      local ry0 = row_y0 + i * G.ROW_H
      local cy = ry0 + math.floor(G.ROW_H / 2)
      for _, f in ipairs({ 0.45, 0.6, 0.75 }) do
        local cx = G.LIST_X0 + math.floor((G.LIST_X1 - G.LIST_X0) * f)
        local R, Gc, B = img.px(img, cx, cy)
        if R and Gc and B and Gc > 140 and (Gc - R) > 50 and (Gc - B) > 40 then
          return true
        end
      end
      return false
    end
    local function click_row(i)
      local cx = r.x + math.floor((G.LIST_X0 + G.LIST_X1) / 2)
      local cy = r.y + row_y0 + i * G.ROW_H + math.floor(G.ROW_H / 2)
      local okk = M.click(cx, cy, "row")
      lock_release()
      return okk
    end

    -- ③ 第 1 行（搜索框下第一格）按用户口径优先判
    local has1, n1 = row_badge(img, row_y0)
    local acted = false
    if is_target(0) then
      if has1 then
        info.target_red = true
        ok, why = true, string.format("target-red row=1 n=%d", n1)
        trace("sweep：第 %d 轮 第 1 行「%s」是文件传输助手且带红 n=%d -> 进对话框",
              round, names[0] or "?", n1)
        break
      elseif row_open(0) then
        info.target_red = true
        ok, why = true, "target-open row=1"
        trace("sweep：第 %d 轮 第 1 行「%s」是文件传输助手且已是当前会话 -> 交 bridge",
              round, names[0] or "?")
        break
      end
      -- 是目标但没红也没打开：往下扫整列，看别的会话有没有红角标
    elseif has1 then
      -- 不是目标又带数字：点一下消掉一个数字，再双击左栏「微信」看新的首行
      if not click_row(0) then ok, why = false, "row-click-failed"; break end
      info.cleared = info.cleared + 1
      acted = true
      trace("sweep：第 %d 轮点第 1 行「%s」消一个噪音数字 n=%d（共消 %d）",
            round, names[0] or "?", n1, info.cleared)
      ffi.C.usleep(900000)
    end

    -- ④ 首行没结论 → 扫整列：目标行优先（别漏真消息），其次噪音行（点掉消数字）
    if not acted then
      local pick, pickn, trow, tn = nil, 0, nil, 0
      for i = 0, nrows - 1 do
        local has, n = row_badge(img, row_y0 + i * G.ROW_H)
        if has then
          if is_target(i) and not trow then trow, tn = i, n
          elseif not pick then pick, pickn = i, n end
        end
      end
      if pick then
        if not click_row(pick) then ok, why = false, "row-click-failed"; break end
        info.cleared = info.cleared + 1
        trace("sweep：第 %d 轮（首行无结论）点第 %d 行「%s」消一个噪音数字 n=%d（共消 %d）",
              round, pick + 1, names[pick] or "?", pickn, info.cleared)
        ffi.C.usleep(900000)
      elseif trow then
        info.target_red = true
        ok, why = true, string.format("target-red row=%d n=%d", trow + 1, tn)
        trace("sweep：第 %d 轮 目标行（第 %d 行「%s」）带红 n=%d -> 进对话框", round,
              trow + 1, names[trow] or "?", tn)
        break
      else
        local img2 = win_ppm(r)
        info.rail = img2 and rail_red(img2) or 0
        if info.rail == 0 then ok, why = true, "clean"; break end
        trace("sweep：第 %d 轮列内无红但 rail 还挂 %d 个，再双击一轮", round, info.rail)
        if round == max_rounds then ok, why = false, "still-red" end
        ffi.C.usleep(400000)
      end
    end
  end
  -- ⑤ 消完噪音后回到主会话列表，别把人停在刚点开的别人的会话里；
  --    命中目标行时停在原地（bridge 直接读，红角标不白消）。
  if entered and not info.target_red then rail_dclick("回主会话列表") end
  return ok, why, info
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

M.geo = G          -- 几何常量（窗口内坐标，docs/wechat.md §3/§4.4）
M.const = G

-- 诊断面：动态调用（luajit -e + loadfile）要能看见「判据算出来什么」，
-- 而不是靠 debug.getupvalue 一层层反射 local（早先 last_bubble 就是这么捞的，
-- 反射到的 upvalue 下标一改版就错，且拿不到返回值语义）。
-- 这些都只读不点：想知道「菜单弹出来没」用 menu_highlight_y，想看落点用
-- last_bubble 的返回值，绝不为了看一眼就去点一下。
M.last_bubble       = function() local x, y = last_bubble() return x, y end
M.menu_highlight_y  = function(x, y) return menu_highlight_y(x, y) end
M.header_is         = function(name) return header_is(name) end
M.main_ok           = function() return main_ok() end
M.list_rows         = function() return list_rows() end
M.copy_once         = function() return copy_once() end
M.voice_try         = function(t) return voice_try(t) end

--------------------------------------------------------------------- CLI

local argv = { ... }
local sub = argv[1]

if sub == "open" then
  local ok = M.open(argv[2] or "")
  print(ok and "open ok" or "open 未确认（标题未变）")
elseif sub == "dlg-cancel" or sub == "dlg_cancel" or sub == "cancel-dlg" then
  -- 点掉居中确认框的「Cancel / 取消」按钮（见 M.dlg_cancel 头注释）。
  local res = M.dlg_cancel()
  print(res and ("dlg_cancel " .. res) or "dlg_cancel 未执行（窗口不可信/sway 树读不到）")
  if res == "failed" then os.exit(1) end
elseif sub == "cancel_exist" or sub == "cancel-logout" then
  -- 只发键盘 ESC，一个鼠标事件都没有（见 M.cancel_exist 头注释）。
  local res = M.cancel_exist()
  print(res and ("cancel_exist " .. res) or "cancel_exist 未执行（窗口不可信/OCR 不可用/不在主界面）")
  if res == "failed" then os.exit(1) end
elseif sub == "say" or sub == "send" then
  local name, text = argv[2], argv[3]
  if not (name and text) then die("用法: wx.lua " .. sub .. " <会话名> <文字>") end
  local ok = M.send(name, text)
  -- ok = 微信库真被写了（M.send 内部走 wait_wal 判据），这就是送达凭证。
  -- 带上 ts=<epoch>：想让 bridge 的认领台账（wx-bridge.claim 第一列）核对
  -- 「我这条回信有没有被认领掉」时，只需比大小，不用 sleep 等下一轮日志。
  print(ok and (sub .. " ok ts=" .. os.time()) or (sub .. " 未确认（库没写）"))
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
elseif sub == "voice" then
  -- wx.lua voice [文本] —— 只验「语音气泡 → 右键 → Audio to Text」这一步。
  -- 不给文本就用 123 实测到的那条语音气泡 a11y 名：Audio2"sec"。
  local t = M.voice_try(argv[2] or [[Audio2"sec]])
  print("voice: " .. tostring(t))
elseif sub == "copy" then
  local t = M.copy_last(argv[2])
  if t then
    print(t)
  else
    io.stderr:write("wx: 没复制到正文\n")
    os.exit(1)
  end
elseif sub == "rail" then
  -- wx.lua rail <chat|contacts|favorites|moments|channels|search|mini|mobile|more>
  -- 走 AT-SPI 结构定位点左栏 tab；结构里找不到就退「最左 60px 竖栏」的固定 y 常量。
  local key = tostring(argv[2] or ""):lower()
  if key == "" then
    die("用法: wx.lua rail <chat|contacts|favorites|moments|channels|search|mini|mobile|more>")
  end
  -- 只放行上半段七个 tab；Mobile(1357)/More(1405, 就是 ☰) 刻意不在表里：
  -- 那两枚通向「☰ → 设置 → 账号与存储 → 退出登录」，不给自动化开这条路。
  local RAIL_Y = { chat = 115, contacts = 163, favorites = 211, moments = 259,
                   channels = 307, search = 355, mini = 403 }
  if not RAIL_Y[key] then
    die("rail 只支持 chat|contacts|favorites|moments|channels|search|mini（底部 Mobile/More/☰ 不放行）")
  end
  local px, py, rr = rail_pt_a11y(key)
  local how = "a11y"
  if not rr then
    local r = win()
    if not (r and RAIL_Y[key]) then
      print("rail 失败：结构里没有 " .. key .. "，也没有固定 y 常量")
      os.exit(1)
    end
    px, py, how = r.x + 31, r.y + RAIL_Y[key], "常量"
  end
  trace("rail %s → %d,%d（%s）", key, px, py, how)
  local ok = M.click(px, py, "rail")
  print(ok and ("rail " .. key .. " ok（" .. how .. " " .. px .. "," .. py .. "）")
            or ("rail " .. key .. " 被落点守卫丢弃"))
elseif sub == "type" then
  print(M.type(argv[2] or "") and "type ok" or "type 失败")
elseif sub == "key" then
  local k = argv[2] or ""
  if k == "" then die("用法: wx.lua key DOWN|ENTER|ESC|TAB|...") end
  print(M.key(k) and ("key " .. k .. " ok")
        or ("key " .. k .. " 未发出（队列超时，或被按停落点闸拦下——ESC 需有浮窗）"))
elseif sub == "clear" then
  print(M.clear() and "clear ok" or "clear 失败")
elseif sub == "sweep" then
  local ok, why, info = M.sweep(tonumber(argv[2]) or nil)
  info = info or {}
  print(string.format("sweep: %s (%s) target_red=%d cleared=%d rail=%d",
    tostring(ok), tostring(why), info.target_red and 1 or 0,
    info.cleared or 0, info.rail or 0))
elseif sub == "dclick" or sub == "click" then
  -- 手动点击也要报语义区（chat/row/input/bar），没有「整窗放行」这一档。
  -- 2026-12-10 17:3x 之前这里是写死 tag="menu" 的调试口，四个退出登录真坐标
  -- 全靠它放行 —— 那不是保护，是把闸门交给调用方自己声明。
  -- 现在未知/缺省 tag 一律按 chat 卡进聊天正文，☰(30,1404)、设置菜单、
  -- 确认框按钮(366,755) 全在区外，报什么 tag 都点不到。
  local x, y, tag = tonumber(argv[2]), tonumber(argv[3]), argv[4]
  if not (x and y) then die("用法: wx.lua " .. sub .. " X Y [chat|row|input|bar]") end
  if tag and not CLICK_TAGS[tag] then
    die(string.format("没有 %q 这个落点区（只有 chat/row/input/bar）", tag))
  end
  local ok = (sub == "click") and M.click(x, y, tag) or M.dclick(x, y, tag)
  print(ok and (sub .. " ok") or (sub .. " 被落点守卫丢弃（不在 " .. (tag or "chat") .. " 区）"))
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
    x, y, w, h = 0, 0, SCRW, SCRH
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
elseif sub == "dbg" then
  -- wx.lua dbg [行数]          看最近 n 行调试账本（默认 60）
  -- wx.lua dbg shot            列出 /tmp/wx-dbg-*.png
  -- wx.lua dbg clear           清空账本
  local a2 = argv[2]
  if a2 == "shot" then
    local p = io.popen("ls -lt /tmp/wx-dbg-*.png 2>/dev/null | head -20")
    local out = p:read("*a") or ""
    p:close()
    print(out ~= "" and out or "（没有调试截图）")
  elseif a2 == "clear" then
    os.remove(DBG_PATH)
    print("已清空 " .. DBG_PATH)
  else
    local n = tonumber(a2) or 60
    local f = io.open(DBG_PATH, "r")
    if not f then print("（账本空的：" .. DBG_PATH .. "）") os.exit(0) end
    local lines = {}
    for line in f:lines() do lines[#lines + 1] = line end
    f:close()
    for i = math.max(1, #lines - n + 1), #lines do print(lines[i]) end
  end
elseif sub == "probe" then
  -- wx.lua probe —— 常量自检：把 G 的落点和实测几何对一遍，只量不点。
  -- 常量是唯一真值（docs/wechat.md §3/§4.4），这里唯一的作用是「界面换了/窗口
  -- 被拖过」时能当场看出来：任何一项偏差 > 8px 就退 1。
  local r = win()
  local g = geo()
  if not g then print("probe: 量不到窗口几何（微信在不在？）") os.exit(1) end
  local TOL = 8
  local bad = 0
  local function cmp(label, want, got)
    if not got then print(string.format("%-10s 常量 %s  实测 量不到  ← 偏差", label, tostring(want))) bad = bad + 1 return end
    local d = got - want
    local ok = math.abs(d) <= TOL
    if not ok then bad = bad + 1 end
    print(string.format("%-10s 常量 %-5d 实测 %-5d %+d %s", label, want, got, d, ok and "OK" or "← 偏差"))
  end
  print(string.format("窗口   %dx%d @%d,%d（常量按 %dx%d 量）", r.w, r.h, r.x, r.y, PANE_W, PANE_H))
  cmp("侧栏线", G.SB, g.sb)
  cmp("工具栏y", r.h - G.ICON_DY, g.toolbar_y)
  for i, want in ipairs(G.ICON_X) do
    if i <= G.BAR_N then cmp("图标" .. i, want, g.icons[i]) end
  end
  print(string.format("图标个数  常量 %d 实测 %d %s", G.BAR_N, #g.icons,
    (#g.icons == G.BAR_N) and "OK" or "← 偏差"))
  local ix, iy = input_pt()
  local fx, fy = tool_file_pt()
  local sx, sy = send_pt_a11y()
  print(string.format("落点  输入框(%d,%d) 文件夹(%d,%d) Send(%d,%d)%s",
    ix, iy, fx, fy, sx or (r.x + r.w - G.SEND_DX), sy or (r.y + r.h - G.ICON_DY),
    sx and "（a11y）" or "（常量）"))
  -- AT-SPI 结构定位逐项对一遍：有结构就不该再看像素（这里是「结构 vs 常量」的账）
  print("--- a11y（Qt 无障碍树）---")
  for i = 1, (G.BAR_N or 5) do
    local ax, ay, arr = bar_pt_a11y(i)
    if ax then
      print(string.format("图标%d  %-28s [%d,%d %dx%d] 中心 %d,%d  Δx %+d Δy %+d",
        i, arr.name, arr.x, arr.y, arr.w, arr.h, ax, ay,
        ax - G.ICON_X[i], ay - (r.h - G.ICON_DY)))
    else
      print(string.format("图标%d  结构里没找到（BAR_NAMES[%d] 未命中）", i, i))
    end
  end
  local ok_in = ix > r.x + G.SB and ix < r.x + r.w
  print(string.format("输入框在聊天区=%s", ok_in and "YES" or "NO（点不到！）"))
  if not ok_in then bad = bad + 1 end
  print(bad == 0 and "probe: 常量与实测一致" or ("probe: " .. bad .. " 项偏差"))
  os.exit(bad == 0 and 0 or 1)
elseif sub == "a11y" then
  -- wx.lua a11y [name] —— AT-SPI 结构定位自检（只读，不点）。
  -- 不给 name：列 wechat 树里所有 showing 的 button（看名字是什么，填 BAR_NAMES）；
  -- 给 name：对 BAR_NAMES 里每个候选名各 locate 一次，打印矩形与是否被采用。
  local m = a11y()
  if not m then print("a11y: wx-a11y.lua 加载失败 / libatspi 不可用") os.exit(1) end
  local nm = argv[2]
  if nm then
    local rr, hit = a11y_rect({ nm }, { role = "button" })
    if rr then
      print(string.format("locate %-14s → %s [%d,%d %dx%d] 中心 %d,%d",
        nm, rr.name, rr.x, rr.y, rr.w, rr.h, rr.cx, rr.cy))
    else
      print("locate " .. nm .. " → 没找到")
    end
    os.exit(rr and 0 or 1)
  end
  print(m.run({ action = "find", app = "wechat", role = "button", showing = true, limit = 80 }))
  os.exit(0)
elseif sub == "map" then
  print("来源 docs/wechat.md §3/§4.4（窗口内坐标常量）")
  local ks = {}
  for k, v in pairs(G) do
    if type(v) == "number" then ks[#ks + 1] = k end
  end
  table.sort(ks)
  for _, k in ipairs(ks) do print(string.format("%-9s %d", k, G[k])) end
  print(string.format("ICON_X    %s", table.concat(G.ICON_X, " ")))
else
  print([[
用法:
  wx.lua open  [会话名]         进会话（点列表第一行；省略=文件传输助手）
  wx.lua send  <会话名> <文字>  进会话并发送
  wx.lua say   <会话名> <文字>  同 send
  wx.lua file  <会话名> <路径>  进会话并发文件/图片
  wx.lua image <会话名> <路径>  同 file
  wx.lua snap  <会话名> [x y w h]  grim 截图（不给区域=整屏）发过去
  wx.lua type  <文字>           只输入
  wx.lua clear                  清空输入框
  wx.lua key   DOWN|ENTER|ESC   按键
  wx.lua copy  [会话名]         复制最末一条正文（省略=文件传输助手，自带进会话）
  wx.lua dlg-cancel            点掉居中确认框的 Cancel/取消 按钮（sway 浮窗矩形 + OCR 认字）
  wx.lua cancel_exist          取消挂着的「退出登录」确认框（只发键盘 ESC，不点鼠标）
  wx.lua click  X Y [区]        点一下（区：chat/row/input/bar，默认 chat）
  wx.lua dclick X Y [区]        双击（同上，别拿它点按钮，没有整窗放行那一档）
  wx.lua shot  OUT.png [x y w h]
  wx.lua dbg  [n|shot|clear]    调试账本：最近 n 行 / 调试截图清单 / 清空
  wx.lua map                    打印坐标表]])
end

return M

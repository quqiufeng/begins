#!/usr/bin/env luajit
-- wx-calib.lua —— 微信界面校准：最大化 → 进文件传输助手 → 截全屏 → OCR → 写 wx-map.lua
--
-- 为什么要有这个脚本：
--   wx.lua 里的坐标是人量出来的，窗口尺寸/DPI/字体一变就全错，而且没法自证。
--   人在上面量一次只能量一次；机器能量很多次，还能把「凭什么这么算」写进同一份
--   map 文件里（source 字段），下次坏了能一眼看出是哪一项退化成默认值。
--
-- 为什么 OCR 在盒子上跑而不是在主机：
--   主机是 x86_64、盒子是 aarch64，lite 的 libocr_simple.so 过不去；
--   但盒子 /root/.local/share/lite/lib 里已经有 aarch64 的同一份库和 onnxruntime
--   （sherpa/ 下），模型在 /root/models/ocr —— 直接 FFI 加载，脚本自包含、无子进程。
--
-- 为什么分块 OCR 而不是整屏一张：
--   det 输入最长边固定 960（libocr_simple.c 的 DET_LIMIT），2560x1440 整屏缩一半
--   之后 10px 高的 "Search"/"Send" 直接检测不到，只剩消息气泡那种大字。
--   所以整屏只留档，定位一律按区域抓小图（grim -g），原尺寸喂给 OCR。
--
-- 步骤（顺序不能变）：
--   0. 找到面积最大的 wechat 窗口 → focus → fullscreen enable → 回读 rect 确认
--   1. OCR 左上角找 Search            → search
--   2. 点搜索框、清空、输入 File Transfer
--   3. OCR 左侧列表首个 File Transfer → first_hit
--   4. DOWN + ENTER 进会话，OCR 顶部确认标题
--   5. OCR 右下角找 Send              → send
--   6. 由 Send 反推输入框             → input
--   7. 写 wx-map.lua（带 source/时间戳）
--
-- 用法：
--   wx-calib.lua                 全流程，写 /opt/desktop/deploy/wx-map.lua
--   wx-calib.lua --dry           只算不写（打印 map）
--   wx-calib.lua --no-enter      做到搜索列表就停（不回车，不改会话）
--   wx-calib.lua --out PATH      指定 map 输出路径
--   wx-calib.lua --dump          额外把每块 OCR 原始结果打出来（排错）
-- 环境变量：WX_MAP（输出路径）、WX_CALIB_TMP（默认 /tmp/wx-calib）

local ffi = require("ffi")

ffi.cdef [[
int usleep(unsigned int usec);
typedef struct ocr_simple_t ocr_simple_t;
ocr_simple_t *ocr_simple_create(const char *, const char *, const char *);
char *ocr_simple_run(ocr_simple_t *, const char *);
void ocr_simple_free(char *);
void ocr_simple_destroy(ocr_simple_t *);
]]

local WAYLAND_ENV = "XDG_RUNTIME_DIR=/run/user/0 WAYLAND_DISPLAY=wayland-1"
local VM_CMD   = os.getenv("VM_CMD") or "/tmp/vmouse.cmd"
local OUT_PNG  = os.getenv("WX_CALIB_TMP") or "/tmp/wx-calib"
local MAP_OUT  = os.getenv("WX_MAP") or "/opt/desktop/deploy/wx-map.lua"
local OCR_DIR  = os.getenv("OCR_DIR") or "/root/models/ocr/"
local OCR_LIB  = os.getenv("OCR_LIB") or "/root/.local/share/lite/lib/libocr_simple.so"

local argv = { ... }
local DRY, NO_ENTER, DUMP = false, false, false
for i = 1, #argv do
  local a = argv[i]
  if a == "--dry" then DRY = true
  elseif a == "--no-enter" then NO_ENTER = true
  elseif a == "--dump" then DUMP = true
  elseif a == "--out" then MAP_OUT = argv[i + 1]; i = i + 1
  end
end

local function log(fmt, ...)
  io.stderr:write("wx-calib: " .. string.format(fmt, ...) .. "\n")
end

local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1")
  local out = p:read("*a") or ""
  p:close()
  return out
end

local function shok(cmd)
  local p = io.popen(cmd .. " >/dev/null 2>&1; echo $?")
  local code = (p:read("*a") or ""):gsub("%s+$", "")
  p:close()
  return code == "0"
end

--------------------------------------------------------------------- 输入设备

-- 往常驻 vmoused 队列塞一行，轮询到队列被吃干净
local function vm(line)
  local f = io.open(VM_CMD, "a")
  if not f then
    log("打不开 %s（vmoused 没跑？systemctl status vmoused）", VM_CMD)
    os.exit(1)
  end
  f:write(line .. "\n")
  f:close()
  local spent = 0
  while spent < 4000 do
    ffi.C.usleep(10000)
    spent = spent + 10
    local g = io.open(VM_CMD, "r")
    if g then
      local left = g:read("*a") or ""
      g:close()
      if left:match("^%s*$") then
        ffi.C.usleep(10000)
        return true
      end
    end
  end
  return false
end

local function click(x, y) return vm(string.format("click %d %d", x, y)) end
local function key(name) return vm("key " .. name:upper()) end

local function shq(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local function wtype(args) return shok(WAYLAND_ENV .. " wtype " .. args) end
local function clear_box()
  -- 两遍：Qt 搜索框有时第一遍只吃掉一半
  wtype("-M ctrl -k a -m ctrl -k BackSpace")
  ffi.C.usleep(60000)
  wtype("-M ctrl -k a -m ctrl -k BackSpace")
  ffi.C.usleep(60000)
end

-- 输字为什么不用 wtype 逐键敲：实测只会送进前 1~2 个字符就断，
-- 搜索 "File Transfer" 出来一堆 "FIRO蓝牙耳机…" 之类的联系人。
-- 走 wl-copy + Ctrl+V 是这条链上唯一稳定的输入方式。
local function paste_text(text)
  if not shok(string.format("printf %%s %s | %s wl-copy", shq(text), WAYLAND_ENV)) then
    return false
  end
  ffi.C.usleep(120000)
  return wtype("-M ctrl -k v -m ctrl")
end

--------------------------------------------------------------------- sway 查询

local function sway(msg)
  local sock = os.getenv("SWAYSOCK")
  if not sock or sock == "" then
    local out = sh("ls /run/user/0/sway-ipc.*.sock 2>/dev/null | head -1")
    sock = out:gsub("%s+$", "")
  end
  if sock == "" then return "" end
  -- msg 只来自本文件里的固定串，不会再拼外部输入，别加引号（加了 swaymsg 会把
  -- "-t get_tree" 当成一整个参数）
  return sh(string.format("SWAYSOCK=%s swaymsg %s", sock, msg))
end

-- 逐行扫 sway 的 get_tree：rect 在 app_id 之后、fullscreen_mode 之前
-- （sway 输出字段顺序固定）。只看有 app_id 的叶子窗口，够用且不用带 JSON 库。
local function wechat_windows()
  local txt = sway("-t get_tree")
  local wins, cur, in_rect = {}, nil, false
  local cur_id
  for line in txt:gmatch("[^\n]+") do
    local k, v = line:match('^%s*"([%w_]+)":%s*(.-),?%s*$')
    if k == "id" and not cur then
      cur_id = tonumber(v)
    elseif k == "app_id" then
      cur = { app_id = (v:match('^"(.*)"$') or ""), id = cur_id }
      wins[#wins + 1] = cur
      in_rect = false
    elseif cur and k == "rect" then
      in_rect = true
    elseif cur and in_rect and k == "x" then cur.x = tonumber(v)
    elseif cur and in_rect and k == "y" then cur.y = tonumber(v)
    elseif cur and in_rect and k == "width" then cur.w = tonumber(v)
    elseif cur and in_rect and k == "height" then cur.h = tonumber(v); in_rect = false
    elseif cur and k == "fullscreen_mode" then cur.fs = tonumber(v)
    elseif cur and k == "focused" then cur.focused = (v == "true")
    end
  end
  local out = {}
  for _, w in ipairs(wins) do
    if w.app_id == "wechat" and w.w and w.h then out[#out + 1] = w end
  end
  return out
end

local function output_size()
  local txt = sway("-t get_outputs")
  local w, h = txt:match('"rect":%s*{%s*"x":%s*%-?%d+,%s*"y":%s*%-?%d+,%s*"width":%s*(%d+),%s*"height":%s*(%d+)')
  return tonumber(w), tonumber(h)
end

-- 第一步（用户反复强调的）：先最大化聊天框，别在小窗上量坐标
local function ensure_maximized()
  local ow, oh = output_size()
  if not ow then log("拿不到输出尺寸，按 2560x1440 走"); ow, oh = 2560, 1440 end

  local wins = wechat_windows()
  if #wins == 0 then
    log("没有 wechat 窗口；微信没启动？")
    return nil, ow, oh
  end
  table.sort(wins, function(a, b) return a.w * a.h > b.w * b.h end)
  local main = wins[1]
  log("wechat 窗口 %d 个，最大 %dx%d @ %d,%d fs=%s", #wins, main.w, main.h, main.x, main.y, tostring(main.fs))

  if main.w == ow and main.h == oh and main.fs == 1 then
    log("已经是全屏 %dx%d，跳过", ow, oh)
    return main, ow, oh
  end
  if DRY then
    log("dry: 需要 focus con_id=%s 并 fullscreen enable", tostring(main.id))
    return main, ow, oh
  end

  if main.id then sway(string.format("[con_id=%d] focus", main.id)) end
  sway("[app_id=wechat] fullscreen enable")

  -- 回读确认（不靠固定 sleep）
  for _ = 1, 50 do
    ffi.C.usleep(100000)
    local ws = wechat_windows()
    table.sort(ws, function(a, b) return a.w * a.h > b.w * b.h end)
    local m = ws[1]
    if m and m.w == ow and m.h == oh and m.fs == 1 then
      log("已最大化 %dx%d", m.w, m.h)
      return m, ow, oh
    end
  end
  log("最大化未确认（5s 超时），继续，但坐标可能对不上")
  return main, ow, oh
end

--------------------------------------------------------------------- OCR

local ocr_lib, ocr_h

local function ocr_init()
  local ok, err = pcall(function()
    ocr_lib = ffi.load(OCR_LIB)
    ocr_h = ocr_lib.ocr_simple_create(OCR_DIR .. "ch_PP-OCRv4_det_infer.onnx",
      OCR_DIR .. "ch_PP-OCRv4_rec_infer.onnx", OCR_DIR .. "ppocr_keys_v1.txt")
  end)
  if not ok or ocr_h == nil then
    log("OCR 初始化失败（%s）：%s", OCR_LIB, tostring(err))
    log("提示：LD_LIBRARY_PATH 要含 /root/.local/share/lite/lib 和 .../lib/sherpa")
    return false
  end
  return true
end

local function unescape(s)
  s = s:gsub('\\u(%x%x%x%x)', function(h) return string.char(tonumber(h, 16)) end)
  s = s:gsub('\\n', '\n'):gsub('\\t', '\t'):gsub('\\"', '"'):gsub('\\\\', '\\')
  return s
end

local function ocr_file(path)
  local s = ocr_lib.ocr_simple_run(ocr_h, path)
  if s == nil then return {} end
  local res = {}
  for x, y, w, h, t in ffi.string(s):gmatch('{"x":(%-?%d+),"y":(%-?%d+),"w":(%-?%d+),"h":(%-?%d+),"text":"(.-)"}') do
    res[#res + 1] = { x = tonumber(x), y = tonumber(y), w = tonumber(w), h = tonumber(h), text = unescape(t) }
  end
  return res
end

local function shot(path, x, y, w, h)
  local g = x and string.format("-g '%d,%d %dx%d'", x, y, w, h) or ""
  return shok(string.format("%s grim %s %s", WAYLAND_ENV, g, shq(path)))
end

-- 抓一块区域 OCR，命中项坐标换算回全屏
local function ocr_region(x, y, w, h, tag)
  local p = string.format("%s-%s.png", OUT_PNG, tag or "r")
  if not shot(p, x, y, w, h) then
    log("抓图失败 %s", p)
    return nil, p
  end
  local items = ocr_file(p)
  for _, it in ipairs(items) do
    it.gx = x + it.x + math.floor(it.w / 2)   -- 全屏中心点
    it.gy = y + it.y + math.floor(it.h / 2)
  end
  if DUMP then
    for _, it in ipairs(items) do log("  [%s] '%s' -> %d,%d", tag, it.text, it.gx, it.gy) end
  end
  return items, p
end

-- 在 OCR 结果里找包含 want 的项（忽略大小写与多余空格）
-- 只留字母数字，去掉空格/标点：OCR 会把 "File Transfer" 读成 "Fle Transfer"、"FleTransfer"
local function norm(s)
  return (s:lower():gsub("[^%w]", ""))
end

local function lev(a, b)
  local la, lb = #a, #b
  if la == 0 then return lb end
  if lb == 0 then return la end
  local prev = {}
  for j = 0, lb do prev[j] = j end
  for i = 1, la do
    local cur = { [0] = i }
    local ca = a:sub(i, i)
    for j = 1, lb do
      local cost = (ca == b:sub(j, j)) and 0 or 1
      local v = prev[j] + 1
      if cur[j - 1] + 1 < v then v = cur[j - 1] + 1 end
      if prev[j - 1] + cost < v then v = prev[j - 1] + cost end
      cur[j] = v
    end
    prev = cur
  end
  return prev[lb]
end

-- 精确子串优先；失败再按编辑距离容错（阈值 max(1, len/5)）。
-- 实测：选中行是绿底白字，PP-OCR 稳定丢字符，精确匹配会把正确的行判成没找到。
local function find_text(items, want)
  if not items then return nil end
  local w = want:lower():gsub("%s+", " ")
  for _, it in ipairs(items) do
    local t = it.text:lower():gsub("%s+", " ")
    if t:find(w, 1, true) then return it end
  end
  local wn = norm(want)
  if #wn < 4 then return nil end
  local limit = math.max(1, math.floor(#wn / 5))
  for _, it in ipairs(items) do
    local tn = norm(it.text)
    if #tn > 0 then
      if tn:find(wn, 1, true) then return it end
      if math.abs(#tn - #wn) <= limit and lev(tn, wn) <= limit then return it end
    end
  end
  return nil
end

-- 微信的 Log out 模态框一旦弹出，所有点击都落不到界面上（截图完全不变，
-- 而 vmoused 仍报 ok），排查时极难看出来。所以每步动手前先看一眼有没有它。
local function logout_dialog_visible()
  local t = ocr_region(1130, 600, 400, 130, "modal")
  return find_text(t, "log out") ~= nil or find_text(t, "logging out") ~= nil
end

-- Cancel 在 OK 右边：实测对话框居屏幕中央，Cancel 中心约 (1352,762)
local function click_cancel_logout()
  click(1352, 762)
end


--------------------------------------------------------------------- 主流程

if not ocr_init() then os.exit(2) end

local main_win, SW, SH = ensure_maximized()
if not main_win then os.exit(3) end

local MAP, SRC = {}, {}
local function set(name, x, y, src)
  MAP[name] = { math.floor(x), math.floor(y) }
  SRC[name] = src
end

-- 默认值：OCR 没命中时兜底（全部来自 2560x1440 实测，退化了要能看出来）
set("search", 164, 54, "default")
set("first_hit", 150, 136, "default")
set("input", 1163, 1394, "default")
set("send", 2518, 1414, "default")
set("pin_title", 140, 104, "default")
set("pin_hide", 167, 1302, "default")

-- 0.5 残留状态复位：只点搜索框、清空，不许按 ESC。
-- ESC 在微信里不是"关搜索框"，是退出登录：实测按两下 ESC 弹出了
-- "You won't be notified of any new messages after logging out. Log out?" 模态框，
-- 之后每一次点击都被这个模态框吃掉 —— 截图逐字节不变、vmoused 还报 ok，
-- 表现成"点击不生效"，实际是点在了灰幕上。排查花了两轮，所以这里写死禁 ESC。
-- 关搜索下拉框靠第 3 步的点击（点输入框/黑底本身就会收），不需要按键。
if not DRY then
  if logout_dialog_visible() then
    log("检测到 Log out 模态框（多半是之前误按 ESC），点 Cancel 关掉")
    click_cancel_logout()
    ffi.C.usleep(400000)
  end
end

-- 1. 搜索框：左上角一块，找 "Search"
local items = ocr_region(20, 20, 380, 50, "search")
local hit = find_text(items, "search")
if hit then
  set("search", hit.gx, hit.gy, "ocr")
  log("search      %d,%d  (ocr '%s')", hit.gx, hit.gy, hit.text)
else
  log("search      没 OCR 到，用默认 %d,%d", MAP.search[1], MAP.search[2])
end

-- 2. 置顶组状态（必须在搜索前量：搜索下拉框展开后列表首行会变成搜索结果）：不能靠 OCR 找 "pinned" —— 聊天记录里出现过 "hide pinned chats"
-- 这条测试消息，会被当成控件，坐标直接落到聊天气泡上。改成看列表首行：
-- 收起态首行是 "Official Accounts"，展开态首行是置顶的第一条会话。
local top_items = ocr_region(0, 90, 400, 70, "listtop")
local first_row = nil
if top_items then
  -- 取 y 最小的一条（OCR 顺序不保证，自己挑最上面的）
  for _, it in ipairs(top_items) do
    if not first_row or it.gy < first_row.gy then first_row = it end
  end
end
local pinned_open
if first_row then
  pinned_open = not find_text({ first_row }, "official accounts")
  log("列表首行 '%s' @ %d,%d -> 置顶组%s",
    first_row.text, first_row.gx, first_row.gy, pinned_open and "展开" or "已收起")
else
  log("列表首行没读到，置顶状态未知")
end

-- 置顶这一排控件只跟搜索框的相对位置有关，跟列表首行是谁无关：
-- 收起态顶部那行 "NN pinned chats" 实测 search+(30,47)（110,57 -> 140,104）。
-- 展开态底下那行 "Hide pinned chats" 在列表底部，y 随列表高度漂（实测 1302 与 1397
-- 都出现过），所以不写死，抓底部一条带从下往上找灰字行。
set("pin_title", MAP.search[1] + 30, MAP.search[2] + 47, "derived")
log("pin_title   %d,%d  (derived: search+(30,47))", MAP.pin_title[1], MAP.pin_title[2])

-- 落点扫描复用 wx-pin.lua：wx.lua 运行时用的是同一份实现。
-- 这里再抄一遍的话，改一边忘一边就又变成两套真值（以前吃过这个亏）。
-- 扫描区域固定 {20,1300,340,130}，所以抓图也照它抓。
local PIN = dofile(os.getenv("WX_PIN") or "/opt/desktop/bin/wx-pin.lua")

local function scan_pin_hide()
  local r = PIN.SCAN
  local p = string.format("%s-hidescan.ppm", OUT_PNG)
  if not shok(string.format("%s grim -t ppm -g '%d,%d %dx%d' %s",
       WAYLAND_ENV, r[1], r[2], r[3], r[4], shq(p))) then return nil end
  local f = io.open(p, "rb")
  if not f then return nil end
  local d = f:read("*a"); f:close()
  return PIN.find_hide(d, r)
end
local hx, hy = scan_pin_hide()
if hx then
  set("pin_hide", hx, hy, "scan")
  log("pin_hide    %d,%d  (scan: 底部灰字行)", hx, hy)
else
  log("pin_hide    底部没扫到灰字行，用默认 %d,%d", MAP.pin_hide[1], MAP.pin_hide[2])
end

-- 3. 点搜索框、清空、输入
if not DRY then
  click(MAP.search[1], MAP.search[2])
  ffi.C.usleep(150000)
  clear_box()
  ffi.C.usleep(80000)
  paste_text("File Transfer")
  ffi.C.usleep(600000)   -- 等候选列表出图

  -- 回读校验：搜索框里真的是 File Transfer 才继续，否则后面全是瞎猜坐标
  local box = ocr_region(20, 20, 280, 50, "searchbox")
  local in_box = find_text(box, "file transfer")
  if not in_box and not DRY then
    log("搜索框没吃进，重点一次搜索框再输")
    click(164, 54); ffi.C.usleep(200000)
    clear_box(); ffi.C.usleep(150000)
    paste_text("File Transfer")
    ffi.C.usleep(600000)
    box = ocr_region(20, 20, 280, 50, "searchbox")
    in_box = find_text(box, "file transfer")
  end
  if in_box then
    log("搜索框内容确认：'%s'", in_box.text)
  else
    log("搜索框没吃进 File Transfer（读到：%s），中止",
      box and #box > 0 and box[1].text or "空")
    os.exit(5)
  end
end

-- 4. 左侧列表首个 File Transfer = 搜索结果首行
local list_items = ocr_region(0, 90, 400, 260, "hit")
local fh = find_text(list_items, "file transfer")
if fh then
  set("first_hit", fh.gx, fh.gy, "ocr")
  log("first_hit   %d,%d  (ocr '%s')", fh.gx, fh.gy, fh.text)
else
  log("first_hit   没 OCR 到，用默认 %d,%d", MAP.first_hit[1], MAP.first_hit[2])
end

-- 5. 回车进会话（先 DOWN 让首条高亮，直接回车选不中）
local entered = false
if not DRY and not NO_ENTER then
  key("DOWN")
  ffi.C.usleep(120000)
  key("ENTER")
  ffi.C.usleep(700000)
  local top = ocr_region(300, 0, 900, 70, "title")
  local t = find_text(top, "file transfer")
  if t then
    entered = true
    log("会话标题确认 '%s' @ %d,%d", t.text, t.gx, t.gy)
  else
    log("会话标题没读到（可能没进会话）")
  end
end

-- 6. Send 按钮：右下角
local s_items = ocr_region(2380, 1340, 180, 100, "send")
local sh = find_text(s_items, "send")
if sh then
  set("send", sh.gx, sh.gy, "ocr")
  log("send        %d,%d  (ocr '%s')", sh.gx, sh.gy, sh.text)
else
  log("send        没 OCR 到，用默认 %d,%d", MAP.send[1], MAP.send[2])
end

-- 7. 输入框：与 Send 同一排、在左侧；取屏幕宽 45% 处更稳（输入框很宽）
if entered or SRC.send == "ocr" then
  set("input", SW * 0.45, MAP.send[2] - 6, "derived")
  log("input       %d,%d  (derived: send.y - 6, x=%.2f*W)", MAP.input[1], MAP.input[2], 0.45)
end

-- 留档：整屏图（人眼复核用）
shot(OUT_PNG .. "-full.png")

--------------------------------------------------------------------- 写 map

local stamp = os.date("%Y-%m-%dT%H:%M:%S")
local lines = {
  "-- wx-map.lua —— 由 wx-calib.lua 自动生成，勿手改",
  string.format("-- 生成时间：%s   屏幕：%dx%d", stamp, SW, SH),
  "-- 字段来源：ocr=该块 OCR 命中；derived=按结构推导；scan=底部像素扫描；default=兜底值（说明没校准上）",
  "return {",
  string.format("  w = %d, h = %d,", SW, SH),
  string.format("  generated = %q,", stamp),
}
for _, name in ipairs({ "search", "first_hit", "input", "send", "pin_title", "pin_hide" }) do
  local p = MAP[name]
  lines[#lines + 1] = string.format("  %-9s = { %d, %3d },  -- %s", name, p[1], p[2], SRC[name])
end
lines[#lines + 1] = "}"

local text = table.concat(lines, "\n") .. "\n"
if DRY then
  print(text)
else
  local f, err = io.open(MAP_OUT, "w")
  if not f then log("写不了 %s: %s", MAP_OUT, tostring(err)); os.exit(4) end
  f:write(text)
  f:close()
  log("已写 %s", MAP_OUT)
end

for _, n in ipairs({ "search", "first_hit", "input", "send", "pin_title", "pin_hide" }) do
  print(string.format("%-10s %5d %5d  %s", n, MAP[n][1], MAP[n][2], SRC[n]))
end

-- 直接退出：LuaJIT 析构 ffi 库时 onnxruntime 会崩（实测 segfault），
-- 进程已经没活干了，用 os.exit 绕过去，别让退出码看起来像失败。
os.exit(0)

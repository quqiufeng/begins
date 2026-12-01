-- wx-pin.lua —— 置顶组展开/收起：判据 + 落点，唯一一份实现
--
-- 为什么单独抽一个文件：这套判据原先在 wx.lua 和 wx-calib.lua 里各写了一遍，
-- 参数一样、注释一样，改一边忘一边就开始两套真值打架（这正是「点错了还报 ok」
-- 的老病根）。这里只放纯函数：调用方负责抓图，把 P6 数据 + 抓图区域传进来，
-- 本模块不碰 os.execute、不抓屏、不点鼠标。
--
-- 用法：
--   local pin = dofile("/opt/desktop/bin/wx-pin.lua")
--   local st, ratio = pin.state(ppm, pin.TOP)        -- "collapsed" / "expanded"
--   local hx, hy   = pin.find_hide(ppm, pin.SCAN)    -- "Hide pinned chats" 落点
--
-- 两条判据的成因（2026-12-01 在 2560x1440 上实测）：
--   收起态：列表首行是灰色的 "NN pinned chats"（彩色占比 0.0000）
--   展开态：列表首行是第一条置顶的彩色头像（彩色占比 0.0179）
-- 所以抓顶部那一小条，看彩色占比就够，不需要 OCR、不需要读文字。

local M = {}

local function parse(d)
  if type(d) ~= "string" then return nil end
  local w, h, off = d:match("^P6%s+(%d+)%s+(%d+)%s+%d+%s()")
  if not w then return nil end
  w, h, off = tonumber(w), tonumber(h), tonumber(off)
  if w <= 0 or h <= 0 or #d < off + w * h * 3 - 1 then return nil end
  return { d = d, w = w, h = h, off = off }
end

M.parse = parse

---------------------------------------------------------------- 展开 / 收起判据

-- 顶部那一条：收起=灰字，展开=彩色头像
M.TOP        = {  60,   90, 260,  30 }
M.COLOR_MAX  = 0.008     -- 彩色占比 <= 这个值算收起

-- 一块区域里「彩色像素」占比：max(R,G,B)-min(R,G,B) > 28 就算彩色。
-- 只用来判置顶组展开/收起，不参与任何「事情有没有做成」的确认（那是 WAL 的活）。
function M.color_ratio(d, region)
  local p = parse(d)
  if not p or not region then return nil end
  -- region 只用来核对尺寸，像素顺序跟区域无关
  local n = p.w * p.h
  local col, i = 0, p.off
  for _ = 1, n do
    local r, g, b = p.d:byte(i, i + 2)
    local mx = r > g and (r > b and r or b) or (g > b and g or b)
    local mn = r < g and (r < b and r or b) or (g < b and g or b)
    if mx - mn > 28 then col = col + 1 end
    i = i + 3
  end
  return col / n
end

function M.state(d, region)
  local r = M.color_ratio(d, region or M.TOP)
  if not r then return nil end
  return r <= M.COLOR_MAX and "collapsed" or "expanded", r
end

------------------------------------------------------------------ Hide 行落点

-- "Hide pinned chats" 的 y 不能写死：它贴着置顶列表的底部，
-- 22 条置顶时在 1415，18 条时在 1302，20 条时 1397 —— 列表一变它就跟着走。
-- 这一行只有灰色图标 + 灰字（没有彩色头像），所以扫 dark（max(R,G,B)<140）
-- 而不是彩色：底部那条带里，从下往上第一个 dark 明显抬头的横带就是它。
-- 实测 y=1300..1430 逐 10px：1330..1359 = 最后一条置顶(dark .09，但有彩色)，
-- 1410..1419 = Hide 行(dark .0665)，中间 1370..1389 是空白(dark 0)。
--
-- 为什么不写死坐标：2026-12-01 同一份会话集，这个 y 一次 1302 一次 1397
-- 一次 1415，写死就是碰运气，点空之后列表不动、脚本还以为自己点到了。
M.SCAN  = {  20, 1300, 340, 130 }
M.DARK  = 0.030
M.BAND  = 10

-- 返回 hx, hy（屏幕坐标）。region = {x, y, w, h}，ppm 必须是这块区域的抓图。
function M.find_hide(d, region)
  local p = parse(d)
  region = region or M.SCAN
  if not p then return nil end
  local w, h, off, band = p.w, p.h, p.off, M.BAND
  local step = math.floor(w / 2) * band   -- 每带宽只数奇数行，够用

  local function dark_at(y0)
    local dark = 0
    for y = y0, math.min(y0 + band, h) - 1 do
      local base = off + y * w * 3
      for x = 0, w - 1, 2 do
        local i = base + x * 3
        local r, g, b = p.d:byte(i, i + 2)
        local mx = r > g and (r > b and r or b) or (g > b and g or b)
        if mx < 140 then dark = dark + 1 end
      end
    end
    return dark / step
  end

  for y = h - band, 0, -band do
    if dark_at(y) >= M.DARK then
      return region[1] + math.floor(w / 2), region[2] + y + band / 2
    end
  end
  return nil
end

return M

-- 播放列表 OSD：坐标/字号按「视频帧」坐标系给（640x360 会被屏幕放大 4 倍）
local VW, VH = 640, 360
-- 仓耳今楷 02（W04 正文）——桌面同款；mpv 走 fontconfig，装了就认中文名
local FONT = os.getenv("MUSIC_OSD_FONT") or "TsangerJinKai02"
local function esc(s) return (s:gsub("\\","\\\\"):gsub("{","\\{"):gsub("}","\\}")) end

-- 左侧歌单：当前曲上下各若干首，一行一首
local ROWS    = tonumber(os.getenv("MUSIC_OSD_ROWS") or "") or 18
local ROW_H   = 13     -- 行距（帧坐标）
local LIST_Y  = 46     -- 首行 y
local NAME_MAX = 20    -- 每行最多几个字（按字符，不按字节）

-- 按 UTF-8 字符截断：中文一首歌名常 20+ 字，直接 sub() 会切碎多字节
local function cut(s, n)
  local out, c, i = {}, 0, 1
  while i <= #s and c < n do
    local b = s:byte(i)
    local len = (b >= 0xF0 and 4) or (b >= 0xE0 and 3) or (b >= 0xC0 and 2) or 1
    out[#out+1] = s:sub(i, i + len - 1); i = i + len; c = c + 1
  end
  if i <= #s then out[#out+1] = "…" end
  return table.concat(out)
end

local function name_of(t)
  t = t:gsub("^.-/mp3/", "")
  local ok, dec = pcall(function()
    return t:gsub("%%(%x%x)", function(h) return string.char(tonumber(h,16)) end)
  end)
  if ok then t = dec end
  t = (t:gsub("^.-/", ""))
  t = t:gsub("%.[Aa][Pp][Ee]$",""):gsub("%.[Ff][Ll][Aa][Cc]$","")
       :gsub("%.[Ww][Mm][Aa]$",""):gsub("%.[Mm][Pp]3$","")
       :gsub("%.[Mm]4[Aa]$",""):gsub("%.[Dd][Ff][Ff]$","")
  return t
end

-- 歌单缓存：430 首 × 每 0.5s 取一次 native 表太浪费，只在变化时刷新
local PL = {}
local function take_pl(v)
  if type(v) == "table" and #v > 0 then PL = v end
end
mp.observe_property("playlist", "native", function(_, v) take_pl(v) end)
mp.register_event("file-loaded", function()
  take_pl(mp.get_property_native("playlist"))
end)

-- 光标：上下键选歌，OK 播。nil = 跟随正在放的那首。
local SEL = nil
local function cur_pos() return mp.get_property_number("playlist-pos-1") or 0 end
local function cur_sel()
  local p = cur_pos()
  if not SEL then return p end
  local n = mp.get_property_number("playlist-count") or 0
  if n > 0 and SEL > n then SEL = n end
  if SEL < 1 then SEL = 1 end
  return SEL
end

local draw   -- 前向声明：clamp_sel 要重画

local function clamp_sel(d)
  local n = mp.get_property_number("playlist-count") or 0
  if n <= 0 then return end
  local s = cur_sel() + d
  if s < 1 then s = 1 end
  if s > n then s = n end
  SEL = s
  draw()
end

local function list_block(pos, sel)
  local n = #PL
  if n == 0 or pos < 1 then return "" end
  local start = pos - math.floor(ROWS / 2)
  if start < 1 then start = 1 end
  if start > n - ROWS + 1 then start = math.max(1, n - ROWS + 1) end
  local last = math.min(n, start + ROWS - 1)
  local out = {}
  for i = start, last do
    local nm = cut(name_of(PL[i].filename or ""), NAME_MAX)
    local y = LIST_Y + (i - start) * ROW_H
    local col, bold, mark
    if i == pos then
      col, bold, mark = "00FFFFFF", 1, "▶"
    elseif i == sel then
      col, bold, mark = "0000E5FF", 1, "▸"
    else
      col, bold, mark = "00A8A8A8", 0, "  "
    end
    out[#out+1] = string.format(
      "{\\fn%s\\an7\\pos(8,%d)\\fs10\\b%d\\c&H%s&\\bord1.2\\3c&H00000000&}%s %s{\\r}",
      FONT, y, bold, col, mark, esc(nm))
  end
  return table.concat(out, "\n")
end

draw = function()
  local pos   = cur_pos()
  local sel   = cur_sel()
  local cnt   = mp.get_property_number("playlist-count") or 0
  local title = name_of(mp.get_property("media-title") or "")
  local tp    = mp.get_property_number("time-pos")
  local dur   = mp.get_property_number("duration")
  local vol   = math.floor(mp.get_property_number("volume") or 0)
  local st    = mp.get_property("pause") == true and "暂停" or "播放"
  local clk   = os.date("%m-%d %H:%M:%S")
  local tstr  = ""
  if tp and dur then
    tstr = string.format("  %d:%02d/%d:%02d", math.floor(tp/60), math.floor(tp%60),
                          math.floor(dur/60), math.floor(dur%60))
  end
  -- 顶部标题只留前 18 字：左侧列表从 y=46 起，标题太长会压到列表上方观感
  local head = cut(title, 18)
  -- 光标不在当前曲时，第二行右侧提示 OK 会播第几首
  local pick = ""
  if sel ~= pos and sel > 0 then pick = string.format("   OK 播 %d/%d", sel, cnt) end
  local body = string.format(
    "{\\fn%s\\an7\\pos(10,7)\\fs13\\b1\\c&H00FFFFFF&\\bord1.2\\3c&H00000000&}%d/%d  %s{\\r}\n" ..
    "{\\fn%s\\an7\\pos(10,24)\\fs10\\c&H00D8FFFF&\\bord1.2\\3c&H00000000&}%s%s   音量 %d%%%s{\\r}\n" ..
    "{\\fn%s\\an9\\pos(630,7)\\fs10\\c&H00C8FFC8&\\bord1.2\\3c&H00000000&}%s{\\r}",
    FONT, pos, cnt, esc(head), FONT, st, tstr, vol, esc(pick), FONT, clk)
  local lst = list_block(pos, sel)
  mp.set_osd_ass(VW, VH, lst ~= "" and (body .. "\n" .. lst) or body)
end

-- 遥控（keybd apps/music.lua）→ {"command":["script-message","music-select","up|down|play"]}
mp.register_script_message("music-select", function(what)
  if what == "up" then clamp_sel(-1)
  elseif what == "down" then clamp_sel(1)
  elseif what == "play" then
    local sel = cur_sel()
    if sel > 0 and sel ~= cur_pos() then
      mp.set_property_number("playlist-pos", sel - 1)   -- file-loaded 会把 SEL 归位
    else
      mp.commandv("cycle", "pause")                     -- 光标就在当前曲：当播放/暂停
    end
  else draw() end
end)

mp.register_event("file-loaded", function()
  SEL = nil
  take_pl(mp.get_property_native("playlist"))
  draw()
end)
mp.register_event("playback-restart", draw)
mp.add_periodic_timer(0.5, draw)

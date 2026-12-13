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

--------------------------------------------------------------------------- 歌词
-- 数据源 lrclib.net（开源，无需 key）：带时间轴的优先，没有就退化成纯文本。
-- 拉取用 mpv 自己的 subprocess（不阻塞播放线程），结果落 /tmp/music-lyric/ 缓存。
-- 关掉：MUSIC_LYRIC=0；遥控 GREEN / SUBTITLE 键可现场开关。
-- mp.utils 在 0.40 里不是全局（mp.utils == nil），要走 require
local mu = require("mp.utils")
local LYRIC_ON = (os.getenv("MUSIC_LYRIC") or "1") ~= "0"
local LYRIC_CACHE = os.getenv("MUSIC_LYRIC_CACHE") or "/tmp/music-lyric"
local LY = { lines = {}, idx = 0, synced = false, track = nil, state = "idle" }

-- 缓存目录得自己建：io.open 写不存在目录只会返回 nil（不报错，歌词静默丢失）
os.execute("mkdir -p '" .. LYRIC_CACHE .. "' 2>/dev/null")

-- 标签大小写随容器走（这台多数字是 TITLE/ALBUM/ARTIST），metadata/by-key
-- 是精确匹配 → 一律自己遍历表、按小写比。
local function meta(key)
  local md = mp.get_property_native("metadata") -- get_property 对原生类型只给字符串
  if type(md) ~= "table" then return "" end
  local want = key:lower()
  for k, v in pairs(md) do
    if type(k) == "string" and k:lower() == want and type(v) == "string" and v ~= "" then
      return v
    end
  end
  return ""
end

local DEBUG = (os.getenv("MUSIC_OSD_DEBUG") or "") ~= ""
local function dbg(fmt, ...)
  if not DEBUG then return end
  local f = io.open("/tmp/plosd.log", "a")
  if not f then return end
  f:write(("[%s] "):format(os.date("%H:%M:%S")), (fmt):format(...), "\n")
  f:close()
end

local function urlesc(s)
  return (tostring(s):gsub("[^%w%-%._~ ]", function(c)
    return string.format("%%%02X", c:byte())
  end):gsub(" ", "+"))
end

-- djb2：曲名当 key 落缓存，避免同一首反复问网络
local function hash(s)
  local h = 5381
  for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
  return string.format("%08x", h)
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local d = f:read("*a")
  f:close()
  return d
end

local function write_file(path, data)
  local f = io.open(path, "wb")
  if not f then return end
  f:write(data)
  f:close()
end

local function http_get(url, cb, ua)
  mp.command_native_async({
    name = "subprocess",
    args = { "curl", "-sSL", "-m", "12", "-H",
      "User-Agent: " .. (ua or "pl-osd/1.0 (mpv)"), url },
    capture_stdout = true,
    capture_stderr = true,
    playback_only = false,
  }, function(ok, res, err)
    dbg("curl ok=%s status=%s out=%s err=%s", tostring(ok),
      tostring(type(res) == "table" and res.status),
      tostring(type(res) == "table" and res.stdout and #res.stdout),
      tostring(err))
    if ok and type(res) == "table" and res.status == 0 and res.stdout and #res.stdout > 0 then
      return cb(res.stdout)
    end
    cb(nil, (type(res) == "table" and res.stderr and res.stderr ~= "") and res.stderr or tostring(err))
  end)
end

-- [mm:ss.xx]歌词，一行可能挂多个时间戳；[ti:]/[ar:] 这类元信息自然落空
-- 前几秒的"作词/作曲/编曲…"制作信息不算歌词，白占三行屏。
-- 注意 Lua 模式没有 | 交替，只能逐词 find(plain)。
local CREDIT_WORDS = {
  "作词", "作曲", "编曲", "制作", "混音", "录音", "母带", "监制", "出品",
  "发行", "统筹", "吉他", "贝斯", "键盘", "弦乐", "和声", "配唱", "声乐",
  "打击乐", "音乐总监", "音响", "策划", "封面", "顾问", "指导",
}
local function is_credit(t, body)
  if t >= 8 then return false end
  for i = 1, #CREDIT_WORDS do
    if body:find(CREDIT_WORDS[i], 1, true) then return true end
  end
  return false
end

local function parse_lrc(txt)
  local out = {}
  for raw in txt:gmatch("[^\n]+") do
    local line = (raw:gsub("\r$", ""))
    local ts, rest = {}, line
    while true do
      local mm, ss, ff, tail = rest:match("^%s*%[(%d+):(%d+)%.(%d+)%](.*)$")
      if not mm then
        mm, ss, tail = rest:match("^%s*%[(%d+):(%d+)%](.*)$")
        ff = nil
      end
      if not mm then break end
      ts[#ts + 1] = tonumber(mm) * 60 + tonumber(ss) + (ff and tonumber("0." .. ff) or 0)
      rest = tail
    end
    local body = (rest:gsub("^%s+", ""):gsub("%s+$", ""))
    if #ts > 0 and body ~= "" then
      for _, t in ipairs(ts) do
        if not is_credit(t, body) then out[#out + 1] = { t = t, s = body } end
      end
    end
  end
  table.sort(out, function(a, b) return a.t < b.t end)
  return out
end

local function split_plain(txt)
  local out = {}
  for raw in txt:gmatch("[^\n]+") do
    local l = (raw:gsub("^%s+", ""):gsub("%s+$", ""))
    if l ~= "" then out[#out + 1] = { s = l } end
  end
  return out
end

local function set_lyric(synced, plain, why)
  if synced and synced ~= "" then
    LY.lines, LY.synced, LY.state = parse_lrc(synced), true, "ok"
  elseif plain and plain ~= "" then
    LY.lines, LY.synced, LY.state = split_plain(plain), false, "plain"
  else
    LY.lines, LY.synced, LY.state = {}, false, why or "none"
  end
  LY.idx = -1
  dbg("set_lyric state=%s lines=%d synced=%s", LY.state, #LY.lines, tostring(LY.synced))
  if draw then draw() end
end

-- lrclib 华语覆盖一般（实测 60 首命中 27）→ 再退网易云：search 拿 id 再取 lrc
local NET_UA = "Mozilla/5.0 (X11; Linux aarch64) AppleWebKit/537.36 Chrome/120 Safari/537.36"
local function netease(title, artist, dur, cb)
  local q = title .. (artist ~= "" and (" " .. artist) or "")
  http_get("https://music.163.com/api/search/get?s=" .. urlesc(q) .. "&type=1&limit=10",
    function(body)
      if not body then return cb(nil) end
      local ok, j = pcall(mu.parse_json, body)
      local songs = ok and type(j) == "table" and j.result and j.result.songs or nil
      if type(songs) ~= "table" or #songs == 0 then return cb(nil) end
      -- 同名多版本（现场/翻唱/纯音乐）→ 曲名越贴合、时长越接近、非现场版越优先
      local best, bests
      for _, it in ipairs(songs) do
        local sc = 0
        if it.name == title then sc = sc - 100
        elseif (it.name or ""):find(title, 1, true) then sc = sc - 40 end
        if dur and it.duration then
          sc = sc + math.abs(it.duration / 1000 - dur) * 2
        end
        local alb = (it.album or {}).name or ""
        local fn = (((alb .. (it.name or "")):find("现场", 1, true) or
                    (alb .. (it.name or "")):find("Live", 1, true) or
                    (alb .. (it.name or "")):find("live", 1, true)) and 300 or 0)
        sc = sc + fn
        if not bests or sc < bests then best, bests = it, sc end
      end
      local sid = best and best.id or songs[1].id
      dbg("netease pick: %s / %s / %.0fs", tostring(best and best.name),
        tostring(best and (best.album or {}).name), (best and best.duration or 0) / 1000)
      dbg("netease search: %s -> id=%s", q, tostring(sid))
      http_get("https://music.163.com/api/song/lyric?id=" .. tostring(sid) .. "&lv=1&kv=1&tv=-1",
        function(b2)
          if not b2 then return cb(nil) end
          local ok2, j2 = pcall(mu.parse_json, b2)
          local lrc = ok2 and type(j2) == "table" and type(j2.lrc) == "table" and j2.lrc.lyric or nil
          if type(lrc) ~= "string" or lrc == "" then return cb(nil) end
          cb({ trackName = title, artistName = artist, syncedLyrics = lrc,
               src = "netease", id = sid, album = best and (best.album or {}).name })
        end, NET_UA)
    end, NET_UA)
end

-- 命中缓存直接吃；否则先按 artist+title+duration 精确问，再退 /search
local function fetch_lyric(track)
  local path = LYRIC_CACHE .. "/" .. hash(track) .. ".json"
  local cached = read_file(path)
  if cached then
    local ok, j = pcall(mu.parse_json, cached)
    if ok and type(j) == "table" then
      return set_lyric(j.syncedLyrics, j.plainLyrics, "cached-none")
    end
  end
  if not track:match("%S") then return set_lyric(nil, nil, "no-title") end

  local artist, title, album = meta("artist"), meta("title"), meta("album")
  if title == "" then title = name_of(mp.get_property("media-title") or "") end
  local dur = mp.get_property_number("duration")
  if not dur then dur = mp.get_property_number("duration/full") end

  local base = "https://lrclib.net/api/"
  local url = base .. "get?track_name=" .. urlesc(title)
  if artist ~= "" then url = url .. "&artist_name=" .. urlesc(artist) end
  if album ~= "" then url = url .. "&album_name=" .. urlesc(album) end
  if dur then url = url .. ("&duration=%d"):format(math.floor(dur + 0.5)) end

  LY.state = "loading"
  dbg("get %s", url)
  http_get(url, function(body, err)
    if body then
      local ok, j = pcall(mu.parse_json, body)
      if ok and type(j) == "table" and (j.syncedLyrics or j.plainLyrics) then
        write_file(path, body)
        return set_lyric(j.syncedLyrics, j.plainLyrics)
      end
    end
    -- 401/404（同名多版本、时长对不上）→ 用标题搜一把，挑时长最接近的
    dbg("get miss: %s (%s)", title, tostring(err))
    local q = title .. (artist ~= "" and (" " .. artist) or "")
    http_get(base .. "search?q=" .. urlesc(q), function(body2)
      if not body2 then return set_lyric(nil, nil, "net:" .. tostring(err or "?")) end
      local ok, j = pcall(mu.parse_json, body2)
      if not ok or type(j) ~= "table" or #j == 0 then return netease(title, artist, dur, function(hit2)
        if not hit2 then return set_lyric(nil, nil, "no-match") end
        dbg("netease hit: %s", hit2.trackName)
        write_file(path, mu.format_json(hit2))
        set_lyric(hit2.syncedLyrics, nil)
      end) end
      local best, bestd
      for _, it in ipairs(j) do
        local d = (dur and it.duration) and math.abs(it.duration - dur) or 0
        local score = d - ((it.syncedLyrics and it.syncedLyrics ~= "") and 100 or 0)
        if not bestd or score < bestd then best, bestd = it, score end
      end
      if not best then return netease(title, artist, dur, function(hit3)
        if not hit3 then return set_lyric(nil, nil, "no-match") end
        dbg("netease hit: %s", hit3.trackName)
        write_file(path, mu.format_json(hit3))
        set_lyric(hit3.syncedLyrics, nil)
      end) end
      dbg("search hit: %s / %s", best.trackName or "?", best.artistName or "?")
      write_file(path, mu.format_json(best))
      set_lyric(best.syncedLyrics, best.plainLyrics)
    end)
  end)
end

local function lyric_index(tp)
  local n = #LY.lines
  if n == 0 then return 0 end
  if not LY.synced then
    local dur = mp.get_property_number("duration")
    if not dur or dur <= 0 or not tp then return math.min(n, 1) end
    local i = math.floor(tp / dur * n) + 1
    if i < 1 then i = 1 end
    if i > n then i = n end
    return i
  end
  local lo, hi, idx = 1, n, 0
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if LY.lines[mid].t <= tp + 0.20 then idx, lo = mid, mid + 1 else hi = mid - 1 end
  end
  return idx
end

-- 右侧区域：当前行亮黄加粗，上下各一行做上下文；纯文本歌词按进度比例滚动
local LYR_X = tonumber(os.getenv("MUSIC_OSD_LYRIC_X") or "") or 330
local LYRIC_MAX = 22

local function lyric_line(s, dy, fs, col, bold)
  return string.format(
    "{\\fn%s\\an5\\pos(%d,%d)\\fs%d\\b%d\\c&H%s&\\bord1.2\\3c&H00000000&}%s{\\r}",
    FONT, LYR_X, 176 + dy, fs, bold, col, esc(cut(s, LYRIC_MAX)))
end

local function lyric_block(tp)
  if not LYRIC_ON or #LY.lines == 0 then return "" end
  local i = lyric_index(tp or 0)
  local out = {}
  local function push(j, dy, fs, col, bold)
    local l = LY.lines[j]
    if l then out[#out + 1] = lyric_line(l.s, dy, fs, col, bold) end
  end
  if i <= 0 then
    push(1, 16, 11, "00C8C8C8", 0)
  else
    push(i - 1, 0, 10, "0090B0B0", 0)
    push(i, 16, 13, "0000E5FF", 1)
    push(i + 1, 32, 10, "0090B0B0", 0)
    if not LY.synced then push(i + 2, 46, 9, "00788080", 0) end
  end
  return table.concat(out, "\n")
end

--------------------------------------------------------------------------- 曲库选择
-- music.sh 起 mpv 时带 MUSIC_PICK=1（--idle=yes --force-window=yes，没歌单），
-- 说明还没定放哪个目录：先画一页两行选择，默认光标在「本地 music」。
-- 键位复用 keybd apps/music.lua 已经发的那三个 script-message：
--   UP/DOWN = music-select up/down    OK = music-select play
-- 选完自己跑生成器（mpv 的 subprocess，不阻塞、不用改 keybd），
-- 拿到歌单写 /tmp/music-pick.m3u 再 loadlist，然后回到正常播放界面。
local PICK_ON = (os.getenv("MUSIC_PICK") or "0") == "1"
local PICK = { idx = 1, done = not PICK_ON, busy = false, msg = nil, items = {} }
if PICK_ON then
  local function trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
  PICK.items = {
    { label = "本地 music", dir = trim(os.getenv("MUSIC_PICK_LOCAL")) },
    { label = "NAS 音乐目录", dir = trim(os.getenv("MUSIC_PICK_NAS")) },
  }
  if PICK.items[1].dir == "" then PICK.items[1].dir = "/root/music" end
end

local picker_block   -- 前向声明：draw 里要用，真正的实现放在 pick_choose 旁边

draw = function()
  if PICK_ON and not PICK.done then return mp.set_osd_ass(VW, VH, picker_block()) end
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
  local lyr = lyric_block(tp)
  if lst ~= "" then body = body .. "\n" .. lst end
  if lyr ~= "" then body = body .. "\n" .. lyr end
  -- 选完曲库的确认提示：自己画一行小字（mp.osd_message 是大号居中字，
  -- 会把频谱和标题压住，--osd-level=0 下也不受控），3 秒后自动消失。
  if PICK.notice and os.time() <= (PICK.notice_until or 0) then
    body = body .. "\n" .. string.format(
      "{\\fn%s\\an8\\pos(%d,40)\\fs9\\c&H00C8FFC8&\\bord1.2\\3c&H00000000&}%s{\\r}",
      FONT, VW / 2, esc(PICK.notice))
  end
  mp.set_osd_ass(VW, VH, body)
end

-- 选择页：两行大字（本地 / NAS），光标行亮黄，底部一句提示 + 正在扫盘时的状态
picker_block = function()
  local out = {}
  local function line(s, y, fs, col, bold)
    return string.format(
      "{\\fn%s\\an5\\pos(%d,%d)\\fs%d\\b%d\\c&H%s&\\bord1.4\\3c&H00000000&}%s{\\r}",
      FONT, VW / 2, y, fs, bold, col, esc(s))
  end
  out[#out + 1] = line("选择曲库", 110, 22, "00FFFFFF", 1)
  for i, it in ipairs(PICK.items) do
    local on = (i == PICK.idx)
    out[#out + 1] = line((on and "▸ " or "  ") .. it.label, 168 + (i - 1) * 30,
      16, on and "0000E5FF" or "00A8A8A8", on and 1 or 0)
  end
  -- 光标那项的真实目录：NAS 可能是 dav://… 长路径，截一段够认
  local d = PICK.items[PICK.idx].dir or ""
  if d == "" then d = "（没配置：设置页 → NAS → 音乐目录）" end
  out[#out + 1] = line(cut(d, 56), 236, 9, "00808080", 0)
  out[#out + 1] = line(PICK.msg or "上下键选择 · OK 播放 · 返回 退出", 262, 10,
    PICK.msg and "0040C0FF" or "0090B0B0", 0)
  return table.concat(out, "\n")
end

-- 选中 → 现扫目录（subprocess 不阻塞渲染）→ 写歌单 → loadlist 开播
local function pick_choose()
  if PICK.busy then return end
  local it = PICK.items[PICK.idx]
  local dir = it.dir or ""
  if dir == "" then
    PICK.msg = "NAS 音乐目录没配置：先去设置页填"
    return draw()
  end
  PICK.busy, PICK.msg = true, "正在扫 " .. it.label .. " …"
  draw()
  mp.command_native_async({
    name = "subprocess",
    args = {
      os.getenv("MUSIC_LUAJIT") or "/usr/local/bin/luajit",
      os.getenv("MUSIC_GEN") or "/opt/player/gen-music-playlist.lua", dir,
    },
    capture_stdout = true, capture_stderr = true, playback_only = false,
  }, function(ok, res, err)
    local out = (ok and type(res) == "table" and res.status == 0 and res.stdout) or ""
    local n = select(2, (out or ""):gsub("\n", "")) - 1   -- 首行是 #EXTM3U
    if n < 1 then
      PICK.busy, PICK.msg = false, "这个目录里没扫到歌（" .. tostring(it.label) .. "）"
      local tail = (type(res) == "table" and res.stderr or ""):gsub("%s+$", "")
      if DEBUG and tail ~= "" then dbg("pick fail: %s", tail) end
      return draw()
    end
    local path = os.getenv("MUSIC_PICK_M3U") or "/tmp/music-pick.m3u"
    local f = io.open(path, "wb")
    if not f then
      PICK.busy, PICK.msg = false, "歌单写不进去：" .. path
      return draw()
    end
    f:write(out)
    f:close()
    PICK.busy, PICK.done = false, true
    mp.commandv("loadlist", path)
    mp.commandv("playlist-shuffle")      -- mpv 0.35.1 有这个命令（--input-cmdlist 已验证）
    mp.set_property_number("playlist-pos", 0)
    PICK.notice = string.format("曲库：%s（%d 首）", it.label, n)
    PICK.notice_until = os.time() + 3
    draw()
  end)
end

-- 遥控（keybd apps/music.lua）→ {"command":["script-message","music-select","up|down|play"]}
mp.register_script_message("music-select", function(what)
  if PICK_ON and not PICK.done then
    if what == "up" and PICK.idx > 1 then PICK.idx = PICK.idx - 1
    elseif what == "down" and PICK.idx < #PICK.items then PICK.idx = PICK.idx + 1
    elseif what == "play" then return pick_choose() end
    PICK.msg = nil
    return draw()
  end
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
-- 切歌：清空上一首的歌词，按新曲的元数据重新拉（缓存命中就不碰网络）
mp.register_event("file-loaded", function()
  local t = mp.get_property("media-title") or "?"
  if t ~= LY.track then
    LY.track, LY.lines, LY.idx, LY.synced, LY.state = t, {}, -1, false, "idle"
    if LYRIC_ON then fetch_lyric(t) end
  end
end)

-- 歌词换行比整块重画频繁，单独一个 0.25s 的轻量检查：只有行号变了才重画
mp.add_periodic_timer(0.25, function()
  if not LYRIC_ON or #LY.lines == 0 then return end
  local i = lyric_index(mp.get_property_number("time-pos") or 0)
  if i ~= LY.idx then
    LY.idx = i
    draw()
  end
end)

-- 遥控开/关歌词（GREEN / SUBTITLE）
mp.register_script_message("music-lyric", function(what)
  if what == "off" then LYRIC_ON = false
  elseif what == "on" then LYRIC_ON = true
  else LYRIC_ON = not LYRIC_ON end
  if LYRIC_ON and #LY.lines == 0 and LY.state ~= "loading" then fetch_lyric(LY.track or "") end
  LY.idx = -1
  draw()
end)

mp.register_event("playback-restart", draw)
mp.add_periodic_timer(0.5, draw)

-- ---- 卡死看门狗：time-pos 连续 8 秒不前进就强制下一首（2026-11-30 加）----
-- 主因（频谱把 1440p 拉不动 → 帧队列堆到 2.4G）已在 music.sh 用 --scale=bilinear 修掉；
-- 这里兜坏文件/断流/NAS 卡顿：真停了就跳过去并记一行日志，不至于整晚钉在一首上。
local SKIP_LOG = os.getenv("MUSIC_SKIP_LOG") or "/tmp/music-skip.log"
local wd = { tp = nil, at = os.time() }
-- 换曲/往回拖都必须把基准清零：新曲 time-pos 从 0 重来，不清就会被当成「原地不动」
-- 而误跳下一首（2026-11-30 实测踩过：切到《花海》4 秒就被看门狗踢掉）。
mp.register_event("file-loaded", function() wd.tp, wd.at = nil, os.time() end)
mp.observe_property("time-pos", "number", function(_, tp)
  if tp and wd.tp and tp < wd.tp - 0.5 then wd.tp, wd.at = tp, os.time() end   -- 往回 seek
end)
mp.add_periodic_timer(2, function()
  local now = os.time()
  if mp.get_property_native("pause") or mp.get_property_native("idle-active") then
    wd.tp, wd.at = nil, now
    return
  end
  local tp = mp.get_property_number("time-pos")
  if not tp then wd.at = now; return end
  if wd.tp == nil or tp > wd.tp + 0.4 then
    wd.tp, wd.at = tp, now
    return
  end
  if now - wd.at >= 8 then
    local t = mp.get_property("media-title") or "?"
    local f = io.open(SKIP_LOG, "a")
    if f then f:write(os.date("%F %T"), "\t", t, "\tpos=", tostring(tp), "\n"); f:close() end
    mp.osd_message("卡住 8 秒，跳过：" .. t, 2)
    wd.tp, wd.at = nil, now
    mp.commandv("playlist-next", "force")
  end
end)

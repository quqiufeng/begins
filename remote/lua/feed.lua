-- feed.lua — 把 lite 的执行过程（会话 JSONL）读成增量事件，给 H5 遥控页轮询
--
-- 为什么读 JSONL 而不是加进程内钩子：
--   lite 自己每写一条消息就往 ~/.local/share/lite/sessions/<id>.jsonl 追加一行
--   （user / assistant(tool_calls) / tool 三种），运行中即时落盘。H5 只需要
--   「从某个字节位置往后读」，不用往 lite 进程里塞通道，也不要求 serve 在跑。
--
--   事件形状（前端只认这几种）：
--     {t="user",  m=文本}                     用户下达的指令
--     {t="call",  id=..., name=..., arg=...}  正在执行的一步（此时还没有结果）
--     {t="ret",   id=..., ok=bool, m=文本}    该步结果（前端按 id 对回上面的 call）
--     {t="say",   m=文本}                     助手的正式回答
--     {t="done"}                              一轮回答结束
--
--   推理过程（模型的「思考」）不在会话 JSONL 里：lite 的 assistant 记录只有 content，
--   推理轮的 content 是空串。lite（lua/tui/loop.lua）另开一份 <id>.think.jsonl
--   tee 出来，每行 {t="r",s=片段} / {t="end"} / {t="turn",n=轮次}。这里同套偏移读，
--   拼成 {t="think", m=文本} 和 {t="think_end"} 两种事件。
--
--   偏移由客户端带回来（file + off），服务端只在 off 越界（文件被换/截断）时归零，
--   所以重复轮询幂等，不会重复推同一段。

local cjson = require "cjson.safe"

local M = {}

M.DIR = os.getenv("LITE_SESSIONS") or "/root/.local/share/lite/sessions"

-- 单次最多吐多少字节 / 多少条：一条 bash 结果可能几十 KB，不能整段灌给手机
local MAX_BYTES = 256 * 1024
local MAX_EVENTS = 200
local MAX_TEXT = 1500
local MAX_SAY = 6000      -- 助手正文单独放宽：1500 字对回答太短，手机上直接少半截

local function sh(line)
    local p = io.popen(line .. " 2>/dev/null")
    if not p then return "" end
    local out = p:read("*a") or ""
    p:close()
    return out
end

-- 最新会话文件（lite 重启会新建一个，所以每轮都要重新看）。
-- 轮询是 1s 一次，`ls` 会 fork 一个 shell：缓存 8s，只有值过期或文件消失才真去扫。
local newest_cache = { file = nil, t = 0 }
function M.newest(force)
    local now = os.time()
    local alive = newest_cache.file
        and io.open(M.DIR .. "/" .. newest_cache.file, "rb")
    if alive and not force and now - newest_cache.t < 8 then
        alive:close()
        return newest_cache.file
    end
    if alive then alive:close() end
    -- 注意：<id>.think.jsonl 也是 *.jsonl，而且动笔更勤（每个 token 都在追加），
    -- 直接取 ls -t 第一条会选中它。它不是会话（行里没有 role），读出来是零事件，
    -- 前端就永远空白 —— 必须显式排除。
    local out = sh("ls -t " .. M.DIR .. "/*.jsonl 2>/dev/null | grep -v '\\.think\\.jsonl$' | head -1")
    local p = out:match("([^%s]+)%.jsonl")
    if not p then return nil end
    newest_cache.file = (p:match("([^/]+)$") or p) .. ".jsonl"
    newest_cache.t = now
    return newest_cache.file
end

-- 源数据里就有坏字节：lite 把工具输出写进会话 JSONL 时会按字节硬截，
-- 半截汉字留在行里；cjson 不校验，原样编出去 → 前端 fetch().json() 直接抛错、
-- 整条事件流卡死。所以出口统一过一遍「只留合法 UTF-8 序列」。
local function utf8fix(s)
    if not s:find("[\128-\255]") then return s end
    local out, i, len = {}, 1, #s
    while i <= len do
        local c = s:byte(i)
        local n = (c < 0x80 and 1) or (c >= 0xC2 and c <= 0xDF and 2)
            or (c >= 0xE0 and c <= 0xEF and 3) or (c >= 0xF0 and c <= 0xF4 and 4) or 0
        local ok = n > 0 and (i + n - 1 <= len)
        if ok and n > 1 then
            for k = i + 1, i + n - 1 do
                local b = s:byte(k)
                if not b or b < 0x80 or b > 0xBF then ok = false; break end
            end
        end
        if ok then
            out[#out + 1] = s:sub(i, i + n - 1); i = i + n
        else
            out[#out + 1] = "?"; i = i + 1        -- 孤立续字节/截断序列：一个问号带过
        end
    end
    return table.concat(out)
end
M.utf8fix = utf8fix

-- 按 UTF-8 边界截断，别把一个汉字劈开（cjson 编码半截字节会污染整个应答）
local function clip(s, n)
    s = utf8fix(tostring(s or ""))
    if n <= 0 or #s <= n then return s end
    local cut = n
    while cut > 0 do
        local b = s:byte(cut + 1)
        if not b or b < 0x80 or b >= 0xC0 then break end
        cut = cut - 1
    end
    return s:sub(1, cut) .. " …"
end

-- 一步工具调用的「一行摘要」：手机上只看这个，点开才看完整输出
local ARGKEY = {
    bash = "command", shell = "command", exec = "command",
    read = "path", write = "path", edit = "path",
    search = "query", web = "url", fetch = "url", lens = "query", cgrep = "pattern",
}
local ORDER = { "command", "path", "file", "query", "url", "pattern", "text", "name", "action", "title" }

-- 空 Lua 表会被 cjson 编成 `{}`，前端 `.forEach` 拿到对象直接抛 TypeError，
-- 后面的状态机就整段跳过。所以事件列表一律规整成「真数组」：空就给 []。
local EMPTY = cjson.empty_array or setmetatable({}, { __jsontype = "array" })
local function as_arr(t)
    if type(t) == "table" and #t > 0 then return t end
    return EMPTY
end
M.as_arr = as_arr

local function one(v)
    if type(v) == "table" then
        local parts = {}
        for _, x in ipairs(v) do parts[#parts + 1] = tostring(x) end
        v = table.concat(parts, " ")
    end
    return (tostring(v):gsub("%s+", " "))
end

local function argsum(name, raw)
    local a = type(raw) == "string" and cjson.decode(raw) or raw
    if type(a) ~= "table" then return clip(tostring(raw or ""), 120) end
    local v = a[ARGKEY[name] or ""]
    if v == nil then
        for _, k in ipairs(ORDER) do
            if a[k] ~= nil then v = a[k]; break end
        end
    end
    if v == nil then return "" end
    return clip(one(v), 140)
end

-- tool 结果是不是失败：lite 自己的错误文本就那几种开头
local function bad(s)
    s = tostring(s or "")
    return (s:find("^错误") or s:find("^失败") or s:find("^error")
        or s:find("^Error") or s:find("^denied") or s:find("^approval")) ~= nil
end

-- 一行 JSONL → 0..n 个事件
local function conv(line)
    local m = cjson.decode(line)
    if type(m) ~= "table" then return nil end
    local role = m.role
    local out = {}
    if role == "user" then
        local c = tostring(m.content or "")
        -- lite 内部会把 voice/插件调用也记成 user 消息，形状是 {"tool":...}
        if c ~= "" and c:sub(1, 1) ~= "{" then
            out[1] = { t = "user", m = clip(c, MAX_TEXT) }
        end
    elseif role == "assistant" then
        local c = tostring(m.content or "")
        if c ~= "" then
            out[#out + 1] = { t = "say", m = clip(c, MAX_SAY) }
        end
        local calls = m.tool_calls
        if type(calls) == "table" then
            for _, c2 in ipairs(calls) do
                local fn = c2["function"] or {}
                out[#out + 1] = {
                    t = "call", id = tostring(c2.id or ""),
                    name = tostring(fn.name or "?"),
                    arg = argsum(tostring(fn.name or ""), fn.arguments),
                }
            end
        elseif c ~= "" then
            out[#out + 1] = { t = "done" }
        end
    elseif role == "tool" then
        local c = tostring(m.content or "")
        out[1] = { t = "ret", id = tostring(m.tool_call_id or ""),
                   ok = not bad(c), m = clip(c, MAX_TEXT) }
    end
    if #out == 0 then return nil end
    return out
end

-- 读增量：返回 {file, off, size, more, events}；出错返回 nil, err
function M.read(file, off)
    local path = M.DIR .. "/" .. file
    local f = io.open(path, "rb")
    if not f then return nil, "打不开 " .. path end
    local size = f:seek("end") or 0
    if off > size then off = 0 end            -- 文件被换/截断，从头再来
    f:seek("set", off)
    local want = math.min(size - off, MAX_BYTES)
    local data = (want > 0) and f:read(want) or ""
    f:close()
    data = data or ""

    -- 只消费到最后一个完整行；半行留给下一次（lite 正在写的时候必然有半行）
    local cut = data:match(".*()\n") or 0
    local events = {}
    -- 游标必须跟着「真正投递出去的行」走。以前一律推进到 cut，
    -- 撞上 MAX_EVENTS 就 break 了，剩下的行被跳过、off 却已经越过去 ——
    -- 事件永久丢失（手机上表现为「我的回复不出现」）。
    local consumed = 0
    if cut > 0 then
        local i = 0
        while true do
            local nl = data:find("\n", i + 1, true)
            if not nl or nl > cut then break end
            local line = data:sub(i + 1, nl - 1)
            local ev = conv(line)
            if ev then
                for _, e in ipairs(ev) do
                    events[#events + 1] = e
                end
            end
            i = nl
            consumed = nl               -- 只认「读完整行」的位置
            if #events >= MAX_EVENTS then break end
        end
    end
    local noff = off + consumed
    return { file = file, off = noff, size = size,
             more = (noff < size), events = events }
end

-- 推理过程增量：file 给会话名（xxx.jsonl），读同目录的 xxx.think.jsonl。
-- 和会话共用「按字节偏移往后读」的模型：off 越界（轮换/新会话）就归零重读。
local THINK_BYTES = 64 * 1024
local THINK_TEXT = 4000

function M.think_path(file)
    if not file or file == "" then return nil end
    local base = file:gsub("%.jsonl$", "")
    return M.DIR .. "/" .. base .. ".think.jsonl"
end

-- 返回 {file, off, size, events}：events 是 {t="think",m=...} / {t="think_end"}
function M.read_think(file, off)
    local path = M.think_path(file)
    if not path then return nil end
    local f = io.open(path, "rb")
    if not f then return { file = file, off = 0, size = 0, events = {} } end
    local size = f:seek("end") or 0
    if off > size then off = 0 end
    f:seek("set", off)
    local want = math.min(size - off, THINK_BYTES)
    local data = (want > 0) and f:read(want) or ""
    f:close()
    data = data or ""
    local cut = data:match(".*()\n") or 0
    local events, buf, n, dirty = {}, {}, 0, false
    local function flush()
        if n == 0 then return end
        events[#events + 1] = { t = "think", m = clip(table.concat(buf), THINK_TEXT) }
        buf, n, dirty = {}, 0, true
    end
    if cut > 0 then
        for line in data:sub(1, cut):gmatch("[^\n]+") do
            local m = cjson.decode(line)
            if type(m) == "table" then
                if m.t == "r" then
                    local piece = tostring(m.s or "")
                    n = n + #piece
                    if n > THINK_TEXT then flush() end
                    if piece ~= "" then buf[#buf + 1] = piece end
                elseif m.t == "end" or m.t == "turn" then
                    flush()
                    -- 段落空着（轮次开头/纯正文轮）就别推一个空块，前端会多出一行
                    if dirty then
                        events[#events + 1] = { t = "think_end" }
                        dirty = false
                    end
                end
            end
        end
    end
    flush()
    return { file = file, off = off + cut, size = size, events = events }
end

-- 当前最新会话的「末尾位置」，/api/send 用它当游标：只推这条指令之后的事件
function M.cursor()
    local file = M.newest()
    if not file then return { file = "", off = 0 } end
    local f = io.open(M.DIR .. "/" .. file, "rb")
    if not f then return { file = "", off = 0 } end
    local off = f:seek("end") or 0
    f:close()
    return { file = file, off = off }
end

-- /api/feed?file=&off=：给了不合法名字就自动落到最新文件（从 0 开始）
function M.api(reply_fn)
    local q = ngx.req.get_uri_args()
    local file = tostring(q.file or "")
    local off = tonumber(q.off) or 0
    -- 会话名只认 <id>.jsonl；<id>.think.jsonl 是思考 tee，绝不能当会话读
    if not file:match("^[%w%-_]+%.jsonl$") or file:match("%.think%.jsonl$") then
        file, off = M.newest(), 0
        if not file then
            return reply_fn({ ok = true, file = "", off = 0, events = EMPTY, t_events = EMPTY })
        end
    end
    local newest = M.newest()
    local r, err = M.read(file, off)
    if not r then
        -- 文件没了（会话被清理）：下一轮让前端换最新文件
        return reply_fn({ ok = true, file = "", off = 0, events = EMPTY,
                          t_events = EMPTY, error = err })
    end
    r.ok = true
    r.newest = newest
    -- 思考流：自带偏移（t_off），和会话事件互不影响；文件不存在就返回空
    local t_off = tonumber(q.t_off)
    if t_off == nil then
        -- 第一次读：不想把整份历史思考重播一遍，从末尾开始（前端要看「现在在想什么」）
        local tp = M.think_path(file)
        local tf = tp and io.open(tp, "rb")
        if tf then t_off = tf:seek("end") or 0; tf:close() end
    end
    local tr = M.read_think(file, t_off)
    if tr then
        r.t_off = tr.off
        r.t_size = tr.size
        r.t_events = tr.events
    end
    -- 不光是「没有新事件」这一种情况：more=false 的空批次同样会走到这里
    r.events = as_arr(r.events)
    r.t_events = as_arr(r.t_events)
    return reply_fn(r)
end

return M

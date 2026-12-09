-- remote/lua/bridge.lua — 控制面统一桥（OpenResty / ngx_lua）
--
-- 盒子上的「一切」本来就是几个 Unix socket + 一行 JSON 协议：
--   /tmp/desktop-automation.sock  桌面：ping/list/state/brief/digest/click/key/call
--   /tmp/keybd.sock               键闸门：state/apps/key/focus/learn/reload/rescan
--   /tmp/m.sock                   mpv JSON IPC（音乐：播放/选歌/OSD/截图）
--   /tmp/native-reader-automation.sock   阅读器：page/click/state/…
--   /tmp/play.sock                播放器（play.sh）语义动作
--
-- 这个文件只做两件事：
--   1) 把上面这些口子登记成一张表（BACKENDS），外部新增 app 就是「加一行」；
--   2) 提供统一的调用/聚合函数，HTTP 层（api.lua）只负责翻译路径和 body。
--
--   local bridge = require "bridge"
--   local r, err = bridge.call("desktop", {cmd="click", id="nav.right"})
--   local r, err = bridge.mpv({ {cmd="get_property", name="time-pos"} })
--   local snap  = bridge.snapshot()          -- 所有 backend 的存活 + 焦点 + 在播什么
--
-- 权限：进程内的 CAPS（desktop/core/automation.lua）才是最终裁决，这里只做
-- 「明显越权提前挡掉」的第二道闸（caps 字段），不新增任何能力面。

local cjson = require "cjson.safe"

local M = {}

local DEFAULT_TIMEOUT = 900
local SNAP_TIMEOUT = 900
local MPV_TIMEOUT = 1200

-- ---------------------------------------------------------------- 注册表
--
-- 加新 app 的姿势（例：相册 photo）：
--   M.register("photo", {
--       sock  = "/tmp/photo-automation.sock",  -- 它自己 listen 的口
--       proto = "line",                        -- line | mpv
--       desc  = "相册：list/state/click/call",
--       cmds  = { "list", "state", "click", "call" },
--       caps  = { click = { "^nav%.[a-z]+$", "^select%." } },
--   })
-- 然后 HTTP 立刻可用：POST /api/photo  {"cmd":"state"} / POST /api/photo/click {"id":"nav.ok"}

local BACKENDS = {}
local ORDER = {}

local function def(name, t)
    t.name = name
    t.proto = t.proto or "line"
    BACKENDS[name] = t
    ORDER[#ORDER + 1] = name
    return t
end

-- 进程内白名单再挡一层：键名 / 点击 id / call fn
local function name_match(s, p)
    if s == p then return true end
    if p:find("[%%%^%$%*%+%?%[%(]") then return s:match(p) ~= nil end
    return s:match((p:gsub("%.", "%%."))) ~= nil
end

local function any_match(list, s)
    if not list or #list == 0 then return true end
    for i = 1, #list do
        if name_match(s, list[i]) then return true end
    end
    return false
end

-- ------------------------------------------------ 跨 backend 统一闸（最外层）
--
-- 同一个动作走不同 backend 不能一松一紧：desktop/key 会挡 POWER，keybd/key
-- 却直接放行等于白挡。所以「全局禁发」放在这里，属于任何 backend 之前。
-- 想放开就改策略文件 /opt/remote/conf/bridge.policy，然后 reload openresty：
--   allow_keys = POWER,SLEEP      # 只放开这几个
--   deny_keys  = POWER,SLEEP      # 换掉默认的禁发集合
-- 特意不用热加载：策略只在模块加载时读一次，reload 重载 worker 才生效。
-- （环境变量 BRIDGE_ALLOW_KEYS 仍认，但那是 master 环境，改它要 restart 才认）
local POLICY_FILE = os.getenv("BRIDGE_POLICY") or "/opt/remote/conf/bridge.policy"
local DENY_KEYS = { POWER = true, SLEEP = true, QUIT = true, EXIT = true, RESET = true }
local DENY_CALLS = { "^app%.quit$", "^app%.shutdown$", "^app%.reboot$" }
local DENY_CLICKS = { "^nav%.quit$", "^view%.quit$", "^app%.quit$" }

local function split_list(s)
    local out = {}
    for w in tostring(s or ""):gmatch("[^,;%s]+") do out[w:upper()] = true end
    return out
end

local function read_policy(path)
    local f = io.open(path, "r")
    if not f then return {} end
    local kv = {}
    for line in f:lines() do
        line = line:gsub("#.*$", "")
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k then kv[k:lower()] = v end
    end
    f:close()
    return kv
end

local POLICY = read_policy(POLICY_FILE)
local ALLOW_KEYS = split_list(POLICY.allow_keys or os.getenv("BRIDGE_ALLOW_KEYS"))
if POLICY.deny_keys then
    DENY_KEYS = split_list(POLICY.deny_keys)
end

local function global_deny(cmd, req)
    cmd = tostring(cmd or "")
    if cmd == "key" then
        local n = tostring(req.name or ""):upper()
        if n ~= "" and DENY_KEYS[n] and not ALLOW_KEYS[n] then return "key " .. n end
    elseif cmd == "call" then
        local fn = tostring(req.fn or "")
        for i = 1, #DENY_CALLS do if name_match(fn, DENY_CALLS[i]) then return "call " .. fn end end
    elseif cmd == "click" then
        local id = tostring(req.id or "")
        for i = 1, #DENY_CLICKS do if name_match(id, DENY_CLICKS[i]) then return "click " .. id end end
    end
    return nil
end

function M.register(name, t)
    BACKENDS[name] = nil
    for i = #ORDER, 1, -1 do
        if ORDER[i] == name then table.remove(ORDER, i) end
    end
    return def(name, t)
end

function M.get(name)
    return BACKENDS[tostring(name or "")]
end

-- 给外部发现的清单：有哪些 backend、能发什么命令、在线与否
function M.list(opts)
    local want_probe = opts and opts.probe
    local out = {}
    for _, name in ipairs(ORDER) do
        local b = BACKENDS[name]
        local alive = M.alive(name)
        local row = {
            name = name,
            proto = b.proto,
            desc = b.desc,
            sock = b.sock,
            online = alive,
            cmds = b.cmds or {},
        }
        if want_probe and alive then
            local r, err = M.call(name, { cmd = "list" }, { timeout = SNAP_TIMEOUT })
            if r then row.actions = r end
            if err then row.error = err end
        end
        out[#out + 1] = row
    end
    return out
end

-- ---------------------------------------------------------------- socket

local function sock_path(b)
    -- 支持 %d 之类的模板（例如按 pid 命名），也允许环境变量覆盖
    local p = b.sock
    local env = b.env and os.getenv(b.env)
    if env and env ~= "" then p = env end
    return (p:gsub("%%d", tostring(b.pid or "")))
end

local function connect(path, timeout)
    local s = ngx.socket.tcp()
    s:settimeout(timeout or DEFAULT_TIMEOUT)
    local ok, err = s:connect("unix:" .. path)
    if not ok then
        return nil, "connect: " .. tostring(err)
    end
    return s
end

-- 一行 JSON → 一行 JSON（keybd / desktop-automation / reader / play 都是这个协议）
local function line_call(path, tbl, timeout)
    local s, err = connect(path, timeout)
    if not s then return nil, err end
    local body = cjson.encode(tbl) or "{}"
    local ok, serr = s:send(body .. "\n")
    if not ok then
        s:close()
        return nil, "send: " .. tostring(serr)
    end
    -- 两种服务端行为都得认，不能只用 receive("*a") 读 EOF：
    --   desktop-automation  应答不带换行，但**回完就 close** → EOF 才是句号
    --   reader-automation   应答带 "\n"，但**连接复用不关**（rdctl 长连接）
    -- 用 "*a" 对 reader 必等到超时（曾经 8080 的 /api/reader 全 503 就是这个）。
    -- 按行收：带换行的立刻返回；不带换行的会在 EOF 时以 nil,"closed",partial
    -- 的形式把已收字节交出来 —— 两种都拿得到，且都不必等满超时。
    local line, rerr, partial = s:receive("*l")
    s:close()
    if not line then
        if partial and partial ~= "" then
            line = partial
        else
            return nil, "recv: " .. tostring(rerr or "closed")
        end
    end
    if line == "" then return nil, "recv: empty" end
    line = line:match("^%s*(.-)%s*$")
    local ok2, v = pcall(cjson.decode, line)
    if not ok2 or type(v) ~= "table" then
        return nil, "bad json: " .. line:sub(1, 200)
    end
    return v
end

-- mpv 只认 {"command":["set_property","volume",60], "request_id":n} 这种数组形式；
-- 这里让人写得短：{cmd="set_property", name="volume", value=60}
--              →   {"command":["set_property","volume",60]}
-- 也接受 script-message：{cmd="script-message", args={"music-select","play"}}
-- 和已经写好的原生形式：{command={...}}（原样透传）
local function mpv_build(c)
    if type(c) ~= "table" then return nil end
    if c.command then return c end
    local name = c.cmd
    if type(name) ~= "string" then return nil end
    local arr = { name }
    local a = c.args
    if type(a) == "table" then
        for i = 1, #a do arr[#arr + 1] = a[i] end
    elseif a ~= nil then
        arr[#arr + 1] = a
    end
    if c.name ~= nil then arr[#arr + 1] = c.name end
    if c.value ~= nil then arr[#arr + 1] = c.value end
    local out = {}
    for k, v in pairs(c) do
        if k ~= "cmd" and k ~= "name" and k ~= "value" and k ~= "args" then out[k] = v end
    end
    out.command = arr
    return out
end

-- mpv JSON IPC：一次连接发 N 条命令，按 request_id 收齐
-- （mpv 会同时推事件行，没有 request_id 的一律丢掉）
local function mpv_call(path, cmds, timeout)
    local s, err = connect(path, timeout)
    if not s then return nil, err end
    local want, got = {}, {}
    for i, c in ipairs(cmds) do
        local msg = mpv_build(c)
        if not msg then
            s:close()
            return nil, "mpv: bad command #" .. i, 400
        end
        msg.request_id = i
        want[i] = true
        local ok, serr = s:send((cjson.encode(msg) or "{}") .. "\n")
        if not ok then
            s:close()
            return nil, "send: " .. tostring(serr)
        end
    end
    local left = #cmds
    local deadline = ngx.now() + (timeout or MPV_TIMEOUT) / 1000
    while left > 0 do
        if ngx.now() > deadline then
            s:close()
            return nil, "timeout waiting mpv reply (" .. left .. " left)"
        end
        local line, rerr = s:receive("*l")
        if not line then
            s:close()
            return nil, "recv: " .. tostring(rerr or "closed")
        end
        local ok, v = pcall(cjson.decode, line)
        if ok and type(v) == "table" and v.request_id and want[v.request_id] and not got[v.request_id] then
            got[v.request_id] = v
            left = left - 1
        end
    end
    s:close()
    for i = 1, #cmds do
        if got[i] == nil then got[i] = { error = "missing" } end
    end
    return got
end

-- ---------------------------------------------------------------- 能力闸

local function check_caps(b, req)
    local cmd = tostring(req.cmd or "")
    local g = global_deny(cmd, req)     -- 全局闸先过，任何 backend 都躲不开
    if g then return false, g end
    local caps = b.caps
    if not caps then return true end
    if caps.cmds and not caps.cmds[cmd] then
        return false, cmd
    end
    if cmd == "click" and caps.click and not any_match(caps.click, tostring(req.id or "")) then
        return false, "click " .. tostring(req.id)
    end
    if cmd == "key" and caps.keys and not caps.keys[tostring(req.name or ""):upper()] then
        return false, "key " .. tostring(req.name)
    end
    if cmd == "call" and caps.calls and not any_match(caps.calls, tostring(req.fn or "")) then
        return false, "call " .. tostring(req.fn)
    end
    return true
end

-- ---------------------------------------------------------------- 对外调用

function M.alive(name)
    local b = BACKENDS[tostring(name or "")]
    if not b then return false end
    local s = connect(sock_path(b), SNAP_TIMEOUT)
    if not s then return false end
    s:close()
    return true
end

-- 统一入口：M.call("desktop", {cmd="click", id="nav.ok"})
function M.call(name, req, opts)
    local b = BACKENDS[tostring(name or "")]
    if not b then return nil, "unknown backend: " .. tostring(name), 404 end
    req = req or {}
    local ok, deny = check_caps(b, req)
    if not ok then
        return nil, "capability denied: " .. tostring(deny), 403
    end
    local path = sock_path(b)
    local timeout = (opts and opts.timeout) or b.timeout or DEFAULT_TIMEOUT

    if b.proto == "mpv" then
        -- mpv 口：body 里给 cmd（string）或 cmds（数组），外加可选 args
        local cmds = req.cmds
        if not cmds then
            local c = req.cmd
            if type(c) == "table" then
                cmds = { c }
            elseif type(c) == "string" then
                local one = { cmd = c }
                for k, v in pairs(req.args or req) do
                    if k ~= "cmd" and k ~= "cmds" and k ~= "args" then one[k] = v end
                end
                for k, v in pairs(req.args or {}) do one[k] = v end
                cmds = { one }
            else
                return nil, "mpv: need cmd or cmds", 400
            end
        end
        local r, err = mpv_call(path, cmds, timeout)
        if not r then return nil, err, 503 end
        return r
    end

    local r, err = line_call(path, req, timeout)
    if not r then
        return nil, err, 503
    end
    return r
end

-- mpv 便捷口：bridge.mpv{{cmd="set_property",name="volume",value=60}}
function M.mpv(cmds, opts)
    local b = BACKENDS.mpv
    if not b then return nil, "mpv backend not registered", 404 end
    return mpv_call(sock_path(b), cmds, (opts and opts.timeout) or MPV_TIMEOUT)
end

-- ---------------------------------------------------------------- 聚合快照
--
-- 给 agent 一个「我现在看的是哪一屏、在放什么、遥控焦点在哪」的定版，
-- 不用逐口去问，也不用靠截图猜。

function M.snapshot()
    local snap = {
        ok = true,
        ts = os.time(),
        backends = {},
    }

    -- mpv 没有 state 命令：单独拿一撮 get_property 摊平成 now_playing
    do
        local row = { online = false }
        local props = { "media-title", "playlist-pos", "playlist-count", "pause",
                        "time-pos", "duration", "volume", "idle-active" }
        if M.alive("mpv") then
            local cmds = {}
            for i, p in ipairs(props) do
                cmds[i] = { cmd = "get_property", name = p }
            end
            local r, err = M.mpv(cmds, { timeout = SNAP_TIMEOUT })
            if r then
                local np, raw = {}, {}
                for i, p in ipairs(props) do
                    local v = r[i] and r[i].data
                    raw[p] = v
                    np[(p:gsub("%-", "_"))] = v
                end
                np.raw = raw
                row.online = true
                snap.now_playing = np
            else
                row.error = err
            end
        else
            row.error = "offline"
        end
        snap.backends.mpv = row
    end

    for _, name in ipairs(ORDER) do
        if name ~= "mpv" then
            local row = { online = false }
            local r, err = M.call(name, { cmd = "state" }, { timeout = SNAP_TIMEOUT })
            if r then
                row.online = true
                row.state = r
                if name == "keybd" then
                    snap.focus = r.focus
                    snap.learn = r.learn
                    snap.keybd = r
                end
            else
                row.error = err
            end
            snap.backends[name] = row
        end
    end

    return snap
end

-- ---------------------------------------------------------------- 内置 backend
--
-- 下面这几条就是「现有 app」。新 app 落地后在这里补一行，HTTP 立刻通。

def("desktop", {
    sock = "/tmp/desktop-automation.sock",
    env = "DESKTOP_SOCK",
    proto = "line",
    desc = "桌面/启动器：ping list state brief digest click key call(app.capture/app.goto/…)",
    cmds = { "ping", "list", "state", "brief", "digest", "click", "key", "call" },
    caps = {
        cmds = { ping = true, list = true, state = true, brief = true, digest = true,
                 click = true, key = true, call = true },
        click = { "^nav%.[a-z]+$", "^select%.", "^open%." },
        keys = { LEFT = true, RIGHT = true, UP = true, DOWN = true, OK = true,
                 ENTER = true, BACK = true, MENU = true, HOME = true, INFO = true },
        calls = { "^app%.capture$", "^app%.goto$", "^app%.rescan$", "^app%.size$", "^app%.key$" },
    },
})

def("keybd", {
    sock = "/tmp/keybd.sock",
    env = "KEYBD_SOCK",
    proto = "line",
    desc = "遥控键闸门：state apps key focus learn reload rescan（与真遥控等价）",
    cmds = { "state", "apps", "key", "focus", "reload", "rescan" },
    caps = {
        cmds = { state = true, apps = true, key = true, focus = true,
                 reload = true, rescan = true },
    },
})

def("mpv", {
    sock = "/tmp/m.sock",
    proto = "mpv",
    desc = "音乐播放器 JSON IPC：set_property/get_property playlist-pos pause volume script-message music-select/music-lyric",
    cmds = { "get_property", "set_property", "script-message", "playlist-next", "playlist-prev",
             "seek", "cycle", "loadfile", "screenshot" },
})

def("reader", {
    sock = "/tmp/native-reader-automation.sock",
    env = "READER_AUTOMATION_SOCK",
    proto = "line",
    desc = "阅读器：state/page/click/call",
    cmds = { "ping", "state", "page", "click", "call", "list" },
})

def("hello", {
    sock = "/tmp/hello-automation.sock",
    env = "HELLO_SOCK",
    proto = "line",
    desc = "hello 直出样板：ping list state click key call(app.capture/app.redraw/app.quit)",
    cmds = { "ping", "list", "state", "click", "key", "call" },
    caps = {
        cmds = { ping = true, list = true, state = true, click = true, key = true, call = true },
        click = { "^hello%.", "^nav%." },
        keys = { OK = true, ENTER = true, BACK = true, ESC = true, ["1"] = true },
        calls = { "^app%.capture$", "^app%.redraw$", "^app%.quit$" },
    },
})

def("game", {
    sock = "/tmp/game-automation.sock",
    env = "GAME_SOCK",
    proto = "line",
    desc = "小游戏直出：ping list state click key call(app.capture/app.redraw/app.quit)",
    cmds = { "ping", "list", "state", "click", "key", "call" },
    caps = {
        cmds = { ping = true, list = true, state = true, click = true, key = true, call = true },
        click = { "^game%.", "^nav%." },
        keys = { OK = true, ENTER = true, BACK = true, ESC = true, LEFT = true, RIGHT = true, ["1"] = true },
        calls = { "^app%.capture$", "^app%.redraw$", "^app%.quit$", "^game%." },
    },
})

def("tetris", {
    sock = "/tmp/tetris-automation.sock",
    env = "TETRIS_SOCK",
    proto = "line",
    desc = "俄罗斯方块直出：ping list state click key call(tetris.*/app.capture)",
    cmds = { "ping", "list", "state", "click", "key", "call" },
    caps = {
        cmds = { ping = true, list = true, state = true, click = true, key = true, call = true },
        click = { "^tetris%.", "^nav%." },
        keys = { OK = true, ENTER = true, BACK = true, ESC = true, LEFT = true, RIGHT = true,
                 UP = true, DOWN = true, MENU = true, ["1"] = true },
        calls = { "^app%.capture$", "^app%.quit$", "^tetris%." },
    },
})

def("player", {
    sock = "/tmp/play.sock",
    env = "PLAY_SOCK",
    proto = "line",
    desc = "视频播放器（play.sh）：state/pause/resume/seek",
    cmds = { "ping", "state", "pause", "resume", "seek" },
})

M.BACKENDS = BACKENDS
M.ORDER = ORDER

return M

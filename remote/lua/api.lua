-- remote/lua/api.lua — 盒子控制面 HTTP 口（OpenResty / ngx_lua）
--
--   GET  /api/box                    全盒子快照：各 backend 在线状态 + 遥控焦点 + 在播什么
--   GET  /api/backends               后端清单（含每个能发哪些命令）
--   POST /api/<backend>              body = {"cmd":"…", …}
--   POST /api/<backend>/<cmd>        body = 该命令的参数（可为空）
--   GET  /api/<backend>/<read-only>  state/list/ping/brief/digest/apps，参数走 query
--
--   curl -s localhost:8080/api/box
--   curl -s -X POST localhost:8080/api/keybd/key -d '{"name":"RIGHT"}'
--   curl -s -X POST localhost:8080/api/desktop -d '{"cmd":"click","id":"select.音乐"}'
--   curl -s -X POST localhost:8080/api/desktop/call -d '{"fn":"app.capture","args":{"path":"/tmp/a.png"}}'
--   curl -s -X POST localhost:8080/api/mpv -d '{"cmds":[{"cmd":"set_property","name":"volume","value":60}]}'
--
-- 授权：/opt/remote/conf/bridge.token（不存在则不校验，只够本机用）；
-- 从盒子外面来必须带 Authorization: Bearer <token> 或 ?token=<token>。
-- 协议/白名单在 bridge.lua；这里只管翻译和收口，不新增能力面。

local cjson = require "cjson.safe"
local bridge = require "bridge"

local VERSION = "0.1.0"
local MAX_BODY = 32768
local TOKEN_FILE = os.getenv("BRIDGE_TOKEN_FILE") or "/opt/remote/conf/bridge.token"
local READONLY = { ping = true, list = true, state = true, brief = true,
                   digest = true, apps = true }

-- ---------------------------------------------------------------- 工具

local function json(status, obj)
    ngx.status = status
    ngx.header["Content-Type"] = "application/json; charset=utf-8"
    ngx.header["Cache-Control"] = "no-store"
    ngx.print(cjson.encode(obj))
    return ngx.exit(status)
end

local function fail(status, message, code)
    return json(status, { ok = false, error = { message = message, code = code } })
end

local function read_token()
    local f = io.open(TOKEN_FILE, "r")
    if not f then return nil end
    local t = f:read("*l")
    f:close()
    t = (t or ""):gsub("%s+$", "")
    if t == "" then return nil end
    return t
end

local function authorized()
    local want = read_token()
    if not want then return true end          -- 没装 token：本机调试模式
    local given = ngx.var.http_authorization
    if given then
        given = given:match("^[Bb]earer%s+(.+)$") or given
    end
    given = given or ngx.var.arg_token or ngx.req.get_headers()["X-Bridge-Token"]
    if given == want then return true end
    -- 回环豁免：盒子自己（agent / lite / 脚本）免 token
    local remote = ngx.var.remote_addr or ""
    if remote == "127.0.0.1" or remote == "::1" or remote == "unix:" then return true end
    return false
end

-- 客户端可能发 JSON，也可能什么体都没有（参数全在 query / 路径上）
local function body()
    ngx.req.read_body()
    local raw = ngx.req.get_body_data() or ""
    if #raw > MAX_BODY then return nil, #raw end
    if raw == "" then return {}, 0 end
    local ok, v = pcall(cjson.decode, raw)
    if ok and type(v) == "table" then return v, #raw end
    -- 表单（-d 'name=RIGHT'）
    local out = {}
    for k, val in raw:gmatch("([%w_%-%.]+)=([^&]*)") do
        val = val:gsub("+", " "):gsub("%%(%x%x)", function(h)
            return string.char(tonumber(h, 16))
        end)
        out[k] = val
    end
    if next(out) == nil then return nil, #raw end
    return out, #raw
end

local function merge(dst, src)
    for k, v in pairs(src or {}) do
        if dst[k] == nil then dst[k] = v end
    end
    return dst
end

local function merge_all(dst, src)
    for k, v in pairs(src or {}) do dst[k] = v end
    return dst
end

-- 数字/布尔字符串化的修正（curl 表单里都是字符串）
local function coerce(v)
    if type(v) ~= "string" then return v end
    if v == "true" then return true end
    if v == "false" then return false end
    local n = tonumber(v)
    if n then return n end
    return v
end

-- ---------------------------------------------------------------- 路由

local uri = ngx.var.uri or "/"
local method = ngx.req.get_method()

if uri == "/api/health" then
    return json(200, { ok = true, version = VERSION, bridge = true })
end

if not authorized() then
    return fail(401, "需要 token：Authorization: Bearer <token> 或 ?token=", "unauthorized")
end

if uri == "/api/box" then    -- 注意：/api/state 归 setup.lua（配置页），别抢
    local snap = bridge.snapshot()
    snap.version = VERSION
    return json(200, snap)
end

if uri == "/api/backends" then
    local probe = ngx.var.arg_probe == "1"
    return json(200, { ok = true, version = VERSION, backends = bridge.list({ probe = probe }) })
end

-- /api/<backend>[/<cmd>]
local backend, cmd = uri:match("^/api/([%w_%-]+)/?([%w_%-%.]*)$")
if not backend then
    return fail(404, "no such endpoint: " .. uri, "not_found")
end

local def = bridge.get(backend)
if not def then
    local names = table.concat(bridge.ORDER, ", ")
    return fail(404, "unknown backend: " .. backend .. "（有：" .. names .. "）", "unknown_backend")
end

if cmd == "" then cmd = nil end

local f, size = body()
if not f then
    return fail(413, "body too large (" .. tostring(size) .. ")", "too_large")
end

local req
if def.proto == "mpv" then
    if cmd then
        -- /api/mpv/<cmd>：把参数当成该命令的字段
        req = { cmd = cmd }
        merge(req, ngx.req.get_uri_args())
        merge_all(req, f)
    else
        req = f
    end
else
    if cmd then
        req = { cmd = cmd }
        for k, v in pairs(ngx.req.get_uri_args()) do req[k] = coerce(v) end
        for k, v in pairs(f) do req[k] = coerce(v) end
    else
        req = {}
        for k, v in pairs(ngx.req.get_uri_args()) do req[k] = coerce(v) end
        for k, v in pairs(f) do req[k] = coerce(v) end
        if not req.cmd then
            return fail(400, "缺 cmd：POST /api/" .. backend .. ' {"cmd":"state"}', "no_cmd")
        end
    end
end

if method == "GET" then
    local c = type(req) == "table" and req.cmd or nil
    if not c or not READONLY[c] then
        return fail(405, "GET 只允许只读命令：" .. tostring(c), "readonly_only")
    end
end
if method ~= "GET" and method ~= "POST" then
    return fail(405, "use GET/POST", "method_not_allowed")
end

local result, err, status = bridge.call(backend, req, { timeout = def.timeout })
if not result then
    return fail(status or 502, tostring(err), status == 403 and "denied" or "backend_error")
end

return json(200, { ok = true, backend = backend, result = result })

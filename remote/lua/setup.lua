-- 8080 配置页（OpenResty 版），替代原来 lite-setup.service 起的 `lite setup`。
--
--   GET  /            自包含 HTML5 表单（页面文件 www/setup.html，含 @@XX@@ 占位）
--   GET  /api/state   {ok,configured,masked,model,host,hostname,version}
--   POST /api/key     {"key":"sk-…","model":"…"} 校验+验活+写盘（.env 0600）
--   POST /api/models  {"key":"sk-…"} → 现取 DeepSeek /models
--   GET  /api/health  {ok,version}
--
-- 出站 HTTPS 走 nginx 自己的 location /_ds/（site 里定义），不用 lua-resty-http：
-- 盒子只有 openresty 裸包，没有第三方 lua 模块；capture 够用且证书校验由 nginx 做。

local cjson = require("cjson")
local ffi = require("ffi")

ffi.cdef[[
int chmod(const char *path, unsigned int mode);
int mkdir(const char *path, unsigned int mode);
]]

local M = {}

local VERSION = "0.1.0"
local MAX_BODY = 8192
local PAGE_FILE = "/opt/remote/www/setup.html"
local BASE_URL = os.getenv("DEEPSEEK_BASE_URL") or "https://api.deepseek.com"
local TIMEOUT_MS = 15000

-- ---------------------------------------------------------------- .env 读写

local function env_path()
    return os.getenv("LITE_ENV_PATH") or "/root/.config/lite/.env"
end

local function parse_dotenv(text)
    local out = {}
    for line in (tostring(text or "") .. "\n"):gmatch("([^\n]*)\n") do
        line = line:gsub("\r$", ""):gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and line:sub(1, 1) ~= "#" then
            local k, v = line:match("^([%w_]+)%s*=%s*(.*)$")
            if k then out[k] = (v:gsub("^(['\"])(.-)%1$", "%2")) end
        end
    end
    return out
end

local function read_all(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text
end

local function read_env_value(name)
    local v = parse_dotenv(read_all(env_path()))[name]
    if v and v ~= "" then return v end
    return nil
end

local function read_key()
    return read_env_value("DEEPSEEK_API_KEY")
end

-- 只露头尾：给「已配置」的反馈，但不把 key 明文写进 HTML/日志。
local function mask(key)
    key = tostring(key or "")
    if #key <= 10 then return string.rep("•", #key) end
    return key:sub(1, 6) .. string.rep("•", math.min(#key - 10, 8)) .. key:sub(-4)
end

-- 合并写：保留 .env 里别的行（顺序不动），同名键就地替换，新键追加尾部。
-- 先写 .tmp 再 rename，0600 —— 中途断电不会留半截 key。
local function write_kv(kv, order)
    local path = env_path()
    local dir = path:match("^(.*)/[^/]+$")
    if dir and dir ~= "" then ffi.C.mkdir(dir, 0x1C0) end -- 0700

    local lines, seen = {}, {}
    local text = read_all(path)
    if text then
        for line in (text .. "\n"):gmatch("([^\n]*)\n") do
            local k = line:match("^%s*([%w_]+)%s*=")
            if k and kv[k] ~= nil and not seen[k] then
                lines[#lines + 1] = k .. "=" .. tostring(kv[k])
                seen[k] = true
            elseif k and kv[k] == nil then
                lines[#lines + 1] = line
                seen[k] = true
            else
                lines[#lines + 1] = line
            end
        end
    end
    for _, k in ipairs(order or {}) do
        if kv[k] ~= nil and not seen[k] then
            lines[#lines + 1] = k .. "=" .. tostring(kv[k])
            seen[k] = true
        end
    end
    for k, v in pairs(kv) do
        if not seen[k] then lines[#lines + 1] = k .. "=" .. tostring(v) end
    end

    local tmp = path .. ".tmp"
    local out, err = io.open(tmp, "w")
    if not out then return false, "write " .. tmp .. ": " .. tostring(err) end
    out:write(table.concat(lines, "\n"), "\n")
    out:close()
    ffi.C.chmod(tmp, 0x180) -- 0600
    local ok, rerr = os.rename(tmp, path)
    if not ok then
        os.remove(tmp)
        return false, "rename " .. tmp .. " -> " .. path .. ": " .. tostring(rerr)
    end
    return true
end

-- ---------------------------------------------------------------- key 校验

local function validate_key(key)
    key = tostring(key or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if key == "" then return nil, "请填写 API Key" end
    if #key < 16 then return nil, "Key 太短（应形如 sk-…）" end
    if #key > 200 then return nil, "Key 太长（>200 字符）" end
    if not key:match("^[%w%-%_%.]+$") then return nil, "Key 含非法字符（只允许字母数字 - _ .）" end
    if key:sub(1, 3) ~= "sk-" then return nil, "DeepSeek 的 Key 以 sk- 开头" end
    return key
end

-- 打 DeepSeek：走 nginx 的 /_ds/（见 remote/conf/site-setup.conf）。
local function ds_get(path, key)
    ngx.req.set_header("X-Ds-Auth", "Bearer " .. key)
    local res = ngx.location.capture("/_ds" .. path)
    ngx.req.clear_header("X-Ds-Auth")
    if not res then return nil, "上游不可达（nginx 子请求失败）" end
    if res.status == 0 then return nil, "上游不可达（无响应）" end
    if res.status == 502 or res.status == 504 then
        return nil, "网络不通（HTTP " .. tostring(res.status) .. "）"
    end
    return res.status, res.body or ""
end

-- 返回 ok, info|err；info = {balance=…, currency=…, available=…}
local function verify_key(key)
    local code, body = ds_get("/user/balance", key)
    if not code then return false, body end
    if code == 401 then return false, "Key 无效（HTTP 401）" end
    if code == 403 then return false, "Key 被禁用（HTTP 403）" end
    if code ~= 200 then
        return false, "验活失败（HTTP " .. tostring(code) .. "）" .. tostring(body):sub(1, 120)
    end
    local ok, obj = pcall(cjson.decode, body)
    if not ok or type(obj) ~= "table" then return true, { available = true } end
    local info = { available = obj.is_available ~= false }
    local b = type(obj.balance_infos) == "table" and obj.balance_infos[1] or nil
    if type(b) == "table" then
        info.balance = tostring(b.total_balance or "?")
        info.currency = tostring(b.currency or "")
    end
    return true, info
end

local function list_models(key)
    local code, body = ds_get("/models", key)
    if not code then return false, body end
    if code == 401 then return false, "Key 无效（HTTP 401）" end
    if code == 403 then return false, "Key 被禁用（HTTP 403）" end
    if code ~= 200 then
        return false, "取模型列表失败（HTTP " .. tostring(code) .. "）" .. tostring(body):sub(1, 120)
    end
    local ok, obj = pcall(cjson.decode, body)
    if not ok or type(obj) ~= "table" or type(obj.data) ~= "table" then
        return false, "模型列表格式不认识"
    end
    local list = {}
    for _, m in ipairs(obj.data) do
        if type(m) == "table" and type(m.id) == "string" and m.id ~= "" then
            list[#list + 1] = {
                id = m.id,
                name = type(m.name) == "string" and m.name or nil,
                ctx = tonumber(m.context_window) or nil,
                out_max = tonumber(m.max_output_tokens) or nil,
            }
        end
    end
    if #list == 0 then return false, "模型列表为空" end
    return true, list
end

-- ---------------------------------------------------------------- 页面

local function html_escape(s)
    return (tostring(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
        :gsub('"', "&quot;"))
end

local function hostname()
    local s = read_all("/etc/hostname")
    if s and s:match("%S") then return (s:gsub("%s+$", "")) end
    return "lite"
end

local function host_port()
    return (ngx.var.host or "lite") .. ":" .. tostring(ngx.var.server_port)
end

local function render_page()
    local tpl = read_all(PAGE_FILE)
    if not tpl then
        ngx.status = 500
        ngx.say("setup.html missing: " .. PAGE_FILE)
        return ngx.exit(500)
    end
    local key = read_key()
    local values = {
        ["@@HOST@@"] = html_escape(host_port()),
        ["@@VERSION@@"] = VERSION,
        ["@@HOSTNAME@@"] = html_escape(hostname()),
        ["@@BADGE_CLASS@@"] = key and "on" or "off",
        ["@@BADGE@@"] = key and "已配置" or "未配置",
        ["@@MODEL@@"] = html_escape(read_env_value("DEEPSEEK_MODEL") or ""),
    }
    for token, value in pairs(values) do
        tpl = tpl:gsub(token, function() return value end)
    end
    ngx.header["Content-Type"] = "text/html; charset=utf-8"
    ngx.header["X-Content-Type-Options"] = "nosniff"
    ngx.header["Cache-Control"] = "no-store"
    ngx.print(tpl)
end

-- ---------------------------------------------------------------- 路由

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

local function decode_form(body)
    local out = {}
    for k, v in tostring(body or ""):gmatch("([%w_%-%.]+)=([^&]*)") do
        v = v:gsub("+", " "):gsub("%%(%x%x)", function(h)
            return string.char(tonumber(h, 16))
        end)
        out[k] = v
    end
    return out
end

-- 客户端可能发 JSON 也可能发表单；两种都认。
local function body_fields()
    ngx.req.read_body()
    local body = ngx.req.get_body_data() or ""
    if #body > MAX_BODY then return nil, #body end
    local ok, obj = pcall(cjson.decode, body)
    if ok and type(obj) == "table" then return obj, #body end
    return decode_form(body), #body
end

local function handle_state()
    local key = read_key()
    return json(200, {
        ok = true,
        configured = key ~= nil,
        masked = key and mask(key) or nil,
        model = read_env_value("DEEPSEEK_MODEL"),
        host = host_port(),
        url = "http://" .. host_port(),
        version = VERSION,
        hostname = hostname(),
    })
end

local function handle_key()
    if ngx.req.get_method() ~= "POST" then return fail(405, "use POST", "method_not_allowed") end
    local f, size = body_fields()
    if not f then return fail(413, "body too large (" .. size .. ")", "too_large") end
    local k, verr = validate_key(f.key)
    if not k then return fail(400, verr, "bad_key") end

    local vok, detail = verify_key(k)
    if not vok then return fail(400, detail, "invalid_key") end
    local info = detail or {}

    local kv = { DEEPSEEK_API_KEY = k }
    local order = { "DEEPSEEK_API_KEY" }
    local model = f.model
    if type(model) == "string" and model ~= "" and model:match("^[%w%-_%.]+$") then
        kv.DEEPSEEK_MODEL = model
        order[#order + 1] = "DEEPSEEK_MODEL"
    end
    local wok, werr = write_kv(kv, order)
    if not wok then return fail(500, "写配置失败：" .. tostring(werr), "write_failed") end
    return json(200, {
        ok = true,
        path = env_path(),
        masked = mask(k),
        balance = info.balance,
        currency = info.currency,
        available = info.available,
    })
end

local function handle_models()
    if ngx.req.get_method() ~= "POST" then return fail(405, "use POST", "method_not_allowed") end
    local f, size = body_fields()
    if not f then return fail(413, "body too large (" .. size .. ")", "too_large") end
    local k, verr = validate_key(f.key)
    if not k then return fail(400, verr, "bad_key") end
    local mok, list = list_models(k)
    if not mok then return fail(400, list, "models_failed") end
    return json(200, { ok = true, models = list })
end

-- nginx 的 content handler 入口（conf/site-setup.conf 里 content_by_lua_file 指过来）
local uri = ngx.var.uri

if uri == "/api/state" then
    return handle_state()
elseif uri == "/api/key" then
    return handle_key()
elseif uri == "/api/models" then
    return handle_models()
elseif uri == "/api/health" or uri == "/health" then
    return json(200, { ok = true, version = VERSION })
elseif uri == "/" or uri == "/index.html" or uri == "/index.htm" then
    return render_page()
end

return fail(404, "no such page: " .. tostring(uri), "not_found")

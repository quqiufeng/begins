-- 8080 配置页（OpenResty 版），替代原来 lite-setup.service 起的 `lite setup`。
--
--   GET  /            自包含 HTML5 表单（页面文件 www/setup.html，含 @@XX@@ 占位）
--   GET  /api/state   {ok,configured,masked,model,host,hostname,version}
--   POST /api/key     {"key":"sk-…","model":"…"} 校验+验活+写盘（.env 0600）
--   POST /api/models  {"key":"sk-…"} → 现取 DeepSeek /models
--   GET  /api/nas     {ok,url,user,base,pass_set}   现读 .env（密码不回显）
--   POST /api/nas     {"url","user","pass","base"}  PROPFIND 探活+写盘（密码留空=不改）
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

-- 单一真相：盒上 /root/.env（= /opt/desktop/.env 软链）。desktop/config.lua、
-- music/play 的 WEBDAV_*、lite 自己的 ~/.env 都读它；NAS 的账号密码也只有落
-- 在这一个文件里才同时被这三方看见。LITE_ENV_PATH 只是给测试留的覆盖口。
local function env_path()
    return os.getenv("LITE_ENV_PATH") or "/root/.env"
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

-- 写回 .env 时给值加引号：这份文件会被 music.sh 用 `. /opt/desktop/.env` 直接
-- shell source，裸值里的 $ 会被 shell 展开（WEBDAV_PASS 里的 $$Wuyou… 一 source
-- 就变成「PID + Wuyou…」，密码当场废掉）。所以只含安全字符才裸写，其余一律单引号。
local function env_render(v)
    v = tostring(v)
    if v == "" then return "" end
    if v:match("^[%w@%%_%.%+%-:/=,]+$") then return v end
    return "'" .. v:gsub("'", "'\\''") .. "'"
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
                lines[#lines + 1] = k .. "=" .. env_render(kv[k])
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
            lines[#lines + 1] = k .. "=" .. env_render(kv[k])
            seen[k] = true
        end
    end
    for k, v in pairs(kv) do
        if not seen[k] then lines[#lines + 1] = k .. "=" .. env_render(v) end
    end
    -- 原文件末尾那个换行会被 gmatch 拆成一个空元素，留着就每次保存多一行空行。
    while #lines > 0 and lines[#lines]:match("^%s*$") do
        lines[#lines] = nil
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

-- ---------------------------------------------------------------- NAS 配置

-- 读回现有的 NAS 四件套（密码只报"有没有"，不回显）
local function handle_nas_state()
    return json(200, {
        ok = true,
        url = read_env_value("WEBDAV_URL") or "",
        user = read_env_value("WEBDAV_USER") or "",
        base = read_env_value("WEBDAV_MOVIES") or "",
        pass_set = read_env_value("WEBDAV_PASS") ~= nil,
    })
end

-- curl 配置文件的引号转义：curl 只认 \\ 和 \" 这两种
local function cfg_quote(s)
    return '"' .. tostring(s or ""):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

-- 用 io.popen 起一次 curl 做 PROPFIND 探活。凭据不进程命令行（ps 里看不到），
-- 走 -K 配置文件（0600、用完删）。返回 http_code 或 nil,err。
--   401/403 → 账号密码错；0/超时/连不上 → 网络问题；207/200 → 通。
local function nas_probe(url, user, pass, base)
    local root = tostring(url or ""):gsub("/+$", "")
    local path = tostring(base or "")
    if path ~= "" and path:sub(1, 1) ~= "/" then path = "/" .. path end
    local target = root .. path

    local tmp = os.tmpname()
    local f = io.open(tmp, "w")
    if not f then return nil, "无法写临时文件" end
    f:write(
        "url = ", cfg_quote(target), "\n",
        "user = ", cfg_quote(tostring(user or "") .. ":" .. tostring(pass or "")), "\n",
        'request = "PROPFIND"\n',
        'header = "Depth: 0"\n',
        "silent\n", "show-error\n",
        'output = "/dev/null"\n',
        'write-out = "%{http_code}"\n',
        "max-time = 6\n",
        "connect-timeout = 4\n"
    )
    f:close()
    ffi.C.chmod(tmp, 0x180) -- 0600

    local p = io.popen("curl -K '" .. tmp .. "' 2>&1")
    local out = p and p:read("*a") or ""
    if p then p:close() end
    os.remove(tmp)

    local code = tonumber((out or ""):match("(%d%d%d)%s*$"))
    if code then return code, out end
    return nil, (tostring(out or ""):gsub("%s+$", ""):sub(1, 200))
end

local function handle_nas_save()
    local f, size = body_fields()
    if not f then return fail(413, "body too large (" .. size .. ")", "too_large") end

    local url = tostring(f.url or ""):gsub("%s+$", ""):gsub("^%s+", "")
    if not url:match("^https?://[^/]+") then
        return fail(400, "WebDAV 地址要形如 http://192.168.1.53:5005", "bad_url")
    end
    local user = tostring(f.user or "")
    local pass = tostring(f.pass or "")
    local base = tostring(f.base or "")

    -- 密码留空 = 不改，沿用 .env 里已存的
    local keep_pass = (pass == "")
    if keep_pass then pass = read_env_value("WEBDAV_PASS") or "" end
    if user == "" then return fail(400, "请填写手机号", "bad_user") end
    -- NAS 的账号就是手机号（11 位）；老用户/别的 NAS 可能用邮箱登录，也放过。
    if not (user:match("^1%d%d%d%d%d%d%d%d%d%d$") or user:find("@", 1, true)) then
        return fail(400, "手机号要 11 位数字，或填邮箱账号", "bad_user")
    end
    if pass == "" then return fail(400, "请填写密码", "bad_pass") end

    local code, detail = nas_probe(url, user, pass, base)
    if not code then
        return fail(400, "连不上 NAS：" .. tostring(detail or "超时"), "unreachable")
    end
    if code == 401 or code == 403 then
        return fail(400, "帐号密码错误，请在设置页面修改", "bad_auth")
    end
    if code ~= 207 and code ~= 200 and code ~= 301 and code ~= 302 then
        return fail(400, ("NAS 返回 HTTP %d，检查地址/目录是否正确"):format(code), "bad_status")
    end

    local kv = {
        WEBDAV_URL = url,
        WEBDAV_USER = user,
        WEBDAV_PASS = pass,
    }
    if base ~= "" then kv.WEBDAV_MOVIES = base end
    local ok, err = write_kv(kv, { "WEBDAV_URL", "WEBDAV_USER", "WEBDAV_PASS", "WEBDAV_MOVIES" })
    if not ok then return fail(500, "写配置失败：" .. tostring(err), "write_failed") end

    return json(200, { ok = true, path = env_path(), code = code })
end

local function handle_nas()
    local method = ngx.req.get_method()
    if method == "GET" then return handle_nas_state() end
    if method ~= "POST" then return fail(405, "use GET or POST", "method_not_allowed") end
    return handle_nas_save()
end

-- ---------------------------------------------------------------- 音乐目录

-- 音乐（桌面「音乐」格 → /opt/player/music.sh）扫的就是这一个目录。
-- 从前它硬编码在 music.sh 里，改曲库得 ssh 进去改脚本；现在落 .env 的
-- WEBDAV_MUSIC，这一页能改。MUSIC_DEFAULT 必须和 music.sh 的兜底一致。
local MUSIC_DEFAULT = "dav://192.168.1.53:5005/sata11-18072858035/mp3/无损"

-- 三种写法都认：
--   dav://192.168.1.53:5005/sata11-.../mp3/无损   （远程直连，盒子最常用）
--   http://192.168.1.53:5005/sata11-.../mp3/无损  （等价，浏览器里拷出来的）
--   /sata11-18072858035/mp3/无损                  （相对 NAS 主机根，跟着上面「WebDAV 地址」走）
-- 返回 origin, path（相对路径形式 origin 为空，用 .env 里的 WEBDAV_URL 补）
local function split_music_url(dir)
    local origin, path = dir:match("^(%a[%w+.-]*://[^/]+)(/.*)$")
    if origin then return origin, path end
    if dir:sub(1, 1) == "/" then return nil, dir end
    return nil, nil
end

local function handle_music()
    local method = ngx.req.get_method()
    if method == "GET" then
        return json(200, {
            ok = true,
            dir = read_env_value("WEBDAV_MUSIC") or "",
            default = MUSIC_DEFAULT,
        })
    end
    if method ~= "POST" then return fail(405, "use GET or POST", "method_not_allowed") end

    local f, size = body_fields()
    if not f then return fail(413, "body too large (" .. size .. ")", "too_large") end
    local dir = tostring(f.dir or ""):gsub("^%s+", ""):gsub("%s+$", ""):gsub("/+$", "")

    -- 留空 = **不改**（用户口径：有值才写 .env）。这里绝不能拿默认值覆盖：
    -- 用户只是点开这页、没动输入框就点保存，.env 里辛苦填的目录就被换掉了。
    -- 想回默认就照着输入框的 placeholder 填一遍。
    if dir == "" then
        return json(200, {
            ok = true, unchanged = true,
            dir = read_env_value("WEBDAV_MUSIC") or MUSIC_DEFAULT,
            default = MUSIC_DEFAULT,
        })
    end

    -- 校验 + 探活。探活是刚需：目录写错时音乐格的表现是「进去就退」，
    -- 屏幕上只闪一下，根本看不出是路径错了还是 NAS 挂了，得回这一页才发现。
    local origin, path = split_music_url(dir)
    if not path then
        return fail(400, "目录要写成 dav://主机:端口/路径、http://… 或 /顶层目录/…", "bad_dir")
    end
    origin = origin or (read_env_value("WEBDAV_URL") or ""):gsub("/+$", "")
    -- dav:// 只是桌面/播放器侧的写法，真去探活要换成 http:// —— 这一步必须在
    -- 校验之前，否则用户填的正是默认那个 dav://… 目录时会被判成「没填地址」
    -- （2026-12-12 实测：dav:// 形式报 no_nas，相对路径形式反而能过）。
    origin = origin:gsub("^dav://", "http://")
    if not origin:match("^https?://") then
        return fail(400, "先在「NAS 配置」里填 WebDAV 地址", "no_nas")
    end

    local user = read_env_value("WEBDAV_USER") or ""
    local pass = read_env_value("WEBDAV_PASS") or ""
    if user == "" or pass == "" then
        return fail(400, "先在「NAS 配置」里保存账号密码", "no_nas")
    end
    local code, detail = nas_probe(origin, user, pass, path)
    if not code then
        return fail(400, "连不上 NAS：" .. tostring(detail or "超时"), "unreachable")
    end
    if code == 401 or code == 403 then
        return fail(400, "帐号密码错误，请在「NAS 配置」里修改", "bad_auth")
    end
    if code ~= 207 and code ~= 200 and code ~= 301 and code ~= 302 then
        return fail(400, ("这个目录 NAS 上打不开（HTTP %d），检查路径是否写错"):format(code), "bad_status")
    end

    local ok, err = write_kv({ WEBDAV_MUSIC = dir }, { "WEBDAV_MUSIC" })
    if not ok then return fail(500, "写配置失败：" .. tostring(err), "write_failed") end
    return json(200, { ok = true, dir = dir, code = code })
end

local function handle_atlas()
    local method = ngx.req.get_method()
    if method == "GET" then
        return json(200, {
            ok = true,
            user = read_env_value("ATLAS_USER") or "",
            pass_set = read_env_value("ATLAS_PASS") ~= nil,
        })
    end
    if method ~= "POST" then return fail(405, "use GET or POST", "method_not_allowed") end

    local f, size = body_fields()
    if not f then return fail(413, "body too large (" .. size .. ")", "too_large") end
    local user = tostring(f.user or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local pass = tostring(f.pass or "")
    -- 显式「清空账号」按钮要带 clear 标记。不能靠「两个字段都空」来判定：
    -- 表单里留空提交（用户只是想改密码、或什么都没填就点了保存）也会是空，
    -- 按旧逻辑那一下就把凭据抹了。
    local clear = (f.clear == true or f.clear == "1" or f.clear == "true")

    -- 清空凭据（退出小白云账号）：清空后桌面 atlas_ready()=false，点小白云
    -- 弹设置页二维码，不会再起登录进程。
    if clear then
        local ok, err = write_kv({ ATLAS_USER = "", ATLAS_PASS = "" },
            { "ATLAS_USER", "ATLAS_PASS" })
        if not ok then return fail(500, "写配置失败：" .. tostring(err), "write_failed") end
        return json(200, { ok = true, cleared = true, path = env_path() })
    end

    -- 有值才写：留空的字段一律不碰 .env（密码框是密码字段，浏览器不会回填，
    -- 用户改账号时它天然是空的，这里必须沿用旧密码而不是报错）。
    local kv, order = {}, {}
    if user ~= "" then
        -- 小白云（digilink）的账号是邮箱地址
        if not user:match("^[%w%._%%%+%-]+@[%w%.%-]+%.%a%a+$") then
            return fail(400, "邮箱地址格式不对，例如 272097579@qq.com", "bad_user")
        end
        kv.ATLAS_USER = user
        order[#order + 1] = "ATLAS_USER"
    end
    if pass ~= "" then
        kv.ATLAS_PASS = pass
        order[#order + 1] = "ATLAS_PASS"
    end

    local cur_user = read_env_value("ATLAS_USER") or ""
    local cur_pass = read_env_value("ATLAS_PASS") or ""
    if next(kv) == nil then
        -- 一个字段都没填：不是「清空」，是「没改动」。
        return json(200, {
            ok = true, unchanged = true, path = env_path(),
            user = cur_user, pass_set = cur_pass ~= "",
        })
    end
    -- 只填密码、但哪儿都没有账号 → 存了也没用
    if (kv.ATLAS_USER or cur_user) == "" then
        return fail(400, "请填写邮箱地址", "bad_user")
    end
    if (kv.ATLAS_PASS or cur_pass) == "" then
        return fail(400, "请填写密码", "bad_pass")
    end

    local ok, err = write_kv(kv, order)
    if not ok then return fail(500, "写配置失败：" .. tostring(err), "write_failed") end

    -- 不做在线验活：atlas 的登录是 pty 里的全屏 TUI（/opt/atlas/login.lua），
    -- 一次要几十秒、还会真去登录一次，不适合塞进 HTTP 请求里。只落盘。
    return json(200, { ok = true, path = env_path() })
end

-- nginx 的 content handler 入口（conf/site-setup.conf 里 content_by_lua_file 指过来）
local uri = ngx.var.uri

if uri == "/api/state" then
    return handle_state()
elseif uri == "/api/key" then
    return handle_key()
elseif uri == "/api/nas" then
    return handle_nas()
elseif uri == "/api/music" then
    return handle_music()
elseif uri == "/api/atlas" then
    return handle_atlas()
elseif uri == "/api/models" then
    return handle_models()
elseif uri == "/api/health" or uri == "/health" then
    return json(200, { ok = true, version = VERSION })
elseif uri == "/" or uri == "/index.html" or uri == "/index.htm" then
    return render_page()
end

return fail(404, "no such page: " .. tostring(uri), "not_found")

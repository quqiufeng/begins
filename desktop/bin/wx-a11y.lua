-- a11y：AT-SPI 无障碍树插件（libatspi FFI，零子进程、不依赖 pyatspi）
-- 能力：apps 列桌面上的可访问应用（pid/名字/子节点数）/ tree 打印某应用的 accessible 树
--       （role/name/屏幕矩形/可用 action）/ find 按 role+name 找元素并给出 path /
--       act 对某元素执行 action（默认第一个，可点名或给序号）——即「不靠坐标点击按钮」 /
--       text 取某元素的文本内容。
-- 用法：a11y apps | a11y tree app=wechat depth=5 | a11y tree pid=1234 actions=false
--       a11y find app=wechat role=button name=发送 | a11y act app=wechat role=button name=发送
--       a11y act app=wechat path=0.3.1 action=click | a11y text app=wechat path=0.3
-- 前置条件（否则 apps 看不到它）：
--   Qt 应用要环境变量 QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1；GTK 应用默认会挂 atk-bridge；
--   X11 上系统无障碍总线（dbus 的 org.a11y.Bus）必须活着（gnome 桌面默认有）。
-- 注意：AT-SPI 的 extents 是**逻辑像素**（Qt 缩放），要乘 scale 才是真实屏幕像素。
--       scale 默认**实时算**：a11y 的 frame 逻辑宽度 vs 实际 X11 窗口宽度（不再写死 1.229）；
--       也可以显式给 args.scale 覆盖。
-- 注意：parent/child 的 D-Bus 调用是同步的，一次 tree 就是一串往返；大窗口请收窄 depth/max。
local ffi = require("ffi")

local M = {}

M.schema = {
    name = "a11y",
    description = "AT-SPI 无障碍树（libatspi FFI，零子进程）：apps=列可访问应用(pid/名字)；"
        .. "tree=打印应用的无障碍树（role/name/屏幕矩形/actions）；"
        .. "find=按 role+name（大小写不敏感子串，re=true 走 Lua 模式）在树里找元素，给出 path；"
        .. "act=对元素执行 action（不靠坐标点击，action 给名字或序号，默认第一个）；"
        .. "text=取元素文本（文本框/标签/文档）。定位元素用 app/pid 选应用，用 path（如 0.3.1）"
        .. "或 role+name 选节点。需要目标应用开启无障碍（Qt 要 QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1）。"
        .. "coords 是逻辑像素，用 scale 换算成真实像素。",
    parameters = {
        type = "object",
        properties = {
            action = { type = "string", enum = { "apps", "tree", "find", "act", "text", "rect", "settext" },
                description = "apps(默认)/tree/find/act/text/rect" },
            app = { type = "string", description = "应用名子串（选中第一个匹配），如 wechat" },
            pid = { type = "number", description = "应用 pid（比 app 准；两者都给时 pid 优先）" },
            depth = { type = "number", description = "tree：最大深度，默认 4（find/act/text/rect 默认 12），上限 40 —— 微信 4.1 的聊天区控件挂在 13~16 层，卡 12 就被切没了" },
            max = { type = "number", description = "tree/find：节点预算，默认 tree 300 / find 3000" },
            role = { type = "string", description = "find/act/text：元素 role 子串（如 button/entry/push）" },
            name = { type = "string", description = "find/act/text：元素 name 子串（大小写不敏感）" },
            re = { type = "boolean", description = "role/name 当 Lua 模式匹配，默认 false（子串）" },
            exact = { type = "boolean", description = "name/role 整名相等（大小写不敏感），默认 false（子串）。点 Send 必须用：子串会把 Send Sticker 也命中" },
            path = { type = "string", description = "树内路径（children 索引用 . 连接，如 0.3.1），优先于 role+name" },
            actions = { type = "boolean", description = "tree：是否列出每个节点的 action（默认 true，关掉更快）" },
            showing = { type = "boolean", description = "只要处于 showing 状态（可见）的元素" },
            states = { type = "boolean", description = "tree/find：额外打印状态位（showing/visible/enabled）" },
            limit = { type = "number", description = "find 最多返回条数，默认 40" },
            match = { type = "string", description = "act：action 名子串；省略=用第一个" },
            scale = { type = "number", description = "坐标换算倍率（AT-SPI 逻辑像素 × scale）；省略=实时算（root 逻辑宽 vs X11 窗口宽）" },
        },
        required = { "action" },
    },
}

-- 懒 cdef：插件清单扫描会 loadfile 本文件，别在顶层碰 ffi。
--
-- **状态必须进程级单例**（_G 上的一张表），不能是模块局部变量：lite 每次派发
-- 插件都重新 loadfile/dofile 本文件（wechat.lua 里也 dofile 一份），module 局部
-- 变量会随之重新初始化 → KEEP 里的 clib 失去引用被 GC dlclose → 下一次
-- ffi.load("atspi.so.0") 再 dlopen、构造函数把 GType 再注册一遍。若 glib 本身
-- 已被别的库（librsvg/cairo 等）钉在内存里，就会看到
--   GLib-GObject-CRITICAL: cannot register existing type 'AtspiApplication'
--   g_once_init_leave_pointer: assertion 'result != 0' failed
-- 然后 SIGSEGV（进程直接崩，用户能看到段错误）。实测过。
local REG = rawget(_G, "__LITE_A11Y")
if type(REG) ~= "table" then
    REG = { ready = false, C = nil, keep = {} }
    rawset(_G, "__LITE_A11Y", REG)
end
local ready = REG.ready
local C = REG.C
-- ffi.load 出来的 clib 必须一直有人引用：LuaJIT 在 clib 被 GC 时会 dlclose，
-- 而 C[n]=lib[n] 拿到的函数指针并不会把库钉住 —— 库一卸载，下一次调用就跳进
-- 已 munmap 的地址（SIGSEGV，PC 落在两个库之间的空洞里）。
local KEEP = REG.keep
-- 逐条 cdef 并吞掉「attempt to redefine」：同进程里其它模块（lua/ffi/*、别的
-- helper）可能已经声明过 _GError/GLib 类型，整块 cdef 一撞就抛，插件里直接不可用。
local CDEFS = {
    "typedef struct _GError { unsigned int domain; int code; char *message; } GError;",
    "typedef struct _AtspiAccessible AtspiAccessible;",
    "typedef struct _AtspiComponent AtspiComponent;",
    "typedef struct _AtspiAction AtspiAction;",
    "typedef struct _AtspiText AtspiText;",
    "typedef struct _AtspiEditableText AtspiEditableText;",
    "typedef struct _AtspiStateSet AtspiStateSet;",
    "typedef struct _AtspiRect { int x; int y; int width; int height; } AtspiRect;",
    "int atspi_init(void);",
    "int atspi_get_desktop_count(void);",
    "AtspiAccessible *atspi_get_desktop(int i);",
    "char *atspi_accessible_get_name(AtspiAccessible *obj, GError **error);",
    "char *atspi_accessible_get_role_name(AtspiAccessible *obj, GError **error);",
    "int atspi_accessible_get_child_count(AtspiAccessible *obj, GError **error);",
    "AtspiAccessible *atspi_accessible_get_child_at_index(AtspiAccessible *obj, int idx, GError **error);",
    "unsigned int atspi_accessible_get_process_id(AtspiAccessible *obj, GError **error);",
    "AtspiComponent *atspi_accessible_get_component_iface(AtspiAccessible *obj);",
    "AtspiAction *atspi_accessible_get_action_iface(AtspiAccessible *obj);",
    "AtspiText *atspi_accessible_get_text_iface(AtspiAccessible *obj);",
    "AtspiStateSet *atspi_accessible_get_state_set(AtspiAccessible *obj);",
    "int atspi_state_set_contains(AtspiStateSet *set, int state);",
    "AtspiRect *atspi_component_get_extents(AtspiComponent *obj, int ctype, GError **error);",
    "int atspi_action_get_n_actions(AtspiAction *obj, GError **error);",
    "char *atspi_action_get_action_name(AtspiAction *obj, int i, GError **error);",
    "int atspi_action_do_action(AtspiAction *obj, int i, GError **error);",
    "char *atspi_text_get_text(AtspiText *obj, int start, int end, GError **error);",
    "AtspiEditableText *atspi_accessible_get_editable_text_iface(AtspiAccessible *obj);",
    "int atspi_editable_text_set_text_contents(AtspiEditableText *obj, const char *s, GError **error);",
    "void g_free(void *p);",
    "void g_error_free(GError *e);",
}
local no_bus = false
local function ensure_ffi()
    if ready then return end
    if REG.ready then ready, C = true, REG.C; return end
    for _, d in ipairs(CDEFS) do
        local ok, err = pcall(ffi.cdef, d)
        if not ok and not tostring(err):find("redefine", 1, true) then
            error("a11y: cdef 失败: " .. tostring(err), 0)
        end
    end
    C = {}
    local lib = ffi.load("atspi.so.0")
    local glib = ffi.load("glib-2.0.so.0")
    KEEP[#KEEP + 1] = lib
    KEEP[#KEEP + 1] = glib
    local fns = {
        "atspi_init", "atspi_get_desktop_count", "atspi_get_desktop",
        "atspi_accessible_get_name", "atspi_accessible_get_role_name",
        "atspi_accessible_get_child_count", "atspi_accessible_get_child_at_index",
        "atspi_accessible_get_process_id", "atspi_accessible_get_component_iface",
        "atspi_accessible_get_action_iface", "atspi_accessible_get_text_iface",
        "atspi_accessible_get_state_set", "atspi_state_set_contains",
        "atspi_component_get_extents", "atspi_action_get_n_actions",
        "atspi_action_get_action_name", "atspi_action_do_action", "atspi_text_get_text",
        "atspi_accessible_get_editable_text_iface", "atspi_editable_text_set_text_contents",
    }
    for _, n in ipairs(fns) do C[n] = lib[n] end
    C.g_free = glib.g_free
    C.g_error_free = glib.g_error_free
    -- 123 实测的坑：wx.lua 以 root 跑，root 默认连自己的 session bus
    -- (/run/user/0/bus)，而微信（box 用户）的 at-spi 总线挂在
    -- /run/user/1000/at-spi/bus。不显式指过去（或环境里没给）一个可访问应用都
    -- 看不到（apps=0）。这里自动补上，省得每个调用点都 export。
    pcall(function()
        ffi.cdef("int setenv(const char *name, const char *value, int overwrite);")
        local cur = os.getenv("AT_SPI_BUS_ADDRESS")
        if not cur or cur == "" then
            -- 顺序有讲究：root 自己的 XDG_RUNTIME_DIR 是 /run/user/0，那条总线
            -- **也是活的**（只是空的）—— 先试它就会连上一条没有微信的空总线，
            -- 报「0 个可访问应用」。微信跑在 box(1000) 下，它的总线才挂着微信，
            -- 所以先 1000，再本进程 XDG_RUNTIME_DIR，最后 0。
            -- 覆盖：WX_A11Y_BUS=/run/user/1000/at-spi/bus
            local cand = {}
            local forced = os.getenv("WX_A11Y_BUS")
            if forced and forced ~= "" then cand[#cand + 1] = forced end
            cand[#cand + 1] = "/run/user/1000/at-spi/bus"
            local ruid = os.getenv("XDG_RUNTIME_DIR")
            if ruid and ruid ~= "" then cand[#cand + 1] = ruid .. "/at-spi/bus" end
            cand[#cand + 1] = "/run/user/0/at-spi/bus"
            local seen, found = {}, nil
            for _, p in ipairs(cand) do
                if not seen[p] then
                    seen[p] = true
                    -- 必须用 test -S：总线是**unix socket**，io.open 打不开 socket
                    -- （open 直接 ENXIO），拿它当存在性判据会静默全部落空 → apps=0
                    local ph = io.popen("test -S '" .. p .. "' && echo yes 2>/dev/null")
                    local hit = ph and ph:read("*l")
                    if ph then ph:close() end
                    if hit == "yes" then
                        ffi.C.setenv("AT_SPI_BUS_ADDRESS", "unix:path=" .. p, 1)
                        found = p
                        break
                    end
                end
            end
            if not found then
                -- 一条总线都没有（微信会话没起 / at-spi-bus-launcher 没被激活）：
                -- 绝不能落到 atspi_init 上 —— libatspi 连不上会 dbind-ERROR **
                -- 直接 abort 进程（wx-bridge 就是这么死的，不是 error 是 SIGTRAP，
                -- pcall 兜不住）。这里直接抛错让调用方拿 nil 走回退。
                no_bus = true
                return
            end
        end
    end)
    if no_bus then error("at-spi 总线不存在（微信会话起了吗？wx-session.sh 会激活它）", 0) end
    C.atspi_init()
    ready = true
    REG.C, REG.ready = C, true
end

-- 状态位常量（atspi-constants.h，用 C 编译出来的值，别手抄）
local ST_SHOWING, ST_VISIBLE, ST_ENABLED = 25, 30, 8
local COORD_SCREEN = 0

-- 单调毫秒（clock_gettime CLOCK_MONOTONIC）；取不到就退回 os.time 粗粒度
local now_ms
do
    local ok = pcall(ffi.cdef, [[
        struct lite_ts { long tv_sec; long tv_nsec; };
        int clock_gettime(int clk_id, struct lite_ts *tp);
    ]])
    now_ms = function()
        if ok then
            local ts = ffi.new("struct lite_ts[1]")
            if ffi.C.clock_gettime(1, ts) == 0 then
                return tonumber(ts[0].tv_sec) * 1000 + math.floor(tonumber(ts[0].tv_nsec) / 1e6)
            end
        end
        return os.time() * 1000
    end
end

local function new_err() return ffi.new("GError*[1]") end
local function err_msg(err)
    local e = err[0]
    if e == nil then return nil end
    local m = (e.message ~= nil) and ffi.string(e.message) or "gerror"
    C.g_error_free(e)
    return m
end
local function take_str(p)
    if p == nil then return nil end
    local s = ffi.string(p)
    C.g_free(p)
    return s
end

-- 取字符串字段（失败返回 nil，不抛）
local function get_name(acc)
    local e = new_err()
    local s = take_str(C.atspi_accessible_get_name(acc, e))
    err_msg(e)
    return s or ""
end
local function get_role(acc)
    local e = new_err()
    local s = take_str(C.atspi_accessible_get_role_name(acc, e))
    err_msg(e)
    return s or "?"
end
local function child_count(acc)
    local e = new_err()
    local n = C.atspi_accessible_get_child_count(acc, e)
    err_msg(e)
    if type(n) ~= "number" or n < 0 then return 0 end
    return n
end
local function child_at(acc, i)
    local e = new_err()
    local ch = C.atspi_accessible_get_child_at_index(acc, i, e)
    err_msg(e)
    return ch
end
local function get_rect(acc)
    local comp = C.atspi_accessible_get_component_iface(acc)
    if comp == nil then return nil end
    local e = new_err()
    local r = C.atspi_component_get_extents(comp, COORD_SCREEN, e)
    err_msg(e)
    if r == nil then return nil end
    local out = { x = r.x, y = r.y, w = r.width, h = r.height }
    C.g_free(r)
    return out
end
local function get_actions(acc)
    local a = C.atspi_accessible_get_action_iface(acc)
    if a == nil then return nil end
    local e = new_err()
    local n = C.atspi_action_get_n_actions(a, e)
    err_msg(e)
    if type(n) ~= "number" or n <= 0 then return nil end
    local out = {}
    for i = 0, n - 1 do
        local e2 = new_err()
        local nm = take_str(C.atspi_action_get_action_name(a, i, e2))
        err_msg(e2)
        out[i + 1] = nm or ("action" .. i)
    end
    return out
end
local function get_states(acc)
    local ss = C.atspi_accessible_get_state_set(acc)
    if ss == nil then return {} end
    return {
        showing = C.atspi_state_set_contains(ss, ST_SHOWING) ~= 0,
        visible = C.atspi_state_set_contains(ss, ST_VISIBLE) ~= 0,
        enabled = C.atspi_state_set_contains(ss, ST_ENABLED) ~= 0,
    }
end
local function get_pid(acc)
    local e = new_err()
    local pid = C.atspi_accessible_get_process_id(acc, e)
    err_msg(e)
    if type(pid) ~= "number" then return nil end
    return pid
end

local function quote(s)
    return '"' .. (s:gsub('[%c]', ' '):gsub('"', '\\"')) .. '"'
end

-- 桌面根 + 应用列表
local function desktop_apps()
    local desk = C.atspi_get_desktop(0)
    if desk == nil then return nil, "atspi_get_desktop(0) == NULL（无障碍总线没起来？at-spi-bus-launcher 在跑吗）" end
    local list = {}
    for i = 0, child_count(desk) - 1 do
        local acc = child_at(desk, i)
        if acc ~= nil then
            list[#list + 1] = { acc = acc, idx = i, name = get_name(acc), pid = get_pid(acc),
                children = child_count(acc) }
        end
    end
    return list, nil, desk
end

local function pick_app(args)
    local list, err = desktop_apps()
    if not list then return nil, err end
    local want_pid = tonumber(args.pid)
    local want = args.app
    local hit
    for _, a in ipairs(list) do
        if want_pid and a.pid == want_pid then hit = a break end
        if not want_pid and want and want ~= "" then
            if a.name:lower():find(want:lower(), 1, true) then hit = a break end
        end
    end
    if not hit then
        if not want_pid and not want then
            return nil, "要选应用：给 app=<名字子串> 或 pid=<数字>（可先 a11y apps 看列表）", list
        end
        return nil, string.format("没找到应用（app=%s pid=%s）", tostring(want), tostring(want_pid)), list
    end
    return hit
end

local function fmt_apps(list)
    local out = { ("%d 个可访问应用:"):format(#list) }
    for _, a in ipairs(list) do
        out[#out + 1] = ("  [%d] pid=%s %s children=%d"):format(
            a.idx, tostring(a.pid or "?"), quote(a.name or ""), a.children or 0)
    end
    if #list == 0 then
        out[#out + 1] = "  （空：目标应用没开无障碍；Qt 要 QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1）"
    end
    return table.concat(out, "\n")
end

-- 按 path（"0.3.1"）走树；path="" 或 "0" 都是应用根本身
local function walk_path(root, path)
    if not path or path == "" or path == "." then return root end
    local cur = root
    for seg in tostring(path):gmatch("%d+") do
        local idx = tonumber(seg)
        local nxt = child_at(cur, idx)
        if nxt == nil then return nil end
        cur = nxt
    end
    return cur
end

-- 坐标倍率：AT-SPI extents 是逻辑像素，X11 窗口/屏幕是真实像素。
-- 实测（Qt 微信 4.1.13.29）：frame 逻辑宽 2083，X11 窗宽 2560 → 1.2289（不是整数倍）。
-- 实时算：root 的 rect 宽 vs 该 pid 的 X11 窗口宽；args.scale 给了就用给的。
local scale_cache = {}
local function root_rect(acc)
    local r = get_rect(acc)
    if r and r.w > 0 then return r end
    -- 有些应用 root 没 extents，退回第一个有 rect 的子节点
    for i = 0, child_count(acc) - 1 do
        local ch = child_at(acc, i)
        if ch ~= nil then
            local cr = get_rect(ch)
            if cr and cr.w > 0 then return cr end
        end
    end
    return nil
end

local function resolve_scale(app, args)
    local given = tonumber(args.scale)
    if given and given > 0 then return given, "args" end
    local key = tostring(app.pid or "") .. ":" .. tostring(get_name(app.acc))
    local hit = scale_cache[key]
    if hit then return hit, "auto" end
    local s = 1
    local rr = root_rect(app.acc)
    if rr then
        local ok, x11 = pcall(require, "ffi.x11")
        if ok then
            local w = x11.resolve({ pid = app.pid })
            if w and w.w and w.w > 0 then
                s = w.w / rr.w
                -- 太小/太离谱就不信（窗口刚建/最小化，或 pid 挂了多个窗）
                if s < 0.25 or s > 8 then s = 1 end
            end
        end
    end
    s = math.floor(s * 10000 + 0.5) / 10000
    scale_cache[key] = s
    return s, (s ~= 1) and "auto" or "fallback"
end

-- 节点摘要字符串
local function fmt_node(info, args)
    local scale = args._scale or tonumber(args.scale) or 1
    local parts = { info.role, quote(info.name) }
    if info.rect then
        local r = info.rect
        parts[#parts + 1] = string.format("[%d,%d %dx%d]",
            math.floor(r.x * scale + 0.5), math.floor(r.y * scale + 0.5),
            math.floor(r.w * scale + 0.5), math.floor(r.h * scale + 0.5))
    end
    if info.actions and #info.actions > 0 then
        parts[#parts + 1] = "acts=[" .. table.concat(info.actions, ",") .. "]"
    end
    if args.states then
        local st = info.states or {}
        local bits = {}
        if st.showing then bits[#bits + 1] = "showing" end
        if st.visible then bits[#bits + 1] = "visible" end
        if st.enabled then bits[#bits + 1] = "enabled" end
        parts[#parts + 1] = "{" .. table.concat(bits, " ") .. "}"
    end
    return table.concat(parts, " ")
end

-- 单个节点的描述。默认**不取 rect/actions**：整棵树 1000+ 节点时，每个节点多一次
-- Extents/Action 的 D-Bus 往返就把一次 locate 拖到 5s+（实测 5.6s，header_is 的
-- 250ms 轮询直接超时）。rect 只在**命中时**取（find_matches 的 m.rect），
-- actions 只有 tree/find 要显示时才取。
local function describe(acc, args)
    local info = { name = get_name(acc), role = get_role(acc) }
    if args.rect ~= false then info.rect = get_rect(acc) end
    if args.actions ~= false then info.actions = get_actions(acc) end
    if args.states or args.showing then info.states = get_states(acc) end
    return info
end

-- 遍历：visit(acc, path, depth) 返回 true 表示剪掉子树
local function traverse(root, args, visit)
    local maxdepth = math.min(tonumber(args.depth) or 4, 40)
    local budget = tonumber(args.max) or 300
    local count = 0
    local function rec(acc, path, depth)
        if count >= budget then return end
        count = count + 1
        if visit(acc, path, depth) then return end
        if depth >= maxdepth then return end
        local n = child_count(acc)
        for i = 0, n - 1 do
            if count >= budget then return end
            local ch = child_at(acc, i)
            if ch ~= nil then
                rec(ch, (path == "" and "" or (path .. ".")) .. tostring(i), depth + 1)
            end
        end
    end
    rec(root, "", 0)
    return count
end

local function matcher(pat, use_re, exact)
    if not pat or pat == "" then return nil end
    -- exact=true：整名相等（大小写不敏感）。Qt 的底栏/发送按钮在树上叫
    -- "Send" / "Send File" / "Send Sticker(Alt+E)" —— 子串匹配时 "Send" 会先命中
    -- "Send Sticker"，所以从 wx.lua 传 exact 才能精确点到 Send 本身。
    if exact then
        local want = pat:lower()
        return function(s) return (s or ""):lower() == want end
    end
    if use_re then
        local ok, err = pcall(string.find, "x", pat)
        if not ok then return nil, "Lua 模式无效: " .. tostring(err) end
        local p = pat
        return function(s) return (s or ""):find(p) ~= nil end
    end
    local needle = pat:lower()
    return function(s) return (s or ""):lower():find(needle, 1, true) ~= nil end
end

local actions = {}

actions.apps = function(args)
    local list, err = desktop_apps()
    if not list then return "a11y apps: " .. err end
    return fmt_apps(list)
end

actions.tree = function(args)
    local app, err, list = pick_app(args)
    if not app then return "a11y tree: " .. err .. "\n" .. (list and fmt_apps(list) or "") end
    local sc, how = resolve_scale(app, args)
    args._scale = sc
    local only_showing = args.showing == true
    local lines = { ("应用 %s pid=%s children=%d（坐标%s）"):format(
        quote(app.name or ""), tostring(app.pid or "?"), app.children or 0,
        sc ~= 1 and ("×" .. tostring(sc) .. ", scale=" .. how) or "逻辑像素") }
    local hits, total = 0, 0
    total = traverse(app.acc, args, function(acc, path, depth)
        local info = describe(acc, args)
        if only_showing and not (info.states and info.states.showing) then return false end
        hits = hits + 1
        lines[#lines + 1] = string.format("%s%s  %s", string.rep("  ", depth + 1),
            path == "" and "root" or path, fmt_node(info, args))
        return false
    end)
    if total >= (tonumber(args.max) or 300) then
        lines[#lines + 1] = ("（到节点预算 max=%d 就停了，收窄 depth 或调大 max）"):format(tonumber(args.max) or 300)
    end
    return table.concat(lines, "\n")
end

-- ── 共享树快照 ───────────────────────────────────────────────────────────
-- 整棵树 1100+ 节点，每个节点 1~3 次 D-Bus 往返 → 每扫一次实测 2.2s（D-Bus 延迟
-- 主导，CPU 才 0.67s）。wx.lua 的 wait_header 250ms 一轮、open() 一次要问三遍
-- （会话行、标题、底栏），逐次全扫必然超时。
-- 做法：一次遍历只把「有用的 role」（label/button/text/list item…）连 name/rect/
-- showing 一起记进快照，其它容器节点只花一次 Role 往返；快照按 TTL 复用，
-- 之后 header_is / list_item_a11y / bar_pt_a11y 全部 0ms 命中同一个快照。
local MATCH_CACHE = {}
local SNAP_CACHE = {}
local SNAP_ROLES = {
    label = true, button = true, ["push button"] = true, ["toggle button"] = true,
    ["check box"] = true, ["radio button"] = true, ["list item"] = true,
    list = true, text = true, entry = true, ["tool bar"] = true,
    ["menu item"] = true, ["combo box"] = true, ["page tab"] = true,
    ["table cell"] = true, ["tree item"] = true, ["text frame"] = true,
}

local function build_snapshot(app, a, ttl)
    local key = tostring(app.pid or "") .. "|" .. tostring(app.name or "")
    ttl = tonumber(ttl) or 0
    local hit = SNAP_CACHE[key]
    if hit and ttl > 0 and (now_ms() - hit.ts) <= ttl then return hit end
    local nodes = {}
    local total = traverse(app.acc, { max = a.max or 8000, depth = a.depth or 30 },
        function(acc, path, depth)
            local role = get_role(acc)
            if not SNAP_ROLES[role] then return false end
            local st = get_states(acc)
            local name = get_name(acc)
            local rec = get_rect(acc)
            nodes[#nodes + 1] = { path = path == "" and "root" or path, role = role,
                name = name, rect = rec, showing = st.showing and true or false,
                depth = depth }
            return false
        end)
    local snap = { ts = now_ms(), nodes = nodes, scanned = total }
    if ttl > 0 then SNAP_CACHE[key] = snap end
    return snap
end

local function snap_query(snap, a)
    local role_m, e1 = matcher(a.role, a.re)
    if e1 then return nil, e1 end
    local name_m, e2 = matcher(a.name, a.re, a.exact)
    if e2 then return nil, e2 end
    local only_showing = a.showing == true
    local out = {}
    for _, nd in ipairs(snap.nodes) do
        if (not only_showing or nd.showing)
            and (not role_m or role_m(nd.role))
            and (not name_m or name_m(nd.name)) then
            out[#out + 1] = nd
        end
    end
    return out
end

local function find_matches(args, limit)
    local app, err, list = pick_app(args)
    if not app then return nil, "a11y find: " .. err .. "\n" .. (list and fmt_apps(list) or "") end
    local sc, how = resolve_scale(app, args)
    args._scale, args._scale_how = sc, how
    local role_m, e1 = matcher(args.role, args.re)   -- exact 只作用于 name（role="button" 要留子串，Qt 有 push button）
    if e1 then return nil, "a11y find: " .. e1 end
    local name_m, e2 = matcher(args.name, args.re, args.exact)
    if e2 then return nil, "a11y find: " .. e2 end
    if not role_m and not name_m then return nil, "a11y find: role 和 name 至少给一个" end
    local out = {}
    local only_showing = args.showing == true
    -- 遍历时不要 rect（每个节点一次 Extents 往返太贵），命中后才补；动作表同理
    local trav = {}
    for k, v in pairs(args) do trav[k] = v end
    trav.rect = false
    trav.actions = args.actions or false
    -- 缓存键/时长：整棵树一次 ~2-3s（1000+ 节点、每节点 2 次 D-Bus 往返）。
    -- wait_header 那种 250ms 轮询必须有缓存兜底，否则一轮就超时。
    local ttl = tonumber(args.ttl_ms) or 0
    local ckey
    if ttl > 0 then
        ckey = table.concat({ tostring(app.pid or ""), tostring(app.name or ""),
            tostring(args.role or ""), tostring(args.name or ""),
            tostring(args.exact == true), tostring(only_showing),
            tostring(args.depth or 30), tostring(args.max or 3000) }, "|")
        local hit = MATCH_CACHE[ckey]
        if hit and (now_ms() - hit.ts) <= ttl then
            return { app = app, matches = hit.matches, scanned = hit.scanned }, nil
        end
    end
    local total = traverse(app.acc, trav, function(acc, path, depth)
        -- 先判 role 再取名：非命中的节点省掉一次 Name 往返（实测省 ~40%）
        local role = get_role(acc)
        if role_m and not role_m(role) then return false end
        local info = { role = role }
        if args.states or args.showing then
            info.states = get_states(acc)
            if only_showing and not info.states.showing then return false end
        end
        info.name = get_name(acc)
        if name_m and not name_m(info.name) then return false end
        out[#out + 1] = { path = path == "" and "root" or path, depth = depth,
                          info = info, rect = get_rect(acc) }
        return false
    end)
    if ttl > 0 and ckey then
        MATCH_CACHE[ckey] = { ts = now_ms(), matches = out, scanned = total }
    end
    return { app = app, matches = out, scanned = total }, nil
end

actions.find = function(args)
    args.max = tonumber(args.max) or 3000
    args.depth = tonumber(args.depth) or 30
    local res, err = find_matches(args, tonumber(args.limit) or 40)
    if not res then return err end
    local limit = tonumber(args.limit) or 40
    local sc = args._scale or 1
    local lines = { ("应用 %s pid=%s：扫 %d 个节点，命中 %d 个%s%s"):format(
        quote(res.app.name or ""), tostring(res.app.pid or "?"), res.scanned,
        #res.matches, #res.matches > limit and ("（只列前 " .. limit .. " 个）") or "",
        sc ~= 1 and ("，坐标 ×" .. tostring(sc) .. "（" .. tostring(args._scale_how) .. "）") or "") }
    for i = 1, math.min(#res.matches, limit) do
        local m = res.matches[i]
        lines[#lines + 1] = string.format("  %s  %s", m.path, fmt_node(m.info, args))
    end
    if #res.matches == 0 then lines[#lines + 1] = "  （无命中：换个 role/name 片段，或先 tree 看一眼实际 role 名）" end
    return table.concat(lines, "\n")
end

-- 把「目标节点」解析出来：path 优先，其次 role/name
local function resolve_target(args)
    local app, err, list = pick_app(args)
    if not app then return nil, "a11y: " .. err .. "\n" .. (list and fmt_apps(list) or "") end
    if args.path and args.path ~= "" then
        local acc = walk_path(app.acc, args.path)
        if acc == nil then return nil, "a11y: path=" .. tostring(args.path) .. " 走不到（先 tree 看路径）" end
        return { acc = acc, app = app, path = tostring(args.path) }
    end
    args.max = tonumber(args.max) or 3000
    args.depth = tonumber(args.depth) or 30
    local res, ferr = find_matches(args, 1)
    if not res then return nil, ferr end
    local m = res.matches[1]
    if not m then
        return nil, ("a11y: 没匹配到（app=%s role=%s name=%s）"):format(
            quote(app.name or ""), tostring(args.role), tostring(args.name))
    end
    local acc = walk_path(app.acc, m.path)
    if acc == nil then return nil, "a11y: 匹配到的 path 又走不到了（界面变了？重跑 find）" end
    return { acc = acc, app = app, path = m.path }
end

actions.act = function(args)
    if not args.path and not args.role and not args.name then
        return "a11y act: 需要 path 或 role/name 之一"
    end
    local t, err = resolve_target(args)
    if not t then return err end
    local iface = C.atspi_accessible_get_action_iface(t.acc)
    if iface == nil then
        return ("a11y act: %s 上的 %s %s 没有 Action 接口（不可点）"):format(
            quote(t.app.name or ""), t.path, quote(get_name(t.acc)))
    end
    local names = get_actions(t.acc) or {}
    local idx
    if args.match and args.match ~= "" then
        for i, nm in ipairs(names) do
            if nm:lower():find(tostring(args.match):lower(), 1, true) then idx = i - 1 break end
        end
        if not idx then
            return ("a11y act: 没有 action 命中 %s（可用: %s）"):format(
                tostring(args.match), #names > 0 and table.concat(names, ",") or "无")
        end
    else
        idx = 0
    end
    local e = new_err()
    local ok = C.atspi_action_do_action(iface, idx, e)
    local em = err_msg(e)
    if em then return ("a11y act 失败: %s"):format(em) end
    return ("a11y act: %s %s %s -> action[%d]=%s 返回 %s"):format(
        quote(t.app.name or ""), t.path, quote(get_name(t.acc)), idx,
        names[idx + 1] or "?", ok ~= 0 and "true" or "false")
end

actions.text = function(args)
    if not args.path and not args.role and not args.name then
        return "a11y text: 需要 path 或 role/name 之一"
    end
    local t, err = resolve_target(args)
    if not t then return err end
    local tif = C.atspi_accessible_get_text_iface(t.acc)
    if tif == nil then
        return ("a11y text: %s %s 没有 Text 接口（role=%s）"):format(
            t.path, quote(get_name(t.acc)), get_role(t.acc))
    end
    local e = new_err()
    local p = C.atspi_text_get_text(tif, 0, -1, e)
    local em = err_msg(e)
    if em then return "a11y text 失败: " .. em end
    local s = take_str(p) or ""
    return s
end

-- settext：把文本写进可编辑控件（微信输入框 role=text 有 EditableText 接口）。
-- 后台模式发消息靠它：不聚焦窗口、不点鼠标、不 wtype（wtype 只能打焦点窗口，
-- 聚焦 WeChat 会把 workspace 切回 1 = 前台）。写完再用 act 点 Send 按钮。
actions.settext = function(args)
    if not args.path and not args.role and not args.name then
        return "a11y settext: 需要 path 或 role/name 之一"
    end
    local t, err = resolve_target(args)
    if not t then return err end
    local eiface = C.atspi_accessible_get_editable_text_iface(t.acc)
    if eiface == nil then
        return ("a11y settext: %s %s 没有 EditableText 接口（role=%s）"):format(
            t.path, quote(get_name(t.acc)), get_role(t.acc))
    end
    local e = new_err()
    local ok = C.atspi_editable_text_set_text_contents(eiface, tostring(args.text or ""), e)
    local em = err_msg(e)
    if em then return "a11y settext 失败: " .. em end
    return ("a11y settext: %s %s -> %s（%dB）"):format(t.path, quote(get_name(t.acc)),
        ok ~= 0 and "ok" or "false", #tostring(args.text or ""))
end

-- 逻辑 rect → 真实屏幕像素 rect（含中心点）
local function real_rect(rect, scale)
    if not rect then return nil end
    local x = math.floor(rect.x * scale + 0.5)
    local y = math.floor(rect.y * scale + 0.5)
    local w = math.floor(rect.w * scale + 0.5)
    local h = math.floor(rect.h * scale + 0.5)
    return { x = x, y = y, w = w, h = h,
             cx = x + math.floor(w / 2), cy = y + math.floor(h / 2) }
end

actions.rect = function(args)
    if not args.path and not args.role and not args.name then
        return "a11y rect: 需要 path 或 role/name 之一"
    end
    local t, err = resolve_target(args)
    if not t then return err end
    local sc = args._scale or resolve_scale(t.app, args)
    local rr = real_rect(get_rect(t.acc), sc)
    if not rr then
        return ("a11y rect: %s %s 没有 extents"):format(t.path, quote(get_name(t.acc)))
    end
    return ("a11y rect: %s %s %s x=%d y=%d w=%d h=%d 中心=%d,%d (scale=%s)"):format(
        quote(t.app.name or ""), t.path, quote(get_name(t.acc)),
        rr.x, rr.y, rr.w, rr.h, rr.cx, rr.cy, tostring(sc))
end

-- 供其它插件（如 wechat.lua）直接 Lua 调用：按 app/pid + role/name 找元素，
-- 返回**真实屏幕像素**矩形 { x,y,w,h,cx,cy,scale,name,role,path }；失败返回 nil, 原因。
function M.locate(args)
    args = args or {}
    if not args.app and not args.pid then return nil, "a11y.locate: 需要 app 或 pid" end
    if not args.path and not args.role and not args.name then
        return nil, "a11y.locate: 需要 path 或 role/name 之一"
    end
    local ok, err = pcall(ensure_ffi)
    if not ok then return nil, "a11y: 加载 libatspi 失败: " .. tostring(err) end
    local a = {}
    for k, v in pairs(args) do a[k] = v end
    a.max = tonumber(a.max) or 3000
    a.depth = tonumber(a.depth) or 30
    if a.path and a.path ~= "" then
        local t, rerr = resolve_target(a)
        if not t then return nil, rerr end
        local sc = a._scale or resolve_scale(t.app, a)
        local rr = real_rect(get_rect(t.acc), sc)
        if not rr then return nil, "a11y.locate: 节点没有 extents" end
        rr.scale, rr.name, rr.role, rr.path = sc, get_name(t.acc), get_role(t.acc), t.path
        return rr
    end
    if not a.role and not a.name then
        return nil, "a11y.locate: 需要 path 或 role/name 之一"
    end
    local app, perr = pick_app(a)
    if not app then return nil, "a11y: " .. tostring(perr) end
    local snap = build_snapshot(app, a, a.ttl_ms)
    local hits, qerr = snap_query(snap, a)
    if not hits then return nil, "a11y.locate: " .. tostring(qerr) end
    if #hits == 0 then
        return nil, ("a11y: 没匹配到（app=%s role=%s name=%s）"):format(
            quote(app.name or ""), tostring(a.role), tostring(a.name))
    end
    local nd = hits[1]
    local sc = a._scale or resolve_scale(app, a)
    local rr = real_rect(nd.rect, sc)
    if not rr then return nil, "a11y.locate: 节点没有 extents" end
    rr.scale, rr.name, rr.role, rr.path = sc, nd.name, nd.role, nd.path
    return rr
end

-- 同 M.locate，但返回**所有**命中（数组）。给调用方按屏幕区域筛（比如「底栏里
-- 那条 role=text 的输入框」——它的 name 是当前会话名，事先不知道叫什么）。
function M.locate_all(args)
    args = args or {}
    if not args.app and not args.pid then return nil, "a11y.locate_all: 需要 app 或 pid" end
    if not args.role and not args.name then return nil, "a11y.locate_all: 需要 role 或 name" end
    local ok, err = pcall(ensure_ffi)
    if not ok then return nil, "a11y: 加载 libatspi 失败: " .. tostring(err) end
    local a = {}
    for k, v in pairs(args) do a[k] = v end
    a.max = tonumber(a.max) or 8000
    a.depth = tonumber(a.depth) or 30
    local app, perr = pick_app(a)
    if not app then return nil, "a11y locate_all: " .. tostring(perr) end
    local snap = build_snapshot(app, a, a.ttl_ms)
    local hits, qerr = snap_query(snap, a)
    if not hits then return nil, "a11y locate_all: " .. tostring(qerr) end
    local sc = a._scale or resolve_scale(app, a)
    local out = {}
    for _, nd in ipairs(hits) do
        local rr = real_rect(nd.rect, sc)
        if rr then
            rr.scale, rr.name, rr.role, rr.path = sc, nd.name, nd.role, nd.path
            out[#out + 1] = rr
        end
    end
    return out, nil
end

M.run = function(args, env)
    args = args or {}
    local a = args.action or "apps"
    local fn = actions[a]
    if not fn then return "a11y: unknown action " .. tostring(a) .. " (apps|tree|find|act|text|rect)" end
    local ok, err = pcall(ensure_ffi)
    if not ok then return "a11y: 加载 libatspi 失败: " .. tostring(err) end
    local ok2, res = pcall(fn, args)
    if not ok2 then return "a11y " .. a .. " 异常: " .. tostring(res) end
    return res
end

return M

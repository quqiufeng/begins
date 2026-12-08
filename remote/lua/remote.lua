-- remote.lua — H5 遥控器的后端（OpenResty / ngx_lua）
--
-- 盒子上的控制面本来就是两个 unix socket：
--   /tmp/keybd.sock              键闸门（grab 了所有遥控/键盘设备，按焦点分发）
--   /tmp/m.sock                  mpv JSON IPC（音乐播放器）
--   /tmp/desktop-automation.sock 桌面自动化（截屏 app.capture）
-- 这里只做「HTTP → socket」的翻译，不新增任何权限面：能发的键与手机上的
-- 遥控键完全一致，多出来的只有只读状态和一张按需截屏。
--
--   GET  /api/state                聚合 keybd.focus + mpv 播放状态
--   POST /api/key   {name,count}   发键（走 keybd，跟真遥控等价）
--   POST /api/media {action,delta} 播放器语义动作（后端翻译成白名单 mpv 命令）
--   POST /api/send  {text,enter}   把一行字敲进 lite（TIOCSTI 注入它的 tty）
--   GET  /api/feed  ?file=&off=    执行过程增量（lite 会话 JSONL → 事件流）
--   GET  /shot.png                 按需截屏（app.capture → /tmp/desktop-shot.png）

local cjson = require "cjson.safe"

local KEYBD   = "/tmp/keybd.sock"
local MPV     = "/tmp/m.sock"
local DESKTOP = "/tmp/desktop-automation.sock"
local SHOT    = "/tmp/desktop-shot.png"
local PLAYER  = "/tmp/play.sock"          -- v4l2hevc 播放器（独占 DRM master）
local GRAB    = "/root/grabplane-aarch64" -- 读当前上屏平面
local PLANE   = "/tmp/plane.raw"
local FFMPEG  = "/opt/ffmpeg-hw/ffmpeg"   -- 盒上这个带 mjpeg 编码器

-- grabplane 的输出像素格式两台盒子不一样：123(x98h) 是 BGRX、121(x96src) 是 RGBA
local PIXFMT
local function pixfmt()
    if PIXFMT then return PIXFMT end
    PIXFMT = "bgr0"
    local f = io.open("/etc/hostname")
    if f then
        local h = f:read("*l") or ""
        f:close()
        if h:find("x96") then PIXFMT = "rgba" end
    end
    return PIXFMT
end

local M = {}

-- ------------------------------------------------------------------ socket

-- 一行请求 / 一行应答（keybd、automation 都是这个协议）
local function line_req(path, tbl, timeout)
    local s = ngx.socket.tcp()
    s:settimeout(timeout or 900)
    local ok, err = s:connect("unix:" .. path)
    if not ok then return nil, "connect: " .. tostring(err) end
    local ok2, err2 = s:send(cjson.encode(tbl) .. "\n")
    if not ok2 then s:close(); return nil, "send: " .. tostring(err2) end
    -- 桌面自动化（automation.lua）回一行 JSON 就关连接，**末尾不带换行**；
    -- 这时候 receive("*l") 返回 nil，"closed"，真正的应答在第三个返回值 partial 里。
    -- 早先只认第一返回值 → ping 明明通了却判成「桌面没起」。
    local line, err3, partial = s:receive("*l")
    s:close()
    if not line then
        if partial and partial ~= "" then
            line = partial
        else
            return nil, "recv: " .. tostring(err3 or "closed")
        end
    end
    local ok4, v = pcall(cjson.decode, line)
    if not ok4 or type(v) ~= "table" then return nil, "bad reply: " .. line end
    return v
end

-- mpv IPC 支持流水线：一个连接发 N 条命令，按 request_id 收 N 行
local function mpv(cmds, timeout)
    local s = ngx.socket.tcp()
    s:settimeout(timeout or 700)
    local ok, err = s:connect("unix:" .. MPV)
    if not ok then return nil, tostring(err) end
    local out = {}
    for i, c in ipairs(cmds) do
        out[i] = cjson.encode({ command = c, request_id = i })
    end
    local ok2, err2 = s:send(table.concat(out, "\n") .. "\n")
    if not ok2 then s:close(); return nil, tostring(err2) end
    local res = {}
    for _ = 1, #cmds do
        local line = s:receive("*l")
        if not line then break end
        local v = cjson.decode(line)
        if v and v.request_id then res[v.request_id] = v end
    end
    s:close()
    return res
end

-- ----------------------------------------------------------------- helpers

local function keybd(tbl, timeout)
    return line_req(KEYBD, tbl, timeout)
end

local function reply(tbl, status)
    ngx.status = status or 200
    ngx.header["Content-Type"] = "application/json; charset=utf-8"
    ngx.header["Cache-Control"] = "no-store"
    ngx.print(cjson.encode(tbl))
end

local function body_json()
    ngx.req.read_body()
    local raw = ngx.req.get_body_data()
    if not raw or raw == "" then return {} end
    local v = cjson.decode(raw)
    if type(v) ~= "table" then return {} end
    return v
end

-- 只放行遥控器上真有的键名；组合键（C-4 …）靠白名单模式判定
local KEYS = {
    UP = true, DOWN = true, LEFT = true, RIGHT = true,
    OK = true, ENTER = true, BACK = true, ESC = true,
    MENU = true, INFO = true, HOME = true, SPACE = true,
    PLAY = true, PAUSE = true, PLAYPAUSE = true, STOP = true,
    NEXT = true, PREVIOUS = true, NEXTSONG = true, PREVIOUSSONG = true,
    PAGEUP = true, PAGEDOWN = true, CHANNELUP = true, CHANNELDOWN = true,
    VOLUMEUP = true, VOLUMEDOWN = true, MUTE = true,
    RED = true, GREEN = true, YELLOW = true, BLUE = true,
    NUMBER1 = true, NUMBER2 = true, NUMBER3 = true,
    ["C-1"] = true, ["C-2"] = true, ["C-3"] = true, ["C-4"] = true, ["C-5"] = true,
}

-- -------------------------------------------------------------- /api/state

local PROPS = {
    "media-title", "time-pos", "duration", "volume", "pause",
    "mute", "playlist-pos", "playlist-count", "idle-active",
}

local function media_state()
    local cmds = {}
    for i, p in ipairs(PROPS) do cmds[i] = { "get_property", p } end
    local res, err = mpv(cmds, 700)
    if not res then return nil, err end
    local st = {}
    for i, p in ipairs(PROPS) do
        local r = res[i]
        if r and r.error == "success" then st[p] = r.data end
    end
    if st["media-title"] == nil then return nil, "no title" end
    return {
        title = st["media-title"],
        pos   = st["time-pos"] or 0,
        dur   = st["duration"] or 0,
        vol   = st["volume"] or 0,
        pause = st["pause"] and true or false,
        mute  = st["mute"] and true or false,
        ppos  = st["playlist-pos"],
        pcount = st["playlist-count"],
    }
end

local function state()
    local st = { ok = true }
    local k = keybd({ cmd = "state" }, 1500)
    if k and k.ok then
        st.focus = k.focus
        st.focus_why = k.focus_why
        st.keys = k.keys
        st.learn = k.learn
        st.keybd_up = true
    else
        st.keybd_up = false
    end
    local m, merr = media_state()
    if m then
        st.music = m
        -- keybd 的 focus 靠 800ms 内的探测缓存，偶尔回空；
        -- 有 mpv 在播就能确定焦点是 music，这里兜个底给页面显示。
        if not st.focus then st.focus = "music"; st.focus_inferred = true end
    else
        st.music_err = merr
    end
    reply(st)
end

-- ---------------------------------------------------------------- /api/key

local MAX_REPEAT = 8

local function do_key()
    local b = body_json()
    local name = tostring(b.name or "")
    if not KEYS[name] then
        return reply({ ok = false, error = "key not allowed: " .. name }, 400)
    end
    local count = math.floor(tonumber(b.count) or 1)
    if count < 1 then count = 1 end
    if count > MAX_REPEAT then count = MAX_REPEAT end
    local last
    for _ = 1, count do
        last = keybd({ cmd = "key", name = name, value = 1 }, 2500)
        if not last then break end
    end
    if not last then
        return reply({ ok = false, error = "keybd 无应答（keybd 进程没在跑？）" }, 503)
    end
    reply({ ok = true, key = name, count = count, keybd = last })
end

-- --------------------------------------------------------------- /api/send
--
-- 往 VT 上的 lite 敲字：lite 在 tty1（fbterm 的 pty 上游），外部没法直接写它的
-- stdin（那是 fbterm 的 ptmx 对端，不在我们手里）。能用的只有 TIOCSTI——把字符
-- 塞进 tty 的输入队列，fbterm 读出来再转发给 lite，等价于本地敲键盘。
--
-- 代价是这个 ioctl 被内核当成「安全后门」，6.2 之后要 legacy_tiocsti=1 且调用者
-- 有 CAP_SYS_ADMIN（nginx worker 是 root，盒子上 legacy_tiocsti 已开）。
-- 发不出去就明确报原因，别静默成功。

local TIOCSTI = 0x5412                     -- asm-generic（aarch64/x86 同值）

local ffi = require "ffi"
pcall(ffi.cdef, [[
    int open(const char *pathname, int flags, ...);
    int close(int fd);
    int ioctl(int fd, unsigned long request, ...);
]])

-- 逐字节 TIOCSTI。第三参数是**指针**（内核 get_user(ch, p)），不是字符值：
-- 早先直接 cast("char", byte) → get_user 从那个小地址取字节 → EFAULT，误报成内核没开 legacy_tiocsti。
local function inject(fd, s, one)
    local sent = 0
    for i = 1, #s do
        one[0] = s:byte(i)
        if ffi.C.ioctl(fd, TIOCSTI, one) < 0 then
            return nil, "TIOCSTI 失败 errno=" .. tostring(ffi.errno())
                       .. "（EPERM=没权限，EFAULT=参数错）", sent
        end
        sent = sent + 1
    end
    return sent
end

local function sh(line)
    local p = io.popen(line .. " 2>/dev/null")
    if not p then return "" end
    local out = p:read("*a") or ""
    p:close()
    return out
end

-- 从一批 pid 里挑第一个 stdin 真是 tty 的（pts/N 或 ttyN）。
-- pgrep -f 会匹配到 io.popen 自己的 sh（命令行里带着同样的串），
-- 所以不能只取 match("%d+") 的第一个，必须按 fd/0 是不是 tty 过滤。
local function pick_tty(pat)
    local raw = sh("pgrep -f '" .. pat .. "'")
    local diag = { (raw:gsub("%s+$", ""):gsub("\n", ",")) }
    for pid in raw:gmatch("%d+") do
        local tty = sh("readlink /proc/" .. pid .. "/fd/0"):gsub("%s+$", "")
        diag[#diag + 1] = pid .. "=" .. tty
        if tty:match("^/dev/pts/%d+$") or tty:match("^/dev/tty%d+$") then
            return pid, tty, table.concat(diag, " | ")
        end
    end
    return nil, nil, table.concat(diag, " | ")
end

-- 找可注入的目标 tty。
--
-- ① 首选 lite 自己的 stdin：fbterm 里跑就是 /dev/pts/N，直跑就是 /dev/ttyN。
--    注入 pts 的 slave 侧，字符直接进 lite 的输入队列——不再依赖 fbterm 帮忙转发，
--    少一环就少一个静默丢字符的地方。
-- ② 退回 fbterm 的 stdin（lite 刚起、还没 exec 到 luajit 的窗口期）。
-- ③ 两个都没有 → lite 压根不在跑，注入只会堆在没人读的队列里，必须报错而不是
--    假 ok（早先就是这样：curl 回 ok:true，但队列没人读，lv 屏幕上什么都没发生）。
local function lite_tty()
    local pid, tty, d1 = pick_tty("lua/main.lua")
    if pid then return tty, nil, pid, "lite", d1 end
    local pid2, tty2, d2 = pick_tty("fbterm")
    if pid2 then return tty2, nil, pid2, "fbterm", d2 end
    return nil, "lite 没在跑（VT 上既没有 lua/main.lua 也没有 fbterm），"
             .. "字符会堆进没人读的队列，所以没发——先把 lite 打开再发"
             .. "［pgrep lite=" .. tostring(d1) .. " fbterm=" .. tostring(d2) .. "］", nil, nil
end

-- ------------------------------------------- 没人接就先把 lite 拉起来（/api/send）
--
-- 遥控「返回」把 lite 退掉之后，H5 再发指令原来只回 409「lite 没在跑」：
-- 用户在手机上发一句，屏幕上什么都不发生，看上去就是"远程遥控坏了"。
-- 这里不再要求用户先去桌面点图标——找不到可注入的 tty 就先把 lite 起回来，
-- 等它真的在读 stdin 了再注入。
--
-- 为什么借桌面的手起，而不是自己 setsid /root/lite.sh：
--   lite.sh 要 openvt 占 VT1、还要把 fbcon 绑回来（给 tty 撑字形）。桌面此刻
--   仍握着 DRM master 在画自己那层界面，直接起就是两边抢主 plane —— 桌面一直
--   压在上面，现象是"指令发出去了，屏幕上没反应"。走桌面的 app 通道
--   （click open.lite）它会先 suspend 让出 master、绑 fbcon 再起 lite.sh，
--   lite 退出后自己 resume，跟用户手点桌面上那个「lite」图标完全同一条路。
pcall(ffi.cdef, [[
struct lite_timespec { long tv_sec; long tv_nsec; };
int nanosleep(const struct lite_timespec *req, struct lite_timespec *rem);
]])

local function nap(ms)
    local ts = ffi.new("struct lite_timespec")
    ts.tv_sec = math.floor(ms / 1000)
    ts.tv_nsec = (ms % 1000) * 1000000
    ffi.C.nanosleep(ts, nil)
end

local function launch_lite()
    local pong = line_req(DESKTOP, { cmd = "ping" }, 1000)
    if not pong or not pong.ok then
        -- 桌面没在跑：没人和 lite.sh 抢 master，自己 detached 起就行
        -- 入口以 /opt/desktop/deploy/lite.sh 为准（deploy-opt.sh 会在盒上把
        -- /root/lite.sh 软链过去，两份历史路径都能起，别写死其中一份）。
        sh([[setsid sh -c 'L=/root/lite.sh; [ -x "$L" ] || L=/opt/desktop/deploy/lite.sh; exec "$L"' </dev/null >>/tmp/lite-tty.log 2>&1 &]])
        return "spawn"
    end
    local r = line_req(DESKTOP, { cmd = "click", id = "open.lite" }, 2000)
    if r and r.ok then return "open.lite" end
    -- 桌面停在某个目录/预览里，列表里就没有 lite 这一项：先回首页再点。
    -- 必须显式 goto "home:"（虚拟首页，lite 图标就在这），不能 args={}：
    -- 空参数走 cfg.start_dir，而它可能是 /run/desktop-start 记下的 NAS 目录
    -- （实测停在 dav:.../S11），回首页后仍然没有 lite → 永远「没有 lite」。
    local why = (r and r.error) or "no reply"
    line_req(DESKTOP, { cmd = "call", fn = "app.goto", args = { dir = "home:" } }, 3000)
    nap(400)
    r = line_req(DESKTOP, { cmd = "click", id = "open.lite" }, 2000)
    if r and r.ok then return "open.lite(home)" end
    return nil, ("open.lite 被拒（%s），回首页后重试：%s")
        :format(why, tostring(r and r.error or "no reply"))
end

-- 等 lite 的 stdin 变成真 tty；起 pty + lua 初始化一共几秒，给足 25s
local function wait_lite(ms)
    local waited = 0
    while true do
        local tty, _, pid = lite_tty()
        if tty then
            -- 抓到 pid 到 TUI 真正开读之间还有一小段（fbterm 起 pty 那几百毫秒）
            nap(700)
            local tty2, _, pid2 = lite_tty()
            return tty2 or tty, pid2 or pid
        end
        if waited >= ms then return nil end
        nap(200)
        waited = waited + 200
    end
end

local function do_send()
    local b = body_json()
    local text = tostring(b.text or "")
    if text == "" then return reply({ ok = false, error = "text 为空" }, 400) end
    if #text > 300 then return reply({ ok = false, error = "太长（>300 字节）" }, 400) end
    -- 换行/控制字符一律拒绝：注入是靠逐字节敲进队列，行内不许夹带
    if text:find("[%c]") then
        return reply({ ok = false, error = "text 里有控制字符（换行请用 enter 参数）" }, 400)
    end
    local tty, err, lpid, via = lite_tty()
    local launched
    if not tty then
        -- 没人接收：先把 lite 起回来，再注入（见上面 launch_lite 的注释）
        local why
        launched, why = launch_lite()
        if not launched then
            return reply({ ok = false, error = "lite 没在跑，也起不来：" .. tostring(why) }, 502)
        end
        tty, lpid = wait_lite(25000)
        if not tty then
            return reply({ ok = false, launched = launched,
                error = "已经让桌面起 lite（" .. launched .. "），但 25s 内没等到它的 tty" }, 504)
        end
        via = "lite(新起)"
    end

    local O_WRONLY, O_NOCTTY = 1, 0x100
    local fd = ffi.C.open(tty, O_WRONLY + O_NOCTTY)
    if fd < 0 then
        return reply({ ok = false, error = "打不开 " .. tty .. "（worker 不是 root？）" }, 500)
    end

    local one = ffi.new("char[1]")

    -- 只发正文 + 回车。这里**不许**夹带 ESC：lite 在电视端是 LITE_ESC_QUIT=1
    -- 起的，空闲（输入框空、没有在跑的进程）时 ESC 就是退出键，先来一个 ESC
    -- 等于每发一条指令就替用户按一次遥控「返回」，lite 直接退掉、字符堆进没人
    -- 读的队列，屏幕上看什么都没发生。
    local payload = text .. ((b.enter == false) and "" or "\r")
    local sent, cerr, partial = inject(fd, payload, one)
    if not sent then
        ffi.C.close(fd)
        return reply({ ok = false, error = cerr, tty = tty, sent = partial }, 500)
    end
    ffi.C.close(fd)

    -- 注入是「进了队列就算成功」，但看不见 ≠ 没执行。这里尽量给一个准的可见性提示：
    --   ttyN  → 直接比 active VT
    --   pts/N → fbterm 在跑、且它所在的 VT 就是 active，才算看得见
    local active = sh("cat /sys/class/tty/tty0/active"):gsub("%s+$", "")   -- 形如 tty1
    local visible
    if tty:match("^/dev/tty%d+$") then
        visible = (("/dev/" .. active) == tty)
    else
        local fpid = sh("pgrep -x fbterm"):match("%d+")
        if fpid then
            local vt = sh("readlink /proc/" .. fpid .. "/fd/0"):gsub("%s+$", "")
            visible = (vt == "/dev/" .. active)
        else
            visible = false
        end
    end
    -- 执行过程要从「这条指令之后」开始拉：此刻最新会话的末尾位置就是游标
    local okf, feed = pcall(require, "feed")
    local cur = okf and feed.cursor() or { file = "", off = 0 }
    reply({ ok = true, tty = tty, via = via, lite_pid = lpid, sent = sent,
            launched = launched, foreground = visible, active = active,
            feed = cur })
end

-- -------------------------------------------------------------- /api/media

-- 语义动作 → mpv 命令（白名单写死，页面不能发任意 IPC）
local MEDIA = {
    toggle = { { "cycle", "pause" } },
    pause  = { { "set", "pause", true } },
    resume = { { "set", "pause", false } },
    next   = { { "playlist-next", "force" } },
    prev   = { { "playlist-prev", "force" } },
    mute   = { { "cycle", "mute" } },
    stop   = { { "stop" } },
}

local function do_media()
    local b = body_json()
    local a = tostring(b.action or "")
    local cmds = MEDIA[a]
    if a == "volup" then cmds = { { "add", "volume", 5 } } end
    if a == "voldn" then cmds = { { "add", "volume", -5 } } end
    if a == "seek" then
        local d = tonumber(b.delta) or 10
        if d > 120 then d = 120 elseif d < -120 then d = -120 end
        cmds = { { "seek", d, "relative" } }
    end
    if a == "volume" then
        local v = tonumber(b.value) or 50
        if v < 0 then v = 0 elseif v > 130 then v = 130 end
        cmds = { { "set", "volume", v } }
    end
    if a == "sel" then
        local dir = tostring(b.dir or "up")
        if dir ~= "up" and dir ~= "down" and dir ~= "play" then
            return reply({ ok = false, error = "dir 只认 up/down/play" }, 400)
        end
        cmds = { { "script-message", "music-select", dir } }
    end
    if not cmds then
        return reply({ ok = false, error = "unknown action: " .. a }, 400)
    end
    local res, err = mpv(cmds, 800)
    if not res then return reply({ ok = false, error = "mpv 无应答: " .. tostring(err) }, 503) end
    local first = res[1] or {}
    reply({ ok = first.error == "success", action = a, mpv = first })
end

-- --------------------------------------------------------------- /shot.png

local MPV_SHOT = "/tmp/h5-shot.jpg"

-- 外部 app（音乐/播放器占着 DRM）期间桌面不答 capture，
-- 这时让占屏的 mpv 自己截一张图（mpv 的 screenshot-to-file，不打断播放）。
local function mpv_shot()
    os.remove(MPV_SHOT)
    local res, err = mpv({ { "screenshot-to-file", MPV_SHOT, "window" } }, 2500)
    local ok = res and res[1] and res[1].error == "success"
    local f = ok and io.open(MPV_SHOT, "rb")
    if not f then return false, tostring(err or "mpv 没在放") end
    local data = f:read("*a")
    f:close()
    ngx.header["Content-Type"] = "image/jpeg"
    ngx.print(data)
    return true
end

-- 播放器（v4l2hevc 独占 DRM master）占屏时，桌面连 SDL 都起不来
-- （kmsdrm not available），它本身也没有截图命令，
-- 就直接读上屏平面（grabplane → bgr0 raw）再压成 jpg。
local function player_shot()
    local s = ngx.socket.tcp()
    s:settimeout(800)
    if not s:connect("unix:" .. PLAYER) then
        s:close()
        return false, "播放器没在跑"
    end
    s:send("status\n")
    local line = s:receive("*l")
    s:close()
    if not line or not cjson.decode(line) then return false, "播放器没应答" end

    local p = io.popen(GRAB .. " 2>&1")
    local info = p:read("*a")
    p:close()
    local w, h = info:match("fb (%d+)x(%d+)")
    if not w then return false, "抓平面失败: " .. info:gsub("%s+", " ") end

    os.remove(MPV_SHOT)
    local cmd = string.format(
        "%s -hide_banner -loglevel error -y -f rawvideo -pix_fmt %s -s %sx%s -i %s" ..
        " -vf scale=iw/2:ih/2 -q:v 4 -f mjpeg %s",
        FFMPEG, pixfmt(), w, h, PLANE, MPV_SHOT)
    local q = io.popen(cmd .. " 2>&1")
    local log = q:read("*a")
    q:close()
    local f = io.open(MPV_SHOT, "rb")
    if not f then return false, "转 jpg 失败: " .. log:gsub("%s+", " ") end
    local data = f:read("*a")
    f:close()
    ngx.header["Content-Type"] = "image/jpeg"
    ngx.print(data)
    return true
end

-- 终端（lite TUI）期间：桌面被 suspend、没有 mpv、也没有播放器，
-- 但 TUI 跑在 VT1 上由 fbterm 直接 mmap /dev/fb0 画字 —— 画面就在 fb0 第一页里。
-- 所以第四条回退是直接 dd 一屏 fb0 再压 jpg，不经过任何 IPC。
local FB0 = "/dev/fb0"
local FBRAW = "/tmp/h5-fb.raw"

local function read_line(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local v = f:read("*l")
    f:close()
    return v
end

local function fb_shot()
    local mode = read_line("/sys/class/graphics/fb0/modes") -- U:2560x1440p-0
    local w, h = (mode or ""):match("(%d+)x(%d+)")
    local stride = tonumber(read_line("/sys/class/graphics/fb0/stride") or "")
    local bpp = tonumber(read_line("/sys/class/graphics/fb0/bits_per_pixel") or "") or 32
    if not (w and h and stride and stride > 0) then return false, "没有 fb0 的 mode/stride" end
    w, h = tonumber(w), tonumber(h)
    local bypp = math.floor(bpp / 8)
    -- stride 小于一行像素说明估错了，退回 w*bypp，宁可不贴边也别把图拧歪
    if stride < w * bypp then stride = w * bypp end
    local pixfmt = (bpp == 16) and "rgb565le" or "bgra"

    os.remove(FBRAW)
    local p = io.popen(string.format("dd if=%s of=%s bs=%d count=%d 2>&1", FB0, FBRAW, stride, h))
    local dlog = p:read("*a")
    p:close()

    os.remove(MPV_SHOT)
    local cmd = string.format(
        "%s -hide_banner -loglevel error -y -f rawvideo -pix_fmt %s -s %dx%d -i %s" ..
        " -frames:v 1 -q:v 4 -f mjpeg %s",
        FFMPEG, pixfmt, w, h, FBRAW, MPV_SHOT)
    local q = io.popen(cmd .. " 2>&1")
    local log = q:read("*a")
    q:close()
    local f = io.open(MPV_SHOT, "rb")
    if not f then
        return false, "读 fb0 失败: " .. (dlog .. " " .. log):gsub("%s+", " ")
    end
    local data = f:read("*a")
    f:close()
    if #data < 512 then return false, "fb0 是黑的（" .. #data .. " 字节）" end
    ngx.header["Content-Type"] = "image/jpeg"
    ngx.print(data)
    return true
end

local function shot()
    ngx.header["Cache-Control"] = "no-store"
    -- 先 ping：桌面在外部 app（mpv/播放器/阅读器）期间只答 ping/brief/state，
    -- call app.capture 会被忽略，这里要区分「桌面没跑」和「被外部 app 占着」。
    local pong, perr = line_req(DESKTOP, { cmd = "ping" }, 800)
    if not pong or not pong.ok then
        local ok1, e1 = mpv_shot()
        if ok1 then return end
        local ok2, e2 = player_shot()
        if ok2 then return end
        -- 最后一条：终端（lite TUI）跑在 VT1 上，只有 fb0 里有画面
        local ok3, e3 = fb_shot()
        if ok3 then return end
        ngx.status = 503
        ngx.header["Content-Type"] = "application/json; charset=utf-8"
        ngx.print(cjson.encode({
            ok = false,
            -- 原因分开写，别把 mpv 的错算到桌面上（以前就串了）
            error = "抓不到屏：桌面没应答（" .. tostring(perr) .. "）；mpv 没在放（" ..
                tostring(e1) .. "）；播放器没跑（" .. tostring(e2) ..
                "）；fb0 取不到（" .. tostring(e3) .. "）",
        }))
        return
    end
    local r = line_req(DESKTOP, { cmd = "call", fn = "app.capture" }, 2500)
    if not r or not r.ok then
        -- 桌面活着但被外部 app 占着（音乐/播放器/阅读器），照样两条回退
        local ok1 = mpv_shot()
        if ok1 then return end
        local ok2 = player_shot()
        if ok2 then return end
        if fb_shot() then return end
        ngx.status = 503
        ngx.header["Content-Type"] = "application/json; charset=utf-8"
        ngx.print(cjson.encode({
            ok = false,
            error = "外部 app 正在占用屏幕（音乐/播放器/阅读器），抓屏只在桌面可用",
        }))
        return
    end
    local f = io.open(SHOT, "rb")
    if not f then
        ngx.status = 503
        ngx.header["Content-Type"] = "application/json; charset=utf-8"
        ngx.print(cjson.encode({ ok = false, error = "截图文件不存在" }))
        return
    end
    local data = f:read("*a")
    f:close()
    ngx.header["Content-Type"] = "image/png"
    ngx.print(data)
end

-- --------------------------------------------------------------- dispatch

function M.dispatch()
    local uri = ngx.var.uri
    if uri == "/api/state" then return state() end
    if uri == "/api/key" then
        if ngx.req.get_method() ~= "POST" then return reply({ ok = false, error = "use POST" }, 405) end
        return do_key()
    end
    if uri == "/api/media" then
        if ngx.req.get_method() ~= "POST" then return reply({ ok = false, error = "use POST" }, 405) end
        return do_media()
    end
    if uri == "/api/feed" then
        -- 只读：把 lite 的会话 JSONL 从 off 往后读成增量事件（见 feed.lua）
        return require("feed").api(reply)
    end
    if uri == "/api/send" then
        if ngx.req.get_method() ~= "POST" then return reply({ ok = false, error = "use POST" }, 405) end
        return do_send()
    end
    return reply({ ok = false, error = "unknown api: " .. uri }, 404)
end

function M.shot() return shot() end

return M

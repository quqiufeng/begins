-- desktop/main.lua — 桌面入口：遥控导航 + 打开文件 + 自动化口
--
-- 结构照 reader 的自动化架构：
--   一帧 = poll 事件 → 处理按键/自动化请求 → 绘制 → present
--   外部用 json 一行一个请求走 unix socket（DESKTOP_SOCK），
--   客户端（我会在桌面里跑的自动化脚本 / 我自己的 shell）可以：
--     state / click <id> / key <NAME> / call app.capture {"path":..}
--
-- 遥控语义：
--   左右     相邻项，上下  换行同列，上下翻页键  整屏翻
--   OK/ENTER 进目录 / 开图片预览 / 交外部 app 打开书或片
--   BACK/ESC 返回上级（到顶就停在原地）；外部 app（播放器/阅读器）跑着时
--            返回 = 收掉它回桌面，播放电影按返回就是退出播放
--
-- 用法：
--   luajit main.lua                    # 真机（kmsdrm 全屏）
--   SDL_VIDEODRIVER=dummy luajit main.lua

package.path = "./?.lua;../?.lua;" .. package.path

local ffi = require("ffi")
local cfg = require("config")
local theme = require("ui.theme")
local sdl = require("ffi.sdl2")
local img = require("ffi.sdl2_image")
local ttf = require("ffi.sdl2_ttf")
local txt = require("ui.text")
local icons = require("ui.icons")
local grid = require("ui.grid")
local chrome = require("ui.chrome")
local preview = require("ui.preview")
local powerdlg = require("ui.powerdlg")
local window = require("ui.window")
local FS = require("core.fs")
local launcher = require("core.launcher")
local QR = require("core.qr")
local hotplug = require("core.hotplug")
local automation = require("core.automation")
local png = require("util.png")
local json = require("util.json")
local peer = require("core.peer")
local semantic = require("core.semantic")

local bit = require("bit")
local floor, min, max = math.floor, math.min, math.max

-- ---------- 日志 ----------

local logf
do
	local f = io.open(cfg.log, "ab")

	if f then
		logf = function(s)
			f:write(("[%s] %s\n"):format(os.date("%H:%M:%S"), s))
			f:flush()
		end
	else
		logf = function() end
	end
end

-- ---------- 对象 ----------

local win = window.new(cfg, sdl, ttf)
local fs = FS.new(cfg, { start = cfg.start_dir })
local ico = icons.new(cfg, sdl, img)
local g = grid.new(cfg, theme, ttf, txt, img, ico, sdl)
local bar = chrome.new(cfg, theme, ttf)
local pv = preview.new(cfg, sdl, img, ttf)
local launcher_ = launcher.new(cfg, win, bar)
local pdlg = powerdlg.new(cfg, sdl, ttf, theme)

-- 外部 app（阅读器/播放器）抢 KMS 走的是 window:suspend() → 销毁 renderer +
-- quit_video()，回来 resume() 建的是**新** renderer：旧纹理全部作废。
-- 缩略图和图标都是按 renderer 缓存纹理的，不在这里丢引用的话，回来以后
-- tex_size 返回 0，图标就永久只剩文字徽章（123 上开完阅读器就变成这样）。
-- 二维码全屏视图的纹理也挂在 renderer 上，同理只能丢引用不能 destroy。
local qr_on, qr_tex, qr_src = false, nil, nil
win.hooks.before_suspend = function()
	g:clear_thumbs(false)
	ico:clear(false)
	pv:clear_tex(false)
	qr_tex = nil
end

-- fbcon 从桌面起来就解绑，一直不 bind 回去。
-- 每次「解绑 → 子进程 modeset → 退出 rebind」都是一次 CRTC 模式跳变
-- （fbcon 自己的 1080p ↔ 桌面的 4K），HDMI 跟着退锁两次，电视就弹
-- 「当前信号信息」黄条。桌面是常显进程，控制台文本没有意义，
-- 解绑一次到底，整条链再也不会让 HDMI 重新锁存。
-- 要命令行：echo 1 > /sys/class/vtconsole/vtcon1/bind
local fbcon = require("util.fbcon")

fbcon.hold()
-- 开机时若 VT1 上还有上次留下的 lite（fbterm 直接 mmap /dev/fb0 画字），
-- 它会在任何 master 空档里把整屏刷成 lite —— 用户看到的就是「点开什么都
-- 显示 lite」。桌面持有显示器期间一律先冻住，进 VT1 时再由 launcher 解冻。
fbcon.term_pause()
-- 顺手把开机时残留在 /dev/fb0 里的 tty1 文本换成壁纸：
-- 之后释放 DRM master 的空档里露出来的是壁纸，不是命令行。
fbcon.wall(nil, theme.bg)
-- 语义状态：把 fs/preview/播放器/reader 的现场汇总成 state 里的文字
local sem = semantic.new(cfg, fs, pv, launcher_)
local auto

-- ---------- 热插拔（U 盘）----------
-- cfg.roots 是"切根"的候选列表：NAS → 本机 → 每个挂上的 U 盘。
-- base_roots 存一份静态的（NAS/home），U 盘进出时在它上面重算，不能就地改基数。
local base_roots = {}
local hp -- 前向声明：下面的 on_change 闭包里要用到
local rescan
local toast -- 同理：下面 on_change 里先 toast 再 rescan，不声明就变成全局 nil 调用

for i, r in ipairs(cfg.roots) do base_roots[i] = r end

local function refresh_roots()
	local roots = {}
	-- 已挂上的 U 盘：既进"根"（TAB 切换），也进首页图标（core/fs.lua 的
	-- app_items 读 cfg.usb_vols，没盘就是空表，图标自然不出现）
	local vols = hp and hp:list() or {}

	for i, r in ipairs(base_roots) do roots[i] = r end
	for _, v in ipairs(vols) do
		roots[#roots + 1] = { path = v.mnt, label = v.label, kind = "usb" }
	end
	cfg.roots = roots
	cfg.usb_vols = vols
end

hp = cfg.usb.enabled and hotplug.new(cfg, {
	root = cfg.usb.root, rw = cfg.usb.rw, all = cfg.usb.all,
	on_change = function(kind, v)
		refresh_roots()
		local name = v.label or v.mnt

		if kind == "add" then
			logf(("U 盘挂上 %s → %s"):format(v.dev, v.mnt))
			toast(("U 盘 %s 已就绪（桌面图标）"):format(name), 3)
			-- 正停在首页：立刻把 U 盘图标画出来
			if fs.dir == cfg.home_dir then rescan() end
			-- 正停在挂载点父目录（/media）上：直接刷新，新盘立刻出现在网格里
			if fs.dir == v.mnt or fs.dir == (v.mnt:match("^(.*)/[^/]+$") or v.mnt) then
				rescan()
			end
		else
			logf(("U 盘拔了 %s"):format(v.dev))
			toast(("U 盘 %s 已移除"):format(name), 3)
			if fs.dir == cfg.home_dir then rescan() end
			-- 正在看被拔走的盘：退回起始目录，别留在空气里
			if fs.dir == v.mnt or fs.dir:sub(1, #v.mnt + 1) == v.mnt .. "/" then
				fs:scan(cfg.start_dir)
				layout()
			else
				rescan()
			end
		end
	end,
}) or nil

refresh_roots()

local wl_host_gone = false   -- sway 把我们的客户端窗拆掉了（QUIT），待回收
local running = true
-- 让出显示器但不退出进程：外部 app（播放器/阅读器）要独占 KMS 时，
-- 桌面 win:suspend() 放掉 DRM master，进程和全部状态保留，主循环继续跑
-- （自动化口照常应答），回来 view.restore 重新开窗。
-- 这样不必 systemctl stop desktop —— 停服务会把进程连目录/纹理/字号一起丢掉。
local yielded = false
-- 前向声明：wx_alive 定义在文件后半（跟着 wx_hide/wx_show 那段），但「点微信
-- 图标」那条路（open_item）在前半就要用它判「会话还在不在」—— 以前那里写的是
-- `not win.ren and vt_read()`，改 wayland 之后桌面在会话里也有窗（是 sway 的
-- 客户端），`win.ren` 不再能代表「微信在不在屏上」，所以判据换成进程。
local wx_alive
-- 前向声明：微信会话的「切 VT 隐藏 / 切回」在下面（要依赖 win 和 yield/restore），
-- open_current 在它们之前就要能调，所以先占位、定义处用赋值。
local wx_hide, wx_show, vt_read
-- 前向声明：swaymsg 定义在 wx_hide 那一段（858 行附近），open_item 在它之前就要用
-- （lite 会话期改成「切到 sway 里那格」而不是 chvt VT1）。
local swaymsg, sway_sock
local dirty = true
local last_clock = ""
local need_scan = true

-- 注意：上面 on_change 在 145 行之前就调用 toast，所以这里必须是给前向声明的
-- local 赋值，写成 "local function toast" 会让 on_change 里的 toast 变成全局 nil
toast = function(msg, sec, color) bar:toast(msg, sec, color); dirty = true end

local last_cols

-- 前向声明：上面 U 盘拔除那段（看正被拔走的盘 → fs:scan + layout()）比这里先写，
-- 不声明就是读全局 nil，拔盘那一刻会报 attempt to call global 'layout'。
local layout

layout = function()
	if not win.ren then return end
	g:layout(win.W, win.H)
	sem.info = { theme = theme.name, cols = g.cols, rows = g.rows }
	-- 列数变了（首次布局 / 换分辨率）→ 首页那一行「能放几格」也变了，
	-- 必须重扫：app_items 是按 cfg.home_cols 截断并贴「更多」的，
	-- 不重扫就会停在上一屏列数算出来的旧截断上（9 格 vs 10 格差一格）。
	if g.cols ~= last_cols then
		last_cols = g.cols
		if fs.dir == cfg.home_dir or FS.is_apps(cfg, fs.dir) then need_scan = true end
	end
	dirty = true
end

-- 最近一次交出去的外部 app（reader/player）：前台语义靠它 + launcher_:busy()
local last_open = nil

-- 二维码（设置 8080 /qr_code、遥控 8081 /qr.png）**全是现取的**：桌面不再
-- 预生成任何 qr.png，也不在起桌时批量拉——点开哪格就问哪格，图标第一次画到时
-- 也现取一次（ui/icons.lua::path 走同一个 core/qr.lua）。
-- 关键：图标与弹窗用**同一个 URL、同一份字节**，取完顺手把图标纹理作废，
-- 下一帧重画就是同一张码（扫图标 = 扫弹窗，不会一格指 8080 一格指 8081）。
local function fetch_qr(kind)
	local src, err = QR.get(cfg, kind, true)

	if not src then return nil, err end
	ico.cache[kind], ico.fail[kind] = nil, nil
	return src
end

-- ---------- 显示器轮转：桌面也是一个 app（2026-12-12 用户口径） ----------
-- 「大家地位一样，轮到谁谁独占显示器；但只要有非桌面 app 返回，桌面就接管。」
-- 落到代码就是两条：
--   1) 谁在跑谁持 DRM master —— 起 app 时桌面 yield（launcher:run 里已经这么做），
--      app 进程结束，master 必然被内核收回，桌面 resume 就一定能上屏。这条是保证。
--   2) app「返回」= 交回显示器，**但不拆会话**：切走 sway 的 VT，内核会对这张卡上
--      所有 client 强制 dropmaster（/sys/kernel/debug/dri/0/clients 的 master 列
--      从 y 变 n，sway 与替它握卡的 seatd 一起变 n），等那一列真变 n 才建窗口上屏。
--      再点图标：拆掉桌面窗口 → 切回那条 VT → seatd 收到 VT 事件转给 libseat →
--      sway 重新 acquire master，微信画面原样回来（进程一直活着，不重启不重登）。
-- 历史坑：曾按「seatd 替 sway 握 master、VT 切换通知不到它、chvt 之后 master 仍是 y」
-- 的观测写了"拿不到就 swaymsg exit"，那条观测是错的（12-12 复核 master 确实变 n，
-- seatd 装了 SIGUSR1/SIGUSR2 handler 负责把 VT 事件转给合成器），别再照着加 killed 分支。
local VT_FILE = "/tmp/desktop-wx-vt"

-- 当前前台 VT。open_current 起微信用它记下「会话占哪条 tty」，而 open_current
-- 定义在文件更前面 —— 这一整段（VT_FILE/vt_active/vt_switch/vt_read/vt_write）
-- 都必须待在 open_current 之前。放到后面会变成读全局 = nil，一点微信就报
-- 「attempt to call global 'vt_active'（a nil value）」，微信根本起不来。
local function vt_active()
	local f = io.open("/sys/class/tty/tty0/active")

	if not f then return nil end
	local s = f:read("*a") or ""

	f:close()
	return tonumber(s:match("tty(%d+)"))
end


local function vt_switch(n)
	local rc = os.execute(("chvt %d"):format(n))

	return rc == 0 or rc == true
end

vt_read = function()
	local f = io.open(VT_FILE)

	if not f then return nil end
	local n = tonumber((f:read("*a") or ""):match("%d+"))

	f:close()
	return n
end

local function vt_write(n)
	local f = io.open(VT_FILE, "w")

	if not f then return end
	f:write(tostring(n))
	f:close()
end

local function open_current()
	local item = fs:current()

	if not item then toast("没有可打开的文件"); return end
	-- 记下这次交出去打开的东西：运行期间 state 要能回答"前台是谁、在放哪一部"
	if item.kind == "ebook" then
		last_open = { app = "reader", file = item.name, path = item.path, ts = os.time() }
		sem.last_open = last_open
	elseif item.kind == "video" or item.kind == "audio" then
		last_open = { app = "player", file = item.name, path = item.path, ts = os.time() }
		sem.last_open = last_open
	end
	-- 微信会话已经起着、只是被「返回」藏到自己的 VT 上了：点一下就把屏幕切回去，
	-- 不起新进程（wx-session.sh 的单实例锁会直接 exit 0，屏幕上什么都不会发生）。
	if item.kind == "wechat" and wx_alive() then
		local r = wx_show()

		if r.ok then
			last_open = { app = "wechat", file = item.name, path = item.path, ts = os.time() }
			sem.last_open = last_open
			return
		end
		toast(tostring(r.error or "切回微信失败"), 3, theme.warn)
	end
	-- 起微信之前把「会话将要占的那条 VT」写下来：wx-session 抢的就是当前前台。
	-- 不写这个，wx_show 只能靠猜哪条 tty 是 sway 的（sway 走 seatd，进程没 tty）。
	if item.kind == "wechat" then
		local v = vt_active()

		if v then vt_write(v) end
	end
	-- lite 终端同理（常驻三件套：桌面 / 微信 / lite）：会话活着时 VT1 被 sway 的
	-- 主 plane 盖着，lite.sh 那套 chvt+fbterm 上去就是**黑屏**（实测点 lite 后整屏
	-- 空白，只有鼠标）。能看见的 lite 只有 sway 自己那格 foot（lite-pane.service，
	-- 跟微信并排）。所以会话期点 lite = 确认侧栏在跑 + 切到它那格 workspace，
	-- 返回照旧走 wx.hide 切回 desk —— 零重启、零 VT 争抢。
	if item.kind == "term" and wx_alive() then
		local sock = sway_sock()
		local pane_ok = false

		if sock then
			local p = io.popen(("runuser -u box -- env XDG_RUNTIME_DIR=/run/user/1000 SWAYSOCK=%s swaymsg -t get_tree 2>/dev/null"):format(sock))
			local tree = p and p:read("*a") or ""

			if p then p:close() end
			pane_ok = tree:find('"app_id": "lite"', 1, true) ~= nil
		end
		if not pane_ok then
			logf("lite 侧栏不在树里，重起 lite-pane.service")
			os.execute("systemctl restart lite-pane.service >/dev/null 2>&1")
			ffi.C.usleep(1200000)
		end
		local ok, err = swaymsg("workspace 1")

		-- 「轮到谁谁独占」：lite 平时是和微信并排的半屏侧栏（bridge 消息要在微信
		-- 旁边看得见），点图标进来看就是独占全屏；返回/切回微信时再撤掉。
		if ok then swaymsg("[app_id=lite] fullscreen enable") end
		if ok then
			last_open = { app = "lite", file = item.name, path = item.path, ts = os.time() }
			sem.last_open = last_open
			toast("lite 已在前台（返回 = 切回桌面，进程不退）", 3)
			if auto then auto.busy = false end
			return
		end
		toast("切到 lite 失败：" .. tostring(err), 3, theme.warn)
	end
	-- 小白云（atlas）：登录只认 .env 里的 ATLAS_USER / ATLAS_PASS（盒上
	-- /opt/atlas/login.lua:76 就是这两个键）。没设置就**连进程都别起**：
	-- 它的登录是 pty 驱动的全屏 TUI，凭据缺了只会 exec 失败/卡在登录页，
	-- 屏上先黑一下再回来，看着像"点了没反应"。
	-- 所以这里**弹二维码**而不是干瘪地报一行错：手机扫码打开 8080 设置页，
	-- 在「小白云」tab 里把那套账号密码填完保存。小白云是第三方应用，账号
	-- 得先去它自己的 App 注册，盒子上没有注册入口、也不再假装能扫码注册。
	-- 桌面这边 atlas_creds() 是现读 .env 的，存完不用重启桌面，再点一次就起。
	-- 二维码现问本机 openresty 要（8080 /qr_code），内容就是
	-- http://<本机IP>:8080/ —— IP 由 nginx 侧 qr.lua 用 getifaddrs 现取，
	-- DHCP 换段也指得到这台盒子，不用重新生成文件。
	if item.kind == "atlas" and not cfg.atlas_ready() then
		local c = cfg.atlas_creds()
		local miss = {}

		if c.user == "" then miss[#miss + 1] = "账号" end
		if c.pass == "" then miss[#miss + 1] = "密码" end
		local src = fetch_qr("qr")

		if src then
			qr_on, qr_tex, qr_src = true, nil, src
			dirty = true
			toast(("小白云没设置%s：扫码开设置页填（账号在小白云 App 里注册）")
				:format(table.concat(miss, "和")), 6, theme.warn)
		else
			toast(("小白云没设置%s：去设置页填（账号在小白云 App 里注册）")
				:format(table.concat(miss, "和")), 5, theme.warn)
		end
		logf("atlas 未启动：.env 缺 ATLAS_USER/ATLAS_PASS（弹二维码指设置页）")
		if auto then auto.busy = false end
		return
	end

	local res, err = launcher_:open(fs, pv, item)
	-- 微信会话真的结束了（sway 退了）：把「挂在某条 VT 上」的记录也清掉，
	-- 否则下次点微信会去切一条已经没有会话的 VT。
	if item.kind == "wechat" then os.remove(VT_FILE) end

	-- 外部 app 回来了：解除自动化口的 busy（pump 期间只答只读查询）
	if auto then auto.busy = false end

	if res == "qr" or res == "qr_remote" then
		-- 二维码：全屏大字才扫得动（launcher 只说"这是二维码"，怎么画归 main）。
		-- 两格都现取：qr → 8080 /qr_code（设置页）、qr_remote → 8081 /qr.png
		-- （遥控页）。取不到就只弹错误，别把上一次的旧图当新的给人扫。
		local src, err = fetch_qr(res)

		if src then
			qr_on, qr_tex, qr_src = true, nil, src
			dirty = true
		else
			toast(err or "没有二维码", 4, theme.warn)
			logf("qr 失败：" .. tostring(err))
		end
	elseif res == "into" then
		-- 进目录只是 fs:enter()，全程没碰 KMS（launcher:open 对 item.dir 直接 return，
		-- 根本不跑外部命令），所以【绝对不能】suspend/resume。
		-- 老代码在这里 win:suspend()+resume()：suspend 会 SDL_DestroyWindow +
		-- quit_video，把 DRM master 放掉，fbcon 立刻合法接管、把控制台画上屏；
		-- resume 再重建窗口抢回 master。窗口期内屏幕上是命令行，而 resume 在
		-- KMSDRM 上偶发抢不到 master 就返回 false → running=false → 桌面退出，
		-- 屏幕永久停在 shell 提示符（用户报的"进目录再返回就变命令行"）。
		layout()
		dirty = true
		toast(("进入 %s"):format(fs:display_name()))
	elseif err then
		toast(err, 3, theme.warn)
		logf("open 失败：" .. tostring(err))
	else
		dirty = true
	end
end

-- 会阻塞的动作（open_current → launcher:open 要挂起桌面、一直等到播放器/阅读器退出）
-- 绝不能跑在 automation 的 poll 里：应答发不出去，keybd 等 3s 就判执行失败，
-- 然后 fallback 又把 reader 拉起来跟播放器抢屏（2026-11-18 13:08:16 那次）。
-- 一律排队，回包先落进内核缓冲，主循环下一轮再执行。
local deferred = {}

local function defer(fn, what)
	deferred[#deferred + 1] = fn
	return { ok = true, deferred = true, what = what }
end

local BLOCKING_KEYS = {
	OK = true, ENTER = true, RETURN = true, SPACE = true,
}

local function key_is_blocking(name)
	return BLOCKING_KEYS[tostring(name or ""):upper()] == true
end

-- 在根之间切换（NAS / 本机 / 每个 U 盘）。dir 是子目录时按前缀归到所属根。
local function root_index()
	for i, r in ipairs(cfg.roots) do
		if fs.dir == r.path then return i end
	end
	local best, blen = nil, -1

	for i, r in ipairs(cfg.roots) do
		local p = r.path .. "/"

		if #fs.dir >= #p and fs.dir:sub(1, #p) == p and #p > blen then
			best, blen = i, #p
		end
	end
	return best or 1
end

local function cycle_root(step)
	local roots = cfg.roots

	if #roots == 0 then return false end
	local i = root_index()
	local nxt = ((i - 1 + (step or 1)) % #roots) + 1
	local r = roots[nxt]

	if not r then return false end
	local ok, err = fs:scan(r.path)

	if not ok then toast(tostring(err), 2, theme.warn); return false end
	layout()
	toast(("→ %s（%d 个根）"):format(r.label or r.path, #roots), 2)
	return true
end

local function go_up()
	local dir, err = fs:up()

	if dir then
		layout()
		dirty = true
	elseif err then
		toast(err == "at home" and "已在桌面" or err, 1.5, theme.text_dim)
	end
end

-- ---------- HOME 连按两次 = 重启/关机 ----------
-- 遥控器上没有电源键，重启和关机都只能 ssh，沙发上做不到。约定：1.2 秒内
-- 连按两下 HOME 弹确认框（重启 / 关机 / 取消，默认落「重启」），左右换项、
-- OK 执行、BACK/ESC 关。只按一下还是原来的「回桌面」，所以不破坏既有习惯。
local HOME_DBL = 1200   -- 两次 HOME 的最大间隔（毫秒）
local home_last, home_at = nil, 0

-- action 由 ui/powerdlg 给："reboot" / "shutdown"
local function do_power(action)
	local off = (action == "shutdown")

	logf((off and "关机" or "重启") .. "：HOME 连按两次 + 确认")

	-- 先落日志、给屏幕一句话，再交给 systemd。桌面进程被打断不用管；
	-- 1 秒是留给这一帧画上屏的，sync 保证 NAS 上刚写的 memo 不丢。
	toast(off and "正在关机…" or "正在重启…", 5, theme.warn)
	dirty = true
	os.execute("nohup sh -c 'sleep 1; sync; systemctl " .. (off and "poweroff" or "reboot")
		.. "' >/dev/null 2>&1 &")
end

-- HOME = 回桌面首页（cfg.home_dir 那个虚拟目录），不是「光标挪到第一项」。
-- 之前在任意子目录按 HOME 只把选中项拉回 1，看着像没反应；要回桌面只能
-- 一路 BACK。/root/.config/desktop 里配的 home_dir 才是桌面本体。
local function go_home()
	if fs.dir ~= cfg.home_dir then
		local from = fs.dir
		local ok, err = fs:scan(cfg.home_dir)

		if not ok then toast(tostring(err), 2, theme.warn); return false end
		logf("HOME → 桌面（从 " .. tostring(from) .. "）")
	elseif fs.err or #fs.items == 0 then
		-- dir 已经是首页但 items 是空的：上一次 scan 失败（典型是点了 NAS，
		-- 而 NAS 不在线）后 self.dir 没变、items 被清空 —— 这时只说「已在桌面」
		-- 等于按键失灵，屏上那行报错永远修不好。重扫一次当场恢复。
		fs:scan(cfg.home_dir)
		logf("HOME 重扫首页（上次 scan 失败：" .. tostring(fs.err) .. "）")
	else
		-- 已经在桌面：退化成光标回第一项，按键别像失灵的
		toast("已在桌面", 1.4, theme.text_dim)
	end

	g:home(fs)
	layout()
	dirty = true
	return true
end

-- HOME 一次 = 回桌面；1.2 秒内两次 = 弹电源确认框（遥控器没电源键）
local function home_press()
	local now = sdl.ticks()

	if home_last and now - home_last <= HOME_DBL then
		home_last = nil
		pdlg:show()
		toast("连按两次 HOME：重启还是关机？", 2, theme.text_dim)
		logf("HOME 连按两次 → 电源确认框")
		dirty = true
		return true
	end
	home_last = now
	return go_home()
end

pdlg.on_confirm = do_power

function rescan()
	fs:scan(fs.dir, fs:current() and fs:current().name)
	layout()
	dirty = true
end

local APPS_VERB = { hide = true, show = true, toggle = true }

-- 图标注册表的写操作：hide / show / toggle 一格。
-- call 和 click 两条路都走这里，免得两处各写一套（隐藏后不重扫首页、
-- 或名字拼错也回 ok 这种毛病只会在其中一处出现）。
local function apps_verb(verb, name)
	local reg = cfg.appreg

	name = tostring(name or "")
	if name == "" then return { ok = false, error = "缺 name" } end

	local ok, err

	if verb == "hide" then ok, err = reg.hide(name)
	elseif verb == "show" then ok, err = reg.show(name)
	else ok, err = reg.toggle(name) end

	if not ok then return { ok = false, error = err } end
	rescan()
	return { ok = true, name = name, visible = not reg.is_hidden(name),
		hidden = reg.hidden_names(), state = fs:state() }
end

-- 一次物理按键会从几条路同时进来，入口只认第一份：
--   1) keybd 抓物理设备 → 自动化口派 nav.right
--   2) keybd 把键直通到 uinput 虚拟键盘 → sway 送给本窗口 → SDL_KEYDOWN
--   3) 上面两条的时序差被 SDL 再报一次（KEYDOWN 重复）
-- KMS 下只有第 1 条（没有合成器，直通被丢弃）；桌面改成 sway 客户端以后三条
-- 都活了，实测一次按键光标走 3 格 —— 用户看到的就是「停在音乐自己跳到下一个」。
-- 三条路彼此相差几毫秒到几十毫秒，同名键在这个窗口里 120ms 内只算一次。
-- 120ms 不会压掉连发：keybd 自己的 REPEAT_MS=220，人连点也慢于它。
local KEYDUP_MS = 120
local KEYDUP = { name = nil, at = 0 }
local function key_is_dup(name)
	local now = sdl.ticks()

	if KEYDUP.name == name and now - KEYDUP.at < KEYDUP_MS then return true end
	KEYDUP.name, KEYDUP.at = name, now
	return false
end

-- 遥控键名 → 动作。返回 true 表示已消费
local function on_key(name)
	name = tostring(name or ""):upper()
	if key_is_dup(name) then return true end

	-- 电源确认框在最上层：开着的时候一个键都不许漏到底下的网格/预览
	if pdlg.open and pdlg:key(name) then dirty = true; return true end
	-- 二维码全屏：任意键关掉。必须排在预览前面，否则 LEFT/RIGHT 会被预览吃掉
	if qr_on then qr_on = false; dirty = true; return true end
	if pv:key(name) then dirty = true; return true end
	if name == "LEFT" then g:move(fs, -1, 0)
	elseif name == "RIGHT" then g:move(fs, 1, 0)
	elseif name == "UP" then g:move(fs, 0, -1)
	elseif name == "DOWN" then g:move(fs, 0, 1)
	elseif name == "PAGEUP" or name == "CHANNELUP" then g:page(fs, -1)
	elseif name == "PAGEDOWN" or name == "CHANNELDOWN" then g:page(fs, 1)
	elseif name == "HOME" then home_press()
	elseif name == "MENU" then
		-- 遥控器 ☰ 键（实测报 KEY_3+Ctrl，keybd 派 nav.menu）：只刷新列表。
		-- 这里以前顺带 theme.cycle(1) 换配色，结果 ☰ 一按主题就变——用户以为
		-- 是"进目录/退出播放器主题自己乱变"。换色改成显式动作 nav.theme（T 键
		-- / 自动化），MENU 不再碰配色。
		rescan()
		toast("已刷新", 1.2, theme.text_dim)
		logf("MENU 刷新 dir=" .. tostring(fs.dir))
	elseif name == "FONTUP" or name == "FONTDOWN" then
		-- 字号 ±10%，落盘 theme.json（下次开桌面还是这个字号）
		local k = theme.step_scale(name == "FONTUP" and 0.1 or -0.1)

		layout()
		toast(("字号：%d%%"):format(k * 100), 2)
		logf(("字号 → %d%%"):format(k * 100))
	elseif name == "FONTRESET" then
		layout()
		toast(("字号：自动 %d%%"):format((theme.reset_scale() or 1) * 100), 2)
	elseif name == "END" then g:endk(fs)
	elseif name == "OK" or name == "ENTER" or name == "RETURN" or name == "SPACE" then
		open_current()
	elseif name == "BACK" or name == "ESC" or name == "ESCAPE" then
		-- 根在哪由 fs:up() 按路径回答（home: / roots[] / "/"），
		-- 这里不再拿 cfg.start_dir 比：它只是开机落点，不是根
		go_up()
	elseif name == "REFRESH" or name == "F5" then rescan()
	elseif name == "QUIT" or name == "EXIT" then running = false
	elseif name == "UP_DIR" then go_up()
	elseif name == "ROOTS" or name == "TAB" or name == "NEXTROOT" then
		if not cycle_root(1) then
			toast("只有这一个根", 1.5, theme.text_dim)
		end
	elseif name == "T" or name == "THEME" then
		-- 换色系：和 lite 的 12 套同一份调色板，T 循环（不改版式）
		theme.cycle(1)
		fbcon.wall(true, theme.bg) -- 底色换了，主 plane 空档里那块也跟着换
		toast(("配色：%s"):format(theme.label or theme.name), 2)
		logf("配色切换 → " .. tostring(theme.name))
	else
		return false
	end
	dirty = true
	return true
end

-- SDL scancode/keysym → 名字（真机上遥控走 keybd，这里也认键盘）
local KEYSYM = {}
do
	local K = sdl.SDLK

	for _, p in ipairs({
		{ K.LEFT, "LEFT" }, { K.RIGHT, "RIGHT" }, { K.UP, "UP" }, { K.DOWN, "DOWN" },
		{ K.RETURN, "OK" }, { K.KP_ENTER, "OK" }, { K.SPACE, "OK" },
		{ K.ESCAPE, "BACK" }, { K.BACKSPACE, "BACK" }, { K.PAGEUP, "PAGEUP" },
		{ K.PAGEDOWN, "PAGEDOWN" }, { K.HOME, "HOME" }, { K.END, "END" },
		{ K.F5, "REFRESH" }, { K.Q, "QUIT" }, { K.T, "THEME" },
		{ K.TAB, "ROOTS" },
		-- 字号：键盘上 +/-，遥控器上 C-4/C-5（keybd 派 nav.fontup/fontdown）
		{ K.PLUS, "FONTUP" }, { K.EQUALS, "FONTUP" }, { K.KP_PLUS, "FONTUP" },
		{ K.MINUS, "FONTDOWN" }, { K.KP_MINUS, "FONTDOWN" },
		{ K.F6, "FONTRESET" },
	}) do
		-- 少一项就整张表挂掉（KEYSYM[nil]），宁可跳过也别让桌面起不来
		if p[1] then KEYSYM[p[1]] = p[2] end
	end
end

-- ---------- 自动化 ----------

local function capture(path)
	path = path or "/tmp/desktop-shot.png"
	if not win.ren then return nil, "renderer 已交出（外部 app 正在跑）" end
	local W, H = win.W, win.H
	local buf = ffi.new("uint8_t[?]", W * H * 4)

	if sdl.lib.SDL_RenderReadPixels(win.ren, nil, sdl.PIXELFORMAT_ABGR8888, buf, W * 4) ~= 0 then
		return nil, "readpixels: " .. tostring(sdl.err())
	end
	local ok, err = png.save(path, W, H, buf, W * 4)

	if not ok then return nil, err end
	return path
end

-- ---------- 能力白名单 ----------
--
-- agent 的自由度 ≠ root 自由度。协议一旦通了就什么都能干，等于把 root 交出去，
-- 所以这里显式列一遍「哪些动作可以、可以到什么程度」：
--   nav.* / 方向键      可逆、无副作用 → 随便按
--   select./open.       只作用于当前目录里真实存在的条目
--   call               只有桌面自己的查询/截图 + reader/player 的自动化口，不给 shell
--   关桌面、关外部 app   默认拒绝（要开得显式 DESKTOP_ALLOW_QUIT=1）
-- 白名单的判定在 core/automation.lua（:-allowed），这里是唯一那份配置。
local CAPS = {
	cmds = {
		ping = true, list = true, state = true, brief = true, digest = true,
		click = true, key = true, call = true,
	},
	click = {
		"^nav%.[a-z]+$", "^select%.", "^open%.", "^view%.yield$", "^view%.restore$",
		-- 一句话收起/放出某格：click "app.hide.音乐"
		"^app%.hide%.", "^app%.show%.", "^app%.toggle%.",
		-- 微信会话隐藏/切回（keybd 的「返回」派 wx.hide；桌面自己点「微信」走 wx.show）
		"^wx%.hide$", "^wx%.show$",
	},
	keys = {
		LEFT = true, RIGHT = true, UP = true, DOWN = true,
		PAGEUP = true, PAGEDOWN = true, HOME = true, END = true,
		OK = true, ENTER = true, RETURN = true, SPACE = true,
		BACK = true, ESC = true, ESCAPE = true,
		REFRESH = true, F5 = true, UP_DIR = true,
		ROOTS = true, TAB = true, NEXTROOT = true,
		MENU = true, T = true, THEME = true,
		FONTUP = true, FONTDOWN = true, FONTRESET = true,
	},
	calls = {
		"^app%.capture$", "^app%.goto$", "^app%.rescan$", "^app%.size$",
		"^app%.key$", "^app%.yield$", "^app%.restore$",
		-- 图标注册表：谁在架上、谁被藏了、藏/显示（注册式，见 core/appreg.lua）
		"^app%.apps$", "^app%.hide$", "^app%.show$", "^app%.toggle$",
		"^reader%.[%w_.]+$", "^player%.[%w_.]+$",
	},
}

if cfg.allow_quit then
	CAPS.keys.QUIT, CAPS.keys.EXIT = true, true
	CAPS.click[#CAPS.click + 1] = "^view%.quit$"
	CAPS.calls[#CAPS.calls + 1] = "^app%.quit$"
end

-- reader 的 call 参数是扁平的（它按 path/page/q… 自己取字段），照它的口味拼
local function flatten_into(dst, args)
	for k, v in pairs(args or {}) do
		if type(v) ~= "table" then dst[k] = v end
	end
	return dst
end

-- 转发一条给 reader：返回它的应答表，或 nil, err（err == "absent" 就是没在跑）
local function reader_do(sub, args, timeout)
	-- 不再先 access() 判存在：直接问，省一次系统调用也省一次 TOCTOU
	-- state/ping 自己就带页码，不用再问一次 book 算 changed
	local ask = sub ~= "state" and sub ~= "ping"
	local b0

	if ask then
		sem:invalidate("book")
		b0 = sem:book()
	end
	local req

	if sub == "state" or sub == "ping" then
		req = flatten_into({ cmd = sub }, args)
	else
		req = flatten_into({ cmd = "call", fn = "reader." .. sub }, args)
	end
	local r, err = peer.req(cfg.reader_sock, req, timeout or 2500)

	if not r then return nil, err end
	if ask and type(r) == "table" then
		-- 缓存里是问之前的那一份，变化得重新问才知道，别让 TTL 把 changed 吃掉
		sem:invalidate("book")
		local b1 = sem:book()

		if b0 and b1 then
			r.changed = (b0.page ~= b1.page) or (b0.library ~= b1.library)
		end
	end
	return r
end

-- 一个门进所有能力：call "reader.next" / "reader.state" 由桌面转发给 reader 的自动化口。
-- 读（state/ping）必须当场回，否则 agent 拿不到页码；
-- 改（翻页/开书）可能慢，挂到帧末跑，别把 30fps 主循环按住两秒半。
local function reader_call(fn, args)
	local sub = fn:match("^reader%.(.+)$")

	if not sub then return { ok = false, error = "fn 用法：reader.state / reader.next" } end
	if sub ~= "state" and sub ~= "ping" then
		return defer(function()
			local _, err = reader_do(sub, args)

			if err then logf(("转发 reader.%s 失败：%s"):format(sub, tostring(err))) end
		end, "reader." .. sub)
	end
	local r, err = reader_do(sub, args, 2500)

	if not r then
		if err == "absent" then
			return { ok = false, error = "阅读器没在跑：" .. cfg.reader_sock }
		end
		return { ok = false, error = "reader 无应答：" .. tostring(err) }
	end
	return r
end

-- 播放器控制口是文本协议（status/pos/pause/…）。只放这几条：
-- 按键/seek 走 key、nav.*，这里不开一条能重开整条播放链的路。
local PLAYER_CMDS = {
	status = true, pos = true, pause = true, resume = true,
	toggle = true, mute = true, vol = true,
}

local PLAYER_HELP = "播放器只支持 player.status/pos/pause/resume/toggle/mute/vol"

local function player_call(fn, args)
	local sub = fn:match("^player%.(.+)$")

	if not sub or not PLAYER_CMDS[sub] then return { ok = false, error = PLAYER_HELP } end
	local cmd = sub

	if sub == "vol" then
		cmd = ("vol %d"):format(tonumber(args and (args.level or args.vol)) or 100)
	end
	-- 播放器的控制口只回一条命令的结果，不告诉你"到底变没变"：
	-- 改状态的那几条命令前后各问一次 status，自己算 changed。
	local mutating = sub ~= "status" and sub ~= "pos"
	local s0 = mutating and peer.text(cfg.play_sock, "status", 300) or nil
	local r, raw = peer.text(cfg.play_sock, cmd, 500)

	if not r then
		if raw == "absent" then
			return { ok = false, error = "播放器控制口不在：" .. cfg.play_sock }
		end
		return { ok = false, error = "播放器无应答：" .. tostring(raw) }
	end
	-- 播放状态变了：语义缓存里的 pos/paused 立刻作废
	if mutating then sem:invalidate("media") end
	if mutating then
		local s1 = peer.text(cfg.play_sock, "status", 300)

		if s0 and s1 then
			r.changed = (s0.paused ~= s1.paused) or (s0.mute ~= s1.mute)
				or (s0.vol ~= s1.vol)
		end
	end
	return r
end

local ACTIONS = {
	"nav.left", "nav.right", "nav.up", "nav.down", "nav.pageup", "nav.pagedown",
	"nav.home", "nav.end", "nav.ok", "nav.back", "nav.refresh", "nav.roots",
	"nav.menu", "nav.theme", "nav.fontup", "nav.fontdown", "nav.fontreset",
	"view.screenshot", "view.quit", "view.yield", "view.restore",
}

-- 让出显示器：销毁 renderer + 窗口、放掉 DRM master，进程留下继续跑。
-- 之前 suspend/restore 的调用方是 launcher:open（阻塞等外部 app 退出），
-- 这里给外部一条异步通路：谁要独占屏幕谁来要，桌面自己让，不关进程。
local function yield_display()
	-- 判据只有一条：窗口在不在。以前另记一个 yielded 布尔，两条状态能各说各话
	-- （launcher 用 screen:suspend() 拆窗口、yielded 却还是 false），
	-- 结果 restore 回一句「already」什么都不干，桌面永久没窗口。
	if not win.ren then
		yielded = true
		return { ok = true, yielded = true, already = true }
	end
	win:suspend()
	yielded = true
	logf("让出显示器（进程保留，后台继续跑）")
	return { ok = true, yielded = true, w = win.W, h = win.H }
end

local function restore_display()
	if win.ren then
		yielded = false
		return { ok = true, yielded = false, already = true }
	end
	local ok, err = win:resume()

	if not ok then
		-- 窗口其实**没**回来，yielded 必须保持 true。
		-- 老代码这里写 yielded=false（注释是"别装死"），可窗口是空的：
		-- 下一次 restore 直接命中 `if not yielded` 分支回 already，
		-- 于是桌面再也拿不回显示器，只能重启服务（用户报的"必须重起"）。
		yielded = true
		logf("收回显示器失败：" .. tostring(err))
		return { ok = false, yielded = true, error = tostring(err) }
	end
	yielded = false
	theme.fit(win.H)
	layout()
	dirty = true
	logf(("显示器已收回 %dx%d"):format(win.W, win.H))
	return { ok = true, yielded = false, w = win.W, h = win.H }
end


-- 当前 DRM master 是谁：读 debugfs 的 master 列，返回 {"sway(3566)", "seatd(412)"}。
-- 判「sway 到底放没放屏」只能看这个——SDL_Init 成功只说明拿得到 device，
-- 不说明 scanout 归你（13:29 那次就是 SDL_Init 成功、屏上还是微信）。
local function dri_master()
	local f = io.open("/sys/kernel/debug/dri/0/clients")

	if not f then return nil end
	local out = {}

	for line in f:lines() do
		local comm, pid, master = line:match("^%s*(%S+)%s+(%d+)%s+%d+%s+(%a)")

		if comm and master == "y" then out[#out + 1] = comm .. "(" .. pid .. ")" end
	end
	f:close()
	return out
end

local function master_held_by(pat)
	for _, s in ipairs(dri_master() or {}) do
		if s:find(pat, 1, true) then return s end
	end
	return false
end

-- 微信会话还在不在。判据是进程，不是 /tmp/desktop-wx-vt（那个文件只有藏成功才写，
-- 冷启动第一次按返回会被误判成「没会话」）。pattern 里的 [w] 防 pgrep 匹配到自己。
wx_alive = function()
	local p = io.popen("pgrep -cf 'sway -c /opt/desktop/[w]echat.conf' 2>/dev/null; pgrep -cx wechat 2>/dev/null")

	if not p then return false end
	local s = p:read("*a") or ""

	p:close()
	for v in s:gmatch("%d+") do
		if tonumber(v) > 0 then return true end
	end
	return false
end

-- ---- sway 的 IPC：会话里所有窗口动作都走它，一个字节都不碰 DRM master ----
-- 为什么必须 runuser -u box + SWAYSOCK：sway 是 box 起的，IPC socket 在
-- /run/user/1000 且 sway 自己按 uid 校验；root 直接 swaymsg 只会得到
-- "Unable to retrieve socket path"（socket 名里带 sway 的 pid，摸错就退）。
-- socket 每次现找不缓存：会话重启就换名。
sway_sock = function()
	local p = io.popen("ls -t /run/user/1000/sway-ipc.*.sock 2>/dev/null | head -n 1")

	if not p then return nil end
	local s = (p:read("*a") or ""):gsub("%s+$", "")

	p:close()
	return (s ~= "") and s or nil
end

swaymsg = function(cmd)
	local sock = sway_sock()

	if not sock then return false, "找不到 sway IPC socket（会话没在跑）" end
	local p = io.popen(("runuser -u box -- env XDG_RUNTIME_DIR=/run/user/1000 SWAYSOCK=%s swaymsg %s 2>&1; echo \"[rc=$?]\""):format(sock, cmd))

	if not p then return false, "swaymsg 起不来" end
	local out = p:read("*a") or ""

	p:close()
	-- 成功时 swaymsg 打 JSON（数组）；失败打 "Unable to retrieve ..." 且 rc≠0。
	-- workspace 切换没有 "No matching node" 这种情况，所以只认 rc。
	if not out:find("[rc=0]", 1, true) then return false, (out:gsub("%s+$", "")) end
	return true, (out:gsub("%s+$", ""))
end

-- SDL 的 wayland 驱动靠环境变量找 socket，而桌面是 root 由 systemd 起的，
-- 进程环境里根本没有 WAYLAND_DISPLAY / XDG_RUNTIME_DIR（那是 box 的会话环境）。
-- 不设这两条 SDL_VideoInit("wayland") 直接失败。socket 名带序号（wayland-1），
-- 每次现找不写死 —— 合成器重启序号会变。
ffi.cdef("int setenv(const char *name, const char *value, int overwrite);")

local function wl_setenv()
	local p = io.popen("ls -t /run/user/1000/wayland-[0-9] 2>/dev/null | head -n 1")
	local sock = ""

	if p then
		sock = (p:read("*a") or ""):gsub("%s+$", "")
		p:close()
	end
	if sock == "" then return false, "找不到 box 的 wayland socket（/run/user/1000/wayland-*）" end
	ffi.C.setenv("XDG_RUNTIME_DIR", "/run/user/1000", 1)
	ffi.C.setenv("WAYLAND_DISPLAY", sock:match("[^/]+$"), 1)
	return true
end

-- 桌面现在是不是 sway 的客户端。判据用驱动名（KMSDRM / wayland），不用布尔：
-- 同一进程里两种窗都建过，布尔状态会各说各话（和 yielded 那个坑同源）。
local function desk_on_wayland()
	return win.ren ~= nil and (win.driver or ""):lower():find("wayland", 1, true) ~= nil
end

-- 把桌面变成 sway 客户端并上屏。会话活着才走这条：sway 已经握着 master，
-- 桌面去抢 KMS 是死路（实测抢得到 master 但 scanout 不跟，屏上还是微信）。
local function open_wayland_window()
	if desk_on_wayland() then return true end
	local eok, eerr = wl_setenv()

	if not eok then return false, eerr end
	-- 先把焦点切到 desk，再建窗：sway 把新窗口放在**当前 workspace** 上，
	-- 这样落点由"切到哪"决定，不依赖 app_id hint（实测 SDL 的
	-- SDL_HINT_APP_ID 在盒上钉不进 xdg_toplevel 的 app_id，criteria 匹配不到，
	-- 只能绕开它 —— 顺序比 hint 可靠）。
	if not swaymsg("workspace desk") then return false, "切 workspace desk 失败" end
	if win.ren then win:suspend() end
	win.force_driver = "wayland"
	local ok, err = win:resume()

	if not ok then
		win.force_driver = nil
		return false, err
	end
	yielded = false
	-- 新窗尺寸可能和待命时不同，字号/布局按它重算一次
	if win.H then theme.fit(win.H) end
	layout()
	dirty = true
	logf(("桌面以 sway 客户端上屏：driver=%s %dx%d"):format(tostring(win.driver), win.W or -1, win.H or -1))
	return true
end

-- 会话结束：拆掉 sway 客户端窗，驱动回默认（KMSDRM）。
local function close_wayland_window()
	if not desk_on_wayland() then return end
	win:suspend()
	win.force_driver = nil
	yielded = true
end

-- 非桌面 app「返回」= 回桌面，会话一个进程都不杀（2026-12-12 用户口径：
-- 返回就是隐藏，再点图标立刻回来，不重启不重登）。
-- 老实现是 chvt 到另一条 VT 逼内核 dropmaster、桌面再抢 KMSDRM —— 实测那条路
-- 拿得到 master 但 scanout 不跟（屏上仍是微信），已整段换掉。
-- 现在：sway 一直持 master，桌面当客户端进自己的 desk workspace，
-- 「返回」= 切 workspace。合成器内部动作，几十毫秒，微信原样留在 workspace 1。
wx_hide = function()
	if not wx_alive() then
		close_wayland_window()
		local ok, e = restore_display()

		if ok then
			logf("返回：会话已结束，桌面回 KMS 独占")
			return { ok = true, kept = false, ended = true }
		end
		logf("返回失败：会话已结束但仍拿不到显示器：" .. tostring(e))
		return { ok = false, error = tostring(e) }
	end
	local ok, err = open_wayland_window()

	if not ok then
		logf("返回失败：桌面没能作为 sway 客户端上屏：" .. tostring(err))
		return { ok = false, error = tostring(err) }
	end
	swaymsg("[app_id=lite] fullscreen disable")
	local sok, sout = swaymsg("workspace desk")

	if not sok then
		logf("返回失败：切 workspace 失败：" .. tostring(sout))
		return { ok = false, error = "切 workspace 失败：" .. tostring(sout) }
	end
	-- /tmp 那条 VT 记录不再用来切换了，清掉免得旧状态骗人
	os.remove(VT_FILE)
	-- launcher:open 此刻正卡在「等 sway 退出」的循环里。会话是被**保留**的，
	-- 那条循环不会自己结束 —— 不在这里打断，主循环就永远跑不回来：
	-- wayland 窗建了但一帧都不画（屏上是合成器的空白桌面），
	-- 遥控器之后的键也全落在这个死循环里。detached = 「别再等我」。
	if launcher_.pid then
		launcher_.detached = true
		launcher_.bg = { pid = launcher_.pid, label = "微信", ts = os.time() }
	end
	logf("返回：切到 desk workspace，微信留在 workspace 1（进程没退、没重扫）")
	return { ok = true, kept = true, wx_ws = "1", desktop_ws = "desk" }
end

-- 点微信图标 / 遥控「回到微信」：切回 workspace 1，桌面留在 desk 不动。
-- 不重建、不重启、不重扫码 —— 微信从头到尾没退出过。
wx_show = function()
	if not wx_alive() then
		close_wayland_window()
		local ok, e = restore_display()

		if ok then
			logf("切回微信：会话已经不在了，桌面回 KMS 独占")
			return { ok = true, kept = false, ended = true }
		end
		return { ok = false, error = tostring(e) }
	end
	swaymsg("[app_id=lite] fullscreen disable")
	local sok, sout = swaymsg("workspace 1")

	if not sok then
		logf("切回微信失败：" .. tostring(sout))
		return { ok = false, error = "切 workspace 失败：" .. tostring(sout) }
	end
	logf("切回微信：切到 workspace 1（桌面留在 desk，不重建）")
	return { ok = true, wx_ws = "1" }
end

local function action_map()
	return {
		["nav.left"] = function() return on_key("LEFT") end,
		["nav.right"] = function() return on_key("RIGHT") end,
		["nav.up"] = function() return on_key("UP") end,
		["nav.down"] = function() return on_key("DOWN") end,
		["nav.pageup"] = function() return on_key("PAGEUP") end,
		["nav.pagedown"] = function() return on_key("PAGEDOWN") end,
		["nav.home"] = function() return on_key("HOME") end,
		["nav.end"] = function() return on_key("END") end,
		["nav.ok"] = function()
			return defer(function() on_key("OK") end, "nav.ok")
		end,
		["nav.back"] = function() return on_key("BACK") end,
		["nav.refresh"] = function() return on_key("REFRESH") end,
		["nav.roots"] = function() return on_key("ROOTS") end,
		["nav.menu"] = function() return on_key("MENU") end,
		-- 显式换色（☰ 不再顺带换，见 on_key MENU 分支）
		["nav.theme"] = function() return on_key("THEME") end,
		["nav.fontup"] = function() return on_key("FONTUP") end,
		["nav.fontdown"] = function() return on_key("FONTDOWN") end,
		["nav.fontreset"] = function() return on_key("FONTRESET") end,
		["view.screenshot"] = function()
			local p = capture(("/tmp/desktop-%s.png"):format(os.date("%H%M%S")))
			return { ok = p ~= nil, path = p }
		end,
		["view.quit"] = function() running = false; return true end,
		-- 让出 / 收回显示器：进程不退出，后台继续跑
		["view.yield"] = function() return yield_display() end,
		["view.restore"] = function() return restore_display() end,
		-- 微信会话：藏到自己的 VT / 切回来（进程不退、不重扫码）
		["wx.hide"] = function() return wx_hide() end,
		["wx.show"] = function() return wx_show() end,
	}
end

local function on_click(id)
	if not id or id == "" then return { ok = false, error = "id 为空" } end
	-- 也支持 "select.<name>" 和 "open.<name>"
	local kind, name = id:match("^(%w+)%.(.+)$")

	if kind == "select" then
		local it = fs:select_name(name)

		if not it then return { ok = false, error = "没有 " .. name } end
		g:ensure(fs); dirty = true
		return { ok = true, selected = name }
	elseif kind == "open" then
		if fs:select_name(name) then
			g:ensure(fs); dirty = true
			return defer(function() open_current() end, "open." .. name)
		end
		return { ok = false, error = "没有 " .. name }
	end
	-- app.hide.<名字> / app.show.<名字> / app.toggle.<名字>：把 call 的四个参数
	-- 压成一句 click，遥控/脚本/agent 都能直接发（名字里带点也不怕，贪婪匹配）
	-- 注意：Lua pattern 没有 "|" 交替，(hide|show|toggle) 永远不匹配。
	-- 先抓一个纯字母动词，再查表。
	local verb, who = id:match("^app%.(%a+)%.(.+)$")

	if verb and APPS_VERB[verb] then return apps_verb(verb, who) end
	local fn = action_map()[id]

	if fn then
		local ok, r = pcall(fn)

		if not ok then return { ok = false, error = tostring(r) } end
		return { ok = true, result = r }
	end
	return { ok = false, error = "未知动作 " .. id }
end

auto = automation.start(cfg.sock, {
	actions = function()
		local list = {}

		for i, a in ipairs(ACTIONS) do list[i] = a end
		-- 当前目录的每个条目也能直接点
		for i = 1, min(fs:count(), 60) do
			local it = fs:at(i)

			if it then list[#list + 1] = "select." .. it.name end
		end
		return list
	end,
	-- 语义优先：路径/选中项/前台是谁/在播什么/看到第几页，agent 读文字就够，
	-- 不必截图猜。fs:state() 的老字段一个不动，老调用方照旧能用。
	state = function()
		local st = fs:state()

		for k, v in pairs(sem:state()) do st[k] = v end
		st.preview = pv.open and pv.idx or false
		-- 电源确认框：开着时 sel=1(重启)/2(关机)/3(取消)，关着是 false
		st.confirm = pdlg.open and pdlg.sel or false
		st.window = { w = win.W, h = win.H, driver = win.driver }
		-- （会话退出的回收已挪到主循环，见 wl_host_gone 那段：不能再指望
		--  有人来问 state 才恢复，屏上会一直停在最后一帧。）
	st.yielded = yielded
		st.cols, st.rows = g.cols, g.rows
		st.visible = g.rows * g.cols
		st.roots = {}

		for i, r in ipairs(cfg.roots) do
			st.roots[i] = { path = r.path, label = r.label, kind = r.kind }
		end
		st.mounts = {}

		for i, v in ipairs(hp and hp:list() or {}) do
			st.mounts[i] = { dev = v.dev, label = v.label, mnt = v.mnt, owned = v.owned }
		end
		st.reader = launcher_:has_reader()
		st.player = launcher_:has_player()
		return st
	end,
	-- 控制面指纹（动作应答里的 state_digest / changed 由 automation 加）
	digest = function() return sem:digest() end,
	-- 能力白名单：nav.* 随便按，call 只到 reader/player 的 API，关桌面要显式开
	caps = CAPS,
	click = function(id) return on_click(id) end,
	-- busy 期间自报家门：现在是哪个外部 app 占着屏幕（lite / 播放器 / 浏览器…）
	busy_app = function() return launcher_.label end,
	-- 外部 app（播放器/阅读器）独占屏幕期间唯一放行的操作：「返回」= 收掉它。
	-- 播放电影时按返回要能退出播放，而不是回一句 busy 让遥控器看着像失灵。
	-- keybd 打过来的是 nav.back（click）或 BACK/ESC（key），两种都认。
	busy = function(id, how)
		local CLICK_BACK = { ["nav.back"] = true, ["view.quit"] = true }
		local KEY_BACK = {
			BACK = true, ESC = true, EXIT = true, QUIT = true, STOPCD = true,
		}
		-- 「主页」键：外部 app（播放器/阅读器/浏览器/music/lite）跑着也照样回桌面
		-- 首页 —— 收掉它、回到 cfg.home_dir。用户在哪个 app 里按都得管用。
		local CLICK_HOME = { ["nav.home"] = true }
		local KEY_HOME = { HOME = true, HOMEPAGE = true }

		if (how == "click" and CLICK_HOME[id]) or (how ~= "click" and KEY_HOME[id]) then
			local stopped = launcher_:stop()

			-- 连按两次 HOME 时这里也要能弹框（播放器里按 HOME 是最常见场景）
			home_press()
			return { ok = true, home = true, stopped = stopped, state = fs:state() }
		end
		-- 让出/收回显示器：外部 app 跑着时也必须能要（yield 幂等）
		if how == "click" and (id == "view.yield" or id == "view.restore") then
			return (id == "view.yield") and yield_display() or restore_display()
		end
		-- 微信会话里按「返回」：keybd 不直通 sway（那会把微信退掉），改成
		-- 让桌面把屏幕要回来 —— 会话留在自己的 VT 上原地待命。
		if how == "click" and id == "wx.hide" then return wx_hide() end
		local back = (how == "click") and CLICK_BACK[id] or false

		if how ~= "click" then back = KEY_BACK[id] or false end

		if back and launcher_:stop() then
			return { ok = true, stopped = true, state = fs:state() }
		end
		return nil
	end,
	key = function(name)
		if key_is_blocking(name) then
			return defer(function() on_key(name) end, "key." .. tostring(name))
		end
		local ok = on_key(name)

		return { ok = ok, state = fs:state() }
	end,
	call = function(fn, args)
		args = args or {}
		if fn == "app.capture" then
			local p, err = capture(args.path)

			return { ok = p ~= nil, path = p, error = err }
		elseif fn == "app.key" then
			if key_is_blocking(args.name) then
				return defer(function() on_key(args.name) end,
					"app.key." .. tostring(args.name))
			end
			return { ok = on_key(args.name), state = fs:state() }
		elseif fn == "app.goto" then
			local ok, err = fs:scan(args.dir or cfg.start_dir)

			if not ok then return { ok = false, error = err } end
			layout(); dirty = true
			return { ok = true, state = fs:state() }
		elseif fn == "app.rescan" then
			rescan()
			return { ok = true, state = fs:state() }
		elseif fn == "app.size" then
			return { ok = true, w = win.W, h = win.H, cols = g.cols, rows = g.rows }
		elseif fn == "app.apps" then
			-- 注册表全貌（含已隐藏项）。agent 想知道"能不能点某格"先问这个，
			-- 不用截屏猜；隐藏项也在列表里，visible=false。
			local st = cfg.appreg.state()

			st.ok = true
			return st
		elseif fn == "app.hide" or fn == "app.show" or fn == "app.toggle" then
			-- 隐藏/显示一格（名字没注册过会明确报错，不静默成功）
			return apps_verb(fn:match("%.(%w+)$"), args.name)
		elseif fn == "app.quit" then
			running = false
			return { ok = true }
		elseif fn == "app.yield" then
			return yield_display()
		elseif fn == "app.restore" then
			return restore_display()
		elseif fn:match("^reader%.") then
			return reader_call(fn, args)
		elseif fn:match("^player%.") then
			return player_call(fn, args)
		end
		return { ok = false, error = "未知 fn " .. tostring(fn) }
	end,
})

-- 外部 app 运行期间（launcher:open 的等待循环）继续伺候自动化口：
-- 只答 ping/brief/state，点击/按键回 busy。不做这件事，keybd 每 800ms 的
-- 前台判定会超时掉到兜底 shell，遥控器就"按什么都没反应"了。
launcher_.pump = function()
	if not auto then return end
	auto.busy = true
	auto:poll()
end

-- ---------- 主循环 ----------

local function boot()
	-- 会话（sway）活着时**连 KMS 都别试**：SDL_VideoInit("kmsdrm") 在 card0
	-- 已被别人持有时不是返回 false，而是卡在 DRM_IOCTL 里不回来（实测进程
	-- 存活 9s、automation socket 压根没建，主循环一行都没跑）。所以判据放在
	-- 开窗之前：会话在 → 直接待命，一个 ioctl 都不发。
	if wx_alive() then
		-- 会话在跑：KMS 一个 ioctl 都别发（见下），但也不能「无窗待命」——
		-- 那样屏上只剩合成器的空壁纸，用户看到的是「桌面没了」（2026-12-12 实测：
		-- 重启 desktop 后整屏只剩一张米色壁纸 + 一个小光标，按返回才回得来）。
		-- 会话活着 = 合成器在 = 桌面就该以 sway 客户端身份上屏，等价于一次「返回」。
		yielded = true
		logf("启动：微信会话在跑（sway 持 card0），桌面以 sway 客户端上屏，不碰 KMS")
		local wok, werr = open_wayland_window()

		if not wok then
			-- 上不了屏也别退（退了 Restart=always 每 5 秒撞一次，遥控全哑），
			-- 留进程 + 自动化口，等「返回」或会话结束再来一次。
			logf("启动：sway 客户端上屏失败，无窗待命：" .. tostring(werr))
		end
	else
	local ok, err = win:open()

	if not ok then
		-- 微信会话（sway）已经持着 card0 时，桌面根本抢不到 KMS master。
		-- 这时候**不许退出**：一退就进 Restart=always 死循环（每 5 秒撞一次），
		-- 而「返回」恰恰要靠这个进程的自动化口来接 —— 没进程 = 遥控全哑，
		-- 按返回只能落到 sway 手里，微信被当成"退出"（用户报的那个现象）。
		-- 改成"无窗待命"：进程活着、目录/纹理/字号状态都在、自动化口照常答；
		-- 「返回」时以 sway 客户端身份上屏（open_wayland_window），
		-- 会话结束后由状态检查自动收回 KMS 独占。
		if wx_alive() then
			yielded = true
			logf("启动：检测到微信会话（sway 持 card0），桌面无窗待命：" .. tostring(err))
		else
			io.stderr:write("窗口起不来：" .. tostring(err) .. "\n")
			os.exit(1)
		end
	end
	end
	-- 随机配色要真随机：LuaJIT 不喂种子，每次开机都是同一条序列
	math.randomseed(os.time() * 1000 + math.floor(os.clock() * 1e6) % 1000)
	-- 字号按屏幕高度自适应（1080p 上 22px 的名字在沙发上太细）
	if win.H then theme.fit(win.H) end	-- 待命启动时没窗，回来上屏再算
	layout()
	rescan()
	logf(("启动 dir=%s %dx%d driver=%s 字号x%.2f"):format(fs.dir, win.W or -1, win.H or -1,
		tostring(win.driver), theme.font_scale or 1))

	-- 浏览器冷启动预热：把 chromium 主程序（270M）和它那 108 个依赖库读进 page
	-- cache，用户过一会儿按「浏览器」时那些缺页换入就直接命中内存。
	-- **必须在这里顺序做，绝不能塞进浏览器的启动命令里并行**：并行版实测把
	-- 「点图标→首页可读」从 8.3/9.7s *拖慢到* 11.9/12.7s（同口径 drop_caches），
	-- 因为 270M 的读盘正好抢走 cage/chromium 自己要的 eMMC 带宽；顺序做则
	-- 6.4/6.7s。内存 3694M、空闲 2G，这 270M 留得住。
	-- 浏览器已经在跑（桌面重启会恢复上次的 app）就不预热，免得又撞成并行。
	if io.open("/usr/bin/chromium", "rb") then
		os.execute("(pgrep -x chromium >/dev/null 2>&1 || setsid nohup "
			.. "sh -c 'cat /usr/bin/chromium /usr/lib/chromium/*.so* >/dev/null 2>&1' "
			.. "</dev/null >/dev/null 2>&1 &)")
		logf("启动：预热 chromium 到 page cache（顺序，不抢浏览器启动的 I/O）")
	end
end

-- 二维码全屏：白底黑块尽量铺满（按框等比 contain，倍数取整让模块边缘不糊）。
-- 直接放大已经生成好的 qr.png（528px、16px/模块），比在 Lua 里重画矩阵省事，
-- 也不需要 qrencode 的 ASCII 输出解析。
local function draw_qr(ren)
	if not qr_on then return end
	if not qr_tex then
		if qr_src then qr_tex = img.texture(ren, qr_src) end
	end
	if not qr_tex then qr_on = false; return end
	local tw, th = sdl.tex_size(qr_tex)
	if not tw or tw <= 0 or th <= 0 then qr_tex = nil; return end
	local box = floor(min(win.W, win.H) * 0.88)
	local s = floor(box / max(tw, th))
	if s < 1 then s = min(win.W / tw, win.H / th) end
	local dw, dh = floor(tw * s), floor(th * s)
	sdl.clear(ren, theme.bg)
	sdl.copy(ren, qr_tex, { x = floor((win.W - dw) / 2), y = floor((win.H - dh) / 2),
		w = dw, h = dh })
end

local function draw()
	local ren = win.ren

	if not ren then return end
	sdl.clear(ren, theme.bg)
	g:draw(ren, fs, win.W, win.H)
	bar:draw_top(ren, fs, win.W, sdl)
	bar:draw_bottom(ren, fs, win.W, win.H, sdl)
	pv:draw(ren, win.W, win.H)
	-- 二维码必须排在 toast **前面**：draw_qr 里先 sdl.clear 再落白底大图，
	-- 放最后会把「缺账号/密码，扫码去设置页填」那行提示整个盖掉——扫码的人
	-- 就只看到一块黑白方块，不知道为什么要扫。
	draw_qr(ren)
	bar:draw_toast(ren, win.W, win.H, sdl)
	pdlg:draw(ren, win.W, win.H)
	win:present()
end

boot()

local ev = ffi.new("SDL_Event")
local frame_ms = floor(1000 / max(1, cfg.fps))

while running do
	local t0 = sdl.ticks()
	local handled = 0

	-- 让出显示器期间窗口/ renderer 都已销毁：再 poll 只会拿到陈旧事件，
	-- 有 keybd 走自动化口，这里跳过，主循环其余部分（auto/hp/deferred）照跑
	while (not yielded) and sdl.poll(ev) do
		local ty = ev.type

		if ty == sdl.QUIT then
			-- sway 走了（微信退出 → wx-session.sh 收尾 → sway 退出）时，桌面这扇
			-- sway 客户端窗会被 SDL 报成 QUIT。这里**不能退进程**：systemd 会立刻
			-- 重启它，新版在 KMS 上抢卡、跟还在收尾的 sway 撞车，屏上留白/黑。
			-- 打记号交给主循环回收成 KMS 独占（wl_host_gone）。
			if desk_on_wayland() then wl_host_gone = true else running = false end
		elseif ty == sdl.KEYDOWN then
			-- 合成器在跑时这个键**已经由 keybd 走自动化口派发过一次**（keybd 抓物理
			-- 设备后直通到 uinput → sway → 本窗口），这里再吃就是第二份；加上时序差
			-- 被 SDL 再报一次，实测一次按键光标走 3 格（用户看到的是「停在音乐自己
			-- 跳到下一个」）。KMS 下没有合成器、直通被丢弃，从来只有自动化口这一路，
			-- 所以这张 SDL 分支本来就是「没 keybd 时的键盘兜底」，只在 KMS 生效。
			if not desk_on_wayland() then
				local name = KEYSYM[tonumber(ev.key.sym)]

				if name then on_key(name) end
			end
		elseif ty == sdl.WINDOWEVENT then
			if ev.window.event == sdl.WINDOWEVENT_SIZE_CHANGED
				or ev.window.event == sdl.WINDOWEVENT_RESIZED then
				if win:refresh_size() then
					-- 拉窗口也可能跨过字号档位：先算字号，再重排网格
					theme.fit(win.H)
					layout()
					dirty = true
				end
			elseif ev.window.event == sdl.WINDOWEVENT_EXPOSED then
				dirty = true
			end
		elseif ty == sdl.MOUSEBUTTONDOWN then
			if ev.button.button == 1 then
				local mx, my = tonumber(ev.button.x), tonumber(ev.button.y)

				if pdlg.open then
					-- 框开着：点击只给框，不穿透到下面的图标
					pdlg:click(mx, my, win.W, win.H)
					dirty = true
				else
					local hit = g:hit(fs, mx, my)

					if hit then
						if hit == fs.sel then open_current()
						else fs:select(hit); dirty = true end
					end
				end
			end
		end
	end

	if hp and hp:poll(sdl.ticks()) then dirty = true end
	handled = auto:poll()
	if handled > 0 then dirty = true end
	-- 回包已经 send 出去，这时再跑阻塞动作（开视频 = 桌面挂起到播放结束）
	if #deferred > 0 then
		local q = deferred

		deferred = {}
		for i = 1, #q do
			local ok, err = pcall(q[i])

			if not ok then logf("延迟动作失败：" .. tostring(err)) end
		end
		dirty = true
	end

	-- 会话退了（微信退出登录 / 崩了 → wx-session.sh 收尾 → sway 退出）：
	-- 桌面这扇窗是 sway 的客户端，宿主没了它就是死窗，屏上停在最后一帧、
	-- 遥控全哑，而 SDL 还会发一个 QUIT 想把我们送走。两条路都收在这里：
	-- 拆窗 → 回 KMS 独占。拿不到就下一轮再试。
	-- `not win.ren` 那一支是「待命启动」的收尾：桌面是按「会话在跑」起的
	-- （boot 里直接 yielded=true，一个 ioctl 都没发），会话后来退了却没有任何
	-- 窗口事件来叫我们 —— 只认 wl_host_gone / desk_on_wayland 的话，这条路上
	-- 没人 restore，屏永久停在 fbcon 的控制台文本上（2026-12-12 实测）。
	if wl_host_gone or ((desk_on_wayland() or not win.ren) and not wx_alive()) then
		wl_host_gone = false
		pcall(close_wayland_window)
		local ok = restore_display()

		dirty = true
		logf("会话已退出：桌面回 KMS 独占" .. (ok and "（成功）" or "（失败，下一轮重试）"))
	end
	-- 顶栏时间是秒级的：每秒变一次 → 每秒重画一帧，别每帧都 set dirty
	local now = os.date("%H:%M:%S")

	if now ~= last_clock then last_clock = now; dirty = true end
	if bar:tick() then dirty = true end
	if dirty and not yielded then draw() end

	local spent = sdl.ticks() - t0

	if spent < frame_ms then sdl.delay(frame_ms - spent) end
end

if hp then hp:close() end
auto:close()
pv:close()
g:clear_thumbs(true)
ico:destroy()
win:close()
-- 退出前再铺一遍：tty1 这几秒里可能又被 getty/dmesg 画了几行
fbcon.wall(true)
logf("退出")

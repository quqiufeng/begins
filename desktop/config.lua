-- desktop/config.lua — 一处配置，全部可被环境变量覆盖
--
-- 设计原则和 keybord/reader 一致：所有路径都能从 env 改，方便在开发机上用
-- dummy/x11 驱动跑自动化，到盒子上换成 kmsdrm 真屏。

local M = {}

-- 图标注册表：格子不再是一份硬编码列表，而是各处 register() 进来，
-- 由它统一收集/排序/过滤（隐藏态也在它那儿）。见 core/appreg.lua 头注释。
local appreg = require("core.appreg")

local function env(k, d)
	local v = os.getenv(k)

	if v == nil or v == "" then return d end
	return v
end

local function exists(p)
	local f = io.open(p, "rb")

	if not f then return false end
	f:close()
	return true
end

function M.exists(p) return exists(p) end

-- 文件系统
M.home = env("DESKTOP_HOME", env("HOME", "/root"))

-- 资源目录（本文件所在目录下的 assets），图标 PNG 由 tools/gen-icons.sh 生成
local self_dir = (debug.getinfo(1, "S").source:match("^@(.*)/") or ".")
M.assets_dir = env("DESKTOP_ASSETS", self_dir .. "/assets")
M.icons_dir = env("DESKTOP_ICONS", M.assets_dir .. "/icons")

-- 两个二维码格子（设置 / 遥控）**都不预生成文件**：点开那一刻桌面用 libcurl
-- 现问本机 openresty 要图，nginx 的 qr.lua 在请求时用 getifaddrs 取本机 IPv4 +
-- 当前站点端口拼 URL，所以 DHCP 换段 / 改端口都不用重新生成，扫出来永远是盒子
-- 当下的地址。图标与弹窗走同一个 URL、拿到同一份字节 → 两处一致。
--   设置格 → 8080 /qr_code → http://<本机IP>:8080/
--   遥控格 → 8081 /qr.png  → http://<本机IP>:8081/
-- 走 127.0.0.1 而不是盒子自己的 LAN IP：不依赖域名解析，也不受 mihomo 代理影响。
M.qr_urls = {
	qr = env("DESKTOP_QR_URL", "http://127.0.0.1:8080/qr_code"),
	qr_remote = env("DESKTOP_REMOTE_QR_URL", "http://127.0.0.1:8081/qr.png"),
}
-- 落盘路径只是给 SDL2_image 一个能读的文件（/tmp 是 tmpfs，重启即清，
-- 不会像 assets/icons/qr.png 那样把旧 IP 的码一直留着）。
M.qr_paths = {
	qr = env("DESKTOP_QR_PATH", "/tmp/desktop-qr.png"),
	qr_remote = env("DESKTOP_REMOTE_QR_PATH", "/tmp/desktop-qr-remote.png"),
}

-- 本机代理口（**仅在没走 TUN 时**给 chromium 的 --proxy-server 用）。
-- 不是 7890：盒上的 mihomo 是 digilink 装的 Mihomo Meta，混合口听 2080
-- （clash 老默认才是 7890）。要换口用 DESKTOP_PROXY 覆盖。
-- 12-17 起 123 上 atlas 走真 TUN（atlas_tun 网卡在），全网流量透明走代理，
-- 浏览器不再需要 --proxy-server —— 见下面 cmd 里的 exists("/sys/class/net/atlas_tun")。
M.proxy = env("DESKTOP_PROXY", "http://127.0.0.1:2080")

-- ---------- NAS（WebDAV）----------
-- 桌面开机就显示 NAS 上的文件，所以默认目录 = NAS。
-- 路径是虚拟的：dav:/<远端绝对路径>，由 core/dav.lua 用 curl 走 PROPFIND。
-- 凭据优先 env（DESKTOP_NAS_* → WEBDAV_*），否则读 .env（cwd 向上 → ~/.env）。
local function env_file(key)
	local dir = os.getenv("PWD") or "."
	-- DESKTOP_ENV_FILE 是最前面的覆盖口：测试/排错时要能指向一份假 .env，
	-- 否则验证「没配凭据」就得真去动 /root/.env（那是别的东西也在 source 的
	-- 唯一真相，不能拿来试）。
	-- 覆盖口是**排他**的：给了就只读那一份，不再往下回退。否则拿一份空 .env
	-- 去验「没配凭据」根本验不出来 —— 它会顺着列表摸到 /opt/desktop/.env
	-- （→ /root/.env）把真账号密码捡回来，永远 ready=true。
	local override = os.getenv("DESKTOP_ENV_FILE")
	local list = {}

	if override and override ~= "" then
		list[1] = override
	else
		-- 逐条 push 并滤空，绝不用 { a, b, c } 字面量打头写 nil：ipairs 在
		-- index 1 立刻停，一份 .env 都读不到（NAS 凭据一起失效）。
		for _, p in ipairs({ dir .. "/.env", (os.getenv("HOME") or "") .. "/.env",
			"/opt/desktop/.env" }) do

			if p ~= "" then list[#list + 1] = p end
		end
	end

	for _, p in ipairs(list) do
		local f = io.open(p, "rb")

		if f then
			for line in f:lines() do
				local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")

				if k == key and v then
					f:close()
					v = v:gsub("^'(.*)'$", "%1"):gsub('^"(.*)"$', "%1")
					return (v:gsub("%s+#.*$", ""))
				end
			end
			f:close()
		end
	end
	return nil
end

local function cfgv(name, key, d)
	return env(name, (key and env_file(key)) or d)
end

M.nas = {
	label = cfgv("DESKTOP_NAS_LABEL", nil, "NAS"),
	url = cfgv("DESKTOP_NAS_URL", "WEBDAV_URL", ""),
	user = cfgv("DESKTOP_NAS_USER", "WEBDAV_USER", ""),
	pass = cfgv("DESKTOP_NAS_PASS", "WEBDAV_PASS", ""),
	-- 根目录：NAS 上的共享路径（极空间 = /sata11-<账号>）
	base = cfgv("DESKTOP_NAS_BASE", "WEBDAV_MOVIES", "/sata11-18072858035"),
	cache = env("DESKTOP_NAS_CACHE", "/tmp/desktop-cache"),
}
M.nas.enabled = M.nas.url ~= ""

-- ---------- 小白云（atlas / digilink）----------
-- 只读 /root/.env 的 ATLAS_USER / ATLAS_PASS —— 盒上 /opt/atlas/login.lua:76
-- 认的就是这两个键，桌面这边必须走同一份来源，否则设置页填了、app 还说没填。
-- 用函数现读而不是启动时定格：设置页保存后不需要重启桌面就能生效。
function M.atlas_creds()
	return {
		user = cfgv("DESKTOP_ATLAS_USER", "ATLAS_USER", "") or "",
		pass = cfgv("DESKTOP_ATLAS_PASS", "ATLAS_PASS", "") or "",
	}
end

function M.atlas_ready()
	local c = M.atlas_creds()

	return c.user ~= "" and c.pass ~= ""
end

-- 桌面的起始虚拟路径；NAS 没配就退回本地 home
M.nas.start = M.nas.enabled and ("dav:" .. M.nas.base) or nil

-- 桌面首页：虚拟根，不放任何文件，只放 app 图标（NAS / 本机 / 浏览器 / 微信）。
-- 用户的要求是「NAS 目录不直接摊在首页，先点 NAS 图标才进去」，
-- 所以起始目录是这个虚拟根，扫描时由 core/fs.lua 直接生成 app 条目。
M.home_dir = "home:"
M.home_label = env("DESKTOP_HOME_LABEL", "桌面")

-- 首页只摊一行：放不下的 app 收进「更多」，点开进这个虚拟页（全部应用）。
-- home_cols 由 ui/grid:layout 按窗口宽度/字号回写（这一屏够放几格），
-- 所以不做硬编码列数：2560 大屏放 10 格、768p 小屏放 5 格，「更多」永远在最右。
M.apps_dir = "apps:"
M.apps_label = env("DESKTOP_APPS_LABEL", "全部应用")
M.more_label = env("DESKTOP_MORE_LABEL", "更多")
M.home_cols = tonumber(env("DESKTOP_HOME_COLS", "") or "") or 9

M.start_dir = env("DESKTOP_START", M.home_dir)
-- 兜底：DESKTOP_START 可能被写成 NAS 远端裸路径（/sata11-...，play.sh 老写法
-- 或手写 env）。盒上没这个本地目录，直接 scan 会 opendir failed，屏上报
-- 「无法读取目录」。按 nas.base 前缀认回 desktop 的虚拟路径 dav:/<远端>。
do
	local s = M.start_dir
	if s:sub(1, 1) == "/" and s ~= M.home and not exists(s) then
		local base = (M.nas.base or ""):gsub("/+$", "")
		if M.nas.enabled and base ~= "" and (s == base or s:sub(1, #base + 1) == base .. "/") then
			M.start_dir = "dav:" .. s
		end
	end
end

-- 侧栏/根：NAS 永远排第一，本地只留 home 和真正的外接点
M.roots = {}
if M.nas.start then M.roots[#M.roots + 1] = { path = M.nas.start, label = M.nas.label,
	kind = "nas" } end
for _, p in ipairs({ M.home, "/mnt", "/media", "/sata" }) do
	if exists(p) then
		M.roots[#M.roots + 1] = { path = p, label = (p == M.home and "本机" or p),
			kind = "local" }
	end
end
-- USB 热插拔：插上自动只读挂到 /media/<卷标>，拔了自动卸；TAB 在根之间切换
M.usb = {
	enabled = env("DESKTOP_USB", "1") ~= "0",
	root = env("DESKTOP_USB_ROOT", "/media"),
	rw = env("DESKTOP_USB_RW", "") ~= "",
	all = env("DESKTOP_USB_ALL", "") ~= "",
}

M.show_hidden = env("DESKTOP_HIDDEN", "") ~= ""

-- 自动化口（和 reader 同协议）
M.sock = env("DESKTOP_SOCK", "/tmp/desktop-automation.sock")
M.log = env("DESKTOP_LOG", "/tmp/desktop.log")
M.state_file = env("DESKTOP_STATE", (env("HOME", "/root")) .. "/.config/desktop/state.lua")

-- 窗口
M.title = "Desktop"
-- 桌面分辨率：从内核 DRM 模式表里挑一个。
-- 为什么不能写死：121 是 Sony 4K、125 是 BenQ 1440p、123 也是 1440p，一份源码三头跑。
-- 为什么不能按「模式表第一行」取首选：内核 cmdline 的 video= 用户模式会插到表头
-- （125 就是 video=HDMI-A-1:1920x1080@60e，首选位被 1080p 占掉），按面积挑最稳。
-- 上限 DESKTOP_MAX_W/H（默认 2560x1440）：4K 屏也只让桌面跑 1440p，
-- 桌面是纯 CPU/GLES 绘制，4K 只会更糊卡，播放器才是直出 4K 的那条路。
local function pick_mode()
	local cap_w = tonumber(env("DESKTOP_MAX_W", "2560")) or 2560
	local cap_h = tonumber(env("DESKTOP_MAX_H", "1440")) or 1440
	-- 只看 status=connected 的 connector：断开的口上 modes 是内核兜底表
	-- （1024x768/800x600/848x480 那一串），按面积挑会挑到脏数据。
	-- 一个都没连（屏关着/线松）时才退回全表，至少还能起个窗。
	local conn, all = {}, {}
	local p = io.popen("ls -d /sys/class/drm/card*-* 2>/dev/null")
	for dir in p:lines() do
		local c = io.open(dir .. "/status")
		if c then
			local st = (c:read("*l") or ""):gsub("%s+", "")
			c:close()
			local l = { dir = dir, connected = (st == "connected") }
			all[#all + 1] = l
			if l.connected then conn[#conn + 1] = l end
		end
	end
	p:close()
	local function best(list)
		local bw, bh
		for _, l in ipairs(list) do
			local f = io.open(l.dir .. "/modes")
			if f then
				for line in f:lines() do
					local w, h = line:match("^(%d+)x(%d+)$")	-- 带 i（隔行）的不认
					w, h = tonumber(w), tonumber(h)
					if w and w <= cap_w and h and h <= cap_h and w * h > (bw and bw * bh or 0) then
						bw, bh = w, h
					end
				end
				f:close()
			end
		end
		return bw, bh
	end
	local bw, bh = best(conn)
	if not bw then bw, bh = best(all) end
	return bw, bh
end

local _mw, _mh = pick_mode()
M.width = tonumber(env("DESKTOP_W", "")) or _mw or 1280
M.height = tonumber(env("DESKTOP_H", "")) or _mh or 720
M.windowed = env("DESKTOP_WINDOWED", "") ~= "" or env("SDL_VIDEODRIVER", "") == "dummy"
M.fullscreen = not M.windowed
M.fps = tonumber(env("DESKTOP_FPS", "30")) or 30

-- 字体：仓耳今楷 02（W04 正文 / W05 标题粗），再退 CJK 黑体，最后 DejaVu
M.font_dir = env("DESKTOP_FONT_DIR", M.home .. "/.local/share/fonts/TsangerJinKai")
M.font_candidates = {
	env("DESKTOP_FONT", ""),
	M.font_dir .. "/TsangerJinKai02-W04.ttf",
	M.home .. "/.local/share/fonts/kami/TsangerJinKai02-W04.ttf",
	"/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
	"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
}
-- 标题/强调用的粗一档（仓耳今楷 02 W05），找不到就回退到正文字体
M.font_bold_candidates = {
	env("DESKTOP_FONT_BOLD", ""),
	M.font_dir .. "/TsangerJinKai02-W05.ttf",
	M.home .. "/.local/share/fonts/kami/TsangerJinKai02-W05.ttf",
}
-- 行高：今楷字面比黑体矮一点，行距稍微放宽更好看
M.font_line_gap = tonumber(env("DESKTOP_FONT_LINE_GAP", "1.35")) or 1.35

local function first_existing(list)
	for _, p in ipairs(list) do
		if p ~= "" and exists(p) then return p end
	end
	return nil
end

function M.font_path()
	return first_existing(M.font_candidates)
end

function M.font_bold_path()
	return first_existing(M.font_bold_candidates) or M.font_path()
end

-- 打开外部 app
M.reader_cmd = env("DESKTOP_READER_CMD", "/opt/reader/build/native-reader")
M.reader_script = env("DESKTOP_READER_SCRIPT", "")   -- 整条命令模板，%s = 文件
M.play_cmd = env("DESKTOP_PLAY_CMD", "/opt/player/play.sh")
M.play_script = env("DESKTOP_PLAY_SCRIPT", "")

-- 脚本/源码/配置：桌面上用 vim 打开（view.sh 负责 VT 切换、Vim 退出把屏幕交回桌面）。
M.view_cmd = env("DESKTOP_VIEW_CMD", "/opt/desktop/deploy/view.sh")
M.view_script = env("DESKTOP_VIEW_SCRIPT", "")   -- 整条命令模板，%s = 文件

-- 音乐（纯音频）必须单开一条路。play.sh 是 V4L2 硬解视频链：mp3/flac/wav
-- 里没有视频流，喂进去只会 "没有视频流" 秒退，用户看到的就是「音乐格式不支持」。
-- vlc 优先（用户点名要的），没装就退回盒子自带的 mpv，两边都只是"纯音频出声"。
M.music_cmd = env("DESKTOP_MUSIC_CMD", "")
M.music_script = env("DESKTOP_MUSIC_SCRIPT", "")   -- 整条命令模板，%s = 文件
if M.music_cmd == "" and M.music_script == "" then
	-- ffplay 排最后：盒上常只有 ffmpeg（125 就是），没有 vlc/mpv。
	-- 纯音频走 -nodisp，不出窗口，见 launcher:open_audio。
	M.music_cmd = first_existing({
		"/usr/bin/cvlc", "/usr/bin/vlc", "/usr/bin/mpv", "/usr/bin/ffplay",
	}) or ""
end
-- 开发机上没有 /opt/reader：默认路径不存在时按顺序找本机构建，
-- 让同一份代码在盒子和开发机都能直接开书。env 显式给了就不猜。
-- （放在 app 列表前面：下面的「阅读器」图标要用解析后的路径）
if env("DESKTOP_READER_CMD", "") == "" then
	M.reader_cmd = first_existing({
		"/opt/reader/build/native-reader",
		env("HOME", "/root") .. "/Desktop/reader/build/native-reader",
		env("HOME", "/root") .. "/kernel/reader/build/native-reader",
	}) or M.reader_cmd
end

-- reader 用 READER_ROOT 找自己的 assets/fonts，默认取二进制所在的 build/..
M.reader_root = env("DESKTOP_READER_ROOT", "")
if M.reader_root == "" then
	local bin = M.reader_cmd:match("^(.*)/build/[^/]+$")

	M.reader_root = bin or "/opt/reader"
end

-- 拉起 reader 必须带的环境前缀。两条硬原因，缺一样都起不来：
--   LD_LIBRARY_PATH  libmupdf 自己没有 DT_RUNPATH（RUNPATH 不传递），它的
--                    NEEDED（libgumbo/libmujs/libzip）只能靠这条路径找到
--   LUA_CPATH        cjson.so 是 automation/agent 层要的 C 模块，盒上没装
--                    lua5.1-cjson，随 reader 摆在 <root>/lib/lua/5.1
-- 两处调用（书架图标、点开具体书文件）共用这一份，别再各写一遍。
M.reader_env = env("DESKTOP_READER_ENV", "")
if M.reader_env == "" then
	M.reader_env = ("LD_LIBRARY_PATH='%s/build' LUA_CPATH='%s/lib/lua/5.1/?.so;;'")
		:format(M.reader_root, M.reader_root)
end

-- 直出 app：不是文件，是"空转启动"的外部程序。桌面把它们当虚拟条目插在
-- 书架最前面（图标 = entry.icon，缺省取 assets/icons/<kind>.png，
-- 也接受绝对路径；缺图自动退回文字徽章）。
-- 之所以按"能不能找到程序"决定是否出现，是为了让同一份代码在开发机上也能跑。
--
-- 注意：这里只是**一个注册方**。框架（core/appreg + core/fs）不认识任何一个
-- 具体 app；任何模块/外部文件都能调 appreg.register 加格子（见文件末尾
-- DESKTOP_APPS_FILE），也能 hide/show 运行时收起。
if env("DESKTOP_APPS", "1") ~= "0" then
	local function add_app(t) appreg.register(t) end
	-- 文件管理入口：goto = 点开就切到这个目录，不起外部进程。
	-- NAS 没配就不出现（否则点进去是一片「NAS 未配置」）。
	if M.nas.start then
		add_app({
			name = M.nas.label or "NAS", kind = "nas", meta = "网络存储",
			goto = M.nas.start, order = 70,
		})
	end
	add_app({ name = "本机", kind = "host", meta = "本机文件", goto = M.home, order = 60 })
	-- 小游戏：SDL 直出（/opt/game/game.lua，源码 desktop/sample/game.lua）。
	-- 和 lite 一样是"空转启动"的外部程序，不在这里判活；启动后自己抢 DRM
	-- master，返回键由 keybd 的 apps/game.lua 转发（见 /root/AGENTS-newapp.md）。
	if exists(env("DESKTOP_GAME_APP_CMD", "/opt/game/game.sh")) then
		add_app({
			name = "游戏", kind = "game", meta = "落块", app = true, order = 80,
			cmd = env("DESKTOP_GAME_APP_CMD", "/opt/game/game.sh"),
		})
	end
	-- 俄罗斯方块：SDL 直出（/opt/tetris/tetris.lua，源码 desktop/sample/tetris.lua）。
	-- 和 game 同构，差别在键位（↑ 转 / ↓ 软降 / OK 直落）与自己的 socket；
	-- 两个格子同时在架上，谁起来谁抢 DRM master，另一个起不来（单实例）。
	if exists(env("DESKTOP_TETRIS_APP_CMD", "/opt/tetris/tetris.sh")) then
		add_app({
			name = "俄罗斯方块", kind = "tetris", meta = "方块", app = true, order = 6,
			cmd = env("DESKTOP_TETRIS_APP_CMD", "/opt/tetris/tetris.sh"),
		})
	end
	-- hello：lite 自己照文档造的最小样板 app（SDL 直出 + automation socket），
	-- 源码在仓库 desktop/sample/hello.lua、盒子落 /opt/hello。脚本不在就不出现。
	if exists(env("DESKTOP_HELLO_APP_CMD", "/opt/hello/hello.sh")) then
		add_app({
			name = "hello", kind = "hello", meta = "样板", app = true, order = 100,
			cmd = env("DESKTOP_HELLO_APP_CMD", "/opt/hello/hello.sh"),
		})
	end
	-- 小白云（digilink）：直出状态卡，只读 /root/.atlas-cli/atlas-state + 调
	-- systemctl atlas.service，不碰 mihomo 自身也不动路由。源码
	-- desktop/sample/atlas.lua、盒子落 /opt/atlas。脚本不在就不出现。
	if exists(env("DESKTOP_ATLAS_APP_CMD", "/opt/atlas/atlas.sh")) then
		add_app({
			name = "小白云", kind = "atlas", meta = "代理", app = true, order = 110,
			cmd = env("DESKTOP_ATLAS_APP_CMD", "/opt/atlas/atlas.sh"),
		})
	end
	-- 命令行：lite 的 TUI 跑在 VT1 上（这是台常显设备，命令行也得能遥控操作，
	-- 所以不是 exec 一个 shell 了事，见 deploy/lite.sh 里的三条理由）。
	-- 脚本不在就不出现，开发机上不着痕迹。
	if exists(env("DESKTOP_TERM_APP_CMD", "/opt/desktop/deploy/lite.sh")) then
		add_app({
			name = "lite", kind = "term", meta = "终端",
			app = true, order = 10,
			-- 常驻三件套之一（桌面 / 微信 / lite）：返回 = 隐藏，不退出。
			-- 用户在 2026-12-12 定的统一口径：「大家地位一样，轮到谁谁独占显示器，
			-- 只要有非桌面 app 返回，桌面就接管」。lite 和微信一样挂后台：
			-- stop() 走 bgable → detach → fbcon.term_pause 冻住 VT1 上那个 fbterm
			-- （不冻它，它会继续 mmap /dev/fb0 往主 plane 上画字），桌面 resume 回屏。
			-- 再点图标：lite.sh 的 find_live 找到原进程 → chvt 回 VT1 + SIGCONT，
			-- 不新起实例、不断会话。666991a 曾把 bg 去掉改成「返回=退出」，现按新口径恢复。
			-- keep_kbd：lite 跑在 VT1 上、自己又不抓 evdev，keybd 一停遥控器就彻底
			-- 失灵（连「返回」「主页」都打不到桌面）；留着它，桌面 busy 口子接键。
			bg = true,
			keep_kbd = true,
			cmd = env("DESKTOP_TERM_APP_CMD", "/opt/desktop/deploy/lite.sh"),
		})
	end
	-- 音乐：mpv 全屏（频谱 + 播放列表 OSD）放 NAS 曲库，遥控由 keybd 的
	-- apps/music.lua 走 mpv 的 IPC 口 /tmp/m.sock（键位见那个文件）。
	-- 脚本在 /opt/player/music.sh（deploy/music.sh），歌单默认 /opt/player/music.m3u。
	add_app({
		name = "音乐", kind = "music", meta = "音乐",
		app = true, order = 20,
		cmd = env("DESKTOP_MUSIC_APP_CMD", "/opt/player/music.sh"),
	})
	-- ---------- 合成器一律 runuser 到 box ----------
	-- cage.c:158 / sway 都是「Unable to drop root ... refusing to start」：这两个
	-- 合成器要求调用者不是 root（它们要 setuid 回原用户来跑客户端）。桌面本身必须
	-- 是 root（DRM master + /dev/input 独占），所以合成器这一层单独降权：box
	-- (uid 1000, 在 video/render/input 组) 只为跑 cage/sway/chromium/微信而存在。
	-- AS_BOX 里带 exec，后面直接接 `dbus-run-session -- ...`；
	-- XDG_RUNTIME_DIR 必须存在且属 box，开机 /run/user/1000 不会自己冒出来，故前置 install -d。
	-- WLR_XWAYLAND=/bin/true：盒上没有 /usr/bin/Xwayland，cage 不设它会起不来。
	local AS_BOX = "install -d -m 700 -o box -g box /run/user/1000; "
		.. "exec runuser -u box -- env HOME=/home/box "
		.. "XDG_RUNTIME_DIR=/run/user/1000 WLR_XWAYLAND=/bin/true WLR_RENDERER=pixman "
	-- 浏览器：sway 独占 DRM + chromium kiosk（原先是 cage，2026-12-13 换掉，
	-- 原因见下面 sway-run.sh 那段注释）。cog/WPE 早就撤了：dpkg 无 cog、
	-- 全盘无 cog 二进制，chromium 是这条直出路线上唯一的引擎。
	if exists("/usr/bin/cage") and exists("/usr/bin/chromium") then
		add_app({
			name = "浏览器", kind = "browser", meta = "网页", order = 50,
			-- 首页：本地 /opt/desktop/deploy/browser-home.html，没有这个文件就退回白页
			cmd = env("DESKTOP_BROWSER_CMD",
				-- 方向键选 URL / OK 进入：先把 navinject 拉起来（常驻，每 2s 把
				-- /opt/desktop/deploy/browser-nav.js 注入每个 page target，见该脚本头注释）
				"(setsid nohup luajit /opt/desktop/deploy/navinject.lua "
				.. ">>/tmp/navinject.log 2>&1 </dev/null &); "
				-- cage 和 sway 都拒绝以 root 起（"Unable to drop root ... refusing to
				-- start"，cage.c:158）：它们是给多用户桌面用的，要 setuid 回调用者。
				-- 所以合成器一律 runuser 到 box（uid 1000，video/render/input 组），
				-- 桌面本身仍是 root（它要 DRM master 和 /dev/input 独占）。
				.. AS_BOX
				-- 合成器换 sway（2026-12-13）：cage 0.1.4 不实现 wlroots 的
				-- buffer_age，焦点框换格时旧橙框永远留在另一张 buffer 上 ——
				-- 实测 LEFT 后连抓 4 帧，橙框在「知乎/微博/知乎/微博」逐帧交替，
				-- 用户看到的「乱跳、像两个选中」就是它，改页面救不了。
				-- sway-run.sh 同时接管启动画面：sway 有背景层，
				-- `output * bg <splash.png>` 把「首页 + 加载中」铺在窗口下面，
				-- chromium 首帧一到自然盖住，所以 splash.c / 固定 5 秒 / kick 全废。
				.. "dbus-run-session -- /opt/desktop/bin/sway-run.sh "
				.. "chromium --kiosk --no-sandbox "
				-- lang/translate：cage 直接起没有 locale，chromium 会判定页面是外语，
				-- 右上角弹「翻译成英语」气泡盖住页面，一并关掉
				.. "--lang=zh-CN --accept-lang=zh-CN,zh "
				.. "--disable-features=Translate,TranslateUI "
				-- 铺截图窗口遮盖期间 chromium 会停帧（实测真实首帧从 4.9s 拖到 6.9s），
				-- 这两个开关是官方给「被遮挡也别降速」准备的
				.. "--disable-backgrounding-occluded-windows "
				.. "--disable-renderer-backgrounding "
				-- 渲染器全走 CPU 自带实现，不碰系统 Mesa（178M 可裁：libllvm19 +
				-- mesa-libgallium + libz3-4）：sway 用 pixman（wlroots 的纯 CPU
				-- 渲染器），chromium 用自带的 SwiftShader（libvk_swiftshader.so）。
				-- 2026-12-18 123 实测 A/B（同口径，open.浏览器 → CDP 就绪 / 首页
				-- 静置 10s 的 sway+chromium CPU / 抓屏 md5）：
				--   基线（默认 swrast→libgallium→libLLVM + 默认 GL）：
				--     cdp_up 5267ms，CPU 317 ticks，sway maps 有 8 处 dri/gallium/LLVM
				--   改动（WLR_RENDERER=pixman + --use-angle=swiftshader）：
				--     cdp_up 3680ms，CPU 197 ticks（-38%），sway maps 0 处，
				--     chromium 加载 libvk_swiftshader.so，首页抓屏 md5 与基线一致
				--   焦点：RIGHT/RIGHT/LEFT/LEFT 的 DOM focus_idx 0→1→2→1→0，
				--     换页后抓屏 md5 变了（de39687d→a59edbf9），不卡旧帧
				-- 结论：留。合成器与浏览器都不再需要系统 Mesa/LLVM。
				.. "--disable-dev-shm-usage --ozone-platform=wayland "
				.. "--use-angle=swiftshader "
				-- **这条是「按左却选中右边」的真解**（2026-12-13 实测）：
				-- chromium 走 GPU 合成时提交的是带 modifier 的 dmabuf，sway 的
				-- DRM 后端 import 不进 scanout（本次会话 /tmp/sway.log 里
				-- "Failed to import buffer for scan-out" 累计 2556 次），
				-- 于是屏幕长期停在旧帧、永远落后一格。
				-- 关掉 GPU 合成后同一开关下失败降到个位数（本次 8 次），实测按键→上屏当场一致：
				-- DOM 知乎#5 屏上就是知乎、DOM 抖音#6 屏上就是抖音（橙框像素定位）。
				-- 只关合成就够，别退到 --disable-gpu（那连 GPU 栅格也丢了，翻页更慢）。
				.. "--disable-gpu-compositing "
				-- 关掉启动期后台联网（组件 CRX 校验、Sync、崩溃上报、域名可靠性探测），
				-- 这些在盒子上全走 mihomo 代理。**实测收益≈0**：同口径「点图标→
				-- 首页 target 可读」4196ms（关前）/ 4047ms（关后），噪声内；慢的是
				-- A55 上 chromium 自身初始化那 3.4s，不是网络。留着只为少几个后台请求，
				-- 别指望它提速。是否加 --proxy-server 见下面（走 TUN 时就不加）；也别加
				-- --disable-component-update：Widevine 等 DRM 组件靠它装，Youtube 要用。
				.. "--disable-background-networking --disable-sync "
				.. "--disable-breakpad --disable-domain-reliability "
				.. "--metrics-recording-only --no-first-run --no-default-browser-check "
				-- 代理：atlas 走 TUN 时（atlas_tun 网卡存在）流量在路由层就被接管，
				-- 浏览器不用也不该再加 --proxy-server（多一跳、且 atlas 没起时
				-- 往一个没人的 2080 发 CONNECT 直接白屏）。
				-- 没 TUN 的盒子（内核没 tun.ko）才退回系统代理口：
				-- 端口别写死 7890，digilink 的 mihomo 实际听 2080（ss -ltnp 实测）。
				.. (exists("/sys/class/net/atlas_tun") and "" or ("--proxy-server=" .. M.proxy .. " "))
				-- keybd 的 browser app 要读当前 url 才能判断「回首页 / 退出」：
				-- 只监听 127.0.0.1，不对外网暴露
				.. "--remote-debugging-port=9222 "
				
				.. (exists("/opt/desktop/deploy/browser-home.html")
					and "file:///opt/desktop/deploy/browser-home.html" or "about:blank")),
		})
	end
	-- 微信：sway + wayland（不再用 cage）。cage 0.2 的 view 只能贴左上角
	-- （lx/ly 写死 0，无配置项、无 IPC），窗口既不能居中也不会留壁纸背景；
	-- sway 走 /opt/desktop/wechat.conf：背景铺 assets/wallpaper.png，
	-- 窗口由 bin/wx-layout.lua 摆位：登录页（小窗）保持自己尺寸居中，主界面全屏。
	if exists("/opt/wechat/wechat") and exists("/usr/bin/sway") then
		add_app({
			name = "微信", kind = "wechat", meta = "聊天", order = 30,
			cmd = env("DESKTOP_WECHAT_CMD",
				-- lite 侧栏必须先起：微信开屏时桌面被挂起、VT1 又被 sway 盖住，
				-- 收到消息时唯一能被看见的 lite 就是 sway 里这个 foot 窗口。
				-- 脚本自己等 wayland-1 出现，所以放在 sway 之前没问题。
				-- 会话本体一律走 wx-session.sh，不要在这里直接起 sway：
				-- 那一版负责单实例、清 sway 死后留下的孤儿微信、优雅退出后快照
				-- 登录态（/home/box/.xwechat-snap）。直接起 sway 就会出现
				-- 「sway=0 但 wechat=1」的孤儿，下次启动撞掉登录态、掉扫码页。
				--
				-- 点微信 = 起会话 + 后台跑 wx-login.lua 把登录页的绿按钮点掉。
				-- 这个自动点被拆过一次（2026-12-09 23:44）：那时 LOGIN 判据只有
				-- green > T_GREEN 一条，主界面的在线绿点/未读圆点凑了 44 px 越线，
				-- 脚本按绿像素均值点了 (638,824)，把已登录的微信点出「退出登录」。
				-- 现在 wx-login.lua 不再靠"白色占比猜状态"，只在**原图全分辨率**上
				-- 找一块实心绿矩形（微信绿 #07C160，填充率>0.45、宽高比 1.5~9、
				-- 40<=w<=W/2、14<=h<=H*0.18），找到就点它的中心。
				-- 散落的绿点（在线圆点/未读点/绿头像）不成块，已登录的主界面
				-- 因此一个像素都不会被点。
				-- 反过来 MAIN 也加了白屏闸：微信刚启动那一帧整屏纯白(white≈0.996,
				-- trans≈82)，曾被当成主界面直接退出，登录页画出来时已经没人点了
				-- （2026-12-09 23:53 现象：点微信不自动登录）。
				-- 自动点登录不写在这条命令里：launcher 会把它包成
				-- `sh -c '<cmd>; echo $? >rc'`，末尾挂 `&` 就变成 `& ; echo`
				-- → `sh: Syntax error: ";" unexpected`，整个会话起不来
				-- （2026-12-09 23:57 实测，/tmp/desktop-launch.log 里 exit 1s）。
				-- 点击放在 wx-session.sh 内部起，那条路没有 wrapper 约束。
				"systemctl restart lite-pane.service >/dev/null 2>&1; "
				.. AS_BOX .. "/opt/desktop/bin/wx-session.sh"),
		})
	elseif exists("/opt/wechat/wechat") then
		add_app({
			name = "微信", kind = "wechat", meta = "聊天", order = 30,
			cmd = env("DESKTOP_WECHAT_CMD",
				AS_BOX .. "dbus-run-session -- cage -- /opt/wechat/wechat --no-sandbox "
				.. "--ozone-platform=wayland --disable-dev-shm-usage "
				.. "--window-size=1280,720 --start-maximized"),
		})
	end
	-- 阅读器：不带文件「空转启动」native-reader，进它自己的书架（目录浏览 +
	-- 最近在读）。带文件开书还是走 core/launcher.lua 的 open_ebook（同一个
	-- 二进制、同样的 cd + READER_ROOT，别在这儿另写一套）。
	if exists(M.reader_cmd) then
		add_app({
			-- 图标用阅读器自己的（assets/icons/reader.png，取自
			-- /opt/reader/assets/icons/native-reader.bmp），不用类别 ebook.png
			name = "阅读器", kind = "ebook", meta = "看书", app = true, icon = "reader", order = 120,
			cmd = ("cd '%s' && READER_ROOT='%s' %s exec '%s'"):format(
				M.reader_root, M.reader_root, M.reader_env, M.reader_cmd),
		})
	end
	-- 手机遥控（H5）：扫一下就是 8081 那个遥控页。
	-- 二维码**不在本地预生成**：图标与弹窗都在用到那一刻现取
	-- http://127.0.0.1:8081/qr.png（core/qr.lua → nginx qr.lua 现场出图，
	-- IP 由 getifaddrs 现取），DHCP 换 IP / 改端口都不用重新生成文件。
	-- 图标必须用它**自己**那张码（M.qr_urls.qr_remote，跟点开这格弹出来的
	-- 是同一个 URL、同一份字节，装的是 http://<IP>:8081/）。
	-- 别再写成 "qr" —— 那是设置页 8080 的码，扫首页第一格会打开设置页。
	-- 位置：用户 2026-12-13 要求「遥控放第一个图标」→ order = 5，比 lite(10) 还前。
	-- 不能再用 last = true：那是「钉到整行最右、排在 U 盘之后」，跟第一个互斥。
	add_app({ name = "遥控", kind = "qr_remote", icon = "qr_remote", order = 5 })
	-- 设置（第 4 格）：扫一下就是 8080 那把「设置」页
	-- （openresty site-setup.conf，页面 remote/www/setup.html：模型 / NAS 两个 tab）。
	-- 图标与弹窗都现取 M.qr_urls.qr（8080 /qr_code，IP 由 qr.lua 现取），
	-- 没有本地预生成文件，换 IP/端口也不用重跑任何脚本。
	-- 首页顺序由 order 决定（core/appreg.lua 按 (order, seq) 排），不是注册先后：
	-- 遥控 5 / lite 10 / 音乐 20 / 微信 30 / 设置 40 / 浏览器 50 / 本机 60 / NAS 70，
	-- 其余 app 排在后面（游戏 80、hello 100（demo 默认隐藏）、小白云 110、
	-- 阅读器 120）。这里**不能**再用 last = true：那是「钉到整行最右、
	-- 排在 U 盘之后」，设置要排第 4 就必须走 order。
	add_app({ name = "设置", kind = "qr", order = 40 })
end

-- 注册表句柄照给一份：别的模块（main / 外部脚本 / agent 写的 app）
-- 通过 cfg.appreg 就能 register/hide/show，不必再 require 一遍。
M.appreg = appreg

-- 隐藏态落盘：一行一个名字（'#' 注释）。桌面重启后仍然保持——
-- 用户把不用的格子收起来，不该每次开机再收一遍。文件不存在就全显示。
M.apps_hidden_file = env("DESKTOP_APPS_HIDDEN",
	(env("HOME", "/root")) .. "/.config/desktop/apps.hidden")
appreg.load(M.apps_hidden_file)

-- demo（hello 样板）默认收起：首次开机种下隐藏态（落盘到 apps.hidden），
-- 之后用户自己 appreg.show("hello") 就真显示，不会被这里每次强行藏回去。
if not exists(M.apps_hidden_file) and appreg.get("hello") then appreg.hide("hello") end

-- 外部注册方：给一个 lua 文件，里面用传进来的 appreg 注册格子，
-- 不用改这份 config（agent 按用户要求"加个图标"最省事的就是这条路）。
-- 写坏了只记一笔，不拖死桌面。
M.apps_file = env("DESKTOP_APPS_FILE", "")
if M.apps_file ~= "" and exists(M.apps_file) then
	local chunk, lerr = loadfile(M.apps_file)

	if chunk then
		local ok, e = pcall(chunk, appreg)

		if not ok then M.apps_file_err = tostring(e) end
	else
		M.apps_file_err = tostring(lerr)
	end
end

-- 兼容老调用方：只读快照（含隐藏项）。画格子请走 appreg.list()。
M.apps = appreg.all()
M.launch_log = env("DESKTOP_LAUNCH_LOG", "/tmp/desktop-launch.log")

-- 外部 app 的自动化口 / 状态文件：桌面把它们汇总成一份语义 state 给 agent，
-- 模型就不用自己挨个 socket 去问，也不用看截图猜"在播什么、播到第几秒"。
M.reader_sock = env("READER_AUTOMATION_SOCK", "/tmp/native-reader-automation.sock")
M.play_sock = env("PLAY_SOCK", "/tmp/play.sock")
M.play_state = env("DESKTOP_PLAY_STATE", "/tmp/play.state")

-- 能力白名单开关：默认不让 agent 关掉桌面/外部 app 这类动作
M.allow_quit = env("DESKTOP_ALLOW_QUIT", "") ~= ""
-- 播放器上屏看门狗：play.sh 自己打的 RENDER: <后端> (caps …) 是唯一可信判据
M.play_log = env("DESKTOP_PLAY_LOG", "/tmp/play.log")
M.play_onscreen_ms = tonumber(env("DESKTOP_PLAY_ONSCREEN_MS", "25000") or 25000)

-- 文件分类：扩展名 → 类别。
-- md/markdown 归 ebook：阅读器自己解析（lua/ui/md.lua 排版，能出标题/表格/
-- 代码块），不走 mupdf 的 detect，所以这里进 ebook 是对的。
local KIND = {
	ebook = {
		epub = true, pdf = true, txt = true,
		md = true, markdown = true, mdown = true, mkd = true,
		mdwn = true, mdtxt = true, mdtext = true, mkdn = true,
		mobi = true, azw = true, azw3 = true, fb2 = true, cbz = true,
		cbr = true, chm = true, djvu = true, xps = true, ofd = true,
	},
	video = {
		mp4 = true, mkv = true, avi = true, ts = true, m2ts = true,
		mov = true, webm = true, flv = true, rmvb = true, wmv = true,
		mpg = true, mpeg = true, m4v = true, ["3gp"] = true,
	},
	audio = {
		mp3 = true, flac = true, wav = true, aac = true, m4a = true,
		ogg = true, ape = true, opus = true, wma = true, dts = true,
	},
	image = {
		jpg = true, jpeg = true, png = true, bmp = true, gif = true,
		webp = true, tif = true, tiff = true,
	},
	-- 脚本 / 源码 / 配置：交给 vim 看（只读，不是编辑器入口）。
	-- 注意别加 txt / md：那是 ebook，归阅读器。
	text = {
		sh = true, bash = true, zsh = true, py = true, lua = true,
		c = true, h = true, cc = true, cpp = true, hpp = true, js = true,
		ts = true, json = true, go = true, rs = true, java = true,
		sql = true, conf = true, cfg = true, ini = true, toml = true,
		yaml = true, yml = true, service = true, socket = true, timer = true,
		env = true, mk = true, cmake = true, patch = true, diff = true,
		css = true, html = true, htm = true, xml = true, desktop = true,
		rules = true, vim = true, cs = true, php = true, rb = true,
	},
}

M.KIND = KIND

function M.ext(name)
	local e = tostring(name):match("%.([%w]+)$")

	return e and e:lower() or ""
end

function M.kind_of(name, is_dir)
	if is_dir then return "dir" end
	local e = M.ext(name)

	for k, set in pairs(KIND) do
		if set[e] then return k end
	end
	return "other"
end

-- 类别 → 人类可读 / 图标色
M.KIND_LABEL = {
	dir = "文件夹", ebook = "电子书", video = "视频",
	audio = "音频", image = "图片", other = "文件", text = "脚本",
	-- 首页 fixture：底部状态栏用它代替「文件」
	nas = "网络存储", host = "本机", browser = "浏览器", wechat = "微信",
}

return M

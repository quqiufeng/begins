-- core/launcher.lua — 按文件类型开 app（电子书 → reader，影音 → player）
--
-- 桌面自己就是 SDL 全屏的唯一持有者，所以套路固定：
--   screen:suspend()  →  跑外部命令（前台阻塞）  →  screen:resume()
-- 外部命令一律 </dev/null 并从 /tmp/desktop-launch.log 里留痕，出事可查。
--
-- 命令模板可用环境变量覆盖，方便开发机上用假命令验证流程：
--   DESKTOP_READER_CMD=/opt/reader/build/native-reader
--   DESKTOP_PLAY_CMD=/opt/player/play.sh
--   DESKTOP_READER_SCRIPT="luajit /opt/reader/main.lua %s"   （%s = 文件路径）

local ffi = require("ffi")
local dav = require("core.dav")
local fbcon = require("util.fbcon")

local M = {}
M.__index = M

local function shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

M.shq = shq

function M.new(cfg, screen, chrome)
	return setmetatable({ cfg = cfg, screen = screen, chrome = chrome }, M)
end

local function apply_template(tpl, path)
	return (tpl:gsub("%%s", function() return shq(path) end))
end

function M:has_reader()
	local cfg = self.cfg

	if cfg.reader_script ~= "" then return true end
	local f = io.open(cfg.reader_cmd, "r")

	if f then f:close(); return true end
	return false
end

function M:has_player()
	local cfg = self.cfg

	if cfg.play_script ~= "" then return true end
	local f = io.open(cfg.play_cmd, "r")

	if f then f:close(); return true end
	return false
end

-- 外部命令一律 setsid 起在独立会话里：进程组独立，失败时能整组收掉。
-- 顺带拿到 pid，才能在等的时候做「到底上屏了没」看门狗 —— play.sh 碰到
-- 盒子硬解不认的编码（H.264）会卡在等播放器退出，前台阻塞就成了桌面假死。
local ffi = require("ffi")

pcall(ffi.cdef, [[
	int kill(int pid, int sig);
	int usleep(unsigned int usec);
]])

local SIGTERM, SIGKILL = 15, 9

local function alive(pid)
	return ffi.C.kill(pid, 0) == 0
end

-- 读日志尾部（上限 64KB）。不看 offset：play.sh 每次开播都会截断重写，
-- 新内容长度常和老内容几乎一样，按 offset 增量读会正好漏掉末尾那几行判据。
-- 日志本身只有几 KB，每 200ms 整读一遍最省心。
local function scan_log(path)
	local f = io.open(path, "rb")

	if not f then return "" end
	local size = f:seek("end") or 0
	local start = size > 65536 and size - 65536 or 0

	f:seek("set", start)
	local s = f:read("*a") or ""

	f:close()
	return s
end

local function group_kill(pid)
	ffi.C.kill(-pid, SIGTERM)
	for _ = 1, 10 do
		ffi.C.usleep(50000)
		if not alive(pid) then return true end
	end
	ffi.C.kill(-pid, SIGKILL)
	ffi.C.usleep(200000)
	return not alive(pid)
end

-- 收掉正在独占屏幕的外部 app（播放中按「返回」= 退出播放）。
-- 只在 M:run 的等待期内有意义：pid 不在就返回 false，让调用方照常回 busy。
-- 例外：opts.bg 起的 term app（lite 终端）按「返回」不是退出 —— 见 M:detach。
function M:stop()
	local pid = self.pid

	if not pid or self.stopped or not alive(pid) then return false end
	self.stopped = true
	if self.bgable then
		-- 放后台：进程（和它上面的会话/正在跑的任务）留着，只把显示器还给桌面。
		self.detached = true
		return true
	end
	-- 进程组整组收：play.sh 的 trap 会跑 do_stop（放回 fbcon、清 state），
	-- 真卡死了 group_kill 自己会升级到 SIGKILL。
	group_kill(pid)
	-- 收掉之后立刻补一层遮罩：lite.sh 是经 openvt 起 fbterm 的，而 openvt 自己
	-- 给子进程 setsid —— fbterm 落在新 session 里，group_kill 按进程组杀不到它，
	-- 它会变成 PPID=1 的孤儿继续 mmap /dev/fb0 往上画字。于是「按返回收掉 lite」
	-- 之后，桌面一放开 DRM master（开任何 app 都要放），主 plane 扫到的就是那块
	-- 还被活进程刷新的 fb0 —— 表现是「点开什么都先秒出 lite」（2026-12-06 实测：
	-- fbterm pid 2164 PPID=1 仍在涨 CPU tick）。lite.sh 的 cleanup 也补了同一刀，
	-- 这里再冻一次是给「它没来得及跑 trap」留后手，两手都要。
	fbcon.term_pause()
	fbcon.wall(true)
	return true
end

-- 有个外部 app 正在独占屏幕？（pump 里用来判"返回"该不该收掉它）
function M:busy()
	return self.pid ~= nil
end

-- 后台里那些还活着的 term app（按「返回」挂上去的），只记最近一个：
-- 桌面上一次只显示一个 app，多开是另一件事。
function M:bg_alive()
	local b = self.bg

	if not b or not b.pid then return nil end
	if not alive(b.pid) then self.bg = nil; return nil end
	return b
end

-- term app（lite 终端）的键盘闸门：它在 VT1 上跑，键盘得落回 tty 才敲得进去。
-- keybd 常驻并且在 evdev 上做了 EVIOCGRAB，不停掉它 tty 一个键都收不到；
-- 回桌面这一侧必须再起回来 —— 而 lite.sh 的 trap 只在它自己退出时才跑，
-- 「放后台」这条路它不会退出，所以起 keybd 是桌面自己的责任。
local TERM_VT = tonumber(os.getenv("TERM_VT") or "") or 1
local VTCON = os.getenv("VTCON_BIND") or "/sys/class/vtconsole/vtcon1/bind"

local function term_gate(desktop)
	local cmd = desktop
		and "systemctl start --no-block keybd >/dev/null 2>&1"
		or "systemctl stop keybd >/dev/null 2>&1"

	os.execute(cmd)
end

-- tty1 要有字形得让 fbcon 绑回来（lite.sh 起新实例时做的是同一件事，
-- 那边注释解释了为什么不给 openvt 传 -s）。
local function fbcon_bind()
	local f = io.open(VTCON, "w")

	if not f then return false end
	f:write("1")
	f:close()
	return true
end

-- opts.watch = { log, pat = 上屏判据, fail = 失败判据, ms = 宽限毫秒 }
-- opts.bg    = true → 按「返回」不是退出，是把这个 app 挂到后台继续跑（term app）
-- 给了 watch 就边等边看：日志出现 fail 立刻收掉，宽限期内没出现 pat 也收掉。
-- 启动分段打点（/tmp/launch.log）：点下到 cage exec 之间是黑屏，秒数要能查
local function mark(tag)
	local f = io.open("/proc/uptime", "r")
	local up = f and f:read("*l") or ""
	if f then f:close() end
	local g = io.open("/tmp/launch.log", "a")
	if g then g:write((up:match("^(%S+)") or "0"), " ", tag, "\n") g:close() end
end

function M:run(label, cmd, opts)
	local cfg, screen = self.cfg, self.screen

	opts = opts or {}
	-- 正在独占屏幕的是谁：自动化口在 busy 期间要能自报家门（wx-bridge 靠
	-- 「busy: lite …」判断前台就是它、可以照常往里塞字）。
	self.label = label
	self.bgable = opts.bg and true or nil
	-- keep_kbd：这个 app 跑在 VTx 上（lite 终端），keybd 不能停 —— 停了遥控器
	-- 就没有任何入口回桌面（返回/主页全靠桌面 busy 口子）。跟 bg 无关。
	self.keep_kbd = opts.keep_kbd and true or nil
	local prev = self.bgable and self:bg_alive() or nil
	local pid, watch

	if prev then
		-- 上次按「返回」把它挂后台了，还活着：别再起第二个。
		-- VT1 上已经有 lite 在占 console，新实例的 openvt 必然失败（rc=8），
		-- 而且它自己的退出码会被 openvt 的 rc 顶掉 —— 只把显示器交回去。
		pid = prev.pid
		self.chrome:toast(("切回 %s …（返回 = 放后台继续跑）"):format(label), 3)
		if screen.ren then screen.sdl.present(screen.ren) end
		-- bg app（lite 终端）期间绝不能停 keybd：遥控器上「返回」正是靠 keybd
		-- 打到自动化口才有的。停了它，用户就再也回不到桌面（实测卡在 VT1）。
		if not self.bgable then term_gate(false) end
		screen:suspend()
		mark("suspend_done")
		fbcon_bind()
		-- 桌面持有显示器期间把 bg 的 lite 冻住了（见 util/fbcon.term_pause），
		-- 要交给 VT 之前先解冻，否则切过去是一屏冻住的旧字。
		fbcon.term_wake()
		os.execute(("chvt %d >/dev/null 2>&1"):format(TERM_VT))
	else
		mark("run_enter")
		self.chrome:toast(self.bgable
			and ("启动 " .. label .. " …（返回 = 放后台继续跑）")
			or ("启动 " .. label .. " …（退出后自动回桌面）"), 4)
		if screen.ren then screen.sdl.present(screen.ren) end
		mark("toast+present")
		-- 让出 master 的空档（suspend 到子进程上屏之间）里，fbcon 会立刻把
		-- 命令行推上主 plane：读文件开头说的「闪回命令行」。先解绑再放手。
		fbcon.hold()
		mark("fbcon_hold")
		-- 非 term app：VT1 上常驻的 lite 若还在画，master 空档里屏上就是它
		-- （「点什么都显示 lite」）。冻住 + 铺壁纸，露出的是壁纸。
		if not self.bgable and not self.keep_kbd then
			fbcon.term_pause()
			mark("term_pause")
			-- 浏览器：chromium 在 A55 上要 4.5~4.9s 才可交互（分段实测见
			-- config.lua 浏览器 cmd 上的注释），这期间主 plane 上是空的。
			-- 铺一张首页快照，点下去是「立刻就是首页」，真起来后同图无缝接上。
			if label == (cfg.KIND_LABEL and cfg.KIND_LABEL.browser) then
				fbcon.wall_home()
				mark("wall_home")
			else
				fbcon.wall(true)
				mark("wall")
			end
		end
		-- 反过来：term app（lite）自己就是 VT1 上那个 fbterm，起来前先解冻，
		-- 否则切过去是一屏冻住的旧字（lite.sh 里也兜了一次，两手都要）。
		if self.keep_kbd then fbcon.term_wake() end
		screen:suspend()
	end

	local rcfile = cfg.launch_log .. ".rc"
	watch = opts.watch
	-- 起播前的日志基线：这条日志是复用的（play.sh 未必清空），
	-- 上一次的 FAIL/RENDER 行不能算这一次的，所以先记下旧内容，扫描时剥掉。
	local baseline = watch and watch.log and scan_log(watch.log) or ""
	local err, killed, why

	if not pid then
		-- rcfile 里落退出码：setsid 之后 shell 不再是我们等的那个子进程
		os.remove(rcfile)
		-- bg app 期间遥控器「返回」还得能打到桌面（keybd 不许停），
		-- deploy/lite.sh 认这个变量：置位就不停 keybd，键盘不再交还 tty。
		local env = (self.bgable or self.keep_kbd) and "LITE_KEEP_KEYBD=1 " or ""
		local full = ("setsid sh -c %s </dev/null >>%s 2>&1 & echo $!"):format(
			shq(env .. cmd .. "; echo $? >" .. shq(rcfile)), shq(cfg.launch_log))
		mark("popen")
		local h = io.popen(full)

		pid = h and tonumber(h:read("*l") or "") or nil
		if h then h:close() end
	end

	-- 外部 app 跑着的时候，"返回"只有一个含义：收掉它回桌面（bg app 是挂后台）。
	-- 遥控器（keybd/自动化口）在 pump 里调 M:stop()，这里置 stopped，
	-- 等待循环随即结束，退出码/看门狗都不再当错误报。
	self.pid, self.stopped, self.detached = pid, nil, nil

	local t0 = os.time()

	if pid then
		local waited, grace = 0, math.floor((watch and watch.ms or 0) / 200)
		local onscreen = not watch  -- 没给看门狗就当已上屏

		while alive(pid) do
			-- 外部 app 独占屏幕期间桌面主循环是停的，但遥控器（keybd）还在每 800ms
			-- ping 一次。这里不伺候它，accept 队列一满，所有按键判定都会掉到兜底
			-- shell 上——表现就是"播放中按键全没反应"。所以边等边 pump 自动化口。
			if self.pump then pcall(self.pump) end
			-- 按了「返回」要挂后台：进程还活着是预期的，别在这儿干等它退出。
			if self.detached then break end
			if not onscreen then
				local s = scan_log(watch.log)

				if baseline ~= "" and s:sub(1, #baseline) == baseline then
					s = s:sub(#baseline + 1)
				end

				local bad = watch.fail and ("\n" .. s):match(watch.fail)

				if bad then
					group_kill(pid)
					killed, why = true, bad
					break
				end
				if s:find(watch.pat) then
					onscreen = true
				else
					waited = waited + 1
					if waited > grace then
						group_kill(pid)
						killed = true
						break
					end
				end
			end
			ffi.C.usleep(200000)
		end
	else
		-- 连 pid 都拿不到（setsid/io.popen 出事）就退回老路
		err = ("无法启动：%s"):format(cmd)
	end

	local detached = self.detached

	-- 桌面已经是 sway 的 wayland 客户端（微信会话「返回」后的常态）：
	-- 下面整段收尾都是 KMSDRM 语义 —— screen:resume() 会去 SDL_VideoInit("kmsdrm")，
	-- 而 card0 还在 sway 手里，据 main.lua boot 的实测那条路会卡在 DRM_IOCTL 里不返回，
	-- 直接把桌面冻死。窗口是合成器给的，屏也在，什么都不用做。
	local on_wl = screen.ren ~= nil
		and tostring(screen.driver or ""):lower():find("wayland", 1, true) ~= nil
	local ok, rerr

	if on_wl then
		-- wayland 客户端窗活着 = 屏已经有了，收尾到此为止。
		ok = true
	else
		if detached then
			-- 放后台：先解绑 fbcon（否则 master 空档里它把 tty1 推上主 plane），
			-- resume 拿回显示器后再把 keybd 起回来，遥控器才继续能按键。
			fbcon.hold()
		end
		-- 「app 一返回，桌面就必须接管显示器」：进程退出到 DRM fd 全关之间有几百毫秒
		-- 空档，resume 一次失败不认账 —— 轮询 3s，别让桌面停在没窗口的状态里等人再点。
		for i = 1, 12 do
			ok, rerr = screen:resume()
			if ok then break end
			if i < 12 then ffi.C.usleep(250000) end
		end
		if detached then term_gate(true) end
		-- 回桌面这条路也要冻住它：back 到桌面后 lite 还在后台跑，不冻它就又会
		-- 在下一个 master 空档里把整屏刷成 lite。
		if detached then fbcon.term_pause() end
		-- resume 成功时桌面已拿回 master，rebind 不会真扫出命令行；
		-- resume 失败也必须 rebind，否则命令行一直黑着。
		fbcon.release()
	end
	local stopped = self.stopped

	self.pid, self.stopped, self.detached = nil, nil, nil
	-- 后台句柄：活着才算（挂上去之后它自己退出 = 下次开新实例）
	if detached and pid and alive(pid) then
		self.bg = { pid = pid, label = label, cmd = cmd, ts = os.time() }
	else
		self.bg = nil
	end
	do
		local lf = io.open(cfg.launch_log, "a")

		if lf then
			lf:write(("[%s] %s pid=%s %s %.0fs\n"):format(
				os.date("%H:%M:%S"), label, tostring(pid),
				detached and "detached:bg"
					or stopped and "stopped:user"
					or killed and ("killed:" .. tostring(why or "no-onscreen"))
					or "exit",
				os.time() - t0))
			lf:close()
		end
	end

	if not ok then return false, "恢复桌面失败：" .. tostring(rerr) end
	-- 用户按「返回」主动收掉（或挂后台）的：算正常退出，别报成启动失败/退出码非 0
	if detached or stopped then return true end
	if err then return false, err end
	if killed then
		if why then
			return false, ("%s 启动失败：%s（已收掉，看 %s）")
				:format(label, why, watch.log or cfg.launch_log)
		end
		return false, ("%s 没能上屏（%.0fs 内日志没有上屏判据，已收掉）— 看 %s")
			:format(label, (watch.ms or 0) / 1000, watch.log or cfg.launch_log)
	end
	local code = 0
	local f = io.open(rcfile, "r")

	if f then code = tonumber(f:read("*l") or "") or 0; f:close() end
	if code ~= 0 then
		return false, ("%s 退出码 %s（日志 %s）"):format(label, tostring(code),
			cfg.launch_log)
	end
	return true
end

-- NAS 上的文件不能直接给 reader/预览器（它们只认本地路径）：
-- 先按需下到缓存（同大小直接复用），返回本地路径。
function M:stage(item)
	local cfg = self.cfg

	if not dav.is_dav(item.path) then return item.path end
	local dest = dav.cache_path(cfg, item.path)

	self.chrome:toast(("从 NAS 取 %s …"):format(item.name), 3)
	if self.screen and self.screen.ren then self.screen.sdl.present(self.screen.ren) end
	local p, err = dav.download(cfg, item.path, dest)

	if not p then return nil, "NAS 下载失败：" .. tostring(err) end
	return p
end

function M:open_ebook(item)
	local cfg = self.cfg
	local cmd

	item = { path = self:stage(item) or item.path, name = item.name }
	if cfg.reader_script ~= "" then
		cmd = apply_template(cfg.reader_script, item.path)
	else
		-- reader（src/main.c）用相对路径 dofile("lua/ui/app.lua")，
		-- 所以必须先 cd 到它的根目录，否则从桌面目录启动必然找不到脚本。
		local root = cfg.reader_root or "/opt/reader"

		-- 环境（LD_LIBRARY_PATH / LUA_CPATH）统一由 cfg.reader_env 给：
		-- libmupdf 无 RUNPATH、cjson 盒上无包，缺一样 reader 起不来。
		cmd = ("cd %s && READER_ROOT=%s %s %s %s"):format(shq(root), shq(root),
			cfg.reader_env or "", shq(cfg.reader_cmd), shq(item.path))
	end
	return self:run("阅读器", cmd)
end

-- 纯音频：mp3/flac/wav/aac/m4a。绝不能交给 play.sh（那是 V4L2 硬解视频链，
-- 没有视频流会立刻 "没有视频流" 退出，用户看到的就是「音乐格式不支持」）。
-- 这条路只做一件事：把文件交给 vlc（没装就用 mpv）出声，不放视频、
-- 也不要上屏看门狗——音乐没有 "RENDER:" 那一行，等它反而会被当成失败掐掉。
function M:open_audio(item)
	local cfg = self.cfg
	local arg = item.path
	local nas = dav.is_dav(item.path) and dav.conf(cfg) or nil

	-- 外部播放器只认 http(s)：dav:// 是 play.sh 的私有协议，mpv 拿到会
	-- "Failed to recognize file format" 秒退（日志里就是「音乐 exit 1s」）。
	-- 认证塞进 userinfo（mpv 认），vlc 另外给 --http-user/--http-pwd。
	if nas then
		arg = dav.stream_url(nas, dav.remote(item.path))
	end
	if (cfg.music_cmd or "") == "" and (cfg.music_script or "") == "" then
		return nil, "没装音乐播放器（vlc / mpv 都不在）"
	end

	local cmd

	if cfg.music_script ~= "" then
		cmd = apply_template(cfg.music_script, arg)
	else
		local base = cfg.music_cmd:match("([^/]+)$") or cfg.music_cmd

		if base:match("vlc$") then
			local auth = ""

			if nas then
				auth = (" --http-user=%s --http-pwd=%s"):format(
					shq(nas.user or ""), shq(nas.pass or ""))
			end
			cmd = ("%s --play-and-exit --no-video --no-one-instance%s %s")
				:format(shq(cfg.music_cmd), auth, shq(arg))
		elseif base == "ffplay" then
			-- ffplay 不开窗口：-nodisp 纯音频，-autoexit 播完自己退。
			-- NAS 的认证只能塞 URL userinfo（ffmpeg 认），没有命令行开关。
			cmd = ("%s -nodisp -autoexit -loglevel error %s")
				:format(shq(cfg.music_cmd), shq(arg))
		elseif base == "mpv" then
			cmd = ("%s --no-video --really-quiet --no-resume-playback %s")
				:format(shq(cfg.music_cmd), shq(arg))
		else
			cmd = ("%s %s"):format(shq(cfg.music_cmd), shq(arg))
		end
	end
	return self:run("音乐", cmd)
end

-- 脚本 / 源码 / 配置：交给 vim 看。view.sh 自己处理「VT 上跑 vim」和
-- 退出后把屏幕还给桌面（它和 lite.sh 一样要停 keybd、绑 fbcon），
-- 所以这里只负责起进程、等它退出，不起看门狗（vim 没有上屏判据行）。
function M:open_text(item)
	local cfg = self.cfg

	if cfg.view_script ~= "" then
		return self:run("Vim", apply_template(cfg.view_script, item.path))
	end
	local f = io.open(cfg.view_cmd, "r")

	if not f then return nil, "没找到 vim 启动脚本：" .. tostring(cfg.view_cmd) end
	f:close()
	return self:run("Vim", ("%s %s"):format(shq(cfg.view_cmd), shq(item.path)))
end

function M:open_media(item)
	local cfg = self.cfg
	local cmd
	-- 影音不用下载：play.sh 认 dav:// 地址，认证自己从 .env 补，边播边取
	local arg = item.path

	if dav.is_dav(item.path) and dav.conf(cfg) then
		arg = dav.play_arg(cfg.nas, item.path)
	end

	if cfg.play_script ~= "" then
		cmd = apply_template(cfg.play_script, arg)
	else
		cmd = ("%s %s"):format(shq(cfg.play_cmd), shq(arg))
	end
	-- 播放器要看「上屏判据」：play.sh 只认 RENDER:/PLAY: 两行，别靠屏幕亮没亮。
	-- 播放器起不来（片源/供流/参数任何一处挂掉）会让 play.sh 卡在等播放器退出，
	-- 没有看门狗时桌面就是全程假死。注意别把这归给「编码不支持」：H.264 硬解是通的
	-- （2026-11-19 实测 1080p 29.4fps），黑屏多是 spawn argv 被截断/空流。
	return self:run("播放器", cmd, {
		watch = {
			log = cfg.play_log,
			pat = "RENDER: %a[%w_]* %(caps", -- 不锚行首：RENDER 行前面还有 aout/AUDIO
			fail = "\n(FAIL [^\n]*)",  -- 播放器判的死局，立刻收
			ms = cfg.play_onscreen_ms,
		},
	})
end

-- 统一入口：返回 "into"（进目录）| "opened" | nil, err
function M:open(fs, preview, item)
	item = item or fs:current()

	if not item then return nil, "没有选中项" end
	if item.dir then
		local ok, err = fs:enter()

		if not ok then return nil, err end
		return "into"
	end
	local kind = item.kind

	-- 进入型 app（NAS / 本机）：不起进程，只是把目录切过去
	if item.goto and item.goto ~= "" then
		local ok, err = fs:scan(item.goto)

		if not ok then return nil, err end
		return "into"
	end
	-- 二维码：书架上的图标只有几十像素，手机对不上焦，交回 main 画全屏
	-- （任意键关掉，见 main.lua 的 qr_on / draw_qr）。
	-- qr = 8080 /qr_code（设置页）；qr_remote = 8081 /qr.png（遥控页）。
	-- 两种都只是「把 kind 原样交回去」——图片是 main 里现从本机 openresty 取的
	-- （core/qr.lua），桌面不再预生成任何 qr.png。
	if kind == "qr" or kind == "qr_remote" then return kind end
	-- 直出 app：没有文件参数，起进程后等它退出，桌面自动回来（run 里已 suspend）
	-- item.bg = true 的（lite 终端）：按「返回」挂后台继续跑，再点图标切回去
	if item.app then
		if not item.cmd or item.cmd == "" then
			return nil, "没配置启动命令：" .. tostring(item.name)
		end
		-- keep_kbd 必须跟着传：lite 终端的 config 里是 keep_kbd = true，
		-- 早先这里只传 bg，于是 lite.sh 看不到 LITE_KEEP_KEYBD，照样把 keybd
		-- 停掉 —— 遥控器事件到不了 tty1，进了命令行就再也按不出「返回」。
		return self:run(item.name, item.cmd, { bg = item.bg, keep_kbd = item.keep_kbd })
			and "opened", nil
	end

	if kind == "ebook" then
		if not self:has_reader() then
			return nil, "没找到阅读器：" .. tostring(self.cfg.reader_cmd)
		end
		return self:open_ebook(item) and "opened", nil
	elseif kind == "audio" then
		-- 音乐单走一条路（见 open_audio），别再喂给硬解视频链
		local ok, err = self:open_audio(item)

		if err then return nil, err end
		return ok and "opened", nil
	elseif kind == "video" then
		if not self:has_player() then
			return nil, "没找到播放器：" .. tostring(self.cfg.play_cmd)
		end
		return self:open_media(item) and "opened", nil
	elseif kind == "text" then
		local ok, err = self:open_text(item)

		if err then return nil, err end
		return ok and "opened", nil
	elseif kind == "image" then
		-- 播放列表里是 NAS 上的 dav 路径，解码器只认本地文件：
		-- 把 stage 注入预览器，翻到哪张就下哪张（同大小复用缓存）。
		preview.stage = function(it) return self:stage(it) end
		local ok, err = preview:show(fs, item.path)

		if not ok then return nil, err end
		return "opened"
	end
	return nil, ("不知道怎么打开：%s"):format(item.name)
end

return M

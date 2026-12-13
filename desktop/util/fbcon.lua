-- util/fbcon.lua — 让出 DRM master 的空档里，别让 fbcon 把命令行推上屏
--
-- 桌面是 KMSDRM 全屏：只要它持有 master，内核就把 fbdev 客户端挡在外面。
-- 而打开阅读器/播放器时我们必须先 suspend()（销毁 window/renderer → 释放 master），
-- 这个空档里 fbcon（vtcon1，bind=1）会立刻把 tty1 的文本重新推上主 plane：
-- 屏幕闪一下命令行，然后子进程拿到 master 再 modeset → HDMI 重新锁存 → 电视
-- 弹「当前信号信息」黄条。play.sh 里 fbcon_hold/fbcon_release 是同一个道理，
-- 这里是桌面侧的对应实现（桌面自己也可能是那个「放手的进程」）。
--
-- 约定：谁 hold 谁 release；持有期间写 /tmp/desktop-fbcon.owner，
-- play.sh 见到这个文件就不在退出时 rebind（否则它会抢在桌面 resume 之前把
-- 命令行推上屏，闪回照旧）。

local M = {}

local OWNER = "/tmp/desktop-fbcon.owner"
M.OWNER = OWNER

local function read_file(p)
	local f = io.open(p, "rb")

	if not f then return nil end
	local s = f:read("*a")

	f:close()
	return s
end

local function write_file(p, s)
	local f = io.open(p, "wb")

	if not f then return false end
	f:write(s)
	f:close()
	return true
end

-- 找 fbcon 那个 vtcon 的 bind 文件（name 里带 frame / fbcon）
local function bind_path()
	local p = io.popen("ls -d /sys/class/vtconsole/vtcon*/bind 2>/dev/null")

	if not p then return nil end
	for line in p:lines() do
		local name = read_file((line:gsub("/bind$", "/name"))) or ""

		if name:lower():find("frame") or name:lower():find("fbcon") then
			p:close()
			return line
		end
	end
	p:close()
	return nil
end

local held = false

-- 解绑 fbcon：之后没人抢主 plane，master 空档里画面停在最后一帧。
function M.hold()
	if held then return true end
	local b = bind_path()

	if not b then return false end
	local owner = read_file(OWNER) or ""

	-- 别人（play.sh）已经挡着了也一样：只是把 owner 记成桌面
	write_file(OWNER, tostring(os.time()))
	held = true
	if (read_file(b) or ""):match("^%s*0") then return true end
	if not write_file(b, "0") then held = false; return false end
	return true
end

-- 收尾：默认**不再** bind 回 fbcon。
--
-- 以前这里 rebind，实测这就是「退出播放器/阅读器时电视弹信号信息条」的
-- 那一下：fbcon 绑回去会把主 plane 的 CRTC 模式改成它自己的 1920x1080，
-- 桌面紧接着 resume 又摆回 3840x2160 —— HDMI 一退一锁两次，电视机跟丢
-- 信号就弹黄条。rebind 换来的只是「tty1 能看到命令行」，盒子是常显设备，
-- 这个收益为零。
-- 需要命令行时手动来一句：echo 1 > /sys/class/vtconsole/vtcon1/bind
-- （或 FBCON_REBIND=1 起桌面）。
function M.release()
	if not held then return false end
	held = false
	os.remove(OWNER)
	if os.getenv("FBCON_REBIND") == "1" then
		local b = bind_path()

		if not b then return false end
		if (read_file(b) or ""):match("^%s*1") then return true end
		return write_file(b, "1")
	end
	return true
end

-- ---------- 壁纸 ----------
-- fbcon 解绑之后，主 plane 在「没人持有 DRM master」的空档里显示的是驱动
-- 注册的模拟 fbdev（/dev/fb0）那块内存 —— 里面是开机时 fbcon 画上去的
-- tty1 文本。返回上一级 / 退出 app 时露出「开机 shell 画面」就是这么来的。
-- 这里把壁纸直接铺进 fb0，之后无论谁释放 master，露出来的都是壁纸。
local WALL_BIN = os.getenv("DESKTOP_FBWALL") or "/opt/desktop/bin/fbwall"
local WALL_RAW = os.getenv("DESKTOP_WALLPAPER") or "/opt/desktop/assets/wallpaper.bgra"
-- 首页快照（浏览器启动期盖在屏上的那张）。点「浏览器」到首页可交互要
-- 4.5~4.9s（A55 上 chromium 自己初始化了 3.4s，见 config.lua 那段实测注释），
-- 这段时间主 plane 上只有壁纸 —— 用户看到的是「点了，黑着，过一会儿才有东西」。
-- 把首页的样子铺进 fb0，点下去立刻就是首页，chromium 真起来后画面无缝接上
-- （同一张图，接缝看不出来）。生成物，不入库：
--   ffmpeg -i home.png -pix_fmt bgra -f rawvideo /opt/desktop/assets/home.bgra
local SPLASH_HOME = os.getenv("DESKTOP_WALLPAPER_HOME") or "/opt/desktop/assets/home.bgra"
local WALL_W = tonumber(os.getenv("DESKTOP_WALLPAPER_W") or "") or 2560
local WALL_H = tonumber(os.getenv("DESKTOP_WALLPAPER_H") or "") or 1440

-- 只探存在性：wallpaper.bgra 有 14MB，别整块读进来
local function exists(p)
	local f = io.open(p, "rb")

	if not f then return false end
	f:close()
	return true
end

local wall_at
-- 上一次铺的是哪张 raw（壁纸 / 首页快照），wall 的幂等判据要连它一起看
local wall_raw

-- 壁纸原始数据是生成物（2560x1440 BGRA = 14MB），不入库，新盒子/重装后必然没有。
-- 缺文件就按当前配色的 paper 色自己铺一块纯色（桌面背景也是这个色，接缝看不见），
-- 否则 wall() 只能返回 false —— fb0 里留着的还是 tty1/lite 的残影，
-- 「点开什么都显示 lite」又回来了（125 上就是这么复现的）。
local function synth_raw(bg)
	if type(bg) ~= "number" then return false end
	local r, g, b = math.floor(bg / 65536) % 256, math.floor(bg / 256) % 256, bg % 256
	local px = string.char(b, g, r, 255):rep(WALL_W)
	local row = px:rep(WALL_H)
	local f = io.open(WALL_RAW, "wb")

	if not f then return false end
	f:write(row)
	f:close()
	return true
end

local wall_bg

-- 壁纸是不是一块纯色？只读首行 + 抽查两行（约 30KB），不把 14MB 全读进来。
-- 纯色的就跟着配色换（那本来就是个底色）；有内容的（真壁纸）不许被覆盖，
-- 所以换配色只重画 fb0、不重写文件。
local function uniform_wall()
	local rb = WALL_W * 4
	local f = io.open(WALL_RAW, "rb")

	if not f then return false end
	local head = f:read(rb)

	f:close()
	if not head or #head < rb then return false end

	local px = head:sub(1, 4)

	if head ~= px:rep(WALL_W) then return false end

	for _, y in ipairs({ math.floor(WALL_H / 2), WALL_H - 1 }) do
		local g = io.open(WALL_RAW, "rb")

		if not g then return false end
		g:seek("set", y * rb)
		local row = g:read(rb)

		g:close()
		if row ~= head then return false end
	end
	return true
end

-- 幂等：同一秒内重复调用直接返回（切 app 一次只需要铺一张）
-- bg = theme.bg（打包成 0xRRGGBB）：壁纸缺席时用它合成纯色；换配色时跟着重铺，
-- 免得主 plane 空档里露出上一套配色的底色。
-- img：给一张别的 raw（目前只有浏览器用 SPLASH_HOME），不给就是壁纸。
-- 铺过一次要记住铺的是哪张 —— 同一秒里先铺壁纸再铺首页（或者反过来）不能被
-- 时间窗当成重复调用吞掉，否则表现是「点了浏览器还是壁纸」。
function M.wall(force, bg, img)
	local now = os.time()
	local raw = (type(img) == "string" and exists(img)) and img or WALL_RAW

	if not force and wall_at == now and wall_raw == raw then return true end
	if not exists(WALL_BIN) then return false end
	if type(bg) == "number" and bg ~= wall_bg then
		wall_bg = bg
		if uniform_wall() then synth_raw(bg) end
		force = true
	end
	if raw == WALL_RAW and not exists(WALL_RAW) and not synth_raw(bg) then return false end
	if not exists(raw) then return false end
	os.execute(("%s %s %d %d >/dev/null 2>&1"):format(WALL_BIN, raw, WALL_W, WALL_H))
	wall_at, wall_raw = now, raw
	return true
end

-- 浏览器启动期铺首页快照。缺图（新盒子没生成过）就退回普通壁纸，不会白屏。
function M.wall_home(bg)
	return M.wall(true, bg, SPLASH_HOME)
end

-- ---------- VT1 上常驻的 lite（fbterm）----------
-- lite 终端是「返回 = 挂后台继续跑」的：进程不退出，fbterm 就一直 mmap
-- /dev/fb0 自己往上画字。桌面只要一 suspend（开任何 app 都要放 master），
-- 主 plane 没人重画，显存里剩下的就是 fbterm 最后画的那一屏 —— 表现是
-- 「点开什么都显示 lite」（2026-12-06 实测，用户报的就是这个）。
-- 桌面持有显示器期间把它冻住（SIGSTOP），要进 VT1 时再解冻（SIGCONT）。
-- 注意别用 pgrep 找 'lua/main.lua'：lite-serve 也是一条同名的常驻进程，
-- 冻了它整机自动化就哑了。只认 fbterm 那一档，再顺着子进程往下收。
local TERM_FBTERM = "fbterm -n .*[l]ite/tools/lite"

local function sh_out(cmd)
	local p = io.popen(cmd)

	if not p then return "" end
	local s = p:read("*a") or ""

	p:close()
	return s
end

local function kids(pid, depth, acc)
	if depth > 4 then return end
	for k in sh_out(("pgrep -P %s 2>/dev/null"):format(pid)):gmatch("%d+") do
		acc[k] = true
		kids(k, depth + 1, acc)
	end
end

local function term_pids()
	local acc = {}

	for pid in sh_out("pgrep -f '" .. TERM_FBTERM .. "' 2>/dev/null"):gmatch("%d+") do
		acc[pid] = true
		kids(pid, 1, acc)
	end
	return acc
end

local term_frozen = false

local function term_sig(sig)
	local n = 0

	for pid in pairs(term_pids()) do
		if os.execute(("kill -%s %s 2>/dev/null"):format(sig, pid)) then n = n + 1 end
	end
	return n
end

-- 冻住 VT1 的 lite：之后任何 master 空档露出来的都是壁纸。
function M.term_pause()
	if term_frozen then return true end
	term_frozen = term_sig("STOP") > 0
	return term_frozen
end

-- 解冻并让它重画一屏（SIGCONT 之后它自己不会主动重绘）。
function M.term_wake()
	term_frozen = false
	if term_sig("CONT") == 0 then return false end
	term_sig("WINCH")
	return true
end

function M.is_held() return held end

return M

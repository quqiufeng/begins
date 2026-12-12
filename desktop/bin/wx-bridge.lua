#!/usr/bin/env luajit
-- wx-bridge.lua —— 微信新消息 → 桌面「lite」app（VT1 上的 TUI）
--
-- 三段结构（缺一段就断链）：
--   1. /opt/desktop/bin/wx-detect.lua 已经在写 /home/box/.cache/wx-newmsg.jsonl
--      （只记 n 和 WAL 文件名，不带正文）。
--   2. 本脚本：发现 n 变大 → dynamic.lua 取正文（动态调用版：自己 loadfile
--      wx.lua 拿 M.copy_last，open 进会话也在那里面做，零写死坐标）。
--   3. 投递：往桌面 lite TUI 的终端写（等效用户打字），TUI 没开时退回
--      POST http://127.0.0.1:8765/prompt（lite-serve 常驻）。
--
-- 为什么是「写终端」而不是别的：桌面 lite 是 kind=term 外部程序
-- （deploy/lite.sh：fbterm + openvt 摆到 VT1），没有 automation socket；
-- 用户要的就是在电视上看见它跑。写 pty 的细节见 tui_writer()。
--
-- root 跑（写 /proc/<fbterm>/fd 要权限）；wx.lua 自己会切到 box 的
-- wayland socket，root 能进 /run/user/1000。

local EVENTS = os.getenv("WX_EVENTS") or "/home/box/.cache/wx-newmsg.jsonl"
local STATE  = os.getenv("WX_BRIDGE_STATE") or "/home/box/.cache/wx-bridge.state"
local LOG    = os.getenv("WX_BRIDGE_LOG") or "/home/box/.cache/wx-bridge.log"
local CLAIM  = os.getenv("WX_BRIDGE_CLAIM") or "/home/box/.cache/wx-bridge.claim"
-- WX 只用来「回发」（wrap_prompt 里告诉 lite 用哪条命令 send），不再用来取正文。
local WX     = os.getenv("WX_LUA") or "luajit /opt/desktop/bin/wx.lua"
-- 取正文一律走动态调用：dynamic.lua 自己 loadfile wx.lua 取 M.copy_last，
-- 不经过命令行 sub 分发，落点/门禁全在 wx.lua 里那一份实现上。
local DYN    = os.getenv("WX_DYN") or "luajit /opt/desktop/bin/dynamic.lua"
local CHAT   = os.getenv("WX_CHAT") or "文件传输助手"   -- 盒子上是中文界面，别再写英文
local SERVE  = os.getenv("LITE_SERVE_URL") or "http://127.0.0.1:8765"
-- 不做任何内容比对（用户口径 2026-12-10）：有新消息就 open 文件传输助手 →
-- copy 最新一条 → 投给 lite。检测机制数的是**未读红点**（wx-detect 的
-- src=unread-dot），自己发的消息不产生未读点，所以 n 递增必然是一条没处理过的
-- 对方消息 —— 再拿正文去比 last_text / 比对「我方已发账本」，只会把合法消息
-- 吞掉（连发两句一样的，第二句被当重复跳过，用户以为 bridge 死了）。

local ffi = require("ffi")
local bit = require("bit")
ffi.cdef [[
int usleep(unsigned int usec);
struct sockaddr { unsigned short sa_family; char sa_data[14]; };
struct sockaddr_in { unsigned short sin_family; unsigned short sin_port; unsigned int sin_addr; char pad[8]; };
struct ifaddrs {
	struct ifaddrs *ifa_next;
	char *ifa_name;
	unsigned int ifa_flags;
	struct sockaddr *ifa_addr;
	struct sockaddr *ifa_netmask;
	struct sockaddr *ifa_dstaddr;
	void *ifa_data;
};
int getifaddrs(struct ifaddrs **ifap);
void freeifaddrs(struct ifaddrs *ifa);
long readlink(const char *path, char *buf, unsigned long bufsiz);
int open(const char *path, int flags, ...);
int close(int fd);
int ioctl(int fd, unsigned long req, void *arg);
typedef struct { unsigned short sun_family; char sun_path[108]; } wx_sockaddr_un;
int socket(int domain, int type, int protocol);
int connect(int fd, const wx_sockaddr_un *addr, unsigned int len);
long send(int fd, const void *buf, size_t len, int flags);
long recv(int fd, void *buf, size_t len, int flags);
int shutdown(int fd, int how);
]]
local C = ffi.C
local TIOCSTI = 0x5412   -- 把字节塞进该 tty 的输入队列（等同于键盘敲入）

local function sleep(s) C.usleep(math.floor(s * 1e6)) end

local function logf(fmt, ...)
	local line = string.format("[wx-bridge %s] " .. fmt, os.date("%Y-%m-%d %H:%M:%S"), ...)
	local f = io.open(LOG, "a")
	if f then f:write(line, "\n"); f:close() end
end

local function readfile(p)
	local f = io.open(p, "rb")
	if not f then return nil end
	local s = f:read("*a")
	f:close()
	return s
end

-- ---- 本机 IP（别写死）-----------------------------------------------------
-- 提示词里有一句「同一条命令在盒子 <IP> 本机跑」。以前那个 IP 是手抄的
-- 192.168.1.125：盒子走 DHCP，换个网段、换台机器、或者从 123 复制到 121，
-- 这句话就变成一句错坐标，lite 照着执行会怀疑自己不在盒子上。
-- 所以改成运行时 getifaddrs：取第一个 AF_INET、UP、非 loopback 的地址。
-- 只查一次（进程活一整天，DHCP 换租约后重启 bridge 即可）。
local _ip
local function local_ip()
	if _ip ~= nil then return _ip ~= false and _ip or nil end
	_ip = false
	local head = ffi.new("struct ifaddrs *[1]")
	if C.getifaddrs(head) == 0 then
		local p = head[0]
		while p ~= nil do
			local a = p.ifa_addr
			-- AF_INET=2, IFF_UP=0x1, IFF_LOOPBACK=0x8
			if a ~= nil and a.sa_family == 2
				and bit.band(p.ifa_flags, 0x1) ~= 0
				and bit.band(p.ifa_flags, 0x8) == 0 then
				local v = ffi.cast("struct sockaddr_in *", a).sin_addr
				_ip = ("%d.%d.%d.%d"):format(bit.band(v, 255),
					bit.band(bit.rshift(v, 8), 255),
					bit.band(bit.rshift(v, 16), 255),
					bit.rshift(v, 24))
				break
			end
			p = p.ifa_next
		end
		C.freeifaddrs(head[0])
	end
	return _ip ~= false and _ip or nil
end

-- keep_err=false 时把 stderr 丢掉。取正文必须走这条：wx.lua 载 OCR 词表时
-- 会往 stderr 打 `[ocr] dict 6623 chars, ...`，混进 stdout 就被当成消息正文了
-- —— 2026-12-09 实测：投给 lite 的「新消息」内容是那行日志，回了一句莫名其妙的脏话。
local function sh(cmd, keep_err)
	-- keep_err: nil/true = 2>&1 混进 stdout（老行为）；false = 丢 stderr；
	-- 字符串 = stderr 重定向进该文件。第三种是 2026-12-11 15:4x 新加的：
	-- dynamic.lua 唯一说清失败原因的那句 `!! 没取到正文（open 没进去/没气泡/菜单没弹）`
	-- 一直走 stderr，而 copy_last 传的是 false → 直接丢进 /dev/null，账本里
	-- 永远只有一句「3 次全败」，病因一个字都没留下。
	local redir
	if keep_err == false then redir = " 2>/dev/null"
	elseif type(keep_err) == "string" then redir = " 2>" .. keep_err
	else redir = " 2>&1" end
	local p = io.popen(cmd .. redir)
	if not p then return nil, false end
	local out = p:read("*a")
	local ok = p:close()
	return out, ok
end

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function json_escape(s)
	return (s:gsub('[%c"\\]', function(c)
		if c == '"' then return '\\"'
		elseif c == "\\" then return "\\\\"
		elseif c == "\n" then return "\\n"
		elseif c == "\r" then return "\\r"
		elseif c == "\t" then return "\\t" end
		return string.format("\\u%04x", c:byte())
	end))
end

-- ---- 事件：只认 n 变大 ----------------------------------------------------
-- 返回 n, src, seq —— n 是 detect 本次运行的计数（会从 0 重来），seq 才是消息身份。
local function last_n()
	local s = readfile(EVENTS)
	if not s then return 0, "", 0 end
	local n, src, seq = 0, "", 0
	for line in s:gmatch("[^\n]+") do
		local nn = line:match('"n":(%d+)')
		if nn then
			n = tonumber(nn) or n
			seq = tonumber(line:match('"seq":(%d+)') or "0") or 0
			src = line:match('"src":"([^"]*)"') or src
		end
	end
	return n, src, seq
end

-- state 里两个数：n（已成功投出的游标）+ stall_n/stall（哪条失败过几次调起）。
-- stall 必须落盘：单次执行退出后，下一次调起要接着数，否则永远数不到 STALL_MAX。
local function load_state()
	local s = readfile(STATE) or ""
	return tonumber(s:match("n=(%d+)") or "0") or 0,
	       tonumber(s:match("stall=(%d+)") or "0") or 0,
	       tonumber(s:match("stall_n=(%d+)") or "0") or 0,
	       tonumber(s:match("seq=(%d+)") or "0") or 0
end

local function save_state(n, stall, stall_n, seq)
	local f = io.open(STATE, "w")
	if not f then return end
	f:write(string.format("n=%d\nstall=%d\nstall_n=%d\nseq=%d\n",
		n, stall or 0, stall_n or 0, seq or 0))
	f:close()
end

-- 判决台账：每轮「有条新消息 -> 认领掉 / 真投出去」都留一行，谁发完回信想核对
-- 去重有没有生效，`cat` 一次就够，不用 sleep 等日志轮次。
-- 一行一笔：<epoch>\t<n>\t<claimed|delivered|nobody>\t<正文前 80 字（折行）>
-- 为什么必须落文件而不是只打日志：本脚本是客户端不是服务端，没有可查询的接口，
-- lite 只能 tail 日志、还得猜「这一行是不是晚于我这次 send」——2026-12-10
-- 就是这么盲等 sleep 20 等出错误结论的。台账第一列是 epoch，比时间戳即可。
local function save_claim(n, verdict, txt)
	local f = io.open(CLAIM, "w")   -- 只留最近一笔，固定小文件
	if not f then return end
	f:write(string.format("%d\t%d\t%s\t%s\n", os.time(), n, verdict,
		(txt or ""):gsub("[\r\n]", " "):sub(1, 80)))
	f:close()
end

-- ---- 任务队列：任务号 = 投递时刻的时间戳 YYYYmmddHHMMSS -------------------
-- 为什么要有号（2026-12-11）：lite 是串行跑 prompt 的，serve 队列里一旦积压了
-- 老指令（bridge 曾经超时重试、或一轮跑几十分钟），它醒来会连着把几条旧指令
-- 都做完 —— 用户看到的就是「老任务被重复处理」。
-- 只在 prompt 里写「别做旧的」是软约束：lite 可能已经把旧的跑了一半才发现。
-- 所以每条投递的指令带一个号，并在 prompt 里点名作废比它小的号。
--
-- 号用**时间戳**（2026-12-11 用户口径，不再用「今日第 N 个」）：
--   · 旧号只在同一个日历天内可比，跨天必须连 date 一起看；clock 也对不上，
--     「今日第 3 个」到底是 9 点还是 13 点发的，翻台账还得再算。
--   · 时间戳定宽 14 位，字符串比大小就是比先后，删掉一半的信息（date 字段）也不会错。
--   · 对得上 bridge/wx-send 日志里那些 os.date 时间，一眼就能把「这条任务」钉在钟点上。
-- 一行一笔：{"id":"20261211121606","n":173,"epoch":…,"verdict":"delivered","body":"…"}
local TASKQ = os.getenv("WX_TASKQ") or "/home/box/.cache/wx-taskq.jsonl"

local function id_fmt(epoch) return os.date("%Y%m%d%H%M%S", epoch or os.time()) end

local function id_epoch(id)
	local y, mo, d, h, mi, se = id:match("^(%d%d%d%d)(%d%d)(%d%d)(%d%d)(%d%d)(%d%d)$")
	if not y then return nil end
	return os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
	                hour = tonumber(h), min = tonumber(mi), sec = tonumber(se) }
end

local function task_id()
	-- 默认就是此刻。同一秒里投两条（积压后补投）会撞号，过期自检就分不清谁更新，
	-- 所以拿台账里**已投出**的最大号当水位：不大于它就往后借一秒。
	-- 只认 delivered：failed 的号不留痕，免得一次投递失败把后面的号顶到未来去。
	local now = id_fmt()
	local last = nil
	local f = io.open(TASKQ, "r")
	if f then
		for line in f:lines() do
			local v = line:match('"verdict"%s*:%s*"([^"]*)"')
			local id = line:match('"id"%s*:%s*"(%d%d%d%d%d%d%d%d%d%d%d%d%d%d)"')
			if v == "delivered" and id and (not last or id > last) then last = id end
		end
		f:close()
	end
	if last and last >= now then
		local e = id_epoch(last)
		if e then now = id_fmt(e + 1) end
	end
	return now
end

local function save_task(id, n, verdict, body)
	local f = io.open(TASKQ, "a")
	if not f then return end
	f:write(string.format(
		'{"id":"%s","n":%d,"epoch":%d,"verdict":"%s","body":"%s"}\n',
		id or id_fmt(), n or 0, os.time(), verdict,
		json_escape((body or ""):gsub("[\r\n]+", " "):sub(1, 200))))
	f:close()
end

-- ---- 取正文：先 open 进会话再 copy ---------------------------------------
-- copy 必须带超时：wx.lua 里每次 grim 都套了 2s，但整串流程（open→等重绘→
-- OCR→像素双路）在微信大重绘时会超过一分钟，bridge 是同步 popen，一旦不返回
-- 整条链就堵死 —— 2026-12-09 实测：n=41/n=42 到了好几十分钟都没日志，
-- cgroup 里堆了 3 个 `wx.lua copy`。超时后当「这次没取到」，下一 tick 重试。
-- 现在被 timeout 掐的是 dynamic.lua（它内部才 loadfile wx.lua）。
local COPY_TIMEOUT = tonumber(os.getenv("WX_COPY_TIMEOUT") or "75")
-- copy 偶发空剪贴板：右键菜单弹了、高亮也认到 152px 的「复制」条、ENTER 也发了，
-- 剪贴板照样是空的（2026-12-11 11:46:33 n=187 这条就这么丢的，一分钟后的 n=188
-- 走完全相同的路径拿到 18B）。取一次就放弃太脆，所以这里先在同
-- 一轮内快试 COPY_TRY 次；真砸了也不丢——游标不推进，下次被调起时重取。
local COPY_TRY       = tonumber(os.getenv("WX_COPY_TRY") or "3")
local COPY_RETRY_GAP = tonumber(os.getenv("WX_COPY_RETRY_GAP") or "1.5")
-- 同一条 n 最多被「调起」多少次。以前脚本常驻、这个数是**轮**数（每 TICK 加一）；
-- 现在脚本是 oneshot、失败就退出，计数必须落盘，否则无限重试会把后面所有消息堵死
-- （一条永远取不到的正文 = 队列永久卡住）。到顶才推进游标，并**大声**记一行。
local STALL_MAX = tonumber(os.getenv("WX_STALL_MAX") or "20")
-- dynamic.lua 的 stderr 落这里（每轮先删，别把上一轮的原因当成这一轮的）。
-- 和 wx.lua 的账本同一个思路：/tmp 按 uid 分开，root 跑就是 -0。
local DYN_ERR = os.getenv("WX_DYN_ERR") or string.format("/tmp/wx-dyn-err-%d.log", 0)
local function tail_of(path, n)
	local f = io.open(path, "r")
	if not f then return "" end
	local lines = {}
	for line in f:lines() do lines[#lines + 1] = line end
	f:close()
	local from = math.max(1, #lines - (n or 6) + 1)
	local t = {}
	for i = from, #lines do t[#t + 1] = lines[i] end
	return table.concat(t, " ⏎ ")
end
local function copy_last()
	pcall(os.remove, DYN_ERR)
	local out = sh(string.format("timeout %d %s", COPY_TIMEOUT, DYN), DYN_ERR)
	if not out then
		-- io.popen 本身都失败（fork 不到），罕见但要说出来
		logf("copy_last：popen 起不来（%s）", DYN)
		return nil
	end
	out = out:gsub("\n$", "")
	if out == "" then
		-- 三种病因以前在这里全变成同一句「3 次全败」，现在把 dynamic 的死因带上
		logf("copy_last：stdout 空（dynamic 没吐正文），stderr 尾：%s", tail_of(DYN_ERR, 6))
		return nil
	end
	-- 兜底：任何 [xxx] 开头的调试行都不算正文
	if out:match("^%[") then
		logf("copy_last：stdout 以 [ 开头当调试行丢掉：%q", out:sub(1, 80))
		return nil
	end
	-- 明确说出取不到的原因（窗口尺寸不对 / 停在登录窗），别再静默当「没新消息」
	if out:find("不在主界面", 1, true) then logf("%s", out) end
	-- 这里**绝不能**再按关键词（失败 / 没找到 / 没生效）剔正文。
	-- 2026-12-11 15:3x 血案：用户那条消息原文就带「发送文件失败（文件路径不存在）」，
	-- 三次 copy 全部真成功（剪贴板里就是原文，用户也在屏幕上看见复制了三次），
	-- 全被这里的 `out:find("失败")` 当错误提示吞掉 → bridge 记「取正文失败 3 次全败」
	-- → 游标不推进 → 同一条消息永远进不来。
	-- 失败判定本来就归 dynamic.lua：它成功才往 stdout 写正文，失败一律走 stderr 且
	-- exit 1（stdout 为空，上面 `out == ""` 已返回 nil）。stdout 非空 = 正文，原样交出去。
	return out
end

local function grab_body()
	-- 用户口径：新消息一律「先打开文件传输助手，再复制最新一条」。
	-- 这件事 dynamic.lua 自己做了：M.copy_last(name) 里 open 在 copy 之前，
	-- 进来之前先 header_is 认标题，已经在里面就一次都不点。
	-- 所以这里不再单独发 open（省一次 wx.lua 冷启动 + 一次标题 OCR）。
	return copy_last()
end

-- ---- 投递零：先让桌面把 lite 摆到 VT 前台（用户要「在电视上看见」）----
-- 桌面持 DRM master 时，fbterm 虽然照样往 /dev/fb0 画，主 plane 归桌面，屏上
-- 看到的还是桌面 → 光往 pty 里塞字，用户什么也看不见。走桌面自动化口
-- click "open.lite"：launcher:run 会 fbcon.hold + screen:suspend（放掉 master）
-- + chvt VT1，lite 就真上屏；已经在跑时走 prev 分支只切回去。
-- 口子挂的时候（桌面没起）返回 false，交给下面直接拉 lite.sh 的老路。
local DSOCK = os.getenv("DESKTOP_SOCK") or "/tmp/desktop-automation.sock"

local function desk_click(id)
	if #DSOCK > 100 then return false, "" end
	local fd = C.socket(1, 1, 0)                     -- AF_UNIX, SOCK_STREAM
	if fd < 0 then return false, "" end
	local addr = ffi.new("wx_sockaddr_un")
	addr.sun_family = 1
	ffi.copy(addr.sun_path, DSOCK)
	if C.connect(fd, addr, ffi.sizeof(addr)) ~= 0 then C.close(fd); return false, "" end
	local line = string.format('{"cmd":"click","id":"%s"}\n', id)
	C.send(fd, line, #line, 0)
	C.shutdown(fd, 1)
	local buf = ffi.new("char[?]", 65536)
	local out = ""
	while true do
		local r = C.recv(fd, buf, 65536, 0)
		if r <= 0 then break end
		out = out .. ffi.string(buf, r)
		if out:find("\n", 1, true) then break end
	end
	C.close(fd)
	return out:find('"ok":true', 1, true) ~= nil, out
end

-- 三态：
--   "front"   桌面照着办了（从首页起 lite，或把它从后台切回 VT1）
--   "lite"    桌面回 busy 且自报家门是 lite —— 它本来就在前台，直接塞字
--   "other"   别的东西占着屏幕（微信/播放器…），塞进 lite 的 pty 也看不见
--   false     桌面没跑 / 口子不通
local function desk_open_lite()
	local ok, raw = desk_click("open.lite")
	-- 桌面可能停在 NAS/本机目录里（重启后回到上次的目录），那儿没有 lite 这格
	-- —— 先回首页再点一次。回首页是一次 nav.home，不带副作用。
	if not ok and raw:find("没有", 1, true) then
		desk_click("nav.home")
		sleep(0.4)
		ok, raw = desk_click("open.lite")
	end
	if ok then
		logf("桌面口 open.lite → 已在/已摆到前台")
		return "front"
	end
	if raw:find("busy:", 1, true) then
		if raw:find("busy: lite", 1, true) then
			logf("桌面口 open.lite → busy(lite)，它就在前台")
			return "lite"
		end
		logf("桌面口 open.lite → busy(其它 app)：%s", raw:sub(1, 80))
		return "other"
	end
	logf("桌面口 open.lite → 不可用")
	return false
end

-- ---- 投递一：桌面 lite TUI 的终端 ---------------------------------------
-- 终端语义：输入必须进 **master → slave 的输入队列**，写 slave 只是往屏幕
-- 输出。以前的写法是从 /proc/<fbterm>/fd 里 open master，实测 fbterm 的
-- master 不在 0..15 号 fd 上（它把 slave dup 到 0/1/2 = /dev/tty1），这条路
-- 走不通。改用 TIOCSTI：对 slave（= lite 的 stdin，/dev/pts/N）逐字节
-- ioctl，内核直接把它当按键塞进输入队列 —— 正是「有人在键盘上打字」。
-- 前提是 dev.tty/legacy_tiocsti=1（盒上实测就是 1）。
local function readlink(p)
	local buf = ffi.new("char[512]")
	local n = C.readlink(p, buf, 511)
	if n <= 0 then return nil end
	return ffi.string(buf, n)
end

local function scan_procs()
	-- 返回 { {pid=, cmdline=, ppid=}, ... }
	local list = {}
	-- 用 shell 跑一次 ps（1s 一次，成本可忽略）；不引 posix 依赖。
	local out = sh("ps -eo pid=,ppid=,args=")
	if not out then return list end
	for line in out:gmatch("[^\n]+") do
		local pid, ppid, cmd = line:match("^%s*(%d+)%s+(%d+)%s+(.*)$")
		if pid then
			list[#list + 1] = { pid = tonumber(pid), ppid = tonumber(ppid), cmd = cmd }
		end
	end
	return list
end

local function find_tui(procs)
	-- lite TUI（不是 serve）：命令行里有 lua/main.lua、没有 " serve "。
	for _, p in ipairs(procs) do
		if p.cmd:find("lua/main%.lua", 1) and not p.cmd:find(" serve ", 1, true) then
			return p
		end
	end
end

-- 返回 { pts = "/dev/pts/N", pid = <tui pid> } 或 nil
local function tui_writer()
	local tui = find_tui(scan_procs())
	if not tui then
		-- 「投不出去」最常见的两个原因，以前都是静默 nil，账本上只看到后面一句空话
		logf("tui_writer：找不到 lite TUI 进程（lua/main.lua 且非 serve）")
		return nil
	end
	local pts = readlink(string.format("/proc/%d/fd/0", tui.pid))
	if not pts or not pts:find("/dev/pts/", 1, true) then
		logf("tui_writer：pid=%d 的 fd/0 不是 pts（读到 %q）", tui.pid, tostring(pts))
		return nil
	end
	return { pts = pts, pid = tui.pid }
end

local function tick(fd, byte)
	-- LuaJIT 不给 char 左值赋字符串（cannot convert 'string' to 'char'），
	-- 只能每个字节现造一个 char[1]。
	local c = ffi.new("char[1]", byte)
	return C.ioctl(fd, TIOCSTI, c) == 0
end

local function inject(t, text)
	-- WX_BRIDGE_DRY=1：只走判定不写 pty，用来验投递分支（别拿真消息试）。
	if os.getenv("WX_BRIDGE_DRY") == "1" then
		logf("DRY：会写 pty（pid %s, %s）", tostring(t.pid), t.pts)
		return true
	end
	-- Ctrl+U 清掉编辑行残留，再逐字节 TIOCSTI，最后回车。多行压成一行：
	-- lite 的输入行只认回车提交，消息里的换行会把一句话拆成两次提交。
	text = text:gsub("[\r\n]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
	if text == "" then return false end
	local fd = C.open(t.pts, 2)          -- O_RDWR
	if fd < 0 then return false end
	local ok = tick(fd, 21)              -- Ctrl+U：清编辑行
	for i = 1, #text do
		ok = tick(fd, text:byte(i)) and ok
	end
	ok = tick(fd, 13) and ok             -- CR 提交
	C.close(fd)
	return ok
end

-- ---- 投递二：把桌面 lite 拉起来（VT1 占屏）------------------------------
-- 用户要的是「在电视上看见」：TUI 没开就等于没有观众。lite.sh 已是现成的
-- 入口（fbterm + openvt + VT1），脱离桌面直接起，它会自己 chvt 过去。
local TUI_SH = os.getenv("LITE_TUI_SH") or "/opt/desktop/deploy/lite.sh"

local function spawn_tui()
	-- LITE_KEEP_KEYBD=1：lite.sh 默认会把 keybd 停掉（键盘交还 tty），可 spwan
	-- 这条路是「桌面还活着」时用的，停了 keybd 遥控器就再也回不到桌面。
	sh(string.format("setsid env LITE_KEEP_KEYBD=1 sh %s >>/tmp/lite-tty.log 2>&1 &",
		shq(TUI_SH)))
	logf("拉起桌面 lite（%s）", TUI_SH)
end

-- ---- 卡片模板：目录 + 现成清单（不写死某一份）------------------------------
-- 2026-12-12 用户口径：提示词里别再钉死「模板就是 /opt/lite/brief_card.lua」。
-- 那边其实已经有好几份不同版式（简报 / 系统画像 / 天气 / 能力清单），钉死一份
-- 等于让 lite 拿简报卡去装天气，而且模板一改名提示词就成了死路径。
-- 所以运行时扫一遍目录：文件名 + 各自动输出变量 + 首行注释里的用途。
-- 新模板也放这里（同目录，命名 <用途>_card.lua），lite 加一份 = 提示词自动多一行。
local CARD_DIR = os.getenv("LITE_CARD_DIR") or "/opt/lite"
-- lite 那棵树（gui.theme / helper/assets/kami.css / build/liblite_html.so 都在这儿）。
-- 盒子上 unit 写的是 LITE_BIN=/root/.local/share/lite/tools/lite，从它反推根目录。
local LITE_ROOT = os.getenv("LITE_ROOT")
	or (os.getenv("LITE_BIN") or ""):gsub("/tools/lite$", "")
if LITE_ROOT == "" then LITE_ROOT = "/root/.local/share/lite" end

local function card_templates()
	local list = {}
	local h = io.popen("ls -1 '" .. CARD_DIR .. "'/*_card.lua 2>/dev/null")
	if not h then return list end
	for path in h:lines() do
		local src = readfile(path) or ""
		-- 输出变量：模板自己用 os.getenv("<X>_OUT") 定落点，别在提示词里猜。
		local outvar = src:match('os%.getenv%("(%u[%w]*_OUT)"%)')
		-- 首行注释当用途：`-- 简报卡 BRIEF v2 —— 版式骨架…` → `简报卡 BRIEF v2`
		local what = (src:match("^%-%-%s*([^\n]+)") or ""):gsub("%s*——.*$", "")
		what = what:gsub("^%s+", ""):gsub("%s+$", "")
		-- 只留一小截：整行塞进提示词会把投递正文撑得过长。
		if #what > 28 then what = what:sub(1, 28) .. "…" end
		table.insert(list, {
			name = path:match("([^/]+)$"),
			what = what,
			out = outvar,
		})
	end
	h:close()
	table.sort(list, function(a, b) return a.name < b.name end)
	return list
end

-- ---- 投递三：lite-serve --------------------------------------------------
-- ---- 投递给 lite 的必须是指令，不是一张抄件 ------------------------------
-- 只塞原文的后果（2026-12-09 实测）：lite 把它当成用户口述，答案打在终端里
-- 就完了 —— 微信那头永远收不到回音。所以要三件齐：出处（这是微信来的指令）、
-- 原文、回发方式（kernel 里封装的微信库 wx.lua send，唯一发消息入口）。
-- ---- 兜底最小模板：随部署下发的那一份 --------------------------------------
-- 模板（/opt/lite/*_card.lua）是各人按用途自己写的，仓库不带、部署也不下发，
-- 所以**新盒子 /opt/lite 是空的**。以前提示词写「盒上现成的模板（都在 /opt/lite）」，
-- 新盒子上那几份根本不存在 —— lite 要么去猜路径，要么把「找不到模板」当故障
-- （2026-12-12 用户第二次纠正：别再拿本机的四份当盒子的既成事实）。
-- 兜底因此不靠 /opt/lite：desktop/bin/wx-card-min.lua 随 deploy-opt.sh 落到
-- /opt/desktop/bin/，只要 lite 与桌面装上了就恒定有一份，只依赖 lite 自己的
-- build/liblite_html.so（render.cpp 入口已注册仓库字体），一次就能跑通。
local CARD_MIN = os.getenv("WX_CARD_MIN") or "/opt/desktop/bin/wx-card-min.lua"

local function wrap_prompt(body, id)
	body = body:gsub("[\r\n]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
	-- 任务号头（2026-12-11）：只在 bridge 自动投递时给（14 位时间戳 id）。
	-- --deliver 手工投递/自检传 nil，不加头，免得那种一次性调用也占掉一个号。
	--
	-- 两段话，软硬各一：
	--   软 —— 点名作废更早的号。lite 是串行跑 prompt 的，队列里积压的老指令
	--         它醒来会连着做完，用户看到的就是「老任务被重复处理」。
	--   硬 —— 教它自己做一次过期自检：taskq.jsonl 最后一行 id 比自己大 = 它这条
	--         是旧的，直接退出。软约束挡不住「已经在队列里排着」的那条，硬判据能。
	-- 号是定宽时间戳，所以「比大小」可以直接比字符串 —— 这句话要写进 prompt，
	-- 否则 lite 会去猜「2026... 这串数字怎么比」。
	local head = ""
	if id and id ~= "" then
		head = string.format(
			"【微信任务 %s · 只做这一条】\n"
			.. "（这就是任务号：投递时刻的 YYYYmmddHHMMSS。别复述它，只用来判断新旧。\n"
			-- 这一句要放在最前、说得最直白：lite 串行跑 prompt，队列里积压的
			-- 老指令它醒来会连着做完，用户看到的就是「老任务被重复处理」。
			-- 只写「作废」不够——它会理解成「别补做，但已经在跑的那条跑完吧」。
			.. "**只处理本任务。比 %s 早的指令一律不用理会**：不补做、不重放、"
			.. "不顺带完成、不回信，也不要因为「反正攒着还没做」去补做。\n"
			.. "作废声明：编号小于 %s 的微信指令（填历史上的「今日第 N 个」也一样），"
			.. "一律不算要做的事。你只需要处理下面这一条。\n"
			.. "过期自检（动手前看一眼，一秒钟）：\n"
			.. "    tail -1 %s\n"
			.. "若这行存在、且它的 id **大于 %s**（两串都是 14 位定宽数字，"
			.. "按字符串比大小就是按时间比先后），说明后面已有更新的任务交付过，"
			.. "你这条已经过期 —— 直接结束：不要干活，也不要回微信（免得把过期的答案"
			.. "发给对方）。没有这个文件、或最后一行 id ≤ %s，就照下面这条执行。\n\n",
			id, id, id, TASKQ, id, id)
	end
	-- 模板不是凭空写的：/opt/lite/brief_card.lua 实测 2.7s 出 820×@2x 卡片，
	-- 微信侧 `image ok` 走通过（/tmp/brief-card.png）。盒子上 lite 没有 md2png 工具，
	-- 所以只能指名目录里真实存在的那几份；写个不存在的工具名，lite 会自己瞎试十几轮。
	-- 2026-12-12 用户第二次纠正：**不许把「本机有四份模板」当成盒子的既成事实**。
	-- 模板是各人按用途自己写的，不进仓库、部署也不带下来 —— 新盒子 /opt/lite 是空的。
	-- 照旧写「盒上现成的模板（都在 /opt/lite）」= 教 lite 去找四个不存在的文件，
	-- 它要么报错，要么把「找不到模板」误当成「盒子坏了」。
	-- 所以按扫到的实际结果分三支，任何一支都不许出现「现成」两个字。
	local cards = card_templates()
	local html_so = LITE_ROOT .. "/build/liblite_html.so"
	local has_render = readfile(html_so) ~= nil
	local card_hint
	if #cards > 0 then
		local clines = {}
		for i, c in ipairs(cards) do
			if i > 6 then break end
			table.insert(clines, string.format("%s%s · %s%s",
				i == 1 and "" or "      ",
				c.name, c.what ~= "" and (c.what .. " · ") or "",
				c.out and (c.out .. "=/tmp/wx-reply.png") or "落点写死在文件里"))
			if i == 1 then clines[#clines] = "      " .. clines[#clines] end
		end
		card_hint = string.format(
			"\n  【回复别刷屏 · 长内容先出图】一条消息估计超过 200 字，或者带表格/清单/"
			.. "多级要点 → **不要拆成好几条 send 逐条刷**，先生成一张卡片图发过去，"
			.. "图后最多再跟一句结论。\n"
			.. "  这个盒子上已经有的卡片模板（都在 %s，820 宽 @2x，吃 spec 表，2~3 秒出图）：\n%s\n"
			.. "  用法：`<行尾那个 _OUT 变量>=/tmp/wx-reply.png luajit %s/<模板名>`"
			.. "（写的「落点写死在文件里」就改文件里 OUT 那一行），出图后照 image 那条命令发过去。\n"
			.. "  改内容只动文件里的 spec 表（kicker/title/lede/metrics/table/sections/"
			.. "watch/punch/source 之类），纯长文把段落塞进 sections 的 items；配色用"
			.. " `<前缀>_THEME=lotus|moon|china|mist|...`，**别重写版式**。\n"
			.. "  上头都不合，就直接用兜底那份最小模板（恒定在，随部署下发）：`%s`，"
			.. "用法 `luajit %s \"标题\" \"正文\"`；要自己的版式再往 %s 新建"
			.. " <用途>_card.lua（提示词扫目录，加一份下次自动出现）。\n"
			.. "  一两句话、单个数、是/否 → 直接 send 一行，别为了发图而发图。",
			CARD_DIR, table.concat(clines, "\n"), CARD_DIR, CARD_MIN, CARD_MIN, CARD_DIR)
	elseif has_render then
		-- 新盒子的常态：目录空的，但 lite 自己的出图后端在，所以现给一份能直接
		-- 落盘跑通的最小模板（不是「去抄 /opt/lite 里某份」，那份根本不存在）。
		card_hint = string.format(
			"\n  【回复别刷屏 · 长内容先出图】一条消息估计超过 200 字，或者带表格/清单/"
			.. "多级要点 → **不要拆成好几条 send 逐条刷**，先生成一张卡片图发过去，"
			.. "图后最多再跟一句结论。\n"
			.. "  **这个盒子上还没有任何卡片模板**（%s 是空的 —— 这是正常状态，别去里头"
			.. "找，也别把「没模板」当故障报给用户）。要出图用兜底那份，恒定在：\n"
			.. "      luajit %s \"标题\" \"第一段\n第二段\""
			.. "     # → /tmp/wx-reply.png，再照 image 那条命令发过去\n"
			.. "  它只吃 标题 + 正文（真换行分段）；想要指标格/表格那种版式，就照它"
			.. "复制一份改 <style>，放到 %s/<用途>_card.lua（提示词扫目录，下次自动出现）。\n"
			.. "  出图靠 %s/build/liblite_html.so，字体它自己注册好了，别另外装字体。\n"
			.. "  一两句话、单个数、是/否 → 直接 send 一行，别为了发图而发图。",
			CARD_DIR, CARD_MIN, CARD_DIR, LITE_ROOT)
	else
		-- 连出图后端都没有（lite 刚装上还没 ./tools/build.sh）：直说，别让它瞎试。
		card_hint = string.format(
			"\n  【回复别刷屏】这个盒子上既没有卡片模板，也还没编出图后端（缺 %s）"
			.. "—— **不要试着出图、不要装工具、不要跑 build**。长内容压成 1~2 段"
			.. "短 send，别拆成十条刷屏，别为了发图而卡住这件事。",
			html_so)
	end

	-- 「在盒子 <IP> 本机跑」那串坐标：运行时 getifaddrs 取，取不到就只说「盒子」，
	-- 绝不回退到手抄的数字（错地址比没地址更坏：lite 会照着去 ssh 或去报错）。
	local ip = local_ip()
	local where = ip and ("盒子 " .. ip .. " ") or "盒子"

	return head .. string.format(
		"【微信来消息】不是用户打字，是微信会话「%s」收到的新消息，请当指令执行：%s"
		.. " —— 做完后必须把结果发回微信。唯一发消息入口就是盒子上这个脚本："
		.. "先 cd 到它的目录再用短路径（别用别的 wechat 工具）："
		-- 前缀规矩（2026-12-11 用户要求）：微信里 lite 的回话和用户自己发的消息
		-- 在气泡上长得一模一样，滚上去根本分不清哪句是谁说的。正文强制带
		-- `#lite: ` 头，一眼就能认。只管文字；图片/文件不加（看图不看文件名）。
		.. "**每条文字回复的正文必须以 `#lite: ` 开头**（`#lite:` 后面一个空格，"
		.. "再接正文，一个字符都不能省），这样对方一眼能分清哪条是 lite 回的、"
		.. "哪条是自己发的。图片和文件不需要前缀。\n"
		.. "\n    cd /opt/desktop/bin && luajit wx.lua send \"%s\" \"#lite: <给对方的回复正文>\"\n"
		-- 只教 send 的代价（2026-12-10）：lite 要回图时没别的入口，就把图片路径
		-- 当正文 send 出去，微信那头收到的是一行 /tmp/xxx.png 文字。于是它自己
		-- 翻到 image 子命令、在会话里试了 12 次才试通 —— 这段提示词本该直接给。
		.. "  发图片/文件时只把 send 换成 image（图片）或 file（其它文件），别的照抄：\n"
		.. "    cd /opt/desktop/bin && luajit wx.lua image \"%s\" \"/tmp/xxx.png\"\n"
		.. "    cd /opt/desktop/bin && luajit wx.lua file  \"%s\" \"/tmp/xxx.pdf\"\n"
		-- 2026-12-11 用户要求：发图/发文件前**先验文件真的在**，别拿猜的路径去发。
		-- 失败几乎都出在路径上：文件名是上一轮留下的、手抄时多一个字符、
		-- /tmp 里还没生成就去发。而 wx.lua 那一步是「对话框没关 → ESC → die」，
		-- 所以错路径的代价是白等 30~60s 才收到一个报错。
		.. "  发之前先验一遍路径（省掉一次 30~60s 的失败）：\n"
		.. "    ls -l <你要发的那个路径>    # 打不出来就立刻修路径，不要硬发\n"
		.. "必须是 / 开头的绝对路径、在盒子上真实存在、而且是**你刚生成的那一个**"
		.. "（别用记忆里的文件名，也别拿 /tmp 里上一轮留下的同名文件充数）。"
		.. "**绝不要把路径当文字 send 出去** —— 对方只会收到一行路径。"
		.. "路径怎么进对话框不用你操心：wx.lua 是把整条路径 wl-copy 后 Ctrl+V **粘贴**"
		.. "进去的（不是逐字符打，打会被自动补全吞掉后半截）。所以带空格、中文、括号"
		.. "的路径都原样传给它，只要照示例套双引号即可，不要自己加反斜杠转义。%s"
		.. "（等价写法：%s send \"%s\" \"正文\"，在%s本机跑；"
		.. "只把答案打在终端里对方收不到。）"
		-- 下面这段是拿误判换来的（2026-12-10）：lite 回完信习惯 `sleep 20; tail
		-- wx-bridge.log` 想确认「自己这条回信被认领掉了」，可 bridge 虽 1s tick，
		-- 判决要等微信 WAL+copy，实测约 60s 才出一行，20s 醒来看到的几乎必然是
		-- 旧行，于是把「没看见反例」当成「验证通过」。送达本来就已由 send 的返回值
		-- 判完，所以这里把口径钉死：不许等、不许 tail；要查就一次 cat 台账比数字。
		.. "  送达凭证就是上面命令打印的 `send ok ts=<epoch>`（库真被写了才打），"
		.. "**打完即可结束，不要 sleep、不要 tail 日志** —— 日志一轮约 60 秒，"
		.. "sleep 完看到的往往是上一轮旧行，会把「没看见反例」错当成「验证通过」。"
		.. "确实要核对「这条回信有没有被当成新指令投回来」，只读一次台账就够："
		.. "\n    cat %s    # 一行：<epoch> <n> <claimed|delivered|nobody> <正文80字>\n"
		.. "（第一列 epoch >= 你的 ts 且第三列 claimed = 已认领掉、没回环；"
		.. "不必轮询，也不必看 wx-bridge.log。）",
		CHAT, body, CHAT, CHAT, CHAT, card_hint, WX, CHAT, where, CLAIM)
end

-- serve 的 /health 不鉴权、不排队，只报 busy/queued：拿它当「能不能投」的闸门。
-- busy 时绝不能 POST —— 一旦 accept，body 就被读走进队列，curl 等不到响应只会
-- 让我们以为没投出去，重试就等于同一条指令排队跑 2~3 遍。
-- 2026-12-11 真实踩过：一条「换个主题发我」被跑了三次（会话 jsonl 里两份逐字节相同）。
local function serve_idle(wait_s)
	local deadline = os.time() + (wait_s or 0)
	local waited = false
	while true do
		local out = sh(string.format("curl -s -m 5 %s/health", SERVE)) or ""
		if out == "" then return false, "serve 连不上" end
		local busy = out:match('"busy"%s*:%s*true') ~= nil
		local queued = tonumber(out:match('"queued"%s*:%s*(%d+)')) or 0
		if not busy and queued == 0 then return true, waited end
		waited = true
		if os.time() >= deadline then
			return false, string.format("serve 忙了 %ds 还是没空（busy=%s queued=%d）",
				wait_s, tostring(busy), queued)
		end
		sleep(2)
	end
end

local function post_prompt(text)
	local body = string.format('{"prompt":"%s"}', json_escape(text))
	local ok, why = serve_idle(900)
	if not ok then
		logf("不投递：%s", why)
		return false
	end
	if why == true then logf("serve 刚才在忙，等它空下来才投") end
	local cmd = string.format(
		"curl -s -m 30 -o /dev/null -w '%%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary %s %s/prompt; echo \" rc=$?\"",
		shq(body), SERVE)
	for i = 1, 3 do
		local out = sh(cmd) or ""
		local code = out:match("^(%d%d%d)")
		local rc = out:match("rc=(%d+)")
		if code and code:match("^2%d%d") then
			if i > 1 then logf("投递 serve 第 %d 次成功", i) end
			return true
		end
		if rc == "28" then
			-- 超时 ≠ 没送到：serve 已经 accept 并读走了 body，正在队列里排着。
			-- 再重试就是让同一条指令多跑几遍 —— 到这儿就停手。
			logf("投递 serve 超时（已入队，不重试）")
			return true
		end
		if i < 3 then
			logf("投递 serve 第 %d 次失败（http=%s rc=%s），1s 后重试",
				i, tostring(code), tostring(rc))
			sleep(1)
		end
	end
	return false
end

-- ---- sway 会话检测 -------------------------------------------------------
-- 微信/浏览器在 sway 里跑时，屏幕上的一切都归 sway：它持着 DRM master。
-- 这时 desk_open_lite() 会让桌面 fbcon.hold + screen:suspend + chvt VT1，
-- 等于把 master 从 sway 手里抢走 —— sway 立刻
--   drmAuthMagic failed: Permission denied / Failed to create allocator
-- 然后合成器没了，用户看到的就是「发了条消息，微信界面消失」。
-- 2026-12-09 16:12 那条日志（新消息 → "open.lite → 已在/已摆到前台"
-- → 之后全是「取不到正文 copy 未命中」）就是这么来的。
-- 所以 sway 活着时只许写侧栏 pty，一条 VT 相关分支都不许走。
local function sway_alive()
	local out = sh("pgrep -x sway")
	if out and out:match("%d") then return true end
	-- sway 进程名可能被改（--config 之类不改名，但保险）：有 socket 也算会话在
	local s = sh("test -S /run/user/1000/wayland-1 && echo y")
	return s ~= nil and s:find("y", 1, true) ~= nil
end

-- 侧栏 TUI = 继承 WAYLAND_DISPLAY 的那个 lite TUI（lite-pane.sh 起的 foot）。
-- VT1 上的 lite 和 serve 都没有这个环境变量，靠它把两者分开。
local function is_wayland_proc(pid)
	local s = readfile(string.format("/proc/%d/environ", pid))
	return s ~= nil and s:find("WAYLAND_DISPLAY=", 1, true) ~= nil
end

local function pane_tui()
	for _, p in ipairs(scan_procs()) do
		if p.cmd:find("lua/main%.lua", 1) and not p.cmd:find(" serve ", 1, true)
			and is_wayland_proc(p.pid) then
			local pts = readlink(string.format("/proc/%d/fd/0", p.pid))
			if pts and pts:find("/dev/pts/", 1, true) then
				return { pts = pts, pid = p.pid }
			end
		end
	end
end

local function deliver(text, id)
	-- 一律包成「微信来的指令 + 回发方式」再投，绝不裸塞原文。
	-- id = 任务号 YYYYmmddHHMMSS（bridge 自动投递时给；手工 --deliver 为 nil）。
	text = wrap_prompt(text, id)
	-- 零、sway 会话在跑（微信开着）：只走 HTTP，不动屏幕、不碰 pty。
	-- 这里原先用 TIOCSTI 往侧栏 pty 灌字，2026-12-10 踩到：tick() 只判
	-- ioctl 返回值，内核在这条 pty 上返回 0 但字节并没进输入队列
	-- （注入后 TIOCINQ 仍为 0、侧栏 composer 也没变），于是 inject 报成功、
	-- deliver 直接 return true，post_prompt 永远走不到：
	--   wx-bridge.log  23:37:47 投递 sway 侧栏 TUI（pid 2729, /dev/pts/0）
	--   会话 jsonl     "微信来的指令" 命中 0 次
	-- 微信那条消息等于进了黑洞。HTTP 到同一份 serve 会话，不认终端、不谈注入成败。
	if sway_alive() then
		if post_prompt(text) then
			logf("投递 serve HTTP（sway 会话里只走这条路，%s/prompt）", SERVE)
			return true
		end
		logf("投递失败：serve 不收（sway 会话里已不再用 pty 注入）")
		return false
	end
	-- 零点五、先看有没有现成的 TUI 在跑（桌面 VT1 上的 lite）。
	local t0 = tui_writer()
	if t0 and inject(t0, text) then
		logf("投递侧栏 TUI（pid %s, %s）", tostring(t0.pid), t0.pts)
		return true
	end
	-- 一、再让 lite 真的在 VT1 前台（用户要「在电视上看见」）。
	local st = desk_open_lite()
	if st == "other" then
		-- 屏幕上现在是别人的 app：塞进看不见的 pty 毫无意义，交 serve 保消息不丢。
		if post_prompt(text) then
			logf("投递 serve（屏幕被其它 app 占着）")
			return true
		end
		logf("投递失败：屏幕被其它 app 占着，serve 也不收")
		return false
	end
	if st == "front" then sleep(1.2) end     -- suspend + chvt + fbterm 画首屏要时间
	-- 二、把字塞进它的终端（TIOCSTI；VT 上是谁在画都无所谓）。
	local t = tui_writer()
	if t and inject(t, text) then
		logf("投递 TUI（pid %s, %s）", tostring(t.pid), t.pts)
		return true
	end
	if st then
		for _ = 1, 30 do                     -- fbterm 起字慢，等 pty 出来
			sleep(0.5)
			local t2 = tui_writer()
			if t2 and inject(t2, text) then
				logf("投递新起的 TUI（pid %s, %s）", tostring(t2.pid), t2.pts)
				return true
			end
		end
	end
	-- 三、桌面没起：直接拉 lite.sh（这时屏归 VT 管，看得见）。
	spawn_tui()
	for _ = 1, 60 do
		sleep(0.5)
		local t2 = tui_writer()
		if t2 and inject(t2, text) then
			logf("投递新起的 TUI（pid %s, %s）", tostring(t2.pid), t2.pts)
			return true
		end
	end
	if post_prompt(text) then
		logf("投递 serve（TUI 起不来）")
		return true
	end
	logf("投递失败：TUI 起不来且 serve 不收")
	return false
end

-- ---- 排错入口：--probe 只看不投；--deliver "文本" 直接投一条 ---------------
local argv = { ... }
if argv[1] == "--probe" then
	local procs = scan_procs()
	local tui = find_tui(procs)
	print("tui: " .. (tui and (tui.pid .. " " .. tui.cmd) or "未运行"))
	if tui then
		print("stdin: " .. tostring(readlink(string.format("/proc/%d/fd/0", tui.pid))))
		print("tiocsti: " .. tostring(readfile("/proc/sys/dev/tty/legacy_tiocsti") or "?"))
	end
	return
elseif argv[1] == "--prompt" then
	-- 只看拼出来的提示词，不投递（改完卡片/路径那段拿它验，别拿真消息试）。
	-- 想验「新盒子空目录」：LITE_CARD_DIR=/tmp/none luajit wx-bridge.lua --prompt "测试"
	print(wrap_prompt(argv[2] or "测试", nil))
	return
elseif argv[1] == "--deliver" then
	local text = argv[2] or ""
	print(deliver(text) and "deliver ok" or "deliver 失败")
	return
end

-- ---- 主循环 --------------------------------------------------------------
-- 自检：只看判据，不投递（改投递逻辑后拿它验，别拿真消息试）
if arg and arg[1] == "selftest" then
	print("sway_alive = " .. tostring(sway_alive()))
	local t = pane_tui()
	print("pane_tui   = " .. (t and (t.pid .. " " .. t.pts) or "nil"))
	local w = tui_writer()
	print("tui_writer = " .. (w and (w.pid .. " " .. w.pts) or "nil"))
	-- 队列自检：只看号与台账，不投递（零副作用，随时可跑）。
	if arg[2] == "seq" then
		print("taskq      = " .. TASKQ)
		print("下一个任务号 = " .. task_id() .. "（此刻 YYYYmmddHHMMSS）")
		local s = readfile(TASKQ) or "（还没有文件）"
		for line in (s .. "\n"):gmatch("[^\n]+") do print("  " .. line:sub(1, 130)) end
		os.exit(0)
	end
	-- 预览投递出去的那段提示词长什么样：selftest wrap [N]
	if arg[2] == "wrap" then
		io.write(wrap_prompt("测试正文：今天几号", arg[3] or task_id()))
		os.exit(0)
	end
	if arg[2] == "deliver" then
		print("deliver    = " .. tostring(deliver("投递链路自检")))
	end
	os.exit(0)
end

-- 代码指纹：bridge 每次都是新进程，自身不含任何坐标，所有落点都在 wx.lua 里，
-- 而 wx.lua 是每次 popen 子进程重新 loadfile 的。所以「bridge 进程老」不等于
-- 「点的坐标老」——但「磁盘上的 wx.lua 老」就是真老。这两件事历史上混在一起，
-- 结果是对不准时无从判断该重启 bridge 还是该 scp。启动时把三份文件的 md5 打
-- 进日志：跟仓库 `md5sum desktop/bin/*.lua` 一比就知道谁旧了。
do
	local fp = {}
	for _, f in ipairs({ "/opt/desktop/bin/wx.lua", "/opt/desktop/bin/dynamic.lua",
	                     "/opt/desktop/bin/wx-bridge.lua" }) do
		local out = sh("md5sum " .. shq(f) .. " 2>/dev/null", false)
		local h = out and out:match("^(%x%x%x%x%x%x%x%x)")
		fp[#fp + 1] = string.format("%s=%s", f:match("[^/]+$"), h or "?")
	end
	logf("代码指纹：%s", table.concat(fp, " "))
end
logf("启动：events=%s chat=%q serve=%s", EVENTS, CHAT, SERVE)
local seen_n, stall, stall_n, seen_seq = load_state()
-- stall/stall_n 直接从盘上接着数：成功那一轮会把它清成 0，所以「stall>0」必然
-- 指的是还没投出去的那条；失败分支里 stall_n ~= n 也会自动从 1 重新数。
-- 第一条取不到的 n 记在这儿。下次被调起时若直接读到更新的 n 并投成功，说明它被跳过了
-- （copy 只能拿最下面一条，跳过的正文不可能再取回）——不记就是静默丢消息。
local lost_from = nil
-- 起手先落一行 init：lite 想核对去重时 `cat` 永远有内容可读（文件不存在会让它
-- 以为写坏了去排错）。init 的 epoch 顺便告诉人「bridge 是哪一刻起来的」。
save_claim(seen_n, "init", "")
-- 单次执行，不再轮询（2026-12-11 14:5x 用户口径）：跑一遍、该投的投掉、立刻退出。
-- 反复调起靠外部（wx-bridge.path 的 inotify / 人工），脚本自己不等时间。
-- 但保留一个**有界追赶循环**：跑到一半又有新消息落进 jsonl（path 单元在 oneshot
-- 运行期间的触发会被 systemd 并掉），不追就会把中间那条永远留在 n>seen_n 里。
-- 条件是「这轮让游标前进了」，不前进（取不到正文 / 投不出去）就立刻收工。
for pass = 1, 5 do
	local n, _, seq = last_n()
	-- detect 每随微信会话重启一次，jsonl 的 n 就从 1 重新数（它的基线是本次启动）。
	-- 而 bridge 是常驻的、state 里存着上一轮的 n（比如 56），于是新消息 n=1、2 永远
	-- 不大于 56 → 一条日志都不打、消息静默丢失（2026-12-10 00:37 实测：
	-- detect 记了 new message #1/#2，bridge 全吞，用户发消息没人回）。
	-- n 回退只可能是「detect 重启了」，把基准归零重新对齐，而不是当成旧消息跳过。
	-- 判新旧只认 seq（消息身份，epoch 秒，只增不复用）。
	-- 千万别用 n：n 是「本次运行数到第几条」，detect 重启就从 0 重来，
	-- 20:08 处理过 n=1、20:19 又数到 n=1，seen_n==1 一比就当旧消息吞掉
	-- （2026-12-11 20:19 实测：detect 报 new message #1，bridge 一句不打就退出）。
	local is_new
	if seq > 0 then
		is_new = seq > seen_seq
		if is_new and n <= seen_n then
			logf("n=%d 与游标 %d 撞车，但 seq=%d>%d 认作新消息（detect 重启后重数）",
				n, seen_n, seq, seen_seq)
		end
	else
		-- 旧事件行没有 seq：退回 n 比较，保留 detect 重启归零的老保护
		if n < seen_n then
			logf("detect 重启过（n=%d < 上一轮 %d），重置基准", n, seen_n)
			seen_n = 0
		end
		is_new = n > seen_n
	end
	-- n 变大 = 有新消息。判据只有一条：detect 数的是**未读红点**（src=unread-dot），
	-- 自己发的消息不产生未读点，所以 n 递增必然对应一条没处理过的对方消息，
	-- 拿到就 open→copy→投，不需要拿正文去猜「这是不是我自己刚回的那句」。
	if is_new then
		sleep(0.6) -- 让微信把 WAL 落完、画面稳定
		if n - seen_n > 1 then
			logf("注意：n 从 %d 跳到 %d（差 %d 条），copy 只能取最下面一条，中间那几条取不到", seen_n, n, n - seen_n)
		end
		-- 队列语义就一条：**成功才推进游标**。以前 `seen_n = n` 写在 if/else 外面，
		-- copy 失败也推进 → 这条 n 已被标成「看过」，下一轮 n > seen_n 不成立，
		-- 它永远没有第二次机会（2026-12-11 11:46:33 n=187 这条就这么丢的，而
		-- detect 明明已经数到了）。现在失败原地不动，下一轮自然再试
		-- ——重发不需要额外队列文件，游标本身就是队列。
		-- 同一次执行内先快试 COPY_TRY 次，别取一次就放弃。
		local body, tries = nil, 0
		repeat
			tries = tries + 1
			body = grab_body()
			if not (body and body ~= "") and tries < COPY_TRY then
				logf("新消息 n=%d 取正文失败（第 %d/%d 次），%.1fs 后重试", n, tries, COPY_TRY, COPY_RETRY_GAP)
				sleep(COPY_RETRY_GAP)
			end
		until (body and body ~= "") or tries >= COPY_TRY

		local ok = false
		if body and body ~= "" then
			-- 带上正文：只记字节数时，事后翻日志只能看到「新消息 37B」，
			-- 完全不知道投给 lite 的是哪一句 —— 对不上微信里的聊天记录就只能猜。
			-- 换行折成空格，一行一条；超长截断并标原长。
			local prev = body:gsub("%s+", " ")
			if #prev > 60 then prev = prev:sub(1, 60) .. "…（" .. #body .. "B）" end
			logf("新消息 n=%d %dB%s：%s", n, #body,
				tries > 1 and ("（第 " .. tries .. " 次取到）") or "", prev)
			-- 号先算、不落盘：投递失败不占号（task_id 的水位只认 delivered）。
			local id = task_id()
			-- 台账必须等投递有结果再写：以前这里在 deliver 之前就写
			-- "delivered"，投递失败也记成功，谁拿它核对都会被骗。
			ok = deliver(body, id)
			if ok then
				save_task(id, n, "delivered", body)
				save_claim(n, "delivered", body)
				logf("任务 %s 已投出（n=%d）", id, n)
			else
				save_task(id, n, "failed", body)
				save_claim(n, "failed", body)
				logf("投递失败：任务 %s 不算数（n=%d 游标不推进，下次调起重投）", id, n)
			end
		else
			save_claim(n, "nobody", "")
			lost_from = lost_from or n
			logf("新消息 n=%d 取不到正文（%d 次全败），游标停在 %d，下次调起重投",
				n, tries, seen_n)
		end

		if ok then
			if lost_from and n > lost_from then
				logf("⚠ n=%d..%d 被跳过（正文没取到，微信里还留着原文，需要你重发）", lost_from, n - 1)
			end
			lost_from = nil
			seen_n = n           -- 只有投递成功才推进游标
			if seq > 0 then seen_seq = seq end
			stall, stall_n = 0, 0
			save_state(seen_n, 0, 0, seen_seq)
		else
			-- 失败：游标不动，但把「这条已是第几次失败」落盘，够 STALL_MAX 才放弃，
			-- 以免一条取不到的正文把后面所有消息永久堵住。
			stall = (stall_n == n) and (stall + 1) or 1
			stall_n = n
			if stall >= STALL_MAX then
				logf("n=%d 连续 %d 次调起都取不到/投不出，放弃并推进游标（这条内容已丢，需要你重发）",
					n, stall)
				stall, stall_n = 0, 0
				lost_from = nil
				seen_n = n
				if seq > 0 then seen_seq = seq end
				save_state(seen_n, 0, 0, seen_seq)
			else
				save_state(seen_n, stall, stall_n, seen_seq)
			end
		end
		-- 失败就到此为止：游标不动，下次调起自然重取（本脚本不再自己等时间重试）
		break
	end
	-- 走到这儿说明这一轮游标前进了；再读一次，万一 jsonl 又长了就接着投
end
logf("本轮结束（单次执行，退出）")

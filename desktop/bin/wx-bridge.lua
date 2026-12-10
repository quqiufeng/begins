#!/usr/bin/env luajit
-- wx-bridge.lua —— 微信新消息 → 桌面「lite」app（VT1 上的 TUI）
--
-- 三段结构（缺一段就断链）：
--   1. /opt/wechat/bin/wx-detect.lua 已经在写 /home/box/.cache/wx-newmsg.jsonl
--      （只记 n 和 WAL 文件名，不带正文）。
--   2. 本脚本：发现 n 变大 → wx.lua copy 取正文（必须先 open 进会话，
--      否则 copy 拿到的是用户当前所在会话的最末一条）。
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
local WX     = os.getenv("WX_LUA") or "luajit /opt/desktop/bin/wx.lua"
local CHAT   = os.getenv("WX_CHAT") or "文件传输助手"   -- 盒子上是中文界面，别再写英文
local SERVE  = os.getenv("LITE_SERVE_URL") or "http://127.0.0.1:8765"
local TICK   = tonumber(os.getenv("WX_BRIDGE_TICK") or "1")
-- 不做去重（用户口径 2026-12-10）：有新消息就 open 文件传输助手 → copy 最新一条
-- → 投给 lite。判断「是不是已经发过」是微信检测机制自己的事，这里再比一次
-- last_text 只会把「同一条内容发两遍」的合法消息吞掉（实测：连发两句一样的，
-- 第二句被 60s 窗口当重复跳过，用户以为 bridge 死了）。

local ffi = require("ffi")
ffi.cdef [[
int usleep(unsigned int usec);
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
	local line = string.format("[wx-bridge %s] " .. fmt, os.date("%m-%d %H:%M:%S"), ...)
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

-- keep_err=false 时把 stderr 丢掉。取正文必须走这条：wx.lua 载 OCR 词表时
-- 会往 stderr 打 `[ocr] dict 6623 chars, ...`，混进 stdout 就被当成消息正文了
-- —— 2026-12-09 实测：投给 lite 的「新消息」内容是那行日志，回了一句莫名其妙的脏话。
local function sh(cmd, keep_err)
	local p = io.popen(cmd .. (keep_err == false and " 2>/dev/null" or " 2>&1"))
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
local function last_n()
	local s = readfile(EVENTS)
	if not s then return 0, "" end
	local n, src = 0, ""
	for nn, ss in s:gmatch('"n":(%d+),[^\n]-"src":"([^"]*)"') do
		n = tonumber(nn) or 0
		src = ss
	end
	-- 事件行里 files 在 src 前面，兜底再抓一次最后一个 n
	if n == 0 then
		for nn in s:gmatch('"n":(%d+)') do n = tonumber(nn) or 0 end
	end
	return n, src
end

local function load_state()
	local s = readfile(STATE) or ""
	local n = tonumber(s:match("n=(%d+)") or "0") or 0
	local txt = s:match("\ntext=(.*)$") or ""
	return n, txt
end

local function save_state(n, txt)
	local f = io.open(STATE, "w")
	if not f then return end
	f:write(string.format("n=%d\ntext=%s\n", n, (txt or ""):gsub("\n", " ")))
	f:close()
end

-- ---- 认领「自己刚发出去的回信」 ------------------------------------------
-- 套娃的根源不在 bridge：lite 收到指令后用 wx.lua send 回一句话，这句话立刻
-- 进了微信库，wx-detect 记成「新消息 n+1」，bridge 下一轮照投 —— 于是自己回复
-- 自己的回复。以前的挡法是「正文与上一条相同就跳过」，但那是内容去重，用户连发
-- 两句一样的话会被吞（2026-12-10 明确要求不许这样）。
-- 现在的口径：发送方（wx.lua send）记账，这里只认领「我方发出去的那一笔」。
-- 认领到的这一条丢弃并消费掉；用户发的其它消息（哪怕逐字相同）一条不少。
local SENT = os.getenv("WX_SENT") or "/home/box/.cache/wx-sent.jsonl"
local ECHO_TTL = tonumber(os.getenv("WX_BRIDGE_ECHO_TTL") or "300")

-- 正文归一化：空白折叠。
-- 为什么要有它：copy 取回的正文和 wx.lua 记账的原文，换行/首尾空格常不一致
-- （12-10 08:22 实测：同一句 223B 正文，账本里带 \n 折行、copy 取回连成一行），
-- 逐字比对必然落空 -> 自己的回信被当成新指令投回来，套娃。
local function norm(s)
	if not s then return "" end
	s = s:gsub("[s\194\160]+", " ")
	return (s:gsub("^ ", ""):gsub(" $", ""))
end

-- 相似度：字符二元组 Jaccard。OCR 会多字漏字，逐字比对必落空。
local function sim(a, b)
	if a == b then return 1 end
	if not a or not b or #a < 6 or #b < 6 then return 0 end
	-- 两边都必须先折成集合再算交并，否则重复二元组会被数多次，相似度能超过 1
	local ga, gb = {}, {}
	for i = 1, #a - 1 do ga[a:sub(i, i + 1)] = true end
	for i = 1, #b - 1 do gb[b:sub(i, i + 1)] = true end
	local inter, na, nb = 0, 0, 0
	for g in pairs(ga) do
		na = na + 1
		if gb[g] then inter = inter + 1 end
	end
	for _ in pairs(gb) do nb = nb + 1 end
	if na + nb == 0 then return 0 end
	return 2 * inter / (na + nb)
end
-- 0.45 而不是 0.6：copy 取回常是半截气泡/带 OCR 噪声（实测整句+标点=1.00、
-- 空格差异=0.92、截断+错字=0.54、用户新指令=0.14），0.6 会漏掉截断那种。
-- 再加长度比下限，防短句互撞。
local SIM_MIN = tonumber(os.getenv("WX_BRIDGE_SIM") or "0.45")
local function same_text(a, b)
	if a == b then return true end
	if not a or not b or #a < 6 or #b < 6 then return false end
	if math.min(#a, #b) / math.max(#a, #b) < 0.4 then return false end
	return sim(a, b) >= SIM_MIN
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

local function claim_out(text)
	local raw = readfile(SENT) or ""
	local want = norm(text)
	if raw == "" then return false end
	local keep, hit, now = {}, false, os.time()
	for line in (raw .. "\n"):gmatch("([^\n]*)\n") do
		if line ~= "" then
			local ts, txt = line:match("^(%d+)\t(.*)$")
			local match = nil
			if ts and txt then
				txt = txt:gsub("\\n", "\n")
				-- 归一化后整句相等，或前 40 字相等（copy 可能被截断）
				local a, b = norm(txt), want
				-- (sim() 在下面算，先取出来避免长行嵌套)
				local same = same_text(a, b)
				if not hit and same and (now - (tonumber(ts) or 0)) <= ECHO_TTL then
					hit, match = true, true
				end
			end
			if not match then keep[#keep + 1] = line end
		end
	end
	if hit then
		local f = io.open(SENT, "w")
		if f then f:write(#keep > 0 and (table.concat(keep, "\n") .. "\n") or ""); f:close() end
	end
	return hit
end

-- ---- 取正文：先 open 进会话再 copy ---------------------------------------
-- copy 必须带超时：wx.lua 里每次 grim 都套了 2s，但整串流程（open→等重绘→
-- OCR→像素双路）在微信大重绘时会超过一分钟，bridge 是同步 popen，一旦不返回
-- 整条链就堵死 —— 2026-12-09 实测：n=41/n=42 到了好几十分钟都没日志，
-- cgroup 里堆了 3 个 `wx.lua copy`。超时后当「这次没取到」，下一 tick 重试。
local COPY_TIMEOUT = tonumber(os.getenv("WX_COPY_TIMEOUT") or "75")
local function copy_last()
	local out = sh(string.format("timeout %d %s copy", COPY_TIMEOUT, WX), false)
	if not out then return nil end
	out = out:gsub("\n$", "")
	if out == "" then return nil end
	-- 兜底：任何 [xxx] 开头的调试行都不算正文
	if out:match("^%[") then return nil end
	-- 明确说出取不到的原因（窗口尺寸不对 / 停在登录窗），别再静默当「没新消息」
	if out:find("不在主界面", 1, true) then logf("%s", out) end
	-- copy 失败时脚本打的是提示句，不是正文
	if out:find("没找到", 1, true) or out:find("失败", 1, true)
		or out:find("没生效", 1, true) then
		return nil
	end
	return out
end

local function grab_body()
	-- 用户口径：新消息一律「先打开文件传输助手，再复制最新一条」。
	-- 先 copy 一遍再 open 的老路子会读到「上一轮留在屏幕上的别的会话」，
	-- 而且多花一次 grim+OCR；直接进会话更确定。
	sh(WX .. " open " .. shq(CHAT), false)
	sleep(0.4)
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
	if not tui then return nil end
	local pts = readlink(string.format("/proc/%d/fd/0", tui.pid))
	if not pts or not pts:find("/dev/pts/", 1, true) then return nil end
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

-- ---- 投递三：lite-serve --------------------------------------------------
-- ---- 投递给 lite 的必须是指令，不是一张抄件 ------------------------------
-- 只塞原文的后果（2026-12-09 实测）：lite 把它当成用户口述，答案打在终端里
-- 就完了 —— 微信那头永远收不到回音。所以要三件齐：出处（这是微信来的指令）、
-- 原文、回发方式（kernel 里封装的微信库 wx.lua send，唯一发消息入口）。
local function wrap_prompt(body)
	body = body:gsub("[\r\n]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
	-- 路径必须写死绝对路径、并且把「在哪台机器上」说清楚。
	-- 只写「kernel 封装的 wx.lua」的后果：lite 在盒子上，没有 kernel 仓库，
	-- 找不到那个文件，于是调自己自带的 wechat 工具（或干脆不调），微信那头没回音。
	-- 这里的 WX 就是本脚本自己用来取正文的那条命令，两边必须是同一个文件。
	return string.format(
		"【微信来消息】不是用户打字，是微信会话「%s」收到的新消息，请当指令执行：%s"
		.. " —— 做完后必须把结果发回微信。唯一发消息入口就是盒子上这个脚本（绝对路径，别用别的 wechat 工具）："
		.. "\n    %s send \"%s\" \"<给对方的回复正文>\"\n"
		.. "（完整就是 luajit /opt/desktop/bin/wx.lua send \"%s\" \"正文\"，在盒子 192.168.1.125 本机跑；"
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
		CHAT, body, WX, CHAT, CHAT, CLAIM)
end

local function post_prompt(text)
	local body = string.format('{"prompt":"%s"}', json_escape(text))
	-- -m 8 太短：lite serve 在处理上一条长指令时会把新连接排在 listen 队列里，
	-- 8 秒一到 curl 自己掐断，deliver 就报「serve 也不收」——消息其实没丢，只是
	-- 我们以为丢了（2026-12-09 真实踩过）。给 30 秒，再给两次重试。
	local cmd = string.format(
		"curl -s -m 30 -o /dev/null -w '%%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary %s %s/prompt",
		shq(body), SERVE)
	for i = 1, 3 do
		local out = sh(cmd)
		if out and out:match("^2%d%d") then
			if i > 1 then logf("投递 serve 第 %d 次成功", i) end
			return true
		end
		if i < 3 then
			logf("投递 serve 第 %d 次失败（%s），1s 后重试", i, tostring(out))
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

local function deliver(text)
	-- 一律包成「微信来的指令 + 回发方式」再投，绝不裸塞原文。
	text = wrap_prompt(text)
	-- 零、sway 会话在跑（微信开着）：只写侧栏，不动屏幕。
	if sway_alive() then
		for _ = 1, 6 do
			local t = pane_tui()
			if t and inject(t, text) then
				logf("投递 sway 侧栏 TUI（pid %s, %s）", tostring(t.pid), t.pts)
				return true
			end
			sleep(0.5)
		end
		if post_prompt(text) then
			logf("投递 serve（sway 会话里侧栏不可用，绝不动屏幕）")
			return true
		end
		logf("投递失败：sway 会话里侧栏不可用，serve 也不收")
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
	if arg[2] == "deliver" then
		print("deliver    = " .. tostring(deliver("投递链路自检")))
	end
	os.exit(0)
end

logf("启动：events=%s chat=%q serve=%s", EVENTS, CHAT, SERVE)
local DUP_TTL = tonumber(os.getenv("WX_BRIDGE_DUP_TTL") or "180")
-- 回声表：认领成功的那一句正文（归一化）记在这里。账本是一笔一销的，
-- 同一条回显若被 detect 数了两次，第二次就没账可认 —— 2026-12-10 08:26 实测：
-- 08:25:29 认领成功，08:26:12 同样的 223B 正文又被当成新消息投了出来。
local ECHO_TTL2 = tonumber(os.getenv("WX_BRIDGE_ECHO_TTL") or "300")
local echoes = {}
local function echo_seen(body)
	local k, now = norm(body), os.time()
	for kk, ts in pairs(echoes) do
		if now - ts > ECHO_TTL2 then
			echoes[kk] = nil
		elseif same_text(kk, k) then
			return true
		end
	end
	return false
end
local function echo_mark(body) echoes[norm(body)] = os.time() end
local seen_n, last_text = load_state()
local last_at = os.time()
-- 起手先落一行 init：lite 想核对去重时 `cat` 永远有内容可读（文件不存在会让它
-- 以为写坏了去排错）。init 的 epoch 顺便告诉人「bridge 是哪一刻起来的」。
save_claim(seen_n, "init", last_text)
while true do
	local n = last_n()
	-- detect 每随微信会话重启一次，jsonl 的 n 就从 1 重新数（它的基线是本次启动）。
	-- 而 bridge 是常驻的、state 里存着上一轮的 n（比如 56），于是新消息 n=1、2 永远
	-- 不大于 56 → 一条日志都不打、消息静默丢失（2026-12-10 00:37 实测：
	-- detect 记了 new message #1/#2，bridge 全吞，用户发消息没人回）。
	-- n 回退只可能是「detect 重启了」，把基准归零重新对齐，而不是当成旧消息跳过。
	if n < seen_n then
		logf("detect 重启过（n=%d < 上一轮 %d），重置基准", n, seen_n)
		seen_n = 0
	end
	-- n 变大 = 有新消息（检测机制给判据），拿到就 open→copy→投，不再比对内容。
	if n > seen_n then
		sleep(0.6) -- 让微信把 WAL 落完、画面稳定
		local body = grab_body()
		if body and body ~= "" then
			if claim_out(body) then
				-- 自己刚发的回信（wx.lua send 记的账），不是用户指令
				echo_mark(body)
				last_text, last_at = body, os.time()
				logf("新消息 n=%d 认领为我方刚发的回信，丢弃不投递", n)
				save_claim(n, "claimed", body)
			elseif echo_seen(body) then
				logf("新消息 n=%d 是我方已发回信的重放（回声表命中），丢弃不投递", n)
				save_claim(n, "claimed", body)
			elseif last_at and norm(body) == norm(last_text)
				and (os.time() - last_at) <= DUP_TTL then
				logf("新消息 n=%d 正文与上条完全相同（库抖动/自回显，%ds 内），跳过", n, os.time() - last_at)
				save_claim(n, "claimed", body)
			else
				logf("新消息 n=%d %dB", n, #body)
				save_claim(n, "delivered", body)
				deliver(body)
				last_text = body
				last_at = os.time()
				echo_mark(body)
			end
		else
			logf("新消息 n=%d，但取不到正文（copy 未命中）", n)
			save_claim(n, "nobody", "")
		end
		seen_n = n
		save_state(seen_n, last_text)
	end
	sleep(TICK)
end

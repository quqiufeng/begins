-- remote/lua/lancheck.lua —— 「这个连接算不算局域网」的判据引擎
--
-- 为什么不继续用 nginx 的 allow/deny：那是**写死网段**（allow 192.168.1.0/24）。
-- 盒子靠 DHCP 拿地址，换路由器/换网段/加个 5G 中继就得改配置 reload，忘一次就是
-- 要么全拒、要么全放。这里换成：listen 0.0.0.0（全地址），access 阶段运行时
-- getifaddrs() 枚举**本机接口的真实地址和掩码**，算出「本机此刻在哪几个内网里」，
-- 再判断对端是否落在其中。网段变了自动跟随，配置一个字都不用动。
--
-- 三道判据（顺序即优先级）：
--   1. 对端回环（127.0.0.0/8、::1）         → 放（本机 qr/shot/healthz 自测全靠它）
--   2. 连接落在哪块网卡上（ngx.var.server_addr）
--      - 回环                              → 放
--      - 落在一块**内网**网卡上             → 继续第 3 步
--      - 落在公网/无地址的网卡上            → 拒（连 WAN 口的请求一律不理，
--                                              等价于以前「只 bind 内网网卡」）
--   3. 对端是否落在该内网网卡的网段里（用真实掩码算，不是假定 /24）→ 放/拒
--
-- 「内网」= RFC1918（10/8、172.16/12、192.168/16）+ CGNAT 100.64/10（Tailscale 等）
-- + 链路本地 169.254/16。**公网 IP 的网卡永远不授予访问权**——盒子挂在公网 DHCP
-- 段上的时候，这条就是唯一的闸。
--
-- 可测：不依赖 ngx（ngx.now/ngx.log 有兜底），所以
--   luajit -e 'print(require("lancheck").allow("192.168.1.10","192.168.1.125"))'
-- 能直接在本机/盒子上跑单测。

local ffi = require("ffi")
local bit = require("bit")

-- cdef 用 pcall 包起来：别的模块可能已经声明过 struct sockaddr（同一 VM 里重复
-- cdef 会抛 "attempt to redefine")。
if not pcall(ffi.typeof, "struct ifaddrs") then
	pcall(ffi.cdef, [[
		struct sockaddr {
			unsigned short sa_family;
			char           sa_data[14];
		};
		typedef struct ifaddrs ifaddrs;
		struct ifaddrs {
			ifaddrs         *ifa_next;
			char            *ifa_name;
			unsigned int     ifa_flags;
			struct sockaddr *ifa_addr;
			struct sockaddr *ifa_netmask;
			void            *ifa_ifu;
			void            *ifa_data;
		};
		int  getifaddrs(ifaddrs **);
		void freeifaddrs(ifaddrs *);
	]])
end

local C = ffi.C
local AF_INET     = 2
local IFF_UP      = 0x1
local IFF_LOOPBACK = 0x8

-- 兜底：模块也可能被非 nginx 的 luajit 加载（单测/check.sh）
local now = (ngx and ngx.now) and function() return ngx.now() end
	or function() return os.time() end
local log = (ngx and ngx.log) and function(lvl, ...) ngx.log(lvl, ...) end
	or function(_, ...) end
local WARN = (ngx and ngx.WARN) or 4
local ERR  = (ngx and ngx.ERR)  or 3

local M = {}

-- ---------------------------------------------------------------- 地址工具

-- 4 个字节 → 主机序 32 位整数（与 bit.* 的 32 位语义一致，全模块统一用这套约定）
local function u32(a, b, c, d)
	return a * 16777216 + b * 65536 + c * 256 + d
end

-- "a.b.c.d" → 整数；带 : 的（IPv6）或非法 → nil
local function parse(s)
	if type(s) ~= "string" then return nil end
	local a, b, c, d = s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	if not a then return nil end
	a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
	if a > 255 or b > 255 or c > 255 or d > 255 then return nil end
	return u32(a, b, c, d)
end

local function fmt(n)
	return table.concat({
		bit.band(bit.rshift(n, 24), 0xff),
		bit.band(bit.rshift(n, 16), 0xff),
		bit.band(bit.rshift(n, 8), 0xff),
		bit.band(n, 0xff),
	}, ".")
end

-- bit.* 一律按 **有符号 32 位** 返回，而 192.168/16 这类常量的数值 > 2^31，
-- 拿双精度字面量去比会恒不相等（踩过：192.168.1.10 被判成公网）。所以常量
-- 统一过 bit.tobit，比较两边都走 bit.*。
local function s32(n) return bit.tobit(n) end

local function is_loopback(n) return bit.rshift(bit.band(n, s32(0xff000000)), 24) == 127 end

-- 内网段表：{network, mask}（已归一成有符号 32 位）
local PRIVATE = {
	{ s32(parse("10.0.0.0")),    s32(parse("255.0.0.0"))   },
	{ s32(parse("172.16.0.0")),  s32(parse("255.240.0.0")) },
	{ s32(parse("192.168.0.0")), s32(parse("255.255.0.0")) },
	{ s32(parse("100.64.0.0")),  s32(parse("255.192.0.0")) }, -- CGNAT / Tailscale / 运营商大内网
	{ s32(parse("169.254.0.0")), s32(parse("255.255.0.0")) }, -- 链路本地（直连网线）
	{ s32(parse("127.0.0.0")),   s32(parse("255.0.0.0"))   },
}

local function is_private(n)
	for i = 1, #PRIVATE do
		local p = PRIVATE[i]
		if bit.band(n, p[2]) == p[1] then return true end
	end
	return false
end

local function in_subnet(ip, net, mask)
	if not ip or not mask or mask == 0 then return false end
	-- bit.band 的结果是有符号 32 位，两边都过一遍 bit.* 才可比
	return bit.band(ip, mask) == bit.band(s32(net), mask)
end

-- 后缀长度：/24 这种（只用来打日志和给 check.sh 显示）
local function prefix_len(mask)
	local n, m = 0, s32(mask)
	while m ~= 0 and bit.band(m, s32(0x80000000)) ~= 0 do
		n, m = n + 1, bit.lshift(m, 1)
	end
	return n
end

M.parse, M.fmt, M.in_subnet, M.is_private = parse, fmt, in_subnet, is_private

-- ---------------------------------------------------------------- 接口枚举

-- 返回 { {name=, addr=<int>, mask=<int>, prefix=, private=<bool>}, ... }
-- 只收 AF_INET、IFF_UP、非回环、掩码非 0 的地址。**不按接口名过滤**（eth0/wlan0/
-- end0/usb0 各平台叫法不同），私网与否一律靠地址段判断。
local function scan()
	local pp = ffi.new("ifaddrs *[1]")
	if C.getifaddrs(pp) ~= 0 then
		return nil, "getifaddrs 失败 errno=" .. tostring(ffi.errno())
	end
	local list, it = {}, pp[0]
	while it ~= nil do
		local sa, nm = it.ifa_addr, it.ifa_netmask
		local flags = tonumber(it.ifa_flags) or 0
		if sa ~= nil and nm ~= nil
			and ffi.cast("uint16_t *", sa)[0] == AF_INET
			and bit.band(flags, IFF_UP) ~= 0
			and bit.band(flags, IFF_LOOPBACK) == 0
		then
			-- sockaddr_in 的内存布局：family(2) port(2) addr(4)，网络序；
			-- aarch64/x86 都是小端，所以 addr 就是第 5~8 字节，按字节读最省事。
			local ab, mb = ffi.cast("const uint8_t *", sa), ffi.cast("const uint8_t *", nm)
			local addr = u32(ab[4], ab[5], ab[6], ab[7])
			local mask = u32(mb[4], mb[5], mb[6], mb[7])
			if mask ~= 0 then
				list[#list + 1] = {
					name    = ffi.string(it.ifa_name),
					addr    = addr,
					mask    = mask,
					prefix  = prefix_len(mask),
					private = is_private(addr),
				}
			end
		end
		it = it.ifa_next
	end
	C.freeifaddrs(pp[0])
	return list
end

-- 缓存：worker 级，TTL 秒。DHCP 续约换地址最多滞后 TTL，代价是一秒几次 syscall。
local TTL = tonumber(_G.LANCHECK_TTL or "") or 5
local cache = { at = -1e9, list = nil, err = nil }

local function addrs()
	local t = now()
	if cache.list and (t - cache.at) < TTL then return cache.list end
	local list, err = scan()
	cache.at, cache.list, cache.err = t, list, err
	if not list then log(ERR, "lancheck: ", err) end
	return list, err
end

M.addrs = addrs

-- ---------------------------------------------------------------- 判据

-- allow(remote, server[, t]) → true, reason | false, reason
--   remote = ngx.var.remote_addr（对端）
--   server = ngx.var.server_addr（这条连接落在本机哪个地址上；可省）
function M.allow(remote, server)
	if type(remote) ~= "string" or remote == "" then return false, "no-remote" end

	-- IPv6：站点只 listen IPv4，正常进不来；真进来了只认 ::1
	if remote:find(":", 1, true) then
		if remote == "::1" then return true, "loopback6" end
		return false, "not-lan-v6"
	end

	local r = parse(remote)
	if not r then return false, "bad-remote" end
	if is_loopback(r) then return true, "loopback" end

	local list, err = addrs()
	if not list then return false, "no-ifaddrs" .. (err and (" " .. err) or "") end

	-- 判据 2：连接落在哪块网卡上。server_addr 是公网 IP / 不在任何私网接口里
	-- → 请求是从 WAN 侧进来的，直接拒（这条等价于「只 bind 内网网卡」）。
	local s = server and parse(server) or nil
	if s then
		if is_loopback(s) then return true, "loopback" end
		local on_lan = false
		for i = 1, #list do
			local e = list[i]
			if e.private and in_subnet(s, e.addr, e.mask) then on_lan = true break end
		end
		if not on_lan then
			return false, "not-on-lan-iface " .. server
		end
	end

	-- 判据 3：对端是否落在我任一内网网段里（真实掩码，不是假定 /24）
	for i = 1, #list do
		local e = list[i]
		if e.private and in_subnet(r, e.addr, e.mask) then
			return true, e.name .. "/" .. e.prefix
		end
	end
	return false, "not-in-lan " .. remote
end

-- 给 check.sh / 排错用的一行摘要
function M.describe()
	local list = addrs()
	if not list then return "getifaddrs 不可用" end
	local out = {}
	for i = 1, #list do
		local e = list[i]
		out[#out + 1] = string.format("%s %s/%d%s", e.name, fmt(e.addr), e.prefix,
			e.private and "" or "(公网,不授权)")
	end
	if #out == 0 then return "没有可用接口" end
	return table.concat(out, "  ")
end

return M

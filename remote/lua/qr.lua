-- remote/lua/qr.lua — GET /qr_code：现场出二维码 PNG（白色静区 + 黑模块）
--
-- 装到 /opt/remote/lua/qr.lua，由 conf/site-setup.conf 的 `location = /qr_code`
-- 用 content_by_lua_file 调用。逻辑是 desktop/tools/gen_qr.lua 的同一套：
-- LuaJIT FFI 调 libqrencode.so.4 编矩阵、libz 压 IDAT，进程内拼 PNG 头，
-- 不 fork、不落盘、不 shell 出去问 `ip`。
--
-- 参数（都可省）：
--   url     二维码内容；默认 http://<Host 头原文（含端口）>/，
--           回环地址时退化成 http://<第一个非回环 IPv4>:8080/
--   scale   每模块像素，默认 16（528² = (29+4*2)*16）
--   margin  静区模块数，默认 4（QR 规范下限）
--   level   L|M|Q|H，默认 M
--   text    同 url（别名，方便 ?text=hello 试）
--
-- 为什么放这儿而不是继续在桌面起桌前跑 gen-qr.sh：盒子是 DHCP，换网 IP 就变，
-- 桌面那份 PNG 得等下次起桌才刷新；走 HTTP 则「谁扫谁带自己的 Host 头」，
-- 也顺手给手机页留了个可直接 <img src="/qr_code"> 的入口。

local ffi = require("ffi")
local bit = require("bit")

-- cdef 分两块：QR/zlib 是独有的，必须成功；ifaddrs 可能与 ngx_lua 自带定义撞车
-- （worker 里 `struct sockaddr` 早被别的模块 cdef 过了 → "attempt to redefine"），
-- 所以这块 pcall 掉错误，撞了就复用已有定义，反正 ABI 一样。
local ok, cerr = pcall(ffi.cdef, [[
typedef struct { int version; int width; unsigned char *data; } QRcode;
QRcode *QRcode_encodeString(const char *string, int version, int level, int hint,
                            int casesensitive);
void QRcode_free(QRcode *qrcode);

unsigned long compressBound(unsigned long sourceLen);
int compress2(unsigned char *dest, unsigned long *destLen, const unsigned char *source,
              unsigned long sourceLen, int level);
unsigned long crc32(unsigned long crc, const unsigned char *buf, unsigned int len);
]])
if not ok then error("qr: ffi.cdef 失败: " .. tostring(cerr), 0) end

pcall(ffi.cdef, [[
struct ifaddrs {
	struct ifaddrs *ifa_next;
	char *ifa_name;
	unsigned int ifa_flags;
	void *ifa_addr;
	void *ifa_netmask;
	void *ifa_dstaddr;
	void *ifa_data;
};
int getifaddrs(struct ifaddrs **ifap);
void freeifaddrs(struct ifaddrs *ifa);
]])

-- worker 里首次用到才 dlopen（nginx -t / reload 阶段不碰）
local qr, z
local function libs()
	if qr then return qr, z end
	local function load_any(names, what)
		for _, n in ipairs(names) do
			local ok, lib = pcall(ffi.load, n)
			if ok then return lib end
		end
		error(("%s 找不到（试过 %s）"):format(what, table.concat(names, ", ")), 0)
	end
	qr = load_any({ "libqrencode.so.4", "libqrencode.so", "qrencode" }, "libqrencode")
	z = load_any({ "libz.so.1", "libz.so", "z" }, "libz")
	return qr, z
end

local floor = math.floor
local LEVEL = { L = 0, M = 1, Q = 2, H = 3 }
local MODE_8 = 3 -- QR_MODE_8

local function encode(text, level)
	local q = libs()
	local code = q.QRcode_encodeString(text, 0, LEVEL[level] or LEVEL.M, MODE_8, 1)
	if code == nil or code == ffi.NULL then error("QRcode_encodeString 失败（内容过长？）", 0) end
	local n = code.width
	local data = ffi.new("uint8_t[?]", n * n)
	ffi.copy(data, code.data, n * n)
	local ver = code.version
	q.QRcode_free(code)
	return { width = n, ver = ver, data = data }
end

--------------------------------------------------------------------------- 本机 IP

-- 网卡打分：越小越优先；nil = 这张卡上的地址根本不能写进二维码。
-- 「第一张 up 的非回环卡」不够用——盒子上还有 mihomo 的 tun（198.18.0.0/30
-- fake-ip），按顺序它可能排在 eth0 前面，扫出来是个手机永远连不上的地址。
--   1 = 192.168/16   2 = 10/8   3 = 172.16/12   4 = 其它公网地址
--   nil = 127/8 回环、169.254/16 链路本地、198.18/15 fake-ip、100.64/10 CGNAT
local function ip_rank(a, b)
	if a == 192 and b == 168 then return 1 end
	if a == 10 then return 2 end
	if a == 172 and b >= 16 and b <= 31 then return 3 end
	if a == 127 or a == 0 then return nil end
	if a == 169 and b == 254 then return nil end
	if a == 198 and (b == 18 or b == 19) then return nil end
	if a == 100 and b >= 64 and b <= 127 then return nil end
	return 4
end

local function first_ipv4()
	local head = ffi.new("struct ifaddrs *[1]")
	if ffi.C.getifaddrs(head) ~= 0 then return nil end
	local best, best_rank
	local p = head[0]
	while p ~= nil do
		local addr = p.ifa_addr
		if addr ~= nil then
			-- 不 cdef struct sockaddr/sockaddr_in（会跟 ngx_lua 里的定义冲突），
			-- 直接按 ABI 取：sa_family 在偏移 0（AF_INET=2），sin_addr 在偏移 4。
			local fam = ffi.cast("uint16_t *", addr)[0]
			local up = bit.band(p.ifa_flags, 1) ~= 0  -- IFF_UP
			local lo = bit.band(p.ifa_flags, 8) ~= 0  -- IFF_LOOPBACK
			if fam == 2 and up and not lo then
				local b = ffi.cast("uint8_t *", addr)
				local a1, a2, a3, a4 = tonumber(b[4]), tonumber(b[5]),
					tonumber(b[6]), tonumber(b[7])
				local r = ip_rank(a1, a2)
				if r and (not best_rank or r < best_rank) then
					best, best_rank = ("%d.%d.%d.%d"):format(a1, a2, a3, a4), r
					if r == 1 then break end
				end
			end
		end
		p = p.ifa_next
	end
	ffi.C.freeifaddrs(head[0])
	return best
end

--------------------------------------------------------------------------- PNG

local function be32(n)
	n = tonumber(n) -- c_int/cdata 兜底（code.width 是 cdata）
	return string.char(bit.band(bit.rshift(n, 24), 255), bit.band(bit.rshift(n, 16), 255),
		bit.band(bit.rshift(n, 8), 255), bit.band(n, 255))
end

local function chunk(typ, data)
	local zz = select(2, libs())
	local crc = zz.crc32(0, nil, 0)
	crc = zz.crc32(crc, typ, #typ)
	if #data > 0 then crc = zz.crc32(crc, data, #data) end
	return be32(#data) .. typ .. data .. be32(crc)
end

-- 灰度 8bit（0=黑 255=白），静区纯白，每行 filter=0。
-- 按「模块行」算一条 scanline 再 ffi.copy 重复 scale 次：528² 也就几百微秒。
local function png_bytes(m, scale, margin)
	local zz = select(2, libs())
	local n = tonumber(m.width)
	local w = (n + margin * 2) * scale
	local h = w
	local stride = w + 1

	local raw = ffi.new("uint8_t[?]", h * stride)
	local line = ffi.new("uint8_t[?]", stride)
	line[0] = 0 -- filter: None

	local cur = -1000
	for y = 0, h - 1 do
		local my = floor(y / scale) - margin
		if my ~= cur then
			cur = my
			if my < 0 or my >= n then
				ffi.fill(line + 1, w, 255)
			else
				local base = my * n
				for x = 0, w - 1 do
					local mx = floor(x / scale) - margin
					line[1 + x] = (mx >= 0 and mx < n and bit.band(m.data[base + mx], 1) == 1)
						and 0 or 255
				end
			end
		end
		ffi.copy(raw + y * stride, line, stride)
	end

	local src_len = ffi.cast("unsigned long", h * stride)
	local cap = zz.compressBound(src_len) + 64
	local zbuf = ffi.new("uint8_t[?]", cap)
	local zlen = ffi.new("unsigned long[1]", cap)
	local rc = zz.compress2(zbuf, zlen, raw, src_len, 9)
	if rc ~= 0 then error("compress2 失败 rc=" .. rc, 0) end

	local ihdr = be32(w) .. be32(h) .. string.char(8, 0, 0, 0, 0) -- 8bit 灰度
	return "\137PNG\r\n\26\n"
		.. chunk("IHDR", ihdr)
		.. chunk("IDAT", ffi.string(zbuf, tonumber(zlen[0])))
		.. chunk("IEND", "")
end

--------------------------------------------------------------------------- 参数

local function clamp(v, lo, hi, dflt)
	v = tonumber(v)
	if not v then return dflt end
	if v < lo then return lo end
	if v > hi then return hi end
	return floor(v)
end

local function default_url()
	-- 用 Host 头原文（ngx.var.http_host 带端口，ngx.var.host 不带），
	-- 否则端口会被丢掉，扫出来是 80。
	local host = ngx.var.http_host or ngx.var.host or ""
	if host ~= "" and host ~= "localhost" and not host:match("^127%.") then
		return ("http://%s/"):format(host)
	end
	-- 回环/无 Host（桌面自己来取图就是这种情况，见 desktop 的「遥控」格子）：
	-- 主机换成第一个非回环 IPv4，端口跟**当前站点**走——这里原来写死 8080，
	-- 8081 上取的二维码就会把手机指到配置页去。
	local port = ngx.var.server_port or "8080"
	if port == "80" then return ("http://%s/"):format(first_ipv4() or "127.0.0.1") end
	return ("http://%s:%s/"):format(first_ipv4() or "127.0.0.1", port)
end

--------------------------------------------------------------------------- main

local text = ngx.var.arg_url
if not text or text == "" then text = ngx.var.arg_text end
if not text or text == "" then text = default_url() end
if #text > 512 then
	ngx.status = 414
	ngx.say("内容太长（>512 字节），二维码装不下\n")
	return
end

local scale = clamp(ngx.var.arg_scale, 1, 64, 16)
local margin = clamp(ngx.var.arg_margin, 0, 16, 4)
local level = (ngx.var.arg_level or "M"):upper()
if not LEVEL[level] then level = "M" end

local ok, png = pcall(function()
	return png_bytes(encode(text, level), scale, margin)
end)
if not ok then
	ngx.log(ngx.ERR, "qr: ", png)
	ngx.status = 500
	ngx.say("生成失败: ", png, "\n")
	return
end

ngx.header["Content-Type"] = "image/png"
-- IP 会变，二维码内容跟着 Host 变；别让手机/代理缓存住旧图
ngx.header["Cache-Control"] = "no-store, max-age=0"
ngx.header["X-Qr-Content"] = text
ngx.print(png)

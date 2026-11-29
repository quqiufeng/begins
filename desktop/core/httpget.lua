-- desktop/core/httpget.lua — 一个 GET，把响应体写进文件（libcurl FFI，零 fork）
--
-- 只有桌面「遥控」格子用：二维码不在本地预生成，而是现场问本机 openresty
-- （8081 的 /qr.png）要图——盒子是 DHCP，IP 变了桌面那份 png 就成了废纸，
-- 而 HTTP 这边「谁取图谁带 Host 头」，nginx 里 qr.lua 按当前 IP + 端口出图，
-- 永远指得到当下这台盒子。
--
-- 为什么不用 io.popen("curl …")：桌面是常显进程，主循环里 fork 一次
-- 会连带 DRM/GL 状态和信号处理一起抖；dav.lua 已经证明 libcurl FFI 这条路能走。
-- cdef 全部 pcall 掉：dav.lua 先加载过一遍，重复定义会炸 "attempt to redefine"。

local ffi = require("ffi")

local M = {}

local curl

do
	local ok, lib = pcall(ffi.load, "libcurl.so.4")

	if not ok then ok, lib = pcall(ffi.load, "libcurl.so") end
	if not ok then ok, lib = pcall(ffi.load, "curl") end

	if ok then
		local okc = pcall(ffi.cdef, [[
		typedef void CURL;
		typedef int CURLcode;
		typedef int CURLoption;
		typedef struct hg_FILE hg_FILE;
		CURL *curl_easy_init(void);
		void curl_easy_cleanup(CURL *handle);
		CURLcode curl_easy_setopt(CURL *handle, CURLoption option, ...);
		CURLcode curl_easy_perform(CURL *handle);
		const char *curl_easy_strerror(CURLcode code);
		int curl_easy_getinfo(CURL *handle, int info, ...);
		void curl_global_init(long flags);
		hg_FILE *fopen(const char *path, const char *mode);
		int fclose(hg_FILE *stream);
		]])

		if okc then
			curl = lib
			pcall(curl.curl_global_init, 3) -- CURL_GLOBAL_ALL
		end
	end
end

M.available = curl ~= nil

local OPT = {
	URL = 10002,
	WRITEDATA = 10001,
	FOLLOWLOCATION = 52,
	NOSIGNAL = 99,
	CONNECTTIMEOUT = 78,
	TIMEOUT = 13,
	USERAGENT = 10018,
	RESPONSE_CODE = 2097154, -- CURLINFO_RESPONSE_CODE
}

-- GET url → 写进 path，返回 HTTP 状态码；失败返回 nil, err
function M.get_to_file(url, path, opts)
	if not curl then return nil, "没有 libcurl" end
	if not url or url == "" then return nil, "空 URL" end
	opts = opts or {}

	local fp = curl.fopen(path, "wb")

	if fp == nil then return nil, "写不了 " .. tostring(path) end

	local h = curl.curl_easy_init()

	if h == nil then
		curl.fclose(fp)
		return nil, "curl_easy_init 失败"
	end

	local function set(o, v) curl.curl_easy_setopt(h, o, v) end

	set(OPT.URL, ffi.cast("const char *", url))
	set(OPT.WRITEDATA, ffi.cast("void *", fp)) -- 默认写回调就是 fwrite 到 WRITEDATA
	set(OPT.NOSIGNAL, ffi.cast("long", 1))
	set(OPT.FOLLOWLOCATION, ffi.cast("long", 1))
	set(OPT.CONNECTTIMEOUT, ffi.cast("long", opts.connect_timeout or 2))
	set(OPT.TIMEOUT, ffi.cast("long", opts.timeout or 3))
	set(OPT.USERAGENT, ffi.cast("const char *", "desktop/1.0"))

	local rc = curl.curl_easy_perform(h)
	local code = ffi.new("int[1]", 0)

	curl.curl_easy_getinfo(h, OPT.RESPONSE_CODE, code)
	local http = code[0]

	curl.curl_easy_cleanup(h)
	curl.fclose(fp)

	if rc ~= 0 then
		os.remove(path)
		return nil, ("curl: %s"):format(ffi.string(curl.curl_easy_strerror(rc)))
	end
	if http ~= 200 then
		os.remove(path)
		return nil, ("HTTP %d"):format(http)
	end
	return http
end

return M

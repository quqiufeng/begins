-- proc.lua — 纯 Lua 扫 /proc 判断进程是否在跑（**不用 io.popen**）
--
-- 为什么要自己扫：io.popen("pgrep …") 在盒上实测 **330–440ms** 一次
-- （fork sh → exec pgrep → 扫 /proc → 回收）。resolve() 的探测链、external_up()
-- 每次都走它，而这些全在 keybd 单线程主循环的**按键路径**上，于是 H5/遥控器
-- 按一个键白等 0.7–1s（还动不动超 2.5s 让 nginx 报「keybd 无应答」）。
-- 直接 opendir("/proc") + 读 comm/cmdline 只要 1–3ms。
local ffi = require("ffi")

ffi.cdef [[
typedef struct __dirstream DIR;
DIR *opendir(const char *name);
struct dirent {
	uint64_t d_ino;
	int64_t  d_off;
	unsigned short d_reclen;
	unsigned char  d_type;
	char d_name[256];
};
struct dirent *readdir(DIR *dirp);
int closedir(DIR *dirp);
]]

local M = {}

local function readfile(path)
	local f = io.open(path, "rb")

	if not f then return nil end
	local s = f:read("*a")

	f:close()
	return s
end

-- 遍历 /proc/<pid>/*，fn(pid) 返回真即停
local function each(fn)
	local d = ffi.C.opendir("/proc")

	if d == nil then return end
	while true do
		local e = ffi.C.readdir(d)

		if e == nil then break end
		local name = ffi.string(e.d_name)
		local pid = tonumber(name)

		if pid and fn(pid) then break end
	end
	ffi.C.closedir(d)
end

-- comm 精确匹配（等价 pgrep -x name）
function M.comm(name)
	local hit = false

	each(function(pid)
		local c = readfile("/proc/" .. pid .. "/comm")

		if c then
			if c:sub(-1) == "\n" then c = c:sub(1, -2) end
			if c == name then hit = true; return true end
		end
	end)
	return hit
end

-- 任意进程的 comm 落在列表里
function M.comm_any(names)
	local want = {}

	for _, n in ipairs(names) do want[n] = true end
	local hit = false

	each(function(pid)
		local c = readfile("/proc/" .. pid .. "/comm")

		if c then
			if c:sub(-1) == "\n" then c = c:sub(1, -2) end
			if want[c] then hit = true; return true end
		end
	end)
	return hit
end

-- cmdline 子串匹配（等价 pgrep -f 'pat'），pat 里的 [x] 写法照旧可用
function M.cmdline(pat)
	-- '[n]ative-reader' → 'native-reader'：pgrep 用它躲开自身的写法
	pat = pat:gsub("%[([^%]]*)%]", "%1")
	local hit = false

	each(function(pid)
		local c = readfile("/proc/" .. pid .. "/cmdline")

		if c and c:find(pat, 1, true) then hit = true; return true end
	end)
	return hit
end

return M

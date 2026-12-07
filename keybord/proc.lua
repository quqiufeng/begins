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

-- 列一个目录下的条目名（不含 . 与 ..）
local function listdir(path)
	local out = {}
	local d = ffi.C.opendir(path)

	if d == nil then return out end
	while true do
		local e = ffi.C.readdir(d)

		if e == nil then break end
		local n = ffi.string(e.d_name)

		if n ~= "." and n ~= ".." then out[#out + 1] = n end
	end
	ffi.C.closedir(d)
	return out
end

-- —— DRM master 判定：谁真的在屏幕上 ——
-- socket 通 ≠ 在前台。被 drm_yield 让位、或者干脆忘了收的进程照样 ping 得通，
-- 于是 keybd 把遥控全派给它，屏幕上那个 app 一点反应都没有
-- （2026-12-07 现场：遗留 native-reader PID 11166 不在屏上，RIGHT/LEFT 全进它，
--  桌面文件浏览器不动，日志里还全是 "-> next ok"）。
-- 权威判据是内核 debugfs 的 clients 表（CONFIG_DRM_DEBUGFS_CLIENTS）：
--     command tgid dev master a uid magic name id
--     luajit 12196   0   y    y     0 ...        ← master=y 才是出图的那个
-- 返回 { [tgid] = command }；debugfs 没挂 / 没这个文件返回 nil（调用方退回老逻辑）。
local DRI = "/sys/kernel/debug/dri"

function M.drm_masters()
	local set, seen = {}, false

	for _, d in ipairs(listdir(DRI)) do
		if d:match("^%d+$") then
			local s = readfile(DRI .. "/" .. d .. "/clients")

			if s then
				seen = true
				for line in s:gmatch("[^\n]+") do
					-- 表头那一行的第二列是 "tgid" 不是数字，%d+ 天然把它筛掉
					local _, tgid, _, master = line:match("^%s*(%S+)%s+(%d+)%s+(%d+)%s+(%a)")

					if tgid and master == "y" then set[tonumber(tgid)] = true end
				end
			end
		end
	end
	if not seen then return nil end
	return set
end

-- cmdline 命中 pat 的进程里，有没有正在当 DRM master 的。
-- 返回 true / false；debugfs 读不到时返回 nil（= 判不了，别因此把 app 判死）。
function M.is_master(pat)
	local set = M.drm_masters()

	if not set then return nil end
	pat = pat:gsub("%[([^%]]*)%]", "%1")

	local hit = false

	each(function(pid)
		if set[pid] then
			local c = readfile("/proc/" .. pid .. "/cmdline")

			if c and c:find(pat, 1, true) then hit = true; return true end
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

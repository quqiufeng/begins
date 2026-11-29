-- 盒上 lite 记忆只读 dump：原地 mmap 打开 mem.bin，不扰 serve 进程
--
--   luajit /root/memdump.lua                       # 默认 /root/.local/share/lite-serve，跳过 msg/turn 正文
--   luajit /root/memdump.lua <dir>                 # 指定记忆目录
--   luajit /root/memdump.lua <dir> <关键字>         # key/value 里含关键字的才出
--   luajit /root/memdump.lua <dir> '' -a           # -a 连 /msg/ /turn/ 原文一起出
--
-- 盒上跑法：/opt/reader/bin/luajit（不在 PATH）；liblite_cache.so 由 ffi.libfind 找。
-- 只做 search_prefix，不 set/del/sync，所以对正在跑的 lite serve 无影响。

local LITE_LUA = os.getenv("LITE_LUA") or "/root/.local/share/lite/lua"
package.path = LITE_LUA .. "/?.lua;" .. LITE_LUA .. "/?/init.lua;" .. package.path

local cache = require("ffi.cache")

local dir = arg[1]
if dir == nil or dir == "" then dir = "/root/.local/share/lite-serve" end
local pat = arg[2]
if pat == "" then pat = nil end

local all = false
for i = 1, #arg do
    if arg[i] == "-a" or arg[i] == "--all" then all = true end
end

local h = cache.open(dir, 100 * 1024 * 1024)
if not h then
    io.stderr:write("cache_open failed: " .. dir .. "\n")
    os.exit(1)
end

print(string.format("dir=%s count=%d used=%d", dir, cache.count(h), cache.memory_used(h)))

local rows = cache.search_prefix(h, "/", { max_results = 5000 })
local hits, skipped = 0, 0
for _, e in ipairs(rows) do
    local k = tostring(e.key or e[1])
    local v = tostring(e.value or e[2])
    if all or not (k:match("/msg/") or k:match("/turn/")) then
        if (not pat) or k:find(pat, 1, true) or v:find(pat, 1, true) then
            hits = hits + 1
            print("KEY " .. k)
            print("  " .. v)
        end
    else
        skipped = skipped + 1
    end
end

if skipped > 0 then
    print(string.format("(-- skipped %d msg/turn rows, -a to show)", skipped))
end
print(string.format("(-- %d hit(s))", hits))

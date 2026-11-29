-- 往盒上 lite 的**共享告示板**（memdb）追加事实条目：走 core.memdb.append 官方入口
--
--   lite-lua /tmp/mempush.lua facts.json         # facts.json 是 [{"k":key,"v":text,"tags":[..]}, ...]
--   ORIGIN=my-agent lite-lua /tmp/mempush.lua facts.json
--
-- 为什么写这个而不是写 mem.bin：mem.bin 是 liblite_cache 的单写者 KV，正被 lite serve 独占，
-- 外部进程写进去它的内存索引也看不见（要重启才加载）。memdb 的 mem.shared.jsonl 是
-- append-only 的行式文件，lite 每次 recall 都会扫它（本地结果之后最多取 3 条），
-- 所以外部写进去立刻生效、不用重启、不用抢锁。
--
-- 盒上跑法：**必须用 /root/.local/share/lite/tools/lite-lua**，不能用 /opt/reader/bin/luajit
-- （后者没有 cjson，core.memdb 第 21 行就 require 不到）。
-- origin 建议别用本机默认名（armbian-root 之类），标明是外部注入的，读的人一眼能分辨可信度。

local LITE_LUA = os.getenv("LITE_LUA") or "/root/.local/share/lite/lua"
package.path = LITE_LUA .. "/?.lua;" .. LITE_LUA .. "/?/init.lua;" .. package.path

local Memdb = require("core.memdb")
local cjson = require("cjson")

local path = arg[1] or "/tmp/facts.json"
local f = assert(io.open(path, "r"))
local raw = f:read("*a")
f:close()

local items = cjson.decode(raw)
if type(items) ~= "table" or type(items[1]) ~= "table" then
    io.stderr:write("facts.json 必须是数组：[{\"k\":...,\"v\":...,\"tags\":[...]}, ...]\n")
    os.exit(2)
end

local origin = os.getenv("ORIGIN") or "external"
local cwd = os.getenv("CWD_TAG") or "/root"

print("file=" .. Memdb.file() .. " origin=" .. origin)
local ok, bad = 0, 0
for _, it in ipairs(items) do
    local rec, err = Memdb.append({
        key = it.k, text = it.v, tags = it.tags,
        cwd = cwd, origin = origin,
    })
    if rec then
        ok = ok + 1
        print("ok   " .. tostring(it.k))
    else
        bad = bad + 1
        print("FAIL " .. tostring(it.k) .. " : " .. tostring(err))
    end
end
print(string.format("done: %d ok, %d failed", ok, bad))

-- player.lua — 播放引擎的 LuaJIT FFI 封装（libplayer.so 的唯一 Lua 入口面）
--
-- 引擎（v4l2hevc.c 那套解码+DRM/GL 上屏+音频+字幕）编成 libplayer.so，
-- 这个文件把它包成 Lua 的模块 + 命令行：
--
--   local player = require "player"
--   player.play{ src = "/tmp/x.265", ss = 20, dur = 60 }
--   while player.state() == "running" do
--       print(player.status().pos_ms)   -- JSON 解析见 player.status()
--       player.wait(200)
--   end
--
-- 命令行（盒子 /opt/player/）：
--   luajit /opt/player/lua/player.lua play <src> [ss] [dur] [KEY=VAL ...]
--   luajit /opt/player/lua/player.lua status | wait N | stop | ctl <cmd> | mode [req]
--
-- 约定（跟 libpctl.so 那层一致）：
--   * 单例：一个进程一个引擎。跑着的时候再 play() 返回 nil, "busy"。
--   * 字符串返回（pl_ctl/pl_last_error）是库内静态缓冲，这里立刻 ffi.string 拷走。
--   * 配置全部进环境变量：结构体里没有的开关用 extras 表透传
--     （CAPBLACK=1、HOLDREC=6、AVDEC=… 都能塞）。

local ffi = require("ffi")

ffi.cdef [[
enum { PL_IDLE = 0, PL_RUNNING = 1, PL_DONE = 2, PL_ERROR = 3 };

typedef struct {
    const char *src;
    const char *spawn;
    const char *audio_spawn;
    const char *codec;
    const char *render;
    const char *extras;
    double ss;
    double dur;
    int    volume;
    int    frames;
    int    verbose;
} pl_cfg;

int   pl_abi_version(void);
int   pl_play(const pl_cfg *cfg, char *err, int errlen);
int   pl_wait(int timeout_ms);
int   pl_state(void);
const char *pl_state_name(int st);
int   pl_stop(int only_request);
const char *pl_ctl(const char *cmd);
const char *pl_last_error(void);
int   pl_query_mode(const char *req, char *out, int outlen);
]]

-- 库位置：PLAYER_LIB > 本文件同目录 > 盒子默认 /opt/player/
local function find_lib()
    local env = os.getenv("PLAYER_LIB")
    if env and #env > 0 then return env end

    local here = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
    local dir = here:match("^(.*)/[^/]*$") or "."
    local tries = {
        dir .. "/libplayer.so",
        dir .. "/../libplayer.so",
        dir .. "/../libplayer-aarch64.so",
        "/opt/player/libplayer.so",
    }
    for _, p in ipairs(tries) do
        local f = io.open(p, "rb")
        if f then f:close() return p end
    end
    return "/opt/player/libplayer.so"
end

local libpath = find_lib()
local ok, lib = pcall(ffi.load, libpath)
if not ok then
    error(("player: 载不到 %s（%s）"):format(libpath, tostring(lib)), 2)
end

-- ABI 版本：头改了没重编会当场报错，而不是踩内存
local ABI = 1
local ver = tonumber(lib.pl_abi_version())
if ver ~= ABI then
    error(("player: ABI 不匹配（库 %s，封装 %d）—— 重编 libplayer.so"):format(tostring(ver), ABI), 2)
end

local M = { lib = lib, path = libpath, ABI = ABI }

local cfg = ffi.new("pl_cfg")
local errbuf = ffi.new("char[256]")
local geobuf = ffi.new("char[64]")

-- 小 JSON：只覆盖引擎 ctl/status 的应答（"k":v 平坦对象，值为数字/字符串/true/false）
local function decode(s)
    if not s or #s == 0 then return nil end
    local t = {}
    for k, v in s:gmatch('"([%w_]+)"%s*:%s*([^,}]+)') do
        v = v:gsub("%s+$", "")
        if v == "true" then v = true
        elseif v == "false" then v = false
        elseif tonumber(v) then v = tonumber(v)
        else v = v:gsub('^"', ""):gsub('"$', "") end
        t[k] = v
    end
    return t
end
M.decode = decode

local function extras_str(x)
    if x == nil then return nil end
    if type(x) == "string" then return x end
    local out = {}
    for k, v in pairs(x) do
        out[#out + 1] = ("%s=%s"):format(k, tostring(v))
    end
    table.sort(out)                     -- 顺序稳定，日志可比
    return table.concat(out, "\n")
end

--- 起播（非阻塞）。o = {src=, spawn=, audio_spawn=, codec=, render=, ss=,
--- dur=, volume=, frames=, verbose=, extras={K=V}|"K=V\nK=V"}
--- 返回 true；失败返回 nil, err。
function M.play(o)
    assert(type(o) == "table" and o.src, "player.play: 需要 {src=...}")
    cfg.src         = o.src
    cfg.spawn       = o.spawn
    cfg.audio_spawn = o.audio_spawn
    cfg.codec       = o.codec
    cfg.render      = o.render
    cfg.extras      = extras_str(o.extras)
    cfg.ss          = o.ss or 0
    cfg.dur         = o.dur or 0
    cfg.volume      = o.volume or -1
    cfg.frames      = o.frames or 0
    cfg.verbose     = o.verbose or 0

    local r = tonumber(lib.pl_play(cfg, errbuf, 256))
    if r ~= 0 then
        local err = ffi.string(errbuf)
        return nil, (#err > 0 and err or ("pl_play=" .. r)), r
    end
    return true
end

--- 等引擎：ms<0 = 一直等。返回 true = 已结束。
function M.wait(ms) return tonumber(lib.pl_wait(ms or 0)) == 1 end

--- "idle"/"running"/"done"/"error"
function M.state() return ffi.string(lib.pl_state_name(lib.pl_state())) end

--- 收工：only_request=true 只请求不等待。返回 true = 已停。
function M.stop(only_request)
    return tonumber(lib.pl_stop(only_request and 1 or 0)) == 1
end

--- 控制面：status/pos/pause/resume/toggle/mute/vol/sostop/seek/seekto/quit/keys
--- 返回解析后的表（失败 nil）。原始 JSON 在 M.ctl_raw。
function M.ctl(cmd)
    local s = lib.pl_ctl(cmd)
    if s == nil then return nil end
    local txt = ffi.string(s)
    M.ctl_raw = txt
    return decode(txt)
end

--- 便捷：位置（毫秒）/ 已解帧数
function M.pos_ms() local t = M.ctl("status") return t and t.pos_ms end
function M.au()     local t = M.ctl("status") return t and t.au end

function M.last_error()
    local s = lib.pl_last_error()
    return s ~= nil and ffi.string(s) or ""
end

--- 屏幕几何（等于 `player -M`）：返回 "WxH@R"，失败 nil
function M.mode(req)
    if tonumber(lib.pl_query_mode(req, geobuf, 64)) ~= 0 then return nil end
    return ffi.string(geobuf)
end

return M

-- player-cli.lua — 命令行形态（调试/验收用，盒子上直接 luajit 跑）
--
--   luajit player-cli.lua play <src> [ss] [dur] [KEY=VAL ...]
--   luajit player-cli.lua status | pos | wait <ms> | stop
--   luajit player-cli.lua ctl <命令...>        # 任意 pctl 命令，回 JSON
--   luajit player-cli.lua mode [req]           # = `player -M`
--
-- play 之后默认等引擎收工再退出（-d 不等待 = 后台形态）。

local P = require("player")

local a = { ... }
local cmd = a[1] or "status"

local function usage()
    io.stderr:write([[
用法:
  play <src> [ss] [dur] [KEY=VAL ...] [-d]
  status | pos | wait <ms> | stop | ctl <命令...> | mode [req]
]])
    os.exit(2)
end

if cmd == "play" then
    local src, ss, dur = a[2], tonumber(a[3]), tonumber(a[4])
    if not src then usage() end
    local extras, detach = {}, false
    for i = 5, #a do
        if a[i] == "-d" then detach = true
        elseif a[i]:match("^[%w_]+=") then extras[a[i]:match("^([%w_]+)=")] = a[i]:match("=(.*)$")
        end
    end
    local ok, err = P.play{ src = src, ss = ss or 0, dur = dur or 0, extras = extras }
    if not ok then io.stderr:write("play 失败: " .. tostring(err) .. "\n") os.exit(1) end
    if detach then
        print(({ P.ctl("status") })[1] and P.ctl_raw or "running")
        os.exit(0)
    end
    -- 跟随直到引擎收工：每 200ms 打一行状态，方便看卡在哪
    local t0 = os.time()
    while P.state() == "running" do
        if P.wait(200) then break end
        local st = P.ctl("status")
        if st then
            io.write(("  %5.1fs  pos=%s au=%s audio=%s vol=%s\n"):format(
                os.time() - t0, tostring(st.pos_ms), tostring(st.au),
                tostring(st.audio), tostring(st.vol)))
            io.flush()
        end
    end
    print("state=" .. P.state() .. " err=" .. P.last_error())
elseif cmd == "status" or cmd == "pos" then
    local t = P.ctl(cmd == "pos" and "pos" or "status")
    print(t and P.ctl_raw or "no engine (idle)")
elseif cmd == "wait" then
    print("done=" .. tostring(P.wait(tonumber(a[2]) or -1)))
elseif cmd == "stop" then
    print("stopped=" .. tostring(P.stop(false)))
elseif cmd == "ctl" then
    local line = table.concat(a, " ", 2)
    local t = P.ctl(line)
    print(t and P.ctl_raw or "no reply")
elseif cmd == "mode" then
    print(P.mode(a[2]) or "query failed")
else
    usage()
end

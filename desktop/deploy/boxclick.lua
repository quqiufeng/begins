#!/usr/bin/env luajit
-- boxclick.lua —— 盒上点击 + 截图的唯一可用通路
--
-- 背景（反复踩过的坑，别再重试）：
--   1. 绝对态 uinput 设备（lite-vmouse）发 BTN_LEFT：指针会动，但应用收不到点击。
--   2. 相对态 uinput 设备（自建 EV_REL + BTN_LEFT）：sway 里连 get_inputs 都不出现，
--      配合 `swaymsg seat seat0 cursor set X Y` 只有指针移动，点击无效。
--   3. 唯一有效：常驻进程 /opt/desktop/bin/vmoused.lua（systemd: vmoused.service），
--      监听 /tmp/vmouse.cmd，每行一条指令：move/click/dclick/right/wheel X Y。
--      它用自己的绝对设备先 move 再 press，微信、阅读器、桌面都认。
--   4. 坐标是 2560x1440 真实像素，1:1，不乘缩放。
--      截图预览常被缩到 1280x720 看，从图里量的坐标要 ×2 —— 用 --half 让它自己算。
--   5. vmoused 是事件驱动（inotify + poll 1s 兜底），指令落盘后要等它跑完再截图，本脚本会轮询等。
--
-- 用法：
--   boxclick.lua click X Y [--half]        单击（默认真实像素；--half 表示预览图坐标）
--   boxclick.lua dclick X Y [--half]       双击
--   boxclick.lua right X Y [--half]        右键
--   boxclick.lua move X Y [--half]         只移动指针
--   boxclick.lua wheel X Y N [--half]      N>0 向下滚，N<0 向上滚
--   boxclick.lua raw 'click 180 1395'      原样透传一行给 vmoused（type/enter 等）
--   boxclick.lua shot OUT.png [--crop x:y:w:h] [--zoom N]
--                                          抓屏；--crop 用真实像素，--zoom 放大倍数
--   boxclick.lua status                    vmoused 是否在跑、指令队列是否残留
--   boxclick.lua hide                      折叠/展开「Hide pinned chats」（实测坐标）
--
-- 通用选项：--wait SECS  最多等 vmoused 多久（默认 6，实际跑完就返回）

local VM_CMD   = "/tmp/vmouse.cmd"
local PLANE    = "/tmp/plane.raw"
local GRAB     = "/opt/desktop/bin/grabplane-aarch64"
local FFMPEG   = "/usr/bin/ffmpeg"
local W, H     = tonumber(os.getenv("BOX_W") or 2560), tonumber(os.getenv("BOX_H") or 1440)

local function die(msg)
  io.stderr:write("boxclick: " .. msg .. "\n")
  os.exit(1)
end

local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1")
  local out = p:read("*a") or ""
  p:close()
  return out
end

-- 追加一行指令给 vmoused，然后等它把队列吃干净
local function send(line, max_wait)
  max_wait = max_wait or 6
  local f = assert(io.open(VM_CMD, "a"), "打不开 " .. VM_CMD .. "（vmoused 没启动？）")
  f:write(line .. "\n")
  f:close()

  local t0, stable = os.time(), 0
  local deadline = t0 + max_wait
  while os.time() <= deadline do
    os.execute("sleep 0.1")
    local g = io.open(VM_CMD, "r")
    local left = g and g:read("*a") or ""
    if g then g:close() end
    if #left == 0 then
      stable = stable + 1
      if stable >= 3 then return true end      -- 连续 3 轮空 = 已执行完
    else
      stable = 0
    end
  end
  return false                                  -- 超时，但指令已入队
end

local function parse_tail(argv, i)
  local opt = { half = false, wait = 6 }
  while argv[i] do
    local a = argv[i]
    if a == "--half" then opt.half = true
    elseif a == "--wait" then i = i + 1; opt.wait = tonumber(argv[i]) or 6
    else die("未知参数 " .. a) end
    i = i + 1
  end
  return opt
end

local function coord(x, y, opt)
  if opt.half then
    return math.floor(tonumber(x) * W / 1280 + 0.5), math.floor(tonumber(y) * H / 720 + 0.5)
  end
  return tonumber(x), tonumber(y)
end

local function cmd_move(kind, argv)
  local x, y = argv[2], argv[3]
  if not (x and y) then die(kind .. " 需要 X Y") end
  local opt = parse_tail(argv, 4)
  local rx, ry = coord(x, y, opt)
  if not (rx and ry) then die("坐标不是数字: " .. tostring(x) .. "," .. tostring(y)) end
  local ok = send(string.format("%s %d %d", kind, rx, ry), opt.wait)
  print(string.format("%s %d %d%s", kind, rx, ry, ok and "" or "  (等待超时，指令已入队)"))
end

local function cmd_wheel(argv)
  local x, y, n = argv[2], argv[3], argv[4]
  if not (x and y and n) then die("wheel 需要 X Y N") end
  local opt = parse_tail(argv, 5)
  local rx, ry = coord(x, y, opt)
  local ok = send(string.format("wheel %d %d %d", rx, ry, tonumber(n)), opt.wait)
  print(string.format("wheel %d %d %d%s", rx, ry, n, ok and "" or "  (等待超时)"))
end

local function cmd_shot(argv)
  local out = argv[2] or "/tmp/boxclick.png"
  local crop, zoom = nil, nil
  local i = 3
  while argv[i] do
    if argv[i] == "--crop" then i = i + 1; crop = argv[i]
    elseif argv[i] == "--zoom" then i = i + 1; zoom = tonumber(argv[i])
    else die("未知参数 " .. argv[i]) end
    i = i + 1
  end

  -- grabplane 只吃默认参数，固定写 /tmp/plane.raw
  local r = sh(GRAB)
  local raw = io.open(PLANE, "rb")
  if not raw then die("抓屏失败：" .. r) end
  raw:close()

  local vf = {}
  if crop then
    -- 对外用直观的 x:y:w:h，ffmpeg 要 w:h:x:y，这里转
    local a, b, c, d = crop:match("^(%-?%d+):(%-?%d+):(%-?%d+):(%-?%d+)$")
    if not a then die("--crop 要 x:y:w:h 四个整数，收到 " .. crop) end
    vf[#vf + 1] = string.format("crop=%s:%s:%s:%s", c, d, a, b)
  end
  if zoom and zoom > 1 then vf[#vf + 1] = string.format("scale=iw*%g:ih*%g:flags=neighbor", zoom, zoom) end
  local filter = (#vf > 0) and (" -vf '" .. table.concat(vf, ",") .. "'") or ""

  local cmd = string.format(
    "%s -y -loglevel error -f rawvideo -pix_fmt bgr0 -s %dx%d -i %s -frames:v 1%s '%s'",
    FFMPEG, W, H, PLANE, filter, out)
  local o = sh(cmd)
  local f = io.open(out, "rb")
  if not f then die("出图失败：" .. o) end
  local sz = f:seek("end"); f:close()
  print(string.format("shot %s  %d bytes", out, sz))
end

local function cmd_status()
  print("vmoused: " .. (sh("systemctl is-active vmoused.service 2>/dev/null || echo inactive"):gsub("%s+$", "")))
  print("device : " .. (sh("grep -c 'B: KEY=' /proc/bus/input/devices >/dev/null; "
    .. "grep -A1 'Name=\"lite-vmouse\"' /proc/bus/input/devices | head -1"):gsub("%s+$", "")))
  local f = io.open(VM_CMD, "r")
  if f then
    local left = f:read("*a") or ""
    f:close()
    print(#left == 0 and "queue: 空" or ("queue: 有残留 " .. #left .. " 字节"))
  else
    print("queue: " .. VM_CMD .. " 不存在（vmoused 未启动？）")
  end
  print(string.format("screen: %dx%d  (预览 1280x720 → --half)", W, H))
end

local argv = {...}
local n = #argv
-- 允许 flag 把 argv[1] 吞掉的情况
if n >= 1 and argv[1]:sub(1, 2) == "--" then
  local tmp = {}
  for k = 2, n do tmp[#tmp + 1] = argv[k] end
  argv, n = tmp, n - 1
end
local sub = argv[1]
if not sub then
  print("用法: boxclick.lua click|dclick|right|move|wheel|raw|shot|status|hide ...")
  os.exit(2)
end

if sub == "click"  then cmd_move("click",  argv)
elseif sub == "dclick" then cmd_move("dclick", argv)
elseif sub == "right"  then cmd_move("right",  argv)
elseif sub == "move"   then cmd_move("move",   argv)
elseif sub == "wheel"  then cmd_wheel(argv)
elseif sub == "shot"   then cmd_shot(argv)
elseif sub == "status" then cmd_status()
elseif sub == "raw" then
  local line = table.concat(argv, " ", 2)
  if line == "" then die("raw 需要指令内容") end
  local ok = send(line, 6)
  print("raw " .. line .. (ok and "" or "  (等待超时)"))
elseif sub == "hide" then
  -- 微信左下角「Hide pinned chats」，实测真实坐标 (180, 1395)
  local ok = send("click 180 1395", 6)
  print("hide pinned chats @ 180,1395" .. (ok and "" or "  (等待超时)"))
else
  die("未知子命令 " .. sub)
end

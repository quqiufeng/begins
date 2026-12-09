# 新增一个 app：从冷启动到进系统（五层接入口）

> 这份**从 `x98h-AGENTS.md` 拆出来**（原件 §16，2026-12-08）。原因：lite 每轮注入项目说明有上限
> `LITE_INSTRUCTIONS_CHARS=20000`（`lite-serve.service.d/10-instructions.conf`），塞在 26KB 文件
> 末尾会被**静默切掉**——agent 读不到就等于「不会自己创建 app」。
> **要用就 `read /root/AGENTS-newapp.md` 读全全文，别只 grep 关键词。**

「加个 app」在这台机器上**不是**写个二进制塞进 `/opt` 就完事。开机后它要能被三拨人叫醒：
遥控（keybd）、桌面书架（desktop）、HTTP/手机（openresty → bridge）。三层都登记了，才算**进了系统**。
少登记一层不会报错，只会表现为「点了没反应」或 `/api/<名字>` 404。

先把形态定下来，再决定要接哪几层：

| 形态 | 例子 | 要不要 DRM | 要接的层 |
|---|---|---|---|
| 直出全屏 app | 音乐(mpv) 浏览器(cage) 播放器(readonly) | **要**，独占主平面 | 桌面格子 + keybd app + 自己的 socket |
| 游戏（直出 + 帧循环） | tetris、game | **要**，独占主平面 | 同上 + `M.inproc`/`M.repeatable` + 无头自检 |
| 常驻后台服务 | keybd、display-adapt、usb-audio-guard | 不要 | systemd unit（+ 可选 socket） |
| 纯 HTTP 后端 | 只暴露别人的 socket | 不要 | `bridge.lua` 加一行 `def()` |

**铁律提醒**：只有一条主平面。直出 app 起来前桌面必须先 `app.yield`（`launcher.lua:run()` 已经做了），
自己退出时放掉 DRM，桌面 `Restart=always` 会回来。别让 app 自己去抢 DRM master。

### 1 第一层：keybd（遥控键 → 动作）

一个 app 想收遥控，**只需两个文件**，`keybd.lua` 重启不用改（`load_apps()` 扫目录）。
仓库目录是 `keybord/`（拼写如此，别改成 keyboard），盒上是 `/opt/keybord`：`keybord/apps/*.lua` → `/opt/keybord/apps/`。

`/opt/keybord/apps/<name>.lua` —— 契约（`keybd.lua:10`）：

```lua
local M = { name = "photo", desc = "相册（/tmp/photo.sock）", order = 30 }
--  order 决定前台判定优先级（大的先判）；和别人的 socket 互斥时靠 detect 判活
M.map = { RIGHT = "next", LEFT = "prev", OK = "open", BACK = "quit" }  -- 键名 → 动作名
function M.detect(env)                -- 探活，返回 bool, 说明
    local ok, r = env.sock.req("/tmp/photo.sock", '{"cmd":"ping"}', 300, true)
    return ok and r ~= nil, ok and "sock ok" or "no reply"
end
function M.run(action, key, env) ... end           -- 动作名 → 真正发给 app
function M.repeatable(a) return a == "next" end    -- 长按连发白名单
function M.state(env) ... end                      -- 可选，给 (env,agent) 问「在放什么」
return M
```

`/opt/keybord/keys/<name>.lua` —— 键码**唯一真源**（第二步的写死键码表，`keys/base.lua` 头注释有格式）。
它只写数据，**不写执行逻辑**；键名要在 `keynames.lua` 里能查到：

```lua
local ROOT = os.getenv("KEYBD_ROOT") or "/opt/keybord"
return dofile(ROOT .. "/keys/base.lua").define("photo", {
    { "OK", 28, nil, "open" },          -- 键名, evdev 码, 修饰键, 动作
}, { order = 30 })
```

**新增 `apps/<name>.lua` 必须重载 keybd**：`apps` 表只在进程启动（或 `ctl reload`）时扫一次，
文件丢进去不重载 = 表里没它 → 前台判定落到 desktop，按键全变 `nav.*`，而 desktop 在别的 app 独占
屏幕时回 `busy: 外部 app 正在独占屏幕`。现象是**遥控按了完全没反应**，日志长这样：

```
press RIGHT code=106 focus=desktop[dir home: ...] -> nav.right FAILED exec act.lua
```

结论别怀疑遥控器，先 `python3 dsock.py /tmp/keybd.sock '{"cmd":"reload"}'`（或 `systemctl restart keybd`），
再看 `{"cmd":"apps"}` 里 `focus` 是不是目标 app。

改了立刻生效：`systemctl restart keybd`，或 `luajit /opt/keybord/act.lua --apps` 看加载结果。
**加载失败不报错到屏幕**，只写 `/tmp/keybd.log`（`app load FAILED` / `固定脚本载入失败`）——先看这个日志，
别怀疑遥控器。验证：`curl -s -X POST localhost:8080/api/keybd/key -d '{"name":"OK"}'`。

**游戏类 app 要写 `M.inproc = true`**：盒上 `DISPATCH=exec`，每键 fork 一条 `luajit act.lua`。
按键密的时候两条 fork 撞在一起、`act.lua` 请求超时 → **丢键**（实测左移三下只走两格，
日志 `LEFT~ ... FAILED exec act.lua`）。`M.inproc = true` 让这个 app 走 keybd 同进程直调
`M.run`，socket 超时也用 app 自己那份（1200ms）。另外按住连发要靠 `M.repeatable(action)`
放行 `left/right/down`——keybd 默认丢弃 `val=2` 重复事件，不放行就是“按住只走一步”。

### 1.5 手柄（两条路，同一时刻只能用一条）

手柄**不用写第三份键码表**：`keybord/pad.lua` 已经把 jstk 事件翻成 `M.map` 里的键名，
所以 §1 的 `M.map = { LEFT=..., OK="open", BACK="quit" }` **天然就收手柄**：

| 手柄 | 翻成 |
|---|---|
| 十字键/左摇杆 HAT | `LEFT` `RIGHT` `UP` `DOWN` |
| `BTN_SOUTH`（A/✕） | `OK` |
| `BTN_EAST`（B/○） | `BACK` |
| 左右摇杆非 HAT | 死区 8000 / 回落 3000 滞回，只在跨门槛时出一次 `val=1` |

- 全系统开关：`PAD=0` 让 keybd 彻底不吃手柄；`ctl_state` 里 `pad/padgrab/pads` 三个字段看现状。
- **游戏想自己读摇杆/扳机/热插拔**（SDL 原生，比动作名灵活）：走 `desktop/util/sdlpad.lua`
  （`open/rescan/held/close/count/name`）。它 `open()` 时会先往 keybd 发
  `{"cmd":"pad","on":false}` 把设备**要过来**，`close()` 再 `on:true` 还回去——
  不还回去就是「桌面遥控全哑」，而且不报错。样板见 `desktop/sample/game.lua` 的 `pad_pump()`。
- 同一时刻**只能一方 grab**：keybd 抓着，SDL 那边 `open()` 拿不到设备；反之 keybd 收到 `nav.*` 也是空的。

### 2 第二层：桌面格子（书架里那一格）

格子现在是**注册表**（`desktop/core/appreg.lua`），不再是一份必须改框架文件的硬编码列表。
框架（appreg + fs + main）**不认识任何一个具体 app**，谁都能往里注册：

```lua
local appreg = require("core.appreg")   -- 或者用 cfg.appreg（config.lua:408 已经导出）

appreg.register({
    name = "相册", kind = "photo", meta = "看图",
    app = true,                          -- 直出 app：桌面先 yield，退出后自己 resume
    keep_kbd = true,                     -- 只有 lite 这种「自己不抓 evdev」的才需要
    icon = "image",                      -- 见下面「图标」两条
    cmd = env("DESKTOP_PHOTO_CMD", "/opt/photo/photo.sh"),
})
```

三条字段规矩：

- **字段整份流到条目上**（`core/fs.lua:app_items` 不再逐字段白名单）。以前加 `bg`/`keep_kbd`
  忘了在 fs 里搬一行就静默失效，现在新字段零改动生效。
- 只切目录、不起进程的入口用 `goto = <路径>`（`本机`/`NAS` 就是），不要给 `cmd`；排最后用 `last = true`。
- **图标**：`icon` 可以是 `assets/icons/<键>.png` 的**键名**（`"game"`），也可以是**绝对路径**
  （`/opt/photo/icon.png`，`ui/icons.lua:path()` 认 `/` 和 `.png`）。都不给就退到 `kind` 同名键，
  再没有就是文字徽章。新造 `kind` 才需要补图。

**从外面注册、不碰框架文件**（三步验功能时最省事）：

```sh
# config.lua:419 —— 一个 lua 文件，里面用传进来的 appreg 注册
DESKTOP_APPS_FILE=/root/my_apps.lua systemctl restart desktop
# 文件里：local function reg(appreg) appreg.register{...} end; return reg   -- 或直接 pcall(chunk, appreg)
```

写坏了只记 `cfg.apps_file_err`，**不拖死桌面**（其它格子照常出）。

**运行时收起/放出**（`appreg.hide/show/toggle`，隐藏态按名字记、落 `~/.config/desktop/apps.hidden`，
重启仍保持）：

```sh
# 注意 tools/desktopq.py 只在仓库里（没进 MANIFEST、盒上没有），要先 scp 过去，
# 它连的是**本机** /tmp/desktop-automation.sock —— 盒上就跑盒上，别在开发机跑。
python3 desktopq.py apps                     # 可见= / 全部=(名字, visible, icon)
python3 desktopq.py toggle hide 音乐          # 语法是 toggle <hide|show|toggle> <名字>
curl -s -X POST localhost:8080/api/desktop -d '{"cmd":"click","id":"app.hide.音乐"}'
```

自动化口的名字：call `app.apps` / `app.hide` / `app.show` / `app.toggle`（参数 `{"name":"音乐"}`），
click `app.hide.<名字>`。名字没注册过会**明确报错**，不会静默成功。
（`main.lua:342` 用 `APPS_VERB` 白名单匹配动词——别写成 `id:match("^app%.(hide|show)%.(.+)$")`，
Lua pattern 没有 `|` 交替，那条永远不匹配。）

改完 `systemctl restart desktop`，然后 `POST /api/desktop {"cmd":"list"}` 看 `select.相册` 在不在。

### 3 第三层：自己的 IPC 口

协议全机统一：**unix socket，一行 JSON 进，一行 JSON 出**（`text`/`line` 关，不许带换行）。
照着 `desktop/core/peer.lua` 抄：listen → accept → 读一行 → 派发 → 回一行。落 `/tmp/<name>-automation.sock`。

必须实现的最小命令集：`ping`（探活，**不许有副作用**）、`list`（动作清单）、`state`（现状）、
`click`/`key`/`call` 按需要。`ping` 要便宜——keybd 每次前台判定都打它，`focus_ttl` 默认 800ms。

socket 路径**留一个 env 覆盖口**（`os.getenv("TETRIS_SOCK") or "/tmp/tetris-automation.sock"`），
不然同机跑两份就互相踩。

### 4 第四层：HTTP 面（`/api/<name>` 自动出现）

`remote/lua/bridge.lua` 里加一段，**只登记不写业务**：

```lua
def("photo", {
    sock = "/tmp/photo-automation.sock",
    env  = "PHOTO_SOCK",                 -- 可选：覆盖 sock 的同名 env
    proto = "line",
    desc = "相册：list/state/click/call",
    cmds = { "list", "state", "click", "call" },
    caps = { click = { "^nav%.[a-z]+$", "^select%." } },   -- 进程内第二道闸
})
```

- 放 `def()` 就是「只登记一次」；`M.register()` 是重登记（热替换/测试用）。
- 加完 `/api/photo`、`/api/photo/click`、`/api/backends` 三处**同时**出现，`api.lua` 不用动。
- 全局禁发集合在 `bridge.lua:78`（`POWER/SLEEP/QUIT/EXIT/RESET` + `app.quit/shutdown/reboot`），
  要放开写 `/opt/remote/conf/bridge.policy`：`allow_keys = POWER`，然后 **`reload openresty`**（不是 restart）。
- 真正的权限裁决在 app 自己那边（`desktop/core/automation.lua:52` 的 `handlers.caps`），bridge 的 `caps` 只是提前挡。

验证链：`curl -s localhost:8080/api/backends` → 看 `photo.online`；再 `POST /api/photo {"cmd":"ping"}`；
404 说明没登记，502/`backend_error` 说明 socket 不在或协议不对。

### 5 第五层：部署（否则重启就没）

| 要落的东西 | 加在哪 |
|---|---|
| `/opt/**` 小文件、lua 树 | `tools/deploy-opt.sh` 的 `MANIFEST`（每行 `本地 远端 权限`，空白分隔三列），推前 scp 成 `.new` 再 mv |
| 交叉编译产物（.so/二进制） | 同上，但走 `ensure_*` 现场编（照 `grabplane`/`libplayer` 的写法），**别手工 scp** |
| systemd unit | `desktop/deploy/<x>.service` + `MANIFEST` 加一行到 `/etc/systemd/system/`，再进 `ensure_units()` 的 enable 列表 |
| 离线装机包 | `~/x88Prox3/install.sh`（包目录＝脚本目录），整包会打到 NAS |

一个直出 app 通常是三行 MANIFEST（.lua 644 + .sh 755 + 图标）：

```
desktop/sample/photo.lua    /opt/photo/photo.lua   644
desktop/sample/photo.sh     /opt/photo/photo.sh    755
desktop/assets/icons/photo.png  /opt/desktop/assets/icons/photo.png  644
```

改 `MANIFEST` 后 `tools/deploy-opt.sh --check` 应 0 变更（仓库是唯一源头，盒上版本已回收）。
新增 unit 记得：`daemon-reload` + `enable`，`resident-heal.sh desktop keybd` 里有兜底列表的也要加。

### 6 一次完整验收（按顺序，别跳）

```sh
# 1 进程/服务在不在
ssh root@192.168.1.125 'systemctl status photo --no-pager | head -3'
# 2 socket 活不活（盒上没有 socat/nc，只认 lua）——直接借 keybd 的 sock.lua
ssh root@192.168.1.125 'luajit -e "package.path=\"/opt/keybord/?.lua;\"..package.path
  local ok,r,e=require(\"sock\").req(\"/tmp/photo-automation.sock\",\"{\\\"cmd\\\":\\\"ping\\\"}\",500,true)
  print(ok, r or e)"'
# 3 bridge 认没认
curl -s localhost:8080/api/backends | grep -o '"photo"[^}]*'
# 4 keybd 认没认 + 键能不能翻成动作
curl -s -X POST localhost:8080/api/keybd/apps
curl -s -X POST localhost:8080/api/keybd/key -d '{"name":"OK"}'
# 4b 注册表认没认（格子出没出、藏了没）—— desktopq.py 要 scp 到盒上，在盒上跑
python3 desktopq.py apps | grep photo
# 5 桌面格子点得开、屏被它占了
# 注意：select.<名字> 只是把光标移过去（main.lua:663），不会起进程！
# 要真拉起必须 open.<名字>（走 defer(open_current)）或点 nav.ok。
curl -s -X POST localhost:8080/api/desktop -d '{"cmd":"click","id":"open.相册"}'   # 应答里应有 "deferred":true
curl -s localhost:8080/api/desktop | grep -o '"screen":{[^}]*}'
# 6 退出后桌面真回来了（Restart=always）
sleep 2; curl -s localhost:8080/api/box | head -c 300
```

五步全过才算「放进系统里跑起来了」。只做 1-3 是「能跑」，4-6 才是「能被用」。

**游戏类再加两条**：①无头先跑通逻辑（`GAME_HEADLESS=1 GAME_SECS=20 luajit /opt/tetris/tetris.lua`
应打印终局 JSON 并 rc=0），②单帧出图（`GAME_ONCE=/tmp/x.png SDL_VIDEODRIVER=dummy` 然后看 PNG
整帧统计，别只看头部——见 §7 最后两行）。

### 7 常见「加了但没进系统」对照表

| 症状 | 原因 |
|---|---|
| 书架没这格 | `exists()` 门槛判假（路径不对/没推上去）；改了注册没 `restart desktop`；或者被 `apps.hidden` 藏了 → `python3 tools/desktopq.py apps` 看 `visible` |
| `DESKTOP_APPS_FILE` 里的格子全没出 | 文件本身有语法错 → `cfg.apps_file_err`（只记不崩，所以不报屏幕）；顶层要能接受 `(appreg)` 参数，别写死 `require("core.appreg")` 之外的依赖 |
| use hide/show 没反应 | 用的是老文本（`desktopq.py` 不在盒上就别硬调）；call 名是 `app.hide` 带参数 `name`，**不是** `app.hide.音乐` 那种 call 名——那条是 click 写法 |
| 格子点了黑屏一下回桌面 | 直出 app 自己 `exit` 了（缺 env、DRM 被占、`/dev/dri/card0` 权限），看 `cfg.launch_log`（`launcher.lua:229` 落的 rc 文件） |
| 遥控没反应，别的 app 正常 | `apps/<name>.lua` 的 `detect()` 恒假 → 前台判定跳过它；看 `/tmp/keybd.log` 的 `apps:` 那行。**刚加的 app 忘了 reload keybd 也是这个症状** |
| 摇杆推到底只动一格 / 一直抖 | 死区 8000 回落 3000 是滞回，正常只出一次边沿；要连续走就写 `M.repeatable("left")`，别指望摇杆自己连发 |
| 手柄在桌面正常、进游戏就全哑 | 游戏 `sdlpad.open()` 已把设备从 keybd 抢走（`ctl_state.padgrab=false` 就是抢走了）。要么游戏退出时 `close()` 还回去，要么游戏里自己处理 `held()` |
| `/api/<name>` 404 | `bridge.lua` 没 `def()`，或加了没 `reload openresty` |
| `/api/<name>` 502 | socket 名字对不上（`sock_path()` 支持 `%d` 模板，别写死 pid）、或回的不是一行 JSON |
| 手势/键能到但动作错 | `keys/<name>.lua` 的键码表覆盖了 `M.map`（keys 优先级更高），改 keys 不改 app |
| 重启后消失 | 没进 `MANIFEST` / 没 `enable` unit → 只在当前会话现推的那份 |
| 直出 app 起来了、进程在、`driver=KMSDRM`、CRTC 上也是它的 fb，但屏全黑 | ①主循环里没有 `SDL_PumpEvents()` → KMSDRM 的页翻永远不推进，画的那帧到不了扫描输出；②全屏用了 `FULLSCREEN_DESKTOP`（不 modeset）而桌面 yield 后没留下可用 CRTC 状态 → 必须 `real_mode=true`，且请求尺寸取 `SDL_GetCurrentDisplayMode(0)`；③**静态画面只 `draw()` 一次 / 只补两帧就停手**——前几帧的 present 可能落在还没接上扫描输出的窗口里，停手就永远停在空白帧。**主循环每帧都画**（`game.lua` 这么活下来的；静态页多画几个 quad 代价可忽略） |
| `connect 127.0.0.1:9222 失败` | 浏览器 app 没开或在退出中——CDP 口是 chromium 进程自己开的，**不是常驻服务**，没有浏览器就没有 9222 |
| `/json/list` 里净是 `browser_ui` | 遍历 target 漏了 `if t.type == "page"`（kiosk 下还有 Omnibox Popup 等 target），见 §9.1 |
| `@shot` 跑成功了但你要的文件没生成 | `cdp_do.lua` 第 3 位是**端口**、第 4 位才是输出文件；写成 `- @shot /tmp/x.png` 会静默落到 `/tmp/shot.png`，见 §9.2 |
| 开发机直连盒子 9222 连不上 | 它只 `listen 127.0.0.1`（故意）；远程走 `ssh -L 9222:127.0.0.1:9222`，别把它挂进 bridge |
| 抓图判"全黑"但其实有字 | 判据别只看 PNG 头部：`clear` 成黑底后顶部几十行本来全是 0。要整帧统计（`raw[::3]` 的 nonzero / distinct / max），文字色会作为 `max` 露出来 |

### 8 可抄的骨架（都在仓库 `desktop/sample/`，整链验收过）

| 抄它 | 什么时候 |
|---|---|
| `hello.lua`（盒上 `/opt/hello/hello.lua`） | **静态页**：一屏字/图，主循环每帧 `draw()`。改 `TEXT`/`draw()` 和 socket 名即可，别重写 SDL 初始化 |
| `tetris.lua`（盒上 `/opt/tetris/tetris.lua`，26KB） | **完整游戏**：`step(dt)` + `input(action)` 与渲染解耦、固定步长、`GAME_HEADLESS` 无头跑、`GAME_ONCE` 离屏出图、四层全齐 |
| `game.lua` | 最小游戏帧循环 + 手柄 `pad_pump()`（`sdlpad` 用法照这个抄） |

三个都自带离屏自检（`*_ONCE=/tmp/x.png SDL_VIDEODRIVER=dummy`），不需要屏也能验「我画出来了」。
俄罗斯方块的 keybd 转发层 `keybord/apps/tetris.lua` 是 `M.inproc + M.repeatable` 的现场样子。

### 9 浏览器的调试口：CDP（爬虫 / 自动化 / 回归测试的底座）

浏览器 app 是 `cage → chromium --kiosk`，启动行里已经带了
`--remote-debugging-port=9222`（`desktop/config.lua:394`，只 `listen 127.0.0.1`）。
有这个口，盒子上的浏览器就能被**程序**驱动：读页面、点按钮、抓截图、抓网络请求、跑爬虫、给网站做回归测试。

**别把它挂到 bridge / openresty 上**：CDP 等于「任意 JS 执行 + 读全部 cookie」，只留 127.0.0.1，远程走 ssh 隧道。

#### 9.1 三个端点，curl 就能看

```sh
curl -s 127.0.0.1:9222/json/version   # 版本 + 浏览器级 webSocketDebuggerUrl
curl -s 127.0.0.1:9222/json/list      # 所有 target（页面、iframe、browser_ui）
```

实测（盒上 chromium 156.0.8078.129，Protocol-Version 1.3）：

```json
{"Browser":"Chrome/156.0.8078.129","Protocol-Version":"1.3",
 "webSocketDebuggerUrl":"ws://127.0.0.1:9222/devtools/browser/dfd3..."}
```

`/json/list` 里**不只是页面**：kiosk 下还有 `"type": "browser_ui"`（`Omnibox Popup`
→ `chrome://omnibox-popup.top-chrome/`）。每页一条 `webSocketDebuggerUrl`
（`ws://127.0.0.1:9222/devtools/page/<32位id>`）。遍历 target 必须过滤：

```lua
if t.type == "page" and t.webSocketDebuggerUrl then ... end
```

少这个判断 → 拿到 browser_ui 那条，eval 全是空/报错，你会以为 CDP 坏了。

#### 9.2 现成执行器 `cdp_do.lua`（盒上就有，别重写）

`tools/cdp/cdp_do.lua` → 盒 `/opt/desktop/deploy/cdp_do.lua`（+ `cdplib.lua`），
`tools/deploy-opt.sh:98-99` 已在 MANIFEST。纯 LuaJIT FFI 零依赖（自己拼
`/json/list` 的 chunked HTTP、WS 握手、SHA1/base64、JSON）。

```sh
# ① 导航 + 取 JS 结果（awaitPromise=true，可以直接 await fetch）
luajit /opt/desktop/deploy/cdp_do.lua https://www.bing.com \
  "document.title+' | links='+document.links.length"
#   [load] readyState=complete  0.0s  https://www.bing.com
#   [js] 搜索 - Microsoft 必应 | links=42

# ② url 给 "-" = 不导航，在当前页执行（读现状 / 点按钮 / 填表单）
luajit /opt/desktop/deploy/cdp_do.lua - "document.querySelector('#login').click()"

# ③ 截图：参数位是 <url> <js|@shot> [port] [输出文件]
luajit /opt/desktop/deploy/cdp_do.lua - @shot 9222 /tmp/page.png    # 4.1MB @2560x1440
```

**坑（实测）**：写成 `- @shot /tmp/page.png` → 路径被当**端口**（`tonumber` 失败回落 9222，
所以「看起来成功了」），文件静默落到默认 `/tmp/shot.png`，你以为的路径没有东西。端口位不能省。

- 不给 js：打印 `title/href/readyState/视口/正文前 200 字`（`[info] {...JSON...}`）。
- 导航后轮询 `document.readyState == "complete"`（最多 30s）再 eval；`-` 只等 0.2s。
- 单次调用实测量级秒级（含 WS 握手）；长活儿拆成多次调用，别一条 eval 里死等。
- `@shot` 拿的是 `Page.captureScreenshot` 的 base64 → `base64 -d` 落盘（盒上没有 `xxd`）。
  这条比 `app.capture` 抓 framebuffer 稳：**浏览器独占屏时 `app.capture` 抓不到**，CDP 照抓。

#### 9.3 自己写脚本（爬虫/测试）：复用 `cdplib`

别再抄一遍 WS/JSON。`dofile("/opt/desktop/deploy/cdplib.lua")` 得到
`ws_open / http_get_json_list / jenc / jdec / jesc`。
**它加载时读全局 `arg[3]` 定端口**，所以先塞再 dofile（`navinject.lua` 头就是这么写的）：

```lua
arg = { [3] = "9222" }                        -- 端口
local lib = dofile(os.getenv("CDPLIB") or "/opt/desktop/deploy/cdplib.lua")
local _, body = lib.http_get_json_list()      -- body 是原始 JSON 字符串
local t = lib.jdec(body)[1]                  -- 第一个 target
local ws = assert(lib.ws_open(t.webSocketDebuggerUrl:match("/devtools/page/.*")))
ws.send_frame(lib.jenc({ id = 1, method = "Runtime.evaluate",
  params = { expression = "location.href", returnByValue = true } }))
-- 循环 ws.recv_frame()，挑 f.op == 1 且 msg.id == 1 的那条
```

常驻脚本骨架照 `tools/chrome3/navinject.lua`（→ `/opt/desktop/deploy/navinject.lua`，
浏览器启动时被拉起来，日志 `/tmp/navinject.log`）：每 2s `http_get_json_list()`
→ 每个 `type=="page"` 开一条 ws → `Page.addScriptToEvaluateOnNewDocument`
（之后每次导航自动注入）+ `Runtime.evaluate`（当前页立即生效）；target id 变了
（浏览器重启/新标签）就重连重注。单实例靠 `/run/navinject.pid`，
**别在启动命令里 `pkill -f navinject`**——那条命令行本身含 `navinject.lua`，会把自己连坐杀掉。

常用方法（`rpc(method, params)` 一行；`cdp_do.lua` 只包了前三个，其余自己起 ws）：

| 想干什么 | CDP 方法 |
|---|---|
| 打开网页 | `Page.navigate {url}` |
| 执行 JS / 拿返回值 | `Runtime.evaluate {expression, returnByValue=true, awaitPromise=true}` |
| 截视口 / 全页长图 | `Page.captureScreenshot {format="png"}` / 加 `captureBeyondViewport=true` |
| 抓请求（爬虫对账、看接口） | `Network.enable` 后收 `Network.requestWillBeSent`、`Network.responseReceived` |
| 看/写 cookie（登没登录） | `Network.getAllCookies` / `Network.setCookie` |
| 伪装 UA、语言（反反爬） | `Network.setUserAgentOverride` / `Emulation.setUserAgentOverride` |
| 测响应式/手机版 | `Emulation.setDeviceMetricsOverride` |
| 等元素出现 | 轮询 `Runtime.evaluate "!!document.querySelector(...)"`，或 `Page.enable` 后等 `Page.loadEventFired` |

#### 9.4 headless 第二份：爬虫别抢那唯一的 DRM 主平面

桌面浏览器是直出全屏 app——它起来桌面就得 yield。**爬虫/回归测试不要走它**：
另起一份无头 chromium，另一个端口、另一个 profile，跟桌面上那份完全隔离，屏不黑：

```sh
chromium --headless=new --no-sandbox --remote-debugging-port=9223 \
  --user-data-dir=/tmp/cdp-hl --disable-dev-shm-usage \
  --proxy-server=http://127.0.0.1:2080 about:blank &
curl -s 127.0.0.1:9223/json/version            # 实测同样 156，可用
luajit /opt/desktop/deploy/cdp_do.lua https://example.com "document.title" 9223
#   [js] Example Domain
```

- `--proxy-server` 要给 `M.proxy`（mihomo 2080），否则 youtube/github 白页（写死 7890 的坑见 `config.lua` 注释）。
- headless 的 `--user-data-dir` 是空 profile，**没有登录态**。要带登录态：用桌面那份 9222，
  或复制默认 profile——**先停浏览器再 cp**，别拷正在写的 sqlite（拿到半截库）。
- 端口一律只 127.0.0.1；远程看页面走 `ssh -L 9222:127.0.0.1:9222 root@192.168.1.125`。

#### 9.5 和「第五层」里那套 IPC/HTTP 面的关系

两套并存，**不要拿一个替代另一个**：

| 方向 | 走什么 |
|---|---|
| 人按遥控 → 页面 | keybd → desktop → navinject 注入的 `browser-nav.js`（方向键移光标、OK 进 URL） |
| 程序 → 页面（爬虫/测试/自动化） | CDP 9222（桌面那份）/ 9223（headless 那份） |

写爬虫别去加 `M.map` 按键、别往桌面 socket 里塞 JS：那是给遥控用的，翻不了页面 DOM。
反过来，别指望 CDP 去改桌面格子——格子归 `appreg`（§2）。

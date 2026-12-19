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
| wayland 客户端（会话内） | 桌面、微信 | 不要（sway 持 master） | 同上，但 `SDL_VIDEODRIVER=wayland`；见 §11 |

**铁律提醒**：只有一条主平面。直出 app 起来前桌面必须先 `app.yield`（`launcher.lua:run()` 已经做了），
自己退出时放掉 DRM。别让 app 自己去抢 DRM master。

**两条路不要混**：没会话时桌面是 KMS 直投（`window.driver=KMSDRM`，`real_mode=true`）；微信会话一起来，
sway 持 master，桌面降级成 sway 的 wayland 客户端（`driver=wayland`，`run.sh` 自动切驱动、摘 `kmsflip.so`）。
**你的新 app 走哪条，看它被谁拉起**——被桌面 `cmd` 拉起、又想让「返回」只隐藏不杀，就参考 §11 的微信写法；
一次性直出 app 保持 KMS 直投、返回即退出。

### 0 上屏默认规矩：服直投层，别自己定分辨率（2026-12-17）

**直投层已经抽好了**：`desktop/tools/direct-env.sh` → 盒上 `/opt/drm/direct-env.sh`。
任何要上屏的 app，**第一行就 `. /opt/drm/direct-env.sh`**，不要自己 export 那串变量：

```sh
. /opt/drm/direct-env.sh                       # kmsdrm / REQUIRE_DRM_MASTER=1 / seatd / XDG_RUNTIME_DIR / kmsflip.so
DRM_REQUIRE_MASTER=0 . /opt/drm/direct-env.sh  # 由桌面让屏后进入的（阅读器写法）
```

它自带 `drm_mode_baseline`：起屏前把 CRTC 还原到 EDID `[preferred]` 模式。所以**桌面、阅读器、
SDL 类 app（hello/tetris/game）都不用碰分辨率**——`FULLSCREEN_DESKTOP` 沿用 CRTC 现值，
请求尺寸取 `SDL_GetCurrentDisplayMode(0)`；`real_mode=true` 见 §7 黑屏判据②。

**只有绕过 SDL 自己选模式的（mpv 壳）才要挑模式**，且**只准读出、不准改**：目标模式是
`/etc/display-mode.conf`（display-adapt 的产物），新 app 不写它。四条判据照抄
`desktop/deploy/music.sh:186-224`（现场样子，别重写）：

1. 显式传 `--drm-mode=<WxH>`；不传就吃 connector 首选模式，125 的 cmdline `video=` 会把表头改成
   1080p，123 的 connector `status` 又常假报 `disconnected` → 直接掉内核兜底表 **1024x768**。
2. **`connected` 只作优先级，不做硬门**；模式表非空用 `grep -q .` 判（sysfs `st_size` 恒 4096）。
3. 候选：先 `/etc/display-mode.conf`（去掉 `@刷新`），再按面积挑最大（带上限）。
4. 挑到只剩 `1024x768|800x600|640x480`（= EDID 没挂上，只剩兜底表）就**别指定**，交给程序自己决定。

写 `/dev/fb0` 的（`desktop/tools/fbwall.c`）注意第三条路：DRM fbdev 的 fb0 **不跟模式走**
（123 恒 1024x768，`FBIOPUT_VSCREENINFO` 返回 EINVAL），CRTC 2560x1440 时那张 1024x768 会被非等比
拉伸。要按 `/sys/kernel/debug/dri/*/state` 的真实模式做预补偿（fbwall 就是逐像素映射）。

要切屏（改模式）只有两个入口：`display-adapt` 与 `/usr/local/bin/drm-setmode`。**app 不许调**
（desktop 抢回 master 会让它白切，还会把别人的模式搞乱）。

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
- 只切目录、不起进程的入口用 `goto = <路径>`（`本机`/`NAS` 就是），不要给 `cmd`。
- **首页顺序只认 `order`**（`(order, seq)` 排序，小的在前）：遥控 5 / lite 10 / 音乐 20 / 微信 30 / 设置 40 /
  浏览器 50 / 本机 60 / NAS 70 / 游戏 80 / 俄罗斯方块 90 / hello 100 / 小白云 110 / 阅读器 120。
  `last = true` 是**钉到整行最右**（排在 U 盘之后），跟「排最前/第 4」互斥 —— 现在的遥控格走 `order = 5`
  占首格，`last` **已无人使用**（2026-12-13 用户口径「遥控放第一个图标」）。
  一屏放不下时末位自动让给「更多」（`goto=apps:` 伪格子，`fs.lua`）。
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

自动化口：click `app.hide.<名字>` 可用；但 call `app.apps/hide/show/toggle` **caps 没放行**
（返 `capability denied`）——**要清单就 `POST {"cmd":"list"}`，要隐藏就改 `apps.hidden` 文件再 restart**。
名字没注册过会**明确报错**，不会静默成功。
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

文档也在 MANIFEST 里：`docs/x98h-AGENTS.md` → `/root/AGENTS.md`（**上限 20000 字节，超了静默切尾**，
`wc -c` 必查）、`docs/x98h-newapp.md` → `/root/AGENTS-newapp.md`（这份只按需 `read`，没上限）。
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
| 画面只有 1024x768 / 字被放大、壁纸变形 | 没服直投层或自己定了分辨率：①shell 类没 `. /opt/drm/direct-env.sh`；②mpv 壳没传 `--drm-mode`（或拿 `connected` 当硬门挑不到口）→ 掉内核兜底表；③写 `/dev/fb0` 的没按 CRTC 真实模式预补偿。判据与写法见 **§0** |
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

**cookie / 会话票永不入库**（2026-12-13 踩的坑，我干的）：`export_cookies.lua` 导出的
`cookies/<站>.lua` 里是**真票**——知乎 `z_c0`+`_xsrf`、抖音 `sessionid`+`sid_guard`、
`kt_member`+`PHPSESSID`+`cf_clearance`，拿到就能直接冒充登录态。当初「随脚本走一份快照
方便注入」把它们 commit 了，等于把账号推给远端。规矩：导出只落**目标机**
（`/root/<站>cookies.lua`，600），仓库里只有 `export_cookies.lua`/`inject.lua` 代码；
`.gitignore` 已挡 `tools/chrome3/cookies/`。已经泄露过的，只能去站点「退出所有设备」让票失效。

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
  --user-data-dir=/tmp/cdp-hl --disable-dev-shm-usage about:blank &
curl -s 127.0.0.1:9223/json/version            # 实测同样 156，可用
luajit /opt/desktop/deploy/cdp_do.lua https://example.com "document.title" 9223
#   [js] Example Domain
```

- **12-17 起不用 `--proxy-server`**：123 上 atlas 走真 TUN（`atlas_tun` 网卡在），
  流量在路由层就被接管。实测无头 `chromium --dump-dom https://ipinfo.io/country` → `HK`。
  桌面那份 `config.lua` 的浏览器 cmd 也按 `exists("/sys/class/net/atlas_tun")` 动态决定：
  有 TUN 就**不加** `--proxy-server`，没 TUN 的盒子才退回 `M.proxy`（2080）。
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

---

### 10 驱动别人的 TUI：pty + luajit FFI（没有 CLI 接口时）

顺手接一个第三方工具，最想的是「它有没有 `connect` / `status` 子命令」。很多没有——只有一张全屏
菜单。这节是 `atlas-cli`（小白云 / digilink）踩出来的通用办法：**fork 一对 pty，读它的画帧、替它敲键**。
代码在 `tools/atlas-probe.lua`（探针，96 行）和 `tools/atlas-connect.lua`（状态机，360 行），
盒上 `/opt/atlas/`。别从零写，照抄。

#### 10.1 先判定要不要 pty，别一上来就 pty

```bash
atlas-cli --help         # 有 connect/status 就到此为止，直接用
echo | atlas-cli status  # 非 tty 也能答 = 有 CLI 面，同样不用 pty
```

`atlas-cli` 的真实接口面只有 `heartbeat / proxy-port / update / uninstall`（`unproxy`、`shell-init`
也在）。**没有** `connect`、`status`、`nodes`——想看节点、想连代理，只能走 TUI。判据是
「我要的那个动作有没有非交互入口」，不是「这软件讨厌」。
⚠️ 顺手敲 `--help` 枚举子命令时**别跑 `uninstall`**：真的会删掉 `/usr/local/bin/atlas-cli` + `mihomo`。

#### 10.2 最小 pty 骨架

```lua
local ffi = require("ffi")
ffi.cdef [[
typedef int pid_t; typedef long ssize_t; typedef unsigned long size_t;
struct pollfd { int fd; short events; short revents; };
struct winsize { unsigned short ws_row, ws_col, ws_xpixel, ws_ypixel; };
int posix_openpt(int); int grantpt(int); int unlockpt(int); char *ptsname(int);
int open(const char *, int, ...); int close(int); pid_t fork(void); pid_t setsid(void);
int ioctl(int, unsigned long, ...); int dup2(int, int); int execvp(const char *, char *const[]);
ssize_t read(int, void *, size_t); ssize_t write(int, const void *, size_t);
int poll(struct pollfd *, unsigned long, int); pid_t waitpid(pid_t, int *, int);
int setenv(const char *, const char *, int);
]]

local O_RDWR, O_NOCTTY = 0x2, 0x100
local TIOCSCTTY, TIOCSWINSZ = 0x540E, 0x5414

local mfd = ffi.C.posix_openpt(O_RDWR + O_NOCTTY)
assert(mfd >= 0, "posix_openpt 失败")
ffi.C.grantpt(mfd); ffi.C.unlockpt(mfd)
local spath = ffi.string(ffi.C.ptsname(mfd))      -- /dev/pts/N（slave）

local pid = ffi.C.fork()
if pid == 0 then                                   -- 子进程：变成这终端的前台会话
  ffi.C.setsid()
  local sfd = ffi.C.open(spath, O_RDWR)
  ffi.C.ioctl(sfd, TIOCSCTTY, 0)
  local ws = ffi.new("struct winsize")
  ws.ws_row, ws.ws_col = 40, 50
  ffi.C.ioctl(sfd, TIOCSWINSZ, ws)                 -- 不给尺寸，TUI 会算崩/直接退
  ffi.C.dup2(sfd, 0); ffi.C.dup2(sfd, 1); ffi.C.dup2(sfd, 2)
  if sfd > 2 then ffi.C.close(sfd) end
  ffi.C.close(mfd)
  ffi.C.setenv("TERM", "xterm-256color", 1)        -- 不设，crossterm 降级成哑终端
  local av = ffi.new("char *[4]")                  -- ⚠️ 4 不是 3，argv 必须以 NULL 结尾
  av[0] = ffi.cast("char *", "/bin/sh")
  av[1] = ffi.cast("char *", "-c")
  av[2] = ffi.cast("char *", "exec atlas-cli")
  av[3] = nil
  ffi.C.execvp("/bin/sh", av)
  os.exit(5)
end
```

父进程只握着 `mfd`，两件事：**`read`=看它画了什么，`write`=替用户敲键**。`atlas-cli` 还要求
stderr 是终端，pty 天然满足。

#### 10.3 把屏幕当文本读，只认真实新帧

```lua
local ansi = "\27%[[%d;?]*%a"
local strip = function(s) return (s:gsub(ansi, "")) end   -- 去色/去光标定位
local buf, T0 = {}, os.time()

local function pump(ms)                                    -- 收一轮，攒进 buf
  local n = ffi.C.poll(pfd, 1, ms or 300)
  while n > 0 do
    local r = ffi.C.read(mfd, rbuf, 65536)
    if r <= 0 then break end
    buf[#buf + 1] = ffi.string(rbuf, r)
    n = ffi.C.poll(pfd, 1, 0)
  end
  -- 子进程死了就重开（TUI 有些动作会自行退出再起），上限 3 次
  local st = ffi.new("int[1]")
  if ffi.C.waitpid(pid, st, 1) == pid then spawn() end
end
local function since() return strip(table.concat(buf)) end
```

**调试时不要截图、不要 OCR**：它输出的字符流就是全部信息。`--trace` 把每次新到的帧带时间戳
打出来，`dump_fresh(tag)` 打新帧尾部——这两个就是「看屏幕」的窗口。

别用 `tail(700)` 判状态：尾部会含主菜单残留，于是「以为还在主菜单」，在对话框里乱发 DOWN 死循环。
记偏移，只看按键之后的**新**字节：

```lua
local mark = 0
local function fresh() return since():sub(mark + 1) end
local function bump()  mark = #since() end            -- 发键前/进下一屏后打点
```

#### 10.4 导航别数格数，认高亮名

TUI 用 `>` 标光标行。取**最后一个** `>` 后面的文字当「当前项名」，再查一张名字→序号的表算方向：

```lua
local function highlight()
  local name
  for n in since():gmatch("[>]%s*([^\r\n]+)") do name = n end
  return name and (name:gsub("%s+$", ""))
end
local MENU = { ["连接代理"]=1, ["节点列表"]=2, ["测速"]=3, ["IPv6 代理"]=4,
               ["刷新订阅"]=5, ["退出登录"]=6, ["检查更新"]=7, ["退出"]=8 }
```

「按 3 下 DOWN」这种写法在菜单项增删、或某一发没生效时会全错位；**按名字算距离**才对得上。
极限先验用 `tools/atlas-probe.lua`：`luajit probe.lua enter down down enter`，一次一键、每步打新增屏。
摸清键序再固化成状态机。

#### 10.5 三个坑（都在这份代码里踩过）

| 现象 | 根因 | 修法 |
|---|---|---|
| 菜单甩到底、进程被杀 | 发完键**不等重绘**又发一遍，光标绕回「退出」 | `step()`：发键后等 `highlight()` **变了**才返回，没变重试，连 2 次不动就报错退 |
| ENTER 时灵时不灵（crossterm 偶发丢键） | 同上，单发一帧内没回显 | `enter_ok(tries)`：发完看 `#since()` 有没有涨，没涨重发，最多 4 次 |
| 死循环重启、`进程退出 code=5` | `execvp` 的 argv 少给 NULL（`char *[3]`） | `char *[4]`，末位 `nil` |

还有一条**语义坑**：不能靠「屏幕上出现了某关键词」判断成功，得靠「**按键之后的新帧**里出现」。
`wait_fresh(pat, secs)` 与 `dump_fresh(tag)` 成对用：先 `bump()` 打点，再操作，再在 `fresh()` 里找。

#### 10.6 顺序是业务顺序，别抄我的，抄它的

`atlas-cli` 的真实约束（试出来的，不是文档写的）：

1. 必须先「刷新订阅」，否则「连接代理」报 `❌ 没有缓存的节点`；
2. 「连接代理」→ TUN 询问答「是」→ 规则模式；
   **12-17 起 123 走真 TUN**：`CONFIG_TUN=m` 而盒上 `/lib/modules` 原本被裁没了，
   已从 `/x98-build/kbuild` 单编 `tun.ko` 补回 `/lib/modules/7.2.12-x98/kernel/drivers/net/tun.ko`
   （`depmod -a`，无 `modules.builtin` 的警告无害），配 `/etc/modules-load.d/tun.conf`(`tun`)
   + `/etc/tmpfiles.d/tun.conf`（`d /dev/net 0755` / `c /dev/net/tun 0666 - 10:200`）→
   `lsmod` 有 `tun`、`/dev/net/tun` 在、`ip tuntap add` 成功。
   所以 `atlas.service` 里 **不再有 `Environment=ATLAS_TUN=no`**（删了就是选「是」）；
   真机证据：`atlas-state` 里 `TUN=开启`、`ip link` 出现 `atlas_tun`（mtu 9000）、
   裸 `curl https://ipinfo.io/country`（不带 `-x`）→ `HK`、google 302 0.5s。
   **内核 install / 清模块之后要重做的收尾（四步 + 验收）写在 `x98h.md` §9.11**（不改内核，
   只补 `tun.ko` 那一样）；本轮实测：`lsmod` 有 tun、`/dev/net/tun` 10:200、`atlas_tun` mtu 9000、
   `TUN=开启`、裸 `curl ipinfo.io/country` → HK。
   若哪天重建 `/lib/modules` 把 `tun.ko` 冲掉，加回 `Environment=ATLAS_TUN=no` 退回系统代理口
   `127.0.0.1:2080`（此时 `config.lua` 会自动把 `--proxy-server=M.proxy` 加回浏览器的 cmd，见上面
   `exists("/sys/class/net/atlas_tun")`；有 TUN 时不加，浏览器直连由 TUN 接管）。
   另：`atlas-cli proxy-port` 恒 rc=1、不写 `.proxy-port`，端口看 `atlas-state` 或 `ss -lntp`。
   盒上还有个**旧的 `mihomo.service`**（`/opt/mihomo/mihomo-arm64`，7890/9090，enabled）——
   12-17 已 `disable --now`，别再让它和 atlas 的 mihomo 抢口；
3. **别选「自动选择（测速选最快）」**：实测全超时后回退到垃圾节点「官网：cooc.wiki」。
   默认点名 `ATLAS_NODE=香港 A｜家宽`，在列表里搜关键词。

状态机要留**可见的口子**：`--trace`、`--no-refresh`、`ATLAS_TUN=no`、`ATLAS_TCOLS/TROWS`，
退出码分开（`0`=已连接 `1`=超时/失败 `2`=缺凭据 `3`=pty 失败），结果写一个短状态文件
（`/root/.atlas-cli/atlas-state`）。这样「谁失败了」一眼看得出，而不是只有一张截图。

#### 10.7 包成服务：oneshot + RemainAfterExit

```ini
# /etc/systemd/system/atlas.service（盒上现成）
[Unit]
After=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
# 每次开机先「真登录」再连：login.lua 的 --force-login 会把缓存会话改名备份，
# 强制走一遍邮箱/密码（缓存快通道会让「已是登录态」变成假登录，token 过期也不自知）
# ① 前缀 -：强制登录失败也不掐 ②，旧会话已还原，拿旧 cache 能连就连
ExecStartPre=-/bin/sh -c "pkill -x mihomo; pkill -x atlas-cli; true"
ExecStart=-/usr/local/bin/luajit /opt/atlas/login.lua --login-only --force-login
# ② 不能带 --no-refresh：强制登录换了会话，节点缓存 key 由会话派生 → 旧缓存认不出，
#    直接报「没有缓存的节点」（12-13 实测）。刷新订阅 ~10-30s，是开机必过的路。
ExecStart=/usr/local/bin/luajit /opt/atlas/connect.lua
TimeoutStartSec=1200
ExecStop=/bin/sh -c 'pkill -f atlas-cli; pkill -f mihomo'
[Install]
WantedBy=multi-user.target
```

pty 只是「替人点完菜单」，点完它的**引擎**（mihomo）要独立活着，所以 `RemainAfterExit=yes`；
`Type=simple` 会让 systemd 在前台 pty 退出时把它当失败的常驻进程。
⚠️ luajit 在盒上是 `/usr/local/bin/luajit`，**不在** `/usr/bin`——写成 `luajit` 会 `status=203/EXEC`

#### 10.8 验收（一条一条，别跳）

```bash
luajit /opt/atlas/login.lua --show      # ✅ 登录成功！ stage=3 status=ok（首次要跑，token 会过期）
atlas start                             # 已连接：香港 A｜家宽   （实测 ~3.2s）
atlas status                            # 端口 2080 / rule / TUN 开启 / 出口 38.150.15.55 (HK Tsuen Wan)
atlas stop                              # mihomo=0  atlas-cli=0  atlas_tun 消失
curl -x 127.0.0.1:2080 -o /dev/null -w '%{http_code}\n' https://www.google.com   # 204
```

`atlas` 是 `/usr/local/bin/atlas`（start/stop/restart/status/ip/log），读 `atlas-state`；
它**不是**流程本身，流程在 `connect.lua` 里。改完 `connect.lua` 记得 `deploy-opt.sh` 推过去。

#### 10.9 为什么不引 python / expect / tmux

| 备选 | 为什么不（**是「不用于生产」，不是「盒上没装」**） |
|---|---|
| `pexpect` / `pyte` | 盒上没装，也没有 pip 源；加了就是新增依赖面 |
| `expect` | 盒上有（`/usr/bin/expect`），但语法老、没法做「高亮名导航」「新帧判据」这类有状态的判断 |
| `tmux send-keys` | **盒上有 tmux 3.3a、screen 也有**。不用它做生产是因为它是**另一个人**在敲，拿不到帧边界（`fresh()` 失效）；但**排查时它最快**，见 §10.11 |
| `script -q -c` | 盒上有；能拿到 pty 但没有 `poll` 粒度，只能整段读，判不了「这一键到底生效没」 |

FFI 直调 libc 只有 20 行 `cdef`，且完全同步可控。**这是盒子上的既定风格**：能用 luajit+FFI 就不引新运行时。
（2026-12-13 更正：本表原写「盒上没有 tmux」，实测 `tmux 3.3a` / `/usr/bin/screen` / `/usr/bin/script`
/ `/usr/bin/expect` 全在，只有 python2 没有。别再拿「没装」当理由。）

#### 10.10 和桌面那张卡的关系（别串）

TUI 那层（pty）与桌面格子（§2）/ 遥控（§1）是**两条独立链路**，只在状态文件上会合：

```
atlas-connect.lua (pty)  ──写──▶  /root/.atlas-cli/atlas-state  ──读──▶  desktop/sample/atlas.lua
        ▲                                                                      │ socket
        └──────────────── /opt/atlas/connect.lua（被 atlas / atlas.service 调）◀┘
```

- 调试**桌面卡**：往 `/tmp/desktop-automation.sock` 发 JSON（`tools/desktopq.py`），完全不碰 luajit；
- 调试**卡里的开关**：`app.` 那套 id 走 `/tmp/atlas-automation.sock`（`click atlas.toggle`）；
- 调试**TUI 状态机**：`luajit connect.lua --trace`，看字符流。

两个 socket 名字像，别混：`desktop-automation.sock` 是桌面的，`atlas-automation.sock` 是 app 的。

#### 10.11 排查：一条一条往上爬，别猜（2026-12-13 拿血换的）

「有帐号有密码却访问不了外网」这句话里藏着三层完全不同的故障，**先用五级台阶定位到层，再动代码**。
每级一条命令，越往上越便宜：

| 级 | 命令 | 答「是」说明 |
|---|---|---|
| 1 服务 | `systemctl is-active atlas` | 单元起了；`failed` 就 `journalctl -u atlas -o cat \| tail -40` |
| 2 引擎 | `pgrep -x mihomo; ss -lntp \| grep 2080` | 引擎独立活着（**注意它跟 TUI 生死无关**） |
| 3 状态 | `cat /root/.atlas-cli/atlas-state` | `NODE=` 空 / `STATE=off` = 状态机没走完，问题在 TUI，不在网络 |
| 4 真出口 | `atlas status`；`curl -s -m12 https://ipinfo.io/json` | 出口 IP 是 HK 就真通了，`state` 说 on 也可能是假的 |
| 5 卡在哪步 | `journalctl -u atlas -o cat \| grep -aE "刷新订阅\|TUN\|下移\|状态已写"` | 看它停在哪个关键词之前 |

**第 3 级和第 4 级必须都查**：`atlas-state` 是 `connect.lua` 自己写的，它会撒谎（写 `STATE=on`
但 mihomo 没起来是可能的）；反过来 mihomo 活着而 `atlas-state` 是空的，说明是上一轮残留。
`mihomo 在跑` + `2080 监听` + `ipinfo 出口 HK` 三条同时成立才算通。

##### 「登录成功，但说没有缓存的节点」——查这两个文件，别查密码

这是 12-13 卡了几天的那口井。`~/.atlas-cli/` 下两个缓存**由两个不同动作写**：

```bash
ls -l --time-style=+%m-%d_%H:%M:%S /root/.atlas-cli/
# 804f4c01.d290           登录时那句「正在拉取订阅」写（两万字节上下）
# group_data_cache.json   ★只有「刷新订阅」才写★（`连接代理` 读的是它）
```

判据只有一条：**`group_data_cache.json` 的 mtime 早于 `*.d290` 的 mtime ⇒ 登录做过、刷新没做过 ⇒
`连接代理` 必报 `❌ 没有缓存的节点，请先登录或刷新订阅`**。实测（15:36）：`d290` 14:31:57 已更新 22380B，
`group_data_cache.json` 还停在 13:01:09 —— 帐号一直是对的，缺的只是那一刷新。

所以看到「没有缓存的节点」**不要**去重跑登录、不要改密码、不要删会话文件。**要看的是登录那句
「正在拉取订阅」到底写没写 `group_data_cache.json`——实测它不写。**

##### 手工复现：用 tmux 驱动一次，比读状态机代码快十倍

盒上 tmux 3.3a 在（`/usr/bin/tmux`），这是**排查**的正解（生产仍走 §10.2 的 pty，理由见 §10.9）：

```bash
ssh -tt root@192.168.1.125                    # ★ 必须 -tt：atlas-cli 要求 stderr 是终端
tmux new-session -d -s at -x 100 -y 40 'atlas-cli'
tmux capture-pane -pt at | grep -v '^$'       # 看现在画到哪
tmux send-keys -t at Down Down Enter          # 逐键推进，一次一屏对一次
tmux capture-pane -pt at | tail -20
```

两个实测到的硬约束：

- **没有 tty 就只打印一行**「无法进入交互菜单：当前环境没有可交互终端」，然后退出——
  裸 `ssh root@125 atlas-cli`、`nohup`、systemd 里直接跑，全是这个结果。要 `ssh -tt`，或塞进
  tmux/screen，或像 `atlas.service` 那样由 pty 包一层。
- **`atlas-cli` 一退，mihomo 还活着**：所以 `pgrep -x mihomo` 不能当「这次 TUI 成功」的判据，
  上一个进程留下的引擎会让假象看起来像成功（这正是 `ExecStartPre` 里 `pkill -x mihomo` 的原因）。
  同理 tmux 会话在 `atlas-cli` 退出瞬间就没了（`no server running on ...`），
  **别拿 tmux 会话在不在当判据**。

##### 两个别再改回去的地方

`tools/atlas-connect.lua` 里这两处是 12-13 的修复点，谁「精简」谁复现 240 秒卡死：

1. **`refresh_once` 的 ENTER 要重试**：crossterm 会偶发丢键，单发一次再 `wait_any(...,240)`
   就是干等满 240s 然后判 `false`（日志里 `刷新订阅 = false` 紧跟着 `没有缓存的节点`）。
   现写法：4 次、每次 4s 内 `#since()` 没涨就重发，`reacted` 之后才进 `wait_any`。
2. **`connect_once` 见「没有缓存的节点」立刻 `return false`**：别白等 25s 的 TUN 询问框
   （它不会来），让外层立刻去刷新重连。

修完的真机证据（`systemctl start atlas`，含 `--force-login`）：

```
[+ 1s] 刷新订阅：发 ENTER      [+19s] 刷新订阅 = 获取到
[+27s] TUN 高亮 = [是 (TUN 透明代理，需要 root)]
[+27s] 下移 3 次 → [香港 A｜家宽]   [+30s] 状态已写 STATE=on · mihomo=1
```

##### 12-17 新修的两处（`goto_item` 与 `ESC`）

1. **`goto_item` 别比 `menu_pos`**：旧版 `menu_pos()` 数的是「**整段滚动历史**里同名行出现
   多少次」（94/95 这种），随着新帧累积方向会翻转 → 光标在「连接代理 ↔ 节点列表」来回跳 20s，
   报 `导航超时：target=刷新订阅 cur=连接代理 cur_pos=94 target_pos=95`，然后因为没刷新 →
   `没有缓存的节点` → 整个单元 failed。现写法：**一律按 `DOWN` 环绕**，最多 12 步（菜单 8 项必到）。
2. **`ESC` 是未定义全局**：重试路径 `put(ESC)` 直接
   `attempt to get length of local 's' (a nil value)`（`connect.lua:107` in `put`，
   来自 line 418）→ 一失败就崩，连日志都没有。已 `local ESC = "\27"`。

另注：TUN 生效后 `atlas_tun` 会占「第一张 up 的非回环卡」——桌面侧挑网卡的地方要注意别挑到它。

### 11 常驻三件套与「返回=隐藏」（微信 / 桌面 / lite）

**只有这三个常驻**，其它 app 返回=退出并释放显示器。目标写法：桌面也是 sway 的一个 wayland 客户端，
「返回」只切 workspace（客户端自然 dropmaster），要它回来就切回去——**不杀会话、不掉登录态**。

| 件 | 起法 | 返回时 |
|---|---|---|
| 桌面 | `desktop.service` 常驻；会话活着时 `run.sh` 走 `SDL_VIDEODRIVER=wayland` + `XDG_RUNTIME_DIR=/run/user/1000` | `swaymsg workspace desk`（`wx.hide` 的反向，桌面被 `assign [title="^desktop$"] desk` 收在 `desk`） |
| 微信 | `sway -c /opt/desktop/wechat.conf` + `wx-run.sh` 看守 | keybd 派 `wx.hide` → `swaymsg workspace desk` |
| lite | 桌面 `lite` 格 → `/opt/desktop/deploy/lite.sh` | 走 `swaymsg workspace 1` + `[app_id=lite] fullscreen enable` |

要点（都是踩过的坑）：

- **判 sway 活没活别 `pgrep -f sway`**（会匹配到自己的 ssh）：`pgrep -cf 'sway -c /opt/desktop/[w]echat.conf'`。
- `wechat.conf` 里**只能用窗口标题**做判据：`assign [title="^desktop$"] desk`、`for_window [title="^desktop$"] border none`。
  SDL 2.26 的 wayland 后端把窗口标题钉成 `desktop`、`app_id` 恒为 `luajit`，`SDL_HINT_APP_ID` 这版**根本不认**。
- 微信常驻靠 `wechat.conf` 末行 `exec /opt/desktop/bin/wx-run.sh`：微信退了就地重拉，退避 2/4/8/16/30s，
  跑满 60s 计数归零，连续 10 次失败才 `swaymsg exit`（把屏还给桌面）。**不要 `Restart=always` 硬拉 sway**。
- **验收截图只认 wayland 客户端自己拍**：
  `runuser -u box -- env XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1 grim -o HDMI-A-1 /tmp/a.png`。
  `box shot`（grabplane / DRM plane）在会话里拍到的是滞后帧甚至空白帧，**别拿它当证据**。
- `box state` 在会话里恒报「屏幕不在桌面手里 / master 被 seatd 占着」，**这是常态误报**，不是故障。
- 一次按键走两三格是**多路重复**：wayland 下同一次按键会同时走 keybd 自动化口 / uinput→sway→SDL / SDL 自己。
  修法是「wayland 下不吃 SDL KEYDOWN」+ 入口同名键 `KEYDUP_MS=120` 去重，keybd 侧再压「按下→首个 repeating 帧」220ms。
  新 app 自己接键时**只选一条路**，别既 `app.key` 又 SDL。

### 12 二维码与设置页：都「现取」，配置只写 `.env`

两类东西看起来无关，踩的坑是同一条：**别预生成、别留第二份真相**。

**二维码（书架「遥控」= `kind=qr_remote`、「设置」= `kind=qr`）**

- 图标和点开的全屏码**都不在磁盘上常备**：`ui/icons.lua:path()` 看到键名在 `cfg.qr_urls` 里，就转去
  `core/qr.lua:get()`；`main.lua` 弹窗走同一个函数。落盘路径只是给 SDL2_image 一个能读的文件
  （`cfg.qr_paths`，默认 `/tmp/desktop-qr*.png`，tmpfs 重启即清）。
- URL 固定指向**本机 openresty**：`qr` → `http://127.0.0.1:8080/qr_code`（`site-setup.conf` 的 `location = /qr_code`），
  `qr_remote` → `http://127.0.0.1:8081/qr.png`。走 127.0.0.1 不解析域名、不吃 mihomo 代理。
- **IP 是 nginx 侧现取的**（`remote/lua/qr.lua`）：请求那一刻用 `getifaddrs` 挑地址 + 当前站点端口拼 URL，
  所以 DHCP 换段、改端口都不用重新生成任何文件。挑地址有打分（`ip_rank`）：`192.168/16` → `10/8` →
  `172.16/12` → 其它公网；`127/8`、`169.254/16`、`198.18/15`（mihomo fake-ip）、`100.64/10`（CGNAT）**直接丢**。
  盒上有 tun 时「第一张 up 的非回环卡」会挑到 fake-ip，手机永远连不上——桌面侧 `gen_qr.lua` 用的是同一套打分。
- 两条已作废的路，别回去：①`run.sh` 起桌时 `gen_qr.lua` 预生成 `assets/icons/qr.png`（写死当时 IP，
  且起桌早于 openresty 就是废纸）；②「遥控」格借设置页那张 `icon = "qr"`（扫首格会打开设置页）。
  现在 `gen_qr.lua` 只留手工用：`gen_qr.lua --port 8081 --out x.png`。
- 图标与弹窗必须**同一个 URL、同一份字节**（`fetch_qr()` 取完顺手清 `ico.cache[kind]`），否则出现
  「图标是 8081、点开是 8080」这种一格指两处的错。

**设置页写 `.env`（`remote/lua/setup.lua` + `remote/www/setup.html`）**

`/root/.env` 是唯一真相（`/opt/desktop/.env` 是软链），页面只是它的编辑口。规矩：

- **表单「有值才写，留空 = 不改」**：只点开没动输入框就保存，**绝不能**把 `.env` 里辛苦填的值覆盖成默认值。
  清空必须显式 `clear:true`（界面上那个「清空账号」按钮）。想回默认就照 placeholder 灰字填一遍。
  受影响：模型 key、NAS 地址/账号/密码、音乐目录、小白云账号密码（只填密码没账号 → `bad_user`）。
- **写盘**：`write_kv()` 先写 `.tmp` 再 rename、权限 `0600`；值里含 `$`/空格/引号等不安全字符时**加单引号**
  （`$$Wuyou…` 被 shell 展开一次，密码就废了）。
- **曲库目录**（`/api/music`）：接受 `dav://host:port/path`、`http(s)://…`、`/顶层目录/…` 三种写法，
  归一化 `dav://`→`http://` **必须在校验之前**（否则用户填的正是默认那个 dav 目录时被判「没填地址」）。
  存前必做一次 PROPFIND 探活（401/403 → `bad_auth`，非 207/200/301/302 → `bad_status`；curl 配置走临时文件，
  用完删，密码不进 argv）。播放侧优先级：`MUSIC_DIR` 环境变量（临时覆盖）→ `.env` 的 `WEBDAV_MUSIC` → 内置默认。
- **每个 `/api/<名字>` 都得在 `remote/conf/site-setup.conf` 里写一条精确 `location = /api/xxx`**，
  否则落到 `location /api/` 前缀 → `api.lua` 报 `unknown backend: xxx`。现在有
  `state key models nas music atlas health`。改完 lua **必须 `reload openresty`**（`lua_code_cache on`）。
- 探活/保存这类接口**不要 `curl -X POST -d ''`**：空 body 会被当成「留空不改」，看着像没生效。

## 13 OCR：升级到 PP-OCRv5（2026-12-13）

- 两个模型目录都放 v5，**v4 保留作回落**：盒上 `/opt/desktop/models/`、本机 `/data/models/ocr/`。
  三件套 `PP-OCRv5_mobile_det.onnx`(4.8M) / `PP-OCRv5_mobile_rec.onnx`(16.6M) /
  `ppocr_keys_ocrv5.txt`(18383 条，md5 `4ec56068debe8c97d220bf99fe812109`)。
- 选择顺序 v5→v4 写在调用方，**不是靠文件名硬编码**：`/opt/desktop/bin/wx-ocr.lua`（`SETS` 表，
  自检入口 `M.model_set()`）、lite `lua/ffi/ocr.lua`（`model_set()`）、`ocrsrc/ocrd.c`（`try_dir()`）。
  目录里只放 v4 的老机器行为完全不变。
- **踩坑：字典 `cap = 8192` 是老常量**。v5 字典 18383 条 → 静默截断到 8192，识别不出字还看不出来
  （实测丢 `NAS`、`0.37%`；日志只报 `dict 8192 chars`）。已改成**按需 `realloc` 扩容**
  （日志报真数：`[ocr] dict 18383 chars, 18385 classes`）。换任何更大的字典先看这一行。
- 实测（同一张 1520×632 中英混排图，3 次取最好）：盒 A55 **v4 14.49s → v5 13.71s（快 5%）**，
  且 v5 保住空格；x86 上 v5 略慢（0.69→0.73s），单图无所谓。
- 部署（模型不进 git，手工推）：
  `scp det.onnx 125:/opt/desktop/models/PP-OCRv5_mobile_det.onnx` 等三件；**库必须一起换**
  （否则还是 cap=8192）。盒上的 `libocr_simple.so` 用它自带的 ORT 1.20.1 编：
  ```
  gcc -O2 -fPIC -shared -o libocr_simple.so ocr_simple.c -I<ORT头> \
      -L/opt/desktop/lib -l:libonnxruntime.so.1.20.1 -lm -Wl,-rpath,'$ORIGIN'
  ```
  本机 lite 那份链 ORT 1.26（`libocr_simple.so` 里有 `VERS_1.26.0`，混用直接 dlopen 失败）。
- 盒上 `ocrd.service` 未启用（`/run/ocrd.sock` 不存在），`ocrd.c` 已同步 v5 优先，但二进制没重编
  （盒上没有 ORT 头）；要用时先补头再 `helper/build.sh libocr_simple ocrd`。
- **不升级 PP-OCR-VL-1.8**：PaddleOCR 3.8 默认模型，要 GPU/1.92G 权重，A55 + 3.7G 内存跑不动。

### 13.1 123 上把 OCR 真开启（2026-12-17）

123 之前整条 OCR 链是空的：`/opt/desktop/bin` 没有 `wx-ocr.lua`（**漏在 MANIFEST 外**，
wx-detect 一直报「未启用」）、没有 `/opt/desktop/models`、库只在 `/opt/dist/...` 里躺着。

- 落位：`/opt/desktop/models/` 放 v5 三件 + **v4 三件**（从盒上 `/opt/models/ocr` 拷过来作回落）；
  `wx-ocr.lua` 已进 `tools/deploy-opt.sh` 清单；`libocr_simple.so` 落 `/opt/desktop/lib/`。
- 盒上编译（gcc 14.2 + 系统 `/usr/include/onnxruntime` 头，`ORT_API_VERSION 21`）：
  ```
  cd /tmp && gcc -O2 -fPIC -shared -o libocr_simple.so ocr_simple.c \
      -I/usr/include/onnxruntime -L/opt/dist/lite-linux-arm64/lib/sherpa -l:libonnxruntime.so \
      -lm -Wl,-rpath,/opt/dist/lite-linux-arm64/lib/sherpa
  ```
  **别链 Debian 包的 `/usr/lib/aarch64-linux-gnu/libonnxruntime.so.1.21`**：`dlopen` 就
  `Illegal instruction`（rc=132，A55 缺它要的指令）；sherpa 那份 1.28.2 在 123 上正常，
  且 `GetApi(21)` 向后兼容 1.21 的头。源文件要四处一起 scp（`ocr_simple.c` + `stb_image.h` +
  `rec.inc` + `segment.inc`，少一个就 `stb_image.h: No such file`）。
- **退出 SIGSEGV（rc=139）**：`ocr_simple_create` 的 ORT 线程池在进程退出时还没停，
  不 `ocr_simple_destroy` 就在静态析构里崩（老库也这样，跟 v4/v5 无关；结果早就打印完了）。
  `wx-ocr.lua` 加了 `M.close()`，命令行入口收尾调它 + `io.stdout:flush()` → CLI 与
  `os.exit` 都是 rc=0。常驻调用方（wx.lua/wx-detect.lua）不用管。
- 实测：`[ocr] dict 18383 chars → 18385 classes`，`model_set()=PP-OCRv5_mobile_det.onnx`，
  整屏 `/tmp/m1.png` 672 字约 10s，`wx-ocr.lua /tmp/m1.png 三上悠亚` 直接命中
  `1502 464 113 44`。
- **现在不用手敲了**：`tools/deploy-opt.sh` 的 `ensure_ocr()`（`BOOT=0` 的 `ensure_*`
  链里，`--check` 只报「待编译」）默认就铺 **v5**：
  - v5 三件模型从 `${OCR_MODELS:-/data/models/ocr}` 推（**缺一件就算失败**，21M 不进 git）；
  - v4 三件只当回落，**盒上已有就 `保留`**（123 的 v4 是另一份导出，md5/大小跟本机
    `/data/models` 那两份都不同但跑得通，别拿没验过的换掉它），盒上没有才补；
  - `libocr_simple.so` 由盒上 gcc 现场编，源取自 `${OCR_SRC:-$HOME/Desktop/lite/helper/ocrsrc}`
    四个文件，编完把 `ocr_simple.c` 的 md5 写进 `/opt/desktop/lib/.ocr-src.md5`，下次源没改
    就不重编（重复跑 0 变更）；
  - `verify()` 里加两条：v5 模型齐不齐、`libocr_simple.so` 在不在（缺任一条算异常）。

## 14 直投层：谁占主平面、怎么让/收，微信后台唤醒→处理→回后台（2026-12-19）

**直投层 = 「屏幕这一条主平面归谁」的仲裁者**，就是 `desktop.service` 自己（`/opt/desktop/main.lua`）。
它同时是书架、是遥控键的落点、也是 `:8080/api/desktop` 唯一入口。别的 app 想上屏**只能求它让**，
不许自己去抢 DRM master（抢来的后果：`-EBUSY`、黑屏、桌面永久没窗口）。

### 14.1 让屏 / 收屏：两条等价口令 + 两组状态位

| 做什么 | 怎么调（自动化口） | 代码 |
|---|---|---|
| 桌面让出主平面（进程不退、后台继续应答） | `click "view.yield"` 或 `call {"fn":"app.yield"}` | `main.lua:861 yield_display`（`win:suspend()`）、`1131/1304` |
| 桌面把主平面收回来 | `click "view.restore"` 或 `call {"fn":"app.restore"}` | `main.lua:875 restore_display`（`win:resume()`） |
| 读当前谁占屏 | `GET /api/desktop` → `state.screen.app` / `state.screen.busy` | — |

- 判据只有一条：**窗口在不在**（`win.ren`）。别再自己记 `yielded` 布尔——历史上「launcher 用
  `screen:suspend()` 拆了窗口、`yielded` 还是 false」导致 restore 回 `already`、桌面永久没窗口。
- `restore_display` 失败时 `yielded` **必须保持 true**（老代码写 false → 下次 restore 走 `already`
  分支 → 只能重启桌面）。
- CAPS 白名单（`main.lua:705`）：`click` 放行 `^view%.yield$`/`^view%.restore$`/`^wx%.hide$`/`^wx%.show$`/
  `^app%.hide%.`/`^app%.show%.`/`^app%.toggle%.`；`call` 放行 `app.yield/app.restore` 等。
  代码里另有 `app.apps/hide/show/toggle` 但 **caps 没放行** → 返 `capability denied`，别硬调。

### 14.2 别人怎么「被直投层调配」（三条既有现实，别发明第四条）

1. **一次性直出 app（音乐 mpv / 播放器 / 浏览器 cage / 游戏 / 阅读器）**：
   桌面 `launcher:run()` 起它之前先 `screen:suspend()`（等价 yield），app 起来第一行
   `. /opt/drm/direct-env.sh`（`DRM_REQUIRE_MASTER=1`）拿 master 并 `drm_mode_baseline` 还原模式；
   退出后桌面 `win:resume()` 收回来。
   - 播放器走的是「踹 systemd」那条老路：`play.sh:767 drm_yield_kick` 开局就 `systemctl stop --no-block desktop`，
     `play.sh:775 drm_yield` 等它退干净（最多 5s）再起播，落 `/tmp/play.desktop.stopped` 供 `resident-heal.sh` 还原。
   - 阅读器是被桌面让屏后进入的：`DRM_REQUIRE_MASTER=0 . /opt/drm/direct-env.sh`（不再自己抢 master）。
2. **微信 / lite（sway 会话里的两个 wayland 客户端）**：它们**不碰 master**，sway 持着。
   桌面的调配手段只有两个动作：`wx.hide`（切 `workspace desk`，桌面自己作为 sway 客户端上屏）和
   `wx.show`（切 `workspace 1`）。CAPS 明确放行 `^wx%.hide$`/`^wx%.show$`，因为 keybd 的「返回」和
   桌面自己的「微信」格都要调它。
3. **纯 HTTP/socket 后端（keybd、bridge、ocrd、asrd）**：不占屏，不参与让屏，只被调用。

**谁来判断「现在该谁上屏」**：桌面自己（`screen.app/busy`、书架选中项、yield/restore）——
其它进程只报需求、不裁决。所以新 app 别自己 `swaymsg workspace`，也别 `systemctl stop desktop`
（那是 `play.sh` 的历史特例，不是模板）。

### 14.3 微信后台唤醒 → 处理指令 → 回后台静默（全链路，2026-12-19 实测）

微信**留在后台**（sway 的 `workspace 1` 不被聚焦、屏幕上桌面在 `desk`）时，一条新消息是这样走完的：

```
① wx-detect.service（User=box，常驻）
   · 主路 AT-SPI：a11y_target_row() 每轮 locate_all{app=wechat,role="list item",showing=true,
     max=8000,depth=30}，取 cx<400 且首行是 File Transfer/文件传输助手 的会话行；
     name 按 "\n" 分段 = 会话名 | Pinned to top | [N] 角标 | 预览 | 时间
     → 有 [N] = 未读，key = "时间|预览|角标"（i==1 是会话名，不算预览）
   · a11y 拿不到才回落像素红点 + sweep + 首行名字门（后台 mode 下 grim 抓到的是桌面，像素路是瞎的）
   · 事件唤醒：dbus-monitor 盯 at-spi 的 TextChanged/NameChanged/ChildrenChanged，POLLHUP 回退 5s 轮询
   ↓ 写 /home/box/.cache/wx-newmsg.jsonl
② wx-bridge.path/.service（root，oneshot，`WX_BRIDGE_*` 路径可覆）
   · 认领 = /home/box/.cache/wx-bridge.claim（一行 <epoch>\t<n>\t<claimed|delivered|nobody>\t<正文80字>）
   · 取正文：dynamic.lua → loadfile wx.lua → M.copy_last（**不用** OCR 猜、不写死坐标）
   ↓ 文本回给 lite（serve :8765）
③ lite 处理完要发回去 → desktop/bin/wx.lua M.send
   · 若在后台：wx-detect 的 fg_enter() 先 sway_ws("1") 把微信切到前台（只切自己切的那种）
   · A11Y_TTL=15s（读缓存），M.copy_last 内部 open 前强制 ttl=0 重扫
   ↓ 发完
④ 回到后台：fg_leave() 不问 workspace 名字，**问直投层** `desk_click("wx.hide")`
   （/tmp/desktop-automation.sock，一行 JSON `{"cmd":"click","id":"wx.hide"}`；CAPS 放行）
   → 桌面 wx_hide() 决定回哪（自己上屏 + 切 desk）
   → 直投层调不通才兜底 sway_ws("desk")
```

一句话：**检测靠 AT-SPI（像素/OCR 只兜底），切前台靠 `sway_ws("1")`，回后台交直投层 `wx.hide`。**
日志：`/tmp/wx-detect.log`（`sway_ws -> workspace 1 (ok)` / `未读角标消失` / `问直投层 wx.hide -> ok`）、
`/tmp/desktop.log`（`返回：切到 desk workspace…` / `切回微信：切到 workspace 1`）、
`/home/box/.cache/wx-bridge.log`。

复现/排查要点：
- 卡在检测：先 `tail -20 /tmp/wx-detect.log` 看有没有 `new message #N（AT-SPI：…）`；没有就查
  `wx-a11y.lua locate_all` 是否返回 nil（AT-SPI 断了/微信没开无障碍）→ 那条才会落回像素路。
- 卡在「切过去了但不回后台」：`grep 'wx.hide' /tmp/wx-detect.log /tmp/desktop.log`，
  看是不是 automation socket 不在 → 兜底 `sway_ws("desk")` 生效没有。
- `A11Y_TTL` 别调回 1s：一次 copy 内会重复扫 5 遍全树（+ OCR 回落），白耗十几秒。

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

### 2 第二层：桌面格子（书架里那一格）

编辑 `desktop/config.lua` 的 `M.apps`（`config.lua:264-372`），加一条：

```lua
if exists("/opt/photo/photo.sh") then        -- exists() 门槛：开发机上不着痕迹
    add_app({
        name = "相册", kind = "photo", meta = "看图",
        app = true,                          -- 直出 app：桌面先 yield，退出后自己 resume
        keep_kbd = true,                      -- 只有 lite 这种「自己不抓 evdev」的才需要
        icon = "image",                       -- assets/icons/<icon>.png，缺图自动退回文字徽章
        cmd = env("DESKTOP_PHOTO_CMD", "/opt/photo/photo.sh"),
    })
end
```

- `kind` 是**新造的分类**时要同时给 `assets/icons/<kind>.png`（20x20 左右），否则书架上是块文字徽章。
- 只切目录、不起进程的入口用 `goto = <路径>`（`本机`/`NAS` 就是），不要给 `cmd`。
- 想排在最后（扫码类）用 `last = true`。
- 改完 `systemctl restart desktop`，然后 `POST /api/desktop {"cmd":"list"}` 看 `select.相册` 在不在。

### 3 第三层：自己的 IPC 口

协议全机统一：**unix socket，一行 JSON 进，一行 JSON 出**（`text`/`line` 关，不许带换行）。
照着 `desktop/core/peer.lua` 抄：listen → accept → 读一行 → 派发 → 回一行。落 `/tmp/<name>-automation.sock`。

必须实现的最小命令集：`ping`（探活，**不许有副作用**）、`list`（动作清单）、`state`（现状）、
`click`/`key`/`call` 按需要。`ping` 要便宜——keybd 每次前台判定都打它，`focus_ttl` 默认 800ms。

### 4 第四层：HTTP 面（`/api/<name>` 自动出现）

`remote/lua/bridge.lua` 里加一段，**只登记不写业务**：

```lua
def("photo", {
    sock = "/tmp/photo-automation.sock",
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
# 5 桌面格子点得开、屏被它占了
# 注意：select.<名字> 只是把光标移过去（main.lua:663），不会起进程！
# 要真拉起必须 open.<名字>（走 defer(open_current)）或点 nav.ok。
curl -s -X POST localhost:8080/api/desktop -d '{"cmd":"click","id":"open.相册"}'   # 应答里应有 "deferred":true
curl -s localhost:8080/api/desktop | grep -o '"screen":{[^}]*}'
# 6 退出后桌面真回来了（Restart=always）
sleep 2; curl -s localhost:8080/api/box | head -c 300
```

五步全过才算「放进系统里跑起来了」。只做 1-3 是「能跑」，4-6 才是「能被用」。

### 7 常见「加了但没进系统」对照表

| 症状 | 原因 |
|---|---|
| 书架没这格 | `config.lua` 的 `exists()` 判假（路径不对/没推上去）；改完没 `restart desktop` |
| 格子点了黑屏一下回桌面 | 直出 app 自己 `exit` 了（缺 env、DRM 被占、`/dev/dri/card0` 权限），看 `cfg.launch_log`（`launcher.lua:229` 落的 rc 文件） |
| 遥控没反应，别的 app 正常 | `apps/<name>.lua` 的 `detect()` 恒假 → 前台判定跳过它；看 `/tmp/keybd.log` 的 `apps:` 那行 |
| `/api/<name>` 404 | `bridge.lua` 没 `def()`，或加了没 `reload openresty` |
| `/api/<name>` 502 | socket 名字对不上（`sock_path()` 支持 `%d` 模板，别写死 pid）、或回的不是一行 JSON |
| 手势/键能到但动作错 | `keys/<name>.lua` 的键码表覆盖了 `M.map`（keys 优先级更高），改 keys 不改 app |
| 重启后消失 | 没进 `MANIFEST` / 没 `enable` unit → 只在当前会话现推的那份 |
| 直出 app 起来了、进程在、`driver=KMSDRM`、CRTC 上也是它的 fb，但屏全黑 | ①主循环里没有 `SDL_PumpEvents()` → KMSDRM 的页翻永远不推进，画的那帧到不了扫描输出；②全屏用了 `FULLSCREEN_DESKTOP`（不 modeset）而桌面 yield 后没留下可用 CRTC 状态 → 必须 `real_mode=true`，且请求尺寸取 `SDL_GetCurrentDisplayMode(0)`；③**静态画面只 `draw()` 一次 / 只补两帧就停手**——前几帧的 present 可能落在还没接上扫描输出的窗口里，停手就永远停在空白帧。**主循环每帧都画**（`game.lua` 这么活下来的；静态页多画几个 quad 代价可忽略） |
| 抓图判"全黑"但其实有字 | 判据别只看 PNG 头部：`clear` 成黑底后顶部几十行本来全是 0。要整帧统计（`raw[::3]` 的 nonzero / distinct / max），文字色会作为 `max` 露出来 |

直出 app 的最小可用骨架（上面两个坑都已修好、整链验收过）：
`desktop/sample/hello.lua`（盒上跑的是 `/opt/hello/hello.lua`）。抄它时只要改 `TEXT`/`draw()`
和 socket 名，别自己重写 SDL 初始化那段。它自带 `HELLO_ONCE=/tmp/x.png SDL_VIDEODRIVER=dummy`
离屏自检（不需要屏也能验"我画出来了"）。

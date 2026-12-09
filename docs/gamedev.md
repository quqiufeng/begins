# gamedev.md — 盒上游戏开发栈技术架构（125 / 直出 KMS + LuaJIT）

这份文档只讲**「在盒子上写一个能上屏、能用手柄、能被 AI agent 自动验收的游戏」这一整条栈**
的内部结构：每一层是谁、边界在哪、为什么这么切、坑在哪。
想「新建一个 app 并接进系统」看 `docs/x98h-newapp.md`（五层接入口是它管的）；
本文件是它的**游戏视角纵深版**，两者互补，不重复。

- 盒：125 = X88 Pro X3 / S905X3(SM1) / `7.2.12-x88-sm1` / 2560x1440@60
- 屏上唯一主人：**谁拿 DRM master 谁上屏**，桌面 `yield` 让出，游戏退出后 `Restart=always` 回来
- 语言栈：LuaJIT + FFI，**零 Python、零 Electron、零浏览器内核**

---

## 0 一图看懂（自下而上七层）

```
┌ 7 部署层   tools/deploy-opt.sh MANIFEST → /opt/<name>/{<name>.lua,<name>.sh}
├ 6 验收层   无头 step() / SELFTEST / ONCE 截图 / BENCH 计时 / automation socket
├ 5 接入层   桌面格子(config.lua) + keybd转发(keybord/apps) + HTTP(bridge.lua)
├ 4 游戏层   tetris.lua / game.lua / hello.lua —— 单文件，规则只占 §N 一段
├ 3 骨架层   帧循环 + 固定步长 + 每帧 present + 自动化口 + 无头开关
├ 2 输入层   keybd(A路, 通用) ∥ sdlpad(B路, 游戏直读) —— 同一时刻只一条用设备
├ 1 绑定层   ffi/sdl2.lua + ffi/sdl2_ttf.lua + util/png.lua（dlopen 候选名）
└ 0 系统层   SDL2 KMSDRM → panfrost/GLES → CRTC → HDMI → 电视
```

数据流（真机跑一局俄罗斯方块）：

```
遥控器/键盘 ──evdev──▶ keybd ──动作名──▶ apps/tetris.lua ──socket──┐
手柄 ──SDL GameController──▶ sdlpad ──动作名──────────────────────▶ input(action)
                                                                     │
                    ┌────────────────────────────────────────────────┘
                    ▼
              W (世界状态) ──step(dt)──▶ W' ──draw()──▶ Renderer ──present──▶ 屏
                    ▲                                              │
                    └──── automation socket (state/click/key/call) ─┘
```

**关键边界**：`input(action)` 之上没有键码，`draw()` 之下没有规则。
这两刀切开之后，无头跑、自动验收、换手柄/换遥控器、换分辨率，全都互不影响。

---

## 1 绑定层：FFI 直接摸 SDL2（零 C 代码、零构建）

### 1.1 三个模块

| 文件 | 行数 | 管什么 |
|---|---|---|
| `desktop/ffi/sdl2.lua` | 421 | 窗口/Renderer/画矩形/贴图/事件/readpixels/ticks |
| `desktop/ffi/sdl2_ttf.lua` | 128 | 字体 `font/measure/render/get/draw/width` |
| `desktop/util/png.lua` | 110 | `png.save(path,w,h,buf,stride)`：libz 做 deflate+crc32，**零外部进程** |

### 1.2 为什么不用 `-dev` 包

armbian 只装了 `libsdl2-2.0-0` / `zlib1g`，**没有 `libSDL2.so`、`libz.so` 这两条软链**。
所以 `M.dlopen(names)`（`sdl2.lua:116`）按候选名依次 `pcall(ffi.load, n)`：
`SDL2` → `libSDL2-2.0.so.0` → 带版本 soname，装哪个都能跑。
`util/png.lua:19` 对 libz 同样处理。**写新绑定必须照抄这个模式**，否则盒上必报
`cannot open shared object file`。

### 1.3 暴露面（`desktop/ffi/sdl2.lua`）

```
常量   INIT_VIDEO/INIT_EVENTS, WINDOW_*, RENDERER_*, TEXTUREACCESS_*,
       BLENDMODE_*, 事件类型 QUIT/WINDOWEVENT/KEYDOWN/MOUSEMOTION/…, SDLK.*
生命周期 init / init_video / quit_video / quit / set_hint / video_driver
窗口    create_window(title,w,h,opts) / output_size(ren) / window_size(win)
       set_fullscreen(win,on) / show_cursor / destroy(ren,win)
画     rect/fill/frame/line/clip/clear/color/present
       copy / copy_at / copy_src / copy_ex(旋转) / tex_size
贴图   create_texture / create_target / set_target / texture_from_surface
       update_texture / set_blend / load_bmp / free_surface / destroy_texture
事件   poll(ev) / wait(ev,ms) / delay(ms) / ticks()
裸 lib  sdl.lib  ← 没包到的直接 FFI 调（各 app 自己 pcall(ffi.cdef,…) 补声明）
```

**设计取向：只包桌面上真用到的那一小撮**。app 需要新函数时的正规做法是
在 app 里 `pcall(ffi.cdef, ...)` 补声明、用 `sdl.lib.XXX` 调（`tetris.lua:27-36`
补 `SDL_GetCurrentDisplayMode` / `SDL_GetRendererInfo` / `SDL_RenderReadPixels` /
`SDL_PumpEvents` 就是这么干的）。**别为了一个函数去改 ffi/sdl2.lua**——那是桌面
和阅读器共用的文件，改了要一起回归。

### 1.4 为什么是 SDL2 而不是 Egret/LÖVE/SDL3

- 盒子 glibc 2.36，`/opt/drm/glselftest`（需 2.38）都跑不起来 → 自己编的东西越少越好；
- SDL2 + panfrost(GLES) 已在桌面/阅读器/播放器上跑了几个月，**驱动路径是已知的**；
- FFI 直调没有构建步骤：改一行 lua 立刻见效，这对「AI agent 自己写游戏」是决定性优势。

---

## 2 显示层（最容易黑屏的那层，必读）

### 2.1 上屏的三个硬条件

来自 `hello.lua` 真黑屏事件的复盘（`docs/x98h-newapp.md:158` 记了同一个坑）：

1. **`real_mode=true` 做真 modeset**。
   桌面 `yield` 时把 CRTC 的 fb 放掉了，出来的是"假全屏"（窗口尺寸对、但没有真
   模式切换），画上去不进扫描输出。
2. **主循环每轮 `SDL_PumpEvents()`**。
   KMSDRM 的页翻完成是 SDL 在处理事件时推进 DRM 事件才发生的；不 pump，
   `SwapWindow` 发的帧永远等不到 vblank → **进程活着、state 正常、屏全黑**。
   桌面每轮 `sdl.poll(ev)` 所以桌面从不黑，这就是差别。
3. **每帧都 `draw()+present()`**。
   第一轮 present 的帧不进扫描输出（CRTC fb 换了但读出来全 0）。
   `hello.lua` 曾经"只补两轮就停手"——实测补 2 帧**仍然黑**；
   `game.lua` 每帧画就稳上屏。结论：**别省这两帧，也别更早停手**。
   `tetris.lua` 做了 dirty 优化，但**前两帧无条件画**（`tetris.lua:52` 注释）。

三条件只要缺一个，症状都是"看不见"，但 `state` 一切正常。
所以**验收不许只信 state**，必须 `capture` 出图统计像素（见 §6.3）。

### 2.2 分辨率从哪来

不要写死。`SDL_GetCurrentDisplayMode(0)` 拿屏的实际模式，`SDL_GetRendererOutputSize`
拿渲染区；两者在 125 上是 2560x1440，但桌面/其他 app 可能改过 CRTC。
`geom()`（`tetris.lua:392`）按 `w/h` 算格子边长、面板宽，**渲染全部相对尺寸**。

### 2.3 单实例 = DRM master 独占

- `proc.is_master("tetris.lua")` 判"我是不是当前 master"（debugfs `dri/0/clients`）；
- 两个直出 app 同时在架：谁先起谁抢 master，另一个起不来 → 这是**特性不是 bug**；
- 桌面 `Restart=always`：游戏一退，桌面自动回来；
- **已知残留风险**：桌面 `yield` 后偶发 master 未释放（debugfs 仍 `master=y`），
  重启 desktop 后首次 yield 正常。定位到但没改。

### 2.4 渲染性能（2026-12-09 实测，改渲染只动这两处）

`tetris.lua:52-60`：

- **静态内容烤成贴图**：棋盘底+网格线一次 `bake_bg` 后每帧 1 次 `copy`；
  7 种色块烤进**一张**图集（`bake_atlas`/`atlas_for`）——
  不能每种颜色一张贴图：SDL 的 GL renderer 每换一次绑定纹理就 flush 一批。
- **只有 `W.dirty` 才重画**：静止画面从 60 次/秒降到 1 级约 1.5 次/秒。

数字：满棋盘 1440p，`537 draw/帧 → 1 次 copy_at + 77 次 copy_src`，
**1.14ms → 0.57ms/帧**；离屏截图与优化前**逐字节一致（md5 相同）**。
——验收渲染改动的正确姿势就是这个：**性能要涨，图像要一模一样**。

量法：

```sh
TETRIS_BENCH=300 TETRIS_FULL=1 SDL_VIDEODRIVER=offscreen luajit tetris.lua   # ms/帧
TETRIS_PROF=1 TETRIS_SECS=6 luajit tetris.lua                               # 输出「重画 n 次/秒」
```

---

## 3 输入层：两条路，同一时刻只走一条

盒子上的"按键"有三种来源、两套语义：

- **遥控器/键盘/鼠标** → 全是 `EV_KEY`，一个 code 一个名字 → keybd 天然能处理；
- **手柄** → 除 `EV_KEY` 还有 `EV_ABS`（HAT 十字键、摇杆），报**绝对状态**
  （-1/0/1 或 -32768..32767），同一方向会反复上报同一值。

于是有两条路，**互斥**：

### 3.1 A 路：keybd 通用层（`keybord/pad.lua`，162 行）

```
evdev EV_ABS/EV_KEY ──▶ pad.translate(st, type, code, val) ──▶ {{动作名, 值}, …}
                                                                    │
                                              keybd 的 press() ◀─────┘
```

`pad.lua` 干三件事：

1. **识别手柄**（`pad.is_pad`，:70）——只看名字，且**负向匹配优先**
   （`Mouse/Touch/Video/HDMI/键盘` 先排除）。原因：盒上 lite 自己的虚拟鼠标
   `lite-vmouse` 也挂了 `js0`，按 handler 判会把鼠标当手柄抓走。
2. **绝对 → 边沿**：HAT 从一个方向直接翻到反方向时，`translate` 返回**两条**
   （先抬旧、再按新）；val=2 归一成 1。
3. **摇杆死区 + 滞回**：`EVIOCGABS` 问量程，问不到按 ±32768 猜；
   死区 **30% 按下 / 18% 放开**——中位抖动不会连发。

映射（`pad.lua:28`/`:45`）：

```
ABS_HAT0X(16) ±1 → LEFT/RIGHT      ABS_HAT0Y(17) ±1 → UP/DOWN
ABS_X(0)/ABS_Y(1) 左摇杆           ABS_3/4 右摇杆   ABS_2/5 扳机(跳过)
BTN_SOUTH(304) → OK                BTN_EAST(305) → BACK
```

**关键收益：动作名沿用键盘那套**（LEFT/RIGHT/UP/DOWN/OK/BACK/MENU/TL/TR），
所以 `keybord/apps/<name>.lua` 里的 `map` **不用为手柄写第二份**。
新增动作名等于给所有 app 加一个通用键——这是 A 路的价值：**一次改，全 app 受益**。

### 3.2 B 路：SDL GameController 直读（`desktop/util/sdlpad.lua`，184 行）

游戏要的东西 A 路给不了：**按住连续走**（DAS 由游戏自己算，不等 keybd 的
`REPEAT_MS=220`）、**摇杆模拟量**、**热插拔**。所以游戏直接开 SDL GameController。

```
M.open(opts)     → 向 keybd 控制口发 {"cmd":"pad","on":false} 让出设备
M.held()         → {left/right/up/down/a/b/x/y/ltrig/rtrig…} 当前按住的语义动作
M.rescan()       → 热插拔（没打开时顺手看一眼）
M.close(opts)    → 默认 regrab=true，把设备还给 keybd
```

手感常量集中在一处（`sdlpad.lua:16`）：`STICK_DZ=0.30`（放开 18% 迟滞）、
`TRIG_DZ=0.50`。左摇杆映射成方向，右摇杆只作为模拟量暴露（`M.rx/M.ry`），
**不映射方向**——很多手柄右摇杆容易误触。

### 3.3 让设备 = `PAD_ON`

同一时刻只能一条路用 `/dev/input/event*`，仲裁开关是 keybd 里的 `PAD_ON`
（`keybord/keybd.lua:516`）：

- `PAD_ON=false` 时 `scan_devices` **不打开**手柄设备（fd 不 open → grab 自然不存在）；
- 控制口命令 `{"cmd":"pad","on":false|true}`（`keybd.lua:764`）；
- `ctl_state` 报 `pad/padgrab/pads`，验收就查这三个字段；
- keybd 没在跑 / 没接手柄 → `sdlpad` 只是拿到 0，**不报错**；
  游戏照样能走遥控路径（keybd 翻的动作名从自动化口进来）。

### 3.4 keybd 转发到游戏的三个细节

1. **`apps/<name>.lua` 只放一份键码映射**（`M.map`：动作名 → 键名）。
   keybd 传**动作名**，不传键名。不写 `keys/<name>.lua` 除非要覆盖。
2. **`M.inproc = true`**（`apps/tetris.lua:20`）：按键在同进程直调 app 的 `run()`，
   **不走 fork**。理由写得很直白：连发时按 fork 走会撞超时丢键，
   **游戏必须零丢键**。`CFG.dispatch = "inproc"`（默认）时生效。
3. **`M.repeatable(action)`**：只有 `left/right/down` 可连发。
   旋转/直落/暂停/退出**一次按键只该发生一次**。
   keybd 侧判据在 `keybd.lua:493`：`val==2 and not repeatable → return`。

`apps/tetris.lua` 的 `detect(env)` 三段式，新 app 照抄：
`proc.cmdline("tetris.lua")` → `proc.is_master(...)`（后台不算）→ socket `ping` 真应答。

---

## 4 游戏层：单文件、四段结构

三个样板都在 `desktop/sample/`，**规模和职责是刻意分的**：

| 文件 | 行数 | 定位 | 抄它学什么 |
|---|---|---|---|
| `hello.lua` | 230 | 最小可上屏 | 三条上屏硬条件、自动化口最小骨架 |
| `game.lua` | 336 | **骨架**（规则约 40 行落块） | 帧循环、步长、无头、截图、§1–§6 分节 |
| `tetris.lua` | 921 | **成品**（真规则 + 真渲染优化） | 状态机、7-bag、DAS、图集、selftest、bench |

### 4.1 分节约定（照抄，别自创）

`game.lua` 的分节就是标准答案：

```
§1 世界  纯数据（W），不含屏幕
§2 输入  input(action) —— 只有语义动作，没有键码
§2b 手柄 pad_pump() —— sdlpad.held() 汇进同一个 input()
§3 帧   step(dt) —— 规则全在这，固定步长推进
§4 渲染 draw() —— 只把世界画出来，不含规则
§5 无头  只跑 step，不建窗
§6 真机  open_screen() + main()
```

`tetris.lua` 在 §3 之后插入自己的 `das()`（按住连发）、`grav_iv()`（重力随等级）、
`input()` 状态机（title/playing/paused/over），§5 变成渲染（`geom/bake_atlas/
atlas_for/put/draw_bg/draw/ghost_y`），验收相关的 `selftest/capture/demo_stack` 放边上。

**新写游戏只改 §3 和 §5**，其余整段保留。这是全栈的地基，不是建议。

### 4.2 可复现随机

两个样板都自带 LCG（`game.lua:79`、`tetris.lua:118`），**不碰 `math.random` 的全局状态**。
`tetris.lua` 还用 **7-bag**（`bag_pull`，:134）：每 7 个类型各出一次。
理由有二：体感好；**同一 seed 同一局**——自动化验收才可能比对结果。

### 4.3 状态机（tetris 的 `input` 状态机，:326）

```
title ──ok/1──▶ playing ──1──▶ paused ──1/ok──▶ playing
                   │
                   └─锁块且 spawn 失败──▶ over ──ok──▶ playing
任意态 ──back──▶ 退出（M.quitting）
```

- `back` 是唯一退出键（遥控只有 BACK）；
- `ok` 的语义**随状态变**：title→开局、playing→硬降、paused→恢复、over→重开。
  手柄/遥控/自动化口三路都进这一个函数。

### 4.4 DAS（按住连发，`tetris.lua:287`）

```lua
das(action, first, rep, dt)   -- first=首次延迟(默认靠 W.rep)，rep=重复间隔
```

游戏自己算，**不等 keybd 的重复事件**——B 路的意义就在这：手感由游戏定，
keybd 的 `REPEAT_MS=220` 对俄罗斯方块太慢。

---

## 5 自动化口：一套 socket 协议，所有 app 长一样

### 5.1 实现（`desktop/core/automation.lua`）

```lua
automation.start(path, handlers)
handlers = {
  actions = function() return {"tetris.start","tetris.quit","nav.ok"} end,
  state   = function() return {mode=…, score=…, …} end,
  digest  = function() … end,          -- 可选，默认对 state 做 fnv1a
  click   = function(id) … end,
  key     = function(name) … end,
  call    = function(fn, args) … end,
  caps    = {                          -- 能力白名单，在最前面裁
    cmds  = {ping=true, list=true, state=true, click=true, key=true, call=true},
    click = {"^tetris%.", "^nav%."},
    keys  = {OK=true, BACK=true, …},
    calls = {"^app%."},
  },
}
```

三个设计点：

- **capability 先裁**："被拒的请求不该有任何副作用"（`automation.lua:199`）。
  app 只暴露自己那一撮，`^app%.` 这种前缀式白名单让 `app.capture/app.quit` 通用。
- **`mutate()` 包一层 digest**：动作前后算 fnv1a（32 位乘法拆开算，因为 Lua 数字
  是 double），返回 `changed=true/false`。`deferred` 动作（会阻塞主循环的，比如
  开播放器）只回当前 digest，changed 由调用方下一轮自己看。
- **`FD_CLOEXEC` + 非阻塞**：播放器/阅读器是 `io.popen` 起的，会继承裸 fd；
  不关掉的话客户端 socket 留在子进程里，对方读不到 EOF，症状是"应答到了但连接
  不收尾"（`set_nonblock`，:120）。

### 5.2 每个游戏自己的 socket

`/tmp/<name>-automation.sock`（可用 `<NAME>_SOCK` 覆盖），`chmod 0700`。
命令：`ping / list / state / click / key / call`。

### 5.3 三种"不进屏也能验"的跑法

| 开关 | 作用 | 用途 |
|---|---|---|
| `TETRIS_HEADLESS=1 TETRIS_SECS=30` | 只跑 `step()`，打印终局 JSON 退出 | CI / 改完规则自查（不用屏、不用遥控） |
| `TETRIS_SELFTEST=1` | 不建窗，验消行/踢墙/终局/可复现 | 回归断言，rc≠0 即失败 |
| `TETRIS_ONCE=/tmp/t.png [TETRIS_STACK=1]` | 离屏出图（带堆叠，走 `demo_stack`） | **验渲染**（`md5` 比对，性能改动靠它） |
| `TETRIS_BENCH=300 TETRIS_FULL=1` | 离屏跑 N 帧，报 ms/帧 | 性能回归 |
| `TETRIS_PROF=1` | 打「重画 n 次/秒」 | 验 dirty 优化真生效 |

**这就是"逻辑与渲染解耦"的兑现方式**：因为 `W` 只依赖 `step(dt)` 和
`input(action)`，无头跑出来的终局与真机**必然一致**。

例子（已验证）：

```sh
GAME_HEADLESS=1 GAME_SECS=20 luajit game.lua     # {"mode":"over","score":432,"lives":0} rc=0
```

---

## 6 接入层与部署（游戏视角，详细版在 x98h-newapp.md）

### 6.1 五层，每一层的判据

| # | 层 | 文件 | 判据（"接上了没"） |
|---|---|---|---|
| 1 | keybd 转发 | `keybord/apps/<name>.lua` | `{"cmd":"apps"}` 里出现该 app；按一个键翻成动作 |
| 2 | 桌面格子 | `desktop/config.lua` 一格 `kind=<name>` | `{"cmd":"state"}` 书架里出现该名字 |
| 3 | 自己的 IPC | `<name>_automation.sock` | `ping` 有 `pong` |
| 4 | HTTP 面 | `remote/lua/bridge.lua` `def("<name>")` | `/api/<name>` 自动出现 |
| 5 | 部署 | `tools/deploy-opt.sh` MANIFEST | 重启后还在（否则只是内存里跑过） |

`config.lua:284-300` 的两个游戏格**都是"文件存在才出格子"**：

```lua
if exists(env("DESKTOP_TETRIS_APP_CMD", "/opt/tetris/tetris.sh")) then
    add_app{ name="俄罗斯方块", kind="tetris", meta="方块", app=true,
             cmd=env("DESKTOP_TETRIS_APP_CMD","/opt/tetris/tetris.sh") }
end
```

→ **sh 没部署，格子就不出现**。而且不在这里判活：直出 app 启动后自己抢 DRM master。

### 6.2 部署清单（MANIFEST 片段，`tools/deploy-opt.sh:142-156`）

```
desktop/sample/tetris.lua   /opt/tetris/tetris.lua   644
desktop/sample/tetris.sh    /opt/tetris/tetris.sh    755
desktop/sample/game.lua     /opt/game/game.lua       644
desktop/sample/game.sh      /opt/game/game.sh        755
desktop/sample/hello.lua    /opt/hello/hello.lua     644
desktop/sample/hello.sh     /opt/hello/hello.sh      755
desktop/sample/hello.md     /opt/hello/DEPLOY.md     644
```

`keybord/apps/*.lua` 随 `keybord/` 目录整体推，不在 MANIFEST 单列。

### 6.3 验收顺序（别跳，也别只看 state）

```sh
# 1 进程/服务在不在
ssh root@192.168.1.125 'systemctl is-active desktop keybd'

# 2 socket 活不活（盒上没有 socat/nc，只认 lua —— 借 keybd 的 sock.lua）
# 3 bridge 认没认：       curl -s localhost:8080/api/tetris
# 4 keybd 认没认：        {"cmd":"apps"} / {"cmd":"state"} 看 pad/padgrab/pads
# 5 桌面格子点得开：       open.俄罗斯方块   ← 不是 select（select 只移光标！）
#   屏被它占了：          state 里 tile_mode=... / 进程 cmdline=luajit tetris.lua
# 6 退出后桌面真回来了：   systemctl is-active desktop
# 7 看图不算数，统计像素： 见下
```

**"全黑"的判据（曾经判错过一次）**：不要只看 PNG 前 40 万字节
（顶部本来就是黑底）。**整帧统计**：

```
nonzero=37329, max=232   ← 有字
nonzero=0                 ← 真空
```

工具：`tools/pngstat.py`。

---

## 7 踩坑清单（每条都是真踩的，别删）

| 症状 | 真因 | 修 |
|---|---|---|
| 进程活、state 正常、**屏全黑** | 主循环只补 2 帧就停手 / 没 pump 事件 / 假全屏 | §2.1 三条硬条件 |
| 桌面重启失败 `kmsdrm not available` | 残留 `luajit /opt/hello/hello.lua` 占着 card0 | 清孤儿（run.sh 日志会打「card0 被 luajit(PID) 持有」） |
| 点了格子没反应 | `select.<名字>` **只移光标**（`main.lua:691`） | 必须 `open.<名字>` 或点 `nav.ok` |
| 手柄没反应，鼠标也不能用 | 按 handler 判手柄，把 `lite-vmouse` 当手柄抓了 | `pad.is_pad` 名字负向匹配优先 |
| 手柄方向连发一串 | `EV_ABS` 绝对值直接塞 `press()` | `pad.translate` 边沿翻转 + 死区 |
| 遥控整机哑 | 游戏 `sdlpad.open()` 抢了设备没还 | `close()` 默认 `regrab=true` |
| 游戏连发丢键 | 按键走 fork 分发撞超时 | `M.inproc = true` |
| keybd 发键报 `recv: closed` status=1 | `tostring(msg.name)` 漏了（曾丢过一次修复） | `keybd.lua:723` |
| 改了渲染，图看着对但截图变了 | 图集/坐标有隐含假设 | 以 `md5 逐字节一致` 为验收标准 |
| `ffi.load("SDL2")` 报找不到 | 盒上没 `libSDL2.so` dev 软链 | `M.dlopen` 候选名，别硬编 |
| `pkill -f "hello.lua"` 把自己 ssh 干掉 | `-f` 匹配自身命令行 | `pgrep -f "hello[.]lua"` 或按 pid |
| `cat > file` 写空文件 | stdin 是 `/dev/null` | 用 `write`/heredoc |
| 盒上没有 jit 模块 | `luajit -b` 不可用 | 语法检查用 `assert(loadfile(path))` |

---

## 8 写一个新游戏：最小步骤（可直接给 agent 照做）

1. **复制骨架**：`cp desktop/sample/game.lua desktop/sample/<name>.lua`。
2. **改常数**：`SOCK`、环境变量前缀（`GAME_*` → `<NAME>_*`）、`TEXT/标题`。
3. **只改 §3 `step(dt)` 和 §5 `draw()`**：规则和画面。§1/§2/§6 保留。
   手柄要按住连发就在 §3 加 `das()`。
4. **`<name>.sh`**：`exec luajit /opt/<name>/<name>.lua "$@"`（755）。
5. **`keybord/apps/<name>.lua`**：抄 `apps/tetris.lua`，改 `name/desc/order/socket/
   M.map/M.inproc/M.repeatable/detect/run`。**键码只写在这一份里**。
6. **桌面格子**：`desktop/config.lua` 加一格 `kind="<name>"`，`exists()` 判 `/opt/<name>/<name>.sh`。
7. **HTTP**：`remote/lua/bridge.lua` 照 `def("tetris")` 加一段。
8. **MANIFEST**：`tools/deploy-opt.sh` 加两行（lua 644 / sh 755）。
9. **自验**（不进屏就能验完前 8 条）：
   ```sh
   assert(loadfile("desktop/sample/<name>.lua"))      -- 语法
   <NAME>_HEADLESS=1 <NAME>_SECS=20 luajit <name>.lua  # 规则能跑出终局
   <NAME>_ONCE=/tmp/n.png luajit <name>.lua            # 渲染出图 + pngstat
   ```
10. **上盒**：`tools/deploy-opt.sh --host 125` → §6.3 七步验收。

---

## 9 与其它文档的关系

| 想知道 | 去哪 |
|---|---|
| 新 app 怎么接进系统（五层细节、验收命令、黑屏判据） | `docs/x98h-newapp.md` |
| 盒子的整体能力（桌面/遥控/播放器/直投层） | `docs/x98h-AGENTS.md` |
| 盒子网络/服务/端口矩阵 | `docs/box-matrix.md` |
| 播放器（v4l2 硬解直出，另一条直投路线） | `docs/playback.md` |
| GPU 现状（panfrost/GLES/EGL） | `docs/gpu-nvidia.md`（对照用） |
| 内核怎么编 | `x98h.md` §9 |

**一句话总括**：这套栈把「上屏」压成三条硬条件、把「按键」压成一个 `input(action)`、
把「验收」压成一个 socket + 五种环境变量。游戏作者只写规则和画面，
剩下的（帧、输入、自动化、部署、无头）全是现成的。

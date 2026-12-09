# AGENTS.md — 125 盒子能力清单（lite 起来先读这份）

**你是跑在一台客厅盒子上的 agent，不是跑在服务器上。** 屏幕在电视上、输入只有遥控器、
没有 X11、没有 D-Bus。你的手脚全在下面这几张表里；表里没有的能力就是**没有**，
去 §13 对一遍再动手，别凭印象编 API。

代价说明：这份文件每轮都进 system prompt（`prompt.lua:PROJECT_FILES` 读 `cwd/AGENTS.md`，
`LITE_INSTRUCTIONS_CHARS` 超了**静默截尾**）。所以只写「不看就会踩坑」和「怎么调」，
不写教程、不写流水账。**cwd = `/opt/lite`**，所以路径是 `/opt/lite/AGENTS.md`
（软链 → `/root/.local/share/lite/ws/AGENTS.md`，改内容两边是同一份）。

**写 app 是硬规矩：任务只要沾「新增/修改一个 app」，动手前必须 `read /root/AGENTS-newapp.md` 读全全文**
（五层接入口 + 桌面格子注册表 `appreg` + 手柄两条路 + 可抄骨架 `desktop/sample/{hello,tetris,game}.lua`
+ 黑屏判据；`read` 被 workspace 拒就 `cat`）。
**grep 几个关键词不算读过**——不读必犯两类已踩过的错：把 `click "select.<名字>"` 当成「点开了」
（它只移光标，真拉起是 `open.<名字>`），以及「五层登记全对、屏全黑」时当成层没接对去改正确的地方。
（原件 §16，262 行 / 17.5KB，**故意拆出去**：放这里会被 `LITE_INSTRUCTIONS_CHARS` 截掉，等于没有）。

## 0 三条自检（动手前先跑，10 秒）

```sh
curl -s localhost:8080/api/box        # 谁在线、焦点在哪、在播什么、屏多大
curl -s localhost:8080/api/backends   # 每个口子能发什么（cmds/desc/sock）
curl -s localhost:8765/health         # 我自己（serve）还活着吗 {queued,busy,live}
```

`/api/box` 的 `backends.<name>.online=false` **不等于坏了**（见 §14 懒起）。
判断「用户现在看到什么」只信 `desktop.state.item`，别信截图猜、更别信 HPD。

## 1 这台机器

| 项 | 值 |
|---|---|
| 型号 | `AIS DEV3 / X88 Pro X3 / X99 Max+ / Transpeed X3+`（`/proc/device-tree/model`、`/etc/ophub-release:MODEL_ID=524`） |
| SoC | **Amlogic S905X3（SM1）**，4×A55，3.9 G 内存 |
| 内核 | `7.2.12-x88-sm1`（自编，`/boot` 单槽 `Image` + `uEnv.txt`，**动了就可能起不来**） |
| 地址 | `192.168.1.125`，root，家目录 `/root`，**千兆网**（`eth0/speed=1000`，≠ 123 那台 100M） |
| 屏 | KMS/DRM 直出 **2560x1440@60**，HDMI-A-1（电视 BenQ，`sdb` 可切 HDMI 口） |
| 显卡 | `card0`=meson-drm（出图）、`card1`=panfrost Mali（`renderD128`） |
| 硬解 | `/dev/video0` = **meson-vdec，stateful**（VP90/HEVC/H264/MPG1/MPG2），多平面 NV12M |
| 备份 | NAS WebDAV 根 `/sata11-18072858035`，125 专属目录 `x88Prox3/`（唯一权威备份） |

**一条铁律**：这台机器**只有一条主平面**，同一时刻只能一个 app 出图（DRM master 单占）。
desktop 在跑时 `state.screen.app=external/busy:true` 就是「别人占着屏」，此时别抢——要画面让占屏者自己拍（§10）。

## 2 能力总表（我到底能干什么）

| 能力 | 入口 | 怎么调 |
|---|---|---|
| 看/操作桌面书架 | `/tmp/desktop-automation.sock` → HTTP `:8080/api/desktop` | `list state click key call`；导航键 `nav.*`，格子 `select.<名字>` |
| 发遥控键 | `:8080/api/keybd` 或 `/api/desktop` | `{"cmd":"key","name":"RIGHT"}`，等价真遥控 |
| 放视频 | `/opt/player/play.sh` 或 `libplayer.so`（FFI） | `player.lua`：`play/ctl/state/stop`；socket `/tmp/play.sock` |
| 放音乐 | mpv，socket `/tmp/m.sock` | `music.sh` 起；歌单 `/opt/player/music.m3u`（433 首 FLAC@NAS） |
| 看书（EPUB/TXT） | 阅读器 `/tmp/native-reader-automation.sock` | `state page click call list`，21 个 action（§8） |
| 截图 | **只用** `/root/shot.sh out.png` | 三档自动选路，别自己写 lua/ffmpeg |
| 读写 NAS | WebDAV（`dav://`），凭据 `/root/.env` | `WEBDAV_URL/USER/PASS/MOVIES/MUSIC/SEARCH` |
| 手机/微信派活 | `:8765`（lite serve）+ H5 `:8081` | `/api/send` 把一句话塞进本进程 |
| 硬解转码 | `/opt/ffmpeg-hw/ffmpeg`、`/opt/drm/v4l2hevc-aarch64` | 见 §6 |
| 内核/系统 | 能编能装（`~/x88Prox3/install.sh`） | **先问用户**，这是不可回退动作 |

给用户看的一屏：桌面书架 **7 格**（实测 `select.*`）= `NAS` `本机` `lite` `音乐` `阅读器` `遥控` `Deepseek`。
多一格就是系统被人改过；少一格先查 `config.lua` 的 `exists()` 门槛。

## 3 一个 socket 一个 app（全机唯一 IPC 协议）

没有 X11、没有 D-Bus、没有 RPC 框架。每个常驻 app 挂一个 unix socket，协议统一：
**写一行 JSON、读一行 JSON**（mpv 例外，原生 JSON IPC 带 `request_id`）。
**要操作 app 就发 socket，不要点像素。**

| app | socket | 常驻? | cmds |
|---|---|---|---|
| desktop | `/tmp/desktop-automation.sock` | 是 | `ping list state brief digest click key call` |
| keybd | `/tmp/keybd.sock` | 是 | `state apps key focus reload rescan learn` |
| reader | `/tmp/native-reader-automation.sock` | 懒起 | `ping state page click call list` |
| player | `/tmp/play.sock` | 懒起 | `ping state pause resume seek` |
| music | `/tmp/m.sock` | 懒起 | mpv IPC：`set_property/get_property/script-message/playlist-next` |

- `bridge.lua` 的 `BACKENDS` 表 = 注册表；**加一个 app = 加一行 `register(name,{sock,cmds})`**，
  HTTP 立刻可用；`cmds` 当白名单，`/opt/remote/conf/bridge.policy` 挡 POWER/SLEEP/QUIT 类关机动作（默认 403）。
- 新 app 想收遥控键，**必须**在 `/opt/keybord/apps/<name>.lua` 写 `detect()+map+run()`，
  否则键会漏给桌面当方向键。现有 6 个：`browser desktop music player reader shell`。
- `helper/box.lua` 是这些 socket 的封装（`action=state|key|select|shot|book|browser`），但它按 ssh 别名
  `x96src` 找盒子；**解析不到就别跟它较劲，直接 `curl localhost:8080/api/...`**（永远可用）。
- token：`/opt/remote/conf/bridge.token` 当前**不存在 → 全放行**（只挂局域网，已知欠账）。
  装上后外部必须 `Authorization: Bearer <t>` 或 `?token=`。

## 4 桌面（desktop.service，唯一常驻出图 app）

```sh
curl -s localhost:8080/api/desktop                    # GET state
curl -s -X POST localhost:8080/api/desktop -d '{"cmd":"list"}'
curl -s -X POST localhost:8080/api/desktop -d '{"cmd":"click","id":"select.音乐"}'
curl -s -X POST localhost:8080/api/desktop/call -d '{"fn":"app.goto","args":{"dir":"home:"}}'
```

- 导航动作全集（`list` 回的就是它）：`nav.left/right/up/down/pageup/pagedown/home/end/ok/back/refresh/roots/menu/theme/fontup/fontdown/fontreset`、`view.screenshot/quit/yield/restore`、`select.<名字>`。
- **`call` 只认 8 个 fn**：`app.capture`（落 PNG）、`app.goto`（`{dir=}`，`home:` 是虚拟首页）、
  `app.key`、`app.quit`、`app.rescan`、`app.restore`、`app.size`、`app.yield`。别的一个都没有。
- `state` 里的关键字段：`dir`（当前目录，`home:`=书架）、`item`（选中项，含 `kind`）、`pos/total`、
  `screen.{app,busy}`（谁占屏）、`book.{book,page}`、`window.{w,h,driver}`、`roots[]`（NAS/本机/mnt/media）。
- 虚拟条目（`kind`）：`nas host term music ebook qr qr_remote`；`lite` 是 `kind=term` 的**虚拟条目**
  （`cmd=/opt/desktop/deploy/lite.sh`，`keep_kbd=true`），**不是 `/root` 里的文件**，只存在于 `home:` 层。
- 起停一律 `systemctl restart desktop`；改了 openresty/bridge 配置用 `reload openresty`（不是 restart）。

## 5 keybd（遥控键闸门，别停）

- 真遥控 → `/dev/input/event*`，keybd **EVIOCGRAB 独占**读走，按「前台是谁」翻成动作。
  所以「发一个键」有两条等价路：`POST /api/keybd {"cmd":"key","name":"RIGHT"}` 或桌面在线时 `POST /api/desktop`（`{"cmd":"key"}`）。
- 坐标点击是最后手段（`{"cmd":"click","x":..,"y":..}` 走 uinput）。
- **lite 跑在 VT1 时 `keep_kbd=true`**：lite 自己不抓 evdev，keybd 一停遥控器彻底失灵，连「返回」都打不到桌面。
- `/api/box` 里 keybd 报 `online:false / connection refused` 但 socket 存在 → accept 卡住或刚重启，
  `systemctl restart keybd` 后重发 `state`，**别据此说遥控坏了**。

## 6 视频（框架：`libplayer.so` + 环境变量配置面）

单例：一块 `/dev/video0`、一个 DRM master、一个 `/tmp/play.sock`。跑着时 `pl_play` 返 `PL_EBUSY`。

```lua
local P = require "player"          -- /opt/player/lua/player.lua，FFI 装 libplayer.so
P.play{ src = "/path/a.mkv" }       -- 或 dav:/…；返回 0 成功
P.state()  P.ctl("status")  P.stop()  P.wait(ms)  P.pos_ms()  P.au()
```

- 配置面是**环境变量**，逃生口 `pl_cfg.extras`；控制面复用 `pctl.c` 的 `handle_line()`，
  新 `pctl_call_line()` 走 socketpair，**没新开协议**。
- 解码协议**问驱动**（`ENUM_FMT` + `device_caps`），不靠 `CODEC=` 猜；stateless 驱动自动改走 avdec。
  本机实测：stateful，多平面 NV12M → 走 v4l2hevc 直解。
- 命令行等价：`/opt/player/play.sh <file>`（2365 行，`BIN=/opt/drm/v4l2hevc-aarch64`），控制 `player -c <cmd>`。
- 花屏**早已修好**（`cap_fill_black()` memset vdec dmabuf，`CAPBLACK=0` 即干净）。别再当未完成任务。
- `H264FIX` 默认开、`!g_h264` 直通，`play.sh` 从不传也不需要传。
- **别在播放中抢屏截图**：播放时 crtc 切到片源分辨率，grabplane 落的 PNG 是 rgba 且 `alpha=0`，
  不 `format=rgb24` 丢 alpha 就是一张纯白（细则 `docs/playback.md` §9）。

## 7 音乐（mpv 单例）

- `music.sh` 起全屏 mpv，歌单 `/opt/player/music.m3u`（433 行，WebDAV 直链 FLAC，路径带 `%XX` 别解开）。
- 控制走 `/tmp/m.sock`：`set_property pause/volume/playlist-pos`、`playlist-next/prev`、
  `script-message music-select/music-lyric`。keybd 的 `apps/music.lua` 是键位真相。
- 曲库检索靠 `.env` 的 `WEBDAV_MUSIC`/`WEBDAV_SEARCH`；**凭据只从环境读**，不 print、不进 argv。

## 8 阅读器（懒起，进书架/开书都归它）

`reader` 的 21 个 action（`{"cmd":"list"}` 自己也会吐）：
`reader.next reader.prev app.library app.toc app.bookmarks app.settings app.fullscreen
app.maximize app.dual app.eye app.back app.quit shelf.up shelf.down shelf.pageup shelf.pagedown
select.open app.ok`（书架用 `shelf.*` + `select.open`）。

开书走桌面的 `open_ebook`（同一个二进制、同样的 `cd + READER_ROOT`），别自己 `exec` 一套。

## 9 HTTP 面（OpenResty/Lua，无业务逻辑）

| 口 | 内容 |
|---|---|
| `:80` | 两个站点同时监听 → `http://192.168.1.125/` 也能进控制面/H5（手机扫码走它） |
| `:8080` | 控制面：`/api/<backend>`、`/api/backends`、`/api/box`、`/api/health`、`/api/models`、`/qr_code` |
| `:8081` | H5 遥控页 `/opt/remote/www`：`/api/state key media send feed`、`/shot.png`、`/qr.png` |
| `:8765` | **我自己**：`lite-serve.service`，`0.0.0.0:8765`，`/health` → `{queued,busy,live}` |

只读命令（`ping list state brief digest apps`、mpv `get_property`）吃 GET+query，其余必须 POST。
`/shot.png` 是**最外一层**，外部 app 占屏时同样 503 —— 别拿它当探针。

## 10 截图：只走 `/root/shot.sh`

```sh
/root/shot.sh /tmp/a.png     # 不给路径 → /tmp/shot-HHMMSS.png，成功打印路径
```

按「屏现在归谁」三档：desktop 在跑 → 走它 socket `call app.capture`（SDL 读自己 renderer，**不要 master**）；
没人出图 → `grabplane-aarch64` 抓主平面直出 PNG；外部 app 占屏 → 报错退出，让那个 app 自己落盘。

| 现象 | 含义 / 下一步 |
|---|---|
| `没有活动 CRTC/fb` rc=3 | 根本没 scanout；桌面停了但 VT 没接管 → `chvt 2` 一下 |
| `EACCES` rc=4 | 有人在出图但 master 不在你手里 → 脚本列 holder pid，找它要图 |
| `desktop 已交出显示器` | renderer 已 yield，按设计拒拍 → 看 holders 输出 |

坑：`ffmpeg` 的 PNG 编码器**这台上没有**（只有 bmp/mjpeg/ppm/wbmp）→ 别 `ffmpeg out.png`；
grabplane 自带 zlib 直出 PNG，`pitch` 用它打印的真值逐行裁，**别硬编码 2560/1440/10240**；
`/sys/class/drm/*/status` 的 HPD 会**假报 disconnected**（电视开着也这么说），别拿它判能不能截。

## 11 存储：NAS 是 WebDAV，不是挂载点

- 路径形如 `dav:sata11-18072858035/av/x.mkv` / `/sata11-18072858035/…`（WebDAV 上的绝对路径）。
- 凭据 `/root/.env`（键名：`WEBDAV_URL/USER/PASS/MOVIES/MUSIC/SEARCH`、`DEEPSEEK_API_KEY/MODEL`）。
  桌面用 `/opt/desktop/.env` 软链过来；**缺变量就报变量名，别写进仓库/日志**。
- 完整性只认 md5 清单 + 直接 GET：NAS 的 `PROPFIND` 会**少报条目**（`Depth: infinity` 直接 403）。

## 12 lite 自己（我就是它）

- 代码：`/root/.local/share/lite`（`tools/lite`、`lua/`、`helper/`、`lib/`、`bin/`、`third_party/`）。
  **没有 `/opt/` 那份代码**；`/opt/lite` 是**数据/记忆目录**，别混。
- 记忆在 `/opt/lite`：`mem.bin`+`mem.idx`+`mem.lock`（`LITE_SERVE_DIR`/`LITE_MEMORY_DIR` 都指它），
  日志 `serve.log`。**同一时刻只有一个写实例**，被占时报 pid 并退出码 3，只读查询用 `--readonly`。
- 常驻：`lite-serve.service` → `tools/serve_up.sh --loop`，`0.0.0.0:8765`。
  TUI 由桌面 `lite` 图标拉起（`/opt/desktop/deploy/lite.sh`）：`chvt 1` + `openvt` + 解绑 fbcon，
  退出反过来（绑回 fbcon → 拉起 keybd → 桌面 resume）。**全程不动 `desktop.service`**。
- 干活：`lite --once --json "prompt"`（单轮）、`tools/test.sh`（回归）、`tools/build.sh`（改 C 必走）、
  `tools/release.sh`（进安装树，直接改安装树会被覆盖）。
- 自造插件放 `helper/<name>.lua`（按名即调）；`native` 可现场编 `.so`。改仓库文件用 `edit/write`，
  **不要 `sed -i`**。
- **想知道「工具怎么用 / 能力到哪」→ 读 lite 自带手册**：
  - `/root/.local/share/lite/AGENTS.md`（19992 B）＝通用规则：§2 代码地图、§3 命令、§5 扩展
    （`helper/` 插件 + `native` 现场编 `.so` + FFI 抄符号）、§6 看见自己、§8 进化。
    **内置工具只是快捷键，不是上限；缺能力先造，别降级。**
  - `/root/.local/share/lite/design.md`（16816 B）＝设计取舍；`trace.md`（33422 B）＝动态追踪。
  - 插件清单实测：`/root/.local/share/lite/tools/run.sh plugins --json`（带加载错误）。
  - **为什么必须手写这一条**：`prompt.lua:53` 从 cwd 向上遍历，`/root/AGENTS.md`（＝本文件）
    先命中就**直接返回**，自带那份是 `$LITE_ROOT/AGENTS.md` 兜底（`prompt.lua:60`），
    永远轮不到——所以「盒子不知道工具怎么用」不是能力缺失，是**这份文档没指路**。
    上限是 `LITE_INSTRUCTIONS_CHARS` 或 `DEFAULT_PROJECT_CHARS=20000`（`prompt.lua:11`），
    本文件 16077 B，别再往上堆，细节写到上面三个文件里。
- **shell 坑（真踩过）**：`cat > file` 在 stdin=`/dev/null` 时把文件写**空**（写脚本后必 `wc -c` 验）；
  `pkill -f` 会杀掉自己的 ssh；盒上**没有** `/usr/bin/time`、`xxd`、`socat`、`nc`、`uhubctl`。

## 13 这台上**没有**的东西（防幻觉，问过都说没有）

| 你以为有 | 实际 |
|---|---|
| X11 / xdotool / D-Bus | 没有。窗口、点击、截图全走 §3 的 socket |
| 浏览器 / chromium | **有**：`/usr/bin/chromium` 156.0.8078.129 + `/usr/bin/cage`，书架有「浏览器」格；调试口见 `x98h-newapp.md` §9（CDP 9222） |
| 微信 | **没有** `/opt/wechat` → 书架无「微信」格；别指望 `wechat_watch` |
| 代理 mihomo | **没有**该单元/二进制 → 盒上**不能直连外网**，别 curl 公网 |
| 语音三件套 | `bin/asrd/ttsd/ocrd` 在，但**服务未起、`/opt/models` 不在** → 不能用 `voice` |
| 前面板 VFD（vfdd） | 没有（那是 123 的） |
| `drm-setmode` | 没有，改模式只有 `/usr/local/bin/display-adapt` 或重启 |
| mpv/player 常驻 | 都是懒起，`online:false` 是常态 |
| 4K H.264 60p | 硅片上限 4K@30（H.264）/ 4K@60（HEVC）；超了不是「调参能救」 |

型号混淆警告：**121**=X96Max/S905X2、**123**=X98H/H618（经常连不上）、**125**=本机。三台的屏和内核不一样，
老笔记里的 `2560x1440`/`/boot/zImage`/`cedrus` 都是别人的。

## 14 懒起是常态（别把「没在跑」当故障）

reader / player / music 由桌面或 shell 拉起、用完就退，socket 不在 ≠ 坏了。
判断在线只认 `/api/backends` 的 `online`+`error`，**别 `ls /tmp/*.sock` 猜**。
要它上线：点桌面格子（`click select.音乐`）或直接跑它的脚本，再 `curl /api/backends` 确认。

## 15 干活顺序

1. `curl -s localhost:8080/api/box` → 看清谁在线、屏被谁占、用户停在哪个目录。
2. 要动哪个 app：先 GET 它的 `state`，再决定发什么 POST。**别盲点**。
3. 改代码：`read` → `edit` → 跑自测（`/root/.local/share/lite/tools/test.sh` 或 app 自带 `--selftest`）。
4. 结论标来源：读代码 `[static]`、实跑验证 `[verified]`。**没验证的别说成验证过**。
5. 收尾：跨会话仍成立的坑写进这份文档，或 `remember`。别写「我做了啥」的流水账。
6. **不可回退动作**（编内核、换内核、动 `/boot`/`uEnv.txt`/`boot.cmd`、改分辨率、刷机、装系统包）
   **先问用户**，并且先 `git log` + `recall` + 读对应章节。125 曾因 `uEnv.txt` 写成
   `LINUX=/boot/zImage-…` 而黑屏（u-boot 的 `fatload mmc 1` 根是 FAT 分区根，不是挂载后的 `/boot`）。


# AGENTS.md — x98h 盒子（本机作战手册）

这份文件是**所有 agent 的共同入口**：lite（本机）、codex/Claude Code（若接入）、任何被 ssh 派来的脚本。
规则：**凡是「不看就会踩坑」的才写这里**。发现新坑就补一行，别写成教程；体量控制 ≤16000 字节（lite 每轮
都把它塞进 system prompt，`prompt.lua:read_capped` 超了会静默截尾）。细节去各项目头注释：

| 想知道 | 看 |
|---|---|
| lite 自身怎么改自己 | `/root/.local/share/lite/AGENTS.md`（lite 的开发者约定：铁律/代码地图/命令/记忆/扩展） |
| 桌面、播放器、阅读器、遥控架构 | `/opt/desktop/main.lua`、`/opt/player/play.sh`、`/opt/reader/box-launch.sh`、`/opt/keybord/keybd.lua` 头注释 |
| HTTP 面 | `/opt/remote/lua/api.lua`、`bridge.lua`、`/usr/local/openresty/nginx/conf/site-{setup,remote}.conf` |

---

## 1 机器是什么

**X98H 盒子（Amlogic H618，aarch64，`/proc/device-tree/model` = "X98H (100M Ethernet)"）** 刷 Armbian，
当**无头电视盒子**用：没有 X11 桌面会话（`seatd` 在跑但没人登录），唯一的显示通路是 **KMS/DRM 直出
2560x1440@60（HDMI）**。4 核 Cortex-A53（`CPU part 0xd03`，1.4GHz）/ 3.9G 内存 / 16G eMMC
（根分区 14G，常用 52%）/ 1.5G zram swap。**不是 X96 Max+/S905X3**——老的笔记别照抄 121 那台。

- 主机名 `armbian`，**192.168.1.123**，用户全用 root，家目录 `/root`。
- 电视 = **BenQ QHD 2560x1440@60**（HDMI 口 2）。**别和另一台混**：121（S905X2，SONY 3840x2160）才是 SONY，
  两台机器两套电视，看 `/sys/class/drm/card0-HDMI-A-1/status` 和实际分辨率确认自己站在哪台上。
  遥控有两套：真遥控（红外/2.4G → `/dev/input/event*`）和 adb（`sdb` 工具）。
- 系统时间走 CST，chrony 对时；`vfdd` 驱动前面板 SM1628（时钟 + 滚动文字），`/run/x98h-vfd.sock`。
- NAS = WebDAV（`dav://sata11-18072858035` 之类），凭据在 `/root/.env`（→ `/opt/desktop/.env`，软链）：
  `WEBDAV_URL/USER/PASS/MOVIES`。**凭据只从环境读，不 print、不进 argv**。

**这台机器的硬边界（踩过坑才写）**：

| 项 | 实测 | 后果 |
|---|---|---|
| 以太网 | **100M**（不是千兆） | 峰值 ~11 MB/s；NAS 上 >80Mbps 的 4K 片源必卡，先 `curl -o /dev/null -w "%{speed_download}"` 测速再怪解码 |
| 视频解码 | `cedrus`（meson-vdec，`/dev/media0`）；`ffmpeg -hwaccel v4l2request -c:v h264_v4l2request` | H.264 **4K@30** / HEVC 4K@60 是硅片上限；实测 4K H.264 纯硬解 ≈33fps，写汇编也救不了 60 |
| GPU / 出图 | `card0`=display-engine（KMS 出图），`card1`=Mali（`renderD128`），GL 走 mesa panfrost | 4K 组合成会吃掉 CPU；能 DPU 缩放就别用 GL 放大 |
| 温度 | 4 路 thermal zone，常驻 52–54℃ | 无风扇，长跑软解会顶到降频，别用软解当常态 |
| 系统 | `7.2.12-x98`（本机自编译，覆盖 `/boot/zImage`） | 换内核只换 zImage，**不是 `/boot/Image`** |
| DRM master | 同一时刻**只有一个** client 能当（`drmSetMaster`，被抢就 `EACCES`） | 截图/缩放探针/改模式都要它；抢不到就是 `EACCES`，不是「屏幕坏了」 |
| 缺什么 | **没有 `drm-setmode`**（只有 `/usr/local/bin/display-adapt`） | 121 上那套 `drm-setmode --list/--set` 操作在本机不存在，改模式走 `display-adapt` 或重启 |

## 2 一个 socket 一个 app（本机唯一 IPC 协议）

**没有 D-Bus、没有 X11、没有 HTTP 内部的 RPC 框架**。每个长期 app 自己挂一个 unix socket，
协议统一是**写一行 JSON、读一行 JSON，写完半关，读到期 EOF**（mpv 例外，它是原生 JSON IPC，带 `request_id` 回包）。
这是全机最重要的一条：**要操作某个 app，别去点像素，去发 socket**。

| app | socket | 谁在跑 | 能干什么 |
|---|---|---|---|
| desktop（启动器/文件管理器/看图） | `/tmp/desktop-automation.sock` | `desktop.service` | `ping list state brief digest click key call` |
| keybd（遥控键闸门） | `/tmp/keybd.sock` | `keybd.service` | `state apps key focus reload rescan learn` |
| reader（EPUB/TXT 阅读器） | `/tmp/native-reader-automation.sock` | 懒起 | `ping state page click call list` |
| player（视频，play.sh + mpv 内核） | `/tmp/play.sock` | 懒起 | `ping state pause resume seek` |
| music（mpv 音乐） | `/tmp/m.sock` | 懒起 | mpv IPC：`set_property pause/volume/playlist-pos`、`script-message music-select/music-lyric` |
| 语音 | `/run/asrd.sock`、`/run/ttsd.sock`、`/run/ocrd.sock` | `asrd/ttsd/ocrd.service` | 常驻 daemon，别再 spawn 一个 whisper 进程 |

- **懒起是常态**：socket 不在 ≠ 坏了。desktop.service 是常驻的；reader/player/music 由桌面或 shell 拉起，
  用完就退。判断「在线」用 `/api/backends`（含 `probe`），别 `ls` 猜。
- **谁持有屏幕**：KMS 只有一条主平面，同一时刻只能一个 app 出图（`busy=true` 时 desktop 的
  `screen.app=external`）。要抓屏必须在桌面时段；外部 app 在跑时抓屏会 503 或只能拿 grabplane 的旧平面。
- **键位归属**：真遥控的键**先**被 `keybd` 独占读走，按「前台是谁」翻成动作（`/opt/keybord/apps/*.lua` 的
  `detect()+map+run()`）。所以「发一个按键」有两条等价路：`POST /api/keybd {"cmd":"key","name":"RIGHT"}`，
  或直接 `POST /api/desktop {"cmd":"key","name":"RIGHT"}`（desktop 在线时）。坐标点击是最后手段。
- **keybd 只认 6 个前台**：`/opt/keybord/apps/` 下有 `desktop browser reader player music shell`；新 app 不加
  一个 `apps/<name>.lua`（`detect()+map+run()`）就收不到遥控键，键会漏给桌面当方向键。
- **`/api/box` 里 keybd 可能 `online:false / connection refused`，但 `/tmp/keybd.sock` 明明在**：这是 keybd
  的 accept 卡住或刚重启。别据此判断遥控坏了——先 `systemctl restart keybd` 再 `POST /api/keybd {"cmd":"state"}`。

## 3 HTTP 面（OpenResty，Lua，无业务逻辑）

| 端口 | 文件 | 内容 |
|---|---|---|
| 8080 | `site-setup.conf` | **盒子控制面**：`/api/<backend>` → `api.lua` → `bridge.lua` 转发到上面那些 socket；`/api/state|key|models|health`（setup.lua）、`/qr_code`（配网二维码） |
| 8081 | `site-remote.conf` | H5 遥控页 `/opt/remote/www`：`/api/state|key|media|send|feed`、`/shot.png`、`/qr.png` |
| 8765 | `lite-serve.service` | lite 自己的常驻 agent（0.0.0.0:8765，`/health` 回 `{queued,busy,live}`），手机/微信派活用 |
| 80 | `site-setup.conf` + `site-remote.conf` | **两个站点都同时监听 80**，即 `http://192.168.1.123/` 也能进控制面/H5 遥控；手机扫码配网用的是这个 |
| 8781 | `vfdd`（python3 `/usr/local/bin/vfdd`） | 前面板 SM1628 的自家 HTTP（时钟/滚动字），不是业务口，别改 |
| 7890 / 9090 | `mihomo` | 本机唯一出口代理（http+socks 7890、clash api 9090，`127.0.0.1`）。**进程 env 里没有 `http_proxy`**，要连外网得自己 `export https_proxy=http://127.0.0.1:7890` |

`bridge.lua` 的 `BACKENDS` 表 = 全机 app 注册表，**加 app = 加一行 `def(name,{sock,cmds,caps})`**，HTTP 立刻可用；
`caps` 做键名/点击 id 白名单，`/opt/remote/conf/bridge.policy` 挡 POWER/SLEEP/QUIT 这类关机器动作（默认 403）。
token：`/opt/remote/conf/bridge.token` **当前不存在 → 全放行**（只局域网，已知，后续补）；装上后外部必须带
`Authorization: Bearer <t>` 或 `?token=`。

```bash
curl -s localhost:8080/api/box                       # 全机快照：谁在线 + 焦点 + 在播
curl -s localhost:8080/api/backends                  # 每个口子能发什么（cmds/desc/proto）
curl -s -X POST localhost:8080/api/desktop -d '{"cmd":"click","id":"select.音乐"}'
curl -s -X POST localhost:8080/api/desktop/call -d '{"fn":"app.capture","args":{"path":"/tmp/a.png"}}'
curl -s localhost:8080/api/desktop/state             # 只读命令也吃 GET + query
```
只读命令（`ping list state brief digest apps`、mpv `get_property`）走 GET 也允许，其余必须 POST。

## 4 出图与截屏

- 全屏 app 一律 **KMSDRM**（SDL `SDL_VIDEODRIVER=kmsdrm`，无 X11 兜底）；`SDL_VIDEODRIVER=dummy` 可在
  无屏环境下跑逻辑（阅读器测试就这么干）。
- 硬解链路：`ffmpeg -c:v copy -f hevc | /opt/drm/v4l2hevc-aarch64`（meson-vdec + GLES 出图）；`/opt/drm/`
  下有一堆 `.bak-*`，**别删，回滚用**。`play.sh` 必须带 `PLAY=1`（漏了不报错，只是黑屏）。
### 截图：只用 `/root/shot.sh`（两台盒子共用）

```sh
/root/shot.sh /tmp/a.png     # 不给路径默认 /tmp/shot-HHMMSS.png，成功时打印路径
```

脚本在 `/root` 下，**121/123 同一份**（仓库源 `tools/shot.sh`，推上去即可）。
它是纯 shell，不建 lua、不依赖 lite，看懂下面三档就知道它为什么这么写。

**核心：grabplane 读的是「别人」的 fb**（`GETFB` + `PRIME_HANDLE_TO_FD`），必须自己持有
DRM master；master 在 desktop/player 手里时只会 EACCES。所以按「屏幕现在归谁」分档：

| 屏幕归谁 | shot.sh 怎么做 |
|---|---|
| desktop 在跑 | 走 `/tmp/desktop-automation.sock` 发 `call app.capture`（`SDL_RenderReadPixels` 读自己的 renderer，**不需要 master**） |
| 没有 app 占屏 | `grabplane /dev/dri/card0` 抓主平面 → 自己拼 PNG |
| 外部 app（player/reader）占屏 | 直接报错退出，**让那个 app 自己落盘**（它才是 master） |

**报错文本就是判据，两种病两种解法**：

| 报错 | 含义 / 下一步 |
|---|---|
| `没有活动 CRTC/fb`（退出码 3） | 根本没在出图（无 scanout，HDMI 也可能无信号）→ 先让 desktop/reader/player 上屏 |
| `EACCES`/`Permission denied`（退出码 4） | 有人在出图但 master 不在你手里 → 脚本会列出打开 `/dev/dri/card0` 的 pid+comm，找它要图 |
| `desktop 已交出显示器（外部 app 在跑）` | desktop 的 renderer 已 yield，它按设计拒绝代拍；此时看 holders 输出 |

**实测过的两档（2026-12-04）**：

- 第 1 档：121 desktop 在跑 → `app.capture` 出图 1920x1080 435 KB，全程没碰 master。
- 第 2 档：121 `systemctl stop desktop` 后 crtc=`(null)` 报「没有活动 CRTC/fb」(rc=3)；
  `chvt 2` 让 fbcon/console-wall 上屏后 grabplane 成功：`crtc=46 fb=48`、
  `fb 3840x2160 pitch=15360`（**pitch≠W*4**，正是逐行裁的意义）、PNG 5.5 MB。
  → 报 rc=3 时除了「没 app 出图」，也可能是**桌面停了但 VT 还没人接管**，`chvt 2` 一下即可。

**踩过的坑（都写进脚本了，别再踩）**：

- **121 原本没装 `grabplane-aarch64`**（只有 `/opt/drm/v4l2hevc-aarch64`），已从 123 拷过去
  （md5 `6ba8d52c…`，静态 aarch64）。两台盒子现在都是 6ba8d52c。
- **ffmpeg 编不出 PNG**：这机器的 ffmpeg 只有 `bmp/mjpeg/ppm/wbmp` 编码器，
  `ffmpeg ... out.png` 直接 `Encoder not found`。所以转 PNG 用 **python3 + zlib 手写**（标准库，无依赖）。
- **尺寸/pitch 不是常量**：`grabplane` 自己会打印 `fb 2560x1440 pitch=10240 bpp=32`，
  脚本按它解析；`pitch`（10240）≠ `W*4`（10240 恰好相等，换 1080p 就不等）时按行距逐行裁，
  别照抄旧 `shot.lua` 里硬编码的 2560/1440/10240——那个脚本只在 2560x1440@60 下正确。
- H5 的 `curl localhost:8080/shot.png`（`site-remote.conf:42` 的 `location = /shot.png`）是最外一层，
  外部 app 占屏时同样 503，**别拿它当探针**。
- **要抓「播放中」的真实画面帧**（判花屏/灰屏/分辨率不对）：见 `docs/playback.md` §9 ——
  播放中 crtc 会被切到片源分辨率（实测 1080p 片 → `1920x1080@30`，退出即回 2560x1440@60），
  且 grabplane 落的 PNG 是 rgba 且 `alpha=0`，**不 `format=rgb24` 丢掉 alpha 就是一张纯白**。
- **别用 `cat /sys/class/drm/card0-HDMI-A-1/status` 判能不能截**：这些盒子 HPD 会假报
  `disconnected`（电视开着也这么说）。`/api/box` 里 desktop 报的 `window 2560x1440 KMSDRM`
  是**上一次 commit 残留的模式**，也不是实况。

## 5 lite（本机 agent）

- 安装版在 **`/root/.local/share/lite`**（就这一套，`root` 的 `$HOME` 决定，不是 `/opt`），入口
  `/root/.local/share/lite/tools/lite`（`LITE_BIN` 已钉死在 systemd 里，别去 PATH 猜）。工作目录 =
  `/root/.local/share/lite/ws`（**这份 AGENTS.md 的所在**）。
- **全树四件事都在它下面，没有第二个落点**：`tools/`（`lite`/`lua.sh`/`serve_up.sh`/`build.sh`）、
  `bin/`（`asrd`/`ttsd`/`ocrd`/`asrctl`/`lite-rms`）、`lib/`（`libocr_simple.so`/`liblite_*.so`/`libmd4c.so.0`/
  `libz.so.1`/`sherpa/`）、`third_party/`（sherpa-onnx 二进制）。模型是唯一例外 → `/opt/models`（`LITE_MODELS`）。
- **不存在 `/opt/lite`**：那是早期盘位，123/125 都已迁到 `$HOME/.local/share/lite` 并删掉旧目录，谁再往 `/opt` 装谁改错地方——
  改之前先 `readlink -f $(which lite)` 确认。旧版本目录 `<LITE_HOME>.old-*`，别删，回滚用。
- **我们这边的脚本一律以它为准**（不是 lite 迁就我们）：`desktop/deploy/lite.sh` 的 `LITE_BIN`/`LITE_HOME`/
  `LITE_MEMDB_DIR`/`LITE_MEMORY_DIR`、`desktop/deploy/view.sh` 的 `cd …/lite/ws`、`desktop/tools/lite-send` 的
  `MEMLOCK`、`remote/check.sh` 的存在性检查、`tools/deploy-opt.sh` 推 AGENTS.md 的目标，全指这个树。
- 命令：`lite`（TUI）、`lite --once --json "prompt"`（单轮）、`tools/test.sh`（全量回归）、`tools/build.sh`、
  `tools/release.sh`（改 C 后必须走它）、`tools/serve_up.sh`（8765 常驻循环）。
- **改代码的地盘**：`helper/`（模型自造插件，按名即调）、`lua/`、`src/`（要过 `tools/test.sh`）、`ws/`（草稿/脚本）。
  改仓库文件用 `edit`/`write`，**不要 `sed -i`/`python` 改**。
- **同目录只允许一个写实例，锁在 memory_dir 而不是 `ws/`**：`lua/core/memory.lua` 把
  `mem.lock`+`mem.bin` 建在**当前工作目录**（`LITE_MEMORY_DIR` 优先）。所以真正那把锁是
  **`/root/.local/share/lite-serve/mem.lock`**（systemd 的 `LITE_SERVE_DIR`）——`lite.sh` 也把
  `LITE_MEMORY_DIR` 指向它，TUI 和 serve 抢同一把锁，谁能写只有一个。被占时报「pid N 占着」并退出码 3；
  只读查询用 `--readonly`。翻旧文档看到 `ws/mem.lock` 是过时的。
- 记忆：`ws/mem.bin`+`mem.idx`（私有）、`~/.local/share/lite/memdb/`（所有 agent 共享告示板，
  `lite --remember "..."` 可写、`lite --recall "..."` 可读，**不抢锁**）。存坑不存行号。
- 密钥：环境变量或 `/root/.env`，缺了报变量名，别写进仓库/日志。

### 5.1 同款盒子开箱即上岗（发布口径）

「刷完系统 + 装好 lite 就能干活」靠的是**三件套**，缺一样都得人肉补，所以它们跟这份文档一起发：

| 落地 | 来源（仓库） | 干什么 |
|---|---|---|
| `/root/shot.sh` | `tools/shot.sh` | 唯一截图入口（app 在出图让 app 拍，没人出图走 grabplane） |
| `/opt/drm/grabplane-aarch64` | `tools/chrome3/grabplane.c`（**现场交叉编译，仓库不放 ELF**） | 抓主平面原始帧，`shot.sh` 第 2 档 |
| `/root/.local/share/lite/ws/AGENTS.md` | `docs/x98h-AGENTS.md`（就是这份） | lite 起来自带的上下文：机器型号、服务、坑、命令 |

发布命令（仓库根目录，`tools/deploy-opt.sh` 自带）：

```sh
tools/deploy-opt.sh --host root@192.168.1.121 --bootstrap   # 同款盒子只补三件套，不碰它的 desktop/player
tools/deploy-opt.sh                                         # 123：全量清单 + 三件套 + 单元收尾
tools/deploy-opt.sh --check                                 # 只比对不动盒子（打印「待推」）
```

- `--bootstrap` = 只推 `shot.sh` / `grabplane` / `AGENTS.md`，并只校验这三样；**同款盒子（121 这种）
  桌面和播放器有自己一套，别整份清单拍上去**。全量发布留给 123（或全新空盒子）。
- grabplane 不在仓库里存二进制：`deploy-opt.sh` 用 `aarch64-linux-gnu-gcc -static -O2` 现场编
  （源 + 参数一致，产物与盒上那份逐字节相同 md5 `6ba8d52c…`），源比产物新才重编。
- 改完这份文档记得**两边都重推一次**，否则盒子上的 `AGENTS.md` 会落后于仓库（`--check` 会打出「待推」）。

## 6 常驻服务与开关

`desktop`（桌面/启动器，**唯一常驻出图 app**）、`keybd`（遥控闸门）、`vfdd`（前面板）、`vmoused`（uinput
虚拟指针）、`asrd/ttsd/ocrd`（语音三件套，模型在 `/opt/models`）、`openresty`（80/8080/8081）、`lite-serve`
（8765）、`mihomo`（代理）、`watchdog`（硬件看门狗，**别停**，停了要手工 `echo V > /dev/watchdog` 才不重启）、
`ssh`、`wx-detect`（微信窗口探测）。

- 起停一律 `systemctl start|stop|restart <unit>`；**不要 `pkill -f`**（会误杀同名字的其他进程）。
- 拉了新 app 后：`systemctl restart desktop`（或该 app 自己的 `box-launch.sh`），再 `curl localhost:8080/api/backends` 验证。
- 改了 openresty 配置/`bridge.policy`/token：`systemctl reload openresty`（不是 restart）。

## 7 硬件与坑

1. **显示只有 2560x1440@60 一种稳定模式**，改分辨率请先确认 HDMI 线/电视支持，否则黑屏且无法远程恢复。
2. 截图一律 `/root/shot.sh`（121/123 共用，见 §4）。**别临时写 lua/ffmpeg 一把梭**：`shot.lua` 尺寸硬编码
   且逐字节循环慢，「ffmpeg 没有 png 编码器」这两个坑已经踩过了。master 在 app 手里就让 app 拍，别抢。
3. 音频走 `/opt/player/audio-*.sh`（HDMI / USB 声卡两类），静音排查先看这些脚本的 `amixer` 参数。
   本机 5 张卡（`cat /proc/asound/cards`）：**0** H616 codec、**1** HDMI、**2** UACDemoV1.0（全速 USB，
   音质差）、**3** LC2100（高速，默认拿它出声）、**4** 摄像头自带麦。选设备用卡号，别用名字子串。
4. NAS 路径是 **WebDAV 上的绝对路径**（如 `/sata11-18072858035/av/x.mp4`），不是本地挂载点；`-n` 只看解析。
5. 微信（`/opt/wechat`，Windows 版 wine 打包）只用于「文件传输助手」派活，`wechat_watch` 默认全收文本，
   **图片/文件/视频不处理**。别去 OCR 它的窗口当自动化用，慢且脆。
6. 时间/时区不对会让日志和记忆排序乱掉：`timedatectl` 确认 `Asia/Shanghai`。

## 8 干活顺序（给没上下文的 agent）

1. `curl -s localhost:8080/api/box` — 一眼看清谁在线、屏幕被谁占、在播什么。
2. 要动哪个 app，先 `curl -s localhost:8080/api/<app>` GET 拿 `state`，再决定发什么 POST。
3. 改代码：`read` → `edit` → 跑该项目的自测（`/root/.local/share/lite/tools/test.sh` 或 app 自带的 `--selftest`/`-n`）。
   改 C（`src/`）**必须** `tools/build.sh`，改完 `tools/release.sh` 才进 `/root/.local/share/lite`；直接改 `/root/.local/share/lite` 会被下次 release 覆盖。
4. 结论标来源：读代码得 `[static]`，实跑验证过 `[verified]`。**没验证的别说成验证过**。
5. 收尾：坑写进这份文档或 `remember`（跨会话仍成立、重踩成本 > 记录成本才记），别写「我做了啥」的流水账。

# 常驻兜底（盒端 systemd 现场文件）

盒子上有两个「底座」服务，都必须常驻：

- **desktop** —— 屏幕底座，唯一占 KMS 的进程；
- **keybd** —— 遥控/键盘派发底座，`GRAB=1` 独占 `event*`。它躺了的表现不是黑屏，
  而是**屏幕好好的但遥控一点反应都没有**（按键日志里全是 `focus=reader[...]` 之类的
  错派发，或者干脆没有 press）。

`Restart=always` 只管进程崩，管不到下面三种：

1. 有人 `systemctl stop` 过 —— systemd 认为这是显式意图，不会自己起来；
2. `StartLimit` 打满后服务变 `failed`，之后再也不重启；
3. 迁移脚本 stop 了桌面，自己却被 Ctrl-C / 报错打断。

所以加一层 timer 每 10s 纠正一次，外加两份 drop-in 把启动限制/超时放宽。

## 文件与落点

| 仓库文件 | 盒子落点 |
| --- | --- |
| `desktop-resident.conf` | `/etc/systemd/system/desktop.service.d/resident.conf` |
| `keybd.service` | `/etc/systemd/system/keybd.service` |
| `keybd-resident.conf` | `/etc/systemd/system/keybd.service.d/resident.conf` |
| `keybd-pathfix.conf` | `/etc/systemd/system/keybd.service.d/pathfix.conf` |
| `resident-heal.sh` | `/usr/local/sbin/resident-heal.sh`（`chmod +x`） |
| `resident-heal.service` | `/etc/systemd/system/resident-heal.service` |
| `resident-heal.timer` | `/etc/systemd/system/resident-heal.timer` |

装完 `systemctl daemon-reload && systemctl enable --now resident-heal.timer`。
（旧名 `desktop-heal.{sh,service,timer}` 已废弃，装新的时先 `disable --now` 再删。）

## drop-in 为什么这么写

桌面（`desktop-resident.conf`）：

- `Restart=always` + `RestartSec=2`：崩了 2s 内回来。
- `StartLimitIntervalSec=0`：HDMI 重新锁信号、NAS 暂时不在这类情形会连续失败几次，
  不能让 5 次/10s 的上限把服务永久打成 `failed`。
- `TimeoutStartSec=150`：原来继承默认 10s，而 `ExecStartPre=/usr/local/bin/wait-nas 40`
  要等 40s —— NAS 不在时第 10 秒就被 systemd 砍掉，永远走不到 `wait-nas` 自己放行。

遥控（`keybd-resident.conf`）：

- `StartLimitIntervalSec=0`：遥控器反复重连/学码失败不能把它永久打成 `failed`。
- `TimeoutStopSec=20`：它握着一批 `event*` 的独占 fd，停的时候要来得及
  `EVIOCGRAB(0)` 放掉，否则下一任（含重启后的自己）收不到键。

## 遥控/键盘（keybd）：单元以前只在盒上手写（2026-12-04 收编）

`keybd` 是**所有交互的第一入口**：遥控器红外（`sunxi-ir`/`meson-ir`）、USB
2.4G 遥控的键盘/Consumer Control 几个 event 节点全被它 `EVIOCGRAB` 独占，
再由 `desktop/core/automation.lua` 按焦点窗口派发成 `nav.ok` / `nav.back`
这类动作。它躺了的现象特别容易认错——**桌面照常出图、鼠标也能动，就是遥控
一个键都不灵**，而且没有任何东西报错。

以前它的单元只在盒上手工写了一份，仓库里只有一个 `keybd-resident.conf`
drop-in，后果是：

- 123 那份 `keybd.service` 连 `[Install]` 段都没有，`enable` 实际靠一条残留软链
  （`/etc/systemd/system/multi-user.target.wants/keybd.service`）撑着；
- 换盒子、或者单元被谁覆盖一次，就永久变 `inactive`——我这次接手时 123 已经是
  `inactive (dead)` 二十多分钟，`enabled` 却显示正常，光看 `is-enabled` 查不出来；
- 121 上多一个 `pathfix.conf`、123 上多一个 `resident.conf`，两边 drop-in 不一致。

收编后：单元以 121 上那份为准入库（带 `[Install] WantedBy=multi-user.target`），
两个 drop-in 都进仓库，`tools/deploy-opt.sh` 的 MANIFEST 落这三个文件，
`ensure_units` 把它纳入 `enable` + 起不来自动 `start` 的名单。

```sh
# 手动装（deploy-opt.sh 会做同样的事）
install -d /etc/systemd/system/keybd.service.d
install -m 644 desktop/deploy/keybd.service        /etc/systemd/system/keybd.service
install -m 644 desktop/deploy/keybd-resident.conf  /etc/systemd/system/keybd.service.d/resident.conf
install -m 644 desktop/deploy/keybd-pathfix.conf   /etc/systemd/system/keybd.service.d/pathfix.conf
systemctl daemon-reload && systemctl enable --now keybd
```

两个坑：

1. **`ExecStart` 是两个绝对路径**（`/usr/local/bin/luajit` + `/opt/keybord/keybd.lua`），
   少一个就是 `203/EXEC` 的 `failed`，比 `inactive` 更难缠（`Restart=always`
   每 2s 撞一次）。所以 `ensure_units` 里加了一条守卫：这两个文件不齐就跳过
   `keybd`，只落文件不 enable。
2. **它不握 `/dev/dri/card0`**，只抓 `/dev/input/event*`。`play.sh` 的 `drm_sweep`
   是按「谁开着 card0」杀的，所以起播不会误杀它，不用给它加白名单。

自查：`systemctl is-active keybd`，再看 `/tmp/keybd.log` 尾巴应当是每个 event
节点的 `open ... grab=true` 加一行 `ready learn=false grab=true dispatch=exec`；
`NRestarts` 一直涨说明 event 设备在反复掉线（多半是 USB 供电）。

## resident-heal.sh 的让路约定

用法 `resident-heal.sh [服务名...]`，缺省 `desktop keybd`。

- `touch /run/desktop-hold`：**屏幕相关部分完全不插手**。做迁移、手工接管、
  跑全屏测试时，stop 之前 touch，用完 rm。成对使用，忘了 rm 就再也拉不起来。
  keybd 不受它影响 —— 它不占屏，停了遥控就废了。
- `touch /run/keybd-hold`：手工学码/改键位时用，heal 不碰 keybd。
- **播放链在跑时整段不插手**：`/tmp/play.desktop.stopped` 存在，或 `play.sh` /
  `v4l2hevc` 进程活着，就直接 `exit 0`。这条是 2026-12-14 补的，堵两个坑：
  一是 `play.sh` 先 `stop desktop` 再让播放器抢 master，中间约 1s 空窗，timer 撞进去
  会把桌面拉起来抢 master（「快进就崩」复发）；二是 `play.sh`/播放器走 `setsid`，
  PPID=1，会被下面的孤儿逻辑当成残留，播满 `ORPH_GRACE` 就 `kill -9`。
- KMS（`/dev/dri/card*`、`render*`）被别的程序占着时先不动 —— 那通常说明有人正在用屏。
  只有 PPID=1 且持续超过 `ORPH_GRACE`（默认 90s）才当孤儿 `kill -9`，
  避免把正常播放/测试打断。`kmshold` 的常驻 `sleep` fd 在扫描里已白名单跳过。
- 状态自己也在保护自己：`active|activating|reloading|deactivating` 一律不插手。

日志：`/var/log/resident-heal.log`（每次插手一行，含原因和孤儿杀灭记录）。

## 验证过（2026-11-19）

keybd：

- `systemctl stop keybd` → 7s 被 heal 拉起（Restart=always 管不到 stop，说明 heal 生效）；
- `kill -9` 主进程 → 3s 新 PID；
- 重启后 `GRAB` 恢复（5 个 `event*` fd），`ctl state` 认得 `focus=desktop`；
- `touch /run/keybd-hold` + stop → 13s 仍 `inactive`；`rm` 后 11s 恢复；
- `StartLimitIntervalUSec=0`、`TimeoutStartUSec=20s`、`TimeoutStopUSec=20s`。

桌面（沿用上一轮）：

- `kill -9` 主进程 → 2s 自动重启；
- 手动 `systemctl stop desktop` → 第 8s 被 heal 拉起；
- `touch /run/desktop-hold` 后 stop → 14s 仍 `inactive`；`rm` 后 8s 恢复。

## 还没管的

`keybd` 的「活着但派发错」：app 崩了留孤儿（PPID=1）但 socket 还在 `ping` 得通，
`detect()` 会把它当成前台，遥控全被吞掉。目前靠人 `kill -9` 孤儿解决。
根治要给 `apps/*.lua` 的 `detect()` 加一条：PPID=1 或 `state` 超时就降级/跳过。

## 桌面本体 + 浏览器（2026-11-27 补齐的落点表）

仓库里 `desktop/` 与 `keybord/` 是**盒上现场文件的完整副本**，不是节选。改动前先在这里
`scp x98h:/opt/desktop/<f> .` 拉一遍，避免用旧版盖掉盒上的修复（`main.lua` 的
`local toast` 前向声明和 `ev.key.sym`、`core/hotplug.lua` 的 `opendir/readdir` 取法，
盖错会分别导致「首页图标刷不出来」和「U 盘永远扫不到」）。

| 仓库文件 | 盒子落点 |
| --- | --- |
| `desktop/*.lua`、`desktop/core/`、`desktop/ui/`、`desktop/ffi/`、`desktop/tools/` | `/opt/desktop/` 同名 |
| `desktop/assets/icons/*.png` | `/opt/desktop/assets/icons/`（`browser` 256、`wechat` 512、`usb`/`host`/`nas` 256） |
| `desktop/assets/browser-home.html` | `/root/browser-home.html`（浏览器首页卡片，配置里是绝对路径 `file:///root/browser-home.html`） |
| `desktop/tools/cdp.py` | `/root/cdp.py`（调 9222 的 CDP 小工具；页面线程卡死时 `Runtime.evaluate` 会超时，判活先看 `curl 127.0.0.1:9222/json/list`） |
| `desktop/deploy/desktop.service` | `/etc/systemd/system/desktop.service`（含 `XDG_RUNTIME_DIR=/run/user/0`、`LIBSEAT_BACKEND=seatd`，cage/sway 缺前者立即 exit 1） |
| `desktop/wechat.conf` | `/opt/desktop/wechat.conf`（微信专用 **sway** 配置：**不写死 `mode`**，用 output 的 preferred（123=2560x1440 / 121=3840x2160）+ 壁纸 `bg … fill` + 全窗口 floating + `exec bin/wx-run.sh`（微信常驻，退了就地重拉；连续 10 次拉不起来才 `swaymsg exit` 回桌面）） |
| `desktop/bin/wx-layout.lua` | `/opt/desktop/bin/wx-layout.lua`（`chmod +x`；**LuaJIT + FFI 直连 sway 的 i3-ipc socket**，零子进程——老 `.py` 每条命令 fork 一次 `swaymsg`。按窗口尺寸分流：小窗=登录页 → `fullscreen disable` + 按自身尺寸居中，大窗=主界面 → `fullscreen enable`。不 resize。`--dry` 只判定不下发） |
| `desktop/assets/wallpaper.png` + `wallpaper.bgra` | `/opt/desktop/assets/` 同名（默认壁纸 2560x1440，两份同图：`.bgra` 是 fbwall 贴 `/dev/fb0` 的裸像素 14.7MB，`.png` 是 swaybg 的背景图 6.0MB。**两张都入库**，部署直接推，不再靠盒上手放；换壁纸时 png 用 `desktop/tools/bgra2png.py` 从新 bgra 重生成，两张一起提交） |
| `keybord/*.lua`、`keybord/apps/`、`keybord/keys/`、`keybord/maps/` | `/opt/keybord/` 同名 |
| `desktop/deploy/view.sh` | `/opt/desktop/deploy/view.sh`（桌面上选中**脚本/源码/配置**按 OK 的那条路） |
| `desktop/deploy/fbtermrc` | `/root/.fbtermrc`（600，`font-names=mono`/`font-size=12`/7 on 0） |

### 「选中代码脚本按 OK」= 只投显示器，不走窗口

`config.lua` 的 `KIND.text`（sh/py/lua/c/js/cfg…，**故意不含 txt/md**，那是 ebook）命中后
走 `launcher:open_text` → `view.sh <file>`：桌面自己 `fbcon.hold()` + `suspend()` 让出 DRM
master，`view.sh` 把 `vtcon1/bind` 写回 1、停 `keybd`（它 EVIOCGRAB 独占 evdev，不停就没有
一个键进 tty）、`chvt 1`，再用 `openvt -w -f` 起 **fbterm**（自己 mmap `/dev/fb0` 画字，走
fontconfig 渲染 TTF，所以中文有字形）里跑 `vim -R -n`；退出（遥控「返回」= ESC → `:qa!`）时
解绑 fbcon、`keybd` 拉回来，桌面 `resume`。三处坑：`/tmp/view.pid` 单实例（否则两个 fbterm
叠在一帧上=重影）、**不生成临时 vimrc**（要盒上自己的 `~/.vimrc` + `~/.vim`，`-u NONE` 会退回
白底 8 色，fbterm 黑屏上几乎看不见）、内层 `sh` 里 `export TERM=fbterm`（fbterm 把子进程 TERM
改回 linux，只有 8 色，oceandeep 会被降级）。

依赖：`vim`、`fbterm`、`openvt`、`chvt`、`~/.fbtermrc`、`~/.vimrc`、`~/.vim/{backup,swap,undo}`、
`/sys/class/vtconsole/vtcon1/bind` 可写。前四个是 apt 包（`deploy-opt.sh` 的 `ensure_vim`
只报不装），后三个由清单/`ensure_vim` 推。123/125 上这套都实测通；125 若 `~/.vimrc` 缺，
打开脚本会白底浅色看不清。

`keybord/apps/browser.lua`（order=25）是浏览器前台时的按键表：方向/ENTER 走 uinput 直通，
`BACK/ESC` 不在首页时合成 `KEY_BACK(158)` 让 chromium 后退、已在首页时收浏览器并
`systemctl restart desktop`，`MENU/C-3/STOP/EXIT` 直接退出。

部署后校验（都别靠肉眼看屏幕）：

```sh
systemctl restart desktop && sleep 3
ls -l /proc/$(systemctl show -p MainPID --value desktop)/fd | grep dri   # 有 /dev/dri/card0
curl -s --max-time 4 127.0.0.1:9222/json/list | grep title               # 浏览器活着才通
```

## 微信（盒子的主入口）：三件不同的东西，别混

微信是盒子最重要的入口——「人手在屏幕上点一下」的需求几乎全落在它身上。
它由**三件互不替代**的东西组成，形态不同、拉起方式不同、躺了的症状也不同，
混在一起理解就会排错排歪：**一个是跑完就退的命令，两个是各自攥着一个内核资源的常驻服务。**

| # | 是什么 | 形态 | 仓库文件 → 盒上落点 | 谁拉起 | 躺了的现象 |
| --- | --- | --- | --- | --- | --- |
| ① | 操作层 `wx.lua` | **一次性**，跑完退出 | `desktop/bin/wx.lua` → `/opt/desktop/bin/wx.lua` | 人 / 别的脚本，直接 `luajit …` | 没有先兆（它本来就不该常驻）。只在被调用的那一刻报错 |
| ② | 输入底座 `vmoused` | **常驻**，独占 `/dev/uinput` | `desktop/bin/vmoused.lua` → `/opt/desktop/bin/vmoused.lua`<br>`desktop/deploy/vmoused.service` → `/etc/systemd/system/vmoused.service` | systemd，`Restart=always` | `wx.lua` 每条动作都卡到超时 / 点不动——它等的队列没人吃 |
| ③ | 新消息检测 `wx-detect` | **常驻**，只读 `-wal` | `desktop/bin/wx-detect.lua` → `/root/wx-detect.lua`<br>`desktop/deploy/wx-detect.service` → `/etc/systemd/system/wx-detect.service` | systemd + `ConditionPathExists` | 微信照常收发、面板一个字不出，**且没有任何单元报错** |

**只有 ② 和 ③ 是 systemd 单元。** ① 不是服务，`systemctl status` 永远查不到它，
别拿 `systemctl` 去找它、也别指望它常驻——它是「按一下做一件事」的入口：

```sh
luajit /opt/desktop/bin/wx.lua send "File Transfer" "hello"   # 搜会话 → 进会话 → 发消息
luajit /opt/desktop/bin/wx.lua open "File Transfer"           # 只进会话
luajit /opt/desktop/bin/wx.lua map                            # 打印当前坐标表
```

部署（三件一起装，缺哪件都会让另一件看起来「坏了」）：

```sh
install -m 755 desktop/bin/wx.lua       /opt/desktop/bin/wx.lua        # ① 一次性
install -m 755 desktop/bin/vmoused.lua  /opt/desktop/bin/vmoused.lua   # ② 常驻
install -m 644 desktop/deploy/vmoused.service /etc/systemd/system/
install -m 755 desktop/bin/wx-detect.lua /root/wx-detect.lua           # ③ 常驻
install -m 644 desktop/deploy/wx-detect.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now vmoused.service wx-detect.service
```

### 三者的关系是单向的，不是一条链

```
① wx.lua ──写指令行──> /tmp/vmouse.cmd ──> ② vmoused ──uinput──> 内核 ──> sway/微信
③ wx-detect ───inotify 读 message_*db-wal───> /run/x98h-vfd.sock ──> 面板 (vfdd)
```

- ① → ②：`wx.lua` 自己不建设备，只往 `/tmp/vmouse.cmd` 追一行，然后轮询队列排空
  才认为动作做完（`VM_CMD` 可覆盖）。所以 **② 不在时 ① 会安静地等到超时**，
  这是「点了没反应」的第一现场。
- ③ 和 ①② **完全无交集**：它不点鼠标、不抓屏、不读微信库内容，只盯两个
  `-wal` 的 body md5。所以「消息检测正常但发不出去」和「发得出去但面板不响」
  是两个独立故障，别互相印证。

### 排错顺序（两条路分开走）

**A. 发不出 / 点不动（① ② 这条）**

```sh
systemctl is-active vmoused                  # 先看 ②，它是唯一会让 ① 静默超时的东西
systemctl status vmoused --no-pager | head   # Restart=always 也会失败打满 StartLimit
ls -l /dev/uinput                            # 设备节点没了 vmoused 起不来
pgrep -af vmoused.lua                        # 应当恰好一条
tail -20 /tmp/vmouse.cmd                     # 队列堆着不动 = 没人吃（② 挂了）
```

**B. 收消息不通知（③ 这条）**

```sh
systemctl status wx-detect --no-pager | head # 注意 conditions，不是 active/failed
tail -5 /tmp/wx-detect.log                   # 期望 start watching 2/2 files
pgrep -af wx-detect.lua                      # 应当恰好一条，多一条＝残留双报
```

`condition failed` 是 ③ 独有的坑：换微信号、库里还没有 `message_0.db-wal` 时它
**不启动也不报错**，见下面「微信新消息检测」一节。

### 另外几个跟着微信跑、但不常驻的

- `wx-layout.lua` —— 由 `wechat.conf` 的 `exec` 拉起，跟 sway 同生共死（摆窗口：
  登录页居中、主界面全屏）。它躺了是「微信窗口摊成小方块」。
- `wx-login.lua` —— 手动执行的登录状态机（认 QR / LOGIN / MAIN），**目前没有
  任何地方自动调它**，需要时自己 `luajit /opt/desktop/bin/wx-login.lua --json`。
- `wx-calib.lua` —— 校准工具，跑一次写
  `/opt/desktop/deploy/wx-map.lua`，后者被 `wx.lua`、`wx-calib.lua` 共同 `dofile`。

## 微信的合成器依赖（sway，2026-11-27 起）

微信不属于模式 A（自己拿 master），它要在合成器里跑，所以**盒上必须装合成器包**：

```bash
apt-get install -y -q sway
# 实装：sway 1.10.1-2、swaybg 1.2.1-1+b1 (automatic)、libjson-c5 (automatic) —— 只多 3 个包
# 复用已有：libwlroots-0.18 0.18.2-3、seatd 0.9.1-1（须 active）、dbus-daemon→dbus-run-session、python3
# 用不上：xwayland（配置里 xwayland disable，它是装 cage 时被拽上来的）
```

`desktop/config.lua` 的判断是 `exists("/opt/wechat/wechat") and exists("/usr/bin/sway")`：
**有 sway 走 sway，没有就静默回退 `cage` 老路径**（不报错、不提示，只是窗口又贴回左上角、没有壁纸）。
所以「微信窗口居中 + 壁纸」这套失效时，第一件事是查 `which sway` 与 `dpkg -l sway`。

装完必须确认三件事，缺一个 sway 起不来（微信黑屏/直接掉回桌面）：

```bash
apt-get install -y -q sway
systemctl is-active seatd || systemctl start seatd     # enabled ≠ active！装完且 enabled 也可能没跑
systemctl is-enabled seatd                              # 要 enabled，否则重启后又没了
systemctl show -p Environment desktop | tr ' ' '\n' | grep -E 'XDG_RUNTIME_DIR|LIBSEAT_BACKEND'
```

- `seatd` 没跑 → sway 拿不到 DRM master，日志里 `wl_display` 直接失败；
- 缺 `XDG_RUNTIME_DIR=/run/user/0` → sway/libseat 立刻退（`desktop.service` 里已带，改完记得 `daemon-reload`）；
- 121（电视 3840x2160）上位的就是这条：seatd 装了但没 active，只报 `sway: cannot open display` 之类，`desktop.log` 里微信那条 `stopped:user`。修完 `wx-layout.lua` 按 4K 算中心 `1280,720`，和 123 的 `640,360` 是同一套数学。

回退：`apt-get remove --purge sway swaybg`，`cage 0.2.0-2` 仍在机器上，配置不用动。
完整包清单/落点/坑见 `../../chrome.md` §16.3.1。
## display-adapt 与 desktop 的 job 死锁（2026-11-28 实修）

`display-adapt.service` 是 `Type=oneshot` + `Before=desktop.service`，脚本在「当前模式 ≠ EDID 首选」
时会自己 `systemctl stop desktop` → `drm-setmode` → `systemctl start desktop`。而 desktop 的 **start job**
按 `Before=` 必须等 display-adapt 脚本退出 —— 脚本同步等 start job 完成，**脚本等 job、job 等脚本**，
`systemctl list-jobs` 里就摆着 `display-adapt start running` + `desktop start waiting`，屏幕一直黑。
`resident-heal` 每 10s `start desktop` 也永远拉不起来，`ExecMainStatus=15` 只是 display-adapt 自己
`stop desktop` 发的 TERM，不是崩溃。

修法（盒上已生效，脚本第 112 行）：

```bash
systemctl --no-block start desktop      # 原：systemctl start desktop
```

`--no-block` 只入队不等待，脚本立刻退出、`Before=` 解锁，job 自己跑完。
`stop desktop` 那步不用改：实测（1280x720 → 3840x2160@60）全链路 rc=0、无残留 job。

死锁已经发生时：

```bash
systemctl list-jobs                      # 看到 desktop start waiting 就是这个
kill -TERM $(pgrep -f 'systemctl start desktop')   # 只杀卡住的同步 start
systemctl reset-failed desktop
systemctl --no-block start desktop
```

另注：脚本 `pref()` 取的是 `drm-setmode --list` 里 `[preferred]` 那行的**带刷新率**值
（`3840x2160@60`），所以 `same_mode()` 能把 `3840x2160@24` 判成不一致并修正过来；
只写 `3840x2160` 会让它以为已经对了，桌面就长期停在模式表首项 @24（滑动发涩）。
修正成功后脚本会 `rm -f /run/display-adapt.tried`，跳过逻辑不会粘住；但要手动重试先删这个文件。

## 音乐 app 的三个文件（2026-11-29 补脚本）

`/root/music.sh`、`/root/pl-osd.lua`、`/root/gen-music-playlist.lua` 一直是手工 scp 的，
仓库里**没有任何安装脚本覆盖它们**。2026-11-29 就丢过一次 `pl-osd.lua`，症状误导性很强：

- 音乐照常播、频谱照常动（mpv 本体没问题），
- 但**播放列表 OSD、选歌光标、歌词全没了**（`music.sh` 的 `--script=/root/pl-osd.lua`
  指向不存在的文件，mpv 只打一行 warning 就继续跑）。

现在一条命令可复现：

```sh
desktop/deploy/install-music.sh              # 三个都推
ONLY=pl-osd desktop/deploy/install-music.sh  # 只补丢的那个（music|pl-osd|gen）
HOST=192.168.1.121 desktop/deploy/install-music.sh
```

脚本会先把盒子上的旧文件留成 `<文件>.bak`，推完用盒上的 `luajit`（在 PATH 里，
`/usr/local/bin/luajit`）过 `loadfile` 语法检查、`sh -n` 查 `music.sh`。
回滚：`ssh root@x98h 'mv /root/pl-osd.lua.bak /root/pl-osd.lua'`。

| 仓库文件 | 盒子落点 | 权限 |
| --- | --- | --- |
| `desktop/deploy/music.sh` | `/root/music.sh` | 755 |
| `desktop/deploy/pl-osd.lua` | `/root/pl-osd.lua` | 644 |
| `desktop/tools/gen-music-playlist.lua` | `/root/gen-music-playlist.lua` | 755 |

## 微信新消息检测（wx-detect，2026-12-01 起是常驻服务）

**部署时必须装，漏了的表现是「静默」**：微信照常收发，面板毫无反应、也不会报错——
没有任何单元失败，只是那条 inotify 监听根本不存在。

| 仓库文件 | 盒子落点 | 权限 |
| --- | --- | --- |
| `desktop/bin/wx-detect.lua` | `/root/wx-detect.lua` | 755 |
| `desktop/deploy/wx-detect.service` | `/etc/systemd/system/wx-detect.service` | 644 |

```sh
install -m 755 desktop/bin/wx-detect.lua        /root/wx-detect.lua
install -m 644 desktop/deploy/wx-detect.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now wx-detect.service
```

它**只是 inotify 监听 + 往 vfdd 推一行字**，不占屏、不抓图、不做 OCR、不碰 D-Bus
通知（微信 4.x 根本不发 `org.freedesktop.Notifications`，见 `../../x98h.md` §18.1）。

实现是 **LuaJIT + FFI，零 Python/零子进程**：`inotify_init1/inotify_add_watch` 走
libc，`poll` 等事件，`open+lseek+read` 取 body，md5 走 `libcrypto.so.3` 的 `MD5()`
（与 python `hashlib.md5` 对同一文件逐字节一致，已交叉验证），面板那截自己
`AF_UNIX/socket/connect/send/recv`。运行时依赖只有 PATH 里的 `luajit` 和
`/lib/aarch64-linux-gnu/libcrypto.so.3`——后者由 openssl 带进来，`luajit -e
'require("ffi").load("libcrypto.so.3")'` 能加载即可。

依赖与硬编码，换机/换号时必须一起改：

- `wx-detect.lua` 里的 `BASE = "/root/xwechat_files/<wxid>/db_storage/message"`
  （也可用环境变量 `WX_BASE` 覆盖，`WX_LOG/WX_STATE/WX_EVENTS/WX_VFD` 同理，
  `WX_EXTRA` 可追加监听文件——自测时把 `WX_BASE` 指向 `/tmp` 里的副本，
  **绝不要拿真实 WAL 做 body 变化实验，写它就是损坏微信库**），
  以及 `wx-detect.service` 里的 `ConditionPathExists=…/message/message_0.db-wal`。
  换微信号后这两处路径都要跟着改，否则服务因条件不满足而**静默不启动**（
  `systemctl status` 只显示 `condition failed`）。
- 面板那半截依赖 `vfdd.service` 活着（`/run/x98h-vfd.sock`）。vfdd 不在时检测照常
  跑、日志照常写，只是推面板静默失败——所以「日志有 `new message` 但面板没字」先查 vfdd。
- 首次启动必须先有库文件；全新盒子在微信登录过之前不该装这个服务。

验证（别靠肉眼看屏幕）：

```sh
systemctl is-enabled wx-detect.service && systemctl is-active wx-detect.service
tail -5 /tmp/wx-detect.log        # 期望 start watching 2/2 files / baseline body hashes recorded
# 想立刻看到进程形态：pgrep -af wx-detect.lua 应只有一条 luajit（多一条＝有残留）
```

`touch` 一下真实的 `message_0.db-wal`（只改 mtime，安全）应当只落一行
`event(s) settled but body unchanged (checkpoint) -> ignored`——既不误报，也证明
watch 和 body 读取都活着。

`watch + ...` 只有 2 行（`message_0.db-wal`、`message_fts.db-wal`）。**主 `.db` 故意不监听**：
checkpoint 会把 WAL 的页真拷进主库，`<db,db>` 事件会紧跟 `<wal,wal>` 10 秒后到，
把一条消息数成两条。只认 `-wal` 的 body 变化，一条消息 `n` 只 +1。

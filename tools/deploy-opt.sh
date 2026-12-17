#!/bin/sh
# deploy-opt.sh — 把仓库里的小文件部署到盒子（123）的 /opt，并做一遍健康检查。
#
# 用法：
#   tools/deploy-opt.sh                 # 推 + 校验
#   tools/deploy-opt.sh --check         # 只比对，不动盒子
#   tools/deploy-opt.sh --verify-only   # 只跑健康检查
#   tools/deploy-opt.sh --host root@IP  # 换目标（默认 root@192.168.1.123）
#   tools/deploy-opt.sh --bootstrap --host root@IP
#                                       # 只推「lite 上岗三件套」：/root/shot.sh、
#                                       # /opt/drm/grabplane-aarch64、/root/AGENTS.md
#                                       # （+ /root/display.md，AGENTS.md 里点名要 read 的）
#                                       # 给同款盒子补自举，不碰它的 desktop/player
#
# 设计：
#   - 仓库是唯一源头；盒上当前的版本已回收进仓库，重复跑应当 0 变更。
#   - 先 scp 到同目录的 .new 再 mv，避免推到一半断线留下半个文件。
#   - 只覆盖清单里的文件，不碰 /root/.local/share/lite 运行时数据、models、memdb、xwechat_files。
set -u

HOST=root@192.168.1.123
MODE=deploy
BOOT=0
while [ $# -gt 0 ]; do
	case "$1" in
	--check) MODE=check ;;
	--verify-only) MODE=verify ;;
	--bootstrap) BOOT=1 ;;
	--host) shift; HOST=$1 ;;
	-h|--help) sed -n '2,15p' "$0"; exit 0 ;;
	*) echo "未知参数: $1" >&2; exit 2 ;;
	esac
	shift
done

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHANGED=0
FAILED=0

# 连接复用：一次部署要发上百条 ssh（清单远端 md5 一条、自举件各 3 条、unit/服务
# 探针十好几条、校验里逐个 systemctl status + md5sum …）。建连约 0.35s，加起来
# 就是两分钟纯握手 —— 跟推了多少字节毫无关系。开一条 ControlMaster 后第一条付
# 建连费，其余全走本地 socket（每条 ~10ms），退出时拆。
CTL=/tmp/.deploy-ctl-$(id -u)-$(printf '%s' "$HOST" | tr -c 'a-zA-Z0-9' _)
ssh() {
	command ssh -o ControlMaster=auto -o ControlPath="$CTL" \
		-o ControlPersist=60 -o ConnectTimeout=10 "$@"
}
scp() {
	command scp -o ControlMaster=auto -o ControlPath="$CTL" \
		-o ControlPersist=60 -o ConnectTimeout=10 "$@"
}
trap 'command ssh -O exit -o ControlPath="$CTL" "$HOST" >/dev/null 2>&1; rm -f "$CTL"' EXIT

# 本地路径:远端路径:权限
MANIFEST="
desktop/deploy/lite.sh                          /opt/desktop/deploy/lite.sh                       755
desktop/tools/direct-env.sh                      /opt/drm/direct-env.sh                            755
desktop/run.sh                                  /opt/desktop/run.sh                               755
# 阅读器（/opt/reader）—— 以前清单里只有 box-display.sh 一个文件，等于「阅读器
# 没部署」：桌面书架点进去、remote 派发、native-reader 全都没有。lua 树 + 启动
# 壳 + 遥控映射 + 示例书一起推；二进制（build/native-reader 与它依赖的 .so）走
# ensure_reader，字体与图标走 ensure_reader_assets（37M，盒上不该每次重推）。
reader/box-display.sh                           /opt/reader/box-display.sh                        755
reader/box-launch.sh                            /opt/reader/box-launch.sh                         755
reader/box-autoturn.sh                          /opt/reader/box-autoturn.sh                       755
reader/box-remote-learn.sh                      /opt/reader/box-remote-learn.sh                   755
reader/box-remote.lua                           /opt/reader/box-remote.lua                        644
reader/remote-map.lua                           /opt/reader/remote-map.lua                        644
reader/README.md                                /opt/reader/README.md                             644
reader/lua/                                     /opt/reader/lua/                                  644
reader/automation/                              /opt/reader/automation/                           644
reader/lib/                                     /opt/reader/lib/                                  644
reader/testdata/                                /opt/reader/testdata/                             644 *
reader/tools/agent_reader.lua                   /opt/reader/tools/agent_reader.lua                644
reader/tools/reader-agent                       /opt/reader/tools/reader-agent                    755
desktop/deploy/view.sh                          /opt/desktop/deploy/view.sh                       755
desktop/deploy/boxclick.lua                     /opt/desktop/deploy/boxclick.lua                  755
desktop/deploy/lite-send.lua                    /opt/desktop/deploy/lite-send.lua                 644
desktop/deploy/wx-map.lua                       /opt/desktop/deploy/wx-map.lua                    644
desktop/deploy/music.sh                         /opt/player/music.sh                              755
desktop/deploy/play.sh                          /opt/player/play.sh                               755
desktop/deploy/audio-dev.sh                      /opt/player/audio-dev.sh                          755
desktop/deploy/audio-unmute.sh                   /opt/player/audio-unmute.sh                       755
desktop/deploy/audio-ensure.sh                   /opt/player/audio-ensure.sh                       755
desktop/deploy/95-usb-audio-unmute.rules         /etc/udev/rules.d/95-usb-audio-unmute.rules       644
# HDMI 连接器开机 early force=ON：DDC 读不到 EDID 时 drm_edid_read_ddc 会连
# drm.edid_firmware 都不看，fb0 落 1024x768（壁纸糊）。见脚本头注释。
desktop/deploy/hdmi-force-on.sh                  /opt/desktop/deploy/hdmi-force-on.sh              755
desktop/deploy/hdmi-force-on.service             /etc/systemd/system/hdmi-force-on.service         644
desktop/deploy/usb-audio-reset.sh                /opt/player/usb-audio-reset.sh                    755
desktop/deploy/pl-osd.lua                       /opt/player/pl-osd.lua                            644
desktop/tools/gen-music-playlist.lua            /opt/player/gen-music-playlist.lua                644
desktop/tools/lite-send                         /usr/local/bin/lite-send                          755
# 桌面二维码（8080 设置页 / 8081 遥控页）现在由桌面现问本机 openresty 取（core/qr.lua），
# 不再预生成文件；这两个脚本留着只为手工出图排错（gen_qr.lua --port 8081 --out x.png）。
desktop/tools/gen-qr.sh                         /opt/desktop/tools/gen-qr.sh                      755
desktop/tools/gen_qr.lua                        /opt/desktop/tools/gen_qr.lua                     644
desktop/deploy/ffprobe                          /usr/local/bin/ffprobe                            755
desktop/assets/browser-home.html                /opt/desktop/deploy/browser-home.html             644
tools/chrome3/browser-nav.js                    /opt/desktop/deploy/browser-nav.js                644
tools/chrome3/navinject.lua                     /opt/desktop/deploy/navinject.lua                 755
tools/cdp/cdp_do.lua                            /opt/desktop/deploy/cdp_do.lua                    644
tools/cdp/cdplib.lua                            /opt/desktop/deploy/cdplib.lua                    644
# systemd 单元：新盒子第一次部署时 /etc/systemd/system 里一个都没有，
# 光推 /opt 下的脚本是起不来的（桌面/鼠标守护/wx 检测全靠它们）。
# 到这里只落文件；要不要 enable/restart 由 deploy 末尾的 ensure_units 决定。
desktop/deploy/desktop.service                  /etc/systemd/system/desktop.service                644
desktop/deploy/vmoused.service                  /etc/systemd/system/vmoused.service                644
desktop/deploy/wx-detect.service                /etc/systemd/system/wx-detect.service              644
desktop/deploy/wx-bridge.service                /etc/systemd/system/wx-bridge.service              644
# 拉起 wx-bridge 的是这个 path 单元（inotify 那个事件文件），不是自己轮询。
# 少装它 = bridge 永远不跑，且**没有任何单元报错**（oneshot 不跑就没有 failed）。
desktop/deploy/wx-bridge.path                   /etc/systemd/system/wx-bridge.path                 644
desktop/deploy/display-adapt.service            /etc/systemd/system/display-adapt.service          644
# 单元 + 它真正的可执行文件要一起推，否则 ExecStart 找不到 → 203/EXEC → failed。
# （display-adapt 还依赖 /usr/local/bin/drm-setmode，由 ensure_drmsetmode 从 hevcdec/drmsetmode.c 编出来推）
desktop/deploy/display-adapt                    /usr/local/bin/display-adapt                       755
desktop/deploy/display-adapt.timer              /etc/systemd/system/display-adapt.timer            644
# 遥控派发底座：desktop/automation 全靠它拿键。单元以前只在盒上手写过一份
# （123 那份还丢了 [Install] 段，enable 靠残留软链），换盒子/单元被覆盖就是
# 「遥控彻底没反应、桌面却好好的」。两个 drop-in 也一起收编：
#   resident —— StartLimitIntervalSec=0 / TimeoutStopSec，握 event* 独占 fd 时来得及放
#   pathfix  —— 钉住 PATH 与 LUAJIT_EXE，别让它命中别的 luajit
desktop/deploy/keybd.service                    /etc/systemd/system/keybd.service                  644
desktop/deploy/keybd-resident.conf              /etc/systemd/system/keybd.service.d/resident.conf  644
desktop/deploy/keybd-pathfix.conf               /etc/systemd/system/keybd.service.d/pathfix.conf   644
# 冷启动 USB 声卡哑：开机对承载声卡的 usb device 写 authorized 0→1（等价拔插，
# 不动 hub）+ 再跑一遍 audio-unmute.sh。脚本不上 udev，只开机 oneshot——
# 播放中插拔不该被它打断。
desktop/deploy/usb-audio-reset.service          /etc/systemd/system/usb-audio-reset.service        644
# 常驻兜底：Restart=always 只管「进程崩了」，管不到 **有人 systemctl stop 过**
# （play.sh 让 master 就是这种，systemd 判为授权停止，NRestarts 一直是 0）和
# StartLimit 打满后 failed。2026-12-14 实测就栽在这：桌面被停，屏黑 7 小时，
# 没有任何东西去看一眼。脚本以前只在仓库里、MANIFEST 漏登记 → 每次部署整份跳过。
# 三条一起推：脚本 + service + timer（.units 已拆成两个真文件，单一来源）。
# 守卫见脚本里「播放链在跑」那段：play.sh/v4l2hevc 活着就完全不碰 desktop。
desktop/deploy/resident-heal.sh                 /usr/local/sbin/resident-heal.sh                   755
desktop/deploy/resident-heal.service            /etc/systemd/system/resident-heal.service          644
desktop/deploy/resident-heal.timer              /etc/systemd/system/resident-heal.timer            644
# lite-serve：开机常驻 agent（0.0.0.0:8765），起始目录 = 记忆目录 = /opt/lite，
# 它也持 /opt/lite/mem.lock —— desktop/deploy/lite.sh 的 MEMLOCK 必须指同一个路径。
# ——桌面点 lite 时 TUI 抢不到锁只能 --readonly，靠的就是它。单元以前只在盒上，
# 换机重装就得凭记忆手写，这里收编：单元 + 放宽说明上限的 drop-in（默认 16000 B
# 连 17.2KB 的 AGENTS.md 都装不下；20000 是刚好够本体的值，所以新增 app 那份另拆）。
# 注意它跑的是另一棵树 /root/.local/share/lite/tools/serve_up.sh（lite 单独部署，
# 不在本仓库），缺那个入口时 ensure_units 会跳过，别硬 enable 成 203/EXEC。
desktop/deploy/lite-serve.service               /etc/systemd/system/lite-serve.service             644
desktop/deploy/lite-serve-instructions.conf     /etc/systemd/system/lite-serve.service.d/10-instructions.conf 644

# 桌面类别图标 + 微信合成器配置 + CMA 排碎片。三个都是「缺了不会报错、只是
# 悄悄降级」的东西：图标缺 → 书架全是文字徽章；wechat.conf 缺 → sway 起不来；
# cma-guard 缺 → 2560x1440 全屏偶尔 ENOMEM 直接退出。二维码 qr.png 两张都已不入库
# （现取，见 core/qr.lua），所以目录项只带 *.png 里仓库真有的那些。
desktop/assets/icons/                           /opt/desktop/assets/icons/                        644 *.png
# 默认壁纸（2560x1440）。以前只在盒上手工放过，换台盒子/重装就没了：桌面空档
# （fbwall 贴 /dev/fb0）读 wallpaper.bgra，微信 sway 的 swaybg 读 wallpaper.png。
# 两份必须同图（同一张源图，bgra 是 png 的裸像素），改壁纸两张一起换。
desktop/assets/wallpaper.bgra                   /opt/desktop/assets/wallpaper.bgra                644
desktop/assets/wallpaper.png                    /opt/desktop/assets/wallpaper.png                 644
desktop/deploy/cma-guard.sh                     /opt/desktop/cma-guard.sh                         755
desktop/wechat.conf                             /opt/desktop/wechat.conf                          644

desktop/config.lua                              /opt/desktop/config.lua                           644
# 小游戏（SDL 直出样板）：源码 desktop/sample/game.lua，盒子落 /opt/game。
# 桌面的「游戏」格子靠 /opt/game/game.sh 是否存在决定出不出（config.lua），
# keybd 的按键转发靠 /opt/keybord/apps/game.lua（随 keybord/ 目录一起推）。
desktop/sample/game.lua                         /opt/game/game.lua                                644
desktop/sample/game.sh                          /opt/game/game.sh                                 755
# 俄罗斯方块（成品游戏样板）：同 game，落 /opt/tetris，桌面格子靠
# /opt/tetris/tetris.sh 是否存在决定出不出，keybd 转发靠 apps/tetris.lua。
desktop/sample/tetris.lua                       /opt/tetris/tetris.lua                            644
desktop/sample/tetris.sh                        /opt/tetris/tetris.sh                             755
# hello（最小直出样板）：桌面格子靠 /opt/hello/hello.sh 是否存在决定出不出，
# 所以脚本得跟包走；五层接入口写在 hello.md（盒上落成 /opt/hello/DEPLOY.md）。
# 按键那两层随 keybord/ 整目录同步，图标随 desktop/assets/icons/*.png 走。
desktop/sample/hello.lua                        /opt/hello/hello.lua                              644
desktop/sample/hello.sh                         /opt/hello/hello.sh                               755
desktop/sample/hello.md                         /opt/hello/DEPLOY.md                              644
# 小白云（digilink 状态卡）：桌面格子靠 /opt/atlas/atlas.sh 是否存在决定出不出。
# 只读 /root/.atlas-cli/atlas-state + 调 systemctl atlas.service，不碰 mihomo 自身。
desktop/sample/atlas.lua                        /opt/atlas/atlas.lua                              644
desktop/sample/atlas.sh                         /opt/atlas/atlas.sh                               755
# atlas.service 以前只在盒上手写，换机就凭记忆重来一遍，且**没有登录这一步**——
# 只跑 connect.lua，靠 atlas-cli 在 /root/.atlas-cli 里的磁盘缓存会话冒充「已登录」
# （12-13：.env 的 ATLAS_USER/ATLAS_PASS 清空后照样连上外网，就是它）。收编进库。
# login/connect/probe 三个也收编：以前全是手工 scp，换机就得凭记忆重来一遍，
# 而且 12-13 加「开机必登录」时改的是 /opt/atlas/login.lua 本体，库里没影子。
tools/atlas-login.lua                           /opt/atlas/login.lua                              700
tools/atlas-connect.lua                         /opt/atlas/connect.lua                            644
tools/atlas-probe.lua                           /opt/atlas/probe.lua                              644
desktop/deploy/atlas.service                    /etc/systemd/system/atlas.service                  644
desktop/main.lua                                /opt/desktop/main.lua                             644
desktop/bin/vmoused.lua                         /opt/desktop/bin/vmoused.lua                      755
desktop/bin/vmouse.lua                          /opt/desktop/bin/vmouse.lua                       755
# wx-bridge 取正文靠 dynamic.lua 驱动 wx.lua（漏在清单外过——2026-12-17 123 上
# wx-bridge 报 cannot open /opt/desktop/bin/dynamic.lua，新消息取不到正文、游标不推进）
desktop/bin/dynamic.lua                        /opt/desktop/bin/dynamic.lua                      644
desktop/bin/wx-calib.lua                        /opt/desktop/bin/wx-calib.lua                     644
desktop/bin/wx-login.lua                        /opt/desktop/bin/wx-login.lua                     755
desktop/bin/wx.lua                              /opt/desktop/bin/wx.lua                           755
# OCR（PP-OCR 选择顺序 v5→v4 写在脚本 SETS 表里）。以前漏在清单外，123 上根本没这个
# 文件，wx-detect 一直报「未启用」。模型 21M 不进 git、库要现场链盒上的 ORT，见 docs §13。
desktop/bin/wx-ocr.lua                          /opt/desktop/bin/wx-ocr.lua                       644
# AT-SPI 无障碍树定位（照 lite helper/a11y.lua 搬来）：wx.lua 用控件名/结构找底栏
# 图标与 Send，不再靠像素扫簇。需要盒上 at-spi2-core 且微信带
# QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1（wx-run.sh 里导出）。
desktop/bin/wx-a11y.lua                         /opt/desktop/bin/wx-a11y.lua                      644
# 新消息检测器（LuaJIT + grim 扫第一行红色未读角标，不 OCR）：125 由 box 用户跑。
# 一份代码只放 /opt/desktop/bin，别再分裂成 /opt/wechat/bin（两份 unit 的 ExecStart
# 已统一指到这里；盒上 /opt/wechat/bin 早清空了）。
desktop/bin/wx-detect.lua                       /opt/desktop/bin/wx-detect.lua                    755
# 微信新消息 -> 桌面 lite TUI（pty 注入，TUI 未开时退回 serve /prompt）
desktop/bin/wx-bridge.lua                       /opt/desktop/bin/wx-bridge.lua                    755
# 微信侧栏：sway 里跟微信并排跑 lite TUI（root 身份，box 读不到 /root 下的 lite）
desktop/deploy/lite-pane.sh                     /opt/desktop/bin/lite-pane.sh                     755
desktop/deploy/lite-pane.service                /etc/systemd/system/lite-pane.service             644
# 微信会话唯一入口：只做单实例 + 起 sway（登录态掉了扫码，不在本地维护快照）
desktop/deploy/wx-session.sh                    /opt/desktop/bin/wx-session.sh                    755
# 微信进程常驻外壳：wechat.conf 里 `exec /opt/desktop/bin/wx-run.sh`。**漏在清单外过**
# —— 2026-12-17 123 上微信起不来就是这么来的（sway 起来了，exec 的脚本不存在，
# /tmp/wx.log 只有一行 [exit 1]，桌面日志是空的，看上去像「点了没反应」）。
desktop/bin/wx-run.sh                           /opt/desktop/bin/wx-run.sh                        755
# 合成器是 sway（不是 cage）：cage 0.1.4 缺 buffer_age，焦点框在两张 buffer
# 之间逐帧交替。sway-run.sh 同时用 swaybg 背景层顶掉 splash.c/kick.lua。
desktop/deploy/sway-run.sh                      /opt/desktop/bin/sway-run.sh                      755
# cage 时代的启动壳与撤图戳（已不调用，留着给回滚用）
desktop/deploy/browser-run.sh                   /opt/desktop/bin/browser-run.sh                   755
# 撤 splash 后逼 chromium 提交一帧（被遮挡期间它不提交，撤图后屏上是空 buffer）
desktop/deploy/kick.lua                         /opt/desktop/bin/kick.lua                         755
# 微信卡在登录页时自动点绿按钮（root 侧常驻：点击要 /dev/uinput，box 点不了）
desktop/bin/wxmouse.lua                         /opt/desktop/bin/wxmouse.lua                      755
# 目录同步：本地目录/  远端目录/  默认权限  find -name 模式（省略=*.lua）
desktop/core/                                   /opt/desktop/core/                               644
desktop/ui/                                     /opt/desktop/ui/                                 644
desktop/util/                                   /opt/desktop/util/                               644
desktop/ffi/                                    /opt/desktop/ffi/                                644
keybord/                                        /opt/keybord/                                    644

# lite 上岗自举：盒子自己不会从网上捞这些，光有 /opt 下的桌面还不够。
#   shot.sh  —— 截图入口（desktop 代拍 / wayland grim / grabplane 三档），用户第一句
#                「截个图看看」就走它，缺了 lite 只能干瞪眼。落两份：/root/shot.sh（root）
#                与 /opt/desktop/bin/shot.sh（box 身份要跑：微信会话 wx-login.lua 就是
#                box 起的，/root 是 0700 它 stat 不到 → rc=127）。
#   AGENTS.md —— lite 的工作区说明书（盒子型号/坑/命令/结论）。**唯一实例在 /root/AGENTS.md**，
#                其余目录（/opt/lite、ws、以及任何会被当成 cwd 起的目录）只能是软链
#                —— prompt.lua 按 cwd 逐级向上找，哪个目录少了哪一次就静默退回 lite
#                自己的通用规则，人还看不出来。ensure_units 末尾统一补软链。
tools/shot.sh                                   /root/shot.sh                                    755
tools/shot.sh                                   /opt/desktop/bin/shot.sh                         755
docs/x98h-AGENTS.md                             /root/AGENTS.md                                  644
# 新增 app 的接入口（原件 §16）。**必须单独一份**：/root/AGENTS.md 每轮进 system prompt，
# 上限 LITE_INSTRUCTIONS_CHARS=20000，塞在末尾会被静默切掉 → agent 永远读不到 →
# 「lite 自己会看懂后创建 app」就成了空话。拆分后 AGENTS.md 17.2KB 全读到，
# 这份靠 AGENTS.md 开头的 pointers 按需 read。
docs/x98h-newapp.md                             /root/AGENTS-newapp.md                           644
# 显示分辨率自动适配的操作手册（EDID 池 / display-adapt / drm-setmode / edid_firmware 坑）。
# /root/AGENTS.md 开头明确指了「分辨率不对/换屏 → read /root/display.md 再修」，
# 所以它必须真的落在盒上 ~/display.md，不能只在仓库里。
display.md                                      /root/display.md                                 644
# 盒上终端用的 vim：仓库里叫 vimrc / vim（不带点），落到盒上必须是 .vimrc / .vim。
# vim/ 走目录项全量（pat=*）：170 个文件 2.4M，插件是 pack/*/start 原生包机制，
# 没有 .git；盒上多出来的只会是 __pycache__/*.pyc 这类运行时产物，不删也不影响。
vimrc                                           /root/.vimrc                                      644
vim/                                            /root/.vim/                                       644 *
# fbterm 的配置：桌面上「选中脚本/源码按 OK」走 deploy/view.sh，它把 vim 摆在
# VT1 上（fbterm 自己 mmap /dev/fb0 画字，直投显示器）。没有 ~/.fbtermrc 时
# fbterm 吃内置默认：字体名/字号/前后景色全变，123 上看到的白字黑底 12px 就没了。
# 123 的这份是攒过的（font-names=mono / font-size=12 / 7 on 0），收货原件在
# desktop/deploy/fbtermrc，md5 7f41a805e54237a24cbb88eaede9b7cb。
desktop/deploy/fbtermrc                         /root/.fbtermrc                                   600
"

# 把 MANIFEST 展开成 "本地:远端:权限" 三列，一行一个文件。
# 目录项（src 以 / 结尾）按 find -name 模式递归展开，远端路径 = dst + 相对路径。
build_list() {
	echo "$MANIFEST" | while read -r src dst perm pat; do
		[ -n "${src:-}" ] || continue
		case "$src" in \#*) continue ;; esac   # 清单里的注释行
		case "$src" in
		*/)
			find "$ROOT/$src" -type f -name "${pat:-*.lua}" | sort | while read -r f; do
				printf '%s %s %s\n' "${f#$ROOT/}" "$dst${f#$ROOT/$src}" "$perm"
			done
			;;
		*) printf '%s %s %s\n' "$src" "$dst" "$perm" ;;
		esac
	done
}

# push_batch <列表文件>：一行「src\tdst\tperm\trmd5\tlmd5」。
#
# 以前每个文件 3 次建连（mkdir -p / scp / chmod+mv），vim 那 170 个小文件就够
# 磨掉一刻钟：ssh 建连 ~0.4s × 3 × 336 ≈ 7 分钟纯握手，跟文件多大毫无关系。
# 改成「本地按远端绝对路径铺一棵 staging 树 → 一条 tar 流 → 远端先解到临时目录，
# 再用一条 ssh 的 sh 循环 mkdir -p + mv 落到各自目录」。全程 2 次建连，仍然保留
# 「先落临时、再 mv」——断流只会弄脏临时目录，不会在现场留半个文件。
push_batch() {
	[ -s "$1" ] || return 0
	# 分隔符必须是真 TAB，而 `IFS=$'\t'` 是 bash 专属：本脚本 shebang 是
	# #!/bin/sh（Ubuntu 上是 dash），那样写会被当成字面串 `$\t` → IFS 变成
	# 「`$` `\` `t` 三个字符」，于是每个带 t 的路径（/opt/…）都被拆碎。
	# dash 里 `read` 的 IFS 收尾空字段也会塌，所以字段一律不留空。
	local stage rc=0 n=0 src dst perm rmd5 lmd5 TAB
	TAB=$(printf '\t')
	stage=$(mktemp -d)
	while IFS="$TAB" read -r src dst perm rmd5 lmd5; do
		mkdir -p "$stage/$(dirname "${dst#/}")" &&
			cp "$ROOT/$src" "$stage/${dst#/}" &&
			chmod "$perm" "$stage/${dst#/}"
	done < "$1"
	# 远端这两段都是 `set -e`：tar 解包失败就别再往里 mv 半棵树。
	if tar -C "$stage" -cf - . | ssh "$HOST" '
		set -e
		stage=$(mktemp -d)
		tar -xf - -C "$stage" --no-same-owner
		cd "$stage"
		find . -type f > /tmp/.deploy-files
		while IFS= read -r f; do
			d="/${f#./}"
			mkdir -p "$(dirname "$d")"
			mv -f "$f" "$d"
		done < /tmp/.deploy-files
		rm -f /tmp/.deploy-files
		cd /
		rm -rf "$stage"
	'; then
		while IFS="$TAB" read -r src dst perm rmd5 lmd5; do
			printf '  更新  %s  (%s -> %s)\n' "$dst" "$rmd5" "$lmd5"
			n=$((n + 1))
		done < "$1"
		CHANGED=$((CHANGED + n))
	else
		while IFS="$TAB" read -r src dst perm rmd5 lmd5; do
			printf '  失败  %s\n' "$dst"
		done < "$1"
		rc=1
	fi
	rm -rf "$stage"
	return $rc
}

deploy() {
	echo "== 推送 -> $HOST =="
	LIST=$(mktemp)
	PUSH=$(mktemp)
	build_list > "$LIST"
	# --bootstrap：只留自举三件套。同款盒子（121 这种）桌面/播放器有自己一套，
	# 整份清单拍上去等于覆盖别人的现场，所以给一条只补自举的路。
	if [ "$BOOT" = 1 ]; then
		BL=$(mktemp)
		awk -v p=" /root/shot.sh /opt/desktop/bin/shot.sh /root/AGENTS.md /root/display.md " 'index(p, " " $2 " ")' "$LIST" > "$BL"
		mv "$BL" "$LIST"
	fi
	# 远端 md5 一次取回：一百多个文件逐个 ssh 要几分钟（每次 ~0.4s 建连），
	# 一条连接里 while read 全量算完。注意不能加 -n（会把 stdin 吞掉）。
	RMAP=$(mktemp)
	cut -d' ' -f2 "$LIST" | ssh "$HOST" \
		'while IFS= read -r f; do md5sum "$f" 2>/dev/null; done' > "$RMAP"
	printf '  文件 %s 个\n' "$(wc -l < "$LIST")"
	while read -r src dst perm; do
		[ -n "${src:-}" ] || continue
		if [ ! -f "$ROOT/$src" ]; then
			echo "  缺失  $src（仓库里没有）"
			continue
		fi
		lmd5=$(md5sum "$ROOT/$src" | cut -d' ' -f1)
		rmd5=$(awk -v d="$dst" '$2==d{print $1}' "$RMAP")
		if [ "$lmd5" = "$rmd5" ]; then
			printf '  一致  %s\n' "$dst"
			continue
		fi
		if [ "$MODE" = check ]; then
			printf '  待推  %s  (%s -> %s)\n' "$dst" "${rmd5:-无}" "$lmd5"
			continue
		fi
		printf '%s\t%s\t%s\t%s\t%s\n' "$src" "$dst" "$perm" "${rmd5:-无}" "$lmd5" >> "$PUSH"
	done < "$LIST"
	push_batch "$PUSH"
	rm -f "$LIST" "$RMAP" "$PUSH"
	echo "  变更 $CHANGED 个文件"
	# 改名/挪位的文件清单推不到：老盒子留着旧名那一份，两条规则同时命中同一张卡。
	# 已知的遗留：70-usb-audio-unmute.rules 已改 95-（要排在 alsa-restore 之后）。
	if [ "$MODE" = deploy ] && [ "$BOOT" = 0 ]; then
		if ssh -n "$HOST" "[ -e /etc/udev/rules.d/70-usb-audio-unmute.rules ]"; then
			ssh -n "$HOST" "rm -f /etc/udev/rules.d/70-usb-audio-unmute.rules" &&
				echo "  清理  /etc/udev/rules.d/70-usb-audio-unmute.rules（已改为 95-）"
		fi
	fi
	ensure_grabplane
	ensure_player
	ensure_ffmpeg
	# 下面这些是「清单推不到」的东西：仓库外的交叉产物 / sysroot 里的依赖链 /
	# 37M 字体 / vim 的空目录。以前它们谁都不管，于是盒子上阅读器、播放器控制面、
	# KMS 补丁全靠手 scp —— 换一台盒子就全丢，而桌面看上去正常。
	if [ "$BOOT" = 0 ]; then
		ensure_reader
		ensure_reader_assets
		ensure_libpctl
		ensure_drmsetmode
		ensure_kmsflip
		ensure_fbwall
		ensure_home_splash
		ensure_local_dirs
		ensure_box_user
		ensure_vim
		ensure_ocr
	fi
	[ "$MODE" = deploy ] && [ "$BOOT" = 0 ] && ensure_units
}

# grabplane —— shot.sh 的第 2 档（没人出图时抓主平面）。它是 aarch64 ELF，仓库
# 里不放二进制（.gitignore 也不许），现场交叉编译再推。源或编译器比产物新才重编，
# 日常跑一遍是 0 变更（比 md5 决定推不推）。
GRAB_SRC=tools/chrome3/grabplane.c
GRAB_BIN=build/grabplane-aarch64
# grabplane 现在自己把 BGRA 编成 PNG，zlib 用树内 vendored 源码静态链 —— 盒上只有
# libz.so.1，没有 .so/.a 可供静态链。源码跟着 mupdf 一起进来，白拿不用装包。
GRAB_ZDIR=mupdf-build/mupdf-1.24.10-source/thirdparty/zlib
GRAB_ZSRC="adler32.c crc32.c deflate.c trees.c zutil.c compress.c"
ensure_grabplane() {
	[ -f "$ROOT/$GRAB_SRC" ] || return 0
	if ! command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
		echo "  跳过 grabplane（本机没有 aarch64-linux-gnu-gcc，盒上那份不动）"
		return 0
	fi
	if [ ! -f "$ROOT/$GRAB_ZDIR/zlib.h" ]; then
		echo "  跳过 grabplane（缺 $GRAB_ZDIR/zlib.h，PNG 编码要它）"
		return 0
	fi
	if [ ! -x "$ROOT/$GRAB_BIN" ] || [ "$ROOT/$GRAB_SRC" -nt "$ROOT/$GRAB_BIN" ]; then
		mkdir -p "$ROOT/build"
		zsrc=""
		for f in $GRAB_ZSRC; do zsrc="$zsrc $ROOT/$GRAB_ZDIR/$f"; done
		if ! aarch64-linux-gnu-gcc -static -O2 -I"$ROOT/$GRAB_ZDIR" \
			-o "$ROOT/$GRAB_BIN" "$ROOT/$GRAB_SRC" $zsrc; then
			echo "  失败 grabplane 交叉编译"
			return 1
		fi
		echo "  编译 $GRAB_BIN（$(wc -c < "$ROOT/$GRAB_BIN") B）"
	fi
	lmd5=$(md5sum "$ROOT/$GRAB_BIN" | cut -d' ' -f1)
	rmd5=$(ssh -n "$HOST" 'md5sum /opt/drm/grabplane-aarch64 2>/dev/null' | cut -d' ' -f1)
	if [ "$lmd5" = "$rmd5" ]; then
		echo "  一致  /opt/drm/grabplane-aarch64"
		return 0
	fi
	if [ "$MODE" = check ]; then
		echo "  待推  /opt/drm/grabplane-aarch64  (${rmd5:-无} -> $lmd5)"
		return 0
	fi
	if ssh -n "$HOST" 'mkdir -p /opt/drm' &&
		scp -q "$ROOT/$GRAB_BIN" "$HOST:/opt/drm/grabplane-aarch64.tmp" &&
		ssh -n "$HOST" 'chmod 755 /opt/drm/grabplane-aarch64.tmp && mv -f /opt/drm/grabplane-aarch64.tmp /opt/drm/grabplane-aarch64'; then
		echo "  更新  /opt/drm/grabplane-aarch64  (${rmd5:-无} -> $lmd5)"
		CHANGED=$((CHANGED + 1))
	else
		echo "  失败  /opt/drm/grabplane-aarch64"
		FAILED=$((FAILED + 1))
	fi
}

# 播放器本体 —— play.sh 只是个壳，真正解码上屏的是这份 aarch64 ELF。以前它
# 从来不进清单，全靠手工 scp 落 /root 或 /opt/drm：于是同一台盒子上两份各自
# 漂移（/root 是新的、/opt/drm 是旧的，而 play.sh 挑哪个看的是脚本里的探测
# 顺序），121 就吃过这个亏。现在和 grabplane 一样「源码比产物新才重编」，
# 推完把 /root 上的软链到 /opt/drm，一个文件只有一个真身。
PLAY_SRC=hevcdec
PLAY_BIN=hevcdec/v4l2hevc-aarch64
PLAY_DST=/opt/drm/v4l2hevc-aarch64
ensure_player() {
	[ -f "$ROOT/$PLAY_SRC/Makefile" ] || return 0
	if [ ! -x "$ROOT/$PLAY_BIN" ] || \
	   [ -n "$(find "$ROOT/$PLAY_SRC" -maxdepth 2 \( -name '*.c' -o -name '*.h' \) \
	         -newer "$ROOT/$PLAY_BIN" -print -quit 2>/dev/null)" ]; then
		if ! command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
			echo "  跳过播放器（本机没有 aarch64-linux-gnu-gcc，盒上那份不动）"
			return 0
		fi
		if ! make -C "$ROOT/$PLAY_SRC" CROSS=1 >/tmp/deploy-player-build.log 2>&1; then
			echo "  失败 播放器编译（见 /tmp/deploy-player-build.log）"
			FAILED=$((FAILED + 1))
			return 1
		fi
		echo "  编译 $PLAY_BIN（$(wc -c < "$ROOT/$PLAY_BIN") B）"
	fi
	lmd5=$(md5sum "$ROOT/$PLAY_BIN" | cut -d' ' -f1)
	rmd5=$(ssh -n "$HOST" "md5sum $PLAY_DST 2>/dev/null" | cut -d' ' -f1)
	if [ "$lmd5" != "$rmd5" ]; then
		if [ "$MODE" = check ]; then
			echo "  待推  $PLAY_DST  (${rmd5:-无} -> $lmd5)"
		elif ssh -n "$HOST" "mkdir -p /opt/drm" &&
			scp -q "$ROOT/$PLAY_BIN" "$HOST:$PLAY_DST.tmp" &&
			ssh -n "$HOST" "chmod 755 $PLAY_DST.tmp && mv -f $PLAY_DST.tmp $PLAY_DST"; then
			echo "  更新  $PLAY_DST  (${rmd5:-无} -> $lmd5)"
			CHANGED=$((CHANGED + 1))
		else
			echo "  失败  $PLAY_DST"
			FAILED=$((FAILED + 1))
		fi
	else
		echo "  一致  $PLAY_DST"
	fi
	# /root 那份收编成软链：play.sh 只认一个真身，谁都不会再拿到旧二进制。
	# 只有当它不存在、是软链、或与真身逐字节相同时才动 —— 盒上真有人手放过
	# 一份不同的，就留给人看，别静默覆盖。
	if [ "$MODE" != check ]; then
		ssh -n "$HOST" "if [ -e /root/v4l2hevc-aarch64 ] && [ ! -L /root/v4l2hevc-aarch64 ] && [ \"\$(md5sum /root/v4l2hevc-aarch64 | cut -d' ' -f1)\" != '$lmd5' ]; then echo '  保留 /root/v4l2hevc-aarch64（与真身不同，未收编）'; else ln -sfn $PLAY_DST /root/v4l2hevc-aarch64; fi"
	fi
}

# ffmpeg —— /opt/ffmpeg-hw 下那份自编 8.0（chewitt `85a9aeb`）。play.sh 起播前要问
# 五遍 codec/帧率/码率/时长，系统 Debian 5.1 每遍 582ms、这份静态版 14ms，白等 3s；
# 4K 供流也靠它。**但它一直是纯手工 scp 的**：既不在 MANIFEST 里也没有 md5 记录，
# 换一台盒子就丢，而桌面看上去一切正常 —— 只有起播慢 3s、probe 失败时才发现。
#
# 为什么不入库：24M 二进制，仓库里不放（同 grabplane）。
# 为什么不现场编：源码在仓库外 `~/ffbuild/chew`，编一次 5 分钟，还要套
# fmod/fmodf shim 把 GLIBC_2.38 降到 2.35（主机 2.39 / 盒上 2.36），流程见
# `X88ProX3.md` §16.3–16.4。所以本函数只做三件事：本地有就比对、缺就补、**不一致不动**。
#
# 「不一致不动」是硬规则：123 那份是另一个货（jernejsk `v4l2-request-n7.1`，20M，
# 带 v4l2request 硬解，md5 df8af37a…），125 这份 hwaccels 是空的（只解封装）。
# 拿 125 的盖掉 123 就直接把 4K 硬解废了。所以只有「远端根本没有」才推。
FFMPEG_LOCAL=$HOME/ffbuild/chew/ffmpeg
FFMPEG_LOCAL_P=$HOME/ffbuild/chew/ffprobe
FFMPEG_DST=/opt/ffmpeg-hw/ffmpeg
FFMPEG_DST_P=/opt/ffmpeg-hw/ffprobe
FFMPEG_MD5=4161aea2353430551b3ac1c1b4aafd78
# ffprobe 同构建的姊妹二进制。**必须单独过 fmod shim**：它是独立链接单元，
# 不 shim 出来就要 GLIBC_2.38（盒上 2.36）—— `ffprobe: version 'GLIBC_2.38' not
# found`，一跑就死，而 play.sh 的兜底探测正调它。shim 步骤见 X88ProX3.md §16.4 末行
# （`rm -f ffprobe && make V=1 ffprobe`，注意那条链接行输出的是 `ffprobe_g`，
# 再 `aarch64-linux-gnu-strip -o ffprobe ffprobe_g`）。验：`objdump -T ffprobe |
# grep -c GLIBC_2.38` 必须为 0。
# 99cccd4d 是不带 shim 的旧坏副本（跑不起来），列进已知列表让 123 上那份能被换掉。
FFPROBE_MD5=31ff359493f70840ee594843a797fdd0
FFPROBE_OLD=99cccd4d1a4f01c1815b922854931753

# 单文件同步，ffmpeg/ffprobe 共用。四种情况：
#   远端没有            → 推（--check 只报）
#   逐字节相同          → 跳过
#   远端 md5 在 $3 里      → 是本产线的老副本，按本地新版推
#   远端是别的构建        → **保留不动**，只打印，返回 1（调用方记一条警告）
# $3 是「本产线认得的历史 md5」，空格分隔；改了本地产物就把旧 md5 加到这儿。
#   _ff_sync <本地> <远端> <已知 md5 列表> <显示名>
_ff_sync() {
	_lo=$1; _dst=$2; _known=$3; _name=$4
	if [ ! -f "$_lo" ]; then
		echo "  跳过 $_name（本地 $_lo 不在）"
		return 0
	fi
	_lmd5=$(md5sum "$_lo" | cut -d' ' -f1)
	_rmd5=$(ssh -n "$HOST" "md5sum $_dst 2>/dev/null" | cut -d' ' -f1)
	if [ "$_lmd5" = "$_rmd5" ]; then
		echo "  一致  $_dst"
		return 0
	fi
	_up=0
	case " $_known " in *" $_rmd5 "*) _up=1 ;; esac
	if [ -n "$_rmd5" ] && [ "$_up" = 0 ]; then
		echo "  保留  $_dst（盒上是另一份构建 $_rmd5，非本产线，不覆盖）"
		return 1
	fi
	_from=${_rmd5:-无}
	if [ "$MODE" = check ]; then
		echo "  待推  $_dst  ($_from -> $_lmd5)"
		return 0
	fi
	if ssh -n "$HOST" "mkdir -p \$(dirname $_dst)" &&
		scp -q "$_lo" "$HOST:$_dst.tmp" &&
		ssh -n "$HOST" "chmod 755 $_dst.tmp && mv -f $_dst.tmp $_dst"; then
		echo "  更新  $_dst  ($_from -> $_lmd5)"
		CHANGED=$((CHANGED + 1))
		return 0
	fi
	echo "  失败  $_dst"
	FAILED=$((FAILED + 1))
	return 1
}

ensure_ffmpeg() {
	_ff_sync "$FFMPEG_LOCAL" "$FFMPEG_DST" "$FFMPEG_MD5" ffmpeg
	if [ ! -f "$FFMPEG_LOCAL" ] && ! ssh -n "$HOST" "[ -x $FFMPEG_DST ]"; then
		echo "        现场编法见 X88ProX3.md §16.3（5 分钟 + fmod shim 降 glibc）"
	fi
	# ffprobe 独立判：以前只在「顺带推 ffmpeg」时跟着走，于是 ffmpeg 一致而
	# ffprobe 缺（或被手删）就永远补不上 —— play.sh 的兜底探测直接调它。
	_ff_sync "$FFMPEG_LOCAL_P" "$FFMPEG_DST_P" "$FFPROBE_MD5 $FFPROBE_OLD" ffprobe
	return 0
}

# 通用单文件推送：md5 相同就跳过，--check 只报。给「仓库外来源」的二进制/字体用
# （清单那条路只认仓库里的文件）。
#   push_one <本地绝对路径> <远端路径> <权限> <显示名>
push_one() {
	_lo=$1; _dst=$2; _perm=$3; _name=${4:-$2}
	if [ ! -f "$_lo" ]; then
		echo "  缺失  $_name（本地没有 $_lo）"
		return 1
	fi
	_lmd5=$(md5sum "$_lo" | cut -d' ' -f1)
	_rmd5=$(ssh -n "$HOST" "md5sum $_dst 2>/dev/null" | cut -d' ' -f1)
	if [ "$_lmd5" = "$_rmd5" ]; then
		echo "  一致  $_name"
		return 0
	fi
	if [ "$MODE" = check ]; then
		echo "  待推  $_name  (${_rmd5:-无} -> $_lmd5)"
		return 0
	fi
	if ssh -n "$HOST" "mkdir -p \$(dirname $_dst)" &&
		scp -q "$_lo" "$HOST:$_dst.tmp" &&
		ssh -n "$HOST" "chmod $_perm $_dst.tmp && mv -f $_dst.tmp $_dst"; then
		echo "  更新  $_name  (${_rmd5:-无} -> $_lmd5)"
		CHANGED=$((CHANGED + 1))
	else
		echo "  失败  $_name"
		FAILED=$((FAILED + 1))
		return 1
	fi
}

# 阅读器本体：native-reader + libreader_native/ctl + 它们依赖的整套 .so。
# 依赖链条 apt 装不上（bookworm 只有 libzip.so.4/libmujs.so.2/libgumbo.so.1，
# 而 mupdf 要 .so.5/.so.3/.so.3），只能把 aarch64 那份一起推。放同目录就够了：
# native-reader 的 RUNPATH 是 $ORIGIN/lib:$ORIGIN，dlopen 进来的 libreader_native.so
# 是 $ORIGIN —— 两者都指向 /opt/reader/build，依赖摆这儿零系统配置。
READER_BIN=$ROOT/reader-test/build
READER_SYSROOT=$HOME/arm64-sysroot/lib/aarch64-linux-gnu

# GLIBC 降级：交叉 sysroot 是 glibc 2.39 编的，盒上 bookworm 只有 2.36，
# 直接推会报 "version `GLIBC_2.38' not found"。但这些二进制只用到三五个
# 2.38 才带版本号的符号（fmod/fmodf/__isoc23_sscanf/__isoc23_strtoul），
# 2.36 里都有等价物 —— 就地改 .gnu.version + .gnu.version_r 即可。
# 实现在 tools/glibc-compat.py，这里只负责「需要就出副本、不需要用原件」。
COMPAT_PY=$ROOT/tools/glibc-compat.py
COMPAT_OUT=${TMPDIR:-/tmp}/glibc-compat-out

compat_src() {
	_cs=$1
	[ -f "$COMPAT_PY" ] || { echo "$_cs"; return 0; }
	# --check 退出 0 = 不需要补丁（多数库都这样），退出 1 = 有 2.38 依赖要改
	if python3 "$COMPAT_PY" --check "$_cs" >/dev/null 2>&1; then
		echo "$_cs"
		return 0
	fi
	mkdir -p "$COMPAT_OUT"
	_co=$COMPAT_OUT/$(basename "$_cs")
	if python3 "$COMPAT_PY" "$_cs" "$_co" >/dev/null 2>&1 && [ -s "$_co" ]; then
		echo "$_co"
	else
		echo "  !! GLIBC 降级失败：$_cs（盒上可能报 version not found）" >&2
		echo "$_cs"
	fi
}
ensure_reader() {
	if [ ! -f "$READER_BIN/native-reader" ]; then
		echo "  跳过 reader（$READER_BIN/native-reader 不存在：先做一次交叉构建"
		echo "        cd reader-test && cmake --build build -j）"
		return 0
	fi
	push_one "$(compat_src "$READER_BIN/native-reader")"       /opt/reader/build/native-reader       755
	push_one "$(compat_src "$READER_BIN/libreader_native.so")" /opt/reader/build/libreader_native.so 755
	push_one "$(compat_src "$READER_BIN/libreader_ctl.so")"    /opt/reader/build/libreader_ctl.so    755
	# cjson：luajit 内建库没有它，tools/reader-agent 和 automation 都要。
	# 盒上没有 lua5.1-cjson 包，直接随 reader 摆进 /opt/reader/lib/lua/5.1。
	for _c in "$READER_SYSROOT/lua/5.1/cjson.so" \
	          "$ROOT/reader-test/sysroot/usr/lib/aarch64-linux-gnu/lua/5.1/cjson.so"; do
		[ -f "$_c" ] || continue
		push_one "$(compat_src "$_c")" /opt/reader/lib/lua/5.1/cjson.so 755 \
			/opt/reader/lib/lua/5.1/cjson.so
		break
	done
	# 依赖库：本地优先 arm64-sysroot，缺的从 reader-test/sysroot 取。逐个 source
	# 而不是写死一个目录 —— 两个 sysroot 版本不同、各自只带一部分。
	# 注意 mupdf 自己没有 RUNPATH（DT_RUNPATH 不传递），它的 NEEDED 只能靠
	# LD_LIBRARY_PATH 找到，box-launch.sh 里已固定为 /opt/reader/build。
	for _l in libmupdf.so.25.1 libzip.so.5 libmujs.so.3 libgumbo.so.3; do
		_src=""
		for _d in "$READER_SYSROOT" "$ROOT/reader-test/sysroot/usr/lib/aarch64-linux-gnu"; do
			[ -f "$_d/$_l" ] && { _src=$_d/$_l; break; }
		done
		if [ -n "$_src" ]; then
			push_one "$(compat_src "$_src")" "/opt/reader/build/$_l" 755 "/opt/reader/build/$_l"
		else
			echo "  缺失  lib $_l（本地两个 sysroot 都没有，盒上 reader 起不来）"
		fi
	done
}

# 阅读器的字体与图标：37M 字体 + 7 个图标，仓库里不存（.gitignore 过 / 太大），
# 源头是开发机的 ~/Desktop/reader/assets。没有就跳过并明说 —— 少了字体 reader
# 不崩，只是全用内置位图字；桌面 run.sh 的 DESKTOP_FONT_DIR 也指着这儿。
ensure_reader_assets() {
	_src=${READER_ASSETS:-$HOME/Desktop/reader/assets}
	if [ ! -d "$_src" ]; then
		echo "  跳过 reader 字体/图标（本地没有 $_src）"
		return 0
	fi
	for _f in "$_src"/fonts/*.ttf "$_src"/icons/*; do
		[ -f "$_f" ] || continue
		_rel=${_f#$_src/}
		push_one "$_f" "/opt/reader/assets/$_rel" 644 "/opt/reader/assets/$_rel"
	done
}

# 播放器控制面 libpctl.so（FFI 薄层）。以前 /opt/keybord/libpctl.so 与
# /opt/desktop/bin/* 全靠手工 scp，换盒子就丢：pctl.lua 找不到库 → 音量/暂停/
# 进度全部静默失灵，桌面看起来完全正常。和 v4l2hevc 一样「源码新才重编」。
ensure_libpctl() {
	_src=$ROOT/hevcdec/pctl_ffi.c
	_bin=$ROOT/hevcdec/libpctl-aarch64.so
	[ -f "$_src" ] || return 0
	if [ ! -f "$_bin" ] || [ "$_src" -nt "$_bin" ]; then
		if ! command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
			echo "  跳过 libpctl（本机没有 aarch64-linux-gnu-gcc）"
			return 0
		fi
		if ! (cd "$ROOT/hevcdec" && make pctlffi CROSS=1 >/tmp/deploy-libpctl.log 2>&1); then
			echo "  失败 libpctl 编译（见 /tmp/deploy-libpctl.log）"
			FAILED=$((FAILED + 1))
			return 1
		fi
		echo "  编译 hevcdec/libpctl-aarch64.so（$(wc -c < "$_bin") B）"
	fi
	# pctl.lua 的搜索顺序是 /opt/keybord/libpctl.so > /opt/desktop/bin/libpctl*.so，
	# 两处都给一份，免得哪份先被找到、另一份成了旧版本。
	push_one "$_bin" /opt/keybord/libpctl.so 755
	push_one "$_bin" /opt/desktop/bin/libpctl.so 755
}

# drm-setmode + EDID 分辨率池 —— display-adapt 的两块料：
#   /usr/local/bin/drm-setmode         改分辨率（legacy SetCrtc + dumb fb）
#   /lib/firmware/edid/pool/*.bin      主流 PC 显示器/电视分辨率 EDID 池
# 以前这两样只在某台盒子上手工 scp，换盒子 display-adapt 就直接被跳过。
ensure_drmsetmode() {
	_src=$ROOT/hevcdec/drmsetmode.c
	_bin=$ROOT/hevcdec/drm-setmode-aarch64
	[ -f "$_src" ] || return 0
	if [ ! -x "$_bin" ] || [ "$_src" -nt "$_bin" ]; then
		if ! command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
			echo "  跳过 drm-setmode（本机没有 aarch64-linux-gnu-gcc）"
			return 0
		fi
		if ! (cd "$ROOT/hevcdec" && make drmmode CROSS=1 >/tmp/deploy-drmsetmode.log 2>&1); then
			echo "  失败 drm-setmode 编译（见 /tmp/deploy-drmsetmode.log）"
			FAILED=$((FAILED + 1))
			return 1
		fi
		echo "  编译 hevcdec/drm-setmode-aarch64（$(wc -c < "$_bin") B）"
	fi
	push_one "$_bin" /usr/local/bin/drm-setmode 755
	# EDID 池：按文件名 WxH@R.bin，display-adapt 按 /etc/display-mode.conf 挑
	if [ -d "$ROOT/edid-pool/pool" ]; then
		_need=$(ssh -n "$HOST" 'mkdir -p /lib/firmware/edid/pool && ls /lib/firmware/edid/pool 2>/dev/null | wc -l')
		_lcnt=$(find "$ROOT/edid-pool/pool" -maxdepth 1 -name '*.bin' | wc -l)
		if [ "$_need" != "$_lcnt" ] || [ "$MODE" = check ]; then
			if [ "$MODE" = deploy ]; then
				tar cf - -C "$ROOT/edid-pool/pool" . |
					ssh -n "$HOST" 'tar xf - -C /lib/firmware/edid/pool && chmod 644 /lib/firmware/edid/pool/*.bin' &&
					{ echo "  更新  /lib/firmware/edid/pool（$_lcnt 个分辨率 EDID）"; CHANGED=$((CHANGED + 1)); } ||
					{ echo "  失败  /lib/firmware/edid/pool"; FAILED=$((FAILED + 1)); }
			else
				echo "  待推  /lib/firmware/edid/pool（$_need -> $_lcnt 个）"
			fi
		else
			echo "  一致  /lib/firmware/edid/pool（$_lcnt 个）"
		fi
	fi
	# 默认配置只在缺失时落：已有 /etc/display-mode.conf 的盒子（如 123=2560x1440@60）不动
	ssh -n "$HOST" "[ -e /etc/display-mode.conf ] || echo 1920x1080@60 > /etc/display-mode.conf"
}

# kmsflip.so —— LD_PRELOAD 的 KMS 翻页补丁（direct-env.sh 在 KMSFLIP=1 时挂上）。
# 以前只活在某次 dist 包里，换了盒子就等于没有补丁。源在 desktop/tools/kmsflip.c。
ensure_kmsflip() {
	_src=$ROOT/desktop/tools/kmsflip.c
	_bin=$ROOT/build/kmsflip-aarch64.so
	[ -f "$_src" ] || return 0
	if [ ! -f "$_bin" ] || [ "$_src" -nt "$_bin" ]; then
		if ! command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
			echo "  跳过 kmsflip（本机没有 aarch64-linux-gnu-gcc）"
			return 0
		fi
		mkdir -p "$ROOT/build"
		if ! aarch64-linux-gnu-gcc -O2 -fPIC -shared -Wall \
			-I/usr/aarch64-linux-gnu/include -I/usr/aarch64-linux-gnu/include/drm \
			-o "$_bin" "$_src" -ldl >/tmp/deploy-kmsflip.log 2>&1; then
			echo "  失败 kmsflip 编译（见 /tmp/deploy-kmsflip.log）"
			FAILED=$((FAILED + 1))
			return 1
		fi
		echo "  编译 build/kmsflip-aarch64.so（$(wc -c < "$_bin") B）"
	fi
	push_one "$_bin" /opt/drm/kmsflip.so 755
}

# vim 的空目录 + 前置件检查。清单只能推文件，`find -type f` 落不出空目录，
# 而 vimrc 里 `set undodir=~/.vim/undo//` 要求 undo/ 先存在（不存在时 vim 每次
# 写 undo 都报 E828，undo 直接废掉；backup/ swap/ 是同一处境，虽然 nobackup/
# noswapfile 关着不用，留着跟 123 的目录形状一致）。
# 另外 UltiSnips 要 +python3，Debian/Armbian 默认那版（vim.basic）是 -python3，
# 缺了会在打开文件时满屏红字。缺就装 vim-nox（同一份源码的 +python3+lua 版）并把
# alternatives 指过去 —— 换台盒子不该再靠人记这一步。
# 盒上的阿里云镜像整站 403（限流），直接 apt-get 会一排 "Failed to fetch"，所以备
# 一条 tuna 临时源：只作用于这一次 install，不动 /etc/apt。
# fbwall —— 把壁纸原始 BGRA 直接写进 /dev/fb0。桌面解绑 fbcon 之后，任何
# 「没人持 DRM master」的空档里主 plane 扫的都是 fb0：不铺壁纸就露 tty1 文本 /
# 冻住的 lite 屏（用户报的「点开什么都先秒出 lite」）。源在 desktop/tools/fbwall.c，
# 和 grabplane 一样现场交叉编译，盒上不留手工 scp 的二进制。
# 壁纸数据本身（14MB）不入库：util/fbcon.lua 缺文件时按 theme.bg 自己合成纯色。
ensure_fbwall() {
	_src=$ROOT/desktop/tools/fbwall.c
	_bin=$ROOT/build/fbwall-aarch64
	[ -f "$_src" ] || return 0
	if [ ! -f "$_bin" ] || [ "$_src" -nt "$_bin" ]; then
		if ! command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
			echo "  跳过 fbwall（本机没有 aarch64-linux-gnu-gcc）"
			return 0
		fi
		mkdir -p "$ROOT/build"
		if ! aarch64-linux-gnu-gcc -O2 -Wall -o "$_bin" "$_src" >/tmp/deploy-fbwall.log 2>&1; then
			echo "  失败 fbwall 编译（见 /tmp/deploy-fbwall.log）"
			FAILED=$((FAILED + 1))
			return 1
		fi
		echo "  编译 build/fbwall-aarch64（$(wc -c < "$_bin") B）"
	fi
	push_one "$_bin" /opt/desktop/bin/fbwall 755
}

# 首页快照（浏览器启动期那块「立刻就是首页」的底图）。
# 为什么需要：chromium 在 A55 上从 exec 到可交互 4.5~4.9s（分段实测 cage 1.0s /
# 主进程 1.1s / GPU 3.7s / renderer 4.3s），这段里主 plane 是空的。桌面在让出
# DRM master 之前把这张图写进 fb0，点下去第一帧就是首页，真页面起来后同图无缝接上。
# 为什么在这里生成而不是入库：整屏 BGRA 是 14MB（2560x1440x4），入 git 没意义；
# 而且它必须和 browser-home.html 同版本 —— 改了首页却贴旧快照，焦点框会先跳到
# 上一版的卡片上。盒上有 chromium，就地 headless 截一张最省事、也永不过期。
# 幂等：html 没比快照新就跳过。
ensure_home_splash() {
	local _html=$ROOT/desktop/assets/browser-home.html
	[ -f "$_html" ] || return 0
	# 为什么快照里不许有焦点框：首页把「上次停在哪张卡」写在 localStorage，
	# 启动时是从那一格恢复的；快照却是固定的一帧。带框贴上去，4.4s 后真页面
	# 一接管框就跳到另一格 —— 看着就是「自己乱跳」。所以快照拍一张「没有选中」
	# 的干净版：临时副本末尾补一条 CSS 把 :focus 的橙色抹掉，盒子上的真页面不动。
	ssh -n "$HOST" 'bash -s' <<'REMOTE' 2>&1 || FAILED=$((FAILED + 1))
set -e
h=/opt/desktop/deploy/browser-home.html
s=/opt/desktop/assets/home.bgra
p=/opt/desktop/assets/home.png
[ -f "$h" ] || { echo '  跳过 home.bgra（盒上还没有 browser-home.html）'; exit 0; }
if [ -f "$s" ] && [ -f "$p" ] && [ "$s" -nt "$h" ]; then echo '  已是新的 home.bgra（html 未变）'; exit 0; fi
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
cp "$h" "$t/splash.html"
cat >>"$t/splash.html" <<'CSS'
<style>
  /* 只用于生成启动快照：抹掉选中态，避免快照的焦点框和真页面的焦点框对不上 */
  a.card:focus { border-color: #e6e1d8 !important; box-shadow: none !important; }
  a.card:focus .t { color: inherit !important; }
</style>
CSS
# 无头截整屏：--window-size 就是屏分辨率，--hide-scrollbars 免得右侧多一条。
# --disable-gpu 走软件光栅即可，出来的是静态图，不需要 GPU 路径。
chromium --headless=new --disable-gpu --no-sandbox --hide-scrollbars \
	--window-size=2560,1440 --screenshot="$t/h.png" "file://$t/splash.html" >/dev/null 2>&1 \
	|| chromium --headless --disable-gpu --no-sandbox --hide-scrollbars \
		--window-size=2560,1440 --screenshot="$t/h.png" "file://$t/splash.html" >/dev/null 2>&1 \
	|| { echo '  失败 home.bgra（无头截图挂了）'; exit 1; }
cp "$t/h.png" "$p" && chmod 644 "$p"
ffmpeg -y -loglevel error -i "$t/h.png" -pix_fmt bgra -f rawvideo "$s" \
	|| { echo '  失败 home.bgra（ffmpeg 转 BGRA 挂了）'; exit 1; }
echo "  生成 home.bgra（$(wc -c < "$s") B）"
REMOTE
}

# 本机三个落片目录：/root/movie（电影）、/root/music（音乐）、/root/book（书）。
# 为什么要有：NAS 上的东西想本地看就得先拷下来，以前没地方放，全靠手敲 mkdir，
# 换台盒子（125 这种重装过的）就发现「拖片子进来」无处可拖。桌面「本机」进去
# 一眼能看见这三个，不用记路径。
# 幂等：已经有就不动，只报里面几项 —— 绝不清理、不 chown、不覆盖内容。
ensure_local_dirs() {
	local out
	out=$(ssh -n "$HOST" '
		for d in movie music book; do
			if [ -d "/root/$d" ]; then
				printf "  存在  /root/%s（%s 项）\n" "$d" "$(ls -A "/root/$d" 2>/dev/null | wc -l)"
			elif mkdir -p "/root/$d" 2>/dev/null && chmod 755 "/root/$d"; then
				printf "  新建  /root/%s\n" "$d"
			else
				printf "  失败  /root/%s 建不出来（/root 只读？）\n" "$d"
			fi
		done') || true
	printf '%s\n' "$out"
	case "$out" in *失败*) FAILED=$((FAILED + 1));; esac
}

# 合成器跑在 box 用户下（cage/sway 拒绝以 root 起，见 config.lua 的 AS_BOX）。
# 123 上**没有这个用户**（2026-12-17 现场：点微信 1 秒退出，桌面日志里只有
# `install: invalid user 'box'` / `runuser: user box does not exist`）。
# 老盒子是从 125 拷过来的所以有；新盒子/重刷就缺，光推文件补不出来 —— 所以入库。
ensure_box_user() {
	local out
	out=$(ssh -n "$HOST" '
		if id box >/dev/null 2>&1; then
			echo "  存在  用户 box（$(id -u box)）"
		else
			useradd -m -d /home/box -s /usr/sbin/nologin box && echo "  新建  用户 box（$(id -u box)）"
		fi
		# video/render/input：sway 要 DRM + input；audio：走 USB 声卡
		usermod -aG video,render,input,audio box 2>/dev/null
		mkdir -p /home/box/.cache
		chown -R box:box /home/box 2>/dev/null
		# 微信库/登录态原来可能在 /root（以 root 跑过），搬一份给 box
		if [ -d /root/xwechat_files ] && [ ! -d /home/box/xwechat_files ]; then
			cp -a /root/xwechat_files /home/box/ && chown -R box:box /home/box/xwechat_files &&
				echo "  复制  /root/xwechat_files → /home/box/（box 的微信库根目录）"
		fi') || { echo "  失败 建用户 box"; FAILED=$((FAILED + 1)); return 1; }
	printf '%s\n' "$out"
	case "$out" in *失败*) FAILED=$((FAILED + 1));; esac
}

ensure_vim() {
	ssh -n "$HOST" 'mkdir -p /root/.vim/backup /root/.vim/swap /root/.vim/undo' ||
		{ echo "  失败 建 /root/.vim/{backup,swap,undo}"; FAILED=$((FAILED + 1)); return 1; }
	if ! ssh -n "$HOST" 'vim --version 2>/dev/null | tr " " "\n" | grep -qx "+python3"'; then
		echo "  安装 vim-nox（盒上 vim 缺 +python3）"
		ssh -n "$HOST" '
			printf "Types: deb\nURIs: https://mirrors.tuna.tsinghua.edu.cn/debian\nSuites: bookworm bookworm-updates\nComponents: main\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\n\nTypes: deb\nURIs: https://mirrors.tuna.tsinghua.edu.cn/debian-security\nSuites: bookworm-security\nComponents: main\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\n" > /tmp/deploy-tuna.sources
			DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends vim-nox >/dev/null 2>&1
			if [ $? -ne 0 ]; then
				mkdir -p /tmp/deploy-aptlists
				apt-get update -o Dir::Etc::sourcelist=/tmp/deploy-tuna.sources \
					-o Dir::Etc::sourceparts=/dev/null \
					-o Dir::State::lists=/tmp/deploy-aptlists >/dev/null 2>&1
				DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
					-o Dir::Etc::sourcelist=/tmp/deploy-tuna.sources \
					-o Dir::Etc::sourceparts=/dev/null \
					-o Dir::State::lists=/tmp/deploy-aptlists vim-nox >/dev/null 2>&1
			fi
			rm -rf /tmp/deploy-tuna.sources /tmp/deploy-aptlists
			update-alternatives --set vim /usr/bin/vim.nox >/dev/null 2>&1
			true
		' || true
		if ssh -n "$HOST" 'vim --version 2>/dev/null | tr " " "\n" | grep -qx "+python3"'; then
			echo "  完成  vim +python3（/usr/bin/vim.nox）"
		else
			echo "  失败  vim 仍缺 +python3（盒上 /etc/apt 源不可用？）"
			FAILED=$((FAILED + 1))
		fi
	fi
	if ! ssh -n "$HOST" '[ -x /usr/local/bin/fzf ]'; then
		echo "  注意 盒上没有 /usr/local/bin/fzf，:Files/:Buffers 用不了（要 ≥0.63 的 arm64 release 版）"
	fi
	# 桌面「选中 .sh/.py/.lua/.c 按 OK」= launcher:open_text → deploy/view.sh，
	# 它靠 fbterm（mmap /dev/fb0 画字）+ openvt（给 vim 一个真 tty）+ chvt（切到 VT1）
	# 三件套；缺任何一个都不是「报错退出」而是屏幕黑/字不成形，很难从日志看出来。
	for b in vim fbterm openvt chvt; do
		if ! ssh -n "$HOST" "[ -x /usr/bin/$b ]"; then
			echo "  注意 盒上没有 /usr/bin/$b，桌面按 OK 打开脚本会失败（apt-get install -y $b）"
		fi
	done
	# view.sh 里 fbcon 绑回/解绑走 /sys/class/vtconsole/vtcon1/bind，只读挂载或
	# 没有 vtcon1 的话 tty 上画的东西压根送不到显示器（日志里只有一行「提示」）。
	if ! ssh -n "$HOST" '[ -w /sys/class/vtconsole/vtcon1/bind ]'; then
		echo "  注意 /sys/class/vtconsole/vtcon1/bind 不可写，view.sh 的 fbcon 绑定会失效"
	fi
	# 权限：清单推的是 600（fbterm 自己不改，但 .fbtermrc 撞了 644 在别的盒上会被
	# 当成共享配置）；顺手纠一遍，免得 --check 每次都报变更。
	ssh -n "$HOST" 'chmod 600 /root/.fbtermrc 2>/dev/null' || true
}

# 单元落地后收尾：改了文件必须 daemon-reload 才生效，新盒子还得 enable 才不会
# 重启就没了。desktop.service 只 enable 不 start —— 它正在跑当前会话，重启会把
# 用户桌面掀掉；其余三个守护进程（鼠标/微信检测/分辨率适配）没跑就直接拉起来。
ensure_units() {
	units=""
	for u in hdmi-force-on desktop vmoused keybd wx-detect wx-bridge wx-bridge.path display-adapt usb-audio-reset lite-serve resident-heal.timer; do
		f=/etc/systemd/system/$u
		# 名字自带后缀（wx-bridge.path / resident-heal.timer）就按原样查，
		# 否则补 .service。以前只特判 .path，加 .timer 会被拼成 .timer.service。
		case "$u" in *.*) ;; *) f="$f.service" ;; esac
		ssh -n "$HOST" "[ -e $f ]" && units="$units $u"
	done
	[ -n "$units" ] || return 0
	# keybd 的 ExecStart 是 /usr/local/bin/luajit /opt/keybord/keybd.lua 两个绝对路径：
	# 少一个就是 203/EXEC 的 failed，而 failed 比 inactive 更糟（验证时会被当异常，
	# 且 Restart=always 会每 2s 撞一次）。没装 reader 的盒子直接摘掉，别硬 enable。
	# 注意它不握 card0（只抓 /dev/input/event*），play.sh 的 drm_sweep 不会碰它。
	if ! ssh -n "$HOST" "[ -x /usr/local/bin/luajit ] && [ -f /opt/keybord/keybd.lua ]"; then
		units=$(echo " $units " | sed 's/ keybd / /' | sed 's/^ *//;s/ *$//')
		echo "  跳过 keybd（盒上缺 /usr/local/bin/luajit 或 /opt/keybord/keybd.lua）"
		[ -n "$units" ] || { ssh -n "$HOST" "systemctl daemon-reload"; return 0; }
	fi
	# usb-audio-reset 是 oneshot：缺脚本就是 203/EXEC，且它只在开机跑，
	# 手工 start 也不该在播放中把声卡复位掉 —— 只在脚本到位时留在名单里。
	if ! ssh -n "$HOST" "[ -x /opt/player/usb-audio-reset.sh ]"; then
		units=$(echo " $units " | sed 's/ usb-audio-reset / /' | sed 's/^ *//;s/ *$//')
		echo "  跳过 usb-audio-reset（盒上缺 /opt/player/usb-audio-reset.sh）"
		[ -n "$units" ] || { ssh -n "$HOST" "systemctl daemon-reload"; return 0; }
	fi
	# lite-serve 跑的是另一棵树（lite 单独部署的 /root/.local/share/lite），
	# ExecStart 或 LITE_BIN 缺一个就是 203/EXEC 的 failed；而 Restart=always 会
	# 每 3s 撞一次，比 inactive 更吵。只有入口真在才留在名单里。
	# 已经在跑时上面那条 daemon-reload + enable 不会碰它 —— 它持 mem.lock 且
	# 正背着手头这轮会话，绝不能为了「让新配置生效」把它重启掉。
	if ! ssh -n "$HOST" "[ -x /root/.local/share/lite/tools/serve_up.sh ] && [ -x /root/.local/share/lite/tools/lite ]"; then
		units=$(echo " $units " | sed 's/ lite-serve / /' | sed 's/^ *//;s/ *$//')
		echo "  跳过 lite-serve（盒上缺 /root/.local/share/lite/tools/serve_up.sh 或 tools/lite）"
		[ -n "$units" ] || { ssh -n "$HOST" "systemctl daemon-reload"; return 0; }
	fi
	# display-adapt 除了自己的脚本，还要 /usr/local/bin/drm-setmode（改分辨率用，
	# ensure_drmsetmode 从 hevcdec/drmsetmode.c 交叉编）。缺它硬 enable 就是每 120s
	# 产一条 failed —— 直接从名单摘掉，脚本和 timer 照样落盘。
	if ! ssh -n "$HOST" "[ -x /usr/local/bin/drm-setmode ]"; then
		units=$(echo " $units " | sed 's/ display-adapt / /' | sed 's/^ *//;s/ *$//')
		echo "  跳过 display-adapt（盒上没有 /usr/local/bin/drm-setmode）"
		ssh -n "$HOST" "systemctl disable --now display-adapt.timer display-adapt.service >/dev/null 2>&1; true"
		[ -n "$units" ] || { ssh -n "$HOST" "systemctl daemon-reload"; return 0; }
	fi
	# /root/lite.sh 是历史入口（remote.lua 桌面没跑时的兜底起 lite、以及手工 SSH 起
	# lite 都走它）。现在统一到 /opt/desktop/deploy/lite.sh，软链过去免得两份脚本各自
	# 漂移；软链不覆盖真文件（万一盒上有人手写过）。
	ssh -n "$HOST" "if [ -f /opt/desktop/deploy/lite.sh ] && { [ ! -e /root/lite.sh ] || [ -L /root/lite.sh ]; }; then ln -sfn /opt/desktop/deploy/lite.sh /root/lite.sh; fi"
	# AGENTS.md 是**跟着 cwd 走**的：prompt.lua 从 cwd 逐级向上找 AGENTS.md，找不到才
	# 兜底 \$LITE_ROOT/AGENTS.md（lite 自己的通用规则，不是这台盒子的说明书）。
	# 实体唯一实例 = /root/AGENTS.md（清单里 docs/x98h-AGENTS.md），其余只是软链：
	#   /opt/lite                      —— lite-serve.service 的 WorkingDirectory
	#   /root/.local/share/lite/ws     —— 桌面「命令行」图标，lite.sh 里 cd 到这里
	# 软链别覆盖真文件（万一盒上有人单独写过一份）。
	ssh -n "$HOST" 'src=/root/AGENTS.md
		if [ -f "$src" ] && [ ! -L "$src" ]; then
			for d in /opt/lite /root/.local/share/lite/ws; do
				mkdir -p "$d"
				l="$d/AGENTS.md"
				if [ ! -e "$l" ] || [ -L "$l" ]; then ln -sfn "$src" "$l"; fi
			done
		fi'
	ssh -n "$HOST" "systemctl daemon-reload; systemctl enable $units 2>/dev/null >/dev/null
		for u in $units; do
			[ \"\$u\" = desktop ] && continue
			# oneshot 的 usb-audio-reset 只认开机：它会把声卡复位，播放中拉起来就是断音
			[ \"\$u\" = usb-audio-reset ] && continue
			systemctl is-active \"\$u\" >/dev/null 2>&1 || systemctl start \"\$u\" 2>/dev/null
		done
		echo 单元已加载:$(echo $units | tr ' ' ',')"
}

# OCR —— 默认就部署 PP-OCRv5：
#   /opt/desktop/models/  v5 三件（必须齐）+ v4 三件（回落，wx-ocr.lua 的 SETS 表
#                         里 v5 缺件才轮到它）
#   /opt/desktop/lib/libocr_simple.so  盒上 gcc 现场编（20s）
# 模型 21M 不进 git，源默认在开发机 ${OCR_MODELS:-/data/models/ocr}（六件都在），
# 像 reader 字体那样推；库的源码是 lite 仓的 helper/ocrsrc（不在这仓库里）。
# 库不能链 Debian 包的 libonnxruntime.so.1.21 —— 在 A55 上 dlopen 就 SIGILL（rc=132），
# 得链盒上 sherpa 那份 1.28.2（GetApi(21) 向后兼容 1.21 的头）。见 docs §13/§13.1。
OCR_MODELS=${OCR_MODELS:-/data/models/ocr}
OCR_SRC=${OCR_SRC:-$HOME/Desktop/lite/helper/ocrsrc}
OCR_V5="PP-OCRv5_mobile_det.onnx PP-OCRv5_mobile_rec.onnx ppocr_keys_ocrv5.txt"
OCR_V4="ch_PP-OCRv4_det_infer.onnx ch_PP-OCRv4_rec_infer.onnx ppocr_keys_v1.txt"
ensure_ocr() {
	# ---- 模型 ----
	for _f in $OCR_V5; do
		if [ ! -f "$OCR_MODELS/$_f" ]; then
			echo "  缺失  OCR v5 模型 $_f（源目录 $OCR_MODELS 里没有）"
			FAILED=$((FAILED + 1))
			continue
		fi
		push_one "$OCR_MODELS/$_f" "/opt/desktop/models/$_f" 644 "/opt/desktop/models/$_f" || true
	done
	# v4 只当回落：盒上已经有就不动它（123 上的 v4 是另一份导出，跟本机 /data
	# 里那两份 md5/大小都不同，但跑得通；拿没验过的换掉它没意义）。缺了才补。
	for _f in $OCR_V4; do
		_dst=/opt/desktop/models/$_f
		if ssh -n "$HOST" "[ -s $_dst ]"; then
			echo "  保留  $_dst（v4 回落件，盒上已有）"
			continue
		fi
		if [ ! -f "$OCR_MODELS/$_f" ]; then
			echo "  跳过  OCR v4 回落 $_f（盒上没有、$OCR_MODELS 里也没有；v5 齐了就不影响）"
			continue
		fi
		push_one "$OCR_MODELS/$_f" "$_dst" 644 "$_dst" || true
	done
	# ---- 库：源 md5 没变且盒上那份在，就不重编 ----
	for _s in ocr_simple.c stb_image.h rec.inc segment.inc; do
		if [ ! -f "$OCR_SRC/$_s" ]; then
			echo "  跳过 libocr_simple.so（本地没有 $OCR_SRC/$_s，OCR_SRC 可覆盖）"
			return 0
		fi
	done
	_smd5=$(md5sum "$OCR_SRC/ocr_simple.c" | cut -d' ' -f1)
	_r=$(ssh -n "$HOST" 'printf "%s %s" "$(cat /opt/desktop/lib/.ocr-src.md5 2>/dev/null)" "$([ -f /opt/desktop/lib/libocr_simple.so ] && echo y)"')
	if [ "$_r" = "$_smd5 y" ]; then
		echo "  一致  /opt/desktop/lib/libocr_simple.so"
		return 0
	fi
	if [ "$MODE" = check ]; then
		echo "  待编译 libocr_simple.so（盒上 gcc 现场编，源 $OCR_SRC）"
		return 0
	fi
	# 四个源文件一起送（少 stb_image.h 会 "No such file"）；tar 走管道，别加 -n
	ssh -n "$HOST" 'rm -rf /tmp/ocr-build && mkdir -p /tmp/ocr-build'
	if ! tar cf - -C "$OCR_SRC" ocr_simple.c stb_image.h rec.inc segment.inc |
		ssh "$HOST" 'tar xf - -C /tmp/ocr-build'; then
		echo "  失败 libocr_simple.so（源文件送不到盒上）"
		FAILED=$((FAILED + 1)); return 1
	fi
	if ! ssh -n "$HOST" 'set -e
cd /tmp/ocr-build
gcc -O2 -fPIC -shared -o libocr_simple.so ocr_simple.c \
	-I/usr/include/onnxruntime \
	-L/opt/dist/lite-linux-arm64/lib/sherpa -l:libonnxruntime.so \
	-lm -Wl,-rpath,/opt/dist/lite-linux-arm64/lib/sherpa
install -m755 libocr_simple.so /opt/desktop/lib/libocr_simple.so
rm -rf /tmp/ocr-build'; then
		echo "  失败 libocr_simple.so（盒上 gcc 编不出来：缺 gcc 或 /usr/include/onnxruntime）"
		FAILED=$((FAILED + 1)); return 1
	fi
	printf '%s\n' "$_smd5" | ssh "$HOST" 'cat > /opt/desktop/lib/.ocr-src.md5'
	echo "  编译  /opt/desktop/lib/libocr_simple.so（盒上 gcc，源 ocr_simple.c $_smd5）"
	CHANGED=$((CHANGED + 1))
}

verify() {
	echo "== 校验 $HOST =="
	bad=0
	# 1) lua 语法
	# 用 loadfile 而不是 luajit -bl：-bl 走 jit.bc 模块，盒上那份自编译 luajit
	# 没装 jit.* 时会统一报 "unknown luaJIT command or jit.* modules not
	# installed"，于是每个文件都被当成语法错（整段假警报）。loadfile 只过解析器。
	# 文件名走环境变量传，不能当 luajit 的位置参数 —— 那样会把文件直接执行掉。
	err=$(ssh "$HOST" 'LU=
	for c in /usr/local/bin/luajit luajit; do
		command -v "$c" >/dev/null 2>&1 && { LU=$c; break; }
	done
	if [ -z "$LU" ]; then echo "--找不到 luajit"; exit 0; fi
	for f in /opt/desktop/*.lua /opt/desktop/deploy/*.lua /opt/desktop/core/*.lua \
		/opt/desktop/ui/*.lua /opt/desktop/util/*.lua /opt/desktop/ffi/*.lua \
		/opt/desktop/bin/*.lua /opt/player/*.lua $(find /opt/keybord -name "*.lua" 2>/dev/null); do
		[ -f "$f" ] || continue
		LUCHK="$f" "$LU" -e "local _,e=loadfile(os.getenv(\"LUCHK\")) if e then io.stderr:write(e) os.exit(1) end" 2>/dev/null || echo "$f"
	done')
	if [ -n "$err" ]; then
		printf '  语法错 %s\n' $err; bad=$((bad + 1))
	fi
	[ $bad -eq 0 ] && echo "  lua 语法 全部通过"
	# 2) 服务 + 3) 套接字
	# 只查「这台机器上确实装了 unit」的服务：asrd/ttsd/ocrd 这些语音/OCR 守护
	# 仓库里没有实现，一直是 123 上手工装的，新盒子没有很正常 —— 硬查就是误报。
	# 另外三种 inactive 也不算异常，它们本来就不会长期 active：
	#   oneshot  跑完就退（display-adapt 由 timer 触发）
	#   条件未满足 ConditionPathExists 不成立（wx-detect 要等微信登录过）
	#   没装 unit
	# 真算异常的只有 failed，以及想常驻却起不来的 simple/notify 服务。
	for s in desktop vmoused keybd wx-detect wx-bridge display-adapt asrd ttsd ocrd; do
		# is-active 不加 --quiet 会把 inactive/failed 打到 stdout，跟兜底词叠成两行
		st=$(ssh -n "$HOST" "
			if ! systemctl list-unit-files $s.service --no-legend 2>/dev/null | grep -q .; then
				echo 未安装; exit 0
			fi
			if systemctl is-failed --quiet $s.service; then
				# 缺 runtime 依赖导致的 failed 不算部署问题（见 ensure_units）
				if [ \"$s\" = display-adapt ] && [ ! -x /usr/local/bin/drm-setmode ]; then
					echo '依赖缺(drm-setmode)'; exit 0
				fi
				echo failed; exit 0
			fi
			if systemctl is-active --quiet $s.service; then echo active; exit 0; fi
			set -- \$(systemctl show $s.service -p Type -p ConditionResult)
			case \"\$1\$2\" in
			*oneshot*) echo 'oneshot(跑完即退)' ;;
			*ConditionResult=no*) echo '条件未满足' ;;
			*) echo 未启用 ;;
			esac")
		printf '  %-14s %s\n' "$s" "$st"
		case "$st" in
		active|未安装|oneshot*|条件*|依赖缺*) ;;
		*) bad=$((bad + 1)) ;;
		esac
	done
	for s in /run/asrd.sock /run/ttsd.sock /run/ocrd.sock; do
		unit=/etc/systemd/system/$(basename "$s" .sock)d.service
		ssh -n "$HOST" "[ -S $s ] || [ ! -e $unit ]" ||
			{ echo "  缺 socket $s（$unit 已安装却没起 socket）"; bad=$((bad + 1)); }
	done
	# 4) 播放器 ↔ play.sh 的发布约定（pctl.c: PLAY_SH_CANON）
	#    pctl 里首选 /opt/player/play.sh，所以清单必须真的落在那儿、且可执行；
	#    顺手确认没有 /opt/drm/play.sh 这类手工符号链接 —— 有就说明有人又在
	#    现场糊缺口，该改清单/代码，而不是留着链接。
	if ssh -n "$HOST" '[ -x /opt/player/play.sh ]'; then
		echo "  play.sh   /opt/player/play.sh 可执行"
	else
		echo "  失败 play.sh  /opt/player/play.sh 缺失或不可执行（pctl 的 seek/退出会静默失效）"
		bad=$((bad + 1))
	fi
	# 4b) /opt/ffmpeg-hw/{ffmpeg,ffprobe}：play.sh 起播探测的快路径。缺了不会坏
	#     （退回系统 5.1），只是每次起播白等 3s，所以缺了算异常、是别的构建只提示。
	for _b in "ffmpeg:$FFMPEG_DST:$FFMPEG_MD5" "ffprobe:$FFMPEG_DST_P:$FFPROBE_MD5"; do
		_n=${_b%%:*}; _r=${_b#*:}; _d=${_r%:*}; _want=${_r##*:}
		ffr=$(ssh -n "$HOST" "if [ -x $_d ]; then
				echo \"\$(md5sum $_d | cut -d' ' -f1) \$($_d -version 2>/dev/null | head -1 | awk '{print \$3}')\"
			fi")
		case "$ffr" in
		"") echo "  警告 $_n  $_d 缺失（起播探测退回系统 5.1，慢 ~3s）" ;;
		"$_want "*) echo "  $(printf '%-9s' "$_n") $_d 本产线（${ffr#* }）" ;;
		*) echo "  $(printf '%-9s' "$_n") $_d 另一份构建（${ffr}）" ;;
		esac
	done
	lnk=$(ssh -n "$HOST" 'ls -l /opt/drm/play.sh /opt/desktop/bin/play.sh 2>/dev/null')
	if [ -n "$lnk" ]; then
		echo "  警告 play.sh 存在手工符号链接，应删掉并靠清单发布："
		echo "$lnk" | sed 's/^/        /'
		bad=$((bad + 1))
	fi
	# 4c) OCR：默认走 PP-OCRv5（三件模型在 /opt/desktop/models + 盒上现编的
	#     libocr_simple.so）。缺模型 = 识别直接不可用，算异常；v4 回落件缺了只提示。
	_ocr_missing=
	for _f in $OCR_V5; do
		ssh -n "$HOST" "[ -s /opt/desktop/models/$_f ]" || _ocr_missing="$_ocr_missing $_f"
	done
	if [ -n "$_ocr_missing" ]; then
		echo "  失败 OCR  v5 模型缺:${_ocr_missing}（/opt/desktop/models）"
		bad=$((bad + 1))
	else
		echo "  OCR        v5 模型齐（/opt/desktop/models）"
	fi
	if ssh -n "$HOST" '[ -f /opt/desktop/lib/libocr_simple.so ]'; then
		echo "  OCR 库     /opt/desktop/lib/libocr_simple.so（$(ssh -n "$HOST" 'md5sum /opt/desktop/lib/libocr_simple.so' | cut -d' ' -f1)）"
	else
		echo "  失败 OCR 库  /opt/desktop/lib/libocr_simple.so 缺失（wx-ocr.lua 起不来）"
		bad=$((bad + 1))
	fi
	# 5) lite 上岗自举三件套：截图入口、抓主平面后端、工作区说明书。
	#    新盒子「刷完系统 + 装好 lite 就干活」全押在这三样上，缺一个都得上手补。
	verify_bootstrap
	echo "  健康检查：$( [ $bad -eq 0 ] && echo 通过 || echo "$bad 项异常" )"
	return $bad
}

verify_bootstrap() {
	for f in /root/shot.sh /opt/desktop/bin/shot.sh; do
		if ssh -n "$HOST" "[ -x $f ]"; then
			echo "  shot.sh    $f 可执行"
		else
			echo "  失败 shot.sh  $f 缺失或不可执行（截图只能手工敲 grabplane）"
			bad=$((bad + 1))
		fi
	done
	if ssh -n "$HOST" '[ -x /opt/drm/grabplane-aarch64 ]'; then
		echo "  grabplane  /opt/drm/grabplane-aarch64 可执行"
	else
		echo "  失败 grabplane  /opt/drm/grabplane-aarch64 缺失（shot.sh 第 2 档不可用，"
		echo "        121 曾经就没有这份；盒子同款也请跑一遍 tools/deploy-opt.sh --host）"
		bad=$((bad + 1))
	fi
	if ssh -n "$HOST" '[ -x /opt/drm/v4l2hevc-aarch64 ]'; then
		echo "  播放器  /opt/drm/v4l2hevc-aarch64 可执行（$(ssh -n "$HOST" 'md5sum /opt/drm/v4l2hevc-aarch64' | cut -d' ' -f1)）"
		if ssh -n "$HOST" '[ -L /root/v4l2hevc-aarch64 ]'; then
			echo "  收编  /root/v4l2hevc-aarch64 -> /opt/drm/v4l2hevc-aarch64"
		elif ssh -n "$HOST" '[ -e /root/v4l2hevc-aarch64 ]'; then
			_r=$(ssh -n "$HOST" 'md5sum /root/v4l2hevc-aarch64' | cut -d' ' -f1)
			_l=$(ssh -n "$HOST" 'md5sum /opt/drm/v4l2hevc-aarch64' | cut -d' ' -f1)
			if [ "$_r" = "$_l" ]; then
				echo "  一致  /root/v4l2hevc-aarch64（同一份二进制，只是还没做成软链）"
			else
				echo "  注意  /root/v4l2hevc-aarch64（$_r）与真身（$_l）不同 —— 脚本探测顺序决定跑哪份"
			fi
		fi
	else
		echo "  失败 播放器  /opt/drm/v4l2hevc-aarch64 缺失（play.sh 找不到 BIN，起播即失败）"
		bad=$((bad + 1))
	fi
	if ssh -n "$HOST" '[ -s /root/AGENTS.md ]'; then
		md5=$(ssh -n "$HOST" 'md5sum /root/AGENTS.md' | cut -d' ' -f1)
		echo "  AGENTS.md  /root/AGENTS.md  $md5"
		# 唯一实例 + 软链：哪个 cwd 少了，那一次 lite 就静默退回通用规则
		for d in /opt/lite /root/.local/share/lite/ws; do
			if ssh -n "$HOST" "[ \"\$(readlink \"$d/AGENTS.md\" 2>/dev/null)\" = /root/AGENTS.md ]"; then
				echo "  软链  $d/AGENTS.md -> /root/AGENTS.md"
			else
				echo "  失败  $d/AGENTS.md 不是指向 /root/AGENTS.md 的软链（从该目录起 lite 读不到本机说明书）"
				bad=$((bad + 1))
			fi
		done
	else
		echo "  失败 AGENTS.md  /root/AGENTS.md 缺失（lite 起来没有上下文，等于新手）"
		bad=$((bad + 1))
	fi
	# 分辨率手册：AGENTS.md 里那句「分辨率不对/换屏 → read /root/display.md」得真有东西可读
	if ssh -n "$HOST" '[ -s /root/display.md ]'; then
		echo "  display.md  /root/display.md  $(ssh -n "$HOST" 'md5sum /root/display.md' | cut -d' ' -f1)"
	else
		echo "  失败 display.md  /root/display.md 缺失（分辨率不对时 AGENTS.md 指的 read 会落空）"
		bad=$((bad + 1))
	fi
}

[ "$MODE" = verify ] || deploy
if [ "$BOOT" = 1 ]; then
	# 同款盒子只跑了自举三件套，就别拿 123 的全套服务/播放器约定去判它异常。
	echo "== 校验 $HOST（lite 上岗自举）=="
	bad=0
	verify_bootstrap
	echo "  健康检查：$( [ $bad -eq 0 ] && echo 通过 || echo "$bad 项异常" )"
	rc=$bad
else
	verify
	rc=$?
fi
[ "$MODE" = check ] && exit 0
exit $rc

#!/bin/sh
# deploy/lite.sh — 桌面上「命令行」图标的后端：把 lite 的 TUI 摆到 VT1 上跑。
#
# 为什么不是简单 exec 一个 shell：
#   1. 桌面用的 DRM 直出，退出前它先 fbcon.hold()（vtconsole/vtcon1/bind=0）
#      再释放 master。fbcon 不绑回来，tty1 的字符根本没人画。
#   2. keybd 常驻并且在 evdev 上做了 EVIOCGRAB，键盘事件到不了 tty ——
#      不停掉它，命令行里一个键都敲不进去。
#   3. openvt 把子进程的 stdin/stdout 直接指到 /dev/tty1，lite TUI 才拿得到
#      一个真 tty（桌面启动子进程时是把 stdin 接到 /dev/null 的）。
#
# 退出路径反过来走：解绑 fbcon（回到桌面持有 master 前的状态）→ 拉起 keybd
# → 桌面 run() 结束后自己 resume。全程不动 desktop.service。
set -u

LITE=${LITE_BIN:-/root/.local/share/lite/tools/lite}
VTCON=${VTCON_BIND:-/sys/class/vtconsole/vtcon1/bind}
LOG=/tmp/lite-tty.log
VT=${TERM_VT:-1}

say() { echo "[lite.sh $(date +%H:%M:%S)] $*"; }

[ -x "$LITE" ] || { echo "[lite.sh] 找不到 $LITE"; exit 1; }

kb=no
if systemctl is-active --quiet keybd; then
	# keybd 停掉才放得开 evdev 独占；起不动也只是少个遥控，不拦着进命令行
	if systemctl stop keybd; then kb=yes; say "keybd 已停（键盘交还 tty）"
	else say "提示：keybd 停不下来，键盘可能还是被它独占"; fi
fi

cleanup() {
	local rc=$?
	if [ -w "$VTCON" ] && [ "$(cat "$VTCON" 2>/dev/null)" != 0 ]; then
		echo 0 > "$VTCON" 2>/dev/null && say "fbcon 已解绑（交还给桌面）"
	fi
	[ "$kb" = yes ] && systemctl start keybd && say "keybd 已恢复"
	exit $rc
}
trap cleanup INT TERM HUP QUIT EXIT

# 桌面已 suspend，fbcon 还绑在 0 上；绑回去 tty1 才有画面。
# 这一步会让 CRTC 切到 fbcon 自己的模式，退出时再解绑由桌面摆回原分辨率，
# 一进一出会闪一下 —— 这是 fbcon 与 DRM 直出共存的代价，play.sh 同样如此。
if [ -w "$VTCON" ]; then
	echo 1 > "$VTCON" 2>/dev/null || say "提示：$VTCON 写不进去"
else
	say "提示：$VTCON 不可写，tty1 可能是黑屏"
fi

# 8x16 在 2560x1440 上是 320x90 格，太小，换粗一点的（有就换，没有就算了）
for f in /usr/share/consolefonts/Lat15-Terminus16.psf.gz \
         /usr/share/consolefonts/Latin1-Terminus16.psf.gz; do
	[ -r "$f" ] && { setfont "$f" 2>/dev/null && break; }
done

say "VT$VT 上启动 lite（退出：遥控「返回」= ESC，或 lite 里 /exit、Ctrl+D）"
# LITE_ESC_QUIT=1：让 lite 把空闲时的 ESC（遥控「返回」）当成退出键 —— 电视上只有遥控，
# 没有 Ctrl+D 可敲。lite 里必须同时支持孤立 ESC 超时派发（tui/input.lua 的 flush）。
export LITE_ESC_QUIT=1
cd /root || cd /
# -w 等 lite 退出，-s 切到该 VT，-f 允许占用已有 getty 的 VT
openvt -c "$VT" -w -s -f -- "$LITE" >>"$LOG" 2>&1
say "lite 已退出（rc=$?），回桌面"

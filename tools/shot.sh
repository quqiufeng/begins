#!/bin/sh
# shot.sh —— 盒子共用截图：谁在出图就让谁拍
#
# 用法: shot.sh [输出.png]
#     默认 /tmp/shot-HHMMSS.png
#
# **所有截图都走这一条**（用户口径 2026-12-17：截图都走这里）。按「屏幕现在归谁」
# 分档，谁出图谁拍：
#   1) desktop 在跑  -> 走它的 automation socket，app.capture（SDL_RenderReadPixels，
#                       读自己的 renderer，不需要 master）
#   2) wayland 合成器在跑（微信会话 sway / lite 栏 sway） -> grim 抓合成结果。
#      它跑在合成器内部，**不需要 DRM master、也不需要 root** —— box 身份唯一
#      真能出图的路。2026-12-17 实测：box 跑 grabplane 会 `prime: No such file or
#      directory`（主平面在 sway 手里），grim 则正常出 2560x1440。
#   3) 没人占屏  -> grabplane 抓主平面（要 /dev/dri/card0 + 权限；它自己把 BGRA
#                   编成 PNG（zlib 静态链），给 .png 就是成品）
# 报错文本就是判据：
#   「没有活动 CRTC/fb」= 根本没在出图（无 scanout），不是权限问题
#   「EACCES/Permission denied」= 有人在出图，master 不在你手里
#   全档都失败才报错，并把每档的 rc 串起来（别只留最后一个，排错靠它）

set -u

OUT=${1:-/tmp/shot-$(date +%H%M%S).png}
SOCK=/tmp/desktop-automation.sock
GRAB=${GRAB:-/opt/drm/grabplane-aarch64}
GRIM=${GRIM:-/usr/bin/grim}

die() { echo "shot: $*" >&2; exit 1; }

# 抓取成功 = rc=0 **且** 文件真有内容（旧图残留 / 半张图都不算）
shot_ok() {
	[ -s "$1" ] || return 1
	[ "$(dd if="$1" bs=1 count=4 2>/dev/null | od -An -c | tr -d ' \n')" = '211PNG' ]
}


# 谁把 /dev/dri/card0 打开了（报错时告诉用户该找谁要图）
holders() {
	for p in /proc/[0-9]*/fd; do
		[ -e "$p" ] || continue
		for f in "$p"/*; do
			t=$(readlink "$f" 2>/dev/null) || continue
			[ "$t" = /dev/dri/card0 ] || continue
			pid=${p#/proc/}; pid=${pid%/fd}
			echo "  pid=$pid $(cat /proc/$pid/comm 2>/dev/null) $(tr '\0' ' ' </proc/$pid/cmdline 2>/dev/null | cut -c1-80)"
			break
		done
	done
}

# --- 1) desktop 在跑：让它自己拍 -------------------------------------------
ERR=
if [ -S "$SOCK" ]; then
	req=$(printf '{"cmd":"call","fn":"app.capture","args":{"path":"%s"}}' "$OUT")
	ans=$(printf '%s\n' "$req" | timeout 8 python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(6)
s.connect(sys.argv[1])
s.sendall(sys.stdin.buffer.read())
s.shutdown(socket.SHUT_WR)
out = b""
while True:
    b = s.recv(65536)
    if not b: break
    out += b
sys.stdout.write(out.decode("utf-8", "replace"))
' "$SOCK" 2>/dev/null)

	case "$ans" in
	*'"ok":true'*|*'"path"'*)
		shot_ok "$OUT" && { echo "$OUT"; exit 0; }
		ERR="$ERR desktop:socket 没产出 $OUT;"
		;;
	*'renderer'*)
		ERR="$ERR desktop:已交出显示器(外部 app 在跑,拒绝代拍);"
		;;
	*)
		ERR="$ERR desktop:socket 无应答;"
		;;
	esac
	# 非致命，继续往下试
fi

# --- 2) wayland 合成器在跑：grim 抓合成结果 --------------------------------
# 微信会话（sway，/run/user/1000）里主平面在 sway 手里：box 身份 GETFB 出来的
# fb 走 prime 换 fd 直接 ENOENT（`prime: No such file or directory`），grabplane
# 这条路对 box 完全不通；grim 跑在合成器内部截，**不需要 DRM master、不需要 root**。
# 先试环境里已指着的 WAYLAND_DISPLAY，没有再扫 /run/user/*/wayland-*（root 也连得上）。
# 以前这段逻辑散在 wx-login.lua 的 ensure_wl 里，现在统一收进 shot.sh。
try_grim() {
	[ -x "$GRIM" ] || return 1
	if [ -n "${WAYLAND_DISPLAY:-}" ] && [ -n "${XDG_RUNTIME_DIR:-}" ] \
	   && [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; then
		rm -f "$OUT"
		timeout 8 "$GRIM" "$OUT" >/dev/null 2>&1 && shot_ok "$OUT" && return 0
	fi
	for s in /run/user/*/wayland-*; do
		[ -S "$s" ] || continue
		rm -f "$OUT"
		XDG_RUNTIME_DIR=${s%/*} WAYLAND_DISPLAY=${s##*/} \
			timeout 8 "$GRIM" "$OUT" >/dev/null 2>&1 && shot_ok "$OUT" && return 0
	done
	rm -f "$OUT"
	return 1
}
if try_grim; then echo "$OUT"; exit 0; fi
ERR="$ERR grim:无 wayland 输出或抓取失败;"

# --- 3) 没人占屏：grabplane 抓主平面 --------------------------------------
if [ ! -x "$GRAB" ]; then
	die "全档失败（$ERR 且缺 $GRAB）"
fi
rm -f "$OUT"
hdr=$("$GRAB" /dev/dri/card0 "$OUT" 2>&1)
rc=$?

case "$hdr" in
*"没有活动 CRTC/fb"*)
	echo "shot: 屏幕当前没有 scanout（没 app 在出图，HDMI 也无信号）" >&2
	echo "shot: 先让 desktop/reader/player 起来再截" >&2
	rm -f "$OUT"; exit 3
	;;
*EACCES*|*"Permission denied"*|*"Operation not permitted"*)
	echo "shot: master 被别人拿着，抢不到：" >&2
	holders >&2
	echo "shot: 让持有者自己拍（desktop: app.capture / sway: grim / player: 帧落盘）" >&2
	rm -f "$OUT"; exit 4
	;;
esac
[ "$rc" = 0 ] || {
	# grabplane 的失败原因（像 box 身份的 `prime: No such file or directory`）
	# 要跟前面几档一起报出来，不然只剩一句「rc=1」根本看不出是谁挡的
	echo "$hdr" >&2
	rm -f "$OUT"
	die "全档失败（$ERR grabplane rc=$rc）"
}
shot_ok "$OUT" || {
	rm -f "$OUT"
	die "grabplane 没产出 PNG：$hdr（盒上那份是旧的？跑 tools/deploy-opt.sh 推新版）"
}
echo "$OUT"

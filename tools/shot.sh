#!/bin/sh
# shot.sh —— 盒子共用截图：谁在出图就让谁拍，没人出图才 grabplane
#
# 用法: shot.sh [输出.png]
#     默认 /tmp/shot-HHMMSS.png
#
# 为什么不是一条 grabplane 走到底：grabplane 靠 GETFB + PRIME_HANDLE_TO_FD 去读
# 「别人」的 fb，必须自己持有 DRM master；master 在 desktop/player 手里时它只会
# EACCES。所以这里按「屏幕现在归谁」分档：
#   1) desktop 在跑  -> 走它的 automation socket，app.capture（SDL_RenderReadPixels，
#                       读自己的 renderer，不需要 master）
#   2) 没有 app 占屏  -> grabplane 抓主平面。它自己把 BGRA 编成 PNG（zlib 静态链），
#                       给 .png 就是成品，不用再转；给 .raw 才是裸数据
#   3) 外部 app 占屏  -> 明确报错，让那个 app 自己落盘（它才是 master）
# 报错文本就是判据：
#   「没有活动 CRTC/fb」= 根本没在出图（无 scanout），不是权限问题
#   「EACCES/Permission denied」= 有人在出图，master 不在你手里

set -u

OUT=${1:-/tmp/shot-$(date +%H%M%S).png}
SOCK=/tmp/desktop-automation.sock
GRAB=${GRAB:-/opt/drm/grabplane-aarch64}

die() { echo "shot: $*" >&2; exit 1; }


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
		[ -s "$OUT" ] && { echo "$OUT"; exit 0; }
		;;
	*'renderer'*)
		echo "shot: desktop 已交出显示器（外部 app 在跑），它拒绝代拍" >&2
		;;
	esac
	# 非致命，继续往下试 grabplane
fi

# --- 2) 没人占屏：grabplane 抓主平面 --------------------------------------
[ -x "$GRAB" ] || die "找不到 $GRAB"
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
	echo "shot: 让持有者自己拍（desktop: app.capture / player: 帧落盘 / reader: capture）" >&2
	rm -f "$OUT"; exit 4
	;;
esac
[ "$rc" = 0 ] || { echo "$hdr" >&2; rm -f "$OUT"; exit 1; }
[ -s "$OUT" ] || die "grabplane 没产出 $OUT：$hdr"

# grabplane 自己就把 BGRA 编成 PNG 了（zlib 静态链，见 tools/chrome3/grabplane.c）。
# 万一盒上还是老二进制，它会按 .raw 的写法吐裸数据 —— 那样 OUT 里没有 PNG 魔数，
# 这里直接点出来，别让一个坏图悄悄流到后面。
if [ "$(head -c 8 "$OUT" | od -An -c | tr -d ' \n')" != '211PNG\r\n032\n' ]; then
	rm -f "$OUT"
	die "grabplane 吐的不是 PNG（盒上那份是旧的？跑 tools/deploy-opt.sh 推新版）"
fi
echo "$OUT"

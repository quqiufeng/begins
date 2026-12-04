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
#   2) 没有 app 占屏  -> grabplane 抓主平面，尺寸/pitch 用它自己打印的真值
#   3) 外部 app 占屏  -> 明确报错，让那个 app 自己落盘（它才是 master）
# 报错文本就是判据：
#   「没有活动 CRTC/fb」= 根本没在出图（无 scanout），不是权限问题
#   「EACCES/Permission denied」= 有人在出图，master 不在你手里

set -u

OUT=${1:-/tmp/shot-$(date +%H%M%S).png}
SOCK=/tmp/desktop-automation.sock
GRAB=${GRAB:-/opt/drm/grabplane-aarch64}
RAW=/tmp/.shot-plane-$$.raw

die() { echo "shot: $*" >&2; rm -f "$RAW"; exit 1; }

# BGRA raw（行距 PITCH）→ PNG。ffmpeg 本机没有 png 编码器，只能用 zlib 自己拼。
raw2png_py=$(cat <<'PYEOF'
import sys, zlib, struct
raw, out, w, h, pitch = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
data = open(raw, "rb").read()
rows = []
for y in range(h):
    o = y * pitch
    line = data[o:o + w * 4]
    if len(line) < w * 4:
        line = line.ljust(w * 4, b"\0")
    # BGRA -> RGB，去掉 alpha 也顺手省 1/4 体积
    rgb = bytearray(w * 3)
    rgb[0::3] = line[2::4]
    rgb[1::3] = line[1::4]
    rgb[2::3] = line[0::4]
    rows.append(b"\x00" + bytes(rgb))
def chunk(t, d):
    c = t + d
    return struct.pack(">I", len(d)) + c + struct.pack(">I", zlib.crc32(c) & 0xffffffff)
png = b"\x89PNG\r\n\x1a\n"
png += chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(b"".join(rows), 6))
png += chunk(b"IEND", b"")
open(out, "wb").write(png)
PYEOF
)
shot_raw2png() { printf '%s' "$raw2png_py" | python3 - "$@" ; }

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
rm -f "$RAW"
hdr=$("$GRAB" /dev/dri/card0 "$RAW" 2>&1)
rc=$?

case "$hdr" in
*"没有活动 CRTC/fb"*)
	echo "shot: 屏幕当前没有 scanout（没 app 在出图，HDMI 也无信号）" >&2
	echo "shot: 先让 desktop/reader/player 起来再截" >&2
	rm -f "$RAW"; exit 3
	;;
*EACCES*|*"Permission denied"*|*"Operation not permitted"*)
	echo "shot: master 被别人拿着，抢不到：" >&2
	holders >&2
	echo "shot: 让持有者自己拍（desktop: app.capture / player: 帧落盘 / reader: capture）" >&2
	rm -f "$RAW"; exit 4
	;;
esac
[ "$rc" = 0 ] || { echo "$hdr" >&2; rm -f "$RAW"; exit 1; }
[ -s "$RAW" ] || die "grabplane 没产出 $RAW：$hdr"

# 尺寸不写死，取 grabplane 打印的真值: "fb 2560x1440 pitch=10240 bpp=32 handle=.."
geo=$(printf '%s\n' "$hdr" | sed -n 's/.*fb \([0-9][0-9]*\)x\([0-9][0-9]*\) pitch=\([0-9][0-9]*\).*/\1 \2 \3/p' | head -1)
[ -n "$geo" ] || die "解析不出 fb 尺寸：$hdr"
W=$(echo "$geo" | cut -d' ' -f1)
H=$(echo "$geo" | cut -d' ' -f2)
PITCH=$(echo "$geo" | cut -d' ' -f3)
PW=$((PITCH / 4))

# 转 PNG 不用 ffmpeg：这台机器的 ffmpeg 编不出 png（只有 bmp/mjpeg/ppm），
# 所以走 python3 的 zlib 直接写 PNG（标准库，无依赖），按 pitch 逐行裁到真宽。
shot_raw2png "$RAW" "$OUT" "$W" "$H" "$PITCH" || { rm -f "$RAW"; die "raw → PNG 失败"; }

rm -f "$RAW"
[ -s "$OUT" ] || die "没写出 $OUT"
echo "$OUT"

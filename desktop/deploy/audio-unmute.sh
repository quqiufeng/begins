#!/bin/sh
# USB 音频设备枚举后把硬件 mixer 开到最大。
#
# 为什么需要这个：USB 小尾巴/声卡的 volume 是 DAC 内部 mixer，掉电即丢，
# 每次重新枚举（插拔、换口、重启）都回到出厂默认——实测 LC2100 是 47/63
# = 75% = -16dB。接有源音箱时音箱功放把这个衰减盖掉了，接耳机就表现为
# 「完全没声音」。play.sh 起播时会 _mixer_open（同款逻辑），但手动 aplay、
# 或播放器先起后被重新枚举的场景不在它覆盖范围内，所以这里补一道。
#
# 按控件「类型」开，不按名字猜：BOOLEAN→on，INTEGER→100%。
# capture/mic/boost/反相/枚举路由不碰（webcam 的同款卡不能把 mic 拉满）。
set -u

# 可选参数：只处理某个卡号；不给则扫所有 USB 音频卡
ONLY="${1:-}"

# 等内核把 mixer 控件建出来，最多重试 ~10s（udev RUN 时控件可能还没就绪）
_wait=0
while [ "$_wait" -lt 20 ]; do
	_found=0
	for _c in /proc/asound/card[0-9]*; do
		[ -e "$_c/usbid" ] || continue
		_n=${_c##*/card}
		if [ -n "$ONLY" ] && [ "$_n" != "$ONLY" ]; then
			continue
		fi
		_more=$(amixer -c "$_n" contents 2>/dev/null | awk -F"'" '
			/^numid=/ {
				if (match($0, /numid=[0-9]+/)) id = substr($0, RSTART + 6, RLENGTH - 6)
				n = (NF >= 2) ? $2 : ""
				next
			}
			/; type=/ {
				t = $0; sub(/.*type=/, "", t); sub(/,.*/, "", t)
				if (n != "" && n !~ /Capture|Boost|Mic|Reversed|Source/)
					print id "|" t
				n = ""
			}
		' | while IFS="|" read -r _id _t; do
			case "$_t" in
			BOOLEAN) amixer -c "$_n" cset numid="$_id" on >/dev/null 2>&1 ;;
			INTEGER) amixer -c "$_n" cset numid="$_id" 100% >/dev/null 2>&1 ;;
			esac
		done)
		# 判断控件是否已就绪：一个 INTEGER 都没设上说明还没建出来
		if amixer -c "$_n" contents 2>/dev/null | grep -q "; type=INTEGER"; then
			_found=1
			logger -t audio-unmute "card$_n usbid=$(cat "$_c/usbid" 2>/dev/null) mixer→100%" 2>/dev/null
		fi
	done
	[ "$_found" = 1 ] && break
	sleep 0.5
	_wait=$((_wait + 1))
done

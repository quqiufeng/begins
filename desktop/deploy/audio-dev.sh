#!/bin/sh
# /opt/player/audio-dev.sh — 音频输出设备的选择/探测（music.sh、play.sh 共用）
#
# 为什么需要它：卡号会变（USB 拔插、驱动加载顺序），以前脚本里写死
# CARD=LC2100 / 或「第一张带 usbid 的卡」，换个声卡就哑，而且用户没法自己切。
# 这里只做一件事：把「当前该用哪张卡」算出来，能指定、能列、能试。
#
# 用法：
#   audio-dev.sh list            列出所有能放音的卡（标出当前用的、忙的）
#   audio-dev.sh get             打印 mpv 风格设备：alsa/plughw:CARD=LC2100,DEV=0
#   audio-dev.sh node            打印 ALSA 节点：/dev/snd/pcmC3D0p（aout/play.sh 用）
#   audio-dev.sh card            只打印卡名（混音器 amixer -c 用）
#   audio-dev.sh set <名字|序号>  指定用哪张（LC2100 / 3 / card3 / HDMI 都认）
#   audio-dev.sh auto            清掉指定，回到自动（优先 HDMI，其次 USB/板载）
#   audio-dev.sh test [名字|序号] 用 4 秒正弦试一下哪张卡真出声
#
# 选择顺序（auto）：
#   1) 用户指定（$AUDIO_DEV_FILE，默认 /opt/player/audio.dev）里那张，还在、还能放音、不忙
#   2) 第一张空闲的 HDMI/板载卡（有 /proc/asound/cardN/eld#*）
#   3) 第一张空闲的 USB 声卡（有 /proc/asound/cardN/usbid）
#   4) 其它板载 codec
# 全部忙/不存在 → 退到第一张能放音的卡，至少别静默退出。
set -u

CFG=${AUDIO_DEV_FILE:-/opt/player/audio.dev}

say() { echo "audio-dev: $*" >&2; }

# 能放音的卡：aplay -l 的输出里 card N: ID [desc], device M: ...
# 只出现在这里的才是 playback（纯麦克风的卡，比如 Jieli UACDemoV1.0，不会出现）
cards() {
	aplay -l 2>/dev/null | sed -n 's/^card \([0-9]*\): \([^ ]*\) \[.*\], device \([0-9]*\):.*/\1 \2 \3/p'
}

is_busy() { # $1=card 号 $2=dev
	fuser "/dev/snd/pcmC$1D$2p" >/dev/null 2>&1
}

is_usb() { [ -e "/proc/asound/card$1/usbid" ]; }

is_hdmi() { # 有 eld#* = 走 HDMI 的卡（DDC 死透用固件 EDID 时 monitor_name 是空的，不能只认它）
	[ -n "$(ls /proc/asound/card$1/eld#* 2>/dev/null)" ]
}

# 把 "LC2100" / "3" / "card3" / "alsa/plughw:CARD=LC2100,DEV=0" 归一成 "卡号 卡名 dev"
resolve() {
	_w=$1
	case "$_w" in
	alsa/*) _w=$(printf '%s' "$_w" | sed -n 's/.*CARD=\([^,]*\).*/\1/p') ;;
	/dev/snd/pcmC*D*p) _w=$(printf '%s' "$_w" | sed 's#.*/pcmC##; s#D.*##') ;;
	card*) _w=${_w#card} ;;
	esac
	cards | while read -r i id d; do
		if [ "$i" = "$_w" ] || [ "$id" = "$_w" ]; then echo "$i $id $d"; break; fi
	done
}

pick() {
	# 1) 用户指定
	if [ -f "$CFG" ]; then
		_w=$(head -n1 "$CFG" | tr -d ' \t\r')
		if [ -n "$_w" ]; then
			_r=$(resolve "$_w")
			if [ -n "$_r" ]; then
				set -- $_r
				is_busy "$1" "$3" || { echo "$1 $2 $3"; return 0; }
				say "指定的 $_w 正被占用，自动另选"
			else
				say "指定的 $_w 不在了（拔了/改名了），自动另选"
			fi
		fi
	fi
	# 2) 空闲 HDMI → 3) USB → 4) 其它板载
	for _pass in hdmi usb other; do
		cards | while read -r i id d; do
			is_busy "$i" "$d" && continue
			case "$_pass" in
			hdmi)  is_usb "$i" && continue; { [ "$id" = "HDMI" ] || is_hdmi "$i"; } || continue ;;
			usb)   is_usb  "$i" || continue ;;
			other) is_usb "$i" && continue; { [ "$id" = "HDMI" ] || is_hdmi "$i"; } && continue ;;
			esac
			echo "$i $id $d"; exit 0
		done | head -n1 | grep . && return 0
	done
	# 5) 兜底：哪怕忙，也给它第一张
	cards | head -n1
}

cur() { pick; }

cmd=${1:-get}
case "$cmd" in
list)
	cards | while read -r i id d; do
		_tag=""
		is_usb "$i" && _tag="USB"
		[ -z "$_tag" ] && { [ "$id" = "HDMI" ] || is_hdmi "$i"; } && _tag="HDMI"
		[ -z "$_tag" ] && _tag="板载"
		_st="空闲"; is_busy "$i" "$d" && _st="占用中"
		echo "card$i  $id  dev$d  [$_tag] $_st  /dev/snd/pcmC${i}D${d}p"
	done
	_c=$(cur)
	if [ -n "$_c" ]; then
		set -- $_c
		echo "-- 当前: card$1 $2 dev$3${CFG:+（$( [ -f "$CFG" ] && echo "已指定，见 $CFG" || echo "自动" )）}"
	fi
	;;
get)
	_c=$(cur); [ -n "$_c" ] || { say "没有能放音的声卡"; exit 1; }
	set -- $_c; echo "alsa/plughw:CARD=$2,DEV=$3"
	;;
node)
	_c=$(cur); [ -n "$_c" ] || { say "没有能放音的声卡"; exit 1; }
	set -- $_c; echo "/dev/snd/pcmC$1D$3p"
	;;
card)
	_c=$(cur); [ -n "$_c" ] || exit 1
	set -- $_c; echo "$2"
	;;
set)
	[ $# -ge 2 ] || { say "用法: audio-dev.sh set <LC2100|3|card3|HDMI>"; exit 2; }
	_r=$(resolve "$2")
	[ -n "$_r" ] || { say "$2 不是能放音的声卡，先 list 看看"; exit 1; }
	set -- $_r
	printf '%s\n' "$2" >"$CFG"
	say "已指定 card$1 $2（$CFG）"
	echo "alsa/plughw:CARD=$2,DEV=$3"
	;;
auto)
	rm -f "$CFG"
	say "已恢复自动选择"
	_c=$(cur); [ -n "$_c" ] || exit 1
	set -- $_c; echo "alsa/plughw:CARD=$2,DEV=$3"
	;;
test)
	_w=${2:-}
	if [ -n "$_w" ]; then
		_r=$(resolve "$_w")
		[ -n "$_r" ] || { say "$_w 不是能放音的声卡"; exit 1; }
	else
		_r=$(cur)
	fi
	[ -n "$_r" ] || { say "没有能放音的声卡"; exit 1; }
	set -- $_r
	say "在 card$1 $2 上放 4 秒 440Hz…"
	timeout 8 mpv --no-config --vo=null --ao=alsa \
		--audio-device="alsa/plughw:CARD=$2,DEV=$3" --volume=60 \
		"av://lavfi:sine=frequency=440:d=4" >/dev/null 2>&1
	;;
*)
	say "未知命令: $cmd（list|get|node|card|set|auto|test）"; exit 2 ;;
esac

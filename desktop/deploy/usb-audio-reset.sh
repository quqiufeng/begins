#!/bin/sh
# usb-audio-reset.sh — 开机后把 USB 声卡「软拔插」一次，再拉 mixer。
#
# 现场（125，2026-12-06）：
#   冷启动（跟 GL850G hub 一起上电）后 LC2100 三个 Linux 侧指标全绿——
#   stream0 = Running 44100Hz、amixer PCM 63/63 (0dB)、实测电平 -3.3 dBFS，
#   但模拟输出级不出声（先一声电流音然后静）。
#   手动拔插一次（= USB 总线复位，DAC 内部重新初始化）立刻有声音，
#   之后插回同一个 hub 口也一直有声。
#   → 差别不是「插在 hub 还是根口」，是「枚举后有没有复位过」。
#   12:35 冷启动哑、14:00 热插响，两次都在 1-2.1，同一个口。
#
# 所以把拔插自动化：对承载声卡的 usb device 写 authorized 0 再 1
# （等价拔插，不动 hub 本身），等它重新枚举完再跑 audio-unmute.sh。
# 只做一次，开机 oneshot；不在 udev 里挂，免得播放中插拔被打断。
set -u

UNMUTE=${UNMUTE:-/opt/player/audio-unmute.sh}
say() { logger -t usb-audio-reset "$*" 2>/dev/null; echo "usb-audio-reset: $*" >&2; }

# 声卡对应的 usb device 目录：/sys/class/sound/cardN/device 是 usb interface
# （.../1-2.1/1-2.1:1.0），它的上级才是可复位的 usb device（.../1-2.1）。
usbdev_of_card() {
	_if=$(readlink -f "/sys/class/sound/card$1/device" 2>/dev/null) || return 1
	[ -n "$_if" ] || return 1
	_d=$(dirname "$_if")
	[ -e "$_d/idVendor" ] || return 1
	printf '%s' "$_d"
}

# 等声卡出现（udev 还没 probe 完时 /proc/asound 是空的）
i=0
while [ "$i" -lt 40 ]; do
	for _c in /proc/asound/card[0-9]*; do
		[ -e "$_c/usbid" ] || continue
		break 2
	done
	sleep 0.5
	i=$((i + 1))
done

_n=0
for _c in /proc/asound/card[0-9]*; do
	[ -e "$_c/usbid" ] || continue
	_card=${_c##*/card}
	_d=$(usbdev_of_card "$_card") || continue
	[ -n "$_d" ] || continue
	_id=$(cat "$_d/idVendor" 2>/dev/null):$(cat "$_d/idProduct" 2>/dev/null)
	say "复位 card$_card（$(basename "$_d") $_id）"
	echo 0 > "$_d/authorized" 2>/dev/null || { say "写 $_d/authorized 失败，跳过"; continue; }
	sleep 1
	echo 1 > "$_d/authorized" 2>/dev/null || { say "重新授权失败，跳过"; continue; }
	_n=$((_n + 1))
done

# 复位后卡号/控件要重新建出来，给 udev 一点时间，再统一拉 mixer
[ "$_n" -gt 0 ] && sleep 2
[ -x "$UNMUTE" ] && "$UNMUTE" || say "找不到 $UNMUTE"
exit 0

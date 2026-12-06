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
# 所以把拔插自动化，等它重新枚举完再跑 audio-unmute.sh。
# 只做一次，开机 oneshot；不在 udev 里挂，免得播放中插拔被打断。
#
# 2026-12-06 更正：authorized 0→1 **不是**等价拔插。那只做端口 reset +
# 重新枚举，VBUS 一秒都没断，DAC 模拟输出级不会重新初始化，复位完照样无声
# （实测：authorized 复位后 stream0 Running、usbmon 抓到 -24dBFS 真音频字节、
#  设备寄存器读回 63/63 0dB，但模拟口静音）。
# 真断电只有一个扳手：hub 端口 sysfs 目录里的 disable
#   /sys/bus/usb/devices/<hub>:1.0/<hub>-port<n>/disable
# 写 1 = SetPortFeature(PORT_DISABLE)，端口电断，设备从总线整个消失
# （state=not attached），写 0 重新上电枚举，serial 重读、mixer 回出厂值。
# 125 的 GL850G hub 支持这个节点，已实测可逆。没有该节点才退回 authorized。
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

# 从 usb device 目录（…/1-2/1-2.1）推出它所在 hub 端口的 sysfs 目录
# （…/1-2/1-2:1.0/1-2-port1）。端口号 = devpath 最后一段的点后数字，
# 上级 = 承载它的 hub 设备，hub 的 interface 目录里才有 port 子目录。
hubport_of_usbdev() {
	_dp=$(basename "$1")     # 1-2.1
	_port=${_dp##*.}         # 1
	_hub=$(dirname "$1")     # …/1-2
	[ -d "$_hub" ] || return 1
	for _if in "$_hub"/"${_dp%.*}":*; do
		[ -d "$_if" ] || continue
		_pd="$_if/$(basename "$_hub")-port$_port"
		if [ -e "$_pd/disable" ]; then printf '%s' "$_pd"; return 0; fi
	done
	return 1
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
	_pd=$(hubport_of_usbdev "$_d") || _pd=""
	if [ -n "$_pd" ]; then
		say "断电复位 card$_card（$(basename "$_d") $_id，端口 ${_pd##*/}）"
		echo 1 >"$_pd/disable" 2>/dev/null || { say "写 $_pd/disable 失败，跳过"; continue; }
		sleep 2
		echo 0 >"$_pd/disable" 2>/dev/null || { say "端口 ${_pd##*/} 重新上电失败，跳过"; continue; }
	else
		# 没有 hub 端口 disable（挂在 root hub 上 / 内核没开 PPPS）：
		# 只能退回 authorized，聊胜于无，但别指望它救 DAC 的模拟级。
		say "card$_card 没有端口 disable 节点，退回 authorized 复位（不断电，可能无声）"
		echo 0 >"$_d/authorized" 2>/dev/null || { say "写 $_d/authorized 失败，跳过"; continue; }
		sleep 1
		echo 1 >"$_d/authorized" 2>/dev/null || { say "重新授权失败，跳过"; continue; }
	fi
	_n=$((_n + 1))
done

# 复位后卡号/控件要重新建出来，给 udev 一点时间，再统一拉 mixer
[ "$_n" -gt 0 ] && sleep 2
[ -x "$UNMUTE" ] && "$UNMUTE" || say "找不到 $UNMUTE"
exit 0

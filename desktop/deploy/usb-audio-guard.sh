#!/bin/sh
# usb-audio-guard.sh —— 运行期看护 USB 声卡（usb-audio-guard.timer，默认 15s 一次）。
#
# 和 usb-audio-reset.sh 的分工：
#   reset  = 冷启动跑一次。LC2100 跟 hub 一起上电时固件不干净，枚举后必须真断电
#            重来一遍模拟级才出声（详见 usb-audio-reset.sh 头部那一串实测）。
#   guard  = 运行期一直看着。2026-12-07 现场：开机 1833s（30 分钟）后 LC2100
#            **静默掉线**，dmesg 一行 over-current / Cannot enable 都没有：
#              4.38 device 4 枚举 → 9.94 disconnect
#              12.77 device 6 → 1833.23 disconnect        ← 用户这时的"没声音"
#              1846.00 device 7 → 1861.78 disconnect      ← 自己回来，卡却没绑上
#              1862.95 device 9 → 1866.67 disconnect
#              1869.54 device 11（手动端口断电才稳）
#            /proc/asound/cards 直接「--- no soundcards ---」，音乐和电影一起哑。
#            冷启动那条链管不到这里，只能运行期兜。
#
# 掉线根因朝着 USB 自动挂起去查：usb1 / 1-2(hub) / 1-2.1 的 power/control 原本
# 都是 auto，autosuspend_delay_ms=2000，醒不过来就整颗设备从总线消失。
# guard 每次把这几层的 control 钉成 on（由 udev 规则 96-usb-audio-power.rules
# 做第一道，这里做兜底，重启后即便规则没生效也能纠回来）。
#
# 恢复手法只有一种：hub 端口 sysfs 的 disable 写 1→0 = 真断电重枚举
# （authorized 0→1 不断 VBUS，DAC 模拟级不会重新初始化）。端口路径在声卡还在
# 时记进 /run/usb-audio-port；卡已经消失时没有反推依据，就用这条记录 ——
# 记录也没有才逐个端口试（同一 hub 的其他口只断自己那一路，键鼠会短暂重连）。
set -u

VIDPID=${VIDPID:-262a:0001}
PORTFILE=${PORTFILE:-/run/usb-audio-port}
UNMUTE=${UNMUTE:-/opt/player/audio-unmute.sh}
STAMP=${STAMP:-/run/usb-audio-guard.stamp}
# VBUS 放电时间：模拟级复位靠它，2 秒只重启数据链路（详见 usb-audio-reset.sh 注释）
POWEROFF_SECS=${POWEROFF_SECS:-12}

say() { logger -t usb-audio-guard "$*" 2>/dev/null; echo "usb-audio-guard: $*" >&2; }

# 当前这颗卡的卡号列表（LC2100 的 usbid 是 262a:0001）
cards() {
	_found=""
	for _c in /proc/asound/card[0-9]*; do
		[ -e "$_c/usbid" ] || continue
		[ "$(cat "$_c/usbid" 2>/dev/null)" = "$VIDPID" ] || continue
		_found="$_found ${_c##*/card}"
	done
	printf '%s' "${_found# }"
}

# 卡在时把所在 hub 端口路径记下来（掉线后靠它找断电扳手）
record_port() {
	for _c in $(cards); do
		_if=$(readlink -f "/sys/class/sound/card$_c/device" 2>/dev/null) || continue
		[ -n "$_if" ] || continue
		_d=$(dirname "$_if")
		[ -e "$_d/idVendor" ] || continue
		_dp=$(basename "$_d")          # 1-2.1
		_port=${_dp##*.}               # 1
		_hub=$(dirname "$_d")          # …/1-2
		for _i in "$_hub"/"${_dp%.*}":*; do
			[ -d "$_i" ] || continue
			_pd="$_i/$(basename "$_hub")-port$_port"
			if [ -e "$_pd/disable" ]; then
				printf '%s\n' "$_pd" >"$PORTFILE" 2>/dev/null
				return 0
			fi
		done
	done
	return 1
}

# 把 USB 电源管理钉死：省电的那点收益远不如"音乐放着突然没声"值钱
pin_power() {
	for _p in /sys/bus/usb/devices/*/power/control; do
		[ -w "$_p" ] || continue
		[ "$(cat "$_p" 2>/dev/null)" = on ] && continue
		echo on >"$_p" 2>/dev/null || continue
	done
}

# 断电重枚举一个端口；等卡回来
replug() {
	_pd=$1
	[ -e "$_pd/disable" ] || return 1
	say "断电重枚举 ${_pd##*/}"
	echo 1 >"$_pd/disable" 2>/dev/null || { say "写 $_pd/disable=1 失败"; return 1; }
	sleep "$POWEROFF_SECS"
	echo 0 >"$_pd/disable" 2>/dev/null || { say "写 $_pd/disable=0 失败"; return 1; }
	_i=0
	while [ "$_i" -lt 20 ]; do
		if [ -n "$(cards)" ]; then
			# 刚做过一次真放电：把"本轮已复位"标记补上，否则 audio-ensure.sh
			# 起播时还会再白等一轮 12 秒放电。
			_c=$(cards); _c=${_c%% *}
			printf '%s:%s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" \
				"$(cat "/proc/asound/card$_c/id" 2>/dev/null)" \
				>"${RESET_STAMP:-/run/usb-audio-reset.stamp}" 2>/dev/null
			return 0
		fi
		sleep 0.5
		_i=$((_i + 1))
	done
	return 1
}

# 复位脚本正在故意断电（最多 POWEROFF_SECS+枚举）时别插手，否则两边抢端口。
# 锁是 /run 下的，重启自然没了；超过 90 秒的锁当陈货忽略，免得挡住 guard。
_busy=/run/usb-audio-busy
if [ -e "$_busy" ]; then
	_age=$(( $(date +%s) - $(stat -c %Y "$_busy" 2>/dev/null || echo 0) ))
	if [ "$_age" -lt 90 ]; then say "复位中（锁 ${_age}s），跳过"; exit 0; fi
	rm -f "$_busy"
fi

pin_power
_cur=$(cards)

if [ -n "$_cur" ]; then
	record_port
	# 卡是这一轮"从无到有"回来的 → mixer 一定是出厂值（47/63），拉满
	if [ "$(cat "$STAMP" 2>/dev/null)" != "$_cur" ]; then
		[ -x "$UNMUTE" ] && "$UNMUTE" >/dev/null 2>&1
		say "card$_cur 在，已跑 unmute"
	fi
	printf '%s\n' "$_cur" >"$STAMP" 2>/dev/null
	exit 0
fi

# ---- 卡不在了 ----
rm -f "$STAMP" 2>/dev/null
_pd=$(cat "$PORTFILE" 2>/dev/null)
if [ -n "$_pd" ] && [ -e "$_pd/disable" ]; then
	replug "$_pd" && { record_port; say "已恢复"; [ -x "$UNMUTE" ] && "$UNMUTE" >/dev/null 2>&1; exit 0; }
	say "按记录 ${_pd##*/} 重枚举没救回来，转逐个端口试"
fi

for _pd in /sys/bus/usb/devices/*/*-port*/disable; do
	[ -e "$_pd" ] || continue
	_pd=$(dirname "$_pd")
	[ "$_pd" = "$(cat "$PORTFILE" 2>/dev/null)" ] && continue
	replug "$_pd" && { record_port; say "在 ${_pd##*/} 上找到声卡"; [ -x "$UNMUTE" ] && "$UNMUTE" >/dev/null 2>&1; exit 0; }
done

say "所有 hub 端口都试过，声卡仍未出现（可能物理掉了）"
exit 0

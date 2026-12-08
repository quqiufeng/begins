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
# 恢复手法只有一种：hub 端口 sysfs 的 disable 写 1→0 = 重枚举整条链路
# （authorized 0→1 连数据链路都不动，更没用）。端口路径在声卡还在时记进
# /run/usb-audio-port；卡已经消失时没有反推依据，就用这条记录 —— 记录也
# 没有才逐个端口试（同一 hub 的其他口只断自己那一路）。
#
# 注意本节手法的边界（2026-12-08 实测，别再指望它治静音）：写 disable=1 确实
# 会把 PORTSC 的 PP 位清成 0，但 125 这块板子上端口的 5V 是常供 rail 直给，
# PP=0 并不断电 —— 所以它只能复位数据链路，救不了「hub/DAC 模拟级锁死」那种
# 哑。真哑只能物理拔 hub 上行线。详见 mpvdebug.md §18.8。
set -u

VIDPID=${VIDPID:-262a:0001}
PORTFILE=${PORTFILE:-/run/usb-audio-port}
UNMUTE=${UNMUTE:-/opt/player/audio-unmute.sh}
STAMP=${STAMP:-/run/usb-audio-guard.stamp}
# VBUS 放电时间：模拟级复位靠它，2 秒只重启数据链路（详见 usb-audio-reset.sh 注释）
POWEROFF_SECS=${POWEROFF_SECS:-12}

say() { logger -t usb-audio-guard "$*" 2>/dev/null; echo "usb-audio-guard: $*" >&2; }

# 当前"能出声"的 USB 卡卡号列表。
# 判据 = 有 usbid（真 USB 卡）+ 有 playback 节点 /dev/snd/pcmC<n>D0p。
# 不能只认 VIDPID：125 上同一时刻可能挂着只带采集端点的卡（4c4a:4155 Jieli），
# 认错就会对着采集卡复位/拉 mixer，播放卡反而没人管。LC2100 = 262a:0001。
cards() {
	_found=""
	for _c in /proc/asound/card[0-9]*; do
		_n=${_c##*/card}
		[ -e "$_c/usbid" ] || continue
		[ -e "/dev/snd/pcmC${_n}D0p" ] || continue
		if [ -n "${VIDPID:-}" ] && [ "$(cat "$_c/usbid" 2>/dev/null)" != "$VIDPID" ]; then
			continue
		fi
		_found="$_found $_n"
	done
	printf '%s' "${_found# }"
}

# 声卡挂在哪条根 hub 下（usb1 / usb2 …）。端口 disable 节点不存在时的唯一扳手：
# 整条根 hub 解绑再回绑 = 真断 VBUS（PPPS 根 hub 才有这个效果）。
# 本内核（7.2.12-x88-sm1）实测 /sys/devices 下没有任何 *-port* 目录。
root_hub_of() {
	_p=$(readlink -f "/sys/class/sound/card$1/device" 2>/dev/null) || return 1
	[ -n "$_p" ] || return 1
	_oifs=$IFS; IFS=/
	for _seg in $_p; do
		case "$_seg" in
			usb[0-9]*) _hub=$_seg ;;
		esac
	done
	IFS=$_oifs
	[ -n "${_hub:-}" ] && { printf '%s' "$_hub"; return 0; }
	return 1
}

record_root() {
	for _c in $(cards); do
		_h=$(root_hub_of "$_c" 2>/dev/null) || continue
		printf '%s\n' "$_h" >"${ROOTFILE:-/run/usb-audio-roothub}" 2>/dev/null
		return 0
	done
}

# 根 hub 解绑→等 POWEROFF_SECS→回绑。回绑必须无条件执行，否则整条 bus 永久死掉
# （键鼠也在这条总线上，掉了就再没人能救）。所以先挂一个 detached 看门狗。
cycle_root() {
	_hub=$1
	[ -w /sys/bus/usb/drivers/usb/unbind ] || { say "unbind 不可写，放弃"; return 1; }
	: >"$_busy" 2>/dev/null || true
	setsid sh -c "sleep $((POWEROFF_SECS + 15)); [ -e /sys/bus/usb/devices/$_hub ] || echo $_hub > /sys/bus/usb/drivers/usb/bind" >/dev/null 2>&1 &
	say "根 hub $_hub 解绑，放电 ${POWEROFF_SECS}s"
	echo "$_hub" >/sys/bus/usb/drivers/usb/unbind 2>/dev/null || { say "unbind $_hub 失败"; rm -f "$_busy"; return 1; }
	sleep "$POWEROFF_SECS"
	echo "$_hub" >/sys/bus/usb/drivers/usb/bind 2>/dev/null || say "bind $_hub 失败"
	_i=0
	while [ "$_i" -lt 30 ]; do
		sleep 1
		_i=$((_i + 1))
		if [ -n "$(cards)" ]; then
			_c=$(cards); _c=${_c%% *}
			printf '%s:%s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" \
				"$(cat "/proc/asound/card$_c/id" 2>/dev/null)" \
				>"${RESET_STAMP:-/run/usb-audio-reset.stamp}" 2>/dev/null
			rm -f "$_busy"
			return 0
		fi
	done
	rm -f "$_busy"
	return 1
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

# 断电重枚举一个端口；等卡回来。
# 空端口（state = not attached）直接跳过：那里没有设备可救，白等 12 秒还会把
# 退避计数往上顶 —— 2026-12-08 实测 glob 一次扫出 7 个端口，其中 usb1-port1 /
# usb2-port1 / 1-2-port3/4 全是空的，旧版就这么一个个空转过去。
replug() {
	_pd=$1
	[ -e "$_pd/disable" ] || return 1
	_st=$(cat "$_pd/state" 2>/dev/null) || _st=""
	# 只认明确的空口；读不到 state（别的内核/别的 hub 类型）就当未知，照旧试
	case "$_st" in
	"not attached"|"not enabled")
		say "跳过 ${_pd##*/}（state=$_st，没有设备）"
		return 1
		;;
	esac
	say "重枚举 ${_pd##*/}（state=${_st:-未知}）"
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
	record_root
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

# 退避：声卡真的物理掉了的时候，脚本每 15 秒被 timer 拉起一次，每次都要
# 断 12 秒电 × N 个端口 —— 结果就是无限期地反复给整条 USB 链断电，接在同
# 一串上的 2.4G 遥控接收器被反复拔插（2026-12-08 实测：851s 掉、864s 才回，
# 03:03 起每 23 秒一轮）。而且断电期间声卡就算插着也永远枚举不完。
# 所以失败一次就把等待时间翻倍：60s → 120s → 240s → 480s，封顶 900s；
# 声卡一回来立刻清零。
_ATT=/run/usb-audio-guard.last
_NF=/run/usb-audio-guard.nfail
_n=0; [ -f "$_NF" ] && _n=$(cat "$_NF" 2>/dev/null || echo 0)
_wait=60; _i=0
while [ "$_i" -lt "$_n" ] && [ "$_wait" -lt 900 ]; do _wait=$((_wait * 2)); _i=$((_i + 1)); done
[ "$_wait" -gt 900 ] && _wait=900
_last=0; [ -f "$_ATT" ] && _last=$(cat "$_ATT" 2>/dev/null || echo 0)
if [ "$_n" -gt 0 ] && [ $(( $(date +%s) - _last )) -lt "$_wait" ]; then
	say "第 ${_n} 次失败，退避 ${_wait}s 内不碰端口（声卡大概率物理掉了）"
	exit 0
fi

# 一个端口能不能断：它下面挂着 HID（遥控接收器/键鼠）就绝不能断，
# 否则救声卡的代价是把遥控一起拔掉。
carries_hid() {
	_hubdev=$(basename "$(dirname "$1")")   # …/1-2/1-2-port2 → 1-2
	_pt=${1##*-port}                        # 1-2-port2 → 2
	for _h in /sys/bus/usb/devices/"$_hubdev"."$_pt"/*/bInterfaceClass; do
		[ -e "$_h" ] || continue
		[ "$(cat "$_h" 2>/dev/null)" = "03" ] && return 0
	done
	return 1
}

_pd=$(cat "$PORTFILE" 2>/dev/null)
if [ -n "$_pd" ] && [ -e "$_pd/disable" ]; then
	replug "$_pd" && { record_port; say "已恢复"; [ -x "$UNMUTE" ] && "$UNMUTE" >/dev/null 2>&1; exit 0; }
	say "按记录 ${_pd##*/} 重枚举没救回来，转逐个端口试"
fi

for _pd in /sys/bus/usb/devices/*/*-port*/disable; do
	[ -e "$_pd" ] || continue
	_pd=$(dirname "$_pd")
	[ "$_pd" = "$(cat "$PORTFILE" 2>/dev/null)" ] && continue
	if carries_hid "$_pd"; then
		say "跳过 ${_pd##*/}（挂着 HID/遥控，不能断电）"
		continue
	fi
	replug "$_pd" && { rm -f "$_NF"; record_port; say "在 ${_pd##*/} 上找到声卡"; [ -x "$UNMUTE" ] && "$UNMUTE" >/dev/null 2>&1; exit 0; }
done

# ---- 端口扳手全部无效时：根 hub 解绑/回绑 ----
# 本内核（7.2.12-x88-sm1）没有 *-port* 节点，上面的循环一次都不会进，
# 也正因为如此 guard 装了三天从没真正救回过声卡。根 hub 解绑 = 真断 VBUS。
_rh=$(cat "${ROOTFILE:-/run/usb-audio-roothub}" 2>/dev/null)
if [ -n "$_rh" ] && [ -e "/sys/bus/usb/devices/$_rh" ]; then
	cycle_root "$_rh" && { rm -f "$_NF" "$_ATT"; record_port; record_root;
		say "根 hub $_rh 放电后声卡回来了"; [ -x "$UNMUTE" ] && "$UNMUTE" >/dev/null 2>&1; exit 0; }
	say "根 hub $_rh 放电后卡仍未出现（大概率物理没插）"
else
	say "没有根 hub 记录（/run/usb-audio-roothub 空），跳过放电"
fi

echo "$((_n + 1))" >"$_NF" 2>/dev/null
date +%s >"$_ATT" 2>/dev/null
say "所有安全端口都试过，声卡仍未出现（第 $((_n + 1)) 次；下次退避 $((_wait * 2 > 900 ? 900 : _wait * 2))s）"
exit 0

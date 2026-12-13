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
#
# 2026-12-07（第 11 次现场）：断电 2 秒**不够**。DAC 模拟输出级的复位靠 VBUS
# 放电，2~3 秒只是让 USB 数据链路重启（stream0 Running、mixer 0dB、usbmon 抓到
# 91% 非零 PCM 字节，模拟口依旧静音）；人手拔插十几秒才有声。
# 所以放电时间改成 POWEROFF_SECS，默认 12 秒 —— 这是本脚本唯一的关键参数，
# 调小就等于退回「全绿但无声」的老毛病。
# 2026-12-07（第 12 次现场，本条推翻了上面「hub vs 根口无关」的判断）：
#   用户把 DAC 从 hub 拔下直插根口 → 有声；再拔下插回 hub 同一个口 → 也有声。
#   两次「好」的共同点不是位置，是**物理拔插**（VBUS 真断）。位置是假相关。
#   再查 hub 描述符才拿到分水岭：
#     根 hub   usb1  wHubCharacteristic 0x0009  Per-port power switching
#     外接 hub 1-2   wHubCharacteristic 0x00e0  Ganged power switching
#   → 挂在外接 hub 上写 disable 只做 SetPortFeature(PORT_DISABLE)，ganged
#     供电下 VBUS 一秒没断，设备重新枚举（devnum 变、serial 重读），模拟
#     输出级根本没复位，所以「复位完照样哑」。以前拿 devnum 变化当"断电
#     成功"的证据是错的。
#   → 当时的判断是「只有根口（PPPS）disable 才是软件能做的真断电」。
#
# **2026-12-08 18:00 实测把上面这条也推翻了 —— 本板上 PP 是假开关**：
#   写根口 disable=1，debugfs 的 PORTSC 确实从 0x00000e03（CCS PP PED）变成
#   0x00000080（PP=0、Link=Disabled），整棵子树消失（--- no soundcards ---），
#   写回 0 后 devnum 由 15/16 变 18/19、全部设备自行回来；**声音依旧没有**。
#   而开机脚本本来就在做这件事，记了三次都是真的：
#     17:09:48 / 17:13:02 / 17:23:40 各 12s 根口断电 → devnum 6 / 9 / 15
#   所以这块板子端口 5V 是常供 rail 直给，控制器只翻自己的状态位，VBUS 没断。
#   热重启同理无效：HCRST 清 PP 后内核毫秒级重新置位，电容根本不放电。
#
#   真正的分水岭是**哪颗芯片需要 POR**（三条事实）：只拔 DAC 线 → 仍哑；
#   只拔 hub 上行线 → 有声；整机断电 → 有声。要复位的是 hub 自己
#   （05e3:0610，总线供电 100mA 还带键鼠），软件断不到它。
#   限流已排除：根口与 hub 四端口的 over_current_count 全 0，dmesg 无
#   over-current / Cannot enable / descriptor read —— 是内部状态锁死。
#   → 本脚本保留（复位数据链路、治掉线有效），但**不要再拿它当治静音的手段**。
#     详见 mpvdebug.md §18.8。
#
# 顺带修掉的真 bug：端口号原来取 `${_dp##*.}`，DAC 直插根口时 devpath 是
#   「1-2」没有点，取出来变成「1-2」，拼成 usb1/1-0:1.0/usb1-port1-2 找不到，
#   于是静默落进 authorized 兜底（那条路不断电）。所以「直插根口」以前也从
#   来没被真复位过，只是恰好手动拔插过而已。
set -u

UNMUTE=${UNMUTE:-/opt/player/audio-unmute.sh}
# reset 打在哪一级端口上：
#   root（默认）断承载该设备的**根口**，连带整条 hub 一起重枚举（键鼠短暂掉线
#              后自动回来）。注意：125 实测根口 PP=0 并不断 5V（见上面 2026-12-08
#              那段），所以这只是"范围更大的链路复位"，不等于真断电。
#   local      只断设备所插的那个口，范围最小，但 ganged hub 下驱动只发
#              PORT_DISABLE、完全不动供电
RESETAT=${RESETAT:-root}
POWEROFF_SECS=${POWEROFF_SECS:-12}
say() { logger -t usb-audio-reset "$*" 2>/dev/null; echo "usb-audio-reset: $*" >&2; }

# 本脚本活动期间不许 usb-audio-guard.sh 插手：guard 的活是"卡消失就逐个端口
# 断一遍"，碰上这里故意断电 12 秒，两边抢同一个端口会把重新枚举打断。
LOCK=/run/usb-audio-busy
: >"$LOCK" 2>/dev/null
trap 'rm -f "$LOCK"' EXIT INT TERM

# 声卡对应的 usb device 目录：/sys/class/sound/cardN/device 是 usb interface
# （.../1-2.1/1-2.1:1.0），它的上级才是可复位的 usb device（.../1-2.1）。
usbdev_of_card() {
	_if=$(readlink -f "/sys/class/sound/card$1/device" 2>/dev/null) || return 1
	[ -n "$_if" ] || return 1
	_d=$(dirname "$_if")
	[ -e "$_d/idVendor" ] || return 1
	printf '%s' "$_d"
}

busnum_of() { cat "$1/busnum" 2>/dev/null; }

# 往上走到直挂根 hub 的那个设备（…/usb1/1-2/1-2.1 → …/usb1/1-2）。
# 断根口时用它：外接 hub 的 upstream 端口就是根口的一个口，断根口等于给
# 整条链（hub + 其下所有设备）做一次真断电，是 ganged hub 下唯一能断 VBUS 的路。
top_usbdev() {
	_p=$(readlink -f "$1" 2>/dev/null) || return 1
	[ -n "$_p" ] || return 1
	while :; do
		_par=$(dirname "$_p")
		case "$(basename "$_par")" in
		usb[0-9]*) printf '%s' "$_p"; return 0 ;;
		esac
		[ "$_par" = "$_p" ] && return 1
		_p=$_par
	done
}

# 从 usb device 目录（…/1-2/1-2.1）推出它所在 hub 端口的 sysfs 目录
# （…/1-2/1-2:1.0/1-2-port1）。端口号 = devpath 最后一段的点后数字，
# 上级 = 承载它的 hub 设备，hub 的 interface 目录里才有 port 子目录。
# 从一个 USB 设备目录反推它挂在哪条根 hub 下（usb1 / usb2 …）。
# 端口 disable 节点不存在时的唯一扳手。
root_hub_of_dev() {
	_p=$(readlink -f "$1" 2>/dev/null) || return 1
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

hubport_of_usbdev() {
	_dp=$(basename "$1")     # 1-2.1 / 1-2
	case "$_dp" in
	*.*) _port=${_dp##*.} ;;  # 1-2.1 → 1（挂在 hub 上）
	*)   _port=${_dp##*-} ;;  # 1-2   → 2（直插根口，没有点）
	esac
	_hub=$(dirname "$1")     # …/1-2
	[ -d "$_hub" ] || return 1
	case "$(basename "$_hub")" in
	usb[0-9]*)
		# 根 hub：接口目录是 usbN/<总线号>-0:1.0，端口目录 usbN-portN
		_if="$_hub/$(busnum_of "$_hub")-0:1.0"
		_pd="$_if/$(basename "$_hub")-port$_port"
		[ -e "$_pd/disable" ] && { printf '%s' "$_pd"; return 0; }
		;;
	*)
		for _if in "$_hub"/"${_dp%.*}":*; do
			[ -d "$_if" ] || continue
			_pd="$_if/$(basename "$_hub")-port$_port"
			if [ -e "$_pd/disable" ]; then printf '%s' "$_pd"; return 0; fi
		done
		;;
	esac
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
	_td=$_d
	if [ "$RESETAT" = root ]; then
		_t=$(top_usbdev "$_d" 2>/dev/null) && [ -n "$_t" ] && _td=$_t
	fi
	_pd=$(hubport_of_usbdev "$_td") || _pd=""
	if [ -n "$_pd" ]; then
		if [ "$_td" = "$_d" ]; then _lvl=本地口; else _lvl="根口(经 $(basename "$_td"))"; fi
		say "断电复位 card$_card（$(basename "$_d") $_id，$_lvl 端口 ${_pd##*/}，${POWEROFF_SECS}s）"
		echo 1 >"$_pd/disable" 2>/dev/null || { say "写 $_pd/disable 失败，跳过"; continue; }
		sleep "$POWEROFF_SECS"
		echo 0 >"$_pd/disable" 2>/dev/null || { say "端口 ${_pd##*/} 重新上电失败，跳过"; continue; }
		_w=0
		while [ "$_w" -lt 24 ]; do
			[ -e "/proc/asound/card$_card/usbid" ] && break
			sleep 0.5
			_w=$((_w + 1))
		done
		if [ -e "/proc/asound/card$_card/usbid" ]; then
			say "card$_card 已重新枚举（devnum $(cat "$_td/devnum" 2>/dev/null)）"
		else
			say "card$_card 12s 内没回来，仍按原卡号继续"
		fi
	else
		# 没有 hub 端口 disable 节点时退回整条根 hub 解绑/回绑。注意：本内核
		# （7.2.12-x88-sm1）其实**有** hub 口 disable 节点（1-2:1.0/1-2-portN），
		# 所以这条路平时进不来。真进来也只是范围更大的链路复位 —— 125 上根口
		# PP=0 并不断 5V（见文件头 2026-12-08 那段），别写"真断电"。
		_rh=$(root_hub_of_dev "$_d") || _rh=""
		if [ -n "$_rh" ] && [ -w /sys/bus/usb/drivers/usb/unbind ]; then
			say "card$_card 无端口节点，改走根 hub $_rh 解绑/${POWEROFF_SECS}s/回绑（链路复位）"
			: >"$LOCK" 2>/dev/null || true
			setsid sh -c "sleep $((POWEROFF_SECS + 20)); [ -e /sys/bus/usb/devices/$_rh ] || echo $_rh > /sys/bus/usb/drivers/usb/bind" >/dev/null 2>&1 &
			echo "$_rh" >/sys/bus/usb/drivers/usb/unbind 2>/dev/null || { say "unbind $_rh 失败"; rm -f "$LOCK"; continue; }
			sleep "$POWEROFF_SECS"
			echo "$_rh" >/sys/bus/usb/drivers/usb/bind 2>/dev/null || say "bind $_rh 失败"
			_w=0
			while [ "$_w" -lt 40 ]; do
				sleep 0.5
				_w=$((_w + 1))
				[ -e "/proc/asound/card$_card/usbid" ] && break
			done
			rm -f "$LOCK"
			[ -e "/proc/asound/card$_card/usbid" ] && say "card$_card 已重新枚举（根 hub 放电复位）" \
				|| say "card$_card 放电后没回来"
		else
			# 拿不到根 hub（理论上不该发生）：退回 authorized，聊胜于无。
			say "card$_card 拿不到根 hub，退回 authorized 复位（不断电，大概率无声）"
			echo 0 >"$_d/authorized" 2>/dev/null || { say "写 $_d/authorized 失败，跳过"; continue; }
			sleep 1
			echo 1 >"$_d/authorized" 2>/dev/null || { say "重新授权失败，跳过"; continue; }
		fi
	fi
	_n=$((_n + 1))
done

# 复位后卡号/控件要重新建出来，给 udev 一点时间，再统一拉 mixer
[ "$_n" -gt 0 ] && sleep 2
[ -x "$UNMUTE" ] && "$UNMUTE" || say "找不到 $UNMUTE"

# 复位成功就留标记：本轮开机已经做过一次真放电复位。
# /run 是 tmpfs，重启自动清空，所以标记天然就是"本轮开机有效"。
# 读它的是 audio-ensure.sh —— 起播前若标记缺失（开机复位没跑成/跑早了），
# 由起播那一方补做一次，不再依赖开机时序。
#
# 卡名必须跟 audio-ensure.sh 用同一口径（"第一张带 usbid 的卡"），不能再写
# card0：H616 板载 codec 也占着 card0（id=Codec、没有 usbid），USB 小尾巴
# 在 card2（id=LC2100）。两边口径不一致时 audio-ensure 每次都判"标记不匹配"
# → 每部片子起播都白做一次 12s 放电复位（2026-12-13 实测 17.2s：23:12:44.776
# 开始、23:13:01.950 完成），用户看到的就是「打开很慢」。
if [ "$_n" -gt 0 ]; then
	_bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
	_ucard=""
	for _c in /proc/asound/card[0-9]*; do
		[ -e "$_c/usbid" ] || continue
		_ucard=${_c##*/card}
		break
	done
	[ -n "$_ucard" ] || _ucard=0	# 万一没枚举出 usbid，退回旧行为
	printf '%s:%s\n' "$_bid" "$(cat "/proc/asound/card${_ucard}/id" 2>/dev/null)" >"${STAMP:-/run/usb-audio-reset.stamp}"
	say "复位完成，标记已写（${POWEROFF_SECS}s 放电）"
fi
exit 0

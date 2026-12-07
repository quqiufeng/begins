#!/bin/sh
# /opt/player/audio-ensure.sh — 起播前确认「本轮开机 USB DAC 真的放过电」
#
# 为什么需要它（2026-12-07，用户报「电影音乐都没声音，不下 10 次」）：
#   LC2100 的模拟输出级只有 VBUS 真放电后才会重新初始化。断电 2~3 秒时
#   USB 数据链路全绿（stream0 Running、mixer 0dB、usbmon 抓到 PCM 字节），
#   模拟口却一直是静的 —— 软件侧**没有任何判据**能区分「哑」和「好」：
#   Clock Source 1 Validity 两种状态都是 on。所以只能靠"做过一次真放电"
#   这个事实本身当判据。
#
# 原来的坑：usb-audio-reset.service 只在开机跑一次，且 After=sound.target
# 可能早于 USB 枚举完成（那时 /proc/asound 里还没有卡，脚本直接 _n=0 退出），
# 而 usb-audio-guard 只处理"卡消失"，卡在但哑它一句话不管 → 每次开机必哑，
# 只能人手拔插。
#
# 【2026-12-07 核实，反复 12 次的真根因】不是"hub 不能插"，也不是放电时长，
#   是**VBUS 到底有没有断**。根 hub 是 Per-port power switching（0x0009），
#   外接 GL850G 是 Ganged（0x00e0）——挂外接 hub 上写 disable 只做
#   SetPortFeature(PORT_DISABLE)，VBUS 一秒没断，设备 devnum 变了、重新枚举了，
#   模拟输出级却没复位，于是"全绿但无声"。只有断根口才是软件能做的真断电，
#   这件事现在由 usb-audio-reset.sh 的 RESETAT=root 负责，本脚本只判断
#   "这轮开机复位的标记在不在"，不掺和端口选择。
#
# 做法：usb-audio-reset.sh 复位成功后往 /run 写 boot_id:card_id 标记。
# 起播前调本脚本：标记对得上就秒过；对不上就补做一次 12 秒放电复位。
# 正常情况（开机复位已成功）零延迟；异常情况第一次播放自动救回来。
#
#   audio-ensure.sh          静默检查，必要时复位
#   audio-ensure.sh -v       打印做了什么
#   audio-ensure.sh --status 只报告状态，不动手
set -u

RESET=${RESET:-/opt/player/usb-audio-reset.sh}
STAMP=${STAMP:-/run/usb-audio-reset.stamp}
JSON=${JSON:-0}
VERBOSE=${VERBOSE:-0}
[ "${1:-}" = "-v" ] && VERBOSE=1
[ "${1:-}" = "--status" ] && { VERBOSE=1; MODE=status; } || MODE=ensure

say() { logger -t audio-ensure "$*" 2>/dev/null; [ "$VERBOSE" = 1 ] && echo "audio-ensure: $*" >&2; return 0; }

# 当前有哪些 USB 声卡
cards() {
	_f=""
	for _c in /proc/asound/card[0-9]*; do
		[ -e "$_c/usbid" ] || continue
		_f="$_f ${_c##*/card}"
	done
	printf '%s' "${_f# }"
}

_cur=$(cards)
_bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
_want=""
[ -n "$_cur" ] && _want="$_bid:$(cat "/proc/asound/card$(echo "$_cur" | awk '{print $1}')/id" 2>/dev/null)"

# 卡不在：交给 usb-audio-guard.sh，它专门管"卡消失"
if [ -z "$_cur" ]; then
	say "没有 USB 声卡，跳过（guard 会处理）"
	exit 0
fi

_have=$(cat "$STAMP" 2>/dev/null || true)
if [ "$_have" = "$_want" ]; then
	say "本轮开机已真放电复位（$_want），放行"
	[ "$JSON" = 1 ] && printf '{"ok":1,"reset":0,"stamp":"%s"}\n' "$_want"
	exit 0
fi

say "标记不匹配（有='${_have}' 期望='${_want}'）→ 需要补做放电复位"
[ "$MODE" = status ] && { [ "$JSON" = 1 ] && printf '{"ok":1,"reset":0,"need_reset":1}\n'; exit 0; }

# 正在放音时不许断电（会直接断音），交给下次
_busy=0
for _s in /proc/asound/card[0-9]*/pcm*c/sub*/status; do
	[ -e "$_s" ] || continue
	case "$(head -1 "$_s" 2>/dev/null)" in RUNNING*) _busy=1 ;; esac
done
if [ "$_busy" = 1 ]; then
	say "声卡正在放音，跳过复位（下次再说）"
	[ "$JSON" = 1 ] && printf '{"ok":1,"reset":0,"busy":1}\n'
	exit 0
fi

[ -x "$RESET" ] || { say "找不到 $RESET"; exit 1; }
say "补做放电复位…"
if "$RESET"; then
	say "复位完成"
	[ "$JSON" = 1 ] && printf '{"ok":1,"reset":1}\n'
	exit 0
fi
say "复位失败"
[ "$JSON" = 1 ] && printf '{"ok":0,"reset":1}\n'
exit 1

#!/bin/sh
# wx-run.sh —— 微信进程守望层（由 wechat.conf 的 exec 调，box 身份）
#
# 为什么需要它：wechat.conf 原来最后一行是
#     exec sh -c '/opt/wechat/wechat ... ; swaymsg exit'
# 那个分号是**无条件**的 —— 微信进程不管因为什么退出（自己崩、被信号杀、
# 登录态写坏后自退），都会顺手把整个 sway 会话拆掉。sway 是 KMSDRM 独占输出，
# 它一退，DRM master 立刻回到持卡的 desktop.service（root），屏幕瞬间变回桌面
# 首页。用户看到的就是「微信界面凭空消失」，而且没留下任何现场。
# 2026-12-09 17:10:42 那次（pid=561052 exit 312s）就属于这一类：日志里
# **只有存活时长没有退出码**，连"自己崩"和"被掐死"都分不出来。
#
# 所以这里做三件事：
#   1) 记 rc + 信号 + 存活秒数 —— 下次消失必须能定性；
#   2) 微信意外死亡**不拆会话**，原地重启，界面不再消失；
#   3) 只有三种情况才真的退出 sway：连续秒退（→ 回桌面，别卡在黑屏）、
#      外部要求退出（/tmp/wx-quit 标记或本脚本收到 TERM/INT）、重启次数超限。
set -u

WX=/opt/wechat/wechat
LOG=/tmp/wx-run.log
MARK=/tmp/wx-quit
FAST=120          # 存活不足这么多秒算「秒退」
MAX=5             # 连续秒退上限，超了才放弃回桌面

say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG" 2>/dev/null; }

# 外部主动关会话（桌面 BACK / 切 app / systemctl stop）要能穿透进来：
# 收到信号就落标记，让下面的循环走到 swaymsg exit 正路。
stop_now() { : >"$MARK"; }

sway_quit() {
	say "退出 sway（$1）"
	swaymsg exit 2>/dev/null || pkill -TERM -x sway 2>/dev/null
	exit 0
}

rm -f "$MARK"
trap stop_now TERM INT

# --- 重启前自愈登录态 ---
# 为什么要在这一层做：wx-session.sh 的「缺失才还原」只在**会话启动**那一刻跑一次。
# 微信在会话中途被强杀，正好掐在写 key_info.dat 中间，文件被截到 ~180 字节
# （2026-12-09 17:15:33 实测）。sway 不拆、wx-run.sh 原地重启，重启出来的微信
# 认不出半截 token 会直接掉回扫码页 —— 屏幕上「界面还在」，实际已经登出。
# 判据同 wx-session.sh：比快照小才还原；快照本身若也是坏尺寸(≤180)则不拿来还原。
KEY2=$HOME/.xwechat/login/quqiufeng272097579/key_info.dat
SNAPKEY2=$HOME/.xwechat-snap/login/quqiufeng272097579/key_info.dat
SNAP2=$HOME/.xwechat-snap
heal_login() {
	cur=0; ref=0
	[ -s "$KEY2" ] && cur=$(stat -c %s "$KEY2" 2>/dev/null || echo 0)
	[ -s "$SNAPKEY2" ] && ref=$(stat -c %s "$SNAPKEY2" 2>/dev/null || echo 0)
	# 正常 key_info.dat 实测 180 字节（完整 protobuf，非坏文件）；坏文件是截断的、更小。
	# 所以判据是「快照足够大(>64) 且当前比快照小」，不能再写死 >180（那会让正常快照永不还原）。
	if [ "$ref" -gt 64 ] && [ "$cur" -lt "$ref" ]; then
		say "登录态过小($cur < 快照 $ref)，重启前按快照还原"
		mkdir -p "$HOME/.xwechat/login"
		cp -a "$SNAP2/login/." "$HOME/.xwechat/login/" 2>/dev/null
		[ -d "$SNAP2/config" ] && cp -a "$SNAP2/config/." "$HOME/.xwechat/config/" 2>/dev/null
	fi
}

tries=0
while :; do
	[ -e "$MARK" ] && sway_quit "标记文件"
	heal_login

	start=$(date +%s)
	"$WX" --no-sandbox --ozone-platform=wayland \
		--disable-dev-shm-usage --window-size=1280,720
	rc=$?
	dur=$(( $(date +%s) - start ))

	# rc > 128 = 被信号杀（128+N），单列出来，别和普通退出码混一起
	if [ "$rc" -gt 128 ]; then
		say "微信退出 rc=$rc signal=$((rc - 128)) 存活=${dur}s"
	else
		say "微信退出 rc=$rc signal=0 存活=${dur}s"
	fi

	[ -e "$MARK" ] && sway_quit "标记文件"

	if [ "$dur" -ge "$FAST" ]; then
		# 跑够久才死 = 偶发，重启一次把它当新会话，计数清零
		tries=0
	else
		tries=$((tries + 1))
		say "秒退计数 $tries/$MAX"
		if [ "$tries" -gt "$MAX" ]; then
			# 连续秒退说明起不来了（登录态坏了 / 数据损坏），
			# 再撑着一个没有窗口的 sway 只会让人对着空屏幕等
			say "连续 $MAX 次秒退，回桌面（查 $LOG 与 /tmp/wx-session.log）"
			sway_quit "连续秒退"
		fi
	fi

	sleep 1
	say "重启微信（第 $((tries + 1)) 次）"
done

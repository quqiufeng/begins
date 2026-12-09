#!/bin/sh
# wx-session.sh —— 微信会话唯一入口（必须以 box 身份跑，由 desktop/config.lua 调）
#
# 为什么需要它：微信登录态不是"被服务器注销"，是被本地会话搞坏的。实测过三次：
#   1) sway 死掉后 wechat 留成孤儿（sway=0 / wechat=1），继续占着已经消失的
#      wayland-1 和单实例状态 —— 下一次启动就撞车，直接掉回扫码页；
#   2) 没人做优雅退出：kill sway 正好掐在写 login/key_info.dat 的中间，会话没刷盘；
#   3) 没有单实例锁，重复点「微信」会并发起第二个，第二个挤掉第一个。
# 所以这里做三件事：单实例 → 登录态缺失才还原快照 → 干净退出之后再快照登录态。
# 注意：本脚本**不杀任何进程**（旧版的"清孤儿"和"sway 死就杀 wechat"已删除）。
# 那两段 kill 会让微信瞬时消失再由 wx-run.sh 拉起，用户看到的是"微信自己没了"。
set -u
HOME=${HOME:-/home/box}
export HOME
XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/1000}
export XDG_RUNTIME_DIR
export WLR_XWAYLAND=/bin/true

LOG=/tmp/wx-session.log
SNAP=$HOME/.xwechat-snap
KEY=$HOME/.xwechat/login/quqiufeng272097579/key_info.dat
LOCK=$XDG_RUNTIME_DIR/wechat-session.lock

say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG" 2>/dev/null; }

# --- 1) 单实例：第二个启动直接走人（不抢、不挤） ---
exec 9>"$LOCK" 2>/dev/null || exit 0
if ! flock -n 9; then
	say "已有会话在跑，忽略本次启动"
	exit 0
fi

# --- 2) 清孤儿：已取消。这里不再杀 wechat ---
# 旧版在这里 kill_all TERM，把「上一个会话的微信」和「用户正在看的微信」一起收掉：
# 窗口从 sway 树里消失、进程被 EOF 带走，用户看到的就是"凭空黑屏"。
# 现在一律不杀，残留实例由微信自己的单实例锁处理（第二个会自己退出登录态）。

# --- 3) 登录态：缺失或被写坏才还原快照（存着好的就别动，免得覆盖新 token） ---
# 被写坏的形态实测是 key_info.dat 被截到 ~180 字节 —— 强杀进程正好掐在写它中间，
# 文件在但内容不全，微信认不出来就回到扫码页。所以判据是「比快照小」而不是「不存在」。
SNAPKEY=$SNAP/login/quqiufeng272097579/key_info.dat
cur=0; ref=0
[ -s "$KEY" ] && cur=$(stat -c %s "$KEY" 2>/dev/null || echo 0)
[ -s "$SNAPKEY" ] && ref=$(stat -c %s "$SNAPKEY" 2>/dev/null || echo 0)
if [ "$ref" -gt 0 ] && [ "$cur" -lt "$ref" ]; then
	say "登录态过小($cur < 快照 $ref)，按快照还原"
	mkdir -p "$HOME/.xwechat/login"
	cp -a "$SNAP/login/." "$HOME/.xwechat/login/" 2>/dev/null
	[ -d "$SNAP/config" ] && cp -a "$SNAP/config/." "$HOME/.xwechat/config/" 2>/dev/null
fi

# --- 3b) 运行期守望：登录成功后 key_info.dat 会长大，随时把最大的那份存成快照 ---
# 这样即使下一次被强杀写坏，也有干净的一份可以还原。
# 守卫：坏文件是「被截断」的，只会比好文件小；正常 key_info.dat 实测就是 180 字节
# （完整 protobuf：0a a8 01 = field1 len=168，3+168=171 ≤ 180，两份 md5 一致）。
# 所以判据不能硬编码"大于 180 才对"，只能：不缩水、且不是空/近空。MINKEY 只挡 0 和截断残渣。
MINKEY=64
( while :; do
	sleep 15
	pgrep -x wechat >/dev/null 2>&1 || break
	[ -s "$KEY" ] || continue
	c=$(stat -c %s "$KEY" 2>/dev/null || echo 0)
	r=0
	[ -s "$SNAPKEY" ] && r=$(stat -c %s "$SNAPKEY" 2>/dev/null || echo 0)
	if [ "$c" -ge "$MINKEY" ] && [ "$c" -gt "$r" ]; then
		mkdir -p "$SNAP/login/quqiufeng272097579"
		cp -a "$KEY" "$SNAPKEY" 2>/dev/null && printf '%s 快照 %s 字节\n' "$(date +%H:%M:%S)" "$c" >>"$LOG"
	fi
done ) &
WATCH=$!

# --- 4) 起 sway（wechat.conf 里 exec 微信；微信退出 -> swaymsg exit -> sway 退） ---
say "会话启动"
dbus-run-session -- sway -c /opt/desktop/wechat.conf &
SWAY=$!
wait $SWAY
RC=$?
say "sway 已退出 (rc=$RC)，收尾微信"

# --- 5) 收尾：不再杀任何进程 ---
# 旧版在这里 kill_all TERM + pkill -KILL wechat + 追着 pkill wx-layout.lua。
# 后果实测（19:46:39 / 19:35:12 两次）：微信被 TERM 掉（rc=143 signal=15），
# wx-run.sh 当成"秒退"立刻重启，用户看到的是微信自己消失又自己回来。
# 现在 sway 退出只打印现场，剩下的交给 wx-run.sh / 用户。
say "sway 已退出，不做 kill；wechat=$(pgrep -c -x wechat) wxl=$(pgrep -cf "wx-layout[.]lua")"

kill "$WATCH" 2>/dev/null
# --- 6) 干净退出后再快照，下次被搞坏还能自愈 ---
# 守卫同上：被强杀后 KEY 可能已被截成 ~180 字节，这种不许覆盖好快照。
if [ -s "$KEY" ]; then
	k=$(stat -c %s "$KEY" 2>/dev/null || echo 0)
	r=0
	[ -s "$SNAPKEY" ] && r=$(stat -c %s "$SNAPKEY" 2>/dev/null || echo 0)
	# 不小于基线才覆盖：被强杀截小（180 → 几十字节）时绝不拿小的盖掉好的
	if [ "$k" -ge "$MINKEY" ] && [ "$k" -ge "$r" ]; then
		mkdir -p "$SNAP"
		cp -a "$HOME/.xwechat/login" "$SNAP/" 2>/dev/null
		cp -a "$HOME/.xwechat/config" "$SNAP/" 2>/dev/null
		say "已快照登录态 ($k 字节)"
	else
		say "退出时登录态 $k 字节 < 基线 $r 或过小，跳过快照（不覆盖好基线）"
	fi
fi
say "会话结束"
exit 0

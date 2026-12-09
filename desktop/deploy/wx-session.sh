#!/bin/sh
# wx-session.sh —— 微信会话唯一入口（必须以 box 身份跑，由 desktop/config.lua 调）
#
# 只做两件事：
#   1) 单实例 —— 重复点「微信」不起第二个（第二个会把第一个的登录态挤掉）；
#   2) 起 sway，微信退出就让 sway 退（DRM master 回 desktop.service，屏幕回桌面首页）。
#
# 明确不做的事（2026-12-09 按用户口径全删）：
#   - 不守登录态、不做 key_info.dat 快照/还原。微信账号在手机上，掉了就扫码，
#     在盒子上维护一份本地 key 自愈属于多此一举（原 §3/§3b/§6 + bin/wx-run.sh 已删）。
#   - 不杀任何进程：清孤儿那套会让正在看的微信凭空消失（sway 树里没窗口、进程被 EOF 带走）。
set -u
HOME=${HOME:-/home/box}
export HOME
XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/1000}
export XDG_RUNTIME_DIR
export WLR_XWAYLAND=/bin/true

LOG=/tmp/wx-session.log
LOCK=$XDG_RUNTIME_DIR/wechat-session.lock

say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG" 2>/dev/null; }

# --- 1) 单实例：第二个启动直接走人（不抢、不挤） ---
exec 9>"$LOCK" 2>/dev/null || exit 0
if ! flock -n 9; then
	say "已有会话在跑，忽略本次启动"
	exit 0
fi

# --- 2) 起 sway（wechat.conf 里 exec 微信；微信退出 -> swaymsg exit -> sway 退） ---
# `9>&-` 不能省：锁的 fd 9 开在本进程，不加就会被子进程（dbus-run-session -> sway
# -> wechat / wx-layout）继承。会话结束后残留进程一直攥着锁，下一次启动就被上面的
# flock -n 判成"已有会话在跑"直接 exit 0 —— 现象是点微信毫无反应（2026-12-09 22:39 实测）。
say "会话启动"
dbus-run-session -- sway -c /opt/desktop/wechat.conf 9>&-
RC=$?
say "sway 已退出 (rc=$RC)；不做 kill，wechat=$(pgrep -c -x wechat) wxl=$(pgrep -cf "wx-layout[.]lua")"
say "会话结束"
exit 0

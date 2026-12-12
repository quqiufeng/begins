#!/bin/sh
# wx-session.sh —— 微信会话唯一入口（必须以 box 身份跑，由 desktop/config.lua 调）
#
# 只做两件事：
#   1) 单实例 —— 重复点「微信」不起第二个（第二个会把第一个的登录态挤掉）；
#   2) 起 sway，wechat.conf 里用 bin/wx-run.sh 托管微信（常驻：退了就地再拉，
#      sway 不退）。只有 wx-run.sh 连续 10 次拉不起来才 swaymsg exit，把
#      DRM master 交回 desktop.service。
#
# 明确不做的事（2026-12-09 按用户口径全删）：
#   - 不守登录态、不做 key_info.dat 快照/还原。微信账号在手机上，掉了就扫码，
#     在盒子上维护一份本地 key 自愈属于多此一举（原 §3/§3b/§6 那套已删）。
#     （bin/wx-run.sh 现在的身份是「进程常驻外壳」，与登录态无关：它只负责
#      微信退了再拉，不碰 key_info.dat，也不代点登录。）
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

# --- 2) 起 sway（wechat.conf 里 exec bin/wx-run.sh；微信常驻，不退 sway） ---
# `9>&-` 不能省：锁的 fd 9 开在本进程，不加就会被子进程（dbus-run-session -> sway
# -> wechat / wx-layout）继承。会话结束后残留进程一直攥着锁，下一次启动就被上面的
# flock -n 判成"已有会话在跑"直接 exit 0 —— 现象是点微信毫无反应（2026-12-09 22:39 实测）。
say "会话启动"

# --- 1b) 后台点掉登录页的绿色按钮（用户口径：点微信 = 登录自动点） ---
# 放在这里而不是 config.lua 的 cmd 里：launcher 会把 cmd 包成
# `sh -c '<cmd>; echo $? >rc'`，末尾挂 `&` 就成了 `& ; echo` →
# `sh: Syntax error: ";" unexpected`，会话根本起不来（2026-12-09 23:57）。
# wx-login.lua 自己等 wayland / 微信窗口出现，点了就退，不常驻不轮询；
# 它只在**原图上找到一块实心绿矩形**（填充率>0.45、167x35 那种）时才点，
# 散落的绿点（在线圆点/绿头像）不成块，fill 过不了闸，一个像素都不碰。
# 用 /opt/desktop/bin 这份：它是 wx-login.lua 唯一副本（2026-12-10 之前
# /opt/wechat/bin 还留过一份 12-09 的旧版 46KB，抓屏写死 `grim -o HDMI-A-1`
# + 靠白色占比分类，每帧 rc=1 从不生效，已删）。
( sleep 4; exec luajit /opt/desktop/bin/wx-login.lua --timeout 180 ) \
	</dev/null >>/tmp/wx-login-auto.log 2>&1 9>&- &

dbus-run-session -- sway -c /opt/desktop/wechat.conf 9>&-
RC=$?
say "sway 已退出 (rc=$RC)；不做 kill，wechat=$(pgrep -c -x wechat) wxl=$(pgrep -cf "wx-layout[.]lua")"
say "会话结束"
exit 0

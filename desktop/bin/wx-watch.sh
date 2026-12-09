#!/bin/sh
# wx-watch.sh —— 重启微信会话并每 3 秒记录「窗口在不在 / 状态」（一次性的观测脚本）
export SWAYSOCK=""
LOG=/tmp/wx-watch.log
: >"$LOG"
say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG"; }

say "== 停旧会话 =="
kill "$(pgrep -x wechat | head -1)" 2>/dev/null
sleep 2
kill "$(pgrep -x sway | head -1)" 2>/dev/null
sleep 3
say "旧会话清理: wechat=$(pgrep -c -x wechat) sway=$(pgrep -c -x sway)"

say "== 拉起新会话 =="
setsid runuser -u box -- env HOME=/home/box XDG_RUNTIME_DIR=/run/user/1000 \
	WLR_XWAYLAND=/bin/true sh /opt/desktop/bin/wx-session.sh >/tmp/wx-restart.out 2>&1 &

i=0
while [ "$i" -lt 60 ]; do
	sleep 3
	i=$((i + 1))
	sock=$(ls /run/user/1000/sway-ipc.*.sock 2>/dev/null | head -1)
	appids=""
	if [ -n "$sock" ]; then
		appids=$(SWAYSOCK="$sock" swaymsg -t get_tree 2>/dev/null |
			grep -o '"app_id": "[^"]*"' | sed 's/.*: "//;s/"//' | sort -u | tr '\n' ',')
	fi
	st=$(timeout 8 /usr/local/bin/luajit /opt/desktop/bin/wx-login.lua --state 2>/dev/null |
		sed -n 's/.*"state":"\([A-Z]*\)".*/\1/p' | tail -1)
	say "t=$((i * 3))s wechat=$(pgrep -c -x wechat) sway=$(pgrep -c -x sway) apps=[$appids] state=${st:-none}"
done
say "== 结束 =="

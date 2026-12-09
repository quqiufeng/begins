#!/bin/sh
# wx-autologin.sh —— 微信拉起后自动点「登录」（root 身份，常驻）
#
# 为什么要有它：盒子上微信 4.x 每次（重启/会话重建）不是直接进主界面，
# 而是停在「头像 + 绿色登录按钮」那一页，要人点一下、手机上再确认一次。
# 不点就永远挂着 —— 屏幕上看是「微信打开了但用不了」，观感等于微信没了。
# wx-session.sh 是 box 身份跑的，点不了（点击走 sway IPC +
# uinput，/dev/uinput 是 root 600），所以这一环只能放在 root 侧。
#
# 判据用 wx-login.lua --state（纯颜色统计：绿按钮 0.05 vs 主界面 0.0006），
# 认出 LOGIN 才真点；MAIN/QR/WAIT 一律不动（QR 必须人拿手机扫，点了也没用）。
set -u

LOG=/tmp/wx-autologin.log
INTERVAL=${WX_AUTOLOGIN_INTERVAL:-5}
LUA=/usr/local/bin/luajit
WL=/opt/desktop/bin/wx-login.lua

say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG" 2>/dev/null; }

say "启动（间隔 ${INTERVAL}s）"
last=""
while :; do
	if pgrep -x wechat >/dev/null 2>&1; then
		st=$("$LUA" "$WL" --state 2>/dev/null | sed -n 's/.*"state":"\([A-Z]*\)".*/\1/p' | tail -1)
		if [ "$st" = "LOGIN" ]; then
			say "检出登录页 -> 点登录"
			"$LUA" "$WL" --timeout 120 >>"$LOG" 2>&1
			rc=$?
			say "wx-login 结束 rc=$rc"
		elif [ -n "$st" ] && [ "$st" != "$last" ]; then
			say "状态 $st（不动）"
			last=$st
		fi
	else
		last=""
	fi
	sleep "$INTERVAL"
done

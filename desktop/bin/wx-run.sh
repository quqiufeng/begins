#!/bin/sh
# wx-run.sh —— 微信进程常驻外壳（由 sway 的 `exec` 拉起，跑在 sway 的子进程里）
#
# 2026-12-12 用户口径：**微信手机可以退掉，盒子这端保持常驻**。
# 所以这里只做一件事：微信进程退了就地再拉，**不带 sway 一起退**。
#
# 为什么不能写 `sh -c '/opt/wechat/wechat ... ; swaymsg exit'`（原 wechat.conf 写法）：
# 那个分号是无条件的 —— 微信崩一次，sway 跟着退出，桌面这个 wayland 客户端窗
# 被合成器拆掉，屏幕瞬间回首页，观感就是「界面自己消失了」且没有现场可查。
# 微信缺席不该让合成器退出：sway 手里是 DRM master，它一退整个显示栈都要重来。
#
# 退避：连续失败时 2s → 4s → 8s → 16s → 30s（封顶）。登录态失效时微信会
# 反复秒退，不退避就是 2 秒一轮地刷日志、白烧 CPU。
# 兜底：连续 10 次都没起来（真登不进去 / 缺库 / 显卡崩），才 `swaymsg exit`
# 把显示器交回桌面 —— 免得停在一个永远转圈的窗口前，人还以为是卡死了。
set -u

WECHAT=${WECHAT:-/opt/wechat/wechat}
# Qt 无障碍桥：不开这个，wechat 的 Qt 控件不进 AT-SPI 树，lite/wx.lua 就没法用
# 结构定位（push button 的矩形）——只能退回写死的像素坐标，换版本/换 DPI 就点空。
# 2026-12-17 实测：盒上装了 at-spi2-core（at-spi-bus-launcher + registryd），
# wx-run.sh 里 export 后 wechat 才在 org.a11y.Bus 上挂出可访问对象。
export QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1
LOG=/tmp/wx-run.log
try=0
delay=2

say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG" 2>/dev/null; }

say "常驻外壳启动 pid=$$"
while :; do
	try=$((try + 1))
	say "起微信（第 $try 次）"
	t0=$(date +%s)
	"$WECHAT" --no-sandbox --ozone-platform=wayland --disable-dev-shm-usage
	rc=$?
	say "微信退出 rc=$rc（第 $try 次，跑了 $(( $(date +%s) - t0 ))s）"
	# 跑满 60s 再退的，不是登录态/环境问题（换号、内存吃紧、自己点退出都算正常
	# 一次运行），计数和退避归零 —— 否则一天里断几次就把 10 次额度耗光，
	# 明明能自愈却被兜底逻辑交回桌面。
	if [ $(( $(date +%s) - t0 )) -ge 60 ]; then
		try=0
		delay=2
	fi
	if [ "$try" -ge 10 ]; then
		say "连续 $try 次退出，会话收尾：swaymsg exit（显示器交回桌面）"
		swaymsg exit >/dev/null 2>&1
		exit 0
	fi
	sleep "$delay"
	delay=$((delay * 2))
	[ "$delay" -gt 30 ] && delay=30
done

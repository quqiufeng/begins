#!/bin/sh
# cage 的启动壳：chromium 先起（它的黑窗口先 map），0.6s 后把「浏览器加载中」那张图
# map 上来盖住黑屏，**固定显示 5 秒**再撤掉，屏上直接切到真首页。
#
# 为什么必须是这个顺序（踩过，别改回去）：
# cage 0.1.4 只显示**最后 map 的那个客户端**。反过来先起 splash 再 exec chromium
# 的话，chromium 的窗口后 map，会把 splash 整个盖掉 —— 实测 4.4s 抓屏仍是纯黑。
#
# 为什么需要盖：cage 没有背景色/壁纸选项，拿到 DRM master 立刻用空 buffer 清屏。
# 实测点下 ~1.0s 起全黑，chromium 到 ~4.3s 才提交首页首帧，中间三秒多纯黑。
#
# 为什么撤 splash 用固定 5 秒、不再等 CDP 判据（2026-12-13 定案，别改回去）：
# 被盖住的 chromium 不提交帧，早先按「9222 能读到 target」就撤，撤后 7s 仍全黑；
# 改成等 Page.captureScreenshot 出字节，那要 PNG 编码整屏，比首帧晚 ~2s；
# 改成等 requestAnimationFrame 是准的（点击为原点 5.0s 出帧），但用户要的是
# 「图上写着加载中，固定给它 5 秒」——比按判据切更可预期，也不会切到半张图。
# 真首帧在点击后 ~5.0s，splash 上屏 0.6s + 5s = 5.6s 撤，正好接上。
SNAP=/opt/desktop/assets/splash.raw
SPLASH=/opt/desktop/bin/splash
WARM=/opt/desktop/bin/warm.lua
KICK=/opt/desktop/bin/kick.lua
FLAG=/tmp/warm-done

rm -f "$FLAG" "$FLAG.fail" /tmp/warm.log /tmp/run.log
mark() { echo "$(awk '{print $1}' /proc/uptime) $1" >> /tmp/run.log; }
mark shell

mark chromium_exec
"$@" &
CHPID=$!

# chromium 的 wayland 窗口大约 1.2s 才 map；稍等再盖，保证 splash 是最后 map 的。
sleep 0.6
mark splash_start

SPID=
# touch /tmp/skip-splash：不铺截图窗口，只保留 warm 的强制合成（排查「遮挡导致 chromium
# 不提交帧」用；实测遮挡会让真实首帧晚 ~2s）
if [ -x "$SPLASH" ] && [ ! -f /tmp/skip-splash ] && [ -f "$SNAP" ]; then
	"$SPLASH" "$SNAP" 2560 1440 splash >/tmp/splash.log 2>&1 &
	SPID=$!
	# 遮挡期间把首帧逼出来（最多 ~12s，失败也会落 .fail 标记，不会把 splash 钉死）
	if [ -f "$WARM" ]; then
		mark warm_exec
		luajit "$WARM" 9222 "$FLAG" >/dev/null 2>/tmp/warm.err &
	fi
fi

# 固定 5 秒（从上屏算），撤图。不依赖 warm 的结论。
sleep 5
mark splash_kill
[ -n "$SPID" ] && kill "$SPID" 2>/dev/null
# 撤图后必须戳一下（踩过，别删）：被遮挡期间 chromium 不提交帧，splash 一撤，
# cage 手里只有它遮挡前的空 buffer —— 实测撤后 8s/11s 仍是纯黑，直到有按键/改样式
# 打进来才出画面。kick.lua 在页面里切换一次 html 背景，产生整屏 damage，
# 实测 1s 内从纯黑变「首页+焦点框」。没铺 splash 时它也只是一次无副作用的改样式。
if [ -n "$SPID" ] && [ -f "$KICK" ]; then
	luajit "$KICK" 9222 2 >/dev/null 2>&1 &
fi

wait "$CHPID"

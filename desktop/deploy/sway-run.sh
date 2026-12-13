#!/bin/sh
# sway 启动壳 —— 替换 cage（2026-12-13 定案）
#
# 为什么非换不可：cage 0.1.4 不实现 wlroots 的 buffer_age（累积 damage）。
# 焦点框换格时 chromium 只提交「两张卡」那块脏区，cage 把它写进当前那张后台
# buffer 就翻页，另一张 buffer 上旧的橙框永远没人擦。实测按一次 LEFT 后连抓
# 4 帧，橙框在「知乎 / 微博 / 知乎 / 微博」之间逐帧交替（DOM 里始终只有一个
# :focus，屏上每帧也只有一个框）——用户看到的「乱跳 / 同时两个选中 / 慢一拍」
# 全是这一个根因，改页面救不了。sway(wlroots 0.15.1) 有 buffer_age，所以换
# 合成器，chromium 与 browser-home.html 一行不改。
#
# 顺带把黑屏也解决了（不用 splash.c 了，别改回去）：
# sway 有背景层，`output * bg <png> fill` 起 swaybg 把「首页快照 + 加载中」铺在
# 窗口**下面**。cage 没有这个层，只能在 chromium 之上再 map 一个窗口去盖，于是
# 有两个老坑：谁后 map 谁赢（得 sleep 0.6 卡时机）、被盖住时 chromium 不提交帧
# （撤图后要 kick.lua 戳一次）。背景层没有这两个问题：它永远在最下面，chromium
# 首帧一到自然被盖住，撤图动作根本不需要。
#
# 参数：把 chromium 那整条命令原样传进来（和 cage -- 的用法一致）。
set -e

CONF=/tmp/sway-desktop.conf
CLIENT=/tmp/sway-client.sh
SPLASH=/opt/desktop/assets/splash.png

# 参数逐条单引号转义后写成脚本（见下面 exec 那段注释：不能直接写进配置）
{
	echo '#!/bin/sh'
	printf 'exec'
	for a in "$@"; do
		printf " '%s'" "$(printf %s "$a" | sed "s/'/'\\\\''/g")"
	done
	echo
} > "$CLIENT"
chmod 755 "$CLIENT"

{
	echo "xwayland disable"
	# 这条盒子上只有 chromium 一个客户端，不要边框、不要焦点跟随鼠标
	echo "default_border none"
	echo "default_floating_border none"
	echo "focus_follows_mouse no"
	echo "seat * hide_cursor 1"
	# 背景层：有 splash.png 就铺它，没有就纯黑（至少不闪白）
	if [ -f "$SPLASH" ]; then
		echo "output * bg $SPLASH fill"
	else
		echo "output * bg #000000 solid_color"
	fi
	# chromium 一 map 就满屏（kiosk 之外再兜一层，免得 app_id 判定变了留边框）
	echo 'for_window [app_id=".*"] fullscreen enable'
	echo 'for_window [class=".*"] fullscreen enable'
	# 千万不要在这里写 `exec <整条命令>`：sway 配置文件先把这一行按空白切
	# token、再交给 sh -c 拼回去，含逗号的参数会被吃掉。实测传进来的
	# `--accept-lang=zh-CN,zh` 变成 `--accept-lang=zh-CN`，后面
	# `file://…browser-home.html`、`--proxy-server`、`--remote-debugging-port`
	# 整段消失，屏上是裸 chromium 新标签页（还带标签栏）。所以命令落成脚本，
	# 配置里只 exec 那个脚本，命令行文本永不经过 sway 的解析器。
	echo "exec $CLIENT"
} > "$CONF"

exec sway -c "$CONF" -d >/tmp/sway.log 2>&1

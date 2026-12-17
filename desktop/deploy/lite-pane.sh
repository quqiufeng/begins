#!/bin/sh
# /opt/desktop/bin/lite-pane.sh —— 微信侧栏：把 lite 的 TUI 摆进 sway 里，跟微信并排。
#
# 为什么需要它：微信跑在 sway 里独占 DRM master，桌面（KMSDRM 直出）整个被挂起，
# 这时候 wx-bridge 收到消息只能把 lite 丢到 VT1 上 —— 而 VT1 的字被 sway 的主
# plane 盖着，电视上看不见（2026-12-09 15:55 那次「投递失败」就是这么来的）。
# 唯一能同时看见微信和 lite 的地方，是 sway 自己：再开一个终端窗口放 lite。
#
# 为什么必须是 root 起 foot：lite 的代码、模型、记忆都在 root 家目录，box 用户读
# 不了；而 root 连 box 的 wayland socket 没问题（CAP_DAC_OVERRIDE 绕过 /run/user/
# 1000 的 0700）。所以这个脚本由 lite-pane.service（root）拉起，不写进 wechat.conf。
#
# 2026-12-09 19:42 修：这里以前判「mem.lock 被占 → 加 --readonly」，那是**错的**。
#   serve 常驻持锁，于是侧栏永运只读，收进来的每一轮 turns/remember 全被丢掉。
#   正解是 lite 自带的 attach（lua/main.lua:23 `lite attach --port 8765`）：
#   侧栏只是 serve 的前端，agent 只有 serve 一个，记忆正常落盘。
#   只有 serve 没在跑时才自己起独立 TUI（那时锁是空的，抢得到）。
set -u

WL=${WL_DISPLAY_SOCK:-/run/user/1000/wayland-1}
LOG=/tmp/lite-pane.log
say() { echo "[lite-pane $(date +%H:%M:%S)] $*" >>"$LOG"; }

# sway 起来之前 wayland-1 还不存在：等它（最长 20s），超时就退出，别留失败单元。
i=0
while [ ! -S "$WL" ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
if [ ! -S "$WL" ]; then say "wayland socket 没出现（$WL），退出"; exit 0; fi

# 等微信窗口进树再起 foot（2026-12-09 23:2x 修）：
#   以前 foot 先 map → 当时它是唯一窗口，sway 给它整屏 2560x1440；
#   微信随后进来平铺，foot 才被挤到右半 —— 用户看到的就是「全屏闪一下再变右栏」。
#   顺序反过来就没有这一帧：微信先占左半，foot 后进默认贴右。
SS=$(ls /run/user/1000/sway-ipc.* 2>/dev/null | head -1)
if [ -n "$SS" ]; then
	i=0
	while [ "$i" -lt 60 ]; do
		if SWAYSOCK="$SS" swaymsg -t get_tree 2>/dev/null | grep -q '"app_id": "wechat"'; then
			say "微信窗口已进树（$(echo "$i" | awk '{printf "%.1fs", $1/2}')），再起 foot"
			break
		fi
		sleep 0.5; i=$((i + 1))
	done
	[ "$i" -ge 60 ] && say "等微信窗口超时 30s，照样起 foot（不让侧栏缺席）"
else
	say "找不到 sway socket，直接起 foot"
fi

# 侧栏背景透明度：0.7 = 70% 不透明（即透明 30%），壁纸透一点但不糊字。
# foot 的 alpha 在 sway 下生效（sway 会给 alpha<1 的窗口做混合），"透明 30%" → 0.7。
PANEL_ALPHA=${LITE_PANE_ALPHA:-0.7}
# 字号：foot 默认 monospace:size=8，用户要「加大 4 个字号」→ 12。
PANEL_FONT=${LITE_PANE_FONT:-monospace:size=12}

LITE=${LITE_BIN:-/root/.local/share/lite/tools/lite}
SERVE_PORT=${LITE_SERVE_PORT:-8765}
ARGS=${LITE_ARGS:-}

# serve 在线 → attach（唯一 agent 在 serve，记忆正常写）。
# serve 不在 → 独立 TUI；此时 mem.lock 理论上空着，抢得到。
if curl -sf -m 2 -o /dev/null "http://127.0.0.1:$SERVE_PORT/health" 2>/dev/null; then
	ARGS="$ARGS attach --port $SERVE_PORT"
	say "serve 在线(:$SERVE_PORT) → attach（不再 --readonly）"
else
	say "serve 不在线(:$SERVE_PORT) → 起独立 TUI"
fi

mkdir -p /root/.local/share/lite/ws
say "起 foot 侧栏（lite $ARGS）"
# 2026-12-10 20:2x 修：lite 自己 /reboot 时是「换一个全新进程」——serve 走
# os.exit(75)，tools/lite-lua 监督循环拉起带 --reboot 的新进程（见 lua/main.lua:514）。
# 侧栏 attach 连的是**旧 serve 的 socket**，换代那一刻必然断开（tui/attach.lua:345
# 走 `rerr == "closed"` 分支），于是 foot 里只剩一行 [lite 已退出]，右半屏全黑 ——
# 看着像 lite 挂了，其实 serve 活得好好的（pid 725/768 不变，/health 一直 ok）。
# 断线退出码和用户 quit/ESC 一样都是 0，从外面分不出来，所以这里不认退出码：
# 断了就 1s 后重连；serve 换代只要一秒多，连上后 attach 会 replay 最近的历史
# （serve.lua REPLAY_MAX=500），画面接着显示上下文，不是空屏。
# 连续 60 次（≈1min）都连不上才认栽，落回 sleep infinity 留着窗口不消失。
# 真要关掉这条栏：touch /run/lite-pane.hold 或 systemctl stop lite-pane。
exec env XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=$(basename "$WL") HOME=/root \
	LITE_HOME=/root/.local/share/lite \
	LITE_MODELS=/opt/models \
	LITE_MEMDB_DIR=/root/.local/share/lite/memdb \
	LITE_MEMORY_DIR=/opt/lite \
	LITE_ESC_QUIT=1 \
	foot --app-id=lite -o colors.alpha="$PANEL_ALPHA" -o font="$PANEL_FONT" -e sh -c "
cd /root/.local/share/lite/ws || exit 1
fail=0
while :; do
	if [ -e /run/lite-pane.hold ]; then
		echo '[lite 侧栏已停止（/run/lite-pane.hold）]'
		exec sleep infinity
	fi
	t0=\$(date +%s)
	'$LITE' $ARGS
	rc=\$?
	t1=\$(date +%s)
	[ \$((t1 - t0)) -ge 10 ] && fail=0
	if [ \$fail -ge 60 ]; then
		echo
		echo '[lite 已退出：连续 60 次连不上 :$SERVE_PORT，窗口留着]'
		exec sleep infinity
	fi
	fail=\$((fail + 1))
	echo
	echo \"[lite attach 断开 rc=\$rc — 1s 后重连，历史会 replay]\"
	sleep 1
done
"

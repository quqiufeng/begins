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
# sleep infinity：lite 退出后（/exit、ESC）别让窗口跟着消失，否则侧栏空了要重开微信。
exec env XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=$(basename "$WL") HOME=/root \
	LITE_HOME=/root/.local/share/lite \
	LITE_MODELS=/opt/models \
	LITE_MEMDB_DIR=/root/.local/share/lite/memdb \
	LITE_MEMORY_DIR=/opt/lite \
	LITE_ESC_QUIT=1 \
	foot --app-id=lite -e sh -c \
	"cd /root/.local/share/lite/ws && '$LITE' $ARGS; echo; echo '[lite 已退出]'; exec sleep infinity"

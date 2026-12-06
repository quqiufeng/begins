#!/bin/sh
# /opt/player/hdmi-audio-on.sh — 把 axg 声卡(Amlogic)的 DAPM 路由开到 HDMI 出声
#
# 为什么需要它：125 的 x88 dtb 里 axg-sound-card 的 DAPM 默认全关，
# 哪怕 `/proc/asound/cards` 里出现了 X88PROX3，aplay 也会报
#   fe.dai-link-0 no valid Playback path / no backend DAIs enabled
# （DPCM 连接检查走的是运行期 DAPM 路径，不是静态图，控件不开就找不到 BE）。
#
# 关键四处（少一处就 EIO）：
#   FRDDR_A SRC 1 EN  on          前端 FIFO 的源开
#   TOHDMITX          on          TOHDMITX 这个 mux 总开关
#   TOHDMITX I2S SRC  I2S B       TDMOUT_B 走的是 I2S_IN_B（默认 I2S A → 哑）
#   TDMOUT_B SRC SEL  IN 0 / FRDDR_A SINK 1 SEL = OUT 1（默认已是）
#
# 幂等：重复跑只重设同样的值；没有 axg 卡（别的机器/别的 dtb）就静默退出 0。
set -u

CARD=""
for c in /proc/asound/card*/id; do
	[ -r "$c" ] || continue
	[ "$(cat "$c")" = X88PROX3 ] && CARD=${c#/proc/asound/card}; CARD=${CARD%/id}
done
[ -n "$CARD" ] || exit 0

set_() { amixer -c "$CARD" -q sset "$1" "$2" >/dev/null 2>&1; }

set_ "FRDDR_A SRC 1 EN"   on
set_ "FRDDR_A SINK 1 SEL" "OUT 1"
set_ "TDMOUT_B SRC SEL"   "IN 0"
set_ "TDMOUT_B Gain Enable" on
set_ "TOHDMITX"           on
set_ "TOHDMITX I2S SRC"   "I2S B"

exit 0

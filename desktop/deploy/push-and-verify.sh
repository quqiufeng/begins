#!/bin/sh
# 一条命令把本机产物推到盒子并跑完本轮播放优化的五项验收。
# 盒子（123）一上线就跑这个，不用再手敲 scp/ssh：
#   ./desktop/deploy/push-and-verify.sh [user@host] [影片 URI]
# 验收项：① 起播耗时 ② AVSYNC 首帧开闸（d 值）③ 快进残留旧声
#        ④ GLSPLIT/GLPHASE 分账 ⑤ 有画有声音轨
set -u
HOST=${1:-root@192.168.1.123}
FILM=${2:-nas:/av/JUL-085.mp4/JUL-085.mp4}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
BIN="$REPO/hevcdec/v4l2hevc-aarch64"
SH="$REPO/desktop/deploy/play.sh"

die() { echo "缺 $BIN：先在 hevcdec/ 交叉编译"; exit 1; }
[ -f "$BIN" ] || die
ping -c1 -W2 "${HOST#*@}" >/dev/null 2>&1 || {
	echo "盒子 ${HOST#*@} 不在线，稍后再跑"; exit 1; }

echo "── 1) 部署 ─────────────────────────────────"
scp -q "$BIN" "$HOST:/opt/drm/v4l2hevc-aarch64" || exit 1
scp -q "$SH"  "$HOST:/opt/player/play.sh"        || exit 1
ssh -o ConnectTimeout=8 "$HOST" 'chmod +x /opt/drm/v4l2hevc-aarch64 /opt/player/play.sh; sync; echo 部署完成'

echo "── 2) 起播耗时 + 上屏握手 ────────────────────"
ssh -o ConnectTimeout=8 "$HOST" "
  ./play.sh stop >/dev/null 2>&1; sleep 2; : >/tmp/play.log
  T0=\$(date +%s%3N)
  PLAY_ENV=/root/.env ./play.sh -d '$FILM' 0 >/dev/null 2>&1 &
  i=0
  while [ \$i -lt 200 ]; do
    grep -qE '^RAWIN: 首帧上屏|^RENDER: mode=|\"paused\"' /tmp/play.log 2>/dev/null && break
    i=\$((i+1)); sleep 0.1
  done
  echo 起播到首帧 \$((\$(date +%s%3N) - T0))ms
  grep -m3 -E 'AVDEC 进程内硬解|AVDEC: .*fps|RAWIN: 首帧上屏|RENDER: mode=' /tmp/play.log
"

echo "── 3) AVSYNC 首帧开闸 / d 值 ─────────────────"
ssh -o ConnectTimeout=8 "$HOST" "
  ./play.sh stop >/dev/null 2>&1; sleep 2; : >/tmp/play.log
  SYNC=1 AUDIO_GATE=1 ./play.sh -d '$FILM' 0 >/dev/null 2>&1
  sleep 20
  grep -E 'AVSYNC|音频闸门已关|RAWIN: 首帧上屏' /tmp/play.log | head -14
  grep -E 'SYNC' /tmp/play.log | sed -n '1,6p'
"

echo "── 4) 快进：就地 seek / 无残留旧声 ───────────"
ssh -o ConnectTimeout=8 "$HOST" "
  ./play.sh key fwd:30 >/dev/null 2>&1
  sleep 4
  grep -E 'SEEK|audio_reseek|delegate|AVDEC: .*seek' /tmp/play.log | tail -12
  ./play.sh stop >/dev/null 2>&1
"

echo "── 5) GLSPLIT / GLPHASE ──────────────────────"
ssh -o ConnectTimeout=8 "$HOST" "sh /root/tprof.sh '$FILM'"

echo "── 打完收工 ──────────────────────────────────"
ssh -o ConnectTimeout=8 "$HOST" 'systemctl is-active desktop'

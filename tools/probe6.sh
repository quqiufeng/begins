#!/bin/sh
# probe6.sh <src> [wait_s] —— 起播并抓驱动 dyndbg 真值 + 抓帧评分
SRC="$1"; WAIT="${2:-25}"

for p in $(pgrep -f "[v]4l2hevc-aarch64"); do kill -9 $p 2>/dev/null; done
sleep 2
rm -f /tmp/play.log
dmesg -C

env setsid nohup /opt/player/play.sh "$SRC" >/tmp/r.log 2>&1 </dev/null &
sleep "$WAIT"

alive=$(pgrep -f "[v]4l2hevc-aarch64" >/dev/null && echo yes || echo no)
/opt/drm/grabplane-aarch64 >/tmp/gp.log 2>&1
SZ=$(awk '/^fb /{print $2}' /tmp/gp.log | head -1)
case "$SZ" in *x*) W=${SZ%x*}; H=${SZ#*x}; s1=$(python3 /root/plane_score.py /tmp/plane.raw "$W" "$H");; *) s1="NA";; esac
sleep 2
/opt/drm/grabplane-aarch64 >/tmp/gp.log 2>&1
case "$SZ" in *x*) s2=$(python3 /root/plane_score.py /tmp/plane.raw "$W" "$H");; *) s2="NA";; esac

echo "=== $(basename "$SRC")  wait=${WAIT}s alive=$alive size=$SZ score=$s1/$s2"
echo "--- 驱动侧"
dmesg | grep -aE "max_refs|frame: |decode error|can't match offset|clamped|aborting|dpb|Buffer" | sed 's/^\[[^]]*\] //' | sort | uniq -c | sort -rn | head -20
echo "--- 用户态关键行"
grep -aE "H264:|S_FMT CAP|cap buffers|GLOUT: target|PLAY: submit|PERF decode" /tmp/play.log | tail -6

for p in $(pgrep -f "[v]4l2hevc-aarch64"); do kill $p 2>/dev/null; done
sleep 1

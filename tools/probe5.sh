#!/bin/sh
# probe5.sh <src> <N> [env=val ...]
# 抓帧评分 + 动态校验：任何一帧完全不动 → 判为抓桌面/播放失败，不接受该次结果。
SRC="$1"; N="${2:-8}"; shift 2

for p in $(pgrep -f "[v]4l2hevc-aarch64"); do kill -9 $p 2>/dev/null; done
sleep 2
rm -f /tmp/play.log /tmp/plane.raw /tmp/plane_prev.raw

env "$@" setsid nohup /opt/player/play.sh "$SRC" >/tmp/r.log 2>&1 </dev/null &
sleep 9

if ! pgrep -f "[v]4l2hevc-aarch64" >/dev/null; then
	echo "RESULT $* $(basename "$SRC"): PLAYER-DIED"
	tail -4 /tmp/r.log
	exit 1
fi

tgt=$(grep -a "GLOUT: target" /tmp/play.log | tail -1)
k=0; out=""; moved=0; ids=0
while [ $k -lt $N ]; do
	k=$((k+1))
	/opt/drm/grabplane-aarch64 >/tmp/gp.log 2>&1
	SZ=$(awk '/^fb /{print $2}' /tmp/gp.log | head -1)
	case "$SZ" in
	*x*) ;;
	*) out="$out --"; sleep 1; continue ;;
	esac
	W=${SZ%x*}; H=${SZ#*x}
	cp -f /tmp/plane.raw /tmp/plane_cur.raw 2>/dev/null
	s=$(python3 /root/plane_score.py /tmp/plane.raw "$W" "$H")
	d=0
	if [ -f /tmp/plane_prev.raw ]; then
		d=$(cmp -l /tmp/plane_prev.raw /tmp/plane.raw 2>/dev/null | wc -l)
	fi
	cp -f /tmp/plane.raw /tmp/plane_prev.raw 2>/dev/null
	[ "$d" -gt 0 ] && moved=$((moved+1))
	out="$out $s"
	sleep 1
done

alive=$(pgrep -f "[v]4l2hevc-aarch64" >/dev/null && echo yes || echo no)
echo "RESULT $* $(basename "$SRC") size=$SZ score:$out moved:$moved/$N alive:$alive"
echo "  $tgt"

for p in $(pgrep -f "[v]4l2hevc-aarch64"); do kill $p 2>/dev/null; done
sleep 1
[ "$moved" -lt $((N - 1)) ] && echo "  !! 帧间几乎无变化，结果不可信"
exit 0

#!/bin/sh
# 停播放器 + ffmpeg（按 comm 精确匹配，不碰 ssh 自身）
ps -eo pid,comm | awk '$2=="v4l2hevc-aarch6" || $2=="ffmpeg" {print $1}' > /tmp/kill.list
cat /tmp/kill.list
for p in $(cat /tmp/kill.list); do kill "$p" 2>/dev/null; done
sleep 2
echo "--- still:"
ps -eo pid,comm | awk '$2=="v4l2hevc-aarch6" || $2=="ffmpeg" {print "STILL", $1, $2}'
echo "--- cma:"
awk '/CmaTotal|CmaFree/' /proc/meminfo

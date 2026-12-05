#!/bin/bash
# 在盒子 HDMI 屏上显示 native-reader（KMSDRM，无需 X）
set -u
BOOK="${1:-/opt/reader/testdata/sample.txt}"
LOG=/tmp/reader-display.log
SOCK=/tmp/native-reader-automation.sock

pkill -f "[n]ative-reader" 2>/dev/null
sleep 1
rm -f "$SOCK"
: > "$LOG"

cd /opt/reader || exit 1
export READER_ROOT=/opt/reader
# libmupdf 没有 DT_RUNPATH（RUNPATH 不传递），它的 NEEDED（libgumbo/libmujs/
# libzip）只能靠这条路径找到；cjson 是 agent/automation 要的 C 模块。
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}/opt/reader/build"
export LUA_CPATH="/opt/reader/lib/lua/5.1/?.so;${LUA_CPATH:-;;}"
# 直投统一出口；阅读器由桌面让出屏幕后进入，不要求拿 master
DRM_REQUIRE_MASTER=0 . /opt/drm/direct-env.sh
export SDL_RENDER_DRIVER=software

setsid ./build/native-reader "$BOOK" </dev/tty1 >>"$LOG" 2>&1 &
disown

for i in $(seq 1 30); do [ -S "$SOCK" ] && break; sleep 0.5; done
echo "pid=$(pgrep -f "[n]ative-reader" | head -1)"
echo "sock=$([ -S "$SOCK" ] && echo up || echo down)"
echo "--- log ---"; cat "$LOG"

#!/bin/bash
# 在盒子上后台拉起 native-reader，脱离当前会话
set -u
BOOK="${1:-/opt/reader/testdata/sample.txt}"
LOG=/tmp/reader-run.log
SOCK=/tmp/native-reader-automation.sock

pkill -f "[n]ative-reader testdata" 2>/dev/null
pkill -f "[n]ative-reader /opt" 2>/dev/null
sleep 1
rm -f "$SOCK"
: > "$LOG"

cd /opt/reader || exit 1
export READER_ROOT=/opt/reader
# libmupdf 自己没有 DT_RUNPATH（RUNPATH 不传递），它的 NEEDED（libgumbo/
# libmujs/libzip…）只能靠这条路径找到；缺了会报 libgumbo.so.3: cannot open。
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}/opt/reader/build"
# cjson 是 tools/reader-agent 与 automation 层要的 C 模块，盒上没有现成的
# lua5.1 cjson（luajit 内建库里没有），所以随 reader 一起摆进 /opt/reader/lib。
export LUA_CPATH="/opt/reader/lib/lua/5.1/?.so;${LUA_CPATH:-;;}"
export SDL_VIDEODRIVER="${SDL_VIDEODRIVER:-dummy}"

setsid ./build/native-reader "$BOOK" </dev/null >>"$LOG" 2>&1 &
disown

for i in $(seq 1 20); do
    [ -S "$SOCK" ] && break
    sleep 0.5
done

echo "pid=$(pgrep -f '[n]ative-reader' | head -1)"
echo "sock=$([ -S "$SOCK" ] && echo up || echo down)"
echo "--- log ---"
cat "$LOG"

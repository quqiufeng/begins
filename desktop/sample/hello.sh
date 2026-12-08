#!/bin/sh
# hello.sh — 桌面格子/手动起 hello（直出全屏，一行 hello）
# 桌面 launcher 会先 app.yield，这里只负责 exec；退出后桌面 Restart=always 回来。
exec luajit /opt/hello/hello.lua "$@"

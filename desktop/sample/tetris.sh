#!/bin/sh
# tetris.sh — 桌面格子/手动起俄罗斯方块（SDL 直出全屏）
# 桌面 launcher 会先 app.yield，这里只负责 exec；退出后桌面 Restart=always 回来。
exec luajit /opt/tetris/tetris.lua "$@"

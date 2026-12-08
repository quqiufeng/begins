#!/bin/sh
# game.sh — 桌面格子/手动起小游戏（SDL 直出全屏，落块）
# 桌面 launcher 会先 app.yield，这里只负责 exec；退出后桌面 Restart=always 回来。
exec luajit /opt/game/game.lua "$@"

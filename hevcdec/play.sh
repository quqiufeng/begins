#!/bin/sh
# play.sh（收编后的空壳）
#
# 播放器的唯一源是 desktop/deploy/play.sh → 部署到盒上 /opt/player/play.sh。
# 这一份以前是「只读区里的历史副本」，结果 4K 的修补全打在这份上（AVMODE=auto、
# drm_sweep、降频按 AVDEC 判），桌面那份反而没有 —— 两盒跑的是两份不同的
# play.sh（121 = 这份 75KB，123 = 桌面那份 100KB），同一个功能在两台机器上
# 是两套代码。现在收成一条：逻辑只许改 desktop/deploy/play.sh。
#
# 保留这个路径只是让老命令/老文档里的 `hevcdec/play.sh ...` 还能跑。
exec "$(dirname "$0")/../desktop/deploy/play.sh" "$@"

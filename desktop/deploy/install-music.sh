#!/bin/sh
# desktop/deploy/install-music.sh — 把「音乐」app 的三个文件装到盒子（默认 123 x98h）
#
#   ./install-music.sh                 部署
#   HOST=192.168.1.121 ./install-music.sh
#   ONLY=pl-osd ./install-music.sh     只补一个（pl-osd | music | gen）
#
# 为什么单独一个脚本：这三个文件一直是手工 scp 的，仓库/盒子没有任何自动同步，
# 2026-11-29 就因为 /root/pl-osd.lua 被弄丢过一次 —— 表现是「音乐 app 效果不对」：
# mpv 照常起频谱，但播放列表 OSD / 选歌光标 / 歌词全没了（music.sh 里的
# --script=/root/pl-osd.lua 指向不存在的文件，mpv 只打一行 warning 就继续）。
#
# 幂等：直接覆盖，覆盖前把盒上旧文件留在 <文件>.bak（同名只留一份）。
set -e
HOST="${HOST:-192.168.1.123}"
DEST="${DEST:-/root}"                 # 和 music.sh 里写死的路径一致，别随便改
HERE="$(cd "$(dirname "$0")" && pwd)"
TOOLS="$(cd "$HERE/../tools" && pwd)"
ONLY="${ONLY:-all}"

# 本地文件 → 盒子路径 → 权限
pick() { # pick 短名  → 设 src/dst/mode
	case "$1" in
	music)  src="$HERE/music.sh";                    dst="$DEST/music.sh";                    mode=755 ;;
	pl-osd) src="$HERE/pl-osd.lua";                  dst="$DEST/pl-osd.lua";                  mode=644 ;;
	gen)    src="$TOOLS/gen-music-playlist.lua";     dst="$DEST/gen-music-playlist.lua";     mode=755 ;;
	*) echo "  未知目标：$1" >&2; return 1 ;;
	esac
}

echo "→ $HOST:$DEST"

b64put() { # b64put 本地文件 远端路径 权限
	f=$1 d=$2 m=$3
	[ -f "$f" ] || { echo "  缺文件：$f" >&2; return 1; }
	# 旧文件留底：弄丢/改坏时能立刻对回来
	ssh "root@$HOST" "test -f '$d' && cp -f '$d' '$d.bak' || true"
	B64=$(base64 -w0 "$f")
	ssh "root@$HOST" "echo $B64 | base64 -d > '$d' && chmod $m '$d'"
	echo "  $d  $m  $(ssh "root@$HOST" "md5sum '$d' | cut -d' ' -f1")  ← $(md5sum "$f" | cut -d' ' -f1)"
}

for k in music pl-osd gen; do
	[ "$ONLY" = all ] || [ "$ONLY" = "$k" ] || continue
	pick "$k"
	b64put "$src" "$dst" "$mode"
done

# 语法自检：盒子上的 luajit（123 是 /opt/reader/bin/luajit，不在 PATH）过一遍 loadfile。
# 只查这两个 lua；music.sh 是 sh，用 sh -n。
ssh "root@$HOST" '
L=""
for c in /opt/reader/bin/luajit /usr/local/bin/luajit /opt/desktop/bin/luajit /usr/bin/luajit; do
	[ -x "$c" ] && L=$c && break
done
for f in '"$DEST"'/pl-osd.lua '"$DEST"'/gen-music-playlist.lua; do
	[ -f "$f" ] || continue
	if [ -z "$L" ]; then echo "  $f  (无 luajit，跳过语法检查)"; continue; fi
	"$L" -e "local a,b=loadfile(\"$f\"); if a then print(\"  $f  syntax OK\") else io.stderr:write(\"  \"..b..\"\n\") os.exit(1) end"
done
sh -n '"$DEST"'/music.sh && echo "  '"$DEST"'/music.sh  sh -n OK"
'

echo
echo "装完。点桌面「音乐」图标验证；不行就看："
echo "  ssh root@$HOST 'ls -l $DEST/{music.sh,pl-osd.lua,gen-music-playlist.lua}*'"
echo "回滚：ssh root@$HOST 'mv $DEST/pl-osd.lua.bak $DEST/pl-osd.lua'"

#!/bin/sh
# /opt/player/music.sh — 全屏音乐播放器（桌面「音乐」图标调它）
#
# 流程（用户 2026-11-28 定的顺序，别改回去）：
#   1) 按配置的曲库目录扫一遍 NAS，把歌单写到 /opt/player（默认 /opt/player/music.m3u）
#   2) 再起 mpv：独占 DRM 直出显示器，音频走 USB 声卡
# mpv 出图是频谱条 + 左上角播放列表 OSD（pl-osd.lua）；遥控由 keybd 的
# apps/music.lua 走下面的 IPC 控制口，不靠 evdev 抢设备：
#   OK=播放/暂停  左右=上一首/下一首  音量±  静音  返回=退出（桌面自动回来）
#
# 开 app 先让人选曲库（2026-12-13 用户要的）：mpv 先起 idle 窗口，「本地 music」
# （默认光标）/「NAS 音乐目录」两行，上下选、OK 确认后 pl-osd.lua 现扫目录再开播。
#   MUSIC_PICK     1=开选择页（默认）；0=不问，直接按下面的目录开播
#   MUSIC_LOCAL_DIR 本地曲库目录，默认 $HOME/music（盒上是 /root/music）
#
# 环境变量（都可覆盖，调试用）：
#   MUSIC_DIR      曲库目录，优先级最高（临时换目录/调试用；给了它就不问，直接放它）
#   否则读 ~/.env 的 WEBDAV_MUSIC（设置页「NAS → 音乐目录」改的就是它）
#   再否则用内置默认 dav://192.168.1.53:5005/sata11-18072858035/mp3/无损
#                  （也认 /sata11-... 纯路径和 http://host:port/path）
#   MUSIC_PLAYLIST 歌单落点，默认 /opt/player/music.m3u
#   MUSIC_REGEN    0=直接用现成歌单，不重扫（默认 1=每次都重扫）
#   MUSIC_SOCK     控制口，默认 /tmp/m.sock（要和 keybd apps/music.lua 一致）
#   MUSIC_AO       ALSA 设备，默认 alsa/plughw:CARD=LC2100,DEV=0（USB 声卡）
#   MUSIC_VOL      初始音量，默认 50
set -u

# 配置单一真相是 ~/.env（盒子上的 /root/.env；/opt/desktop/.env 是它的软链）。
# 必须先 source 再取 DIR/WEBDAV_MUSIC —— 老版本把 source 放在后面，于是曲库目录
# 永远拿不到 .env 里的值，设置页改了也不生效。兼容三种身份：
#   root（desktop 常驻）→ $HOME/.env = /root/.env；box 用户读不到 /root 时退回软链。
for _e in "${DESKTOP_ENV_FILE:-}" "$HOME/.env" /root/.env /opt/desktop/.env; do
	[ -n "$_e" ] && [ -f "$_e" ] && . "$_e" 2>/dev/null && break
done

DIR=${MUSIC_DIR:-}
# 设置页存 WEBDAV_MUSIC 时可能带引号（env_render 会加），source 过就没了；
# 万一没 source 成功（权限/换盒子）再手动剥一层，免得路径里混进引号扫不到文件。
[ -n "$DIR" ] || DIR=$(printf '%s' "${WEBDAV_MUSIC:-}" | sed -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//')
[ -n "$DIR" ] || DIR=dav://192.168.1.53:5005/sata11-18072858035/mp3/无损

# ---- 曲库选择：开 app 时先问「本地 music / NAS 音乐目录」，默认光标在本地 ----
# 默认开；MUSIC_PICK=0 关掉（回到「直接用 WEBDAV_MUSIC 那条链」的老行为）。
# MUSIC_DIR 显式给定（调试/换目录）时不再问，那个值就是要放的目录。
LOCAL_DIR=${MUSIC_LOCAL_DIR:-}
[ -n "$LOCAL_DIR" ] || LOCAL_DIR=${HOME:-/root}/music
# NAS 那一项就是 DIR（WEBDAV_MUSIC 的 dav://… / http(s)://… / /顶层路径 三种写法都认）
NAS_DIR=$DIR
PICK=${MUSIC_PICK:-1}
[ -n "${MUSIC_DIR:-}" ] && PICK=0
# 歌单生成器是 LuaJIT + libcurl FFI（复用桌面 core/dav.lua），不需要 python3
LUAJIT=${MUSIC_LUA:-${LUAJIT:-}}
if [ -z "$LUAJIT" ]; then
	for c in /usr/local/bin/luajit /opt/desktop/bin/luajit /usr/bin/luajit; do
		[ -x "$c" ] && LUAJIT=$c && break
	done
fi
LIST=${MUSIC_PLAYLIST:-/opt/player/music.m3u}
GEN=${MUSIC_GEN:-/opt/player/gen-music-playlist.lua}
SOCK=${MUSIC_SOCK:-/tmp/m.sock}
# 出声的卡交给 /opt/player/audio-dev.sh 统一算：别写死 CARD=LC2100，
# 换声卡/拔插换卡号就哑，而且用户没法自己切。
#   audio-dev.sh list            看有哪些能放音的卡
#   audio-dev.sh set HDMI        切到 HDMI；set LC2100 切回小尾巴；auto 恢复自动
DEV=${MUSIC_AO:-}
if [ -z "$DEV" ] && [ -x /opt/player/audio-dev.sh ]; then
	DEV=$(/opt/player/audio-dev.sh get 2>/dev/null) || DEV=""
fi
# 兜底不许写死某张卡：audio-dev.sh 没装（或算不出来）时自己探一遍。
# 以前这里写死 CARD=LC2100，挪到没这块 USB 声卡的盒子（121）就整片哑掉。
probe_dev() {
	for _d in /proc/asound/card*/usbid; do
		[ -f "$_d" ] || continue
		_i=$(printf '%s' "$_d" | sed -n 's#/proc/asound/card\([0-9]*\)/usbid#\1#p')
		_id=$(sed -n "s/^ *$_i \[ *\([^] ]*\) *\].*/\1/p" /proc/asound/cards 2>/dev/null)
		[ -n "$_id" ] && { printf 'alsa/plughw:CARD=%s,DEV=0' "$_id"; return 0; }
	done
	_id=$(aplay -l 2>/dev/null | sed -n 's/^card [0-9]*: \([^ ]*\) \[.*/\1/p' | head -n1)
	[ -n "$_id" ] && { printf 'alsa/plughw:CARD=%s,DEV=0' "$_id"; return 0; }
	return 1
}
[ -n "$DEV" ] || DEV=$(probe_dev 2>/dev/null) || DEV=""
# 还探不到就不给 --audio-device，让 mpv 用 ALSA 默认设备，别硬塞一个不存在的卡
AO_ARGS="--ao=alsa"
[ -n "$DEV" ] && AO_ARGS="--ao=alsa --audio-device=$DEV"
printf 'music.sh: 音频输出: %s\n' "${DEV:-ALSA 默认}" >&2
VOL=${MUSIC_VOL:-50}

# 凭据：mpv 自己不读 .env，这里补给它（歌单里不留密码）—— .env 已在上面 source。

say() { echo "music.sh: $*" >&2; }

# USB 小尾巴（LC2100 这类 UAC 声卡）的硬件音量出厂是压着的：47/63 = -16dB，
# 掉电重插又回默认值。mpv 的 --volume 是软件音量，抵不过这个衰减，
# 听着就是「在播但没声/声音发闷」。起播前把它推到 0dB 并解静音。
# 控件名各声卡不同，失败就放过，别拦着起播。
card_of_dev() {
	printf '%s' "$1" | sed -n 's/.*CARD=\([^,]*\).*/\1/p'
}
raise_usb_vol() {
	_c=$(card_of_dev "$DEV")
	[ -n "$_c" ] || return 0
	for _s in 'PCM' 'PCM Playback' 'Speaker' 'Master'; do
		amixer -c "$_c" sset "$_s" 100% unmute >/dev/null 2>&1 && { say "硬件音量 $_c/$_s -> 100%"; return 0; }
	done
	return 0
}

# 上一轮留下的 socket：mpv 启动时自己会 unlink，别提前删（可能正在播）
rm -f "$SOCK.stale" 2>/dev/null || true

# 选择模式下歌单由 mpv 里的 pl-osd.lua 现扫（pl-osd 拿 MUSIC_* 这几条 env 去调生成器，
# 选完自己 loadlist），这里不再预扫——否则会先白扫一遍 NAS 才让人选。
if [ "$PICK" = 1 ] && [ -n "$LUAJIT" ] && [ -f "$GEN" ]; then
	export MUSIC_PICK=1 MUSIC_PICK_LOCAL="$LOCAL_DIR" MUSIC_PICK_NAS="$NAS_DIR"
	export MUSIC_GEN="$GEN" MUSIC_LUAJIT="$LUAJIT"
	export MUSIC_PICK_M3U="${MUSIC_PICK_M3U:-/tmp/music-pick.m3u}"
	say "曲库选择：本地 $LOCAL_DIR ／ NAS ${NAS_DIR:-（未配置）}"
	PLAY_ARGS="--idle=yes --force-window=yes"
else
	PLAY_ARGS="--playlist=$LIST --shuffle"

# ---- 1) 先生成歌单，落盘到 /opt/player ----
if [ "${MUSIC_REGEN:-1}" != 0 ] && [ -f "$GEN" ] && [ -n "$LUAJIT" ]; then
	TMP="$LIST.tmp.$$"
	if "$LUAJIT" "$GEN" "$DIR" >"$TMP" 2>/tmp/music-gen.err; then
		mv -f "$TMP" "$LIST"
		chmod 600 "$LIST" 2>/dev/null || true
		say "歌单已更新：$LIST（$(($(wc -l <"$LIST") - 1)) 首）"
	else
		rm -f "$TMP"
		say "歌单生成失败（$DIR），看 /tmp/music-gen.err；沿用旧歌单"
	fi
elif [ -z "$LUAJIT" ]; then
	say "找不到 luajit，跳过重扫歌单（用现成的 $LIST）"
fi

if [ ! -s "$LIST" ]; then
	echo "music.sh: 歌单不存在或为空：$LIST" >&2
	exit 1
fi
fi   # ← 非选择模式

# 选择模式却起不来（缺 luajit/生成器）时别让 mpv 空着手进 idle：
# 那种组合下 PLAY_ARGS 根本没赋过值，这里直接说明原因退出，桌面会自己回来。
if [ -z "${PLAY_ARGS:-}" ]; then
	echo "music.sh: 没进选择模式也没有歌单（PICK=$PICK LUAJIT=${LUAJIT:-无} GEN=$GEN）" >&2
	exit 1
fi

# ---- 2) 起 mpv：DRM 直出 + USB 出声 ----
# 频谱：音频流 asplit 出视觉支路 → showfreqs 画 640x360 → GPU 放大到 1440p
#
# 这里**不能**加 fps=N 或 select=not(mod(n,N))（都试过）：showfreqs 出来的视频支路
# 一旦套上这类滤镜，音频 EOF 之后支路还在吐帧，视频支路的 EOF 永远不到 ——
# mpv 认为这一首还没播完，playlist 就停在那里（time-pos 越过 duration 一直涨，
# 2026-11-30 实测 267s 的曲子涨到 287s 仍停在 pl=0），--loop-playlist=inf 不生效。
# 不加滤镜时视频支路随音频一起 EOF，mpv 正常进下一首。
LAVFI='[aid1]asplit[ao][vv];[vv]showfreqs=s=640x360:mode=bar:ascale=log:fscale=log,format=yuv420p[vo]'

# --gpu-dumb-mode=yes：本机 panfrost(Mali-G31) 在 2560x1440 全屏下用默认 GPU 路径
# 渲染时会 JOB_BUS_FAULT（dmesg: js fault / Unhandled Page fault in AS0），GPU 挂住后
# lavfi 的 asplit 把音频一起拖慢（time-pos 只跑 0.3~0.7x，一首放完不动），严重时 vo 段错误。
# dumb-mode 走最简合成路径，不加滤镜也不掉帧。2026-11-30 重启后干净实测 35 秒：
#   dumb-mode + 640 频谱 + OSD 脚本 → 1.00x、drops=0、avsync 0、dmesg 无 js fault
# 之前记的「dumb-mode + OSD 必崩」是 GPU 已经挂住之后测的，作废。
GPU_FLAGS='--gpu-dumb-mode=yes'

# 缩放滤镜：bilinear（频谱是电平条，放大到 1440p 看不出差别；lanczos 更耗 GPU）
SCALE='bilinear'

# 屏幕模式：按面积挑最大（上限 MUSIC_MAX_W/H，默认 2560x1440），显式交给
# mpv --drm-mode。不指定的话 mpv 跟 connector 的「首选模式」走，而 125 的内核
# cmdline `video=HDMI-A-1:1920x1080@60e` 把 1080p 插到表头 —— 1440p 屏上音乐
# 只能跑 1080p，频谱被上采样。direct-env.sh 的模式基线只管 SDL 类 app（它设
# CRTC、不管 mpv 的 --drm-mode），mpv 壳得自己传，所以这里用 mpv 自带选项兜住。
# 规矩见 docs/x98h-newapp.md §0「上屏默认规矩」。
# 连接器不能只认 status=connected：123（X98H）有画有模式表，status 仍报
# disconnected（DDC/HPD 假死，和 play.sh 的 drm_conn 是同一个坑）。照 connected
# 过滤会一个口都挑不到 → MODE_ARG 空 → mpv 跟内核兜底表跑 1024x768。
# 选法照抄 play.sh drm_conn()：先 connected 且有模式表，再退任何有模式表的口；
# 模式表非空用 grep -q . 判（sysfs st_size 恒 4096，-s 永远为真）。
# 候选模式优先取 /etc/display-mode.conf（display-adapt 的目标，如 2560x1440@60），
# 它在模式表里就直接用，否则按面积挑最大（上限 MUSIC_MAX_W/H）。
MUSIC_MAX_W=${MUSIC_MAX_W:-2560}
MUSIC_MAX_H=${MUSIC_MAX_H:-1440}
MUSIC_MODE_CONF=${MUSIC_MODE_CONF:-/etc/display-mode.conf}
_music_conn() {
	_c1=""
	for _c in /sys/class/drm/card*-HDMI-A-* /sys/class/drm/card*-*; do
		[ -d "$_c" ] || continue
		[ -f "$_c/modes" ] || continue
		grep -q . "$_c/modes" 2>/dev/null || continue
		[ -n "$_c1" ] || _c1=$_c
		[ "$(cat "$_c/status" 2>/dev/null)" = connected ] || continue
		printf '%s' "$_c"; return 0
	done
	[ -n "$_c1" ] && printf '%s' "$_c1"
}
DRM_MODE=
_conn=$(_music_conn)
if [ -n "$_conn" ]; then
	# 1) 配置里的目标模式（去掉 @刷新 尾巴）在模式表里就优先用它
	_want=""
	[ -r "$MUSIC_MODE_CONF" ] && _want=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$MUSIC_MODE_CONF" \
		| grep -m1 . | sed 's/@.*$//')
	if [ -n "$_want" ] && grep -qx -- "$_want" "$_conn/modes" 2>/dev/null; then
		DRM_MODE=$_want
	fi
	# 2) 否则按面积挑最大的（不超过上限）
	[ -n "$DRM_MODE" ] || DRM_MODE=$(awk -F'x' -v cw="$MUSIC_MAX_W" -v ch="$MUSIC_MAX_H" '
		$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $1 <= cw && $2 <= ch && $1 * $2 > a {
			a = $1 * $2; w = $1; h = $2
		}
		END { if (w) print w "x" h }' "$_conn/modes" 2>/dev/null)
fi
# 3) 模式表里只有内核兜底表（1024x768/800x600/640x480，EDID 没挂上）时宁可
#    不指定，让 mpv 自己取 connector 首选，也别把 1024x768 写死上去。
case "${DRM_MODE:-}" in
1024x768|800x600|640x480) DRM_MODE= ;;
esac
if [ -n "$DRM_MODE" ]; then
	MODE_ARG="--drm-mode=$DRM_MODE"
else
	MODE_ARG=
	[ -n "${MUSIC_QUIET:-}" ] || echo "music.sh: 没挑到屏幕模式，交给 mpv 自己决定" >&2
fi

AUTH=""
if [ -n "${WEBDAV_USER:-}" ]; then
	AUTH="Authorization: Basic $(printf '%s:%s' "$WEBDAV_USER" "${WEBDAV_PASS:-}" | base64 -w0)"
fi

# mpv 偶发段错误（vo/panfrost）时自动重启，别让音乐直接断在那里；
# 正常退出（桌面 IPC quit / 歌单放完 loop）退出码 0，不进重启分支。
# ---- 上屏后端：有合成器（sway）在就让它画 ----
# 2026-12-12 起桌面是 sway 的 wayland 客户端，DRM master 在 sway 手里；
# 走 --gpu-context=drm 会 EBUSY 重试 750×20ms=15s 然后 modeset -EPERM 直接退，
# 音乐就是「点了没反应 + 屏上还是桌面」（2026-12-19 实测 /tmp/kmsflip.log）。
# 所以：sway 的 wayland socket 在 → 走 wayland 后端当它的客户端；
# 没有合成器（老 KMS 桌面/121 直出）才退回原来的 DRM 直出。
WL_SOCK=${MUSIC_WL_SOCK:-/run/user/1000/wayland-1}
if [ -S "$WL_SOCK" ]; then
	export XDG_RUNTIME_DIR=${MUSIC_XDG_RUNTIME_DIR:-$(dirname "$WL_SOCK")}
	export WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-$(basename "$WL_SOCK")}
	VO_ARGS="--vo=gpu --gpu-context=wayland"
	MODE_ARG=
else
	VO_ARGS="--vo=gpu --gpu-context=drm"
fi

tries=0
# 起 mpv 前确认本轮开机 USB DAC 真的放过电（详见 audio-ensure.sh 注释）。
# 只做一次：mpv 崩溃重启的循环里不必再复检。
[ -x /opt/player/audio-ensure.sh ] && /opt/player/audio-ensure.sh
while :; do
raise_usb_vol
mpv --no-config $VO_ARGS $MODE_ARG $GPU_FLAGS --fs --osc=no \
	--scale="$SCALE" \
	$AO_ARGS --volume="$VOL" \
	--http-header-fields="$AUTH" \
	--lavfi-complex="$LAVFI" \
	--osd-level=0 --osd-font="${OSD_FONT:-TsangerJinKai02}" \
	--script=/opt/player/pl-osd.lua \
	$PLAY_ARGS --loop-playlist=inf \
	--cache=yes --cache-secs=10 --demuxer-max-bytes=32MiB \
	--input-ipc-server="$SOCK"
	rc=$?
	# 0=正常退出；143=SIGTERM（桌面/pkill 停音乐）；都不该重启
	if [ "$rc" -eq 0 ] || [ "$rc" -eq 143 ]; then break; fi
	tries=$((tries+1))
	if [ "$tries" -ge 3 ]; then echo "music: mpv 连续崩溃 3 次，放弃" >&2; break; fi
	echo "music: mpv 退出码 $rc，2 秒后重启（第 $tries 次）" >&2
	sleep 2
done
exit "$rc"

#!/bin/sh
# run.sh — 桌面一键上屏（kmsdrm 全屏 2560x1440）
cd /opt/desktop || exit 1
export DESKTOP_HOME=/root
export DESKTOP_FONT_DIR=/opt/reader/assets/fonts
# 直投统一由 /opt/drm/direct-env.sh 决定（驱动 + LD_PRELOAD 补丁 + seat/runtime 目录）
. /opt/drm/direct-env.sh

# ── 会话态：桌面当 sway 的 wayland 客户端，不碰 card0 ────────────────
# 微信会话活着时 sway 握着 DRM master。这时桌面走 kmsdrm 有两条坏路：抢不到
# 就 "kmsdrm not available" 退出（Restart=always 每 5s 撞一次），或者卡在
# DRM_IOCTL 里不回来（automation socket 都没建）。两条都表现为「桌面不可用」。
# 判据用进程而不是 card0 持有者：seatd 常年挂着 card0，按持有者判必然误判。
# wayland 窗的 socket 序号每次现找（wayland-1 → wayland-0 之类会变）。
DESKTOP_WAYLAND=0
if pgrep -cf 'sway -c /opt/desktop/[w]echat.conf' >/dev/null 2>&1; then
	_wl=$(ls -t /run/user/1000/wayland-[0-9] 2>/dev/null | head -n 1)
	if [ -n "$_wl" ]; then
		DESKTOP_WAYLAND=1
		export DESKTOP_WAYLAND
		export XDG_RUNTIME_DIR=/run/user/1000
		export WAYLAND_DISPLAY=${_wl##*/}
		export SDL_VIDEODRIVER=wayland
		export SDL_VIDEO_KMSDRM_REQUIRE_DRM_MASTER=0
		# kmsflip.so 是 KMS 直投的翻页补丁，对 wayland 客户端没有意义且会干扰
		# SDL 的 wayland 后端（LD_PRELOAD 里的 ioctl 拦截照样生效）。
		case ":${LD_PRELOAD:-}:" in
		*":/opt/drm/kmsflip.so:"*)
			LD_PRELOAD=$(printf '%s' "$LD_PRELOAD" | sed 's#/opt/drm/kmsflip\.so:\?##g')
			export LD_PRELOAD ;;
		esac
		echo "[run.sh] 微信会话在跑 → 桌面以 sway 客户端待命（$WAYLAND_DISPLAY，不碰 KMS）" >&2
	else
		echo "[run.sh] 微信会话在跑但没找到 /run/user/1000/wayland-*，回退 kmsdrm" >&2
	fi
fi

# 清掉占着 DRM master 的音乐进程（mpv）。
# desktop.service 是 KillMode=process：systemd 停 unit 只杀 run.sh 这个主进程，
# 子进程（music.sh + mpv）原地留在 cgroup 里不管 —— 这是故意的，否则
# 「桌面让 master 给播放器」那条路会被 systemd 连播放器一起收掉。代价是
# 上一轮的音乐 mpv 能活过重启，继续握着 master，于是这里 SDL_Init 直接
# "kmsdrm not available"，5 秒后 Restart=always 再撞一次，无限转。
# 播放器（v4l2hevc-aarch64）在「让 master」场景下不会被这里碰到：那时桌面
# 本来就不该起（ExecStart 里 SDL 抢不到就退），真正的清理由 play.sh:do_stop
# 负责；这里只在「桌面该上屏」时把早该退出的残留收掉。
#
# 光清 mpv 不够。2026-12-04 13:00 那次「123 卡住」就是：播放器被 kill 之后
# 有一小段时间还持着 card0（退出路径在收尾），play.sh:do_stop 紧接着
# `systemctl start desktop`，新桌面 kmsdrm not available → Restart=always 5s
# 一次硬转 64 圈（六分钟），屏上一直黑着。现在按**谁持着 card0** 兜底：
# 扫 /proc/*/fd，把还挂在 /dev/dri/card0 上的进程认出来，属于「早该退出」的
# （mpv / music.sh / 播放器 / ffmpeg）就 kill -9，然后最多等 3 秒让它掉 fd；
# 认不出的只记日志不动它 —— 别把别的拿卡进程莫名其妙杀了。
# 谁握着 /dev/dri/card0（pid 列表，去重）。一次 ls -l 扫完所有 fd 的软链目标：
# 逐个 readlink 是 N 次 fork，盒上 772 个 fd 实测 **6986ms**；一次 ls 只要 71ms
# （同一台 125 实测）。这个函数在**每次起桌面**的路上（播放器退出 → 回桌面），
# 6986ms × 最多 6 轮 = 半分钟的黑屏，全白等在这里。play.sh 里同名函数 2026-12-04
# 就换成这个写法了，run.sh 是另一份拷贝，漏改。
card0_holders() {
	ls -l /proc/[0-9]*/fd/* 2>/dev/null |
	sed -n 's#^.* /proc/\([0-9][0-9]*\)/fd/[0-9][0-9]* -> /dev/dri/card0$#\1#p' |
	sort -un | grep -vx "$$"
}

drm_evict_music() {
	_killed=0
	# 先清 music.sh 这个 while 循环外壳：只 kill mpv 的话它 2 秒后就把 mpv 又拉
	# 起来，新 mpv 抢不到 master → "Failed initializing any suitable GPU context"
	# → 非 143 退出码 → 外壳判定崩溃再拉，无限循环。
	# 一条 grep 扫完全部 cmdline，别用两条 pgrep：盒上 631 个进程里
	# `pgrep -f '[m]usic\.sh'` 169ms、`pgrep -x mpv` 173ms（两次 342ms），
	# 一次 `grep -la /proc/*/cmdline` 只要 43ms。这条路上每 100ms 都是黑屏。
	# 模式里的 [m] / dr[m] 是防自匹配：grep 自己的 cmdline 里就带着这个模式串。
	_shells=
	_mpvs=
	for _cf in $(grep -la -E 'gpu-context=dr[m]|[m]usic\.sh' /proc/[0-9]*/cmdline 2>/dev/null); do
		_p=${_cf#/proc/}; _p=${_p%%/*}
		[ -n "$_p" ] && [ "$_p" != "$$" ] || continue
		if [ "$(cat "/proc/$_p/comm" 2>/dev/null)" = mpv ]; then
			# cmdline 里已确认带 gpu-context=drm（grep 匹配的就是它）
			_mpvs="$_mpvs $_p"
		elif tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q '[m]usic\.sh'; then
			_shells="$_shells $_p"
		fi
	done
	# 外壳先死再杀 mpv：反了就等着外壳 2 秒后把 mpv 再拉起来（见上面注释）
	for _pid in $_shells $_mpvs; do
		kill "$_pid" 2>/dev/null && _killed=1
	done
	if [ "$_killed" = 1 ]; then
		echo "[run.sh] 清掉残留音乐 mpv（占着 DRM master）" >&2
		# mpv 收到 SIGTERM 到真正 drop master 有间隙，和 play.sh:drm_yield 一样等一拍
		sleep 0.3
	fi

	# 兜底：还有谁抓着 card0
	_i=0
	while [ "$_i" -lt 6 ]; do
		_h=$(card0_holders)
		[ -n "$_h" ] || return 0
		_k=0
		for _p in $_h; do
			_c=$(cat "/proc/$_p/comm" 2>/dev/null)
			_s=$(awk '{print $3}' "/proc/$_p/stat" 2>/dev/null)
			case "$_c" in
			mpv|ffmpeg|v4l2hevc*|hevcplay*)
				echo "[run.sh] card0 仍被残留 $_c($_p) 持有，kill -9" >&2
				kill -9 "$_p" 2>/dev/null && _k=1 ;;
			*)
				echo "[run.sh] card0 被 $_c($_p) 持有（state=$_s，不是已知播放进程，不动它）" >&2 ;;
			esac
		done
		_i=$((_i + 1))
		# 这一轮一个都没杀成 = 剩下的都是「不该碰」的，再扫 5 遍结论一模一样，
		# 只会白睡 2.5s。用户看到的就是「播完回桌面莫名多等三秒」。
		[ "$_k" = 1 ] || return 0
		sleep 0.5
	done
	return 0
}
# wayland 客户端不碰 card0：残留 mpv 的 master 清理和 CMA 碎片整理都是
# KMS 直投的前置，会话态下跳过（这时根本没打算做 modeset）。
if [ "$DESKTOP_WAYLAND" = 1 ]; then
	echo "[run.sh] 会话态：跳过 drm_evict_music / cma-guard" >&2
else
drm_evict_music
# 起桌面之前先排 reserved CMA 的碎片：播放器退出后 CMA 常被切成 order<=4 的
# 小洞，2560x1440 scanout 要 order 11 的连续块，拿不到就 SEGV + systemd 重启
# 死循环（"播放结束回桌面卡住/黑屏"）。guard 只做 compact_memory/drop_caches。
[ -x /opt/desktop/cma-guard.sh ] && /opt/desktop/cma-guard.sh
fi
# 缩略图纹理上限（张）。256x256 RGBA ≈ 256KB/张，48 张 ≈ 12MB 硬上界
export DESKTOP_THUMB_CACHE=${DESKTOP_THUMB_CACHE:-48}
# glibc 默认每线程一个 arena，线程多就多几份 malloc 堆；小机器收到 2 能压掉
# 相当一部分匿名页，并发度对这种 IO 型程序没有影响
export MALLOC_ARENA_MAX=${MALLOC_ARENA_MAX:-2}
# 播放结束回原目录：play.sh 起播前把这条片所在目录写进 /run/desktop-start
# （它用 systemctl stop/start 停起桌面，新进程本来只会从首页虚拟根开始，
#  所以播完「退出直接回主页」）。/run 是 tmpfs，重启就清，不会永久粘住目录。
if [ -z "${DESKTOP_START}" ] && [ -r /run/desktop-start ]; then
	DESKTOP_START=$(head -n 1 /run/desktop-start)
	[ -n "$DESKTOP_START" ] && export DESKTOP_START
fi
export LUAJIT=${LUAJIT:-/usr/local/bin/luajit}
# 「更新Key」二维码里装的是 http://<本机IP>:8080/ —— IP 是 DHCP 分的，换网、
# 续租换段就变，而 assets/icons/qr.png 是预生成文件，写死了当时的地址。每次起
# 桌面按当前地址重出一遍（gen_qr.lua FFI 直调 libqrencode + zlib，528² 几毫秒），
# 失败只吞掉不阻塞桌面 —— 顶多二维码停在旧地址，扫出来打不开而已。
if [ -x "$LUAJIT" ] && [ -f tools/gen_qr.lua ]; then
	"$LUAJIT" tools/gen_qr.lua --scale 16 --margin 4 --level M >/dev/null 2>&1 || true
fi
exec "$LUAJIT" main.lua "$@"

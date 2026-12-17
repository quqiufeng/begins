#!/bin/sh
# play.sh — 一条命令把电影放上屏（X96Max / meson-vdec 硬解 + GLES3 出图）
#
# 部署位置：盒上 /opt/player/play.sh，由 tools/deploy-opt.sh 推送。
# **这是唯一源**。hevcdec/play.sh 已经收编成一个 exec 空壳（以前它是只读区里
# 的历史副本，结果 4K 的修补全打在那边：AVMODE=auto / drm_sweep / 降频按
# AVDEC 判，两盒于是跑着两份不同的 play.sh）。要改逻辑只改这份，改完
# `tools/deploy-opt.sh --host root@192.168.1.121|123` 推下去，两盒一致。
#
#   ./play.sh 片子.mkv                    # 从头放，前台，Ctrl-C 停
#   ./play.sh 片子.mkv 600                # 从第 600 秒放
#   ./play.sh 片子.mkv 600 120            # 放 2 分钟就停
#   ./play.sh -d 片子.mkv                 # 后台放，然后 ./play.sh status 看进度
#   ./play.sh pause / resume / stop / status
#
#   # NAS 上的片子：参数给 NAS 上完整的路径，认证从 .env 里取，不落地直接播
#   ./play.sh /sata11-18072858035/av/Unpai/xxx.mp4
#   ./play.sh -n /sata11-18072858035/av/Unpai/xxx.mp4    # -n 只看解析结果，不放
#   （.env 里要 WEBDAV_URL / WEBDAV_USER / WEBDAV_PASS，见 docs/playback.md）
#
# 电影就是「ffmpeg 供流 | 播放器解码上屏」一条管道，这个脚本只做四件事：
# 拼管道、管进程组、清理旧实例、把状态写进 /tmp/play.*。
#
# 为什么必须设这些变量（漏了就是黑屏而不是报错）：
#   PLAY=1     不设则根本不走渲染路径，解码结果落盘，屏幕上什么都不变
#   NOWRITE=1  老版本必须；现在 PLAY=1 默认就不落盘（显式 OUTYUV 才写），
#              保留只为向下兼容，改默认前漏设过：1080p 写盘把 23.6 拖到 18.2 fps
#   -re        ffmpeg 按片源节拍供流，管道水位可控；播放器另有自己的节拍
#   容器 → Annex-B  ffmpeg -c copy -f hevc，首包才有 start code、SPS 才读得出来
set -u

# 播放器位置：部署在 /root（重启不丢，不再靠 rcup 往 /tmp 补）。
# 老盒子/临时调试的 /tmp 副本仍然认，BIN 显式给了就以它为准。
if [ -z "${BIN:-}" ]; then
	for _b in /opt/drm/v4l2hevc-aarch64 /tmp/v4l2hevc-aarch64 \
	          "$(dirname "$0")/v4l2hevc-aarch64" /tmp/v4l2hevc; do
		[ -x "$_b" ] && { BIN=$_b; break; }
	done
	BIN=${BIN:-/opt/drm/v4l2hevc-aarch64}
fi
LOG=${LOG:-/tmp/play.log}
PIDF=${PIDF:-/tmp/play.pid}
STATE=${STATE:-/tmp/play.state}
RENDER=${RENDER:-gl}          # gl / drm / auto
SCALE=${SCALE:-fit}           # fit / fill / crop（只对 drm 平面路径生效）
AUDIO=${AUDIO:-1}             # 1=出声：ffmpeg 写 $AFIFO，播放器内建 aout 读出来喂 ALSA
FPS=${FPS:-}                  # 留空=播放器默认 24；填 0 会被 atof 读成 0 卡死节拍
LEAD=${LEAD:-}                # 留空=默认 6 帧
DITHER=${TMDITHER:-}          # 0=关有序抖动
SOCK=${SOCK:-/tmp/play.sock}  # 播放器自己的控制口（音量/静音/暂停/位置走这里）
AFIFO=${AFIFO:-/tmp/play.afifo}  # ffmpeg 写 PCM 的管道，内建 aout 从这读

# ── 解码器能力探测（多盒子通用，别写死）──────────────────────────────
# 盒子差异：121 x96max = meson-vdec（MPLANE 多平面，系统 ffmpeg 无
# v4l2request）→ 播放器自解；123 x98h = cedrus（单平面，/opt/ffmpeg-hw
# 有 v4l2request）→ ffmpeg 硬解 + RAW 上屏。平面模式不用在这里判断：播放器
# 打开设备时用 VIDIOC_QUERYCAP 的 M2M_MPLANE 位运行期自判，两盒同一个二进制。
# ffmpeg 硬解能力在这里探测，决定要不要走 RAW。
FFMPEG=${FFMPEG:-}
if [ -z "$FFMPEG" ]; then
	# /opt/ffmpeg-hw/ffmpeg 是自编 8.0：解封装/供流快过 Debian 的 5.1，
	# 4K H.264 实测 5.1 会间歇把 read 拖到 16.9ms/帧（17fps），8.0 是 1.3ms/帧
	# （23.6fps）。视频走 -c:v copy，不需 ffmpeg 硬解；有没有 v4l2request 都能用。
	# 硬解仍在下面按 v4l2request + cedrus 设备单独判定，别按文件挑。
	for _f in /opt/ffmpeg-hw/ffmpeg /usr/local/bin/ffmpeg /usr/bin/ffmpeg; do
		[ -x "$_f" ] || continue
		FFMPEG=$_f; break
	done
	[ -z "$FFMPEG" ] && FFMPEG=$(command -v ffmpeg 2>/dev/null || echo ffmpeg)
fi
export FFMPEG
# 硬解能力 = ffmpeg 支持 v4l2request + **cedrus 那个** media 设备存在。
# 这里踩过一个大坑：以前写的是 `ls /dev/media* | head -1`，盒子上插着 USB
# 摄像头时 /dev/media0 是 uvcvideo，v4l2request 去开它就报
# 「Device /dev/video0 is missing mem2mem capability」→ hwaccel 初始化失败
# → 一路静默退回软解。而 H618 的 cedrus 软解 1080p HEVC 只有 8.7fps
# （片源 24fps），表现就是「播着播着一直卡、配速锚点反复重设」。
# 硬解是 24-25fps，刚够 24fps 片源 —— 所以这个设备号必须指对。
# 认法：按 media 设备的 driver 认（media-ctl 打印的第一行 driver），
# 不认编号（拔插摄像头就会变号）；media-ctl 没有才退回编号探测。
HW_DEC=0
_find_cedrus_media() {
	for _m in /dev/media*; do
		[ -e "$_m" ] || continue
		if command -v media-ctl >/dev/null 2>&1; then
			media-ctl -d "$_m" -p 2>/dev/null |
				grep -qiE '^driver[[:space:]]+cedrus' && {
				echo "$_m"; return 0; }
		fi
	done
	for _v in /sys/class/video4linux/video*; do
		[ "$(cat "$_v/name" 2>/dev/null)" = cedrus ] || continue
		_p=$(readlink -f "$_v/device" 2>/dev/null) || continue
		for _m in /sys/class/media/*; do
			case "$(readlink -f "$_m/device" 2>/dev/null)" in
			"$_p"*) echo "/dev/$(basename "$_m")"; return 0 ;;
			esac
		done
	done
	return 1
}
if "$FFMPEG" -hide_banner -hwaccels 2>/dev/null | grep -qw v4l2request; then
	MEDIA_DEV=$(_find_cedrus_media)
	[ -n "$MEDIA_DEV" ] && HW_DEC=1
fi
MEDIA_DEV=${MEDIA_DEV:-}
export HW_DEC MEDIA_DEV
# 硬解参数只在这里拼一次：MEDIA_DEV 探不到就整串为空，绝不把空设备名
# 传下去（-hwaccel_device "" 会让 ffmpeg 直接开不了解码器）。
HW_ARGS=""
[ "$HW_DEC" = 1 ] && [ -n "$MEDIA_DEV" ] &&
	HW_ARGS="-hwaccel v4l2request -hwaccel_device $MEDIA_DEV"
export HW_ARGS
# ── 一次探测，全员共享 ────────────────────────────────────────────
# 每次 `ffmpeg -i 片源` 都是一次完整 HTTP 打开 + find_stream_info。以前
# codec/帧率/码率/音轨/时长各问一次 ffprobe，等于起播前把同一件事做五遍：
# 121 上实测单次 0.6s（系统 ffmpeg 是动态链接的，光加载 47MB 共享库就
# 0.58s；静态的 /opt/ffmpeg-hw/ffmpeg 只要 14ms），五次就是 3s 白等，
# 首帧要 8s 才出来。现在只跑一次，把 stderr 原文留在 $PTXT 里，后面
# 各函数都从这份文本 sed 出来，格式一换（-f mpegts 重试）才重跑。
PTXT_A=""; PTXT_A_OK=0	# 自动探测的 stderr
PTXT_T=""; PTXT_T_OK=0	# 带 -f mpegts 重试的 stderr
PTXT_PID=""; PTXT_TMP=""	# 预取中的探测进程
# 声卡/混音/输出设备：起播前把该出声的那张卡挑出来、音量泵到位。
# 整段 ~0.6s（audio-dev.sh node 129ms + 几次 amixer 20ms），不依赖片源
# 探测结果，所以挪到探测之前，跟后台的 ffmpeg -i 并行干。
audio_prep() {
	[ "$AUDIO" = 1 ] || return 0
		# 先确认本轮开机 USB DAC 真的放过电：LC2100 模拟级静音时软件侧全绿
		# （stream0 Running / mixer 0dB / usbmon 有字节），唯一判据是"做过真放电"。
		# 标记对得上就秒过；对不上（开机复位没跑成）就地补一次 12s 复位。
		# 加超时：复位脚本要断电 12s + 重枚举轮询，声卡真坏了会一直等，
		# 起播就被它拖成黑屏不动。宁可 40s 后放弃音频、先把画面放出来。
		if [ -x /opt/player/audio-ensure.sh ]; then
			if command -v timeout >/dev/null 2>&1; then
				timeout 40 /opt/player/audio-ensure.sh ||
					say "audio-ensure 超时/失败，跳过音频继续放画面"
			else
				/opt/player/audio-ensure.sh
			fi
		fi
		_i=0
		while [ -z "$(ls /proc/asound/card*/id 2>/dev/null)" ] && [ "$_i" -lt 15 ]; do
			[ "$_i" = 0 ] && modprobe snd_soc_meson_axg_sound_card 2>/dev/null
			_i=$((_i + 1)); sleep 0.2
		done
		[ -n "$(ls /proc/asound/card*/id 2>/dev/null)" ] || say "警告：声卡没起来，只放画面"
		# 把指定卡上「所有」音量控件推到最大、所有开关打开，而不是死认
		# 'PCM'/'Master' 这几个名字：板载 H616 codec 的控件叫 'Line Out
		# Playback Volume' / 'DAC Playback Volume' / 'Speaker Switch'，USB 小尾巴
		# 叫 'PCM Playback Volume'/'PCM Playback Switch'，耳放类还可能叫
		# 'Headphone'。名字对不上就等于没开音量，出来就是「只有音响响、耳机不响」
		# 或者干脆没声。capture 侧不动。
		_mixer_open() {
			[ -n "${1:-}" ] || return 0
			# 按控件「类型」开，不按名字猜，也不用 sset（板载 H616 codec 的
			# simple 名和 full 名不一致：scontrols 叫 'Line Out'，contents 里叫
			# 'Line Out Playback Volume'，sset 'Line Out Playback Volume' 直接
			# 报找不到 → 音量永远停在出厂 -40dB，听着就是「音响响、耳机不响」
			# 「板载口没声」）。cset 认 numid，绕开名字差异。
			# BOOLEAN→on，INTEGER→100%；capture/mic/反相/枚举路由不碰。
			amixer -c "$1" contents 2>/dev/null | awk -F"'" '
				/^numid=/ {
					if (match($0, /numid=[0-9]+/)) id = substr($0, RSTART + 6, RLENGTH - 6)
					n = (NF >= 2) ? $2 : ""
					next
				}
				/; type=/ {
					t = $0; sub(/.*type=/, "", t); sub(/,.*/, "", t)
					if (n != "" && n !~ /Capture|Boost|Mic|Reversed|Source/)
						print id "|" t
					n = ""
				}
			' | while IFS='|' read -r _id _t; do
				case "$_t" in
				BOOLEAN) amixer -c "$1" cset numid="$_id" on >/dev/null 2>&1 ;;
				INTEGER) amixer -c "$1" cset numid="$_id" 100% >/dev/null 2>&1 ;;
				esac
			done
		}
		# 挑出声的那张卡，别按 index 写死：card 号随驱动加载顺序变。
		# 2026-11-27 x98h：这次 H616 模拟 codec 拿到 card0、HDMI 拿到 card1，
		# 上次顺序反过来。所以判据既不能是卡号，也不能是「避开 HDMI」——
		# 这台盒子接的是 HDMI 屏，模拟 Line Out 上没接东西，只有 ELD 里报出
		# monitor_name 才说明 HDMI 真接通了，优先选它；没接通才退回别的卡。
		# USB 小尾巴（DAC/耳放/声卡）优先：USB 音频设备在 /proc/asound/cardN/
		# 下有个 usbid，板载 codec 和 HDMI 都没有这个文件，所以它既不会认错卡号
		# （卡号随驱动加载顺序变），也不会把 HDMI 误当成 USB。
		# 插上就默认走它；想回 HDMI 给 AUDIO_DEV=/dev/snd/pcmC<n>D0p 显式指定，
		# 或 AUDIO_PREFER_USB=0 临时关掉这一层。
		# 继承来的 AUDIO_DEV（env 里上一轮/上一条链留下的）可能已经失效：
		# USB 卡拔了再插，card 号会变（3→5），死拿着旧节点只会一路 ENODEV。
		# 存在性过不了就当没给过，下面重新扫一遍；aout 内部也有同样的兜底。
		if [ -n "${AUDIO_DEV:-}" ] && [ ! -e "$AUDIO_DEV" ]; then
			AUDIO_DEV=""; AUDIO_DEV_ID=""
		fi
		# seek/换片是整链重开：上一条链的 aout 还握着 USB DAC 的 pcm 节点。
		# audio-dev.sh 的 is_busy() 用 fuser 判「空闲」，此刻 USB = 占用中
		# → 它跳过 USB 落到 HDMI/板载 codec，新链于是「声卡在、却没声音」。
		# 123 实测（1080p，seek 3 次后）：aout 打开 /dev/snd/pcmC0D0p（板载
		# h616 codec），stream0 Status: Stop，画面对、声音没了 —— 就是用户报的
		# 「快进后无声」，跟 USB DAC 掉线无关（card2 一直在、也没报 disconnect）。
		# 老链「退出」不是几百毫秒：123 实测（1080p AVDEC，seek 300）老链释放
		# pcmC2D0p 要 ~5s（drm 交接 + ffmpeg 收尾），3s 等不到就是
		# 「still busy → 选择器退回板载」。而新链播放器要到 seek 后 ~6s 才
		# spawn，那时 USB 早就空了 —— 所以这里等满 8s 几乎不额外拖慢画面
		# （等待与后面等老链收尾的那段重叠），等不到也**继续拿 USB 节点**，
		# 绝不退回板载/HDMI：那才是「快进后无声」（见上）。
		# 这里**只探一次，不等**。曾经是 40×0.2s 的轮询等 USB 空出来，
		# 实测把 seek 拖慢 11.2s（每次 fuser 本身 ~80ms，40 轮就是十几秒）：
		# 新链的时间轴是 20ms → 11228ms「声卡/混音完」，全卡在这段空转上，
		# 而它要等的事根本不会在这段时间发生（播放器到 ~2.5s 才 open 声卡）。
		# 老链握着 pcm 也没关系：aout 用 O_NONBLOCK 打开，EBUSY 就进离线态，
		# 每 0.5s dev_reopen 重试（hevcdec/aout.c:376），自己会把声卡接回来。
		# 所以「看到 USB 节点被占」只用来决定**别退回板载**，不花时间等。
		if [ -z "${AUDIO_DEV:-}" ]; then
			for _wf in /proc/asound/card*/usbid; do
				[ -e "$_wf" ] || continue
				_wn=$(printf '%s' "$_wf" | sed 's#.*/card##; s#/usbid##')
				[ -e "/dev/snd/pcmC${_wn}D0p" ] || continue
				if fuser "/dev/snd/pcmC${_wn}D0p" >/dev/null 2>&1; then
					# 老链还没撒手（seek 重开必然如此）：仍然是这张 USB 卡，
					# 只是晚一点开 —— 交给 aout 的 dev_reopen，这里立即继续。
					AUDIO_DEV="/dev/snd/pcmC${_wn}D0p"
					AUDIO_DEV_ID="$(cat "/proc/asound/card${_wn}/id" 2>/dev/null) USB"
					_mixer_open "$_wn"
					say "USB 声卡仍被老链占用 → 仍选 $_wn 卡，aout 自己等释放"
				fi
				break
			done
		fi
		# 1) 统一的选择器（/opt/player/audio-dev.sh）：用户可以用
		#    `audio-dev.sh set HDMI` 把声音切到别的卡，也可以 list 看有哪些卡，
		#    指定哪张就哪张，没指定它自己挑（空闲 USB → 接通了的 HDMI → 板载）。
		if [ -z "${AUDIO_DEV:-}" ] && [ -x /opt/player/audio-dev.sh ]; then
			_ad=$(/opt/player/audio-dev.sh node 2>/dev/null)
			if [ -n "$_ad" ] && [ -e "$_ad" ]; then
				AUDIO_DEV=$_ad
				_cn=$(printf '%s' "$_ad" | sed 's#.*/pcmC##; s#D.*##')
				AUDIO_DEV_ID="$(cat "/proc/asound/card${_cn}/id" 2>/dev/null)"
				_mixer_open "$_cn"
			fi
		fi
		# 2) 没有选择器（老部署）时退回「第一张 USB 卡」
		if [ -z "${AUDIO_DEV:-}" ] && [ "${AUDIO_PREFER_USB:-1}" != 0 ]; then
			for _f in /proc/asound/card*/usbid; do
				[ -e "$_f" ] || continue
				_n=$(printf '%s' "$_f" | sed 's#.*/card##; s#/usbid##')
				[ -e "/dev/snd/pcmC${_n}D0p" ] || continue
				AUDIO_DEV="/dev/snd/pcmC${_n}D0p"
				AUDIO_DEV_ID="$(cat "/proc/asound/card${_n}/id" 2>/dev/null) USB $(cat "$_f" 2>/dev/null)"
				# USB 小尾巴的 UAC 硬件音量出厂是压着的（LC2100 43/63 = -20dB）：
				# 播放器软件音量拧到 200% 也才 +6dB，抵不过 -20dB，听着就是"声音小"
				# 而且声音发闷（低频被抬不起来）。起播前推到 0dB（=100%）+ 解静音。
				# 每台 USB 声卡都可能有自己的控件名，失败直接放过，别影响起播。
				_mixer_open "$_n"
				break
			done
		fi

		if [ -z "${AUDIO_DEV:-}" ]; then
			for _p in hdmi other; do
				for _f in /proc/asound/card*/id; do
					[ -e "$_f" ] || continue
					_cid=$(cat "$_f" 2>/dev/null)
					_n=$(printf '%s' "$_f" | sed 's#.*/card##; s#/id##')
					case "$_p:$_cid" in
					hdmi:HDMI*|hdmi:hdmi*) ;;
					hdmi:*) continue ;;
					other:HDMI*|other:hdmi*) continue ;;
					esac
					if [ "$_p" = hdmi ] && ! grep -q monitor_name "/proc/asound/card${_n}/eld#0" 2>/dev/null; then
						continue
					fi
					if [ -e "/dev/snd/pcmC${_n}D0p" ]; then
						AUDIO_DEV="/dev/snd/pcmC${_n}D0p"; AUDIO_DEV_ID="$_cid"
						_mixer_open "$_n"; break 2
					fi
				done
			done
		fi
		if [ -n "${AUDIO_DEV:-}" ]; then
			export AOUT_DEV="$AUDIO_DEV"
			say "音频设备 $AUDIO_DEV（${AUDIO_DEV_ID:-?} 卡）"
		fi
}

# 探测要 1.1s，而且这 1.1s 全花在 ffmpeg 进程自己身上：`ffmpeg -version`
# 也是 1127ms（213 个动态库的符号重定位），跟片源大小、probesize 都无关
# （实测加 -probesize 32k -analyzeduration 0 反而更慢）。所以别在起播路径
# 上干等它：先扔后台，前面的声卡/混音活儿（实测 0.6s）干完它也就好了。
probe_prefetch() {
	[ -n "${SRC:-}" ] || return 0
	[ -n "${PTXT_PID:-}" ] && return 0
	PTXT_TMP="${TMPDIR:-/tmp}/play.probe.$$"
	# shellcheck disable=SC2086
	( "$FFMPEG" -hide_banner -nostdin ${HTTP_OPT:-} \
		-i "$SRC" >"$PTXT_TMP" 2>&1 </dev/null ) &
	PTXT_PID=$!
}
probe_settle() {	# 父 shell 里收掉预取的探测：子 shell 里 wait 不了自己兄弟
	[ -n "${PTXT_PID:-}" ] || return 0
	wait "$PTXT_PID" 2>/dev/null
	PTXT_A=$(cat "$PTXT_TMP" 2>/dev/null)
	PTXT_A_OK=1
	rm -f "$PTXT_TMP" 2>/dev/null
	PTXT_PID=""
}
probe_text() {	# probe_text [额外输入格式]；回显整段 stderr（同格式只跑一次）
	case "${1:-}" in
	"")
		if [ "$PTXT_A_OK" = 0 ]; then
			PTXT_A_OK=1
			if [ -n "${PTXT_PID:-}" ]; then
				# 正常路径上 probe_settle 已经在父 shell 里收过尸了，这里
				# 只是兜底（别在这儿 wait：probe_text 几乎总被 $( ) 包着，
				# 子 shell 等不了父 shell 的作业，而父 shell 不回收的话
				# 子进程是僵尸，kill -0 永远为真 → 死循环）。
				PTXT_A=$(cat "$PTXT_TMP" 2>/dev/null)
			else
				# shellcheck disable=SC2086
				PTXT_A=$("$FFMPEG" -hide_banner -nostdin ${HTTP_OPT:-} \
					-i "${SRC:-}" 2>&1 </dev/null)
			fi
		fi
		printf '%s\n' "$PTXT_A" ;;
	*)
		if [ "$PTXT_T_OK" = 0 ]; then
			PTXT_T_OK=1
			# shellcheck disable=SC2086
			PTXT_T=$("$FFMPEG" -hide_banner -nostdin $1 ${HTTP_OPT:-} \
				-i "${SRC:-}" 2>&1 </dev/null)
		fi
		printf '%s\n' "$PTXT_T" ;;
	esac
}
# ALSA 缓冲（帧数）：太大拖遥控反应，太小 4K+HDR 调色那几帧就把音频线程饿出
# xrun（默认 8192/2048 = 170/42ms，实测一片下来几十次）。16k/4k≈340/85ms 稳得多。
AUDIO_BUF=${AUDIO_BUF:-16384}
AUDIO_PERIOD=${AUDIO_PERIOD:-4096}
# 软件音量(aout 线性增益 0..200，100=单位增益)。取值顺序：
#   显式 AUDIO_VOL（外部指定的第一次起播）> 上次调过的值 > 30。
# 为什么要"上次调过的值"：seek 只能整链重开（新进程 + 新 aout），用户刚用
# 遥控调好的音量只活在旧进程的 aout.g_vol 里，不落盘就一快进弹回 30 ——
# 表现就是"快进后音量恢复初始值"。pctl 每次改音量写 $PLAY_VOL_FILE。
VOLF=${PLAY_VOL_FILE:-/tmp/play.vol}
if [ -z "${AUDIO_VOL:-}" ] || [ -n "${AUDIO_VOL_SEEDED:-}" ]; then
	# 只取第一行的数字（文件里就是 "55\n"）。别用 sed 's/[^0-9].*//'：
	# 整行都是数字时替换不命中，配合 -n 的 p 就什么都不打印，永远读到空值。
	_sv=$(head -n 1 "$VOLF" 2>/dev/null | tr -cd '0-9')
	case "${_sv:-}" in
	''|*[!0-9]*) ;;
	*) [ "$_sv" -ge 0 ] && [ "$_sv" -le 200 ] && AUDIO_VOL=$_sv ;;
	esac
fi
AUDIO_VOL=${AUDIO_VOL:-30}
export AUDIO_VOL_SEEDED=1

# 增益：这块板的 ALSA 主音量写不了（TDMOUT_B Lane 已是 100%，SPDIF 那路
# 0% 是给别的输出路径的），声音大小只能在 PCM 上做。实测片源峰值只剩
# -6.5..-18dBFS、对白 mean -28..-40dB，电视得开到 60 才够响 —— 相当于
# 白白空着 10~20dB 的动态余量。这里统一补 AGAIN dB，再用 alimiter 卡住
# 过冲（只压最响的几个峰，不做整体归一化，不会像 loudnorm 那样吃 CPU）。
AGAIN=${AGAIN:-12}            # dB，0=不补；太大就削波变糊
DRC=${DRC:-0}                 # 0=关掉 AC3/TrueHD 的 dialnorm/DRC（会额外压低音量）
DEBUG=0
DRYRUN=0                      # -n：只解析片源/打印命令，不播

enc() { printf '%s' "$1" | base64 -w0 2>/dev/null || printf '%s' "$1" | base64 | tr -d '\n'; }
dec() { printf '%s' "$1" | base64 -d 2>/dev/null; }

# ── NAS 片源（.env）──────────────────────────────────────────
# 片源不必先下载、也不必手拼 URL：参数给 NAS 上的完整路径就够，
# 脚本按 .env 里的 WEBDAV_URL / WEBDAV_USER / WEBDAV_PASS 自己拼出带认证的
# http 源。认证只能内嵌在 URL 里 —— ffmpeg 的 http 协议没有 user/password
# 选项，盒子上也没有 curl 可用（tvplay.sh 用的是同一个写法）。
_SDIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
ENVF=${PLAY_ENV:-}          # 显式指定 .env 时优先（PLAY_ENV=/path/.env play.sh ...）

# 输出模式：默认 preferred = 连接器 EDID 里的首选模式（121 上是
# 3840x2160@60）。以前钉死 1920x1080 是因为 auto（跟随屏幕当前模式）会
# 拿到 sun4i-hdmi 不认的 user-defined 2560x1440@60，atomic commit 拿
# -ERANGE 直接黑屏 —— 但那个坑只在「当前模式」这条路上，preferred 拿的是
# EDID 模式表第一项，驱动必然认（它来自模式表本身）。钉死 1080p 的代价是
# 桌面明明是 4K，一放电影就掉 1080p。
# 要别的用 VOUT_MODE=1920x1080 / 1280x720 / max / auto 覆盖。
VOUT_MODE=${VOUT_MODE:-preferred}
export VOUT_MODE

env_find() {                # .env 查找顺序：指定的 → cwd 向上 → 脚本目录向上 → ~/.env
	[ -n "$ENVF" ] && return 0
	_d=$(pwd)
	while :; do
		[ -r "$_d/.env" ] && { ENVF=$_d/.env; return 0; }
		[ "$_d" = / ] && break
		_d=$(dirname "$_d")
	done
	_d=${_SDIR:-.}
	while :; do
		[ -r "$_d/.env" ] && { ENVF=$_d/.env; return 0; }
		[ "$_d" = / ] && break
		_d=$(dirname "$_d")
	done
	for _d in "$HOME/.config/lite/.env" "$HOME/.env"; do
		[ -r "$_d" ] && { ENVF=$_d; return 0; }
	done
	return 1
}

# 只认 KEY=VALUE 单行：值可以带 '...' "..."，也可以裸写后用 # 注释。
# 不 source 整个 .env —— 那是给 mpv/tvplay 用的杂物清单，里面有裸空格值，
# 一把 . 进来就会把 set -u 的 play.sh 打崩。
env_get() {	# env_get <KEY>
	[ -n "$ENVF" ] || return 0
	_v=$(sed -n "s/^[[:space:]]*$1=//p" "$ENVF" 2>/dev/null | tail -n 1)
	case "$_v" in
	\'*) _v=${_v#\'}; _v=${_v%%\'*} ;;
	\"*) _v=${_v#\"}; _v=${_v%%\"*} ;;
	*)   _v=${_v%%#*}; _v=$(printf '%s' "$_v" | sed 's/[[:space:]]*$//') ;;
	esac
	printf '%s' "$_v"
}

nas_setup() {	# 环境变量优先，其次 .env；缺 WEBDAV_URL 就返回 1
	[ -n "${NAS_READY:-}" ] && return 0
	env_find
	NAS_URL=${WEBDAV_URL:-$(env_get WEBDAV_URL)}
	NAS_USER=${WEBDAV_USER:-$(env_get WEBDAV_USER)}
	NAS_PASS=${WEBDAV_PASS:-$(env_get WEBDAV_PASS)}
	NAS_ROOT=${WEBDAV_MOVIES:-$(env_get WEBDAV_MOVIES)}
	NAS_READY=1
	[ -n "$NAS_URL" ] || return 1
	return 0
}

# 逐字节百分号编码：保留 unreserved 和 / 和 %，中文/空格/@ 都转 %XX。
# % 保留是故意的 —— NAS 的 WebDAV href 本来就是 %E5%B0%8F... 这种已编码形式，
# 再转一遍就成了 %25E5（404）。裸路径里真带 % 的片子名极罕见，认了。
url_enc() {
	printf '%s' "$1" | od -An -tu1 -v | tr -s ' \n' '  ' |
		awk '{ for (i = 1; i <= NF; i++) {
			c = $i + 0
			if ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) ||
			    c == 45 || c == 46 || c == 95 || c == 126 || c == 47 || c == 37) printf "%c", c
			else printf "%%%02X", c } }'
}

# <host:port>/<path> → http://user:pass@host:port/<enc(path)>
dav_url() {
	_hp=$1
	_hp=${_hp#http://}; _hp=${_hp#https://}
	_h=${_hp%%/*}
	case "$_hp" in */*) _p=/${_hp#*/} ;; *) _p= ;; esac
	printf 'http://%s:%s@%s%s' "$NAS_USER" "$NAS_PASS" "$_h" "$(url_enc "$_p")"
}

# 片源解析：本地文件 > 显式 URL > NAS 完整路径。
# 判据是「文件在本地存不存在」—— 盒子上不可能有 /sata11-... 这个目录，
# 所以这种绝对路径必然是 NAS 上的。
resolve_src() {
	case "$SRC" in
	http://*|https://*|rtsp://*|rtmp://*|udp://*|tcp://*|ftp://*) return 0 ;;
	dav://*)	# dav://host:port/path 直接给完整地址（认证仍然从 .env 来）
		nas_setup || return 0
		SRC=$(dav_url "${SRC#dav://}")
		SRC_REMOTE=1
		return 0
		;;
	esac
	[ -f "$SRC" ] && return 0	# 本地文件优先
	nas_setup || return 0		# 没配 NAS：原样留给后面报「片源不存在」
	case "$SRC" in
	nas:*) _p=${NAS_ROOT}${SRC#nas:} ;;	# nas:/av/x.mp4 = 相对 WEBDAV_MOVIES
	/*)    _p=$SRC ;;
	*)     return 0 ;;
	esac
	SRC=$(dav_url "${NAS_URL#http://}$_p")
	SRC_REMOTE=1
	return 0
}

# ── 整段下载到本地 ───────────────────────────────────────────
# 百兆口跑不动的高码率片源（4K remux 之类）只能先落地：边播边拉时等数据
# 的时间比播的时间还多。落盘在 DL_DIR（默认 /tmp/play-dl），断点续传，
# 文件名取 URL 最后一段；已经下完的直接复用，同一部片重播不再拉一遍。
# %XX → 字节。dash 的 printf '%b' 不认 \xHH（POSIX 只保证 \0NNN），所以
# 每个 %XX 先算成十进制再转三位八进制。名字里混着中文时一个汉字三个字节，
# 逐字节拼回去就是原 UTF-8。
url_decode() {
	_in=$1; _out=
	while [ -n "$_in" ]; do
		_c=${_in%"${_in#?}"}; _in=${_in#?}
		if [ "$_c" = '%' ]; then
			_h=${_in%"${_in#??}"}; _in=${_in#??}
			case "$_h" in
			[0-9A-Fa-f][0-9A-Fa-f]) _out=$_out$(printf "\\$(printf '%03o' $((0x$_h)))") ;;
			*) _out=$_out%$_h ;;
			esac
		else
			_out=$_out$_c
		fi
	done
	printf '%s' "$_out"
}

# 落盘位置默认 /var/tmp（在 eMMC 上，14G 盘还剩 7G 左右）：/tmp 是 2G 的
# tmpfs，一部 4K remux 十几 G，写进去先撑爆内存 —— 起播前就会 OOM/Killed。
DL_DIR=${DL_DIR:-/var/tmp/play-dl}
dl_fetch() {
	case "$1" in
	http://*|https://*) ;;
	*) printf '%s' "$1"; return 0 ;;	# 本地文件不用下
	esac
	_dn=${1%%\?*}
	_dn=${_dn##*/}
	[ -n "$_dn" ] || _dn=download.mkv
	# WebDAV 给的是百分号编码的名字（%E7%A1%85%E8%B0%B7S01E01.mkv）：落盘前
	# 解回中文，不然 /tmp/play-dl 里全是 %E7 这种东西，人认不出是哪一集。
	case "$_dn" in
	*%*) _dn=$(url_decode "$_dn") ;;
	esac
	_dp=$DL_DIR/$_dn
	if [ -s "$_dp" ]; then
		say "本地已有：$_dp（$(du -h "$_dp" 2>/dev/null | cut -f1)），直接播"
		printf '%s' "$_dp"
		return 0
	fi
	[ "${DRYRUN:-0}" = 1 ] && { say "（-n 只解析：应当下载到 $_dp）"; printf '%s' "$1"; return 0; }
	mkdir -p "$DL_DIR" || return 1
	# 先看片子多大、盘还剩多少：eMMC 只有 14G（已用 50%），15G 的 4K remux
	# 下到一半 ENOSPC 比不开始更糟。问不到大小（服务器不给 Content-Length）
	# 就跳过这道，反正 curl 失败会自己报。
	_want=$(curl -fsIL --max-time 20 "$1" 2>/dev/null | tr -d '\r' |
		sed -n 's/^[Cc]ontent-[Ll]ength: *\([0-9][0-9]*\).*/\1/p' | tail -n 1)
	case "$_want" in ''|*[!0-9]*) _want=0 ;; esac
	if [ "$_want" -gt 0 ]; then
		_avail=$(( $(df -Pk "$DL_DIR" | awk 'NR==2{print $4}') * 1024 ))
		_hpart=0
		[ -f "$_dp.part" ] && _hpart=$(stat -c %s "$_dp.part" 2>/dev/null || echo 0)
		if [ $((_want - _hpart)) -gt "$_avail" ]; then
			say "$(basename "$_dp") 要 $((_want / 1073741824))G，$DL_DIR 只剩 $((_avail / 1073741824))G —— 放不下"
			say "先腾地方（rm -rf $DL_DIR/*），或者换个盘：DL_DIR=/挂在别处 play.sh -D …"
			return 1
		fi
		say "大小 $(awk -v b="$_want" 'BEGIN{printf "%.1f", b/1073741824}')G，盘上可用 $(awk -v b="$_avail" 'BEGIN{printf "%.1f", b/1073741824}')G"
	fi
	# 先写 .part，下完再改名：中断留下的半截文件绝不能当成「已下好」去播，
	# 否则片子放到一半就"播完"了，比报错还难查。有 .part 就是续传。
	say "下载到本地：$_dp（下完自动播；中断了再跑同一条命令会续传）"
	if command -v curl >/dev/null 2>&1; then
		curl -fL -C - --progress-bar -o "$_dp.part" "$1" </dev/null >&2 || {
			say "下载中断（网络断了？）：已下 $(du -h "$_dp.part" 2>/dev/null | cut -f1)，再跑一次续传"
			return 1
		}
	else
		die "本机没有 curl，没法下载"
	fi
	mv -f "$_dp.part" "$_dp" || return 1
	printf '%s' "$_dp"
}

# ── 网络带宽预检 ─────────────────────────────────────────────
# eth0 是 100baseT（ethtool Supported 里没有 1000baseT），实测 NAS 单流
# 11.7 MB/s ≈ 93 Mbps。边播边拉要求片源码率明显低于链路：超了就是每几
# 秒停一次等数据 —— 屏幕上表现成「卡顿」，日志里也不报错，很难猜。所以
# 起播前先问一句总码率，超了就直说「先下载到本地」。
# 安全线取链路标称的 75%（100Mb 口 → 75 Mbps），给协议头和字幕抽取留余量。
net_cap_mbps() {
	for _n in eth0 end0 wlan0; do
		[ -r "/sys/class/net/$_n/speed" ] || continue
		_s=$(cat "/sys/class/net/$_n/speed" 2>/dev/null)
		case "$_s" in ''|*[!0-9]*|0) continue ;; esac
		printf '%s' "$_s"
		return 0
	done
	printf '100'
}

usage() {
	cat <<EOF
用法：play.sh [选项] <片源> [起播秒] [时长秒]
      play.sh {pause|resume|stop|status|log}
      play.sh key <动作>      # 遥控器入口（动作表见 `play.sh keys`）
      play.sh keys            # 列遥控键位表（键码/动作，来自播放器 rcmap.h）

片源可以是 mkv/mp4/ts（走 ffmpeg 解封装）或裸流 .265/.h265/.hevc（直接喂）。
也可以给 NAS 上完整的路径（/sata11-.../av/xxx.mp4，或 nas:/av/xxx.mp4），
认证从 .env 的 WEBDAV_URL/WEBDAV_USER/WEBDAV_PASS 取，不落地直接播。

选项：
  -r gl|drm|auto  上屏后端（默认 $RENDER）
  -s fit|fill|crop  缩放模式（默认 $SCALE，仅 drm）
  -f <帧率>       强制节拍帧率（默认读片源/24）
  -a 0|1          是否出声（默认 $AUDIO；ffmpeg 灌 PCM 到 $AFIFO，播放器内建 aout 出声）
  -B <路径>       播放器二进制（默认 $BIN）
  -d              后台放，立即返回（配 status/pause/stop 用）
  -D              先整段下载到本地（$DL_DIR）再播 —— 高码率片源走百兆口必卡时用
  -v              前台同时 tail 日志
  -n              只把片源解析成最终 URL/命令打出来，不播（查 .env 对不对）
  -h              本帮助
EOF
}

# die 前把桌面放回来：起播流程里已经提前踹了 systemctl stop（见 drm_yield_kick），
# 后面任何一处 die（码率闸门、参数非法、探测失败）不还原就是「报个错，屏幕永久黑」。
die() { echo "play.sh: $*" >&2; drm_restore >/dev/null 2>&1; exit 1; }
say() { echo "play.sh: $*"; }

# 起播各阶段计时。"打开视频要 2s 多"这种抱怨，光看日志一句句是看不出谁慢的：
# 2026-12-04 那 2s 里 985ms 是逐个 cat /proc/*/comm、3.7s 是逐个 readlink
# /proc/*/fd/*（都已经改成一次 ls/grep）。留个 PLAY_TIMING=1 的开关，下次
# 再有人说慢，直接在日志里看是谁：`PLAY_TIMING=1 play.sh 片源 2>&1 | grep 用时`。
# 不给开关时不输出，正常日志一行不多。
PLAY_T0=$(date +%s%N 2>/dev/null)
mark() {
	[ "${PLAY_TIMING:-0}" = 1 ] || return 0
	_now=$(date +%s%N 2>/dev/null)
	[ -n "$_now" ] && [ -n "$PLAY_T0" ] || return 0
	say "用时 $(( (_now - PLAY_T0) / 1000000 ))ms  ← $*"
}

# ── 记住「这部片所在的目录」──────────────────────────────────
# 桌面是 play.sh 用 systemctl stop/start 停起的新进程，它只会从 DESKTOP_START
# （默认首页虚拟根）开始 —— 播完回来就「退出直接回主页」。所以起播前把目录
# 写进 /run/desktop-start，/opt/desktop/run.sh 读它当起始目录。
# 格式与 desktop 的虚拟路径一致：本地路径原样，NAS 用 dav:/<远端路径>。
note_start_dir() {
	_p=${1:-}
	_d=
	case "$_p" in
	dav://*)
		_r=${_p#dav://}	# host:port/远端/路径
		_r=${_r#*/}	# 远端/路径
		_d=${_r%/*}
		[ "$_d" = "$_r" ] && _d=
		[ -n "$_d" ] || return 0
		printf 'dav:/%s\n' "$_d" > /run/desktop-start 2>/dev/null || return 0
		;;
	/*)
		_d=${_p%/*}
		_d=${_d:-/}
		# NAS 远端路径（/sata11-... 这种）在盒子上没有本地目录：桌面拿它当本地
		# 目录会 opendir failed（屏上报「无法读取目录」）。按 NAS 根前缀认回来，
		# 写成 desktop 的虚拟路径 dav:/<远端>。
		if [ ! -d "$_d" ] && nas_setup 2>/dev/null; then
			case "$_d" in
			"${NAS_ROOT}"|"${NAS_ROOT}"/*) _d="dav:$_d" ;;
			esac
		fi
		printf '%s\n' "$_d" > /run/desktop-start 2>/dev/null || return 0
		;;
	*)
		return 0
		;;
	esac
	chmod 644 /run/desktop-start 2>/dev/null
	say "退出后桌面回到：$(cat /run/desktop-start 2>/dev/null)"
	return 0
}
# 调用留痕：seek 是整链重开，出问题时要能看清「谁、带什么参数、起了几次」
[ -n "${PLAY_TRACE:-}" ] && echo "$(date +%T.%N | cut -c1-12) pid=$$ ppid=$PPID args=$*" >>"$PLAY_TRACE"

# ── fbcon 让位 ───────────────────────────────────────────────
# seek/fwd 不是原地跳，而是整条链重开：旧进程退出 → DRM master 释放 →
# 内核的 fbdev 客户端立刻把 mesondrmfb 里的 tty1 文本重新推上主 plane，
# 屏幕上就是「命令行界面」一闪；按住快进连发时反复闪。
# 实测（dri/0/state + fbcon 绑/解绑对照）：解绑 fbcon 后，master 释放时
# 没人来抢屏，主 plane 继续引用最后那个 fb → 间隙里画面「冻结在上一帧」，
# 连发 5 次只有 1 帧 10ms 的空档，一帧不黑、不掉文本。
# 代价：解绑期间 HDMI/串口上没有内核 console（日志照样进 $LOG），
#       所以停止/退出必须 rebind，否则崩了就没命令行可看。
vtcon_bind() {
	for _b in /sys/class/vtconsole/vtcon*/bind; do
		[ -e "$_b" ] || continue
		case "$(cat "${_b%/*}/name" 2>/dev/null)" in
		*frame*|*[Ff]bcon*) printf '%s' "$_b"; return 0 ;;
		esac
	done
	return 1
}

fbcon_hold() {
	# 桌面（打开阅读器/播放器的那个进程）已经接管 fbcon 时，不要再插手：
	# 它会在 resume 之后自己 rebind，我们抢先 rebind 就又闪一次。
	[ -e /tmp/desktop-fbcon.owner ] && return 0
	_b=$(vtcon_bind) || return 0
	[ "$(cat "$_b" 2>/dev/null)" = 0 ] && return 0
	[ -w "$_b" ] || { say "提示：$_b 不可写，seek 间隙可能闪回命令行"; return 0; }
	echo 0 > "$_b" 2>/dev/null && say "fbcon 已解绑（seek 间隙不再闪回命令行）"
	return 0
}

fbcon_watch_stop() {
	_wd=/tmp/play.fbcon.wd
	_wpid=$(cat "$_wd" 2>/dev/null)
	[ -n "$_wpid" ] && kill "$_wpid" 2>/dev/null
	rm -f "$_wd" /tmp/play.fbcon.owner
	return 0
}

fbcon_release() {
	fbcon_watch_stop
	# 桌面替我们挡着（它打开阅读器/播放器时 hold 的）：由它收尾。
	[ -e /tmp/desktop-fbcon.owner ] && { say "fbcon 由桌面接管（不在退出时 rebind）"; return 0; }
	# 默认也不 rebind：bind 回去会把 CRTC 拽回 fbcon 自己的 1080p，
	# 下一帧播放器/桌面再摆回 4K，HDMI 退锁两次 → 电视弹「信号信息」黄条。
	# 命令行要得回来：echo 1 > /sys/class/vtconsole/vtcon1/bind 或 FBCON_REBIND=1。
	[ "${FBCON_REBIND:-0}" = 1 ] || return 0
	_b=$(vtcon_bind) || return 0
	[ "$(cat "$_b" 2>/dev/null)" = 1 ] && return 0
	echo 1 > "$_b" 2>/dev/null && say "fbcon 已重新绑定（命令行恢复）"
	return 0
}

# 看门狗：播放器崩了/被 kill -9 时没人执行 stop，命令行会一直黑着。
#
# 盯的是「这次的播放会话」（play.sh 自己的 pid），不是播放器进程。
# seek/fwd 是整条链重开，播放器会消失好一阵（NAS 上缓冲时能到好几秒），
# 盯播放器就会误判成崩溃 → 把 fbcon 绑回来 → 一次 modeset → HDMI 重新
# 锁存 → 电视弹一次「当前信号信息」黄条。旧版 8s 阈值就是这么抖出黄条的。
# 会话还活着就说明它迟早自己收尾（正常退出走 fbcon_release），不用管；
# 会话真没了（kill -9/崩溃）且连播 3s 没有任何播放器，才 rebind。
#
# owner 文件负责交接：新会话起播时改写 owner 并起自己的看门狗，
# 老看门狗每秒核对一次，发现 owner 不是自己就安静退出 —— 绝不在
# 新会话已经上屏之后再手贱 rebind 一次。
fbcon_watch() {
	# 桌面接管期间不起看门狗：它自己会在 resume 之后就 rebind
	[ -e /tmp/desktop-fbcon.owner ] && return 0
	_b=$(vtcon_bind) || return 0
	[ -w "$_b" ] || return 0
	_wd=/tmp/play.fbcon.wd
	_own=/tmp/play.fbcon.owner
	_self=$$
	fbcon_watch_stop	# 上一会话的看门狗交给这一会话
	printf '%s\n' "$_self" > "$_own"
	setsid sh -c '
self='"$_self"'; bind='"$_b"'; own='"$_own"'
n=0
while :; do
	sleep 1
	[ "$(cat "$own" 2>/dev/null)" = "$self" ] || exit 0
	if kill -0 "$self" 2>/dev/null; then n=0; continue; fi
	if pgrep -x v4l2hevc-aarch6 >/dev/null 2>&1 || \
	   pgrep -x v4l2hevc >/dev/null 2>&1 || \
	   pgrep -x mpv >/dev/null 2>&1; then n=0; continue; fi
	n=$((n + 1))
	[ "$n" -ge 3 ] && { echo 1 > "$bind"; rm -f "$own"; exit 0; }
done' </dev/null >/dev/null 2>&1 &
	echo $! > "$_wd"
	return 0
}

# ── 让出 DRM master ──────────────────────────────────────────
# 桌面（desktop.service，SDL_VIDEODRIVER=kmsdrm）活着时握着 DRM master，
# 播放器的 atomic 提交一律 -EBUSY：日志只一句「拿不到 DRM master」，
# 屏幕一帧不上，ffmpeg 把管道写满然后 Broken pipe 收工（2026-11-24 实测）。
# 桌面是被 play.sh 的调用者点「播放」叫起来的，必须先停它再起播放器；
# desktop.service 是 KillMode=process，停主进程不会连带杀掉这条播放管道。
DRM_YIELD_STAMP=/tmp/play.desktop.stopped
DRM_YIELD_KICK=0
# 提前踹一脚：`systemctl stop desktop` 本身要 0.5~1.4s（systemd 发 TERM 后
# 要等 SDL 那条真退干净，实测 121 上 1.4s、123 上 0.55s）。以前这一步卡在
# spawn 之前干等，占掉起播总耗时的一大半。现在探测/字幕/音量那些活一开始
# 就先踹，到真要上屏时只等它退完 —— 起播快 0.5~1.4s，代价只是把「停桌面」
# 挪到这条命令一进来，参数错/码率闸门这些 die 路径由 die() 负责还原。
drm_yield_kick() {
	command -v systemctl >/dev/null 2>&1 || return 0
	systemctl is-active --quiet desktop 2>/dev/null || return 0
	systemctl stop --no-block desktop 2>/dev/null || return 0
	DRM_YIELD_KICK=1
	say "桌面暂停中（先踹一脚，跟探测并行）"
	return 0
}
drm_yield() {
	command -v systemctl >/dev/null 2>&1 || return 0
	if [ "$DRM_YIELD_KICK" != 1 ]; then
		systemctl is-active --quiet desktop 2>/dev/null || return 0
		if systemctl stop desktop 2>/dev/null; then
			: > "$DRM_YIELD_STAMP"
			say "桌面已暂停：DRM master 让给播放器（播完自动回来）"
			sleep 0.3       # 等它真正 drop master，不然还是 -EBUSY
		fi
		return 0
	fi
	# 踹过：等它退干净（最多 5s，退不掉就再同步停一次兜底）
	_i=0
	while [ "$_i" -lt 100 ]; do
		systemctl is-active --quiet desktop 2>/dev/null || break
		_i=$((_i + 1)); sleep 0.05
	done
	if systemctl is-active --quiet desktop 2>/dev/null; then
		systemctl stop desktop 2>/dev/null
		sleep 0.3
	fi
	: > "$DRM_YIELD_STAMP"
	say "桌面已暂停：DRM master 让给播放器（播完自动回来）"
	sleep 0.15      # drop master 到下一次 open 之间留一点缝
	return 0
}

drm_restore() {
	# 已被更新的链取代：戳是它立的、桌面也归它拉，这里连戳都不能删
	# （删了它到自己收尾时 `[ -e $STAMP ]` 不成立 → 桌面永远回不来 = 黑屏）。
	if have_successor; then
		say "drm_restore: 链 $$ 已被更新的链接管，不拉桌面"
		return 0
	fi
	[ -e "$DRM_YIELD_STAMP" ] || return 0
	say "drm_restore: 链 $$ 正在拉桌面（stamp 在、无后继）"
	rm -f "$DRM_YIELD_STAMP"
	# 播放器还活着（典型：seek 整链重开的空窗，老链收尾、新链已起播）
	# 就别把桌面拉回来：桌面一起来就抢 DRM master，新播放器此后每帧 EACCES，
	# 屏上冻在最后一帧，用户看到的就是「快进一下就死了」。
	# 进程名被内核截到 15 字符；[a] 防 pgrep 匹配到自己。
	if pgrep -f 'v4l2hevc-[a]arch6' >/dev/null 2>&1; then
		return 0
	fi
	command -v systemctl >/dev/null 2>&1 || return 0
	systemctl is-active --quiet desktop 2>/dev/null && return 0
	# CMA 碎片：播放器的 dma_heap 缓冲释放后 CMA 只剩小洞，桌面 2560x1440
	# scanout（order 11 连续块）拿不到 → CREATE_DUMB ENOMEM → SEGV 重启死循环。
	# 起之前先 compact 一次（幂等，几毫秒）。
	[ -x /opt/desktop/cma-guard.sh ] && /opt/desktop/cma-guard.sh
	# 模式还原：起播时 VOUT_FOLLOW 为 plane 1:1 把屏切到了片源尺寸（1080p），
	# 退出时屏上还是那个值。桌面 SDL 只沿用 CRTC 现值、自己不设模式，所以
	# 不还原就等于「播完 1080p 片，桌面也变 1080p」（字号跟着放大 1.5×）。
	# 此刻播放器已退、master 空着，正是能改的时候；实现在直投层
	# /opt/drm/direct-env.sh:drm_mode_baseline，这里复用它，不另写一份。
	[ -r /opt/drm/direct-env.sh ] && ( . /opt/drm/direct-env.sh ) >/dev/null 2>&1
	# 起来要**验**，不能 systemctl start 返 0 就当成了：Type=simple，进程一起
	# 来 systemctl 就返回，真失败在 1 秒后（kmsdrm not available）。播放器退出
	# 收尾时可能还短暂持着 card0，那时新桌面抢不到 master，靠 Restart=always
	# 5s 一次硬转 —— 实测转过 64 圈（六分钟黑屏）。这里最多试 3 次，中间让
	# /opt/desktop/run.sh 的 card0 兜底再清一遍，起不来就不再放手。
	# 判据换成「desktop.log 里新出现一行 启动 dir=」：那是 main.lua 末尾统一
	# 打的（窗建好、目录扫完、字号算完），比 is-active 准得多 —— Type=simple
	# 下 systemctl start 一返回进程就是 active，而它 0.2s 后才可能 kmsdrm 失败。
	# 原来的 `sleep 1.5` 是纯死等：run.sh 现在自己 0.7s 跑完，桌面实测
	# 1.0~1.1s 就打这一行，白等 400ms 以上。
	_dlog=$(printf '%s' "${DESKTOP_LOG:-/tmp/desktop.log}")
	_i=0
	while [ "$_i" -lt 3 ]; do
		_i=$((_i + 1))
		_sz=$(stat -c %s "$_dlog" 2>/dev/null || echo 0)
		systemctl start desktop 2>/dev/null
		_t0=$(date +%s%N)
		_ok=0
		_j=0
		while [ "$_j" -lt 40 ]; do     # 最多 4s，100ms 一粒
			_j=$((_j + 1))
			sleep 0.1
			# 进程自己退了（kmsdrm not available）就别等满：立刻进重试，
			# 原来那 1.5s 是死等，白等 1s 才知道它已经死了。
			systemctl is-active --quiet desktop 2>/dev/null || break
			_nz=$(stat -c %s "$_dlog" 2>/dev/null || echo 0)
			[ "${_nz:-0}" -gt "${_sz:-0}" ] || continue
			tail -n 4 "$_dlog" 2>/dev/null | grep -q '启动 dir=' && { _ok=1; break; }
		done
		# 兜底判据：日志写不出来（/tmp 满之类）时，稳定 active 也算起来了
		[ "$_ok" = 0 ] && [ "$_j" -ge 12 ] \
			&& systemctl is-active --quiet desktop 2>/dev/null && _ok=1
		if [ "$_ok" = 1 ]; then
			say "桌面已恢复（第 ${_i} 次起来，$(( ($(date +%s%N) - _t0) / 1000000 ))ms 上屏）"
			return 0
		fi
		say "桌面第 ${_i} 次没起来（DRM 可能还被占），清一遍再试"
		kill_players
		kill_ffmpeg
		sleep 0.5
	done
	say "桌面连续 3 次没起来，看 journalctl -u desktop"
	return 0
}

# ── 进程组操作 ───────────────────────────────────────────────
# 整条管道（ffmpeg + 播放器）用 setsid 起成独立进程组，
# 暂停/停止对「组」发信号：只停播放器会让 ffmpeg 继续灌满管道。
load_state() {
	[ -f "$STATE" ] || return 1
	# shellcheck disable=SC1090
	. "$STATE" 2>/dev/null || return 1
	return 0
}

alive() { [ -n "${1:-}" ] && [ -r "/proc/$1/stat" ] 2>/dev/null; }

# 等一个进程真的消失，最多 $2 毫秒（50ms 一粒）。返回 0=已经没了，1=还活着。
# 原来是 `pctl quit; sleep 0.4; TERM; sleep 0.3; KILL` 三段死等 700ms：
# 播放器收到 quit 实测 100ms 内就退了，剩下 600ms 纯白等，而这段全在
# 「按返回 → 桌面回来」的关键路径上（用户报的"返回后要等好久"）。
# 用轮询代替死等：死得快就早走，死不掉照样按原节奏 TERM/KILL，行为不变。
wait_gone() {
	_ms=${2:-400}
	_n=$((_ms / 50))
	[ "$_n" -gt 0 ] || _n=1
	_i=0
	while [ "$_i" -lt "$_n" ]; do
		alive "$1" || return 0
		_i=$((_i + 1))
		sleep 0.05
	done
	alive "$1" && return 1
	return 0
}

group_sig() {   # group_sig <SIG> <pgid>
	_sig=$1; _pg=$2
	[ -n "$_pg" ] || return 0
	_pg=${_pg#-}
	kill -s "$_sig" -- "-$_pg" 2>/dev/null
}

stopped() {     # 进程组是否被 SIGSTOP 冻住：看组长的 State 字段
	_st=$(sed 's/.*) \(.\) .*/\1/' "/proc/$1/stat" 2>/dev/null)
	[ "$_st" = "T" ]
}

# ── 世代边界（连按快进必须靠它，否则链与链互杀）────────────────
# 每次 seek 重开都是 `setsid sh "$0" -d ...` 起**一条新链**，而旧链还在收尾
# （它要放 DRM、等桌面回来，几百毫秒到几秒）。于是新旧两条链是并行的。
# 旧链原来用「按名字全局收」的兜底清理：
#     kill_players()      → 扫 comm 收掉**任何**活着的 v4l2hevc
#     pkill -f s16le      → 收掉**任何**音频 ffmpeg
# 新链刚起的播放器/音频 ffmpeg 正好在这时落地 → 被旧链一刀砍死。
# 实测（2026-12-14，1080p 连按 3 次 seek）：第 3 次整条链消失、/tmp/play.sock
# 没了、日志只剩一行 "Killed"，之后控制口全打不通；同一刀也砍掉音频 ffmpeg，
# 所以还伴随「快进后没声音」（aout 干等 fifo 到 EOF）。
# 判据：本链所有子进程都带 PLAY_GEN=$$（exec 继承）；比自己早起来的是
# 前任/野进程（崩溃遗留，该收）；比自己晚起来、又带**别人的** PLAY_GEN 的
# 是更新的链 —— 一律不碰。
PLAY_GEN=$$
export PLAY_GEN

pid_starttime() {   # /proc/PID/stat 第 22 字段（去掉 "pid (comm) " 后是第 20 个）
	awk '{ sub(/^.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null
}

self_starttime() { pid_starttime $$; }

# 该不该收这个 pid：**本链的**（environ 带 PLAY_GEN=$$），或**早于本链的**
# 野进程（崩溃遗留）。更新的那条链一律放过 —— 它就是不能被杀的那一个。
should_kill() {
	if tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null | grep -qxF "PLAY_GEN=$$"; then
		return 0
	fi
	_st=$(pid_starttime "$1"); _gen=$(self_starttime)
	if [ -n "$_st" ] && [ -n "$_gen" ] && [ "$_st" -lt "$_gen" ] 2>/dev/null; then
		return 0
	fi
	return 1
}

# 按 comm 收进程。**别改成 pgrep -f 'v4l2hevc'**：-f 匹配整条 argv，谁的
# 命令行里带了这几个字（`grep v4l2hevc`、ssh 远端 sh -c 整串）都会被算成
# 播放器 —— 实测把跑测试的 shell 一起杀了，ssh 直接 255 断连。
kill_players() {
	for _c in $(grep -l -x -E 'v4l2hevc.*|hevcplay.*' /proc/[0-9]*/comm 2>/dev/null); do
		_p=${_c#/proc/}; _p=${_p%%/*}
		[ "$_p" = "$$" ] && continue
		should_kill "$_p" && kill -9 "$_p" 2>/dev/null
	done
	return 0
}

# ffmpeg 只能用 -f：comm 一律叫 "ffmpeg"，分不出视频那条和音频那条。
# 这条正则不会踩到自己（shell 的 argv 里没有 "ffmpeg ... -f s16le" 这种形状）。
kill_ffmpeg() {
	for _p in $(pgrep -f 'ffmpeg .*-f (hevc|h264|s16le)' 2>/dev/null); do
		[ "$_p" = "$$" ] && continue
		should_kill "$_p" && kill -9 "$_p" 2>/dev/null
	done
	return 0
}

# 有没有**比我新**的链活着。每次 seek 重开都是 `setsid sh $0 -d ...` 起一条
# 新链，于是老链的播放器会被新链的 cleanup_old 收掉 → 老链 `while alive $VPID`
# 跳出 → 走自己的 do_stop。那个 do_stop 删的 /tmp/play.sock、/tmp/play.state
# 和拉的桌面，**已经全是新链的了**：socket 一删，后续 `-c seek` 全部
# 「连不上 /tmp/play.sock」；桌面一拉，新播放器每帧 EACCES。
# 所以老链必须先问一句「我还是最新的吗」，不是就只收自己人，全局资源一个不碰。
have_successor() {
	_me=$(self_starttime)
	[ -n "$_me" ] || return 1
	# 判据不能用 comm：脚本是 `sh /opt/player/play.sh` 起的，comm 一律是 "sh"，
	# 照 comm 找 play.sh 永远找不到（第一版就是这么写废的，守卫等于死代码）。
	# 改看 argv[1] 是不是本脚本：cmdline 是 NUL 分隔，grep -a 当一整行匹配即可。
	for _c in $(grep -l -a 'play\.sh' /proc/[0-9]*/cmdline 2>/dev/null); do
		_p=${_c#/proc/}; _p=${_p%%/*}
		[ "$_p" = "$$" ] && continue
		_a1=$(tr '\0' '\n' < "/proc/$_p/cmdline" 2>/dev/null | sed -n 2p)
		case "$_a1" in *play.sh) ;; *) continue ;; esac
		_st=$(pid_starttime "$_p")
		[ -n "$_st" ] && [ "$_st" -gt "$_me" ] 2>/dev/null && return 0
	done
	return 1
}

# 谁握着 /dev/dri/card0（pid 列表，去重）。一次 ls -l 扫完所有 fd 的软链目标：
# 815 个 fd 逐个 readlink 要 3.7s，一次 ls 只要 60ms（同一台 123 实测）。
card0_holders() {
	ls -l /proc/[0-9]*/fd/* 2>/dev/null |
	sed -n 's#^.* /proc/\([0-9][0-9]*\)/fd/[0-9][0-9]* -> /dev/dri/card0$#\1#p' |
	sort -un
}
# 输出连接器的 sysfs 目录（唯一来源，别再写死 card0-HDMI-A-1）。
# 为什么不写死：x98h 上 H616 的模拟 codec 会先占 card0、HDMI 落到 card1
# （见本文件前面的 realcard 探测），换盒子/换口名以后写死的路径静默失效 ——
# SCREEN_W/H 读成 0，后面「切到 1920x1080 走 1:1」整段就跳过，表现为
# 「分辨率没跟着片源走 / 整屏 GL 卡顿」而日志里不报错。
# 选法：先第一个 connected 且有模式表的 HDMI-A-*，再退任何 connected 有模式表的。
drm_conn() {
	# 1) 先挑 connected 的 HDMI-A-*；2) 再退「只要有非空模式表」。
	# 为什么不能把 connected 当门：123 这台 HDMI-A-1 有画有模式表，
	# status 仍报 disconnected（DDC/HPD 假死），照 connected 过滤会得到
	# 空路径 → SCREEN_W/H=0 →「切到 1920x1080 走 1:1」整段静默跳过。
	# 模式表非空用 grep -q . 判：sysfs 的 st_size 恒为 4096，-s 永远为真。
	for _dc in /sys/class/drm/card*-HDMI-A-*; do
		[ "$(cat "$_dc/status" 2>/dev/null)" = connected ] || continue
		grep -q . "$_dc/modes" 2>/dev/null && { printf '%s' "$_dc"; return 0; }
	done
	for _dc in /sys/class/drm/card*-HDMI-A-*; do
		grep -q . "$_dc/modes" 2>/dev/null && { printf '%s' "$_dc"; return 0; }
	done
	for _dc in /sys/class/drm/card*-*; do
		grep -q . "$_dc/modes" 2>/dev/null && { printf '%s' "$_dc"; return 0; }
	done
	return 1
}
# 扫 /proc/*/fd 找**真的握着 /dev/dri/card0** 的进程，认识的（桌面/播放器/
# 浏览器 KMS 壳）收掉，不认识的只报一声不动。kill_players 只看 comm，管不到
# 「main.lua 挂了但还握着 master」「weston/cage 残留」这类 —— 那个状态就是
# 一帧不上屏、日志里一个错都没有。DRM_SWEEP=0 可关。
drm_sweep() {
	[ "${DRM_SWEEP:-1}" = 0 ] && return 0
	_mine=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')
	_killed=""
	for _p in $(card0_holders); do
		[ "$_p" = "$$" ] && continue
		_c=$(tr -d '\000' < "/proc/$_p/cmdline" 2>/dev/null | tr '\000' ' ')
		_pg=$(ps -o pgid= -p "$_p" 2>/dev/null | tr -d ' ')
		[ -n "$_mine" ] && [ "$_pg" = "$_mine" ] && continue   # 自己这条管道
		case "$_c" in
		*main.lua*|*desktop*|*luajit*|*v4l2hevc*|*mpv*|*SDL*|*weston*|*cage*|*Xorg*)
			say "回收占着 card0 的野进程 $_p（${_c% }）"
			kill -TERM "$_p" 2>/dev/null
			_killed="$_killed $_p"
			;;
		*)
			say "注意：$_p（${_c% }）握着 card0，不是认识的桌面/播放器，不动"
			;;
		esac
	done
	# 一个没杀就别睡：绝大多数起播是这种情况，不该为它等 0.6s
	[ -n "$_killed" ] || return 0
	_i=0
	while [ "$_i" -lt 20 ]; do
		_alive=""
		for _p in $_killed; do
			kill -0 "$_p" 2>/dev/null && _alive="$_alive $_p"
		done
		[ -n "$_alive" ] || return 0
		_i=$((_i + 1)); sleep 0.05
	done
	for _p in $_killed; do
		kill -0 "$_p" 2>/dev/null || continue
		say "  还在，kill -KILL $_p"
		kill -KILL "$_p" 2>/dev/null
	done
	return 0
}

# 字幕抽后台那条 ffmpeg 的进程号。它必须跟着播放器一起死：按 http 顺序流
# 拉整片（4K 一集 5G+）会吃满百兆口，残留一条就够把正在播的那条拖卡。
SUBPIDF=/tmp/play.sub.pid
subkill() {
	if [ -s "$SUBPIDF" ]; then
		_p=$(tr -cd '0-9' < "$SUBPIDF")
		if [ -n "$_p" ]; then
			pkill -9 -P "$_p" 2>/dev/null
			kill -9 "$_p" 2>/dev/null
		fi
		rm -f "$SUBPIDF"
	fi
}

cleanup_old() {
	# 必须放在子 shell 里：load_state 是 . 号引入，会把调用者的 SRC/SS/DUR
	# 覆盖成旧 state 的值 —— 那样 seek 重开永远从"上次的起播秒"开始，
	# 屏幕上却已经打印了"跳到 xxxs"（实测快进 1061→1071，实际重开在 900）。
	_old=$( ( load_state && printf '%s %s' "${VPID:-}" "${APID:-}" ) )
	_ovp=${_old%% *}; _oap=${_old##* }
	if [ -n "$_old" ]; then
		group_sig TERM "$_ovp"; group_sig TERM "$_oap"
		sleep 0.2
		group_sig KILL "$_ovp"; group_sig KILL "$_oap"
		rm -f "$STATE"
	fi
	# 兜底：脚本外起的残留（老版本二进制名 / 老脚本起的裸管道）
	# 别用 pkill -x：comm 只有 15 字节，`printf %.15s v4l2hevc-aarch64` 得到
	# "v4l2hevc-aarch"（真实 comm 是 "v4l2hevc-aarch6"），一条都匹配不上 ——
	# 旧实例于是继续抢 DRM master（新起的黑屏）也继续往 fifo 里灌 PCM。
	kill_players
	mark "清场：杀旧实例完"
	drm_sweep           # systemd 管不到的野进程照样握着 card0，不清就是一帧不上屏
	mark "清场：card0 野进程扫完"
	# 三条并成一条：pkill -f 每跑一次都要自己走一遍全部 /proc/*/cmdline，
	# 实测 48ms/次，三条就是 145ms。ERE 一次扫完。
	kill_ffmpeg
	# 音频那条独立 ffmpeg（-vn -f s16le）：它是 setsid 起来的一级孤儿，
	# 不跟着播放器组走。漏了它，下次起播就有两路 PCM 抢同一个 fifo ——
	# 听感就是「快进之后声音一顿一顿」（码流按 FIFO 页交错，等于混音）。
	# 并进上面那条 ERE 一次扫完（见上）。
	# 上次异常退出会把 fifo 留在原地，ffmpeg 见到就 "File already exists" 收工
	# 只删本链的 + 主人已经死了的。原来 `rm -f $AFIFO.[0-9]*` 会把**更新的
	# 那条链**刚建好的 fifo 一起删掉 —— 对方 ffmpeg 于是写不进去，aout 空转，
	# 听感同样是「快进后没声音」。
	for _f in "$AFIFO" "$AFIFO".[0-9]*; do
		[ -p "$_f" ] || continue
		_owner=${_f##*.}
		[ "$_f" = "$AFIFO" ] || [ "$_owner" = "$$" ] && { rm -f "$_f"; continue; }
		case "$_owner" in ''|*[!0-9]*) rm -f "$_f" ;; esac
		[ -d "/proc/$_owner" ] || rm -f "$_f"
	done
	# 老链路把声音交给游离的 mpv/mpvctl：不清掉就是两路抢同一个 PCM
	pkill -9 -x mpv 2>/dev/null
	mark "清场：ffmpeg/mpv/fifo 清完"
	rm -f "$SOCK"
	# 只查一次：drm_sweep 已经为它杀的那几个等过了；剩下的是不认识的
	# （桌面/别人的进程），再等也不放，纯粹白花时间 —— 这里一次 ls（160ms）
	# 拿到名单就够，不留无条件 sleep（老版本睡的 0.15s 每次起播都白付）。
	_h=$(card0_holders)
	[ -n "$_h" ] && { mark "清场：card0 仍有 $_h"; sleep 0.05; }
	return 0
}

# ── 播放 ─────────────────────────────────────────────────────
do_play() {
	SRC=$1
	SRC_REMOTE=0
	resolve_src		# NAS 完整路径 → 带认证的 http 源（本地文件/显式 URL 原样）
	case "$SRC" in
	http://*|https://*|rtsp://*) ;;
	*) [ -f "$SRC" ] || [ -r "$SRC" ] || die "片源不存在：$SRC$(
		case "$SRC_REMOTE" in 1) echo "（NAS 地址已解析，检查 .env 的 WEBDAV_*）" ;; esac)" ;;
	esac
	[ -x "$BIN" ] || die "找不到播放器：$BIN（scp 到盒子上，或用 -B 指定）"

	# ── 4K 片源：只在没有硬解的老机器上才退而求其次换片源 ─────────────
	# 实测（黄石 2160p 10bit，本地文件，网络不参与）：cedrus 这条路径
	# 3840x2160 只有 7.4fps，1080p 是 33fps、像素量正好差 3 倍 —— 卡在
	# 解码吞吐上。解码在缩放之前，所以「把输出分辨率降下来」一点忙都帮
	# 不上（GL/DPU 那边本来就是小事）。真能变流畅的只有换低分辨率片源。
	# NAS 上不少剧同时存了 2160p 和 1080p/SDR 两套，起播前到同目录找一遍
	# 同名（去掉 2160p/编码这些标记后一致）的 1080p/720p，命中就播它。
	# PLAY_4K=keep 强制原片，PLAY_4K=ask 只提示不替换。
	#
	# 但这段是 cedrus「hwdownload 回 CPU」时代的兜底，早就过期了：现在 4K
	# 走播放器进程内 v4l2request 零拷贝上屏（AVDEC），123 实测 23.5fps、
	# 121 24.4fps，片源 23.976 —— 满帧。留着「命中 1080p 就静默换片」等于
	# 把能放的 4K 强行降成 1080p，表现就是「123 没有 4K」。所以默认
	# PLAY_4K=auto = **有硬解就原片直出**，只给真的只剩 CPU 软解的机器换：
	#   PLAY_4K=sd   强制找低分辨率版本（省带宽/软解机）
	#   PLAY_4K=auto 有 V4L2 M2M 硬解就原片，没有才换（默认）
	#   PLAY_4K=keep 永远原片，连软解机也不换
	vdec_probe() {
		case "${VDEC_HW:-}" in 0|1) return 0 ;; esac
		VDEC_HW=0
		for _v in /sys/class/video4linux/video*; do
			case "$(cat "$_v/name" 2>/dev/null)" in
			cedrus | meson-video-decoder | meson-vdec* | rkvdec* | hantro*)
				VDEC_HW=1
				break
				;;
			esac
		done
		export VDEC_HW
	}
	_norm_name() {
		printf '%s' "$1" | tr 'A-Z' 'a-z' | sed \
			-e 's/\.\(2160p\|1080p\|1080i\|720p\|576p\|480p\)\././g' \
			-e 's/\.\(x265\|x264\|h\.265\|h\.264\|hevc\|avc\|10bit\|8bit\)//g' \
			-e 's/\b\(4k\|uhd\|hdr\)\b//g' \
			-e 's/\.\(bluray\|blu-ray\|web-dl\|webrip\|web\|nf\|amzn\|dsnp\|ddp5\.1\|ddp5\|ddp\|truehd\|atmos\|aac\|7\.1\|5\.1\|2\.0\)//g' \
			-e 's/\.\.*/./g'
	}
	switch_4k_to_sd() {
		case "$SRC" in
		*2160p*|*2160P*|*4K*|*4k*|*UHD*|*Uhd*) ;;
		*) return 0 ;;
		esac
		# 有硬解就原片直出，不去翻同目录的 1080p（PLAY_4K=sd 除外）
		if [ "${PLAY_4K:-auto}" != sd ]; then
			vdec_probe
			[ "$VDEC_HW" = 1 ] && return 0
		fi
		_sdir=; _sbase=
		case "$SRC" in
		http://*|https://*)
			_hurl=${SRC%/*}; _sbase=${SRC##*/}
			case "$_hurl" in http://*|https://*) [ "$_hurl" != "$SRC" ] && _sdir=$_hurl ;; esac
			[ -n "$_sdir" ] || return 0
			_list=$(curl -s -m 8 ${NAS_USER:+-u "$NAS_USER:$NAS_PASS"} \
				-X PROPFIND -H 'Depth: 1' "$_sdir/" 2>/dev/null) || _list=
			;;
		*)
			_sdir=$(dirname "$SRC"); _sbase=$(basename "$SRC")
			_list=$(ls -1 "$_sdir" 2>/dev/null) || _list=
			;;
		esac
		[ -n "$_list" ] || return 0
		_sd=$(url_decode "$_sbase")
		_want=$(_norm_name "$_sd")
		_hit=
		case "$SRC" in
		http://*|https://*)
			for _h in $(printf '%s' "$_list" | grep -oE 'href>[^<]+' | sed 's/^href>//'); do
				_h=${_h%/}; _h=${_h##*/}
				_h=$(url_decode "$_h")
				case "$_h" in *1080p*|*1080P*|*720p*|*720P*|*1080i*) ;; *) continue ;; esac
				case "$_h" in *2160p*|*2160P*|*4K*|*4k*) continue ;; esac
				[ "$(_norm_name "$_h")" = "$_want" ] || continue
				_hit=$_h
				break
			done
			[ -n "$_hit" ] && SRC="$_hurl/$(url_enc "$_hit")"
			;;
		*)
			for _h in $_list; do
				case "$_h" in *1080p*|*1080P*|*720p*|*720P*|*1080i*) ;; *) continue ;; esac
				case "$_h" in *2160p*|*2160P*|*4K*|*4k*) continue ;; esac
				[ "$(_norm_name "$_h")" = "$_want" ] || continue
				_hit=$_h
				break
			done
			[ -n "$_hit" ] && SRC="$_sdir/$_hit"
			;;
		esac
		[ -n "$_hit" ] || return 0
		if [ "${PLAY_4K:-auto}" = ask ]; then
			say "提示：同目录有低分辨率版本，可直接播它：$_hit"
			return 0
		fi
		say "这台没有 V4L2 硬解，4K 只能软解跟不上，改播同目录的低分辨率版本：$_hit"
		PLAY_OSD="${PLAY_OSD:+$PLAY_OSD  ·  }已换 1080p"
		export PLAY_OSD
		return 0
	}
	if [ "${PLAY_4K:-auto}" != keep ]; then
		switch_4k_to_sd
	fi

	# -D：先整段落盘，后面的探测/字幕抽取/播放全都读本地文件
	if [ "${DOWNLOAD:-0}" = 1 ]; then
		SRC=$(dl_fetch "$SRC") || die "下载中断：$SRC"
		SRC_REMOTE=0
	fi

	case "$SS" in ''|*[!0-9.]*) die "起播秒不是数字：$SS" ;; esac
	case "$DUR" in ''|*[!0-9.]*) die "时长不是数字：$DUR" ;; esac
	case "$SS" in *.*.*) die "起播秒格式不对：$SS" ;; esac

	case "$SRC" in
	*.265|*.h265|*.hevc|*.bin) NAKED=1 ;;
	*.h264|*.264|*.avc)        NAKED=1 ;;
	*) NAKED=0 ;;
	esac

	# NAS 上读片：网络抖一下不该整条链卡死（默认 rw_timeout 是无限等）。
	# -reconnect* 只对 http 输入有意义，本地文件加上也无害。
	# -multiple_requests 1：默认每次 Range 请求（moov 在尾的 mp4 要「读头→跳尾读 moov→跳回 mdat」）都重新做 TCP+认证握手；长连接省掉这些往返，跟 avdec.c 里 avdec_open 加的同一个选项。
	# 提到探测之前：下面每多探一次就多一次 http 请求，都得带超时。
	HTTP_OPT=""
	case "$SRC" in
	http://*|https://*)
		HTTP_OPT="-rw_timeout 15000000 -multiple_requests 1 -reconnect 1 -reconnect_streamed 1 -reconnect_on_network_error 1 -reconnect_delay_max 4"
		;;
	esac

	# 探测/字幕/音量这些活干之前先踹桌面：stop desktop 那 0.5~1.4s 就
	# 藏在这里面了（-n 只验片源，不碰屏也不停桌面）。
	mark "参数/片源解析完"
	[ "${DRYRUN:-0}" = 1 ] || drm_yield_kick
	# 探测扔后台（ffmpeg 光启动就 1.1s），中间这段原地干声卡/混音：
	# 两件事谁也不等谁，串着干就是白等 0.6s。
	probe_prefetch
	audio_prep
	mark "声卡/混音完（探测在后台跑着）"
	probe_settle
	mark "探测回来（ffmpeg -i 已收）"

	# 探测一次视频流（codec + 宽高）。$1 是额外输入格式（-f mpegts）。
	# 空输出 = 没有任何 demuxer 认领这个片源。
	vline_of() {	# 第一条 Video: 行
		probe_text "${1:-}" | grep -m1 'Stream #.*: Video:'
	}
	# 兜底：ffprobe 直读 width/height，不落临时文件、不吃 $TMPDIR。
	# 为什么需要：probe_prefetch 把 `ffmpeg -i` 的 stderr 重定向到
	# $TMPDIR/play.probe.$$，/tmp 满了（或 tmpfs 不够）时那个文件写不全，
	# vline_of 拿到的是一行残缺文本 → sed 抠不出宽高 → VW/VH 空 →
	# 下面 VOUT_FOLLOW 整段被跳过 → 屏不切到片源尺寸 → 落到 DPU 的
	# 1.33x 非整数缩放（1920→2560），就是「分辨率不对/花屏/画面晃动」。
	# 实测（2026-12-08，125）：/tmp 剩 0 字节时同一部 1080p 片 100% 花屏，
	# 清出 1.2G 后立刻恢复 1:1 干净画面。所以宽高不能只靠临时文件那条路。
	probe_wh_direct() {
		command -v ffprobe >/dev/null 2>&1 || return 0
		command -v timeout >/dev/null 2>&1 || return 0
		_wh2=$(timeout 20 ffprobe -v error -select_streams v:0 \
			-show_entries stream=width,height -of csv=p=0:s=x \
			"${SRC:-}" 2>/dev/null </dev/null | head -n 1)
		case "$_wh2" in
		''|*[!0-9x]*) return 0 ;;
		x*|*x) ;;
		*) return 0 ;;
		esac
		printf '%s\n' "$_wh2"
	}
	probe_video() {
		_l=$(vline_of "${1:-}")
		[ -n "$_l" ] || return 0
		_c=$(printf '%s\n' "$_l" | sed -n 's/.*Video: \([A-Za-z0-9_]*\).*/\1/p')
		[ -n "$_c" ] || return 0
		_wh=$(printf '%s\n' "$_l" |
			sed -n 's/.*, \([0-9]\{2,\}\)x\([0-9]\{2,\}\).*/\1 \2/p')
		if [ -z "$_wh" ]; then
			# 文本行写残了（/tmp 满）就换 ffprobe 直读
			_wh_d=$(probe_wh_direct | tr 'x' ' ')
			[ -n "$_wh_d" ] && _wh=$_wh_d
		fi
		if [ -n "$_wh" ]; then
			printf '%s,%s\n' "$_c" "$(echo $_wh | tr ' ' ',')"
		else
			printf '%s\n' "$_c"
		fi
	}

	# 总码率（bps）。探不到（裸流/直播流没有 Duration）就是空串。
	# ffmpeg -i 的表头就是 "Duration: …, bitrate: 4842 kb/s"，不必再问一遍。
	probe_bitrate() {
		_b=$(probe_text "${IN_FMT:-}" |
			sed -n 's/.*Duration: .*bitrate: *\([0-9]\+\) kb\/s.*/\1/p' |
			head -n 1)
		case "$_b" in ''|*[!0-9]*) return 1 ;; esac
		echo $((_b * 1000))
	}

	# 编码：驱动侧两种都能硬解（meson-vdec 的 sm1/g12 表里 HEVC 和 H.264
	# 都在，固件 g12a_h264.bin 也在盒子上），但**裸流格式必须对得上**：
	# `-f hevc` 喂 H.264 会让 ffmpeg 直接 "Could not write header"，管道
	# 空着就是黑屏 + FAIL stream 空。所以先问一句，再定 -f。
	# H.264 的宽高解析不了 HEVC 那套 SPS，得由这里传给播放器。
	VC=""; VW=""; VH=""; IN_FMT=""
	if [ "$NAKED" = 0 ]; then
		_pv=$(probe_video "")
		# 空 = 自动探测失败。NAS 上有一批 .mkv 其实是 MPEG-TS：自动探测先按
		# 扩展名试 matroska（EBML 解析失败），mpegts 探测又要求文件头就是
		# 0x47 同步字节 —— 有的片子开头带十几字节脏数据，两条路一起挂，
		# ffmpeg 直接 "Invalid data found when processing input" 退出，
		# 管道空转就是黑屏。强给 -f mpegts 后同步字节一扫描就对齐（实测
		# 348/348 命中），所以这里补一次带 -f mpegts 的探测。
		if [ -z "$_pv" ]; then
			_pv=$(probe_video "-f mpegts")
			case "$_pv" in
			h264,*|hevc,*)
				IN_FMT="-f mpegts"
				say "封装：MPEG-TS（扩展名不可信，自动探测失败后强探命中）" ;;
			*) _pv="" ;;
			esac
		fi
		VC=${_pv%%,*}
		_wh=${_pv#*,}
		VW=${_wh%%,*}; VH=${_wh##*,}
		case "$VC" in h264|hevc) ;; *) VC="" ;; esac
		case "$VW$VH" in ''|*[!0-9]*) VW=""; VH="" ;; esac
		# 探测彻底失败：以前是静默黑屏，现在至少说清楚
		if [ -z "$VC" ]; then
			say "警告：片源封装探测失败，按原样交给 ffmpeg（可能黑屏）"
		fi
	fi
	[ -z "$VC" ] && case "$SRC" in *.h264|*.264|*.avc) VC=h264 ;; esac
	[ -z "$VC" ] && VC=hevc
	VF=hevc; VWH=""
	[ "$VC" = h264 ] && { VF=h264; [ -n "$VW" ] && VWH="$VW $VH"; }
	say "编码：$VC（ffmpeg -f $VF）${VWH:+ ${VW}x$VH}${IN_FMT:+  输入 $IN_FMT}"
	# 帧率：播放器配速的分子是"帧号/帧率"，默认 24 是给电影留的。片源
	# 30/25/50fps 时不告诉它就慢 25%～翻倍：24fps 的假设下第 30 帧该在
	# 1.25 s 出现，实际内容里它在 1.0 s —— 画面每秒欠 5 帧，两分钟就差
	# 十秒，听感就是"音频没同步画面"。所以片源自己报多少就是多少，
	# 调用方（桌面/遥控器）不用猜，显式给了 FPS 就以它为准。
	if [ -z "$FPS" ] && [ "$NAKED" = 0 ]; then
		_rf=$(vline_of "${IN_FMT:-}" |
			sed -n 's/.*, \([0-9.]*\) fps.*/\1/p' | head -n 1)
		case "$_rf" in
		*/1) _rf=${_rf%/1} ;;
		*/*) _rf=$(awk -v r="$_rf" 'BEGIN{split(r,a,"/"); if (a[2] > 0) printf "%.3f", a[1]/a[2]}') ;;
		esac
		case "$_rf" in ''|*[!0-9.]*|0|0.000) _rf="" ;; esac
		if [ -n "$_rf" ]; then
			FPS=$_rf
			say "帧率：${FPS}fps（片源报的，配速用）"
		fi
	fi
	# ── 带宽闸门：码率超过链路就别边播边拉 ──────────────────────────
	# 这一条是为了把「卡顿」翻译成人话。同样的片子：1080p 3Mbps 顺，4K
	# remux 15~80Mbps 就每几秒停一次 —— 播放器不报错，只是等数据，屏幕
	# 上看就是顿。与其让人对着画面猜，不如起播前直接说「先下载」。
	if [ "$NAKED" = 0 ]; then
		case "$SRC" in
		http://*|https://*)
			if [ "${FORCE_PLAY:-0}" = 1 ]; then
				say "码率闸门：FORCE_PLAY=1，跳过检查直接边播边拉"
			else
				_br=$(probe_bitrate)
				case "$_br" in
				''|*[!0-9]*) say "码率：探不到（没有时长信息），按能播处理" ;;
				*)
					# NET_LIMIT_MBPS 可覆盖（换千兆口 / 走无线时手动调，也方便测闸门）
					_lim=${NET_LIMIT_MBPS:-$(( $(net_cap_mbps) * 75 / 100 ))}	# Mbps 安全线
					_mb=$(( (_br + 500000) / 1000000 ))	# 四舍五入到 Mbps
					if [ "$_mb" -gt "$_lim" ]; then
						say "码率 ${_mb}Mbps 超过本机链路安全线 ${_lim}Mbps（$(net_cap_mbps)Mb 网口）"
						say "边播边拉会一直等数据 —— 屏幕上就是卡顿。先整段下载到本地再播："
						say "    $0 -D '${ORIG_SRC:-$SRC}'"
						say "  （下完自动播本地文件；确定要硬撑一遍：FORCE_PLAY=1 $0 …）"
						die "码率过高，拒绝边播边拉"
					fi
					say "码率 ${_mb}Mbps / 链路安全线 ${_lim}Mbps：可以直接边播边拉"
					;;
				esac
			fi
			;;
		esac
	fi

	# ── 外挂字幕：视频同目录的同名 .ass/.ssa/.srt/.vtt 优先 ──────────────
	# 为什么先看同目录：容器里的文本字幕轨要整片解封装才抽得出来（NAS 百兆
	# 口要跑几分钟，还跟主解码抢带宽）；同目录丢一份 sidecar 只下几十 KB，
	# 时间轴和容器轨完全一致，改样式也不用重抽。PLAY_SIDE=0 回到旧行为。
	_side_norm() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }
	# 在一个目录里找和片名匹配的字幕 sidecar，命中就打印**文件名**（已解码）。
	# $1=目录（http URL 或本地路径） $2=片名
	_side_scan() {
		_sd=$1; _sb=$2
		case "$_sd" in
		http://*|https://*)
			_ls=$(curl -s -m 8 ${NAS_USER:+-u "$NAS_USER:$NAS_PASS"} \
				-X PROPFIND -H 'Depth: 1' "$_sd/" 2>/dev/null) || _ls=
			_ls=$(printf '%s\n' "$_ls" | grep -oE 'href>[^<]+' | sed 's/^href>//')
			;;
		*) _ls=$(ls -1 "$_sd" 2>/dev/null) || _ls= ;;
		esac
		[ -n "$_ls" ] || return 0
		_sbn=$(_side_norm "$(url_decode "$_sb")")
		_sbn=${_sbn%.*}
		_rank=-1; _h2=
		for _h in $_ls; do
			_h=${_h%/}; _h=${_h##*/}
			# 先按扩展名筛，再解码 —— 顺序反过来就是每个文件一次 $( )，
			# 也就是一次 fork：/tmp 里 339 个文件实测吃掉 0.5s，而里面
			# 一个字幕都没有。扩展名是纯 ASCII，编码过的名字也照样能认。
			case "$_h" in
			*.ass|*.ASS|*.ssa|*.SSA|*.srt|*.SRT|*.vtt|*.VTT) ;;
			*) continue ;;
			esac
			case "$_h" in *%*) _h=$(url_decode "$_h") ;; esac
			_hb=$(_side_norm "${_h%.*}"); _he=${_h##*.}
			case "$_hb" in
			"$_sbn"|"$_sbn".*) ;;
			*) continue ;;
			esac
			_s=0
			case "$_he" in ass|ASS|ssa|SSA) _s=$((_s + 4)) ;; esac
			case "$_hb" in *zh*|*chs*|*chi*|*cn*|*中*|*简*) _s=$((_s + 3)) ;; esac
			if [ "$_s" -gt "$_rank" ]; then _rank=$_s; _h2=$_h; fi
		done
		[ -n "$_h2" ] && printf '%s' "$_h2"
		return 0
	}
	pick_side_sub() {
		case "$SRC" in
		http://*|https://*) _sdir=${SRC%/*}; _sbase=${SRC##*/} ;;
		*) _sdir=$(dirname "$SRC"); _sbase=$(basename "$SRC") ;;
		esac
		# 同目录优先；没有再往上找两级（整季/整剧的字幕包常丢在上一级）。
		# 命中就整份下载下来 —— 比从容器轨里抽整片快得多，时间轴还一致。
		_up=${_sdir%/*}
		_up2=${_up%/*}
		_hit=; _sdl=
		for _try in "$_sdir" "$_up" "$_up2"; do
			[ -n "$_try" ] || continue
			_hit=$(_side_scan "$_try" "$_sbase")
			if [ -n "$_hit" ]; then _sdl=$_try; break; fi
		done
		[ -n "$_hit" ] || return 0
		_so=/tmp/play.sub.ass
		rm -f "$_so"
		case "$_sdl" in
		http://*|https://*)
			curl -s -m 60 ${NAS_USER:+-u "$NAS_USER:$NAS_PASS"} -o "$_so" \
				"$_sdl/$(url_enc "$_hit")" ;;
		*) cp -f "$_sdl/$_hit" "$_so" ;;
		esac
		if [ ! -s "$_so" ]; then
			rm -f "$_so"
			say "提示：$_sdl 下的 $_hit 拉不下来，退回容器字幕轨"
			return 0
		fi
		case "$_hit" in
		*.srt|*.SRT|*.vtt|*.VTT)
			_conv=/tmp/play.sub.a.ass
			rm -f "$_conv"
			ffmpeg -y -v error -i "$_so" -c:s ass -f ass "$_conv" >/dev/null 2>&1 ||
				/usr/bin/ffmpeg -y -v error -i "$_so" -c:s ass -f ass "$_conv" >/dev/null 2>&1 ||
				true
			[ -s "$_conv" ] && mv -f "$_conv" "$_so"
			;;
		esac
		SUB=$_so
		if [ "$_sdl" = "$_sdir" ]; then
			say "字幕：外挂同目录 $_hit（$(wc -c < "$_so" | tr -d ' ') 字节）"
		else
			say "字幕：外挂 ${_sdl##*/}/$_hit（$(wc -c < "$_so" | tr -d ' ') 字节）"
		fi
	}

	# ── 字幕：只加载同名外挂文件（存在才有）─────────────────────────────
	# 不再从容器轨里抽：那是整片解封装一遍，NAS 上百兆口要跑几分钟，还跟
	# 主解码抢带宽。规则就一句——片子旁边有同名 .ass/.ssa/.srt/.vtt 就读它，
	# 没有就没字幕。要字幕就往片源目录丢一份同名文件。
	SUB=""
	SUB_SCALE=${SUB_SCALE:-1.0}
	# SUBS=0 彻底关字幕（不探测、不抽、播放器也不开 libass）。排查卡顿
	# 时能一刀切开「字幕渲染」和「上屏」两条开销。
	SUBS=${SUBS:-1}
	if [ "$SUBS" != 0 ] && [ -z "$SUB" ] && [ "${PLAY_SIDE:-1}" != 0 ]; then
		pick_side_sub
	fi
	mark "外挂字幕挑完"
	# H.264 硬解这块板子是通的（实测 2026-11-19：1080p h264 解 424 帧
	# /14.4s ≈ 29.5 fps，gl 后端正常上屏）。2026-11-19 之前那句"H.264 解不出帧、
	# 只会黑屏"是误判，真因是播放器 spawn_argv 的切词上限只有 32 个 token：
	# NAS 的 reconnect 选项把模板撑到 37 个，截断点正好落在音频的 `-f s16le`，
	# argv 以孤零零的 `-f` 收尾 → ffmpeg 报 "Missing argument for option 'f'"
	# 秒退 → 播放器读到空流 → 黑屏。上限已提到 SPAWN_MAX=128（v4l2hevc.c）。
	# 所以这里不再提前喊"黑屏"，真黑了看 /tmp/play.log 的 ffmpeg 报错。
	# ── 三条解码/上屏链路（见下面 if/elif 那段）────────────────────────────
	# · AVMODE（现在的默认，VSCALE 为空即走）：播放器进程内 avdec.c 用
	#   v4l2request 硬解，解出的 dmabuf 零拷贝丢给 GL/plane 上屏，能就地
	#   seek（快进不重开整链、不露桌面）。cedrus OUTPUT 队列要求每块 buffer
	#   挂 request_fd 并填 stateless 控制（SPS/PPS/SLICE/DECODE_PARAMS），
	#   这些 avdec.c 走 ffmpeg 的 libavcodec v4l2request 做完。
	# · RAWMODE（VSCALE 非空=奇数宽高要 scale，或 CUDA 盒 HW_DEC=0 退回）：
	#   ffmpeg 硬解 → NV12 过管道 → 播放器 RAWIN=WxH 只做 GL/DRM 上屏。
	#   视频那条 ffmpeg 由 play.sh 起，音频由脚本再起一条。
	# · 管道链（NAKED=1 或自解）：ffmpeg -c:v copy 吐裸流，播放器自解。
	# H.264 硬解在这块板子上是通的（2026-11-19 实测：1080p h264 解 424 帧 /
	# 14.4s ≈ 29.5 fps，gl 后端上屏正常）。以前那句"H.264 解不出帧、只会
	# 黑屏"是误判，真因是 spawn_argv 切词上限只有 32 个 token（NAS 的
	# reconnect 选项把模板撑到 37 个，截断点正好落在音频 `-f s16le`，argv
	# 以孤零零的 `-f` 收尾 → ffmpeg 报 "Missing argument for option 'f'"
	# 秒退 → 黑屏）。上限已提到 SPAWN_MAX=128（v4l2hevc.c）。
	# 真黑了看 /tmp/play.log 的 ffmpeg 报错。
	RAWMODE=${RAWMODE:-$HW_DEC}
	[ "$HW_DEC" = 0 ] && RAWMODE=0
	[ "$NAKED" = 1 ] && RAWMODE=0
	if [ "$RAWMODE" = 1 ] && { [ -z "$VW" ] || [ -z "$VH" ]; }; then
		say "RAW 上屏要分辨率，ffprobe 没报出来：退回播放器自解"
		RAWMODE=0
	fi
	VSCALE=""
	if [ "$RAWMODE" = 1 ]; then
		# NV12 是 2x2 采样，长宽都得偶数：片源标 1919x803 之类 ffmpeg 会拒
		if [ "$((VW % 2))" != 0 ] || [ "$((VH % 2))" != 0 ]; then
			VW=$((VW - VW % 2)); VH=$((VH - VH % 2))
			VSCALE="-vf scale=$VW:$VH"
		fi
		RAWIN="${VW}x${VH}"
		export RAWIN
		if [ -n "$FPS" ]; then RAWFPS=$FPS; export RAWFPS; fi
		OPIPE=1	# 只有管道模式能把 ffmpeg 的裸帧接到播放器 stdin
		say "上屏：RAW $RAWIN（ffmpeg 硬解 → NV12 → 播放器只上屏）"
		# 4K 绝不能过管道：cedrus 解 4K 有 54fps，可一旦把 NV12 下载到 CPU
		# 就掉到 7fps（~90MB/s，CMA/uncached 单线程拷；降分辨率也一样慢，
		# 因为缩放也发生在下载之后）。4K 改走播放器进程内的 v4l2request：
		# 解出的 dmabuf 不落地，直接 import_tex 零拷贝上屏，GPU 缩到屏上。
		# 实测 3840x2160@23.976 满帧（25s 582 帧、丢 5 帧）。
		# 判据是**字节率**不是像素数：NV12 过管道要 VW*VH*1.5*fps 字节/秒，
		# 实测这条「hwdownload 回 CPU → 管道」的天花板 ~87MB/s。2026-12-14
		# 在 123（H618/cedrus）上量过：同片 10s 段只拉流 2.35s、硬解+null
		# 12.52s、硬解+rawvideo 13.30s —— 卡在「搬不回 CPU」，不是解不动。
		# 于是 1080p@29.97 要 93MB/s 正好越线：出帧 ~24fps < 29.97，RAWIN
		# 每帧 late>阈值全丢，观感就是「画面冻住、声音正常」（音频走独立
		# fifo，不受影响）。1080p@59.94 要 177MB/s（=2×天花板）同理。
		# 所以：像素 ≥6M 或 需要带宽 >80MB/s（天花板留 8% 余量）都走进程内
		# 零拷贝 AVDEC —— 解出的 dmabuf 不落地，直接 import_tex 上屏。
		_NBYTES=$(( VW * VH * 3 / 2 ))
		_NFPS=${FPS%%.*}
		case "$_NFPS" in ''|*[!0-9]*) _NFPS=30 ;; esac
		[ "$_NFPS" -lt 1 ] && _NFPS=30
		_NMB=$(( _NBYTES * _NFPS / 1048576 ))
		# 2026-12-15：**一律 AVMODE**（以前只在 ≥6M px 或 >80MB/s 才切），
		# 因为管道那条路（ffmpeg 解码 → NV12 → 播放器 stdin）没有就地
		# seek：快进只能 play.sh 整链重开，DRM 放手、桌面闪一下、屏还
		# 可能被重协商回 2560x1440 —— 用户看到的就是「mp4 快进屏幕都换
		# 了，跟 mkv 逻辑不一样」。其实不是容器（mp4/mkv）的差别，是
		# 720p mp4 落在管道、4K mkv 落进 AVMODE 的差别。小源走 AVDEC
		# 只会更省（解出的 dmabuf 零拷贝，不经 CPU 拷贝/管道）。
		# 唯一例外：奇数宽高要 ffmpeg -vf scale 砍成偶数（VSCALE），
		# AVDEC 那条不解这个 filter，仍旧留在管道。
		if [ -z "${VSCALE:-}" ]; then
			AVMODE=1; export AVMODE
			if [ "$((VW * VH))" -ge 6000000 ]; then
				# preferred 上屏会让 Mesa 去给 4K 目标分 scanout 资源（33MB
				# 连续 CMA，实测 ENOMEM → eglSwapBuffers BAD_ALLOC，第 2 帧
				# 就断）。gl 路径只按屏尺寸分 back buffer，跑得通。
				# 4K 不跟随切模式（下面「输出模式跟着片源走」整段跳过）。
				# 以前拿 VOUT_MODE=gl 兼职表达这个意思 —— 可 VOUT_MODE 是
				# vout_mode.c 的模式协商入参，'gl' 在里面是非法语法，播放器
				# 每次都要走一遍「语法不认识 → 降级」的弯路。拆出独立开关。
				VOUT_NOFOLLOW=1; export VOUT_NOFOLLOW
			fi
			# 1080p 这档**不强制** gl：留给下面「输出模式跟着片源走」把屏
			# 切到 1920x1080、plane 走 1:1。实测（123 H618，1080p@29.97，
			# 85s）0 丢帧、0 次锚点重设、播放器 11% CPU（管道那条是 140%）。
			# 反过来在 2560x1440 上整屏 GL 只有 15fps，是另一个坑。
			# OPIPE 必须是 1：它选的这条链（pipe/spawn）才是下面那个
			# sh -c 里 AVMODE 分支生效的地方；spawn 链没有 stdin。
			say "片源（${VW}x${VH}@${FPS:-?} 需 ${_NMB}MB/s）：进程内硬解零拷贝上屏（AVDEC，快进就地 seek）"
		fi
	fi
	export RAWMODE VSCALE

	# ── 输出模式跟着片源走：小源进大屏时把屏切到片源分辨率 ──────────────
	# 默认开 =.屏幕切到片源分辨率，plane 走 1:1，一个像素都不缩放。
	#
	# 为什么必须是 1:1（2026-12-08，125 实测，血）：
	#   meson（S905X3/SM1）主平面做 1.33x 非整数放大时输出错切成 16x16
	#   块状花屏。GLOUT 探针是 ATOMIC_TEST_ONLY，只问内核"收不收
	#   src!=dst"，内核收 —— 但收不等于画对，它照收然后画错。所以
	#   "探针 OK" 不能当"缩放可用"的证据。
	#   同一部片：DPU 2x 放大(1920x1080→2560x1440) 花屏；切屏到
	#   1920x1080 走 1:1 干净；mpv 软解 GL 整屏渲染也干净。
	#   即"缩放这一步"是唯一变量，dmesg 解码错误为 0，码流是好的。
	#
	# 曾经有一版把它默认关掉（VOUT_FOLLOW=0），理由是 BenQ 会弹
	# 「建议采用 2560x1440」OSD。那是误判：那条 OSD 的真身是解码会话
	# 反复 abort/REINIT（h264fix 修好后已消失），跟切模式无关。为此
	# 把画面推进 DPU 缩放路径，换来的是整屏花屏 —— 得不偿失，已回滚。
	#
	# VOUT_FOLLOW=0 可显式关（比如屏切模式会黑屏太久的场合），但那只
	# 在 GL 自己整屏放大（g.up=0）时才安全，绝不能落到 DPU 缩放上。
	# 4K 源（面积 ≥ 屏）无论开关都不触发这一段。
	_CONN=$(drm_conn)
	SCREEN_GEO=$(awk 'NR==1{print $1; exit}' ${_CONN:-/dev/null}/modes 2>/dev/null)
	SCREEN_W=${SCREEN_GEO%%x*}
	SCREEN_H=${SCREEN_GEO#*x}
	case "$SCREEN_W" in ''|*[!0-9]*) SCREEN_W=0 ;; esac
	case "$SCREEN_H" in ''|*[!0-9]*) SCREEN_H=0 ;; esac
	if [ "${VOUT_FOLLOW:-1}" != 0 ] && [ "${VOUT_NOFOLLOW:-0}" != 1 ]; then
		case "${VOUT_MODE:-}" in
		preferred|auto|"")
			# 宽高探测不到（VW/VH 空）时不能就此跳过：跳过 = 屏保持原生
			# 2560x1440，片子交给 DPU 做 1.33x 非整数缩放，就是
			# 「分辨率不对/花屏/晃动」。这里按 1920x1080 保守兜底走 1:1，
			# 与「片源 ≤1080 统一切 1920x1080」是同一条安全路径。
			_vw=${VW:-0}; _vh=${VH:-0}
			case "$_vw" in ''|*[!0-9]*) _vw=0 ;; esac
			case "$_vh" in ''|*[!0-9]*) _vh=0 ;; esac
			if [ "$_vw" -le 0 ] || [ "$_vh" -le 0 ]; then
				_vw=1920; _vh=1080
				say "宽高探测不到，按 1920x1080 保守 1:1 上屏（不做 DPU 缩放）"
			fi
			# 小片源不切分辨率：GL 只填「等比放进屏里」那一块矩形，填充量
			# 随矩形面积走、不随屏走。实测 464x848@30 在 2560x1440 上 fit
			# 成 787x1440（1.13M px）→ 30.00fps、drop=0、late=0，与切到
			# 1080p 的 29.87fps 无差别；可切模式会把桌面分辨率改掉、还闪
			# 一下。所以「放大后占屏 ≤ 1080p」就原地放大，只有真用到接近
			# 满屏（1080p 源 fit 满 3.7M）才值得切。
			_rw=0; _rh=0
			if [ "$SCREEN_W" -gt 0 ] && [ "$SCREEN_H" -gt 0 ] &&
			   [ "$_vw" -gt 0 ] && [ "$_vh" -gt 0 ]; then
				if [ "$((SCREEN_W * _vh))" -le "$((SCREEN_H * _vw))" ]; then
					_rw=$SCREEN_W; _rh=$(( _vh * SCREEN_W / _vw ))
				else
					_rh=$SCREEN_H; _rw=$(( _vw * SCREEN_H / _vh ))
				fi
			fi
			_small=0
			if [ "$_rw" -gt 0 ] && [ "$((_rw * _rh))" -le "$((1920 * 1080))" ]; then
				_small=1
				say "输出模式：${_vw}x${_vh} 放大后只占 ${_rw}x${_rh}（≤1080p），保持屏 ${SCREEN_GEO} 不切，GL 放大"
			fi
			# 只有"屏上确实有这个尺寸的模式"才切：-M 是纯协商（只读，不抢
			# master），拿它问一句最准，别自己猜 EDID 里有啥。
			if [ "$_small" = 0 ] &&
			   [ "$SCREEN_W" -gt 0 ] && [ "$SCREEN_H" -gt 0 ] &&
			   [ "$_vw" -gt 0 ] && [ "$_vh" -gt 0 ] &&
			   [ "$((_vw * _vh))" -lt "$((SCREEN_W * SCREEN_H))" ]; then
				# 跟随目标不一定是片源尺寸：DE33 的 plane 不能缩放
				# （scaler_mask=0，src≠dst 一律 -ERANGE），所以只有「屏
				# 尺寸 == 渲染尺寸」才有 1:1 可言。片源 ≤1920x1080 时统一
				# 把屏切到 1920x1080，再让 GL 把片子缩放到这个 target ——
				# 720p 源这样能放（GL 只填 1920x1080 ≈22.8fps），按片源
				# 尺寸切屏反而会 -ENOMEM 黑屏（见下）。
				_fwm=1920x1080
				if [ "$_vw" -gt 1920 ] || [ "$_vh" -gt 1080 ]; then
					_fwm="${_vw}x${_vh}"
				fi
				# 先查 sysfs（纯读，不需要 DRM master），再退回 -M 协商：
				# 这段跑在「桌面已暂停」之前，桌面还握着 master，-M 常常
				# 一句都吐不出来（日志里表现为「没有 1920x1080 模式（空）」，
				# 于是永远退回整屏渲染 = 卡顿）。sysfs 的 modes 列表就是
				# 屏当前 EDID 认得的模式，够判存在性。
				_1to1=""
				if [ -n "${_CONN:-}" ] && grep -qx "$_fwm" "$_CONN/modes" 2>/dev/null; then
					_1to1=$_fwm
				else
					_1to1=$("$BIN" -M "$_fwm" 2>/dev/null | tail -1)
				fi
				# 协商成功不等于能上屏：1280x720 这个模式在这台电视/盒子上
				# 设得下去（GLOUT: 屏幕 1280x720@60），但之后每帧 atomic
				# commit 都 -ENOMEM，屏幕一帧没有 —— 换 v4l2hevc-aarch64.bak-gl2
				# 老二进制同样如此，所以不是播放器的 bug，是这条模式的
				# 显示链（crtc 时钟/带宽）撑不住。只有实测能放的尺寸才跟随，
				# 默认就 1920x1080；别的板子/屏要加就改这个白名单。
				#   2560x1440（屏原生）：GL 整屏 15fps，就是卡顿的根
				#   1920x1080：plane 1:1，22.8fps ≈ 实时（实测 0 次 commit 失败）
				#   1280x720：设得下去但 -ENOMEM，黑屏
				case "$_1to1" in
				"$_fwm"|"$_fwm"@*) _ok=1 ;;
				*) _ok=0 ;;
				esac
				if [ "$_ok" = 1 ]; then
					case " ${VOUT_FOLLOW_MODES:-1920x1080} " in
					*" $_fwm "*) _ok=1 ;;
					*) _ok=2 ;;
					esac
				fi
				case "$_ok" in
				1)
					VOUT_MODE="$_fwm"
					export VOUT_MODE
					say "输出模式：屏 ${SCREEN_GEO} → 片源 ${_1to1}（plane 1:1，省掉 GL 整屏放大）"
					;;
				2)
					say "输出模式：${_fwm} 能协商但不在跟随白名单（${VOUT_FOLLOW_MODES:-1920x1080}），仍整屏渲染"
					;;
				*)
					say "输出模式：屏 ${SCREEN_GEO} 没有 ${_fwm} 模式（${_1to1:-空}），仍按 $VOUT_MODE 整屏渲染"
					;;
				esac
			fi
			;;
		esac
	fi

	# ── GPU 填充率：2560x1440 屏上 GL 整屏渲染只有 ~15fps ────────────────
	# 实测 1080p 源（960 帧/40s）：GL 渲染 2560x1440 → 63s（15.2fps，慢 1.6×，
	# 画面追不上音频 ⇒ 观感就是音画不同步）；渲染 1920x1080 + DPU 1.33x 放大
	# → 42s（22.8fps，≈实时）。所以屏宽 >=2560 而片源 <=1920 时只让 GL 画源
	# 尺寸，放大交给 DPU（DPUSCALE 是整数倍缩小因子，2 = 半宽再放大）。
	# SCREEN_W 在上面「输出模式跟着片源走」那节就算好了（读同一份 sysfs）。
	# 2026-12-04：能不能缩放**不再由脚本猜**。以前这里按 DE33 一刀
	# DPUAUTO=0 —— 那是在 123 上定位出来的（H616 的 sun50i_h616_planes_quirks
	# 把 .scaler_mask 设 0，min/max_scale = DRM_PLANE_NO_SCALING，src≠dst 一律
	# -ERANGE），可 121 的 meson 是另一颗 DRM 驱动，同一份脚本顺手把它的
	# DPU 放大也废掉了。现在改由播放器自己探：glout 在 target 定下来后用
	# 「真要用」的配置做一次 ATOMIC_TEST_ONLY 提交（内核走完 check 但不动
	# 硬件，不闪屏），收就放大，不收就退回整屏 —— 一份二进制、运行期判断。
	# 手动 DPUSCALE=n 照样透传，探针不通过时会被同样否掉并写进 play.log。
	if [ -n "${DPUSCALE:-}" ] && [ "${DPUSCALE}" != 0 ]; then
		say "DPUSCALE=${DPUSCALE}（手动）：播放器会用 ATOMIC_TEST_ONLY 探一次平面缩放，不收就退回整屏"
	fi

	# ── 降频播放（4K 片源）────────────────────────────────────────────
	# cedrus 这条 4K HEVC 10bit 路径实测只有 ~11 fps（VE 600MHz 顶格，
	# 1080p 33 fps、像素量正好 3 倍），而片源要 23.98 —— 按原速喂必然
	# 越放越落后，最后就是"卡住/声画错位"。用户口径：4K 就降频播放。
	# 做法：画面去掉 -re（按解码速度自由推进，播放器靠音频钟配速压住），
	# 声音保留 -re 但用 atempo 同比例放慢 → 两边合成一个慢速时钟，
	# 平滑、同步，代价是整体 0.32x（2h 片子约 6h，PLAY_RATE 可调）。
	# PLAY_RATE=1 可强行原速（回到越放越落后），PLAY_RATE=0.6 可自定。
	RATE=${PLAY_RATE:-}
	case "$RATE" in
	''|*[!0-9.]*) RATE="" ;;
	esac
	# 播放器自己有没有 V4L2 M2M 硬解设备（运行期自判，两盒一份脚本）：
	# 121 = meson-video-decoder（stateful，MPLANE），123 = cedrus（stateless，单平面）。
	# 之前这根线是按 VW>1920 一刀切降频，121 上就把本来实时的 4K 判成"跟不上"了。
	vdec_probe
	if [ -z "$RATE" ]; then
		# 三条硬解路径（AVMODE 进程内 v4l2request / ffmpeg v4l2request RAW /
		# 播放器自解 meson-vdec）实测 4K 都能实时：121 4K H.264 1440 帧 / 60.6s
		# = 24.4fps（片源 23.976，102%），123 23.5fps。按原速播；
		# 再套 0.32x 只会把声音拖慢到 1/3，反而制造不同步。
		# 0.32 只留给真的只剩 CPU 软解的那种机器（4K 是 11fps 量级）。
		if [ "${AVMODE:-0}" = 1 ] || [ "${HW_DEC:-0}" = 1 ] || [ "$VDEC_HW" = 1 ]; then
			RATE=1
		else
			case "${VW:-0}" in
			''|0|*[!0-9]*) RATE=1 ;;
			*) if [ "$VW" -gt 1920 ]; then RATE=0.32; else RATE=1; fi ;;
			esac
		fi
	fi
	RE="-re"; ATEMPO=""
	if [ "$RATE" != 1 ]; then
		RE=""
		# atempo 单次只吃 0.5~2.0，低于 0.5 要串两级
		if [ "$(echo "$RATE" | awk '{print ($1 < 0.5) ? 1 : 0}')" = 1 ]; then
			ATEMPO="atempo=0.5,atempo=$(echo "$RATE" | awk '{printf "%.4f", $1/0.5}')"
		else
			ATEMPO="atempo=$(echo "$RATE" | awk '{printf "%.4f", $1}')"
		fi
		say "降频播放：${VW}x${VH} 无硬件解码器（软解跟不上），整体 ${RATE}x（画面不节流 + 声音 atempo 放慢）"
		PLAY_OSD="${PLAY_OSD:+$PLAY_OSD  ·  }降频 ${RATE}x"
		export PLAY_OSD
	fi
	export RE ATEMPO

	# 裸流没有时间戳，不能 seek：宁可拒绝，也别让人以为"跳过去了"
	if [ "$NAKED" = 1 ] && [ "$SS" != "0" ] && [ "$SS" != "0.0" ]; then
		die "裸流（$SRC）不能从 $SS 秒起播，没有时间戳可 seek"
	fi

	if [ -n "$FPS" ]; then
		case "$FPS" in ''|*[!0-9.]*) die "帧率不是数字：$FPS" ;; esac
	fi
	case "$RENDER" in gl|drm|auto) ;; *) die "RENDER 只能是 gl/drm/auto" ;; esac
	case "$SCALE"  in fit|fill|crop) ;; *) die "SCALE 只能是 fit/fill/crop" ;; esac
	case "$AUDIO"  in 0|1) ;; *) die "AUDIO 只能是 0/1" ;; esac

	# -n：只验片源解析（.env 对不对、URL 通不通），不碰屏也不杀旧实例
	if [ "$DRYRUN" = 1 ]; then
		_safe=$(printf '%s' "$SRC" | sed 's#://\([^:/@]*\):[^@]*@#://\1:***@#')
		printf '片源：%s\n' "$_safe"
		[ "$SRC_REMOTE" = 1 ] && printf '来源：NAS %s（认证取 %s）\n' "$NAS_URL" "${ENVF:-环境变量}"
		printf '播放器：%s\n' "$BIN"
		printf '编码：%s\n' "$VC"
		printf '封装：%s\n' "${IN_FMT:-自动探测}"
		printf '命令：ffmpeg -re %s%s-i "%s" -map 0:v:0 -c:v copy -f %s - | %s - %s\n' \
			"${SS:+-ss $SS }" "${IN_FMT:+$IN_FMT }" "$_safe" "$VF" "$BIN" "$VWH"
		return 0
	fi

	mark "探测/字幕/音量完（桌面已踹）"
	fbcon_hold          # 必须在 cleanup_old 之前：老实例退出那一刻就要没人来抢屏
	fbcon_watch
	cleanup_old
	mark "清完场（旧实例/card0 野进程）"
	drm_yield           # 桌面握着 DRM master 时先让它撒手，否则一帧不上屏
	mark "桌面已让出 master"
	# 排查用：改成追加 + 每链横幅。原来 `: > "$LOG"` 每链截断，连按 seek 时
	# 老链收尾的日志被新链一上来就抹掉，只剩最后一条链的 20 行 —— 「谁杀的」
	# 永远查不到。横幅里带 pid/启动时间，能把链和世代对上。
	printf '\n===== 链 %s 起 %s 世代 %s =====\n' "$$" "$(date +%T.%N | cut -c1-12)" "$(pid_starttime $$)" >> "$LOG"
	# 每一次起播都是新的一场：上一场残留的排队量（/tmp/play.seek.pend）必须
	# 清掉。实测残留 240s 被并进来 → 目标 277s 超过片长 → ffmpeg "Output file
	# is empty" → 快进=直接黑屏停机，看着像"快进不管用"。
	rm -f "$PEND" /tmp/play.seek.stamp 2>/dev/null
	mark "起播收尾（PEND/seek 清完）"

	# DUR=0 意为「放到结尾」：绝不能展开成 -t 0。
	# ffmpeg 的 -t 0 会在 1s 内灌完 14MB 就退出（-re 都失效），
	# 表现是「没声音，几秒后画面也停」。
	DA=""; [ "${DUR:-0}" != "0" ] && DA="-t $DUR"

	# 音轨：声音和画面走同一条 ffmpeg，PCM 写进 $AFIFO，播放器内建 aout
	# 读出来喂 ALSA。同一个 demux、同一个 -ss，音画就此落在同一时钟域
	# （视频配速以 aout 的 played_ms 为主钟）。
	#
	# 为什么要探测：ffmpeg 的 `-map 0:a:0?` 在片源没音轨时会让整个输出报
	# "Output file does not contain any stream" 直接失败 —— 连画面一起没了。
	AF=""; AFIFO_USE=""
	if [ "$AUDIO" = 1 ] && [ "$NAKED" = 0 ]; then
		_ha=0; _ac=""
		# 从同一份探测文本里抠（见 probe_text）：唯一一次失败要重跑才会
		# 变"没音轨"，所以总探测文本为空才算真失败。
		if [ -n "$(probe_text "${IN_FMT:-}")" ]; then
			_a=$(probe_text "${IN_FMT:-}" |
				sed -n 's/^[[:space:]]*Stream #\([0-9]*\):\([0-9]*\).*Audio: \([A-Za-z0-9_]*\).*/\2,\3/p' |
				head -n 1)
			case "$_a" in
			"")
				# 文本拿到了但没有 Audio: 行 —— 片源真的只有画面（很多
				# 录屏/无声片就是），fifo 建了也没人写，播放器 aout 会空转。
				_ha=0
				say "音轨：片源没有音频流（静音播放）"
				;;
			*) _ha=1; _ac=${_a#*,} ;;   # "1,aac" -> aac
			esac
		else
			_ha=1	# 没有 ffprobe：假定有音轨，别把正常的片子搞成静音
		fi
		if [ "$_ha" = 1 ]; then
			# 每条链一个独立 fifo 名（带 pid）：seek 重开时老链的音频 ffmpeg
			# 即使没被 pkill 收掉，它写的是**旧** fifo，读端已关 → SIGPIPE 自己退。
			# 共用 /tmp/play.afifo 时两路 PCM 按页交错进同一根管道，
			# 听感就是「快进之后声音一顿一顿」（实测 -ss 677 与 -ss 1040 两条并存）。
			AFIFO="$AFIFO.$$"
			rm -f "$AFIFO"
			mkfifo -m 600 "$AFIFO" || die "建不了 $AFIFO"
			AFIFO_USE=$AFIFO
			# 音频不再挂在视频那条 ffmpeg 上：同一个进程顺序写两路输出，
			# 视频管道一堵音频就跟着断喂（xrun 每秒一次的根因）。
			# 这里写成独立模板，播放器 fork 第二个 ffmpeg，只吃音频、只写 fifo。
			AF=""
			# 增益链：volume 补偿源本身小的电平，alimiter 只压过冲的峰。
			# level=0 关掉 alimiter 的自动抬电平（那会变成整体归一化，
			# 对白和爆炸的响度关系就乱了）。
			# 降频播放时 atempo 也挂在这个链上（同一条 -af），顺序放在末尾：
			# 先按源电平补偿，再压限幅，最后放慢。
			AFILT=""
			case "$AGAIN" in
			""|0|0.0|-*) ;;
			*) AFILT="volume=${AGAIN}dB,alimiter=limit=0.97:level=0:attack=5:release=50" ;;
			esac
			[ -n "${ATEMPO:-}" ] && AFILT="${AFILT:+$AFILT,}$ATEMPO"
			AFA=""
			[ -n "$AFILT" ] && AFA="-af $AFILT"
			# -drc_scale 是**输入**选项（作用在解码器上），必须排在 -i 前面：
			# 放到 -i 后面会被当成输出选项，ffmpeg 直接报参数错退出，
			# 表现是音频子进程一起就 defunct、整片静音。
			# 它只对 ac3/eac3/truehd/dts 有意义（dialnorm/DRC 会把整条轨压低
			# 好几 dB），对 aac/pcm 挂上去只会换来一句 "has not been used"。
			AFI=""
			case "$_ac" in
			ac3|eac3|truehd|mlp|dts|dca)
				[ "$DRC" = 1 ] && AFI="-drc_scale 1" || AFI="-drc_scale 0" ;;
			esac
			# 音频 seek 精不精确，必须跟视频那条对齐：
			# · 管道/RAW 链（-c:v copy 裸 h264，无时间戳、"丢弃 -ss 之前
			#   的包"那步失效）画面实际落在**前一个关键帧**（-ss 22 落到
			#   20.000s，5s GOP 偏 2s）。音频不加 -noaccurate_seek 就会按
			#   精确 22.000s 起播 → 声音超前 δ（= 一个 GOP），两边零点都
			#   归零后永远纠不回来，就是"快进后音画不同步"。
			# · AVMODE（进程内 avdec，现在是默认）：avdec_seek 自己把
			#   pts < 目标的帧丢掉，画面精确从目标起 —— 音频这时反而**不能**
			#   再 -noaccurate_seek，否则它从关键帧起、画面从目标起，
			#   声音又超前一个 GOP（同一个病，方向反过来）。
			# · -re 去留：以前音频 ffmpeg 一直挂 -re（按片源节拍 ~1x 供流）。
			#   码率尖峰（>10MB/s 的 0.8s 段）时它按 1x 读根本冲不过去，
			#   音频永远落在那段后面 2~3s 追不回来 —— 实测 n=337 起
			#   audio_ms 从 11192 冻在 11.2s，d 一路漂到 -2262ms。
			#   AVMODE 下音频靠 aout 闸门/背压节拍，不需要 -re：
			#   不挂 -re，ffmpeg 把 aout ring（AOUT_RING，默认 4s）灌满为止，
			#   码率尖峰用缓冲垫过去，落后了还能自己追回来。
			case "${AVMODE:-0}" in
			1) ASEEK=""; AREAD="" ;;
			*) ASEEK="-noaccurate_seek"; AREAD="-re" ;;
			esac
			AUDIO_SPAWN="$FFMPEG -hide_banner -loglevel warning -nostdin -y $AREAD $ASEEK -ss {SS} $DA $AFI $HTTP_OPT $IN_FMT -i $SRC -vn -map 0:a:0 $AFA -f s16le -ar 48000 -ac 2 $AFIFO"
		else
			say "片源没有音轨，只放画面"
			# 电视上看不见终端：屏幕上也得说一句，否则"按音量键没反应"，
			# 用户会以为遥控器坏了（其实是没音轨，音量本就无处可调）。
			PLAY_OSD="${PLAY_OSD:+$PLAY_OSD  ·  }无音轨 只放画面"
			export PLAY_OSD
		fi
	fi

	# 内层交给 sh 展开：路径里有空格也不会被拆开。
	# set -f：关掉通配，$AF 里的 `0:a:0` 之类不会被当 glob 展开。
	# AUDIO_FIFO 直接 export：写成 `${X:+AUDIO_FIFO=...}` 那个赋值不会生效，
	# 展开出来的是一个「命令名」，报 AUDIO_FIFO=/tmp/play.afifo: not found。
	# 桌面的 run.sh 会（经 /opt/drm/direct-env.sh）export LD_PRELOAD=/opt/drm/kmsflip.so（把
	# drmModeSetCrtc 降级成 PageFlip，免得电视弹信号条）。那个 shim 只对桌面
	# 成立，却会被 play.sh 原样继承给播放器：播放器的 SetCrtc 兜底也被改成
	# PageFlip，失败后 shim 直接丢帧不回落 → CRTC 上的 pending flip 永远没人
	# 收尾 → 之后每帧 PageFlip 都 -EBUSY。表现就是上屏 1fps、解码器下游堵住、
	# 音频线程跟着饿出 xrun（听感 = 没声音）。播放器自己管 DRM，这里必须清掉。
	unset LD_PRELOAD KMSFLIP KMSFLIP_LOG

	export SRC SS DUR DA NAKED BIN LOG RENDER SCALE AFIFO_USE SOCK AUDIO HTTP_OPT
	export VC VF VWH IN_FMT SUB SUB_SCALE CODEC=""
	[ "$VC" = h264 ] && CODEC=h264
	export CODEC
	if [ -n "$AFIFO_USE" ]; then export AUDIO_FIFO="$AFIFO_USE"; else unset AUDIO_FIFO; fi
	export AUDIO_BUF AUDIO_PERIOD AUDIO_VOL

	# 声卡/混音/输出设备已提前到探测之前（audio_prep），这里不再重复。
	[ -n "$FPS" ] && export FPS
	[ -n "$LEAD" ] && export LEAD
	[ -n "$DITHER" ] && export TMDITHER="$DITHER"
	export AF
	[ -n "${AUDIO_SPAWN:-}" ] && export AUDIO_SPAWN

	# ── spawn 模式：ffmpeg 收成播放器的子进程（design §5.4、§6.2）──
	# 只有 spawn 才谈得上这三件事（都是实测过、不是推测）：
	#   ① seek 就地跳：kill 子进程 + 新 -ss 重开 + L2 重建会话，
	#      DRM/GL 不放手 → 屏幕不黑，buffer 不重建；
	#   ② 供流饿死自愈（STARVESEC）：ffmpeg 活着但不吐字节时能就地重连；
	#   ③ 片尾/上游死能分开：EOF 后 waitpid 得到 ffmpeg 的退出码。
	# 模板按空白切词后 execvp 直接起（不过 shell），所以：
	#   - 片源/fifo 路径里不能有空白（含空格就退回管道模式）；
	#   - 不能靠重定向，stderr 直接继承播放器的（外层已 >>"$LOG"）。
	# 上游死（播放器 exit 3）后壳要重连，位置只能靠播放器落的这个文件：
	# 控制口 socket 随进程一起消失，问不到 pos()。
	POSFILE=${POSFILE:-${STATE}.pos}
	export POSFILE
	rm -f "$POSFILE" 2>/dev/null

	SPAWNED=0
	if [ "$NAKED" = 0 ] && [ "${OPIPE:-0}" != 1 ]; then
		case "$SRC$AFIFO_USE" in
		*[[:space:]]*)
			say "片源/fifo 路径含空格：退回管道模式（spawn 模板不分词）" ;;
		*)
			export SPAWN="$FFMPEG -hide_banner -loglevel warning -nostdin -y -re -ss {SS} $DA $HTTP_OPT $IN_FMT -i $SRC -map 0:v:0 -c:v copy -f $VF -"
			export SS DUR
			SPAWNED=1 ;;
		esac
	fi
	[ "$SPAWNED" = 1 ] && say "链路：spawn（ffmpeg 是播放器的子进程，seek 就地跳）"

	# 壳侧重连（design §1.6 剩的那条）：spawn 模式下播放器能拿到 ffmpeg 的
	# 退出码，非 0 就 exit 3；这里读到 3 就拿播放器落下的 POSFILE 当新 -ss
	# 整条链重开——片尾（ffmpeg 正常收尾，exit 0）不会走到这里。
	# 连续 3 次还死就放弃，不然网络彻底断了会原地空转。
	RECONNECT_MAX=${RECONNECT_MAX:-3}
	if [ "$SPAWNED" = 1 ]; then
		set -- 'rc=0; _try=0
while :; do
	PLAY=1 NOWRITE=1 RENDER="$RENDER" SCALE="$SCALE" PLAY_SOCK="$SOCK" \
		"$BIN" - '"$VWH"' >>"$LOG" 2>&1
	rc=$?
	[ "$rc" = 3 ] || break
	_try=$((_try + 1))
	if [ "$_try" -gt '"$RECONNECT_MAX"' ]; then
		echo "UPSTREAM: 连续 $_try 次上游死，放弃重连" >>"$LOG"
		break
	fi
	_p=$(cat "$POSFILE" 2>/dev/null | tr -d " ")
	case "$_p" in ""|*[!0-9.]*) _p=$SS ;; esac
	SS=$_p
	echo "UPSTREAM: 壳就地重连，从 ${SS}s 重开（第 $_try 次）" >>"$LOG"
	sed -i "s/^SS=.*/SS=$SS/" "'"$STATE"'"
	sleep 0.3
done
exit $rc'
	else
		set -- 'set -uf
RUN() { PLAY=1 NOWRITE=1 RENDER="$RENDER" SCALE="$SCALE" PLAY_SOCK="$SOCK" "$BIN" - $VWH; }
# 4K 那条不要带 $VWH：argv 里的片源尺寸会被当成渲染尺寸，panfrost 就得
# 给 3840x2160 分 scanout/back buffer（33MB 连续 CMA），实测直接 ENOMEM。
# RAWIN 已经说了尺寸，argv 只留一个 "-"。
RUNAV() { PLAY=1 NOWRITE=1 RENDER="$RENDER" SCALE="$SCALE" PLAY_SOCK="$SOCK" "$BIN" -; }
if [ "$NAKED" = 1 ]; then
	cat "$SRC" | RUN
elif [ "${AVMODE:-0}" = 1 ]; then
	AVDEC="$SRC"; export AVDEC
	RUNAV
elif [ "${RAWMODE:-0}" = 1 ]; then
	"$FFMPEG" -hide_banner -loglevel warning -nostdin -y ${RE:--re} \
		${SS:+-ss "$SS"} ${DA:-} ${HTTP_OPT:-} ${IN_FMT:-} \
		${HW_ARGS:-} \
		-i "$SRC" -map 0:v:0 ${VSCALE:-} \
		-f rawvideo -pix_fmt nv12 - 2>>"$LOG" | RUN
else
	"$FFMPEG" -hide_banner -loglevel warning -nostdin -y ${RE:--re} \
		${SS:+-ss "$SS"} $DA $HTTP_OPT $IN_FMT \
		-i "$SRC" -map 0:v:0 -c:v copy -f "$VF" - $AF 2>>"$LOG" | RUN
fi >>"$LOG" 2>&1'
	fi

	# 输出模式兜底：preferred/auto 读不到 EDID 或模式表为空时，播放器会
	# 直接 fail（黑屏），比糊更难查。起播前问一遍，问不出就退回 1080p。
	case "${VOUT_MODE:-}" in
	preferred|auto|"")
		_pm=$("$BIN" -M 2>/dev/null | tail -1)
		case "$_pm" in
		[0-9]*x[0-9]*) : ;;
		*) say "VOUT_MODE=$VOUT_MODE 协商不出模式（${_pm:-空}）→ 退回 1920x1080"
		   VOUT_MODE=1920x1080; export VOUT_MODE ;;
		esac ;;
	esac

	mark "音轨/fifo/参数模板拼完"
	say "起播参数：SRC=$SRC SS=$SS DUR=$DUR RAWMODE=${RAWMODE:-0} PIPE=${OPIPE:-0} VOUT_MODE=$VOUT_MODE"
	# </dev/null：不然 ssh 远端起播时子进程握着 stdin，ssh 永远等不到 EOF
	# 外层 sh 也要重定向：否则它握着调用者的 stdout，ssh 远端起播会一直等 EOF
	setsid sh -c "$1" >>"$LOG" 2>&1 </dev/null &
	VPID=$!
	mark "播放器已拉起（后面等它自己上屏）"

	# 声音不再单起进程：播放器内建 aout 直接从 $AFIFO 读 PCM，
	# 遥控器控制也走它自己的 $SOCK（play.sh 用 `$BIN -c ...` 说话）。
	APID=""
	# RAW 链路（RAWMODE=1）：视频解码在脚本这条 ffmpeg 里，没有 SPAWN 模板，
	# 播放器就不 fork 音频那条 → aout 起来了却没人写 fifo，全程无声。
	# 所以这条路由脚本自己起音频。
	# AVMODE（4K 进程内解）**不在这里起**：音频改成播放器自己 fork
	# （v4l2hevc.c spawn_audio_start，AVMODE 也读 AUDIO_SPAWN）。原因是快进
	# 现在走播放器就地 seek，只有音频在自己手里，才能按新位置重开一条
	# （spawn_audio_restart）；脚本起的子进程播放器管不到，一跳就音画分家。
	if [ "${RAWMODE:-0}" = 1 ] && [ "${AVMODE:-0}" != 1 ] && [ -n "${AUDIO_SPAWN:-}" ]; then
		# URL 里有 `$$`（WebDAV 密码），绝不能让 URL 文本参与 sh -c 的
		# 二次解析：实测被展开成 PID → 401 Unauthorized。所以把命令拆成
		# 「-i 之前」「URL」「URL 之后」三段，URL 只经 $ASRC 变量传进去。
		_apre=${AUDIO_SPAWN%%-i *}
		_apost=${AUDIO_SPAWN#*-i }
		_apost=${_apost#* }
		_acmd=$(printf '%s' "$_apre" | sed "s/{SS}/$SS/")
		_acmd="$_acmd -i \"\$ASRC\" $_apost"
		ASRC=$SRC setsid sh -c "$_acmd" >>"$LOG" 2>&1 </dev/null &
		APID=$!
	fi
	# 控制口就绪别在这里死等：以前最多等 2s（20×0.1s），121 实测拖了 1s 才
	# 返回 —— 那 1s 又算进「打开视频要 2s 多」里。播放器起来后本来就要等
	# 上屏握手（见下面那个轮询），到那时 $SOCK 基本已经在了，判定挪过去。
	SOCK_PENDING=0
	if [ "$AUDIO" = 1 ] && [ -n "$AFIFO_USE" ]; then
		SOCK_PENDING=1
	fi

	# SRC/SOCK/AUDIO 都要写进 state：遥控器 seek 要整条链重开，
	# 重启参数只能从 state 里取（播放进程自己不记得是从哪部片子来的）。
	umask 077	# state 里存着带凭据的源地址（SRCB64），别人别读
	_enc=$(enc "$SRC")
	_tot=$(sed -n 's/^TOT=//p' "$STATE" 2>/dev/null | tail -1)
	_osrc=$(sed -n 's/^SRCB64=//p' "$STATE" 2>/dev/null | tail -1)
	case "${_tot:-}" in ''|*[!0-9]*) _tot=0 ;; esac
	if [ "$_tot" -le 0 ] || [ "${_osrc:-}" != "$_enc" ]; then
		_tot=$(probe_dur)
	fi
	# 摸不到时长（管道/流）就退回「起播点 + 本次剩余」，seek 会夹到老位置，
	# 但至少不会把 T 夹成 0。
	if [ "$_tot" -le 0 ] && [ "${DUR:-0}" -gt 0 ]; then _tot=$((SS + DUR)); fi
	{
		printf 'VPID=%s\nAPID=%s\nSS=%s\nDUR=%s\nBIN=%s\n' "$VPID" "$APID" "$SS" "$DUR" "$BIN"
		printf 'LOGF=%s\nSOCK=%s\nAUDIO=%s\nRENDER=%s\nSCALE=%s\nFPS=%s\n' \
			"$LOG" "$SOCK" "$AUDIO" "$RENDER" "$SCALE" "${FPS:-}"
		printf 'SRCB64=%s\n' "$_enc"
		# TOT 必须由**上一次**的 state 判断：同一个片源沿用它，换片才重算。
		# 顺序很关键——$(enc) 已经算过一次，这里复用同一个值比较。
		printf 'TOT=%s\n' "$_tot"
	} > "$STATE"

	if [ "$DUR" = "0" ] || [ -z "$DUR" ]; then
		say "开始：$SRC  从 ${SS}s 放到结尾，后端 $RENDER"
	else
		say "开始：$SRC  ${SS}s → $((SS + DUR))s（$DUR 秒），后端 $RENDER"
	fi
	# 上屏判据只认渲染器握手的这两行，别靠"屏幕亮了没"：
	#   RENDER: gl (caps hdr)            ← 后端初始化完立刻打
	#   RENDER: mode=gles tonemap=… src= ← 首帧配置完打
	# PLAY: renderer= 是播完才出的收尾统计，拿它当判据必然误报（老版本的
	# PLAY: plane= 更是早就不打了）。三者都认，只为兼容旧二进制。
	#
	# 别在这里睡死 1.5s：握手正常 0.3~0.6s 就打完了，剩下的一整秒是白等 ——
	# 那正是「打开视频要 2s 多」里的那一秒（2026-12-04 实测：拉起播放器
	# 1319ms，返回 3369ms，中间 2s 全是 sleep 1.5 + grep）。改成每 0.1s
	# 探一次，命中立刻走；播放器自己先退了（片源/参数错）也不必等满。
	_PAT='^RENDER: [A-Za-z0-9_]+ \(caps|^RENDER: mode=|^RAWIN: 首帧|^PLAY: (plane=|renderer=|submit=)'
	_i=0
	while [ "$_i" -lt 15 ]; do
		grep -qE "$_PAT" "$LOG" 2>/dev/null && break
		kill -0 "$VPID" 2>/dev/null || break
		_i=$((_i + 1)); sleep 0.1
	done
	if grep -qE "$_PAT" "$LOG" 2>/dev/null; then
		mark "上屏握手到位（等了 ${_i}00ms）"
		grep -m2 -E '^RENDER: ([A-Za-z0-9_]+ \(caps|mode=)' "$LOG" | sed 's/^RENDER: /  /'
		# RAW 链路没有 RENDER: 握手（解码在 ffmpeg 那边），判据是这两行
		grep -m1 -E '^RAWIN: [0-9]+x[0-9]+' "$LOG" | sed 's/^RAWIN: /  /'
		grep -m1 -E '^RAWIN: 首帧上屏' "$LOG" | sed 's/^RAWIN: /  /'
		grep -m1 -E '^PLAY: ' "$LOG" | sed 's/^PLAY: /  /'
		# 能上屏了再看控制口：控制口没起来就别假装能遥控（音量/暂停/位置
		# 全指着它）。放在这里而不是起播前死等，省掉 0～2s 的纯等待。
		if [ "$SOCK_PENDING" = 1 ] && [ ! -S "$SOCK" ]; then
			say "警告：控制口 $SOCK 没起来，遥控器音量/暂停会失效"
		fi
	else
		mark "上屏握手没等到（${_i}00ms 后放弃）"
		say "警告：日志里没有 RENDER: <后端> (caps …) 行，渲染器没起来，可能没上屏"
		say "      先看 $LOG，再查 head -4 /sys/kernel/debug/dri/0/state"
	fi
	return 0
}

# ── 子命令 ───────────────────────────────────────────────────
# 暂停走播放器自己的控制口，不再对进程组发 SIGSTOP：
# STOP 会连 aout 线程和 ffmpeg 一起冻住，位置/hw_ptr 全停摆，之后 resume
# 还容易和 pctl 的暂停计时打架（两处各记一份暂停时长，时间轴就漂）。
# pctl 的 set_paused 会顺手 aout_set_paused，音画一起停，位置也停在该停的
# 地方。没有控制口（老二进制）才退回冻进程组。
# PCTL_NODELEGATE=1：告诉播放器"这条命令是 play.sh 发的，别再往 play.sh 转"。
# 不带它会死循环：pctl seek → 播放器 run_play_sh → play.sh key fwd:30 →
# seek_inplace 又 pctl seek … 实测按一下 ▶ 能刷几十行"seek 合并"，位置乱跳。
pctl() {	# pctl <命令...>
	[ -S "${SOCK:-/nonexist}" ] || return 1
	PCTL_ECHO=1 PCTL_NODELEGATE=1 PLAY_SOCK="$SOCK" "$BIN" -c "$@" 2>/dev/null
}

# 当前是不是暂停：优先问播放器（它自己记着 pause 状态），
# 老二进制没法问，才退回"进程组是不是 STOP 的"。
is_paused() {
	case "$(pctl status)" in
	*'"paused":1'*) return 0 ;;
	*'"paused":0'*) return 1 ;;
	esac
	stopped "${VPID:-0}" 2>/dev/null
}

# seek 重开链路后控制口要 1~2s 才起来：调用方那句 `sleep 0.5; do_pause`
# 常常撞在"socket 还没 listen"上，安静地什么都没做（症状：暂停中快进，
# 回来是播着的）。这里自己等，最多 4s。
wait_sock() {
	_w=0
	while [ "$_w" -lt 40 ]; do
		[ -S "${SOCK:-/nonexist}" ] && return 0
		alive "${VPID:-0}" || return 1
		_w=$((_w + 1)); sleep 0.1
	done
	return 1
}

do_pause() {
	load_state || die "没有在放的片子"
	alive "${VPID:-}" || die "播放进程已退出"
	is_paused && { say "已经是暂停状态"; return 0; }
	wait_sock >/dev/null 2>&1 || true
	if pctl pause >/dev/null; then
		say "已暂停"
		return 0
	fi
	group_sig STOP "${VPID:-}"
	say "已暂停（无控制口，冻进程组）"
}

do_resume() {
	load_state || die "没有在放的片子"
	group_sig CONT "${VPID:-}"
	pctl resume >/dev/null 2>&1
	say "已继续"
}

do_stop() {
	# 已经被 seek 重开的新链取代：socket/state/桌面/戳全归它。
	# 这里只收自己这一代的进程，全局资源一个不碰 —— 否则就是
	# 「连按快进 → 老链把新链的 socket 删了 → 后续快进全失效」。
	if have_successor; then
		say "do_stop: 链 $$ 已被更新的链接管，只收本链进程"
		kill_players
		kill_ffmpeg
		subkill 2>/dev/null || true
		rm -f "$AFIFO.$$"
		unset VPID APID
		return 0
	fi
	# 别把整块挂在 load_state 上：state 会被 seek 重开的 cleanup_old 删掉、
	# 老版本脚本退出时也删。没 state 就一个进程都不杀却照样打「已停止」，
	# 用户看到的就是「按返回键不退出、画面接着放」。
	load_state >/dev/null 2>&1 || true
	if alive "${VPID:-}"; then
		# 先让播放器自己收尾（它知道要关 aout、还原 DRM），再兜底杀组。
		# 三段死等 700ms 改成轮询：正常退出 100ms 内就跳出，省 600ms。
		pctl quit >/dev/null 2>&1
		if ! wait_gone "${VPID:-}" 400; then
			group_sig TERM "${VPID:-}"
			wait_gone "${VPID:-}" 300
		fi
		# 无条件再 KILL 整组：组里可能还有 ffmpeg 在往管道里灌（和原来一致）
		group_sig KILL "${VPID:-}"
	fi
	# 音频那条是独立 setsid 组，不在 VPID 组里，单独收
	group_sig KILL "${APID:-}"
	# 兜底：state 丢/过期时按名字收，返回键必须永远能退出
	if [ -S "${SOCK:-/nonexist}" ] && [ -x "${BIN:-}" ]; then
		PCTL_NODELEGATE=1 PCTL_ECHO=1 PLAY_SOCK="$SOCK" "$BIN" -c quit >/dev/null 2>&1
	fi
	kill_players
	kill_ffmpeg
	rm -f "$AFIFO" "$AFIFO".[0-9]* "$SOCK"
	rm -f "$STATE"
	unset VPID APID
	subkill              # 字幕抽取那条 ffmpeg 必须跟着死，不然它继续满速拉整片
	fbcon_release        # 停止后把命令行还给人
	drm_restore          # 桌面该回来了
	say "已停止"
}

# 当前位置（秒）：心跳的 t= 是「进程启动后过了多少秒」，不含起播偏移，
# 加回 SS 才是片源位置；它比墙钟准（暂停/卡顿期间不跑偏），有就用它。
pos_of() {
	load_state || return 1
	# 优先问播放器要实时位置：HB 心跳 10s 一条，靠它算位置会一格跳 10 秒，
	# 遥控器连按时"位置没变"的观感就是这么来的。pos_ms 是音频主钟推出来的
	# 播放时间轴，而且是**绝对**的（播放器把时钟原点挪到了 -SS：
	# `g_t_clock0 = t_play0 - g_ss0`），这里再加 SS 就是双算——起播 40s
	# 会被显示成 80s。下面靠 HB 的 t= 是相对量，才需要补 SS。
	_tm=$(pctl pos | sed -n 's/.*"pos_ms":\([0-9]*\).*/\1/p')
	case "${_tm:-}" in
	'') ;;
	*) awk -v m="$_tm" -v o="${SS:-0}" -v d="${DUR:-0}" 'BEGIN{
	       # pos_ms 是**本次实例**的时间轴（RAW 路径时钟原点没挪到 -SS），
	       # 不加 SS 的话 43s 起播放到 49s 会报成 6s，遥控器后退就跳回 0。
	       p = int(m / 1000) + o
	       if (d > 0 && p > o + d) p = o + d
	       printf "%d", p }'; return 0 ;;
	esac
	_pt=$(sed -n 's/.*HB t=\([0-9]*\) au=.*/\1/p' "$LOGF" 2>/dev/null | tail -1)
	if [ -n "${_pt:-}" ]; then
		awk -v t="$_pt" -v o="${SS:-0}" -v d="${DUR:-0}" 'BEGIN{
			p = t + o; if (d > 0 && p > o + d) p = o + d; printf "%d", p }'
	else
		# 还没有一次心跳：只能按墙钟近似（起播时间 + 起播点）
		_now=$(date +%s); _start=$(stat -c %Y "$STATE" 2>/dev/null || echo "$_now")
		awk -v s="$((_now - _start))" -v o="${SS:-0}" -v d="${DUR:-0}" 'BEGIN{
			p = s + o; if (d > 0 && p > o + d) p = o + d; printf "%d", p }'
	fi
}

do_status() {
	load_state || { say "没有在放"; return 0; }
	if ! alive "${VPID:-}"; then
		say "播放进程已退出（看 $LOGF）"; return 0
	fi
	if is_paused; then
		_st="暂停中"
	else
		_st="播放中"
	fi
	_pos=$(pos_of)
	_hb=$(sed -n 's/.*HB t=[0-9]* au=\([0-9]*\).*/au=\1/p' "$LOG" 2>/dev/null | tail -1)
	printf '状态：%s  位置：%ss  后端：%s  %s\n' "$_st" "$_pos" "$RENDER" "${_hb:+解出 $_hb 个 AU}"
	printf '日志：%s\n' "$LOGF"
}

# ── 遥控键位表 ──────────────────────────────────────────────
# 键码 → 动作只有一处定义：播放器源码里的 rcmap.h。脚本不抄表，
# 运行时用 `player -K` 问播放器要（二进制里编进去的就是同一份）。
keys() {
	[ -x "$BIN" ] || { say "找不到播放器 $BIN，列不出键位表"; return 1; }
	"$BIN" -K
}

# 表里出现过的动作名（去重，保持首次出现顺序）
actions() {
	keys 2>/dev/null | awk -F'\t' '!/^#/ && NF>=3 && !seen[$3]++ {print $3}'
}

# ── 遥控器动作（按一次键 exec 一次本脚本）────────────────────
# 动作名与 rcmap.h 里的动作一致：
#   toggle 暂停/继续        fwd/back ±10s     fwdmore/backmore ±60s
#   volup/voldn ±10         mute 静音          quit 停播
# 视频这条链没有 IPC，seek 只能整条重开（约 1s 黑屏），所以：
#   ① 重开参数全从 state 取（SRC/SOCK/AUDIO/RENDER/SCALE/FPS）；
#   ② 3s 内的重复 seek 直接丢弃 —— 按住 ▶ 的连发会在松开后逐个补跑，
#      表现就是「按一下，画面消失半天」。
# 秒 → 屏幕上的位置：>1h 给 h:mm:ss，否则 mm:ss
fmt_pos() {
	_t=${1:-0}
	case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
	_h=$((_t / 3600)); _m=$(((_t % 3600) / 60)); _s=$((_t % 60))
	if [ "$_h" -gt 0 ]; then
		printf '%d:%02d:%02d' "$_h" "$_m" "$_s"
	else
		printf '%02d:%02d' "$_m" "$_s"
	fi
}

# 连发不再"丢弃"，改排队：窗口内的偏移量累加到 /tmp/play.seek.pend，
# 下一次真正重开链路时并进去（按住 ▶ 三下 = 一次 +90s，不是只有第一下生效、
# 后面全被丢掉）。$1 是要累加的秒数（seekto 绝对跳不排队，传空）。
PEND=/tmp/play.seek.pend
seek_guard() {
	_s=/tmp/play.seek.stamp
	_n=$(date +%s); _p=$(cat "$_s" 2>/dev/null || echo 0)
	case "$_p" in ''|*[!0-9]*) _p=0 ;; esac
	if [ $((_n - _p)) -lt 3 ]; then
		_d=${1:-}
		case "$_d" in
		''|*[!0-9-]*|'-') ;;
		*)
			_q=$(cat "$PEND" 2>/dev/null || echo 0)
			case "$_q" in ''|*[!0-9-]*) _q=0 ;; esac
			echo $((_q + _d)) > "$PEND"
			say "快进/快退排队 +${_d}s（距上次 $((_n - _p))s，累计 $(cat "$PEND")s）"
			return 1 ;;
		esac
		say "seek 合并（距上次 $((_n - _p))s，丢弃连发）"
		return 1
	fi
	echo "$_n" > "$_s"
	return 0
}

# 取走排队量（并进这次的起播秒数）
# 时效：只有 10s 内的排队算"同一次连按"。上一个进程被杀、或隔了很久再按，
# 残留的字数不能当成本次的偏移（实测残留 240s 把目标顶到片长之外 → 黑屏）。
take_pend() {
	_q=$(cat "$PEND" 2>/dev/null || echo 0)
	case "$_q" in ''|*[!0-9-]*) _q=0 ;; esac
	if [ "$_q" != 0 ]; then
		_t=$(stat -c %Y "$PEND" 2>/dev/null || echo 0)
		case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
		[ $(( $(date +%s) - _t )) -gt 10 ] && _q=0
	fi
	rm -f "$PEND" 2>/dev/null
	echo "$_q"
}

# 片长（秒）。DUR=0（调用方没给时长，比如直接从命令行起播）时用它兜底：
# 目标秒数一旦超过片长，ffmpeg 只会吐 0 帧，现场表现就是"快进直接黑屏"。
# 片源**总时长**（秒）。只读 state 里缓存好的 TOT：seek 每次都会重开整条链，
# 每次都 `ffmpeg -i` 摸时长的话，NAS 上一按键就卡半秒。真正去问片源的是
# probe_dur()，起播/换片时写一次进 state。
dur_secs() {
	_t=$(sed -n 's/^TOT=//p' "$STATE" 2>/dev/null | tail -1)
	case "${_t:-}" in ''|*[!0-9]*) echo 0 ;; *) echo "$_t" ;; esac
}

# 直接从 `ffmpeg -i` 的 stderr 抠 "Duration: h:mm:ss"：盒上的 ffprobe 是自己
# 写的 shim（只认 codec,w,h / r_frame_rate），不给 duration。
probe_dur() {
	[ -n "${SRC:-}" ] || { echo 0; return 0; }
	_d=$(probe_text "${IN_FMT:-}" \
		| sed -n 's/.*Duration: *\([0-9][0-9]*\):\([0-9][0-9]*\):\([0-9][0-9]*\).*/\1 \2 \3/p' \
		| head -n 1)
	case "$_d" in '') echo 0; return 0 ;; esac
	# shellcheck disable=SC2086
	echo "$_d" | awk '{printf "%d", $1*3600 + $2*60 + $3}'
}

# 就地跳（design §5.4）：spawn 模式下 ffmpeg 是播放器的子进程，播放器自己
# 能 kill 它、带新 -ss 重开、顺手重建 V4L2 会话 —— DRM/GL 一路不放手，屏幕
# 不黑、buffer 不重建。控制口直接接住就别重开整条链（返回 0 = 已接管）。
# 接不住（非 spawn 模式、老二进制、socket 不通）返回 1，调用方退回整链重开。
seek_inplace() {
	# 变量名必须跟调用方的 _r（剩余时长）分开：同一个 _r 会把 pctl 的 JSON
	# 当成秒数传给新实例（-t '{"ok":1}' → 0 帧黑屏）。
	_si=$(pctl "$1" "$2" 2>/dev/null) || return 1
	case "$_si" in
	*'"seek":"abs"'*|*'"seek":"inplace"'*) return 0 ;;
	esac
	return 1
}

# 音量只能在播放器里做（软件增益）：这块板的 ALSA 没有可写的主音量
# （ACODEC 不存在，只有 SPDIF/TDM 的通道音量，动它就是动别的输出路径；
#  TDMOUT_B 那四路 Lane 实测已经都在 100%，硬件侧没有余量了）。
# 所以两层：起播时 ffmpeg 补 AGAIN dB（对全片恒定的电平补偿），遥控器
# 的 ±10 再在播放器里做 0..200 的线性增益（>100 会削波，临时救急用）。
vol_step() {
	_d=$1
	if [ "${AUDIO:-0}" != 1 ]; then
		say "没有音频输出，音量键忽略"
		return 0
	fi
	# 相对量交给播放器算：这里"读旧值写新值"连按会丢
	_r=$(pctl vol "$_d") || { say "控制口不可用，音量键无法执行"; return 1; }
	_v=$(printf '%s' "$_r" | sed -n 's/.*"vol":\([0-9]*\).*/\1/p')
	say "音量 → ${_v:-?}"
}

do_key() {
	ACT=${1:-}
	# quit 不依赖 state：state 丢的时候它必须照样能停（返回键=退出）
	case "$ACT" in
	quit) do_stop; return 0 ;;
	esac
	load_state || { say "遥控器：没有在放的片子"; return 1; }
	# state 里只存 base64 的源地址：dur_secs 要用 $SRC 问 ffprobe，先解出来
	SRC=$(dec "${SRCB64:-}")
	case "$ACT" in
	toggle)
		[ -n "${VPID:-}" ] && alive "$VPID" || { say "遥控器：播放进程已退出"; return 1; }
		if is_paused; then do_resume; else do_pause; fi
		;;
	volup)  vol_step +10 ;;
	voldn)  vol_step -10 ;;
	mute)
		if pctl mute >/dev/null; then
			say "音轨静音切换"
		else
			say "控制口不可用，静音键忽略"
		fi
		;;
	quit)   do_stop ;;
	seekto:*)
		# 绝对跳（pctl 把 "seekto 秒" / "seek 0" 转成这个）：整链重开，
		# 目标就是给的秒数，不再拿当前 pos 相加。
		T=${ACT#*:}
		case "$T" in ''|*[!0-9]*) say "seekto 参数不对：$ACT"; return 1 ;; esac
		[ "$T" -lt 0 ] && T=0
		P=$(pos_of); [ -n "$P" ] || P=0
		_du=$(dur_secs)
		_r=0
		if [ "$_du" -gt 0 ]; then
			# 夹紧到片长以内（-3s 留收尾余量）：超片长 ffmpeg 吐 0 帧 = 黑屏
			[ "$T" -gt $((_du - 3)) ] && T=$((_du - 3))
			_r=$((_du - T)); [ "$_r" -le 0 ] && _r=$_du
		fi
		if seek_inplace seekto "$T"; then
			rm -f "$PEND" 2>/dev/null
			say "跳到 ${T}s（绝对，原 ${P}s，就地跳，屏幕不黑）"
			return 0
		fi
		seek_guard || return 0
		rm -f "$PEND" 2>/dev/null	# 绝对跳：之前排队的相对量作废
		_WAS=0; is_paused && _WAS=1
		say "跳到 ${T}s（绝对，原 ${P}s）"
		SRC=$(dec "${SRCB64:-}")
		[ -n "$SRC" ] || { say "state 里没有片源，无法重开"; return 1; }
		PLAY_OSD="位置 $(fmt_pos "$T")"
		export PLAY_OSD
		setsid sh "$0" -d -a "${AUDIO:-1}" -r "${RENDER:-gl}" -s "${SCALE:-fit}" \
			${FPS:+-f "$FPS"} -B "$BIN" \
			"$SRC" "$T" "$_r" >/dev/null 2>&1 </dev/null
		if [ "$_WAS" = 1 ]; then sleep 0.5; load_state && do_pause; fi
		;;
	fwd|back|fwdmore|backmore|fwd:*|back:*)
		# 也认「fwd:<秒>」「back:<秒>」这种带秒数的形式（pctl 的 seek N 转出来）：
		# 播放器没有 IPC，seek 只能整链重开，秒数由调用方给，档位别写死在两档。
		case "$ACT" in
		fwd) D=10 ;; back) D=-10 ;; fwdmore) D=60 ;; backmore) D=-60 ;;
		fwd:*)  D=${ACT#*:}; case "$D" in ''|*[!0-9]*) D=10 ;; esac ;;
		back:*) D=${ACT#*:}; case "$D" in ''|*[!0-9]*) D=10 ;; esac; D=$((0 - D)) ;;
		esac
		P=$(pos_of); [ -n "$P" ] || P=0
		T=$((P + D)); [ "$T" -lt 0 ] && T=0
		# 已播时长：有片长就只放剩下的，别让"±10s"变成"循环到结尾"
		_du=$(dur_secs)
		if [ "$_du" -gt 0 ] && [ "$T" -gt $((_du - 3)) ]; then T=$((_du - 3)); fi
		# 偏移量交给播放器算：它有连续 seek 的基准链（末次目标），
		# 这里用 pos_of() 的旧位置起算会连按跳错。
		if seek_inplace seek "$D"; then
			rm -f "$PEND" 2>/dev/null
			say "跳 ${D}s（就地跳，屏幕不黑）"
			return 0
		fi
		seek_guard "$D" || return 0
		_WAS=0; is_paused && _WAS=1
		# 窗口内被排队的连发量并进这次的目标：按住 ▶ 三下 = 一次 +3 档，
		# 而不是只有第一下生效、后面全丢（用户视角就是"快进不好使"）。
		_PD=$(take_pend)
		if [ "$_PD" != 0 ]; then
			T=$((T + _PD)); [ "$T" -lt 0 ] && T=0
			if [ "$_du" -gt 0 ] && [ "$T" -gt $((_du - 3)) ]; then T=$((_du - 3)); fi
			say "连发并入 ${_PD}s"
		fi
		# 剩余时长必须在 seek_inplace/take_pend 之后算：那两个函数会用同名
		# 临时变量，先算会被覆盖成 pctl 的 JSON。
		_r=0
		if [ "$_du" -gt 0 ]; then
			# T 现在是**绝对**位置，剩余直接 _du - T；再减 SS 会把
			# 「已跳过的那段」又算回去 → -t 越按越大（203 > 片长 150）。
			_r=$((_du - T)); [ "$_r" -le 0 ] && _r=$_du
		fi
		case "$_r" in ''|*[!0-9]*) _r=0 ;; esac
		# 排查用：seek 的绝对位置/总时长/本次剩余，一行看全（PLAYDEBUG=1 才打）
		[ -n "${PLAYDEBUG:-}" ] && say "SEEKDBG P=$P D=$D T=$T du=$_du SS=$SS oldDUR=$DUR r=$_r PD=$_PD"
		say "跳到 ${T}s（原 ${P}s，偏移 $D）"
		SRC=$(dec "${SRCB64:-}")
		[ -n "$SRC" ] || { say "state 里没有片源，无法重开"; return 1; }
		# 新实例起来先报一句"跳到哪儿了"：seek 期间屏幕黑 ~1s，
		# 没有这句用户分不清"按上了"和"没反应"。
		PLAY_OSD="位置 $(fmt_pos "$T")"
		export PLAY_OSD
		setsid sh "$0" -d -a "${AUDIO:-1}" -r "${RENDER:-gl}" -s "${SCALE:-fit}" \
			${FPS:+-f "$FPS"} -B "$BIN" \
			"$SRC" "$T" "$_r" >/dev/null 2>&1 </dev/null
		# 暂停中拖动：重开后再压回去，保持"暂停"语义
		if [ "$_WAS" = 1 ]; then sleep 0.5; load_state && do_pause; fi
		;;
	menu|home) say "动作 $ACT：没有 UI，忽略" ;;
	*) say "遥控器：未知动作 $ACT（可用：$(actions | tr '\n' ' ')）"; return 1 ;;
	esac
	return 0
}

# ── 参数 ─────────────────────────────────────────────────────
[ $# -gt 0 ] || { usage; exit 1; }

case "$1" in
pause|resume|stop|status|log|key|keys)
	_act=$1; shift
	case "$_act" in
	pause)  do_pause  ;;
	resume) do_resume ;;
	stop)   do_stop   ;;
	status) do_status ;;
	log)    load_state >/dev/null 2>&1; exec tail -f "${LOGF:-$LOG}" ;;
	key)    do_key "${1:-}" ;;
	keys)   keys ;;
	esac
	exit 0
	;;
esac

BACKGROUND=0
while getopts 'r:s:f:a:B:dDnvHh' _o 2>/dev/null; do
	case "$_o" in
	r) RENDER=$OPTARG ;;
	s) SCALE=$OPTARG  ;;
	f) FPS=$OPTARG    ;;
	a) AUDIO=$OPTARG  ;;
	B) BIN=$OPTARG    ;;
	n) DRYRUN=1       ;;	# 只解析片源，不播
	d) BACKGROUND=1   ;;
	D) DOWNLOAD=1     ;;	# -D 先下到本地再播
	v) DEBUG=1        ;;
	h) usage; exit 0  ;;
	*) usage; exit 1  ;;
	esac
done
shift $((OPTIND - 1))

[ $# -ge 1 ] || { usage; exit 1; }
ORIG_SRC=$1	# 原始参数（dav:// 或 NAS 路径）：带宽闸门提示下载时要给人能照抄的命令
SRC=$1
SS=${2:-0}
DUR=${3:-0}

note_start_dir "$SRC"
do_play "$SRC" || exit 1
[ "$DRYRUN" = 1 ] && exit 0     # -n 只看解析结果，没有进程要等

if [ "$BACKGROUND" = 1 ]; then
	# 自然播完（EOF）没人调 do_stop：桌面就永远回不来（黑屏，遥控只对
	# 已经不存在的播放器发键）。留一条看护进程等播放器咽气再收尾。
	if [ -e "$DRM_YIELD_STAMP" ]; then
		setsid sh -c '
			while [ -r "/proc/$1/stat" ]; do sleep 1; done
			# 本链播放器没了，但场上还有别的播放器 = 这是一次 seek 重开
			# （新链已经把这条链的播放器换成了新 pid）。这时哪怕只做一件
			# 收尾的事都是灾祸：rm 戳 + 起桌面 → 桌面立刻抢走 DRM master，
			# 正在起播的新链播放器帧全 EACCES，起来就死。实测连按到第 3 次
			# 必现「Killed」，而 play.log 里找不到任何 drm_restore/do_stop
			# 痕迹 —— 因为凶手脚下的这条看门狗是 ppid=1 的独立 sh。
			for d in /proc/[0-9]*; do
				[ "${d#/proc/}" = "$1" ] && continue
				case "$(tr "\0" " " < "$d/cmdline" 2>/dev/null)" in
				*v4l2hevc*) exit 0 ;;
				esac
			done
			rm -f "$2"
			systemctl is-active --quiet desktop || systemctl start desktop
		' _ "$VPID" "$DRM_YIELD_STAMP" </dev/null >/dev/null 2>&1 &
	fi
	say "后台运行，PID $VPID（./play.sh status 查看，stop 停止）"
	exit 0
fi

# 前台：等这条管道结束。Ctrl-C 时整组收掉，别留孤儿进程在唱。
trap 'do_stop; exit 130' INT TERM
[ "$DEBUG" = 1 ] && tail -f "$LOG" &
_TAILPID=$!
while alive "$VPID"; do sleep 0.3; done
[ -n "${_TAILPID:-}" ] && kill "$_TAILPID" 2>/dev/null
do_stop >/dev/null 2>&1
say "播放结束（退出前日志尾部）："
tail -5 "$LOG" 2>/dev/null | sed 's/^/  /'

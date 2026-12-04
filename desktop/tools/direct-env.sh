#!/bin/sh
# /opt/drm/direct-env.sh — 直投（KMSDRM）唯一出口
DRM_HOME=${DRM_HOME:-/opt/drm}
__need_master=${DRM_REQUIRE_MASTER:-1}
export SDL_VIDEODRIVER=${SDL_VIDEODRIVER:-kmsdrm}
export SDL_VIDEO_KMSDRM_REQUIRE_DRM_MASTER=${SDL_VIDEO_KMSDRM_REQUIRE_DRM_MASTER:-$__need_master}
export LIBSEAT_BACKEND=${LIBSEAT_BACKEND:-seatd}
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/0}
export DRM_HOME
if [ -n "${KMSFLIP:-}" ] && [ -x "$DRM_HOME/kmsflip.so" ]; then
	case ":$LD_PRELOAD:" in
		*":$DRM_HOME/kmsflip.so:"*) ;;
		*) LD_PRELOAD="$DRM_HOME/kmsflip.so${LD_PRELOAD:+:$LD_PRELOAD}"; export LD_PRELOAD ;;
	esac
	export KMSFLIP_LOG=${KMSFLIP_LOG:-/tmp/kmsflip.log}
fi
unset __need_master

# ── 输出模式基线（直投层统一） ───────────────────────────────
# SDL 的 FULLSCREEN_DESKTOP 在 kmsdrm 下**不设模式**，只是沿用 CRTC 上现值：
# 上一个应用把屏切成什么样，下一个应用就长在什么样上。播放器为了 plane 1:1
# 会切到片源尺寸（play.sh:VOUT_FOLLOW），退出时却不还原 —— 于是播完 1080p 片
# 回桌面，桌面就是 1920x1080（字号被 theme.fit 放大到 1.5×），播完 4K 片才
# 恢复 4K。各应用自己补一块太散，基线放在这里：谁起屏，谁先把屏还原到 EDID
# 首选模式，所有直投应用共享同一前提。
# 需要自己定尺寸的调用方（播放器的退出路径）传 DRM_KEEP_MODE=1 跳过。
drm_pref_mode() {
	[ -x /usr/local/bin/drm-setmode ] || return 1
	/usr/local/bin/drm-setmode --list 2>/dev/null |
		awk '/\[preferred\]/{print $2; exit}' | sed 's/@.*//'
}

drm_mode_baseline() {
	[ "${DRM_KEEP_MODE:-0}" = 1 ] && return 0
	_m=$(drm_pref_mode) || return 0
	[ -n "$_m" ] || return 0
	# 失败不算错：报 setmaster busy 说明已经有应用握着 DRM master（屏在出图），
	# 这时本来就不该改模式。
	/usr/local/bin/drm-setmode "$_m" >/dev/null 2>&1 || true
	return 0
}

drm_mode_baseline

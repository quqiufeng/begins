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

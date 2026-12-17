#!/bin/sh
# 开机第一时间把 HDMI 连接器 force 成 ON（DRM_FORCE_ON）。
#
# 为什么需要：123（BenQ 2560x1440）HDMI 的 DDC 两条 i2c 都读不到 EDID，
# 而 drm_edid_read_ddc() 在 connector->force == UNSPECIFIED 时**先做 DDC 探测**，
# 探不到就直接返回 NULL —— 连 drm.edid_firmware= 的固件 EDID 都不看。
# 于是开机 1.3s sun4i-drm 注册连接器时「Cannot find any crtc or sizes」，
# DRM fbdev 模拟（/dev/fb0）回落 drm_client_modeset 的兜底 1024x768，
# 之后 display-adapt 把 CRTC 切到 2560x1440 也不会改 fb0 的大小
# （drm_fb_helper_hotplug_event 只按现有 fb 尺寸 probe，永不重建 fb）。
# 结果：壁纸经 fb0 只有 1024x768 个像素，被扫描放大 2.5 倍 → 糊。
#
# 写 "on" 会把 connector->force 置成 DRM_FORCE_ON，drm_edid_read_ddc 跳过
# DDC 探测、直接用 drm.edid_firmware 里的 EDID（256 字节 / 41 项模式，
# 首选 2560x1440@60）→ fb0 一开始就是 2560x1440。
log=/root/hdmi-force-on.log
echo "$(date -Is) fired fb0=$([ -e /sys/class/graphics/fb0 ] && echo yes || echo no)" >> "$log"

# 只在 fb0 还不存在时动手（开机早期）。udev 的 change 事件很密（display-adapt
# 的 off→on 重探就会发），有 fb0 之后一律不管，免得把它的 force=OFF 抢回 ON。
[ -e /sys/class/graphics/fb0 ] && exit 0

for d in /sys/class/drm/card*-HDMI-A-*; do
	[ -w "$d/status" ] || continue
	printf 'on' > "$d/status" 2>/dev/null && {
		echo "$(date -Is) $d status=$(cat "$d/status" 2>/dev/null) modes=$(grep -c . "$d/modes" 2>/dev/null)" >> "$log"
		exit 0
	}
done
exit 0

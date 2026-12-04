#!/bin/sh
# cma-guard.sh — 起桌面之前确认 reserved CMA 还能给出「一块连续 2560x1440 ARGB」。
#
# 背景：sun4i-drm 的 scanout 只吃物理连续的 CMA（GEM 不收 scatter），桌面
# SDL/KMSDRM 建 scanout 要 3600 页 = 14.7MB 连续的 dma-buf。播放器（dma_heap
# reserved 三缓冲、cedrus capture）反复 alloc/free 之后 CMA 总量看着还有上百 MB，
# 但页被切碎、且已导出成 dma-buf 的那些不可迁移，于是：
#     cma: __cma_alloc_frozen: reserved: alloc failed, req-size: 3600 pages, ret: -16
#     DRM_IOCTL_MODE_CREATE_DUMB failed: Cannot allocate memory
#     MESA: error: Failed to create scanout resource
# 桌面随即 SEGV，systemd 3 秒一重启 —— 越重启碎片越排不出来，永远起不来
# （表现为「播完回桌面卡住 / 黑屏」）。
#
# 判据不能用 /proc/buddyinfo（CMA 是自管 bitmap，且 MAX_ORDER 只到 10，
# 看不到 3600 页那种大块）也不能只看 CmaFree（总量多不代表连续）。唯一可靠
# 的办法就是真的向 dma_heap/reserved 要一块，失败再 compact。幂等、毫秒级。

PAGES=3600
LEN=$((PAGES * 4096))

try_alloc() {
	python3 - "$LEN" <<'EOF' 2>/dev/null
import fcntl, os, sys
LEN = int(sys.argv[1])
DMA_HEAP_IOCTL_ALLOC = 0xC0184800
import struct
buf = bytearray(struct.pack("=QIIQ", LEN, 0, os.O_RDWR | os.O_CLOEXEC, 0))
fd = os.open("/dev/dma_heap/reserved", os.O_RDWR | os.O_CLOEXEC)
try:
    fcntl.ioctl(fd, DMA_HEAP_IOCTL_ALLOC, buf, True)
    out = struct.unpack("=QIIQ", buf)
    if out[1] >= 0:
        os.close(out[1])
        sys.exit(0)
finally:
    os.close(fd)
sys.exit(1)
EOF
}

try_alloc && exit 0

echo "cma-guard: reserved CMA 拿不到 ${PAGES} 页连续块（$(grep CmaFree /proc/meminfo | awk '{print $2"kB free"}')），compact"
echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
try_alloc && exit 0

echo "cma-guard: 仍不足，drop_caches + compact"
sync
echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
try_alloc && exit 0

# 尽力而为：实在排不出来就让 SDL 自己报错，不在这里死等
echo "cma-guard: 碎片无法回收，继续交给 SDL（可能 ENOMEM）"
exit 0

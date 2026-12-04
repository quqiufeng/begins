# 多盒子播放适配矩阵（121 x96max / 123 x98h）

一份播放器源码，**两个盒子在 V4L2 平面模式和 ffmpeg 硬解能力上不同**。适配不靠
写死假设，靠两层：① 播放器打开设备时用 `VIDIOC_QUERYCAP` **运行期**判平面模式；
② play.sh 运行期探测 ffmpeg 硬解能力。两盒推**同一个** `v4l2hevc-aarch64`。

## 1. 两盒差异（实测）

| | 121 x96max | 123 x98h |
|---|---|---|
| 内核解码驱动 | `meson-vdec` (Amlogic)，7.2.12-x96-trim 起内置 `=y` | `sunxi-cedrus` |
| `device_caps` | **Multiplanar** | 单平面 |
| 接受的 V4L2 buf type | `*_MPLANE`（`NV12M`） | `VIDEO_CAPTURE/OUTPUT`（`NV12`） |
| request/stateless API | 否 | 是（`supports_requests=true`） |
| `/dev/media*` | **无** | `/dev/media0` |
| ffmpeg | 7.1.5 Debian，`-hwaccels` **无** `v4l2request` | `/opt/ffmpeg-hw/ffmpeg`，**有** `v4l2request` |
| 解码路径 | **播放器自解** | ffmpeg 硬解 → NV12 → 播放器 RAW 上屏 |
| 播放器二进制 | 同一个（运行期自判） | 同一个（运行期自判） |
| 实测 | 30.7 fps (1280x720 hevc) | 1080p 33fps / 4K 11fps |

## 2. 播放器二进制：平面模式是**运行期**判定

`v4l2hevc.c` 里 `CAP_T`/`OUT_T`/`CAP_PF` 不再是编译期常量，而是 `vdec_open()` 里
`probe_planes()` 依驱动的 `device_caps & V4L2_CAP_VIDEO_M2M_MPLANE` 设出来的
`g_mp`，整套 buffer 管理（num_planes、逐平面 mmap、逐平面 dmabuf 与 pitch/offset）
都跟着 `struct vbuf` 走双路。所以：

- 121（meson-vdec，`device_caps=0x04204000`）→ MPLANE，capture `NV12M` 两块独立 fd
- 123（cedrus，`device_caps=0x04208000`）→ 单平面，capture `NV12` 一块（UV 在 `+cap_ysize`）

实测（2026-12-04，同一二进制 md5 `02ec0bc0…`）：
- 121：1280x720 H.264 `RESULT decoded=242/242 AUs, resets=0`，上屏 29.7 fps
- 123：同一片 `RAWIN: 结束 240 帧`，30 fps，xrun=0

历史上的坑（已消除，留作教训）：11-25 前后平面模式是编译期 `#if MPLANE`，要维护两份
二进制、按驱动名挑着推；推错就是 `S_FMT OUT/CAP 失败: EINVAL` 整条链断。改运行期后
`deploy.sh` 里 `MPLANE_BIN` 挑选逻辑已删除，驱动探测只用于日志。

stateful / stateless 的另一个差异：OUTPUT 队列的 fourcc 不同——meson（stateful）只注册
整帧 `'H264'`/`'HEVC'`（`v4l2-ctl --list-formats-out` 就五个），cedrus（stateless）要
`H264_SLICE`/`HEVC_SLICE`。这条也按 `g_mp` 走。

## 3. play.sh 能力探测（多盒通用，别写死）

play.sh 开头探测一次，决定解码路径和 ffmpeg 路径：

```sh
# 选 ffmpeg：优先能硬解 v4l2request 的，否则系统 ffmpeg（只解封装/音频）
FFMPEG=            # 自动：/opt/ffmpeg-hw/ffmpeg → /usr/local/bin → /usr/bin

# 硬解能力：ffmpeg 有 v4l2request 且存在 /dev/media*
HW_DEC=0
"$FFMPEG" -hide_banner -hwaccels 2>/dev/null | grep -qw v4l2request || HW_DEC=0
[ -n "$(ls /dev/media* 2>/dev/null)" ] && HW_DEC=1

RAWMODE=${RAWMODE:-$HW_DEC}   # 有硬解才走 RAW，否则播放器自解
[ "$HW_DEC" = 0 ] && RAWMODE=0
```

效果：
- 121：`HW_DEC=0` → `RAWMODE=0` → 播放器自解（meson MPLANE）。
- 123：`HW_DEC=1` → `RAWMODE=1` → ffmpeg 硬解 + RAW。
- `-hwaccel_device` 用实际 `/dev/media*`（`$MEDIA_DEV`），不再写死 `/dev/media0`。

## 4. 根因复盘（2026-11-25 121 播放回归）

改 123 时把共享代码改成只适配 cedrus，导致 121 两条路同时断：

1. `v4l2hevc.c` 从 MPLANE 改单平面（commit `3088149`）→ 121 的 meson 拒收。
2. `play.sh` 硬编码 `-hwaccel v4l2request -hwaccel_device /dev/media0` + `RAWMODE=1`
   默认 → 121 的 ffmpeg 报 `Unrecognized hwaccel: v4l2request`，`RAWIN: 结束 0 帧`。

修复：play.sh 能力探测（§3）+ 121 装回 MPLANE 二进制。实测 121 恢复 30.79 fps。

**收口**：平面模式改运行期自判后（§2），deploy.sh 不再分两套二进制，也不再需要
`PLANE=` 强制；`/sys/class/video4linux/video0/name` 的探测只剩日志作用。

## 5. 收口记录：不再需要 #if MPLANE

早先设想的方案是一份源码编两个版本（`-DMPLANE=1/0`）。实际落地的更彻底：完全不
编译期切换，`g_mp` 由 `VIDIOC_QUERYCAP` 运行期决定（§2），一份二进制两盒通吃。

当年"旧版共享代码在 meson 上 STALL（`got=0 inflight=6`）"的回归，根因有两条，都在
运行期方案里修掉了：

1. OUTPUT 的 fourcc 错用了 `H264_SLICE`（meson stateful 只认 `'H264'`）→ 驱动不解码。
2. OUTPUT 的 `VIDIOC_DQBUF` 没带 `m.planes[]` → 驱动回 `EINVAL`，代码 `break` 掉不吭声，
   8 个 output buffer 用完就永久 `STARVE`（`au=8 got=10 out_nfree=0/8`）。

## 6. 输出模式：别钉死分辨率（2026-11-25 修）

`play.sh` 曾把 `VOUT_MODE` 默认写成 `1920x1080`（躲太阳4i-hdmi 不认 user-defined
模式的坑），结果「桌面 4K、一放片掉 1080p」。现默认 `preferred`（EDID 首选），
两盒实测播放全程几何不变：121 → 3840x2160@60，123 → 2560x1440@60。
只按片源改刷新率（一帧一 vblank），不改分辨率。起播前 `$BIN -M` 兜底，
协商不出模式才退回 1080p。选择逻辑在 `vout_mode.c`，盒子间零差异。

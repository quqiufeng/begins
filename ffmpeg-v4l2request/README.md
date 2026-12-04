# ffmpeg-v4l2request：编进播放器的那份 FFmpeg，以及我们对它的三处改动

`hevcdec/v4l2hevc-aarch64`（盒子上的 `/opt/drm/v4l2hevc-aarch64`）里的 libav\* 不是
运行时 `.so`，是**静态链接进来的**。那份源码不是官方 FFmpeg，是 chewitt 的
v4l2request 分支，并且我们在上面改了 2 个文件 / 3 处才能在这台盒子上编出来、跑起来、解动 Main10。

**这个目录就是那几处改动的存档**——官方的 FFmpeg 一个 commit 都没进本仓库（源码仓
不进 kernel 仓），进仓库的只有「我们改了什么 + 改在哪个版本上」。

---

## 1. 基于哪个版本改的（重要）

| 项 | 值 |
|---|---|
| 上游仓库 | `https://github.com/chewitt/FFmpeg.git` |
| 上游分支 | **`v4l2request-v3-rkvdec`** |
| 基线提交 | **`85a9aebccf0feee24160d046ec101c9141f8be5c`**<br>`avcodec/v4l2request: Add sw_format for NV15 and NV20 formats`（2024-07-15 16:20:46 +0000） |
| 基于的官方版本 | **FFmpeg 8.0 开发树（`8.0.git`，即 n8.0 分叉之后的 master）** |
| 版本号（源码头文件） | `libavcodec` **62.23.100** · `libavformat` **62.8.100** · `libavutil` **60.20.100** |
| 二进制里的版本串 | `Lavf/62.8.100` |
| 我们的改动 | `configure` 1 行、`libavutil/hwcontext_v4l2request.c` 66 增 52 删 —— 见 `patches/` |

判断依据：`RELEASE` 文件写 `8.0.git`；`libavcodec/version_major.h` 是 **62**、
`libavformat` **62**、`libavutil` **60**——这组主版本号对应 FFmpeg 8.x
（7.x 是 61/61/59，6.x 是 60/60/58）。**不是 Debian 的 7.1**（盒上 `/usr/bin/ffmpeg`
是 Debian 13 的 7.1.5，主版本 61，且不带 v4l2-request）。

> 为什么不用官方版：**官方 FFmpeg 7.1 / 6.1 已经把 `v4l2-request` 删了**（stateless
> 解码器去 v4l2-request 化），官方 8.0 也没有。全志 cedrus 是 **stateless**，盒子上
> 的 mpv 只认 stateful `v4l2m2m`，走不通——所以只能用还带 `v4l2-request` 的
> chewitt 分支（原本是给 Rockchip rkvdec 用的，同属 stateless 家族）。

## 2. 三处改动

### 2.1 `configure`：去掉 `v4l2_request` 的 libudev 硬依赖

`patches/0001-configure-drop-libudev-dep.patch`

```diff
-v4l2_request_deps="linux_media_h v4l2_timeval_to_ns v4l2_m2m_hold_capture_buf libdrm libudev"
+v4l2_request_deps="linux_media_h v4l2_timeval_to_ns v4l2_m2m_hold_capture_buf libdrm"
```

只删掉了 `v4l2_request_deps` 里的 `libudev`，`v4l2_request_suggest` 那行**保持原样**
（libudev 仍是建议项，不是必需项）。因为交叉编译用的 sysroot 里没有 libudev 头/库，
而下面 2.2 已经把 udev 的活全用 sysfs 干了，不需要它。

### 2.2 `libavutil/hwcontext_v4l2request.c`：设备发现从 udev 换成 sysfs 扫描

`patches/0002-hwcontext-v4l2request-sysfs-instead-of-udev.patch`

**这是让硬解真正能在这台盒子上打开的关键改动**，三件事：

1. **去 head**：`#include <libudev.h>` → `<dirent.h>` + `<sys/sysmacros.h>`
   （`makedev()` 需要后者）
2. **新增 `v4l2request_devnode_for(devnum, out, outlen)`**：遍历
   `/sys/class/video4linux/*/dev`，按 `maj:min` 匹配出 `/dev/videoN`。
   取代 `udev_device_new_from_devnum()` + `udev_device_get_devnode()`。
3. **`v4l2request_probe_media_devices()`**：`udev_enumerate` 找 `media` 子系统 →
   改成直接 `opendir("/sys/class/media")`；**并且加了 `/dev` 回退**：
   ```c
   /* Some kernels (e.g. Allwinner 7.2) ship no /sys/class/media: scan /dev. */
   if (!d) d = opendir("/dev");
   ...
   if (!from_sysfs && strncmp(de->d_name, "media", 5)) continue;
   ```
   盒子内核（`7.2.12-x98`）**根本没有 `/sys/class/media` 这个目录**，没有这条回退，
   探测直接 `ENOENT` → `frames init -22` → `hwaccel=(none)`。
4. `v4l2request_open_decoder()` 里 `udev_new()` / `udev_unref()` 生命周期整段删除，
   函数签名里的 `struct udev *` 参数层层去掉。

探测链路：`/sys/class/media` 或 `/dev/media*` → `MEDIA_IOC_DEVICE_INFO` 拿拓扑 →
`media_v2_interface` 的 `devnum` → `v4l2request_devnode_for()` → `/dev/video2`（cedrus）
→ 试 `V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE` + 请求 API。盒子上最终落到
**`/dev/media1` + `/dev/video2`**。

> **解码逻辑一行没改。** h264/hevc 的 stateless 解码、REQUEST API 提交、NV12 输出
> 全是上游 chewitt 分支的原样代码。我们只动了「怎么找到设备」和「怎么挑 CAPTURE 格式」这两层。

### 2.3 `libavutil/hwcontext_v4l2request.c`：Main10 允许回退 8-bit CAPTURE 格式

`patches/0003-hwcontext-v4l2request-allow-8bit-fallback.patch`

**这是让 4K HEVC Main10（10-bit）能硬解的关键改动。** 上游 `v4l2request_select_capture_format()`
只在 `fctx->bit_depth == 候选格式.bit_depth` 时才接受一个 CAPTURE 格式。全志 cedrus
只列 **8-bit** 格式（NV12/ST12/NV21/YU12/YV12），于是一个 10-bit 的 Main10 流
**必然全失配** → `frames init -22` → 落软解（4K 软解根本跑不动）。

改动：

1. 把格式匹配抽成 `v4l2request_capture_format_match(fctx, i, relax)`；`relax=1` 时
   额外放行 `bit_depth == 8` 的候选。
2. 选择函数拆成 `..._pass(hwfc, relax)`；`v4l2request_select_capture_format()` 先按
   **严格**（`relax=0`）跑一遍，失败且 `fctx->bit_depth > 8` 时才 `AV_LOG_VERBOSE`
   打一行 `No N-bit CAPTURE pixel format supported by driver, falling back to an
   8-bit format` 再跑 `relax=1`。
3. 顺手把「枚举完还没匹配」的返回值从 `AVERROR(errno)`（errno 可能是 0/脏值）改成
   确定的 `AVERROR(ENOENT)`。

为什么这样是对的：cedrus 解 10-bit 时把高 8 位写进常规 8-bit plane，低 2 位追加在
`sizeimage` 之后的区域。也就是说 8-bit CAPTURE **拿到的画面是正确的、只是精度 8-bit**——
比"拒绝解码"好得多。实测黄石 S02E04（HEVC Main10 2160p）硬解 **45fps**、色彩正常。

> 严格路径**先跑**，所以 8-bit 的 H.264/HEVC 源行为一行没变；只有真正没有 10-bit
> 输出格式的驱动才会走到 relax 那一遍。

## 3. 交叉编译（盒子 aarch64）

sysroot 在 `~/ffbuild/sysroot`，只有 `include/`+`lib/`（`libdrm.a` 是 stub，只需要
`drmGetVersion`/`drmFreeVersion`；外加 `libz.a`、linux uapi 头、`libdrm.pc`/`zlib.pc`）。

当前构建用的完整 configure 参数（`~/ffbuild/chew/ffbuild/config.mak` 里的
`FFMPEG_CONFIGURATION`，可直接复制复现）：

```
--prefix=$HOME/ffbuild/sysroot
--pkg-config=pkg-config --enable-cross-compile --arch=aarch64 --target-os=linux
--cross-prefix=aarch64-linux-gnu-
--extra-cflags=-I$HOME/ffbuild/sysroot/include
--extra-ldflags=-L$HOME/ffbuild/sysroot/lib
--disable-everything --disable-doc --disable-programs
--enable-network --disable-autodetect --enable-static --disable-shared --disable-debug
--enable-decoder='hevc,h264'
--enable-parser='hevc,h264'
--enable-demuxer='matroska,mov,mpegts'
--enable-protocol='file,pipe,http,tcp'
--enable-v4l2-request
--enable-hwaccel='hevc_v4l2request,h264_v4l2request'
--enable-libdrm
--enable-zlib
```

`--disable-everything` 是刻意的：播放器只需要「matroska/mov/mpegts 解封装 + h264/hevc
v4l2request 硬解 + file/pipe 协议」，其余全关，所以四个 `.a` 加起来只有 ~5.9MB。

产物（`.a`，不 install）：

```
~/ffbuild/chew/libavcodec/libavcodec.a        3.5 MB
~/ffbuild/chew/libavformat/libavformat.a      1.0 MB
~/ffbuild/chew/libavutil/libavutil.a          1.2 MB
~/ffbuild/chew/libswresample/libswresample.a  148 KB
```

## 4. 怎么链进播放器

`hevcdec/Makefile:60`（`CROSS=1` 分支）：

```make
FFBUILD ?= $(HOME)/ffbuild
FFSRC   ?= $(FFBUILD)/chew
AV_LIBS := $(FFSRC)/libavformat/libavformat.a $(FFSRC)/libavcodec/libavcodec.a \
           $(FFSRC)/libavutil/libavutil.a $(FFSRC)/libswresample/libswresample.a
```

四个 `.a` 和 `libz.a` / `libdrm.a` 一起作为静态输入，`-DHAVE_AVDEC` 打开
`hevcdec/avdec.c`。所以 `v4l2hevc-aarch64` 是**自包含**的：4.2MB，只动态依赖
libc / libEGL / libGL / `libass.so.9`。

验证它是静态的：

```sh
ssh root@192.168.1.123 'ldd /opt/drm/v4l2hevc-aarch64 | grep -cE "avcodec|avformat|avutil"'
# → 0        （av* 不在动态依赖里）
ssh root@192.168.1.123 'nm /opt/drm/v4l2hevc-aarch64 | grep -cE " T avcodec_"'
# → 42       T = 符号在本二进制 text 段里已定义，不是 U(undefined)
ssh root@192.168.1.123 'strings /opt/drm/v4l2hevc-aarch64 | grep Lavf'
# → Lavf/62.8.100
```

## 5. 从零复现

```sh
# 1) 拿源码，checkout 到基线提交
git clone -b v4l2request-v3-rkvdec https://github.com/chewitt/FFmpeg.git ~/ffbuild/chew
cd ~/ffbuild/chew && git checkout 85a9aebccf0feee24160d046ec101c9141f8be5c

# 2) 打我们的三处改动（0002 与 0003 改同一个文件，顺序不能换）
git apply /home/quqiufeng/kernel/ffmpeg-v4l2request/patches/0001-configure-drop-libudev-dep.patch
git apply /home/quqiufeng/kernel/ffmpeg-v4l2request/patches/0002-hwcontext-v4l2request-sysfs-instead-of-udev.patch
git apply /home/quqiufeng/kernel/ffmpeg-v4l2request/patches/0003-hwcontext-v4l2request-allow-8bit-fallback.patch

# 3) configure（参数见 §3）+ make 只要四个 .a
./configure <§3 的参数>
make -j$(nproc) libavcodec/libavcodec.a libavformat/libavformat.a \
                 libavutil/libavutil.a libswresample/libswresample.a

# 4) 重编播放器并部署
cd /home/quqiufeng/kernel/hevcdec && make CROSS=1 && ./deploy.sh
```

## 5.1 补丁自检（已做，可复验）

`patches/` 里的三个 patch 在基线上按序 `git apply` 后，得到的文件与 `~/ffbuild/chew`
里**实际编出 `.a` 的那份工作区逐字节相同**（md5 记在 `VERSION`）：

```sh
mkdir -p /tmp/pristine/libavutil && cd /tmp/pristine
git -C ~/ffbuild/chew show 85a9aeb:configure > configure && chmod 755 configure
git -C ~/ffbuild/chew show 85a9aeb:libavutil/hwcontext_v4l2request.c > libavutil/hwcontext_v4l2request.c
for p in ~/kernel/ffmpeg-v4l2request/patches/*.patch; do git apply "$p"; done
md5sum configure libavutil/hwcontext_v4l2request.c
# 79db6cb6708a6faa3a1bdc3e5b753b5e  configure
# 0b09dc5391ffdbbc12da01a6229fa4ab  libavutil/hwcontext_v4l2request.c
```

对上这两个 md5，就说明「文档里写的补丁」= 「盒子里跑的二进制所用的源码」。
（2026-12-04 加了 0003 之后 `hwcontext_v4l2request.c` 的 md5 由 `cf7eaec9…` 变为
`0b09dc53…`，盒上 `/opt/drm/v4l2hevc-aarch64` 已按新 md5 重编部署。）

## 6. 三份 ffmpeg 各管什么（别搞混）

盒子上同时存在三份，只有第一份是真的在放 4K：

| 场景 | 用的是谁 | 性质 |
|---|---|---|
| **4K 播放（`AVMODE=1`）** | **`~/ffbuild/chew` 的 `.a` → 静态编进 `v4l2hevc-aarch64`** | 自己编的，本目录记录的改动全在这份里；**没有 ffmpeg 进程** |
| 1080p 及以下（管道路径 / 探测 / 音频） | `/opt/ffmpeg-hw/ffmpeg` | 自己交叉编的**独立可执行**（另一份，带 `--enable-libudev`，是去 udev 改造之前的产物）；`play.sh:59-62` 按这个顺序优先找它（`FFMPEG=…` 覆盖在 `:56`）。**两盒都要装**：动态链接的 `/usr/bin/ffmpeg` 光启动就 582ms（121）/1020ms（123），静态这份 14ms —— 起播那 5 次探测全压在它身上，见 `docs/box-matrix.md` §2.0 |
| 字幕 `srt → ass` | `/usr/bin/ffmpeg` | Debian 13 官方包 7.1.5，**不带 v4l2-request**，只做 `-c:s ass` |

`play.sh:1431` 的 4K 分支里只有 `AVDEC="$SRC"; export AVDEC`，**完全不碰 `FFMPEG`
变量**——所以「4K 走的是哪个 ffmpeg」答案是：不走任何 ffmpeg 进程。

### 6.1 部署静态那份（两盒一致）

```sh
# 121 上原本没有 /opt/ffmpeg-hw，直接从 123 拷同一份二进制
scp root@192.168.1.123:/opt/ffmpeg-hw/ffmpeg /tmp/ffmpeg-hw
scp /tmp/ffmpeg-hw root@192.168.1.121:/opt/ffmpeg-hw/ffmpeg
ssh root@192.168.1.121 'chmod 755 /opt/ffmpeg-hw/ffmpeg; ln -sf /opt/ffmpeg-hw/ffmpeg /usr/local/bin/ffmpeg'
```

md5 必须一致：`df8af37a1bfbec05f0b0d6b27d2671e4`（20913760 B，`ffmpeg version 904a851`，
gcc 13.3.0，含 `v4l2request`）。有了它，盒上的 `/usr/local/bin/ffprobe` shim
（`FF=${FFMPEG:-/opt/ffmpeg-hw/ffmpeg}`）也才有东西可调。

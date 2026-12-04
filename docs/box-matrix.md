# 多 SoC 高清硬解播放器（121 Amlogic S905X2 / 123 全志 H618）

一句话：**一份 C 源码 ↔ 一个 `v4l2hevc-aarch64` 二进制 ↔ 两颗完全不同厂商的 SoC，
两边都是真硬解（解码发生在 V4L2 M2M 驱动里，CPU 不参与解码），
平面模式在打开设备时运行期自判，没有 `#if MPLANE`、没有两份二进制。**

这条线不是「能播就行」：4K 是**原样实时播**——不转码、不降分辨率、不下载回 CPU、
不借第二台机器。CPU 软解在这两颗 A53 上连 1080p 都过不了 24fps（实测 8.7fps），
所以硬解不是优化项，是**唯一可行解**。

---

## 1. 硬解与否，用数字说话（实测，非推测）

| 片子 / 盒子 | 路径 | 结果 |
|---|---|---|
| 1080p HEVC24 · 123 | **CPU 软解**（对照） | **8.7fps** → 24fps 片源永远追不上 |
| 1080p HEVC24 · 123 | cedrus 硬解 → ffmpeg RAW → 播放器上屏 | 24–25fps，满帧 |
| 1080p59.94 H.264 · 123 | 进程内 `v4l2request` 零拷贝（AVDEC） | 6s 推进 **334 帧 ≈55fps** |
| 4K H.264 23.976 · 123 | AVDEC 零拷贝上屏 | 25s **582 帧**；走 play.sh **788 帧 / 33.58s ≈23.5fps**（满帧 23.976，xrun=0） |
| 4K HEVC **Main10** · 123 | AVDEC | `AVDEC_BENCH=200` → 4.448s = **45fps** |
| 4K HEVC（裸解上限）· 123 | cedrus 只解不上屏 | **54fps** |
| 4K H.264 · 121 | 播放器自解 meson-vdec（MPLANE） | **实时满帧**：NAS 正片 60.6s → `PERF decode=24.46fps feed=24.53 e2e=24.42`（片源 23.976，102%），`RESULT decoded=1484/1489 AUs resets=0`，`aout xrun=0`；mpv `v4l2m2m` 长跑对照 29fps/1.22×。2026-12-04 修了两个会一帧不出的坑（见 §4.5）：**CAPTURE 必须最后 STREAMON**、**LEAD 背压默认关**；修完《风骚律师》S03E01 4K 60s `au=1255 got=1250` 满 24fps、`capbusy` 恒 0 |
| 1280x720 HEVC · 121 | 同一二进制 | `decoded=242/242 AUs, resets=0`，上屏 **29.7fps**；2026-12-04 回归 30s 播到 `au=603` 满帧、无丢帧 |
| 1280x720 HEVC · 123 | 同一二进制 | `RAWIN: 结束 240 帧`，30fps，xrun=0 |

软解与硬解是数量级差距，不是百分比差距：**解码器认没认到 V4L2 M2M 设备，决定这条链生死**。
`v4l2request` / `meson-vdec` 任一环没接上（设备号探错、media 设备挑成 uvcvideo），
表现就是「一直卡、配速锚点反复重设」，而不是报错——这是本仓最容易踩的静默失败。

**同二进制双机实测（2026-12-04，推的是同一个 md5 `02ec0bc0…`）**

| 盒子 | 片源 | 日志认到的平面 | 结果 |
|---|---|---|---|
| 121 | 1280x720 HEVC30 | `cap geom(mplane): 1280x720 planes=2 bpl=1280 Y=983040 C=491520` + `dmabuf: buf0 fd=8/9（NV12M 两块）` | 30s 播到 `au=603`、`out_nfree=8/8`、无丢帧，`play.sh status` 位置 30s，停后桌面自动回来 |
| 121 | 3840x2160 H.264 24 | 同上但 `Y=8323072 C=4161536` | `RESULT decoded=96/96 AUs, resets=0`，`PERF decode=23.67fps e2e=22.75fps`，`GLOUT: scanout 3 x 3840x2160 走 dma_heap` |
| 123 | 1280x720 HEVC30 | 单平面（`HW_DEC=1` → RAW 链路） | `RAWIN: 1280x720 @30.000fps 硬件解码（ffmpeg v4l2request）`，正常上屏，停后桌面回来 |

也就是说：**同一个二进制在 121 走 MPLANE、在 123 走单平面，两边的日志各自认对了**，
4K 在两台都是硬解。这是「运行期自判」这个设计的实测证据，不是纸面推演。

**顺带修掉一个把 121 判错的坑（同日）**：`play.sh` 原来按 `VW>1920` 一刀切
`RATE=0.32`（降频播放），那是 cedrus 4K HEVC 只有 ~11fps 时代的兜底。121 上 4K
实测 24.4fps 已经实时，脚本照样打印「降频播放 0.32x」并去掉 `-re`——
日志骗人、行为也是错的。现在改成**看有没有硬件解码器**：
`AVMODE=1` 或 ffmpeg `HW_DEC=1` 或 `/sys/class/video4linux/*/name` 命中
`cedrus|meson-video-decoder|rkvdec|hantro` → `RATE=1` 原速；
只有真的只剩 CPU 软解时才 0.32x。改后 121 复跑：不再打降频、
`PERF e2e=24.73fps`、`xrun=0`、位置与片源同步推进。

## 2. 两盒差异（实测）

| | 121 x96max | 123 x98h |
|---|---|---|
| SoC | Amlogic S905X2（4×A53 1.8G） | 全志 H618（4×A53 1.416G，无风扇，120 块） |
| 内核解码驱动 | `meson-vdec`，7.2.12-x96-trim 起内置 `=y` | `sunxi-cedrus` |
| V4L2 设备 | `/dev/video0`，`device_caps=0x04204000` = **M2M_MPLANE** | `/dev/video2`，`device_caps=0x04208000` = M2M（单平面） |
| 平面模式 | **多平面**（`NV12M`，num_planes=2 两块独立缓冲） | **单平面**（`NV12`，UV 在 `+cap_ysize`） |
| request / stateless | stateful，OUTPUT 只注册整帧 `'H264'`/`'HEVC'` | stateless，`supports_requests=true`，要 `H264_SLICE`/`HEVC_SLICE` |
| `/dev/media*` | **无** | `/dev/media1`（`driver cedrus`） |
| 系统 ffmpeg | 7.1.5 Debian，`-hwaccels` **无** `v4l2request` | `/opt/ffmpeg-hw/ffmpeg`，**有** `v4l2request` |
| 静态 ffmpeg（`/opt/ffmpeg-hw/ffmpeg`） | **必须装**（同 123 那份，21MB 静态，md5 `df8af37a1bfbec05f0b0d6b27d2671e4`） | 有 |
| 解码归属 | **播放器自解**（meson 是 stateful，直接喂 AU 即可） | 进程内 libavcodec `v4l2request`（stateless 控制交给 ffmpeg） |
| 上屏 | `vout.c` 直投 plane | dmabuf → EGLImage → FBO → `present_atomic`（GPU 缩到 1440p） |
| 实测 4K | H.264 e2e 22.75fps（片源 24） | H.264 23.5fps 满帧 / Main10 45fps |
| USB 声卡（DUNU DTC 480 等 UAC） | 内置 `CONFIG_SND_USB_AUDIO=y`（2026-12-04 重编，见 §2.1），`lsmod` 里看不到、开机即用 | 内置 `=y`（`/opt/ffmpeg-hw` 那版内核里就有） |

两盒推的是**同一个二进制**；差异全部由运行期探测决定，不靠部署时挑版本。

### 2.0 起播速度：为什么 121 曾经比 123 慢一倍（已修）

现象：同样的片子、同一份 `play.sh`，121 起播要 ~8s 才见首帧，123 只要 ~3s。

根因不在解码，在**盒上那份 ffmpeg 是不是静态的**：

| | 启动耗时（`ffmpeg -version`，实测） |
|---|---|
| `/usr/bin/ffmpeg`（Debian 7.1.5，动态链接 47MB 共享库） | 121 **582ms** / 123 1020ms |
| `/opt/ffmpeg-hw/ffmpeg`（chewitt v4l2request 静态，21MB） | 121 **14ms** |

`play.sh` 起播前要问 codec / 帧率 / 码率 / 音轨 / 时长共 5 次 `ffmpeg -i`，每次都是一次完整
HTTP 打开 + `find_stream_info`：121 上没装静态 ffmpeg，5×0.6s ≈ 3s 纯等待；123 有，5×0.06s。
两处一起修：

1. **静态 ffmpeg 两盒都装**（`/opt/ffmpeg-hw/ffmpeg` + `/usr/local/bin/ffmpeg` 软链）；
2. **只探一次**：`play.sh:probe_text()` 跑一次 `ffmpeg -i`，把 stderr 原文缓存进 `$PTXT_A`，
   codec/帧率/码率/音轨/时长全从那一段 sed 出来（`-f mpegts` 重试另存 `$PTXT_T`）；
3. **停桌面提前踹**：`drm_yield_kick()` 在探测之前就 `systemctl stop --no-block desktop`，
   桌面 SDL 收尾那 0.5~1.7s 和探测/字幕并行（`die()` 里补 `drm_restore`，报错不会留下黑屏）。

实测（NAS 1080p HEVC，`硅谷S01E04.mkv`，从按键到首帧上屏）：121 **8.0s → 3.4s**，
123 3.5s → 4.4s 这个量级（RAW 链路要等 ffmpeg 硬解器起来），两盒现在是同一档。

### 2.1 音频：121 的 USB 小尾巴为什么没声音（已修，驱动内置 `=y`）

现象：HDMI 投电视有声音，插 DUNU DTC 480（`2fc6:f0e3` Comtrue）却一声没有，`lsusb` 认得设备、`aplay -l` 里却只有 `card0 X96MAX`。

根因：`7.2.12-x96-trim` 的裁剪配置里 `# CONFIG_SND_USB_AUDIO is not set`（USB 小尾巴是 UAC 声卡，没这个驱动就只会被 `hid-generic` 认成一个 HID，`/proc/asound` 里连卡都不出现）。`CONFIG_SND_USB=y` 只是 USB 音频的公共底座，不含 UAC 驱动。

**终态（2026-12-04 已刷 121）：把 `CONFIG_SND_USB_AUDIO` 编进内核 `=y`，重编内核自带，不再依赖 .ko。** 下文的 `=m` 应急法是过渡手段，留作命令备查。

```sh
# 1) 拿本机内核自己的配置当底座（.config 与盒子 /proc/config.gz 完全一致）
zcat /proc/config.gz > box.config
sed -i 's/^# CONFIG_SND_USB_AUDIO is not set$/CONFIG_SND_USB_AUDIO=m/' box.config
# olddefconfig 会自动 select 出 SND_HWDEP=m / SND_RAWMIDI=m /
# SND_USB_AUDIO_USE_MEDIA_CONTROLLER=y（本仓 config-7.2.12-x96-trim 已是这版）
make O=out ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig modules_prepare -j6
make O=out ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- KBUILD_MODPOST_WARN=1 \
     sound/core/ sound/usb/ -j6
make O=out ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- KBUILD_MODPOST_WARN=1 \
     sound/core/snd-hwdep.ko sound/core/snd-rawmidi.ko \
     sound/usb/snd-usb-audio.ko sound/usb/snd-usbmidi-lib.ko -j6
# 2) 装到盒子（4 个 .ko，共 ~750KB），depmod 后即插即用
scp out/sound/core/*.ko out/sound/usb/*.ko root@<box>:/tmp/
ssh root@<box> 'K=$(uname -r); D=/lib/modules/$K/kernel/sound; mkdir -p $D/core $D/usb;
  cp /tmp/snd-hwdep.ko /tmp/snd-rawmidi.ko $D/core/; cp /tmp/snd-usb-audio.ko /tmp/snd-usbmidi-lib.ko $D/usb/;
  depmod -a; modprobe snd-usb-audio'
```
`=m` 时代的坑（现在仍适用于只会补模块的场景）：

- `KBUILD_MODPOST_WARN=1` 必需：只做子目录构建时没有全量 `Module.symvers`，modpost 会把 `kfree`/`snd_pcm_new` 之类当成"未导出"报错；符号实际由 vmlinux 导出，insmod 时正常解析。**不能**用它编出真正缺符号的模块——加载时会 `Unknown symbol`。
- `CONFIG_MODVERSIONS` 关闭，所以只校验 `vermagic`：`7.2.12-x96-trim SMP preempt mod_unload aarch64`。

终态 `=y` 的做法（本仓 `config-7.2.12-x96-trim` / `x96-trim.fragment` 已改成 `=y`）：

```sh
# 源码树：NAS x96max/linux-7.2.12-trim-src-20261116.tar.zst，解到 ~/x96-build（--strip-components=1）
cp kernel-repo/x96max/kernel/config-7.2.12-x96-trim ~/x96-build/out121/.config
cd ~/x96-build
make O=out121 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig   # SND_USB_AUDIO=y，连带 SND_HWDEP=y / SND_RAWMIDI=y
make O=out121 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j6            # Image + dtb + 155 个 .ko
make O=out121 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
     INSTALL_MOD_PATH=$PWD/out121/_mods INSTALL_MOD_STRIP=1 modules_install
```

装到 121：`/boot/zImage`（booti 直接吃未压缩 Image）、`/boot/dtb/amlogic/meson-g12a-x96-max.dtb`、`/boot/config-*`、`/boot/System.map-*`、`/lib/modules/7.2.12-x96-trim/`（先 `tar` 备份旧的全套到 `/root/kbak-20261204/`）。`uInitrd` 不用重做——initramfs 自带模块副本，与 `/lib/modules` 无关。

- **内置验收**：`lsmod | grep snd_usb` 为空；`/sys/module/snd_usb_audio/` 只有 `drivers parameters uevent`，**没有 `refcnt`/`holders`**（那是模块才有的）；`modules.builtin` 里有一行 `kernel/sound/usb/snd-usb-audio.ko`（builtin 也写成 .ko 路径，别按"有没有 .ko 文件"判断，`sound/usb/*.ko` 编 `=y` 后本来就不产出）。
- **卡号会变**：内置驱动在启动早期就 probe，`D480` 成了 card0、`X96MAX` 成 card1（`=m` 时代是反的）。播放器/音乐都按名字解析（`plughw:CARD=<id>`、`/proc/asound/card*/usbid`），别写死卡号；`/etc/modules-load.d/snd-usb-audio.conf` 内置后无意义，已删。
- `audio-dev.sh` 仍**优先 USB 卡**，插上就自动走小尾巴（想回 HDMI：`audio-dev.sh set HDMI` 或 `AUDIO_PREFER_USB=0`）。
- 小尾巴的 PCM 硬件音量可能是压着的，`play.sh` 的 `_mixer_open` 起播前会推到 100% + 解静音。
- 刷机后实测：121 起播 `/root/t30.mp4`，日志 `音频设备 /dev/snd/pcmC0D0p（D480 卡）`，屏 `3840x2160` 正常，播完桌面正常回来。

## 3. 一份源码里的三处运行期判定

### ① 平面模式：`VIDIOC_QUERYCAP` → `g_mp`

`vdec_open()` 里 `probe_planes()` 读 `device_caps & V4L2_CAP_VIDEO_M2M_MPLANE`，置 `g_mp`。
之后 `CAP_T` / `OUT_T` / `CAP_PF` 这些原本是编译期常量的东西全跟着 `g_mp` 走：

- `g_mp=1`（meson）→ `*_MPLANE` + `pix_mp` + `NV12M`
- `g_mp=0`（cedrus）→ `VIDEO_CAPTURE/OUTPUT` + `pix` + `NV12`

缓冲管理不再写两遍：`struct vbuf`（`v4l2_buffer` + 可选 `v4l2_plane[]`）配一组存取器
`vb_prep/vb_len/vb_off/vb_fd/vb_set_fd/vb_set_len/vb_set_used/vb_data_off`，
`cap_setup` / `out_setup` / `qbuf_au` / `DQBUF` 取帧 / `cap_recycle` / `write_nv12` /
`render_submit` 七个排队取队点只写一份。多平面时两块平面是**独立 fd**，
不是 `base + cap_ysize` 的别名——这一点做错就是花屏/绿屏。

### ② stateless / stateful：OUTPUT 的 fourcc 跟着 `g_mp` 走

meson（stateful）只认整帧 `'H264'`/`'HEVC'`；cedrus（stateless）要
`H264_SLICE`/`HEVC_SLICE`（外加 request 控制，那是 ffmpeg 的活）。同一条判断，零额外代码。

### ③ 解码归属 + 4K 路由：play.sh 能力探测

```sh
# ffmpeg：优先能 v4l2request 的，否则系统 ffmpeg（只解封装/音频）
# 硬解 = ffmpeg 有 v4l2request **且** 按 driver 认到的 cedrus media 设备存在
_find_cedrus_media() { ... media-ctl -p | grep -qiE '^driver[[:space:]]+cedrus' ... }
HW_DEC=1 → HW_ARGS="-hwaccel v4l2request -hwaccel_device $MEDIA_DEV"
RAWMODE=${RAWMODE:-$HW_DEC}      # 121：HW_DEC=0 → 自解；123：RAW 上屏
```

media 设备号**必须按 driver 认**，不能按编号：盒子上插着 USB 摄像头时 `/dev/media0`
是 uvcvideo，`v4l2request` 去开它会报 `missing mem2mem capability`，然后**静默**退回软解
（1080p 掉到 8.7fps）。

4K 再叠一层判据——**字节率**，不是像素数：
`VW*VH*1.5*fps` 过管道要 ≤ ~87MB/s（这是「hwdownload 回 CPU → 管道」的天花板），
所以 `像素 ≥ 6M` 或 `带宽 > 100MB/s` 一律进 `AVMODE`：字节流直接交给播放器里的
libavcodec `v4l2request`，解出的 dmabuf **不落地**，`import_tex` 零拷贝上屏。
1080p@59.94 要 177MB/s（2× 天花板）也走这条路——不是解不动，是搬不动。

## 4. 部署：一个二进制，不挑版本

```sh
hevcdec/deploy.sh        # 交叉编译 → 推 /opt/drm/v4l2hevc-aarch64
```

`deploy.sh` 里**没有** `MPLANE_BIN` 之类按驱动挑版本的逻辑（曾经有，见 §6）。
`/sys/class/video4linux/video0/name` 只用于日志。所以「推错盒子」这个故障类别被结构性删掉了。

### 4.5 4K H.264 一帧都不出：STREAMON 次序 + LEAD 背压（2026-12-04）

《风骚律师》S03E01 2160p H.264 在 121 上一帧都不出：`au=38 got=0 out_nfree=0`
卡死，12 秒看门狗重建后跑几十帧又卡。**同一份 ES 用 `v4l2-ctl` 喂 `/dev/video0`
却能正常出帧**，靠 `strace -e trace=ioctl` 逐条对比两边的调用序列才定位：

1. **CAPTURE 必须最后开。** 原来 `start_stream()` 先 `STREAMON CAPTURE` 再送码流；
   v4l2-ctl 是把 OUTPUT 数据+STREAMON 做在前面、CAPTURE 最后开。4K H.264 上这个
   次序差别就是「出帧」和「一帧不出、OUTPUT buffer 也不归还」。现在 `start_stream()`
   只开 OUT，CAPTURE 由 main 在第一批 AU 进驱动之后再开（poll 前另有兜底）。
   1080p 两种次序都正常，所以一直没踩到。
2. **`LEAD` 背压默认关。** 原来的「解码领先 6 帧就别再喂」在 4K 上有两条必死路径：
   按 `au_idx-got` 卡时驱动压着 6 个 AU 迟迟不吐帧；按 `got-shown` 卡时 4K 渲染慢被
   「落后丢帧」全丢、`shown` 不涨。改成 `LEAD=0`，只靠 OUTPUT(8)/CAPTURE(20) 两个
   队列和驱动自己的 `esparser_queued_bufs` 限流。

排查过程中**排除**过的（都试过无效，别再走回头路）：OUTPUT `sizeimage` 1/2/6 MiB、
`CAPBUF` 4/8/20、`EXPBUF`、真实时钟 timestamp、把连续小 AU 合并成大 buffer。

修完实测：121 NAS 4K H.264 60s → `au=1255 got=1250` 满 24fps、`capbusy=0/20` 恒为 0、
零 STALL；1080p 287 帧 / 720p 479 帧无回归；123 走 cedrus+ffmpeg `v4l2request` 的
RAW 路径不受影响（4K 919 帧）。诊断开关：`PLAYDBG`（每条 QBUF 的 len/key）、
`FILLDBG`（供流缓冲水位）、HB 行的 `capbusy`（CAPTURE 未回收数，泄漏会一直涨）。

## 5. 输出模式：别钉死分辨率

`play.sh` 的 `VOUT_MODE` 默认 `preferred`（EDID 首选）。两盒实测播放全程几何不变：
121 → 3840x2160@60，123 → 2560x1440@60。只按片源改刷新率（一帧一 vblank），
不改分辨率；协商不出模式才 `$BIN -M` 退回 1080p。选择逻辑在 `vout_mode.c`，盒子间零差异。

## 6. 历史坑（已消除，留作教训）

**2026-11-25 121 播放回归**：改 123（cedrus 单平面）时把共享代码改成只适配 cedrus，
121 两条路同时断：

1. `v4l2hevc.c` 从 MPLANE 改单平面（commit `3088149`）→ meson 拒收，`S_FMT OUT/CAP: EINVAL`。
2. `play.sh` 硬编码 `-hwaccel v4l2request -hwaccel_device /dev/media0` 且 `RAWMODE=1` 默认
   → 121 的 ffmpeg 报 `Unrecognized hwaccel: v4l2request` → `RAWIN: 结束 0 帧`（黑屏）。

修复路径不是「再维护两份二进制」，而是把差异全部变成运行期判定（§3），
然后把 121 的二进制和 123 的合并成同一个。

更早的 meson STALL（`got=0 inflight=6`、`au=8 out_nfree=0/8`）也是同一类问题的两个具体形态：

- OUTPUT 的 fourcc 错用 `H264_SLICE`（stateful 只认 `'H264'`）→ 驱动不解码；
- OUTPUT 的 `DQBUF` 没带 `m.planes[]` → 驱动回 `EINVAL`，代码 `break` 掉不吭声，
  8 个 output buffer 用完就永久 STARVE。

两者都在 `g_mp` 分支里被覆盖掉了——一份源码必须同时正确表达两种 API 形态，
而不是选一个、另一个留坑。

## 7. 验收清单（换盒子/升级内核时照做）

1. `v4l2-ctl -d /dev/videoN --info` → 看 `device_caps` 是否仍带 `0x00004000`（MPLANE）
2. 推完二进制看 `deploy: 盒子…驱动=…（平面模式运行期自判），播放器 <md5>` 两盒 md5 相同
3. 720p 小片：`RESULT decoded=… AUs, resets=0`（121）/ `RAWIN: 结束 … 帧`（123）
4. 4K 片：play.sh 日志出现 `4K 源：进程内硬解零拷贝上屏（AVDEC…）`，且
   `AVDEC_BENCH=200` 单独跑一次确认解器是硬解（应看到 `Using V4L2 media driver cedrus/meson`）
5. 全程 `xrun=0`、fd 不涨（`ls /proc/<pid>/fd | wc -l` 稳定在 30 上下）

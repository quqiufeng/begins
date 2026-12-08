# dav:// 4K HEVC HDR 播放实现原理与代码路径

样本：`dav://192.168.1.53:5005/sata11-18072858035/Sicario.2015.BluRay.2160p.TrueHD.Atmos.7.1.x265.10bit.HDR-ALT.mkv`
机器：125 = X88 Pro X3 / S905X3（SM1）/ `7.2.12-x88-sm1` / BenQ 2560x1440@60

> **一句话**：`dav://` 只是 `play.sh` 的私有协议前缀，**mpv 不在这条链上**。
> 125 上没有 ffmpeg v4l2request 能力（`HW_DEC=0`），所以 4K 也**不走**
> `AVMODE`/`avdec.c` 那条零拷贝，而是：
> `ffmpeg -c copy -f hevc -`（子进程）→ 播放器读 stdin → 自己开 meson-vdec
> （V4L2 M2M / NV12M）硬解 → dmabuf 直接 import 成 GL 纹理 → GL 在
> 2560x1440 上缩放 + shader tone mapping → DRM 主平面 1:1 提交。
>
> 本文“实测”行均来自盒上 `/tmp/play.log`；未在日志出现的结论标“推断”。

---

## 0. 总图

```
桌面 / box movie / 命令行
   │  参数：dav://host:port/<remote path>（mpv 不认识这个前缀）
   ▼
┌──────────── play.sh（/opt/player/play.sh，2365 行）─────────────┐
│ ① resolve_src()  dav:// → http://user:pass@host:port/<enc> :433 │
│ ② 探测 VW/VH/codec；HW_DEC 能力探测                        :81  │
│ ③ 选路 HW_DEC=0 → RAWMODE=0 → AVMODE 那段不执行（125 实况）      │
│ ④ 起播 spawn：ffmpeg 是播放器子进程                              │
│    ffmpeg -re -ss {SS} <HTTP_OPT> -i "$SRC" -map 0:v:0           │
│           -c:v copy -f hevc -   ─┐（stdout 接 stdin）            │
└─────────────────────────────────┼───────────────────────────────┘
                                  ▼
┌──── v4l2hevc-aarch64（hevcdec/v4l2hevc.c + glout.c）─────────────┐
│ ⑤ stdin Annex-B → 切 AU → V4L2 M2M meson-vdec（NV12M）           │
│ ⑥ capture dmabuf（Y 8323072 + C 4161536）→ EGLImage → GL 纹理    │
│ ⑦ HDR：COLOR 元数据 → tonemap=shader（PQ→SDR）                   │
│ ⑧ GL 渲染 target=2560x1440（4K→1440p 由 GPU 缩，DPU 0x）         │
│ ⑨ atomic commit，plane src==crtc==2560x1440，in/out fence，环深 4 │
└─────────────────────────────────┼───────────────────────────────┘
                                  ▼
                meson 主平面（0x 放大）→ HDMI → BenQ 2560x1440@60
```

---

## 1. 阶段①：`dav://` 是私有协议，先翻译成带认证的 http

```sh
# play.sh:414
dav_url() {
	_hp=$1
	_hp=${_hp#http://}; _hp=${_hp#https://}
	_h=${_hp%%/*}                       # host:port
	case "$_hp" in */*) _p=/${_hp#*/} ;; *) _p= ;; esac
	printf 'http://%s:%s@%s%s' "$NAS_USER" "$NAS_PASS" "$_h" "$(url_enc "$_p")"
}

# play.sh:433  resolve_src()
dav://*)	# dav://host:port/path 直接给完整地址（认证仍然从 .env 来）
	nas_setup || return 0
	SRC=$(dav_url "${SRC#dav://}")
	SRC_REMOTE=1 ;;
```

- **认证只能内嵌进 URL**（`play.sh:339`）：ffmpeg 的 http 协议没有
  `user/password` 选项。`SRC` 形如
  `http://18072858035:$$Wuyou...@192.168.1.53:5005/sata11-.../<enc>.mkv`。
- `url_enc()`（`play.sh:404`）只放行 `[0-9A-Za-z-._~/%%]`，非 ASCII 走 `%XX`
  → 中文路径能过；密码里的 `%`/`+` 要在 `.env` 写对。
- `nas_setup()` 缺 `.env` 就原样保留 `SRC`，后面报「片源不存在 / 检查 .env」。
- **mpv 拿到 `dav://` 会秒退**（`desktop/core/dav.lua:171-172`、
  `launcher.lua:393`）：协议私有的直接后果，不是配置问题。

NAS 抖动防护（`play.sh:1077`，只对 http(s) 源生效）：

```sh
HTTP_OPT="-rw_timeout 15000000 -reconnect 1 -reconnect_streamed 1
          -reconnect_on_network_error 1 -reconnect_delay_max 4"
```

**坑**：这串把 spawn 模板撑到 37 个 token，撞过 `v4l2hevc.c` 的 `SPAWN_MAX=32`
切词上限，截断点正好落在音频的 `-f s16le` → `Missing argument for option 'f'`
→ 秒退 → 读空流 → 黑屏。上限已提到 128（`play.sh:1350`）。

---

## 2. 阶段②③：谁解、解到哪 —— 三个开关的真实判定

```
NAKED（*.hevc/*.265/*.h264 裸流）? → 播放器直接吃 stdin（cat "$SRC" | RUN）

HW_DEC=0（125 就是 0；play.sh:81 初值，只有探测到 MEDIA_DEV 才置 1，:104）
    → RAWMODE=${RAWMODE:-$HW_DEC} = 0
    → “4K 走 AVMODE” 整段在 if [ "$RAWMODE" = 1 ] 里，不执行
    → 落到最后的 else：ffmpeg -c copy -f $VF - | RUN
```

**关键**：`play.sh:1390` 那段「像素 ≥6M → AVMODE=1，进程内零拷贝」是给
**cedrus（123）** 准备的（那里 ffmpeg 有 v4l2request）。125 的 meson-vdec 是
stateful M2M，系统 ffmpeg 没有 v4l2request，`HW_DEC=0`，4K 仍走 spawn 管道。
零拷贝发生在**播放器内部**（V4L2 capture dmabuf → GL 纹理），不是 `avdec.c`。

`avdec.c` 只支持 stateless：

```c
/* avdec.c:1 */
/* avdec.c —— 进程内硬解：libavformat/libavcodec + v4l2request(cedrus stateless) */
if ((r = av_hwdevice_ctx_create(&hwdev, AV_HWDEVICE_TYPE_V4L2REQUEST, …)) < 0)
	fprintf(stderr, "AVDEC: 建 v4l2request 设备失败: %s\n", av_err2str(r));
```

在 125 上强设 `AVMODE=1` 只会得到那句失败，**不会**退化成 M2M。

封装选择（`play.sh:1188`）：

```sh
VF=hevc; VWH=""
[ "$VC" = h264 ] && { VF=h264; [ -n "$VW" ] && VWH="$VW $VH"; }
```

- HEVC：`-f hevc`，argv **不带 VWH**（尺寸只由码流决定）。
- H.264：`-f h264`，且带 `VWH`（`RUN()` 用 `$BIN - $VWH`）。

---

## 3. 阶段④：起播（spawn 模式）

`play.sh:1741` 起，片源/fifo 路径不含空格时走 spawn：

```sh
export SPAWN="$FFMPEG -hide_banner -loglevel warning -nostdin -y -re -ss {SS} \
               $DA $HTTP_OPT $IN_FMT -i $SRC -map 0:v:0 -c:v copy -f $VF -"
```

- `-re`：按片源节拍供流，管道水位可控（播放器另有自己的节拍）。
- `-c copy`：**不重编码**，只换封装成 Annex-B；首包带 start code，SPS 才读得出。
- `-map 0:v:0`：只取第一路视频；音频由另一条 ffmpeg 写 `$AUDIO_FIFO`
  （日志 `SPAWN: audio pid=…`）。
- spawn 让播放器能拿 ffmpeg 退出码：非 0 → 播放器 `exit 3` → 壳用 `POSFILE`
  里的位置整条链就地重连（`RECONNECT_MAX=3`，日志 `UPSTREAM: 壳就地重连`）。
- 路径含空格则退回 pipe 模式（`RUN`/`RUNAV`）。

---

## 4. 阶段⑤：解码（meson-vdec / V4L2 M2M）

播放器读 stdin 的 Annex-B，自己切 AU，喂进 V4L2 M2M。2026-12-08 13:00 实跑
（Sicario 4K HEVC HDR，70s，`/tmp/play.log` 原文）：

```
SPAWN: pid=10535 -ss 0.000
SPAWN: audio pid=10537 -ss 0.000
PREFETCH: 预读 8.0 MB（后台线程，read 不再压在上屏前）
aout: 起播时没有可用的声卡 /dev/snd/pcmC0D0p —— 先静默，插上自动续
AUDIO: 内建 aout 48000 Hz 2ch s16le（/tmp/play.afifo.10334）
input: - (0.00 GB)
SPS: 3840x1600
TX#1 BEGIN why=newstream level=L2 sess=0 budget=3000ms
QUERYCAP: meson-vdec / Amlogic Video Decoder caps=04204000 → 多平面(NV12M)
S_FMT OUT : 3840x1600 sizeimage=6295552 planes=1 (max AU 6291456)
S_FMT CAP : 3840x1600 pf=32314d4e planes=2 bpl=3840/3840 sizeimage=6160384/3080192
cap buffers=22 (mmap)
cap geom(mplane): 3840x1600 planes=2 bpl=3840 Y=6160384 C=3080192
dmabuf: buf0 fd=6/7（NV12M 两块，6160384+3080192）
out buffers=8
min_buffers_for_capture(DPB)=1
VDEC: 会话打开成功 3840x1600（cap=22 out=8）
TX#1 COMMIT why=newstream sess=0→1 317ms tries=1
EVENT SOURCE_CHANGE 3840x1600 (was 3840x1600, frames=0)
(same resolution, driver resumed)
first pixels: 10 10 10 …（limited range 黑电平，不是坏帧）
```

- 多平面判定是**运行期**做的（`VIDIOC_QUERYCAP` 的 `M2M_MPLANE` 位）：
  一份二进制在 cedrus / meson 两台盒子上通用。
- **片源是 3840x1600，不是 2160**：Sicario 是 2.39:1 宽幅，上下黑边已裁在
  母版里；所以 capture 侧 `sizeimage=6160384`（=3840*1600*1.003）而不是 4K 全高。
  拿“2160 该有的数字”去核 1600 的日志，是最容易自己骗自己的一步。
- capture 侧 NV12M 两平面 Y/C 分开。**`want` 与实得不是一回事**：
  `v4l2hevc.c:1109` 起大帧（>2048x1200）默认要 `want=24`（`:1125`），
  但驱动按自己的内存预算只给 22 —— dmesg 里那行就是证据：

  ```
  meson-vdec ff620000.video-decoder: fbc prealloc: 22 x 12032 KiB = 258 MiB before CAPTURE bufs
  ```

  FBC（帧缓冲压缩）在 CAPTURE 队列建立**之前**就把 22 × 12032 KiB = 258 MiB
  先占掉，剩下的才轮到 capture 队列，所以 `want=24` 被截成 22。
  这一行打印**不在** `meson-vdec/` 源码里（跑的内核比仓库这棵树新），
  但语义确定：这不是泄漏，是预分配上限。
- `min_buffers_for_capture(DPB)=1` = 驱动自报的最小 capture 数（HEVC 由 DPB
  自己管参考帧，不需要调用方多给），不是我们设的深度。
- 会话变化会报 `EVENT SOURCE_CHANGE` / `Res. changed` / `DPB 9`；
  `same resolution, driver resumed` = 尺寸没变、原地续解。
- HEVC 参考帧不受 H.264 的 `H264_MAX_REF_SLOTS=4` 限制
  （`meson-vdec/codec_h264.c:43`，那条只管 H.264）。

**已知驱动毛病（H.264 专有）**：

```
H264FIX: 开（去块被关掉的 H.264 强制启用去块，
         绕 meson-vdec 每 16 行 4 行的花屏；H264FIX=0 关）
```

meson-vdec 解 H.264 时按 **16 行 4 行**的粒度出错，靠强制启用去块绕过。
HEVC 不走这条。

---

## 5. 阶段⑥：零拷贝上屏（dmabuf → GL 纹理）

```c
/* glout.c:2033 import_tex() */
attr[n++] = EGL_DMA_BUF_PLANE0_FD_EXT;     attr[n++] = fd;
attr[n++] = EGL_DMA_BUF_PLANE0_OFFSET_EXT; attr[n++] = (EGLint)off;
attr[n++] = EGL_DMA_BUF_PLANE0_PITCH_EXT;  attr[n++] = (EGLint)pitch;
```

- 解码器 capture 队列的 dmabuf fd 直接 `EGLImage` 成纹理，**Y/C 各一张**
  （NV12M 两平面），中间没有 memcpy。
- `GLOUT: scanout 4 x 2560x1440 走 dma_heap（非连续页，不吃 CMA）`
  —— 上屏缓冲用 dma_heap 自分配，不用 gbm：gbm 要连续 CMA，4K 下第 3 块就
  `ENOMEM`，第二帧 `eglSwapBuffers` 直接 `EGL_BAD_ALLOC`（`glout.c:560`）。
- 上屏流水：`GLOUT: 上屏流水 开（本帧入队，交上一帧）（环深 4）`、
  `in_fence=有 out_fence=有 (不等 flip)`。`struct sbuf.ofd` 保存上一帧的
  `OUT_FENCE`，重画该缓冲前 `sb_wait_done()` 先等 DPU 扫完（`glout.c:2583`）；
  否则会扫到 Mali 还没写完的 tile（纯黑 16x16）。

---

## 6. 阶段⑦：HDR → SDR（tonemap）

日志事实（2026-12-08 13:00 Sicario 真 HDR10 实测）：

```
GLOUT: 渲染器 Mali-G31 (Panfrost) (Panfrost)
RENDER: gl (caps hdr)
PACE: render_has_pace=0 fps=23.98 lead=0.0 drop_late=63ms fwd=0.0ms
RENDER: mode=gles tonemap=shader src=3840x1600
COLOR: VUI=BT.2020/PQ/BT.2020NCL/limited 10bit (p=9 tf=16 mx=9 rng=0)
       | 峰值=4000 nits(SEI137 母版) 母版=4000/0.005 nits
       | V4L2=default/default/default/default（一致）
PACE: 配速转兜底（声音停走），锁存滞后 +43 ms
GLOUT: poly 误差 code=0.0341 gain=0.7715
GLOUT: TM on tf=PQ curve=1 enc=bt1886 peak=4000(sei) target=200 sat=0.90 knee=0.70
```

对照（SDR / 无元数据时会退成这样，别再误当 HDR 证据）：

```
COLOR: 无元数据，回退默认（峰值兜底 1000nits，HDR 开关按 HDR=，色域按 709 透传）
GLOUT: TM off tf=未标(PQ兜底) curve=1 enc=bt1886 peak=1000(默认) target=200 sat=1.00 knee=0.70
```

- 决策点：`v4l2hevc.c:5823-5828` 的 `g_need_tm` / `render_has_hdr(rend)`，
  上报三选一：`TONEMAP=cpu`（后端不吃 HDR）/ `shader` / `none`。
- Sicario 是 HDR10（PQ + mastering display 元数据）→ 走 `shader`：片元里做
  PQ→SDR，曲线与峰值取自 `COLOR:` 元数据；`build_lut()`（`glout.c:188`）+
  多项式拟合（`GLOUT: poly 误差 code=…`）。
- 可调：`HDR=`（开关）、`TM_TARGET`（日志 target 200）、`TM_SRC_PEAK`、
  `TM_KNEE`（0.70）、`TM_SAT`（1.00）、`TM_GAIN`、`TM_FULL`、`TMNOOP`、`TMDIAG`。
- 两遍 vs 单遍：`GL1PASS` 设了就单遍（`glout.c:1770`）。单遍片元多，且曾出现
  「漏 tone mapping → 画面发暗」，故默认两遍：先把 4K 降到 target 再 TM。
- `TMDITHER`：8bit 输出有序抖动，防 10bit 源出色带。

---

## 7. 阶段⑧⑨：GL 缩放 + 平面 1:1 —— 这条是拿花屏换的

日志实测：

```
GLOUT: 模式协商 VOUT_MODE=preferred → 2560x1440@60（auto，EDID 首选模式）
GLOUT: 屏幕 2560x1440@60 crtc=46 conn=38
GLOUT: target 2560x1440 -> 屏 2560x1440（DPU 0x 放大=0，GL 自己放大）
GLOUT: GL OpenGL ES 3.1 Mesa 22.3.6 / 屏 2560x1440 渲染 2560x1440 (GPU 放大)
GLOUT: 渲染器 Mali-G31 (Panfrost) (Panfrost)
```

即 **4K 源不会让屏切模式**：屏保持 2560x1440，GL 把 3840x1600（Sicario 的
2.39:1 宽幅；换成 2160 全高的片子同理）缩进 2560x1440 的目标，DPU 倍率 0x
（主平面 1:1 贴图）。判断用的是**面积**（`big = dw*dh > 1920*1088`），
跟片源宽高比无关。

`play.sh:1418-1450` 的注释是本案最重要的一手资料：

```
meson（S905X3/SM1）主平面做 1.33x 非整数放大时输出错切成 16x16 块状花屏。
GLOUT 探针是 ATOMIC_TEST_ONLY，只问内核"收不收 src!=dst"，内核收 —— 但
收不等于画对，它照收然后画错。所以"探针 OK"不能当"缩放可用"的证据。
同一部片：DPU 2x 放大(1920x1080→2560x1440) 花屏；切屏到 1920x1080 走 1:1
干净；mpv 软解 GL 整屏渲染也干净。
```

策略：

- **片源面积 < 屏面积**（1080p 等）→ 把**屏切到片源尺寸**走 1:1
  （`VOUT_FOLLOW=1`）。白名单 `VOUT_FOLLOW_MODES` 默认只有 `1920x1080`：
  2560x1440 是屏原样但 GL 整屏只有 15fps；1280x720 能设但每帧 atomic commit
  `-ENOMEM` 黑屏，都不进白名单。
- **4K 源（面积 ≥ 屏）** → 不触发切屏（`play.sh:1426`），屏 2560x1440，
  缩放交给 GL（GPU），DPU 0x。
- `auto_up()` 只允许**整数分之一**（`dw % pw == 0 && dh % ph == 0`）。
- **刷新率**：`glout.c:848` —— 4K 上不切 24Hz：切过去一格只有 41.7ms、
  零余量，一次抖动吞掉整帧且补不回来（121 实测 20.0fps、音画领先 6~13s）。
  判据 `big = dw*dh > 1920*1088` → `want_match = !big`；2560x1440 属 big，
  所以**留 60Hz**，23.90fps 不漂移，代价是 3:2 的轻微顿。
  `REFRESH_MATCH=1` 强制老逻辑。

---

## 8. 节奏与心跳（判断“有没有跟上”）

```
PACE: render_has_pace=0 fps=23.98 lead=0.0 drop_late=63ms fwd=0.0ms
HB t=10 au=247 got=245 out_nfree=8/8 capbusy=7/22 quiet=0.0 qmax=0.04 rec=0
HB t=60 au=1447 got=1445 out_nfree=8/8 capbusy=7/22 quiet=0.0 qmax=0.04 rec=0
PLAY: submit=1681 shown=1681 drop=0 abort=0 pending=0 miss=0 late=0(0.0ms) elapsed=70.04s -> 24.0 fps
SPLIT read=0.412s qbuf=0.259s dq=0.100s submit=11.546s poll=0.258s pump=0.001s sleep=57.538s(1676) frames=1682
SPLIT2 per-frame: read=0.24ms dq=0.06ms sub=6.86ms poll=0.15ms pump=0.00ms
PHASE feed=69.909s  active=70.059s  tail=0.150s  write=0.000s  eos=0
PERF decode=23.99 fps (1681 frames / 70.059s)
PERF feed=24.06 fps (1682 AUs / 69.909s)  wall=70.250s  e2e=23.94 fps  bitstream=0.62 MB/s
```

- `PACE`：片源 fps、预读 lead、晚帧阈值、前跳量。
- `HB`（每 ~10s）：`au`=已喂 AU、`got`=已出帧、`capbusy`=capture 占用
  （满 22 = 回收跟不上，本机上限是 22 不是 24，见 §4）、`qmax`=队列水位峰值、
  `rec`=重连次数。**`capbusy` 从头到尾一条直线 7/22 才叫健康**；
  漂移/触顶 = 回收端（GL 上屏或 fence）慢，不是解码慢。
- `PACE: 配速转兜底（声音停走）` = 音频没起（125 起播时 `aout` 报没有
  `/dev/snd/pcmC0D0p`），此时按视频帧兜底配速；插上声卡自动续。
- 三条口径互为印证：`sleep=57.5s` 占满 70s 的八成交给等节拍（`-re` 供流本来就
  24fps），`submit` 只 11.5s（6.86ms/帧），`decode=23.99 / e2e=23.94` 贴 23.98。
  也就是说 **4K HEVC 这条链在 125 上还有余量**，卡不住不是这里。

---

## 9. mpv 那条路（为什么不在链上）

`box-mpv.conf`（2026-11-17 实测）：

```ini
video-sync=audio
interpolation=no                  # 插帧 1080p 丢 13.2 帧/秒，负收益
drm-mode=2560x1440
drm-draw-surface-size=1920x1080   # Mali 只渲 1080p，主平面放大到 1440p
hwdec=no                          # 本机 mpv 0.40 只有 v4l2m2m-copy；
                                  # "v4l2m2m" 是无效值，mpv 静默回退软解
vo=gpu
gpu-context=drm
vd-lavc-dr=no                     # yes 会破坏直出，丢 21 帧/秒
```

同一段 4K HEVC 10bit 的硬指标：

| 链路 | 帧率 | 说明 |
|---|---|---|
| `play.sh` → V4L2 M2M → dmabuf → GLES3 | **23.76 fps**，drop=0 | 真零拷贝硬解 |
| mpv 软解（`hwdec=no`） | 6.06 fps | 唯一可用选项 |
| mpv `v4l2m2m-copy` | — | CPU 238%→92%，但 AV 每秒漂 0.016（≈58s/小时），长片必错位，弃用 |

所以 `mpvdebug.md` 的 “debug” 落在这里：**这台盒子上 mpv 调不出 4K HDR**，
它的价值是软解对照基线（判断“画面本来该是什么样”），不是播放通路。

---

## 10. 关键环境变量（`glout.c` / `v4l2hevc.c` 实际 getenv 名）

| 变量 | 默认 | 作用 |
|---|---|---|
| `RENDER` | `gl` | `gl` / `drm` / `auto` |
| `VOUT_MODE` | `preferred` | `gl` / 具体分辨率；4K 建议 `gl` |
| `VOUT_FOLLOW` | `1` | 小片源时切屏走 1:1 |
| `VOUT_FOLLOW_MODES` | `1920x1080` | 允许跟随的模式白名单 |
| `AVMODE` / `AVDEC` | 无 | 进程内 v4l2request 硬解（**仅 cedrus，125 不可用**） |
| `RAWMODE` / `RAWIN` | 由 `HW_DEC` | ffmpeg 硬解出 nv12 过管道 |
| `H264FIX` | 开 | H.264 强制去块，绕 16 行花屏 |
| `HDR` / `TM` | 自动 | tone mapping 开关 |
| `TM_TARGET` / `TM_SRC_PEAK` / `TM_KNEE` / `TM_SAT` / `TM_GAIN` | 200 / 元数据 / 0.70 / 1.00 / 0 | TM 曲线参数 |
| `TM_FULL` / `TMNOOP` / `TMDIAG` | — | TM 诊断与旁路 |
| `GL1PASS` | 0（两遍） | 单遍渲染，快但可能漏 TM |
| `TMDITHER` | 开 | 8bit 输出抖动 |
| `GLPIPE` / `GLFIN` / `PERF` | — | 上屏流水 / glFinish / 逐帧计时 |
| `CAPBUF` / `NBUF_OUT` / `HOLDREC` | 24 / 8 / 自动 | capture/out 队列深度、重画保持 |
| `SEEDDUP` | 开 | 首 AU 喂两遍，丢第一帧（防片头灰） |
| `REFRESH_MATCH` | 4K 上 0 | 强制按片源切刷新率 |
| `FPS` / `LEAD` / `SS` / `DUR` | 24 / 6 / 0 / 全片 | 节拍、预读、起播点、时长 |

---

## 11. 排障顺序（照抄，别猜）

```sh
tail -40 /tmp/play.log
grep -E "起播参数|链路|上屏|输出模式|GLOUT: target|DPU" /tmp/play.log
head -4 /sys/kernel/debug/dri/0/state     # 平面真实 fb/src/crtc
cat /tmp/vout-geo                          # 播放器落的几何事实
ps -eo pid,comm | awk '$2 ~ /^ffmpeg$|^v4l2hevc-aarch6$/'   # 别用 pkill -f
```

日志锚点 → 阶段：

| 日志 | 阶段 |
|---|---|
| `SPAWN: pid=…` / `链路：spawn` | ④ 起播 |
| `input: - (0.00 GB)`、`PREFETCH` | ④⑤ 走 stdin |
| `QUERYCAP: meson-vdec … NV12M`、`S_FMT`、`cap buffers=` | ⑤ 解码 |
| `EVENT SOURCE_CHANGE` / `DPB` | ⑤ 会话 |
| `RENDER: mode=gles tonemap=shader` | ⑥⑦ |
| `COLOR:` / `GLOUT: TM …` | ⑦ HDR |
| `GLOUT: target … -> 屏 …（DPU 0x 放大=0）` | ⑧⑨ |
| `HB … capbusy=24/24` | ⑤ 回收跟不上 |
| `UPSTREAM: 壳就地重连` | ④ http 断 |

**判花屏归属的第一刀**：看错块对齐。

- **16 / 4 行粒度对齐** → 解码层（H.264 先试 `H264FIX=1`；HEVC 查 `DPB`/`capbusy`）。
- **1~2px、不对齐宏块、只在缩放变化时出现** → 上屏层（§7 DPU 非整数放大、
  `auto_up` 整数分之一约束、out_fence 时序）。
- 结构对但颜色/亮度不对 → §6 TM 参数，或 `GL1PASS` 单遍漏 TM。

---

## 12. 附录：本次实录全文（`/tmp/play.log`，70s，2026-12-08 13:00）

唯一可信的对照基线。以后改任何一处（fence、GL 流水、cap 深度、TM），都拿这份
逐行比，别凭印象：

```
SEEK: 片长 70.0s，seek 会钳在片尾前
SPAWN: pid=10535 -ss 0.000
SPAWN: audio pid=10537 -ss 0.000
PREFETCH: 预读 8.0 MB（后台线程，read 不再压在上屏前）
aout: 起播时没有可用的声卡 /dev/snd/pcmC0D0p —— 先静默，插上自动续
AUDIO: 内建 aout 48000 Hz 2ch s16le（/tmp/play.afifo.10334）
input: - (0.00 GB)
SPS: 3840x1600
TX#1 BEGIN why=newstream level=L2 sess=0 budget=3000ms
QUERYCAP: meson-vdec / Amlogic Video Decoder caps=04204000 → 多平面(NV12M)
S_FMT OUT : 3840x1600 sizeimage=6295552 planes=1 (max AU 6291456)
S_FMT CAP : 3840x1600 pf=32314d4e planes=2 bpl=3840/3840 sizeimage=6160384/3080192
cap buffers=22 (mmap)
cap geom(mplane): 3840x1600 planes=2 bpl=3840 Y=6160384 C=3080192
dmabuf: buf0 fd=6/7（NV12M 两块，6160384+3080192）
out buffers=8
min_buffers_for_capture(DPB)=1
VDEC: 会话打开成功 3840x1600（cap=22 out=8）
TX#1 COMMIT why=newstream sess=0→1 317ms tries=1
GLOUT: 模式协商 VOUT_MODE=preferred → 2560x1440@60（auto，EDID 首选模式）
GLOUT: 屏幕 2560x1440@60 crtc=46 conn=38
GLOUT: PERF=0，不做逐帧 glFinish，draw 只反映建命令时间
GLOUT: atomic 上屏 plane=40 conn=38 in_fence=有 out_fence=有 (不等 flip)
GLOUT: target 2560x1440 -> 屏 2560x1440（DPU 0x 放大=0，GL 自己放大）
GLOUT: EGL native fence 不可用（改走 GL fence 一帧流水）
GLOUT: scanout 4 x 2560x1440 走 dma_heap（非连续页，不吃 CMA）
GLOUT: 上屏流水 开（本帧入队，交上一帧）（环深 4）
GLOUT: GL OpenGL ES 3.1 Mesa 22.3.6 / 屏 2560x1440 渲染 2560x1440 (GPU 放大)
GLOUT: 渲染器 Mali-G31 (Panfrost) (Panfrost)
RENDER: gl (caps hdr)
PACE: render_has_pace=0 fps=23.98 lead=0.0 drop_late=63ms fwd=0.0ms
RENDER: mode=gles tonemap=shader src=3840x1600
HB t=0 au=0 got=0 out_nfree=8/8 capbusy=0/22 quiet=0.0 qmax=0.00 rec=0
H264FIX: 开（去块被关掉的 H.264 强制启用去块，绕 meson-vdec 每 16 行 4 行的花屏；H264FIX=0 关）
G_FMT CAP : 3840x1600 cs=default xf=default enc=default q=default
EVENT SOURCE_CHANGE 3840x1600 (was 3840x1600, frames=0)
(same resolution, driver resumed)
first pixels: 10 10 10 10 10 10 10 10 10 10 10 10 10 10 10 10
COLOR: VUI=BT.2020/PQ/BT.2020NCL/limited 10bit (p=9 tf=16 mx=9 rng=0) | 峰值=4000 nits(SEI137 母版) 母版=4000/0.005 nits | V4L2=default/default/default/default（一致）
PACE: 配速转兜底（声音停走），锁存滞后 +43 ms
GLOUT: poly 误差 code=0.0341 gain=0.7715
GLOUT: TM on tf=PQ curve=1 enc=bt1886 peak=4000(sei) target=200 sat=0.90 knee=0.70
HB t=10 au=247 got=245 out_nfree=8/8 capbusy=7/22 quiet=0.0 qmax=0.04 rec=0
HB t=20 au=487 got=485 out_nfree=8/8 capbusy=7/22 quiet=0.0 qmax=0.04 rec=0
HB t=30 au=727 got=725 out_nfree=8/8 capbusy=7/22 quiet=0.0 qmax=0.04 rec=0
HB t=40 au=967 got=965 out_nfree=8/8 capbusy=7/22 quiet=0.0 qmax=0.04 rec=0
HB t=50 au=1207 got=1205 out_nfree=8/8 capbusy=7/22 quiet=0.0 qmax=0.04 rec=0
HB t=60 au=1447 got=1445 out_nfree=8/8 capbusy=7/22 quiet=0.0 qmax=0.04 rec=0
RESULT decoded=1682 / 1681 AUs, resets=0, 3840x1600
PLAY: renderer=gl screen=2560x1440@60 src=3840x1600 fps=23.98
PLAY: submit=1681 shown=1681 drop=0 abort=0 pending=0 miss=0 late=0(0.0ms) elapsed=70.04s -> 24.0 fps
PLAY: draw avg=0.00ms max=0.00ms swap=0.00s
SPLIT read=0.412s qbuf=0.259s dq=0.100s submit=11.546s poll=0.258s pump=0.001s sleep=57.538s(1676) frames=1682
SPLIT2 per-frame: read=0.24ms dq=0.06ms sub=6.86ms poll=0.15ms pump=0.00ms
PHASE feed=69.909s  active=70.059s  tail=0.150s  write=0.000s  eos=0
PERF decode=23.99 fps (1681 frames / 70.059s)
PERF feed=24.06 fps (1682 AUs / 69.909s)  wall=70.250s  e2e=23.94 fps  bitstream=0.62 MB/s
VDEC: 会话 #1 已关闭
```

配套 dmesg（同期唯一两条，均非致命）：

```
meson-vdec ff620000.video-decoder: Buffer 11 done but can't match offset (061DE0F6)
meson-vdec ff620000.video-decoder: fbc prealloc: 22 x 12032 KiB = 258 MiB before CAPTURE bufs
```

- `can't match offset`：驱动按 CAPTURE buffer 认领已解完的帧，一次对不上就丢这条
  完成通知（打印点在 `meson-vdec/vdec_helpers.c:400`）；本片出现 1 次，
  `decoded=1682 / 1681 AUs` 说明没丢内容。
- 这两条都是**建立会话时**打印的，跟花屏无关；别拿 dmesg 当花屏证据。

---

## 13. 一句话总结

`dav://` = play.sh 私有协议 → 翻译成带认证的 http → 125 上 `HW_DEC=0`，
4K 也走 `ffmpeg -c copy -f hevc -` 子进程供流 → 播放器 stdin 切 AU →
meson-vdec（V4L2 M2M / NV12M）硬解 → capture dmabuf 零拷贝成 GL 纹理 →
GL 在 2560x1440 上缩放 + shader tone mapping → DRM 主平面 1:1（DPU 0x）。
**mpv 不参与**；本机 mpv 没有可用硬解（软解 6fps），只当对照基线。

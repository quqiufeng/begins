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

## 13. 4K H.264 对照实录（`mida-040-4k.mp4`）2026-12-08 13:05

同一台 125、同一份二进制、同一个 `dav://` 起点，只换片源：

```sh
/opt/player/play.sh -d "/sata11-18072858035/av/新有菜/mida-040-4k.mp4" 0 65
```

| | Sicario（§12，HEVC HDR） | mida-040（本节，H.264 SDR） |
|---|---|---|
| 源 | 3840x**1600** 23.98fps | 3840x**2160** 29.97fps |
| 容器→裸流 | `-f hevc` | **`-f h264`**（`play.sh:1188-1189`） |
| 码率 | 0.62 MB/s | 1.44 MB/s（11 Mbps） |
| capture 池 | 22（fbc prealloc 先吃 258MiB） | **24**（2160 行反而给满） |
| capbusy | 7/22 直线 | 7/24 直线 |
| AU | decoded=1682 / 1681，resets=0 | decoded=1931 / **1949**，resets=0 |
| **上屏** | submit=1681 shown=1681 drop=0 | submit=**648** shown=**648**，落后丢帧 **1282 帧（66.42%）** |
| 实测吞吐 | e2e 23.94 fps | e2e 29.91 fps，但**实际显示 10.1 fps** |
| TM | `TM on` PQ 4000→200 | `TM off`（无元数据，peak=1000 兜底） |
| 画面 | 干净 | **满屏 8~10px 纯黑散点** |

**一条最容易读错的**：`PERF decode=29.95 fps / feed=30.56 / e2e=29.91` 全是正常值，
`PLAY: submit=648 … -> 10.1 fps` 才是真相。两者不矛盾 —— 解码一直在 30fps 满速跑，
只是**上屏只接了 10.1fps**，其余按 `drop_late=60ms` 判"落后"丢掉快进。
所以「fps 数字好看」不等于「画面跟得上」，必须看 `submit/shown` 与「落后丢帧」那行。

### 13.0 H.264 的播放路径与原理（实播 60s 的日志，不是读代码推的）

`/opt/player/play.sh -d "/sata11-18072858035/av/新有菜/mida-040-4k.mp4" 0 60`，2026-12-08 13:14。
这一节第一版是照源码推的、没跑片，推错了三处（末尾有对账表）；下面每一行都来自 `/tmp/play.log`。

```
play.sh: 链路：spawn（ffmpeg 是播放器的子进程，seek 就地跳）
play.sh: 起播参数：SRC=http://…:5005/sata11-18072858035/av/%E6%96%B0%E6%9C%89%E8%8F%9C/mida-040-4k.mp4
        SS=0 DUR=60 RAWMODE=0 PIPE=0 VOUT_MODE=preferred
play.sh: 开始：… 0s → 60s（60 秒），后端 gl
input: - (0.00 GB)                    ← 播放器 stdin 是**管道**，不是文件
H264: 3840x2160（ffprobe 结论）        ← play.sh 先 ffprobe，拿到 VWH 才拼 spawn 命令
TX#1 BEGIN why=newstream level=L2 sess=0 budget=3000ms
QUERYCAP: meson-vdec / Amlogic Video Decoder caps=04204000 → 支持非连续(NV12)
S_FMT OUT : 3840x2160 sizeimage=6295552 planes=1 (max AU 6291456)
S_FMT CAP : 3840x2160 pf=32314d4e planes=2 bpl=3840/3840 sizeimage=8323072/4161536
cap buffers=24 (mmap)   out buffers=8   min_buffers_for_capture(DPB)=1
TX#1 COMMIT why=newstream sess=0→1 291ms tries=1
RENDER: gl (caps hdr)
RENDER: mode=gles tonemap=shader src=3840x2160
H264FIX: 开（去块被关掉的 H.264 强制启用去块，绕 meson-vdec 每 16 行 4 行的花屏；H264FIX=0 关）
first pixels: 00 ff 00 5e 00 ff 00 90 ff ff 00 00 ff 00 ff 00
COLOR: 无色彩标记，回退隐式（影视内容按 1000nits，HDR 开关 HDR=，色彩按 709 近似）
GLOUT: TM off tf=未标(PQ兜底) curve=1 enc=bt1886 peak=1000(默认) target=200 sat=1.00 knee=0.70
GLOUT: target 2560x1440 -> 屏 2560x1440（DPU 0x 放大=0，GL 自己放大）
GLOUT: scanout 4 x 2560x1440 走 dma_heap（非连续页，不吃 CMA）
GLOUT: atomic 上屏 plane=40 conn=38 in_fence=有 out_fence=有 (不等 flip)
GLOUT: 上屏流水 开（本帧入队，交上一帧）（环深 4）
GLOUT: GL OpenGL ES 3.1 Mesa 22.3.6 / 屏 2560x1440 渲染 2560x1440 (GPU 放大)
GLOUT: 渲染器 Mali-G31 (Panfrost)
HB t=10 au=335 got=301 out_nfree=8/8 capbusy=7/24 quiet=0.0 qmax=0.11 rec=0
RESULT decoded=1800 / 1799 AUs, resets=0, 3840x2160
PLAY: submit=735 shown=735 drop=0 abort=0 pending=0 miss=0 late=0(0.0ms) elapsed=59.92s -> 12.3 fps
PLAY: 落后丢帧 1064 帧（阈值 60ms），59.14%
SPLIT read=33.844s qbuf=1.462s dq=0.053s submit=17.212s poll=1.045s pump=0.001s sleep=1.513s(78) frames=1800
SPLIT2 per-frame: read=18.80ms dq=0.03ms sub=9.56ms poll=0.58ms pump=0.00ms
PHASE feed=58.837s active=60.007s tail=0.150s eos=0
PERF decode=29.98 fps (1799 frames / 60.007s) feed=30.59 fps e2e=29.88 fps bitstream=1.37 MB/s
```

**照着日志走一遍链路**（括号里是日志里能对上的行）：

| # | 发生在哪 | 日志证据 | H.264 vs HEVC |
|---|---|---|---|
| ① | `play.sh` 把 `dav://` 拼成 `http://user:pass@ip:port/路径`，`resolve_src()` `:433` / `dav_url()` `:414` | `起播参数：SRC=http://…` | 无差别 |
| ② | ffprobe 拿编码和分辨率 → `VF`/`VWH`（`:1188-1189`）→ `CODEC=h264` | `H264: 3840x2160（ffprobe 结论）` | **`-f h264` 而不是 `-f hevc`** |
| ③ | 起 ffmpeg 当**子进程**：`ffmpeg -re -ss {SS} … -i $SRC -map 0:v:0 -c:v copy -f h264 -` | `链路：spawn（ffmpeg 是播放器的子进程…）` | 只差 `-f h264` |
| ④ | 播放器从 stdin 收裸流，`input: -` | `input: - (0.00 GB)` | 无差别 |
| ⑤ | 认编码 → `g_h264=1`（`v4l2hevc.c:5652`，没给 `CODEC` 时 `:5663` 自己认首个 NAL） | `RENDER: … src=3840x2160` 之前的 `H264:` | 换实现 1：SPS 解析 |
| ⑥ | V4L2 会议话：`QUERYCAP`→`S_FMT`→`cap buffers=24`/`out buffers=8`→`TX#1 COMMIT` | 见上方五行 | 无差别（同一套 request API） |
| ⑦ | 每切出一个 AU 先过 `au_deblock_fix()`（`v4l2hevc.c:6165`）→ `h264fix_au()` | `H264FIX: 开（…）` | **换实现 2：只改 slice 头 3 bit，把「去块关」强制打开**，不解宏块、不动像素 |
| ⑧ | `qbuf_au()` 喂驱动；首帧 `g_seed_dup` 连喂两遍 | `decoded=1800 / 1799 AUs`（多出来的 1 就是 seed 那份） | 无差别 |
| ⑨ | meson-vdec 硬解 → 24 张 NV12 dmabuf（`capbusy=7/24` 恒定） | `dmabuf: buf0 fd=6/7（NV12 两组，8323072+4161536）` | 换实现 3：`codec_h264.c` 参考帧槽 |
| ⑩ | GL 导入 dmabuf → 放大到 2560x1440 → 4 环上屏流水 → DRM atomic PageFlip | `scanout 4 x 2560x1440 走 dma_heap`、`上屏流水 开（环深 4）` | **完全共用**（含 `glout.c:856` 那个 4K 分支） |

**125 上不存在的一环**：`HW_DEC=0`（`play.sh:81` 初值，探到 `MEDIA_DEV` 才置 1）→ `RAWMODE=0`
→ `AVMODE` 整段不执行，`avdec.c` 根本不参与；日志里也确实没有 AV 相关行。而 `avdec.c:82`
只支持 `AV_HWDEVICE_TYPE_V4L2REQUEST`，125 强设 AVMODE 只会报错。

**这次日志里最该看的一行不是花屏，是 SPLIT**：

```
read=18.80ms   sub=9.56ms   dq=0.03ms   poll=0.58ms   →  合计 ≈ 28.97ms
```

30fps 的预算是 33.3ms，只剩 4ms 余量；`SPLIT read=33.844s` 占了 60s 里的 56%——**读裸流是大头，
不是解码**（decode=29.98fps 稳稳满速）。所以「花屏」和「只有 12.3fps」是**两件独立的事**：
掉帧卡在 read（网络+ffmpeg 管道，本片 1.37 MB/s 是 Sicario 的 2.2 倍），花屏卡在 GL/上屏。

**上一版（读代码推的、没播）错在哪**：

| 我写的 | 日志实际 |
|---|---|
| `play.sh` 会打「编码：h264（ffmpeg -f h264）3840 2160」 | **没有这行**；实际是播放器打 `H264: 3840x2160（ffprobe 结论）` |
| tonemap 没说清在哪做 | `RENDER: mode=gles tonemap=shader` —— TM 在 **GL shader** 里；但本片无元数据，`GLOUT: TM off … peak=1000(默认)` 实际没做 |
| 只写「GL 采样 dmabuf，无 memcpy」 | 漏了上屏侧：`scanout 4 x 2560x1440 走 dma_heap（非连续页，不吃 CMA）` + 4 环流水 |

### 13.1 这次的时间都花在哪

```
SPLIT read=39.020s qbuf=1.542s dq=0.031s submit=15.825s poll=1.088s pump=0.000s sleep=0.842s(44) frames=1931
SPLIT2 per-frame: read=20.01ms dq=0.02ms sub=8.20ms poll=0.56ms pump=0.00ms
PHASE feed=63.812s  active=64.431s  tail=0.057s  write=0.000s  eos=0
```

- `read=20.01ms/帧` 占掉 39s：**管道读**是最大头（ffmpeg 供流 + NAS 取流），
  对比 HEVC 那次 `read=0.24ms`，差 80 倍。4K H.264 11Mbps 的裸流给得慢，
  这就是 29.97fps 片源在本机必须丢帧的上游原因之一。
- `submit=8.20ms/帧`（HEVC 6.86ms）：多出来的 1.3ms 是 2160 比 1600 多 35% 像素。
- `sleep=0.842s` 只睡了 44 次 —— 节拍完全没在等，是在**追**（HEVC 那次 sleep=57.5s/1676 次）。

### 13.2 花屏的几何特征（抓真帧量出来的，不是眼睛看）

`grabplane` 抓两帧 BGRA 落盘后逐像素统计（脚本思路记在 §13.4）：

```
f1: 黑像素 2.148%  连通块 806 个，尺寸 top: (9,9)x68 (8,9)x50 (9,10)x29 (8,8)x25 (10,9)x22
    起点 x mod 16: 6/11/1/7/2/14…（均匀，无对齐）
    起点 y mod 16: 9/7/8/3/6/12…（均匀，无对齐）
f2: 黑像素 0.833%  尺寸 top: (10,10)x1023 (9,x)…   两帧块位置不重叠
```

判读：

- **尺寸集中在 8~10px 见方**，屏是 2560 宽、源 3840，缩放比正好 2/3 →
  换算回源坐标 ≈ **12~15px**。既不是 16x16 宏块（屏上该是 10.67px 且落在
  10.67 的整数倍），也不是 4x4 变换块（屏上 2.67px）。
- **起点 mod 16 完全均匀** → 不可能是宏块/切片边界的对齐错误。
- 两帧黑块位置不重叠、数量随画面内容变（2.1% vs 0.8%）→ 跟着**内容**走，
  不是固定位置的坏 tile / 坏缓冲。

结论：这**不是**解码器写错块（那会跟宏块网格对齐），和 `v4l2hevc.c:4160` 那段
注释描述的现象是同一个 —— 注释原话「亮块里出现死黑点」，判读也是
**黑点逐帧位置不重叠、不是整 16x16 块 → 不是缓冲没写完，是 GL 还在采样、
vdec 已把下一帧写进同一张 dmabuf**。本次实测（8x8 连通块、起点 mod 16 均匀、
两帧不重叠）与那条注释的定性**完全吻合**，不用再找第三个解释。

### 13.2b 关键：跑的就是"已知最优档"，仍然花

`v4l2hevc.c:4184-4193` 已经量过这片源的三档（口径是「亮块里出现死黑点的 8x8 块占比」，
比本节的「整屏纯黑像素占比」更严）：

```
HOLDREC=0 / CAPBUF=20   → 峰值 8.44%，满屏雪花状黑点
HOLDREC=3 / CAPBUF=20   → 1.5%~3%，用户报的「花屏」
HOLDREC=6 / CAPBUF=24   → 峰值 0.23%（桌面底噪 0%）
```

而本次起播日志证明**自动档已经顶到 6/24**：

```
cap buffers=24 (mmap)              # NBUF_CAP 默认 20，>2048x1200 才加深到 24（:1117）
HB t=61 … capbusy=7/24             # 7 = 持有 6 + 在飞 1，即 HOLDREC 自动档=6（:4204）
```

`HOLDREC()` 的自动档就是 `w*h > 2048*1200 ? 6 : 3`。所以：

- **本次画面花 ≠ 配置没调对，而是 6/24 这档对这片源不够。** 之前 0.23% 那次
  是同一份代码同一片源量出来的，本次整屏口径 2.1%/0.8% —— 口径不能直接比，
  但「肉眼满屏黑点」这件事说明**在 29.97fps 下 6 张的余量被吃掉了**。
- 注释里「HOLDREC=8 不能用于 4K」那条结论，实测条件是 **CAPBUF=20**
  （压 8 张后 capbusy 卡 9/20、画面冻结）。现在池子是 24，8 张持有后仍有
  `24-8-8(inflight)=8` 张可转 —— **口径变了，那条禁令没在新池子上重测过**，
  这是下一步唯一该做的实验（`CAPBUF=24 HOLDREC=8`），不是继续找新解释。

### 13.3 与 HEVC 的分叉点（改哪里才可能有用）

同一条 `glout.c` 路径下 HEVC 干净、H.264 花，差异只剩三处：

1. **codec 本身 —— 已可排除**。H.264 只多走一个 `h264fix.c`
   （`v4l2hevc.c:1580-1630`、`h264fix_au()` `h264fix.c:544`，只改 slice 头 3 bit，
   不解宏块），当前 `H264FIX: 开`。`v4l2hevc.c:4168` 注释早写过「同一段解码输出
   dump 出来与软解逐帧一致 → 坏的不是解码，是上屏」，本节的几何特征也对不上宏块网格。
   `H264_MAX_REF_SLOTS=4`（`meson-vdec/codec_h264.c:43`）这类只在花屏**对齐到宏块**
   时才该怀疑，本次不满足。
2. **上屏竞态（真凶方向）**：`HOLDREC=6` 在 23.98fps 的 HEVC 上够用，
   到 29.97fps 的 2160 行就不够 —— 每帧 GL 采样 + 只接 10.1fps 的节拍畸变，
   把「GL 采样中 dmabuf 被覆写」的窗口拉长。**唯一该做的实验是
   `CAPBUF=24 HOLDREC=8`**（理由见 §13.2b 末条：8 的旧禁令是在 20 池下测的）。
3. **TM 关着**：`TM off` 说明这次连 tone map 分支都没走，`poly gain=0.0000`。
   所以本片花屏与 §6 的 TM 曲线**无关**，别再往那儿找。

### 13.4 本次用到的抓帧与统计（可复现）

```sh
# 盒上抓一帧 scanout（不带参数就写 /tmp/plane.raw，带参数写自定义路径；必须在 /tmp 下跑）
cd /tmp && /opt/drm/grabplane-aarch64          # → /tmp/plane.raw, 2560*1440*4 = 14745600 B
ffmpeg -f rawvideo -pix_fmt bgra -s 2560x1440 -i plane.raw -frames:v 1 \
       -vf format=rgb24 -y f.png               # 必须 format=rgb24，alpha=0 否则白屏
```

统计脚本要求：**纯黑判据 <8（BGRA 三通道都算）**，先做 4 邻域连通域，再按
`(w,h)` 分组；同时统计起点 `x mod 16` / `y mod 16` 的分布 —— 均匀=不对齐=不是宏块，
这一步比看截图可靠，也省得反复抓帧。

三条必须遵守的现场纪律（都踩过）：

- **一帧完全不动 = 抓到桌面/播放失败**，该次结果作废（`tools/probe5.sh` 已内置）。
- `grabplane` 抓不到要 `rc=$?` 显式判：`open: No such file or directory` = 播放器
  已退出（本片 65s 到点自然结束），不是抓帧工具坏了。
- `/tmp` 是 1.9G tmpfs，两帧 BGRA 就 29MB；抓帧前先清，否则静默失败或复制到旧图。

---

## 14. 一句话总结

`dav://` = play.sh 私有协议 → 翻译成带认证的 http → 125 上 `HW_DEC=0`，
4K 也走 `ffmpeg -c copy -f hevc -` 子进程供流 → 播放器 stdin 切 AU →
meson-vdec（V4L2 M2M / NV12M）硬解 → capture dmabuf 零拷贝成 GL 纹理 →
GL 在 2560x1440 上缩放 + shader tone mapping → DRM 主平面 1:1（DPU 0x）。
**mpv 不参与**；本机 mpv 没有可用硬解（软解 6fps），只当对照基线。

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

### 13.5 正常 vs 花屏：逐项对照总表（同机、同二进制、同 `dav://` 起点）

两次都是 125、同一份 `v4l2hevc-aarch64`、同一个 `play.sh`，只换片源：

```sh
# 正常
/opt/player/play.sh -d "/sata11-18072858035/Sicario.2015.BluRay.2160p.TrueHD.Atmos.7.1.x265.10bit.HDR-ALT.mkv" 0 70
# 花屏
/opt/player/play.sh -d "/sata11-18072858035/av/新有菜/mida-040-4k.mp4" 0 60
```

差异分四组。**只有第 3 组能解释花屏**；第 1 组是伴随变量，第 2 组已排除，第 4 组无关。

#### 第 1 组：片源本身（伴随差异，不是原因）

| 维度 | Sicario（干净） | mida-040（花） |
|---|---|---|
| 编码 | HEVC 10bit HDR10（PQ + SEI 4000nits） | H.264 8bit SDR（无元数据） |
| 裸流封装 | `-f hevc` | `-f h264`（`play.sh:1188-1189`） |
| 分辨率 | 3840x**1600** | 3840x**2160**（像素多 35%） |
| 帧率 | 23.98（每帧预算 41.7ms） | 29.97（每帧预算 **33.3ms**） |
| 码率 | 0.62 MB/s | 1.37~1.44 MB/s（约 2.2 倍） |
| SIZEIMAGE Y/C | 6160384 / 3080192 | 8323072 / 4161536 |

**一个反直觉的点**：第二次比第一次重，但 capture 池反而**更大**（24 > 22，fbc prealloc 吃 258MiB 后剩的给满了）。所以“第二次资源更紧”这个假设不成立，别再往这儿找。

#### 第 2 组：解码侧（两边都干净，已排除）

| | Sicario | mida-040 |
|---|---|---|
| decoded | 1682 / 1681，`resets=0` | 1800 / 1799，`resets=0` |
| capbusy | 7/22 全程直线 | 7/24 全程直线 |
| 额外路径 | 无 | `H264FIX: 开` + `H264_MAX_REF_SLOTS=4` |
| decode 吞吐 | 23.99 fps | **29.98 fps（满速）** |

两边 `decoded` 都只比 AU 数多 1（首帧 `g_seed_dup` 连喂两遍），`resets=0` 一次没重建会话，`capbusy` 全程不动。H.264 多走的两条（`h264fix_au()` 只改 slice 头 3 bit、参考帧槽只管内存布局）都不碰像素。**解码器在花屏这次是全速且稳定工作的，可以彻底划掉了。**

#### 第 3 组：上屏节拍（关键差异，真凶就在这儿）

| | Sicario | mida-040 |
|---|---|---|
| submit / shown / drop | 1681 / 1681 / **0** | 735 / 735 / 落后丢 **1064（59.14%）** |
| 实际显示 | **24.0 fps** | **12.3 fps** |
| sleep | 57.538s / **1676 次**（在按节拍等） | 0.842s / **44 次**（在追） |
| SPLIT2 `read` | **0.24ms**/帧 | **18.80ms**/帧（**78 倍**） |
| SPLIT2 `sub` | 6.86ms | 9.56ms |
| 主导耗时 | submit 11.5s | **read 33.8s（占 60s 的 56%）** |
| 是否顶到自动档 | — | 是：`capbusy=7/24` = `HOLDREC` 自动档 6 |

读这张表要抓两点：

1. **`sub 6.86→9.56ms` 涨 1.3ms 是合理的**（2160 比 1600 多 35% 像素），解释不了花屏。
2. **`read 0.24→18.80ms` 涨 78 倍，而码率只涨 2.2 倍 —— 全表唯一“输入输出不成比例”的一项。**
   而且第二次日志里 `grep -c PREFETCH` = **0**（连 `SPAWN: pid=` / `SPS:` 都没有），
   第一次则是 `PREFETCH: 预读 8.0 MB（后台线程，read 不再压在上屏前）`。
   两份日志都声称 spawn 模式（`play.sh` 自己也打了 `链路：spawn…`），**但预读线程这次没出来**。

   这一条决定后面怎么改：如果 `PREFETCH` 真没启动，那 12.3fps 是**供流路径退化**，
   不是「4K H.264 太重」。验证只需跑 15 秒抓起始 20 行，不改任何东西：

   ```sh
   /opt/player/play.sh -d "<mida-040 路径>" 0 15 && sleep 1 && head -20 /tmp/play.log
   ```

#### 第 4 组：色彩与呈现（无关，别往 TM 找）

| | Sicario | mida-040 |
|---|---|---|
| COLOR | VUI=BT.2020/PQ/10bit，峰值 4000(SEI) | 无标记，回退 709 / 1000 兜底 |
| TM | `TM on tf=PQ curve=1 peak=4000 target=200 sat=0.90` | `TM off`，`poly gain=0.0000` |
| 花屏形态 | 无 | 8~10px 纯黑散点，2.1% / 0.8%，起点 mod16 均匀、两帧不重叠 |

第二次连 tone map 分支都没进（`TM off`），所以本片花屏与 §6 的曲线、`poly` 拟合、LUT 全无关系。

#### 合起来读

- **“23.98fps/1600 行”对“29.97fps/2160 行”**：同样的 6 张持有余量、同一条 GL 路径，
  帧间隔从 41.7ms 压到 33.3ms，**GL 采样 dmabuf 的窗口被压穿** → 8~10px 黑点满屏。
  这与 §13.2 的几何特征（不对齐宏块网格、两帧不重叠）和 `v4l2hevc.c:4160` 注释
  「亮块里出现死黑点」完全吻合，不需要第三个解释。
- **配置没顶满是伪命题**：这次跑的就是自动最优档 `HOLDREC=6 / CAPBUF=24`（§13.2b）。
  6 张对 23.98fps 够、对 29.97fps 不够，这才是分叉点。
  唯一该做的实验仍是 `CAPBUF=24 HOLDREC=8`（8 的旧禁令是在 20 池上测的，口径已变）。
- **12.3fps 丢 59% 是另一件事**，卡在 read + `PREFETCH` 缺失，与花屏互相独立，
  不要在修花屏时被这个数字带跑。

---

## 14. 一句话总结

`dav://` = play.sh 私有协议 → 翻译成带认证的 http → 125 上 `HW_DEC=0`，
4K 也走 `ffmpeg -c copy -f hevc -` 子进程供流 → 播放器 stdin 切 AU →
meson-vdec（V4L2 M2M / NV12M）硬解 → capture dmabuf 零拷贝成 GL 纹理 →
GL 在 2560x1440 上缩放 + shader tone mapping → DRM 主平面 1:1（DPU 0x）。
**mpv 不参与**；本机 mpv 没有可用硬解（软解 6fps），只当对照基线。

---

## 15. 12-07 → 12-08 这两天改了些什么（按 commit 落点，不是按记忆）

这两天**写出来的** commit 共 **26 个**（12-07 十二个、12-08 十四个），分五摊。
最后附「盒上到底跑的是哪一版」和「这些改动与花屏的关系」。

> 计数口径先讲清楚，免得日后对不上：`git log --since='2026-12-07'` 按 **committer 时间**会数出 **93** 个，
> 多出来的 67 个是 `12-07 01:12` **一次性批量落库**的旧工作（author date 分别落在 12-04 的 24 个、
> 12-05 的 10 个、12-06 的 33 个），属于历史重放，不是这两天新做的。下表按 **author date** 排。

### 15.1 解码与上屏（`hevcdec/` —— 花屏主战场，12 个）

| 时间 | commit | 文件 | 改了什么 |
|---|---|---|---|
| 12-07 00:44 | `35f288c` | `v4l2hevc.c` | 转义缓冲按本 AU 的 **1.5n** 判容量，弃用 `n+64`。旧判据让每个“比历史最大更大”的 AU（换镜头的 IDR）够不着 1.5n → `FXOVER` 整段退回 → 大 IDR 不做去块，当场花屏。 |
| 12-07 00:44 | `5d783bd` | `glout.c` `h264fix.c` `v4l2hevc.c` | 补齐排障开关：`CAPDBG` 窗口 / 延迟回收 / 落盘连续帧 / 预热默认关。 |
| 12-07 01:11 | `580f5de` | `v4l2hevc.c` | `CAPDBG` 读 dma-buf 前先 `sync`；探针不可信时只报元数据（防假证据）。 |
| 12-07 20:49 | `bc78784` | `v4l2hevc.c` | 预热首帧**默认开** —— 片头几秒灰是按参考帧级联的。 |
| 12-07 22:04 | `cd6a15a` | `v4l2hevc.c` | seek 在**原 fd 上换流**，不再拆会话 —— 4K 快进漏 CMA 卡死的根治点。 |
| 12-07 22:13 | `cbe2cd6` | `v4l2hevc.c` | **码流后台预读 8MB** —— 把 NAS 读延迟挪出上屏前的关键路径。 |
| 12-07 23:02 | `cc8e6bd` | `h264fix.c` | 按参考帧**逐个**解析 `pred_weight_table`，不再改坏多参考帧码流。 |
| 12-08 00:40 | `6bf5bcd` | `h264fix.c` | 整帧 slice 判定一致才改，**半个都不改**。 |
| 12-08 00:46 | `87d2245` | `glout.c` | 刷新率匹配不再选隔行模式（1080i60 冒充 29.97fps 抢走 1080p30）。 |
| 12-08 07:39 | `a9f8486` | `v4l2hevc.c` | `HOLDREC` 默认 3，修上屏 16 行宏块带花屏。 |
| 12-08 13:03 | `9af0efe` | `glout.c` | 上屏两处硬伤：**等 `OUT_FENCE` 再重画**（`sb_wait_done`）、`pass1` 必须整除才交给 DPU。 |
| 12-08 13:03 | `7580a3d` | `v4l2hevc.c` | 4K 回收延迟按**像素数**自动取值（→`HOLDREC=6`），capture 池加深到 **24**。 |

### 15.2 播放脚本（`desktop/deploy/play.sh`，5 个）

| 时间 | commit | 改了什么 |
|---|---|---|
| 12-07 01:08 | `17b3f0c` | 起播 **2.6s→1.2s**：探测扔后台、声卡混音提前、字幕扫描去掉逐文件 fork。 |
| 12-07 22:40 | `df4f771` | 起播前确认本轮开机真放过电，哑了就补一次（顺带 `audio-ensure.sh`/`music.sh`/`deploy-opt.sh`）。 |
| 12-08 00:40 | `07934ae` | 输出模式默认不再跟着片源切（`VOUT_FOLLOW` 默认 0）。 |
| 12-08 00:43 | `8606e34` | **Revert 上面那条**（3 分钟后自我推翻，净效果为零，只留个来回）。 |
| 12-08 07:39 | `2f3e7ba` | 起播不再被音频复位拖死；**宽高探测加 ffprobe 兜底** —— 也就是本次日志里那行 `H264: 3840x2160（ffprobe 结论）` 的来源。 |

### 15.3 音频 / USB 声卡（`desktop/deploy/`，3 个）

| 时间 | commit | 改了什么 |
|---|---|---|
| 12-07 22:19 | `49f5fc9` | 运行期看护 USB 声卡：掉了自己断电重枚举（service + timer + 96 rules）。 |
| 12-07 22:40 | `9ebd2f1` | 复位改**断根口** —— 外接 hub 上 `disable` 不断 VBUS，得动根口。 |
| 12-08 07:39 | `8ee5e9c` | 声卡不在时**退避重试**，且绝不掐掉挂 HID 的端口。 |
| 12-08 14:55 | （未提交，见 §18） | **`*-port*/disable` 在本内核不存在，原来两条断电路径全是空转**；改为根 hub 解绑/回绑，并修 `cards()` 认错卡、`carries_hid()` 目录反推两个真 bug。 |

### 15.4 键鼠 / 桌面（1 个）

| 时间 | commit | 改了什么 |
|---|---|---|
| 12-07 20:57 | `83ffd99` | `keybord` 用 **DRM master** 判 app 真在前台，不再只看 socket 通（`apps/player.lua` `apps/reader.lua` `proc.lua`）。 |

### 15.5 工具与文档（5 个）

| 时间 | commit | 改了什么 |
|---|---|---|
| 12-08 07:39 | `1a583bd` | 「抓播放中真实画面帧」的方法与四个坑（`docs/playback.md`、`docs/x98h-AGENTS.md`）。 |
| 12-08 08:23 | `bd2f7ff` | ffprobe 在盒上跑不起来 —— 补做 `fmod` shim，deploy 独立比对它。 |
| 12-08 13:03 | `7457c9e` | `mpvdebug.md` 换成 Sicario 4K HEVC 真日志，**作废那份 H.264 SDR 的假证据**。 |
| 12-08 13:03 | `dd2b505` | 三个脚本：`tools/probe5.sh`（抓帧评分）、`tools/probe6.sh`（驱动 dyndbg）、`tools/stopplay.sh`（按 comm 精确杀）。 |
| 12-08 13:15 | `4daa0e5` | 本文 §13.0 换成 mida-040 **实播 60s** 的真日志（上一版是读代码推的，推错三处）。 |

### 15.6 盒（125）上跑的是哪一版

```
125:/opt/drm/v4l2hevc-aarch64   19012688 B  12-08 12:44  md5 ca6bbcc6…（strip 过）
本地 hevcdec/v4l2hevc-aarch64   20212368 B  12-08 11:40  md5 607b97dc…（未 strip）
125:/opt/player/play.sh          111329 B  12-08 08:14  = 本地同大小同时间
125: uname -r → 7.2.12-x88-sm1
```

- 源码 `glout.c` 11:28、`v4l2hevc.c` 11:39 都**早于** 12:44 那次构建，
  所以盒上这版**包含** `9af0efe`（等 OUT_FENCE）+ `7580a3d`（HOLDREC=6 / CAPBUF=24）。
- 两个 md5 不同是 strip 造成的，不是两份代码；比 md5 要拿 strip 后的比。
- `play.sh` 两边一字不差，所以 §13 那次实播跑的脚本就是仓库里这份。

### 15.7 这批改动与花屏的关系（别自己骗自己）

针对花屏这两天一共动了 **6 处**：`35f288c`（1.5n 容量）、`cc8e6bd` + `6bf5bcd`
（h264fix 逐参考帧 / 整帧一致）、`a9f8486`（HOLDREC=3）、`7580a3d`（自动档 6 / 池 24）、
`9af0efe`（等 OUT_FENCE）。

**结论必须直说：全部已生效，花屏仍在。** 本次实播日志逐条验证：
`H264FIX: 开` 无 `DEGRADED`、`capbusy=7/24` 顶到自动档、`out_fence=有`、
`resets=0`、`decoded=1800/1799`。所以这 6 处**都不是本次 4K H.264 花屏的解法**，
它们解决的是各自的旧毛病（换镜头 IDR 不修、多参考帧改坏、16 行宏块带、上屏采样竞态）。
真凶方向回到 §13.5 第 3 组：**29.97fps + 2160 行把 GL 采样窗口压穿**。

> **⚠ 2026-12-08 14:11 更正：上面这句「真凶方向」已作废，见 §16.0。**
> `glout.c` 对 codec 一无所知（4 处命中全在注释里，无一处按 codec 分支），
> HEVC 与 H.264 走的是完全相同的 `big` / `auto_up()=0` / GL 放大路径，
> 因此该差异不可能由上屏路径产生。当前唯一站得住的嫌疑见 §16.4。

另一条被这次日志挂上的嫌疑：`cbe2cd6` 的那个 8MB 后台预读，
本次 `grep -c PREFETCH` = **0**，`read` 因此从 0.24ms 涨到 18.80ms/帧。
它属于“12.3fps 丢 59%”那条线，与花屏独立，但同样没解决 —— 值得单独查。

---

## 16. 待办清单（2026-12-08 14:11）

### 16.0 先更正 §15.7 的结论（否则本文自相矛盾）

§15.7 末尾那句「真凶方向回到 §13.5 第 3 组：**29.97fps + 2160 行把 GL 采样窗口压穿**」
**已作废**。理由：`hevcdec/glout.c` 对 codec 一无所知 ——

```
$ grep -nci 'h264|hevc|codec' hevcdec/glout.c   → 4
$ grep -ni  'h264|hevc|codec' hevcdec/glout.c   → 4 处全是注释（指称 v4l2hevc.c 文件名）
```

**没有一处按 codec 分支**。两条片源在 `glout.c` 里的每一项判断都相同：

| | Sicario HEVC 3840x1600 | mida H.264 3840x2160 |
|---|---|---|
| `big`（`:856`） | 真 | 真 |
| `p1_size` | 1920x800 | 1920x1088 |
| `auto_up()` | 0 | 0 |
| DPU 放大 | 关 | 关 |

所以「HEVC 干净、H.264 花」**这个差异不可能由上屏路径产生**——上屏代码对两者执行的动作完全一样。
`9af0efe`（等 OUT_FENCE）、`7580a3d` / `a9f8486`（HOLDREC）全在这条共享路径上，
从结构上就修不了一个只在 H.264 出现的现象。这不是补丁质量不够，是位置选错了。

### 16.1 未修的事实（不要再看成已修）

> **2026-12-08 14:28 补注：本节结论已作废，花屏已修，见 §17。**
> 根因是 `v4l2hevc.c` 的 `cap_fill_black()`（CPU 刷黑 vdec 产出 dmabuf），
> 与本节推测的「GL 采样窗口 / 上屏节拍」完全无关。本节保留原文，是因为下面
> 「验收标尺必须先立起来」这条方法性教训是对的，而当时给的尺子仍然是错的
> （花点不是宏块、不在 16px 网格上，用解码器健康度去验注定瞎）。

**4K H.264（`mida-040-4k.mp4`）花屏依旧存在，没有修好。**（← 已过时）

此前几次汇报「修好了」的依据是 `decoded=1800/1799`、`resets=0`、`capbusy` 平、`out_fence=有` ——
这些**全是解码器健康度**，与「屏上有没有点」之间从未建立过对应关系。
用一把永远不报警的尺子验收，必然次次「修好」。**验收标尺必须先立起来。**

另两条力度要下调的旧结论：
- 「硬解 vs 软解 0 差异」只在 `ss20` 起的 24 帧成立，**从未确认那 24 帧里含花屏帧**，
  故「解码器清白」不能外推到花屏段。
- 「Sicario vs mida」不是对照实验：编码、行数（1600 vs 2160）、帧率（23.98 vs 29.97）、
  码率（差一倍多）四个变量同时变。

### 16.2 改哪一层要不要编内核（判据是盒上实际配置）

```
125: zcat /proc/config.gz | grep MESON_VDEC
→ CONFIG_VIDEO_MESON_VDEC=y        # 内建进 Image，不是模块
```

| 改哪一层 | 文件 | 要不要编内核 | 代价 |
|---|---|---|---|
| 播放器 / 上屏 | `hevcdec/*.c` | **不用** | `make CROSS=1` + strip + scp，1~2 min |
| 码流修补 | `hevcdec/h264fix.c` | **不用** | 同上 |
| 驱动 | `meson-vdec/*.c` | **必须编**（`=y`） | 重编 Image + 推单槽 `/boot` + 重启 |

**风险**：123/125 是单槽 `Image`、`boot.cmd` 写死无菜单，起不来只能拆卡救。
到这一步必须停下来等人点头，不自行推送。

### 16.3 已排除的两条嫌疑（省掉重复劳动）

1. **`h264fix` 实现是对的，不是花屏源。**
   `'010'→'111'` 是**等长 3bit**改写（idc=0 占 1bit + alpha/beta 各 1bit），
   改完立刻重新解析自证（`i2==0 && l2==1 && p2==pos`），不成立就退回原样；
   外层还有整帧一致性门槛（`nsl != nidc1` 则一个字节都不碰）。
   注：`H264FIX=0` 塞进 `play.sh` 是错误方案——这段本来就只在 `g_h264` 下生效，
   全局设 0 等于永久废掉 H.264 去块，属于「关掉病历冒充治好」。
2. **驱动的 ref 槽截断不触发。**
   `codec_h264_src_change():362` 的截断条件是 `max_refs > 4`，而本片 `max_num_ref_frames=3`，不进该分支。

### 16.4 唯一还站得住的嫌疑（要编内核的那条）

`meson-vdec/codec_h264.c:307`（**H.264 独占，HEVC 根本不走这行**）：

```c
h264->ref_size = mb_total * MB_MV_SIZE * h264->max_refs;   /* MB_MV_SIZE = 96, :39 */
```

| 片源 | mb_total | ref_size |
|---|---|---|
| 1080p H.264 | 120x68 = 8160 | **2.24 MiB** |
| **4K H.264（mida）** | 240x135 = 32400 | **8.90 MiB**（4 倍） |
| 4K HEVC（Sicario） | — | **不走这条** |

这是目前**唯一一个能同时解释三件事**的量：H.264 独占、随分辨率 4 倍放大、
4K HEVC 干净（HEVC 无 `MB_MV_SIZE` 这张表）；且 1080p H.264 也是好的，
与「只有 4K H.264 花」完全吻合。

配套要看：`dma_alloc_coherent` 失败会走 `amvdec_abort`（`:308-311`），
`AV_SCRATCH_1` = ref_paddr、`AV_SCRATCH_4` = ref_paddr + ref_size（`:315-318`）。

### 16.5 TODO（按顺序，每步带判据）

- [ ] **T1 补空档：确认 `meson-vdec/` 怎么进内核树。** 现状：
      `src/linux-7.2.12/drivers/media/platform/meson/` **不存在**，驱动在 `/home/quqiufeng/kernel/meson-vdec/`，
      靠自己的 `Kconfig`/`Makefile`（`obj-$(CONFIG_VIDEO_MESON_VDEC) += meson-vdec.o`）挂载。
      编内核前必须先从 `x98h.md` §9 确认拷贝/打补丁环节，否则「编内核」是句空话。
      **判据**：能在 §9 找到确切步骤，或找到树内引用点。
- [ ] **T2 立验收标尺（不编任何东西）。** 一个能区分「这帧有没有花」的客观判据，
      必须先在**已知花屏的段**上验证会报警、在**已知干净的段**上验证不报警。
      **判据**：同一二进制、同一片源，两种段给出相反结果。标尺立不起来，后面全部免谈。
- [ ] **T3 查 4K 下 ref_size=8.90 MiB 是否被某处隐式上限压住**：对照固件 workspace 布局
      （`AV_SCRATCH_1/4`）、`cma=768M`（`CmaFree=761704/786432` 起点）、
      以及 `dts` 里 vdec 的 memory-region / iommu 映射上限。
      **判据**：给出「8.90 MiB 在此机器上确实分配成功且布局自洽」或「某处上限把它截了」的确切证据。
- [ ] **T4 只有 T3 指向驱动才改 `codec_h264.c`**，然后走 §9 编内核流程推单槽 `/boot`。
      **到 T4 必须先获得同意。**
- [ ] **T5 用 `x98h.md` §9 的 HEVC 真日志替换本文 §4/§6/§7 里误取的 H.264 日志**
      （HEVC 日志已有：`cap buffers=22`、`src=3840x1600`、`TM on peak=4000(sei) sat=0.90`、
      `decoded=1682/1681 resets=0`）。纯文档，不阻塞排障。
- [ ] **T6 `cbe2cd6` 的 8MB 后台预读**：本次 `grep -c PREFETCH` = **0**，
      `read` 从 0.24ms 涨到 18.80ms/帧。属于「12.3fps 丢 59%」那条线，与花屏独立，单独查。

### 16.6 三条方法性错误（防止再犯）

1. **验收标尺没测过屏幕。** 每次报「修好」看的是解码器计数，不是画面。
2. **「0 差异」的样本没确认含病灶。** 测的 24 帧是否为花屏段，从未核实。
3. **把非对照实验当对照实验用。** 四个变量同时变的两次观察，不能推出因果。

**操作纪律**：动手前 `git log --oneline -15` + 读本仓库对应章节 + `recall` ——
但 `recall` 无时序，会翻出已修复的旧 bug，**不能当现场事实**，只当线索。

---

## 17. 4K H.264 花屏：根因与修复（2026-12-08 14:28，已验收）

**一句话：花屏是播放器自己刷出来的。** `v4l2hevc.c` 每回收一块 capture
buffer，就抢在交回 vdec 之前用 CPU 把整块 `memset` 成「黑」（Y=16、UV=128）。
这块内存下一帧解码本来就会被整帧覆盖，这次写不但多余，还会和 GPU 采样、
vdec 写入同一块 dma-buf 撞在一起 —— 填进去的 16/128 就是屏上那些灰黑点。

### 17.1 病灶

`hevcdec/v4l2hevc.c`，`cap_fill_black()`（`:4114`，开关 `cap_black_on()` 在 `:4105`），唯一调用点在
「帧从 Renderer 回到 vdec」的回收路径上：

```c
static void cap_fill_black(int idx)
{
	...
	if (g_mp) {
		for (p = 0; p < (int)g_cap_planes; p++)
			if (capbuf[idx].mem[p])
				memset(capbuf[idx].mem[p], p ? 128 : 16,
				       capbuf[idx].len[p]);
	} else {
		memset(capbuf[idx].mem[0], 16, cap_ysize);
		...
	}
}
```

原意（注释写得很清楚）：SM1 固件对纯 skip 的 P 帧（10~12 字节）只回写一部分
宏块，剩下的就是上一帧残留，片头黑场实际显示成灰噪；提前填黑，没写到的区域
就是黑，和片源一致。**这个动机在片头成立，但在 4K 上是净损失。**

### 17.2 为什么 1080p 不花、4K 才花

| | 1080p | 4K |
|---|---|---|
| 单块 buffer | 约 3 MB | Y 8.3 MB + UV 4.2 MB = **12.5 MB** |
| memset 耗时（盒上实测口径） | 0.9 ms | 数 ms |
| vdec 覆盖同一块的时间窗 | 宽 | 紧 |
| 结果 | CPU 脏行来得及回写/被覆盖，看不见 | **回写追不上，16/128 直接露在屏上** |

所以这与「codec 差异」无关，也与 §16.0 反复论证过的「上屏路径没有 codec 分支」
不矛盾 —— 它是纯粹的**写窗口时长**问题，只在 4K 尺寸上暴露。同一份二进制、
同一条 GL 路径，Sicario 3840x1600 干净是因为它每块只有 9.2 MB、行数少 560 行。

### 17.3 证据链（每条都能重跑）

| 实验 | 结果 | 排除了什么 |
|---|---|---|
| `CAPBLACK=0` 起播 | 画面**完全干净**，一点不剩 | 直接点名 `cap_fill_black()` |
| `GLFIN=1`（强制 glFinish 同步上屏） | 花点更大更密，**未解决** | present fence / `g.pipe` 流水 / `sb_wait_done` |
| `cap geom(mplane): 3840x2160 bpl=3840 Y=8323072 C=4161536` | 4096×2032、4096×1016，正好 4K NV12M | memset 越界（长度没错，不是踩到相邻 buffer） |
| 花点位置上无 16/64 宏块规律、不成块 | 非对齐碎点 | 宏块级解码错误（与 §13.2 早先「解码器清白」一致） |
| 填进去的值 = 16 / 128 | 与屏上暗点灰度吻合 | 无内容来源的猜测（残留帧、旧纹理） |

注意 §13.5「第 3 组：上屏节拍」把差异归到 29.97fps / 2160 行上，方向是对的
（确实是「4K 写窗口紧」这一类），但落到具体行号时选错了模块。

### 17.4 修法

默认**关闭**刷黑，只有显式 `CAPBLACK=1` 才开；开启时仍保留「先等 GPU 采样完
再写」的顺序（原代码那一步本来就对，只是不该常驻）：

```c
static int cap_black_on(void)
{
	static int on = -1;

	if (on < 0)
		on = getenv("CAPBLACK") && atoi(getenv("CAPBLACK")) != 0;
	return on;
}
```

```c
	/* 刷黑默认关（见 cap_fill_black 注释）。开着的时候才需要先等 GPU
	 * 把这张 dmabuf 采样完 —— 否则就是 CPU 写、GPU 读同一块内存。 */
	if (cap_black_on()) {
		glout_wait_sampling();
		cap_fill_black(idx);
	}
```

`glout_wait_sampling()` 的前置声明在 `:4103`（`:5084` 原本还有一处，
重复声明在 C 里无害，未动）。

`CAPBLACK=1` 现在的作用：**复现原行为**，用于排查片头灰噪那一类问题，不再默认生效。

### 17.5 验收（不看日志健康度，只看屏上像素）

按 §16.1 立下的规矩，判据是**抓 scanout 平面看像素**，不是 `decoded=` / `resets=`：

```sh
# 盒上（必须在 /tmp 下跑，不带参数写 /tmp/plane.raw）
ssh root@192.168.1.125 'rm -f /tmp/plane.raw; cd /tmp && /opt/drm/grabplane-aarch64'
scp root@192.168.1.125:/tmp/plane.raw /tmp/a.raw
ffmpeg -y -f rawvideo -pix_fmt bgra -s 2560x1440 -i /tmp/a.raw \
       -vf format=rgb24,scale=1280:-1 /tmp/a.png     # 必须 format=rgb24，alpha=0
```

部署版 `/opt/drm/v4l2hevc-aarch64` md5 `c37b9109f6b9e9af4c057196466f53b4`，
**默认参数**（不设任何 env）播 `mida-040-4k.mp4`，隔 20 秒抓两帧，
平坦区域（白墙、皮肤、门板）**均无任何灰黑点**。日志同期
`au=1528 got=1519 capbusy=7/24 quiet=0.0 qmax=0.03 rec=0`，无 drop/abort。

### 17.6 遗留

- ~~片头纯 skip P 帧的灰噪在关闭后**会复现**，需要换不写产出 dmabuf 的办法（在
  `meson-vdec/codec_h264.c` 的 `src_change` 里把 dst buffer 归零）。~~
  **2026-12-08 14:37 否证：这条不需要做，驱动那条路也别去编。**

  当时想做的判据是「驱动这一帧一像素没写 → 定点回填黑」。本来以为能靠驱动自己的
  回报认出来，于是给 `capbuf` 加了 `need_black`，在 DQBUF 处按
  `pl[0..1].bytesused` 全 0 打标（`CAPSKIPDBG=1` 打一条 `capskip:`），回收时
  只对打了标的帧 `glout_wait_sampling()` + `cap_fill_black()`。

  4K H.264 实跑 301 帧（含片头那 80 个 240 字节的 P 帧）：**`capskip:` 一次都没打，
  计数 0**。也就是 meson-vdec 的 `bytesused` 永远报满值（NV12M 两平面都按
  sizeimage 报），**根本不会告诉你「我没写」**。判据不成立，代码等于空转，已整段
  撤掉（源码回到 `9653bcf`，重编译 `c37b9109` 逐字节一致，盒上同步回该版本）。

  结论：
  1. 想靠 `bytesused` 认「未写帧」这条路**在 meson-vdec 上不存在**，别再试。
  2. 片头灰噪本来就有两道更早的护栏，`cap_fill_black` 是第三道、多余：
     初次入队前的一次性填黑（`v4l2hevc.c` 的 `capfill:` 块）管首轮缓冲，
     `g_seed_drop` 管「预热多喂一遍带出来的固件垃圾帧」（`:6560` 那条注释
     写的「片头灰糊几秒」就是它治的）。
  3. 真要再现做，唯一可用的信号是**提交侧的 AU 长度**（片头那些 P 帧 ~240 字节），
     但 AU 与 cap buffer 是多对多、没有可靠的对应关系，等于要另建一套映射；
     而它要治的现象在静态场里（skip 帧 = 复制参考帧，24 帧前的残留≈当前画面）
     本来就看不见。收益不抵复杂度，判定不做。
- §13.5 的对照总表、§16.4 的「唯一还站得住的嫌疑（要编内核的那条）」都应视为
  **已被 §17 覆盖**，不要再照着编内核。

## 18. USB 声卡静音：根因与修复（2026-12-08 14:55，已验证出声）

**一句话：软件复位只能复位「数据链路 + 枚举」，复位不了 DAC 的模拟级；能让它
活过来的只有 VBUS 真掉电，而这只 DAC 挂在总线供电的外接 hub 后面，盒子手里
没有能断它电的扳手 —— 所以「一拔就好」。**

> **2026-12-08 17:2x 复测修正（实测 > 本文旧结论）**：本节初版说「125 的
> `7.2.12-x88-sm1` 下 `/sys/devices` 里一个 `*-port*` 目录都没有」，**这条是错的**。
> 实测存在 9 个 `disable` 节点：
> `1-0:1.0/usb1-port1..2`、`1-2:1.0/1-2-port1..4`、`2-0:1.0/usb2-port1`、
> `1-2.1/port/disable`、`1-2.2/port/disable`。所以 §18.2 第 3 条判据、§18.3 表格
> 第 ①/② 环、§18.4「解绑根 hub = 拔插」的推论都要按 **§18.8** 读。guard 的 glob
> 今天能匹配上，`hubport_of_usbdev()` 也确实返回了节点（`1-2:1.0/1-2-port1`），
> 脚本打「复位完成」不是兜底，是**真跑了端口 disable** —— 只不过端口 disable
> 断的是数据链路，不是 VBUS。下面的历史记录保留，供对照「当时是怎么误判的」。

两个脚本（开机 `usb-audio-reset.sh`、运行期 `usb-audio-guard.sh`）都靠
`/sys/bus/usb/devices/<hub>/<hub>-port<n>/disable` 这条口子。**它只是
`SetPortFeature(PORT_DISABLE)`，不改供电**；把机器救活靠的是人手拔插（VBUS 掉电 →
DAC 芯片 POR），这就是为什么每次开机都哑、一拔就好。

### 18.1 现象（改之前）

- 起播日志固定一行：`aout: 起播时没有可用的声卡 /dev/snd/pcmC0D0p —— 先静默，插上自动续`，
  于是 `PACE: 配速转兜底（声音停走）` 一路按视频帧配速（见 §8）。
- **每次重启必哑**，必须物理拔插一次 USB 声卡才出声。
- 拉 mixer 无效：`amixer -c 0 sget PCM` 本来就是 `63 [100%] [0.00dB] [on]`，没静音、
  没被压低 —— 所以「音量没拉满」这条假设一开始就该排除。

### 18.2 现场证据（先量，再改）

```sh
# 1) 设备枚举是好的：不是没插、不是认不出
cat /proc/asound/cards            #  0 [LC2100]: USB-Audio - LC2100  (usbid 262a:0001)
cat /proc/asound/card0/usbid      #  262a:0001
# 2) 端口电与连接都在：connect enable power highspeed
cat /sys/bus/usb/devices/1-2.1/port/...    # → 0x0503（125 实测口径）
# 3) 复测（2026-12-08 17:2x，取代初版「无匹配」的错误结论）：节点其实在，9 个
for p in /sys/bus/usb/devices/*/*-port*/disable /sys/bus/usb/devices/1-2.*/port/disable; do
	[ -e "$p" ] && echo "有 $p"; done
#   1-0:1.0/usb1-port1,/usb1-port2  ← 根口（才可能真断电）
#   1-2:1.0/1-2-port1..4            ← 外接 hub 口（只发 PORT_DISABLE，VBUS 不动）
# 4) 这只 DAC 挂在外接总线供电 hub 后面（不是直插盒子）
readlink -f /sys/class/sound/card0/device
#   …/usb1/1-2/1-2.1/1-2.1:1.1    ← 1-2 = "USB2.1 Hub"，bMaxPower=100mA
```

把 1)+2)+4) 并起来读：**设备挂得好好的、数据能进、mixer 全绿，只是 DAC 的模拟级
没有重新初始化**（analog 部分靠 VBUS 掉电才归位）。3) 那条初版判据是错的，但
**结论不变**：能匹配上的 9 个节点里，DAC 那条路径上没有一个会真断电（见 §18.8）。

### 18.3 根因链（四环，缺一不哑）

| 环 | 代码位置 | 实际发生的事 |
|---|---|---|
| ① ~~内核没有端口节点~~ **（初版误判）** | `7.2.12-x88-sm1` **有** `*-port*/disable`，实测 9 个 | 节点在，`echo 1 > .../disable` 这条路是通的；但它只发 `PORT_DISABLE`，**不断 VBUS** → 见 §18.8 |
| ② ~~guard 的主循环空转~~ **（初版误判）** | `for _pd in /sys/bus/usb/devices/*/*-port*/disable` | glob 今天能匹配 → 循环进得去、端口也真被 disable 过；**无效的原因不是空转，是断不了电** |
| ③ reset 降级路径 | `hubport_of_usbdev()` 拿不到节点 → `authorized 0→1` | **authorized 只做端口 reset + 重新枚举，不断 VBUS**，DAC 模拟级不动 → 仍无声，但日志照打「复位完成」（挂外接 hub 时这条仍会走到） |
| ④ 只有拔插能救 | 物理断 VBUS → 芯片 POR | 只有这一条路能让模拟级归位，所以「拔一下就好」（§18.8 有第三扳手的候选，未验证） |

另外两个**真 bug**（不是设计取舍，是写错了，顺手一起修）：

1. **`cards()` 只认 VIDPID**。125 上同一时刻还挂着 `4c4a:4155`（Jieli，只带采集端点）。
   认错的后果是：对着采集卡复位、对采集卡拉 mixer，**播放卡反而没人管**。
   正确判据 = 有 `usbid`（真 USB 卡）**且**有 `/dev/snd/pcmC<n>D0p`（真能出声）。
2. **`carries_hid()` 的目录反推写错**：
   `basename $(dirname $(dirname "1-2-port2"))` 推出的是 `devices`（因为
   `dirname` 只削一层，`…/devices/1-2` 的 `dirname` 是 `…/devices`），于是去
   `/sys/bus/usb/devices/devices.2/*/bInterfaceClass` 找 HID —— 永远找不到 →
   **永远返回「无 HID」**，HID 保护形同虚设。正确写法是只削一层：
   `basename $(dirname "…/1-2/1-2-port2")` = `1-2`。

### 18.4 复位扳手：根 hub 解绑 / 回绑（复位链路，不是拔插）

```sh
echo usb1 > /sys/bus/usb/drivers/usb/unbind   # 拆掉整条根 hub
sleep 12
echo usb1 > /sys/bus/usb/drivers/usb/bind     # 重新枚举
```

- ~~为什么等于拔插~~：初版写「整条 hub 解绑 = 所有根口 VBUS 一起断」——**这条是推论，
  没有实测支撑**。实测解绑/回绑 `usb1` 之后：设备全部重枚举（DAC devnum 9→10、键鼠
  `0957:0007` 一起回来，devnum 11），但**模拟级仍旧哑**。所以 unbind/bind 与端口
  `disable` 是同一类扳手：**复位数据链路 + 枚举，不动 VBUS**。真正的差别见 §18.8。
- `usb1` 从哪来：`readlink -f /sys/class/sound/card0/device` 里含 `usbN` 的那一段
  （`root_hub_of()` / `root_hub_of_dev()`）。卡本身枚举正常时先记进
  `/run/usb-audio-roothub`，掉了以后**端口目录已经不存在，只能靠这根记录**找扳手
  —— 这是本次最关键的改动。
- **必须**的风险控制（三条，缺一条就可能把机器搞成没键鼠）：
  1. **回绑无条件执行**：解绑前先挂一个 detached 看门狗
     `setsid sh -c "sleep $((POWEROFF_SECS+15)); [ -e /sys/bus/usb/devices/usb1 ] || echo usb1 > .../bind"`。
     主脚本被 kill / OOM / 超时都不会让 `usb1` 永久消失（2.4G 遥控与键鼠也在这条
     总线上，回绑失败=再没人能救）。
  2. **`/run/usb-audio-busy` 锁**：reset 故意断电 12s 期间 guard 不插手，否则两边
     抢同一根总线会把重新枚举打断；超过 90s 的锁当陈货忽略。
  3. **退避保留**（60→900s，成功即清零）：声卡真的物理掉了时，不能每 30s 给整条
     USB 链断一次电（12-08 之前实测 03:03 起每 23 秒一轮，遥控被反复拔插）。

### 18.5 落到哪两处

| 文件（仓库源） | 改动 |
|---|---|
| `desktop/deploy/usb-audio-guard.sh` | 新增 `root_hub_of()` / `record_root()` / `cycle_root()`；卡在时也 `record_root`；`cards()` 改为 `usbid + pcmC<n>D0p`（`VIDPID` 变可选过滤）；修 `carries_hid()` 的 `dirname` 层级；端口循环试完仍没卡 → 走 `cycle_root` 真放电 |
| `desktop/deploy/usb-audio-reset.sh` | 新增 `root_hub_of_dev()`；`hubport_of_usbdev()` 返回空时不再退 `authorized`，改走根 hub 解绑/放电/回绑（同样带看门狗）；`$LOCK` 与 guard 共用 |

部署：`scp` 到 `125:/opt/player/`，`sh -n` 过、`md5` 与仓库一致。
`usb-audio-guard.timer` 已 `enable --now`（每 30s 一轮）。

### 18.6 验证（不用听，看日志）

```sh
ssh root@192.168.1.125 'systemctl list-timers usb-audio-guard.timer --no-pager'
ssh root@192.168.1.125 'journalctl -t usb-audio-guard -n 20 --no-pager'
#   card0 在，已跑 unmute                     ← 正常守护
#   根 hub usb1 放电后声卡回来了              ← 守护自己救回来了（本次新增路径）
#   没有根 hub 记录（/run/usb-audio-roothub 空）← /run 被清过，手动跑一次 guard 即补上
ssh root@192.168.1.125 'amixer -c 0 sget PCM | tail -2'   # 63/63 0.00dB on
```

注意 125 上**没有 pulse/pipewire**，播放器直写 ALSA 节点 `/dev/snd/pcmC0D0p`，
`play.sh:210` 起播时自动把 USB 卡选成 `AOUT_DEV` —— 所以在「软件层」看起来一切
正常的同时，硬件层可以整条链全哑，这正是本次现象容易被误判成「播放器 bug」的原因。

### 18.7 一句话

**端口 `disable` 和根 hub 解绑/回绑是同一类扳手 —— 复位数据链路 + 枚举，不动
VBUS；DAC 的模拟级锁死只能靠 VBUS 掉电（拔插）清掉，而这只 DAC 挂在总线供电的
外接 hub 后面，所以每次开机必哑、一拔就好。**

### 18.8 复测定论：为什么「拔插好、软件无效」（2026-12-08 17:2x，125 现场）

用户重启后试新架构仍无声，按 §18 全套跑完**还是哑**，最后一句话是「拔掉 插入 就好了」。
这说明前后两件事断的不是同一样东西：

| 手段 | 断的层 | VBUS 掉没掉 | 实测结果 |
|---|---|---|---|
| 端口 `disable`（`1-2:1.0/1-2-port1`） | USB 数据链路 + 枚举状态 | **没掉** | 设备重枚举，仍哑 |
| `unbind`/`bind usb1` | 同上，范围更大 | **没掉** | DAC devnum 9→10、键鼠 devnum 11 全回来，**仍哑** |
| 人手拔插 | 上面两层 **+ 芯片供电** | **掉 → POR** | 出声 |

**这只 DAC 不在盒子直连口上**（这是初版漏掉的关键事实）：

```sh
readlink -f /sys/class/sound/card0/device
#   …/xhci-hcd.2.auto/usb1/1-2/1-2.1/1-2.1:1.1
cat /sys/bus/usb/devices/1-2/product     # USB2.1 Hub
cat /sys/bus/usb/devices/1-2/bMaxPower   # 100mA  → 总线供电 hub
```

拓扑是 `usb1`（根，只有 `usb1-port1/2`）→ `usb1-port2` → **外接 hub `1-2`** →
`1-2-port1` 上是 DAC(`262a:0001`)、`1-2-port2` 上是键鼠(`0957:0007`)。于是：

- `hubport_of_usbdev()` 给 DAC 算出的是 **`1-2:1.0/1-2-port1`** —— 外接 hub 的口。
  对外接 hub 写 `disable` 只有 `SetPortFeature(PORT_DISABLE)`，**PWR 是 ganged 的、
  根本没开关**，电仍然是盒子根口 `usb1-port2` 灌下来的。所以这条路**永远不会掉电**。
- 盒子侧也没有第二条路：`/sys/class/regulator/` 只有 `dummy/DC_IN/AO_5V/VDDIO_AO1V8/
  VDDCPU/EMMC_1V8`，**没有可控的 USB VBUS regulator**；系统里也没装 `uhubctl`。

**为什么数字侧全绿还哑** —— 能读到的全是 USB Feature Unit 寄存器：

| 层 | 证据 | 结论 |
|---|---|---|
| USB 枚举/带宽 | `stream0` → `Status: Running`、`48000 Hz (0x6.0000)`、`S16_LE 2ch`、`Packet Size 36` | 通 |
| 数字音量/静音 | `PCM Playback Switch=on`、`PCM Playback Volume=63,63 (0dB)`、`Clock Source 1 Validity=on` | 通 |
| 真样本写到 DAC | `aplay -D hw:0,0 /tmp/t8.wav`（8s 440Hz）`rc=0`，播完 `Status: Stop` | 通 |
| **DAC 内部模拟级**（时钟选择/PLL 锁定、去加重、功放使能、喇叭保护延时） | **`usbmixer` 里只有上面 4 个控件，这一层没有任何 USB 口子** | **锁死 = 哑，只能掉电清** |

顺手修两个测量坑（都曾把我带到错方向）：

1. `amixer -c 0 sget PCM` 返回的是 **`Mono: 63`** —— 它匹配到 `PCM Playback Switch`
   （`INV_BOOLEAN`，1 声道），**不是** 2 声道的音量控件。看真值一律用
   `amixer -c 0 contents`（`numid=2 Switch on` / `numid=3 63,63`）。
2. `speaker-test -D hw:0,0` / `aplay` 的 `rc=0` **只证明样本进了 DAC，不证明出声**。
   「出声」这一步只能靠耳朵或 §18.6 之外的外部录音；别再拿 rc=0 当结论。

**软件能不能断 VBUS？能改寄存器，但断不了电 —— PP 是假开关（2026-12-08 18:00 实测）**

根口 `usb1-port2/disable` 确实会把 `PORTSC` 的 PP 位清掉：

```sh
mount -t debugfs none /sys/kernel/debug
cat /sys/kernel/debug/usb/xhci/xhci-hcd.2.auto/ports/port02/portsc
#  正常：      0x00000e03 Speed=3 Link=U0 CCS PP PED     ← PP=1
#  disable=1： 0x00000080 Speed=0 Link=Disabled          ← PP=0
#  disable=0： 0x00000e03 ... CCS PP PED                 ← PP=1
```

机械上也完全成功：整棵子树消失（`--- no soundcards ---`），上电后 hub/DAC/键鼠
全部自动回来，devnum 15/16 → 18/19（`xhci-hcd.2.auto` 端口 02 喂的就是 `1-2`）。
**但声音没救回来** —— 而开机脚本本来就在做这件事，三次都是真的：

```
17:09:48 断电复位 card0（1-2.1 262a:0001，根口(经 1-2) 端口 usb1-port2，12s）→ devnum 6
17:13:02 同上 → devnum 9      17:23:40 同上 → devnum 15
```

每次都是 12 秒 PP=0、真重枚举，之后仍无输出；**拔一次 hub 就出声**。所以
`PORTSC.PP=0` 在这块板子上**没有真断 5V**（Amlogic 盒子常见：端口的 5V 由常供
rail 直给，控制器只翻自己的状态位）。这也解释了为什么**热重启无效**：`HCRST` 清
PP 后内核毫秒级就重新置位，电容根本没放电，DAC/hub 永远等不到真正的 POR。

**真凶是 hub，不是 DAC** —— 三条事实把它逼出来：

| 动作 | 断了谁的电 | 结果 |
|---|---|---|
| 只拔 DAC 那根线 | DAC（VBUS 断 → 自身 POR） | **仍无声** |
| 拔 hub 上行线 | hub **+** DAC | 出声 |
| 整机断电 | hub + DAC + xhci 控制器 | 出声 |

「只拔 DAC 无效、拔 hub 有效」说明需要 POR 的是 **hub 自己**（`05e3:0610`，
`bMaxPower=100mA` 总线供电，还一并喂着键鼠 `0957:0007`）。排除项：根口与 hub
四个端口的 `over_current_count` 全是 **0**，dmesg 里 `over-current` / `Cannot
enable` / `descriptor read` 类错误**一条都没有** —— 不是限流保护跳了，是 hub 内部
状态锁死，只有它自己掉电才能清。

**处置结论（已定）**：
- **软件无解**：PP 是假开关、外接 hub 的端口 `disable` 只发 `PORT_DISABLE`（ganged，
  不改供电）、板上无可控 USB VBUS regulator、无 `uhubctl`。开机脚本那 12s「断电
  复位」只能复位数据链路，**不要再指望它治静音**（它对链路抽风仍有效，保留）。
- **物理两条路**：① **DAC 直插盒子 USB 口**，把 hub 从链路里去掉（首选，链路最短，
  也少一个 100mA 的负载）；② 换**自供电 hub**，让 hub 自己的供电不受盒子端口影响。
- 取舍：想保留 hub 的话，救急动作从「整机断电」缩短为「拔 hub 上行线再插」，3 秒
  完事，不必关机。

**顺手修掉 guard 的一个空转 bug（2026-12-08 18:05）**：`usb-audio-guard.sh` 兜底
循环 `/sys/bus/usb/devices/*/*-port*/disable` 在本机一次扫出 **7 个**端口，其中
`usb1-port1`、`1-2-port3`、`1-2-port4`、`usb2-port1`（`state=not attached`）都空着，
旧版照样每个断 12 秒、还把退避计数往上顶（18:00:39 日志那条 `断电重枚举 usb1-port1`
就是空转）。现在 `replug()` 先读 `<port>/state`，只跳过明确的 `not attached` /
`not enabled`；读不到 `state` 的文件当未知、照旧试（别的内核头上别退化）。同时把两
个脚本里「`disable` = 真断电 / PPPS 保证 VBUS 真断」的旧注释全部校正成「链路复位」。

## 19. 解码协议适配：问驱动，不猜（2026-12-08 16:55，125 实测通过）

### 19.1 之前错在哪

协议选择靠两样**猜测**：`/dev/video0` 写死 + `CODEC=h264` 环境变量（或首 NAL 自动识别）。
驱动实际能力从来没问过，猜错的表现就是 `S_FMT OUT 失败: Invalid argument` → 会话开不了 → 黑屏
（2026-11-24 曼达洛人 S02E03 就栽在这，当时的补丁是"cedrus 填 *_SLICE"，仍是猜）。

换 SoC 时这套更脆：节点号不固定（123 的 cedrus 不在 video0，旁边挤着 ISP/CSI 节点），
协议表也不同（meson stateful 只认整帧，cedrus stateless 只认 slice）。

### 19.2 现在的判据：ENUM_FMT + device_caps

代码 `hevcdec/v4l2hevc.c` 新增（在 `probe_planes()` 之前）：

| 函数 | 干什么 |
|---|---|
| `vdev_pick()` | `VDECDEV` 给了只认它，否则扫 `/dev/video0..31`，第一个「有 M2M 能力且 ENUM_FMT 枚举出格式」的节点就是解码器 |
| `vdev_try()` | QUERYCAP 拿 `device_caps` → 判单/多平面定 ENUM_FMT 的 type → 抄 OUTPUT 四字符码到 `g_vfmt[]`；出现 `*_SLICE` 即 `g_stateless=1` |
| `codec_route(h264, src)` | 码流协议 × 本机能力 → 0 直路 / 1 交 avdec / -1 解不了（当场报错，不黑屏） |

`vdec_open()` 的节点从 `getenv("VDECDEV") ?: "/dev/video0"` 改成 `g_devpath`（探测结果）。
`codec_route()` 返回 1 时自动填 `g_avsrc`，`run_raw_sink()` 的 `avsrc` 改成 `getenv("AVDEC") ?: g_avsrc`
—— **stateless 驱动上不用再手给 `AVDEC=`**，play.sh 一行不改。

### 19.3 两台盒子的真实能力表（实测，不是推断）

```
125 X88 Pro X3 / S905X3 SM1:
  /dev/video0  meson-vdec  device_caps=0x04204000  mplane=1
  OUTPUT: VP90 HEVC H264 MPG1 MPG2      → stateful，HEVC/H.264 直解
  CAPTURE 枚举为空（要先 S_FMT OUTPUT 才列格式，属 meson 正常行为）
123 X98H / H618:
  sunxi-cedrus，device_caps=0x04208000 单平面
  OUTPUT 只注册 *_SLICE（S265/S264/VP8F/MG2S）→ stateless → avdec.c
```

125 实录（新二进制，喂 9.7KB HEVC 裸流）：

```
VDEC: /dev/video0 (meson-vdec) stateful [VP90 HEVC H264 MPG1 MPG2]
CODEC: meson-vdec 直解 HEVC（stateful）
QUERYCAP: meson-vdec / Amlogic Video Decoder caps=04204000 → 多平面(NV12M)
RESULT decoded=27 / 26 AUs, resets=0, 3840x1600
```

### 19.4 三种结论都说话，不留黑屏

- `vfmt_have(整帧 HEVC/H264)` → 直路，打印 `CODEC: <driver> 直解 <协议>（stateful）`
- 只有 slice（或 `g_stateless`）→ 打印 `CODEC: ... 只有 slice（stateless）→ 交 avdec`，并置 `g_avsrc`
- 两样都没有 → 打印 `CODEC: ... 硬解解不了该码流`，然后 `die()` 退出。**不再 S_FMT EINVAL 黑屏**

### 19.5 配套

- `tools/vdevprobe.py`：同样的探测逻辑的独立探针（python3 + ioctl，不依赖 v4l2-ctl。
  125 的 v4l2-ctl 太老，`--list-formats-out` 静默返回空）。排查"这颗 SoC 能解什么"直接跑它。
- `hevcdec/Makefile`：补回 `BIN_SRC := $(PLAY_SRC) player_cli.c` —— 引擎 main 改成
  `player_engine_main()` 后二进制少了入口，`make CROSS=1` 链接报 `undefined reference to 'main'`。

## 20. 同一份引擎两种形态：二进制 + libplayer.so（2026-12-08 17:06）

### 20.1 为什么拆

盒子上的播放器一直是「整进程」：`play.sh` 起 `/opt/drm/v4l2hevc-aarch64`，配置走环境变量，
控制走 `/tmp/play.sock`。桌面/Call/阅读器想复用播放能力就只能 fork + 拼命令行 + 连 socket。
拆成 `.so` 之后，宿主（LuaJIT）`ffi.load` 进来，引擎跑在宿主的一个线程里，控制面直接函数调用。

**不重写引擎**：`v4l2hevc.c` 那套解码 + DRM/GL 上屏 + 音频 + 字幕 + pctl 一行没动，两个形态编的是
同一批目标文件，不存在「库和二进制行为不一样」。

### 20.2 缝子只有三类调用（`hevcdec/player_lib.h`）

引擎里只有三类调用在库模式下是**错的**：

| 原调用 | 二进制模式（照旧） | 库模式（`-DPLAYER_LIB`） | 为什么 |
|---|---|---|---|
| `atexit(fn)` | `atexit(fn)` | `pl_atexit(fn)` | 库模式的 atexit 在**宿主**退出时才跑，那时引擎早收工了 → 清理表在引擎线程收工时 LIFO 跑 |
| `exit(code)` | `exit(code)` | `pl_engine_abort(code)` | `exit()` 会把宿主（LuaJIT 脚本）一起带走 |
| `kill(getpid(),SIGUSR1)` | 同左 | `pl_kick()` | 发给整进程会随机打中宿主里的其它线程 → `pthread_kill(g_engine_tid)` |

改后的落点（`grep PL_` 可核对）：`PL_ABORT` 在 `:182`（die）与 `:1807`；`PL_KICK` 在 `:4139`/`:4193`（seek 打断阻塞 read/poll）；
`PL_ATEXIT` 在 `:5204`（aout_stop）/`:5792`（spawn_kill）/`:5997`（pctl_stop）。二进制模式展开成原调用，一行行为不变。

### 20.3 编不过的两个真因（不是环境问题，是顺序问题）

1. **`avdec.h`**：函数原型和 `static inline` 空实现写在同一个头里，靠 `#ifdef HAVE_AVDEC` 在头内部切换。
   之前只在 `v4l2hevc.c` 的 `#include "avdec.h"` 外面包 `#ifdef HAVE_AVDEC`，本机构建（无 avdec）时头文件根本进不来，
   于是所有 `avdec_*` 全成 undefined。现在无条件包含头文件，空实现由头自己给。
2. **`glout_*`**：本机没有 `glout.c` 可链接（GL 后端只有 aarch64 有），`#ifndef HAVE_GLOUT` 给 `static` 空实现，
   `glout_init()` 打印 `FAIL glout: 本机构建无 GL 后端` 后返回，不假装能跑；后面两处 `extern` 声明块用 `#ifdef HAVE_GLOUT` 包住。

结论：**能编过 ≠ 能用**。本机 `libplayer.so` 只是语法/ABI 闸门，真能上屏的只有 `make CROSS=1 lib` 出的 `libplayer-aarch64.so`。

### 20.4 C ABI（`player_api.h`，10 个符号）

```
pl_abi_version()                       ABI 号，Lua 载入先比对，头改了没重编当场报错
pl_play(cfg, err, len)                 起线程立刻返回；单例，跑着再调 → PL_EBUSY
pl_wait(ms)                            ms<0 一直等；1 结束 / 0 还在
pl_state() / pl_state_name(st)         idle/running/done/error
pl_stop(only_request)                  走 pctl 的 quit（同一套命令）；首字节 0x01 = 别再转回 play.sh
pl_ctl(cmd)                            status/pos/pause/resume/toggle/mute/vol/seek/seekto/quit/keys → 一行 JSON（库内静态缓冲）
pl_last_error()                        "done"/"stopped"/"FAIL xxx"/"source change…"
pl_query_mode(req, out, len)           = `player -M`，几何只有一个来源
player_engine_main(argc, argv)         引擎入口（v4l2hevc.c:5688）
```

单例不是偷懒：引擎有 132 个 `static` 全局、一块 `/dev/video0`、一个 DRM master、一个 `/tmp/play.sock`。
第二个实例去抢帧缓冲必然是花屏/黑屏，所以 `pl_play` 直接回 `PL_EBUSY`。

### 20.5 配置面仍是环境变量

引擎内部到处 `getenv()`，库不重写那 13k 行，只在起线程**之前**把 `pl_cfg` 归一化成环境变量（`env_apply()`），
线程收工后 `unsetenv` 收回去（`g_env_key[]`），宿主看到的世界和起播前一样。
`pl_cfg.extras` 是逃生口：`CAPBLACK=1\nHOLDREC=6\nAVDEC=…` 一行一个 `KEY=VALUE` 原样进环境，
实验开关不必一个个进结构体。

### 20.6 Lua 侧（`hevcdec/lua/`）

- `player.lua`：`ffi.cdef` + `ffi.load`（找库顺序 `PLAYER_LIB` → 同目录 → `../libplayer{,-aarch64}.so` → `/opt/player/libplayer.so`），
  ABI 比对，`M.play/wait/state/stop/ctl/pos_ms/last_error/mode`，`M.ctl` 自带平坦 JSON 解析（`M.ctl_raw` 留原文）。
- `player-cli.lua`：调试形态，`play <src> [ss] [dur] [K=V…] [-d]` / `status|pos|wait|stop|ctl|mode`，
  play 后默认跟随到引擎收工，每 200ms 一行状态。

### 20.7 构建与清理

```
make lib              → libplayer.so            （本机，drm only，语法/ABI 闸门）
make CROSS=1 lib      → libplayer-aarch64.so    （两个后端，能真上屏）
make clean            → 连带清 libplayer{,-aarch64}.so 与 libpctl{,-aarch64}.so
```

`LIB_SRC := $(PLAY_SRC) player_api.c`（**不含** `player_cli.c`：库模式没有 main，`main()` 被 `#ifndef PLAYER_LIB` 编掉）。
`-Wl,-Bsymbolic` 让库内符号绑定到自己，避免宿主已有同名 `glout_*`/`avdec_*` 时被抢占。

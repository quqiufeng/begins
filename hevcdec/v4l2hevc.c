// 多 SoC 高清硬解播放器（一份源码一个二进制）
//   121 x96max / Amlogic S905X2 : meson-vdec，stateful，VIDEO_M2M_MPLANE
//   123 x98h   / 全志 H618     : sunxi-cedrus，stateless（request API），单平面
// 平面模式在 vdec_open() 里按 VIDIOC_QUERYCAP 的 M2M_MPLANE 位运行期判定（g_mp），
// 没有编译期分叉。两条链路都是硬解：meson 由本进程直接喂 AU；
// cedrus 的 stateless 控制交给进程内 libavcodec（AVDEC 分支 → avdec.c）。
// - feeds one access unit (AU) per OUTPUT buffer (driver matches frames by
//   vififo offset in sess->timestamps)
// - allocates >= DPB (16) capture buffers so amvdec_src_change() just resumes
// - handles V4L2_EVENT_SOURCE_CHANGE (real resolution change)
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#define HAVE_NEON 1
#endif
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <execinfo.h>
#include <time.h>
#include <linux/videodev2.h>

/* dma_heap：自己分配采集缓冲用（CAPDMABUF=1）。设备上的 uapi 头比较新，
 * 交叉工具链里可能没有，所以缺了就按 uapi 原样补一份。 */
#if defined(__has_include)
# if __has_include(<linux/dma-heap.h>)
#  include <linux/dma-heap.h>
#  define HAVE_DMA_HEAP_HDR 1
# endif
#endif
#ifndef HAVE_DMA_HEAP_HDR
struct dma_heap_allocation_data {
	unsigned long long len;
	unsigned int fd;
	unsigned int fd_flags;
	unsigned long long heap_flags;
};
# define DMA_HEAP_IOC_MAGIC		'H'
# define DMA_HEAP_IOCTL_ALLOC		_IOWR(DMA_HEAP_IOC_MAGIC, 0x0, \
					      struct dma_heap_allocation_data)
#endif
#ifdef USE_DRM
#include <stdint.h>
#include <drm/drm.h>
#include <drm/drm_mode.h>
#include <drm/drm_fourcc.h>
#endif

/* 一个播放器，两种 Renderer：上屏方式在 render_*.c 里，播放器不认识它们 */
#include "render.h"
#include "aout.h"	/* 内嵌音频输出（-DAOUT_EMBED 编进来，不再单独一个二进制） */
#include "osd.h"	/* 音量/暂停提示条：pctl 写，gl 后端合成到画面 */
#include "pctl.h"	/* 内置控制口 /tmp/play.sock + evdev 遥控（替代 mpvctl/rcinputd） */
#include "player_lib.h"	/* 库模式（libplayer.so）下退出/清理/打断的替身 */
#include "vout_mode.h"	/* `-M`：只问屏不播，几何查询和播放器共用同一份策略 */
#include "vout.h"	/* RAWOUT=drm：NV12 dma-buf 直挂 overlay plane，零拷贝零运算 */
#include "sub.h"	/* 字幕：libass 按画面 pts 渲染，glout 贴到视频矩形上 */
/* 无条件包含：没链 ffmpeg（本机构建）时 avdec.h 自己给空实现，
 * 不能把 include 也关掉——关掉就变成 undefined reference 了。 */
#include "avdec.h"	/* 进程内硬解：4K 零拷贝唯一可行的路（AVDEC=路径） */

/* 同理：本机没有 EGL/GBM，glout.c 不进链接，这里给空实现。
 * 只影响 RENDER=gl 这一条路（本机只有 drm 后端），其余路径一行不变。 */
#ifndef HAVE_GLOUT
static int glout_init(unsigned sw, unsigned sh)
{ (void)sw; (void)sh; fprintf(stderr, "FAIL glout: 本机构建无 GL 后端\n"); return -1; }
static int glout_frame(int fy, int fc, unsigned w, unsigned h, unsigned sy, unsigned sc)
{ (void)fy; (void)fc; (void)w; (void)h; (void)sy; (void)sc; return -1; }
static int glout_frame_off(int fy, unsigned oy, int fc, unsigned oc,
			   unsigned w, unsigned h, unsigned sy, unsigned sc)
{ (void)fy; (void)oy; (void)fc; (void)oc; (void)w; (void)h; (void)sy; (void)sc;
  return -1; }
static void glout_set_fps(double fps) { (void)fps; }
static double glout_vblank_ms(void) { return 0; }
static int glout_nowait(void) { return 1; }
static int glout_repaint(void) { return -1; }
static void glout_wait_sampling(void) { }
#endif

/* 内容信号（SEI 里的 maxCLL / mastering display）。这个 TU 出强定义，
 * glout.c 只引用——它的 LUT 也要跟着真实峰值走，不再是写死 1000。 */
#define CSIG_OWNER
#include "spscolor.h"
#include "csig.h"
#include "h264fix.h"
/* 定义在 SPS 解析之后（那里已经用到这条链路），AU 循环里要提前用 */
static void csig_sei(const unsigned char *nal, size_t n);
static size_t rbsp_un(unsigned char *dst, size_t cap,
		      const unsigned char *src, size_t n);

#define DEV "/dev/video0"
#define NBUF_CAP_MAX 32
/* 默认仍是 20，**不要**照抄 CoreELEC 的 POOL_SIZE=32：那是 amvdec_ports
 * 的私有帧池，不是 v4l2 capture buffer，两者不可类比。实测 e01head.h264
 * 第 0 帧（片头静态暗场，软解 Y 均值 16.0）：
 *     CAPBUF=20 → Y 均值 102.8（灰）
 *     CAPBUF=32 → 驱动把 count 压回 24，Y 均值 136.9（更灰）
 * 加深池子只会让首帧更偏，方向反了。CAPBUF 留着做单点收窄用。 */
#define NBUF_CAP() (getenv("CAPBUF") ? atoi(getenv("CAPBUF")) : 20)
#define NBUF_OUT 32
#define OUT_DEPTH() (getenv("NBUF_OUT") ? atoi(getenv("NBUF_OUT")) : 8)
/* ---- 平面模式：同一份源码吃两种 SoC，运行时判 ----
 * 以前靠编译期 #if 出两个二进制（cedrus 一个、meson 一个），装错就黑屏，
 * 换板子还得重编。两个驱动的差异摆在 device_caps 里，一目了然：
 *   123 X98/cedrus : 0x04208000 VIDEO_M2M          → 单平面 + NV12
 *                    capture 只注册 NV12/ST12/NV21/YU12/YV12（全 8-bit）
 *   121 X96/meson  : 0x04204000 VIDEO_M2M_MPLANE   → 多平面 + NV12M
 *                    capture 只注册 V4L2_PIX_FMT_NV12M（v4l2-ctl 显示
 *                    成 'NM12' 是它的 fourcc 串），num_planes=2 两块独立
 *                    缓冲（Y、UV 各自 offset/length，UV 不在 Y 之后）。
 * 所以 g_mp 一开，缓冲要按 plane 逐个 mmap/EXPBUF/QBUF，格式换成 pix_mp。
 */
static int g_mp;
static unsigned g_cap_planes = 1;	/* CAPTURE 的平面数（G_FMT 回填） */
#define CAP_T (g_mp ? V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE \
		    : V4L2_BUF_TYPE_VIDEO_CAPTURE)
#define OUT_T (g_mp ? V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE \
		    : V4L2_BUF_TYPE_VIDEO_OUTPUT)
#define CAP_PF (g_mp ? V4L2_PIX_FMT_NV12M : V4L2_PIX_FMT_NV12)

static volatile sig_atomic_t g_reinit;	/* 定义在下方，xioctl 要先看到 */
/* 驱动 abort 会话（POLLERR）后的连续自愈次数。meson-vdec 偶发
 * "Aborting decoding session"，重开设备就能继续；超过上限才认输退出，
 * 否则交给上层整链重启会闪屏。
 */
static int g_err_rec;

/* ---- 重建请求：两个 bit 装不下"这次要做多狠"（§3.2.2）----
 * 请求位只记录"要不要重建 + 最高档"，真正的动作由事务（tx_run）执行。
 * 规则：**只升级不降级**——一次 STALL 叠一次 seek，按 HARD 走；排队等于
 * 先做一次无用功再毁一次。
 *   档位：L1 REARM（门控重置）/ L2 REBUILD（重开设备）/ L3 HARD（+整块复位）
 *   L0（还没到要动会话）和 L4（放弃，交上层整链重启）不进事务。
 */
enum vev { VEV_NEWSTREAM, VEV_SEEK, VEV_ABORT, VEV_STALL,
	   VEV_SRCCHANGE, VEV_RAP, VEV_SELFTEST };
enum { LVL_L1 = 1, LVL_L2, LVL_L3 };
static volatile sig_atomic_t g_req_lvl;	/* 当前请求档位（0=没有请求） */
static volatile sig_atomic_t g_req_why;	/* 抬高档位的那个原因 */

static void tx_request(int lvl, enum vev why)
{
	if (lvl > g_req_lvl) {		/* 只升级不降级 */
		g_req_lvl = lvl;
		g_req_why = (int)why;
	}
	g_reinit = 1;
}

static int xioctl(int fd, unsigned long req, void *arg)
{
	int r;

	for (;;) {
		r = ioctl(fd, req, arg);
		if (r != -1 || errno != EINTR)
			break;
		/* seek 打断：阻塞型 ioctl（DQBUF/DQEVENT）被 SIGUSR1 打断后
		 * 若继续重试，要等下一帧才返回——实测把 seek 拖满 3s 超时。
		 * 直接返回 EINTR，调用方 break 回主循环处理 g_reinit。
		 */
		if (g_reinit)
			return -1;
	}
	return r;
}

static void die(const char *m)
{
	fprintf(stderr, "FAIL %s: %s\n", m, strerror(errno));
	PL_ABORT(1);	/* 库模式只退引擎线程，宿主（LuaJIT）活着 */
}

static double now_s(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

static double env_d(const char *k, double d)
{
	const char *e = getenv(k);

	return e && *e ? atof(e) : d;
}

static int env_i(const char *k, int d)
{
	const char *e = getenv(k);

	return e && *e ? atoi(e) : d;
}

/* ---- RAP 门控状态机（§1.14）------------------------------------------
 * 重建会话后必须从一个"能自解码"的随机接入点起播，但片源是 open GOP
 * （实测 10 个 RAP 里 9 个是 CRA，见 §1.3），所以判据不能只是布尔量。
 * 三个状态 + 一张超时表，每个转移都由下一帧的类型或计时器触发：
 *
 *   PLAY --(信号/abort/超时)--> WAIT --(可接受 RAP)--> {PLAY | RASL}
 *   RASL --(非 RASL 帧)--> PLAY ;  RASL --(预算超支)--> WAIT --(累计超支)--> 退出
 *
 * 超时（都可 env 覆盖，0=不限）：
 *   RAPSTRICT   3.0s   WAIT 里 strict 模式等 16..20 的预算，超过就降级收 CRA
 *   IRAPWAIT   60.0s   WAIT 的绝对上限，超过判死 → 重建（计入 ERRREC）
 *   RAPRASLMAX    8    RASL 段最多丢几个 AU（x265 的 leading picture 会有 3~4 个）
 *   RAPRASLSEC  1.5s   RASL 段的时长上限
 *   STALLSEC   1.5s   仅 PLAY 态：无新帧判死（门控态本来就不出帧，不适用）
 *                     —— 12.0s 的老值让每次驱动 hang 白冻 12 秒画面；
 *                     实测 2h soak 里正常段 quiet 恒 0，1.5s（=36 帧）留够余量
 *   STARVESEC 12.0s   看的是"码流字节"不是"帧"：s_fill() 里无新字节就判供流
 *                     挂死并就地重连（§1.6）。与 STALLSEC 是两条独立的狗——
 *                     一个是驱动压着 AU 不吐帧，一个是上游压根不吐字节。
 */
static int g_verbose;		/* VERBOSE：状态机/事件级日志 */
enum { RAP_PLAY, RAP_WAIT, RAP_RASL };
static int g_rap_st = RAP_WAIT;	/* 起播也要过闸门，语义统一 */
static double g_rap_t0;		/* 进入当前状态的时刻 */
static int g_rap_degraded;	/* strict 已降级成"CRA 也收"，每会话一次 */
static int g_rap_rasl_n;	/* 本次 RASL 段已丢的 AU 数 */
static int g_rap_rasl_over;	/* RASL 预算超支次数 */
static int g_rap_drop;		/* 本会话被门控丢掉的 AU 总数（诊断） */
static const char *g_rap_cause = "start";	/* 为什么进 WAIT */

/* RAPMODE=cra（默认）| strict|idr（只认 16..20） */
static int rap_strict(void)
{
	const char *e = getenv("RAPMODE");

	return e && (!strcmp(e, "strict") || !strcmp(e, "idr"));
}

/* 这个 RAP 类型够不够开播。16..20（BLA/IDR 系）一定够；21(CRA) 是
 * open GOP 的头，它后面的 RASL 帧参考 CRA 之前的帧——新会话里没有，
 * 所以收 CRA 的代价是紧接着丢一个 RASL AU。默认收，strict 只在降级后收。
 */
static int rap_accept(int rap)
{
	if (rap >= 16 && rap <= 20)
		return 1;
	if (rap == 21)
		return !rap_strict() || g_rap_degraded;
	return 0;
}

/* RAPKEEPRASL=1：收到 CRA 后连它后面那串 RASL 也照喂给驱动，
 * 由驱动自己 "Couldn't find ref. frame" 跳过。默认关（丢 RASL 是原本的策略），
 * 这开关只为量一件事：静默挂死到底是"丢 RASL"引起的，还是 CRA 本身引起的。
 */
static int rap_keep_rasl(void)
{
	return getenv("RAPKEEPRASL") != NULL;
}

static void rap_enter(int st, const char *why)
{
	static const char *nm[] = { "PLAY", "WAIT", "RASL" };

	if ((g_verbose || getenv("RAPDBG")) && st != g_rap_st)
		printf("RAP %s -> %s (%s) drop=%d\n",
		       nm[g_rap_st], nm[st], why, g_rap_drop);
	g_rap_st = st;
	g_rap_t0 = now_s();
	g_rap_rasl_n = 0;
	if (st == RAP_WAIT) {
		g_rap_cause = why;
		g_rap_drop = 0;
	}
}

/* 门控态的超时/降级。返回 0=没事，1=要重建会话，2=要退出。 */
static int rap_tick(void)
{
	double el, lim;

	if (g_rap_st == RAP_PLAY)
		return 0;
	el = now_s() - g_rap_t0;

	/* strict 降级：只在 WAIT 里、每会话一次。降级后重算预算，
	 * 否则下一个 tick 立刻撞 IRAPWAIT 的旧计时。 */
	if (g_rap_st == RAP_WAIT && rap_strict() && !g_rap_degraded) {
		lim = env_d("RAPSTRICT", 3.0);
		if (lim > 0 && el > lim) {
			g_rap_degraded = 1;
			printf("RAP: strict 等了 %.1fs 没见 16..20（丢 %d AU）→ 降级收 CRA\n",
			       el, g_rap_drop);
			fflush(stdout);
			g_rap_t0 = now_s();
			el = 0;
		}
	}

	/* RASL 段失控："CRA 后面只有 RASL"这个假设不成立（预算给到 8 AU /
	 * 1.5s，正常 leading picture 最多 4 个）。退回 WAIT 重等，不许原地
	 * 死循环——同一个会话里第二次超支就交给上层重建。 */
	if (g_rap_st == RAP_RASL) {
		int n = env_i("RAPRASLMAX", 8);
		double sec = env_d("RAPRASLSEC", 1.5);

		if ((n > 0 && g_rap_rasl_n > n) || (sec > 0 && el > sec)) {
			fflush(stdout);
			if (++g_rap_rasl_over <= 2) {
				printf("RAP: RASL 段超预算（%d AU / %.1fs）→ 退回等 RAP\n",
				       g_rap_rasl_n, el);
				rap_enter(RAP_WAIT, "rasl-over");
				return 0;
			}
			printf("RAP: RASL 超预算已 %d 次，判死\n", g_rap_rasl_over);
			return 2;
		}
		return 0;
	}

	/* WAIT 绝对上限（原 IRAPWAIT 语义）。注意这一路是"流里根本没有合用
	 * 的 RAP"，硬复位治不了，只做软重建，且计入 ERRREC 防死循环。 */
	lim = env_d("IRAPWAIT", 60.0);
	if (lim > 0 && el > lim) {
		printf("RAP: 等 %.0fs 没有可用 RAP（丢 %d AU，%s）→ 重建会话\n",
		       el, g_rap_drop, g_rap_cause);
		return 1;
	}
	return 0;
}

struct capbuf {
	void *mem[VIDEO_MAX_PLANES];
	size_t len[VIDEO_MAX_PLANES];
	int dmabuf[VIDEO_MAX_PLANES];	/* EXPBUF=1 时有效 */
	void *mem2[VIDEO_MAX_PLANES];	/* dmabuf fd 另开的映射（测访问属性用） */
	/* 这一帧的内容位置（秒，段内，seek 后从 0 数）。慢环量"眼睛看到第几秒"
	 * 必须用它，不能用"第几个上屏帧 / fps"——丢帧时上屏帧数比内容位置少，
	 * 慢环会把损失当成"画面跑偏"，把音画越推越开（实测 anc 一路到 -1.1，
	 * 最后丢掉 77% 的帧）。提交时填，回调里读。 */
	double cpos;
};
static struct capbuf capbuf[NBUF_CAP_MAX];
/* 这一块交给 Renderer 了、还没收到完成反馈：期间绝不能再 QBUF */
static int cap_busy[NBUF_CAP_MAX];
static unsigned cap_count;
static unsigned cap_memory = V4L2_MEMORY_MMAP;
static unsigned cap_psize[2];	/* [0]=Y 面字节数 [1]=C 面字节数（多平面各自独立） */
static unsigned cap_bpl, cap_bpl2 = 0;	/* Y 面行宽 / C 面行宽（0=用 Y 面） */
static unsigned cap_ysize;	/* Y 面字节数（单平面时 = UV 起始偏移） */

static struct { void *mem; size_t len; } outbuf[NBUF_OUT];
static int out_free[NBUF_OUT], out_nfree, n_out;

/* ---- 一个队列项的统一视图：单平面 / 多平面一套代码 ----
 * 多平面（meson）必须自带 planes 数组，且 b.length 填的是**平面数**、
 * 不是字节数（填字节数直接 EINVAL）；字节数在 pl[i].length 里。单平面
 * （cedrus）全在 b.length/b.m.offset/b.bytesused 上。差别就这几处，收进
 * 下面几个存取器，7 个排队/取队/查询点就不用各写一遍 if (g_mp)。
 */
struct vbuf {
	struct v4l2_buffer b;
	struct v4l2_plane pl[VIDEO_MAX_PLANES];
};

static void vb_prep(struct vbuf *v, unsigned type, unsigned mem, unsigned idx)
{
	memset(v, 0, sizeof *v);
	v->b.type = type;
	v->b.memory = mem;
	v->b.index = idx;
	if (g_mp) {
		/* length 填的是**平面数**，不是字节数（填字节数直接 EINVAL）。
		 * CAPTURE 的平面数要等 G_FMT 才准，所以 cap_setup 里先 G_FMT
		 * 再进这个循环；OUTPUT 永远是 1 个平面。 */
		v->b.length = (type == CAP_T) ? g_cap_planes : 1u;
		v->b.m.planes = v->pl;
	}
}
static unsigned vb_len(const struct vbuf *v, int p)
{
	return g_mp ? v->pl[p].length : (p ? 0 : v->b.length);
}
static unsigned long long vb_off(const struct vbuf *v, int p)
{
	return g_mp ? v->pl[p].m.mem_offset : v->b.m.offset;
}
static void vb_set_fd(struct vbuf *v, int p, int f)
{
	if (g_mp) v->pl[p].m.fd = f;
	else v->b.m.fd = f;
}
static void vb_set_len(struct vbuf *v, int p, unsigned n)
{
	if (g_mp) v->pl[p].length = n;
	else v->b.length = n;
}
static void vb_set_used(struct vbuf *v, int p, unsigned n)
{
	if (g_mp) v->pl[p].bytesused = n;
	else v->b.bytesused = n;
}
static int fd = -1;

/* ---- 解码协议适配：问驱动，不猜 ------------------------------------
 * 一份源码跑三种 SoC，各家的"协议表"都摆在 ENUM_FMT 里，直接问就行：
 *   meson-vdec (121/125, stateful)：OUTPUT 认整帧 HEVC/H264/VP90/MPG1/MPG2
 *   sunxi-cedrus (123, stateless)：OUTPUT 只认 *_SLICE，靠 request API → avdec.c
 * 以前靠 CODEC= 环境变量猜协议，猜错就是 S_FMT EINVAL → 黑屏
 * （2026-11-24 曼达洛人 S02E03 就这么黑的）。
 * 现在开流前枚举一遍，结论只有三种：stateful 直路 / stateless 交 avdec /
 * 两样都没有 —— 当场把话说明白，不黑着屏让人猜。
 */
#define NVFMT 16
static char g_devpath[64] = DEV;
static unsigned g_vfmt[NVFMT];	/* OUTPUT 队列支持的四字符码 */
static int g_nvfmt;
static char g_vdrv[32];		/* 驱动名，日志用 */
static int g_stateless;		/* OUTPUT 只有 *_SLICE = stateless 驱动 */
static const char *g_avsrc;	/* 自动改走 avdec 时的片源 */

static int vfmt_have(unsigned f)
{
	int i;

	for (i = 0; i < g_nvfmt; i++)
		if (g_vfmt[i] == f)
			return 1;
	return 0;
}

static int vfmt_is_slice(unsigned f)
{
	return f == V4L2_PIX_FMT_HEVC_SLICE || f == V4L2_PIX_FMT_H264_SLICE ||
	       f == V4L2_PIX_FMT_VP8_FRAME || f == V4L2_PIX_FMT_MPEG2_SLICE;
}

/* 探一个节点：是 M2M 解码器就把 OUTPUT 格式表抄进 g_vfmt，返回 0。 */
static int vdev_try(const char *p)
{
	struct v4l2_capability qc = {0};
	struct v4l2_fmtdesc fx = {0};
	unsigned type, mplane;
	int tfd, n = 0, sl = 0;

	tfd = open(p, O_RDWR | O_NONBLOCK);
	if (tfd < 0)
		return -ENODEV;
	if (xioctl(tfd, VIDIOC_QUERYCAP, &qc) < 0 ||
	    !(qc.device_caps & (V4L2_CAP_VIDEO_M2M | V4L2_CAP_VIDEO_M2M_MPLANE))) {
		close(tfd);
		return -ENODEV;
	}
	mplane = (qc.device_caps & V4L2_CAP_VIDEO_M2M_MPLANE) ? 1 : 0;
	type = mplane ? V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE
		      : V4L2_BUF_TYPE_VIDEO_OUTPUT;
	for (fx.index = 0; fx.index < NVFMT; fx.index++) {
		fx.type = type;
		if (xioctl(tfd, VIDIOC_ENUM_FMT, &fx) < 0)
			break;
		g_vfmt[n++] = fx.pixelformat;
		if (vfmt_is_slice(fx.pixelformat))
			sl = 1;
	}
	close(tfd);
	if (!n)
		return -ENODEV;
	snprintf(g_devpath, sizeof g_devpath, "%s", p);
	snprintf(g_vdrv, sizeof g_vdrv, "%s", (const char *)qc.driver);
	g_nvfmt = n;
	g_stateless = sl;
	return 0;
}

/* 选节点：VDECDEV 给了就只认它；否则扫 /dev/video0..31，第一个
 * 有 M2M 能力且枚举出格式的就是解码器。节点号在不同 SoC 上并不固定
 * （123 的 cedrus 不在 video0，旁边还挤着一堆 ISP/CSI 节点）。
 */
static void vdev_pick(void)
{
	const char *env = getenv("VDECDEV");
	char p[32];
	int i;

	if (env && *env) {
		if (vdev_try(env) < 0)
			printf("VDEC: %s 不是可用解码器节点，继续扫\n", env);
		else
			goto done;
	}
	for (i = 0; i < 32; i++) {
		snprintf(p, sizeof p, "/dev/video%d", i);
		if (!vdev_try(p))
			goto done;
	}
	return;
done:
	printf("VDEC: %s (%s) %s [", g_devpath, g_vdrv,
	       g_stateless ? "stateless" : "stateful");
	for (i = 0; i < g_nvfmt; i++)
		printf("%s%.4s", i ? " " : "", (const char *)&g_vfmt[i]);
	printf("]\n");
}

/* 码流协议 × 本机能力 → 走哪条路。
 * 返回 0 = stateful 直路（本进程喂 AU）；1 = stateless，改交 avdec；-1 = 解不了。
 */
static int codec_route(int h264, const char *src)
{
	unsigned whole = h264 ? V4L2_PIX_FMT_H264 : V4L2_PIX_FMT_HEVC;
	unsigned slice = h264 ? V4L2_PIX_FMT_H264_SLICE : V4L2_PIX_FMT_HEVC_SLICE;

	if (vfmt_have(whole)) {
		printf("CODEC: %s 直解 %s（stateful）\n", g_vdrv,
		       h264 ? "H.264" : "HEVC");
		return 0;
	}
	if (vfmt_have(slice) || g_stateless) {
		printf("CODEC: %s 只有 slice（stateless）→ 交 avdec\n", g_vdrv);
		g_avsrc = src;
		return 1;
	}
	printf("CODEC: %s 既不支持 %s 也没有 slice 变体——这颗 SoC 硬解解不了该码流\n",
	       g_vdrv[0] ? g_vdrv : g_devpath, h264 ? "H264" : "HEVC");
	return -1;
}

/* 一份源码跑两种驱动：cedrus（123，stateless，单平面 NV12）与
 * meson-vdec（121，stateful，MPLANE + NV12M）。平面模式只能运行期问
 * 驱动，绝不编译出两个二进制。判据就是 device_caps 里的 M2M_MPLANE 位。
 */
static int probe_planes(void)
{
	struct v4l2_capability qc = {0};

	if (xioctl(fd, VIDIOC_QUERYCAP, &qc) < 0) {
		g_mp = 0;
		printf("QUERYCAP 失败(%s)，按单平面走\n", strerror(errno));
		return 0;
	}
	g_mp = (qc.device_caps & V4L2_CAP_VIDEO_M2M_MPLANE) ? 1 : 0;
	printf("QUERYCAP: %s / %s caps=%08x → %s\n", qc.driver, qc.card,
	       qc.device_caps, g_mp ? "多平面(NV12M)" : "单平面(NV12)");
	return 0;
}

static unsigned char *stream;
static size_t stream_size;

/* 会话生命周期三个入口（实现在下发码流解析之后）：一个进程同一时刻
 * 只有一个会话，所有资源的生灭都只经过这三个函数。 */
static int vdec_open(unsigned w, unsigned h);
static int vdec_close(int hard_reset);
static int vdec_resize(unsigned w, unsigned h);
/* seek 时驱动没法在同一个 V4L2 会话里接新码流（meson-vdec 直接
 * "Unrecognized dec_status 0000000F / Aborting decoding session"），
 * 必须重开 /dev/video0。Renderer 那一路不碰，所以屏幕不黑。
 */
static void on_usr1(int sig)
{
	/* 信号里不许调 printf，也调不动 tx_request 的语义分支：直接写请求位。
	 * seek 只要 L2（换新码流），但若此前已经要 L3，就保持 L3。
	 */
	(void)sig;
	if (g_req_lvl < LVL_L2) {
		g_req_lvl = LVL_L2;
		g_req_why = VEV_SEEK;
	}
	g_reinit = 1;
}
static unsigned g_w = 640, g_h = 360;
static int got, resets, g_refeed;
/* 重建会话后必须从随机接入点重新起解：续喂到 GOP 中间，驱动 ref list
 * 是空的，每一帧都 "Couldn't find ref. frame 0"，硬件把 ref 地址当地址 0
 * 读，通常几帧内再次静默挂死（soak 实测重开后 8 帧就死）。
 * 判据在 now_s() 下面的 RAP 门控状态机里（g_rap_st），这里不再单独存布尔量。
 */
/* ---- 重建事务对象（§3.2.2）----
 * 对外可见的状态只有两种：VS_RUN(sess=N) 或 VS_DOWN(fd<0)。事务就是那个
 * "只在这两种状态之间搬东西"的过程，中间态不许被事务外的人看到。
 */
enum tx_phase { TX_IDLE, TX_PREPARE, TX_BODY, TX_COMMIT, TX_ABORT };

struct vdec_tx {
	unsigned id;		/* txid，日志对账用 */
	enum vev why;
	int level;		/* L1/L2/L3 */
	unsigned sess_before;	/* 进入时的 g_sess：commit 之前不许变 */
	int hard;		/* = (level == LVL_L3) */
	double t0, deadline;	/* 预算按时间，不按次数 */
	int tries;		/* 尝试计数（与会话代数分开记） */
	enum tx_phase phase;
};

static struct vdec_tx g_tx = { .phase = TX_IDLE };
static int g_force_reinit_at;	/* 0=未启用 */
static int g_mark_first;	/* reinit 后等待首帧，打一行供脚本同步 */
/* 计时：把"纯解码吞吐"从启动/收尾/写盘里剥出来 */
static int got_queued;
static double t_first_q, t_last_q, t_first_rx, t_last_rx, t_write_acc, t_tm_acc;
/* 分解计时：谁在让流水线变慢——读码流(rd)/喂解码器(feed)/等出帧(dq)/
 * 提交上屏(sub，含 Renderer 内部等 vblank 的配速时间)。
 * 不算清楚这三项，一卡就只能靠猜是"硬解慢"还是"上屏慢"。
 */
static double t_rd_acc, t_dq_acc, t_sub_acc, t_qb_acc, t_poll_acc, t_pump_acc;
/* RDSPLIT：把 t_rd_acc 拆成 compact(memmove)/fill(read 系统调用)/scan(找起始码+SEI 解析) */
static double t_cpt_acc, t_fil_acc; static int n_cpt, n_fil, n_rd;
static double t_hist[4]; static int n_hist[4]; static size_t b_hist[4];
static double t_slp_acc; static int n_slp; static double t_frame0;	/* 播放器自己配速睡觉的时间 */
/* 配速提前量（ms，tgt = due - 本值/1000）：present 自己会等一个 vblank，
 * 睡到 due 再提交等于把提交时刻的相位交给调度器，落在 vblank 边界之后就
 * 白等一整格。取半个刷新周期当前移，和 RAW 管道（run_raw_sink 的
 * tgt = due - vbl/2）同一套；PACE_FWD=ms 可直接覆盖（调参/对照用）。 */
static double g_pace_fwd_ms;
static double t_loop;	/* 上一轮主循环的时刻，用来识别"进程被冻住过" */

/* 编解码格式。驱动侧 meson-vdec 两种都支持（vdec_platform.c 的 sm1/g12
 * 表里都有 V4L2_PIX_FMT_H264 + g12a_h264.bin），用户态原先只认 HEVC：
 * S_FMT 写死 HEVC、NAL 头按 2 字节解、宽高只从 HEVC SPS 里拿。
 * g_h264=1 时这三处换实现，其余（会话事务/渲染/音频/控制口）一行不动。
 * 由 CODEC=h264 指定，没指定就按码流首个 NAL 自动识别。
 */
static int g_h264;

static int nal_type(const unsigned char *p)
{
	if (g_h264)
		return p[0] & 0x1f;	/* H.264：1 字节头，type 在低 5 位 */
	return (p[0] >> 1) & 0x3f;	/* HEVC：2 字节头 */
}

/* HEVC：VCL 只有 0..9（TRAIL/TSA/STSA/RADL/RASL）和 16..21（BLA/IDR/CRA），
 * 10..15 与 22..31 是保留值——旧实现写 `t <= 31` 把它们也算成 VCL，
 * 一旦片源真的出现保留类型，AU 会被凭空切断。
 * H.264：VCL 是 1..5（非 IDR 片=1、分区 A/B/C=2..4、IDR=5），
 * 6=SEI、7=SPS、8=PPS、9=AUD。 */
static int nal_vcl(int t)
{
	if (g_h264)
		return t >= 1 && t <= 5;
	return t <= 9 || (t >= 16 && t <= 21);
}

/* 出现在 AU 之前、本身属于下一个 AU 的 NAL（HEVC 的 VPS/SPS/PPS/AUD，
 * H.264 的 SEI/SPS/PPS/AUD）。见到它就说明上一个 AU 已经收口。
 *
 * HEVC 的 prefix SEI（39）故意不在这里：它是"下一帧"的开头，但同图的
 * 后续 slice 之间也可能插 SEI（编码器把 SLI/解码单元信息插在 slice 之间），
 * 见到 39 就收口会把多 slice 的一帧拆成两个 AU。改由扫描循环按"下一个
 * VCL 是不是新图像"来定它归哪一边（挂起边界 s_pend_cut）。 */
static int nal_iru(int t)
{
	if (g_h264)
		return t == 6 || t == 7 || t == 8 || t == 9;
	return t == 32 || t == 33 || t == 34 || t == 35 || t == 41;
}

/* H.264 的 AU 边界藏在 slice 头里：first_mb_in_slice==0 表示新图像开始
 * （ue(v) 的首比特为 1）。容器解出来的裸流通常不带 AUD，不判这一位就会
 * 把整段 GOP 当一个 AU 喂给驱动——驱动只按第一个 slice 建参考帧，
 * 后面全解错。多 slice 的图像靠这一位才不会被切断。
 */
static int h264_new_pic(const unsigned char *nal, size_t n)
{
	size_t i;

	for (i = 1; i < n && i < 16; i++) {	/* 跳过 NAL 头 */
		unsigned char c = nal[i];

		if (c == 0 || c == 3)	/* 前导零 / 防竞争 03 都不参与 */
			continue;
		return (c & 0x80) != 0;
	}
	return 0;
}

/* HEVC 同理，判据是 slice_segment_header() 的第一个比特：
 * first_slice_segment_in_pic_flag。它在 2 字节 NAL 头之后的第一个 RBSP
 * 字节的最高位，且防竞争字节不可能插在最前面（前面是 NAL 头，不是 00 00），
 * 所以直接读 nal[2] & 0x80，不用跳零、不用去 03。
 * 不判这一位的话，多 slice 的一帧（x265 --slices、广播级 4K 常见）会被
 * 当成 N 个 AU 喂给驱动：驱动按 vififo offset 对 timestamps，帧号/POC/DPB
 * 全部错位 —— 屏上就是花屏、马赛克。见 design §1.4。
 */
static int hevc_new_pic(const unsigned char *nal, size_t n)
{
	if (n < 3)	/* 连首字节都没有，不可能是有效 slice：不切断 */
		return 0;
	return (nal[2] & 0x80) != 0;
}

static int slice_new_pic(const unsigned char *nal, size_t n)
{
	return g_h264 ? h264_new_pic(nal, n) : hevc_new_pic(nal, n);
}

/* NAL 投票判格式：HEVC 的 VPS/SPS/PPS/AUD/SEI 是 0x40/0x42/0x44/0x46/0x4e，
 * H.264 的 SPS/PPS/AUD/SEI 是 0x67/0x68/0x09/0x06。
 *
 * 只看首个 NAL 会翻车：x265 默认带 AUD（type 35 → 0x46），按 H.264 读是
 * SEI(6)，于是整条 HEVC 流被当成 H.264 喂给 H.264 解码器，一帧不出。
 * 改成对前若干个 NAL 投票，并用 HEVC 二字节 NAL 头的强约束判票：
 * nuh_layer_id 通常为 0、nuh_temporal_id_plus1≥1 ⇒ 第二个头字节恰好是 0x01..0x07；
 * H.264 的 VCL NAL（first_mb_in_slice 的 ue(v) 首比特为 1 ⇒ ≥0x80）几乎不会落进来。
 * 返回 1=H.264，0=HEVC，-1=看不出来。
 */
static int codec_detect(const unsigned char *buf, size_t n)
{
	size_t i;
	int hevc_vote = 0, h264_vote = 0;

	for (i = 0; i + 5 < n && hevc_vote + h264_vote < 64; i++) {
		unsigned char b0, b1;
		int hevc_t, h264_t;

		if (!(buf[i] == 0 && buf[i+1] == 0 && buf[i+2] == 1))
			continue;
		/* 起始码后面又跟一根起始码：不是 NAL 头，跳过 */
		if (buf[i+3] == 0 && buf[i+4] == 0)
			continue;
		b0 = buf[i+3];
		b1 = buf[i+4];
		hevc_t = (b0 >> 1) & 0x3f;
		h264_t = b0 & 0x1f;
		/* 判据是"第二个头字节 ∈ 0x01..0x07"（layer_id=0、temporal_id_plus1≥1）：
		 * H.264 的 VCL NAL 里这个位置是 first_mb_in_slice 的 ue(v)，
		 * 首图像 first_mb=0 ⇒ 首比特为 1 ⇒ ≥0x80，落不进这 7 个值。
		 * 单看 b0 不行：0x41(非 IDR 参考帧) 按 HEVC 读正好是 VPS 的 0x40 邻位。
		 */
		if (b1 >= 1 && b1 <= 7) {
			if (hevc_t == 32 || hevc_t == 33 || hevc_t == 34 ||
			    hevc_t == 35 || hevc_t == 39)
				hevc_vote += 6;	/* VPS/SPS/PPS/AUD/SEI 前导 */
			else
				hevc_vote += 3;
			continue;
		}
		if (b0 & 0x80)
			continue;
		if (h264_t == 7 || h264_t == 8 || h264_t == 9)
			h264_vote += 6;		/* SPS/PPS/AUD */
		else if (h264_t == 1 || h264_t == 5 || h264_t == 6)
			h264_vote += 2;
	}
	if (!hevc_vote && !h264_vote)
		return -1;
	return hevc_vote >= h264_vote ? 0 : 1;
}

/* ---- §4.3.6 交叉校验：VUI（原始语法）vs V4L2 capture format（驱动翻译过）----
 * 只用来报警，一律以 VUI 为准：stateful vdec 驱动不一定填真值，常见是
 * 只给默认值（REC709/full）。所以这四个数不参与任何计算，只喂 color_report()。
 * -1 = 还没拿到格式（G/S_FMT 之前）。
 */
static int g_v4l_cs = -1, g_v4l_xf = -1, g_v4l_enc = -1, g_v4l_q = -1;

static void v4l_color_read(const struct v4l2_format *f)
{
	if (g_mp) {
		g_v4l_cs = (int)f->fmt.pix_mp.colorspace;
		g_v4l_xf = (int)f->fmt.pix_mp.xfer_func;
		g_v4l_enc = (int)f->fmt.pix_mp.ycbcr_enc;
		g_v4l_q = (int)f->fmt.pix_mp.quantization;
	} else {
		g_v4l_cs = (int)f->fmt.pix.colorspace;
		g_v4l_xf = (int)f->fmt.pix.xfer_func;
		g_v4l_enc = (int)f->fmt.pix.ycbcr_enc;
		g_v4l_q = (int)f->fmt.pix.quantization;
	}
}

/* V4L2 枚举 → 码流枚举。对不上（没写/是 DEFAULT）返 0 = 不参与比较。
 * DCI-P3 故意映射到 11 而不是 12：它和 Display P3 白点不同，并过去就成了
 * "一致"，而实际上色域窄一截——宁可让日志说它不一致。 */
static int v4l_prim(int cs)
{
	switch (cs) {
	case V4L2_COLORSPACE_REC709:
	case V4L2_COLORSPACE_SRGB:	return 1;
	case V4L2_COLORSPACE_BT2020:	return 9;
	case V4L2_COLORSPACE_DCI_P3:	return 11;
	default:			return 0;
	}
}

static int v4l_tf(int xf)
{
	switch (xf) {
	case V4L2_XFER_FUNC_709:
	case V4L2_XFER_FUNC_SRGB:	return 1;
	case V4L2_XFER_FUNC_SMPTE2084:	return 16;
	default:			return 0;
	}
}

static int v4l_mat(int enc)
{
	switch (enc) {
	case V4L2_YCBCR_ENC_709:	return 1;
	case V4L2_YCBCR_ENC_BT2020:	return 9;
	default:			return 0;
	}
}

static int v4l_rng(int q)
{
	if (q == V4L2_QUANTIZATION_FULL_RANGE) return 1;
	if (q == V4L2_QUANTIZATION_LIM_RANGE) return 0;
	return -1;
}

static const char *v4l_cs_name(int cs)
{
	switch (cs) {
	case V4L2_COLORSPACE_DEFAULT:		return "default";
	case V4L2_COLORSPACE_SMPTE170M:		return "smpte170m";
	case V4L2_COLORSPACE_SMPTE240M:		return "smpte240m";
	case V4L2_COLORSPACE_REC709:		return "bt709";
	case V4L2_COLORSPACE_BT878:		return "bt878";
	case V4L2_COLORSPACE_470_SYSTEM_M:	return "470m";
	case V4L2_COLORSPACE_470_SYSTEM_BG:	return "470bg";
	case V4L2_COLORSPACE_JPEG:		return "jpeg";
	case V4L2_COLORSPACE_SRGB:		return "srgb";
	case V4L2_COLORSPACE_OPRGB:		return "oprgb";
	case V4L2_COLORSPACE_BT2020:		return "bt2020";
	case V4L2_COLORSPACE_RAW:		return "raw";
#ifdef V4L2_COLORSPACE_DCI_P3
	case V4L2_COLORSPACE_DCI_P3:		return "dcip3";
#endif
	default:				return "其它";
	}
}

static const char *v4l_xf_name(int xf)
{
	switch (xf) {
	case V4L2_XFER_FUNC_DEFAULT:	return "default";
	case V4L2_XFER_FUNC_709:	return "bt709";
	case V4L2_XFER_FUNC_SRGB:	return "srgb";
	case V4L2_XFER_FUNC_OPRGB:	return "oprgb";
	case V4L2_XFER_FUNC_SMPTE240M:	return "smpte240m";
	case V4L2_XFER_FUNC_NONE:	return "none";
	case V4L2_XFER_FUNC_DCI_P3:	return "dcip3";
	case V4L2_XFER_FUNC_SMPTE2084:	return "pq";
	default:			return "其它";
	}
}

static const char *v4l_enc_name(int enc)
{
	switch (enc) {
	case V4L2_YCBCR_ENC_DEFAULT:	return "default";
	case V4L2_YCBCR_ENC_601:	return "601";
	case V4L2_YCBCR_ENC_709:	return "709";
	case V4L2_YCBCR_ENC_XV601:	return "xv601";
	case V4L2_YCBCR_ENC_XV709:	return "xv709";
	case V4L2_YCBCR_ENC_SYCC:	return "sycc";
	case V4L2_YCBCR_ENC_BT2020:	return "bt2020";
	case V4L2_YCBCR_ENC_BT2020_CONST_LUM: return "bt2020cl";
	case V4L2_YCBCR_ENC_SMPTE240M:	return "smpte240m";
	default:			return "其它";
	}
}

static const char *v4l_q_name(int q)
{
	switch (q) {
	case V4L2_QUANTIZATION_DEFAULT:		return "default";
	case V4L2_QUANTIZATION_FULL_RANGE:	return "full";
	case V4L2_QUANTIZATION_LIM_RANGE:	return "limited";
	default:				return "其它";
	}
}

static const char *cmx_mat_name(int m)
{
	switch (m) {
	case 0:  return "GBR";
	case 1:  return "BT.709";
	case 9:  return "BT.2020NCL";
	case 10: return "BT.2020CL";
	case 14: return "ICtCp";
	default: return "其它";
	}
}

/* ---- §4.3.8：一条完整的 COLOR: 行 ----
 * 只在内容信号真的变了才打印（四个 int + 三个 double 全比较）：
 * 单片段全片一条，混剪片在切换点各一条——§4.3.8「切换点前后两帧 COLOR: 行不同、
 * 无闪帧」就是靠这个判的。每帧成本是一次 memcmp，可以无条件每帧调。
 */
static struct ColorMetadata g_crep;
static int g_crep_v4l[4] = { -2, -2, -2, -2 };
static int g_crep_valid;

static void color_report(void)
{
	struct ColorMetadata *c = &g_cm;
	int v[4] = { g_v4l_cs, g_v4l_xf, g_v4l_enc, g_v4l_q };
	const char *src;
	int have, bad = 0;

	if (g_crep_valid && !memcmp(&g_crep, c, sizeof(*c)) &&
	    !memcmp(g_crep_v4l, v, sizeof(v)))
		return;
	g_crep = *c;
	memcpy(g_crep_v4l, v, sizeof(v));
	g_crep_valid = 1;

	have = c->primaries || c->transfer || c->matrix ||
	       c->max_cll > 0.0f || c->mastering_max_luminance > 0.0f;
	if (!have) {
		/* 回退值必须说出来：静默用默认=之前那个查不出来的老问题 */
		printf("COLOR: 无元数据，回退默认（峰值兜底 1000nits，"
		       "HDR 开关按 HDR=，色域按 709 透传）\n");
		return;
	}

	if (getenv("TM_SRC_PEAK"))
		src = "TM_SRC_PEAK";
	else if (c->max_cll > 0.0f)
		src = "SEI144 maxCLL";
	else if (c->mastering_max_luminance > 0.0f)
		src = "SEI137 母版";
	else
		src = "兜底";

	/* 0 一律是"码流没写"，别借用枚举里的 0（matrix=0 是 GBR，
	 * 但这里 0 的含义是"没标"，打印成 GBR 会误导）。 */
	printf("COLOR: VUI=%s/%s/%s/%s %s (p=%d tf=%d mx=%d rng=%d)"
	       " | 峰值=%.0f nits(%s) 母版=%.4g/%.4g nits",
	       c->primaries ? cm_gamut() : "未标",
	       cm_tf_name(),
	       c->matrix ? cmx_mat_name(c->matrix) : "未标",
	       c->range ? "full" : "limited",
	       c->bit_depth ? (c->bit_depth == 10 ? "10bit" :
			       c->bit_depth == 12 ? "12bit" : "8bit") : "bd未标",
	       c->primaries, c->transfer, c->matrix, c->range,
	       csig_peak() > 0.0 ? csig_peak() : 0.0, src,
	       c->mastering_max_luminance, c->mastering_min_luminance);

	if (g_v4l_cs < 0) {
		printf(" | V4L2=未读到（G/S_FMT 之前）\n");
		return;
	}

	/* §4.3.6 交叉校验：只报警，一律用 VUI（原始语法）。
	 * 驱动字段是 DEFAULT/没写时映射成 0 = 不参与比较，不冤枉它。 */
	if (c->primaries && v4l_prim(g_v4l_cs) && v4l_prim(g_v4l_cs) != c->primaries)
		bad++;
	if (c->transfer && v4l_tf(g_v4l_xf) && v4l_tf(g_v4l_xf) != c->transfer)
		bad++;
	if (c->matrix && v4l_mat(g_v4l_enc) && v4l_mat(g_v4l_enc) != c->matrix)
		bad++;
	if (v4l_rng(g_v4l_q) >= 0 && v4l_rng(g_v4l_q) != c->range)
		bad++;

	printf(" | V4L2=%s/%s/%s/%s（%s）\n",
	       v4l_cs_name(g_v4l_cs), v4l_xf_name(g_v4l_xf),
	       v4l_enc_name(g_v4l_enc), v4l_q_name(g_v4l_q),
	       bad ? "不一致，用 VUI" : "一致");
}

/* ---- 会话内的每个步骤都返回 0 / -errno ----
 * 生命周期（vdec_open/close）靠这些返回值决定"重试还是放弃"，
 * 所以这里一律不许 die()，也不许自己吞错误继续往下走。
 */
static int s_fmt_cap(unsigned w, unsigned h)
{
	struct v4l2_format f = {0};

	f.type = CAP_T;

	/* 单平面（cedrus）只认 NV12（cedrus_video.c 没有任何 _mplane ops，
	 * 填 NV12M/MPLANE 直接 EINVAL）；多平面（meson）只认 NV12M 且必须
	 * num_planes=2。bytesperline/sizeimage 一律留 0 —— 驱动的对齐规则
	 * 各不相同（cedrus: bpl=ALIGN(w,16)、h=ALIGN(h,16)），自算必错，
	 * 之后一律以 G_FMT 回填的值为准。 */
	if (g_mp) {
		f.fmt.pix_mp.width = w;
		f.fmt.pix_mp.height = h;
		f.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_NV12M;
		f.fmt.pix_mp.num_planes = 2;
		f.fmt.pix_mp.field = V4L2_FIELD_NONE;
		f.fmt.pix_mp.plane_fmt[0].bytesperline = 0;
		f.fmt.pix_mp.plane_fmt[0].sizeimage = 0;
		f.fmt.pix_mp.plane_fmt[1].bytesperline = 0;
		f.fmt.pix_mp.plane_fmt[1].sizeimage = 0;
	} else {
		f.fmt.pix.width = w;
		f.fmt.pix.height = h;
		f.fmt.pix.pixelformat = V4L2_PIX_FMT_NV12;
		f.fmt.pix.field = V4L2_FIELD_NONE;
		f.fmt.pix.bytesperline = 0;
		f.fmt.pix.sizeimage = 0;
	}
	if (xioctl(fd, VIDIOC_S_FMT, &f) < 0) {
		printf("S_FMT CAP %ux%u 失败: %s\n", w, h, strerror(errno));
		return -errno;
	}
	if (g_mp) {
		g_w = f.fmt.pix_mp.width;
		g_h = f.fmt.pix_mp.height;
		g_cap_planes = f.fmt.pix_mp.num_planes;
		v4l_color_read(&f);
		printf("S_FMT CAP : %ux%u pf=%08x planes=%u bpl=%u/%u "
		       "sizeimage=%u/%u\n", g_w, g_h, f.fmt.pix_mp.pixelformat,
		       f.fmt.pix_mp.num_planes,
		       f.fmt.pix_mp.plane_fmt[0].bytesperline,
		       f.fmt.pix_mp.plane_fmt[1].bytesperline,
		       f.fmt.pix_mp.plane_fmt[0].sizeimage,
		       f.fmt.pix_mp.plane_fmt[1].sizeimage);
	} else {
		g_w = f.fmt.pix.width;
		g_h = f.fmt.pix.height;
		g_cap_planes = 1;
		v4l_color_read(&f);
		printf("S_FMT CAP : %ux%u pf=%08x bpl=%u sizeimage=%u\n", g_w, g_h,
		       f.fmt.pix.pixelformat, f.fmt.pix.bytesperline,
		       f.fmt.pix.sizeimage);
	}
	return 0;
}

static void g_fmt_cap(void)
{
	struct v4l2_format f = {0};

	f.type = CAP_T;
	if (xioctl(fd, VIDIOC_G_FMT, &f) < 0) return;
	if (g_mp) {
		g_w = f.fmt.pix_mp.width;
		g_h = f.fmt.pix_mp.height;
		g_cap_planes = f.fmt.pix_mp.num_planes;
	} else {
		g_w = f.fmt.pix.width;
		g_h = f.fmt.pix.height;
		g_cap_planes = 1;
	}
	v4l_color_read(&f);
	/* §4.3.6 要实测的一行：meson vdec 到底填不填这四个字段？
	 * 只打印，不参与计算（真值一律取 VUI）。 */
	printf("G_FMT CAP : %ux%u cs=%s xf=%s enc=%s q=%s\n",
	       g_w, g_h, v4l_cs_name(g_v4l_cs), v4l_xf_name(g_v4l_xf),
	       v4l_enc_name(g_v4l_enc), v4l_q_name(g_v4l_q));
}

static void cap_release(void)
{
	struct v4l2_requestbuffers rb = {0};
	unsigned i;
	int p;

	for (i = 0; i < cap_count; i++) {
		if (g_mp) {
			/* 多平面：每个 plane 各自一块独立映射，逐个撤 */
			for (p = 0; p < VIDEO_MAX_PLANES; p++)
				if (capbuf[i].mem[p])
					munmap(capbuf[i].mem[p], capbuf[i].len[p]);
		} else if (capbuf[i].mem[0]) {
			/* 单平面：mem[1] 只是 mem[0]+Y 面的别名，munmap 只能
			 * 对基址做一次，长度就是 len[0]（已含 UV） */
			munmap(capbuf[i].mem[0], capbuf[i].len[0]);
		}
		for (p = 0; p < VIDEO_MAX_PLANES; p++) {
			capbuf[i].mem[p] = NULL;
			capbuf[i].len[p] = 0;
			capbuf[i].mem2[p] = NULL;
		}
	}
	cap_count = 0;
	rb.type = CAP_T;
	rb.memory = cap_memory;
	rb.count = 0;
	xioctl(fd, VIDIOC_REQBUFS, &rb);
}

/* 导出的 dmabuf fd 是**给别人的引用**（Renderer/fb），队列释放不会
 * 回收它们；每一条 realloc / close 路径都必须自己关，否则每次 seek
 * 漏 2×cap_count 个 fd。
 */
static void close_cap_dmabufs(void)
{
	unsigned i;
	int p;

	for (i = 0; i < cap_count; i++) {
		if (g_mp) {
			/* 多平面：Y/UV 是两个各自 EXPBUF 出来的 fd */
			for (p = 0; p < 2; p++)
				if (capbuf[i].dmabuf[p] >= 0)
					close(capbuf[i].dmabuf[p]);
		} else if (capbuf[i].dmabuf[0] >= 0) {
			/* 单平面：dmabuf[1] 与 dmabuf[0] 是同一个 fd，只关一次 */
			close(capbuf[i].dmabuf[0]);
		}
		for (p = 0; p < 2; p++)
			capbuf[i].dmabuf[p] = -1;
	}
}

/* ---- 采集缓冲的来源 ------------------------------------------------
 * MMAP  = 驱动自己在 vb2 里分配，我们只 mmap 出来用。
 * DMABUF= 我们自己从 /dev/dma_heap/reserved 分配，每个 plane 一个 fd，
 *         既塞进 CAPTURE 队列，也自己 mmap 出来读写。
 *
 * 实测（X96 / meson-vdec，1080p HEVC，/tmp/d3.c）：同一段 CPU 逐字节
 * LUT 写，驱动 MMAP 缓冲只有 6.1 MB/s，dma_heap 缓冲 130~155 MB/s，
 * 差 25 倍。差别在内存位置——vb2 的缓冲落在 VPU 那侧的 carveout，
 * CPU 访问要过 uncached + IOMMU。TM 这种要逐像素过 CPU 的路径全靠它；
 * 纯零拷贝上屏用不着（EXPBUF 导出的 fd 直接给 DRM 就够）。
 */

/* sizeimage 一律用驱动 G_FMT 之后填的值：自算的 w*h 比它少一截对齐
 * 余量（1080p 少 24576 字节），拿去 QBUF 直接 EINVAL。 */
/* 单平面 NV12 的几何：一块 buffer，Y 在前、UV 紧跟其后。
 * UV 起址由驱动按它自己的行/高对齐排版（cedrus: bpl=ALIGN(w,16)、
 * h=ALIGN(h,16)），所以只能从 sizeimage 反推，不能拿 bpl*h 硬算 ——
 * 1080p 上差 8 行 = 15360 字节，UV 整体错位、画面变花屏。
 * sizeimage = Y + UV = Y*3/2  =>  Y = sizeimage*2/3，再按 bpl 取整。
 */
static int cap_geom(void)
{
	struct v4l2_format f = {0};
	unsigned long long ysz;

	f.type = CAP_T;
	if (xioctl(fd, VIDIOC_G_FMT, &f) < 0) {
		printf("G_FMT CAP 失败: %s\n", strerror(errno));
		return -errno;
	}
	if (g_mp) {
		/* 多平面：两块**独立**缓冲，YU 各自有 sizeimage/bytesperline，
		 * UV 不在 Y 之后 —— 这块几何直接取自驱动，不用反推。 */
		g_cap_planes = f.fmt.pix_mp.num_planes;
		cap_psize[0] = f.fmt.pix_mp.plane_fmt[0].sizeimage;
		cap_psize[1] = f.fmt.pix_mp.num_planes > 1
			     ? f.fmt.pix_mp.plane_fmt[1].sizeimage : 0;
		cap_bpl = f.fmt.pix_mp.plane_fmt[0].bytesperline
			  ? f.fmt.pix_mp.plane_fmt[0].bytesperline
			  : f.fmt.pix_mp.width;
		cap_bpl2 = f.fmt.pix_mp.plane_fmt[1].bytesperline
			   ? f.fmt.pix_mp.plane_fmt[1].bytesperline
			   : f.fmt.pix_mp.width;	/* NV12M 的 C 面一行 = w */
		cap_ysize = cap_psize[0];
		if (!cap_bpl || !cap_psize[0] || !cap_psize[1]) {
			printf("G_FMT CAP 多平面几何不可用(planes=%u bpl=%u Y=%u C=%u)\n",
			       f.fmt.pix_mp.num_planes, cap_bpl, cap_psize[0],
			       cap_psize[1]);
			return -EINVAL;
		}
		printf("cap geom(mplane): %ux%u planes=%u bpl=%u Y=%u C=%u\n",
		       f.fmt.pix_mp.width, f.fmt.pix_mp.height,
		       f.fmt.pix_mp.num_planes, cap_bpl, cap_psize[0],
		       cap_psize[1]);
		return 0;
	}
	g_cap_planes = 1;
	cap_psize[0] = f.fmt.pix.sizeimage;
	cap_psize[1] = 0;
	cap_bpl = f.fmt.pix.bytesperline ? f.fmt.pix.bytesperline : f.fmt.pix.width;
	cap_bpl2 = 0;	/* 单平面：C 面跟 Y 面同一个 pitch */
	cap_ysize = 0;
	if (cap_psize[0] && cap_bpl)
		cap_ysize = (unsigned)((ysz = (unsigned long long)cap_psize[0] * 2 / 3)
				       / cap_bpl * cap_bpl);
	if (!cap_bpl || !cap_ysize || cap_ysize >= cap_psize[0]) {
		printf("G_FMT CAP 几何不可用(bpl=%u sizeimage=%u Y=%u)\n",
		       cap_bpl, cap_psize[0], cap_ysize);
		return -EINVAL;
	}
	printf("cap geom: %ux%u bpl=%u sizeimage=%u Y=%u C=%u\n",
	       f.fmt.pix.width, f.fmt.pix.height, cap_bpl, cap_psize[0],
	       cap_ysize, cap_psize[0] - cap_ysize);
	return 0;
}

static int dma_heap_alloc(size_t len)
{
	struct dma_heap_allocation_data da = {0};
	int h;

	h = open("/dev/dma_heap/reserved", O_RDWR | O_CLOEXEC);
	if (h < 0)
		return -1;
	da.len = len;
	da.fd_flags = O_RDWR | O_CLOEXEC;
	if (ioctl(h, DMA_HEAP_IOCTL_ALLOC, &da) < 0) {
		close(h);
		return -1;
	}
	close(h);
	return (int)da.fd;
}

/* CmaFree（kB）。读不到返回 0 表示"不知道"，调用方沿用老行为。 */
static unsigned long cma_free_kb(void)
{
	char buf[1024];
	FILE *f = fopen("/proc/meminfo", "r");
	unsigned long kb = 0;

	if (!f)
		return 0;
	while (fgets(buf, sizeof buf, f)) {
		if (sscanf(buf, "CmaFree: %lu kB", &kb) == 1)
			break;
	}
	fclose(f);
	return kb;
}

/* 这张 capture buffer 大概占多少 CMA。实测 3840x1600 一张 12324864 字节，
 * 1920x1088 一张 3133440（= w*h*1.5）；按 2.2 倍估是为了**宁少不多**：
 * 估小了只会少要几张，估大了就又会撞 ENOMEM —— 而 ENOMEM 会把已经分配
 * 出去的那几张留在驱动里再也收不回来（实测一次 seek 漏 185 MB，漏三次
 * CMA 见底，桌面连 scanout 都分不出来，屏幕上就是"快进卡死"）。
 */
static unsigned long cap_est_bytes(unsigned w, unsigned h)
{
	if (!w || !h)
		return 12u << 20;	/* 没给分辨率就按 4K 一张估 */
	return (unsigned long)w * h * 22 / 10 + (64u << 10);
}

static int cap_setup(unsigned w, unsigned h)
{
	struct v4l2_requestbuffers rb = {0};
	unsigned i;
	int p, r = 0;

	unsigned want = NBUF_CAP_MAX;

	cap_release();
	if (getenv("CAPBUF")) {
		int v = atoi(getenv("CAPBUF"));
		if (v > 0) want = v > NBUF_CAP_MAX ? NBUF_CAP_MAX : (unsigned)v;
	} else {
		want = NBUF_CAP();
		/* 大帧（>2048x1200）默认加深到 24：HOLDREC 自动档在 4K 上要压
		 * 6 张，20 张池子扣掉 out 端的 8 张 inflight 就只剩 6 张可转，
		 * 配速一抖就 STARVE/冻结。24 是 meson 驱动给得动的上限（要 26
		 * 也只回 24，见上方 CAPBUF=32 那条注释），再大没有意义。
		 * 池子加深会让**首帧**更灰（20→102.8 / 24→136.9 Y 均值），但
		 * SEEDDUP 首帧本来就丢，这条不再作数。
		 */
		if ((unsigned long)w * h > 2048UL * 1200 && want < 24)
			want = 24;
	}
	cap_memory = getenv("CAPDMABUF") ? V4L2_MEMORY_DMABUF
					 : V4L2_MEMORY_MMAP;
	rb.type = CAP_T;
	rb.memory = cap_memory;
	/* CMA 紧张时会话直接开不出来。4K（3840x1600 双平面）一张 capture
	 * buffer 9.2 MB，20 张就是 185 MB **连续** CMA —— 快进 seek 要重开
	 * 会话，这时上一段播放已经让 CMA 碎片化/被占，REQBUFS 返回 ENOMEM。
	 * 老代码把错误原样抛给重建事务，事务拿同样的 20 张重试 12 次、耗掉
	 * 3 秒预算后 FATAL 退出：屏幕一黑，就是"快进卡死"。
	 * 这里就地降档：少几张仍能出帧，开不出流才真没救。
	 */
	{
		unsigned floor = getenv("CAPBUFMIN")
					 ? (unsigned)atoi(getenv("CAPBUFMIN"))
					 : 6;

		if (floor < 2)
			floor = 2;
		/* 开局先按 CmaFree 算能开几张：只要不撞 ENOMEM，驱动就不会把
		 * 分到一半的 buffer 留在自己手里（CAPRESERVE 单位 MB，默认 96，
		 * 留给桌面 scanout / GL 纹理）。
		 */
		{
			unsigned long freekb = cma_free_kb();
			unsigned long reserve = getenv("CAPRESERVE")
						? (unsigned long)atoi(getenv("CAPRESERVE"))
						: 96;
			unsigned long est = cap_est_bytes(w, h) >> 10;
			unsigned long n;

			if (freekb && est) {
				unsigned long budget = freekb >
					reserve * 1024 ? freekb - reserve * 1024 : 0;

				n = budget / est;
				if (n < floor)
					n = floor;
				if (n < want) {
					printf("CAPBUF: CMA 剩 %lu MB，约 %lu MB/张"
					       " → 要 %lu 张（原 %u）\n",
					       freekb / 1024, est / 1024, n, want);
					fflush(stdout);
					want = (unsigned)n;
				}
			}
		}
		for (;;) {
			rb.count = want;
			if (xioctl(fd, VIDIOC_REQBUFS, &rb) == 0)
				break;
			if (errno != ENOMEM || want <= floor) {
				printf("REQBUFS cap 失败: %s (count=%u)\n",
				       strerror(errno), want);
				return -errno;
			}
			{
				unsigned next = want > 12 ? 12
					     : (want > 8 ? 8 : floor);

				printf("REQBUFS cap ENOMEM(count=%u)，降档到 %u 重试\n",
				       want, next);
				fflush(stdout);
				want = next;
			}
		}
	}
	/* DMABUF 模式必须按驱动返回的数量**全部** QBUF：meson vdec 会把
	 * count 抬到 16，只喂一部分时它不报错、STREAMON 也返回 0，但永远
	 * 不出帧（实测 8/16 一帧都没有、16/16 立刻正常）。MMAP 模式沿用
	 * 旧策略，多要的留着不用。 */
	if (cap_memory == V4L2_MEMORY_DMABUF)
		cap_count = rb.count > NBUF_CAP_MAX ? NBUF_CAP_MAX : rb.count;
	else
		cap_count = rb.count > want ? want : rb.count;
	printf("cap buffers=%u (%s)\n", cap_count,
	       cap_memory == V4L2_MEMORY_DMABUF ? "dmabuf" : "mmap");

	for (i = 0; i < NBUF_CAP_MAX; i++)	/* fail 路径靠 -1 判断关不关 */
		for (p = 0; p < 2; p++)
			capbuf[i].dmabuf[p] = -1;

	r = cap_geom();
	if (r)
		goto fail;
	if (cap_memory == V4L2_MEMORY_DMABUF && !cap_psize[0]) {
		printf("G_FMT CAP sizeimage 没填，没法按 dmabuf 分配\n");
		r = -EINVAL;
		goto fail;
	}

	for (i = 0; i < cap_count; i++) {
		struct vbuf vb;
		int np = g_mp ? (int)g_cap_planes : 1;

		vb_prep(&vb, CAP_T, cap_memory, i);

		if (cap_memory == V4L2_MEMORY_DMABUF) {
			/* 每块平面一个 dma_heap 的 fd（多平面时 Y/C 是两块
			 * 独立缓冲，不是同一块靠偏移分）。
			 */
			for (p = 0; p < np; p++) {
				int hfd = dma_heap_alloc(g_mp ? cap_psize[p]
							     : cap_psize[0]);

				if (hfd < 0) {
					printf("dma_heap cap[%u/%d] 失败: %s\n",
					       i, p, strerror(errno));
					r = -errno;
					goto fail;
				}
				capbuf[i].dmabuf[p] = hfd;
				capbuf[i].len[p] = g_mp ? cap_psize[p]
							: cap_psize[0] - (p ? cap_ysize : 0);
				capbuf[i].mem[p] = mmap(NULL, g_mp ? cap_psize[p]
							   : cap_psize[0],
							PROT_READ | PROT_WRITE,
							MAP_SHARED, hfd, 0);
				if (capbuf[i].mem[p] == MAP_FAILED) {
					capbuf[i].mem[p] = NULL;
					printf("mmap cap[%u/%d] 失败: %s\n",
					       i, p, strerror(errno));
					r = -errno;
					goto fail;
				}
				vb_set_fd(&vb, p, hfd);
				vb_set_len(&vb, p, g_mp ? cap_psize[p]
							: cap_psize[0]);
			}
			if (!g_mp) {
				/* 单平面：UV 在同一块里，mem[1] 只是 Y 之后的
				 * 别名（回收时只能按基址 munmap 一次）。
				 */
				capbuf[i].dmabuf[1] = capbuf[i].dmabuf[0];
				capbuf[i].mem[1] = (unsigned char *)capbuf[i].mem[0]
						 + cap_ysize;
			}
		} else {
			if (xioctl(fd, VIDIOC_QUERYBUF, &vb.b) < 0) {
				printf("QUERYBUF cap[%u] 失败: %s\n", i,
				       strerror(errno));
				r = -errno;
				goto fail;
			}
			for (p = 0; p < np; p++) {
				unsigned len = vb_len(&vb, p);
				unsigned long long off = vb_off(&vb, p);

				capbuf[i].len[p] = len;
				if (getenv("NOMAP")) {	/* 零拷贝：只导出 */
					capbuf[i].mem[p] = NULL;
				} else {
					capbuf[i].mem[p] = mmap(NULL, len,
								PROT_READ | PROT_WRITE,
								MAP_SHARED, fd, off);
					if (capbuf[i].mem[p] == MAP_FAILED) {
						capbuf[i].mem[p] = NULL;
						printf("mmap cap[%u/%d] 失败: %s\n",
						       i, p, strerror(errno));
						r = -errno;
						goto fail;
					}
				}
				if ((getenv("EXPBUF") || getenv("PLAY")) &&
				    !getenv("NOEXPBUF")) {
					struct v4l2_exportbuffer eb = {0};

					eb.type = CAP_T;
					eb.index = i;
					eb.plane = p;
					eb.flags = O_CLOEXEC;
					if (xioctl(fd, VIDIOC_EXPBUF, &eb) < 0) {
						printf("EXPBUF cap[%u/%d] 失败: %s\n",
						       i, p, strerror(errno));
						r = -errno;
						goto fail;
					}
					capbuf[i].dmabuf[p] = eb.fd;
				}
			}
			if (!g_mp) {
				/* 单平面 NV12：UV 紧跟在 Y 面之后，同一块 dma-buf
				 * 里靠 offset 分；mem[1] 是 Y 面之后的别名。
				 */
				capbuf[i].len[1] = vb_len(&vb, 0) - cap_ysize;
				if (capbuf[i].mem[0])
					capbuf[i].mem[1] =
						(unsigned char *)capbuf[i].mem[0]
						+ cap_ysize;
				capbuf[i].dmabuf[1] = capbuf[i].dmabuf[0];
			}
			if (i == 0) {
				if (g_mp)
					printf("dmabuf: buf0 fd=%d/%d（NV12M 两块，%u+%u）\n",
					       capbuf[0].dmabuf[0],
					       capbuf[0].dmabuf[1],
					       cap_psize[0], cap_psize[1]);
				else if (capbuf[0].dmabuf[0] >= 0)
					printf("dmabuf: buf0 fd=%d（NV12 单块，UV@%u）\n",
					       capbuf[0].dmabuf[0], cap_ysize);
			}
		}
		/* 初次入队前把缓冲填黑（Y=16 / UV=128）。驱动对一部分 AU
		 * （片头黑场、无参考帧可用的 P 帧）一个像素都不写就 DQBUF
		 * 回来，mmap 出来的 dma-buf 里是 0x80 填充的残留，直接上屏
		 * 就是开头两秒的灰噪。填黑之后最差也只是黑屏——和片源黑场
		 * 一致（实测 S02E01 前 48 帧就是纯黑 + 淡入）。
		 */
		if (capbuf[i].mem[0]) {
			{	/* CAPFILLY 只用于自测：把填充值换成显眼数 */
				const char *fy = getenv("CAPFILLY");

				if (fy) {
					int yv = atoi(fy);

					if (g_mp) {
						int p;

						for (p = 0; p < (int)g_cap_planes; p++)
							if (capbuf[i].mem[p])
								memset(capbuf[i].mem[p],
								       p ? 128 : yv,
								       capbuf[i].len[p]);
					} else {
						memset(capbuf[i].mem[0], yv,
						       cap_ysize);
					}
					goto capfill_done;
				}
			}
			if (getenv("CAPFILLDBG"))
				printf("capfill[%d] mp=%d mem0=%p len0=%zu/%zu ysize=%u\n",
				       i, g_mp, (void *)capbuf[i].mem[0],
				       capbuf[i].len[0], capbuf[i].len[1],
				       cap_ysize);
			if (g_mp) {
				int p;

				for (p = 0; p < (int)g_cap_planes; p++)
					if (capbuf[i].mem[p] && capbuf[i].len[p])
						memset(capbuf[i].mem[p],
						       p ? 128 : 16,
						       capbuf[i].len[p]);
			} else {
				size_t cl = capbuf[i].len[0] > cap_ysize ?
					    capbuf[i].len[0] - cap_ysize : 0;

				memset(capbuf[i].mem[0], 16, cap_ysize);
				if (cl)
					memset((unsigned char *)capbuf[i].mem[0]
					       + cap_ysize, 128, cl);
			}
		}
capfill_done:
		if (xioctl(fd, VIDIOC_QBUF, &vb.b) < 0) {
			printf("QBUF cap[%u] 失败: %s\n", i, strerror(errno));
			r = -errno;
			goto fail;
		}
	}
	return 0;
fail:	/* 半初始化的 CAPTURE 队列不许留给调用方：整组还回去 */
	close_cap_dmabufs();
	cap_release();
	return r;
}

/* OUTPUT 侧映射整组撤掉。幂等：vdec_close 与 out_setup 都调它，
 * 事务 ABORT 之后断言 n_out==0/out_nfree==0 才能成立（§3.2.4）。
 */
static void out_release(void)
{
	int i;

	for (i = 0; i < NBUF_OUT; i++)
		if (outbuf[i].mem) {
			munmap(outbuf[i].mem, outbuf[i].len);
			outbuf[i].mem = NULL;
		}
	out_nfree = 0;		/* 重开设备时会被二次调用，不清就会重复入队 */
	n_out = 0;
}

static int out_setup(void)
{
	struct v4l2_requestbuffers rb = {0};
	int i, r = 0;

	out_release();
	rb.type = OUT_T;
	rb.memory = V4L2_MEMORY_MMAP;
	rb.count = 0;
	xioctl(fd, VIDIOC_REQBUFS, &rb);

	rb.count = OUT_DEPTH();
	if (xioctl(fd, VIDIOC_REQBUFS, &rb) < 0) {
		printf("REQBUFS out 失败: %s\n", strerror(errno));
		return -errno;
	}
	n_out = rb.count;
	printf("out buffers=%u\n", rb.count);
	for (i = 0; i < (int)rb.count; i++) {
		struct vbuf vb;

		vb_prep(&vb, OUT_T, V4L2_MEMORY_MMAP, (unsigned)i);
		if (xioctl(fd, VIDIOC_QUERYBUF, &vb.b) < 0) {
			printf("QUERYBUF out[%d] 失败: %s\n", i, strerror(errno));
			r = -errno;
			goto fail;
		}
		outbuf[i].len = vb_len(&vb, 0);
		outbuf[i].mem = mmap(NULL, outbuf[i].len, PROT_READ | PROT_WRITE,
				     MAP_SHARED, fd, (off_t)vb_off(&vb, 0));
		if (outbuf[i].mem == MAP_FAILED) {
			outbuf[i].mem = NULL;
			printf("mmap out[%d] 失败: %s\n", i, strerror(errno));
			r = -errno;
			goto fail;
		}
		out_free[out_nfree++] = i;
	}
	return 0;
fail:
	{	/* 映射过的 OUTPUT 缓冲就地撤掉，别留半套 */
		int k;

		for (k = 0; k < NBUF_OUT; k++)
			if (outbuf[k].mem) {
				munmap(outbuf[k].mem, outbuf[k].len);
				outbuf[k].mem = NULL;
			}
	}
	out_nfree = 0;
	return r;
}

static int cap_streaming;

static int streamon_cap(void)
{
	int t = CAP_T;

	if (cap_streaming)
		return 0;
	if (xioctl(fd, VIDIOC_STREAMON, &t) < 0) {
		printf("STREAMON cap 失败: %s\n", strerror(errno));
		return -errno;
	}
	cap_streaming = 1;
	return 0;
}

static int start_stream(void)
{
	/* 只开码流侧（OUT）。CAPTURE 由 main 在第一批 AU 送进驱动之后再开。
	 *
	 * 这不是"随便换个次序"：meson-vdec 在 4K H.264 上如果先开 CAP、
	 * 后 QBUF 码流，硬件一帧都不出，OUTPUT buffer 也不归还（out_nfree
	 * 掉到 0 就死在那儿，只能等看门狗重建）。v4l2-ctl 对同一份 ES、
	 * 同一套格式能正常出帧，唯一的区别就是它先把 OUT 数据和 STREAMON
	 * 做在前面、CAPTURE 最后开。实测（风骚律师 4K）：
	 *   先 CAP → au=38 got=0 卡死；先 OUT → au=83 got=77 正常。
	 * 1080p 两种次序都正常，所以这个坑一直没被踩到。
	 */
	{
		int t = OUT_T;

		if (xioctl(fd, VIDIOC_STREAMON, &t) < 0) {
			printf("STREAMON out 失败: %s\n", strerror(errno));
			return -errno;
		}
	}
	return 0;
}

static void stop_stream(void)
{
	int t = OUT_T;

	xioctl(fd, VIDIOC_STREAMOFF, &t);
	t = CAP_T;
	xioctl(fd, VIDIOC_STREAMOFF, &t);
	cap_streaming = 0;
}

/* 喂一个 AU（流式：数据来自缓冲区，调用方保证本函数返回前有效） */
static unsigned g_au_seq;

static void qbuf_au(const unsigned char *data, size_t len, int key)
{
	int oi = out_free[--out_nfree];
	struct vbuf vb;

	if (len > outbuf[oi].len)
		die("AU 大于 OUTPUT 缓冲（调大 MAXAU）");
	memcpy(outbuf[oi].mem, data, len);
	vb_prep(&vb, OUT_T, V4L2_MEMORY_MMAP, (unsigned)oi);
	vb_set_len(&vb, 0, outbuf[oi].len);
	vb_set_used(&vb, 0, (unsigned)len);
	vb.b.field = V4L2_FIELD_NONE;
	vb.b.flags = V4L2_BUF_FLAG_TIMESTAMP_COPY;
	if (key)
		vb.b.flags |= V4L2_BUF_FLAG_KEYFRAME;
	vb.b.timestamp.tv_sec = g_au_seq / 25;
	vb.b.timestamp.tv_usec = (g_au_seq % 25) * 40000;
	g_au_seq++;
	if (xioctl(fd, VIDIOC_QBUF, &vb.b) < 0) {
		fprintf(stderr, "QBUF out: idx=%d n_out=%d nfree=%d len=%zu/%zu\n",
			oi, n_out, out_nfree, len, outbuf[oi].len);
		die("QBUF out");
	}
	if (!got_queued)
		t_first_q = now_s();
	t_last_q = now_s();
	if (getenv("PLAYDBG"))
		printf("QBUF out len=%zu key=%d nfree=%d got=%d\n",
		       len, key, out_nfree, got);
	got_queued++;
}


/* ---- 会话预热：第一帧喂两遍（默认关）----
 * 2026-12-07 结论：片头灰/糊的真因不是固件丢首帧，而是 h264fix 的转义
 * 缓冲区容量判据写错（见 au_deblock_fix），片头那个大 IDR 被整段退回、
 * 不做去块就喂固件 —— 与换镜头花屏是同一个 bug，修容量后片头第 6 秒即
 * 干净，不需要预热。这段保留只作对照开关：SEEDDUP=1 打开，默认关。
 * 当年测到的 q=256 y0=16 是在"大 IDR 也被退回"的前提下量的，不可比。
 */
static int g_seed_dup;
/* 延迟回收队列（见 cap_recycle_late）：计数值提前声明，重建/seek 时要清 */
static int rec_n;
static void rec_drain(void)
{
	rec_n = 0;
}
static int g_seed_drop;		/* 预热多出来的那一帧（垃圾）不上屏 */

/* 默认开，SEEDDUP=0 关。
 * 2026-12-07 20:25 实测（e01head.h264，逐帧 Y 均值，软解应为 16）：
 *   不开：f0..f25 全是 108.7 —— 首帧灰被后面所有 P 帧当参考级联下去，
 *         屏上就是「片头灰几秒」，只有等下一个 IDR 才恢复。
 *   开着：f0=76（垃圾，配 g_seed_drop 不上屏）、f1..f7=16.0（与软解一致）。
 * 所以那句「容量修好就不需要预热」只对换镜头花屏成立，首个 AU 不成立：
 * 固件对会话第一帧的第一次解码仍然是垃圾，必须喂第二遍并把第一帧丢掉。
 */
static int SEEDDUP(void)
{
	static int v = -1;

	if (v < 0)
		v = getenv("SEEDDUP") && atoi(getenv("SEEDDUP")) == 0 ? 0 : 1;
	return v;
}

/* ---- H.264 去块强制开启（h264fix.c）----
 * 码流里 disable_deblocking_filter_idc==1 时（编码端关了去块），S905X3 的
 * meson-vdec 固件回写每个 16 行宏块带只写前 12 行，最后 4 行是下一带同位置
 * 的内容 —— 屏上就是每 16 行一条横纹（"生活大爆炸"那种）。把 slice 头 3 bit
 * 改成 idc=0 + 两个偏移 0，条带就没了，位长不变、宏块数据不动。
 * H264FIX=0 可关掉做对照。非 H.264（HEVC/VP9）一律直通。
 */
static unsigned char *g_fixbuf;
static size_t g_fixcap;
static int g_fix_on = -1;
static unsigned long g_fix_au, g_fix_deg;

static const unsigned char *au_deblock_fix(const unsigned char *p, size_t n,
					   size_t *outn)
{
	int ch = 0, dg = 0;
	size_t fl;

	*outn = n;
	if (g_fix_on < 0) {
		const char *e = getenv("H264FIX");

		g_fix_on = e ? (atoi(e) != 0) : 1;
		if (g_fix_on)
			printf("H264FIX: 开（去块被关掉的 H.264 强制启用去块，"
			       "绕 meson-vdec 每 16 行 4 行的花屏；H264FIX=0 关）\n");
	}
	if (!g_fix_on || !g_h264 || n == 0)
		return p;
	{	/* 防竞争插入最多 +n/2（fx_escape 的保险），留够才不会被
		 * 判 over 退回原样（退回=没修，条带照旧）。
		 * 判据必须是"这个 AU 需要的整个 +1.5n"，不能是 n+64：
		 * 只按 n+64 判，缓冲会停在"历史最大 AU 的 1.28 倍"上，
		 * 于是每个比历史最大更大的 AU（换镜头的 IDR，20~240KB 的
		 * 大 AU）都够不着 1.5n → FXOVER 整段退回 → 大 IDR 不做去块
		 * 就喂固件，当场花屏、靠后面 intra 块刷几秒才好，下一次换
		 * 镜头再犯。2026-12-07 实测：cap=52282 收 40705 字节的 AU。 */
		size_t nc = n + (n >> 1) + 4096;

		if (nc > g_fixcap) {
			unsigned char *nb = realloc(g_fixbuf, nc);

			if (!nb)
				return p;
			g_fixbuf = nb;
			g_fixcap = nc;
		}
	}
	fl = h264fix_au(p, n, g_fixbuf, g_fixcap, &ch, &dg);
	if (!fl || dg) {
		g_fix_deg++;
		if (getenv("H264FIXDBG"))
			printf("H264FIXDBG au=%lu len=%zu DEGRADED(原样喂) deg=%lu\n",
			       g_fix_au + 1, n, g_fix_deg);
		return p;
	}
	g_fix_au++;
	if (ch && getenv("H264FIXDBG"))
		printf("H264FIXDBG au=%lu len=%zu->%zu 改了 slice 头\n",
		       g_fix_au, n, fl);
	*outn = fl;
	return g_fixbuf;
}

static int eos_seen;
static int handle_event(void){
	struct v4l2_event ev;

	memset(&ev, 0, sizeof(ev));
	if (xioctl(fd, VIDIOC_DQEVENT, &ev) < 0)
		return 0;
	if (ev.type == V4L2_EVENT_SOURCE_CHANGE) {
		unsigned ow = g_w, oh = g_h, nw, nh;

		g_fmt_cap();
		nw = g_w;
		nh = g_h;
		printf("EVENT SOURCE_CHANGE %ux%u (was %ux%u, frames=%d)\n",
		       nw, nh, ow, oh, got);
		if (nw == ow && nh == oh) {
			printf("(same resolution, driver resumed)\n");
			return 0;   /* amvdec_src_change() already resumed */
		}
		if (++resets > 3) {
			printf("too many resets\n");
			PL_ABORT(1);
		}
		/* 同一个会话内换分辨率：缓冲整组重建（定义在下方） */
		if (vdec_resize(nw, nh) < 0) {
			/* 就地改不动说明会话已经不好使了，交给主循环整会话重建 */
			printf("SOURCE_CHANGE: 就地上分辨率失败，转整会话重建\n");
			tx_request(LVL_L2, VEV_SRCCHANGE);
			return 0;
		}
		g_refeed = 1;     /* main() 从 AU 0 重喂 */
		return 0;
	}
	if (ev.type == V4L2_EVENT_EOS) {
		if (g_verbose) printf("EVENT EOS\n");
		eos_seen = 1;
	}
	return 0;
}

/* VDEC 固件单帧 hang 之后，STREAMOFF/ON 这一层软复位救不回来（实测重开后
 * seq_o 停在 8、每 5s 中断只 +0/+1）。真正能把 HEVC 子块拉回"刚 probe"状态
 * 的是驱动导出的 hard_reset 参数：隔离 + MEM_PD + 掉电 + 重新上电。
 * 只会在会话已经 close 掉之后写（驱动 cur_sess 为空才接受，否则 -EBUSY，
 * 因为驱动收尾是 workqueue 异步做的，所以带重试）。
 */
static int vdec_hard_reset(void)
{
	const char *p = "/sys/module/meson_vdec/parameters/hard_reset";
	const char *e = getenv("HARDRESET");
	int f, i, n = 150;	/* 150 × 20ms = 3s 等驱动 workqueue 收尾 */

	if (e && atoi(e) == 0) {
		printf("HARDRESET: 被 HARDRESET=0 关掉（固件 hang 只能靠上层重启）\n");
		return 0;
	}
	for (i = 0; i < n; i++) {
		ssize_t w;

		f = open(p, O_WRONLY);
		if (f >= 0) {
			w = write(f, "1", 1);
			close(f);
			if (w == 1) {
				printf("HARDRESET: VDEC 整块掉电复位 OK（第 %d 次尝试）\n", i + 1);
				fflush(stdout);
				return 0;
			}
		}
		usleep(20000);
	}
	/* 旧版这里只打一行就往下走，等于"明知硬件没复位还照旧开流"——
	 * 后面每一帧都会失败，自愈循环一轮一轮刷屏。必须显式失败。
	 */
	printf("HARDRESET: 失败（%s 不可写或驱动 %dms 内未收尾）\n", p, n * 20);
	fflush(stdout);
	return -1;
}

static unsigned capw, caph;
static FILE *out;

/* plane0 常按 64 行对齐（如 720->768），必须按 stride 逐行取，不能整块 blob 写 */
static void write_nv12(unsigned idx, unsigned w, unsigned h)
{
	unsigned ph = (h + 63) & ~63u, stride = w, stride2, y;
	unsigned char *p0 = capbuf[idx].mem[0], *p1 = capbuf[idx].mem[1];

	if (g_mp) {
		/* 多平面：两块独立缓冲，pitch 直接取驱动的 bytesperline */
		stride = cap_bpl ? cap_bpl : w;
		stride2 = cap_bpl2 ? cap_bpl2 : stride;
	} else {
		/* 单平面 NV12：UV 在 Y 之后，同一 pitch */
		if (capbuf[idx].len[0] % ph == 0 && capbuf[idx].len[0] / ph >= w)
			stride = capbuf[idx].len[0] / ph;
		stride2 = stride;
	}
	for (y = 0; y < h; y++)
		fwrite(p0 + (size_t)y * stride, 1, w, out);
	for (y = 0; y < h / 2; y++)
		fwrite(p1 + (size_t)y * stride2, 1, w, out);
}

/* ---- CPU 读 dma-buf 前后必须 sync ----------------------------------
 * dma-heap 出来的缓冲对 CPU 是 cacheable 的，驱动（vdec）写进去之后 CPU
 * 侧的映射不会自动失效。不 sync 就直接读，看到的是**进程第一次读时缓存
 * 下来的那份**：整段播放里每一帧都一模一样，而屏幕上画面明明在动。
 * 这个坑吃掉过一整天的排障——CAPDBG 报"1234/1234 帧全脏、q 恒定"，
 * dump_frame 报"same-as-first=1、ysum 恒定"，据此得出的"首帧被解成垃圾"
 * 一类结论全是假的。dma_buf 的 ioctl 在少数堆上不支持，那就退回 pread：
 * 它走驱动拷贝，天然一致。
 */
#ifndef DMA_BUF_IOCTL_SYNC
#define DMA_BUF_SYNC_READ	(1 << 0)
#define DMA_BUF_SYNC_START	(0 << 2)
#define DMA_BUF_SYNC_END	(1 << 2)
struct dma_buf_sync { unsigned long long flags; };
#define DMA_BUF_IOCTL_SYNC _IOW('b', 0, struct dma_buf_sync)
#endif

static int cap_sync(unsigned idx, int end)
{
	struct dma_buf_sync s;
	int fd0 = capbuf[idx].dmabuf[0];

	if (fd0 < 0)
		return 0;
	s.flags = (unsigned long long)(DMA_BUF_SYNC_READ |
				       (end ? DMA_BUF_SYNC_END : DMA_BUF_SYNC_START));
	return ioctl(fd0, DMA_BUF_IOCTL_SYNC, &s) == 0;
}

/* 拿一份"确定能看到硬件刚写的内容"的 Y 面指针。sync 不支持时用 pread 拷
 * 到静态缓冲里（探针用，慢一点无妨）。返回 NULL = 这块读不到，别下结论。 */
/* 探针可信度：1=pread 走驱动拷贝，数字可信；0=只能读 mmap，
 * 而 DMA_BUF_IOCTL_SYNC 在 SM1 的 dma-heap 上是空操作，读到的是陈旧缓存。
 * 不可信时 CAPDBG 只报元数据，不报"脏帧/卡帧"结论——假数字比没数字更贵。 */
static int g_peek_ok;

static unsigned char *cap_peek(unsigned idx, unsigned *outn)
{
	static unsigned char *cp;
	static size_t cpn;
	static int pread_dead;
	unsigned n = g_mp ? cap_psize[0] : capbuf[idx].len[0];
	int fd0 = capbuf[idx].dmabuf[0];

	if (!capbuf[idx].mem[0])
		return NULL;
	if (outn)
		*outn = n;
	/* pread 优先：它让驱动自己拷出来，绕过 CPU cache，是唯一权威路径 */
	if (fd0 >= 0 && !pread_dead) {
		if (cpn < n) {
			free(cp);
			cp = malloc(n);
			if (!cp) {
				cpn = 0;
				return NULL;
			}
			cpn = n;
		}
		if (pread(fd0, cp, n, 0) == (ssize_t)n) {
			g_peek_ok = 1;
			return cp;
		}
		/* 不支持 pread 的堆：不要再每帧重试，转 mmap 并标记不可信 */
		pread_dead = 1;
	}
	g_peek_ok = 0;
	cap_sync(idx, 0);	/* 能生效最好，不能生效也得试 */
	return capbuf[idx].mem[0];	/* 调用方读完要 cap_sync(idx, 1) */
}

static void dump_frame(unsigned idx, struct v4l2_plane *pl)
{
	static unsigned char pat[64];
	unsigned i, n = g_mp ? cap_psize[0] : capbuf[idx].len[0];
	unsigned char *y = cap_peek(idx, NULL);

	if (!y)
		return;

	if (got == 0) {
		memcpy(pat, y, 64);
		printf("first pixels:");
		for (i = 0; i < 16; i++)
			printf(" %02x", y[i]);
		printf("\n");
	} else if (g_verbose) {
		int same = !memcmp(pat, y, 64);
		printf("  plane0 same-as-first=%d\n", same);
	}
	if (g_verbose) {
		unsigned long sum = 0;

		for (i = 0; i < n; i += 97)
			sum += y[i];
		printf("  bytes=%u/%u ysum=%lu\n", pl[0].bytesused,
		       g_mp ? cap_psize[0]
			    : (unsigned)(capbuf[idx].len[0] - cap_ysize),
		       sum);
	}
	cap_sync(idx, 1);
}

/* ---- minimal HEVC SPS parser: get coded width/height before REQBUFS ----
 * Needed because the meson-vdec driver sizes CAPTURE buffers from the
 * format set at S_FMT time; with the wrong size no frame ever completes,
 * and since vb2_fop_poll() does not wake on V4L2 events the
 * SOURCE_CHANGE event would only be noticed on the next POLLIN -> deadlock.
 */
struct bitrd { const unsigned char *p; size_t bits, pos; };

static unsigned br_bits(struct bitrd *b, int n)
{
	unsigned v = 0;

	while (n-- > 0) {
		size_t byte = b->pos >> 3;

		if (byte >= b->bits)
			return 0;
		v = (v << 1) | ((b->p[byte] >> (7 - (b->pos & 7))) & 1);
		b->pos++;
	}
	return v;
}

static unsigned br_ue(struct bitrd *b)
{
	int lz = 0;

	while (br_bits(b, 1) == 0) {
		if (++lz > 31)
			return 0;
	}
	if (!lz)
		return 0;
	return ((1u << lz) - 1) + br_bits(b, lz);
}

/* 解析一个 SPS RBSP：ptl 为 profile_tier_level 的位数（多数编码器 88，
 * 但见过写 96 的），返回 1 表示字段自洽。
 */
static int sps_try(const unsigned char *d, size_t nbytes, int ptl,
		   unsigned *ow, unsigned *oh)
{
	struct bitrd b = { d, nbytes * 8, 8 + (size_t)ptl };
	unsigned sid, chroma, w, h, conf, bdl, bdc, poc;

	sid = br_ue(&b);
	chroma = br_ue(&b);
	if (chroma > 3)
		return 0;
	if (chroma == 3)
		br_bits(&b, 1);
	w = br_ue(&b);
	h = br_ue(&b);
	conf = br_bits(&b, 1);

	/* conformance window（色度单位）紧跟 conf flag，顺序不能挪 */
	{
		unsigned l = 0, r = 0, t = 0, bo = 0;

		if (conf) {
			l = br_ue(&b);
			r = br_ue(&b);
			t = br_ue(&b);
			bo = br_ue(&b);
		}
		bdl = br_ue(&b);
		bdc = br_ue(&b);
		poc = br_ue(&b);
		if (bdl > 8 || bdc > 8 || poc > 12)
			return 0;
		if (getenv("SPSDBG"))
			printf("SPSDBG raw id=%u chroma=%u %ux%u conf=%u crop=%u,%u,%u,%u bd_luma=%u bd_chroma=%u poc=%u\n",
			       sid, chroma, w, h, conf, l, r, t, bo, bdl, bdc, poc);
		if (conf) {
			unsigned sub = (chroma == 1 || chroma == 2) ? 2 : 1;

			if (l + r >= w || t + bo >= h)
				return 0;
			w -= (l + r) * sub;
			h -= (t + bo) * sub;
		}
	}
	if (w < 64 || h < 64 || w > 8192 || h > 8192)
		return 0;
	if ((w & 7) || (h & 7))
		return 0;
	*ow = w;
	*oh = h;
	return 1;
}

/* ------------------------------------------------------------------
 * 流式 AU 读取：不整片读入内存，支持 stdin/管道，可播任意长片源。
 * 只保留"当前 AU + 未扫完的尾巴"，窗口因此很小（几 MB）。
 * ------------------------------------------------------------------ */
static int s_fd = -1;		/* 码流 fd（文件或 STDIN） */
#ifndef CHUNK_RD
#define CHUNK_RD (64u << 10)
#endif	/* 单次 read 上限：见 s_fill() 注释 */
static unsigned char *s_buf;
static size_t s_cap, s_len;	/* 缓冲区容量 / 有效字节 */
static size_t s_pos;		/* 扫描位置 */
static size_t s_au_start;	/* 当前 AU 起点 */
static int s_au_open, s_cur_vcl, s_eof, s_release;
/* 本 AU 的随机接入点 NAL 类型：0=无，16..21=BLA/IDR/CRA。
 * 存实际类型而不是布尔量：CRA(21) 在空 DPB 上不可恢复（open GOP 的
 * RASL 参考 CRA 之前的帧），必须能和 IDR/BLA 区分开。见 design §1.10。
 */
static int s_au_rap;
/* 本 AU 含 RASL(8/9)：只在 CRA 之后出现，新会话里不可解码，需丢弃。 */
static int s_au_rasl;
/* 上一个交出的 AU 的 RAP 信息（s_au_rap/s_au_rasl 在 return 前清零，
 * 调用侧要判策略只能读这两个）。 */
static int s_au_last_rap, s_au_last_rasl;
/* 本 AU 里第一个 prefix SEI 的偏移（0 = 没有）。SEI 解析放在 AU 收口处做：
 * 只有那时才知道这条 NAL 的结束位置，不用为了找 NAL 尾巴再扫一遍码流。 */
static size_t s_au_sei;		/* 已废弃，留着不动数据布局 */
/* 挂起的 AU 边界：见到 prefix SEI(39) 时先记下它的起始码位置，等下一个 VCL
 * 决定归属——是同一图像的下一个 slice 就撤掉（SEI 留在本 AU），是新图像
 * 就用它当边界（SEI 归下一个 AU）。0 = 没有挂起。 */
static size_t s_pend_cut;
/* 多 slice 统计（SLICEDBG 打印）：一个 AU 里出现第 2 个及以后的 slice 的次数 */
static int s_au_slices;
static int g_ms_au, g_ms_slices;
static size_t s_sei_pl;		/* 当前 SEI NAL 起点；0=没有待解析的 SEI */
static size_t s_sps_pl;		/* 当前 SPS NAL 起点；0=没有待解析的 SPS */
static size_t g_stream_bytes;	/* 已消费字节，用于码率统计 */
static int g_stream_au;		/* 已产出 AU 数 */
/* 供流饿死自愈（design §1.6）：ffmpeg 卡住不吐字节时主循环整个阻塞在
 * read() 里，挂在 poll 超时分支上的 STALL/STARVE 看门狗永远走不到——
 * 表现就是画面永久冻在最后一帧、pos 还在走、只有用户按 seek 才醒。
 * 所以把"等字节"由阻塞 read 改成 100ms 一片的 poll：既能被 seek/quit
 * 打断，也能自己计时；无字节超过 STARVESEC（默认 12s，够容忍网络抽风、
 * NAS 卡顿）就当供流挂死，就地重连当前位（spawn 模式 = kill ffmpeg +
 * 新 -ss 重开），不闪屏、不掉 buffer。
 */
static int g_spawn_mode;	/* 定义见 SPAWN 段，这里要判能不能重连 */
static int player_starve_recover(void);
static double t_last_byte;	/* 上一次真读到字节的时刻（0 = 还没开始计时） */

/* ── 码流预读（PREKB，默认 8MB）──────────────────────────────────────
 * 为什么：4K NAS 实测读码流 2.34ms/帧（帧预算 41.7ms），平均只占 5.6%，
 * 但那是平均。NAS 抽风一次就是上百毫秒，而 s_fill 是同步 read——字节没
 * 到，解码和上屏就一起停在那儿，表现为"一会儿一卡"。后台线程提前把字节
 * 搬进环形缓冲，主循环只在缓冲空时才等，等到的字节直接 memcpy：把不可
 * 预测的网络延迟换成有界的内存等待。
 *
 * 边界：
 *   PREKB=0  完全关掉，s_fill 走原来的 poll+read（A/B 用）；
 *   缓冲写满 → 线程阻塞 → ffmpeg 写管道阻塞 → 供流停在水位上，
 *   不会无限制吃内存（默认 8MB ≈ 4K 60Mbps 的 1s）。
 *   只吃普通内存，不碰 CMA / 不碰 vdec 会话——和"4K 缓冲张数"无关。
 *
 * 唯一的坑：tx_flush_pipe() 自己 read(s_fd) 排空管道，会跟线程抢字节。
 * 那边进出各做一次 pf_close/pf_start（见函数内注释）。
 */
#ifndef PF_CHUNK
#define PF_CHUNK (256u << 10)	/* 线程单次最多搬多少：大块少 syscall */
#endif
#ifndef PF_WAIT_MS
#define PF_WAIT_MS 100		/* 消费者一次最多等多久（留看门狗落脚点） */
#endif
static unsigned char *pf_ring;
static size_t pf_cap, pf_mask, pf_head, pf_tail;	/* head-tail = 已有字节 */
static pthread_mutex_t pf_mtx = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pf_rd_cv = PTHREAD_COND_INITIALIZER;
static pthread_cond_t pf_wr_cv = PTHREAD_COND_INITIALIZER;
static pthread_t pf_th;
static int pf_fd = -1, pf_on, pf_stop, pf_eof, pf_err;
static double pf_wait_max, pf_rd_tot;	/* 最长一次等字节 / 线程 read 总耗时 */
static int pf_wait_n, pf_wait_slow;	/* 等字节次数 / 其中 >20ms 的次数 */

static void *pf_thread(void *arg)
{
	(void)arg;
	for (;;) {
		size_t room, off;
		ssize_t r;
		struct pollfd sp;
		int pn;

		pthread_mutex_lock(&pf_mtx);
		while (!pf_stop && pf_cap - (pf_head - pf_tail) == 0)
			pthread_cond_wait(&pf_wr_cv, &pf_mtx);
		if (pf_stop) {
			pthread_mutex_unlock(&pf_mtx);
			break;
		}
		room = pf_cap - (pf_head - pf_tail);
		off = pf_head & pf_mask;
		pthread_mutex_unlock(&pf_mtx);

		if (room > PF_CHUNK)
			room = PF_CHUNK;
		if (room > pf_cap - off)	/* 环尾：先填到末尾，下一次填头 */
			room = pf_cap - off;
		sp.fd = pf_fd;
		sp.events = POLLIN;
		sp.revents = 0;
		/* 100ms 一片而不是死等：pf_close() 只 signal 唤不醒阻塞在
		 * read/poll 里的线程，用 poll 上限兜住退出延迟。
		 */
		pn = poll(&sp, 1, PF_WAIT_MS);
		if (pn < 0) {
			if (errno == EINTR)
				continue;
			pthread_mutex_lock(&pf_mtx);
			pf_err = errno;
			pthread_cond_broadcast(&pf_rd_cv);
			pthread_mutex_unlock(&pf_mtx);
			break;
		}
		if (pn == 0)
			continue;
		{
			double t0 = now_s();

			r = read(pf_fd, pf_ring + off, room);
			pf_rd_tot += now_s() - t0;
		}
		if (r == 0) {
			pthread_mutex_lock(&pf_mtx);
			pf_eof = 1;
			pthread_cond_broadcast(&pf_rd_cv);
			pthread_mutex_unlock(&pf_mtx);
			break;
		}
		if (r < 0) {
			if (errno == EINTR || errno == EAGAIN)
				continue;
			pthread_mutex_lock(&pf_mtx);
			pf_err = errno;
			pthread_cond_broadcast(&pf_rd_cv);
			pthread_mutex_unlock(&pf_mtx);
			break;
		}
		pthread_mutex_lock(&pf_mtx);
		pf_head += (size_t)r;
		pthread_cond_broadcast(&pf_rd_cv);
		pthread_mutex_unlock(&pf_mtx);
	}
	return NULL;
}

/* 起预读。fd<0 或 PREKB=0 时什么都不做，s_fill 自动走老路。 */
static void pf_start(int fd)
{
	const char *e = getenv("PREKB");
	size_t cap, p;
	long kb;

	pf_on = 0;
	if (fd < 0)
		return;
	kb = e ? atol(e) : 8192;
	if (kb <= 0)
		return;
	cap = (size_t)kb << 10;
	for (p = 1; p < cap; p <<= 1)
		;
	cap = p;		/* 掩码要求 2 的幂 */
	if (!pf_ring) {
		pf_ring = malloc(cap);

		if (!pf_ring) {
			printf("PREFETCH: 内存不足，退回同步读\n");
			return;
		}
	} else if (cap > pf_cap) {
		unsigned char *nr = realloc(pf_ring, cap);

		if (!nr) {
			printf("PREFETCH: 扩不了，按旧尺寸继续\n");
			cap = pf_cap;
		} else {
			pf_ring = nr;
		}
	}
	pf_cap = cap;
	pf_mask = cap - 1;
	pf_head = pf_tail = 0;
	pf_stop = pf_eof = pf_err = 0;
	pf_wait_max = pf_rd_tot = 0.0;
	pf_wait_n = pf_wait_slow = 0;
	pf_fd = fd;
	if (pthread_create(&pf_th, NULL, pf_thread, NULL)) {
		printf("PREFETCH: 线程起不来，退回同步读\n");
		pf_fd = -1;
		return;
	}
	pf_on = 1;
	printf("PREFETCH: 预读 %.1f MB（后台线程，read 不再压在上屏前）\n",
	       cap / 1048576.0);
	fflush(stdout);
}

/* 收预读：线程立刻停、缓冲里的字节全部作废（调用方要么换流要么排空管道）。 */
static void pf_close(void)
{
	if (!pf_on)
		return;
	pthread_mutex_lock(&pf_mtx);
	pf_stop = 1;
	pthread_cond_broadcast(&pf_wr_cv);
	pthread_cond_broadcast(&pf_rd_cv);
	pthread_mutex_unlock(&pf_mtx);
	pthread_join(pf_th, NULL);
	pf_on = 0;
	pf_fd = -1;
	pf_head = pf_tail = 0;
	/* 平时安静，只在"真等过"或 PREFDBG=1 时说话：这条数字就是预读
	 * 到底有没有用的判据（最长等待 = 老路径会卡住主循环的时长）。
	 */
	if (getenv("PREFDBG") || pf_wait_max >= 40.0)
		printf("PREFETCH: 等字节 %d 次，最长 %.0fms，>20ms %d 次"
		       "（线程 read 共 %.2fs）\n",
		       pf_wait_n, pf_wait_max, pf_wait_slow, pf_rd_tot);
}

/* 等缓冲里有字节：1=有（*got 给字节数），0=超时（调用方跑看门狗），-1=EOF/错 */
static int pf_wait(size_t *got)
{
	struct timespec ts;
	double t0 = now_s();
	int rc = 0;

	pthread_mutex_lock(&pf_mtx);
	for (;;) {
		size_t used = pf_head - pf_tail;

		if (used) {
			*got = used;
			rc = 1;
			break;
		}
		if (pf_eof || pf_err || pf_stop) {
			rc = -1;
			break;
		}
		clock_gettime(CLOCK_REALTIME, &ts);
		ts.tv_nsec += PF_WAIT_MS * 1000000L;
		if (ts.tv_nsec >= 1000000000L) {
			ts.tv_sec++;
			ts.tv_nsec -= 1000000000L;
		}
		if (pthread_cond_timedwait(&pf_rd_cv, &pf_mtx, &ts) == ETIMEDOUT)
			break;		/* 0：这段时间一个字节都没来 */
	}
	pthread_mutex_unlock(&pf_mtx);
	{
		double d = (now_s() - t0) * 1000.0;

		if (rc == 1) {
			pf_wait_n++;
			pf_wait_max = d > pf_wait_max ? d : pf_wait_max;
			if (d > 20.0)
				pf_wait_slow++;
		}
	}
	return rc;
}

/* 从环形缓冲取走至多 want 字节 */
static size_t pf_pop(void *dst, size_t want)
{
	size_t used, n, off, first;
	unsigned char *d = dst;

	pthread_mutex_lock(&pf_mtx);
	used = pf_head - pf_tail;
	n = used < want ? used : want;
	if (!n) {
		pthread_mutex_unlock(&pf_mtx);
		return 0;
	}
	off = pf_tail & pf_mask;
	first = pf_cap - off;
	if (first > n)
		first = n;
	memcpy(d, pf_ring + off, first);
	if (n > first)
		memcpy(d + first, pf_ring, n - first);
	pf_tail += n;
	pthread_cond_signal(&pf_wr_cv);
	pthread_mutex_unlock(&pf_mtx);
	return n;
}

static void s_fill(size_t want)
{
	if (s_eof)
		return;
	if (s_len + want > s_cap) {
		size_t nc = s_cap ? s_cap : (4u << 20);

		while (nc < s_len + want)
			nc *= 2;
		{
			unsigned char *nb = realloc(s_buf, nc);

			if (!nb)
				die("realloc stream");
			s_buf = nb;
			s_cap = nc;
		}
	}
	for (;;) {
		double tf = now_s();

		/* 预读开着：字节由后台线程搬进环形缓冲，这里只等 + memcpy。
		 * 等待仍是 100ms 一片，所以下面那套看门狗（串流挂死自愈 /
		 * seek 打断 / quit）落脚点一个不少，只是"读"挪出了关键路径。
		 */
		if (pf_on) {
			size_t room = s_cap - s_len, got = 0, n;
			int w;

			if (room > (CHUNK_RD))
				room = (CHUNK_RD);
			w = pf_wait(&got);
			if (w == 0) {		/* 100ms 没字节：跑一遍看门狗 */
				if (g_reinit)
					return;
				if (pctl_want_exit()) {
					g_reinit = 1;
					return;
				}
				if (t_last_byte > 0.0 &&
				    player_starve_recover())
					return;
				continue;
			}
			if (w < 0) {		/* EOF 或读错 */
				if (pf_err)
					die("read stream");
				s_eof = 1;
				return;
			}
			n = pf_pop(s_buf + s_len, room);
			if (!n)
				continue;
			s_len += n;
			t_last_byte = now_s();
			return;
		}
		{	/* 供流卡住诊断：每 100 次空转（10s）打一次缓冲水位 */
			static int guard;
			static const char *dbg;

			if (!dbg)
				dbg = getenv("FILLDBG");
			if (dbg && ++guard % 100 == 1)
				printf("FILLDBG n=%d len=%zu pos=%zu au_start=%zu "
				       "cap=%zu eof=%d\n", guard, s_len, s_pos,
				       s_au_start, s_cap, s_eof);
		}
		/* 一次最多读 CHUNK 字节，别把整块缓冲区灌满。
		 * 之前的 read(.., s_cap - s_len) 在 4MB 缓冲下会一口气读 4MB，
		 * 于是 s_len 一直是几 MB，而 s_compact() 每交出一个 AU 就要
		 * memmove(s_len - s_au_start) —— 实测 1080p 每 AU 固定 2.44ms，
		 * 占满整个 t_rd_acc（300 AU 共 0.73s，AU 大小 13KB/48KB 都一样贵，
		 * 因为搬的是缓存里的尾巴不是 AU）。钳成小块后 memmove 只剩
		 * 「当前 AU + 一个 chunk」，大 AU 由 for(;;) 多读几次补齐。
		 * 管道上 read() 本来就只返回已有字节，不会因此多等。
		 */
		size_t room = s_cap - s_len;
		ssize_t r;

		if (room > (CHUNK_RD))
			room = (CHUNK_RD);
		/* 等字节而不是盲读：100ms 一片，poll 的超时分支就是看门狗的
		 * 落脚点（阻塞 read 上没有落脚点，见函数头注释）。
		 */
		{
			struct pollfd sp;

			sp.fd = s_fd;
			sp.events = POLLIN;
			sp.revents = 0;
			{
				int spr = poll(&sp, 1, 100);

				t_fil_acc += now_s() - tf;
				n_fil++;
				if (spr < 0) {
					if (errno == EINTR) {
						/* seek/quit 打断：交给主循环处理 */
						if (g_reinit)
							return;
						continue;
					}
					die("poll stream");
				}
				if (spr == 0) {
					/* 100ms 没字节：先看要不要跑路，
					 * 再看供流是不是已经挂死。
					 */
					if (g_reinit)
						return;
					if (pctl_want_exit()) {
						/* 饿着的时候也要能被 quit 停下：
						 * 置请求位让 stream_next_au 返回
						 * -1，主循环顶部才看得到 quit。
						 */
						g_reinit = 1;
						return;
					}
					if (t_last_byte > 0.0 &&
					    player_starve_recover())
						return;
					continue;
				}
			}
			tf = now_s();
			r = read(s_fd, s_buf + s_len, room);
			t_fil_acc += now_s() - tf;
			n_fil++;
		}
		if (r < 0) {
			if (errno == EINTR || errno == EAGAIN) {
				/* 信号恰好落在 read 与 poll 之间：重来 */
				if (g_reinit)
					return;
				continue;
			}
			die("read stream");
		}
		if (r == 0) {
			s_eof = 1;
			return;
		}
		t_last_byte = now_s();
		s_len += r;
		return;
	}
}

/* 上一轮交出的 AU 已被调用方 memcpy 走，这里可以丢弃前缀 */
static void s_compact(void)
{
	if (!s_release)
		return;
	if (s_au_start) {
		double tc = now_s();

		memmove(s_buf, s_buf + s_au_start, s_len - s_au_start);
		t_cpt_acc += now_s() - tc;
		n_cpt++;
		s_len -= s_au_start;
		s_pos -= s_au_start;
		if (s_pend_cut)
			s_pend_cut -= s_au_start;
		s_au_start = 0;
	}
	s_release = 0;
}

/* 可恢复随机接入点：空 DPB（新会话）上能直接起解。
 * CRA(21) 例外——open GOP 的 RASL(8/9) 参考 CRA 之前的帧，那些帧在新会话里
 * 不存在，续喂会让驱动 "Couldn't find ref. frame" 并在几帧内静默挂死。
 * 所以 CRA 是否算"能起播"由调用侧的策略（RAPMODE）决定，不在这里拍。
 * 见 design_player.md §1.10。
 */
static int rap_recoverable(int t)
{
	return t >= 16 && t <= 20;
}

/* 内容信号是否变了：只比四个"决定怎么算颜色"的 VUI 字段。
 * 变了一位就算新片段——分母、矩阵、色域全不一样，旧片段的 SEI 峰值
 * 也必然失效（混剪片 SDR→HDR→SDR 时，不重置就会把 HDR 段的 1000nits
 * 带进后面那段 SDR，日志里表现为峰值来源还写着 SEI144）。 */
static int csig_same(const struct ColorMetadata *a, const struct ColorMetadata *b)
{
	return a->primaries == b->primaries && a->transfer == b->transfer &&
	       a->matrix == b->matrix && a->range == b->range;
}

/* 把一条 SPS NAL（含 2 字节头）的 VUI 应用到 g_cm。
 * 播放器起播前那条路径走 sps_size()，但那只是"窗口里第一条 SPS"；
 * 混剪片中途换段时 SPS 会重发，必须每 AU 都看，否则第二段的 VUI
 * 永远读不到——这正是之前"解析侧就绪但实际不生效"的原因。 */
static int sps_color_apply(const unsigned char *nal, size_t n)
{
	static unsigned char rb[8192];
	static const int ptls[] = { 88, 96, 92, 100, 104 };
	struct ColorMetadata cm;
	size_t len;
	unsigned k;

	if (n < 12 || n > (size_t)1 << 20)
		return 0;
	len = rbsp_un(rb, sizeof(rb), nal + 2, n - 2);
	memcpy(&cm, &g_cm, sizeof(cm));
	for (k = 0; k < sizeof(ptls) / sizeof(ptls[0]); k++) {
		if (!sps_color_parse(rb, len, ptls[k], &cm))
			continue;
		if (!csig_same(&cm, &g_cm)) {
			cm.max_cll = 0.0f;
			cm.max_fall = 0.0f;
			cm.mastering_max_luminance = 0.0f;
			cm.mastering_min_luminance = 0.0f;
			if (getenv("SPSDBG"))
				printf("COLOR: 内容信号变化 -> 旧 SEI 峰值作废\n");
		}
		memcpy(&g_cm, &cm, sizeof(cm));
		return 1;
	}
	return 0;
}

/* 取出下一个 AU：1=有，0=结束。*out 在下一次调用前有效。 */
static int stream_next_au(const unsigned char **out, size_t *outlen)
{
	s_compact();
	for (;;) {
		while (s_pos + 4 <= s_len) {
			unsigned char *p = s_buf + s_pos;
			size_t sc, pl, mcut = 0;	/* mcut：本轮要切的 AU 边界 */
			int t, vcl, iru, first = 0;	/* first：本 slice 是不是新图像首片 */

			if (!(p[0] == 0 && p[1] == 0 && p[2] == 1)) {
				s_pos++;
				continue;
			}
			sc = (s_pos >= 1 && s_buf[s_pos - 1] == 0) ? s_pos - 1 : s_pos;
			pl = s_pos + 3;
			t = nal_type(&s_buf[pl]);
			/* 一个 AU 里可以有多个 SEI NAL（x265 就是 144 一个、137 一个），
			 * 所以必须逐个解析：只记第一个会丢掉母版亮度（SEI 137）。
			 * 范围也必须正好是这个 NAL（到下一个起始码为止）——之前给的是
			 * "到 AU 结束"，把后面的 VCL 也当 SEI 扫，读出一堆假 payload。 */
			/* SEI/SPS 只有 HEVC 那套解析器（HDR10+ 的 137/144、
			 * VUI 的 88/96 位 PTL）。H.264 的 SEI/SPS 语法完全不同，
			 * 硬套只会扫出假 payload，干脆不解析：H.264 片源按
			 * bt709/SDR 出图，颜色走驱动给的值。 */
			if (!g_h264) {
				if (s_sei_pl) {
					csig_sei(s_buf + s_sei_pl, sc - s_sei_pl);
					s_sei_pl = 0;
				}
				if (t == 39)
					s_sei_pl = pl;
				if (s_sps_pl) {	/* 同理：VUI 也要逐段解析 */
					sps_color_apply(s_buf + s_sps_pl,
							sc - s_sps_pl);
					s_sps_pl = 0;
				}
				if (t == 33)
					s_sps_pl = pl;
			}
			vcl = nal_vcl(t);
			iru = nal_iru(t);
			if (vcl)
				first = slice_new_pic(&s_buf[pl], s_len - pl);
			/* 注意顺序：SEI 属于"将要开始的 AU"，不能在这里记。
			 * 之前就在这里赋值，AU 收口时拿到的是下一个 AU 的 SEI 偏移，
			 * sc - s_au_sei 变成巨大的 size_t，csig_sei() 就把整段压缩数据
			 * 当 SEI 扫，随机命中 type 137/144，读出 280149 nits 这种值。 */
			if (!s_au_open) {
				s_au_start = sc;
				s_au_open = 1;
				s_cur_vcl = 0;
				s_au_rap = 0;
				s_au_rasl = 0;
				s_au_sei = 0;
				s_au_slices = 0;
			} else if (vcl && s_cur_vcl) {
				/* AU 边界只看 slice 头第一位：多 slice 的一帧
				 * 只有第一个 slice 才切，后面的都是同图续篇。
				 * 之前 HEVC 一律"第二个 VCL 就切"，多 slice
				 * 片源一帧被拆成 N 个 AU，帧号/POC/DPB 全错。
				 * 见 design §1.4。 */
				if (first) {
					mcut = s_pend_cut ? s_pend_cut : sc;
				} else {
					/* 同图后续 slice：中间那个 prefix SEI
					 * 属于本图，撤掉挂起的边界 */
					s_pend_cut = 0;
				}
			} else if (iru && s_cur_vcl) {
				mcut = sc;
			}
			/* prefix SEI 的归属要往后再看一眼：后面接的是同图的
			 * 续篇 slice 就留在本 AU，接的是新图像就归下一个 AU。
			 * 不挂起直接切，多 slice 帧中间的 SEI 就会把一帧拆两半。 */
			if (!mcut && !g_h264 && t == 39 && s_cur_vcl)
				s_pend_cut = sc;
			if (mcut) {
				size_t len = mcut - s_au_start;

				if (!len) {	/* 空 AU，跳过 */
					s_pos = mcut;
					s_cur_vcl = 0;
					s_pend_cut = 0;
					continue;
				}
				*out = s_buf + s_au_start;
				*outlen = len;
				g_stream_bytes += len;
				g_stream_au++;
				s_pos = mcut;
				s_au_start = mcut;
				s_cur_vcl = 0;
				s_pend_cut = 0;
				s_au_sei = (t == 39) ? pl : 0;	/* 归新 AU */
				s_release = 1;
				{
					int k = s_au_rap;
					int rasl = s_au_rasl;

					s_au_last_rap = k;
					s_au_last_rasl = rasl;
					s_au_rap = 0;
					s_au_rasl = 0;
					if (s_au_slices) {
						g_ms_au++;
						g_ms_slices += s_au_slices;
					}
					if ((k || s_au_slices) && getenv("RAPDBG"))
						printf("RAPDBG au=%d rap=%d rec=%d rasl=%d extra_slices=%d\n",
						       g_stream_au, k,
						       rap_recoverable(k), rasl,
						       s_au_slices);
					s_au_slices = 0;	/* 下一个 AU 重开计数 */
					return k ? 2 : 1;	/* 2 = 关键帧 */
				}
			}
			if (vcl) {
				s_cur_vcl = 1;
				if (!first) {	/* 同图续篇 slice */
					s_au_slices++;
					if (getenv("SLICEDBG"))
						printf("SLICEDBG au=%d nal=%zu t=%d slice+1 (total=%d)\n",
						       g_stream_au + 1, pl, t,
						       s_au_slices);
				}
				if (g_h264) {
					/* H.264 的随机接入点只有 IDR（type 5），
					 * 空 DPB 上直接可解，等价于 HEVC 的
					 * BLA/IDR。归一成 16，下游闸门
					 * （rap_accept/rap_recoverable）不用改。
					 * 非 IDR 片一律 0：I 片也可能是 open
					 * GOP 里的，不能当起点。 */
					if (t == 5)
						s_au_rap = 16;
				} else {
					if (t >= 16 && t <= 21)
						s_au_rap = t;
					if (t == 8 || t == 9)
						s_au_rasl = 1;	/* RASL：CRA 之后、不可解码 */
				}
			}
			s_pos = pl + 1;
		}
		if (s_eof) {
			/* 挂起的 SEI 后面没有 VCL 了：它属于一个没开始就结束的
			 * AU（EOS 处常见），当前 AU 就切在它前面。 */
			if (s_pend_cut) {
				if (s_au_open && s_pend_cut > s_au_start) {
					*out = s_buf + s_au_start;
					*outlen = s_pend_cut - s_au_start;
					g_stream_bytes += *outlen;
					g_stream_au++;
					s_au_start = s_pend_cut;
					s_cur_vcl = 0;
					s_pend_cut = 0;
					s_release = 1;
					s_au_last_rap = s_au_rap;
					s_au_last_rasl = s_au_rasl;
					s_au_rap = 0;
					s_au_rasl = 0;
					return s_au_last_rap ? 2 : 1;
				}
				s_pend_cut = 0;
			}
			if (s_au_open && s_len > s_au_start) {
				size_t len = s_len - s_au_start;
				int k = s_au_rap;
				int rasl = s_au_rasl;

				if (s_sei_pl) {
					csig_sei(s_buf + s_sei_pl, s_len - s_sei_pl);
					s_sei_pl = 0;
				}
				if (s_sps_pl) {
					sps_color_apply(s_buf + s_sps_pl,
							s_len - s_sps_pl);
					s_sps_pl = 0;
				}
				*out = s_buf + s_au_start;
				*outlen = len;
				g_stream_bytes += len;
				g_stream_au++;
				s_au_start = s_len;
				s_au_open = 0;
				s_au_last_rap = k;
				s_au_last_rasl = rasl;
				s_au_rap = 0;
				s_au_rasl = 0;
				s_release = 1;
				if (s_au_slices) {
					g_ms_au++;
					g_ms_slices += s_au_slices;
					s_au_slices = 0;
				}
				if (k && getenv("RAPDBG"))
					printf("RAPDBG au=%d rap=%d rec=%d rasl=%d (eof)\n",
					       g_stream_au, k,
					       rap_recoverable(k), rasl);
				return k ? 2 : 1;
			}
			return 0;
		}
		s_fill(1u << 20);
		if (g_reinit)
			return -1;	/* 被打断：既不是有 AU 也不是 EOS */
	}
}

static int sps_size(unsigned *ow, unsigned *oh)
{
	static unsigned char buf[8192];
	size_t i = 0;

	/* H.264 的 SPS 语法和 HEVC 完全不同（没有 profile_tier_level、
	 * 没有 conformance window 的 ue(v) 序列），复用这套解析器只会读出
	 * 垃圾宽高。H.264 的宽高由上游 ffprobe 给（play.sh 传 argv[2]/[3]），
	 * 拿不到就按常见 1080p 开，驱动靠码流里的 SPS 自己纠正。 */
	if (g_h264)
		return 0;

	while (i + 6 < stream_size) {
		size_t pl;

		if (!(stream[i] == 0 && stream[i+1] == 0 && stream[i+2] == 1)) {
			i++;
			continue;
		}
		pl = i + 3;                    /* NAL header */
		if (nal_type(&stream[pl]) == 33) {
			size_t n = 0, j = pl + 2;  /* skip 2-byte NAL header */
			static const int ptls[] = { 88, 96, 92, 100, 104 };
			unsigned k;

			/* 去防竞争字节，遇到下一个起始码停止 */
			for (; j < stream_size && n < sizeof(buf); j++) {
				if (n >= 2 && buf[n-1] == 0 && buf[n-2] == 0 &&
				    stream[j] == 3) {
					if (j + 1 >= stream_size ||
					    stream[j+1] > 3)
						break;
					continue;
				}
				if (j + 2 < stream_size && stream[j] == 0 &&
				    stream[j+1] == 0 && stream[j+2] == 1)
					break;
				buf[n++] = stream[j];
			}
			if (getenv("SPSDBG"))
				printf("SPSDBG nal=%zu n=%zu\n", i, n);
			if (n < 12)
				return 0;
			for (k = 0; k < sizeof(ptls) / sizeof(ptls[0]); k++) {
				if (sps_try(buf, n, ptls[k], ow, oh)) {
					struct ColorMetadata cm;

					/* 宽高定了，顺手把 VUI 的颜色描述补上：
					 * 这里失败不算错（很多码流没写 VUI），
					 * 所以只覆盖成功解析出来的部分 */
					memcpy(&cm, &g_cm, sizeof(cm));
					if (sps_color_parse(buf, n, ptls[k], &cm))
						memcpy(&g_cm, &cm, sizeof(cm));
					if (getenv("SPSDBG"))
						printf("SPSDBG ptl=%d -> %ux%u 色域=%s(%d) tf=%d mx=%d rng=%d bd=%d sar=%d:%d\n",
						       ptls[k], *ow, *oh, cm_gamut(),
						       g_cm.primaries, g_cm.transfer,
						       g_cm.matrix, g_cm.range,
						       g_cm.bit_depth,
						       g_cm.sar_num, g_cm.sar_den);
					return 1;
				}
			}
			return 0;
		}
		i = pl + 2;
	}
	return 0;
}

/* ---- 内容信号：HEVC prefix SEI（NAL 39）→ 真实内容峰值 ----
 * 只认两条 payload：
 *   144 content_light_level_info   maxCLL / maxFALL（nits，就是内容峰值）
 *   137 mastering_display_colour_volume  母版监视器峰值/最小亮度（×0.0001）
 * 其余 payload 一律跳过。不做完整 SEI 库，只取色调映射需要的两个数。
 */
static size_t rbsp_un(unsigned char *dst, size_t cap,
		      const unsigned char *src, size_t n)
{
	size_t i, o = 0;

	for (i = 0; i < n && o < cap; i++) {
		/* 去掉防竞争字节 0x03（00 00 03 → 00 00） */
		if (o >= 2 && dst[o - 1] == 0 && dst[o - 2] == 0 && src[i] == 3)
			continue;
		dst[o++] = src[i];
	}
	return o;
}

/* nal 指向 2 字节 NAL 头，n 是整个 NAL 的字节数（含头） */
static void csig_sei(const unsigned char *nal, size_t n)
{
	static unsigned char rb[2048];
	size_t i = 0, len;	/* rb 已经是 nal+2 之后的 RBSP，别再跳 2 字节头 */
	int found = 0;

	/* 一个 SEI NAL 不可能超过 1MB。超了就是调用侧的偏移错了，
	 * 宁可不解析也不能把压缩数据当 SEI 扫（历史事故：280149 nits）。 */
	if (n < 4 || n > (size_t)1 << 20)
		return;
	len = rbsp_un(rb, sizeof(rb), nal + 2, n - 2);
	while (i + 2 <= len) {
		unsigned type = 0, size = 0;

		while (i < len && rb[i] == 0xff) { type += 255; i++; }
		if (i >= len) break;
		type += rb[i++];
		while (i < len && rb[i] == 0xff) { size += 255; i++; }
		if (i >= len) break;
		size += rb[i++];
		if (getenv("SEIDBG2"))
			printf("SEIDBG2 payload type=%u size=%u i=%zu len=%zu\n",
			       type, size, i, len);
		if (i + size > len) break;	/* 截断的 SEI，别越界读 */
		if (type == 137 && size >= 24) {
			const unsigned char *p = rb + i;
			double prim[3][2], wp[2];
			int c, id;

			/* 前 16 字节：3 组原色 + 白点，单位 0.00002。
			 * 只留"属于哪个色域"的结论（ColorMetadata.primaries 是枚举），
			 * 坐标本身不存：存了也没人按坐标算，反而多一份会过期的状态。 */
			for (c = 0; c < 3; c++) {
				prim[c][0] = (((unsigned)p[c * 4 + 0] << 8) | p[c * 4 + 1]) * 0.00002;
				prim[c][1] = (((unsigned)p[c * 4 + 2] << 8) | p[c * 4 + 3]) * 0.00002;
			}
			wp[0] = (((unsigned)p[12] << 8) | p[13]) * 0.00002;
			wp[1] = (((unsigned)p[14] << 8) | p[15]) * 0.00002;
			/* VUI 没写 colour_primaries 才用 SEI 的母版原色兜底：
			 * 两者理论上一致，冲突时 VUI 更权威（SEI 描述的是母版监视器） */
			id = cm_prim_from_sei(prim, wp);
			if (!g_cm.primaries && id)
				g_cm.primaries = id;

			g_cm.mastering_max_luminance = (((unsigned)p[16] << 24) | ((unsigned)p[17] << 16) |
							((unsigned)p[18] << 8) | p[19]) * 0.0001f;
			g_cm.mastering_min_luminance = (((unsigned)p[20] << 24) | ((unsigned)p[21] << 16) |
							((unsigned)p[22] << 8) | p[23]) * 0.0001f;
		} else if (type == 144 && size >= 4) {
			g_cm.max_cll = (float)(((unsigned)rb[i] << 8) | rb[i + 1]);
			g_cm.max_fall = (float)(((unsigned)rb[i + 2] << 8) | rb[i + 3]);
		}
		found = 1;
		i += size;
	}
	if (found && getenv("SEIDBG"))
		printf("SEIDBG cll=%.0f/%.0f md=%.0f/%.0f 色域=%s(%d) tf=%d mx=%d rng=%d bd=%d\n",
		       g_cm.max_cll, g_cm.max_fall,
		       g_cm.mastering_max_luminance, g_cm.mastering_min_luminance,
		       cm_gamut(), g_cm.primaries, g_cm.transfer, g_cm.matrix,
		       g_cm.range, g_cm.bit_depth);
	if (found)
		g_csig_seen++;
}

#ifdef USE_DRM
/* 零拷贝验证：vdec 导出的 NV12M 两块 dmabuf 能否被 card0 直接当成 NV12 fb */
static void drm_import_test(int yfd, int cfd, unsigned w, unsigned h)
{
	const char *dev = getenv("DRMDEV") ? getenv("DRMDEV") : "/dev/dri/card0";
	struct drm_mode_fb_cmd2 fb = {0};
	struct drm_prime_handle ph;
	int dfd = open(dev, O_RDWR | O_CLOEXEC);
	uint32_t handles[2];

	if (dfd < 0) {
		printf("DRM: open %s failed: %s\n", dev, strerror(errno));
		return;
	}

	ph.fd = yfd; ph.handle = 0; ph.flags = 0;
	if (ioctl(dfd, DRM_IOCTL_PRIME_FD_TO_HANDLE, &ph) < 0) {
		printf("DRM: FD_TO_HANDLE(Y) failed: %s\n", strerror(errno));
		goto out;
	}
	handles[0] = ph.handle;

	ph.fd = cfd; ph.handle = 0; ph.flags = 0;
	if (ioctl(dfd, DRM_IOCTL_PRIME_FD_TO_HANDLE, &ph) < 0) {
		printf("DRM: FD_TO_HANDLE(C) failed: %s\n", strerror(errno));
		goto out;
	}
	handles[1] = ph.handle;
	printf("DRM: handles Y=%u C=%u\n", handles[0], handles[1]);

	fb.width = w;
	fb.height = h;
	fb.pixel_format = DRM_FORMAT_NV12;
	fb.handles[0] = handles[0];
	fb.handles[1] = handles[1];
	fb.pitches[0] = w;
	fb.pitches[1] = w;
	fb.offsets[0] = 0;
	fb.offsets[1] = 0;
	if (ioctl(dfd, DRM_IOCTL_MODE_ADDFB2, &fb) < 0)
		printf("DRM: ADDFB2 NV12 %ux%u FAILED: %s\n", w, h, strerror(errno));
	else
		printf("DRM: ADDFB2 NV12 %ux%u OK fb_id=%u\n", w, h, fb.fb_id);
out:
	close(dfd);
}

/* ---------- HDR10 → SDR tone mapping（软件，就地改写 NV12） ----------
 * 输入：vdec 出来的是 8bit NV12，但内容是 PQ(SMPTE2084) + BT.2020，
 *       即"码值是 HDR 的，容器是 8bit 的" —— 直接上屏就是灰蒙蒙低对比。
 * 做法：Y 走一张 256 项 LUT（PQ 码 → 线性光 → 压缩 → BT.709 OETF 编码），
 *       Cb/Cr 按同点 Y 的码值增益等比缩放（保持色相/饱和度）再乘色域压缩系数。
 * 全部在已 mmap 的采集缓冲上原地做，不解码后拷内存、不加中间帧。
 *
 * 环境变量：
 *   TM=0|1|off|on|clip|curve|reinhard|hable   （默认：HDR=1 时开，curve 曲线）
 *   TM_SRC_PEAK=<nits> 覆盖内容峰值；不给就从码流 SEI 的 maxCLL 读（见 csig.h），
 *                      都没有才用 1000 兜底并在日志里标"默认"
 *   TM_TARGET=200      SDR 屏峰值/参考白 nits（面板亮就把这个调大）
 *   TM_SAT=0.85        BT.2020 → BT.709 色域压缩系数（1=不压，偏艳）
 *   TM_KNEE=0.7        拐点位置（0..1，越小越早压缩、越"电影感"）
 *   TMDIAG=1           打印映射前后 Y 的 min/max/mean
 */
#define TM_CLIP 0
#define TM_CURVE 1
#define TM_REINHARD 2
#define TM_HABLE 3

struct tmctx {
	int on, curve, diag, built, full, noop, time_it, gmode;
	int dither;		/* TMDITHER=0 关：A/B 比抖动效果用 */
	int src_env;		/* TM_SRC_PEAK 显式给了：用户说了算，不再自动跟 SEI */
	int src_auto;		/* 峰值是 SEI/兜底来的，SEI 到了要自己重建 LUT */
	int sat_env;		/* TM_SAT 显式给了：用户说了算，不跟色域走 */
	int pri;		/* 编表时用的 colour_primaries，变了要重算 sat 并重建 */
	int tf;			/* 编表时用的 transfer（HG_TF_*），变了要重建 */
	int tf_env;		/* TM= 显式给了：用户指定，不再按 VUI 自动开关 */
	int mat;		/* 色度走 2020→709 3x3（2020/未标源），0=标量增益 */
	double src_peak, target, sat, knee;
	unsigned char lut[256];		/* Y 单通道码值映射 */
	unsigned short gain[256];	/* Q10 增益：1024 = 1.0，给 Cb/Cr 用 */
	unsigned calls;
	double t_acc;
};
static struct tmctx tm;

/* 色彩数学统一在 hdrcolor.inc（glout.c 和 hdr-selftest.c 吃同一份文本） */
#include "hdrcolor.inc"

static void tm_to_hc(const struct tmctx *t, struct hdrcolor *c)
{
	c->on = t->on;
	c->curve = t->curve;		/* TM_* 与 HC_* 数值一致 */
	c->src_peak = t->src_peak;
	c->target = t->target;
	c->sat = t->sat;
	c->knee = t->knee;
	c->full = t->full;
	c->enc = hc_enc_env();
	c->gain_mode = t->gmode;
	c->transfer = t->tf;
}

/* 把当前 tm 参数编成 256 项表并打一行日志（重建也走这条） */
static void tm_compile(void)
{
	struct hdrcolor c;

	tm_to_hc(&tm, &c);
	hc_build(&c, tm.lut, tm.gain);
	tm.built = 1;
	printf("TM: on tf=%s curve=%s gain=%s mat=%s enc=%s peak=%.0fnits(%s) target=%.0fnits sat=%.2f knee=%.2f\n",
	       hc_tf_name(tm.tf),
	       tm.curve == TM_CLIP ? "clip" : tm.curve == TM_REINHARD ? "reinhard" :
	       tm.curve == TM_HABLE ? "hable" : "curve",
	       tm.gmode == HC_GAIN_LIN ? "lin" : "code",
	       tm.mat ? hc_mat_name(tm.pri) : "无",
	       hc_enc_env() == HC_ENC_709 ? "bt709" : "bt1886",
	       tm.src_peak, tm.src_env ? "env" : csig_peak() > 0.0 ? "sei" : "默认",
	       tm.target, tm.sat, tm.knee);
	if (!tm.sat_env && tm.sat < 0.999)
		printf("TM: sat=%.2f 来自色域 %s（宽色域→709 压缩），TM_SAT 可覆盖\n",
		       tm.sat, cm_gamut());
}

static void tm_build(void)
{
	const char *e = getenv("TM");
	const char *hdr = getenv("HDR");

	memset(&tm, 0, sizeof(tm));
	tm.curve = TM_CURVE;
	tm.target = getenv("TM_TARGET") ? atof(getenv("TM_TARGET")) : 200.0;
	/* 峰值不再写死：优先码流自己的 maxCLL（csig.h 从 prefix SEI 读），
	 * 没有 mastering display 时退回母版峰值，两者都没有才用 1000 兜底，
	 * 而且打印出来说明是兜底——静默用假峰值就是之前那个长期问题。
	 * TM_SRC_PEAK 仍然可以显式覆盖，此时完全按用户的值，不跟 SEI。
	 */
	if (getenv("TM_SRC_PEAK")) {
		tm.src_peak = atof(getenv("TM_SRC_PEAK"));
		tm.src_env = 1;
	} else if (csig_peak() > 0.0) {
		tm.src_peak = csig_peak();
		tm.src_auto = 1;
	} else {
		tm.src_peak = 1000.0;
		tm.src_auto = 1;	/* 等 SEI 到，tm_refresh() 会重建 */
	}
	/* 饱和度跟着色域走，不再是独立旋钮（design_color.md §4.3.4）：
	 * 2020 源才需要往 709 压，709 源 sat=1.0（一个像素都不动）。
	 * TM_SAT 仍可覆盖，但那就是用户在“调味道”，日志里标 env。
	 */
	if (getenv("TM_SAT")) {
		tm.sat = atof(getenv("TM_SAT"));
		tm.sat_env = 1;
	} else {
		tm.sat = hc_sat_from_primaries(g_cm.primaries, 0.85);
	}
	tm.pri = g_cm.primaries;
	tm.mat = hc_needs_mat(tm.pri);
	tm.knee = getenv("TM_KNEE") ? atof(getenv("TM_KNEE")) : 0.7;
	tm.diag = getenv("TMDIAG") != NULL;
	tm.noop = getenv("TMNOOP") != NULL;	/* 只读写不做变换：量带宽上限 */
	{
		const char *d = getenv("TMDITHER");

		tm.dither = !(d && (!strcmp(d, "0") || !strcmp(d, "off")));
	}
	tm.time_it = getenv("TMTIME") != NULL;
	tm.full = getenv("TM_FULL") != NULL;	/* 源是全范围（少见） */
	{	/* TM_GAIN=code（默认/历史）| lin（线性光比值，暗部不掉色） */
		const char *gm = getenv("TM_GAIN");

		tm.gmode = (gm && (!strcmp(gm, "lin") || !strcmp(gm, "linear"))) ?
			  HC_GAIN_LIN : HC_GAIN_CODE;
	}
	if (tm.src_peak < tm.target) tm.src_peak = tm.target;
	if (tm.knee <= 0.05 || tm.knee >= 1.0) tm.knee = 0.7;
	if (tm.sat <= 0.0 || tm.sat > 2.0)
		tm.sat = tm.sat_env ? 0.85 : hc_sat_from_primaries(g_cm.primaries, 0.85);

	/* 开关：显式 TM= 优先；否则看码流自己的 VUI 传递函数（PQ/HLG 才映射，
	 * SDR 一律关掉），VUI 没写才退回 HDR=1（play.sh 用 ffprobe 判出来）。
	 * 之前只有 HDR= 一个来源，ffprobe 判错或者 SDR 片带了个 HDR 标记，
	 * 整片就被当 PQ 压一遍——发灰，还查不出来。 */
	if (e && (!strcmp(e, "0") || !strcmp(e, "off") || !strcmp(e, "no"))) {
		tm.on = 0;
		tm.tf_env = 1;		/* 用户明说不管，就不跟 VUI 走 */
		tm.tf = g_cm.transfer;
		return;
	}
	if (e && (!strcmp(e, "clip"))) tm.curve = TM_CLIP;
	else if (e && (!strcmp(e, "reinhard"))) tm.curve = TM_REINHARD;
	else if (e && (!strcmp(e, "hable"))) tm.curve = TM_HABLE;
	else if (e && (!strcmp(e, "curve") || !strcmp(e, "soft"))) tm.curve = TM_CURVE;
	if (e && (!strcmp(e, "1") || !strcmp(e, "on") || !strcmp(e, "yes") ||
		  !strcmp(e, "clip") || !strcmp(e, "curve") || !strcmp(e, "soft") ||
		  !strcmp(e, "reinhard") || !strcmp(e, "hable"))) {
		tm.on = 1;
		tm.tf_env = 1;
	} else {
		int h = cm_is_hdr();

		if (h == 1 && g_cm.transfer == 18) {
			/* §4.3.7：HLG 只识别，不映射（同 tm_refresh） */
			tm.on = 0;
			printf("TM: VUI=HLG（transfer=18），本期不做 HLG 映射，"
			       "回退 SDR 直显（TM=1 可强制）\n");
			tm.tf = g_cm.transfer;
			return;
		} else if (h == 1) {
			tm.on = 1;
		} else if (h == 0) {
			tm.on = 0;	/* VUI 说是 SDR：透传，别映射 */
			printf("TM: VUI=%s 不是 HDR，映射关闭（透传）\n", cm_tf_name());
			tm.tf = g_cm.transfer;
			return;
		} else {
			/* VUI 没写：HDR= 显式优先，否则按位深判（hc_auto_on：
			 * 10bit 才当 HDR），但位深只是必要条件——还要有宽色域
			 * 或 SEI 亮度元数据（cm_hdr_by_meta，见 csig.h）。只靠
			 * 10bit 就压，整片 1080p 10bit SDR 会被当 PQ 压一遍：
			 * 中灰发白、高光削平，外加 sat=0.90 去饱和。 */
			if (hdr && (!strcmp(hdr, "1") || !strcmp(hdr, "on")))
				tm.on = 1;
			else if (hdr && (!strcmp(hdr, "0") || !strcmp(hdr, "off")))
				tm.on = 0;
			else if (!hc_auto_on(g_cm.transfer, g_cm.bit_depth))
				tm.on = 0;
			else
				tm.on = cm_hdr_by_meta();
			printf("TM: VUI=未标，判 %s（bd=%d 色域=%s SEI峰值=%.0f，HDR= 可覆盖）\n",
			       tm.on ? "HDR" : "SDR 透传",
			       g_cm.bit_depth ? g_cm.bit_depth : 0,
			       cm_gamut(), csig_peak());
		}
	}
	tm.tf = g_cm.transfer;		/* 0=未标，按 PQ 兜底（hc_is_hdr） */

	if (!tm.on) return;
	tm_compile();
}

/* 峰值或传递函数变了（SEI 后到 / VUI 后到 / 换片）就重建 256 项表：
 * 不用重启，也不用等到下一帧才发现整片在按错的曲线压缩。每帧只多两次比较。
 */
static void tm_refresh(void)
{
	double p;
	int tfc = tm.tf_env ? tm.tf : g_cm.transfer;

	if (tfc != tm.tf) {		/* VUI 后到 / 换片：EOTF 换了 */
		int h = cm_is_hdr();

		if (!tm.tf_env && h == 1 && tfc == 18) {
			/* §4.3.7：HLG 是场景光 OETF，跟 PQ 不是一条曲线族，
			 * 本期只识别——压上去只会更灰，不如原样直显。 */
			tm.on = 0;
			printf("TM: VUI=HLG（transfer=18），本期不做 HLG 映射，"
			       "回退 SDR 直显（TM=1 可强制走 PQ 曲线）\n");
		} else if (!tm.tf_env && (h == 0 || h == 1)) {
			tm.on = (h == 1);
		}
		tm.tf = tfc;
		printf("TM: transfer→%s，%s（重建表）\n", hc_tf_name(tm.tf),
		       tm.on ? "开启映射" : "透传");
		if (tm.on)
			tm_compile();
		else {
			tm.built = 1;	/* 透传不需要表，但别每帧再进来编译 */
			return;
		}
	}
	/* VUI 后到/换片：色域变了，sat 得跟着重算，否则会拿 709 的 1.0
	 * 继续压 2020 片，或者反过来把 709 片当 2020 压掉色。 */
	if (!tm.sat_env && g_cm.primaries != tm.pri) {
		double s;

		tm.pri = g_cm.primaries;
		tm.mat = hc_needs_mat(tm.pri);
		s = hc_sat_from_primaries(tm.pri, 0.85);
		if (fabs(s - tm.sat) > 0.001) {
			tm.sat = s;
			printf("TM: 色域→%s，sat=%.2f 重算（重建表）\n",
			       cm_gamut(), tm.sat);
			if (tm.on) {
				tm_compile();
				return;	/* 表刚重建，峰值那步下帧再说 */
			}
		}
	}
	if (tm.src_env)
		return;
	p = csig_peak();
	if (p <= 0.0 || fabs(p - tm.src_peak) <= 0.5)
		return;
	tm.src_peak = (p < tm.target) ? tm.target : p;
	tm_compile();
}

/* 8x8 有序（Bayer）阈值。LUT 把 220 个输入码压进 112 个输出码，高光段
 * 更狠（knee=0.70 时 148..1000nits 只剩 36 个码，76 处相邻输入碰撞），
 * 平坦渐变直接出带。在输出码上叠 ±1 LSB 有序抖动：一半像素 +1、一半 -1，
 * 均值不变，一块 8x8 里能多辨约 1.6 bit 层次，代价是每像素两条饱和加减。
 * 抖动放在查表之后（输出码域），不是输入索引——索引 ±1 对"5 个输入码
 * 塌成一个输出码"毫无作用，只有抬输出电平才破得开。
 */
static const unsigned char hc_bayer8[8][8] = {
	{ 0, 32,  8, 40,  2, 34, 10, 42}, {48, 16, 56, 24, 50, 18, 58, 26},
	{12, 44,  4, 36, 14, 46,  6, 38}, {60, 28, 52, 20, 62, 30, 54, 22},
	{ 3, 35, 11, 43,  1, 33,  9, 41}, {51, 19, 59, 27, 49, 17, 57, 25},
	{15, 47,  7, 39, 13, 45,  5, 37}, {63, 31, 55, 23, 61, 29, 53, 21},
};
/* 三档：0..20 → -1，21..42 → 0，43..63 → +1，各档 21/22/21 个格子，
 * 均值精确为 0。早先写成二档（全 ±1）平坦区会出固定棋盘纹——没有像素
 * 停在原码，宁可让多数像素保持原码、少数偏一格。 */
#define HC_DTH(th) ((th) < 21 ? -1 : (th) >= 43 ? 1 : 0)

/* 就地映射一块 NV12（NV12M 两块 plane） */
static void tm_apply(int idx, unsigned w, unsigned h)
{
	unsigned char *yp, *cp;
	unsigned ystride, cstride, y, x;
	unsigned ymin = 255, ymax = 0;
	unsigned long ysum = 0;
	double t0;

	if (!tm.built) tm_build();
	else tm_refresh();
	if (!tm.on || !capbuf[idx].mem[0]) return;
	yp = capbuf[idx].mem2[0] ? capbuf[idx].mem2[0] : capbuf[idx].mem[0];
	cp = capbuf[idx].mem2[0] ? capbuf[idx].mem2[1] : capbuf[idx].mem[1];
	if (capbuf[idx].mem2[0] && tm.calls == 0)
		printf("TM: Y 走 dmabuf 映射 (mem2)\n");
	ystride = (capbuf[idx].len[0] % h == 0 && capbuf[idx].len[0] / h >= w) ?
		  capbuf[idx].len[0] / h : w;
	cstride = (cp && (h / 2) && capbuf[idx].len[1] % (h / 2) == 0) ?
		  capbuf[idx].len[1] / (h / 2) : w;
	t0 = (tm.diag || tm.time_it || tm.noop) ? now_s() : 0;

	/* 色度：2x2 一块，用左上角 Y 的码值查增益。
	 * 必须跑在 Y 平面被 LUT 改写之前 —— 表是按"输入码"编的：
	 *   gain[v]  输入码 v 的色度增益
	 *   lut[v]   输入码 v 该变成的输出码
	 * 原来这段放在 Y 之后，ry[x] 已经是输出码，等于拿错行去查表
	 * （输入 90 输出 150 的暗部会按 150 的增益去动色度）。
	 */
	if (cp) {
		if (tm.mat) {
			/* 源色域→709：色度域 3x3（hdrcolor.inc 的 hc_chroma709，
			 * 和 GL 片元的 uGm 同一组系数）+ 绕亮度轴去饱和，
			 * Y 保持 LUT 值。矩阵按 primaries 选，循环外取一次。 */
			const double *gm = hc_mat(tm.pri);

			for (y = 0; y + 1 < h; y += 2) {
				unsigned char *cr = cp + (size_t)(y / 2) * cstride;
				unsigned char *ry = yp + (size_t)y * ystride;

				for (x = 0; x + 1 < w; x += 2) {
					unsigned char src = ry[x];
					double ou, ov;

					hc_chroma709(tm.lut[src], cr[x], cr[x + 1],
						     (double)tm.gain[src], tm.sat,
						     gm, &ou, &ov);
					cr[x] = (unsigned char)(ou + 0.5);
					cr[x + 1] = (unsigned char)(ov + 0.5);
				}
			}
		} else {
			for (y = 0; y + 1 < h; y += 2) {
				unsigned char *cr = cp + (size_t)(y / 2) * cstride;
				unsigned char *ry = yp + (size_t)y * ystride;

				for (x = 0; x + 1 < w; x += 2) {
					unsigned g = tm.gain[ry[x]];
					int u = cr[x], v = cr[x + 1];

					u = 128 + (((u - 128) * (int)g) >> 10);
					v = 128 + (((v - 128) * (int)g) >> 10);
					cr[x] = (unsigned char)(u < 0 ? 0 : u > 255 ? 255 : u);
					cr[x + 1] = (unsigned char)(v < 0 ? 0 : v > 255 ? 255 : v);
				}
			}
		}
	}

#ifdef HAVE_NEON
	/* Y 平面：ARMv8 TBL 一次查 64 字节表，4 条 TBL + 4 条 select 处理 16 像��。
	 * 采集缓冲是 Normal-NC 映射，ALU 几乎不占时间，瓶颈只在访存。
	 */
	if (!tm.diag && !tm.noop) {
		uint8x16_t t0 = vld1q_u8(tm.lut + 0);
		uint8x16_t t1 = vld1q_u8(tm.lut + 16);
		uint8x16_t t2 = vld1q_u8(tm.lut + 32);
		uint8x16_t t3 = vld1q_u8(tm.lut + 48);
		uint8x16_t t4 = vld1q_u8(tm.lut + 64);
		uint8x16_t t5 = vld1q_u8(tm.lut + 80);
		uint8x16_t t6 = vld1q_u8(tm.lut + 96);
		uint8x16_t t7 = vld1q_u8(tm.lut + 112);
		uint8x16_t t8 = vld1q_u8(tm.lut + 128);
		uint8x16_t t9 = vld1q_u8(tm.lut + 144);
		uint8x16_t ta = vld1q_u8(tm.lut + 160);
		uint8x16_t tb = vld1q_u8(tm.lut + 176);
		uint8x16_t tc = vld1q_u8(tm.lut + 192);
		uint8x16_t td = vld1q_u8(tm.lut + 208);
		uint8x16_t te = vld1q_u8(tm.lut + 224);
		uint8x16_t tf = vld1q_u8(tm.lut + 240);
		uint8x16x4_t q0 = {{t0, t1, t2, t3}};
		uint8x16x4_t q1 = {{t4, t5, t6, t7}};
		uint8x16x4_t q2 = {{t8, t9, ta, tb}};
		uint8x16x4_t q3 = {{tc, td, te, tf}};
		const uint8x16_t c0 = vdupq_n_u8(0), c1 = vdupq_n_u8(1);
		const uint8x16_t c2 = vdupq_n_u8(2), c3 = vdupq_n_u8(3);
		const uint8x16_t m63 = vdupq_n_u8(63);
		/* 抖动用：每行两条 16 像素的 0/1 掩码（Bayer 周期 8、重复两遍
		 * 就够，因为 x 每次跨 16 且从 0 起，x&15 的模式每轮都一样）。
		 * inc=这一格 +1，dec=这一格 -1，两者都不置位的格子保持原码。 */
		const uint8x16_t clo = vdupq_n_u8(tm.full ? 0 : 16);
		const uint8x16_t chi = vdupq_n_u8(tm.full ? 255 : 235);
		unsigned char bm_inc[8][16], bm_dec[8][16];
		int bi, bj;

		for (bi = 0; bi < 8; bi++)
			for (bj = 0; bj < 16; bj++) {
				int t = hc_bayer8[bi][bj & 7];

				bm_inc[bi][bj] = t >= 43;
				bm_dec[bi][bj] = t < 21;
			}

		for (y = 0; y < h; y++) {
			unsigned char *r = yp + (size_t)y * ystride;
			const uint8x16_t inc = vld1q_u8(bm_inc[y & 7]);
			const uint8x16_t dec = vld1q_u8(bm_dec[y & 7]);

			for (x = 0; x + 16 <= w; x += 16) {
				uint8x16_t v = vld1q_u8(r + x);
				uint8x16_t idx = vandq_u8(v, m63);
				uint8x16_t hi = vshrq_n_u8(v, 6);
				uint8x16_t o;

				if (tm.noop) {
					o = v;
				} else {
					uint8x16_t a = vqtbl4q_u8(q0, idx);
					uint8x16_t b = vqtbl4q_u8(q1, idx);
					uint8x16_t c = vqtbl4q_u8(q2, idx);
					uint8x16_t d = vqtbl4q_u8(q3, idx);

					a = vbslq_u8(vceqq_u8(hi, c1), b, a);
					c = vbslq_u8(vceqq_u8(hi, c3), d, c);
					o = vbslq_u8(vceqq_u8(hi, c2), c, a);
					o = vbslq_u8(vceqq_u8(hi, c0), vqtbl4q_u8(q0, idx), o);
					if (tm.dither) {
						o = vqaddq_u8(vqsubq_u8(o, dec), inc);
						o = vminq_u8(vmaxq_u8(o, clo), chi);
					}
				}
				vst1q_u8(r + x, o);
			}
			for (; x < w; x++) {
				int t;

				if (tm.noop) continue;
				t = tm.lut[r[x]];
				if (tm.dither)
					t += HC_DTH(hc_bayer8[y & 7][x & 7]);
				r[x] = (unsigned char)(t < (tm.full ? 0 : 16) ? (tm.full ? 0 : 16)
						       : t > (tm.full ? 255 : 235) ? (tm.full ? 255 : 235) : t);
			}
		}
	} else
#endif
	{
		for (y = 0; y < h; y++) {
			unsigned char *r = yp + (size_t)y * ystride;

			for (x = 0; x < w; x++) {
				unsigned char v = r[x];

				if (tm.diag) {
					if (v < ymin) ymin = v;
					if (v > ymax) ymax = v;
					ysum += v;
				}
				if (tm.dither) {
					int t = tm.lut[v] + HC_DTH(hc_bayer8[y & 7][x & 7]);
					int lo = tm.full ? 0 : 16, hi = tm.full ? 255 : 235;

					r[x] = (unsigned char)(t < lo ? lo : t > hi ? hi : t);
				} else {
					r[x] = tm.lut[v];
				}
			}
		}
	}
	if (tm.diag && (tm.calls < 3 || tm.calls % 96 == 0))
		printf("TM: %ux%u stride=%u/%u Y in[%u..%u] mean=%.1f -> LUT out %.1fms\n",
		       w, h, ystride, cstride, ymin, ymax,
		       (double)ysum / ((double)w * h), (now_s() - t0) * 1000.0);
	tm.calls++;
	tm.t_acc += now_s() - t0;
	if (tm.time_it || tm.noop) {
		if (tm.calls < 4 || tm.calls % 24 == 0)
			printf("TM: frame %u %ux%u noop=%d cost=%.1fms (%.2f GB/s)\n",
			       tm.calls, w, h, tm.noop, (now_s() - t0) * 1000.0,
			       (double)w * h * 1.5 / (now_s() - t0) / 1e9);
	}
}
#endif	/* USE_DRM（色彩/tone mapping 与 DRM 探测到此为止） */

/* ---------- Renderer（上屏的唯一出口） ----------
 * 播放器只认 render.h：解、喂、seek、会话重建、pts、缓冲生命周期都在这边，
 * "这一帧怎么变成光"全在两个后端里。换 A/B 只是 RENDER=drm|gl。
 */
static struct renderer *rend;
static int g_drop_owners;	/* 会话重建中：owner 已作废，别再往旧 fd 上 QBUF */
double g_play_fps = 24.0;	/* 播放配速；0 = 不限速（测吞吐） */
/* 声画偏斜探针（SYNC=1）：重建/seek 之后画面必须跳过一整个 GOP 才能重新
 * 起解，这段时间音频照走（ffmpeg -re 按墙钟灌 PCM），两边差多少必须能量
 * 出来——"跳段"（两边一起丢）和"错位"（只丢画面）是两种完全不同的病，
 * 光看日志分不清。d = 音频走过的时长 - 画面帧号走过的时长。 */
static int    g_sync_dbg;
/* 落后丢帧（DROP_LATE=<ms>，0=关，缺省=一帧的时间）。
 * 解码渲染一帧要真花钱：4K 屏上 GPU 整屏放大一帧 30~46 ms，而 24 fps
 * 的格子只有 41.7 ms —— 硬撑"一帧不丢"的结果就是每帧都欠一点点账，欠
 * 账只能往后排队（配速只许迟到不许早到），误差线性累积（实测 45 s 漂
 * +1.9 s，越到后面越像"声音一点一点跑到前面去"）。
 * 所以落后超过阈值就把这一帧直接还回解码器：不做色调映射、不转格式、
 * 不提交上屏，下一帧的 due 又往后走一格，误差因此被钉死在阈值以内。
 * 这是 mpv/vlc 一直在做的事（丢帧抹平，而不是硬等）。 */
static double g_drop_late = -1.0;	/* 阈值（ms）；<0=按一帧算，0=不丢 */
static long   g_drop_n;			/* 丢掉的上屏候选帧数（诊断） */
/* seek 之后上屏的帧数：诊断口径。got 是"这次进程一共解了多少帧"，跨 seek
 * 不清零，拿它当位置量（got/fps）就会在 seek 后凭空多出十几秒 —— 2026-11-20
 * 就是被这条假数据带偏，找了一轮"音画差 20 秒"的幽灵 bug。 */
static long   g_shown_n;
static long   g_sync_ms0 = -1;
static double g_play_lead = 6;		/* 解码最多领先上屏几帧（背压） */
static int g_need_tm;			/* 后端不吃 HDR：播放器侧先 CPU 转 SDR */

/* ---------- 给控制面看的活值（/tmp/play.sock 的 status/pos）----------
 * 时间轴：t_clock0 是"会话内 0 秒"的墙钟锚点，暂停期间要把它往后推，
 * 所以真正的时钟是 t_clock0 + pctl_pause_seconds()。位置由这两个算，
 * 不再是"心跳一行 10 秒"那种粗粒度（遥控器连按时位置不动的观感就是它）。
 */
static double g_t_clock0;
static int    g_au_pub;			/* 已解出 AU 数（诊断用） */

/* ---------- 播放时钟：音频是主钟，视频只从动 ----------
 * 声音和画面在两个晶振上（ALSA 采样钟 vs 墙钟），拿墙钟按"假定 24fps"
 * 推画面，长片必然漂 —— 差 0.1% 就是 10 分钟偏 0.6 秒。音频位置是采样级
 * 的真值（aout_played_ms，hw_ptr 折算），所以画面只问它："第 got 帧该在
 * 主钟走到哪一刻上屏"，再折回墙钟去睡（带节拍器的后端要一个绝对时刻排
 * vblank 槽，不带的由这里睡够）。
 *
 * 起播锚定：音频线程通常比视频先跑几百毫秒（ffmpeg 先填满 ring），拿绝对
 * 位置对齐会白丢一截画面。锚在第一帧上，之后才跟音频走。
 *
 * 暂停不用平移锚点：due 只跟 (ft - at) 这个差值有关，暂停期间两边一起冻住，
 * resume 后差值不变，不会一口气追帧。
 *
 * 停走保护：声卡 xrun / FIFO 断流时 played_ms 不动，画面不能陪着冻死；
 * 超过 1s 没动就退回墙钟，等它再动起来重新锚定（不跳帧）。
 */
static double g_seg_ss;		/* 本段内容 0 秒 = 片里的第几秒（seek 后重设） */
static long   g_seek_got;	/* 本段起点的帧号（got 在 seek 后不清零，得自己减） */
static long   g_pace_seen;	/* 上次看到的 played_ms */
static double g_pace_seen_t;	/* played_ms 上次变化的墙钟（0 = 本段还没动过） */
static double g_aclk;		/* 平滑后的音频位置（秒） */
static double g_aclk_t;		/* 上次采样墙钟（0 = 还没采过） */
static double g_fw_lag;		/* 兜底接管那一刻锁存的滞后（秒），本段内恒定 */
static int    g_fw_on;		/* 本段是否已进入兜底（滞后已量过） */
static double g_pace_anc;	/* 配速的目标偏移（秒）：见 aclk_pos 上面那段 */
static int    g_pace_anc_set;	/* 本段锚点是否已经量过 */

/* 平滑的音频钟：配速只能用它，不能用 aout_played_ms() 的裸值。
 *
 * 裸值 = written - delay，delay 来自 SNDRV_PCM_IOCTL_DELAY，这颗 SoC 上
 * 是按 period 跳的：同一帧里连读两次能差 60~80 ms（实测 got=6 时
 * 一次 184 ms、一次 116 ms）。拿它直接算 due，等于把抖动当成"画面跑
 * 偏了"，每帧多睡/少睡几十毫秒，帧率就在 24~36 之间抖；起播那一刻更
 * 糟：刚 PREPARE 完 delay 偏小，played 会瞬间虚高一小截，第一帧就吃到
 * 一笔负的 due，整段画面从此永久早 80~100 ms。
 *
 * 所以位置只按墙钟推，再用裸值慢慢纠（8%/帧，晶振差 0.1% 也够跟上）；
 * 只有真跳变（seek、xrun 重灌、暂停超过 0.5 s）才直接对齐。 */
static double aclk_pos(long ms, double now)
{
	double raw = (double)ms / 1000.0;

	if (ms < 0) return -1;
	if (g_aclk_t <= 0 || now - g_aclk_t > 0.5 ||
	    raw - g_aclk > 0.5 || g_aclk - raw > 0.5) {
		g_aclk = raw;
		g_aclk_t = now;
		return g_aclk;
	}
	g_aclk += now - g_aclk_t;
	/* 纠偏系数要小：这个钟同时被配速器"钉住"（每帧都要求
	 * aclk == vp），纠偏太猛就成了两个环互相顶——实测 0.08 时
	 * aclk 会稳定地压在裸值上方 ~100 ms，配速器再把这 100 ms
	 * 原样搬到画面上（err 恒 -98ms）。0.002 只够吸晶振差
	 * （0.1% 也就几秒跟上），不跟延迟抖动较劲。 */
	g_aclk += (raw - g_aclk) * 0.002;
	g_aclk_t = now;
	return g_aclk;
}

/* 配速：声音是主钟，但"这一帧什么时候该出现"只能由帧号算。
 *
 * 两边的绝对内容位置都在手边：画面 vp = (got - g_seek_got) / fps，
 * 声音 au = played_ms / 1000（aout_drop 时归零，seek 后两边零点一致）。
 * 要让这一帧上屏的时刻 T 满足 au(T) == vp，也就只差 (vp - au) 要等。
 *
 *   due = now + (vp - au)
 *
 * 早先的写法 due = wall0 + (ms - ms0) 只有音频这一笔账：锚点之后
 * played_ms 每 5~10 ms 才动一格，连着两帧往往读到同一个值 → due 相同
 * → 不睡，画面按解码速度往前冲（24fps 的片子解码能到 50~60 fps，
 * 画面跑到声音前面，听感就是"音频没同步画面"）。反过来把帧号那一笔
 * 再加一遍就是两份账一起涨（那次实测 24fps 只跑出 12 fps）。
 *
 * 但绝对位置本身没有记忆：起播那一刻的读数偏了多少，整段就永久偏
 * 多少（实测起播后恒 -100 ms：第一帧的 played_ms 刚 PREPARE 完还没
 * 稳，读数虚高一截，这笔"贷"被 due 记住，之后每帧都按它睡，声音就一直
 * 慢 0.1 s）。所以外挂一个慢环：每次真上屏都量一次 e = 听到 - 画面显
 * 示的位置，|e| 超死区就一点点挪目标 g_pace_anc（2%/帧，50 帧≈1.7 s
 * 收干净），死区内不动——抖动源的量级是 ±20 ms，别去追它。
 *
 * 用绝对位置还顺手解决两件事：①开闸后声卡要 ~150 ms 才起转，那段
 * 时间里已经上屏的几帧会永久变成"画面比声音早 150 ms"——按绝对位置算
 * 就只是第一帧多等 150 ms，之后完全对齐；②声卡晶振和墙钟差 0.1% 也
 * 不积累，每帧重新量一次。
 *
 * 大跳（seek 重建、xrun 后 ring 一次预灌、断流 1 s）不是漂移，是跳变：
 * 大于 2 s 就不追也不等，当帧直接放掉。 */
/* 声音停走时的兜底：画面自己按帧率往前走，但**仍然走绝对时间轴**。
 *
 * 关键是锚点要算对。g_t_clock0 建的时候就减过段起点（t_play0 - g_ss0），
 * 而 got 是从段起点 0 数的 → 内容绝对位置 = g_seg_ss + (got - g_seek_got)/fps。
 * 老写法把这两笔漏了，60 s 处起播的片子 due 就比 now 早 60 s，帧帧判
 * "late=61261.3 ms"（4K 片末尾连丢 36 帧，那 9.5% 里 8% 是假的）。而
 * "声音停走"恰恰只在片子收尾关音频、xrun/FIFO 断流时触发，两处都该只是
 * 画面自己往前走，不该全丢。
 *
 * 为什么不改成「上一帧 due + 1/fps」递推（试过，能跑，但更差）：递推没有
 * 绝对锚点，掉一帧就永久偏一帧，没声卡（-a 0）时越播越飘。这里只补漏掉的
 * 两笔，绝对轴自带纠偏；SS=0 且没 seek 时（123/121 的常态）g_seg_ss=0、
 * g_seek_got=0，公式与改动前逐字等价 —— 对它们是零行为差异。 */
static double due_freewheel(long got)
{
	double abs_due;

	if (g_t_clock0 <= 0) return now_s();
	/* 绝对轴上这一帧该出现的时刻。g_t_clock0 建的时候就减过段起点
	 * （t_play0 - g_ss0），got 是从段起点 0 数的，所以内容绝对位置 =
	 * g_seg_ss + (got - g_seek_got)/fps。老写法把这两笔漏了：60 s 处起播
	 * 的片子 due 比 now 早整整 60 s，帧帧判 "late=61261.3 ms"（4K 片末尾
	 * 连丢 36 帧，那 9.5% 里 8% 是假的）。 */
	abs_due = g_t_clock0 + pctl_pause_seconds() + g_seg_ss +
	          (double)(got - g_seek_got) / g_play_fps;
	/* 只补锚点还不够：兜底接管的那一刻，画面往往已经有存量滞后（这颗
	 * SoC 上实测 1.1 s —— 音频先 EOF，画面还在按音频钟走，交接瞬间就
	 * 差了这么多）。绝对轴如实反映，于是尾巴上每一帧都"迟到 1.1 s"、
	 * 全被判丢（实测掉 11%）。存量不是漂移，不该倒到帧上：接管时把它
	 * 量一次、锁成常量，之后按绝对轴匀速走。
	 *
	 * 锁存而不是"上一帧 due + 1/fps"递推：递推没有绝对锚点，掉一帧就
	 * 永久偏一帧，没声卡（-a 0）时越播越飘。这里 abs_due 是绝对量，滞后
	 * 恒定，晶振差/调度抖动照样被纠回来。
	 *
	 * 对 121/123 是零行为差异：它们有声卡时根本不走这条路；无声卡时
	 * 接管瞬间滞后 ≈ 0（画面本来就按墙钟走），公式退化成改动前那条。 */
	if (!g_fw_on) {
		double l = now_s() - abs_due;

		g_fw_on = 1;
		if (l > 2.0) l = 2.0;
		if (l < -2.0) l = -2.0;
		g_fw_lag = l;
		printf("PACE: 配速转兜底（声音停走），锁存滞后 %+.0f ms\n", l * 1000.0);
	}
	return abs_due + g_fw_lag;
}

static double play_due_calc(long got)
{
	long ms = aout_played_ms();
	double now = now_s();
	double vp, au;

	/* 没声卡 / 声音停走 1 s 以上（xrun、FIFO 断流）：退回墙钟按帧率走，
	 * 画面不能陪着冻死。 */
	if (ms < 0)
		return due_freewheel(got);
	/* 第一次调用必须自己锚住时间戳。老写法只在"ms 变了"时才记时间，
	 * 起播头一帧 ms 恰好是 0、g_pace_seen 也是 0 → 一帧没记 → 之后
	 * 1 s 判成"声音停走"，整段退回墙钟自由跑，音频位置再也没被用过
	 * （aout_played_ms 恒 0 走的就是这条路，实测 anc 随便加都推不动画面，
	 * 因为 due 里根本没有那一笔）。 */
	if (!g_pace_seen_t || ms != g_pace_seen) {
		g_pace_seen = ms;
		g_pace_seen_t = now;
	} else if (now - g_pace_seen_t > 1.0) {
		return due_freewheel(got);
	}
	g_fw_on = 0;	/* 音频回来了：下次再转兜底要重新量滞后 */
	vp = (double)(got - g_seek_got) / g_play_fps + g_pace_anc;
	au = aclk_pos(ms, now);
	/* 只许迟到，不许早到：配速钟绝不能跑到硬件钟前头。
	 * 平滑钟按墙钟推，声卡那头一旦卡一拍（起播头 100 ms 就这样），
	 * 画面反而会抢在前面，而且抢出去就回不来（配速只能拖后，没法把
	 * 已上屏的帧收回来）。取 min 就把"抢跑"这条路堵死：硬件钟落后就
	 * 跟着等，硬件钟跳前（delay 抖动的虚高）则仍按平滑值走，不会跟着
	 * 一起抖。 */
	if ((double)ms / 1000.0 < au)
		au = (double)ms / 1000.0;
	/* 段起点锚一次：开闸那一刻音频内容已经跑到前面去了（首帧前 ffmpeg
	 * 早就把 PCM 灌进 ring，played_ms 一上来就是几十 ms），要是拿"内容
	 * 0 秒"跟它比，前几帧全是 due<now → 一股脑甩出去抢进度，画面直接
	 * 抢跑 3~4 帧（实测恒 -100 ms），之后渲染器按 30 fps 定拍走，配速
	 * 只能往后拖、没法把已经上屏的帧拉回来，这笔领先就永久留在那里。
	 * 所以段首帧把两条时间轴对齐：画面内容 0 秒 == 此刻的音频位置。 */
	if (!g_pace_anc_set) {
		g_pace_anc_set = 1;
		g_pace_anc = au - vp;
		if (g_pace_anc > 0.5) g_pace_anc = 0.5;
		if (g_pace_anc < -0.5) g_pace_anc = -0.5;
	}
	if (vp - au > 2.0 || au - vp > 2.0)
		return now;
	return now + (vp - au);
}

static double play_due(long got) { return play_due_calc(got); }

static long pl_pos_ms(void)
{
	long ms = aout_played_ms();

	if (g_t_clock0 <= 0) return 0;
	/* 有音频就以音频位置为准：段零点 + played_ms，就是"耳朵听到第几秒"。
	 * played_ms 在暂停期间冻住，暂停不需要额外修正。 */
	if (ms >= 0)
		return (long)(g_seg_ss * 1000.0) + ms;
	return (long)((now_s() - g_t_clock0 - pctl_pause_seconds()) * 1000.0);
}

static int pl_au(void) { return g_au_pub; }

/* ---------- 起播/seek 的音画对齐（闸门 + 开闸时机）----------
 * 病根：音频是主钟，可它自己不知道画面走到哪。ffmpeg 那条音频流一 spawn 就
 * 按 -re 往前灌，而视频这边还要预读 1MB、解析 SPS、开 V4L2 会话、等 RAP，
 * 首帧上屏时声音往往已经跑了 1~2 s；配速又锚在"首帧 = 音频此刻"，那 1~2 s
 * 就永久留在片子里 —— 听感就是"声音比画面快两秒"。
 *
 * 反过来用背压：首帧没上屏前关闸，aout 不取 fifo，ffmpeg 写满管道就停住，
 * 音频内容最多超前一个管道深度（<0.4 s）。首帧到了开闸，再等声卡真把 DMA
 * 拉起来（played_ms 从 0 动起来）才让画面走，抵消 start_threshold 的垫底。
 *
 * 只在"音频是独立进程"时做（spawn 模式 / AUDIO_SPAWN 模板）：同一条 ffmpeg
 * 顺序写两路时卡住声音就卡住画面（互等），那种链不关闸。
 * AUDIO_GATE=0 可关掉做对照。
 */
/* 音频专用模板：独立 ffmpeg，只喂 $AFIFO（见 main 里 AUDIO_SPAWN） */
static char   g_atpl[1024];

static int gate_enabled(void)
{
	const char *e = getenv("AUDIO_GATE");

	/* 一定要音频是独立进程才敢关闸：spawn 模式，或者 play.sh 给了
	 * AUDIO_SPAWN 模板（AVMODE / RAWMODE 都是播放器自己 fork 的那条音频
	 * ffmpeg）。以前这里只认 g_spawn_mode，AVMODE 下 gate_enabled() 恒 0
	 * → audio_gate(0)/audio_reseek() 全是空操作：就地快进时旧位置的 PCM
	 * 还压在 ALSA 缓冲 + 管道里（0.3~0.7 s 老声音），played_ms 也不归零，
	 * 新 -ss 落下去先播一截旧声再跳。 */
	if (!g_spawn_mode && !g_atpl[0]) return 0;
	if (e && *e && atoi(e) == 0) return 0;
	return aout_played_ms() >= 0;	/* 没声卡就不用闸了 */
}

/* 首帧回执：闸门开着，等这一帧真上屏了再放声音（见 render_pump 之后） */
static int g_gate_wait;

static void audio_gate(int on)
{
	if (!gate_enabled()) return;
	aout_set_gate(on);
	if (on) aout_flush_input();
}

/* seek 用：闸门放下 + 丢掉旧 PCM + ALSA 缓冲清空、位置归零 */
static void audio_reseek(void)
{
	if (!gate_enabled()) return;
	aout_set_gate(1);
	aout_flush_input();
	aout_drop();
}

/* 首帧开闸：等声卡起转（played_ms 动了）再放画面，最多等 1 s */
static void audio_ungate(void)
{
	double t0;
	long fed = aout_fed_ms(), ms = aout_played_ms();

	if (!gate_enabled()) {
		/* 诊断：不开闸时"首帧这一刻声音已经吃进去多少"就是超前量 */
		if (fed > 0) {
			printf("AVSYNC: 首帧未开闸 fed=%ld ms ← 声音超前量\n", fed);
			fflush(stdout);
		}
		return;
	}
	aout_set_gate(0);
	t0 = now_s();
	while ((ms = aout_played_ms()) == 0 && now_s() - t0 < 1.0)
		usleep(2000);
	printf("AVSYNC: 首帧开闸 fed=%ld→%ld played=%ld ms（等声卡 %.0f ms）\n",
	       fed, aout_fed_ms(), ms, (now_s() - t0) * 1000.0);
	fflush(stdout);
}

/* ---------- SPAWN：ffmpeg 收成子进程，seek 不整链重开 ----------
 * 以前 seek = play.sh 重开整条链，持 DRM master 的进程被杀 → 黑 0.8s。
 * 现在 kill 子进程 + 新 -ss 重开 + L2 重建 V4L2，DRM/GL 不动。
 * 模板按空白切词，词里的 {SS} 换成秒数。SS 给起播位置。
 */
static char   g_spawn_tpl[1024];
static pid_t  g_achild = -1;
static int    g_spawn_mode;
static pid_t  g_child = -1;
/* AVMODE（进程内 avdec 硬解）正在跑：这条路没有 SPAWN 模板，但同样能
 * 就地跳（avdec_seek），所以 seek 不该被打回 play.sh 去整链重开。 */
static int    g_av_live;
/* AVMODE 字幕时间轴偏移（秒）。就地 seek 会改它 —— 原来是一进循环就钉死
 * 的 static，快进之后字幕还停在片头那几句。 */
static double g_sub_off = -1.0;
static double g_seek_to = -1.0;
/* 当前位置从哪儿读：AVMODE 用 raw_pos_ms()（raw 链自己的时钟），
 * V4L2 路径用 pl_pos_ms()。相对 seek 和"从当前位置起算"的绝对 seek
 * 都走这里，否则 AVMODE 下基准是 -1/0，快进会从片头重算。 */
static long (*g_pos_fn)(void);
static long cur_pos_ms(void) { return g_pos_fn ? g_pos_fn() : -1L; }
static double g_ss0;
/* 片源总长（DUR 环境变量，play.sh 会导出；裸跑没给就是 -1 = 不知道）。
 * 知道长度就能把 seek 钳在片尾之前，不至于跳到 EOF 一帧不出。
 */
static double g_dur_total = -1.0;
/* 本次 seek 从哪儿来、目标多少：越界被弹回时要用它退回去 */
static double g_seek_base = -1.0;
static double g_seek_last = -1.0;
static double g_seek_ts;	/* 最后一次 seek 请求到达的时刻（连按合并） */
static int    g_seek_pending;	/* seek 已发、还没见到首帧 */
static int    g_seek_clamped;	/* 这次 seek 被片尾钳住了（OSD 换词） */
static int    g_seek_auto;	/* 这次 seek 是饿死自愈发起的（OSD 换词） */
static double g_end_hi = -1.0;	/* 越界探到的片尾上界（没 DUR 时的兜底） */

/* 掐死一个子进程，绝不无限等：ffmpeg 自己装了 SIGTERM handler，当它阻塞在
 * 写满的管道（视频）或写满的 fifo（音频）上时，handler 返回后 write() 被
 * SA_RESTART 续上 —— 进程永远退不出去，而老的 spawn_kill 对音频子是
 * waitpid(...,0)：播放器直接卡在内核 do_wait 里，seek 之后画面定住、声音
 * 断掉（实测 /proc/<pid>/stack = kernel_wait4 卡死在这）。
 *
 * hard=1：不客气，直接 SIGKILL。音频子进程就是这种：它此刻十有八九正写满
 * fifo 死等，SIGTERM 那 2 s 纯属浪费，反正 seek 后这些 PCM 全要丢。
 */
static void kill_child(pid_t *pp, int hard)
{
	int st, k;
	pid_t p = *pp;

	*pp = -1;
	if (p <= 0)
		return;
	if (hard) {
		kill(p, SIGKILL);
		waitpid(p, &st, 0);
		return;
	}
	kill(p, SIGTERM);
	for (k = 0; k < 200; k++) {
		pid_t w = waitpid(p, &st, WNOHANG);

		if (w == p || w < 0)
			return;			/* 收掉了 */
		usleep(10000);
	}
	kill(p, SIGKILL);
	waitpid(p, &st, 0);
}

static void spawn_kill(void)
{
	kill_child(&g_achild, 1);
	kill_child(&g_child, 0);
}

/* 模板切词 + {SS} 替换，argv 以 NULL 收尾 */
/* 模板切词上限：NAS + HTTP_OPT(reconnect×4) + 音频映射实测 37 个 token，
 * 老上限 32 会把 -f s16le 的 s16le 咬掉，argv 以孤零零的 -f 收尾，
 * ffmpeg 直接 "Missing argument for option 'f'" 拒绝启动（黑屏 + 秒退）。 */
#define SPAWN_MAX 128

static int spawn_argv(const char *tpl, double ss, char *argv[], int max)
{
	static char store[SPAWN_MAX][512];
	char num[32];
	const char *p = tpl;
	int n = 0;

	snprintf(num, sizeof num, "%.3f", ss);
	while (*p) {
		const char *s0, *e0, *q;
		char *o;
		size_t k = 0;

		if (*p == ' ' || *p == '\t' || *p == '\n') {
			p++;
			continue;
		}
		if (n >= max - 1)
			break;
		o = store[n];
		s0 = p;
		while (*p && *p != ' ' && *p != '\t' && *p != '\n')
			p++;
		e0 = p;
		for (q = s0; q < e0 && k < 511; ) {
			if (q + 4 <= e0 && !memcmp(q, "{SS}", 4)) {
				k += snprintf(o + k, 512 - k, "%s", num);
				q += 4;
			} else {
				o[k++] = *q++;
			}
		}
		o[k] = 0;
		argv[n++] = o;
	}
	argv[n] = NULL;
	/* 到顶时若模板还有词没切：宁可报错，也别把「半个 argv」exec 出去。
	 * 2026-11-19 就栽在这：上限 32 把 `-f s16le` 截成光秃秃的 `-f`，
	 * ffmpeg 报 Missing argument、秒退，下游读成「H.264 硬解不出帧」查了半天。 */
	if (n >= max - 1) {
		while (*p == ' ' || *p == '\t' || *p == '\n')
			p++;
		if (*p) {
			printf("SPAWN: 模板超过 %d 个词，拒绝启动（会被截断成半个 argv）\n",
			       max - 1);
			return -1;
		}
	}
	return n;
}

/* 起音频子进程（独立 ffmpeg，只往 $AUDIO_FIFO 写 PCM）。
 * 单独一个函数是为了 AVMODE 就地 seek：视频不用重开，只把这个子进程按
 * 新位置重起一条，声音才跟得上画面。
 */
static int spawn_audio_start(double ss)
{
	char *aargv[SPAWN_MAX];
	pid_t ap;
	int j;

	if (!g_atpl[0])
		return -1;
	if (spawn_argv(g_atpl, ss, aargv, SPAWN_MAX) < 1)
		return -1;
	ap = fork();
	if (ap < 0)
		return -1;
	if (ap == 0) {
		int dn;

		/* 不 setsid：留在播放器的进程组里，
		 * play.sh 停链时整组 kill 才收得掉，不会漏一个孤儿 ffmpeg。 */
		dn = open("/dev/null", O_RDWR);
		if (dn >= 0) {
			dup2(dn, STDIN_FILENO);
			dup2(dn, STDOUT_FILENO);
			if (dn > 2) close(dn);
		}
		for (j = 3; j < 256; j++)
			close(j);
		execvp(aargv[0], aargv);
		_exit(127);
	}
	g_achild = ap;
	printf("SPAWN: audio pid=%d -ss %.3f\n", (int)ap, ss);
	return 0;
}

/* 就地 seek 只重开音频这一条：先排空 fifo 里的旧片尾巴（管道 + ALSA
 * 缓冲 <0.7s），再按新位置起一条。视频那边 avdec_seek 已经跳好了。 */
static void spawn_audio_restart(double ss)
{
	if (!g_atpl[0])
		return;
	/* 两次 audio_reseek 都是必要的不动幂等重复：
	 *  · 第一次：落闸 + 清环形缓冲 + 把管道里**已经攒着**的旧 PCM 读空
	 *    + 清 ALSA 缓冲、played_ms 归零。让旧声立刻停。
	 *  · kill_child 只保证「不再写」，它死前写进 pipe 的那几 KB 还在
	 *    （闸门开着时 read_thread 不取，没人替它清）。
	 *  · 第二次：把这截尾巴读空 —— 不读空的话新 ffmpeg 按新 -ss 写的头
	 *    会接在旧尾巴后面，开闸后先播 100~300 ms 老声音再跳，
	 *    就是「快进后残留旧声」。 */
	audio_reseek();
	kill_child(&g_achild, 1);
	audio_reseek();
	spawn_audio_start(ss);
}

/* 起一个供流子进程，返回它的 stdout 管道读端（-1 = 失败） */
static int spawn_start(double ss)
{
	char *argv[SPAWN_MAX];
	int pf[2], j;
	pid_t p;

	if (spawn_argv(g_spawn_tpl, ss, argv, SPAWN_MAX) < 1) {
		printf("SPAWN: 模板为空\n");
		return -1;
	}
	if (pipe(pf) < 0)
		return -1;
	p = fork();
	if (p < 0) {
		close(pf[0]);
		close(pf[1]);
		return -1;
	}
	if (p == 0) {
		setsid();
		dup2(pf[1], STDOUT_FILENO);
		close(pf[0]);
		/* 遥控 fd 不能漏（EVIOCGRAB 被继承会让新实例 grab 全 EBUSY），
		 * DRM fd 也不该给 ffmpeg */
		for (j = 3; j < 256; j++)
			close(j);
		execvp(argv[0], argv);
		_exit(127);
	}
	close(pf[1]);
	g_child = p;
	printf("SPAWN: pid=%d -ss %.3f\n", (int)p, ss);

	/* 音频必须自己一条流。
	 * 同一个 ffmpeg 既要写视频 stdout 又要写音频 fifo，-re 下它是顺序写的：
	 * 播放器这边一卡（渲染 submit 失败、解码器攒够一批才收），视频管道满了
	 * 就堵在 write()，音频跟着一起停喂 → 内建 aout 的 ring 见底 → EPIPE。
	 * 实测就是"xrun 每秒一次、ring 水位只有十几毫秒"。音频单开一条 ffmpeg
	 * 后，画面怎么抖都跟声音无关。
	 */
	if (g_atpl[0])
		spawn_audio_start(ss);
	fflush(stdout);
	return pf[0];
}

/* 从 spawn 模板里取输入（-i 后面那个词）：ffprobe 量片长用 */
static int spawn_input(char *out, size_t n)
{
	const char *p = g_spawn_tpl;
	int want = 0;

	out[0] = 0;
	while (*p) {
		const char *s0;
		size_t k;

		while (*p == ' ' || *p == '\t' || *p == '\n')
			p++;
		if (!*p)
			break;
		s0 = p;
		while (*p && *p != ' ' && *p != '\t' && *p != '\n')
			p++;
		k = (size_t)(p - s0);
		if (want) {
			if (k >= n)
				k = n - 1;
			memcpy(out, s0, k);
			out[k] = 0;
			return out[0] != 0;
		}
		if (k == 2 && s0[0] == '-' && s0[1] == 'i')
			want = 1;
	}
	return 0;
}

/* 片长探测线程：spawn 模板里没给 DUR（裸跑 / 手动起播）时兜底。
 * 知道片长 seek 才能钳在片尾之前，不然 ▶▶ 跳过头就是"一按黑屏"。
 */
static void *dur_probe_thread(void *arg)
{
	char in[512], buf[128];
	int pf[2];
	pid_t p;
	ssize_t n;

	(void)arg;
	if (!spawn_input(in, sizeof in))
		return NULL;
	if (pipe(pf) < 0)
		return NULL;
	p = fork();
	if (p == 0) {
		dup2(pf[1], STDOUT_FILENO);
		close(pf[0]);
		close(pf[1]);
		execlp("ffprobe", "ffprobe", "-v", "error", "-show_entries",
		       "format=duration", "-of", "csv=p=0", in, (char *)0);
		_exit(127);
	}
	close(pf[1]);
	n = read(pf[0], buf, sizeof buf - 1);
	close(pf[0]);
	if (p > 0)
		waitpid(p, NULL, 0);
	if (n > 0) {
		double d;

		buf[n] = 0;
		d = atof(buf);
		if (d > 1.0) {
			g_dur_total = d;
			printf("SEEK: ffprobe 片长 %.1fs\n", d);
			fflush(stdout);
		}
	}
	return NULL;
}

/* 就地 seek：杀子进程 → 新 -ss 重开 → 码流状态归零（不读空新管道，
 * 那会把新流头部丢掉）→ 时间轴挪到目标位置。DRM/GL 不动。
 */
static int spawn_reseek(double ss)
{
	int fd;

	printf("SEEK: 就地重开供流 → %.3f s（DRM/GL 不动）\n", ss);
	fflush(stdout);
	/* 先掐声音：旧位置的尾巴（管道 + ALSA 缓冲 <0.7 s）不掐掉，
	 * 跳到新位置后会先播一截老片。 */
	audio_reseek();
	spawn_kill();
	/* 再 flush 一次：上面那次 flush 时音频子进程还活着，它趁 SIGTERM
	 * 之前还能往 fifo 里塞满一管（64 KB ≈ 170 ms 的老片）。杀完再排空，
	 * 新位置才不会以"上一段的声音"开头。 */
	audio_reseek();
	pf_close();	/* 线程还拿着旧管道，不先收掉会读到旧片尾巴 */
	if (s_fd >= 0) {
		close(s_fd);
		s_fd = -1;
	}
	fd = spawn_start(ss);
	if (fd < 0)
		return -1;
	s_fd = fd;
	pf_start(fd);	/* 新管道接上预读：下面 s_fill(1MB) 直接吃缓冲 */
	s_len = s_pos = s_au_start = 0;
	h264fix_reset();		/* 新位置可能是另一段码流/另一套 PPS */
	g_seed_dup = SEEDDUP();		/* 新会话第一帧喂两遍（见 g_seed_dup） */
	g_seed_drop = 0;			/* 上一次会话没等到出帧就重建，别串到这回 */
	rec_drain();			/* 旧会话压着的 idx 一并作废 */
	s_au_open = s_cur_vcl = s_eof = s_release = 0;
	s_au_rap = s_au_rasl = 0;
	g_stream_bytes = 0;
	g_stream_au = 0;
	s_fill(1u << 20);
	g_t_clock0 = now_s() - pctl_pause_seconds() - ss;
	g_sync_ms0 = -1;
	g_shown_n = 0;
	g_seg_ss = ss;
	g_fw_on = 0;
	g_seek_got = g_au_pub;	/* 新段第一帧就在这里 */
	g_pace_seen_t = 0;	/* 新段的音频钟还没"动过"，别拿旧时间戳算停走 */
	g_aclk_t = 0;		/* 平滑钟重新锚：旧段的位置已经没有意义 */
	g_pace_anc = 0;		/* 慢环也归零：新段重新量 */
	g_pace_anc_set = 0;
	if (g_seek_auto) {
		osd_show(2.0, "供流卡住，已就地重连");
		g_seek_auto = 0;
	} else if (g_seek_clamped)
		osd_show(2.0, "已到片尾 %ld:%02ld", (long)ss / 60, (long)ss % 60);
	else
		osd_show(2.0, "跳到 %ld:%02ld", (long)ss / 60, (long)ss % 60);
	return 0;
}

/* 目标位置收口：<0 归零；知道片长（DUR）或探到过片尾（g_end_hi）就钳住。
 * 跳到 EOF 之外 ffmpeg 立刻 EOF、一帧不出，主循环只会当"播完了"退出，
 * 屏幕上就剩黑屏/命令行——所以宁可在片尾前 1s 停下并说一句。
 */
static double seek_clamp(double t)
{
	double lim = -1.0;

	g_seek_clamped = 0;
	if (t < 0)
		t = 0;
	if (g_dur_total > 0)
		lim = g_dur_total;
	if (g_end_hi > 0 && (lim < 0 || g_end_hi < lim))
		lim = g_end_hi;
	if (lim > 0 && t > lim - 1.0) {
		t = lim - 1.0;
		if (t < 0)
			t = 0;
		g_seek_clamped = 1;
	}
	return t;
}

/* 绝对跳（-c "seekto 120"、以及 seek 0 回片头）。返回 1 = 已接管 */
static int player_seek_abs(double t)
{
	/* AVMODE 走 avdec 就地跳：这条路没有 SPAWN 模板，但播放器自己就是
	 * 解码端，avdec_seek 只换流不换屏，同样不该打回 play.sh 整链重开。 */
	if (!g_spawn_mode && !g_av_live)
		return 0;
	g_seek_base = g_seek_to >= 0 ? g_seek_to : (double)cur_pos_ms() / 1000.0;
	g_seek_to = seek_clamp(t);
	g_seek_last = g_seek_to;
	g_seek_ts = now_s();
	g_seek_pending = 1;
	PL_KICK();		/* 打断阻塞的 read/poll（库模式打引擎线程，不打宿主） */
	return 1;
}

/* 供流饿死自愈（design §1.6）。由 s_fill() 每 100ms 调一次：无字节超过
 * STARVESEC（默认 12s）就当 ffmpeg/网络已经挂死，就地重连当前位——走的是
 * 普通 seek 那条路（kill ffmpeg + 新 -ss 重开 + L2 重建会话），DRM/GL 不动，
 * 所以不闪黑也不掉 buffer。返回 1 表示已接管，s_fill 立刻返回让主循环处理。
 *
 * 只对 spawn 模式动手：纯文件/管道直供没有"重连"这回事，喊一声就够。
 * STARVESEC=0 关掉整个自愈（老行为：冻住等用户按 seek）。
 */
static int player_starve_recover(void)
{
	double limit = env_d("STARVESEC", 12.0), quiet = now_s() - t_last_byte;

	if (limit <= 0 || quiet < limit)
		return 0;
	t_last_byte = now_s();	/* 先归零，别每 100ms 喊一次 */
	if (pctl_paused())
		return 0;	/* 暂停不喂流，超时是正常的，不算饿死 */
	if (!g_spawn_mode) {
		printf("STARVE: %.1fs 无新字节（非 spawn 模式，无法重连）\n", quiet);
		fflush(stdout);
		return 0;
	}
	printf("STARVE: %.1fs 无新字节，供流疑似挂死 → 就地重连当前位\n", quiet);
	fflush(stdout);
	g_seek_auto = 1;
	if (!player_seek_abs((double)cur_pos_ms() / 1000.0)) {
		g_seek_auto = 0;
		return 0;
	}
	return 1;
}

/* 遥控器 ▶/◀ 进来：spawn 模式就地跳，返回 1 表示已接管 */
static int player_seek(int rel)
{
	double base, t;

	if (!g_spawn_mode && !g_av_live)
		return 0;
	/* 上一次 seek 还没落定时 pl_pos_ms() 还在旧位置：连按 ▶▶ 会从旧位置
	 * 起算（3400 → -600 → +1200 跳到 4688 而不是 4086）。有未完成的
	 * seek 就以它为目标基准。
	 */
	base = g_seek_to >= 0 ? g_seek_to : (double)cur_pos_ms() / 1000.0;
	t = base + rel;
	g_seek_base = base;
	g_seek_to = seek_clamp(t);
	g_seek_last = g_seek_to;
	g_seek_ts = now_s();
	g_seek_pending = 1;
	PL_KICK();		/* 打断阻塞的 read/poll（库模式打引擎线程，不打宿主） */
	return 1;
}

/* ---------- 上屏路径上报（给"上层"看） ----------
 * 脚本/自检/遥控不该去 grep 日志猜：到底是 DRM 直挂 plane，还是 GLES 导入
 * 纹理再色彩处理；HDR 是播放器 CPU 转还是 shader 转。只有播放器知道真相
 * （RENDER=auto 时选了谁、caps 决定了 tonemap 落在哪），所以由它写一份可
 * source 的状态文件，别的进程只读。先写 .tmp 再 rename，读侧永远看到完整的。
 */
static void render_dump_state(const struct render_stats *rs)
{
	const char *p = getenv("RENDERSTATE") ? getenv("RENDERSTATE")
					     : "/tmp/tvplay.render";
	char np[256], tmp[280];
	FILE *f;

	if (!rend)
		return;
	snprintf(np, sizeof(np), "%s", p);
	snprintf(tmp, sizeof(tmp), "%s.tmp", np);
	f = fopen(tmp, "w");
	if (!f)
		return;
	fprintf(f, "RENDER=%s\n", render_name(rend));
	fprintf(f, "MODE=%s\n",
		!strcmp(render_name(rend), "drm") ? "direct" : "gles");
	fprintf(f, "CAPS=%s%s\n", render_has_hdr(rend) ? "hdr" : "sdr",
		render_has_pace(rend) ? ",pace" : "");
	/* cpu = 播放器侧 tm_apply；shader = GL 片元里转；none = 没 HDR 要转 */
	fprintf(f, "TONEMAP=%s\n", g_need_tm ? "cpu" :
		(render_has_hdr(rend) ? "shader" : "none"));
	fprintf(f, "SRC=%ux%u\n", capw, caph);
	if (rs)
		fprintf(f, "SCREEN=%ux%u@%u\n", rs->dw, rs->dh, rs->refresh);
	fprintf(f, "PID=%d\n", (int)getpid());
	fclose(f);
	rename(tmp, np);
}

/* 交回 vdec 之前先把整块填成"黑"：SM1 固件对纯 skip（10~12 字节）的 P 帧
 * 只回写一部分宏块，剩下的就是上一帧残留 —— 片头几秒黑场实际显示成灰噪。
 *
 * 默认**关闭**（CAPBLACK=1 才开）。原因：这块内存是 vdec 的产出 dmabuf，
 * 下一帧解码会整帧覆盖它，CPU 这次 memset 本来就是多余的写；而 125（S905X3
 * + Mali-G31，4K 全尺寸片源）上它显示的恰恰是相反的副作用 ——
 * mida-040-4k.mp4（3840x2160 H.264）满屏 16px 灰/黑噪点，CAPBLACK=0 一跑
 * 立刻全净。填进去的 16(Y)/128(UV) 就是屏上那些暗点：CPU 脏行回写与 GPU
 * 采样/vdec 写入同一块 dma-buf 的时序对不上。1080p 不触发（写窗口短），
 * 4K 触发（一帧 12.5MB，回写追不上）。
 * CAPBLACK=1 可复现原行为（片头纯 skip 帧的灰噪），仅排错用。
 */
#ifdef HAVE_GLOUT
extern void glout_wait_sampling(void);
#endif

static int cap_black_on(void)
{
	static int on = -1;

	if (on < 0)
		on = getenv("CAPBLACK") && atoi(getenv("CAPBLACK")) != 0;
	return on;
}

static void cap_fill_black(int idx)
{
	if (!cap_black_on() || idx < 0 || idx >= NBUF_CAP_MAX ||
	    !capbuf[idx].mem[0])
		return;
	if (g_mp) {
		int p;

		for (p = 0; p < (int)g_cap_planes; p++)
			if (capbuf[idx].mem[p])
				memset(capbuf[idx].mem[p], p ? 128 : 16,
				       capbuf[idx].len[p]);
	} else {
		memset(capbuf[idx].mem[0], 16, cap_ysize);
		if (capbuf[idx].len[0] > cap_ysize)
			memset((unsigned char *)capbuf[idx].mem[0] + cap_ysize,
			       128, capbuf[idx].len[0] - cap_ysize);
	}
}

/* 帧从 Renderer 回到 vdec —— 唯一的缓冲回收点。
 * 回调跑在 render_pump 的调用线程里（就是我们自己），可以放心 ioctl。
 */
static void cap_recycle(int idx)
{
	struct vbuf vb;

	if (idx < 0 || idx >= NBUF_CAP_MAX)
		return;
	/* 只回收"还在飞"的 buffer：同一个 idx 被回调两次（同步后端就地回调 +
	 * 轮末兜底 pump、或 drop 与 shown 双报）时，第二次 QBUF 会把已经还给
	 * vdec 的 buffer 再塞一遍 —— meson vdec 对此回 EIO，接着整条流水线
	 * 以 "FAIL QBUF out" 退出，表现就是放到十几帧后画面钉住、解码器消失。 */
	if (!cap_busy[idx])
		return;
	cap_busy[idx] = 0;
	if (g_drop_owners || fd < 0)
		return;
	/* 刷黑默认关（见 cap_fill_black 注释）。开着的时候才需要先等 GPU
	 * 把这张 dmabuf 采样完 —— 否则就是 CPU 写、GPU 读同一块内存。 */
	if (cap_black_on()) {
		glout_wait_sampling();
		cap_fill_black(idx);
	}
	vb_prep(&vb, CAP_T, cap_memory, (unsigned)idx);
	if (cap_memory == V4L2_MEMORY_DMABUF) {
		/* DMABUF 的 QBUF 每次都要重报 fd 与长度：不带的话驱动回
		 * EINVAL，而这里的 EINVAL 是被当成"重复回收"忽略掉的，
		 * 于是 buffer 永远回不了队 —— 表现是放十几帧后 STALL
		 * （inflight 只增不减）→ 重建会话。多平面两块各自一份。 */
		int np = g_mp ? (int)g_cap_planes : 1;

		for (int p2 = 0; p2 < np; p2++) {
			vb_set_fd(&vb, p2, capbuf[idx].dmabuf[p2]);
			vb_set_len(&vb, p2, g_mp ? capbuf[idx].len[p2]
						 : capbuf[idx].len[0]);
		}
	}
	if (ioctl(fd, VIDIOC_QBUF, &vb.b) < 0) {
		static long rb_fail;

		if (rb_fail++ < 6)
			printf("RECYCLE FAIL idx=%d errno=%d(%s) n=%ld\n",
			       idx, errno, strerror(errno), rb_fail);
	}
}

/* ---- 延迟回收 ----
 * capbuf 从「上屏回调」立刻 QBUF 回 vdec 是整条链上最危险的一步：GL 已经把
 * 这张 dmabuf 当纹理采样，GPU 的采样指令可能还在飞（125 没有 native fence，
 * 只有 glFinish/fence fd 兜底），vdec 一拿到缓冲就往里写下一帧 —— 屏上就会
 * 闪出「一半新一半旧」的帧，解出来正是按 16 行宏块带拼出来的横纹，而且只在
 * 片头几秒（解码器带跑、缓冲轮转最快）出现，之后被配速压住就看不见了。
 * 从解码侧 dbg 落盘（OUTYUV）永远是干净的，差别就在这里。
 * HOLDREC=n：把回收延后 n 帧再交回，默认 3。8 是环上限。
 *
 * 2026-12-08 实测（1080p H.264 Main@L4.0 60fps，rebd-966.mp4）：
 *   HOLDREC=0（老的默认）→ grab2 干净，grab4/5/6 满屏 16 行宏块带花块，
 *                          且逐张加重（坏帧一进参考链就一路传染）；
 *   HOLDREC=3            → grab3..grab6 全干净；
 *   同一段解码输出 dump 出来与软解逐帧一致 → 坏的不是解码，是上屏。
 * 6 会因 capbuf 压太多（20 张里压 6 张）偶发跑不满，3 是够用且稳的最小值。
 * 这就是「GL 还在采样、vdec 已覆写」那个竞态，延迟回收是唯一解。
 *
 * 2026-12-08 追加（125，4K H.264 3840x2160 11Mbps，mida-040-4k.mp4）：
 *   HOLDREC=8 **不能**用于 4K：压 8 张后 capbusy 卡在 9/20、画面彻底冻结
 *   （解码 au 一直涨、屏幕帧间 diff=0），比 3 更糟。保持 3。 */
static int rec_q[8];

/* 自动档：回收延迟要跟着「GL 采样一张 dmabuf 要多久」走，那是像素数的
 * 线性函数。1080p 3 帧压得住，4K 压不住 —— 2026-12-08 实测
 * mida-040-4k.mp4（3840x2160 H.264，屏 2560x1440 GL 放大），同一片子抓帧
 * 统计「亮块里出现死黑点」的 8x8 块占比：
 *     HOLDREC=0 / CAPBUF=20   → 峰值 8.44%，满屏雪花状黑点
 *     HOLDREC=3 / CAPBUF=20   → 1.5%~3%，用户报的「花屏」
 *     HOLDREC=6 / CAPBUF=24   → 峰值 0.23%（桌面底噪 0%）
 * 黑点逐帧位置不重叠、不是整 16x16 块 → 不是「缓冲没写完」，正是本注释开头
 * 那个竞态：GL 采样没完，vdec 已把下一帧写进同一张 dmabuf。
 * 8 仍不可取（环上限 8，且要吃掉近半池子），6 是 4K 的最小够用值。
 */
static int HOLDREC(void)
{
	static int env = -2;
	int v, mx = (int)(sizeof(rec_q) / sizeof(rec_q[0]));

	if (env == -2)
		env = getenv("HOLDREC") ? atoi(getenv("HOLDREC")) : -1;
	if (env >= 0)
		v = env;
	else
		v = (unsigned long)g_w * g_h > 2048UL * 1200 ? 6 : 3;
	if (v < 0) v = 0;
	if (v > mx) v = mx;
	return v;
}

static void cap_recycle_late(int idx)
{
	int n = HOLDREC();

	if (n <= 0) {
		cap_recycle(idx);
		return;
	}
	if (rec_n >= n) {		/* 已压了 n 帧：最老的那个现在才真回收 */
		int out = rec_q[0];

		memmove(rec_q, rec_q + 1, sizeof(rec_q[0]) * (size_t)(rec_n - 1));
		rec_n--;
		cap_recycle(out);
	}
	rec_q[rec_n++] = idx;
}

static void on_frame_done(void *ctx, void *owner, double pts, uint32_t latch,
			  int status)
{
	(void)ctx; (void)latch;
	cap_recycle_late((int)((struct capbuf *)owner - capbuf));
	if (status == RENDER_DROPPED && g_verbose)
		printf("RENDER: drop pts=%.3f\n", pts);
	/* 声画真值探针（SYNC=1）：只认"已上屏"的回调，配速/帧号/音频位置三笔
	 * 账都在这一行里对。err = 音频走过的时间 - 画面该走到的时间；正数 =
	 * 声音跑到画面前头（听感"声音快"），负数 = 画面超前（"声音拖"）。
	 * 起播那一刻两者都该是 0：闸门保证首帧上屏时音频内容还在 0 秒。
	 */
	if (status == RENDER_SHOWN) {
		long n = ++g_shown_n;
		long raw = aout_played_ms();
		/* 眼睛看到第几秒 = 这一帧自己的内容位置，不是"第 n 个上屏帧"。
		 * 只要丢过帧，上屏帧数就比内容位置少，用帧数算等于把丢掉的那截
		 * 当成"画面本来就该在那儿"——慢环于是以为声音超前、拉长等待，
		 * 下一帧更晚、再丢、位置更小，正反馈到 anc=-1.1s、丢 77% 帧。
		 * capbuf.cpos 在提交时写死，回调里读到的就是屏幕上这张的画面位置。 */
		double vpo = ((struct capbuf *)owner)->cpos;
		long e = raw - (long)(vpo * 1000.0);

		/* 慢环：每真上屏一帧量一次 e = 听到的位置 - 画面该在的位置，
		 * 死区 40 ms（裸值抖动就有 ±20 ms，别去追它），超了就按 5%
		 * 往回调 g_pace_anc —— e>0 声音超前，画面得赶（anc 减小），
		 * e<0 画面超前，画面得等（anc 增大）。绝对位置配速本身对
		 * 相位没有记忆，起播那一笔偏差只能靠这个外环收掉。 */
		if (raw >= 0 && (e > 40 || e < -40)) {
			double d = -(double)e / 1000.0 * 0.05;

			if (d > 0.004) d = 0.004;
			if (d < -0.004) d = -0.004;
			g_pace_anc += d;
			if (g_pace_anc > 1.5) g_pace_anc = 1.5;
			if (g_pace_anc < -1.5) g_pace_anc = -1.5;
		}

		if (getenv("SYNC") && n % 24 == 0) {
			/* 绝对值，不相对首帧：音频 played 从"内容 0 秒"起数，
			 * 画面位置 = 这一帧的内容位置（同 e，别再用帧号——丢帧后
			 * 帧号欠账，会把 skew 报大几百毫秒）。两者相减就是此刻
			 * 耳朵听到的位置和眼睛看到的位置差多少——起播错位也算在内。
			 */
			long au = raw;
			long vp = (long)(vpo * 1000.0);

			printf("AVSYNC2 shown=%ld sub=%d q=%ld err=%+ldms "
			       "音频=%.2fs 画面=%.2fs anc=%+.3f aclk=%.3f\n",
			       n, g_au_pub, (long)g_au_pub - n, au - vp,
			       au / 1000.0, vp / 1000.0, g_pace_anc, g_aclk);
			fflush(stdout);
		}
	}
}

/* OUTPUT 格式：一个 AU 一个 buffer。初次启动和 seek 重建会话共用。 */
static int out_fmt_setup(unsigned w, unsigned h)
{
	struct v4l2_format f = {0};
	size_t max = getenv("MAXAU") ? atol(getenv("MAXAU")) : (6u << 20);

	f.type = OUT_T;
	/* cedrus(stateless) 的 OUTPUT 队列只注册 *_SLICE 变体
	 * （cedrus_video.c: H264_SLICE/HEVC_SLICE/MPEG2_SLICE/VP8_FRAME）。
	 * 填非 slice 的 H264/HEVC 会 S_FMT EINVAL → 会话开不了、直接黑屏。
	 * 2026-11-24 曼达洛人 S02E03 就栽在这。meson 的 OUTPUT 也认 slice
	 * 变体（同一套 V4L2 码流缓冲），只是换成 pix_mp + 1 个平面。
	 */
	if (g_mp) {
		/* meson 是 stateful：OUTPUT 只注册整帧 'H264'/'HEVC'
		 * （v4l2-ctl --list-formats-out 实测就这五个），没有 *_SLICE
		 * 变体——那是 stateless（cedrus）才有的。
		 */
		f.fmt.pix_mp.pixelformat = g_h264 ? V4L2_PIX_FMT_H264
						  : V4L2_PIX_FMT_HEVC;
		f.fmt.pix_mp.width = w;
		f.fmt.pix_mp.height = h;
		f.fmt.pix_mp.field = V4L2_FIELD_NONE;
		f.fmt.pix_mp.num_planes = 1;
		f.fmt.pix_mp.plane_fmt[0].sizeimage = (max + 8191) & ~4095UL;
		f.fmt.pix_mp.plane_fmt[0].bytesperline = 0;
	} else {
		f.fmt.pix.pixelformat = g_h264 ? V4L2_PIX_FMT_H264_SLICE
					       : V4L2_PIX_FMT_HEVC_SLICE;
		f.fmt.pix.width = w;
		f.fmt.pix.height = h;
		f.fmt.pix.field = V4L2_FIELD_NONE;
		f.fmt.pix.sizeimage = (max + 8191) & ~4095UL;
	}
	if (xioctl(fd, VIDIOC_S_FMT, &f) < 0) {
		printf("S_FMT OUT 失败: %s\n", strerror(errno));
		return -errno;
	}
	if (g_mp)
		printf("S_FMT OUT : %ux%u sizeimage=%u planes=%u (max AU %zu)\n",
		       f.fmt.pix_mp.width, f.fmt.pix_mp.height,
		       f.fmt.pix_mp.plane_fmt[0].sizeimage,
		       f.fmt.pix_mp.num_planes, max);
	else
		printf("S_FMT OUT : %ux%u sizeimage=%u (max AU %zu)\n",
		       f.fmt.pix.width, f.fmt.pix.height,
		       f.fmt.pix.sizeimage, max);
	return 0;
}

/* ================= 解码器会话生命周期 =================
 *
 * 一个会话 = /dev/video0 的 fd + 它的 OUTPUT/CAPTURE 队列、映射、导出的
 * dmabuf、事件订阅、流的开关状态。**只有下面两个函数动这些资源**，
 * main/事件回调里再不许出现 stop_stream + close(fd) + REQBUFS 的自由组合
 * （旧代码在 seek、SOURCE_CHANGE、退出三处各抄了一遍，谁漏一步就漏 fd、
 * 漏 render_flush、或者把旧 owner QBUF 回新 fd）。
 *
 * 不变式：
 *  1) fd >= 0 ⟺ 会话活着。任何失败路径都必须回到 fd = -1，
 *     绝不留半初始化会话——带半套资源继续跑正是"自激重建"的源头。
 *  2) 各步骤（S_FMT / REQBUFS / QBUF / STREAMON）返回 0 / -errno，
 *     不许 die()，由 vdec_open 决定重试还是交还失败。
 *  3) g_sess 是**提交计数**，不是尝试计数：只有 vdec_tx_commit() 才递增
 *     （§3.2.3）。失败的尝试不占代数，否则日志里"重建 4 次"对不上账。
 *     关闭时先作废 Renderer 手里的旧帧，再放队列、关 dmabuf、最后 close(fd)。
 *  4) hard_reset 失败是硬错误：返回 -1，不许当没发生继续开流。
 */
static int g_sess;		/* 已提交的会话代数：只增不减，commit 时才 ++ */
static int g_tx_attempt;	/* 事务里的 open 尝试数（含失败），和 g_sess
				 * 一起构成"成功率 = g_sess 增量 / attempts" */

/* 把 Renderer 手里属于旧缓冲的帧全部作废：清队会逐帧回调 ABORTED，
 * 那些 owner 属于旧会话/旧 dmabuf，一律不许再 QBUF（g_drop_owners）。
 */
static void retire_capture_frames(void)
{
	if (rend) {
		g_drop_owners = 1;
		render_flush(rend);
		g_drop_owners = 0;
	}
	memset(cap_busy, 0, sizeof(cap_busy));
}

/* 一次完整开流：open + S_FMT×2 + 队列 + 订阅 + STREAMON。
 * 成功 0、会话可用；失败 -errno，且 fd 已回到 -1，可以直接重试。
 */
static int vdec_open(unsigned w, unsigned h)
{
	const char *dev = g_devpath;	/* vdev_pick() 按实际驱动能力选的节点 */
	struct v4l2_event_subscription sub = { .type = V4L2_EVENT_SOURCE_CHANGE };
	struct v4l2_control ctl = { .id = V4L2_CID_MIN_BUFFERS_FOR_CAPTURE };
	int r;

	if (fd >= 0)		/* 不变式 1：一个进程一个会话 */
		vdec_close(0);

	/* 换片 = 分辨率/码流身份变了：上一片的内容信号（峰值、色域、传递函数）
	 * 必须先清掉，否则这一片没写 VUI/SEI 时会继续按上一片的峰值压缩。
	 * 同一片内部的 seek 不清：seek 目标 GOP 未必带 SEI，保留原峰值更接近真相。 */
	if (g_w && g_h && (w != g_w || h != g_h) &&
	    (g_cm.max_cll > 0.0f || g_cm.mastering_max_luminance > 0.0f ||
	     g_cm.transfer)) {
		printf("CSIG: 换片 %ux%u→%ux%u，清空上一片的内容信息\n", g_w, g_h, w, h);
		cm_reset();
	}
	g_w = w;
	g_h = h;
	fd = open(dev, O_RDWR | O_NONBLOCK);
	if (fd < 0) {
		r = -errno;
		printf("VDEC: open %s 失败: %s\n", dev, strerror(errno));
		return r;
	}
	/* 注意：这里**不**递增 g_sess —— 拿到 fd 不等于会话成立（§3.2.3）。
	 * 号在 vdec_tx_commit() 里才给，失败的事务连号都占不到。
	 * 平面模式必须在任何 S_FMT/REQBUFS 之前问清：S_FMT 用什么结构体
	 * （pix 还是 pix_mp）、QBUF 的 length 填什么，全看这一位。
	 */
	probe_planes();
	r = out_fmt_setup(w, h);
	if (!r) r = s_fmt_cap(w, h);
	if (!r) r = cap_setup(w, h);
	if (!r) r = out_setup();
	/* SOURCE_CHANGE 只是"分辨率变了主动叫我"的加速通道，不是开流前提：
	 * cedrus 的 subscribe_event 是 v4l2_ctrl_subscribe_event，只认 control
	 * 类事件，订阅 SOURCE_CHANGE 必回 EINVAL。真分辨率由 ffprobe 的 w/h 打底、
	 * 由驱动 G_FMT 回填，没有这个事件也照样起得来。失败只告警，绝不 ABORT。 */
	if (!r && xioctl(fd, VIDIOC_SUBSCRIBE_EVENT, &sub) < 0)
		printf("SUBSCRIBE_EVENT 不支持(%s)，按无事件模式继续\n",
		       strerror(errno));
	if (!r) r = start_stream();
	if (r) {
		printf("VDEC: 开流失败 (%s)，回落关闭会话\n", strerror(-r));
		vdec_close(0);
		return r;
	}
	capw = g_w;
	caph = g_h;
	if (!xioctl(fd, VIDIOC_G_CTRL, &ctl))
		printf("min_buffers_for_capture(DPB)=%d\n", ctl.value);
	printf("VDEC: 会话打开成功 %ux%u（cap=%u out=%u）\n",
	       capw, caph, cap_count, n_out);
	/* 新会话的第一个 AU 固件解成垃圾（见 g_seed_dup），这里置位，
	 * 由送码流那段把它喂两遍。首次开、seek、重建会话都走这里。 */
	g_seed_dup = SEEDDUP();
	g_seed_drop = 0;
	return 0;
}

/* 关会话，幂等：任何阶段都能调，重复调用是空操作。
 * hard_reset=1 时在 close 之后做整块掉电复位（驱动 cur_sess 已空才接受）。
 * 返回 0 成功，-1 表示硬复位没做成（硬件可能还挂着）。
 */
static int vdec_close(int hard_reset)
{
	int r = 0;

	if (fd < 0)
		return 0;

	stop_stream();
	/* STREAMOFF 之后固件那边的 abort 是在 workqueue 里异步走的，还在拿
	 * 着这组 capture buffer 的地址。这时候立刻拆队列 → dma_free_coherent
	 * 在"buffer 仍被 VPU 引用"的状态下跑，驱动那条释放路径就整组放弃：
	 * 一整个 4K 会话（20 张 × 12.3 MB ≈ 250 MB）挂在 vmallocinfo 里，
	 * 进程退出也不还。实测连做三次 seek 就把它漏光，之后 REQBUFS 一律
	 * ENOMEM（哪怕 CmaFree 还有 650 MB）——屏幕黑掉，就是"快进卡死"。
	 * 这里在拆队列**之前**留一段静止期，让 abort 打完再放内存。
	 * VDEQUIESCE 单位 ms，0 = 老行为。
	 */
	{
		const char *e = getenv("VDEQUIESCE");
		int ms = e ? atoi(e) : 150;

		if (ms > 0)
			usleep((useconds_t)ms * 1000);
	}
	/* 顺序要紧：先让 Renderer 交回/丢弃旧帧，再关它们引用的 dmabuf，
	 * 最后才拆队列。反过来会把还在用的 dmabuf fd 关在纹理下面。
	 */
	retire_capture_frames();
	close_cap_dmabufs();
	cap_release();
	out_release();		/* fd 关掉后这些映射就没人会用了，就地撤 */
	close(fd);
	fd = -1;		/* 不变式 1 */

	/* 驱动是异步收尾的：close 后它才在 workqueue 里打完
	 * "Aborting decoding session!"。紧接着 open 会把新会话开在
	 * 还没收干净的旧状态上（实测 seek 偶发连试两次不出帧），
	 * 所以留一个落定期。复位流程本身就在等，不必再等一遍。
	 */
	if (hard_reset) {
		if (vdec_hard_reset() < 0)
			r = -1;
	} else {
		/* 原来只等 80 ms。4K 会话一次要 20 张 capture buffer（约
		 * 185 MB CMA），close 之后驱动是在 workqueue 里异步打
		 * "Aborting decoding session!" 并把整组队列的 CMA 还回去；
		 * 80 ms 常常不够，seek 紧跟着 open 会开在还没收尾的旧状态上，
		 * 旧会话那组 buffer 就再也没人还 —— 连 seek 几次 CMA 见底，
		 * 桌面连 scanout 都分配不出来（实测 741 MB 悬着）。
		 * VDECSETTLE 单位 ms，留着做 A/B（0 = 老行为）。
		 */
		{
			const char *e = getenv("VDECSETTLE");
			int ms = e ? atoi(e) : 250;

			if (ms < 0)
				ms = 0;
			usleep((useconds_t)ms * 1000);
		}
	}
	printf("VDEC: 会话 #%d 已关闭%s\n", g_sess, hard_reset ? "（硬复位）" : "");
	return r;
}

/* 同一个会话内换分辨率（SOURCE_CHANGE）：队列整组重建。
 * 失败就把会话置回不可用状态（fd=-1），让调用方走整会话重建。
 */
static int vdec_resize(unsigned w, unsigned h)
{
	int r;

	if (fd < 0)
		return -EINVAL;
	stop_stream();
	retire_capture_frames();
	close_cap_dmabufs();
	cap_release();
	g_w = w;
	g_h = h;
	r = s_fmt_cap(w, h);
	if (!r) r = cap_setup(w, h);
	if (!r) r = out_setup();
	if (!r) r = start_stream();
	if (r) {
		printf("RESIZE: %ux%u 失败 (%s)，会话作废\n", w, h, strerror(-r));
		stop_stream();
		close_cap_dmabufs();
		cap_release();
		close(fd);
		fd = -1;
		return r;
	}
	capw = g_w;
	caph = g_h;
	printf("RESIZE: %ux%u 会话 #%d 已重建\n", capw, caph, g_sess);
	return 0;
}

/* ---- 不拆会话的地点换流（seek 快路）----
 *
 * 与 vdec_close/vdec_open 的唯一区别：**不 close(fd)、不 REQBUFS(0)**。
 * 漏 CMA 的路径只有一条（见 vdec_close 顶上那段）：STREAMOFF 之后固件在
 * workqueue 里异步 abort，仍持有整组 capture buffer 的地址，这时候去
 * REQBUFS(0)/close 会让 dma_free_coherent 在"buffer 仍被引用"的状态下跑，
 * 驱动那条释放路径整组放弃 —— 一次 4K seek 漏约 250 MB，连做几次就 ENOMEM。
 * 这里一张 buffer 都不释放：只 STREAMOFF → 整组重排 → STREAMON，
 * 内存原地不动，固件按新码流从头再解一遍（SPS+IDR 由 spawn_reseek 后的
 * 新管道送进来）。
 *
 * 返回 0=已在新位置接着解；-1=做不到（没会话/分辨率变了/队列回不来），
 * 调用方回落 tx_run() 走整会话重建。INPLACE=0 强制走老路，留着做 A/B。
 */
static int vdec_reseek_inplace(unsigned w, unsigned h)
{
	int i, r;

	if (getenv("INPLACE") && atoi(getenv("INPLACE")) == 0)
		return -1;
	if (fd < 0 || !cap_count || n_out <= 0) {
		printf("SEEK-INPLACE: 没有可用会话（fd=%d cap=%u out=%d），走整重建\n",
		       fd, cap_count, n_out);
		return -1;
	}
	/* 分辨率变了就得 S_FMT + 换整套 capture buffer，那是 vdec_resize 的活 */
	if (capw && caph && (w != capw || h != caph)) {
		printf("SEEK-INPLACE: %ux%u→%ux%u 分辨率变了，走整重建\n",
		       capw, caph, w, h);
		return -1;
	}

	/* 1) Renderer 手里属于旧码流的帧全部作废：不 munmap、不 close dmabuf */
	retire_capture_frames();
	/* 2) 停两条队列。STREAMOFF 把在飞的 buffer 全退回用户态，驱动侧
	 *    cur_sess 也回到未启动，但**一个字节都没释放**。 */
	stop_stream();
	/* 3) 等固件把 abort 走完（语义同 VDEQUIESCE）：它还在 workqueue 里
	 *    引用这组地址。我们什么都不释放，所以这里只是别在新流刚开时
	 *    跟它抢同一组 buffer。 */
	{
		int ms = env_i("VDEQUIESCE", 150);

		if (ms > 0)
			usleep((useconds_t)ms * 1000);
	}
	/* 4) capture 整组重排（DMABUF 每次都要重报 fd 与长度，见 cap_recycle） */
	for (i = 0; i < (int)cap_count; i++) {
		struct vbuf vb;
		int p, np = g_mp ? (int)g_cap_planes : 1;

		cap_busy[i] = 0;
		vb_prep(&vb, CAP_T, cap_memory, (unsigned)i);
		if (cap_memory == V4L2_MEMORY_DMABUF)
			for (p = 0; p < np; p++) {
				vb_set_fd(&vb, p, capbuf[i].dmabuf[p]);
				vb_set_len(&vb, p, g_mp ? capbuf[i].len[p]
							: capbuf[i].len[0]);
			}
		if (xioctl(fd, VIDIOC_QBUF, &vb.b) < 0) {
			printf("SEEK-INPLACE: QBUF cap[%d] 失败: %s，走整重建\n",
			       i, strerror(errno));
			return -1;
		}
	}
	/* 5) output 空闲表重建：STREAMOFF 已把在飞的码流 buffer 全退回来 */
	out_nfree = 0;
	for (i = 0; i < (int)n_out; i++)
		out_free[out_nfree++] = i;
	/* 6) 只开码流侧；CAPTURE 由主循环在第一批 AU 之后开（同 start_stream） */
	r = start_stream();
	if (r) {
		printf("SEEK-INPLACE: STREAMON 失败 (%s)，走整重建\n", strerror(-r));
		return -1;
	}
	/* 7) 门控/计数器归位：等价 tx_commit，只是不占事务代数。
	 *    g_sess 仍然是"提交计数"，只有整会话重建才 ++，这样
	 *    "成功率 = g_sess 增量 / g_tx_attempt" 的口径不被这条快路污染。
	 */
	rap_enter(RAP_WAIT, "seek-inplace");
	g_rap_degraded = 0;
	g_rap_rasl_over = 0;
	g_reinit = 0;
	g_req_lvl = 0;
	g_req_why = 0;
	{
		static unsigned ninp;

		printf("SEEK-INPLACE: 会话 #%d 内换流 v%u（%ux%u，cap=%u out=%u，"
		       "未 close/未 REQBUFS）\n",
		       g_sess, ++ninp, capw, caph, cap_count, n_out);
	}
	fflush(stdout);
	return 0;
}

/* ================= 重建事务（§3.2）=================
 *
 * 补偿式事务，不是两阶段提交：驱动 cur_sess 是全局单例（§1.10），开不了
 * 影子会话，所以"原子性"不表现为回到旧状态，而表现为
 *
 *   对外只承认两种状态：VS_RUN(sess=N) / VS_DOWN(fd<0)；
 *   中间态（fd 在、队列半套、dmabuf 半套、owner 悬空）不许被外人看到。
 *
 * 三段：PREPARE（只读定档定预算）→ BODY（破坏性、可重试、全返回 -errno）
 * → COMMIT（唯一写屏障：g_sess++ 与门控归位）／ABORT（无条件补偿到空态）。
 * 旧代码把 s_len/s_pos/...清零放在 close/open 成功之前、g_sess++ 放在
 * open 一进门，于是"失败的重建"也改了可见状态——这里两处都收进事务。
 */

static const char *tx_why_name(int why)
{
	static const char *nm[] = { "newstream", "seek", "abort", "stall",
				    "srcchange", "rap", "selftest" };

	return (why >= 0 && why < (int)(sizeof(nm) / sizeof(nm[0])))
		       ? nm[why] : "?";
}

/* BODY 1：管道残留读空 + 码流扫描状态归零。
 * 必须在 close/open 之前做完，但本身不改变"会话可见状态"——它是码流侧的
 * 准备，重复做无副作用。EAGAIN 是终点，不算失败。
 */
static void tx_flush_pipe(void)
{
	/* 预读线程正拿着 s_fd 在读，它和这里的排空会抢字节（谁先读到算谁的），
	 * 所以先收线程、缓冲里那些字节一并作废，排空完再按同一个 fd 重启。
	 */
	int pfd = s_fd;

	pf_close();
	if (s_fd >= 0) {
		int fl = fcntl(s_fd, F_GETFL);

		if (fl >= 0) {
			fcntl(s_fd, F_SETFL, fl | O_NONBLOCK);
			for (;;) {
				unsigned char tmp[65536];

				if (read(s_fd, tmp, sizeof tmp) <= 0)
					break;
			}
			fcntl(s_fd, F_SETFL, fl & ~O_NONBLOCK);
		}
	}
	s_len = 0;
	s_pos = 0;
	s_au_start = 0;
	s_au_open = 0;
	s_cur_vcl = 0;
	s_eof = 0;
	s_release = 0;
	s_au_rap = 0;
	s_au_rasl = 0;
	pf_start(pfd);
}

/* 失败注入（§3.2.6）：REBUILD_FAIL=STEP:ERRNO，STEP∈{S_FMT,REQBUFS,
 * STREAMON,hard_reset}。没有注入就没有事务——四条分支必须能被主动踩到，
 * 否则"回滚清单"只是注释。REBUILD_FAILN 限注入次数（默认 0=一直失败）。
 */
static const char *tx_step = "open";

static int tx_inject(const char *step)
{
	static const char *e;
	static int used;
	const char *c;
	char buf[64];
	size_t n;

	if (!e)
		e = getenv("REBUILD_FAIL");
	if (!e || !*e)
		return 0;
	if (env_i("REBUILD_FAILN", 0) > 0 && used >= env_i("REBUILD_FAILN", 0))
		return 0;
	c = strchr(e, ':');
	n = c ? (size_t)(c - e) : strlen(e);
	if (n >= sizeof(buf))
		n = sizeof(buf) - 1;
	memcpy(buf, e, n);
	buf[n] = 0;
	if (strcmp(buf, step))
		return 0;
	used++;
	tx_step = step;
	if (!c || !c[1])
		return -EIO;
	/* 只认四个常用 errno，别把注入做成通用 errno 解析器 */
	if (!strcmp(c + 1, "EBUSY"))   return -EBUSY;
	if (!strcmp(c + 1, "EAGAIN"))  return -EAGAIN;
	if (!strcmp(c + 1, "ENOMEM"))  return -ENOMEM;
	if (!strcmp(c + 1, "EINVAL"))  return -EINVAL;
	if (!strcmp(c + 1, "EPERM"))   return -EPERM;
	if (!strcmp(c + 1, "ENODEV"))  return -ENODEV;
	return -EIO;
}

/* errno 分类（§3.2.3 的表）。次数预算之外最省事的一步：同一个 EBUSY 值得
 * 再等 200ms，同一个 EINVAL 再等一万次也不会变。
 */
enum tx_action { TXA_RETRY, TXA_ABORT };

static enum tx_action tx_classify(int e, int *nohard)
{
	*nohard = 0;
	switch (e) {
	case EBUSY:
	case EAGAIN:
		return TXA_RETRY;	/* 驱动 workqueue 还没收完 */
	case ENOMEM:
	case ENOSPC:
		*nohard = 1;		/* CMA 碎片：复位只会更糟（§2.5） */
		return TXA_RETRY;
	case ENOENT:
	case EACCES:
	case EINVAL:
	case ENODEV:
	case ENXIO:
		return TXA_ABORT;	/* 重试只是把黑屏时间拉长 */
	default:
		return TXA_RETRY;
	}
}

/* ABORT 之后的不变式断言（§3.2.4）。靠人眼看不出来，所以让它自己喊。 */
static int tx_assert_clean(void)
{
	unsigned i;
	int bad = 0, p;

	if (fd >= 0) {
		printf("TX-ASSERT: fd=%d 还开着\n", fd);
		bad = 1;
	}
	if (cap_count) {
		printf("TX-ASSERT: cap_count=%u 没还回去\n", cap_count);
		bad = 1;
	}
	if (n_out || out_nfree) {
		printf("TX-ASSERT: n_out=%d out_nfree=%d 没撤掉\n", n_out, out_nfree);
		bad = 1;
	}
	if (g_drop_owners) {
		printf("TX-ASSERT: g_drop_owners 没复位\n");
		bad = 1;
	}
	for (i = 0; i < NBUF_CAP_MAX; i++) {
		for (p = 0; p < 2; p++)
			if (capbuf[i].dmabuf[p] >= 0) {
				printf("TX-ASSERT: cap[%u/%d] dmabuf fd=%d 泄漏\n",
				       i, p, capbuf[i].dmabuf[p]);
				bad = 1;
			}
		if (capbuf[i].mem[0] || capbuf[i].mem[1]) {
			printf("TX-ASSERT: cap[%u] mmap 未撤\n", i);
			bad = 1;
		}
	}
	printf("TX-ASSERT: %s（不变式 fd<0 cap=0 out=0 owners=0）\n",
	       bad ? "FAILED" : "OK");
	return bad;
}

/* PREPARE：定档、记快照、定预算、打 BEGIN。只读，不碰任何 fd。 */
static void tx_begin(enum vev why, int level)
{
	static unsigned next_id;
	double budget = env_d("REBUILDMS", 3000) / 1000.0;

	memset(&g_tx, 0, sizeof(g_tx));
	g_tx.id = ++next_id;
	g_tx.why = why;
	g_tx.level = level;
	g_tx.hard = (level >= LVL_L3);
	g_tx.sess_before = g_sess;
	g_tx.t0 = now_s();
	/* L3 单次硬复位实测 150×20ms=3s，所以预算按 3 倍给 */
	g_tx.deadline = g_tx.t0 + budget * (g_tx.hard ? 3.0 : 1.0);
	g_tx.phase = TX_PREPARE;
	printf("TX#%u BEGIN why=%s level=L%d sess=%u budget=%.0fms\n",
	       g_tx.id, tx_why_name(why), level, g_tx.sess_before,
	       (g_tx.deadline - g_tx.t0) * 1000.0);
	fflush(stdout);
}

/* 暂停（pkill -STOP）会把进程冻在 BODY 中间，而 CLOCK_MONOTONIC 照走：
 * deadline 会在冻住时过期，resume 后第一轮就误判"重试超预算"去 L4。
 * 修法与 STALL 同源：整体平移（不重置，保持已花的预算）。 */
static void tx_shift_pause(double wall, double expect)
{
	double d = wall - expect;

	if (d > 4.0) {
		g_tx.t0 += d;
		g_tx.deadline += d;
		printf("TX#%u: 进程被冻住 %.1fs，预算整体平移（已花的不退）\n",
		       g_tx.id, d);
	}
}

static void tx_sleep(double sec)
{
	double a = now_s();

	usleep((useconds_t)(sec * 1e6));
	tx_shift_pause(now_s() - a, sec);
}

/* COMMIT：唯一的写屏障。只有 vdec_open()==0 才走到这里。 */
static void tx_commit(const char *cause)
{
	double ms = (now_s() - g_tx.t0) * 1000.0;

	g_tx.phase = TX_COMMIT;
	g_sess++;		/* 提交计数：全程序唯一的递增点 */
	rap_enter(RAP_WAIT, cause);
	g_rap_degraded = 0;
	g_rap_rasl_over = 0;
	printf("TX#%u COMMIT why=%s sess=%u→%u %.0fms tries=%d\n",
	       g_tx.id, tx_why_name(g_tx.why), g_tx.sess_before, g_sess,
	       ms, g_tx.tries);
	fflush(stdout);
	g_tx.phase = TX_IDLE;
}

/* BODY + COMMIT/ABORT 全流程。
 * flush=1：新码流（seek/重建）要先把管道残留读空；
 * flush=0：进程启动，s_buf 里已经预读了 SPS，一滴都不能丢。
 * 返回 0=已提交，-1=ABORT 且已回到干净空态（可以再来一次），-2=放弃(L4)。
 */
static int tx_run(int flush)
{
	int r, e = 0, nohard = 0;
	enum vev why_again = (enum vev)g_req_why;

	if (flush)
		tx_flush_pipe();

	tx_begin((enum vev)g_req_why, g_req_lvl ? g_req_lvl : LVL_L2);

	for (;;) {
		int hinj = 0;

		g_tx.phase = TX_BODY;
		tx_step = "hard_reset";
		if (g_tx.hard)
			hinj = tx_inject("hard_reset");	/* REBUILD_FAIL=hard_reset:EPERM */
		tx_step = "close";
		/* BODY 3：关。幂等；硬复位失败是硬错误，不许当没发生继续开流。 */
		if (vdec_close(g_tx.hard && !hinj) < 0)
			printf("TX#%u: 硬复位失败（step=hard_reset），会话已关，仍尝试重开\n",
			       g_tx.id);
		g_tx.hard = 0;		/* 复位的是硬件不是会话：只做一次 */
		if (hinj) {
			e = -hinj;
			tx_step = "hard_reset";
			printf("TX#%u: 硬复位失败（%s）→ L3 硬错误，直接 ABORT\n",
			       g_tx.id, strerror(e));
			goto abort;
		}

		/* 事务期间又来请求（seek 落在 BODY 里）：只升级档位，不打断，
		 * 也不排队（排队 = 先做一次无用功再毁一次）。
		 */
		if (g_reinit) {
			int nl = g_req_lvl;

			g_reinit = 0;
			g_req_lvl = 0;
			g_req_why = 0;
			if (nl > g_tx.level) {
				printf("TX#%u: 期间收到新请求（L%d）→ 档位升级，继续本次事务\n",
				       g_tx.id, nl);
				g_tx.level = nl;
				g_tx.hard = (nl >= LVL_L3);
			}
		}

		/* BODY 5：开（注入先于真开：STEP 就是"假设它在这一步失败"，
		 * 不必把注入点塞进 vdec_open 的每一行）。
		 */
		tx_step = "S_FMT";
		r = tx_inject("S_FMT");
		if (!r) {
			tx_step = "REQBUFS";
			r = tx_inject("REQBUFS");
		}
		if (!r) {
			tx_step = "STREAMON";
			r = tx_inject("STREAMON");
		}
		if (!r) {
			tx_step = "open";
			r = vdec_open(g_w, g_h);
		}
		g_tx.tries++;
		g_tx_attempt++;
		if (!r)
			break;			/* → COMMIT */

		e = -r;
		/* SIGUSR1 打在事务中间：不算失败，也不吃预算（seek 是正常操作） */
		if (e == EINTR) {
			printf("TX#%u: EINTR（信号打断），不消耗预算，重试\n", g_tx.id);
			continue;
		}
		if (tx_classify(e, &nohard) == TXA_ABORT) {
			printf("TX#%u: step=%s errno=%s 是硬错误，立即 ABORT\n",
			       g_tx.id, tx_step, strerror(e));
			goto abort;
		}
		if (nohard && g_tx.level >= LVL_L3) {
			/* CMA 碎片：降回 L2，别再往上加复位（§2.5 的教训） */
			printf("TX#%u: %s（CMA 类），本次不再硬复位\n",
			       g_tx.id, strerror(e));
			g_tx.level = LVL_L2;
			g_tx.hard = 0;
		}
		if (now_s() >= g_tx.deadline) {
			printf("TX#%u: 预算耗尽（try %d，最后 errno=%s）\n",
			       g_tx.id, g_tx.tries, strerror(e));
			goto abort;
		}
		printf("TX#%u: try %d 失败（step=%s errno=%s），200ms 后重试（剩 %.0fms）\n",
		       g_tx.id, g_tx.tries, tx_step, strerror(e),
		       (g_tx.deadline - now_s()) * 1000.0);
		tx_sleep(0.2);
	}

	tx_commit(flush ? "reinit" : "start");
	return 0;

abort:
	g_tx.phase = TX_ABORT;
	printf("TX#%u ABORT step=%s errno=%s(%d) tries=%d %.0fms\n",
	       g_tx.id, tx_step, strerror(e), e, g_tx.tries,
	       (now_s() - g_tx.t0) * 1000.0);
	/* 补偿式：不追踪走到第几步，无条件再关一次（fd<0 是空操作） */
	vdec_close(0);
	tx_assert_clean();	/* §3.2.4 的不变式要能自己喊，不能靠人眼 */
	/* 门控**不**回 PLAY，也不 rap_enter：ABORT 不动门控（§3.2.5） */
	g_err_rec++;
	if (g_err_rec > env_i("ERRREC", 4)) {
		printf("TX#%u: 连续 %d 次自愈失败 → L4 GIVEUP（交上层整链重启）\n",
		       g_tx.id, g_err_rec);
		fflush(stdout);
		g_tx.phase = TX_IDLE;
		return -2;
	}
	g_tx.phase = TX_IDLE;
	/* 会话已经是 VS_DOWN，但请求位在 BEGIN 时就清掉了：不重新挂一次请求，
	 * 主循环会带着 fd<0 继续跑（poll(-1) 立刻 EINVAL）。重挂的档位回到 L2
	 * ——硬复位刚失败过，再拿它开一轮只是白等一次 3s。
	 */
	tx_request(LVL_L2, why_again);
	return -1;
}

/* 内建音频：ffmpeg 往 /tmp/play.afifo 写 PCM，这里读出来喂 ALSA。
 * 声卡打不开不算致命——画面照放，只是没声音（和以前 mpv 起不来一致）。
 *
 * 必须在读码流之前就把 fifo 接上：ffmpeg 的多路输出是顺序写的，声音那个
 * muxer 一开写就阻塞在"没人读的 fifo"上，视频那条被一起带停；而播放器这边
 * 要先预读 1MB 才解析得出 SPS —— 两边互等，结果就是屏幕一直黑着。
 * 幂等：调用多次只起一次。
 */
static void audio_boot(void)
{
	static int done;
	const char *fifo;
	int afd;

	if (done) return;
	done = 1;
	if (!(getenv("AUDIO") && atoi(getenv("AUDIO")) == 1)) return;
	fifo = getenv("AUDIO_FIFO");
	if (!fifo || !*fifo) fifo = "/tmp/play.afifo";
	/* O_RDWR 而不是 O_RDONLY：自己也算 writer，
	 * "ffmpeg 还没开口"就不会被读成 EOF 把音频线程送走。
	 */
	afd = open(fifo, O_RDWR);
	if (afd < 0) {
		printf("AUDIO: 打不开 %s（%s），只放画面\n", fifo, strerror(errno));
		return;
	}
	if (aout_open(48000, 2,
		      getenv("AUDIO_FMT") ? getenv("AUDIO_FMT") : "s16le",
		      env_i("AUDIO_BUF", 8192), env_i("AUDIO_PERIOD", 2048),
		      getenv("AUDIO_VOL") ? atoi(getenv("AUDIO_VOL")) : 100,
		      0) < 0) {
		printf("AUDIO: 声卡打不开（被占用？），只放画面\n");
		close(afd);
		return;
	}
	if (aout_start(afd) < 0) {
		printf("AUDIO: 音频线程起不来，只放画面\n");
		close(afd);
		return;
	}
	printf("AUDIO: 内建 aout 48000 Hz 2ch s16le（%s）\n", fifo);
	PL_ATEXIT(aout_stop);
	/* 闸门放下：等视频首帧上屏才开闸，免得 ffmpeg 早早把声音灌到画面前头 */
	audio_gate(1);
}

/* ── RAWIN：解码交给 ffmpeg，播放器只做上屏 ────────────────────────────
 * cedrus 的 OUTPUT 队列 supports_requests = true（cedrus_video.c:603），
 * 每个 buffer 必须带 request_fd，还得自己填 H.264/HEVC stateless 控制
 * （SPS/PPS/SLICE_PARAMS/DECODE_PARAMS）—— 那是 ffmpeg v4l2request 的活。
 * 所以改成：ffmpeg 硬解（逐帧 md5 已验证与软解一致）→ NV12 从 stdin 进来，
 * 播放器只负责上屏；音频仍旧走 $AUDIO_FIFO，遥控仍旧走 pctl。
 * 实测 1080p 硬解+下载 NV12 = 40fps（片源 23.976），1.67x 实时。
 */
#ifdef HAVE_GLOUT
extern int glout_init(unsigned sw, unsigned sh);
extern int glout_frame(int fd_y, int fd_c, unsigned w, unsigned h,
		       unsigned sy, unsigned sc);
/* 同一块 dma-buf 里 Y/UV 分两段（解码器输出就是这样），按偏移导入 */
extern int glout_frame_off(int fd_y, unsigned off_y, int fd_c, unsigned off_c,
			   unsigned w, unsigned h, unsigned sy, unsigned sc);
extern void glout_set_fps(double fps);
extern double glout_vblank_ms(void);	/* 配速要用：swap 自带一个 vblank 的等待 */
extern int glout_nowait(void);		/* 默认不等 flip：swap 立刻返回 */
extern int glout_repaint(void);	/* 重画最后一帧（暂停时补 OSD 用） */
/* 回收 capbuf 前等 GPU 采样完（只等不 present，不动上屏流水） */
#endif

static volatile sig_atomic_t g_raw_stop;
static unsigned long g_raw_frames;
static double g_raw_fps = 24.0;

static void raw_sig(int s)
{
	(void)s;
	g_raw_stop = 1;
}

static long raw_pos_ms(void)
{
	/* 段内帧数要加回段起点：就地 seek 后 g_raw_frames 归零，不加这一项
	 * 位置就从 0 重新数（连按两次"快进 2 分钟"都落在同一处，因为第二次
	 * 的基准被读成 0）。
	 */
	if (g_raw_fps <= 0)
		return -1;
	return (long)(g_seg_ss * 1000.0) + (long)(g_raw_frames * 1000.0 / g_raw_fps);
}

static int raw_au(void)
{
	return (int)g_raw_frames;
}

/* 读满 len 字节；EOF 或出错返回 -1（半帧也算失败，宁停不花屏） */
static int read_full(int fd, void *buf, size_t len)
{
	unsigned char *p = buf;

	while (len) {
		ssize_t r = read(fd, p, len);

		if (r == 0) return -1;
		if (r < 0) {
			if (errno == EINTR) {
				if (g_raw_stop) return -1;
				continue;
			}
			return -1;
		}
		p += r;
		len -= (size_t)r;
	}
	return 0;
}

/* 逐行搬成一个 stride（源是 ffmpeg 的紧凑 NV12，pitch == w）。 */
static void raw_copy_plane(unsigned char *dst, const unsigned char *src,
			   unsigned w, unsigned rows, unsigned pitch)
{
	unsigned i;

	if (pitch == w) {
		memcpy(dst, src, (size_t)w * rows);
		return;
	}
	for (i = 0; i < rows; i++)
		memcpy(dst + (size_t)i * pitch, src + (size_t)i * w, w);
}

/* AVMODE 的 seek 打断信号：只要让阻塞的 read/poll 返回 EINTR 就够，
 * 目标位置另走 g_seek_to。**必须自己装**——不装的话 SIGUSR1 走默认处置
 * 直接杀进程（实测按一下快进，整个播放器没了）。
 */
static void raw_usr1(int sig) { (void)sig; }

static int run_raw_sink(unsigned w, unsigned h, double fps)
{
	{	/* 装在最前面：控制口一起来就可能有 seek 进来 */
		struct sigaction sa1;

		memset(&sa1, 0, sizeof(sa1));
		sa1.sa_handler = raw_usr1;
		sigemptyset(&sa1.sa_mask);
		sa1.sa_flags = 0;	/* 关 SA_RESTART，否则 poll 被续上 */
		sigaction(SIGUSR1, &sa1, NULL);
	}
	/* RAWIN 这条分支在主流程给 g_ss0/g_dur_total 赋值之前就返回了，所以
	 * 这里自己取一遍：不起播位置轴就是 0（快进从第 4 秒算起、片尾不钳）。
	 */
	g_ss0 = getenv("SS") ? atof(getenv("SS")) : 0.0;
	if (getenv("DUR") && atof(getenv("DUR")) > 0)
		g_dur_total = atof(getenv("DUR"));
	g_seg_ss = g_ss0;
	/* AVDEC=<片子>：进程内 stateless 硬解（avdec.c → libavcodec v4l2request
	 * → cedrus）。解码器直接吐 dma-buf，这里把它当纹理交给 glout，GPU 负责
	 * 缩放到屏 —— 中间**一次 memcpy 都没有**。
	 * 4K 只能这样播：硬解本身 54fps，但一旦 hwdownload 拷回 CPU 就剩 7fps，
	 * CPU scale 到 1080p 更慢（5.3fps）；这颗 SoC 也没有硬件 scaler。
	 * 这条路 stdin 不用了（ffmpeg 只负责往 $AUDIO_FIFO 写音频）。
	 */
	/* AVDEC= 明给优先；stateful 驱动解不了的码流由 codec_route() 自动填 g_avsrc */
	const char *avsrc = getenv("AVDEC") ? getenv("AVDEC") : g_avsrc;
	int use_av = (avsrc && *avsrc) ? 1 : 0;
	int av_offy = 0, av_offc = 0, av_fd = -1;
	unsigned av_py = 0, av_pc = 0;

	if (use_av && getenv("AVDEC_BENCH")) {
		/* 只解不上屏：回答「这条零拷贝链的解码端够不够实时」。
		 * 上屏那半需要 DRM master，ssh 里没有，所以分开量。 */
		int want = atoi(getenv("AVDEC_BENCH"));
		int fd, i = 0;
		unsigned oy, oc;
		double ta = now_s(), el;

		if (avdec_open(avsrc, 0) < 0)
			return 1;
		while (i < want && avdec_next(&fd, &oy, &oc) == 1)
			i++;
		el = now_s() - ta;
		printf("AVDEC_BENCH: %d 帧 %.3fs = %.1ffps（%ux%u，不上屏）\n",
		       i, el, i / el, avdec_width(), avdec_height());
		return 0;
	}
	if (use_av) {
		double ss = getenv("SS") ? atof(getenv("SS")) : 0.0;

		if (avdec_open(avsrc, ss) < 0)
			return 1;
		/* 从这里开始播放器就是解码端：seek 由本进程就地做（avdec_seek），
		 * 不再让 play.sh 把整条链杀掉重来。 */
		g_av_live = 1;
		if (avdec_width()) w = avdec_width();
		if (avdec_height()) h = avdec_height();
		if (avdec_fps() > 0) fps = avdec_fps();
		printf("RAWIN: AVDEC 进程内硬解 %s（%ux%u，屏 %s）\n",
		       avsrc, w, h, getenv("VOUT_MODE") ? getenv("VOUT_MODE") : "auto");
	}
	/* panfrost 只接受 16 对齐的 stride：EGL 导入 dma-buf 时 pitch 必须是 16
	 * 的倍数，否则它退到 CPU 上传，而那条路上 Mesa 会在 404 这种宽度上崩
	 * （tex_cpu_upload → glTexSubImage2D → gallium memcpy 段错误）。
	 * 所以 dma-buf 按 ALIGN16(w) 分配，ffmpeg 的紧凑帧逐行搬进去。
	 */
	unsigned yp = (w + 63u) & ~63u;	/* panfrost 的 linear stride 要 64 对齐 */
	size_t ysize = (size_t)yp * h, csize = ysize / 2;
	size_t ytight = (size_t)w * h, ctight = ytight / 2;
	unsigned long n = 0;
	int fdy, fdc;
	unsigned char *py, *pc, *ty, *tc;
	double t0;
	/* 绝对墙钟起点，只种一次，之后永不动。t0 会被 seek/落后重新锚定，
	 * 拿它跟音频比只能看出"配速有没有跟上"，看不出"视频时间轴本身跟
	 * 真实时间有没有偏差"——后者才是 RAWSYNC 的 d 一路漂下去的两大嫌疑
	 * 之一（另一个是声卡时钟慢）。wall 值一问就分得开：
	 *   wall ≈ frame_pos      视频按真实时间走 → d 的漂移是音频时钟慢
	 *   wall < frame_pos      视频比真实时间快 → g_raw_fps 对不上片源 */
	double tw0;
	/* 暂停起点（0=没在暂停）。RAW 这条路的时间轴是纯墙钟 t0 + n/fps，
	 * 暂停期间墙钟照走、n 不动 —— 不把暂停时长补回 t0，恢复后 due 就
	 * 永久落在 now 后面，每帧都"落后"，一路被丢光：音频照走，画面冻死
	 * 在暂停那一帧（实测 late 恒 2.7~3.8s，drop 一直涨）。 */
	double t_pause0;
	/* 落后丢帧：和自解码路径（play_due + DROP_LATE）同一套语义。
	 * 缺省阈值 = 一帧：晚不到一帧就等（等得起），超过就丢了追回来。
	 * DROP_LATE=0 关掉，留着做「丢」与「不丢」的对照。 */
	double drop_late;
	long dropped = 0;
	long sync_ms0 = -1;
	int sync_dbg = getenv("SYNC") ? 1 : 0;
	const char *rawout;
	struct vout *vo = NULL;
	int fds[2];
	double vbl_ms = 1000.0 / 60.0, tgt;
	double t_read = 0, t_rend = 0, t_a, t_b;	/* 每帧耗时拆账（RAWTIME=1） */
	long   n_win = 0;	/* 本统计窗口帧数（t_read/t_rend 会被 SYNC 重置） */

	if (fps > 0) g_raw_fps = fps;
	/* 阈值要等 g_raw_fps 定下来才能算，所以放在这一行之后 */
	drop_late = getenv("DROP_LATE") ? atof(getenv("DROP_LATE"))
					: (g_raw_fps > 0 ? 1000.0 / g_raw_fps : 0);
	if (drop_late < 0) drop_late = 0;
	printf("RAWIN: %ux%u @%.3ffps  硬件解码（ffmpeg v4l2request）→ 只上屏\n",
	       w, h, g_raw_fps);
	signal(SIGTERM, raw_sig);
	signal(SIGINT, raw_sig);
	signal(SIGHUP, raw_sig);
	signal(SIGPIPE, SIG_IGN);

	/* 上屏后端：RAWOUT=drm 走 KMS overlay plane 直出（NV12 挂 plane，
	 * 一次拷贝都没有、GPU 一次运算都没有）；默认 gl（EGL 导入 dmabuf 当
	 * 纹理再合成）。plane 这条路要求模式 == 源尺寸 —— 这颗 SoC 的 plane
	 * scaler_mask=0（sun50i_planes.c），src≠dst 直接 -ERANGE 黑屏。
	 */
	rawout = getenv("RAWOUT") ? getenv("RAWOUT") : "gl";
	if (!strcmp(rawout, "drm")) {
		char m[32];

		snprintf(m, sizeof m, "%ux%u", w, h);
		setenv("VOUT_MODE", m, 0);	/* 不覆盖用户显式给的 VOUT_MODE */
		vo = vout_open(getenv("DRMDEV"));
		if (!vo) {
			printf("RAWIN: DRM 平面初始化失败，退回 GL 上屏\n");
			rawout = "gl";
		} else {
			/* 1:1 铺满：无缩放、无黑边，plane 只做搬运 */
			vout_set_scale(vo, VOUT_FILL);
			vout_set_par(vo, 1, 1);
			printf("RAWIN: 上屏 DRM 平面直出（NV12 dma-buf → overlay，零拷贝）\n");
		}
	}
	if (strcmp(rawout, "drm")) {
		glout_set_fps(g_raw_fps);	/* 必须在 init 之前：刷新率匹配靠它 */
		if (glout_init(w, h) < 0) {
			printf("RAWIN: 上屏初始化失败（DRM 被占？）\n");
			return 1;
		}
		vbl_ms = glout_vblank_ms();	/* 配速要扣掉 swap 自带的那一跳 */
		if (glout_nowait())
			vbl_ms = 0.0;	/* 不等 flip：swap 不再吞一个 vblank */
		printf("RAWIN: 配速 帧周期 %.2fms，睡眠目标前移 %.2fms（半个 vblank）\n",
		       1000.0 / (g_raw_fps > 0 ? g_raw_fps : 24.0), vbl_ms / 2.0);
		/* 字幕：play.sh 抽好的那份（SUB=路径），按画面 pts 逐帧取一句。
		 * 排版按片源分辨率做，所以字号和画面成比例，换输出模式也不会漂。
		 * 没有字幕文件就什么都不做 —— 缺字幕不是错误，片子照放。
		 */
		{
			const char *sf = getenv("SUB");

			if (sf && *sf) {
				double ss = getenv("SUB_SCALE") ? atof(getenv("SUB_SCALE")) : 1.0;

				if (sub_open(sf, (int)w, (int)h, ss) == 0)
					printf("SUB: 字幕 %s（排版 %ux%u，字号 ×%.2f）\n",
					       sf, w, h, ss);
				else
					printf("SUB: 字幕加载失败 %s，跳过\n", sf);
				fflush(stdout);
			}
		}
	}
	if (use_av) {
		/* 零拷贝：根本不需要中转缓冲，dma-buf 就是解码器的输出 */
		fdy = fdc = -1;
		py = pc = ty = tc = NULL;
	} else {
	fdy = dma_heap_alloc(ysize);
	fdc = dma_heap_alloc(csize);
	if (fdy < 0 || fdc < 0) {
		printf("RAWIN: dma_heap 分配失败\n");
		return 1;
	}
	py = mmap(NULL, ysize, PROT_READ | PROT_WRITE, MAP_SHARED, fdy, 0);
	pc = mmap(NULL, csize, PROT_READ | PROT_WRITE, MAP_SHARED, fdc, 0);
	if (py == MAP_FAILED || pc == MAP_FAILED) {
		printf("RAWIN: mmap 失败\n");
		return 1;
	}
	ty = malloc(ytight);
	tc = malloc(ctight);
	if (!ty || !tc) {
		printf("RAWIN: 中转缓冲分配失败\n");
		return 1;
	}
	if (yp != w)
		printf("RAWIN: stride %u → %u（64 对齐，GPU 直读）\n", w, yp);
	}
	audio_boot();		/* 音频照旧：ffmpeg 写 $AUDIO_FIFO，aout 读 */
	/* AVMODE：音频子进程由播放器自己起（play.sh 已经不管这条路），
	 * 这样就地 seek 时能把它按新位置重开一条，声音不会留在旧位置。 */
	if (use_av && !g_spawn_mode)
		spawn_audio_start(getenv("SS") ? atof(getenv("SS")) : 0.0);
	pctl_start();
	pctl_set_sources(raw_pos_ms, raw_au);
	g_pos_fn = raw_pos_ms;		/* 相对 seek 的起算点看 raw 链的时钟 */
	/* 控制口的 seek 也得接上：不接的话 pctl 只能把 seekto 转回
	 * play.sh，play.sh 再整链重开 → 一快进就露桌面（AVMODE 唯一要
	 * 避开的正是这个）。只有进程内解码才有就地跳的能力。
	 */
	if (use_av) {
		pctl_set_seek(player_seek);
		pctl_set_seek_abs(player_seek_abs);
	}

	/* 起播锚点：视频时间轴 t0 必须对齐音频"真正出声"的那一刻。
	 * USB 声卡（LC2100/DUNU）的 start_threshold 要垫满（buf-period）才
	 * 启动 DMA，实测 audio_boot() 之后 played_ms 还要 ~180 ms 才从 0 动
	 * 起来。以前 t0 紧跟 audio_boot() 取墙钟：视频照墙钟走、音频还在垫
	 * 缓冲，于是整段片子恒定 d≈-180ms —— 听觉上画面比声音早出约 4 帧
	 * （0.18s），是"口型对不上"而不是抖动。
	 * 这里先等 played_ms 动起来再把 t0 定在此刻，两条时间轴从同一零点
	 * 出发；顺带把 RAWSYNC 的音频零点锚在同一处，d 才反映真偏移量。
	 * 没声卡（played_ms<0）或 1.5 s 内不出声（片头静音/断流）按原样走。
	 */
	{
		long ams0 = aout_played_ms();

		/* 闸门关着（gate_enabled）时 played_ms 必然一直是 0：这里白等
		 * 1.5 s 只会在每次起播/seek 上多 1.5 s 延迟。等闸在 n==1 开了
		 * 之后那段再等（见下面首帧块）。 */
		if (ams0 >= 0 && aout_gate()) {
			printf("RAWIN: 音频闸门已关，起播对齐挪到首帧开闸后\n");
			ams0 = -2;
		}
		if (ams0 >= 0) {
			double tw = now_s();

			while ((ams0 = aout_played_ms()) == 0 && now_s() - tw < 1.5)
				usleep(2000);
			if (ams0 > 0) {
				sync_ms0 = ams0;	/* 音频零点 = 第一声 */
				printf("RAWIN: 起播锚点对齐音频（等声卡 %.0f ms，played=%ld ms）\n",
				       (now_s() - tw) * 1000.0, ams0);
			} else {
				printf("RAWIN: 声卡 1.5s 内未出声（played=%ld ms），视频按墙钟起播\n",
				       ams0);
			}
			fflush(stdout);
		}
	}
	t0 = now_s();
	tw0 = t0;
	t_pause0 = 0;
	for (;;) {
		double due, now;

		/* 就地 seek（AVMODE）。以前 seek 一律打回 play.sh 整链重开：老进程
		 * 放掉 DRM master、新进程还没接管的那 2~3 s 里，屏上扫的就是最后
		 * 一次画上去的桌面残留帧 —— 用户看到的就是「一快进就回到桌面」。
		 * 这里只换码流位置：DRM/GL 一直活着，屏上停在旧帧，新位置第一帧
		 * 到了直接盖上去，中间不露桌面。
		 */
		if (use_av && g_seek_to >= 0) {
			double ss = g_seek_to;

			g_seek_to = -1;
			g_seek_base = -1.0;
			g_seek_last = ss;
			g_seek_pending = 0;
			if (avdec_seek(ss) < 0) {
				printf("RAWIN: 就地 seek %.1fs 失败，位置不动\n", ss);
				fflush(stdout);
			} else {
				/* 声音跟着换位置：fd 打开时那份 -ss 已经用掉了，
				 * 不重开的话画面跳到新位置、音频还在旧位置往下念。 */
				spawn_audio_restart(ss);
				g_sub_off = ss;		/* 字幕时间轴换到新起点 */
				g_seg_ss = ss;		/* 位置轴：段起点换成新位置 */
				n = 0;
				n_win = 0;		/* 耗时统计窗口跟着换段 */
				t_read = t_rend = 0;
				g_raw_frames = 0;
				dropped = 0;
				sync_ms0 = -1;		/* 声卡零点重取 */
				t0 = now_s();
				if (g_seek_auto) {
					g_seek_auto = 0;
				} else if (g_seek_clamped) {
					osd_show(2.0, "已到片尾 %ld:%02ld",
						 (long)ss / 60, (long)ss % 60);
				} else {
					osd_show(2.0, "跳到 %ld:%02ld",
						 (long)ss / 60, (long)ss % 60);
				}
				fflush(stdout);
				continue;
			}
		}
		/* 暂停：遥控 OK / `-c pause` 都落在这里。
		 * 以前这条 RAW 循环根本没有暂停分支 —— aout 被 pctl 停了，可
		 * read + glout_frame 照旧跑，画面继续走、pos 继续涨，遥控器按
		 * 暂停就跟没按一样。
		 * 暂停时不读 stdin：上游 ffmpeg 是 -re 供流，管道一满自己就停，
		 * 不需要 SIGSTOP 整个进程组（那套"冻住过"的时钟补偿也就免了）。
		 * 屏幕保留最后一帧，OSD 的"|| 暂停 / > 播放"靠 glout_repaint
		 * 补画 —— 不补的话冻住的那一帧会把提示条永远挂在屏上。
		 */
		if (pctl_paused()) {
			if (!t_pause0)
				t_pause0 = now_s();	/* 记下进暂停的时刻 */
			/* plane 后端画面在硬件层上，提示条无处可画：OSD 位照旧
			 * 消费掉，只是不重画（画面本来就冻在最后一帧）。 */
			if (osd_poll_dirty() && !vo)
				glout_repaint();
			usleep(20000);
			continue;
		}
		if (t_pause0) {
			/* 刚恢复：暂停期间墙钟走了、n 没走，把这段补进锚点。
			 * 音频那头同样被 pctl 停了这么久，所以顺延后两条时间轴
			 * 仍然对齐（aout 的 played_ms 也是暂停期间冻住的）。
			 */
			double el = now_s() - t_pause0;

			t0 += el;
			t_pause0 = 0;
			printf("RAWIN: 恢复播放（暂停 %.2fs，配速锚点顺延）\n", el);
			fflush(stdout);
		}
		t_a = now_s();
		if (use_av) {
			int r = avdec_next(&av_fd, (unsigned *)&av_offy, (unsigned *)&av_offc);

			if (r < 0) {
				printf("RAWIN: AVDEC 解码出错\n");
				break;
			}
			if (r == 0)
				break;	/* 片尾 */
			av_py = av_pc = avdec_pitch();
		} else if (read_full(0, ty, ytight) < 0 || read_full(0, tc, ctight) < 0) {
			break;	/* ffmpeg 收工 / 被停 */
		}
		t_b = now_s();
		t_read += t_b - t_a;
		n++;
		g_raw_frames = n;
		/* 落后丢帧：先算这一帧该上屏的时刻（t0 + n/fps），已经晚了
		 * 超过阈值就只把它吞掉 —— 连 memcpy 和上屏都省了，下一帧的
		 * due 又往后走一格，误差因此钉死在阈值以内。
		 *
		 * 以前这里只有「落后 0.5s 就重锚 t0」，重锚等于把画面整体往
		 * 后拖，而音频照真实时间走（aout 读 fifo），越拖越不同步。
		 * 前两帧不丢：首帧必须上屏，音频才有开闸的基准。
		 */
		due = t0 + n / g_raw_fps;
		now = now_s();
		if (drop_late > 0 && n > 2 && (now - due) * 1000.0 > drop_late) {
			dropped++;
			if (dropped <= 5 || dropped % 50 == 0) {
				printf("RAWIN: 落后丢帧 第%lu帧 late=%.0fms 阈值=%.0fms（累计 %ld）\n",
				       n, (now - due) * 1000.0, drop_late, dropped);
				fflush(stdout);
			}
			if (g_raw_stop || pctl_want_exit()) break;
			/* 落后超过 0.5s 不是抖动而是跳变（暂停没记全、断流、
			 * 上游卡了一大段）：光丢帧追不回来——丢的那几帧照样要
			 * 从管道里读出来，n 和墙钟同步前进，late 因此永远不变。
			 * 这里直接把锚点重设到当前帧，宁可跳一小段，也不让画面
			 * 冻在最后一帧（数据面条）。
			 */
			/* AVDEC 路不能重锚：重锚等于把画面整体往后拖，音频
			 * 照真实时间走，卡一次就永久错开（实测卡 2.9s 后 d 恒
			 * +2.3s）。AVDEC 有预读缓冲，读包能追上；继续丢帧，
			 * n 快进到音频当前点，两条时间轴自然重新对齐。
			 * 管道模式（ffmpeg -re 供流）读不快，只能重锚。 */
			if (!use_av && now - due > 0.5) {
				t0 = now - n / g_raw_fps;
				printf("RAWIN: 落后 %.2fs，配速锚点重设（跳过这段）\n",
				       now - due);
				fflush(stdout);
			}
			continue;
		}
		if (use_av) {
			/* 解码器的 dmabuf 直接就是 NV12：Y/UV 在同一个 fd 的两段偏移上 */
			fds[0] = fds[1] = av_fd;
		} else {
			raw_copy_plane(py, ty, w, h, yp);
			raw_copy_plane(pc, tc, w, h / 2, yp);
			fds[0] = fdy;
			fds[1] = fdc;
		}
		if (sub_active()) {
			/* 字幕跟画面同一个 pts。play.sh 抽出来的 .ass 是整片时间轴，
			 * 而 seek 后帧号从 0 重新数 —— 所以要把 -ss 的起点加回来，
			 * 否则快进之后字幕永远停在开头那几句。 */
			if (g_sub_off < 0.0) {
				const char *e = getenv("SS");

				g_sub_off = (e && *e) ? atof(e) : 0.0;
			}
			/* AVDEC 路：解码器给的 pts 已经是"相对 seek 起点"的秒数，
			 * 比帧号/fps 准（片源可变帧率也不漂）。 */
			sub_update(use_av ? avdec_pts() : g_sub_off + n / g_raw_fps);
		}
		if (vo) {
			/* 帧时间轴就是 t0+n/fps，直接当 pts 交给 plane 的
			 * 槽位节拍；深度 1 同步语义 → 返回即上屏，缓冲可复用。 */
			if (vout_frame_ex(vo, fds, w, h, yp, yp, n / g_raw_fps) < 0) {
				printf("RAWIN: 上屏失败（plane）\n");
				break;
			}
		} else if ((use_av
			    ? glout_frame_off(av_fd, av_offy, av_fd, av_offc,
					      w, h, av_py, av_pc)
			    : glout_frame(fdy, fdc, w, h, yp, yp)) < 0) {
			printf("RAWIN: 上屏失败\n");
			break;
		}
		t_rend += now_s() - t_b;
		n_win++;
		if (n % 200 == 0 && n_win > 0) {
			printf("RAWIN: 耗时 取帧=%.1fms 上屏=%.1fms 丢=%ld n=%lu\n",
			       t_read * 1000.0 / n_win, t_rend * 1000.0 / n_win,
			       dropped, n);
			fflush(stdout);
		}
		if (n == 1) {
			audio_gate(0);	/* 首帧上屏才开闸，声音不抢在画面之前 */
			/* 配速锚点必须钉在**首帧上屏这一刻**，不能钉在读第一个包
			 * 之前（5495 行那个 t0）。首帧要连 NAS、建 V4L2 会话、
			 * 做全量 modeset，实测吃掉 ~320ms，全变成负偏差；之后
			 * 每帧靠"落后丢帧"硬追（late 321ms 起、每帧追回 11ms），
			 * 追平要 ~29 帧 = 屏幕连丢 1.2 秒，用户看到的就是"起播/
			 * 快进后卡一下"。音频闸门也是这一刻才开，所以钉在这里
			 * 两条时间轴仍然对齐（sync_ms0 一并重锚，否则 RAWSYNC
			 * 的 d 会带着这 320ms 假偏差，以后调优会被误导）。
			 */
			{
				long _ams = aout_played_ms();

				/* 开闸之后声卡还要垫满 start_threshold 才起转
				 * （实测 ~180 ms）。闸门模式（含 AVMODE）下
				 * played_ms 此刻还是 0，直接把 t0 钉上就是恒定
				 * d≈-180 ms 的画面超前。等它动起来再钉锚点——
				 * 起播和每次就地快进都走这里，两边同一套。 */
				if (gate_enabled() && _ams == 0) {
					double tw = now_s();

					while ((_ams = aout_played_ms()) == 0 &&
					       now_s() - tw < 1.5)
						usleep(2000);
				}
				t0 = now_s() - n / g_raw_fps;
				if (_ams >= 0)
					sync_ms0 = _ams;
			}
			printf("RAWIN: 首帧上屏（配速锚点钉在此刻）\n");
		}
		/* 同步观测（SYNC=1）：画面位置 = n/fps，音频位置 = aout 已播，
		 * d = 音频 - 画面。自解码路径是 AVSYNC2，这里是 RAWSYNC。 */
		if (sync_dbg && n % 24 == 1) {
			long ams = aout_played_ms();

			if (ams >= 0) {
				if (sync_ms0 < 0) sync_ms0 = ams;
				printf("RAWSYNC n=%lu audio_ms=%ld frame_pos=%.2f "
				       "audio_pos=%.2f d=%+ldms drop=%ld "
				       "读=%.1fms 上屏=%.1fms wall=%.2f\n",
				       n, ams, (double)n / g_raw_fps,
				       (double)(ams - sync_ms0) / 1000.0,
				       (ams - sync_ms0) - (long)(n * 1000.0 / g_raw_fps),
				       dropped,
				       n_win ? t_read * 1000.0 / n_win : 0.0,
				       n_win ? t_rend * 1000.0 / n_win : 0.0,
				       now_s() - tw0);
				t_read = t_rend = 0;
				n_win = 0;
				fflush(stdout);
			}
		}
		/* 节拍：睡到 t0 + n/fps。glout_frame 本身只等一个 vblank，
		 * 不节拍的话 40fps 的解码速度会把 23.976 的片子放成 1.67 倍速。
		 */
		/* 配速：睡到 due **之前半个 vblank**。glout_frame 的 eglSwapBuffers
		 * 本身要等下一个 vblank（0~一整个周期，平均半个），睡到 due 再
		 * 等它，每帧就白攒平均 8.3ms（1080p@60），漂到一帧周期就被判
		 * "落后"丢掉 —— 实测 480 帧丢 100 帧，且 DROP_LATE 调到 60/90
		 * 丢的帧数一个不少（只是 late 变大），说明是稳定漂移不是抖动。
		 * plane 后端（vo）没有这一跳：vout_frame_ex 自己按 pts 落在槽上。
		 */
		now = now_s();
		tgt = due - (vo ? 0.0 : vbl_ms / 2000.0);
		if (tgt > now) {
			struct timespec ts;
			double d;

			/* 帧间空档（1080p 约 30ms）先预读后面的包：片源突发
			 * 段（10~20MB/s）超过盒子百兆网的 10.7MB/s，现场
			 * 读到那就卡 2.9s。留 2ms 余量给上屏。 */
			if (use_av && tgt - now > 0.004) {
				avdec_prefetch(tgt - 0.002);
				now = now_s();
			}
			d = tgt - now;
			if (d > 0) {
				ts.tv_sec = (time_t)d;
				ts.tv_nsec = (long)((d - (double)ts.tv_sec) * 1e9);
				nanosleep(&ts, NULL);
			}
		} else if (!use_av && now - due > 0.5) {
			t0 = now - n / g_raw_fps;	/* 落后太多就重新锚 */
		}
		if (g_raw_stop || pctl_want_exit()) break;
	}
	printf("RAWIN: 结束 %lu 帧 %s\n", n, g_raw_stop ? "（被停）" : "（流结束）");
	if (vo) {
		struct vout_stats vs = {0};

		vout_get_stats(vo, &vs);
		printf("RAWIN: plane 上屏 %d 丢 %d 迟到 %d(%.1fms) 模式 %ux%u@%u\n",
		       vs.shown, vs.drops, vs.late, vs.t_late_max,
		       vs.dw, vs.dh, vs.refresh);
		vout_close(vo);		/* 屏上留最后一帧 */
	}
	return 0;
}

/* 崩溃现场：SIGSEGV/ABRT 时把栈打出来（配 -rdynamic 才有函数名）。
 * 只在有 backtrace_symbols_fd 的 glibc 上编，不参与正常路径。 */
static void crash_bt(int sig)
{
	void *bt[40];
	int n = backtrace(bt, 40);

	backtrace_symbols_fd(bt, n, 2);
	signal(sig, SIG_DFL);
	raise(sig);
}

int player_engine_main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IONBF, 0);
	setvbuf(stderr, NULL, _IONBF, 0);
	if (getenv("CRASHBT")) {
		signal(SIGSEGV, crash_bt);
		signal(SIGABRT, crash_bt);
		signal(SIGBUS, crash_bt);
	}
	/* 客户端模式：player -c status|vol +10|toggle|... 就是 play.sh 的控制入口
	 * （以前这是 mpvctl 的活）。必须先于一切设备操作，不碰 /dev/video0。
	 */
	if (argc > 2 && !strcmp(argv[1], "-c"))
		return pctl_client(argc - 2, argv + 2);
	/* `player -K`：打印键位表（rcmap.h 是唯一真源），play.sh keys 用的就是它 */
	if (argc > 1 && !strcmp(argv[1], "-K")) {
		pctl_keymap_dump();
		return 0;
	}
	/* `player -M [req]`：只问屏不播——打印协商后的输出几何 WxH[@R]（stdout），
	 * 理由走 stderr。play.sh/桌面壳的 disp 用的就是它：壳不再自己照 sysfs 猜
	 * 一套几何，几何只有这一个来源，DSTGEO 和实际铺的模式才不会错位。
	 * 不碰 /dev/video0，也不抢 DRM master，播放中调用同样安全。
	 */
	if (argc > 1 && (!strcmp(argv[1], "-M") || !strcmp(argv[1], "--vout-mode"))) {
		char geo[48];
		int r = vout_mode_query(getenv("DRMDEV"), argc > 2 ? argv[2] : NULL,
					geo, sizeof geo);

		if (r == 0) printf("%s\n", geo);
		return r == 0 ? 0 : 1;
	}

	/* 音频模板必须在这里就读：RAWIN 那条分支下面直接 return，
	 * 走不到后面 V4L2 路径的 AUDIO_SPAWN 解析（AVMODE 没 g_atpl 就
	 * 静默不起音频，现场症状是「有画无声」）。
	 */
	{
		const char *ap0 = getenv("AUDIO_SPAWN");

		if (ap0 && *ap0) {
			snprintf(g_atpl, sizeof g_atpl, "%s", ap0);
			PL_ATEXIT(spawn_kill);
		}
	}

	/* RAWIN=WxH + RAWFPS：ffmpeg 硬解出 NV12 从 stdin 灌进来，只上屏。
	 * 放在 -c/-K/-M 之后：控制口和模式查询仍旧先走。
	 */
	if (getenv("RAWIN") && *getenv("RAWIN")) {
		unsigned rw = 0, rh = 0;
		double rfps = getenv("RAWFPS") ? atof(getenv("RAWFPS")) : 0.0;

		if (sscanf(getenv("RAWIN"), "%ux%u", &rw, &rh) != 2 || !rw || !rh) {
			printf("RAWIN: 要 WxH（拿到 \"%s\"）\n", getenv("RAWIN"));
			return 2;
		}
		return run_raw_sink(rw, rh, rfps);
	}

	const char *path = argc > 1 ? argv[1] : "/tmp/test.265";
	struct stat st;
	int sf, au_idx = 0, poll_timeouts = 0, drained = 0, stream_done = 0;
	int upstream_dead = 0;	/* 片尾还是上游死了（design §1.6） */
	int i;
	int idle_ticks = 0;	/* 连续没进展的轮次（喂不进也收不到帧） */
	double t_play0 = 0;
	int verbose = g_verbose;
	double t0, t1, tq = 0, wall;
	int expect = getenv("FRAMES") ? atoi(getenv("FRAMES")) : 0;

	if (argc > 3) { g_w = atoi(argv[2]); g_h = atoi(argv[3]); }

	{	/* seek：重建 V4L2 会话，DRM 不动。
		 * 必须关掉 SA_RESTART（signal() 默认带），否则阻塞在 read()
		 * 等供流时信号会被内核延迟到下一帧数据，seek 白等几秒。
		 */
		struct sigaction sa;

		memset(&sa, 0, sizeof(sa));
		sa.sa_handler = on_usr1;
		sigemptyset(&sa.sa_mask);
		sa.sa_flags = 0;
		sigaction(SIGUSR1, &sa, NULL);
	}

	/* 会话在 SPS 解析之后才开（vdec_open 需要真实分辨率去 S_FMT），
	 * 这里只管把码流接上。 */
	{
		const char *sp = getenv("SPAWN");
		const char *ap = getenv("AUDIO_SPAWN");

		/* 音频模板与视频模板分开读。AVMODE（4K 进程内解）没有 SPAWN
		 * —— 视频由 avdec 自己开，但音频照样得 fork 一条：play.sh 现在
		 * 只在 RAWMODE（脚本 ffmpeg 解码）时起音频，AVMODE 归播放器管，
		 * 这样就地 seek 才能把声音一起按新位置重开。
		 */
		if (ap && *ap)
			snprintf(g_atpl, sizeof g_atpl, "%s", ap);
		if (ap && *ap)
			PL_ATEXIT(spawn_kill);
		/* SS/DUR 两个模板参数与走哪条解码路无关：seek 钳片尾要用 DUR */
		g_ss0 = getenv("SS") ? atof(getenv("SS")) : 0.0;
		if (getenv("DUR"))
			g_dur_total = atof(getenv("DUR"));
		if (g_dur_total > 0) {
			printf("SEEK: 片长 %.1fs，seek 会钳在片尾前\n",
			       g_dur_total);
		}
		if (sp && *sp) {
			snprintf(g_spawn_tpl, sizeof g_spawn_tpl, "%s", sp);
			g_spawn_mode = 1;
			if (g_dur_total <= 0) {
				/* 没有 DUR：后台 ffprobe 量一次，量到了
				 * 后面所有 seek 都能钳住。
				 */
				pthread_t th;

				if (pthread_create(&th, NULL, dur_probe_thread,
						   NULL) == 0)
					pthread_detach(th);
			}
			if (!(ap && *ap))
				PL_ATEXIT(spawn_kill);
		}
	}
	if (g_spawn_mode) {
		sf = spawn_start(g_ss0);	/* 播自己 fork 的 ffmpeg */
		if (sf < 0)
			die("spawn ffmpeg");
	} else if (!strcmp(path, "-")) {
		sf = STDIN_FILENO;	/* 管道直供：ffmpeg -f hevc - | player - */
	} else {
		sf = open(path, O_RDONLY);
		if (sf < 0) die("open stream");
	}
	s_fd = sf;
	pf_start(sf);		/* 码流一接上就后台预读，下面 s_fill 吃缓冲 */
	t_last_byte = now_s();	/* 饿死计时从接上码流开始算 */
	/* 先接上声音 fifo 再去预读码流：ffmpeg 那边是顺序写多路输出的，
	 * 没人读 PCM 就会卡在写 fifo 上，连视频一起停。
	 */
	audio_boot();
	if (sf != STDIN_FILENO && !fstat(sf, &st))
		printf("input: %s (%.2f GB)\n", path, st.st_size / 1073741824.0);
	else
		printf("input: stdin (pipe)\n");
	/* 编码格式：CODEC=h264 明着给；不给就看首个 NAL 自己认
	 * （play.sh 会明给，裸流手动跑时靠这一步）。
	 */
	{
		const char *c = getenv("CODEC");

		if (c && (!strcmp(c, "h264") || !strcmp(c, "avc") ||
			  !strcmp(c, "H264") || !strcmp(c, "H.264")))
			g_h264 = 1;
	}
	/* 只预读一小段：足够 SPS 即可，不整片读入 */
	s_fill(getenv("PREFILL") ? atol(getenv("PREFILL")) : (1u << 20));
	if (!s_len) die("stream 空");
	if (!g_h264) {
		int d = codec_detect(s_buf, s_len);

		if (d == 1) {
			g_h264 = 1;
			printf("CODEC: 自动识别为 H.264（没有 CODEC=h264）\n");
		}
	}
	/* 协议适配：先问本机解码器能吃什么，再决定这条码流谁解。
	 * 顺序不能反：vdev_pick() 会把节点号、能力表定下来，后面的
	 * vdec_open()/out_fmt_setup() 都按它的结论选 fourcc 和平面模式。
	 */
	vdev_pick();
	{
		int route = codec_route(g_h264, path);

		if (route < 0)
			die("这颗 SoC 的硬解解不了该码流（见上面 CODEC: 行）");
		if (route == 1 && !getenv("AVDEC") && !getenv("AVDEC_BENCH"))
			printf("CODEC: 自动改走 AVDEC（stateless 驱动，不用手给 AVDEC=）\n");
	}

	{
		unsigned sw = 0, sh = 0;
		int f = 0;

		/* sps_size() 走全局 stream/stream_size，临时指向预读窗口 */
		stream = s_buf;
		stream_size = s_len;
		f = sps_size(&sw, &sh);
		stream = NULL;
		stream_size = 0;
		if (g_h264) {
			/* H.264 不走 HEVC SPS 解析：宽高只认命令行/ffprobe。
			 * 没给就按 1080p 开——S_FMT 的宽高只决定上下文尺寸，
			 * 真实分辨率由码流里的 SPS 在一次 SOURCE_CHANGE 里纠正。
			 */
			if (argc > 3)
				printf("H264: %ux%u（ffprobe 给定）\n", g_w, g_h);
			else {
				g_w = 1920;
				g_h = 1080;
				printf("H264: 未给宽高，按 %ux%u 打开\n", g_w, g_h);
			}
		} else if (argc > 3) {
			printf("SPS: %ux%u (被命令行覆盖为 %ux%u)\n", sw, sh, g_w, g_h);
		} else if (f) {
			printf("SPS: %ux%u\n", sw, sh);
			g_w = sw;
			g_h = sh;
		} else if (sf == STDIN_FILENO) {
			/* 管道里还没读到 SPS：多预读一些再试 */
			s_fill(4u << 20);
			stream = s_buf;
			stream_size = s_len;
			f = sps_size(&sw, &sh);
			stream = NULL;
			stream_size = 0;
			if (f) {
				printf("SPS(二读): %ux%u\n", sw, sh);
				g_w = sw;
				g_h = sh;
			} else {
				printf("SPS: 未找到，按 %ux%u 打开\n", g_w, g_h);
			}
		} else {
			printf("SPS: 未找到，按 %ux%u 打开\n", g_w, g_h);
		}
	}
	/* 会话建立走同一个事务（flush=0：s_buf 里预读的 SPS 一滴都不能丢）。
	 * 上一次进程异常退出时驱动可能还在异步收尾，所以靠事务里的
	 * EBUSY→退避重试撑过落定期，而不是外面再写一遍 3 次循环。
	 */
	for (i = 0; i < NBUF_CAP_MAX; i++) {
		int p2;

		for (p2 = 0; p2 < 2; p2++)
			capbuf[i].dmabuf[p2] = -1;	/* ABORT 断言要求"未用 = -1" */
	}
	g_req_lvl = LVL_L2;
	g_req_why = VEV_NEWSTREAM;
	{
		int r = tx_run(0);

		/* 启动时没有旧会话可回滚：失败就是失败，别在事务外再自旋 */
		if (r) {
			printf("FATAL: %ux%u 打不开解码器会话（%s），退出\n",
			       g_w, g_h, r == -2 ? "L4" : "ABORT");
			return 1;
		}
	}

	if (getenv("PLAY")) {
		/* 配速归播放器，Renderer 只按 pts 找上屏槽 */
		g_play_fps = getenv("FPS") ? atof(getenv("FPS")) : 24.0;
		/* 0 = 不按"解码领先显示"背压：只靠 OUTPUT(8) / CAPTURE(20)
		 * 两个队列自然限流。以前是 6，4K H.264 会死在两条死锁上：
		 *   - 按 au_idx-got 卡：驱动压着 6 个 AU 却迟迟不吐帧，喂不动
		 *   - 按 got-shown 卡：4K 渲染慢被 "落后丢帧" 全丢，shown 不涨
		 * 两者都是"越等越死"。放开后实测 4K 满速 24fps、capbusy 恒 0。 */
		g_play_lead = getenv("LEAD") ? atof(getenv("LEAD")) : 0;
		/* 缺省阈值 = 一帧：落后不到一帧就等（等得起），超过一帧就
		 * 说明这一帧再怎么等也补不回来了，只能丢。0 关掉丢帧做对照。 */
		if (getenv("DROP_LATE"))
			g_drop_late = atof(getenv("DROP_LATE"));
		else if (g_drop_late < 0 && g_play_fps > 0) {
			double fr = 1000.0 / g_play_fps;

			/* 一帧是"刚好补不回来"的界线，4K 上太紧：解码 + 上屏
			 * 的抖动本身就有 50~90ms，按 42ms 判死会把偶发迟到放大
			 * 成连续丢帧 —— 而且丢掉的帧不会让 due 往后走（due 只
			 * 跟 got 走），于是越丢越晚、越晚越丢，一路丢到 anc 撞
			 * 下限，实测 24fps 的片子只剩 18.5fps。给 1.5 帧，大
			 * 画面再兜到不低于 60ms。 */
			if ((long)capw * (long)caph > 1920L * 1088L) {
				if (fr * 1.5 < 60.0) fr = 60.0;
				else fr *= 1.5;
			} else {
				fr *= 1.5;
			}
			g_drop_late = fr;
		}
		if (g_drop_late < 0) g_drop_late = 0;
		if (getenv("NOPACE")) {
			g_play_fps = 0;
			g_play_lead = 0;
		}
		rend = render_open(getenv("RENDER") ? getenv("RENDER") : "auto",
				   capw, caph, on_frame_done, NULL);
		if (!rend)
			die("render_open");
		t_play0 = now_s();
		/* 提前半个 vblank 提交（nowait 后端不等 flip，就不用前移） */
		g_pace_fwd_ms = glout_nowait() ? 0.0 : glout_vblank_ms() / 2.0;
		if (getenv("PACE_FWD"))
			g_pace_fwd_ms = atof(getenv("PACE_FWD"));
		printf("PACE: render_has_pace=%d fps=%.2f lead=%.1f drop_late=%.0fms "
		       "fwd=%.1fms\n", render_has_pace(rend), g_play_fps,
		       g_play_lead, g_drop_late, g_pace_fwd_ms);
		/* 字幕：play.sh 把同目录同名的 .ass 落到 /tmp/play.sub.ass 再传
		 * SUB 进来。这条路（121 的进程内硬解 + render_gl）以前只在
		 * run_raw_sink 里开过 libass，所以 121 上一行 SUB: 都没打过、
		 * 屏上也没字幕 —— 不是没推新版，是这条路径漏了。排版按片源
		 * 分辨率（capw×caph），和画面同一个缩放比例。 */
		{
			const char *sf = getenv("SUB");

			if (sf && *sf) {
				double ss = getenv("SUB_SCALE") ? atof(getenv("SUB_SCALE")) : 1.0;

				if (sub_open(sf, (int)capw, (int)caph, ss) == 0)
					printf("SUB: 字幕 %s（排版 %ux%u，字号 ×%.2f）\n",
					       sf, capw, caph, ss);
				else
					printf("SUB: 字幕加载失败 %s，跳过\n", sf);
			}
		}
		g_t_clock0 = t_play0 - g_ss0;	/* spawn 起播在 SS 秒：位置别从 0 数 */
		g_seg_ss = g_ss0;
		g_seek_got = 0;

		/* 控制面起来：/tmp/play.sock（play.sh 用 `player -c ...` 说话）
		 * + evdev 遥控。盒上不再有 mpvctl / rcinputd 两个常驻件。
		 */
		pctl_set_sources(pl_pos_ms, pl_au);
		g_pos_fn = pl_pos_ms;
		pctl_set_seek(player_seek);
		pctl_set_seek_abs(player_seek_abs);
		pctl_start();
		PL_ATEXIT(pctl_stop);

		/* 声音一般已经在 main 开头 audio_boot() 起好了；这里兜底一次 */
		audio_boot();
	}
	if (getenv("PLAY") && !render_has_hdr(rend))
		/* 这条后端不吃 PQ/BT.2020：HDR 源先在这边 CPU 转 SDR */
		g_need_tm = 1;
	if (getenv("PLAY")) {
		/* 上屏路径定下来了，报给上层：drm 直显 / gles，tonemap 在谁手上 */
		printf("RENDER: mode=%s tonemap=%s src=%ux%u\n",
		       !strcmp(render_name(rend), "drm") ? "direct" : "gles",
		       g_need_tm ? "cpu" : (render_has_hdr(rend) ? "shader" : "none"),
		       capw, caph);
		render_dump_state(NULL);
	}

	/* 事件订阅和 STREAMON 已经在 vdec_open 里做完了，这里只剩输出文件。
	 * 默认值分两种：纯解码（无播放/无渲染）仍然落 /tmp/out.yuv，那是本工具
	 * 产 YUV 给人验的用法；一旦上了屏（PLAY，rend 非空），裸 YUV 就是纯浪费
	 * ——1080p 3.1 MB/帧，实测把 e2e 从 23.6 fps 拖到 18.2 fps，4K 更糟。
	 * 要边播边落盘就显式给 OUTYUV（相当于自我确认），NOWRITE 仍然优先。
	 */
	{
		const char *oy = getenv("OUTYUV");
		int dump = 0;

		if (!getenv("NOWRITE")) {
			if (oy)
				dump = 1;
			else if (!getenv("PLAY"))
				dump = 1;	/* 纯解码：照旧落 /tmp/out.yuv */
		}
		out = dump ? fopen(oy ? oy : "/tmp/out.yuv", "wb") : NULL;
		if (dump && getenv("PLAY"))
			printf("OUT: 落盘 %s（OUTYUV 显式给了）\n",
			       oy ? oy : "/tmp/out.yuv");
	}
	t0 = now_s();
	g_verbose = getenv("VERBOSE") != NULL;
	rap_enter(RAP_WAIT, "start");	/* 起播也走同一个闸门 */

	for (;;) {
		struct pollfd pf = { .fd = fd, .events = POLLIN };
		int pr;
		int seek_deb = 0;	/* 连按还在窗口里，本轮先不动手 */

		/* 暂停：不喂流也不上屏，音频由 pctl 同步停写。上游 ffmpeg 被管子
		 * 顶住（-re 供流本来就是阻塞的）——不需要再 SIGSTOP 整个进程组，
		 * 也就不会再有"冻住过"那种要靠 HERE 时钟猜的误判。
		 */
		/* `-c quit`（遥控"退出"）：play.sh 接下就整链收掉，进程根本
		 * 走不到这儿；走到这儿说明它没接住（裸跑 / state 丢了），
		 * 那就自己退——spawn 的 ffmpeg 由 atexit(spawn_kill) 收。
		 */
		if (pctl_want_exit()) {
			printf("QUIT: pctl quit（play.sh 没接住，播放器自己退）\n");
			fflush(stdout);
			break;
		}
		if (pctl_paused()) {
			/* 暂停时没有新帧，提示条只能靠补画出现/擦掉：
			 * 不补，冻住的那一帧会把"|| 暂停"永远挂在屏幕上。
			 */
			if (osd_poll_dirty())
				render_repaint(rend);
			usleep(20000);
			continue;
		}

		/* 进程被冻住过的识别：tvplay 的"暂停"就是 pkill -STOP 整条链，
		 * 冻住的这段时间 CLOCK_MONOTONIC 照走，而循环一轮都没转。
		 * 不扣掉它，resume 后第一次 poll 超时就会算出 quiet=暂停时长，
		 * 直接误判成硬件 STALL 去重建会话（闪一下黑屏 + 掉 buffer）。
		 * 一轮正常最多卡一个 poll 周期（2s），超过 4s 只可能是被冻过；
		 * 恢复后按"刚过一个 poll 周期"重算基准，既不误判也不会算出负数。
		 */
		{
			double tl = now_s();

			if (t_loop > 0 && tl - t_loop > 4.0) {
				t_last_rx = tl - 2.0;
				/* 门控态的计时也要一起挪，否则 resume 后
				 * 第一批 poll 超时就会撞 RAPSTRICT/IRAPWAIT
				 * 去重建会话（和 STALL 误判同源）。
				 */
				if (g_rap_st != RAP_PLAY)
					g_rap_t0 = tl - 2.0;
			}
			t_loop = tl;
		}

		/* 心跳：长跑时才知道"什么时候"停的画。没有这行，画面冻住
		 * 只能靠外部 rchar 采样反推，前端时间全是黑的。
		 */
		{
			static double t_hb, q_peak;

			/* qmax：HB 窗口内「距上一帧」的最大值。STALLSEC 只该比正常
			 * 播放的真实最大间隔大一个量级，光看 quiet 采样点恒 0.0
			 * 不知道余量够不够——这行就是给下次定阈值用的证据。
			 */
			{
				double qc = t_last_rx > 0 ? now_s() - t_last_rx : 0.0;

				if (qc > q_peak)
					q_peak = qc;
			}
			if (now_s() - t_hb >= 10.0) {
				t_hb = now_s();
				/* t_last_rx==0 是"还没读到第一个字节"，直接减会打印
				 * now_s() 本身（开机单调时钟，几万秒），看着像卡死。
				 */
				{
					int cb = 0, ci;

					for (ci = 0; ci < NBUF_CAP_MAX; ci++)
						cb += cap_busy[ci];
					printf("HB t=%.0f au=%d got=%d out_nfree=%d/%d "
					       "capbusy=%d/%d quiet=%.1f qmax=%.2f rec=%d\n",
					       t_hb - t0, au_idx, got, out_nfree, n_out,
					       cb, (int)cap_count,
					       t_last_rx > 0 ? t_hb - t_last_rx : 0.0,
					       q_peak, g_err_rec);
				}
				fflush(stdout);
				q_peak = 0;
			}
		}

		/* 重建请求（seek / POLLERR / STALL / RAP 缺失 / FORCEREINIT）。
		 * 请求位是 g_reinit + g_req_lvl，真正动手的是 tx_run：开会话、
		 * 清码流、跳帧、归位计数器全在事务里，失败要么回到干净空态，
		 * 要么整体放弃（返回 3 让上层整链重启）。
		 */
		/* g_seek_to 也要算进来：事务期间落进来的 seek 会把 g_reinit
		 * 清掉（BODY 里只升档位不排队），只剩 g_seek_to 这一份证据；
		 * 只看 g_reinit 会让那次 seek 悄悄消失（-c 还回 ok）。
		 */
		/* 连按合并：遥控器 ▶▶ 连按五下，如果不合并就是五次 kill+重开
		 * ffmpeg + 五次重建事务，中间四个位置一帧都看不到，用户等五秒。
		 * 等按键静默 SEEK_DEBOUNCE 秒再动手，连按只跳一次到最终目标。
		 * g_reinit（真故障）不排队，立刻修。
		 */
		if (g_seek_to >= 0 && !g_reinit &&
		    now_s() - g_seek_ts < 0.30) {
			seek_deb = 1;
		} else if (g_reinit || g_seek_to >= 0) {
			int rr;

			printf("REINIT: 开始重建事务（DRM/GL 保留）\n");
			/* 就地 seek：先在事务外把新流的字节备好（spawn_reseek 里
			 * 已经把扫描状态归零），事务用 flush=0 —— flush=1 会把刚
			 * 起好的新管道读空，等于把新位置的 GOS 头丢掉。
			 */
			if (g_seek_to >= 0) {
				double ss = g_seek_to;

				g_seek_to = -1;
				if (spawn_reseek(ss) < 0) {
					printf("SEEK: 重开供流失败，退出让上层重启\n");
					fflush(stdout);
					return 3;
				}
				/* seek 快路：原 fd 上换流（不 close、不 REQBUFS(0)），
				 * 这是"4K 快进漏 CMA 卡死"的根治点。做不到（分辨率
				 * 变了/队列回不来/INPLACE=0）才回落整会话重建。
				 */
				rr = vdec_reseek_inplace(g_w, g_h) ? tx_run(0) : 0;
			} else
				rr = tx_run(1);
			if (rr == -2) {
				printf("REINIT: 事务放弃（L4），退出让上层重启\n");
				fflush(stdout);
				return 3;
			}
			if (rr < 0) {
				/* ABORT 已回到干净空态（fd<0），但码流位置已经
				 * 前移到新流开头；下一轮重新发起事务。
				 */
				continue;
			}
			/* 本地状态清零：别把上一段流的收尾当成本流的结尾。
			 * 门控状态/计数器在 tx_commit() 里已经归位（rap_enter），
			 * 这里只管 main 自己的局部量。
			 */
			drained = 0;
			stream_done = 0;
			poll_timeouts = 0;
			idle_ticks = 0;
			eos_seen = 0;
			g_refeed = 0;
			tq = 0;
			au_idx = 0;
			t_last_rx = now_s();
			g_mark_first = 1;
			printf("REINIT: ready (waiting RAP, mode=%s)\n",
			       rap_strict() ? "strict" : "cra");
			continue;
		}

		/* 收尾阶段：等到预期帧数 / EOS / 长时间静默就停 */
		if (drained) {
			double el = now_s() - tq;
			double quiet = now_s() - t_last_rx;

			/* 收尾别傻等 2s：EOS 事件该驱动经常不发，
			 * OUTPUT 全回收 + 一轮 poll 无新帧就当收尾完成。
			 */
			if (eos_seen || (expect && got >= expect) ||
			    (out_nfree == n_out && (poll_timeouts >= 1 || quiet > 0.15)) ||
			    quiet > (getenv("DRAINWAIT") ? atof(getenv("DRAINWAIT")) : 0.5) ||
			    el > 2.0) {
				if (g_verbose)
					printf("drain exit: eos=%d timeouts=%d waited=%.3f got=%d\n",
					       eos_seen, poll_timeouts, el, got);
				break;
			}
		}

		/* seek 落到片尾之外：新流一起头就 EOF，一帧都没出。这时
		 * 按"放完了"退出等于用户一按 ▶▶ 就黑屏剩命令行。改成跳回
		 * 原来的位置，并把目标记作片尾上界，后面谁再往前跳都钳在
		 * 它前面（下不为例）。
		 */
		if (stream_done && got == 0 && g_seek_pending && g_seek_base >= 0) {
			double back = g_seek_base;

			g_end_hi = g_seek_last > 0 ? g_seek_last : g_end_hi;
			g_seek_pending = 0;
			g_seek_base = -1.0;
			stream_done = 0;
			drained = 0;
			eos_seen = 0;
			tx_request(LVL_L2, VEV_SEEK);
			g_seek_to = back;
			printf("SEEK: 目标 %.1fs 超出片尾（一帧没出），退回 %.1fs\n",
			       g_seek_last, back);
			fflush(stdout);
			osd_show(2.0, "已到片尾");
			continue;
		}

		/* drain 必须放在循环最开头做：下面的 poll 超时分支有
		 * continue，capture 分支也可能提前跳回，放在尾部会被绕过，
		 * 结果 stream_done 置位了却永远发不出 STOP，解码器等输入、
		 * 显示等帧，双方永久僵住（末尾几帧就是吐不出来）。
		 */
		if (stream_done && got > 0 && !drained) {
			struct v4l2_decoder_cmd cmd = {0};

			tq = now_s();
			cmd.cmd = V4L2_DEC_CMD_STOP;
			if (xioctl(fd, VIDIOC_DECODER_CMD, &cmd) < 0)
				perror("DEC_CMD_STOP");
			else if (g_verbose)
				printf("drain: DEC_CMD_STOP sent (got=%d)\n", got);
			drained = 1;
			poll_timeouts = 0;
			idle_ticks = 0;
		}

		while (out_nfree) {
			const unsigned char *ap = NULL;
			size_t al = 0;
			int r;

			/* 背压：只用"解码领先显示多少帧"限流。
			 * 解码器 100fps 全速跑也行，但显示节拍由 vblank
			 * 决定，领先超过 LEAD 帧就别再喂，否则 20 个
			 * capture buffer 一满就只能在显示前丢帧。
			 *
			 * 但 got==0（起播/seek 后第一帧还没出来）时一律不背压：
			 * meson 4K H.264 实测要吃掉约 20KB 才吐第一帧，片头
			 * 黑屏段每帧只有 240 字节，等于 80 个 AU——按 LEAD 卡
			 * 就永远出不了首帧（v4l2-ctl 喂同一份 ES：3523 字节
			 * =6 AU → 0 帧；20000 字节 → 立刻正常出帧）。首帧一
			 * 出就回 LEAD 正常配速，out_nfree 本身还会限流。
			 */
			if (got > 0 && g_play_fps > 0 && g_play_lead > 0) {
				long ahead = (long)got - g_shown_n;

				if (ahead >= (long)(g_play_lead * 4))
					break;
			}
			{
				double tr = now_s();
				size_t p0 = s_len - s_pos;
				int hi;

				r = stream_next_au(&ap, &al);
				{
					double dt = now_s() - tr;

					t_rd_acc += dt;
					hi = (r > 2) ? 3 : (r < -1 ? 0 : r + 1);
					t_hist[hi] += dt;
					n_hist[hi]++;
					b_hist[hi] += (s_len - s_pos > p0) ?
						0 : (p0 - (s_len - s_pos));
				}
				n_rd++;
			}
			if (r < 0)
				break;		/* seek 打断：回主循环处理重建 */
			if (r == 0) {
				if (g_rap_st != RAP_PLAY)
					printf("RAP: 流结束仍没有可用 RAP（丢 %d AU，%s）\n",
					       g_rap_drop, g_rap_cause);
				stream_done = 1;
				break;
			}
			/* 闸门（§1.14）：只有 rap_accept() 放行的 RAP 能开播；
			 * 收 CRA 时还要连带丢掉它后面那串 RASL——那些帧参考的
			 * 是 CRA 之前的图，新会话里根本不存在。
			 */
			if (g_rap_st != RAP_PLAY) {
				if (r == 2 && rap_accept(s_au_last_rap)) {
					/* RAPKEEPRASL：CRA 也直接开播，RASL 不丢 */
					int idr = s_au_last_rap <= 20 ||
						  rap_keep_rasl();

					rap_enter(idr ? RAP_PLAY : RAP_RASL,
						  idr ? "IDR" : (g_rap_degraded
								 ? "CRA/degraded" : "CRA"));
					t_last_rx = now_s();
				} else if (g_rap_st == RAP_RASL && !s_au_last_rasl) {
					rap_enter(RAP_PLAY, "rasl-done");
					t_last_rx = now_s();
				} else {
					if (g_rap_st == RAP_RASL)
						g_rap_rasl_n++;
					g_rap_drop++;
					idle_ticks = 0;
					continue;
				}
			} else if (r == 2) {
				t_last_rx = now_s();
			}
			{
				double tq2 = now_s();

				/* 第一批 AU 已经落到驱动手里，现在才开 CAPTURE
				 * —— v4l2-ctl 就是这个次序（见 start_stream）。 */
				if (!cap_streaming && out_nfree < n_out)
					streamon_cap();
				{
					size_t fl;
					const unsigned char *fp =
						au_deblock_fix(ap, al, &fl);

					qbuf_au(fp, fl, r == 2);
					/* 预热：会话第一帧再喂一遍。第一遍
					 * 固件解成垃圾，第二遍才对。 */
					if (g_seed_dup) {
						g_seed_dup = 0;
						g_seed_drop = 1;
						qbuf_au(fp, fl, r == 2);
						if (getenv("SEEDDBG"))
							printf("SEED: 首帧喂两遍 len=%zu key=%d\n",
							       fl, r == 2);
					}
				}
				t_qb_acc += now_s() - tq2;
			}
			au_idx++;
			idle_ticks = 0;
		}

		/* 门控态的超时/降级：每轮都算，不依赖 poll 是否超时
		 * （丢 AU 时事件照样来，走不到 pr==0 的分支）。
		 */
		{
			int rr = rap_tick();

			if (rr == 1) {
				fflush(stdout);
				if (++g_err_rec <= env_i("ERRREC", 4))
					tx_request(LVL_L2, VEV_RAP);	/* 软重建：RAP 缺失不是固件问题 */
				else {
					printf("RAP: 连续 %d 次没等到可用 RAP，退出\n",
					       g_err_rec);
					break;
				}
				continue;
			}
			if (rr == 2) {
				fflush(stdout);
				break;
			}
		}

		{
			double tp = now_s();

			/* 兜底：码流已经进去过、CAPTURE 还没开，poll 之前补上
			 * （正常路径在 QBUF 之后那一刻就开了）。 */
			if (!cap_streaming && out_nfree < n_out)
				streamon_cap();
			/* PLAY 态把 poll 周期从 2000 收到 200：STALL 看门狗挂在
			 * pr==0 分支上，2s 的 poll 周期意味着阈值再小也只能 2s
			 * 才查一次（实测 hang 时 out_nfree=5/8 正是这条 2s 路径）。
			 * 正常播放帧间隔 41ms，poll 由事件唤醒，缩短周期不增加
			 * 唤醒次数——纯白拿的检测分辨率。
			 */
			pr = poll(&pf, 1, seek_deb ? 30 : (drained ? 50 :
				  (out_nfree ? (g_rap_st == RAP_PLAY ? 200 : 2000) : 100)));
			t_poll_acc += now_s() - tp;
		}
		if (pr < 0) {
			/* SIGUSR1 会打断 poll。以前这里直接 break 退主循环，
			 * 表现是"seek 偶发卡 3s 后解码器消失"——信号恰好落在
			 * poll 而不是 read 上时就会踩到。必须回主循环重查
			 * g_reinit（顶部会重建会话），否则 seek 就是赌概率。
			 */
			if (errno == EINTR)
				continue;
			perror("poll");
			break;
		}
		if (pr == 0) {
			poll_timeouts++;
			idle_ticks++;
			/* 播放中但暂时没新帧（供流打嗝/门控等待）：提示条到期
			 * 也要擦掉，否则最后那一帧会被永久烙在画面上。
			 */
			if (osd_poll_dirty())
				render_repaint(rend);
			if (g_verbose && poll_timeouts <= 3)
				printf("poll timeout #%d au=%d/%d out_nfree=%d got=%d\n",
				       poll_timeouts, au_idx, g_stream_au, out_nfree, got);
			/* vb2_fop_poll() 不挂 fh->wait，事件不会唤醒 poll，
			 * 所以超时后主动取一次事件，否则分辨率切换会死锁。
			 */
			handle_event();
			if (g_refeed) {
				/* 流式不能回卷：保持位置继续，驱动同分辨率会自动接上 */
				drained = 0;
				g_refeed = 0;
			}
			/* 看门狗：硬件偶尔静默挂死——vdec IRQ 完全停、DQBUF 永不
			 * 返回，poll 只是无限超时，进程活着但画面冻住（Soak 实测：
			 * 127 分钟后 poll(/dev/video0) 空转，vdec irq 计数不动）。
			 * 距上一帧超过 STALLSEC 秒就判死并重建会话自愈。
			 */
			/* 门控态（等 RAP / 跳 RASL）本来就不该出帧，超时归
			 * rap_tick() 管；这里只看正常播放，否则等一个长 GOP
			 * 就会被 STALLSEC 判死，反复重建。
			 */
			if (!drained && g_rap_st == RAP_PLAY) {
				double limit = env_d("STALLSEC", 1.5), base = t_last_rx;

				/* 起播放宽：4K H.264 要先吞 ~20KB（片头黑屏
				 * 80 个 240 字节的 P 帧）才吐首帧，1.5s 的
				 * 门限会在首帧前就把正常会话判死。 */
				if (got == 0 && limit < 5.0)
					limit = 5.0;
				{
				double quiet2 = now_s() - base;
				/* 「没帧」有两种，必须分开：喂进去没吐出来 = 驱动
				 * 挂了（该重建）；压根没喂进去 = 供流打嗝（网络
				 * NAS 抽一下很常见，重建只会闪黑 + 丢 buffer）。
				 * au_idx-got 就是驱动手里压着的 AU 数，两个实测
				 * stall 分别是 6 和 8，都不是 0。
				 */
				long inflight = (long)au_idx - got;
				/* 驱动手里还压着码流 buffer = 真挂着；全还回来了
				 * 说明驱动在等数据（DPB 没填满或 NAS 卡了一下）。
				 * 4K H.264 起播实测 au=8 got=2 out_nfree=8/8，
				 * 这就是供流打嗝，却因为 inflight>0 被判成驱动挂死
				 * → 冤枉重建 + 闪黑。 */
				int drv_busy = out_nfree < n_out;

				if (limit > 0 && base > 0 && quiet2 > limit &&
				    (!drv_busy || inflight <= 0)) {
					/* 供流饿着：只报不重建，等 feed 自己回来 */
					if (quiet2 > 5.0 && quiet2 < 6.0)
						printf("STARVE: %.1fs 无新帧（au=%d got=%d "
						       "out_nfree=%d/%d inflight=%ld）→ 等供流，不重建\n",
						       quiet2, au_idx, got, out_nfree,
						       n_out, inflight);
					if (quiet2 < limit * 8)
						goto no_stall;
				}
				if (limit > 0 && base > 0 && quiet2 > limit) {
					printf("STALL: %.1fs 无新帧 au=%d out_nfree=%d/%d got=%d inflight=%ld → 重建会话\n",
					       quiet2, au_idx, out_nfree, n_out, got, inflight);
					fflush(stdout);
					if (++g_err_rec <= (getenv("ERRREC") ? atoi(getenv("ERRREC")) : 4)) {
						tx_request(LVL_L3, VEV_STALL);
					} else {
						printf("STALL: 连续 %d 次自愈失败，退出\n", g_err_rec);
						break;
					}
				}
				}
no_stall:;
			}
			continue;
		}
		idle_ticks = 0;
		if (g_verbose)
			printf("poll ready revents=%x\n", pf.revents);
		if (pf.revents & POLLERR) {
			printf("POLLERR（驱动 abort 会话）rec=%d\n", g_err_rec + 1);
			/* 不退出：驱动只是把这个会话 abort 掉了，重开设备即可
			 * 继续；退出会让上层整链重启（黑一下屏）。只有连续多次
			 * 重建后仍拿不到帧才真正放弃。
			 */
			if (++g_err_rec <= (getenv("ERRREC") ? atoi(getenv("ERRREC")) : 4)) {
				tx_request(LVL_L3, VEV_ABORT);
				stream_done = 0;
				drained = 0;
				continue;
			}
			printf("POLLERR: 连续 %d 次自愈失败，退出\n", g_err_rec);
			break;
		}

		handle_event();
		if (g_refeed) {
			drained = 0;
			g_refeed = 0;
			continue;
		}

		/* capture frames */
		for (;;) {
			struct v4l2_buffer b = {0};
			/* 多平面（meson）时驱动会填 b.m.planes[]；单平面（cedrus）
			 * 没有 pl[]，下游用 pl[0].bytesused/data_offset，就先用一个
			 * 本地影子顶上，改动面最小。 */
			struct v4l2_plane pls[VIDEO_MAX_PLANES];
			struct v4l2_plane *pl = pls;
			int rendered = 0;
			int dropped = 0;	/* 落后丢帧：这一帧不上屏 */
			double due = 0;
			int have_due = 0;

			memset(pls, 0, sizeof(pls));
			b.type = CAP_T;
			b.memory = cap_memory;
			if (g_mp) {
				b.m.planes = pls;
				b.length = g_cap_planes;
			}
			double t_rx;

			{
				double td = now_s();
				int qr;

				qr = xioctl(fd, VIDIOC_DQBUF, &b);
				t_dq_acc += now_s() - td;
				if (qr < 0)
					break;
			}
			if (!g_mp) {
				pls[0].bytesused = b.bytesused;
				pls[0].data_offset = 0;	/* 单平面没有 data_offset */
			}
			t_rx = now_s();
			t_frame0 = t_rx;
			/* 先留一份"这是重建后的首帧"，再清标志：下面的开闸判定
			 * 要用它。以前在判定前就清零，seek 后 got 早已 >0，
			 * (g_mark_first || !got) 恒假 → 闸门再也开不回来 = 快进
			 * 之后永远静音（实测 play.log 里全片只有一次"首帧开闸"）。 */
			int first_after_reinit = g_mark_first;

			if (first_after_reinit) {
				g_mark_first = 0;
				g_seek_pending = 0;	/* seek 落定：首帧已出 */
				g_seek_base = -1.0;
				g_err_rec = 0;	/* 真的出帧了，自愈计数归零 */
				printf("REINIT: first frame\n");
			}
			/* 首帧到手只记一笔：开闸要等这一帧真上屏之后（见
			 * render_pump 后面那段）。在 submit 前开闸，声音会抢在
			 * 首帧 swap 完成之前跑掉几十~一百毫秒。 */
			if ((first_after_reinit || !got) && aout_gate() > 0)
				g_gate_wait = 1;
			if (!got)
				t_first_rx = t_rx;
			t_last_rx = t_rx;
			if (verbose)
				printf("frame %d: idx=%u flags=%08x ts=%ld.%06ld\n", got,
				       b.index, b.flags, (long)b.timestamp.tv_sec,
				       (long)b.timestamp.tv_usec);
			if (g_verbose)
				fprintf(stderr, "plane len=%zu/%zu off=%u/%u\n",
					capbuf[b.index].len[0], capbuf[b.index].len[1],
					pl[0].data_offset, 0);
			/* CAPDBGN 调打印窗口（默认 70 帧）；CAPDBGQ 定异常门限
			 * （默认 400，正常帧 q=256）。异常帧不管窗口一律打：
			 * 换镜头后的脏帧常常出现在第几百帧，窗口卡死就看不见。
			 */
			if (getenv("CAPDBG") && capbuf[b.index].mem[0]) {
				/* 判据只有两条有真义：整面单色（固件压根没写）和
				 * 与上一帧逐点相同（卡帧）。别用"q 超过某个数"当
				 * 脏帧门限——q 是 16 个 luma 采样之和，亮的画面
				 * 本身就 1400+，一开就 100% 报警，等于没判。
				 * 读之前必须 cap_peek：不 sync 读到的是首帧缓存，
				 * 每帧都"相同"，会得出"全片脏"的假结论。
				 */
				static unsigned char prev[16];
				static int win, ini, have_prev, warned;
				unsigned off = pl[0].data_offset;
				unsigned char *yp = cap_peek(b.index, NULL);

				if (!ini) {
					const char *e1 = getenv("CAPDBGN");

					win = e1 ? atoi(e1) : 70;
					ini = 1;
				}
				if (yp && getenv("CAPDBGX")) {
					/* 直读 vs 同步 vs 驱动拷贝(pread) 三路比对：
					 * 只 READ 同步无效的堆，只有 pread 是准的。
					 */
					int sok = cap_sync(b.index, 0);
					unsigned qm = 0, qp = 0, i;
					unsigned char *tmp = malloc(pl[0].bytesused
								    ? pl[0].bytesused : 1);

					unsigned qm1 = 0, q2 = 0;
					unsigned char *m0 = capbuf[b.index].mem[0];
					unsigned char *m1 = capbuf[b.index].mem[1];

					for (i = 0; i < 65536; i += 4096)
						qm += m0[off + i];
					if (m1) {
						for (i = 0; i < 65536; i += 4096)
							qm1 += m1[i];
						for (i = 0; i < 65536; i += 4096)
							q2 += m1[i + 100000];
					}
					printf("CAPDBGX planes got=%d mp=%d q_p0=%u "
					       "q_p1=%u q_p1b=%u len0=%zu len1=%zu\n",
					       got, g_mp, qm, qm1, q2,
					       capbuf[b.index].len[0], capbuf[b.index].len[1]);
					cap_sync(b.index, 1);
					if (tmp && capbuf[b.index].dmabuf[0] >= 0) {
						ssize_t r = pread(capbuf[b.index].dmabuf[0],
								  tmp, pl[0].bytesused, 0);

						if (r > 65536)
							for (i = 0; i < 65536; i += 4096)
								qp += tmp[off + i];
						printf("CAPDBGX got=%d sync=%d qm=%u qp=%u "
						       "pread=%zd\n", got, sok, qm, qp, r);
					} else {
						printf("CAPDBGX got=%d sync=%d qm=%u "
						       "(no pread)\n", got, sok, qm);
					}
					free(tmp);
				}
				/* 探针不可信（SM1：sync 空操作、pread 被驱动拒）就
				 * 只报元数据。宁可没结论，也别再拿陈旧缓存报
				 * "帧全脏/首帧是垃圾"——那种假数字排了一整天的障。
				 */
				if (!g_peek_ok && !warned) {
					warned = 1;
					printf("CAPDBG: CPU 读 dma-buf 不可信"
					       "（DMA_BUF_IOCTL_SYNC 空操作且 pread 不支持）"
					       "，已停用脏帧/卡帧判据，仅报元数据\n");
				}
				if (yp && g_peek_ok) {
					unsigned char s16[16];
					unsigned q = 0, frozen = 0, flat;
					unsigned char lo = 255, hi = 0;

					for (unsigned k = 0; k < 65536; k += 4096) {
						unsigned char v = yp[off + k];

						q += v;
						s16[k >> 12] = v;
						if (v < lo)
							lo = v;
						if (v > hi)
							hi = v;
					}
					flat = (hi == lo);
					if (have_prev && !memcmp(prev, s16, sizeof(prev)))
						frozen = 1;
					memcpy(prev, s16, sizeof(prev));
					have_prev = 1;
					if (got < win || flat || frozen)
						printf("CAPDBG got=%d au=%d idx=%u "
						       "used=%u q=%u y0=%u%s%s\n",
						       got, g_stream_au, b.index,
						       pl[0].bytesused, q, yp[off],
						       flat ? " <<单色" : "",
						       frozen ? " <<卡帧" : "");
					cap_sync(b.index, 1);
				} else if (got < win) {
					/* 探针不可信时只报可信元数据（都来自 ioctl） */
					printf("CAPDBG got=%d au=%d idx=%u used=%u "
					       "flags=%08x\n", got, g_stream_au,
					       b.index, pl[0].bytesused, b.flags);
				}
			}
			/* dump_frame 也是走 mmap 读的，探针不可信时落盘的
			 * 是陈旧缓存（整片一个样），只会再骗人一次：直接不落。
			 */
			if ((g_verbose || got == 0) && capbuf[b.index].mem[0] &&
			    (g_peek_ok || !getenv("CAPDBG")))
				dump_frame(b.index, pl);
			/* §4.3.8 每次内容信号变化打一条完整 COLOR: 行。
			 * 放在 g_need_tm 之外：SDR 片（on=0/透传）也得有这条，
			 * 否则"709 片不被误压"和"无元数据回退"两栏没法验。 */
			color_report();
			if (out && pl[0].bytesused && capbuf[b.index].mem[0]) {
				double tw = now_s();

				write_nv12(b.index, capw, caph);
				t_write_acc += now_s() - tw;
			}
			/* 落后丢帧：这一帧已经比它该上屏的时刻晚太多了，再撑下去
			 * 只会把欠账留给后面所有帧（配速只许迟到不许早到，欠一帧
			 * 就永远欠着，误差线性累积）。直接不提交，让它走底部
			 * QBUF 还回解码器；下一帧的 due 又往后走一格，误差就被
			 * 钉在阈值以内。前几帧不丢：那时配速锚点刚立、声音闸门刚
			 * 开，读数不稳，丢了反而是自己制造抖动。 */
			/* 预热喂两遍时多出来的那一帧是固件解的垃圾
			 * （q≈1700、y0=255；正确帧 y0≈21），只该当参考帧用，
			 * 绝不能上屏。定位必须在 pacing 之外：以前放在
			 * `rend && g_play_fps > 0` 里面，RAW 管道或还没立
			 * 配速锚点时整段不执行，垃圾帧照样上屏——这就是
			 * 「片头灰糊几秒」。 */
			if (g_seed_drop) {
				g_seed_drop = 0;
				dropped = 1;
				if (getenv("SEEDDBG"))
					printf("SEED: 丢掉预热帧 got=%ld\n", (long)got);
			}
			if (rend && g_play_fps > 0) {
				have_due = 1;
				due = play_due(got);
				if (!dropped && g_drop_late > 0 && g_shown_n >= 4) {
					double late = (now_s() - due) * 1000.0;

					if (late > g_drop_late) {
						dropped = 1;
						g_drop_n++;
						if (getenv("DROPBG") &&
						    (g_drop_n <= 5 || g_drop_n % 50 == 0))
							printf("DROP: n=%ld got=%ld shown=%ld "
							       "late=%.1fms thr=%.0fms\n",
							       g_drop_n, (long)got, g_shown_n,
							       late, g_drop_late);
					}
				}
			}
			if (rend && !dropped) {
				int rc;

				if (g_need_tm) {
					double tt = now_s();

					tm_apply(b.index, capw, caph);
					t_tm_acc += now_s() - tt;
				}
				if (sub_active()) {
					/* 自解码这条路的字幕：以前只有 RAW 管道（ffmpeg
					 * 吐 NV12 → run_raw_sink）接了 libass，121 走的是
					 * 进程内硬解 + render_gl，于是 play.sh 明明给了
					 * SUB、日志里却一行 SUB: 都没有 —— 屏上自然没字幕。
					 * 时间轴 = 段起点（seek 后的 SS）+ 帧号/配速，和
					 * 片源 pts 同一条轴（.ass 是整片时间轴，别从 0 数）。 */
					double mt = g_seg_ss +
						    (double)(got - g_seek_got) / (g_play_fps > 0 ? g_play_fps : 24.0);

					sub_update(mt);
				}
				/* 时间轴在播放器手里：首帧锚点 + 帧号/配速。
				 * pts 只用来让 Renderer 找上屏槽（它不改解码状态）。
				 * 但只有"自己带节拍器"的后端才需要槽（RENDER_CAP_PACE）；
				 * 没节拍器的后端（DRM 直出：submit 只入队不阻塞）由播放器
				 * 按 pts 睡够了再交，这里再给 pts 反而会和墙钟错位——队首
				 * 槽永远比当前 vblank 领先，pump 等不到就整场不上屏。
				 */
				/* 先标在飞再提交：后端可能就地回调（丢帧/同步后端），
				 * 回调里 cap_recycle 会把它清掉，撤不回来就永远别再 QBUF。
				 */
				cap_busy[b.index] = 1;
				{
				double ts = now_s();
				capbuf[b.index].cpos = g_play_fps > 0
					? (double)(got - g_seek_got) / g_play_fps : 0.0;
				rc = render_submit(rend, capbuf[b.index].dmabuf,
						   capw, caph, cap_bpl,
						   cap_bpl2 ? cap_bpl2 : cap_bpl,
						   (have_due && render_has_pace(rend)) ?
						   due : 0,
						   &capbuf[b.index]);
				t_sub_acc += now_s() - ts;
				}
				if (rc >= 0) {
					static int yn;
					if (getenv("YSTAT") && yn < 5 &&
					    capbuf[b.index].mem[0]) {
						unsigned char *yp8 = capbuf[b.index].mem[0];
						size_t i, n = (size_t)capw * caph;
						unsigned lo = 255, hi = 0;
						unsigned long long sum = 0;
						for (i = 0; i < n; i += 97) {
							unsigned v = yp8[i];
							if (v < lo) lo = v;
							if (v > hi) hi = v;
							sum += v;
						}
						printf("YSTAT #%d %ux%u ypitch=%u "
						       "min=%u max=%u mean=%.1f\n",
						       yn, capw, caph, capw, lo, hi,
						       (double)sum / (double)((n + 96) / 97));
						{
							/* 每帧一份，方便比对花屏条带的相位是
							 * 固定的（写输出踩错 stride）还是随帧
							 * 游走（参考帧/时序）。 */
							char pn[64];
							FILE *df;

							snprintf(pn, sizeof(pn),
								 "/tmp/y.%d.raw", yn);
							df = fopen(pn, "wb");
							if (df) {
								fwrite(yp8, 1, n, df);
								fclose(df);
							}
						}
						yn++;
					}
					rendered = 1;	/* 交接成功：回收权归 Renderer */
				} else {
					cap_busy[b.index] = 0;
					printf("RENDER: submit 失败 (%d)\n", rc);
				}
			}
#ifdef USE_DRM
			if (getenv("EXPBUF") && getenv("DRMFB") && got == 1)
				drm_import_test(capbuf[b.index].dmabuf[0],
						capbuf[b.index].dmabuf[1], capw, caph);
#endif
			/* 后端没有节拍器（同步后端不会自己等）：配速归播放器 */
			if (rend && !dropped && g_play_fps > 0 &&
			    !render_has_pace(rend)) {
				double nn = now_s();
				/* 睡到 due 之前半个 vblank，而不是睡到 due：
				 * present 提交后要等"下一个 vblank"才上屏，睡到
				 * due 的提交时刻相对 vblank 是随机的，只要落在
				 * 边界之后就白等一整格（4K@24 实测 1/4 的帧这样
				 * 错过 vblank，24fps 的片子只剩 18.5fps）。前移
				 * 半格让它正好赶在 vblank 之前排进队。RAW 管道
				 * 早就是这么干的（run_raw_sink 的 tgt = due -
				 * vbl/2），这条进程内硬解的路一直漏着。 */
				double tgt = due - g_pace_fwd_ms / 1000.0;

				if (tgt > nn) {
					usleep((useconds_t)((tgt - nn) * 1e6));
					t_slp_acc += now_s() - nn;
					n_slp++;
				}
				if (getenv("PACEDBG") && got < 40)
					printf("PACEDBG got=%ld shown=%ld audio_ms=%ld due_now=%.3f "
					       "sleep_ms=%.1f sub_ms=%.1f\n",
					       (long)got, g_shown_n, aout_played_ms(), due - nn,
					       (due > nn ? (due - nn) * 1000.0 : 0.0),
					       (now_s() - t_frame0) * 1000.0);
			}
			/* 每解出一帧就推一次：解码器一次 DQBUF 可能连吐多帧（DPB
			 * 重排），pump 只在轮末调的话会把攒下的几帧在同一个 vblank
			 * 里一次翻完——中间的等于白翻（算 miss），屏幕上是卡顿。 */
			if (rend)
				render_pump(rend, 0);
			/* 首帧已经交出去并走完了 pump（GL：swap 已返回 = 在屏上；
			 * DRM：已排到下一个 vblank 槽）——这时候才开闸，声音和
			 * 画面从同一刻的 0 起步。 */
			if (g_gate_wait) {
				g_gate_wait = 0;
				audio_ungate();
			}
			got++;
			g_au_pub = got;
			if (!g_sync_dbg && getenv("SYNC"))
				g_sync_dbg = 1;
			if (g_sync_dbg && g_play_fps > 0 && g_shown_n % 24 == 0) {
				long ams = aout_played_ms();

				if (ams >= 0) {
					if (g_sync_ms0 < 0) g_sync_ms0 = ams;
					printf("SYNC got=%ld audio_ms=%ld fed=%ld wall=%.2f "
					       "frame_pos=%.2f audio_pos=%.2f d=%+ldms\n",
					       (long)got, ams, aout_fed_ms(),
					       now_s() - t0, (double)g_shown_n / g_play_fps,
					       (double)(ams - g_sync_ms0) / 1000.0,
					       (ams - g_sync_ms0) - (long)(g_shown_n * 1000.0 / g_play_fps));
					fflush(stdout);
				}
			}
			/* 自愈路径的确定性验证开关：FORCEREINIT=300 在第 300 帧
			 * 主动走一遍"固件 hang → 整块复位 → 等 IRAP"流程，
			 * 用来确认重建后能真的接着解，而不是干等（正常播放时
			 * 不该出现这段）。
			 */
			if (!g_force_reinit_at && getenv("FORCEREINIT"))
				g_force_reinit_at = atoi(getenv("FORCEREINIT"));
			if (g_force_reinit_at > 0 && got == g_force_reinit_at) {
				printf("FORCEREINIT: 第 %d 帧主动重建\n", got);
				fflush(stdout);
				g_force_reinit_at = -1;
				tx_request(LVL_L3, VEV_SELFTEST);
				break;
			}
			if (rendered) {
				/* 等 Renderer 的完成回调来回收（cap_busy 已置位） */
			} else {
				cap_fill_black((int)b.index);
				if (xioctl(fd, VIDIOC_QBUF, &b) < 0) {
					perror("QBUF recycle");
					break;
				}
			}
		}

		/* 兜底再推一次（每帧的那次在解帧处已经调过）：这里不阻塞，
		 * 只把还没翻掉的一并清掉，免得轮末还挂着帧。 */
		if (rend) {
			double tpu = now_s();

			render_pump(rend, 0);
			t_pump_acc += now_s() - tpu;
		}

		/* recycle output buffers */
		for (;;) {
			struct vbuf vb;

			/* 多平面时 OUTPUT 的 DQBUF 也要带 planes[]：
			 * length=0/m.planes=NULL 驱动直接 EINVAL，这里以前
			 * `break` 掉不吭声 —— OUTPUT 缓冲永远回不来，8 个用完
			 * 就"驱动手里没有 AU"永久 STARVE（121 实测：got=10 卡死）。
			 */
			vb_prep(&vb, OUT_T, V4L2_MEMORY_MMAP, 0);
			if (xioctl(fd, VIDIOC_DQBUF, &vb.b) < 0)
				break;
			out_free[out_nfree++] = vb.b.index;
		}

	}

	/* 片尾还是上游死了（design §1.6）：spawn 模式下 ffmpeg 是子进程，
	 * EOF 之后直接收它的退出码——管道模式永远只有"读到 EOF"这一个信号，
	 * 于是"播完了"和"ffmpeg 崩了/网络断了"长得一模一样：画面冻在最后一帧，
	 * pos() 还在走，遥控器有反应但不生效。
	 */
	if (g_spawn_mode && s_eof && got > 0) {
		int st = 0, k;
		pid_t w = -1;

		for (k = 0; k < 100; k++) {	/* 最多等 1s，别为收尸卡住退出 */
			w = waitpid(g_child, &st, WNOHANG);
			if (w == g_child || w < 0)
				break;
			usleep(10000);
		}
		if (w == g_child) {
			int code = WIFEXITED(st) ? WEXITSTATUS(st)
						 : 128 + WTERMSIG(st);

			g_child = -1;	/* 已收割：atexit 的 spawn_kill 别再打一遍 */
			if (code != 0) {
				double at = (double)cur_pos_ms() / 1000.0;
				const char *pf = getenv("POSFILE");

				printf("UPSTREAM: ffmpeg 退出码 %d，停在 %.1fs —— 不是片尾\n",
				       code, at);
				/* 壳（play.sh）要拿着这个位置就地重连：socket 随进程一起
				 * 没了，问不到 pos()，只能落个文件。
				 */
				if (pf && *pf) {
					FILE *fp = fopen(pf, "w");

					if (fp) {
						fprintf(fp, "%.3f\n", at);
						fclose(fp);
					}
				}
				upstream_dead = 1;
			} else if (g_verbose) {
				printf("UPSTREAM: ffmpeg 正常收尾（片尾）\n");
			}
		}
	}

	t1 = now_s();
	wall = t1 - t0;
	if (out) fclose(out);
	printf("RESULT decoded=%d / %d AUs, resets=%d, %ux%u\n", got, g_stream_au,
	       resets, g_w, g_h);
	if (rend) {
		/* 收尾：把在飞的帧等回来（否则 QBUF 没还、下一段流开场少 buffer），
		 * 再以 Renderer 自己的账报一次统计 —— 两个后端同一张表。
		 */
		struct render_stats rs;
		double el;

		render_wait_shown(rend, 500);
		render_stats(rend, &rs);
		render_dump_state(&rs);	/* 结束时补上屏幕模式，上层才看得到全貌 */
		el = rs.t_last - rs.t_first;
		printf("PLAY: renderer=%s screen=%ux%u@%u src=%ux%u fps=%.2f\n",
		       rs.name, rs.dw, rs.dh, rs.refresh, rs.sw, rs.sh, g_play_fps);
		printf("PLAY: submit=%d shown=%d drop=%d abort=%d pending=%d "
		       "miss=%d late=%d(%.1fms) elapsed=%.2fs -> %.1f fps\n",
		       rs.submitted, rs.shown, rs.dropped, rs.aborted, rs.pending,
		       rs.misses, rs.late, rs.late_ms_max, el,
		       el > 0 ? rs.shown / el : 0.0);
		/* 交了 N 帧但一帧没上屏 = 屏幕不会变。这条以前只在 glout 里
		 * 打一行「上屏被拒」，汇总表里看不出病因，于是被当成「解码慢」。
		 */
		if (rs.submitted > 0 && rs.shown == 0)
			printf("PLAY: 一帧都没上屏（submit=%d shown=0）%s\n",
			       rs.submitted,
			       rs.master ? "" :
			       "——没拿到 DRM master：桌面/野进程占着 card0");
		/* 曾经写成 `if (rs.draw_ms_sum > 0) if (g_drop_n) printf(…)`：
		 * PERF=0（默认）时 draw_ms_sum 恒为 0，于是这句话永远不打印——
		 * 「丢了 414 帧、只上屏 352 帧」在日志里彻底消失，只剩 glout 自己
		 * 的 drop=0，看着像一帧没丢。卡顿查不出病因就是被这行藏掉的。 */
		if (g_drop_n)
			printf("PLAY: 落后丢帧 %ld 帧（阈值 %.0fms，%.2f%%）\n",
			       g_drop_n, g_drop_late,
			       100.0 * (double)g_drop_n /
			       (double)(g_drop_n + (rs.shown ? rs.shown : 1)));
		printf("PLAY: draw avg=%.2fms max=%.2fms swap=%.2fs\n",
			       rs.draw_ms_sum / (rs.shown ? rs.shown : 1),
			       rs.draw_ms_max, rs.swap_ms_sum);
	}
	/* 收预读线程并把它的账一起结算：quit 是直接退出进程，不经过
	 * tx_flush_pipe/pf_close，"最长等了多久"这条就永远不打——而它正是
	 * 判断预读有没有用的唯一指标（老路径上这段等待就卡在主循环里）。
	 */
	pf_close();
	{
		/* 纯解码吞吐：只看首帧到末帧，排除启动、收尾(tail)和写盘 */
		double active = t_last_rx - t_first_rx;
		double feed = t_last_q - t_first_q;
		double decode_busy = active - t_write_acc - t_tm_acc;

		printf("SPLIT read=%.3fs qbuf=%.3fs dq=%.3fs submit=%.3fs "
		       "poll=%.3fs pump=%.3fs sleep=%.3fs(%d) frames=%d\n",
		       t_rd_acc, t_qb_acc, t_dq_acc, t_sub_acc,
		       t_poll_acc, t_pump_acc, t_slp_acc, n_slp, got);
		printf("SPLIT2 per-frame: read=%.2fms dq=%.2fms sub=%.2fms "
		       "poll=%.2fms pump=%.2fms\n",
		       t_rd_acc * 1000.0 / (got_queued ? got_queued : 1),
		       t_dq_acc * 1000.0 / (got ? got : 1),
		       t_sub_acc * 1000.0 / (got ? got : 1),
		       t_poll_acc * 1000.0 / (got ? got : 1),
		       t_pump_acc * 1000.0 / (got ? got : 1));
		if (getenv("RDSPLIT") && n_rd)
			printf("RDSPLIT per-au: total=%.2fms compact=%.2fms(%d/%d) "
			       "read=%.3fms(%d) scan=%.2fms\n",
			       t_rd_acc * 1000.0 / n_rd,
			       t_cpt_acc * 1000.0 / n_rd, n_cpt, n_rd,
			       t_fil_acc * 1000.0 / (n_rd ? n_rd : 1), n_fil,
			       (t_rd_acc - t_cpt_acc - t_fil_acc) * 1000.0 / n_rd);
		if (getenv("RDSPLIT")) {
			int i;

			for (i = 0; i < 4; i++)
				if (n_hist[i])
					printf("RDSPLIT r=%d: n=%d %.2fms/call "
					       "scan=%zuB/call\n", i - 1,
					       n_hist[i],
					       t_hist[i] * 1000.0 / n_hist[i],
					       b_hist[i] / n_hist[i]);
		}
		printf("PHASE feed=%.3fs  active=%.3fs  tail=%.3fs  write=%.3fs  eos=%d\n",
		       feed, active, wall - active - (t_first_rx - t0),
		       t_write_acc, eos_seen);
		printf("PERF decode=%.2f fps (%d frames / %.3fs)", 
		       active > 0 ? (got - 1) / active : 0.0, got - 1, active);
		if (t_tm_acc > 0.001)
			printf("PHASE tm = %.3fs (%.2f ms/frame)\n",
			       t_tm_acc, t_tm_acc * 1000.0 / (got > 0 ? got : 1));
		if (t_write_acc > 0.001)
			printf("  decode-only=%.2f fps (minus write %.3fs)",
			       decode_busy > 0 ? (got - 1) / decode_busy : 0.0,
			       t_write_acc);
		printf("\n");
		printf("PERF feed=%.2f fps (%d AUs / %.3fs)  wall=%.3fs  e2e=%.2f fps  bitstream=%.2f MB/s\n",
		       feed > 0 ? got_queued / feed : 0.0, got_queued, feed, wall,
		       wall > 0 ? got / wall : 0.0,
		       wall > 0 ? g_stream_bytes / wall / 1e6 : 0.0);
	}
	/* 退出也走同一条关闭路径（幂等）：停流、作废在飞的帧、关 dmabuf、
	 * 拆队列、close(fd)。硬复位不做——正常退出不该动硬件。 */
	vdec_close(0);
	/* 退出把控制台还回去：DRM master 释放后 fbcon 有时仍停在
	 * FB_BLANK_POWERDOWN（屏黑但 CRTC 是开的），这里主动解黑。
	 */
	{
		int bf = open("/sys/class/graphics/fb0/blank", O_WRONLY);

		if (bf >= 0) {
			if (write(bf, "0", 1) < 0) { /* 忽略 */ }
			close(bf);
		}
	}
	/* 3 = 上游提前死（片尾被截断），壳据此就地重连；1（die）留给参数错误 */
	if (upstream_dead)
		return 3;
	return got > 0 ? 0 : 2;
}

/* render_gl.c —— Renderer 后端 B：EGL/GBM + GLES3（dmabuf 当纹理，shader 里做色调映射）
 *
 * 也是薄适配层：绘制全在 glout.c。这个后端的性格和 drm 后端不同，接口下面
 * 如实体现，不做假同步：
 *   同步 —— glout_frame 返回时已经 eglSwapBuffers，帧确实交给显示了，
 *           所以完成反馈就地触发（owner 立刻可回收），pump/wait_shown 空转。
 *   有运算 —— HDR→SDR 在片元里做，因此声明 RENDER_CAP_HDR，播放器不再
 *           在 CPU 上跑 tm_apply。
 *
 * 没编 GL（-DHAVE_GLOUT 缺席）时 probe() 返回 0：这个后端只是"不存在"，
 * 不影响二进制里另一个后端可用。
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "render.h"
#include "csig.h"		/* g_cm：VUI 的 sample aspect ratio（弱符号，独立链接也安全） */

#ifdef HAVE_GLOUT
void glout_set_drm_fd(int fd);
int  glout_init(unsigned sw, unsigned sh);
void glout_set_par(unsigned num, unsigned den);
void glout_set_fps(double fps);
/* v4l2hevc.c 里的播放配速（=片源帧率）。弱符号：gl-selftest 单独链接时
 * 没有它，取地址判断即可，不影响自测。 */
extern double g_play_fps __attribute__((weak));
int  glout_frame(int fd_y, int fd_c, unsigned w, unsigned h,
		 unsigned ypitch, unsigned cpitch);
int  glout_repaint(void);
void glout_flush_pending(void);		/* 流水里那帧强制交出去 */
void glout_reset(void);
void glout_perf_print(void);
void glout_stats(double *draw_sum, double *draw_max, double *swap_sum,
		 unsigned *frames);
void glout_present_stats(long *sub, unsigned *shown, long *drops, int *master);
void glout_mode_info(unsigned *dw, unsigned *dh, unsigned *refresh);
#endif

/* 和 v4l2hevc.c 的 now_s() 同一个时钟域，只为本文件记上屏时刻 */
static double gl_now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

struct gl_priv {
	int dfd;
	/* glout 的流水把上屏推迟了一帧，owner 也得跟着推迟一帧再还：
	 * 那一帧的 GPU 采样还没确认读完，提前 QBUF 回 vdec 就是让它往
	 * GPU 正在读的 dmabuf 里写新图 —— 花屏/撕裂，而且不报错。
	 */
	void *pend_owner;
	double pend_pts;
	unsigned pend_latch;
	int have_pend;
	unsigned sw, sh;
	unsigned frames, latch, subs;	/* frames=真上屏；subs=提交尝试 */
	double draw_sum, draw_max, swap_sum;
	double t_first, t_last;
};

#ifdef HAVE_GLOUT

static int gl_probe(void)
{
	return 1;
}

static int gl_init(struct renderer *r, unsigned sw, unsigned sh)
{
	struct gl_priv *p = calloc(1, sizeof(*p));
	const char *dev = getenv("DRMDEV") ? getenv("DRMDEV") : "/dev/dri/card0";

	if (!p)
		return -1;
	p->dfd = open(dev, O_RDWR | O_CLOEXEC);
	if (p->dfd < 0) {
		printf("RENDER gl: open %s: %s\n", dev, strerror(errno));
		free(p);
		return -1;
	}
	glout_set_drm_fd(p->dfd);
	/* 刷新率匹配：片源 24p 就把屏切到 24Hz，别在 60Hz 上做 3:2 */
	glout_set_fps(&g_play_fps && g_play_fps > 1.0 ? g_play_fps :
		      (getenv("FPS") ? atof(getenv("FPS")) : 24.0));
	/* 非方形像素的源（720x576 SAR 16:15 那类）靠它算对黑边；VUI 还没到就
	 * 先按 1:1，gl_submit 每帧会再刷一次。 */
	glout_set_par(g_cm.sar_num > 0 ? (unsigned)g_cm.sar_num : 1u,
		      g_cm.sar_den > 0 ? (unsigned)g_cm.sar_den : 1u);
	if (glout_init(sw, sh) < 0) {
		close(p->dfd);
		free(p);
		return -1;
	}
	p->sw = sw;
	p->sh = sh;
	r->priv = p;
	return 0;
}

static int gl_submit(struct renderer *r, const int fd[2], unsigned w, unsigned h,
		     unsigned ypitch, unsigned cpitch, double pts, void *owner)
{
	struct gl_priv *p = r->priv;

	(void)pts;
	extern int glout_pipe_on(void);
	/* VUI 常在第一帧之后才解析出来，所以每帧同步一次（只写一个 double） */
	glout_set_par(g_cm.sar_num > 0 ? (unsigned)g_cm.sar_num : 1u,
		      g_cm.sar_den > 0 ? (unsigned)g_cm.sar_den : 1u);
	if (!p->frames && !p->subs)
		p->t_first = gl_now();
	p->subs++;
	if (glout_frame(fd[0], fd[1], w, h, ypitch, cpitch) < 0) {
		/* 没画上去：owner 留在调用方，它自己回收。
		 * 时间戳前面已经打过 —— 否则 shown=0 时 t_first/t_last 都是 0，
		 * elapsed 变 0.00s，看上去像"一帧都没提交"。 */
		p->t_last = gl_now();
		return -1;
	}
	p->t_last = gl_now();
	p->frames++;
	p->latch++;
	/* glout_frame 这次交出去的是**上一帧**（它的 GPU 活在这一刻已确认
	 * 完成），所以还回去的也是上一帧的 owner。顺序因此自然对齐：
	 * 上屏和 owner 回收永远是同一张画面，慢环量到的音频位置不错位。
	 *
	 * 只有流水真开着才这么延后。流水关着的盒子（EGL native fence 可用
	 * 的 121/123）里 glout_frame 是阻塞到 flip 的，本帧上去就已经完成，
	 * 再延后一帧等于白白多发一张 busy 的 capbuf —— 那是对它们的行为
	 * 改变，不是优化。 */
	if (r->done && glout_pipe_on()) {
		if (p->have_pend)
			r->done(r->done_ctx, p->pend_owner, p->pend_pts,
				p->pend_latch, RENDER_SHOWN);
		p->pend_owner = owner;
		p->pend_pts = pts;
		p->pend_latch = p->latch;
		p->have_pend = 1;
	} else if (r->done) {
		r->done(r->done_ctx, owner, pts, p->latch, RENDER_SHOWN);
	}
	return 1;			/* 返回即已交出一帧（差一帧是流水的代价） */
}

static int gl_pump(struct renderer *r, int timeout_ms)
{
	(void)r;
	(void)timeout_ms;
	return 0;			/* 同步后端没有队列可推 */
}

/* 没有下一帧来接力时的收尾：把流水里那帧交上屏，再还它的 owner。
 * 不这么做，最后一帧永远上不了屏，那个 capbuf 也永远卡在 busy。
 */
static void gl_drain(struct renderer *r, int status)
{
	struct gl_priv *p = r->priv;

	if (!p || !p->have_pend)
		return;
	glout_flush_pending();
	if (r->done)
		r->done(r->done_ctx, p->pend_owner, p->pend_pts, p->pend_latch,
			status);
	p->have_pend = 0;
	p->pend_owner = NULL;
}

static int gl_repaint(struct renderer *r)
{
	(void)r;
	/* 暂停重画走的是 glout 的同步路径（它自己 flush 掉流水），
	 * owner 不用动：上次 submit 压着的那帧等下一次 submit 才还。 */
	return glout_repaint();
}

static int gl_flush(struct renderer *r)
{
	/* 先把压着的那帧还回去（g_drop_owners 期间 cap_recycle 不会真的
	 * QBUF，所以不会把旧会话的缓冲塞回新队列），再丢旧纹理。 */
	gl_drain(r, RENDER_ABORTED);
	glout_reset();			/* seek 后 fd 全换了，旧纹理丢掉 */
	return 0;
}

static int gl_wait_shown(struct renderer *r, int timeout_ms)
{
	(void)timeout_ms;
	/* EOS 前调用：流水里还压着最后一帧，这里把它交出去。 */
	gl_drain(r, RENDER_SHOWN);
	return 1;			/* 交完就没有在飞的帧了 */
}

static void gl_close(struct renderer *r)
{
	struct gl_priv *p = r->priv;

	if (!p)
		return;
	gl_drain(r, RENDER_ABORTED);	/* 统计要准：最后一帧也得交出去 */
	/* 收尾前把 GPU 完成时间/vblank miss/帧间隔/掉帧的分布打出来：
	 * 平均 fps 在这里毫无用处，卡顿和稳定低帧率是同一个平均数。 */
	glout_perf_print();
	/* GL/EGL 上下文留到进程退出：拆一遍在盒子上会闪一下黑屏 */
	if (p->dfd >= 0)
		close(p->dfd);
	free(p);
	r->priv = NULL;
}

static void gl_get_stats(struct renderer *r, struct render_stats *st)
{
	struct gl_priv *p = r->priv;
	unsigned frames = 0;

	long sub = 0, drops = 0;
	unsigned shown = 0;
	int master = 0;

	glout_stats(&p->draw_sum, &p->draw_max, &p->swap_sum, &frames);
	glout_present_stats(&sub, &shown, &drops, &master);
	/* 提交 ≠ 上屏：swap/SetCrtc 失败的帧也在 submitted 里，
	 * 只有 shown 才是真被扫描出去的。两个数分开报，否则
	 * 「解码流畅但屏幕不动」会被算成 100% 上屏。 */
	st->submitted = (int)sub;
	st->shown = (int)shown;
	st->dropped = (int)drops;
	st->master = master;
	p->frames = frames;
	st->sw = p->sw;
	st->sh = p->sh;
	glout_mode_info(&st->dw, &st->dh, &st->refresh);
	st->t_first = p->t_first;
	st->t_last = p->t_last;
	/* glout_stats 给的是秒（它自己按 now_s() 累计），字段名是 ms——
	 * 这里必须换算。不换算的话 1080p 两 pass 真实 17.9ms/帧会印成
	 * 「draw avg=0.02ms」，看着像 GPU 白干，实际是数错了。 */
	st->draw_ms_sum = p->draw_sum * 1000.0;
	st->draw_ms_max = p->draw_max * 1000.0;
	st->swap_ms_sum = p->swap_sum;
}

const struct render_ops render_ops_gl = {
	.name = "gl",
	.caps = RENDER_CAP_HDR,
	.probe = gl_probe,
	.init = gl_init,
	.submit = gl_submit,
	.pump = gl_pump,
	.flush = gl_flush,
	.wait_shown = gl_wait_shown,
	.close = gl_close,
	.stats = gl_get_stats,
	.repaint = gl_repaint,
};

#else /* !HAVE_GLOUT —— 后端不存在，但符号要在，auto 选择时直接跳过 */

static int gl_probe(void) { return 0; }
static int gl_init(struct renderer *r, unsigned sw, unsigned sh)
{
	(void)r; (void)sw; (void)sh;
	printf("RENDER gl: 这个二进制没编 GL 后端\n");
	return -1;
}
static int gl_submit(struct renderer *r, const int fd[2], unsigned w, unsigned h,
		     unsigned ypitch, unsigned cpitch, double pts, void *owner)
{
	(void)r; (void)fd; (void)w; (void)h; (void)ypitch; (void)cpitch;
	(void)pts; (void)owner;
	return -1;
}
static int gl_pump(struct renderer *r, int timeout_ms) { (void)r; (void)timeout_ms; return 0; }
static int gl_flush(struct renderer *r) { (void)r; return 0; }
static int gl_wait_shown(struct renderer *r, int timeout_ms) { (void)r; (void)timeout_ms; return 1; }
static void gl_close(struct renderer *r) { (void)r; }
static void gl_get_stats(struct renderer *r, struct render_stats *st) { (void)r; (void)st; }

const struct render_ops render_ops_gl = {
	.name = "gl",
	.caps = RENDER_CAP_HDR,
	.probe = gl_probe,
	.init = gl_init,
	.submit = gl_submit,
	.pump = gl_pump,
	.flush = gl_flush,
	.wait_shown = gl_wait_shown,
	.close = gl_close,
	.stats = gl_get_stats,
};

#endif /* HAVE_GLOUT */

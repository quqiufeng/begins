/*
 * sub.c — libass 字幕叠加（见 sub.h 的说明）
 *
 * 只做三件事：把字幕文件读进 ASS_Track、按 pts 渲染成一张 RGBA 位图、
 * 交给 glout 贴到视频矩形上。时间轴完全由调用方给（画面 pts），
 * 所以暂停/快进/丢帧天然对齐 —— 不自己计时，不碰音频。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <unistd.h>
#include <sys/stat.h>

#include <ass/ass.h>

#include "sub.h"

/* glout 的叠加入口（glout.c），坐标 = 片源像素。
 * 本机编译没有 glout.c（只有 drm 后端），这里给个 weak 空实现把链接补上；
 * 跨板编译时 glout.c 里的强定义会顶掉它。
 */
#pragma weak glout_sub
void glout_sub(const unsigned char *rgba, int w, int h, int x, int y,
	       unsigned long gen)
{
	(void)rgba; (void)w; (void)h; (void)x; (void)y; (void)gen;
}

static ASS_Library *g_lib;
static ASS_Renderer *g_ren;
static ASS_Track *g_trk;
static int g_sw, g_sh;		/* 片源分辨率 */
static int g_on = 1;
static unsigned long g_gen;	/* 内容版本号：变了才重传纹理 */
static unsigned char *g_px;	/* 合成缓冲（复用，不逐帧 malloc） */
static size_t g_cap;
static struct sub_bmp g_cur;	/* 当前该显示的位图（指向 g_px） */
static int g_lx, g_ly, g_lw, g_lh;	/* 上帧包围盒，用来判有没有挪位置 */
/* 字幕文件是 play.sh 后台抽的（NAS 上边抽边长），所以要盯着它长：
 * 变大了就重新 ass_read_file，抽完了自然就停在最终大小。
 */
static char *g_path;
static long long g_size;	/* 上次读到的文件大小 */
static double g_chk;		/* 下次 stat 的时间点（播放秒） */

/* libass 默认把日志打到 stderr，会插进 play.sh 的 stderr 日志里；
 * 只在 SUB_DEBUG=1 时转出来，级别压到 warning 以上。
 */
static void sub_msg(int level, const char *fmt, va_list va, void *data)
{
	(void)data;
	if (level > 4)		/* 4 = MSGL_WARN */
		return;
	if (!getenv("SUB_DEBUG"))
		return;
	fputs("SUB: ", stderr);
	vfprintf(stderr, fmt, va);
}

/* 「字幕这套东西要不要每帧跑」：给了路径就算 armed，哪怕文件还是空的。
 * 早先这里返回 track != NULL，而 NAS 片子的字幕是后台抽的、开播时文件还是
 * 0 字节，于是整场再也不调 sub_update —— 字幕永远出不来。 */
int sub_active(void)
{
	return g_path != NULL;
}

void sub_set_enabled(int on)
{
	g_on = on;
	if (!on) {
		/* 让 glout 立刻把字幕擦掉：交一张空图 */
		g_cur.rgba = NULL;
		g_cur.w = g_cur.h = 0;
		g_gen++;
		glout_sub(NULL, 0, 0, 0, 0, g_gen);
	} else {
		g_lw = g_lh = 0;	/* 强制按新状态重画一次 */
	}
}

int sub_enabled(void)
{
	return g_on;
}

void sub_close(void)
{
	if (g_trk) {
		ass_free_track(g_trk);
		g_trk = NULL;
	}
	if (g_ren) {
		ass_renderer_done(g_ren);
		g_ren = NULL;
	}
	if (g_lib) {
		ass_library_done(g_lib);
		g_lib = NULL;
	}
	free(g_px);
	g_px = NULL;
	g_cap = 0;
	free(g_path);
	g_path = NULL;
	g_size = 0;
	g_chk = 0;
	memset(&g_cur, 0, sizeof g_cur);
	g_lw = g_lh = 0;
}

int sub_open(const char *path, int sw, int sh, double scale)
{
	const char *fdir;

	if (!path || !*path || sw <= 0 || sh <= 0)
		return -1;
	sub_close();

	g_lib = ass_library_init();
	if (!g_lib)
		return -1;
	ass_set_message_cb(g_lib, sub_msg, NULL);
	/* mkv 里内嵌的字体（动漫字幕组常见）：抽出来直接用 */
	ass_set_extract_fonts(g_lib, 1);
	fdir = getenv("SUB_FONTS_DIR");
	if (fdir && *fdir)
		ass_set_fonts_dir(g_lib, fdir);

	g_ren = ass_renderer_init(g_lib);
	if (!g_ren) {
		sub_close();
		return -1;
	}
	g_sw = sw;
	g_sh = sh;
	ass_set_frame_size(g_ren, sw, sh);
	ass_set_storage_size(g_ren, sw, sh);
	if (scale > 0.0 && scale != 1.0)
		ass_set_font_scale(g_ren, scale);
	/* 第 4 个参数 dfp=1：读 fontconfig，按字形做字体回退 —— 中文靠它 */
	ass_set_fonts(g_ren, NULL, getenv("SUB_FONT") && *getenv("SUB_FONT")
					  ? getenv("SUB_FONT") : "sans-serif",
		      1, NULL, 1);

	g_path = strdup(path);
	if (!g_path) {
		sub_close();
		return -1;
	}
	{
		struct stat st;

		g_size = (stat(g_path, &st) == 0) ? (long long)st.st_size : 0;
	}
	g_trk = ass_read_file(g_lib, (char *)path, NULL);
	if (!g_trk && !getenv("SUB_DEBUG"))
		fprintf(stderr, "SUB: %s 还读不出字幕（文件 %lld 字节），边播边等\n",
			path, g_size);
	g_on = 1;
	g_lw = g_lh = 0;
	return 0;
}

/* 文件长大了就重读一遍。libass 一次只吃一份完整的 track，重读会丢掉
 * 正在做的淡入淡出动画 —— 换来的是「NAS 片子刚开播就有字幕」，
 * 抽完（大小不再变）之后就不再重读了。
 */
static void reload_if_grown(void)
{
	struct stat st;
	long long sz;
	ASS_Track *nt;

	if (stat(g_path, &st) != 0)
		return;
	sz = (long long)st.st_size;
	if (sz == g_size)
		return;
	g_size = sz;
	if (sz <= 0)
		return;
	nt = ass_read_file(g_lib, g_path, NULL);
	if (!nt)
		return;		/* 抽到一半的坏尾巴：下次再试 */
	if (g_trk)
		ass_free_track(g_trk);
	g_trk = nt;
	g_lw = g_lh = 0;	/* 强制重画一次 */
}

/* 把 ASS_Image 链合成成一张 RGBA 图。
 * 颜色布局实测（libass 0.17）：0xRRGGBBAA，低字节是**反相** alpha
 * （0 = 不透明，255 = 全透明，VSFilter 的老约定），bitmap 里是覆盖度。
 * 描边/阴影/字身三层可能重叠，用「alpha 取大」而不是 src-over：
 * 叠着乘两次会描边发黑，取大才对得上 VLC/mpv 的样子。
 */
static void compose(ASS_Image *im)
{
	int minx = 0x7fffffff, miny = 0x7fffffff, maxx = 0, maxy = 0;
	ASS_Image *p;
	size_t need;

	for (p = im; p; p = p->next) {
		if (!p->w || !p->h)
			continue;
		if (p->dst_x < minx) minx = p->dst_x;
		if (p->dst_y < miny) miny = p->dst_y;
		if (p->dst_x + p->w > maxx) maxx = p->dst_x + p->w;
		if (p->dst_y + p->h > maxy) maxy = p->dst_y + p->h;
	}
	if (maxx <= minx || maxy <= miny) {
		g_cur.rgba = NULL;
		g_cur.w = g_cur.h = 0;
		return;
	}
	/* 别画出片源画面外：老片源 720x480 配 PlayResY 1080 的字幕会溢出 */
	if (minx < 0) minx = 0;
	if (miny < 0) miny = 0;
	if (maxx > g_sw) maxx = g_sw;
	if (maxy > g_sh) maxy = g_sh;

	need = (size_t)(maxx - minx) * (size_t)(maxy - miny) * 4;
	if (need > g_cap) {
		unsigned char *np = realloc(g_px, need);

		if (!np) {
			g_cur.rgba = NULL;
			g_cur.w = g_cur.h = 0;
			return;
		}
		g_px = np;
		g_cap = need;
	}
	memset(g_px, 0, need);

	for (p = im; p; p = p->next) {
		int a_op = 255 - (int)(p->color & 0xff);	/* 反相 alpha */
		unsigned r = (p->color >> 24) & 0xff;
		unsigned g = (p->color >> 16) & 0xff;
		unsigned b = (p->color >> 8) & 0xff;
		int y, x;

		if (!p->w || !p->h || !a_op)
			continue;
		for (y = 0; y < p->h; y++) {
			int dy = p->dst_y + y - miny;

			if (dy < 0 || dy >= maxy - miny)
				continue;
			const unsigned char *src = p->bitmap + (size_t)y * p->stride;
			unsigned char *dst = g_px +
				((size_t)dy * (maxx - minx)) * 4;

			for (x = 0; x < p->w; x++) {
				int dx = p->dst_x + x - minx;
				int cov = src[x];
				int a;

				if (!cov || dx < 0 || dx >= maxx - minx)
					continue;
				a = cov * a_op / 255;
				if (a <= dst[dx * 4 + 3])
					continue;
				dst[dx * 4 + 0] = (unsigned char)r;
				dst[dx * 4 + 1] = (unsigned char)g;
				dst[dx * 4 + 2] = (unsigned char)b;
				dst[dx * 4 + 3] = (unsigned char)a;
			}
		}
	}
	g_lx = minx;
	g_ly = miny;
	g_lw = maxx - minx;
	g_lh = maxy - miny;
	g_cur.rgba = g_px;
	g_cur.w = g_lw;
	g_cur.h = g_lh;
	g_cur.x = minx;
	g_cur.y = miny;
}

void sub_update(double t)
{
	long long ms;
	ASS_Image *im;
	int chg = 0;

	if (!g_on || !g_path)
		return;
	ms = (long long)(t * 1000.0 + (t < 0 ? -0.5 : 0.5));
	/* 每 1 秒看一次字幕文件长没长（stat 而已，不贵）。
	 * t 后退（快进/回退）时立刻查一次，免得等。 */
	if (t >= g_chk) {
		g_chk = t + 1.0;
		reload_if_grown();
	}
	if (!g_trk)
		return;
	im = ass_render_frame(g_ren, g_trk, ms, &chg);
	if (getenv("SUB_DEBUG")) {
		static long k;
		int cnt = 0;
		ASS_Image *q;

		for (q = im; q; q = q->next) cnt++;
		if (k++ % 24 == 0 || (im && cnt))
			fprintf(stderr, "SUBD: t=%.3f chg=%d n=%d cur=%dx%d\n",
				t, chg, cnt, g_cur.w, g_cur.h);
	}
	if (!chg && g_cur.w) {	/* 内容没变：沿用上一张，不重传纹理 */
		glout_sub(g_cur.rgba, g_cur.w, g_cur.h, g_cur.x, g_cur.y, g_gen);
		return;
	}
	if (!im) {
		if (g_cur.w) {	/* 这句字幕刚结束 */
			g_cur.rgba = NULL;
			g_cur.w = g_cur.h = 0;
			g_gen++;
			glout_sub(NULL, 0, 0, 0, 0, g_gen);
		}
		return;
	}
	compose(im);
	g_gen++;
	glout_sub(g_cur.rgba, g_cur.w, g_cur.h, g_cur.x, g_cur.y, g_gen);
}

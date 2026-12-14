/* osd.c —— 一行屏幕提示：状态 + 位图字体烘焙
 *
 * 字体是编译期烘进二进制的 1bpp 位图（osd_font.inc，见 gen-osd-font.py）：
 * 盒子上没有 freetype，也不值得为一行提示加运行期依赖。
 */
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "osd.h"

struct osd_glyph {
	unsigned int cp;	/* Unicode 码点 */
	unsigned short adv;	/* 步进宽度 */
	unsigned short h;	/* 位图行数（所有字形同高） */
	unsigned int off;	/* 位偏移（字节对齐） */
};

#include "osd_font.inc"

#define PAD_X	30		/* 底条内边距 */
#define PAD_Y	14
#define TEXT_MAX 96

static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
static char text[TEXT_MAX];
static double until;		/* 到期时刻（CLOCK_MONOTONIC） */
static unsigned gen;
static int dirty;		/* 有内容变化，等渲染方取走 */
static int was_active;

/* ---------- 菜单状态（快进/后退档位）----------
 * 单独一份，不挤 text[]：单行提示是「事件」（音量、暂停）随说随消，
 * 菜单是「会话」，要一直挂着等用户按键——两者到期语义完全不同。
 */
#define MENU_MAX 6
static int m_on;
static char m_title[TEXT_MAX];
static char m_items[MENU_MAX][TEXT_MAX];
static int m_n, m_sel;
static double m_until;

static double now_s(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

void osd_show(double dur, const char *fmt, ...)
{
	va_list ap;
	char buf[TEXT_MAX];

	va_start(ap, fmt);
	vsnprintf(buf, sizeof buf, fmt, ap);
	va_end(ap);

	pthread_mutex_lock(&lk);
	if (strcmp(text, buf)) {
		snprintf(text, sizeof text, "%s", buf);
		gen++;
	}
	until = dur > 0 ? now_s() + dur : 1e18;
	dirty = 1;
	pthread_mutex_unlock(&lk);
}

void osd_clear(void)
{
	pthread_mutex_lock(&lk);
	if (text[0]) {
		text[0] = 0;
		gen++;
		dirty = 1;
	}
	pthread_mutex_unlock(&lk);
}

/* ---------- 菜单 ----------
 * 与单行提示共用一套字形和一块纹理；渲染时菜单优先。到期由 osd_rgba()
 * 自己判（没有独立线程），所以 m_on 只是「用户还没取消」的意愿位，
 * 真正的可见性 = m_on && now_s() < m_until。
 */
void osd_menu_show(const char *title, const char *const *items, int n, int sel)
{
	int i;

	if (n <= 0 || n > MENU_MAX)
		return;
	if (sel < 0) sel = 0;
	if (sel >= n) sel = n - 1;

	pthread_mutex_lock(&lk);
	snprintf(m_title, sizeof m_title, "%s", title ? title : "");
	for (i = 0; i < n; i++)
		snprintf(m_items[i], sizeof m_items[i], "%s",
			 items[i] ? items[i] : "");
	m_n = n;
	m_sel = sel;
	m_on = 1;
	/* 菜单不自动消失得太快：用户要看、要按上下、要确认，12s 够用；
	 * 真按错了还有「返回」键取消。 */
	m_until = now_s() + 12.0;
	gen++;
	dirty = 1;
	pthread_mutex_unlock(&lk);
}

/* 上下键只移动高亮：内容变了（gen++）但到期时间不动——否则按住下键
 * 一路选，菜单会被自己刷新到永不过期，或者反过来提前消失。 */
void osd_menu_sel(int sel)
{
	pthread_mutex_lock(&lk);
	if (m_on && sel >= 0 && sel < m_n && sel != m_sel) {
		m_sel = sel;
		gen++;
		dirty = 1;
	}
	pthread_mutex_unlock(&lk);
}

void osd_menu_close(void)
{
	pthread_mutex_lock(&lk);
	if (m_on) {
		m_on = 0;
		m_n = 0;
		gen++;
		dirty = 1;
	}
	pthread_mutex_unlock(&lk);
}

static int menu_visible(void)
{
	return m_on && m_n > 0 && now_s() < m_until;
}

int osd_menu_active(void)
{
	int a;

	pthread_mutex_lock(&lk);
	a = menu_visible();
	pthread_mutex_unlock(&lk);
	return a;
}

int osd_menu_sel_now(void)
{
	int s;

	pthread_mutex_lock(&lk);
	s = menu_visible() ? m_sel : -1;
	pthread_mutex_unlock(&lk);
	return s;
}

int osd_active(void)
{
	int a;

	pthread_mutex_lock(&lk);
	a = menu_visible() || (text[0] && now_s() < until);
	pthread_mutex_unlock(&lk);
	return a;
}

unsigned osd_gen(void)
{
	unsigned g;

	pthread_mutex_lock(&lk);
	g = gen;
	pthread_mutex_unlock(&lk);
	return g;
}

/* 出现一次、到期一次，各让屏幕重画一遍（暂停时没有新帧，就靠这个把提示
 * 画上去/擦掉，否则冻住的那帧会把提示永远挂在屏幕上） */
int osd_poll_dirty(void)
{
	int d = 0, act;

	pthread_mutex_lock(&lk);
	act = menu_visible() || (text[0] && now_s() < until);
	if (dirty) {
		dirty = 0;
		d = 1;
	} else if (was_active && !act) {
		d = 1;
	}
	was_active = act;
	pthread_mutex_unlock(&lk);
	return d;
}

/* UTF-8 → 码点，返回字节数（坏字节按 1 跳） */
static int utf8_next(const unsigned char *s, unsigned int *cp)
{
	if (s[0] < 0x80) { *cp = s[0]; return 1; }
	if ((s[0] & 0xE0) == 0xC0 && s[1]) {
		*cp = ((unsigned)s[0] & 0x1F) << 6 | (s[1] & 0x3F);
		return 2;
	}
	if ((s[0] & 0xF0) == 0xE0 && s[1] && s[2]) {
		*cp = ((unsigned)s[0] & 0x0F) << 12 |
		      ((unsigned)s[1] & 0x3F) << 6 | (s[2] & 0x3F);
		return 3;
	}
	*cp = '?';
	return 1;
}

static const struct osd_glyph *find(unsigned int cp)
{
	int lo = 0, hi = (int)OSD_NGLYPH - 1;

	while (lo <= hi) {		/* 表按码点升序，二分 */
		int mid = (lo + hi) / 2;

		if (osd_glyphs[mid].cp == cp) return &osd_glyphs[mid];
		if (osd_glyphs[mid].cp < cp) lo = mid + 1;
		else hi = mid - 1;
	}
	return NULL;
}

static int bit(unsigned int off)
{
	return (osd_bits[off >> 3] >> (7 - (off & 7))) & 1;
}

/* 一行字的像素宽（字形步进之和）：字宽不同（数字窄、汉字满格），
 * 不能按字符数算。 */
static int line_w(const char *str)
{
	const unsigned char *s = (const unsigned char *)str;
	int tw = 0;

	while (*s) {
		unsigned int cp;
		const struct osd_glyph *g;

		s += utf8_next(s, &cp);
		g = find(cp);
		if (g) tw += g->adv;
	}
	return tw;
}

/* 把一行字画到 (x0,y0) 位置，颜色 cr,cg,cb；越界自动裁。 */
static void blit_line(unsigned char *px, int W, int H, int x0, int y0,
		      const char *str, unsigned char cr, unsigned char cg,
		      unsigned char cb)
{
	const unsigned char *s = (const unsigned char *)str;
	int cx = x0;

	while (*s) {
		unsigned int cp;
		const struct osd_glyph *g;

		s += utf8_next(s, &cp);
		g = find(cp);
		if (!g) continue;
		for (int y = 0; y < OSD_FONT_H; y++) {
			int py = y0 + y;

			if (py < 0 || py >= H) continue;
			for (int x = 0; x < g->adv; x++) {
				unsigned char *p;
				int pxx = cx + x;

				if (pxx < 0 || pxx >= W) continue;
				if (!bit(g->off + (unsigned)y * g->adv + x))
					continue;
				p = px + ((size_t)py * W + pxx) * 4;
				p[0] = cr;
				p[1] = cg;
				p[2] = cb;
				p[3] = 255;
			}
		}
		cx += g->adv;
	}
}

#define LINE_GAP 14		/* 菜单行距 */
#define MENU_BAR_PAD 8		/* 高亮条上下外扩 */

unsigned char *osd_rgba(int *w, int *h)
{
	/* 菜单最多 MENU_MAX 项 + 标题一行；单行提示只占第 0 行 */
	char lines[MENU_MAX + 1][TEXT_MAX + 8];
	int nlines = 0, sel = -1, is_menu = 0;
	int lw_max = 0, line_h, W, H;
	unsigned char *px;

	pthread_mutex_lock(&lk);
	if (menu_visible()) {
		is_menu = 1;
		if (m_title[0]) {
			snprintf(lines[nlines], sizeof lines[0], "%s",
				 m_title);
			nlines++;
		}
		for (int i = 0; i < m_n && nlines < MENU_MAX + 1; i++) {
			/* 选中项用 "> " 前缀标记：字形表里 ASCII 是齐的，
			 * 靠它指路不依赖任何额外符号。 */
			snprintf(lines[nlines], sizeof lines[0], "%s%.*s",
				 i == m_sel ? "> " : "  ",
				 (int)(sizeof lines[0] - 3), m_items[i]);
			if (i == m_sel) sel = nlines;
			nlines++;
		}
	} else if (text[0] && now_s() < until) {
		snprintf(lines[0], sizeof lines[0], "%s", text);
		nlines = 1;
	}
	pthread_mutex_unlock(&lk);

	if (nlines <= 0)
		return NULL;

	for (int i = 0; i < nlines; i++) {
		int lw = line_w(lines[i]);

		if (lw > lw_max) lw_max = lw;
	}
	if (lw_max <= 0)
		return NULL;

	line_h = is_menu ? OSD_FONT_H + LINE_GAP : OSD_FONT_H;
	W = lw_max + 2 * PAD_X;
	H = nlines * line_h + 2 * PAD_Y;
	px = calloc(1, (size_t)W * H * 4);
	if (!px)
		return NULL;

	/* 底条 + 白字。1bpp 烘焙，边缘没有灰度：40px 字在 1080p 上是清楚的，
	 * 花更多字节换抗锯齿是下一版的事。菜单比单行提示更不透明一点，
	 * 压在画面上要读得清。 */
	for (int y = 0; y < H; y++)
		for (int x = 0; x < W; x++) {
			unsigned char *p = px + ((size_t)y * W + x) * 4;

			p[0] = p[1] = p[2] = 0;
			p[3] = is_menu ? 200 : 150;
		}

	/* 选中行高亮条：先刷底，再把字压上去，字始终白字（高亮条是蓝的，
	 * 白字对比够；用黑字得给每个字形换色，没必要）。 */
	if (sel >= 0) {
		int ytop = PAD_Y + sel * line_h - MENU_BAR_PAD;
		int ybot = PAD_Y + sel * line_h + OSD_FONT_H + MENU_BAR_PAD;

		if (ytop < 0) ytop = 0;
		if (ybot > H) ybot = H;
		for (int y = ytop; y < ybot; y++)
			for (int x = 4; x < W - 4; x++) {
				unsigned char *p = px + ((size_t)y * W + x) * 4;

				p[0] = 40;
				p[1] = 120;
				p[2] = 230;
				p[3] = 230;
			}
	}

	for (int i = 0; i < nlines; i++)
		blit_line(px, W, H, PAD_X, PAD_Y + i * line_h, lines[i],
			  255, 255, 255);

	*w = W;
	*h = H;
	return px;
}

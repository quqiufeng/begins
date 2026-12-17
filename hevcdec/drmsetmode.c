/* drm-setmode —— 列出/切换 HDMI 显示模式（display-adapt / direct-env.sh 用的那个工具）
 *
 *   drm-setmode --list        列出连接器模式表：每行 "连接器 宽x高@刷新 [标记]"
 *                             标记 [preferred] / [current]
 *   drm-setmode 1920x1080     切到该尺寸（不给刷新：首选 > 60Hz > 最高刷新）
 *   drm-setmode 1920x1080@60  指定刷新（±2Hz 容差，59.94 也能命中）
 *
 * 为什么要有它：盒上一直只有 /usr/local/bin/drm-setmode 的调用点，没有二进制
 * （display-adapt / direct-env.sh 因此都成了空转）。这里用 legacy SetCrtc +
 * dumb fb 实现（meson 的 atomic modeset 带 ALLOW_MODESET 会 EINVAL，见
 * atomicms.c；legacy SetCrtc 是 glout/播放器一直在走的那条路）。
 *
 * 注意：SetCrtc 设完退出后，CRTC 仍引用着那张 fb（framebuffer 持 GEM 引用），
 * 模式保持；桌面/播放器随后自己再画。所以不需要常驻进程。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/mman.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

static const char *dev_path(void)
{
	const char *e = getenv("DRM_DEV");

	return (e && *e) ? e : "/dev/dri/card0";
}

static const char *conn_type_name(uint32_t t)
{
	const char *n = drmModeGetConnectorTypeName(t);

	return n ? n : "conn";
}

/* 挑连接器：优先 status=connected 且有模式表的；否则任何有模式表的 */
static drmModeConnector *pick_conn(int fd, drmModeRes *res)
{
	drmModeConnector *best = NULL;
	int i;

	for (i = 0; i < res->count_connectors; i++) {
		drmModeConnector *c = drmModeGetConnector(fd, res->connectors[i]);

		if (!c)
			continue;
		if (c->count_modes <= 0) {
			drmModeFreeConnector(c);
			continue;
		}
		if (c->connection == DRM_MODE_CONNECTED) {
			if (best)
				drmModeFreeConnector(best);
			return c;
		}
		if (!best)
			best = c;
		else
			drmModeFreeConnector(c);
	}
	return best;
}

static void fmt_mode(const drmModeModeInfo *m, char *out, size_t cap)
{
	if (m->vrefresh)
		snprintf(out, cap, "%ux%u@%u", m->hdisplay, m->vdisplay,
			 m->vrefresh);
	else
		snprintf(out, cap, "%ux%u", m->hdisplay, m->vdisplay);
}

static int do_list(int fd)
{
	drmModeRes *res = drmModeGetResources(fd);
	drmModeConnector *c;
	int i, has_cur = 0;
	drmModeModeInfo cur;
	char name[64];

	if (!res) {
		fprintf(stderr, "drm-setmode: getresources: %s\n",
			strerror(errno));
		return 1;
	}
	c = pick_conn(fd, res);
	if (!c) {
		fprintf(stderr, "drm-setmode: 没有带模式表的连接器\n");
		drmModeFreeResources(res);
		return 1;
	}
	memset(&cur, 0, sizeof(cur));
	for (i = 0; i < res->count_crtcs && !has_cur; i++) {
		drmModeCrtc *cr = drmModeGetCrtc(fd, res->crtcs[i]);

		if (cr && cr->mode_valid && cr->mode.hdisplay) {
			cur = cr->mode;
			has_cur = 1;
		}
		if (cr)
			drmModeFreeCrtc(cr);
	}
	snprintf(name, sizeof(name), "%s-%u", conn_type_name(c->connector_type),
		 c->connector_type_id);
	for (i = 0; i < c->count_modes; i++) {
		char buf[32];
		const drmModeModeInfo *m = &c->modes[i];

		fmt_mode(m, buf, sizeof(buf));
		printf("%s %s", name, buf);
		if (has_cur && cur.hdisplay == m->hdisplay
		    && cur.vdisplay == m->vdisplay && cur.clock == m->clock)
			printf(" [current]");
		if (m->type & DRM_MODE_TYPE_PREFERRED)
			printf(" [preferred]");
		printf("\n");
	}
	drmModeFreeConnector(c);
	drmModeFreeResources(res);
	return 0;
}

static int do_set(int fd, const char *arg)
{
	unsigned w = 0, h = 0;
	int want_r = 0, i, best_score = 1 << 30;
	const char *at = strchr(arg, '@');
	drmModeRes *res;
	drmModeConnector *c;
	drmModeModeInfo *chosen = NULL;
	uint32_t crtc_id = 0, fb = 0;
	struct drm_mode_create_dumb cd;
	struct drm_mode_map_dumb md;
	void *map;

	if (sscanf(arg, "%ux%u", &w, &h) != 2 || !w || !h) {
		fprintf(stderr, "drm-setmode: 模式格式应为 宽x高[@刷新]: %s\n",
			arg);
		return 2;
	}
	if (at)
		want_r = atoi(at + 1);
	res = drmModeGetResources(fd);
	if (!res) {
		fprintf(stderr, "drm-setmode: getresources: %s\n",
			strerror(errno));
		return 1;
	}
	c = pick_conn(fd, res);
	if (!c) {
		fprintf(stderr, "drm-setmode: 找不到 HDMI 连接器/模式表\n");
		drmModeFreeResources(res);
		return 1;
	}
	for (i = 0; i < c->count_modes; i++) {
		drmModeModeInfo *m = &c->modes[i];
		int score;

		if (m->hdisplay != w || m->vdisplay != h)
			continue;
		if (want_r) {
			int d = abs((int)m->vrefresh - want_r);

			if (d > 2)
				continue;
			score = d * 100;
		} else {
			score = 0;
			if (m->vrefresh == 60)
				score -= 100;
			score -= (int)m->vrefresh;
		}
		if (m->type & DRM_MODE_TYPE_PREFERRED)
			score -= 1000;
		if (score < best_score) {
			best_score = score;
			chosen = m;
		}
	}
	if (!chosen) {
		fprintf(stderr, "drm-setmode: 模式表里没有 %s（%d 项）\n",
			arg, c->count_modes);
		drmModeFreeConnector(c);
		drmModeFreeResources(res);
		return 1;
	}
	if (c->encoder_id) {
		drmModeEncoder *e = drmModeGetEncoder(fd, c->encoder_id);

		if (e) {
			crtc_id = e->crtc_id;
			if (!crtc_id) {
				for (i = 0; i < res->count_crtcs; i++)
					if (e->possible_crtcs & (1 << i)) {
						crtc_id = res->crtcs[i];
						break;
					}
			}
			drmModeFreeEncoder(e);
		}
	}
	if (!crtc_id && res->count_crtcs > 0)
		crtc_id = res->crtcs[0];
	if (!crtc_id) {
		fprintf(stderr, "drm-setmode: 找不到可用 CRTC\n");
		drmModeFreeConnector(c);
		drmModeFreeResources(res);
		return 1;
	}
	/* dumb fb 尺寸必须等于模式尺寸，SetCrtc 之后它继续挂在 CRTC 上 */
	memset(&cd, 0, sizeof(cd));
	cd.width = chosen->hdisplay;
	cd.height = chosen->vdisplay;
	cd.bpp = 32;
	if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &cd)) {
		fprintf(stderr, "drm-setmode: create_dumb %ux%u: %s\n",
			cd.width, cd.height, strerror(errno));
		drmModeFreeConnector(c);
		drmModeFreeResources(res);
		return 1;
	}
	memset(&md, 0, sizeof(md));
	md.handle = cd.handle;
	if (!drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &md)) {
		map = mmap(NULL, cd.size, PROT_READ | PROT_WRITE, MAP_SHARED,
			   fd, md.offset);
		if (map != MAP_FAILED) {
			memset(map, 0, cd.size);
			munmap(map, cd.size);
		}
	}
	if (drmModeAddFB(fd, cd.width, cd.height, 24, 32, cd.pitch, cd.handle,
			 &fb)) {
		fprintf(stderr, "drm-setmode: addfb %ux%u: %s\n", cd.width,
			cd.height, strerror(errno));
		drmModeFreeConnector(c);
		drmModeFreeResources(res);
		return 1;
	}
	if (getenv("DRMSET_DEBUG"))
		fprintf(stderr, "dbg conn=%u crtc=%u fb=%u mode=%s clk=%d flags=0x%x\n",
			c->connector_id, crtc_id, fb, arg, chosen->clock, chosen->flags);
	int rc_set = drmModeSetCrtc(fd, crtc_id, fb, 0, 0, &c->connector_id, 1,
			   chosen);
	if (getenv("DRMSET_DEBUG")) {
		drmModeCrtc *cr = drmModeGetCrtc(fd, crtc_id);
		fprintf(stderr, "dbg SetCrtc=%d errno=%d; now crtc mode_valid=%d %dx%d clk=%d\n",
			rc_set, errno, cr ? cr->mode_valid : -1,
			cr ? cr->mode.hdisplay : 0, cr ? cr->mode.vdisplay : 0,
			cr ? cr->mode.clock : 0);
		if (cr) drmModeFreeCrtc(cr);
	}
	if (rc_set) {
		fprintf(stderr, "drm-setmode: SetCrtc %s: %s\n", arg,
			strerror(errno));
		drmModeFreeConnector(c);
		drmModeFreeResources(res);
		return 1;
	}
	printf("%s %ux%u@%u\n", conn_type_name(c->connector_type),
	       chosen->hdisplay, chosen->vdisplay, chosen->vrefresh);
	drmModeFreeConnector(c);
	drmModeFreeResources(res);
	return 0;
}

int main(int argc, char **argv)
{
	int fd, ret;

	if (argc <= 1 || !strcmp(argv[1], "-h") || !strcmp(argv[1], "--help")) {
		fprintf(stderr,
			"用法: %s --list | 宽x高[@刷新]\n", argv[0]);
		return argc <= 1 ? 2 : 0;
	}
	fd = open(dev_path(), O_RDWR | O_CLOEXEC);
	if (fd < 0) {
		fprintf(stderr, "drm-setmode: open %s: %s\n", dev_path(),
			strerror(errno));
		return 1;
	}
	if (!strcmp(argv[1], "--list")) {
		ret = do_list(fd);
	} else {
		ret = do_set(fd, argv[1]);
	}
	close(fd);
	return ret;
}

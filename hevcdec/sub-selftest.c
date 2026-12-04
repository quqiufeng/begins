/* sub-selftest — 离线验「字幕到底用哪个字体渲」
 *
 * 播放器里字幕位图是直接喂给 glout 的，没有「存一张看看」的路；这里编一个
 * 假后端（glout_sub 的替身），把 sub.c 同一份代码渲出来的一帧烘成 PPM，
 * 板子上跑一遍、拉回来放大看字形：改了缺字体替换 / SUB_FONT / SUB_LOOK
 * 之后不用起播也能确认效果。
 *
 *   make subselftest CROSS=1            # subselftest-aarch64
 *   ./subselftest-aarch64 x.ass 2.0 out.ppm    # t=2.0s 那帧
 *
 * 出来的图是「黑底 + 字幕」，大小 = 片源分辨率（默认 1920x1080）。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "sub.h"

static const char *g_out = "/tmp/subselftest";

void glout_sub(const unsigned char *rgba, int w, int h, int x, int y,
	       unsigned gen)
{
	static int n;
	char name[256];
	FILE *f;
	int i;

	if (!rgba || w <= 0 || h <= 0)
		return;
	snprintf(name, sizeof name, "%s.%d.ppm", g_out, ++n);
	f = fopen(name, "wb");
	if (!f) {
		fprintf(stderr, "写不了 %s\n", name);
		return;
	}
	fprintf(f, "P6\n%d %d\n255\n", w, h);
	for (i = 0; i < w * h; i++) {
		const unsigned char *p = rgba + i * 4;
		unsigned a = p[3], bg = 0;
		unsigned char px[3];

		px[0] = (unsigned char)((p[0] * a + bg * (255 - a)) / 255);
		px[1] = (unsigned char)((p[1] * a + bg * (255 - a)) / 255);
		px[2] = (unsigned char)((p[2] * a + bg * (255 - a)) / 255);
		fwrite(px, 1, 3, f);
	}
	fclose(f);
	printf("字幕位图 %dx%d @%d,%d -> %s（gen %u）\n", w, h, x, y, name, gen);
}

int main(int argc, char **argv)
{
	const char *ass;
	double t = 2.0, scale = 1.0;

	if (argc < 2) {
		fprintf(stderr, "用法: %s sub.ass [t] [out前缀] [字号倍率]\n", argv[0]);
		return 2;
	}
	ass = argv[1];
	if (argc > 2)
		t = atof(argv[2]);
	if (argc > 3)
		g_out = argv[3];
	if (argc > 4)
		scale = atof(argv[4]);

	if (sub_open(ass, 1920, 1080, scale) != 0) {
		fprintf(stderr, "sub_open 失败：%s\n", ass);
		return 1;
	}
	if (!sub_active()) {
		fprintf(stderr, "没有可用字幕轨：%s\n", ass);
		return 1;
	}
	sub_update(t);
	sub_close();
	return 0;
}

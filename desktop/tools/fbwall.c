/* fbwall — 把一张原始 BGRA 图铺到 framebuffer 上
 *
 * 用途：桌面/外部 app 释放 DRM master 的空档，屏幕停在最后一帧或开局命令行文本上。
 * 这里直接写 /dev/fb0，让"没人画"的时候看到的是壁纸。
 *
 * 关键坑（2026-12-17 实测）：DRM fbdev 模拟的 /dev/fb0 分辨率**不会跟着模式走**。
 * 123 上开机 fb0 停在 1024x768（yres_virtual 2304），drm-setmode 把 CRTC 切到
 * 2560x1440 之后 fb0 还是 1024x768（fbset 改不了，FBIOPUT_VSCREENINFO 返回 EINVAL）。
 * 于是 fb0 里那张 1024x768 的图会被 CRTC 非等比拉伸到 2560x1440 —— 壁纸就"变形"了：
 * 等比缩放 + 黑边写进去，屏幕上看到的是压扁 + 上下黑条。
 *
 * 所以这里不按 fb0 大小直接缩放，而是把 fb0 像素当成**屏幕像素的采样点**：
 *   fb 像素 (x,y) → 屏幕像素 sx = x*SW/fw, sy = y*SH/fh
 *   → 屏幕像素落在「等比居中」的壁纸矩形里吗？在就采样，不在就填黑
 * 屏幕分辨率 SW×SH 从 /sys/kernel/debug/dri/<n>/state 的 `mode: "WxH"` 读，
 * 读不到就退回 fb0 的 xres/yres（两者一致时行为与普通等比缩放完全相同）。
 *
 * 用法： fbwall <raw.bgra> <src_w> <src_h>
 *       fbwall /root/mecha.bgra 2560 1440
 * 退出码：0 成功，1 打开/ioctl 失败，2 读图失败
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <glob.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <linux/fb.h>

#define FB "/dev/fb0"

/* 当前 CRTC 的扫描模式（宽高）。读不到返回 0。 */
static int screen_mode(long *sw, long *sh)
{
	glob_t g;
	if (glob("/sys/kernel/debug/dri/*/state", 0, NULL, &g) != 0) return 0;
	int ok = 0;
	for (size_t i = 0; i < g.gl_pathc && !ok; i++) {
		FILE *f = fopen(g.gl_pathv[i], "r");
		if (!f) continue;
		char line[512];
		while (fgets(line, sizeof line, f)) {
			char *m = strstr(line, "mode: \"");
			long w, h;
			if (m && sscanf(m + 7, "%ldx%ld", &w, &h) == 2 && w > 0 && h > 0) {
				*sw = w; *sh = h; ok = 1; break;
			}
		}
		fclose(f);
	}
	globfree(&g);
	return ok;
}

int main(int argc, char **argv)
{
	if (argc < 4) {
		fprintf(stderr, "usage: %s raw.bgra src_w src_h\n", argv[0]);
		return 1;
	}
	const char *path = argv[1];
	long sw = atol(argv[2]), sh = atol(argv[3]);
	if (sw <= 0 || sh <= 0) return 1;

	size_t need = (size_t)sw * (size_t)sh * 4;
	unsigned char *src = malloc(need);
	if (!src) return 2;
	FILE *f = fopen(path, "rb");
	if (!f) { perror(path); free(src); return 2; }
	if (fread(src, 1, need, f) != need) { fclose(f); free(src); return 2; }
	fclose(f);

	int fd = open(FB, O_RDWR);
	if (fd < 0) { perror(FB); free(src); return 1; }
	struct fb_var_screeninfo vi;
	struct fb_fix_screeninfo fi;
	if (ioctl(fd, FBIOGET_VSCREENINFO, &vi) < 0 ||
	    ioctl(fd, FBIOGET_FSCREENINFO, &fi) < 0) {
		perror("ioctl"); close(fd); free(src); return 1;
	}
	/* 只认可见分辨率：yres_virtual 通常是 3 倍（fbcon 三页滚动），
	   往 yres_virtual 里算把画面写到第二页，扫描出去的还是黑的第一页 */
	long fw = vi.xres;
	long fh = vi.yres;
	long stride = (long)fi.line_length;
	if (stride <= 0) stride = fw * 4;
	size_t vis = (size_t)stride * (size_t)fh;
	size_t map = (size_t)stride * (size_t)(vi.yres_virtual ? vi.yres_virtual : fh);

	unsigned char *fb = mmap(NULL, map, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (fb == MAP_FAILED) { perror("mmap"); close(fd); free(src); return 1; }

	/* 屏幕（CRTC）真正扫描出来的大小；fb0 与它不一致时要做预补偿 */
	long scw = fw, sch = fh;
	if (!vi.bits_per_pixel || vi.bits_per_pixel != 32) scw = fw; /* 其它 bpp 不做补偿 */
	screen_mode(&scw, &sch);

	/* 32bpp 且 fb0/屏幕/源三者一致：整块直拷（最快，也最不容易糊） */
	if (vi.bits_per_pixel == 32 && sw == fw && sh == fh && sw == scw && sh == sch &&
	    stride == sw * 4) {
		memcpy(fb, src, vis);
	} else {
		/* 屏幕坐标下的「等比居中」矩形：壁纸在屏上该占哪一块 */
		double sxr = (double)scw / (double)sw, syr = (double)sch / (double)sh;
		double s = sxr < syr ? sxr : syr;
		double dw = (double)sw * s, dh = (double)sh * s;
		double ox = ((double)scw - dw) / 2.0, oy = ((double)sch - dh) / 2.0;
		/* fb 像素 → 屏幕像素的比例（fb0 被 CRTC 拉伸时 != 1） */
		double fx = (double)scw / (double)fw, fy = (double)sch / (double)fh;
		unsigned char zero[4] = { 0, 0, 0, 0 };
		for (long y = 0; y < fh; y++) {
			double sy = ((double)y + 0.5) * fy;
			unsigned char *dst = fb + (size_t)y * stride;
			for (long x = 0; x < fw; x++) {
				double sx = ((double)x + 0.5) * fx;
				const unsigned char *px = zero;
				if (sx >= ox && sx < ox + dw && sy >= oy && sy < oy + dh) {
					long sxx = (long)((sx - ox) / dw * (double)sw);
					long syy = (long)((sy - oy) / dh * (double)sh);
					if (sxx < 0) sxx = 0;
					if (sxx >= sw) sxx = sw - 1;
					if (syy < 0) syy = 0;
					if (syy >= sh) syy = sh - 1;
					px = src + ((size_t)syy * sw + (size_t)sxx) * 4;
				}
				memcpy(dst + (size_t)x * 4, px, 4);
			}
		}
	}
	msync(fb, vis, MS_SYNC);
	munmap(fb, map);
	close(fd);
	free(src);
	return 0;
}

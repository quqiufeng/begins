/*
 * sub.h — 字幕叠加（libass）
 *
 * 播放器只走一条路：抽出来的字幕文件（.ass/.ssa/.srt 都行，libass 自己认）
 * 按视频 PTS 渲染成一张带 alpha 的 RGBA 矩形，交给 glout 贴在视频矩形上。
 *
 * 为什么不在播放前用 ffmpeg 把字幕烧进去：
 *   1. 烧字幕要重编码整条视频，这颗 SoC 没有硬编，1080p 软编不到 24fps；
 *   2. 烧进去和时间轴绑死，暂停/快进都得重新来过，而字幕本来就该跟着 pts
 *      一帧一帧地取 —— libass 的 ass_render_frame() 天生就是这个语义。
 * 为什么不用 mpv/ffmpeg 的 osd：
 *   播放器没有 mpv，GL 后端就是个 shader；libass 是唯一纯渲染、不带播放器的
 * 选择，盒子自带的 libass.so.9 + fontconfig + 87 个字体已经够用。
 *
 * 坐标约定：sub_render() 出来的 x/y/w/h 都是**片源像素**，不是屏幕像素。
 * 屏幕上的位置 = 视频矩形（glout 的 dx/dy/dW/dH）按同一个比例缩放，所以
 * 「输出模式跟着片源走」「DPU 放大」这两种情况下字幕都跟画面一起缩放。
 */
#ifndef SUB_H
#define SUB_H

struct sub_bmp {
	unsigned char *rgba;	/* w*h*4，非预乘，alpha=覆盖度（255 不透明） */
	int w, h;		/* 位图尺寸（片源像素） */
	int x, y;		/* 在片源画面里的左上角 */
};

/* 打开字幕文件。sw/sh = 片源分辨率（libass 按它排版，字号才和画面成比例）。
 * scale > 0 时按比例放大字号（SUB_SCALE，默认 1.0）。
 * 文件当时是空的/还没写完**也算成功**：play.sh 在 NAS 片子是后台抽字幕的，
 * sub_update() 每秒 stat 一次，长大了自己重读。
 * 返回 0 成功，-1 失败（没路径/分辨率非法/init 不出来）。 */
int sub_open(const char *path, int sw, int sh, double scale);
void sub_close(void);

/* 有没有可用的字幕轨 */
int sub_active(void);

/* 开/关（遥控器字幕键）。关掉只是不再叠，不销毁 track。 */
void sub_set_enabled(int on);
int sub_enabled(void);

/* 按播放时间（秒，和画面同一个时间轴）取一帧并交给 glout。
 * 内容没变时不会重传纹理（libass 的 detect_change 给版本号）。 */
void sub_update(double t);

#endif

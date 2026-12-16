/* 进程内硬解（libavcodec + v4l2request / cedrus stateless HEVC）。
 *
 * 4K 唯一能走的零拷贝路：解码器直接吐 dmabuf，交给 glout 当纹理，
 * GPU 缩放到屏。中间任何一次「拷回 CPU」都会掉到 7fps（实测）。
 */
#ifndef AVDEC_H
#define AVDEC_H

#ifdef HAVE_AVDEC
/* 打开 + seek 到 ss 秒（ss<=0 从 0 开始）。返回 0 成功。 */
int avdec_open(const char *path, double ss);
/* 取下一帧：fd/off_y/off_c 指向解码器 dmabuf（NV12，Y/UV 同一 fd 两段）。
 * 返回 1=有帧 0=结束 -1=出错。fd 有效期至少到再取 32 帧。 */
int avdec_next(int *fd, unsigned *off_y, unsigned *off_c);
/* 利用帧间空档预读后续包到 deadline（秒，CLOCK_MONOTONIC）。 */
void avdec_prefetch(double deadline);
/* 就地跳（快进/后退用）：只在新位置重开 avformat，解码上下文与 dmabuf
 * 全部留着 —— 上屏的 DRM/GL 一个字节都不动，所以屏上停在旧帧，
 * 不会露出桌面残留。返回 0 成功。 */
int avdec_seek(double ss);
/* 当前帧的 pts（秒，已扣掉 seek 起点）。 */
double avdec_pts(void);
/* 当前帧的 stride（字节/行，NV12 两平面相同，cedrus 给的是 ALIGN(w)）。 */
unsigned avdec_pitch(void);
unsigned avdec_width(void);
unsigned avdec_height(void);
double avdec_fps(void);
void avdec_close(void);

#else
/* 没链 ffmpeg（本机 x86 构建）时的空实现：AVDEC= 这条路直接不可用，
 * 其余播放路径一行都不受影响。 */
static inline int avdec_open(const char *p, double s)
{ (void)p; (void)s; return -1; }
static inline int avdec_next(int *f, unsigned *y, unsigned *c)
{ (void)f; (void)y; (void)c; return -1; }
static inline void avdec_prefetch(double d) { (void)d; }
static inline int avdec_seek(double s) { (void)s; return -1; }
static inline double avdec_pts(void) { return 0; }
static inline unsigned avdec_pitch(void) { return 0; }
static inline unsigned avdec_width(void) { return 0; }
static inline unsigned avdec_height(void) { return 0; }
static inline double avdec_fps(void) { return 0; }
static inline void avdec_close(void) { }
#endif

#endif

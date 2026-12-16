/* avdec.c —— 进程内硬解：libavformat/libavcodec + v4l2request(cedrus stateless)
 * 直接把 dmabuf 递给上屏端，中途没有任何一次「拷回 CPU」或「拷到另一个
 * dma-buf」。4K 上 CPU 下载实测 7fps、CPU 缩放到 1080p 更慢（5.3fps），
 * 所以这条零拷贝链是 4K 唯一可行的路。
 *
 * 只用解码+解封装，不链 ffmpeg CLI，所以不需要 ffmpeg 进程、不需要管道、
 * 不需要 -hwaccel_output_format nv12 那些下载转换。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_drm.h>
#include <libavutil/imgutils.h>
#include <libavutil/pixdesc.h>
#include <libavutil/opt.h>

#include <unistd.h>
#include <time.h>

#include "avdec.h"

/* 保住最近 2 帧的 AVFrame：纹理是「按 fd 缓存」的，fd 一旦被 unref 关掉，
 * 池子里立刻会把这个号发出去，glout 的缓存就会指到别的 buffer 上（花屏）。
 * 只留可能还在 GPU 里飞的最近几帧，池子自己会复用，不涨内存。 */
#define KEEP 2

static AVFormatContext *fctx;
static AVCodecContext *cctx;
static AVBufferRef *hwdev;
static int vstream = -1;
static AVPacket *pkt;
static AVFrame *frame, *sw_frame;
static int draining;
static int eof;
static int bad_pkt;	/* 驱动 request 被内核判废而丢掉的包数 */
static int pkt_pending;	/* pkt 里有包还没送进解码器 */
static int io_err;	/* 连续读包出错次数 */
static double start_off;	/* seek 起点（秒），pts 减掉 */
static double cur_pts, vfps;
static unsigned vw, vh;
static AVFrame *keep[KEEP];
static int keep_n, keep_i;

/* ── 预读队列 ─────────────────────────────────────────────────────────
 * 片源平均码率只有 6.2 Mbps（盒子百兆网实测 ~10.7 MB/s），但动作场面会
 * 成串爆到 15~20 MB/s（JUL-085 10.5s 起连续几百帧 300~720 KB）：按需
 * 读包一旦撞上这段就得原地等网络，实测第 318 帧卡 2.9s，5 帧连丢 +
 * 之后音画永久错开 2.3s。解码/上屏每帧只花 3ms，33ms 周期里空着 ~30ms，
 * 拿这段空闲把后面的包先读进内存（默认上限 64MB，约 80s 的片），
 * 突发段就能靠缓冲吃掉。同线程做，不引入锁/seek 竞争：seek 时直接清队。
 */
#define PF_SLOTS 4096
static AVPacket *pf_q[PF_SLOTS];
static unsigned pf_head, pf_n;
static size_t pf_bytes, pf_cap;
static int pf_eof;
static double pf_now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static enum AVPixelFormat get_fmt(AVCodecContext *c, const enum AVPixelFormat *fmts)
{
	const enum AVPixelFormat *p;

	for (p = fmts; *p != AV_PIX_FMT_NONE; p++) {
		if (*p == AV_PIX_FMT_DRM_PRIME) {
			/* 把 hw device 挂上：解码器自己会抽 hw_frames_ctx */
			c->hw_device_ctx = av_buffer_ref(hwdev);
			return *p;
		}
	}
	fprintf(stderr, "AVDEC: 解码器没给 DRM_PRIME（第一个是 %s）\n",
		av_get_pix_fmt_name(*fmts));
	return fmts[0];
}

static double tb_sec(void)
{
	return av_q2d(fctx->streams[vstream]->time_base);
}

static void pf_clear(void)
{
	while (pf_n) {
		av_packet_free(&pf_q[pf_head]);
		pf_head = (pf_head + 1) % PF_SLOTS;
		pf_n--;
	}
	pf_head = 0;
	pf_bytes = 0;
}

static void avdec_free_ctx(void)
{
	pf_clear();
	pf_eof = 0;
	if (pkt) { av_packet_unref(pkt); av_packet_free(&pkt); }
	if (frame) av_frame_free(&frame);
	if (sw_frame) av_frame_free(&sw_frame);
	if (cctx) avcodec_free_context(&cctx);
	if (hwdev) av_buffer_unref(&hwdev);
	if (fctx) avformat_close_input(&fctx);
	vstream = -1;
}

int avdec_open(const char *path, double ss)
{
	const AVCodec *codec;
	AVDictionary *o = NULL;
	int r;
	int is_http = (strncmp(path, "http://", 7) == 0 ||
		       strncmp(path, "https://", 8) == 0);

	avformat_network_init();
	/* http 跟 ffmpeg CLI 那边（HTTP_OPT）对齐：没 rw_timeout 的话网络一
	 * 卡，avformat 就在 read 里睡死，控制口发来的快进/停止都拿不到回应；
	 * reconnect 让 NAS 慢半拍时不必整条链重开。 */
	if (is_http) {
		av_dict_set(&o, "rw_timeout", "15000000", 0);
		av_dict_set(&o, "reconnect", "1", 0);
		av_dict_set(&o, "reconnect_streamed", "1", 0);
		av_dict_set(&o, "reconnect_delay_max", "4", 0);
		/* 长连接：默认 multiple_requests=0，每次 Range 请求（moov 在尾
		 * 的 mp4 要「读头→跳尾读 moov→跳回 mdat」三次）都重新 TCP+认证
		 * 握手。起播 open_input 实测 4.6~5.7 s 里大头就是这几次往返。 */
		av_dict_set(&o, "multiple_requests", "1", 0);
	}
	if ((r = avformat_open_input(&fctx, path, NULL, &o)) < 0) {
		av_dict_free(&o);
		fprintf(stderr, "AVDEC: 打不开 %s: %s\n", path, av_err2str(r));
		return -1;
	}
	av_dict_free(&o);
	if ((r = avformat_find_stream_info(fctx, NULL)) < 0) {
		fprintf(stderr, "AVDEC: find_stream_info: %s\n", av_err2str(r));
		goto fail;
	}
	vstream = av_find_best_stream(fctx, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0);
	if (vstream < 0) {
		fprintf(stderr, "AVDEC: 没找到视频流\n");
		goto fail;
	}
	if ((r = av_hwdevice_ctx_create(&hwdev, AV_HWDEVICE_TYPE_V4L2REQUEST,
					NULL, NULL, 0)) < 0) {
		fprintf(stderr, "AVDEC: 建 v4l2request 设备失败: %s\n", av_err2str(r));
		goto fail;
	}
	cctx = avcodec_alloc_context3(codec);
	if (!cctx) goto fail;
	avcodec_parameters_to_context(cctx, fctx->streams[vstream]->codecpar);
	cctx->get_format = get_fmt;
	/* 单线程：cedrus 只有一个解码实例，多线程只会互相等 */
	cctx->thread_count = 1;
	/* cedrus 的 buffer pool 默认 4 块（4K NV12 每块 12.4MB），上屏后
	 * dmabuf 还在 GPU 里飞，keep 留 2 帧不还给解码器，够用且不涨内存。 */
	cctx->extra_hw_frames = 0;
	if ((r = avcodec_open2(cctx, codec, &o)) < 0) {
		av_dict_free(&o);
		fprintf(stderr, "AVDEC: avcodec_open2: %s\n", av_err2str(r));
		goto fail;
	}
	av_dict_free(&o);
	vw = cctx->width;
	vh = cctx->height;
	if (fctx->streams[vstream]->avg_frame_rate.num > 0) {
		double f = av_q2d(fctx->streams[vstream]->avg_frame_rate);

		if (f > 1 && f < 200) vfps = f;
	}
	if (vfps <= 0) {
		double f = av_q2d(fctx->streams[vstream]->r_frame_rate);

		vfps = (f > 1 && f < 200) ? f : 24.0;
	}
	pkt = av_packet_alloc();
	frame = av_frame_alloc();
	sw_frame = av_frame_alloc();
	if (!pkt || !frame || !sw_frame) goto fail;
	for (r = 0; r < KEEP; r++) {
		if (!keep[r]) keep[r] = av_frame_alloc();
		if (!keep[r]) goto fail;
	}
	draining = eof = bad_pkt = pkt_pending = io_err = 0;
	pf_clear();
	pf_eof = 0;
	pf_cap = 64u << 20;
	{
		const char *e = getenv("AVDEC_PF_MB");

		if (e && atoi(e) >= 0)
			pf_cap = (size_t)atoi(e) << 20;
	}
	start_off = 0;
	if (ss > 0) {
		int64_t ts = (int64_t)(ss / tb_sec());

		if (avformat_seek_file(fctx, vstream, INT64_MIN, ts,
				       INT64_MAX, 0) < 0)
			fprintf(stderr, "AVDEC: seek %.2fs 失败，从头播\n", ss);
		else
			start_off = ss;
		avcodec_flush_buffers(cctx);
	}
	printf("AVDEC: %s %ux%u @%.3ffps seek=%.2fs\n",
	       codec->name, vw, vh, vfps, start_off);
	return 0;
fail:
	av_dict_free(&o);
	avdec_free_ctx();
	return -1;
}

/* 就地跳：只在新位置重开 avformat + flush 解码器，别的什么都不动。
 * 以前快进是 play.sh 把整条链（含持 DRM master 的播放器）杀掉重开，
 * 中间 2~3 s 屏上没人画 —— scanout 上残留的是桌面那一帧，用户看到的
 * 就是「快进一下，画面先回到桌面再出现」。这条路 DRM/GL 一直活着，
 * 屏上停在旧帧，新位置第一帧到了直接盖上去。
 */
int avdec_seek(double ss)
{
	int64_t ts;
	int r;

	if (!fctx || !cctx)
		return -1;
	if (ss < 0)
		ss = 0;
	ts = (int64_t)(ss / tb_sec());
	/* 上一次读到片尾时 draining/eof 还立着：不清掉的话新位置一帧
	 * 都拿不到，直接当 EOF 退出（=用户一按快进就"播完了"）。 */
	draining = 0;
	eof = 0;
	bad_pkt = 0;	/* 换位置了，旧位置那次驱动失效不再代表现状 */
	pkt_pending = 0;
	io_err = 0;
	pf_clear();
	pf_eof = 0;
	if (pkt)
		av_packet_unref(pkt);
	r = avformat_seek_file(fctx, vstream, INT64_MIN, ts, INT64_MAX, 0);
	if (r < 0) {
		fprintf(stderr, "AVDEC: 就地 seek %.2fs 失败: %s\n",
			ss, av_err2str(r));
		return -1;
	}
	/* keep[] 里那两帧不 free：它们正挂着上屏的 dmabuf，free 等于把
	 * 还在扫的 buffer 还回解码器。留着，下一轮 keep_frame 轮转时自然收。 */
	avcodec_flush_buffers(cctx);
	start_off = ss;
	cur_pts = ss;
	fprintf(stderr, "AVDEC: 就地 seek=%.2fs（DRM/GL 未动）\n", ss);
	return 0;
}

static void keep_frame(AVFrame *f)
{
	AVFrame *cp = keep[keep_i];

	if (!cp) return;
	av_frame_unref(cp);	/* 只放引用，AVFrame 结构复用，不再每帧 alloc/free */
	av_frame_move_ref(cp, f);
	av_frame_unref(f);
	if (keep_n < KEEP) keep_n++;
	keep_i = (keep_i + 1) % KEEP;
}

/* 解出一帧物化成 DRM_PRIME 描述符 */
static int take(void)
{
	AVDRMFrameDescriptor *d;
	AVDRMObjectDescriptor *ob;
	int r;

	for (;;) {
		r = avcodec_receive_frame(cctx, frame);
		if (r == 0) {
			cur_pts = (frame->pts == AV_NOPTS_VALUE
				   ? cur_pts + 1.0 / vfps
				   : frame->pts * tb_sec()) - start_off;
			/* seek 落在关键帧上，前面的帧 pts < 目标：丢掉它们，
			 * 画面才真正从快进目标开始（音频那边 -ss 从目标起，
			 * 不丢就成了音画差一整个 GOP）。 */
			if (start_off > 0 && cur_pts < -0.001) {
				av_frame_unref(frame);
				continue;
			}
			break;
		}
		if (r == AVERROR_EOF) { eof = 1; return 0; }
		if (r != AVERROR(EAGAIN)) {
			fprintf(stderr, "AVDEC: receive_frame: %s\n",
				av_err2str(r));
			return -1;
		}
		/* 解码器要输入：取包 -> 送包 -> 再回来收 */
		if (!pkt_pending) {
			int e;

			if (draining) { eof = 1; return 0; }
			if (pf_n) {
				AVPacket *q = pf_q[pf_head];

				pf_q[pf_head] = NULL;
				pf_head = (pf_head + 1) % PF_SLOTS;
				pf_n--;
				pf_bytes -= (size_t)q->size;
				av_packet_unref(pkt);
				av_packet_move_ref(pkt, q);
				av_packet_free(&q);
				io_err = 0;
				pkt_pending = 1;
				goto send_it;
			}
			if (pf_eof) {
				draining = 1;
				avcodec_send_packet(cctx, NULL);
				continue;
			}
			e = av_read_frame(fctx, pkt);
			if (e < 0) {
				if (e == AVERROR_EOF) {
					draining = 1;
					avcodec_send_packet(cctx, NULL);
					continue;
				}
				/* 网络抖一下不是片尾：以前一律当 EOF，播到
				 * 一半自己停。重试几次，真不行才收工。 */
				if (io_err++ < 40) {
					if (io_err == 1)
						fprintf(stderr, "AVDEC: 读包出错 "
							"%s，重试\n", av_err2str(e));
					usleep(50000);
					continue;
				}
				fprintf(stderr, "AVDEC: 读包一直失败: %s\n",
					av_err2str(e));
				draining = 1;
				avcodec_send_packet(cctx, NULL);
				continue;
			}
			io_err = 0;
			if (pkt->stream_index != vstream) {
				av_packet_unref(pkt);
				continue;
			}
			pkt_pending = 1;
		}
send_it:
		r = avcodec_send_packet(cctx, pkt);
		if (r == AVERROR(EAGAIN))
			continue;	/* 先收帧，包留着下一轮再送（不丢） */
		av_packet_unref(pkt);
		pkt_pending = 0;
		if (r == AVERROR(EINVAL)) {
			/* 前兆 "[V4L2RequestContext] Failed waiting on CAPTURE
			 * buffer"：驱动那一 request 被内核判废，解码器开始
			 * 拒收。这一包解不出来，下一包能接上，只首次报一句。 */
			if (!bad_pkt++)
				fprintf(stderr, "AVDEC: 丢一包（驱动 request "
					"失效，已跳过，继续播）\n");
		} else if (r < 0) {
			fprintf(stderr, "AVDEC: send_packet: %s\n", av_err2str(r));
		}
	}
	if (frame->format != AV_PIX_FMT_DRM_PRIME) {
		fprintf(stderr, "AVDEC: 帧不是 DRM_PRIME（%d %s），放弃\n",
			frame->format, av_get_pix_fmt_name(frame->format));
		return -1;
	}
	d = (AVDRMFrameDescriptor *)frame->data[0];
	if (!d || d->nb_layers < 1 || d->nb_objects < 1) {
		fprintf(stderr, "AVDEC: DRM 描述符空\n");
		return -1;
	}
	ob = &d->objects[0];
	/* 两平面共用一块 buffer（内核 cedrus 就是这样），靠 plane.offset 区分 */
	{
		AVDRMPlaneDescriptor *p0 = &d->layers[0].planes[0];
		unsigned off_c = (d->layers[0].nb_planes > 1)
				 ? d->layers[0].planes[1].offset : 0;
		unsigned pitch = p0->pitch;
		/* object 的 fd 就是真 dma-buf 句柄（不是索引）。
		 * AVDRMPlaneDescriptor.object_index 才是索引到 objects[] 的那一层。 */
		int dfd = ob->fd;

		/* 值通过静态变量交给 avdec_next，避免把实现细节写进头文件 */
		extern int avdec__fd;
		extern unsigned avdec__oy, avdec__oc, avdec__pitch;

		avdec__fd = dfd;
		avdec__oy = p0->offset;
		avdec__oc = off_c;
		avdec__pitch = pitch;
	}
	keep_frame(frame);
	return 1;
}

/* 预读到 deadline（墙钟秒）：利用帧间空档把包先拉进内存。
 * 只在解码器需要新包的间隙跑，不碰解码器/上屏状态。 */
void avdec_prefetch(double deadline)
{
	if (!fctx || !cctx || draining || pf_eof)
		return;
	while (pf_n < PF_SLOTS && pf_bytes < pf_cap) {
		AVPacket *q;
		int e;

		if (pf_now() >= deadline)
			return;
		q = av_packet_alloc();
		if (!q)
			return;
		e = av_read_frame(fctx, q);
		if (e == AVERROR_EOF) {
			av_packet_free(&q);
			pf_eof = 1;
			return;
		}
		if (e < 0) {
			av_packet_free(&q);
			if (io_err++ == 0)
				fprintf(stderr, "AVDEC: 预读出错 %s，下一轮再试\n",
					av_err2str(e));
			return;
		}
		if (q->stream_index != vstream) {
			av_packet_free(&q);
			continue;
		}
		pf_q[(pf_head + pf_n) % PF_SLOTS] = q;
		pf_n++;
		pf_bytes += (size_t)q->size;
		io_err = 0;
	}
}

int avdec__fd;
unsigned avdec__oy, avdec__oc, avdec__pitch;

int avdec_next(int *fd, unsigned *off_y, unsigned *off_c)
{
	int r = take();

	if (r <= 0) return r;
	*fd = avdec__fd;
	*off_y = avdec__oy;
	*off_c = avdec__oc;
	return 1;
}

double avdec_pts(void) { return cur_pts; }
unsigned avdec_pitch(void) { return avdec__pitch; }
unsigned avdec_width(void) { return vw; }
unsigned avdec_height(void) { return vh; }
double avdec_fps(void) { return vfps; }

void avdec_close(void)
{
	int i;

	for (i = 0; i < KEEP; i++) av_frame_free(&keep[i]);
	keep_n = keep_i = 0;
	avdec_free_ctx();
	pkt_pending = draining = eof = io_err = 0;
}

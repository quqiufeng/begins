/* player_api.h — 播放引擎的 C ABI（libplayer.so）
 *
 * 两个宿主，同一份引擎（v4l2hevc.c 及其 PLAY_SRC）：
 *   1. 独立进程 v4l2hevc-aarch64 —— play.sh 起的就是它，配置走环境变量；
 *   2. libplayer.so —— 被 LuaJIT FFI（lua/player.lua）dlopen 进别的进程，
 *      引擎跑在库里自己的线程上，配置走 pl_cfg。
 *
 * 对外只有下面这几个符号，Lua 侧一一对应，不暴露引擎内部。
 * 单例：一个进程只能拥有一个引擎（一块 /dev/video0、一个 DRM master、
 * 132 个 static 全局），跑着的时候再 pl_play() 返回 PL_EBUSY。
 */
#ifndef PLAYER_API_H
#define PLAYER_API_H

#ifdef __cplusplus
extern "C" {
#endif

/* 引擎线程状态 */
enum {
	PL_IDLE    = 0,	/* 从没起过，或者上一次已经收干净 */
	PL_RUNNING = 1,
	PL_DONE    = 2,	/* 正常播到片尾/被 stop */
	PL_ERROR   = 3,	/* 引擎中途失败，看 pl_last_error() */
};

/* 错误码（pl_play 的返回值，也写进 last_error） */
enum {
	PL_EINVAL = -1,	/* 参数不对：src 空、超时非法… */
	PL_EBUSY  = -2,	/* 引擎正在跑 */
	PL_ETHREAD= -3,	/* pthread_create 失败 */
};

/* 起播配置。字符串指针只在 pl_play() 调用期间有效（库会自己复制）。 */
typedef struct {
	const char *src;	/* 必填：本地文件/裸流路径，或 "-" 读 stdin */
	const char *spawn;	/* 可选：解封装命令行模板，含 {SS} 占位（= 环境 SPAWN） */
	const char *audio_spawn;/* 可选：音频那条（= 环境 AUDIO_SPAWN） */
	const char *codec;	/* 可选："h264"/"hevc"，空 = 引擎看首个 NAL 自己认 */
	const char *render;	/* 可选："drm"/"gl"，空 = 引擎默认 */
	const char *extras;	/* 可选：其余开关，一行一个 "KEY=VALUE"，原样进环境
				 *       （CAPBLACK=1\nHOLDREC=6\n… 见 docs 的环境变量表）*/
	double ss;		/* 起点秒 */
	double dur;		/* 片源总长秒，0 = 未知 */
	int    volume;		/* 0..150，<0 = 不动 */
	int    frames;		/* >0 = 解够这么多帧就退（自测用，= FRAMES） */
	int    verbose;		/* >0 = 状态机/事件级日志（= VERBOSE） */
} pl_cfg;

/* ---- 生命周期 ---- */
/* ABI 版本：Lua 侧载入后先比对，头改了没重编会当场报错而不是踩内存 */
int  pl_abi_version(void);

/* 起引擎线程，立刻返回。0 = 已在跑；<0 = 错误码（同时写 err）。 */
int  pl_play(const pl_cfg *cfg, char *err, int errlen);

/* 等引擎线程结束：timeout_ms < 0 = 一直等；返回 1 结束 / 0 还在 / <0 错 */
int  pl_wait(int timeout_ms);

/* 状态（PL_*）；pl_state_name() 给的是 "running"/"done"… */
int  pl_state(void);
const char *pl_state_name(int st);

/* 请求引擎收工（走 pctl 的 quit，跟 `player -c quit` 同一条路）。
 * only_request=1 时不等它真退；0 时最多等 3s。返回 1 = 已停/将停。 */
int  pl_stop(int only_request);

/* ---- 控制面：与 `player -c <cmd>` 完全同一套命令 ---- */
/* status / pos / pause / resume / toggle / mute / vol +10 / vol 60 /
 * seek 30 / seekto 120 / quit / keys  →  一行 JSON（库内静态缓冲，下次调用覆盖）。
 * 引擎没起或命令未就绪返回 NULL。 */
const char *pl_ctl(const char *cmd);

/* 最近一次错误/退出原因（"done"/"stopped"/"FAIL xxx"/"source change…"） */
const char *pl_last_error(void);

/* 引擎里 `-M` 的等价物：只问屏不播，把协商后的几何 "WxH@R" 写进 out。 */
int  pl_query_mode(const char *req, char *out, int outlen);

/* 引擎入口（v4l2hevc.c）。二进制模式由 main() 直接调，库模式由 pl_play 起线程调。 */
int  player_engine_main(int argc, char **argv);

#ifdef __cplusplus
}
#endif
#endif

/* player_api.c — 引擎的库外壳（libplayer.so），LuaJIT FFI 的唯一入口面
 *
 * 设计取舍（别改回去，四条都是有代价的）：
 *
 * 1. 引擎是**单例**。v4l2hevc.c 里 132 个 static 全局、一块 /dev/video0、
 *    一个 DRM master、一个 /tmp/play.sock —— 一个进程只可能有一套。
 *    所以本库一次只拥有一个引擎：跑着的时候再 pl_play() 返回 PL_EBUSY，
 *    而不是让第二个实例去抢帧缓冲（那必然是花屏/黑屏）。
 *
 * 2. 配置面仍是**环境变量**。引擎内部到处 getenv()，库不重写那 13k 行，
 *    只在起线程之前把 pl_cfg 归一化成环境变量，线程收工后把设过的键收回。
 *    pl_cfg.extras 是逃生口：CAPBLACK/HOLDREC/AVDEC… 那些实验开关
 *    不必一个个进结构体，Lua 侧写 "KEY=VALUE\nKEY=VALUE" 就行。
 *
 * 3. 控制面复用 pctl.c 的 handle_line()（pctl_call_line），不新开协议。
 *    库内直接走一遍，不依赖 /tmp/play.sock 是否被别的播放器占着。
 *
 * 4. 退出/清理/打断走 player_lib.h 的 PL_* 宏。库模式下引擎的 die()、
 *    atexit()、kill(getpid(),SIGUSR1) 都换成这里的实现：引擎只是宿主里的
 *    一个线程，不能把宿主（LuaJIT 脚本）一起带走，也不能把 SIGUSR1 打到
 *    宿主的其它线程上。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>
#include <time.h>

#include "player_api.h"
#include "player_lib.h"
#include "pctl.h"
#include "vout_mode.h"

#define ABI_VERSION 1

/* ---- 引擎线程与状态 ---- */
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_t g_th;
static int g_th_live;			/* 线程还没 join */
static volatile int g_state = PL_IDLE;
static char g_err[256] = "idle";
static char g_ctl[512];			/* pl_ctl 的返回缓冲（下次调用覆盖） */

/* 打断目标：必须是**引擎线程**的 tid —— 信号发给整进程会打中宿主别的线程 */
static pthread_t g_engine_tid;
static int g_engine_tid_ok;

/* 环境变量回收表：lib 设过的键，线程收工后 unset，不污染宿主 */
#define MAXENV 64
static char *g_env_key[MAXENV];
static int g_env_n;

/* 清理表（引擎 atexit 的那几个在库模式排到这里，引擎线程退出时跑） */
#define MAXCLEAN 16
static void (*g_clean[MAXCLEAN])(void);
static int g_clean_n;
static int g_clean_done;

/* SIGUSR1 的原始处置：库模式临时接管，收工还回去，不改变宿主语义 */
static struct sigaction g_usr1_saved;
static int g_usr1_saved_ok;

int pl_abi_version(void) { return ABI_VERSION; }

const char *pl_state_name(int st)
{
	switch (st) {
	case PL_RUNNING: return "running";
	case PL_DONE:    return "done";
	case PL_ERROR:   return "error";
	default:         return "idle";
	}
}

int pl_state(void) { return g_state; }

const char *pl_last_error(void) { return g_err; }

/* ---- player_lib.h 的库模式实现 ---- */

void pl_atexit(void (*fn)(void))
{
	if (!fn || g_clean_n >= MAXCLEAN) return;
	g_clean[g_clean_n++] = fn;
}

/* 引擎线程收工：清理表倒序跑一次（等价 atexit，但只作用于引擎线程） */
static void pl_run_cleanup(void)
{
	int i;

	if (g_clean_done) return;
	g_clean_done = 1;
	for (i = g_clean_n - 1; i >= 0; i--)
		if (g_clean[i]) g_clean[i]();
	g_clean_n = 0;
	/* 环境变量收回：宿主看到的世界和起播前一样 */
	for (i = 0; i < g_env_n; i++) {
		unsetenv(g_env_key[i]);
		free(g_env_key[i]);
	}
	g_env_n = 0;
	if (g_usr1_saved_ok) {
		sigaction(SIGUSR1, &g_usr1_saved, NULL);
		g_usr1_saved_ok = 0;
	}
}

void pl_engine_abort(int code)
{
	/* die()/exit(1) 的库模式替身：只结束引擎线程，宿主活着 */
	snprintf(g_err, sizeof g_err, "abort %d: %s", code, strerror(errno));
	g_state = PL_ERROR;
	pl_run_cleanup();
	pthread_exit(NULL);
}

void pl_kick(void)
{
	if (g_engine_tid_ok)
		pthread_kill(g_engine_tid, SIGUSR1);
}

/* ---- 环境变量 ---- */
static void env_put(const char *k, const char *v)
{
	if (!k || !*k || !v) return;
	if (setenv(k, v, 1) == 0 && g_env_n < MAXENV) {
		char *dup = strdup(k);

		if (dup) g_env_key[g_env_n++] = dup;
	}
}

static void env_put_num(const char *k, long v)
{
	char buf[32];

	snprintf(buf, sizeof buf, "%ld", v);
	env_put(k, buf);
}

/* extras："KEY=VALUE" 一行一个，空行/无 '=' 的跳过 */
static void env_put_extras(const char *extras)
{
	const char *p = extras;
	char line[512];

	if (!p) return;
	while (*p) {
		const char *nl = strchr(p, '\n');
		size_t n = nl ? (size_t)(nl - p) : strlen(p);
		char *eq;

		if (n && n < sizeof line) {
			memcpy(line, p, n);
			line[n] = 0;
			eq = strchr(line, '=');
			if (eq) {
				*eq = 0;
				env_put(line, eq + 1);
			}
		}
		if (!nl) break;
		p = nl + 1;
	}
}

static void env_apply(const pl_cfg *c)
{
	char buf[64];

	if (c->spawn && *c->spawn)    env_put("SPAWN", c->spawn);
	if (c->audio_spawn && *c->audio_spawn) env_put("AUDIO_SPAWN", c->audio_spawn);
	if (c->codec && *c->codec)    env_put("CODEC", c->codec);
	if (c->render && *c->render)  env_put("RENDER", c->render);
	if (c->ss > 0)                snprintf(buf, sizeof buf, "%.3f", c->ss), env_put("SS", buf);
	if (c->dur > 0)               snprintf(buf, sizeof buf, "%.3f", c->dur), env_put("DUR", buf);
	if (c->volume >= 0)           env_put_num("AOUT_VOL", c->volume);
	if (c->frames > 0)            env_put_num("FRAMES", c->frames);
	if (c->verbose > 0)           env_put_num("VERBOSE", c->verbose);
	env_put_extras(c->extras);
}

/* ---- 引擎线程 ---- */
static void *engine_thread(void *arg)
{
	char *src = arg;
	char *argv[4];
	pl_cfg *c = NULL;	/* 线程里不再用 cfg：环境已经设好 */
	int rc;

	(void)c;
	g_engine_tid = pthread_self();
	g_engine_tid_ok = 1;
	g_state = PL_RUNNING;

	argv[0] = (char *)"libplayer";
	argv[1] = src;
	argv[2] = NULL;
	argv[3] = NULL;

	rc = player_engine_main(2, argv);

	pl_run_cleanup();
	if (g_state != PL_ERROR) {
		g_state = PL_DONE;
		snprintf(g_err, sizeof g_err, "engine return %d", rc);
	}
	g_engine_tid_ok = 0;
	free(src);
	return NULL;
}

int pl_play(const pl_cfg *c, char *err, int errlen)
{
	pthread_attr_t at;
	sigset_t all;
	int rc;

	if (err && errlen) err[0] = 0;
	if (!c || !c->src || !*c->src) {
		if (err && errlen) snprintf(err, errlen, "src 为空");
		return PL_EINVAL;
	}

	pthread_mutex_lock(&g_mu);
	if (g_th_live) {
		pthread_mutex_unlock(&g_mu);
		if (err && errlen) snprintf(err, errlen, "引擎正在跑（单例）");
		return PL_EBUSY;
	}

	/* 上一次已经 join 过，重置一次性状态 */
	g_clean_n = 0;
	g_clean_done = 0;
	g_env_n = 0;
	g_state = PL_IDLE;
	g_err[0] = 0;

	/* 引擎的 seek 靠 SIGUSR1 打断阻塞 ioctl。库模式接管前先存宿主原处置。 */
	if (!g_usr1_saved_ok) {
		if (sigaction(SIGUSR1, NULL, &g_usr1_saved) == 0)
			g_usr1_saved_ok = 1;
	}

	env_apply(c);

	pthread_attr_init(&at);
	pthread_attr_setdetachstate(&at, PTHREAD_CREATE_JOINABLE);
	/* 引擎线程不吃宿主转发的信号（SIGINT 留给宿主；打断走 pthread_kill） */
	sigemptyset(&all);
	sigaddset(&all, SIGINT);
	sigaddset(&all, SIGTERM);
	pthread_attr_setsigmask_np(&at, &all);

	rc = pthread_create(&g_th, &at, engine_thread, strdup(c->src));

	pthread_attr_destroy(&at);
	if (rc != 0) {
		pthread_mutex_unlock(&g_mu);
		snprintf(g_err, sizeof g_err, "pthread_create: %s", strerror(rc));
		if (err && errlen) snprintf(err, errlen, "%s", g_err);
		return PL_ETHREAD;
	}
	g_th_live = 1;
	pthread_mutex_unlock(&g_mu);
	return 0;
}

int pl_wait(int timeout_ms)
{
	int rc = 1;

	pthread_mutex_lock(&g_mu);
	if (!g_th_live) {
		pthread_mutex_unlock(&g_mu);
		return 1;
	}
	if (timeout_ms < 0) {
		pthread_mutex_unlock(&g_mu);
		pthread_join(g_th, NULL);
		pthread_mutex_lock(&g_mu);
		g_th_live = 0;
		pthread_mutex_unlock(&g_mu);
		return 1;
	}

	{	/* 带时限的 join（glibc pthread_timedjoin_np） */
		struct timespec ts;

		clock_gettime(CLOCK_REALTIME, &ts);
		ts.tv_sec += timeout_ms / 1000;
		ts.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
		if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
		pthread_mutex_unlock(&g_mu);
		rc = pthread_timedjoin_np(g_th, NULL, &ts) == 0 ? 1 : 0;
		pthread_mutex_lock(&g_mu);
		if (rc) g_th_live = 0;
	}
	pthread_mutex_unlock(&g_mu);
	return rc;
}

int pl_stop(int only_request)
{
	int i;

	if (!g_th_live) return 1;
	/* 走 pctl 的 quit：引擎自己关设备、收子进程、释放 DRM。
	 * 首字节 0x01 = 别再转回 play.sh（库不归 play.sh 管）。 */
	pl_ctl("\x01quit");
	if (only_request) return 1;
	for (i = 0; i < 30; i++) {		/* 最多等 3s，够引擎收 DRM */
		if (pl_wait(100)) return 1;
		pl_kick();			/* 卡在 read/poll 上就打断它 */
	}
	return 0;
}

const char *pl_ctl(const char *cmd)
{
	if (!cmd) return NULL;
	if (!g_th_live && g_state != PL_RUNNING) {
		/* 没引擎时只放行 keys/status 这类无状态的；其余回统一错误 */
		if (strcmp(cmd, "keys") && strcmp(cmd, "\x01keys")) return NULL;
	}
	if (pctl_call_line(cmd, g_ctl, sizeof g_ctl) < 0) return NULL;
	if (!g_ctl[0]) snprintf(g_ctl, sizeof g_ctl, "{\"ok\":0,\"error\":\"no-reply\"}");
	return g_ctl;
}

int pl_query_mode(const char *req, char *out, int outlen)
{
	/* 与 `player -M` 同一条路：几何只有一个来源 */
	return vout_mode_query(getenv("DRMDEV"), req, out, outlen) == 0 ? 0 : -1;
}

/* pctl.c — 播放器内置控制面：/tmp/play.sock 命令口 + evdev 遥控。
 *
 * 以前这是两个独立二进制：
 *   mpvctl   → 给 mpv 的 --input-ipc-server 发一行（音量/静音/位置）
 *   rcinputd → 常驻守护，按键后 fork+exec `play.sh key <动作>`
 * 现在播放器自己就是唯一常驻进程，两件事都收进来：
 *   - 控制口由播放器自己 listen，play.sh 用 `player -c <命令>` 访问；
 *   - 按键在进程内直接变成动作：暂停/音量/静音就地生效（不重启链路），
 *     只有 seek 和退出要整链重开，才回调 play.sh（它才是拼管道的人）。
 *
 * 为什么 pause 不再用 SIGSTOP 冻进程组：冻住时 CLOCK_MONOTONIC 照走，
 * 主循环还得出代码去扣掉冻结时长（v4l2hevc.c 里那段 4s 判定就是补丁）。
 * 现在是主循环自带暂停态，时间轴由播放器自己平移，音频由 aout 停写。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#include <signal.h>
#include <pthread.h>
#include <time.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <linux/input.h>

#include "aout.h"
#include "osd.h"
#include "pctl.h"
#include "rcmap.h"

#define RC_LOGF "/tmp/play.rc.log"
#define MAXDEV 16

static const char *g_sock = "/tmp/play.sock";
static const char *g_play_sh;	/* 播放脚本：启动时按"二进制旁边"定位，见 resolve_play_sh() */
static volatile int g_paused;
static volatile int g_mute;
static int g_saved_vol = 100;		/* 静音前的音量，取消静音要还原 */
static double g_pause_acc, g_pause_t0;	/* 暂停累计秒：播放器时间轴要平移 */
static volatile int g_quit;
static volatile int g_want_exit;	/* 主循环该退了（-c quit） */
static int g_lfd = -1;

static double now_s(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* ---------- 屏幕提示 ----------
 * 控制口和遥控器是两条入口，提示必须走同一处：否则 RCs 上有条，-c vol +10
 * 没有，用户看到的行为就取决于他是按遥控还是调脚本。
 */
static void osd_vol(void)
{
	osd_show(1.2, "%s%d%%", g_mute ? "静音 " : "音量 ", aout_vol());
}

static void osd_pause(int on)
{
	osd_show(on ? 0 : 0.8, on ? "|| 暂停" : "> 播放");
}

/* 音量落盘：seek 是整链重开（新进程），用户刚调过的音量只活在旧进程的
 * aout.g_vol 里 → 一快进就被打回 play.sh 的起播默认值（30）。每次改音量
 * 写一行，play.sh 起播时优先读它（PLAY_VOL_FILE 默认 /tmp/play.vol）。
 * 静音时存静音前的音量：重开不该静悄悄，只该回到"我调过的那个响度"。
 */
static void vol_save(void)
{
	const char *p = getenv("PLAY_VOL_FILE");
	FILE *f;
	int v;

	if (!p || !*p) p = "/tmp/play.vol";
	v = g_mute ? g_saved_vol : aout_vol();
	if (v < 0 || v > 200) return;
	f = fopen(p, "w");
	if (!f) return;
	fprintf(f, "%d\n", v);
	fclose(f);
}

static long (*g_pos_ms)(void);
static int  (*g_au)(void);
static int  (*g_seek)(int rel);
static int  (*g_seek_abs)(double sec);

/* ---------- 观测值 ---------- */

void pctl_set_sources(long (*pos_ms)(void), int (*au)(void))
{
	g_pos_ms = pos_ms;
	g_au = au;
}

void pctl_set_seek(int (*fn)(int rel)) { g_seek = fn; }
void pctl_set_seek_abs(int (*fn)(double sec)) { g_seek_abs = fn; }

int pctl_paused(void) { return g_paused; }

/* 累计暂停秒（暂停中也在长）。播放器把它加回时间轴原点，
 * 于是 resume 后节拍不会把暂停期间"欠"的帧一次性补放。 */
double pctl_pause_seconds(void)
{
	return g_pause_acc + (g_paused ? now_s() - g_pause_t0 : 0.0);
}

static long pos_now(void) { return g_pos_ms ? g_pos_ms() : 0; }
static int  au_now(void)  { return g_au ? g_au() : 0; }

static void set_paused(int on)
{
	if (g_paused == on) return;
	if (on)
		g_pause_t0 = now_s();
	else
		g_pause_acc += now_s() - g_pause_t0;
	g_paused = on;
	aout_set_paused(on);
	if (getenv("VERBOSE"))
		printf("PCTL: %s\n", on ? "pause" : "resume");
}

/* ---------- 动作：能就地做的就地做，要重开链路的交给 play.sh ---------- */

/* play.sh 在哪儿 —— 这是发布约定，不是现场猜。
 *
 * 两个盒子是两套分包方式，落点本来就不同：
 *   123：脚本走 tools/deploy-opt.sh → /opt/player/play.sh；
 *        二进制走 hevcdec/deploy.sh  → /opt/drm/v4l2hevc-aarch64。
 *        两者不在同一目录，"二进制旁边"这条规则对 123 从来不成立。
 *   121：二进制和 play.sh 同一个包、一起落 /root，旁边就能找到。
 *
 * 所以显式列规范落点，顺序 = /opt/player（123）→ 二进制同目录（121）
 * → /root（老布局）。曾经用 /opt/drm/play.sh 符号链接把缺口糊在盒子上，
 * 那是让每个新盒子都重新踩一遍：链接是部署脚本之外的手工动作，
 * 换机/重装就没了，seek 和遥控键位静默失效。规范落点写在代码里，
 * deploy-opt.sh 的 verify 再检查这条约定是否成立，见 check_play_sh()。
 */
static const char *const PLAY_SH_CANON[] = {
	"/opt/player/play.sh",
	"/root/play.sh",
	NULL
};

static void resolve_play_sh(void)
{
	static char buf[256];
	const char *e = getenv("PLAY_SH");
	char exe[200];
	ssize_t n;
	int i;

	if (e && *e) { g_play_sh = e; goto done; }
	n = readlink("/proc/self/exe", exe, sizeof exe - 1);
	if (n > 0) {
		char *sl;

		exe[n] = 0;
		sl = strrchr(exe, '/');
		if (sl) {
			*sl = 0;
			snprintf(buf, sizeof buf, "%s/play.sh", exe);
			if (access(buf, X_OK) == 0) { g_play_sh = buf; goto done; }
		}
	}
	for (i = 0; PLAY_SH_CANON[i]; i++)
		if (access(PLAY_SH_CANON[i], X_OK) == 0) {
			g_play_sh = PLAY_SH_CANON[i];
			goto done;
		}
	/* 都不在：把首选规范路径留作报错话术，别退回 /root 又静默失效 */
	g_play_sh = PLAY_SH_CANON[0];
	{
		FILE *f = fopen(RC_LOGF, "a");

		if (f) {
			fprintf(f, "%ld ERR play.sh 找不到（试过 %s 与二进制同目录），"
				"遥控 seek/退出 会静默失效\n",
				(long)time(NULL), g_play_sh);
			fclose(f);
		}
	}
	return;
done:
	{
		/* 记一行：以后排查先看它，别再靠 ls 猜链接 */
		FILE *f = fopen(RC_LOGF, "a");

		if (f) {
			fprintf(f, "%ld play.sh = %s\n", (long)time(NULL), g_play_sh);
			fclose(f);
		}
	}
}

static void run_play_sh(const char *act)
{
	pid_t p = fork();

	if (p < 0) return;
	if (p == 0) {
		int j;

		setsid();
		/* 遥控设备的 fd 绝不能漏给子进程（否则 EVIOCGRAB 被继承，
		 * 播放器重启后新实例 grab 全 EBUSY，按键就"失灵"了） */
		for (j = 3; j < 256; j++) close(j);
		execl("/bin/sh", "sh", g_play_sh, "key", act, (char *)NULL);
		_exit(127);
	}
}

static void do_quit(void)
{
	/* 退出要连 ffmpeg 一起收：那是 play.sh 的活（它还管着 state 文件） */
	run_play_sh("quit");
	/* 但 play.sh 只在它自己起播时有 state 可收（/tmp/play.state）。裸跑
	 * 的实例、或者 state 被清掉时，只关控制口等于留个还在解码上屏的
	 * 孤儿进程——屏幕照放、遥控全哑，连再 `-c quit` 都连不上（socket
	 * 已被 ctl_thread 收尾 unlink）。让主循环也退，两边都走得掉。
	 */
	g_want_exit = 1;
	g_quit = 1;
}

int pctl_want_exit(void)
{
	return g_want_exit;
}

/* ---------- 快进/后退档位菜单 ----------
 * 遥控按左右不再直接 ±10s：先弹五档（2/4/8/10/20 分钟），上下选、OK 确认、
 * 12 秒不动自己消失。菜单本体和到期时间都在 osd.c（它管可见性），这里只
 * 记「这次是快进还是后退」——方向是按键那一刻定的，选档时不能再问。
 *
 * 上下键报的动作是 fwdmore/backmore：菜单开着时它们是「选档」，关着时仍是
 * 老的 ±60s 快跳。这个分支只能在菜单层做，play.sh 看不到菜单状态。
 */
static int menu_dir;		/* +1 快进 / -1 后退 / 0 菜单没开 */
static const int MENU_MIN[] = { 2, 4, 8, 10, 20 };
static const char *const MENU_TXT[] = { "2 分钟", "4 分钟", "8 分钟", "10 分钟", "20 分钟" };
#define MENU_N ((int)(sizeof MENU_MIN / sizeof MENU_MIN[0]))

static void menu_open(int dir)
{
	menu_dir = dir > 0 ? 1 : -1;
	osd_menu_show(dir > 0 ? "快进" : "后退", MENU_TXT, MENU_N, 0);
}

/* 确认跳：就地跳优先（spawn 模式不黑屏），做不到才交给 play.sh 整链重开 */
static void menu_commit(int sel)
{
	char act[32];
	int d = menu_dir;

	if (sel < 0 || sel >= MENU_N) sel = 0;
	{
		int secs = MENU_MIN[sel] * 60 * (d < 0 ? -1 : 1);

		osd_menu_close();
		menu_dir = 0;
		if (g_seek && g_seek(secs)) {
			osd_show(2.0, "%s %d 分钟", d < 0 ? "后退" : "快进",
				 MENU_MIN[sel]);
			return;
		}
		snprintf(act, sizeof act, "%s:%d", d < 0 ? "back" : "fwd",
			 MENU_MIN[sel] * 60);
	}
	run_play_sh(act);
}

/* 返回 1 = 这个动作被菜单吃掉了，调用方不要再当普通 seek/暂停处理。
 * 关着菜单时只截「左右」（开菜单），上下/OK 放行给原来的逻辑。 */
static int menu_key(const char *act)
{
	int sel = osd_menu_sel_now();

	if (sel < 0) {			/* 没开，或已经超时消失 */
		menu_dir = 0;
		if (!strcmp(act, "fwd"))  { menu_open(+1); return 1; }
		if (!strcmp(act, "back")) { menu_open(-1); return 1; }
		return 0;
	}
	/* 菜单开着。上下选档：到头就停住，不绕回去（四档循环按起来像失灵） */
	if (!strcmp(act, "fwdmore")) {
		if (sel > 0) osd_menu_sel(sel - 1);
		return 1;
	}
	if (!strcmp(act, "backmore")) {
		if (sel < MENU_N - 1) osd_menu_sel(sel + 1);
		return 1;
	}
	if (!strcmp(act, "toggle")) { menu_commit(sel); return 1; }
	if (!strcmp(act, "fwd"))  { menu_open(+1); return 1; }
	if (!strcmp(act, "back")) { menu_open(-1); return 1; }
	if (!strcmp(act, "menu")) { osd_menu_close(); menu_dir = 0; return 1; }
	/* 音量/退出之类：关掉菜单让它们照常走，不然按键像是丢了 */
	osd_menu_close();
	menu_dir = 0;
	return 0;
}

/* ---------- 控制口协议 ---------- */

static void reply(int fd, const char *s)
{
	size_t n = strlen(s);

	while (n) {
		/* 必须 MSG_NOSIGNAL：客户端 write 完就 close（-c 不等应答），
		 * 服务端这条 write 撞上已关闭的对端会收 SIGPIPE，默认动作是
		 * 整个播放进程直接消失——seek 时最明显：跳一下片子自己没了，
		 * 屏幕上只剩命令行。
		 */
		ssize_t w = send(fd, s, n, MSG_NOSIGNAL);

		if (w <= 0) return;
		s += w;
		n -= (size_t)w;
	}
}

static void cmd_status(int fd)
{
	char buf[320];

	snprintf(buf, sizeof buf,
		 "{\"ok\":1,\"paused\":%d,\"pos_ms\":%ld,\"au\":%d,"
		 "\"audio\":%d,\"vol\":%d,\"mute\":%d,\"xrun\":%d}\n",
		 g_paused, pos_now(), au_now(), aout_running(),
		 aout_vol(), g_mute, aout_xrun());
	reply(fd, buf);
}

static int handle_line(int fd, char *line)
{
	/* 首字节 0x01 = 这条命令是 play.sh 发的（"别再转回 play.sh"）。
	 * 以前用 getenv("PCTL_NODELEGATE") 判断，可是这个环境变量设在
	 * **客户端**（play.sh 的 pctl()）上，服务端是播放器进程、环境里
	 * 根本没有它 → 判断永远为假 → seek 又被 run_play_sh 转回 play.sh
	 * 一次，play.sh 自己也要重启一遍，一次快进变成 +20s（连按三次
	 * 实测 +60s）。标记必须跟着命令走，不能靠进程环境。 */
	int nodelegate = 0;
	char *a, *b;

	if ((unsigned char)line[0] == 1) { nodelegate = 1; line++; }
	a = strtok(line, " \t\r\n");
	b = strtok(NULL, " \t\r\n");

	if (!a) return 0;

	/* 遥控语义动作先给菜单判一次：左右弹档位单、上下在单里选档、OK 确认。
	 * 菜单关着时 menu_key() 只截左右，剩下的动作照旧往下走。 */
	if (!nodelegate &&
	    (!strcmp(a, "toggle") || !strcmp(a, "fwd") || !strcmp(a, "back") ||
	     !strcmp(a, "fwdmore") || !strcmp(a, "backmore") ||
	     !strcmp(a, "menu"))) {
		if (menu_key(a)) {
			reply(fd, "{\"ok\":1}\n");
			return 0;
		}
		if (!strcmp(a, "fwdmore") || !strcmp(a, "backmore")) {
			/* 菜单没开：老行为，上下就是 ±60s */
			int secs = !strcmp(a, "fwdmore") ? 60 : -60;

			if (g_seek && g_seek(secs)) {
				reply(fd, "{\"ok\":1,\"seek\":\"inplace\"}\n");
				return 0;
			}
			run_play_sh(secs > 0 ? "fwd:60" : "back:60");
			reply(fd, "{\"ok\":1}\n");
			return 0;
		}
	}
	if (!strcmp(a, "status")) { cmd_status(fd); return 0; }
	if (!strcmp(a, "pos")) {
		char buf[64];

		snprintf(buf, sizeof buf, "{\"ok\":1,\"pos_ms\":%ld}\n", pos_now());
		reply(fd, buf);
		return 0;
	}
	if (!strcmp(a, "pause"))  { set_paused(1); osd_pause(1); reply(fd, "{\"ok\":1}\n"); return 0; }
	if (!strcmp(a, "resume")) { set_paused(0); osd_pause(0); reply(fd, "{\"ok\":1}\n"); return 0; }
	if (!strcmp(a, "toggle")) {
		set_paused(!g_paused);
		osd_pause(g_paused);
		reply(fd, "{\"ok\":1}\n");
		return 0;
	}
	if (!strcmp(a, "mute")) {
		if (!g_mute) {
			g_saved_vol = aout_vol() > 0 ? aout_vol() : 100;
			g_mute = 1;
			aout_set_vol_abs(0);
		} else {
			g_mute = 0;
			aout_set_vol_abs(g_saved_vol);
		}
		vol_save();
		osd_vol();
		{
			char buf[64];

			snprintf(buf, sizeof buf, "{\"ok\":1,\"mute\":%d}\n", g_mute);
			reply(fd, buf);
		}
		return 0;
	}
	if (!strcmp(a, "vol") && b) {
		int cur = aout_vol(), nv;

		/* 相对量在这里算：调用方不做"读旧值写新值"，连按不丢 */
		if (b[0] == '+' || b[0] == '-')
			nv = cur + atoi(b);
		else
			nv = atoi(b);
		aout_set_vol_abs(nv);
		if (aout_vol() > 0) g_mute = 0;
		vol_save();
		osd_vol();
		{
			char buf[64];

			snprintf(buf, sizeof buf, "{\"ok\":1,\"vol\":%d}\n", aout_vol());
			reply(fd, buf);
		}
		return 0;
	}
	/* seek <±秒>：播放器没有 IPC，seek 只能整链重开（play.sh key …）。
	 * 以前把秒数原样当动作名交给 play.sh（"seek 30" → "play.sh key 30"），
	 * play.sh 只认 fwd/back/fwdmore/backmore，未知动作直接空转 ——
	 * 遥控器 ▶ 显示"ok"、画面原地不动，就是这个。现在翻成 fwd:<秒>/back:<秒>。
	 * 非数字参数（fwd/back/fwdmore/backmore…）原样透传。 */
	if ((!strcmp(a, "seek") || !strcmp(a, "seekto")) && b) {
		char act[32];
		char *p = b;
		int neg = 0, n = 0;	/* 只在数字分支赋值；下面的 *p 判断同条件，但 gcc 看不出来 */
		int isabs = !strcmp(a, "seekto");

		if (*p == '+' || *p == '-') { neg = (*p == '-'); p++; }
		if (*p >= '0' && *p <= '9') {
			n = atoi(p);
			if (n < 0) { neg = !neg; n = -n; }
			/* seek 0 以前直接回 ok 什么都不做（屏幕上就是"按了没
			 * 反应"）；它真实意思是回片头，按绝对跳走。
			 */
			if (!isabs && n == 0)
				isabs = 1;
			if (isabs)
				snprintf(act, sizeof act, "seekto:%s%d",
					 neg ? "-" : "", n);
			else
				snprintf(act, sizeof act, "%s:%d",
					 neg ? "back" : "fwd", n);
		} else {
			snprintf(act, sizeof act, "%s", b);
		}
		/* 播放器能就地跳就别重开链路（spawn 模式：DRM 不放手，屏幕不黑） */
		if (*p >= '0' && *p <= '9') {
			if (isabs && g_seek_abs &&
			    g_seek_abs(neg ? -(double)n : (double)n)) {
				reply(fd, "{\"ok\":1,\"seek\":\"abs\"}\n");
				return 0;
			}
			if (!isabs && g_seek &&
			    g_seek(neg ? -atoi(p) : atoi(p))) {
				reply(fd, "{\"ok\":1,\"seek\":\"inplace\"}\n");
				return 0;
			}
		}
		/* 谁调的这一支很关键：遥控器/外部 -c 进来的才该往 play.sh 转；
		 * 如果这条 seek 本身就是 play.sh 转下来的（play.sh 的 pctl() 会带
		 * PCTL_NODELEGATE=1），再转回去就是死循环 ——
		 *   pctl seek → play.sh key fwd:30 → pctl seek → play.sh key fwd:30 …
		 * 表现：按一下 ▶ 日志刷几十行"seek 合并"，位置乱跳、最后落回原地。
		 * 回 "seek":"no" 让 play.sh 知道"就地跳做不到，你自己重开链路"。
		 */
		if (nodelegate) {
			reply(fd, "{\"ok\":1,\"seek\":\"no\"}\n");
			return 0;
		}
		run_play_sh(act);
		reply(fd, "{\"ok\":1}\n");
		return 0;
	}
	if (!strcmp(a, "quit")) { do_quit(); reply(fd, "{\"ok\":1}\n"); return 1; }
	reply(fd, "{\"error\":\"unknown\"}\n");
	return 0;
}

/* 进程内控制入口：libplayer.so（player_api.c）直接调，绕开 /tmp/play.sock。
 * 走的是同一份 handle_line()，所以命令集、应答格式、nodelegate 标记
 * 跟 `player -c <cmd>` 字节级一致 —— 不存在"两套控制面说法不一"。
 * 用一个 socketpair 当假对端：handle_line 只管往 fd 里 send()，我们读回来。
 */
int pctl_call_line(const char *line, char *out, int cap)
{
	int sv[2];
	ssize_t n;
	char *p = strdup(line);

	if (!p) return -1;
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) < 0) {
		free(p);
		return -1;
	}
	handle_line(sv[1], p);
	free(p);
	/* handle_line 里 seek/quit 分支可能回头调 play.sh，会把这条挂住一会儿；
	 * 应答一定是一行，读够一次就收。 */
	n = recv(sv[0], out, (size_t)cap - 1, 0);
	close(sv[0]);
	close(sv[1]);
	if (n <= 0) {
		if (cap > 0) out[0] = 0;
		return -1;
	}
	out[n] = 0;
	/* 只留第一行（万一将来某个分支回两行） */
	{
		char *nl = strchr(out, '\n');

		if (nl) nl[1] = 0;
	}
	return 0;
}

static void *ctl_thread(void *arg)
{
	struct sockaddr_un sa;
	char line[256];

	(void)arg;
	unlink(g_sock);
	g_lfd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (g_lfd < 0) return NULL;
	memset(&sa, 0, sizeof sa);
	sa.sun_family = AF_UNIX;
	snprintf(sa.sun_path, sizeof sa.sun_path, "%s", g_sock);
	if (bind(g_lfd, (struct sockaddr *)&sa, sizeof sa) < 0 ||
	    listen(g_lfd, 8) < 0) {
		fprintf(stderr, "pctl: 控制口 %s 起不来: %s\n", g_sock, strerror(errno));
		close(g_lfd);
		g_lfd = -1;
		return NULL;
	}
	chmod(g_sock, 0666);

	while (!g_quit) {
		int cfd = accept(g_lfd, NULL, NULL);

		if (cfd < 0) {
			if (errno == EINTR) continue;
			break;
		}
		for (;;) {			/* 一个连接多条命令，短连接也行 */
			ssize_t n = read(cfd, line, sizeof line - 1);

			if (n <= 0) break;
			line[n] = 0;
			if (handle_line(cfd, line)) break;
		}
		close(cfd);
	}
	close(g_lfd);
	g_lfd = -1;
	unlink(g_sock);
	return NULL;
}

/* ---------- 遥控器（evdev，原 rcinputd）---------- */

static int g_mods;
static const char *g_last_act;
static time_t g_last_t;

static int mod_of(int code)
{
	switch (code) {
	case KEY_LEFTCTRL: case KEY_RIGHTCTRL: return RC_M_CTRL;
	case KEY_LEFTSHIFT: case KEY_RIGHTSHIFT: return RC_M_SHIFT;
	case KEY_LEFTALT: case KEY_RIGHTALT: return RC_M_ALT;
	}
	return 0;
}

/* 键位表就是 rcmap.h 那一份：这里只是把 x-macro 展开成数组，
 * 没有第二处按键定义，改键只改 rcmap.h。 */
#define RC_ENTRY(m, c, a) { m, c, a },
static const struct { int mods; int code; const char *act; } RCMAP[] = {
	RCMAP_KEYS(RC_ENTRY)
};
#undef RC_ENTRY

#define RC_NAME(m, c, a) #c,
static const char *const RCMAP_NAMES[] = {
	RCMAP_KEYS(RC_NAME)
};
#undef RC_NAME

#define RCMAP_N (sizeof RCMAP / sizeof RCMAP[0])

/* 先按「修饰键 + 码」精确匹配（Ctrl+2 静音不会和裸 2 打架）；
 * 没命中再退回裸键，这样按住 Ctrl 按媒体键也不会突然失灵。 */
static const char *action_of(int code)
{
	size_t i;

	for (i = 0; i < RCMAP_N; i++)
		if (RCMAP[i].mods == g_mods && RCMAP[i].code == code)
			return RCMAP[i].act;
	if (g_mods)
		for (i = 0; i < RCMAP_N; i++)
			if (RCMAP[i].mods == 0 && RCMAP[i].code == code)
				return RCMAP[i].act;
	return NULL;
}

/* `player -K`：把整张表打出来，play.sh / 文档都从这取，不要再手抄一遍。
 * 制表符分隔：修饰键<TAB>键名<TAB>动作，脚本用 cut/awk 就能解析。 */
void pctl_keymap_dump(void)
{
	size_t i;

	printf("# 遥控键位表（rcmap.h）：修饰<TAB>KEY_名<TAB>动作\n");
	for (i = 0; i < RCMAP_N; i++) {
		const char *m = RCMAP[i].mods & RC_M_CTRL ? "CTRL"
			      : RCMAP[i].mods & RC_M_SHIFT ? "SHIFT"
			      : RCMAP[i].mods & RC_M_ALT ? "ALT" : "-";

		printf("%s\t%s\t%s\n", m, RCMAP_NAMES[i], RCMAP[i].act);
	}
}

static void rc_log(const char *act, int code, int val)
{
	FILE *f = fopen(RC_LOGF, "a");

	if (!f) return;
	fprintf(f, "%ld %s code=%d mods=%d val=%d\n",
		(long)time(NULL), act, code, g_mods, val);
	fclose(f);
}

static int rc_open(const char *path, const char *match)
{
	char nm[256] = "";
	int fd = open(path, O_RDONLY | O_NONBLOCK);

	if (fd < 0) return -1;
	if (ioctl(fd, EVIOCGNAME(sizeof nm), nm) < 0) nm[0] = 0;
	if (match && strcmp(match, "*") && !strstr(nm, match)) {
		close(fd);
		return -1;
	}
	if (!getenv("RC_NOGRAB") && ioctl(fd, EVIOCGRAB, 1) < 0) {
		FILE *f = fopen(RC_LOGF, "a");

		if (f) {
			fprintf(f, "%ld WARN grab %s(%s) 失败: %s\n",
				(long)time(NULL), path, nm, strerror(errno));
			fclose(f);
		}
	}
	/* 绝不能漏进 play.sh 子进程：漏了 grab 就被继承，重启后 EBUSY */
	fcntl(fd, F_SETFD, FD_CLOEXEC);
	return fd;
}

static void *rc_thread(void *arg)
{
	const char *match = getenv("RC_MATCH");
	int fds[MAXDEV], n = 0, i;
	struct dirent *de;
	DIR *d;

	(void)arg;
	if (!match || !*match) match = "XING WEI";

	d = opendir("/dev/input");
	if (!d) return NULL;
	while ((de = readdir(d)) && n < MAXDEV) {
		char p[512];
		int fd;

		if (strncmp(de->d_name, "event", 5)) continue;
		snprintf(p, sizeof p, "/dev/input/%s", de->d_name);
		fd = rc_open(p, match);
		if (fd >= 0) fds[n++] = fd;
	}
	closedir(d);
	if (!n) {
		fprintf(stderr, "pctl: 没有匹配的遥控设备 (RC_MATCH=%s)，按键不可用\n",
			match);
		return NULL;
	}
	if (getenv("VERBOSE"))
		printf("PCTL: 遥控已接管 %d 个设备\n", n);

	while (!g_quit) {
		fd_set rs;
		int mx = -1, r;

		FD_ZERO(&rs);
		for (i = 0; i < n; i++) {
			FD_SET(fds[i], &rs);
			if (fds[i] > mx) mx = fds[i];
		}
		r = select(mx + 1, &rs, NULL, NULL, NULL);
		if (r <= 0) continue;
		for (i = 0; i < n; i++) {
			struct input_event ev[64];
			ssize_t len, k;

			if (!FD_ISSET(fds[i], &rs)) continue;
			len = read(fds[i], ev, sizeof ev);
			if (len <= 0) continue;
			for (k = 0; k < len / (ssize_t)sizeof ev[0]; k++) {
				const char *act;
				int m;

				if (ev[k].type != EV_KEY) continue;
				if (ev[k].value == 0) continue;
				m = mod_of(ev[k].code);
				if (m) {
					g_mods |= m;
					continue;
				}
				/* 这块板的遥控器有些键报出离谱 value（458976 之类），只认 1/2 */
				if (ev[k].value > 2) continue;
				act = action_of(ev[k].code);
				if (!act) continue;
				/* OK 只认按下那一下：长按连发会把 toggle 来回抖 */
				if (ev[k].value == 2 && !strcmp(act, "toggle"))
					continue;
				/* 长按连发只压同一动作，换键不能被上一键的时间戳吃掉 */
				if (ev[k].value == 2 && act == g_last_act &&
				    time(NULL) == g_last_t)
					continue;
				rc_log(act, ev[k].code, ev[k].value);
				g_last_act = act;
				g_last_t = time(NULL);

				/* 档位菜单和 socket 入口共用同一份状态机：
				 * 自己抓 evdev 时（keybd 没跑）也要能弹菜单 */
				if (menu_key(act))
					continue;

				if (!strcmp(act, "toggle")) {
					set_paused(!g_paused);
					osd_pause(g_paused);
				} else if (!strcmp(act, "volup")) {
					aout_set_vol_abs(aout_vol() + 10);
					if (aout_vol() > 0) g_mute = 0;
					vol_save();
					osd_vol();
				} else if (!strcmp(act, "voldn")) {
					aout_set_vol_abs(aout_vol() - 10);
					if (aout_vol() > 0) g_mute = 0;
					vol_save();
					osd_vol();
				}
				else if (!strcmp(act, "mute")) {
					if (!g_mute) {
						g_saved_vol = aout_vol() > 0 ? aout_vol() : 100;
						g_mute = 1;
						aout_set_vol_abs(0);
					} else {
						g_mute = 0;
						aout_set_vol_abs(g_saved_vol);
					}
					vol_save();
					osd_vol();
				}
				else if (!strcmp(act, "quit"))
					do_quit();
				else if ((!strcmp(act, "fwd") || !strcmp(act, "back") ||
					  !strcmp(act, "fwdmore") || !strcmp(act, "backmore")) &&
					 g_seek && g_seek(!strcmp(act, "fwd") ? 10 :
							   !strcmp(act, "back") ? -10 :
							   !strcmp(act, "fwdmore") ? 60 : -60)) {
					/* 就地跳完（spawn 模式），不用整链重开 */
				}
				else		/* seek/menu：整链重开或忽略，交给 play.sh */
					run_play_sh(act);
			}
		}
	}
	for (i = 0; i < n; i++) close(fds[i]);
	return NULL;
}

/* ---------- 启动/收尾 ---------- */

/* 起播提示：seek 是整链重开，屏幕先黑 ~1s 再出画面。新实例一起来就把
 * "跳到第几秒"挂上，用户才知道这次确实跳了、跳到了哪儿。play.sh 把目标
 * 位置塞进 PLAY_OSD；4s 足够盖住首帧黑洞，也不会赖在画面上。
 * 没有这个环境变量（正常起播）就什么都不显示。
 */
static void osd_startup(void)
{
	const char *e = getenv("PLAY_OSD");

	if (e && *e)
		osd_show(4.0, "%s", e);
}

void pctl_start(void)
{
	pthread_t th;
	const char *e;

	if ((e = getenv("PLAY_SOCK")) && *e) g_sock = e;
	resolve_play_sh();
	if (pthread_create(&th, NULL, ctl_thread, NULL) == 0)
		pthread_detach(th);
	if (!getenv("RC") || atoi(getenv("RC")) != 0) {
		if (pthread_create(&th, NULL, rc_thread, NULL) == 0)
			pthread_detach(th);
	}
	osd_startup();
}

void pctl_stop(void)
{
	g_quit = 1;
	if (g_lfd >= 0) {
		shutdown(g_lfd, SHUT_RDWR);
		close(g_lfd);
		g_lfd = -1;
	}
}

/* ---------- 客户端：`player -c <命令...>` ---------- */

int pctl_client(int argc, char **argv)
{
	struct sockaddr_un sa;
	const char *e;
	char cmd[192] = "", buf[512];
	int fd, i, n;

	/* 客户端也认 PLAY_SOCK：不然服务端换了口，-c 还往老地方connect */
	if ((e = getenv("PLAY_SOCK")) && *e) g_sock = e;
	for (i = 0; i < argc; i++) {
		size_t l = strlen(cmd);

		snprintf(cmd + l, sizeof cmd - l, "%s%s", l ? " " : "", argv[i]);
	}
	if (!cmd[0]) return 2;
	n = (int)strlen(cmd);
	if (n < (int)sizeof cmd - 2) {
		cmd[n] = '\n';
		cmd[n + 1] = 0;
	}
	/* PCTL_NODELEGATE=1：告诉服务端"这条命令是 play.sh 发的，别再往
	 * play.sh 转"（否则 seek 会乒乓一次、快进翻倍）。标记必须随命令
	 * 传输：服务端是播放器进程，读不到客户端的进程环境。 */
	if (getenv("PCTL_NODELEGATE")) {
		memmove(cmd + 1, cmd, strlen(cmd) + 1);
		cmd[0] = 1;
	}

	fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0) { perror("socket"); return 1; }
	memset(&sa, 0, sizeof sa);
	sa.sun_family = AF_UNIX;
	snprintf(sa.sun_path, sizeof sa.sun_path, "%s", g_sock);
	if (connect(fd, (struct sockaddr *)&sa, sizeof sa) < 0) {
		fprintf(stderr, "player: 连不上 %s（没在放？）\n", g_sock);
		return 1;
	}
	if (write(fd, cmd, strlen(cmd)) < 0) { close(fd); return 1; }
	if (getenv("PCTL_ECHO")) {
		ssize_t r = read(fd, buf, sizeof buf - 1);

		if (r > 0) {
			buf[r] = 0;
			fputs(buf, stdout);
		}
	}
	close(fd);
	return 0;
}

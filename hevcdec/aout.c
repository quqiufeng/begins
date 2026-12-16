/*
 * aout — 独立音频输出模块（裸 ALSA ioctl，不依 libasound / mpv / ffmpeg）
 *
 *   ffmpeg ... -map 0:a:0 -ac 2 -ar 48000 -f s16le pipe:4 | aout
 *
 * 职责单一：把 stdin 上的 PCM 灌进 /dev/snd/pcmC0D0p，并对外提供
 * 音量/暂停/位置，让播放器不再为了音量跟 mpv 的 IPC 打来回（见 design_player.md §1.12）。
 *
 * 为什么不用 mpv --ao=alsa（§1.12 那一节的病根）：
 *   1. mpv 的 ao_alsa 只用 snd_pcm_set_params() 收 200ms 默认 buffer，
 *      docs/playback.md:182 记的「8 s 内 15 次 xrun」就是它 + 浅 period 来的；
 *      这里 buffer/period 由 AOUT_BUFFER/AOUT_PERIOD 直接指定，能放到硬件上限。
 *   2. 音量走本地整数增益，没有 get/set 两次 IPC 往返（mpvctl vol +5 会读旧值写新值，
 *      连按时丢帧）。
 *   3. 位置由 hw_ptr 算（written - delay），不是推算——视频侧要拿它当从时钟（§1.11 B）。
 *
 * 时钟：写 ring 是阻塞的，内核按采样率节流，所以"喂到第 N 帧"= "播到第 N 帧 - delay"。
 *
 * 控制口（AF_UNIX，一行一条，应答一行 JSON）：
 *   status | pause | resume | toggle | vol <0..100> | vol +N | vol -N | quit
 *
 * 环境变量：
 *   AOUT_DEV     默认 /dev/snd/pcmC0D0p。只当"起点"用：起播时记下这张卡的
 *                身份（usbid / id），热插拔换了 card 号也能按身份找回并自动
 *                重开（见下面的"声卡热插拔自愈"）；插拔期间静默消费 PCM，
 *                画面和上游 ffmpeg 都不受影响。
 *   AOUT_RATE    默认 48000          AOUT_CH  默认 2
 *   AOUT_FMT     s16le|s32le|s24le   AOUT_BUFFER 默认 8192 帧
 *   AOUT_PERIOD  默认 2048 帧        AOUT_SOCK 默认 /tmp/aout.sock
 *   AOUT_VOL     默认 100
 *   AOUT_QUIET   1 = 不打 stderr 统计
 *
 * 编译：aarch64-linux-gnu-gcc -O2 -static -pthread -o aout-aarch64 aout.c
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <signal.h>
#include <time.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sound/asound.h>

/* ALSA uapi 只给了 SNDRV_PCM_IOCTL_PAUSE 这个 ioctl，参数语义在 pcm_native 里：
 * 1 = 暂停，0 = 恢复（老 soundcard.h 里的 AOUT_PAUSE_ON/RESUME）。 */
#define AOUT_PAUSE_ON   1
#define AOUT_PAUSE_OFF  0

static int   pcmfd = -1;
static unsigned int g_rate = 48000, g_ch = 2, g_fmt = SNDRV_PCM_FORMAT_S16_LE;
static unsigned int g_frame_bytes = 4;
static snd_pcm_uframes_t g_buf = 8192, g_period = 2048;
static char g_dev_path[128] = "/dev/snd/pcmC0D0p";
static const char *g_dev = g_dev_path;
#ifndef AOUT_EMBED
static const char *g_sock = "/tmp/aout.sock";	/* 只有独立模式有控制口 */
#endif
static int g_quiet;
static int g_in_fd = STDIN_FILENO;      /* PCM 来源：独立模式是 stdin，内嵌时由播放器给 */

static volatile sig_atomic_t g_quit;
static volatile int  g_paused;          /* 1 = 逻辑暂停 */
static int           g_pause_mode;      /* 0 未生效 / 1 硬件 PAUSE / 2 写静音兜底 */
static long          g_written;         /* 已写进 ring 的帧（累计） */
static long          g_frozen_ms = -1;  /* 暂停时冻结的播放位置 */
static int           g_xrun, g_vol = 100;
static double        g_last_ok;         /* 上次 writei 成功返回的时刻（诊断用） */

/* ring：声明必须在 write_all_frames 之前（xrun 诊断要读水位） */
static short *g_ring;                 /* 只是块内存，按帧索引用 */
static size_t g_ring_cap;             /* 帧 */
static size_t g_ring_rd, g_ring_wr, g_ring_used;
static int    g_in_eof;
static volatile int  g_gate;         /* 1 = 暂不取上游 PCM（起播/seek 对齐闸门） */
static volatile int  g_drop_req;     /* 1 = 请求 play_thread 丢缓冲重来（seek 用） */
static long          g_fed;           /* 累计从上游读到的帧（= 音频内容走到第几帧） */
static pthread_mutex_t rlk = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  rcv = PTHREAD_COND_INITIALIZER;
static volatile int  g_listen = -1;   /* 控制口 listen fd：上游 EOF 时要能把它踢醒 */
static int           g_underruns_recovered;
static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  cv = PTHREAD_COND_INITIALIZER;

/* 排障开关：AOUT_DBG=1 才吐线程/水位日志（无声问题靠它定位，平时别刷） */
static int aout_dbg(void)
{
	static int v = -1;

	if (v < 0) v = getenv("AOUT_DBG") && *getenv("AOUT_DBG") != '0';
	return v;
}

static double now_s(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

#ifdef AOUT_EMBED
/* 内嵌进播放器（player）时不能 exit()：音频出错只该没有声音，画面必须继续。
 * 从播放线程里 pthread_exit 就是"这条线程收工"，主循环完全不受影响。 */
static void die(const char *what)
{
	fprintf(stderr, "aout: %s: %s（内嵌模式：音频停，画面继续）\n",
		what, strerror(errno));
	pthread_exit(NULL);
}
#else
static void die(const char *what)
{
	fprintf(stderr, "aout: %s: %s\n", what, strerror(errno));
	exit(1);
}
#endif

#ifndef AOUT_EMBED
static void on_sig(int s)
{
	(void)s;
	g_quit = 1;
}
#endif

/* 只为了打断 DRAIN：不带 SA_RESTART，让 ioctl 返回 EINTR 而不是被信号杀掉 */
static void on_alarm(int s) { (void)s; }

/* ---------- ALSA：只建一次参数，拒绝任何插件/转换层 ---------- */

static void iv_set(struct snd_pcm_hw_params *p, int id, unsigned int lo, unsigned int hi)
{
	struct snd_interval *i = &p->intervals[id - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL];
	i->min = lo;
	i->max = hi;
}

static int hw_setup(void)
{
	struct snd_pcm_hw_params p;
	int i, r;

	/* 必须先 O_NONBLOCK 再清掉：
	 * 播放 pcm 被别人握着时（"重播"最常见——上一个播放器正退没退完），
	 * 不带 O_NONBLOCK 的 open() 会在 snd_pcm_open 里一直等下去，
	 * 于是新进程卡死在开声卡这一步，界面上就是"重播没声音"、还没日志。
	 * 带上它，占用立刻返回 EBUSY，走离线态，等旧进程松手由 dev_reopen 接上。 */
	pcmfd = open(g_dev, O_RDWR | O_NONBLOCK);
	if (pcmfd < 0) return -1;	/* 声卡被占用/不存在：由调用方决定是"没声音"还是"退出" */
	/* 打开后**不清** O_NONBLOCK：写也走非阻塞。
	 * 清掉它（"之后照旧阻塞写"）是老写法，正是"播一半永久没声"的病根——
	 * LC2100 这类 UAC 尾巴会突然不再接受 urb（dmesg: Unable to submit urb #6: -19），
	 * 此时内核对阻塞 writei 的进程一直卡在 __snd_pcm_lib_xfer 里不出来：
	 * 不报 EINVAL 也不报 ENODEV，线程就这么睡死，aout 一声不响地静音到进程结束。
	 * 非阻塞下同样情况只是 EAGAIN，交给 write_all_frames 的看门狗判死重开。 */

	memset(&p, 0, sizeof p);
	for (i = 0; i <= SNDRV_PCM_HW_PARAM_LAST_MASK - SNDRV_PCM_HW_PARAM_FIRST_MASK; i++)
		memset(&p.masks[i], 0xff, sizeof p.masks[i]);
	for (i = 0; i <= SNDRV_PCM_HW_PARAM_LAST_INTERVAL - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL; i++)
		iv_set(&p, SNDRV_PCM_HW_PARAM_FIRST_INTERVAL + i, 0, ~0u);
	p.rmask = ~0u;
	p.cmask = ~0u;

	/* 关键：ACCESS 必须显式收敛成 RW_INTERLEAVED。
	 * 裸 ioctl 不像 libasound 那样替你置这个位，全开的默认值是 MMAP_INTERLEAVED，
	 * 而内核 snd_pcm_lib_write() 里写着：
	 *   if (runtime->access != RW_INTERLEAVED && runtime->channels > 1) return -EINVAL;
	 * 所以立体声 writei 会莫名 EINVAL（x86 上验过，aarch64 同理）。 */
	memset(&p.masks[SNDRV_PCM_HW_PARAM_ACCESS - SNDRV_PCM_HW_PARAM_FIRST_MASK], 0,
	       sizeof(struct snd_mask));
	p.masks[SNDRV_PCM_HW_PARAM_ACCESS - SNDRV_PCM_HW_PARAM_FIRST_MASK]
		.bits[SNDRV_PCM_ACCESS_RW_INTERLEAVED / 32] |= 1u << (SNDRV_PCM_ACCESS_RW_INTERLEAVED % 32);

	/* 缩到我们要的格式/采样率/声道 */
	memset(&p.masks[SNDRV_PCM_HW_PARAM_FORMAT - SNDRV_PCM_HW_PARAM_FIRST_MASK], 0,
	       sizeof(struct snd_mask));
	p.masks[SNDRV_PCM_HW_PARAM_FORMAT - SNDRV_PCM_HW_PARAM_FIRST_MASK]
		.bits[g_fmt / 32] |= 1u << (g_fmt % 32);
	iv_set(&p, SNDRV_PCM_HW_PARAM_RATE, g_rate, g_rate);
	iv_set(&p, SNDRV_PCM_HW_PARAM_CHANNELS, g_ch, g_ch);
	iv_set(&p, SNDRV_PCM_HW_PARAM_BUFFER_SIZE, g_buf, g_buf);
	iv_set(&p, SNDRV_PCM_HW_PARAM_PERIOD_SIZE, g_period, g_period);
	iv_set(&p, SNDRV_PCM_HW_PARAM_PERIODS, g_buf / g_period, g_buf / g_period);

	r = ioctl(pcmfd, SNDRV_PCM_IOCTL_HW_REFINE, &p);
	if (r < 0) return -1;
	r = ioctl(pcmfd, SNDRV_PCM_IOCTL_HW_PARAMS, &p);
	if (r < 0) return -1;

	/* 回读硬件真正给的尺寸 */
	g_buf = p.intervals[SNDRV_PCM_HW_PARAM_BUFFER_SIZE - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL].max;
	g_period = p.intervals[SNDRV_PCM_HW_PARAM_PERIOD_SIZE - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL].max;
	/* 关键：start_threshold 必须设成 buf-period。
	 * 不设的话内核默认值是 1 个 period，第一次 writei 就启动 DMA，ALSA 缓冲里只有
	 * 85 ms 的货，上游（ffmpeg → 管道）随便抖一下就是 EPIPE，一条日志里连续
	 * "xrun #1 #2 #3" 就是这么来的。设成 buf-period 后，起播前先把缓冲垫满。 */
	{
		struct snd_pcm_sw_params sp;

		memset(&sp, 0, sizeof sp);
		sp.tstamp_mode   = SNDRV_PCM_TSTAMP_NONE;
		sp.period_step   = 1;
		sp.avail_min     = g_period;
		sp.start_threshold = g_buf > g_period ? g_buf - g_period : g_period;
		sp.stop_threshold  = g_buf;
		sp.silence_threshold = 0;
		sp.silence_size  = 0;
		if (ioctl(pcmfd, SNDRV_PCM_IOCTL_SW_PARAMS, &sp) < 0)
			fprintf(stderr, "aout: sw_params: %s（继续，但起播可能欠垫）\n",
				strerror(errno));
		else if (!g_quiet)
			fprintf(stderr, "aout: 起播门槛 %.0f ms（缓冲 %.0f ms）\n",
				sp.start_threshold * 1000.0 / g_rate,
				g_buf * 1000.0 / g_rate);
	}
	if (ioctl(pcmfd, SNDRV_PCM_IOCTL_PREPARE, 0) < 0) return -1;
	return 0;
}

/* ---------- 声卡热插拔自愈 ----------
 * USB 声卡拔了再插，card 号会变（3→5），死记的 /dev/snd/pcmC3D0p 立刻 ENODEV。
 * 与其让人手动改设备、重开播放器，不如记住这张卡的"身份"：
 *   usbid —— /proc/asound/cardN/usbid，同一颗 UAC 卡换号换口都不变
 *   id    —— /proc/asound/cardN/id（板载 codec、HDMI 靠它）
 * 掉线后按身份重新找节点，找到就 hw_setup 续上；没找到就按采样率静默消费
 * ring（内容时钟照走，上游 ffmpeg 不会堵住视频），每 500 ms 再试一次。
 */
static char g_dev_id[64], g_dev_usbid[32];
static int    g_dev_offline;   /* 1 = 现在没有可用的 pcm 节点 */
static double g_retry_t;       /* 上次尝试重开的墙钟（限频 0.5 s） */
static double g_silent_t0;     /* 静默消费的基准时刻 */
static long   g_silent_n;      /* 静默消费累计帧（相对基准） */
static long   g_dev_delay;     /* 掉线瞬间 ALSA 缓冲里还压着多少帧没播 */

static long pcm_delay(void);

static int card_of(const char *path)
{
	const char *p = strstr(path, "pcmC");

	if (!p) return -1;
	return atoi(p + 4);
}

static int read_attr(int card, const char *name, char *out, size_t n)
{
	char f[64], b[64];
	ssize_t r;
	int fd;

	snprintf(f, sizeof f, "/proc/asound/card%d/%s", card, name);
	fd = open(f, O_RDONLY);
	if (fd < 0) return -1;
	r = read(fd, b, sizeof b - 1);
	close(fd);
	if (r <= 0) return -1;
	b[r] = 0;
	while (r > 0 && (b[r - 1] == '\n' || b[r - 1] == '\r')) b[--r] = 0;
	snprintf(out, n, "%s", b);
	return 0;
}

/* 记下当前设备的身份：热插拔后靠它认人，不认 /dev 里的编号 */
static void dev_identify(void)
{
	int card = card_of(g_dev);

	g_dev_id[0] = g_dev_usbid[0] = 0;
	if (card < 0) return;
	read_attr(card, "id", g_dev_id, sizeof g_dev_id);
	read_attr(card, "usbid", g_dev_usbid, sizeof g_dev_usbid);
}

/* 扫一遍 /proc/asound，找符合要求的节点。
 *   want = 0  按身份匹配（usbid 优先，其次 id）
 *   want = 1  任意 USB 卡（UAC 的 usbid 只在 USB 卡下出现）
 *   want = -1 任意有 pcmC*D0p 的卡
 * 找到 0 并写路径，找不到 -1。 */
static int dev_scan(int want, char *out, size_t n)
{
	int c;

	for (c = 0; c < 32; c++) {
		char id[64], usb[32], p[64];
		struct stat st;
		int is_usb;

		if (read_attr(c, "id", id, sizeof id) < 0) continue;
		is_usb = read_attr(c, "usbid", usb, sizeof usb) == 0;
		if (want >= 0 && (want ? !is_usb : is_usb)) continue;
		if (want == 0) {
			/* 有 usbid 就只认 usbid：同一颗 USB 卡换卡号/换口都追得上 */
			if (g_dev_usbid[0]) {
				if (!is_usb || strcmp(usb, g_dev_usbid)) continue;
			} else if (g_dev_id[0] && strcmp(id, g_dev_id)) {
				continue;
			}
		}
		snprintf(p, sizeof p, "/dev/snd/pcmC%dD0p", c);
		if (stat(p, &st) < 0) continue;
		snprintf(out, n, "%s", p);
		return 0;
	}
	return -1;
}

/* 按身份找"这个节点现在叫什么"。找到 0，设备不在 -1。
 * 只在"同一个身份"里找回，不会因为 USB 卡拔掉就把声音甩到 HDMI 上——
 * 用户的预期是"插回来接着响"，不是"自己换一个设备出声"。 */
static int dev_locate(char *out, size_t n)
{
	if (!g_dev_id[0] && !g_dev_usbid[0])
		/* 起播时就没有任何声卡身份（默认路径本来就不存在）：谁先出现就用谁 */
		return dev_scan(1, out, n) == 0 ? 0 : dev_scan(-1, out, n);
	return dev_scan(0, out, n);
}

/* USB 声卡（UAC）自带硬件音量，重新插上时只有 40% 左右：重开必须再推一次，
 * 否则"插回去声音变小"又变成一个新的怪现象。 */
static void dev_hw_volume(void)
{
	char cmd[160];
	int card = card_of(g_dev);

	if (card < 0 || !g_dev_usbid[0]) return;   /* 只有 USB 卡有这一档 */
	snprintf(cmd, sizeof cmd,
		 "amixer -c %d sset PCM 100%% unmute >/dev/null 2>&1", card);
	if (system(cmd) != 0)
		errno = 0;   /* 没有 amixer / 没 PCM 控件：本地增益还在，不影响出声 */
}

/* 设备掉线：记下还没播完的那一截，关 fd，进离线态。之后由 play_thread 重开。 */
static void dev_gone(const char *why)
{
	g_dev_delay = pcmfd >= 0 ? pcm_delay() : 0;
	if (pcmfd >= 0) { close(pcmfd); pcmfd = -1; }
	if (g_dev_offline) return;
	g_dev_offline = 1;
	g_silent_n = 0;
	g_retry_t = 0;                     /* 下一轮马上试一次 */
	fprintf(stderr, "aout: 声卡掉线（%s）—— 画面继续，%s插回来自动续上\n",
		why, g_dev_usbid[0] ? "USB 声卡" : "设备");
}

/* 已写但还没播出去的帧。
 * SNDRV_PCM_IOCTL_DELAY 是 _IOR（内核 put_user 到你给的指针），arg 传 NULL 会 -EFAULT，
 * 于是 delay 恒 0、played_ms 虚高——x86 上就是这么暴露的。 */
static long pcm_delay(void)
{
	snd_pcm_sframes_t d = 0;
	ioctl(pcmfd, SNDRV_PCM_IOCTL_HWSYNC, 0);
	if (ioctl(pcmfd, SNDRV_PCM_IOCTL_DELAY, &d) < 0)
		return 0;
	return d < 0 ? 0 : (long)d;
}

static long played_frames(void)
{
	long w, d;
	pthread_mutex_lock(&lk);
	w = g_written;
	pthread_mutex_unlock(&lk);
	d = pcm_delay();
	return w - d < 0 ? 0 : w - d;
}

/* 重开：成功 0（音频无缝续上），设备还不在一律 -1。每 0.5 s 最多试一次。 */
static int dev_reopen(void)
{
	char path[128];
	double now = now_s();
	int card;

	if (now - g_retry_t < 0.5) return -1;
	g_retry_t = now;

	if (dev_locate(path, sizeof path) < 0) return -1;
	if (strcmp(path, g_dev))
		snprintf(g_dev_path, sizeof g_dev_path, "%s", path);
	if (hw_setup() < 0) {
		if (pcmfd >= 0) { close(pcmfd); pcmfd = -1; }
		return -1;
	}
	dev_identify();
	dev_hw_volume();
	/* 掉线那一刻缓冲里还压着 g_dev_delay 帧没播；新 fd 的 delay 是 0，
	 * 不扣掉这一截，played_ms 会往回跳一个 buffer 深度（≈340 ms），
	 * 画面侧（aclk 慢环）会跟着错一小段。 */
	pthread_mutex_lock(&lk);
	g_written -= g_dev_delay;
	if (g_written < 0) g_written = 0;
	pthread_mutex_unlock(&lk);
	g_dev_delay = 0;
	g_silent_n = 0;
	g_dev_offline = 0;
	/* 掉线时正在硬件暂停：新 fd 是 PREPARED，得把暂停补回去 */
	if (g_paused && g_pause_mode == 1)
		ioctl(pcmfd, SNDRV_PCM_IOCTL_PAUSE, AOUT_PAUSE_ON);
	card = card_of(g_dev);
	if (!g_quiet)
		fprintf(stderr, "aout: 声卡回来了 → %s（card%d %s %s），音频续上\n",
			g_dev, card, g_dev_id[0] ? g_dev_id : "?",
			g_dev_usbid[0] ? g_dev_usbid : "");
	return 0;
}

/* 没设备的这段时间：ring 照吃、内容时钟照走。
 * 不这么做的话 ring 1 s 就满 → 读线程停 → 上游 ffmpeg 卡死在 write(fifo) 上，
 * 视频那条管道一起停，等于拔一次声卡把整部片子冻住。 */
static void silent_consume(unsigned int frames)
{
	double target, w;

	if (g_silent_n == 0) g_silent_t0 = now_s();
	g_silent_n += frames;
	target = g_silent_t0 + (double)g_silent_n / g_rate;
	w = target - now_s();
	if (w > 0) {
		struct timespec ts;

		ts.tv_sec = (time_t)w;
		ts.tv_nsec = (long)((w - (double)ts.tv_sec) * 1e9);
		nanosleep(&ts, NULL);
	} else if (w < -1.0) {          /* 落后超过 1 s（暂停/卡顿之后）：重设基准 */
		g_silent_t0 = now_s();
		g_silent_n = 0;
	}
	pthread_mutex_lock(&lk);
	g_written += frames;             /* 内容位置照涨，重开后 played_ms 才连续 */
	pthread_mutex_unlock(&lk);
}

/* ---------- 音量：本地整数增益，0..200 ----------------------------------
 * 板子没有可写的主音量（TDMOUT_B Lane 已被写死在 100%），片源又常常只剩
 * -6..-18dBFS，所以允许超过 100 继续补：>100 是会硬削波的，只在片源特别
 * 小声时用，正常片子的电平补偿在 ffmpeg 侧做（play.sh 的 AGAIN）。
 */

static void scale_s16(short *s, unsigned int frames, int vol)
{
	unsigned int i, n = frames * g_ch;
	for (i = 0; i < n; i++) {
		int v = (int)s[i] * vol / 100;
		s[i] = v > 32767 ? 32767 : v < -32768 ? -32768 : v;
	}
}

static void scale_s32(int *s, unsigned int frames, int vol)
{
	unsigned int i, n = frames * g_ch;
	for (i = 0; i < n; i++) {
		long long v = (long long)s[i] * vol / 100;
		s[i] = v > 2147483647LL ? 2147483647 : v < -2147483648LL ? -2147483648 : (int)v;
	}
}

/* ---------- 播放线程：非阻塞写 + 进度看门狗 ---------- */

static int write_all_frames(const void *buf, unsigned int frames)
{
	struct snd_xferi xf;
	unsigned int done = 0;
	double last_prog = now_s();

	while (done < frames && !g_quit) {
		xf.buf = (void *)((char *)buf + (size_t)done * g_frame_bytes);
		xf.frames = frames - done;
		xf.result = 0;
		if (ioctl(pcmfd, SNDRV_PCM_IOCTL_WRITEI_FRAMES, &xf) < 0) {
			if (errno == EINTR) continue;
			if (errno == EAGAIN) {
				/* ALSA 缓冲满（上游快过声卡）才有这个，等它空出来。
				 * 但要防"假死"：设备还在、节点还在，却一帧也塞不进去
				 * （urb 挂不上时就是这样），一直 EAGAIN 到天荒地老。
				 * 1.2 s 没进过一帧就按掉线处理，让 dev_reopen 重开。 */
				struct pollfd pfd;
				int pr;

				pfd.fd = pcmfd;
				pfd.events = POLLOUT;
				pfd.revents = 0;
				pr = poll(&pfd, 1, 100);
				if (pr < 0 && errno == EINTR) continue;
				if (pr <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) {
					if (now_s() - last_prog > 1.2) {
						fprintf(stderr, "aout: writei 卡死 %.1f s 一帧没写进去（声卡假死），按掉线重开\n",
							now_s() - last_prog);
						errno = 0;
						return -2;
					}
				}
				continue;
			}
			if (errno == EPIPE) {          /* xrun：补一次 prepare 继续，别退出 */
				pthread_mutex_lock(&lk);
				g_xrun++;
				g_underruns_recovered++;
				pthread_mutex_unlock(&lk);
				ioctl(pcmfd, SNDRV_PCM_IOCTL_PREPARE, 0);
				if (!g_quiet) {
					size_t used;

					pthread_mutex_lock(&rlk);
					used = g_ring_used;
					pthread_mutex_unlock(&rlk);
					fprintf(stderr, "aout: xrun #%d，已 prepare 恢复（距上次写入 %.0f ms，ring 水位 %zu 帧 %.0f ms）\n",
						g_xrun,
						g_last_ok > 0 ? (now_s() - g_last_ok) * 1000.0 : -1.0,
						used, used * 1000.0 / g_rate);
				}
				continue;
			}
			if (errno == ESTRPIPE || errno == EBADFD) {
				/* USB 卡 resume 后常见：补一次 prepare 就能继续 */
				if (ioctl(pcmfd, SNDRV_PCM_IOCTL_PREPARE, 0) == 0) continue;
				return -2;             /* prepare 都失败 → 按掉线处理 */
			}
			if (errno == EINVAL || errno == ENODEV || errno == EBADF) {
				/* 设备被拔了：节点消失报 ENODEV，缓冲在飞的时候断开报 EINVAL。
				 * 不是"参数配错了该退出"，交给 play_thread 重开。 */
				if (!g_quiet) {
					struct snd_pcm_status st;

					memset(&st, 0, sizeof st);
					ioctl(pcmfd, SNDRV_PCM_IOCTL_STATUS, &st);
					fprintf(stderr, "aout: writei %s：要写 %u 帧(period=%lu "
						"buffer=%lu fmt=%u rate=%u ch=%u) 状态=%d result=%ld\n",
						strerror(errno), frames - done,
						(unsigned long)g_period, (unsigned long)g_buf,
						g_fmt, g_rate, g_ch, st.state, (long)xf.result);
				}
				return -2;
			}
			return -1;
		}
		if (xf.result > 0) last_prog = now_s();   /* 看门狗：真的塞进去了才刷新 */
		done += xf.result;
		pthread_mutex_lock(&lk);
		g_written += xf.result;
		pthread_mutex_unlock(&lk);
	}
	return 0;
}

/* ---------- ring：读上游 与 写 ALSA 必须分家 ----------
 *
 * 老结构是一条线程 read() 完立刻 writei()：读管道的那几毫秒里 ALSA 缓冲在同步流失，
 * 上游抖一下（ffmpeg 起播、磁盘/网络一顿）就直接 EPIPE。现在读线程只管往 ring 里灌，
 * 写线程永远有货可写，ALSA 缓冲能一直垫满，抖动靠 ring 吸收。
 * 单位一律用"帧"，省得去算跨环时把一帧劈两半。
 */

static int ring_init(void)
{
	/* 抖动余量：原来固定 1 s，只够垫 ffmpeg 的小顿。
	 * 码率尖峰（如 10.5s 处 0.8s 要 11MB，盒子 100Mbit 得读 1.1s）时
	 * 音频 ffmpeg 冲不过去，1 s ring 一空就冻在那一刻、永久落后 2~3 s。
	 * 现在 AVMODE 下音频 ffmpeg 不挂 -re，可以把这圈 ring 灌满，
	 * 尖峰用 3 s 余量垫过去；played_ms 只认写进 ALSA 的帧（不是 ring），
	 * 所以 ring 变大不影响音画对齐/起播。AOUT_RING_MS 可调（默认 3000）。 */
	size_t frames;
	{
		const char *e = getenv("AOUT_RING_MS");
		long ms = (e && *e) ? atol(e) : 3000;

		if (ms < 200) ms = 200;
		if (ms > 15000) ms = 15000;
		frames = (size_t)(g_rate ? (unsigned long long)g_rate * (unsigned long long)ms / 1000 : 48000);
	}

	if (frames < g_period * 4) frames = g_period * 4;
	g_ring = malloc(frames * g_frame_bytes);
	if (!g_ring) return -1;
	g_ring_cap = frames;
	g_ring_rd = g_ring_wr = g_ring_used = 0;
	g_in_eof = 0;
	return 0;
}

static void *read_thread(void *arg)
{
	(void)arg;
	pthread_setname_np(pthread_self(), "aout-read");
	if (aout_dbg())
		fprintf(stderr, "aout-read: 线程启动 fd=%d\n", g_in_fd);
	while (!g_quit && !g_in_eof) {
		size_t space, cont;

		/* 起播/seek 对齐闸门：视频首帧还没上屏前不往上取，ffmpeg 写满
		 * 管道就停在那里（背压），音频内容不会跑到画面前头去。 */
		if (g_gate) {
			struct timespec ts;

			pthread_mutex_lock(&rlk);
			while (g_gate && !g_quit && !g_in_eof) {
				clock_gettime(CLOCK_REALTIME, &ts);
				ts.tv_nsec += 100 * 1000000L;
				if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
				pthread_cond_timedwait(&rcv, &rlk, &ts);
			}
			pthread_mutex_unlock(&rlk);
			if (g_quit || g_in_eof) break;
		}

		pthread_mutex_lock(&rlk);
		space = g_ring_cap - g_ring_used;
		while (!space && !g_quit && !g_in_eof) {
			struct timespec ts;
			clock_gettime(CLOCK_REALTIME, &ts);
			ts.tv_nsec += 200 * 1000000L;      /* 200 ms 一醒，好看见 g_quit */
			if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
			pthread_cond_timedwait(&rcv, &rlk, &ts);
			space = g_ring_cap - g_ring_used;
		}
		cont = g_ring_cap - g_ring_wr;         /* 到环尾还剩多少帧 */
		pthread_mutex_unlock(&rlk);
		if (g_quit || g_in_eof) break;
		if (cont > space) cont = space;
		if (!cont) {                           /* 正好写到环尾：绕回 0 */
			pthread_mutex_lock(&rlk);
			g_ring_wr = 0;
			pthread_mutex_unlock(&rlk);
			continue;
		}

		{
			ssize_t n = read(g_in_fd,
					 (char *)g_ring + g_ring_wr * g_frame_bytes,
					 cont * g_frame_bytes);
			if (n == 0) {                  /* 上游 EOF = 播完 */
				pthread_mutex_lock(&rlk);
				g_in_eof = 1;
				pthread_mutex_unlock(&rlk);
				pthread_cond_broadcast(&rcv);
				pthread_cond_broadcast(&cv);
				break;
			}
			if (n < 0) {
				if (errno == EINTR) continue;
				fprintf(stderr, "aout: 输入: %s\n", strerror(errno));
				pthread_mutex_lock(&rlk);
				g_in_eof = 1;
				pthread_mutex_unlock(&rlk);
				pthread_cond_broadcast(&rcv);
				break;
			}
			{
				size_t got = (size_t)n / g_frame_bytes;
				g_fed += (long)got;
				pthread_mutex_lock(&rlk);
				g_ring_wr = (g_ring_wr + got) % g_ring_cap;
				g_ring_used += got;
				pthread_mutex_unlock(&rlk);
				pthread_cond_broadcast(&rcv);
			}
		}
	}
	return NULL;
}

static void *play_thread(void *arg)
{
	unsigned int chunk = g_period;                 /* 一次一个 period，够大够省 */
	size_t chunk_bytes = (size_t)chunk * g_frame_bytes;
	char *buf = malloc(chunk_bytes);
	double t0 = now_s();

	(void)arg;
	if (!buf) die("malloc");
	pthread_setname_np(pthread_self(), "aout-play");
	if (aout_dbg())
		fprintf(stderr, "aout-play: 线程启动 chunk=%u chunk_bytes=%zu pcmfd=%d ring_cap=%zu\n",
			chunk, chunk_bytes, pcmfd, g_ring_cap);

	while (!g_quit) {
		unsigned int frames;
		int eof;
		{
			static double dbg_t;
			double nt = now_s();

			if (dbg_t == 0) dbg_t = nt;
			if (aout_dbg() && nt - dbg_t >= 2.0) {
				dbg_t = nt;
				pthread_mutex_lock(&rlk);
				fprintf(stderr, "aout-play: ring=%zu/%zu drop=%d paused=%d "
					"pcmfd=%d written=%ld\n",
					g_ring_used, g_ring_cap, g_drop_req,
					g_paused, pcmfd, g_written);
				pthread_mutex_unlock(&rlk);
			}
		}

		/* seek：闸门放下、ring 已清空后由这里动手 —— DROP 必须在写线程
		 * 里做，别在别人的线程上跟 writei 抢同一个 pcm。 */
		if (g_drop_req) {
			if (pcmfd >= 0) {
				ioctl(pcmfd, SNDRV_PCM_IOCTL_DROP, 0);
				ioctl(pcmfd, SNDRV_PCM_IOCTL_PREPARE, 0);
			}
			pthread_mutex_lock(&lk);
			g_written = 0;		/* 位置重新从 0 数：新片段的 0 秒 */
			g_frozen_ms = -1;
			g_pause_mode = 0;
			pthread_mutex_unlock(&lk);
			g_drop_req = 0;		/* 最后才清：调用方靠它判断落地 */
			pthread_cond_broadcast(&cv);
			pthread_cond_broadcast(&rcv);
			continue;
		}

		if (g_paused) {
			pthread_mutex_lock(&lk);
			if (g_pause_mode == 2) {              /* 兜底：写静音占住 dma */
				pthread_mutex_unlock(&lk);
				memset(buf, 0, chunk_bytes);
				write_all_frames(buf, chunk);
				continue;
			}
			pthread_mutex_unlock(&lk);
			/* 等 resume：rcv/cv 两边都可能在叫 */
			pthread_mutex_lock(&rlk);
			while (g_paused && !g_quit) {
				struct timespec ts;
				clock_gettime(CLOCK_REALTIME, &ts);
				ts.tv_nsec += 100 * 1000000L;
				if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
				pthread_cond_timedwait(&rcv, &rlk, &ts);
			}
			pthread_mutex_unlock(&rlk);
			continue;
		}

		/* 从 ring 取货：等够一个 period 再写，EOF 时把尾巴也放出去 */
		pthread_mutex_lock(&rlk);
		while (!g_quit && g_ring_used < chunk && !g_in_eof && !g_paused) {
			struct timespec ts;
			clock_gettime(CLOCK_REALTIME, &ts);
			ts.tv_nsec += 200 * 1000000L;
			if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
			pthread_cond_timedwait(&rcv, &rlk, &ts);
		}
		frames = g_ring_used < chunk ? (unsigned int)g_ring_used : chunk;
		eof = g_in_eof && g_ring_used == frames;
		if (frames) {
			size_t first = g_ring_cap - g_ring_rd;
			if (first > frames) first = frames;
			memcpy(buf, (char *)g_ring + g_ring_rd * g_frame_bytes,
			       first * g_frame_bytes);
			if (first < frames)
				memcpy(buf + first * g_frame_bytes, g_ring,
				       (frames - first) * g_frame_bytes);
			g_ring_rd = (g_ring_rd + frames) % g_ring_cap;
			g_ring_used -= frames;
		}
		pthread_mutex_unlock(&rlk);
		if (frames) pthread_cond_broadcast(&rcv);   /* 叫醒读线程：空出位置了 */

		if (!frames) {                                /* EOF 且 ring 空了 */
			if (eof) {
				g_quit = 1;
				if (g_listen >= 0) shutdown(g_listen, SHUT_RDWR);
			}
			continue;
		}

		{
			int vol;
			pthread_mutex_lock(&lk);
			vol = g_vol;
			pthread_mutex_unlock(&lk);
			if (vol != 100) {
				if (g_fmt == SNDRV_PCM_FORMAT_S16_LE)
					scale_s16((short *)buf, frames, vol);
				else
					scale_s32((int *)buf, frames, vol);
			}
		}

		if (pcmfd < 0) {
			/* 声卡不在（拔了/还没插回来）：静默消费这一块，别让上游堵住。
			 * 每次最多试重开一次（内部限频），插回来就接着出声。 */
			if (dev_reopen() == 0) {
				if (write_all_frames(buf, frames) < 0)
					dev_gone("重开后 writei");
			} else {
				silent_consume(frames);
			}
			g_last_ok = now_s();
			continue;
		}

		if (write_all_frames(buf, frames) < 0) {
			dev_gone(errno ? strerror(errno) : "writei 失败");
			continue;              /* 下一轮起走"静默消费 + 重开" */
		}
		g_last_ok = now_s();
	}
	free(buf);

	if (!g_quiet) {
		double dt = now_s() - t0;
		double wd = g_written * 1000.0 / g_rate / 1000.0;
		fprintf(stderr, "aout: 退出 wall=%.2fs 写入=%.2fs 差=%+.0f ms(≈buffer 深度) xrun=%d\n",
			dt, wd, (wd - dt) * 1000.0, g_xrun);
	}
	return NULL;
}

/* ---------- 控制口（只有独立模式有：内嵌时由播放器直接调本模块的 API） ---------- */

#ifndef AOUT_EMBED
struct cmd_ctx { int fd; };

static void reply(int fd, const char *json)
{
	size_t n = strlen(json);
	while (n) {
		ssize_t w = write(fd, json, n);
		if (w <= 0) return;
		json += w;
		n -= (size_t)w;
	}
}

static void do_status(int fd)
{
	char b[512];
	long played = g_frozen_ms >= 0 ? g_frozen_ms * g_rate / 1000 : played_frames();
	long d = pcm_delay();
	int paused, vol, xrun;
	struct snd_pcm_status st;

	memset(&st, 0, sizeof st);
	ioctl(pcmfd, SNDRV_PCM_IOCTL_STATUS, &st);
	pthread_mutex_lock(&lk);
	paused = g_paused;
	vol = g_vol;
	xrun = g_xrun;
	pthread_mutex_unlock(&lk);

	snprintf(b, sizeof b,
		 "{\"state\":\"%s\",\"pause\":%d,\"played_ms\":%ld,\"delay_ms\":%ld,"
		 "\"buffer_ms\":%.1f,\"period_ms\":%.1f,\"vol\":%d,\"xrun\":%d,"
		 "\"rate\":%u,\"ch\":%u,\"written\":%ld}\n",
		 st.state == SNDRV_PCM_STATE_RUNNING ? "RUNNING" :
		 st.state == SNDRV_PCM_STATE_PAUSED  ? "PAUSED"  :
		 st.state == SNDRV_PCM_STATE_XRUN    ? "XRUN"    :
		 st.state == SNDRV_PCM_STATE_PREPARED? "PREPARED": "OTHER",
		 paused, played * 1000 / g_rate, d * 1000 / g_rate,
		 g_buf * 1000.0 / g_rate, g_period * 1000.0 / g_rate,
		 vol, xrun, g_rate, g_ch, g_written);
	reply(fd, b);
}
#endif /* !AOUT_EMBED */

/* 注意：不能在持 lk 的情况下调 played_frames()——它自己会锁 lk（非递归互斥），
 * 板上第一次测就死在这：pause 一条命令直接把进程锁死。位置先算，再动状态。 */
static void set_pause(int on)
{
	int mode;
	long frozen;

	pthread_mutex_lock(&lk);
	if (on && g_paused) { pthread_mutex_unlock(&lk); return; }
	if (!on && !g_paused) { pthread_mutex_unlock(&lk); return; }
	pthread_mutex_unlock(&lk);

	if (on) {
		frozen = played_frames() * 1000 / g_rate;
		/* 先试硬件暂停：dma 停住、ring 不动，resume 后是连续的 */
		if (ioctl(pcmfd, SNDRV_PCM_IOCTL_PAUSE, AOUT_PAUSE_ON) == 0)
			mode = 1;
		else
			mode = 2;   /* dai 不认 pause：退化成写静音，保住 dma 不欠载 */
		pthread_mutex_lock(&lk);
		g_pause_mode = mode;
		g_paused = 1;
		g_frozen_ms = frozen;
		pthread_mutex_unlock(&lk);
		if (!g_quiet && mode == 2)
			fprintf(stderr, "aout: 硬件 PAUSE 不支持(%s)，用静音兜底\n", strerror(errno));
	} else {
		pthread_mutex_lock(&lk);
		mode = g_pause_mode;
		g_paused = 0;
		g_frozen_ms = -1;
		g_pause_mode = 0;
		pthread_cond_broadcast(&cv);
		pthread_mutex_unlock(&lk);
		pthread_cond_broadcast(&rcv);
		if (mode == 1)
			ioctl(pcmfd, SNDRV_PCM_IOCTL_PAUSE, AOUT_PAUSE_OFF);
	}
}

static void set_vol(int v)
{
	if (v < 0) v = 0;
	if (v > 200) v = 200;
	pthread_mutex_lock(&lk);
	g_vol = v;
	pthread_mutex_unlock(&lk);
}

#ifndef AOUT_EMBED
/* 返回 1 = 要退出 */
static int handle_line(int fd, char *line)
{
	char *a = strtok(line, " \t\r\n");
	char *b = strtok(NULL, " \t\r\n");

	if (!a) return 0;
	if (!strcmp(a, "status")) { do_status(fd); return 0; }
	if (!strcmp(a, "pause"))  { set_pause(1); reply(fd, "{\"ok\":1}\n"); return 0; }
	if (!strcmp(a, "resume")) { set_pause(0); reply(fd, "{\"ok\":1}\n"); return 0; }
	if (!strcmp(a, "toggle")) {
		int p;
		pthread_mutex_lock(&lk); p = g_paused; pthread_mutex_unlock(&lk);
		set_pause(!p);
		reply(fd, "{\"ok\":1}\n");
		return 0;
	}
	if (!strcmp(a, "vol") && b) {
		int cur, nv;
		pthread_mutex_lock(&lk); cur = g_vol; pthread_mutex_unlock(&lk);
		if (b[0] == '+' || b[0] == '-')
			nv = cur + atoi(b);       /* 相对：算在模块内部，调用方不做读改写 */
		else
			nv = atoi(b);
		set_vol(nv);
		pthread_mutex_lock(&lk); nv = g_vol; pthread_mutex_unlock(&lk);
		{
			char r[64];
			snprintf(r, sizeof r, "{\"ok\":1,\"vol\":%d}\n", nv);
			reply(fd, r);
		}
		return 0;
	}
	if (!strcmp(a, "quit")) { g_quit = 1; reply(fd, "{\"ok\":1}\n"); return 1; }
	reply(fd, "{\"error\":\"unknown\"}\n");
	return 0;
}

static int ctl_serve(void)
{
	struct sockaddr_un sa;
	int lfd, cfd;
	char line[256];

	unlink(g_sock);
	lfd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (lfd < 0) die("socket");
	memset(&sa, 0, sizeof sa);
	sa.sun_family = AF_UNIX;
	snprintf(sa.sun_path, sizeof sa.sun_path, "%s", g_sock);
	if (bind(lfd, (struct sockaddr *)&sa, sizeof sa) < 0) die("bind");
	chmod(g_sock, 0666);
	if (listen(lfd, 8) < 0) die("listen");
	g_listen = lfd;

	while (!g_quit) {
		cfd = accept(lfd, NULL, NULL);
		if (cfd < 0) { if (errno == EINTR) continue; break; }
		for (;;) {                       /* 一个连接多条命令，短连接也行 */
			ssize_t n = read(cfd, line, sizeof line - 1);
			if (n <= 0) break;
			line[n] = 0;
			if (handle_line(cfd, line)) break;
		}
		close(cfd);
	}
	close(lfd);
	unlink(g_sock);
	return 0;
}

#endif /* !AOUT_EMBED */

#ifndef AOUT_EMBED
int main(int argc, char **argv)
{
	const char *e;
	pthread_t th;

	if (argc > 1 && (!strcmp(argv[1], "-h") || !strcmp(argv[1], "--help"))) {
		fprintf(stderr,
			"aout: 从 stdin 读 PCM 直接喂 ALSA 硬件，控制口 %s\n"
			"  AOUT_DEV/RATE/CH/FMT/BUFFER/PERIOD/VOL/SOCK/QUIET\n"
			"  命令: status pause resume toggle vol N|+N|-N quit\n", g_sock);
		return 0;
	}
	if ((e = getenv("AOUT_DEV")) && *e)
		snprintf(g_dev_path, sizeof g_dev_path, "%s", e);
	if ((e = getenv("AOUT_SOCK")))   g_sock = e;
	if ((e = getenv("AOUT_RATE")))   g_rate = (unsigned)atoi(e);
	if ((e = getenv("AOUT_CH")))     g_ch = (unsigned)atoi(e);
	if ((e = getenv("AOUT_BUFFER"))) g_buf = (snd_pcm_uframes_t)atoi(e);
	if ((e = getenv("AOUT_PERIOD"))) g_period = (snd_pcm_uframes_t)atoi(e);
	if ((e = getenv("AOUT_VOL")))    g_vol = atoi(e);
	if ((e = getenv("AOUT_QUIET")))  g_quiet = atoi(e);
	if ((e = getenv("AOUT_FMT"))) {
		if (!strcmp(e, "s16le")) g_fmt = SNDRV_PCM_FORMAT_S16_LE;
		else if (!strcmp(e, "s32le")) g_fmt = SNDRV_PCM_FORMAT_S32_LE;
		else if (!strcmp(e, "s24le")) g_fmt = SNDRV_PCM_FORMAT_S24_LE;
		else { fprintf(stderr, "aout: 不认识的 AOUT_FMT=%s\n", e); return 1; }
	}
	g_frame_bytes = g_ch * (g_fmt == SNDRV_PCM_FORMAT_S16_LE ? 2 : 4);
	if (g_period == 0) g_period = g_buf / 4;
	if (g_buf < g_period * 2) g_buf = g_period * 2;

	dev_identify();
	if (hw_setup() < 0) {
		/* 起播时就没有声卡：别退出，进离线态，插上自动续（见 dev_reopen） */
		if (pcmfd >= 0) { close(pcmfd); pcmfd = -1; }
		g_dev_offline = 1;
		g_retry_t = 0;
		fprintf(stderr, "aout: 起播时没有可用的声卡 %s —— 先静默，插上自动续\n",
			g_dev);
	}

	if (!g_quiet)
		fprintf(stderr, "aout: %s %u Hz %uch %s buffer=%.0f ms(%lu 帧) period=%.0f ms(%lu 帧)\n",
			g_dev, g_rate, g_ch,
			g_fmt == SNDRV_PCM_FORMAT_S16_LE ? "s16le" : "s32le",
			g_buf * 1000.0 / g_rate, (unsigned long)g_buf,
			g_period * 1000.0 / g_rate, (unsigned long)g_period);

	signal(SIGINT, on_sig);
	signal(SIGTERM, on_sig);
	signal(SIGPIPE, SIG_IGN);
	{
		struct sigaction sa;
		memset(&sa, 0, sizeof sa);
		sa.sa_handler = on_alarm;
		sa.sa_flags = 0;              /* 关键：不设 SA_RESTART */
		sigaction(SIGALRM, &sa, NULL);
	}

	if (ring_init() < 0) die("ring malloc");
	{
		pthread_t rth;

		if (pthread_create(&rth, NULL, read_thread, NULL) != 0) die("pthread_create");
		pthread_detach(rth);
	}
	if (pthread_create(&th, NULL, play_thread, NULL) != 0) die("pthread_create");
	ctl_serve();

	g_quit = 1;
	pthread_cond_broadcast(&cv);
	/* 退出：默认 DROP，不等。axg 上 DRAIN 会永久挂住（实测：进程打完退出统计后卡死在
	 * SNDRV_PCM_IOCTL_DRAIN，连接它上游的脚本一起卡住）。要收尾那 170 ms 才开 AOUT_DRAIN=1。 */
	if (getenv("AOUT_DRAIN")) {
		alarm(2);                        /* 兜底：2 s 后 EINTR 打断 */
		if (ioctl(pcmfd, SNDRV_PCM_IOCTL_DRAIN, 0) < 0 && errno == EINTR)
			fprintf(stderr, "aout: DRAIN 超时，改 DROP\n");
		alarm(0);
	} else {
		ioctl(pcmfd, SNDRV_PCM_IOCTL_DROP, 0);
	}
	pthread_join(th, NULL);
	close(pcmfd);
	return 0;
}
#endif /* !AOUT_EMBED —— 独立模式到此为止 */

/* ---------- 内嵌 API：播放器内建音频，盒上不再单独一个音频二进制 ----------
 *
 * 与独立模式的区别只有三点：PCM 从调用方给的 fd 来（不是 stdin）、
 * 不自带控制口（播放器的 /tmp/play.sock 统一转发命令）、出错 pthread_exit
 * 而不是 exit（没有声音也不能把画面带走）。
 */
#ifdef AOUT_EMBED
static pthread_t g_th, g_rt;
static int g_th_on;

int aout_open(int rate, int ch, const char *fmt, int buf, int period,
	      int vol, int quiet)
{
	const char *e;
	/* 设备可以被环境变量改：card 号是驱动加载顺序决定的，写死会翻车。
	 * 2026-11-27：x98h 上 HDMI 卡抢了 index 0，H616 模拟 codec 变成 card1，
	 * 写死的 pcmC0D0p 于是把声音灌进没接通的 HDMI —— 从头到尾没声，快进重开也没声。 */
	if ((e = getenv("AOUT_DEV")) && *e)
		snprintf(g_dev_path, sizeof g_dev_path, "%s", e);
	if (rate > 0)   g_rate = (unsigned)rate;
	if (ch > 0)     g_ch = (unsigned)ch;
	if (buf > 0)    g_buf = (snd_pcm_uframes_t)buf;
	if (period > 0) g_period = (snd_pcm_uframes_t)period;
	if (vol >= 0)   g_vol = vol;
	g_quiet = quiet;

	if (fmt) {
		if (!strcmp(fmt, "s16le"))      g_fmt = SNDRV_PCM_FORMAT_S16_LE;
		else if (!strcmp(fmt, "s32le")) g_fmt = SNDRV_PCM_FORMAT_S32_LE;
		else if (!strcmp(fmt, "s24le")) g_fmt = SNDRV_PCM_FORMAT_S24_LE;
		else return -2;
	}
	g_frame_bytes = g_ch * (g_fmt == SNDRV_PCM_FORMAT_S16_LE ? 2 : 4);
	if (g_period == 0) g_period = g_buf / 4;
	if (g_buf < g_period * 2) g_buf = g_period * 2;

	/* 暂停要能打断 ioctl，得让 SIGALRM 不带 SA_RESTART */
	{
		struct sigaction sa;

		memset(&sa, 0, sizeof sa);
		sa.sa_handler = on_alarm;
		sigemptyset(&sa.sa_mask);
		sa.sa_flags = 0;
		sigaction(SIGALRM, &sa, NULL);
	}
	signal(SIGPIPE, SIG_IGN);

	dev_identify();
	if (hw_setup() < 0) {
		/* 起播时声卡不在（USB 卡正在插拔）：先离线，play_thread 里每 0.5 s 试一次，
		 * 插上就自动出声——不用重开播放器。 */
		if (pcmfd >= 0) { close(pcmfd); pcmfd = -1; }
		g_dev_offline = 1;
		g_retry_t = 0;
		if (!g_quiet)
			fprintf(stderr, "aout: 起播时没有可用的声卡 %s —— 先静默，插上自动续\n",
				g_dev);
		return 0;
	}
	if (!g_quiet)
		fprintf(stderr, "aout: 内嵌 %s %u Hz %uch buffer=%.0f ms(%lu 帧) period=%.0f ms\n",
			g_dev, g_rate, g_ch, g_buf * 1000.0 / g_rate,
			(unsigned long)g_buf, g_period * 1000.0 / g_rate);
	return 0;
}

/* 起播放线程：从 infd 读 PCM。返回 0 成功。 */
int aout_start(int infd)
{
	g_in_fd = infd;
	/* 这里以前是 if (!pcmfd) return -1 —— 于是"重播"最容易被它坑死：
	 * 上一个播放器刚退，USB 卡的 pcm 还被它握着（EBUSY），hw_setup 失败，
	 * 新进程直接判定"只放画面"，而且音频线程根本没起，dev_reopen 也没人调，
	 * 之后 0.5 s 一次的自动重开全落空 —— 表现就是"重播没声音"，一直没声。
	 * 现在没设备也照常起线程：静默消费 + 后台重开（见 play_thread）。 */
	if (g_th_on) return 0;
	if (ring_init() < 0) return -1;
	if (pthread_create(&g_rt, NULL, read_thread, NULL) != 0) return -1;
	pthread_detach(g_rt);
	if (pthread_create(&g_th, NULL, play_thread, NULL) != 0) return -1;
	g_th_on = 1;
	return 0;
}

void aout_set_paused(int on) { set_pause(on); }
int  aout_paused(void)
{
	int p;

	pthread_mutex_lock(&lk);
	p = g_paused;
	pthread_mutex_unlock(&lk);
	return p;
}

void aout_set_vol_abs(int v) { set_vol(v); }
int  aout_vol(void)
{
	int v;

	pthread_mutex_lock(&lk);
	v = g_vol;
	pthread_mutex_unlock(&lk);
	return v;
}

/* 已播毫秒（hw_ptr 折算，不是推算）：视频侧可以拿它当从时钟 */
long aout_played_ms(void)
{
	if (pcmfd < 0) return -1;
	if (g_drop_req) return 0;	/* 正在丢缓冲重来：位置还没归零完，先当 0 */
	if (g_frozen_ms >= 0) return g_frozen_ms;
	return played_frames() * 1000L / (long)g_rate;
}

/* ---------- 闸门 / 丢弃：给播放器做音画起播对齐（seek 也走这条）---------
 * 开闸（on=0）后上游才被允许继续灌；关闸时 ffmpeg 卡在 write(fifo) 上，
 * 音频内容最多超前一个管道深度。用法见 v4l2hevc.c 的 audio_gate()。
 */
void aout_set_gate(int on)
{
	pthread_mutex_lock(&rlk);
	g_gate = on ? 1 : 0;
	pthread_mutex_unlock(&rlk);
	pthread_cond_broadcast(&rcv);
}

int aout_gate(void) { return g_gate; }

/* 已从上游吃进多少毫秒的 PCM —— 这是"音频内容的位置"，不受 ALSA 缓冲影响。
 * 起播对齐要的是它：played_ms 在 start_threshold 垫满前一直是 0。 */
long aout_fed_ms(void)
{
	if (pcmfd < 0) return -1;
	return g_fed * 1000L / (long)g_rate;
}

/* 把管道里已经躺着的旧 PCM 读掉丢弃，并清 ring —— seek 时那截是旧位置的
 * 声音，留着就会在新位置上先播 0.3 s 的老片。关闸之后再调。 */
void aout_flush_input(void)
{
	char junk[8192];
	int fl;

	pthread_mutex_lock(&rlk);
	g_ring_rd = g_ring_wr = g_ring_used = 0;
	pthread_mutex_unlock(&rlk);
	pthread_cond_broadcast(&rcv);

	if (g_in_fd < 0) return;
	fl = fcntl(g_in_fd, F_GETFL, 0);
	if (fl < 0 || (fl & O_NONBLOCK)) return;	/* 别动别人的非阻塞设置 */
	fcntl(g_in_fd, F_SETFL, fl | O_NONBLOCK);
	while (read(g_in_fd, junk, sizeof junk) > 0)
		;
	fcntl(g_in_fd, F_SETFL, fl);
}

/* 丢掉 ALSA 缓冲 + 位置归零（seek 后新片段从 0 秒算）。由 play_thread 执行，
 * 这里等它落地（最多 300 ms），免得调用方紧接着读到的还是旧 played_ms。 */
void aout_drop(void)
{
	int i;

	if (pcmfd < 0) return;
	pthread_mutex_lock(&rlk);
	g_drop_req = 1;
	pthread_mutex_unlock(&rlk);
	pthread_cond_broadcast(&rcv);
	pthread_cond_broadcast(&cv);
	for (i = 0; i < 150 && g_drop_req; i++)
		usleep(2000);
}

int aout_xrun(void)
{
	int x;

	pthread_mutex_lock(&lk);
	x = g_xrun;
	pthread_mutex_unlock(&lk);
	return x;
}

int aout_running(void) { return pcmfd >= 0; }

void aout_stop(void)
{
	if (pcmfd < 0) return;
	g_quit = 1;
	pthread_cond_broadcast(&cv);
	pthread_cond_broadcast(&rcv);
	if (g_th_on) { pthread_join(g_th, NULL); g_th_on = 0; }
	ioctl(pcmfd, SNDRV_PCM_IOCTL_DROP, 0);
	close(pcmfd);
	pcmfd = -1;
}
#endif /* AOUT_EMBED */

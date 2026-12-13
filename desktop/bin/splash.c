/*
 * splash —— 在 cage 里铺一张静态图，盖住「cage 已上屏、chromium 还没画完」的黑屏。
 *
 * 为什么自己写：
 * cage 0.1.4 不支持 layer-shell（strings /usr/bin/cage | grep -c zwlr_layer_shell
 * 为 0），所以 swaybg 这类壁纸工具挂不上；能挂的只有 xdg-shell 普通窗口。
 * 盒上又没有 wayland 头文件和 libpng 头，这里就把 wl_interface 的 ABI 手写出来，
 * 只链 libwayland-client.so.0，像素从预先转好的原始 RGBA 文件读（ffmpeg 转一次）。
 *
 * 用法：
 *   splash <raw 文件> <宽> <高> <层名>
 * 收到 SIGTERM/SIGINT 就退出；cage 会把窗口还给底下的 chromium。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/stat.h>

/* ---------------- wayland 客户端 ABI（手写，头文件缺失） ---------------- */
struct wl_interface;
struct wl_message {
	const char *name;
	const char *signature;
	const struct wl_interface **types;
};
struct wl_interface {
	const char *name;
	int version;
	int method_count;
	const struct wl_message *methods;
	int event_count;
	const struct wl_message *events;
};

struct wl_display;
struct wl_registry;
struct wl_compositor;
struct wl_surface;
struct wl_shm;
struct wl_shm_pool;
struct wl_buffer;
struct xdg_wm_base;
struct xdg_surface;
struct xdg_toplevel;

extern struct wl_interface wl_display_interface;
extern struct wl_interface wl_registry_interface;
extern struct wl_interface wl_compositor_interface;
extern struct wl_interface wl_surface_interface;
extern struct wl_interface wl_shm_interface;
extern struct wl_interface wl_shm_pool_interface;
extern struct wl_interface wl_buffer_interface;

extern struct wl_display *wl_display_connect(const char *name);
extern void wl_display_disconnect(struct wl_display *d);
extern int wl_display_dispatch(struct wl_display *d);
extern int wl_display_roundtrip(struct wl_display *d);
extern int wl_display_flush(struct wl_display *d);
extern struct wl_proxy *wl_proxy_marshal_flags(struct wl_proxy *p, uint32_t opcode,
					       const struct wl_interface *iface,
					       uint32_t version, uint32_t flags, ...);
extern void wl_proxy_destroy(struct wl_proxy *p);
extern int wl_proxy_add_listener(struct wl_proxy *p, void (**impl)(void), void *data);
extern uint32_t wl_proxy_get_version(struct wl_proxy *p);
/* wl_registry_bind 在头文件里是 inline 包装，不是导出符号，这里自己实现：
 * wl_registry::bind(name:uint, interface:string, version:uint, id:new_id) */
static struct wl_proxy *reg_bind(struct wl_registry *r, uint32_t name,
				 const struct wl_interface *iface, uint32_t version)
{
	return wl_proxy_marshal_flags((struct wl_proxy *)r, 0, iface, version, 0,
				      name, iface->name, version, NULL);
}

/* ---------------- xdg-shell 接口表 ---------------- */
static const struct wl_interface xdg_toplevel_interface;
static const struct wl_interface xdg_surface_interface;
static const struct wl_interface xdg_wm_base_interface;

static const struct wl_message xdg_wm_base_requests[] = {
	{ "destroy", "", NULL },
	{ "create_positioner", "n", (const struct wl_interface *[]){ NULL } },
	{ "get_xdg_surface", "no", (const struct wl_interface *[]){
		&xdg_surface_interface, &wl_surface_interface } },
	{ "pong", "u", NULL },
};
static const struct wl_message xdg_wm_base_events[] = {
	{ "ping", "u", NULL },
};
static const struct wl_interface xdg_wm_base_interface = {
	"xdg_wm_base", 1, 4, xdg_wm_base_requests, 1, xdg_wm_base_events,
};

static const struct wl_message xdg_surface_requests[] = {
	{ "destroy", "", NULL },
	{ "get_toplevel", "n", (const struct wl_interface *[]){ &xdg_toplevel_interface } },
	{ "get_popup", "n?oo", (const struct wl_interface *[]){
		NULL, &xdg_surface_interface, NULL } },
	{ "set_window_geometry", "iiii", NULL },
	{ "ack_configure", "u", NULL },
};
static const struct wl_message xdg_surface_events[] = {
	{ "configure", "u", NULL },
};
static const struct wl_interface xdg_surface_interface = {
	"xdg_surface", 1, 5, xdg_surface_requests, 1, xdg_surface_events,
};

static const struct wl_message xdg_toplevel_requests[] = {
	{ "destroy", "", NULL },
	{ "set_parent", "?o", (const struct wl_interface *[]){ &xdg_toplevel_interface } },
	{ "set_title", "s", NULL },
	{ "set_app_id", "s", NULL },
	{ "show_window_menu", "ouii", NULL },
	{ "move", "ou", NULL },
	{ "resize", "ouu", NULL },
	{ "set_max_size", "ii", NULL },
	{ "set_min_size", "ii", NULL },
	{ "set_maximized", "", NULL },
	{ "unset_maximized", "", NULL },
	{ "set_fullscreen", "?o", NULL },
	{ "unset_fullscreen", "", NULL },
	{ "set_minimized", "", NULL },
};
static const struct wl_message xdg_toplevel_events[] = {
	{ "configure", "iia", NULL },
	{ "close", "", NULL },
};
static const struct wl_interface xdg_toplevel_interface = {
	"xdg_toplevel", 1, 14, xdg_toplevel_requests, 2, xdg_toplevel_events,
};

/* ---------------- 状态 ---------------- */
static struct wl_display *dpy;
static struct wl_compositor *comp;
static struct wl_shm *shm;
static struct xdg_wm_base *wm_base;
static struct wl_surface *surf;
static struct xdg_surface *xdg_surf;
static struct xdg_toplevel *toplevel;
static struct wl_buffer *buf;

static int img_w, img_h;
static uint8_t *img_px;
static int have_buf;
static volatile sig_atomic_t quit;

/*
 * SIGTERM 直接走人，不能只置 quit 标志（2026-12-13 踩过）：
 * wl_display_dispatch() 内部 poll 被信号打断后**自己重试 EINTR**，永远不返回，
 * 主循环 while(!quit) 根本没机会看那个标志 —— 实测 kill 后进程还活着，屏上继续
 * 显示 splash 图，5 秒撤图等于没撤。图早就 commit 过了，没有需要 flush 的状态，
 * 直接 _exit 让 compositor 收掉 surface、把窗口还给 chromium。
 */
static void on_signal(int s) { (void)s; _exit(0); }

/* ---------------- registry ---------------- */
static void reg_global(void *data, struct wl_registry *r, uint32_t name,
		       const char *iface, uint32_t ver)
{
	(void)data;
	if (strcmp(iface, wl_compositor_interface.name) == 0 && !comp) {
		comp = (struct wl_compositor *)reg_bind(r, name, &wl_compositor_interface, ver < 4 ? ver : 4);
	} else if (strcmp(iface, wl_shm_interface.name) == 0 && !shm) {
		shm = (struct wl_shm *)reg_bind(r, name, &wl_shm_interface, 1);
	} else if (strcmp(iface, xdg_wm_base_interface.name) == 0 && !wm_base) {
		wm_base = (struct xdg_wm_base *)reg_bind(r, name, &xdg_wm_base_interface, 1);
	}
}
static void reg_global_remove(void *data, struct wl_registry *r, uint32_t name)
{
	(void)data; (void)r; (void)name;
}
static const struct wl_registry_listener {
	void (*global)(void *, struct wl_registry *, uint32_t, const char *, uint32_t);
	void (*global_remove)(void *, struct wl_registry *, uint32_t);
} reg_listener = { reg_global, reg_global_remove };

/* ---------------- shm buffer ---------------- */
static struct wl_buffer *make_buffer(void)
{
	int stride = img_w * 4;
	int size = stride * img_h;
	int fd = memfd_create("splash", MFD_CLOEXEC);
	if (fd < 0) { perror("memfd_create"); return NULL; }
	if (ftruncate(fd, size) < 0) { perror("ftruncate"); close(fd); return NULL; }
	void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (p == MAP_FAILED) { perror("mmap"); close(fd); return NULL; }
	memcpy(p, img_px, size);

	struct wl_shm_pool *pool = (struct wl_shm_pool *)wl_proxy_marshal_flags(
		(struct wl_proxy *)shm, 0, &wl_shm_pool_interface,
		wl_proxy_get_version((struct wl_proxy *)shm), 0, NULL, fd, size);
	struct wl_buffer *b = (struct wl_buffer *)wl_proxy_marshal_flags(
		(struct wl_proxy *)pool, 0, &wl_buffer_interface, 1, 0,
		NULL, 0, img_w, img_h, stride, 1 /* WL_SHM_FORMAT_XRGB8888 */);
	wl_proxy_marshal_flags((struct wl_proxy *)pool, 1, NULL, 1, 1 /* DESTROY */);
	close(fd);   /* mmap 还持有映射，buffer 已拿到 pool 的引用 */
	return b;
}

/* ---------------- xdg_surface ---------------- */
static void xdg_surf_configure(void *data, struct xdg_surface *s, uint32_t serial)
{
	(void)data;
	wl_proxy_marshal_flags((struct wl_proxy *)s, 4, NULL,
			       wl_proxy_get_version((struct wl_proxy *)s), 0, serial);
	if (!have_buf) {
		buf = make_buffer();
		if (!buf) { quit = 1; return; }
		have_buf = 1;
		wl_proxy_marshal_flags((struct wl_proxy *)surf, 1, NULL,
				       wl_proxy_get_version((struct wl_proxy *)surf), 0, buf, 0, 0);
		fprintf(stderr, "splash: buffer 已挂上 {%d}x%d\n", img_w, img_h);
	}
	wl_proxy_marshal_flags((struct wl_proxy *)surf, 6, NULL,
			       wl_proxy_get_version((struct wl_proxy *)surf), 0);
	wl_display_flush(dpy);
}
static const struct xdg_surface_listener {
	void (*configure)(void *, struct xdg_surface *, uint32_t);
} xdg_surf_listener = { xdg_surf_configure };

static void wm_ping(void *data, struct xdg_wm_base *w, uint32_t serial)
{
	(void)data;
	wl_proxy_marshal_flags((struct wl_proxy *)w, 3, NULL,
			       wl_proxy_get_version((struct wl_proxy *)w), 0, serial);
}
static const struct xdg_wm_base_listener {
	void (*ping)(void *, struct xdg_wm_base *, uint32_t);
} wm_listener = { wm_ping };

static void toplevel_configure(void *data, struct xdg_toplevel *t,
			       int32_t w, int32_t h, void *states)
{
	(void)data; (void)t; (void)w; (void)h; (void)states;
}
static void toplevel_close(void *data, struct xdg_toplevel *t)
{
	(void)data; (void)t;
	quit = 1;
}
static const struct xdg_toplevel_listener {
	void (*configure)(void *, struct xdg_toplevel *, int32_t, int32_t, void *);
	void (*close)(void *, struct xdg_toplevel *);
} tl_listener = { toplevel_configure, toplevel_close };

/* ---------------- 读原始 RGBA ---------------- */
static int load_raw(const char *path, int w, int h)
{
	FILE *f = fopen(path, "rb");
	if (!f) { perror(path); return -1; }
	long need = (long)w * h * 4;
	img_px = malloc(need);
	if (!img_px) { fclose(f); return -1; }
	if (fread(img_px, 1, need, f) != (size_t)need) {
		fprintf(stderr, "splash: %s 短于 %dx%d RGBA\n", path, w, h);
		fclose(f);
		return -1;
	}
	fclose(f);
	img_w = w; img_h = h;
	return 0;
}

int main(int argc, char **argv)
{
	if (argc < 4) {
		fprintf(stderr, "用法: splash <raw RGBA> <宽> <高> [层名]\n");
		return 2;
	}
	const char *raw = argv[1];
	int w = atoi(argv[2]), h = atoi(argv[3]);
	const char *tag = argc > 4 ? argv[4] : "splash";

	if (load_raw(raw, w, h) != 0)
		return 1;

	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);
	signal(SIGPIPE, SIG_IGN);

	dpy = wl_display_connect(NULL);
	if (!dpy) {
		fprintf(stderr, "splash: 连不上 wayland（WAYLAND_DISPLAY=%s）\n",
			getenv("WAYLAND_DISPLAY") ? getenv("WAYLAND_DISPLAY") : "(空)");
		return 1;
	}

	struct wl_registry *reg = (struct wl_registry *)wl_proxy_marshal_flags(
		(struct wl_proxy *)dpy, 1, &wl_registry_interface, 1, 0, NULL);
	wl_proxy_add_listener((struct wl_proxy *)reg, (void (**)(void))&reg_listener, NULL);
	if (wl_display_roundtrip(dpy) < 0) { fprintf(stderr, "splash: roundtrip 失败\n"); return 1; }
	fprintf(stderr, "splash: 已连上 wayland (comp=%p shm=%p wm=%p)\n",
		(void *)comp, (void *)shm, (void *)wm_base);
	if (!comp || !shm || !wm_base) {
		fprintf(stderr, "splash: 缺 compositor/shm/xdg_wm_base（comp=%p shm=%p wm=%p）\n",
			(void *)comp, (void *)shm, (void *)wm_base);
		return 1;
	}

	wl_proxy_add_listener((struct wl_proxy *)wm_base, (void (**)(void))&wm_listener, NULL);
	surf = (struct wl_surface *)wl_proxy_marshal_flags(
		(struct wl_proxy *)comp, 0, &wl_surface_interface,
		wl_proxy_get_version((struct wl_proxy *)comp), 0, NULL);
	/* 注意参数顺序：new_id 先占位传 NULL，真正的 wl_surface 是第二个参数。
	 * 传反了会得到 "get_xdg_surface (signature no): null value passed for arg 1"。 */
	xdg_surf = (struct xdg_surface *)wl_proxy_marshal_flags(
		(struct wl_proxy *)wm_base, 2, &xdg_surface_interface, 1, 0, NULL, surf);
	wl_proxy_add_listener((struct wl_proxy *)xdg_surf, (void (**)(void))&xdg_surf_listener, NULL);
	toplevel = (struct xdg_toplevel *)wl_proxy_marshal_flags(
		(struct wl_proxy *)xdg_surf, 1, &xdg_toplevel_interface, 1, 0, NULL);
	wl_proxy_add_listener((struct wl_proxy *)toplevel, (void (**)(void))&tl_listener, NULL);

	wl_proxy_marshal_flags((struct wl_proxy *)toplevel, 2, NULL, 1, 0, tag);
	wl_proxy_marshal_flags((struct wl_proxy *)toplevel, 3, NULL, 1, 0, "lite-splash");
	wl_proxy_marshal_flags((struct wl_proxy *)toplevel, 9, NULL, 1, 0);   /* set_maximized */
	wl_proxy_marshal_flags((struct wl_proxy *)surf, 6, NULL,
			       wl_proxy_get_version((struct wl_proxy *)surf), 0);
	fprintf(stderr, "splash: toplevel 已请求（maximized），等 configure\n");
	wl_display_flush(dpy);

	while (!quit) {
		if (wl_display_dispatch(dpy) < 0)
			break;
	}
	if (buf)
		wl_proxy_marshal_flags((struct wl_proxy *)buf, 0, NULL, 1, 1);
	if (dpy) {
		wl_display_flush(dpy);
		wl_display_disconnect(dpy);
	}
	return 0;
}

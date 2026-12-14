/* osd.h —— 屏幕提示（音量/暂停/位置）的唯一入口
 *
 * 只存"现在该显示什么"，不碰任何后端。谁来画是 Renderer 的事：
 *   gl  —— glout.c 每帧把它合成到画面底部（含暂停时的补画 repaint）
 *   drm —— 没有叠加层（NV12 直挂 plane），收到文本只是记住，屏幕上没有
 *
 * 线程：pctl 线程写（按键），播放线程读（出帧），内部加锁。
 */
#ifndef OSD_H
#define OSD_H

/* 显示 dur 秒（自动消失）。dur<=0 表示一直显示到下一次 osd_show/osd_clear */
void osd_show(double dur, const char *fmt, ...);
void osd_clear(void);

int osd_active(void);		/* 现在还有东西要显示吗 */
unsigned osd_gen(void);		/* 内容版本号：变了就得重传纹理 */
int osd_poll_dirty(void);	/* 1 = 屏幕需要重画一次（出现/到期各一次） */

/* 把当前文本烘成 RGBA8（含半透明底条），返回 malloc 的缓冲，调用方 free。
 * 没内容时返回 NULL。菜单活着时烘的是菜单（菜单优先，单行提示让位）。 */
unsigned char *osd_rgba(int *w, int *h);

/* ---------- 多行菜单（快进/后退档位）----------
 * 和单行提示共用一块纹理/一套字形：同一时刻屏幕上只该有一个 OSD，
 * 两个都画只会叠成一团。
 *
 * items 是 UTF-8 字符串数组，n 项，sel 是当前选中项（0 起）。
 * 菜单比单行提示显眼：居中、带高亮条、标题单独一行。
 */
void osd_menu_show(const char *title, const char *const *items, int n, int sel);
void osd_menu_sel(int sel);	/* 只改选中项，不重置到期时间 */
void osd_menu_close(void);
int  osd_menu_active(void);	/* 菜单还活着（没到期、没被关） */
int  osd_menu_sel_now(void);	/* 当前选中项，超时/关闭时返回 -1 */

#endif /* OSD_H */

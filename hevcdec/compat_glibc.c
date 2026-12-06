/* compat_glibc.c — 把 trixie(glibc 2.39) sysroot 编出来的"新版本符号"改绑到 2.17。
 *
 * 为什么需要：交叉用的 sysroot 来自 debian13（glibc 2.41/2.39），
 *   - 头文件在 C23 语义下把 sscanf/strtol/strtoul 重定向到 __isoc23_*（2.38 才进 glibc）
 *   - libm 里 fmod 的默认版本是 GLIBC_2.38（改成正确舍入版）
 * 而 125（X88 Pro X3）是 bookworm、glibc 2.36：三个 __isoc23_* 名字根本不存在，
 * ldd 直接报 `version GLIBC_2.38 not found`，播放器起不来。
 *
 * 做法：在本文件里**自己定义**这些名字，让链接期就解析掉（目标文件优先于共享库），
 * 实现内部用 .symver 显式绑到老版本的真实入口（__isoc99_sscanf@GLIBC_2.17 /
 * strtol@GLIBC_2.17 / fmod@GLIBC_2.17）——语义完全等价（C23 只是多认 0b 前缀，
 * fmod 2.38 只是舍入更严格），不再需要改二进制、也不动 .dynstr。
 */
#include <stdarg.h>
#include <stddef.h>

/* 老版本入口：名字随便起，.symver 负责绑到具体版本 */
extern int vsscanf_217(const char *, const char *, va_list);
__asm__(".symver vsscanf_217, __isoc99_vsscanf@GLIBC_2.17");

extern long strtol_217(const char *, char **, int);
__asm__(".symver strtol_217, strtol@GLIBC_2.17");

extern unsigned long strtoul_217(const char *, char **, int);
__asm__(".symver strtoul_217, strtoul@GLIBC_2.17");

#ifndef COMPAT_NO_FMOD
extern double fmod_217(double, double);
__asm__(".symver fmod_217, fmod@GLIBC_2.17");
#endif

int __isoc23_sscanf(const char *s, const char *fmt, ...)
{
	va_list ap;
	int r;

	va_start(ap, fmt);
	r = vsscanf_217(s, fmt, ap);
	va_end(ap);
	return r;
}

long __isoc23_strtol(const char *s, char **end, int base)
{
	return strtol_217(s, end, base);
}

unsigned long __isoc23_strtoul(const char *s, char **end, int base)
{
	return strtoul_217(s, end, base);
}

#ifndef COMPAT_NO_FMOD
/* fmod 名字没变、只是默认版本成了 2.38：给个本地定义，内部走 2.17 那条。
 * 不能省略 —— 省了链接期仍会去 libm 要点 2.38 的默认版本。
 * 共享库（libpctl.so）不链 -lm 也不用 fmod，用 COMPAT_NO_FMOD 排除：
 * 共享库里定义 fmod 会让 ld 报 no symbol version section。 */
double fmod(double x, double y)
{
	return fmod_217(x, y);
}
#endif

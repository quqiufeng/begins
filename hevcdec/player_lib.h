/* player_lib.h — 引擎的"库模式"缝子（别的都不想改引擎）
 *
 * 同一份引擎有两个宿主，差别只有三件事 —— 退出、清理、打断：
 *   1. 独立进程：exit() / atexit() / kill(getpid(),SIGUSR1) 都对，一切照旧；
 *   2. libplayer.so（-DPLAYER_LIB）：引擎只是宿主进程里的一个线程，
 *      exit() 会连宿主（LuaJIT 脚本）一起带走，atexit 会在宿主退出时才跑，
 *      kill(getpid(),SIGUSR1) 会随机打中宿主里的其它线程。
 *
 * 所以引擎里这三类调用一律走下面的宏：库模式换成本库的实现，
 * 二进制模式展开成原来的调用，一行行为都不变。
 */
#ifndef PLAYER_LIB_H
#define PLAYER_LIB_H

#include <stdlib.h>
#include <signal.h>
#include <unistd.h>

#ifdef PLAYER_LIB
/* 实现在 player_api.c */
void pl_atexit(void (*fn)(void));		/* 登记清理，引擎线程收工时跑（LIFO、一次性） */
void pl_engine_abort(int code) __attribute__((noreturn));	/* 只退引擎线程 */
void pl_kick(void);				/* 打断引擎线程的阻塞 read/poll */
int  pl_engine_boot(void);			/* 引擎线程入口做一次性初始化 */

# define PL_ATEXIT(fn)  pl_atexit(fn)
# define PL_ABORT(code) pl_engine_abort(code)
# define PL_KICK()      pl_kick()
#else
# define PL_ATEXIT(fn)  atexit(fn)
# define PL_ABORT(code) exit(code)
# define PL_KICK()      kill(getpid(), SIGUSR1)
#endif

#endif

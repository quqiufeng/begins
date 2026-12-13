#!/bin/sh
# deploy/lite.sh — 桌面上「命令行」图标的后端：把 lite 的 TUI 摆到 VT1 上跑。
#
# 为什么不是简单 exec 一个 shell：
#   1. 桌面用的 DRM 直出，退出前它先 fbcon.hold()（vtconsole/vtcon1/bind=0）
#      再释放 master。fbcon 不绑回来，tty1 的字符根本没人画。
#   2. keybd 常驻并且在 evdev 上做了 EVIOCGRAB，键盘事件到不了 tty ——
#      不停掉它，命令行里一个键都敲不进去。
#   3. openvt 把子进程的 stdin/stdout 直接指到 /dev/tty1，lite TUI 才拿得到
#      一个真 tty（桌面启动子进程时是把 stdin 接到 /dev/null 的）。
#
# 退出路径反过来走：解绑 fbcon（回到桌面持有 master 前的状态）→ 拉起 keybd
# → 桌面 run() 结束后自己 resume。全程不动 desktop.service。
#
# 「已经有了就别再起第二个」：VT1 上若已有 lite 在直推显示器，它就该独占屏幕，
# 这个脚本只负责把 VT 切过去、守着它退出，然后照常解绑回桌面。以前是无条件再
# 起一个：openvt 抢 console 失败（rc=8）就崩，而旧的那个还在跑 —— 桌面拿到
# master，旧 lite 变成后台空转（实测 47% CPU），lite 自己的退出码还被 openvt
# 的 rc=8 顶掉，日志里完全看不出到底为什么退。
set -u

LITE=${LITE_BIN:-/root/.local/share/lite/tools/lite}
VTCON=${VTCON_BIND:-/sys/class/vtconsole/vtcon1/bind}
# 锁在 memory_dir（默认 = cwd），不在 ws：serve 的 dir 是 /opt/lite，TUI 必须跟它抢
# 同一把锁，否则 serve 写 mem.bin 的同时 TUI 也写，两边都以为自己是唯一写实例。
# 路径必须跟 lite-serve.service 的 LITE_SERVE_DIR（=/opt/lite）逐字一致，否则
# flock 落在不存在的文件上永远成功 → 不加 --readonly → TUI 抢不到锁 rc=3 自退。
MEMLOCK=${MEMLOCK_PATH:-/opt/lite/mem.lock}
LOG=${LITE_LOG:-/tmp/lite-tty.log}
VT=${TERM_VT:-1}
# 安装树只认 $HOME/.local/share/lite（pip/包管理器口径）——那是**代码**在哪，不是数据在哪：
# 模型 /opt/models，记忆索引 $LITE_HOME/memdb，记忆本体和 serve 的 cwd 是 /opt/lite。
export LITE_HOME=${LITE_HOME:-/root/.local/share/lite}
export LITE_MODELS=${LITE_MODELS:-/opt/models}
export LITE_MEMDB_DIR=${LITE_MEMDB_DIR:-/root/.local/share/lite/memdb}
# 记忆目录跟 lite-serve.service 的 LITE_SERVE_DIR 保持一致 → mem.lock/mem.bin 只有一份。
export LITE_MEMORY_DIR=${LITE_MEMORY_DIR:-/opt/lite}

say() { echo "[lite.sh $(date +%H:%M:%S)] $*"; }

[ -x "$LITE" ] || { echo "[lite.sh] 找不到 $LITE"; exit 1; }

# ---- keybd：进出各管一次 -------------------------------------------------
# 桌面把 lite 当「可按返回挂后台」的 app 起时会导 LITE_KEEP_KEYBD=1：
# 那时候遥控器上的「返回」还得打到桌面自动化口（见 desktop/core/launcher.lua），
# keybd 一旦停掉就再也回不到桌面了 —— 所以这个开关置位就整套都不动它。
kb=no
KEEP_KBD=${LITE_KEEP_KEYBD:-}
keybd_off() {
	[ -n "$KEEP_KBD" ] && { say "保留 keybd（返回键要回桌面）"; return 0; }
	systemctl is-active --quiet keybd || { kb=yes; return 0; }  # 别人停的，退出时我们负责拉起
	# keybd 停掉才放得开 evdev 独占；起不动也只是少个遥控，不拦着进命令行
	if systemctl stop keybd; then kb=yes; say "keybd 已停（键盘交还 tty）"
	else say "提示：keybd 停不下来，键盘可能还是被它独占"; fi
}
keybd_on() { [ "$kb" = yes ] && systemctl start keybd && say "keybd 已恢复"; return 0; }

cleanup() {
	local rc=$?
	if [ -w "$VTCON" ] && [ "$(cat "$VTCON" 2>/dev/null)" != 0 ]; then
		echo 0 > "$VTCON" 2>/dev/null && say "fbcon 已解绑（交还给桌面）"
	fi
	# 把本次起的 fbterm 一起收掉。openvt 内部对子进程 setsid，fbterm 不在本脚本
	# 的进程组里 —— 桌面 group_kill 杀过来时它逃得掉，成了 PPID=1 的孤儿，继续
	# mmap /dev/fb0 画字。桌面一放 DRM master，主 plane 扫到的就是它那一屏，
	# 于是「点开什么都先秒出 lite」（实测孤儿 pid 2164 仍在涨 CPU tick）。
	# 正常 /exit 退出时它已经没了，这条 pkill 匹配不到，无副作用。
	pkill -TERM -f 'fbterm -n .*[l]ite/tools/lite' 2>/dev/null && say "已收掉 fbterm"
	keybd_on
	exit $rc
}
trap cleanup INT TERM HUP QUIT EXIT

# ---- 已经在 VT$VT 上直推显示器的 lite？ ----------------------------------
# fbterm 自己开 pty，lite 的 tty 是 pts/N，所以不能看 lite 的 tty；
# 看它的祖先里有没有「本脚本起的 fbterm / openvt -c $VT」。
ppid_of() { sed -n 's/^[0-9]* (.*) . \(.*\)$/\1/p' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f1; }
on_vt() {
	local p=$1 depth=0
	while [ -n "$p" ] && [ "$p" != 0 ] && [ "$p" != 1 ] && [ "$depth" -lt 16 ]; do
		case "$(tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null)" in
			*openvt*-c\ "$VT"*) return 0 ;;
			*/fbterm\ *|fbterm\ *) return 0 ;;
		esac
		p=$(ppid_of "$p"); depth=$((depth + 1))
	done
	return 1
}

find_live() {
	local cand
	# mem.lock 的持有者就是那个可写的 TUI；pgrep 只是兜底（比如它没抢到锁）
	for cand in $(cut -d' ' -f1 "$MEMLOCK" 2>/dev/null) \
	            $(pgrep -f 'lua/main\.lua' 2>/dev/null); do
		case "$cand" in ''|*[!0-9]*|1) continue ;; esac
		kill -0 "$cand" 2>/dev/null || continue
		if on_vt "$cand"; then echo "$cand"; return 0; fi
	done
	return 1
}

# ---- 桌面已 suspend，fbcon 还绑在 0 上；绑回去 tty1 才有画面。 ------------
# 这一步会让 CRTC 切到 fbcon 自己的模式，退出时再解绑由桌面摆回原分辨率，
# 一进一出会闪一下 —— 这是 fbcon 与 DRM 直出共存的代价，play.sh 同样如此。
fbcon_bind() {
	if [ -w "$VTCON" ]; then
		echo 1 > "$VTCON" 2>/dev/null || say "提示：$VTCON 写不进去"
	else
		say "提示：$VTCON 不可写，tty$VT 可能是黑屏"
	fi
}

if live=$(find_live); then
	# 它已经在独占显示器：切过去，别再起一个抢 console
	say "lite 已在 VT$VT 上跑（pid $live），切过去独占显示"
	# 这里绝对不能碰 vtcon：那个 lite 的画面是 fbterm 自己 mmap /dev/fb0 画的，
	# 把 fbcon 绑回来它就接管 console 重画一张空白 tty1 —— 屏幕直接黑掉（实测过）。
	# 只有「要起新实例」那条路才需要先把 fbcon 绑回去给 tty 撑住字形。
	keybd_off
	# 桌面持有显示器期间会把常驻的 lite 冻住（util/fbcon.term_pause，SIGSTOP），
	# 直接跑本脚本这条路上没人替我们解冻，切过去会是一屏冻住的旧字。
	# 只认 fbterm 那一档（[l] 是为了别让 pgrep 匹配到自己这条命令行）。
	pkill -CONT -f 'fbterm -n .*[l]ite/tools/lite' 2>/dev/null
	if command -v chvt >/dev/null 2>&1; then
		chvt "$VT" || say "提示：chvt $VT 失败，按 Ctrl+Alt+F$VT 手动切"
	else
		say "提示：没装 chvt，按 Ctrl+Alt+F$VT 手动切到命令行"
	fi
	# 桌面 run() 还卡在本脚本上，所以不能立刻退出（那会让桌面 resume 抢回 master）
	while kill -0 "$live" 2>/dev/null; do sleep 1; done
	say "VT$VT 上的 lite 已退出，回桌面"
	exit 0
fi

keybd_off
fbcon_bind

# 字体：不用 fbcon 的点阵，改用 fbterm —— 它自己 mmap /dev/fb0 画字，走 fontconfig
# 渲染 ttf，能指定字体和字号，中文才有字形。fbcon 这条路在 meson 上走不通：
# 内核没实现 KDFONTOP，setfont 直接 "Function not implemented"（rc=71），
# 点阵换不了，8x16 在 2560 宽上有 320 列，小得没法看。
#
# 字体选等宽 CJK，不选楷体：fbterm 是按 ASCII 步进定格宽的，比例字体
# （TsangerJinKai02）往这格里塞，中文行松成一团、列对不齐。Noto Sans Mono
# CJK SC 的中文正好是 ASCII 的 2 倍宽，51 行×182 列的版面才立得住。
# 字号 22（2026-12-13 用户口径）：「22 太小」那次结论是**楷体比例字体**造成的错觉，
# 换成等宽 CJK 后 22 号在 2560x1440 上是 14x28 一格、51 行，读得清也装得下内容；
# 30 号太大（一行几句就换行）。想临时试别的字号仍可 env 覆盖 LITE_FONT_SIZE。
LITE_FONT=${LITE_FONT:-Noto Sans Mono CJK SC}
LITE_FONT_SIZE=${LITE_FONT_SIZE:-22}
if ! command -v fbterm >/dev/null 2>&1; then
	say "提示：没装 fbterm，退回内核点阵字体（中文会缺字）"
fi

# ---- mem.lock：lite-serve 常驻时 TUI 会拒绝启动（rc=3） -------------------
# lite 的 TUI 抢不到 mem.lock 就当场退出（"memory is locked by pid N，
# refusing to run without write access"）：它宁可不开，也不愿意整段会话的
# turns/remember/todo 落进虚空。盒上 lite-serve.service 是常驻的，锁一直
# 被它抱着 —— 于是桌面点「lite」只闪一下回桌面，日志里就一行 exit 2s。
# 锁被占时显式 --readonly：命令行照常能敲，记忆落盘交给 serve 那份；
# serve 哪天退出，lite 自己的 reclaim 会在下一次写的时候惰性升级回可写。
LITE_ARGS=${LITE_ARGS:-}
if [ -e "$MEMLOCK" ] && ! flock -n "$MEMLOCK" -c true 2>/dev/null; then
	LITE_ARGS="$LITE_ARGS --readonly"
	say "mem.lock 被占用（$(cat "$MEMLOCK" 2>/dev/null)）→ 只读方式起 lite（记忆交给常驻 serve）"
fi
say "VT$VT 上启动 lite（退出：遥控「返回」= ESC，或 lite 里 /exit、Ctrl+D）"
# LITE_ESC_QUIT=1：让 lite 把空闲时的 ESC（遥控「返回」）当成退出键 —— 电视上只有遥控，
# 没有 Ctrl+D 可敲。lite 里必须同时支持孤立 ESC 超时派发（tui/input.lua 的 flush）。
export LITE_ESC_QUIT=1
# fbterm 的 TERM 是它自己的 terminfo（f/b/fbterm），lite 的 TUI 只吐 ANSI 序列，
# 走 fbterm 才能拿到 ttf 字形；没有 fbterm 就照旧直跑，至少还能用。
mkdir -p /root/.local/share/lite/ws 2>/dev/null
cd /root/.local/share/lite/ws || cd /
# lite 自己的退出码单独记一行：openvt 抢不到 console 会返回 8，把它当 lite 的
# 退出码写进日志只会误导（上一轮就是这么查歪的）。
RUN='echo "[lite.sh $(date +%H:%M:%S)] lite 自身 rc=$?"'
# 切 VT 自己做，不给 openvt 传 -s：-s 在退出时会 KDISALLOCATE 当前 VT，而 tty1 正是
# active，内核不给解分配 → 每次都刷 "openvt: Couldn't deallocate console 1" 并让
# openvt 返回 8（实测最小用例：-w -f 无报错 rc=0，加 -s 就 rc=8）。目标 VT 本来就是
# 桌面所在的 active VT，这步几乎总是空操作，但换个 VT 号时还得切。
cur=$(cat /sys/class/tty/tty0/active 2>/dev/null)
if [ "$cur" != "tty$VT" ] && command -v chvt >/dev/null 2>&1; then
	chvt "$VT" 2>/dev/null || say "提示：chvt $VT 失败，按 Ctrl+Alt+F$VT 手动切"
fi
# -w 等子进程退出，-f 允许占用已有 getty 的 VT
# （不用 set -- 改写位置参数：say() 里的 $* 会跟着变）
if command -v fbterm >/dev/null 2>&1; then
	TERM=fbterm openvt -c "$VT" -w -f -- \
		fbterm -n "$LITE_FONT" -s "$LITE_FONT_SIZE" -- \
		sh -c "\"$LITE\" $LITE_ARGS; $RUN" >>"$LOG" 2>&1
else
	openvt -c "$VT" -w -f -- sh -c "\"$LITE\" $LITE_ARGS; $RUN" >>"$LOG" 2>&1
fi
say "openvt 返回 rc=$?，回桌面"

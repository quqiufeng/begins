#!/bin/sh
# deploy/view.sh — 桌面上点脚本/源码/配置：把 vim 摆到 VT1 上只读打开。
#
# 和 deploy/lite.sh 同源，为什么不能直接 `vim file`：
#   1. 桌面是 DRM 直出，退出前它先 fbcon.hold()（vtcon1/bind=0）再释放 master，
#      fbcon 不绑回来，tty1 上 vim 画的东西没人送到显示器。
#   2. keybd 常驻并在 evdev 上 EVIOCGRAB，键盘到不了 tty —— 不停掉它 vim
#      连一个键都收不到。
#   3. 桌面起子进程时 stdin 接的是 /dev/null，vim 需要一个真 tty（openvt 给）。
#
# 退出：遥控「返回」= ESC（vimrc 里重映射成 :qa!），或者 :q。清单一完就
# 解绑 fbcon、拉起 keybd，桌面自己 resume 回来。
#
# 用法：view.sh <文件>
set -u

VIM=${VIEW_VIM:-/usr/bin/vim}
VTCON=${VTCON_BIND:-/sys/class/vtconsole/vtcon1/bind}
LOG=${VIEW_LOG:-/tmp/view.log}
VT=${VIEW_VT:-1}
PIDF=${VIEW_PIDF:-/tmp/view.pid}
FONT=${VIEW_FONT:-}
FONT_SIZE=${VIEW_FONT_SIZE:-16}
# 字体名不传 → 用 ~/.fbtermrc 的 font-names(mono)；字号默认 16（VIEW_FONT_SIZE 可覆盖）
FARGS=""
[ -n "$FONT" ] && FARGS="$FARGS -n $FONT"
[ -n "$FONT_SIZE" ] && FARGS="$FARGS -s $FONT_SIZE"

say() {
	echo "[view.sh $(date +%H:%M:%S)] $*" | tee -a "$LOG" >&2
}

[ $# -ge 1 ] || { echo "[view.sh] 用法：view.sh <文件>"; exit 2; }
FILE=$1
[ -r "$FILE" ] || { echo "[view.sh] 读不了 $FILE"; exit 1; }
[ -x "$VIM" ] || { echo "[view.sh] 没装 vim（$VIM）"; exit 1; }

# ---- keybd：进出各管一次（不停掉它，键盘进不了 tty） ----------------------
kb=no
keybd_off() {
	systemctl is-active --quiet keybd || { kb=yes; return 0; }
	if systemctl stop keybd; then kb=yes; say "keybd 已停（键盘交还 tty）"
	else say "提示：keybd 停不下来，键盘可能还是被它独占"; fi
}
keybd_on() { [ "$kb" = yes ] && systemctl start keybd && say "keybd 已恢复"; return 0; }

# ---- 单实例：VT1 上一次只许有一个 view ------------------------------------
# fbterm 直接 mmap /dev/fb0 画字，退出时不清屏。桌面上连点两个脚本（或者旧
# 的还开着又点新文件），两个 fbterm 就各画各的叠在一帧上 —— 用户看到的就是
# 「字体重影、行字对不上、很丑」。所以新 view 先把旧的那份收掉再上屏。
kill_tree() {
	local c
	for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done
	kill -TERM "$1" 2>/dev/null
	return 0
}

old=$(cat "$PIDF" 2>/dev/null)
# 先把自己写进 pid 文件，再去收旧的：旧进程的 cleanup 看到文件里不是它自己，
# 就知道「已经被接手了」，不会把 keybd / fbcon 抢回去。
echo $$ >"$PIDF"
if [ -n "${old:-}" ] && [ "$old" != "$$" ] && [ -d "/proc/$old" ]; then
	say "先收掉上一个 view（pid $old）"
	kill_tree "$old"
	i=0
	while [ -d "/proc/$old" ] && [ "$i" -lt 15 ]; do sleep 0.2; i=$((i + 1)); done
	[ -d "/proc/$old" ] && { kill_tree "$old"; sleep 0.3; }
fi

cleanup() {
	local rc=$?
	# 已经有人接手（新 view 改写了 pid 文件）：屏幕和键盘交给它，别乱动
	if [ -s "$PIDF" ] && [ "$(cat "$PIDF" 2>/dev/null)" != "$$" ]; then
		say "已被新 view 接手，cleanup 不动键盘/屏幕"
		exit $rc
	fi
	rm -f "$PIDF"
	if [ -w "$VTCON" ] && [ "$(cat "$VTCON" 2>/dev/null)" != 0 ]; then
		echo 0 > "$VTCON" 2>/dev/null && say "fbcon 已解绑（交还给桌面）"
	fi
	# 兜底：桌面进程没在跑（崩了、或被人在外面 systemctl stop 过）时，
	# 解绑 fbcon 只会把一屏命令行留在 VT1 上，用户看不到桌面。
	# 这里自己把它拉起来，免得"退出 vim 回不到桌面、得跑一趟 ssh"。
	if command -v systemctl >/dev/null 2>&1 &&
		! systemctl is-active --quiet desktop 2>/dev/null; then
		say "desktop 没在运行，拉起它"
		systemctl start desktop 2>/dev/null
	fi
	keybd_on
	exit $rc
}
trap cleanup INT TERM HUP QUIT EXIT

# ---- vim 的配置：直接用盒上自己的 ~/.vimrc ------------------------------
# 这里刻意不生成临时 rc、也不传 -u/-u NONE。~/.vimrc 是攒了很久的一整套
# （Vundle 插件、oceandeep 配色、cindent、编码、NERDTree/Taglist 键位），
# 用 -u 把它顶掉等于让 vim 退回出厂态：白底浅高亮，fbterm 黑屏上几乎看不清。
# 只补三条遥控器/只读必须的，其余一律交给 ~/.vimrc：
#   ttimeout ttimeoutlen=30  遥控器没有 Esc 长按，孤立 ESC 要立刻生效，
#                            否则 vim 会把它当序列前缀傻等 1 秒
#   nomore                   长输出别用 "Press ENTER" 拦住（遥控器没有回车的语义）
#   <Esc> :qa!               只读页上「返回」= 退出，不写盘
VIMOPTS="-R -n"
# fbterm 会把子进程 TERM 改回 linux，而 linux terminfo 只有 8 色（t_Co=8），
# oceandeep 会被降级成灰扑扑的 8 色。所以内层 sh 里先 export TERM=fbterm
# 再起 vim（fbterm 的 terminfo 是 256 色），配色才和 ssh 里看到的一致。
#
# 下面这些引号是故意留给内层 sh 二次解析的，别"顺手"去掉
# 方向键：左/上 = 往上 20 行，右/下 = 往下 20 行。遥控器一次一格的语义
# 在 2560 宽的 fbterm 里太磨人，一屏 50 行，20 行约等于小半屏翻页。
# 用 :map 的 | 分隔（rhs 里不能写 |，这里 rhs 只有 20j/20k，安全）。
VIMCMDS="-c \"set ttimeout ttimeoutlen=30 nomore\""
VIMCMDS="$VIMCMDS -c \"nnoremap <Esc> :qa!<CR>\""
VIMCMDS="$VIMCMDS -c \"nnoremap <Left> 20k|nnoremap <Up> 20k|nnoremap <Right> 20j|nnoremap <Down> 20j\""
VIMCMDS="$VIMCMDS -c \"xnoremap <Left> 20k|xnoremap <Up> 20k|xnoremap <Right> 20j|xnoremap <Down> 20j\""
unset VIMINIT

# ---- 桌面已 suspend，fbcon 还绑在 0 上；绑回去 tty 才有画面 --------------
if [ -w "$VTCON" ]; then
	echo 1 >"$VTCON" 2>/dev/null || say "提示：$VTCON 写不进去"
else
	say "提示：$VTCON 不可写，tty$VT 可能是黑屏"
fi

keybd_off
cur=$(cat /sys/class/tty/tty0/active 2>/dev/null)
if [ "$cur" != "tty$VT" ] && command -v chvt >/dev/null 2>&1; then
	chvt "$VT" 2>/dev/null || say "提示：chvt $VT 失败"
fi

say "VT$VT 上只读打开 $FILE（ESC = 退出）"
export TERM=fbterm
cd /root/.local/share/lite/ws 2>/dev/null || cd /
RUN='echo "[view.sh $(date +%H:%M:%S)] vim rc=$?"'
if command -v fbterm >/dev/null 2>&1; then
	# fbterm 自己 mmap /dev/fb0 画字，走 fontconfig 渲染 ttf：中文才有字形
	openvt -c "$VT" -w -f -- \
		fbterm $FARGS -- \
		sh -c "export TERM=fbterm; \"$VIM\" $VIMOPTS $VIMCMDS \"\$1\"; $RUN" sh "$FILE" >>"$LOG" 2>&1
else
	openvt -c "$VT" -w -f -- \
		sh -c "export TERM=fbterm; \"$VIM\" $VIMOPTS $VIMCMDS \"\$1\"; $RUN" sh "$FILE" >>"$LOG" 2>&1
fi
say "openvt 返回 rc=$?"

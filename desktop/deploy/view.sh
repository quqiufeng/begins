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
FONT=${VIEW_FONT:-Noto Sans Mono CJK SC}
FONT_SIZE=${VIEW_FONT_SIZE:-20}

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

cleanup() {
	local rc=$?
	if [ -w "$VTCON" ] && [ "$(cat "$VTCON" 2>/dev/null)" != 0 ]; then
		echo 0 > "$VTCON" 2>/dev/null && say "fbcon 已解绑（交还给桌面）"
	fi
	keybd_on
	exit $rc
}
trap cleanup INT TERM HUP QUIT EXIT

# ---- vim 的配置：只读、无交换文件、ESC 当「返回」 ------------------------
RC=$(mktemp /tmp/view-rc.XXXXXX) || exit 1
cat >"$RC" <<'VIMRC'
set nocompatible
set nomore noswapfile nobackup nowritebackup noundofile viminfo=
set ttimeout ttimeoutlen=30 esckeys
" 遥控器没有 Esc 长按：孤立 ESC 要立刻生效，别等它当序列前缀
set number ruler showcmd laststatus=2 scrolloff=3
set hlsearch incsearch ignorecase smartcase
set tabstop=4 softtabstop=4 shiftwidth=4 expandtab
set backspace=indent,eol,start
set mouse=
set t_Co=256
syntax on
filetype on
" 「返回」= ESC = 退出（本页只读，不保存）
nnoremap <Esc> :qa!<CR>
VIMRC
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
cd /root 2>/dev/null || cd /
RUN='echo "[view.sh $(date +%H:%M:%S)] vim rc=$?"; rm -f '"$RC"
if command -v fbterm >/dev/null 2>&1; then
	# fbterm 自己 mmap /dev/fb0 画字，走 fontconfig 渲染 ttf：中文才有字形
	openvt -c "$VT" -w -f -- \
		fbterm -n "$FONT" -s "$FONT_SIZE" -- \
		sh -c "\"$VIM\" -R -n -u '$RC' \"\$1\"; $RUN" sh "$FILE" >>"$LOG" 2>&1
else
	openvt -c "$VT" -w -f -- \
		sh -c "\"$VIM\" -R -n -u '$RC' \"\$1\"; $RUN" sh "$FILE" >>"$LOG" 2>&1
fi
say "openvt 返回 rc=$?"

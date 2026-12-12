#!/bin/sh
# wx-back.sh — 微信会话里按「返回」：把显示器交回桌面，**会话不拆**
# （2026-12-12 用户口径：返回 = 隐藏，应用留着，再点图标立刻回来）
#
# 正常路径不靠本脚本：keybd 的「返回」先调桌面自动化口 wx.hide（desktop/main.lua），
# 那里 chvt → 等 sway 的 master 列变 n → 建窗口上屏，一步到位。
# 本脚本只在桌面自动化口没应答（桌面进程不在）时兜底，做的事一模一样：
#
#   切走 sway 的 VT —— 内核在 VT 切走时会对这张卡上所有 client 强制 dropmaster
#   （实测 /sys/kernel/debug/dri/0/clients 的 master 列：sway 与替它握卡的 seatd
#   一起从 y 变 n），master 一空桌面就能 setmaster 上屏；切回来时 seatd 收到 VT
#   事件再转给 libseat，sway 自己重新 acquire，微信画面原样回来，进程一直活着。
#
# 历史坑（别再改回去）：旧版本这里写 `swaymsg exit` 结束会话，理由是「seatd 替 sway
# 握 master、VT 切换信号到不了它、chvt 之后 master 仍是 y」。2026-12-12 复核：
# 那条观测是错的 —— chvt 之后 master 列确实全变 n，切回来 seatd（装了 SIGUSR1/
# SIGUSR2 handler）转事件，sway 又把 master 拿回 y。所以杀会话是多余的破坏。
set -u

LOG=/tmp/desktop-wx-back.log
say() { echo "[$(date +%H:%M:%S)] $*" >>"$LOG"; }

# 会话在不在：只认 sway 进程（[w] 防 pgrep 匹配到自己这条命令行）
sway_alive() { pgrep -cf 'sway -c /opt/desktop/[w]echat.conf' 2>/dev/null | grep -qv '^0$'; }

if ! sway_alive; then
	say "没有微信会话，不需要交回显示器"
	exit 0
fi

# 桌面进程还活着就别 chvt。2026-12-12 实测：桌面走 sway 客户端那条路
# （swaymsg + SDL_VideoInit("wayland") + 首帧）要 12–16s，keybd 判失败时
# 它**正在正常干活**，此时 chvt 把 VT 切走 → 桌面已经在 desk workspace 上屏，
# 屏却是白/黑（用户看到的那一屏）。chvt 只在桌面确实不在时才有一点意义。
if pgrep -f '/opt/desktop/[m]ain.lua' >/dev/null 2>&1; then
	say "桌面进程在（自动化口只是慢），不做 chvt，等它自己上屏"
	exit 0
fi

# master 列里还有没有 sway（y=还握着卡，n=已交出来）
sway_master() {
	awk 'NR > 1 && $1 == "sway" && $4 == "y" { found = 1 } END { exit found ? 0 : 1 }' \
		/sys/kernel/debug/dri/0/clients 2>/dev/null
}

cur=$(cat /sys/class/tty/tty0/active 2>/dev/null | tr -cd '0-9')
[ -n "$cur" ] || cur=1
target=1
[ "$cur" = "1" ] && target=2

chvt "$target" 2>/dev/null
say "chvt $cur -> $target（会话留 VT$cur，不杀）"

# 等 sway 真交出 master（最多 10s）
i=0
while [ $i -lt 40 ]; do
	sway_master || break
	sleep 0.25
	i=$((i + 1))
done

if sway_master; then
	say "sway 10s 仍持 master，桌面拿不到屏（会话没动，再按一次返回）"
	exit 1
fi

# 桌面若停在 systemd 的重启退避里，推一把（不会打断 sway：它此刻没 master）
systemctl is-active --quiet desktop || systemctl start desktop
say "master 已交出（VT$target），桌面接管显示器；下次点微信 sway 自己拿回 master"
exit 0

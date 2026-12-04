#!/bin/sh
# deploy-opt.sh — 把仓库里的小文件部署到盒子（123）的 /opt，并做一遍健康检查。
#
# 用法：
#   tools/deploy-opt.sh                 # 推 + 校验
#   tools/deploy-opt.sh --check         # 只比对，不动盒子
#   tools/deploy-opt.sh --verify-only   # 只跑健康检查
#   tools/deploy-opt.sh --host root@IP  # 换目标（默认 root@192.168.1.123）
#
# 设计：
#   - 仓库是唯一源头；盒上当前的版本已回收进仓库，重复跑应当 0 变更。
#   - 先 scp 到同目录的 .new 再 mv，避免推到一半断线留下半个文件。
#   - 只覆盖清单里的文件，不碰 /opt/lite 运行时数据、models、memdb、xwechat_files。
set -u

HOST=root@192.168.1.123
MODE=deploy
while [ $# -gt 0 ]; do
	case "$1" in
	--check) MODE=check ;;
	--verify-only) MODE=verify ;;
	--host) shift; HOST=$1 ;;
	-h|--help) sed -n '2,15p' "$0"; exit 0 ;;
	*) echo "未知参数: $1" >&2; exit 2 ;;
	esac
	shift
done

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHANGED=0
FAILED=0

# 本地路径:远端路径:权限
MANIFEST="
desktop/deploy/lite.sh                          /opt/desktop/deploy/lite.sh                       755
desktop/tools/direct-env.sh                      /opt/drm/direct-env.sh                            755
desktop/run.sh                                  /opt/desktop/run.sh                               755
reader/box-display.sh                           /opt/reader/box-display.sh                        755
desktop/deploy/view.sh                          /opt/desktop/deploy/view.sh                       755
desktop/deploy/boxclick.lua                     /opt/desktop/deploy/boxclick.lua                  755
desktop/deploy/lite-send.lua                    /opt/desktop/deploy/lite-send.lua                 644
desktop/deploy/wx-map.lua                       /opt/desktop/deploy/wx-map.lua                    644
desktop/deploy/music.sh                         /opt/player/music.sh                              755
desktop/deploy/play.sh                          /opt/player/play.sh                               755
desktop/deploy/audio-dev.sh                      /opt/player/audio-dev.sh                          755
desktop/deploy/audio-unmute.sh                   /opt/player/audio-unmute.sh                       755
desktop/deploy/70-usb-audio-unmute.rules         /etc/udev/rules.d/70-usb-audio-unmute.rules       644
desktop/deploy/pl-osd.lua                       /opt/player/pl-osd.lua                            644
desktop/tools/gen-music-playlist.lua            /opt/player/gen-music-playlist.lua                644
desktop/tools/lite-send                         /usr/local/bin/lite-send                          755
desktop/deploy/ffprobe                          /usr/local/bin/ffprobe                            755
desktop/assets/browser-home.html                /opt/desktop/deploy/browser-home.html             644
tools/chrome3/browser-nav.js                    /opt/desktop/deploy/browser-nav.js                644
tools/chrome3/navinject.lua                     /opt/desktop/deploy/navinject.lua                 755
tools/cdp/cdp_do.lua                            /opt/desktop/deploy/cdp_do.lua                    644
tools/cdp/cdplib.lua                            /opt/desktop/deploy/cdplib.lua                    644
# systemd 单元：新盒子第一次部署时 /etc/systemd/system 里一个都没有，
# 光推 /opt 下的脚本是起不来的（桌面/鼠标守护/wx 检测全靠它们）。
# 到这里只落文件；要不要 enable/restart 由 deploy 末尾的 ensure_units 决定。
desktop/deploy/desktop.service                  /etc/systemd/system/desktop.service                644
desktop/deploy/vmoused.service                  /etc/systemd/system/vmoused.service                644
desktop/deploy/wx-detect.service                /etc/systemd/system/wx-detect.service              644
desktop/deploy/display-adapt.service            /etc/systemd/system/display-adapt.service          644
# 单元 + 它真正的可执行文件要一起推，否则 ExecStart 找不到 → 203/EXEC → failed。
# （display-adapt 还依赖 /usr/local/bin/drm-setmode，那个仓库里没有，见 ensure_units 的跳过逻辑）
desktop/deploy/display-adapt                    /usr/local/bin/display-adapt                       755
desktop/deploy/display-adapt.timer              /etc/systemd/system/display-adapt.timer            644

desktop/config.lua                              /opt/desktop/config.lua                           644
desktop/main.lua                                /opt/desktop/main.lua                             644
desktop/bin/vmoused.lua                         /opt/desktop/bin/vmoused.lua                      755
desktop/bin/vmouse.lua                          /opt/desktop/bin/vmouse.lua                       755
desktop/bin/wx-calib.lua                        /opt/desktop/bin/wx-calib.lua                     644
desktop/bin/wx-layout.lua                       /opt/desktop/bin/wx-layout.lua                    755
desktop/bin/wx-login.lua                        /opt/desktop/bin/wx-login.lua                     755
desktop/bin/wx.lua                              /opt/desktop/bin/wx.lua                           755
desktop/bin/wxmouse.lua                         /opt/desktop/bin/wxmouse.lua                      755
desktop/bin/wx-pin.lua                          /opt/desktop/bin/wx-pin.lua                       644
# 目录同步：本地目录/  远端目录/  默认权限  find -name 模式（省略=*.lua）
desktop/core/                                   /opt/desktop/core/                               644
desktop/ui/                                     /opt/desktop/ui/                                 644
desktop/util/                                   /opt/desktop/util/                               644
desktop/ffi/                                    /opt/desktop/ffi/                                644
keybord/                                        /opt/keybord/                                    644
"

# 把 MANIFEST 展开成 "本地:远端:权限" 三列，一行一个文件。
# 目录项（src 以 / 结尾）按 find -name 模式递归展开，远端路径 = dst + 相对路径。
build_list() {
	echo "$MANIFEST" | while read -r src dst perm pat; do
		[ -n "${src:-}" ] || continue
		case "$src" in \#*) continue ;; esac   # 清单里的注释行
		case "$src" in
		*/)
			find "$ROOT/$src" -type f -name "${pat:-*.lua}" | sort | while read -r f; do
				printf '%s %s %s\n' "${f#$ROOT/}" "$dst${f#$ROOT/$src}" "$perm"
			done
			;;
		*) printf '%s %s %s\n' "$src" "$dst" "$perm" ;;
		esac
	done
}

deploy() {
	echo "== 推送 -> $HOST =="
	LIST=$(mktemp)
	build_list > "$LIST"
	# 远端 md5 一次取回：一百多个文件逐个 ssh 要几分钟（每次 ~0.4s 建连），
	# 一条连接里 while read 全量算完。注意不能加 -n（会把 stdin 吞掉）。
	RMAP=$(mktemp)
	cut -d' ' -f2 "$LIST" | ssh "$HOST" \
		'while IFS= read -r f; do md5sum "$f" 2>/dev/null; done' > "$RMAP"
	printf '  文件 %s 个\n' "$(wc -l < "$LIST")"
	while read -r src dst perm; do
		[ -n "${src:-}" ] || continue
		if [ ! -f "$ROOT/$src" ]; then
			echo "  缺失  $src（仓库里没有）"
			continue
		fi
		lmd5=$(md5sum "$ROOT/$src" | cut -d' ' -f1)
		rmd5=$(awk -v d="$dst" '$2==d{print $1}' "$RMAP")
		if [ "$lmd5" = "$rmd5" ]; then
			printf '  一致  %s\n' "$dst"
			continue
		fi
		if [ "$MODE" = check ]; then
			printf '  待推  %s  (%s -> %s)\n' "$dst" "${rmd5:-无}" "$lmd5"
			continue
		fi
		# 远端目录可能整个不存在（新盒子第一次部署：/opt/player、/opt/desktop/deploy
		# 都是空的）。scp 不会帮你建目录，会报 "dest open ...: No such file or
		# directory"，所以每个文件落盘前先 mkdir -p 一次；-q 之外再加一次是
		# 免得每条都建连 —— 用一次远端 sh 把目录和 chmod/mv 一起做完。
		if ssh -n "$HOST" "mkdir -p \$(dirname $dst)" && \
			scp -q "$ROOT/$src" "$HOST:$dst.tmp" &&
			ssh -n "$HOST" "chmod $perm $dst.tmp && mv -f $dst.tmp $dst"; then
			printf '  更新  %s  (%s -> %s)\n' "$dst" "${rmd5:-无}" "$lmd5"
			CHANGED=$((CHANGED + 1))
		else
			printf '  失败  %s\n' "$dst"
		fi
	done < "$LIST"
	rm -f "$LIST" "$RMAP"
	echo "  变更 $CHANGED 个文件"
	[ "$MODE" = deploy ] && ensure_units
}

# 单元落地后收尾：改了文件必须 daemon-reload 才生效，新盒子还得 enable 才不会
# 重启就没了。desktop.service 只 enable 不 start —— 它正在跑当前会话，重启会把
# 用户桌面掀掉；其余三个守护进程（鼠标/微信检测/分辨率适配）没跑就直接拉起来。
ensure_units() {
	units=""
	for u in desktop vmoused wx-detect display-adapt; do
		ssh -n "$HOST" "[ -e /etc/systemd/system/$u.service ]" && units="$units $u"
	done
	[ -n "$units" ] || return 0
	# display-adapt 除了自己的脚本，还要 /usr/local/bin/drm-setmode（改分辨率用，仓库里
	# 一直没有这份源码）。缺它硬 enable 就是每 120s 产一条 failed —— 直接从名单摘掉，
	# 脚本和 timer 照样落盘，等哪个盒子真有 drm-setmode 时再启用。
	if ! ssh -n "$HOST" "[ -x /usr/local/bin/drm-setmode ]"; then
		units=$(echo " $units " | sed 's/ display-adapt / /' | sed 's/^ *//;s/ *$//')
		echo "  跳过 display-adapt（盒上没有 /usr/local/bin/drm-setmode）"
		ssh -n "$HOST" "systemctl disable --now display-adapt.timer display-adapt.service >/dev/null 2>&1; true"
		[ -n "$units" ] || { ssh -n "$HOST" "systemctl daemon-reload"; return 0; }
	fi
	# /root/lite.sh 是历史入口（remote.lua 桌面没跑时的兜底起 lite、以及手工 SSH 起
	# lite 都走它）。现在统一到 /opt/desktop/deploy/lite.sh，软链过去免得两份脚本各自
	# 漂移；软链不覆盖真文件（万一盒上有人手写过）。
	ssh -n "$HOST" "if [ -f /opt/desktop/deploy/lite.sh ] && { [ ! -e /root/lite.sh ] || [ -L /root/lite.sh ]; }; then ln -sfn /opt/desktop/deploy/lite.sh /root/lite.sh; fi"
	ssh -n "$HOST" "systemctl daemon-reload; systemctl enable $units 2>/dev/null >/dev/null
		for u in $units; do
			[ \"\$u\" = desktop ] && continue
			systemctl is-active \"\$u\" >/dev/null 2>&1 || systemctl start \"\$u\" 2>/dev/null
		done
		echo 单元已加载:$(echo $units | tr ' ' ',')"
}

verify() {
	echo "== 校验 $HOST =="
	bad=0
	# 1) lua 语法
	# 用 loadfile 而不是 luajit -bl：-bl 走 jit.bc 模块，盒上那份自编译 luajit
	# 没装 jit.* 时会统一报 "unknown luaJIT command or jit.* modules not
	# installed"，于是每个文件都被当成语法错（整段假警报）。loadfile 只过解析器。
	# 文件名走环境变量传，不能当 luajit 的位置参数 —— 那样会把文件直接执行掉。
	err=$(ssh "$HOST" 'LU=
	for c in /opt/reader/bin/luajit luajit; do
		command -v "$c" >/dev/null 2>&1 && { LU=$c; break; }
	done
	if [ -z "$LU" ]; then echo "--找不到 luajit"; exit 0; fi
	for f in /opt/desktop/*.lua /opt/desktop/deploy/*.lua /opt/desktop/core/*.lua \
		/opt/desktop/ui/*.lua /opt/desktop/util/*.lua /opt/desktop/ffi/*.lua \
		/opt/desktop/bin/*.lua /opt/player/*.lua $(find /opt/keybord -name "*.lua" 2>/dev/null); do
		[ -f "$f" ] || continue
		LUCHK="$f" "$LU" -e "local _,e=loadfile(os.getenv(\"LUCHK\")) if e then io.stderr:write(e) os.exit(1) end" 2>/dev/null || echo "$f"
	done')
	if [ -n "$err" ]; then
		printf '  语法错 %s\n' $err; bad=$((bad + 1))
	fi
	[ $bad -eq 0 ] && echo "  lua 语法 全部通过"
	# 2) 服务 + 3) 套接字
	# 只查「这台机器上确实装了 unit」的服务：asrd/ttsd/ocrd 这些语音/OCR 守护
	# 仓库里没有实现，一直是 123 上手工装的，新盒子没有很正常 —— 硬查就是误报。
	# 另外三种 inactive 也不算异常，它们本来就不会长期 active：
	#   oneshot  跑完就退（display-adapt 由 timer 触发）
	#   条件未满足 ConditionPathExists 不成立（wx-detect 要等微信登录过）
	#   没装 unit
	# 真算异常的只有 failed，以及想常驻却起不来的 simple/notify 服务。
	for s in desktop vmoused keybd wx-detect display-adapt asrd ttsd ocrd; do
		# is-active 不加 --quiet 会把 inactive/failed 打到 stdout，跟兜底词叠成两行
		st=$(ssh -n "$HOST" "
			if ! systemctl list-unit-files $s.service --no-legend 2>/dev/null | grep -q .; then
				echo 未安装; exit 0
			fi
			if systemctl is-failed --quiet $s.service; then
				# 缺 runtime 依赖导致的 failed 不算部署问题（见 ensure_units）
				if [ \"$s\" = display-adapt ] && [ ! -x /usr/local/bin/drm-setmode ]; then
					echo '依赖缺(drm-setmode)'; exit 0
				fi
				echo failed; exit 0
			fi
			if systemctl is-active --quiet $s.service; then echo active; exit 0; fi
			set -- \$(systemctl show $s.service -p Type -p ConditionResult)
			case \"\$1\$2\" in
			*oneshot*) echo 'oneshot(跑完即退)' ;;
			*ConditionResult=no*) echo '条件未满足' ;;
			*) echo 未启用 ;;
			esac")
		printf '  %-14s %s\n' "$s" "$st"
		case "$st" in
		active|未安装|oneshot*|条件*|依赖缺*) ;;
		*) bad=$((bad + 1)) ;;
		esac
	done
	for s in /run/asrd.sock /run/ttsd.sock /run/ocrd.sock; do
		unit=/etc/systemd/system/$(basename "$s" .sock)d.service
		ssh -n "$HOST" "[ -S $s ] || [ ! -e $unit ]" ||
			{ echo "  缺 socket $s（$unit 已安装却没起 socket）"; bad=$((bad + 1)); }
	done
	# 4) 播放器 ↔ play.sh 的发布约定（pctl.c: PLAY_SH_CANON）
	#    pctl 里首选 /opt/player/play.sh，所以清单必须真的落在那儿、且可执行；
	#    顺手确认没有 /opt/drm/play.sh 这类手工符号链接 —— 有就说明有人又在
	#    现场糊缺口，该改清单/代码，而不是留着链接。
	if ssh -n "$HOST" '[ -x /opt/player/play.sh ]'; then
		echo "  play.sh   /opt/player/play.sh 可执行"
	else
		echo "  失败 play.sh  /opt/player/play.sh 缺失或不可执行（pctl 的 seek/退出会静默失效）"
		bad=$((bad + 1))
	fi
	lnk=$(ssh -n "$HOST" 'ls -l /opt/drm/play.sh /opt/desktop/bin/play.sh 2>/dev/null')
	if [ -n "$lnk" ]; then
		echo "  警告 play.sh 存在手工符号链接，应删掉并靠清单发布："
		echo "$lnk" | sed 's/^/        /'
		bad=$((bad + 1))
	fi
	echo "  健康检查：$( [ $bad -eq 0 ] && echo 通过 || echo "$bad 项异常" )"
	return $bad
}

[ "$MODE" = verify ] || deploy
verify
rc=$?
[ "$MODE" = check ] && exit 0
exit $rc

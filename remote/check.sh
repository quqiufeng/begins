#!/bin/sh
# remote/check.sh — 盒子控制面「装全了没有」全量自检（只读；--fix 才动手）
#
#   ./check.sh                          # 检查 123
#   HOST=192.168.1.121 ./check.sh       # 检查 121
#   ./check.sh --fix                    # 顺手补能安全补的（建 /root/.local/share/lite/ws、重出桌面二维码）
#
# 为什么要有这个脚本：这套东西是「一个 openresty 装两个站点 + 三份 h5/lua 文件 +
# 盒子上另外五个 unit」拼起来的，缺任何一块都只表现为「二维码不显示 / h5 遥控点了
# 没反应 / lite 应用起不来」，看不出是缺件。这里按依赖顺序逐项判，一次说清缺什么。
set -u

HOST="${HOST:-192.168.1.123}"
FIX=0
[ "${1:-}" = "--fix" ] && FIX=1

echo "== 自检 root@$HOST （$(date '+%F %T')）"
ssh root@"$HOST" "FIX=$FIX HOSTIP=$HOST sh -s" <<'REMOTE'
set -u
ok=0; bad=0; warn=0
p()  { printf '  ✅ %s\n' "$*"; ok=$((ok+1)); }
w()  { printf '  ⚠️  %s\n' "$*"; warn=$((warn+1)); }
x()  { printf '  ❌ %s\n' "$*"; bad=$((bad+1)); }
OR=/usr/local/openresty/nginx

echo "-- 1) OpenResty 底座"
if dpkg -s openresty >/dev/null 2>&1; then
	p "openresty 包已装（$(dpkg-query -W -f='${Version}' openresty 2>/dev/null)）"
else
	x "openresty 未装 → remote/README.md §2.2（apt 源装，aarch64/bookworm）"
fi
svc=$(systemctl is-active openresty 2>/dev/null)
[ "$svc" = active ] && p "openresty.service active" || x "openresty.service = $svc"
en=$(systemctl is-enabled openresty 2>/dev/null)
[ "$en" = enabled ] && p "openresty.service enabled（开机会起）" || x "openresty 未 enable（$en）→ systemctl enable openresty"

echo "-- 2) 两个站点文件与 include"
for f in "$OR/conf/site-setup.conf" "$OR/conf/site-remote.conf"; do
	[ -s "$f" ] && p "$f" || x "缺 $f → remote/install.sh"
done
grep -q "include site-setup.conf"  "$OR/conf/nginx.conf" && p "nginx.conf include site-setup.conf"  || x "nginx.conf 没 include site-setup.conf"
grep -q "include site-remote.conf" "$OR/conf/nginx.conf" && p "nginx.conf include site-remote.conf" || x "nginx.conf 没 include site-remote.conf"
grep -q 'lua_package_path "/opt/remote/lua' "$OR/conf/nginx.conf" && p "lua_package_path 指向 /opt/remote/lua" || x "nginx.conf 缺 lua_package_path → remote/install.sh"
grep -qE "^[[:space:]]*user[[:space:]]+root;" "$OR/conf/nginx.conf" && p "worker 是 user root（要连 root 的 unix socket）" || x "worker 不是 root → socket 全部 permission denied"

echo "-- 3) /opt/remote 现场文件"
for f in www/index.html www/setup.html www/fonts/tsanger.woff2 \
         lua/remote.lua lua/feed.lua lua/setup.lua lua/qr.lua lua/bridge.lua lua/api.lua \
         conf/bridge.policy; do
	[ -s "/opt/remote/$f" ] && p "/opt/remote/$f" || x "缺 /opt/remote/$f → remote/install.sh"
done

echo "-- 4) 端口与两个站点"
for port in 8080 8081; do
	if ss -ltn 2>/dev/null | grep -q ":$port "; then p "监听 :$port"; else x "没有监听 :$port → systemctl restart openresty"; fi
done
code() { curl -s -o /dev/null -w '%{http_code}' -m 6 "$1"; }
c=$(code "http://127.0.0.1:8080/");          [ "$c" = 200 ] && p "8080 / 配置页 $c" || x "8080 / = $c"
c=$(code "http://127.0.0.1:8080/api/state"); [ "$c" = 200 ] && p "8080 /api/state $c" || x "8080 /api/state = $c"
c=$(code "http://127.0.0.1:8080/qr_code");   [ "$c" = 200 ] && p "8080 /qr_code 二维码 $c" || x "8080 /qr_code = $c（配置页二维码来源）"
c=$(code "http://127.0.0.1:8081/");          [ "$c" = 200 ] && p "8081 / h5 遥控页 $c" || x "8081 / = $c → h5 遥控打不开"
c=$(code "http://127.0.0.1:8081/qr.png");    [ "$c" = 200 ] && p "8081 /qr.png 二维码 $c" || x "8081 /qr.png = $c（桌面「遥控」格子取这张）"
c=$(code "http://127.0.0.1:8081/api/state"); [ "$c" = 200 ] && p "8081 /api/state $c" || x "8081 /api/state = $c"
c=$(code "http://127.0.0.1:8081/healthz");   [ "$c" = 200 ] && p "8081 /healthz $c" || x "8081 /healthz = $c"

echo "-- 5) 控制面 /api/ 与后端 socket"
box=$(curl -s -m 8 http://127.0.0.1:8080/api/box)
echo "$box" | grep -q '"desktop"' && p "/api/box 能取全盒快照" || x "/api/box 无响应（bridge.lua / api.lua 没装全）"
for b in desktop keybd; do
	echo "$box" | grep -q "\"$b\":{\"online\":true" && p "后端 $b 在线" || w "后端 $b 不在线（对应 unit 没起或 socket 不在 → 键/点击无反应）"
done
r=$(curl -s -m 8 -X POST http://127.0.0.1:8080/api/keybd/key -d '{"name":"LEFT"}')
echo "$r" | grep -q '"ok":true' && p "h5 按键真的落到 keybd（POST /api/keybd/key ok）" || x "h5 按键失败：$r"
r=$(curl -s -m 8 -X POST http://127.0.0.1:8080/api/desktop -d '{"cmd":"state"}')
echo "$r" | grep -q '"ok":true' && p "h5 桌面动作真的落到 desktop（POST /api/desktop ok）" || x "h5 桌面动作失败：$(echo "$r" | head -c 120)"

echo "-- 6) 两个二维码内容对得上当前 IP"
q8080=$(curl -s -m 8 http://127.0.0.1:8080/qr_code | md5sum | cut -d' ' -f1)
qfile=$(md5sum /opt/desktop/assets/icons/qr.png 2>/dev/null | cut -d' ' -f1)
if [ -n "$qfile" ] && [ "$qfile" = "$q8080" ]; then
	p "桌面配置页二维码 = 8080 /qr_code（扫码进 http://$HOSTIP:8080/）"
else
	if [ "$FIX" = 1 ] && [ -x /opt/desktop/tools/gen-qr.sh ]; then
		/opt/desktop/tools/gen-qr.sh "http://$HOSTIP:8080/" >/dev/null 2>&1 || true
		p "已重出 /opt/desktop/assets/icons/qr.png（指向 http://$HOSTIP:8080/）"
	else
		w "桌面 qr.png 与 8080 现场码不一致（换过 IP）→ ./check.sh --fix 或 /opt/desktop/tools/gen-qr.sh http://$HOSTIP:8080/"
	fi
fi
q8081=$(curl -s -m 8 http://127.0.0.1:8081/qr.png | wc -c)
[ "$q8081" -gt 500 ] && p "8081 /qr.png 现场出图 ${q8081}B（内容跟本机 IP:8081 走，不用重生成）" || w "8081 /qr.png 只有 ${q8081}B"

echo "-- 7) lite 应用（桌面「lite」格 / open.lite）"
for u in desktop keybd lite-serve; do
	s=$(systemctl is-active "$u".service 2>/dev/null)
	[ "$s" = active ] && p "$u.service active" || x "$u.service = $s（lite 应用起不来常见原因是 desktop/lite-serve 没起）"
done
[ -x /root/.local/share/lite/tools/lite ] && p "/root/.local/share/lite/tools/lite 可执行" || x "/root/.local/share/lite/tools/lite 不存在 → 盒子 lite 树没装"
[ -x /root/lite.sh ] && p "/root/lite.sh（桌面按图标走这个）" || w "/root/lite.sh 不在（桌面会退到 /opt/desktop/deploy/lite.sh）"
if [ -d /root/.local/share/lite/ws ]; then
	p "/root/.local/share/lite/ws 工作区（lite.sh 的 cd 目标；mem.lock 在 /root/.local/share/lite-serve/）"
elif [ "$FIX" = 1 ]; then
	mkdir -p /root/.local/share/lite/ws && p "/root/.local/share/lite/ws 已创建"
else
	w "/root/.local/share/lite/ws 不存在 → lite.sh 里 'cd /root/.local/share/lite/ws || cd /' 会落到 /（工作区/锁路径不对）→ ./check.sh --fix"
fi
[ "$(sysctl -n dev.tty.legacy_tiocsti 2>/dev/null)" = 1 ] && p "dev.tty.legacy_tiocsti=1（/api/send 敲字进 lite 的前提）" || x "dev.tty.legacy_tiocsti≠1 → /api/send 会 EPERM"

echo
printf '== 合计：✅%d  ⚠️%d  ❌%d\n' "$ok" "$warn" "$bad"
[ "$bad" -eq 0 ] || exit 1
REMOTE

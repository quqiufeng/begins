#!/bin/sh
# remote/install.sh — 把盒子控制面（8080 配置/api + 8081 遥控页）装到盒子（默认 123 x98h）
#
#   ./install.sh            部署 + reload openresty
#   HOST=192.168.1.121 ./install.sh
#
# 幂等：文件覆盖、nginx.conf 只补一次 include 与 user root。
set -e
HOST="${HOST:-192.168.1.123}"
DST="${DST:-/opt/remote}"
OR="${OR:-/usr/local/openresty/nginx}"
HERE="$(cd "$(dirname "$0")" && pwd)"

echo "→ $HOST:$DST"
ssh "root@$HOST" "mkdir -p $DST/www $DST/lua $DST/conf"

b64put() { # b64put 本地文件 远端路径
	B64=$(base64 -w0 "$1")
	ssh "root@$HOST" "echo $B64 | base64 -d > '$2'"
	echo "  $2  $(ssh root@$HOST "md5sum '$2' | cut -d' ' -f1")"
}

b64put "$HERE/www/index.html" "$DST/www/index.html"
b64put "$HERE/www/setup.html" "$DST/www/setup.html"
b64put "$HERE/lua/remote.lua" "$DST/lua/remote.lua"
b64put "$HERE/lua/setup.lua" "$DST/lua/setup.lua"
b64put "$HERE/lua/qr.lua" "$DST/lua/qr.lua"
b64put "$HERE/lua/bridge.lua" "$DST/lua/bridge.lua"
b64put "$HERE/lua/api.lua" "$DST/lua/api.lua"
# 策略文件是现场可调的（改完 reload 生效），已存在就不覆盖，只补默认
if ssh "root@$HOST" "test -f $DST/conf/bridge.policy"; then
	echo "  $DST/conf/bridge.policy 已存在，保留"
else
	b64put "$HERE/bridge.policy" "$DST/conf/bridge.policy"
fi
B64=$(base64 -w0 "$HERE/site.conf")
ssh "root@$HOST" "echo $B64 | base64 -d > $OR/conf/site-remote.conf"
echo "  $OR/conf/site-remote.conf"
B64=$(base64 -w0 "$HERE/setup-site.conf")
ssh "root@$HOST" "echo $B64 | base64 -d > $OR/conf/site-setup.conf"
echo "  $OR/conf/site-setup.conf"

ssh "root@$HOST" '
set -e
CONF='"$OR"'/conf/nginx.conf
cp -n "$CONF" "$CONF.orig" 2>/dev/null || true

# 1) worker 以 root 跑（要连 root-only 的 unix socket）
if grep -qE "^[[:space:]]*#?[[:space:]]*user[[:space:]]" "$CONF"; then
	sed -i -E "s|^[[:space:]]*#?[[:space:]]*user[[:space:]].*|user root;|" "$CONF"
else
	sed -i "1i user root;" "$CONF"
fi

# 2) http{} 里要有 lua_package_path（只加一次）
if ! grep -q "opt/remote/lua" "$CONF"; then
	sed -i "0,/^http[[:space:]]*{/s||http {\n    lua_package_path \"/opt/remote/lua/?.lua;;\";|" "$CONF"
fi

# 3) http{} 里 include 站点（只加一次）
if ! grep -q "site-remote.conf" "$CONF"; then
	sed -i "0,/^http[[:space:]]*{/s||http {\n    include site-remote.conf;|" "$CONF"
fi
if ! grep -q "site-setup.conf" "$CONF"; then
	sed -i "0,/^http[[:space:]]*{/s||http {\n    include site-setup.conf;|" "$CONF"
fi

# 4) 8080 以前是自建 unit（lite setup --port 8080）常驻，现在由 openresty 接管。
#    先停掉再 reload，否则端口冲突 nginx 起不来；unit 文件留一份到 /root/ 备查。
if [ -f /etc/systemd/system/lite-setup.service ]; then
	systemctl disable --now lite-setup.service 2>/dev/null || true
	cp -f /etc/systemd/system/lite-setup.service /root/lite-setup.service.bak 2>/dev/null || true
	rm -f /etc/systemd/system/lite-setup.service
	systemctl daemon-reload
	echo "  lite-setup.service 已停用并移除（备份 /root/lite-setup.service.bak）"
fi

'"$OR"'/sbin/nginx -t
systemctl enable openresty >/dev/null 2>&1 || true
systemctl reload-or-restart openresty
sleep 1
systemctl is-active openresty
systemctl is-enabled openresty
ss -ltnp | grep 8081 || true
'
echo "→ http://$HOST:8081/"

#!/bin/sh
# remote/install.sh — 把 H5 遥控器装到盒子（默认 123 x98h）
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
ssh "root@$HOST" "mkdir -p $DST/www $DST/lua"

b64put() { # b64put 本地文件 远端路径
	B64=$(base64 -w0 "$1")
	ssh "root@$HOST" "echo $B64 | base64 -d > '$2'"
	echo "  $2  $(ssh root@$HOST "md5sum '$2' | cut -d' ' -f1")"
}

b64put "$HERE/www/index.html" "$DST/www/index.html"
b64put "$HERE/lua/remote.lua" "$DST/lua/remote.lua"
B64=$(base64 -w0 "$HERE/site.conf")
ssh "root@$HOST" "echo $B64 | base64 -d > $OR/conf/site-remote.conf"
echo "  $OR/conf/site-remote.conf"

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

'"$OR"'/sbin/nginx -t
systemctl enable openresty >/dev/null 2>&1 || true
systemctl reload-or-restart openresty
sleep 1
systemctl is-active openresty
systemctl is-enabled openresty
ss -ltnp | grep 8081 || true
'
echo "→ http://$HOST:8081/"

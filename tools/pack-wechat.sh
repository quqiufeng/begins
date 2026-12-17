#!/bin/sh
# pack-wechat.sh — 把盒子上的微信（/opt/wechat）打成可直接解包的离线安装包。
#
# 产物：dist/wechat-<版本>-arm64-<日期>.tar.xz（解包 → 跑 install.sh）
#
# 取文件走 `dpkg -L wechat`（= 官方 deb 的清单），再剔掉三样：
#   1. 自带浏览器内核 RadiumWMPF（346M）+ 它的桌面项/图标（wechat-browser）
#      → /opt/wechat 718M 砍到 372M，小程序/公众号/聊天链接/视频号打不开，
#        见 docs/chrome.md §16.8
#   1b. 三个「按需加载的附属件」（默认剔，共 84M / 压缩后 44M；--full 才带）：
#       XEditor/ 27M 文档编辑器、XFile/ 30M 文件预览、ocr_model/ 27M 图片文字识别
#       主程序启动不加载它们（123 现役进程 maps 里没有），只在用到对应功能时才拉
#   2. 个人信息/登录态：~/.xwechat、~/xwechat_files 本来就不在 /opt/wechat 里，
#      这里再加一道白名单（只收 opt/ 和 usr/），杜绝误收
#   3. 盒上手放的 /opt/wechat/bin/wx-detect.lua（规范份在 /opt/desktop/bin，
#      由 tools/deploy-opt.sh 推；不在 dpkg 清单里，天然进不来）
#
# 用法：
#   tools/pack-wechat.sh                        # 从 root@192.168.1.123 打包（精简：只要微信本体）
#   tools/pack-wechat.sh --full                 # 连 XEditor/XFile/ocr_model 一起带（+44M 压缩）
#   tools/pack-wechat.sh --host root@IP
#   tools/pack-wechat.sh -o /tmp/wechat.tar.xz
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
HOST=root@192.168.1.123
FULL=0
out=
while [ $# -gt 0 ]; do
	case "$1" in
	--host) shift; HOST=$1 ;;
	--full) FULL=1 ;;
	-o) shift; out=$1 ;;
	-h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "未知参数: $1" >&2; exit 2 ;;
	esac
	shift
done

[ -f "$ROOT/desktop/deploy/wechat-install.sh" ] || {
	echo "缺 $ROOT/desktop/deploy/wechat-install.sh" >&2
	exit 1
}

VER=$(ssh -o ConnectTimeout=8 "$HOST" 'dpkg -s wechat 2>/dev/null | sed -n "s/^Version: //p"' </dev/null)
[ -n "$VER" ] || { echo "$HOST 上没有装 wechat（dpkg -s wechat 空）" >&2; exit 1; }
[ -n "$out" ] || out="$ROOT/dist/wechat-${VER}-arm64-$(date +%Y%m%d).tar.xz"
STAGE=$(mktemp -d /tmp/wxpack.XXXXXX)
trap 'rm -rf "$STAGE"' EXIT

EXCL=''
[ "$FULL" = 1 ] || EXCL="  | grep -vE '^/opt/wechat/(XEditor|XFile|ocr_model)/' \\
"

if [ "$FULL" = 1 ]; then
	echo "== 取 $HOST /opt/wechat（$VER，无 RadiumWMPF，含附属件 --full）"
else
	echo "== 取 $HOST /opt/wechat（$VER，无 RadiumWMPF，剔 XEditor/XFile/ocr_model）"
fi
ssh -o ConnectTimeout=8 "$HOST" "
set -e
cd /
dpkg -L wechat \\
  | grep -v '^\\.$' \\
  | grep -v '/RadiumWMPF' \\
  | grep -v 'wechat-browser' \\
  | grep -v 'com.tencent.wechatappex.desktop' \\
  | grep -E '^/(opt|usr)/' \\
$EXCL  | while IFS= read -r p; do [ -e \"\$p\" ] || [ -L \"\$p\" ] && printf '%s\\n' \"\${p#/}\"; done \\
  | tar -cf - --no-recursion -T -
" </dev/null | tar -C "$STAGE" -xf -

[ -f "$STAGE/opt/wechat/wechat" ] || { echo "解出来没有 opt/wechat/wechat" >&2; exit 1; }
if [ -n "$(find "$STAGE" -name 'RadiumWMPF*' -o -name 'WeChatAppEx' | head -1)" ]; then
	echo "包里混进了浏览器内核（RadiumWMPF/WeChatAppEx），拒绝打包" >&2
	exit 1
fi
if [ -n "$(find "$STAGE" -name '.xwechat' -o -name 'xwechat_files' | head -1)" ]; then
	echo "包里混进了个人信息目录（.xwechat/xwechat_files），拒绝打包" >&2
	exit 1
fi

# 剔掉附属件时，dpkg -L 里的空目录会漏进来（清单记的是 "/opt/wechat/XFile" 不带尾斜杠），清掉
if [ "$FULL" != 1 ]; then
	rm -rf "$STAGE/opt/wechat/XEditor" "$STAGE/opt/wechat/XFile" "$STAGE/opt/wechat/ocr_model"
fi

# /usr/bin/wechat 不在 deb 文件清单里（deb 的 postinst 里 ln -snf 建的），自己补进包
mkdir -p "$STAGE/usr/bin"
ln -sfn /opt/wechat/wechat "$STAGE/usr/bin/wechat"

cp "$ROOT/desktop/deploy/wechat-install.sh" "$STAGE/install.sh"
chmod 755 "$STAGE/install.sh"

mkdir -p "$(dirname "$out")"
echo "== 压缩 → $out"
# xz -9：373M→~100M（gzip 只有 165M）。解包要 GNU tar 的 -J（装了 xz-utils，debian 自带）
tar -C "$STAGE" -cf - . | xz -9 -T3 -c >"$out.part"
mv "$out.part" "$out"

echo "== 文件数 $(find "$STAGE" -type f | wc -l)  解包后 $(du -sh "$STAGE" | cut -f1)"
ls -lh "$out" | awk '{print "   " $5, $9}'
(cd "$(dirname "$out")" && sha256sum "$(basename "$out")")
echo
echo "装到新盒子："
echo "  scp $(basename "$out") root@<新盒子>:/tmp/"
echo "  ssh root@<新盒子> 'mkdir -p /tmp/wxpack && tar -xJf /tmp/$(basename "$out") -C /tmp/wxpack && sh /tmp/wxpack/install.sh'"

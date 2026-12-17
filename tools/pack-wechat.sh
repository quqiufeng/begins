#!/bin/sh
# pack-wechat.sh — 把盒子上的微信（/opt/wechat）打成可直接解包的离线安装包。
#
# 产物：dist/wechat-<版本>-arm64-<日期>.tar.xz（解包 → 跑 install.sh）
#
# 取文件走 `dpkg -L wechat`（= 官方 deb 的清单），再剔掉这些：
#   1. 自带浏览器内核 RadiumWMPF（346M）+ 它的桌面项/图标（wechat-browser）
#      → /opt/wechat 718M 砍到 372M，小程序/公众号/聊天链接/视频号打不开，
#        见 docs/chrome.md §16.8
#   1b. 三个「按需加载的附属件」（默认剔，共 84M / 压缩后 44M；--full 才带）：
#       XEditor/ 27M 文档编辑器、XFile/ 30M 文件预览、ocr_model/ 27M 图片文字识别
#       主程序启动不加载它们（123 现役进程 maps 里没有），只在用到对应功能时才拉
#   1c. 语音视频（默认剔，--full 才带）：
#       - libvoipCodec.so 19M / libvoipChannel.so 1.5M / libvoipComm.so 0.5M
#         这三个写在主程序 DT_NEEDED 里，直接删 = 加载期报「cannot open shared object」起不来，
#         所以换成**同 soname 同符号名的空壳 so**（自动从原库符号表生成 + 交叉编译，见 slim_stub）
#       - vlc_plugins/ 8.4M + wxplayer 0.9M + libvlc.so*/libvlccore.so*（聊天里放视频用的 VLC）
#       - libwxocr.so 27M + wxocr（图片提取文字；ocr_model 已经不带，留着也用不了）
#       123 盒子没麦克风/摄像头/音箱，只收发文字图片文件，这些一个都用不上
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

# slim_stub <stagedir> <lib.so> ... —— 把 stagedir 里的 lib 换成空壳 so（同 soname、导出同名符号）
# 只有函数/数据对象名和大小被保留，函数体全空、数据全 0；主程序/其它 .so 的符号解析照常通过，
# 真去调语音视频时才走到空实现（盒子上不会走到）。
slim_stub() {
	_dir=$1; shift
	for _rel in "$@"; do
		_lib=$_dir/opt/wechat/${_rel##*/}
		[ -f "$_lib" ] || { echo "slim: 缺 $_lib" >&2; exit 1; }
		_src=$(mktemp /tmp/wxstub.XXXXXX.c)
		_so=$(mktemp /tmp/wxstub.XXXXXX.so)
		python3 - "$_lib" >"$_src" <<'PYSTUB'
import re, subprocess, sys
out = subprocess.run(["readelf", "--dyn-syms", "-W", sys.argv[1]],
                     capture_output=True, text=True).stdout
print("/* 空壳 so：只留导出符号，函数空实现、数据零填充 */")
for line in out.splitlines():
    f = line.split()
    if len(f) < 8 or f[6] == "UND" or f[3] not in ("FUNC", "OBJECT"):
        continue
    name = f[7]
    if "@" in name or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
        continue
    if f[3] == "OBJECT":
        try:
            sz = int(f[2], 16)
        except ValueError:
            sz = 64
        print("char %s[%d];" % (name, max(sz, 64)))
    else:
        print("void %s(void){}" % name)
PYSTUB
		aarch64-linux-gnu-gcc -shared -fPIC -O2 -Wl,-soname,"${_rel##*/}" -o "$_so" "$_src"
		install -m 644 "$_so" "$_lib"
		rm -f "$_src" "$_so"
		echo "   stub ${_rel##*/}: $(du -h "$_lib" | cut -f1)"
	done
}

EXCL=''
if [ "$FULL" != 1 ]; then
	EXCL="  | grep -vE '^/opt/wechat/(XEditor|XFile|ocr_model)/' \\
"
	echo "== 取 $HOST /opt/wechat（$VER）→ 精简包（剔 RadiumWMPF / XEditor / XFile / ocr_model / 语音视频 / VLC / OCR）"
else
	echo "== 取 $HOST /opt/wechat（$VER）→ 全量包（只剔 RadiumWMPF，--full）"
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
	# 语音视频：主程序 DT_NEEDED 里的三个库换成空壳 so，VLC / OCR 直接删
	slim_stub "$STAGE" libvoipCodec.so libvoipChannel.so libvoipComm.so
	rm -rf "$STAGE/opt/wechat/vlc_plugins" "$STAGE/opt/wechat/wxplayer" \
	       "$STAGE/opt/wechat/wxocr" "$STAGE/opt/wechat/libwxocr.so" \
	       "$STAGE"/opt/wechat/libvlc.so* "$STAGE"/opt/wechat/libvlccore.so*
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

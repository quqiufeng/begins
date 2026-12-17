#!/bin/sh
# 微信（Weixin Linux 4.x arm64）离线安装脚本 —— 跟着打包好的 tar.gz 走。
#
# 用法（在解包目录里执行，tar 解到哪就在哪跑）：
#   tar -xzf wechat-<版本>-arm64-nobrowser-<日期>.tar.gz -C /tmp/wxpack
#   sh /tmp/wxpack/install.sh
#
# 干什么：
#   1. 装依赖包（fonts-noto-cjk 是 deb 里的硬依赖；其余是 /opt/wechat 的 ldd 依赖）
#   2. 把 opt/wechat、usr/bin/wechat 软链、桌面项与图标装到 /
#   3. 复查 ldd，报「not found」
#
# 不干什么（故意的）：
#   - 不带微信自带浏览器内核 RadiumWMPF（346M）→ 小程序/公众号/聊天链接/视频号打不开
#   - 不带个人信息与登录态（~/.xwechat、~/xwechat_files 从来不进包，本脚本也不碰）
#   - 不建 box 用户、不配 sway/at-spi/ax 脚本：那些归仓库 tools/deploy-opt.sh
#
# 选项： --force 覆盖已存在的 /opt/wechat（默认拒绝）
set -eu

FORCE=0
for a in "$@"; do
	case "$a" in
	--force) FORCE=1 ;;
	-h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "未知参数: $a" >&2; exit 2 ;;
	esac
done

[ "$(uname -m)" = "aarch64" ] || {
	echo "本包是 arm64（aarch64），当前是 $(uname -m)，装不了" >&2
	exit 1
}

DIR=$(cd "$(dirname "$0")" && pwd)
[ -f "$DIR/opt/wechat/wechat" ] || {
	echo "缺 $DIR/opt/wechat/wechat —— 请在解包出来的那个目录里跑本脚本" >&2
	exit 1
}

if [ -d /opt/wechat ] && [ "$FORCE" != 1 ]; then
	echo "已存在 /opt/wechat，未改动（要覆盖重装加 --force）" >&2
	exit 1
fi

say() { echo "== $*"; }

say "装依赖包"
# 逐包查；同名包在 trixie(t64) 与 bookworm 上叫法不同，都给候选，装不上就跳过，最后靠 ldd 复查兜底
for p in \
	libatomic1 libblkid1 libbrotli1 libbz2-1.0 libc6 libcap2 libdbus-1-3 \
	libexpat1 libffi8 libfontconfig1 libfreetype6 libgcc-s1 \
	libglib2.0-0t64 libglib2.0-0 libmount1 libnspr4 libnss3 \
	libpcre2-8-0 libpng16-16t64 libpng16-16 libselinux1 libstdc++6 \
	libsystemd0 libudev1 libxau6 libxcb1 libxdmcp6 zlib1g
do
	dpkg -s "$p" >/dev/null 2>&1 && continue
	apt-get install -y -q --no-install-recommends "$p" >/dev/null 2>&1 ||
		echo "  跳过 $p（源里没有或装不上）"
done

# 硬依赖：没有中文字体微信界面会全方块/闪退
if ! dpkg -s fonts-noto-cjk >/dev/null 2>&1 &&
	! dpkg -s google-noto-cjk-fonts >/dev/null 2>&1; then
	apt-get install -y -q --no-install-recommends fonts-noto-cjk >/dev/null 2>&1 ||
		echo "  !! fonts-noto-cjk 装失败，微信可能起不来" >&2
fi

if [ -d /opt/wechat ] && [ "$FORCE" = 1 ]; then
	say "覆盖旧 /opt/wechat"
	rm -rf /opt/wechat
fi

say "装文件到 /"
tar -C "$DIR" -cf - opt usr | tar -C / -xf -
chmod 755 /opt/wechat/wechat 2>/dev/null || true

# 软链兜底（包里有，避免上游偶发漏项）
[ -L /usr/bin/wechat ] || ln -sf /opt/wechat/wechat /usr/bin/wechat

say "复查依赖"
missing=
for f in /opt/wechat/wechat /opt/wechat/lib*.so* /opt/wechat/wxocr /opt/wechat/wxplayer /opt/wechat/wxutility; do
	[ -f "$f" ] || continue
	missing="$missing$(ldd "$f" 2>/dev/null | grep 'not found' || true)
"
done
missing=$(printf '%s' "$missing" | grep -v '^$' | sort -u || true)

echo "  装好：$(du -sh /opt/wechat | cut -f1) /opt/wechat（不含自带浏览器 RadiumWMPF）"
if [ -n "$missing" ]; then
	echo "  !! 还缺这些库：" >&2
	printf '%s\n' "$missing" >&2
	exit 1
fi
echo "  依赖齐全（ldd 无 not found）"
echo
echo "下一步："
echo "  - 桌面/微信会话（sway + at-spi + wx.lua）：仓库里跑 tools/deploy-opt.sh --host root@<IP>"
echo "  - 登录：手机扫码，数据自动落在运行用户 ~/.xwechat 与 ~/xwechat_files（本包不带）"

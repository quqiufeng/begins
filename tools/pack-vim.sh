#!/bin/sh
# 打包 vim 配置为可直接部署的发布包。
#
# 仓库里叫 vimrc / vim（不带点，免得本地 ls 看不见），
# 但 vim 只认 ~/.vimrc 和 ~/.vim —— 打包时就地改名，目标机解开即可用：
#
#   tar -xzf vim-config-<日期>.tar.gz -C /root
#   # → /root/.vimrc, /root/.vim/
#
# 用法:
#   tools/pack-vim.sh                 # 出 dist/vim-config-<日期>.tar.gz
#   tools/pack-vim.sh -o /tmp/x.tgz   # 自定输出
set -e

root=$(cd "$(dirname "$0")/.." && pwd)
out=
while [ $# -gt 0 ]; do
	case $1 in
	-o) out=$2; shift 2 ;;
	-h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "未知参数: $1" >&2; exit 2 ;;
	esac
done
[ -n "$out" ] || out="$root/dist/vim-config-$(date +%Y%m%d).tar.gz"

for p in vimrc vim; do
	[ -e "$root/$p" ] || { echo "缺少 $root/$p" >&2; exit 1; }
done

mkdir -p "$(dirname "$out")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 改名成点文件再打包；排除运行时垃圾
cp "$root/vimrc" "$tmp/.vimrc"
cp -R "$root/vim" "$tmp/.vim"
find "$tmp/.vim" \( -name __pycache__ -o -name '*.pyc' -o -name tags \) -prune -exec rm -rf {} + 2>/dev/null || true
rm -rf "$tmp/.vim/backup" "$tmp/.vim/swap" "$tmp/.vim/undo"

tar -czf "$out" -C "$tmp" .vimrc .vim
echo "$out"
ls -lh "$out" | awk '{print "  大小: " $5}'
echo "  内容: .vimrc ($(wc -l < "$tmp/.vimrc") 行) + .vim ($(find "$tmp/.vim" -type f | wc -l) 个文件)"

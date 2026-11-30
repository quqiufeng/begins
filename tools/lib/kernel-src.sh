# 内核源码树定位（被 tools/kernel/*.sh、tools/trim/*.sh source）
#
# 源码树不在 git 里（.gitignore:3 /src/，1.8 G），本机默认已删——驱动都正常了，
# 平时不需要编内核。真要用时从 NAS 取包解压回来即可，脚本不写死绝对路径：
#
#   source "$(dirname "$0")/../lib/kernel-src.sh"
#   KDIR=$(kernel_src_dir)          # 找到就 echo 路径，找不到就打印取包指引并 return 2
#
# 覆盖：KERNEL_SRC=/path/to/linux-7.2.12 tools/kernel/build-install.sh

KERNEL_SRC_DEFAULT="$HOME/kernel/src/linux-7.2.12"
KERNEL_SRC_NAS='http://192.168.1.53:5005/sata11-18072858035/X98H'
KERNEL_SRC_PKG='linux-7.2.12-clean.tar.zst'

kernel_src_usage() {
    cat >&2 <<EOF
内核源码树不存在：$1

这棵树不入 git（.gitignore 里的 /src/，1.8 G），本机默认不保留。
要用就从 NAS 取回（局域网 ~2 s，解压约 9 s）：

  BASE='$KERNEL_SRC_NAS'
  AUTH="\$WEBDAV_USER:\$WEBDAV_PASS"        # 来自 .env
  curl -u "\$AUTH" -o /tmp/$KERNEL_SRC_PKG "\$BASE/$KERNEL_SRC_PKG"
  md5sum /tmp/$KERNEL_SRC_PKG                # 期望 14caf1b5896266e5a822fe44b12c2ed9
  mkdir -p ~/kernel/src && cd ~/kernel/src
  zstd -dc /tmp/$KERNEL_SRC_PKG | tar -xf -  # 顶层就是 linux-7.2.12/
  # 现役 config 也别忘：curl -u "\$AUTH" -o <构建目录>/.config "\$BASE/config-7.2.12-x98"

完整流程见 x98h.md §9.0。也可以直接指现成的树：

  KERNEL_SRC=/path/to/linux-7.2.12 $0 ...
EOF
}

# 打印可用的源码树路径；不可用则打印指引并 return 2
kernel_src_dir() {
    local d=${KERNEL_SRC:-$KERNEL_SRC_DEFAULT}
    if [ -d "$d" ] && [ -f "$d/Makefile" ]; then
        (cd "$d" && pwd)
        return 0
    fi
    kernel_src_usage "$d" >&2
    return 2
}

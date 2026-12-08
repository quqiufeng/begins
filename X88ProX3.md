# X88 Pro X3（125 / S905X3）救砖与换内核记录

> 文件名按**盒子型号**命名。同一颗 SoC 上还有 X99 Max+ / Transpeed X3+ 共用这份 dtb，
> 本文所有路径与结论只对 **125 这台 X88 Pro X3** 成立。

三次翻车，三次都是我自己造成的；eMMC 数据一个字节没丢，最后一次已把 `7.2.12` 跑起来（§12），
分辨率（§13/§14）、**HEVC 硬解**（§15）、**4K H.264 播放**（§16，根因在 ffmpeg 供流不在盒子）也都已修通：

| | 时间 | 我干的 | 坏的在哪 |
|---|---|---|---|
| 1 | 12-05 17:2x | `dd` 自编 7.2.12 覆盖 `/boot/zImage` | eMMC 唯一启动槽 + **Image `text_offset=0`** |
| 2 | 12-06 00:55 | `tar -C /` 砸 `/lib` 软链 | **U 盘的 `/lib`**，不是 eMMC |
| 3 | 12-06 01:0x | `emmc_autoscript` 先跑槽 2，但槽 2 缺 `uInitrd-<ver>` | 静默回落，`uname -r` 永远是老内核 |

这里只记**怎么坏的**和**怎么救的**，以及下次换内核应该怎么走才不会再赌。

---

## 0 一句话

`/boot/uEnv.txt` 写死 `LINUX=/zImage`，`/boot/zImage` 是**唯一启动槽**；我 `dd` 覆盖了它，且自编
Image 的 **`text_offset = 0`**（ophub 内核是 `0x01080000`）—— u-boot `booti` 按
`ram_base + text_offset` 算加载地址，Amlogic 的 `ram_base` 是 0，于是 40MB 内核被拷到**物理地址 0**，
直接烧穿 u-boot 自己，当场黑屏、无网、连回滚脚本都跑不了（§12.1 定案）。
救回方式：U 盘灌 ophub `6.18.66` 镜像 → u-boot 控制台手动 `booti` 起 U 盘系统 →
systemd 的一次性脚本把 eMMC 里的 `zImage.bak-6.18.37-ophub` 写回 `/boot/zImage`。

**换自编内核只有一条正路**：先打 text_offset 补丁（§12.1），再写第二个文件名跑通，最后才改名成正式槽。
2026-12-06 01:18 按此路把 `7.2.12-x88-sm1` 跑起来，08:00 自编已占 `/boot/zImage`（`8922e8a6…`），
原厂 `b7744b10…` 删干净了 —— **`/boot` 上现在没有可回落的内核**，起不来只剩 U 盘救砖（§12.4）。

> ⚠️ **本文所有 `/x96-build/...`、`~/x88Prox3/...` 路径都是历史记录**：那些目录 2026-12-08 16:26–16:29
> 已从本机删除/搬空，全部产物现存于 NAS 一处（`dav://192.168.1.53:5005/sata11-18072858035/x88Prox3`），
> 取回与重编命令见 **§23**。照旧路径敲命令会一律 `No such file`。

## 1 机器

| 项 | 值 |
|---|---|
| 主机 | `root@192.168.1.125`，口令 `1234`，ssh 已免密 |
| 板子 | X88 Pro X3 / `BOARD=s905x3-x88-pro-x3`、`BOARDFAMILY=meson-sm1` |
| 系统 | Armbian `26.11.0`（bookworm），`/` 在 `mmcblk2p2` 13G |
| 内核 | 现跑自编 **`7.2.12-x88-sm1`**（§12.5 验收），占 `/boot/zImage` md5 `8922e8a6…`；`zImage-prev-7.2.12`（`ed6be38d…`）是同版旧编，可手工回滚。**原厂 `6.18.37-ophub` 已删，没有可回落内核**（§12.4）。**非 dpkg 管理**，`dpkg -l \| grep linux-image` 为空，纯手工铺 `/boot` + `/lib/modules` |
| ffmpeg | `/opt/ffmpeg-hw/ffmpeg` = 自编 8.0（chew `85a9aeb`，§16）。**系统 `/usr/bin/ffmpeg` 是 Debian 5.1，4K 供流会饿死，别用** |
| dtb | `/boot/dtb/amlogic/meson-sm1-x88-pro-x3.dtb` |
| 屏 | BenQ 2560x1440@60，`uEnv.txt` 里是 `video=HDMI-A-1:2560x1440@60e` + 固件 EDID（§13，DDC 是死的，别写 1080p） |
| 存储 | **无 SD 卡槽**，只有 USB 口 + eMMC（`mmcblk2`） |

## 2 变砖原因（按致命程度）

### 2.1 致命：唯一启动槽被覆盖

```
$ cat /boot/uEnv.txt
LINUX=/zImage
INITRD=/uInitrd
FDT=/dtb/amlogic/meson-sm1-x88-pro-x3.dtb
APPEND=root=UUID=e2918a01-aca7-4abb-8915-dd305a0480aa ... video=HDMI-A-1:1920x1080@60e
```

`uEnv.txt` 里 `LINUX=` 是个常量，不是"先试 A 不行再试 B"。而 `boot.scr` 里唯一带 `test` 的地方
是找 `uEnv.txt` 本身：

```
$ strings /boot/boot.scr | grep -E "devtype|l_mmc"
setenv devtype "mmc"
setenv l_mmc "2 1 0"
for devnum in ${l_mmc} ; do
	if test -e ${devtype} ${devnum} uEnv.txt; then
```

也就是说：**`/boot/zImage` 这一个文件 = 整台机器的命**。它坏了，`u-boot` 照样会去
`fatload mmc 2:1 zImage`，拿到的是一堆它 boot 不了的东西，然后停在黑屏。

换代内核时我直接 `dd` 覆盖了 `/boot/zImage`，没有留第二槽、没有改 `uEnv.txt` 指新名字、
没有验证过新内核能不能起来。一次写坏 = 无路可退。

### 2.2 直接：自编 7.2.12 的 Image 头 `text_offset = 0`

这是**真正的死因**，12-06 查 ophub `armbian-update` 源码才发现：

```sh
# ophub/amlogic-s9xxx-armbian 里 check_textoffset() 的核心
hexdump -n 15 -x /boot/zImage | head -1 | awk '{print $7}'
# 现在自编内核是 1100（=0x11000000）；全 0 才是变砖那一刀
```

arm64 Image 头偏移 `8..15` 是 `text_offset`。u-boot 的 `booti` 做的是
`relocated_addr = ram_base + text_offset`：

| | text_offset | u-boot `fatload` 去哪 | 结果 |
|---|---|---|---|
| ophub `6.18.37-ophub` | `0x01080000` | `kernel_addr=0x11000000` | 能起（u-boot 自己把差值补上） |
| 我编的第一版 | **`0x00000000`** | 同上 | **40MB 内核砸在物理 0** ← 变砖 |
| 现在的自编（`head.S` 写死） | `0x11000000` | 同上 | **两地址相等，零重定位**，首选 |

> **现行值就是 `0x11000000`**，`arch/arm64/kernel/head.S:63` 里
> `.quad 0x11000000  // Image load offset from start of RAM`
> —— 和 `emmc_autoscript` 的 `setenv kernel_addr 0x11000000` 严格相等。
> 这条是**源码级**改动，以后每次 `make Image` 都自带，不用再二进制打补丁。

物理 0 那一段正是 u-boot 自己（含 PSCI/栈/重定位代码）。拷进去的瞬间 u-boot 就被自己覆盖掉，
所以现象是：**连 `console=ttyAML0` 都没有输出、ping 死、22 关** —— 不是"新内核报错"，是引导器先没了。
这也解释了为什么"换 dtb、换 initramfs、改 uEnv.txt"全都无效：根本没走到内核。

ophub 的官方安装脚本之所以不踩这个坑，是因为它会**自动检查这一项**，不匹配就把 `UBOOT_OVERLOAD`
切成 `u-boot.ext`/`u-boot.emmc` 重定位 u-boot 再引导。我全程手工 `scp`/`cp` 绕过了这套检查。

修法（已改成源码级，一次到位，以后每次编都自带）：

```sh
sed -i 's/^\(\s*\)\.quad\s*0x0*\s*\/\/ Image load offset.*/\1.quad\t0x11000000\t\t\t\/\/ Image load offset from start of RAM, little-endian/' \
       arch/arm64/kernel/head.S
make -j6 Image
hexdump -n 15 -x arch/arm64/boot/Image | head -1 | awk '{print $7}'   # 必须是 1100
```

判据说明：`hexdump -x` 把 `text_offset`（8 字节小端）打成两个 16 位字，
`awk $7` = 低 32 位的高半字 → **`1100` 就是 `0x11000000`**（早先补 `0x01080000` 时看到的是 `0108`，
同一个位置，别拿 `0108` 当唯一答案）。`0000` = 坏的。

一次性二进制补丁（不重编也能救急，内核本身 relocatable）：

```sh
python3 - <<'EOF'
src='/x96-build/out125/arch/arm64/boot/Image'; dst='/tmp/Image-to'
d=bytearray(open(src,'rb').read()); assert d[56:60]==b'ARM\x64'
d[8:16]=(0x11000000).to_bytes(8,'little')
open(dst,'wb').write(d)
EOF
```

`6.18.37` 的 initramfs 里没有 `7.2.12` 的模块这一条仍成立（所以必须配套做 `uInitrd-<ver>`），
但它只是"起不来"的第二层原因，不是变砖那一刀。

### 2.3 帮凶：我以为能从 U 盘自动救 —— 错

eMMC 的 `boot.scr` **只扫 `mmc 2 1 0`**，`setenv devtype "mmc"` 写死，**不扫 usb**。
所以"插上 U 盘再通电等着它自己起来"是错的（我当时先是这么判断的，后来发现 U 盘那次能起来
是因为进了 u-boot 控制台手动 `booti`）。做救援盘必须配 USB 键盘，这是硬前提。

## 3 时间线

| 时间 | 动作 | 结果 |
|---|---|---|
| 12-03 13:07 | 出厂态：`zImage` / `vmlinuz-6.18.37-ophub` 同一份，md5 `b7744b10…` | 正常 |
| 12-05 17:11 | 重做 `/boot/uInitrd`（`initrd.img-6.18.37-ophub` 重新生成后 mkimage） | 无害，里面查不到 `7.2.12` 字样 |
| 12-05 17:14 | 改 `/boot/uEnv.txt`（后又改回原样，现内容是出厂的） | 无害 |
| 12-05 ~17:2x | **`dd` 自编 `7.2.12-x88-sm1` → `/boot/zImage`** | **砖**：黑屏、ping 不通、ssh 不通 |
| 12-05 20:0x | 本机下载 ophub `Armbian_26.11.0_amlogic_s905x3-x88-pro-x3_noble_6.18.66`，灌 U 盘 | 14.6G 盘，写盘约 6 分钟 |
| 12-05 20:1x | 救援盘 ROOTFS 里塞 `restore-emmc.sh` + `restore-emmc.service` | 首次开机自动修 eMMC |
| 12-05 20:1x | 插盘 + u-boot 控制台手动 `booti` 起 U 盘系统 | 起来，`/` 在 `sda2` |
| 12-05 20:2x | `restore-emmc.service` 跑完 | `/boot/zImage` 还原，md5 对上 |
| 12-05 20:2x | 关机 → 拔 U 盘 → 重新通电 | `uname -r` = `6.18.37-ophub` ✅ |
| 12-05 21:10 | 推 `zImage-7.2.12-x88-sm1`、`initrd.img-`、`config-`、`System.map-`、模块 `7.2.12-x88-sm1` | 都在，`/boot/zImage` 未动 |
| 12-05 21:16 / 21:30 | 改 `boot.cmd`→`boot.scr`、改 `emmc_autoscript` 加"先试槽 2" | **`boot.scr` 没人跑**，`emmc_autoscript` 跑但缺 `uInitrd-` |
| 12-06 00:55 | 想重解模块，写成 `tar -C /` → 砸 U 盘 `/lib` | U 盘系统全废（eMMC 无事） |
| 12-06 01:0x | 插盘挂 125 的 `/lib` 修软链；两次冷启动仍 `6.18.37-ophub` | 现象：`FACTORYB SB=1` |
| 12-06 01:1x | 查到 ophub `check_textoffset`：`Image` 头 `text_offset` 必须 `0x01080000` | 定位真死因 |
| 12-06 01:17 | 给 `zImage-7.2.12-x88-sm1` 补 `text_offset`；`mkimage` 出 `uInitrd-7.2.12-x88-sm1` | 两件齐 |
| 12-06 01:18 | 冷启动 | **`uname -r` = `7.2.12-x88-sm1`，`cmdline` 带 `SLOT2B`** ✅（§12） |

## 4 救砖全过程（可照抄）

### 4.1 先确认是不是真砖

本机 `ping`、`ssh` 都试一遍，全不通就是没到用户态，不要指望软件层能救。

```sh
ping -c2 -W2 192.168.1.125
timeout 10 ssh root@192.168.1.125
```

### 4.2 做救援盘

盒子无 SD 槽，用的是 **USB 读卡器/优盘**（`lsblk` 显示 `TRAN=usb` 就行，
`Generic STORAGE DEVICE` 这种读卡器也认）。

```sh
# 1) 取镜像（和盒子同板同 SoC：s905x3-x88-pro-x3）
#    Armbian_26.11.0_amlogic_s905x3-x88-pro-x3_noble_6.18.66.img.gz
#    原件已留档在 NAS（1,215,875,952 B，2026-12-06 07:20，§23.2），别再到处找：
#    curl -u "$WEBDAV_USER:$WEBDAV_PASS" -O \
#      "$WEBDAV_URL/sata11-18072858035/x88Prox3/Armbian_s905x3-x88-pro-x3_6.18.66.img.gz"

# 2) 灌盘（务必先确认 sdX 是那块 U 盘，写错就换你自己机器砖）
sudo sh -c "gzip -dc ~/Armbian_s905x3-x88-pro-x3_6.18.66.img.gz | dd of=/dev/sdX bs=4M conv=fsync"
sudo partprobe /dev/sdX
```

写完的分区布局（实测）：

```
sdb      14.6G            # TRAN=usb
├─sdb1    511M vfat  BOOT
└─sdb2    2.9G ext4  ROOTFS   # 首次开机自动扩到 14.1G
```

盘上 `BOOT` 关键件（确认齐全再往下走）：

```
zImage (44,009,984)   uInitrd   vmlinuz-6.18.66-ophub
uEnv.txt              boot.scr  dtb/amlogic/meson-sm1-x88-pro-x3.dtb
```

### 4.3 往救援盘里塞自动还原脚本

挂 `ROOTFS`（`sdb2`），写两个文件：

`/root/restore-emmc.sh`：

```sh
#!/bin/sh
# 插盘开机自动把 eMMC 的 zImage 还原成原厂备份
exec >>/root/restore-emmc.log 2>&1
echo "=== $(date) 开始"
for p in /dev/mmcblk*p1 /dev/sd*1; do
  [ -b "$p" ] || continue
  T=$(mktemp -d)
  mount -o ro "$p" "$T" 2>/dev/null || { rmdir "$T"; continue; }
  if [ -f "$T/zImage.bak-6.18.37-ophub" ]; then
    echo "找到备份于 $p"
    SRC="$T/zImage.bak-6.18.37-ophub"; SZ=$(stat -c%s "$SRC")
    umount "$T"
    mount -o rw "$p" "$T" || { rmdir "$T"; continue; }
    cp -f "$T/zImage.bak-6.18.37-ophub" "$T/zImage.new" && sync \
      && mv -f "$T/zImage.new" "$T/zImage" && sync
    echo "还原完成: $(stat -c%s "$T/zImage") B (期望 $SZ) md5=$(md5sum "$T/zImage" | cut -d' ' -f1)"
    umount "$T"; rmdir "$T"
    echo "=== 完成，请关机拔卡"
    exit 0
  fi
  umount "$T"; rmdir "$T"
done
echo "没找到 zImage.bak-6.18.37-ophub"
exit 1
```

`/etc/systemd/system/restore-emmc.service`：

```ini
[Unit]
Description=Restore eMMC zImage from ophub backup
After=local-fs.target
Before=multi-user.target

[Service]
Type=oneshot
ExecStart=/root/restore-emmc.sh
StandardOutput=journal

[Install]
WantedBy=multi-user.target
```

启用（挂载点下建软链，别用 `systemctl enable`，那是给运行中的系统用的）：

```sh
chmod +x /mnt/sdroot/root/restore-emmc.sh
ln -sf /etc/systemd/system/restore-emmc.service \
       /mnt/sdroot/etc/systemd/system/multi-user.target.wants/restore-emmc.service
sync && umount /mnt/sdroot
```

> 关键前提：eMMC 的 `p1` 上得有一份 `zImage.bak-6.18.37-ophub`。这次有（12-03 13:07 留的），
> 所以脚本一跑就完事。**如果没有备份，这条路只剩"拿 U 盘系统当临时环境，另外找一份
> 6.18.37 的 zImage 塞回去"。所以动内核之前先 `cp /boot/zImage /boot/zImage.bak-$(uname -r)`
> —— 这条".bak 很丑但救命"是这次唯一的运气。**

### 4.4 插盘 + u-boot 控制台手动起

**eMMC 的 `boot.scr` 只扫 mmc，插盘不会自动起**（见 §2.3）。必须 USB 键盘：

开机连按 `Esc` 进 `=>`，然后：

```
usb start
fatload usb 0:1 ${loadaddr} zImage
fatload usb 0:1 ${ramdisk_addr_r} uInitrd
fatload usb 0:1 ${fdt_addr_r} dtb/amlogic/meson-sm1-x88-pro-x3.dtb
setenv bootargs root=UUID=789a4af1-e4ba-4f82-ae14-185d5235167f rw rootfstype=ext4 console=ttyAML0,115200n8
booti ${loadaddr} ${ramdisk_addr_r} ${fdt_addr_r}
```

`UUID` 是**救援盘自己 `ROOTFS` 的 UUID**，写盘后用 `blkid /dev/sdX2` 查一下，别照抄。
起来后 `/` 在 `sda2`，eMMC 挂在 `mmcblk2`（`p1`=BOOT_EMMC、`p2`=ROOTFS_EMMC）。

### 4.5 自动还原实测日志

```
$ cat /root/restore-emmc.log
=== Tue Dec  1 04:23:50 AM CST 2026 开始
找到备份于 /dev/mmcblk2p1
还原完成: 43018752 B (期望 43018752) md5=b7744b10d0e1983d62acf755f4ae993d
=== 完成，请关机拔卡
```

（时间戳是 `Dec 1`，因为无网络时 RTC 没校时，不影响结论。）

### 4.6 关机、拔盘、重启

```sh
sync; shutdown -h now      # 等 ping 全丢包
# 拔 U 盘 → 重新通电
```

## 5 还原后核对（本次实测，三份 md5 完全一致）

| 文件 | 大小 | md5 |
|---|---|---|
| `/boot/zImage` | 43,018,752 | `b7744b10d0e1983d62acf755f4ae993d` |
| `/boot/vmlinuz-6.18.37-ophub` | 43,018,752 | `b7744b10d0e1983d62acf755f4ae993d` |
| ~~`zImage.bak-`/`vmlinuz-6.18.37-ophub`~~ | 43,018,752 | `b7744b10…` —— **12-06 01:22 已删**（重复件，§12.4.1） |

```
$ uname -r
6.18.37-ophub
$ cat /etc/armbian-release | grep -E "^(BOARD|VERSION|LINUXFAMILY)"
BOARD="s905x3-x88-pro-x3"
LINUXFAMILY=meson64
VERSION="26.11.0"
```

`mmcblk2p2` 13G / 用 3.6G —— **根分区、`/opt`、桌面、数据一个字节没动**，坏的只有 `/boot` 里那一槽。

## 6 残留（本次清理项）

| 项 | 说明 | 处理 |
|---|---|---|
| `/lib/modules/7.2.12-x88-sm1` | 自编内核的模块，已无主（第二次变砖时 `rm -rf` 过，12-05 21:1x 又铺回去 115M） | 换内核成功前别删 |
| `/boot/uInitrd` 18,774,396 B | 已是 7.2.12 的 mkimage initrd（§12.4 复核） | 保留，和 `zImage` 配套 |
| ~~`/boot/zImage.bak-6.18.37-ophub`~~ | 救命的备份 | **12-06 01:22 已删**（§12.4.1）；原厂内核回不来了，只剩 U 盘镜像 |
| `~/Armbian_s905x3-x88-pro-x3_6.18.66.img.gz` 1,215,875,952 B | 救援盘母本（`gzip -t` 通过） | 保留 |
| U 盘（14.6G，BOOT+ROOTFS，内含 restore 脚本） | 125 专用救急盘 | **别格式化**，插上就能再来一次 |

## 7 下次要在 125 上换内核：先补回退，再动手

现在这套是单槽，任何"直接覆盖 `zImage`"的动作等于拿整机赌一次。

> **§7.1/§7.2 那套「槽 2 + `emmc_autoscript` 双槽回落」已经退役**：自编内核已占 `/zImage`，
> 盒上不再有原厂内核可回落，现行流程见 §12.7。下面是当初跑通它时的记录，留着当原理参考。

当初的顺序（**§12 已按此路跑通**）：

0. **先验 `text_offset`**：`head.S` 已写死 `0x11000000`（等于 `emmc_autoscript` 的 `kernel_addr`），
   编完用 `hexdump -n 15 -x Image | head -1 | awk '{print $7}'` 复核，得 `1100`。是 `0000` 就先补，
   否则后面全白做（§2.2）。
1. **新内核写成第二个文件名**：`/boot/zImage-<ver>` + `/boot/uInitrd-<ver>`（`mkimage -T ramdisk` 生成，
   `update-initramfs` 的 `initrd.img-<ver>` 不算），`/boot/zImage`、`/boot/uInitrd` 一个字节不碰。
2. **改 `emmc_autoscript`**（不是 `boot.scr`，更不是 `uEnv.txt` —— §12.2）：加
   `if fatload … zImage-<ver> && fatload … uInitrd-<ver>; then SLOT2B … else FACTORYB; fi`，
   校验时看 `cmdline` 里是 `SLOT2B` 还是 `FACTORYB`。
3. **保留旧槽**：`/boot/zImage` 永远是**已知能起**的那份，不覆盖；回滚就是改回一个名字。
4. **备份在盘上**：`cp /boot/zImage /boot/zImage.bak-$(uname -r)`（eMMC `p1` 上，供 §4.3 脚本使用）。
5. **脚本自己验收**：起新内核后自动 ssh 回来报 `uname -r` + `systemctl is-active desktop`，
   超时没回来就从盘/另一槽回退 —— 不要靠眼睛盯着屏幕判断。

## 8 教训

- **单槽 + 无 fallback + `dd` = 一次失误换整机**。改 `/boot` 前先问"坏了怎么退"。
- **`text_offset` 不是可选项**：Amlogic `ram_base=0`，`text_offset=0` 的内核会把 u-boot 自己覆盖掉，
  表现是"连串口都没有"，不是"内核报错"（§2.2）。
- **先确认哪个脚本真被执行**：`/boot/boot.scr` 是摆设，厂商 u-boot 只 source `emmc_autoscript`（§12.2）。
  改了一天脚本没反应，先查入口再查逻辑。
- **eMMC 的 `boot.scr` 只扫 `mmc`**，"插 U 盘自动救"不存在，USB 键盘是救砖硬前提。
- 盒子**没有 SD 卡槽**，救砖介质只可能是 USB 盘（读卡器走 USB 也算，`TRAN=usb` 就认）。
- `/etc/ophub-release` / `uEnv.txt` 描述的是**现状**，不是操作指南；换内核看仓库文档 + `git log`。
- 一次真实 `.bak` 比十份部署文档值钱 —— 备份丑，但没有它这次只能重装。

---

## 9 第二次变砖（2026-12-06 00:55）：`tar -C /` 覆盖 `/lib` 软链

这次不是内核的问题，内核编得很干净。砖是**装模块的那一条命令**砸出来的。

### 9.1 一条命令的完整因果

```sh
# 我在盒子上执行的（错的）
tar -I zstd -xf /tmp/mod125c.tar.zst -C /
```

模块包是我在主机上打包的：`cd /x96-build/modstage125c && tar -I zstd -cf ... lib`，
所以归档顶层条目是 **`lib/`**。

Armbian noble 是 **usrmerge**：`/lib` 是**软链接** → `usr/lib`。GNU tar 解包到已存在的
软链接路径时不跟随，而是**删掉软链接、建真实目录**，把内容写进去。结果：

| 路径 | 事后状态 |
|---|---|
| `/lib` | 从 `-> usr/lib` 的软链，变成**真实空目录**（只装了 modules） |
| `/lib/ld-linux-aarch64.so.1` | **消失**（原本软链到 `/usr/lib/ld-linux-aarch64.so.1`） |
| `/lib/aarch64-linux-gnu/` | 消失（PAM、libc.so.6 都在这） |

### 9.2 为什么"远程一个入口都没有"

动态链接的程序全部起不来 —— 包括 `bash`、`cp`、`reboot`：

```
$ ssh root@192.168.1.125 'echo alive'
/bin/bash: No such file or directory
```

但 **sshd 进程本身还在**（ping 通、`cat < /dev/tcp/192.168.1.125/22` 返回
`SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13.20`）。新连接进来认证要 `dlopen`
`/lib/aarch64-linux-gnu/security/pam_unix.so` → 失败 → 直接 `Permission denied (publickey,password)`。

**试过的抢救路（都不通，记下来省下次时间）**：

| 尝试 | 结果 | 原因 |
|---|---|---|
| `sshpass ... ssh 'echo alive'` | `/bin/bash: No such file or directory` | sshd 能 fork，exec 失败 |
| `sftp -b`（internal-sftp，不 exec，本想用 `symlink` 命令补回软链） | `Permission denied (publickey,password)` | internal-sftp 也在认证之后，PAM dlopen 先死 |
| `reboot` / `echo b > /proc/sysrq-trigger` | 无法执行 | 都是动态程序 / 没有 shell 可用 |

**结论：`/lib` 一坏，远程等于全断，只能断电插 USB 盘重刷。** 盘当时还插着，仍然必须断电上电——
因为没有任何手段能让机器重启，这一步做不了。

### 9.3 正确写法（唯一区别：`-C` 指向哪里）

```sh
# 对：直接解到模块父目录，去掉归档里的 lib/modules 前缀
tar -I zstd -xf /tmp/mod125c.tar.zst -C /lib/modules --strip-components=2

# 或者：先解到临时目录再 mv（不碰任何系统软链）
mkdir -p /tmp/m && tar -I zstd -xf /tmp/mod125c.tar.zst -C /tmp/m
mv /tmp/m/lib/modules/7.2.12-x88-sm1 /lib/modules/

# 错：任何 -C / 或 -C /usr 的解包，只要归档里有 lib/ bin/ sbin/ 就可能砸软链
tar -I zstd -xf mod.tar.zst -C /
```

**通用规矩：往 usrmerge 系统解包，永不解到 `/`、`/usr`、`/bin`、`/sbin`、`/lib`。**
先看 `tar -tf pkg.tar.zst | head` 的顶层目录，再决定 `-C` 落到哪一层。

### 9.4 这次的内核产物（已编完，别重编）

| 项 | 值 |
|---|---|
| 源码树 | 曾经是 **`/x96-build/125-kernel`**（build 目录 `O=/x96-build/out125`；判定依据：`out125/source` 软链、`out125/Makefile` 里的绝对路径、编译日志 `make: 进入目录"/x96-build/125-kernel"` 三处一致）。<br>**不是** `7.2.12-trim`——那是 121 的树（`7.2.12-x96-trim`，11-16 快照），早先这行写错已改。<br>⚠️ **2026-12-08 16:26 `/x96-build` 整个删了**，源码现在唯一副本 = NAS `x88Prox3/linux-7.2.12-x88-sm1-src.tar.zst`（§23），重编先解包 |
| config 参考 | 仓库内 `configs/config-7.2.12-x88-sm1-X88-Pro-X3-20261208`（248640 B，md5 `8c806df4…`）——**编内核只认这一份**，它就是盒上 `/boot/config-7.2.12-x88-sm1` 的逐字节副本 |
| 编译命令 | 先把源码解回来、参考 config **拷成 build 目录的 `.config`**，再编（路径已随 `/x96-build` 一起改成新位置，旧命令见 §23 末尾「本轮之前的老路径」）：<br>`mkdir -p ~/b125/out125 && cd ~/b125 && tar --zstd -xf linux-7.2.12-x88-sm1-src.tar.zst`（包从 NAS 取，§23）<br>`cp configs/config-7.2.12-x88-sm1-X88-Pro-X3-20261208 ~/b125/out125/.config`<br>`cd ~/b125/linux-7.2.12-x88-sm1 && make O=../out125 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig`<br>`make O=../out125 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j6 Image modules`<br>树里 `arch/arm64/configs/` **只有通用三件**（`defconfig` 107 KB、`hardening.config`、`virt.config`；2026-12-08 从源码包实查，此前这行写「没有这个目录」是错的），**没有** 125 专用 defconfig，所以仍然一切从拷 `.config` 开始，不走 `make defconfig` |
| 结果 | **0 报错**，无"没有规则可制作目标"，无 modpost 未定义符号 |
| **现行已装内核** | `7.2.12-x88-sm1`（盒上 `uname -r`，2026-12-08 复核）<br>`Image` **40,606,208 B**，md5 **`75ef4b208ebdc693445df69989b1676f`**，`COPY arch/arm64/boot/Image` 于 12-06 12:34（`/x96-build/build125-c.log`）<br>已装为 `/boot/zImage`，同为 40,606,208 B、md5 一致（`/boot` 单槽，无槽 2 文件）<br>`text_offset` 实测 `0x11000000`（`od -An -tx8 -j8 -N8 /boot/zImage`），不是变砖时的全 0 |
| 配套文件 | `/boot/config-7.2.12-x88-sm1` 248640 B、`/boot/System.map-7.2.12-x88-sm1` 7,879,811 B（均 12-06 12:03）、`/boot/initrd.img-7.2.12-x88-sm1` 18,774,332 B / `uInitrd` 18,774,396 B（12-06 01:23 那批，未随本次重出） |
| 模块 | 原暂存 = `/x96-build/mod125`（112M，2632 个文件，12-06 12:00），与盒上 `/lib/modules/7.2.12-x88-sm1` 逐字节一致（抽查 `zram.ko` md5 `514eb794e672c4901fe869407327f767` 两边相同）。`O=/x96-build/out125` 的 build 目录里不落 `.ko`（`find out125 -name '*.ko'` = 0），模块只能从这个暂存目录取。<br>⚠️ **本机这份已随 `/x96-build` 删除**，现存唯一副本 = NAS `x88Prox3/mod125/`（2632 个 `.ko` + `modules.order`/`modules.builtin`/`modules.builtin.modinfo`，共 **2635 个文件 / 109,222,547 B**，清单 `MODULES-MD5SUMS` 2632 行，§23） |
| 已清理 | 12-05 的 `out125c`（`Image` 32,981,504 B md5 `41f136f1…`，从未装过）、`modstage125c` / `modstage` / `modstage-fix`、`config-out125-before-1205`、11-16 源码快照 tar —— 2026-12-08 全部删除，不再保留 |

关键项核对过：`DRM_PANFROST=m`、`VIDEO_MESON_VDEC=y`、`SND_MESON_GX_SOUND_CARD=m`、
`SND_USB_AUDIO=y`、`MMC_MESON_GX=y`、`STMMAC_ETH=y`、`DWMAC_MESON=y`、`EXT4_FS=y`。

### 9.5 更正（12-06 01:1x 实测）：重刷的是 U 盘，eMMC 从没重刷过

这一节原来写的是"重刷后 eMMC 变 `6.18.66`、UUID 换掉、残留全没"。**错的**，那说的是救援 U 盘自己。
拔掉 U 盘从 eMMC 起来后逐项核对：

```
$ findmnt -no SOURCE /            → /dev/mmcblk2p2
$ findmnt -no SOURCE /boot        → /dev/mmcblk2p1
$ uname -r                        → 6.18.37-ophub
$ grep KERNEL_VERSION /etc/ophub-release → KERNEL_VERSION='6.18.37'
$ grep ^UUID /etc/fstab           → UUID=e2918a01-aca7-4abb-8915-dd305a0480aa   ← 原厂 UUID，没变
$ ls /boot/zImage.bak-6.18.37-ophub → 还在，md5 = zImage 的 b7744b10…          ← 残留也没没
```

| 项 | 原厂 / 现在（eMMC） | 救援 U 盘（`sdb1`+`sdb2`） |
|---|---|---|
| 内核 | `6.18.37-ophub` | `6.18.66-ophub` |
| root UUID | `e2918a01-aca7-4abb-8915-dd305a0480aa` | `789a4af1-e4ba-4f82-ae14-185d5235167f` |
| `/boot` 时间戳 | 原件 Dec 3 13:07 + 我 12-05 推的 | 全部 Dec 1 17:42（镜像原件） |

所以 §9 那次 `tar -C /` 砸的是**当时正在跑的 U 盘系统的 `/lib`**——因为 eMMC 那时已经黑屏（见 §11），
只能插盘开机，跑的是盘。
**eMMC 换了内核要用的基线仍是 `/boot/config-6.18.37-ophub`，不是 `6.18.66`。**

### 9.6 下一次装机顺序（这次的产物可直接用）

```sh
# 0) 只读确认
uname -r; ls -l /boot/zImage /boot/uInitrd; df -h /boot

# 1) 模块（关键：--strip-components=2，不解到 /）
tar -I zstd -xf /tmp/mod125c.tar.zst -C /lib/modules --strip-components=2
find /lib/modules/7.2.12-x88-sm1 -name '*.ko' | wc -l      # 期望 155

# 2) 新内核写成新文件名，原 /zImage 不动
cp /tmp/Image /boot/zImage-7.2.12-x88-sm1
cp /tmp/.config /boot/config-7.2.12-x88-sm1
cp /tmp/System.map /boot/System.map-7.2.12-x88-sm1

# 3) 切槽：只改 uEnv.txt 一行，改回来就还原
sed -i 's|^LINUX=/zImage$|LINUX=/zImage-7.2.12-x88-sm1|' /boot/uEnv.txt
# 需要换 uInitrd 时同理，但 6.18.37 的 uInitrd 可先复用
grep -E '^(LINUX|INITRD|FDT)=' /boot/uEnv.txt

# 4) 重启后验证（唯一验收标准）
uname -r        # 必须是 7.2.12-x88-sm1
```

失败回退：`sed -i 's|^LINUX=/zImage-.*|LINUX=/zImage|' /boot/uEnv.txt` —— 只要 `/zImage` 没被覆盖，
一行改回去就能起。

**但第 3 步别学我 §11 那样改 `boot.scr`**：脚本里硬编码"先试 `zImage-<ver>`"等于把回退条件
变成"文件能不能读进内存"，而读得进 ≠ 起得来。槽位只在 `uEnv.txt` 里改，`boot.scr` 只认 `${LINUX}`。

## 10 三次翻车对照

| | 第一次（12-05） | 第二次（12-06 00:55） | 第三次（12-06 01:0x） |
|---|---|---|---|
| 我干的 | `dd` 覆盖 `/boot/zImage` 为自编内核 | `tar -xf mod.tar.zst -C /` 砸掉 `/lib` 软链 | 槽 2 缺 `uInitrd-<ver>`，改的还是没人跑的 `boot.scr` |
| 坏在哪 | eMMC 唯一启动槽 + `text_offset=0` | **U 盘**的动态链接器 | eMMC 的启动脚本逻辑 |
| 现象 | 黑屏、无网（u-boot 被内核砸了） | 有网有 sshd，但任何程序都 exec 不了 | **不黑屏**，能进系统但 `uname -r` 永远是 `6.18.37`，`cmdline` 带 `FACTORYB` |
| 远程能救吗 | 不能 | **也不能**（PAM dlopen 失败） | 能（系统是活的），但看不出问题在哪 |
| 救法 | USB 盘 + `booti` + restore 脚本 | 主机上挂 U 盘 `/lib` 改回软链 | `mkimage` 出 `uInitrd-<ver>` → 槽 2 打通 |
| 共同点 | **都是在"只差一步就成功"时省掉的那一步**：省 `text_offset`、省 `--strip-components`、省 initrd 配套 |

**三次都不是内核编不出来，是操作。** 改 125 的系统目录前先默念：
`/lib /bin /sbin` 是软链，`tar -C /` 会砸；`/boot` 单槽，覆盖即赌命；
**新内核"能 `fatload` 进内存"和"能启动"是两件事**（`text_offset` 决定后者）；
**"改脚本没反应"先怀疑改错了脚本**（`emmc_autoscript` 才是入口）。

12-06 01:18 三个 bug 全钉死之后，`7.2.12-x88-sm1` 已在 eMMC 上正常启动，见 §12。

---

## 11 第三次翻车（2026-12-06 01:0x）：槽 2 缺 `uInitrd`，静默回落

### 11.1 现象

`emmc_autoscript` 里已经有"先试槽 2"的逻辑，但每次冷启动 `uname -r` 都是 `6.18.37-ophub`，
`/boot/m?.bin` 之类的标记文件也从没出现过。**不是黑屏，是"根本不换"** —— 比黑屏更难查。

### 11.2 根因：`fatload uInitrd-<ver>` 失败被 `if` 链吃掉

12-05 21:30 我推上去的 `/boot/emmc_autoscript`（**这才是真入口**，见 §12.2）逻辑是：

```sh
if fatload mmc 1 ${env_addr} uEnv.txt && env import -t ${env_addr} ${filesize}; then
  if fatload mmc 1 ${kernel_addr} /zImage-7.2.12-x88-sm1; then
    if fatload mmc 1 ${initrd_addr} /uInitrd-7.2.12-x88-sm1; then     # ← 这里挂了
      ... run boot_start
  setenv bootargs ${APPEND} FACTORYB SB=${slot2bad}                    # ← 悄悄走到这
  fatload mmc 1 ${kernel_addr} ${LINUX}; ... run boot_start
```

`/boot/uInitrd-7.2.12-x88-sm1` **我从来没生成过**（只有 `update-initramfs` 产的
`initrd.img-7.2.12-x88-sm1`，而脚本要的是 `mkimage` 之后的 `uInitrd-`）。`fatload` 返回 1，
整条 `if` 链短路，直接落到 `FACTORYB` 分支用 `${LINUX}=/zImage` 起来 —— 于是永远老内核，
而且 `SB=` 标记一路留在 `cmdline` 里当证据（`FACTORYB SB=1`）。

**好的内核一直摆在旁边，是脚本找不到配套的 initrd 就自己放弃了。**
`/boot/zImage` 从头到尾是原厂的：

```
$ md5sum /boot/zImage
b7744b10d0e1983d62acf755f4ae993d  /boot/zImage       # 43,018,752 B，没动过
```

### 11.3 修法：三个条件必须同时满足

```sh
cd /boot
# 1) Image 的 text_offset 必须是 0x11000000（§2.2），否则前面全白做
hexdump -n 15 -x zImage | head -1 | awk '{print $7}'   # 1100，不是 0000

# 2) 槽 2 的 initrd 必须真存在，且是 mkimage 过的格式
mkimage -A arm64 -O linux -T ramdisk -C gzip \
        -d /boot/initrd.img-7.2.12-x88-sm1 /boot/uInitrd-7.2.12-x88-sm1

# 3) 脚本里槽 2 的文件名要和上面完全一致（/boot 是 vfat，大小写敏感，别用软链）
grep -o '/[a-zA-Z0-9.-]*7\.2\.12[a-zA-Z0-9.-]*' /boot/emmc_autoscript
```

三个缺一个，表现全都是"回到老内核"，一个字的报错都没有。**验证方式只有一个：看 `cmdline` 有没有 `SLOT2B`**：

```sh
cat /proc/cmdline | tr ' ' '\n' | grep -E 'SLOT2B|FACTORYB'   # SLOT2B = 真跑起来了
uname -r                                                      # 7.2.12-x88-sm1
```

`FACTORYB` = 槽 2 没走通（回落）；`SLOT2B` = 走通。这个标记比 `uname -r` 更早暴露问题。

### 11.4 起不起来时先分这一刀

| 现象 | 说明 | 下一步 |
|---|---|---|
| 黑屏 + ping 通 + 22 开 + 程序 exec 不了 | `/lib` 坏了，内核已进用户态 | 插盘挂 `/lib` 修软链（§9） |
| 黑屏 + ping 死 + 22 关 + `text_offset=0000` | u-boot 被内核砸了（§2.2） | 插盘只读查 `/boot` 三件套 md5 |
| **能进系统但 `uname -r` 不变 + `FACTORYB`** | 槽 2 的 `fatload` 链路断了（本节） | 查 `uInitrd-<ver>` 是否存在 |
| 有输出但 panic | initramfs 找不到根 / `run-init` 失败 | 看 panic 里的 `can't execute` 路径 |

### 11.5 已定案（原先的"起不来原因未明"作废）

本节原先写"`7.2.12-x88-sm1` 为什么起不来仍未查明" —— **12-06 01:18 已查明并解决**，就是两件事：
`Image` 头 `text_offset=0`（→ 换掉 u-boot，§2.2）+ 槽 2 缺 `uInitrd-<ver>`（→ 静默回落，本节）。

---

## 12 成功换内核（2026-12-06 01:18）：三个真 bug 和一个假入口

### 12.1 真 bug 1：`text_offset = 0`（这才是变砖那一刀）

见 §2.2 的原理。现场证据：

```
$ hexdump -n 15 -x /boot/zImage | head -1               # 现在的自编 7.2.12
0000000    5a4d    fa40    1019    146d    0000    1100    0000    0000
                                                 ^^^^ 第 7 列 = 1100 → 0x11000000 ✔
$ hexdump -n 15 -x /boot/zImage-prev-7.2.12 | head -1   # 早先补 0108 的版本
0000000    5a4d    fa40    0c19    146d    0000    0108    0000    0000
                                                 ^^^^ 也能起，但多一次重定位
```

arm64 Image 头的 64 字节布局（`arm64/boot/Image` 前 4KB 是头）：

| 偏移 | 内容 | 本例 |
|---|---|---|
| `0x00` | `code0` = `MZ`（`0x5a4d`） | `5a4d` |
| `0x04` | `code1` = 跳到 text 起始的分支 | `fa40 0c19` |
| **`0x08`** | **`text_offset`（8 字节）** | **`00 00 00 11 00 00 00 00` = `0x11000000`** |
| `0x10` | `image_size`（8 字节） | — |
| `0x18` | `flags` | — |
| `0x38` | `magic` = `ARM\x64` | `4152 4d64` |

`hexdump -x` 按 16 位小端打，`text_offset` 占 `$6 $7` 两个字段（`$1` 是地址），
**低 32 位的高半字就是 `$7`**：`0x11000000` → `1100`，`0x01080000` → `0108`，
全 0（坏件）→ `0000`。u-boot 拿到全 0 就把 40MB 拷到物理地址 0 —— 把自己烧了。

**判定命令（以后每次编完内核先跑这一条，`$7` 不能是 `0000`，首选 `1100`）：**

```sh
hexdump -n 15 -x arch/arm64/boot/Image | head -1 | awk '{print $7}'
```

### 12.2 假入口：改 `boot.scr` 一整天无效，因为厂商 u-boot 根本不跑它

`/boot` 里同时存在两个 `boot.scr` 系文件，**125 的厂商 u-boot `bootcmd` 跑的是
`/boot/emmc_autoscript`**（1179 B，12-05 21:30 我改的那个），`boot.scr`（1696 B）只是躺着。
所以我早先"改 `boot.scr` 让它先试槽 2"的两次重启当然没反应 —— 那份脚本从头到尾没被执行过。

| 文件 | 大小 | 谁跑 |
|---|---|---|
| `/boot/emmc_autoscript` | 1179 B | **厂商 u-boot `bootcmd` 直接 source，真入口** |
| `/boot/emmc_autoscript.cmd` | 759 B | 原文（编译 `uEnv` 用） |
| `/boot/boot.scr` | 1696 B | 主线的 distro boot 才认，本机没人用 |

改启动行为**只改 `emmc_autoscript`**，改完 `sync`，不用 `mkimage`（它是明文脚本，不是 `boot.scr` 那种镜像）。

### 12.3 真 bug 2：槽 2 缺 `uInitrd-<ver>` → `fatload` 静默失败

`update-initramfs` 只产 `initrd.img-<ver>`，脚本要的是 `mkimage` 包过的 `uInitrd-<ver>`。
vfat 上又不能建软链，所以只能实打实生成一份（约 18.7MB，`/boot` 510M 空间够）：

```sh
mkimage -A arm64 -O linux -T ramdisk -C gzip \
        -d /boot/initrd.img-7.2.12-x88-sm1 /boot/uInitrd-7.2.12-x88-sm1
# 18,774,396 B（比 initrd.img 多 64 B 头）
```

顺带一个坑：`update-initramfs -c -k 7.2.12-x88-sm1` **必须先有 `/boot/config-<ver>`**，
而且它想在 vfat 上建 `uInitrd` 软链时会失败，把原厂 `/boot/uInitrd` 顶掉 —— 之后必须
`mkimage` 从 `initrd.img-6.18.37-ophub` 重新生成 `/boot/uInitrd`（20,715,101 B）恢复。

### 12.4 最终 `/boot` 状态（2026-12-06 08:00 复核）

```
zImage                       40,536,576  8922e8a6…  自编 7.2.12，text_offset=1100  ← 正式槽
zImage-prev-7.2.12           40,536,576  ed6be38d…  上一版自编（text_offset=0108），手工回滚备用
uInitrd                      18,774,396  mkimage(initrd.img-7.2.12)
uEnv.txt                     470 B   LINUX=/zImage INITRD=/uInitrd FDT=厂商 dtb
                                      + video=HDMI-A-1:2560x1440@60e
                                        drm.edid_firmware=HDMI-A-1:edid/qhd1440.bin cma=512M
emmc_autoscript              831 B   单槽：fatload ${LINUX} → booti ${kernel_addr}
config-/System.map-/initrd.img-7.2.12-x88-sm1
```

**关键变化：自编内核已经占了 `/zImage` 这个正式名，槽 2 那套（`zImage-7.2.12-x88-sm1`
+ `emmc_autoscript` 里的 SLOT2B 分支）已经拆掉。** `/boot` 上现在**没有原厂内核**，
也没有 initrd 双份 —— 起不来就只剩 §0 的 U 盘救砖一条路（镜像在
`/home/quqiufeng/Armbian_s905x3-x88-pro-x3_6.18.66.img.gz`）。这是已知代价，别再指望
`FACTORYB` 回落。

`/boot` 150M/510M（30%），`/` 3.6G/13G（28%），`/lib/modules` 只有 `7.2.12-x88-sm1`（115M）。

### 12.4.1 清掉老内核重复件（2026-12-06 01:22）

`/boot` 曾到 338M/510M（67%）。实测 `md5sum`：`zImage`、`vmlinuz-6.18.37-ophub`、
`zImage.bak-6.18.37-ophub` **三份同 md5 `b7744b10…`**——救砖脚本与 `cp -p` 各留了一份。
所以「老内核」不是一份，是四份。删掉的有：`vmlinuz-`/`zImage.bak-`（重复件）、
`zImage-7.2.12-x88-sm1.hold`（`3afd93f5…` 未补 text_offset 的坏件）、旧 `uInitrd.hold`、
`config-`/`System.map-6.18.37-ophub`、`/lib/modules/6.18.37-ophub`（154M）。

> 当时的结论「必须留 `zImage`+`uInitrd` 做 `FACTORYB` 回落」**已过期**：现在两样都是 7.2.12，
> 回落链不存在了。要真的能回原厂，只有 U 盘镜像这一条。

### 12.5 开机验收（唯一可信证据，2026-12-06 08:00 实测）

```
$ uname -r
7.2.12-x88-sm1
$ tr ' ' '\n' < /proc/cmdline | grep -E '^video|^cma|edid|^mac='
video=HDMI-A-1:2560x1440@60e
drm.edid_firmware=HDMI-A-1:edid/qhd1440.bin
cma=512M
mac=02:00:00:14:34:01
$ cat /sys/class/graphics/fb0/virtual_size
2560,2160
$ dmesg | grep -ci "User-defined mode not supported"
0
$ lsmod | grep -E 'panfrost|meson_vdec'
panfrost  86016 1     meson_vdec  77824 0
$ systemctl --failed
（空）
$ df -h /boot /
/dev/mmcblk2p1  510M  150M  361M  30% /boot
/dev/mmcblk2p2   13G  3.6G  9.5G  28% /
```

### 12.6 非本次引入的已知项（别当新 bug 查）

| 日志/状态 | 说明 |
|---|---|
| `panfrost: no regulator (mali)` | DT 无 mali 供电域，老内核同样有；GPU 照样工作 |
| `Failed to find module 'autofs4'` | 我关了 `AUTOFS_FS`（源码树是空壳，§9），systemd 抱怨而已 |
| `mmc0: Failed to initialize a non-removable card` | eMMC 走 `mmcblk2`，这条是 sdio/emmc 探测残响，老内核同样有 |
| `sda: Read Capacity failed` | U 盘读卡器空槽，插拔即可 |
| `card0-HDMI-A-1/status` == `disconnected` | **正常**：DDC/HPD 是死的（§13.1），`@60e` 把 connector 强开，画面照样出 |
| `modes` 34 项、首位 `2560x1440` | **不是面板读出来的**，是 `edid/qhd1440.bin` 固件带进来的（§13.2） |

### 12.7 下次换内核的标准动作（照抄，别再赌）

```sh
# 1) head.S 已写死 .quad 0x11000000（§2.2），编完仍要复核，$7 必须是 1100
hexdump -n 15 -x arch/arm64/boot/Image | head -1 | awk '{print $7}'

# 2) 先在盒上把当前内核改名留档（vfat 不支持软链，只能 mv/改名）
ssh 125 'cp /boot/zImage /boot/zImage-prev-7.2.12'

# 3) 推上去（40M，走 scp 到 /tmp 再 mv，避免 scp 直写 vfat 写一半）
scp Image 125:/tmp/zImage-new && ssh 125 'mv /tmp/zImage-new /boot/zImage && sync'

# 4) 配套：模块解包用 --strip-components=2（禁止 -C /，§9）
#    ＋ /boot/config-<ver>、System.map-<ver>、initrd.img-<ver>
#    ＋ mkimage -T ramdisk 出 uInitrd（vfat 建不了 `uInitrd` 软链，见 §12.3）

# 5) 重启后只看两件事：uname -r 是新版本、fb0/virtual_size 是 2560,2160
```

**别再手工 `dd` 覆盖 `/boot/zImage` 而不留 `zImage-prev-*`。** 这个盒子只有一条启动槽、
没有回落、u-boot 不跑 `boot.scr`，坏一次就得插 U 盘 + 键盘烧一晚上。

上面这五步已经脚本化：**`x88Prox3/install.sh`**（43085 B / 691 行，POSIX sh；脚本就在包目录里，
因为它的"包目录 = 脚本所在目录"这条约定，`Image`/`config-<ver>`/`mod125` 都在同一层）。
⚠️ 本机 `~/x88Prox3` 已搬空（只剩空 `mod125/` 骨架），先在 NAS 目录里取回整套再跑：

```sh
# 1) 本机：把整套包拉回本地（约 160 MB，见 §23 的一键取回）
mkdir -p ~/x88Prox3 && cd ~/x88Prox3
B="$WEBDAV_URL/sata11-18072858035/x88Prox3"
for f in Image config-7.2.12-x88-sm1 System.map-7.2.12-x88-sm1 install.sh MD5SUMS MODULES-MD5SUMS; do
  curl -s -u "$WEBDAV_USER:$WEBDAV_PASS" -O "$B/$f"
done
# 模块没有 tar 包，只能按清单逐条取（清单本身就是完整文件列表，§23 的坑）
curl -s -u "$WEBDAV_USER:$WEBDAV_PASS" "$B/MODULES-MD5SUMS" -o MODULES-MD5SUMS
awk '{print $2}' MODULES-MD5SUMS | while read -r p; do
  mkdir -p "$(dirname "$p")"
  curl -s -u "$WEBDAV_USER:$WEBDAV_PASS" "$B/$p" -o "$p"
done
for m in modules.order modules.builtin modules.builtin.modinfo; do   # 3 个非 .ko 元数据，清单里没有
  curl -s -u "$WEBDAV_USER:$WEBDAV_PASS" -o "mod125/lib/modules/7.2.12-x88-sm1/$m" \
    "$B/mod125/lib/modules/7.2.12-x88-sm1/$m"
done
md5sum -c MD5SUMS && md5sum -c MODULES-MD5SUMS               # 全套先自证，再碰盒子

# 2) 装
cd ~/x88Prox3
./install.sh -H root@192.168.1.125 --dry-run     # 只检查：md5、text_offset、/boot 空间、dtb/SoC/root=、initrd 源
./install.sh -H root@192.168.1.125               # 真装：模块 → depmod → config/System.map → initrd → zImage-<ver> → uInitrd-<ver> → 切槽
./install.sh -H root@192.168.1.125 --rollback     # 把 uEnv.txt 的 LINUX=/INITRD= 指回 /zImage + /uInitrd（不用 U 盘）
```

**这版不写 `/boot/zImage`。** 自编内核一律落在 `/boot/zImage-<ver>`，`/boot/zImage` 一个字节不碰，
它既是回滚点也是 u-boot 的兜底槽；`--rollback` 只改两行变量，不搬 40MB、不依赖任何备份件完整性。

脚本把本节四条规矩做成硬门槛：`text_offset ≠ 0x11000000` 直接拒装（`--force` 才放行）；
模块走 `tar -C` 到暂存目录再整目录换名，并剔掉树内悬空 `build`/`source` 软链；`/boot` 上的东西一律
先写 `.new`、复算 md5 再 `mv`（vfat 无原子写）；`uEnv.txt` 只改 `LINUX=`/`INITRD=` 两行，
`APPEND`/`FDT` 原样保留。

### 12.8 为什么这脚本必须"一次跑通"（四个已经修掉的二次失败点）

§10 那张表里三次翻车的共同点是"只差一步就成功时省掉的那一步"。`install.sh` 里同样有五处属于这一类，
前四处是 **2026-12-08 15:4x 补的**，全部围绕同一个判据：**失败必须停在"什么都没发生"，不能停在"改了一半"**。

| # | 旧写法 | 什么时候炸 | 现在 |
|---|---|---|---|
| 1 | `/boot` 空间按「新内核 + 50M」算 | **重装同一个版本**时 `.new`(40M) 和旧件并存，峰值多一整套；vfat 写满后 `cp` 不报错，只留半截内核 | 检测到 `zImage-<ver>`/`uInitrd-<ver>` 已存在就再加 `img_kb + 20000`，不够直接 die |
| 2 | `rm -rf /lib/modules/<ver>` 再解包 | 重装同一版本时这棵树**就是正在跑的内核的模块树**，也是回滚槽唯一那棵；中间崩一次（`set -u` 撞未定义变量就够）＝ 系统活着、下次开机没网卡没 DRM | 解到 `/lib/modules/.stage-<ver>.$$`，`.ko` 数量对上才 `rm -rf` + 同目录 `mv`；数量不符只清暂存 |
| 3 | `update-initramfs -c -k <ver>` 直接跑 | 它收尾要建 `uInitrd` 软链，vfat 建不了就**把已存在的 `/boot/uInitrd` 顶掉**（§12.3 实测过）——现在那是回滚槽唯一的 initrd | 跑前留底 + md5，跑完比对，不一样就 `mv` 还原并复算 md5；还原失败明确要求"现在不要重启" |
| 4 | 切槽**写完** `uEnv.txt` 才 `chk_ub` 回读 | 槽名错了（带 `boot/` 前缀、文件不存在）时，`uEnv.txt` 已经指向不存在的文件 —— u-boot `fatload` 失败被 `if` 链吃掉，屏上一个字没有 | 切槽**之前**按 u-boot 视角先验两个槽名 + 回滚点 `/boot/zImage` 非空，验过才写；`chk_ub` 留作事后复核 |
| 5 | 顶层 `set -eu` 配上一个未定义变量 | 15:28 真炸过（`RESCUE_SKIP: parameter not set`）—— 脚本当场退出，位置可能在"模块已删、内核还没写"之间 | 已删掉死变量；`export` 外部依赖一律带默认值 |

验证方式（本机 `/tmp` 里造假的 `/boot`，把这一段脚本原样抽出来跑，不走盒）：

| 场景 | 结果 |
|---|---|
| 槽名齐全 | 切槽成功，`FDT`/`APPEND` 原样 |
| `uInitrd-<ver>` 缺失 / 为空 | die，`uEnv.txt` 未动 |
| 槽名带 `boot/` 前缀 | die，`uEnv.txt` 未动 |
| 回滚点 `/boot/zImage` 没了 | die，`uEnv.txt` 未动 |
| 同一个版本再跑一遍（幂等） | 识别"槽位已经是这两行"，不重写 |
| 模块 `.ko` 数量不符 | die，现役 `/lib/modules/<ver>` 完好 |

### 12.9 2026-12-08 15:30 真砖了一次：脚本堵住了，盒子上那份坏文件没改

§12.8 第 4 行是**预防**：切槽前先按 u-boot 视角验槽名，带 `boot/` 前缀直接 die。
但那一版之前留下的坏值，**一直留在盒子 eMMC 的 `uEnv.txt` 里没人改**。于是断电重启就砖：

```
LINUX=/boot/zImage-7.2.12-x88-sm1        ← 错
INITRD=/boot/uInitrd-7.2.12-x88-sm1      ← 错
```

`emmc_autoscript` 的引导链是 `fatload mmc 1 ${kernel_addr} ${LINUX}` —— **路径的根是 FAT 分区根**，
而 `/dev/mmcblk2p1`（LABEL=`BOOT_EMMC`，UUID=`9176-9155`）里**根本没有 `boot/` 目录**：

```
$ ls -ld /mnt/e/boot
ls: cannot access '/mnt/e/boot': No such file or directory
```

所以 `fatload` 报 not found，而它被 u-boot `if` 链吃掉 → 屏上一个字都没有 → 黑屏 + ping 死 + 22 关。
**这就是"盒子挂了"的全部原因，不是内核问题、不是 dtb 问题、不是 text_offset 问题。**

**修法（不用 U 盘、不用键盘，只要系统还能进）**：

```sh
umount /mnt/e 2>/dev/null || true
mount -o rw /dev/mmcblk2p1 /mnt/e
sed -i 's|^LINUX=/boot/|LINUX=/|; s|^INITRD=/boot/|INITRD=/|' /mnt/e/uEnv.txt
sync

# 验证必须按 u-boot 的视角：FAT 根里真有这个文件吗（不是把字符串再读一遍 —— 那就是自证）
grep -E '^(LINUX|INITRD|FDT)=' /mnt/e/uEnv.txt
for f in $(sed -n 's|^LINUX=||p;s|^INITRD=||p' /mnt/e/uEnv.txt); do
    [ -s "/mnt/e$f" ] && echo "OK   /mnt/e$f $(wc -c < /mnt/e$f) B" || echo "MISS /mnt/e$f"
done
sync; umount /mnt/e
```

本次实测结果（全部通过才断电）：

| 项 | 值 |
|---|---|
| `LINUX` | `/zImage-7.2.12-x88-sm1` → `/mnt/e/zImage-7.2.12-x88-sm1` **40606208 B** ✓ |
| `INITRD` | `/uInitrd-7.2.12-x88-sm1` → `/mnt/e/uInitrd-7.2.12-x88-sm1` **18774396 B** ✓ |
| `FDT` | `/dtb/amlogic/meson-sm1-x88-pro-x3.dtb` **75728 B** ✓（没动） |
| `APPEND` 里 `root=` | `UUID=e2918a01-aca7-4abb-8915-dd305a0480aa` ↔ `blkid /dev/mmcblk2p2` **完全一致** ✓ |

改完断电重启，从 eMMC 新槽正常起 —— `uptime -p` = `up 1 minute` 证明是新进程，不是旧会话。

---

## 13 分辨率与 EDID（2026-12-06 07:56 定案）

> **本节重写。** 早先写的「125 的 HDMI 有 256 B 真 EDID、面板自己报、不需要
> `CONFIG_DRM_LOAD_EDID_FIRMWARE`」**全错**，已作废。真实情况是 DDC 死透了，
> `modes` 全部来自我们喂的固件 EDID + `video=` 强制项。

### 13.1 事实一：HDMI DDC 是死的

```sh
$ cat /sys/class/drm/card0-HDMI-A-1/status
disconnected                       # 不是"没插线"，是 HPD/DDC 读不出来
$ wc -c /sys/class/drm/card0-HDMI-A-1/edid
0 /sys/class/drm/card0-HDMI-A-1/edid
$ i2cdetect -y -r 0                # 0x50 无应答（EDID 就挂这个地址）
```

所以：**这台盒子永远问不出显示器身份**，不管换哪台显示设备（显示器/电视/采集卡）。
`modes` 里那 34 项没有一个字节是从面板读回来的。

### 13.2 三层机制，缺一层就掉到 1024x768

| 层 | 写法 | 作用 | 关掉会怎样 |
|---|---|---|---|
| ① 模式清单 | `/lib/firmware/edid/qhd1440.bin`（256 B，md5 `0469c290…`）+ `drm.edid_firmware=HDMI-A-1:edid/qhd1440.bin` | 让 DRM 以为显示器支持这些模式 | `modes` 只剩驱动兜底表（1080p/1024x768/800x600 几项） |
| ② 强制输出 | `video=HDMI-A-1:2560x1440@60e` | `@e` = 强制 enable 并把该模式塞进 connector 列表 | 没有就打 `[drm] forcing HDMI-A-1 connector on` 这句都没有，屏幕黑/1024x768 |
| ③ 编译开关 | `CONFIG_DRM_LOAD_EDID_FIRMWARE=y` | 没这个，`drm.edid_firmware=` **被静默忽略**（不报错不警告） | ①白写，`modes` 回到兜底表 |

③ 是这次唯一改的 config（原来 `# ... is not set`），`arch/arm64/configs/defconfig` 之外直接改
`/x96-build/out125/.config` 后 `make olddefconfig Image`，新 `Image` md5 `8922e8a6…`。
`/lib/firmware/edid/qhd1440.bin` 是发行版自带的，**不用自己造**。

> §3/§0 里那次「我造 256 B 假 EDID 写 `edid_override`，HDMI 变 `disconnected`、`modes` 全空」
> 是另一回事：`edid_override` 是调试接口，写坏了会让 DRM 判定 EDID 非法。
> **正确入口是 firmware + 命令行**，别碰 `edid_override`。

### 13.3 判据只有一个：`fb0/virtual_size`

```sh
cat /sys/class/graphics/fb0/virtual_size              # 2560,2160  ← 生效
dmesg | grep -c "User-defined mode not supported"     # 0          ← 没被 meson 拒
head -1 /sys/class/drm/card0-HDMI-A-1/modes           # 2560x1440（但这不是证据，见下）
```

**别拿 `status` 和 `modes` 当判据**：`status` 永远是 `disconnected`（DDC 死），
`modes` 是固件 EDID 抄来的清单，`video=` 被拒了它照样在。只有 `fb0/virtual_size` +
拒绝日志计数能证明真切过去了。

### 13.4 `@60e` 的 `e` 不是"随便加"，meson 会按具体时序拒

早先 `video=HDMI-A-1:1920x1080@60e` 被 meson 明确拒绝：

```
meson-drm ff900000.vpu: [drm] User-defined mode not supported:
  "1920x1080": 60 172780 1920 2040 2248 2576 1080 1081 1084 1118 0x20 0x6
```

同样的写法换成 `2560x1440@60e` 就过 —— 所以不是语法问题，是 meson 的 vclk/PLL 表
对**算出来的像素时钟**能不能出。**换分辨率必须实测这一条日志**，不能照抄别人的 `video=`。
（`3840x2160@60e` 在本机**未测**，S905X3 理论上能出 4K60，但要先过 DDC 死 + 时序两道，
试之前务必留 `zImage-prev-*` 和 U 盘。）

### 13.5 顺手加的 `cma=512M`

config 默认 `CONFIG_CMA_SIZE_MBYTES=256`（`CmaTotal` 262144 kB）。4K `3840x2160` 解码实测：
开播后 `CmaFree` 掉到 12 MB，默认 `CAPBUF=20 / NBUF_OUT=8` 直接
`REQBUFS out 失败: Cannot allocate memory`，要退到 `CAPBUF=4 NBUF_OUT=10` 才成功。
`cma=512M` 就是给这条留余量（命令行覆盖 config 默认值）。

### 13.6 回滚

`uEnv.txt` 是纯文本，改一行冷启动即可：

```sh
sed -i 's|video=HDMI-A-1:[^ ]*|video=HDMI-A-1:1920x1080@60e|' /boot/uEnv.txt && reboot
```

**但 `1920x1080@60e` 在本机是被拒的那个时序**（§13.4），回滚到它等于回 1024x768。
真要退，退 `drm.edid_firmware=` 那一段（画面会掉 1024x768 但能进系统），或者干脆用
`1920x1080` **不带 `e`** 让 DRM 走标准 CEA 模式。

---

## 14 换显示器 / 换分辨率：照这个顺序做（别再问）

前提：目标屏接 HDMI，盒子还是这台 S905X3。**顺序不能反**，反了就白屏一晚上。

### 14.1 第一步：确认 DDC 到底通不通（结果决定后面走哪条路）

```sh
cat /sys/class/drm/card0-HDMI-A-1/status          # connected?
wc -c /sys/class/drm/card0-HDMI-A-1/edid          # >0 才有真 EDID
i2cdetect -y -r 0 | grep -c 50                    # 有 50 = DDC 活
```

| 结果 | 路线 |
|---|---|
| EDID > 0 字节 | **A：真 EDID 路线**，`modes` 由屏决定，`video=` 只做强制，固件 EDID 不用管 |
| EDID = 0（**125 现在的状态**） | **B：固件 EDID 路线**，`edid/qhd1440.bin` 必须换成目标分辨率的，否则 `modes` 列表和你要的模式对不上 |

### 14.2 第二步：挑一个 meson 吃得下的时序

不要在 `2560x1440` 和 `1920x1080` 之间猜，直接**逐个试 + 看唯一判据**：

```sh
# 改分辨率（写 uEnv.txt 的 APPEND 行，`video=` 的位置不敏感，但别删）
sed -i 's|video=HDMI-A-1:[^ ]*|video=HDMI-A-1:WxH@RR|' /boot/uEnv.txt
sync && reboot
# 起来后
cat /sys/class/graphics/fb0/virtual_size
dmesg | grep -c "User-defined mode not supported"
```

`0` 且 `virtual_size` 对得上 = 成。不是就换下一个候选。**125 实测已知**：
`2560x1440@60e` ✔、`1920x1080@60e` ✘（被拒）、`1024x768` ✔（兜底）。

### 14.3 第三步：只有走 B 路线才需要换 EDID 固件

判据：`modes` 里**没有**你要的分辨率，且 `status` 是 `disconnected`。

现成的固件都在 `/lib/firmware/edid/`（发行版自带，128 B 一份的标准 CEA 模板 + 125 用的
256 B `qhd1440.bin`）：

```sh
ls /lib/firmware/edid/            # 1024x768.bin 1280x720.bin 1366x768.bin … qhd1440.bin
md5sum /lib/firmware/edid/qhd1440.bin    # 0469c290626474ef6a50009ed86f8d12
```

- 目标分辨率在列表里 → 直接把 `drm.edid_firmware=HDMI-A-1:edid/<那个>.bin` 换过去；
- 不在列表里 → 拿 `qhd1440.bin` 改两个地方：256 B 里最后一段 DTD（偏移 `0x36` 起的 18 字节
  像素时钟/水平/垂直参数）+ 文件长度字段、checksum 都得重算。**这一步最容易把 EDID 写非法，
  写了非法 EDID 的症状是 `modes` 全空、黑屏**，所以改之前先 `cp` 一份到 `/root/`，
  起不来就 SSH 换回去（网络是好的，只有显示坏）。

**永远不要碰 `edid_override`**（§13.2 的坑）。

### 14.4 第四步：改完自检三条

```sh
tr ' ' '\n' < /proc/cmdline | grep -E '^video|^cma|edid'   # 参数真的进了内核
cat /sys/class/graphics/fb0/virtual_size                    # 分辨率生效
cat /proc/fb                                                 # 0 mesondrmfb
```

`/proc/cmdline` 里没有你刚改的值 = `uEnv.txt` 没生效（`emmc_autoscript` 里
`env import -t` 失败、或改错了行），**先修这个，别去怀疑 DRM**。

### 14.5 一句话版

> DDC 死的（125 = EDID 0 字节）→ `modes` 靠 `/lib/firmware/edid/*.bin` 喂 →
> 显示靠 `video=HDMI-A-1:WxH@RR` 里的 `e` 强开 → 判据只看 `fb0/virtual_size` 和
> `dmesg | grep -c "User-defined mode not supported"`。三项参数缺一项就掉 1024x768。

---

## 15 HEVC 硬解全挂：SM1 格式表缺条目（2026-12-06 08:50 定案）

§12 换完内核、§13 分辨率定案之后，**播放任何视频都秒退桌面**。不是播放器退化，
是自编内核里 `meson-vdec` 的 SM1 表**根本没有 HEVC**。这条要记牢，因为它长得像
「播放器坏了」，实际是驱动缺一行。

### 15.1 症状

```
$ /opt/player/play.sh /tmp/t8.mkv
play.sh: 播放结束（退出前日志尾部）：
  SPLIT2 per-frame: read=5.15ms dq=0.00ms sub=0.00ms poll=5006.56ms
  PERF decode=-0.00 fps (-1 frames / 3162.998s)
  PERF feed=10335.90 fps (8 AUs / 0.001s)
  VDEC: 会话 #5 已关闭
```

`poll=5006ms` 就是播放器那个 `STALL: 5.0s 无新帧` 兜底；8 个 AU 全喂进去了，
一帧都不回，重开会话（`#5`）仍然 0 帧，两次之后放弃退出。
**8bit / 10bit 一样退**（本地 `t8.mkv`、`t10.mkv` 都试过），所以跟色深无关。

### 15.2 根因：`vdec_formats_sm1[]` 里没有 HEVC

```sh
$ sed -n '/vdec_formats_sm1\[\]/,/^};/p' drivers/staging/media/meson/vdec/vdec_platform.c \
    | grep -E "pixfmt|firmware_path"
		.pixfmt = V4L2_PIX_FMT_VP9
		.firmware_path = "meson/vdec/sm1_vp9_mmu.bin"
		.pixfmt = V4L2_PIX_FMT_H264
		.firmware_path = "meson/vdec/g12a_h264.bin"
		.pixfmt = V4L2_PIX_FMT_MPEG1
		.pixfmt = V4L2_PIX_FMT_MPEG2
```

对照各平台表的 HEVC 条目数：

| 平台 | HEVC 条目 |
|---|---|
| gxbb / gxl / gxm / g12a | 1 |
| gxlx | 0（本来就没这硬件） |
| **sm1** | **0 ← bug**（修前）/ 1（§15.4 补完） |

S905X3 是有 HEVC 硬解的（原厂 6.18.37-ophub 上放得动），upstream 这张表漏了。
驱动**格式不匹配就回退 `formats[0]`**，而 SM1 的 `formats[0]` 恰是 VP9 条目，
于是 HEVC 流被当成 VP9 处理，加载 VP9 固件，取流后解码块一次不启动。

### 15.3 三条判据（比看 app 日志快）

```sh
# 1) 固件名直接暴露回退到了哪个编码器
$ dmesg | grep -oE "meson/vdec/[a-z0-9_]+\.bin" | tail -2
meson/vdec/sm1_vp9_mmu.bin        # 放的是 HEVC 片源，却加载 vp9 → 就是它

# 2) 解码块中断为 0，但 ES 解析器有中断 → 数据进来了，硬件没跑
$ grep -E "vdec|esparserirq" /proc/interrupts
 79:      ... esparserirq      # 有
（没有 vdec 行，或计数 0）      # 解码硬件从未启动

# 3) 会话内缓冲全卡死
$ grep "HB t=" /tmp/play.log | tail -2
HB t=20 au=488 got=485 out_nfree=8/8 capbusy=0/20   # 修好之后的样子
# 坏的时候是：out_nfree=0/8 got=0 inflight=8 → 8 个 out 缓冲全在驱动手里
```

**别怀疑播放器**：`CAPBUF`/`NBUF_OUT`、GL/plane、CMA 都是后面的事（见 `docs/playback.md`），
拿到 `-1 frames` 先看 dmesg 里的固件名。

### 15.4 修法：给 SM1 表补 HEVC 条目

`drivers/staging/media/meson/vdec/vdec_platform.c`，在 `vdec_formats_sm1[]` 的
VP9 条目之后插一段（照 `g12a` 抄，只把固件换成 `sm1_hevc_mmu.bin`）：

```c
	}, {
		.pixfmt = V4L2_PIX_FMT_HEVC,
		.min_buffers = 4,
		.max_buffers = 24,
		.max_width = 3840,
		.max_height = 2160,
		.vdec_ops = &vdec_hevc_ops,
		.codec_ops = &codec_hevc_ops,
		.firmware_path = "meson/vdec/sm1_hevc_mmu.bin",
		.pixfmts_cap = { V4L2_PIX_FMT_NV12M, 0 },
		.flags = V4L2_FMT_FLAG_COMPRESSED |
			 V4L2_FMT_FLAG_DYN_RESOLUTION,
```

> 注意 `vdec_ops` 用 `vdec_hevc_ops`（不是 VP9 条目里那个也是 `vdec_hevc_ops`——
> SM1 的 VP9 条目借用了 HEVC 的 vdec_ops，容易看串，`codec_ops` 才是区分点）。
> 固件文件 `sm1_hevc_mmu.bin` 树内已有，`/lib/firmware/meson/vdec/` 下正常。

### 15.5 只重编模块 + 热替换（不用重编内核、不用重启）

```sh
# 主机侧：M= 只编 vdec 一个目录
cd /x96-build/out125
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- KBUILD_MODPOST_WARN=1 \
     M=/x96-build/125-kernel/drivers/staging/media/meson/vdec modules -j6
# 产物落在源码树该目录：meson-vdec.ko（131264 B），不是 out125 里

# 盒子侧：覆盖 + depmod + 重载
scp .../meson-vdec.ko 125:/tmp/
K=/lib/modules/7.2.12-x88-sm1/kernel/drivers/staging/media/meson/vdec/meson-vdec.ko
cp /tmp/meson-vdec.ko "$K" && depmod -a 7.2.12-x88-sm1
systemctl stop desktop.service      # 先停桌面，别让 vdec 被占着
modprobe -r meson_vdec; modprobe meson_vdec
systemctl start desktop.service
```

`modprobe -r` 会连带卸掉依赖它的 `meson_vdec` 使用者；`desktop.service` 停着的时候
没人开着 `/dev/video*`，卸载干净。

### 15.6 验收（2026-12-06 08:50 实测）

```
本地 t8.mkv   (1280x720  8bit)：191 帧 / 8.093s = 23.60 fps
本地 t10.mkv  (1280x720 10bit)：191 帧 / 8.030s = 23.79 fps
NAS 硅谷S02E05 (1920x1080 Main10)：
  HB t=30 au=728 got=725 out_nfree=8/8 capbusy=0/20 qmax=0.04
  PLAY: submit=743 shown=743 drop=0 abort=0 pending=0 late=0
  PERF decode=24.06 fps (748 frames / 31.089s)
```

`submit == shown`、`drop=0`、`late=0` 且 `out_nfree` 回到 8/8，才算真通。
修好后 `dmesg` 里 HEVC 会话应当出现 `sm1_hevc_mmu.bin`（不再是 `vp9`）。

### 15.7 踩过的坑

| 坑 | 说明 |
|---|---|
| `pkill -f "play.sh dav://"` | 会匹配到**承载这条命令的 ssh 自身**，把自己的会话杀掉（exit 255）。用 `pkill -f "play[.]sh dav"` 或先 `ps` 精确取 pid |
| 只改 `.c` 不 `depmod` | `modprobe -r/m` 拿到的还是旧 `.ko`，症状一模一样，会误判「改了没用」 |
| 拿 8bit 样片当「能解码」的证据 | 这张表缺的是**整条 HEVC**，8bit 也挂；必须两个都测 |
| 以为要重编内核 | `M=` 单目录出模块即可，40M Image 白编一遍 |
| 下一版内核又漏 | 这是 upstream staging 驱动的缺口，**每次换内核都要复核 §15.2 那条 `grep`** |

## 16 ffmpeg 必须单独编：4K H.264 卡的根因在供流侧（2026-12-06 09:15 定案）

### 16.1 症状

`风S律师 S01E01`（3840x2160 23.98fps ~10Mbps）：画面能出、解码也满速，但**整体只有 17fps**，
每几秒顿一下。1080p 的 HEVC（`硅谷S02E05`）反而 23.9fps 完全正常 —— 所以不是解码能力不够。

### 16.2 根因：Debian 的 5.1 供流间歇饿死，不是解码慢

同一个片源、同一条 `-c:v copy` 链路，只换 ffmpeg 二进制：

| ffmpeg | 解码 | 供流 read | e2e |
|---|---|---|---|
| Debian `/usr/bin/ffmpeg` 5.1 | 24.36 fps | **16.9 ms/帧** | **17.1 fps** |
| 自编 `/opt/ffmpeg-hw/ffmpeg` 8.0 | 24.08 fps | **1.3 ms/帧** | **23.71 fps** |

解码两次都是 24fps（片源 23.98），差别全在「喂帧」上：5.1 那份会间歇把单帧的拉流阻塞拖到十几毫秒，
一帧超时就攒不回来。**判据就是 `read=` 耗时，不是 decode 帧率** —— 看到 `decode=24 fps` 但 `e2e=17 fps`
就该怀疑供流，而不是去查 vdec/GL。

### 16.3 编译（源码在 NAS 侧的本机目录，交叉编 AArch64）

```sh
SRC=/home/quqiufeng/ffbuild/chew        # chewitt 8.0.git，commit 85a9aeb
SYS=/home/quqiufeng/ffbuild/sysroot     # 之前编好的 libdrm/zlib 静态库

cd $SRC    # 必须在源码树内就地编（见 16.7 坑 1）
PKG_CONFIG_LIBDIR=$SYS/lib/pkgconfig PKG_CONFIG_PATH=$SYS/lib/pkgconfig \
./configure --pkg-config=pkg-config \
  --prefix=/home/quqiufeng/ffbuild/dist125 \
  --enable-cross-compile --arch=aarch64 --target-os=linux --cross-prefix=aarch64-linux-gnu- \
  --extra-cflags=-I$SYS/include --extra-ldflags=-L$SYS/lib \
  --disable-doc --disable-debug --disable-autodetect --enable-static --disable-shared \
  --enable-gpl --enable-zlib
make -j6          # 约 5 分钟，6 核
```

**不要再加 `--disable-everything --disable-programs`**：那样只出静态库（上次就卡在这，`/opt/ffmpeg-hw/ffmpeg`
一直不存在）。play.sh 要的是可执行文件，且需要 aac/pcm_s16le 解码、aresample、http/file/pipe、
subrip/ass 编解码 —— `--disable-autodetect` 后这些都在默认组件里，不用逐个 `--enable`。

产物自检（大小 ~24M，只动态链 libc/libm）：

```sh
readelf -d ffmpeg | grep NEEDED     # libm.so.6 / libc.so.6 / ld-linux-aarch64.so.1
./ffmpeg -hwaccels                   # v4l2request（125 走 -c:v copy，有不用）
./ffmpeg -encoders | grep -E ' (ass|srt|mov_text) '
```

### 16.4 坑 2：二进制张口就要 GLIBC_2.38，盒上是 2.36

主机交叉工具链的 glibc 是 2.39，直接编出来要 `GLIBC_2.38`（`fmod`/`fmodf` 在 2.38 换了实现）：
盒上一跑就 `version 'GLIBC_2.38' not found`，**所有播放全废**。

```sh
readelf -V ffmpeg | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -2   # 编完必看
```

静态链接 `libm.a` 走不通（`__frexp`/`__ldexp` 内部别名缺失）。用自带的 `fmod`/`fmodf` 覆盖
（`ffmpeg-fmod-shim.c`，musl 实现），链接时把它排在 `-lm` 前面，需求降到 `GLIBC_2.35`：

```sh
aarch64-linux-gnu-gcc -O2 -fPIC -c ffmpeg-fmod-shim.c -o fmod_shim.o

# 1) 先让 make 把链接行打出来（前面编好之后，删掉 ffmpeg 才会重链接）
rm -f ffmpeg && make V=1 ffmpeg 2>&1 | grep -m1 'aarch64-linux-gnu-gcc' > /tmp/link.sh

# 2) 把该行里第一个 " -lm " 换成 " fmod_shim.o -lm " —— 必须排在 -lm 前面，
#    ld 先命中 shim 的 fmod 就不会去 libm 里取 2.38 版本
sed -i 's| -lm | fmod_shim.o -lm |' /tmp/link.sh

# 3) 手工执行这条链接命令
sh /tmp/link.sh

readelf -V ffmpeg | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -2   # 现在应只剩 2.34/2.35
```

`ffprobe` 同法再来一遍（两者是各自独立的链接单元）。改完最高只剩 `GLIBC_2.35`，盒上 2.36 就能跑。

**两个坑**（2026-12-08 补）：

1. `make V=1 ffprobe` 那条链接行的输出是 **`ffprobe_g`**（带符号的调试版），`ffprobe` 是它
   strip 的产物。手工重链接之后必须自己收尾，否则 `ffprobe` 还是老的那份（时间戳都不变）：
   ```sh
   aarch64-linux-gnu-strip -o ffprobe ffprobe_g
   objdump -T ffprobe | grep -c GLIBC_2.38     # 必须 0
   ```
2. 只 shim `ffmpeg` 不够。仓库里那份 `ffprobe` 一度就是**没 shim** 的，进了 `/opt/ffmpeg-hw/`
   之后每次调用都 `version 'GLIBC_2.38' not found` —— 而 play.sh 的兜底探测正是调它，
   等于静默失效。`tools/deploy-opt.sh` 现在把 ffprobe 当独立项比对（`31ff3594…`），
   未 shim 的旧坏副本 `99cccd4d…` 列在已知列表里，会被自动换掉。

### 16.5 部署

```sh
ssh root@192.168.1.125 'mkdir -p /opt/ffmpeg-hw'
scp ffmpeg ffprobe root@192.168.1.125:/opt/ffmpeg-hw/
# 盒上验收
/opt/ffmpeg-hw/ffmpeg -version | head -1        # git-2025-12-14-85a9aeb
/opt/ffmpeg-hw/ffmpeg -hwaccels
```

顺带把 `/usr/local/bin/ffprobe` 那个壳脚本救活了：它 `FF=${FFMPEG:-/opt/ffmpeg-hw/ffmpeg}`，
之前该路径不存在所以整条废掉，现在能正常调起 8.0（实测 19ms 就有输出）。但注意它是**壳**，
不做 URL 转换：喂 `/sata11-…` 这种 NAS 裸路径会报 `No such file or directory`，
要么给完整 `http://user:pass@192.168.1.53:5005/…`，要么先过 ffprobe 前的手工 URL 编码。

### 16.6 play.sh 的选型条件也得改（commit `c87a6a6`）

原来的挑法要求候选 ffmpeg **报 `v4l2request` 才用**，可 125 的 meson-vdec 全程 `-c:v copy`，
根本不需要 ffmpeg 硬解 —— 于是新编的 8.0 会被跳过，白装。改成按文件顺序优先：

```sh
for _f in /opt/ffmpeg-hw/ffmpeg /usr/local/bin/ffmpeg /usr/bin/ffmpeg; do
	[ -x "$_f" ] || continue
	FFMPEG=$_f; break
done
```

硬解能力仍由下面「`-hwaccels` 有 v4l2request + 找到 cedrus 的 media 设备」那段单独判定，
**123（cedrus + RAW 上屏）逻辑没变**。

### 16.7 验收（2026-12-06 09:18 实测）

```
$ /opt/player/play.sh "/sata11-.../S01/风S律师...S01E01.2160p...H264.mp4" 0 20
  PHASE feed=19.794s  active=19.973s  tail=0.150s  write=0.000s  eos=0
  PERF decode=24.08 fps (481 frames / 19.973s)
  PERF feed=24.35 fps (482 AUs / 19.794s) wall=20.329s  e2e=23.71 fps  bitstream=1.21 MB/s
  aout: 退出 wall=21.42s 写入=19.97s 差=-1453 ms(≈buffer 深度) xrun=0
```

`e2e=23.71` 对片源 `23.98` 只差 1%，`xrun=0`，不再有周期性顿卡。

### 16.8 踩过的坑

| 坑 | 说明 |
|---|---|
| 源码树内有 `config.h` | "Out of tree builds are impossible with config.h in source dir" → **只能就地编**，别 `mkdir build && ../configure` |
| 忘了 `--pkg-config=pkg-config` | 默认 `false`，于是 `libdrm`/`linux_media_h`/`v4l2_timeval_to_ns` 全都"依赖不满足"，报错很长其实只差这一行。手工 `pkg-config --exists libdrm` 是过的，别被误导 |
| `--disable-everything` | 只出库不出 `ffmpeg`，本轮的坑就出在这。要可执行文件就别加 |
| 不查 `readelf -V` | GLIBC 版本超了，盒上表现是"根本没有 ffmpeg"，容易以为是部署/权限问题 |
| 以为要重编内核 | 供流是用户态的事，`meson-vdec`/DPU 一行没动 |
| 拿 1080p 的片子判断 | 1080p HEVC 用 5.1 也跑满 23.9fps，**只有 4K H.264 能暴露这个供流问题** |
| 部署完不先手跑一次 | 盒上 glibc 不匹配时 `play.sh` 只会说「播放失败」并把 stderr 吞进日志尾巴，看不出是 glibc。**先 `/opt/ffmpeg-hw/ffmpeg -version` 单跑一次**再上播放器 |

## 17 流畅度收口：GPU 单帧打不进预算，就从三处挤（2026-12-06 11:0x 定案，commit `d7b42bd`）

### 17.1 先量死预算

4K 24p 的帧预算 = 1/23.98 = **41.7 ms**。125 上实测一帧的 `sub`（交上一帧的
等待，流水开之后它就等于 GPU 单帧时长）= **39~40 ms**，`draw avg=20.5 ms`
（`GL1PASS=1` 单遍 19.75 ms，几乎不降），`flip` 15~21 ms。

先把"是不是软渲染"这条排除掉——量进程自己的 maps：

```sh
pid=$(ps -eo pid,comm | awk '/v4l2/{print $1}' | head -1)
grep -oE "/[^ ]*(dri|EGL|GLES)[^ ]*" /proc/$pid/maps | sort -u
# /usr/lib/aarch64-linux-gnu/dri/meson_dri.so      ← panfrost + meson kmsro
# grep -ciE "swrast|llvmpipe|softpipe" → 0
```

`meson_dri.so` 就是 Mali-G31 的 panfrost（meson 是 kmsro 那层），**不是软渲染**。
也就是 1080p 量级两个 pass（4.14 M px）在这颗 GPU 上真的要 40 ms。
`GLLUT8=0`（关 3D LUT）draw 只从 20.9 掉到 20.0——LUT 和采样都不是主因。

> 别再拿 123 的 8.5 ms 当对照：123 走的是 cedrus + DMABUF 直出，压根不经 GL，
> 两者不是同一条路。

结论：40 ms 打不进 41.7 ms 的预算，硬扛不下来，只能**同时**减 GPU 开销、
并且别让 CPU 跟着一起等。

### 17.2 三处改动

| 改哪 | 干什么 | 效果 |
|---|---|---|
| `glout.c`/`render_gl.c` | 上屏流水（环深 3）：GL 提交不再同步等 fence，本帧入队、把上一帧的 owner 交回去 | 4K `submit` 25.9 → **19.2 ms** |
| `glout.c` autoup | 非整数倍也放行到 DPU：2560x1440 屏 + 1080p 量级 pass1 是 1.333 倍 | 4K path2 少写 1.6 M 片元，省 ~8 ms |
| `v4l2hevc.c` 配速兜底 | 声音停走时改成「上一次 due + 1 帧」递推 | 消掉假丢帧（见 17.4） |

DPU 那条的判据和显式 `DPUSCALE` 保持一致：target 与屏**同比例**（0.5% 容差）、
倍数 ≤ 4、pw ≥ 640。所以 16:9 源在 16:9 屏上才会走，4:3 源不会误放大。
探针失败照旧回退整屏 target，不会黑屏。

流水那条要在 `glout_reset`/`glout_repaint`/`gl_out` 前先 `glout_flush_pending()`，
否则上层（`render_gl.c` 的 `gl_submit`）攒着一堆没回收的 capbuf，seek 时直接卡死。

### 17.3 验收（2026-12-06 11:0x）

| 源 | 屏 | `submit` | 丢帧 |
|---|---|---|---|
| 4K H.264（风S律师 2160p） | 2560x1440@60 | 19.2 ms | **1.85%**（复测 0.79%），改前 9.50% |
| 1080p HEVC（硅谷 S02E05） | 1920x1080@24 | 36.6 ms | **0.32%**，改前 3.35% |

1080p 那行的 36.6 ms 别当 GPU 看：24 Hz 屏一帧 vblank 就是 41.7 ms，`sub` 里
大部分是等 vblank。**所以 1080p 源千万别为了"看起来快"把屏切回 60 Hz**——
24p 内容在 60 Hz 上是 3:2 pulldown，每两帧一抖，比丢 0.3% 帧难看得多。

### 17.4 那 9.5% 里有 8% 是假的：配速兜底的锚点算错了两笔

改之前日志里成片的 `late=61261.3 ms`（60 s！），而 `shown` 根本没动。
`play_due` 的两条兜底（没声卡 / 声音停走 1 s 以上）用的是绝对零点：

```c
if (ms < 0) return g_t_clock0 + pctl_pause_seconds() + got / g_play_fps;
```

两个错一处凑一半：

- `g_t_clock0 = t_play0 - g_ss0`（建的时候就减过段起点），
- `got` 是**从段起点 0 数**的（`g_seek_got` 才是段起点的帧号）。

所以内容绝对位置应该是 `g_seg_ss + (got - g_seek_got)/fps`，老写法把这两笔
全丢了：60 s 处起播的片子，due 比 now 早整整 60 s → 帧帧判"迟到"。

而兜底恰恰只在**片子收尾关音频**和 **xrun/FIFO 断流**时触发——两处都该只是
画面自己按帧率往前走，结果被全判成"晚了 60 s，丢掉"。

**只补锚点还不够**，实测又掉回 11%。加探针打真值：

```
FREEWHEEL#1 t0=11618.82 ss=60.00 seekgot=0 got=248 now=11690.27 -> due=11689.16
```

锚点已经对了（`due` 只早 1.1 s，不是 60 s），但那 1.1 s 是**接管那一刻的
存量滞后**（音频先 EOF，画面还按音频钟走，交接瞬间就差这么多）。绝对轴
如实反映 → 尾巴上每一帧都"迟到 1.1 s" → 全丢。

存量不是漂移，不该倒到帧上。最终做法是**接管时量一次、锁成常量**：

```c
abs_due = g_t_clock0 + pctl_pause_seconds() + g_seg_ss +
          (double)(got - g_seek_got) / g_play_fps;
if (!g_fw_on) { g_fw_on = 1; g_fw_lag = clamp(now_s() - abs_due, ±2.0); }
return abs_due + g_fw_lag;
```

日志会打一行 `PACE: 配速转兜底（声音停走），锁存滞后 +1201 ms`，看到它就知道
兜底接管过、当时欠了多少。

> 中间试过「上一帧 due + 1/fps」递推：能跑（1.85%），但递推没有绝对锚点，
> 掉一帧就永久偏一帧，没声卡（`-a 0`）时越播越飘，**放弃了**。留下的这版
> 是绝对轴 + 恒定滞后，自带纠偏。

**判据**：`late` 是几十秒、`shown` 不涨、`drop=0` → 兜底锚点错，不是慢。

### 17.5 对 121/123 的边界：三条都靠运行期判断，不靠"没部署"

125 的改动全在**共用源码**里，所以不能靠"只 scp 到 125"担保。逐条看：
在 121/123 的硬件与配置下，它们要么根本不进新分支，要么判据当场退化。

| 新行为 | 121/123 上为什么不生效 |
|---|---|
| 上屏流水（本帧入队、交上一帧） | `g.pipe = !(g.nfence && !g.glfin)`——**有 EGL native fence 的盒子流水自动关**（123 是 Mesa 25.0.7，native fence 可用），走逐帧 `glFinish` 老路。日志里那行 `GLOUT: 上屏流水 关（逐帧 glFinish）` 就是判据 |
| `gl_submit` 延后一帧还 owner | 改成 `if (r->done && glout_pipe_on())`，流水关着就**当场还**（原来无条件延后，会给 123 多压一张 busy 的 capbuf）。125 上 `GLPIPE=0` 走过这条路：`submit=shown`、`pending=0`、`abort=0` |
| DPU 非整数倍放大 | `up = g.up_ok ? auto_up(...) : 0`。H618 的 plane `.scaler_mask = 0`，探针把 `up_ok` 置 0 → 永远整屏 target，新分支进不去；且 target 与屏同比例才放行，123 的内容模式下 `target == 屏`，连整除分支都跟以前一样 |
| 配速兜底绝对轴 | `SS=0` 且没 seek 时（121/123 的常态）`g_seg_ss=0`、`g_seek_got=0`，公式与改动前**逐字等价**；有声卡时压根不走这条路 |

**部署事实**（2026-12-06 11:1x 核过）：123 上 `/opt/drm/v4l2hevc-aarch64`
还是 12-04 20:33 那只（md5 `aa655aa6`），`/opt/player/play.sh` 还是 12-04 22:31；
121 离线（`No route to host`）。今天只往 125 推了二进制，仓里只改了 `hevcdec/`。

**给 123 重编时要做的**：先看它日志里有没有 `上屏流水 开`。123 的 Mesa 有
native fence，正常情况下应该是"关"；如果哪天出现"开"，说明 fence 探测失败，
那是新问题，别当优化接受。

### 17.6 123 已推新二进制并做 A/B（2026-12-06 11:2x）

`d33855c9` 推到 123 的 `/opt/drm/v4l2hevc-aarch64`（20 MB，11:17）。123 上
**流水判据按预期关闭**：

```
GLOUT: 上屏流水 关（逐帧 glFinish）（环深 3）
```

第一轮看到掉 4~5 帧、`late` 全是 42–45 ms（阈值 42 ms），像是"多了一帧延迟"。
不敢当抖动放过，从 git 取 `02da09e`（12-04 20:33 那只 `aa655aa6` 对应的提交）
编一份对照跑同参数：

| | 第 1 次 | 第 2 次 | 第 3 次 |
|---|---|---|---|
| 旧（`02da09e` 重编） | 丢 1 | 丢 0 | 丢 0 |
| 新（`d33855c9`） | 丢 0 | 丢 1 | 丢 0 |

**分布相同，无回退**。那 4 帧是起播预热（`第3帧 late=69ms`）+ `late` 恰好贴
42 ms 阈值（24fps 一帧 41.7 ms）的边缘抖动，不是稳定延迟。

一个坑记一下：`02da09e` 的 `render_gl.c` 里 `gl_submit` 还是个 `return -1` 的桩，
GL 上屏当时由 v4l2hevc 直接调 `glout_frame`。所以**别用 `gl_submit` 的 diff
判断 123 行为差异**——两版的这个函数根本不在同一条调用链上，要比就比
`RAWIN: 落后丢帧` 的分布。

## 18 4K HEVC 10bit HDR 播不动：FBC 工作区预分配 + CMA 加到 768M（2026-12-06 11:45 定案）

### 18.1 症状

`Sicario.2015.BluRay.2160p.TrueHD.Atmos.7.1.x265.10bit.HDR-ALT.mkv`（3840x1600，10bit）
一起播就来这个，**8bit / 1080p 却全好**：

```
src_change -> 3840x1600 dpb=16 bitdepth=10
Aborted
FAIL QBUF out: Input/output error
```

### 18.2 根因：不是总量，是碎片；光有碎片也不行

每个 CAPTURE buffer 除自己那块（4K 10bit NV12M ≈ 8.8 MiB）之外，还要一块
**12,320,768 B = 3008 页**的连续 FBC 压缩工作区，16 个 buffer 就是 16 块。
`vb2` 一个个去要 3008 页时，CMA 早被切碎了 → 中途失败 → 整个会话 Aborted。

但实测证明**只把碎片解决掉还不够**，预算本身也是紧的。512 MiB CMA 的账目：

| 项 | 大小 |
|---|---|
| FBC 工作区 16 × 12032 KiB | 188 MiB |
| CAPTURE 16 × 8.8 MiB | 141 MiB |
| OUT 8 × 6.3 MiB | 50 MiB |
| GL 出图缓冲（3840x1600 RGBA ×3） | ~74 MiB |
| 内核/桌面/别的 | ~23 MiB |
| **合计** | **≈476 / 512 MiB** |

第一版把池子预分配成功之后，紧接着又有一笔 **7344 页（30 MiB）单块**分配失败：

```
fbc prealloc: 16 x 12032 KiB = 188 MiB before CAPTURE bufs
cma: __cma_alloc_frozen: reserved: alloc failed, req-size: 7344 pages, ret: -16
=> 10302 free of 131072 total pages          ← 36 MiB 空闲，全是 64 页的碎片
FAIL QBUF out: Cannot allocate memory
```

也就是 4K 10bit 这条路径**天生就差 30 MiB 余量**，靠调度救不回来。

### 18.3 三处改动

1. **驱动：`vdec_queue_setup()` 里预分配 FBC 池**（`../125-kernel` 树上）
   在 `process_num_buffers()` 之后、`vb2` 分配 CAPTURE 之前，按 **S_FMT 已经拿到的
   宽高**一次要 `nbuf` 块连续 FBC，挂在 session 上（`vdec.h` 加
   `fbc_va/fbc_pa/fbc_size/fbc_n`）；`codec_hevc_setup_buffers()` 里认领：
   分辨率匹配就按块切给每个缓冲，不匹配按原样释放、回退老路径。
   打点：`fbc prealloc: %u x %u KiB = %u MiB before CAPTURE bufs`。
   **"在 vb2 之前"是关键** —— 池子要占大块连续段，必须先到先得。
2. **驱动：HEVC 格式表的 `max_buffers` 24 → 16**（`vdec_platform.c`，5 张表全改）
   DPB 在 `codec_hevc.c:1479` 就写死 16，第 17 个 buffer 除了白烧 21 MiB
   （8.8 + 12.3）CMA 没有任何用处；顺带让池子大小和 `num_dst_bufs` 天然对齐
   （播放器要 20 个也只会拿到 16，它对 `rb.count` 有容错）。
3. **盒子：`/boot/uEnv.txt` 的 `cma=512M` → `cma=768M`**
   DT 里 `linux,cma` 只写了 `size=0x10000000`（256M），512 全靠 cmdline 盖。
   RAM 到 `0xF0000000`（3.7 GiB），768M 的基址约 `0xD0000000`，不压 secmon、不越界。
   重启后 `CmaTotal: 786432 kB` / `CmaFree: 705440 kB`。

### 18.4 验收（2026-12-06 11:47 实测，`/tmp/p3.log`）

```
fbc prealloc: 16 x 12032 KiB = 188 MiB before CAPTURE bufs
PHASE feed=39.983s  active=40.165s  tail=0.150s  eos=0
PERF decode=23.93 fps (961 frames / 40.165s)
PERF feed=24.04 fps (961 AUs / 39.983s)  wall=40.376s  e2e=23.83 fps
aout: xrun=0
```

`dmesg` 零 `alloc failed`、零 `Aborted`，片源 23.98fps 基本满速。同一份 `.ko`
对 8bit 1080p 无影响（池子按实际 S_FMT 宽高算，1080p 才 ~3 MiB/块）。

### 18.5 只重编模块的坑

`make -C /x96-build/125-kernel M=... modules` **会报 `Kernel configuration is invalid`**
（源码树里没有 `.config`）；必须 `cd /x96-build/125-kernel && make O=/x96-build/out125
ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- M=drivers/staging/media/meson/vdec modules`。
注意这种写法 `.ko` 仍落在**源码目录**里（不是 `out125`），部署时按源码目录取。

## 19 vdec 内建进内核：`VIDEO_MESON_VDEC=y`，彻底告别 `.ko`（2026-12-06 12:0x 定案）

### 19.1 为什么改

§15.5、§18.5 记了同一个坑：`make M=... modules` 会把源码树的 `Module.symvers`
**覆盖成只含该目录的版本**，之后整树构建 modpost 一片 `undefined`（`wwan.ko` 找
`gnss_insert_raw`——这棵树被裁剪过，`gnss/`、`rpmsg/` 是空目录）。每次换内核都要
`depmod` + `modprobe -r/m` 手工同步模块，而且模块与内核的 CMA/FBC 池配置极易错配
（§18 的 4K 10bit 就是模块版本落后一版时踩的）。

用户口径：「改 config 完整编译内核，不要 ko」。所以把解码链整条内建：

```
CONFIG_VIDEO_MESON_VDEC=y        # 原 m
CONFIG_VIDEOBUF2_DMA_CONTIG=y    # 原 m，vdec 的 CAPTURE 队列靠它
CONFIG_V4L2_MEM2MEM_DEV=y        # 原 m，m2m 框架
```

三个都是 `select`/`depends` 关系，必须一起改，单独改 `VIDEO_MESON_VDEC=y` 会让
`olddefconfig` 把另外两个自动提成 `=y`（结果一样，但显式写下来便于 review）。

### 19.2 构建坑：modpost 报一片 undefined 不是 config 坏了

`drivers/Makefile` 里 `gnss/`、`rpmsg/`、`dfl/` 目录被删空但 Makefile 没删行，
`Module.symvers` 在 `make M=` 之后又被覆盖，全量 modpost 就会对 `wwan.ko` 等报
`undefined symbol`。**这不是 config 问题，别去动 config**（动 config 会触发
`Restart config` + stdin EOF，见 §1 的教训）。正解两条：

- 正常增量构建时不用管，`Module.symvers` 会由 `vmlinux.symvers` 重建；
- 必须绕过时用 `KBUILD_MODPOST_WARN=1`，并把 make 的 stdin 接 `/dev/null`。

判据：日志里 `Restart config` 计数为 0、`OBJCOPY arch/arm64/boot/Image` 出现、
`System.map` 有 `meson_vdec_driver_init` / `vdec_probe`。

### 19.3 内建后的样子（和模块态的区别）

| 东西 | 模块态 | 内建态 |
|---|---|---|
| `lsmod \| grep meson_vdec` | 有 | **没有**（不是没加载，是没模块） |
| `modinfo meson_vdec` | `filename: .../meson-vdec.ko` | `filename: (builtin)` |
| `/lib/modules/<ver>/.../meson/vdec/` | 有 `.ko` | **目录不存在** |
| `modules.builtin` | 无 | 含 `kernel/drivers/staging/media/meson/vdec/meson-vdec.ko` |
| 驱动绑定 | 需 `modprobe` | 开机即 `ff620000.video-decoder` 已挂上，`/dev/video0` 开机即有 |
| `dmesg` | `meson-vdec: ...` 在 modprobe 时打 | 开机打的 `fbc prealloc` 直接来自内核 |

`modinfo meson_vdec` 仍能查到 `(builtin)`，**别拿 `lsmod` 作为「驱动在不在」的判据**。

### 19.4 部署（Image + 模块集必须同一次构建）

```bash
# 1. Image 直接换槽，旧版留档改名（§12.7）
scp arch/arm64/boot/Image 125:/boot/zImage.new
ssh 125 'cp /boot/zImage /boot/zImage-prev-7.2.12; mv /boot/zImage.new /boot/zImage'

# 2. 模块集用 rsync --delete，必须带 --delete：旧 meson-vdec.ko 不清掉会和内建驱动打架
cd /x96-build/mod125/lib/modules
rsync -a --delete --exclude build --exclude source 7.2.12-x88-sm1/ 125:/lib/modules/7.2.12-x88-sm1/
ssh 125 'depmod -a 7.2.12-x88-sm1'

# 3. config/System.map 也要同步，否则 /boot/config-$(uname -r) 还显示 =m
scp .config 125:/boot/config-7.2.12-x88-sm1
scp System.map 125:/boot/System.map-7.2.12-x88-sm1
```

先做 `make ... INSTALL_MOD_PATH=/x96-build/mod125 INSTALL_MOD_STRIP=1 DEPMOD=true modules_install`
落到暂存目录（112M），不要直接往盒子上装——rsync 的 `--delete` 才会清掉内建后
不再存在的 `.ko`。

### 19.5 验收（2026-12-06 12:02 实测）

- `uname -r` = `7.2.12-x88-sm1`，`systemctl --failed` 空。
- `/boot/config-$(uname -r)`：三项全 `=y`。
- `modinfo meson_vdec` → `filename: (builtin)`；`lsmod | grep meson` 只剩
  `meson_ir`、`rtc_meson_vrtc`。
- `/sys/bus/platform/drivers/meson-vdec/` 下已绑 `ff620000.video-decoder`。
- CMA `CmaTotal 786432 kB` / `CmaFree 705440 kB`（§18 的 768M 未回退）。
- 分辨率 `modes` 首项 `2560x1440`（EDID 固件生效）。
- 4K HEVC 10bit HDR（Sicario 3840x1600）40s：`decode=23.94`、`e2e=23.82`、
  `xrun=0`、`fbc prealloc: 16 x 12032 KiB = 188 MiB`（**这行现在由内核直接打**）、
  零 `alloc failed`、零 `Aborted`。

### 19.6 坑：别在源码树里留旧 `.ko`

`/x96-build/125-kernel/drivers/staging/media/meson/vdec/meson-vdec.ko` 是早期
`make M=` 的遗留物，`out125` 里也有一份（时间戳停在旧构建）。内建后 `modules.order`
里已无该条目，`modules_install` 不会装它——但手工 `scp` 时容易误传。判据：
`grep -c meson/vdec /x96-build/out125/modules.order` 应为 `0`。

### 19.7 局部破损/花屏根因：上屏流水与 scanout 环深不配套（2026-12-06 13:00）

用户报「画面破损、局部」，现场是 `硅谷S02E10.mkv`（1080p 8bit HEVC），
`grep -c "ERR|error|corrupt"` 为 0、`allocate` 无失败、`qmax 0.04`、
`out_nfree 8/8` —— **解码/CMA 这边是干净的**，问题不在内核算。

A/B 一次就分出来了（同一片、同一秒）：

| 跑法 | 结果 |
|---|---|
| `GLPIPE=0`（逐帧 `glFinish`） | 连拍 4 张，张张干净 |
| 默认（流水开） | 随机出现**局部横条/方块**，位置不固定 |

根因在 §17.2 那条流水：它把上屏滞后一帧（本帧画、交上一帧），而 scanout
环深当时写死 `sb_init(3)`。环形里同时需要「正在画 / 待交 / 屏幕在扫 /
上上块」四块，只有 3 块时**正在画的那块常常就是刚提交、还在被扫描器读的那块**
—— GPU 边写、DPU 边扫，出局部撕裂。125 走 GL fence 流水才引出来；
123 有 `EGL_ANDROID_native_fence_sync`，`g.pipe` 恒 0，压根不走这条路，
所以「123 一直好」不是巧合。

修法（`hevcdec/glout.c`）：

```c
struct sbuf sb[4];              /* 环从 3 扩到 4 */
sb_init(g.pipe ? 4 : 3);        /* 环深跟流水配套：流水 4，否则仍 3 */
```

`sb_init` 原来在 fence 探测之前调用（那时还不知道 `g.pipe`），必须挪到
`g.pipe` 算完之后。分配不足时 `sb_init` 自己会退到 2 块/gbm，不会硬撑。

验收（新二进制 `161b2b76`，`GLOUT: scanout 4 x 1920x1080`、`环深 4`）：

- 1080p 连拍 6 张：零局部破损；`submit=616 shown=616 drop=0`、`decode=23.28`。
- 4K HEVC 10bit（Sicario 3840x1600）：`scanout 4 x 2560x1440` 仍分得到 4 块，
  `submit=529 shown=529 drop=0`、`decode=23.15`、抓图干净。
- 123 不受影响：那边 `g.pipe=0`，仍走 `sb_init(3)` + 逐帧 `glFinish`。

## 20 USB 音频：冷启动哑、mixer 掉电丢音量（2026-12-06 14:0x 定案）

用户报的是「插入小尾巴有一声电流音，然后没有声音」，而**同一个尾巴插 123
就是好的**。这两件事其实是两个独立故障，都跟内核算不着关系，全是用户态：

### 20.1 故障 A：`asound.state` 把音量覆写回 -20 dB

`/var/lib/alsa/asound.state` 里 LC2100 存的是 `43/63 = -20dB`。udev 的
`90-alsa-restore.rules` 跑得比「把 mixer 拉满」的规则晚时，`alsactl restore`
会把刚拉满的 100% 又写回 43/63 —— 于是「枚举时有声、1 秒后没声」。

两条对策（都在 `desktop/deploy/`）：

- 规则改名 `70-usb-audio-unmute.rules` → **`95-usb-audio-unmute.rules`**，
  排在 alsa-restore 之后（这是**文件名即顺序**的 udev 约定，不是内容）。
- `audio-unmute.sh` 连设两轮，中间 `sleep 1.2`，把晚到的 restore 再覆盖掉。
  按控件类型开（BOOLEAN→on，INTEGER→100%），`capture/mic/boost` 不碰。

### 20.2 故障 B：冷启动没复位过，DAC 内部初始化不干净

12:35 冷启动哑、14:00 热插响，两次都在 **USB 地址 1-2.1、同一个 hub 口**——
所以「插 hub 还是插根口」不是判据，「枚举后有没有复位过」才是。冷启动时
LC2100 跟 GL850G hub 一起上电，Linux 侧指标全绿（`stream0 Running 44100Hz`、
`amixer PCM 63/63`、实测电平 `-3.3 dBFS`），但模拟输出级就是不响；手拔插
一次（= 总线复位、DAC 重新 init）立刻有声，并且之后一直有声。

`desktop/deploy/usb-audio-reset.sh` + `usb-audio-reset.service` 把「拔插」做成
开机 oneshot：

- 声卡 → usb device 的路径：`/sys/class/sound/cardN/device` 是 **usb interface**
  （`.../1-2.1/1-2.1:1.0`），`dirname` 一次才是能复位的 device。
- **2026-12-06 更正：`authorized` 0→1 拔不了电。** 它只做端口 reset + 重新枚举，
  VBUS 一秒都没断，DAC 模拟输出级不会重新 init——这条链路**从来没起过作用**，
  「等价手拔」是错的。真断电只有 hub 端口的 `disable`：
  `/sys/bus/usb/devices/<hub>:1.0/<hub>-port<n>/disable`，写 1 =
  `SetPortFeature(PORT_DISABLE)`，端口断电、设备从总线整个消失（`state=not attached`），
  写 0 重新上电枚举。**只断那一个端口**，hub 上键盘/遥控不受影响（比 unbind 整个
  xhci 稳）。125 的 GL850G 支持该节点，实测可逆；没有它才退回 `authorized`。
  `hubport_of_usbdev()` 的推导：`/sys/class/sound/cardN/device` 的 devpath 末段
  点后数字是端口号，上级 hub 的 interface 目录里才有 `<hub>-port<n>`。
- 重新枚举后 `sleep 2` 再跑一遍 `audio-unmute.sh`（复位会把 mixer 打回出厂值）。
- `Type=oneshot` + `RemainAfterExit=yes`、`After=sound.target`；**不挂 udev**——
  播放中插拔不该被它打断。

### 20.3 部署口径（`tools/deploy-opt.sh` 已收编）

三处，少一处就是「文件推上去了但永远不跑」：

| 位置 | 内容 |
|---|---|
| `MANIFEST` | `usb-audio-reset.sh → /opt/player/755`、`usb-audio-reset.service → /etc/systemd/system/644`、规则行同步改成 `95-` |
| `ensure_units` 名单 | `for u in desktop vmoused keybd wx-detect display-adapt usb-audio-reset` |
| `deploy()` 末尾清理 | 老盒子上的 `/etc/udev/rules.d/70-usb-audio-unmute.rules` 直接删——改名推不到，留着就是两条规则抢同一张卡（`--check` 与 `--bootstrap` 不碰） |
| `ensure_units` 跳过逻辑 | 盒上缺 `/opt/player/usb-audio-reset.sh` 就摘掉（否则 203/EXEC）；**start 循环里也跳过它**——oneshot 会在播放中把声卡复位，等于断音；只 `enable`，靠下次开机生效 |

验收（重启后一次看全）：

```sh
ssh 125 'systemctl status usb-audio-reset --no-pager | head -6'
#   预期 Active: active (exited)、日志有「复位 card0（1-2.1 1130:1620）」
ssh 125 'journalctl -t usb-audio-reset -b --no-pager | tail -5'
ssh 125 'amixer -c 0 contents | grep -c "values=on\|: values=100%"'
```

镜像里有 `aplay` 想立刻确认，`ssh 125 aplay -D plughw:0,0 /usr/share/sounds/alsa/Front_Center.wav`
——有声音就说明复位链路成了，不用等下一次冷启动。

### 20.4 这条别踩：`pkill -f` 会连 ssh 会话一起杀

调试音频时 `pkill -f mpv` 之类会命中承载命令的 ssh 自己（exit 255）。
用显式 PID 或 `pkill -x`（comm 15 字节截断，`v4l2hevc-aarch6`）。

## 21 vim 报「python3 找不到」+ 阿里云镜像整站 403（2026-12-06 14:55）

用户报「vim 打开报错 python3 找不到」。盒上装的是 Debian 默认的
`vim` → `vim.basic`，`vim --version` 是 **`-python3 -lua`**，而 `.vimrc` 里
UltiSnips 要 `+python3`，一开文件就满屏红字（123 早就换成 `vim.nox` 了，
`/etc/alternatives/vim -> /usr/bin/vim.nox` 才是对的状态）。

修法（125 已做）：

```
apt-get install -y --no-install-recommends vim-nox   # 同源码的 +python3 +lua 版
update-alternatives --set vim /usr/bin/vim.nox
vim --version | tr ' ' '\n' | grep -E '^[+-](python3|lua)'   # 期望 +python3 +lua
```

坑：**125 上 `mirrors.aliyun.com` 整站 403**（`/debian`、`/armbian`、
`/debian-security` 全 403，不是某个包被清），`apt-get install` 会一排
`Failed to fetch ... 403 Forbidden`。已把
`/etc/apt/sources.list.d/{debian,armbian}.sources` 的 URI 改成
`https://mirrors.tuna.tsinghua.edu.cn/...`（Release 200，`apt-get update` 通）。
`tools/deploy-opt.sh` 的 `ensure_vim()` 也从「只报不装」改成**缺就装**：
先试现有源，失败再用一条 `/tmp` 里的 tuna 临时源（`-o Dir::Etc::sourcelist=`
+ `-o Dir::State::lists=/tmp/...`，不动 `/etc/apt`），然后指 alternatives，
最后复核 `+python3`，没成算 FAILED。

验收：`vim -c qa! ~/.vimrc` 干净启动无报错，`has('python3')=1`。

## 22 桌面「点开什么都显示 lite」= VT1 的常驻 lite 在 master 空档抢画面（2026-12-06 15:42）

用户报「桌面应用 lite 打不开，点了就退」，查下来不是「退」，是**方向反了**：
lite 早就在 VT1 上常驻（`lite.sh` 的 `openvt -c 1 … fbterm … sh -c lite`），
桌面这边的 `keep_kbd = true` 让它「返回 = 挂后台继续跑」。于是：

- 桌面每次起 app 都 `screen:suspend()` 放掉 DRM master（BGRA 帧不能和 fbcon 叠）；
- 空档里没人重画主 plane，**显存里剩的最后一块画面就是 fbterm 的字**；
- 用户看到的就是「点视频显示 lite、回桌面还是 lite」，误以为 lite「点开即退」。

`fbcon.hold()`（先解绑 fbcon 再放手）只挡得住内核 fbcon，挡不住**用户态直接
mmap `/dev/fb0` 自己画的 fbterm**，所以以前那套「防闪命令行」对它无效。

修法（`7fc6d37`）：`util/fbcon` 加 `term_pause()` / `term_wake()`：

```
term_pause: pgrep -f 'fbterm -n .*[l]ite/tools/lite' → 顺着 pgrep -P 收子进程
            → kill -STOP            （冻住，不再画）
term_wake : kill -CONT + kill -WINCH（解冻并要求整屏重绘，否则是一屏冻住的旧字）
            + 重新 hold/grab 一次保险
```

挂点四处：

| 位置 | 动作 |
|---|---|
| `main.lua` 起桌面 | `term_pause()` + `wall()` |
| `launcher.run` 非 term app 起前 | `term_pause()` + `wall(true)` |
| `launcher.run` term app（`keep_kbd`）起前 | `term_wake()` |
| `launcher.run` app 退回桌面后（`detached`） | `term_pause()` |
| `lite.sh` 切 chvt 前 | `pkill -CONT -f 'fbterm -n .*[l]ite/tools/lite'` 兜一次 |

**动手指南：匹配串千万别写宽。** `pgrep -f 'lua/main.lua'` 会把常驻的
`lite-serve` 一起冻掉 —— 整机自动化口立刻哑，遥控器全废。所以只认
`fbterm -n … lite/tools/lite` 这一条（`[l]` 是为了别让 shell 自己那条命令行
被 `pkill -f` 匹配上，盒子上的老坑）。

验收（125 实测）：点视频 → 1080p 原样起播、无 lite 残影；点 lite → TUI 正常
上屏（不是冻结帧）；两处按 BACK 回桌面都干净；`lite-serve` 全程在线。

## 23 备份唯一权威位置 = NAS `x88Prox3/`（2026-12-08 16:29 归档，本机产物已删空）

**结论先说：本机已经没有任何内核产物了。** `/x96-build`（源码树 `125-kernel` + `out125` + `mod125`）
2026-12-08 16:26 整个删除；`~/x88Prox3`（160M 那套）16:29 搬到 NAS 后清空，现在只剩 5 个空目录、
**0 个文件**。所以本文档里凡是 `/x96-build/...`、`~/x88Prox3/Image` 这类路径，都是**历史描述**，
要东西只去下面这一个地方取。

### 23.1 地址与凭据

| 项 | 值 |
|---|---|
| 目录 | **`dav://192.168.1.53:5005/sata11-18072858035/x88Prox3`**<br>（curl 用 `http://192.168.1.53:5005/sata11-18072858035/x88Prox3`，同一路径） |
| 凭据 | 本机 `~/.env` 的 `WEBDAV_USER` / `WEBDAV_PASS`、`WEBDAV_URL`（盒上同款在 `/root/.env`，§20） |
| 归档时间 | 2026-12-08 16:29:17（服务器 `getlastmodified`） |
| 总量 | 约 **1.47 GB**（其中出厂救援镜像 1.16 GB，其余 313 MB） |

### 23.2 清单（`Depth:1` 实列，2026-12-08 16:31）

| 文件 | 大小 (B) | md5 / 保护 | 说明 |
|---|---|---|---|
| `Image` | 40,606,208 | `75ef4b208ebdc693445df69989b1676f` | 现役内核，= 盒上 `/boot/zImage`（§9.4） |
| `System.map-7.2.12-x88-sm1` | 7,879,886 | `e68480f632ccea563a89f76742b204ff` | 配 Image |
| `config-7.2.12-x88-sm1` | 248,640 | `8c806df44c59f93d0d9b97512518dbac` | 与仓库 `configs/config-7.2.12-x88-sm1-X88-Pro-X3-20261208` 同 |
| `MD5SUMS` | 156 | — | 上面三行的清单 |
| `linux-7.2.12-x88-sm1-src.tar.zst` | 110,265,731 | `bfca9d8bc74160701b296765df5839d6` | 源码树快照，见 23.4 |
| `SRC-MD5SUMS` | 67 | — | 源码包的清单 |
| `install.sh` | 43,085 | **清单外，无 md5** | §12.7 那个装机脚本 |
| `MODULES-MD5SUMS` | 286,051 | — | **2632 行**，模块清单，同时是取文件的完整列表 |
| `mod125/` | 109,222,547 | 逐条见 `MODULES-MD5SUMS` | **2635 个文件**（2632 `.ko` + `modules.order` / `modules.builtin` / `modules.builtin.modinfo`） |
| `usbrescue/` | 1,160 | **清单外，无 md5** | `aml_autoscript` 580 B + `boot.scr` 580 B，救砖盘引导脚本（§4.3） |
| `Armbian_s905x3-x88-pro-x3_6.18.66.img.gz` | 1,215,875,952 | **清单外，无 md5** | 出厂救援镜像，12-06 07:20，做 U 盘救援盘用（§4.2） |

### 23.3 归档完整性校验（2026-12-08 16:31 实测，全过）

```
md5sum -c  ← Image / System.map / config / src.tar.zst     4/4 成功
zstd -t    ← src.tar.zst                                   OK（解出 699,750,400 B，50651 条目）
随机 60 个 .ko 按清单 GET 重算 md5                            60/60 一致（下载 2.3 MB）
按清单逐条取目录 + md5sum -c（取前 15 条实测）                  15/15 通过
出厂镜像 head/tail 各 1 MB 取样 + 头字节                       1f 8b 08 08（gzip 魔数正常）
```

**三个坑（下次别重踩）：**

1. **服务器禁 `Depth: infinity`**，`PROPFIND` 直接 `403`。列深目录只能逐层 `Depth: 1` 递归。
2. **`PROPFIND` 会少报条目。** 递归列 `kernel/net/netfilter/` 只回来 160 个 `.ko`，清单是 164 个；
   少报的 `xt_dscp` / `xt_hl` / `xt_rateest` / `xt_tcpmss` 我直接 `GET` 全在、md5 全对。
   → **判完整性只认 md5 清单 + 直接 GET，不认列目录计数**（列目录的差 1~4 条是假警）。
3. **清单外还有三个大件没保护**：`install.sh`、`usbrescue/`、1.16 GB 的出厂镜像。
   它们没有 md5 记录，将来要是坏了没法凭清单发现，改动前先自己补一条 `sha256sum`。

### 23.4 源码包长什么样（决定了怎么解）

```
顶层只有一个目录：linux-7.2.12-x88-sm1/
条目 50651；VERSION/PATCHLEVEL/SUBLEVEL = 7 / 2 / 12，EXTRAVERSION 空
树内没有 .config（出树构建，构建配置只在 out125/.config，已随之删除）
arch/arm64/configs/ 里只有通用三件：defconfig / hardening.config / virt.config
  ⚠️ §9.4 曾写「源码树里没有 arch/arm64/configs/」，实查是错的，已改
drivers/staging/media/meson/vdec/ 有 30 个条目（vdec 内建前的树内原版，§19）
```

解包与重编（路径换成新的 `~/b125`，旧的 `/x96-build/*` 不再存在）：

```sh
set -a; . ~/.env; set +a
B="$WEBDAV_URL/sata11-18072858035/x88Prox3"
mkdir -p ~/b125/out125 && cd ~/b125
curl -s -u "$WEBDAV_USER:$WEBDAV_PASS" -O "$B/linux-7.2.12-x88-sm1-src.tar.zst"
echo "bfca9d8bc74160701b296765df5839d6  linux-7.2.12-x88-sm1-src.tar.zst" | md5sum -c
tar --zstd -xf linux-7.2.12-x88-sm1-src.tar.zst          # → ./linux-7.2.12-x88-sm1/
cp ~/kernel/configs/config-7.2.12-x88-sm1-X88-Pro-X3-20261208 out125/.config
cd linux-7.2.12-x88-sm1
make O=../out125 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig
make O=../out125 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j6 Image modules
```

### 23.5 只装内核、不重编：从 NAS 一键取回整套

```sh
set -a; . ~/.env; set +a
B="$WEBDAV_URL/sata11-18072858035/x88Prox3"
mkdir -p ~/x88Prox3 && cd ~/x88Prox3
for f in Image config-7.2.12-x88-sm1 System.map-7.2.12-x88-sm1 install.sh MD5SUMS MODULES-MD5SUMS; do
  curl -s -u "$WEBDAV_USER:$WEBDAV_PASS" -O "$B/$f"
done
# 模块没有 tar 包 → 按清单逐条取（清单就是完整文件列表，坑 2）
awk '{print $2}' MODULES-MD5SUMS | while read -r p; do
  mkdir -p "$(dirname "$p")"
  curl -s -u "$WEBDAV_USER:$WEBDAV_PASS" "$B/$p" -o "$p"
done
for m in modules.order modules.builtin modules.builtin.modinfo; do   # 3 个元数据，清单里没有
  curl -s -u "$WEBDAV_USER:$WEBDAV_PASS" -o "mod125/lib/modules/7.2.12-x88-sm1/$m" \
    "$B/mod125/lib/modules/7.2.12-x88-sm1/$m"
done
md5sum -c MD5SUMS && md5sum -c MODULES-MD5SUMS        # 先自证，再碰盒子
chmod +x install.sh
./install.sh -H root@192.168.1.125 --dry-run          # 见 §12.7
```

### 23.6 老路径对照（看到这些就当历史，别再去找）

| 老路径 | 状态 | 现在在哪 |
|---|---|---|
| `/x96-build/125-kernel`（源码树） | 2026-12-08 16:26 删除 | NAS `linux-7.2.12-x88-sm1-src.tar.zst` |
| `/x96-build/out125`（`O=` 构建目录 + `.config`） | 同上删除 | 需按 23.4 重建（config 从仓库 `configs/` 拷） |
| `/x96-build/mod125`（模块暂存，112M） | 同上删除 | NAS `mod125/` |
| `/x96-build/build125-c.log`（0 报错编译日志） | 同上删除 | 无副本，结论保留在 §9.4 |
| `~/x88Prox3/{Image,System.map,config,MD5SUMS,MODULES-MD5SUMS,install.sh,mod125}` | 16:29 搬到 NAS 后清空，只剩空 `mod125/` 骨架（0 文件） | NAS `x88Prox3/`（23.1） |

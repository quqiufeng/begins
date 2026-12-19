# Painet P5（H618）· 128 盒子刷 Armbian 到 eMMC 全过程

> 2026-12-19 实录。机器：局域网新盒子 **128**（板子 **Painet P5**，芯片全志 **H618** / `sun50iw9p1` / 4GB / eMMC 116.6G），
> MAC `20:24:0b:14:4c:e3`，序列号 `ZXC12511040210`。出厂是伪装 Pixel 3 的 Android 12（`ro.boot.flash.locked=1`、
> `veritymode=enforcing`、slot `_a`）。目标：**扔掉 Android，把 Armbian 装进 eMMC，不依赖 SD 卡启动**。
> 结果：`/dev/mmcblk2p2` 114G 根、内核 `6.18.59-ophub`、IP `192.168.1.129`、ssh `root/1234`。

## 0 一句话流程

```
Android 备份（adb dd 逐分区）
  → 拿 ophub Allwinner 镜像 backup.img 写 SD 卡（dd 到卡头，SPL 在 0x2000）
  → 换 dtb 修黑屏（x98h-100mb → painet-p5）+ 去掉强制 video=
  → SD 卡启动出 ssh（192.168.1.129）
  → 盒上跑 armbian-install 选「装到 eMMC」
  → 关机、拔 SD、上电 → / 挂到 mmcblk2p2，完成
```

## 1 先摸清机器（别照抄 123 的 dtb）

### 1.1 板子型号（问「这是什么型号」时的答案）

| 概念 | 值 | 说明 |
|---|---|---|
| **板子 / 盒子型号** | **Painet P5** | ophub 里 `MODEL_NAME='Painet P5'`、`BOARD='painet-p5'`、`MODEL_ID='w204'` |
| 芯片 SoC 型号 | **Allwinner H618** | `SOC='h618'`、`FAMILY='sun50i-h616'`、`ro.soc.model=H618`（与 123 的 X98H 同芯片） |
| dts compatible | `painet,p5` / `allwinner,sun50i-h618` | `cat /proc/device-tree/compatible` → `painet,p5 allwinner,sun50i-h618` |
| 对应的 dtb | `sun50i-h618-painet-p5.dtb` | `/etc/ophub-release`: `FDTFILE='sun50i-h618-painet-p5.dtb'` |
| 本机别名 / IP | 128 → 现 `192.168.1.129`（`ssh 129`） | hostname `armbian`，root 密码 `1234` |

> **H618 是芯片，Painet P5 是板子。** H618 有一大堆板子（x98h / longanpi-3h / orangepi-zero3 /
> transpeed-8k618-t / painet-p3 / painet-p5…），网卡 PHY、PMIC、WiFi 引脚各不同，所以**换板必须换 dtb**，
> 不能因为「都是 H618」就抄 123 的 `sun50i-h618-x98h-100mb.dtb`（123 那块是 rmii 百兆，这里会黑屏）。
> `sun50i-h618-painet-p3.dtb` 在本机 `/boot/dtb/allwinner/` 也在，但 129 是 p5。

### 1.2 硬件档案（2026-12-19 实测，`ssh 129` 上取的）

| 项 | 值 | 怎么拿的 |
|---|---|---|
| 板子型号 | `Painet P5`（`compatible = "painet,p5","allwinner,sun50i-h618"`） | `cat /proc/device-tree/model` / `compatible` |
| SoC | 全志 H618（`apollo` / `sun50iw9p1`），4×Cortex-A53 | `nproc`=4、`ro.soc.model` |
| 内存 | 4GB（MemTotal 4003316 kB，`free` 3.8Gi） | `free -h` |
| 序列号 / MAC | `ZXC12511040210` / `20:24:0b:14:4c:e3`（eth0 现跑出来是 `02:00:82:24:0a:2e`，Armbian 覆盖了 MAC） | `getprop`、`cat /sys/class/net/eth0/address` |
| eMMC | `mmcblk2` 117GiB / 116.6G，HS200，型号串 `C09F00`（`/sys/block/mmcblk2/device/name`） | `dmesg \| grep mmc2` |
| 存储分区 | p1 511M vfat `BOOT_EMMC`、p2 116.1G ext4 `ROOTFS_EMMC`（`/` 挂这里） | `lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT` |
| 网卡 | `eth@5020000` **RGMII + RTL8211F**（`phy_id=0x001cc916`，PHY@1，mdio 挂在 eth 下） | vendor_boot 的 dts、`/sys/bus/mdio_bus/devices/*/phy_id` |
| 电源 PMIC | **AXP313a**（i2c `0-0036`，驱动 `axp20x-i2c`，不是 rsb） | `dmesg \| grep axp20x`、`/sys/bus/i2c/devices/0-0036/name` |
| GPU | Mali-G31（`panfrost`，`/dev/dri/renderD128`） | `ls /sys/class/drm` |
| 硬解 | `cedrus` 视频引擎（`/dev/video0`） | `ls /dev/video*` |
| 显示 | HDMI（`card0-HDMI-A-1`），dwc-hdmi v2.12a，出 `card0` 声卡 | `ls /sys/class/drm`、`/proc/asound/cards` |
| 音频 | 只有 HDMI 一路（`cat /proc/asound/cards` → `0 [HDMI]`），无模拟/耳机 | |
| 蓝牙 | Broadcom `bcm43438-bt`（hci_uart，`btrtl/btqca/btbcm`） | 6.18 上 `hci0` |
| WiFi | **没有**：`mmc1`(SDIO) 的 `wifi@1` 在 dts 里 `status = "disabled"`，phy 也没跟 | dts / `ls /sys/class/net` |
| 红外 | `sunxi-cir`（IR 接收） | dts |
| CEC | `dw_hdmi_cec` → `/dev/cec0` | `ls /dev/cec*` |
| USB | ehci/ohci + `phy-sun4i-usb`（OTG 口 = FEL 入口，`1f3a:efe8`） | 见 §5 |
| 启动 | eMMC 单槽；`/boot`=`mmcblk2p1`，`armbianEnv.txt` 里 `fdtfile=allwinner/sun50i-h618-painet-p5.dtb` | `findmnt`、`cat /boot/armbianEnv.txt` |
| 现役内核 | `6.18.59-ophub`（`#1 SMP PREEMPT_DYNAMIC Sun Nov 1 23:07:44 UTC 2026`） | `uname -r`/`uname -v` |
| adb（Android 时代） | `adb connect 192.168.1.128:58778`，端口会变 | `avahi-browse -r _adb._tcp` 找 `adb-ZXC12511040210` |

> `adb shell 'su -c id'` 报 `invalid uid/gid '-c'`，直接 `adb root` 即可。

> **内核 dts 缺口（2026-12-19 已知）**：`~/kernel/src/linux-7.2.12` 树里原本**没有**
> `sun50i-h618-painet-p5.dts`（只有 x98h/longanpi/orangepi/transpeed/yuzukihd）。已从 129 现役 dtb 反编译出
> 2198 行 dts 补进 `arch/arm64/boot/dts/allwinner/sun50i-h618-painet-p5.dts` 并加进该目录 Makefile
> （`dtc` 单独校验通过）。**给 129 换自编内核必须一起编这个 dtb**，否则只能拿 6.18 的 dtb 顶着。

### 1.3 dtb 是干什么的（这次为什么卡在这）

- 内核 `Image` 是**通用**的，驱动靠 `compatible` 字符串匹配，不认识任何一块具体板子。
- **板级差异全写在设备树里**：网卡是 RGMII 还是 RMII、PHY 挂在 mdio 的哪个地址、PMIC 型号
  （这里 AXP313a）、eMMC 在 mmc2、哪个口是 HDMI、WiFi 在 mmc1 且 `status = "disabled"`、
  IR/LED 的 GPIO……源文件是 `.dts`（文本），编译成 `.dtb`（二进制）。
- 启动时 u-boot 把 dtb 读进内存并把地址传给内核，内核解析后按节点去 probe 驱动。
  `/boot/armbianEnv.txt` 的 `fdtfile=allwinner/sun50i-h618-painet-p5.dtb` 就是「加载哪一份」的开关，
  dtb 文件在 `/boot/dtb/allwinner/`（镜像自带几十张板子）。
- 所以同一颗 H618 有很多板子（x98h / longanpi-3h / orangepi-zero3 / painet-p3 / painet-p5），
  **驱动是同一套，差别只在 dtb**。
- 这次踩的两个直接后果：
  1. **黑屏**：镜像默认 `sun50i-h618-x98h-100mb.dtb`（`ethernet@5030000` rmii 百兆），而 129 是
     `eth@5020000` rgmii + RTL8211F → dtb 不对，网卡/显示都不工作；换成 painet-p5 的 dtb 立刻正常（§4）。
  2. **自编内核要自带这份 dtb**：`linux-7.2.12` 树里原本没有 `sun50i-h618-painet-p5.dts`，已补进
     `arch/arm64/boot/dts/allwinner/` + Makefile（见上面「内核 dts 缺口」）；否则新内核没有这张板子的 dtb。

## 2 备份原厂 Android（回滚的唯一保险）

脚本 `/tmp/bk128.sh`，产物 `~/backup-128/`（5.6G，**现已移到 NAS WebDAV `sata11-18072858035/backup-128`（`dav://192.168.1.53:5005/sata11-18072858035/backup-128`）**）：

```sh
A="adb -s 192.168.1.128:58778"
D=/home/quqiufeng/backup-128
mkdir -p "$D/parts" "$D/meta"
$A shell 'getprop' > "$D/meta/getprop.txt"
$A shell 'cat /proc/cmdline; cat /proc/partitions; ls -l /dev/block/by-name/' > "$D/meta/procinfo.txt"
for p in bootloader_a bootloader_b env_a env_b misc frp metadata private Reserve0 \
         vcache media_data dtbo_a dtbo_b vbmeta_a vbmeta_b vbmeta_system_a vbmeta_system_b \
         vbmeta_vendor_a vbmeta_vendor_b boot_a boot_b vendor_boot_a vendor_boot_b; do
  $A exec-out "dd if=/dev/block/by-name/$p bs=1M 2>/dev/null" > "$D/parts/$p.img"
done
$A exec-out "dd if=/dev/block/by-name/super bs=1M 2>/dev/null" > "$D/parts/super.img"
echo ALLDONE
```

- 24 个分区，`super.img` 3072M、`vcache.img` 2304M 是主体；日志出现 `ALLDONE` 才算完。
- 校验：`boot_a.img` 头 `ANDROID!`，`vendor_boot_a.img` 头 `VNDRBOOT`。
- 逐分区写回命令在 `backup-128/README.md`；写回用 `adb push` + `dd if=… of=/dev/block/by-name/<p>`（Android 下）。

## 3 拿镜像 + 写 SD 卡

镜像来自 NAS WebDAV：`http://192.168.1.53:5005/sata11-18072858035/X98H/backup.gz`（凭据在 `~/.env`，
`set -a; . ~/.env; set +a` 后用 `curl -u $WEBDAV_USER:$WEBDAV_PASS -o …`）。

```sh
sha256sum backup.gz          # 与 NAS 侧一致：2b6d33d3…0269b8
gzip -dc backup.gz > backup.img      # 3699376128 B
sudo wipefs -a /dev/sdb
sudo dd if=backup.img of=/dev/sdb bs=4M conv=fsync      # 约 279s
# 校验 SPL：卡偏移 0x2000 应为 16 00 00 ea 65 47 4f 4e (eGON.BT0)
sudo dd if=/dev/sdb bs=1 skip=8192 count=8 2>/dev/null | od -An -tx1
sudo parted -s /dev/sdb resizepart 2 100% ; sudo e2fsck -f /dev/sdb2 ; sudo resize2fs /dev/sdb2
```

- 卡上原本 p2 只有 6G（p1 511M FAT `BOOT`，p2 起于 1081344 扇区），扩到 14G 才有空间装 rootfs。
- 镜像内 `u-boot-sunxi-with-spl.bin` 790521B、`U-Boot SPL 2025.01-armbian`。
- 想离线看分区：`sudo losetup -fP --show backup.img`；只挂某一个分区用
  `sudo losetup -o $((1081344*512)) --sizelimit $((6144000*512)) -fP --show backup.img`（整盘 loop 会被自动扫到重叠分区）。

## 4 修黑屏：dtb 换 + 去强制 video=

**症状**：SD 卡启动黑屏，无 HDMI，机器不上网。

**根因**：镜像 `/boot/armbianEnv.txt` 里 `fdtfile=allwinner/sun50i-h618-x98h-100mb.dtb` —— 那是百兆板
（`ethernet@5030000` rmii、无 ac200），而 128 是 `ethernet@5020000` rgmii + RTL8211F。加上 `extraargs`
里强制 `video=HDMI-A-1:1920x1080@60e`，painet 这类 dts 一上电就卡。

**修法**（挂卡第一分区改 `armbianEnv.txt`）：

```
fdtfile=allwinner/sun50i-h618-painet-p5.dtb     # rgmii, phy@1，与 128 实际网卡一致
extraargs=rw rootwait plymouth.enable=0          # 删掉 video=
```

镜像内 13 个 `sun50i-h618-*.dtb` 对照：`painet-p5` / `longanpi-3h` / `ai-douhe` / `bt-1000m` 是 rgmii
（`ethernet@5020000`）；`x98h-100mb` / `x98h` / `bt-100m` / `vontar-h618` 是 rmii 百兆（123 的板子就是这族）。

修完冷启动，机器拿到 `192.168.1.129`，ssh 登录（`root/1234`）：

```sh
sshpass -p 1234 ssh -o UserKnownHostsFile=/tmp/kh129 -o StrictHostKeyChecking=no root@192.168.1.129
```

- 主机密钥冲突先 `ssh-keygen -f /tmp/kh129 -R 192.168.1.129`。
- 验证：`uname -r` = `6.18.59-ophub`、`cat /proc/device-tree/model`、`free -m` 约 3911MB、
  `dmesg | grep dwmac` 应见 `5020000.ethernet eth0: Link is Up - 1Gbps/Full`。

## 5 插曲：FEL 验证 SPL（不在流程里，排障用）

曾怀疑「黑屏 = 镜像/SD 卡没写对」，用 FEL 把 SD 里的 SPL 拉回来单独验：

```sh
adb reboot efex              # Android 起来后进 FEL；lsusb 见 1f3a:efe8 Allwinner H616
sunxi-fel -l                 # 芯片 id 0103d950
sunxi-fel spl /tmp/spl-x98h.bin          # 即 backup.img 偏移 0x2000 len 0xa000
sunxi-fel read 0x41000000 0x100 /tmp/out.bin ; sunxi-fel write 0x41000000 /tmp/out.bin
sunxi-fel wdreset            # 没有 reset 子命令，用 wdreset 退出
```

结论：SPL 读写一致、正常 → **黑屏不是 DRAM/SPL 问题**，后来定位到是 dtb。

## 6 把 Armbian 装进 eMMC（armbian-install）

SD 卡启动后，eMMC 是 `/dev/mmcblk2`（116.6G），SD 是 `/dev/mmcblk0`。盒上有 ophub 的
`/usr/sbin/armbian-install`（函数 `check_depends/init_var/set_rootfs_type/create_partition/copy_bootfs/copy_rootfs`，
`ophub_release_file=/etc/ophub-release`，`tmp_path=/ddbr`）。

流程：选「安装到 eMMC / 内部存储」→ 文件系统 ext4 → 等它格式化 `mmcblk2p1`+`mmcblk2p2` 并拷 boot/rootfs。

**注意（踩过的坑）**：安装器日志在 tmpfs（重启就没），中途看着像停在 `Formatting ROOTFS` 是假的——
拷贝其实还在后台跑，**别看日志就断电**。判断装完用：

```sh
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT
# mmcblk2p1 511M vfat  BOOT_EMMC
# mmcblk2p2 116.1G ext4 ROOTFS_EMMC
mount /dev/mmcblk2p2 /mnt/e2 && du -sh /mnt/e2 && find /mnt/e2 -xdev | wc -l   # 1.9G / 59359 个文件（SD 上 59376）
mount /dev/mmcblk2p1 /mnt/e1 && ls /mnt/e1 | wc -l                              # 28 个
cat /mnt/e1/armbianEnv.txt                                                      # rootdev=UUID=3c9dcdab-…  == blkid mmcblk2p2
dd if=/dev/mmcblk2 bs=1 skip=8192 count=4 2>/dev/null | od -An -tx1             # 16 00 00 ea = eGON.BT0
```

`mmcblk2` 前 4M 里 `strings` 应见 `U-Boot SPL 2025.01-armbian` 和 `U-Boot 2025.01 … Allwinner Technology`
（`mmcblk2boot0/1` 的 `force_ro=1`、内容全 0 属正常，SPL 写在 user 区偏移 0x2000）。

## 7 拔卡切到 eMMC

全志 BROM **SD 优先于 eMMC**：只要卡在槽里，无论重启多少次都从 SD 起。所以必须先：

```sh
# 盒上（SD 系统里）关机
sync; systemctl poweroff        # ssh 里跑完等 ping 不通即可
```

然后**断电、拔 SD 卡、上电**。验收入口：

```sh
sshpass -p 1234 ssh root@192.168.1.129 'findmnt -no SOURCE /; uname -r; lsblk -dno NAME,SIZE'
# /dev/mmcblk2p2   6.18.59-ophub   mmcblk2 116.6G（且没有 mmcblk0）
```

实测首启后：根 114G、`/boot` 在 `mmcblk2p1`、`eth0` 直接拿 `192.168.1.129`（DHCP，IP 没变）、自动扩了根分区。
没拔卡时会看到 `/` 仍是 `mmcblk0p2` + `mmcblk0 14.6G` 还在 `lsblk` 里 —— 这就是「还在跑 SD」的判据。

## 8 回滚回 Android（如需要）

1. 拔掉 SD（或反过来，用 SD 起的 Linux 都行），让盒子进 Android 的 fastboot / 或直接进 Linux 用 `adb`/`dd`；
2. 用 `backup-128/parts/*.img` 逐分区写回 `bootloader_a`、`boot_a`、`vendor_boot_a`、`env_a`、`super`、`vbmeta*` 等；
3. `backup-128/README.md` 有逐条命令；原厂 `env_a` 里 `bootcmd=run setargs_nand boot_normal`。

## 9 待收尾（可选）

- ~~改 root 密码、塞 SSH 公钥~~、设静态 IP（现在 129 是 DHCP 拿的，和 SD 时代的 IP 撞过）——
  免密/`ssh 129` 已做，见 §11.1；root 密码沿用 `1234`；静态 IP 还没设；
- 装桌面 + lite（照 123 那套五层：`/opt/desktop`、`/opt/player`、`/root/AGENTS*.md`）；
- 确认 HDMI 输出（`card0-HDMI-A-1` 的 state/modes），必要时加 `video=`（128 的 painet 板上不要再用 `@60e`）。

## 10 把装好的 eMMC 打成镜像保存（现放 NAS）

目标：留一份「eMMC 装好 Armbian 之后」的整盘镜像，以后别的 H618 盒子可 `dd` 直接复用。
产物：`~/128-emmc-armbian.img.gz`（**原 1015M，瘦身后 708M**，2026-12-19 已移到 NAS WebDAV `sata11-18072858035/backup-128`（`dav://192.168.1.53:5005/sata11-18072858035/backup-128`）/128-emmc-armbian.img.gz，md5 `7dbd28765d8f6f60fcbf930d355eff16`，`pigz -t` 通过）。中间件（`~/armbian-h618/128-emmc/` 4.6G、`backup.img` 3.5G）已清，按下面命令可重做。

```sh
# 1) 取盘头 528M（MBR + eGON SPL + p1 vfat BOOT）。p1 起于扇区 32768，占 511M，到 527M 结束
ssh root@192.168.1.129 'dd if=/dev/mmcblk2 bs=1M count=528 conv=sparse of=/root/head.img'
# 2) 取 p2 的「已用块」镜像（e2image -ra 只搬 allocated block，其余留空洞）
ssh root@192.168.1.129 'e2image -ra -f /dev/mmcblk2p2 /root/p2.img'
# 3) tar -cS 保稀疏拉回本机（1.9G 真数据 ~32s）
ssh root@192.168.1.129 'tar -cSf - -C /root head.img p2.img' | tar -xSf - -C ~/armbian-h618/128-emmc
# 4) 拼成整盘（稀疏，只占 2.4G 磁盘），p2 起点 = 1081344 扇区 = 528MiB
dd if=head.img of=128-emmc.img bs=1M conv=sparse
dd if=p2.img  of=128-emmc.img bs=1M seek=528 conv=sparse
# 5) pigz -9（多核，比 -1 小 30%）
pigz -9 -p$(nproc) -c 128-emmc.img > ~/128-emmc-armbian.img.gz
```

验收：`sfdisk -d` 两个分区在；`dd if=… bs=1 skip=8192 count=4` = `16 00 00 ea`（eGON.BT0）；
`losetup -fP` 后 `blkid` 见 `BOOT_EMMC` + `ROOTFS_EMMC`，`armbianEnv.txt` 里
`fdtfile=sun50i-h618-painet-p5.dtb`、`rootdev=UUID=3c9dcdab-…`（与分区块一致）。

**两个坑（这次踩了，镜像从 1015M 变 1564M）**：
1. **别把临时镜像写进被备份的 fs 里**。`e2image` 读的是活着的 `/dev/mmcblk2p2`，`/root/head.img`(528M)+
   `/root/p2.img`(1.9G) 会被自己一起照进去，rootfs 从 1.9G 涨到 ~3.8G。要么先删再打，要么暂存到
   `mount -t tmpfs -o size=2300M tmpfs /mnt/stage`（4G 内存放得下 1.8G 真数据），打完 `umount` 走人。
2. **压缩档位**：`pigz -1` 很快但只压到 1564M；`pigz -9` 压到 **1015M**（源厂 `backup.gz` 885M，差在
   我们的 rootfs 实际内容 1.9G、比厂家的 SD 镜像大一点点）。

**还原到另一台 H618**：`gzip -dc 128-emmc-armbian.img.gz | sudo dd of=/dev/sdX bs=4M conv=fsync`
（或 `gunzip` 后 dd 到 SD/读卡器；eMMC 可用 SD 起机后 `dd if=… of=/dev/mmcblk2`）。注意 `armbianEnv.txt`
里 `rootdev` 是 UUID，dd 复制后 UUID 不变，免改；换板要换 dtb（`fdtfile=`）。

## 11 装完立刻要做的三件收尾（2026-12-19 晚上做的）

盒子起来后（新 IP `192.168.1.129`，DHCP，和 SD 时代抢过），这三件不做就每回都绊一下：

### 11.1 root 免密码 ssh 快捷方式设置（本机 + 123 都装）

```sh
# 1) 129 上 authorized_keys（首次要密码 1234）
PUB=$(cat ~/.ssh/id_ed25519.pub)
sshpass -p 1234 ssh root@192.168.1.129 "mkdir -p /root/.ssh && chmod 700 /root/.ssh && \
  grep -qF '$PUB' /root/.ssh/authorized_keys 2>/dev/null || echo '$PUB' >> /root/.ssh/authorized_keys; \
  chmod 600 /root/.ssh/authorized_keys"

# 2) ~/.ssh/config 追加 Host（本机 quqiufeng 和 root 的都要，两处共用同一把 id_ed25519）
cat >> ~/.ssh/config <<'EOC'

Host 129 x88 pro x88pro
  HostName 192.168.1.129
  User root
  IdentityFile ~/.ssh/id_ed25519
  IdentitiesOnly yes
  PreferredAuthentications publickey
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  LogLevel ERROR
  ControlMaster auto
  ControlPath ~/.ssh/cm/%r@%h:%p
  ControlPersist 10m
EOC
```

**注意 `~/.ssh/cm/` 的 ControlMaster 复用**：改过 config / 129 重装系统后要 `rm -f ~/.ssh/cm/root@192.168.1.129:22`
再连，否则会拿旧 master 判断「已通」造成误判。123 那台也要装（同一把公钥 + 同一段 Host 块），不然从 123
上 `ssh 129` 还会问密码。

### 11.2 干掉 Armbian 首次登录向导（`.not_logged_in_yet`）

症状：`ssh -t 129` 进去先弹 `armbian-firstlogin`（设 root 密码 / 建用户名 / 选 locale / 开无线），
不走完连 shell 都没有。触发点是 `/etc/profile.d/armbian-check-first-login.sh` 看到 `/root/.not_logged_in_yet`
就 `bash /usr/lib/armbian/armbian-firstlogin`（**只有控制台看这个文件，ssh 也看**）。手动跳过：

```sh
ssh 129 'set -e
echo "root:1234" | chpasswd                                   # 沿用原密码，省得记新密码
rm -f /etc/systemd/system/getty@.service.d/override.conf \
      /etc/systemd/system/getty@tty1.service.d/override.conf \
      /etc/systemd/system/serial-getty@.service.d/override.conf \
      /etc/systemd/system/serial-getty@ttyGS0.service.d/override.conf
systemctl daemon-reload
rm -f /root/.not_logged_in_yet; sync'
```

验收：`ssh -t 129 'whoami; uname -r'` → `root` / `6.18.59-ophub`，无向导。
（`armbian-firstlogin` 的退出码 trap 只有在走完向导、`FIRSTLOGIN_SUCCESS=1` 时才删标记，所以断电/中断
会靠 `.not_logged_in_yet` 留着重跑——我们直接删掉标记 + 手动做了它该做的事。）

### 11.3 补 locale：`bash -ic` 报 `cannot change locale (en_US.UTF-8)`

症状：`ssh 129` 进去每条 bash 命令都刷
`bash: warning: setlocale: LC_CTYPE: cannot change locale (en_US.UTF-8): No such file or directory`。
`/etc/default/locale` 写的是 `en_US.UTF-8`，但 `/usr/lib/locale/locale-archive` 只剩 C/C.utf8（18:54 那次
locale 重建没带上 en_US）。**不要跑 `locale-gen`**（它按 `/etc/locale.gen` 生成全部 500+ 个 locale，H618 上
要很久还会刷 `curl` 日志），直接补这两个：

```sh
ssh 129 'localedef -i en_US -f UTF-8 en_US.UTF-8; localedef -i zh_CN -f UTF-8 zh_CN.UTF-8; ls -l /usr/lib/locale/locale-archive'
```

验收：`ssh 129 locale 2>&1 | head -3` 无警告；`locale -a | grep -E '^en_US|^zh_CN'` 有 `en_US.utf8` /
`zh_CN.utf8`；`script -qc "ssh -t 129 'bash -ic true'" /dev/null` 无输出。

## 12 给 129 编内核：就两步（2026-12-19）

前提：`~/kernel/src/linux-7.2.12` 已补 `sun50i-h618-painet-p5.dts`（§1.2 末 / §1.3），
config 用 `/x98-build/kbuild/.config`（除 `CONFIG_TUN=m` 外全驱动内建 =y，见 `x98h.md` §9.10/§9.11）。

```sh
cd /x98-build
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-

# 1) 常规内核：Image + modules（约 25 分钟，6 核）
nohup make -C linux-7.2.12 O=/x98-build/kbuild -j6 Image modules > kbuild/build.log 2>&1 &

# 2) dts 编译：出这张板子的 dtb
make -C linux-7.2.12 O=/x98-build/kbuild dtbs
```

一步一产物：

| 步 | 命令 | 产物 | 装到 129 |
|---|---|---|---|
| 1 常规内核 | `make … Image modules` | `arch/arm64/boot/Image`、`System.map`、`drivers/net/tun.ko` | `/boot/Image`、`/boot/System.map-7.2.12-x98`、tun.ko + depmod |
| 2 dts 编译 | `make … dtbs` | `arch/arm64/boot/dts/allwinner/sun50i-h618-painet-p5.dtb` | `/boot/dtb/allwinner/sun50i-h618-painet-p5.dtb` |

- 第二步**不能省**：7.2.12 树里没有 painet-p5 的 dts 就编不出来；用 6.18 的 dtb 顶着＝内核配置和
  设备树不同步（WiFi/PHY/PMIC 这些节点对不上），不要那样跑。
- 两步用同一个 `O=/x98-build/kbuild`，第 2 步会在第 1 步之后再跑（同时跑会抢 build 目录）。
- 装完重启验：`ssh 129 'uname -r; ls -l /boot/dtb/allwinner/sun50i-h618-painet-p5.dtb'`。

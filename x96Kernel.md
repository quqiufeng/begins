# x96Kernel.md — 内核「编译 → 安装到盒子 → 调试」全流程

> 目标机：X96 Max（Amlogic S905X2 / meson-g12a）
> 地址：`root@192.168.1.121`
> 现役内核：`7.2.12-x96-trim`（`#1 SMP PREEMPT_DYNAMIC Fri Dec 4 11:03:21 CST 2026`，2026-12-04 编，USB 声卡 `=y` 内置）
> 本机：6 核，交叉编译器 `aarch64-linux-gnu-gcc 13.3.0`
> 状态：**这条链路已完整跑通并多次实机验证**（唯一缺口是 panic 时刻抓日志，见 §7）

---

## 0. 源码从哪来 —— NAS 上的源码包（先看这段）

### 0.0 树没了 / 换机器：从 NAS `x96max` 目录 cp 源码包 → 解压 → 走 §2 编译

trim 源码树不长期压在本机（750M，且「解压 + trim-tools 裁剪」这套产物删了没法一键还原），
所以**打好的 tar.zst 全部存在 NAS 的 `x96max` 目录**，要编译就从那里 cp 回来解压。

> **2026-12-04 那次是编完就删**：为了把 `CONFIG_SND_USB_AUDIO` 改成 `=y` 内置，从 NAS 拉了
> `linux-7.2.12-trim-src-20261116.tar.zst` 解到本机 `~/x96-build/`（源码树）+ 输出树 `out121/`，
> Image md5 `aad5c7c33652db44046b6c93ea6bdcbb`（32981504 B）刷进 121 的 `/boot/zImage`（同 md5），
> 重启跑起来（`#1 ... Dec 4 11:03:21`）+ USB 声卡 `card0 D480` 确认后，**`~/x96-build` 整个删掉**
> （1.5G：源码 750M + out121 753M）。要再编就按下面重新拉包解压 —— 盒子 `/boot/zImage`
> 留着的就是同一个 Image，不缺二进制，缺的只是「能直接 make」的树。

| 项 | 值 |
|---|---|
| NAS 目录 | `dav://192.168.1.53:5005/sata11-18072858035/x96max`（同路径 http 也能拉，WebDAV 服务） |
| 账号 | 见 `.env` 的 `WEBDAV_USER` / `WEBDAV_PASS`（**密码不进仓库**） |
| **现行源码包** | `linux-7.2.12-x96-trim-clean-20261129.tar.zst` —— 110242255 B（106M）、47251 文件 + 22 软链，sha256 `7d114f5bb069e0855d7b7a49c4ed308eee989900118df42def1e236fc2a20dfd`，**包内前缀 `7.2.12-trim/`** |
| 历史源码包 | `linux-7.2.12-trim-src-20261116.tar.zst` —— 95738573 B、47271 文件，sha256 `fc72a9419ae46074a18012ba3d94d1517b200d65d665b891c888c236732e59b1`，**包内前缀 `linux-7.2.12/`**（同一棵树的 11-16 快照，vdec 还差后面 11-24 那几次改动，见下表） |
| 同目录其它 | `x96-trim-autoinstall.img.gz`（288M 整卡镜像）、`x96src-autoinstall-2026-11-15-1825.img.gz`（284M）、`Armbian_26.11.0…img`（2.5G）、`emmc-original-backup/`（原厂 eMMC 四件套）、`SHA256SUMS` |

两份 tar.zst 都验证过：`tar -tf` 全量遍历无错，**编译产物残留 0 个**（`.o/.a/.cmd/.ko/.mod/.order/.symvers` 一个都没有），
现行包解出来的文件/目录数与 `/x96-build/7.2.12-trim` 逐项对上（47251 文件 + 3167 目录 + 22 软链 = 50440 条目）。

**完整流程**（空机器也照这个走）：

```bash
# 1) 从 NAS 取源码包（~1s，千兆局域网）；-u 用账号，别把密码写进 URL
cd /x96-build   # 或任意有空间的目录，解压后 ~750M
curl -u "$WEBDAV_USER:$WEBDAV_PASS" -O \
  'http://192.168.1.53:5005/sata11-18072858035/x96max/linux-7.2.12-x96-trim-clean-20261129.tar.zst'
sha256sum linux-7.2.12-x96-trim-clean-20261129.tar.zst
#   期望 7d114f5bb069e0855d7b7a49c4ed308eee989900118df42def1e236fc2a20dfd

# 2) 解压。现行包自带 7.2.12-trim/ 前缀，直接解到 /x96-build 就对
tar -I zstd -xf linux-7.2.12-x96-trim-clean-20261129.tar.zst -C /x96-build
ls -d /x96-build/7.2.12-trim && test -f /x96-build/7.2.12-trim/Makefile && echo ok

#    历史包前缀是 linux-7.2.12/，要落到同一个目录名得改名解压
#    mkdir -p /x96-build/7.2.12-trim
#    tar -I zstd -xf linux-7.2.12-trim-src-20261116.tar.zst -C /x96-build/7.2.12-trim --strip-components=1

# 3) 编译（全程不用再碰源码包；先确认 §1 那张路径表里的 config 在）
cd /home/quqiufeng/kernel
./x96max/build-kernel.sh --trim          # 全量约 100s～；增量只看改了几个文件
md5sum /x96-build/kbuild-trim/arch/arm64/boot/Image
```

`x96max/lib/mode.sh` 认源码树时按 `src-trim → src-clean → 7.2.12-trim → 7.2.12-src` 顺序找，
`7.2.12-trim` 就在列表里，所以解出来的目录名不用改；**唯一硬约束是目录里得有 `Makefile`**。
要放别处：`X96_KSRC=/path/to/tree ./x96max/build-kernel.sh --trim`。

⚠️ 压缩包不含 `kbuild-trim/.config`（.config 属构建树，不进源码包）——配 config 从
`x96max/kernel/config-7.2.12-x96-trim` 拿，脚本会自己 `cp` 进 `$OUT/.config`，见 §1/§2.3。

### 0.0.1 两个包差在哪（别拿旧包当现行）

`diff -rq` 只比 vdec 目录，11-16 包 vs 现役树：

| 文件 | 差异 |
|---|---|
| `codec_h264.c` | 11-24 的 clamp 改动不在旧包里 |
| `codec_hevc.c` | 旧包 md5 `87556a96…`，现役 `89b11d3f…` |
| `vdec.c` / `vdec.h` / `vdec_helpers.c` | 后续调试改动不在旧包里 |
| `codec_h264.c.bak-1124`、`…-with-clamp` | 旧包没有（备份文件是后加的） |

现役包 `-clean-20261129` **与 `/x96-build/7.2.12-trim` 逐字节一致**（vdec 目录 `diff -rq` 零输出，
连 `.bak-1124` 两份备份都在）。所以：**要复现盒子现在跑的内核 → 只用 `-clean-20261129`**。

### 0.1 缺单个文件 / 想看上游原版 → 用本机全量包

仍需要「未被改过的上游原版」时（对比、补缺、看原始实现），历史全量包还在本机：

trim 过的源码树 `/x96-build/7.2.12-trim` 是被 `trim-tools` 裁出来的：
**原始 101078 个条目 → 留下 47322 个文件 / 752M**。裁剪清单之外的目录整段不在，
所以遇到下面这些症状，不要去网上找、不要重下 linux，直接从本机的完整源码包补回来：

- `make` 报 `No rule to make target ...`、`fatal error: xxx.h: No such file or directory`
- 某个驱动/子目录 `ls` 是空的，但 `Kconfig` 里还引用着
- 想抄一份原版驱动做对比，手上只有被改过的版本

| 项 | 值 |
|---|---|
| **完整源码包** | `/opt/linux/src/linux-7.2.12.tar.xz` —— 160445268 B（153M），101078 个条目，**完整未裁剪** |
| 包内前缀 | `linux-7.2.12/`（解压时注意 `--strip-components=1`） |
| 裁剪后的树 | `/x96-build/7.2.12-trim`，752M / 47322 文件 |

**只补单个文件/目录**（推荐，不碰其它东西）：

```bash
# 例：把原版 vdec 目录整段解到临时处对比 / 补回
mkdir -p /tmp/src && tar xf /opt/linux/src/linux-7.2.12.tar.xz \
    -C /tmp/src --strip-components=1 \
    linux-7.2.12/drivers/staging/media/meson/vdec

# 补回树里（先 diff 看清差异再覆盖，别瞎 cp 把改好的代码冲掉）
diff -r /tmp/src/drivers/staging/media/meson/vdec \
        /x96-build/7.2.12-trim/drivers/staging/media/meson/vdec
cp -a /tmp/src/drivers/staging/media/meson/vdec/. \
      /x96-build/7.2.12-trim/drivers/staging/media/meson/vdec/
```

**先查包里有没有这个路径**（免得白解压 153M）：

```bash
tar tf /opt/linux/src/linux-7.2.12.tar.xz | grep '路径关键词'
```

**整个树重建**（裁剪树坏了才用，几十分钟，会丢掉 trim 的改动）：

```bash
mkdir -p /x96-build/7.2.12-full && tar xf /opt/linux/src/linux-7.2.12.tar.xz \
    -C /x96-build/7.2.12-full --strip-components=1
```

### ⚠️ `/opt` 那个包是**上游原版**，救不了改过的驱动

实测把上游原版 vdec 目录解出来跟现役树对比（`diff -rq`，2026-11-16）：

| 类别 | 数量 | 文件 |
|---|---|---|
| **上游没有，本机新增** | 2 | `codec_hevc.c`(42K)、`codec_hevc.h` ← HEVC 8bit 修复的主体，**tar 包里根本不存在** |
| 被改过 | 14 | `codec_h264.c` `codec_hevc_common.c/.h` `codec_vp9.c` `esparser.c/.h` `hevc_regs.h` `vdec.c/.h` `vdec_helpers.c/.h` `vdec_hevc.c` `vdec_platform.c` `Makefile` |
| 与上游一致 | 11 | `codec_mpeg12.c/.h` `codec_h264.h` `codec_vp9.h` `dos_regs.h` `vdec_1.c/.h` `vdec_hevc.h` `vdec_platform.h` `Kconfig` `TODO` |

也就是说 **25 个文件里 16 个和上游不一样**。结论：

- **补缺 / 对比 / 看原版长什么样 → 用 `/opt/linux/src/linux-7.2.12.tar.xz`**
- **复原「盒子上现在跑的那份」→ 用 NAS 上的 `-clean-20261129` 包（§0.0）**，
  它连 `codec_hevc.c` 和 `.bak-1124` 备份都带着；`/opt` 的包给不了，仓库 `meson-vdec/`（§3.5）也行
- 反过来也要小心：`cp -a` 从 `/opt` 的包覆盖进树，会一次性把 14 个文件 + 2 个新增全冲掉，
  驱动直接编不出来（`Makefile` 里引用的 `codec_hevc.o` 没源文件了）

---

## 1. 一张表：所有用到的路径

| 角色 | 路径 | 说明 |
|---|---|---|
| 仓库根 | `/home/quqiufeng/kernel` | 脚本、config 归档、文档都在这 |
| **内核源码树** | `/x96-build/7.2.12-trim` | 7.2.12 + trim-tools 裁剪（782M / 50552 文件），**不可删**，删了得重新裁剪生成 |
| **编译输出树（O=）** | `/x96-build/kbuild-trim` | 4216 个 .o、`arch/arm64/boot/Image`、System.map、模块都在这里 |
| **config 权威源（脚本入口 CFG）** | `x96max/kernel/config-7.2.12-x96-trim` | 8272 行，224291 B，`CONFIG_LOCALVERSION="-x96-trim"`，改配置只改这里 |
| **编译实际读的 config** | `/x96-build/kbuild-trim/.config` | 脚本 `cp $CFG $OUT/.config`，手工编也读它 |
| config 归档 | `configs/config-7.2.12-x96-trim-live-20261204` | 脚本自动比对这份（glob `tail -1`，取最新） |
| 历史基线（**编译不用**） | `x96max/kernel/config-7.2.12-x96-trim.bak-20261115-baseline` = `configs/config-...-trim-final-20261115` | 8258 行，缺 netconsole/pstore 12 行 |
| 全量套 config | `x96max/kernel/config-7.2.12-x96-full` | `-x96`（无 trim）那套用 |
| 编译脚本 | `x96max/build-kernel.sh` | 封装版，支持 `--trim` / `--mode` / `-n` |
| 路径统一源 | `x96max/lib/mode.sh` | 被 source，决定 KSRC/OUT/CFG/KNAME，保证 full/trim 不串味 |
| 交叉编译前缀 | `aarch64-linux-gnu-` | |
| 源码包（全量树用 / 上游原版） | `/opt/linux/src/linux-7.2.12.tar.xz` | full 模式按需解压 |
| **源码包（trim 现役树，NAS）** | `/sata11-18072858035/x96max/linux-7.2.12-x96-trim-clean-20261129.tar.zst` | 106M，前缀 `7.2.12-trim/`，**树没了就从这个 cp 回来解压**，见 §0.0 |
| 构建日志 | `/x96-build/logs/build-nc-142544.log` 等 | 每次编译一份 |
| netconsole 日志 | `/x96-build/logs/netconsole.log` | 92636 B / 1164 行 |
| **盒子 /boot** | `/boot/zImage`、`/boot/uEnv.txt`、`/boot/dtb/` | 启动三件套 |
| **盒子 模块目录** | `/lib/modules/7.2.12-x96-trim/` | 必须与 `CONFIG_LOCALVERSION="-x96-trim"` 对上 |
| **vdec 驱动备份** | `meson-vdec/` | HEVC 8bit 修复后的整套 vdec 目录副本（源码 + `.ko`）；`=m` 时代存档，vdec 现已内置，见 §3.5/§3.6 |
| **播放脚本 / 盒子配置** | `tvcast.sh`、`tvplay.sh`、`box-mpv.conf`、`box-stats.lua`（仓库根快照）= 运行位置 `~/bin/` 同名文件 | 高清播放全流程见 [`docs/playback.md`](docs/playback.md) |

关键约束：**`CONFIG_LOCALVERSION` 与模块目录名、`uname -r` 三者必须一致**。
trim 套是 `-x96-trim` → `7.2.12-x96-trim`；full 套是 `-x96` → `7.2.12-x96`。串了模块就加载不上。

config 只有一份（**用哪个 config 就写哪个 config**，不存在第二份要手动同步的副本）：
`x96max/kernel/config-7.2.12-x96-trim` → 脚本拷到 `/x96-build/kbuild-trim/.config` 编译，
归档 `configs/config-7.2.12-x96-trim-live-20261204` 供回溯。三者实测同 md5
`cda1c2932ececedd356b97c8d50a016a`（sha256 前 12 位 `86894d71a39c`）。

> 上一版 md5 `475d4959479e735f7975b153f8b4a390`（sha256 `221af358f4b6`）对应
> `...-live-20261127`，**已从工作树删掉（git 里有）**；两版差别只有 USB 声卡内置那一组
> 5 行：`SND_USB_AUDIO` `is not set` → `=y`，连带 `SND_HWDEP=y`/`SND_RAWMIDI=y`
> 与 `SND_USB_AUDIO_MIDI_V2`/`SND_USB_AUDIO_USE_MEDIA_CONTROLLER`/`SND_SOC_USB` 三行注释。
> 再上一版 `a4a2e8218137f3f9356fcd909dbe2250`（sha256 `e8e75c67d463`）= `...-live-20261116`，
> 差别只有 vdec 内置那三行，见 §3.6。

---

## 2. 编译内核

### 2.1 手工命令（本次调试实际用的就是这几条）

```bash
cd /x96-build/7.2.12-trim                     # 源码树
export O=/x96-build/kbuild-trim               # 独立输出树，绝不 in-tree 编

# 0) 确认用的就是那份 config（8272 行 / md5 cda1c29...）
ls -l $O/.config && md5sum $O/.config

# 改了 .config 后同步依赖（增量，几秒）
make O=$O ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig

# 编内核 + 模块。6 核机器；改 autoconf.h 级别的东西大约重编 456 个目标 / ~100s
make O=$O ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j6 Image modules

# DTB（板子自己的 dtb，改了 dts 才需要重跑）
make O=$O ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- amlogic/meson-g12a-x96-max.dtb
```

产物：

```
/x96-build/kbuild-trim/arch/arm64/boot/Image        32512512 B   (md5 fa0a45cd93293add25b70aeb3a64539a)
/x96-build/kbuild-trim/arch/arm64/boot/dts/amlogic/meson-g12a-x96-max.dtb   51123 B
/x96-build/kbuild-trim/System.map
/x96-build/kbuild-trim/vmlinux                       41576832 B
```

> **没有 `meson-vdec.ko` 了**：vdec 自 2026-11-27 起编进内核（`=y`），输出树里不再产
> `.ko`。要确认它真进去了，别找文件，查符号（§3.6）。

> 注意 `Image`（未压缩的 arm64 镜像），不是 `zImage`。盒子 u-boot 侧文件名仍叫 `zImage`，直接覆盖即可，它认的是裸 Image。

### 2.2 脚本封装（推荐，路径不会写错）

```bash
cd /home/quqiufeng/kernel

./x96max/build-kernel.sh --trim          # 裁剪套：7.2.12-trim + config 本尊 → kbuild-trim
./x96max/build-kernel.sh                 # 全量套：src-full(按需解压) + config-...-full → kbuild-7.2.12

./x96max/build-kernel.sh --trim -n       # 只打印解析出的路径/校验，不编译（先确认再动手）
JOBS=6 ./x96max/build-kernel.sh --trim   # 指定并行度
X96_SKIP_AUDIT=1 ./x96max/build-kernel.sh --trim   # 跳过裁剪审计 audit_stubs.py
```

脚本**每次都会 `cp $CFG $OUT/.config`**，所以 `$CFG` 就是唯一权威源：改配置请改
`x96max/kernel/config-7.2.12-x96-trim`，不要只手改 `$OUT/.config`（下次跑脚本就被盖回去）。
这三份实测同 md5（`cda1c2932ececedd356b97c8d50a016a` / sha256 前 12 位 `86894d71a39c`）：

```
x96max/kernel/config-7.2.12-x96-trim          ← 脚本入口（CFG）
/x96-build/kbuild-trim/.config               ← 编译实际读的那份
configs/config-7.2.12-x96-trim-live-20261204 ← 归档（脚本自动比对，一致才不告警）
```

> 2026-12-04 那次是直接在 `/x96-build/out121` 里编 121 的 Image：`.config` 不是
> `/x96-build/kbuild-trim/.config`，而是 `out121/.config`，同样与上面两份同 md5。
> 归档就是盒子 `zcat /proc/config.gz` 原样导出的，**跑着的那份 = 归档那份**。

`-n` 自检应打印这三行：

```
  归档 config-7.2.12-x96-trim-live-20261204 一致（86894d71a39c）
  .config 与上次一致（86894d71a39c）：增量编译
  dry-run：不写 /x96-build/kbuild-trim/.config、不编译。
```

> 归档 glob 是 `ls ... | tail -1`，所以留着的 `...-live-20261116`（旧 md5 `a4a2e82`）
> 仍在新归档旁边不影响；删了它也能跑。

脚本退出码与耗时落在 `$OUT/.build-rc`、`$OUT/.build-sec`，日志落在
`/x96-build/logs/build-<MODE>-<时间戳>.log`。当前 kbuild-trim 记录：rc=0，8 秒（纯复用，无改动时的最短耗时）。

### 2.3 这份 config 里有什么（和早期基线的区别）

调 netconsole / pstore 时在基线上加了下面这些，现在都已在**唯一的 config 里**，
手工编和脚本编取的是同一份，不存在「编的和归档的不一致」：

```
CONFIG_NETCONSOLE=y / _DYNAMIC / _EXTENDED_LOG, CONFIG_NETPOLL, NET_POLL_CONTROLLER
CONFIG_SND_SOC_SPDIF=m
CONFIG_PSTORE_CONSOLE=y / PSTORE_PMSG=y / PSTORE_RAM=m, REED_SOLOMON=m(_ENC8/_DEC8)
CONFIG_PRINTK_EXECUTION_CTX=y
CONFIG_LOCALVERSION="-x96-trim"          # → uname -r = 7.2.12-x96-trim
```

要改配置，两条路都行，改完**必须** `olddefconfig`（否则缺依赖项会静默失效）：

```bash
# a) 直接改唯一那份，再让脚本同步（推荐）
vi /home/quqiufeng/kernel/x96max/kernel/config-7.2.12-x96-trim
./x96max/build-kernel.sh --trim          # 脚本自己 cp + olddefconfig

# b) 用 scripts/config 追加符号，然后推到 CFG
cd /x96-build/7.2.12-trim
scripts/config --file /x96-build/kbuild-trim/.config -e NETCONSOLE -e PSTORE_PMSG
make O=/x96-build/kbuild-trim ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig
cp /x96-build/kbuild-trim/.config /home/quqiufeng/kernel/x96max/kernel/config-7.2.12-x96-trim
cp /x96-build/kbuild-trim/.config /home/quqiufeng/kernel/configs/config-7.2.12-x96-trim-live-$(date +%Y%m%d)
```

历史快照（**编译不用**，只供回溯）：`x96max/kernel/config-7.2.12-x96-trim.bak-20261115-baseline`
= `configs/config-7.2.12-x96-trim-final-20261115`，8258 行，无 netconsole/pstore。

---

## 3. 安装到盒子

### 3.1 内核本体（最常用）

```bash
# 1) 传上去
scp /x96-build/kbuild-trim/arch/arm64/boot/Image root@192.168.1.121:/tmp/zImage.new

# 2) 备份旧内核，再覆盖（关键：留退路）
ssh root@192.168.1.121 '
  cp -p /boot/zImage /boot/zImage.bak-$(date +%Y%m%d)
  mv /tmp/zImage.new /boot/zImage
  chmod 755 /boot/zImage
  sync
'

# 3) 重启
ssh root@192.168.1.121 'reboot'
```

### 3.2 DTB（改了 dts 才要）

```bash
scp /x96-build/kbuild-trim/arch/arm64/boot/dts/amlogic/meson-g12a-x96-max.dtb \
    root@192.168.1.121:/boot/dtb/amlogic/
```

### 3.3 模块

整树安装（内核结构变了、新加 =m 的驱动时必须）：

```bash
make O=/x96-build/kbuild-trim ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
     INSTALL_MOD_PATH=/x96-build/kbuild-trim/_install modules_install
cd /x96-build/kbuild-trim/_install && tar cf - lib/modules/7.2.12-x96-trim \
  | ssh root@192.168.1.121 'cd / && tar xf - && depmod -a 7.2.12-x96-trim'
```

只换一个驱动的快路（调驱动时 99% 用这个，秒级）——**注意：vdec 已内置（§3.6），下面这条对它无效**，改 vdec 只能重编 Image 重刷：

```bash
scp /x96-build/kbuild-trim/drivers/staging/media/meson/vdec/meson-vdec.ko \
    root@192.168.1.121:/lib/modules/7.2.12-x96-trim/kernel/drivers/staging/media/meson/vdec/
ssh root@192.168.1.121 'rmmod meson_vdec 2>/dev/null; modprobe meson-vdec; lsmod | grep vdec'
```

### 3.4 启动参数 `uEnv.txt`

`/boot/uEnv.txt` 的 `APPEND` 行是内核 cmdline 的唯一入口。现役内容：

```bash
# 查看
ssh root@192.168.1.121 "grep '^APPEND' /boot/uEnv.txt"
```

```
APPEND=root=UUID=6deadcc9-47f7-4648-9d78-d365caaaf1e4 rootflags=data=writeback rw
 rootfstype=ext4 console=ttyAML0,115200n8 console=tty0 no_console_suspend consoleblank=0
 fsck.fix=yes fsck.repair=yes net.ifnames=0 max_loop=128
 cgroup_enable=cpuset cgroup_memory=1 cgroup_enable=memory swapaccount=1
 video=HDMI-A-1:1920x1080@60e plymouth.enable=0 cma=1024M
 console_flush_on_panic panic=20
 netconsole=6666@192.168.1.121/eth0,6666@192.168.1.10/
```

改之前先备份：`cp -p /boot/uEnv.txt /boot/uEnv.txt.bak-$(date +%Y%m%d)`。
**坑**：本内核 `netconsole_parser_cmdline` 要求 target IP 后面必须跟 `/`，否则报
`couldn't parse config` 静默不生效。

### 3.5 驱动副本 `meson-vdec/`（HEVC 8bit 修复版，`=m` 时代的存档）

> ⚠️ **这一节是历史路线的存档**。2026-11-27 起 vdec 编进内核（`=y`），盒子
> `/lib/modules/7.2.12-x96-trim/` 里不再有 `meson-vdec.ko`，本节 a) 的 scp 快路失效。
> 现在的做法看 §3.6。这里的源码/`.ko` 仍值得留：它是「改完代码、还没重编内核」时
> 用来对照 diff 的参照物。

`/home/quqiufeng/kernel/meson-vdec/` 是源码树驱动目录的原样副本：

```bash
# 46 个文件 / 780K，与源码树 diff -r 零差异（含 .o 时间戳）
diff -r /home/quqiufeng/kernel/meson-vdec \
        /x96-build/7.2.12-trim/drivers/staging/media/meson/vdec
```

内容：

| 项 | 说明 |
|---|---|
| `codec_hevc.c` 42K、`codec_hevc_common.c`、`hevc_regs.h` | HEVC 8bit 修复的主体 |
| `vdec.c` / `vdec_hevc.c` / `esparser.c` / `vdec_helpers.c` | V4L2 M2M 框架 + 平台层 |
| `codec_h264.c` / `codec_vp9.c` / `codec_mpeg12.c` | 其余三路解码器 |
| `Makefile` / `Kconfig` / `TODO` / `README-8BIT-FIX.md` | 构建与修复说明 |
| `meson-vdec.ko` 130248 B | **就是盒子上现役的那份**，md5 `d82bf348816b774e881863571562bf55` |
| 13 个 `.o` | 与该 `.ko` 同一次编译的中间产物 |

> ⚠️ **别和 `/x96-build/kbuild-trim/.../meson-vdec.ko` 搞混**：那是 `O=` 输出树里
> **另一次**编译的产物（md5 `894b4996db719746753020448aba6845`），不是盒子上跑的那份。
> 要复原「盒子上现在跑的驱动」，认准 `meson-vdec/` 这份 `d82bf348...`。

三种用法：

**a) 只换驱动（调驱动时最常用，秒级，不用重编内核）**

```bash
scp /home/quqiufeng/kernel/meson-vdec/meson-vdec.ko \
    root@192.168.1.121:/lib/modules/7.2.12-x96-trim/kernel/drivers/staging/media/meson/vdec/
ssh root@192.168.1.121 'rmmod meson_vdec 2>/dev/null; modprobe meson-vdec; \
     lsmod | grep vdec; dmesg | tail -30; v4l2-ctl --list-devices'
```

`/dev/video0` 的 `name` 应出现 `meson-video-decoder`。

**b) 源码树丢了 / 被 trim 脚本改坏 → 拷回去复原**

```bash
cp -a /home/quqiufeng/kernel/meson-vdec/. \
      /x96-build/7.2.12-trim/drivers/staging/media/meson/vdec/
```

**c) 改完代码重新出 `.ko`**（在源码树里编，别在这个副本里编）

```bash
make O=/x96-build/kbuild-trim ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
     M=drivers/staging/media/meson/vdec modules
# 产物在 /x96-build/kbuild-trim/drivers/staging/media/meson/vdec/meson-vdec.ko
```

驱动本身对不对，用 `hevcdec/`（§仓库根）的用户态工具验，见 `hevcdec/README.md`：

```bash
scp hevcdec/v4l2hevc-aarch64 root@192.168.1.121:/tmp/
ssh root@192.168.1.121 /tmp/v4l2hevc-aarch64 /tmp/test720.265
```

---

### 3.6 vdec 编进内核（`=y`，2026-11-27 起）

**为什么改**：vdec 一直是 `=m`，改一行代码就得 `scp .ko` + `rmmod/modprobe`。盒子
重启后模块目录与内核版本一旦错位就加载不上，而且 `=m` 的 `.ko` 与内置走的是两条编译
路径（`M=... modules` vs 主构建），改完「看着编过了、实际 Image 里没变」这种错很难发现。

**改了 config 三行**（`x96max/kernel/config-7.2.12-x96-trim`，diff 就这三处）：

```diff
-CONFIG_V4L2_MEM2MEM_DEV=m
+CONFIG_V4L2_MEM2MEM_DEV=y
-CONFIG_VIDEOBUF2_DMA_CONTIG=m
+CONFIG_VIDEOBUF2_DMA_CONTIG=y
-CONFIG_VIDEO_MESON_VDEC=m
+CONFIG_VIDEO_MESON_VDEC=y
```

`V4L2_MEM2MEM_DEV` / `VIDEOBUF2_DMA_CONTIG` 是 vdec 的依赖，必须跟着一起变 y
（`olddefconfig` 不会替你翻，得手动改）。

**编完的形态变了**：

| | `=m`（旧） | `=y`（现在） |
|---|---|---|
| 输出树产物 | `.../meson/vdec/meson-vdec.ko` 142000 B | 无 `.ko`，全部在 `vmlinux` 里 |
| 盒上加载 | `modprobe meson-vdec` / `lsmod` 可见 | 开机即在内核，`lsmod` **看不到 vdec** |
| 驱动名 | `meson-vdec` | `meson_vdec`（同名，但不是模块） |
| 改代码代价 | 重编单目录模块（秒级） | 必须 `make Image` + 重刷 `/boot/zImage` |
| `/dev/video0` | 依赖模块在位 | 只要 vdec 编进去就有 |

**怎么证明它真在内核里**（不要用 `lsmod`，也不要用「文件存在」判断）：

```bash
# ① 字符串证据：内置才会把 dev_dbg 消息编进 vmlinux/Image
strings /x96-build/kbuild-trim/vmlinux | grep 'max_refs %u > HW limit'   # → 1 行
strings /x96-build/kbuild-trim/vmlinux | grep 'meson-video-decoder'     # → V4L2 驱动名

# ② 盒子侧（起得来才有意义）
ssh root@192.168.1.121 'lsmod | grep -c vdec; dmesg | grep -i meson_vdec; v4l2-ctl --list-devices'
#    期望：lsmod 计数 0（内置不占模块表），dmesg/设备节点仍在
```

**踩过的坑**：`cp -a` 保留 mtime。把补丁过的 `codec_h264.c` 用 `cp -a` 盖回源码树后，
新文件 mtime 比 `.o` 旧，`make` 判定「不用重编」直接跳过 —— 编出来的 Image 还是旧的，
但 `make` 照样 `RC=0`。所以改完源码要用 `cp`（不带 `-a`）或 `touch` 一下，并且**只认
新 Image 的 md5 / 时间戳**，别信编译器说没事。

本次结果：`Image` 32512512 B，md5 `fa0a45cd93293add25b70aeb3a64539a`，
`build-clamp-builtin-1127.log` / `build-clamp2-1127.log` 均 `RC=0`、vdec 相关 0 warning，
`modules_install` 也 `RC=0`。

**这版没装机**：盒子 121 一直在跑 2026-11-19 的 `#11`（`/boot/zImage` 32444928 B /
md5 `ced8780025c8c5c3eb0b9a13abe0225f`，`lsmod | grep -c vdec` = 3，vdec 仍是模块）。
所以上面 ② 的运行时证据仍然缺，刷上才算完。

> **误判记录（2026-11-27）**：我曾写「盒子 121 离线（`ping` 不通）」——这是假的，121 一直通。
> 根因是：本机没有 `iputils-ping` 包，`ping` 这个名字在 PATH 里不存在（`127`），
> 唯一能用的是 busybox 的 applet，而且**打 raw socket 需要 root**：
>
> ```bash
> $ ping -c 2 192.168.1.121                 # bash: ping: 未找到命令  (127) ← 我只看这一行就下了结论
> $ sudo -n busybox ping -c 2 192.168.1.121 # 2 packets received, 0% loss, 0.53 ms  ← 实际是通的
> ```
>
> 教训：`127` 只说明「命令没找到」，**不携带任何网络状态**。探活至少做两件事：
> `ip neigh show 192.168.1.121` + `ssh -o ConnectTimeout=5 root@192.168.1.121 'uname -r'`；
> 想用 ping 就写 `sudo -n busybox ping`，别用裸 `ping`。

---

## 4. 验证新内核真的跑起来了

```bash
ssh root@192.168.1.121 'uname -r; uname -v; md5sum /boot/zImage; ls /lib/modules/'
md5sum /x96-build/kbuild-trim/arch/arm64/boot/Image      # 两边 md5 必须相等
```

`uname -r` 与镜像 md5 两边必须相等，这是唯一可信的判据（`make RC=0` 不算）。

历史实测结果（`=m` 时代的 `#5`）：

| 项 | 盒子 | 本机产物 | |
|---|---|---|---|
| 内核版本 | `7.2.12-x96-trim` | `Makefile` VERSION=7 PATCHLEVEL=2 SUBLEVEL=12 | ✅ |
| 构建标记 | `#5 ... Mon Nov 16 14:28:01 CST 2026` | 本次编译时间 | ✅ |
| 镜像 md5 | `5b2f811d278edf3a7252ea84c3d486f8` | `5b2f811d...` 同大小 32444928 | ✅ |
| 模块目录 | `/lib/modules/7.2.12-x96-trim` 就位 | `LOCALVERSION=-x96-trim` | ✅ |
| 稳定性 | 多次 reboot（含 panic 自动复位）后仍正常起、ssh/网络可用 | — | ✅ |

vdec 内置那版（2026-11-27）：

| 项 | 本机产物 | 盒子 |
|---|---|---|
| `Image` | 32512512 B / md5 `fa0a45cd93293add25b70aeb3a64539a` | **未刷**：盒上仍是 32444928 B / `ced87800`（`#11` Nov 19） |
| `vmlinux` | 41576832 B，含 `max_refs %u > HW limit` 串 | — |
| `.ko` | 输出树已无 `meson-vdec.ko` | 刷后 `lsmod` 应无 vdec（当前 3 个，说明还是旧模块内核）|
| 编译 | `build-clamp-builtin-1127.log` / `build-clamp2-1127.log` `RC=0`，0 warning | — |

---

## 5. 调试通道：netconsole

本机接收端 `/x96-build/logs/nclisten.py`：

```python
import socket, time
LOG = '/x96-build/logs/netconsole.log'
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('0.0.0.0', 6666)); s.settimeout(1.0)
f = open(LOG, 'a', buffering=1)
while True:
    try: d, a = s.recvfrom(65535)
    except Exception: continue
    f.write('%s %s %s\n' % (time.strftime('%H:%M:%S'), a[0],
            d.decode('utf-8','replace').rstrip('\n')))
```

开跑：

```bash
python3 /x96-build/logs/nclisten.py &          # 后台常驻，写 netconsole.log
tail -f /x96-build/logs/netconsole.log
# 盒子侧立刻回显一行证明通道通：
ssh root@192.168.1.121 'echo netconsole-ok > /dev/kmsg'
```

实测：正常启动/运行日志全量可收（1164 行，`transmit_errors=0`）。

---

## 6. 回滚（出事就跑这个）

```bash
ssh root@192.168.1.121 '
  cp -p /boot/zImage.bak-20261116 /boot/zImage
  cp -p /boot/uEnv.txt.bak-20261116 /boot/uEnv.txt
  sync; reboot
'
```

盒子上现存的备份：`zImage.bak-20261116`（32246272 B）、`uEnv.txt.bak-20261116`、`uEnv.txt.bak-nocma`。

---

## 7. 当前已知的唯一缺口

| 通道 | 正常运行时 | panic 时刻 | 原因 |
|---|---|---|---|
| netconsole | ✅ 1164 行 | ❌ 完全静默 | panic 路径上 netconsole/netpoll 不发出（`console_flush_on_panic` 也救不了） |
| ramoops/pstore | ✅ pmsg 标记读回成功（热重启可存活） | ❌ 全丢 | panic 自动复位时 DRAM 被重初始化，pstore 区被清 |
| UART (ttyAML0) | — | 待验证 | 需确认 X96 Max 是否有可用串口排针 |

→ 「编译 → 安装 → 启动」主链路没有问题；缺的只是**崩溃现场取证**能力。

---

## 8. 速查：一次完整迭代

```bash
# 0) 只在这一步需要 NAS —— /x96-build/7.2.12-trim 不在了才做（§0.0）
cd /x96-build
curl -u "$WEBDAV_USER:$WEBDAV_PASS" -O \
  'http://192.168.1.53:5005/sata11-18072858035/x96max/linux-7.2.12-x96-trim-clean-20261129.tar.zst'
tar -I zstd -xf linux-7.2.12-x96-trim-clean-20261129.tar.zst -C /x96-build   # → 7.2.12-trim/
#    树还在就跳过，直接改代码

# 改代码（例：vdec 探针）
vi /x96-build/7.2.12-trim/drivers/staging/media/meson/vdec/codec_hevc.c

cd /home/quqiufeng/kernel
./x96max/build-kernel.sh --trim                     # ~100s（增量）
md5sum /x96-build/kbuild-trim/arch/arm64/boot/Image

scp /x96-build/kbuild-trim/arch/arm64/boot/Image root@192.168.1.121:/tmp/zImage.new
ssh root@192.168.1.121 'cp -p /boot/zImage /boot/zImage.bak-$(date +%Y%m%d) && \
                        mv /tmp/zImage.new /boot/zImage && sync && reboot'

sleep 40 && ssh root@192.168.1.121 'uname -v; md5sum /boot/zImage'
tail -50 /x96-build/logs/netconsole.log
```

---

## 9. 高清播放（NAS 片源 → 盒子本地播放）

内核/驱动确认没问题之后，日常看片走一套独立流程，不在本文展开：

```bash
~/bin/tvplay.sh 关键词      # 盒子上直接播（自己解自己放，链路里没有其他机器）
~/bin/tvplay.sh -l 关键词   # 只列表
~/bin/tvplay.sh -i         # 重建片库索引
```

盒子零拷贝硬解实测 4K HEVC10 有 86fps（3.5x 实时），**解码从来不是瓶颈**；
卡的是后段缩放：`mpv --vo=gpu` 在 Mali-G31 上缩 4K→1080p 只有 4–8fps，
且 VPP 不给 M2M 缩放。**但这不等于 4K 只能转码**——不走 mpv 的输出链即可：
`hevcdec/v4l2hevc-gl-aarch64`（V4L2 零拷贝解 → dmabuf → GLES3 单 pass 缩放 + tonemap）
实测跑满 23.8fps、drops=0。所以 4K 直接播；转 1080p 只用于省功耗/归档。

```bash
cd ~/kernel/hevcdec && make gl CROSS=1 && scp v4l2hevc-gl-aarch64 root@192.168.1.121:/tmp/
ssh root@192.168.1.121 'PLAY=1 GLPLAY=1 FPS=24 /tmp/v4l2hevc-gl-aarch64 /tmp/movie.265'
```

**完整文档：[`docs/playback.md`](docs/playback.md)** —— 含各测法的实测帧率、`tvplay.sh`
与 `hevcdec` 命令语义、盒子 `/root/.config/mpv/mpv.conf` 与 `stats.lua` 全文、
4K→1080p 的 ffmpeg 逐参数解释，以及 `vd-lavc-dr=yes`（drop 21/s）、
`v4l2m2m-copy`（drop 3.7/s）、EDID 被跳过导致无 24Hz 这三个坑。
历史方案 `tvcast.sh`（实时转码推流）留档但非推荐路径。

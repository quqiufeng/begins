# lfs.md — 从 123 实际跑的应用反推最小系统（2026-12-18 定稿）

做 LFS/BLFS 之前的**数据底册**。所有数字都是 2026-12-18 在 123（X98H，H618，14.6G eMMC）上
用 `dpkg-query` / `du` / `/proc/*/maps` 实测的读数，不是估算。**要动手重建系统时按这份对账。**

## 0 口径：系统和应用分开算

用户 2026-12-18 定的口径 —— **系统（内核+驱动+运行时）和应用（/opt 下的功能包 + 数据）分开记账**，
不要把 688M 的语音模型算成"系统很胖"。按这个口径：

| | 现在 | 反推裁完 |
|---|---|---|
| **系统** | 3.4 G | **≈ 450 M** |
| **应用** | 2.4 G | **2.0 G**（全功能）/ **260 M**（只要书架+播放器） |
| 合计 | 6.1 G | **2.45 G** / **0.71 G** |

三档体积（给"最小能跑"下界）：

| 档 | 组成 | 体积 |
|---|---|---|
| A 最小能开机 | 内核 53 + 模块 2 + 固件 35 + glibc/基础库 ≈ 60 | **≈ 150 MB** |
| B 最小能操作（遥控器+书架+播放器，无浏览器/微信） | A + wayland/sway/seatd/mpv + desktop 61 + reader 180 | **≈ 500 MB** |
| C 123 全功能 | B + chromium 379 + wechat 372 + whisper/ffmpeg/mihomo/drm/lite 186 + models 688 | **≈ 2.3 GB** |

## 1 现在的盘面（实测）

```
mmcblk2      14.6G disk        ← 整颗 eMMC（16G 标称）
├─mmcblk2p1   511M  /boot      (用了 81M，Image 53.2M)
└─mmcblk2p2  14.1G  /          (用了 6.1G，45%，剩 7.7G)
zram0         1.5G  swap
```

`du -sm` 分解（2026-12-18）：

| 路径 | 大小 | 裁完 |
|---|---|---|
| `/usr/lib/aarch64-linux-gnu` | **853** | 164（161 包） |
| `/usr/lib/firmware` | **585** | 35 |
| `/usr/share` | **872** | ~30 |
| `/usr/lib/chromium` | **379** | 379（应用） |
| `/usr/bin` + `sbin` + `libexec` | 229+36+100 | ~120 |
| `/usr/local`（含 openresty 16） | 204 | 20 |
| `/usr/lib/systemd` | 10 | 10 |
| `/boot` | 81 | 53 |
| `/usr/lib/modules` | 2 | 2（已裁过，原 162M/3116 ko → 28 个/3M） |
| `/var` | 393（log.hdd 110 / cache 97 / tmp 85 / lib 99） | ~20 |
| `/opt` 应用 | 1.4 G | 见 §5 |
| `/root` | 517（.config 200 / xwechat_files 130 / .local/share/lite 113 / .xwechat 42） | 数据，不算系统 |
| dpkg 包总数 | **907 个 = 3288 MB** | **164 包 = 341 MB**（去掉 Mesa/LLVM 后 **161 包 = 164 MB**） |

`/usr/share` 大头：locale 189 · fonts 159 · **ibus 130** · doc 82 · vim 45 · unicode 39 · man 25 · perl 23。

## 2 反推方法（下次照做）

```sh
# 1) 让全部应用跑一遍（桌面/浏览器/微信/阅读器/播放器/语音/OCR）
# 2) 收所有进程实际映射的 .so
for p in /proc/[0-9]*; do awk '{print $6}' $p/maps 2>/dev/null; done \
  | grep -E '\.so' | sort -u > /tmp/libs_all.txt        # 123 上得到 320 条
# 3) 库 → 属主包（dpkg -S），再算闭包
# 4) 只算"这些库 + 它们的依赖"的包集合 → dpkg-query Installed-Size 求和
dpkg-query -Wf '${Installed-Size}\t${Package}\n' $(cut -f1 /tmp/lib_pkg.txt | sort -u) \
  | sort -rn > /tmp/min_sz.txt
```

产物仍在盒上：`/tmp/libs_all.txt`（320 库）、`/tmp/lib_pkg.txt`、`/tmp/min_sz.txt`（164 包，按大小排序）、
`/tmp/pkg_summary.txt`（库→包归属）。**已抄回本仓库存档（2026-12-18，盒上 /tmp 重启即失）：**

| 文件 | 内容 | 行数 |
|---|---|---|
| `data/lfs/libs_all.txt` | 全系统进程实际映射的 .so 绝对路径 | 320 |
| `data/lfs/lib_pkg.txt` | 与上逐行对应的属主包名（`(未归属)` = 非 dpkg 管理的库） | 320 |
| `data/lfs/min_sz.txt` | `Installed-Size(KB)\t包名`，闭包合计 **341 MB / 164 包** | 164 |

剔掉图谱三巨头（`libllvm19`/`mesa-libgallium`/`libz3-4`，见 §4）得到 161 包 ≈ 164 MB：

```sh
grep -v -E 'libllvm19|mesa-libgallium|libz3-4' data/lfs/min_sz.txt | wc -l   # 161
grep -v -E 'libllvm19|mesa-libgallium|libz3-4' data/lfs/min_sz.txt | awk '{s+=$1}END{print s/1024" MB"}'  # 164.3
```

**做 LFS 前先重跑一遍上面四步，以当天的读数为准，再与本目录存档对账。**

## 3 反推出来的 161 包（164 MB）—— 这就是"系统运行时"

完整清单（KB 为 dpkg Installed-Size，从大到小；**已剔除 libllvm19 / mesa-libgallium / libz3-4，见 §4**）：

```
libc6 23769 · libpython3.13-stdlib 10511 · network-manager 8584 · openresty-openssl3 8388
libssl3t64 8019 · libsystemd-shared 6946 · libpython3.13-minimal 5468 · openresty 5386
libglib2.0-0t64 4987 · rsyslog 3721 · libapt-pkg7.0 3643 · libgnutls30t64 3623
libopus0 3422 · libpam-modules 3055 · libstdc++6 3022 · libunistring5 2128 · libp11-kit0 2062
libsdl2-2.0-0 2054 · openresty-pcre2 2008 · libxml2 1891 · libsqlite3-0 1854 · libx11-6 1689
libglvnd0 1565 · libsamplerate0 1506 · libmm-glib0 1481 · libharfbuzz0b 1350 · libsystemd0 1276
libasound2t64 1269 · libelf1t64 1244 · libkrb5-3 1166 · libpulse0 1109 · libgl1 1085
libcurl3t64-gnutls 1022 · libcurl4t64 1017 · libfreetype6 972 · libbrotli1 929 · libgmp10 846
python3-gi 836 · python3-apt 774 · libtiff6 754 · libzstd1 748 · libpam-systemd 741
libvorbisenc2 726 · libpcre2-8-0 722 · libtinfo6 673 · libnl-route-3-200 665 · libmount1 653
libsndfile1 615 · libldap2 576 · libmp3lame0 572 · libdevmapper1.02.1 565 · liblerc4 552
libnettle8t64 543 · libblkid1 518 · libhogweed6t64 507 · python3-dbus 506 · libwebp7 503
libdbus-1-3 489 · libbpf1 488 · libgssapi-krb5-2 487 · libjpeg62-turbo 478 · libpng16-16t64 477
libssh2-1t64 473 · libexpat1 451 · libflac14 447 · libidn2-0 442 · libegl-mesa0 438
liblzma5 435 · libudev1 405 · libngtcp2-16 363 · libx11-xcb1 358 · libgomp1 352
libgirepository-1.0-1 350 · libmpg123-0t64 349 · libxkbcommon0 345 · libbluetooth3 336
libxcb1 329 · libgpiod3 329 · libedit2 306 · libtirpc3t64 304 · libpam0g 295 · libselinux1 289
libnss-myhostname 282 · libk5crypto3 278 · libbsd0 262 · libnl-3-200 236 · libnghttp3-9 233
libnghttp2-14 229 · libcrypt1 227 · libgraphite2-3 223 · libaudit1 222 · libvorbis0a 220
libglx0 219 · libseccomp2 217 · liblz4-1 217 · libxcb-randr0 193 · python3-libgpiod 186
libxcb-xfixes0 184 · libgbm1 184 · libwebpdemux2 183 · libsharpyuv0 183 · libxcb-sync1 182
libxext6 181 · libxcb-dri3-0 181 · libpcsclite1 181 · zlib1g 180 · libxcb-present0 180
libsasl2-2 180 · libxcb-shm0 179 · openresty-zlib 178 · libkmod2 168 · libdrm2 168
libtasn1-6 167 · libapparmor1 163 · libsdl2-image-2.0-0 161 · libegl1 160 · libcap2 160
librtmp1 156 · libpsl5t64 156 · libkrb5support0 154 · libcap-ng0 154 · libwayland-server0 152
libgcc-s1 148 · libdeflate0 146 · libxi6 135 · libwrap0 130 · libuuid1 126 · libcom-err2 112
libjansson4 108 · libxrandr2 105 · libngtcp2-crypto-gnutls8 104 · libmd0 102 · libacl1 102
libxcursor1 101 · libqrencode4 101 · libdrm-amdgpu1 101 · libxdmcp6 99 · libjbig0 97
libsensors5 96 · libxfixes3 95 · libwayland-cursor0 95 · libxss1 94 · libxau6 94
libnl-genl-3-200 93 · libxrender1 92 · libsdl2-ttf-2.0-0 92 · libffi8 92 · libfastjson4 92
libbz2-1.0 92 · libogg0 90 · libxxhash0 88 · libxshmfence1 88 · libwayland-client0 86
libndp0 86 · libdecor-0-0 86 · libteamdctl0 85 · libkeyutils1 85 · libestr0 83 · libasyncns0 83
libwayland-egl1 82 · libatomic1 81
```

注：`libxml2`/`libsqlite3`/`python3-*`/`rsyslog`/`network-manager`/`openresty-*` 这些是"盒子自身的服务"
需要的（lite 的 HTTP、微信守护、面板），不是桌面图形栈。**做 LFS 时可先只保图形+音频+输入那一半（≈80 MB）**。

### 绝对不能删的（闭源二进制卡死的符号版本）
- **glibc（libc6 23.2M）** —— 微信/微信相关闭源 .so、/opt 下预编译二进制都钉在 Debian trixie 的
  glibc 符号版本上。换自建 glibc 必须同版本（2.41+）且开同 ABI，否则 `symbol not found` 直接跑不起来。
- `libstdc++6`、`libgcc-s1`、`libasound2t64`、`libpulse0`、`libsdl2-2.0-0`（播放器/ffmpeg 用）。
- `libEGL.so.1` / `libGLESv2.so.2` / `libgbm.so.1`（wlroots 链接期需要，≈10M，不是大头）。
  **注**：glvnd/egl 的 mesa 实现（`libegl-mesa0`、`libgl1`、`libgallium`）在 §4 之后不再被加载，
  但 wlroots 的 DT_NEEDED 仍然写着 libEGL/libGLESv2，所以**保留 stub/glvnd 顶层，不保留 gallium+llvm**。

## 4 关键实测：砍掉 Mesa/LLVM（178 MB）—— 2026-12-18

`libllvm19` 117.6 + `mesa-libgallium` 33.4 + `libz3-4` 25.7 = **176.7 MB**，加上 `dri/swrast_dri.so`
是整棵 `llvmpipe` 链。**做法：两个开关，代码已改并提交（commit `a4ebefb`，`desktop/config.lua`）**

```
sway:    WLR_RENDERER=pixman          # wlroots 纯 CPU 渲染器，不碰 EGL/gallium
chromium: --use-angle=swiftshader     # 用 chromium 自带 libvk_swiftshader.so（27M）
```

A/B 实测（同口径：`open.浏览器` → CDP 就绪 / 首页静置 10s 的 sway+chromium CPU / 抓屏 md5）：

| 指标 | 基线（swrast→libgallium→libLLVM） | 改动（pixman + SwiftShader） |
|---|---|---|
| CDP 就绪 | 5267 ms | **3680 ms** |
| 首页静置 10s CPU | 317 ticks | **197 ticks（-38%）** |
| sway maps 里 dri/gallium/LLVM | 8 处 | **0 处** |
| chromium 渲染 | 系统 Mesa | 自带 `libvk_swiftshader.so` |
| 首页抓屏 md5 | de39687d | de39687d（逐字节一致） |
| 导航回归 | — | RIGHT/RIGHT/LEFT/LEFT：`focus_idx` 0→1→2→1→0，换页后 md5 → a59edbf9 |

**结论：留。** 换 pixman 之后 CPU 反而降 38%（单线程 pixman 比 llvmpipe 的 JIT+内存更省），
所以"软渲染一定更慢"的直觉在这颗 H618 上不成立。

### 相关的老坑（别踩回去）
- **`--disable-gpu-compositing` 必须留**（12-13 实测）：GPU 合成提交带 modifier 的 dmabuf，
  sway 的 DRM 后端 import 不进 scanout（`Failed to import buffer for scan-out` 累计 2556 次），
  表现就是"按左却选中右边"、屏幕永远落后一格。关掉合成后失败降到个位数。
- **别退到 `--disable-gpu`**：那连栅格也丢，翻页更慢。
- sway 不再用 cage（cage 0.1.4 不实现 wlroots 的 buffer_age，焦点框会逐帧残留）。

## 5 应用侧（不属系统，按需增减）

`/opt` 分项：

| 目录 | M | 说明 |
|---|---|---|
| `/opt/models` | 688 | 语音/OCR 模型：sensevoice 229 · sherpa 139 · piper 121 · stream 97 · whisper 88 · ocr 15 |
| `/opt/wechat` | 372 | 微信（+ `/root/xwechat_files` 130 数据） |
| `/opt/reader` | 180 | 阅读器（EPUB/TXT） |
| `/opt/whisper` | 61 | ASR 推理器 |
| `/opt/desktop` | 61 | 桌面主进程（Lua）+ bin + deploy |
| `/opt/ffmpeg-hw` | 44 | 硬解 ffmpeg（vdec） |
| `/opt/mihomo` | 42 | 代理（atlas/mihomo） |
| `/opt/drm` | 21 | drm 工具（grabplane/glselftest…） |
| `/opt/lite` | 17 | lite 本体 |
| `/opt/remote` `/opt/tetris` `/opt/player` `/opt/keybord` `/opt/hello` `/opt/game` `/opt/dist` `/opt/atlas` | ~9 | |
| `/usr/lib/chromium` | 379 | 二进制 295 + libvk_swiftshader 27 + VkLayer 21 + resources.pak 20 + icudtl 11 |
| `/opt/player` 之外播放器 | — | `music.sh` + mpv + `/opt/player/music.m3u`（433 首 FLAC 在 NAS） |

## 6 做 LFS 时要自己起的服务（123 现 29 个 running unit）

现在真在跑的（`systemctl list-units --state=running`）：

```
asrd  chrony  cron  dbus  desktop  keybd  lite-serve  NetworkManager  nfs-blkmap  ocrd
openresty  rpcbind  rsyslog  seatd  ssh  systemd-journald  systemd-logind
systemd-resolved  systemd-udevd  ttsd  unattended-upgrades  vfdd  vmoused  vnstat
watchdog  wpa_supplicant  wx-detect  serial-getty@ttyS0  user@0
```

enabled 但**不是功能必需**（LFS 里可以直接不要）：apt-daily*.timer、dpkg-db-backup、
e2scrub*、unattended-upgrades、man-db.timer、logrotate、vnstat、rsyslog、
fake-hwclock*、pstore、rpcbind/nfs-blkmap（NAS 走 WebDAV 时才要）、openvpn。

**功能必需的最小集合（LFS 开机的目标清单）**：
内核+模块 → systemd(或替代) → dbus → systemd-udevd → logind → NetworkManager 或自写网络 →
seatd（sway 要 DRM/input 会话）→ ssh → 桌面五层：keybd（evdev 独占）、desktop（Lua 主进程）、
vmoused、lite-serve、openresty（面板 HTTP）、wx-detect/wx-bridge（微信守护）、asrd/ocrd/ttsd（语音 OCR）→
vdec/ffmpeg-hw（硬解）。

## 7 从零建的顺序（下次照着走）

1. **先把数字再量一遍**：§2 的四步命令，确认 161 包 / 164 MB 没变。
2. **保留现有内核与启动链**：`/boot/Image`（53M，7.2.12-x98，单槽，`boot.cmd` 写死无菜单）+
   `/usr/lib/modules`（已裁到 28 个 ko / 3M）+ 固件裁剪（只留 brcm/rkwifi/realtek/rtw88/mediatek-wifi
   ≈35M，砍 qcom 325 + ath10/11/12k 73）。**不要重刷 u-boot**（单槽没有回滚）。
3. **userland 从 glibc 起**（版本与 Debian trixie 对齐，见 §3 说明）→ 编译器可选（盒上只跑二进制，
   可以不带 gcc，LFS 的"编译在宿主、安装到盒子"交叉方式）→ coreutils/busybox →
   systemd（或 tinylibc 方案：**注意 udev/logind 是 sway/seatd/dbus 的前提**）。
4. **图图形栈最小集**：libdrm + libinput + wayland + wlroots(sway) + 座位 seatd + libEGL/libGLESv2/libgbm
   顶层 + pixman（**不带 gallium/llvm**）。参考 §4 的两个开关。
5. **音频**：alsa-lib + pulse-client（USB 声卡/ALSA 直出两条路都在用）。
6. **应用**：直接搬 `/opt/*` 与 `/usr/lib/chromium`（应用不改），配 unit 文件。
7. **验收项**（和以前一样，只验这几条）：
   - `uname -r` = 7.2.12-x98
   - 桌面起来，遥控器 RIGHT/LEFT 焦点随键变化（§4 的 focus_idx 方法）
   - 浏览器首页抓屏 md5 与基线一致（de39687d = 当前的首页布局）
   - 播放 4K 视频不转码（vdec 硬解）
   - 微信能登、能收发（glibc 符号版本在这步暴露）
   - 语音/OCR 两个模型能出结果
   - `/dev/dri/card0` 与 `/dev/input/event*` 都绑好

## 8 风险与反对意见（先写在这，省得下次争论）

- **别把文档里的记录值当验收标准**：155 包/1.4G 之类的旧读数是"当时那次构建"的结果，
  不是"必须达到"。以 §2 重算的当下读数为准。
- **"功能一点不丢"的最小是 ≈2.3G**，不是 450M；450M 是"系统(不含 /opt 应用与 models)"。
- **省下来的 3.8G 里 2.95G 是系统侧闲置**（740 个无关 deb、别人的固件 550M、locale/doc/ibus/vim 700M、
  apt 缓存 92M），**应用侧砍不动**（models/微信/浏览器是功能本体）。
- **性能不是"从零建就更好"**：这轮唯一确定的性能收益来自 §4 的渲染器切换（-38% CPU），
  与"是不是 LFS"无关。做 LFS 前先把这个问题想清楚：目标是**省磁盘 + 少依赖**，不是提性能。
- **盒子只有 14.6G eMMC、单槽 /boot**：任何系统级改动都没法"换个分区试试"，必须先备份 Image 与
  rootfs 关键目录到 NAS，或先在一张 SD 卡上跑通。

## 9 相关文档

- 内核裁剪：`docs/trim.md` · 内核从零编/装/回滚：`x98h.md` §9
- 装机/验收流程：`docs/build.md` · 缺件与部署：`arm64fix.md` · 交叉编译：`arm64_build.md`
- 盒子操作手册（socket/截屏/坑）：`docs/x98h-AGENTS.md` · 盒上新增 app：`docs/x98h-newapp.md`
- 本次 A/B 的提交：`a4ebefb desktop: sway 用 pixman、chromium 用自带 SwiftShader，砍掉系统 Mesa/LLVM 依赖`

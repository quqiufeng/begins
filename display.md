# 显示分辨率自动适配（EDID 池 + 运行期切换）

屏幕分辨率由**内核的参数 `drm.edid_firmware=` 喂进去的 EDID** 决定。盒子这边 HDMI
DDC 两条 i2c 都读不到真实 EDID（123/X98H 实测：`/dev/i2c-0` errno 6、`/dev/i2c-1` errno 5），
内核只能拿内置兜底表（1024x768/800x600/640x480）—— 这就是本方案要解决的问题。

以前这套只在 121（X96Max）上手工做过（`X96max.md` §22.2.1 + 仓库根 `vmode` 脚本），
假设的是 `uEnv.txt` + `/lib/firmware/edid/active.bin` + `/var/lib/vmode` + initramfs hook 改
`active.bin`。**123 上这些全都不存在**（用 `/boot/armbianEnv.txt`、没有 `active.bin`、
没有 `/var/lib/vmode`），照抄跑不起来。2026-12-17 重做成**不依赖 uEnv/initrd 重建**的路子。

## 组成

| 位置 | 作用 |
|---|---|
| `edid-pool/pool/*.bin` | 24 个主流 PC 显示器/电视分辨率 EDID，文件名即模式（`1920x1080@60.bin`、`2560x1440@60.bin`、`3840x2160@60.bin` …） |
| `edid-pool/edid_tool.py` | parse / show / mkdtd / fix_cs，检查/造假 EDID |
| `edid-pool/mk-pool.py` | 从基准 EDID 派生同系列分辨率文件 |
| `desktop/deploy/display-adapt` | 开机（`Before=desktop.service`）与 timer 每 120s 跑的适配脚本 |
| `hevcdec/drmsetmode.c` | `drm-setmode`：`--list` 列模式 / `<1920x1080>` legacy `drmModeSetCrtc` + dumb fb 切模式 |
| `/etc/display-mode.conf` | 一行目标模式，如 `2560x1440@60`；缺省 `1920x1080@60`（PC 显示器/电视都认的公共底线） |
| `/lib/firmware/edid/pool/` | 盒上的池（由部署脚本从 `edid-pool/pool/` 整目录推） |

池覆盖：640x480/800x600/1024x600/1024x768/1152x864/1280x720/1280x768/1280x800/
1280x1024/1360x768/1366x768/1400x1050/1440x900/1600x900/1600x1200/1680x1050/
1920x1080@{24,50,60}/1920x1200/2560x1440@60/3840x2160@{30,50,60}。

## 开机流程（display-adapt）

单元：`display-adapt.service`（`Before=desktop.service`，oneshot）+ `display-adapt.timer`
（`OnBootSec=45s`、`OnUnitActiveSec=120s`）。日志 `/run/display-adapt.log`。

1. 先清掉 `edid_firmware` 覆盖（写 NUL 字节），`off→on` 重探连接器：
   - sysfs `edid` ≥ 128 字节 = **DDC 读得到真实 EDID** → 屏自己说了算，不用池；
   - `edid` 0 字节 = DDC 读不到 → 走第 2 步。
   **判据必须看 `edid` 字节数，不能看 `modes` 非空**：DDC 失败时 `modes` 里仍有
   1024x768/800x600/640x480（内核兜底表），按旧判据会误判成「真实 EDID 可用」。
2. DDC 读不到 → 读 `/etc/display-mode.conf` 取 `edid/pool/<WxH@R>.bin`，写
   `edid_firmware=HDMI-A-1:edid/pool/<...>`，`off→on` 重新 probe。
3. 取 `drm-setmode --list` 的 `[preferred]`，与 `/sys/kernel/debug/dri/*/state` 的
   `mode:` 比：一致就不动；不一致 → `touch /run/desktop-hold`（挡 resident-heal 每 10s
   抢 master）+ 停 desktop + `drm-setmode <pref>` + `systemctl --no-block start desktop`
   + `rm /run/desktop-hold`。
4. 播放器在跑（`v4l2hevc-aarch64`/`mpv`）时直接跳过，别抢 DRM master。

## 两个实测的坑（拿时间换的，别绕）

- **只写 `"on"` 不会重读 EDID**：连接器本来就 on，内核不 probe，模式表还是旧的。
  必须 `off` → `on`（走一遍断开/重连）才会重新 `request_firmware`。
- **清空 `edid_firmware` 要写 NUL 字节**（`printf '\0'`）：写 `"0"`/`"\n"` 会被
  `param_set_copystring` 当固件名，probe 时报
  `Requesting EDID firmware "0" failed (err=-2)` 刷屏。
- **cmdline `video=HDMI-A-1:2560x1440@60e` 会把该模式注入连接器模式表**：即使 EDID
  只有 1080p，`modes` 里仍会多出 2560x1440，桌面（`desktop/config.lua` 按面积挑）又
  挑回 1440p。已从 123 的 `/boot/armbianEnv.txt` 删掉 `video=`，分辨率交给 EDID 决定。
- 切模式时若 `SetCrtc` 报 `Permission denied`：是别的进程握着 `/dev/dri/card0`
  （mpv / 播放器 / 桌面），先停掉它。

## 第三个坑：fb0 停在 1024x768 → 壁纸糊/变形（已根治）

现象：CRTC 明明 2560x1440，屏幕上的壁纸（桌面空档、`fbwall` 铺的那张）却糊、
还被非等比拉伸。`fbset` 看 `/dev/fb0` 是 `1024x768`（虚拟高 2304），
`FBIOPUT_VSCREENINFO` 改它返回 `EINVAL`。

链条（读内核源码得到的，别猜）：

1. `drm_edid_read_ddc()`（`drivers/gpu/drm/drm_edid.c`）在
   `connector->force == DRM_FORCE_UNSPECIFIED` 时**先 `drm_probe_ddc()`**，
   探不到就直接 `return NULL` —— **根本走不到 `drm_edid_load_firmware()`**。
   123 的 DDC 两条 i2c 都读不到（errno6 / errno5），`drm.edid_firmware=` 白给。
2. 于是 1.3s 连接器注册时模式表是空的：`sun4i-drm: [drm] Cannot find any crtc or sizes`。
   DRM fbdev 模拟落到兜底 1024x768 建 fb0。
3. 之后 `display-adapt` 把 CRTC 切到 2560x1440，fb0 **不会**跟着变大
   （`drm_fb_helper_hotplug_event` 只按现有 fb 尺寸 probe，永不重建 fb），
   1024x768 的图被扫描放大 2.5 倍 → 糊 + 变形。

根治：**开机 sysinit 阶段把 `card*-HDMI-A-*/status` 写 `on`**（`DRM_FORCE_ON`）。
force 一旦非 UNSPECIFIED，`drm_edid_read_ddc()` 跳过 DDC 探测，直接用
`drm.edid_firmware` 的 EDID → fb0 一开始就是 2560x1440，`wallpaper.bgra`
与 fb0 首屏 md5 逐字节相等（真 1:1，没有放大）。

- 落地点：`desktop/deploy/hdmi-force-on.sh` + `hdmi-force-on.service`
  （`WantedBy=sysinit.target`，`ConditionPathExists=!/sys/class/graphics/fb0`，
  enable 由 `deploy-opt.sh` 的 `ensure_units` 负责）。
- **别用 udev 规则**：连接器 1.3s 就注册完了，systemd-udevd ~5s 才起；
  `systemd-udev-trigger` 的冷插重放实测**没**把 add 事件送到这条规则上
  （脚本一次都没跑，`udevadm trigger --action=add --sysname-match=...` 手动来才跑）。
- 脚本自带 `[ -e /sys/class/graphics/fb0 ] && exit 0` 守卫：fb0 已在就 no-op，
  免得和 `display-adapt` 的 `off` → `on` 重探抢 `force`。
- side effect：force=ON 后 `status` 恒为 `connected`，`modes` 只有固件 EDID 的
  14 项（不是 DDC 真读到的 41 项）；`display-adapt` 换模式走的是
  `/lib/firmware/edid/pool/`，不受影响。
- `fbwall` 的预补偿（把 fb 像素当屏幕采样点）在这种环境下会自动退化：
  fb0 == CRTC == 源三者一致时走整块直拷，不再拉伸。

## 123（X98H）现场

- `/boot/armbianEnv.txt`：`extraargs=rw rootwait cma=512M drm.edid_firmware=HDMI-A-1:edid/benq-qhd.bin plymouth.enable=0`
- `/etc/display-mode.conf`：`2560x1440@60`
- `/lib/firmware/edid/pool/` 24 个文件；`/usr/local/bin/display-adapt`、`/usr/local/bin/drm-setmode`
- `display-adapt.service`、`display-adapt.timer` 已 enable；desktop 由 resident-heal 兜底

实测（2026-12-17）：

| 动作 | 结果 |
|---|---|
| 开机走 `edid_firmware=benq-qhd.bin` | 2560x1440@60，desktop active |
| 清覆盖后重探 | 有时真读到 256 字节 / 41 模式（首选 2560x1440@60）；读不到时 edid=0 落池 |
| `display-mode.conf`=`1920x1080@60` + 跑 display-adapt | 挂 `pool/1920x1080@60.bin`（128B/1 模式）→ `drm-setmode` 切到 **1920x1080@60**，desktop active，截图正常 |
| 改回 `2560x1440@60` | 真实 EDID 41 模式 → 切回 **2560x1440@60**，desktop active |

## 换一台盒子怎么用

```bash
# 目标分辨率：写一行到盒上 /etc/display-mode.conf（缺省 1920x1080@60）
ssh root@<box> 'echo 2560x1440@60 > /etc/display-mode.conf'
ssh root@<box> 'systemctl restart display-adapt.service'   # 或直接 /usr/local/bin/display-adapt 5
cat /run/display-adapt.log; drm-setmode --list             # 看 [preferred]/[current]
```

部署：`tools/deploy-opt.sh` 的 `ensure_drmsetmode` 会交叉编译 `hevcdec/drmsetmode.c`
→ `/usr/local/bin/drm-setmode`，把 `edid-pool/pool/` 整目录推到 `/lib/firmware/edid/pool/`，
缺 `/etc/display-mode.conf` 时补 `1920x1080@60`
（`make -C hevcdec drmmode CROSS=1` 单独编也行）。

## 与旧方案（`vmode` / X96max.md §22.2.1）的关系

`vmode` 是第一版，走「`uEnv.txt` 改 `drm.edid_firmware` → initramfs hook 把 `active.bin` 拷成
EDID 名 → 重建 initrd → 重启」。运行时不能改 EDID，所以它必须重启；而且依赖 uEnv +
initrd hook + `/var/lib/vmode`。新方案直接用内核**运行期参数** `edid_firmware`
（`drm_edid_load.c`：debugfs override 优先、其次 firmware，`off→on` 重探即重新
`request_firmware`），不重建 initrd、不动 bootloader，只重启桌面即可。`vmode` 保留作
历史参考，123 上不再需要。

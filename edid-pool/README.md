# EDID 分辨率池（主流 PC 显示器 / 电视）

盒子（123/X98H 实测）HDMI DDC 两条 i2c 都读不到真实 EDID，内核只能用内置兜底
1024x768 表。要让屏出对的分辨率，只能靠 `drm.edid_firmware=` 强制喂一份 EDID。

## 目录

- `pool/` —— 规范命名的 EDID 文件，部署到盒上 `/lib/firmware/edid/pool/`，
  文件名即模式：`1920x1080@60.bin`、`2560x1440@60.bin`、`3840x2160@30.bin` …
  （24 个，覆盖 640x480 ~ 3840x2160，含 24/50/60、720p/768p/900p/1050p/1200p/1440p/2160p）
- `edid_tool.py` —— parse / show / mkdtd / fix_cs，用来检查/造假 EDID
- `mk-pool.py` —— 从一个基准 EDID 派生同系列分辨率文件
- `benq-pd2500q.bin`（123 的屏）、`x96-*.bin`（121 的屏）—— 原机抓的原始 EDID

## 运行期怎么选

`/etc/display-mode.conf` 一行，如 `2560x1440@60`（缺省 `1920x1080@60`）。
`display-adapt`（开机 `Before=desktop.service`，之后 timer 每 120s 复查）：

1. 先清掉 `edid_firmware` 覆盖，`off→on` 重探；
   - `edid` 字节数 ≥128 = **DDC 读得到真实 EDID** → 屏自己说了算，不用池
   - `edid` 0 字节 = DDC 读不到（此时 modes 里 1024x768/800x600 只是内核兜底表，
     判据看 `edid` 字节数，不能看 modes 非空）
2. DDC 读不到 → 按 `/etc/display-mode.conf` 取 `edid/pool/<WxH@R>.bin`，
   写 `edid_firmware=HDMI-A-1:edid/pool/<...>`，`off→on` 重新 probe
3. 首选模式 ≠ 当前 CRTC 模式 → 停桌面、`drm-setmode <pref>`、起桌面

## 两个实测的坑

- **写 `"on"` 不重读 EDID**：连接器本来就 on，内核不 probe，模式表还是旧的；
  必须 `off` → `on`（走一遍断开/重连）才会重新 `request_firmware`。
- **清空 `edid_firmware` 要写 NUL 字节**（`printf '\0'`）：写 `"0"`/`"\n"` 会被
  `param_set_copystring` 当固件名，probe 时报 `Requesting EDID firmware "0" failed`。
- 内核命令行 `video=HDMI-A-1:2560x1440@60e` 会把该模式**注入连接器模式表**
  （即使 EDID 只有 1080p，`modes` 里仍排在第二位，桌面按面积挑又会挑到它）——
  已从 123 的 `/boot/armbianEnv.txt` 删掉，交给 EDID 决定。

## 部署

`tools/deploy-opt.sh` 的 `ensure_drmsetmode` 会：交叉编译 `hevcdec/drmsetmode.c`
→ `/usr/local/bin/drm-setmode`，把 `edid-pool/pool/` 整目录推到
`/lib/firmware/edid/pool/`，缺 `/etc/display-mode.conf` 时补 `1920x1080@60`。

# AGENTS.md — kernel 工作区入口（lite 每轮自动注入这份）

`lua/core/prompt.lua:26` 只认 `cwd/AGENTS.md`、`cwd/CLAUDE.md`、`cwd/.lite/instructions.md`，**上限 16000 字节，
超出静默截尾**。所以作战手册 `docs/x98h-AGENTS.md`（19264 字节）没有直接当本文件用——尾巴 §8「干活顺序」
正好会被切掉。本文件只放「不读就踩坑」的规矩和索引，细节一律去 `docs/x98h-AGENTS.md`。

## 0 知识来源与冲突优先级

**代码 > gitlog > AGENTS.md > mem.bin**（来源 `~/.local/share/lite/AGENTS.md:190`）。冲突时**代码赢**，
顺手修注解。commit subject 做目录、body 记「为什么」。`mem.bin` 不是真相，只是缓存。

## 1 动手前必须查（本章是拿血换的）

**不可回退的动作**——编内核、换内核、动 `/boot`、改分辨率、改 `boot.cmd`/`uEnv.txt`、刷机、重装系统包——
动手前**先按顺序查完三样，再碰键盘**：

1. `git log --oneline -15` + 相关目录的提交 body（基线版本、config 快照、坑都在这儿）。
2. 本仓库对应章节：`x98h.md` §9（内核 7.2.12 从零编到装机）、`X96max.md`/`x96Kernel.md`（121）、
   `arm64fix.md`（arm64 缺件与部署）、`trim.md`（裁剪记录）。
3. `recall` 一次（关键词用机器名/内核版本/动作名）。

**只要盒子换了 SoC，也先去照抄别人的流程再看差在哪。** 换板子改变的是 dtb/config/board 目录，
**不改变「源码从 NAS 取、config 用树内 defconfig、单槽推 /boot、验 uname -r」这套流程**。

**反面教材（2026-12-05，125）**：只读了盒子的 `/etc/ophub-release`（`KERNEL_VERSION='6.18.37'`）就以为
必须跟着 ophub 6.18 基线，去 GitHub 拉 2.2G 的 `linux-6.18.y` 编了一夜，最后全删。仓库第 46 行一句话就是
答案：「**换内核**：在 `~/kernel/src/linux-7.2.12` 上用树内 `defconfig-h618-x98h`」。121 的出厂 `6.18.59-ophub`
也是**整套删掉换自编**——换基线是常规操作，不是禁区。`/etc/ophub-release` 是盒子在描述自己，**不是操作指南**。

## 2 四台机器（别串台）

| | 主机 | SoC / 内核 | 屏 |
|---|---|---|---|
| 123 | `root@192.168.1.123` X98H | H618 / `7.2.12-x98`（自编，`/boot` **单槽 Image**，`boot.cmd` 写死无菜单） | BenQ 2560x1440@60 |
| 121 | `root@192.168.1.121` X96Max | S905X2 / `7.2.12-x96-trim` | SONY 3840x2160 |
| 125 | `root@192.168.1.125` X88 Pro X3 | S905X3 sm1 / 出厂 `6.18.37-ophub` | BenQ（`uEnv.txt` 必须保留 `video=HDMI-A-1:1920x1080@60e`） |
| 129 | `root@192.168.1.129` **Painet P5**（原 128） | H618 / 出厂 `6.18.59-ophub`（eMMC，dtb `sun50i-h618-painet-p5.dtb`） | HDMI（不要写 `video=…@60e`） |

129 硬件速记（详见 `128-emmc-armbian.md` §1）：PMIC AXP313a(i2c 0-0036)、`eth@5020000` RGMII + RTL8211F(phy@1)、
eMMC 116.6G HS200、「WiFi 在 mmc1 且 dts 里 disabled（无 WiFi）」、蓝牙 brcm bcm43438-bt、Mali-G31 panfrost、
cedrus `/dev/video0`、HDMI 出声卡 card0、IR、CEC、4GB/4 核。树 `linux-7.2.12` 原本**没有** painet-p5 dts（已补，见 §9）。

125 注意：删掉 `uEnv.txt` 里的 `video=` → connector 假报 `disconnected`、`kmsdrm not available`；
强推 `2560x1440@60e` → meson 拒 `User-defined mode not supported`，退 1024x768。

## 3 常用索引

| 想知道 | 看 |
|---|---|
| 盒子作战手册（socket/截屏/坑） | `docs/x98h-AGENTS.md`（247 行 / 17.4KB，注入上限 `LITE_INSTRUCTIONS_CHARS=20000`，**刚好整份装下**，再加就可能被切） |
| 盒上新增一个 app（遥控/书架/socket/HTTP/部署五层） | `docs/x98h-newapp.md`（盒上 `/root/AGENTS-newapp.md`；**故意拆出** AGENTS.md，否则被 20000 截掉） |
| 浏览器自动化的调试口（CDP：爬虫/网页自动化测试/抓图抓请求） | `docs/x98h-newapp.md` **§9** |
| 驱动第三方 TUI（没有 connect 子命令、只有全屏菜单）：pty + luajit FFI | `docs/x98h-newapp.md` **§10** |
| OCR 模型版本（v5 优先/v4 回落）、换字典必看的 `cap` 坑 | `docs/x98h-newapp.md` **§13** |
| lite 自身怎么改 | `~/.local/share/lite/AGENTS.md` |
| 内核 7.2.12 从零编/装/回滚 | `x98h.md` §9（9.0 源码从 NAS、9.3 config、9.5 编译、9.6 安装、9.8 回滚） |
| **分辨率不对 → 请阅读 `display.md` 修复**（EDID 池 / display-adapt / drm-setmode / edid_firmware 的坑） | `display.md`（盒上 `/root/display.md`） |
| arm64 缺件/部署/装包 | `arm64fix.md` |
| 交叉编译与打包 | `arm64_build.md` |

**写 app 是硬规矩**：只要任务沾「在盒子上加/改一个 app」，动手前**必须 `read docs/x98h-newapp.md` 读全全文**
（盒上是 `/root/AGENTS-newapp.md`），**grep 几个关键词不算读过**。五层接入口、可抄的骨架
`desktop/sample/hello.lua`、黑屏判据都在里面。不读就会犯两类已经踩过的错：
把 `click "select.<名字>"` 当成「点开了」（它只移光标，真拉起要 `open.<名字>`），
以及「五层登记全对、屏全黑」时以为是层没接对，去改本来就正确的地方。

**读手册 = `read docs/x98h-AGENTS.md` 读全全文。`grep` 几个关键词不算读过**
（2026-12-05 教训：编 kernel 前只 grep 关键词，没读 §1/§9，也没 `git log`，白编一夜）。

## 4 用户口径（现行）

- **不做验证性测试，直接改**；**不提转码/降分辨率，4K 原样播**；**多 SoC 一份源码运行期判断**（禁 `#if MPLANE`）。
- **文档一律写本目录**；**讨厌备份**（别加 `.bak`）；**别乱扩范围**（越界会被 esc 打断）。
- 近期明确要求：**别再写部署文档，直接做功能验收**。
- **症状已被点明 → 先改代码再验证**：禁止先铺开取证（翻多个 /tmp 日志、反复 `swaymsg -t get_tree`、
  `sed` 读上千行注释）。定位用一次 `grep -n` 拿调用点，改动一般 ≤30 行，验证只 tail 一条关键日志 +
  一条实测命令。（`mem.bin` 是召回制，我不主动 recall 就看不到 —— 所以硬规矩写这里，每轮自动注入。）
- **lite 是单线程：任何可能跑 >20s 的命令一律 `bash background=true`（或 `timeout 20`）**，禁止前台
  阻塞。ssh 到盒子跑 `wx.lua a11y` 全树 dump、`luajit` 扫全树、编内核、ffmpeg 之类前台跑 = lite UI
  全程不读键盘鼠标，用户看到的就是「界面卡死、哪里都点不了」（2026-12-17 已犯两次，用户斥责）。
  查 123 用窄查询，别 dump 整棵树。
- **盒上跑的代码只能盒上改**：`/root/.local/share/lite/**`、`/opt/desktop/**` 这些是 123 上真在跑的，
  本机 `~/.local/share/lite` 只是镜像。**禁止 `scp` 本地文件覆盖盒上**（2026-12-17 犯过：为修 lite 面板
  空白直接 `scp serve.lua/session.lua` 盖过去，用户斥责）。要改就 `ssh 123` 上改（先 `md5sum` 对账、
  改动前 diff、改完 `luajit -bl` 验语法）；本机同步过来前必须先 diff，确认只差自己那几行。

## 5 永不入库（已经犯过，别再犯）

**任何「能直接冒充身份/登录态」的东西都不进 git**，一次都不行：

- **cookie / 会话票**：`cookies/<站>.lua`、`*cookies*.lua`、`Cookies` SQLite、CDP 导出。
  2026-12-13 我把 `tools/chrome3/cookies/{zh,dy,jb}.lua`（知乎 `z_c0`、抖音 `sessionid`、
  jable `kt_member`）当「随脚本走的快照」提交并推了，只能 `filter-repo` 清历史 + force-push。
  导出只落目标机 `/root/<站>cookies.lua`（600），仓库只放**代码**（`export_cookies.lua`/`inject.lua`）。
- **`.env` / 口令 / API key / 私钥 / token**：仓库里只能出现**变量名**，值永远在盒上。
  提交前看 `git diff --cached`，不只看 `git status`。
- **判据**：这个文件泄露 = 别人能登进你的账号吗？能 → 不进库。
- **已经进过的**：告诉用户「已泄露，去站点退出所有设备让票失效」——改写历史不回收已经拉走的副本。

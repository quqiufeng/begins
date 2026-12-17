# LuaJIT FFI 获取屏幕分辨率

## 结论

当前显示器 **2560x1440**。读一行 sysfs 即可：

```sh
head -1 /sys/class/drm/card0-HDMI-A-1/modes   # 2560x1440
```

## LuaJIT FFI 实现

```lua
local ffi = require("ffi")
ffi.cdef[[ int open(const char *path, int flags, ...);
           long read(int fd, void *buf, unsigned long n);
           int close(int fd); ]]

local function screen_size()
  for _, card in ipairs{"card0","card1","card2"} do
    for _, conn in ipairs{"HDMI-A-1","HDMI-A-2","DP-1","DP-2","DP-3","DSI-1","Virtual-1"} do
      local fd = ffi.C.open("/sys/class/drm/" .. card .. "-" .. conn .. "/modes", 0)  -- O_RDONLY
      if fd >= 0 then
        local buf = ffi.new("char[64]")
        local n = ffi.C.read(fd, buf, 63)
        ffi.C.close(fd)
        if n > 0 then
          local w, h = ffi.string(buf, n):match("(%d+)x(%d+)")
          if w then return tonumber(w), tonumber(h), card .. "-" .. conn end
        end
      end
    end
  end
end

print(screen_size())   --> 2560  1440  card0-HDMI-A-1
```

## 原理

显示器 EDID → 内核解析出模式表 → 挂在 connector 的 `/sys/class/drm/<card>-<conn>/modes`，
每行一个模式，**第一行是首选（native）模式**。

## 要点

- `ffi.C.open/read/close` 直接走 syscall，不起子进程、不用 `io.popen`。
- `fd < 0` 或 `n == 0` 表示该 connector 无屏（`disconnected`，modes 为空）→ 必须跳过。
- `ffi.string(buf, n)` 一定要带长度，否则会一直读到 `\0`。
- `status` 文件可确认是否插着屏：`/sys/class/drm/card0-HDMI-A-1/status` → `connected`。
- 这是「显示器首选模式」，不是「当前正在扫出的模式」。合成器里要后者就问合成器：
  `swaymsg -t get_outputs` → `current_mode`。

# 2. 微信 + lite 共用同一个 sway：左微信、右 lite，各半屏

## 2.1 形态

点桌面「微信」→ `widget` 走 `config.lua:433` 拉起 **一个 sway 会话**（不是两个 app），会话里固定两栏：

```
┌───────────────────────────┬───────────────────────────┐
│  wechat (wayland 原生)     │  foot --app-id=lite       │
│  app_id=wechat            │  └─ lite attach --port 8765│
│  move left                │  move right               │
└───────────────────────────┴───────────────────────────┘
          1280 x 1440                   1280 x 1440
```

- 合成器：`sway -c /opt/desktop/wechat.conf`（`runuser -u box`，`WLR_XWAYLAND=/bin/true`）
- 左栏 = 微信本体，右栏 = **foot 终端**跑 lite（`lite-pane.sh` 由 `lite-pane.service` 以 root 起，
  因为 lite 的代码/模型/记忆都在 root 家目录，box 读不了）
- 「共用一个 foot」的准确含义：**共用一个 sway 会话**，foot 只是右栏那个窗口；
  lite 不另开终端，`foot -e lite attach` 就是它的宿主。

## 2.2 布局怎么定死的（`wechat.conf`）

```conf
output HDMI-A-1 position 0 0 bg ... fill
default_orientation horizontal
workspace_layout default
default_border none
hide_edge_borders both
xwayland disable
# 不建 bar —— bar 会吃掉顶部 33px，工作区变 y=33 h=1407
for_window [app_id="wechat" title="^(微信|Weixin)$"] floating disable, border none, move left
for_window [app_id="lite"]   border none,              move right
```

关键三条：

0. **`title="^(微信|Weixin)$"`（不能只写 `^微信$`）**：主界面标题随 locale 变——123 是
   `LANG=en_US.UTF-8`，标题报 `Weixin`；中文 locale 下才是 `微信`。只匹配中文名时规则不生效，
   微信落回 `floating enable`（上一条 `app_id=wechat`）里**浮成 2560x1440 盖住右栏**，
   观感是「lite 侧栏不见了、微信满屏」（2026-12-17 实测复现并修）。
1. **`floating disable`（微信）**：微信登录页是 dialog 类窗口，sway 默认把 dialog 弹成 floating
   （实测就是 280x380 悬在 1130,530）。不显式按平铺接管，左栏根本不存在。
2. **`default_orientation horizontal` + `workspace 1`**：工作区在任何窗口 map 之前就是横向两格，
   所以窗口进来只是「往格子里填」，不会出现「先独占整屏再被劈开」那一帧。
3. **不建 bar**：`bar { mode invisible }` 在 reload 后 swaybar 照样占 33px。

## 2.3 左栏微信「全屏」时的窗体尺寸

平铺下 2 个子节点 → 必然 50/50，与入树顺序无关（`for_window` 的 `move left/right` 只决定谁在哪边）。

```
屏幕（output 实际 rect）      2560 x 1440
- 无 bar                         - 0
- 无边框（border none）           - 0
- 无 gap（未配 gaps）             - 0
────────────────────────────────────────
每栏 = 2560 / 2  x  1440 / 1  =  1280 x 1440
```

所以：

| | 值 |
|---|---|
| 微信窗体外框 | **1280 x 1440**，左上角 **(0, 0)** |
| lite/foot 窗体外框 | **1280 x 1440**，左上角 **(1280, 0)** |

**通用算式**（换屏不换逻辑，121 的 3840x2160 同样适用）：

```lua
local W, H = screen_w, screen_h          -- 见 §1
local pane_w = math.floor(W / 2)
local pane_h = H                          -- 不建 bar 就是整高
-- 微信: x=0, y=0, w=pane_w, h=pane_h
-- lite: x=pane_w, y=0, w=W-pane_w, h=pane_h
```

`W` 为奇数时右栏吃余数（`W - pane_w`），别让两栏都向下取整留 1px 黑缝。

## 2.4 客户端内部尺寸 ≠ 窗体外框

微信是 wayland 原生、服务端装饰（sway 画边），所以 **外框 1280x1440 就是微信拿到的
`wl_surface` 尺寸**，没有额外的标题栏要减。登录页会在拿到这 1280x1440 之后**自己内部居中**
（实测卡片水平居中），所以「登录框看起来小」是微信自己画的，不是窗口被人为缩小了 ——
这也是当初删掉 `bin/wx-layout.lua` 那层 0.5s 轮询的原因：一摆位就变成「登进去之后界面自己没了」。

## 2.5 别踩的坑

- **别用 `for_window fullscreen`**：那条在 map 瞬间执行，此时客户端还没报出最终尺寸
  （登录页 280x380）→ 结果被摊成 2560x1440，二维码散在大画布上。
- **别用 floating + `move position 50 ppt`**：实测 sway 1.7 落成 wechat@(-500,-480) 280x380
  （跑到屏外），两栏直接废掉，只能回退平铺。
- **foot 必须在微信进树之后再起**：否则 foot 先 map 时是唯一窗口，sway 给它整屏，
  微信进来再平铺 → 观感是「lite 全屏闪一下跳到右栏」。`lite-pane.sh` 里轮询
  `swaymsg -t get_tree | grep '"app_id": "wechat"'` 解决。

# 3. 第二列：三列布局与固定坐标

## 3.1 三列各自的宽度

微信窗口按 §2 拿到 **1280x1440**（左半屏、无 bar 无边框）后，内部自己切成三列，
竖向分隔线在整屏上**只有 4 条**（连续扫 1320 行、跳变率 >55% 才算线）：

```
x = 1    窗框
x = 61   第一列 | 第二列
x = 416  第二列 | 第三列
x = 1279 窗框
```

| 列 | x 范围 | 宽度 | 性质 |
|---|---|---|---|
| 第一列 功能列表（头像/聊天/通讯录/收藏…） | 0 – 61 | **60** | **固定**，没有可拖的把手 |
| 第二列 会话列表（搜索框 + 会话行） | 62 – 415 | **357**（默认） | 可拉长；**最小 160** |
| 第三列 具体 1:1 聊天框 | 416 – 1280 | **862**（默认） | 吃剩余全部 |

**最小值实测**：抓住 x=418 那条竖线往左拖到 x=62 松手，分隔线停在 **221**，
即 `221 - 61 = 160`，微信自己夹住不再缩；此时三列变成 `60 / 160 / 1060`。
第一列在全程纹丝不动 → 它真是固定的。

换屏（如 121 的 3840x2160）用算式，别抄数字：

```lua
rail_w   = 60                    -- 固定
list_min = 160                   -- 微信夹死的下限
list_w   = clamp(list_w, list_min, W - rail_w - 200)  -- 第三列留个下限用
chat_w   = W - rail_w - list_w   -- 吃剩余，别让两栏都下取整留 1px 缝
```

## 3.2 搜索框：位置固定

搜索框不在窗口顶部，在**第二列**里，上面还有 44px 空白（放「+」和窗口按钮的那条带）。

| | 值（窗口坐标） |
|---|---|
| 矩形 | **x 74 – 366，y 44 – 69**（约 292 x 25） |
| 中心（点击点） | **x = 220，y = 56** |
| 底边 | y = 69，紧贴下一行 |
| 外框（含圆角描边） | **y 33 – 70**；白芯 44 – 69，上下各 11px 描边/阴影 |

**为什么固定**：它属于列头，不参与列表滚动，宽度只随第二列宽变化（左缩进固定 12px、
右侧给「+」留位）。所以横向别写死 220，要按当下列宽算：
`search_x = list_x0 + 12 + (list_w - 12 - 50) / 2`；y 永远 56。

## 3.3 文件传输助手置顶后：位置固定

「文件传输助手」只要被置顶（聊天里右键或列表置顶），**永远是列表第 1 行**，
即紧贴搜索框下方，与未读数、列表滚动位置、第三列在聊哪个会话**全都无关**。

| | 值（窗口坐标） |
|---|---|
| 行矩形 | **x 62 – 415，y 81 – 145** |
| 行高 | **65px**（81..145 共 65 行） |
| 中心（点击点） | **y = 113**；x 取第二列中心 |
| 搜索框底 → 行顶 间距 | **12px**（69 → 81），是固定 padding |

竖向上界证据：搜索框底 y=69/70、行顶 y=81、行底 y=145/146，三次独立扫描一致。

**2026-12-10 13:06 真机复核**（盒 125，1280x1440 窗口，grim 抓图后逐像素扫）：
搜索框外框 y 33–70、白芯 y 44–69、中心 (220,56)；第二列右边界竖线 x=416；
顶栏分隔线 y=79/80；高亮行 y 81–145（x=200 与 x=300 同色，整行填充），
行底 145，y=146 起回到底色 232,230,230。与上表逐项吻合。

**x 必须跟着列宽算**（拖动过第二列后重测：绿色高亮带仍是 81–145，只 x 变）：

```lua
local row1_y = 113                                  -- 恒等于: 搜索框底(69) + 12 + 65/2
local row1_x = list_x0 + math.floor(list_w / 2)      -- 默认 62 + 178 = 240
```

代码里 `wx.lua:1291` 的注释 `行 1「文件传输助手」框 y=88 h=51 → 中心 113` 与实测中心一致
（框高当年量小了几像素，中心是准的）。

## 3.4 固定位坐标常量（可直接抄）

上面两块都是**结构固定位**，1280x1440（左半屏、无 bar）下就是这组数：

```lua
-- 窗口内坐标；屏幕坐标 = win.x + 此值
RAIL_W   = 61                    -- 第一列右边界（固定，无可拖把手）
LIST_X0  = 62                    -- 第二列左边界
LIST_X1  = 415                   -- 第二列右边界；分隔竖线在 416
LIST_W   = LIST_X1 - LIST_X0 + 1 -- 默认 357，最小 160
SEARCH_X, SEARCH_Y = 220, 56      -- 搜索框中心（可点）
ROW1_Y   = 113                   -- 置顶首行中心 = 搜索框底(69) + 12 + 65/2
ROW_H    = 65                    -- 行高，恒等
ROW_Y    = function(n) return ROW1_Y + ROW_H * (n - 1) end  -- 第 n 行中心
CHAT_X0  = 416                   -- 第三列（聊天区）左边界
```

换屏 / 拖动过第二列时：**y 全部不变**（56 / 113 / 65 是列头+行高，与宽度无关），
只有 x 要按列宽算（`LIST_X0 + 12 + ...` 那条算式）。这就是「位置固定」的确切含义。

## 3.5 结论：不需要搜索，直接点第 1 行

因为这两块都是**结构固定位**，进会话的正确做法是**点第一行**，不要走搜索：

1. 点搜索框（220, 56）→ 输关键字 → 等下拉 → 点候选：**四处会错**
   （下拉位置随结果变、要清空输入框、英文名在本地一条都不命中只出互联网建议）。
2. 点第 1 行（列中心, 113）：**一次点击，零状态**，唯一前提是它被置顶。

所以 `wx.lua` 的 `open` 全文没有搜索路径，只有点第一行；全仓库还在点搜索框的
只剩校准脚本 `wx-calib.lua:392`（它天生要用搜索来反推 `first_hit`，是校准手段不是运行路径）。

# 4. 聊天界面：发送文件

发文件的整条路只有五步，**全程不点坐标以外的任何地方、不逐字符打字**：

```
点底栏第 3 个图标（文件夹）
  → 弹出 GTK 文件选择框
  → 把文件的「完整绝对路径」粘贴进输入框
  → 回车：选中该文件，对话框关闭，缩略图挂进草稿区
  → 再回车：发送
```

## 4.1 按钮位置：底栏从左数第 3 个图标

底栏在**聊天框（第三列）的底部**，图标行顺序（微信 4.1 实测）：

| 次序 | 图标 |
|---|---|
| 1 | 表情 |
| 2 | 收藏 |
| **3** | **文件夹 ← 发送文件就是它** |
| 4 | 剪刀（截图） |
| 5 | 麦克风 |

早先注释写「第 2 个是文件」，照它点第 2 簇点中的是**收藏**（2026-12-10 用户当场指出）。
图标次序随微信版本会变，所以代码是「先点第 3 个，对话框没起来就把其余图标挨个试一遍」
（跳过 1/2/3 之外按序，点错 ESC 收掉），正常路径仍是一次点击。

x/y **现行是固定常量**（`wx.lua:445` 的 `G` 表：`ICON_DY=32`、`ICON_X={446,481,518,553,603}`），
不再每次截图量：量一次要 grim 抓整窗，而画面静止时 sway 不提交新帧、screencopy 会卡在 poll
里等帧回调 —— 为一个恒定位置付这个代价没道理。
判据是**窗口还等于 wechat.conf 那一格**（`tb_ok()`：`|w - 屏宽/2| <= 8`，不写死 1280）就用常量，
被人手动挪过/拉过宽才退回 `toolbar()` 列投影实测（§4.4）。`wx.lua probe` 会把常量与实测逐项对比。

早先按校准表比例算过 `x=251`，那落在**会话列表**里，点下去是切会话，不是发文件。

**实测固定坐标见 §4.4**（1280x1440 下文件夹图标中心 = **518, 1408**）。

## 4.2 对话框：只认「能打字了」，不认「窗出现了」

文件选择框被 sway 平铺成 **853x1440**，和主窗口的等比缩放无关。

- **绝不点对话框里的坐标**：`dlg_name` 缩放后落在文件列表上，点空之后路径就进了聊天框，
  回车把路径当文字发出去（2026-12-10 真连发两条 `/tmp/gh-trending.png`）。
- 对话框起来时「文件名」输入框**自动带焦点且内容全选**，所以**直接粘贴整条路径**即可覆盖，
  不用 click、不用清空。**不逐字符打**：自动补全会抢焦点吃掉后半截，回车换来一扇不关的对话框。
- **粘贴时机**：「窗出现了」≠「Name 框拿到焦点了」。GTK 先画窗再给焦点，这期间粘进去的
  路径会被文件列表丢掉。0.45s 肯定不够、8s 肯定够（两头都实测过），中间靠重试兜住：
  每轮重新粘一遍（Name 框带全选，重复粘不会叠出两条路径）→ 回车 → 看窗关没关，
  实测重试间隔 **1.2s / 2.5s / 4.0s**。

## 4.3 判据

| 阶段 | 判据 |
|---|---|
| 对话框起来了 | 出现新的顶层窗（`wait_dlg(true)`） |
| 路径被接受 | **那扇窗关了**（`wait_dlg(false)`）——关了才算文件挂进草稿区 |
| 真发出去了 | `message_0.db-wal` 或 `message_fts.db-wal` 任一被写（附件历史上只动 session 库，两个一起盯） |

窗没关就是没挂上，此时按回車会把半截路径当消息发出去 → 必须先 **ESC 收场再报错**，
宁可报「未发送」也不能发垃圾。

## 4.4 底栏图标实测坐标（可固化为常量）

量法同 `wx.lua` 的 `toolbar()`：先找暗像素最多的图标行，再在 ±13 行上做列投影切簇
（阈值 <190，簇宽 <8px 的丢掉）。盒 125、窗口 1280x1440、2026-12-10 13:12 实测：

| 次序 | 图标 | x 簇 | 宽 | **中心 x** | 中心 y |
|---|---|---|---|---|---|
| 1 | 表情 | 438 – 454 | 17 | 446 | 1408 |
| 2 | 收藏 | 474 – 489 | 16 | 481 | 1408 |
| **3** | **文件夹（发文件）** | **510 – 526** | **17** | **518** | **1408** |
| 4 | 剪刀（截图） | 547 – 560 | 14 | 553 | 1408 |
| 5 | 剪刀下拉 ⌄ | 570 – 576 | 7 | 573 | 1409 |
| 6 | 麦克风 | 598 – 609 | 12 | 603 | 1408 |

右侧同一条带上：

| 元素 | 范围 | 中心 |
|---|---|---|
| 语音/键盘圆图标 | x 1176 – 1198，y 1401 – 1416 | (1187, 1408) |
| 发送按钮 | x 1211 – 1258，y 1396 – 1420 | (1234, 1408) |

**输入框矩形**（图标就挂在它底部）：上边框 y=1298/1299、下边框 y=1428/1429，
白芯 y 1300 – 1428，x 撑满第三列。

### 换算成公式（只量第一个，剩下全算）

**工具图标是等宽等距排的**：只需要一个准头（第 1 个「表情」的 x=446），后面每个
中心 = 446 + 36×(n-1)，不用再逐个量。

```lua
ICON_Y     = H - 32                -- 1440-1408；图标行中心距窗底 32
ICON_X0    = 446                   -- 第 1 个图标（表情）中心，唯一需要量的
ICON_PITCH = 36                    -- 图标间距固定
ICON_X     = function(i) return ICON_X0 + ICON_PITCH * (i - 1) end

-- i=2 → 482  实测 481  （-1）
-- i=3 → 518  实测 518  （ 0）  ← 文件夹，发文件就点这个
-- i=4 → 554  实测 553  （-1）
SEND_BTN = { x = 1234, y = ICON_Y }
INPUT_TOP, INPUT_BOT = H - 141, H - 11   -- 1299 / 1429（上下边框线）
```

前 4 个误差 ≤1px，**直接用公式点**，别再截图量。

**唯一的例外是麦克风**：公式给 446+36×4=**590**，实测 **603**（+13）。因为第 4 格
不是单纯一个图标，而是「剪刀 + 下拉⌄」的**复合按钮**，比普通图标宽一格多 13px，
把右边全推后了。所以：

- 发文件（文件夹，第 3 格，518）→ 公式可信；
- 要用麦克风/更右边的图标 → 得从它左边最近的实测点再加，别从 446 一路推。

### 两个必须知道的坑

1. **下标不能盲信**：#5「剪刀下拉」只有 **7px 宽**，`toolbar()` 的 `簇宽 < 8px 丢掉`
   恰好把它滤掉，所以 `icons[3]` 正好是文件夹（`tool_file_pt()` 就靠这个）。
   阈值一松（<200）它会独立成簇，**文件夹就滑到 `icons[4]`**。选图标要按次序表核对，
   别只信下标。
2. **坐标系是窗口内的**。屏幕坐标 = `win.x + 518`、`win.y + 1408`；微信被 sway 摆在
   左半屏时 `win.x=0`，另半屏被 lite 占着 → 屏幕坐标与窗口坐标数值相同，
   **一旦挪窗就错**，所以代码永远走 `r.x + icons[3]`。

# 5. 聊天界面：取最新一条消息正文（右键复制）

目标：拿到聊天框里**最新一条**消息的正文。整条路不解密 SQLCipher 库、不碰协议，
就是「定位 → 右键 → 认菜单第一项 → 左键 → 读剪贴板」：

```
一次截屏，两路判据各出一条候选（头像列 / 气泡底色）→ 取下沿更靠下的那条
  → 右键点它（8 × 150ms 轮询等菜单重绘）
  → 认「复制」行：先 OCR 找 Copy/复制，认不到退回 247 卡片色第一项
  → 左键
  → 从剪贴板读回正文（哨兵校验，不撒谎）
```

**定位是像素两路合成一次截屏**（`last_msg_px()`），OCR 只在两路都不命中时兜底
（`last_bubble_ocr(200)`）；**认菜单是 OCR 优先**（`menu_first_item()`），
247 卡片色兜底。早先「`+5,+5` 裸偏移 + 纯像素判据」那版已淘汰，见 §5.2 / §5.4。

## 5.1 定位：取聊天区里最靠下的一条

扫描范围是**整个聊天正文块**（§5.1 上沿 60 = 标题栏下、下沿 150 = 输入框上边框
y=1299 往上、左沿 `SB+12`=430 避开头像列、右沿窗右-10），**不要**只截「贴底那一块」。
短会话（只有两三条）消息贴在顶 y≈130，贴底窗口里没有气泡 → 恒定报「没找到气泡」。

### 为什么一次截屏、两路判据

`grim` 单帧 1.1~1.5s 是**固定延迟、与分辨率无关**（见录屏实测），分两次截等于白花 1.2s；
而两路要扫的列本来就在同一张聊天区截图里 —— 按 x 划一条线 `AVL = 窗右-64`，
**左边扫气泡色，右边 64px 扫头像**。

### 路一：头像列（判据最硬）

微信聊天区最右侧 64px 只有头像：气泡右沿固定在窗右-73（1280 宽窗实测 1207），
头像右贴窗沿、**36×36 恒在 x1221..1256**，与气泡差 10px 不重叠。
聊天背景恒 **(250,250,250) 纯色**，头像是有内容的彩图，头像内与背景恰好同色的像素
只占 **1.5%**（全在圆角/内部空白的抗锯齿边），最稀一行仍有 **31** 个非背景像素。
所以判据「不是中性灰底」够用，不必判暗（头像里有天空、白衣服这类近白块）。

| 常量 | 值 | 含义 |
|---|---|---|
| `AV_W` | 64 | 头像列宽，截不到气泡 |
| `AV_HMIN`/`AV_HMAX` | 25 / 45 | 头像段高度带（35 是常态，圆角会差一两像素） |
| `AV_MINROW` | 20 | 一行至少这么多个非灰底像素才算「这行有头像」（实测最稀 31，余量 11） |
| `AV_GAP` | 4 | 段内允许断行（圆角、白衣服会断一两行） |
| `AV_DX` | **35** | 落点 = 头像左沿 − 35，落在气泡正文区 |

`AV_DX` 不能取 100：那是照长气泡量的（x987..1207）。短气泡（「嗯」约 x1140..1206）
的头像左沿−100 = 1121 掉在**气泡左边的空白**，右键不弹菜单，`menu_win` 抓到的是页面别的
灰块（实测 1432..1438、h=7）→ copy 恒失败。取 35 → 1221−35 = **1186**，最短气泡也在里面。

### 路二：气泡底色

绿=我方、纯白 `>251`=对方、聊天底 (250,250,250)，差 6 也分得开。用底色而不是文字，
是因为气泡整行连续，不受「这条字多字少」影响；段内**最宽一行要 ≥24px** 才认
（`MIN_ROW=15`、`MIN_WIDE=24`、`GAP=10`），否则图标、绿点会被当成气泡。
阈值别写死成「行内 ≥60 个色像素」：那是照长消息量的，短消息（`test` 最宽一行只有
52 个绿像素）会被整段跳过，于是往上找到倒数第二条，`copy` 永远返回上一条。

### 两路怎么合：比下沿，不是「头像优先」

```
local ax, ay, ab = avatar_pt()   -- 各自返回 落点x, 落点y, 段下沿
local bx, by, bb = bubble_pt()
if ax and (not bx or ab >= bb) then return ax, ay end
if bx then return bx, by end
```

早先写成「头像路命中就 `return`，气泡路永远轮不到」，2026-12-10 踩过：
**右侧头像只出现在我方消息的右边**，对方消息的头像在左列、它右边那块是空白。
最后一条是对方发的时，头像路从下往上扫到的第一段是**上一条我方消息** →
copy 读回旧文本 → bridge 判定「没新消息」→ **新消息静默漏掉**。
两路都算出来、按段下沿比大小，谁在下面谁是最新。

实测（125，1280×1440，2026-12-10）：

| 场景 | 头像路 | 气泡路 | 选中 |
|---|---|---|---|
| 末条 = 我方绿气泡 | 段 1252..1287，下沿 1287 | 下沿 1286 | 头像路 → 落点 1186,1269 |
| 末条 = 对方白气泡（抹掉右侧末头像造况） | 段 1197..1232，下沿 1232 | 下沿 1287 | 气泡路 → 落点 788,1215 |

两路都不命中才回退 `last_bubble_ocr(200)`（聊天区**底部 200px** 小窗 OCR）。

## 5.2 右键之后：认清第一项再点，不做裸偏移

**现行代码没有 `+5,+5` 这条路**（`copy_once()`）—— 每一步都是先看见再点：

```lua
clip_set(CLIP_SENTINEL)          -- 先塞哨兵，判据全靠它
M.right(x, y)                    -- x,y = 最新正文中心
for _ = 1, 8 do                  -- 菜单是异步画的，150ms 时 grim 抓到的还是旧画面
  ffi.C.usleep(150000)           -- （PPM 甚至没写完整），250ms 才稳定命中。
  cy, cx = menu_first_item(x, y) -- 固定 sleep 就是在赌机器快慢 → 轮询，最多约 1.6s
  if cy then break end
end
M.click(cx, cy)                  -- 认出来的那一行
```

`menu_first_item()` 两段：先 `ocr_boxes()` 在**菜单窗**里找 `copy`/`复制`；
认不到才退回 `menu_first_item_px()` —— 卡片底 **247** 里找「≥4 个暗像素、且同一 x 上下
8px 都还是 247」的第一簇，就是第一项。任一段都不成立就 `ESC` 收菜单、这轮算失败。

为什么不敢裸偏移（历史实测，2560x1440）：菜单左上角贴光标弹 `(x+5, y+5)`，
**默认**情况下 `+5,+5` 正好落进「复制」（右键 1100,1176 → 卡片左沿 x=1105 ✓，
复制行中心 y=1119，其余项 1150 / 1187 / 1225 / 1290 / 1321 / 1354 / 1416，行距 35）。
**但锚点会被屏幕边缘 clamp 推回来**：菜单高 ≈340，`y+5` 撑出屏底时整体上推到
`1440 - 340 = 1100`，于是同一右键点落进别的项 —— 1176 → 1181 = 第 3 项「翻译」；
1164,1289 → 1169,1294 = 「收藏」，剪贴板读回来还是哨兵（`copied=NO`）。
贴边是**常态**不是理论风险，所以那一版整体淘汰。

失败重试在 `copy_last()`：`copy_once()` 返回 nil 就 `ESC` + 400ms 再来，最多 **3 次**。

菜单窗的截取范围由 `menu_win(x, y)` 给：从光标往右下取 380x560，再夹进屏幕防越界黑边。
判据分两级是刻意的 —— OCR 认字最准，但菜单**异步重绘**，早抓一帧就是空的；
247 卡片色判据糙，却对「字还没画出来、卡片已经画出来」这种情况更鲁棒。两个都不成立才判失败。

## 5.3 判据：剪贴板不撒谎

点之前先往剪贴板塞哨兵，点完再读，**读回来还是哨兵 = 没复制成功**（不是「看起来点了」）：

```lua
clip_set("wx-copy-sentinel")     -- 必须先塞
M.right(x, y)
local cy, cx = menu_first_item(x, y)   -- 轮询等重绘后认清「复制」行
M.click(cx, cy)
ffi.C.usleep(300000)             -- 等微信把内容塞进剪贴板
local t = clip_get()             -- wl-paste -n
if t == "" or t:find("wx-copy-sentinel", 1, true) then 失败 end
```

`wl-copy` / `wl-paste` 都**必须带 `timeout`**：wl-copy 是把内容交给合成器剪贴板
服务端的异步领养，服务端不 ack 时进程永远挂着，`io.popen` 就永远等
（2026-12-09 实测 `wx.lua copy` rc=124 被外层 110s 杀，bridge 同步 popen 跟着堵死半小时）。

## 5.4 边界已经实测过了（原「待确认」）

历史实测：如果**裸** `+5,+5` 会落在哪（现行代码不走这条路，见 §5.2）：

| 右键点 | 裸 `+5,+5` 会落在 | 当时结果 |
|---|---|---|
| 1100,1176（屏中部偏下） | 1181 → 第 3 项「翻译」 | 靠像素兜底认第一行，成功 |
| 1164,1289（贴输入框，最坏） | 1294 → 「收藏」 | 哨兵未被覆盖，判失败 → 重试/兜底 |

所以「贴边翻转」不是理论风险，是**常态**：聊天区下沿 y≈1290，末气泡只要落在 1200 以下，
`y+5` 就必被 screen-h 夹住。结论：**偏移只能当理论值，判据永远是剪贴板哨兵**；
现行实现干脆不偏移，直接认清第一项再点，失败整体重试 3 次。
不要为了「省掉一次截图」把它简化成裸 `+5,+5`。

## 5.5 一键用法（盒上现成）

```bash
ssh root@192.168.1.125 'cd /opt/desktop/bin && luajit wx.lua copy 文件传输助手'
# 杭州今天为什么这么冷          ← 直接吐最新一条正文
```

- 不用先 `open`：`copy_last()` 自己判标题栏，已经在会话里就只做一次标题 OCR，不会重点行重载；
- 失败返回 `nil`、退出码非 0，**不会**返回脏内容；剪贴板被哨兵污染时宁可报错；
- 首次调用会打一行 `[ocr] dict 6623 chars, 6625 classes`（det+rec 模型加载），不是错误。

## 6. 「退出登录」到底在哪（2026-12-10 16:54–16:56 逐帧实测）

`journalctl -u vmoused` 的九条 `do click/key` 与九张截图一一对应，链如下（屏 2560x1440）：

| # | 指令 | 结果 |
|---|---|---|
| 1 | `click 30 1404` | 左栏左下 ☰ 开出菜单 |
| 2 | `click 100 1391` | 菜单最底项「设置」→ 设置窗 |
| 3 | `key ESC` | 关设置 |
| 4 | `click 31 56` | 左栏顶部头像 → 个人名片（**只有「发消息」**） |
| 5 | `key ESC` | 关名片 |
| 6 | `click 30 1404` | ☰ 再开 |
| 7 | `click 100 1391` | 设置再开 |
| 8 | `click 670 550` | 设置左栏「账号与存储」→ 账号行右侧「退出登录」按钮 → 确认框 |
| 9 | `click 370 755` | 确认框「确定」→ **真的退出，登录页（扫码/切换账号/仅传输文件）** |

结论与两个被推翻的旧说法：

- **☰ 菜单里没有退出登录**。五项固定为 聊天文件 / 聊天记录管理 / 锁定 / 意见反馈 / 设置。
  旧说法「☰ 最下面是退出登录」**是错的**。
- **个人名片里也没有**，只有「发消息」。
- 真入口：`设置 → 账号与存储 → 账号行右侧「退出登录」`，按钮中心约 **(670,550)**。
- 确认框两个按钮（实测像素边界）：**「确定」x311–422 中心 (366,755)**；
  **「取消」x431–542 中心 (486,755)**。点 (487,761) 是**取消**，不是退出——
  这是之前「明明点了却没退」的真正原因。
- 退出登录**不等于进程结束**：`wechat` 13156 仍活着，`swaymsg exit` 没触发，
  所以屏幕不会黑、sway 会话还在。

# 7. 登录：`luajit -e` 动态调用 `wx-login.lua`

掉登录之后不用敲一堆参数，也不用 `cd` 到脚本目录：**用 `luajit -e` 现造一个 `arg` 表，
再 `dofile` 把状态机整份跑起来**。一条命令，盒上直接执行。

## 7.1 两条命令

```bash
# ① 只看状态，不动屏幕（问「现在是什么界面」）
ssh root@192.168.1.125 'luajit -e '"'"'arg={[0]="/opt/desktop/bin/wx-login.lua","--state"}; dofile("/opt/desktop/bin/wx-login.lua")'"'"''

# ② 真登（认 LOGIN 就点绿按钮，然后盯到 MAIN，最长 240s）
ssh root@192.168.1.125 'nohup luajit -e '"'"'arg={[0]="/opt/desktop/bin/wx-login.lua"}; dofile("/opt/desktop/bin/wx-login.lua")'"'"' > /tmp/login-run.log 2>&1 & sleep 12; tail -8 /tmp/login-run.log'
```

本机写起来省事就用双引号包外层、Lua 里用单引号，效果一样：

```bash
luajit -e 'arg={[0]="/opt/desktop/bin/wx-login.lua","--state"}; dofile("/opt/desktop/bin/wx-login.lua")'
```

**`arg[0]` 必须写成脚本全路径**。`wx-login.lua:148` 是
`local SCRIPT = (arg and arg[0] or "wx-login.lua"):match("^(.*)/") or "/opt/desktop/bin"`——
它靠 `arg[0]` 的目录去 `loadfile` 同目录下的兄弟脚本；只给 `arg={}` 或给裸名字，
`SCRIPT` 会落到 cwd，`/root` 下必然 loadfile 失败。

## 7.2 实测时间线（2026-12-10 17:09，屏 2560x1440）

`--state` 先认：

```json
{"event":"state","state":"LOGIN",
 "feat":{"white":0.9915,"green":0.00358,"c_black":0.0094,"green_n":206,
         "btn":{"x":639,"y":825,"w":167,"h":35,"fill":0.98,"x0":556,"x1":722,"y0":808,"y1":842}}}
```

绿按钮（「登录」）实测 **中心 (639,825)、167x35、填充率 0.98**——`find_green_btn` 在**原图**上找，
坐标就是屏幕坐标，不经任何裁框缩放。然后跑真登，全程 26 秒：

| 时刻 | 事件 |
|---|---|
| 17:09:16 | `state=LOGIN`，`--state` 报「可一键登录（未执行）」，code 0 |
| 17:09:21 | 自动 `click 639 825`（attempt 1） |
| 17:09:25 | `WAIT`（white 0.9982，绿消失——按钮按下去了） |
| 17:09:38 | `QR`（过渡帧，dark 0.501，**不是真二维码**，别去扫） |
| 17:09:42 | `MAIN` → `{"ok":true,"code":0,"msg":"已进入主界面"}` |

**这批机器是「点头像 / 绿按钮」一键登录，不是扫码**。中间那个 `QR` 只是一帧过渡，
状态机自己走过去了；看到 `QR` 就急着找人扫码是误判。

## 7.3 退出码与状态

`wx-login.lua:1503`：`MAIN=0  QR=2  WAIT=3`，其余 4（超时未定态）。

| state | 含义 | 该做什么 |
|---|---|---|
| `LOGIN` | 头像 + 绿按钮，可一键登 | 跑不带 `--state` 的那条 |
| `WAIT` | 点了按钮，等手机/服务端 | 等，别重复点 |
| `QR` | 要么真二维码、要么过渡帧 | 看 `c_black`：>0.15 才是真码 |
| `MAIN` | 主界面 | 完事，可 `open`/`copy` |

判据全在颜色统计里，不用 OCR：`green>0.0025 判 LOGIN`、`white>0.95 判 MAIN`、
`中心黑占比>0.15 判 QR`（见脚本头注释的实测表）。

## 7.4 两个坑

- **别用 `ssh ... grim` 当验证手段**。同一台盒子上同一条
  `grim -g "92,16 307x760"` 连跑三次是 **781 / 1476 / 781 ms**，
  而 `wx.lua` 的 `GRAB_TIMEOUT=2`——抖动一次就被自己的 `timeout 2` 砍掉，
  看起来像「抓图失败 / 掉登录」。**看图一律走 box 插件的 `shot`（DRM plane）**，
  一次一张，2560x1440 直接可读。
- **登录窗只有 280x380**（主界面对比：左半屏 1280x1440）。`main_ok()` 就是靠这个挡的
  （<400x500 一律判「不在主界面」）。所以登录途中跑 `open` 会 `die`，
  那不是掉登录，是状态机还没进 MAIN。

# 8. 看微信在哪一屏：`box` 插件截图

**问「微信现在是什么状态」一律用 `box` 插件的 `shot`，不要 `ssh ... grim`。**

## 8.1 用法

```
box action=shot out=/tmp/box-wxstate.png      # 拉回本机再 read
```

一条就完：走 DRM plane 抓整块输出，**一次一张**，默认缩到 1100 宽再交给 `read`
（2560x1440 → 1100x619）。`width=0` 保留盒子原图 2560x1440，只在要看小字时用
（`read` 看图按像素面积计 token，原图一张 ≈ 十几张缩图）。

## 8.2 为什么不 `ssh grim`

同一台盒子、同一条 `grim -g "92,16 307x760"` 连跑三次，实测：

| # | 结果 |
|---|---|
| 1 | rc=0 **781ms** |
| 2 | rc=0 **1476ms** |
| 3 | rc=0 **781ms** |

`wx.lua` 的 `GRAB_TIMEOUT=2`。1476ms 已经吃掉 74% 的预算，再抖一次就被自己的
`timeout 2` 砍掉 → 报「抓图失败」，看起来像掉登录，其实是抓图超时。
**抓图给程序用可以（`wx.lua` 内部自己会重试），看图给人看一律 box 插件。**

## 8.3 各状态的画面与体积（同一块屏，实测）

| 状态 | 画面 | 1100 宽缩图体积 |
|---|---|---|
| `LOGIN` | 左半屏 280x380 小窗（登录 / 切换账号 / 仅传输文件），其余全白 | **~56KB** |
| `MAIN` | 左侧会话列表铺满 1280 高，中间聊天区**空白带微信 logo** | **~100KB** |

体积本身就能粗判：**五六万字节 = 还停在登录页；十万上下 = 主界面**。
主界面那张能直接数出「文件传输助手」在第 1 行（y 81–145 那一片，见 §3.3），
登录页那张连会话列都没有。

## 8.4 状态图和颜色判据怎么对

`box shot` 是给人看的；程序判态走 `wx-login.lua --state` 的颜色统计（§7.3）。
两边结论一致才算数：

```bash
# 程序说
luajit -e 'arg={[0]="/opt/desktop/bin/wx-login.lua","--state"}; dofile("/opt/desktop/bin/wx-login.lua")'
# → {"state":"MAIN", ...}
```

再 `box shot` 看一眼图确认。**别只信颜色统计**：过渡帧会短暂报 `QR`（dark 0.501），
但图上根本没有二维码——那是主界面正在加载。

# 9. `luajit -e` 打开会话：可变参数喂 `loadfile`

`wx.lua` 和 `wx-login.lua` 取参数的方式**不一样**，用错就白跑：

| 脚本 | 取参数 | `luajit -e` 怎么喂 |
|---|---|---|
| `wx-login.lua` | `arg[0]` / `argv` 表 | 造 `arg={[0]="…/wx-login.lua",…}` 再 `dofile`（§7） |
| `wx.lua` | **`local argv = { ... }`**（`:1828`） | 不用 `arg`，`loadfile` 后把参数当可变参数传 |

`wx.lua` 一次都不碰 `arg`/`arg[0]`：它把 chunk 自身的 `...` 收成表。所以正确写法是：

```bash
# 打开文件传输助手（= luajit wx.lua open 文件传输助手）
ssh root@192.168.1.125 'luajit -e '"'"'assert(loadfile("/opt/desktop/bin/wx.lua"))("open","文件传输助手")'"'"''
```

括号里第一个值就是 `argv[1]`（子命令），之后依次是 `argv[2]`、`argv[3]`……

```bash
… loadfile("…/wx.lua"))("copy","文件传输助手")            # 取正文    → §5.5
… loadfile("…/wx.lua"))("file","文件传输助手","/tmp/a.png")  # 发文件    → §4
… loadfile("…/wx.lua"))("say","文件传输助手","你好")        # 发文字
… loadfile("…/wx.lua"))("probe")                         # 量几何
```

`assert(loadfile(...))` 里的 `assert` 别省：路径错时它当场报文件名和原因，
不加就得到一句 `attempt to call a nil value`，看不出是路径问题。

## 9.1 实测：同一会话 `open` 两次，两种结果都正常

2026-12-10 17:12，屏 2560x1440、微信在左半屏 1280x1440，同一条命令连跑两次：

| 次 | 输出 |
|---|---|
| 1 | `open 未确认（标题未变）` |
| 2 | `open ok` |

**这不是坏了，是 `open` 的重绘竞态**。`M.open` 点完第 1 行只等 **500ms**
（`ffi.C.usleep(500000)`）就做 `header_is()`；撞上右侧面板重绘，读到的还是旧标题，
第 1 条路就判失败。接着它按设计走保底：

1. 第 1 行直点（文件传输助手置顶，行位固定 y=113，§3.3）→ `header_is` 不过；
2. 退到 `list_rows()` OCR 认名，命中再点一次 → 这次 `header_is` 通过 → `open ok`。

所以**一次 `open 未确认` 不等于没进去**，也不该立刻重试点击（重复点同一行会被当成双击，
弹出独立窗口顶掉主窗口）。要么再跑一次命令，要么直接 `box shot` 看图确认。

## 9.2 验收：看图，不看返回值

`open ok` 只证明标题对了。真正要确认「聊天框真的开了」还是 `box` 插件（§8）：

```
box action=shot out=/tmp/box-open-tb.png
```

开成功的那张：左栏「文件传输助手」整行**高亮成绿色**（y 81–145），右侧标题栏写
「文件传输助手」，聊天区铺满历史气泡；图体积 **~159KB**，明显大于主界面空窗的 ~100KB（§8.3）。
没开的那个空窗：右侧只有居中微信 logo，体积 ~100KB —— 两张一对比，判得比返回码准。

# 10. 动态定位最末一条消息 + 右键弹菜单（不点菜单）

**目标**：不写死坐标，现场算出「最后一条消息」的落点，右键弹菜单，**然后停手**。

## 10.1 `M` 表把判据导出来了

早先 `last_bubble()` 是 `copy_once` 的 **upvalue**，`M` 上只有
`M.copy_last` / `M.right` / `M.geo`，想现场量落点就得用 `debug.getupvalue`
沿 `M.copy_last → copy_once → last_bubble` 反射三层。反射能干活，但它是**猜结构**：
upvalue 下标、函数包了几层，改一次版就全错；而且反射出来的 `nil` 跟「真没气泡」
分不开，排查时只能靠打印。

2026-12-10 17:3x 把私有出口正式拆出来了（`wx.lua` 末尾，`M.geo = G` 之后）：

| `M` 上现在有的判据 | 干什么 | 返回 |
|---|---|---|
| `M.last_bubble()` | 现场算最末一条气泡落点（三级：头像路/气泡路 → 底部 200px OCR） | `x, y` 或 `nil, 原因写 trace` |
| `M.menu_highlight_y(x, y)` | 右键菜单第一项高亮条在不在、在哪个 y | `y` 或 `nil` |
| `M.header_is(名字)` | 聊天区标题是不是这个名字 | `true/false` |
| `M.main_ok()` | 微信在主界面（不是登录页/二维码页） | `true/false` |
| `M.list_rows()` | 会话列表逐行认字结果 | 数组 |
| `M.copy_once()` | 一次完整「右键→DOWN→高亮门禁→ENTER→剪贴板」 | 正文 或 `nil` |

全**只读不点**：想知道落点就调 `last_bubble`，想看菜单弹没弹就调
`menu_highlight_y`，永远不需要「为了看一眼点一下」。

### 10.1.1 顺手删掉的：`click`/`dclick` 的整窗放行口

同一个改动里，`CLI` 的 `wx.lua click X Y` 不再有 `tag="menu"` 这条全窗放行。
那个 tag 名义上是校验，实际是**装饰**：tag 由调用方自报，想点哪儿报个能过的 tag 就行，
于是四个「退出登录」真坐标（☰ 30,1404 / 设置菜单 / 670,550 / 确认框 366,755）
全在窗口内、全算合格，闸门一句都没拦，反倒让人以为有兜底。

现在只剩四个语义区，`☰`、左栏底部、任何对话框按钮都不在里面：

```bash
wx.lua click  X Y [chat|row|input|bar]   # 省略 = chat
wx.lua dclick X Y [chat|row|input|bar]
wx.lua click 366 755
# → click 被落点守卫丢弃（不在 chat 区）
```

**为什么动态调用不会出这类事**：动态调用走的是 `M.open` / `M.copy_last` /
`M.send_file` 这些**带语义的整条路**，落点全在里面算、全过同一道闸；CLI 裸坐标是把
算落点的责任交给手，而手上一次算错就是登出。

## 10.2 命令（可直接复制）

```bash
ssh root@192.168.1.125 "luajit -e 'local M=assert(loadfile([[/opt/desktop/bin/wx.lua]]))([[map]])
local x,y = M.last_bubble()
print(string.format([[bubble %s,%s]],tostring(x),tostring(y)))
if x then print(M.right(x,y) and [[right ok]] or [[right 被闸门挡]]) end'"
```

三点写法上的坑：

- `loadfile` 后要传 `("map")`：`wx.lua` 取的是 `local argv = {...}`（`:1828`），
  传 `"map"` 让它走 `map` 分支只打坐标表、**不触发任何点击**，然后 `M` 就拿到了。
- 再不需要 `debug.getupvalue`：`M.last_bubble` 是正式出口（§10.1），
  直接调、直接拿返回值，`nil` 就是真的没找到气泡。
- 嵌在 `ssh "…"` 里的 Lua 字符串用 `[[…]]`，别用单引号（外层已经被 `"` 包了）。

## 10.3 实测输出（2026-12-10 17:0x，屏 2560x1440）

```
bubble 1186,1269
right ok
```

- `bubble 1186,1269` = 最末一条「讲讲今天能聊的」气泡中心，**现场算的**（`last_bubble`
  三级：头像列 → 绿/白气泡段 → 底部 200px OCR），不是常量。
- `right ok` = `M.right` 通过了 `click_in_range(…,"chat")` 的聊天列闸门。

**落点自检**（`last_bubble` 出口统一做一次，别绕过）：

```
xmin = r.x + G.SB + 8      -- 右列起（SB=61 → 窗口内 x=69）
xmax = r.x + r.w - 4
ymin = c[2]                -- 聊天区顶（标题栏下）
ymax = c[2] + c[4] - 8     -- 输入框上边框之上
```

掉出这个矩形就 `return nil`，**一次都不点**。这条闸是拿血换的：落点一旦偏进左栏底部，
右键开出的是 ☰ → 设置 → 账号与存储 → **退出登录** 那条链（2026-12-10 16:5x 实测）。

## 10.4 菜单弹出来后：停手，并证明它真停住了

弹完**不要再补任何一次左键**。验证「菜单还在、没被自己碰掉」用 `box shot` 连拍两次：

```bash
box action=shot out=/tmp/box-wxmenu.png
box action=shot out=/tmp/box-wxmenu2.png
```

两张**字节数完全相同**（实测 160669 = 160669）就是同一帧、画面没动，菜单稳稳挂着。
差一字节就说明中间有东西在动（动画/重绘/被点掉了），得重看。

菜单实测位置：左上约 (1170,1084)。**完整项序 10 项**（2026-12-10 17:15 放大裁剪图逐字读的）：

```
1 复制   2 放大阅读   3 翻译   4 搜一搜
────────────── 分隔线 ──────────────
5 转发…  6 收藏   7 多选   8 提醒   9 引用   10 删除
```

> **两次勘误，都是「缩小图上看字」害的**：
> 1. 最初写成 9 项，**漏了第 5 项「转发…」**（该行最淡，扫一眼跨过去了）。
> 2. 补成 10 项后仍错两处：第 4 项**「搜一搜」误作「转存」**、第 8 项**「提醒」误作「回复」**。
>
> 两条教训：**菜单项必须 2560 原图 + 放大裁剪逐字读**（1100 缩略图只够判「有没有菜单」，
> 不够认字）；写完要拿**高亮所在项**反查一遍——3× UP 落点的像素在 y 1305–1337，
> 对应项必须是第 8 项，名字对不上就是自己抄错了。

**菜单开在聊天列右缘，一部分会被窗口边界裁掉**（`menu_first_item` 的高亮条实测只有
152px 宽而不是整条，就是这原因，见 §5.3）。

## 10.5 方向键：动态连按（3× UP 实测）

菜单出来后要往下选，只用方向键，**不动鼠标**（鼠标一动菜单可能被收掉）。
`M.key` 直接就是这条路，同样动态、不用坐标：

```bash
ssh root@192.168.1.125 "luajit -e 'local ffi=require([[ffi]]) ffi.cdef[[int usleep(unsigned int);]]
local M=assert(loadfile([[/opt/desktop/bin/wx.lua]]))([[map]])
for i=1,3 do
  local ok=M.key([[UP]])
  print(string.format([[UP #%d %s]],i,ok and [[ok]] or [[fail]]))
  ffi.C.usleep(250000)
end'"
```

- `M.key(name)` = `vm("key "..name:upper())`，走 `vmoused` 的 `key` 原语，`UP`/`DOWN`/`ENTER`/`ESC` 都认。
- 每下之间 **usleep 250ms**：太快会两下合并成一下（菜单的 key repeat 不做去重）。
- 输出实测：`UP #1 ok` / `UP #2 ok` / `UP #3 ok`。

### 关键结论：菜单打开时**没有选中项**，第一下 UP 落到最末项

用像素扫菜单区（`g>150 且 r<80` 判绿高亮行，**扫 2560 原图** x 1180–1360）对比：

| 截图 | 高亮段（原图 y） | 说明 |
|---|---|---|
| 刚弹菜单 | **无** | 弹出时**一项都没选中**，光标不在任何项上 |
| 连拍第二张 | 无 | 菜单静止（160669 = 160669 字节） |
| 3× UP 之后 | **1305–1337** | 高亮在**第 8 项「提醒」** |
| 再 7× UP（累计 10）之后 | **1071–1102** | 高亮在**第 1 项「复制」** |

**这一组是「反向验算」，比单看一项硬**：
3× UP → 第 8 项；从第 8 项再 7 下 UP → 本该落到第 1 项。
实测**正好**落到「复制」，说明①菜单就是 10 项、②「提醒」确实排第 8、③`UP` 逐项走不跳格、
④中间没有因为按键太快被吞（10 下全按到了）。项序和项名从此**由两次独立落点互证**，
不再是「看图上像什么字」。

所以：

- **`UP` 是「从最末项往上数」，不是「从首项往上」** — 第 1 下直接跳到第 10 项「删除」，
  第 2 下「引用」(9)，第 3 下「提醒」(8)。想选第 1 项「复制」共需 **9 下 UP**（从无选中算起 10 下）。
- **`DOWN` 才是从「复制」往下数**，要选前几项（复制/放大阅读/翻译）走 DOWN 更省事、更不容易数错。
- 数错了别试 ESC —— ESC 直接收菜单，得整条重来（右键位置没问题，重弹一次即可）。

验收同样看像素，不看返回码：`M.key` 恒返回 `ok`（它只证明按键发出去了，**不证明高亮动了**）。


## 10.6 端到端一条命令：打开会话 → 动态定位 → 右键 → UP×10 → ENTER → 取正文

§10.2 只走到「右键停手」，§10.5 只验证了高亮停在哪一项。下面这条是**串起来的成品**，
**一行坐标都不写死**，全部现场算；最后拿剪贴板比对**哨兵**做验收，不看返回码。

实测（2026-12-10 17:2x，125 / 2560x1440 / 文件传输助手）：

```bash
ssh root@192.168.1.125 'bash -s' <<'OUTER'
luajit -e '
local M = assert(loadfile([[/opt/desktop/bin/wx.lua]]))([[map]])
local ENV = [[XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1]]
local ffi=require([[ffi]]) pcall(function() ffi.cdef[[int usleep(unsigned int);]] end)
local function sleep(s) ffi.C.usleep(math.floor(s*1000000)) end
local function sh(c) local p=io.popen(c) local s=p:read([[a]]) p:close() return s end
local function say(f,...) io.stderr:write(string.format(f,...).."\n") end

local NAME = [[文件传输助手]]
say([[== 1) 打开会话]])
assert(M.open(NAME), [[open 失败]]) sleep(0.6)

say([[== 2) 动态定位最末一条消息]])
local x,y = M.last_bubble()
if not x then error([[聊天区没找到气泡]]) end
say([[   bubble %d,%d]], x, y)

local SENT = [[WX-SENTINEL-]]..os.time()
sh(ENV..[[ timeout 5 wl-copy -n ']]..SENT..[[' >/dev/null 2>&1]]) sleep(0.4)
say([[   剪贴板哨兵 = ]]..tostring(sh(ENV..[[ timeout 3 wl-paste -n 2>/dev/null]])))

say([[== 3) 右键弹菜单]])
assert(M.right(x,y), [[右键被闸门挡]]) sleep(0.5)

say([[== 4) 键盘 UP x10]])
for i=1,10 do assert(M.key([[UP]])) sleep(0.27) end

say([[== 5) ENTER 取出「复制」]])
assert(M.key([[ENTER]])) sleep(1.2)

local got = sh(ENV..[[ timeout 3 wl-paste -n 2>/dev/null]])
say([[== 6) 结果]])
if not got or got==[[]] then error([[剪贴板空]]) end
if got==SENT then error([[剪贴板还是哨兵，复制没生效]]) end
print(got)
'
OUTER
```

实跑输出（stderr 是进度，stdout 只有正文）：

```
== 1) 打开会话
== 2) 动态定位最末一条消息
   bubble 1186,1269
   剪贴板哨兵 = WX-SENTINEL-1796894688
== 3) 右键弹菜单
== 4) 键盘 UP x10
== 5) ENTER 取出「复制」
== 6) 结果
请问今天星期几?
```

### 每一步在干什么（全部动态，无写死坐标）

| 步骤 | 做法 | 为什么必须这样 |
|---|---|---|
| 先 `("map")` | `loadfile(...)("map")` 只打坐标表、**不点击**，然后才拿到 `M` | 直接 `loadfile(...)()` 会走 CLI 报 `用法:` |
| 取 `last_bubble` | upvalue 反射 `find(M.copy_last,"last_bubble",3)`，沿 `copy_last → copy_once → last_bubble` 三层 | `M.last_bubble` 是 `nil`；反射**零改库** |
| 气泡落点 | `lb()` 现场算（头像列 → 绿/白气泡段 → 底部 200px OCR）+ 聊天列闸门 | 屏幕/窗口一变就重算，不用改常量 |
| 哨兵 | 右键**前**写 `WX-SENTINEL-<epoch>`，ENTER **后**比对 | 返回码只能证明「键发出去了」；**只有剪贴板变了**才算复制真成功 |
| `UP` 间隔 | 每下 `usleep 270ms` | 太快会被 key repeat 合并，10 下变 9 下 |
| `wl-*` | 一律 `XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1` + `timeout` | 微信是 box 用户跑在 sway 里；root 的剪贴板是另一个 |

### 为什么要 10 下 UP 才是「复制」

菜单弹出时**无选中项**（§10.5 表），`UP` 从**最末项往上数**：

```
无选中 --UP#1--> 10 删除 --UP#2--> 9 引用 --UP#3--> 8 提醒
        --UP#4--> 7 多选 --UP#5--> 6 收藏 --UP#6--> 5 转发…
        --UP#7--> 4 搜一搜 --UP#8--> 3 翻译 --UP#9--> 2 放大阅读
        --UP#10-> 1 复制
```

两次独立落点互证：3 下 → y 1305–1337（第 8 项「提醒」）；再 7 下 → y 1071–1102（第 1 项「复制」）。
**想选复制就是 10 下 UP，不是 9 下**——从「无选中」跳第一下就已经停在最末项了。

**要选前几项（复制/放大阅读/翻译）走 `DOWN` 更稳**：`DOWN` 是从「复制」往下数，1 下就够。

## 11. 任务队列：投递带上「任务号 = 时间戳」，作废更早的指令

### 11.1 要解决什么

lite 是**串行**跑 prompt 的（`lite-serve` 一个队列）。bridge 曾经在投递超时后
重试过（§ 见 `post_prompt`：`rc=28` 那条已经不重试了，但更早的版本重试过），
队列里就会积压几条老指令。lite 醒来后**连着把几条都做完**，用户看到的是
「一个早就处理过的老任务又被跑了一遍」。

只在提示词里写「别做旧的」是软约束——lite 可能已经把旧的跑了一半才读到这句。
所以每条投递的指令带一个**任务号**，并给出**一条它自己能查的硬判据**。

号从 2026-12-11 起改成**投递时刻的时间戳 `YYYYmmddHHMMSS`**（用户口径：
「任务编号就用时间戳，不要用今日第 N 号了」）。理由：

- 旧号（`今日第 N 个`）只在一个日历天内可比，跨天必须连 `date` 一起看；
- 「今天第 3 个」对不上钟点，翻台账还得再换算；
- 14 位定宽数字，**字符串比大小就是比时间先后**，跨天也不会错。

### 11.2 队列文件

`/home/box/.cache/wx-taskq.jsonl`，append，一行一笔：

```json
{"id":"20261211121606","n":173,"epoch":1796955473,"verdict":"delivered","body":"今天几号"}
```

| 字段 | 意思 |
|---|---|
| `id` | **任务号 = 投递时刻 `YYYYmmddHHMMSS`**，定宽可字符串比大小。只认 `verdict=delivered` 的行定水位，`failed` 不占号 |
| `n` | `wx-detect` 的未读计数（对日志用，不是任务号） |
| `epoch` | 投递时刻，跟 `wx-bridge.claim` 第一列对得上 |
| `verdict` | `delivered` / `failed` |
| `body` | 正文前 200 字（折行已压平），人看的 |

旧台账里 `date`/`seq` 的行不用管：读的时候只按 `id` 定水位，旧行没有 `id` 就当不存在。

**号什么时候落盘**：`deliver()` 返回 true 之后。投递失败写一行 `failed`，
`task_id()` 不认它——所以失败那条不会占号，下一轮重投拿到的是**重投那一刻**的
新时间戳（本来就该如此：号说的是「什么时候投的」）。

**同一秒投两条会撞号**：`task_id()` 拿台账里已投出的最大 `id` 当水位，
`此刻 <= 水位` 就往后借一秒（`id_epoch(max)+1`），保证严格递增，
过期自检才分得清谁更新。

### 11.3 提示词头部长什么样

`selftest wrap N` 直接看，不用发消息试：

```bash
cd /opt/desktop/bin && luajit wx-bridge.lua selftest wrap 20261211121606
```

```
【微信任务 20261211121606 · 只做这一条】
（这就是任务号：投递时刻的 YYYYmmddHHMMSS。别复述它，只用来判断新旧。
**只处理本任务。比 20261211121606 早的指令一律不用理会**：不补做、不重放、
不顺带完成、不回信，也不要因为「反正攒着还没做」去补做。
作废声明：编号小于 20261211121606 的微信指令（填历史上的「今日第 N 个」也一样），
一律不算要做的事。你只需要处理下面这一条。
过期自检（动手前看一眼，一秒钟）：
    tail -1 /home/box/.cache/wx-taskq.jsonl
若这行存在、且它的 id **大于 20261211121606**（两串都是 14 位定宽数字，
按字符串比大小就是按时间比先后），说明后面已有更新的任务交付过，你这条已经过期
—— 直接结束：不要干活，也不要回微信（免得把过期的答案发给对方）。
没有这个文件、或最后一行 id ≤ 20261211121606，就照下面这条执行。
```

- 不用再分「第 1 个 / 第 2 个 / 第 1~N-1 个」三种说法：一个时间戳就够，
  不用管有没有更早的，比它小就是要作废。
- 「按字符串比大小」这句必须写进 prompt，否则 lite 会去猜这串 14 位数字怎么比。
- **手工投递不加头**：`wx-bridge.lua --deliver "文本"` 和 `selftest deliver` 传
  `id=nil`，不带号——一次性排错不该占掉一个号。

### 11.4 为什么这条硬判据是安全的

投递顺序是「先算号（此刻） → 投 → 成功才落盘」，所以 lite 干活时读到的
`tail -1` 最多是**它自己这一条之前**的 id（≤ 自己），不会把自己误判成过期。
只有一种情况会判它过期：**后面确实又交付了一条更新的任务**——那正是要它停手。

### 11.5 常用命令

```bash
# 最近投了几条、分别几号投的（id 就是钟点）
tail -5 /home/box/.cache/wx-taskq.jsonl
# 此刻投会用什么号（只读，不投递）
cd /opt/desktop/bin && luajit wx-bridge.lua selftest seq
# 最近一笔判决（谁发完回信想核对去重有没有生效，读这一个文件就够）
cat /home/box/.cache/wx-bridge.claim
```

`wx-bridge.claim` 是**覆盖写**的一行台账（只留最近一笔），
`wx-taskq.jsonl` 是**追加**的队列——前者查「刚才那笔投没投」，后者查「几号（几点几秒）投的」。

## 12. 回复形式：长内容先出图，不要拆成多条刷屏

用户口径（2026-12-11）：**「内容长就先发图片，后发大段文字，不要分这么多条发我」**。
lite 原先一次长答案会拆成 3~8 条 `send` 逐条刷进会话，微信那头一串气泡全是碎片。

### 12.1 出图这条路是现成的（实测）

盒子上真正能出图的不是 `md2png`（lite 工具目录 `/root/.local/share/lite/tools/`
里没有它），是**模板脚本**：

```bash
BRIEF_OUT=/tmp/wx-reply.png luajit /opt/lite/brief_card.lua      # 2.7s，820 宽 @2x
ls -l /tmp/wx-reply.png                                          # 737 KB
cd /opt/desktop/bin && luajit wx.lua image "文件传输助手" /tmp/wx-reply.png
```

- 模板 `/opt/lite/brief_card.lua`：改顶部 `spec` 表换内容，`BRIEF_THEME` 换配色，
  `BRIEF_OUT` 换输出路径。**别重写版式**。
- spec 字段：`kicker` / `title` / `lede` / `metrics`（四格指标）/
  `table{head,rows}`（明细表）/ `sections{{label,items}}`（正文分节）/
  `watch{{k,v}}`（观察点）/ `punch`（一句话结论）/ `source`（来源行）。
- 纯长文没有指标表：`metrics`、`table` 给空表或去掉渲染段，
  段落全塞 `sections` 的 `items`。
- 旁证：`/tmp/brief-card.png`（1640×3072，737 KB）是这套模板出的，
  会话里回的是 `image ok` —— 图能发、不被压缩到看不清。

### 12.2 提示词里怎么写的

`wrap_prompt` 在 image/file 说明之后插了一段（`card_hint`，会话名已填好）：

```
【回复别刷屏 · 长内容先出图】一条消息估计超过 200 字，或者带表格/清单/多级要点
→ 不要拆成好几条 send 逐条刷，先生成一张卡片图发过去，图后最多再跟一句结论：
    BRIEF_OUT=/tmp/wx-reply.png luajit /opt/lite/brief_card.lua
    cd /opt/desktop/bin && luajit wx.lua image "<会话>" /tmp/wx-reply.png
```

反向也钉死：**一两句话、单个数、是/否 → 直接 `send` 一行，别为了发图而发图**。
不写这条，lite 会把「今天几号」也排成一张卡。

### 12.3 验收

```bash
cd /opt/desktop/bin && luajit wx-bridge.lua selftest wrap 3 | grep -c "回复别刷屏"   # 1
```

## 13. 123 上新消息链断了三截（2026-12-17 13:0x，cf5513c）

症状：手机往「文件传输助手」发消息，屏幕上微信角标亮着，但 lite 那边没反应。
`systemctl is-active wx-detect` 一直是 active —— **不是服务没起**，是链子中间三处都断：

1. **事件文件不在同一个路径**（最隐蔽，一断全链哑）
   - `wx-detect.service.d/override.conf` 在 123 上写 `User=root`（125 的 box 账号在 123 上
     不存在，照 125 的 Unit 跑会 217/USER），所以 `writable("/run")` 为真 →
     `EVENTS` 落到 `/run/wx-newmsg.jsonl`。
   - 而 `wx-bridge.path`/`wx-bridge.service` 里写死 `/home/box/.cache/wx-newmsg.jsonl`。
   - 结果：detect 每 30s 往 `/run/...` 追加一行，inotify 盯的却是 `/home/box/.cache/...`，
     **既不触发也不报错**，`systemctl status wx-bridge` 一直 inactive (dead)。
   - 修：`wx-detect.lua` 里 `EVENTS` 默认值优先 `/home/box/.cache`（可写就用它），
     跟 path/service 逐字节一致。三处路径必须肉眼核对，这坑看日志看不出来。

2. **`dynamic.lua` 漏在 MANIFEST 外**
   - `wx-bridge` 调 `/opt/desktop/bin/dynamic.lua` 取正文；该文件只在仓库 `desktop/bin/`，
     `tools/deploy-opt.sh` 的清单里没有 → 123 上 `cannot open /opt/desktop/bin/dynamic.lua`。
   - 日志现象：`copy_last：stdout 空（dynamic 没吐正文）`，三次重试全败后「游标停在 0，下次调起重投」。
   - 修：`desktop/bin/dynamic.lua → /opt/desktop/bin/dynamic.lua 644` 补进清单。

3. **英文界面认不出会话名**
   - 123 `LANG=en_US.UTF-8` → 微信 UI 英文，置顶会话显示 **`File Transfer`**，
     标题栏也是它。`wx.lua` 的 `name_hit` 拿中文 `文件传输助手` 去比 OCR 永远不中 →
     `wx.lua: 会话列表里没认出 "文件传输助手"（OCR 结果：15 行）`。
   - 修：`name_hit` 加 `NAME_ALIAS = { ["文件传输助手"] = { "file transfer", "filetransfer" } }`，
     列表认名与 `header_is` / `wait_header` 都走它。

验收（手工往事件文件塞一行，能看到整条链走通）：

```
13:01:37 新消息 n=1 15B：今天星期几
13:01:46 发出 文字 → 文件传输助手：#lite: 今天是星期四（2026-12-17）。
13:01:47 任务 20261217130137 已投出（n=1），本轮结束（单次执行，退出）
```

排错顺序（三处一起看，不要只看一处）：`/tmp/wx-detect.log`（detect 写没写事件、
写的路径）→ `ls -l /home/box/.cache/wx-newmsg.jsonl` 与 `/run/wx-newmsg.jsonl` 谁在长
→ `/home/box/.cache/wx-bridge.log`（bridge 有没有被 path 单元拉起、取正文报什么）。

## 14. 定位全面换成 Qt AT-SPI 结构定位（2026-12-17，123 实测）

原状：`wx.lua` 里全是写死像素（`SB=272` 侧栏线、`BAR_Y=1410` 底栏、图标 x=430/466/502/538/588）
和 OCR 认字。屏一换、分栏一变就全错，且「点了没反应」分不清是坐标偏了还是控件不在。

现在照抄 lite 自己的 `helper/a11y.lua`（libatspi FFI，零子进程）：
`desktop/bin/wx-a11y.lua` 是它的副本，`wx.lua` 里 `a11y()` 同目录 dofile 加载，
新增三个导出：`M.locate{app,role,name,exact,showing}` → `{cx,cy,rectx,recty,w,h}`（逻辑像素
× 实时 scale 换算成真实屏幕像素）、`M.locate_all` 返回全部命中、`M.run{action=...}` 直通
`tree/find/act/text/rect`。

### 14.1 必开的开关：`QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1`

Qt 默认**不开**无障碍桥，控件根本不进树（`wx.lua a11y` 只能看到空 app）。
`desktop/bin/wx-run.sh` 里 `export QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1` 是这一整套的前提，
删掉它整棵树就没了。

### 14.2 总线探测顺序（踩过两次）

`wx-a11y.lua` 的 `ensure_ffi()` 逐个试：`AT_SPI_BUS_ADDRESS` 环境变量 →
`/run/user/1000/at-spi/bus` → `$XDG_RUNTIME_DIR/at-spi/bus` → `/run/user/0/at-spi/bus`。
两个坑：① 判存在必须用 `test -S`（`io.open` 打不开 unix socket，会把活总线当不存在）；
② root 的 `/run/user/0` 总线**也活着但是空的**，先试它 → `apps=0`，所以 1000 必须在前。

### 14.3 实测控件名（2560x1440，英文 UI，微信主窗口 0,0 1280x1440）

| 控件 | role / name | 矩形（逻辑） |
|---|---|---|
| 底栏表情 | `push button "Send Sticker(Alt+E)"` | [417,1395 28x28] |
| 底栏收藏 | `push button "Send Favorites​Item"`（含零宽字符） | [453,1395] |
| 底栏文件 | `push button "Send File"` | [489,1395] |
| 底栏截图 | `push button "Screenshot(Alt+A)"` | [525,1395] |
| 底栏语音 | `push button "Voice Input (Hold Ctrl+Super)"` | [575,1395] |
| 发送按钮 | `label "Send"` | [1220,1399 27x19] |
| 左栏 | `tool bar "Navigation"`[1,1 60x1438] 内 Weixin/Contacts/Favorites/Moments/Channels/Search/Mini Programs Panel | 60x36 一格 |
| 标题 | `label "File Transfer"` | [417,47 78x19] |
| 输入框 | `text "File Transfer"` | [421,1308 842x79] |
| 选择文件对话框的 Name 框 | `text "File name:"` | 对话框内 [88,347 432x24] |

三个匹配陷阱：`name="Send"` 用子串会先命中 `Send Sticker` → 加 `exact`（整名相等，
**只作用于 name**，role 仍子串）；`Screenshot` 会命中 `Hide window screenshot` → 用
`Screenshot(Alt`；`Send Favorites` 的名字里有个零宽字符。

### 14.4 深度：默认 30

`traverse` 原上限 12 会切掉聊天区控件（实测 13~20 层），改成 40，`find`/`locate` 默认
depth=30、max=8000（主窗口整棵树 49 个 button）。

### 14.5 a11y 坐标在 Wayland 下是窗口相对（不要当屏幕坐标用）

Wayland 下 GTK/Qt 拿不到全局坐标，**非 (0,0) 的窗口报出来是窗口相对坐标**：
「Select File」浮窗 real 在 `971,514 617x412`，a11y 报 `dialog "Select File" [0,0 617x412]`，
它的 `text "File name:"` 报 [88,347]。主窗口恰好贴在 0,0，所以主界面坐标=屏幕坐标，
只有浮窗需要加原点：`find_dlg_rect(win())` 拿到浮窗 rect，`px=dr.x+e.cx, py=dr.y+e.cy`。

### 14.6 选择文件对话框：SetFocus + 回读，替掉「等 8 秒」

症状（2026-12-17）：`wx.lua image 文件传输助手 /tmp/cur2.png` →
`wx: 选择文件对话框没关（路径没被接受？），已 ESC，未发送`。三轮粘贴（1200/2500/4000ms）
全超时。真因：**对话框起来时焦点不在 Name 框**，「Name 框自动带焦点且全选」这个前提不成立，
粘进去的路径落到文件列表上被丢掉。而且粘是**追加**的 —— 回读到的内容是
`/tmp/cur2.pnnng/tmp/cur2.png`，不清就叠字。

修法（`send_file` 第二段）：
1. `dlg_name_entry()`：`a11y_all{role="text"}` 里挑 name 含 `file name`/`文件名` 的那条。
2. `focus_name_box()`：先发 `SetFocus` action（不碰坐标，实测返回 true）；不行才按
   「浮窗原点 + 节点矩形中心」点，点前校验落在浮窗内。
3. 每轮 `M.clear()`（Ctrl+A + BackSpace）→ paste → `name_box_text()` **回读**确认 → ENTER
   → `wait_dlg(false,4000)`。回读是结构判据，日志里直接能看出路径吃没吃进去。

验收：`wx.lua image 文件传输助手 /tmp/cur2.png` → `image ok`。

### 14.7 其它走 a11y 的点（都保留像素/OCR 兜底）

`bar_pt_a11y(i)`（底栏五键按上表名字取，矩形闸：x 在侧栏右且在窗内、cy 在窗底 120px 内）、
`send_pt_a11y()`（`label "Send"` exact）、`input_pt()`（role=text，cy 在 h-200..h-24）、
`header_is()`（顶栏 role=label 扫不到才 OCR）。`a11y` 不可用（树空/FFI 失败）时全部照旧回退
到常量像素，不 error。常量也按实测更新过：`SB=401`、`LIST_X1=398`、`ICON_X={430,466,502,538,588}`。

自检：`luajit /opt/desktop/bin/wx.lua probe` 现在打 a11y 段，
输出「落点 输入框(842,1347) 文件夹(503,1409) Send(1233,1408)（a11y）」+「常量与实测一致」；
`wx.lua a11y` 直接列全树（`wx.lua a11y Send` 按名字过滤）。

### 14.8 性能：一次遍历的快照 + TTL 复用（解决「每问一次全树 2.2s」）

问题：无障碍树 1100+ 节点，**每个节点 1~3 次 D-Bus 往返**（Role/Name/Extents/States），
一次全树扫描实测 2.2s wall（CPU 才 0.67s，全在等 Qt 的 accessibled 桥）。而 `wx.lua`
一次 `open` 要问三遍（会话行 / 标题 / 底栏），`wait_header` 还是 250ms 一轮 —— 逐次
全扫必然第一轮就超时（实测 `open` 点了行却 `wait_header` 超时）。

做法（`desktop/bin/wx-a11y.lua`）：

1. **`build_snapshot(app, args, ttl)`**：一次 traverse，对每个节点只取 Role；只有
   role 在 `SNAP_ROLES`（label/button/push button/text/list item/list/tool bar/
   entry/menu item/combo box/page tab/table cell/tree item/text frame…）里的
   才继续取 States+Name+Extents，记进 `nodes[]`（含 path/role/name/rect/showing）。
   容器类节点（filler/panel/frame）一次往返就过，省掉 2/3 的调用。
2. **`SNAP_CACHE[pid|app]` + `ttl_ms`**：`wx.lua` 侧 `A11Y_TTL = 1000`，
   `a11y_rect` / `a11y_all` 默认带上 → 同一窗口内 `header_is`、`list_item_a11y`、
   `bar_pt_a11y`、`input_pt` 共用同一份快照。实测：建快照 1.07s CPU / ~2.2s wall，
   **同窗口内后续查询 2ms**。
3. `M.locate` / `M.locate_all` 改为查快照（`path=` 那条路仍走 walk_path）；
   `actions.find/tree` 的 CLI 调试路径保持原样（要显示 actions/states）。
4. 顺带：`find_matches` 里 role 先判、命中才取 name（非命中节点省一次 Name 往返，
   约 -40%）。

注意 TTL 是有代价的：**1s 内的界面变化看不见**（刚点完一行、1s 内查标题可能还是旧值）。
`wait_header` 的轮询因此天然要跨 1~2 个 TTL 周期才看到新标题，别把轮询超时压到 1s 内。

### 14.9 `open` 走 a11y：按会话行**名字前缀**点，不靠「置顶第一行」

`list_item_a11y(name)` → `a11y_all{role="list item"}`，再按屏幕区域筛
（cx 在左栏 `r.x..r.x+sbm` 且 cy > r.y+70 —— 聊天区的消息气泡也是 list item），
行名形如 `"File Transfer Pinned to top [Photo]  14:11 "`，**会话名一定在最前**，
所以用 `list_item_name_match` 前缀比对（+ `NAME_ALIAS`），不用双向 find
（双向 find 会让「abc」命中别人预览里的 abc，点错人）。点 `rr.x + min(120, w/2)`
（落在会话名上，不是头像），然后 `wait_header(name)`。

**点到行但标题没对上时不再补第二下**：下面还有「固定第 1 行」和「OCR 认名」两条路，
各自会再点一次 → 同一行两下 = 双击 → 微信单开独立会话窗把主窗顶掉（§9.1）。
所以 a11y 分支失败就 `return false`，日志里写清点了哪行。

验收（123，2026-12-17 17:1x）：`wx.lua open 文件传输助手` → `open ok` 4.4s；
`wx.lua send 文件传输助手 "…"` → `send ok ts=…` 6.0s；`wx.lua probe` → 常量与实测一致。

### 14.10 左栏 rail（聊天/通讯录/收藏/朋友圈/视频号/搜一搜/小程序）也走结构定位

之前 `wx.lua` 里**没有** rail 导航代码（要换 tab 只能手点/OCR），这次补上：
`wx.lua rail <key>`（`chat|contacts|favorites|moments|channels|search|mini`）。

AT-SPI 里七枚 tab 是 `button`，名字和矩形（123 英文 UI，2026-12-17 实测）：

| key | 按钮名 | 矩形 |
|---|---|---|
| chat | `Weixin` / `微信` | [1,97 60x36] |
| contacts | `Contacts` / `通讯录` | [1,145 60x36] |
| favorites | `Favorites` / `收藏` | [1,193 60x36] |
| moments | `Moments` / `朋友圈` | [1,241 60x36] |
| channels | `Channels` / `视频号` | [1,289 60x36] |
| search | `Search` / `搜一搜` | [1,337 60x36] |
| mini | `Mini Programs Panel` / `小程序` | [1,385 60x36] |

控件名只是随 UI 语言变，**中英文是一一对应的翻译**（123 是英文 UI），所以代码里只有
一张 `EN_ZH` 翻译表（`wx.lua`）+ `en_zh("Contacts") → { "Contacts", "通讯录" }`，
候选就这一对，不堆同义别称（早先 `{ "Send Sticker", "Emoji", "表情" }` 这种自造兜底名
已删）。底栏五枚与 `Send` 同理。

- `rail_pt_a11y(key)` 取的矩形必须**落在最左 80px 且宽 <= 80**（左栏以外同名按钮，
  比如菜单里的 Contacts…，不算），否则记 trace 退回固定 y 常量（`chat=115, contacts=163,
  favorites=211, moments=259, channels=307, search=355, mini=403`，x 取 `r.x+31`）。
- **新增落点区 tag `rail`**（`CLICK_TAGS` 里第 5 个）：`click_in_range` 要求
  `r.x..r.x+80` 且 `y <= r.y+900`。底部 `Mobile`(1357) 和 `More`(1405，就是 ☰) 刻意
  不在 `RAIL_NAMES` 放行表里 —— ☰ 是「☰ → 设置 → 账号与存储 → 退出登录」的源头，
  不给自动化开这条路（传 `rail more` 直接 die）。
- 验收（123）：`wx.lua rail contacts` → `rail contacts ok（a11y 31,163）`，截图确认
  切到通讯录（rail 第 2 枚高亮）；`wx.lua rail chat` → 切回；`wx.lua rail more` → 报错
  退出 1。之后 `wx.lua open 文件传输助手` → `open ok`。

### 14.11 `copy`（取正文）改走 a11y 直读 + 清掉盲 ESC +
at-spi 总线随会话起来（2026-12-17 18:1x，**修掉「每次都弹退出登录」**）

三处一起改，事故链才断得干净：

1. **聊天区的消息气泡在 AT-SPI 里就是 `list item`，`name` 是正文**
   （123 实测：`list item "ping 1803"`、`list item "#lite: 杭州今天（12/17）小雨…"`、
   `list item "Image"`）。左栏会话行也是 `list item`，用 `cx > r.x + sbm` 分开，
   纯时间戳（`18:03`）用模式剔掉，取 `cy` 最大的那条。
   `M.copy_last` 现在**先走快路**：`header_is(name)` 命中（已经在该会话里）→
   `last_msg_a11y` 直接读，**零点击、零按键、零剪贴板**；读不到才落回右键复制老路。
   实测：`wx.lua copy 文件传输助手` → `#lite: pong 1803` / `链测 1817 发消息`，
   进程内 ~1s（树扫描），比右键那套快且一个鼠标事件都不发。
2. **删掉 `copy_last` 重试轮里那发无条件 ESC**（原「收掉可能还挂着的右键菜单」）。
   菜单真挂着的场合 `copy_once` 自己已经按过 ESC（`appeared` 分支）；剩下的场合
   ESC 打在**微信主窗**上 → 微信弹「You won't be notified… Log out?」浮窗。
   18:05 的现场（debug 账本 `vm> key ESC` 两连发 → 14s 后 `cancel_exist` 看见
   floating_con 330x231）就是这么来的。
3. `cancel_exist` 路 A（sway 树里有微信浮窗）不再「把焦点交给浮窗再 ESC」，
   直接调 `M.dlg_cancel()`（几何点 (0.679,0.686)，0.9s 收掉，一个键都不按）。
4. **at-spi 总线要随会话起**：`dbus-run-session` 起的是私有 session bus，
   `at-spi-bus-launcher` 只有有人向 `org.a11y.Bus` 要地址时才被激活、才建出
   `/run/user/1000/at-spi/bus`。`wx-session.sh` 现在在 `exec sway` 之前先
   `dbus-send --session --dest=org.a11y.Bus /org/a11y/bus org.a11y.Bus.GetAddress`。
   总线不存在时 `wx-a11y.lua` 的 `ensure_ffi` **直接抛错**（返回 nil 走回退），
   不再落到 `atspi_init` —— libatspi 连不上会 `dbind-ERROR **` **abort 进程**
   （不是 Lua error，pcall 兜不住；18:04 wx-bridge 三次重试全被打死、游标停 0）。

验收（123，18:17）：`send` ok 5.6s、`image` ok 8.6s、`file` ok 8.7s、
`copy` 直读正文 1s；18:16 bridge 一轮 `ping 1803` → a11y 取正文 → 回
`#lite: pong 1803` → serve 投递，游标 `n=1` 推进。


### 14.12 「每次都弹退出登录」的根因实锤（2026-12-17 18:18，123 实验）

**ESC 在微信主窗上就是「退出登录」**，不是「关菜单/关面板」：

```
floating_con []                    # 发之前
wx.lua key ESC                     # 只发这一条键，主窗无任何菜单
floating_con [('wechat', 330x231 @1115,604)]   # 2s 后：You won't be notified… Log out?
wx.lua dlg-cancel → cancelled      # 几何点 (1339,762)，浮窗消失
```

所以只要有任何一发 ESC 落到主窗，屏上就多一个退出确认框（且它盖住聊天区，
后续点击还有落进同色绿钮的风险）。18:05 的 debug 账本完全对得上：
`18:05:02 菜单弹了但不认 → ESC` → `18:05:03 又一发 ESC（copy_last 重试轮那句
无条件 ESC，菜单没弹也照发）` → `18:05:14 cancel_exist 看见 floating_con con_id=8`。
`copy` 是每条新消息的必经步骤，当时右键菜单那条路 100% 失败、每次都补 ESC
→ 「每次都弹」。

**ESC 审计（改完只剩 1 处，且带门禁）**：
| 位置 | 原状态 | 现在 |
|---|---|---|
| `copy_last` 重试轮 | 无条件 ESC | 删（不按键） |
| `copy_once` appeared 分支 | 菜单弹了但不认就 ESC | 删（一个键都不按，残影留给下次点击） |
| `cancel_exist` 路 A（sway 树有浮窗） | 焦点给浮窗 + ESC×2 | 改 `dlg_cancel()` 几何点 |
| `cancel_exist` 路 B（OCR 兜底） | `focus_wx()` 后 ESC×2 | 同上，改 `dlg_cancel()` |
| `send_file` 底栏候选点击 | 点完没起框就 ESC | 删（对话框没起，焦点在主窗 → 不发键） |
| `send_file` 路径没被接受 | 无条件 ESC | 门禁：`wait_dlg(true,800)` 框**还在**才 ESC |

验收（18:19）：`copy` 直读正常、`image` ok、sway 树 `floating_con []`（无退出框）。

## 15. 打包发到新盒子（离线安装包，2026-12-17）

微信本体不再靠 `curl … WeChatLinux_arm64.deb && apt install`（203M deb → 解得 718M，
还得再手动砍 346M 的 `RadiumWMPF/`）。现在从装好的盒子直接打成一个**解包即装**的 tarball：

```bash
tools/pack-wechat.sh                  # 默认从 root@192.168.1.123 打包「只要微信本体」
# → dist/wechat-4.1.13.29-arm64-<日期>.tar.xz   (62M，解包 233M，30 个文件)
tools/pack-wechat.sh --full           # 全量（只剔 RadiumWMPF）→ 约 120M（373M 解包）
# 换机器：tools/pack-wechat.sh --host root@IP ；自定输出：-o /tmp/x.tar.xz
```

**体积**：gzip 165M → xz -9 76M（只换算法）→ 再剔「盒子用不到的功能」**62M / 解包 233M**
（官方 deb 解包 718M）：

| 剔掉 | 省 | 缺了会怎样 |
|---|---|---|
| `RadiumWMPF/`（自带浏览器内核） | 346M | 小程序/公众号/聊天链接/视频号打不开 |
| `XEditor/` `XFile/` `ocr_model/` | 84M | 文档编辑器、文件预览、图片提取文字不可用 |
| `libvoipCodec/Channel/Comm`（**换成空壳 so**） | 20M | 语音/视频通话不可用（盒子没麦没摄像头） |
| `vlc_plugins/` `wxplayer` `libvlc*/libvlccore*` | 10M | 聊天里放不了视频（**图片/文件发送不走 VLC**） |
| `libwxocr.so` + `wxocr` | 27M | 图片提取文字（`ocr_model` 本来就不带，留着也用不了） |

**登录 / 聊天 / 发文字 / 发图片 / 发文件都不受影响。**

- 三个 `libvoip*` 写在主程序 `DT_NEEDED` 里，直接删 = 加载期 `cannot open shared object` 起不来；
  所以 `pack-wechat.sh` 的 `slim_stub()` **按原库符号表生成同 soname、同符号名的空壳 so**
  （函数空实现、数据零填充，aarch64 交叉编 32K/12K/48K 替 19M/1.5M/0.5M）。真调到语音视频才走进空实现。
- 缺 `XEditor`/`XFile`/`ocr_model` 不影响启动：123 现役 `wechat` 进程 maps 里只有顶层 `lib*.so`，
  `wxocr`/`wxplayer`/`wxutility` 子进程也没映射它们，属于按需加载。

**装到新盒子**（两条命令）：

```bash
scp dist/wechat-4.1.13.29-arm64-<日期>.tar.xz root@<新盒子>:/tmp/
ssh root@<新盒子> 'mkdir -p /tmp/wxpack && tar -xJf /tmp/wechat-*.tar.xz -C /tmp/wxpack && sh /tmp/wxpack/install.sh'
```

`install.sh`（`desktop/deploy/wechat-install.sh`，打包时塞进 tar 根部）做的事：
- 校验 `uname -m` = aarch64，缺 `opt/wechat/wechat` 就退出
- `apt-get install` 逐包补依赖：`fonts-noto-cjk`（deb 里的硬依赖，缺了界面方块）、
  以及 `ldd /opt/wechat` 实测出来的 26 个包（libnss3/libnspr4/libdbus-1-3/libglib2.0/
  libfontconfig1/libfreetype6/libbrotli1/libpcre2-8-0/libpng16/libcap2/libsystemd0/…）。
  t64 与旧名各给候选（`libglib2.0-0t64`/`libglib2.0-0`、`libpng16-16t64`/`libpng16-16`），
  装不上先跳过，最后 `ldd` 复查找真缺的
- 把 tar 里的 `opt/` 和 `usr/` 解到 `/`（`/opt/wechat`、`/usr/bin/wechat` 软链、
  `wechat.desktop`、7 张图标、`changelog.gz`），最后再 `ldd` 扫一遍 `not found`
- 已有 `/opt/wechat` 时**拒绝**（要覆盖重装加 `--force`）

**包里没有 / 故意剔掉的**（`pack-wechat.sh` 走 `dpkg -L wechat` 清单，再过滤）：

| 剔掉 | 为什么 / 后果 |
|---|---|
| `XEditor/` `XFile/` `ocr_model/`（84M） | 三个按需加载的附属件，默认剔（`--full` 才带）。缺了只影响图片提取文字/文档预览/编辑器，主流程不受影响；dpkg 清单里的空目录也一并清掉 |
| `libvoipCodec.so`/`libvoipChannel.so`/`libvoipComm.so`（20M → 空壳 92K） | 语音视频编解码。**不能直接删**（主程序 `DT_NEEDED`），换成同符号空壳 so；缺功能不影响登录/图文 |
| `vlc_plugins/` `wxplayer` `libvlc*` `libvlccore*`（10M） | 聊天里的视频播放器（VLC 插件 + 子进程），默认剔 |
| `libwxocr.so` + `wxocr`（27M） | 图片文字识别（`ocr_model` 不带，它也没用），默认剔 |
| `RadiumWMPF/`（346M）+ `com.tencent.wechatappex.desktop` + `wechat-browser.png` | 微信自带浏览器内核。删了 → 登录/聊天/传文件正常，小程序·公众号·聊天链接·视频号打不开（`chrome.md` §16.8）。装完 `/opt/wechat` 372M 而不是 718M |
| `~/.xwechat`（登录态，132M）、`~/xwechat_files`（聊天记录，210M） | 个人信息目录，本来就不在 `/opt/wechat`；脚本另有白名单，只收 `/opt/` 与 `/usr/`，并断言包里没有 `.xwechat`/`xwechat_files`/`WeChatAppEx` |
| `/opt/wechat/bin/wx-detect.lua` | 盒上残留的旧份（11K，md5 与 `/opt/desktop/bin/wx-detect.lua` 不同）。规范份在 `/opt/desktop/bin`，由 `tools/deploy-opt.sh` 推；不在 dpkg 清单里，天然进不来 |

**包里还缺的东西（不是 wechat 安装包的活，归 `tools/deploy-opt.sh`）**：
sway/foot/at-spi2-core 等桌面依赖、`/opt/desktop/wechat.conf`、`wx-*.lua`、`wx-run.sh`、
box 用户。新盒子顺序：先 `tools/pack-wechat.sh` 装 `/opt/wechat`，再
`tools/deploy-opt.sh --host root@<IP>`（含 `--bootstrap` 自举三件套）推桌面件。

**验收（2026-12-17，123 上实测）**：
- 精简包 62M / 30 个文件 / 解包 233M；`ldd` 扫 `wechat`、`lib*.so*`、`wxutility` **无 `not found`**（空壳 so 的 `SONAME`/导出符号数与原库一致：142/2/153）
- **启动实测**（headless sway + 虚拟指针，`HOME` 用干净临时目录）：解出来的 `/var/tmp/wxtest4/opt/wechat/wechat` 起得来，sway 树出现
  `app_id=wechat` 的 `Weixin` 窗，grim 抓到「Scan to log in」二维码页（与未裁剪版逐像素同尺寸/同布局）——说明空壳 `libvoip*` 与删掉的 VLC/OCR 没影响启动
- `sh install.sh` 命中「已存在 /opt/wechat」拒绝，`rc=1`
- 解包要 `tar -xJf`（GNU tar + xz-utils，debian 自带）
- `/usr/bin/wechat` 软链不在 deb 文件清单里（是 deb `postinst` 里 `ln -snf` 建的），
  `pack-wechat.sh` 自己补进包（`usr/bin/wechat -> /opt/wechat/wechat`）

**NAS 留档**：包同时传到 NAS WebDAV `http://192.168.1.53:5005/sata11-18072858035/app/`
（`wechat-4.1.13.29-arm64-20261217.tar.xz`，64575512 字节，sha256 `b8e8a822…cdfa00`，
回读比对一致）。新盒子直接 `curl -u <nas用户> -O <URL>` 拉下来解即可。

需要小程序/视频号的那种盒子：别用这个包，照 `chrome.md` §16.3 拉官方 deb（会带回 718M 含浏览器内核）。

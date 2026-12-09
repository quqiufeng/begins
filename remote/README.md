# 盒子控制面：OpenResty + Lua，一条 HTTP 打通全盒自动化口

盒子上原来每个 app 各有一个「一行 JSON / unix socket」的自动化口（桌面、keybd、
mpv、阅读器、播放器），散在 `/tmp/*.sock`，谁也记不住协议。现在收敛成**一个
OpenResty 进程里的两层 Lua**：

```
        手机浏览器             agent / lite / shell 脚本
        http://<ip>:8081/      curl 127.0.0.1:8080/api/…
              │                        │
              │   8081 页面站点         │   8080 /api/ 控制面
              └───────────┬────────────┘
                          ▼
                 nginx worker（user root）
                          │
              ┌───────────┴────────────┐
              │  remote.lua            │  页面/截图，白名单键名
              │  feed.lua              │  执行过程流（读会话文件，不连 socket）
              │  api.lua → bridge.lua  │  后端注册表 + 策略闸
              └───────────┬────────────┘
                          ▼  unix socket（root 0600）
   desktop-automation.sock  keybd.sock  m.sock  play.sock  native-reader-…
     桌面/图标/截图          遥控键     mpv     播放器      阅读器
```

关键点：

- **外部只学一种协议**：HTTP + JSON。socket 路径、每家的命令表、谁在线，全由
  `bridge.lua` 的后端注册表兜住；不用知道 mpv 是 JSON IPC、keybd 是行协议。
- **能力只放一层**：`bridge.lua` 是最外层的全局禁发闸（`POWER`/`QUIT`/`app.quit`
  这类永不放行，靠 `bridge.policy` 才开），各 backend 自己的白名单仍在，闸只放宽不越权。
- **不是常驻守护**：没有自建 unit 轮询、没有后台进程。请求进来才 connect、跑完就关，
  socket 不在就回 `online:false`。停掉 openresty 盒子行为与从前完全一样。
- **配置只在一个文件里**：`/opt/remote/conf/bridge.policy` 管禁发名单，改完 reload
  生效（`lua_code_cache on` 保证「reload 才生效」不被热读破坏）。

- **页面能力随装机一起到位**：8081 的手机页不只是一个遥控器，还带「/api/feed」执行
  过程流 / 回复卡 / 思考流 / 大图查看器（见 4.1）。这些不是额外服务，就是 `install.sh`
  装下去的 `www/index.html` + `lua/feed.lua`，装了 openresty 站点就有了。

8081 那个手机遥控页只是这套控制面的**一个客户端**（见第 4 节），能力是它的子集。
不过它现在已经不只是遥控器了：能直接输一句话敲进 lite（`/api/send`，4.2），
再用执行过程流（`/api/feed`，4.1）看 lite 每一步在干什么、最后回了什么。
两条都不需要额外服务 —— 就是 `install.sh` 装下去的 `www/index.html` + `lua/*.lua`。

---

## 0. 全量部署清单与一键自检（先看这里）

这套控制面不是"装一个包就好"，而是**五层拼起来**，缺任何一层都只表现为
「二维码不显示 / h5 遥控点了没反应 / lite 应用起不来」，看不出缺的到底是哪块：

| 层 | 内容 | 来源 | 缺了会怎样 |
| --- | --- | --- | --- |
| ① 底座 | `openresty` 包 + `openresty.service` enabled | apt 源（§2.2） | 8080/8081 都不通，两个二维码全是空图 |
| ② 站点 | `site-setup.conf`(8080) / `site-remote.conf`(8081) + `nginx.conf` 里 `include` 与 `lua_package_path` + `user root;` | `remote/install.sh` | 端口在但 404；或 worker 连不上 root 的 socket → h5 全哑 |
| ③ 现场文件 | `/opt/remote/{www,lua,conf}`：`index.html`（h5 遥控页）、`setup.html`（配置页）、`tsanger.woff2`（中文字体）、`remote.lua`/`feed.lua`/`setup.lua`/`qr.lua`/`bridge.lua`/`api.lua`、`bridge.policy` | `remote/install.sh` | 页面 200 但白屏/无字体；`/qr.png`、`/api/*` 404 |
| ④ 被控 unit | `desktop` `keybd` `lite-serve`（+ `vmoused`） | `tools/deploy-opt.sh` | 二维码能显示、按键发出去没人接 → **h5 遥控"用不了"** |
| ⑤ lite 树 | `/root/.local/share/lite`（`tools/lite`、`lua/`、`bin/`）+ `/root/.local/share/lite/ws` 工作区 + `/root/lite.sh` | 盒子 lite 安装 | 桌面点「lite」直接退：`cd /root/.local/share/lite/ws` 落空、`/root/.local/share/lite/tools/lite` 不在 |

**两个二维码各有出处，别混**：

| 桌面格子 | 图从哪来 | 内容 | IP 变了怎么办 |
| --- | --- | --- | --- |
| Deepseek（更新 Key） | `/opt/desktop/assets/icons/qr.png` **预生成文件** | `http://<本机IP>:8080/` | 要重出：`/opt/desktop/tools/gen-qr.sh http://<IP>:8080/`（`check.sh --fix` 会自动做） |
| 遥控 | **现问**本机 openresty `8081 /qr.png` | `http://<本机IP>:8081/` | 不用管，`qr.lua` 每次按请求的 host 现场出图 |

> 两张都白底黑块（反色一半手机扫不出）。「遥控」那张取不到时桌面只报错不缓存旧图。

### 0.1 一键自检

```sh
cd ~/kernel/remote
./check.sh                       # 检查 123（默认）
HOST=192.168.1.121 ./check.sh    # 检查 121
./check.sh --fix                 # 顺手补安全项：建 /root/.local/share/lite/ws、重出桌面 8080 二维码
```

`check.sh` 只读（除 `--fix` 的两处），按 ①→⑤ 依赖顺序逐项判定，末尾给
`✅ / ⚠️ / ❌` 合计；有 ❌ 时退出码 1，可以直接塞进开机自检或 CI。
它检查的正是上面五层，外加三条容易漏的隐性前提：

- `/api/box` 里 `desktop` / `keybd` **在线**（socket 在不在，比 `systemctl is-active` 更准）
- `POST /api/keybd/key`、`POST /api/desktop` 真回 `{"ok":true}`（h5 遥控的端到端验证）
- `dev.tty.legacy_tiocsti = 1`（`/api/send` 往 lite 敲字的内核开关）

真实判例（2026-12-04，123 上重装一遍后跑出来的）：

```
❌ keybd.service = inactive  →  h5 按键 connection refused
⚠️  /root/.local/share/lite/ws 不存在     →  lite.sh 的 cd 落到 /
❌ 桌面 h5 页 200 但按键失败   →  根因还是上面那条 keybd
```

修法就两句：`systemctl start keybd`、`mkdir -p /root/.local/share/lite/ws`
（`desktop/deploy/lite.sh` 现在自己会 `mkdir -p`，装机后不必手补）。

### 0.2 从零装一台（新盒子 / 121）

```sh
# 1) 底座
#    按 §2.2 装 openresty（aarch64，Debian bookworm 源），不用手工改 nginx.conf
# 2) 两个站点 + 页面 + lua
cd ~/kernel/remote && HOST=192.168.1.121 ./install.sh
# 3) 被控 unit + 播放器/桌面/lite 部署（含 desktop/keybd/lite-serve/vmoused）
cd ~/kernel && HOST=192.168.1.121 tools/deploy-opt.sh --push
# 4) 自检
cd remote && HOST=192.168.1.121 ./check.sh
```

**121 现状（2026-12-04）**：`/opt` 下没有 `remote`，**openresty 未装**（`systemctl is-enabled
openresty` → not-found），8080/8765 上跑的是别的进程 —— 也就是说 121 目前**只有本地应用，
没有 h5 控制面**；要 h5 遥控就按上面四步走一遍。

---

## 1. 控制面统一桥 bridge.lua（8080 `/api/`）

`remote/lua/bridge.lua` 把盒子上所有「一行 JSON / unix socket」的自动化口登记成
一张表，`remote/lua/api.lua` 再把它翻成 HTTP。目的：**外部（agent / 脚本 / 手机）
不用知道每个 app 的 socket 在哪、协议长什么样，一个 HTTP 口就能接管整台盒子。**

| 文件（仓库） | 装到盒子 | 作用 |
| --- | --- | --- |
| `remote/lua/bridge.lua` | `/opt/remote/lua/bridge.lua` | 后端注册表 + 连接/调用/快照，`require "bridge"` |
| `remote/lua/api.lua` | `/opt/remote/lua/api.lua` | `/api/` 的 `content_by_lua_file` 入口 |

### 1.1 已登记的后端

| backend | socket | 能发 |
| --- | --- | --- |
| `desktop` | `/tmp/desktop-automation.sock` | `ping list state brief digest click key call`（`app.capture` / `app.goto` / `app.rescan` / `app.size` / `app.key`） |
| `keybd` | `/tmp/keybd.sock` | `state apps key focus reload rescan`（与真遥控等价） |
| `mpv` | `/tmp/m.sock` | mpv JSON IPC：`get_property` `set_property` `script-message` `playlist-next/prev` `seek` `loadfile` `screenshot` |
| `reader` | `/tmp/native-reader-automation.sock` | `ping state page click call list` |
| `player` | `/tmp/play.sock` | `ping state pause resume seek` |

离线不算错：socket 不在就 `online:false` + `error`，其它后端照答。

### 1.2 HTTP 口

| 接口 | 说明 |
| --- | --- |
| `GET /api/box` | 全盒子快照：各后端存活、keybd 焦点、`now_playing{media_title,playlist_pos,pause,time_pos,duration,volume}` |
| `GET /api/backends` | 后端清单（名字/协议/socket/在线/命令表，`?probe=1` 连 `list` 一起取） |
| `POST /api/<backend>` | body `{"cmd":"…", …}` |
| `POST /api/<backend>/<cmd>` | body 就是该命令的参数（JSON 或 `-d k=v` 表单） |
| `GET /api/<backend>/<只读>` | `state list ping brief digest apps`，参数走 query |

配置页自己的 `= /api/state`、`= /api/key`、`= /api/models`、`= /api/health` 在
`conf/site-setup.conf` 里是**精确匹配**，优先于 `/api/` 前缀，语义没变（`/api/state`
仍是配置页状态，快照在 `/api/box`）。

```sh
curl -s 127.0.0.1:8080/api/box
curl -s -X POST 127.0.0.1:8080/api/keybd/key   -d '{"name":"RIGHT"}'
curl -s -X POST 127.0.0.1:8080/api/desktop     -d '{"cmd":"click","id":"select.音乐"}'
curl -s -X POST 127.0.0.1:8080/api/desktop/call -d '{"fn":"app.capture","args":{"path":"/tmp/a.png"}}'
curl -s -X POST 127.0.0.1:8080/api/mpv -d '{"cmds":[{"cmd":"set_property","name":"volume","value":60}]}'
curl -s -X POST 127.0.0.1:8080/api/mpv/get_property?name=volume
```

### 1.3 授权

`/opt/remote/conf/bridge.token` 存在时（`BRIDGE_TOKEN_FILE` 可改），非回环请求必须带
`Authorization: Bearer <token>` 或 `?token=`；回环（127.0.0.1 / ::1）免 token，
盒子上的 agent、lite、shell 脚本直接 `curl 127.0.0.1:8080` 就行。文件不存在 = 不校验。

### 1.4 加新 app

新 app 提供一个 unix socket（照 `desktop/core/automation.lua` 的一行 JSON 协议最省事），
然后在 `bridge.lua` 末尾补一行 register，HTTP 立刻可用，nginx/`api.lua` 都不用动：

```lua
def("photo", {
    sock  = "/tmp/photo-automation.sock",
    proto = "line",                 -- line | mpv
    desc  = "相册：list/state/click/call",
    cmds  = { "list", "state", "click", "call" },
    caps  = { click = { "^nav%.[a-z]+$", "^select%." },
              calls = { "^photo%." } },
})
```

`caps` 只是第二道闸：真正的裁决仍在进程内（`automation.lua` 的 `CAPS`），
桥不新增能力面。

### 1.5 全局禁发闸 bridge.policy（改完 reload 生效）

`bridge.lua` 里有一层「任何 backend 之前」的全局闸，放在最外层是因为同一个动作换个
接口就能绕过：`desktop/key` 挡 `POWER`，`keybd/key` 却直接透传等于白挡。

默认禁发（不存在策略文件时）：

| 类型 | 内容 |
| --- | --- |
| key | `POWER` `SLEEP` `QUIT` `EXIT` `RESET` |
| call | `app.quit` `app.shutdown` `app.reboot` |
| click | `nav.quit` `view.quit` `app.quit` |

放开靠 `/opt/remote/conf/bridge.policy`（源文件 `remote/bridge.policy`，install.sh 只在缺失时补默认，不覆盖现场改动）：

```
allow_keys = POWER,SLEEP     # 从默认禁发集合里放开这几个
deny_keys  = POWER,SLEEP     # 整个替换默认禁发集合
```

**策略只在模块加载时读一次，改完必须 reload 才能生效**（这是有意的：不给热加载口子，
免得改配置文件就等于运行时改权限）：

```
systemctl reload openresty        # 或 /usr/local/openresty/nginx/sbin/nginx -s reload
```

实测（123）：默认 `QUIT` → `capability denied`；写入 `allow_keys = QUIT` 不 reload 仍是
denied，reload 后同一请求放行到 keybd（`{"ok":false,"error":"unknown key: QUIT"}`，
是 keybd 自己的拒绝，说明闸已让路）；`desktop/key QUIT` 依旧 denied，因为 desktop
backend 自己 `caps` 里没有这个键——全局闸只放宽，不越过各 backend 的白名单。

环境变量 `BRIDGE_ALLOW_KEYS` 仍认，但它是 master 进程环境，改它要 restart 而非 reload。

两个 server 块都显式写着 `lua_code_cache on;`（8080 配置页、8081 遥控页）。不依赖默认值：
`off` 会让每个请求重新编译 Lua 并重新 `require` 模块，既慢，又会把 `bridge.policy`
变成「每请求热读」——那套「改完必须 reload」的语义就白设了。所以 `off` 只能是临时调试，
调完必须改回 `on` 再 reload。

## 2. 依赖：OpenResty

只要 OpenResty 本身（自带 nginx + LuaJIT + `ngx.socket` + `lua-cjson`），
不需要 opm / luarocks / 任何第三方 lua 模块。

### 2.1 盒子跑的是什么

| | 123 = `x98h` | 121 = `x96src` |
| --- | --- | --- |
| 系统 | Armbian 26.11.0 trixie（arm64） | Armbian trixie（arm64） |
| 包 | `openresty 1.31.9.1-1~bookworm1` | 同（装法一样） |
| 装在哪 | `/usr/local/openresty` | 同 |

`/usr/local/openresty/bin/openresty -v` → `openresty/1.31.9.1`。

### 2.2 官方 apt 源装（aarch64 + Debian 12/13）

⚠️ **官方仓库没有 trixie**，最高只到 `bookworm`。盒子是 trixie，所以 codename
要**显式写 `bookworm`**（装出来包名才有 `~bookworm1` 后缀），ABI 兼容，实测正常跑。

```sh
# 前置
apt-get update
apt-get -y install --no-install-recommends wget gnupg ca-certificates

# GPG key（Debian >= 12 走 trusted.gpg.d）
wget -O - https://openresty.org/package/pubkey.gpg \
  | gpg --dearmor -o /etc/apt/trusted.gpg.d/openresty.gpg

# arm64 源，codename 固定 bookworm
echo "deb http://openresty.org/package/arm64/debian bookworm openresty" \
  > /etc/apt/sources.list.d/openresty.list

apt-get update
apt-get -y install --no-install-recommends openresty
```

装 amd64 就把 `arm64/debian` 换成 `debian`。
如果机器上已有发行版自带 nginx 在跑，先 `systemctl disable --now nginx`，否则 80 端口冲突。

装完的目录：

```
/usr/local/openresty/bin/openresty        # 命令行（-v / -t / -s reload）
/usr/local/openresty/nginx/               # 前缀目录 = 下面说的 $OR
/usr/local/openresty/nginx/sbin/nginx
/usr/local/openresty/nginx/conf/          # 配置
/usr/local/openresty/nginx/logs/          # nginx.pid、error.log
/usr/local/openresty/lualib/resty/        # ngx.socket、cjson 在这里
/usr/local/openresty/luajit/
```

> 注：123 上 `/etc/apt/sources.list.d/openresty.list` 已不在（装完被清过），
> `dpkg -l openresty` 仍有包记录、`apt-cache policy` 只剩 dpkg status。
> 想收版本更新就按上面把源加回去。

### 2.3 开机自启

`apt-get install openresty` 会装好 unit 并**默认 enable**：

```
/lib/systemd/system/openresty.service      # 包自带
```

```sh
systemctl enable openresty     # 已 enable，幂等，install.sh 会再确认一次
systemctl start openresty
systemctl status openresty
systemctl reload openresty     # 改配置后用这个（install.sh 自动做）
systemctl is-enabled openresty # → enabled
```

unit 是 `Type=forking`，pidfile `/usr/local/openresty/nginx/logs/nginx.pid`，
`ExecStartPre` 会先 `nginx -t -q`，配置写错就起不来（所以改配置后先手动 `-t`）。

---

## 3. 装/更新控制系统

```sh
cd ~/kernel/remote
./install.sh                        # 默认 HOST=192.168.1.123
HOST=192.168.1.121 ./install.sh     # 装到 121
```

幂等：文件覆盖、`nginx.conf` 只补一次。可覆盖的变量：`HOST` `DST`(=/opt/remote) `OR`(=/usr/local/openresty/nginx)。

脚本做的事（一次装齐两个站点 + 控制面）：

1. 传页面 `www/index.html`、`www/setup.html` 和字体 `www/fonts/tsanger.woff2`
   （页面自包含、不引 CDN，中文字形就靠这个字体文件）
2. 传 Lua：`lua/remote.lua`（8081 页面）、`lua/feed.lua`（8081 执行过程流）、
   `lua/setup.lua`（8080 配置页）、`lua/qr.lua`（二维码）、
   `lua/bridge.lua` + `lua/api.lua`（控制面）

   传文件走 `base64 -w0 文件 | ssh … "base64 -d > 路径"`（stdin），**不要把 base64 塞进
   ssh 参数**：字体 `tsanger.woff2` 一编码就超 `ARG_MAX`，装机在第 3 行就
   `Argument list too long` 断掉。
3. 传 `bridge.policy` 到 `$DST/conf/`——**已存在则保留不覆盖**，现场调过的禁发名单不会被装机冲掉
4. 传 `conf/site-remote.conf` / `conf/site-setup.conf` 到 `$OR/conf/`（文件名与盒上一致）
5. 首次把 `$OR/conf/nginx.conf` 备份成 `nginx.conf.orig`
6. worker 改 `user root;`（要连 root-only 的 unix socket，见下）
7. `http{}` 里补 `lua_package_path "/opt/remote/lua/?.lua;;";`、`include site-remote.conf;`、`include site-setup.conf;`（各只加一次；本次装完已幂等，直接照着仓库快照长这样）
   同时把 `conf/nginx.conf` 快照传成 `$OR/conf/nginx.conf.repo`。**默认不覆盖**盒子现役 `nginx.conf`，
   要按仓库快照覆盖：`SYNC_NGINXCONF=1 ./install.sh`（先备份成 `nginx.conf.bak.<时间戳>`）
8. 旧 `lite-setup.service` 若在：停用、备份 `/root/lite-setup.service.bak`、删 unit（否则 8080 端口冲突）
9. `nginx -t` → `systemctl enable openresty` → `reload-or-restart` → 回显 `active` / `enabled` / 8081 监听

### 3.1 配置文件目录（盒子）

| 路径 | 作用 | 来源 |
| --- | --- | --- |
| `/opt/remote/www/index.html` | 8081 遥控页 | `remote/www/index.html` |
| `/opt/remote/www/setup.html` | 8080 配置页 | `remote/www/setup.html` |
| `/opt/remote/lua/remote.lua` | 8081 接口（状态/按键/媒体/截图） | `remote/lua/remote.lua` |
| `/opt/remote/lua/feed.lua` | **8081 执行过程流**（读会话 JSONL 增量） | `remote/lua/feed.lua` |
| `/opt/remote/lua/setup.lua` | 8080 配置页接口 | `remote/lua/setup.lua` |
| `/opt/remote/lua/bridge.lua` | **控制面后端注册表 + 策略闸** | `remote/lua/bridge.lua` |
| `/opt/remote/lua/api.lua` | **`/api/` 入口**（把 bridge 翻成 HTTP） | `remote/lua/api.lua` |
| `/opt/remote/lua/qr.lua` | 二维码生成 | `remote/lua/qr.lua` |
| `/opt/remote/conf/bridge.policy` | 全局禁发名单（现场可调） | `remote/bridge.policy` |
| `/opt/remote/conf/bridge.token` | 非回环请求的 Bearer token（可选，手工建） | — |
| `/usr/local/openresty/nginx/conf/site-remote.conf` | 8081 站点 | `remote/conf/site-remote.conf` |
| `/usr/local/openresty/nginx/conf/site-setup.conf` | 8080 站点 | `remote/conf/site-setup.conf` |
| `/usr/local/openresty/nginx/conf/nginx.conf` | 主配置，被改过 3 处 | `remote/conf/nginx.conf`（快照，`SYNC_NGINXCONF=1` 才覆盖） |
| `/usr/local/openresty/nginx/conf/nginx.conf.orig` | 改前原样备份 | install.sh 首次 |
| `/usr/local/openresty/nginx/conf/nginx.conf.repo` | 仓库快照落点，供 diff | `remote/conf/nginx.conf` |
| `/usr/lib/systemd/system/openresty.service` | 开机自启 unit | apt 包 |
| `/var/log/openresty-remote-access.log` | 访问日志 | conf/site-remote.conf |
| `/var/log/openresty-remote-error.log` | 错误日志（排错先看这个） | conf/site-remote.conf |

`nginx.conf` 里被加的部分（都在 `http{}` 顶部）：

```nginx
user root;
http {
    lua_package_path "/opt/remote/lua/?.lua;;";
    include site-remote.conf;
    include site-setup.conf;
```

**为什么 worker 跑 root**：两个站点的 Lua 要连的 socket 都是 root 的——
`/tmp/keybd.sock`（键）、`/tmp/m.sock`（mpv）、`/tmp/desktop-automation.sock`（桌面），
`nobody` 一律 `permission denied`。盒子是单用户设备，这个代价可接受。

---

## 4. 8081 页面接口（白名单）

手机页走的是 `remote.lua`，跟第 1 节的 `/api/` 连的是同一批 socket，只是把能力收敛成
固定几个动作（键名表 + 写死的 mpv 语义），页面**发不出任意 socket 命令**。两个例外：

- `/api/feed`（4.1）不连 socket，只读 lite 的会话文件，所以和 app 在不在跑无关；
- `/api/send`（4.2）往 lite 的 tty 敲字，等于在盒子上打字 —— 能力上限就是键盘，
  仍不是「发任意命令给某个 app」。

| 接口 | 作用 |
| --- | --- |
| `GET /api/state` | keybd 焦点 + mpv 曲目/进度/音量/歌单位置 |
| `POST /api/key {name,count}` | 发一个遥控键（名字限定在 `KEYS` 表） |
| `POST /api/media {action,delta,value,dir}` | 语义动作：`toggle` `pause` `resume` `next` `prev` `mute` `stop` `volup` `voldn` `volume` `seek` `sel` |
| `POST /api/send {text,enter}` | **把一句话敲进 lite**（TIOCSTI 注入 tty，lite 没在跑会自动拉起，见 4.2） |
| `GET /shot.png` | 当前屏：桌面在跑走 `app.capture`；播放器占 DRM 走 `grabplane` 读平面；mpv 走 mpv 自己 `screenshot-to-file` |
| `GET /api/feed?file=&off=&t_off=` | **执行过程流**：lite 这一轮都干了什么（见 4.1），返回 `{events,off,t_events,t_off}` |
| `GET /healthz` | `ok` |

`sel` 的 `dir` 只认 `up`/`down`/`play`，转成 `script-message music-select`，
交给 `pl-osd.lua` 挪光标 / 换曲。非白名单 action 直接 `unknown action`。

页面（`www/index.html`）自带的块，按从上到下：

| 块 | 行为 |
| --- | --- |
| 状态条 | keybd 焦点 + 连接点，1s 轮询 `/api/state` |
| 媒体卡 | 曲名 / 歌单位置 / 进度 / 音量，点进度条 seek |
| 上排 5 键 + 方向盘 | 位置与实体遥控器一致，长按连发（`bindHold`） |
| 指令框 | 输一句话 → `/api/send`；最近 6 条存 `localStorage`，点历史可直接重发 |
| 执行过程卡 | 发送后用返回的 `feed{file,off}` 起轮询，逐步长出每步工具调用（带转圈/耗时，点开看全量输出） |
| 回复卡 | 只显示 `say` 正文（简易 md 渲染），右上角「复制」 |
| 屏幕 | 手动「看屏幕」或「自动刷新」，点小图开大图查看器（适应/1:1，可新标签打开） |

自测（盒子上）：

```sh
curl -s 127.0.0.1:8081/api/state | head -c 400
curl -s -XPOST 127.0.0.1:8081/api/media -d '{"action":"toggle"}'
curl -s -XPOST 127.0.0.1:8081/api/send  -d '{"text":"现在几点"}'
curl -s 127.0.0.1:8081/shot.png -o /tmp/shot.png
```

### 4.1 执行过程流 `/api/feed`（页面自带，装完 nginx 就有）

手机页除了按键和截图，还能看见**这一轮 lite 到底干了什么**：你发的指令、它正在跑的
每一步（带转圈/耗时/输出）、正式回答、以及模型的思考流。这块**不是单独的服务**——
就是本次 `install.sh` 装下去的 `www/index.html` + `lua/feed.lua` 两个文件，跟着 8081
站点一起起来：不加端口、不加常驻进程、不依赖 `lite serve`。路由也不用动
`site-remote.conf`：还是 `location /api/` → `remote.lua` 的 dispatch，命中
`/api/feed` 再 `require("feed").api(reply)`。

数据来源是 lite 自己写的会话文件（运行中即时落盘）：

| 文件 | 内容 | 谁写 |
| --- | --- | --- |
| `~/.local/share/lite/sessions/<id>.jsonl` | 每行一条 `user` / `assistant(tool_calls)` / `tool` | lite 主循环 |
| `~/.local/share/lite/sessions/<id>.think.jsonl` | 每行 `{t="r",s=片段}` / `{t="end"}` / `{t="turn",n=}` | lite 主循环 tee 的推理流 |

目录可用 `LITE_SESSIONS` 覆盖。`feed.lua` 只做「从字节偏移往后读 + 翻译成事件」，
所以**轮询幂等**：客户端把上一轮返回的 `off` / `t_off` / `file` 带回来即可，
文件被换或截断（偏移越界）时服务端自动归零重读。

| 事件 | 字段 | 含义 |
| --- | --- | --- |
| `user` | `m` | 用户下达的指令 |
| `call` | `id` `name` `arg` | 正在执行的一步（还没有结果，页面据此转圈） |
| `ret` | `id` `ok` `m` | 该步结果，前端按 `id` 对回上面的 `call`；点开看全量输出 |
| `say` | `m` | 助手的正式回答（单独一张卡） |
| `done` | — | 一轮结束 |
| `think` / `think_end` | `m` | 推理片段 / 本轮思考收尾 |

单次上限：256 KB / 200 条 / 单段正文 1500 字（`say` 放宽到 6000）；
`more:true` 表示批次被上限截断，接着用返回的 `off` 再取。

返回里还有 `newest`（当前最新会话名，不传 `file` 时就是它）：lite 重启会新建会话，
前端发现 `newest != file` 就切过去从 `off=0` 重读，不用自己扫目录。
`file`/`off` 也不用自己算 —— `POST /api/send` 的成功返回里直接给了发送那一刻的
`feed{file,off}`，页面拿它起轮询，正好只看到这条指令之后发生的事。

自测（盒子上，先取签名再增量）：

```sh
curl -s "127.0.0.1:8081/api/feed" | head -c 300          # 不带参 = 最新会话、从末尾起
curl -s "127.0.0.1:8081/api/feed?file=<id>.jsonl&off=0&t_off=0" | head -c 300
```

> **坑：空表必须编成 `[]`。** OpenResty 的 `cjson` 把空 Lua 表编成 `{}`，页面那边
> `events.forEach` 会直接 `TypeError`，而且它和同一次 tick 里的状态复位在一个循环里，
> 一抛就把按键/进度刷新全带停。`feed.lua` 三个提前返回分支和正常返回都统一用
> `cjson.empty_array`，前端另有 `Array.isArray` 兜底。

### 4.2 敲字进 lite `/api/send`（页面指令框的后端）

其它 app 都有 socket，唯独 lite 是个**占着终端的前台进程**：它的 stdin 是 fbterm
pty 的对端，不在 worker 手里，没法直接写。所以这里用 `TIOCSTI` 把字符塞进 tty 的
输入队列，fbterm 读出来再喂给 lite —— 等价于在盒子上敲键盘。

```sh
curl -s -XPOST 127.0.0.1:8081/api/send -d '{"text":"把音乐换成周杰伦"}'
curl -s -XPOST 127.0.0.1:8081/api/send -d '{"text":"/status","enter":false}'
```

| 入参 | 说明 |
| --- | --- |
| `text` | 要敲的一行，**≤ 300 字节**，不许含控制字符（换行靠 `enter` 加） |
| `enter` | 默认 `true` 会在末尾补 `\r`（lite 认回车提交）；`false` 只填字不提交 |

返回：

| 字段 | 含义 |
| --- | --- |
| `ok` / `error` | 成败；失败会带原因（没 tty、打不开、ioctl 被拒…） |
| `tty` | 实际注入的 tty（`/dev/pts/N` 或 `/dev/ttyN`） |
| `via` | `lite` 直注 / `fbterm`（lite 刚起、还没 exec 的窗口期）/ `lite(新起)` |
| `lite_pid` | 目标进程 pid |
| `sent` | 成功注入的字节数 |
| `launched` | 本次为发这条指令把 lite 拉起来时，走了哪条路（见下）；没拉就是空 |
| `foreground` / `active` | 注入是否真的显示在当前 VT 上（`active` 是此刻的 `/sys/class/tty/tty0/active`） |
| `feed` | `{file,off}`，**发送那一刻**最新会话的末尾游标，直接拿去轮询 4.1 |

**找 tty 的顺序**（`lite_tty()`）：

1. `pgrep -f lua/main.lua` 里取第一个 stdin 真是 tty 的 pid（`/proc/<pid>/fd/0`
   → `/dev/pts/N` 或 `/dev/ttyN`）。不能只取第一个 pid：`pgrep -f` 会匹配到
   `io.popen` 自己那条 `sh -c`，命令行里带着同样的串。
2. 退到 `fbterm` 的 stdin（lite 刚起、还没 exec 到 luajit 的几百毫秒）。
3. 都没有 → **不假装成功**：先把 lite 拉起来，再重试注入（见下）。

**lite 没在跑会自动拉起**（遥控「返回」把 lite 退掉之后，手机上再发指令不应该
石沉大海）：

- 桌面在跑 → 发 `{"cmd":"click","id":"open.lite"}`，让它按用户点图标同一条路起
  （它先 suspend 让出 DRM master、绑 fbcon，再 `/root/lite.sh`）。列表里没有
  lite（桌面停在某个目录/预览里）就 `app.goto` 回首页重试一次。
- 桌面没在跑 → 没人和 lite.sh 抢 master，直接 `setsid /root/lite.sh`。
- 起完轮询等 stdin 变成 tty，最多 25s；超时回 504 并说明「已让桌面起 lite，但没等到 tty」。
- **借桌面的手起**，不自己 `openvt`：桌面此刻还握着 DRM master 在画自己那层，
  直接起就是两边抢主 plane —— 现象是「指令发出去了，屏幕上没反应」。

**两个必须记住的坑**：

- **payload 里绝不能带 ESC。** lite 在电视端是 `LITE_ESC_QUIT=1` 起的，空闲时 ESC
  就是退出键；先来一个 ESC 等于每发一条指令替用户按一次「返回」，lite 直接退掉，
  字符堆进没人读的队列，屏幕上看什么都没有。
- **`ioctl(fd, TIOCSTI, &c)` 第三参数是指针，不是字符值。** 内核走 `get_user(ch, p)`；
  早先直接传 `cast("char", byte)` → 从那个小地址取字节 → `EFAULT`，被误判成
  「内核没开 legacy_tiocsti」。

**前置条件**：`dev.tty.legacy_tiocsti = 1`（6.2 之后内核把它当安全后门关掉了；123 上
实测已是 1）+ worker 能拿到 `CAP_SYS_ADMIN`（现在是 `user root`）。为 0 时注入回
`EPERM`，可临时 `sysctl -w dev.tty.legacy_tiocsti=1`。

注入只保证「字符进了输入队列」，不保证 lite 一定执行 —— 所以返回里给了
`foreground`：为 `false` 说明 tty 存在但不在当前 VT（比如用户在播放器里），
页面会提示「已送入 /dev/pts/3（当前前台是 tty1）」，后续到底跑没跑，看 `feed`。

---

## 5. 已知边界

- 桌面被外部 app（音乐 / 播放器 / 阅读器）占着时它不答 `app.capture`。
  `/shot.png` 是**四级回退**：桌面 `app.capture` → mpv `screenshot-to-file` →
  播放器占 DRM 时 `grabplane` 读上屏平面再转 jpg → lite TUI 期间直接 `dd /dev/fb0`
  一屏。全失败才 503，且四种原因分开列（以前把 mpv 的错算到桌面上）。
  阅读器是 kmsdrm 直画、不经过 fbcon，最后一级未必跟得上，那一档可能真截不到。
- `/api/send` 只保证「字符进了 tty 输入队列」：lite 正在跑别的命令、或 tty 不在当前
  VT（`foreground:false`）时会排队/看不见。要确认到底执行没执行，看 `/api/feed`。
- `/api/send` 依赖 `dev.tty.legacy_tiocsti=1` + root worker；关掉这个 sysctl 注入一律
  `EPERM`。它也是这个站点唯一的「写」能力：能敲字就能敲命令，所以 8081 只该在内网。
- keybd 焦点靠 400ms 内的探测缓存，偶尔回空；页面侧在 mpv 有曲目时兜底显示 `music`。
- 端口 8081 是写死的（`listen 0.0.0.0:8081 default_server`），和 8080（配置页）/ 8765（lite serve）错开。
- **两个站点都只放局域网**，但**网段不再写死**：`listen 0.0.0.0:8081/8080`（全地址），
  边界改由 server 块里的 `access_by_lua_file /opt/remote/lua/lan.lua;` 在 access 阶段判。
  理由：8081 的 `/api/send` 能把任意文本注入 lite 的 tty，等于 root shell 入口，而
  `remote.lua` 的 `dispatch()` **没有任何身份闸**（只有 `bridge.policy` 的 capability
  闸，那个闸管的是「哪个 backend 能干什么」，不是「你是谁」）。所以「谁能连进来」就是唯一边界。
  以前这里写的是 `allow 192.168.1.0/24; deny all;`——盒子是 DHCP，换路由器/换网段就得改
  配置 reload，忘一次要么全拒要么全放。
- 判据（`lua/lancheck.lua`，LuaJIT FFI，本机 `getifaddrs()`）：
  1. 回环 → 放（本机 qr/shot/healthz 自测）；
  2. `ngx.var.server_addr`（这条连接落在本机哪个地址）必须落在**本机某块内网网卡**上，
     公网网卡上进来的直接 403（等价于「只 bind 内网网卡」，但不写死地址）；
  3. `ngx.var.remote_addr` 必须落在该网卡的真实掩码网段里（RFC1918 + `100.64/10`
     CGNAT + `169.254/16` 链路本地；公网 IP 的网卡永不授权）。
  接口列表按 worker 缓存 5s（`_G.LANCHECK_TTL` 可调），DHCP 续约最多滞后这一会儿。
  单测不用起 nginx：`luajit -e 'print(require("lancheck").allow("192.168.1.50","192.168.1.125"))'`
  （`luajit -e 'print(require("lancheck").describe())'` 看本机各接口判成了内网还是公网）。
- `listen` 显式写 `0.0.0.0:PORT`，**没有** `listen [::]:8081`，所以 IPv6 连不上
  （实测 exit 7），不会从 IPv6 侧绕过这套判定；真进来也只认 `::1`。
- 坑：`location = /healthz` 原来用 `return 200`，而 `return` 在 **rewrite 阶段**就结束请求，
  跑不到 access 阶段 → server 级 `allow/deny` 被整条绕过（白名单外的源地址仍拿到 200）。
  现已改成 `content_by_lua_block { ngx.print("ok\n") }`，走 content 阶段，边界一致。
- 鉴权现状（别被 README 旧话骗）：8080 的 `api.lua` **有** token 逻辑，但读的是
  `/opt/remote/conf/bridge.token`，**该文件不存在 = 不校验**（当前就是不存在，回环还额外豁免）；
  8081 的 `remote.lua` 里 `token` 出现 0 次。要真做身份认证，两个站都得补。
- 下面这条是历史说法，保留作参照：`/api/` 的鉴权只有一个可选的 `bridge.token`（回环免 token）。
  手机 / 跨网段访问建议只在 8081 页面上玩，别把 8080 暴露出去。
- 控制面只做「转发 + 闸」，不替 app 状态兜底：桌面睡着时 `app.capture` 会超时，
  该后端记 `online:false`，不会假报成功。
- `/api/feed` 只读 `$LITE_SESSIONS`（默认 `/root/.local/share/lite/sessions`），
  所以 worker 必须是 root；目录里没有会话（lite 一次没跑过）时回空 `events`，不算错。
- lite 重启会新建会话文件，`file` 得跟着换：不带 `file` 时每次取最新的那个，
  页面每轮都用返回值覆盖，别把旧文件名写死在客户端里。
- 思考流不是每轮都有（模型不吐推理流就没有 `<id>.think.jsonl`），`t_events` 空是常态。

---

## 6. 8080 配置页（原来的 lite-setup.service 已撤）

8080 以前是自建 unit `lite-setup.service`（`lite setup --host 0.0.0.0 --port 8080`）
常驻一个 luajit 进程；现在由同一个 OpenResty 直接吃 8080，页面和接口语义不变：

| 文件（仓库） | 装到盒子 |
| --- | --- |
| `remote/conf/site-setup.conf` | `/usr/local/openresty/nginx/conf/site-setup.conf` |
| `remote/www/setup.html` | `/opt/remote/www/setup.html`（从 lite 的 `core/setup.lua` PAGE 提取，含 `@@XX@@` 占位） |
| `remote/lua/setup.lua` | `/opt/remote/lua/setup.lua`（`content_by_lua_file`） |

接口（跟 `lite setup` 一致）：

| 接口 | 说明 |
| --- | --- |
| `GET /` | 填 key 的表单页（自包含，不引 CDN） |
| `GET /api/state` | `{ok,configured,masked,model,host,hostname,version}` |
| `POST /api/key {key,model}` | 校验形状 → 打 `/user/balance` 验活 → 合并写 `/root/.config/lite/.env`（0600，先 `.tmp` 再 rename） |
| `POST /api/models {key}` | 现取 DeepSeek `/models`（页面下拉不写死） |
| `GET /api/health` | `{ok,version}` |

出站 HTTPS 不走 lua 客户端（盒子上没有 lua-resty-http）：`setup.lua` 用
`ngx.location.capture("/_ds/…")` 打内部 location，key 由父请求的 `X-Ds-Auth`
头带进去，`proxy_ssl_server_name on` 由 nginx 校验证书；`proxy_pass` 用变量
`https://$ds_upstream/` + `resolver`，**开机没网 nginx 也能起来**，只是那时填 key
会报「网络不通」。

`remote/install.sh` 里第 4 步负责撤旧 unit：

```sh
systemctl disable --now lite-setup.service
cp -f /etc/systemd/system/lite-setup.service /root/lite-setup.service.bak
rm -f /etc/systemd/system/lite-setup.service && systemctl daemon-reload
```

回滚：把 `/root/lite-setup.service.bak` 拷回 `/etc/systemd/system/` 并
`systemctl enable --now lite-setup.service`（同时从 `nginx.conf` 去掉
`include site-setup.conf;`，否则 8080 端口冲突）。

---

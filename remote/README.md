# H5 遥控器（盒子 8081）

给盒子加一个手机能开的遥控页面：方向键 / OK / 返回 / 音量 / 歌单上下选 /
播放暂停切歌快进 / 看屏幕（截图）/ 实时状态。

打开 `http://192.168.1.123:8081/`（121 换成 `192.168.1.121`）。

实现是一个 OpenResty 站点 + 一段白名单 Lua：页面**发不出任意命令**，只能发
`KEYS` 表里列出的键名和写死的 mpv 动作。

---

## 1. 依赖：OpenResty

只要 OpenResty 本身（自带 nginx + LuaJIT + `ngx.socket` + `lua-cjson`），
不需要 opm / luarocks / 任何第三方 lua 模块。

### 1.1 盒子跑的是什么

| | 123 = `x98h` | 121 = `x96src` |
| --- | --- | --- |
| 系统 | Armbian 26.11.0 trixie（arm64） | Armbian trixie（arm64） |
| 包 | `openresty 1.31.9.1-1~bookworm1` | 同（装法一样） |
| 装在哪 | `/usr/local/openresty` | 同 |

`/usr/local/openresty/bin/openresty -v` → `openresty/1.31.9.1`。

### 1.2 官方 apt 源装（aarch64 + Debian 12/13）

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

### 1.3 开机自启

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

## 2. 装/更新遥控器

```sh
cd ~/kernel/remote
./install.sh                        # 默认 HOST=192.168.1.123
HOST=192.168.1.121 ./install.sh     # 装到 121
```

幂等：文件覆盖、`nginx.conf` 只补一次。可覆盖的变量：`HOST` `DST`(=/opt/remote) `OR`(=/usr/local/openresty/nginx)。

脚本做的事：

1. 传 `www/index.html`、`lua/remote.lua` 到 `$DST`，传 `site.conf` 到 `$OR/conf/site-remote.conf`
2. 首次把 `$OR/conf/nginx.conf` 备份成 `nginx.conf.orig`
3. worker 改 `user root;`（要连 root-only 的 unix socket，见下）
4. `http{}` 里补 `lua_package_path "/opt/remote/lua/?.lua;;";` 和 `include site-remote.conf;`（各只加一次）
5. `nginx -t` → `systemctl enable openresty` → `reload-or-restart` → 回显 `active` / `enabled` / 8081 监听

### 配置文件目录（盒子）

| 路径 | 作用 | 来源 |
| --- | --- | --- |
| `/opt/remote/www/index.html` | 页面 | `remote/www/index.html` |
| `/opt/remote/lua/remote.lua` | API 实现（状态/按键/媒体/截图） | `remote/lua/remote.lua` |
| `/usr/local/openresty/nginx/conf/site-remote.conf` | 8081 站点 | `remote/site.conf` |
| `/usr/local/openresty/nginx/conf/nginx.conf` | 主配置，被改过 3 处 | install.sh 现改 |
| `/usr/local/openresty/nginx/conf/nginx.conf.orig` | 改前原样备份 | install.sh 首次 |
| `/usr/lib/systemd/system/openresty.service` | 开机自启 unit | apt 包 |
| `/var/log/openresty-remote-access.log` | 访问日志 | site.conf |
| `/var/log/openresty-remote-error.log` | 错误日志（排错先看这个） | site.conf |

`nginx.conf` 里被加的三行（都在 `http{}` 顶部）：

```nginx
user root;
http {
    lua_package_path "/opt/remote/lua/?.lua;;";
    include site-remote.conf;
```

**为什么 worker 跑 root**：`remote.lua` 要连的 socket 都是 root 的——
`/tmp/keybd.sock`（键）、`/tmp/m.sock`（mpv）、`/tmp/desktop-automation.sock`（桌面），
`nobody` 一律 `permission denied`。盒子是单用户设备，这个代价可接受。

---

## 3. 接口（全白名单）

| 接口 | 作用 |
| --- | --- |
| `GET /api/state` | keybd 焦点 + mpv 曲目/进度/音量/歌单位置 |
| `POST /api/key {name,count}` | 发一个遥控键（名字限定在 `KEYS` 表） |
| `POST /api/media {action,delta,value,dir}` | 语义动作：`toggle` `pause` `resume` `next` `prev` `mute` `stop` `volup` `voldn` `volume` `seek` `sel` |
| `GET /shot.png` | 当前屏：桌面在跑走 `app.capture`；mpv 占屏走 mpv 自己 `screenshot-to-file` |
| `GET /healthz` | `ok` |

`sel` 的 `dir` 只认 `up`/`down`/`play`，转成 `script-message music-select`，
交给 `pl-osd.lua` 挪光标 / 换曲。非白名单 action 直接 `unknown action`。

自测（盒子上）：

```sh
curl -s 127.0.0.1:8081/api/state | head -c 400
curl -s -XPOST 127.0.0.1:8081/api/media -d '{"action":"toggle"}'
curl -s 127.0.0.1:8081/shot.png -o /tmp/shot.png
```

---

## 4. 已知边界

- 桌面被外部 app（音乐 / 播放器 / 阅读器）占着时它不答 `app.capture`：
  音乐、播放器有 mpv 兜底截图；**阅读器占屏时截不到**，`/shot.png` 回 503 并说明。
- keybd 焦点靠 400ms 内的探测缓存，偶尔回空；页面侧在 mpv 有曲目时兜底显示 `music`。
- 端口 8081 是写死的（`listen 8081 default_server`），和 8080（配置页）/ 8765（lite serve）错开。
- 只监听全地址、无鉴权，仅限内网。要外网必须自己套 TLS + 认证。

---

## 5. 8080 配置页（原来的 lite-setup.service 已撤）

8080 以前是自建 unit `lite-setup.service`（`lite setup --host 0.0.0.0 --port 8080`）
常驻一个 luajit 进程；现在由同一个 OpenResty 直接吃 8080，页面和接口语义不变：

| 文件（仓库） | 装到盒子 |
| --- | --- |
| `remote/setup-site.conf` | `/usr/local/openresty/nginx/conf/site-setup.conf` |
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

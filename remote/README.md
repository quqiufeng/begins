# H5 遥控器（盒子 8081）

给盒子（123 / x98h）加一个手机能开的遥控页面：方向键、OK、返回、音量、
歌单上下选、播放/暂停/切歌/快进、看屏幕（截图）、实时状态。

## 装

```sh
./remote/install.sh                  # 默认 HOST=192.168.1.123
HOST=192.168.1.121 ./remote/install.sh
```

装到 `/opt/remote`，站点配置 `/usr/local/openresty/nginx/conf/site-remote.conf`，
`nginx.conf` 只补一次 `user root;`、`lua_package_path`、`include site-remote.conf`。
原 `nginx.conf` 备份成 `nginx.conf.orig`。

打开 `http://192.168.1.123:8081/`。

## 为什么 worker 跑 root

要连的 unix socket 都是 root 的：`/tmp/keybd.sock`（键）、`/tmp/m.sock`（mpv）、
`/tmp/desktop-automation.sock`（桌面）。nobody 连不上。单用户设备，可接受。

## 接口（全部白名单，不能发任意命令）

| 接口 | 作用 |
| --- | --- |
| `GET /api/state` | keybd 焦点 + mpv 曲目/进度/音量/歌单位置 |
| `POST /api/key {name,count}` | 发一个遥控键（名字限定在 `KEYS` 表） |
| `POST /api/media {action,delta,value,dir}` | 语义动作：toggle/pause/resume/next/prev/mute/stop/volup/voldn/volume/seek/sel |
| `GET /shot.png` | 当前屏：桌面在跑用 `app.capture`；mpv 占屏时用 mpv 自己 `screenshot-to-file` |

`sel` 的 `dir` 只认 `up`/`down`/`play`，转成 `script-message music-select`，交给
`pl-osd.lua` 挪光标/换曲。

## 已知边界

- 桌面被外部 app（音乐/播放器/阅读器）占着时不答 `app.capture`，截图走 mpv 那条路；
  阅读器占屏时截不到（它没有自己的截图命令）。
- keybd 的焦点靠 400ms 内的探测缓存，偶尔回空；页面侧在 mpv 有曲目时兜底显示 music。

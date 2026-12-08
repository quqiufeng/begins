# hello —— 最小直出 app 样板（五层怎么接）

全屏一行 `hello`，SDL 直出（card0 / meson-drm），同时开一个 automation socket
给 H5 遥控用。照它加新 app 只需换名字。**上手先读仓库 `docs/x98h-newapp.md`**
（盒上是 `/root/AGENTS-newapp.md`），本文只记这个样板自己的落点。

## 五层落点

| 层 | 仓库侧 | 盒子侧 |
|---|---|---|
| 1 进程 | `desktop/sample/hello.lua` + `hello.sh` | `/opt/hello/` |
| 2 遥控按键 | `keybord/apps/hello.lua`、`keybord/keys/hello.lua` | `/opt/keybord/`（整目录同步） |
| 3 桌面格子 | `desktop/config.lua` 的 `kind="hello"` + `desktop/assets/icons/hello.png` | `/opt/desktop/` |
| 4 HTTP | `remote/lua/bridge.lua` 的 `def("hello")` | `/opt/remote/lua/` |
| 5 部署 | `tools/deploy-opt.sh` MANIFEST | 本文件 |

`hello` 是懒起 app，由桌面 exec，**没有自己的 systemd unit**，`install.sh` 不用动。
`desktop/config.lua` 里用 `exists("/opt/hello/hello.sh")` 判断，缺脚本的盒子只是
不出现这个格子，不会报错。

## 验收（盒子侧，走 socket 不碰键盘）

```
curl -s localhost:8080/api/hello -d '{"cmd":"state"}'   # ok
curl -s localhost:8080/api/hello -d '{"cmd":"list"}'    # hello.redraw hello.quit nav.ok nav.back view.quit
curl -s localhost:8080/api/hello -d '{"cmd":"click","id":"hello.redraw"}'
curl -s localhost:8080/api/hello -d '{"cmd":"call","fn":"app.capture","args":{"path":"/tmp/a.png"}}'
curl -s localhost:8080/api/keybd  -d '{"cmd":"focus","app":"hello"}'
curl -s localhost:8080/api/keybd  -d '{"cmd":"key","name":"1"}'     # -> enter
curl -s localhost:8080/api/keybd  -d '{"cmd":"key","name":"BACK"}'  # -> quit
```

真机判据只有一条：`state` 里 `driver=KMSDRM` **且抓屏抓得到字**。`dummy` 驱动
能验 socket/HTTP/键位，但 `detect()` 看的是 DRM master，dummy 下永远判成后台。

## 坑（都是实测踩出来的）

- **画完就停手 = 永不显形**。KMSDRM 下前几帧的 present 可能落在还没接上扫描
  输出的窗口里；只 `draw()` 一次或只补两帧就停，屏上永远是空白帧。主循环必须
  每帧画（`game.lua` 就是这么活下来的）。静态页多画几个 quad，代价可忽略。
- **`caps.calls` 是 Lua 模式，`|` 不是分支**：`"^app%.(capture|redraw|quit)$"`
  里的 `|` 是字面量，永远不匹配（实测 403）。三条 pattern 各写一行。
- **KEY_1 在真遥控上报成 `KEY_1 + Ctrl`（`C-1`）**，keybd 的 `home_global` 会把
  C-1 交给桌面回首页；hello 里能用的是无修饰的 `1`。
- **数字键名会崩 keybd 主循环**：控制口 `cmd=key` 的 `msg.name` 少了 `tostring`，
  发 `{"name":"1"}` 被 JSON 解成 number → `attempt to index local 'name'` →
  整个 keybd 退出（socket 文件还在，但没人 accept，遥控全灭）。已在
  `keybord/keybd.lua` 修掉，数字键名的 app 都靠这行活着。

## 实测（125，2026-12-09）

```
open.hello      -> {"ok":true,"deferred":true}  进程 luajit /opt/hello/hello.lua
抓主平面        -> 2560x1440 KMSDRM，白字 hello 上屏
BACK            -> 进程退出干净，桌面自动回归 active
```

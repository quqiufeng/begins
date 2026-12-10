-- dynamic.lua —— 取「最新一条回复消息」的正文（动态调用版，零写死坐标）
--
-- 用法（就这一条，没有参数）：
--   cd /opt/desktop/bin
--   WAYLAND_DISPLAY=wayland-1 XDG_RUNTIME_DIR=/run/user/1000 \
--     luajit /opt/desktop/bin/dynamic.lua
--
-- stdout 只有正文一行（多行正文原样输出），进度全部走 stderr。
-- 退出码：0=取到正文  1=失败（open 没进去 / 找不到气泡 / 复制没生效）
--
-- 为什么不自己拼右键+方向键：wx.lua 里 M.copy_last 已经把这套做全了，而且带
-- 落点闸门（click_in_range / M.right 的 chat 区域校验）和「必须看见菜单高亮条
-- 才按 ENTER」的门禁 —— 绕过它直接注入 vmouse 坐标就会点到「退出登录」。
-- 这里只负责：找 wx.lua → copy_last → 打印。

local SCRIPT = arg and arg[0] and arg[0]:match("^(.*)/[^/]*$") or "/opt/desktop/bin"
local WX = SCRIPT .. "/wx.lua"

-- 加载期必须把 stdout 掐掉：
-- `loadfile(WX)("map")` 走的是 wx.lua 的 map 分支，它 `print` 一整张常量表
-- （BAR_N/CHAT_BOT/ICON_X…几十行）。那是给 `wx.lua map` 当 CLI 用的正式输出，
-- 不能改；但在本脚本里 stdout 是**正文专用通道**，混进来就成了
-- 「常量表 + 正文」整段投给 lite（2026-12-10 19:5x 实测，bridge 日志里能看到
-- lite 把 BAR_N 150 当指令）。所以加载期间 dup2 把 fd 1 接到 fd 2，
-- 加载完再原样接回来。print 走 glibc FILE*，切换前后各 fflush 一次。
local ffi = require("ffi")
ffi.cdef [[
int dup(int fd);
int dup2(int oldfd, int newfd);
int close(int fd);
int fflush(void *stream);
]]
local saved_fd
do
  local okffi = pcall(function()
    ffi.C.fflush(nil)
    saved_fd = ffi.C.dup(1)
    if saved_fd < 0 then error("dup(1) 失败") end
    if ffi.C.dup2(2, 1) < 0 then error("dup2(2,1) 失败") end
    return true
  end)
  if not okffi then saved_fd = nil end -- 退化：宁可噪音进 stdout 也别整条链挂掉
end

local ok, M = pcall(function()
  return assert(loadfile(WX))("map")
end)

if saved_fd then
  ffi.C.fflush(nil)
  ffi.C.dup2(saved_fd, 1)
  ffi.C.close(saved_fd)
  saved_fd = nil
end

if not ok then
  io.stderr:write("加载 " .. WX .. " 失败: " .. tostring(M) .. "\n")
  os.exit(1)
end

local name = "文件传输助手"

io.stderr:write(string.format("== 取最新一条回复：%s\n", name))
local text = M.copy_last(name)
if not text or text == "" then
  io.stderr:write("!! 没取到正文（open 没进去 / 聊天区没气泡 / 菜单没弹或复制没生效）\n")
  os.exit(1)
end
print(text)

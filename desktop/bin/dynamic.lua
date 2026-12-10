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

local ok, M = pcall(function()
  return assert(loadfile(WX))("map")
end)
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

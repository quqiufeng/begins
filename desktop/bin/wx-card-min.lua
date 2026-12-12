-- wx-card-min.lua —— 最小图卡：820 宽 @2x，标题 + 正文段落，落点 /tmp/wx-reply.png
-- 用途：新盒子 /opt/lite 下没有任何 *_card.lua 时的兜底模板。本文件随
-- tools/deploy-opt.sh 下发到 /opt/desktop/bin/，所以「装得上 lite 的盒子」恒定有一份。
-- 只依赖 lite 自己编出来的 build/liblite_html.so（render.cpp 入口已注册仓库字体），
-- 不依赖主题库、不依赖 /opt/lite 里任何文件。
-- 用法：
--   luajit /opt/desktop/bin/wx-card-min.lua "标题" "第一段
--   第二段"
--   WX_CARD_OUT=/tmp/x.png luajit ...        # 换落点
-- 出完照 image 那条命令发：luajit wx.lua image "文件传输助手" "/tmp/wx-reply.png"
local ROOT = os.getenv("LITE_ROOT") or "/root/.local/share/lite"
local OUT  = os.getenv("WX_CARD_OUT") or "/tmp/wx-reply.png"
local ffi  = require("ffi")

local function esc(s)
	return (s:gsub("[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" }))
end

local title = arg[1] or "标题"
local body  = arg[2] or ""
local paras = {}
for ln in (body .. "\n"):gmatch("([^\n]*)\n") do
	if ln ~= "" then paras[#paras + 1] = "<p>" .. esc(ln) .. "</p>" end
end

local html = [==[
<html><head><meta charset="utf-8"><style>
body{margin:0;padding:40px 44px;background:#faf8f4;color:#2b2723;
     font-family:"Noto Sans CJK SC",sans-serif}
h1{font-size:30px;margin:0 0 18px;letter-spacing:.5px;font-weight:600}
p{font-size:17px;line-height:1.75;margin:0 0 12px}
</style></head><body><h1>]==] .. esc(title) .. [==[</h1>]==] .. table.concat(paras)
	.. [==[</body></html>]==]

ffi.cdef[[int lite_html_render(const char*,const char*,int,int,double);]]
local L = ffi.load(ROOT .. "/build/liblite_html.so")
if L.lite_html_render(html, OUT, 820, 0, 2) ~= 0 then error("渲染失败: " .. OUT) end
print("ok " .. OUT)

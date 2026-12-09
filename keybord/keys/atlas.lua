-- keys/atlas.lua — 【第二步·固定脚本】遥控 → 小白云状态卡
--
-- 键码唯一真源；动作名对齐 apps/atlas.lua 的 run()：toggle / refresh / quit。
-- 看表：luajit -e 'dofile("/opt/keybord/keys/atlas.lua")' --list
-- 执行：luajit -e 'dofile("/opt/keybord/keys/atlas.lua")' 2
local ROOT = os.getenv("KEYBD_ROOT") or "/opt/keybord"

return dofile(ROOT .. "/keys/base.lua").define("atlas", {
	{ "ENTER",     28, nil, "toggle" },  -- OK：连接/断开
	{ "1",          2, nil, "refresh" }, -- KEY_1：刷新状态+出口 IP
	{ "ESC",        1, nil, "quit" },    -- ↶ 返回实测发的是 ESC=1
	{ "BACK",     158, nil, "quit" },    -- KEY_BACK
}, {
	order = 23,
	desc = "小白云状态卡（/tmp/atlas-automation.sock）",
})

-- keys/hello.lua — 【第二步·固定脚本】遥控 → hello
--
-- 键码唯一真源；动作名对齐 apps/hello.lua 的 run()：enter（重画）/ quit（退出）。
-- 看表：luajit -e 'dofile("/opt/keybord/keys/hello.lua")' --list
-- 执行：luajit -e 'dofile("/opt/keybord/keys/hello.lua")' 2
local ROOT = os.getenv("KEYBD_ROOT") or "/opt/keybord"

return dofile(ROOT .. "/keys/base.lua").define("hello", {
	{ "1",          2, nil, "enter" },   -- KEY_1：进入/重画
	{ "ENTER",     28, nil, "enter" },   -- OK
	{ "ESC",        1, nil, "quit" },    -- ↶ 返回实测发的是 ESC=1
	{ "BACK",     158, nil, "quit" },    -- KEY_BACK
}, {
	order = 22,
	desc = "hello 直出（/tmp/hello-automation.sock）",
})

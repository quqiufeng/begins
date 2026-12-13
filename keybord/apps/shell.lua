-- apps/shell.lua — 兜底：没有别的 app 在前台时
--
-- 盒子空屏时遥控器总得干点什么：首页键拉起阅读器，其余记日志不报错。
-- order=0，永远 detect 成功，所以它是最后一层。

local M = {
	name = "shell",
	desc = "空屏兜底（拉起 app / 忽略）",
	order = 0,
}

M.map = {
	-- 空屏（桌面没有、播放器没有）时按主页/OK 的老语义是「拉起阅读器」，
	-- 但主页键撞上全局主页（keybd CFG.home_keys）后就是坑：播放期桌面被
	-- play.sh 停掉，nav.home 失败 fallback 到这里 → 按主页反而起了阅读器
	-- （2026-12-13 09:47:55 日志）。主页一律 noop，ENTER/OK 仍可拉阅读器。
	HOME = "noop", HOMEPAGE = "noop", HOMEPAGE2 = "noop", ["C-1"] = "noop",
	ENTER = "launch.reader", OK = "launch.reader", MENU = "launch.reader",
	BACK = "noop", ESC = "noop",
}

function M.repeatable(action) return action == "noop" end

local proc = require("proc")
local function running(pat) return proc.cmdline(pat) end

function M.detect(env) return true, "fallback" end

function M.run(action, key, env)
	if action == "launch.reader" then
		if running("[n]ative-reader") then return false, "reader already running" end
		local rc = os.execute("/opt/reader/box-launch.sh >/dev/null 2>&1")

		env.log("launch reader rc=%s", tostring(rc))
		return rc == 0 or rc == true, "launched"
	end

	return true, "noop(" .. tostring(key) .. ")"
end

return M

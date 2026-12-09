-- core/appreg.lua — 桌面图标注册表（注册式，框架统一收集展示）
--
-- 以前首页的格子是 config.lua 里一长串 add_app{...} 硬编码，fs.lua 再按
-- **逐字段白名单**搬到条目上：加一个字段（bg / keep_kbd）忘了搬，功能就
-- 静默失效，且只有真机按下去才发现。现在改成注册制：
--
--   appreg.register{ name="游戏", kind="game", cmd="/opt/game/game.sh" }
--   appreg.list()      -- 框架拿这个去画（已排序、已过滤隐藏）
--   appreg.hide("音乐") / appreg.show("音乐")   -- 运行时隐藏/显示
--
-- 三条约定：
--   1. 注册的字段**整份**流到 fs 条目上（不再有白名单），新字段零改动生效。
--   2. 隐藏状态按名字记，不动 entries 本身；hide/show 幂等，可持久化到文件。
--   3. 图标 = entry.icon，可以是 assets/icons 下的**键**（"game"），也可以
--      是**绝对路径**（/opt/foo/icon.png）；都不给就退回 kind 同名键。
--      解析留给 ui/icons.lua，这里只管搬运。

local M = {}

local entries, by_name = {}, {}
local hidden = {}
local seq = 0
local hidden_file

local function die(fmt, ...)
	error("appreg: " .. string.format(fmt, ...), 3)
end

-- 注册一格。返回条目本身（同一个对象，hide/show 不影响它）。
function M.register(t)
	if type(t) ~= "table" then die("register 需要 table") end
	local name = t.name

	if type(name) ~= "string" or name == "" then die("缺 name") end
	if by_name[name] then die("重名注册 %q", name) end

	local e = {}

	for k, v in pairs(t) do e[k] = v end
	e.name = name
	e.kind = t.kind or "other"
	e.meta = t.meta or "应用"
	seq = seq + 1
	e.seq = seq
	if e.order == nil then e.order = seq end
	entries[#entries + 1] = e
	by_name[name] = e
	return e
end

function M.get(name) return by_name[name] end

-- 全部（含已隐藏），按 (order, seq) 排
local function ordered(filter)
	local out = {}

	for _, e in ipairs(entries) do
		if not filter or filter(e) then out[#out + 1] = e end
	end
	table.sort(out, function(a, b)
		if a.order ~= b.order then return a.order < b.order end
		return a.seq < b.seq
	end)
	return out
end

function M.all() return ordered(nil) end

-- 框架唯一入口：可见的、排好序的
function M.list() return ordered(function(e) return not hidden[e.name] end) end

function M.is_hidden(name) return hidden[name] == true end

function M.hidden_names()
	local out = {}

	for name in pairs(hidden) do out[#out + 1] = name end
	table.sort(out)
	return out
end

function M.save()

	if not hidden_file then return false end
	local f = io.open(hidden_file, "w")

	if not f then return false end
	f:write("# desktop appreg hidden — 一行一个名字，'#' 注释\n")

	for _, name in ipairs(M.hidden_names()) do f:write("- ", name, "\n") end
	f:close()
	return true
end

function M.load(path)
	hidden_file = path or hidden_file
	hidden = {}
	if not hidden_file then return true end
	local f = io.open(hidden_file, "r")

	if not f then return true end

	for line in f:lines() do
		local name = line:match("^%s*%-%s*(.-)%s*$")

		if name and name ~= "" then hidden[name] = true end
	end
	f:close()
	return true
end

-- 隐藏/显示：返回 ok, err。名字没注册过就是错的（拼错了要能看出来）
function M.set_visible(name, on)
	if not by_name[name] then return false, "没有注册过 " .. tostring(name) end
	if on then hidden[name] = nil else hidden[name] = true end
	M.save()
	return true
end

function M.hide(name) return M.set_visible(name, false) end

function M.show(name) return M.set_visible(name, true) end

-- 翻转：藏着就显示、显示着就藏。返回值里带上翻转后的可见性，调用方不用再问。
function M.toggle(name)
	if not by_name[name] then return false, "没有注册过 " .. tostring(name) end
	local on = hidden[name] == true
	local ok, err = M.set_visible(name, on)

	if not ok then return false, err end
	return true, on
end

-- 图标键：显式 icon > kind。含 "/" 或以 .png 结尾的当路径，原样返回。
function M.icon_of(e) return (e and (e.icon or e.kind)) or nil end

-- 给自动化口看的一份（不含 cmd/goto 这类敏感串，只回答"有哪些、谁被藏了"）
function M.state()
	local out = {}

	for i, e in ipairs(ordered(nil)) do
		out[i] = {
			name = e.name, kind = e.kind, meta = e.meta,
			visible = not hidden[e.name], app = e.app or false,
			icon = M.icon_of(e),
		}
	end
	return { apps = out, hidden = M.hidden_names() }
end

function M.reset()
	entries, by_name, hidden, seq = {}, {}, {}, 0
end

return M

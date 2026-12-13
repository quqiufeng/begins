-- desktop/core/qr.lua — 二维码「现取」：不预生成文件，点开才问本机 openresty 要图
--
-- 以前是两条路：设置格用 assets/icons/qr.png（run.sh 起桌时按当时 IP 编一张），
-- 遥控格点开时现取 8081 /qr.png。问题有两个：
--   1. 预生成那张只有「起桌那一刻」的 IP，DHCP 续租换段、或者起桌时 openresty
--      还没起来，图标和弹窗就指到废地址；
--   2. 图标与弹窗两份来源，容易一张 8080 一张 8081（扫首页第一格打开设置页）。
-- 现在两个格子只认 cfg.qr_urls 里的 URL，nginx 的 qr.lua 在**请求那一刻**用
-- getifaddrs 取本机 IPv4 + 当前站点端口拼 URL —— IP 由 ffi 动态取，桌面这边
-- 只是把 PNG 落 /tmp 给 SDL2_image 读。同一 URL、同一份字节 → 图标与弹窗一致。

local httpget = require("core.httpget")

local M = {}

-- kind（"qr" / "qr_remote"）→ 二维码地址；没登记就返回 nil
function M.url(cfg, kind)
	local urls = cfg and cfg.qr_urls

	return urls and kind and urls[kind] or nil
end

-- kind → 落盘路径（默认 /tmp，tmpfs，重启即清，不留旧 IP 的码）
function M.path(cfg, kind)
	local paths = cfg and cfg.qr_paths

	return (paths and paths[kind]) or ("/tmp/desktop-" .. tostring(kind) .. ".png")
end

-- 取图。force=false：磁盘上已有非空文件就直接用（画图标时别每次联网）；
-- force=true：一律重新取（弹窗/刷新图标时用，保证扫的是当下地址）。
-- 返回 路径 或 nil, 错误（连不上 ≠ HTTP 5xx，两种都写进 err 里）。
function M.get(cfg, kind, force)
	local url = M.url(cfg, kind)

	if not url then return nil, ("没有登记 %s 的二维码地址"):format(tostring(kind)) end

	local path = M.path(cfg, kind)

	if not force then
		local f = io.open(path, "rb")

		if f then
			local size = f:seek("end")

			f:close()
			if size and size > 0 then return path end
		end
	end

	local ok, err = httpget.get_to_file(url, path, { timeout = 4, connect_timeout = 2 })

	if not ok then return nil, ("取二维码失败：%s（%s）"):format(err, url) end
	return path
end

return M

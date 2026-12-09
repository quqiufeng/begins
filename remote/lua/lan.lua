-- remote/lua/lan.lua —— access 阶段入口：只放行局域网
--
-- site-remote.conf / site-setup.conf 的 server 块里：
--     listen 0.0.0.0:8081 default_server;   # 全地址，谁连都先过这里
--     access_by_lua_file /opt/remote/lua/lan.lua;
--
-- 判据全在 lancheck.lua（getifaddrs 枚举本机内网地址+掩码，运行时算网段）。
-- 这里只做三件事：取地址 → 判 → 放行或 403。别往这个文件里塞业务。
--
-- 为什么放 access 阶段而不是 rewrite：`return 403` 在 rewrite 阶段就结束请求，
-- 后面的 access/lua 全跑不到（历史上 /healthz 就是这么绕过 allow/deny 的）。
-- access 阶段是唯一一处「所有 location 都必然经过」的地方。

local ok, reason = require("lancheck").allow(ngx.var.remote_addr, ngx.var.server_addr)
if ok then
	return
end

local ctx = string.format("拒绝 %s → %s (%s)", ngx.var.remote_addr,
	tostring(ngx.var.server_addr), tostring(reason))
ngx.log(ngx.WARN, "lan: ", ctx)

ngx.status = ngx.HTTP_FORBIDDEN
ngx.header["Content-Type"] = "text/plain; charset=utf-8"
ngx.print("403 只允许局域网访问\n", ctx, "\n")
return ngx.exit(ngx.HTTP_FORBIDDEN)

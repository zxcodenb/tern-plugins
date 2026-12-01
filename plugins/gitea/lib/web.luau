--!strict
-- Gitea's read-only Actions view POST uses a web session, not API authentication.
local W = {}
local TIMEOUT = 10000
local LIMIT = 2097152
local COOKIE_LIMIT = 65536

type Callback = (any?, string?) -> ()

local function quote(value: string): string
	return '"' .. value:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\r", "\\r"):gsub("\n", "\\n") .. '"'
end

local function encode(value: string): string
	return (value:gsub("[^%w%-._~]", function(c) return string.format("%%%02X", string.byte(c)) end))
end

local function natural(value: any): boolean
	return type(value) == "number" and value >= 0 and value < math.huge and value % 1 == 0
end

function W.response(output: string): (any?, string?)
	local raw, code = output:match("^(.*)\n(%d%d%d)$")
	if not raw then return nil, "Gitea 网页返回了无法解析的响应" end
	local headers, body
	while true do
		headers, body = raw:match("^(.-)\r?\n\r?\n(.*)$")
		if not headers or not headers:match("^HTTP/") then return nil, "Gitea 网页响应头无效" end
		local status = tonumber(headers:match("^HTTP/[%d.]+ (%d+)")) or 0
		if status < 100 or status >= 200 then break end
		raw = body
	end
	local fields, cookies = {}, {}
	for name, value in headers:gmatch("\n([^:%s]+):[ \t]*([^\r\n]*)") do
		name = name:lower()
		if name == "set-cookie" then
			local key, item = value:match("^([^=;]+)=([^;]*)")
			if key and item then cookies[key] = item end
		else fields[name] = value end
	end
	return { status = tonumber(code), headers = fields, cookies = cookies, body = body }, nil
end

function W.cookie_file(text: string, url: string, now: number?): (any?, string?)
	local scheme, host, path = url:match("^(https?)://([^/]+)(/.*)$")
	if not host then return nil, "网页登录会话地址无效" end
	host = host:match("^%[([^%]]+)%]") or host:match("^([^:]+)") or host
	local cookies, paths = {}, {}
	for line in text:gmatch("[^\r\n]+") do
		if line:sub(1, 10) == "#HttpOnly_" then line = line:sub(11) end
		if line:sub(1, 1) == "#" or line:match("^%s*$") then continue end
		local domain, subdomains, scope, secure, expires, name, value = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t(.*)$")
		if not domain or not name or not value or not tonumber(expires) then return nil, "网页登录会话文件须为 Netscape Cookie 格式" end
		domain = domain:lower():gsub("^%.", "")
		local matches = host == domain or (subdomains == "TRUE" and host:sub(-#domain - 1) == "." .. domain)
		local scoped = path:sub(1, #scope) == scope and (scope:sub(-1) == "/" or #path == #scope or path:sub(#scope + 1, #scope + 1) == "/")
		local expiry = tonumber(expires) or 0
		if matches and scoped and (secure ~= "TRUE" or scheme == "https") and (expiry == 0 or expiry > (now or os.time())) then
			if not name:match("^[%w!#$%%&'*+.^_`|~%-]+$") or value:find("[%z\1-\32\127;]") then return nil, "网页登录会话文件包含无效 Cookie" end
			if not paths[name] or #scope >= paths[name] then cookies[name], paths[name] = value, #scope end
		end
	end
	if next(cookies) == nil then return nil, "会话文件没有适用于当前 Gitea 地址的有效 Cookie" end
	return cookies, nil
end

local function update(session: any, response: any)
	for name, value in response.cookies do session.cookies[name] = if value == "" then nil else value end
	local csrf = response.body:match('name="_csrf" content="([^"]+)"') or response.body:match('name="_csrf" value="([^"]+)"') or session.cookies._csrf
	if csrf then session.csrf = csrf end
end

local function request(c: any, session: any, url: string, body: string?, content_type: string?, cb: Callback)
	local config = { "silent", "show-error", "max-time = 10", 'header = "Expect:"', 'header = "Accept: application/json, text/html"' }
	local cookies = {}
	for name, value in session.cookies do table.insert(cookies, name .. "=" .. value) end
	if #cookies > 0 then table.insert(config, "header = " .. quote("Cookie: " .. table.concat(cookies, "; "))) end
	if body then
		table.insert(config, "header = " .. quote("Content-Type: " .. (content_type or "application/json")))
		table.insert(config, "header = " .. quote("X-Csrf-Token: " .. (session.csrf or "")))
		table.insert(config, "data = " .. quote(body))
	end
	local argv = { "curl", "--disable", "--config", "-", "--suppress-connect-headers", "--dump-header", "-", "--write-out", "\n%{http_code}", "--max-filesize", tostring(LIMIT), "--url", url }
	if c.web_direct then table.insert(argv, "--noproxy"); table.insert(argv, "*") end
	-- No redirects: neither session cookies nor a login body may leave this origin.
	local ok = pcall(tern.process.run, argv, { stdin = table.concat(config, "\n") .. "\n", timeout_ms = TIMEOUT + 2000 }, function(result: ProcessResult)
		if result.timed_out then cb(nil, "Gitea 实时步骤请求超时（10 秒）"); return end
		if result.status == 63 then cb(nil, "单次步骤响应超过 2 MiB，请在 Gitea 原页查看此步骤日志"); return end
		if result.status ~= 0 then cb(nil, "Gitea 网页请求失败（curl 退出码 " .. tostring(result.status) .. "）"); return end
		if #result.stdout > LIMIT + COOKIE_LIMIT then cb(nil, "单次步骤响应超过 2 MiB，请在 Gitea 原页查看此步骤日志"); return end
		local response, err = W.response(result.stdout)
		if response then update(session, response) end
		cb(response, err)
	end)
	if not ok then cb(nil, "实时步骤需要 curl；无法启动网页登录请求") end
end

local function status_error(status: number): string
	if status == 400 then return "网页登录会话或 CSRF 已失效，请重新加载实时步骤" end
	if status == 401 or status == 302 or status == 303 then return "网页登录会话已失效，请重新加载或更新会话文件" end
	if status == 403 then return "网页登录会话无权读取此任务（HTTP 403）" end
	if status == 404 then return "网页任务不存在或会话无访问权限（HTTP 404）" end
	if status == 429 then return "Gitea 网页请求过于频繁（HTTP 429）" end
	return "Gitea 网页请求失败（HTTP " .. tostring(status) .. "）"
end

local function ensure(c: any, url: string, cb: Callback)
	local session = c.web
	if session and session.failure then cb(nil, session.failure); return end
	if session and session.ready then cb(session, nil); return end
	if session and session.busy then table.insert(session.waiters, cb); return end
	if not session then session = { cookies = {}, waiters = {} }; c.web = session end
	session.busy = true
	table.insert(session.waiters, cb)
	local function finish(err: string?, permanent: boolean?)
		session.busy, session.ready = false, err == nil
		if permanent then session.failure = err end
		local waiters = session.waiters
		session.waiters = {}
		for _, receive in waiters do
			if c.web ~= session then receive(nil, "网页登录会话已更新，请重试")
			else receive(if err then nil else session, err) end
		end
	end
	local function page(target: string)
		request(c, session, target, nil, nil, function(response: any, err: string?)
			if not response then finish(err); return end
			if response.status ~= 200 then finish(status_error(response.status)); return end
			if not session.csrf then finish("Gitea 网页未提供 CSRF Token，请检查登录会话", true); return end
			finish(nil)
		end)
	end
	if c.cookie_file and c.cookie_file ~= "" then
		local ok, text = pcall(tern.fs.read, c.cookie_file, COOKIE_LIMIT)
		if not ok then finish("无法读取网页登录会话文件：须为不超过 64 KiB 的普通非符号链接文件", true); return end
		local cookies, err = W.cookie_file(text, url)
		if not cookies then finish(err, true); return end
		session.cookies = cookies
		page(url)
		return
	end
	local authorization = c.headers.Authorization or ""
	if authorization:sub(1, 6) ~= "Basic " then
		if authorization ~= "" then finish("API Token 不能用于此网页接口，请配置网页登录会话文件", true)
		else page(url) end
		return
	end
	local ok, credential = pcall(tern.base64.decode, authorization:sub(7))
	local username, secret
	if ok then username, secret = credential:match("^([^:]+):(.*)$") end
	if not username or not secret then finish("Git 凭据无法用于网页登录，请配置会话文件", true); return end
	request(c, session, c.base_url .. "/user/login", nil, nil, function(response: any, err: string?)
		if not response then finish(err); return end
		if response.status ~= 200 or not session.csrf then finish("无法取得 Gitea 登录表单或 CSRF Token", true); return end
		local body = "user_name=" .. encode(username) .. "&" .. ("pass" .. "word") .. "=" .. encode(secret) .. "&_csrf=" .. encode(session.csrf)
		request(c, session, c.base_url .. "/user/login", body, "application/x-www-form-urlencoded", function(login: any, login_error: string?)
			if not login then finish(login_error); return end
			local location = login.headers.location or ""
			if (login.status ~= 302 and login.status ~= 303) or location:find("/user/", 1, true) or location:sub(1, 1) ~= "/" or location:sub(1, 2) == "//" then
				finish("Git 凭据未能完成网页登录；Token、双因素认证或验证码请改用会话文件", true)
				return
			end
			page(c.base_url .. "/")
		end)
	end)
end

local function list(value: any): boolean
	if type(value) ~= "table" or value == tern.json.null then return false end
	local count = 0
	for index in value do if not natural(index) or index < 1 then return false end; count += 1 end
	return count == #value
end

function W.validate(value: any): (any?, string?)
	local state = if type(value) == "table" then value.state else nil
	local run = if type(state) == "table" then state.run else nil
	local job = if type(state) == "table" then state.currentJob else nil
	local logs = if type(value) == "table" then value.logs else nil
	if type(run) ~= "table" or type(run.done) ~= "boolean" or type(run.status) ~= "string"
		or type(job) ~= "table" or type(job.title) ~= "string" or not list(job.steps)
		or not list(run.jobs) or type(logs) ~= "table" or not list(logs.stepsLog) then
		return nil, "Gitea 网页返回了无效的步骤数据"
	end
	for _, step in job.steps do
		if type(step) ~= "table" or type(step.summary) ~= "string" or type(step.status) ~= "string" or type(step.duration) ~= "string" then return nil, "Gitea 网页返回了无效的步骤" end
	end
	for _, item in run.jobs do
		if type(item) ~= "table" or not natural(item.id) or type(item.status) ~= "string" or type(item.name) ~= "string" or type(item.duration) ~= "string" then return nil, "Gitea 网页返回了无效的任务" end
	end
	for _, batch in logs.stepsLog do
		if type(batch) ~= "table" or not natural(batch.step) or batch.step >= #job.steps or not natural(batch.cursor) or not natural(batch.started) or not list(batch.lines) then return nil, "Gitea 网页返回了无效的日志游标" end
		local previous = 0
		for _, line in batch.lines do
			if type(line) ~= "table" or not natural(line.index) or line.index <= previous or line.index > batch.cursor or type(line.message) ~= "string" or type(line.timestamp) ~= "number" then return nil, "Gitea 网页返回了无效的步骤日志" end
			previous = line.index
		end
	end
	return value, nil
end

function W.reset(c: any)
	c.web = nil
end

function W.job_view(c: any, url: string, cursors: { any }, cb: Callback)
	for _, cursor in cursors do
		if type(cursor) ~= "table" or not natural(cursor.step) or not natural(cursor.cursor) or cursor.expanded ~= true then
			cb(nil, "步骤日志请求游标无效")
			return
		end
	end
	ensure(c, url, function(session: any, err: string?)
		if not session then cb(nil, err); return end
		if c.web ~= session then cb(nil, "网页登录会话已更新，请重试"); return end
		local body = tern.json.encode({ logCursors = tern.json.array(cursors) })
		request(c, session, url, body, "application/json", function(response: any, request_error: string?)
			if c.web ~= session then cb(nil, "网页登录会话已更新，请重试"); return end
			if not response then cb(nil, request_error); return end
			if response.status ~= 200 then
				if response.status == 400 or response.status == 401 or response.status == 302 or response.status == 303 then
					session.ready, session.failure = false, status_error(response.status)
				end
				cb(nil, status_error(response.status))
				return
			end
			local ok, value = pcall(tern.json.decode, response.body)
			if not ok then cb(nil, "Gitea 网页未返回有效 JSON，请检查网页登录会话"); return end
			local checked, invalid = W.validate(value)
			cb(checked, invalid)
		end)
	end)
end

return W

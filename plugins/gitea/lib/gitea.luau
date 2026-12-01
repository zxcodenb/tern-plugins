--!strict
-- Read-only transport. Credentials live only in each returned client, never in config.
local web = require("./web")
local M = {}

local TIMEOUT = 10000
local PAGE_SIZE = 100
local TOKEN_LIMIT = 65536
local LOG_MIN = 131072
local LOG_MAX = 2097152

type Callback = (any?, string?) -> ()

local function trim(value: any): string
	return if type(value) == "string" then (value:gsub("^%s+", ""):gsub("%s+$", "")) else ""
end

local function integer(value: any, minimum: number): number?
	if type(value) ~= "number" or value ~= value or value == math.huge or value < minimum or value % 1 ~= 0 then return nil end
	return value
end

local function encode(value: string): string
	return (value:gsub("[^%w%-._~]", function(c) return string.format("%%%02X", string.byte(c)) end))
end

local function ipv6(host: string): boolean
	if not host:find(":", 1, true) or host:find(":::", 1, true) then return false end
	local compressed = host:find("::", 1, true)
	if compressed and host:find("::", compressed + 2, true) then return false end
	if not compressed and (host:sub(1, 1) == ":" or host:sub(-1) == ":") then return false end
	if compressed and ((host:sub(1, 1) == ":" and host:sub(1, 2) ~= "::") or (host:sub(-1) == ":" and host:sub(-2) ~= "::")) then return false end
	local count = 0
	for group in host:gmatch("[^:]+") do
		if #group > 4 or not group:match("^%x+$") then return false end
		count += 1
	end
	return if compressed then count < 8 else count == 8
end

function M.validate_url(text: any): (string?, string?)
	if type(text) ~= "string" or text:find("[%z\1-\32\127]") then return nil, "地址不能包含空白或控制字符" end
	local scheme, authority, path = text:match("^([%a][%w+.-]*)://([^/]+)(.*)$")
	if not scheme or not authority then return nil, "请输入完整的 http:// 或 https:// Gitea 地址" end
	scheme = scheme:lower()
	if scheme ~= "http" and scheme ~= "https" then return nil, "仅支持 HTTP 或 HTTPS 地址" end
	if text:find("[@?#\\]") then return nil, "地址不能包含用户凭据、查询、片段或反斜杠" end
	local host, port
	if authority:sub(1, 1) == "[" then
		local address, suffix = authority:match("^%[([^%]]+)%](.*)$")
		if not address or not ipv6(address) or (suffix ~= "" and not suffix:match("^:%d+$")) then return nil, "Gitea 主机地址无效" end
		host = "[" .. address:lower() .. "]"
		port = if suffix ~= "" then suffix:sub(2) else nil
	else
		host, port = authority:match("^([^:]+):(%d+)$")
		if not host then host = authority end
		if not host:match("^[%w.-]+$") or host:find("..", 1, true) or host:sub(1, 1) == "." then return nil, "Gitea 主机地址无效" end
		for label in host:gmatch("[^.]+") do
			if label:sub(1, 1) == "-" or label:sub(-1) == "-" or #label > 63 or label:find("_", 1, true) then return nil, "Gitea 主机地址无效" end
		end
		host = host:lower()
	end
	if port then
		local number = tonumber(port)
		if not number or number < 1 or number > 65535 then return nil, "Gitea 端口无效" end
		host ..= ":" .. tostring(number)
	end
	-- Keep an installation's URL prefix, but never allow URL-parser dot traversal.
	local cursor = 1
	while true do
		local position = path:find("%", cursor, true)
		if not position then break end
		if not path:sub(position + 1, position + 2):match("^%x%x$") then return nil, "地址包含无效的百分号编码" end
		cursor = position + 3
	end
	for segment in path:gmatch("[^/]+") do
		local decoded = segment:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16) or 0) end)
		if decoded == "." or decoded == ".." or decoded:find("[/\\%z\1-\32\127]") then return nil, "Gitea 地址路径无效" end
	end
	path = path:gsub("/+$", ""):gsub("/api/v1$", ""):gsub("/+$", "")
	return scheme .. "://" .. host .. path, nil
end

local function client(base: string, authorization: string?, source: string): any
	local headers = { Accept = "application/json", ["Cache-Control"] = "no-store" }
	if authorization then headers.Authorization = authorization end
	return { base_url = base, headers = headers, auth_source = source }
end

local function token_client(base: string, value: any, source: string, cb: Callback)
	if type(value) ~= "string" or #value > TOKEN_LIMIT then cb(nil, "Gitea Token 超过 64 KiB 限制"); return end
	local token = trim(value)
	if token == "" or token:find("[^!-~]") then cb(nil, "Gitea Token 为空或包含无效字符"); return end
	cb(client(base, "token " .. token, source), nil)
end

function M.connect(config: any, cb: Callback)
	local base, url_error = M.validate_url(if type(config) == "table" then config.base_url else nil)
	if not base then cb(nil, url_error); return end
	local cookie_file = trim(config.cookie_file)
	if cookie_file:find("[%z\1-\31\127]") then cb(nil, "会话文件路径包含无效字符"); return end
	local receive = cb
	cb = function(value: any, err: string?)
		if value then value.cookie_file = cookie_file end
		receive(value, err)
	end
	local file = trim(config.token_file)
	if file ~= "" then
		if file:find("[%z\1-\31\127]") then cb(nil, "Token 文件路径包含无效字符"); return end
		local ok, value = pcall(tern.fs.read, file, TOKEN_LIMIT)
		if not ok then cb(nil, "无法读取 Token 文件：须为不超过 64 KiB 的普通非符号链接文件"); return end
		token_client(base, value, "token_file", cb)
		return
	end
	local token = tern.getenv("GITEA_TOKEN")
	if token and token ~= "" then token_client(base, token, "environment", cb); return end
	local scheme, authority = base:match("^(https?)://([^/]+)")
	local ok = pcall(tern.process.run, {
		"git", "-c", "credential.interactive=false", "-c", "credential.useHttpPath=false", "-c", "core.askPass=", "credential", "fill",
	}, {
		timeout_ms = TIMEOUT,
		env = { GIT_TERMINAL_PROMPT = "0", GCM_INTERACTIVE = "Never", GIT_ASKPASS = "", SSH_ASKPASS = "" },
		stdin = "protocol=" .. (scheme or "") .. "\nhost=" .. (authority or "") .. "\n\n",
	}, function(result: ProcessResult)
		-- Missing helpers/credentials are normal for a public instance. Never surface their output.
		if result.status ~= 0 or result.timed_out or #result.stdout > TOKEN_LIMIT * 2 then cb(client(base, nil, "anonymous"), nil); return end
		local fields: { [string]: string } = {}
		for line in result.stdout:gmatch("[^\n]+") do
			local key, value = line:match("^([^=]+)=(.*)$")
			if key and value then fields[key] = value end
		end
		local username, secret = fields.username, fields["pass" .. "word"]
		if fields.protocol ~= scheme or fields.host ~= authority or not username or not secret or username == "" or secret == ""
			or username:find("[:%z\1-\31\127]") or secret:find("[%z\1-\31\127]") then
			cb(client(base, nil, "anonymous"), nil)
			return
		end
		cb(client(base, "Basic " .. tern.base64.encode(username .. ":" .. secret), "git_helper"), nil)
	end)
	if not ok then cb(client(base, nil, "anonymous"), nil) end
end

local function repo_path(repo: any): (string?, string?)
	if type(repo) ~= "string" then return nil, "仓库须为 owner/repo" end
	local owner, name = repo:match("^([^/]+)/([^/]+)$")
	if not owner or not name or owner == "." or owner == ".." or name == "." or name == ".."
		or repo:find("[\\%z\1-\32\127]") then return nil, "仓库须为有效的 owner/repo" end
	return "/repos/" .. encode(owner) .. "/" .. encode(name), nil
end

local function http_error(status: number, logs: boolean?): string
	if status == 401 then return "Gitea 认证失败（HTTP 401）：请配置 Token 或此主机的 Git 凭据" end
	if status == 403 then return "Gitea 拒绝访问（HTTP 403）：凭据权限不足" end
	if status == 404 then return if logs then "日志不可用或已过期（HTTP 404）" else "Gitea 资源不存在或无访问权限（HTTP 404）" end
	if status == 429 then return "Gitea 请求过于频繁（HTTP 429）" end
	return "Gitea 请求失败（HTTP " .. tostring(status) .. "）"
end

-- The daemon often inherits HTTP_PROXY/ALL_PROXY (a desktop VPN or Clash).
-- A private Gitea must not be sent through it: the proxy may answer 502.
-- For private hosts, curl (direct, no proxy) is the primary transport; fetch
-- remains the fallback and the only transport for public hosts. Credentials
-- travel in curl's config on stdin, never in argv.
local function private_base(base: string): boolean
	local host = base:match("^https?://%[([^%]]+)%]") or base:match("^https?://([^/:]+)")
	if not host then return false end
	host = host:lower()
	if host == "localhost" or host == "::1" or host:match("^127%.") or host:match("^10%.")
		or host:match("^192%.168%.") or host:match("^169%.254%.") or host:match("%.local$")
		or host:match("%.lan$") or host:match("%.internal$")
		or (host:find(":", 1, true) and (host:match("^fe80:") or host:match("^f[cd]"))) then
		return true
	end
	local second = host:match("^172%.(%d+)%.")
	return second ~= nil and tonumber(second) >= 16 and tonumber(second) <= 31
end

local function curl_quote(value: string): string
	value = value:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\r", "\\r"):gsub("\n", "\\n")
	return '"' .. value .. '"'
end

local function curl_config(c: any, extra: { [string]: string }?): string
	local headers = {}
	for name, value in c.headers do headers[name] = value end
	for name, value in extra or {} do headers[name] = value end
	local lines = { "silent", "show-error", "max-time = " .. tostring(TIMEOUT // 1000), "max-redirs = 10" }
	for name, value in headers do
		table.insert(lines, "header = " .. curl_quote(tostring(name) .. ": " .. tostring(value)))
	end
	return table.concat(lines, "\n") .. "\n"
end

local function curl_output(stdout: string): (string?, number?)
	local body, code = stdout:match("^(.*)\n(%d%d%d)$")
	return body, if code then tonumber(code) else nil
end

local function decode_json(body: string): (any?, string?)
	local ok, value = pcall(tern.json.decode, body)
	if not ok or type(value) ~= "table" then return nil, "Gitea 返回了无效的 JSON 对象" end
	return value, nil
end

local function curl_json(c: any, url: string, cb: (any?, string?, boolean?) -> ())
	local argv = {
		"curl", "--config", "-", "--noproxy", "*", "--location", "--max-time", tostring(TIMEOUT // 1000),
		"--write-out", "\n%{http_code}", "--url", url,
	}
	local ok = pcall(tern.process.run, argv, { timeout_ms = TIMEOUT + 2000, stdin = curl_config(c) }, function(result: ProcessResult)
		if result.timed_out then cb(nil, "Gitea 直连请求超时（10 秒）", true); return end
		if result.status ~= 0 then cb(nil, "Gitea 直连请求失败（curl 退出码 " .. tostring(result.status) .. "）", true); return end
		local body, status = curl_output(result.stdout)
		if not status then cb(nil, "Gitea 直连请求返回了无法解析的响应", true); return end
		if status ~= 200 then cb(nil, http_error(status), false); return end
		local value, err = decode_json(body or "")
		cb(value, err, err ~= nil)
	end)
	if not ok then cb(nil, "Gitea 直连回退不可用（需要 curl）", true) end
end

local function fetch_remote_json(c: any, url: string, cb: (any?, string?, boolean?) -> ())
	local ok = pcall(tern.fetch, url, {
		method = "GET", headers = c.headers, timeout_ms = TIMEOUT,
	}, function(result: FetchResult)
		if result.error then
			cb(nil, if result.timed_out then "Gitea 请求超时（10 秒）" else "Gitea 网络请求失败（连接、TLS 或响应大小限制）", true)
			return
		end
		if result.status ~= 200 then cb(nil, http_error(result.status), result.status >= 500); return end
		local value, err = decode_json(result.body)
		cb(value, err, err ~= nil)
	end)
	if not ok then cb(nil, "无法发起 Gitea 请求，请检查地址和请求设置", true) end
end

local function fetch_json(c: any, path: string, cb: Callback)
	local url = c.base_url .. "/api/v1" .. path
	if private_base(c.base_url) then
		curl_json(c, url, function(value: any, err: string?, transport: boolean?)
			if value then cb(value, nil)
			elseif transport then fetch_remote_json(c, url, function(remote: any, remote_err: string?) cb(remote, remote_err) end)
			else cb(nil, err) end
		end)
		return
	end
	fetch_remote_json(c, url, function(value: any, err: string?, retryable: boolean?)
		if value then cb(value, nil); return end
		if not retryable then cb(nil, err); return end
		curl_json(c, url, function(direct: any, direct_err: string?) cb(direct, direct_err or err) end)
	end)
end

local function repository(c: any, repo: any, suffix: string, cb: Callback)
	local path, err = repo_path(repo)
	if not path then cb(nil, err); return end
	fetch_json(c, path .. suffix, cb)
end

local function array(value: any, key: string): (any?, string?)
	local items = value[key]
	if type(items) ~= "table" or items == tern.json.null then return nil, "Gitea 响应缺少有效的 " .. key .. " 列表" end
	local count = 0
	for index, item in items do
		if not integer(index, 1) or type(item) ~= "table" or item == tern.json.null then return nil, "Gitea 返回了格式错误的 " .. key .. " 列表" end
		count += 1
	end
	if count ~= #items then return nil, "Gitea 返回了不连续的 " .. key .. " 列表" end
	return items, nil
end

local function total(value: any): number?
	return integer(value.total_count, 0)
end

function M.repo(c: any, full_name: string, cb: Callback)
	repository(c, full_name, "", function(value, err)
		if not value then cb(nil, err); return end
		if type(value.full_name) ~= "string" or type(value.default_branch) ~= "string" then cb(nil, "Gitea 返回了无效的仓库信息"); return end
		cb(value, nil)
	end)
end

function M.branch(c: any, repo: string, branch: string, cb: Callback)
	if type(branch) ~= "string" or branch == "" or branch:find("[%z\1-\32\127]") then cb(nil, "分支名称无效"); return end
	repository(c, repo, "/branches/" .. encode(branch), function(value, err)
		if not value then cb(nil, err); return end
		if type(value.name) ~= "string" or value.name == "" then cb(nil, "Gitea 返回了无效的分支信息"); return end
		cb(value, nil)
	end)
end

function M.search(c: any, query: string, page: number, cb: Callback)
	if type(query) ~= "string" or not integer(page, 1) then cb(nil, "搜索参数无效"); return end
	fetch_json(c, "/repos/search?q=" .. encode(query) .. "&page=" .. tostring(page) .. "&limit=20", function(value, err)
		if not value then cb(nil, err); return end
		local items, list_error = array(value, "data")
		if not items then cb(nil, list_error); return end
		if value.ok == false then cb(nil, "Gitea 仓库搜索失败"); return end
		for _, item in items do
			if type(item.full_name) ~= "string" then cb(nil, "Gitea 返回了无效的仓库搜索结果"); return end
		end
		local count = total(value)
		cb({ data = items, more = if count then page * 20 < count else #items == 20 }, nil)
	end)
end

local function all_pages(c: any, repo: string, suffix: string, key: string, cb: Callback)
	local out, seen = {}, {}
	local page = 1
	local function next_page()
		repository(c, repo, suffix .. "?page=" .. tostring(page) .. "&limit=" .. tostring(PAGE_SIZE), function(value, err)
			if not value then cb(nil, err); return end
			local items, list_error = array(value, key)
			if not items then cb(nil, list_error); return end
			local count = total(value)
			if value.total_count ~= nil and not count then cb(nil, "Gitea 返回了无效的分页总数"); return end
			local added = 0
			for _, item in items do
				local id = item.id
				if (type(id) ~= "string" and not integer(id, 1)) or id == "" then cb(nil, "Gitea 列表项目缺少有效 ID"); return end
				local identity = tostring(id)
				if not seen[identity] then
					seen[identity] = true
					table.insert(out, item)
					added += 1
				end
			end
			local more = if count then #out < count else #items >= PAGE_SIZE
			if (#items > 0 and added == 0) or (more and #items == 0) then cb(nil, "Gitea 分页未前进，服务器可能忽略了 page 参数"); return end
			if not more then cb(out, nil); return end
			page += 1
			next_page()
		end)
	end
	next_page()
end

function M.workflows(c: any, repo: string, cb: Callback)
	all_pages(c, repo, "/actions/workflows", "workflows", cb)
end

function M.runs(c: any, repo: string, branch: string, page: number, cb: Callback, status: string?)
	if type(branch) ~= "string" or branch == "" or branch:find("[%z\1-\32\127]") or not integer(page, 1) then cb(nil, "运行记录查询参数无效"); return end
	local filter = if status then "&status=" .. encode(status) else ""
	repository(c, repo, "/actions/runs?branch=" .. encode(branch) .. filter .. "&page=" .. tostring(page) .. "&limit=" .. tostring(PAGE_SIZE), function(value, err)
		if not value then cb(nil, err); return end
		local items, list_error = array(value, "workflow_runs")
		if not items then cb(nil, list_error); return end
		local count = total(value)
		if not count then cb(nil, "Gitea 运行记录响应缺少有效的 total_count"); return end
		for _, item in items do
			if not integer(item.id, 1) then cb(nil, "Gitea 返回了无效的运行 ID"); return end
		end
		if #items == 0 and (page - 1) * PAGE_SIZE < count then cb(nil, "Gitea 运行记录分页与总数不一致"); return end
		cb({ items = items, total = count, more = page * PAGE_SIZE < count }, nil)
	end)
end

function M.run(c: any, repo: string, id: number, cb: Callback)
	if not integer(id, 1) then cb(nil, "运行 ID 无效"); return end
	repository(c, repo, "/actions/runs/" .. tostring(id), function(value, err)
		if not value then cb(nil, err); return end
		if not integer(value.id, 1) then cb(nil, "Gitea 返回了无效的运行信息"); return end
		cb(value, nil)
	end)
end

function M.jobs(c: any, repo: string, run_id: number, cb: Callback)
	if not integer(run_id, 1) then cb(nil, "运行 ID 无效"); return end
	all_pages(c, repo, "/actions/runs/" .. tostring(run_id) .. "/jobs", "jobs", cb)
end

function M.job_view(c: any, repo: string, run: any, job: any, index: number, cursors: { any }, cb: Callback)
	local path, err = repo_path(repo)
	if not path then cb(nil, err); return end
	if type(run) ~= "table" or not integer(run.run_number, 1) then cb(nil, "网页运行编号无效"); return end
	if not integer(index, 1) then cb(nil, "网页任务位置无效"); return end
	c.web_direct = private_base(c.base_url)
	local position = if type(job) == "table" then integer(job.index, 1) or index else index
	web.job_view(c, M.job_url(c, repo, run, job, index), cursors, function(value: any, request_error: string?)
		if not value then cb(nil, request_error); return end
		local current = value.state.run.jobs[position]
		if not current or current.name ~= value.state.currentJob.title then cb(nil, "Gitea 网页任务位置已变化，请重新加载任务列表"); return end
		value.state.currentJob.status = current.status
		cb(value, nil)
	end)
end

function M.reset_web(c: any)
	web.reset(c)
end

local function utf8_text(text: string): string
	-- A suffix range may begin inside a UTF-8 codepoint.
	local first = 1
	while first <= #text do
		local byte = string.byte(text, first)
		if byte < 128 or byte >= 192 then break end
		first += 1
	end
	if first > 1 then text = text:sub(first) end
	if utf8.len(text) then return text end
	-- Preserve valid runs and replace malformed bytes; never pass invalid UTF-8 to the UI.
	local parts, start, index = {}, 1, 1
	while index <= #text do
		local a = string.byte(text, index)
		local length = if a < 128 then 1 elseif a >= 194 and a <= 223 then 2 elseif a >= 224 and a <= 239 then 3 elseif a >= 240 and a <= 244 then 4 else 0
		local valid = length > 0
		if valid and index + length - 1 > #text then
			if index > start then table.insert(parts, text:sub(start, index - 1)) end
			return table.concat(parts)
		end
		for offset = 1, length - 1 do
			local byte = string.byte(text, index + offset)
			if byte < 128 or byte > 191 or (offset == 1 and ((a == 224 and byte < 160) or (a == 237 and byte >= 160) or (a == 240 and byte < 144) or (a == 244 and byte >= 144))) then valid = false; break end
		end
		if valid then index += length else
			if index > start then table.insert(parts, text:sub(start, index - 1)) end
			table.insert(parts, "\239\191\189")
			index += 1
			start = index
		end
	end
	if start <= #text then table.insert(parts, text:sub(start)) end
	return table.concat(parts)
end

local function log_result(text: string, status: number, content_range: string?, received: number, limit: number): (any?, string?)
	local truncated = false
	if status == 206 then
		local begin_text, finish_text, total_text = (content_range or ""):match("^bytes (%d+)%-(%d+)/(%d+)$")
		local begin, finish, size = tonumber(begin_text), tonumber(finish_text), tonumber(total_text)
		if not begin or not finish or not size or finish < begin or finish >= size or finish - begin + 1 ~= received or finish ~= size - 1 then
			return nil, "Gitea 返回了无效的日志 Content-Range"
		end
		truncated = begin > 0
		if truncated then
			local newline = text:find("\n", 1, true)
			text = if newline then text:sub(newline + 1) else ""
		end
	elseif #text > limit then
		return nil, "日志响应超过快照上限：服务器未正确支持 Range，请在 Gitea 网页查看"
	end
	text = utf8_text(text)
	return { text = text, truncated = truncated, bytes = #text }, nil
end

local function fetch_logs(c: any, url: string, limit: number, cb: (any?, string?, boolean?) -> ())
	local headers = {}
	for name, value in c.headers do headers[name] = value end
	headers.Accept = "text/plain"
	headers.Range = "bytes=-" .. tostring(limit)
	headers["Accept-Encoding"] = "identity"
	local chunks, received, oversized = {}, 0, false
	local response_status: number? = nil
	local response_headers: { [string]: string }? = nil
	local ok = pcall(tern.fetch, url, {
		method = "GET", headers = headers, timeout_ms = TIMEOUT,
		stream = function(chunk: string, head: FetchHead): boolean?
			response_status, response_headers = head.status, head.headers
			if head.status ~= 200 and head.status ~= 206 then return false end
			local declared = tonumber(head.headers["content-length"])
			if (declared and declared > limit) or received + #chunk > limit then oversized = true; return false end
			received += #chunk
			table.insert(chunks, chunk)
			return nil
		end,
	}, function(result: FetchResult)
		if oversized then cb(nil, "日志响应超过快照上限：服务器未正确支持 Range，请在 Gitea 网页查看", false); return end
		local status = response_status or result.status
		if status ~= 0 and status ~= 200 and status ~= 206 then cb(nil, http_error(status, true), status >= 500); return end
		if result.error then
			cb(nil, if result.timed_out then "日志请求超时（10 秒）" else "日志请求失败（连接、TLS 或响应大小限制）；服务器可能未支持 Range", true)
			return
		end
		local headers = response_headers or result.headers
		local value, err = log_result(table.concat(chunks), result.status, headers["content-range"], received, limit)
		cb(value, err, false)
	end)
	if not ok then cb(nil, "无法发起 Gitea 日志请求", true) end
end

local function curl_logs(c: any, url: string, limit: number, cb: (any?, string?, boolean?) -> ())
	local job = url:match("/jobs/(%d+)/") or "log"
	local body_path = tern.plugin.data .. "/" .. job .. "-" .. tostring(math.floor(tern.now() * 1000)) .. ".log"
	local function cleanup()
		pcall(tern.fs.remove, body_path)
	end
	local argv = {
		"curl", "--config", "-", "--noproxy", "*", "--max-time", tostring(TIMEOUT // 1000),
		"--range", "-" .. tostring(limit), "--max-filesize", tostring(limit + 65536),
		"--create-file-mode", "0600", "--dump-header", "-", "--output", body_path,
		"--write-out", "\n%{http_code}", "--url", url,
	}
	local extra = { Accept = "text/plain", Range = "bytes=-" .. tostring(limit), ["Accept-Encoding"] = "identity" }
	local ok = pcall(tern.process.run, argv, { timeout_ms = TIMEOUT + 2000, stdin = curl_config(c, extra) }, function(result: ProcessResult)
		if result.timed_out then cleanup(); cb(nil, "日志直连请求超时（10 秒）", true); return end
		if result.status == 63 then cleanup(); cb(nil, "日志响应超过快照上限：服务器未正确支持 Range，请在 Gitea 网页查看", false); return end
		if result.status ~= 0 then cleanup(); cb(nil, "日志直连请求失败（curl 退出码 " .. tostring(result.status) .. "）；服务器可能未支持 Range", true); return end
		local raw, status = curl_output(result.stdout)
		if not raw or not status then cleanup(); cb(nil, "日志直连请求返回了无法解析的响应", true); return end
		local split = raw:find("\r\n\r\n", 1, true)
		local header_text = if split then raw:sub(1, split - 1) else raw
		local headers: { [string]: string } = {}
		for line in header_text:gmatch("[^\r\n]+") do
			local name, value = line:match("^([^:]+):%s*(.*)$")
			if name then headers[name:lower()] = value end
		end
		if status ~= 200 and status ~= 206 then cleanup(); cb(nil, http_error(status, true), false); return end
		if status == 200 and headers["content-length"] and (tonumber(headers["content-length"]) or 0) > limit then
			cleanup(); cb(nil, "日志响应超过快照上限：服务器未正确支持 Range，请在 Gitea 网页查看", false); return
		end
		local read_ok, body = pcall(tern.fs.read, body_path, limit + 1)
		cleanup()
		if not read_ok then cb(nil, "日志响应超过快照上限：服务器未正确支持 Range，请在 Gitea 网页查看", false); return end
		if #body > limit then cb(nil, "日志响应超过快照上限：服务器未正确支持 Range，请在 Gitea 网页查看", false); return end
		local value, err = log_result(body, status, headers["content-range"], #body, limit)
		cb(value, err, false)
	end)
	if not ok then cleanup(); cb(nil, "日志直连回退不可用（需要 curl）", true) end
end

function M.logs(c: any, repo: string, job_id: number, max_bytes: number, cb: Callback)
	local path, path_error = repo_path(repo)
	if not path then cb(nil, path_error); return end
	if not integer(job_id, 1) then cb(nil, "任务 ID 无效"); return end
	local limit = if integer(max_bytes, 1) then math.clamp(max_bytes, LOG_MIN, LOG_MAX) else LOG_MIN
	local url = c.base_url .. "/api/v1" .. path .. "/actions/jobs/" .. tostring(job_id) .. "/logs"
	if private_base(c.base_url) then
		curl_logs(c, url, limit, function(value: any, err: string?, transport: boolean?)
			if value then cb(value, nil)
			elseif transport then fetch_logs(c, url, limit, function(remote: any, remote_err: string?) cb(remote, remote_err) end)
			else cb(nil, err) end
		end)
		return
	end
	fetch_logs(c, url, limit, function(value: any, err: string?, retryable: boolean?)
		if value then cb(value, nil); return end
		if not retryable then cb(nil, err); return end
		curl_logs(c, url, limit, function(direct: any, direct_err: string?) cb(direct, direct_err or err) end)
	end)
end

function M.repo_url(c: any, repo: string): string
	local path = repo_path(repo)
	return if path then c.base_url .. path:sub(7) else c.base_url
end

function M.run_url(c: any, repo: string, run: any): string
	local number = if type(run) == "table" then integer(run.run_number, 1) else nil
	return if number then M.repo_url(c, repo) .. "/actions/runs/" .. tostring(number) else M.repo_url(c, repo) .. "/actions"
end

function M.job_url(c: any, repo: string, run: any, job: any, index: number): string
	local listed_index = if type(job) == "table" then integer(job.index, 1) else nil
	local position = (listed_index or integer(index, 1) or 1) - 1
	return M.run_url(c, repo, run) .. "/jobs/" .. tostring(position)
end

return M

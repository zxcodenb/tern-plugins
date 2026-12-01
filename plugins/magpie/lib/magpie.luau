--!strict
-- Magpie's public CLI is the transport: the device owns the config,
-- accounts and routing state, so the plugin never reads its private files
-- or asks for a gateway key. A device is either local or reached over SSH.
-- Every call is asynchronous.

local util = require("./util")

local M = {}

local cached_bin: string? = nil
local web_sessions: { [string]: any } = {}

-- The device the panel is pointed at. Local uses this Mac's magpie CLI;
-- SSH runs the same CLI on another machine and reads its loopback gateway
-- through that SSH connection, so no gateway key is needed or stored.
local active_device: any = {
	transport = "local",
	url = "http://127.0.0.1:3425",
}

function M.set_device(device: any)
	active_device = if type(device) == "table" then device else {
		transport = "local",
		url = "http://127.0.0.1:3425",
	}
end

function M.device(): any
	return active_device
end

local function shell_quote(text: string): string
	return "'" .. string.gsub(text, "'", "'\\''") .. "'"
end

local function ssh_command(remote: string, timeout_ms: number, device: any?): { string }
	local source = device or active_device
	local target = if type(source.ssh) == "string" then source.ssh else ""
	return {
		"ssh",
		"-o", "BatchMode=yes",
		"-o", "ConnectTimeout=8",
		"-o", "ControlMaster=auto",
		"-o", "ControlPath=/tmp/tern-magpie-%C",
		"-o", "ControlPersist=300",
		"--",
		target,
		remote,
	}
end

local function is_ssh(): boolean
	return active_device.transport == "ssh" and type(active_device.ssh) == "string" and active_device.ssh ~= ""
end

local function candidate_bins(): { string }
	local home = tern.getenv("HOME") or ""
	local out: { string } = {}
	if home ~= "" then
		table.insert(out, home .. "/.local/bin/magpie")
	end
	table.insert(out, "/opt/homebrew/bin/magpie")
	table.insert(out, "/usr/local/bin/magpie")
	table.insert(out, "/Applications/magpie.app/Contents/MacOS/magpie")
	return out
end

function M.bin(): string
	if cached_bin then
		return cached_bin
	end
	for _, path in candidate_bins() do
		local ok, exists = pcall(tern.fs.exists, path)
		if ok and exists then
			cached_bin = path
			return path
		end
	end
	cached_bin = "magpie"
	return cached_bin
end

local function run_process(argv: { string }, timeout_ms: number, cb: (string?, string?) -> (), input: string?, private_output: boolean?)
	local ok, err = pcall(function()
		tern.process.run(argv, { timeout_ms = timeout_ms, stdin = input }, function(result: ProcessResult)
			if result.timed_out then
				cb(nil, "magpie 命令超时")
				return
			end
			local status = tonumber(result.status) or -1
			if status ~= 0 then
				if private_output then
					cb(nil, "Magpie 请求未完成（退出码 " .. tostring(status) .. "）；请刷新后检查，勿直接重试保存")
					return
				end
				local detail = util.first_lines(result.stderr, 3)
				if detail == "" then
					detail = util.first_lines(result.stdout, 3)
				end
				if detail == "" then
					detail = "magpie 退出码 " .. tostring(status)
				end
				cb(nil, detail)
				return
			end
			cb(result.stdout or "", nil)
		end)
	end)
	if not ok then
		cb(nil, if private_output then "无法启动 Magpie 请求" else util.sanitize(tostring(err)))
	end
end

local function run_for(device: any, args: { string }, timeout_ms: number, cb: (string?, string?) -> (), private_output: boolean?)
	if device.transport == "ssh" then
		if type(device.ssh) ~= "string" or device.ssh == "" or string.match(device.ssh, "^[%-]") or string.find(device.ssh, "[%c]") then
			cb(nil, "SSH 设备地址无效")
			return
		end
		local parts: { string } = {}
		for _, arg in args do
			table.insert(parts, shell_quote(arg))
		end
		local remote = "PATH=\"$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:$PATH\" magpie " .. table.concat(parts, " ")
		run_process(ssh_command(remote, timeout_ms, device), timeout_ms + 12000, cb, nil, private_output)
		return
	end
	local argv: { string } = { M.bin() }
	for _, arg in args do
		table.insert(argv, arg)
	end
	run_process(argv, timeout_ms, cb, nil, private_output)
end

local function run(args: { string }, timeout_ms: number, cb: (string?, string?) -> ())
	run_for(active_device, args, timeout_ms, cb)
end

local function decode_json(out: string): (any?, string?)
	local ok, value = pcall(tern.json.decode, out)
	if not ok then
		return nil, "magpie 返回了无法解析的 JSON"
	end
	return value, nil
end

local function fetch_json(url: string, timeout_ms: number, cb: (any?, string?) -> ())
	if is_ssh() then
		local seconds = math.max(1, math.floor(timeout_ms / 1000))
		local remote = "curl -fsS --max-time " .. tostring(seconds) .. " " .. shell_quote(url)
		run_process(ssh_command(remote, timeout_ms), timeout_ms + 12000, function(out: string?, err: string?)
			if not out then
				cb(nil, err)
				return
			end
			local value, decode_err = decode_json(out)
			if not value then
				cb(nil, decode_err)
				return
			end
			cb(value, nil)
		end)
		return
	end
	local ok, err = pcall(tern.fetch, url, {
		timeout_ms = timeout_ms,
		headers = { ["Cache-Control"] = "no-store" },
	}, function(result: FetchResult)
		if result.error then
			cb(nil, util.first_lines(result.error, 2))
			return
		end
		if result.status ~= 200 then
			local detail = util.first_lines(result.body, 2)
			if detail == "" then
				detail = "HTTP " .. tostring(result.status)
			end
			cb(nil, detail)
			return
		end
		local value, decode_err = decode_json(result.body)
		if not value then
			cb(nil, decode_err)
			return
		end
		cb(value, nil)
	end)
	if not ok then
		cb(nil, util.sanitize(tostring(err)))
	end
end

local function base_url(base: string): string
	return string.gsub(base, "/+$", "")
end

--- The gateway's live route snapshot: requests going now and their cursor.
function M.live_snapshot(base: string, cb: (any?, string?) -> ())
	fetch_json(base_url(base) .. "/v1/magpie/route-events/snapshot", 1500, function(value: any, err: string?)
		if not value then
			cb(nil, err)
			return
		end
		local routes: { any } = {}
		for _, r in ipairs(value.routes or {}) do
			if type(r) == "table" then
				local provider = if type(r.provider) == "string" then r.provider else ""
				local model = if type(r.model) == "string" then r.model else ""
				local req = if provider ~= "" and model ~= ""
					then provider .. "/" .. model
					elseif model ~= "" then model
					else provider
				table.insert(routes, {
					id = tostring(r.id or ""),
					time = util.fmt_clock(r.time),
					agent = if type(r.agent) == "string" then r.agent else "?",
					provider = provider,
					model = model,
					req = req,
					phase = if type(r.phase) == "string" then r.phase else "",
					attempt = tonumber(r.attempt) or 1,
					fallback = r.fallback == true,
					status = tonumber(r.status),
					ms = tonumber(r.ms),
					ttft = tonumber(r.ttft_ms),
				})
			end
		end
		cb({
			cursor = if type(value.cursor) == "string" then value.cursor else nil,
			active = tonumber(value.active) or #routes,
			routes = routes,
		}, nil)
	end)
end

--- Recent requests from the local usage API, newest first.
function M.recent_usage(base: string, cb: (any?, string?) -> ())
	fetch_json(base_url(base) .. "/v1/magpie/usage/requests?period=today&limit=8", 5000, function(value: any, err: string?)
		if not value then
			cb(nil, err)
			return
		end
		local rows: { any } = {}
		for _, r in ipairs(value.rows or {}) do
			if type(r) == "table" then
				local provider = if type(r.provider) == "string" then r.provider else ""
				local model = if type(r.model) == "string" then r.model else ""
				local req = if type(r.req) == "string" and r.req ~= "" then r.req
					elseif provider ~= "" and model ~= "" then provider .. "/" .. model
					else model
				table.insert(rows, {
					time = util.fmt_clock(r.t),
					agent = if type(r.agent) == "string" then r.agent else "?",
					req = req,
					status = tonumber(r.status),
					ms = tonumber(r.ms),
					ttft = tonumber(r.ttft_ms),
					cost = tonumber(r.cost),
				})
			end
		end
		local retried = tonumber(value.retried)
		if retried == nil and type(value.through) == "table" then
			retried = tonumber(value.through.retried)
		end
		cb({
			rows = rows,
			calls = tonumber(value.calls) or tonumber(value.total),
			retried = retried or 0,
		}, nil)
	end)
end

function M.status(cb: (any?, string?) -> ())
	run({ "status", "--json" }, 8000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		local value, decode_err = decode_json(out)
		if not value then
			cb(nil, decode_err)
			return
		end
		cb({
			running = value.running == true,
			url = if type(value.url) == "string" then value.url else nil,
			addr = if type(value.addr) == "string" then value.addr else nil,
			role = if type(value.role) == "string" then value.role else nil,
			pid = tonumber(value.pid),
			version = if type(value.version) == "string" then value.version else nil,
			started = if type(value.started) == "string" then value.started else nil,
		}, nil)
	end)
end

local function device_key(device: any?): string
	local source = device or active_device
	return tostring(source.transport) .. ":" .. tostring(source.ssh or "") .. ":" .. tostring(source.url or "")
end

function M.reset_connection()
	web_sessions[device_key()] = nil
end

--- Restart the device's Magpie service now. This ends requests in flight.
function M.restart_service(cb: (boolean?, string?) -> ())
	run({ "daemon", "restart" }, 180000, function(out: string?, err: string?)
		if not out then
			cb(nil, err)
			return
		end
		web_sessions[device_key()] = nil
		cb(true, nil)
	end)
end

local WEB_GET = { ["/api/state"] = true, ["/api/providers"] = true }
local WEB_POST = {
	["/api/provider/save"] = true, ["/api/provider/on"] = true, ["/api/provider/off"] = true,
	["/api/provider/delete"] = true, ["/api/provider/models"] = true, ["/api/provider/test"] = true,
	["/api/provider/list"] = true, ["/api/provider/detect"] = true,
	["/api/keys/replace"] = true, ["/api/keys/add"] = true, ["/api/keys/rename"] = true,
	["/api/keys/remove"] = true, ["/api/keys/on"] = true, ["/api/keys/off"] = true,
	["/api/keys/protocol"] = true, ["/api/keys/use"] = true,
}

local function curl_value(value: string): string
	local escaped = string.gsub(value, "\\", "\\\\")
	escaped = string.gsub(escaped, '"', '\\"')
	escaped = string.gsub(escaped, "\r", "\\r")
	escaped = string.gsub(escaped, "\n", "\\n")
	escaped = string.gsub(escaped, "\t", "\\t")
	return '"' .. escaped .. '"'
end

--- Bind a complete call chain to its initiating device, not a panel's
--- later active_device. Returned transport and credentials stay in memory.
function M.device_transport(): any
	local device = { transport = active_device.transport, ssh = active_device.ssh, url = active_device.url }
	local key = device_key(device)
	local transport: any = {}

	function transport.request(method: string, path: string, body: any, timeout_ms: number, cb: (any?, string?) -> ())
		if not ((method == "GET" and WEB_GET[path] and body == nil) or (method == "POST" and WEB_POST[path] and type(body) == "table")) then
			cb(nil, "不支持的 Magpie Web 请求")
			return
		end
		local encoded: string? = nil
		if body ~= nil then
			local ok, value = pcall(tern.json.encode, body)
			if not ok or type(value) ~= "string" then
				cb(nil, "无法编码 Magpie 请求")
				return
			end
			encoded = value
		end
		local function send(session: any)
			-- No redirects, proxies, curlrc, credential argv, or remote files.
			local argv: { string } = {
				"curl", "-q", "-sS", "--noproxy", "*", "--proxy", "",
				"--proto", "=http,https", "--max-redirs", "0",
				"--max-time", tostring(math.max(1, math.ceil(timeout_ms / 1000))),
				"--request", method, "--header", "Content-Type: application/json",
				"--header", "Cache-Control: no-store", "--write-out", "\n%{http_code}",
				"--config", "-", "--url", session.base .. path,
			}
			local input = "header = " .. curl_value("Cookie: magpie_web_" .. session.port .. "=" .. session.key) .. "\n"
			if encoded then
				input ..= "data = " .. curl_value(encoded) .. "\n"
			end
			local process_timeout = timeout_ms + 1000
			if device.transport == "ssh" then
				local parts: { string } = {}
				for _, arg in argv do
					table.insert(parts, shell_quote(arg))
				end
				argv = ssh_command(table.concat(parts, " "), timeout_ms, device)
				process_timeout += 12000
			end
			run_process(argv, process_timeout, function(out: string?, err: string?)
				if not out then
					cb(nil, err)
					return
				end
				local text, code = string.match(out, "^(.*)\n(%d%d%d)$")
				local status = tonumber(code)
				if status == 401 or status == 403 or (status and status >= 300 and status < 400) then
					if web_sessions[key] == session then web_sessions[key] = nil end
					cb(nil, "Magpie Web 登录已失效或请求被重定向；请重新加载，不会自动重试保存")
					return
				end
				if not status or status < 200 or status >= 300 then
					cb(nil, "Magpie Web 请求失败（HTTP " .. tostring(status or 0) .. "）；请刷新后检查，勿直接重试保存")
					return
				end
				if status == 204 then cb({}, nil); return end
				local value, decode_err = decode_json(text or "")
				if value == nil then cb(nil, decode_err or "Magpie 返回了空数据"); return end
				-- Never forward server errors: vendors can echo keys and headers.
				if type(value) == "table" and value.error ~= nil then
					cb(nil, "Magpie 拒绝了请求；请在原生页面查看详情并刷新后检查")
					return
				end
				cb(value, nil)
			end, input, true)
		end
		local session = web_sessions[key]
		if session then send(session); return end
		run_for(device, { "daemon", "web" }, 8000, function(out: string?, err: string?)
			if not out then cb(nil, err); return end
			local base, port, token = string.match(util.strip_ansi(out), "(https?://127%.0%.0%.1:(%d+))/%?k=([%w%._~%-]+)")
			local number = tonumber(port)
			if not base or not port or not token or not number or number < 1 or number > 65535 then
				cb(nil, "请先在当前设备的 Magpie 开启回环 Web 页面")
				return
			end
			local discovered = { base = base, port = port, key = token }
			web_sessions[key] = discovered
			send(discovered)
		end, true)
	end

	-- CLI set starts from the native saved Provider and applies only these
	-- non-secret fields. Web save instead rebuilds it and is not a PATCH.
	function transport.patch(id: string, pairs: { string }, cb: (boolean?, string?) -> ())
		if #pairs == 0 then cb(true, nil); return end
		local args = { "provider", "set", id }
		for _, pair in pairs do table.insert(args, pair) end
		run_for(device, args, 30000, function(out: string?, err: string?)
			cb(if out ~= nil then true else nil, err)
		end, true)
	end

	function transport.models(id: string, ids: { string }, cb: (boolean?, string?) -> ())
		local args = { "provider", "models", id }
		if #ids == 0 then
			table.insert(args, "none")
		else
			for _, model in ids do table.insert(args, model) end
		end
		run_for(device, args, 45000, function(out: string?, err: string?)
			cb(if out ~= nil then true else nil, err)
		end, true)
	end

	-- Dedicated native commands patch only their named setting. In particular,
	-- never substitute the reconstructive Web save for a missing PATCH API.
	function transport.setting(id: string, kind: string, values: { string }, cb: (boolean?, string?) -> ())
		if kind ~= "fallback" and kind ~= "listed" and kind ~= "queue" and kind ~= "rpm" then
			cb(nil, "不支持的供应商设置")
			return
		end
		local args = { "provider", kind, id }
		for _, value in values do table.insert(args, value) end
		run_for(device, args, 30000, function(out: string?, err: string?)
			cb(if out ~= nil then true else nil, err)
		end, true)
	end
	return transport
end

local function parse_agents(value: any): { any }?
	if type(value) ~= "table" or type(value.agents) ~= "table" then
		return nil
	end
	local agents: { any } = {}
	for _, raw in value.agents do
		if type(raw) == "table" and (raw.wired == true or raw.added == true) and type(raw.name) == "string" then
			local agent: any = {
				id = raw.id,
				name = raw.name,
				path = if type(raw.path) == "string" then raw.path else "",
				connected = true,
			}
			for _, field in raw.fields or {} do
				if field.key == "model" and type(field.value) == "string" and field.value ~= "" then
					agent.model = field.value
				elseif field.key == "effort" and type(field.value) == "string" and field.value ~= "" then
					agent.effort = field.value
				end
			end
			table.insert(agents, agent)
		end
	end
	return agents
end

--- Read the same connection state as Magpie's Agents page. A model name
--- alone cannot say whether the agent actually has Magpie connected.
function M.agents(cb: (any?, string?) -> ())
	M.device_transport().request("GET", "/api/state", nil, 10000, function(value: any, err: string?)
		if value == nil then cb(nil, err); return end
		local agents = parse_agents(value)
		if not agents then cb(nil, "Magpie 没有返回 Agent 接入状态"); return end
		cb(agents, nil)
	end)
end

local function parse_group_line(line: string): any?
	local text = util.trim(util.strip_ansi(line))
	if text == "" then
		return nil
	end
	if string.find(text, "^no routing groups") or string.find(text, "^removed:") or string.find(text, "^found groups are off") then
		return nil
	end
	local parts = util.split_columns(text)
	if #parts < 3 then
		return nil
	end
	local name = parts[1]
	local ref = parts[2]
	if not string.match(ref, "^[%w%._%-/]+$") then
		return nil
	end
	local auto = false
	local without_found = string.match(name, "^(.-)%s+found$")
	if without_found then
		name = util.trim(without_found)
		auto = true
	end
	local members = if parts[4] then parts[4] else ""
	local uses = if parts[5] then parts[5] else ""
	if string.match(members, "^←") then
		uses = members
		members = ""
	end
	if string.match(ref, "^auto/") then
		auto = true
	end
	return {
		name = name,
		ref = ref,
		how = parts[3] or "",
		members = members,
		uses = uses,
		auto = auto,
	}
end

function M.groups(cb: (any?, string?) -> ())
	run({ "groups" }, 10000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		local groups: { any } = {}
		for line in string.gmatch(out, "[^\r\n]+") do
			local group = parse_group_line(line)
			if group then
				table.insert(groups, group)
			end
		end
		cb(groups, nil)
	end)
end

local function parse_member(value: string, picked_line: string): any?
	local index, id, note = string.match(value, "^(%d+)%s+(%S+)%s*(.*)$")
	if not index or not id then
		return nil
	end
	local picked = string.find(picked_line, "●", 1, true) ~= nil
	note = util.trim(string.gsub(note or "", "●", ""))
	return {
		index = tonumber(index) or 0,
		id = id,
		note = note,
		picked = picked,
	}
end

function M.group_detail(ref: string, cb: (any?, string?) -> ())
	run({ "group", ref }, 10000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		local detail: any = {
			name = ref,
			ref = ref,
			auto = string.match(ref, "^auto/") ~= nil,
			routing = "",
			stays = "",
			used_by = "",
			note = "",
			rules = "",
			levels = "",
			effort = "",
			members = {},
		}
		for line in string.gmatch(out, "[^\r\n]+") do
			local text = util.trim(util.strip_ansi(line))
			if text ~= "" then
				if string.find(text, "found by magpie") then
					detail.auto = true
				end
				local member_index, member_value = string.match(text, "^(%d+)%s+(.+)$")
				if member_index and member_value then
					local member = parse_member(text, text)
					if member then
						table.insert(detail.members, member)
					end
				end
				local k, v = string.match(text, "^(.-)%s%s+(.+)$")
				if k and v then
					k = util.trim(k)
					v = util.trim(v)
					if k == "routing" then
						detail.routing = string.match(v, "^(%S+)") or v
					elseif k == "stays" then
						detail.stays = string.match(v, "^(%S+)") or v
					elseif k == "used by" then
						detail.used_by = v
					elseif k == "note" then
						detail.note = v
					elseif k == "rules" then
						detail.rules = v
					elseif k == "levels" then
						detail.levels = v
					elseif k == "effort" then
						detail.effort = string.match(v, "^(%S+)") or v
					elseif k == "classifier" then
						detail.classifier = v
					elseif k == "models" then
						local member = parse_member(v, text)
						if member then
							table.insert(detail.members, member)
						end
					elseif string.match(k, "^%d+$") then
						local member = parse_member(k .. " " .. v, text)
						if member then
							table.insert(detail.members, member)
						end
					elseif string.match(v, "^[%w%._%-/]+$") and not string.find(k, "^%d") then
						-- The head line: "Name  auto/<model>" or "Name  group/<id>".
						detail.name = k
						detail.ref = v
					end
				end
			end
		end
		cb(detail, nil)
	end)
end

local function normalize_quota(q: any): any
	local windows: { any } = {}
	for _, w in ipairs(q.windows or {}) do
		local remaining = tonumber(w.remaining)
		local used = tonumber(w.used)
		if remaining == nil and used ~= nil then
			remaining = 100 - used
		end
		table.insert(windows, {
			name = if type(w.name) == "string" then w.name else "",
			used = used,
			remaining = remaining,
			reset = util.fmt_reset(w.resetsAt),
			display = if type(w.display) == "string" then w.display else nil,
			text = w.text == true,
			unlimited = w.unlimited == true,
			holds_why = if type(w.holdsWhy) == "string" then w.holdsWhy else nil,
		})
	end
	return {
		provider = if type(q.provider) == "string" then q.provider else "",
		name = if type(q.name) == "string" then q.name else "",
		kind = if type(q.kind) == "string" then q.kind else "",
		user = if type(q.user) == "string" then q.user else "",
		alias = if type(q.alias) == "string" then q.alias else nil,
		seat = if type(q.seat) == "string" then q.seat else nil,
		balance = if type(q.balance) == "string" then q.balance else nil,
		error = if type(q.error) == "string" then q.error else nil,
		last = q.last == true,
		from = if type(q.from) == "string" then q.from else nil,
		windows = windows,
	}
end

function M.quotas(cb: (any?, string?) -> ())
	run({ "quota", "--json" }, 30000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		local value, decode_err = decode_json(out)
		if not value then
			cb(nil, decode_err)
			return
		end
		if type(value) ~= "table" then
			cb(nil, "magpie quota 返回了意外的数据")
			return
		end
		local quotas: { any } = {}
		for _, q in ipairs(value) do
			if type(q) == "table" then
				table.insert(quotas, normalize_quota(q))
			end
		end
		cb(quotas, nil)
	end)
end

local function context_label(context: number?): string?
	if not context or context <= 0 then
		return nil
	end
	if context >= 1000 then
		local millions = context / 1000
		if millions >= 10 then
			return string.format("%.0fM", millions)
		end
		return string.format("%.1fM", millions):gsub("%.0M$", "M")
	end
	return tostring(context) .. "K"
end

local function parse_model_line(parts: { string }, section: string): any?
	if #parts < 2 then
		return nil
	end
	local id = parts[1]
	if not string.match(id, "^[%w%._%-/]+$") then
		return nil
	end
	local name = parts[2]
	local level_text = if #parts >= 3 then parts[3] else ""
	local _, context_text = string.match(name, "^(.-)%s+(%d+)$")
	local context = tonumber(context_text)
	if context then
		name = string.match(name, "^(.-)%s+%d+$")
	end
	local levels: { string } = {}
	for level in string.gmatch(level_text, "[^/]+") do
		level = util.trim(level)
		if level ~= "" then
			table.insert(levels, level)
		end
	end
	local lower = string.lower(id .. " " .. name)
	return {
		id = id,
		name = name,
		section = section,
		levels = levels,
		context = context_label(context),
		routing = string.match(id, "^auto/") ~= nil or string.match(id, "^group/") ~= nil or section == "Routing groups",
		free = string.find(lower, "free", 1, true) ~= nil,
	}
end

--- The model list an agent's picker offers, grouped as `magpie models`
--- prints it. "Default" and "Disconnect" are the picker's own rows.
function M.models(agent: string, cb: (any?, string?) -> ())
	run({ "models", agent }, 15000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		local sections: { any } = {}
		local current: any? = nil
		for line in string.gmatch(out, "[^\r\n]+") do
			local text = util.trim(util.strip_ansi(line))
			if text ~= "" then
				if string.find(text, "more models") or string.find(text, "is shown every")
					or string.find(text, "^https?://") or string.find(text, "^magpie provider") then
					-- footer
				else
					local parts = util.split_columns(text)
					if #parts == 1 then
						current = { name = text, options = {} }
						table.insert(sections, current)
					elseif current then
						local option = parse_model_line(parts, current.name)
						if option then
							table.insert(current.options, option)
						end
					end
				end
			end
		end
		local out_sections: { any } = {}
		for _, section in sections do
			if #section.options > 0 then
				table.insert(out_sections, section)
			end
		end
		cb({ sections = out_sections }, nil)
	end)
end

function M.set_agent_field(agent: string, field: string, value: string, cb: (boolean?, string?) -> ())
	run({ agent, field, value }, 30000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		cb(true, nil)
	end)
end

function M.default_agent_model(agent: string, cb: (boolean?, string?) -> ())
	M.set_agent_field(agent, "model", "default", cb)
end

function M.disconnect_agent(agent: string, cb: (boolean?, string?) -> ())
	run({ agent, "default" }, 30000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		cb(true, nil)
	end)
end

function M.set_agent_model(agent: string, model: string, cb: (boolean?, string?) -> ())
	run({ agent, model }, 30000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		cb(true, nil)
	end)
end

function M.pick_group(ref: string, member: string, cb: (boolean?, string?) -> ())
	run({ "group", "pick", ref, member }, 20000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		cb(true, nil)
	end)
end

function M.refresh_quota(provider: string, user: string?, cb: (boolean?, string?) -> ())
	local args: { string } = { "quota", "refresh", provider }
	if user and user ~= "" then
		table.insert(args, user)
	end
	table.insert(args, "--json")
	run(args, 45000, function(out, err)
		if not out then
			cb(nil, err)
			return
		end
		cb(true, nil)
	end)
end

local function parse_update_check(out: string): any?
	local text = util.trim(util.strip_ansi(out))
	local latest, current = string.match(text, "magpie ([%w%._%-]+) is out %(you have ([%w%._%-]+)%)")
	if latest and current then
		return { available = true, latest = latest, current = current }
	end
	current = string.match(text, "magpie ([%w%._%-]+)")
	if current and (string.find(text, "is the latest", 1, true)
		or string.find(text, "is up to date", 1, true)
		or string.find(text, "is newer than", 1, true)) then
		return { available = false, latest = current, current = current }
	end
	return nil
end

function M.check_update(cb: (any?, string?) -> ())
	run({ "update", "check" }, 45000, function(out: string?, err: string?)
		if not out then
			cb(nil, err)
			return
		end
		local result = parse_update_check(out)
		if not result then
			cb(nil, "无法识别 Magpie 更新检查结果：" .. util.first_lines(out, 2))
			return
		end
		cb(result, nil)
	end)
end

function M.install_update(cb: (any?, string?) -> ())
	local key = device_key()
	-- Never force the gateway to drop requests. Magpie owns download,
	-- checksum validation, installation and the graceful restart request.
	run({ "update" }, 900000, function(out: string?, err: string?)
		if not out then
			cb(nil, err)
			return
		end
		web_sessions[key] = nil
		local text = util.strip_ansi(out)
		local version = string.match(text, "updated to ([%w%._%-]+)") or string.match(text, "updated [^\r\n]+ to ([%w%._%-]+)")
		if not version then
			local checked = parse_update_check(text)
			version = checked and not checked.available and checked.current or nil
		end
		if not version then
			cb(nil, "更新命令已完成，但无法识别安装版本：" .. util.first_lines(out, 3))
			return
		end
		local phase = "waiting"
		if string.find(text, "isn't running", 1, true) then
			phase = "start"
		elseif string.find(text, "quit and reopen", 1, true)
			or string.find(text, "restart it", 1, true)
			or string.find(text, "another copy", 1, true) then
			phase = "manual"
		end
		local detail = ""
		for line in string.gmatch(text, "[^\r\n]+") do
			detail = util.trim(line)
		end
		cb({ version = version, phase = phase, detail = util.sanitize(detail) }, nil)
	end)
end

return M

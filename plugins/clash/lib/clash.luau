--!strict
-- Access to a configured mihomo API and clashctl installation.
-- Commands run locally when its runtime config exists, otherwise over SSH.
-- API credentials are read on the target machine; only masked subscription
-- host labels leave this module.

local util = require("./util")

local M = {}

local default_target = tern.getenv("CLASH_SSH_TARGET") or ""
M.DEFAULT_TARGETS = if default_target ~= "" then { default_target } else {}
M.CLASH_DIR = tern.getenv("CLASHCTL_DIR") or "/opt/clashctl"
M.YQ = M.CLASH_DIR .. "/bin/yq"
M.RESOURCES = M.CLASH_DIR .. "/resources"
M.CTL = M.CLASH_DIR .. "/scripts/cmd/clashctl.sh"
M.API = "http://127.0.0.1:9090"

local SSH_OPTS = {
	"-o",
	"BatchMode=yes",
	"-o",
	"ConnectTimeout=8",
	"-o",
	"ServerAliveInterval=5",
	"-o",
	"ServerAliveCountMax=2",
	"-o",
	"LogLevel=ERROR",
}

local function ssh_program(): string
	if tern.fs.exists("/usr/bin/ssh") then
		return "/usr/bin/ssh"
	end
	return "ssh"
end

--- Detect a local installation from its configured runtime file.
function M.is_local(): boolean
	return tern.fs.exists(M.CLASH_DIR .. "/resources/runtime.yaml")
end

local function ssh_argv(target: string, script: string): { string }
	local argv: { string } = { ssh_program() }
	for _, opt in SSH_OPTS do
		table.insert(argv, opt)
	end
	table.insert(argv, target)
	table.insert(argv, "bash")
	table.insert(argv, "-c")
	table.insert(argv, util.shquote(script))
	return argv
end

--- Runs one remote script. Calls `cb(result)` on completion; returns a spawn
--- error string when the local ssh process could not start at all.
function M.run(
	target: string,
	script: string,
	timeout_ms: number,
	cb: (ProcessResult) -> ()
): string?
	local argv = if M.is_local()
		then { "/bin/bash", "-c", script }
		else ssh_argv(target, script)
	local ok, err = pcall(function()
		tern.process.run(argv, { timeout_ms = timeout_ms }, function(result: ProcessResult)
			cb(result)
		end)
	end)
	if ok then
		return nil
	end
	return tostring(err)
end

local function parse_response(result: ProcessResult): (any?, string?)
	if result.timed_out then
		return nil, "远端操作超时"
	end
	local out = result.stdout or ""
	local last = nil
	for pos in string.gmatch(out, "()\n") do
		last = tonumber(pos)
	end
	local body = out
	local code = ""
	if last then
		body = string.sub(out, 1, last - 1)
		code = string.sub(out, last + 1)
	end
	code = string.gsub(code, "%s+", "")
	local status = tonumber(code)
	if status == nil or status == 0 then
		local detail = util.first_lines(result.stderr, 3)
		if detail == "" then
			detail = util.first_lines(body, 3)
		end
		if detail == "" then
			detail = "ssh 退出码 " .. tostring(result.status)
		end
		return nil, detail
	end
	if status >= 400 then
		local message = body
		local ok, decoded = pcall(tern.json.decode, body)
		if ok and type(decoded) == "table" and type(decoded.message) == "string" then
			message = decoded.message
		end
		return nil, string.format("HTTP %d: %s", status, util.sanitize(message))
	end
	return { status = status, body = body }, nil
end

local function api_script(method: string, path: string, body: any?, timeout_ms: number): string
	local max_time = math.max(3, math.ceil(timeout_ms / 1000))
	local parts: { string } = {
		"SECRET=$("
			.. util.shquote(M.YQ)
			.. " -r '.secret // \"\"' "
			.. util.shquote(M.RESOURCES .. "/runtime.yaml")
			.. " 2>/dev/null);",
		"curl -sS --connect-timeout 3 --max-time "
			.. tostring(max_time)
			.. " -H \"Authorization: Bearer $SECRET\" -H 'Content-Type: application/json' -X "
			.. method,
	}
	if body ~= nil then
		table.insert(parts, "--data-raw " .. util.shquote(tern.json.encode(body)))
	end
	table.insert(parts, util.shquote(M.API .. path))
	table.insert(parts, "-w '\\n%{http_code}'")
	return table.concat(parts, " ")
end

--- One HTTP request to mihomo through SSH. `cb(response, err)`.
function M.request(
	target: string,
	method: string,
	path: string,
	body: any?,
	timeout_ms: number,
	cb: (any?, string?) -> ()
)
	local script = api_script(method, path, body, timeout_ms)
	local spawn_error = M.run(target, script, timeout_ms + 12000, function(result: ProcessResult)
		cb(parse_response(result))
	end)
	if spawn_error then
		cb(nil, "ssh: " .. util.sanitize(spawn_error))
	end
end

local function decode_body(response: any, err: string?): (any?, string?)
	if not response then
		return nil, err
	end
	local ok, decoded = pcall(tern.json.decode, response.body)
	if not ok then
		return nil, "JSON 解析失败: " .. util.first_lines(tostring(decoded), 2)
	end
	return decoded, nil
end

function M.get_json(target: string, path: string, timeout_ms: number, cb: (any?, string?) -> ())
	M.request(target, "GET", path, nil, timeout_ms, function(response: any, err: string?)
		cb(decode_body(response, err))
	end)
end

function M.get_version(target: string, cb: (any?, string?) -> ())
	M.get_json(target, "/version", 8000, cb)
end

function M.get_configs(target: string, cb: (any?, string?) -> ())
	M.get_json(target, "/configs", 8000, cb)
end

function M.get_proxies(target: string, cb: (any?, string?) -> ())
	M.get_json(target, "/proxies", 12000, cb)
end

function M.get_connections(target: string, cb: (any?, string?) -> ())
	M.get_json(target, "/connections", 8000, cb)
end

function M.select_node(target: string, group: string, node: string, cb: (boolean?, string?) -> ())
	local path = "/proxies/" .. util.urlencode(group)
	M.request(target, "PUT", path, { name = node }, 12000, function(response: any, err: string?)
		if not response then
			cb(nil, err)
		else
			cb(true)
		end
	end)
end

function M.test_group(
	target: string,
	group: string,
	delay_url: string,
	timeout_ms: number,
	cb: (any?, string?) -> ()
)
	local path = "/group/"
		.. util.urlencode(group)
		.. "/delay?url="
		.. util.urlencode(delay_url)
		.. "&timeout="
		.. tostring(timeout_ms)
	M.request(target, "GET", path, nil, timeout_ms + 5000, function(response: any, err: string?)
		local data, decode_err = decode_body(response, err)
		if not data then
			cb(nil, decode_err)
		elseif type(data) ~= "table" then
			cb(nil, "测速结果不是对象")
		else
			cb(data)
		end
	end)
end

--- Subscription metadata, stripped to id and host. The raw YAML (which holds
--- full URLs with tokens) is never returned from this function.
function M.get_profiles(target: string, cb: (any?, string?) -> ())
	local script = util.shquote(M.YQ) .. " -o=json -I=0 '.' " .. util.shquote(M.RESOURCES .. "/profiles.yaml")
	local spawn_error = M.run(target, script, 20000, function(result: ProcessResult)
		if result.timed_out then
			cb(nil, "读取订阅超时")
			return
		end
		if result.status ~= 0 then
			local detail = if result.stderr ~= "" then result.stderr else result.stdout
			cb(nil, util.first_lines(detail, 3))
			return
		end
		local ok, decoded = pcall(tern.json.decode, result.stdout)
		if not ok or type(decoded) ~= "table" then
			cb(nil, "订阅元数据解析失败")
			return
		end
		local profiles: { any } = {}
		for _, item in decoded.profiles or {} do
			local id = tonumber(item.id)
			if id and type(item.url) == "string" then
				table.insert(profiles, {
					id = id,
					host = util.mask_host(item.url),
				})
			end
		end
		table.sort(profiles, function(a: any, b: any): boolean
			return a.id < b.id
		end)
		cb({
			use = tonumber(decoded.use),
			profiles = profiles,
		}, nil)
	end)
	if spawn_error then
		cb(nil, "ssh: " .. util.sanitize(spawn_error))
	end
end

local function run_clash_command(
	target: string,
	command: string,
	positives: { string },
	timeout_ms: number,
	cb: (boolean?, string?) -> ()
)
	local script = "source " .. util.shquote(M.CTL) .. " >/dev/null 2>&1; " .. command
	local spawn_error = M.run(target, script, timeout_ms, function(result: ProcessResult)
		if result.timed_out then
			cb(nil, "clashsub 超时")
			return
		end
		local combined = (result.stdout or "") .. "\n" .. (result.stderr or "")
		local positive = false
		for _, marker in positives do
			if string.find(combined, marker, 1, true) then
				positive = true
			end
		end
		local negative = string.find(combined, "验证失败", 1, true) ~= nil
			or string.find(combined, "订阅无效", 1, true) ~= nil
			or string.find(combined, "正在使用中", 1, true) ~= nil
			or string.find(combined, "不存在", 1, true) ~= nil
			or string.find(combined, "失败", 1, true) ~= nil
		if result.status ~= 0 or not positive or negative then
			cb(nil, util.first_lines(combined, 4))
			return
		end
		-- Success output may contain the full subscription URL; discard it.
		cb(true)
	end)
	if spawn_error then
		cb(nil, "ssh: " .. util.sanitize(spawn_error))
	end
end

function M.switch_profile(target: string, id: number, cb: (boolean?, string?) -> ())
	run_clash_command(target, "clashsub use " .. tostring(id), { "订阅已生效" }, 45000, function(ok: boolean?, err: string?)
		if not ok then
			cb(nil, err)
			return
		end
		M.get_profiles(target, function(data: any, profile_err: string?)
			if not data then
				cb(nil, profile_err)
				return
			end
			if data.use ~= id then
				cb(nil, "切换后 profiles.yaml 的 use 仍为 " .. tostring(data.use))
				return
			end
			cb(true)
		end)
	end)
end

function M.update_profile(target: string, id: number, cb: (boolean?, string?) -> ())
	run_clash_command(target, "clashsub update " .. tostring(id), { "订阅更新成功", "订阅已更新", "订阅已生效" }, 150000, cb)
end

function M.add_profile(target: string, url: string, cb: (boolean?, string?) -> ())
	run_clash_command(target, "clashsub add " .. util.shquote(url), { "订阅已添加" }, 150000, cb)
end

function M.delete_profile(target: string, id: number, cb: (boolean?, string?) -> ())
	run_clash_command(target, "clashsub del " .. tostring(id), { "订阅已删除" }, 30000, cb)
end

function M.set_mode(target: string, mode: string, cb: (boolean?, string?) -> ())
	if mode ~= "rule" and mode ~= "global" and mode ~= "direct" then
		cb(nil, "未知模式：" .. mode)
		return
	end
	M.request(target, "PATCH", "/configs", { mode = mode }, 12000, function(response: any, err: string?)
		if not response then
			cb(nil, err)
			return
		end
		M.get_configs(target, function(data: any, config_err: string?)
			if not data then
				cb(nil, config_err)
				return
			end
			if data.mode ~= mode then
				cb(nil, "模式未生效：" .. tostring(data.mode))
				return
			end
			cb(true)
		end)
	end)
end

function M.get_state(target: string, cb: (any?, string?) -> ())
	local script = table.concat({
		"active=$(systemctl is-active mihomo 2>/dev/null || true)",
		"tun=$("
			.. util.shquote(M.YQ)
			.. " -r '.tun.enable // false' "
			.. util.shquote(M.RESOURCES .. "/runtime.yaml")
			.. " 2>/dev/null)",
		"[ \"$tun\" = true ] || tun=false",
		"printf '{\"active\":\"%s\",\"tun\":%s}\\n' \"$active\" \"$tun\"",
	}, "; ")
	local spawn_error = M.run(target, script, 20000, function(result: ProcessResult)
		if result.timed_out then
			cb(nil, "读取代理状态超时")
			return
		end
		if result.status ~= 0 then
			cb(nil, util.first_lines(result.stderr ~= "" and result.stderr or result.stdout, 3))
			return
		end
		local ok, decoded = pcall(tern.json.decode, result.stdout)
		if not ok or type(decoded) ~= "table" then
			cb(nil, "代理状态解析失败")
			return
		end
		cb({
			active = decoded.active == "active",
			tun = decoded.tun == true,
		}, nil)
	end)
	if spawn_error then
		cb(nil, "ssh: " .. util.sanitize(spawn_error))
	end
end

function M.set_proxy(target: string, enabled: boolean, cb: (boolean?, string?) -> ())
	run_clash_command(
		target,
		"clashctl " .. (if enabled then "on" else "off"),
		{ if enabled then "已开启代理环境" else "已关闭代理环境" },
		45000,
		function(ok: boolean?, err: string?)
			if not ok then
				cb(nil, err)
				return
			end
			M.get_state(target, function(state: any, state_err: string?)
				if not state then
					cb(nil, state_err)
					return
				end
				if state.active ~= enabled then
					cb(nil, "代理状态未生效：active=" .. tostring(state.active))
					return
				end
				cb(true)
			end)
		end
	)
end

function M.set_tun(target: string, enabled: boolean, cb: (boolean?, string?) -> ())
	run_clash_command(
		target,
		"clashtun " .. (if enabled then "on" else "off") .. "; clashctl on",
		{ if enabled then "Tun 模式已开启" else "Tun 模式已关闭", "已开启代理环境" },
		75000,
		function(ok: boolean?, err: string?)
			if not ok then
				cb(nil, err)
				return
			end
			M.get_state(target, function(state: any, state_err: string?)
				if not state then
					cb(nil, state_err)
					return
				end
				if state.active ~= true or state.tun ~= enabled then
					cb(nil, "TUN 状态未生效：active=" .. tostring(state.active) .. " tun=" .. tostring(state.tun))
					return
				end
				cb(true)
			end)
		end
	)
end

function M.probe(target: string, cb: (boolean, string?) -> ())
	if M.is_local() then
		cb(true)
		return
	end
	local spawn_error = M.run(target, "true", 25000, function(result: ProcessResult)
		if result.timed_out then
			cb(false, "连接超时")
			return
		end
		if result.status ~= 0 then
			cb(false, util.first_lines(result.stderr, 2))
			return
		end
		cb(true)
	end)
	if spawn_error then
		cb(false, "ssh: " .. util.sanitize(spawn_error))
	end
end

local function unique_targets(targets: { string }): { string }
	local seen: { [string]: boolean } = {}
	local out: { string } = {}
	for _, target in targets do
		if target ~= "" and not seen[target] then
			seen[target] = true
			table.insert(out, target)
		end
	end
	return out
end

local function probe_any(targets: { string }, cb: (string?, string?) -> ())
	local list = unique_targets(targets)
	if #list == 0 then
		cb(nil, "请设置 SSH target，或在本机配置 CLASHCTL_DIR")
		return
	end
	local pending = #list
	local done = false
	local errors: { string } = {}
	for _, target in list do
		M.probe(target, function(ok: boolean, err: string?)
			if done then
				return
			end
			if ok then
				done = true
				cb(target, nil)
				return
			end
			table.insert(errors, target .. ": " .. (err or "不可达"))
			pending -= 1
			if pending == 0 then
				done = true
				cb(nil, table.concat(errors, "; "))
			end
		end)
	end
end

--- Pick a working target: user setting, then last success, then defaults.
function M.select_target(
	preferred: string?,
	last: string?,
	cb: (string?, string?) -> ()
)
	if M.is_local() then
		cb("local", nil)
		return
	end
	-- An explicit user target is authoritative: try it alone, then fall back.
	if preferred and preferred ~= "" then
		M.probe(preferred, function(ok: boolean, err: string?)
			if ok then
				cb(preferred, nil)
				return
			end
			probe_any(M.DEFAULT_TARGETS, function(found: string?, why: string?)
				if found then
					cb(found, nil)
				else
					cb(nil, (why or "不可达") .. "; " .. preferred .. ": " .. (err or "不可达"))
				end
			end)
		end)
		return
	end
	-- Automatic mode probes the last success and configured environment target.
	local candidates: { string } = {}
	if last and last ~= "" then
		table.insert(candidates, last)
	end
	for _, target in M.DEFAULT_TARGETS do
		table.insert(candidates, target)
	end
	probe_any(candidates, cb)
end

return M

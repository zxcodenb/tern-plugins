--!strict
-- The Magpie panel: Agents, quota, routing and providers.
--
-- The current device is either this Mac or a server reached over SSH. The
-- block runs that device's CLI and curls its loopback gateway through the
-- same connection; credentials stay in memory and are never saved here.

local live = require("./lib/live")
local magpie = require("./lib/magpie")
local provider_controller = require("./lib/provider_controller")
local util = require("./lib/util")
local view = require("./lib/view")

local POLL_MS = 30000
local UPDATE_CHECK_SECONDS = 6 * 60 * 60
local UPDATE_POLL_MS = 2000
local UPDATE_RESTART_SECONDS = 11 * 60
local UPDATE_DRAIN_SECONDS = 10 * 60

type State = any

local running: { [number]: State } = {}
local reconnect_update: (State) -> ()

local function version_reached(current: string?, target: string): boolean
	if current == target then return true end
	local ca, cb, cc = string.match(current or "", "^(%d+)%.(%d+)%.(%d+)$")
	local ta, tb, tc = string.match(target, "^(%d+)%.(%d+)%.(%d+)$")
	if not ca or not ta then return false end
	local a, b, c = tonumber(ca) :: number, tonumber(cb) :: number, tonumber(cc) :: number
	local x, y, z = tonumber(ta) :: number, tonumber(tb) :: number, tonumber(tc) :: number
	return a > x or (a == x and (b > y or (b == y and c > z)))
end

-- A reload can happen after installation but before the gateway restarts.
-- The check command reports the installed CLI version, status the running one.
local function resume_update(state: State)
	local info, status = state.update_info, state.status
	if state.busy or state.updating or state.update_restart or not info or not status or not status.running then return end
	if info.current == status.version or not version_reached(info.current, status.version or "") then return end
	local now = os.time()
	state.update_restart = { version = info.current, phase = "waiting", stage = "draining", since = now, last_check = now, restart_at = now + UPDATE_DRAIN_SECONDS, deadline = now + UPDATE_RESTART_SECONDS }
	state.busy = "等待 Magpie 服务重启…"
	reconnect_update(state)
end

local function retire(state: State)
	if running[state.cx.pane] == state then
		running[state.cx.pane] = nil
	end
	if state.live_timer then
		state.live_timer:cancel()
		state.live_timer = nil
	end
	if state.usage_timer then
		state.usage_timer:cancel()
		state.usage_timer = nil
	end
	if state.update_timer then
		state.update_timer:cancel()
		state.update_timer = nil
	end
	state.generation += 1
end

local function alive(state: State): boolean
	if running[state.cx.pane] ~= state then
		return false
	end
	for _, pane in tern.pane.list() do
		if pane.pane == state.cx.pane then
			return true
		end
	end
	retire(state)
	return false
end

local function render(state: State)
	if alive(state) then
		state.cx:render()
	end
end

local function set_problem(state: State, text: string, detail: string?)
	state.problem = {
		text = util.sanitize(text),
		detail = if detail and detail ~= "" then util.sanitize(detail) else nil,
	}
end

local function clear_problem(state: State)
	state.problem = nil
end

local function toast(state: State, level: string, text: string, detail: string?)
	state.cx:toast(level, util.sanitize(text), if detail and detail ~= "" then util.sanitize(detail) else nil)
end

local function selected_ids(state: State): { string }
	local out: { string } = {}
	if state.tab == "agents" then
		-- Agent rows are cards: their heads take clicks and Enter.
		return out
	elseif state.tab == "quota" then
		for i = 1, #(state.quotas or {}) do
			table.insert(out, "q:" .. tostring(i))
		end
	elseif state.tab == "providers" then
		local query = string.lower(util.trim(state.provider_query or ""))
		for _, provider in state.providers do
			if (not provider.off or state.providers_show_off) and (query == "" or string.find(string.lower(provider.name .. " " .. provider.id .. " " .. provider.host), query, 1, true)) then
				table.insert(out, "p:" .. provider.id)
			end
		end
	elseif state.tab == "routes" then
		if state.route_mode == "live" then
			return out
		end
		if state.group_ref then
			local members = if state.group_detail then state.group_detail.members or {} else {}
			for i = 1, #members do
				table.insert(out, "m:" .. tostring(i))
			end
		else
			for i = 1, #(state.groups or {}) do
				table.insert(out, "g:" .. tostring(i))
			end
		end
	end
	return out
end

local function normalize_selection(state: State)
	local ids = selected_ids(state)
	if #ids == 0 then
		state.selected = nil
		return
	end
	for _, id in ids do
		if id == state.selected then
			return
		end
	end
	state.selected = ids[1]
end

local function find_agent(state: State, name: string?): any?
	if not name then
		return nil
	end
	for _, agent in state.agents or {} do
		if agent.name == name then
			return agent
		end
	end
	return nil
end

local function normalize_model(model: string?): string?
	if not model or model == "" or model == "—" or model == "provider magpie" then
		return nil
	end
	model = string.gsub(model, "^magpie/", "")
	model = string.gsub(model, "%[.-%]$", "")
	return model
end

local function load_models(state: State, name: string)
	if state.models[name] or state.models_loading[name] then
		return
	end
	state.models_loading[name] = true
	local model_epoch = state.model_epoch
	magpie.set_device(state.device)
	local epoch = state.epoch
	magpie.models(name, function(data: any, err: string?)
		if not alive(state) or state.epoch ~= epoch or state.model_epoch ~= model_epoch then
			return
		end
		state.models_loading[name] = nil
		if data then
			state.models[name] = data
		else
			set_problem(state, "读取模型列表失败", err)
		end
		render(state)
	end)
end

local function apply_agents(state: State, agents: any)
	state.agents = agents
	if state.picker and not find_agent(state, state.picker.agent) then
		state.picker = nil
	end
	if state.open_agent and not find_agent(state, state.open_agent) then
		state.open_agent = nil
	end
	for _, agent in state.agents do
		load_models(state, agent.name)
	end
	normalize_selection(state)
end

local function apply_groups(state: State, groups: any)
	state.groups = if type(groups) == "table" then groups else {}
	normalize_selection(state)
end

local function apply_quotas(state: State, quotas: any)
	state.quotas = if type(quotas) == "table" then quotas else {}
	normalize_selection(state)
end

local providers = provider_controller.new({
	alive = alive,
	render = render,
	problem = set_problem,
	clear_problem = clear_problem,
	toast = toast,
	normalize_selection = normalize_selection,
	reload_dependents = function(state: State)
		state.model_epoch += 1
		state.models = {}
		state.models_loading = {}
		local epoch = state.epoch
		magpie.set_device(state.device)
		magpie.agents(function(agents: any, err: string?)
			if not alive(state) or state.epoch ~= epoch then
				return
			end
			if agents then
				apply_agents(state, agents)
			else
				set_problem(state, "供应商已更改，读取 Agent 失败", err)
			end
			render(state)
		end)
		magpie.groups(function(groups: any, err: string?)
			if not alive(state) or state.epoch ~= epoch then
				return
			end
			if groups then
				apply_groups(state, groups)
			else
				set_problem(state, "供应商已更改，读取路由失败", err)
			end
			render(state)
		end)
	end,
})

local function apply_status(state: State, status: any)
	if type(status) == "table" then
		state.status = status
	end
end

local function finish_refresh(state: State, pending: { value: number })
	pending.value -= 1
	if not alive(state) then
		return
	end
	if pending.value <= 0 then
		state.refreshing = false
		state.busy = nil
		resume_update(state)
		render(state)
	end
end

local function check_updates(state: State, force: boolean)
	if state.update_checking or state.updating or state.update_restart then
		return
	end
	local now = os.time()
	if not force and state.update_checked_at and now - state.update_checked_at < UPDATE_CHECK_SECONDS then
		return
	end
	local epoch = state.epoch
	state.update_checking = true
	state.update_checked_at = now
	state.update_check_error = nil
	render(state)
	magpie.set_device(state.device)
	magpie.check_update(function(info: any, err: string?)
		if not alive(state) or state.epoch ~= epoch then
			return
		end
		state.update_checking = false
		if info then
			local previous = state.update_info
			state.update_info = info
			if info.available and (not previous or previous.latest ~= info.latest) then
				toast(state, "info", "Magpie 有可用更新", info.current .. " → " .. info.latest)
			elseif force and not info.available then
				toast(state, "success", "Magpie 已是当前渠道最新版本", info.current)
			end
		else
			state.update_check_error = util.first_lines(err or "检查失败", 2)
			if force then
				toast(state, "error", "检查更新失败", state.update_check_error)
			end
		end
		resume_update(state)
		render(state)
	end)
end

local function refresh_all(state: State, ready: any?)
	if state.refreshing or state.busy or state.provider_form or state.update_restart then
		return
	end
	state.refreshing = true
	state.busy = "刷新 Magpie…"
	clear_problem(state)
	check_updates(state, false)
	render(state)
	local pending = { value = if ready then 3 else 5 }
	local epoch = state.epoch
	magpie.set_device(state.device)
	providers.load(state, function()
		finish_refresh(state, pending)
	end)

	if ready then
		apply_status(state, ready.status)
		apply_agents(state, ready.agents)
	else
		magpie.status(function(status: any, err: string?)
			if not alive(state) or state.epoch ~= epoch then
				return
			end
			if status then
				apply_status(state, status)
			else
				set_problem(state, "读取 Magpie 状态失败", err)
			end
			finish_refresh(state, pending)
		end)

		magpie.agents(function(agents: any, err: string?)
			if not alive(state) or state.epoch ~= epoch then
				return
			end
			if agents then
				apply_agents(state, agents)
			else
				set_problem(state, "读取 Agent 失败", err)
			end
			finish_refresh(state, pending)
		end)
	end

	magpie.groups(function(groups: any, err: string?)
		if not alive(state) or state.epoch ~= epoch then
			return
		end
		if groups then
			apply_groups(state, groups)
		else
			set_problem(state, "读取路由失败", err)
		end
		finish_refresh(state, pending)
	end)

	magpie.quotas(function(quotas: any, err: string?)
		if not alive(state) or state.epoch ~= epoch then
			return
		end
		if quotas then
			apply_quotas(state, quotas)
		else
			set_problem(state, "读取额度失败", err)
		end
		finish_refresh(state, pending)
	end)
end

local function poll(state: State)
	if not alive(state) then
		return
	end
	tern.timer(POLL_MS, function()
		if not alive(state) then
			return
		end
		if not state.refreshing and not state.busy and not state.provider_form then
			refresh_all(state)
		end
		poll(state)
	end)
end

local function gateway_base(state: State): string
	local device = state.device
	local url = state.status and state.status.url
	if type(device) == "table" and device.transport == "ssh" and type(device.url) == "string" and device.url ~= "" then
		return device.url
	end
	if type(url) == "string" and url ~= "" then
		return url
	end
	if type(device) == "table" and type(device.url) == "string" and device.url ~= "" then
		return device.url
	end
	return "http://127.0.0.1:3425"
end

local function apply_live(state: State, data: any)
	local routes = if type(data.routes) == "table" then data.routes else {}
	local active = tonumber(data.active) or #routes
	local seen: { [string]: boolean } = {}
	for _, route in routes do
		seen[tostring(route.id)] = true
	end
	for _, old in state.live_routes or {} do
		if not seen[tostring(old.id)] and old.phase ~= "done" then
			table.insert(state.live_recent, 1, {
				id = old.id,
				time = old.time,
				agent = old.agent,
				req = old.req,
				phase = "done",
				status = old.status,
				ms = old.ms,
				ttft = old.ttft,
				attempt = old.attempt,
			})
		end
	end
	while #state.live_recent > 6 do
		table.remove(state.live_recent, #state.live_recent)
	end
	state.live_routes = routes
	state.live_active = active
	state.live_cursor = data.cursor
	state.live_at = os.time()
	state.live_error = nil
	local sig = live.signature(routes)
	if sig ~= state.live_sig or state.live_blob == nil then
		state.live_sig = sig
		local svg = live.build(routes)
		local ok, blob = pcall(function()
			return state.cx:blob(svg, "image/svg+xml")
		end)
		if ok then
			state.live_blob = blob
		else
			state.live_error = "实时路由图渲染失败"
		end
	end
	render(state)
end

local function apply_usage(state: State, usage: any)
	state.recent_usage = if type(usage.rows) == "table" then usage.rows else {}
	state.live_calls = tonumber(usage.calls)
	state.live_retried = tonumber(usage.retried) or 0
	render(state)
end

local function live_tick(state: State)
	if not alive(state) then
		return
	end
	if not state.live_busy and not state.updating and (not state.update_restart or state.update_restart.stage == "draining") then
		state.live_busy = true
		local epoch = state.epoch
		magpie.set_device(state.device)
		magpie.live_snapshot(gateway_base(state), function(data: any, err: string?)
			if not alive(state) or state.epoch ~= epoch then
				return
			end
			state.live_busy = false
			if data then
				apply_live(state, data)
			else
				state.live_error = util.first_lines(err or "无法读取实时路由", 1)
				render(state)
			end
		end)
	end
	state.live_timer = tern.timer(1500, function()
		state.live_timer = nil
		live_tick(state)
	end)
end

local function usage_tick(state: State)
	if not alive(state) then
		return
	end
	if not state.usage_busy and not state.updating and (not state.update_restart or state.update_restart.stage == "draining") then
		state.usage_busy = true
		local epoch = state.epoch
		magpie.set_device(state.device)
		magpie.recent_usage(gateway_base(state), function(usage: any, err: string?)
			if not alive(state) or state.epoch ~= epoch then
				return
			end
			state.usage_busy = false
			if usage then
				apply_usage(state, usage)
			end
		end)
	end
	state.usage_timer = tern.timer(5000, function()
		state.usage_timer = nil
		usage_tick(state)
	end)
end

local function start_live(state: State)
	if state.live_timer then state.live_timer:cancel(); state.live_timer = nil end
	if state.usage_timer then state.usage_timer:cancel(); state.usage_timer = nil end
	live_tick(state)
	usage_tick(state)
end

-- The updater queues a graceful restart; its exit is not a readiness signal.
-- Probe the new gateway and a fresh Web session before reloading this panel.
reconnect_update = function(state: State)
	local pending = state.update_restart
	if not pending then return end
	local epoch = state.epoch
	local function current(): boolean
		return alive(state) and state.epoch == epoch and state.update_restart == pending
	end
	local function retry(err: string?)
		if not current() then return end
		pending.elapsed = math.max(0, os.time() - pending.since)
		if os.time() >= pending.deadline then
			pending.failed = true
			state.busy = nil
			local waiting = pending.stage == "draining"
			set_problem(state, if waiting then "新版已安装，服务尚未重启" else "新版已安装，自动重连超时", err or ("当前运行 " .. tostring(state.status and state.status.version or "未知") .. "，目标 " .. pending.version))
			toast(state, "error", if waiting then "等待服务重启超时" else "自动重连超时", "可点击继续检查，不会重复安装或强制中断请求")
		else
			state.update_timer = tern.timer(UPDATE_POLL_MS, function()
				state.update_timer = nil
				if current() then reconnect_update(state) end
			end)
		end
		render(state)
	end
	magpie.set_device(state.device)
	magpie.status(function(status: any, err: string?)
		if not current() then return end
		if status then apply_status(state, status) end
		pending.elapsed = math.max(0, os.time() - pending.since)
		if not status or not status.running or not version_reached(status.version, pending.version) then
			pending.stage = if status and status.running then "draining" else "connecting"
			state.busy = if pending.stage == "draining" then "等待 Magpie 服务重启…" else "等待 Magpie 服务响应…"
			retry(err)
			return
		end
		pending.stage = "connecting"
		state.busy = "正在重新连接 Magpie…"
		render(state)
		-- A session discovered before the restart has the old port/key.
		magpie.set_device(state.device)
		magpie.reset_connection()
		magpie.agents(function(agents: any, web_err: string?)
			if not current() then return end
			if not agents then retry(web_err); return end
			state.epoch += 1
			state.model_epoch += 1
			state.models, state.models_loading = {}, {}
			state.live_routes, state.live_recent, state.recent_usage = {}, {}, {}
			state.live_cursor, state.live_blob, state.live_sig, state.live_error = nil, nil, nil, nil
			state.live_busy, state.usage_busy = false, false
			state.update_restart = nil
			state.busy = nil
			refresh_all(state, { status = status, agents = agents })
			magpie.set_device(state.device)
			start_live(state)
			toast(state, "success", "Magpie 更新完成，面板已重新连接", "当前运行 " .. status.version)
		end)
	end)
end

local function install_update(state: State)
	local info = state.update_info
	if state.busy or state.update_checking or state.updating or state.update_restart or not info or not info.available then return end
	if providers.request_leave(state, "update-install") then return end
	state.picker, state.device_layer, state.confirm = nil, nil, nil
	state.epoch += 1
	local epoch = state.epoch
	if state.live_timer then state.live_timer:cancel(); state.live_timer = nil end
	if state.usage_timer then state.usage_timer:cancel(); state.usage_timer = nil end
	state.live_busy, state.usage_busy = false, false
	state.models_loading = {}
	state.updating = true
	state.busy = "正在更新 Magpie…"
	clear_problem(state)
	render(state)
	magpie.set_device(state.device)
	magpie.install_update(function(result: any, err: string?)
		if not alive(state) or state.epoch ~= epoch then return end
		state.updating = false
		if not result then
			state.busy = nil
			set_problem(state, "更新 Magpie 失败", err)
			toast(state, "error", "更新 Magpie 失败", util.first_lines(err or "", 2))
			magpie.set_device(state.device)
			start_live(state)
			render(state)
			return
		end
		result.since = os.time()
		result.restart_at = result.since + UPDATE_DRAIN_SECONDS
		result.deadline = result.since + UPDATE_RESTART_SECONDS
		result.stage = "draining"
		state.update_restart = result
		state.update_info = { available = false, current = result.version, latest = result.version }
		state.update_checked_at = os.time()
		state.busy = "等待 Magpie 服务重启…"
		render(state)
		start_live(state)
		reconnect_update(state)
	end)
end

local DEFAULT_URL = "http://127.0.0.1:3425"

local function normalize_device_url(url: any): string
	local text = util.trim(if type(url) == "string" then url else "")
	if text == "" then
		return DEFAULT_URL
	end
	if not string.match(text, "^https?://") then
		text = "http://" .. text
	end
	return string.gsub(text, "/+$", "")
end

local function load_devices(state: State)
	local saved: any = nil
	local ok, value = pcall(tern.kv.get, "magpie.devices")
	if ok and type(value) == "table" then
		saved = value
	end
	local devices: { any } = {}
	local seen: { [string]: boolean } = {}
	if type(saved) == "table" then
		for _, item in ipairs(saved) do
			if type(item) == "table" and type(item.id) == "string" and item.id ~= "" and not seen[item.id] then
				local ssh = util.trim(if type(item.ssh) == "string" then item.ssh else "")
				local name = util.trim(if type(item.name) == "string" then item.name else item.id)
				table.insert(devices, {
					id = item.id,
					name = if name ~= "" then name else item.id,
					ssh = ssh,
					url = normalize_device_url(item.url),
					transport = if ssh ~= "" then "ssh" else "local",
				})
				seen[item.id] = true
			end
		end
	end
	if not seen["local"] then
		table.insert(devices, 1, {
			id = "local",
			name = "本机",
			ssh = "",
			url = DEFAULT_URL,
			transport = "local",
		})
		seen["local"] = true
	end
	state.devices = devices
	local saved_id: any = nil
	local id_ok, id_value = pcall(tern.kv.get, "magpie.device")
	if id_ok and type(id_value) == "string" then
		saved_id = id_value
	end
	local current = nil
	for _, device in devices do
		if device.id == saved_id then
			current = device
			break
		end
	end
	if not current then
		for _, device in devices do
			if device.id == "local" then
				current = device
				break
			end
		end
	end
	state.device_id = current.id
	state.device = current
	magpie.set_device(current)
end

local function persist_devices(state: State)
	pcall(tern.kv.set, "magpie.devices", state.devices)
	pcall(tern.kv.set, "magpie.device", state.device_id)
end

local function device_by_id(state: State, id: string?): any?
	if not id then
		return nil
	end
	for _, device in state.devices or {} do
		if device.id == id then
			return device
		end
	end
	return nil
end

local function reset_device_data(state: State)
	if state.live_timer then
		state.live_timer:cancel()
		state.live_timer = nil
	end
	if state.usage_timer then
		state.usage_timer:cancel()
		state.usage_timer = nil
	end
	if state.update_timer then
		state.update_timer:cancel()
		state.update_timer = nil
	end
	state.live_busy = false
	state.usage_busy = false
	state.refreshing = false
	state.busy = nil
	state.problem = nil
	state.agents = {}
	state.quotas = {}
	state.groups = {}
	providers.reset(state)
	state.status = nil
	state.update_info = nil
	state.update_checking = false
	state.update_checked_at = nil
	state.update_check_error = nil
	state.updating = false
	state.update_restart = nil
	state.models = {}
	state.models_loading = {}
	state.model_epoch += 1
	state.open_agent = nil
	state.picker = nil
	state.selected = nil
	state.group_ref = nil
	state.group_detail = nil
	state.group_loading = false
	state.live_routes = {}
	state.live_active = 0
	state.live_cursor = nil
	state.live_recent = {}
	state.recent_usage = {}
	state.live_calls = nil
	state.live_retried = nil
	state.live_error = nil
	state.live_blob = nil
	state.live_sig = nil
	state.live_at = nil
	state.confirm = nil
	state.epoch = (state.epoch or 0) + 1
end

local function activate_device(state: State, device: any, refresh: boolean)
	state.device = device
	state.device_id = device.id
	magpie.set_device(device)
	persist_devices(state)
	reset_device_data(state)
	if refresh then
		refresh_all(state)
		start_live(state)
	end
	render(state)
end

local function use_device(state: State, id: string)
	if state.busy then
		return
	end
	local device = device_by_id(state, id)
	if not device then
		return
	end
	if state.device_id == id and state.device == device then
		state.device_layer = nil
		render(state)
		return
	end
	state.device_layer = nil
	activate_device(state, device, true)
	toast(state, "success", "已切换设备", device.name)
end

local function focus_device_field(state: State, field: string)
	local layer = state.device_layer
	if layer and layer.draft then
		layer.draft.field = field
		layer.draft.cursor = layer.draft.cursor or {}
		layer.draft.cursor.value = #(layer.draft[field] or "")
	end
	tern.timer(50, function()
		if alive(state) and state.device_layer and state.device_layer.draft then
			state.cx:frame({ { "focus", "layer.devices.value" } })
		end
	end)
end

local function open_device_layer(state: State)
	if state.busy then
		return
	end
	if providers.request_leave(state, "device-open") then
		return
	end
	state.provider_form = nil
	state.picker = nil
	state.confirm = nil
	state.device_layer = { draft = nil }
	render(state)
end

local function begin_device_form(state: State, id: string?)
	if state.busy then
		return
	end
	local device = device_by_id(state, id)
	local draft = {
		id = if device then device.id else "",
		name = if device then device.name else "",
		ssh = if device then device.ssh else "",
		url = if device then device.url else DEFAULT_URL,
		field = "name",
		cursor = { value = #(if device then device.name else "") },
	}
	state.device_layer = { draft = draft, error = nil }
	render(state)
	focus_device_field(state, "name")
end

local function apply_device_edit(state: State, ev: UiEvent)
	local layer = state.device_layer
	local draft = layer and layer.draft
	if not draft or ev.ev ~= "edit" or type(ev.id) ~= "string" then
		return
	end
	local field = draft.field or "name"
	if ev.id ~= "layer.devices.value" then
		return
	end
	local current = if type(draft[field]) == "string" then draft[field] else ""
	if type(ev.len) == "number" and ev.len ~= #current then
		return
	end
	local from = math.max(0, math.floor(tonumber(ev.from) or 0))
	local to = math.max(from, math.floor(tonumber(ev.to) or from))
	local inserted = if type(ev.text) == "string" then ev.text else ""
	draft[field] = string.sub(current, 1, from) .. inserted .. string.sub(current, to + 1)
	draft.cursor.value = util.clamp(math.floor(tonumber(ev.cursor) or #draft[field]), 0, #draft[field])
	render(state)
end

local function device_edit_key(state: State, key: Key): boolean
	local layer = state.device_layer
	local draft = layer and layer.draft
	if not draft then
		return false
	end
	local field = draft.field or "name"
	local value = if type(draft[field]) == "string" then draft[field] else ""
	local cursor = util.clamp(draft.cursor and draft.cursor.value or #value, 0, #value)
	if key.name == "backspace" then
		if cursor > 0 then
			value = string.sub(value, 1, cursor - 1) .. string.sub(value, cursor + 1)
			cursor -= 1
		end
	elseif key.name == "delete" then
		if cursor < #value then
			value = string.sub(value, 1, cursor) .. string.sub(value, cursor + 2)
		end
	elseif key.name == "left" then
		cursor = math.max(0, cursor - 1)
	elseif key.name == "right" then
		cursor = math.min(#value, cursor + 1)
	elseif key.name == "home" then
		cursor = 0
	elseif key.name == "end" then
		cursor = #value
	elseif key.name == "paste" then
		local text = if type(key.text) == "string" then key.text else ""
		value = string.sub(value, 1, cursor) .. text .. string.sub(value, cursor + 1)
		cursor += #text
	else
		local typed = if type(key.text) == "string" and key.text ~= "" then key.text
			elseif #key.name == 1 then key.name
			else ""
		if typed == "" then
			return false
		end
		value = string.sub(value, 1, cursor) .. typed .. string.sub(value, cursor + 1)
		cursor += #typed
	end
	draft[field] = value
	draft.cursor.value = cursor
	render(state)
	return true
end

local function save_device_form(state: State)
	local layer = state.device_layer
	local draft = layer and layer.draft
	if not draft then
		return
	end
	local name = util.trim(draft.name)
	local ssh = util.trim(draft.ssh)
	local url = normalize_device_url(draft.url)
	if name == "" then
		layer.error = "设备名称不能为空"
		render(state)
		return
	end
	if ssh ~= "" and (string.sub(ssh, 1, 1) == "-" or string.find(ssh, "%s") or not string.match(ssh, "^[%w%._%-@:%[%]]+$")) then
		layer.error = "SSH 目标应类似 user@host.example"
		render(state)
		return
	end
	local host = string.match(url, "^https?://([^/:]+)") or ""
	if ssh == "" and host ~= "127.0.0.1" and host ~= "localhost" and host ~= "[::1]" then
		layer.error = "远程网关需要 SSH 目标；本机设备才可留空"
		render(state)
		return
	end
	local device = {
		id = if draft.id ~= "" then draft.id else "dev-" .. tostring(os.time()) .. "-" .. tostring(#state.devices + 1),
		name = name,
		ssh = ssh,
		url = url,
		transport = if ssh ~= "" then "ssh" else "local",
	}
	local replaced = false
	for i, item in state.devices do
		if item.id == device.id then
			state.devices[i] = device
			replaced = true
			break
		end
	end
	if not replaced then
		table.insert(state.devices, device)
	end
	state.device_layer = nil
	if state.device_id == device.id then
		activate_device(state, device, true)
	elseif not replaced then
		use_device(state, device.id)
	else
		persist_devices(state)
		render(state)
	end
end

local function remove_device(state: State, id: string)
	if id == "local" or id == state.device_id then
		toast(state, "error", "不能移除当前设备", "先切换到另一台设备")
		return
	end
	for i, device in state.devices do
		if device.id == id then
			table.remove(state.devices, i)
			persist_devices(state)
			render(state)
			toast(state, "success", "已移除设备", device.name)
			return
		end
	end
end

local function focus_picker(state: State)
	tern.timer(50, function()
		if alive(state) and state.picker then
			state.cx:frame({ { "focus", "layer.model-picker.search" } })
		end
	end)
end

local function current_option(state: State, agent: any): any?
	local data = state.models[agent.name]
	if not data then
		return nil
	end
	local model = normalize_model(agent.model)
	if not model then
		return nil
	end
	for _, section in data.sections or {} do
		for _, option in section.options or {} do
			if normalize_model(option.id) == model then
				return option
			end
		end
	end
	return nil
end

local function current_levels(state: State, agent: any): { string }
	local option = current_option(state, agent)
	if option and type(option.levels) == "table" then
		return option.levels
	end
	return {}
end

local function open_picker(state: State, name: string)
	local agent = find_agent(state, name)
	if not agent then
		return
	end
	state.confirm = nil
	state.picker = { agent = name, query = "", cursor = 0, filter = "all" }
	load_models(state, name)
	render(state)
	focus_picker(state)
end

local function close_picker(state: State)
	state.picker = nil
	render(state)
end

local function insert_picker_text(state: State, text: string)
	local picker = state.picker
	if not picker then
		return
	end
	local cursor = util.clamp(picker.cursor or 0, 0, #picker.query)
	picker.query = string.sub(picker.query, 1, cursor) .. text .. string.sub(picker.query, cursor + 1)
	picker.cursor = cursor + #text
end

local function apply_picker_edit(state: State, ev: UiEvent)
	local picker = state.picker
	if not picker or ev.ev ~= "edit" or ev.id ~= "layer.model-picker.search" then
		return
	end
	local current = picker.query
	if type(ev.len) == "number" and ev.len ~= #current then
		return
	end
	local from = math.max(0, math.floor(tonumber(ev.from) or 0))
	local to = math.max(from, math.floor(tonumber(ev.to) or from))
	local inserted = if type(ev.text) == "string" then ev.text else ""
	picker.query = string.sub(current, 1, from) .. inserted .. string.sub(current, to + 1)
	picker.cursor = util.clamp(math.floor(tonumber(ev.cursor) or #picker.query), 0, #picker.query)
	render(state)
end

local function picker_edit_key(state: State, key: Key): boolean
	local picker = state.picker
	if not picker then
		return false
	end
	if key.name == "backspace" then
		if picker.cursor > 0 then
			local cursor = picker.cursor
			picker.query = string.sub(picker.query, 1, cursor - 1) .. string.sub(picker.query, cursor + 1)
			picker.cursor = cursor - 1
		end
		return true
	end
	if key.name == "delete" then
		if picker.cursor < #picker.query then
			local cursor = picker.cursor
			picker.query = string.sub(picker.query, 1, cursor) .. string.sub(picker.query, cursor + 2)
		end
		return true
	end
	if key.name == "left" then
		picker.cursor = math.max(0, picker.cursor - 1)
		return true
	end
	if key.name == "right" then
		picker.cursor = math.min(#picker.query, picker.cursor + 1)
		return true
	end
	if key.name == "home" then
		picker.cursor = 0
		return true
	end
	if key.name == "end" then
		picker.cursor = #picker.query
		return true
	end
	if key.name == "paste" and key.text then
		insert_picker_text(state, key.text)
		return true
	end
	if key.text and key.text ~= "" and not key.ctrl and not key.alt and not key.meta then
		insert_picker_text(state, key.text)
		return true
	end
	return false
end

local function finish_agent_action(state: State, name: string, text: string, detail: string?)
	if not alive(state) then
		return
	end
	local epoch = state.epoch
	magpie.agents(function(agents: any, err: string?)
		if not alive(state) or state.epoch ~= epoch then
			return
		end
		state.busy = nil
		if agents then
			apply_agents(state, agents)
			if not find_agent(state, name) then
				state.models[name] = nil
				state.models_loading[name] = nil
			end
			clear_problem(state)
			toast(state, "success", text, detail)
		else
			set_problem(state, "操作已保存，读取 Agent 失败", err)
			toast(state, "error", "读取 Agent 失败", util.first_lines(err or "", 1))
		end
		render(state)
	end)
end

local function pick_model(state: State, section_index: number, option_index: number)
	local picker = state.picker
	if not picker or state.busy then
		return
	end
	local data = state.models[picker.agent]
	local section = data and (data.sections or {})[section_index]
	local option = section and (section.options or {})[option_index]
	if not option then
		return
	end
	local agent = picker.agent
	state.picker = nil
	state.busy = "设置模型…"
	render(state)
	magpie.set_agent_model(agent, option.id, function(ok: boolean?, err: string?)
		if not alive(state) then
			return
		end
		if not ok then
			state.busy = nil
			set_problem(state, "设置模型失败", err)
			toast(state, "error", "设置模型失败", util.first_lines(err or "", 1))
			state.picker = picker
			render(state)
			focus_picker(state)
			return
		end
		finish_agent_action(state, agent, "模型已设置", agent .. " → " .. option.id)
	end)
end

local function pick_default(state: State)
	local picker = state.picker
	if not picker or state.busy then
		return
	end
	local agent = picker.agent
	state.picker = nil
	state.busy = "恢复默认模型…"
	render(state)
	magpie.default_agent_model(agent, function(ok: boolean?, err: string?)
		if not alive(state) then
			return
		end
		if not ok then
			state.busy = nil
			set_problem(state, "恢复默认模型失败", err)
			toast(state, "error", "恢复默认模型失败", util.first_lines(err or "", 1))
			state.picker = picker
			render(state)
			return
		end
		finish_agent_action(state, agent, "已恢复默认模型", agent)
	end)
end

local function pick_disconnect(state: State)
	local picker = state.picker
	if not picker or state.busy then
		return
	end
	local agent = picker.agent
	state.picker = nil
	state.busy = "断开 magpie…"
	render(state)
	magpie.disconnect_agent(agent, function(ok: boolean?, err: string?)
		if not alive(state) then
			return
		end
		if not ok then
			state.busy = nil
			set_problem(state, "断开 magpie 失败", err)
			toast(state, "error", "断开 magpie 失败", util.first_lines(err or "", 1))
			state.picker = picker
			render(state)
			return
		end
		finish_agent_action(state, agent, "已断开 magpie", agent)
	end)
end

local function set_effort(state: State, level: string)
	local agent = find_agent(state, state.open_agent)
	if not agent or state.busy then
		return
	end
	if not table.find(current_levels(state, agent), level) or level == agent.effort then
		return
	end
	local previous_effort = agent.effort
	local epoch = state.epoch
	-- Keep the select controlled so a failed write restores the previous value.
	agent.effort = level
	state.busy = "设置推理强度…"
	render(state)
	magpie.set_agent_field(agent.name, "effort", level, function(ok: boolean?, err: string?)
		if not alive(state) or state.epoch ~= epoch then
			return
		end
		if not ok then
			agent.effort = previous_effort
			state.busy = nil
			set_problem(state, "设置推理强度失败", err)
			toast(state, "error", "设置推理强度失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		finish_agent_action(state, agent.name, "推理强度已设置", level)
	end)
end

local function disconnect_agent(state: State, name: string)
	local agent = find_agent(state, name)
	if not agent or state.busy then
		return
	end
	local epoch = state.epoch
	agent.connected = false
	state.busy = "断开 magpie…"
	render(state)
	magpie.disconnect_agent(agent.name, function(ok: boolean?, err: string?)
		if not alive(state) or state.epoch ~= epoch then
			return
		end
		if not ok then
			agent.connected = true
			state.busy = nil
			set_problem(state, "断开 magpie 失败", err)
			toast(state, "error", "断开 magpie 失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		finish_agent_action(state, agent.name, "已断开 magpie", agent.name)
	end)
end

local function toggle_agent(state: State, name: string, open: boolean)
	if not find_agent(state, name) then
		return
	end
	if open then
		state.open_agent = name
		load_models(state, name)
	elseif state.open_agent == name then
		state.open_agent = nil
	end
	render(state)
end

local function refresh_quota(state: State, index: number)
	local quota = (state.quotas or {})[index]
	if not quota then
		return
	end
	if state.busy or state.refreshing then
		toast(state, "info", "正在刷新，稍后再试")
		return
	end
	if quota.provider == "" then
		return
	end
	state.busy = "刷新额度…"
	render(state)
	magpie.refresh_quota(quota.provider, quota.user, function(ok: boolean?, err: string?)
		if not alive(state) then
			return
		end
		if not ok then
			state.busy = nil
			set_problem(state, "刷新额度失败", err)
			toast(state, "error", "刷新额度失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		magpie.quotas(function(quotas: any, quota_err: string?)
			if not alive(state) then
				return
			end
			state.busy = nil
			if quotas then
				apply_quotas(state, quotas)
				clear_problem(state)
				toast(state, "success", "额度已刷新", quota.name)
			else
				set_problem(state, "读取额度失败", quota_err)
			end
			render(state)
		end)
	end)
end

local function load_group(state: State, ref: string)
	state.route_mode = "groups"
	state.group_ref = ref
	state.group_detail = nil
	state.group_loading = true
	state.selected = nil
	clear_problem(state)
	render(state)
	magpie.group_detail(ref, function(detail: any, err: string?)
		if not alive(state) or state.group_ref ~= ref then
			return
		end
		state.group_loading = false
		if detail then
			state.group_detail = detail
			normalize_selection(state)
		else
			set_problem(state, "读取路由组失败", err)
			state.group_detail = {
				name = ref,
				ref = ref,
				routing = "",
				stays = "",
				used_by = "",
				note = "",
				rules = "",
				members = {},
			}
		end
		render(state)
	end)
end

local function back_groups(state: State)
	state.route_mode = "groups"
	state.group_ref = nil
	state.group_detail = nil
	state.group_loading = false
	state.selected = nil
	normalize_selection(state)
	render(state)
end

local function refresh_routes(state: State, ref: string?)
	if state.busy or state.refreshing then
		return
	end
	state.busy = "刷新路由…"
	render(state)
	magpie.groups(function(groups: any, err: string?)
		if not alive(state) then
			return
		end
		state.busy = nil
		if not groups then
			set_problem(state, "读取路由失败", err)
			render(state)
			return
		end
		apply_groups(state, groups)
		clear_problem(state)
		if ref then
			load_group(state, ref)
		else
			render(state)
		end
	end)
end

local function ask_pick(state: State, index: number)
	local detail = state.group_detail
	local member = detail and (detail.members or {})[index]
	if not detail or not member or member.picked then
		return
	end
	state.confirm = {
		kind = "pick",
		title = "切换路由？",
		detail = detail.name .. " → " .. member.id .. "（将改为手动路由）",
		ref = detail.ref,
		member = member.id,
	}
	render(state)
end

local handle_action: (State, string, string?, any) -> ()

local function confirm_yes(state: State)
	local confirm = state.confirm
	if not confirm then
		return
	end
	local restarting = confirm.kind == "update-restart"
	if state.busy and not restarting then
		return
	end
	state.confirm = nil
	if restarting then
		local pending = state.update_restart
		if not pending or pending.stage ~= "draining" then
			render(state)
			return
		end
		pending.restarting = true
		local epoch = state.epoch
		state.busy = "正在重启 Magpie 服务…"
		clear_problem(state)
		render(state)
		magpie.set_device(state.device)
		magpie.restart_service(function(ok: boolean?, err: string?)
			if not alive(state) or state.epoch ~= epoch then
				return
			end
			pending.restarting = nil
			pending.deadline = os.time() + 3 * 60
			if not ok then
				toast(state, "error", "重启请求未确认", util.first_lines(err or "仍在等待服务重启", 1))
			end
			pending.stage = "connecting"
			state.busy = "等待 Magpie 服务响应…"
			render(state)
			reconnect_update(state)
		end)
		return
	end
	if confirm.kind == "provider-delete" then
		providers.remove_confirmed(state, confirm.id)
		return
	end
	if confirm.kind == "provider-discard" or confirm.kind == "provider-key-delete" then
		local next_action = providers.confirm(state, confirm)
		if next_action then handle_action(state, next_action, nil, nil) end
		render(state)
		return
	end
	if confirm.kind ~= "pick" then
		render(state)
		return
	end
	state.busy = "切换路由…"
	render(state)
	magpie.pick_group(confirm.ref, confirm.member, function(ok: boolean?, err: string?)
		if not alive(state) then
			return
		end
		state.busy = nil
		if not ok then
			set_problem(state, "切换路由失败", err)
			toast(state, "error", "切换路由失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		clear_problem(state)
		toast(state, "success", "已切换路由", confirm.member)
		refresh_routes(state, confirm.ref)
	end)
end

local function confirm_no(state: State)
	state.confirm = nil
	providers.restore_focus(state)
	render(state)
end

local function move_selection(state: State, delta: number, _cx: BlockCx): boolean
	local ids = selected_ids(state)
	if #ids == 0 then
		return false
	end
	local index = 1
	for i, id in ids do
		if id == state.selected then
			index = i
			break
		end
	end
	index = util.clamp(index + delta, 1, #ids)
	state.selected = ids[index]
	render(state)
	return true
end

local function set_tab(state: State, tab: string)
	if tab ~= "agents" and tab ~= "quota" and tab ~= "routes" and tab ~= "providers" then
		return
	end
	if providers.request_leave(state, "tab:" .. tab) then
		return
	end
	state.provider_adding = false
	state.tab = tab
	state.picker = nil
	state.confirm = nil
	state.selected = nil
	normalize_selection(state)
	if tab == "providers" and not state.providers_loaded and not state.providers_loading then
		providers.load(state)
	end
	render(state)
end

local function activate_item(state: State, item: string?)
	if not item then
		return
	end
	local provider = string.match(item, "^p:(.+)$")
	if provider then
		providers.action(state, "provider-open:" .. provider)
		return
	end
	local a = string.match(item, "^a:(%d+)$")
	if a then
		local agent = (state.agents or {})[tonumber(a) or 0]
		if agent then
			open_picker(state, agent.name)
		end
		return
	end
	local q = string.match(item, "^q:(%d+)$")
	if q then
		refresh_quota(state, tonumber(q) or 0)
		return
	end
	local g = string.match(item, "^g:(%d+)$")
	if g then
		local group = (state.groups or {})[tonumber(g) or 0]
		if group then
			load_group(state, group.ref)
		end
		return
	end
	local m = string.match(item, "^m:(%d+)$")
	if m then
		ask_pick(state, tonumber(m) or 0)
	end
end

handle_action = function(state: State, act: string, item: string?, _value: any)
	if providers.action(state, act) then
		return
	end
	-- Before the draft guard: this action only opens a confirmation, and a
	-- blocked draft should explain itself rather than do nothing.
	if act == "update-restart-now" then
		local pending = state.update_restart
		if not pending or pending.stage ~= "draining" or pending.restarting then return end
		if state.provider_form or state.provider_key_form or state.provider_adding then
			toast(state, "info", "先保存或关闭供应商编辑")
			return
		end
		local active = state.live_active or 0
		state.confirm = {
			kind = "update-restart",
			title = "立即重启 Magpie 服务？",
			detail = (if active > 0 then tostring(active) .. " 个在途请求会被中断；" else "") .. "重启后运行 " .. pending.version .. "，不会重复安装。",
		}
		render(state)
		return
	end
	if state.busy and state.provider_form then
		return
	end
	if act == "update-check" then
		check_updates(state, true)
		return
	end
	if act == "update-install" then
		install_update(state)
		return
	end
	if act == "update-reconnect" or (act == "refresh" and state.update_restart) then
		local pending = state.update_restart
		if pending and pending.failed then
			if providers.request_leave(state, "update-reconnect") then return end
			pending.failed = false
			pending.deadline = os.time() + UPDATE_RESTART_SECONDS
			state.busy = if pending.stage == "draining" then "等待 Magpie 服务重启…" else "正在重新连接 Magpie…"
			clear_problem(state)
			render(state)
			reconnect_update(state)
		end
		return
	end
	if act == "refresh" and state.update_restart then
		local pending = state.update_restart
		if pending.stage == "draining" and not pending.failed then
			toast(state, "info", "正在等待在途请求结束", "可点击“立即重启”立即切换版本")
			return
		end
	end
	if act == "refresh" then
		refresh_all(state)
		return
	end
	if act == "device-open" then
		open_device_layer(state)
		return
	end
	if act == "device-close" then
		state.device_layer = nil
		render(state)
		return
	end
	if act == "device-add" then
		begin_device_form(state, nil)
		return
	end
	local device_field = string.match(act, "^device%-field:(%a+)$")
	if device_field and state.device_layer and state.device_layer.draft then
		focus_device_field(state, device_field)
		render(state)
		return
	end
	if act == "device-save" then
		save_device_form(state)
		return
	end
	if act == "device-cancel" then
		if state.device_layer then
			state.device_layer.draft = nil
			state.device_layer.error = nil
			render(state)
		end
		return
	end
	local use_device_act = string.match(act, "^device%-use:(.+)$")
	if use_device_act then
		use_device(state, use_device_act)
		return
	end
	local edit_device_act = string.match(act, "^device%-edit:(.+)$")
	if edit_device_act then
		begin_device_form(state, edit_device_act)
		return
	end
	local remove_device_act = string.match(act, "^device%-remove:(.+)$")
	if remove_device_act then
		remove_device(state, remove_device_act)
		return
	end
	if act == "picker-close" then
		close_picker(state)
		return
	end
	if act == "pick-default" then
		pick_default(state)
		return
	end
	if act == "pick-disconnect" then
		pick_disconnect(state)
		return
	end
	if act == "confirm-yes" then
		confirm_yes(state)
		return
	end
	if act == "confirm-no" then
		confirm_no(state)
		return
	end
	if act == "route-live" then
		state.route_mode = "live"
		state.group_ref = nil
		state.group_detail = nil
		state.selected = nil
		render(state)
		return
	end
	if act == "route-groups" then
		state.route_mode = "groups"
		state.selected = nil
		normalize_selection(state)
		render(state)
		return
	end
	if act == "back-groups" then
		back_groups(state)
		return
	end
	if act == "group-refresh" then
		if state.group_ref then
			load_group(state, state.group_ref)
		else
			refresh_all(state)
		end
		return
	end
	local tab = string.match(act, "^tab:(%w+)$")
	if tab then
		set_tab(state, tab)
		return
	end
	local agent = string.match(act, "^open%-picker:(.+)$")
	if agent then
		open_picker(state, agent)
		return
	end
	local pick_model_act = string.match(act, "^pick%-model:(%d+):(%d+)$")
	if pick_model_act then
		local section, option = string.match(act, "^pick%-model:(%d+):(%d+)$")
		pick_model(state, tonumber(section) or 0, tonumber(option) or 0)
		return
	end
	local picker_filter = string.match(act, "^picker%-filter:(.+)$")
	if picker_filter and state.picker then
		state.picker.filter = picker_filter
		render(state)
		return
	end
	local toggle_agent_act = string.match(act, "^toggle%-agent:(.+)$")
	if toggle_agent_act then
		toggle_agent(state, toggle_agent_act, state.open_agent ~= toggle_agent_act)
		return
	end
	local quota = string.match(act, "^quota%-refresh:(%d+)$")
	if quota then
		refresh_quota(state, tonumber(quota) or 0)
		return
	end
	local group = string.match(act, "^open%-group:(%d+)$")
	if group then
		local g = (state.groups or {})[tonumber(group) or 0]
		if g then
			load_group(state, g.ref)
		end
		return
	end
	local pick = string.match(act, "^pick%-member:(%d+)$")
	if pick then
		ask_pick(state, tonumber(pick) or 0)
		return
	end
	local select_quota = string.match(act, "^select%-quota:(%d+)$")
	if select_quota then
		state.selected = "q:" .. select_quota
		render(state)
		return
	end
	if act == "select" and item then
		state.selected = item
		render(state)
	end
end

local function key(state: State, key: Key, cx: BlockCx): boolean?
	if providers.key(state, key) then
		return true
	end
	if state.device_layer then
		if key.name == "escape" then
			if state.device_layer.draft then
				state.device_layer.draft = nil
				state.device_layer.error = nil
			else
				state.device_layer = nil
			end
			render(state)
			return true
		end
		if state.device_layer.draft then
			if key.name == "enter" then
				save_device_form(state)
				return true
			end
			device_edit_key(state, key)
			return true
		end
		return false
	end
	if state.picker then
		if key.name == "escape" then
			close_picker(state)
			return true
		end
		if key.name == "tab" then
			return true
		end
		picker_edit_key(state, key)
		return true
	end
	if state.confirm then
		if key.name == "enter" then
			confirm_yes(state)
		elseif key.name == "escape" then
			confirm_no(state)
		end
		return true
	end
	if key.ctrl or key.alt or key.meta then
		return false
	end
	local name = key.text or key.name
	local k = string.lower(name)
	if k == "escape" then
		if state.tab == "providers" and state.provider_id then
			providers.action(state, "provider-cancel")
			return true
		end
		if state.group_ref then
			back_groups(state)
			return true
		end
		return false
	end
	if k == "1" or k == "2" or k == "3" or k == "4" then
		set_tab(state, if k == "1" then "agents" elseif k == "2" then "quota" elseif k == "3" then "routes" else "providers")
		return true
	end
	if k == "r" then
		refresh_all(state)
		return true
	end
	if k == "d" then
		open_device_layer(state)
		return true
	end
	if k == "a" and state.tab == "providers" then
		providers.action(state, "provider-add")
		return true
	end
	if k == "m" and state.tab == "agents" then
		local name = state.open_agent
		if not name and #(state.agents or {}) > 0 then
			name = state.agents[1].name
		end
		if name then
			open_picker(state, name)
			return true
		end
	end
	if state.tab == "routes" and (k == "l" or k == "g") then
		if k == "l" then
			state.route_mode = "live"
			state.group_ref = nil
			state.group_detail = nil
			state.selected = nil
		else
			state.route_mode = "groups"
			state.group_ref = nil
			state.group_detail = nil
			state.selected = nil
			normalize_selection(state)
		end
		render(state)
		return true
	end
	if key.name == "up" or k == "k" then
		return move_selection(state, -1, cx)
	end
	if key.name == "down" or k == "j" then
		return move_selection(state, 1, cx)
	end
	if key.name == "home" then
		local ids = selected_ids(state)
		if #ids > 0 then
			state.selected = ids[1]
			render(state)
			return true
		end
		return false
	end
	if key.name == "end" then
		local ids = selected_ids(state)
		if #ids > 0 then
			state.selected = ids[#ids]
			render(state)
			return true
		end
		return false
	end
	if key.name == "enter" then
		activate_item(state, state.selected)
		return true
	end
	return false
end

local function on_event(state: State, ev: UiEvent, _cx: BlockCx)
	if providers.event(state, ev) then
		return
	end
	if ev.ev == "edit" then
		if state.device_layer then
			apply_device_edit(state, ev)
		else
			apply_picker_edit(state, ev)
		end
		return
	end
	if ev.ev == "change" then
		if type(ev.id) == "string" and string.match(ev.id, "%.effort$") then
			if type(ev.value) == "string" then
				set_effort(state, ev.value)
			end
			return
		end
		local connect_name = type(ev.id) == "string" and string.match(ev.id, "%.connect:(.+)$") or nil
		if connect_name and ev.value == false then
			disconnect_agent(state, connect_name)
			return
		end
	end
	if ev.ev == "toggle" and type(ev.collapsed) == "boolean" then
		local key_name = if type(ev.key) == "string" then ev.key else nil
		local name = key_name and string.match(key_name, "^agent:(.+)$") or nil
		if not name and type(ev.id) == "string" then
			name = string.match(ev.id, "agent:([^%.]+)")
		end
		if name then
			toggle_agent(state, name, ev.collapsed ~= true)
			return
		end
	end
	if ev.ev == "select" and type(ev.item) == "string" then
		state.selected = ev.item
		render(state)
		return
	end
	if ev.ev == "activate" and type(ev.item) == "string" then
		activate_item(state, ev.item)
		return
	end
	if ev.ev == "action" and type(ev.act) == "string" then
		handle_action(state, ev.act, if type(ev.item) == "string" then ev.item else nil, ev.value)
	end
end

local function init(cx: BlockCx, _args: { string }, saved: any): State
	local previous = running[cx.pane]
	if previous then
		retire(previous)
	end
	local state: State = {
		cx = cx,
		tab = "agents",
		route_mode = "live",
		selected = nil,
		open_agent = nil,
		models = {},
		models_loading = {},
		model_epoch = 0,
		picker = nil,
		agents = {},
		quotas = {},
		devices = {},
		device_id = "local",
		device = nil,
		device_layer = nil,
		epoch = 0,
		groups = {},
		status = nil,
		update_info = nil,
		update_checking = false,
		update_checked_at = nil,
		update_check_error = nil,
		updating = false,
		update_restart = nil,
		live_routes = {},
		live_active = 0,
		live_cursor = nil,
		live_recent = {},
		recent_usage = {},
		live_calls = nil,
		live_retried = nil,
		live_error = nil,
		live_blob = nil,
		live_sig = nil,
		live_at = nil,
		live_busy = false,
		live_timer = nil,
		usage_busy = false,
		usage_timer = nil,
		group_ref = nil,
		group_detail = nil,
		group_loading = false,
		confirm = nil,
		problem = nil,
		busy = nil,
		refreshing = false,
		generation = 0,
	}
	providers.reset(state)
	if type(saved) == "table" then
		if saved.tab == "agents" or saved.tab == "quota" or saved.tab == "routes" or saved.tab == "providers" then
			state.tab = saved.tab
		end
		if saved.route_mode == "live" or saved.route_mode == "groups" then
			state.route_mode = saved.route_mode
		end
		if type(saved.selected) == "string" then
			state.selected = saved.selected
		end
	end
	load_devices(state)
	running[cx.pane] = state
	local pending = if type(saved) == "table" then saved.update_restart else nil
	if type(pending) == "table" and pending.device_id == state.device_id and type(pending.version) == "string" and type(pending.since) == "number" and type(pending.deadline) == "number" then
		state.update_restart = { version = pending.version, phase = pending.phase, stage = "draining", since = pending.since, last_check = pending.since, restart_at = pending.restart_at or (pending.since + UPDATE_DRAIN_SECONDS), deadline = pending.deadline }
		state.update_info = { available = false, current = pending.version, latest = pending.version }
		state.update_checked_at = os.time()
		state.busy = "等待 Magpie 服务重启…"
	end
	tern.timer(0, function()
		if alive(state) then
			if state.update_restart then reconnect_update(state) else refresh_all(state) end
		end
	end)
	poll(state)
	start_live(state)
	return state
end

tern.block.define("panel", {
	font = "sans",
	features = { "edit" },
	init = init,
	title = function(state: State): string?
		if state.tab == "providers" then
			return "Magpie · 供应商"
		end
		if state.tab == "routes" and state.group_ref and state.group_detail then
			return "Magpie · " .. state.group_detail.name
		end
		if state.tab == "quota" then
			return "Magpie · 额度"
		elseif state.tab == "routes" then
			if state.route_mode == "live" and (state.live_active or 0) > 0 then
				return "Magpie · " .. tostring(state.live_active) .. " live"
			end
			return "Magpie · 路由"
		end
		return "Magpie · Agent"
	end,
	view = function(state: State, _cx: BlockCx): BlockView
		return view.build(state)
	end,
	key = key,
	event = on_event,
	save = function(state: State): any
		local pending = state.update_restart
		return {
			tab = state.tab,
			route_mode = state.route_mode,
			selected = state.selected,
			update_restart = if pending then { device_id = state.device_id, version = pending.version, phase = pending.phase, since = pending.since, restart_at = pending.restart_at, deadline = pending.deadline } else nil,
		}
	end,
})

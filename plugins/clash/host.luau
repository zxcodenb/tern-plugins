--!strict
-- The Clash panel: a live view of a configured local or remote mihomo.
--
-- All remote work is asynchronous. Callbacks check both the block's run
-- identity and the state generation before touching the view, so a closed
-- block, a reload, or a stale request cannot resurrect old data.

local clash = require("./lib/clash")
local view = require("./lib/view")
local util = require("./lib/util")

local DEFAULT_DELAY_URL = "https://www.gstatic.com/generate_204"
local DEFAULT_DELAY_TIMEOUT = 5000
local POLL_MS = 5000
local PROXIES_STALE_MS = 30000

type Group = {
	name: string,
	kind: string,
	now: string?,
	resolved: string?,
	now_type: string?,
	resolved_type: string?,
	count: number,
	delay: number?,
}

type NodeInfo = {
	name: string,
	type: string,
	udp: boolean,
	current: boolean,
	fake: boolean,
	group_now: string?,
	delay: number?,
}

type Sub = {
	id: number,
	host: string,
}

type Confirm = {
	kind: string,
	id: number,
	host: string,
}

type ServiceState = {
	active: boolean,
	tun: boolean,
}

type Traffic = {
	up_total: number?,
	down_total: number?,
	up_rate: number?,
	down_rate: number?,
	at: number?,
}

type Settings = {
	ssh_target: string?,
	last_target: string?,
	delay_url: string,
	delay_timeout: number,
}

type State = {
	cx: BlockCx,
	target: string?,
	user_target: string?,
	version: string?,
	config: any?,
	service: ServiceState?,
	groups: { Group },
	proxies: any?,
	proxies_at: number?,
	nodes: { NodeInfo },
	subs: { Sub }?,
	sub_use: number?,
	subs_revision: number,
	sub_usage: string?,
	sub_expire: string?,
	traffic: Traffic?,
	connections: number?,
	delays: { [string]: number? },
	tab: string,
	route_mode: string,
	group: string?,
	selected: string?,
	busy: string?,
	confirm: Confirm?,
	add_open: boolean,
	add_url: string,
	add_cursor: number,
	problem: any?,
	fetched_at: number?,
	timer: TimerHandle?,
	loading: boolean,
	live_busy: boolean,
	delay_url: string,
	delay_timeout: number,
	generation: number,
}

local running: { [number]: State } = {}

local function retire(state: State)
	if running[state.cx.pane] == state then
		running[state.cx.pane] = nil
	end
	if state.timer then
		state.timer:cancel()
		state.timer = nil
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

local function reveal_selected(state: State, cx: BlockCx?)
	if state.tab ~= "routes" or state.route_mode ~= "nodes" or not state.selected then
		return
	end
	local target = if cx then cx else state.cx
	target:frame({ { "reveal", "main.content.routeview.nodes." .. state.selected, "nearest" } })
end

local function set_problem(state: State, kind: string, text: string, detail: string?)
	state.problem = {
		kind = kind,
		text = util.sanitize(text),
		detail = if detail and detail ~= "" then util.sanitize(detail) else nil,
	}
end

local function clear_problem(state: State)
	state.problem = nil
end

local function kv_string(key: string): string?
	local ok, value = pcall(tern.kv.get, key)
	if ok and type(value) == "string" then
		return value
	end
	return nil
end

local function kv_number(key: string): number?
	local ok, value = pcall(tern.kv.get, key)
	if ok and type(value) == "number" then
		return value
	end
	return nil
end

local function read_settings(): Settings
	local delay_url = kv_string("delay_url") or DEFAULT_DELAY_URL
	if not string.match(delay_url, "^https?://") then
		delay_url = DEFAULT_DELAY_URL
	end
	local timeout = kv_number("delay_timeout") or DEFAULT_DELAY_TIMEOUT
	timeout = util.clamp(math.floor(timeout), 2000, 15000)
	return {
		ssh_target = kv_string("ssh_target"),
		last_target = kv_string("last_target"),
		delay_url = delay_url,
		delay_timeout = timeout,
	}
end

local function latest_delay(proxy: any): number?
	if type(proxy) ~= "table" then
		return nil
	end
	local history = proxy.history
	if type(history) ~= "table" or #history == 0 then
		return nil
	end
	local last = history[#history]
	if type(last) ~= "table" then
		return nil
	end
	local delay = tonumber(last.delay)
	if delay and delay > 0 then
		return delay
	end
	return nil
end

local function proxy_type(proxy: any): string
	if type(proxy) == "table" and type(proxy.type) == "string" then
		return proxy.type
	end
	return "?"
end

--- Follow a group's `now` chain to the actual exit node. Returns the final
--- name and its proxy object; a node returns itself.
local function resolve_route(proxies: any, name: string?): (string?, any?)
	if not name or type(proxies) ~= "table" then
		return nil, nil
	end
	local current = name
	local proxy = proxies[current]
	local seen: { [string]: boolean } = {}
	for _ = 1, 8 do
		if seen[current] then
			break
		end
		seen[current] = true
		if type(proxy) ~= "table" or type(proxy.now) ~= "string" or proxy.now == "" then
			break
		end
		current = proxy.now
		proxy = proxies[current]
	end
	return current, proxy
end

local function group_compare(a: Group, b: Group): boolean
	if a.name == "节点选择" then
		return b.name ~= "节点选择"
	end
	if b.name == "节点选择" then
		return false
	end
	if a.name == "GLOBAL" then
		return false
	end
	if b.name == "GLOBAL" then
		return true
	end
	return a.name < b.name
end

local function find_group(state: State, name: string): Group?
	for _, group in state.groups do
		if group.name == name then
			return group
		end
	end
	return nil
end

local function selected_ids(state: State): { string }
	local ids: { string } = {}
	if state.tab == "routes" then
		if state.route_mode == "nodes" then
			for _, node in state.nodes do
				if not node.fake then
					table.insert(ids, "n:" .. node.name)
				end
			end
		else
			for _, group in state.groups do
				table.insert(ids, "g:" .. group.name)
			end
		end
	elseif state.tab == "subs" then
		for _, sub in state.subs or {} do
			table.insert(ids, "s:" .. tostring(sub.id))
		end
	end
	return ids
end

local function contains(list: { string }, value: string?): boolean
	if not value then
		return false
	end
	for _, item in list do
		if item == value then
			return true
		end
	end
	return false
end

local function first_id(state: State): string?
	local ids = selected_ids(state)
	if #ids > 0 then
		return ids[1]
	end
	return nil
end

local function current_node_id(state: State): string?
	if state.route_mode ~= "nodes" then
		return nil
	end
	for _, node in state.nodes do
		if node.current and not node.fake then
			return "n:" .. node.name
		end
	end
	return nil
end

local function current_sub_id(state: State): string?
	if state.sub_use == nil then
		return nil
	end
	for _, sub in state.subs or {} do
		if sub.id == state.sub_use then
			return "s:" .. tostring(sub.id)
		end
	end
	return nil
end

local function normalize_selection(state: State)
	local ids = selected_ids(state)
	if #ids == 0 then
		state.selected = nil
		return
	end
	if contains(ids, state.selected) then
		return
	end
	local preferred: string? = nil
	if state.tab == "routes" then
		if state.route_mode == "nodes" then
			preferred = current_node_id(state)
		elseif state.group then
			preferred = "g:" .. state.group
		end
	elseif state.tab == "subs" then
		preferred = current_sub_id(state)
	end
	if preferred and contains(ids, preferred) then
		state.selected = preferred
	else
		state.selected = ids[1]
	end
end

local function build_nodes(state: State)
	state.nodes = {}
	if not state.proxies or not state.group then
		return
	end
	local group = state.proxies[state.group]
	if type(group) ~= "table" or type(group.all) ~= "table" then
		return
	end
	local nodes: { NodeInfo } = {}
	for _, name in group.all do
		if type(name) == "string" then
			local proxy = state.proxies[name]
			local final, final_proxy = resolve_route(state.proxies, name)
			local group_now = if final and final ~= name then final else nil
			local udp = (type(proxy) == "table" and proxy.udp == true)
				or (type(final_proxy) == "table" and final_proxy.udp == true)
			table.insert(nodes, {
				name = name,
				type = proxy_type(proxy),
				udp = udp,
				current = group.now == name,
				fake = util.is_fake_node(name),
				group_now = group_now,
				delay = state.delays[final or name] or latest_delay(final_proxy) or latest_delay(proxy),
			})
		end
	end
	state.nodes = nodes
end

local function apply_proxies(state: State, data: any): boolean
	if type(data) ~= "table" or type(data.proxies) ~= "table" then
		return false
	end
	state.proxies = data.proxies
	state.proxies_at = os.time()

	local groups: { Group } = {}
	for name, proxy in state.proxies do
		if type(name) == "string" and type(proxy) == "table" and proxy.type == "Selector" then
			local all = proxy.all
			if type(all) == "table" and #all > 0 then
				local now = if type(proxy.now) == "string" then proxy.now else nil
				local final, final_proxy = resolve_route(state.proxies, now)
				local now_proxy = if now then state.proxies[now] else nil
				table.insert(groups, {
					name = name,
					kind = proxy_type(proxy),
					now = now,
					resolved = final,
					now_type = if now then proxy_type(now_proxy) else nil,
					resolved_type = if final then proxy_type(final_proxy) else nil,
					count = #all,
					delay = if final then (state.delays[final] or latest_delay(final_proxy)) else nil,
				})
			end
		end
	end
	table.sort(groups, group_compare)
	state.groups = groups

	local exists = false
	for _, group in groups do
		if group.name == state.group then
			exists = true
			break
		end
	end
	if not exists then
		state.group = if find_group(state, "节点选择") then "节点选择" elseif groups[1] then groups[1].name else nil
	end

	state.sub_usage = nil
	state.sub_expire = nil
	for name in state.proxies do
		if type(name) == "string" and util.is_fake_node(name) then
			local value = util.fake_value(name)
			if string.find(name, "^剩余流量") then
				state.sub_usage = value
			elseif string.find(name, "^套餐到期") then
				state.sub_expire = value
			end
		end
	end

	build_nodes(state)
	normalize_selection(state)
	return true
end

local function apply_configs(state: State, data: any): boolean
	if type(data) ~= "table" then
		return false
	end
	local tun = type(data.tun) == "table" and data.tun.enable == true
	state.config = {
		mode = if type(data.mode) == "string" then data.mode else "?",
		tun = tun,
		mixed_port = tonumber(data["mixed-port"]),
	}
	if state.service then
		state.service.tun = tun
	end
	return true
end

local function apply_state(state: State, data: any): boolean
	if type(data) ~= "table" then
		return false
	end
	state.service = {
		active = data.active == true,
		tun = data.tun == true,
	}
	if state.service.active == false then
		state.connections = nil
		state.traffic = nil
	end
	return true
end

local function apply_connections(state: State, data: any): boolean
	if type(data) ~= "table" then
		return false
	end
	local up = tonumber(data.uploadTotal) or 0
	local down = tonumber(data.downloadTotal) or 0
	local now = tern.now()
	local previous = state.traffic
	local up_rate: number? = nil
	local down_rate: number? = nil
	if previous and previous.at and previous.up_total and previous.down_total then
		local seconds = (now - previous.at) / 1000
		if seconds > 0 then
			local up_delta = up - previous.up_total
			local down_delta = down - previous.down_total
			if up_delta >= 0 then
				up_rate = up_delta / seconds
			end
			if down_delta >= 0 then
				down_rate = down_delta / seconds
			end
		end
	end
	state.traffic = {
		up_total = up,
		down_total = down,
		up_rate = up_rate,
		down_rate = down_rate,
		at = now,
	}
	state.connections = type(data.connections) == "table" and #data.connections or nil
	return true
end

local function apply_profiles(state: State, data: any): boolean
	if type(data) ~= "table" or type(data.profiles) ~= "table" then
		return false
	end
	state.sub_use = tonumber(data.use)
	state.subs = data.profiles
	normalize_selection(state)
	return true
end

local bootstrap: (State) -> ()
local refresh_all: (State) -> ()

refresh_all = function(state: State)
	if not alive(state) or state.loading then
		return
	end
	if not state.target then
		bootstrap(state)
		return
	end
	if state.busy then
		return
	end
	state.loading = true
	state.busy = "刷新…"
	render(state)

	local target = state.target
	local generation = state.generation
	local pending = 6
	local failed: string? = nil

	local function fail(message: string)
		failed = failed or message
	end

	local function finish()
		pending -= 1
		if pending > 0 then
			return
		end
		if not alive(state) or state.generation ~= generation then
			return
		end
		state.loading = false
		state.busy = nil
		if failed then
			set_problem(state, "fetch", "刷新失败", failed)
		else
			clear_problem(state)
			state.fetched_at = os.time()
		end
		normalize_selection(state)
		render(state)
	end

	local function guard(cb: (any, string?) -> ())
		return function(data: any, err: string?)
			if not alive(state) or state.generation ~= generation then
				return
			end
			if err then
				fail(err)
			else
				cb(data, nil)
			end
			finish()
		end
	end

	clash.get_version(target, guard(function(data: any)
		state.version = if type(data) == "table" and type(data.version) == "string" then data.version else nil
	end))
	clash.get_state(target, guard(function(data: any)
		if not apply_state(state, data) then
			fail("代理状态格式不对")
		end
	end))
	clash.get_configs(target, guard(function(data: any)
		if not apply_configs(state, data) then
			fail("configs 格式不对")
		end
	end))
	clash.get_proxies(target, guard(function(data: any)
		if not apply_proxies(state, data) then
			fail("proxies 格式不对")
		end
	end))
	clash.get_connections(target, guard(function(data: any)
		if not apply_connections(state, data) then
			fail("connections 格式不对")
		end
	end))
	clash.get_profiles(target, guard(function(data: any)
		if not apply_profiles(state, data) then
			fail("订阅格式不对")
		end
	end))
end

local refresh_state_only: (State) -> ()

refresh_state_only = function(state: State)
	if not alive(state) or state.live_busy or not state.target then
		return
	end
	state.live_busy = true
	local target = state.target
	local generation = state.generation
	clash.get_state(target, function(data: any, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		state.live_busy = false
		if err then
			set_problem(state, "live", "读取代理状态失败", err)
		elseif not apply_state(state, data) then
			set_problem(state, "live", "代理状态格式不对")
		else
			clear_problem(state)
		end
		render(state)
	end)
end

local live_refresh: (State) -> ()

live_refresh = function(state: State)
	if not alive(state) or state.live_busy or state.loading or state.busy or not state.target then
		return
	end
	if state.service and state.service.active == false then
		refresh_state_only(state)
		return
	end
	state.live_busy = true
	local target = state.target
	local generation = state.generation
	local pending = 3
	local failed: string? = nil

	local function finish()
		pending -= 1
		if pending > 0 then
			return
		end
		if not alive(state) or state.generation ~= generation then
			return
		end
		state.live_busy = false
		if failed then
			set_problem(state, "live", "状态刷新失败", failed)
		else
			clear_problem(state)
		end
		render(state)
	end

	clash.get_state(target, function(data: any, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if err then
			failed = failed or err
		elseif not apply_state(state, data) then
			failed = failed or "代理状态格式不对"
		end
		finish()
	end)
	clash.get_configs(target, function(data: any, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if err then
			failed = failed or err
		elseif not apply_configs(state, data) then
			failed = failed or "configs 格式不对"
		end
		finish()
	end)
	clash.get_connections(target, function(data: any, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if err then
			failed = failed or err
		elseif not apply_connections(state, data) then
			failed = failed or "connections 格式不对"
		end
		finish()
	end)
end

bootstrap = function(state: State)
	if not alive(state) then
		return
	end
	state.generation += 1
	local generation = state.generation
	state.loading = false
	state.live_busy = false
	state.target = nil
	state.confirm = nil
	state.busy = "连接 mihomo…"
	state.problem = nil
	render(state)

	local settings = read_settings()
	state.user_target = settings.ssh_target
	state.delay_url = settings.delay_url
	state.delay_timeout = settings.delay_timeout

	clash.select_target(settings.ssh_target, settings.last_target, function(target: string?, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if not target then
			state.busy = nil
			set_problem(state, "ssh", "连接 mihomo 失败", err)
			render(state)
			return
		end
		state.target = target
		state.busy = nil
		pcall(tern.kv.set, "last_target", target)
		refresh_all(state)
		render(state)
	end)
end

local function poll(state: State)
	if not alive(state) or state.timer then
		return
	end
	state.timer = tern.timer(POLL_MS, function()
		if not alive(state) then
			return
		end
		state.timer = nil
		local settings = read_settings()
		if settings.ssh_target ~= state.user_target then
			state.user_target = settings.ssh_target
			state.delay_url = settings.delay_url
			state.delay_timeout = settings.delay_timeout
			bootstrap(state)
		else
			state.delay_url = settings.delay_url
			state.delay_timeout = settings.delay_timeout
			local revision = kv_number("subs_revision") or 0
			if revision ~= state.subs_revision then
				if not state.busy and not state.loading then
					state.subs_revision = revision
					refresh_all(state)
				end
			else
				live_refresh(state)
			end
		end
		poll(state)
	end)
end

local function enter_group(state: State, name: string)
	state.tab = "routes"
	state.route_mode = "nodes"
	state.group = name
	build_nodes(state)
	state.selected = nil
	normalize_selection(state)
	local target = state.selected
	tern.timer(50, function()
		if alive(state) and state.route_mode == "nodes" and state.selected == target then
			reveal_selected(state, state.cx)
		end
	end)
	if not state.proxies_at or os.time() - state.proxies_at > PROXIES_STALE_MS then
		refresh_all(state)
	end
	render(state)
end

local function back_groups(state: State)
	state.route_mode = "groups"
	state.selected = nil
	normalize_selection(state)
	render(state)
end

local function select_node(state: State, name: string)
	if state.busy or not state.target or not state.group then
		return
	end
	local proxy = state.proxies and state.proxies[name]
	if type(proxy) ~= "table" or util.is_fake_node(name) then
		return
	end
	state.busy = "切换节点…"
	render(state)
	local target = state.target
	local group = state.group
	local generation = state.generation
	clash.select_node(target, group, name, function(ok: boolean?, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		state.busy = nil
		if not ok then
			set_problem(state, "switch", "切换节点失败", err)
			state.cx:toast("error", "切换节点失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		local current = state.proxies and state.proxies[group]
		if type(current) == "table" then
			current.now = name
		end
		for _, item in state.groups do
			if item.name == group then
				local final, final_proxy = resolve_route(state.proxies, name)
				item.now = name
				item.resolved = final
				item.now_type = proxy_type(proxy)
				item.resolved_type = if final then proxy_type(final_proxy) else nil
				item.delay = state.delays[final or name] or latest_delay(final_proxy) or latest_delay(proxy)
				break
			end
		end
		build_nodes(state)
		state.selected = "n:" .. name
		clear_problem(state)
		state.cx:toast("success", "已切换路线", group .. " → " .. name)
		render(state)
	end)
end

local function test_group(state: State)
	if state.busy or not state.target then
		return
	end
	local group = state.group
	if state.route_mode == "groups" and state.selected and string.sub(state.selected, 1, 2) == "g:" then
		group = string.sub(state.selected, 3)
	end
	if not group then
		return
	end
	state.busy = "测速 " .. group .. "…"
	render(state)
	local target = state.target
	local timeout = state.delay_timeout
	local generation = state.generation
	clash.test_group(target, group, state.delay_url, timeout, function(data: any, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		state.busy = nil
		if not data then
			set_problem(state, "delay", "测速失败", err)
			state.cx:toast("error", "测速失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		local ready = 0
		local timed_out = 0
		for name, value in data do
			local delay = tonumber(value)
			if type(name) == "string" and delay then
				state.delays[name] = delay
				if delay > 0 and delay < timeout then
					ready += 1
				else
					timed_out += 1
				end
			end
		end
		for _, item in state.groups do
			local route = item.resolved or item.now
			if route then
				item.delay = state.delays[route] or item.delay
			end
		end
		build_nodes(state)
		normalize_selection(state)
		clear_problem(state)
		state.cx:toast("info", "测速完成", tostring(ready) .. " 可用 · " .. tostring(timed_out) .. " 超时")
		render(state)
	end)
end

local function toggle_proxy(state: State)
	if state.busy or not state.target then
		return
	end
	local enabled = not (state.service and state.service.active == true)
	state.busy = if enabled then "开启代理…" else "关闭代理…"
	render(state)
	local generation = state.generation
	local target = state.target
	clash.set_proxy(target, enabled, function(ok: boolean?, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if not ok then
			state.busy = nil
			set_problem(state, "proxy", if enabled then "开启代理失败" else "关闭代理失败", err)
			state.cx:toast("error", if enabled then "开启代理失败" else "关闭代理失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		state.busy = nil
		local tun = if state.service then state.service.tun else (state.config and state.config.tun == true)
		state.service = { active = enabled, tun = tun }
		clear_problem(state)
		state.cx:toast("success", if enabled then "代理已开启" else "代理已关闭")
		if enabled then
			refresh_all(state)
		else
			refresh_state_only(state)
		end
		render(state)
	end)
end

local function toggle_tun(state: State)
	if state.busy or not state.target then
		return
	end
	if state.service and state.service.active == false then
		state.cx:toast("info", "请先开启代理")
		return
	end
	local current = if state.service
		then state.service.tun
		else (state.config and state.config.tun == true)
	local enabled = not current
	state.busy = if enabled then "开启 TUN…" else "关闭 TUN…"
	render(state)
	local generation = state.generation
	local target = state.target
	clash.set_tun(target, enabled, function(ok: boolean?, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if not ok then
			state.busy = nil
			set_problem(state, "tun", if enabled then "开启 TUN 失败" else "关闭 TUN 失败", err)
			state.cx:toast("error", if enabled then "开启 TUN 失败" else "关闭 TUN 失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		state.busy = nil
		state.service = { active = true, tun = enabled }
		clear_problem(state)
		state.cx:toast("success", if enabled then "TUN 已开启" else "TUN 已关闭")
		refresh_all(state)
		render(state)
	end)
end

local function switch_mode(state: State, mode: string)
	if state.busy or not state.target then
		return
	end
	if state.service and state.service.active == false then
		state.cx:toast("info", "请先开启代理")
		return
	end
	if not util.MODE_LABELS[mode] then
		return
	end
	local current = if state.config and state.config.mode then state.config.mode else nil
	if current == mode then
		return
	end
	state.busy = "切换模式…"
	render(state)
	local generation = state.generation
	local target = state.target
	clash.set_mode(target, mode, function(ok: boolean?, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if not ok then
			state.busy = nil
			set_problem(state, "mode", "切换模式失败", err)
			state.cx:toast("error", "切换模式失败", util.first_lines(err or "", 1))
			render(state)
			return
		end
		state.busy = nil
		if state.config then
			state.config.mode = mode
		else
			state.config = { mode = mode, tun = false, mixed_port = nil }
		end
		clear_problem(state)
		state.cx:toast("success", "模式已切换", util.mode_label(mode))
		refresh_all(state)
		render(state)
	end)
end

local function cycle_mode(state: State)
	local current = if state.config and state.config.mode then state.config.mode else "rule"
	local index = 1
	for i, mode in util.MODE_ORDER do
		if mode == current then
			index = i
			break
		end
	end
	local next_index = (index % #util.MODE_ORDER) + 1
	switch_mode(state, util.MODE_ORDER[next_index])
end

local function focus_add_input(state: State)
	tern.timer(50, function()
		if alive(state) and state.add_open then
			state.cx:frame({ { "focus", "layer.add-card.input" } })
		end
	end)
end

local function open_add(state: State)
	if state.busy then
		return
	end
	if not state.target then
		state.cx:toast("info", "尚未连接 Clash")
		return
	end
	state.confirm = nil
	state.add_open = true
	state.add_url = ""
	state.add_cursor = 0
	render(state)
	focus_add_input(state)
end

local function close_add(state: State)
	state.add_open = false
	state.add_url = ""
	state.add_cursor = 0
	render(state)
end

local function submit_add(state: State)
	if not state.add_open or state.busy or not state.target then
		return
	end
	local url = util.trim(state.add_url)
	if not (string.match(url, "^https?://") or string.match(url, "^file://")) then
		state.cx:toast("error", "订阅地址格式不对", "支持 http(s):// 与 file://")
		return
	end
	state.add_open = false
	state.busy = "添加订阅…"
	render(state)
	local generation = state.generation
	local target = state.target
	clash.add_profile(target, url, function(ok: boolean?, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		state.busy = nil
		if not ok then
			set_problem(state, "profile", "添加订阅失败", err)
			state.cx:toast("error", "添加订阅失败", util.first_lines(err or "", 1))
			state.add_open = true
			state.add_url = url
			state.add_cursor = #url
			render(state)
			focus_add_input(state)
			return
		end
		state.add_url = ""
		state.add_cursor = 0
		clear_problem(state)
		state.cx:toast("success", "订阅已添加", "列表正在刷新")
		refresh_all(state)
		render(state)
	end)
end

local function apply_add_edit(state: State, ev: UiEvent)
	if not state.add_open or ev.ev ~= "edit" or ev.id ~= "layer.add-card.input" then
		return
	end
	local current = state.add_url
	if type(ev.len) == "number" and ev.len ~= #current then
		return
	end
	local from = math.max(0, math.floor(tonumber(ev.from) or 0))
	local to = math.max(from, math.floor(tonumber(ev.to) or from))
	local inserted = if type(ev.text) == "string" then ev.text else ""
	state.add_url = string.sub(current, 1, from) .. inserted .. string.sub(current, to + 1)
	state.add_cursor = util.clamp(math.floor(tonumber(ev.cursor) or #state.add_url), 0, #state.add_url)
	render(state)
end

local function insert_add_text(state: State, text: string)
	local cursor = util.clamp(state.add_cursor, 0, #state.add_url)
	state.add_url = string.sub(state.add_url, 1, cursor) .. text .. string.sub(state.add_url, cursor + 1)
	state.add_cursor = cursor + #text
end

local function edit_add_key(state: State, key: Key): boolean
	if key.name == "backspace" then
		if state.add_cursor > 0 then
			local cursor = state.add_cursor
			state.add_url = string.sub(state.add_url, 1, cursor - 1) .. string.sub(state.add_url, cursor + 1)
			state.add_cursor = cursor - 1
		end
		return true
	end
	if key.name == "delete" then
		if state.add_cursor < #state.add_url then
			local cursor = state.add_cursor
			state.add_url = string.sub(state.add_url, 1, cursor) .. string.sub(state.add_url, cursor + 2)
		end
		return true
	end
	if key.name == "left" then
		state.add_cursor = math.max(0, state.add_cursor - 1)
		return true
	end
	if key.name == "right" then
		state.add_cursor = math.min(#state.add_url, state.add_cursor + 1)
		return true
	end
	if key.name == "home" then
		state.add_cursor = 0
		return true
	end
	if key.name == "end" then
		state.add_cursor = #state.add_url
		return true
	end
	if key.name == "paste" and key.text then
		insert_add_text(state, key.text)
		return true
	end
	if key.text and key.text ~= "" and not key.ctrl and not key.alt and not key.meta then
		insert_add_text(state, key.text)
		return true
	end
	return false
end

local function ask_switch_sub(state: State, id: number)
	if state.busy or id == state.sub_use then
		return
	end
	local sub: Sub? = nil
	for _, item in state.subs or {} do
		if item.id == id then
			sub = item
			break
		end
	end
	if not sub then
		return
	end
	state.confirm = { kind = "use", id = id, host = sub.host }
	render(state)
end

local function ask_update_sub(state: State, id: number)
	if state.busy then
		return
	end
	local sub: Sub? = nil
	for _, item in state.subs or {} do
		if item.id == id then
			sub = item
			break
		end
	end
	if not sub then
		return
	end
	state.confirm = { kind = "update", id = id, host = sub.host }
	render(state)
end

local function ask_delete_sub(state: State, id: number)
	if state.busy then
		return
	end
	if id == state.sub_use then
		state.cx:toast("error", "当前订阅不能删除", "请先切换到其他订阅")
		return
	end
	local sub: Sub? = nil
	for _, item in state.subs or {} do
		if item.id == id then
			sub = item
			break
		end
	end
	if not sub then
		return
	end
	state.confirm = { kind = "delete", id = id, host = sub.host }
	render(state)
end

local wait_ready: (State, number, number) -> ()

wait_ready = function(state: State, generation: number, left: number)
	if not alive(state) or state.generation ~= generation or not state.target then
		return
	end
	clash.get_version(state.target, function(data: any, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if data then
			state.busy = nil
			refresh_all(state)
			return
		end
		if left > 0 then
			tern.timer(500, function()
				if alive(state) and state.generation == generation then
					wait_ready(state, generation, left - 1)
				end
			end)
		else
			state.busy = nil
			set_problem(state, "restart", "mihomo 未在订阅操作后恢复", err)
			render(state)
		end
	end)
end

local function confirm_yes(state: State)
	local confirm = state.confirm
	if not confirm or state.busy or not state.target then
		return
	end
	state.confirm = nil
	local kind = confirm.kind
	state.busy = if kind == "use"
		then "切换订阅…"
		elseif kind == "update" then "更新订阅…" else "删除订阅…"
	render(state)
	local generation = state.generation
	local target = state.target
	local id = confirm.id
	local runner = if kind == "use"
		then clash.switch_profile
		elseif kind == "update" then clash.update_profile else clash.delete_profile
	runner(target, id, function(ok: boolean?, err: string?)
		if not alive(state) or state.generation ~= generation then
			return
		end
		if not ok then
			state.busy = nil
			local failed = if kind == "use"
				then "切换订阅失败"
				elseif kind == "update" then "更新订阅失败" else "删除订阅失败"
			set_problem(state, "profile", failed, err)
			state.cx:toast("error", failed, util.first_lines(err or "", 1))
			render(state)
			return
		end
		local done = if kind == "use"
			then "订阅已切换"
			elseif kind == "update" then "订阅已更新" else "订阅已删除"
		state.cx:toast("success", done, "#" .. tostring(id))
		if kind == "delete" then
			state.busy = nil
			refresh_all(state)
		else
			wait_ready(state, generation, 20)
		end
	end)
end

local function confirm_no(state: State)
	state.confirm = nil
	render(state)
end

local function move_selection(state: State, delta: number, cx: BlockCx?): boolean
	local ids = selected_ids(state)
	if #ids == 0 then
		return false
	end
	local index = 0
	for i, id in ids do
		if id == state.selected then
			index = i
			break
		end
	end
	index = util.clamp(index + delta, 1, #ids)
	state.selected = ids[index]
	reveal_selected(state, cx)
	return true
end

local function selected_name(prefix: string, value: string?): string?
	if value and string.sub(value, 1, #prefix) == prefix then
		return string.sub(value, #prefix + 1)
	end
	return nil
end

local function activate_item(state: State, item: string?)
	local group_name = selected_name("g:", item)
	if group_name then
		state.selected = item
		enter_group(state, group_name)
		return
	end
	local node_name = selected_name("n:", item)
	if node_name then
		state.selected = item
		select_node(state, node_name)
		return
	end
	local sub_id = selected_name("s:", item)
	if sub_id then
		local id = tonumber(sub_id)
		if id then
			state.selected = item
			ask_switch_sub(state, id)
		end
		return
	end
end

local function set_tab(state: State, tab: string)
	state.tab = tab
	if tab == "routes" then
		state.route_mode = "groups"
	end
	state.selected = nil
	normalize_selection(state)
	render(state)
end

local function handle_action(state: State, act: string, item: string?, value: any)
	if string.sub(act, 1, 4) == "tab:" then
		set_tab(state, string.sub(act, 5))
		return
	end
	if act == "refresh" then
		refresh_all(state)
	elseif act == "test" then
		test_group(state)
	elseif act == "back" then
		back_groups(state)
	elseif act == "toggle-proxy" then
		toggle_proxy(state)
	elseif act == "toggle-tun" then
		toggle_tun(state)
	elseif act == "cycle-mode" then
		cycle_mode(state)
	elseif string.sub(act, 1, 5) == "mode:" then
		switch_mode(state, string.sub(act, 6))
	elseif act == "add-sub" then
		open_add(state)
	elseif act == "add-confirm" then
		submit_add(state)
	elseif act == "add-cancel" then
		close_add(state)
	elseif act == "open-group" then
		local name = selected_name("g:", item)
		if name then
			state.selected = item
			enter_group(state, name)
		end
	elseif act == "use-node" then
		local name = if type(value) == "string" then value else selected_name("n:", item)
		if name then
			state.selected = "n:" .. name
			select_node(state, name)
		end
	elseif act == "use-sub" then
		local id = selected_name("s:", item)
		if id then
			local number = tonumber(id)
			if number then
				state.selected = item
				ask_switch_sub(state, number)
			end
		end
	elseif act == "update-sub" then
		local id = selected_name("s:", item)
		if id then
			local number = tonumber(id)
			if number then
				state.selected = item
				ask_update_sub(state, number)
			end
		end
	elseif act == "delete-sub" then
		local id = selected_name("s:", item)
		if id then
			local number = tonumber(id)
			if number then
				state.selected = item
				ask_delete_sub(state, number)
			end
		end
	elseif act == "confirm-yes" then
		confirm_yes(state)
	elseif act == "confirm-no" then
		confirm_no(state)
	end
end

local function selected_sub_id(state: State): number?
	local id = selected_name("s:", state.selected)
	if id then
		return tonumber(id)
	end
	return nil
end

local function key(state: State, key: Key, cx: BlockCx): boolean?
	if key.ctrl or key.alt or key.meta then
		return false
	end
	local name = key.text or key.name
	local k = string.lower(name)
	if state.add_open then
		if k == "escape" then
			close_add(state)
			return true
		end
		if key.name == "enter" then
			submit_add(state)
			return true
		end
		if key.name == "tab" then
			return true
		end
		edit_add_key(state, key)
		return true
	end
	if k == "escape" then
		if state.confirm then
			confirm_no(state)
			return true
		elseif state.tab == "routes" and state.route_mode == "nodes" then
			back_groups(state)
			return true
		end
		return false
	end
	if state.confirm then
		if key.name == "enter" then
			confirm_yes(state)
		end
		return true
	end
	if k == "1" or k == "2" or k == "3" then
		set_tab(state, if k == "1" then "routes" elseif k == "2" then "subs" else "status")
		return true
	end
	if k == "r" then
		refresh_all(state)
		return true
	end
	if k == "t" then
		test_group(state)
		return true
	end
	if k == "p" then
		toggle_proxy(state)
		return true
	end
	if k == "n" then
		toggle_tun(state)
		return true
	end
	if k == "m" then
		cycle_mode(state)
		return true
	end
	if k == "u" and state.tab == "subs" then
		local id = selected_sub_id(state)
		if id then
			ask_update_sub(state, id)
			return true
		end
		return false
	end
	if k == "a" and state.tab == "subs" then
		open_add(state)
		return true
	end
	if k == "d" and state.tab == "subs" then
		local id = selected_sub_id(state)
		if id then
			ask_delete_sub(state, id)
			return true
		end
		return false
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
			reveal_selected(state, cx)
			return true
		end
		return false
	end
	if key.name == "end" then
		local ids = selected_ids(state)
		if #ids > 0 then
			state.selected = ids[#ids]
			reveal_selected(state, cx)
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
	if ev.ev == "edit" then
		apply_add_edit(state, ev)
		return
	end
	if ev.ev == "select" and type(ev.item) == "string" then
		state.selected = ev.item
		return
	end
	if ev.ev == "activate" and type(ev.item) == "string" then
		activate_item(state, ev.item)
		return
	end
	if ev.ev == "action" and type(ev.act) == "string" then
		handle_action(
			state,
			ev.act,
			if type(ev.item) == "string" then ev.item else nil,
			ev.value
		)
	end
end

local function init(cx: BlockCx, _args: { string }, saved: any): State
	local previous = running[cx.pane]
	if previous then
		retire(previous)
	end
	local settings = read_settings()
	local state: State = {
		cx = cx,
		target = nil,
		user_target = settings.ssh_target,
		version = nil,
		config = nil,
		service = nil,
		groups = {},
		proxies = nil,
		proxies_at = nil,
		nodes = {},
		subs = nil,
		sub_use = nil,
		subs_revision = kv_number("subs_revision") or 0,
		sub_usage = nil,
		sub_expire = nil,
		traffic = nil,
		connections = nil,
		delays = {},
		tab = "routes",
		route_mode = "groups",
		group = nil,
		selected = nil,
		busy = "连接 mihomo…",
		confirm = nil,
		add_open = false,
		add_url = "",
		add_cursor = 0,
		problem = nil,
		fetched_at = nil,
		timer = nil,
		loading = false,
		live_busy = false,
		delay_url = settings.delay_url,
		delay_timeout = settings.delay_timeout,
		generation = 0,
	}
	if type(saved) == "table" then
		if saved.tab == "routes" or saved.tab == "subs" or saved.tab == "status" then
			state.tab = saved.tab
		end
		if saved.route_mode == "groups" or saved.route_mode == "nodes" then
			state.route_mode = saved.route_mode
		end
		if type(saved.group) == "string" then
			state.group = saved.group
		end
		if type(saved.selected) == "string" then
			state.selected = saved.selected
		end
	end
	running[cx.pane] = state
	tern.timer(0, function()
		if alive(state) then
			bootstrap(state)
		end
	end)
	poll(state)
	return state
end

tern.block.define("panel", {
	font = "sans",
	features = { "edit" },
	init = init,
	title = function(state: State): string?
		local group = if state.group then find_group(state, state.group) else nil
		if group then
			local final = group.resolved or group.now
			if final and final ~= group.name then
				return "Clash · " .. group.name .. " → " .. final
			end
			return "Clash · " .. group.name
		end
		return "Clash"
	end,
	view = function(state: State, _cx: BlockCx): BlockView
		return view.build(state)
	end,
	key = key,
	event = on_event,
	save = function(state: State): any
		return {
			tab = state.tab,
			route_mode = state.route_mode,
			group = state.group,
			selected = state.selected,
		}
	end,
})

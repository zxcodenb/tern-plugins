--!strict
-- Pure view builders for the Clash block. No network or mutation lives here.

local util = require("./util")

local ui = tern.ui
local M = {}

local TABS = {
	{ id = "routes", label = "路线", key = "1" },
	{ id = "subs", label = "订阅", key = "2" },
	{ id = "status", label = "状态", key = "3" },
}

local function row(children: { Node }): Node
	return ui.row(children)
end

local function text(spans: Spans): Node
	return ui.text(spans)
end

local function active_group(state: any): any?
	for _, group in state.groups do
		if group.name == state.group then
			return group
		end
	end
	return nil
end

local function route_line(state: any): Node
	local group = active_group(state)
	if not group then
		return row({ text({ ui.span("当前线路  ", "muted"), ui.span("—", "muted") }) })
	end
	local now = group.now
	local final = group.resolved or now
	local children: { Node } = {
		text({ ui.span("当前线路  ", "muted") }),
		ui.badge(group.name, "info"),
		ui.badge(group.kind, "muted"),
	}
	if now then
		table.insert(children, text({ ui.span(" → "), ui.span(now, if final == now then "strong" else "") }))
		if final and final ~= now then
			table.insert(children, text({ ui.span(" → "), ui.span(final, "strong") }))
		end
	else
		table.insert(children, text({ ui.span("  —", "muted") }))
	end
	local ptype = group.resolved_type or group.now_type
	if ptype then
		table.insert(children, ui.badge(ptype, "muted"))
	end
	if final then
		table.insert(
			children,
			ui.badge(util.fmt_delay(group.delay, state.delay_timeout), util.delay_tone(group.delay, state.delay_timeout))
		)
	end
	return row(children)
end

local function tab_button(state: any, tab: any): Node
	return ui.button(tab.label, {
		variant = if state.tab == tab.id then "primary" else "quiet",
		size = "sm",
		keys = { tab.key },
		actions = { click = "tab:" .. tab.id },
	})
end

local function tabs(state: any): Node
	local buttons: { Node } = {}
	for _, tab in TABS do
		table.insert(buttons, tab_button(state, tab))
	end
	return row(buttons)
end

local function context_button(label: string, act: string, icon: string?): Node
	return ui.button(label, {
		size = "sm",
		variant = "quiet",
		icon = icon,
		actions = { click = act },
	})
end

local function action_badge(label: string, tone: string, act: string): Node
	local node = ui.badge(label, tone)
	local p: { [string]: any } = node.p or {}
	p.actions = { click = act }
	node.p = p
	return node
end

local function header(state: any): Node
	local version = state.version or "mihomo"
	local tone = if state.problem and not state.version then "error" else "success"
	local mode = if state.config and state.config.mode then state.config.mode else "?"
	local service = state.service
	local active: boolean? = if service then service.active else nil
	local tun_on = if service then service.tun else (state.config and state.config.tun == true)
	local proxy_text = if active == true then "代理 开" elseif active == false then "代理 关" else "代理 ?"
	local proxy_tone = if active == true then "success" elseif active == false then "muted" else "muted"
	local tun_text: string
	local tun_tone: string
	if active == false then
		tun_text = "TUN 待机"
		tun_tone = "muted"
	elseif tun_on then
		tun_text = "TUN 开"
		tun_tone = "success"
	else
		tun_text = "TUN 关"
		tun_tone = "muted"
	end
	local rate = if state.traffic
		then "↑ " .. util.fmt_rate(state.traffic.up_rate) .. "  ↓ " .. util.fmt_rate(state.traffic.down_rate)
		else "↑ —  ↓ —"
	local tun_badge = if active == false
		then ui.badge(tun_text, tun_tone)
		else action_badge(tun_text, tun_tone, "toggle-tun")
	local mode_badge = if active == false
		then ui.badge("模式 " .. util.mode_label(mode), "info")
		else action_badge("模式 " .. util.mode_label(mode), "info", "cycle-mode")
	return row({
		ui.badge("● " .. version, tone),
		action_badge(proxy_text, proxy_tone, "toggle-proxy"),
		mode_badge,
		tun_badge,
		text({ ui.span(rate, "muted") }),
		if state.busy then text({ ui.span(state.busy, "accent") }) else text({ "" }),
	})
end

local function groups_view(state: any): Node
	local rows: { any } = {}
	for _, group in state.groups do
		local delay = util.fmt_delay(group.delay, state.delay_timeout)
		local current = group.now or "—"
		if group.now and group.resolved and group.resolved ~= group.now then
			current = current .. " → " .. group.resolved
		end
		table.insert(rows, {
			id = "g:" .. group.name,
			cells = {
				{
					text = group.name,
					dot = if group.name == state.group then "accent" else nil,
				},
				{ text = current, title = current },
				{ text = delay, tone = util.delay_tone(group.delay, state.delay_timeout) },
				tostring(group.count),
				{ button = { text = "进入", act = "open-group" } },
			},
		})
	end
	return ui.table({
		{ id = "name", head = "组", grow = 1, truncate = "middle" },
		{ id = "now", head = "当前线路", grow = 2, truncate = "middle" },
		{ id = "delay", head = "延迟", align = "end", mono = true, priority = 1 },
		{ id = "count", head = "选项", align = "end", mono = true, priority = 2 },
		{ id = "act", head = "", align = "end" },
	}, rows, {
		selectable = true,
		selected = state.selected,
		empty = "没有可用的策略组",
	})
end

local function node_card(state: any, node: any): Node
	local selected = state.selected == "n:" .. node.name
	local head: { any } = { ui.span(node.name, "strong") }
	if node.current then
		table.insert(head, ui.span("  当前", "success"))
	end
	local badges: { Node } = { ui.badge(node.type, "muted") }
	if node.udp then
		table.insert(badges, ui.badge("UDP", "muted"))
	end
	if node.group_now and node.group_now ~= node.name then
		table.insert(badges, ui.badge("→ " .. node.group_now, "info"))
	end
	local tone = util.delay_tone(node.delay, state.delay_timeout)
	local action = if node.fake or node.current then nil else "use-node=" .. node.name
	local card = ui.card(head, {
		row(badges),
		row({
			text({ ui.span("延迟  ", "muted"), ui.span(util.fmt_delay(node.delay, state.delay_timeout), "strong " .. tone) }),
			ui.button(if node.fake then "信息" elseif node.current then "使用中" else "使用", {
				size = "sm",
				variant = if node.fake or node.current then "quiet" else "primary",
				disabled = if node.fake then "订阅信息" elseif node.current then "当前节点" else false,
				actions = if action then { click = action } else nil,
			}),
		}),
	}, {
		key = "n:" .. node.name,
		icon = if node.fake then "info" elseif node.group_now then "layers" else "globe",
		tone = if node.current then "success" elseif selected then "accent" elseif node.fake then "muted" else nil,
		basis = 0.48,
		grow = 1,
	})
	local p: { [string]: any } = card.p or {}
	p.selected = selected
	if action then
		p.actions = { click = action }
	end
	card.p = p
	return card
end

local function nodes_view(state: any): Node
	local cards: { Node } = {}
	for _, node in state.nodes do
		table.insert(cards, node_card(state, node))
	end
	if #cards == 0 then
		return text({ ui.span("这个组没有成员", "muted") })
	end
	return ui.node("row", { key = "nodes", gap = "sm", wrap = true }, cards)
end

local function routes_view(state: any): Node
	if state.route_mode == "nodes" and state.group then
		return ui.node("col", { key = "routeview" }, {
			row({
				context_button("返回", "back", "back"),
				text({
					ui.span(state.group, "strong"),
					ui.span("  " .. tostring(#state.nodes) .. " 个成员", "muted"),
				}),
				context_button("测速", "test", "gauge"),
			}),
			nodes_view(state),
		})
	end
	return groups_view(state)
end

local function subs_view(state: any): Node
	local rows: { any } = {}
	for _, sub in state.subs or {} do
		local current = state.sub_use == sub.id
		table.insert(rows, {
			id = "s:" .. tostring(sub.id),
			cells = {
				{ text = "#" .. tostring(sub.id) },
				sub.host,
				{ badge = { text = if current then "使用中" else "未使用", tone = if current then "success" else "muted" } },
				{
					button = {
						text = if current then "使用中" else "切换",
						act = "use-sub",
						variant = if current then "quiet" else "primary",
						disabled = current,
					},
				},
				{ button = { text = "更新", act = "update-sub", variant = "quiet" } },
				{
					button = {
						text = "删除",
						act = "delete-sub",
						variant = "danger",
						disabled = if current then "当前订阅不能删除" else false,
					},
				},
			},
		})
	end
	local table_node = ui.table({
		{ id = "id", head = "ID", align = "end", mono = true, priority = 2 },
		{ id = "host", head = "订阅主机", grow = 1, truncate = "middle" },
		{ id = "state", head = "状态", priority = 1 },
		{ id = "use", head = "", align = "end" },
		{ id = "update", head = "", align = "end" },
		{ id = "delete", head = "", align = "end" },
	}, rows, {
		selectable = true,
		selected = state.selected,
		empty = "没有订阅",
	})
	return ui.col({
		row({
			text({ ui.span("订阅", "strong"), ui.span("  " .. tostring(#(state.subs or {})), "muted") }),
			ui.button("添加订阅…", {
				icon = "plus",
				size = "sm",
				variant = "primary",
				actions = { click = "add-sub" },
			}),
		}),
		table_node,
	})
end

local function status_view(state: any): Node
	local config = state.config or {}
	local traffic = state.traffic
	local service = state.service
	local active: boolean? = if service then service.active else nil
	local tun_on = if service then service.tun else (config.tun == true)
	local items: { any } = {
		{ "内核", state.version or "—" },
		{ "代理", if active == true then "开" elseif active == false then "关" else "—" },
		{ "模式", util.mode_label(config.mode) },
		{ "TUN", if active == false then "待机" elseif tun_on then "开" else "关" },
		{ "混合端口", if config.mixed_port then tostring(config.mixed_port) else "—" },
		{ "连接", if state.connections then tostring(state.connections) else "—" },
		{
			"累计流量",
			if traffic
				then "↑ " .. util.fmt_bytes(traffic.up_total) .. "  ↓ " .. util.fmt_bytes(traffic.down_total)
				else "—",
		},
		{ "本次速率", if traffic then "↑ " .. util.fmt_rate(traffic.up_rate) .. "  ↓ " .. util.fmt_rate(traffic.down_rate) else "—" },
	}
	if state.subs then
		local current = "—"
		for _, sub in state.subs do
			if sub.id == state.sub_use then
				current = "#" .. tostring(sub.id) .. " · " .. sub.host
				break
			end
		end
		table.insert(items, { "订阅", tostring(#state.subs) .. " 个，当前 " .. current })
	end
	if state.sub_usage then
		table.insert(items, { "剩余流量", state.sub_usage })
	end
	if state.sub_expire then
		table.insert(items, { "套餐到期", state.sub_expire })
	end
	table.insert(items, { "SSH", if state.target == "local" then "本机" else (state.target or "—") })
	table.insert(items, { "刷新", if state.fetched_at then os.date("%H:%M:%S", state.fetched_at) else "—" })
	local mode_buttons: { Node } = {
		text({ ui.span("模式  ", "muted") }),
	}
	for _, mode in util.MODE_ORDER do
		table.insert(mode_buttons, ui.button(util.mode_label(mode), {
			size = "sm",
			variant = if config.mode == mode then "primary" else "quiet",
			disabled = if active == false then "先开启代理" else false,
			actions = { click = "mode:" .. mode },
		}))
	end
	return ui.col({
		ui.kv(items),
		row(mode_buttons),
		row({
			ui.button(if active == true then "关闭代理" else "开启代理", {
				size = "sm",
				variant = if active == true then "danger" else "primary",
				actions = { click = "toggle-proxy" },
			}),
			ui.button(if tun_on then "关闭 TUN" else "开启 TUN", {
				size = "sm",
				variant = if tun_on then "danger" else "primary",
				disabled = if active == false then "先开启代理" else false,
				actions = { click = "toggle-tun" },
			}),
			context_button("刷新", "refresh", "repeat"),
			context_button("测速", "test", "gauge"),
		}),
	})
end

local function content(state: any): Node
	if state.tab == "subs" then
		return subs_view(state)
	elseif state.tab == "status" then
		return status_view(state)
	end
	if #state.groups == 0 and state.loading then
		return ui.progress(nil, "连接 mihomo…")
	end
	return routes_view(state)
end

local function problem_card(state: any): Node?
	local problem = state.problem
	if not problem then
		return nil
	end
	local children: { Node } = {
		text({ ui.span(problem.text, "strong") }),
	}
	if problem.detail and problem.detail ~= "" then
		table.insert(children, ui.code(problem.detail))
	end
	table.insert(children, row({ context_button("重试", "refresh", "repeat") }))
	local card = ui.card({ ui.span("连接问题", "strong") }, children)
	local p: { [string]: any } = card.p or {}
	p.tone = "error"
	card.p = p
	return card
end

local function dock(state: any): Node
	local hints = "↑↓ 移动  ⏎ 选择  t 测速  m 模式  p 代理  n TUN  r 刷新  1/2/3 切换"
	if state.tab == "subs" then
		hints = "⏎ 切换  u 更新  a 添加  d 删除  " .. hints
	elseif state.tab == "routes" and state.route_mode == "nodes" then
		hints = "esc 返回  " .. hints
	end
	local lines: { Node } = {
		text({ ui.span(hints, "dim") }),
	}
	if state.busy then
		table.insert(lines, text({ ui.span(state.busy, "accent") }))
	end
	if state.problem then
		local detail = if state.problem.detail and state.problem.detail ~= ""
			then "  " .. util.first_lines(state.problem.detail, 1)
			else ""
		table.insert(lines, text({ ui.span(state.problem.text .. detail, "error") }))
	end
	if state.fetched_at then
		table.insert(lines, text({ ui.span("updated " .. os.date("%H:%M:%S", state.fetched_at), "muted") }))
	end
	return ui.col({ ui.lines(lines) })
end

local function confirm_layer(state: any): Node?
	local confirm = state.confirm
	if not confirm then
		return nil
	end
	local title: string
	local detail: string
	if confirm.kind == "use" then
		title = "切换到订阅 #" .. tostring(confirm.id) .. "？"
		detail = confirm.host .. " · mihomo 会短暂重启"
	elseif confirm.kind == "update" then
		title = "更新订阅 #" .. tostring(confirm.id) .. "？"
		detail = confirm.host .. " · 当前订阅会短暂重启"
	else
		title = "删除订阅 #" .. tostring(confirm.id) .. "？"
		detail = confirm.host .. " · 删除本地 profile 文件，不可恢复"
	end
	local card = ui.card({ ui.span(title, "strong") }, {
		text({ ui.span(detail, "muted") }),
		row({
			ui.button("确认", {
				variant = "primary",
				size = "sm",
				actions = { click = "confirm-yes" },
			}),
			ui.button("取消", {
				variant = "quiet",
				size = "sm",
				actions = { click = "confirm-no" },
			}),
		}),
	})
	local p: { [string]: any } = card.p or {}
	p.tone = "warning"
	card.p = p
	return ui.col({ card })
end

local function add_layer(state: any): Node?
	if not state.add_open then
		return nil
	end
	local card = ui.node("card", {
		key = "add-card",
		head = "添加订阅",
		icon = "plus",
	}, {
		ui.node("input", {
			key = "input",
			text = state.add_url,
			cursor = state.add_cursor,
			placeholder = "https://… 或 file://…",
			aria = "订阅地址",
		}),
		row({
			ui.button("添加", {
				variant = "primary",
				size = "sm",
				actions = { click = "add-confirm" },
			}),
			ui.button("取消", {
				variant = "quiet",
				size = "sm",
				actions = { click = "add-cancel" },
			}),
		}),
	})
	return ui.col({ card })
end

function M.build(state: any): BlockView
	local problem = problem_card(state)
	local main_children: { Node } = {
		header(state),
		tabs(state),
		route_line(state),
		ui.rule(),
		ui.node("col", { key = "content" }, { content(state) }),
	}
	if problem and #state.groups == 0 and state.tab == "routes" then
		table.insert(main_children, problem)
	end
	return {
		main = ui.col(main_children),
		dock = dock(state),
		layer = add_layer(state) or confirm_layer(state),
	}
end

return M

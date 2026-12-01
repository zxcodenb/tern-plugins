--!strict
-- Pure view builders for the Magpie block. No process or mutation here.

local util = require("./util")
local provider_view = require("./provider_view")

local ui = tern.ui
local M = {}

local TABS = {
	{ id = "agents", label = "Agent" },
	{ id = "quota", label = "额度" },
	{ id = "routes", label = "路由" },
	{ id = "providers", label = "供应商" },
}

local function row(children: { Node }): Node
	return ui.row(children)
end

local function text(spans: Spans): Node
	return ui.text(spans)
end

local function context_button(label: string, act: string, icon: string?): Node
	return ui.button(label, {
		size = "sm",
		variant = "quiet",
		icon = icon,
		actions = { click = act },
	})
end

local function tab_button(state: any, tab: any): Node
	local label = tab.label
	if tab.id == "agents" then
		label = label .. " " .. tostring(#(state.agents or {}))
	end
	return ui.button(label, {
		variant = if state.tab == tab.id then "primary" else "quiet",
		size = "sm",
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

local function header(state: any): Node
	local status = state.status
	local version = if status and status.version then status.version else "magpie"
	local device = state.device
	local device_name = if device and device.name then device.name else "本机"
	local children: { Node } = {
		text({ ui.span("magpie", "strong") }),
		ui.badge(version, if status and status.running then "success" else "muted"),
		ui.button(device_name, {
			size = "sm",
			variant = "quiet",
			icon = "server",
			actions = { click = "device-open" },
		}),
	}
	if state.busy and not state.updating and not state.update_restart then
		table.insert(children, text({ ui.span(state.busy, "accent") }))
	end
	if state.updating then
		table.insert(children, ui.button("正在更新…", { size = "sm", busy = true }))
	elseif state.update_restart then
		local pending = state.update_restart
		local waiting = pending.stage == "draining"
		local label = if pending.failed then (if waiting then "已安装，服务尚未重启" else "已安装，未连接")
			elseif pending.phase == "manual" then "已安装，需重启服务"
			elseif pending.phase == "start" then "已安装，等待启动"
			elseif waiting then "已安装，等待服务重启"
			else "服务已切换，正在连接"
		table.insert(children, ui.node("badge", {
			text = label .. " " .. pending.version,
			tone = if pending.failed or pending.phase == "manual" then "warning" else "info",
			title = pending.detail,
		}))
		if waiting and not pending.failed then
			local elapsed = pending.elapsed or 0
			local restart_at = pending.restart_at or ((pending.since or os.time()) + 600)
			local remaining = math.max(0, restart_at - os.time())
			local progress = "已等待 " .. string.format("%d:%02d", math.floor(elapsed / 60), elapsed % 60)
			if pending.phase == "waiting" then
				progress ..= if remaining > 0 then " · 约 " .. string.format("%d:%02d", math.floor(remaining / 60), remaining % 60) .. " 后自动重启" else " · 自动重启时限已到，仍在结束在途请求"
			end
			if state.live_at and not state.live_error then progress = tostring(state.live_active or 0) .. " 个在途请求 · " .. progress end
			table.insert(children, text({ ui.span(progress, "muted") }))
		end
		if waiting and not pending.restarting then
			table.insert(children, context_button("立即重启", "update-restart-now"))
		end
		if pending.failed then
			table.insert(children, context_button(if waiting then "继续检查" else "重新连接", "update-reconnect", "repeat"))
		end
	elseif state.update_info and state.update_info.available then
		table.insert(children, ui.button("更新至 " .. state.update_info.latest, {
			size = "sm",
			variant = "primary",
			icon = "download",
			title = "更新当前设备的 Magpie",
			disabled = state.busy or state.update_checking or false,
			actions = { click = "update-install" },
		}))
	end
	table.insert(children, ui.button(if state.update_check_error then "检查失败 · 重试" else "检查更新", {
		size = "sm",
		variant = "quiet",
		icon = if state.update_check_error then "alert" else "repeat",
		busy = state.update_checking == true,
		disabled = state.updating or state.update_restart ~= nil,
		title = state.update_check_error,
		actions = { click = "update-check" },
	}))
	table.insert(children, context_button("刷新", "refresh", "repeat"))
	return ui.node("row", { gap = "sm", wrap = true }, children)
end

local function problem_card(state: any): Node?
	local problem = state.problem
	if not problem then
		return nil
	end
	local children: { Node } = {
		text({ ui.span(problem.text or "Magpie 操作失败", "strong") }),
	}
	if problem.detail and problem.detail ~= "" then
		table.insert(children, text({ ui.span(problem.detail, "muted") }))
	end
	local card = ui.card({ ui.span("Magpie 问题", "strong") }, children, { icon = "alert" })
	local p: { [string]: any } = card.p or {}
	p.tone = "error"
	card.p = p
	return card
end

local function normalize_model(model: string?): string?
	if not model or model == "" or model == "—" or model == "provider magpie" then
		return nil
	end
	model = string.gsub(model, "^magpie/", "")
	model = string.gsub(model, "%[.-%]$", "")
	return model
end

local function agent_option(state: any, agent: any): any?
	local data = state.models and state.models[agent.name]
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

local function agent_model_name(state: any, agent: any): string
	local option = agent_option(state, agent)
	if option and option.name and option.name ~= "" then
		return option.name
	end
	return agent.model or "—"
end

local function agent_levels(state: any, agent: any): { string }
	local option = agent_option(state, agent)
	if option and type(option.levels) == "table" then
		return option.levels
	end
	return {}
end

local function level_label(level: string?): string
	if level == "none" then
		return "无"
	elseif level == "minimal" then
		return "极低"
	elseif level == "low" then
		return "低"
	elseif level == "medium" then
		return "中"
	elseif level == "high" then
		return "高"
	elseif level == "xhigh" then
		return "极高"
	elseif level == "max" then
		return "最高"
	elseif level == "ultra" then
		return "Ultra"
	end
	return level or "—"
end

local function agent_body(state: any, agent: any): Node
	local levels = agent_levels(state, agent)
	local options: { any } = {}
	for _, level in levels do
		table.insert(options, { value = level, label = level_label(level) })
	end
	if #levels == 0 and agent.effort and agent.effort ~= "" then
		table.insert(options, { value = agent.effort, label = level_label(agent.effort) })
	end
	local loading = state.models_loading and state.models_loading[agent.name]
	local path = if agent.path and agent.path ~= "" then agent.path else "—"
	return ui.node("col", { gap = "sm", role = "magpie.agent.body" }, {
		ui.node("field", {
			variant = "row",
			label = "推理强度",
		}, {
			ui.node("select", {
				key = "effort",
				value = agent.effort,
				placeholder = if loading then "读取中…" elseif #levels == 0 then "—" else "默认",
				options = options,
				size = "sm",
				aria = "推理强度",
				disabled = state.busy or #levels == 0,
			}),
		}),
		ui.node("text", {
			role = "magpie.agent.path",
			title = path,
			spans = { ui.span("配置  ", "muted"), ui.span(path, "mono") },
		}),
	})
end

local function agent_card(state: any, agent: any): Node
	local open = state.open_agent == agent.name
	local id = "main.content.agents.agent:" .. agent.name
	local model_name = agent_model_name(state, agent)
	local children: { Node } = {
		ui.node("col", { key = "head", gap = "none", role = "magpie.agent.identity" }, {
			ui.node("text", {
				role = "magpie.agent.name",
				title = agent.name,
				spans = { ui.span(agent.name, "strong") },
			}),
			ui.node("text", {
				role = "magpie.agent.status",
				spans = { ui.span("● ", "success"), ui.span("已接入", "muted") },
			}),
		}),
		ui.node("row", { key = "end", gap = "sm", justify = "end", role = "magpie.agent.controls" }, {
			ui.button("详情", {
				key = "details",
				role = "magpie.agent.details",
				size = "sm",
				variant = "quiet",
				icon = if open then "chevron-down" else "chevron-right",
				aria = agent.name .. " 详情",
				actions = { click = "toggle-agent:" .. agent.name },
			}),
			ui.button(model_name, {
				key = "model",
				role = "magpie.agent.model",
				size = "sm",
				icon = "chevron-down",
				title = agent.model or model_name,
				aria = agent.name .. " 模型：" .. model_name,
				actions = { click = "open-picker:" .. agent.name },
			}),
			ui.node("switch", {
				key = "connect:" .. agent.name,
				role = "magpie.agent.connect",
				on = agent.connected == true,
				aria = agent.name .. " 接入 magpie",
				title = "断开 " .. agent.name,
				disabled = state.busy or false,
			}),
		}),
	}
	if open then
		table.insert(children, agent_body(state, agent))
	end
	return ui.node("card", {
		key = "agent:" .. agent.name,
		head = id .. ".head",
		["end"] = id .. ".end",
		variant = "bare",
		role = "magpie.agent",
		collapsible = true,
		collapsed = not open,
	}, children)
end

local function agent_view(state: any): Node
	local agents = state.agents or {}
	local children: { Node } = {}
	for _, agent in agents do
		table.insert(children, agent_card(state, agent))
	end
	if #agents == 0 then
		table.insert(children, ui.node("empty", {
			variant = "inline",
			icon = if state.refreshing then "repeat" else "bot",
			title = if state.refreshing then "正在读取 Agent…" else "没有已接入的 Agent",
		}))
	end
	return ui.node("col", { key = "agents", gap = "none", role = "magpie.agents" }, children)
end

local function model_picker(state: any): Node?
	local picker = state.picker
	if not picker then
		return nil
	end
	local agent = nil
	for _, candidate in state.agents or {} do
		if candidate.name == picker.agent then
			agent = candidate
			break
		end
	end
	if not agent then
		return nil
	end
	local query = string.lower(util.trim(picker.query or ""))
	local filter = picker.filter or "all"
	local data = state.models and state.models[agent.name]
	local sections: { any } = data and data.sections or {}

	local rail: { Node } = {
		ui.button("", {
			icon = "grid",
			title = "全部",
			variant = if filter == "all" then "primary" else "quiet",
			actions = { click = "picker-filter:all" },
		}),
	}
	for _, section in sections do
		table.insert(rail, ui.button("", {
			icon = if section.name == "Routing groups" then "layers" else "server",
			title = section.name,
			variant = if filter == section.name then "primary" else "quiet",
			actions = { click = "picker-filter:" .. section.name },
		}))
	end

	local list: { Node } = {}
	local function row_action(key: string, act: string, children: { Node }, current: boolean): Node
		local node = ui.node("row", {
			key = key,
			actions = { click = act },
			tone = if current then "accent" else nil,
			gap = "sm",
		}, children)
		return node
	end
	list[#list + 1] = row_action("pick-default", "pick-default", {
		text({ ui.span("默认", "strong"), ui.span("  不经 magpie · " .. agent.name .. " 自带的默认值", "muted") }),
	}, false)
	if agent.connected then
		list[#list + 1] = row_action("pick-disconnect", "pick-disconnect", {
			text({ ui.span("断开 magpie（还原配置）", "strong"), ui.span("  还原 " .. agent.name .. " 接入 magpie 前的设置", "muted") }),
		}, false)
	end

	local current = normalize_model(agent.model)
	for section_index, section in sections do
		if filter == "all" or filter == section.name then
			local section_rows: { Node } = {}
			for option_index, option in section.options or {} do
				local haystack = string.lower(option.id .. " " .. option.name .. " " .. section.name)
				if query == "" or string.find(haystack, query, 1, true) then
					local tags: { Node } = {
						text({ ui.span(option.name, "strong") }),
						ui.badge("经 magpie", "info"),
					}
					if option.routing then
						table.insert(tags, ui.badge("routing group", "muted"))
					end
					if option.free then
						table.insert(tags, ui.badge("免费", "success"))
					end
					if option.context then
						table.insert(tags, text({ ui.span(option.context, "muted") }))
					end
					if normalize_model(option.id) == current then
						table.insert(tags, ui.badge("✓", "success"))
					end
					table.insert(section_rows, row_action(
						"pick-" .. tostring(section_index) .. ":" .. tostring(option_index),
						"pick-model:" .. tostring(section_index) .. ":" .. tostring(option_index),
						tags,
						normalize_model(option.id) == current
					))
				end
			end
			if #section_rows > 0 then
				table.insert(list, text({ ui.span(section.name, "muted") }))
				for _, node in section_rows do
					table.insert(list, node)
				end
			end
		end
	end
	if #list == 0 then
		table.insert(list, text({ ui.span("没有匹配的模型", "muted") }))
	end

	local head: Spans = {
		ui.span(agent.name, "strong"),
		ui.span("  " .. agent_model_name(state, agent), "muted"),
	}
	local body: Node = ui.node("row", { key = "picker-body", gap = "sm" }, {
		ui.node("col", { key = "picker-rail", gap = "sm" }, rail),
		ui.node("scroll", { key = "picker-list", max = { h = "34lines" } }, list),
	})
	return ui.col({
		ui.card(head, {
			ui.node("row", { key = "picker-search-row" }, {
				ui.node("input", {
					key = "search",
					text = picker.query or "",
					cursor = picker.cursor or 0,
					placeholder = "筛选，或输入任意模型 ID…",
					aria = "筛选模型",
					grow = 1,
				}),
				ui.button("关闭", {
					size = "sm",
					variant = "quiet",
					actions = { click = "picker-close" },
				}),
			}),
			body,
		}, {
			key = "model-picker",
			icon = "bot",
			role = "magpie.picker",
		}),
	})
end

local function quota_card(state: any, quota: any, index: number): Node
	local head: Spans = {
		ui.span(if quota.name ~= "" then quota.name else quota.provider, "strong"),
		ui.span("  " .. util.kind_label(quota.kind), "muted"),
	}
	local meta: { Node } = {
		ui.badge(quota.provider, "muted"),
	}
	if quota.alias then
		table.insert(meta, ui.badge(quota.alias, "muted"))
	elseif quota.seat then
		table.insert(meta, ui.badge(quota.seat, "muted"))
	end
	if quota.user ~= "" then
		table.insert(meta, text({ ui.span(quota.user, "muted") }))
	end
	if quota.last then
		table.insert(meta, ui.badge("最近", "success"))
	end
	if quota.from then
		table.insert(meta, ui.badge("远程 " .. quota.from, "muted"))
	end
	local children: { Node } = {
		row(meta),
	}
	if quota.balance then
		table.insert(children, row({
			text({ ui.span("余额  ", "muted"), ui.span(quota.balance, "strong") }),
		}))
	end
	for _, window in quota.windows do
		if window.text or (window.display and window.remaining == nil) then
			table.insert(children, row({
				text({ ui.span(window.name .. "  ", "muted"), ui.span(window.display or "—", "strong") }),
			}))
		else
			local remaining = util.clamp(window.remaining or 0, 0, 100)
			local label: Spans = {
				ui.span(window.name .. "  ", "muted"),
				ui.span(if window.unlimited then "无限" else util.pct(remaining) .. " 剩余", "strong"),
			}
			if window.reset ~= "—" then
				table.insert(label, ui.span("  ↻ " .. window.reset, "dim"))
			end
			table.insert(children, ui.meter(if window.unlimited then 1 else remaining / 100, label))
		end
	end
	if quota.error then
		table.insert(children, text({ ui.span(quota.error, "error") }))
	end
	table.insert(children, row({
		ui.button("刷新", {
			size = "sm",
			variant = "quiet",
			icon = "repeat",
			disabled = if quota.provider == "" then "没有 provider" else false,
			actions = { click = "quota-refresh:" .. tostring(index) },
		}),
	}))
	local card = ui.card(head, children, {
		key = "q:" .. tostring(index),
		icon = if quota.kind == "balance" then "wallet" else "gauge",
		basis = 0.48,
		grow = 1,
	})
	local p: { [string]: any } = card.p or {}
	p.selected = state.selected == "q:" .. tostring(index)
	p.actions = { click = "select-quota:" .. tostring(index) }
	card.p = p
	return card
end

local function quota_view(state: any): Node
	local cards: { Node } = {}
	for i, quota in state.quotas or {} do
		table.insert(cards, quota_card(state, quota, i))
	end
	if #cards == 0 then
		return ui.col({
			row({
				text({ ui.span("额度", "strong") }),
				context_button("刷新", "refresh", "repeat"),
			}),
			text({ ui.span(if state.refreshing then "正在读取额度…" else "没有可显示的额度", "muted") }),
		})
	end
	return ui.col({
		row({
			text({
				ui.span("额度", "strong"),
				ui.span("  " .. tostring(#cards), "muted"),
			}),
			context_button("刷新", "refresh", "repeat"),
		}),
		ui.node("row", { key = "quotas", gap = "sm", wrap = true }, cards),
	})
end

local function groups_table(state: any): Node
	local rows: { any } = {}
	for i, group in state.groups or {} do
		local selected = state.selected == "g:" .. tostring(i)
		table.insert(rows, {
			id = "g:" .. tostring(i),
			cells = {
				{
					text = group.name,
					dot = if selected then "accent" else nil,
					title = group.name,
				},
				{ badge = { text = if group.auto then "自动" else "自建", tone = if group.auto then "muted" else "info" } },
				{ text = group.ref },
				{ text = group.how, title = group.how },
				{ text = if group.members ~= "" then group.members else "—", title = group.members },
				{ text = if group.uses ~= "" then group.uses else "—", title = group.uses },
				{
					button = {
						text = "进入",
						act = "open-group:" .. tostring(i),
					},
				},
			},
		})
	end
	return ui.table({
		{ id = "group", head = "组", grow = 1, truncate = "middle" },
		{ id = "kind", head = "类型", priority = 1 },
		{ id = "ref", head = "ID", grow = 1, truncate = "middle", mono = true },
		{ id = "routing", head = "路由", grow = 1, truncate = "middle" },
		{ id = "members", head = "成员", grow = 3, truncate = "middle", priority = 1 },
		{ id = "uses", head = "使用", grow = 1, truncate = "middle", priority = 2 },
		{ id = "act", head = "", align = "end" },
	}, rows, {
		selectable = true,
		selected = state.selected,
		empty = if state.refreshing then "正在读取路由…" else "没有路由组",
	})
end

local function group_detail_view(state: any): Node
	local detail = state.group_detail
	if not detail then
		return ui.col({
			row({
				context_button("返回", "back-groups", "back"),
				text({ ui.span(state.group_ref or "路由", "strong") }),
			}),
			ui.progress(nil, "正在读取路由组…"),
		})
	end
	local rows: { any } = {}
	for i, member in detail.members or {} do
		local selected = state.selected == "m:" .. tostring(i)
		local missing = string.find(string.lower(member.note or ""), "not served") ~= nil
			or string.find(member.note or "", "skipped") ~= nil
		local status = if missing then member.note else "可用"
		if member.picked then
			status = if missing then "当前 · " .. status else "当前"
		end
		local tone = if member.picked then "success" elseif missing then "warning" else "muted"
		table.insert(rows, {
			id = "m:" .. tostring(i),
			cells = {
				{ text = tostring(member.index) },
				{
					text = member.id,
					dot = if selected then "accent" elseif member.picked then "success" else nil,
				},
				{ text = status, tone = tone, title = status },
				{
					button = {
						text = if member.picked then "当前" else "手动",
						act = "pick-member:" .. tostring(i),
						variant = if member.picked then "quiet" else "primary",
						disabled = if member.picked then "当前路由" elseif missing then "当前不可用" else false,
					},
				},
			},
		})
	end
	local head_spans: Spans = {
		ui.span(detail.name, "strong"),
		ui.span("  " .. detail.ref, "muted"),
	}
	if detail.auto then
		table.insert(head_spans, ui.span("  自动发现", "muted"))
	end
	return ui.col({
		row({
			context_button("返回", "back-groups", "back"),
			text(head_spans),
			context_button("刷新", "group-refresh", "repeat"),
		}),
		ui.kv({
			{ "路由", if detail.routing ~= "" then detail.routing else "—" },
			{ "保持", if detail.stays ~= "" then detail.stays else "—" },
			{ "使用", if detail.used_by ~= "" then detail.used_by else "—" },
			{ "备注", if detail.note ~= "" then detail.note else "—" },
			{ "规则", if detail.rules ~= "" then detail.rules else "—" },
		}),
		ui.table({
			{ id = "n", head = "#", align = "end", mono = true, priority = 2 },
			{ id = "member", head = "成员", grow = 2, truncate = "middle", mono = true },
			{ id = "state", head = "状态", grow = 2, truncate = "middle", priority = 1 },
			{ id = "act", head = "", align = "end" },
		}, rows, {
			selectable = true,
			selected = state.selected,
			empty = "这个组没有成员",
		}),
	})
end

local function route_switch(state: any): Node
	return row({
		ui.button("实时", {
			size = "sm",
			variant = if state.route_mode == "live" then "primary" else "quiet",
			actions = { click = "route-live" },
		}),
		ui.button("路由组", {
			size = "sm",
			variant = if state.route_mode == "groups" then "primary" else "quiet",
			actions = { click = "route-groups" },
		}),
		ui.badge("LIVE " .. tostring(state.live_active or 0), if (state.live_active or 0) > 0 then "success" else "muted"),
		context_button("刷新", "refresh", "repeat"),
	})
end

local function live_view(state: any): Node
	local graph: Node
	if state.live_blob then
		graph = ui.node("image", {
			blob = state.live_blob,
			alt = "实时路由",
			w = 1000,
			h = 180,
			max = { h = "13lines" },
		})
	else
		graph = ui.progress(nil, "等待实时路由…")
	end

	local active_rows: { any } = {}
	for i, route in state.live_routes or {} do
		local tone = if route.fallback then "warning" elseif route.status and route.status >= 400 then "error" else "accent"
		table.insert(active_rows, {
			id = "l:" .. tostring(i),
			cells = {
				{ text = route.agent or "?", dot = tone, title = route.agent },
				{ text = if route.req ~= "" then route.req else "—", title = route.req },
				{ badge = { text = util.phase_label(route.phase), tone = if route.fallback then "warning" else "info" } },
				{ text = util.fmt_ms(route.ttft or route.ms) },
				{ text = "try " .. tostring(route.attempt or 1) },
			},
		})
	end

	local recent_rows: { any } = {}
	for i, row in state.recent_usage or {} do
		local status = tonumber(row.status)
		local status_text = if status then tostring(status) else "—"
		local status_tone = if status and status >= 400 then "error" elseif status == 200 then "success" else "muted"
		table.insert(recent_rows, {
			id = "r:" .. tostring(i),
			cells = {
				{ text = row.time or "—" },
				{ text = row.agent or "?", title = row.agent },
				{ text = if row.req and row.req ~= "" then row.req else "—", title = row.req },
				{ badge = { text = status_text, tone = status_tone } },
				{ text = util.fmt_ms(row.ms) },
			},
		})
	end

	local status = state.status or {}
	local footer: Spans = {
		ui.span(if status.url then status.url else "127.0.0.1:3425", "muted"),
	}
	if status.pid then
		table.insert(footer, ui.span("  ·  pid " .. tostring(status.pid), "muted"))
	end
	if status.role then
		table.insert(footer, ui.span("  ·  " .. status.role, "muted"))
	end
	if state.live_calls then
		table.insert(footer, ui.span("  ·  " .. tostring(state.live_calls) .. " calls", "muted"))
	end
	if state.live_retried then
		table.insert(footer, ui.span("  ·  " .. tostring(state.live_retried) .. " retried", "muted"))
	end
	if state.live_error then
		table.insert(footer, ui.span("  ·  " .. state.live_error, "error"))
	end

	return ui.col({
		route_switch(state),
		graph,
		row({
			text({ ui.span("IN FLIGHT", "strong"), ui.span("  " .. tostring(#active_rows), "muted") }),
		}),
		ui.table({
			{ id = "agent", head = "Agent", grow = 1, truncate = "middle" },
			{ id = "route", head = "路由", grow = 3, truncate = "middle", mono = true },
			{ id = "phase", head = "阶段", priority = 1 },
			{ id = "ttft", head = "TTFT", align = "end", mono = true, priority = 2 },
			{ id = "try", head = "尝试", align = "end", mono = true, priority = 2 },
		}, active_rows, {
			empty = "当前没有进行中的请求",
		}),
		row({
			text({ ui.span("RECENT", "strong"), ui.span("  " .. tostring(#recent_rows), "muted") }),
		}),
		ui.table({
			{ id = "time", head = "时间", priority = 2, mono = true },
			{ id = "agent", head = "Agent", grow = 1, truncate = "middle" },
			{ id = "route", head = "路由", grow = 3, truncate = "middle", mono = true },
			{ id = "status", head = "状态", priority = 1 },
			{ id = "ms", head = "耗时", align = "end", mono = true, priority = 2 },
		}, recent_rows, {
			empty = "还没有最近的请求",
		}),
		text(footer),
	})
end

local function routes_view(state: any): Node
	if state.route_mode == "live" then
		return live_view(state)
	end
	if state.group_ref then
		return group_detail_view(state)
	end
	return ui.col({
		route_switch(state),
		groups_table(state),
	})
end

local function content(state: any): Node
	if state.tab == "quota" then
		return quota_view(state)
	elseif state.tab == "routes" then
		return routes_view(state)
	elseif state.tab == "providers" then
		return provider_view.build(state)
	end
	return agent_view(state)
end

local function confirm_layer(state: any): Node?
	local confirm = state.confirm
	if not confirm then
		return nil
	end
	if confirm.kind == "provider-delete" or confirm.kind == "provider-key-delete" or confirm.kind == "provider-discard" then
		return ui.col({ ui.node("overlay", {
			key = "provider-delete", modal = true, size = "sm", head = confirm.title,
			foot = "layer.provider-delete.foot",
		}, {
			text({ ui.span(confirm.detail, "muted") }),
			ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
				ui.button("取消", { size = "sm", variant = "quiet", actions = { click = "confirm-no" } }),
				ui.button(if confirm.kind == "provider-discard" then "放弃更改" else "移除", { size = "sm", variant = "danger", actions = { click = "confirm-yes" } }),
			}),
		}) })
	end
	local card = ui.card({ ui.span(confirm.title, "strong") }, {
		text({ ui.span(confirm.detail, "muted") }),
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

local function device_layer(state: any): Node?
	local layer = state.device_layer
	if not layer then
		return nil
	end
	local children: { Node } = {
		row({
			text({ ui.span("设备", "strong"), ui.span("  切换 Magpie 所在机器", "muted") }),
			ui.button("关闭", {
				size = "sm",
				variant = "quiet",
				actions = { click = "device-close" },
			}),
		}),
	}
	for _, device in state.devices or {} do
		local current = device.id == state.device_id
		local body: { Node } = {
			row({
				ui.badge(if device.ssh ~= "" then "SSH" else "本机", "muted"),
				if current then ui.badge("当前", "success") else nil,
			}),
			row({
				if not current then ui.button("切换", {
					size = "sm",
					variant = "primary",
					actions = { click = "device-use:" .. device.id },
				}) else nil,
				ui.button("编辑", {
					size = "sm",
					variant = "quiet",
					actions = { click = "device-edit:" .. device.id },
				}),
				if device.id ~= "local" then ui.button("移除", {
					size = "sm",
					variant = "quiet",
					actions = { click = "device-remove:" .. device.id },
				}) else nil,
			}),
		}
		table.insert(children, ui.card({ ui.span(device.name, "strong") }, body, {
			key = "device-" .. device.id,
			icon = "server",
			role = "magpie.device",
			tone = if current then "accent" else nil,
		}))
	end
	local draft = layer.draft
	if draft then
		local field = draft.field or "name"
		local field_label = if field == "name" then "名称" elseif field == "ssh" then "SSH 目标" else "设备上的网关地址"
		local placeholder = if field == "name" then "例如：服务器" elseif field == "ssh" then "user@host；本机留空" else "http://127.0.0.1:3425"
		table.insert(children, row({
			ui.button("名称", {
				size = "sm",
				variant = if field == "name" then "primary" else "quiet",
				actions = { click = "device-field:name" },
			}),
			ui.button("SSH", {
				size = "sm",
				variant = if field == "ssh" then "primary" else "quiet",
				actions = { click = "device-field:ssh" },
			}),
			ui.button("网关", {
				size = "sm",
				variant = if field == "url" then "primary" else "quiet",
				actions = { click = "device-field:url" },
			}),
		}))
		table.insert(children, text({ ui.span(field_label, "muted") }))
		table.insert(children, ui.node("input", {
			key = "value",
			text = draft[field] or "",
			cursor = draft.cursor and draft.cursor.value or 0,
			placeholder = placeholder,
			aria = field_label,
		}))
		table.insert(children, text({ ui.span("服务器通过 SSH 执行该设备上的 magpie 和 curl；网关地址通常填 127.0.0.1:3425，不保存 gateway key。", "muted") }))
		if layer.error then
			table.insert(children, text({ ui.span(layer.error, "error") }))
		end
		table.insert(children, row({
			ui.button("保存", {
				variant = "primary",
				size = "sm",
				actions = { click = "device-save" },
			}),
			ui.button("取消", {
				variant = "quiet",
				size = "sm",
				actions = { click = "device-cancel" },
			}),
		}))
	else
		table.insert(children, ui.button("添加设备", {
			size = "sm",
			variant = "quiet",
			icon = "plus",
			actions = { click = "device-add" },
		}))
	end
	return ui.col({
		ui.card({ ui.span("切换设备", "strong") }, children, {
			key = "devices",
			icon = "server",
			role = "magpie.devices",
		}),
	})
end

local function dock(state: any): Node
	local hints = "点击卡片展开/收起  m 模型  d 设备  r 刷新  1/2/3/4 切换"
	if state.confirm then
		hints = "⏎ 确认  esc 取消"
	elseif state.provider_key_form then
		hints = "Tab 切换输入  ⏎ 保存密钥  esc 取消"
	elseif state.provider_form then
		hints = "Tab 切换输入  ⏎ 保存  esc 关闭"
	elseif state.provider_adding then
		hints = "搜索供应商  esc 清空或关闭"
	elseif state.tab == "providers" then
		hints = "a 添加供应商  ⏎ 编辑  d 设备  r 刷新  1/2/3/4 切换"
	elseif state.device_layer then
		hints = "esc 返回  输入后点保存"
	elseif state.tab == "quota" then
		hints = "↑↓ 移动  ⏎ 刷新  d 设备  r 刷新  1/2/3/4 切换"
	elseif state.tab == "routes" and state.group_ref then
		hints = "esc 返回  ⏎ 手动路由  d 设备  r 刷新"
	elseif state.tab == "routes" then
		hints = "l 实时  g 路由组  d 设备  r 刷新  1/2/3/4 切换"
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
		table.insert(lines, text({ ui.span((state.problem.text or "操作失败") .. detail, "error") }))
	end
	return ui.col({ ui.lines(lines) })
end

function M.build(state: any): BlockView
	local main_children: { Node } = {
		header(state),
		tabs(state),
	}
	local problem = problem_card(state)
	if problem then
		table.insert(main_children, problem)
	end
	table.insert(main_children, ui.node("col", { key = "content" }, { content(state) }))
	return {
		main = ui.col(main_children),
		dock = dock(state),
		layer = device_layer(state) or provider_view.layer(state) or model_picker(state) or confirm_layer(state),
	}
end

return M

--!strict
-- Native, side-effect-free view for the Gitea Actions block.
local ui = tern.ui
local model = require("./model")
local L = require("./live")

local M = {}

local function string_value(value: any, fallback: string?): string
	if type(value) == "string" then
		return value
	end
	if value == nil then
		return fallback or ""
	end
	return tostring(value)
end

local function button(label: string, action: string, options: any?): Node
	local props: { [string]: any } = {
		size = "sm",
		variant = "quiet",
		actions = { click = action },
	}
	for key, value in options or {} do
		props[key] = value
	end
	return ui.button(label, props)
end

local function keyed(node: Node, key: string): Node
	local props: { [string]: any } = node.p or {}
	props.key = key
	node.p = props
	return node
end

local function status_cell(item: any): any
	local label, tone, code = model.status(item)
	return {
		text = label,
		dot = tone,
		tone = tone,
		title = code,
	}
end

local function run_id(run: any): string
	return string_value(run and run.id, "")
end

local function group_id(group: any, watch: any): string
	return string_value(group and group.id, string_value(watch and watch.id) .. ":" .. string_value(group and group.workflow))
end


local function watch_groups(watch: any): { any }
	local groups = if type(watch.groups) == "table" then watch.groups else {}
	if #groups == 0 and not watch.loading
		and (type(watch.workflows) == "table" and #watch.workflows > 0 or type(watch.runs) == "table" and #watch.runs > 0) then
		return model.groups(watch)
	end
	return groups
end

local function state_watches(state: any): { any }
	return if type(state.watches) == "table" then state.watches else {}
end

local function find_watch(state: any, watch_id: any): any?
	local wanted = string_value(watch_id)
	for _, watch in state_watches(state) do
		if string_value(watch.id) == wanted then
			return watch
		end
	end
	return nil
end

local function error_text(value: any, fallback: string): string
	local text = string_value(value)
	return if text ~= "" then text else fallback
end

local function inline_message(title: string, message: string, tone: string?, action: string?, action_label: string?): Node
	local children: { Node } = {}
	if action then
		table.insert(children, button(action_label or "重试", action, { tone = tone, variant = "quiet" }))
	end
	return ui.node("empty", {
		key = "message",
		variant = "inline",
		title = title,
		text = message,
		tone = tone,
	}, children)
end

local function recent_start(run: any, now: number): any
	if not run or not model.epoch(run.started_at) then return { text = "—" } end
	return {
		text = { ui.span(model.ago(run.started_at, now), "strong"), ui.span(" · " .. model.clock(run.started_at), "muted") },
		title = "开始时间：" .. string_value(run.started_at),
	}
end

local function workflow_rows(state: any, watch: any, groups: { any }): { any }
	local rows: { any } = {}
	local now = os.time()
	for _, group in groups do
		local run = group.run
		if state.filter ~= "attention" or model.attention(run) then
			local id = group_id(group, watch)
			local workflow = string_value(group.name, string_value(group.workflow, "工作流"))
			local label, tone, code = model.status(run)
			local name: { any } = { ui.span(workflow, "strong") }
			if group == groups[1] and run then table.insert(name, ui.span("  分支最新", "accent")) end
			local number = if run then "#" .. string_value(run.run_number, run_id(run)) else "—"
			table.insert(rows, {
				id = id,
				cells = {
					{ badge = { text = label, tone = tone, title = code } },
					{ text = name, title = string_value(group.workflow) },
					recent_start(run, now),
					{ text = number },
					{ text = if run then model.duration(run) else "—" },
					{ button = { text = "查看详情", act = "open-run=" .. id, variant = "quiet" } },
				},
			})
		end
	end
	return rows
end

local function workflow_table(state: any, watch: any, groups: { any }): Node
	local rows = workflow_rows(state, watch, groups)
	local table_node = ui.table({
		{ id = "status", head = "上次结果", priority = 10 },
		{ id = "workflow", head = "工作流", grow = 2, truncate = "middle", priority = 10 },
		{ id = "started", head = "上次运行", priority = 9 },
		{ id = "run", head = "运行编号", mono = true, priority = 3 },
		{ id = "duration", head = "耗时", mono = true, priority = 2 },
		{ id = "actions", head = "", priority = 6 },
	}, rows, {
		selectable = true,
		selected = state.selected,
		empty = { ui.span("没有运行中或异常的工作流", "muted") },
	})
	return keyed(table_node, "workflows")
end

local function repository_actions(watch: any): Node
	return ui.node("row", { key = "repo-actions" }, {
		button("打开仓库", "open-repo=" .. string_value(watch.id), { icon = "repo" }),
		button("编辑", "edit-watch=" .. string_value(watch.id), { icon = "edit" }),
		button("移除", "remove-watch=" .. string_value(watch.id), { icon = "trash", variant = "quiet" }),
	})
end

local function repository_section(state: any, watch: any): Node
	local groups = watch_groups(watch)
	local children: { Node } = { repository_actions(watch) }
	local error_value = watch.error
	local stale_detail = error_text(error_value, "刷新失败，保留上次数据")
	if watch.at then
		stale_detail ..= " · 最后更新 " .. model.clock(watch.at)
	end
	if watch.notification_error then
		table.insert(children, inline_message("构建失败提醒不可用", error_text(watch.notification_error, "无法读取或保存提醒记录。"), "warning", "refresh", "重试"))
	end
	if watch.loading and #groups == 0 then
		table.insert(children, ui.node("skeleton", { key = "workflows", shape = "rows", rows = 5, aria = "正在读取工作流" }))
	elseif error_value and #groups == 0 then
		table.insert(children, inline_message("读取失败", error_text(error_value, "无法读取此仓库"), "error", "refresh", "重试"))
	elseif #groups == 0 then
		table.insert(children, inline_message("没有工作流", "此仓库没有可显示的工作流。", "muted"))
	else
		if error_value then
			table.insert(children, inline_message("数据可能已过期", stale_detail, "warning", "refresh", "重试"))
		elseif watch.loading then
			table.insert(children, ui.node("row", { key = "loading", tone = "accent" }, {
				ui.node("spinner", { key = "spinner", style = "dots" }),
				ui.text({ ui.span("正在刷新…", "muted") }),
			}))
		end
		table.insert(children, workflow_table(state, watch, groups))
	end
	return ui.card(string_value(watch.repo, "仓库"), children, {
		key = "repo:" .. string_value(watch.id), icon = "repo", ["end"] = "repo-actions",
		meta = { ui.span("分支 ", "muted"), ui.span(string_value(watch.branch, "—"), "mono strong") },
	})
end

local function header(state: any): Node
	local title_parts: { any } = { ui.span("Gitea Actions", "title") }
	if state.connecting then
		table.insert(title_parts, ui.span("  连接中…", "accent"))
	elseif state.connection_error then
		table.insert(title_parts, ui.span("  连接失败", "error"))
	end
	local notice: Node = ui.node("col", { key = "config-error" }, {})
	if state.config_error then
		notice = inline_message("配置无效", error_text(state.config_error, "请检查设置。"), "error")
	elseif state.connection_error then
		notice = inline_message("连接失败", error_text(state.connection_error, "无法连接 Gitea。"), "error", "refresh", "重试")
	end
	return ui.node("col", { key = "heading" }, {
		ui.node("row", { key = "top", align = "baseline" }, {
			ui.text(title_parts),
			ui.node("row", { key = "actions", grow = 1, justify = "end" }, {
				button("添加仓库", "add-watch", { icon = "plus" }),
				button("设置", "settings", { icon = "settings" }),
				button("刷新", "refresh", { icon = "repeat", keys = { "r" }, busy = state.refreshing }),
			}),
		}),
		ui.node("row", { key = "filter", align = "baseline" }, {
			ui.text({ ui.span("各工作流的最近一次运行", "muted") }),
			ui.node("row", { key = "filter-actions", grow = 1, justify = "end" }, {
				button("全部工作流", "filter-all", { on = state.filter ~= "attention" }),
				button("运行中 / 异常", "filter-attention", { on = state.filter == "attention" }),
			}),
		}),
		notice,
	})
end

local function overview(state: any): Node
	local watches = state_watches(state)
	local repository_nodes: { Node } = {}
	for _, watch in watches do
		local visible = state.filter ~= "attention" or watch.loading or watch.error ~= nil or watch.notification_error ~= nil
		if not visible then
			for _, group in watch_groups(watch) do
				if model.attention(group.run) then visible = true; break end
			end
		end
		if visible then table.insert(repository_nodes, repository_section(state, watch)) end
	end
	local repositories: Node
	if state.connecting and #watches == 0 then
		repositories = ui.node("skeleton", { key = "repositories", shape = "rows", rows = 8, aria = "正在连接 Gitea" })
	elseif #watches == 0 then
		repositories = ui.node("empty", {
			key = "repositories",
			title = "还没有关注仓库",
			text = "添加一个仓库后，这里会显示它的工作流状态。",
			icon = "repo",
		}, { button("添加仓库", "add-watch", { variant = "primary", icon = "plus" }) })
	elseif #repository_nodes == 0 then
		repositories = ui.node("empty", {
			key = "repositories", title = "没有运行中或异常的工作流", icon = "check",
		}, { button("查看全部工作流", "filter-all") })
	else
		repositories = ui.node("col", { key = "repositories" }, repository_nodes)
	end
	return repositories
end

local function job_rows(detail: any, jobs: { any }): { any }
	local rows: { any } = {}
	for index, job in jobs do
		local id = string_value(job.id)
		local row_id = "job:" .. id
		local selected = detail.selected_job ~= nil and string_value(detail.selected_job) == id
		local name = string_value(job.name, "任务 " .. tostring(index))
		table.insert(rows, {
			id = row_id,
			cells = {
				{ text = name, title = id },
				status_cell(job),
				{ text = string_value(job.runner_name, "—") },
				{ text = string_value(job.live_duration, model.duration(job)) },
				{ button = { text = if selected then "已选" else "选择", act = "select-job=" .. id, variant = "quiet" } },
				{ button = { text = "日志", act = "logs=" .. id, variant = "quiet", disabled = if job.status == "queued" or job.status == "waiting" then "任务尚未运行" else false } },
				{ button = { text = "浏览", act = "open-job=" .. id, variant = "quiet" } },
			},
		})
	end
	return rows
end

local function jobs_table(detail: any, jobs: { any }): Node
	local table_node = ui.table({
		{ id = "job", head = "任务", grow = 2, truncate = "middle", priority = 10 },
		{ id = "status", head = "状态", priority = 9 },
		{ id = "runner", head = "运行器", priority = 2, truncate = "middle" },
		{ id = "duration", head = "耗时", mono = true, priority = 3 },
		{ id = "select", head = "", priority = 7 },
		{ id = "logs", head = "", priority = 8 },
		{ id = "browser", head = "", priority = 9 },
	}, job_rows(detail, jobs), {
		selectable = true,
		selected = if detail.selected_job then "job:" .. string_value(detail.selected_job) else nil,
		empty = { ui.span("没有任务", "muted") },
	})
	return keyed(table_node, "jobs")
end

local function selected_job(detail: any, jobs: { any }): any?
	local selected = string_value(detail.selected_job)
	if selected == "" then
		return nil
	end
	for _, job in jobs do
		if string_value(job.id) == selected then
			return job
		end
	end
	return nil
end

local function steps_view(detail: any, jobs: { any }): Node
	local job = selected_job(detail, jobs)
	if not job then return inline_message("步骤明细", "选择一个任务查看步骤。", "muted") end
	local live = detail.live
	if not live or live.job_id ~= job.id then
		return inline_message("正在读取步骤", "等待任务详情…", "muted", "reload-live", "重新加载")
	end
	local label, tone = "正在读取", "pending"
	if live.error then label, tone = "已过期", "warning"
	elseif live.loaded then
		if L.active(live) then label, tone = "实时", "accent"
		elseif live.settled then label, tone = "已结束", "muted"
		else label, tone = "同步末尾日志", "accent" end
	end
	local heading: { Node } = {
		ui.text({ ui.span("步骤 · " .. string_value(job.name, "任务"), "strong") }),
		ui.badge(label, tone),
	}
	if live.at then table.insert(heading, ui.text({ ui.span("最近刷新 " .. (os.date("%H:%M:%S", live.at) or "—"), "muted") })) end
	table.insert(heading, ui.node("row", { key = "spacer", grow = 1 }))
	table.insert(heading, button("重新加载", "reload-live", { icon = "repeat", busy = live.loading }))
	local children: { Node } = { ui.node("row", { key = "heading", align = "baseline" }, heading) }
	if live.error then
		table.insert(children, keyed(inline_message(if live.loaded then "步骤与日志可能已过期" else "步骤读取失败", error_text(live.error, "无法读取实时步骤。"), "warning", "reload-live", "重试"), "live-error"))
	end
	if not live.loaded then
		if live.loading then table.insert(children, ui.node("skeleton", { key = "loading", shape = "rows", rows = 4, aria = "正在读取实时步骤" })) end
	elseif #live.steps == 0 then
		table.insert(children, inline_message("没有步骤", "服务端尚未返回步骤。", "muted", "reload-live", "重新加载"))
	else
		for index, step in live.steps do
			local position = index - 1
			local expanded = live.expanded[position] == true
			local step_label, step_tone = model.status(step)
			local step_children: { Node } = {
				ui.node("row", { key = "summary", align = "baseline" }, {
					button(if expanded then "收起" else "展开", "toggle-step=" .. tostring(position), { icon = if expanded then "chevron-down" else "chevron-right", on = expanded }),
					ui.text({ ui.span(string_value(step.summary, "步骤 " .. tostring(index)), "strong") }),
					ui.node("row", { key = "spacer", grow = 1 }),
					ui.badge(step_label, step_tone),
					ui.text({ ui.span(string_value(step.duration, "—"), "mono") }),
				}),
			}
			if expanded then
				local log = live.logs[position]
				if log and log.truncated then
					table.insert(step_children, ui.text({ ui.span("日志已截断 · 仅保留最近 128 KiB / 2000 行", "warning") }))
				end
				local text = L.text(live, position)
				if text ~= "" then
					table.insert(step_children, ui.node("scroll", { key = "log", max = { h = "16lines" }, variant = "bar", bar = "auto" }, { ui.ansi(text) }))
				else
					table.insert(step_children, ui.text({ ui.span(if live.error then "日志读取失败，可重新加载。" elseif live.loading or live.refresh_pending or not live.settled and live.done then "正在读取日志…" elseif model.active(step) then "等待日志…" else "暂无日志", "muted") }))
				end
			end
			table.insert(children, ui.node("col", { key = "step:" .. tostring(position) }, step_children))
		end
	end
	return ui.node("col", { key = "steps:" .. string_value(job.id) }, children)
end

local function history_rows(history: { any }, page: number, size: number): { any }
	local rows: { any } = {}
	local first = (page - 1) * size + 1
	local last = math.min(#history, first + size - 1)
	for index = first, last do
		local run = history[index]
		local id = run_id(run)
		table.insert(rows, {
			id = "run:" .. id,
			cells = {
				{ text = "#" .. string_value(run.run_number, id) },
				status_cell(run),
				{ text = string_value(run.display_title, "—") },
				{ text = string_value(run.head_branch, "—") },
				{ text = model.duration(run) },
				{ text = model.clock(run.started_at) },
				{ button = { text = "选择", act = "select-run=" .. id, variant = "quiet" } },
				{ button = { text = "浏览", act = "open-run-browser=" .. id, variant = "quiet" } },
			},
		})
	end
	return rows
end

local function history_view(detail: any): Node
	local history = if type(detail.history) == "table" then detail.history else {}
	local size = 15
	local total_pages = math.max(1, math.ceil(#history / size))
	local page = math.clamp(math.floor(tonumber(detail.history_page) or 1), 1, total_pages)
	local children: { Node } = {}
	if detail.loading and #history == 0 then
		table.insert(children, ui.node("skeleton", { key = "history", shape = "rows", rows = 7, aria = "正在读取运行历史" }))
	elseif detail.error and #history == 0 then
		table.insert(children, inline_message("历史读取失败", error_text(detail.error, "无法读取运行历史。"), "error", "refresh", "重试"))
	elseif #history == 0 then
		table.insert(children, inline_message("没有运行历史", "此工作流还没有运行记录。", "muted"))
	else
		if detail.loading or detail.error then
			table.insert(children, inline_message("历史数据可能已过期", error_text(detail.error, "刷新中，保留上次历史"), if detail.error then "warning" else "accent", if detail.error then "refresh" else nil, if detail.error then "重试" else nil))
		end
		local first = (page - 1) * size + 1
		local last = math.min(#history, first + size - 1)
		local cursor = history[math.clamp(math.floor(tonumber(detail.history_selected) or first), first, last)]
		local table_node = ui.table({
			{ id = "run", head = "运行", mono = true, priority = 2 },
			{ id = "status", head = "状态", priority = 9 },
			{ id = "title", head = "标题", grow = 2, truncate = "middle", priority = 10 },
			{ id = "branch", head = "分支", mono = true, priority = 1, truncate = "middle" },
			{ id = "duration", head = "耗时", mono = true, priority = 2 },
			{ id = "started", head = "开始时间", mono = true, priority = 4 },
			{ id = "select", head = "", priority = 7 },
			{ id = "browser", head = "", priority = 8 },
		}, history_rows(history, page, size), {
			selectable = true,
			selected = if cursor then "run:" .. run_id(cursor) else nil,
			empty = { ui.span("没有运行历史", "muted") },
		})
		table.insert(children, keyed(table_node, "history"))
		table.insert(children, ui.node("row", { key = "history-paging", align = "baseline" }, {
			ui.text({ ui.span("第 " .. tostring(page) .. " / " .. tostring(total_pages) .. " 页", "muted") }),
			ui.node("row", { key = "history-buttons", grow = 1, justify = "end" }, {
				button("上一页", "history-prev", { disabled = page <= 1 }),
				button("下一页", "history-next", { disabled = page >= total_pages or detail.loading, busy = detail.loading }),
			}),
		}))
	end
	return ui.node("col", { key = "history-body" }, children)
end

local function jobs_view(detail: any): Node
	local jobs = if type(detail.jobs) == "table" then detail.jobs else {}
	local children: { Node } = {}
	if detail.loading and #jobs == 0 then
		table.insert(children, ui.node("skeleton", { key = "jobs", shape = "rows", rows = 6, aria = "正在读取任务" }))
	elseif detail.error and #jobs == 0 then
		table.insert(children, inline_message("任务读取失败", error_text(detail.error, "无法读取任务。"), "error", "reload-jobs", "重试"))
	elseif #jobs == 0 then
		table.insert(children, inline_message("没有任务", "这次运行没有可显示的任务。", "muted"))
	else
		if detail.loading or detail.error then
			table.insert(children, inline_message("任务数据可能已过期", error_text(detail.error, "刷新中，保留上次任务"), if detail.error then "warning" else "accent", if detail.error then "reload-jobs" else nil, if detail.error then "重试" else nil))
		end
		table.insert(children, jobs_table(detail, jobs))
		table.insert(children, ui.node("col", { key = "steps" }, { steps_view(detail, jobs) }))
	end
	return ui.node("col", { key = "jobs-body" }, children)
end

local function detail_view(state: any): Node
	local detail = state.detail
	if not detail then
		return inline_message("未选择工作流", "从左侧选择一个工作流查看运行详情。", "muted")
	end
	local watch = find_watch(state, detail.watch_id)
	local repo = string_value(watch and watch.repo, "仓库")
	local branch = string_value(watch and watch.branch, "—")
	local run = detail.run
	local title = string_value(detail.name, string_value(detail.workflow, "工作流"))
	local heading: { Node } = {
		button("返回", "back", { icon = "arrow-left", keys = { "esc" } }),
		ui.text({ ui.span(title, "title"), ui.span("  " .. repo .. " · " .. branch, "muted") }),
		ui.node("row", { key = "spacer", grow = 1 }),
		button("仓库", "open-repo=" .. string_value(detail.watch_id), { icon = "repo" }),
	}
	if run then
		table.insert(heading, button("浏览运行", "open-browser", { icon = "external-link" }))
	end
	local children: { Node } = {
		ui.node("row", { key = "detail-heading", align = "baseline" }, heading),
	}
	if run then
		local run_label, run_tone = model.status(run)
		table.insert(children, ui.node("row", { key = "run-summary", align = "baseline" }, {
			ui.text({ ui.span("运行 #" .. string_value(run.run_number, run_id(run)), "mono"), ui.span("  " .. string_value(run.display_title, "—"), "muted") }),
			ui.node("row", { key = "run-summary-right", grow = 1, justify = "end" }, {
			ui.badge(run_label, run_tone),
			ui.text({ ui.span("耗时 " .. model.duration(run), "mono") }),
		}),
		}))
		table.insert(children, ui.text(recent_start(run, os.time()).text))
	else
		table.insert(children, inline_message("尚未运行", "此工作流在当前分支没有运行记录。", "muted"))
	end
	table.insert(children, ui.node("row", { key = "detail-tabs" }, {
		button("任务", "detail-jobs", { on = detail.tab ~= "history" }),
		button("历史", "detail-history", { on = detail.tab == "history" }),
	}))
	if detail.tab == "history" then
		table.insert(children, history_view(detail))
	else
		table.insert(children, jobs_view(detail))
	end
	return ui.node("col", { key = "detail" }, children)
end

local function log_layer(log: any): Node
	local title = string_value(log.title, "任务日志")
	local body: { Node } = {
		ui.node("row", { key = "log-actions", align = "baseline" }, {
			button("重新加载", "reload-log", { icon = "repeat", busy = log.loading }),
			button("加载更多", "more-log", { icon = "chevron-up", disabled = not log.truncated or log.loading }),
			button("复制", "copy-log", { icon = "copy", disabled = log.text == nil }),
			button("浏览", "open-browser", { icon = "external-link", disabled = log.job == nil }),
			ui.node("row", { key = "log-spacer", grow = 1 }),
			button("关闭", "close-log", { icon = "close" }),
		}),
	}
	if log.loading and log.text == nil then
		table.insert(body, ui.node("skeleton", { key = "log-content", shape = "block", min = { h = "12lines" }, aria = "正在读取日志" }))
	elseif log.error and log.text == nil then
		table.insert(body, inline_message("日志读取失败", error_text(log.error, "日志不可用。"), "error", "reload-log", "重试"))
	elseif log.text ~= nil then
		if log.error then
			table.insert(body, inline_message("日志可能已过期", error_text(log.error, "刷新失败，保留上次日志"), "warning", "reload-log", "重试"))
		elseif log.loading then
			table.insert(body, ui.node("row", { key = "log-loading", tone = "accent" }, {
				ui.node("spinner", { key = "spinner", style = "dots" }),
				ui.text({ ui.span("正在刷新日志…", "muted") }),
			}))
		end
		local metadata = tostring(log.bytes or 0) .. " bytes"
		if log.truncated then
			metadata ..= " · 仅显示最近内容"
		end
		table.insert(body, ui.text({ ui.span(metadata, "muted") }))
		table.insert(body, ui.node("scroll", { key = "log-content", max = { h = "26lines" }, variant = "bar", bar = "auto" }, { ui.ansi(string_value(log.text)) }))
	elseif not log.loading then
		table.insert(body, inline_message("没有日志", "服务端没有返回日志内容。", "muted", "reload-log", "重新加载"))
	end
	return ui.node("overlay", {
		key = "log",
		anchor = "bottom",
		side = "bottom",
		size = 0.72,
		variant = "inset",
		modal = true,
		head = title,
		icon = "terminal",
		aria = "任务日志",
	}, { ui.node("col", { key = "body" }, body) })
end

local function input_field(layer: any, name: string, label: string, placeholder: string?, hint: string?): { Node }
	local fields: { Node } = {}
	local value = string_value(layer.fields and layer.fields[name])
	table.insert(fields, ui.text({ ui.span(label, "strong") }))
	table.insert(fields, ui.node("input", {
		key = name,
		text = value,
		cursor = layer.cursors and layer.cursors[name],
		placeholder = placeholder,
		aria = label,
		variant = "field",
	}))
	if hint and hint ~= "" then
		table.insert(fields, ui.text({ ui.span(hint, "muted") }))
	end
	return fields
end

local function layer_body(layer: any, children: { Node }): Node
	if layer.error then
		table.insert(children, 1, ui.text({ ui.span(error_text(layer.error, "操作失败。"), "error") }))
	end
	return ui.node("col", { key = "body" }, children)
end

local function result_full_name(result: any): string
	return string_value(result.full_name, "")
end

local function repo_results(layer: any): Node?
	local results = if type(layer.results) == "table" then layer.results else {}
	if #results == 0 then
		if layer.page and layer.page > 1 then
			return inline_message("没有更多仓库", "没有更多搜索结果。", "muted")
		end
		return nil
	end
	local rows: { any } = {}
	for _, result in results do
		local full_name = result_full_name(result)
		if full_name ~= "" then
			table.insert(rows, {
				id = "repo:" .. full_name,
				cells = {
					{ text = full_name },
					{ text = string_value(result.description, "—") },
					{ text = string_value(result.default_branch, "—") },
					{ button = { text = "选择", act = "choose-repo=" .. full_name, variant = "quiet" } },
				},
			})
		end
	end
	local table_node = ui.table({
		{ id = "repo", head = "仓库", grow = 2, truncate = "middle", priority = 10 },
		{ id = "description", head = "描述", priority = 2, truncate = "middle" },
		{ id = "branch", head = "默认分支", mono = true, priority = 1 },
		{ id = "choose", head = "", priority = 0 },
	}, rows, {
		selectable = true,
		selected = if layer.selected then "repo:" .. string_value(layer.selected) else nil,
		empty = { ui.span("没有搜索结果", "muted") },
	})
	return keyed(table_node, "results")
	end

local function dialog_layer(layer: any, state: any): Node
	local kind = string_value(layer.kind)
	local children: { Node } = {}
	local head = "设置"
	local icon = "settings"
	if kind == "settings" then
		head = "Gitea 设置"
		for _, field in {
			{ "base_url", "服务地址", "https://gitea.example", "支持 http(s) 地址，可包含路径。" },
			{ "token_file", "令牌文件", "可选", "留空则使用环境变量或 Git 凭据助手。" },
			{ "cookie_file", "网页登录会话文件", "可选，Netscape Cookie 文件路径", "可选用于 Token / 2FA；仅保存路径，不保存 Cookie 内容。" },
		} do
			for _, node in input_field(layer, field[1], field[2], field[3], field[4]) do
				table.insert(children, node)
			end
		end
		table.insert(children, ui.node("row", { key = "actions", justify = "end" }, {
			button("取消", "close-layer"),
			button("保存设置", "save-settings", { variant = "primary", busy = layer.loading }),
		}))
	elseif kind == "add" then
		head = "添加关注仓库"
		icon = "plus"
		for _, field in {
			{ "query", "搜索仓库", "owner/repo 或关键字", "搜索结果来自当前 Gitea 实例。" },
		} do
			for _, node in input_field(layer, field[1], field[2], field[3], field[4]) do
				table.insert(children, node)
			end
		end
		table.insert(children, ui.node("row", { key = "search-actions", align = "baseline" }, {
			button("搜索", "search-repos", { icon = "search", variant = "primary", busy = layer.loading }),
			button("上一页", "search-prev", { disabled = (tonumber(layer.page) or 1) <= 1 or layer.loading }),
			button("下一页", "search-next", { disabled = not layer.more or layer.loading }),
		}))
		local results = repo_results(layer)
		if results then
			table.insert(children, results)
		end
		for _, field in {
			{ "repo", "仓库", "owner/repo", "可以直接输入仓库全名，也可以先从搜索结果选择。" },
			{ "branch", "分支", "默认分支", "只读取这个分支的工作流。" },
		} do
			for _, node in input_field(layer, field[1], field[2], field[3], field[4]) do
				table.insert(children, node)
			end
		end
		table.insert(children, ui.node("row", { key = "actions", justify = "end" }, {
			button("取消", "close-layer"),
			button("保存关注", "save-watch", { variant = "primary", busy = layer.loading }),
		}))
	elseif kind == "watch" then
		head = "编辑关注仓库"
		icon = "edit"
		local watch = find_watch(state, layer.watch_id)
		if watch then
			table.insert(children, ui.text({ ui.span(string_value(watch.repo), "strong"), ui.span("  " .. string_value(watch.branch), "muted") }))
		end
		for _, node in input_field(layer, "branch", "分支", "默认分支", "只读取这个分支的工作流。") do
			table.insert(children, node)
		end
		table.insert(children, ui.node("row", { key = "actions", justify = "end" }, {
			button("取消", "close-layer"),
			button("保存分支", "save-watch", { variant = "primary", busy = layer.loading }),
		}))
	elseif kind == "remove" then
		head = "移除关注仓库"
		icon = "trash"
		local watch = find_watch(state, layer.watch_id)
		local repo = string_value(watch and watch.repo, "此仓库")
		table.insert(children, ui.node("empty", {
			key = "confirm",
			icon = "trash",
			title = "移除 " .. repo .. "？",
			text = "这只会移除本地关注配置，不会修改 Gitea。",
			tone = "warning",
		}, {}))
		table.insert(children, ui.node("row", { key = "actions", justify = "end" }, {
			button("取消", "close-layer"),
			button("确认移除", "confirm-remove", { variant = "danger", busy = layer.loading }),
		}))
	else
		return inline_message("未知设置层", "无法显示此设置。", "error", "close-layer", "关闭")
	end
	return ui.node("overlay", {
		key = "dialog",
		anchor = "center",
		size = "md",
		modal = true,
		head = head,
		icon = icon,
		aria = head,
	}, { layer_body(layer, children) })
end

local function dock(): Node
	return ui.node("status", { key = "hints", aria = "键盘提示" }, {
		ui.node("seg", {
			key = "keys",
			spans = {
				ui.span("j/k ↑↓ 选择", "key"),
				ui.span("  Enter 查看详情", "muted"),
				ui.span("  h 运行历史", "muted"),
				ui.span("  l 任务日志", "muted"),
				ui.span("  o 浏览器", "muted"),
				ui.span("  r 刷新", "muted"),
				ui.span("  a 添加", "muted"),
				ui.span("  s 设置", "muted"),
				ui.span("  Esc 返回/关闭", "muted"),
			},
			priority = 1,
		}),
	})
end

function M.build(state: any, cx: any): BlockView
	local main_children: { Node } = { header(state) }
	local wide = (tonumber(cx and cx.cols) or 0) >= 130
	if state.mode == "detail" and state.detail then
		if wide then
			table.insert(main_children, ui.node("split", {
				key = "master-detail",
				sizes = { 0.42, 0.58 },
				min = { "36ch", "44ch" },
				grow = 1,
			}, { overview(state), detail_view(state) }))
		else
			table.insert(main_children, detail_view(state))
		end
	else
		table.insert(main_children, overview(state))
	end
	local view: BlockView = {
		main = ui.node("col", { key = "main" }, main_children),
		dock = dock(),
	}
	if state.log then
		view.layer = ui.col({ log_layer(state.log) })
	elseif state.layer then
		view.layer = ui.col({ dialog_layer(state.layer, state) })
	end
	return view
end

return M

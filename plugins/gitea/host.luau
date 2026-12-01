--!strict
local api = require("./lib/gitea")
local model = require("./lib/model")
local input = require("./lib/input")
local view = require("./lib/view")
local L = require("./lib/live")
local notifier = require("./lib/notify").new(tern.kv)

local running: { [number]: any } = {}
local refresh_all, connect, load_jobs, load_live, handle_action

local function retire(state: any)
	if running[state.cx.pane] == state then running[state.cx.pane] = nil end
	state.epoch += 1
	if state.timer then state.timer:cancel(); state.timer = nil end
end

local function alive(state: any): boolean
	if running[state.cx.pane] ~= state then return false end
	for _, pane in tern.pane.list() do if pane.pane == state.cx.pane then return true end end
	retire(state)
	return false
end

local function render(state: any)
	if alive(state) then state.cx:render() end
end

local function find_watch(state: any, id: string?): any?
	for _, watch in state.watches do if watch.id == id then return watch end end
	return nil
end

local function find_group(state: any, id: string?): any?
	for _, watch in state.watches do
		for _, group in watch.groups do if group.id == id then return group end end
	end
	return nil
end

local function find_job(state: any, id: number?): (any?, number?)
	if state.detail then
		for index, job in state.detail.jobs do if job.id == id then return job, index end end
	end
	return nil, nil
end

local function group_visible(state: any, group: any): boolean
	if state.filter ~= "attention" then return true end
	return model.attention(group.run)
end

local function first_visible(state: any): string?
	for _, watch in state.watches do
		for _, group in watch.groups do
			if group_visible(state, group) then return group.id end
		end
	end
	return nil
end

local function ensure_selection(state: any)
	local group = find_group(state, state.selected)
	if group and group_visible(state, group) then return end
	state.selected = first_visible(state)
end

local function clear_focus(state: any)
	state.cx:frame({ { "focus", tern.json.null } })
end

local function live_visible(state: any, detail: any): boolean
	return state.mode == "detail" and state.detail == detail and detail.tab ~= "history" and not state.layer and not state.log
end

local function invalidate_live(detail: any)
	detail.live_epoch = (detail.live_epoch or 0) + 1
	if detail.live then detail.live.settled, detail.live.refresh_pending = false, true end
end

local function select_job(state: any, id: number?)
	local detail = state.detail
	if not detail then return end
	local changed = detail.selected_job ~= id
	if changed then invalidate_live(detail) end
	detail.selected_job = id
	detail.live_by_job = detail.live_by_job or {}
	if id then
		if not detail.live_by_job[id] then detail.live_by_job[id] = L.new(id) end
		detail.live = detail.live_by_job[id]
		if changed then detail.live.settled, detail.live.refresh_pending = false, true end
	else detail.live = nil end
	load_live(state, detail)
end

local function detail_tab(state: any, tab: string)
	local detail = state.detail
	if not detail then return end
	if detail.tab ~= tab then invalidate_live(detail); detail.tab = tab end
	if tab == "jobs" then load_live(state, detail) end
end

local function retry_live(state: any)
	if state.client then api.reset_web(state.client) end
	if not state.detail then return end
	invalidate_live(state.detail)
	if state.detail.live then state.detail.live.next_request = 0 end
	load_live(state, state.detail)
end

local function focus_input(state: any)
	local layer = state.layer
	if not layer or not layer.focus then return end
	tern.timer(0, function()
		if alive(state) and state.layer == layer then state.cx:frame({ { "focus", "layer.dialog.body." .. layer.focus } }) end
	end)
end

local function default_config(): any
	return { base_url = tern.getenv("GITEA_URL") or "http://127.0.0.1:3000", token_file = "", cookie_file = "", watches = {} }
end

local function read_config(): (any?, string?)
	local ok, stored = pcall(tern.kv.get, "config")
	if not ok then return nil, "无法读取插件配置；请检查插件数据目录中的 kv.json" end
	if stored == nil then return default_config(), nil end
	if type(stored) ~= "table" or type(stored.base_url) ~= "string" or type(stored.watches) ~= "table" then return nil, "插件配置格式不正确，未覆盖原文件" end
	local url, err = api.validate_url(stored.base_url)
	if not url then return nil, err end
	local config = { base_url = url, token_file = model.trim(stored.token_file), cookie_file = model.trim(stored.cookie_file), watches = {} }
	local seen = {}
	for _, watch in stored.watches do
		if type(watch) ~= "table" or type(watch.repo) ~= "string" or type(watch.branch) ~= "string" or watch.branch == "" then return nil, "关注仓库配置无效，未覆盖原文件" end
		local id = watch.repo .. "@" .. watch.branch
		if not seen[id] then
			seen[id] = true
			table.insert(config.watches, { id = id, repo = watch.repo, branch = watch.branch })
		end
	end
	return config, nil
end

local function serial_config(config: any): any
	local watches = {}
	for _, watch in config.watches do table.insert(watches, { repo = watch.repo, branch = watch.branch }) end
	return { base_url = config.base_url, token_file = config.token_file or "", cookie_file = config.cookie_file or "", watches = tern.json.array(watches) }
end

local function adopt_config(state: any, config: any)
	local same_server = state.config.base_url == config.base_url and state.config.token_file == config.token_file and state.config.cookie_file == config.cookie_file
	local previous_detail, previous_mode, previous_selected = state.detail, state.mode, state.selected
	local old = {}
	for _, watch in state.watches do old[watch.id] = watch end
	state.epoch += 1
	state.watches = {}
	for _, entry in config.watches do
		local watch = if same_server then old[entry.id] else nil
		if not watch then watch = { id = entry.id, repo = entry.repo, branch = entry.branch, workflows = {}, runs = {}, groups = {}, complete = false } end
		watch.loading = false
		table.insert(state.watches, watch)
	end
	state.config = config
	state.signature = tern.json.encode(serial_config(config))
	state.log, state.detail, state.selected = nil, nil, nil
	state.mode, state.refreshing = "overview", false
	if same_server then
		if previous_selected and find_group(state, previous_selected) then state.selected = previous_selected end
		local watch = if previous_detail then find_watch(state, previous_detail.watch_id) else nil
		if previous_mode == "detail" and previous_detail and watch then
			previous_detail.history = model.history(watch, previous_detail.workflow)
			previous_detail.history_page = math.clamp(previous_detail.history_page or 1, 1, math.max(1, math.ceil(#previous_detail.history / 15)))
			invalidate_live(previous_detail)
			previous_detail.loading = false
			state.detail, state.mode = previous_detail, "detail"
		end
	end
	if not same_server then state.client = nil end
	if state.client then refresh_all(state) else connect(state) end
end

local function persist(state: any, config: any): boolean
	local serialized = serial_config(config)
	local signature = tern.json.encode(serialized)
	local ok = pcall(tern.kv.set, "config", serialized)
	if not ok then
		if state.layer then state.layer.error = "保存失败；原配置未被覆盖，请检查插件数据目录" end
		state.config_error = "无法保存插件配置"
		return false
	end
	state.config_error = nil
	state.layer = nil
	clear_focus(state)
	if signature == state.signature then return true end
	adopt_config(state, config)
	return true
end

local function copy_config(state: any): any
	local config = { base_url = state.config.base_url, token_file = state.config.token_file, cookie_file = state.config.cookie_file or "", watches = {} }
	for _, watch in state.config.watches do table.insert(config.watches, { id = watch.id, repo = watch.repo, branch = watch.branch }) end
	return config
end

local function rebuild(state: any, watch: any)
	watch.groups = model.groups(watch)
	if state.restore_selected then
		local group = find_group(state, state.restore_selected)
		if group and group_visible(state, group) then
			state.selected, state.restore_selected = state.restore_selected, nil
		end
	end
	ensure_selection(state)
	local detail = state.detail
	if detail and detail.watch_id == watch.id then
		if not find_group(state, watch.id .. ":" .. detail.workflow) then
			state.log, state.detail, state.mode = nil, nil, "overview"
			return
		end
		detail.history = model.history(watch, detail.workflow)
		detail.history_page = math.clamp(detail.history_page, 1, math.max(1, math.ceil(#detail.history / 15)))
		for _, run in watch.runs do
			if run.id == detail.run.id then
				local changed = model.active(detail.run) or model.active(run)
				detail.run = run
				if changed and not detail.loading then load_jobs(state, detail) end
				break
			end
		end
	end
end

local function refresh_watch(state: any, watch: any, done: () -> ())
	if watch.loading then done(); return end
	watch.loading, watch.scan_count, watch.scan_total = true, 0, nil
	local epoch, client = state.epoch, state.client
	local incoming, received, pages = {}, {}, {}
	local watermark = if watch.complete and watch.runs[1] then watch.runs[1].id else nil
	local workflow_error: string? = nil
	local active_error: string? = nil
	local function valid(): boolean return alive(state) and state.epoch == epoch and state.client == client and find_watch(state, watch.id) == watch end
	local function finish(fatal: string?)
		if not valid() then return end
		watch.loading = false
		if fatal then
			watch.error = fatal
		else
			watch.runs = model.merge(watch.runs, incoming)
			watch.active = false
			for _, run in watch.runs do if model.active(run) then watch.active = true; break end end
			watch.complete = true
			watch.at = os.time()
			watch.error = active_error or workflow_error
			rebuild(state, watch)
			if not active_error and not workflow_error then
				watch.notification_error = notifier.observe(state.cx, client.base_url, watch)
			end
		end
		render(state)
		done()
	end
	local failure_page
	failure_page = function(page: number)
		-- Old reruns keep their ID and need not appear on the newest runs page.
		-- Scan failures only, rather than re-reading the entire successful history.
		if not watch.complete then finish(nil); return end
		api.runs(client, watch.repo, watch.branch, page, function(result: any, err: string?)
			if not valid() then return end
			if not result then finish(err or "无法检查构建失败"); return end
			local items = result.items
			local fingerprint = if #items > 0 then "failed:" .. tostring(items[1].id) .. ":" .. tostring(items[#items].id) else "failed:empty"
			if #items > 0 and pages[fingerprint] then finish("服务端重复返回同一失败页，已停止扫描"); return end
			pages[fingerprint] = true
			for _, raw in items do
				local run = model.run(raw)
				if run and run.head_branch == watch.branch then table.insert(incoming, run) end
			end
			if result.more then failure_page(page + 1) else finish(nil) end
		end, "failure")
	end
	local function refresh_active()
		local pending, selected = {}, {}
		local function enqueue(run: any)
			if not received[run.id] and not selected[run.id] then
				selected[run.id] = true
				table.insert(pending, run.id)
			end
		end
		for _, run in watch.runs do if model.active(run) then enqueue(run) end end
		-- A rerun keeps its API ID. Track each workflow's latest run even after
		-- it ended and a newer run in another workflow moved the list watermark.
		for _, group in watch.groups do if group.run then enqueue(group.run) end end
		local next_index, inflight, ended = 1, 0, 0
		local pump
		pump = function()
			if not valid() then return end
			if ended == #pending then failure_page(1); return end
			while inflight < 3 and next_index <= #pending do
				local id = pending[next_index]
				next_index += 1
				inflight += 1
				api.run(client, watch.repo, id, function(raw: any, err: string?)
					if not valid() then return end
					local run = if raw then model.run(raw) else nil
					if run then table.insert(incoming, run) else active_error = err or "无法更新工作流运行" end
					inflight -= 1
					ended += 1
					pump()
				end)
			end
		end
		pump()
	end
	local read_page
	read_page = function(page: number)
		api.runs(client, watch.repo, watch.branch, page, function(result: any, err: string?)
			if not valid() then return end
			if not result then finish(err or "无法读取运行记录"); return end
			local items, known = result.items, false
			local fingerprint = if #items > 0 then tostring(items[1].id) .. ":" .. tostring(items[#items].id) else "empty"
			if #items > 0 and pages[fingerprint] then finish("服务端重复返回同一页，已停止扫描"); return end
			pages[fingerprint] = true
			for _, raw in items do
				local run = model.run(raw)
				if run and run.head_branch == watch.branch and not received[run.id] then
					received[run.id] = true
					table.insert(incoming, run)
					if watermark and run.id <= watermark then known = true end
				end
			end
			watch.scan_count += #items
			watch.scan_total = result.total
			render(state)
			if result.more and not known then read_page(page + 1) else refresh_active() end
		end)
	end
	api.workflows(client, watch.repo, function(workflows: any, err: string?)
		if not valid() then return end
		if workflows then watch.workflows = workflows
		else workflow_error = err or "无法读取工作流列表" end
		read_page(1)
	end)
end

refresh_all = function(state: any)
	if state.refreshing or not state.client then return end
	state.refreshing, state.last_refresh = true, tern.now()
	local epoch = state.epoch
	local next_index, inflight, ended = 1, 0, 0
	local pump
	pump = function()
		if not alive(state) or state.epoch ~= epoch then return end
		if ended == #state.watches then state.refreshing = false; render(state); return end
		while inflight < 3 and next_index <= #state.watches do
			local watch = state.watches[next_index]
			next_index += 1
			inflight += 1
			refresh_watch(state, watch, function()
				inflight -= 1
				ended += 1
				pump()
			end)
		end
	end
	pump()
end

connect = function(state: any)
	if state.connecting then return end
	state.connecting, state.connection_error, state.last_refresh = true, nil, tern.now()
	local epoch = state.epoch
	api.connect(state.config, function(client: any, err: string?)
		if not alive(state) or epoch ~= state.epoch then return end
		state.connecting = false
		state.client = client
		state.connection_error = if client then nil else err or "连接失败"
		if client then refresh_all(state) end
		render(state)
	end)
end

load_live = function(state: any, detail: any)
	local client, live = state.client, detail.live
	if not client or not live or not live_visible(state, detail) or live.loading then return end
	local now = tern.now()
	if now < (live.next_request or 0) then return end
	if live.loaded and not L.active(live) and live.settled and not live.refresh_pending then return end
	local watch = find_watch(state, detail.watch_id)
	local job, index = find_job(state, detail.selected_job)
	if not watch or not job or not index or live.job_id ~= job.id then return end
	local epoch, generation, run_id = state.epoch, detail.live_epoch or 0, detail.run.id
	live.request_id += 1
	local request_id = live.request_id
	local cursors = L.cursors(live)
	local requested = {}
	for _, cursor in cursors do requested[cursor.step] = cursor.cursor end
	local was_done = live.loaded and live.done
	live.loading, live.refresh_pending, live.last_request = true, false, now
	api.job_view(client, watch.repo, detail.run, job, index, cursors, function(response: any, err: string?)
		-- Release only this request's lock even when its view has been retired.
		if live.request_id ~= request_id then return end
		live.loading = false
		if not alive(state) or state.epoch ~= epoch or state.client ~= client or state.detail ~= detail
			or detail.run.id ~= run_id or detail.live ~= live or detail.selected_job ~= job.id
			or (detail.live_epoch or 0) ~= generation or not live_visible(state, detail) then return end
		if not response then
			live.error = err or "无法读取实时步骤"
			live.next_request = tern.now() + 5000
			live.settled = false
		else
			L.apply(live, response, os.time())
			-- A terminal response must be followed by a stable cursor round for all
			-- currently expanded steps, including steps auto-expanded by L.apply.
			local stable = was_done
			for _, cursor in L.cursors(live) do
				if requested[cursor.step] ~= cursor.cursor then stable = false; break end
			end
			live.settled = live.done and stable and not live.refresh_pending
			live.next_request = live.last_request + 1000
			local run = response.state.run
			detail.run.status, detail.run.conclusion = run.status, ""
			-- Web job IDs are not API job IDs. Use the same 1-based position
			-- as job_url/job_view and keep every API identity intact.
			for position, listed in detail.jobs do
				local listed_index = listed.index
				local web_position = if type(listed_index) == "number" and listed_index >= 1 and listed_index % 1 == 0 then listed_index else position
				local web_job = run.jobs[web_position]
				if web_job then
					listed.status, listed.conclusion = web_job.status, ""
					listed.live_duration = web_job.duration
				end
			end
		end
		render(state)
	end)
end

load_jobs = function(state: any, detail: any)
	if not state.client or detail.loading then return end
	detail.loading, detail.error = true, nil
	local epoch, client = state.epoch, state.client
	local watch = find_watch(state, detail.watch_id)
	if not watch then detail.loading = false; return end
	api.jobs(client, watch.repo, detail.run.id, function(jobs: any, err: string?)
		if not alive(state) or state.epoch ~= epoch or state.client ~= client or state.detail ~= detail then return end
		detail.loading = false
		if not jobs then detail.error = err or "无法读取任务"; render(state); return end
		detail.jobs = jobs
		local selected = false
		for _, job in jobs do if job.id == detail.selected_job then selected = true end end
		local id = detail.selected_job
		if not selected then
			id = if jobs[1] then jobs[1].id else nil
			for _, job in jobs do if model.active(job) then id = job.id; break end end
			for _, job in jobs do local _, tone = model.status(job); if tone == "error" then id = job.id; break end end
		end
		select_job(state, id)
		render(state)
	end)
end

local function show_run(state: any, group: any, run: any, tab: string?)
	local watch = find_watch(state, group.watch_id)
	if not watch or not run then return end
	state.selected, state.mode, state.restore_selected = group.id, "detail", nil
	local old = state.detail
	if old and old.watch_id == watch.id and old.run.id == run.id then detail_tab(state, tab or "jobs"); return end
	state.detail = { watch_id = watch.id, workflow = group.workflow, name = group.name, run = run, jobs = {}, selected_job = nil, live_by_job = {}, live_epoch = 0, loading = false, error = nil, tab = tab or "jobs", history_page = 1, history_selected = 1, history = model.history(watch, group.workflow) }
	load_jobs(state, state.detail)
end

local function open_layer(state: any, kind: string, fields: any, focus: string?, extra: any?)
	if state.detail then invalidate_live(state.detail) end
	state.log = nil
	state.layer = { kind = kind, fields = fields, cursors = {}, focus = focus, results = {}, page = 1, more = false, loading = false }
	for name, text in fields do state.layer.cursors[name] = input.len(text) end
	for name, value in extra or {} do state.layer[name] = value end
	focus_input(state)
end

local function search_repos(state: any, page: number)
	local layer, client = state.layer, state.client
	if not layer or layer.kind ~= "add" or layer.loading then return end
	if not client then layer.error = state.connection_error or "尚未连接，请先检查连接设置"; return end
	layer.loading, layer.error = true, nil
	layer.search_epoch = (layer.search_epoch or 0) + 1
	local generation = layer.search_epoch
	api.search(client, model.trim(layer.fields.query), page, function(result: any, err: string?)
		if not alive(state) or state.layer ~= layer or layer.search_epoch ~= generation or state.client ~= client then return end
		layer.loading = false
		if result then layer.results, layer.more, layer.page = result.data, result.more, page
		else layer.error = err or "搜索失败" end
		render(state)
	end)
end

local function save_watch(state: any)
	local layer, client = state.layer, state.client
	if not layer or layer.loading then return end
	if not client then layer.error = state.connection_error or "尚未连接 Gitea，请检查连接设置"; return end
	local old = find_watch(state, layer.watch_id)
	local repo = if old then old.repo else model.trim(layer.fields.repo)
	if repo == "" then layer.error = "请选择仓库或输入 owner/repo"; return end
	layer.loading, layer.error = true, nil
	api.repo(client, repo, function(metadata: any, err: string?)
		if not alive(state) or state.layer ~= layer or state.client ~= client then return end
		if not metadata then layer.loading, layer.error = false, err or "仓库不可用"; render(state); return end
		local branch = model.trim(layer.fields.branch)
		if branch == "" then branch = model.trim(metadata.default_branch) end
		if branch == "" then layer.loading, layer.error = false, "仓库没有可关注的分支"; render(state); return end
		local full_name = metadata.full_name
		api.branch(client, full_name, branch, function(found: any, branch_err: string?)
			if not alive(state) or state.layer ~= layer or state.client ~= client then return end
			layer.loading = false
			if not found then layer.error = branch_err or "分支不存在或无权访问"; render(state); return end
			local id = full_name .. "@" .. branch
			for _, watch in state.config.watches do
				if watch.id == id and watch.id ~= layer.watch_id then layer.error = "已关注这个仓库和分支"; render(state); return end
			end
			local config, replaced = copy_config(state), false
			for index, watch in config.watches do
				if watch.id == layer.watch_id then config.watches[index] = { id = id, repo = full_name, branch = branch }; replaced = true end
			end
			if not replaced then table.insert(config.watches, { id = id, repo = full_name, branch = branch }) end
			persist(state, config)
			render(state)
		end)
	end)
end

local function load_log(state: any, limit: number?)
	local log, client = state.log, state.client
	if not log or not client or log.loading then return end
	local watch = find_watch(state, log.watch_id)
	if not watch then return end
	log.loading, log.error = true, nil
	log.limit = math.clamp(limit or log.limit or 131072, 131072, 2097152)
	api.logs(client, watch.repo, log.job.id, log.limit, function(result: any, err: string?)
		if not alive(state) or state.log ~= log or state.client ~= client then return end
		log.loading = false
		if result then log.text, log.truncated, log.bytes = result.text, result.truncated, result.bytes
		else log.error = err or "日志尚未生成或已过期" end
		render(state)
	end)
end

local function browser(state: any, job_id: number?)
	if not state.client then return end
	local detail = state.detail
	if state.log and detail then job_id = state.log.job.id end
	if detail then
		local watch = find_watch(state, detail.watch_id)
		if not watch then return end
		if job_id then
			local job, index = find_job(state, job_id)
			if job and index then state.cx:open(api.job_url(state.client, watch.repo, detail.run, job, index)); return end
		end
		state.cx:open(api.run_url(state.client, watch.repo, detail.run))
	else
		local group = find_group(state, state.selected)
		if group and group.run then state.cx:open(api.run_url(state.client, group.repo, group.run)) end
	end
end

handle_action = function(state: any, act: string, value: string?)
	if state.log then
		if act == "close-log" then state.log = nil
		elseif act == "reload-log" then load_log(state)
		elseif act == "more-log" then load_log(state, math.min(2097152, state.log.limit * 4))
		elseif act == "copy-log" and state.log.text then state.cx:copy(state.log.text)
		elseif act == "open-browser" then browser(state) end
		return
	end
	local layer = state.layer
	if layer then
		if act == "close-layer" then state.layer = nil; clear_focus(state); return end
		if layer.loading then return end
		if act == "save-settings" and layer.kind == "settings" then
			local url, err = api.validate_url(model.trim(layer.fields.base_url))
			if not url then layer.error = err; return end
			local config = copy_config(state)
			config.base_url, config.token_file, config.cookie_file = url, model.trim(layer.fields.token_file), model.trim(layer.fields.cookie_file)
			state.connecting = false
			if state.client then api.reset_web(state.client) end
			if state.detail then invalidate_live(state.detail); if state.detail.live then state.detail.live.next_request = 0 end end
			if persist(state, config) and state.detail then load_live(state, state.detail) end
		elseif act == "search-repos" then search_repos(state, 1)
		elseif act == "search-next" and layer.more then search_repos(state, layer.page + 1)
		elseif act == "search-prev" and layer.page > 1 then search_repos(state, layer.page - 1)
		elseif act == "choose-repo" and layer.kind == "add" then
			for _, repo in layer.results do
				if repo.full_name == value then
					layer.selected, layer.fields.repo, layer.fields.branch = repo.full_name, repo.full_name, repo.default_branch or ""
					layer.cursors.repo, layer.cursors.branch = input.len(layer.fields.repo), input.len(layer.fields.branch)
					layer.focus = "branch"
					focus_input(state)
					break
				end
			end
		elseif act == "save-watch" then save_watch(state)
		elseif act == "confirm-remove" and layer.kind == "remove" then
			local config, kept = copy_config(state), {}
			for _, watch in config.watches do if watch.id ~= layer.watch_id then table.insert(kept, watch) end end
			config.watches = kept
			persist(state, config)
		end
		return
	end
	if act == "refresh" then
		if state.client then
			refresh_all(state)
			if state.detail and state.detail.tab ~= "history" then retry_live(state); load_jobs(state, state.detail) end
		else state.connecting = false; connect(state) end
	elseif act == "settings" then open_layer(state, "settings", { base_url = state.config.base_url, token_file = state.config.token_file or "", cookie_file = state.config.cookie_file or "" }, "base_url")
	elseif act == "add-watch" then open_layer(state, "add", { query = "", repo = "", branch = "" }, "query")
	elseif act == "edit-watch" then
		local watch = find_watch(state, value)
		if watch then open_layer(state, "watch", { branch = watch.branch }, "branch", { watch_id = watch.id, repo = watch.repo }) end
	elseif act == "remove-watch" then
		local watch = find_watch(state, value)
		if watch then open_layer(state, "remove", {}, nil, { watch_id = watch.id, repo = watch.repo, branch = watch.branch }) end
	elseif act == "filter-all" then state.filter = "all"; ensure_selection(state)
	elseif act == "filter-attention" then state.filter = "attention"; ensure_selection(state)
	elseif act == "back" then state.mode, state.detail = "overview", nil
	elseif act == "open-run" then
		local group = find_group(state, value or state.selected)
		if group then show_run(state, group, group.run) end
	elseif act == "reload-jobs" and state.detail then retry_live(state); load_jobs(state, state.detail)
	elseif act == "reload-live" and state.detail then retry_live(state)
	elseif act == "toggle-step" and state.detail and state.detail.live then
		local live, step = state.detail.live, tonumber(value)
		if step and step >= 0 and step % 1 == 0 and live.steps[step + 1] then
			if L.toggle(live, step) then
				live.settled, live.refresh_pending, live.next_request = false, true, 0
				load_live(state, state.detail)
			end
		end
	elseif act == "detail-jobs" then detail_tab(state, "jobs")
	elseif act == "detail-history" then
		if not state.detail then local group = find_group(state, state.selected); if group then show_run(state, group, group.run, "history") end
		else detail_tab(state, "history") end
	elseif act == "history-next" and state.detail then
		local detail = state.detail
		detail.history_page = math.min(math.max(1, math.ceil(#detail.history / 15)), detail.history_page + 1)
		detail.history_selected = (detail.history_page - 1) * 15 + 1
	elseif act == "history-prev" and state.detail then
		local detail = state.detail
		detail.history_page = math.max(1, detail.history_page - 1)
		detail.history_selected = (detail.history_page - 1) * 15 + 1
	elseif act == "select-run" and state.detail then
		local detail = state.detail
		for _, run in detail.history do
			if run.id == tonumber(value) then
				local group = { id = state.selected, watch_id = detail.watch_id, workflow = detail.workflow, name = detail.name }
				show_run(state, group, run)
				break
			end
		end
	elseif act == "open-run-browser" and state.detail then
		local detail, run_id = state.detail, tonumber(value)
		local watch = find_watch(state, detail.watch_id)
		if watch and state.client then
			for _, run in detail.history do
				if run.id == run_id then state.cx:open(api.run_url(state.client, watch.repo, run)); break end
			end
		end
	elseif act == "select-job" and state.detail then select_job(state, tonumber(value))
	elseif act == "logs" and state.detail then
		local job = find_job(state, tonumber(value) or state.detail.selected_job)
		if job then
			select_job(state, job.id)
			invalidate_live(state.detail)
			state.log = { watch_id = state.detail.watch_id, run = state.detail.run, job = job, title = job.name, loading = false, limit = 131072 }
			clear_focus(state)
			load_log(state)
		end
	elseif act == "open-browser" then browser(state)
	elseif act == "open-job" then browser(state, tonumber(value))
	elseif act == "open-repo" and state.client then local watch = find_watch(state, value); if watch then state.cx:open(api.repo_url(state.client, watch.repo)) end end
end

local function move_selection(state: any, delta: number)
	if state.detail then
		if state.detail.tab == "history" then
			local detail = state.detail
			local first = (detail.history_page - 1) * 15 + 1
			local last = math.min(#detail.history, first + 14)
			local index = detail.history_selected or first
			detail.history_selected = math.clamp(index + delta, first, math.max(first, last))
		else
			local jobs, index = state.detail.jobs, 1
			for i, job in jobs do if job.id == state.detail.selected_job then index = i end end
			index = math.clamp(index + delta, 1, math.max(1, #jobs))
			select_job(state, if jobs[index] then jobs[index].id else nil)
		end
		return
	end
	local ids = {}
	for _, watch in state.watches do
		for _, group in watch.groups do
			if group_visible(state, group) then table.insert(ids, group.id) end
		end
	end
	if #ids == 0 then state.selected = nil; return end
	local index = 1
	for i, id in ids do if id == state.selected then index = i end end
	state.restore_selected = nil
	state.selected = ids[math.clamp(index + delta, 1, #ids)]
end

local function key(state: any, pressed: any): boolean
	local name = pressed.name
	if name == "escape" then
		if state.log then handle_action(state, "close-log") elseif state.layer then handle_action(state, "close-layer") elseif state.detail then handle_action(state, "back") else return false end
		return true
	end
	if state.layer then
		local layer = state.layer
		if layer.loading then return false end
		if name == "tab" then
			local order = if layer.kind == "settings" then { "base_url", "token_file", "cookie_file" } elseif layer.kind == "add" then { "query", "repo", "branch" } else { "branch" }
			local index = 1
			for i, field in order do if field == layer.focus then index = i end end
			index = (index - 1 + (if pressed.shift then -1 else 1)) % #order + 1
			layer.focus = order[index]
			focus_input(state)
			return true
		elseif name == "enter" then
			handle_action(state, if layer.kind == "settings" then "save-settings" elseif layer.kind == "remove" then "confirm-remove" elseif layer.focus == "query" then "search-repos" else "save-watch")
			return true
		end
		return input.key(layer, pressed)
	end
	if state.log then
		if name == "r" then handle_action(state, "reload-log") elseif name == "o" then browser(state) else return false end
		return true
	end
	if pressed.ctrl or pressed.meta or pressed.alt then return false end
	if name == "down" or name == "j" then move_selection(state, 1)
	elseif name == "up" or name == "k" then move_selection(state, -1)
	elseif name == "enter" then
		if state.detail and state.detail.tab == "history" then
			local run = state.detail.history[state.detail.history_selected or (state.detail.history_page - 1) * 15 + 1]
			if run then handle_action(state, "select-run", tostring(run.id)) end
		elseif state.detail then handle_action(state, "logs") else handle_action(state, "open-run") end
	elseif name == "r" then handle_action(state, "refresh")
	elseif name == "a" then handle_action(state, "add-watch")
	elseif name == "s" then handle_action(state, "settings")
	elseif name == "h" then handle_action(state, "detail-history")
	elseif name == "l" then handle_action(state, "logs")
	elseif name == "o" then browser(state)
	elseif name == "[" and state.detail then detail_tab(state, "jobs")
	elseif name == "]" and state.detail then detail_tab(state, "history")
	else return false end
	return true
end

local function on_event(state: any, ev: any)
	if state.layer and (ev.ev == "edit" or ev.ev == "focus") then
		if not state.layer.loading and input.event(state.layer, ev) then focus_input(state) end
		return
	end
	if ev.ev == "action" and type(ev.act) == "string" then handle_action(state, ev.act, ev.value); return end
	if state.log then return end
	local item = ev.item or ev.row
	if type(item) ~= "string" then return end
	if state.layer then
		if state.layer.kind == "add" and item:sub(1, 5) == "repo:" then
			state.layer.selected = item:sub(6)
			if ev.ev == "activate" then handle_action(state, "choose-repo", item:sub(6)) end
		end
		return
	end
	if item:sub(1, 4) == "job:" then
		if state.detail then select_job(state, tonumber(item:sub(5))); if ev.ev == "activate" then handle_action(state, "logs", item:sub(5)) end end
	elseif item:sub(1, 4) == "run:" then
		if ev.ev == "activate" then handle_action(state, "select-run", item:sub(5))
		elseif state.detail then for i, run in state.detail.history do if run.id == tonumber(item:sub(5)) then state.detail.history_selected = i end end end
	elseif find_group(state, item) then
		state.restore_selected, state.selected = nil, item
		if ev.ev == "activate" then handle_action(state, "open-run", item) end
	end
end

local function poll(state: any)
	state.timer = tern.timer(1000, function()
		if not alive(state) then return end
		local now = tern.now()
		if now - (state.last_config_check or 0) >= 5000 then
			state.last_config_check = now
			local config, err = read_config()
			if err then state.config_error = err
			elseif config and tern.json.encode(serial_config(config)) ~= state.signature then
				state.config_error, state.connecting = nil, false
				adopt_config(state, config)
			end
		end
		if state.detail then load_live(state, state.detail) end
		local active = false
		for _, watch in state.watches do if watch.active then active = true; break end end
		local interval = if active then 5000 else 30000
		if not state.refreshing and not state.connecting and tern.now() - state.last_refresh >= interval then
			if state.client then refresh_all(state) else connect(state) end
		end
		poll(state)
	end)
end

tern.block.define("panel", {
	font = "sans",
	features = { "edit" },
	init = function(cx: BlockCx, _args: { string }, saved: any): any
		if running[cx.pane] then retire(running[cx.pane]) end
		local config, err = read_config()
		local state = { cx = cx, config = default_config(), watches = {}, epoch = 0, selected = if type(saved) == "table" then saved.selected else nil, restore_selected = if type(saved) == "table" then saved.selected else nil, mode = "overview", filter = if type(saved) == "table" and saved.filter == "attention" then "attention" else "all", refreshing = false, connecting = false, connection_error = nil, config_error = err, last_refresh = 0, signature = "" }
		running[cx.pane] = state
		tern.timer(0, function()
			if alive(state) then
				if config then adopt_config(state, config) else render(state) end
			end
		end)
		poll(state)
		return state
	end,
	title = function(state: any): string
		local failures = 0
		for _, watch in state.watches do for _, group in watch.groups do local _, tone = model.status(group.run); if tone == "error" then failures += 1 end end end
		return if failures > 0 then "Gitea Actions · " .. tostring(failures) .. " 条工作流上次失败" else "Gitea Actions"
	end,
	view = function(state: any, cx: BlockCx): BlockView return view.build(state, cx) end,
	key = key,
	event = on_event,
	save = function(state: any): any return { selected = state.selected, filter = state.filter } end,
})

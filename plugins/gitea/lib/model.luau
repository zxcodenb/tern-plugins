--!strict
local M = {}

function M.trim(value: any): string
	return if type(value) == "string" then (value:gsub("^%s+", ""):gsub("%s+$", "")) else ""
end

function M.workflow(path: any): string
	local name = if type(path) == "string" then path else ""
	name = name:match("^(.-)@refs/") or name
	return name:gsub("^%.gitea/workflows/", ""):gsub("^%.github/workflows/", "")
end

local STATES = {
	success = { "成功", "success" }, failure = { "失败", "error" },
	in_progress = { "运行中", "accent" }, running = { "运行中", "accent" },
	queued = { "排队中", "pending" }, waiting = { "等待中", "pending" },
	pending = { "等待中", "pending" }, requested = { "等待中", "pending" },
	cancelled = { "已取消", "muted" }, canceled = { "已取消", "muted" },
	skipped = { "已跳过", "muted" }, blocked = { "已阻塞", "warning" },
	timed_out = { "超时", "error" }, action_required = { "需处理", "warning" },
	neutral = { "中立", "muted" }, completed = { "已结束", "muted" },
}

function M.status(item: any): (string, string, string)
	if not item then return "未运行", "muted", "none" end
	local status = M.trim(item.status)
	local conclusion = M.trim(item.conclusion)
	local code = if status == "completed" or status == "" then (if conclusion ~= "" then conclusion else status) else status
	local state = STATES[code]
	if not state then return if code == "" then "未知" else code, "muted", code end
	return state[1], state[2], code
end

function M.active(item: any): boolean
	local _, _, code = M.status(item)
	return code == "in_progress" or code == "running" or code == "pending" or code == "queued" or code == "waiting" or code == "requested" or code == "blocked"
end

function M.attention(item: any): boolean
	local _, tone = M.status(item)
	return M.active(item) or tone == "error" or tone == "warning"
end

-- Gregorian civil date to UTC seconds: independent of the daemon's timezone/DST.
function M.epoch(value: any): number?
	if type(value) ~= "string" then return nil end
	local y, mo, d, h, mi, sec, zone = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
	if not y then return nil end
	local year, month, day = tonumber(y) or 0, tonumber(mo) or 0, tonumber(d) or 0
	if year < 1971 or month < 1 or month > 12 or day < 1 or day > 31 then return nil end
	year -= if month <= 2 then 1 else 0
	local era = math.floor(year / 400)
	local yoe = year - era * 400
	local mp = month + (if month > 2 then -3 else 9)
	local doy = math.floor((153 * mp + 2) / 5) + day - 1
	local days = era * 146097 + yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy - 719468
	local offset = 0
	local sign, oh, om = zone:match("([+-])(%d%d):?(%d%d)$")
	if sign then offset = ((tonumber(oh) or 0) * 3600 + (tonumber(om) or 0) * 60) * (if sign == "-" then -1 else 1) end
	return days * 86400 + (tonumber(h) or 0) * 3600 + (tonumber(mi) or 0) * 60 + (tonumber(sec) or 0) - offset
end

function M.duration(item: any): string
	if not item then return "—" end
	local started = item._started or M.epoch(item.started_at)
	local finished = item._finished or M.epoch(item.completed_at)
	if not started then return "—" end
	if not finished and not M.active(item) then return "—" end
	local seconds = math.max(0, math.floor((finished or os.time()) - started))
	if seconds < 60 then return tostring(seconds) .. "s" end
	if seconds < 3600 then return string.format("%dm %02ds", seconds // 60, seconds % 60) end
	return string.format("%dh %02dm", seconds // 3600, seconds % 3600 // 60)
end

function M.clock(iso: any): string
	local t = M.epoch(iso)
	return if t then os.date("%m-%d %H:%M", t) or "—" else "—"
end

function M.ago(iso: any, now: number?): string
	local started = M.epoch(iso)
	if not started then return "—" end
	local seconds = math.max(0, math.floor((now or os.time()) - started))
	if seconds < 60 then return "刚刚" end
	if seconds < 3600 then return tostring(seconds // 60) .. "分钟前" end
	if seconds < 86400 then return tostring(seconds // 3600) .. "小时前" end
	return tostring(seconds // 86400) .. "天前"
end

function M.run(raw: any): any?
	if type(raw) ~= "table" or type(raw.id) ~= "number" then return nil end
	return {
		id = raw.id, run_number = raw.run_number or raw.id, run_attempt = raw.run_attempt or 1, path = raw.path or "",
		workflow = M.workflow(raw.path), head_branch = raw.head_branch or "",
		display_title = raw.display_title or "", head_sha = raw.head_sha or "",
		status = raw.status or "", conclusion = raw.conclusion or "",
		started_at = raw.started_at, completed_at = raw.completed_at,
		_started = M.epoch(raw.started_at), _finished = M.epoch(raw.completed_at),
		event = raw.event or "", actor = if type(raw.actor) == "table" then raw.actor.login or "" else "",
	}
end

function M.merge(existing: { any }, incoming: { any }): { any }
	local by_id: { [number]: any } = {}
	for _, item in existing do by_id[item.id] = item end
	for _, item in incoming do by_id[item.id] = item end
	local out = {}
	for _, item in by_id do table.insert(out, item) end
	table.sort(out, function(a, b) return a.id > b.id end)
	return out
end

function M.groups(watch: any): { any }
	local names, latest = {}, {}
	for _, workflow in watch.workflows or {} do names[M.workflow(workflow.path or workflow.id)] = workflow.name or workflow.id end
	for _, run in watch.runs or {} do
		if names[run.workflow] ~= nil and (watch.branch == "" or run.head_branch == watch.branch) and (not latest[run.workflow] or run.id > latest[run.workflow].id) then latest[run.workflow] = run end
	end
	local out = {}
	for workflow, name in names do
		table.insert(out, { id = watch.id .. ":" .. workflow, watch_id = watch.id, repo = watch.repo, branch = watch.branch, workflow = workflow, name = name, run = latest[workflow] })
	end
	table.sort(out, function(a, b)
		local aid, bid = if a.run then a.run.id else -1, if b.run then b.run.id else -1
		return if aid ~= bid then aid > bid else a.workflow < b.workflow
	end)
	return out
end

function M.history(watch: any, workflow: string): { any }
	local out = {}
	for _, run in watch.runs or {} do if run.workflow == workflow then table.insert(out, run) end end
	return out
end

return M

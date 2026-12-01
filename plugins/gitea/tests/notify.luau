--!strict
local notify = require("../lib/notify")
local checks = 0
local function equal(actual: any, expected: any)
	assert(actual == expected, string.format("expected %s, got %s", tostring(expected), tostring(actual)))
	checks += 1
end

local function contains(text: string, part: string)
	assert(string.find(text, part, 1, true), string.format("expected %s to contain %s", text, part))
	checks += 1
end

local function copy(value: any): any
	if type(value) ~= "table" then return value end
	local result = {}
	for key, item in value do result[key] = copy(item) end
	return result
end

-- JSON-like copies keep a failed save from accidentally changing persisted state.
local function memory(initial: any?): any
	local kv: any = {
		values = { failure_notifications = copy(initial) }, reads = 0, writes = 0, commits = 0,
		fail_get = false, fail_set = false,
	}
	kv.get = function(key: string): any
		kv.reads += 1
		if kv.fail_get then error("simulated read failure") end
		return copy(kv.values[key])
	end
	kv.set = function(key: string, value: any)
		kv.writes += 1
		if kv.fail_set then error("simulated save failure") end
		kv.values[key] = copy(value)
		kv.commits += 1
	end
	return kv
end

local function context(): any
	local cx: any = { calls = {} }
	function cx:status(state: any, opts: any?)
		table.insert(self.calls, { kind = "status", state = state, msg = if opts then opts.msg else nil })
	end
	function cx:toast(level: string, title: string, message: string)
		table.insert(self.calls, { kind = "toast", level = level, title = title, msg = message })
	end
	return cx
end

local BASE = "https://git.example/gitea"
local REPO = "team/app"
local BRANCH = "release/通知"
local function run(id: number, status: string, attempt: number?, workflow: string?, branch: string?): any
	return {
		id = id, run_number = id - 3000, run_attempt = attempt or 1,
		workflow = workflow or "deploy.yml", head_branch = branch or BRANCH,
		status = status, conclusion = "",
	}
end

local function watch(runs: { any }, repo: string?, branch: string?): any
	return {
		repo = repo or REPO, branch = branch or BRANCH, runs = runs,
		groups = { { workflow = "deploy.yml", name = "发布部署" }, { workflow = "tests.yml", name = "tests.yml" } },
	}
end

local function alert(cx: any, index: number, repo: string, branch: string, workflow: string, number: number)
	local offset = (index - 1) * 3
	local clear, status, toast = cx.calls[offset + 1], cx.calls[offset + 2], cx.calls[offset + 3]
	equal(clear.kind, "status")
	equal(clear.state, nil)
	equal(clear.msg, nil)
	equal(status.kind, "status")	equal(status.state, "error")
	equal(toast.kind, "toast")
	equal(toast.level, "error")
	equal(toast.title, "Gitea 构建失败")
	equal(toast.msg, status.msg)
	contains(toast.msg, "构建失败")
	contains(toast.msg, repo)
	contains(toast.msg, branch)
	contains(toast.msg, workflow)
	contains(toast.msg, "#" .. tostring(number))
	equal(string.find(toast.msg, "[\r\n]"), nil)
	equal(#toast.msg <= 2048, true)
end

-- One shared notifier serves multiple panels, and reloads retain acknowledgements.
local kv = memory()
local notifier = notify.new(kv)
local panel_a, panel_b = context(), context()
local baseline = watch({ run(3101, "in_progress"), run(3100, "failure") })
equal(notifier.observe(panel_a, BASE, baseline), nil)
equal(#panel_a.calls, 0)
equal(kv.writes, 1)
equal(notifier.observe(panel_b, BASE, baseline), nil)
equal(#panel_b.calls, 0)
equal(kv.writes, 1)
local failed = watch({ run(3101, "failure"), run(3100, "failure") })
equal(notifier.observe(panel_a, BASE, failed), nil)
equal(#panel_a.calls, 3)
alert(panel_a, 1, REPO, BRANCH, "发布部署", 101)
equal(notifier.observe(panel_b, BASE, failed), nil)
equal(#panel_b.calls, 0)
equal(kv.writes, 2)
local reloaded = notify.new(kv)
equal(reloaded.observe(panel_b, BASE, failed), nil)
equal(#panel_b.calls, 0)
equal(kv.writes, 2)
equal(kv.reads, 2)

-- Each rerun attempt is a new failure, but an unchanged refresh never writes.
local rerunning = watch({ run(3101, "in_progress", 2), run(3100, "failure") })
equal(reloaded.observe(panel_a, BASE, rerunning), nil)
equal(#panel_a.calls, 3)
equal(kv.writes, 2)
local rerun_failed = watch({ run(3101, "failure", 2), run(3100, "failure") })
equal(reloaded.observe(panel_a, BASE, rerun_failed), nil)
equal(#panel_a.calls, 6)
alert(panel_a, 2, REPO, BRANCH, "发布部署", 101)
equal(reloaded.observe(panel_b, BASE, rerun_failed), nil)
equal(#panel_b.calls, 0)
equal(kv.writes, 3)

-- Separate failures need separate clear/error edges, including a multi-event refresh.
local several = watch({ run(3103, "timed_out"), run(3102, "failure", 1, "tests.yml"), run(3101, "failure", 2) })
equal(reloaded.observe(panel_a, BASE, several), nil)
equal(#panel_a.calls, 12)
alert(panel_a, 3, REPO, BRANCH, "tests.yml", 102)
alert(panel_a, 4, REPO, BRANCH, "发布部署", 103)
equal(reloaded.observe(panel_b, BASE, several), nil)
equal(#panel_b.calls, 0)
equal(kv.writes, 4)

-- An initially active first attempt must still notify after a plugin reload.
local active_kv, active_panel = memory(), context()
local active = notify.new(active_kv)
equal(active.observe(active_panel, BASE, watch({ run(3201, "in_progress"), run(3200, "failure") })), nil)
equal(#active_panel.calls, 0)
active = notify.new(active_kv)
equal(active.observe(active_panel, BASE, watch({ run(3201, "failure"), run(3200, "failure") })), nil)
equal(#active_panel.calls, 3)
alert(active_panel, 1, REPO, BRANCH, "发布部署", 201)
equal(active.observe(active_panel, BASE, watch({ run(3201, "failure") })), nil)
equal(#active_panel.calls, 3)
equal(active_kv.writes, 2)

-- A storage read failure is not a CI failure, and the next observe retries it.
local read_kv, read_panel = memory(), context()
read_kv.fail_get = true
local reader = notify.new(read_kv)
local read_baseline = watch({ run(3301, "in_progress"), run(3300, "failure") })
contains(assert(reader.observe(read_panel, BASE, read_baseline)), "读取失败提醒记录")
equal(#read_panel.calls, 0)
equal(read_kv.writes, 0)
read_kv.fail_get = false
equal(reader.observe(read_panel, BASE, read_baseline), nil)
equal(read_kv.reads, 2)
equal(#read_panel.calls, 0)
equal(reader.observe(read_panel, BASE, watch({ run(3301, "failure") })), nil)
equal(#read_panel.calls, 3)
alert(read_panel, 1, REPO, BRANCH, "发布部署", 301)

-- A failed event save neither delivers nor acknowledges; retry delivers once.
local save_kv, save_panel = memory(), context()
local saver = notify.new(save_kv)
equal(saver.observe(save_panel, BASE, watch({ run(3401, "in_progress") })), nil)
save_kv.fail_set = true
local save_failure = watch({ run(3401, "failure") })
contains(assert(saver.observe(save_panel, BASE, save_failure)), "保存失败提醒记录")
equal(#save_panel.calls, 0)
equal(save_kv.commits, 1)
save_kv.fail_set = false
equal(saver.observe(save_panel, BASE, save_failure), nil)
equal(#save_panel.calls, 3)
alert(save_panel, 1, REPO, BRANCH, "发布部署", 401)
equal(save_kv.commits, 2)
equal(saver.observe(save_panel, BASE, save_failure), nil)
equal(#save_panel.calls, 3)
equal(save_kv.writes, 3)
local saved_reload = notify.new(save_kv)
equal(saved_reload.observe(save_panel, BASE, save_failure), nil)
equal(#save_panel.calls, 3)
equal(save_kv.writes, 3)

-- Even the first baseline is only adopted after it has been saved successfully.
local first_kv, first_panel = memory(), context()
first_kv.fail_set = true
local first = notify.new(first_kv)
equal(type(first.observe(first_panel, BASE, watch({ run(3500, "failure") }))), "string")
equal(#first_panel.calls, 0)
first_kv.fail_set = false
equal(first.observe(first_panel, BASE, watch({ run(3501, "failure"), run(3500, "failure") })), nil)
equal(#first_panel.calls, 0)
equal(first_kv.commits, 1)
equal(first.observe(first_panel, BASE, watch({ run(3502, "failure") })), nil)
equal(#first_panel.calls, 3)
alert(first_panel, 1, REPO, BRANCH, "发布部署", 502)

-- Corrupt persisted data is an explicit warning, never overwritten or notified.
local corrupt_kv, corrupt_panel = memory({ version = 99, scopes = {} }), context()
local corrupt = notify.new(corrupt_kv)
contains(assert(corrupt.observe(corrupt_panel, BASE, baseline)), "提醒记录格式错误")
equal(#corrupt_panel.calls, 0)
equal(corrupt_kv.writes, 0)
contains(assert(corrupt.observe(corrupt_panel, BASE, baseline)), "提醒记录格式错误")
equal(corrupt_kv.reads, 2)
corrupt_kv.values.failure_notifications = nil
equal(corrupt.observe(corrupt_panel, BASE, failed), nil)
equal(#corrupt_panel.calls, 0)
equal(corrupt_kv.writes, 1)
equal(corrupt.observe(corrupt_panel, BASE, watch({ run(3102, "failure") })), nil)
equal(#corrupt_panel.calls, 3)
alert(corrupt_panel, 1, REPO, BRANCH, "发布部署", 102)

-- Saving one repository must preserve another repository's pending baseline.
local scopes_kv, scopes_panel = memory(), context()
local scopes = notify.new(scopes_kv)
equal(scopes.observe(scopes_panel, BASE, watch({ run(3601, "in_progress") })), nil)
equal(scopes.observe(scopes_panel, BASE, watch({ run(3701, "in_progress") }, "team/other")), nil)
equal(scopes.observe(scopes_panel, BASE, watch({ run(3601, "failure") })), nil)
equal(#scopes_panel.calls, 3)
scopes = notify.new(scopes_kv)
equal(scopes.observe(scopes_panel, BASE, watch({ run(3701, "failure") }, "team/other")), nil)
equal(#scopes_panel.calls, 6)
alert(scopes_panel, 2, "team/other", BRANCH, "发布部署", 701)
equal(scopes.observe(scopes_panel, BASE, watch({ run(3601, "failure") })), nil)
equal(#scopes_panel.calls, 6)
equal(scopes_kv.writes, 4)

-- Deleted workflows are acknowledged silently, including when restored later.
local removed_kv, removed_panel = memory(), context()
local removed_notifier = notify.new(removed_kv)
equal(removed_notifier.observe(removed_panel, BASE, watch({ run(3800, "success") })), nil)
local deleted = watch({ run(3801, "failure", 1, "watermark-export.yml"), run(3800, "success") })
equal(removed_notifier.observe(removed_panel, BASE, deleted), nil)
equal(#removed_panel.calls, 0)
equal(removed_notifier.observe(removed_panel, BASE, deleted), nil)
equal(#removed_panel.calls, 0)
table.insert(deleted.groups, { workflow = "watermark-export.yml", name = "恢复的工作流" })
equal(notify.new(removed_kv).observe(removed_panel, BASE, deleted), nil)
equal(#removed_panel.calls, 0)
deleted.runs[1] = run(3801, "failure", 2, "watermark-export.yml")
equal(removed_notifier.observe(removed_panel, BASE, deleted), nil)
equal(#removed_panel.calls, 3)
alert(removed_panel, 1, REPO, BRANCH, "恢复的工作流", 801)
local empty = watch({ run(3802, "failure"), run(3801, "failure", 2, "watermark-export.yml") })
empty.groups = {}
equal(removed_notifier.observe(removed_panel, BASE, empty), nil)
equal(#removed_panel.calls, 3)
local unnamed = watch({ run(3803, "failure"), run(3802, "failure") })
unnamed.groups = { { workflow = "deploy.yml", name = "" } }
equal(removed_notifier.observe(removed_panel, BASE, unnamed), nil)
equal(#removed_panel.calls, 6)
alert(removed_panel, 2, REPO, BRANCH, "deploy.yml", 803)

print(string.format("PASS: %d native failure-notification consumer assertions", checks))

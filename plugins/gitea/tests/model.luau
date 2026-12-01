--!strict
local model = require("../lib/model")
local input = require("../lib/input")
local api = require("../lib/gitea")
local checks = 0
local function equal(actual: any, expected: any)
	assert(actual == expected, string.format("expected %s, got %s", tostring(expected), tostring(actual)))
	checks += 1
end

-- A newer successful test must not hide a failed deployment workflow.
local watch = {
	id = "team/app@test", repo = "team/app", branch = "test",
	workflows = {
		{ id = "tests.yml", path = ".gitea/workflows/tests.yml", name = "Tests" },
		{ id = "deploy.yml", path = ".gitea/workflows/deploy.yml", name = "Deploy" },
		{ id = "manual.yml", path = ".gitea/workflows/manual.yml", name = "Manual" },
	},
	runs = {
		model.run({ id = 30, path = "tests.yml@refs/heads/test", head_branch = "test", status = "completed", conclusion = "success" }),
		model.run({ id = 29, path = "deploy.yml@refs/heads/main", head_branch = "main", status = "completed", conclusion = "success" }),
		model.run({ id = 28, path = "deploy.yml@refs/heads/test", head_branch = "test", status = "completed", conclusion = "failure" }),
		model.run({ id = 27, path = "deploy.yml@refs/heads/test", head_branch = "test", status = "completed", conclusion = "success" }),
	},
}
local groups = model.groups(watch)
equal(groups[1].workflow, "tests.yml")
equal(groups[1].run.id, 30)
equal(groups[2].workflow, "deploy.yml")
equal(groups[2].run.id, 28)
equal(model.status(groups[2].run), "失败")
equal(groups[3].workflow, "manual.yml")
equal(model.status(groups[3].run), "未运行")

-- Deleted workflow history must not reappear or displace the current branch's latest result.
table.insert(watch.runs, model.run({ id = 32, path = ".gitea/workflows/watermark-export.yml", head_branch = "test", status = "completed", conclusion = "failure" }))
table.insert(watch.runs, model.run({ id = 31, path = "watermark-probe.yml", head_branch = "test", status = "in_progress" }))
local current = model.groups(watch)
equal(#current, 3)
equal(current[1].workflow, "tests.yml")
equal(current[1].run.id, 30)
equal(current[2].workflow, "deploy.yml")
equal(model.status(current[2].run), "失败")
equal(current[3].workflow, "manual.yml")
equal(model.status(current[3].run), "未运行")
local removed = model.groups({ id = watch.id, branch = watch.branch, workflows = { watch.workflows[1] }, runs = watch.runs })
equal(#removed, 1)
equal(removed[1].workflow, "tests.yml")
equal(removed[1].run.id, 30)
equal(#model.groups({ id = watch.id, branch = watch.branch, workflows = {}, runs = watch.runs }), 0)
equal(#model.groups({ id = watch.id, branch = watch.branch, runs = watch.runs }), 0)
equal(model.history(watch, "tests.yml")[1].id, 30)
equal(model.status({ status = "completed", conclusion = "skipped" }), "已跳过")
equal(model.active({ status = "queued" }), true)
equal(model.active({ status = "completed", conclusion = "success" }), false)
equal(model.workflow(".gitea/workflows/build.yml@refs/heads/feature/a@b"), "build.yml")

-- The attention filter includes queued/running work and errors, not old successes or cancellations.
for _, status in { "queued", "running", "blocked", "failure", "timed_out", "action_required" } do
	equal(model.attention({ status = status }), true)
end
for _, status in { "success", "cancelled", "skipped", "neutral" } do
	equal(model.attention({ status = "completed", conclusion = status }), false)
end
equal(model.attention(nil), false)
local unrun = model.groups({ id = "unrun", workflows = { { id = "z.yml" }, { id = "a.yml" } } })
equal(unrun[1].workflow, "a.yml")
equal(unrun[2].workflow, "z.yml")
-- Refreshing an active run replaces its old result rather than duplicating it.
local merged = model.merge({ { id = 5, status = "in_progress" }, { id = 3 } }, { { id = 6 }, { id = 5, status = "completed", conclusion = "failure" } })
equal(#merged, 3)
equal(merged[1].id, 6)
equal(merged[2].conclusion, "failure")

-- Run ids are API ids; browser links use the repository-local run number.
local c = { base_url = "https://git.example/gitea" }
equal(api.run_url(c, "team/app", { id = 3093, run_number = 629 }), "https://git.example/gitea/team/app/actions/runs/629")
equal(api.job_url(c, "team/app", { id = 3093, run_number = 629 }, { id = 3878 }, 2), "https://git.example/gitea/team/app/actions/runs/629/jobs/1")
equal(api.repo_url(c, "team/a b"), "https://git.example/gitea")
equal(api.validate_url("https://git.example/gitea/api/v1/"), "https://git.example/gitea")
for _, bad in { "file:///etc/passwd", "https://user:example@git.example", "https://git.example/%2e%2e/other", "https://git.example/a%2fb", "https://git.example?q=secret", "http://git.example\nhost=other" } do
	equal(api.validate_url(bad), nil)
end

-- Timestamp offsets must not change durations or display the epoch as a real start.
equal(model.epoch("2026-11-26T10:56:21+08:00"), model.epoch("2026-11-26T02:56:21Z"))
equal(model.duration({ status = "completed", started_at = "2026-11-26T10:56:21+08:00", completed_at = "2026-11-26T02:57:43Z" }), "1m 22s")
equal(model.epoch("0001-01-01T00:00:00Z"), nil)
equal(model.epoch("1970-01-01T08:00:00+08:00"), nil)
equal(model.epoch("2024-03-01T00:00:00Z") - model.epoch("2024-02-28T00:00:00Z"), 172800)

-- Relative ages make an old failed workflow distinguishable from this branch's newest run.
local now = model.epoch("2026-12-01T00:00:00Z") :: number
equal(model.ago("2026-11-30T23:59:01Z", now), "刚刚")
equal(model.ago("2026-11-30T23:59:00Z", now), "1分钟前")
equal(model.ago("2026-11-30T23:00:00Z", now), "1小时前")
equal(model.ago("2026-11-30T00:00:00Z", now), "1天前")
equal(model.ago("2026-10-28T00:00:00Z", now), "34天前")
equal(model.ago("2026-12-01T00:01:00Z", now), "刚刚")
equal(model.ago(nil, now), "—")
equal(model.ago("0001-01-01T00:00:00Z", now), "—")
-- Native editor offsets are UTF-16, not bytes; emoji count as two units.
equal(input.len("仓库😀a"), 5)
local text, cursor = input.splice("仓库😀a", 2, 4, "分支")
equal(text, "仓库分支a")
equal(cursor, 4)
local layer = { fields = { query = "中文😀" }, cursors = { query = 4 }, focus = "query" }
equal(input.key(layer, { name = "backspace" }), true)
equal(layer.fields.query, "中文")
equal(layer.cursors.query, 2)
equal(input.event(layer, { ev = "edit", id = "layer.dialog.body.query", from = 0, to = 2, text = "仓库", cursor = 2, len = 99 }), false)
equal(layer.fields.query, "中文")
equal(input.event(layer, { ev = "edit", id = "layer.dialog.body.query", from = 0, to = 2, text = "仓库", cursor = 2, len = 2 }), true)
equal(layer.fields.query, "仓库")
print(string.format("PASS: %d workflow, URL, timestamp and native-input assertions", checks))

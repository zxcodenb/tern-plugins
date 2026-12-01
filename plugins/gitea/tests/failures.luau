--!strict
local F = require("../lib/failures")
local model = require("../lib/model")
local checks = 0

local function equal(actual: any, expected: any)
	assert(actual == expected, string.format("expected %s, got %s", tostring(expected), tostring(actual)))
	checks += 1
end

local function size(map: any): number
	local count = 0
	for _ in map do count += 1 end
	return count
end

local function events(actual: { any }, expected: { number })
	equal(#actual, #expected)
	for index, id in expected do equal(actual[index].id, id) end
end

local function run(id: number, status: string, runAttempt: any, branch: string?, workflow: string?, conclusion: string?): any
	local value = model.run({
		id = id, run_number = id + 1000, status = status, conclusion = conclusion or "",
		head_branch = branch or "main", path = workflow or "build.yml",
	})
	assert(value)
	-- Also exercise legacy/malformed attempt inputs independently of normalization defaults.
	value.run_attempt = runAttempt
	return value
end

-- Keys are length-delimited, installation/repository/branch-specific, and credential-free.
local key = F.key("https://git.example/gitea", "team/app", "main")
for _, other in {
	F.key("https://git.example", "gitea/team/app", "main"),
	F.key("https://other.example/gitea", "team/app", "main"),
	F.key("https://git.example/gitea", "team/other", "main"),
	F.key("https://git.example/gitea", "team/app", "other"),
	F.key("https://git.example/gitea", "team/app:main", ""),
} do equal(key == other, false) end

equal(F.key("a:b", "c", "d" ) == F.key("a", "b:c", "d"), false)
equal(F.key("https://user:secret@git.example/gitea?token=private#fragment", "team/app", "main"), key)
equal(F.key("https://user:other@git.example/gitea", "team/app", "main"), key)

-- Restoration rejects corruption instead of resetting a baseline and replaying old failures.
local emptyStore, restoreError = F.restore(nil)
assert(emptyStore)
equal(restoreError, nil)
equal(emptyStore.version, 1)
equal(size(emptyStore.scopes), 0)
for _, invalid in {
	false, 1, "bad", {}, { version = 2, scopes = {} }, { version = 1 },
	{ version = 1, scopes = "bad" }, { version = 1, scopes = {}, extra = true },
	{ version = 1, scopes = { [1] = { watermark = 0, acks = {} } } },
	{ version = 1, scopes = { [""] = { watermark = 0, acks = {} } } },
	{ version = 1, scopes = { [key] = false } },
	{ version = 1, scopes = { [key] = { watermark = -1, acks = {} } } },
	{ version = 1, scopes = { [key] = { watermark = 0.5, acks = {} } } },
	{ version = 1, scopes = { [key] = { watermark = math.huge, acks = {} } } },
	{ version = 1, scopes = { [key] = { watermark = 0 / 0, acks = {} } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = false } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = {}, runs = {} } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { [1] = 0 } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { bad = 0 } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { ["01"] = 0 } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { ["0"] = 0 } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { ["2"] = 0 } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { ["1"] = -1 } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { ["1"] = 1 } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { ["1"] = 2.5 } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { ["1"] = "2" } } } },
	{ version = 1, scopes = { [key] = { watermark = 1, acks = { ["1"] = math.huge } } } },
} do
	local restored, err = F.restore(invalid)
	equal(restored, nil)
	equal(type(err), "string")
	equal(#(err or "") > 0, true)
end

-- The first successful snapshot silently acknowledges historical terminal attempts only.
local historical = { run(10, "failure", 1), run(9, "timed_out", 2), run(500, "failure", 1, "other") }
local baseline, firstEvents = F.reduce(nil, "main", historical)
events(firstEvents, {})
equal(baseline.watermark, 10)
equal(baseline.acks["10"], nil)
equal(baseline.acks["9"], 2)
equal(size(baseline.acks), 1)
local repeated, repeatedEvents = F.reduce(baseline, "main", historical)
equal(repeated, baseline)
equal(repeated.acks, baseline.acks)
events(repeatedEvents, {})

-- Initial active attempt 1 must retain its zero threshold through a persisted reload.
local active, activeEvents = F.reduce(nil, "main", { run(20, "in_progress", 1), run(19, "queued", 2) })
events(activeEvents, {})
equal(active.acks["20"], 0)
equal(active.acks["19"], nil)
local stored = { version = 1, scopes = { [key] = { watermark = active.watermark, acks = table.clone(active.acks) } } }
local restored, err = F.restore(stored)
assert(restored)
equal(err, nil)
equal(restored, stored)
local stillActive, stillEvents = F.reduce(restored.scopes[key], "main", { run(20, "in_progress", 1), run(19, "queued", 2) })
equal(stillActive, restored.scopes[key])
events(stillEvents, {})
local ended, endedEvents = F.reduce(stillActive, "main", { run(20, "completed", 1, nil, nil, "failure"), run(19, "timed_out", 2) })
events(endedEvents, { 19, 20 })
equal(ended.acks["20"], nil)
equal(ended.acks["19"], 2)
equal(stillActive.acks["20"], 0)
equal(stillActive.acks["19"], nil)
local endedAgain, endedAgainEvents = F.reduce(ended, "main", endedEvents)
equal(endedAgain, ended)
events(endedAgainEvents, {})
local reloadStore, reloadError = F.restore({ version = 1, scopes = { [key] = { watermark = ended.watermark, acks = table.clone(ended.acks) } } })
assert(reloadStore)
equal(reloadError, nil)
local afterReload, reloadEvents = F.reduce(reloadStore.scopes[key], "main", endedEvents)
equal(afterReload, reloadStore.scopes[key])
events(reloadEvents, {})

-- New short jobs may finish between polls: compare against the ORIGINAL watermark.
local beforeShort = table.freeze({ watermark = 20, acks = table.freeze({}) })
local shortFailure = run(21, "failure", 1)
local short, shortEvents = F.reduce(beforeShort, "main", { run(22, "success", 1), shortFailure })
events(shortEvents, { 21 })
equal(shortEvents[1], shortFailure)
equal(short.watermark, 22)
equal(short.acks, beforeShort.acks)
equal(beforeShort.watermark, 20)
local shortAgain, shortAgainEvents = F.reduce(short, "main", { shortFailure, run(22, "success", 1) })
equal(shortAgain, short)
events(shortAgainEvents, {})

-- Consume real normalized runs: dropping run_attempt would suppress the second failure.
local function normalized(status: string, runAttempt: number): any
	local value = model.run({ id = 30, run_number = 7, path = "build.yml", head_branch = "main", status = status, run_attempt = runAttempt })
	assert(value)
	return value
end
local nativeBaseline = F.reduce(nil, "main", { normalized("queued", 1) })
local nativeFailure, nativeFirstEvents = F.reduce(nativeBaseline, "main", { normalized("failure", 1) })
events(nativeFirstEvents, { 30 })
local nativeRerunning, nativeRunningEvents = F.reduce(nativeFailure, "main", { normalized("in_progress", 2) })
events(nativeRunningEvents, {})
equal(nativeRerunning, nativeFailure)
local nativeRerun, nativeSecondEvents = F.reduce(nativeRerunning, "main", { normalized("failure", 2) })
events(nativeSecondEvents, { 30 })
equal(nativeRerun.acks["30"], 2)
local nativeRepeated, nativeRepeatedEvents = F.reduce(nativeRerun, "main", { normalized("failure", 2) })
equal(nativeRepeated, nativeRerun)
events(nativeRepeatedEvents, {})

-- A historical attempt 3 stays silent; attempt 4 on that same API ID is new.
local third, thirdEvents = F.reduce(nil, "main", { run(40, "failure", 3) })
events(thirdEvents, {})
equal(third.acks["40"], 3)
local fourthActive, fourthActiveEvents = F.reduce(third, "main", { run(40, "queued", 4) })
equal(fourthActive, third)
events(fourthActiveEvents, {})
local fourth, fourthEvents = F.reduce(fourthActive, "main", { run(40, "failure", 4) })
events(fourthEvents, { 40 })
equal(fourth.acks["40"], 4)
local stale, staleEvents = F.reduce(fourth, "main", { run(40, "failure", 2) })
equal(stale, fourth)
events(staleEvents, {})
local fifth, fifthEvents = F.reduce(fourth, "main", { run(40, "success", 5) })
events(fifthEvents, {})
equal(fifth.acks["40"], 5)
local fifthFailure, fifthFailureEvents = F.reduce(fifth, "main", { run(40, "failure", 5) })
equal(fifthFailure, fifth)
events(fifthFailureEvents, {})

-- An unseen active rerun acknowledges earlier attempts, not its unfinished attempt.
local initialRerun = F.reduce(nil, "main", { run(45, "running", 3) })
equal(initialRerun.acks["45"], 2)
local finishedRerun, finishedRerunEvents = F.reduce(initialRerun, "main", { run(45, "failure", 3) })
events(finishedRerunEvents, { 45 })
equal(finishedRerun.acks["45"], 3)
local jumped, jumpedEvents = F.reduce(finishedRerun, "main", { run(45, "queued", 6) })
events(jumpedEvents, {})
equal(jumped.acks["45"], 5)
local jumpedFailure, jumpedFailureEvents = F.reduce(jumped, "main", { run(45, "failure", 6) })
events(jumpedFailureEvents, { 45 })
equal(jumpedFailure.acks["45"], 6)

-- Interleaved workflows and branches cannot hide an older workflow's rerun.
local interleaved = F.reduce(nil, "main", { run(100, "success", 1, nil, "tests.yml"), run(90, "failure", 1, nil, "deploy.yml") })
local mixed, mixedEvents = F.reduce(interleaved, "main", {
	run(104, "failure", 1, "other", "deploy.yml"),
	run(103, "failure", 1, nil, "deploy.yml"),
	run(102, "success", 1, nil, "tests.yml"),
	run(101, "timed_out", 1, nil, "lint.yml"),
	run(90, "failure", 2, nil, "deploy.yml"),
	run(80, "failure", 1, nil, "old.yml"),
})
events(mixedEvents, { 90, 101, 103 })
equal(mixed.watermark, 103)
equal(mixed.acks["90"], 2)
equal(size(mixed.acks), 1)
local foreignOnly, foreignEvents = F.reduce(mixed, "main", { run(999, "failure", 9, "other") })
equal(foreignOnly, mixed)
events(foreignEvents, {})
local otherBaseline = F.reduce(nil, "other", { run(104, "queued", 1, "other"), run(500, "failure", 1) })
equal(otherBaseline.watermark, 104)
local otherEnded, otherEvents = F.reduce(otherBaseline, "other", { run(104, "failure", 1, "other") })
events(otherEvents, { 104 })
equal(otherEnded.watermark, 104)
equal(otherBaseline.acks["104"], 0)

-- Nonfailure terminal codes acknowledge attempts; warnings/unknowns remain unfinished.
for _, code in { "success", "cancelled", "canceled", "skipped", "neutral", "completed" } do
	local state, notices = F.reduce({ watermark = 0, acks = {} }, "main", { run(1, code, 2) })
	events(notices, {})
	equal(state.acks["1"], 2)
	local same, laterNotices = F.reduce(state, "main", { run(1, "failure", 2) })
	equal(same, state)
	events(laterNotices, {})
end
for _, code in { "unknown", "action_required", "blocked", "warning", "", "in_progress", "queued" } do
	local state, notices = F.reduce(nil, "main", { run(1, code, 1) })
	events(notices, {})
	equal(state.acks["1"], 0)
	local still, repeatedNotices = F.reduce(state, "main", { run(1, code, 1) })
	equal(still, state)
	events(repeatedNotices, {})
	local failed, laterNotices = F.reduce(state, "main", { run(1, "failure", 1) })
	events(laterNotices, { 1 })
	equal(failed.acks["1"], nil)
end
for _, invalidAttempt in { false, "2", 0, -1, 1.5, math.huge, -math.huge, 0 / 0 } do
	local state, notices = F.reduce({ watermark = 0, acks = {} }, "main", { run(1, "failure", invalidAttempt) })
	events(notices, { 1 })
	equal(size(state.acks), 0)
end
local missingAttempt, missingEvents = F.reduce({ watermark = 0, acks = {} }, "main", { run(1, "failure", nil) })
events(missingEvents, { 1 })
equal(size(missingAttempt.acks), 0)
local effective, effectiveEvents = F.reduce({ watermark = 0, acks = {} }, "main", {
	run(2, "in_progress", 1, nil, nil, "failure"), run(1, "completed", 1, nil, nil, "timed_out"),
})
events(effectiveEvents, { 1 })
equal(effective.acks["2"], 0)

-- Empty successful snapshots create a baseline once and preserve existing sparse entries.
local empty, emptyEvents = F.reduce(nil, "main", {})
events(emptyEvents, {})
equal(empty.watermark, 0)
equal(size(empty.acks), 0)
local emptyAgain, emptyAgainEvents = F.reduce(empty, "main", {})
equal(emptyAgain, empty)
events(emptyAgainEvents, {})
local notHistorical, notHistoricalEvents = F.reduce(empty, "main", { run(1, "failure", 1) })
events(notHistoricalEvents, { 1 })
equal(notHistorical.watermark, 1)
local absent, absentEvents = F.reduce(active, "main", {})
equal(absent, active)
equal(absent.acks["20"], 0)
events(absentEvents, {})

-- Keep only exceptions: ordinary completed history does not grow a full-run ledger.
local many = {}
for id = 1, 128 do table.insert(many, run(id, "success", 1)) end
local compact, compactEvents = F.reduce(nil, "main", many)
events(compactEvents, {})
equal(compact.watermark, 128)
equal(size(compact.acks), 0)
local compactActive = F.reduce(compact, "main", { run(129, "queued", 1) })
equal(compactActive.acks["129"], 0)
local compactEnded, compactEndedEvents = F.reduce(compactActive, "main", { run(129, "success", 1) })
events(compactEndedEvents, {})
equal(size(compactEnded.acks), 0)
equal(compactActive.acks["129"], 0)
local compactRerun = F.reduce(compactEnded, "main", { run(1, "success", 2) })
equal(size(compactRerun.acks), 1)
equal(compactRerun.acks["1"], 2)
local compactRestored, compactError = F.restore({ version = 1, scopes = { [key] = compactRerun } })
assert(compactRestored)
equal(compactError, nil)
equal(compactRestored.scopes[key], compactRerun)

-- Frozen input/state catches in-place mutation, including sort and sparse-map edits.
local frozenRun = table.freeze(run(6, "failure", 1))
local frozenRuns = table.freeze({ table.freeze(run(9, "failure", 2)), frozenRun })
local frozenAcks = table.freeze({ ["6"] = 0, ["3"] = 3 })
local frozenState = table.freeze({ watermark = 6, acks = frozenAcks })
local immutable, immutableEvents = F.reduce(frozenState, "main", frozenRuns)
events(immutableEvents, { 6, 9 })
equal(immutable.watermark, 9)
equal(immutable.acks["6"], nil)
equal(immutable.acks["9"], 2)
equal(immutable.acks["3"], 3)
equal(frozenState.watermark, 6)
equal(frozenAcks["6"], 0)
equal(frozenAcks["9"], nil)
equal(frozenRuns[1].id, 9)
equal(frozenRun.status, "failure")

-- Messages remain one-line UTF-8, include all identities, and obey the byte limit.
local message = F.message("team/app", "feature/a", "部署😀", { id = 3093, run_number = 629 })
for _, text in { "构建失败", "team/app", "feature/a", "部署😀", "#629" } do
	equal(message:find(text, 1, true) ~= nil, true)
end
equal(message:find("#3093", 1, true), nil)
local cleaned = F.message("team\0/app\n", "feat\r\t\127\194\133", "build\226\128\168\226\128\169", { id = 1, run_number = "7\n8" })
equal(cleaned:find("[%z\1-\31\127]"), nil)
equal(cleaned:find("\194[\128-\159]"), nil)
equal(cleaned:find("\226\128[\168\169]"), nil)
equal(cleaned:find("team /app ", 1, true) ~= nil, true)
equal(cleaned:find("#7 8", 1, true) ~= nil, true)
for _, character in { "a", "仓", "😀" } do
	for extra = 0, 3 do
		local long = string.rep(character, 2100) .. string.rep("x", extra)
		for field = 1, 3 do
			local values = { "repo", "branch", "workflow" }
			values[field] = long
			local notice = F.message(values[1], values[2], values[3], { run_number = 42 })
			equal(#notice <= 2048, true)
			equal(utf8.len(notice) ~= nil, true)
			equal(notice:find("…", 1, true) ~= nil, true)
			equal(notice:find("#42", 1, true) ~= nil, true)
			for index, value in values do
				if index ~= field then equal(notice:find(value, 1, true) ~= nil, true) end
			end
		end
		local allLong = F.message("repo-" .. long, "branch-" .. long, "workflow-" .. long, { run_number = 42 })
		equal(#allLong <= 2048, true)
		equal(utf8.len(allLong) ~= nil, true)
		for _, text in { "repo-", "branch-", "workflow-", "#42" } do equal(allLong:find(text, 1, true) ~= nil, true) end
	end
end
local longNumber = F.message("repo", "main", "build", { run_number = string.rep("9", 3000) })
equal(#longNumber <= 2048, true)
equal(utf8.len(longNumber) ~= nil, true)
equal(F.message("repo", "main", "build", { id = 12 }):find("#12", 1, true) ~= nil, true)

print(string.format("PASS: %d failure ledger, rerun, persistence and UTF-8 assertions", checks))

--!strict
local live = require("../lib/live")
local checks = 0
local function equal(actual: any, expected: any)
	assert(actual == expected, string.format("expected %s, got %s", tostring(expected), tostring(actual)))
	checks += 1
end

local function line(index: number, message: string): any
	return { index = index, message = message, timestamp = 0 }
end

local function batch(step: number, cursor: number, started: number, lines: { any }?): any
	return { step = step, cursor = cursor, started = started, lines = lines or {} }
end

local function response(statuses: { string }, done: boolean, batches: { any }?, job_status: string?): any
	local steps = {}
	for i, status in statuses do
		table.insert(steps, { summary = "Step " .. tostring(i), duration = "1s", status = status })
	end
	return {
		state = { run = { done = done, status = if done then "completed" else "running", jobs = {} }, currentJob = { title = "Build", detail = "", steps = steps, status = job_status } },
		logs = { stepsLog = batches or {} },
	}
end

local MAX_BYTES = 128 * 1024

-- New jobs are independent, pollable before the first response, and have no text.
local a, b = live.new(11), live.new(12)
equal(a.job_id, 11)
equal(b.job_id, 12)
equal(a.loaded, false)
equal(a.loading, false)
equal(a.error, nil)
equal(a.done, false)
equal(a.at, nil)
equal(a.last_request, 0)
equal(a.request_id, 0)
equal(live.active(a), true)
equal(live.text(a, 0), "")
equal(#live.cursors(a), 0)
equal(live.toggle(a, 0), false)

-- Sort by server index, keep the first duplicate, and append overlapping batches once.
a.loading, a.error = true, "old request failed"
live.apply(a, response({ "running" }, false, {
	batch(0, 10, 100, { line(2, "two"), line(0, "zero"), line(1, "one"), line(1, "duplicate") }),
}), 5)
equal(a.loaded, true)
equal(a.loading, false)
equal(a.error, nil)
equal(a.at, 5)
equal(a.done, false)
equal(a.steps[1].summary, "Step 1")
equal(a.steps[1].status, "running")
equal(a.logs[0].started, 100)
equal(a.logs[0].cursor, 10)
equal(a.logs[0].truncated, false)
equal(live.text(a, 0), "zero\none\ntwo")
equal(a.logs[0].bytes, #live.text(a, 0))
equal(#a.logs[0].lines, 3)
equal(b.logs[0], nil)
equal(b.expanded[0], nil)
local repeated = response({ "running" }, false, {
	batch(0, 10, 100, { line(2, "two"), line(0, "zero"), line(1, "one"), line(1, "duplicate") }),
})
live.apply(a, repeated, 6)
live.apply(a, repeated, 7)
equal(live.text(a, 0), "zero\none\ntwo")
equal(#a.logs[0].lines, 3)
live.apply(a, response({ "running" }, false, {
	batch(0, 20, 100, { line(2, "overlap"), line(4, "four"), line(3, "three") }),
}), 8)
equal(live.text(a, 0), "zero\none\ntwo\nthree\nfour")
equal(a.logs[0].cursor, 20)
-- Equal cursors can contain previously unseen indices; repeated indices stay immutable.
live.apply(a, response({ "running" }, false, {
	batch(0, 20, 100, { line(4, "changed"), line(5, "five"), line(5, "duplicate") }),
}), 9)
equal(live.text(a, 0), "zero\none\ntwo\nthree\nfour\nfive")
equal(#a.logs[0].lines, 6)

-- A rollback cannot append data or consume indices; an empty forward batch still advances.
live.apply(a, response({ "running" }, false, { batch(0, 19, 100, { line(6, "stale") }) }), 10)
equal(a.logs[0].cursor, 20)
equal(live.text(a, 0), "zero\none\ntwo\nthree\nfour\nfive")
live.apply(a, response({ "running" }, false, { batch(0, 21, 100, { line(6, "six") }) }), 11)
equal(live.text(a, 0), "zero\none\ntwo\nthree\nfour\nfive\nsix")
live.apply(a, response({ "running" }, false, { batch(0, 22, 100) }), 12)
equal(a.logs[0].cursor, 22)
equal(#a.logs[0].lines, 7)
equal(a.logs[0].bytes, #live.text(a, 0))
equal(live.cursors(a)[1].cursor, 22)

-- A changed start must refetch from zero, never adopt the former request's cursor.
live.apply(a, response({ "running" }, false, { batch(0, 100, 100) }), 12.5)
equal(live.toggle(a, 0), false)
-- Gitea echoes an invalid old cursor with empty lines when the new stream is shorter.
live.apply(a, response({ "running" }, false, { batch(0, 100, 200) }), 13)
equal(a.logs[0].started, 200)
equal(a.logs[0].cursor, 0)
equal(live.text(a, 0), "")
equal(#a.logs[0].lines, 0)
equal(a.expanded[0], false)
equal(live.toggle(a, 0), true)
equal(live.cursors(a)[1].cursor, 0)
equal(live.toggle(a, 0), false)
live.apply(a, response({ "running" }, false, { batch(0, 2, 200, { line(1, "new one"), line(2, "new two") }) }), 13.5)
equal(a.logs[0].cursor, 2)
equal(live.text(a, 0), "new one\nnew two")
equal(#a.logs[0].lines, 2)
equal(a.expanded[0], false)
live.apply(a, response({ "running" }, false, { batch(0, 0, 300) }), 14)
equal(a.logs[0].started, 300)
equal(a.logs[0].cursor, 0)
equal(live.text(a, 0), "")
equal(a.logs[0].bytes, 0)
equal(#a.logs[0].lines, 0)
-- Any changed start resets, even a lower timestamp or a seemingly valid cursor.
live.apply(a, response({ "running" }, false, { batch(0, 1, 250, { line(1, "different start") }) }), 15)
equal(live.text(a, 0), "")
equal(a.logs[0].started, 250)
equal(a.logs[0].cursor, 0)
live.apply(a, response({ "running" }, false, { batch(0, 1, 250, { line(1, "different start") }) }), 15.5)
equal(live.text(a, 0), "different start")
equal(a.logs[0].cursor, 1)

-- A longer new stream can return a nonempty suffix from the old cursor: discard it too.
local prefixed = live.new(26)
live.apply(prefixed, response({ "running" }, false, { batch(0, 3, 3, { line(1, "old one"), line(2, "old two"), line(3, "old three") }) }), 1)
live.apply(prefixed, response({ "running" }, false, { batch(0, 5, 4, { line(4, "four"), line(5, "five") }) }), 2)
equal(prefixed.logs[0].started, 4)
equal(prefixed.logs[0].cursor, 0)
equal(prefixed.logs[0].bytes, 0)
equal(live.text(prefixed, 0), "")
equal(live.cursors(prefixed)[1].cursor, 0)
live.apply(prefixed, response({ "running" }, false, { batch(0, 5, 4, {
	line(1, "one"), line(2, "two"), line(3, "three"), line(4, "four"), line(5, "five"),
}) }), 3)
equal(live.text(prefixed, 0), "one\ntwo\nthree\nfour\nfive")
equal(prefixed.logs[0].cursor, 5)
equal(#prefixed.logs[0].lines, 5)

-- Empty responses/logs are useful state updates, not errors or phantom lines.
local empty = live.new(13)
live.apply(empty, response({}, false), 16)
equal(empty.loaded, true)
equal(#empty.steps, 0)
equal(#live.cursors(empty), 0)
equal(live.text(empty, 0), "")
live.apply(empty, response({ "running" }, false), 17)
equal(empty.expanded[0], true)
equal(live.cursors(empty)[1].cursor, 0)
live.apply(empty, response({ "running" }, false, { batch(0, 8, 1) }), 18)
equal(empty.logs[0].cursor, 8)
equal(empty.logs[0].bytes, 0)
equal(live.text(empty, 0), "")
live.apply(empty, response({ "running" }, false, { batch(0, 9, 1, { line(0, "") }) }), 19)
equal(#empty.logs[0].lines, 1)
equal(empty.logs[0].bytes, 0)
equal(live.text(empty, 0), "")
live.apply(empty, response({ "running" }, false, { batch(0, 10, 1, { line(1, "") }) }), 20)
equal(#empty.logs[0].lines, 2)
equal(empty.logs[0].bytes, 1)
equal(live.text(empty, 0), "\n")

-- Requests are zero-based and stable in step order, independent of toggle order.
local ordered = live.new(14)
live.apply(ordered, response({ "queued", "queued", "queued" }, false), 21)
equal(live.toggle(ordered, 2), true)
equal(live.toggle(ordered, 0), true)
ordered.expanded[99] = true
ordered.expanded[-1] = true
local cursors = live.cursors(ordered)
equal(#cursors, 2)
equal(cursors[1].step, 0)
equal(cursors[1].cursor, 0)
equal(cursors[1].expanded, true)
equal(cursors[2].step, 2)
equal(cursors[2].cursor, 0)
equal(live.toggle(ordered, -1), false)
equal(live.toggle(ordered, 3), false)
equal(live.toggle(ordered, 0.5), false)
equal(#live.cursors(ordered), 2)

-- Steps auto-open only when running, and manual choices survive later polls/transitions.
local running = live.new(15)
live.apply(running, response({ "queued", "queued", "queued" }, false), 22)
equal(#live.cursors(running), 0)
equal(live.toggle(running, 0), true)
equal(live.toggle(running, 0), false)
live.apply(running, response({ "running", "in_progress", "queued" }, false), 23)
equal(running.expanded[0], false)
equal(running.expanded[1], true)
equal(running.expanded[2], nil)
equal(live.toggle(running, 1), false)
live.apply(running, response({ "success", "in_progress", "running" }, false), 24)
equal(running.expanded[1], false)
equal(running.expanded[2], true)
live.apply(running, response({ "success", "success", "success" }, false), 25)
live.apply(running, response({ "running", "running", "running" }, false), 26)
equal(running.expanded[0], false)
equal(running.expanded[1], false)
equal(running.expanded[2], true)
equal(live.toggle(running, 1), true)
live.apply(running, response({ "running", "running", "running" }, false), 27)
equal(running.expanded[1], true)

-- A completed job first opens only its first failed step, requesting logs next round.
local failed = live.new(16)
live.apply(failed, response({ "success", "failure", "failure", "skipped" }, true), 28)
equal(live.active(failed), false)
equal(failed.done, true)
equal(failed.expanded[0], nil)
equal(failed.expanded[1], true)
equal(failed.expanded[2], nil)
equal(#live.cursors(failed), 1)
equal(live.cursors(failed)[1].step, 1)
equal(live.cursors(failed)[1].cursor, 0)
equal(live.text(failed, 1), "")
live.apply(failed, response({ "success", "failure", "failure", "skipped" }, true, { batch(1, 5, 1, { line(0, "compile failed") }) }), 29)
equal(live.text(failed, 1), "compile failed")
equal(live.toggle(failed, 1), false)
live.apply(failed, response({ "success", "failure", "failure", "skipped" }, true), 30)
equal(failed.expanded[1], false)
equal(failed.expanded[2], nil)
local passed = live.new(17)
live.apply(passed, response({ "success", "skipped" }, true), 31)
equal(#live.cursors(passed), 0)
-- A terminal current job stops polling even while other jobs keep the run active.
local job_done = live.new(18)
live.apply(job_done, response({ "running", "failure", "failure", "skipped" }, false, nil, "failure"), 32)
equal(job_done.done, true)
equal(live.active(job_done), false)
equal(job_done.expanded[0], nil)
equal(job_done.expanded[1], true)
equal(job_done.expanded[2], nil)
equal(#live.cursors(job_done), 1)
equal(live.cursors(job_done)[1].step, 1)
local job_passed = live.new(27)
live.apply(job_passed, response({ "success", "running" }, false, nil, "success"), 32.1)
equal(job_passed.done, true)
equal(live.active(job_passed), false)
equal(job_passed.expanded[1], nil)
equal(#live.cursors(job_passed), 0)
local job_running = live.new(28)
live.apply(job_running, response({ "running" }, false, nil, "running"), 32.2)
equal(job_running.done, false)
equal(live.active(job_running), true)
equal(job_running.expanded[0], true)
-- Missing job status still falls back to run.done rather than guessing from steps.
local status_missing = live.new(29)
live.apply(status_missing, response({ "failure", "skipped" }, false), 32.3)
equal(status_missing.done, false)
equal(live.active(status_missing), true)
equal(#live.cursors(status_missing), 0)
local unfinished = live.new(19)
live.apply(unfinished, response({ "failure", "queued" }, false), 33)
equal(#live.cursors(unfinished), 0)

-- Shorter step lists remove orphaned buffers and UI choices, even with stale log entries.
local shorter = live.new(20)
live.apply(shorter, response({ "running", "running", "running" }, false, {
	batch(0, 10, 1, { line(0, "keep") }), batch(1, 20, 1, { line(0, "remove one") }), batch(2, 30, 1, { line(0, "remove two") }),
}), 34)
equal(live.toggle(shorter, 2), false)
live.apply(shorter, response({ "running" }, false, { batch(2, 40, 1, { line(1, "orphan") }) }), 35)
equal(live.text(shorter, 0), "keep")
equal(live.text(shorter, 1), "")
equal(live.text(shorter, 2), "")
equal(shorter.logs[1], nil)
equal(shorter.logs[2], nil)
equal(shorter.expanded[1], nil)
equal(shorter.expanded[2], nil)
equal(#live.cursors(shorter), 1)
live.apply(shorter, response({ "running", "running", "running" }, false), 36)
equal(shorter.expanded[1], true)
equal(shorter.expanded[2], true)
equal(live.cursors(shorter)[1].cursor, 10)
equal(live.cursors(shorter)[2].cursor, 0)
equal(live.cursors(shorter)[3].cursor, 0)
live.apply(shorter, response({}, true), 37)
equal(live.text(shorter, 0), "")
equal(#live.cursors(shorter), 0)
equal(live.active(shorter), false)

-- Keep a contiguous UTF-8 suffix: a clipped message discards all older messages too.
local unicode = live.new(21)
live.apply(unicode, response({ "running" }, false, { batch(0, 1, 1, { line(0, "a") }) }), 38)
local chinese = string.rep("你", MAX_BYTES // 3 + 1)
local chinese_tail = string.rep("你", MAX_BYTES // 3)
live.apply(unicode, response({ "running" }, false, { batch(0, 900000, 1, { line(1, chinese) }) }), 39)
equal(live.text(unicode, 0), chinese_tail)
equal(unicode.logs[0].bytes, #chinese_tail)
equal(#unicode.logs[0].lines, 1)
equal(unicode.logs[0].truncated, true)
equal(unicode.logs[0].cursor, 900000)
equal(utf8.len(live.text(unicode, 0)), MAX_BYTES // 3)
local emoji_tail = string.rep("😀", MAX_BYTES // 4)
live.apply(unicode, response({ "running" }, false, { batch(0, 1, 2, { line(0, "prefix" .. emoji_tail) }) }), 40)
equal(live.text(unicode, 0), "")
equal(unicode.logs[0].cursor, 0)
equal(unicode.logs[0].truncated, false)
live.apply(unicode, response({ "running" }, false, { batch(0, 1, 2, { line(0, "prefix" .. emoji_tail) }) }), 40.5)
equal(live.text(unicode, 0), emoji_tail)
equal(unicode.logs[0].bytes, MAX_BYTES)
equal(utf8.len(live.text(unicode, 0)), MAX_BYTES // 4)
equal(unicode.logs[0].cursor, 1)
-- Byte trimming can cut the oldest retained message, but never a code point.
local across = live.new(22)
local ascii_tail = string.rep("a", MAX_BYTES - 5)
live.apply(across, response({ "running" }, false, { batch(0, 30, 1, { line(0, "你" .. ascii_tail), line(1, "尾") }) }), 41)
equal(live.text(across, 0), ascii_tail .. "\n尾")
equal(across.logs[0].bytes, MAX_BYTES - 1)
equal(across.logs[0].bytes, #live.text(across, 0))
equal(across.logs[0].truncated, true)
equal(utf8.len(live.text(across, 0)), #ascii_tail + 2)

-- Exactly the byte budget fits; separators count, and a reset clears truncation.
local exact = live.new(23)
live.apply(exact, response({ "running" }, false, { batch(0, 100, 1, { line(0, string.rep("x", MAX_BYTES)) }) }), 42)
equal(exact.logs[0].bytes, MAX_BYTES)
equal(exact.logs[0].truncated, false)
live.apply(exact, response({ "running" }, false, { batch(0, 101, 1, { line(1, "") }) }), 43)
equal(live.text(exact, 0), string.rep("x", MAX_BYTES - 1) .. "\n")
equal(exact.logs[0].bytes, MAX_BYTES)
equal(exact.logs[0].truncated, true)
live.apply(exact, response({ "running" }, false, { batch(0, 0, 2) }), 44)
equal(live.text(exact, 0), "")
equal(exact.logs[0].truncated, false)
equal(exact.logs[0].bytes, 0)
equal(exact.logs[0].cursor, 0)

-- Large batches retain the last 2000 server lines, not 2000 lines per response.
local many = live.new(24)
local lines = {}
for i = 0, 5000 do table.insert(lines, line(i, tostring(i))) end
live.apply(many, response({ "running" }, false, { batch(0, 800000, 1, lines) }), 45)
local expected = {}
for i = 3001, 5000 do table.insert(expected, tostring(i)) end
equal(live.text(many, 0), table.concat(expected, "\n"))
equal(#many.logs[0].lines, 2000)
equal(many.logs[0].bytes, #live.text(many, 0))
equal(many.logs[0].truncated, true)
equal(many.logs[0].cursor, 800000)
live.apply(many, response({ "running" }, false, { batch(0, 800001, 1, { line(0, "discarded duplicate"), line(5000, "overlap"), line(5001, "5001") }) }), 46)
equal(#many.logs[0].lines, 2000)
equal(many.logs[0].lines[1], "3002")
equal(many.logs[0].lines[2000], "5001")
equal(many.logs[0].bytes, #live.text(many, 0))
live.apply(many, response({ "running" }, false, { batch(0, 800001, 1, { line(5001, "5001") }) }), 47)
equal(#many.logs[0].lines, 2000)
equal(many.logs[0].lines[1], "3002")

-- Both limits apply together; the server cursor never becomes a retained byte count.
local dense = live.new(25)
local dense_lines = {}
for i = 0, 4999 do table.insert(dense_lines, line(i, string.rep("z", 100))) end
live.apply(dense, response({ "running" }, false, { batch(0, 999999, 1, dense_lines) }), 48)
equal(dense.logs[0].bytes, MAX_BYTES)
equal(#live.text(dense, 0), MAX_BYTES)
equal(#dense.logs[0].lines <= 2000, true)
equal(dense.logs[0].lines[#dense.logs[0].lines], string.rep("z", 100))
equal(dense.logs[0].truncated, true)
equal(live.cursors(dense)[1].cursor, 999999)
print(string.format("PASS: %d live-step and incremental-log assertions", checks))

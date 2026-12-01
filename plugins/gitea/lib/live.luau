--!strict
local L = {}
local MAX_BYTES = 128 * 1024
local MAX_LINES = 2000
local FAILED = { failure = true, timed_out = true, action_required = true }
local TERMINAL = {
	success = true, failure = true, cancelled = true, canceled = true, skipped = true,
	timed_out = true, action_required = true, neutral = true, completed = true,
}

function L.new(job_id: number): any
	return {
		job_id = job_id, steps = {}, logs = {}, expanded = {}, loaded = false,
		loading = false, error = nil, done = false, at = nil, last_request = 0, request_id = 0,
		_manual = {}, _seen_running = {},
	}
end

local function valid_step(live: any, step: number): boolean
	return step >= 0 and step % 1 == 0 and step < #live.steps
end

function L.cursors(live: any): { any }
	local cursors = {}
	for i = 1, #live.steps do
		local step = i - 1
		if live.expanded[step] == true then
			local buffer = live.logs[step]
			table.insert(cursors, { step = step, cursor = if buffer then buffer.cursor else 0, expanded = true })
		end
	end
	return cursors
end

-- Keep the suffix, advancing past continuation bytes rather than splitting UTF-8.
local function suffix(text: string, bytes: number): string
	if #text <= bytes then return text end
	local first = #text - bytes + 1
	while first <= #text do
		local byte = string.byte(text, first)
		if byte < 0x80 or byte >= 0xC0 then break end
		first += 1
	end
	return string.sub(text, first)
end

local function compact(lines: any, head: number, tail: number): number
	local count = tail - head + 1
	table.move(lines, head, tail, 1)
	for i = count + 1, tail do lines[i] = nil end
	return count
end

local function merge(buffer: any, batch: any)
	-- A cursor rollback within the same start is a stale response, not a reset.
	if batch.cursor < buffer.cursor then return end
	local incoming = batch.lines
	local order: { number }? = nil
	for i = 2, #incoming do
		if incoming[i].index < incoming[i - 1].index then
			-- Normal server batches need no copy or sort. Ties keep their first occurrence.
			local sorted = table.create(#incoming)
			for j = 1, #incoming do sorted[j] = j end
			table.sort(sorted, function(a: number, b: number): boolean
				local ai, bi = incoming[a].index, incoming[b].index
				return if ai ~= bi then ai < bi else a < b
			end)
			order = sorted
			break
		end
	end

	local lines = buffer.lines
	local head, tail, count = 1, #lines, #lines
	local bytes, changed = buffer.bytes, false
	for i = 1, #incoming do
		local line = incoming[if order then order[i] else i]
		-- Indices are append-only within one start, including entries already truncated.
		if line.index > buffer.last_index then
			buffer.last_index = line.index
			local message = line.message
			if #message > MAX_BYTES then
				message = suffix(message, MAX_BYTES)
				buffer.truncated = true
				-- A clipped message also discards everything preceding that message.
				table.clear(lines)
				head, tail, count, bytes = 1, 0, 0, 0
			end
			-- Bound temporary storage even when a single response contains many lines.
			if tail >= MAX_LINES * 2 and head > 1 then
				tail = compact(lines, head, tail)
				head = 1
			end
			tail += 1
			lines[tail] = message
			bytes += #message + (if count > 0 then 1 else 0)
			count += 1
			changed = true
			while count > MAX_LINES or bytes > MAX_BYTES do
				local oldest = lines[head]
				if count > MAX_LINES or bytes - MAX_BYTES > #oldest then
					bytes -= #oldest + 1
					lines[head] = nil
					head += 1
					count -= 1
				else
					local kept = suffix(oldest, #oldest - (bytes - MAX_BYTES))
					lines[head] = kept
					bytes -= #oldest - #kept
				end
				buffer.truncated = true
			end
		end
	end
	if head > 1 then compact(lines, head, tail) end
	buffer.bytes = bytes
	buffer.cursor = batch.cursor
	if changed then buffer.text = nil end
end

function L.apply(live: any, response: any, now: number)
	local first = not live.loaded
	local run, job = response.state.run, response.state.currentJob
	local done = run.done or TERMINAL[job.status] == true
	live.steps = job.steps
	-- A shorter rerun must not retain orphaned logs or a former step's UI choices.
	for _, values in { live.logs, live.expanded, live._manual, live._seen_running } do
		for step in values do
			if not valid_step(live, step) then values[step] = nil end
		end
	end

	for _, batch in response.logs.stepsLog do
		local step = batch.step
		if valid_step(live, step) then
			local buffer = live.logs[step]
			-- This response used the former stream's cursor; refetch a changed start from zero.
			local restart = buffer ~= nil and buffer.started ~= batch.started
			if not buffer or restart then
				buffer = { lines = {}, bytes = 0, cursor = 0, started = batch.started, last_index = -1, truncated = false, text = "" }
				live.logs[step] = buffer
			end
			if not restart then merge(buffer, batch) end
		end
	end

	for i, step in live.steps do
		local index = i - 1
		if not done and (step.status == "running" or step.status == "in_progress") and not live._seen_running[index] then
			live._seen_running[index] = true
			if not live._manual[index] then live.expanded[index] = true end
		end
	end
	if first and done then
		for i, step in live.steps do
			if FAILED[step.status] then
				if not live._manual[i - 1] then live.expanded[i - 1] = true end
				break
			end
		end
	end
	live.loaded, live.loading, live.done, live.at, live.error = true, false, done, now, nil
end

function L.toggle(live: any, step: number): boolean
	if not valid_step(live, step) then return false end
	local expanded = live.expanded[step] ~= true
	live.expanded[step] = expanded
	live._manual[step] = true
	return expanded
end

function L.text(live: any, step: number): string
	local buffer = live.logs[step]
	if not buffer then return "" end
	if buffer.text == nil then buffer.text = table.concat(buffer.lines, "\n") end
	return buffer.text
end

function L.active(live: any): boolean
	return not live.done
end

return L

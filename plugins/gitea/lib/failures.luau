--!strict
local model = require("./model")
local F = {}

type Scope = { watermark: number, acks: { [string]: number } }
type Store = { version: number, scopes: { [string]: Scope } }

local TERMINAL = {
	failure = true, timed_out = true, success = true, cancelled = true,
	canceled = true, skipped = true, neutral = true, completed = true,
}

local function integer(value: any, minimum: number): boolean
	return type(value) == "number" and value == value and value < math.huge and value >= minimum and value % 1 == 0
end

local function attempt(run: any): number
	return if integer(run.run_attempt, 1) then run.run_attempt else 1
end

function F.key(base: string, repo: string, branch: string): string
	-- The host supplies a validated base; never retain URL credentials even if called directly.
	local origin = (base:match("^[^?#]*") or ""):gsub("^(%a[%w+.-]*://)[^/]*@", "%1")
	return tostring(#origin) .. ":" .. origin .. tostring(#repo) .. ":" .. repo .. tostring(#branch) .. ":" .. branch
end

function F.restore(value: any): (Store?, string?)
	if value == nil then return { version = 1, scopes = {} }, nil end
	if type(value) ~= "table" or value.version ~= 1 or type(value.scopes) ~= "table" then
		return nil, "构建失败提醒记录必须包含 version=1 和 scopes 表"
	end
	for field in value do
		if field ~= "version" and field ~= "scopes" then return nil, "构建失败提醒记录包含未知字段" end
	end
	for key, scope in value.scopes do
		if type(key) ~= "string" or key == "" or type(scope) ~= "table" then
			return nil, "构建失败提醒记录的 scopes 必须映射非空字符串到范围记录"
		end
		if not integer(scope.watermark, 0) or type(scope.acks) ~= "table" then
			return nil, "构建失败提醒范围必须包含非负整数 watermark 和 acks 表"
		end
		for field in scope do
			if field ~= "watermark" and field ~= "acks" then return nil, "构建失败提醒范围包含未知字段" end
		end
		for id, acknowledged in scope.acks do
			local number = if type(id) == "string" then tonumber(id) else nil
			if not number or not integer(number, 1) or tostring(number) ~= id or number > scope.watermark then
				return nil, "构建失败提醒 acks 的键必须是 watermark 以内的运行 ID 字符串"
			end
			if not integer(acknowledged, 0) or acknowledged == 1 then
				return nil, "构建失败提醒 acks 必须只保存非负整数且不等于 1 的确认阈值"
			end
		end
	end
	return value, nil
end

function F.reduce(previous: Scope?, branch: string, runs: { any }): (Scope, { any })
	local oldWatermark = if previous then previous.watermark else 0
	local watermark = oldWatermark
	local acks: { [string]: number } = if previous then previous.acks else {}
	local ownAcks = previous == nil
	local events = {}
	for _, run in runs do
		if run.head_branch ~= branch then continue end
		watermark = math.max(watermark, run.id)
		local id = tostring(run.id)
		local acknowledged = acks[id]
		if acknowledged == nil then acknowledged = if run.id <= oldWatermark then 1 else 0 end
		local current = attempt(run)
		local _, _, code = model.status(run)
		local terminal = TERMINAL[code] == true
		local confirmed
		if previous then
			if (code == "failure" or code == "timed_out") and current > acknowledged then table.insert(events, run) end
			confirmed = math.max(acknowledged, if terminal then current else current - 1)
		else
			-- First successful snapshot is a baseline, but its unfinished attempts remain unacknowledged.
			confirmed = if terminal then current else current - 1
		end
		local sparse = if confirmed == 1 then nil else confirmed
		if acks[id] ~= sparse then
			if not ownAcks then acks = table.clone(acks); ownAcks = true end
			acks[id] = sparse
		end
	end
	if #events > 1 then table.sort(events, function(a, b) return a.id < b.id end) end
	if previous and watermark == oldWatermark and not ownAcks then return previous, events end
	return { watermark = watermark, acks = acks }, events
end

local MESSAGE_FORMAT = "构建失败 · 仓库 %s · 分支 %s · 工作流 %s · #%s"
local MESSAGE_OVERHEAD = #string.format(MESSAGE_FORMAT, "", "", "", "")

local function clean(value: any): string
	local text = if value == nil then "" else tostring(value)
	return (text:gsub("[%z\1-\31\127]", " "):gsub("\194[\128-\159]", " "):gsub("\226\128[\168\169]", " "))
end

local function clip(text: string, limit: number): string
	if #text <= limit then return text end
	local last = limit - #"…"
	-- The first byte excluded must not be a continuation byte of the final codepoint.
	while last > 0 do
		local nextByte = string.byte(text, last + 1) or 0
		if nextByte < 128 or nextByte >= 192 then break end
		last -= 1
	end
	return text:sub(1, last) .. "…"
end

function F.message(repo: string, branch: string, workflowName: string, run: any): string
	local number = clip(clean(run.run_number or run.id), 64)
	local fields = { clean(repo), clean(branch), clean(workflowName) }
	local budget = 2048 - MESSAGE_OVERHEAD - #number
	local share = math.floor(budget / #fields)
	local limits = {}
	local spare = budget
	for index, text in fields do
		limits[index] = math.min(#text, share)
		spare -= limits[index]
	end
	-- Give unused short-field space back to longer fields without losing any identifying field.
	for index, text in fields do
		local extra = math.min(spare, #text - limits[index])
		limits[index] += extra
		spare -= extra
		fields[index] = clip(text, limits[index])
	end
	return string.format(MESSAGE_FORMAT, fields[1], fields[2], fields[3], number)
end

return F

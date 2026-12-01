--!strict
local M = {}

function M.len(text: string): number
	local n = 0
	for _, cp in utf8.codes(text) do n += if cp > 0xFFFF then 2 else 1 end
	return n
end

local function byte_at(text: string, offset: number): number
	local units = 0
	for index, cp in utf8.codes(text) do
		local width = if cp > 0xFFFF then 2 else 1
		if units + width > offset then return index end
		units += width
	end
	return #text + 1
end

function M.splice(text: string, from: number, to: number, insert: string): (string, number)
	local length = M.len(text)
	from, to = math.clamp(math.floor(from), 0, length), math.clamp(math.floor(to), 0, length)
	if from > to then from, to = to, from end
	insert = insert:gsub("[\r\n]", " "):gsub("%z", "")
	local first, last = byte_at(text, from), byte_at(text, to)
	local prefix = string.sub(text, 1, first - 1)
	return prefix .. insert .. string.sub(text, last), M.len(prefix) + M.len(insert)
end

local function move(text: string, cursor: number, direction: number): number
	local previous, units = 0, 0
	for _, cp in utf8.codes(text) do
		local next_pos = units + (if cp > 0xFFFF then 2 else 1)
		if direction < 0 and next_pos >= cursor then return units end
		if direction > 0 and next_pos > cursor then return next_pos end
		previous, units = units, next_pos
	end
	return if direction < 0 then previous else units
end

function M.key(layer: any, key: any): boolean
	local field = layer.focus
	if not field or type(layer.fields[field]) ~= "string" then return false end
	local text = layer.fields[field]
	local cursor = math.clamp(layer.cursors[field] or M.len(text), 0, M.len(text))
	local name = key.name
	if name == "left" then cursor = move(text, cursor, -1)
	elseif name == "right" then cursor = move(text, cursor, 1)
	elseif name == "home" or (key.ctrl and name == "a") then cursor = 0
	elseif name == "end" or (key.ctrl and name == "e") then cursor = M.len(text)
	elseif key.ctrl and name == "u" then text, cursor = M.splice(text, 0, cursor, "")
	elseif key.ctrl and name == "k" then text, cursor = M.splice(text, cursor, M.len(text), "")
	elseif name == "backspace" then text, cursor = M.splice(text, move(text, cursor, -1), cursor, "")
	elseif name == "delete" then text, cursor = M.splice(text, cursor, move(text, cursor, 1), "")
	elseif name == "paste" or (not key.ctrl and not key.meta and not key.alt and type(key.text) == "string" and key.text ~= "") then
		text, cursor = M.splice(text, cursor, cursor, key.text or "")
	else return false end
	layer.fields[field], layer.cursors[field] = text, cursor
	layer.error = nil
	return true
end

function M.event(layer: any, ev: any): boolean
	local field = if type(ev.id) == "string" then ev.id:match("^layer%.dialog%.body%.([%w_]+)$") else nil
	if not field or type(layer.fields[field]) ~= "string" then return false end
	if ev.ev == "focus" then layer.focus = field; return true end
	if ev.ev ~= "edit" or ev.len ~= M.len(layer.fields[field]) or type(ev.from) ~= "number" or type(ev.to) ~= "number" or type(ev.text) ~= "string" then return false end
	local text, cursor = M.splice(layer.fields[field], ev.from, ev.to, ev.text)
	layer.fields[field] = text
	layer.cursors[field] = math.clamp(if type(ev.cursor) == "number" then ev.cursor else cursor, 0, M.len(text))
	layer.focus = field
	layer.error = nil
	return true
end

return M

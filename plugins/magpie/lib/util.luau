--!strict
-- Small helpers shared by the Magpie plugin. No state or processes here.

local M = {}

local ANSI = "\27%[[%d;]*m"

function M.trim(s: any): string
	local text = if type(s) == "string" then s else tostring(s)
	text = string.gsub(text, "^%s+", "")
	text = string.gsub(text, "%s+$", "")
	return text
end

function M.strip_ansi(s: any): string
	return string.gsub(if type(s) == "string" then s else tostring(s), ANSI, "")
end

--- Remove URLs and ANSI from anything that may reach a view or a toast.
function M.sanitize(text: any): string
	local s = M.strip_ansi(text)
	s = string.gsub(s, "https?://[^%s\"']+", "https://…")
	s = string.gsub(s, "%s+$", "")
	return s
end

function M.first_lines(text: any, n: number): string
	local out: { string } = {}
	for line in string.gmatch(if type(text) == "string" then text else tostring(text), "[^\r\n]+") do
		line = M.trim(line)
		if line ~= "" then
			table.insert(out, line)
			if #out >= n then
				break
			end
		end
	end
	return M.sanitize(table.concat(out, "\n"))
end

--- Split at runs of two or more whitespace, the columns magpie's CLI uses.
function M.split_columns(line: string): { string }
	local parts: { string } = {}
	local pos = 1
	while true do
		local a, b = string.find(line, "%s%s+", pos)
		if not a then
			table.insert(parts, M.trim(string.sub(line, pos)))
			break
		end
		table.insert(parts, M.trim(string.sub(line, pos, a - 1)))
		pos = b + 1
	end
	while #parts > 0 and parts[1] == "" do
		table.remove(parts, 1)
	end
	while #parts > 0 and parts[#parts] == "" do
		table.remove(parts, #parts)
	end
	return parts
end


function M.clamp(n: number, lo: number, hi: number): number
	if n < lo then
		return lo
	end
	if n > hi then
		return hi
	end
	return n
end

function M.pct(n: number?): string
	if n == nil or n ~= n then
		return "—"
	end
	return string.format("%.0f%%", M.clamp(n, 0, 100))
end

local function local_offset_seconds(): number
	local zone = os.date("%z") or "+0000"
	local sign, hh, mm = string.match(zone, "^([+-])(%d%d)(%d%d)$")
	if not sign then
		return 0
	end
	local value = (tonumber(hh) or 0) * 3600 + (tonumber(mm) or 0) * 60
	return if sign == "-" then -value else value
end

--- Parse an ISO timestamp as an epoch, through the local zone offset.
local function iso_epoch(iso: any): number?
	if type(iso) ~= "string" or iso == "" then
		return nil
	end
	local y, mo, d, h, mi, rest = string.match(iso, "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d)(.*)$")
	if not y then
		return nil
	end
	local given = 0
	local sign, oh, om = string.match(rest, "^([+-])(%d%d):?(%d%d)")
	if sign then
		given = (tonumber(oh) or 0) * 3600 + (tonumber(om) or 0) * 60
		if sign == "-" then
			given = -given
		end
	end
	local seconds = os.time({
		year = tonumber(y),
		month = tonumber(mo),
		day = tonumber(d),
		hour = tonumber(h),
		min = tonumber(mi),
		sec = 0,
		isdst = false,
	})
	if not seconds then
		return nil
	end
	return seconds + local_offset_seconds() - given
end

--- Format an ISO timestamp as the local `MM-DD HH:MM`.
function M.fmt_reset(iso: any): string
	if type(iso) ~= "string" or iso == "" then
		return "—"
	end
	local epoch = iso_epoch(iso)
	if not epoch then
		return M.sanitize(iso)
	end
	return os.date("%m-%d %H:%M", epoch) or M.sanitize(iso)
end

--- Format an ISO timestamp as the local `HH:MM:SS`.
function M.fmt_clock(iso: any): string
	if type(iso) ~= "string" or iso == "" then
		return "—"
	end
	local epoch = iso_epoch(iso)
	if not epoch then
		return M.sanitize(iso)
	end
	return os.date("%H:%M:%S", epoch) or M.sanitize(iso)
end

function M.fmt_ms(ms: number?): string
	if ms == nil or ms <= 0 then
		return "—"
	end
	if ms < 1000 then
		return string.format("%dms", ms)
	end
	return string.format("%.1fs", ms / 1000)
end

function M.phase_label(phase: string?): string
	if phase == "started" then
		return "准备"
	elseif phase == "attempt" then
		return "尝试"
	elseif phase == "responding" then
		return "接收"
	elseif phase == "attempt_done" then
		return "重试"
	elseif phase == "done" then
		return "完成"
	elseif phase == "dropped" then
		return "中断"
	end
	return phase or "—"
end

function M.kind_label(kind: string?): string
	if kind == "subscription" then
		return "订阅"
	elseif kind == "plan" then
		return "套餐"
	elseif kind == "balance" then
		return "余额"
	end
	return kind or "额度"
end

return M

--!strict
-- Small, dependency-free helpers shared by the Clash plugin modules.

local M = {}

--- POSIX shell single-quote a string. Keeps newlines and UTF-8 bytes intact.
function M.shquote(s: string): string
	return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

local function unreserved(b: number): boolean
	return (b >= 65 and b <= 90) -- A-Z
		or (b >= 97 and b <= 122) -- a-z
		or (b >= 48 and b <= 57) -- 0-9
		or b == 45 -- -
		or b == 46 -- .
		or b == 95 -- _
		or b == 126 -- ~
end

--- Percent-encode a UTF-8 string for a URL path or query value.
function M.urlencode(s: string): string
	local out: { string } = {}
	for i = 1, #s do
		local b = string.byte(s, i) :: number
		if unreserved(b) then
			table.insert(out, string.char(b))
		else
			table.insert(out, string.format("%%%02X", b))
		end
	end
	return table.concat(out)
end

--- Host part of a subscription URL, with credentials and path/query removed.
--- Never return a token; the view only needs a recognizable label.
function M.mask_host(url: string): string
	if url == "" then
		return "—"
	end
	local scheme, rest = string.match(url, "^(%a[%w+.-]*)://(.+)$")
	if not scheme then
		return "本地文件"
	end
	if scheme == "file" then
		return "本地文件"
	end
	local authority = string.match(rest, "^([^/?#]+)") or rest
	authority = string.gsub(authority, "^[^@]*@", "")
	return if authority ~= "" then authority else "—"
end

local ANSI = "\27%[[%d;]*m"

--- Remove ANSI escapes and any URL that might carry a subscription token.
--- Used on every remote error/stdout fragment before it reaches a view or log.
function M.sanitize(text: any): string
	local s = if type(text) == "string" then text else tostring(text)
	s = string.gsub(s, ANSI, "")
	s = string.gsub(s, "https?://[^%s\"']+", "https://…")
	s = string.gsub(s, "%s+$", "")
	return s
end

--- First `n` non-empty lines of `text`, sanitized and capped.
function M.first_lines(text: any, n: number): string
	local s = if type(text) == "string" then text else tostring(text)
	local out: { string } = {}
	for line in string.gmatch(s, "[^\r\n]+") do
		line = string.gsub(line, "^%s+", "")
		line = string.gsub(line, "%s+$", "")
		if line ~= "" then
			table.insert(out, line)
			if #out >= n then
				break
			end
		end
	end
	return M.sanitize(table.concat(out, "\n"))
end

--- Compact bytes: 0 B, 940 B, 1.2 KB, 3.4 MB, 5.6 GB.
function M.fmt_bytes(n: number?): string
	if n == nil or n ~= n then
		return "—"
	end
	if n < 1024 then
		return string.format("%d B", math.floor(n))
	end
	local units = { "KB", "MB", "GB", "TB" }
	local value = n
	local unit = "B"
	for _, next_unit in units do
		value /= 1024
		unit = next_unit
		if value < 1024 then
			break
		end
	end
	return string.format("%.1f %s", value, unit)
end

function M.fmt_rate(n: number?): string
	if n == nil then
		return "—"
	end
	return M.fmt_bytes(n) .. "/s"
end

--- A delay in ms; `timeout` and larger reads as a timeout rather than a number.
function M.fmt_delay(ms: number?, timeout: number): string
	if ms == nil then
		return "—"
	end
	if ms <= 0 then
		return "—"
	end
	if ms >= timeout then
		return "超时"
	end
	return string.format("%d ms", math.floor(ms))
end

function M.delay_tone(ms: number?, timeout: number): string
	if ms == nil or ms <= 0 then
		return "muted"
	end
	if ms >= timeout or ms > 400 then
		return "error"
	end
	if ms > 150 then
		return "warning"
	end
	return "success"
end

--- The provider encodes plan usage and expiry as fake proxy names. Treat
--- them as read-only information, never as selectable routes.
function M.is_fake_node(name: string): boolean
	return string.find(name, "^剩余流量：") ~= nil or string.find(name, "^套餐到期：") ~= nil
end

function M.fake_value(name: string): string?
	local usage = string.match(name, "^剩余流量：%s*(.+)$")
	if usage then
		return usage
	end
	return string.match(name, "^套餐到期：%s*(.+)$")
end

function M.trim(s: string): string
	return (string.gsub(string.gsub(s, "^%s+", ""), "%s+$", ""))
end

M.MODE_ORDER = { "rule", "global", "direct" }
M.MODE_LABELS = { rule = "规则", global = "全局", direct = "直连" }

function M.mode_label(mode: string?): string
	if mode and M.MODE_LABELS[mode] then
		return M.MODE_LABELS[mode]
	end
	return mode or "—"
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

return M

--!strict
-- The live routing diagram as an inline SVG. Tern mounts an SVG blob as
-- real SVG elements, so styles.css animates the dashed flows without the
-- host redrawing a frame.

local M = {}

local W = 1000
local H = 180

local function esc(text: any): string
	local s = if type(text) == "string" then text else tostring(text)
	s = string.gsub(s, "&", "&amp;")
	s = string.gsub(s, "<", "&lt;")
	s = string.gsub(s, ">", "&gt;")
	s = string.gsub(s, "\"", "&quot;")
	return s
end

local function short(text: string, n: number): string
	if #text <= n then
		return text
	end
	return string.sub(text, 1, n - 1) .. "…"
end

local function target_of(route: any): string
	if route.provider and route.provider ~= "" then
		return route.provider
	end
	if route.model and route.model ~= "" then
		return route.model
	end
	return "?"
end

--- A topology signature: only a changed set of source/target edges needs
--- a new blob; changing milliseconds or phase must not restart the flow.
function M.signature(routes: { any }): string
	local counts: { [string]: number } = {}
	local fallback: { [string]: boolean } = {}
	for _, route in routes do
		local key = tostring(route.agent) .. "→" .. target_of(route)
		counts[key] = (counts[key] or 0) + 1
		if route.fallback then
			fallback[key] = true
		end
	end
	local parts: { string } = {}
	for key, count in counts do
		table.insert(parts, key .. "#" .. tostring(count) .. (if fallback[key] then "!" else ""))
	end
	table.sort(parts)
	return table.concat(parts, "|")
end

local function node(x: number, y: number, w: number, h: number, label: string, sub: string, live: boolean): string
	local dot_class = if live then "mp-node-dot mp-node-live" else "mp-node-dot"
	return table.concat({
		string.format('<rect class="mp-node" x="%d" y="%d" width="%d" height="%d" rx="9"/>', x, y, w, h),
		string.format('<circle class="%s" cx="%d" cy="%d" r="4"/>', dot_class, x + 14, y + h / 2),
		string.format('<text class="mp-label" x="%d" y="%d">%s</text>', x + 26, y + 20, esc(short(label, 22))),
		string.format('<text class="mp-sub" x="%d" y="%d">%s</text>', x + 26, y + 36, esc(short(sub, 28))),
	}, "")
end

--- The magpie that carries a request, copied from Magpie's Routing stage:
--- facing right, the packet at the tip of its beak, wings hinged at the
--- shoulder. CSS transforms move the whole bird along the wire; CSS beats
--- the wings. The per-edge points live in styles.css as mp-fly-* classes.
local FLIER = table.concat({
	'<path class="mp-wing mp-wing-far" d="M-14.5 -3.4C-16.5 -9.5 -14.2 -15 -8.6 -18.6C-9.4 -12.6 -9.6 -7.4 -9.2 -3.2Z"/>',
	'<path class="mp-tail" d="M-31.5 3.1L-18.6 -1.8L-17.4 1.2L-30.8 4.6Z"/>',
	'<ellipse class="mp-body" cx="-12.2" cy="-1.4" rx="7.6" ry="3.9"/>',
	'<ellipse class="mp-belly" cx="-12.8" cy="0.4" rx="4.3" ry="1.6"/>',
	'<circle class="mp-body" cx="-4.9" cy="-3.7" r="3.1"/>',
	'<path class="mp-body" d="M-2.3 -4.8L1.4 -3.3L-2.3 -2.2Z"/>',
	'<g class="mp-wing">',
	'<path d="M-15.6 -3.2C-17.8 -10.2 -15.2 -16.4 -8.4 -20.4C-9.3 -13.6 -9.4 -7.8 -8.8 -2.8Z"/>',
	'<path class="mp-wing-bar" d="M-14.6 -5.6C-15.4 -10.4 -13.8 -14.4 -10.4 -17.2"/>',
	'</g>',
}, "")

local function bird(cls: string, delay: string, back: boolean): string
	local kind = if back then "mp-bird mp-bird-back" else "mp-bird mp-bird-out"
	return table.concat({
		string.format('<g class="%s %s %s">', kind, cls, delay),
		'<g class="mp-bird-flip">',
		'<g transform="scale(0.62)">',
		'<g transform="scale(1.2) translate(-6.5 3.2)">',
		FLIER,
		'<circle class="mp-pkt" cx="2.6" cy="-3.4" r="3.2"/>',
		'</g>',
		'</g>',
		'</g>',
		'</g>',
	}, "")
end

local function curve(sx: number, sy: number, tx: number, ty: number): string
	return string.format("M %d %d C %d %d, %d %d, %d %d", sx, sy, sx + 280, sy, tx - 260, ty, tx, ty)
end

--- Build the SVG and its topology signature.
function M.build(routes: { any }): (string, string)
	local sources: { string } = {}
	local targets: { string } = {}
	local source_count: { [string]: number } = {}
	local target_count: { [string]: number } = {}
	local edges: { [string]: any } = {}

	for _, route in routes do
		local source = if route.agent and route.agent ~= "" then route.agent else "?"
		local target = target_of(route)
		if not source_count[source] then
			source_count[source] = 0
			table.insert(sources, source)
		end
		if not target_count[target] then
			target_count[target] = 0
			table.insert(targets, target)
		end
		source_count[source] += 1
		target_count[target] += 1
		local key = source .. "\0" .. target
		if not edges[key] then
			edges[key] = { source = source, target = target, count = 1, fallback = route.fallback == true }
		else
			edges[key].count += 1
			if route.fallback then
				edges[key].fallback = true
			end
		end
	end

	-- Keep the drawing readable; the request tables below still list all.
	if #sources > 2 then
		for i = #sources, 3, -1 do
			table.remove(sources, i)
		end
	end
	if #targets > 3 then
		for i = #targets, 4, -1 do
			table.remove(targets, i)
		end
	end

	local out: { string } = {
		string.format('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d" class="mp-route">', W, H, W, H),
	}
	if #sources == 0 or #targets == 0 then
		table.insert(out, string.format('<text class="mp-empty" x="%d" y="%d" text-anchor="middle">等待路由请求…</text>', W / 2, H / 2 - 4))
		table.insert(out, string.format('<text class="mp-empty-sub" x="%d" y="%d" text-anchor="middle">magpie route-events · 实时</text>', W / 2, H / 2 + 18))
		table.insert(out, "</svg>")
		return table.concat(out, ""), M.signature(routes)
	end

	table.insert(out, string.format('<text class="mp-kicker" x="24" y="22">LIVE ROUTES</text>'))
	table.insert(out, string.format('<text class="mp-kicker mp-kicker-end" x="%d" y="22" text-anchor="end">%d ACTIVE</text>', W - 24, #routes))

	local source_x, source_w, source_h = 24, 156, 38
	local target_x, target_w, target_h = 820, 156, 38
	local gap = 8
	local top = 32
	local source_total = #sources * source_h + (#sources - 1) * gap
	local target_total = #targets * target_h + (#targets - 1) * gap
	local source_start = top + (H - top - source_total) / 2
	local target_start = top + (H - top - target_total) / 2
	local source_y: { [string]: number } = {}
	local target_y: { [string]: number } = {}

	local source_index: { [string]: number } = {}
	local target_index: { [string]: number } = {}
	for i, source in sources do
		source_y[source] = source_start + (i - 1) * (source_h + gap)
		source_index[source] = i
	end
	for i, target in targets do
		target_y[target] = target_start + (i - 1) * (target_h + gap)
		target_index[target] = i
	end

	-- Paths first, so nodes sit over their ends.
	local edge_list: { any } = {}
	for _, edge in edges do
		if source_y[edge.source] and target_y[edge.target] then
			table.insert(edge_list, edge)
		end
	end
	table.sort(edge_list, function(a, b)
		if a.source == b.source then
			return a.target < b.target
		end
		return a.source < b.source
	end)
	local flights: { any } = {}
	for i, edge in edge_list do
		local sy = source_y[edge.source] + source_h / 2
		local ty = target_y[edge.target] + target_h / 2
		local sx = source_x + source_w
		local tx = target_x
		local d = curve(sx, sy, tx, ty)
		table.insert(out, string.format('<path class="mp-link" d="%s"/>', d))
		local cls = if edge.fallback then "mp-flow mp-flow-warn" else "mp-flow"
		local delay = (i - 1) % 4
		if delay > 0 then
			cls ..= " mp-d" .. tostring(delay)
		end
		table.insert(out, string.format('<path class="%s" d="%s"/>', cls, d))
		local arrow_cls = if edge.fallback then "mp-arrow mp-arrow-warn" else "mp-arrow"
		table.insert(out, string.format(
			'<path class="%s" d="M %d %d L %d %d L %d %d Z"/>',
			arrow_cls, tx - 7, ty - 4, tx, ty, tx - 7, ty + 4
		))
		table.insert(flights, {
			edge = edge,
			cls = string.format("mp-fly-%d-%d-%d-%d", #sources, #targets, source_index[edge.source], target_index[edge.target]),
			index = i,
		})
	end

	for _, source in sources do
		local y = source_y[source]
		local count = source_count[source]
		table.insert(out, node(source_x, y, source_w, source_h, source, tostring(count) .. " active", true))
	end
	for _, target in targets do
		local y = target_y[target]
		local count = target_count[target]
		table.insert(out, node(target_x, y, target_w, target_h, target, tostring(count) .. " request" .. (if count == 1 then "" else "s"), false))
	end

	-- The magpies fly over the cards, as Magpie's stage does: one carries
	-- the request out, a second brings the answer back. A wire with more
	-- than one request gets a second bird, offset in time.
	for _, flight in flights do
		local n = math.min(flight.edge.count or 1, 2)
		for b = 1, n do
			local delay = "mp-d" .. tostring((flight.index - 1 + (b - 1) * 2) % 4)
			table.insert(out, bird(flight.cls, delay, false))
			table.insert(out, bird(flight.cls, delay, true))
		end
	end

	table.insert(out, "</svg>")
	return table.concat(out, ""), M.signature(routes)
end

return M

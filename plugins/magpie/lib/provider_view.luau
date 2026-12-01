--!strict
-- Native supplier rows and transient Magpie-style editor sheets.
local ui = tern.ui
local util = require("./util")
local M = {}

local PROTOCOLS = {
	{ value = "chat", label = "OpenAI · Chat Completions" },
	{ value = "responses", label = "Responses · Codex" },
	{ value = "anthropic", label = "Anthropic · Messages" },
	{ value = "gemini", label = "Gemini · generateContent" },
	{ value = "decide", label = "System One · 决策 API" },
}
local ENDPOINTS = {
	{ "chat", "OpenAI URL", "https://…/v1" },
	{ "responses", "Responses URL", "https://…/v1" },
	{ "anthropic", "Anthropic URL", "https://…" },
	{ "gemini", "Gemini URL", "https://…/v1beta" },
	{ "decide", "System One URL", "https://…/v1" },
}
local ADVANCED = {
	{ "fallback", "备用模型", "模型 ID，逗号分隔" },
	{ "context", "上下文窗口", "默认由供应商提供，例如 128k" },
	{ "rpm", "每分钟请求", "留空使用默认值" },
	{ "max_concurrency", "并发请求", "留空使用默认值" },
	{ "queue_length", "排队上限", "留空使用默认值" },
	{ "queue_timeout", "排队超时", "秒；留空使用默认值" },
}
local PRESET_GROUPS = {
	{ "partner", "合作伙伴" },
	{ "vendor", "模型厂商" },
	{ "relay", "中转服务" },
	{ "local", "本地服务" },
	{ "remote", "远程 Magpie" },
}

local function text(value: string, tone: string?, role: string?): Node
	return ui.node("text", { spans = { ui.span(value, tone) }, role = role })
end

local function button(state: any, label: string, act: string, variant: string?, title: string?): Node
	return ui.button(label, {
		key = act, size = "sm", variant = variant or "quiet",
		disabled = state.busy ~= nil, title = title, actions = { click = act },
	})
end

local function matches(query: string?, name: string?, id: string?, host: string?): boolean
	local q = string.lower(util.trim(query or ""))
	if q == "" then return true end
	return string.find(string.lower(name or ""), q, 1, true) ~= nil
		or string.find(string.lower(id or ""), q, 1, true) ~= nil
		or string.find(string.lower(host or ""), q, 1, true) ~= nil
end

local function active_api(draft: any): string
	return draft.api or "chat"
end

local function primary_key(draft: any): boolean
	return not draft.original or (not draft.original.account and #(draft.original.keys or {}) == 0)
end

function M.field_id(field: string): string
	return "layer.provider-form." .. field .. ".value"
end

function M.key_field_id(field: string): string
	return "layer.provider-key." .. field .. ".value"
end

function M.editable_fields(draft: any): { string }
	local account = draft.original and draft.original.account
	local fields: { string } = {}
	if not account then
		table.insert(fields, "name")
		if not draft.original then table.insert(fields, "id") end
		table.insert(fields, active_api(draft))
		if primary_key(draft) then table.insert(fields, "key") end
	end
	table.insert(fields, "model_query")
	table.insert(fields, "model_add")
	if draft.advanced_open then
		for _, spec in ADVANCED do
			if spec[1] ~= "max_concurrency" or not draft.original then table.insert(fields, spec[1]) end
		end
	end
	if draft.more_endpoints and not account then
		for _, spec in ENDPOINTS do
			if spec[1] ~= active_api(draft) then table.insert(fields, spec[1]) end
		end
		table.insert(fields, "models_url")
		table.insert(fields, "catalog")
	end
	return fields
end

local function input_field(state: any, draft: any, field: string, label: string, placeholder: string?, hint: string?, readonly: boolean?): Node
	return ui.node("field", { key = field, label = label, hint = hint, variant = "grid", labelWidth = "9ch", role = "magpie.provider.field" }, {
		ui.node("input", {
			key = "value", text = tostring(draft[field] or ""), cursor = (draft.cursors or {})[field] or 0,
			placeholder = placeholder, aria = label, secret = field == "key",
			readonly = state.busy ~= nil or readonly == true,
		}),
	})
end

local function select_field(state: any, draft: any, field: string, label: string, options: { any }, hint: string?, readonly: boolean?): Node
	return ui.node("field", { key = field, label = label, hint = hint, variant = "grid", labelWidth = "9ch", role = "magpie.provider.field" }, {
		ui.node("select", { key = "value", value = draft[field] or "", options = options, disabled = state.busy ~= nil or readonly == true, aria = label }),
	})
end

local function switch_field(state: any, draft: any, field: string, label: string, hint: string?, readonly: boolean?): Node
	return ui.node("field", { key = field, variant = "row", label = label, hint = hint }, {
		ui.node("switch", { key = "value", on = draft[field] == true, aria = label, disabled = state.busy ~= nil or readonly == true }),
	})
end

local function key_summary(p: any): string
	if p.account then return "订阅账号" end
	local keys = p.keys or {}
	if #keys > 1 then
		local on = 0
		for _, key in keys do if key.on then on += 1 end end
		return tostring(on) .. "/" .. tostring(#keys) .. " 个密钥"
	end
	if #keys == 1 then return keys[1].masked or "已保存密钥" end
	if p.key_set then return p.key_masked or "已保存密钥" end
	return if p.key_optional then "无需密钥" else "未设置密钥"
end

local function provider_switch(state: any, p: any): Node
	return ui.node("switch", {
		key = "provider-toggle:" .. p.id, variant = "compact", role = "magpie.provider.switch",
		on = not p.off, aria = p.name .. " 启用", disabled = state.busy ~= nil,
	})
end

local function supplier_row(state: any, p: any): Node
	local count = #(p.model_ids or {})
	local sub = (p.host or p.id) .. " · " .. (if p.model_mode == "none" then "仅查看用量" else tostring(count) .. " 个模型")
	local name: { Node } = { text(p.name, "strong", "magpie.provider.name") }
	if p.billing_kind == "plan" then table.insert(name, ui.badge("套餐", "muted"))
	elseif p.billing_kind == "payg" then table.insert(name, ui.badge("按量", "muted")) end
	return ui.node("row", {
		key = "provider:" .. p.id, role = "magpie.provider.row", gap = "sm",
		actions = if state.busy == nil then { click = "provider-open:" .. p.id } else nil,
	}, {
		ui.node("col", { gap = "none", grow = 1, role = "magpie.provider.identity" }, {
			ui.node("row", { gap = "sm" }, name), text(sub, "muted", "magpie.provider.subtitle"),
		}),
		text(key_summary(p), "muted", "magpie.provider.key-summary"),
		provider_switch(state, p),
		ui.node("icon", { name = "chev-r", tone = "muted" }),
	})
end

local function preset_kind(preset: any): string
	local kind = preset.kind
	if kind == "partner" or kind == "relay" or kind == "local" or kind == "remote" then return kind end
	return "vendor"
end

local function add_picker(state: any): Node
	local nodes: { Node } = {
		ui.node("row", { gap = "sm", justify = "between" }, {
			text("添加供应商", "strong"), button(state, "关闭", "provider-add-close"),
		}),
		ui.node("input", {
			key = "query", text = state.provider_preset_query or "", cursor = state.provider_preset_query_cursor or 0,
			placeholder = "搜索供应商…", aria = "搜索供应商预设", readonly = state.busy ~= nil,
		}),
		ui.node("row", { key = "custom", gap = "sm", role = "magpie.provider.preset", actions = if state.busy == nil then { click = "provider-custom" } else nil }, {
			ui.node("icon", { name = "plus" }),
			ui.node("col", { gap = "none", grow = 1 }, { text("自定义供应商", "strong"), text("填写 Base URL 和 API Key", "muted") }),
			ui.node("icon", { name = "chev-r", tone = "muted" }),
		}),
	}
	local shown = 0
	for _, group in PRESET_GROUPS do
		local rows: { Node } = {}
		for _, preset in state.presets or {} do
			if preset_kind(preset) == group[1] and matches(state.provider_preset_query, preset.name, preset.id, preset.host) then
				shown += 1
				table.insert(rows, ui.node("row", {
					key = "preset:" .. preset.id, role = "magpie.provider.preset", gap = "sm",
					actions = if state.busy == nil then { click = "provider-preset:" .. preset.id } else nil,
				}, {
					ui.node("col", { gap = "none", grow = 1, role = "magpie.provider.identity" }, {
						text(preset.name, "strong", "magpie.provider.name"), text(preset.host or preset.id, "muted", "magpie.provider.subtitle"),
					}),
					text(if preset.added then "已添加" else "", "muted"), ui.node("icon", { name = "chev-r", tone = "muted" }),
				}))
			end
		end
		if #rows > 0 then
			table.insert(nodes, text(group[2], "muted", "magpie.provider.group-label"))
			table.insert(nodes, ui.node("col", { key = group[1], gap = "none", role = "magpie.provider.group" }, rows))
		end
	end
	if shown == 0 then table.insert(nodes, text("没有匹配的预设，可以添加自定义供应商。", "muted")) end
	return ui.node("col", { key = "add", gap = "md", role = "magpie.provider.add" }, nodes)
end

function M.build(state: any): Node
	local nodes: { Node } = {}
	if state.providers_error then table.insert(nodes, text(state.providers_error, "error")) end
	table.insert(nodes, ui.node("field", { key = "search" }, {
		ui.node("input", { key = "value", text = state.provider_query or "", cursor = state.provider_query_cursor or 0, placeholder = "搜索供应商…", aria = "搜索供应商" }),
	}))
	local on: { Node } = {}
	local off: { Node } = {}
	for _, p in state.providers or {} do
		if matches(state.provider_query, p.name, p.id, p.host) then table.insert(if p.off then off else on, supplier_row(state, p)) end
	end
	if #on > 0 then table.insert(nodes, ui.node("col", { key = "enabled", gap = "none", role = "magpie.provider.group" }, on)) end
	if #off > 0 then
		table.insert(nodes, ui.button("已停用 · " .. tostring(#off), {
			key = "off-fold", size = "sm", variant = "quiet", icon = if state.providers_show_off then "chev" else "chev-r",
			actions = { click = "provider-off-fold" },
		}))
		if state.providers_show_off then table.insert(nodes, ui.node("col", { key = "disabled", gap = "none", role = "magpie.provider.group" }, off)) end
	end
	if #on == 0 and #off == 0 then
		table.insert(nodes, text(if state.providers_loading then "正在读取供应商…" elseif state.provider_query and state.provider_query ~= "" then "没有匹配的供应商" else "还没有供应商", "muted"))
	end
	if state.provider_adding then table.insert(nodes, add_picker(state))
	else table.insert(nodes, ui.button("添加供应商", { key = "add-open", icon = "plus", variant = "quiet", disabled = state.busy ~= nil, actions = { click = "provider-add" } })) end
	return ui.node("col", { key = "providers", gap = "md", role = "magpie.providers" }, nodes)
end

local function key_pool(state: any, p: any): Node
	local rows: { Node } = {}
	for index, key in p.keys or {} do
		local identity = if key.name and key.name ~= "" then key.name else key.masked or "已保存密钥"
		local sub = if key.name and key.name ~= "" then key.masked or "已保存密钥" else ""
		if key.protocol and key.protocol ~= "" then sub ..= (if sub ~= "" then " · " else "") .. key.protocol end
		table.insert(rows, ui.node("row", { key = "key:" .. tostring(index), gap = "sm", wrap = true, role = "magpie.provider.key-row" }, {
			ui.button("", {
				key = "toggle", icon = if key.on then "check" else "minus", on = key.on == true, size = "sm", variant = "quiet",
				aria = (if key.on then "停用 " else "启用 ") .. identity, title = if key.on then "停用此密钥" else "启用此密钥",
				disabled = state.busy ~= nil, actions = { click = "provider-key-toggle:" .. tostring(index) },
			}),
			ui.node("col", { gap = "none", grow = 1, role = "magpie.provider.key-identity" }, {
				text(identity, "strong", "magpie.provider.name"), text(sub, "muted", "magpie.provider.subtitle"),
			}),
			ui.node("select", {
				key = "key-protocol:" .. tostring(index), value = key.protocol or "", size = "sm", aria = "密钥适用协议",
				options = { { value = "", label = "任意协议" }, PROTOCOLS[1], PROTOCOLS[2], PROTOCOLS[3], PROTOCOLS[4] },
				disabled = state.busy ~= nil,
			}),
			ui.node("row", { gap = "xs", role = "magpie.provider.key-actions" }, {
				button(state, "重命名", "provider-key-rename:" .. tostring(index)),
				button(state, "更换密钥", "provider-key-replace:" .. tostring(index)),
				button(state, "移除", "provider-key-remove:" .. tostring(index), "danger"),
			}),
		}))
	end
	table.insert(rows, button(state, "添加另一个密钥", "provider-key-add:" .. p.id, nil, "密钥操作立即生效"))
	return ui.node("field", { key = "keys", label = "账号" }, {
		ui.node("col", { gap = "sm", role = "magpie.provider.keys" }, rows),
	})
end

local function selected_models(draft: any): { [string]: boolean }
	local selected: { [string]: boolean } = {}
	for value in string.gmatch(draft.models or "", "[^,]+") do
		local id = string.match(value, "^%s*(.-)%s*$")
		if id and id ~= "" then selected[id] = true end
	end
	return selected
end

local function model_nodes(state: any, draft: any, nodes: { Node })
	table.insert(nodes, select_field(state, draft, "model_mode", "提供模型", {
		{ value = "list", label = "供应商列表 · 自动更新" }, { value = "picked", label = "仅选中的模型" },
		{ value = "best", label = "每个系列的最新模型" }, { value = "free", label = "仅免费模型" }, { value = "none", label = "仅查看用量 · 不提供模型" },
	}))
	table.insert(nodes, input_field(state, draft, "model_query", "模型", "筛选模型名称或 ID…"))
	local selected = selected_models(draft)
	local chips: { Node } = {}
	local matched = 0
	local hidden = 0
	local picks_only = draft.model_mode == "picked" and util.trim(draft.model_query or "") == "" and not draft.model_show_all
	for index, model in draft.model_list or {} do
		if matches(draft.model_query, model.name, model.id) then
			matched += 1
			if (picks_only and selected[model.id]) or (not picks_only and (draft.model_show_all or matched <= 24 or selected[model.id])) then
				local picked = draft.model_mode == "picked" and selected[model.id] == true
				local automatic = not model.no_api and (draft.model_mode == "list" and model.on == true or draft.model_mode == "best" and model.best == true or draft.model_mode == "free" and model.free == true)
				local label = if model.name and model.name ~= "" then model.name else model.id
				local note = model.id .. (if model.no_api then " · 没有此模型协议的 URL" elseif model.free then " · 免费" else "")
				table.insert(chips, ui.button(label, {
					key = "provider-model:" .. tostring(index), size = "sm", on = picked or automatic,
					variant = "default", role = if picked then "magpie.provider.model-picked" elseif automatic then "magpie.provider.model-auto" else "magpie.provider.model",
					title = note, aria = label .. (if picked then "，已选择" elseif automatic then "，自动提供" else "，未选择"),
					disabled = state.busy ~= nil or (model.no_api == true and not picked), actions = { click = "provider-model:" .. tostring(index) },
				}))
			else hidden += 1
			end
		end
	end
	if #chips > 0 then table.insert(nodes, ui.node("row", { key = "model-list", wrap = true, gap = "sm", role = "magpie.provider.models" }, chips))
	else table.insert(nodes, text(if #(draft.model_list or {}) == 0 then "获取供应商的模型列表，或输入模型 ID。" else "没有匹配的模型", "muted")) end
	if hidden > 0 or draft.model_show_all then
		table.insert(nodes, button(state, if draft.model_show_all then "收起模型" else "显示其余 " .. tostring(hidden) .. " 个", "provider-model-show-all"))
	end
	table.insert(nodes, ui.node("row", { key = "model-tools", wrap = true, gap = "sm" }, {
		button(state, "全选", "provider-model-all", nil, "仅选中当前筛选结果"), button(state, "全不选", "provider-model-none"),
		button(state, if draft.original then "重新获取模型" else "获取模型", "provider-fetch"), button(state, "测试", "provider-test", nil, "使用当前填写的端点和密钥发送小请求，可能产生费用"),
		button(state, "测试模型", "provider-test-models", nil, "向选中的模型发送小请求，可能产生费用"),
	}))
	table.insert(nodes, input_field(state, draft, "model_add", "添加模型 ID", "模型 ID，逗号分隔…"))
	table.insert(nodes, button(state, "添加模型", "provider-model-add"))
	if draft.model_mode == "list" then table.insert(nodes, text("自动跟随供应商列表；虚线模型为自动提供，不会保存为手选。", "muted"))
	elseif draft.model_mode == "best" then table.insert(nodes, text("自动选择各系列的最新模型；更新列表后随之替换。", "muted"))
	elseif draft.model_mode == "free" then table.insert(nodes, text("仅自动提供供应商标记为免费的模型。", "muted"))
	elseif draft.model_mode == "none" then table.insert(nodes, text("不向此供应商路由模型请求；仍可查看用量。", "muted")) end
end

local function result_node(state: any): Node?
	local result = state.provider_result
	if not result then return nil end
	local rows: { Node } = {}
	for _, item in result.results or {} do
		table.insert(rows, text((item.protocol or item.model or "端点") .. " · " .. (if item.ok then "成功 · " .. util.fmt_ms(item.ms) else util.sanitize(item.error or tostring(item.status or "没有响应"))), if item.ok then "success" else "error"))
	end
	if #rows == 0 then return nil end
	return ui.node("col", { key = "test-results", gap = "sm", role = "magpie.provider.results" }, rows)
end

local function key_layer(state: any, form: any): Node
	local nodes: { Node } = {}
	local rename = form.kind == "rename"
	if form.kind ~= "replace" then table.insert(nodes, input_field(state, form, "name", "名称", "可选，例如 个人 / 团队")) end
	if not rename then
		table.insert(nodes, input_field(state, form, "key", if form.kind == "replace" then "新 API Key" else "API Key", "粘贴密钥", "只输入新密钥，不会读取原有密钥。"))
		if form.kind == "add" then
			table.insert(nodes, select_field(state, form, "protocol", "适用协议", {
				{ value = "", label = "所有协议" }, PROTOCOLS[1], PROTOCOLS[2], PROTOCOLS[3], PROTOCOLS[4],
			}))
		else table.insert(nodes, text("替换密钥值，保留原名称、顺序和协议设置。", "muted")) end
	end
	if form.error then table.insert(nodes, text(form.error, "error")) end
	table.insert(nodes, ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
		button(state, "取消", "provider-key-cancel"), button(state, if form.kind == "add" then "添加" else "保存", "provider-key-save", "primary"),
	}))
	return ui.col({ ui.node("overlay", {
		key = "provider-key", modal = true, size = "md", role = "magpie.provider.key-form",
		head = if rename then "重命名密钥" elseif form.kind == "replace" then "替换密钥" else "添加密钥",
		foot = "layer.provider-key.foot", actions = { outside = "provider-key-cancel" },
	}, nodes) })
end

function M.layer(state: any): Node?
	if state.confirm then return nil end
	if state.provider_key_form then return key_layer(state, state.provider_key_form) end
	local draft = state.provider_form
	if not draft then return nil end
	local original = draft.original
	local nodes: { Node } = {}
	if original then
		table.insert(nodes, provider_switch(state, original))
		if original.off then table.insert(nodes, text("已停用：保留密钥和设置，不向此供应商发送请求。", "muted")) end
		local agents: { Node } = {}
		for _, agent in original.agents or {} do table.insert(agents, ui.badge(agent.name .. " · " .. agent.model, "muted")) end
		if #agents > 0 then table.insert(nodes, ui.node("row", { gap = "sm", wrap = true }, agents)) end
	end
	table.insert(nodes, input_field(state, draft, "name", "名称", "供应商名称", nil, original and original.account))
	table.insert(nodes, input_field(state, draft, "id", "ID", "留空自动生成", nil, original ~= nil))
	table.insert(nodes, select_field(state, draft, "api", "协议", PROTOCOLS, nil, original and original.account))
	table.insert(nodes, input_field(state, draft, active_api(draft), "Base URL", "https://…", if active_api(draft) == "decide" then "请求将发送到此地址下的 /systemone。" else nil, original and original.account))
	if original and not original.account and #(original.keys or {}) > 0 then table.insert(nodes, key_pool(state, original))
	elseif primary_key(draft) then
		table.insert(nodes, input_field(state, draft, "key", "API Key", if draft.copy_of then "留空沿用被复制供应商的密钥" elseif original and original.key_set then "留空保留已保存的密钥" else "粘贴 API Key", if original and original.key_set then key_summary(original) else nil))
	elseif original and original.account then table.insert(nodes, text("订阅账号由 Magpie 原生登录管理；此处不读取账号凭证。", "muted")) end
	model_nodes(state, draft, nodes)
	local result = result_node(state)
	if result then table.insert(nodes, result) end
	table.insert(nodes, ui.button("高级", { key = "advanced-fold", size = "sm", variant = "quiet", icon = if draft.advanced_open then "chev" else "chev-r", actions = { click = "provider-advanced" } }))
	if draft.advanced_open then
		table.insert(nodes, select_field(state, draft, "routing", "密钥路由", {
			{ value = "", label = "配额优先 · 密钥按顺序" }, { value = "order", label = "按顺序" },
			{ value = "drain", label = "用尽后切换" }, { value = "pace-drain", label = "到期前依次使用" },
			{ value = "rotate", label = "轮询" }, { value = "usage", label = "用量最少优先" },
			{ value = "pace", label = "到期前优先使用" }, { value = "weight", label = "按权重" },
			{ value = "free", label = "免费优先" }, { value = "fast", label = "速度优先" },
		}))
		table.insert(nodes, select_field(state, draft, "billing", "计费方式", {
			{ value = "", label = "自动" }, { value = "plan", label = "套餐" }, { value = "payg", label = "按量付费" },
		}))
		for _, spec in ADVANCED do
			local readonly = original ~= nil and spec[1] == "max_concurrency"
			table.insert(nodes, input_field(state, draft, spec[1], spec[2], spec[3], if readonly then "当前原生全局值；请在 Magpie 中修改。" else nil, readonly))
		end
		table.insert(nodes, switch_field(state, draft, "listed", "在模型列表中显示"))
		table.insert(nodes, switch_field(state, draft, "list_models", "获取供应商模型列表", nil, original and original.account))
		table.insert(nodes, switch_field(state, draft, "stream", "流式响应", nil, original and original.account))
		table.insert(nodes, switch_field(state, draft, "search", "供应商自行联网搜索", "将客户端的搜索请求交给此供应商。", original and original.account))
	end
	table.insert(nodes, ui.button("更多端点", { key = "more-fold", size = "sm", variant = "quiet", icon = if draft.more_endpoints then "chev" else "chev-r", actions = { click = "provider-more" } }))
	if draft.more_endpoints then
		for _, spec in ENDPOINTS do
			if spec[1] ~= active_api(draft) then table.insert(nodes, input_field(state, draft, spec[1], spec[2], spec[3], nil, original and original.account)) end
		end
		table.insert(nodes, input_field(state, draft, "models_url", "模型列表 URL", "可选 · 独立的 /models 地址", nil, original and original.account))
		table.insert(nodes, input_field(state, draft, "catalog", "模型目录", "例如 openai, deepseek", "使用目录里的模型名称、推理等级和价格。", original and original.account))
	end
	if draft.error then table.insert(nodes, text(draft.error, "error")) end
	local left: { Node } = {}
	if original then
		table.insert(left, button(state, "移除", "provider-remove:" .. original.id, "danger"))
		if not original.account then table.insert(left, button(state, "复制", "provider-duplicate:" .. original.id)) end
	end
	local dirty = false
	for _, value in draft.dirty or {} do if value then dirty = true break end end
	table.insert(nodes, ui.node("row", { key = "foot", gap = "sm", wrap = true, justify = "between", role = "magpie.provider.footer" }, {
		ui.node("row", { gap = "sm" }, left),
		ui.node("row", { gap = "sm", justify = "end", grow = 1 }, {
			button(state, if dirty then "取消" else "关闭", "provider-cancel"), button(state, if original then "保存" else "添加", "provider-save", "primary"),
		}),
	}))
	return ui.col({ ui.node("overlay", {
		key = "provider-form", modal = true, size = "lg", head = if original then original.name else "添加供应商",
		["end"] = if original then "layer.provider-form.provider-toggle:" .. original.id else nil,
		foot = "layer.provider-form.foot", role = "magpie.provider.form", actions = { outside = "provider-cancel" },
	}, nodes) })
end

return M

--!strict
-- Only normalized, non-secret metadata leaves this adapter. Native Magpie
-- owns credentials, the key pool and all settings this editor does not touch.
local magpie = require("./magpie")
local util = require("./util")

local M = {}
local ENDPOINTS = { "chat", "responses", "anthropic", "gemini", "decide" }
local PROTOCOLS = { chat = true, responses = true, anthropic = true, gemini = true, decide = true }
local KEY_PROTOCOLS = { chat = true, responses = true, anthropic = true, gemini = true }
local MODES = { list = true, picked = true, best = true, free = true, none = true }
local PRESET_KINDS = { vendor = true, relay = true, ["local"] = true, remote = true, partner = true }
local ROUTING = { smart = true, order = true, rotate = true, usage = true, pace = true, weight = true, free = true, fast = true, drain = true, ["pace-drain"] = true }
local PATCH_FIELDS = { catalog = "catalog", models_url = "models.url", routing = "routing", billing = "billing", context = "context" }
local LIMITS = { rpm = 10000, max_concurrency = 1000, queue_length = 10000, queue_timeout = 3600 }

local function text(value: any): string
	return if type(value) == "string" then value else ""
end

local function scalar(value: any): string
	return if type(value) == "number" then tostring(value) else text(value)
end

local function shown(value: any): string
	return string.sub(string.gsub(util.sanitize(text(value)), "[%c]", " "), 1, 512)
end

local function endpoint(value: any): string
	local scheme, authority, path = string.match(text(value), "^(https?://)([^/]+)(.*)$")
	if not scheme or not authority then return "" end
	authority = string.gsub(string.gsub(authority, "^.*@", ""), "[?#].*$", "")
	path = string.gsub(path or "", "[?#].*$", "")
	return string.gsub(scheme .. authority .. path, "[%c]", "")
end

local function safe_id(value: any): boolean
	return type(value) == "string" and value ~= "" and string.match(value, "^[%w][%w%._%-]*$") ~= nil
end

local function fingerprint(value: any): boolean
	return type(value) == "string" and #value == 10 and string.match(value, "^[0-9a-f]+$") ~= nil
end

local function model_ids(value: any): { string }
	local out: { string } = tern.json.array()
	local seen: { [string]: boolean } = {}
	for item in string.gmatch(text(value), "[^,\r\n]+") do
		local id = util.trim(item)
		if id ~= "" and not seen[id] then seen[id] = true; table.insert(out, id) end
	end
	return out
end

local function strings(value: any): { string }
	local out: { string } = {}
	for _, id in if type(value) == "table" then value else {} do
		if type(id) == "string" then table.insert(out, shown(id)) end
	end
	return out
end

local function models_of(value: any): { any }
	local models: { any } = {}
	for _, model in if type(value) == "table" then value else {} do
		if type(model) == "table" and type(model.id) == "string" then
			table.insert(models, {
				id = shown(model.id), name = shown(model.name), on = model.on == true,
				best = if type(model.best) == "boolean" then model.best else nil,
				free = if model.free == true or model.zero == true then true else nil,
				no_api = if type(model.noAPI) == "boolean" then model.noAPI else nil,
			})
		end
	end
	return models
end

local function base_api(raw: any): string
	if PROTOCOLS[raw.baseAPI] and endpoint(raw[raw.baseAPI]) ~= "" then return raw.baseAPI end
	for _, field in { "chat", "anthropic", "responses", "gemini", "decide" } do
		if endpoint(raw[field]) ~= "" then return field end
	end
	return "chat"
end

local function preset_of(raw: any): any?
	if type(raw) ~= "table" or not safe_id(raw.id) or not PRESET_KINDS[raw.kind] then return nil end
	if raw.account or raw.oauth or raw.vertex or text(raw.endpoint) ~= "" or text(raw.endpointNeeded) ~= "" then return nil end
	local out: any = { id = raw.id, name = shown(raw.name), kind = raw.kind, added = raw.added == true, catalog = shown(raw.catalog), key_optional = raw.noKey == true }
	local has_endpoint = false
	for _, field in ENDPOINTS do
		if string.find(text(raw[field]), "[<>{}]") then return nil end
		out[field] = endpoint(raw[field])
		if out[field] ~= "" then
			has_endpoint = true
			if not out.host then out.host = string.match(out[field], "^https?://([^/]+)") end
		end
	end
	if not has_endpoint then return nil end
	out.base_api = base_api(raw)
	return out
end

local function provider_of(raw: any): any?
	if type(raw) ~= "table" or not safe_id(raw.id) then return nil end
	local models = models_of(raw.models)
	local ids: { string } = {}
	for _, model in models do if model.on then table.insert(ids, model.id) end end
	local picked = strings(raw.chosen)
	local mode = if raw.noModels == true then "none" elseif #picked > 0 then "picked" elseif raw.bestInFamily == true then "best" elseif raw.freeOnly == true then "free" else "list"
	local key = if type(raw.key) == "table" then raw.key else {}
	local keys: { any } = {}
	for _, info in if type(raw.keyList) == "table" then raw.keyList else {} do
		if type(info) == "table" and fingerprint(info.id) then
			table.insert(keys, { id = info.id, name = shown(info.name), masked = shown(info.masked), on = info.on == true, active = info.active == true, protocol = if KEY_PROTOCOLS[info.protocol] then info.protocol else "" })
		end
	end
	local agents: { any } = {}
	for _, agent in if type(raw.agents) == "table" then raw.agents else {} do
		if type(agent) == "table" and agent.current == true then table.insert(agents, { name = shown(agent.name), model = shown(agent.model) }) end
	end
	local advanced: any = {
		routing = shown(raw.routing), billing = shown(raw.billing), catalog = shown(raw.catalog), models_url = endpoint(raw.modelsURL),
		fallback = table.concat(strings(raw.fallback), ", "), context = if type(raw.contexts) == "table" then scalar(raw.contexts["*"]) else "",
		rpm = scalar(raw.maxRPM), max_concurrency = scalar(raw.maxConcurrency), queue_length = scalar(raw.queueLimit), queue_timeout = scalar(raw.queueWait),
		listed = raw.unlisted ~= true, list_models = raw.listOff ~= true, stream = raw.streamOff ~= true, search = raw.searches == true,
	}
	local out: any = {
		id = raw.id, name = shown(raw.name), host = shown(raw.host), preset = shown(raw.preset), off = raw.off == true,
		account = raw.account ~= nil and raw.account ~= false, catalog = advanced.catalog, key_set = key.set == true, key_optional = key.optional == true,
		key_masked = shown(key.masked), keys = keys, ready = raw.ready == true, billing_kind = shown(raw.billingKind), agents = agents,
		base_api = base_api(raw), models = models, model_ids = ids, picked_ids = picked, model_mode = mode, advanced = advanced,
	}
	for _, field in ENDPOINTS do out[field] = endpoint(raw[field]) end
	return out
end

local function read(transport: any, cb: (any?, string?) -> ())
	transport.request("GET", "/api/providers", nil, 20000, function(value: any, err: string?)
		if value == nil then cb(nil, err); return end
		if type(value) ~= "table" or type(value.providers) ~= "table" or type(value.presets) ~= "table" then cb(nil, "Magpie 没有返回供应商列表"); return end
		if value.fileError ~= nil and value.fileError ~= false and value.fileError ~= "" then cb(nil, "Magpie 原生供应商配置无法读取；请先在 Magpie 中修复，未执行保存"); return end
		cb(value, nil)
	end)
end

function M.list(cb: (any?, string?) -> ())
	read(magpie.device_transport(), function(value: any, err: string?)
		if value == nil then cb(nil, err); return end
		local providers: { any } = {}
		local presets: { any } = {}
		for _, raw in value.providers do local provider = provider_of(raw); if provider then table.insert(providers, provider) end end
		for _, raw in value.presets do local preset = preset_of(raw); if preset then table.insert(presets, preset) end end
		cb({ providers = providers, presets = presets }, nil)
	end)
end

local function dirty(draft: any, field: string): boolean
	if type(draft.dirty) == "table" then return draft.dirty[field] == true end
	if draft.original == nil then return draft[field] ~= nil end
	if field == "models" or field == "model_mode" then return false end
	local was = draft.original[field]
	if was == nil and type(draft.original.advanced) == "table" then was = draft.original.advanced[field] end
	return draft[field] ~= was
end

local function mode_of(draft: any): string
	if MODES[draft.model_mode] then return draft.model_mode end
	if dirty(draft, "models") then return if #model_ids(draft.models) > 0 then "picked" else "none" end
	return if draft.original and MODES[draft.original.model_mode] then draft.original.model_mode else "list"
end

local function url_error(url: string): string?
	local authority = string.match(url, "^https?://([^/%s]+)")
	if not authority or authority == "" or string.find(url, "[%s%c<>{}]") then return "端点必须是完整的 HTTP 或 HTTPS 地址，且不能包含空白或占位符" end
	if string.find(authority, "@", 1, true) or string.find(url, "[?#]") then return "请勿在端点中填写账号、查询参数或片段；凭证请放入密钥字段" end
	return nil
end

local function key_error(key: string): string?
	if string.find(key, "[%s%c,;]") or string.find(key, "，", 1, true) or string.find(key, "；", 1, true) then return "此处一次填写一个 API 密钥；请用添加密钥管理密钥池" end
	return nil
end

local function number_value(value: any): number?
	local s = util.trim(scalar(value))
	if s == "" then return 0 end
	if not string.match(s, "^%d+$") then return nil end
	return tonumber(s)
end

local function tokens(value: any): number?
	local s = string.lower(string.gsub(util.trim(text(value)), "_", ""))
	if s == "" then return 0 end
	local n, suffix = string.match(s, "^(%d*%.?%d+)([km]?)$")
	local value_n = tonumber(n)
	if not value_n then return nil end
	return math.floor(value_n * (if suffix == "m" then 1000000 elseif suffix == "k" then 1000 else 1))
end

function M.validate(draft: any): string?
	if type(draft) ~= "table" then return "供应商表单无效" end
	local original = draft.original
	if original ~= nil and type(original) ~= "table" then return "供应商原始记录无效" end
	if original and original.account then
		for _, field in { "name", "catalog", "models_url", "list_models", "stream", "search", "chat", "responses", "anthropic", "gemini", "decide" } do
			if dirty(draft, field) then return "订阅账号的基础信息和 API 设置请在 Magpie 原生页面管理" end
		end
		if util.trim(text(draft.key)) ~= "" then return "订阅账号不使用 API 密钥" end
	end
	local id = util.trim(text(draft.id))
	if original then
		if not safe_id(original.id) or id ~= original.id then return "编辑时不能更改供应商 ID" end
	elseif id ~= "" and not string.match(id, "^[a-z0-9][a-z0-9%-]*$") then return "供应商 ID 只能包含小写字母、数字和连字符" end
	if text(draft.copy_of) ~= "" and not safe_id(draft.copy_of) then return "复制来源 ID 无效" end
	local name = util.trim(text(draft.name))
	if (not original or dirty(draft, "name")) and name == "" then return "请输入供应商名称" end
	if string.find(name, "[%c]") then return "供应商名称不能包含控制字符" end
	local has_endpoint = false
	for _, field in ENDPOINTS do
		local url = util.trim(text(draft[field]))
		if url ~= "" then has_endpoint = true end
		if (not original or dirty(draft, field)) and url ~= "" then local err = url_error(url); if err then return err end end
	end
	if not original and text(draft.preset) == "" and text(draft.copy_of) == "" and not has_endpoint then return "请至少填写一个 API 端点" end
	local err = key_error(util.trim(text(draft.key)))
	if err then return err end
	if draft.model_mode ~= nil and not MODES[draft.model_mode] then return "模型提供方式无效" end
	local mode = mode_of(draft)
	if mode == "picked" and #model_ids(draft.models) == 0 then return "请至少选择一个模型；不提供模型请选不提供" end
	if mode == "picked" then
		local ids = model_ids(draft.models)
		for _, model in ids do if string.find(model, "[%c]") or string.match(model, "^[%+%-]") then return "模型 ID 不能包含控制字符或以加减号开头" end end
		if original and (dirty(draft, "models") or dirty(draft, "model_mode")) and #ids == 1 and (ids[1] == "all" or ids[1] == "none" or ids[1] == "best" or ids[1] == "free") then return "此模型 ID 是 Magpie 命令保留字，请选择对应的模型提供方式" end
	end
	for field, max in LIMITS do
		if dirty(draft, field) then
			local n = number_value(draft[field])
			if not n or n > max then return "限额必须是 0 至 " .. tostring(max) .. " 的整数（留空使用默认值）" end
			if original and field == "max_concurrency" then return "原生 Magpie 没有保留其他设置的供应商并发上限修改 API；请在 Magpie 中修改此项" end
		end
	end
	if dirty(draft, "context") and tokens(draft.context) == nil then return "上下文长度请填写整数或 200k、1.5m（留空清除全局覆盖）" end
	if dirty(draft, "models_url") and text(draft.models_url) ~= "" then local why = url_error(util.trim(text(draft.models_url))); if why then return why end end
	if dirty(draft, "routing") and text(draft.routing) ~= "" and not ROUTING[draft.routing] then return "密钥路由方式无效" end
	if dirty(draft, "billing") and text(draft.billing) ~= "" and draft.billing ~= "auto" and draft.billing ~= "plan" and draft.billing ~= "payg" then return "计费方式无效" end
	for field in PATCH_FIELDS do if dirty(draft, field) and string.find(text(draft[field]), "[%c]") then return "高级设置不能包含控制字符" end end
	for _, ref in model_ids(draft.fallback) do if string.find(ref, "[%c]") or string.match(ref, "^%-") then return "后备模型引用无效" end end
	return nil
end

local function partial(err: string?): string
	return (err or "Magpie 保存未完成") .. "；原生操作可能已部分保存，请刷新检查后再操作"
end

local function find_provider(value: any, id: string): any?
	for _, raw in value.providers do if raw.id == id then return raw end end
	return nil
end

local function save_patches(transport: any, draft: any, saved: any, cb: (boolean?, string?) -> ())
	local pairs: { string } = {}
	if dirty(draft, "name") then table.insert(pairs, "name=" .. util.trim(text(draft.name))) end
	for _, field in ENDPOINTS do if dirty(draft, field) then table.insert(pairs, field .. "=" .. util.trim(text(draft[field]))) end end
	for field, native in PATCH_FIELDS do
		if dirty(draft, field) then
			local value = util.trim(text(draft[field]))
			if field == "billing" and value == "auto" then value = "" end
			if field == "routing" and value == "" then value = "smart" end
			table.insert(pairs, native .. "=" .. value)
		end
	end
	for field, native in { list_models = "list", stream = "stream", search = "search" } do
		if dirty(draft, field) then table.insert(pairs, native .. "=" .. (if draft[field] == true then "yes" else "no")) end
	end
	local settings: { any } = {}
	if dirty(draft, "fallback") then local refs = model_ids(draft.fallback); table.insert(settings, { "fallback", if #refs == 0 then { "none" } else refs }) end
	if dirty(draft, "listed") then table.insert(settings, { "listed", { if draft.listed == true then "yes" else "no" } }) end
	if dirty(draft, "rpm") then table.insert(settings, { "rpm", { tostring(number_value(draft.rpm) or 0) } }) end
	if dirty(draft, "queue_length") or dirty(draft, "queue_timeout") then
		local length = if dirty(draft, "queue_length") then number_value(draft.queue_length) or 0 else tonumber(saved.queueLimit) or 0
		local wait = if dirty(draft, "queue_timeout") then number_value(draft.queue_timeout) or 0 else tonumber(saved.queueWait) or 0
		table.insert(settings, { "queue", { tostring(length), tostring(wait) } })
	end
	local key = util.trim(text(draft.key))
	local replace_ref: string? = nil
	if key ~= "" and type(saved.key) == "table" and saved.key.set == true then
		-- Active is the native primary fingerprint, never the display mask.
		for _, info in if type(saved.keyList) == "table" then saved.keyList else {} do
			if type(info) == "table" and info.active == true and fingerprint(info.id) then
				if replace_ref then cb(nil, "原生主密钥引用不唯一，请刷新后重试"); return end
				replace_ref = info.id
			end
		end
		if not replace_ref then cb(nil, "无法确定原生主密钥指纹，请用密钥行的更换操作"); return end
	end
	local function save_key()
		if key == "" then cb(true, nil); return end
		transport.request("POST", if replace_ref then "/api/keys/replace" else "/api/keys/add", { id = saved.id, ref = replace_ref, key = key }, 30000, function(result: any, err: string?) cb(if result ~= nil then true else nil, if result == nil then partial(err) else nil) end)
	end
	local function save_models()
		if not dirty(draft, "model_mode") and not dirty(draft, "models") then save_key(); return end
		local mode = mode_of(draft)
		local ids = if mode == "picked" then model_ids(draft.models) else { if mode == "list" then "all" else mode }
		transport.models(saved.id, ids, function(ok: boolean?, err: string?) if not ok then cb(nil, partial(err)); return end; save_key() end)
	end
	local function next_setting(index: number)
		local setting = settings[index]
		if not setting then save_models(); return end
		transport.setting(saved.id, setting[1], setting[2], function(ok: boolean?, err: string?) if not ok then cb(nil, partial(err)); return end; next_setting(index + 1) end)
	end
	transport.patch(saved.id, pairs, function(ok: boolean?, err: string?) if not ok then cb(nil, partial(err)); return end; next_setting(1) end)
end

local function new_advanced(body: any, draft: any, source: any?)
	-- A native copy keeps its key pool itself. Carry the safe editor fields
	-- the native editor normally sends; nothing secret is normalized to UI.
	if source then
		for _, field in { "catalog", "modelsURL", "fallback", "contexts", "maxRPM", "maxConcurrency", "queueLimit", "queueWait", "unlisted", "listOff", "streamOff", "searches", "billing", "routing", "headers" } do body[field] = source[field] end
	end
	for field, native in { catalog = "catalog", models_url = "modelsURL", routing = "routing", billing = "billing" } do
		if dirty(draft, field) then body[native] = util.trim(text(draft[field])); if field == "billing" and body[native] == "auto" then body[native] = "" end end
	end
	for field, native in { rpm = "maxRPM", max_concurrency = "maxConcurrency", queue_length = "queueLimit", queue_timeout = "queueWait" } do
		if dirty(draft, field) then
			-- Absent maxConcurrency is native's default; explicit zero is unlimited.
			body[native] = if field == "max_concurrency" and util.trim(scalar(draft[field])) == "" then nil else number_value(draft[field])
		end
	end
	if dirty(draft, "fallback") then body.fallback = model_ids(draft.fallback) end
	if dirty(draft, "context") then
		local contexts: any = {}
		if source and type(source.contexts) == "table" then for id, value in source.contexts do contexts[id] = value end end
		local n = tokens(draft.context) or 0
		contexts["*"] = if n > 0 then n else nil
		body.contexts = contexts
	end
	for field, native in { listed = "unlisted", list_models = "listOff", stream = "streamOff", search = "searches" } do
		if dirty(draft, field) then body[native] = if field == "search" then draft[field] == true else draft[field] ~= true end
	end
end

function M.save(draft: any, cb: (boolean?, string?) -> ())
	local err = M.validate(draft)
	if err then cb(nil, err); return end
	local transport = magpie.device_transport()
	read(transport, function(value: any, read_err: string?)
		if value == nil then cb(nil, read_err); return end
		if draft.original then
			local saved = find_provider(value, draft.original.id)
			if not saved then cb(nil, "供应商已不存在，请刷新列表"); return end
			save_patches(transport, draft, saved, cb)
			return
		end
		if value.noNew == true then cb(nil, "此 Magpie 不允许添加供应商"); return end
		local source: any = nil
		if text(draft.copy_of) ~= "" then
			source = find_provider(value, draft.copy_of)
			if not source or (source.account ~= nil and source.account ~= false) then cb(nil, "复制来源不存在或是订阅账号"); return end
		end
		local preset_id = util.trim(text(draft.preset))
		local preset: any = nil
		local native_preset: any = nil
		if preset_id ~= "" then
			for _, raw in value.presets do if raw.id == preset_id then preset = preset_of(raw); native_preset = raw; break end end
			if not preset then cb(nil, "此预设需要原生 Magpie 表单，无法仅凭密钥和端点添加"); return end
			if not source and not preset.key_optional and util.trim(text(draft.key)) == "" then cb(nil, "此预设需要 API 密钥"); return end
		end
		local body: any = { new = true, id = util.trim(text(draft.id)), name = util.trim(text(draft.name)), preset = preset_id, key = util.trim(text(draft.key)), copyOf = if source then source.id else nil }
		local custom_endpoints = preset == nil or source ~= nil
		for _, field in ENDPOINTS do if preset and util.trim(text(draft[field])) ~= preset[field] then custom_endpoints = true end end
		if custom_endpoints then
			for _, field in ENDPOINTS do body[field] = if source and not dirty(draft, field) then text(source[field]) else util.trim(text(draft[field])) end
			if native_preset and not source then body.catalog = native_preset.catalog; body.headers = native_preset.headers end
		end
		body.baseAPI = if PROTOCOLS[draft.api] then draft.api else nil
		local mode = mode_of(draft)
		if mode == "picked" then body.models = model_ids(draft.models) end
		body.noModels, body.bestInFamily, body.freeOnly = mode == "none", mode == "best", mode == "free"
		new_advanced(body, draft, source)
		transport.request("POST", "/api/provider/save", body, 45000, function(result: any, save_err: string?)
			if result == nil then cb(nil, partial(save_err)); return end
			-- AddCopy deliberately inherits key routing, billing and searches.
			-- Apply explicit edits to those afterwards without ever reading keys.
			local post_pairs: { string } = {}
			-- FromPreset does not carry these two custom editor values.
			for field, native in { catalog = "catalog", models_url = "models.url" } do
				if dirty(draft, field) then table.insert(post_pairs, native .. "=" .. util.trim(text(draft[field]))) end
			end
			if source then
				if dirty(draft, "routing") then table.insert(post_pairs, "routing=" .. (if text(draft.routing) == "" then "smart" else draft.routing)) end
				if dirty(draft, "billing") then table.insert(post_pairs, "billing=" .. (if draft.billing == "auto" then "" else text(draft.billing))) end
				if dirty(draft, "search") then table.insert(post_pairs, "search=" .. (if draft.search == true then "yes" else "no")) end
			end
			if #post_pairs > 0 then
				local added: any = nil
				for _, raw in if type(result.providers) == "table" then result.providers else {} do if not find_provider(value, raw.id) then if added then cb(nil, partial("无法确定新副本 ID")); return end; added = raw end end
				if not added then cb(nil, partial("Magpie 没有返回新副本 ID")); return end
				transport.patch(added.id, post_pairs, function(ok: boolean?, patch_err: string?) cb(ok, if not ok then partial(patch_err) else nil) end)
				return
			end
			cb(true, nil)
		end)
	end)
end

local function action(id: string, path: string, timeout_ms: number, cb: (boolean?, string?) -> ())
	if not safe_id(id) then cb(nil, "供应商 ID 无效"); return end
	magpie.device_transport().request("POST", path, { id = id }, timeout_ms, function(value: any, err: string?) cb(if value ~= nil then true else nil, err) end)
end

function M.switch(id: string, on: boolean, cb: (boolean?, string?) -> ())
	action(id, if on then "/api/provider/on" else "/api/provider/off", 30000, cb)
end

function M.remove(id: string, cb: (boolean?, string?) -> ())
	action(id, "/api/provider/delete", 30000, cb)
end

function M.refresh(id: string, cb: (boolean?, string?) -> ())
	action(id, "/api/provider/models", 45000, cb)
end

function M.key_action(id: string, kind: string, options: any, cb: (boolean?, string?) -> ())
	local allowed = { add = true, replace = true, rename = true, remove = true, on = true, off = true, protocol = true, use = true }
	if not safe_id(id) or not allowed[kind] or type(options) ~= "table" then cb(nil, "密钥操作无效"); return end
	if kind ~= "add" and not fingerprint(options.ref) then cb(nil, "请选择原生密钥指纹，不能用掩码识别密钥"); return end
	local key = util.trim(text(options.key))
	if kind == "add" or kind == "replace" then
		if key == "" then cb(nil, "请输入 API 密钥"); return end
		local err = key_error(key); if err then cb(nil, err); return end
	end
	local protocol = text(options.protocol)
	if (kind == "add" or kind == "protocol") and protocol ~= "" and not KEY_PROTOCOLS[protocol] then cb(nil, "密钥协议无效"); return end
	local name = util.trim(text(options.name))
	if string.find(name, "[%c]") then cb(nil, "密钥名称不能包含控制字符"); return end
	local transport = magpie.device_transport()
	read(transport, function(value: any, err: string?)
		if value == nil then cb(nil, err); return end
		local saved = find_provider(value, id)
		if not saved or (saved.account ~= nil and saved.account ~= false) then cb(nil, "供应商不存在或是订阅账号"); return end
		if kind ~= "add" then
			local found = false
			for _, info in if type(saved.keyList) == "table" then saved.keyList else {} do if info.id == options.ref then found = true; break end end
			if not found then cb(nil, "密钥已发生变化，请刷新后再操作"); return end
		end
		local body: any = { id = id, ref = if kind ~= "add" then options.ref else nil }
		if kind == "add" or kind == "replace" then body.key = key end
		if kind == "add" or kind == "rename" then body.name = name end
		if kind == "add" or kind == "protocol" then body.protocol = protocol end
		transport.request("POST", "/api/keys/" .. kind, body, 30000, function(result: any, key_err: string?) cb(if result ~= nil then true else nil, if result == nil then partial(key_err) else nil) end)
	end)
end

local function typed_body(draft: any): (any?, string?)
	if type(draft) ~= "table" then return nil, "供应商表单无效" end
	local key = util.trim(text(draft.key))
	local err = key_error(key)
	if err then return nil, err end
	local body: any = { typed = true, key = key }
	for _, field in ENDPOINTS do
		-- Untouched sanitized display URLs must not replace native URLs that
		-- contain credentials. Native typed retains omitted fields and keys.
		if (not draft.original and text(draft.copy_of) == "") or dirty(draft, field) then
			local url = util.trim(text(draft[field]))
			if url ~= "" then local why = url_error(url); if why then return nil, why end
			elseif (draft.original and text(draft.original[field]) ~= "") or text(draft.copy_of) ~= "" then return nil, "原生试用 API 会保留已保存的空白端点；移除端点后请先保存再测试或获取" end
			body[field] = url
		end
	end
	if draft.original and dirty(draft, "models_url") and text(draft.models_url) == "" and type(draft.original.advanced) == "table" and text(draft.original.advanced.models_url) ~= "" then
		return nil, "原生试用 API 会保留已保存的空白模型列表地址；清除后请先保存再获取"
	end
	if dirty(draft, "models_url") or (not draft.original and text(draft.copy_of) == "") then
		local url = util.trim(text(draft.models_url))
		if url ~= "" then local why = url_error(url); if why then return nil, why end end
		body.modelsURL = url
	end
	return body, nil
end

local function clone_typed(transport: any, draft: any, body: any, cb: (any?, string?) -> ())
	if text(draft.copy_of) == "" then cb(body, nil); return end
	if not safe_id(draft.copy_of) then cb(nil, "复制来源 ID 无效"); return end
	read(transport, function(value: any, err: string?)
		if value == nil then cb(nil, err); return end
		local source = find_provider(value, draft.copy_of)
		if not source or (source.account ~= nil and source.account ~= false) then cb(nil, "复制来源不存在或是订阅账号"); return end
		for _, field in ENDPOINTS do if not dirty(draft, field) then body[field] = source[field] end end
		if not dirty(draft, "models_url") then body.modelsURL = source.modelsURL end
		body.headers = source.headers
		cb(body, nil)
	end)
end

function M.fetch_models(draft: any, cb: (any?, string?) -> ())
	local body, err = typed_body(draft)
	if not body then cb(nil, err); return end
	local transport = magpie.device_transport()
	if draft.original then
		if not safe_id(draft.original.id) then cb(nil, "供应商 ID 无效"); return end
		body.id = draft.original.id
		transport.request("POST", "/api/provider/models", body, 45000, function(result: any, fetch_err: string?)
			if result == nil then cb(nil, fetch_err); return end
			read(transport, function(value: any, read_err: string?)
				if value == nil then cb(nil, read_err); return end
				local raw = find_provider(value, body.id)
				local provider = provider_of(raw)
				if not provider then cb(nil, "供应商已不存在，请刷新列表"); return end
				cb({ models = provider.models, dropped = strings(result.dropped), provider = provider }, nil)
			end)
		end)
		return
	end
	if text(draft.copy_of) ~= "" and body.key == "" then cb(nil, "原生暂存模型列表不能借用副本来源的密钥；请填写密钥，或保存副本后获取（不会更改来源供应商）"); return end
	body.preset, body.name = text(draft.preset), text(draft.name)
	clone_typed(transport, draft, body, function(typed: any, clone_err: string?)
		if not typed then cb(nil, clone_err); return end
		transport.request("POST", "/api/provider/list", typed, 45000, function(value: any, fetch_err: string?)
			if value == nil then cb(nil, fetch_err); return end
			if type(value) ~= "table" or type(value.models) ~= "table" then cb(nil, "Magpie 没有返回模型列表"); return end
			cb({ models = models_of(value.models) }, nil)
		end)
	end)
end

local function test_error(row: any): string?
	if row.ok == true then return nil end
	local status = tonumber(row.status)
	if status == 401 or status == 403 then return "鉴权失败" end
	if status == 429 then return "限流或额度不足" end
	if status == 404 then return "端点或模型不存在" end
	local message = string.lower(text(row.error))
	if string.find(message, "timeout", 1, true) or string.find(message, "deadline", 1, true) then return "请求超时" end
	if status and status >= 500 then return "供应商服务错误" end
	return "请求未成功；详细诊断请在 Magpie 原生页面查看"
end

local function test_rows(value: any, draft: any?, detected: boolean): { any }?
	if type(value) ~= "table" or type(value.results) ~= "table" then return nil end
	local results: { any } = {}
	for _, row in value.results do
		if type(row) == "table" and (not detected or (PROTOCOLS[row.protocol] and text(draft[row.protocol]) ~= "")) then
			local status, ms = tonumber(row.status), tonumber(row.ms)
			table.insert(results, { protocol = if PROTOCOLS[row.protocol] then row.protocol else "unknown", model = shown(row.model), ok = row.ok == true,
				status = if status and status >= 100 and status <= 599 then status else nil,
				ms = if ms and ms == ms and ms >= 0 and ms < math.huge then ms else nil, error = test_error(row) })
		end
	end
	return results
end

function M.test(id: string, cb: (any?, string?) -> (), draft: any?, selected: { string }?)
	local transport = magpie.device_transport()
	local body: any = { id = id }
	if draft then
		local typed, err = typed_body(draft)
		if not typed then cb(nil, err); return end
		body = typed
	end
	local is_new = draft ~= nil and draft.original == nil
	if not is_new then
		if not safe_id(id) then cb(nil, "供应商 ID 无效"); return end
		body.id = id
		if selected then if #selected == 0 then cb(nil, "请先选择要测试的模型"); return end; body.test = selected end
		transport.request("POST", "/api/provider/test", body, if selected then 190000 else 45000, function(value: any, err: string?)
			if value == nil then cb(nil, err); return end
			local results = test_rows(value, draft, false)
			if not results or #results == 0 then cb(nil, "此供应商没有可测试的 API 端点"); return end
			cb({ results = results }, nil)
		end)
		return
	end
	-- The native test endpoint requires a saved id. Native detection is its
	-- public unsaved equivalent, with the same real tiny endpoint requests.
	body.new, body.copyOf = true, if safe_id(draft.copy_of) then draft.copy_of else nil
	if selected and #selected == 0 then cb(nil, "请先选择要测试的模型"); return end
	body.picked = model_ids(draft.models)
	local results: { any } = {}
	local has_conversation = false
	for _, field in { "chat", "responses", "anthropic", "gemini" } do if text(draft[field]) ~= "" then has_conversation = true end end
	local has_decide = text(draft.decide) ~= ""
	if not has_conversation and not has_decide then cb(nil, "请至少填写一个可测试的 API 端点"); return end
	-- Native detect treats a decision URL as a separate request. Try both
	-- families when More endpoints contains a decision and conversation API.
	local function ask(index: number, decision: boolean)
		local request: any = {}
		for field, value in body do request[field] = value end
		request.decide = if decision then body.decide else ""
		if selected then request.model = selected[index] end
		transport.request("POST", "/api/provider/detect", request, 45000, function(value: any, err: string?)
			if value == nil then cb(nil, err); return end
			local rows = test_rows(value, draft, true)
			if not rows then cb(nil, "Magpie 没有返回端点测试结果"); return end
			for _, row in rows do table.insert(results, row) end
			if has_decide and not decision then ask(index, true); return end
			if selected and index < #selected then ask(index + 1, not has_conversation); return end
			if #results == 0 then cb(nil, "此供应商没有可测试的 API 端点"); return end
			cb({ results = results }, nil)
		end)
	end
	clone_typed(transport, draft, body, function(typed: any, err: string?)
		if not typed then cb(nil, err); return end
		body = typed
		ask(1, not has_conversation)
	end)
end

return M

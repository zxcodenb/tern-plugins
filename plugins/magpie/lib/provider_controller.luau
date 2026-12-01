--!strict
-- Magpie's provider workflow: pick a vendor, edit directly, stage model picks.
local magpie = require("./magpie")
local api = require("./providers")
local forms = require("./provider_view")
local util = require("./util")

local M = {}
local ENDPOINTS = { "chat", "responses", "anthropic", "gemini", "decide" }
local ADVANCED = { "catalog", "models_url", "fallback", "context", "rpm", "max_concurrency", "queue_length", "queue_timeout", "billing", "routing", "listed", "list_models", "stream", "search" }
local LIST_QUERY_ID = "main.content.providers.search.value"
local PRESET_QUERY_ID = "main.content.providers.add.query"

local function length16(text: string): number
	local n = 0
	for _, cp in utf8.codes(text) do n += if cp > 0xFFFF then 2 else 1 end
	return n
end

local function byte_at(text: string, offset: number): number
	local n = 0
	for byte, cp in utf8.codes(text) do
		local width = if cp > 0xFFFF then 2 else 1
		if n + width > offset then return byte end
		n += width
	end
	return #text + 1
end

local function splice(text: string, from: number, to: number, inserted: string): string
	return string.sub(text, 1, byte_at(text, from) - 1) .. inserted .. string.sub(text, byte_at(text, to))
end

local function ids(text: string): { string }
	local out, seen = {}, {}
	for value in string.gmatch(text, "[^,\r\n]+") do
		local id = util.trim(value)
		if id ~= "" and not seen[id] then table.insert(out, id); seen[id] = true end
	end
	return out
end

local function find(state: any, id: string): any?
	for _, p in state.providers do if p.id == id then return p end end
	return nil
end

local function changed(draft: any): boolean
	if not draft then return false end
	for _, value in draft.dirty do if value then return true end end
	return draft.key ~= ""
end

function M.new(hooks: any): any
	local C = {}

	local function current(state: any, epoch: number): boolean
		return hooks.alive(state) and state.epoch == epoch
	end

	local function focus(state: any, scope: string, field: string)
		state.provider_focus = { scope = scope, field = field }
		local owner = if scope == "form" then state.provider_form elseif scope == "key" then state.provider_key_form else nil
		if owner then
			owner.field = field
			owner.cursors[field] = owner.cursors[field] or length16(owner[field] or "")
		end
		local node = if scope == "list" then LIST_QUERY_ID elseif scope == "picker" then PRESET_QUERY_ID elseif scope == "key" then forms.key_field_id(field) else forms.field_id(field)
		hooks.render(state)
		local epoch = state.epoch
		tern.timer(0, function()
			if current(state, epoch) and state.provider_focus and state.provider_focus.scope == scope and state.provider_focus.field == field then
				state.cx:frame({ { "focus", node } })
			end
		end)
	end

	local function unfocus(state: any)
		state.provider_focus = nil
		state.cx:frame({ { "focus", nil } })
	end

	function C.reset(state: any)
		state.providers, state.presets = {}, {}
		state.providers_loaded, state.providers_loading = false, false
		state.providers_error, state.provider_id, state.provider_form = nil, nil, nil
		state.provider_result, state.provider_key_form, state.provider_focus = nil, nil, nil
		state.provider_query, state.provider_preset_query = "", ""
		state.provider_query_cursor, state.provider_preset_query_cursor = 0, 0
		state.provider_adding, state.providers_show_off = false, false
		state.provider_revision = (state.provider_revision or 0) + 1
	end

	function C.load(state: any, done: (() -> ())?)
		local epoch, revision = state.epoch, state.provider_revision
		state.providers_loading = true
		magpie.set_device(state.device)
		api.list(function(data: any, err: string?)
			if not current(state, epoch) then return end
			if state.provider_revision == revision then
				state.providers_loading = false
				if data then
					state.providers, state.presets = data.providers, data.presets
					state.providers_loaded, state.providers_error = true, nil
					if state.provider_id and not find(state, state.provider_id) then
						state.provider_id, state.provider_form, state.provider_key_form = nil, nil, nil
					end
					local draft = state.provider_form
					if draft and draft.original then
						local fresh = find(state, draft.original.id)
						if fresh then draft.original = fresh end
					end
				else
					state.providers_error = err or "读取供应商失败"
				end
				hooks.normalize_selection(state)
			end
			if done then done() end
			hooks.render(state)
		end)
	end

	function C.restore_focus(state: any)
		local form = state.provider_key_form or state.provider_form
		if not form then return end
		local scope = if state.provider_key_form then "key" else "form"
		local fields = if state.provider_key_form then (if form.kind == "rename" then { "name" } elseif form.kind == "replace" then { "key" } else { "name", "key" }) else forms.editable_fields(form)
		local field = if table.find(fields, form.field) then form.field else fields[1]
		focus(state, scope, field)
	end

	local function finish_mutation(state: any, text: string, keep_editor: boolean?)
		state.provider_revision += 1
		if not keep_editor then state.provider_result = nil end
		C.load(state, function()
			state.busy = nil
			if state.providers_error then hooks.problem(state, "操作已保存，读取供应商失败", state.providers_error)
			else hooks.toast(state, "success", text) end
			hooks.reload_dependents(state)
			if keep_editor then C.restore_focus(state) end
		end)
	end

	local function mutation(state: any, label: string, call: any, success: string, keep_editor: boolean?)
		if state.busy then return end
		local epoch = state.epoch
		state.busy = label
		hooks.clear_problem(state)
		hooks.render(state)
		magpie.set_device(state.device)
		call(function(ok: boolean?, err: string?)
			if not current(state, epoch) then return end
			if not ok then
				state.busy = nil
				if state.provider_form then state.provider_form.error = err or (label .. "失败")
				else hooks.problem(state, label .. "失败", err) end
				hooks.render(state)
				return
			end
			finish_mutation(state, success, keep_editor)
		end)
	end

	function C.request_leave(state: any, next_action: string?): boolean
		if state.busy and (state.provider_form or state.provider_key_form) then return true end
		if changed(state.provider_form) then
			state.confirm = { kind = "provider-discard", title = "放弃未保存的更改？", detail = state.provider_form.name, next_action = next_action }
			hooks.render(state)
			return true
		end
		state.provider_form, state.provider_key_form, state.provider_id = nil, nil, nil
		unfocus(state)
		return false
	end

	local function open_form(state: any, original: any?, preset: any?, copy: boolean?)
		local source = original or preset
		local draft: any = {
			original = if copy then nil else original,
			copy_of = if copy and original then original.id else nil,
			id = if original and not copy then original.id else "",
			name = if copy and source then source.name .. " 副本" elseif source then source.name else "",
			preset = source and source.preset or (preset and preset.id or ""),
			key = "", models = source and table.concat(source.picked_ids or source.model_ids or {}, ", ") or "",
			model_mode = source and source.model_mode or "list",
			model_list = source and table.clone(source.models or {}) or {},
			model_query = "", model_add = "", api = source and source.base_api or "chat",
			more_endpoints = false, advanced_open = false, model_show_all = false,
			cursors = {}, dirty = {}, error = nil, field = "name",
		}
		for _, field in ENDPOINTS do draft[field] = source and source[field] or "" end
		local settings = source and source.advanced or {}
		for _, field in ADVANCED do
			local value = settings[field]
			if value == nil then
				value = if field == "listed" or field == "list_models" or field == "stream" then true elseif field == "search" then false else ""
			end
			draft[field] = value
		end
		if preset then draft.catalog = preset.catalog or "" end
		if not source or draft[draft.api] == "" then
			draft.api = "chat"
			for _, field in ENDPOINTS do if draft[field] ~= "" then draft.api = field; break end end
		end
		state.provider_form, state.provider_id = draft, original and not copy and original.id or nil
		state.provider_result, state.provider_key_form, state.confirm = nil, nil, nil
		local fields = forms.editable_fields(draft)
		focus(state, "form", if preset and draft.name ~= "" and table.find(fields, "key") then "key" else fields[1])
	end

	local function save(state: any)
		local draft = state.provider_form
		if not draft or state.busy then return end
		local err = api.validate(draft)
		if err then draft.error = err; hooks.render(state); return end
		local request = table.clone(draft)
		request.dirty = table.clone(draft.dirty)
		local epoch = state.epoch
		state.busy, draft.error = "保存供应商…", nil
		hooks.clear_problem(state)
		magpie.set_device(state.device)
		api.save(request, function(ok: boolean?, save_err: string?)
			request.key = ""
			if not current(state, epoch) then return end
			if not ok then
				state.busy, draft.error = nil, save_err or "保存供应商失败"
				hooks.render(state)
				return
			end
			state.provider_form, state.provider_id, state.provider_adding = nil, nil, false
			unfocus(state)
			finish_mutation(state, if draft.original then "供应商已保存" else "供应商已添加")
		end)
		draft.key = ""
		hooks.render(state)
	end

	local function selected_models(draft: any): { string }
		if draft.model_mode == "none" then return {} end
		if draft.model_mode == "picked" then return ids(draft.models) end
		local out = {}
		for _, model in draft.model_list do
			local listed = draft.model_mode == "list" and #out < 24
			if not model.no_api and (listed or draft.model_mode == "best" and model.best or draft.model_mode == "free" and model.free) then table.insert(out, model.id) end
		end
		return out
	end

	local function fetch_models(state: any)
		local draft = state.provider_form
		if not draft or state.busy then return end
		local epoch = state.epoch
		state.busy, draft.error = "获取模型…", nil
		magpie.set_device(state.device)
		api.fetch_models(draft, function(data: any, err: string?)
			if not current(state, epoch) or state.provider_form ~= draft then return end
			state.busy = nil
			if data then
				local have = {}
				for _, m in data.models do have[m.id] = true end
				local dropped = data.dropped or {}
				local picks = {}
				for _, id in ids(draft.models) do
					if not table.find(dropped, id) then
						table.insert(picks, id)
						if not have[id] then table.insert(data.models, { id = id, name = id, on = true }) end
					end
				end
				if #dropped > 0 then draft.models = table.concat(picks, ", ") end
				draft.model_list = data.models
			else draft.error = err or "获取模型失败" end
			hooks.render(state)
		end)
		hooks.render(state)
	end

	local function test(state: any, models: boolean)
		local draft = state.provider_form
		if not draft or state.busy then return end
		local picks = if models then selected_models(draft) else nil
		if models and #picks == 0 then draft.error = "请先选择模型"; hooks.render(state); return end
		local epoch = state.epoch
		state.busy, draft.error, state.provider_result = "测试供应商…", nil, nil
		magpie.set_device(state.device)
		api.test(draft.original and draft.original.id or "", function(data: any, err: string?)
			if not current(state, epoch) or state.provider_form ~= draft then return end
			state.busy = nil
			if data then state.provider_result = { id = state.provider_id or "", results = data.results }
			else draft.error = err or "测试供应商失败" end
			hooks.render(state)
		end, draft, picks)
		hooks.render(state)
	end

	local function set_picks(draft: any, values: { string }, mode: string?)
		draft.models, draft.model_mode = table.concat(values, ", "), mode or (if #values > 0 then "picked" else "none")
		draft.dirty.models, draft.dirty.model_mode = true, true
	end

	local function key_form(state: any, kind: string, index: number?)
		local p = state.provider_form and state.provider_form.original
		local key = p and index and p.keys[index]
		if not p or (kind ~= "add" and not key) then return end
		state.provider_key_form = { kind = kind, provider_id = p.id, ref = key and key.id, name = key and key.name or "", key = "", protocol = key and key.protocol or "", field = if kind == "rename" then "name" else "key", cursors = {}, error = nil }
		focus(state, "key", state.provider_key_form.field)
	end

	local function save_key(state: any)
		local form = state.provider_key_form
		if not form or state.busy then return end
		if form.kind ~= "rename" and util.trim(form.key) == "" then form.error = "请输入 API 密钥"; hooks.render(state); return end
		local epoch = state.epoch
		local body = { ref = form.ref, name = form.name, key = form.key, protocol = form.protocol }
		state.busy, form.error = "保存密钥…", nil
		magpie.set_device(state.device)
		api.key_action(form.provider_id, form.kind, body, function(ok: boolean?, err: string?)
			body.key = ""
			if not current(state, epoch) then return end
			if not ok then state.busy, form.error = nil, err or "保存密钥失败"; hooks.render(state); return end
			state.provider_key_form = nil
			unfocus(state)
			finish_mutation(state, "密钥已保存", true)
		end)
		form.key = ""
		hooks.render(state)
	end

	function C.action(state: any, act: string): boolean
		if not string.match(act, "^provider%-") then return false end
		if state.busy then return true end
		if act == "provider-save" then save(state)
		elseif act == "provider-cancel" then
			if not C.request_leave(state) then hooks.render(state) end
		elseif act == "provider-add" or act == "provider-custom" or string.match(act, "^provider%-preset:") or string.match(act, "^provider%-open:") or string.match(act, "^provider%-duplicate:") then
			if C.request_leave(state, act) then return true end
			if act == "provider-add" then state.provider_adding = true; focus(state, "picker", "query")
			elseif act == "provider-custom" then open_form(state, nil, nil)
			else
				local kind, id = string.match(act, "^provider%-(%a+):(.+)$")
				if kind == "preset" then
					local preset = nil
					for _, p in state.presets do if p.id == id then preset = p; break end end
					if preset then
						local existing = nil
						for _, p in state.providers do if p.preset == id then existing = p; break end end
						open_form(state, existing, if existing then nil else preset)
					end
				else
					local original = find(state, id)
					if original then open_form(state, original, nil, kind == "duplicate") end
				end
			end
		elseif act == "provider-add-close" then state.provider_adding = false; unfocus(state)
		elseif act == "provider-off-fold" then state.providers_show_off = not state.providers_show_off
		elseif act == "provider-more" or act == "provider-advanced" then
			local draft = state.provider_form
			if draft then
				local field = if act == "provider-more" then "more_endpoints" else "advanced_open"
				draft[field] = not draft[field]
				focus(state, "form", forms.editable_fields(draft)[1])
			end
		elseif act == "provider-fetch" then fetch_models(state)
		elseif act == "provider-test" or act == "provider-test-models" then test(state, act == "provider-test-models")
		elseif act == "provider-model-all" or act == "provider-model-none" or act == "provider-model-add" or act == "provider-model-show-all" or string.match(act, "^provider%-model:") then
			local draft = state.provider_form
			if not draft then return true end
			local picks = ids(draft.models)
			if act == "provider-model-show-all" then draft.model_show_all = not draft.model_show_all
			elseif act == "provider-model-none" then set_picks(draft, {})
			elseif act == "provider-model-add" then
				local additions = ids(draft.model_add)
				if #additions > 0 then
					if draft.model_mode ~= "picked" then picks = selected_models(draft) end
					for _, id in additions do
						if not table.find(picks, id) then table.insert(picks, id) end
						local exists = false
						for _, m in draft.model_list do if m.id == id then exists = true; break end end
						if not exists then table.insert(draft.model_list, { id = id, name = id, on = true }) end
					end
					set_picks(draft, picks)
					draft.model_add, draft.cursors.model_add = "", 0
				end
			elseif act == "provider-model-all" then
				local query = string.lower(util.trim(draft.model_query))
				for _, m in draft.model_list do
					if not m.no_api and (query == "" or string.find(string.lower(m.id .. " " .. (m.name or "")), query, 1, true)) and not table.find(picks, m.id) then table.insert(picks, m.id) end
				end
				set_picks(draft, picks)
			else
				local index = tonumber(string.match(act, "^provider%-model:(%d+)$"))
				local m = index and draft.model_list[index]
				if m and not m.no_api then
					local index_on = table.find(picks, m.id)
					if index_on then table.remove(picks, index_on) else table.insert(picks, m.id) end
					set_picks(draft, picks)
				end
			end
		elseif act == "provider-key-save" then save_key(state)
		elseif act == "provider-key-cancel" then state.provider_key_form = nil; C.restore_focus(state)
		elseif string.match(act, "^provider%-key%-") then
			local kind, target = string.match(act, "^provider%-key%-(%a+):(.+)$")
			if kind == "add" then key_form(state, "add")
			elseif kind == "replace" or kind == "rename" then key_form(state, kind, tonumber(target))
			else
				local p = state.provider_form and state.provider_form.original
				local k = p and p.keys[tonumber(target) or 0]
				if p and k then
					if kind == "remove" then state.confirm = { kind = "provider-key-delete", id = p.id, ref = k.id, title = "移除密钥？", detail = k.name ~= "" and k.name or k.masked }
					elseif kind == "toggle" or kind == "use" then
						mutation(state, "更新密钥", function(cb: any) api.key_action(p.id, if kind == "use" then "use" elseif k.on then "off" else "on", { ref = k.id }, cb) end, "密钥已更新", true)
					end
				end
			end
		else
			local kind, id = string.match(act, "^provider%-(%a+):(.+)$")
			local p = id and find(state, id)
			if p and kind == "toggle" then mutation(state, "切换供应商", function(cb: any) api.switch(id, p.off, cb) end, if p.off then "供应商已启用" else "供应商已停用", true)
			elseif p and kind == "remove" then state.confirm = { kind = "provider-delete", id = p.id, title = "移除供应商？", detail = p.name .. "（" .. p.id .. "）" } end
		end
		hooks.render(state)
		return true
	end

	function C.remove_confirmed(state: any, id: string)
		state.provider_form, state.provider_key_form = nil, nil
		mutation(state, "移除供应商", function(cb: any) api.remove(id, cb) end, "供应商已移除")
	end

	function C.confirm(state: any, confirm: any): string?
		if confirm.kind == "provider-discard" then
			state.provider_form, state.provider_id, state.provider_key_form = nil, nil, nil
			unfocus(state)
			return confirm.next_action
		elseif confirm.kind == "provider-key-delete" then
			mutation(state, "移除密钥", function(cb: any) api.key_action(confirm.id, "remove", { ref = confirm.ref }, cb) end, "密钥已移除", true)
		end
		return nil
	end

	local function text_owner(state: any): (any?, string?, string?)
		local f = state.provider_focus
		if not f then return nil, nil, nil end
		if f.scope == "list" then return state, "provider_query", "provider_query_cursor" end
		if f.scope == "picker" then return state, "provider_preset_query", "provider_preset_query_cursor" end
		local owner = if f.scope == "key" then state.provider_key_form else state.provider_form
		return owner, f.field, nil
	end

	local function apply_value(state: any, owner: any, field: string, cursor_field: string?, value: string, cursor: number)
		local old = owner[field]
		owner[field] = value
		if cursor_field then owner[cursor_field] = cursor else owner.cursors[field] = cursor end
		if owner == state.provider_form and field ~= "model_query" and field ~= "model_add" and old ~= value then owner.dirty[field] = true end
		if owner.error then owner.error = nil end
		if cursor_field == "provider_query_cursor" then hooks.normalize_selection(state) end
		hooks.render(state)
	end

	function C.event(state: any, ev: any): boolean
		if state.busy then
			-- Update confirmation must still explain why it is unavailable
			-- while a supplier draft blocks other events.
			local act = if ev.ev == "action" and type(ev.act) == "string" then ev.act else nil
			if act ~= "update-restart-now" and act ~= "update-reconnect" and act ~= "confirm-yes" and act ~= "confirm-no" then
				return state.provider_form ~= nil or state.provider_key_form ~= nil
			end
		end
		if ev.ev == "change" then
			local id = type(ev.id) == "string" and string.match(ev.id, "%.provider%-toggle:(.+)$")
			if id then C.action(state, "provider-toggle:" .. id); return true end
			local key_form = state.provider_key_form
			if key_form and ev.id == forms.key_field_id("protocol") and type(ev.value) == "string" then key_form.protocol = ev.value; hooks.render(state); return true end
			local draft = state.provider_form
			local key_index = type(ev.id) == "string" and tonumber(string.match(ev.id, "%.key%-protocol:(%d+)$"))
			local provider = draft and draft.original
			local key = provider and key_index and provider.keys[key_index]
			if key and type(ev.value) == "string" then
				mutation(state, "更新密钥协议", function(cb: any) api.key_action(provider.id, "protocol", { ref = key.id, protocol = ev.value }, cb) end, "密钥协议已更新", true)
				return true
			end
			if draft then
				for _, field in { "api", "model_mode", "billing", "routing", "listed", "list_models", "stream", "search" } do
					if ev.id == forms.field_id(field) then
						if field == "api" and table.find(ENDPOINTS, ev.value) then
							local old = draft.api
							if draft[ev.value] == "" and draft[old] ~= "" and (not draft.original or draft[old] ~= draft.original[old]) then
								draft[ev.value], draft[old] = draft[old], draft.original and draft.original[old] or ""
								draft.dirty[ev.value], draft.dirty[old] = true, true
							end
							draft.api = ev.value
							draft.dirty.api = true
							focus(state, "form", ev.value)
						elseif field == "model_mode" and table.find({ "list", "picked", "best", "free", "none" }, ev.value) then
							if draft.model_mode == "picked" then draft.previous_picks = draft.models end
							draft.models = if ev.value == "picked" then draft.previous_picks or draft.models else ""
							draft.model_mode, draft.dirty.model_mode = ev.value, true
						elseif field == "listed" or field == "list_models" or field == "stream" or field == "search" then
							if type(ev.value) == "boolean" then draft[field], draft.dirty[field] = ev.value, true end
						elseif type(ev.value) == "string" then draft[field], draft.dirty[field] = ev.value, true end
						hooks.render(state)
						return true
					end
				end
			end
		end
		if ev.ev ~= "focus" and ev.ev ~= "edit" then return false end
		if ev.ev == "focus" then
			if ev.id == LIST_QUERY_ID then focus(state, "list", "query"); return true end
			if ev.id == PRESET_QUERY_ID then focus(state, "picker", "query"); return true end
			local form = state.provider_key_form or state.provider_form
			if form then
				local scope = if state.provider_key_form then "key" else "form"
				local fields = if scope == "key" then (if form.kind == "rename" then { "name" } elseif form.kind == "replace" then { "key" } else { "name", "key" }) else forms.editable_fields(form)
				for _, field in fields do
					local id = if scope == "key" then forms.key_field_id(field) else forms.field_id(field)
					if ev.id == id then focus(state, scope, field); return true end
				end
			end
		end
		local owner, field, cursor_field = text_owner(state)
		if not owner or not field then return false end
		local f = state.provider_focus
		local node = if f.scope == "list" then LIST_QUERY_ID elseif f.scope == "picker" then PRESET_QUERY_ID elseif f.scope == "key" then forms.key_field_id(field) else forms.field_id(field)
		if ev.ev == "edit" and ev.id == node then
			local value = owner[field]
			if ev.len == nil or ev.len == length16(value) then
				local inserted = string.gsub(ev.text or "", "[\r\n]", " ")
				local updated = splice(value, ev.from or 0, ev.to or ev.from or 0, inserted)
				apply_value(state, owner, field, cursor_field, updated, util.clamp(ev.cursor or length16(updated), 0, length16(updated)))
			end
			return true
		end
		return false
	end

	function C.key(state: any, key: any): boolean
		if state.confirm then return false end
		local modal = state.provider_key_form or state.provider_form
		if state.busy and modal then return true end
		if key.name == "escape" then
			if state.provider_key_form then C.action(state, "provider-key-cancel"); return true end
			if state.provider_form then C.action(state, "provider-cancel"); return true end
			if state.provider_adding then
				if state.provider_preset_query ~= "" then state.provider_preset_query, state.provider_preset_query_cursor = "", 0; hooks.render(state)
				else C.action(state, "provider-add-close") end
				return true
			end
			if state.provider_focus then unfocus(state); return true end
		end
		local owner, field, cursor_field = text_owner(state)
		if not owner or not field then return false end
		if key.name == "tab" and modal then
			local fields = if state.provider_key_form then (if modal.kind == "rename" then { "name" } elseif modal.kind == "replace" then { "key" } else { "name", "key" }) else forms.editable_fields(modal)
			local index = table.find(fields, field) or 1
			index = (index - 1 + (if key.shift then -1 else 1)) % #fields + 1
			focus(state, if state.provider_key_form then "key" else "form", fields[index])
			return true
		elseif key.name == "enter" then
			if state.provider_key_form then save_key(state)
			elseif state.provider_form and field == "model_add" then C.action(state, "provider-model-add")
			elseif state.provider_form and field ~= "model_query" then save(state) end
			return true
		elseif key.ctrl or key.alt or key.meta then return true end
		local value = owner[field]
		local cursor = if cursor_field then owner[cursor_field] else owner.cursors[field] or length16(value)
		local byte = byte_at(value, cursor)
		local previous = if byte > 1 then length16(string.sub(value, utf8.offset(value, -1, byte) or 1, byte - 1)) else 0
		local next_byte = utf8.offset(value, 2, byte) or (#value + 1)
		local following = if byte <= #value then length16(string.sub(value, byte, next_byte - 1)) else 0
		if key.name == "left" then cursor -= previous
		elseif key.name == "right" then cursor += following
		elseif key.name == "home" then cursor = 0
		elseif key.name == "end" then cursor = length16(value)
		elseif key.name == "backspace" then value = splice(value, cursor - previous, cursor, ""); cursor -= previous
		elseif key.name == "delete" then value = splice(value, cursor, cursor + following, "")
		elseif type(key.text) == "string" and key.text ~= "" then
			local inserted = string.gsub(key.text, "[\r\n]", " ")
			value = splice(value, cursor, cursor, inserted); cursor += length16(inserted)
		else return modal ~= nil end
		apply_value(state, owner, field, cursor_field, value, cursor)
		return true
	end

	return C
end

return M

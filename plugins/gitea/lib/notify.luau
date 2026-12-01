--!strict
local F = require("./failures")
local N = {}
local KEY = "failure_notifications"


local function workflow_name(watch: any, run: any): string?
	for _, group in watch.groups do
		if group.workflow == run.workflow then
			return if type(group.name) == "string" and group.name ~= "" then group.name else run.workflow
		end
	end
	return nil
end

function N.new(kv: any): any
	local store: any = nil
	local notifier = {}

	function notifier.observe(cx: any, base: string, watch: any): string?
		if not store then
			local ok, value = pcall(kv.get, KEY)
			if not ok then return "无法读取失败提醒记录；请检查插件数据目录中的 kv.json" end
			local restored, err = F.restore(value)
			if not restored then return "失败提醒记录格式错误：" .. (err :: string) end
			store = restored
		end

		local key = F.key(base, watch.repo, watch.branch)
		local previous = store.scopes[key]
		local scope, events = F.reduce(previous, watch.branch, watch.runs)
		if previous == scope then return nil end

		local scopes = table.clone(store.scopes)
		scopes[key] = scope
		local updated = { version = 1, scopes = scopes }
		local saved = pcall(kv.set, KEY, updated)
		if not saved then return "无法保存失败提醒记录；未发送提醒，请检查插件数据目录" end
		store = updated

		for _, run in events do
			local name = workflow_name(watch, run)
			if name then
				local message = F.message(watch.repo, watch.branch, name, run)
				cx:status(nil)
				cx:status("error", { msg = message })
				cx:toast("error", "Gitea 构建失败", message)
			end
		end
		return nil
	end

	return notifier
end

return N

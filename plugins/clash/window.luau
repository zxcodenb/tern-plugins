--!strict
-- Window half: open/focus the panel, set the SSH target, and add a
-- subscription through a native prompt.

local clash = require("./lib/clash")
local util = require("./lib/util")

local KIND = "clash.panel"
local adding = false

local function open_panel(cx: WindowCx)
	for _, pane in cx.session:panes() do
		if string.sub(pane.title, 1, 5) == "Clash" then
			cx.layout:focus(pane.pane)
			return
		end
	end
	if cx:new_block(KIND, nil, "beside") == nil then
		cx:toast("error", "Clash 插件未加载", "请在运行终端的主机上启用 clash 插件")
	end
end

local function current_target(): string
	local ok, value = pcall(tern.kv.get, "ssh_target")
	if ok and type(value) == "string" then
		return value
	end
	return ""
end

local function save_target(cx: WindowCx, target: string)
	local ok, value = pcall(tern.kv.set, "ssh_target", if target == "" then nil else target)
	if not ok then
		cx:toast("error", "保存失败", tostring(value))
		return
	end
	if target == "" then
		cx:toast("info", "已恢复自动选择", "使用上次成功目标和 CLASH_SSH_TARGET")
	else
		cx:toast("success", "已保存 SSH target", target)
	end
end

tern.command({
	id = "open",
	title = "Clash: 打开面板",
	icon = "globe",
	run = open_panel,
})

local function bump_revision()
	local ok, value = pcall(tern.kv.get, "subs_revision")
	local revision = if ok and type(value) == "number" then value else 0
	pcall(tern.kv.set, "subs_revision", revision + 1)
end

local function kv_string(name: string): string?
	local ok, value = pcall(tern.kv.get, name)
	if ok and type(value) == "string" then
		return value
	end
	return nil
end

local function toast_later(level: string, text: string, sub: string?)
	tern.timer(0, function(cx: WindowCx?)
		if cx then
			cx:toast(level, text, sub)
		end
	end)
end

local function start_add(cx: WindowCx, url: string)
	if adding then
		cx:toast("info", "已有订阅正在添加")
		return
	end
	adding = true
	cx:toast("info", "正在添加订阅", util.mask_host(url))
	clash.select_target(kv_string("ssh_target"), kv_string("last_target"), function(target: string?, target_err: string?)
		if not target then
			adding = false
			toast_later("error", "添加订阅失败", util.first_lines(target_err or "SSH 不可达", 1))
			return
		end
		clash.add_profile(target, url, function(ok: boolean?, err: string?)
			adding = false
			if not ok then
				toast_later("error", "添加订阅失败", util.first_lines(err or "", 1))
				return
			end
			bump_revision()
			toast_later("success", "订阅已添加", "面板将在 5 秒内刷新")
		end)
	end)
end

local function add_subscription(cx: WindowCx)
	cx:prompt({
		placeholder = "https://… 或 file://…",
		icon = "link",
		action = "添加",
	}):next(function(text: string?, err: string?, next_cx: WindowCx?)
		if not next_cx or err or text == nil then
			return
		end
		local url = string.gsub(string.gsub(text, "^%s+", ""), "%s+$", "")
		if not (string.match(url, "^https?://") or string.match(url, "^file://")) then
			next_cx:toast("error", "订阅地址格式不对", "支持 http(s):// 与 file://")
			return
		end
		start_add(next_cx, url)
	end)
end

tern.route.link(function(link, cx)
	if link.url ~= "clash:add" then
		return nil
	end
	add_subscription(cx)
	return { handled = true }
end)

tern.command({
	id = "add",
	title = "Clash: 添加订阅…",
	icon = "plus",
	run = add_subscription,
})

tern.command({
	id = "setup",
	title = "Clash: 设置连接…",
	icon = "server",
	run = function(cx: WindowCx)
		cx:prompt({
			value = current_target(),
			placeholder = "user@host.example",
			icon = "server",
			action = "保存",
		}):next(function(text: string?, err: string?, next_cx: WindowCx?)
			if not next_cx then
				return
			end
			if err then
				next_cx:toast("error", "设置失败", err)
				return
			end
			if text == nil then
				return
			end
			local target = string.gsub(string.gsub(text, "^%s+", ""), "%s+$", "")
			if target ~= "" and not string.match(target, "^[A-Za-z0-9._@:%[%]%-]+$") then
				next_cx:toast("error", "SSH target 格式不对", "例如 user@host.example")
				return
			end
			save_target(next_cx, target)
		end)
	end,
})

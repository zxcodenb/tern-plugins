--!strict
-- Window half: open or focus the Magpie block in the current window.

local KIND = "magpie.panel"

local function open_panel(cx: WindowCx)
	for _, pane in cx.session:panes() do
		if string.sub(pane.title, 1, 6) == "Magpie" then
			cx.layout:focus(pane.pane)
			return
		end
	end
	if cx:new_block(KIND, nil, "beside") == nil then
		cx:toast("error", "Magpie 插件未加载", "请先启用 magpie 插件")
	end
end

tern.command({
	id = "open",
	title = "Magpie: 打开面板",
	icon = "bot",
	run = open_panel,
})

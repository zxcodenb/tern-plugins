--!strict
tern.command({
	id = "open",
	title = "Gitea: 打开流水线总览",
	icon = "git-branch",
	run = function(cx: WindowCx)
		for _, pane in cx.session:panes() do
			if string.sub(pane.title, 1, 13) == "Gitea Actions" then
				cx.layout:focus(pane.pane)
				return
			end
		end
		if not cx:new_block("gitea.panel", nil, "beside") then
			cx:toast("error", "Gitea 插件未加载", "请在运行会话的主机上启用 gitea 插件")
		end
	end,
})

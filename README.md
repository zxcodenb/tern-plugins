# Tern Plugins

三个 Tern 原生 Luau 插件的源码集合。

| 插件 | 目录 | 功能 |
| --- | --- | --- |
| Clash | [`plugins/clash`](plugins/clash) | mihomo 路线、延迟与订阅控制面板 |
| Gitea Actions | [`plugins/gitea`](plugins/gitea) | 流水线、Job/Step、日志与失败通知 |
| Magpie | [`plugins/magpie`](plugins/magpie) | 已接入 Agent、模型与推理强度、额度、路由、供应商及原生更新 |

## 安装

在运行 Tern daemon 的设备上克隆仓库，从仓库根目录执行：

```sh
tern plugin link ./plugins/clash
tern plugin link ./plugins/gitea
tern plugin link ./plugins/magpie
tern plugin list
```

只需其中一个插件时，执行它对应的 `link` 命令即可。每个目录均包含独立的 `plugin.toml`、host/window 入口和 README，可单独使用。

连接地址、SSH 目标与依赖服务需按设备配置。各插件的凭据处理、安装要求、操作和检查方式见各自 README；不要把 Token 文件、Cookie 导出、运行日志或 Tern 插件数据目录提交进仓库。

## 开发

生成当前 Tern 版本的 SDK 类型定义：

```sh
tern plugin types ./plugins/clash
tern plugin types ./plugins/gitea
tern plugin types ./plugins/magpie
```

`tern.d.luau` 是本地生成文件，不纳入版本管理。修改已链接插件后可单独重载：

```sh
tern plugin reload clash
tern plugin reload gitea
tern plugin reload magpie
```

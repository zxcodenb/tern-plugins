# Magpie

Tern 插件：用原生 block 查看和操作 Magpie 的 **Agent、额度、路由、供应商**，可切换当前主机或通过 SSH 连接其他设备上的 Magpie。

- Agent：仅显示已接入的 Agent，以紧凑行常驻显示模型与接入开关；详情按需展开推理强度下拉和配置路径，模型选择器按“默认 / 断开 / 路由组 / 供应商”分组
- 额度：订阅、套餐和 key 余额，窗口剩余百分比、重置时间；可单独刷新一张卡
- 路由：实时 SVG 动画（Agent → provider，流动虚线、活跃节点脉冲、请求和回包的喜鹊沿线路飞行）、进行中请求、最近请求；以及路由组、成员和手动选择
- 供应商：沿用 Magpie 的紧凑行、密钥摘要与启停开关，点击行直接编辑；添加页按合作伙伴、原厂、中转、本机和远程设备分类搜索。表单使用单个 Base URL 配合协议选择，更多端点和高级设置默认折叠；模型按列表、仅所选、每系最新、仅免费、仅看用量切换，支持搜索勾选、全选/全不选、手工添加 ID、获取与测试；API 密钥按行新增、更换、改名、启停、移除。
- 实时路由读当前设备 gateway 的 `route-events` 和 usage；不轮询 `magpie groups` 来拼请求
- 顶部显示当前设备、Magpie 版本、网关地址和三类数量
- 设备切换：本机直接运行 `magpie`；服务器通过 SSH 在该设备上运行 `magpie` 和 `curl`；Agent 接入状态和供应商管理复用同设备 Magpie Web 原生接口，其余数据沿用 CLI 和 loopback gateway；不读取 Magpie 私有配置，不保存任何访问密钥。
- 30 秒自动刷新；`r` 手动刷新
- 更新：打开面板时检查 Magpie 新版，之后最多每 6 小时自动检查一次；也可点击“检查更新”。有新版时点击“更新至 …”，由当前设备的 `magpie update` 完成下载、校验、安装和非强制重启。原生更新器最多等待 10 分钟让在途请求结束，期间面板显示“等待服务重启”、在途请求数、已等待时间和距离自动重启的时间，实时数据继续刷新；不想等待时可在确认后“立即重启”服务，这会中断在途请求且不重复安装。服务切换后才显示连接阶段，自动建立新 Web 连接并刷新数据与模型列表，无需关闭重建。运行版本达到目标或更新版本且连接恢复后才提示完成。更新等待状态随面板重载保留；失败时只重试检查或连接，不强制中断请求，不修改更新渠道或镜像设置。

## 安装

本机设备需要 `magpie` CLI 和 `curl` 可用，并已开启 Magpie 的 Web 页面（`magpie daemon web` 能显示访问链接）。插件从同设备 Web 页面读取 Agent 和供应商状态，并调用原生供应商动作；访问密钥和新填 API Key 只留在内存，经 curl 标准输入传递，不写入配置、进程参数或日志。未开启时明确报错，不用模型名称猜测接入状态。插件默认查找：

- `$HOME/.local/bin/magpie`
- `/opt/homebrew/bin/magpie`
- `/usr/local/bin/magpie`
- `/Applications/magpie.app/Contents/MacOS/magpie`

```sh
tern plugin link .
tern plugin reload
tern plugin list
```

服务器设备还需要：

- 从本机免密 SSH 到服务器（`ssh -o BatchMode=yes user@host.example true` 成功）
- 服务器的 `magpie` 在 `$HOME/.local/bin`、`/usr/local/bin` 或 `/opt/homebrew/bin`，并且 `magpie status --json` 正常
- 已开启该设备 Magpie 的 Web 页面，且有 `curl`；状态请求通过 SSH 访问该设备的 loopback 地址，不向网络新增暴露端口

命令面板运行 `Magpie: 打开面板`，或在块列表里新建 `Magpie`。

## 键位

| 键 | 行为 |
| --- | --- |
| `1` `2` `3` `4` | Agent / 额度 / 路由 / 供应商 |
| `d` | 切换设备 |
| `↑` `↓` / `j` `k` | 移动 |
| `Enter` | 供应商：直接编辑；额度：刷新；路由：进入组；组内：手动路由 |
| `m` | Agent 页打开当前展开 Agent 的模型选择器 |
| `l` / `g` | 路由页：实时 / 路由组 |
| `r` | 全量刷新 |
| `a` | 供应商页新增供应商 |
| 表单内 `Tab` / `Shift+Tab` | 按可见输入框切换；`Enter` 保存，模型 ID 框中添加模型，搜索框中不保存；`Esc` 关闭，未保存时确认放弃 |
| `Esc` | 组详情返回；关闭设备/输入/确认层 |

Agent 的接入开关、模型、推理强度和“默认 / 断开”都调用 Magpie 自己的 CLI；模型选择器里的“默认”恢复 Agent 自带默认值，“断开 magpie”还原接入前配置。路由手动选择会改变该组的路由方式，确认后执行。额度刷新只读取供应商额度，不改变额度。

## 数据来源

| 面板 | CLI |
| --- | --- |
| 状态 | `magpie status --json`（服务器通过 SSH） |
| Agent | 同设备 Magpie Web 的 `GET /api/state`，只显示 `wired` 或导入接入 `added` 为真的 Agent；模型列表 `magpie models <agent>`；改模型 `magpie <agent> <model>`；推理强度 `magpie <agent> effort <level>`；默认 `magpie <agent> model default`；断开 `magpie <agent> default` |
| 更新 | `magpie update check` 检查；点击后执行 `magpie update`，不使用 `--force`；用 `magpie status --json` 核对实际运行版本 |
| 额度 | `magpie quota --json`；刷新 `magpie quota refresh <provider> [user] --json` |
| 实时路由 | 本机 `GET /v1/magpie/route-events/snapshot`；服务器经 SSH 在该机 `curl` 同一路径；usage 同理 |
| 路由组 | `magpie groups`；详情 `magpie group <ref>`；手动 `magpie group pick <ref> <member>` |
| 供应商 | 同设备 Magpie Web 的 `GET /api/providers`；新增、启停、模型获取、测试、密钥更新、删除调用其原生接口；现有供应商的其它编辑用 `magpie provider set` 精确更新变动字段 |

Agent 的模型选择器使用 `magpie models <agent>` 的可见模型；路由组的 `ref` 是 CLI 打印的 `auto/...` 或 `group/...` 标识。

## 范围

不包含订阅登录、账号切换、备份、Library、网关 key 管理。订阅账号只提供可安全更新的模型及路由字段，不把订阅登录当 API Key 编辑。新增时可在保存前获取模型、测试填写的地址和密钥；复制沿用 Magpie 原生 `copyOf`，不读取原密钥明文。复制草稿在未填写新密钥前不能获取模型，以免刷新源供应商的模型选择。

密钥默认隐藏，编辑留空保留原密钥；新增不覆盖同 ID 的供应商，移除先确认。模型“全选”仅影响当前筛选结果；“全不选”切为仅看用量。连接/模型测试会发送小请求，可能产生费用。名称、端点、模型、密钥与高级设置使用原生的字段级操作，后一步失败会提示可能已部分保存，不自动重试。已有供应商的全局同时请求数和 ID 只读；协议选择用于编辑对应 API 地址，不改写已有的原生协议偏好。其它未提供的高级字段完整保留。额度刷新不会强制刷新所有供应商。

实时路由需要当前设备的 Magpie gateway 运行（默认 `127.0.0.1:3425`）。服务器设备的网关地址填该服务器上的 loopback 地址；插件通过 SSH 在服务器上执行 `curl`，所以不需要把 gateway 暴露到网络，也不需要 gateway key。SVG 动画由 `styles.css` 提供；请求喜鹊沿线路飞向 provider，回包喜鹊反向飞回。如果主题或系统开了 reduced motion，流动、脉冲和喜鹊都会停下。

## 设备切换

顶部设备名或 `d` 打开设备面板：

- `本机`：直接调用当前主机上的 `magpie`
- `添加设备`：填名称、SSH 目标（如 `user@host.example`）、设备上的网关地址（通常 `http://127.0.0.1:3425`）
- 点击设备行切换；当前设备有 `当前` 标记
- 可编辑非当前设备；当前设备可改名称/地址后重新连接
- 设备配置存在插件 kv；不保存 gateway key、SSH 密码或供应商密钥

SSH 使用 `BatchMode=yes`、ControlMaster 复用连接；首次连接稍慢，之后命令很快。

# Magpie

Tern 插件：用原生 block 查看和操作 Magpie 的 **Agent、额度、路由**，可切换当前主机或通过 SSH 连接其他设备上的 Magpie。

- Agent：仅显示已接入的 Agent，以紧凑行常驻显示模型与接入开关；详情按需展开推理强度下拉和配置路径，模型选择器按“默认 / 断开 / 路由组 / 供应商”分组
- 额度：订阅、套餐和 key 余额，窗口剩余百分比、重置时间；可单独刷新一张卡
- 路由：实时 SVG 动画（Agent → provider，流动虚线、活跃节点脉冲、请求和回包的喜鹊沿线路飞行）、进行中请求、最近请求；以及路由组、成员和手动选择
- 实时路由读当前设备 gateway 的 `route-events` 和 usage；不轮询 `magpie groups` 来拼请求
- 顶部显示当前设备、Magpie 版本、网关地址和三类数量
- 设备切换：本机直接运行 `magpie`；服务器通过 SSH 在该设备上运行 `magpie` 和 `curl`；Agent 接入状态来自同设备的 Magpie Web 页面接口，其余数据沿用 CLI 和 loopback gateway；不读取 Magpie 私有配置，不保存任何访问密钥
- 30 秒自动刷新；`r` 手动刷新
- 更新：打开面板时检查 Magpie 新版，之后最多每 6 小时自动检查一次；也可点击“检查更新”。有新版时点击“更新至 …”，由当前设备的 `magpie update` 完成下载、校验、安装和非强制重启。下载期间显示忙碌状态；重启尚未完成时显示“等待重启”，实际运行版本切换后才提示完成，不修改更新渠道或镜像设置。

## 安装

本机设备需要 `magpie` CLI 和 `curl` 可用，并已开启 Magpie 的 Web 页面（`magpie daemon web` 能显示访问链接）。插件只读取页面的 Agent 接入状态；访问密钥只留在内存，经 curl 标准输入传递，不写入配置、进程参数或日志。未开启时明确报错，不用模型名称猜测接入状态。插件默认查找：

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
| `1` `2` `3` | Agent / 额度 / 路由 |
| `d` | 切换设备 |
| `↑` `↓` / `j` `k` | 移动 |
| `Enter` | 额度：刷新；路由：进入组；组内：手动路由 |
| `m` | Agent 页打开当前展开 Agent 的模型选择器 |
| `l` / `g` | 路由页：实时 / 路由组 |
| `r` | 全量刷新 |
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

Agent 的模型选择器使用 `magpie models <agent>` 的可见模型；路由组的 `ref` 是 CLI 打印的 `auto/...` 或 `group/...` 标识。

## 范围

本版只做三块，不包含：provider 增删、订阅登录、账号切换、备份、Library、网关 key 管理。额度刷新不会强制刷新所有供应商；需要全量时在 Magpie 里刷新。

实时路由需要当前设备的 Magpie gateway 运行（默认 `127.0.0.1:3425`）。服务器设备的网关地址填该服务器上的 loopback 地址；插件通过 SSH 在服务器上执行 `curl`，所以不需要把 gateway 暴露到网络，也不需要 gateway key。SVG 动画由 `styles.css` 提供；请求喜鹊沿线路飞向 provider，回包喜鹊反向飞回。如果主题或系统开了 reduced motion，流动、脉冲和喜鹊都会停下。

## 设备切换

顶部设备名或 `d` 打开设备面板：

- `本机`：直接调用当前主机上的 `magpie`
- `添加设备`：填名称、SSH 目标（如 `user@host.example`）、设备上的网关地址（通常 `http://127.0.0.1:3425`）
- 点击设备行切换；当前设备有 `当前` 标记
- 可编辑非当前设备；当前设备可改名称/地址后重新连接
- 设备配置存在插件 kv；不保存 gateway key、SSH 密码或供应商密钥

SSH 使用 `BatchMode=yes`、ControlMaster 复用连接；首次连接稍慢，之后命令很快。

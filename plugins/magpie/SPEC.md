# Magpie Tern 插件规格

## 1. 目标

在 Tern 中用原生 block 管理当前主机或其他设备上的 Magpie 四块日常信息：

1. **Agent**：仅展示 Magpie 原生状态中已接入的 Agent；名称、模型选择与接入开关常驻紧凑列表行，详情默认收起，一次展开一个，仅显示推理强度下拉和配置路径。模型选择器按“默认 / 断开 magpie / 路由组 / 供应商”分组，带搜索和侧栏筛选。
2. **额度**：每个订阅 / 套餐 / key 余额的窗口、剩余百分比、重置时间；能刷新单张卡。
3. **路由**：实时动画展示 Agent → provider 的进行中请求（流动虚线、活跃节点脉冲、请求/回包喜鹊沿线路飞行）、请求列表和最近请求；以及 Magpie 的路由组、成员、当前手动选择、被哪些 agent 使用。
4. **供应商**：对照 Magpie 原生紧凑列表，密钥摘要及开关常驻，点击直接编辑；分类搜索添加、单个 Base URL 与协议选择、折叠更多端点/高级设置、模型模式和勾选、原生密钥行管理、确认移除与未保存确认。

不做 Magpie 的全部能力：账号登录/切换、备份、Library、网关 key 管理不在本版。

## 2. 约束

- 插件 host 半运行在 Tern 所在主机；设备可以是本机（直接 CLI）或 SSH 服务器（在该机运行 CLI / curl）。
- Agent 接入状态和供应商列表复用同设备 Magpie Web 原生 API；页面访问链接由公开 CLI `magpie daemon web` 取得，其密钥和新填 API Key 只留内存并经 curl 标准输入传递。供应商管理调用原生 API 和 targeted CLI，不重建配置；实时路由只读 gateway 的 `route-events` / `usage`。不读私有配置，不保存访问密钥。
- 服务器设备通过 SSH `BatchMode=yes` + ControlMaster 执行命令；网关地址是设备上的地址，默认 loopback，不需要暴露端口。
- 所有命令异步执行；host handler 不等待 CLI。
- 只显示 Magpie 已经返回的数据；CLI 失败显示错误，不伪造空数据。
- 原生 Tern UI，中文操作文案；不写解释性长文。

## 3. 架构

```mermaid
flowchart LR
  B["Tern block<br/>magpie.panel（host）"] -->|"本机：process.run argv"| C["magpie CLI"]
  B -->|"服务器：ssh + argv"| S["SSH 设备"] --> C2["magpie CLI"]
  B -->|"本机：tern.fetch 127.0.0.1:3425"| G["gateway<br/>route-events / usage"]
  B -->|"服务器：ssh + curl"| G2["设备上的 gateway"]
  C --> L["本机 Magpie app / 配置"]
  C2 --> L2["服务器 Magpie"]
  G --> L
  G2 --> L2
  W["window 半<br/>Magpie: 打开面板"] --> B
  S["styles.css<br/>SVG 动画"] --> B
```

```text
plugin.toml
host.luau              -- block 状态、设备切换、轮询、输入/确认、动作
window.luau            -- 打开/聚焦面板
lib/magpie.luau        -- CLI 调用、JSON/文本解析、实时 HTTP
lib/live.luau          -- 实时路由 SVG 与拓扑签名
lib/view.luau          -- 纯视图
lib/providers.luau     -- 供应商原生管理、白名单归一化及字段验证
lib/provider_controller.luau -- 供应商动作、设备隔离、临时表单和 UTF-16 编辑
lib/provider_view.luau -- 供应商列表、详情和原生表单
lib/util.luau          -- 脱敏、列切分、时间/百分比
styles.css             -- SVG 流动虚线、脉冲与喜鹊飞行/振翅动画
```

Block kind `magpie.panel`；命令 `Magpie: 打开面板`。

## 4. CLI 映射

| 数据/动作 | 命令 | 解析 |
| --- | --- | --- |
| 网关状态 | `magpie status --json`（服务器经 SSH） | JSON |
| Agent 列表 | `magpie daemon web` 获取同设备 loopback 页面入口；`GET /api/state` | JSON 的 `agents[]`；仅 `wired` 或 `added` 为真才显示，模型及强度取 `fields[]` |
| Agent 模型列表 | `magpie models <agent>` | 分区、模型、上下文、推理档位 |
| 改 Agent 模型 | `magpie <agent> <model>` | 退出码 |
| 推理强度 | `magpie <agent> effort <level>` | 退出码 |
| 默认模型 | `magpie <agent> model default` | 退出码 |
| 断开 magpie | `magpie <agent> default` | 退出码 |
| 额度 | `magpie quota --json` | JSON 数组；窗口 `remaining/used/resetsAt` |
| 刷新额度 | `magpie quota refresh <provider> [user] --json` | 退出码，再读一次额度 |
| 路由组 | `magpie groups` | `name  ref  routing  members  ← uses` |
| 组详情 | `magpie group <ref>` | `routing/stays/models/used by/...` |
| 手动路由 | `magpie group pick <ref> <member>` | 退出码 |
| 实时进行中 | 本机 `GET /v1/magpie/route-events/snapshot`；服务器经 SSH `curl` | JSON；`routes[]` 的 agent/provider/model/phase/ms/ttft |
| 最近请求 | `GET /v1/magpie/usage/requests?period=today&limit=8` | JSON；`rows[]` 的 t/agent/req/status/ms |
| 供应商 | `GET /api/providers`，POST 原生新增、密钥、启停、获取模型、连接测试、删除接口；已有供应商非密钥字段通过 `provider set` 精确更新 | 白名单字段，不保留响应中的凭据 |

### 设备

设备列表存在插件 kv（`magpie.devices`、`magpie.device`），只含 `id/name/ssh/url`；不含密钥。

- `本机` 固定存在，`transport=local`
- 添加设备时 SSH 目标非空则 `transport=ssh`；为空只允许 loopback 网关
- 切换设备清空 Agent/额度/路由/实时状态，重新执行 `status/ls/groups/quota` 和 live/usage
- 服务器实时请求走 `ssh <target> curl -fsS --max-time … <url>`；管理命令走 `ssh <target> PATH=… magpie …`

### 二进制定位

按顺序检查 `$HOME/.local/bin/magpie`、Homebrew、`/usr/local`、Magpie.app；找不到时退回 PATH 里的 `magpie`。失败信息提示 CLI 不可用。

### 解析注意

- CLI 输出可能带 ANSI；统一剥离。
- Agent 名称可含空格（Claude Code），summary 内部用 `  ·  ` 分隔；不能简单按两空格切完整行。
- 路由组名称可含空格；`ref` 是 `auto/<model>` 或 `group/<id>`，直接作为 `magpie group` 参数。
- 额度 JSON 的 `remaining` 是 0–100；`display`/`text` 窗口没有百分比时显示原文。
- 时间 `resetsAt` 为 ISO；转成本地 `MM-DD HH:MM` 显示，无法解析时保留原文。

## 5. 状态

```lua
tab = "agents" | "quota" | "routes" | "providers"
route_mode = "live" | "groups"
agents = { { name, model, details, path, hidden, raw } }
quotas = { { provider, name, kind, user, balance, windows, error, last } }
groups = { { name, ref, how, members, uses, auto } }
live_routes = { { id, agent, provider, model, phase, ms, ttft, attempt, fallback } }
recent_usage = { { time, agent, req, status, ms } }
live_blob, live_sig, live_error, live_active, live_calls, live_retried
group_ref, group_detail, group_loading
prompt = { kind="agent-model", agent, text, cursor, ... }
confirm = { kind="pick", ref, member, ... }
problem, busy, refreshing
providers, presets, providers_loading, providers_error
provider_id, provider_result, provider_form, provider_key_form -- 临时，绝不持久化
provider_query, provider_adding, provider_preset_query, providers_show_off
```

轮询 30 秒；一次刷新并行跑 status/agents/groups/quota，全部结束后清 busy。手动动作期间暂停轮询。

## 6. 交互

- `1/2/3/4` 切页；`j/k`/方向键移动；`Enter` 激活；`r` 刷新。
- 路由页默认 `live`；`l` 实时，`g` 路由组。实时页每 1.5 秒读一次进行中请求，每 5 秒读一次最近请求。
- Agent 卡片头可点击，也可用 Tab/Enter（Tern 原生卡片折叠）；`m` 打开当前展开 Agent 的模型选择器。
- Agent：点击卡片头展开/收起；`m` 打开当前展开 Agent 的模型选择器。选择器里的行直接选择模型；默认、断开、路由组和供应商分组与 Magpie 一致；搜索框筛选模型 ID、名称或供应商。
- 列表行常驻原生模型按钮、详情入口与接入开关；详情内显示原生推理强度下拉和配置路径。模型、强度、断开操作完成后仅刷新 Agent 数据，不清空仍接入 Agent 的模型缓存，不刷新额度和路由。
- 额度：卡片显示每个窗口的 meter；`Enter` 或卡片“刷新”调用单卡刷新。
- 路由组：`Enter` 进入组详情；组内 `Enter` 对选中成员弹确认，确认后 `group pick`；`Esc` 返回。
- 实时路由：SVG 节点、虚线和喜鹊由 CSS 动画驱动；喜鹊沿每条线路的贝塞尔点飞行，回包喜鹊反向；拓扑不变时只更新列表，不重建 blob，因此流动不会重启。
- 所有输入/确认层有 `Esc` 取消；错误保留旧数据并显示问题卡。
- 供应商：`a` 打开分类添加，点击行或 Enter 直接编辑；没有额外的详情层。原生启停开关常驻，停用项单独折叠；搜索按名称/ID/主机筛选。表单按可见可写输入框处理 Tab/Shift+Tab、UTF-16 编辑；搜索框 Enter 不保存，手填模型框 Enter 添加 ID。未保存关闭先确认。
- Base URL 配合协议选择；更多端点/高级设置默认折叠。模型支持供应商列表、仅所选、每系最新、仅免费、仅看用量；全选仅选择筛选结果，全不选切为仅看用量；自动模式不会在无关编辑中转成固定勾选。保存前可原生获取与测试草稿，复制草稿不刷新源供应商模型选择。
- API Key 用原生 secret 控件隐藏，留空保留旧 key；密钥池按原生指纹新增/改名/替换/启停/移除，不按掩码猜测。复制用原生 copyOf，不读取旧 key。已有供应商只更新 dirty 字段，保留高级配置和 key 池；不以整表 save 覆盖遗漏字段。多步部分失败明确报错，不自动重试。
- 供应商操作时禁止切换设备和重复写入；回调校验发起设备/epoch。更改后重新读取供应商并使 Agent 模型缓存失效，重新读取 Agent 与路由组。原始密钥、新草稿和完整供应商 URL 均不进入 Block save/kv。

## 7. 验收

- `tern plugin reload` 通过，`tern plugin list` 显示 ready。
- 打开 block 后 Agent 页仅显示该设备 Magpie 状态中 `wired` 或 `added` 为真的 Agent，不预设 Agent 名称或数量。
- 额度页出现 `magpie quota --json` 的每个 provider/账号；窗口百分比和重置时间可读。
- 路由页默认出现实时 SVG；有请求时出现 Agent → provider 节点、流动虚线、沿线路飞行的喜鹊、IN FLIGHT 行；无请求时显示“等待路由请求…”。
- 实时页每 1.5 秒更新 active 数；最近请求表出现 usage 行。
- `l`/`g` 能在实时与路由组之间切换；路由组详情仍能看到成员、routing、stays、used by。
- 改 Agent 模型为当前模型（或测试后改回）成功；手动路由确认层能打开，取消不改变状态。
- 失败时显示 CLI 错误，不出现 secret 或完整供应商 URL。

## 8. 后续

- 账号管理、额度历史曲线、路由规则编辑。
- 如果 Magpie 提供稳定的本机管理 API，可在 `lib/magpie.luau` 内替换 CLI，不改变 block 状态和视图。

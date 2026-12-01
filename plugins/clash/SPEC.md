# Tern Clash 插件方案

目标：在 Tern 原生面板中查看和操作本机或配置的 SSH 主机上的 mihomo：查看节点延迟、切换策略组路线、管理 clashctl 订阅。

实现使用 Tern 官方 SDK；部署地址、账号与安装目录由使用者配置。

## 1. 官方 SDK 结论

来源：

- 文档：<https://docs.stencil.so/tern/>
- SDK 仓库：<https://github.com/stencil-hq/tern-sdk>

与本插件直接相关的约束：

| 事实 | 影响 |
| --- | --- |
| 插件分 host / window 两半，各自独立 Luau VM；host 在 session daemon，window 在每个窗口 | 所有数据和动作放 host；window 只放“打开面板 / 添加订阅 / 设置连接”三个命令（可选） |
| host 可定义 block，block 是普通 pane，所有窗口、iOS、Web 都能显示；跨窗口、跨 daemon 重启存活 | 用 block，不用 window canvas；`init` 用 `saved` 恢复 UI 选择 |
| 每个 host handler 预算 2 秒；网络/进程必须异步，回调也在同一 worker | 不在 `init`/`view` 里同步等待 SSH；用 `tern.process.run` 回调 + `cx:render()` |
| `tern.process.run(argv, opts, cb)` 不经过 shell，支持超时、stdout/stderr、16 MiB 上限 | 本地用 `/bin/bash -c`，Mac 用固定 argv 调 `ssh`，脚本显式加引号 |
| `tern.fetch` 可能继承进程代理变量 | 在服务所在机器执行本地 curl，或经 SSH 在目标机器执行，不将管理 API 暴露到外网 |
| `tern.ui` 提供 table/list/card/badge/button/stats/kv；table 支持 selectable、selected、button cell、row menu | 面板用原生 table + key 驱动，不画自定义 Web UI |
| block 的 `view` 每次返回整棵树；按 key/id diff；`main`/`dock`/`layer` 三区域 | 主区放表格，dock 放按键提示和状态，layer 放确认框 |
| `tern.plugin.data` 与 `tern.kv` 为每个插件持久化；host 和 window 共享 | 只存 SSH target、上次选中的组等非敏感配置；**不存 secret 和订阅 URL** |
| `tern plugin link` 热重载；`tern plugin types` 生成 `tern.d.luau` | 开发期 link 本目录，保存即 reload；`tern.d.luau` 加入 `.gitignore`，用 `tern plugin types .` 生成 |

关键文档：`concepts/architecture`、`guides/blocks`、`guides/views`、`reference/api-shared`、`reference/api-host`、`reference/ui`、`elements/data`（table/icon）、`reference/manifest`。

## 2. 部署要求

- 目标机器安装 mihomo、clashctl、curl、yq 和 systemctl。
- `CLASHCTL_DIR` 配置安装目录，默认 `/opt/clashctl`；运行用户须有必要的配置读取与服务管理权限。
- 安装目录提供 `resources/runtime.yaml`、`resources/profiles.yaml`、`bin/yq` 和 `scripts/cmd/clashctl.sh`。
- API 通过目标机器的 loopback 地址访问，不需要公开服务端口。
- 远程执行时，使用 `CLASH_SSH_TARGET` 或“设置连接”指定 SSH 目标；本地模式不需要 SSH。

## 3. 范围

### v1 做

- 状态：内核版本、模式、TUN、mixed-port、连接数、累计流量、实时上下行速率
- 代理/TUN：开启/关闭代理（`clashctl on/off`）；开启/关闭 TUN（`clashtun on/off`）；操作后校验真实状态
- 模式：规则 / 全局 / 直连切换，`PATCH /configs` 后校验 `.mode`
- 路线：列出 Selector 组、当前选项、选项数；进入组后列出成员、类型、缓存延迟；切换节点
- 延迟：对当前组执行一次组测速，更新成员延迟；超时/失败有明确标记
- 订阅：列出 id、脱敏后的订阅主机、当前使用项；添加、切换、更新、删除订阅
- 刷新、错误态、加载态、空态
- 可选：Mac 安装时设置 SSH 连接目标（命令面板输入，写入 `tern.kv`）

### v1 不做

- 规则编辑、连接断开、日志流、流量图历史
- 多台 Clash 主机切换（结构上预留 target 配置）
- 直连 HTTP API（v2 可作为同一 `clash` 模块下的加速通道）
- 手工编辑 mihomo/clashctl 配置文件；所有变更只走其 API 或 `clashsub`

“路线”在本方案中指策略组/节点选择；“订阅”指 clashctl 的 profile 切换与更新。

## 4. 架构

```mermaid
flowchart LR
  U[用户] --> B["Tern block<br/>clash.panel（host half）"]
  B -->|"本地 /bin/bash -c"| D["服务主机<br/>Tern daemon"]
  B -.->|"可选：Mac 安装时 SSH"| D
  D --> A["mihomo API<br/>127.0.0.1:9090"]
  D --> P["clashctl<br/>profiles.yaml / clashsub"]
  W["window half（可选）<br/>open / add / setup"] -.-> B
```

### 文件结构

```text
plugin.toml
host.luau              -- block 定义、状态机、key/event、轮询
window.luau            -- 可选：打开面板、添加订阅、设置 SSH target
lib/clash.luau         -- 本地/SSH 双模式执行、API、profiles、clashsub
lib/view.luau          -- 纯视图构造
lib/util.luau          -- 脱敏、URL 编码、时间/速率格式化
tern.d.luau            -- tern plugin types 生成
README.md
```

### plugin.toml

```toml
schema = 1
id = "clash"
name = "Clash"
version = "0.1.0"
description = "mihomo 控制面板：路线、延迟、订阅。"
icon = "globe"
host = "host.luau"
window = "window.luau"

[[blocks]]
id = "panel"
title = "Clash"
```

block kind 为 `clash.panel`；window 半可选，命令 action 为 `plugin.clash.open`、`plugin.clash.add`、`plugin.clash.setup`。仅安装 host 半时，通过块列表打开面板。

### 执行模式与连接目标

- host 半通过 `CLASHCTL_DIR/resources/runtime.yaml` 是否存在判断本地模式；本地模式直接执行固定脚本并返回 target `local`。
- 非本地模式使用用户设置、上次成功目标和 `CLASH_SSH_TARGET` 提供的目标。未配置任何目标时明确提示，不自动连接内置服务器。
- 目录参数在生成脚本时进行 shell 引号转义；含空格或单引号的路径仍作为单一路径处理。
- 两种模式共用相同 API 与订阅操作。凭据在执行目标上读取，不写入插件状态。
- 成功后保存 `last_target`，`ssh_target` 只由用户设置命令写入。

所有 SSH 调用（仅 Mac 安装时）：

```text
ssh -o BatchMode=yes
    -o ConnectTimeout=5
    -o ServerAliveInterval=5
    -o ServerAliveCountMax=2
    -o LogLevel=ERROR
    <target> bash -c <shell-quoted remote script>
```

`BatchMode=yes` 禁止密码/主机密钥交互；失败时显示“SSH 需要免密登录/主机密钥未信任”，不自动放宽 `StrictHostKeyChecking`。

## 5. 远端接口映射

| 面板数据/动作 | 远端命令 | 说明 |
| --- | --- | --- |
| 代理/TUN 状态 | `systemctl is-active mihomo` + `yq .tun.enable runtime.yaml` | 代理关闭时 API 不可用，仍能显示 TUN 配置 |
| 切换模式 | `PATCH /configs`，body `{"mode":"rule|global|direct"}` | 随后 `GET /configs` 校验 `.mode` |
| 开启/关闭代理 | `source clashctl.sh; clashctl on/off` | `on` 启动 mihomo 并设置当前 shell 代理变量 |
| 开启/关闭 TUN | `source clashctl.sh; clashtun on/off; clashctl on` | `clashtun on` 只 stop 内核，追加 `clashctl on` 启动；随后校验 active/tun |
| 版本 | `curl /version` | `{meta, version}` |
| 模式/TUN/端口 | `curl /configs` | `mode`、`tun.enable`、`mixed-port` |
| 连接与流量 | `curl /connections` | `downloadTotal`、`uploadTotal`、`connections` 数量 |
| 策略组/节点 | `curl /proxies` | 过滤 `type == Selector`，读 `now`/`all`/`history` |
| 切换节点 | `PUT /proxies/<group>`，body `{"name":"<node>"}` | group 和 node 都做 URL 编码 |
| 组测速 | `GET /group/<group>/delay?url=<delayUrl>&timeout=<ms>` | 返回 `{node: ms}`；整体 curl 超时大于测速超时 |
| 订阅列表 | `yq -o=json -I=0 '.' profiles.yaml` | 取 `use`、`profiles[].id/path/url`；解析后立刻脱敏 |
| 切换订阅 | `source clashctl.sh; clashsub use <id>` | id 必须为数字；会重启 mihomo |
| 更新订阅 | `source clashctl.sh; clashsub update <id>` | 可能下载较久；timeout 150 s；活动订阅会重启 |
| 添加订阅 | `source clashctl.sh; clashsub add <url>` | URL 经 shell 单引号转义；成功输出含 URL，丢弃 |
| 删除订阅 | `source clashctl.sh; clashsub del <id>` | 当前订阅会被 clashctl 拒绝；UI 也禁用删除按钮 |

每个 API 调用使用一个远端脚本：

```bash
SECRET=$("$CLASHCTL_DIR/bin/yq" -r '.secret // ""' "$CLASHCTL_DIR/resources/runtime.yaml")
curl -sS --max-time <n> \
  -H "Authorization: Bearer $SECRET" \
  -H 'Content-Type: application/json' \
  -X <METHOD> --data-raw '<json>' \
  '<http://127.0.0.1:9090/...>' \
  -w '\n%{http_code}'
```

- 解析最后一个换行后的 HTTP status；body 可能含换行，不能用行数假设
- 401/403 → 认证失败；connection refused → mihomo 未运行；`--max-time` → 超时
- URL 统一从 `http://127.0.0.1:9090` 构造，不把 9090 暴露到本机
- `delayUrl` 默认 `https://www.gstatic.com/generate_204`，`timeout` 默认 5000 ms；可在 `tern.kv` 覆盖

### 输入安全

- 策略组/节点名：UTF-8 百分号编码后放入 URL path；JSON body 用 `tern.json.encode`
- 订阅 id：只接受 `^%d+$`
- SSH target：作为独立 argv 传给 `ssh`，并校验 `^[A-Za-z0-9._@:%[%]-]+$`；不拼进远端 shell
- 远端脚本：固定模板 + 上述编码后的值，整体经 POSIX shell 单引号转义
- 不实现任意“执行命令”入口

## 6. UI

block 使用 `font = "sans"`，默认 screen 模式；主区表格/卡片，dock 状态/按键，layer 确认。

```text
Clash · 节点选择 → 新加坡SG-HY2          ← 标签标题，切页/滚动后仍可见
● mihomo <version>   代理 开   模式 规则   TUN 开   ↑ 12 KB/s  ↓ 1.4 MB/s
[路线]  [订阅]  [状态]
当前线路  节点选择 Selector → 自动选择 → 新加坡SG-HY2  Hysteria2  68 ms

组            当前线路                      延迟     选项
节点选择      自动选择 → 新加坡SG-HY2        68 ms    44
ChatGPT       节点选择 → 新加坡SG-HY2        68 ms     8
Netflix       节点选择 → 新加坡SG-HY2        68 ms    42
GLOBAL        DIRECT                         —       71
...

↑↓ 移动  ⏎ 进入  t 测速  r 刷新  1/2/3 切换页
```

节点页（两列卡片，选中卡片带 accent 环，当前卡片带绿色“当前”）：

```text
← 节点选择  44 个成员  [t 测速]

┌ 自动选择  当前 ─────────────┐  ┌ 日本JP-HY2 ───────────────┐
│ URLTest  UDP  → 新加坡SG-HY2 │  │ Hysteria2  UDP             │
│ 延迟 68 ms          使用中  │  │ 延迟 63 ms          使用    │
└─────────────────────────────┘  └────────────────────────────┘
┌ 日本JP-A ───────────────────┐  ┌ 日本-优化 ─────────────────┐
│ AnyTLS  UDP                 │  │ Vmess  UDP                 │
│ 延迟 140 ms          使用    │  │ 延迟 77 ms          使用    │
└─────────────────────────────┘  └────────────────────────────┘
...
```

节点卡片用 `card` + `row(wrap)` 两列排布；键盘移动时用 frame `reveal` 把选中卡片滚入视野。

订阅页：

```text
ID   订阅主机                    状态     操作
7    sub-a.example                使用中   [更新]
6    sub-a.example                         [切换] [更新]
4    sub-b.example                         [切换] [更新]
```

状态页：

```text
内核      mihomo <version>
代理      开
模式      规则
TUN       开
端口      7890
流量      ↑ 474 KB  ↓ 379 KB（本次运行）
连接      12
订阅      5 个，当前 #7
SSH       本机

[规则] [全局] [直连]
[关闭代理] [关闭 TUN] [刷新] [测速]
```

header 的“代理”“TUN”徽标和状态页按钮都可直接切换；代理关闭时 header 显示“代理 关 / TUN 待机”，TUN 按钮禁用并提示先开启代理。切代理/TUN 后会重新读取真实 `systemctl is-active` 与 `runtime.yaml .tun.enable` 再更新界面。

当前线路的解析规则：从活动组的 `now` 开始跟随嵌套组，最多 8 层，显示最终出口节点；组表的“当前线路”列显示 `直接选择 → 最终出口`，标题和顶部线路行显示组、Selector 类型、最终出口、类型与延迟。当前节点卡片额外显示绿色“当前”、`使用中` 按钮，类型标签附带 `UDP` 与嵌套组出口。选中卡片带 accent 环并自动滚入视野。

### 交互

| 键/操作 | 行为 |
| --- | --- |
| `1` / `2` / `3` | 路线 / 订阅 / 状态 |
| `↑` `↓` 或 `j` `k` | 移动选中行 |
| `Enter` | 组 → 进入节点页；节点 → 切换；订阅 → 确认切换 |
| `Esc` | 节点页返回组列表；关闭确认框 |
| `t` | 对当前组测速 |
| `m` | 循环模式：规则 → 全局 → 直连 |
| `p` | 开启/关闭代理 |
| `n` | 开启/关闭 TUN（代理关闭时拒绝） |
| `u` | 更新选中订阅（确认） |
| `a` | 添加订阅（订阅页；块内 native input，不依赖窗口） |
| `d` | 删除选中订阅（订阅页；当前订阅不可删） |
| `r` | 全量刷新 |
| 卡片/表格按钮 | 与 Enter 相同的动作；订阅行提供“切换/更新/删除”，订阅页顶部提供“添加订阅…”，状态页提供模式/代理/TUN 开关 |

- 切换节点不需要确认（可逆，操作即时反馈）；切换/更新订阅需要 layer 确认，因为会重启内核
- 所有异步动作置 `busy`，按钮显示 busy/disabled，避免重复提交
- 失败不清空旧数据；在 dock 显示错误首行，保留上次成功列表
- 空态明确写“没有可用的策略组/订阅”，不写解释性长文

## 7. 状态与刷新

```lua
type State = {
  cx: BlockCx,
  target: string?,
  version: string?,
  config: { mode: string?, tun: boolean?, mixed_port: number? }?,
  groups: { Group },
  proxies: { [string]: Proxy }?,
  subs: { Sub }?,
  sub_use: number?,
  traffic: { up: number?, down: number?, up_total: number?, down_total: number?, at: number? }?,
  delays: { [string]: number? },
  tab: "routes" | "subs" | "status",
  route_mode: "groups" | "nodes",
  group: string?,
  selected: string?,
  busy: string?,
  problem: { kind: string, text: string, detail: string? }?,
  fetched_at: number?,
  timer: TimerHandle?,
  generation: number,
}
```

刷新矩阵：

| 时机 | 拉取 |
| --- | --- |
| `init` / 设置变更 | target 探测；version、configs、proxies、profiles、connections |
| 每 5 s | 代理/TUN 状态；代理开启时再拉 configs、connections；计算速率 |
| `r` | 上述全部 |
| 进入节点页 | 使用缓存的 proxies；超过 30 s 则重新拉 proxies |
| 切换节点后 | 乐观更新 `now`，随后拉 proxies 校正 |
| 切换/更新订阅后 | 每 500 ms 重试 version，最多 10 s；成功后拉 version/configs/proxies/profiles |
| 添加/删除订阅后 | 窗口半写入 `subs_revision`；host 轮询发现后全量刷新 |
| 测速 | 只更新 `delays`，不重拉 proxies |

- 同一类请求用 `busy` 去重；旧回调通过 `state.generation` 和 `alive(state)` 丢弃
- `/connections` 的 total 是 mihomo 启动以来的累计值；mihomo 重启后会归零。差值小于 0 时重置速率显示为 `—`
- 现场订阅用两个伪节点展示用量/到期（名称以 `剩余流量：`、`套餐到期：` 开头）。它们在节点表中显示为只读信息行，不提供切换；状态页可把它们作为订阅用量展示。该识别只匹配这两个前缀，不影响真实节点
- 延迟色：≤150 ms `success`，≤400 ms `warning`，>400 ms 或超时 `error/muted`；`history.delay == 0` 视为未测
- `t` 测速的目标：路线页当前选中组；节点页当前组；没有选中时用 `节点选择`（不存在则第一个组）
- `alive` 用 `running[cx.pane] == state` + `tern.pane.list()`，沿用 review-queue 示例的模式
- 定时器只保留一个；`retire` 时取消；block 没有 close hook，回调里必须检查 pane 是否还在
- `view` 只读 state；不在 view 里发请求
- `save` 只写 `tab`、`route_mode`、`group`、`selected`；不写订阅列表、代理列表、secret 或任何 URL

## 8. 错误与降级

| 情况 | 显示 |
| --- | --- |
| 找不到 `ssh` | “找不到 ssh 命令” + 检查 PATH |
| 本地模式无法访问配置目录 | 检查 `CLASHCTL_DIR` 和运行用户的文件权限 |
| SSH 认证/主机密钥失败（可选 Mac 安装） | “SSH 连接失败” + stderr 首行；提示运行 `Clash: 设置连接…` |
| LAN/Tailscale 都不可达 | 保留旧数据；dock 显示最后刷新时间 + 错误 |
| API 401/403 | “Clash API 认证失败”；提示检查 `runtime.yaml` 的 secret |
| connection refused | “mihomo 未运行”；提示 `clashctl status` |
| 组测速超时 | 行显示“超时”；不把整个面板置错 |
| 订阅操作失败 | 确认框关闭；toast + dock 显示脱敏后的 stderr 首行 |
| 输出含 URL/token | 统一走 `sanitize`：移除 `https?://\S+`，只保留主机名 |
| 请求超时 | 忽略该回调；显示超时，不重复堆积 |

## 9. 安全

- secret 不进入插件 `kv`、`save`、日志、视图；由本机或 SSH 目标上的运行用户读取，避免与不可信用户共享执行环境。
- 订阅 URL 解析后只保留 `id` 和 `host`；**不保留 path/query/token**
- `clashsub use/update` 的 stdout 可能包含完整订阅 URL，展示前必须 `sanitize`；成功时只显示“已切换/已更新”
- 所有变更动作二次确认：订阅切换/更新；节点切换即时但可逆
- 不持久化 API secret；v2 若加直连，secret 也只放内存，并提供“仅 SSH”开关
- 建议将管理 API 绑定 loopback，使用足够强的 secret；需要远程访问时通过 SSH 或受信任的隧道，不公开管理端口。

## 10. 实施步骤

1. 建 `plugin.toml` + 空 host/window，`tern plugin link .`、`tern plugin list` 确认 Ready
2. `lib/clash.luau`：本地/SSH 双模式、target 探测、`api()`、`profiles()`、`clashsub()`；先用只读命令在 Tern 里跑通
3. `host.luau`：状态机、init 拉取、5 s 轮询、错误态；先渲染状态页
4. `lib/view.luau`：路线组表、节点表、订阅表、状态页、dock、确认 layer
5. key/event：移动、进入/返回、测速、切换节点、切换/更新订阅
6. `window.luau`：`Clash: 打开面板`、`Clash: 设置连接…`
7. 打磨空态/错误态/脱敏；按验收清单逐项验证

## 11. 验收

- `tern plugin link .` 后 `tern plugin list` 显示 `clash ... ready`
- `tern plugin reload` 退出 0；修改文件保存后自动重载无报错
- 命令面板能打开面板；已有面板时聚焦而不是重复打开
- 版本/模式/TUN/端口与远端 `curl /configs`、`/version` 一致
- 策略组与 `jq` 读取 `/proxies` 的结果一致；当前项一致
- 选中节点后 `/proxies/<group>.now` 改变；刷新后仍保持；能切回原节点
- `t` 测速返回成员延迟；超时节点显示“超时”，面板不崩
- 订阅列表 id、当前项与 `profiles.yaml` 一致；切换后 `use` 改变；更新活动订阅成功
- 本地模式下可通过块列表打开面板，状态显示 `SSH 本机`，不产生 SSH 进程
- 添加订阅（可用 `file://` 临时验证）后列表出现新 id、5 s 内刷新；删除非当前订阅后列表移除；当前订阅删除被拒绝
- `p` 关闭代理后 header 显示“代理 关 / TUN 待机”，`systemctl is-active mihomo` 为 inactive；再按 `p` 恢复
- `n` 关闭/开启 TUN 后 `runtime.yaml` 的 `tun.enable` 与 header 一致，mihomo 仍 active
- 模式按钮/`m` 切换后 `curl /configs` 的 `.mode` 与 header 一致：rule → global → direct → rule
- 错误 target/断网时显示错误与重试入口，不清空旧数据
- 面板、日志、`kv.json`、`save` 中不出现 secret 和完整订阅 URL；添加订阅的 URL 只在窗口命令与远端命令期间存在
- 两个窗口同时打开同一 block 时内容一致；daemon 重启后 block 恢复
- 轮询 30 秒无请求重叠、无 handler 超时 toast

## 12. 后续

- v2：订阅更新全部/自动更新
- v2：直连 9090 加速（secret 仅内存；失败回落 SSH），仍保持同一 `clash.luau` 接口
- 可选：连接列表/断开、规则查看、流量 sparkline、多主机配置
- 可选：`tern.secrets` 保存 SSH 口令（仅在用户不使用密钥时；默认不引入）

# Clash

Tern 插件：在原生 block 面板里查看和操作本机或 SSH 主机上的 mihomo。

- 路线：策略组、当前节点、节点延迟、组测速、切换节点；节点以卡片网格展示
- 订阅：列出 clashctl profile、添加、切换、更新、删除
- 状态：版本、模式、TUN、端口、连接数、流量
- 代理/TUN：开启或关闭 mihomo 代理、开启或关闭 TUN 模式
- 模式：规则 / 全局 / 直连切换
- 当前线路：标题、顶部线路条和组表会展开嵌套组，显示最终出口节点、类型和延迟
- host 半在安装 mihomo 的主机本地执行，也可通过配置的 SSH 目标远程执行
- 订阅 URL 只显示主机名，不显示 token

## 安装与配置

在运行 Tern daemon 的设备上，从本插件目录执行：

```sh
tern plugin link .
tern plugin reload clash
tern plugin list
```

在块列表中打开 **Clash**。window 半可用时也可运行 **Clash: 打开面板**、**Clash: 添加订阅…**、**Clash: 设置连接…**。

| 配置 | 默认值 | 用途 |
| --- | --- | --- |
| daemon 环境变量 `CLASHCTL_DIR` | `/opt/clashctl` | 本机或 SSH 目标机器上 clashctl 的安装目录，须含 `bin/yq`、`resources/runtime.yaml`、`resources/profiles.yaml`、`scripts/cmd/clashctl.sh` |
| daemon 环境变量 `CLASH_SSH_TARGET` | 未设置 | 可选 SSH 目标，例如 `user@host.example`；不内置任何服务器地址 |
| “Clash: 设置连接…” | 未设置 | 保存明确的 SSH 目标，优先于环境变量 |

本机能访问配置目录中的 `runtime.yaml` 时直接执行本机命令；否则使用 SSH。daemon 或远端用户必须有读取配置和执行服务管理命令的权限，不要求使用固定用户名。SSH 需预先配置密钥登录并信任目标主机密钥。

设置连接写入插件 `tern.kv`，host 半会重新连接。更改 daemon 环境变量需要让 daemon 重新获得环境；凭据和订阅 URL 不写进插件配置。

## 开发

```sh
tern plugin link .
tern plugin types .
tern plugin list
```

## 键位

| 键 | 行为 |
| --- | --- |
| `1` `2` `3` | 路线 / 订阅 / 状态 |
| `↑` `↓` / `j` `k` | 移动 |
| `Enter` | 进入组 / 选择节点 / 切换订阅 |
| `Esc` | 返回组列表 / 关闭确认框 |
| `t` | 当前组测速 |
| `m` | 切换模式：规则 → 全局 → 直连 → 规则 |
| `p` | 开启/关闭代理（clashctl on/off） |
| `n` | 开启/关闭 TUN（需先开启代理） |
| `u` | 更新选中订阅 |
| `a` | 添加订阅（订阅页，块内输入框） |
| `d` | 删除选中订阅（订阅页；当前订阅不可删） |
| `r` | 全量刷新 |

添加订阅在块内弹出地址输入框，支持 `http(s)://` 与 `file://`，不依赖窗口命令。切换/更新订阅会重启 mihomo，面板会先要求确认。模式切换立即生效；代理/TUN 开关会重启或停止 mihomo，请确认当前网络可短暂中断。删除和添加订阅也需确认/输入地址；当前订阅不能删除。节点切换即时生效，可逆。节点卡片可用 `j/k` 或方向键移动，选中卡片会自动滚入视野。

## 依赖

- 执行目标：已安装 mihomo 和 clashctl，以及 `yq`、`curl`、`systemctl`
- SSH 模式：本机安装 `ssh`，已配置到目标主机的密钥登录
- mihomo API 使用目标主机上的 `127.0.0.1:9090`，无需向外网暴露该端口

方案与验收清单见 [SPEC.md](SPEC.md)。

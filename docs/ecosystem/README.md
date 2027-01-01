# Hysteria2 生态联动说明（ecosystem）

> 面向：PCC/运维接手者。说明 hysteria2-core 在整体生态里的位置、与 PCC 的关系、以及与其它组件的共用能力边界。
> 事实以代码与 `hy2-panel-b.sh capabilities --json` 为准；示例一律使用占位符（`example.com` / `198.51.100.10`）。

## 1. 子项目 / 目录

| 路径 | 角色 | 说明 |
|---|---|---|
| `hy2-panel-b.sh` | 现行面板（真源） | 交互菜单 + `__HY2_JSON__` 机器入口；服务端/客户端都在这一份脚本里。 |
| `hy2-panel.sh` | 已移除 | legacy 单节点面板，不再提供 |
| `hy2-panel-b.sh` | 机器适配层（PCC 唯一入口） | 不实现业务配置生成；把写命令转交面板既有函数，统一输出单行 JSON 信封 + 退出码。 |
| `install-preset.sh` / `presets/` | 无交互预设安装 | 按 profile 一键落地（minimal/recommended/loopback/full）；不读 stdin。 |
| `fast-hy2.sh` | 快速装内核 | 仅装内核，不装面板。 |
| `log.sh` / `unlog.sh` | 日志 drop-in | 给服务端 unit 加/撤 systemd 日志配置（幂等）。 |
| `tools/` | 离线检查脚本 | 如 `check_preset_install.sh` 等门禁/检查工具。 |
| `tests/` | 离线自检 | 面板状态、capabilities 真值、生命周期非交互等。 |
| `docs/` | 文档 | `PROJECT.md`（定位/安装/发版）、`PCC-INTEGRATION.md`（hy2-cli 契约）、`FEATURES.zh.md`（功能清单）、`MAINTAINER.md`（维护）等。 |
| `VERSION` | 版本号 | 与面板 banner / `hy2-cli version.project_version` 对齐。 |

运行时落地（生产机约定，不在仓库内）：`/etc/hysteria/<name>.yaml`、`hysteria-server@<name>.service`、`/root/catmi/hy2/`（面板/hy2-cli/导出产物）、`/usr/local/bin/catmihy2`。

## 2. 与 PCC 的关系

- **PCC 只调 hy2-cli**：`bash hy2-panel-b.sh <cmd> --json`，stdout 单行 JSON（`{ok,code,message,data,meta:{schema:1,project:"hysteria2"}}`）。
- **能力真值**：PCC 以 `capabilities.data.commands[*].supported/reason` 决定按钮可用性；不猜安装态。未安装/缺面板机器入口/缺 systemctl/缺防火墙工具时必须返回 `false + reason`。
- **写操作边界**：`server node create` 只写配置不启停；启停用 `server node start/stop/restart`；防火墙改动仅通过 `server firewall allow/deny`（显式命令）。PCC 侧按退出码分支（0/1/2/3/4/5/6/7/8）。
- **导出/凭据**：`server node export` 产物含凭据（分享链接），PCC MCP 层按契约拒绝下发给 Agent；需要链接走受控 Web/面板通道。生态文档与示例不得出现真实凭据/域名/IP。
- **vendor 分发**：PCC 仓库通过 `scripts/sync_vendor_cli.sh` 复制发布产物（hy2-panel-b.sh + hy2-panel-b.sh）并记录 sha256；目标机用 `pcc-dist.py dist` 原子落地。HY2 内核安装器不下发 hy2-panel-b.sh，故 PCC 自带 vendor。

## 3. 共用功能与边界

### 3.1 防火墙/端口开关（catSafety 联动）

- Hy2 的本机端口开关入口是 `hy2-panel-b.sh server firewall allow|deny`（唯一会改本机防火墙的命令）：支持 ufw / nftables / iptables；改前落快照，改后复查；`deny` 只删带 `pcc-auto-<port>` 标记的规则。
- **catSafety 检测**：执行端口开关时若检测到 `catSafety` 命令，则优先委托 `catSafety port open/close hysteria2 ...`（owner=`hysteria2`，按 proto/family 传参）；catSafety 负责 SSH 保护、账本、回滚等安全语义。
- **无 catSafety 时**：沿用 Hy2 原有防火墙逻辑（ufw/nft/iptables），并在结果 notes 中给出非阻断提示（不阻断端口操作）。
- **边界**：不写死 SSH 端口；不改云安全组/NAT（云侧需人工放行）；不扩大 Hy2 主工作流；不自动启停节点服务。

### 3.2 证书

- `server node create` 支持 `--cert/--key` 与 `--cert-mode auto|copy|link`；auto 对续期目录优先 link（续期自动跟随）并补服务用户读取权限，无法安全 link 时明确报错，不静默降级。
- 证书清单/可读性由 `server certs` 只读暴露；不在生态文档或日志中记录真实证书内容。

### 3.3 节点/协议边界

- Hysteria2 为 UDP/QUIC 协议：**不能通过 Nginx 反代，也不能通过 Cloudflare/Argo CDN 反代**（两者只处理 HTTP(S)/TCP 语义的受限场景）。`loopback`/`cdn-friendly` 仅表示“只听 127.0.0.1 的回源档/本机回环场景”，不是 CDN 可用承诺。
- 端口跳跃：宿主侧只需放行首端口（内核 PREROUTING REDIRECT）；云安全组需放行整段 UDP（主机外，hy2-cli/PCC 不代改）。

### 3.4 与 Argo / Nginx / 证书体系的关系

- **Argo**：Argo 负责 cloudflared 隧道与 HTTP/WS 入口编排；Hy2 不走 Argo。两者不互相改配置。
- **Nginx**：Hy2 不依赖 Nginx；Nginx 也不能反代 Hy2 UDP/QUIC。若同机部署，仅注意端口/防火墙冲突由各自 owner 管理。
- **证书**：Hy2 可使用外部证书路径（copy/link）；证书签发/续期由证书工具链负责，Hy2 只消费证书文件并做可读性检查。

### 3.5 不做的事

- 不在仓库内写死真实域名/IP/端口策略/凭据。
- 不把防火墙放行等同于云安全组放行。
- 不在 Hy2 主安装/节点流程里隐式扩展 Argo/Nginx 管理。

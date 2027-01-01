# REFACTOR.md — HY2-Panel 重构设计与决策

> 基线 commit: bc0e08f (GitHub 最新 hysteria2-core, VERSION 2.1.6)
> 参考: SB-Panel (mi1314cat/sb-panel) 交互约定; Hysteria2 官方 v2.14.1.

## 1. 目标

- 客户端与服务端**独立运行、独立维护、独立配置**（入口 `src/server/server.sh` / `src/client/client.sh`）。
- 交互体验与 SB-Panel 一致：编号菜单、0 返回、颜色语义、状态栏、safe_read 默认值、[y/N] 确认。
- 非交互/JSON 模式共享底层逻辑（hy2-panel-b.sh + `__*` 机器入口 + HY2_BATCH/HY2_NONINTERACTIVE）。
- 配置安全：修改前读取、备份、校验、失败回滚（引擎已有）。
- 移除 legacy/死功能，修复不可用功能。

## 2. 旧功能：保留 / 重做 / 删除

### 保留（~35 项，引擎已有）
节点/证书/ECH/端口跳跃/混淆/带宽/分流/中继/导出/体检/升级/放行/预设/客户端面板/hy2-cli/防火墙判定/relay/obfs/bbr/reno.

### 重做（3 项）
1. QUIC 参数可配置（当前写死常量；需菜单 + hy2-cli 参数）。**状态：规划中，引擎常量仍写死。**
2. masquerade `type: file`（当前仅 proxy；需 file 分支 + 目录管理）。**状态：规划中。**
3. 客户端/服务端分离与交互层（本次重构骨架已落地）。

### 删除
- legacy 单节点面板 `hy2-panel.sh` 已移除（v1.1.0，停止迭代；不再提供迁移兼容）。
- 服务端侧中转/反向隧道/TUN/Realm/ACME/订阅/多用户配额/面板自更新等（不存在项，不承诺）。

## 3. 新增上游功能（Hysteria2 v2.8.0+）
- 端口范围监听 `listen: :20000-50000`（Linux，nft/iptables 重定向）— 引擎已支持 `--hop`。
- 随机跳跃间隔 `minHopInterval`/`maxHopInterval`（2.8.0+）— 规划。
- 拥塞控制 BBR/Reno + 3 个 BBR profile（`congestion.type`/`bbrProfile`）— 引擎已支持。
- `masquerade type: file/proxy/string` + `xForwarded`（2.8.0+）— file 待实现。
- mimic 伪装 TCP（2.12.0+，Linux）— 规划。
- Gecko 混淆（2.9.2+，实验）— 规划。
- ECH（2.10.0+）— 已支持。
- `disableLossCompensation`（2.10.0+）— 已支持。
- ACL expr 引擎（2.14.0+）— 已支持 legacy inline。
- 流量统计 `/dump/streams`（2.6.0+）— hy2-cli 已支持 enable/disable/status。
- Chrome QUIC parrot（2.11.0+）— 客户端已支持开关。

## 4. 客户端/服务端分离
- 服务端：`src/server/server.sh` → 引擎 `server_menu`。
- 客户端：`src/client/client.sh` → 引擎 `client_dashboard`。
- 共享：`src/lib.sh`（UI/输入/备份/校验/重载/状态栏）。
- 安装：`install.sh` 落地 `/opt/hy2-panel/`，创建 `/usr/local/bin/catmihy2`。

## 5. 非交互模式
- 环境变量：`HY2_BATCH=1`, `HY2_NONINTERACTIVE=1`.
- 机器接口：`hy2-panel-b.sh <cmd> --json`（信封 schema 1，退出码 0-8）。
- 面板机器入口：`hy2-panel-b.sh __*`（hy2-cli 转交）。
- 非交互执行不得等待输入；缺参明确报错 + 非零退出。

## 6. 配置安全
- 修改前读取当前配置；校验（YAML 语法 + `hysteria check`/`config validate`）。
- 应用前备份（/root/catmi/hy2/backup 或 /tmp）。
- 启动/校验失败恢复旧配置；内核升级失败恢复原版本。
- 交互与非交互共享底层逻辑（引擎函数）。

## 7. 防火墙边界
- 不开发自动开关端口；仅生成配置并明确所需端口。
- 保留端口合法性与冲突检查（safe_read_port、`server ports free`）。

## 8. 证书边界
- 兼容已有独立证书脚本；不接管证书管理；仅扫描/引用/复制/链接。

## 9. 未实现/规划中（诚实记录）
- QUIC 参数菜单化（当前常量）。
- masquerade `type: file`。
- mimic / Gecko 混淆菜单。
- 随机跳跃间隔菜单。
- 客户端节点池/订阅管理 UI 改进（引擎已有基础）。


## 10. hy2-cli 废弃说明
hy2-panel-b.sh 为 PCC 集成而加的 JSON 适配层，现标记为 **deprecated**。统一接口为面板原生 CLI：
- `bash hy2-panel-b.sh deploy|status|check`
- `bash hy2-panel-b.sh server|client` (交互)
- 环境变量 `HY2_BATCH=1` / `HY2_NONINTERACTIVE=1` 驱动非交互
hy2-panel-b.sh 保留兼容，逐步移除。

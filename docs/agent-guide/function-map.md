# 函数地图（hy2-panel-b.sh）

## 配置生成
- `create_server_config()` (1824) — 服务端 yaml；读取全局 PORT/HOP_RANGE/MASQ_DOMAIN/OBFS_PASSWORD/ECH_*/MASQ_TYPE/OBFS_TYPE/MIMIC_ENABLED/QUIC_*。
- `create_client_config()` (1926) — 客户端 yaml；含 hopInterval/min/max。

## 节点管理
- `node_add()` (2273) — 交互式新增。
- `node_add_noninteractive()` (2382) — hy2-cli 唯一实现；参数 argv；失败回滚。
- `node_delete_core()` (2681) — 删除（default 拒绝）。
- `node_list()` (2604)、`node_pick()` (2625)、`validate_node_cfg()` (2818)。
- `node_export_client()` (2061)、`node_export_all()` (2245)。

## 机器入口
- `hy2_machine_node_create()` (8803) — argv→node_add_noninteractive。
- `__node_create|__node_delete|__config_validate|...` 分发 (10060-10101)。

## 其他
- `cert_install_core()` (601)、`scan_certs()` (307)。
- `hop_validate_range()` (943)、`pick_free_hop_range()` (977)。
- `shunt_*` (5980+)、`relay_*` (5422+)、`firewall_menu()` (5573)。
- `server_menu()` (5861)、`client_dashboard()` (8215)、`show_menu()` (8711)。

## 复用原则
- 业务逻辑只在引擎实现；hy2-cli/模块只适配，不重复实现。
- 新增功能优先扩展 create_server_config 全局 + node_add_noninteractive argv + hy2-cli 参数。

## 新增 (本轮)
- `node_advanced_edit()` — 节点高级设置 (masquerade/obfs/mimic/QUIC) 交互入口。
- `node_auth_manage()` / `node_auth_user_add()` / `node_auth_user_remove()` — 多用户管理。
- `traffic_stats_menu()` — 流量统计交互入口。
- `cli_hop_interval_edit()` — 客户端跳跃间隔交互入口。
- `hy2_machine_auth_user_add()` / `hy2_machine_auth_user_remove()` — 机器入口。

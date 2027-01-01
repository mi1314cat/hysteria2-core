# 架构

## 入口
- `hy2-panel-b.sh`：业务真源（单文件，~10k 行）。直接执行 → `main()` → 角色分发。
- `src/server/server.sh` / `src/client/client.sh`：薄壳，source `src/lib.sh` + 引擎，提供 SB 风格入口与非交互守卫。
- `install.sh`：落地 `/root/catmi/hy2/`（旧 `/opt/hy2-panel` 迁移+软链），创建软链 `/usr/local/bin/catmihy2`。
- `hy2-panel-b.sh`：机器接口（不实现业务，转交引擎 `__*`）。
- `fast-hy2.sh`：仅装内核。

## 客户端/服务端
- 服务端：`server_menu()`（节点/日志/服务/客户端配置/分流/防火墙/预设）。
- 客户端：`client_dashboard()`（节点池/当前节点/中继/局域网）。
- 角色直达：`hy2-panel-b.sh server|client`；无参 → `show_menu()`。

## 共享逻辑
- 引擎函数是唯一业务实现；`hy2-panel-b.sh` 与 `__*` 机器入口只做 argv→JSON 适配。
- `src/lib.sh`：UI/输入/备份/校验/重载/状态栏，不实现业务。

## 配置结构
- 服务端：`/etc/hysteria/<name>.yaml` + `hysteria-server[@<name>].service`。
- 客户端：`/root/catmi/hy2/client/current.yaml`（旧 `/root/catmi/hy2_client` 软链兼容）。
- 产物：`/root/catmi/hy2/` (out/, backup/)。
- 生成：`create_server_config()` / `create_client_config()`；校验 `validate_node_cfg()` / `validate_client_cfg()`。

## 引擎 source 守卫
`if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then main "$@"; fi` — 允许模块 source 而不自动 main。

# src/ —— 新模块化结构（重构后）

本目录存放 HY2-Panel 的**新模块化布局**，与 SB-Panel 交互约定对齐。

```
src/
├── lib.sh                  # 公共库：颜色/提示/safe_read/备份/配置校验/重载/状态栏
├── server/
│   └── server.sh           # 服务端入口 (编号菜单 / 0 返回 / 状态栏)
├── client/
│   └── client.sh           # 客户端入口
└── conf/                   # 预留：协议/功能模块 (masquerade file, QUIC params, ...)
```

## 入口

```bash
bash src/server/server.sh   # 服务端菜单
bash src/client/client.sh   # 客户端菜单
bash install.sh             # 落地到 /opt/hy2-panel/ + 快捷方式
bash install.sh server      # 安装后直达服务端
bash install.sh client     # 安装后直达客户端
```

## 与旧单文件的关系

- `hy2-panel-b.sh` 仍是**业务真源**（create_server_config / node_* / validate_node_cfg / shunt_* / relay_*）。
- `src/*.sh` 是薄壳：source lib.sh + engine，提供 SB 风格交互与非交互守卫。
- 引擎已加 source 守卫 (`BASH_SOURCE[0] == $0`), 可被模块安全 source 而不自动 main。
- `hy2-panel-b.sh` 是机器接口，不变。

## 非交互

- `HY2_BATCH=1` / `HY2_NONINTERACTIVE=1` 控制输入行为。
- 机器调用走 `hy2-panel-b.sh ... --json` 或 `hy2-panel-b.sh __*`。

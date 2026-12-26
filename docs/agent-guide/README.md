# HY2 Agent Guide

项目：hysteria2-core（HY2 管理面板，独立项目，与 PCC 无关）。

## 阅读顺序
1. `architecture.md` — 客户端/服务端/共享逻辑/配置结构。
2. `function-map.md` — 核心函数与复用方式。
3. `non-interactive.md` — 非交互命令/JSON/退出码。
4. `feature-map.md` — 上游功能与面板实际支持。
5. `testing.md` — 测试与环境限制。
6. `maintenance.md` — 修改原则与兼容约束。

## 边界
- 不重做 Hysteria2 内核；只做管理系统。
- 不开发防火墙自动开关；仅端口合法性/冲突检查。
- 不接管证书管理；兼容已有证书脚本。
- 不加 Web 面板；不修改 SB/M/X/其他项目。
- 不 push GitHub。

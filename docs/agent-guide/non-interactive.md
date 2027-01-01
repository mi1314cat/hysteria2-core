# 非交互模式

> **hy2-panel-b.sh 待迁移删除**（第一代 Agent 为塞进 PCC 加的旧方案）。目标接口为 HY2 原生 CLI --json（与 Xray/sing-box/Mihomo 一致），PCC 改调用方适配；现阶段 hy2-cli 仅临时兼容，不加新功能。

## 环境变量
- `HY2_BATCH=1`：safe_read 返回默认值。
- `HY2_NONINTERACTIVE=1`：禁止隐藏输入/确认，退出 2。

## 机器接口 hy2-panel-b.sh
`bash hy2-panel-b.sh <cmd> --json` → 单行 JSON 信封 `{ok,code,message,data,meta:{schema:1}}`。
退出码：0 OK /1 内部 /2 参数 /3 不支持 /4 不存在 /5 冲突 /6 权限 /7 缺依赖 /8 超时。

## 命令
version, status, capabilities, service status,
server install/uninstall, nodes, doctor, ports free, firewall (allow/deny), certs,
node (create/delete/start/stop/restart/validate), config validate,
relay (list/probe/mapping add/remove/apply/server show/set),
shunt (show/outbound add/rule add/rule delete/apply/clear),
auth users list, node export, upgrade, client lan, server stats (status/enable/disable)。

## 节点创建新增参数
--masq-type, --masq-dir, --obfs-type, --mimic, --quic-max-idle, --quic-disable-pmtu。

## 面板机器入口
`hy2-panel-b.sh __node_create|__node_delete|...`（hy2-cli 转交）。

## 约束
非交互不得等待输入；缺参明确报错 + 非零退出；所有管理功能应有对应入口。

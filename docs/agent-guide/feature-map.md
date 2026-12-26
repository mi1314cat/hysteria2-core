# 功能覆盖矩阵（Hysteria2 v2.14.1）

| 功能 | 端 | 菜单 | 非交互 | 配置生成 | 测试 |
|---|---|---|---|---|---|
| 监听端口/地址 | S | Y | Y | Y | Y |
| 端口跳跃(范围) | S | Y | Y | Y | Y |
| 随机跳跃间隔(min/max) | C | Y (当前节点设置) | env | Y | N |
| Salamander 混淆 | 双 | Y | Y | Y | Y |
| Gecko 混淆 | 双 | Y (高级设置) | param | Y | N |
| ECH | S | Y | Y | Y | Y |
| 带宽/Brutal | 双 | Y | Y | Y | Y |
| BBR/Reno+profile | 双 | Y | Y | Y | Y |
| masquerade proxy | S | Y | Y | Y | Y |
| masquerade file | S | Y (高级设置) | param | Y | N |
| mimic (Linux) | 双 | Y (高级设置) | param | Y | N |
| QUIC params | 双 | Y (高级设置) | param | Y | N |
| 认证多用户 | S | 部分 | N | Y | N |
| 流量统计 | S | N | Y | Y | N |
| ACL/分流 | S | Y | Y | Y | Y |
| 中继 relay | 双 | Y | Y | Y | Y |
| 客户端节点池 | C | Y | 部分 | Y | N |
| 导出/分享链接 | S | Y | Y | Y | Y |

Y=支持, N=未实现/未测, 部分=部分支持。

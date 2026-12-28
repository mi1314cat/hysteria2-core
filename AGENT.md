# AGENT.md — hysteria2-core

单协议 Hysteria2 管理：服务端多实例、客户端、终端面板、kctl 机器接口。统一管理项目只调本仓接口，不碰内部实现。

## 接入
- 统一布局：程序+数据默认 `/root/catmi/hy2`（客户端 `client/` 子目录），节点配置 `/etc/hysteria`、systemd 单元 `/etc/systemd/system` 不搬；旧 `/opt/hy2-panel` 与 `/root/catmi/hy2_client` 安装时迁移+软链兼容；命令 `/usr/local/bin/catmihy2` 为软链。自定义根 `HY2_INSTALL_ROOT` 时默认不碰真实旧路径，迁移需显式 `HY2_LEGACY_ROOT/HY2_LEGACY_CLIENT`。
- 一键：`bash install.sh` 进去选 1 服务端 / 2 客户端 / 0 退出；非交互 `bash install.sh server|client [--skip-kernel]`，无 TTY 无角色退出 2。
- 机器接口：`bash kctl.sh <命令> --json`，单行 JSON 信封 `{ok,code,message,data,meta:{schema:1}}`。
- 退出码：0 成功 / 1 内部错 / 2 参数错 / 3 不支持 / 4 未找到 / 6 超时 / 7 依赖缺失。能力表 `capabilities` 不撒谎。

## 分享联合
`bash kctl.sh share {ensure|create|list|revoke} --json`：联合公共 Share-Service（provider=hysteria2），检测健康、缺失自动安装、链接优先 public_base 域名、卸载吊销。create 需 `--content-file F [--ttl 秒] [--max-uses N]`。

## 地址规则
客户端产物服务器地址只能公网 IP 或设计域名（自动探测 IPv4→IPv6）；直连监听双栈，CDN/Nginx 型回环。

## 安全边界
不提交真实 IP/域名/凭据（示例用 example.com）；secret 只落 0600 文件不回显；改配置后重启所有 systemd 模板实例并逐个验证。详细文档见 docs/agent-guide/。

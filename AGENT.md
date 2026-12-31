# AGENT.md — hysteria2-core

单协议 Hysteria2 管理：服务端多实例、客户端、终端面板、kctl 机器接口。统一管理项目只调本仓接口，不碰内部实现。

## 接入
- 统一布局：程序+数据默认 `/root/catmi/hy2`（客户端 `client/` 子目录），节点配置 `/etc/hysteria`、systemd 单元 `/etc/systemd/system` 不搬；旧 `/opt/hy2-panel` 与 `/root/catmi/hy2_client` 安装时迁移+软链兼容；命令 `/usr/local/bin/catmihy2` 为软链。自定义根 `HY2_INSTALL_ROOT` 时默认不碰真实旧路径，迁移需显式 `HY2_LEGACY_ROOT/HY2_LEGACY_CLIENT`。
- 一键：`bash install.sh` 进去选 1 服务端 / 2 客户端 / 0 退出；非交互 `bash install.sh server|client [--skip-kernel]`，无 TTY 无角色退出 2。
- 机器接口：`bash kctl.sh <命令> --json`，单行 JSON 信封 `{ok,code,message,data,meta:{schema:1}}`。
- 退出码：0 成功 / 1 内部错 / 2 参数错 / 3 不支持 / 4 未找到 / 6 超时 / 7 依赖缺失。能力表 `capabilities` 不撒谎。

## 分享联合
`bash kctl.sh share {ensure|create|list|revoke} --json`：联合公共 Share-Service（provider=hysteria2），检测健康、缺失自动安装、链接优先 public_base 域名、卸载吊销。create 需 `--content-file F [--ttl 秒] [--max-uses N]`。

## WARP 可选增强
`bash kctl.sh warp {status|ensure|mark <node> on/off|landing <node> <host:port>|off|domain add/remove/list|fail-open on/off|landing-failover on/off|auto-install on/off|cleanup|uninstall-check|watchdog|menu} --json`（唯一实现 `src/warp.py`，面板服务端菜单 11 同入口）：只调用 warp-core CLI，不实现注册/WireGuard。没装 warp-core 时建节点正常走原出口、不生成拥有配置、status/menu 明确提示未安装；启用标记/域名/落地时 ensure 自动一键安装+注册（独立账号 `WARP_CORE_HOME=<install>/warp-core-home`，`HY2_WARP_AUTO_INSTALL=0`/auto-install off 时明确 `WARP_NOT_INSTALLED` 不假成功）。形态：节点 yaml acl 前置拥有段（标记注释，cleanup 摘除恢复直连，原 acl/outbounds 非 warp 段保留）→ `warp_feeder` socks5 127.0.0.1:19093 → 本地 sing-box feeder（探测顺序 `HY2_WARP_SINGBOX_BIN` > PATH > catmi 布局 `/root/catmi/sing-box/sing-box`，找不到明确报错；`warp-feeder.json` 0600，socks inbound 保留域名、endpoint warp、selector[warp,warp-direct-v4]+probe+Clash API，watchdog 真查 trace 切换；closed 无直连回退）。顺序落地 > 域名 suffix > 节点标记 > 原 acl/直连（IPv6 字面护栏在 feeder 内 reject，acl 放 CIDR 会误杀域名）；fail-open 默认开，landing-failover 默认开但 HY2 不支持、开启明确报错（capabilities supported=false）；出站 IPv4-only（feeder endpoint 单族+护栏），入站双栈不动。状态 `<install>/warp.json` 0600，删节点自动摘引用，卸载 warp-core 前先 `warp cleanup`/`uninstall-check`。

## 地址规则
客户端产物服务器地址只能公网 IP 或设计域名（自动探测 IPv4→IPv6）；直连监听双栈，CDN/Nginx 型回环。

## 安全边界
不提交真实 IP/域名/凭据（示例用 example.com）；secret 只落 0600 文件不回显；改配置后重启所有 systemd 模板实例并逐个验证。详细文档见 docs/agent-guide/。

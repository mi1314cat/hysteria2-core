# AGENT.md — hysteria2-core


## 接入
- 统一布局：程序+数据默认 `/root/catmi/hy2`（客户端 `client/` 子目录），节点配置 `/etc/hysteria`、systemd 单元 `/etc/systemd/system` 不搬；旧 `/opt/hy2-panel` 与 `/root/catmi/hy2_client` 安装时迁移+软链兼容；命令 `/usr/local/bin/catmihy2` 为软链。自定义根 `HY2_INSTALL_ROOT` 时默认不碰真实旧路径，迁移需显式 `HY2_LEGACY_ROOT/HY2_LEGACY_CLIENT`。
- 一键：`bash install.sh` 进去选 1 服务端 / 2 客户端 / 0 退出；非交互 `bash install.sh server|client [--skip-kernel]`，无 TTY 无角色退出 2。
- 机器接口（原生 CLI，与 Xray/sing-box/Mihomo 一致，菜单全功能对等见 docs/MENU-CLI-PARITY.md）：`bash hy2-panel-b.sh --json <命令...>`，单行 JSON 信封 `{ok,code,message,data,meta:{schema:1}}`。PCC/其他项目调此入口，命令名参数与旧接口一致只换入口。
- 退出码：0 成功 / 1 内部错 / 2 参数错 / 3 不支持 / 4 未找到 / 6 超时 / 7 依赖缺失。能力表 `capabilities` 不撒谎。

## 分享联合
`bash hy2-panel-b.sh --json share {status|ensure|create|list|revoke}`（菜单入口：服务端 12 / 多节点 14 分享服务管理，状态/生成/查看/撤销/说明；status 只读不自动装）：联合公共 Share-Service（provider=hysteria2），检测健康、链接优先 public_base 域名、卸载吊销；建节点/导出完成页自动生成并打印转交链接（M内核 mihomo 版+HY2 uri 版，24h/5次，复用未过期链接）；create/ensure 缺失默认自动安装，`--no-auto-install`/`HY2_SHARE_AUTO_INSTALL=0` 才禁用，list/revoke 不自动装。create 来源 `--name N|--all|--content-file F [--format uri|mihomo|sing-box|hysteria] [--host H] [--ttl 秒] [--max-uses N]`；客户端 `client import --url <分享链接>` 拉取导入。

## WARP 可选增强
`bash hy2-panel-b.sh --json warp {status|rotate|ensure|mark <node> on/off|landing <node> <host:port>|off|domain add/remove/list|fail-open on/off|landing-failover on/off|auto-install on/off|cleanup|uninstall-check|watchdog|menu}`（唯一实现 `src/warp.py`，面板服务端菜单 11 同入口）：只调用 warp-core CLI，不实现注册/WireGuard。没装 warp-core 时建节点正常走原出口、不生成拥有配置、status/menu 明确提示未安装；启用标记/域名/落地时 ensure 自动一键安装+注册（独立账号 `WARP_CORE_HOME=<install>/warp-core-home`，`HY2_WARP_AUTO_INSTALL=0`/auto-install off 时明确 `WARP_NOT_INSTALLED` 不假成功）。形态：节点 yaml acl 前置拥有段（标记注释，cleanup 摘除恢复直连，原 acl/outbounds 非 warp 段保留）→ `warp_feeder` socks5 127.0.0.1:19093 → 本地 sing-box feeder（探测顺序 `HY2_WARP_SINGBOX_BIN` > PATH > catmi 布局 `/root/catmi/sing-box/sing-box`，找不到明确报错；`warp-feeder.json` 0600，socks inbound 保留域名、endpoint warp、selector[warp,warp-direct-v4]+probe+Clash API，watchdog 真查 trace 切换；closed 无直连回退）。顺序落地 > 域名 suffix > 节点标记 > 原 acl/直连（IPv6 字面护栏在 feeder 内 reject，acl 放 CIDR 会误杀域名）；fail-open 默认开，landing-failover 默认开但 HY2 不支持、开启明确报错（capabilities supported=false）；出站 IPv4-only（feeder endpoint 单族+护栏），入站双栈不动。状态 `<install>/warp.json` 0600，删节点自动摘引用，卸载 warp-core 前先 `warp cleanup`/`uninstall-check`。

## 地址规则
客户端产物服务器地址只能公网 IP 或设计域名（导出菜单 IPv4/IPv6 多源自动探测，探测不到给手动输入公网 IP/域名+0 返回，有限次不无限循环；导出全部单节点失败跳过续跑并汇总）；直连监听双栈，CDN/Nginx 型回环。

## 安全边界
不提交真实 IP/域名/凭据（示例用 example.com）；secret 只落 0600 文件不回显；改配置后重启所有 systemd 模板实例并逐个验证。详细文档见 docs/agent-guide/。

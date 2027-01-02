# 菜单 ↔ 原生 CLI 对照表（T-048）

入口：`bash hy2-panel-b.sh --json <命令...>`（或 `<命令...> --json`）。
信封 `{ok,code,message,data,meta:{schema:1}}` 单行 stdout，日志 stderr。
退出码 0 成功 / 1 内部 / 2 参数 / 3 不支持 / 4 未找到 / 5 冲突部分 / 6 超时 / 7 依赖缺失。
旧独立机器接口方案已整体删除，无独立文件；PCC 改调本入口，命令名参数不变。

| 菜单操作 | CLI 命令 |
|---|---|
| 服务端节点列表 | `server nodes` |
| 新增节点（出口/高级默认值快照） | `server node create --name --port (--domain\|--cert --key) [--obfs-type --obfs --congestion --bbr-profile ...]` + `warp mark/landing` |
| 节点启停重启状态 | `server node start\|stop\|restart --name` / `status` |
| 删除节点 | `server node delete --name` |
| 导出全部 | `server export-all [--host] [--format] [--reveal]`（默认 reveal=false 掩码、无明文分享链接） |
| 单节点导出+分享链接 | `server node export --name --format --reveal` |
| 改出口 | `warp mark <node> on/off` / `warp landing <node> <host:port>` / `warp off` |
| 证书清单 | `server certs` |
| 高级设置默认值 | `server advanced-defaults show` / `set --key K --value V` |
| 多用户管理 | `server auth users list` / `server auth user add\|remove --name --user [--password]` |
| 节点/服务端日志 | `server logs [--name N] [--lines N]` |
| 服务端日志/服务管理/重启全部 | `server logs` / `server node start\|stop\|restart` / `server restart-all` |
| 分流 ACL/出站/规则 | `server shunt show\|outbound add\|rule add\|rule delete\|apply\|clear` |
| 防火墙查看/放行/撤销/空闲端口 | `server firewall [status\|plan\|allow\|deny]` / `server ports free` |
| 按预设安装 | `server preset <install-preset 参数>` |
| 流量统计 | `server stats` |
| 一键部署/整机初始化 | `server install` / install.sh server |
| Realms/中继 | `server relay list\|mapping add\|mapping remove\|apply\|probe\|server show\|server set` |
| WARP 管理 | `warp status\|rotate\|recover\|ensure\|reconcile\|mark\|landing\|domain\|fail-open\|auto-install\|cleanup\|uninstall-check\|watchdog` |
| 分享服务管理（服务端菜单 12 / 多节点 12：状态/生成某节点链接/查看已有/撤销/导入说明，列表编号选） | `share status`（只读不自动装，没装 installed=false）/ `share create --name N [--host H]` / `share list` / `share revoke --token T` / `share ensure`；建节点/导出完成页自动生成并打印链接（M内核+HY2 两版），create/ensure 缺失默认自动安装 |
| 导出地址选择（多节点 5/6：IPv4/IPv6 自动多源探测，探测不到手动输入公网 IP/域名或 0 返回，不无限循环） | `server export-all --host H` / `server node export --name N --host H`（H 可为公网 IP 或域名） |
| 内核升级/卸载 | `server upgrade [--to]` / `server uninstall --yes-i-mean-it` |
| 诊断/doctor | `server doctor [--name]` / `status` / `server config validate --name` |
| 客户端导入/列表/切换/当前/删除 | `client import [--name N] (--uri\|--url 分享服务链接\|--file)` / `client list`（含 current 标记+实际出口 egress{ip,warp,error}）/ `client switch --name` / `client current`（含 name+egress，测不到 error 明说） / `client remove --name --yes` |
| 客户端代理监听 | `client lan show` / `client lan --listen ...` |
| 客户端服务/日志 | `client service start\|stop\|restart\|status` / `client logs [--lines]` |
| 客户端带宽 | `client bandwidth show` / `client bandwidth set --up N --down N` |
| 改某节点高级配置（菜单 7 逐项） | `server node advanced show --name N` / `set --name N [--masq-type --masq-dir --masq-string --obfs-type off\|salamander\|gecko --obfs-password --gecko-min --gecko-max --mimic on\|off --mimic-interface --quic-idle --quic-disable-pmtu on\|off --no-restart]` |
| 客户端拥塞/Parrot/跳跃间隔 | `client traffic show\|set [--congestion --bbr-profile --up --down --bandwidth off --loss-compensation --parrot --hop-interval\|--hop-min --hop-max\|--hop off]` / `client parrot show\|set on\|off` / `client hop-interval show\|set --interval\|--min --max\|--off` |
| 客户端健康检查/测试拨号 | `client health` / `client probe`（失败 ok=false HEALTH_FAILED exit 1，data.checks 逐项） |
| 客户端内核安装/版本 | `client kernel install [--from-file F\|--url URL]` / `client kernel version` |
| Realms 链接导入 | `client import --name N --uri realms://... [--socks5 A] [--http A]` |

## 缺项明说（不假装全覆盖）
- T-049 已补齐此前四项缺口（存量节点高级逐项、客户端拥塞/Parrot/跳跃间隔、
  健康检查/测试拨号、客户端内核安装、realms:// 导入），菜单与 CLI 共用同一 core。
- share create/ensure 缺失默认自动安装（`--no-auto-install`/`HY2_SHARE_AUTO_INSTALL=0` 禁用）；
  list/revoke 不自动安装，缺失明确 MISSING_DEPENDENCY/exit 7。

- 2.4.9: 表格选择+批量操作（陈平指出选择处没表/无批量删除）：node_pick/node_list/批量确认共用表格渲染（编号/节点/监听/状态/出口/混淆·伪装+总数）；创建流程伪装/证书/出口/ECH 选择步表格化；多节点管理新增 13 批量删除（多选 1,3,5-7、表格确认回车=N、逐个走 node_delete_core、default 跳过）与 14 批量启停。回归 tests/test_batch_nodes.sh。
- 2.4.8: 终端面板 UI 打磨（参照 sing-box-core）：主菜单清屏+catmi 横幅+状态块（面板/内核版本/节点数），服务端菜单清屏横幅+状态行，暂停统一「按回车键返回...」，Y/N 全明示回车结果，节点列表表头、交付页分区对齐。只改显示层。
- 2.4.7: 提示文案统一明示回车结果（端口回车=随机、跳跃/混淆/ECH/bandwidth 回车=N）；清装验收主路径全过，分享服务 401 根因在 Share-Service 1.5.5 修。
- 2.4.6: 修旧 sbcli 无 feeder 子命令整单失败（陈平 RN 实测）：先探 sbcli feeder 能力，不支持走 sing-box 二进制直启/自动拉取新版；所有 Y/N 提示明示回车默认值（回车=Y/N）；创建节点建完直接启动不再问。
- 2.4.5: 修 IPv6 导出整批拒绝（陈平实测）：Mihomo server 裸 IPv6 引号（[] 只属 URI）、gecko obfs 全格式导出不再丢失（xray 明说不支持）、分享 public_base 真解析 proxies server 不再拼 http://-:9443、新节点密码与已有节点查重重摇。回归 tests/test_ipv6_mihomo_export.sh。
- 2.4.4: 修回退回执误报：xray 缺失 skipped 未抛错路径同样回退 sing-box，feeder_kernel_actual/status/顶层 feeder_kernel 只认真实运行进程（pid cmdline/systemd ExecStart），不一致明说 warning；sbcli 发现认 conf/sbcli.py。RN+CC 双机直验真连/Mihomo/api6 全过，RN 隔离复验回退 PASS。
- 2.4.3: 修 xray feeder direct api6 IPv6 泄漏真根因：UseIPv4 对纯 AAAA 域名按官方口径回退 AsIs（Go 拨号优先 v6），改 ForceIPv4 硬失败（freedom settings + sockopt 双写兼容新旧 xray），warp 出站 targetStrategy ForceIPv4 与 sing-box 侧拒 v6 对齐；RN 真 xray 26.12.22 实测 api6 失败、IPv4 出口正常。
- 2.4.2: CC 复测阻断修：xray feeder 两入站 sniffing(destOverride http/tls, routeOnly)+DNS 对象式 UseIPv4 堵 direct api6 IPv6 泄漏；拉取参数按内核分（xray --role server --non-interactive / sing-box server --noninteractive）；sbcli 调用 ensure 不带 config、run 带 --name hy2；回执加 feeder_kernel_requested/actual。
- 2.4.1: CC 复测三硬伤修：拉取仓名改 xray-panel/sb-panel；xray feeder routing IPOnDemand 堵 direct IPv6 泄漏；未标记 plain 节点加 warp_direct_v4 mode:4 直连 IPv4 护栏（自定义 acl/outbounds 不覆盖）。
- 2.4.0: feeder 转化器可选 Xray（HY2_WARP_FEEDER_KERNEL=xray|singbox，默认 sing-box 本版，SB 保留一版回退）；Xray 配置生成（socks UDP/probe/WG/UseIPv4/::/0 block）、同机已有 Xray 二进制复用探测、端口占用自动顺延、fail-open 自带 watchdog 重启切换、xray run -test 门禁、菜单14列表选内核、CLI warp feeder-kernel/feeder-switch。验证矩阵补多内核同机/UDP/IPv6 护栏/fail-open/rotate/迁移回退（RN+CC 双队验过再翻默认）。
- 2.3.17: 删 feeder direct 出站错字段 network_strategy（sing-box 1.14 check 失败、feeder 起不来 P0）；直连 IPv4 靠 domain_resolver ipv4_only + 全局 ip_version=6 reject；加真 sing-box check 门禁测试（有二进制才跑、无则跳过明说）。
- 2.3.16: export-all 默认 reveal=false（password_masked 永远掩码、未 reveal 无明文分享链接，--reveal 才给明文）；feeder sing-box 探测补 sing-box-client 与 core/sing-box；fail-open 直连强制 IPv4（domain_resolver ipv4_only + 全局 ip_version=6 reject；network_strategy 错字段已于 2.3.17 删除）。
- 2.3.15 (FED-20270101-HY2-001): WARP status 回执加 `selector{now,direct}`，标记/域名
  实际直连时 warnings ⚠ + 菜单红字 + `warp-events.log` 事件日志，生产/显式
  `HY2_WARP_AUTO_RECOVER=1` 触发 recover 自愈（域名-only 不再静默）；
  `server node export --json` 加 `data.password`/`data.auth.password`/`username`
  （--reveal 完整且与链接一致，脱敏只给前缀，`password_masked` 保留）；
  `share create/ensure --auto-install` 在 HY2_ROOT 伪根下拒绝碰真服务/真系统
  （显式 SHARE_SERVICE_URL 指向隔离服务才放行，exit 7 明说）；
  多节点菜单删重复导出项重编号 1-12，中继菜单删旧重复项重编号 1-9。
- 2.5.0 创建流程省问: 证书方案先问, 伪装/SNI 域名合并只问一次 (真证书伪装跟随证书域名, 高级可改; 自签只问一个共用域名); 生成客户端必问连接地址 (IPv4/IPv6/真证书域名/自定义表格实测项), 存节点 client_host.txt, 导出/分享/交付页沿用。
- 2.5.1 角色记忆: 首次选服务端/客户端存安装根 role.txt, 之后 install 重跑与 catmihy2 无参直达不再问; 无记录按资产推断(有服务端节点→server/有客户端配置→client)并写入, 都无才表格问一次(横幅+表头+说明+回车=1); 显式 server/client 覆盖更新, 主/服务端/客户端菜单加切换角色(同表格样式, 切换后直达); 机器/非交互入口不变。
- 2.5.2 颜色码裸露修复: 颜色变量改真 ESC 字节 ($'\033[..m'), printf 表格与 echo -e 都正确渲染不再打印字面 \033; listen/masq 显示剥 YAML 引号 (:端口 干净)。
- 2.5.3 显示层清仓: node_get 统一出口剥成对引号(全字段), 客户端选择/总状态/健康检查地址剥引号(修 ss 比对假FAIL), 带宽 false 改开/关, 混淆读 obfs_type(gecko 不误报无), 批量启停人话, CYAN 补定义; 中文列宽 hy2_pad 共用(节点表/交付页/证书表/客户端列表), 客户端选择 0返回+输错重问; install 进度全中文, [提示]/[成功]/[警告]/[错误] 标签, 健康检查 ✓/✗; --json 模式颜色置空不进 JSON/日志。
- 2.5.4 删除确认改 Y/N: 服务端/客户端单删不再输入 DEL, 统一 ask_yn (回车=N, 输错重问, EOF 取消); 全仓无打字确认残留。
- 2.5.5 删除入口合并: 多节点管理 4 直接多选删除 (单个/1,2,3/1-3, 与 13 同一实现); default 可删 (停主服务/备份/联动清理, 共用证书不误删)。

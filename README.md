# hysteria2-core 一键脚本

Hysteria 2 服务端多节点面板 + 客户端面板 + 快速安装脚本。

> 文档索引：**[`docs/PROJECT.md`](docs/PROJECT.md)**（定位 / 目录 / 安装更新 / 版本分支 / 能测什么）·
> **[`docs/PCC-INTEGRATION.md`](docs/PCC-INTEGRATION.md)**（hy2-cli 命令面与 JSON 契约 / 退出码 / PCC 侧现状 / vendor 分发）·
> **[`docs/MAINTAINER.md`](docs/MAINTAINER.md)**（改代码 / 发版同步 vendor / RN 验证 / 已知坑）

## 面板版本

当前唯一迭代版本：`hy2-panel-b.sh`（多节点 / 分流 / 客户端面板 / 状态诊断 / 带宽默认值）。
新装机一键入口是 `install.sh`（一条命令进去再选服务端/客户端）；`hy2-panel-b.sh` 是装好后的面板本体（存量机器上的 `catmihy2` 快捷方式指向它），不是新装机一键入口。

## 入口

```bash
# 一键安装（新装机唯一入口：装面板+hy2-cli+内核，然后选 1 服务端 / 2 客户端 / 0 退出）
bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/install.sh)

# 非交互直达角色（跳过选择；--skip-kernel 只铺面板不装内核）
bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/install.sh) server
bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/install.sh) client

# 已装机器 / 已克隆仓库：直接跑面板本体（不是新装机入口）
bash hy2-panel-b.sh server   # 直接进服务端菜单 server_menu
bash hy2-panel-b.sh client   # 直接进客户端面板 client_dashboard
bash hy2-panel-b.sh          # 无参数 / 未知参数 → 主菜单（旧行为不变）
```

装过面板的机器上会有 `catmihy2` 快捷方式，它**透传参数**：`catmihy2 server` / `catmihy2 client`
同样直达；`catmihy2` 无参数仍是主菜单。

> 角色直达进入的菜单按 `0` 返回即退出面板（服务端/客户端菜单自身是循环体）。

## 无交互预设安装（PCC / 终端 / CI）

安装根自带 `install-preset.sh` 与 `presets/`，一条命令按 profile 装一整套（**全程不读 stdin**，
日志走 stderr；加 `--json` 时 stdout 只有一个 JSON 信封）：

```bash
bash /root/catmi/hy2/install-preset.sh --list-profiles                   # 列出档位及每档组合
bash /root/catmi/hy2/install-preset.sh --profile recommended --dry-run   # 只打印将做什么，不落盘
bash /root/catmi/hy2/install-preset.sh --profile recommended             # 真正安装
bash /root/catmi/hy2/install-preset.sh -f my.conf --profile mine --json  # 自定义档位 / 机器调用
```

- 四个内置档位：`minimal`（default）/ `recommended`（default,obfs，默认档）/
  `loopback`（cdn-friendly，只听 127.0.0.1，给本机 nginx/隧道回源）/
  `full`（default,obfs,cdn-friendly,high-bandwidth）。`--profile` 与 `--preset` 互斥。
- 面板入口：`主菜单 1 服务端 → 7 按预设安装`（空回车=recommended，q 取消）。
- **边界**：hysteria2 走 UDP/QUIC，**过不了 nginx，也过不了 Cloudflare(Argo)**（两者只能反代
  HTTP(S)）。所以 `--cdn nginx|argo` 在本内核一律退 3（协议层不支持）；`loopback` 只是"只听
  127.0.0.1 的回源档"，`cdn-friendly` 这个名字是历史叫法，不要当 CDN 用；直连用 `--cdn off`。
- `-f FILE` 可覆盖默认值（优先级高于 `presets/defaults.conf`）、也可声明自定义档位；完整选项看
  `bash /root/catmi/hy2/install-preset.sh --help`。

## 非交互安装 / 卸载（hy2-cli 机器入口）

一键入口是仓库根的 `install.sh`（见上「入口」）：它落盘面板/hy2-cli 并调用外部官方安装器
`https://get.hy2.sh/` 装内核二进制。下面的 `hy2-panel-b.sh server install` 是给 PCC/CI 的机器
入口（`--kernel-installer FILE|URL` 可换成本地/镜像），与一键入口装的是同一套东西；
两者都保留原生的交互面板管理。

```bash
# 安装面板/hy2-cli/presets；默认再运行上游内核安装器（--skip-kernel 只铺面板）
bash hy2-panel-b.sh server install [--source-dir DIR] [--skip-kernel] \
     [--kernel-installer FILE|URL] [--backup-dir DIR] [--dry-run] [--json]

# 卸载必须先显式确认；先备份（/etc/hysteria、节点产物、二进制、unit）再删 HY2 自己的文件；
# 面板/hy2-cli/备份保留；云安全组/nginx/用户外部证书/其它内核不动
bash hy2-panel-b.sh server uninstall --yes-i-mean-it [--backup-dir DIR] [--dry-run] [--json]

# 状态：hy2-cli status；内核更新：hy2-cli server upgrade（已有校验/失败回滚）
bash hy2-panel-b.sh status --json
bash hy2-panel-b.sh server upgrade --to latest --dry-run --json
```

- 安装入口不会替你建节点/证书：建节点继续走 `hy2-cli server node create`（必须显式
  `--port` 与 `--domain` 或 `--cert/--key`）；本内核没有 `server node schema` 字段表。
- 失败回滚：`server install` 失败会恢复本次覆盖的面板文件（并明确 `rollback_scope`）；
  `server uninstall` 备份失败**拒绝删除**，删除/复核失败自动从备份回滚；
  `server upgrade` 的备份/预检/回滚沿用 §3.29 状态机。
- 日志：`--log-file` 可覆盖；默认写入备份目录的 `install.log` / `uninstall.log`。
- 退出码与 `hy2-cli` 一致（0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 /
  1 内部或回滚失败）。

## 统一 CLI（hy2-panel-b.sh，供 PCC 等外部调用方使用）

`hy2-panel-b.sh` 是薄适配层：不实现配置生成，写命令转交面板既有函数（独立进程机器入口，不弹菜单）。
输出统一单行 JSON，退出码 `0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 1 内部`。
`capabilities` 的 `supported` 按运行时事实判定：未安装/缺二进制/缺面板/面板缺机器入口/
缺 `systemctl`/缺防火墙工具时返回 `false` + 明确 `reason`；`data` 带 `installed` /
`server_installed` / `client_installed` / `runtime{}`。已安装且组件齐全时保持原有能力。

```bash
bash hy2-panel-b.sh version|capabilities|status|service status [--json]

# 服务端节点（只读）
bash hy2-panel-b.sh server nodes --json
# {"data":{"count":2,"nodes":[{"name":"default","listen":":443","sni":"bing.com",
#   "protocol":"hysteria2","active":true,"state":"active","unit":"hysteria-server.service",
#   "ech":{"enabled":true,"config_list":"AEH+...","public_name":"cloudflare.com"},
#   "ipv6":{"kernel_src_v6":"2001:...","os_src_mismatch":true,"quic_risk":"os_src_mismatch_mitigated"}}, ...]}}

# 证书清单（只读；copy/link、源路径、副本是否已落后于源、hysteria 用户是否可读）
bash hy2-panel-b.sh server certs --json

# 一键体检（只读聚合；一次读全 14 项：服务/端口/防火墙/证书/ECH/obfs/跳跃冲突/IPv6/中继/认证/磁盘/hy2-cli 版本）
# 每项给 level(ok|warn|error|unknown) + detail + evidence + why + fix{kind:action|command|none}
# 读不到就 unknown + 原因（绝不填默认值假装正常）；unknown 不给修复入口；hy2-cli 绝不自动修
bash hy2-panel-b.sh server doctor [--name N] --json

# 防火墙探测（只读；backend/installed/active/units/signals/ports_open/每节点 hop_range_open/auto_rules）
# 认 ufw、nftables、iptables 三套；也认自定义单元 nftables-ufw-panel.service（RemainAfterExit → active(exited) 算已加载）
bash hy2-panel-b.sh server firewall --json

# 端口放行 / 撤销（**会写主机防火墙**；只放行单个端口，区间请传首端口）
#   ufw → ufw allow <port>/<proto> comment pcc-auto-<port>（幂等；已存在则 skipped）
#   nftables → 只动独立表 inet pcc_auto（绝不改别人的表/链）
#   iptables → -I INPUT ... -m comment --comment pcc-auto-<port>（便于回收）
#   multiple → 每个生效后端各做一次并逐后端报告；none → NO_FIREWALL/exit 7
#   allow 后必须复查（ufw status / nft list / iptables -S），复查不到 → NOT_VERIFIED/exit 5
#   deny 只删带 pcc-auto-<port> 标记的规则，你自己手加的规则一条都不动
#   ⚠️ 云安全组在主机之外，这条命令改不到，必须去云控制台放行（跳跃要整段 UDP）
bash hy2-panel-b.sh server firewall allow --port 39871 --proto udp --comment "rnhy2-1 首端口"
bash hy2-panel-b.sh server firewall deny  --port 39871 --proto udp

# 连续空闲端口探测（只读；非 root 可跑；给 PCC「填个数自动挑区间 / 自动挑一个端口」用）
# 复用面板 pick_free_hop_range（唯一实现），hy2-cli 不另写探测逻辑；找的是"连续 N 个都空闲"
# 默认 --min 10000（用户要的五位数以上）--max 65000 --proto both（同端口号的 TCP 占用也算冲突）
bash hy2-panel-b.sh server ports free --count 10 [--min 10000] [--max 65000] [--proto udp|tcp|both] --json
# {"data":{"range":"10001-10010","start":10001,"end":10010,"count":10,"scanned_ms":19,
#   "skipped":[{"start":10000,"range":"10000-10009","blocked":[{"port":10000,"why":"..."}]}],
#   "methods":["ss -lun/-ltn","TCP+UDP bind (0.0.0.0 & [::])","/etc/hysteria/*.yaml listen 区间"]}}
# 找不到连续窗口 → CONFLICT/exit 5 + 建议（提高 --min / 减小 --count / 换 --min --max）

# 新增节点（写入 /etc/hysteria/<name>.yaml；复用面板 create_server_config，创建后不启停服务）
bash hy2-panel-b.sh server node create --name n1 --port 24443 --domain bing.com \
     [--obfs <密码>] [--bandwidth 100mbps:200mbps]
# 端口跳跃 / ECH / 拥塞控制 / 监听地址（全部有校验，非法 exit 2 且不写文件）
bash hy2-panel-b.sh server node create --name n2 --hop 30000-31000 --domain bing.com
# ⭐ 只填个数：在 --hop-base(默认 10000-65000，即默认在 10000 以上/五位数找) 里只读探测，
#    找连续 N 个全空闲端口（v4/v6 双栈、TCP+UDP 都要能 bind）
#    返回 data.hop_pick{range,skipped,scanned_ms}；找不到 → CONFLICT/exit 5 并给建议；与 --hop 互斥
bash hy2-panel-b.sh server node create --name n2b --hop-count 10 --domain bing.com [--hop-base 30000-31000]
bash hy2-panel-b.sh server node create --name n3 --port 24445 --domain bing.com --ech-mode own --ech-domain cloudflare.com
# ECH 三模式：off(默认) / own(hysteria ech 生成密钥，客户端用 configList) / public(还要求域名 DNS 里发布的 ech= 就是本节点这把)
bash hy2-panel-b.sh server node create --name n3b --port 24446 --domain bing.com \
     --ech-mode public --ech-domain your.domain.com
# 监听地址：省略 = 双栈 ":端口"；:: = "[::]:端口"；0.0.0.0 = 只 v4（实测 v2.12.3 接受 [::] 形态）
bash hy2-panel-b.sh server node create --name n3c --port 24447 --listen-host :: --domain bing.com
bash hy2-panel-b.sh server node create --name n4 --port 24446 --domain bing.com \
     --congestion bbr --bbr-profile aggressive
# 真证书：默认 auto = 续期目录(/home/web/certs、/root/.acme.sh、/etc/letsencrypt/live ...)用 link(符号链接直引，
# 续期自动跟随)，其它用 copy(副本 + “副本不跟随续期”警告)；做不到就让 link 失败，不静默降级
bash hy2-panel-b.sh server node create --name n5 --port 24447 --cert /home/web/certs/a_cert.pem --key /home/web/certs/a_key.pem
bash hy2-panel-b.sh server node create --name n6 --port 24448 --cert /path/a.crt --key /path/a.key --cert-mode copy

# 启停节点（hy2-cli 唯一支持的服务控制入口；单元: default → hysteria-server.service，其余 → hysteria-server@<名>）
bash hy2-panel-b.sh server node start   --name n1 --json    # 建完不会自动启动，要跑起来必须显式 start
bash hy2-panel-b.sh server node stop    --name n1 --json    # 幂等：本来没跑 → ok:true changed:false（不 disable）
bash hy2-panel-b.sh server node restart --name n1 --json
# ⭐ 成功判据**不是 systemctl 的返回码**：start/restart 之后轮询 is-active（0.5s×10s），
#    还要"稳得住"（ActiveState=active 且 SubState=running 且 MainPID≠0 持续 1.5s）才算成功。
#    为什么：端口被占时 hysteria 起来立刻 FATAL 退出，`systemctl enable --now` 之后第一次采样
#    读到的仍是 active —— 只看一次 is-active 会把"起来就死"报成成功（2026-12-05 server-a 实测）。
#    失败照样给内核 FATAL 原文（journalctl -u <unit> -n 20）+ final_state，code=START_FAILED/RESTART_FAILED。
# 返回: data{ok,code,action,name,unit,file,changed,previous_state,final_state,enabled,kernel_error,log_tail[]}
#   final_state=active/inactive/failed；enabled 用来区分「已停止」(enabled) 与「未启用」(disabled)

# 删除节点（幂等；先备份到 /tmp/hy2-node-del-bak 再删；default 节点拒绝）
bash hy2-panel-b.sh server node delete --name n1 --json     # remove 是 delete 的别名

# 配置校验（包装面板 validate_node_cfg；返回 {ok, errors[]}）
bash hy2-panel-b.sh server config validate --name n1 --json

# 中继 / 分流（只读，非 root 可跑；不回显密码，只给 auth_set / has_password 这类布尔）
bash hy2-panel-b.sh server relay list --json                  # relay.conf / relay-server.conf / client-relay.yaml / 单元状态
bash hy2-panel-b.sh server relay mapping list --json           # 映射明细: index/local/remote/proto/enabled + pending_apply
# 中继连不上先测一下"本机到服务端通不通"（在本机发探测包，不写文件、不改路由）
bash hy2-panel-b.sh server relay probe --host 1.2.3.4 --port 443 --json
bash hy2-panel-b.sh server relay probe --host 1.2.3.4 --port 443 --proto udp --json
#   TCP: 真建连接 → reachable:true (evidence=tcp_connect_ok)；超时/被拒/解析失败 → ok:false code=UNREACHABLE exit 1
#   UDP: **只能说"去程包已发出"**（evidence=udp_sent_only, reachable:null），
#        唯一负证据是对端 ICMP port unreachable (evidence=udp_icmp_unreachable, exit 1)。
#        别把 UDP 的 ok:true 当成"对端可达"—— UDP 不主动回包。
bash hy2-panel-b.sh server shunt show --name n1 --json         # 该节点 acl(inline/rules/file) + outbounds 结构

# 中继映射的增删与应用（需要 root；与面板菜单 2/3/6 是同一份实现）
bash hy2-panel-b.sh server relay mapping add --local 18080 --remote 127.0.0.1:22 --proto tcp --json
#   --local  = **客户端本机**监听（端口或 host:port，默认 127.0.0.1）
#   --remote = **从服务端看**的目标（最容易填错的就是这个：127.0.0.1 指服务端自己）
#   重复映射幂等 (added:false + exit 0)；同 local 指向别的 remote → CONFLICT/exit 5；
#   本地端口被占 → CONFLICT/exit 5（复用 pick_free_hop_range 的 ss + 真 bind 口径）；
#   写前备份 relay.conf 到 /tmp/hy2-relay-bak，备份失败拒绝写；只改文件、不重启
bash hy2-panel-b.sh server relay mapping remove --index 1 --json   # 或 --local 18080；越界/不存在 → exit 4
bash hy2-panel-b.sh server relay apply --json                       # 生成 client-relay.yaml + 写单元 + 重启 + 轮询 is-active
#   成功判据 = 轮询到 active 且 running 且 MainPID≠0 稳定 1.5s（与 node start 同一套）；
#   失败带内核 FATAL 原文并**自动回滚**上一份配置、回滚后也要确认 active；
#   relay.conf 0 条映射 → 终态是"已停止"（stopped:true, final_state:inactive，不是错误）

# 分流写入（需要 root；全部复用面板 shunt_*_core，与菜单是同一份实现）
bash hy2-panel-b.sh server shunt outbound add --name n1 --tag socks01 --type socks5 \
     --addr 127.0.0.1 --port 33934 [--user U --pass P] --json   # 写完不重启，applied:false
bash hy2-panel-b.sh server shunt outbound add --name n1 --tag web01 --type http \
     --addr 10.0.0.9 --port 8080 [--user U --pass P] --json
bash hy2-panel-b.sh server shunt rule add --name n1 --match domain|keyword|ip|regexp \
     --value netflix.example.com --outbound socks01 --json     # 重复规则幂等：added:false + exit 0
# 按用户分流：同一个节点、不同用户走不同出口（**需要内核 >= 2.14.0**）
#   写 acl.rules 的 `auth.id == "<用户名>"`；老 inline 节点会自动把老规则迁进 rules 的 legacy 块
#   （内核只允许 acl.file/inline/rules/rulesFile 四选一）。内核 <2.14.0 → UNSUPPORTED/exit 3：
#   实测 2.12.3 会把 acl.rules **静默忽略**（配置照常启动，但一条规则都不生效），所以硬闸拒绝写。
#   **server-a 现役内核已升到 2.14.0**（2026-12-07，备份 /usr/local/bin/hysteria-2.12.3.bak）→ server-a 上这条路
#   已真能生效；旧节点/新机器仍按 `hysteria version` 判，<2.14.0 照样拒绝写。
#   面板入口：1 服务端 → 5 分流管理 → 7 按用户分流出站
bash hy2-panel-b.sh server shunt rule add --name n1 --match user --value alice --outbound socks01 --json
#   --value 是 auth.userpass 里的用户名（区分大小写）；重复添加幂等 added:false；
#   出站不存在 → exit 4；acl.file/rulesFile 节点拒绝写 → exit 5；写完不重启（再跑 server shunt apply）
bash hy2-panel-b.sh server auth users list --name n1 --json    # 只读：列 auth.userpass 用户名（不含口令）
bash hy2-panel-b.sh server auth users list --json              # 不给 --name = 全部节点
bash hy2-panel-b.sh server nodes --json                        # 每节点带 auth{type,password_set,user_count,users[]}

bash hy2-panel-b.sh server shunt rule delete --name n1 (--index 2 | --value 'domain:a.example.com') --json
bash hy2-panel-b.sh server shunt apply --name n1 [--backup BAK] --json   # 校验+内核预检通过才重启; 轮询 is-active 确认 active,
                                                                  # 失败自动回滚到写前备份并再次确认 active
bash hy2-panel-b.sh server shunt clear --name n1 --yes-i-mean-it --json   # 清空 acl+outbounds（缺护栏参数 exit 2）

# 单节点导出（**只读**，不需要 root）：一份节点配置 → 四类客户端配置 + 分享链接
#   格式: hysteria(原生 yaml) | mihomo(proxies) | sing-box(outbounds JSON) | xray(整份配置, 协议名 hysteria) | share-url | all
#   凭据默认脱敏（auth/obfs 只显示前缀），--reveal 给完整；分享链接里必须完整 → warnings 标注"请勿公开"
bash hy2-panel-b.sh server node export --name n1 --format all --host 1.2.3.4 --reveal --json
#   端口跳跃: URI 用 mport=起-止 / mihomo 用 ports+hop-interval / sing-box 用 server_ports["起:止"]+hop_interval
#             xray 用 finalmask.quicParams.udpHop{ports,interval(秒,必填≥5)}
#   ECH 闸门: 只有能带 tls.ech 的客户端才给配置；实测 hysteria/mihomo/sing-box/xray 四家都支持
#   （谁支持、字段名、错误原文 → docs/ECH-GATE.md；xray 的全部坑 → docs/XRAY-HY2-EXPORT.md）
#   sni 取证书 SAN（不是 masquerade 域名）；自签/未知签发者 → insecure=true + pinSHA256

# 中继服务端（relay-server.conf）: show 只读 / set 写（备份 + 原子写 + 幂等，改完要 relay apply 才生效）
bash hy2-panel-b.sh server relay server show --json                  # 认证只回 auth_set，不回显明文
bash hy2-panel-b.sh server relay server set --from-node n1 --json    # 抄本机节点的 127.0.0.1:首端口 + auth + 证书 SAN
bash hy2-panel-b.sh server relay server set --addr 1.2.3.4:443 --auth 'pwd' --sni example.com --json

# 内核升级（**有退路**的那条路：备份 → 校验 → 预检 → 替换 → 重启 → 验证 → 失败自动回退）
bash hy2-panel-b.sh server upgrade --dry-run --json            # 只读预演：当前版本 / 目标版本 / 可升级 / 会重启哪些单元 / 断流预估
bash hy2-panel-b.sh server upgrade --to latest --json          # 升到最新：下载 → sha256 校验 → 每份节点 yaml 预检 → 原子替换
                                                        # → 逐个重启 active 单元 → 每个验证(is-active 稳 1.5s + 端口在听)
                                                        # 任一步失败: 换回备份二进制 + 重启全部受影响单元 + 复核
bash hy2-panel-b.sh server upgrade --to 2.14.0 --reinstall --json   # 同版本强制重装（不加 --reinstall 且产物 sha256 相同 → NOOP，不重启）
bash hy2-panel-b.sh server upgrade --to 2.12.3 --allow-downgrade --json   # 降级必须显式
bash hy2-panel-b.sh server upgrade --from-file /root/hysteria-linux-amd64 --sha256 <hex> --json   # 离线/内网镜像
#   终态五态 data.code: OK / NOOP / PREFLIGHT_FAILED(生产未动) / ROLLED_BACK(已回退并复核) / ROLLBACK_FAILED(要人工)
#   备份: /tmp/hy2-kernel-backup/<UTC>-<旧版本>/{hysteria-<旧版本>, restore.sh}
#   ★ 绝不自动升级；面板 4→1 那条交互菜单仍在（人用），它不备份不回退
```

写命令（create / delete / start / stop / restart / validate / shunt 写 / relay mapping|apply）**需要 root**，非 root 返回 `exit 6`；
客户端命令（`hy2-cli client *`）与**整机**服务启停（`hy2-cli service start|stop|restart`）仍是 `UNSUPPORTED` ——
服务控制只在**节点**粒度暴露（`server node start|stop|restart --name N`），因为这些操作只对
`/etc/hysteria/<名>.yaml` + 对应单元这一对东西有意义，不会把整机其它节点一起停掉。

### 中继客户端配置：必须抄全 obfs / ECH / 端口跳跃（v2.1.7 修的真伤）

面板的「生成客户端中继配置」（`relay_gen_config`，菜单 客户端→9→4）以前只写
`server / auth / tls.sni / tls.insecure`，**漏了 obfs、ECH 和端口跳跃区间**。后果是决定性的：
服务端开了 salamander 时客户端根本解不出包，真机表现就是
`FATAL failed to initialize client {"error": "connect error: timeout: no recent network activity"}`
（同一台机器、同一份节点，只把生成的配置换成带 obfs 的就 `connected to server` —— server-a 真机实测）。

现在中继配置从**目标节点自己的 yaml** 抄全三样：
`obfs{type,salamander.password}`、`ech.keyPath` → pem 里的 `ECH CONFIGS`（写成客户端 `tls.ech`）、
`listen` 的 `起-止` 区间（写成 `server: host:起-止` + `transport.udp.hopInterval`）。
目标节点怎么认：`relay-server.conf` 的 `RS_NODE`（面板"从本机节点导入"会写）→ 认证密码匹配 →
本机地址+端口匹配；认不到（连的是外部服务端）就只写 server/auth/tls，不瞎抄。

另外 `relay_start`（菜单 6）现在与 `hy2-cli server relay apply` 是**同一个状态机**：
按当前 `relay.conf`/`relay-server.conf` 重新生成、**先备份**再覆盖 `client-relay.yaml`、
写单元、重启并轮询确认 active，失败自动回滚。想保留手改就用菜单 4（`relay_gen_config --no-overwrite`，不重启）。`capabilities` 里会给出 `entrypoints`、每条能力的
`supported` 与 `isolated:false`（HY2 没有来源概念）。分流写命令（`server.shunt.outbound.add` /
`rule.add` / `rule.delete` / `apply` / `clear`）在 `capabilities` 中如实标 `supported:true`；
**写前一律备份到 `/tmp/hy2-shunt-bak/<节点>-<时间戳>.yaml`，备份失败就拒绝写**；口令只回
`has_user`/`has_pass`。**出站名只允许 ASCII 字母/数字/下划线**（hysteria 的 ACL 解析器
不认 `-` `.` `@` `:` 等字符，写进去节点会 FATAL 起不来）：非法名直接 `INVALID_ARGUMENT`/exit 2
且不写文件。`apply` 不再用 `systemctl restart` 的返回码判成功——重启后必须轮询到 `active`，
否则自动回滚到写前备份并再次确认 `active`（`code=ROLLED_BACK` / `ROLLBACK_FAILED`，均 exit 1）。中继的映射增删与应用（`server.relay.mapping.add` / `mapping.remove` / `apply`）在 `capabilities` 里如实标
`supported:true`（`since:8`），旧的 `server.relay.add` / `server.relay.remove` 键保留为
`deprecated` + `alias_of`；**中继服务端（`relay-server.conf`）的写入仍只在面板菜单 5**（本版没有对应 hy2-cli 命令）。

> 每个功能到底有没有实现、怎么用、有什么坑：见 **[`docs/FEATURES.zh.md`](docs/FEATURES.zh.md)**
> （逐项标注 `文件:行号`，可用 `bash docs/check-features.sh` 自校验）。

## 其他脚本

- `fast-hy2.sh`：快速安装（不装面板）。
- `log.sh` / `unlog.sh`：给服务端加日志（systemd drop-in + 日志清理 cron）/ 撤销这套配置
  （幂等；不删历史日志）。
- `hy2-panel.sh`：legacy 面板，见上表。

## 卸载前必读

面板「系统与内核 / 卸载」会**删除 `/etc/hysteria` 整目录**——包括所有节点配置、
**自签证书与私钥**、ECH 密钥，以及 `/root/catmi/hy2` 下的导出产物。证书删掉后无法恢复，
客户端需要重新导入。卸载前请先手工备份：

```bash
tar -czf /root/hy2-uninstall-backup.tar.gz /etc/hysteria /root/catmi/hy2
```

手工删除时也请注意：只删 `hysteria-server@<name>.service` 对应的
`/etc/hysteria/<name>.yaml` 与 `server-<name>.crt/.key` 是"删一个节点"，
而 `rm -rf /etc/hysteria` 是"删掉全部节点和证书"。

## 服务管理（手工）

```bash
systemctl status  hysteria-server.service          # default 节点
systemctl restart hysteria-server.service          # 改完 /etc/hysteria/config.yaml 后
journalctl -u hysteria-server.service --no-pager   # 服务端日志
systemctl restart hysteria-server@<name>.service   # 多节点中的某个节点
```

## 目录约定（生产机不要改）

- 节点配置：`/etc/hysteria/config.yaml`（default）+ `/etc/hysteria/<name>.yaml`
- 单元：`hysteria-server.service` / 安装包提供的 `hysteria-server@.service` 模板实例
- 程序+数据：`/root/catmi/hy2/`（面板/hy2-cli/导出产物 `nodes/<name>/{client.yaml,share.txt}`、带宽默认值 `bw.env`、客户端数据 `client/{current.yaml,nodes/}`），目录 0700、含密文件 0600
- 旧路径兼容：`/opt/hy2-panel`、`/root/catmi/hy2_client` 安装时迁移并留软链指向新目录
- 快捷方式：`/usr/local/bin/catmihy2` 软链 -> `/root/catmi/hy2/hy2-panel-b.sh`

> 这些路径被 systemd 单元、快捷方式、卸载流程共同约定；不要为了"目录好看"把脚本或节点
> 配置搬进 `src/`（`src/` 目前只是占位说明，见 `src/README.md`）。

# hysteria2-core 功能说明书（中文大白话版）

> **这份文档是怎么来的**：每一项都对着仓库**当前代码**逐行核对，并标注 `文件:行号`。
> README 是简介；**哪个功能到底有没有、怎么用、会踩什么坑，以本文为准**。
> 行号对应当前分支 `pcc/2.1-min-fixes`；若代码改动，请用文末的自校验脚本重新核对。
>
> 状态只有三种：**✅ 已实现**（有代码证据） / **🟡 部分实现**（有坑或只做了半边） / **❌ 不存在**（别找了，或者 README 之外没人实现）。

---

## 0. 30 秒读懂：这个项目到底是什么

一句话：**一台机器同时能当「Hysteria 2 服务端」和「Hysteria 2 客户端」，用菜单管起来。**

- **服务端** = 这台机器上开监听端口，别人连进来，由它替你出网。一个节点 = 一份 `/etc/hysteria/<名字>.yaml` + 一个 systemd 服务。
- **客户端** = 这台机器自己连别人（或连自己）的 HY2 服务端，在本机开一个 SOCKS5 端口（默认 `26542`）和一个 HTTP 代理端口（默认 `26543`），你本机的浏览器/软件走这个端口出网。
- **中转** = 「客户端」的一个子能力：在本机开端口，把流量经隧道送到**服务器那边**的某个地址去。你之前问的"中转"就是这个（见 [§3.14](#314-中转客户端的-tcpforwarding--udpforwarding)）。
- **分流** = 「服务端」的一个子能力：让不同网站走不同的出口（直连 / 拒绝 / 走某个 SOCKS5 或 HTTP 代理），见 [§3.16](#316-分流acl--outbounds)。
- **hy2-panel-b.sh** = 给 PCC/脚本用的命令行外壳，输出单行 JSON，不弹菜单。

目录约定（**生产机别改**）：

| 东西 | 路径 |
|---|---|
| 默认节点配置 | `/etc/hysteria/config.yaml` |
| 其它节点配置 | `/etc/hysteria/<名字>.yaml` |
| 自签证书（默认节点 / 各节点） | `/etc/hysteria/server.crt` `/etc/hysteria/server.key`、`/etc/hysteria/server-<名>.crt/.key` |
| 导出给客户端的产物 | `/root/catmi/hy2/nodes/<名>/{client.yaml,share.txt}` |
| 带宽默认值 | `/root/catmi/hy2/bw.env` |
| 客户端（本机作客户端） | `/root/catmi/hy2_client/{current.yaml,nodes/<名>.yaml}` |
| 中继 | `/root/catmi/hy2/{relay.conf,relay-server.conf,client-relay.yaml}` |
| 快捷方式 | `/usr/local/bin/catmihy2`（透传参数：`catmihy2 server` / `catmihy2 client`） |

---

## 1. 总表：能力 → 状态 → 一句话

| # | 能力 | 状态 | 一句话解释 | 代码证据 |
|---|---|---|---|---|
| 3.1 | 监听端口 | ✅ 已实现 | 服务端 `listen: ":端口"`（双栈），新装随机挑一个没被占的；`--listen-host` 可改绑 `[::]`/`0.0.0.0`/具体地址 | `hy2-panel-b.sh:195, 1640-1652` |
| 3.2 | 端口跳跃（port hopping） | ✅ 已实现（**`--hop-count N` 自动找空闲区间；本次补 `hy2-cli server ports free` 只读探测、默认 base 改 10000 以上、修 v4 占用漏判**） | 一次开 N 个 UDP 端口，客户端在区间里来回跳，抗封锁；不用再自己填起止 | `hy2-panel-b.sh:900-1100(校验/探测), 1245(交互), 1650-1662(listen)` + `hy2-panel-b.sh server ports free` |
| 3.3 | `obfs` / salamander | ✅ 已实现 | 给流量套一层，让包看起来不像 HY2（只是混淆、不加密） | `hy2-panel-b.sh:998, 1387-1391, 1452, 1706` |
| 3.4 | `ECH`（加密 SNI） | ✅ 已实现（三模式 `--ech-mode off\|own\|public`；本次核实**一条命令即可生成、`--public-name` 必填**，PCC 默认 `own` 的依据） | 把内层 SNI 加密，middlebox 只看到外层幌子域名；内核/面板默认 `off`，但 own 可由内核现生成；需内核 ≥2.12.3；hysteria/sing-box 用 `tls.ech`、mihomo 用 `ech-opts.config`、xray 用 `tlsSettings.echConfigList`；**ECH 不是访问控制**（不配的客户端照样连，只是 SNI 明文） | `hy2-panel-b.sh:1105-1191, 1277, 1663, 1883-1888`, `hysteria ech --help` |
| 3.5 | SNI 派生 | ✅ 已实现 | 客户端 SNI 自动取证书里的域名；取不到才用伪装域名 | `hy2-panel-b.sh:254, 1439-1441, 1582-1586` |
| 3.6 | `pinSHA256` / `insecure` | ✅ 已实现 | 自签证书时锁死证书指纹，防中间人；真证书则正常校验证书链 | `hy2-panel-b.sh:1632, 1701, 2486, 1444` |
| 3.7 | 带宽 `up/down` 与 Brutal | ✅ 已实现 | 填了带宽就走 Brutal（按设定速率硬发），不填就走 BBR | `hy2-panel-b.sh:1091-1131, 1132-1163, 1190-1218, 1164-1185` |
| 3.8 | `congestion`（bbr/reno/profile） | ✅ 已实现（**本次修正字段名**） | 选拥塞控制算法；`profile` 原来是死字段，已改为内核认的 `bbrProfile` | `hy2-panel-b.sh:1180, 1215` |
| 3.9 | `disableLossCompensation` | ✅ 已实现 | 关掉 Brutal 的"丢包时偷偷多发"补偿 | `hy2-panel-b.sh:1174, 1206` |
| 3.10 | `ignoreClientBandwidth` | ✅ 已实现（服务端专属） | 服务端不理客户端报的带宽，自己说了算 | `hy2-panel-b.sh:1619-1647` |
| 3.11 | Chrome Parrot | ✅ 已实现（客户端专属） | 让 QUIC 握手看起来像 Chrome 浏览器，默认开 | `hy2-panel-b.sh:1183, 3842-3877, 1064-1075, 1794` |
| 3.12 | QUIC 参数 | 🟡 部分实现 | 窗口/超时是**写死的**，没有菜单也没有 hy2-cli 参数 | `hy2-panel-b.sh:1808-1860` |
| 3.13 | `masquerade` 伪装反代 | ✅ 已实现 | 有人用浏览器打开你的域名，就把某个真网站原样反代给他看 | `hy2-panel-b.sh:1808-1860, 1650-1660` |
| 3.14 | **中转** `tcpForwarding`/`udpForwarding` | ✅ 已实现（客户端方向）· 🆕 可在 Web/hy2-cli 里增删与应用 | 本机开端口 → 经隧道 → 服务器网络里的某个地址 | `hy2-panel-b.sh:3637-3744, 4165-4618`、`hy2-panel-b.sh:2642-2725` |
| 3.15 | `relay_*`（中继服务端/客户端/单元） | ✅ 已实现 | 中继的"配置文件 + 生成 + systemd 单元 + 启停"一整套 | `hy2-panel-b.sh:3112-3364` |
| 3.16 | 分流 `acl` + `outbounds` | ✅ 已实现（只写 legacy inline 语法） | 按规则把流量分给 direct/reject/socks5/http 出站 | `hy2-panel-b.sh:4943-5085` |
| 3.17 | 多节点 `hysteria-server@<名>` | ✅ 已实现 | 一台机器开多个入口，各一份配置一张证书 | `hy2-panel-b.sh:2360-2529, 1992-1937` |
| 3.18 | 客户端面板 | ✅ 已实现 | 导入链接/切节点/改本地端口/健康检查/换内核 | `hy2-panel-b.sh:3699-3881` |
| 3.19 | 日志注入与清理 | ✅ 已实现 | 把服务端日志落到文件并按天裁剪（`log.sh`/`unlog.sh`） | `log.sh:log()`, unlog.sh:1-177` |
| 3.20 | hy2-cli（PCC 调用入口） | ✅ 已实现 | 版本/状态/能力/节点增删校验 + 中继/分流只读 + `server firewall`、`--hop-count`/`--listen-host`/`--ech-mode`、`server nodes` 带 ECH configList / **`hop{}`** / IPv6 QUIC 风险 + **本次新增 `server ports free`（只读连续空闲端口探测）** | `hy2-panel-b.sh` 全文 |
| 3.22 | 节点启停 + 中继连通性 | ✅ 已实现（本次） | `hy2-cli server node start\|stop\|restart`（轮询确认真的 active，失败带内核 FATAL）与 `hy2-cli server relay probe`（本机测可达性，UDP 诚实标注） | `hy2-panel-b.sh` / `hy2-panel-b.sh node_ctl_core` |
| 3.21 | 端口跳跃 × 防火墙 | ✅ 已核实（本次） | 内核**只放行到首端口**这件事不用你做；宿主防火墙也只需首端口，但**云安全组要整段** → 见 §3.2.1 | `hy2-panel-b.sh:1662`(旧注释) + 真机 nft 表 `hysteria_<hash>` |
| 3.23 | **端口放行 / 撤销放行（写）** | ✅ 已实现（本次，真机 server-a 验证） | `hy2-cli server firewall allow\|deny --port P` 真的替你写 ufw/nft/iptables 规则（带 `pcc-auto-<port>` 标记，只删自己的）→ 见 §3.23 | `hy2-panel-b.sh` `_cli_cmd_server_firewall_op` + server-a 实测 `ufw status` 前后差异 |
| 3.29 | **内核升级（写，带自动回退）** | ✅ 已实现（本次，真机 server-a 演练） | `hy2-cli server upgrade --to latest\|版本` 一条命令做完「备份→校验 sha256→配置预检→原子替换→重启→验证」，失败自动回退旧版本并复核 → 见 §3.29 | `hy2-panel-b.sh:_hy2cli_upgrade_run()` + server-a 三次演练记录 |
| 3.22 | 多 IPv6 的 QUIC 源地址问题 | ✅ 已核实（本次，真机复现 + 排除） | 裸 UDP 服务会"回包源地址 ≠ 你连的地址"，HY2 不会（quic-go 用 IPV6_PKTINFO 保住源地址）→ 见 §3.1.1 | `hy2-panel-b.sh` `server nodes` 的 `ipv6.quic_risk` |

---

## 2. 最值得先用的 3 个功能（给你的一句话建议）

1. **先摸中继（§3.14）**——这是你问的那个"中转"。用一台能连服务器的客户端机器，就能把「服务器能看到、你本地看不到」的端口（比如服务器上的 `127.0.0.1:8080`、内网的 `10.0.0.6:6600`）搬到本地来用。入口在 **`2 客户端 → 9 中继管理`**，做完 5 步就能跑。
2. **再摸分流（§3.16）**——想让"国内 IP 直连、Netflix 走另一个代理"就用它。入口在 **`1 服务端 → 5 分流管理`**。**菜单里改完会重启该节点（断几秒）；菜单与 hy2-cli 写操作都会先备份到 `/tmp/hy2-shunt-bak`，hy2-cli 还能"先加规则、最后跑一次 apply"。**
3. **端口跳跃（§3.2）**——如果你的端口经常被墙，这是最便宜的续命手段。交互菜单里装节点时顺手选；PCC / 脚本可以用 `hy2-panel-b.sh server node create --hop 30000-31000` 开（**这条以前开不了，本次已补齐**）。

---

## 3. 逐项详解

### 3.1 监听端口

- **是什么**：服务端在这台机器的哪个 UDP 端口等别人连。写在节点 yaml 的 `listen: ":端口"`（`hy2-panel-b.sh:1640-1652`）。
- **什么时候用**：必填，没得选。不填端口时面板会用 `generate_port` 随机挑一个 10000-20000 之间、`ss` 显示没被占用的端口（`hy2-panel-b.sh:195-224`，生成后还会再问你要不要自定义）。
- **怎么填**：`1 服务端 → 1 多节点管理 → 2 新增节点`，或整机重装时的安装流程，或 `hy2-panel-b.sh server node create --port`。
- **监听地址（⭐ 本次新增）**：`--listen-host <地址>` 可以不写、`::`、`0.0.0.0` 或具体 IPv4/IPv6。
  - 不写 = `listen: ":32111"`，内核绑 **v4+v6 双栈**（`ss` 里显示 `*:32111`）。
  - `--listen-host ::` = `listen: "[::]:32112"`（`ss` 里显示 `[::]:32112`）。**真机验证**：v2.12.3 接受，启动日志 `server up and running {"listen": "[::]:32112"}`。
  - `--listen-host 0.0.0.0` = 只绑 v4。
  - 端口/区间解析统一走新助手 `listen_portspec`（`hy2-panel-b.sh:listen_portspec()` 附近：去引号/空格后取最后一个 `:` 之后），`:端口`、`[::]:端口`、`0.0.0.0:端口`、`127.0.0.1:端口` 都能正确取到端口，所以改监听地址**不影响**客户端导出里的端口。真机验证：`0.0.0.0:32171` / `127.0.0.1:32173` / `[::]:32174` 三种都能 `server up and running`，`ss` 显示的绑定地址也确实不同（`0.0.0.0:32171` 只 v4、`[::]:32174` 只 v6）。
- **风险**：换端口 = 所有客户端都要重新导入；云厂商安全组/防火墙要**同时**放行 UDP（HY2 走 QUIC/UDP，不是 TCP）。

#### 3.1.1 多 IPv6 机器的 QUIC 源地址问题（本次真机复现 + 给 HY2 定性）

**现象**（用户以前在别的内核上踩过，最迷惑的地方）：同一台机器 **TCP 系代理正常、`ping6` 通，只有 Hysteria2 / TUIC 这类 QUIC 连不上**，客户端报 `timeout: no recent network activity`（握手超时）。

**根因（操作系统行为，不是 hysteria 配置问题）**：机器上有多个全局 IPv6 时（HE 隧道、临时地址、`warp` 之类），服务端监听 `[::]` 或 `:端口` 只决定"收哪个地址的包"；**回包的源地址由内核按路由挑**——默认挑"默认路由那条链路的第一个地址"，跟你客户端拨号的目标地址经常不是同一个。客户端（QUIC 栈）把"回包源地址 ≠ 我连的地址"的包直接丢掉 → 表现就是握手超时。

**本次在 server-a（VPS + HE 隧道，7 个全局 v6）上的实测**：

```
ip -6 route show default
  default via 2001:db8::1 dev he-ipv6 metric 1024 onlink pref medium     # 没有 src
ip -6 addr show scope global      # he-ipv6 上有 6 个全局 v6 + warp 1 个 = 7 个
ip -6 route get 2001:4860:4860::8888
  2001:4860:4860::8888 from :: via 2001:db8::1 dev he-ipv6 src 2001:db8::20
```

1. **裸 UDP 服务会坏**（用 python 绑 `[::]:32212` 复现，和 hysteria 的监听形态一致）：
   从开发机（`2001:db8::10` 中国移动）分别发给 server-a 的 `2001:db8::20`（内核选中的那个 src）和 `2001:db8::2`（另一个全局 v6）：
   ```
   target=[2001:db8::20]:32212  reply from=[2001:db8::20]:32212   ← 一致，通
   target=[2001:db8::2]:32212        reply from=[2001:db8::20]:32212   ← 源地址不符
   ```
   也就是说：**目标 `2001:db8::2`，回来的包却标着 `2001:db8::20`** —— QUIC 客户端会丢，TCP 不会（TCP 连接的本地地址就是握手时的目标地址，不重新选源）。
2. **HY2 不受影响（这是关键结论）**：同一台机器、同一个 HE 隧道，用真实 hysteria 客户端从开发机连 `[2001:db8::2]:32212`（非内核默认 src 的地址）→ `connected to server`，`curl` 拿到出口 IP。原因在二进制里能直接看到：`github.com/apernet/quic-go.(*oobConn).ReadMsgUDP` / `OOBCapablePacketConn` + 日志字符串 `Activating reading of packet info for IPv4 and IPv6.` —— hysteria 的 QUIC 传输读 `IPV6_PKTINFO`，**回包源地址 = 客户端拨号的目标地址**，不再让内核瞎挑。
   （同机再用设置了 `IPV6_PKTINFO` 的 python 回包做对照：`target=::2` 时 `reply from=::2`，机制吻合。）
3. **所以**：`ping6 通但 QUIC 超时` 在 HY2 上**不是**源地址问题；先按 §3.2.1 查防火墙，再查 SNI/证书。

**PCC 怎么展示**：`hy2-cli server nodes` 每个节点新增 `ipv6{...}`：

| 字段 | 含义 |
|---|---|
| `addr_v6_effective` | 该节点对外用的 v6；**多个全局 v6 且监听 `[::]`/双栈时为 `null`**（不瞎猜） |
| `kernel_src_v6` | `ip -6 route get <公网 v6>` 得到的、内核实际会用的回包源地址 |
| `safe_v6_addr` | 唯一"闭着眼也不会踩坑"的 v6（= `kernel_src_v6`） |
| `os_src_mismatch` | OS 层面是否存在"目标 ≠ 内核 src"（多 v6 机器上通常 `true`） |
| `oob_src_preserved` / `hysteria_version` | HY2 是否具备源地址保留能力（≥2.12.3 实测 `true`） |
| `quic_risk` | `ok` / `os_src_mismatch_mitigated`（OS 有错配但 HY2 已适配）/ `src_mismatch` / `no_v6_route` / `unknown` |
| `quic_risk_note` / `fix_hint` | 中文说明 + **只给建议命令文本**，hy2-cli 绝不执行 |
| `globals` / `globals_detail` | 本机全局 v6 清单（带 dev 名/前缀） |

建议的节点卡片角标：`仅 v4`（`listen_host_kind=v4`）/ `双栈`（`dual`）/ `v6 可达`（`v6`）+（`os_src_mismatch=true` 时）一个黄色小字"多 v6：仅 <safe_v6_addr> 最稳"，`quic_risk` 为 `no_v6_route` 时直接红字"无 v6 出口"。

**修法（用户自己确认后执行，hy2-cli 只给文本）**：
```
ip -6 route replace default via <GW> dev <DEV> src <你要固定的那个 v6>
```
持久化三选一：`systemd-networkd` 的 `.network` 里 `[Route] GatewayOnLink=yes Source=<addr>`、`/etc/network/interfaces` 的 `post-up ip -6 route replace ...`、或自建 unit `RemainAfterExit=yes` 跑同一条命令。**回滚**：`ip -6 route replace default via <GW> dev <DEV>`（去掉 `src`），或恢复对应配置文件后 `systemctl restart systemd-networkd`/`ifup`。
注意副作用：把 src 固定成某一个地址后，**其它 v6 地址就不再被用作回包源**，如果你的业务依赖"哪个地址进、哪个地址出"，这个改法会改变行为。

### 3.2 端口跳跃（port hopping）

- **是什么**：服务端不只监听一个 UDP 端口，而是监听一整段（如 `30000-31000`），内核启动时自己下 `nftables`/`iptables` 规则把整段端口重定向到第一个端口；客户端在这些端口之间定时切换，每次重连换一个口。**写进 yaml 的样子**是 `listen: ":30000-31000"`。
- **解决什么问题**：单端口容易被 QoS/封锁打点，跳跃让封锁方很难持续命中，换端口不用改配置。
- **什么时候用**：端口经常被墙、UDP 被限速；**别用**在云厂商安全组上限很严的机器上（整段要放行）、或端口跨度开得过大（几万个端口 = 上万条防火墙规则）。
- **参数怎么填**：
  - 范围格式 `起始-结束`，要求 `1024 ≤ 起始 ≤ 结束 ≤ 65535`（校验唯一实现在 `hop_validate_range`，`hy2-panel-b.sh:hop_validate_range()`）；
  - **起始端口就是主监听端口**（`hy2-panel-b.sh:1640-1652` 里 `listen` 用它拼），别人首要连的是它；
  - 默认建议 `30000-31000`；跨度 >10000 只警告（交互菜单）/ 直接拒绝（hy2-cli `--hop`，exit 2）。
- **⭐ 只填个数：`--hop-count N`（本次新增，用户原话"我填 10，它自己找一万到一万零十那种"）**：
  - 交互菜单里现在**直接输一个数字**就是"要几个端口"：`跳跃范围 (默认: 30000-31000; 也可只填个数如 10 = 在 10000 以上自动找连续 10 个空闲端口)`；
  - hy2-cli：`hy2-panel-b.sh server node create --hop-count 10 [--hop-base 10000-65000] [--port P]`；
  - **基准默认 `10000-65000`（本次改，与用户"五位数以上"一致）**；想锁定旧区间仍可 `--hop-base 30000-31000`；
  - **⭐ 只看不建：`hy2-panel-b.sh server ports free --count 10 [--min 10000] [--max 65000] [--proto udp|tcp|both]`（本次新增，只读、非 root 可跑）**——PCC「填个数 → 自动挑选」按钮就是调它；**复用同一个 `pick_free_hop_range`，hy2-cli 不另写探测逻辑**；
  - 探测唯一实现是面板的 `pick_free_hop_range`，**只读**，不 bind 常驻、不写文件、不碰防火墙。判定口径与面板既有实现一致：
    ① `ss -lun/-ltn` 已监听端口（`generate_port` 的口径，`--proto` 只取对应半边）；
    ② 别的节点 yaml 里的 `listen` **整个区间**（内核会把整段 REDIRECT 走，不只是首端口）；
    ③ 对每个候选端口做 **TCP/UDP bind**（`0.0.0.0` + `[::]`，与 `_shunt_preflight_candidate` 里 `port_free` 同思路）。**本次修了一个真 bug**：原实现"`bind(::, v6only=0)` 成功就算空闲"在 Linux 上漏判——实测当别的进程占着 `0.0.0.0:p` 时，`bind(::)` **仍然成功**；现在 v4/v6 两族**都**要 bind 成功才算空闲（否则"手动填端口各种冲突"会重现）；
  - 基准区间只是**扫描窗口**，不再套用最终 hop range 的"跨度 ≤10000"上限（否则 `10000-65000` 这种窗口直接被拒）；选出来的区间仍按 strict 规则校验；
  - 扫描有时间预算（默认 3s，`HY2_HOP_SCAN_BUDGET` 可调）和候选上限 500；
  - **返回**：hy2-cli `server ports free` → `data = {range:"10000-10009", start, end, count, scanned_ms, skipped[], skipped_count, methods[], proto, base, candidates_scanned, probed_ports, other_node_ranges[]}`；建节点的 `--hop-count` → `data.hop_pick`（同一份 payload）；
  - **失败**：`CONFLICT` / exit 5 + 建议文本（`换基准区间 --hop-base 起始-结束` / `提高 --min` / `减小 N`）；给了 `--port` 时只试"从该端口起连续 N 个"，被占就 exit 5 并建议换端口；`--count 0/101`、`--proto` 非 `udp|tcp|both`、`--min<1024`、`--min>--max` 一律 `INVALID_ARGUMENT`/exit 2；
  - **互斥**：`--hop` 与 `--hop-count` 同时给 → exit 2；`--hop-base` 只能配 `--hop-count`。
  - 真机证据（server-a）：旧证据 `/tmp/hy2-v6/hopcount-result.txt`（`--hop-count 10` → `30000-30009`）；本次新证据见 `/tmp/fix-ports/`（默认 base 换成 `10000-65000` 后 `server ports free --count 10 --min 10000` 真跑、占用某端口后被跳过、`--count 0/101` → exit 2）。
- **三道防呆**（都在 `ask_port_hopping` 里，`hy2-panel-b.sh:ask_port_hopping()`）：① 与 `ss` 里已监听的 UDP 端口冲突 → 拒绝；② `iptables -t nat -S PREROUTING` 里已有该段 dport 规则 → 拒绝；③ **本次补上 nft 检测**——内核在 nft 可用时**根本不写 iptables**，而是自建 `table ip|ip6 hysteria_<hash>`（真机证据见 §3.2.1），旧代码只查 iptables 会漏判；④ 没有 `nft`/`iptables` 时警告"内核配不了转发"。
- **菜单**：`4 系统与内核 → 3 整机初始化/重装`（会问）或 `1 服务端 → 1 多节点管理 → 2 新增节点`（会问）。**没有独立开关菜单**，建节点时顺手选。
- **hy2-cli**：✅ `--hop 30000-31000`（自己填）或 `--hop-count N`（只填个数，自动找）、`--hop-base`。校验在 hy2-cli 与面板 `hop_validate_range` 两处（同一套规则）。真机实测：v2.12.3 接受 `listen: ":35100-35110"` 与自动挑出的 `:32200-32205`，均打印 `server up and running`。
- **客户端侧三种写法**（都会自动生成，不用你手写）：
  - mihomo/Clash：`ports: 30000-31000` + `hop-interval: 10`；
  - 官方内核：`transport.udp.hopInterval: 30s`（`hy2-panel-b.sh:1834+` 的导出逻辑里）；
  - 分享链接：末尾 `&mport=30000-31000`。
- **风险**：① 防火墙后端缺失 → 内核起不来或只有首端口可用（客户端连其它端口全失败）；② **安全组只放行首端口 → 跳跃等于没开**（宿主防火墙不同，见 §3.2.1）；③ 跳跃开着时，客户端写的 `hopInterval` 是**固定 30s**，不支持 `minHopInterval/maxHopInterval` 随机区间；④ 关掉跳跃后内核会自动清理自己建的 nft 表，但被 `kill -9` 可能残留（`nft list ruleset | grep hysteria_` 能查）。

#### 3.2.1 端口跳跃 × 防火墙：到底谁在放行？（本次代码 + 真机核实）

**一句话**：**面板一行防火墙规则都不写**；端口跳跃的转发规则是 **hysteria 内核自己**在启动时下的；而"端口对公网是否可达"取决于**你机器上已有的 ufw/nftables/iptables/云安全组**，面板既不识别也不代劳。

**1）面板代码里有没有 `fw_*` / nft / iptables 下发？——没有。**
`grep -nE "nft |iptables|fw_" hy2-panel-b.sh` 的全部命中只有三类：
- `hy2-panel-b.sh:1193-1250`（`ask_port_hopping`）：**只读预检**，`iptables -t nat -S PREROUTING | grep dport`、`nft list ruleset | grep ...` 用来**防冲突**，不下发；
- `hy2-panel-b.sh:1662` 注释与提示文本（"由 hysteria 内核自动配置防火墙"）；
- `hy2-panel-b.sh:4627+`（`_shunt_preflight_candidate`）里用 `grep -aq "nft \[\|Netlink\|operation not permitted"` 判断预检日志里的权限问题。
→ 面板**没有** `fw_*` 函数、**没有** `ufw allow`、**没有** `nft add rule`、**也不识别** `nftables-ufw-panel.service` 这类自定义单元。放行要你自己做（或用你机器上那套 catSafety 脚本）。

**2）内核用哪一套？怎么选？区间怎么放？**
真机（v2.12.3）`nft list ruleset` 直接看到内核自建的表，一个节点两张（v4/v6 各一）：
```
table ip hysteria_99639d27 {
    chain prerouting { type nat hook prerouting priority dstnat; policy accept;
        fib daddr type local udp dport 32201-32205 redirect to :32200 }
    chain output     { type nat hook output     priority dstnat; policy accept;
        fib daddr type local udp dport 32201-32205 redirect to :32200 }
}
table ip6 hysteria_89127436 { ... 同上 ... }
```
- 后端选择：**有 nft 就用 nft（自建 `table ip/ip6 hysteria_<hash>`）**，没有 nft 才退回 iptables（二进制里同时有 `iptables` / `--to-destination` 字符串）。
- 放行方式：**区间语法一条规则**（`udp dport 32201-32205 redirect to :32200`），**不是逐条**；而且**只写 `起始+1 ~ 结束`**，首端口本身就是监听口，不需要重定向。
- 关键点：这些是 **nat/prerouting（dstnat）** 规则，**hook 在 filter/INPUT 之前** —— 这正是下面第 3 点的根据。

**3）宿主防火墙到底要不要放行整段？——不需要，只要首端口。**
真机 A/B（同机、同证书、同内核，客户端在开发机）：
- `pcc22` 节点监听 `32200-32205`，ufw **只放行 32200/udp**（`ufw status` 里没有 32203），客户端连 **32203** → `connected to server`，`curl` 拿到出口 IP → **靠 REDIRECT 就通了**（因为 nat 先把 dport 改写成 32200，filter 只看到 32200）。
- 对照：`32121`（ufw 未放行、也没有跳跃）→ `FATAL failed to initialize client {"error": "connect error: timeout: no recent network activity"}`。
→ **宿主侧（ufw/nft/iptables INPUT）只需放行区间首端口**；**云安全组/NAT 网关在主机之外，看不到 REDIRECT，必须放行整段 UDP**（否则客户端跳到第 2 个端口就被云防火墙丢了，症状与 §3.1.1 的源地址问题一模一样：握手超时）。

**4）诊断口径（`hy2-cli server firewall`，只读）**
`hy2-panel-b.sh server firewall --json` 输出：
```
{"backend":"ufw|nftables|iptables|none|multiple",
 "installed":{"ufw":true,"nftables":true,"iptables":true,"firewalld":false},
 "active":{"ufw":true,"nftables":true},
 "units":{"ufw":{"active":"active","enabled":"enabled"},
          "nftables":{...},"nftables-ufw-panel.service":{"active":"active","enabled":"static"}},
 "signals":{"ufw":[...],"nftables":[...]},
 "ports_open":[{source,action,start,end,proto,raw}...],
 "nodes":[{name,listen,port,hop,first_port_open,hop_range_open,missing_sample[]}...],
 "hop_range_open":false, "notes":[...]}
```
判定口径（与用户机器现状对齐，**多套并存如实报 multiple**）：
- ufw 装了：`command -v ufw` 或 `command -v iptables`；在跑：`ufw status` 含 `Status: active` **或** `iptables -S` 有 `^-A ...ufw` **或** `nft list table inet filter` 命中 `ct state`/`comment "ufw`/`"ufw`；
- nft 装了：`command -v nft`；在跑：`systemctl is-active nftables` **或** `systemctl is-active nftables-ufw-panel.service` **或** `nft list ruleset` 命中 `polkadot|ufw-panel|ct state`；
- **一定要认 `nftables-ufw-panel.service`**：它是 `RemainAfterExit` 型单元，`active(exited)` 表示"规则已加载"，**不是防火墙没开**（hy2-cli 把 `exited` 也算 running）；
- 若 nftables 的唯一命中是 `ct state` 一条，hy2-cli 会额外提示"那通常是 ufw 自己的 inet filter 规则，真正常驻的其实只有 ufw"。
server-a 实测：`backend=multiple`，`signals.ufw=['ufw status = Status: active','iptables -S 里有 ufw 链']`，`signals.nftables=['nft list ruleset 命中 ct state (注意: ufw 的 inet filter 规则也长这样)']`，`units.nftables=inactive/disabled` → 真正管事的只有 ufw；`rnhy2-1`（59860-59875）`first_port_open=true` 但 `hop_range_open=false`（59861-59875 没放行，靠 REDIRECT 仍可用）。

**5）没放行时的现象，以及和 §3.1.1 源地址问题怎么区分**
两者客户端报错**一模一样**：`connect error: timeout: no recent network activity`。判别步骤：

| 检查 | 防火墙丢包 | 源地址错配 |
|---|---|---|
| 服务器 `ss -lunp \| grep <端口>` | 有监听 | 有监听（两者都有，不能区分） |
| 服务器 `tcpdump -ni any udp port <端口>` / `conntrack -L -p udp` | **看不到任何入包** | **能看到入包，也能看到回包** |
| 客户端 `tcpdump -ni any udp port <端口>` | 只有发出的包，**没有 ICMP unreachable**（DROP 不回声） | **有回包，但回包源地址 ≠ 你连的地址** |
| `ip -6 route get <目标>` | `src` 与目标无关 | `src` ≠ 目标（见 §3.1.1） |
| `hy2-cli server firewall` | `first_port_open=false` / 云安全组未开 | `first_port_open=true` |
| 换个"已放行"的端口试同一节点 | 通 → 就是防火墙 | 仍超时 → 不是防火墙 |

**6）结论（写给你看的）**
- 开端口跳跃后，**宿主防火墙不用手工开整段**（首端口放行即可，内核 REDIRECT 兜住）；**云安全组必须整段**。
- 换机器/换面板不会自动帮你开端口：`ufw`/`nft`/云控制台都得你自己（或你的自动化脚本）放行。
- 不要用 `iptables -t nat -S` 去判断"内核有没有配跳跃"——nft 后端下那里是空的，要 `nft list ruleset | grep hysteria_`。

### 3.3 `obfs` / salamander 混淆

- **是什么**：在 QUIC 之外再包一层"乱码化"（salamander 模式），让流量特征不像标准 HY2 握手。**只混淆、不加密**——安全性仍靠 TLS。
- **什么时候用**：所在网络能识别 HY2 特征并限速/阻断时。**别用**在本来就很通畅的线路：多一层封装会掉一点性能，而且"全随机流量"本身在某些环境里反而更显眼。
- **参数怎么填**：只要一个密码，面板自动生成 `openssl rand -hex 16`（32 位十六进制，`hy2-panel-b.sh:998-1011`）。hy2-cli 可以自己指定：`--obfs <密码>`（只允许 `A-Za-z0-9._~+/=-`，1-128 位，`hy2-panel-b.sh:1894-1896`）。
- **写进 yaml**：服务端 `obfs: {type: salamander, salamander: {password: ...}}`（`hy2-panel-b.sh:1387-1391`）；客户端 mihomo `obfs: salamander` + `obfs-password`（`1452`）；官方内核同结构（`1706-1709`）；分享链接 `obfs=salamander&obfs-password=...`（`1027, 1294`）。
- **菜单**：建节点/重装时问；**建完不能单独改**（要手改服务端 yaml + 所有客户端）。
- **hy2-cli**：`server node create --obfs <密码>`。
- **风险**：① 服务端开了、客户端没开（或密码不一致）→ 直接连不上，报错不好懂；② 这是**单向绑定**：改了服务端密码，所有已分发出去的客户端全部失效；③ 跳跃和混淆可以叠加，但排障时建议先只开一个。

### 3.4 `ECH`（Encrypted Client Hello，加密 SNI）

- **是什么**：正常 TLS 握手时，你访问的域名（SNI）是明文，middlebox 能看到并据此封锁。ECH 把**内层** ClientHello（含真实 SNI）加密，外面只露出一个"外层幌子域名"（`public-name`）。注意它只保护**握手里的 SNI**；开了 obfs 的话整条连接已经不像 QUIC，ECH 带来的额外收益很小（官方文档原话）。
- **⭐ 有没有默认值？内核/面板这一层没有**（`--ech-mode` 默认 `off`，不写 `ech:` 块；**不存在"填个 Cloudflare 就能用"的默认 ECH**）。真机 `hysteria ech --help` / 官方文档都写明：**必须自己生成一对密钥**（服务端私钥 + 客户端 configList）。
  - **但"生成"是一条命令的事**——`hysteria ech --public-name <幌子域名> -o <pem>` 会现生成密钥并打印客户端要的 configList，**不需要先有 pem**；唯一必填的是幌子域名（`--public-name`，required，例如 `bing.com`）。
  - 所以 **PCC 建节点表单把 ECH 默认值定成 `own` + 预填幌子域名**（幌子取当前伪装域名/既有节点 SNI），并在建完后把 `server nodes` 从 pem 解析出的 configList 显示出来、一键复制。这**没有改变内核语义**（`--ech-mode own` 不变），只是让"默认值"从一个坑变成能直接用的东西。

#### 3.4.1 三种模式怎么选（`--ech-mode off|own|public`，本次新增）

| 模式 | 服务端做什么 | 客户端要什么 | 适合谁 | 命令 |
|---|---|---|---|---|
| **① off（默认）** | 不写 `ech:`；SNI 明文 | 无 | 大多数情况；尤其客户端是 mihomo/v2rayN（不认 `ech`） | 默认 |
| **② own（自有 ECH，推荐）** | `hysteria ech --public-name <幌子域名>` 生成 `/etc/hysteria/ech-<节点>.pem`；yaml 只写 `ech: {keyPath: ...}` | 把 **configList**（base64）填进 `tls.ech`；`tls.sni` 仍是**真实证书域名** | 想藏真实域名、客户端是官方 hysteria（≥2.12.3）；用 `--ech-domain <幌子>` 指定外层（默认=伪装域名） | `--ech-mode own --ech-domain cloudflare.com` |
| **③ public（公网发布）** | 同上生成自有密钥，**额外校验**：`<域名>` 的 HTTPS/SVCB 记录里的 `ech=` 必须**等于本节点这把 configList** | 客户端从 DNS/DoH 取同一个 configList 填 `tls.ech`（**官方客户端不会自动取**，见下） | 你想"把 configList 发布到自己域名、方便批量分发/轮换" | `--ech-mode public --ech-domain <你连的域名>` |

**"Cloudflare / hello 之类的公开 ECH 能不能用？"——不能，这是本次最需要说清的一条。**
ECH 的 configList 里装的是**服务端私钥对应的公钥**。全网能查到的 `ech=`（`crypto.cloudflare.com`、`tls-ech.dev`、`defo.ie` …）对应的是**人家边缘节点的私钥**，你自己的 hysteria 服务端**解不开**。真机验证：
```
dig +short HTTPS cloudflare.com            → 没有 ech=        （面板旧文案举例的域名根本没发布）
dig +short HTTPS www.cloudflare.com        → 没有 ech=
dig +short HTTPS crypto.cloudflare.com     → ech=AEX+DQBBqQ...（public_name=cloudflare-ech.com，是 Cloudflare 的密钥）
dig +short HTTPS tls-ech.dev               → ech=AEn+DQBFKw...（Firefox 的 ECH 测试域）
```
把 Cloudflare 的 configList 填给我们的客户端去连我们自己的服务端 → 直接失败：
`FATAL failed to initialize client {"error": "connect error: CRYPTO_ERROR 0x150 (remote): tls: internal error"}`。
所以 `--ech-mode public --ech-domain crypto.cloudflare.com` 被 hy2-cli 明确拒绝（`CONFLICT`/exit 5，`data.message` 里写明"公网 ECH 的私钥在发布者手里"）；`--ech-domain cloudflare.com` 因为没有 `ech=` 而 `INVALID_ARGUMENT`/exit 2。真机证据：`/tmp/hy2-v6/ech-public-and-conflict.txt`。
想用模式③，唯一正确做法：**先用 own 生成密钥，把它的 configList 发布成你自己域名的 HTTPS 记录 `ech=`**，再跑 public 校验（面板就是比对这个）。
另外：官方 hysteria 客户端**不会**自己去查 DNS 的 ECH 记录（二进制里只有 `LoadECHKeys`（服务端读 pem）/`ParseECHConfigList`（客户端解析 base64 或文件路径），没有 SVCB/DoH 取值路径），所以 `tls.ech` 必须显式给（字符串或文件路径，文件里可以是 base64 或 `ECH CONFIGS` PEM 块）。

#### 3.4.2 "用了自有 ECH 之后，SNI 是不是就失效了？"——**没有失效，只是看不见**

- **内层 SNI（`tls.sni`）= 真实域名，仍然决定一切**：ECH 只把它**加密**（放在 ECH payload 里），服务端解密后照旧按这个 SNI 出示证书，**客户端证书校验仍然针对内层 SNI**。所以 SNI 依旧必须等于证书里的域名（CN/SAN），写错照样 `CRYPTO_ERROR 0x150`。真机证据（server-a，本机回环，`/tmp/hy2-v6/ech-client-result.txt`）：
  - `sni=example.com` + `ech=<本节点 configList>` → `connected to server`，`curl` 拿到出口 IP；
  - `sni=wrong.example.com` + 同一个 ech → `FATAL ... CRYPTO_ERROR 0x150 (remote)` ← **SNI 错了就死，说明它没失效**。
- **外层 SNI = `public-name`（幌子）**：中间设备只能看到这个（面板默认 = 伪装域名，可 `--ech-domain` 指定）。它**不参与**正常路径的证书校验（ECH 被拒时才会按外层名强校验一次，且此时 `insecure` 不生效——官方文档明确）。
- **所以结论**：ECH 是"把内层 SNI 藏起来 + 外层用一个公开幌子"，**不是**"不要 SNI"。证书/SNI/校验规则一条都不变。
- **兼容性（重要）**：**开了 ECH 的服务端仍然接受不开 ECH 的客户端**（真机验证：`ech` 关掉的客户端照样 `connected to server`）。反过来，客户端配了 ECH 而服务端不认 → **fail-closed**，连不上（真机 D 组测试）。
- **坑**：v2.12.3 客户端日志里的 `"ech": false` **恒为 false**（上游 issue #1684，维护者确认只是日志 bug，ECH 实际生效）——别拿它当判据。

#### 3.4.3 参数、文件、以及 hy2-cli 怎么用

- **服务端配置**：只有 `ech: {keyPath: <pem>}` 一行（`hy2-panel-b.sh:1663`）。pem 里有**两块**：`BEGIN ECH KEYS`（私钥，别外传）+ `BEGIN ECH CONFIGS`（= 客户端要的 configList）。`root:hysteria 0640`。
- **⭐ "没有 pem 时能不能自动生成？"——能，一条命令，但必须显式给 `--public-name`（真机核对 v2.12.3）**：
  - `hysteria ech --help` 原话：*"The public name is the plaintext outer SNI visible on the network; **it must be supplied explicitly**."*，`--public-name string` 标注 **required**；所以**不存在"不填任何参数自动生成"**，但也不需要你先准备 pem——`--public-name`（幌子域名，例如 `bing.com`）**随便给一个可解析的域名即可**；
  - 实测（server-a，v2.12.3）：`hysteria ech --public-name bing.com -o /tmp/x.pem` → 生成 `ECH KEYS` + `ECH CONFIGS` 两块，并直接打印客户端要的 `tls.ech: <base64>`（与 pem 的 `ECH CONFIGS` 逐字节一致）。所以 **PCC 只要预填一个幌子域名（默认取当前伪装域名/既有节点 SNI），就能"一键开 own ECH"** —— 面板侧 `--ech-mode own --ech-public-name bing.com` 走的正是这条路，不需要用户先去别处生成 pem；
  - 这就是 PCC 把 ECH 默认值定成 **`own` + 预填幌子域名** 的依据（不是平白改默认）：密钥由内核现生成、configList 由 `server nodes` 从 pem 取回并给用户复制。
- **configList 从哪取？（回答"server nodes / certs 能不能取到"）**
  - 内核启动会打印：`INFO ECH enabled, set the following config list on clients (tls.ech) {"configList": "AEH+DQA9..."}`（真机 journal 实测，与 pem 的 `ECH CONFIGS` 逐字节一致）；
  - **但不用翻日志**：`hy2-cli server nodes` 现在直接从 pem 的 `ECH CONFIGS` 块解析 → `nodes[].ech = {enabled, key_path, config_list, public_name, parse_ok, config_list_detail{version,config_id,kem_id}}`（`public_name` 是从 configList 里解出来的外层幌子，真机解出 `www.microsoft.com` / `cloudflare.com`）;`hy2-cli server certs` 也会把 `ech*.pem` 列成 `kind=ech`（含服务用户可读性、被哪个节点引用）。
  - 客户端 yaml/分享链接里的 `tls.ech` / `&ech=` 由 `node_export_client` 从同一个 pem 现读（`hy2-panel-b.sh:node_export_client()`），所以晚导出也不会丢。
- **版本闸门**：`ech_version_ok`（`hy2-panel-b.sh:ech_version_ok()`）要求内核 ≥ **2.12.3**，否则 `--ech-mode own/public` 直接 exit 2。
- **hy2-cli 契约**：
  - `--ech-mode off|own|public`（与旧 `--ech on|off` 兼容：`on` == `own`；`--ech on` + `--ech-mode off` → exit 2）；
  - `--ech-domain D`：own = 外层幌子；public = 要校验 DNS 的域名（**必填**）；
  - `--ech-public-name P`：外层幌子（own/public 都能用，public 时与 `--ech-domain` 解耦）；
  - 返回 `data.ech / ech_mode / ech_public_name / ech_config_list / ech_dns_verified / ech_dns_verified`；
  - `public` 失败：域名没 `ech=` → `INVALID_ARGUMENT`/exit 2；有 `ech=` 但不是本节点密钥 → `CONFLICT`/exit 5；两种都不会留下 pem/yaml（已回滚）。
- **菜单**：建节点/重装时问（`1 服务端 → 1 → 2`，`4 系统与内核 → 3`），交互里仍是 own 模式那套（选外层 public-name）。
- **风险**：① 客户端换成 mihomo 之类会**忽略** ech 参数，然后因为真实 SNI 被打而连不上，很难查；② 外层幌子域名乱填（不可解析/被封）等于没开；③ 换 ECH 密钥 = 所有客户端都要重新导入链接；④ 自签证书 + ECH：ECH 被拒时 `insecure` 不生效，会直接证书报错，排障更难，建议 ECH 配真证书；⑤ 面板解析 configList 时先用 PEM 里的 `BEGIN ECH CONFIGS`，拿不到才退回从 `hysteria ech` stdout 抓长 base64（`hy2-panel-b.sh:1119-1133`）。

### 3.5 SNI 与证书（自签 / 真证书 / SNI 派生）

- **是什么**：HY2 的 `sni` 必须**等于服务端 TLS 证书里的域名（CN 或 SAN）**，否则 QUIC 握手直接报 `CRYPTO_ERROR 0x150`（代码注释里踩过这个坑：`hy2-panel-b.sh:1580-1581`）。
- **三种证书来源**（`ask_cert`，`hy2-panel-b.sh:ask_cert()`）：
  1. **自签**（默认）：`openssl req -x509`，CN/SAN = 伪装域名，36500 天（`hy2-panel-b.sh:1221-1232`）。多节点每个节点单独一张 `server-<名>.crt/.key`（`1757-1769`）。
  2. **扫描本机已有证书**：`scan_certs` 会去找 `/etc/letsencrypt`、`/root/.acme.sh`、`/etc/nginx` 等目录里"未过期"的证书（`hy2-panel-b.sh:290-764`），并标出"⚑在用"。
  3. **手动填路径**。
- **装进 `/etc/hysteria/` 的两种方式**：**复制（copy）**或**直引（link 符号链接）**，见下面 §3.5.1。唯一实现是 `cert_install_core`（`hy2-panel-b.sh:cert_install_core()`），交互菜单与 hy2-cli 都调它，不再各写一份 `cp/chown`。
- **SNI 派生规则**（这是"自动"的关键）：导出客户端时先 `extract_cert_domain` 读证书的 SAN→CN（`254-265`），读到像域名就用它；读不到才退回伪装域名（`1580-1583`，以及单节点路径 `1436-1438`）。
- **什么时候该用真证书**：你有正式域名 + 证书（客户端能正常校验证书链，不用 `insecure`），抗审查更好，也不怕客户端被中间人。**没有真证书就用自签**，面板会自动给客户端加"跳过校验 + 锁指纹"。
- **风险**：① 自签证书换成真证书（或反过来）→ 所有客户端要重新导入（SNI 和校验方式都变了）；② 伪装域名改了会**重签自签证书**（`hy2-panel-b.sh:1650-1660` 改 CN），同样要让所有客户端重新导入；③ 面板**不做 ACME 自动签发**，证书过期要你自己换。

#### 3.5.1 证书直引（link）vs 复制（copy）—— 续期链路怎么走

这是"真证书 + 自动续期"最容易踩的坑，单独讲清楚。

**问题**：面板以前一律**复制**一份到 `/etc/hysteria/cert-<域名>.crt`。复制件是**死**的：`/home/web/certs/`、`/root/.acme.sh/`、`/etc/letsencrypt/live/` 里的原证书续期后，复制件还是旧内容 → 节点在证书过期后握手失败，而且往往**等到重启/客户端重连才暴露**。

**两种模式的差别**：

| 模式 | `/etc/hysteria/` 里放什么 | 续期后 | 权限要求 | 什么时候用 |
|---|---|---|---|---|
| `copy`（复制） | 普通文件副本（证书 `0644`、私钥 `0640`，属主 `root:hysteria`） | **不跟随**，副本变旧；靠 `hy2-cli server nodes` 的 `cert_stale=true` 或 `server certs` 发现，然后重新复制/重建节点 | 目标目录可写 + 能改属主 | 证书是"一次性"的（手工丢在某个目录），或你就是要冻结住 |
| `link`（直引） | **符号链接** `cert-<域名>.crt -> /home/web/certs/xxx_cert.pem` | **自动跟随**：链接始终指向同一路径，续期写的就是那个路径（**换 inode 也不影响**，符号链接按路径解析） | 源文件必须让 `hysteria` 用户可读（见下） | 源证书在**续期管理**的目录里（`/home/web/certs`、`/root/.acme.sh`、`/etc/letsencrypt/live`、caddy 目录、任何 `*/certs/*`） |

**默认值**：`--cert-mode auto`（不写这个参数就是 auto）按源路径判断——落在上面那些续期目录里用 `link`，否则用 `copy`。交互菜单同样走 auto。要强制就显式 `--cert-mode copy|link`。**默认值写进了 `hy2-cli capabilities` 的 `server.node.create.defaults`。**

**hysteria 什么时候读证书**：**只在启动时**（`hysteria server -c` 解析配置时把证书/私钥读进内存）。

> 所以：续期成功后**必须重启该节点**（`systemctl restart hysteria-server@<节点>`，default 是 `hysteria-server`）才生效。链接自动指向新内容 ≠ 运行中的进程自动换证书。

**link 模式的权限怎么解决**（hysteria 以 `hysteria` 用户运行；server-a 实测 `/home/web/certs/xxx_key.pem` 是 `600 root:root`，**私钥对 hysteria 不可读**）。`cert_install_core` 的顺序是"尽力而为，但如实报告"，且**不放宽到 0644 全世界可读**：

1. 先查**路径遍历**：源路径只要有一级目录对 `hysteria` 缺 `x` 位（`/root/...`、`700` 目录等），**直接失败**并指出是哪个目录、缺什么（不会先乱改权限再失败）；
2. 再查读权限：能读就跳过；不能读就 `setfacl -m u:hysteria:r-- <文件>`；
3. 没有 `setfacl`/文件系统不支持 ACL → 退路 `chgrp <hysteria 主组>` + `chmod g+r`（暴露面等价，改了什么都写进返回的 `cert_note`）；
4. 还是读不到 → **拒绝 link 模式并报错**，**绝不静默降级成 copy**（那正是要避免的坑）；真想要副本请显式 `--cert-mode copy`；
5. 源在续期目录时，额外尝试 `setfacl -d -m u:hysteria:r-- <目录>`（**默认 ACL**，让续期新建的文件自动带读权限）；设不了就警告"续期后可能要重新授权"。

**怎么尽早发现"副本已落后 / 权限掉了"**：

- `hy2-panel-b.sh server nodes`：每节点多出 `cert_mode`（`copy`/`link`/`selfsigned`/`in-place`）、`cert_source`、`cert_stale`（**副本与源内容不一致 = true**；link 模式恒 `null`，因为"副本"这个概念不存在）、`cert_readable_by_service` / `cert_key_readable_by_service`（`null` = 无法判定）、`cert_notes[]`（人话）；
- `hy2-panel-b.sh server certs`（本次新增，**只读**）：列出 `/etc/hysteria` 里每个证书/私钥/ECH 密钥的 `mode`、`source`、`stale`、`readable_by_service`、`used_by`（被哪些节点引用），外加 `stale_count`/`unreadable_count`/`source_missing_count`；
- 老节点（没有元数据）也能看出来：按域名去 `/home/web/certs/<域名>_cert.pem`、`/etc/letsencrypt/live/<域名>/fullchain.pem`、`/root/.acme.sh/...` 猜源（`cert_source_guessed=true`）。

**元数据放哪**：`/root/catmi/hy2/certmeta/<节点>.json`（面板自己的产物目录，**不写进 `/etc/hysteria`**，内核不会去解析）。记 `mode`/源路径/安装时间/源与副本的 sha256，`server nodes` 靠它判断"副本是不是落后了"。

**取舍**：`link` 少一次复制、自动跟随续期，但把"源文件可读"绑到了 `hysteria` 用户身上（续期工具换了文件模式就可能读不到，`server nodes` 会点出来）；`copy` 简单、与源解耦，但**续期后必须重新复制**。**没有自动续期 → 两种都行；有自动续期 → 用 link。**

### 3.6 `pinSHA256` / `insecure`

- **是什么**：自签证书时客户端没法验证"这个证书是不是真的"，两个办法二选一或叠加：
  - `insecure: true`（mihomo 叫 `skip-cert-verify`）：不校验证书，谁都能冒充；
  - `pinSHA256`（mihomo 叫 `fingerprint`）：只认这一张证书的指纹，中间人拿不到私钥就冒充不了。
- **本项目怎么做的**（自签时**两者都给**，真证书时**都不给**）：
  - 指纹算法：证书 DER 的 `sha256sum`（`hy2-panel-b.sh:1433, 1586`）；
  - 官方内核写法：`tls.pinSHA256: AB:CD:...`（大写、冒号分隔，`1194-1205, 2003`）；
  - mihomo 写法：`fingerprint: abcdef...`（小写裸十六进制，`1015, 1259`）；
  - 分享链接：`insecure=1` + `&pin=<裸十六进制>`（`1194-1205, 1061`）。
- **菜单**：自动，没有开关。
- **风险**：① 服务端**换证书/重签**以后，旧指纹对不上 → 客户端全线连不上，必须重新导入（这是最常见的"昨天好好的今天连不上"）；② `insecure: true` 单独用（不带指纹）时没有身份校验，公网环境别这么干；③ 中继生成的配置文件里 `insecure: true` 是**写死的**（见 §3.14）。

### 3.7 带宽 `up` / `down` 与 Brutal

- **是什么**：HY2 的"带宽"不是限速开关，而是**告诉对端"我这条线路最快就这么多"**。填了带宽，该方向就走 **Brutal**（按设定速率硬发，不因丢包减速）；不填就走你选的拥塞控制（默认 BBR）。
- **方向怎么读**（最容易搞反的地方）：
  - `client.up` = 客户端 → 服务端；`server.down` 是同一件事；
  - `client.down` = 服务端 → 客户端；`server.up` 是同一件事；
  - 面板换算写过两处：导出时 `server.down → client.up`、`server.up → client.down`（`hy2-panel-b.sh:1651-1664`），单节点路径同理（`1468-1473`）。
- **参数怎么填**：
  - 单位必须是"数字 + 空格 + bps/kbps/mbps/gbps"（1000 进制），交互输入支持 `100 mbps` / `2 gbps` / `500000 kbps`（`bw_read_field`，`hy2-panel-b.sh:bw_read_field()`）；
  - 客户端侧面板允许只填数字，会自动补 ` mbps`（`hy2-panel-b.sh:1168-1169`）；
  - **宁小勿大**：填得比实际带宽高，Brutal 会一直按这个速率硬发，结果是丢包、延迟飙升、比不填还慢；
  - 只填一个方向 → 该方向 Brutal，另一方向 BBR（官方语义），面板也允许（`hy2-panel-b.sh:1614-1625`）。
- **默认值持久化**：`/root/catmi/hy2/bw.env`，初始 `CLIENT_BW_UP=45` / `CLIENT_BW_DOWN=150`（`hy2-panel-b.sh:41-56`）。改它：主菜单 `b`，或 `2 客户端 → 8 带宽默认值`（`bw_menu`，`67-123`）。
- **"同时写入服务端限速"**（`CLIENT_AS_SERVER_LIMIT`）：打开后，服务端配置也会按对偶方向写一份 `bandwidth`（`hy2-panel-b.sh:1190-1198`）。**什么时候用**：想用 Brutal 抢带宽；**什么时候别用**：多用户共享/怕被投诉抢带宽。
- **菜单**：服务端 `1 → 1 → 2`（建节点时问）/ `4 → 3`（重装）；客户端 `2 → 8`（默认值）、`2 → 2 → 1`（当前节点改带宽）。
- **hy2-cli**：`server node create --bandwidth up:down`（如 `--bandwidth 100mbps:200mbps`，`hy2-panel-b.sh:1986-1961`）。
- **风险**：① 方向填反 = 上传按下载的带宽跑，体验极差；② 服务端同时有 `bandwidth` 和 `congestion: bbr` 时，**该方向仍然是 Brutal**，`congestion` 只管非 Brutal 方向（面板会提示，`hy2-panel-b.sh:1809-1811`）；③ 改服务端带宽必须重启该节点才生效。

### 3.8 `congestion`（bbr / reno / profile）

- **是什么**：选拥塞控制算法，只在"该方向没走 Brutal"时才起作用。
- **参数**：`congestion.type` = `bbr`（默认）/ `reno`；`bbr` 可带 `bbrProfile` = `standard`（默认）/ `conservative` / `aggressive`（官方文档与内核 `normalizeBBRProfile` 就这三个值，其它值会**报错**）。
- **⚠️ 本次修掉的一个真 bug**：面板原来写的是 `profile: standard`，而内核字段名是 **`bbrProfile`**（`app/cmd/server.go` `mapstructure:"bbrProfile"`、`app/cmd/client.go` 同）。viper 解码**静默忽略**未知字段，所以过去选"稳妥/激进"其实一直是 `standard`——功能等于没生效。现已改为 `hy2-panel-b.sh:1180`（客户端）和 `1215`（服务端）。
- **注意**：Brutal **不是** `congestion.type`，它是"填了 bandwidth 才启用"的算法（`hy2-panel-b.sh:1089-1090` 的注释是对的）。
- **菜单**：`1 服务端 → 1 → 2`（建节点时问 `ask_srv_congestion`，`1091-1130`）；客户端 `2 客户端 → 2 当前节点设置 → 1 拥塞控制/带宽`（`cc_traffic_tune`，`2614-2658`）。
- **hy2-cli**：✅ 支持（本次新增）——`--congestion bbr|reno` + `--bbr-profile standard|aggressive|conservative`（`conservative` 就是菜单里的"稳妥"档，内核也认；`reno` 带 profile → exit 2）。字段名走内核的 `bbrProfile`（不是 `profile`）；实测 v2.14.0 接受 `standard/aggressive/conservative`，`bogus` 被内核拒绝，`brutal` 不是合法 `congestion.type`。
- **风险**：① 你以前的节点 yaml 里如果写着 `profile: xxx`，它**现在也仍然无效**（要手工改成 `bbrProfile` 再重启）；② 官方建议**两端设成一致**，只改一端效果打折。

### 3.9 `disableLossCompensation`

- **是什么**：Brutal 有个"丢包补偿"：发现丢包就多发一点，硬凑到设定速率。关掉它就严格按设定速率发。
- **什么时候关**：线路质量差、越"补偿"越糟、或者你不想抢别人带宽。**默认保持开启**。
- **怎么写**：在 `bandwidth:` 块里 `disableLossCompensation: true`（服务端 `hy2-panel-b.sh:1203-1206`，客户端 `1174`）。
- **菜单**：建节点时问（"Brutal 丢包补偿 1) 启用 2) 停用"，`hy2-panel-b.sh:1122-1128`）；客户端在导入节点的高级选项里问（`1156-1161`）。
- **风险**：只影响**本机发出的方向**（官方语义 local to endpoint），别指望改一端能管住双向。

### 3.10 `ignoreClientBandwidth`

- **是什么**：服务端"我说了算"开关。开了以后服务端完全忽略客户端申报的带宽，双方都退回各自的非 Brutal 控制器（`congestion` 里选的那个）。
- **什么时候用**：多用户/共享机器，怕别人乱报带宽把线路占满。**别用**：你自己一个人用、想靠 Brutal 跑满带宽时——开了它 Brutal 就废了。
- **位置**：服务端专属，写在 `bandwidth:` 块里（`hy2-panel-b.sh:1203-1204`）；只有开了服务端 bandwidth 才会问（`1119-1120`）。
- **菜单**：`1 服务端 → 1 → 2`（`ask_srv_congestion` 里问）；或 `2 客户端 → 8 带宽默认值` 里勾"同时写入服务端限速"后连带的 `SRV_IGNORE_CBW_ON`（`110-118`）。
- **风险**：① 开了以后分享链接里的 `upmbps/downmbps` 只是"参考值"（导出时会提示，`hy2-panel-b.sh:1728-1730`）；② 客户端那边看起来"设置成功"但完全不生效，容易误判成线路问题。

### 3.11 Chrome Parrot（QUIC 握手伪装成 Chrome）

- **是什么**：QUIC 握手包里有客户端指纹特征。Chrome Parrot 让 HY2 客户端的握手**长得像 Google Chrome**（默认开），抗指纹识别。
- **什么时候关**：① 服务端证书是 **Ed25519** 时必须关（Chrome 不支持 Ed25519 签名，会 `CRYPTO_ERROR 0x128`，`hy2-panel-b.sh:1794` 会警告，`1064-1075` 会检测密钥类型）；② 你怀疑是 parrot 导致的握手怪问题。
- **代价**：开了以后部分 QUIC 参数会被 Chrome 的值覆盖（`maxIdleTimeout` 固定 30s、初始接收窗口用 Chrome 的值），官方文档明确写了。
- **怎么写**：客户端 `quic: {disableChromeParrot: true}`（`hy2-panel-b.sh:1183`），**默认不写=开启**。
- **菜单**：`2 客户端 → 2 当前节点设置 → 2 Chrome Parrot`（`cli_parrot_toggle`，`3842-3877`）；导入节点时的高级选项也能选（`2552-2558`）。
- **hy2-cli**：❌ 不支持。
- **风险**：① 关掉后 QUIC 指纹是"标准 hysteria"，更容易被识别；② 改了必须**重启客户端**才生效（菜单会提示）。

### 3.12 QUIC 参数（🟡 部分实现）

- **是什么**：流/连接的接收窗口、空闲超时、入站流上限、是否禁用路径 MTU 发现。
- **现状**：`create_server_config` 里**写死**了一套（`hy2-panel-b.sh:create_server_config()`）：

  ```yaml
  quic:
    initStreamReceiveWindow: 8388608      # 8 MB
    maxStreamReceiveWindow: 8388608
    initConnReceiveWindow: 20971520       # 20 MB
    maxConnReceiveWindow: 20971520
    maxIdleTimeout: 30s
    maxIncomingStreams: 1024
    disablePathMTUDiscovery: false
  ```

  `node_add`（交互新增节点）另有一套手写 heredoc，几乎一样，但**少了 `disablePathMTUDiscovery`**（`hy2-panel-b.sh:1418-1423`）——不影响可用性（内核默认就是 false），属于历史分叉。
- **怎么改**：只能手改 `/etc/hysteria/<节点>.yaml` 再 `systemctl restart`。**没有菜单、没有 hy2-cli 参数**。
- **什么时候该动**：大带宽长肥管道（跨国/大 RTT）想跑满，可以适当调大窗口；**别乱动** `maxIdleTimeout`（调太小会让长连接反复断）。
- **风险**：手改不同步会导致"这个节点可以那个节点不行"；改完必须重启，断几秒。

### 3.13 `masquerade` 伪装反代

- **是什么**：有人直接用浏览器访问 `https://<你的域名>:<端口>` 时，HY2 会把请求**反向代理**到另一个真网站，让他看到正常网页，不像"这是个代理服务器"。
- **本项目写法**（只有 proxy 模式）：`masquerade: {type: proxy, proxy: {url: https://<伪装域名>, rewriteHost: true}}`（`hy2-panel-b.sh:1408-1413, 1410-1845`）。内核还支持 `file`/`string` 模式，**面板不生成**。
- **伪装域名怎么选**（`select_masq_domain`，`226-252`）：默认 `bing.com`，也可选常见大站或自己输。要求：**能正常 443 响应、没被墙、不是你自己要用的站**。
- **联动关系（重要）**：伪装域名一个值同时决定三件事——自签证书的 CN/SAN、`masquerade.proxy.url`、客户端 SNI。改一处必须三处一起改，面板的"修改伪装域名"做了联动（`3922-3933`）：重签自签证书 + `sed` 改 masquerade url + 改客户端 sni + 重启服务。
- **菜单**：`1 服务端 → 1 → 7 修改节点配置`（**只对 default 节点**，其它节点会提示你手工改，`3434-3444`）。
- **风险**：① 改伪装域名 = 重签自签证书 = **所有客户端要重新导入**；② 反代目标挂了/超时，只能看到 404/502（不影响代理本身可用）；③ 只对 default 节点有交互式改动入口，多节点要手改 yaml。

### 3.14 中转（客户端的 `tcpForwarding` / `udpForwarding`）

> **这就是你说的"中转"。** 下面按"到底谁在转、转到哪、怎么配"讲清楚。

- **是什么（一句话）**：在**客户端机器**上监听一个本地端口，把这个端口收到的连接，经加密隧道送到**服务器那一侧**，再由服务器去连你指定的"远端地址"。
  - 所以 `remote` 填的是"**从服务器看**的地址"：`127.0.0.1:80` 是**服务器自己的** 80 端口，`10.0.0.6:6600` 是服务器内网里的机器。
  - 配置项是 Hysteria **客户端**的 `tcpForwarding` / `udpForwarding`（`hy2-panel-b.sh:3637-3744`），**不是**服务端配置——服务端什么都不用配，只要它网络能到那个 remote。
- **解决什么问题**（典型三个用法）：
  1. **把服务器本机服务搬到本地**：服务器上跑了个只监听 `127.0.0.1:8080` 的面板，你在家用 `127.0.0.1:8080` 直接打开。
  2. **进服务器内网**：`10.0.0.6:6600` 是内网数据库/NAS，本地映射成 `127.0.0.1:6600` 就能连。
  3. **借服务器当跳板**：本地工具只会连固定端口，用它把流量导到指定目标。
- **什么时候别用**：① 你用的是 Clash/mihomo 当客户端——**不支持** `tcpForwarding/udpForwarding`（`hy2-panel-b.sh:3190` 明确写了）；② 想"让服务器转发别人的流量进来到我这儿"（那是反向隧道/内网穿透，本项目**没有**这个能力）；③ 目标是大流量下载——中转单流没有多路复用优化，比直连慢。
- **需要填哪些参数**：
  | 参数 | 填什么 | 从哪来 |
  |---|---|---|
  | 协议 | `tcp` / `udp` | 目标服务是 TCP 还是 UDP（DNS/NTP/游戏多为 UDP） |
  | 本地监听 | `127.0.0.1:8080` 或 `0.0.0.0:8080` | 本机想用哪个端口；填 `0.0.0.0` 会让**局域网其它设备**也能用（有暴露风险） |
  | 远端地址 | `host:port` | **从服务器角度**可达的地址 |
  | 中继服务端 | `IP:端口` + 认证密码 + SNI | 你们服务端的入口；可从本机节点一键导入 |
- **怎么配（面板 5 步，顺序别乱）**：
  1. `2 客户端 → 9 中继管理 → 5 配置中继服务端`：选"从本机服务端节点导入"（自动填 `127.0.0.1:<端口>` + 认证 + SNI）或手动填 `IP:端口`。存到 `/root/catmi/hy2/relay-server.conf`（`relay_server_set`，`hy2-panel-b.sh:relay_server_set()`）。
  2. `→ 2 添加中继映射`：选协议、本地监听、远端地址。每行追加到 `/root/catmi/hy2/relay.conf`，格式 `tcp 127.0.0.1:8080 10.0.0.6:80`（`relay_add`，`3515-3551` → 落 `relay_mapping_add_core`，`4165-4251`）。
  3. `→ 4 生成客户端中继配置`：生成 `/root/catmi/hy2/client-relay.yaml`（`relay_gen_config`，`3746-3802`）。
  4. `→ 6 启动中继客户端`：会自动重新生成配置 + 写 systemd 单元 + 重启服务（`relay_start`，`4619-4639` → 落 `relay_apply_core`，`4360-4618`）。
  5. `→ 8 查看中继客户端状态`：看服务是否 running、最近 3 行日志（`relay_status`，`4649-4661`）。
- **生成出来的东西长什么样**（`client-relay.yaml`，`3186-3223`）：

  ```yaml
  server: 1.2.3.4:443      # = relay-server.conf 的 RS_ADDR
  auth: <认证密码>
  tls:
    sni: bing.com
    insecure: true          # ← 写死，见下方风险
  socks5:
    listen: 127.0.0.1:1080  # 顺带给了个本地 socks5
  tcpForwarding:
    - listen: 127.0.0.1:8080
      remote: 10.0.0.6:80
  udpForwarding:
    - listen: 127.0.0.1:5353
      remote: 10.0.0.6:53
      timeout: 20s
  ```

  对应的 systemd 单元是 **`hysteria-relayclient.service`**，`ExecStart=/usr/local/bin/hysteria client -c /root/catmi/hy2/client-relay.yaml`（`relay_service_unit`，`3864-3869`）。
- **同机还有别的客户端怎么办**：中继是**独立进程 + 独立单元**（`hysteria-relayclient.service`），和普通客户端 `hysteria-client.service` 互不影响；停中继不会断你日常的 SOCKS5 代理。
- **hy2-cli（本次新增，只读）**：`hy2-panel-b.sh server relay list --json`，把上面四个文件 + 单元状态汇总成一份 JSON（不写、不重启、不回显密码，只给 `auth_set`）。
- **🆕 在 Web / 脚本里怎么用（PCC 2.1 · 三步向导）**：同一个功能现在有三条等价入口 ——
  面板菜单、`hy2-cli`、PCC 的「中继与分流 → 三段向导」。后两条都是**非交互**的，而且与菜单
  共用同一份实现（不允许两套状态机）：

  | 步骤 | hy2-cli 命令 | PCC 页面 | 说明 |
  |---|---|---|---|
  | 1 服务端 | `server relay list` | 向导第 1 段 | 看 `relay-server.conf`（或回退到本机 default 节点）当前生效的地址/认证/SNI |
  | 2 映射表 | `server relay mapping add\|remove\|list`、`server relay probe` | 向导第 2 段 | 增删映射；「探测可达性」= `relay probe`（TCP 真连、UDP 只证明去程） |
  | 3 应用 | `server relay apply` | 向导第 3 段 | 生成配置 → 写单元 → 重启 → 确认 active；失败自动回滚 |

  ```bash
  hy2-cli server relay mapping add --local 18080 --remote 127.0.0.1:22 --proto tcp
  hy2-cli server relay mapping list
  hy2-cli server relay apply          # 这一步才会重启中继客户端
  systemctl is-active hysteria-relayclient
  hy2-cli server relay mapping remove --index 1 && hy2-cli server relay apply   # 删完最后一条 → 服务被停掉
  ```
  - **`--remote` 填的是"从服务端看"的地址**（`127.0.0.1:22` 是服务端自己的 22，`10.0.0.6:80` 是服务端内网），这是最容易填错的一格。
  - **映射增删不重启**，只有 `apply` 会重启（与分流 apply 同一套"先看再动"）；`apply` 会**先备份**旧 `client-relay.yaml` 到 `/tmp/hy2-relay-bak` 再覆盖 —— 也就是说 apply 会盖掉你手改的内容（备份路径在返回值 `backup` 里）。
  - **0 条映射时 apply = 停止**：停掉并 `disable` 中继客户端，返回 `applied:true, restarted:false, stopped:true, final_state:inactive`，不是错误。
  - 真机证据见 §3.24（server-a：加映射 → apply → `is-active`=active → 经中继连本机 22 拿到 SSH banner → 删映射 → apply → inactive → 还原）。

- **风险（务必看）**：
  1. **`insecure: true` 是写死的**（`hy2-panel-b.sh:3195`）。中继客户端不校验服务端身份，理论上可被中间人。用真证书+正常校验的场景也是 insecure，属于已知降级。
  2. **端口占用预检（本次新增）**：`hy2-cli server relay mapping add` 会先用面板 `pick_free_hop_range` 的同一口径（`ss` + v4/v6 真 bind）探一次本地端口，被占直接 `CONFLICT`/exit 5。面板菜单 2（`relay_add`）也走同一实现，所以菜单里也不会再"填完到启动才发现被占"。
  3. **添加/删除映射不会自动生效**：改完 `relay.conf` 必须再应用（菜单 6 / `hy2-cli server relay apply`）——apply 会重新生成配置 + 重启 + 确认 active。
  4. **`relay-server_set` 选"从本机节点导入"时，地址固定写成 `127.0.0.1:<端口>`**（`3238`）——只适合"中继客户端和服务端在同一台机器"。跨机要选手动输入。
  5. **`relay-server.conf` 是整文件覆盖写**（`3255-3259`），你手工加过的注释会丢。
  6. **回滚**：`hy2-cli server relay mapping remove --index N`（或菜单 `→ 3`）删掉映射 → `hy2-cli server relay apply`；`apply` 失败时内核会**自动**把上一份 `client-relay.yaml` 盖回去并重启确认（返回 `rolled_back:true` + 备份路径）。彻底不要了就"7 停止中继客户端"，或手动 `systemctl disable --now hysteria-relayclient`。改乱了还可以从 `/tmp/hy2-relay-bak/` 里挑一份备份 `cp` 回 `client-relay.yaml` 再 apply。
  7. **UDP 覆盖范围**：`udpForwarding` 对 HTTP 类出站天然不通（协议限制），但中转是纯转发，不受影响；只是 UDP 会话需要 `timeout`（代码给 20s，`3216-3218`），太短会让长 UDP 会话断。

### 3.15 `relay_*`：中继服务端 / 客户端 / systemd 单元

这是 §3.14 的"零件清单"，单独列一下，方便你对号入座：

| 函数 | 干什么 | 代码 |
|---|---|---|
| `relay_list` | 按编号列出 `relay.conf` 的映射 | `3500-3514` |
| `relay_add` | 菜单入口：read 输入 → `relay_mapping_add_core`（校验/备份/写入全在 core，与 hy2-cli 同一实现） | `3515-3551` |
| `relay_del` | 菜单入口：read 编号 → `relay_mapping_remove_core`（按**面板编号**删，保留注释/空行，不再 `sed -i "<n>d"` 删物理行） | `3552-3566` |
| `relay_server_info` | 读服务端信息：优先 `relay-server.conf`，否则回退"本机 default 节点"（`client_server` + `server_port` + `server_password` + `server_domain`） | `3567-3596` |
| 🆕 `relay_mapping_add_core` | 唯一"加映射"实现：参数/协议校验 → 幂等与 local 冲突判定 → 本机端口占用预检（`pick_free_hop_range` 口径）→ 备份 → 原子追加 | `4165-4251` |
| 🆕 `relay_mapping_remove_core` | 唯一"删映射"实现：`--index`/`--local` → 找不到 exit 4 → 备份 → 按物理行删（保留注释） | `4252-4288` |
| 🆕 `_relay_conf_tool` | `relay.conf` 的唯一读写器（python）：list/judge/find/append/remove，写入用临时文件 + `os.replace` | `3879-4083` |
| 🆕 `relay_apply_core` | 唯一"下发"状态机（`relay_start` 与 `hy2-cli server relay apply` 共用）：渲染 → 备份 → 写配置/单元 → restart → 轮询 active → 失败回滚 | `4360-4618` |
| 🆕 `relay_config_summary` | 从生成的配置正文里数 tcp/udp 条数与 obfs/ECH/跳跃，作为 apply 的 `generated` 摘要 | `4289-4315` |
| `relay_target_node` | 🆕 认"中继对端是哪台本机节点"：`RS_NODE` → 认证密码匹配 → 本机地址+端口匹配；认不到=外部服务端 | `relay_target_node` |
| `relay_render_client_config` | 🆕 生成中继客户端配置**正文**（唯一实现）：抄全 `obfs` / `ECH configList` / `listen` 端口跳跃区间 + 正确 `sni`（证书 SAN）与 `insecure`/`pinSHA256` | `relay_render_client_config` |
| `relay_gen_config` | 🆕 由 `relay_render_client_config` 出正文 → **内容不同才写**；手工改过 → 备份 `/tmp/hy2-relay-bak/` + 提示，`--no-overwrite` 保留、`--force` 覆盖 | `relay_gen_config` |
| `relay_server_set` | 写 `relay-server.conf`（`RS_ADDR/RS_AUTH/RS_SNI` + 🆕 `RS_NODE`） | `relay_server_set` |
| `relay_service_unit` | 写 `/etc/systemd/system/hysteria-relayclient.service` | `relay_service_unit` |
| `relay_start` | 菜单 6 = `relay_apply_core`（与 `hy2-cli server relay apply` 同一状态机；**会先备份再覆盖** `client-relay.yaml`） | `4619-4639` |
| `relay_stop` | `disable --now` | `4640-4648` |
| `relay_status` | 运行状态 + 服务端 + 映射条数 + 最近 3 行日志 | `4649-4661` |
| `relay_menu` | 上面 8 个菜单项 | `4662-4700` |
| 🆕 `relay_unit_path` | 单元文件路径（`HY2_ROOT` 伪根下收进伪根，本机回归测试不碰真的 `/etc/systemd/system`） | `3498` |

- **菜单入口有两个**（同一个菜单）：`2 客户端 → 9 中继管理`，以及 `1 服务端 → 4 查看客户端配置 → 2 中继端口映射`。
- **⚠ 旧版的真伤（v2.1.7 修）**：`relay_gen_config` 以前只写 `server/auth/tls.sni/insecure`，
  **漏了 `obfs`、`ECH`、端口跳跃**。服务端开了 salamander 时，这样生成的中继配置**必然连不上**
  （真机原话：`FATAL failed to initialize client {"error": "connect error: timeout: no recent network activity"}`；
  同一节点只把 obfs 补上就 `connected to server`）。现在三样都从**目标节点 yaml** 抄
  （`obfs.type/salamander.password`、`ech.keyPath` → pem 的 `ECH CONFIGS` 块 → 客户端 `tls.ech`、
  `listen` 的 `起-止` → `server: host:起-止` + `transport.udp.hopInterval`）。
  `relay_start` 也**不再无条件重生成**：内容与模板不一致就备份 + 提示，不静默把人的手改冲掉。
- **风险**：`relay_apply_core` 里用的是 `systemctl restart`（失败再 `enable --now` 兜底）——第一次下发时单元刚写、`daemon-reload` 之后 `restart` 就能创建并启动。但**第一次 apply 前必须先有服务端信息 + 至少一条映射**，否则返回 `VALIDATION_FAILED`（`message` 就是 `relay_render_client_config` 的原因，例如"没有中继映射"）。
  - **apply 的行为变化（重要）**：面板菜单 6 以前用 `relay_gen_config --no-overwrite` 保留手改过的 `client-relay.yaml`；现在它与 hy2-cli `server relay apply` 是**同一状态机**，语义是"按当前 `relay.conf`/`relay-server.conf` 重新生成并下发"，手改内容会在**备份之后**被覆盖（备份路径在返回 `backup`）。想保留手改就用菜单 4（`relay_gen_config --no-overwrite`，不重启）。
  - **没有 systemd 的机器**（容器 / `is-system-running=offline`）→ `MISSING_DEPENDENCY`/exit 7，且**一个字节都不写**（不写配置、不写单元）。
  - 卸载流程（`uninstall_hysteria`，`3029-3072`）会连中继单元一起删（`3060-3066`）。

### 3.16 分流（`acl` + `outbounds`）

- **是什么**：按规则决定"这条连接走哪个出口"。
  - `outbounds` = 出口清单，内核支持三种：`direct`（直连）、`socks5`、`http`（`https` 也行，但不支持 UDP）。
  - `acl` = 规则清单，每条形如 `出口(匹配器)`，例如 `reject(geoip:cn)`、`direct(geoip:cn)`、`socks01(suffix:example.com)`。
- **匹配顺序（官方语义，hy2-cli 的 `note` 字段也写了）**：**自上而下，命中第一条就停**；**一条都不命中**时走 `outbounds` 的**第一项**（不是"默认直连"）。所以：
  - 想"只分流一部分、其余直连"，最后要加一条 `direct(all)` 之类的兜底；
  - **`outbounds` 的第一项非常关键**——它就是默认出口。
- **什么时候用**：想让不同网站走不同线路（国内直连/国外走代理）、想拒绝某些地址（`reject(geoip:cn)`）、想链下一跳代理。
- **按用户分流**（同一个节点、不同用户走不同出口，需要内核 ≥2.14.0）：见 [§3.27](#327-按用户分流出站同一节点不同出口面板--本次新增原生cli入口)。
- **什么时候别用**：① 你只有一条线路、也不需要拦截——多一层 ACL 只是多一份配置出错的机会；② 想"链式套娃 HY2"——本项目**没有 HY2 原生出站**，要链就得在下游机器跑一个 socks5（比如再跑一个 hysteria client，用它的 socks5 作上游）。
- **怎么配**（菜单 `1 服务端 → 5 分流管理`，先选节点，`shunt_menu`，`3477-3508`）：
  | 菜单项 | 做什么 | 代码 |
  |---|---|---|
  | 1 查看当前分流 | 打印出站列表 + 规则编号 | `shunt_show`，`3509-3535` |
  | 2 加 socks5 出站 | 名称 + 地址（预设 `127.0.0.1:33934`）+ 用户名密码 | `shunt_add_outbound`，`4605-4643` |
  | 3 加 http 出站 | 名称 + `http://user:pass@ip:port` | `shunt_add_outbound`，`4605-4643` |
  | 4 加分流规则 | 预置 `reject(geoip:cn)` / `direct(geoip:cn)` / 自由填（匹配类型+表达式+出口） | `shunt_add_rule`，`4645-4702` |
  | 5 删规则 | 按编号删 | `shunt_del_rule`，`4690-4702` |
  | 6 清空分流 | 删掉 `acl` + `outbounds`，回到纯直连 | `shunt_clear`，`4729-4740` |
  | 7 按用户分流出站 | 选用户名 + 走哪个出站/直连/封掉（**需要内核 ≥2.14.0**，见 §3.27） | `shunt_add_user_rule` → `shunt_user_rule_add_core()` |
- **写进去长什么样**：

  ```yaml
  acl:
    inline:
      - reject(geoip:cn)
      - socks01(suffix:example.com)
  outbounds:
    - name: socks01
      type: socks5
      socks5:
        addr: 127.0.0.1:33934
        username: xxx
        password: yyy
  ```

- **hy2-cli（读 + 写）**：
  - **只读**：`server shunt show --name <节点> --json`，把 `acl`（`inline` 老语法 / `rules` 新语法 / `file` / `rulesFile` 都能读）和 `outbounds` 结构输出成 JSON，只报用户名密码"是否存在"，不回显明文。
  - **写**（5 条，全部转交面板同一份实现，hy2-cli 自己**不生成**配置）：
    | 命令 | 作用 | 关键契约 |
    |---|---|---|
    | `server shunt outbound add --name N --tag T --type socks5\|http --addr H --port P [--user U --pass P]` | 加一条出站 | tag 重复 → `CONFLICT`/5；type/端口非法 → 2；写完**不重启**（`applied:false`） |
    | `server shunt rule add --name N --match domain\|keyword\|ip\|regexp --value EXPR --outbound T` | 加一条 `T(match:EXPR)` 规则 | `--outbound` 不在 outbounds 里且不是内建 `direct`/`reject`/`default` → 4；出站名非法 → 2（见下方字符集约束）；同一条规则重复 → `added:false` + exit 0（幂等） |
    | `server shunt rule delete --name N (--index I \| --value EXPR)` | 删一条规则 | 二选一；越界/找不到 → 4 |
    | `server shunt apply --name N [--backup BAK]` | 让改动生效 | ① 静态校验 → ② **内核预检**（候选副本 + 随机高位端口，真内核解析）→ ③ `restart hysteria-server@N`（default → `hysteria-server`）→ ④ **轮询 `systemctl is-active`（0.5s×10s）看到 `active` 才算成功**；失败**自动回滚**到写前备份（`--backup` 可指定，默认该节点最新备份）并**再次确认 active**。结果三态：`code=OK`/exit 0、`ROLLED_BACK`/exit 1、`ROLLBACK_FAILED`/exit 1（message 带备份路径与手工恢复命令）；另有 `VALIDATION_FAILED`/`PREFLIGHT_FAILED`/`RESTART_FAILED`（无备份可回滚） |
    | `server shunt clear --name N --yes-i-mean-it` | 回到纯 direct | 必须带护栏参数（否则 exit 2），删 `acl`+`outbounds`，其余配置保留 |
    | `server shunt rule add --name N --match user --value <用户名> --outbound T` | 按用户分流出站（内核 ≥2.14.0） | 写 `acl.rules` 的 `auth.id == "用户名"`；旧内核 `UNSUPPORTED`/3；老 inline 自动迁 legacy；写完不重启。见 §3.27 |
    | `server auth users list [--name N \| --all]` | 只读：列 `auth.userpass` 用户名（不含口令） | 唯一实现是面板 `node_auth_summary()`（机器入口 `__auth_users`），hy2-cli 不另写解析 |
    | `server nodes` 的 `auth{type,user_count,users[]}` | 只读：每节点的用户名单（只有名字） | 与上一条同源；PCC 用它判"能不能按用户分流" |
  - **出站名（tag）字符集（硬约束）**：hysteria 的 ACL 解析器 `extras/outbounds/acl/parse.go` 用 `^(\w+)\s*\(...\)$` 定界，Go 的 `\w = [0-9A-Za-z_]`。用真内核 v2.14.0 实测（证据 `/tmp/hy2-shuntfix/exp/acl-charset.out`）：
    | 出站名 | ACL | 内核结果 |
    |---|---|---|
    | `pccs5` | `pccs5(domain:api.ipify.org)` | ✅ server up |
    | `pcc_ccs_s5` | `pcc_ccs_s5(domain:api.ipify.org)` | ✅ server up |
    | `PCC5Up` / `12345` | 同名规则 | ✅ server up |
    | `pcc-ccs-s5` | 同名规则 | ❌ `invalid syntax`（2026-12-05 事故同款） |
    | `pcc.ccs.s5` | 同名规则 | ❌ `invalid syntax` |
    | `pcc@ccs` / `pcc:ccs` | 同名规则 | ❌ `invalid syntax` |
    | `中文出站` / `pcc ccs` | 同名规则 | ❌ `invalid syntax` |
    | `pcc/ccs` / `pcc+ccs` | 同名规则 | ❌ `invalid syntax` |

    **结论：只允许 ASCII 字母、数字、下划线，1-32 位；`direct`/`reject`/`default` 是内核内建名，不能当新出站名。** 写入前统一过 `shunt_tag_check`（`hy2-panel-b.sh:shunt_tag_check()`）：不合法直接 `INVALID_ARGUMENT`/exit 2 且**不写文件**，错误信息里写明允许的字符集与替代例子。`rule add --outbound` 与 `rule delete --value` 里的出站名同样校验（`--value` 是整条 `TAG(matcher:...)` 形态时校验 TAG 段；要清历史遗留的非法名规则请用 `--index`）。另外内核会把出站名转小写，所以**查重忽略大小写**。

  - **写命令共同约定**：要 root（非 root → 6）；写前备份到 `/tmp/hy2-shunt-bak/<节点>-<时间戳>.yaml`，**备份失败就拒绝写**（fail-closed）；单行 JSON；口令只回 `has_user`/`has_pass`；写 yaml 用「临时文件 + 原子替换」，写前还用 `yaml.safe_load` 自检新内容。
  - **唯一实现**：`hy2-panel-b.sh` 里 `shunt_backup_core()`（备份，fail-closed）、`shunt_tag_check()`（出站名字符集闸）、`_shunt_yaml_edit()`（YAML 读写引擎，inline/rules 两种语法都在这里）、`shunt_outbound_add_core()`、`shunt_rule_add_core()`、`shunt_rule_del_core()`、`shunt_clear_core()`、`shunt_apply_core()`、`shunt_user_rule_add_core()`（按用户，见 §3.27）——菜单只读输入、hy2-cli 机器入口只做参数解析，两边调的是同一批函数。
- **风险（这块风险最高，请先备份）**：
  1. **菜单里改完会自动重启该节点**（`shunt_apply` → `shunt_apply_core`，`4122-4145`）= 断流几秒；**hy2-cli 的 outbound add / rule add / rule delete / clear 不自动重启**，要再跑 `server shunt apply`（或菜单里的"重启生效"）。这是为了让 PCC 能先攒一批改动再一次重启。
  2. **有自动备份了**：所有分流写操作（菜单与 hy2-cli）写前都把节点 yaml 复制到 `/tmp/hy2-shunt-bak/<节点>-<时间戳>.yaml`，**备份失败直接拒绝写**。注意 `/tmp` 重启就没，重要节点仍建议自己另存一份。
  3. **`validate_node_cfg` 不校验 ACL/出站语义**（它只查 YAML 语法、listen、证书、obfs、ECH、端口冲突，`2249-2329`）。所以"出站名字写错/规则语法错/geoip 数据库下载失败"这类问题**验证阶段发现不了**，重启时内核报错 → **节点直接起不来**。这是最容易把线上节点改挂的操作。
  4. **加完出站一定要加规则**，否则所有流量都走第一个出站（面板有提示，`hy2-panel-b.sh:4180-4181`）。想把"剩下的直连"放最后，顺序不能反。
  5. **geoip/geosite 首次使用要联网下载** `.dat` 到工作目录；纯内网机器会失败。
  6. **默认仍只写 legacy `inline` 语法**（hy2-cli 的 `rule add` 也一样，`--match` 只给 `domain|keyword|ip|regexp`，`suffix`/`geoip`/`geosite`/`all` 在菜单里）；**只有"按用户分流"（§3.27）会写新版 `acl.rules`**，并且会把已有 inline 规则整体迁进 `acl.rules` 的 `legacy:` 块 —— 因为内核**只允许 `acl.file`/`acl.inline`/`acl.rules`/`acl.rulesFile` 四选一**（实测报 `invalid config: acl: only one of ...`），两段并存节点直接起不来。节点一旦是 rules 语法，后续"加规则"会追加成 `legacy:` 条目，不会再长出 inline。编号：inline 语法下按 inline 规则计；rules 语法下按顶层条目计（一个 `legacy:` 块算一条），与 `shunt show` / `server shunt show` 列出的顺序一致。
  7. **回滚**：菜单 `6 清空分流` / `hy2-cli server shunt clear --yes-i-mean-it` 一键回直连；或从 `/tmp/hy2-shunt-bak/` 取备份覆盖回去再 `systemctl restart hysteria-server@<节点>`。
  8. `http` 出站**不支持 UDP**，UDP 流量会被拒绝（官方限制）。

### 3.17 多节点（`hysteria-server@<名>`）

- **是什么**：一台机器开多个独立入口，每个入口一份 yaml + 一张证书 + 一个 systemd 实例。
  - `default` 节点 = `/etc/hysteria/config.yaml` + `hysteria-server.service`（老的单节点模型，向后兼容）。
  - 其它节点 = `/etc/hysteria/<名>.yaml` + `hysteria-server@<名>.service`（实例由**安装包提供的** `hysteria-server@.service` 模板拉起；面板只探测模板存不存在，**不创建单元文件**，`hy2-panel-b.sh:2018-2022`）。
- **节点名规则**：小写 `a-z0-9_-`、最长 24 位、不能叫 `config`/`default`/`hysteria`/`server`（`sanitize_node_name`，`1510-1521`）；hy2-cli 更严格（首字符不能是 `-`，`hy2-panel-b.sh` 里正则 `^[a-z0-9][a-z0-9_-]{0,23}$`）。
- **每个节点独立**：证书（自签时 `server-<名>.crt/.key`，`1757-1769`）、端口、密码、obfs、ECH、带宽、分流**全都独立**。所以"某个节点能连某个不能"是正常的。
- **菜单**：`1 服务端 → 1 多节点管理`：1 列表 / 2 新增 / 3 启停（含配置验证，验证不过不允许启动，`2199-2214`）/ 4 删除（要输大写 `DEL`）/ 5 导出全部客户端配置 / 6 查看某节点客户端配置+分享链接 / 7 修改节点配置（只 default）。
- **hy2-cli**：`server nodes`（列表）、`server node create`、`server node delete`、`server node remove`（别名）、`server config validate`。
- **风险**：① 端口冲突会被 `validate_node_cfg` 拦（查其它节点 yaml 的 `listen` + 非 hysteria 的 UDP 监听，`hy2-panel-b.sh:2304-2322`）；② `default` **不能**通过 hy2-cli 删除（走面板卸载流程，`hy2-panel-b.sh` 返回 CONFLICT/5）；③ 删除节点会先备份到 `/tmp/hy2-node-del-bak`（`/tmp` 重启就没了，重要节点请自己长期备份）；④ 新建的节点**不会自动启动**（hy2-cli create 明确 `started:false`），要去菜单 3 启动。

### 3.18 客户端面板（本机当客户端）

- **入口**：`2 客户端`，或 `bash hy2-panel-b.sh client`，或 `catmihy2 client`（角色直达，`hy2-panel-b.sh:4280-4326`）。
- **目录**：`/root/catmi/hy2_client/current.yaml`（当前用的）+ `nodes/<名>.yaml`（导入过的所有节点）。服务是 `hysteria-client.service`，**由面板生成**（`client_ensure_unit`，`2695-2712`），`ExecStart=/usr/local/bin/hysteria client -c .../current.yaml`。
- **九个菜单项都在干什么**：
  | 菜单 | 功能 | 代码 |
  |---|---|---|
  | 1 节点管理 | 添加/导入、列表、切换、当前节点信息、删除 | `3739-3765` |
  | 1→1 添加/导入 | 粘贴 `hysteria2://` 链接（会解析出 server/sni/insecure/pin/ech/obfs/带宽/mport）或直接导入 yaml | `2511-2612`，解析器 `2431-2507` |
  | 1→3 切换当前节点 | 把 `nodes/<名>.yaml` 复制成 `current.yaml` | `2991-3004` |
  | 2 当前节点设置 | 看/改 拥塞、带宽、Chrome Parrot | `3766-3809` |
  | 3 代理设置 | 改本机 SOCKS5/HTTP 监听地址端口（默认 `LAN_IP:26542/26543`），带占用预检和 `0.0.0.0` 警告，并生成局域网 mihomo 片段 | `2828-2887` |
  | 4 客户端服务 | 启动/停止/重启/状态/测试拨号（启动前会跑 `validate_client_cfg`） | `2958-2973`，`2714-2726` |
  | 5 诊断 | 健康检查、测试拨号、总状态页 | `3810-3826` |
  | 6 日志 | `journalctl -u hysteria-client` 最近 40 行或 `-f` | `2975-2979` |
  | 7 内核管理 | 从 GitHub 下 latest 到 `/usr/local/bin/hysteria`，或指定已有路径 | `3827-3841`，`2391-2429` |
  | 8 带宽默认值 | 改 `bw.env`（新增节点的默认带宽） | `67-123` |
  | 9 中继管理 | 见 §3.14 | `3321-3364` |
- **健康检查查什么**（`client_health`，`2760-2827`）：① 客户端进程是否 active；② `current.yaml` 里 `socks5/http` 的端口是否真的在监听（用 `ss` 精确匹配，避免 1080 匹配 10808 的假阳性）；③ 走 SOCKS5 的 HTTPS 出站 + HTTP CONNECT 出站，且两者出口 IP 必须一致；④ 出口 IP 与本机直连 IP**不同**才算"真的走了隧道"；⑤ 隧道 IPv6 出站；⑥ SOCKS5 UDP ASSOCIATE → DNS 1.1.1.1（用 python 手搓 UDP 报文，`2800-2821`）。
- **风险**：
  1. **`0.0.0.0` 监听 = 把无认证代理暴露给整个局域网/公网**（面板会警告并要求二次确认，`2863-2867`）。
  2. **内核管理会覆盖 `/usr/local/bin/hysteria`**——如果这台机器**同时**是服务端，等于把服务端二进制也换了。运行中的服务端进程仍用旧二进制，直到重启才换成新的（`update_hysteria` 会主动重启所有节点，`3073-3090`；`client_kernel_install` 不重启服务端）。
  3. 切换节点只替换 `current.yaml`，**不会自动重启**服务（要手动 `4 客户端服务 → 3 重启`），除非是导入后"首次设为当前节点"那一步（`2589-2596`）。
  4. 导入的链接如果是 mihomo 导出格式（`proxies:` 段落），`client_parse_uri` 只认 `hysteria2://` 链接，yaml 请走"2) 导入 yaml 文件"。

### 3.19 日志注入与清理（`log.sh` / `unlog.sh`）

- **`log.sh` 做什么**（需要 root）：
  1. 写 systemd drop-in `/etc/systemd/system/hysteria-server.service.d/override.conf`，内容是 `StandardOutput=append:/root/hy2/logfile.txt` + `StandardError=append:...`（`log.sh:31-34`）；
  2. `daemon-reload` + `restart hysteria-server`（`log.sh:38-44`）；
  3. 生成清理脚本 `/usr/local/bin/cleanup_logs.sh`，策略是"保留尾部 2000 行 + 16MB 字节上限，**就地截断、不换 inode**"（`log.sh:51-59`）——这点很关键：日志是 `append:` 持续写的，`mtime` 永远是最新，所以 `find -mtime` 无效；`rm` 整个文件也不会释放空间（进程还持有 fd）；
  4. 安装 cron：`0 1 * * * /usr/local/bin/cleanup_logs.sh`，**幂等**（先删自己那一条再写，不会重复追加）（`log.sh:10, 189-227`）。
- **`unlog.sh` 做什么**（幂等撤销）：删 drop-in（**只删 `append:` 那类**，你自己写的其它 override 不动，`unlog.sh:17-52`）→ `daemon-reload` + 只重启 `hysteria-server.service`（**不碰 `@` 多节点实例**，因为它们从来没装过这个 drop-in，`unlog.sh:60-70`）→ 删 cron 里含 `cleanup_logs.sh` 的行（读不到 crontab 时**跳过**，绝不用 `crontab -r` 清空你的任务，`unlog.sh:128-167`）→ 删 `/usr/local/bin/cleanup_logs.sh`。**不删历史日志**（`/root/hy2/logfile.txt` 归你）。
- **什么时候用**：想在 `journalctl` 之外留一份可长期查看/可裁剪的日志文件。**什么时候别用**：② 你习惯看 `journalctl`——**配了 `append:` 之后 journald 就收不到该服务的日志了**（`StandardOutput` 被替换），面板的"服务端日志"菜单那时就看不到东西。
- **⚠️ 只对 default 节点生效**：drop-in 目录是 `hysteria-server.service.d`，`hysteria-server@<名>.service` 实例**不受影响**（`log.sh:4-5`）。
- **hy2-cli**：❌ 不涉及（属于部署期操作，不在 hy2-cli 契约内）。
- **风险**：`log.sh` 会**重启服务**（断几秒）；日志配额是"行数 + 字节"双上限，极端单行超长日志可能被字节上限先截。

### 3.20 hy2-panel-b.sh（给 PCC / 脚本用的命令行）

- **设计**：薄适配层。**自己不生成配置**，写命令通过"机器入口"（`hy2-panel-b.sh __node_create` 等）转交面板既有函数；读命令自己读文件/问 systemd。输出**单行 JSON**。
- **退出码契约**（`hy2-panel-b.sh` 头部注释）：`0 OK / 1 内部 / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 8 超时`。
- **能力表按运行时事实门控**：`capabilities.data.commands[].supported` 不是硬编码 true。
  未安装/缺二进制/缺节点 yaml/缺面板/面板缺机器入口/缺 `systemctl`/缺防火墙工具时返回
  `supported:false` + `reason`（`data.installed/server_installed/client_installed/runtime{}`
  给出判据）；已安装且组件齐全时保持原生功能不变。`server.install` / `server.uninstall`
  需要面板含 `__install` / `__uninstall` 机器入口。
- **命令总表**：

  | 命令 | 读写 | 要 root | 说明 |
  |---|---|---|---|
  | `hy2-panel-b.sh version [--json]` | 读 | 否 | 项目版本 + 内核版本 + 是否已安装 |
  | `hy2-panel-b.sh status [--json]` | 读 | 否 | 服务状态 + 节点列表（含 `listen`/`sni`/`state`） |
  | `hy2-panel-b.sh capabilities [--json]` | 读 | 否 | 能力清单（PCC 靠它决定显示什么） |
  | `hy2-panel-b.sh service status [--json]` | 读 | 否 | 只服务状态 |
  | `hy2-panel-b.sh server install [--source-dir DIR] [--skip-kernel] [--kernel-installer FILE\|URL] [--backup-dir DIR] [--log-file F] [--dry-run] [--json]` | **写** | **是** | 非交互安装：先备份被覆盖的面板文件，再铺面板/hy2-cli/presets；默认运行外部官方安装器 `https://get.hy2.sh/`（或 `--kernel-installer` 指定本地/URL），`--skip-kernel` 只铺面板。不建节点、不启停服务；失败回滚本次写入的面板文件（`rollback_scope=panel-files`） |
  | `hy2-panel-b.sh server uninstall --yes-i-mean-it [--backup-dir DIR] [--log-file F] [--dry-run] [--json]` | **写** | **是** | 非交互卸载：缺 `--yes-i-mean-it` 退 2；先备份 `/etc/hysteria`、节点产物、二进制、HY2 unit 到 `--backup-dir`（默认 `/var/backups/hy2/<UTC>-uninstall`），备份失败拒绝删除；停/禁用并删 HY2 自己的文件，保留面板/hy2-cli/备份，不碰 nginx/用户外部证书/其它内核；失败自动回滚并复核 |
  | `hy2-panel-b.sh server nodes [--json]` | 读 | 否 | 节点列表（default 恒在首位）；每节点带 `cert_mode`/`cert_source`/`cert_stale`/`cert_readable_by_service`、`ech{...config_list...}`、**`hop{enabled,range,first_port,range_length}`**（从 `listen` 的"起-止"解析）、`ipv6{...quic_risk...}` 与 🆕 **`firewall{first_port_open,hop_range_open,backend,auto_rules[]}`**（与 `server firewall` 同一份探测实现） |
  | `hy2-panel-b.sh server doctor [--name N] [--json]` | 读 | **否** | 🆕 **一键体检**：一次调用读全 14 项（服务/端口/防火墙/证书/ECH/obfs/跳跃冲突/IPv6/中继/认证/磁盘/hy2-cli 版本），每项 `level`(ok\|warn\|error\|unknown)+`detail`+`evidence`+`why`+`fix{}`；读不到就 `unknown`+原因，**不填默认值假装正常**；PCC「体检」按钮只发这一次请求 |
  | `hy2-panel-b.sh server ports free --count N [--min 10000] [--max 65000] [--proto udp\|tcp\|both]` | 读 | **否** | 🆕 连续空闲端口探测（复用面板 `pick_free_hop_range`，唯一实现）：`data{range,start,end,count,scanned_ms,skipped[],methods[],proto,base}`；找不到→`CONFLICT`/5；`--count 0/101`→2。给 PCC「填个数自动挑」/「自动挑一个端口」用 |
  | `hy2-panel-b.sh server firewall [--json]` | 读 | 否 | 防火墙探测：`backend`(ufw/nftables/iptables/none/multiple)、`installed`/`active`/`units`/`signals`、`ports_open[]`、每节点 `first_port_open`/`hop_range_open`、🆕 `auto_rules[]`（`pcc-auto-<port>` 标记的规则）、`notes[]`；认 `nftables-ufw-panel.service` |
  | `hy2-panel-b.sh server firewall allow --port P [--proto udp\|tcp\|both] [--comment X]` | **写** | **是** | 🆕 **唯一会改主机防火墙的命令**：ufw → `ufw allow <port>/<proto> comment pcc-auto-<port>`；nftables → 只动**独立表** `inet pcc_auto`；iptables → `-I INPUT` 带 `-m comment`；`multiple` → 每个生效后端各做一次并逐后端报告；`none` → `NO_FIREWALL`/7。只收**单个端口**（区间 → 2 并提示只传首端口）；幂等；写完**必须复查**（复查不到 `NOT_VERIFIED`/5）；改前快照到 `/tmp/pcc-fw-backup/<UTC>-allow<port>/` |
  | `hy2-panel-b.sh server firewall deny --port P [--proto udp\|tcp\|both]` | **写** | **是** | 🆕 `allow` 的对称撤销：**只删带 `pcc-auto-<port>` 标记的规则**（ufw 按编号删 v4+v6 / nft 只删独立表里的 / iptables 逐条 `-D`），用户手加的规则一条不动；幂等（本来没有 → 0）；`verified.port_open=false` 表示我们的规则已不在 |
  | `hy2-panel-b.sh server certs [--json]` | 读 | 否 | 🆕 证书清单：`copy`/`link`、源路径、`stale`、服务用户是否可读、被哪些节点引用；**只读，不复制、不改权限** |
  | `hy2-panel-b.sh server node create` | **写** | **是** | 建节点；`--name --port` + (`--domain` \| `--cert/--key`)，可选 `--obfs` `--bandwidth up:down`，🆕 `--hop 起-止` \| **`--hop-count N [--hop-base A-B]`**、**`--ech-mode off\|own\|public`** `--ech-domain D` `--ech-public-name P`（旧 `--ech on\|off` 兼容）、**`--listen-host ::\|0.0.0.0\|IP`**、`--congestion bbr\|reno` `--bbr-profile standard\|aggressive\|conservative` `--cert-mode copy\|link\|auto`；建完**不启动** |
  | `hy2-panel-b.sh server node delete/remove` | **写** | **是** | 删节点；幂等；先备份到 `/tmp/hy2-node-del-bak`；`default` 拒绝 |
  | `hy2-panel-b.sh server node start\|stop\|restart --name N` | **写** | **是** | 🆕 启停/重启节点（单元：`default` → `hysteria-server.service`，其余 → `hysteria-server@<名>.service`）。`start`/`restart` 必须轮询 `is-active`（0.5s×10s）**并稳定 1.5s** 才算成功，失败回内核 FATAL 原文 + `final_state`（`code=START_FAILED`/`RESTART_FAILED`，exit 1）；`stop` 幂等（本来没跑 → `ok:true changed:false`）且**不 disable**。返回 `ok/code/action/name/unit/file/changed/previous_state/final_state/enabled/kernel_error/log_tail[]` |
  | `hy2-panel-b.sh server relay probe --host H --port P [--proto tcp\|udp]` | 读 | 否 | 🆕 在本机测目标可达性：TCP 真建连接（`reachable:true` / 超时·被拒·解析失败 → `UNREACHABLE` exit 1）；UDP **只证明去程包已发出**（`reachable:null`），唯一负证据是对端 ICMP port unreachable |
  | `hy2-panel-b.sh server config validate --name` | 读 | **是**（要读私钥权限） | 包装 `validate_node_cfg`，返回 `{ok, errors[]}` |
  | `hy2-panel-b.sh server relay list [--json]` | 读 | **否** | 中继四个产物的结构化状态（每条 mapping 额外带 `local`/`port`/`enabled`，并给 `pending_apply`） |
  | `hy2-panel-b.sh server relay mapping list [--json]` | 读 | **否** | 🆕 只取映射明细：`mappings[{index,line,local,remote,proto,enabled,port,malformed}]` + `applied_count`/`pending_count`/`pending_apply` + `service{unit,active,enabled}` |
  | `hy2-panel-b.sh server relay mapping add --local <端口\|host:port> --remote <host:port> [--proto tcp\|udp]` | **写** | **是** | 🆕 写 `relay.conf`（行格式 `tcp 127.0.0.1:8080 10.0.0.6:80`）。`--local` 是**客户端本机**监听，`--remote` 是**从服务端看**的目标。local 1-65535 且本机端口必须空着（复用 `pick_free_hop_range` 口径）；重复映射幂等（`added:false`+0）；同 local 不同 remote → `CONFLICT`/5；写前备份 `/tmp/hy2-relay-bak`，备份失败拒绝写；**只改文件不重启** |
  | `hy2-panel-b.sh server relay mapping remove (--index N \| --local P)` | **写** | **是** | 🆕 删一条映射（`--index` 与 `server relay list` 的编号一致）；越界/不存在 → 4；写前备份；不重启 |
  | `hy2-panel-b.sh server relay apply [--json]` | **写** | **是** | 🆕 中继下发的唯一状态机：重新生成 `client-relay.yaml`（`relay_render_client_config`）→ 写/更新 `hysteria-relayclient.service` → `restart` → **轮询 `is-active`（active+running+MainPID≠0 稳定 1.5s）**；失败回内核 FATAL 原文并**自动回滚**上一份配置、回滚后也要 active；`relay.conf` 0 条映射 → 终态是「已停止」 |
  | `hy2-panel-b.sh server shunt show --name N [--json]` | 读 | **否** | 某节点的 ACL + outbounds 结构 |
  | `hy2-panel-b.sh server shunt outbound add --name N --tag T --type socks5\|http --addr H --port P [--user U --pass P]` | **写** | **是** | 🆕 加出站；tag 重复→5；写完不重启（`applied:false`） |
  | `hy2-panel-b.sh server shunt rule add --name N --match domain\|keyword\|ip\|regexp --value EXPR --outbound T` | **写** | **是** | 🆕 加 `T(match:EXPR)` 规则；outbound 不存在→4；重复→幂等 0 |
  | `hy2-panel-b.sh server shunt rule delete --name N (--index I \| --value EXPR)` | **写** | **是** | 🆕 删规则；越界/找不到→4 |
  | `hy2-panel-b.sh server shunt apply --name N` | **写** | **是** | 🆕 校验通过才重启该节点；校验失败不重启、回 `errors[]`、exit 1 |
  | `hy2-panel-b.sh server shunt clear --name N --yes-i-mean-it` | **写** | **是** | 🆕 清空 ACL+出站；缺护栏参数→2 |
  | `hy2-panel-b.sh client *` | — | — | ❌ `UNSUPPORTED`（exit 3） |
  | `hy2-panel-b.sh service start\|stop\|restart` | — | — | ❌ `UNSUPPORTED`（exit 3） |
- **分流写命令（本次新增 5 条）的共同点**：
  - 走**机器入口** `hy2-panel-b.sh __shunt_outbound_add|__shunt_rule_add|__shunt_rule_del|__shunt_apply|__shunt_clear`，落到面板的 `shunt_*_core`（与菜单同一实现，hy2-cli 里没有第二份配置生成代码）。
  - 写前备份 `/tmp/hy2-shunt-bak/<节点>-<时间戳>.yaml`，**备份失败就拒绝写**；写 yaml 是「临时文件 + `os.replace`」原子替换，且写前用 `yaml.safe_load` 自检（原文件本来合法才做这个检查）。
  - 返回 `data.applied:false`（除 `apply` 外都不重启）；`has_user`/`has_pass` 只报存在性，**不回显口令**；`http` 出站的 URL 由 `--user/--pass` 按 RFC3986 转义后拼成。
  - **唯一实现证据**（行号见 §3.16）：`shunt_backup_core` / `_shunt_yaml_edit` / `shunt_outbound_add_core` / `shunt_rule_add_core` / `shunt_rule_del_core` / `shunt_clear_core` / `shunt_apply_core`。hy2-cli 侧只有 `_cli_shunt_machine`（`1520-1547`）+ 5 个参数解析函数（`1558-1684`）。
- **本次新增的两条只读命令**（§3.14 / §3.16 已讲用途）：
  - `server relay list`：输出 `relay.mappings[]`（含 `index`=面板编号、`line`=物理行号、`proto/listen/remote`）、`server`（`addr`/`auth_set`/`sni`/`source`）、`client_config`（`tcp_forwarding`/`udp_forwarding` 计数）、`service`（单元文件是否存在 + active/enabled）、以及 `ready`（映射非空且服务端信息齐全）。
  - `server shunt show --name`：输出 `mode`（`direct`/`acl`/`outbounds`/`acl+outbounds`）、`acl.rules[]`（inline）/`acl.rule_objects[]`（新语法）/`acl.file`/`acl.rules_file`、`outbounds.items[]`（`name/type/addr/url`）+ `default`（第一项）。
  - **两者都不回显密钥**：`relay` 只给 `auth_set`，`shunt` 只给 `has_username`/`has_password`，`http` 出站的 `url` 会把 `user:pass@` 脱敏成 `***@`。
- **风险**：① 写命令要 root，非 root 返回 exit 6；② `node create` 用 `--cert/--key` 时按 `--cert-mode auto` 决定**复制还是直引**（续期目录 → 符号链接；其它 → 副本，副本会附"续期后变旧"警告），实现在 `cert_install_core`（`hy2-panel-b.sh:cert_install_core()`）；证书原件不动，仅 link 模式会为 hysteria 用户补读权限（setfacl/属组，写进返回的 `cert_note`）；③ hy2-cli 的 `--bandwidth` 只写服务端方向，客户端方向由导出时的对偶规则决定；④ `--hop` 时 `--port` 必须等于区间起点（或省略），因为内核把起点当主监听端口。

### 3.23 端口放行 / 撤销放行：`server firewall allow|deny`（🚧 写命令，本次新增）

> 用户原话："你做的这个启动放行我很喜欢，但是它没有自动去开放端口。有什么好的方法吗？"
> 所以 §3.2.1 从"只显示判定"升级成"能真的替你放行"，但每一条都有回收凭据。

- **一句话**：`hy2-panel-b.sh server firewall allow --port 39871 --proto udp` 会**先探测后端**（判定与只读的 `server firewall` 是同一份实现），再按后端写规则；`deny` 只删**它自己加的**（带 `pcc-auto-<port>` 标记），你的规则一条都不动。
- **各后端动什么（绝不越界）**：

  | 后端 | allow 实际执行的命令 | 回收标记 | 备注 |
  |---|---|---|---|
  | `ufw` | `ufw allow <port>/<proto> comment 'pcc-auto-<port> [--comment]'` | ufw 规则注释 | ufw 的规则本来就在 iptables 上，所以**不会再往 iptables 插一条**（否则撤不干净） |
  | `nftables` | 建/改**独立表** `inet pcc_auto` + `input` 基链，只加 `udp dport <port> accept` | nft rule 的 `comment` | **不改别人的表/链**；表空了就整表删 |
  | `iptables` | `iptables -I INPUT 1 -p <proto> --dport <port> -m comment --comment 'pcc-auto-<port>' -j ACCEPT` | `-m comment` | 不持久化，重启后要重新放行 |
  | `multiple` | 上面**每个生效后端各做一次**，逐后端报 `applied`/`skipped`/`failed` | — | 用户机器实测就是 `multiple`（ufw active + nft 命中 `ct state`） |
  | `none` | 不写，返回 `NO_FIREWALL` / exit 7 | — | "没检测到防火墙，可能本来就不拦" |

- **只放行单个端口**：`--port 39871-39880` → `INVALID_ARGUMENT`/exit 2，提示"只传首端口即可"。原因就是 §3.2.1 的结论：**宿主侧只需首端口**（内核在 PREROUTING 就把区间里其它端口 REDIRECT 到首端口），**云安全组才要整段**，而云安全组在主机之外。
- **幂等**：重复 allow 同端口 → `changed:false` + `skipped:["already_present"]`，不新增第二条规则；端口本来就被**你自己**的规则放行 → `skipped:["already_allowed_by_others"]` 且**不加我们的标记**，所以 `deny` 也不会删它。
- **写完必须复查**（命令返回码不算数）：`ufw status` / `nft list table inet pcc_auto` / `iptables -S INPUT` 再看一遍，看不到规则就是 `NOT_VERIFIED`/exit 5；某后端失败但别的成功 → `PARTIAL_APPLY`/exit 5；全失败 → `APPLY_FAILED`/exit 1；非 root → exit 6。
- **改前先备份规则集**：`/tmp/pcc-fw-backup/<UTC>-<action><port>/` 存 `nft.ruleset` + `ufw.status` + `iptables.save` + `meta.json`（含恢复提示；`nft -f nft.ruleset` 是**整份覆盖**，只在确认要回到快照时用）。
- **返回结构**：`{backend, backends_active, applied[{backend,proto,rule,changed}], skipped[…], failed[{backend,proto,error}], verified{port_open,by_backend,still_allowed_by_others,nft_note}, backup, rollback_hint, notes[], cloud_security_group:true}`。
- **⚠️ 它改不到什么（这条必须说清楚）**：**云安全组 / NAT 网关在主机之外**，hy2-cli/PCC 一根手指头都伸不过去 —— 那层只能你去云控制台放行（跳跃要整段 UDP）。所以 `data.cloud_security_group` 恒为 `true`，`notes[]` 里也每次都写一遍。
- **⚠️ nft 的独立表打不开端口**：nftables 里 `accept` **不是终态**，别的表若有 `policy drop`，独立表里的 accept 救不了。所以 `multiple` 时真正生效的是 ufw/iptables 那侧；`verified.nft_shadow` 会把"别的表里有 policy drop / drop 规则"如实报出来（只在独立表里放行 ≠ 端口开了）。
- **真机证据（server-a，2026-12-06）**：`allow 39871/udp` 后 `ufw status` 只多了两行（v4+v6，都带 `# pcc-auto-39871`），其余 323 行**逐字节不变**；重复 allow 零差异；`deny` 后 `ufw status` 与改动前**逐字节一致**，`nft list tables` 里 `pcc_auto` 消失，`hysteria_*` 表与 59860 的 `catSafety-legacy` 规则**全部未动**。

### 3.24 中继映射的增删与应用：`server relay mapping add|remove` + `server relay apply`（🚧 写命令，本次新增）

> 用户原话："中继这个功能我不知道怎么用，需要三台服务器吗？希望能在 Web 界面上直观使用。"
> §3.14 讲的是"中继是什么"，本节讲的是**用什么命令把它真的用起来**（以及 PCC 的三段向导调的就是这几条）。

- **一句话**：加/删映射只改 `relay.conf`（**不重启**），`apply` 才真正生成配置 + 重启中继客户端并**确认它真的起来了**。三条命令都只有一个实现（面板菜单与 hy2-cli 共用），没有第二份写文件的代码。

- **命令契约**：

  | 命令 | 成功 | 参数错 | 不存在 | 冲突 | 权限 | 缺依赖 |
  |---|---|---|---|---|---|---|
  | `server relay mapping add --local <端口\|host:port> --remote <host:port> [--proto tcp\|udp]` | 0（`added:true`；重复 → `added:false` 也算 0） | 2 | — | 5（local 被占 / 同 local 指向别的 remote） | 6 | 7 |
  | `server relay mapping remove (--index N \| --local P)` | 0 | 2 | 4 | — | 6 | 7 |
  | `server relay mapping list` | 0 | 2 | — | — | 否 | 7 |
  | `server relay apply` | 0（含"0 条映射 → 已停止"） | 2 | — | — | 6 | 7（含 systemd 不可用） |

- **`mapping add` 做了什么（顺序不能乱）**：
  1. **参数校验**（`hy2-cli` 侧先挡一遍，不把明显错的串递进面板）：`--local` 是端口（等价 `127.0.0.1:<端口>`）或 `host:port`，端口 1-65535；`--remote` **必须** `host:port`（IPv6 用 `[::1]:443`）；`--proto` 只 `tcp|udp`。
  2. **幂等/冲突**：同 `proto`+同本地端口+同 remote → `added:false` + exit 0（**不写、不备份**）；同 `proto`+同本地端口但 remote 不同 → `CONFLICT`/exit 5，`data.conflict_with` 带上那条已有映射（`{index,proto,local,remote}`）。
  3. **本地端口占用预检**：端口 ≥1024 时复用面板 `pick_free_hop_range`（唯一实现：`ss` 口径 + `0.0.0.0`/`[::]` 真 bind 都成功才算空闲）；<1024 时用同一口径的 `relay_port_busy`（`pick_free_hop_range` 只接受 ≥1024 的固定起点）。被占 → `CONFLICT`/exit 5，`data.port_check="busy"`。
  4. **写前备份** `relay.conf` → `/tmp/hy2-relay-bak/relay.conf-<时间戳>-<pid>`；备份失败/备份为空 → `BACKUP_FAILED`/exit 1，**拒绝写**。（0 字节的 `relay.conf` 没有可丢内容，跳过备份。）
  5. **原子追加**（临时文件 + `os.replace`），保留原有的注释行与空行。

- **`mapping remove`**：`--index` 用的是 `server relay list` 里那个**面板编号**（按非空行计数），内部再换算成物理行号删除 —— 所以 `relay.conf` 里有注释/空行也不会删错行（旧代码 `sed -i "<编号>d"` 就会错，见 §5）。越界/端口不存在 → `NOT_FOUND`/exit 4，`message` 会写"共 N 条"。

- **`relay apply` 的状态机（唯一实现 `relay_apply_core`，`hy2-panel-b.sh:relay_apply_core()`）**：
  1. **0 条映射 → 终态是「已停止」**：`systemctl stop` + `disable`，轮询到 `inactive` 才算成功 → `{ok:true, code:OK, applied:true, restarted:false, stopped:true, final_state:"inactive"}`。本来就没在跑 → `applied:false, stopped:false`（同样是 OK）。**这不是错误**：删完最后一条映射再 apply，服务就该停。
  2. **systemd 不可用**（`is-system-running` = `offline` 等）→ `MISSING_DEPENDENCY`/exit 7，**一个字节都不写**。
  3. **渲染**：`relay_render_client_config`（§3.15，唯一实现，抄全 obfs/ECH/跳跃）→ 拿到正文；失败（映射有但服务端信息不齐）→ `VALIDATION_FAILED`/exit 2，`message` 就是渲染器给的原因。
  4. **备份**：旧 `client-relay.yaml` 与旧单元各备份到 `/tmp/hy2-relay-bak/`（内容相同则不写、不备份），失败 → `BACKUP_FAILED`，不重启。
  5. **写配置 / 写单元**：`{INSTALL_DIR}/client-relay.yaml`、`/etc/systemd/system/hysteria-relayclient.service`（`ExecStart=... client -c <conf>`）；`daemon-reload` 后 `systemctl restart`（失败再 `enable --now` 兜底）。
  6. **成功判据不是 systemctl 返回码**：轮询 `is-active`（0.5s×10s），看到 `ActiveState=active` + `SubState=running` + `MainPID≠0` 后再稳定观察 **1.5s**（与 `server node start` 同一套 `_node_ctl_wait_state`/`NODE_CTL_SETTLE_SECS`）——因为"起来就 FATAL 退出"在一瞬间也是 active。
  7. **失败**：收集 `journalctl -u hysteria-relayclient -n 20` 的 **FATAL 原文**（`kernel_error`）+ `final_state`；坏配置另存 `/tmp/hy2-relay-bak/client-relay-failed-*.yaml`；然后**自动回滚**到写前配置（单元也回滚；本来没有单元就删掉本次新建的）→ 重启 → 再确认 active：
     - 回滚后 active → `code=ROLLED_BACK`、`rolled_back:true`、exit 1（环境是好的，但你要的结果没达成）；
     - 回滚后仍不 active → `ROLLBACK_FAILED`、`rolled_back:true`、exit 1（`message` 里带手工恢复命令）；
     - **第一次下发**（没有上一份配置可回滚）→ `APPLY_FAILED`、`rolled_back:false`，并停掉刚拉起的服务。

- **返回结构**：`{ok, code, message, applied, restarted, stopped, final_state, rolled_back, generated{tcp,udp,server,hop,obfs,ech,socks5,bytes,sha256,path,written}, service{unit,unit_file,active,enabled}, kernel_error, log_tail[], conf_file, backup, failed_config_backup}`。

- **中继服务端（`relay-server.conf`）本版仍只能从面板菜单 5 写**：这一版 hy2-cli 只开放了"映射 + 应用"，PCC 向导第 1 段是**只读展示**（含"从我的节点导入"的摘要）。要在 Web 里改服务端地址/认证，还需要再加一条 hy2-cli 写命令（不在本次范围）。

- **真机证据（server-a，2026-12-06）**：见 `/tmp/relay-ui/`（本次交付目录）——加映射 → `apply` → `systemctl is-active hysteria-relayclient` = `active` → `ssh` 连本地 18080 **拿到 `SSH-2.0-OpenSSH_*` banner**（证明流量真的经 HY2 隧道到了服务端视角的 `127.0.0.1:22`）→ 删映射 → apply → `inactive` → 全量还原（`relay.conf`/单元/生产目录逐字节核对）。映射与下发的"一次性写"细节见该目录的日志。

---

### 3.25 单节点导出：`server node export`（🚧 本次新增，只读）

给「单节点分享」用的一个新命令：把**某一份节点配置**翻译成 mihomo / sing-box / xray 能吃的样子，
顺便给出分享链接。它**只读**（不写文件、不重启、不需要 root），事实只有三处来源：
节点 yaml（`listen`/`tls`/`auth`/`obfs`/`ech`/`bandwidth`）、证书文件（SAN + DER 指纹）、
ECH pem 的 `ECH CONFIGS` 块。

```bash
hy2-panel-b.sh server node export --name N --format <hysteria|mihomo|sing-box|xray|share-url|all> \
                           [--host <公网地址>] [--reveal] [--json]
```

| format | 产物 | 说明 |
|---|---|---|
| `hysteria` | 原生客户端 yaml | 含 `tls.sni`/`insecure`/`pinSHA256`/`tls.ech`(base64)/`obfs`/`transport.udp.hopInterval`/socks5+http |
| `share-url` | `hysteria2://…` URI | mihomo / Clash 可直接导入；含 `insecure`/`sni`/`alpn`/`obfs`/`upmbps`/`downmbps`/`mport`/`ech` |
| `mihomo` | `proxies:` yaml 片段 | `type: hysteria2` + `ports`/`hop-interval` + `ech-opts` + `fingerprint` + `up/down` |
| `sing-box` | `outbounds` JSON 片段 | `server_ports` 必须是**冒号**（`59860:59875`；连字符会 `bad port range`），且要同时给 `hop_interval`；`tls.ech.config` 必须是 **PEM**（base64 会 `invalid ECH configs pem`） |
| `xray` | **整份客户端配置**（xray 没有片段形态） | 协议名是 **`hysteria`**（`version:2`）；传输 `network/method="hysteria"`；auth 只认 `streamSettings.hysteriaSettings.auth`；带宽走 `finalmask.quicParams.brutalUp/brutalDown`（**带单位字符串**）；端口跳跃走 `finalmask.quicParams.udpHop{ports,interval(秒,必填≥5)}`；混淆走 `finalmask.udp[{type:salamander}]`；ECH 走 `tlsSettings.echConfigList`。**需要 xray ≥26.3.27**，client-b 真机实测 204。逐条契约/否定实验见 `docs/XRAY-HY2-EXPORT.md` |

**凭据处理**：默认脱敏（`auth`/`obfs` 只给前缀 + `…`），`--reveal` 才给完整；
但**分享链接例外**——链接里必须是完整凭据才能用，所以 `data.contains_credentials=true`，
`warnings[]` 里明确写「含完整授权密码，请勿公开发布」。

**端口跳跃**：URI 用 `mport=起-止`；mihomo 用 `ports` + `hop-interval`；sing-box 用
`server_ports:["起:止"]` + `hop_interval`；xray 用 `finalmask.quicParams.udpHop{ports,interval}`
（**interval 是数字秒、必须 ≥5**：漏写不会报配置错，但客户端一拨号就
`panic: non-positive interval for NewTicker`，整个实例起不来 —— 而 `xray run -test` 依然 rc=0）。
四种写法都真机实测过（见 `docs/ECH-GATE.md` / `docs/XRAY-HY2-EXPORT.md`）。

**ECH 闸门**：节点 `ech.keyPath` 存在时，只有**能携带 `tls.ech`** 的客户端才给配置：

| 客户端 | 带 ECH 的字段 | 实测结论 |
|---|---|---|
| hysteria v2.12.3 | `tls.ech: <base64>` | ✅ 连上（`connected to server`） |
| mihomo v1.19.32 | `ech-opts: {enable, config: <base64>}` | ✅ 连上；**换错的 ECH 配置必失败**（`CRYPTO_ERROR 0x150`）→ 证明它真用了 ECH |
| sing-box v1.14.7 | `tls.ech: {enabled, config: <ECH CONFIGS pem>}` | ✅ 连上；错的 PEM → 同样 `CRYPTO_ERROR 0x150` |
| xray 26.3.27 | `tlsSettings.echConfigList: <base64>` | ✅ 连上；填 `"AAAA"` → `CRYPTO_ERROR 0x150 (local): tls: malformed ECHConfigList` → 证明它真用了 ECH |

**实测推翻了一个用户假设**：节点开 ECH **不是访问控制**——不带 ECH 的客户端（hysteria 原生、
mihomo、sing-box、xray 都试过）照样能连上，只是 SNI 明文暴露。所以 ECH 闸门的语义是
「不给你一份『看起来安全、其实没加密 SNI』的配置」，不是「挡住拿不到 tls.ech 的客户端」。
细节与错误原文见 `docs/ECH-GATE.md`。

**sni 口径**（与面板 `node_export_client` 一致）：`sni` 取**证书 SAN**，不是 `masquerade` 域名
（两者不一致时 quic-go 服务端直接 `CRYPTO_ERROR 0x150`）；证书不是公共 CA 签发 →
`insecure: true` + `pinSHA256`。

**默认对外地址**的取值顺序：`--host` > `$INSTALL_DIR/nodes/<名>/share.txt|client.yaml` 里的地址 >
`ip route get 1.1.1.1` 的 src > `hostname -I` 首个地址。全程不联网。

### 3.26 中继服务端可写：`server relay server set|show`（🚧 本次新增）

以前「中继服务端」只能读（`relay list` 里汇总），PCC 的三步向导第 1 步因此只能显示空白。
现在补上写能力，落地文件仍是面板 `relay_server_info` 直接 `source` 的那个：

```bash
hy2-panel-b.sh server relay server show [--json]                       # 只读（认证只回 auth_set）
hy2-panel-b.sh server relay server set --addr <host:port> [--auth <pwd>] [--sni <s>] \
                                [--from-node <本机节点名>] [--json]
```

* `--from-node N`：自动从该节点抄 `127.0.0.1:<首端口>`、`auth.password`、证书 SAN 当 sni，
  并写 `RS_NODE=N`（渲染中继配置时靠它抄 obfs/ECH/跳跃）；显式 `--addr/--auth/--sni` 覆盖导入值；
* **局部更新**：没给的字段保留原值（只改 addr 不会丢 auth/SNI）；
* 写前备份到 `/tmp/hy2-relay-server-bak`（备份失败 → `BACKUP_FAILED`/exit 1 且**拒绝写**）；
  **原子写**（同目录临时文件 + `fsync` + `rename`，权限 `0600`，因为文件里有 auth 密码）；
  内容没变 → `changed:false` + exit 0（**幂等**）；
* **只改文件不重启**：`pending_apply:true`，要让配置生效必须再跑 `server relay apply`
  （PCC 向导第 3 步）。非 root → exit 6。

### 3.27 按用户分流出站：同一节点、不同出口（✅ 面板 + hy2-cli 都可用，需要内核 ≥2.14.0）

- **是什么**：同一个节点、同一份 yaml、同一个目标地址，**按客户端认证的用户名**决定走哪个出站。
  例如 alice 走公司出口的 socks5、bob 直连、carol 直接封掉 —— 三个人连的是**同一个节点**。
  （用户说的"HY2 最新玩法：按用户分流，同一个节点可以走不同出口"就是这个。）
- **内核要求：hysteria ≥ 2.14.0**（硬闸，不是建议；**server-a 现役内核已于 2026-12-07 从 2.12.3 升到 2.14.0**，
  升级前 2.12.3 的验证结论保留在下表里，别再当成"server-a 现状"读）。
  - 上游 <https://v2.hysteria.network/docs/advanced/ACL/> 原文：
    "Starting with version 2.14.0, ACL rules are written as expressions that can look at the
    destination, the protocol, the client's address and the client's authentication ID."
    其中 `auth.id` = 客户端认证 ID；`auth.type: userpass` 时就是 userpass 里的**用户名**。
  - 2.14 之前的 legacy 语法**没有** `user:` 这类匹配器（地址类型只有 IP / CIDR / 域名 / 后缀 / geoip / geosite / all）。
  - **真机实测（2026-12-06，server-a，两用户 + 两出站 + 同一目标 `http://127.0.0.1:39002`）**：

    | 内核 | 写法 | 结果 |
    |---|---|---|
    | v2.12.3（server-a 升级前，2026-12-07 之前） | `acl.rules` + `auth.id == "alice"` | 配置**照常启动**（`server up and running`），但规则被**静默忽略** → 谁都不匹配 → 默认出站接管 → alice/bob 全走 socks5 |
    | v2.12.3 | legacy `viasocks(user:alice)` | 同样照常启动，`user:alice` **永不匹配** → 两者都落到 `direct(all)` |
    | v2.14.0 | `acl.rules` + `auth.id == "alice"` | alice → socks5 出站（假 socks5 收到 `CONNECT`），bob → `direct`，**出口确实不同** |

    也就是说 <2.14.0 上这件事**不报错、不生效**（比报错更危险）→ 所以写入前先查内核版本，
    不满足直接 `UNSUPPORTED`/exit 3，并回 `{required_kernel, kernel_version}`（`user_acl_version_ok()`）。
    证据：`/tmp/hy2-sync/exp/2123-functional.txt`、`2140-probe.txt`、`e2e-generated.txt`。
  - **server-a 内核升级记录（2026-12-07）**：`v2.12.3` → `v2.14.0`（commit `c2b181e0`，linux/amd64，
    sha256 `fc25edff…`，旧版备份 `/usr/local/bin/hysteria-2.12.3.bak` = `8c7a68a9…`）。
    3 个现役节点 `hnode1401` / `hnode2113` / `rnhy2-1` 逐个重启，**单节点断流 2.4–2.6s**，全部
    `server up and running` + 真实客户端 `connected to server` 并拿到出口 IP；`hy2-cli server doctor`
    报 `core: 2.14.0`、0 error。升级后用**同一份** `acl.rules`（`--match user` 由 hy2-cli 写入）实测：
    alice（`auth.id == "alice"` → `v6` 出站）出口 `2001:db8::20`，bob（→ `v4` 出站）出口
    `198.51.100.10`；同一配置在旧内核 2.12.3 上 alice 仍走 v4（规则被静默忽略）——证明这块能力
    **在 server-a 上已真正生效**，不再被版本硬闸挡。证据：`/tmp/hy2-upgrade/`（server-a，含 `15-acl-2user-2140.txt`、
    `16-acl-oldkernel-ignored.txt`、`11-post-state.txt`）。
  - **升级兼容性（2.12.3 → 2.14.0 实测，无破坏性配置变更）**：server-a 上 4 份节点 yaml（`hnode1401`/
    `hnode2113`/`rnhy2-1`/`hnode1224` + 占位 `config.yaml`）**一字未改**照常启动——`listen` 端口跳跃
    （`":59860-59875"`）、`ech.keyPath`、`obfs.salamander`、`quic` 窗口参数、`masquerade.proxy` 全部原样生效；
    没有 `acl` 的节点不需要改任何配置（2.14 只新增 `acl.rules`/`acl.rulesFile`，legacy `acl.file`/`acl.inline`
    仍兼容，且可用 `hysteria acl translate` 转换）。旧客户端（2.12.3）连新服务端（2.14.0）实测
    `connected to server`（`"ech": false` 那段老日志 bug 仍在，不代表没加密）。新版本还带 UDP 转发性能优化
    （上游称小包上传 +30%）与 `hysteria acl test` / `acl translate` 两个排障命令。
- **怎么配（面板）**：`1 服务端 → 5 分流管理 → 7 按用户分流出站`
  1. 先在这个节点上把出站建好（同一菜单 `2 加 socks5 出站` / `3 加 http 出站`）；
  2. 选 `7`：它会先列出该节点 `auth.userpass` 里的用户名（**只列名字，不显示口令**）；
  3. 填用户名，再选做法：① 走某个出站（不同出口）② `direct` 直连 ③ `reject` 封掉；
  4. 写完自动走 `shunt_apply_core()`（静态校验 → 内核预检 → 重启 → 轮询 is-active，失败自动回滚）。

  写出来的形态：

  ```yaml
  acl:
    rules:
      - outbound: viasocks
        match: 'auth.id == "alice"'
      - legacy: |
          direct(all)          # 老 inline 规则原样搬进来，顺序不变
  ```
- **老节点会自动迁语法**：内核只允许 `acl.file` / `acl.inline` / `acl.rules` / `acl.rulesFile` **四选一**
  （实测报 `invalid config: acl: only one of acl.file, acl.inline, acl.rules and acl.rulesFile can be set`）。
  所以给还在用 `acl.inline` 的节点加按用户规则时，实现会把已有 inline 规则**整体搬进 `acl.rules` 的一个
  `legacy: |` 块**（2.14 起 rules 里允许混 legacy），再把按用户规则插到**最前面** —— 顺序不乱、老规则照旧生效。
  用 `acl.file` / `acl.rulesFile` 引外部文件的节点**拒绝写**（exit 5），先 `hysteria acl translate` 再改。
- **客户端怎么选用户**：客户端配置里 `auth: 用户名:口令`（服务端 `auth.type: userpass`）；
  内核日志能看到 `client connected {"id": "alice"}`。同一个用户名可多设备同时用（= 同一人所有设备一个出口）。
- **兜底规则很重要**：只有匹配到 `auth.id` 的用户才走你指定的出口，**没配规则的用户走 acl 里的兜底规则**
  （没有兜底就是 `outbounds` 的第一项 → 常见现象是"其余人莫名其妙也走了代理"）。想让其余人直连，
  最后补一条 `direct(all)`（菜单 `4 加分流规则`）。
- **风险**：
  1. **用户名是身份凭据的一部分**：改用户名 = 改凭据，所有用它的客户端要重新导入；改 `auth.userpass` 要**重启节点**（`1 → 1 → 3`）。
  2. 内核 <2.14.0 会**静默不生效** → 面板硬闸拒绝写；升级走 `4 系统与内核 → 1 内核安装/升级`（会重启全部节点）。
  3. 按用户规则**插在最前面**：hysteria 是"自上而下、第一条命中就停"，手改顺序时别把兜底 `direct(all)` 放到前面。
  4. 只支持 `auth.type: userpass`；`password` 单口令模式没有"用户"概念（`auth.id` 恒为 `user`）。
  5. 写入后 `apply` 会重启该节点（断流几秒），与其它分流写命令同一套回滚保护。
- **hy2-cli 入口**（与面板同一套 core，写入不重启、要再跑 `server shunt apply`）：
  - 写：`hy2-panel-b.sh server shunt rule add --name N --match user --value <用户名> --outbound <tag>`
    （`--match user` 时 `--value` 是用户名；内核 <2.14.0 → `UNSUPPORTED`/exit 3，`data` 给 `{required_kernel,kernel_version}`；
    老 inline 节点自动迁移；`acl.file`/`acl.rulesFile` 节点 → `CONFLICT`/5；重复添加幂等 `added:false`）；
  - 读：`hy2-panel-b.sh server auth users list [--name N | --all]`（只列用户名，**不显示口令**）；
  - 读：`hy2-panel-b.sh server nodes` 每个节点都带 `auth{type,user_count,users[]}`（`users` 只有名字），
    PCC 据此判断"这个节点能不能做按用户分流"（`userpass` 且 >=2 个用户才有意义）；
  - 看：`hy2-panel-b.sh server shunt show --name N` 会把 `acl.rules` 里的 `auth.id == "..."` 原样列出来。
- **唯一实现**：`shunt_user_rule_add_core()`（写 + 备份 + 三道闸）、`shunt_user_name_check()`（用户名字符集）、
  `user_acl_version_ok()`（内核版本闸）、`_shunt_yaml_edit()`（YAML 引擎，inline → rules 迁移也在这里）、
  `node_auth_summary()`（列用户名，菜单与机器入口共用）、菜单 `shunt_add_user_rule()`。

- **面板入口**：`1 服务端 → 1 多节点管理 → 9 单节点导出`（薄封装：问节点/格式/对外地址/是否 `--reveal`，
  然后调同一个 `hy2-panel-b.sh server node export`；本机没有 hy2-panel-b.sh 时给出可直接粘贴的命令，不假装做了）。
- **已知限制（实测）**：导出按**单口令** `auth.password` 渲染客户端 `auth`；
  对 `auth.type: userpass` 的多用户节点会渲染成 `auth: ""` + 一条"没有 auth.password"的警告
  （hysteria2 URI 也一样生成不了）。这种节点请用 `1 → 1 → 6`（面板自己渲染的那份）或手填 `auth: 用户名:口令`。
- **ECH 不是访问控制**（实测结论）：服务端开 `ech.keyPath` 后，**不配 `tls.ech` 的客户端照样能连**，只是 SNI 明文；
  三家客户端都能真正用 ECH，但字段不同：hysteria / sing-box 用 `tls.ech`（sing-box 必须是 **ECH CONFIGS PEM**，
  给 base64 会 FATAL），mihomo 用 `ech-opts: {enable, config}`，xray 用 `tlsSettings.echConfigList`。

### 3.28 一键体检：`hy2-cli server doctor`（✅ 只读聚合，本次新增）

> 用户原话："PCC 面板界面很简单、清晰度足够高，操作自由度也很高，但要有**很高的防呆**，而且要**足够简洁**。"
> 落在内核侧就是这一条命令：**一次调用读全 14 项**，每项都告诉 PCC「什么状态 / 为什么 / 怎么修 / 为什么这项重要」，
> 这样 PCC 的「体检」按钮只需要一次往返，不用在多个 Tab 之间来回查。

- **一句话**：`hy2-panel-b.sh server doctor --json [--name N]` → 一行 JSON，`data.checks[]` 固定 14 项，
  每项 `{id, level: ok|warn|error|unknown, title, detail, evidence{}, fix{}, why, docs}`；
  `data.summary` 是四项计数，`data.nodes[]` 给 PCC 节点行的健康灯（与体检同一套 level）。
- **三条硬约束**（防呆的底座）：
  1. **不猜测**：读不到就 `unknown` + `detail` 里一句"为什么读不到"（例：非 root 时 ufw 读不到、没有 `setpriv` 无法试读证书），
     **绝不填默认值假装正常**；
  2. **可操作但不自动修**：非 ok 项给 `fix{kind:"action"|"command"|"none", action, params, command}`；
     `action` 是 PCC 可以派发的**既有写命令**（`server.node.start|restart`、`server.firewall.allow`、`server.relay.apply`），
     PCC 要二次确认 + 影响预览后才执行；`command` 是可直接复制的命令；**hy2-cli 自己绝不执行修复**；
     `level=unknown` 的项**一律 `kind:"none"` + `look_at`**（"先去这里看"），不给修复按钮；
  3. **读不到 ≠ 正常**：能力缺失（旧 hy2-cli / 非 root / 没有 ss）显式标 `unknown`，不会显示成绿。
- **14 项判定依据（读什么 / 什么情况算 warn·error）**：

  | # | `id` | 读什么（真读） | ok | warn | error | unknown |
  |---|---|---|---|---|---|---|
  | 1 | `service.running` | `systemctl is-active/is-enabled/show -p MainPID,ActiveEnterTimestamp` 该节点单元（`default` → `hysteria-server.service`；命名节点 → `hysteria-server@<名>.service`） | active | inactive 但 `enabled`（开机自启） | inactive 且未 enabled；`failed` | `systemctl` 不可用/无 systemd |
  | 2 | `port.listening` | 节点 yaml 的 `listen`（跳跃取首端口）+ `ss -lnu` | 首端口在 UDP 监听 | — | 服务 active 但首端口没在听（或只有 TCP 在听） | `ss` 读不到 / `listen` 里没有端口 / **服务本来没跑**（先修第 1 项，避免误报） |
  | 3 | `firewall.first_port` | `server firewall` 同一份探测（`backend`/`first_port_open`/`backends_active`/`notes`，含 `multiple` 与 nft 事实） | `first_port_open=true` | 本机没有任何生效的主机防火墙（`backend=none`，可达性取决于云安全组） | `first_port_open=false` | 没有后端判定 / 非 root 读不到 |
  | 4 | `firewall.range_hint` | 同上 `hop_range_open` + 跳跃区间 | 单端口；或区间已整段放行 | 开了跳跃但区间没整段放行（**宿主只需首端口**；真正要整段的是**云安全组**） | — | 没有 `hop_range_open` 判定 |
  | 5 | `cert.mode`（含 `cert.stale`） | 节点证书路径 + `server certs` 的 `mode`/`source`/`stale`/`source_missing` | `link`（续期跟随）/ `selfsigned` / `copy` 且与源一致 | `copy` 且 `stale=true`（源续期过、副本还是旧的） | 证书源路径不存在（`source_missing`）/ `mode=missing` | 没有 `cert` 字段（acme/自签）/ 认不出模式 |
  | 6 | `cert.readable` | 以服务用户试读证书与私钥（`setpriv`/`runuser`，与 `server certs` 同一实现） | 两者都可读 | — | 证书或私钥读不到 | 无法试读（缺 `setpriv`/`runuser`，或没有 hysteria 用户）/ 没有 `cert` 字段 |
  | 7 | `ech.config` | `ech.keyPath` 文件是否存在 + pem 里的 `ECH CONFIGS` 块 + `parse_ok`/`public_name` | 未开 ECH；或 configList 解析成功 | 密钥文件不存在 / 取不到 CONFIGS 块 / 解析失败 | — | — |
  | 8 | `obfs` | 节点 yaml `obfs.type` / `password_set`（只回布尔，绝不回显口令） | 未开；或 `type` + 密码都在 | 有 `obfs` 段但没有 `type` | 开了但没设密码 | — |
  | 9 | `hop.conflict` | 本节点区间 × 其它节点区间 × `ss -lnu`/`ss -lnt` 落在区间内的监听端口 | 单端口；或区间内无冲突 | 区间内有 TCP 监听（HY2 走 UDP，不算冲突，只提醒） | 与其它节点区间重叠 / 区间内有别的进程在收 UDP | `ss` 读不到（此时只能确认"不与其它节点重叠"） |
  | 10 | `ipv6.quic` | `server nodes` 的 `ipv6{quic_risk,globals,kernel_src_v6,oob_src_preserved}`（`os_src_mismatch_mitigated` 口径） | `quic_risk=ok` | `os_src_mismatch_mitigated` / `src_mismatch` / `no_v6_route`（**黄标不是红标**：hysteria 的 OOB 已缓解） | — | 读不到 `quic_risk` |
  | 11 | `relay.state` | `relay list` 的映射数/`pending_apply`/`hysteria-relayclient.service` 单元文件与 active/`relay-server.conf` 的 addr+auth | 没有映射；或映射都已应用且中继客户端 active | 有映射还没 apply（`pending_apply`） | 有映射但没有单元文件 / 单元不是 active / `relay-server.conf` 缺 addr 或 auth | — |
  | 12 | `auth.users` | 节点 yaml 的 `auth.type` / `auth.user_count` / 用户名清单（不含口令） | `userpass` 且 ≥1 用户；`password` 且已设口令；`external` | `userpass` 但 0 用户（谁都连不上）；`password` 但没读到口令 | — | 认不出认证方式 |
  | 13 | `disk.space` | `shutil.disk_usage`（`/etc/hysteria` 与安装目录所在分区）取最紧的一块 | ≥200MB | <200MB | — | 两个路径都读不到 |
  | 14 | `hy2-cli.version` | 运行中的 hy2-cli 路径/sha256 × 安装目录 `hy2-panel-b.sh` × 面板 `VERSION` × 安装目录那份的 `capabilities` | 与安装目录同一份（且读得到面板版本） | 安装目录那份是旧版（**列出缺哪些能力**）/ 安装目录没有 hy2-panel-b.sh | — | 两份一致但读不到面板 VERSION |
- **耗时**：本机实测 ~2–3 秒（6 个节点）。所有子进程都带 `timeout`（`systemctl` 4s、`ss` 6s、`openssl` 5s），**不做任何网络请求**，不写任何文件，非 root 可跑。
- **为什么 `fix` 里有 `params`**：PCC 要能直接派发（`server.node.restart --name N` / `server.firewall.allow --port P --proto udp`），
  又不能让内核"顺手"修 —— 修不修是用户在 PCC 上按了确认之后的事。

## 4. 明确不存在的功能（别找了）

下面这些**经常被误以为有**，但代码里确实没有（写了"不存在"就是不存在，不是"没做好"）：

| 功能 | 状态 | 说明 / 证据 |
|---|---|---|
| **服务端侧的中转/端口转发** | ❌ 不存在 | `tcpForwarding`/`udpForwarding` **只是客户端配置项**，只在 `relay_gen_config` 里生成（`hy2-panel-b.sh:relay_gen_config()`）。服务端 yaml 里没有这两个字段，面板也不会写。想要"服务器转发端口"请用 nginx/haproxy/iptables。 |
| **反向隧道 / 内网穿透（把内网服务暴露到公网）** | ❌ 不存在 | 没有 frp/ngrok 类能力；中继只能"客户端 → 服务器方向"。 |
| **多用户 / 流量统计 / 到期时间 / 配额** | ❌ 不存在 | 服务端只有单一 `auth.type: password` + 一个密码（`hy2-panel-b.sh:1404-1406`）。`grep` 全仓无 `quota`/`trafficStats`/用户表。 |
| **在线连接数 / 实时流量查看** | ❌ 不存在 | 没有采集，只有 `journalctl` 日志。 |
| **订阅链接 / 机场式节点下发** | ❌ 不存在 | 只有"导出 client.yaml + 分享链接"到 `nodes/<名>/`，要自己拷。hy2-cli 里 `isolated` 恒为 `false` 也是这个原因。 |
| **ACME 自动申请/续期证书** | ❌ 不存在 | `scan_certs` 只会**扫描**已有证书（`/etc/letsencrypt`、`/root/.acme.sh` 等，`hy2-panel-b.sh:290-764`），不申请。 |
| **HY2 原生出站（链式套娃）** | ❌ 不存在 | 分流出站只有 `direct`/`socks5`/`http`（`hy2-panel-b.sh:3476`、`shunt_outbound_add_core` `3980`）。要套 HY2 就在下游跑一个 hysteria client，拿它的 socks5 当出站。 |
| **TUN 模式** | ❌ 不存在 | `grep -i tun:` 全仓无。面板只有 socks5 + http 入站。 |
| **Realm（NAT 打洞）** | ❌ 不存在 | 全仓无 `realm`。 |
| **服务端 HTTP/3 之外的入站协议** | ❌ 不存在 | 单协议：只有 `hysteria2`（`hy2-panel-b.sh` 里 `protocol` 字段恒为 `hysteria2`）。 |
| **面板自更新** | ❌ 不存在 | `catmihy2` 每次都是现拉 `hy2-panel-b.sh`（`hy2-panel-b.sh:1234-1243`），所以"更新面板"= 改仓库文件。 |
| ~~中继的自动备份与回滚~~ | ✅ **本次已补** | `server relay mapping add/remove` 写前备份 `relay.conf`（`/tmp/hy2-relay-bak`，失败拒绝写）；`server relay apply` 下发前备份 `client-relay.yaml` + 单元，失败自动回滚并重启确认（`rolled_back`/`ROLLBACK_FAILED`）。见 §3.24。 |
| **在 Web 里改中继服务端（`relay-server.conf`）** | ✅ **本次已补** | `hy2-cli server relay server set --addr/--auth/--sni/--from-node`（备份 + 原子写 + 幂等）+ `server relay server show`（认证只回 `auth_set`），见 §3.26。PCC 向导第 1 步因此可编辑；仍需第 3 步 `relay apply` 才生效。 |
| **分流写命令（ACL + 出站）的编程入口** | ✅ **本次新增** | `hy2-cli server shunt outbound add / rule add / rule delete / apply / clear`，与面板菜单共用 `shunt_*_core`（`hy2-panel-b.sh:4046-4740`）；写前备份 `/tmp/hy2-shunt-bak`，备份失败拒绝写；出站名只允许 `[A-Za-z0-9_]`（`shunt_tag_check`，`3612`）；`apply` = 静态校验 + 内核预检 + 重启后轮询 `is-active`，失败自动回滚并再次确认 `active`。**重启/回滚的真实 systemd 行为未在真机验证**（伪根 + 桩 systemctl + 真内核预检验证），仍建议首次在低峰期用测试节点跑一遍 `apply`。 |

---

## 5. 已知问题 / 本次修正了什么

| 项 | 状态 | 说明 |
|---|---|---|
| `congestion.profile` 字段名错 | ✅ **已修** | 内核认 `bbrProfile`，旧代码写 `profile`，被 viper **静默忽略** → 选项等于没生效。证据：`app/cmd/server.go: malformed mapstructure:"bbrProfile"`、`normalizeBBRProfile` 只接受 standard/conservative/aggressive。修正点 `hy2-panel-b.sh:1180, 1215`。**注意：老节点 yaml 里已有的 `profile:` 仍然无效，要手工改。** |
| 分流规则校验时的 shell 注入面 | ✅ **已修** | 旧代码把规则**内插进** `python3 -c "..."` 的双引号里，规则中含反引号/`$()` 会被 root shell 执行（已用 `/bin/echo` 实证）。现改为通过 argv 传参（重构后规则拼接集中在 `shunt_rule_add_core`，`hy2-panel-b.sh:shunt_rule_add_core()`；`_shunt_yaml_edit` 全程 argv 传值，规则文本不拼进 `python3 -c` 源码），校验结果不变、注入面消失。 |
| 无用函数 `cc_client_module`（旧客户端菜单） | ✅ **已删** | 全仓仅定义、零调用（`grep -rn` 只剩定义行）；已被 `client_dashboard`/`cli_node_menu` 取代。 |
| `node_add` 里一句空 `if ... then :; fi` | ✅ **已删** | 无任何副作用，纯死代码。 |
| `validate_node_cfg` 的 `local sp_v ep_v` 笔误 | ✅ **已修** | 变量名写错导致 `sp`/`ep` 泄漏成全局；已改 `local sp ep`（`hy2-panel-b.sh:2267`）。 |
| 两个面板 15 个函数逐字重复 | ⚠️ **已知，未动** | `print_info/print_error/print_warning/select_masq_domain/server_port/server_domain/view_client_config/relay_list/relay_add/relay_del/relay_server_info/relay_gen_config/relay_service_unit/relay_stop/relay_status` 在两个文件里**逐字节相同**。合并必须让其中一个 `source` 另一个，而两个面板都是"下载后 `bash` 直接跑"的单文件形态（`src/README.md` 写得很清楚），**改调用面 = 改生产入口**，所以按约束**只报告不合并**。 |
| 服务端配置有两套生成器 | ✅ **本次已修** | 以前 `create_server_config`（安装/hy2-cli 用）和 `node_add` 的手写 heredoc 是两份几乎一样的配置生成代码。本次让 `node_add` 也调用 `create_server_config`（`hy2-panel-b.sh:create_server_config()`），**只剩一份配置生成实现**；顺带消除了两处差异（`disablePathMTUDiscovery` 等）。 |
| `relay.conf` 编号与 `sed` 行号可能错位 | ✅ **本次已修** | 旧 `relay_del` 按"非空行编号"却 `sed -i "<编号>d"` 删**物理**行号，`relay.conf` 里有空行/注释就会删错行。现在删除走 `_relay_conf_tool remove`：编号 → 物理行号换算后再删，注释/空行原样保留（`hy2-panel-b.sh:3879-4083`）。新加的 `hy2-cli server firewall
hy2-cli server relay list` 同时给出 `index`（面板编号）和 `line`（物理行号），便于核对。 |
| 客户端/服务端共用 `/usr/local/bin/hysteria` | ⚠️ 设计如此 | `client_kernel_install` 换内核会覆盖服务端二进制（见 §3.18 风险 2）。 |
| 面板的"跳跃冲突"预检只查 iptables | ✅ **本次已修** | 内核在 nft 可用时**只写 nft**（自建 `table ip/ip6 hysteria_<hash>`），`iptables -t nat -S` 里什么都没有 → 旧检测形同虚设。现在 `ask_port_hopping` 额外 `nft list ruleset \| grep 'redirect to :<起始>'`（`hy2-panel-b.sh:1193+`）。 |
| ECH 文案"填 Cloudflare 就能用"是错的 | ✅ **本次已修（文档 + 代码闸门）** | `cloudflare.com` / `www.cloudflare.com` 根本没有 `ech=`；`crypto.cloudflare.com` 有，但那是 Cloudflare 的私钥，自建服务端解不开（真机 0x150）。现在 `--ech-mode public` 会先查 DNS 再比对公钥，不一致直接 exit 5。 |
| `validate_node_cfg` 里端口冲突的 listen 归一化 | ✅ **本次已修** | 旧代码 `sed 's/[": ]//g'`：对 `"[::]:32112"` 得到 `[]32112`、对 `0.0.0.0:32171` 得到 `0.0.0.032171`，再拿去算术就报 `syntax error: invalid arithmetic operator`。现在统一用 `listen_portspec`，并给算术前加了数字守卫。 |
| 文档里的代码位置引用 | ✅ 已改成函数名 | 以前写 `hy2-panel-b.sh:4943-5085` 这种行号，每插入一次代码就整体漂移（本文件已修过多次）。现在统一写 **`hy2-panel-b.sh:函数名()`**，`docs/check-features.sh` 逐条核对"该文件里确有这个函数"（本次已转换 15 处，剩下的老行号引用只做"不越界"弱校验，看到就以旁边的函数名为准）。 |

---

## 6. 文档自校验（机器可核对）

本文件里出现的**每个菜单路径**和**每条 hy2-cli 命令**，都被下面这段 `<!-- VERIFY ... -->` 声明过，并由 `docs/check-features.sh` 逐条到代码里核对（用法：`bash docs/check-features.sh`，全绿才说明文档没吹牛）。

核对方式：`menu <函数> <键> <目标函数>` = 该函数的 `case` 里 `<键>)` 分支确实调用 `<目标函数>`；`hy2-cli <server X Y>` = `hy2-panel-b.sh` 的 `_cli_server` 里 `X)` 分支确实有 `Y)` → `_cli_cmd_*`。

**代码位置的引用一律写函数名，不写行号**：`文件:函数名()` 会由脚本到代码里核对「该文件里确实定义了 `函数名()`」；
行号引用会随每次插入代码整体漂移（历史上已修过多次），所以脚本对它只做「不越界」的弱校验，
**看到 `文件:1234` 这种老写法时，以旁边写的函数名为准**。新写的引用请直接从 `grep -n '^函数名()' 文件` 取函数名。

**PENDING 的含义**：`hy2-cli ...` 声明如果在 `hy2-panel-b.sh` 里还找不到对应分支，脚本会打印 `PENDING`（既不算通过、也不算失败），
因为它可能是一条"文档先写、代码下一次提交补"的命令；交付时必须把 PENDING 计数如实列出来。

### 3.29 内核升级：备份 → 校验 → 预检 → 重启 → 验证 → 失败自动回退（✅ 本次新增，真机 server-a 演练）

> 用户原话："我更新内核之后，它会自己去重启，尝试能否重启成功。成功就成功；**如果重启失败，应该有个回退，
> 返回原本的内核版本**。可以做到吗？"

- **一句话**：`hy2-panel-b.sh server upgrade --to latest --json`（或 `--to 2.14.0`）把「升级内核」变成一件**有退路**的事：
  下载 → 校验 sha256 → 用新二进制预检每份节点 yaml → 备份旧二进制 → 原子替换 → daemon-reload →
  逐个重启升级前是 active 的单元 → 每个都验证 → 任一步失败**自动换回旧二进制并复核**。
- **为什么不在面板里做**：面板 `4.系统与内核 → 1.内核安装/升级`（`hy2-panel-b.sh:update_hysteria()`）只有
  `bash <(curl get.hy2.sh)` + 无脑重启，**不备份、不校验、不回退**。那条菜单保留（人用的），
  「有退路的那条」是 hy2-cli（PCC 与脚本用）。
- **终态五态**（`data.code`，PC 端按它分三种颜色显示）：

  | code | 含义 | 生产是否被动过 | 退出码 |
  |---|---|---|---|
  | `OK` | 升级成功：全部受影响单元 active + 首端口在听 | 是（新版本） | 0 |
  | `NOOP` | 目标产物与当前二进制 sha256 相同（同版本重装）→ **不下载、不替换、不重启** | 否 | 0 |
  | `PREFLIGHT_FAILED` | 下载/校验/预检/备份阶段失败 | **否**（一根汗毛都没动） | 5 |
  | `ROLLED_BACK` | 替换后重启或验证失败 → 已自动回退，且单元复核回到升级前 | 是（但已回到原状） | 1 |
  | `ROLLBACK_FAILED` | 回退也没通过复核 → 要人工（`data.manual_commands` 可直接粘贴） | 是（需要人） | 1 |

- **验证判据不是 `systemctl restart` 的返回码**：进程可能起来就 FATAL 退出。所以每个单元都要求
  `is-active` + `MainPID≠0` 稳定 **1.5s**，再查节点 yaml 的首端口是否真的在 `/proc/net/udp{6}` 里监听；
  不通过就回退。停着的实例（例：server-a 上的 `rnhy2no`）**不重启也不启动**——升级不改用户意图，只记录状态。
- **sha256 是硬门槛**：与上游 release 的 asset `digest` 比对；没有 digest 就取 `hashes.txt`；
  两者都没有 → **拒绝安装**（不"大概相等"）。`--from-file` 装本地产物（离线/内网镜像）时没有上游 digest
  可比对，如实标 `verify.mode=local-file`，给了 `--sha256` 就按它校验。
- **回退留痕**：备份在 `/tmp/hy2-kernel-backup/<UTC>-<旧版本>/`（旧二进制 + `restore.sh`，脚本里写着
  要重启哪些单元），`data.binary_backup` 把它透出给 PCC 显示。`data.units[]` 给每个单元的
  `state_before/state_after/restarted/restart_ms/verify_ok/port_listening`。
- **真机演练（server-a，hysteria 2.14.0）**：`--dry-run` 只读预演 → 故意让下载产物 sha256 不一致（中止，生产未动）→
  故意换一个"能跑但解析必失败"的二进制（预检拒，生产未动）→ 故意换一个"能过预检但起不来"的二进制
  （重启失败 → 自动回退，复核通过）→ 同版本 `--to 2.14.0` 幂等（`NOOP`，不重启）→
  同版本 `--reinstall` 走完整条成功路径。演练前后 `/etc/hysteria` 逐文件 sha256 一致。
- **绝不自动升级**：只有显式 `hy2-cli server upgrade` 才会动 `/usr/local/bin/hysteria`。
  演练/镜像用的挂钩（生产不用设）：`HY2_UPGRADE_ASSET_URL`（覆盖下载地址，指向错误产物即可验证"校验失败会中止"）、
  `HY2_UPGRADE_API`、`HY2_UPGRADE_BAK_DIR`、`HY2_UPGRADE_PROGRESS`。

---

### 3.30 客户端「局域网监听」：真的改 listen，不再"只给命令"（✅ 本次新增，真机 client-b 生效）

> 用户原话："客户端角色的 HY2 和另外三个内核格格不入" + PCC 现象："操作日志里 `client.lan.open`
> **返回 ok 两次**，界面却是黄色告警"。真相：HY2 的 `hy2-panel-b.sh` 把 `client *` 全写成 UNSUPPORTED，
> PCC 只能"给命令"，而 `current.yaml` 的 `socks5.listen` 一直是 `127.0.0.1:26542` —— **局域网设备连不上**。

- **一句话**：`hy2-panel-b.sh client lan --listen <addr:port> [--proto socks5|http|both] [--allow-lan] [--json]`
  与 `hy2-panel-b.sh client lan show [--json]`。
  * 写：只改 `current.yaml` 里 `socks5.listen` / `http.listen`，**复用面板那一份写实现**
    （`hy2-panel-b.sh:client_ports_write_core()`；菜单 `2 客户端 → 3 代理设置` 调的是同一个
    `hy2-panel-b.sh:client_lan_apply_core()`，没有第二份写逻辑）；
  * 读：`client lan show` 只读，非 root 也能跑，报 `listen` / `scope(loopback|lan|wildcard)` / `lan_open` /
    `lan_urls` / `warning` / `close_command`（怎么改回仅本机）。
- **三态（`data.code`，PCC 只按它上色）**：

  | code | 含义 | 退出码 |
  |---|---|---|
  | `OK` | 写入 + `hysteria-client` 稳定 active + `ss` 里真看到新地址（+ 本机 `curl --socks5` 有出口 IP） | 0 |
  | `ROLLED_BACK` | 任一步失败 → 恢复写前备份 → 重启 → 复核 active 通过（含 `data.failed_step=validate` 的"没重启就回滚"） | 1 |
  | `ROLLBACK_FAILED` | 回滚后仍不 active → `data.manual_commands` 可直接粘贴 | 1 |
  | 其它失败 | `PREFLIGHT`（参数/端口被占/未安装，一个字节都没写）/ `BACKUP_FAILED` / `INTERNAL` | 2/4/5/1 |

- **流程**（与 `server upgrade` / `node start` 同一套口径）：
  备份 `current.yaml` → 校验 listen（`0.0.0.0` / 局域网私有 IP / `127.0.0.1`，端口 1-65535 且**未被别的进程占**，
  排除 hysteria 自己）→ 写 → `validate_client_cfg` → `systemctl restart hysteria-client` →
  轮询 `is-active` **稳定 1.5s** → `ss` 复核新地址 →（可选）本机 `curl --socks5` 拿出口 IP。
- **★ 真机踩到的坑（写进 contract）**：hysteria 客户端的 socks5/http 监听是**与服务端握手成功之后**才 bind 的
  （client-b 实测：17:02:05 重启 → 17:02:30 才出现 `SOCKS5 server listening`，中间 25s 都在连服务端）。
  只看 `is-active` 会立刻"成功"、`ss` 里却什么都没有 —— 所以复核必须**等**（`CLIENT_LAN_SS_WAIT_SECS`，
  默认 30s；真机首轮就因为只等 1.5s 而误判失败，走了回滚）。
- **安全闸**：写 `0.0.0.0` 必须显式 `--allow-lan`（否则 `INVALID_ARGUMENT`/exit 2，**一个字节都不写**），
  且结果里必带 `data.warning`（"会暴露到局域网，勿在不可信网络使用"）。
- **`--proto both` 的语义**：socks5 用 `--listen` 给的 `addr:port`，http **只换 host、保留自己的端口**
  （端口撞上就自动 +1）；只想改一个协议就 `--proto socks5|http`。
- **真机证据（client-b，2026-12-07）**：
  `hy2-panel-b.sh client lan --listen 192.0.2.20:26542 --proto both --allow-lan --json` →
  `code=OK`，`ss -tlnH` 从 `127.0.0.1:26542/26543` 变成 `192.0.2.20:26542/26543`，
  单元仍 `active/enabled`，本机 `curl --socks5 192.0.2.20:26542 https://api.ipify.org` = `198.51.100.10`；
  同局域网另一台机器（`192.0.2.21`）`curl --socks5-hostname 192.0.2.20:26542` 与
  `curl -x http://192.0.2.20:26543` 都拿到 `198.51.100.10`（直连是 `198.51.100.20` → 证明真的走了隧道）。
  失败路径也真机验证过两次：连不上服务端时自动回滚到 `127.0.0.1` 且复核 active。
- **改回仅本机（关闭局域网开放）**：
  `hy2-panel-b.sh client lan --listen 127.0.0.1:26542 --proto both --json`（`127.0.0.1` 不需要 `--allow-lan`），
  或菜单 `2 客户端 → 3 代理设置` 把两个监听都填回 `127.0.0.1`；再不行就手工
  `cp /tmp/hy2-client-lan-bak/current.yaml-<时间戳>.yaml /root/catmi/hy2_client/current.yaml && systemctl restart hysteria-client`。
- **为什么 hy2-cli 自己不再写一份**：写 listen 不是"改一行"，要备份/校验/重启/轮询/ss 复核/回滚。
  两份实现必然漂移 —— 这正是"PCC 说改了、`ss` 里还是老地址"的根因。所以 hy2-cli 只做参数校验 + 退出码映射，
  写与回滚全在 `hy2-panel-b.sh:client_lan_apply_core()`。
- **`hy2-cli` 新 / 面板旧时会明确报错**：PCC 的 `pcc-dist` **只分发 hy2-panel-b.sh**，不分发面板。机器上可能出现
  这时 hy2-cli 已新、`hy2-panel-b.sh` 还是旧版：这时 `client lan --listen` 不会让面板回一句看不懂的
  "未知机器子命令"，而是 `UNSUPPORTED`/exit 3 + "hy2-panel-b.sh 版本过旧（… 里没有
  client_lan_apply_core）: 请把面板更新到与本 hy2-cli 同一版本"；`client lan show` 则自动退回 hy2-cli 的
  只读兜底（`data.source=hy2-cli-fallback`）。探测方式是静态 grep（`hy2-panel-b.sh:_hy2_panel_supports()`），
  不执行老面板。
- **找面板的路径兜底**（client-b 实测的布局差异）：PCC 把 `hy2-panel-b.sh` 分发到 **client 的 install_dir**
  （`/root/catmi/hy2_client/`），而面板在 `/root/catmi/hy2/`。只认"自己旁边"会让**所有写命令**在客户端机器上
  直接 `MISSING_DEPENDENCY`。现在按 `$HY2_PANEL_B` → 自己旁边 → `/root/catmi/hy2/` → `$INSTALL_DIR` → `/opt/hysteria2`
  顺序找带 `__HY2_JSON__` 的面板（`hy2-panel-b.sh:_hy2_machine_call()`）。

---

### 3.31 无交互预设安装：`install-preset.sh --profile` 一整套（✅ 面板入口 + 文档）

- **是什么**：不弹交互菜单，一条命令按 `profile` 串行装一整套预设节点。脚本在仓库根与安装根
  `/root/catmi/hy2/install-preset.sh`，组合表在 `presets/profiles.conf`（**唯一真源**，面板不另存一份）。
- **四档**（`--profile`）：

  | 档位 | 组合 | 用途 |
  |---|---|---|
  | `minimal` | `default` | 最少能用 |
  | `recommended` | `default,obfs` | 默认档（直连 + 公网抗探测） |
  | `loopback` | `cdn-friendly` | 回源档：只听 `127.0.0.1`，给本机 nginx/隧道回源 |
  | `full` | `default,obfs,cdn-friendly,high-bandwidth` | 全量 4 套 |

  `--profile` 与 `--preset` 互斥（同时给退 2）；`--list-profiles` 只读打印同一份组合表。
- **怎么用**：

  ```bash
  bash /root/catmi/hy2/install-preset.sh --list-profiles
  bash /root/catmi/hy2/install-preset.sh --profile recommended --dry-run
  bash /root/catmi/hy2/install-preset.sh --profile recommended
  bash /root/catmi/hy2/install-preset.sh -f my.conf --profile mine --json
  ```

  `--dry-run` 只打印"会做什么 + 最终传给 hy2-cli 的逐参数列表"，不建/不改/不重启；`--json` 时 stdout
  只有一个 JSON 信封、人类日志全走 stderr；`-f FILE` 覆盖默认值（优先级高于 `presets/defaults.conf`）
  并可声明自定义 `PROFILE_<名>`；脚本**全程不读 stdin**。
- **终端入口**：`主菜单 1 服务端 → 7 按预设安装`。`hy2-panel-b.sh:preset_install_menu()` 提示四档
  （`minimal/recommended/loopback/full`，另给 `--list-profiles`），空回车=recommended、`q`=取消、
  read EOF 时安全返回；调用时显式 `</dev/null`、不加 `--json`，暂停由 `server_menu` 已有的
  "按回车键继续"负责（入口函数不重复 pause）。
- **自铺**：全新装机/整机重装后面板进 `server_menu` 时由 `hy2-panel-b.sh:hy2_sync_dist_files()`
  把 `install-preset.sh` / `presets/` / `tools/check_preset_install.sh` 落到安装根；已就位时零网络、零写入。
- **边界（hy2 走 UDP/QUIC）**：`--cdn nginx` 与 `--cdn argo` 在本内核一律退 3 —— nginx 与
  Cloudflare(Argo) 只能反代 HTTP(S)，物理上转不了 QUIC；`loopback` 档的名字 `cdn-friendly`
  是历史叫法，它只是"只听 `127.0.0.1` 的回源档"，不是"过 CDN"。直连用 `--cdn off`。
- **门禁**：`bash tools/check_preset_install.sh`（真机 root；建节点/起 systemd 后校验契约
  §8/§9.4/§10.5，结束删测试节点；需在测试机跑，不在工作站跑）。

---

<!-- VERIFY
menu show_menu 1 server_menu
menu show_menu 2 client_dashboard
menu show_menu 3 diag_menu
menu show_menu 4 sys_kernel_menu
menu show_menu b bw_menu
menu show_menu s show_status_overview
menu server_menu 1 node_menu
menu server_menu 2 server_logs
menu server_menu 3 server_ctl_menu
menu server_menu 4 client_menu
menu server_menu 5 shunt_menu
menu node_menu 1 node_list
menu node_menu 2 node_add
menu node_menu 3 node_pick
menu node_menu 4 node_delete_core
menu node_menu 6 node_show_client
menu node_menu 7 server_edit_config
menu server_ctl_menu 1 systemctl
menu diag_menu 1 show_status_overview
menu diag_menu 2 node_list
menu diag_menu 3 client_status
menu diag_menu 4 client_health
menu sys_kernel_menu 1 update_hysteria
menu sys_kernel_menu 2 sys_kernel_version
menu sys_kernel_menu 3 install_hysteria
menu sys_kernel_menu 4 uninstall_hysteria
menu client_dashboard 1 cli_node_menu
menu client_dashboard 2 cli_node_settings
menu client_dashboard 3 client_ports_edit
menu client_dashboard 4 client_ctl_menu
menu client_dashboard 5 cli_diag_menu
menu client_dashboard 6 client_do_logs
menu client_dashboard 7 cli_kernel_menu
menu client_dashboard 8 bw_menu
menu client_dashboard 9 relay_menu
menu cli_node_menu 1 client_node_import_menu
menu cli_node_menu 2 client_node_list
menu cli_node_menu 3 client_node_switch
menu cli_node_menu 4 client_show_current
menu cli_node_menu 5 client_node_delete
menu cli_node_settings 1 cc_traffic_tune
menu cli_node_settings 2 cli_parrot_toggle
menu cli_diag_menu 1 client_health
menu cli_diag_menu 2 client_do_proxy_probe
menu cli_diag_menu 3 show_status_overview
menu cli_kernel_menu 1 client_kernel_install
menu cli_kernel_menu 2 client_kernel_version
menu client_ctl_menu 1 client_start
menu client_ctl_menu 2 client_stop
menu client_ctl_menu 3 client_restart
menu client_ctl_menu 5 client_do_proxy_probe
menu relay_menu 1 relay_list
menu relay_menu 2 relay_add
menu relay_menu 3 relay_del
menu relay_menu 4 relay_gen_config
menu relay_menu 5 relay_server_set
menu relay_menu 6 relay_start
menu relay_menu 7 relay_stop
menu relay_menu 8 relay_status
menu shunt_menu 1 shunt_show
menu shunt_menu 2 shunt_add_outbound
menu shunt_menu 3 shunt_add_outbound
menu shunt_menu 4 shunt_add_rule
menu shunt_menu 5 shunt_del_rule
menu shunt_menu 6 shunt_clear
menu shunt_menu 7 shunt_add_user_rule
menu server_menu 6 firewall_menu
menu server_menu 7 preset_install_menu
menu firewall_menu 1 panel_cli_run
menu firewall_menu 2 panel_cli_run
menu firewall_menu 3 panel_cli_run
menu firewall_menu 4 pick_free_hop_range
menu node_menu 8 cert_list_menu
menu node_menu 9 node_export_menu
menu relay_menu 9 relay_probe_menu
menu client_menu 1 view_client_config
menu client_menu 2 relay_menu
menu bw_menu 4 bw_apply_to_current
hy2-cli version
hy2-cli status
hy2-cli capabilities
hy2-cli service status
hy2-cli server nodes
hy2-cli server doctor
hy2-cli server certs
hy2-cli server node create
hy2-cli server node delete
hy2-cli server install
hy2-cli server uninstall
hy2-cli server node start
hy2-cli server node stop
hy2-cli server node restart
hy2-cli server config validate
hy2-cli server relay list
hy2-cli server relay probe
hy2-cli server relay mapping list
hy2-cli server relay mapping add
hy2-cli server relay mapping remove
hy2-cli server relay apply
hy2-cli server shunt show
hy2-cli server shunt outbound add
hy2-cli server shunt rule add
hy2-cli server shunt rule delete
hy2-cli server shunt apply
hy2-cli server shunt clear
hy2-cli server auth users list
hy2-cli server node export
hy2-cli server upgrade
hy2-cli server relay server show
hy2-cli server relay server set
hy2-cli client lan show
hy2-cli client lan
VERIFY -->

---

## 7. 一页速查：我想做 X，该点哪里

| 我想… | 菜单 | hy2-cli |
|---|---|---|
| 新装一台服务器（含证书/端口/混淆） | `4 → 3` | — |
| 再开一个入口（第二个端口/域名） | `1 → 1 → 2` | `server node create` |
| 看所有节点和状态 | `1 → 1 → 1` 或 `3 → 2` | `server nodes` |
| 启动/停止某个节点 | `1 → 1 → 3` | — |
| 删掉一个节点 | `1 → 1 → 4` | `server node delete` |
| 把节点导入到手机/Clash | `1 → 1 → 6`（看链接）或 `1 → 1 → 5`（全部导出） | — |
| **中转**：本地端口 → 服务器内网 | `2 → 9 → 5 → 2 → 6`（或 PCC「中继与分流」三段向导） | `server relay mapping add` → `server relay apply`（看：`relay list` / `relay mapping list`） |
| **分流**：某网站走指定代理 / 禁 CN IP | `1 → 5 → 2/3/4` | `server shunt show`（看） |
| **按用户分流**：同一节点不同用户不同出口（内核 ≥2.14.0） | `1 → 5 → 7` | `server shunt rule add --match user` + `server auth users list`（见 §3.27） |
| **升级内核**（带校验与自动回退，失败回旧版本） | `4 → 1`（无回退，仅交互） | `server upgrade --to latest`；只看不做 `--dry-run`（见 §3.29） |
| **体检**：这台机器哪里不对、为什么、怎么修 | —（PCC 顶部「体检」按钮） | `server doctor [--name N]`（只读聚合 14 项） |
| **防火墙**：放行/撤销端口、找空闲端口 | `1 → 6`（防火墙与端口） | `server firewall allow\|deny` / `server ports free` |
| **证书清单**（copy/link、是否落后、被谁引用） | `1 → 1 → 8` | `server certs` |
| **导出某个节点的客户端配置**（四类格式 + 分享链接） | `1 → 1 → 9` | `server node export` |
| 换伪装域名（default） | `1 → 1 → 7` | — |
| 端口被墙，开端口跳跃 | 建节点时选 `y`（无独立菜单） | ❌ |
| 首端口没放行 → 让机器自己放行/撤销 | — | `server firewall allow\|deny --port P`（改前备份规则集，只删自己加的） |
| 本机当客户端出网 | `2 → 1 → 1`（导入链接） | ❌ |
| 查隧道到底通不通 | `2 → 5 → 1`（健康检查） | `status` |
| 换客户端内核 | `2 → 7 → 1` | — |
| 服务端日志落盘 + 每天裁剪 | 跑 `bash log.sh`（root） | ❌ |
| 撤销日志落盘 | 跑 `bash unlog.sh`（root） | ❌ |
| 给 PCC 做面板对接 | — | `capabilities --json` |

---

*本文件由代码核对生成；发现文档与代码不一致，请以代码为准并提 issue/PR 更新本文。*

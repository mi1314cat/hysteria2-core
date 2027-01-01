# PCC-INTEGRATION.md —— hy2-panel-b.sh 契约 + PCC 侧现状

> 读者：要给 PCC（proxy-control-center）加 HY2 功能、或者排查「按钮灰 / 调用报错」的人。
> 所有事实以 `bash hy2-panel-b.sh capabilities` 的输出为准；本文写的是**为什么长这样**。

## 1. 调用形态

```bash
bash /root/catmi/hy2/hy2-panel-b.sh <命令...> [--flags] [--json]
```

- **stdout 只有一行 JSON**，没有 banner、没有进度条、不弹菜单。人类日志一律 stderr。
- 非交互：拿 `flock`（`/tmp/hy2-panel-machine.lock`），不会被 SSH 上开着的交互面板挡死。
- JSON 外形固定：

```json
{"ok": true, "code": "OK", "message": "ok", "data": {...},
 "meta": {"schema": 1, "project": "hysteria2"}}
```

失败同形，`ok:false` + `code` + `message`（人类可读、可直接展示），`data` 尽量给可执行线索：

```json
{"ok": false, "code": "INVALID_ARGUMENT", "message": "缺少 --name", "data": null,
 "meta": {"schema": 1, "project": "hysteria2"}}
```

`code` 是**语义**，退出码是**分类**。两者都要看，别只捕退出码也别只读 message。

## 2. 退出码表

| 退出码 | 含义 | 典型 `code` |
|---|---|---|
| `0` | 成功（含幂等 no-op） | `OK`（`changed:false` 也算成功） |
| `1` | 内部/执行失败，但参数没毛病 | `START_FAILED`、`RESTART_FAILED`、`APPLY_FAILED`、`ROLLED_BACK`、`ROLLBACK_FAILED` |
| `2` | 参数错误 | `INVALID_ARGUMENT`（缺 `--name`、区间非法、`--hop` 与 `--hop-count` 同给） |
| `3` | 不支持 | `UNSUPPORTED`（未知命令、内核版本不够，如 `acl.rules` 需 ≥2.14.0） |
| `4` | 对象不存在 | `NOT_FOUND`（节点 yaml 不存在）、`USER_NOT_FOUND` |
| `5` | 冲突 / 未达预期 | `CONFLICT`（端口被占、降级被拒、预检拒）、`NOT_VERIFIED`、`PARTIAL_APPLY` |
| `6` | 权限不足 | 非 root 却要写主机（防火墙、启停单元、写 yaml） |
| `7` | 缺依赖 | `MISSING_DEPENDENCY`（缺 `hy2-panel-b.sh`、没 systemd、没防火墙后端） |
| `8` | 超时 | 升级/探测超时 |

实测（非 root、无节点时）：

```
$ bash hy2-panel-b.sh server config validate          → INVALID_ARGUMENT  exit 2
$ bash hy2-panel-b.sh bogus                           → UNSUPPORTED       exit 3
$ bash hy2-panel-b.sh server node export --name nope   → NOT_FOUND         exit 4
```

## 3. 命令面（按用途分组）

只读（非 root 大多可跑）：

| 命令 | 给什么 |
|---|---|
| `version` / `status` / `capabilities` | 版本、安装态、能力清单（含 `since`/`options`/`note`） |
| `service.status` | 单元态（primary + 每节点实例） |
| `server.nodes` | 每节点：`listen`/`sni`/`protocol`/`active`/`state`/`unit`/`cert_*`/`obfs`/`auth`/`ech`/`hop`/`ipv6`/`firewall` |
| `server.certs` | 证书/私钥/ECH 密钥：`mode(copy\|link\|selfsigned)`、源路径、`cert_stale`、服务用户可读性 |
| `server.firewall` | 后端（ufw/nft/iptables/none/multiple）、已放行端口、每节点 `first_port_open`/`hop_range_open`、`auto_rules` |
| `server.ports.free` | 连续 N 个空闲端口（`--count/--min/--max/--proto`），复用面板 `pick_free_hop_range` |
| `server.auth.users.list` | 每节点 `auth.userpass` 的**用户名**（绝不回显口令） |
| `server.doctor [--name]` | 14 项只读体检，每项 `level(ok\|warn\|error\|unknown)` + `fix{kind}`；读不到就 `unknown` |
| `server.node.export` | 四类客户端配置 + 分享链接（见 §4.4，**含凭据**） |
| `server.relay.list` / `mapping.list` / `server.show` / `probe` | 中继状态、映射明细、服务端参数、本机到对端可达性 |
| `server.shunt.show` | 出站与 ACL 规则（口令只报有无） |
| `client.list` / `check` / `lan show` | 客户端节点与局域网设置 |

会写（需要 root，写前基本都备份）：

| 命令 | 写什么 / 注意 |
|---|---|
| `server.node.create` | 写 `/etc/hysteria/<name>.yaml`；**创建后不启停服务** |
| `server.node.start` / `stop` / `restart` | 只动 `hysteria-server[-@name].service`；成功判据=轮询到 `active`+`running`+`MainPID≠0` 稳 1.5s，不是 `systemctl` 返回码 |
| `server.node.delete` / `node.remove`（同义） | 先备份到 `/tmp/hy2-node-del-bak` 再删；`default` 节点拒绝 |
| `server.config.validate --name N` | 只校验、不写（见 §4.3） |
| `server.firewall.allow` / `deny` | **唯一会改主机防火墙的两条**；只动带 `pcc-auto-<port>` 标记的规则；云安全组改不到 |
| `server.upgrade` | 内核升级唯一机器入口，带备份/预检/回滚 |
| `server.relay.mapping.add` / `remove` / `apply` / `server.set` | 映射写文件不重启，`apply` 才生效（唯一状态机，失败自动回滚） |
| `server.shunt.outbound.add` / `rule.add` / `rule.delete` / `apply` / `clear` | 备份到 `/tmp/hy2-shunt-bak`，备份失败拒绝写；写完不重启 |
| `client.import` / `remove` / `apply` / `lan set` | 客户端侧 |

### 3.1 生命周期（非交互；hy2-cli 转发面板 `__install` / `__uninstall`）

| 命令 | 说明 |
|---|---|
| `server install [--source-dir DIR] [--skip-kernel] [--kernel-installer FILE\|URL] [--backup-dir DIR] [--log-file F] [--dry-run]` | 铺面板/hy2-cli/presets（先备份被覆盖文件），再运行外部内核安装器（默认官方 `https://get.hy2.sh/`；`--skip-kernel` 只铺面板）。不创建节点、不启停服务。失败回滚本次写入的面板文件。 |
| `server uninstall --yes-i-mean-it [--backup-dir DIR] [--log-file F] [--dry-run]` | 必须显式确认；先备份 `/etc/hysteria`/节点产物/二进制/HY2 unit，备份失败拒绝删除；停/禁用并删 HY2 自己的文件；保留面板/hy2-cli/备份，不碰 nginx/用户外部证书/其它内核。 |
| `status --json` / `capabilities --json` | 状态与能力。capabilities 的 `supported` 按运行时事实门控：未安装、缺二进制、缺面板、面板缺机器入口、缺 systemctl/防火墙工具 → `false` + `reason`；`data.installed/server_installed/client_installed/runtime{}` 给出判据。 |
| `server upgrade [--to latest\|版本] [--dry-run]` | 内核更新的唯一机器入口（备份→校验→预检→替换→重启→验证→失败回滚；不自动升级）。 |

**能力表不再硬编码 true**：`server.node.create/delete/firewall.allow/upgrade` 等在未安装机器上
必须返回 `supported:false` + 明确原因；面板比 hy2-cli 旧（缺机器入口）时同样 `false` 并指明
缺哪个入口。PCC 侧只读 `supported`/`reason` 决定按钮，不要自己猜安装态。

## 4. 真实能力（对着 capabilities 读，别照抄想象）

### 4.1 `server.node.create`（since 2）

一次建**一个**节点，复用面板 `create_server_config` / `node_add_noninteractive`。

```
--name --domain --port --obfs --bandwidth --hop --hop-count --hop-base
--listen-host --ech --ech-mode --ech-domain --ech-public-name
--congestion --bbr-profile --cert --key --cert-mode
```

要点：
- **建完不启动**（先看再动），要起来必须显式 `server.node.start`。
- `--hop 起-止` 与 `--hop-count N` **互斥**（同给 → exit 2）；`--hop-count` 让面板在
  `--hop-base`（默认 10000-65000）里只读探测连续 N 个空闲端口。
- `--cert-mode auto`：源在续期目录（`/home/web/certs`、`~/.acme.sh`、`/etc/letsencrypt/live`）
  → `link`（续期自动跟随，并给 `hysteria` 用户补 ACL）；否则 `copy` 并打印「副本不跟随续期」。
  `link` 做不到就**明确报错**，不静默降级。
- 非法参数一律 exit 2 且**不写任何文件**。

### 4.2 `server.node.remove`（since 2）

`alias_of: server.node.delete`，同一个实现（`node_delete_core`），先备份再删，幂等。

### 4.3 `server.config.validate`（since 2）——**按节点校验，必须 `--name`**

- 包装面板 `validate_node_cfg`，返回 `{ok, errors[]}`，只读。
- HY2 是多节点结构：`/etc/hysteria/config.yaml` 只是 default 节点，**校验必须指定节点**。
  不给 `--name` 不是「校验全部」，而是 `INVALID_ARGUMENT: 缺少 --name` / exit 2（已实测）。
  调用方要校验 N 个节点就循环 N 次，节点名从 `server.nodes` 的 `data.nodes[].name` 取。
- 这也是它和另外三个内核（`config.validate` 一份配置）最容易搞混的地方：
  **HY2 的校验单位是节点，不是一个配置文件**。

### 4.4 `server.node.export`（since 12）——导出的是**含凭据的分享链接**

- 只读、非 root 可跑。从节点 yaml + 本机证书/指纹/obfs/ECH 生成四类客户端配置：
  `hysteria`（原生 yaml）/ `mihomo`（proxies 片段）/ `sing-box`（outbounds）/ `xray`（整份配置）
  / `share-url`（`hysteria2://…`）/ `all`。
- 凭据默认脱敏（`--reveal` 才给完整），但 **`share_url` 例外**：链接里必须是完整
  「用户名:口令」才能用，因此 `data.contains_credentials=true` + `warnings` 标注《请勿公开》。
- `auth.type=userpass` 的节点：不给 `--user` → `NEED_USER`/exit 2 且不造半脱敏废链接；
  给了不存在的用户 → `USER_NOT_FOUND`/exit 4。

**PCC 因此拒绝下发 —— 这是设计决定，不是 bug**：

PCC 的 MCP 层承诺「导出不含密钥」，而 HY2 的导出产物本质就是凭据。所以
`server/pcc/mcp_tools.py::node_export` 里对 hysteria2 直接抛
`409 unsupported: "hysteria2 的导出是分享链接（含凭据），MCP 不下发；请在内核面板里导出"`；
即使内核返回了带 `secrets_included` 的东西，也会拒回给 Agent。
后果要认：**Agent/对话侧永远拿不到 HY2 的链接**，这是刻意的；需要链接的人走
PCC Web 的分享抽屉（受 `rw` scope + 权限保护）或内核面板本身。
另外导出结果里没有 `nodes[]` 白名单结构，所以「导出节点清单」这个语义对 HY2 不成立。

### 4.5 PCC 侧：HY2 是四核里机器接口最全的那一个

PCC 在 `node_run`（一键建节点）里对四个内核做了实测分级
（`server/pcc/node_run.py` 顶部注释就是证据出处）：

| 内核 | `server.node.create` | node_run 怎么建 |
|---|---|---|
| **hysteria2** | `supported:true` | 走 hy2-cli `server node create`（名字/端口/证书都能传） |
| xray / mihomo / sing-box | `supported:false` | 只能跑各自的原生「全协议批处理」入口，单协议会被明确拒绝 |

因此 `node_run` 里 HY2 有**专门的 create/start 路径**：
1. `hy2-cli server ports free --count 1` 先挑空闲端口（`_hy2_free_port`）；
2. `hy2-cli server node create`（`batch._fill_hy2` 组装 argv）；
3. `batch._validate(..., node_name=...)` **按节点**校验；
4. 因为 create 明确返回「不启动」，PCC 必须自己补 `hy2-cli server node start`，
   且成功判据是 **`state=OK` 且 `final_state=active` 两者同时满足**，
   再用 `readers.hy2_node_instances()` 回读实例态（「发了命令」≠「起来了」）。

### 4.6 已知问题：`manifests/projects/hysteria2.json` 的 `args` 为空

现状（`proxy-control-center@0ba7576` 的 `manifests/projects/hysteria2.json`，由
`scripts/build_manifests.py::hysteria2()` 生成）：

- 所有 `exec.kind=pty` 的动作都是 `{_scripts}/hy2-panel-b.sh`，其中
  **`core.install.server` / `core.update_kernel` / `node.create` / `node.delete` /
  `node.batch_create` / `core.uninstall.server` 的 `args` 是空数组**；
  只有 `panel.open`（`["server"]`）、`panel.open.client` / `core.install.client`（`["client"]`）带子命令。
- 后果：PCC 前端按 `role`/`scope` + `args` 渲染「这条动作会执行什么命令」时，
  空 args 渲染成一条**看不出会进哪个菜单**的命令（`hy2-panel-b.sh` 裸调用 = 主菜单），
  这就是常说的「`--role`/`--scope` 渲染异常」：两个字段只用于**动作归属与分组**，
  它们**不会**被翻译成 argv，而 `hy2-panel-b.sh` 也不接受 `--role`/`--scope` 这类参数
  （它只认 `server` / `client` / `__node_*` 等机器入口，见面板 `main()` 的 `case`）。
- 空 args 里有**一部分是故意的**，不要「修」成传子命令：
  - `core.install.server` / `core.update_kernel` / `core.uninstall.server`：内核安装与「卸载全部」
    只在主菜单 `4) 系统与内核` 下，`server_menu` 里没有；而且 `server_menu` 的 `0) 返回`
    是 `return`，直接把用户甩出面板 → 传了 `server` 反而把用户困在没有卸载项的菜单里。
  - `node.create` / `node.delete` / `node.batch_create`：上游只有交互提问，没有 argv 形态。
- 现状结论：**要机器接口就用 hy2-cli（`server.node.*`），要菜单就接受裸调用主菜单**。
  别指望 manifest 的 args 能表达「进第几层菜单」；也不要为了预览好看去伪造 args。

## 5. 部署链路（面板与 hy2-cli 同一条 vendor 分发）

HY2 是四核里**唯一**「内核安装器不会下发 hy2-panel-b.sh」的内核（面板只读 `$INSTALL_DIR/hy2-panel-b.sh`）。
所以 PCC 自己带发布产物：

```
kernel-projects/hysteria2-core (干净工作树, commit C)
        │  ＰＣＣ仓库: bash scripts/sync_vendor_cli.sh   ← 只复制+算 sha，绝不改内容
        ▼
pcc/vendor/hy2-cli/hysteria2/{hy2-panel-b.sh, hy2-panel-b.sh}      ← 发布产物，不是源码
        │  sources.json 记录 repo/commit/bytes/sha256
        ▼
安装/更新 PCC 时: python3 server/pcc/pcc-dist.py dist --role server|client
        ▼
/root/catmi/hy2/{hy2-panel-b.sh, hy2-panel-b.sh}（原子替换，旧文件留 .bak-<epoch>）
```

规则：
- 目标目录**只从 manifest 解析**（`project.roles.<role>.install_dir`），不硬编码 `/root/catmi/*`；
  目录不存在/为空 = 该内核没装 → `skip-absent`/`skip-empty`，不报错。
- 同 sha256 不覆盖（不刷 mtime）；语法不过 `bash -n` → `skip-syntax`。
- 推送面板比推 hy2-cli 多一条闸门：文件里必须有 `__HY2_JSON__` 标记（2.1.6+ 的机器入口），
  否则**拒绝落地**（`skip-no-marker`）——宁可不给面板，也不放一个让 hy2-cli 静默进交互菜单的老面板。
  缺面板时 hy2-cli 的写命令会回 `MISSING_DEPENDENCY: 缺少可用的 hy2-panel-b.sh`/exit 7。
- 分发失败永远只是 warn，**不能把 PCC 安装带下来**。
- 核对：`proxyctl hy2-cli status [--probe]` 看「发布版 revision / 目标机是否一致 / sha256」。

## 6. 一条链上的典型取证（PCC 报「不可用」时按序查）

```bash
# 1) 文件在不在、是不是发布版
ls -l /root/catmi/hy2/{hy2-panel-b.sh,hy2-panel-b.sh}; grep -c __HY2_JSON__ /root/catmi/hy2/hy2-panel-b.sh
# 2) 契约在不在
bash /root/catmi/hy2/hy2-panel-b.sh version; bash /root/catmi/hy2/hy2-panel-b.sh capabilities | head -5
# 3) 面板在不在（缺面板 = 所有写命令 exit 7）
bash /root/catmi/hy2/hy2-panel-b.sh server config validate --name default
# 4) 节点与健康
bash /root/catmi/hy2/hy2-panel-b.sh server nodes --json
bash /root/catmi/hy2/hy2-panel-b.sh server doctor --name default --json
# 5) PCC 侧发布版对齐
python3 <pcc>/server/pcc/pcc-dist.py status --probe --json
```

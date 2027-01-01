# PROJECT.md —— hysteria2-core 是什么、怎么装、怎么发版

> 面向：接手这个仓库的人。读完应该能回答「这仓库里哪些是活的」「装到机器上是什么形态」
> 「改完怎么发出去」「不连真机能验什么」。
> 与 PCC 的对接细节另见 [`PCC-INTEGRATION.md`](PCC-INTEGRATION.md)，日常维护见 [`MAINTAINER.md`](MAINTAINER.md)。

## 1. 定位

这是一个**单文件 shell 面板项目**，不是 Python/Go 服务：

- `hy2-panel-b.sh`（现行版，v2.1.6）：Hysteria 2 服务端多节点面板 + 客户端面板。
  人用是交互菜单，机器用是 `__HY2_JSON__` 非交互入口（见 `main()` 里的 `HY2_ARGV_PARSE_BEGIN`）。
- `hy2-panel-b.sh`（适配层）：**不实现任何配置生成**。写命令一律转交面板既有函数
  （`create_server_config` / `node_delete_core` / `validate_node_cfg` / `shunt_*_core` …），
  自己只负责「argv → 单行 JSON → 退出码」，是 PCC 这类外部调用方的稳定接口。

一句话边界：**面板是真源，hy2-cli 是壳，PCC 是调用方**。改行为去面板，别在 hy2-cli 里另写一套判定。

## 2. 目录结构

```
/                       ← 可执行产物必须在仓库根，这是生产约定（见 src/README.md）
├── hy2-panel-b.sh      ← 现行面板（43 万字节单文件，被 curl|bash 直接执行）
├── hy2-panel-b.sh             ← 机器适配层，JSON 契约 + 退出码
├── fast-hy2.sh         ← 快速装内核，不装面板
├── log.sh / unlog.sh   ← 给服务端加/撤 systemd 日志 drop-in（幂等）
├── VERSION             ← 项目版本（当前 2.1.6），与面板 banner 同源
├── install-preset.sh   ← 无交互预设安装（--profile 一整套；契约 §10）
├── presets/            ← defaults.conf / profiles.conf（四档组合表，唯一真源）
├── tools/              ← check_preset_install.sh 等只读门禁脚本
├── README.md           ← 对外说明（命令面在这里，最全）
├── docs/
│   ├── PROJECT.md            ← 本文
│   ├── PCC-INTEGRATION.md    ← hy2-cli 契约 + PCC 侧现状
│   ├── MAINTAINER.md         ← 改代码/发版/验证的操作手册
│   ├── FEATURES.zh.md        ← 逐功能「文件:行号」清单（体量大，是审计对象）
│   ├── ECH-GATE.md           ← ECH 客户端闸门实测
│   ├── XRAY-HY2-EXPORT.md    ← xray 侧导出的坑
│   └── check-features.sh     ← 校验 FEATURES.zh.md 声明是否与代码一致（只读）
└── src/README.md       ← 占位：为什么**不**搬家
```

`src/` 只有说明，没有代码。原因写在 `src/README.md` 里：`catmihy2` 快捷方式、systemd 单元、
`/etc/hysteria/<name>.yaml`、`/root/catmi/hy2` 产物路径全部写死指向仓库根，
搬文件会同时打断存量机器。

## 3. 安装

```bash
# 1) 主菜单（交互，最常用）
bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/hy2-panel-b.sh)

# 2) 按角色直达（PCC / 快捷方式用，不再问「服务端还是客户端」）
bash hy2-panel-b.sh server     # → server_menu
bash hy2-panel-b.sh client     # → client_dashboard
bash hy2-panel-b.sh            # 无参/未知参 → 主菜单（旧行为不变）

# 3) 装过面板的机器有快捷方式，参数透传
catmihy2 server | catmihy2 client | catmihy2
```

### 3.1 无交互预设安装（PCC / CI）

```bash
bash /root/catmi/hy2/install-preset.sh --list-profiles                   # 四档及每档组合
bash /root/catmi/hy2/install-preset.sh --profile recommended --dry-run   # 只打印将做什么
bash /root/catmi/hy2/install-preset.sh --profile recommended             # 真正安装
bash /root/catmi/hy2/install-preset.sh -f my.conf --profile mine --json  # 自定义档 / 机器调用
```

`--profile minimal|recommended|loopback|full`（四档；`--profile` 与 `--preset` 互斥），
`-f FILE` 覆盖默认值/追加自定义档，`--json` 给机器调用（stdout 单 JSON、日志 stderr）。
hysteria2 走 UDP/QUIC，**nginx 与 Cloudflare(Argo) 都反代不了**：`--cdn nginx|argo` 在本内核
一律退 3，`loopback` 只是只听 `127.0.0.1` 的回源档。面板入口：`1 服务端 → 7`。

落地形态（生产机约定，别改）：

| 东西 | 位置 |
|---|---|
| default 节点 | `/etc/hysteria/config.yaml` + `hysteria-server.service` |
| 其它节点 | `/etc/hysteria/<name>.yaml` + `hysteria-server@<name>.service` |
| 导出产物 | `/root/catmi/hy2/nodes/<name>/{client.yaml,share.txt}`、`bw.env` |
| 面板/适配层 | `/root/catmi/hy2/hy2-panel-b.sh`、`/root/catmi/hy2/hy2-panel-b.sh` |
| 快捷方式 | `/usr/local/bin/catmihy2`（从 `main` 拉 `hy2-panel-b.sh`） |

### 3.2 非交互安装/卸载/状态

本仓库没有 `install.sh`，也**不伪造一个**：内核二进制由外部官方安装器
`https://get.hy2.sh/`（或 `--kernel-installer FILE|URL`）安装，仓库只负责把面板/hy2-cli/
presets 铺到安装根。机器入口（hy2-cli 转发到面板 `__install` / `__uninstall`）：

```bash
bash hy2-panel-b.sh server install [--source-dir DIR] [--skip-kernel] \
     [--kernel-installer FILE|URL] [--backup-dir DIR] [--dry-run] [--json]
bash hy2-panel-b.sh server uninstall --yes-i-mean-it [--backup-dir DIR] [--dry-run] [--json]
bash hy2-panel-b.sh status --json
bash hy2-panel-b.sh server upgrade --to latest --dry-run --json      # 内核更新（已有回滚状态机）
```

- 安装只铺面板/hy2-cli/presets（先备份被覆盖文件），再调用外部内核安装器；不建节点、不启停服务。
  建节点仍必须显式 `--port` + `--domain` 或 `--cert/--key`（本内核无 schema）。
- 卸载必须显式 `--yes-i-mean-it`；先备份 `/etc/hysteria`、节点产物、内核二进制、HY2 unit
  到 `--backup-dir`（默认 `/var/backups/hy2/<UTC>-uninstall`），备份失败拒绝删除。
  只删 HY2 自己的文件；保留面板/hy2-cli/备份，不碰 nginx、用户外部证书、其它内核。
- 失败处理：安装失败回滚本次写入的面板文件；卸载删除/复核失败自动从备份回滚并复核；
  日志默认落在备份目录（`install.log` / `uninstall.log`，可用 `--log-file` 覆盖）。
- 状态：`hy2-cli status`（节点/服务/安装态）；`capabilities` 的 `supported` 按运行时事实
  （已安装/二进制/面板机器入口/systemctl/防火墙工具）判定，缺什么就 `false` + `reason`。

## 4. 更新

| 想更新什么 | 怎么做 | 备注 |
|---|---|---|
| 面板脚本本身 | 重跑一遍 `bash <(curl ... hy2-panel-b.sh)` | 会覆盖 `/root/catmi/hy2/` 与 `catmihy2` |
| 内核二进制 | 面板 `4) 系统与内核 → 1) 内核安装/升级` | 交互路径**不备份不回退** |
| 内核二进制（要退路） | `bash hy2-panel-b.sh server upgrade --to latest [--dry-run]` | 备份→校验→预检→原子替换→验证→失败自动回退；**绝不自动升级** |
| hy2-panel-b.sh | PCC 的 `pcc-dist.py dist --role server`（vendor 分发） | hysteria2 的内核安装器**不会**下发 hy2-panel-b.sh，见 PCC-INTEGRATION |
| legacy 机器 | 重跑一次面板即把 `catmihy2` 指向 `hy2-panel-b.sh` | `hy2-panel.sh` 已移除 |

## 5. VERSION 与分支约定

- `VERSION` = `2.1.6`，是**发布版本**；面板 banner、`hy2-cli version` 的 `project_version` 都读它。
- 分支：
  - `main`：发布分支。PCC 的 `vendor/hy2-cli/sources.json` 记录的就是 `main` 的 commit + sha256。
  - `pcc/2.1-min-fixes`：2.1 适配期的补丁分支（PCC 联调期间的临时修复）。**不是发布源**，
    除非明确说要在它上面出包。
- 约定：
  1. 一次发版只改一次 `VERSION`，并且**与代码同 commit**；vendor 复制的是 commit 快照，
     版本号与内容不一致会让「机器上是哪一版」无法判断。
  2. 内核仓库工作树必须干净才能同步 vendor（`sync_vendor_cli.sh` 会直接拒绝脏树）。
     文档改动也算脏 —— 先 commit 再发版。
  3. hy2-cli 的 `capabilities` 里 `schema: 1` 是契约版本；加命令时加 `since: N`，不改老键的语义。

## 6. 不连真机能测什么

改完必过（语法/文档/能力门禁；只在临时伪根里跑，不碰 `/etc/hysteria`）：

```bash
bash -n hy2-panel-b.sh          # 语法
bash -n hy2-panel-b.sh
bash docs/check-features.sh     # FEATURES.zh.md 里声明的菜单键/hy2-cli 命令是否真的存在（读文件，不执行面板）
bash hy2-panel-b.sh version            # project_version / schema / installed
bash hy2-panel-b.sh capabilities       # 能力面（JSON，用它核对 supported/since/options）
bash tests/test_panel_server_status.sh          # 面板状态聚合/catmihy2 幂等（假 systemctl）
bash tests/test_capabilities_truth.sh           # capabilities 运行时门控（未安装/缺面板/旧面板）
bash tests/test_lifecycle_noninteractive.sh     # install/uninstall 备份/回滚/日志（伪根隔离）
```

只读、非 root 可跑的探测（本机装了才有效果）：

```bash
bash hy2-panel-b.sh status --json
bash hy2-panel-b.sh server nodes --json
bash hy2-panel-b.sh server ports free --count 10 --json
bash hy2-panel-b.sh server doctor --name default --json
```

真实的启停/建节点/导出必须在生产机（RN）上验，步骤见 `MAINTAINER.md` §4。

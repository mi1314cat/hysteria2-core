# MAINTAINER.md —— 改什么、发什么、怎么验

> 面向：动手改这个仓库的人。所有命令都在仓库根执行。
> 边界：**行为改面板，接口改 hy2-cli，发布走 vendor**。三条别混。

## 1. 动手前

```bash
cd /path/to/hysteria2-core
git status            # 必须干净；发版同步 vendor 也会拒绝脏树
cat VERSION           # 2.1.6
bash -n hy2-panel-b.sh && bash -n hy2-panel-b.sh
bash docs/check-features.sh      # 0 = 文档声明与代码一致
```

## 2. 场景：面板新增一个功能

1. 找现有实现，别新起炉灶：菜单项要挂到 `server_menu` / `client_dashboard` / `node_menu`
   里已有的 `case` 分支，核心逻辑写成 `*_core()` 函数（`hy2-cli` 与菜单共用同一份）。
2. **别破坏机器入口契约**（PCC 全靠它）：
   - `main()` 里 `HY2_ARGV_PARSE_BEGIN/END` 的 `case` 是 argv 入口，未知参数必须落回主菜单；
   - 机器分支必须继续走 `_hy2_machine_dispatch`；
   - stdout 只允许 `__HY2_JSON__<一行 JSON>`，人类日志/报错一律 stderr（`_hy2_emit_json`）。
     往 stdout 多打一个 `echo`，PCC 侧就是解析失败。
3. 在 `docs/FEATURES.zh.md` 里登记（菜单路径用 `<!-- VERIFY menu … -->` 块，
   命令用 `hy2-cli …`），然后 `bash docs/check-features.sh` 必须 0 退出。
   文档里写的 `文件:行号` 会被检查是否越界。
4. 若新功能需要 `root`/会重启服务，在 `hy2-cli` 的 capabilities 里如实写
   `root_required` / `restarts_service` / `idempotent`，别默认「像只读一样安全」。

## 3. 场景：改 hy2-cli 能力（加命令 / 改语义）

1. 命令行**只做参数解析 + 转交**，判定逻辑回到面板函数。写命令一律：
   先备份 → 原子写 → 若需生效再重启并**轮询确认 active** → 失败回滚。
2. `capabilities` 输出必须同步：`supported`、`since: <新 rev>`、`options[]`、`defaults{}`、
   `note`（写清「备份到哪 / 幂等 / 失败退出码 / 不重启还是重启」）。
   `since` 只增不改；老键语义不许变（PCC 按它判有没有）。
3. **更新 doctor 的 EXPECTED 清单**：`hy2-panel-b.sh` 里 `ck_versions()` 的 `EXPECTED` 元组是硬编码的
   「安装目录那份 hy2-cli 该有的能力」。新增命令不加进去 → `server doctor` 会在 `hy2-cli.version`
   报「安装目录的 hy2-panel-b.sh 是旧版：缺 N 项能力」，PCC 上表现为莫名灰按钮。
4. 自查：

```bash
bash hy2-panel-b.sh capabilities | python3 -c 'import json,sys;d=json.load(sys.stdin);print(sorted(d["commands"]))'
bash hy2-panel-b.sh bogus; echo "exit=$?"            # 未知命令应 UNSUPPORTED/3
bash hy2-panel-b.sh server config validate; echo "exit=$?"   # 应 INVALID_ARGUMENT/2
```

## 4. 场景：发版并同步 vendor（PCC 侧发布产物）

顺序不能反，否则发出去的是半成品：

```bash
# ① 内核仓库：改版本号 + 提交（工作树必须干净）
$EDITOR VERSION                    # 2.1.6 → 2.1.7（示例）
git add -A && git commit -m "release: v2.1.7"
git status                         # 必须 clean
bash -n hy2-panel-b.sh && bash -n hy2-panel-b.sh && bash docs/check-features.sh

# ② PCC 仓库：复制到 vendor（只复制+算 sha256，绝不改内容）
cd /path/to/proxy-control-center
bash scripts/sync_vendor_cli.sh   # 四个内核一起做；任一内核脏树就整体拒绝
git diff --stat vendor/hy2-cli/       # 期望只看到 hysteria2/{hy2-panel-b.sh,hy2-panel-b.sh} + sources.json
git commit -am "chore(release): vendor hy2-cli 跟随 v2.1.7"
```

要点：
- `vendor/hy2-cli/` 是**产物**，改那里没有意义；`sources.json` 记录 repo/commit/bytes/sha256，
  `proxyctl hy2-cli status` 靠它显示「发布版 revision」。
- 面板与 hy2-cli **必须同 commit** 复制：hy2-cli 的写命令要面板里的 `__HY2_JSON__` 入口，
  版本错配就是 `MISSING_DEPENDENCY`。
- 分发落地时还会再过一次 `bash -n` 与 `__HY2_JSON__` 标记检查；不合格 → `skip-syntax` /
  `skip-no-marker`，机器上保持旧版（不会坏，但也不会有新能力）。

## 5. 场景：RN 上验证（装完 / 发版后）

按「只读 → 写 → 回滚」的顺序，命令都可直接粘贴（`N` 换成真实节点名）：

```bash
K=/root/catmi/hy2/hy2-panel-b.sh

# 0) 分发是否正确
python3 <pcc>/server/pcc/pcc-dist.py status --probe --json | head -40
ls -l /root/catmi/hy2/{hy2-panel-b.sh,hy2-panel-b.sh}
grep -c __HY2_JSON__ /root/catmi/hy2/hy2-panel-b.sh     # ≥1

# 1) 契约与能力
bash $K version
bash $K capabilities | head -5
bash $K status --json

# 2) 只读事实
bash $K server nodes --json | python3 -m json.tool | head -40
bash $K server doctor --name N --json | python3 -m json.tool | head -60
bash $K server ports free --count 10 --json

# 3) 写路径（先手放行端口再建；建完不启动是设计）
bash $K server node create --name rnhy2-1 --hop-count 10 --domain example.com
bash $K server config validate --name rnhy2-1        # 必须给 --name
bash $K server node start --name rnhy2-1             # final_state=active 才算成功
bash $K server node export --name rnhy2-1 --format share-url --reveal
bash $K server node remove --name rnhy2-1            # 收尾，备份在 /tmp/hy2-node-del-bak
```

验收判据（别只看命令返回 0）：
- `create` → `data.started == false`，且 `/etc/hysteria/rnhy2-1.yaml` 出现；
- `validate` → `ok:true`（失败要给 `errors[]`，不是空 message）；
- `start` → `data.final_state == "active"` 且 `data.enabled` 已置；
- `export` → `data.contains_credentials == true`，且**别把链接贴进群/工单**；
- `remove` → 再 `server nodes` 已无该节点、单元已停。

## 6. 已知坑（踩过的，不是理论）

### 6.1 官方样本占位 default 不是真节点（2.2.2 已根治登记/状态污染）

- 面板建命名节点是 `<name>.yaml` + `hysteria-server@<name>.service`；官方安装器
  另会留样本 `/etc/hysteria/config.yaml`（`your.domain.net`/`your@email.com`，
  listen 被注释→默认 UDP 443），按它启动必 FATAL/撞 443。
- 2.2.2 起：样本占位不登记为 default 节点——`status`/`server nodes`/`doctor`/
  面板状态只反映真节点，样本单列 `placeholder_default{counted:false}`；
  `config validate --name default` 对样本报 NOT_FOUND，不报假失败项；
  节点启停拒绝启样本。安装/更新/机器 install 时自动隔离：样本移为
  `config.yaml.placeholder-bak-<时间>`（不删）+ 裸单元 stop/disable/reset-failed
  （单元文件保留，`@` 真节点不动），开机不再误启。
- 真 default 节点（非占位 config.yaml）不受影响，仍用裸单元。

### 6.2 没配 `trafficStats` 就读不到流量 —— 这是内核侧的硬前提

- 面板生成的节点 yaml 里**没有** `trafficStats` 块，Hysteria 也就不会开 `/traffic`、`/online`。
  结果：PCC 的用量视图对 HY2 返回 `supported:false`
  （原因原文：「未配 trafficStats（需在 yaml 加 `trafficStats: listen/secret` 并重启）」），
  不是 0、也不是「暂无数据」——**读不到就如实说读不到**。
- 要真读：手工给节点 yaml 加 `trafficStats: {listen: 127.0.0.1:9999, secret: <随机>}` 并重启单元；
  即便配了，Hysteria 的 client id 恒为 `user`，**只有聚合、没有按用户/按节点的明细**。
- 注意副作用：手工改 yaml 会与面板「下次保存」冲突；改前先 `cp` 一份，
  并且记住 `server node create` 不会带上这个块。

### 6.3 其它容易踩的

| 现象 | 原因 / 处理 |
|---|---|
| 所有写命令 exit 7 `MISSING_DEPENDENCY: 缺少可用的 hy2-panel-b.sh` | 安装目录只有 hy2-cli，没有面板 → PCC 重新 `pcc-dist.py dist`，或重跑面板 |
| doctor 报「安装目录的 hy2-panel-b.sh 是旧版：缺 N 项能力」 | 忘了同步 `ck_versions()` 的 `EXPECTED`，或机器上还是旧包 |
| `server node export` 不给 `--user` 就 exit 2 | userpass 节点必须指定用户（`NEED_USER`），不是 bug |
| `server config validate` 直接 exit 2 | 少了 `--name`；HY2 的校验单位是节点 |
| `acl.rules` 写不进去 / `UNSUPPORTED` exit 3 | 内核 <2.14.0 会**静默忽略** `acl.rules`，hy2-cli 硬闸拒绝写；先升级内核 |
| 面板菜单「0) 返回」直接退出面板 | 按角色直达（`server`/`client`）进入的菜单返回即 `return` 回 `main()`，不会再回主菜单 |
| 云安全组没放行，主机 ufw 已 allow 仍连不上 | `server.firewall.allow` 只改主机；云控制台要自己开（端口跳跃要整段 UDP） |
| 端口跳跃只放行首端口不够 | 主机侧只需首端口（内核 PREROUTING REDIRECT），云安全组需要整段 |
| `systemctl start` 返回 0 但节点没起来 | 端口被占会立刻 FATAL；只能信 hy2-cli 的轮询判据（active+running+MainPID≠0 稳 1.5s） |
| 升级/改造后 PCC 按钮全灰 | 先 `hy2-cli capabilities` 看 `supported`，再看 `server nodes` 里的 `auth_source` 是否 `unavailable` |

## 7. 不要做的事

- 不要把 `hy2-panel-b.sh` / `hy2-panel-b.sh` 搬进 `src/`（快捷方式、systemd 单元、PCC 分发路径全写死）。
- 不要在 hy2-cli 里另写一份 YAML 解析/证书判定（面板有 `node_auth_detail` / `node_cert_*`，重复实现必然漂移）。
- 不要在 `vendor/hy2-cli/` 里直接改文件。
- 不要在没有 dry-run 的情况下跑 `server upgrade`；也不要把 `--reveal` 的导出结果贴进任何公开位置。
- 不要 `rm -rf /etc/hysteria` 来「清理节点」——那是删全部节点+自签证书+ECH 密钥，不可恢复。

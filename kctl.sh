#!/usr/bin/env bash
# ============================================================================
# 正式契约: kctl.sh 是 PCC 调 HY2 的唯一机器接口（2026-12-30 定版保留），
# PCC 只调本契约、不碰内部实现。面板原生 CLI (hy2-panel-b.sh) 是终端入口，
# 两者同源实现；kctl 不废弃、不移除，能力以 capabilities 为准。
# ============================================================================
# kctl.sh —— hysteria2-core 的统一 CLI 薄适配层（PCC Core CLI v1.0）
#
# 设计约束（严格遵守）：
#   * 本文件**不实现**任何配置生成 / 证书 / 服务控制逻辑；
#   * 只做三件事：参数校验 → 读本项目已有产物/系统状态（写命令转交面板既有函数）→ 输出 JSON；
#   * 绝不 source hy2-panel*.sh / fast-hy2.sh（它们末尾直接 main "$@"）：
#     写命令以**独立进程 + 机器入口**调用 `hy2-panel-b.sh __node_create|__node_delete|__config_validate`
#     （机器入口不打印 banner、不写 catmihy2、不进交互菜单，复用 create_server_config /
#      node_delete_core / validate_node_cfg 等既有实现）；
#   * HY2 只有服务端写能力（节点级）；客户端 / 服务控制仍为 UNSUPPORTED。
#
# ★ 可 source 约束（V-66 / V-67 / V-68）：
#   本文件允许被外部脚本 source 后调用 main()，因此必须做到
#     (a) 顶层**不产生任何变量赋值或 shell 选项变更**，只定义函数；
#     (b) main() 自行保存/恢复 $- 与 pipefail，结束时不污染调用方；
#     (c) _json_fail 只 return 不 exit（sourced 时 exit 会杀掉调用方 shell），
#         进程退出码由「直接执行时脚本状态 = main 的返回值」保证。
#   验证方式：
#     bash -c 'source ./kctl.sh; main version --json; echo rc=$?; echo flags=$-'
#     bash -c 'source ./kctl.sh; source ./kctl.sh; echo survived'
#
# 用法：
#   kctl.sh version [--json]
#   kctl.sh capabilities [--json]
#   kctl.sh status [--json]
#   kctl.sh service status [--json]
#   kctl.sh service start|stop|restart          -> UNSUPPORTED
#   kctl.sh server nodes [--json]               -> 节点列表 (只读; 含 cert_mode/cert_source/cert_stale,
#                                                  ech{...config_list...}, hop{...}, ipv6{quic_risk...})
#   kctl.sh server certs [--json]               -> 证书清单 (只读; copy|link、源路径、是否可读、是否落后于源)
#   kctl.sh server firewall [--json]            -> 防火墙探测 (只读; backend/ports_open/hop_range_open/notes
#                                                  /auto_rules[])
#   kctl.sh server firewall status [--name N] [--json]  -> 防火墙治理状态 (只读; 探测 catSafety/ufw/nft/iptables/firewalld; 输出 backend/writable/reason/notes)
#   kctl.sh server firewall plan --op allow|deny --port P [--proto tcp|udp|both] [--name N] [--json]
#       -> 只读 plan: 复用同一份探测计算 backend/将执行动作/风险; 不写规则、不调用 allow/deny
#   kctl.sh server firewall allow --port P [--proto udp|tcp|both] [--comment X] [--json]
#   kctl.sh server firewall deny  --port P [--proto udp|tcp|both] [--json]
#       -> **唯一会改主机防火墙的两条命令**(server 写能力)。先探测后端再动手, 逐后端报告:
#          ufw → ufw allow/delete <port>/<proto> comment pcc-auto-<port> (带标记, 幂等)
#          nftables → 只建/改**独立表 inet pcc_auto**, 绝不碰别人的表/链
#          iptables → -I INPUT ... -m comment --comment pcc-auto-<port> (便于回收)
#          multiple → 每个生效后端各做一次; none → NO_FIREWALL/exit 7
#          只放行**单个端口**(区间 → exit 2, "只传首端口即可"); allow 后必须复查规则真的在
#          (复查不到 NOT_VERIFIED/exit 5); deny 只删 pcc-auto 标记的规则, 不动用户自己的规则
#          改前把规则集快照到 /tmp/pcc-fw-backup/<UTC>-<action><port>/
#          退出码: 0 OK / 2 参数(含区间) / 5 部分成功或复查未通过 / 6 非 root / 7 没后端 / 1 全失败
#   kctl.sh server ports free --count N [--min 10000] [--max 65000] [--proto udp|tcp|both] [--json]
#                                               -> 只读探测连续 N 个空闲端口 (供 PCC "填个数自动挑")；
#                                                  复用面板 pick_free_hop_range (唯一实现)；
#                                                  data{range,start,end,count,scanned_ms,skipped[],methods[]};
#                                                  找不到 → CONFLICT/exit 5 + 建议(换 min/减小 count)；
#                                                  非 root 可跑 (只 bind 探测, 不常驻、不写文件)
#   kctl.sh server node create --name N --port P (--domain D | --cert C --key K) [--obfs PW] [--bandwidth up:down]
#                               [--hop 起-止 | --hop-count N [--hop-base 起-止]] [--listen-host ::|0.0.0.0|IP]
#                               [--ech on|off | --ech-mode off|own|public] [--ech-domain D] [--ech-public-name P]
#                               [--congestion bbr|reno] [--bbr-profile standard|aggressive|conservative]
#                               [--cert-mode copy|link|auto] [--json]
#     --hop-count N (1-100): 只填个数, 面板自动在 --hop-base(默认 10000-65000, 即"五位数以上")里
#                            找连续 N 个空闲端口; 与 --hop 互斥(exit 2); 找不到 → CONFLICT/exit 5
#                            + 建议(换基准/减小 N); 给了 --port 时只试"从该端口起连续 N 个",
#                            被占 → exit 5 建议换端口
#     --ech-mode public: 需 --ech-domain, 校验该域名 HTTPS 记录的 ech= 就是本节点 configList;
#                        域名没发布 ECH → exit 2; 发布的是别人的密钥(如 Cloudflare) → exit 5
#   kctl.sh server node delete --name N [--json]        （幂等；备份到 /tmp/hy2-node-del-bak）
#   kctl.sh server node remove --name N [--json]        （delete 的别名）
#   kctl.sh server node start|stop|restart --name N [--json]
#       -> 单元: default → hysteria-server.service, 其余 → hysteria-server@<name>.service
#          start/restart 必须轮询 is-active (0.5s×10s) 看到 active 才算成功, 否则带内核
#          FATAL 原文 (journalctl -u <unit> -n 20) + final_state 返回 (code=START_FAILED/RESTART_FAILED);
#          stop 幂等 (本来没跑 → ok:true changed:false), 不 disable
#   kctl.sh server relay probe --host H --port P [--proto tcp|udp] [--json]
#       -> 在**本机**测目标可达性: TCP 真建连接; UDP 只证明去程包已发出 (诚实标注)
#   kctl.sh server config validate --name N [--json]    -> {ok, errors[]}
#   kctl.sh server relay list [--json]                  -> 中继配置结构 (只读, 非 root 可跑)
#   kctl.sh server relay mapping list [--json]          -> 映射明细 (index/local/remote/proto/enabled)
#   kctl.sh server relay mapping add --local <port|host:port> --remote <host:port> [--proto tcp|udp]
#   kctl.sh server relay mapping remove (--index N | --local P)
#       -> 写 $INSTALL_DIR/relay.conf (格式 "tcp 127.0.0.1:8080 10.0.0.6:80");
#          local 1-65535 且本机端口必须空着 (复用 pick_free_hop_range 的探测口径);
#          重复映射幂等 (added:false + exit 0); 同 local 不同 remote → CONFLICT/exit 5;
#          写前备份 relay.conf 到 /tmp/hy2-relay-bak (备份失败拒绝写);
#          remove 越界/不存在 → exit 4; 非 root → exit 6
#   kctl.sh server relay apply [--json]
#       -> 重新生成 client-relay.yaml (复用 relay_render_client_config) + 写/更新
#          hysteria-relayclient.service + 重启; 判据 = 轮询 is-active 且 active+running+
#          MainPID≠0 稳定 1.5s (与 node start 同一口径); 失败带内核 FATAL 原文并自动
#          回滚上一份配置、回滚后也要确认 active; relay.conf 0 条映射 → 终态是"已停止"
#          返回 {ok,code,applied,restarted,stopped,final_state,generated,service,
#                kernel_error,log_tail,rolled_back,backup}
#   kctl.sh server shunt show --name N [--json]         -> 该节点 ACL/outbounds 结构 (只读, 非 root 可跑)
#   kctl.sh server shunt outbound add --name N --tag T --type socks5|http --addr H --port P
#                                      [--user U] [--pass P] [--json]
#   kctl.sh server shunt rule add --name N --match domain|keyword|ip|regexp \
#                                      --value EXPR --outbound T [--json]     (重复=幂等)
#   kctl.sh server shunt rule add --name N --match user --value <用户名> --outbound T
#       -> **按用户分流**: 同一个节点、不同用户走不同出口 (写 acl.rules 的 `auth.id == "用户名"`)。
#          需要内核 >= 2.14.0: 2.12.3 上 acl.rules 会被**静默忽略**(配置能起、规则不生效) →
#          该版本一律 UNSUPPORTED/exit 3 (data 里给 required_kernel/kernel_version)。
#          老节点若还是 acl.inline, 面板会把它整体迁进 acl.rules 的 legacy 块 (内核不允许两者并存);
#          acl.file / acl.rulesFile 引外部文件的节点拒绝写 (CONFLICT/5)。写完不重启(再跑 apply)。
#   kctl.sh server auth users list [--name N | --all] [--json]
#       -> 只读: 列出节点 auth.userpass 里的**用户名**(不显示口令), 供 PCC 做按用户分流的下拉候选;
#          唯一实现是面板 node_auth_summary(), kctl 不另写解析。
#   kctl.sh server nodes 的每个节点都带 auth{type,user_count,users[]} (users 只有名字)
#   kctl.sh server shunt rule delete --name N (--index I | --value EXPR) [--json]
#   kctl.sh server shunt apply --name N [--backup BAK] [--json]
#                                       -> 校验+预检通过才重启; 轮询 is-active 确认 active,
#                                          失败自动回滚到写前备份 (回滚后也要 active)
#   ★ 出站名(tag)只允许 [A-Za-z0-9_]（1-32 位）: hysteria 的 ACL 解析器 (Go 的 \w+) 不认
#     - . @ : 空格 / + 与中文, 写进去内核会 FATAL invalid syntax、节点起不来 → 非法名
#     一律 INVALID_ARGUMENT/exit 2 且不写文件。
#   kctl.sh server shunt clear --name N --yes-i-mean-it [--json]
#   kctl.sh server upgrade [--to <latest|版本>] [--allow-downgrade] [--reinstall]
#                          [--from-file F [--sha256 HEX]] [--dry-run] [--progress-file F] [--json]
#       -> ★ 内核版本升级的**唯一**机器入口（面板菜单 4→1 仍是给人用的交互入口，两者不冲突）。
#          状态机: 解析目标版本 → 下载 → 校验 sha256(与上游 release digest 比对) →
#          配置预检(每个节点 yaml 都用新二进制真解析一次, 失败即中止不换) →
#          备份旧二进制 + 记录全部单元状态 + 写 restore.sh → 原子替换 → daemon-reload →
#          逐个重启**升级前是 active** 的单元 → 每个都验证(is-active 稳定 1.5s + UDP 端口在听) →
#          成功 / 任一步失败自动回退旧二进制并复核回到升级前状态。
#          终态五态 data.code: OK / NOOP(同产物, 不下载不重启) / PREFLIGHT_FAILED(生产未动) /
#          ROLLED_BACK(已回退且复核通过) / ROLLBACK_FAILED(要人工, data.manual_commands 可粘贴)。
#          返回 data: from_version/to_version/binary_sha256_before/after/binary_backup/backup_dir/
#          units[{name,state_before,state_after,restarted,restart_ms,verify_ok,port,port_listening}]/
#          per_node[{name,file,preflight,config_ok,listen_port,log_tail}]/rolled_back/
#          rollback_verified/kernel_error/log_tail/errors/estimate/verify/manual_commands/elapsed_ms。
#          --dry-run 只读: 报当前版本/目标版本/可升级/会重启哪些单元/断流预估, 不下载不替换不重启。
#          --from-file 装本地产物(离线/内网镜像; 无上游 digest 可比对, verify.mode=local-file)。
#          非 root → 6(dry-run 例外, 只读); 版本不存在 → 4; 降级不给 --allow-downgrade → 5;
#          上游没 digest 也没 hashes.txt → 拒绝安装(5, 不装作校验过)。
#   kctl.sh client lan show [--json]            -> 只读: 客户端 socks5/http 监听 + 范围(loopback|lan|wildcard)
#                                                  + lan_urls + 单元状态 + warning + close_command
#   kctl.sh client lan --listen <addr:port> [--proto socks5|http|both] [--allow-lan]
#                      [--no-verify] [--http-listen H:P] [--json]
#       -> **客户端唯一的写能力**（改配置里 socks5.listen / http.listen）。唯一实现在面板
#          client_lan_apply_core()（菜单 2 客户端→3 代理设置 同一个 core）：
#          备份 → 校验(0.0.0.0 / 局域网 IP / 127.0.0.1; port 1-65535 且未占用) → 写 →
#          validate_client_cfg → 重启 hysteria-client → 轮询 is-active 稳定 1.5s → ss 复核 →
#          （socks5）本机 curl --socks5 拿出口 IP；失败自动回滚（恢复备份+重启+复核）。
#          三态 data.code: OK / ROLLED_BACK / ROLLBACK_FAILED。
#          写 0.0.0.0 必须显式 --allow-lan，且结果必带 data.warning。
#          --proto both: socks5 用给的 addr:port, http 只换 host 保留自己端口。
#          改回仅本机: --listen 127.0.0.1:<port> --proto both
#          退出码: 0 OK / 2 参数 / 4 未安装客户端 / 5 端口冲突 / 6 非 root / 7 缺 systemctl /
#                  1 ROLLED_BACK|ROLLBACK_FAILED
#   kctl.sh client <其它>                        -> UNSUPPORTED（仍由面板交互管理）
#   kctl.sh warp status|ensure|mark <node> on/off|landing <node> <host:port>|off|
#                domain add/remove/list [域名]|fail-open on/off|
#                landing-failover on/off|auto-install on/off|cleanup|
#                uninstall-check|watchdog [status|start|stop]|menu [--json]
#       -> WARP 可选增强（唯一实现 src/warp.py，转发同 share）：只调用 warp-core CLI；
#          没装 warp-core 时建节点正常走原出口、不生成拥有配置；启用标记/域名/落地时
#          ensure 自动一键安装+注册（独立 WARP_CORE_HOME=<install>/warp-core-home，
#          HY2_WARP_AUTO_INSTALL=0 或 auto-install off 时明确 WARP_NOT_INSTALLED/exit 7）。
#          形态: 节点 yaml acl -> warp_feeder(socks5 127.0.0.1:19093) -> 本地 sing-box
#          feeder(selector[warp,warp-direct-v4]+watchdog 真查 trace，fail-open 默认开；
#          closed 无直连回退)。顺序 落地>域名 suffix>标记>原acl/直连（IPv6护栏在feeder内）；
#          出站 IPv4-only（feeder endpoint 单族+护栏），入站双栈不动。
#          landing-failover HY2 不支持：默认开但开启明确 UNSUPPORTED/exit 3。
#
# 参数入口（面板侧）：hy2-panel-b.sh server | client | (无参数=主菜单)；catmihy2 会透传参数。
#
# 退出码：0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 8 超时 / 1 内部

# ------------------------------------------------------------------ 输出
# 注意：_KCTL_PROJECT / _KCTL_SCHEMA 由 main() 以 local 形式提供（bash 动态作用域）；
# 若本函数在 main() 之外被调用（sourced 后手工触发），用兜底默认值，不依赖全局变量。
_json_fail() {  # $1=code $2=message $3=data(json或空) $4=返回码
  local code="$1" msg="$2" data="${3:-null}" rc="${4:-1}"
  python3 - "$code" "$msg" "$data" "${_KCTL_PROJECT:-hysteria2}" "${_KCTL_SCHEMA:-1}" <<'PY'
import json, sys
code, msg, data, project, schema = sys.argv[1:6]
try:
    d = json.loads(data) if data and data != "null" else None
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": False, "code": code, "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project},
}, ensure_ascii=False) + "\n")
PY
  # ★ 绝不 exit：被 source 时 exit 会把调用方 shell 一起干掉。
  #   这里只 return，退出码由 main() 末尾统一 return（直接执行时即脚本退出码）。
  return "$rc"
}

_json_ok() {  # $1=data(json) $2=message
  python3 - "$1" "${2:-}" "${_KCTL_PROJECT:-hysteria2}" "${_KCTL_SCHEMA:-1}" <<'PY'
import json, sys
data, msg, project, schema = sys.argv[1:5]
try:
    d = json.loads(data)
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": True, "code": "OK", "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project},
}, ensure_ascii=False) + "\n")
PY
}

_human() {
  python3 - "$1" <<'PY'
import json, sys
doc = json.loads(sys.argv[1])
d = doc.get("data")
if not doc.get("ok"):
    print(f"错误[{doc['code']}]: {doc.get('message','')}", file=sys.stderr)
    sys.exit(0)
if isinstance(d, dict):
    for k, v in d.items():
        if isinstance(v, (dict, list)):
            print(f"{k}:")
            print(json.dumps(v, ensure_ascii=False, indent=2))
        else:
            print(f"{k}: {v}")
elif isinstance(d, list):
    for it in d:
        print(json.dumps(it, ensure_ascii=False) if not isinstance(it, str) else it)
PY
}

_kctl_emit() {  # $1=json-string $2=message
  # JSON 由 main() 以 local 提供；main() 之外调用时默认人类可读输出
  if [[ "${JSON:-0}" == "1" ]]; then _json_ok "$1" "${2:-}"; else _human "$(_json_ok "$1" "${2:-}")"; fi
}

# ------------------------------------------------------------------ 路径发现
# 路径均通过 main() 的 local _KCTL_SCRIPT_DIR 动态获得，无顶层副作用。
_kctl_bin_path() {
  local c
  for c in "${HY2_ROOT:+$HY2_ROOT/hysteria}" /usr/local/bin/hysteria /usr/bin/hysteria; do
    [[ -n "${c:-}" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  command -v hysteria 2>/dev/null || true
}

_kctl_version_file() {
  local c
  for c in "${HY2_ROOT:+$HY2_ROOT/VERSION}" "${_KCTL_SCRIPT_DIR:-}/VERSION" /root/catmi/hy2/VERSION /opt/hysteria/VERSION /etc/hysteria/VERSION; do
    [[ -n "${c:-}" && -f "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# 官方安装器样本占位 config.yaml (your.domain.net/your@email.com 未注释出现):
# 不是真 default 节点。status/nodes/doctor/validate 一律不登记、不计入状态,
# 与面板 hy2_placeholder_config 同口径(判定逻辑只此一份语义, 两处实现)。
_kctl_placeholder_config() {  # $1=文件 → 0 样本占位 / 1 不是
  local f="$1"
  [[ -f "$f" ]] || return 1
  grep -vE '^[[:space:]]*#' "$f" 2>/dev/null \
      | grep -qE 'your\.domain\.net|your@email\.com'
}

_kctl_is_installed() {
  local b; b="$(_kctl_bin_path)"
  [[ -n "$b" ]] && return 0
  # 测试/伪根模式: HY2_ROOT 已设置时只看伪根, 不泄漏宿主 /etc/hysteria 状态
  if [[ -n "${HY2_ROOT:-}" ]]; then
    compgen -G "${HY2_ROOT}/etc/hysteria/*.yaml" >/dev/null 2>&1 && return 0
    compgen -G "${HY2_ROOT}/*.yaml" >/dev/null 2>&1 && return 0
    return 1
  fi
  compgen -G "/etc/hysteria/*.yaml" >/dev/null 2>&1 && return 0
  [[ -n "${HY2_ETC:-}" ]] && compgen -G "${HY2_ETC}/*.yaml" >/dev/null 2>&1 && return 0
  return 1
}

# ------------------------------------------------------------------ version
_kctl_cmd_version() {
  local ver="unknown" core="unknown" installed="false"
  local vf
  if vf="$(_kctl_version_file)"; then
    ver="$(head -n1 "$vf" 2>/dev/null)"
    [[ -z "$ver" ]] && ver="unknown"
  fi
  local b
  if b="$(_kctl_bin_path)"; then
    [[ -n "$b" ]] && core="$("$b" version 2>/dev/null | awk '/^Version:/{print $2; exit}')"
    [[ -z "$core" ]] && core="unknown"
  fi
  if _kctl_is_installed; then installed="true"; fi
  _kctl_emit "$(python3 - "$_KCTL_PROJECT" "$ver" "$core" "$_KCTL_SCHEMA" "$installed" <<'PY'
import json, sys
p, v, c, s, inst = sys.argv[1:6]
print(json.dumps({"project": p, "project_version": v, "core_version": c,
                  "schema": int(s), "installed": inst == "true"}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ capabilities
_kctl_cmd_capabilities() {
  # 用量数据开关（server.stats）按**真实依赖**门控: 缺二进制/缺节点 yaml/缺 python3/缺 systemctl → false + reason
  local _STATS_SUPPORTED="false" _STATS_SUPPORT_REASON=""
  _kctl_stats_support

  # ---- 能力判定的运行时事实（不靠"这台机器装了 HY2 吗"的猜测）----
  #   installed        = 兼容旧语义（二进制或 /etc/hysteria/*.yaml 任一存在）
  #   server_installed = 服务端真能干活: 有内核二进制且 /etc/hysteria 已就绪（目录或节点 yaml）
  #   client_installed = 有客户端配置 current.yaml
  #   panel_markers    = 面板里实际存在的机器入口（面板比 kctl 旧时不假装有）
  local _bin_path _installed="false" _server_installed="false" _client_installed="false"
  local _nodes_yaml=0 _etc_dir _etc_exists="false" _panel_path="" _markers=""
  local _systemctl="false" _curl="false" _openssl="false" _firewall_tool="false"
  _bin_path="$(_kctl_bin_path)"
  _kctl_is_installed && _installed="true"
  _etc_dir="$(_kctl_etc_dir)"
  [[ -d "$_etc_dir" ]] && _etc_exists="true"
  local _f
  for _f in "$_etc_dir"/*.yaml; do
    # 样本占位 config.yaml 不算节点 yaml(真节点计数)
    [[ -f "$_f" ]] || continue
    [[ "$(basename -- "$_f")" == "config.yaml" ]] && _kctl_placeholder_config "$_f" && continue
    _nodes_yaml=$((_nodes_yaml + 1))
  done
  if [[ -n "$_bin_path" && ( "$_nodes_yaml" -gt 0 || "$_etc_exists" == "true" ) ]]; then
    _server_installed="true"
  fi
  [[ -f "$(_kctl_client_dir)/current.yaml" ]] && _client_installed="true"
  command -v systemctl >/dev/null 2>&1 && _systemctl="true"
  command -v curl >/dev/null 2>&1 && _curl="true"
  command -v openssl >/dev/null 2>&1 && _openssl="true"
  if command -v ufw >/dev/null 2>&1 || command -v nft >/dev/null 2>&1 || command -v iptables >/dev/null 2>&1; then
    _firewall_tool="true"
  fi
  _panel_path="$(_hy2_panel_path 2>/dev/null || true)"
  if [[ -n "$_panel_path" ]]; then
    local _m
    for _m in __node_create __node_delete __node_start __node_stop __node_restart \
              __config_validate __auth_users __auth_creds __pick_hop_range \
              __relay_mapping_add __relay_mapping_remove __relay_apply \
              __shunt_outbound_add __shunt_rule_add __shunt_rule_del \
              __shunt_apply __shunt_clear __client_lan_show \
              client_lan_apply_core __install __uninstall; do
      if grep -q -- "$_m" "$_panel_path" 2>/dev/null; then
        _markers+="${_markers:+,}$_m"
      fi
    done
  fi

  _kctl_emit "$(python3 - "$_KCTL_SCHEMA" "$_STATS_SUPPORTED" "$_STATS_SUPPORT_REASON" \
    "$_installed" "$_server_installed" "$_client_installed" "$_bin_path" \
    "$_nodes_yaml" "$_etc_exists" "$_panel_path" "$_markers" \
    "$_systemctl" "$_curl" "$_firewall_tool" "$_openssl" <<'PY'
import json, sys
schema = int(sys.argv[1])
stats_supported = sys.argv[2] == "true"; stats_reason = sys.argv[3]
installed = sys.argv[4] == "true"
server_installed = sys.argv[5] == "true"
client_installed = sys.argv[6] == "true"
bin_present = bool(sys.argv[7])
nodes_yaml = int(sys.argv[8])
etc_exists = sys.argv[9] == "true"
panel_present = bool(sys.argv[10])
markers = set(filter(None, sys.argv[11].split(",")))
has_systemctl = sys.argv[12] == "true"
has_curl = sys.argv[13] == "true"
has_firewall_tool = sys.argv[14] == "true"
has_openssl = sys.argv[15] == "true"
ro = {"supported": False,
      "reason": "该命令未提供：HY2 只提供服务端节点级服务控制（server node start|stop|restart）"
                "与客户端 client lan；其余由原生面板/SSH 管理",
      "isolated": False}
iso = "HY2 没有来源/订阅概念：节点就是 /etc/hysteria/<name>.yaml，不按来源隔离（isolated 恒为 false）"
cmds = {
    "version": {"supported": True, "since": 1},
    "status": {"supported": True, "since": 1},
    "capabilities": {"supported": True, "since": 1},
    "service.status": {"supported": True, "since": 1},
    "server.install": {
        "supported": True, "since": 16, "isolated": False, "isolation": iso,
        "options": ["--install-dir", "--source-dir", "--skip-kernel",
                    "--kernel-installer", "--backup-dir", "--log-file",
                    "--dist-base", "--dry-run"],
        "root_required": True, "restarts_service": False, "idempotent": True,
        "rollback": True,
        "note": "非交互安装：把面板/kctl/presets 落到安装目录（已有文件先备份），"
                "默认再调用上游安装器（默认 https://get.hy2.sh/，可用 --kernel-installer "
                "指定本地文件/URL，或 --skip-kernel 只铺面板）。不创建节点、不启停服务；"
                "需要显式建节点（--port + --domain/--cert/--key）。失败回滚本次写的面板文件。",
    },
    "server.uninstall": {
        "supported": True, "since": 16, "isolated": False, "isolation": iso,
        "options": ["--yes-i-mean-it", "--backup-dir", "--log-file", "--dry-run"],
        "root_required": True, "restarts_service": True, "idempotent": True,
        "rollback": True, "destructive": True,
        "note": "非交互卸载：必须显式 --yes-i-mean-it；先备份（/etc/hysteria、节点产物、"
                "二进制、unit 文件）到 --backup-dir（默认 /var/backups/hy2/<UTC>-uninstall），"
                "备份失败拒绝删除；停/禁用并删除 HY2 自己的单元、/etc/hysteria、内核二进制与生成产物；"
                "保留面板/kctl/备份（不删用户外部证书/nginx/其它内核）。失败自动回滚并复核。",
    },
    "server.nodes": {"supported": True, "since": 2, "isolated": False, "isolation": iso,
                     "readonly": True, "root_required": False,
                     "note": "每个节点额外给出 cert_mode(copy|link|selfsigned|in-place)、cert_source、"
                             "cert_stale(副本是否已落后于源证书)、cert_readable_by_service；"
                             "obfs{type,enabled,password_set} 与 auth{type,password_set} 只报"
                             "存在性(不回显口令, 供中继向导从节点导入时展示摘要)；"
                             "ech{enabled,key_path,config_list,public_name,parse_ok}(configList 直接从 pem 的 "
                             "ECH CONFIGS 块取, 不用翻内核启动日志)；"
                             "hop{enabled,range,first_port,range_length}(从 listen 的 起-止 解析出端口跳跃)；"
                             "ipv6{addr_v6_effective,kernel_src_v6,src_v6_match,quic_risk,quic_risk_note,fix_hint}"
                             "(多 IPv6 机器上回包源地址与节点地址不一致 → QUIC 握手超时, 只读诊断不改路由); "
                             "firewall{first_port_open,hop_range_open,backend,auto_rules[]}"
                             "(每节点自带防火墙判定 + pcc-auto 标记的规则, 与 server firewall 同一份探测实现)"},
    "server.ports.free": {
        "supported": True, "since": 6, "isolated": False, "isolation": iso,
        "options": ["--count", "--min", "--max", "--proto"],
        "readonly": True, "root_required": False, "restarts_service": False,
        "defaults": {"count": "必填(1-100)", "min": "10000", "max": "65000", "proto": "both"},
        "note": "只读探测连续 N 个空闲端口, 给 PCC『填个数自动挑区间 / 自动挑一个端口』用。"
                "复用面板 pick_free_hop_range(唯一实现: ss 口径 + 别的节点 listen 整段 + "
                "候选端口 TCP/UDP bind), kctl 不另写探测逻辑。"
                "默认 --min 10000(用户要的五位数以上) --max 65000 --proto both"
                "(hysteria 走 UDP, 但同端口号的 TCP 监听也算冲突, 所以默认两边都探); "
                "返回 data{range:'30000-30009',start,end,count,scanned_ms,skipped[],methods[],proto,base}; "
                "找不到连续窗口 → CONFLICT/exit 5 + 建议(提高 --min / 减小 --count / 换 --min --max); "
                "count 不在 1-100 或 min/max/proto 非法 → INVALID_ARGUMENT/exit 2; "
                "只 bind 探测、不常驻、不写文件、不碰防火墙 → 非 root 也能跑"},
    "server.node.set-endpoint": {"supported": False, "since": 19,
        "reason": "Hysteria2 是 UDP/QUIC，Argo/Cloudflare 隧道只转发 HTTP 系传输，节点不能挂隧道域名，请走直连"},
    "server.node.create": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": ["--name", "--domain", "--cert", "--key", "--port",
                    "--obfs", "--bandwidth",
                    "--hop", "--hop-count", "--hop-base", "--listen-host",
                    "--ech", "--ech-mode", "--ech-domain", "--ech-public-name",
                    "--congestion", "--bbr-profile", "--cert-mode"],
        "defaults": {"cert_mode": "auto", "ech": "off", "ech_mode": "off",
                     "congestion": "未设置(内核默认)", "bbr_profile": "未设置(内核按 standard)",
                     "hop": "未开启(单端口)", "hop_base": "10000-65000"},
        "note": "复用面板 create_server_config / node_add_noninteractive；创建后不启停服务。"
                "--hop 起始-结束: 1024≤起≤止≤65535 且跨度≤10000, 起点即主监听端口"
                "(--port 可省略, 给了就必须等于起点); "
                "--hop-count N (1-100) ⚠与 --hop 互斥(同时给 exit 2): 只填个数, 由面板"
                "pick_free_hop_range 在 --hop-base(默认 10000-65000, 即默认在 10000 以上/五位数找)"
                "里只读探测(ss + TCP/UDP 双栈 bind)"
                "找连续 N 个全空闲端口, 起点仍是主监听端口; 给了 --port 就只试『从该端口起连续 N 个』,"
                "被占 → CONFLICT/exit 5 并给建议; 结果 data.hop_pick 带 range/skipped/scanned_ms; "
                "只想先看看会选中哪一段(还不建节点)用 server.ports.free; "
                "--listen-host ::|0.0.0.0|IP: 监听地址(空 = 双栈 \":端口\"; 实测 v2.12.3 接受 listen: \"[::]:32112\"); "
                "--ech-mode off|own|public: own = hysteria ech 生成自有密钥对(自动登记 configList);"
                "public = 额外校验 --ech-domain 的 HTTPS 记录里的 ech= 就是本节点这把"
                "(域名没发布 ECH → exit 2; 发布了但密钥不同(如借用 Cloudflare) → exit 5); "
                "--ech on|off: 面板用真内核版本判闸, 需 ≥2.12.3(--ech-domain 指定外层 public-name); "
                "--congestion bbr|reno + --bbr-profile standard|aggressive|conservative"
                "(仅 bbr; 内核字段名 bbrProfile, reno 带 profile → exit 2); "
                "--cert-mode copy|link|auto: auto = 源在续期目录(/home/web/certs、/root/.acme.sh、"
                "/etc/letsencrypt/live 等)时 link(符号链接直引, 续期自动跟随), 其它 copy"
                "(副本不跟随续期, 会打印警告); link 会为 hysteria 用户补读权限"
                "(setfacl u:hysteria:r-- + 续期目录默认 ACL), 做不到就明确报错、不静默降级为 copy; "
                "非法参数一律 INVALID_ARGUMENT / exit 2 且不写任何文件",
    },
    "server.certs": {
        "supported": True, "since": 5, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": False,
        "note": "只读列出 /etc/hysteria 里的证书/私钥/ECH 密钥: mode(copy|link|selfsigned)、源路径、"
                "服务用户是否可读、副本是否已落后于源(cert_stale)、被哪个节点引用；"
                "不复制、不改权限、不改任何文件",
    },
    "server.firewall": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": False,
        "note": "只读探测本机防火墙: backend(ufw|nftables|iptables|none|multiple)、installed/active/units、"
                "ports_open(ufw/iptables/nft 三处解析出的放行条目)、每个节点的 first_port_open 与 "
                "hop_range_open、auto_rules(pcc-auto-<port> 标记的规则)、notes。能识别用户机器的自定义单元 "
                "nftables-ufw-panel.service (RemainAfterExit → active(exited) 表示规则已加载, 不是没开)。"
                "不写规则、不改任何配置"},
    "server.firewall.status": {
        "supported": True, "since": 17, "isolated": False, "isolation": iso,
        "options": ["--name", "--json"], "readonly": True, "root_required": False,
        "note": "只读治理状态探测(不 plan/apply、不写规则): 探测 catSafety/ufw/nft/iptables/firewalld, "
                "输出 backend/writable/reason/notes(另附 catsafety/firewalld/backends_active 诊断字段)。"
                "用于 PCC 判断本机防火墙是否可由 allow/deny 自动管理; --name 可选(节点名上下文, 不影响探测)。"},
    "server.firewall.plan": {
        "supported": True, "since": 18, "isolated": False, "isolation": iso,
        "options": ["--op", "--port", "--proto", "--name", "--json"],
        "readonly": True, "root_required": False,
        "defaults": {"proto": "udp"},
        "note": "只读 plan (不写规则、不调用 allow/deny): 复用 server firewall 同一份探测实现, "
                "按 --op allow|deny + --port/--proto 计算将选用的 backend、将执行的动作、风险/阻断原因与复查点; "
                "可用于 PCC 在真正放行前展示预览。输出不代表已改动主机防火墙。"},
    # ---- 写: 端口放行 / 撤销放行 (唯一会改主机防火墙的两条命令) ----
    "server.firewall.allow": {
        "supported": True, "since": 8, "isolated": False, "isolation": iso,
        "options": ["--port", "--proto", "--comment"],
        "root_required": True, "restarts_service": False, "idempotent": True,
        "defaults": {"proto": "udp", "comment": "(空)"},
        "note": "**唯一会改主机防火墙的命令**。先探测后端(判定与 server firewall 同一份实现), 再按后端写: "
                "ufw → `ufw allow <port>/<proto> comment pcc-auto-<port>`; nftables → 只建/改**独立表** "
                "inet pcc_auto(绝不碰别人的表/链); iptables → `-I INPUT -p <proto> --dport <port> "
                "-m comment --comment pcc-auto-<port> -j ACCEPT`; multiple → 每个生效后端各做一次并逐后端报告; "
                "none → NO_FIREWALL/exit 7(没主机防火墙, 本来就不拦)。"
                "只接受**单个端口**(区间 39871-39880 → exit 2 并提示只传首端口: 跳跃区间宿主侧只需首端口, "
                "内核 PREROUTING 就 REDIRECT; 云安全组要整段)。"
                "幂等: 重复 allow 同端口 → changed:false + skipped(already_present); "
                "**写完必须复查**(ufw status / nft list / iptables -S), 复查不到 → NOT_VERIFIED/exit 5; "
                "部分后端失败 → PARTIAL_APPLY/exit 5; 全失败 → APPLY_FAILED/exit 1; 非 root → exit 6。"
                "改之前把 nft ruleset / ufw status numbered / iptables-save 快照到 "
                "/tmp/pcc-fw-backup/<UTC>-allow<port>/。"
                "data: backend/backends_active/applied[]/skipped[]/failed[]/"
                "verified{port_open,by_backend} /backup/rollback_hint/notes[]/cloud_security_group:true",
    },
    "server.firewall.deny": {
        "supported": True, "since": 8, "isolated": False, "isolation": iso,
        "options": ["--port", "--proto"],
        "root_required": True, "restarts_service": False, "idempotent": True,
        "defaults": {"proto": "udp"},
        "note": "allow 的对称撤销: **只删带 pcc-auto-<port> 标记的规则**, 用户手加的规则一条都不动"
                "(用户机器上还有 catSafety-auto 等别的自动化注释, 那些也不是我们的)。"
                "ufw 按 status numbered 的编号删(只删带标记的那几行, v4+v6 都删); "
                "nft 只删独立表 inet pcc_auto 里带标记的规则(表空了就整表删); "
                "iptables 用 -S 拿到的原始规则逐条 -D(只删带 comment 标记的)。"
                "幂等: 本来就没有 → changed:false + skipped(not_present) + exit 0。"
                "data 与 allow 对称: verified.port_open 表示**我们的规则是否还在放行**(成功撤销 = false), "
                "verified.still_allowed_by_others 说明端口是否还被别人的规则开着",
    },
    "server.auth.users.list": {
        "supported": True, "since": 10, "isolated": False, "isolation": iso,
        "options": ["--name", "--all"],
        "readonly": True, "root_required": False, "restarts_service": False,
        "defaults": {"all": "不给 --name 时列全部节点"},
        "note": "只读: 列出每个节点 auth.userpass 里的**用户名**(绝不回显口令), "
                "给 PCC「按用户分流」做候选名单, 也给运维核对谁在用这个节点。"
                "唯一实现是面板 node_auth_detail()/node_auth_summary()(机器入口 __auth_creds/__auth_users), "
                "kctl 不另写 YAML 解析。server nodes 里每个节点的 auth{type,password_set,user_count,users[]} "
                "与之同源同口径; server nodes 的 data.auth_source 会写明来源(panel:node_auth_summary() 或 unavailable)。"
                "data: {count,user_total,mode,nodes:[{name,file,auth{type,user_count,users[]}}]}",
    },
    "server.node.delete": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": ["--name"], "idempotent": True,
        "note": "复用 node_delete_core；先备份到 /tmp/hy2-node-del-bak 再删",
    },
    "server.node.remove": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": ["--name"], "alias_of": "server.node.delete",
    },
    # ---- 只读: 单节点导出 (四类客户端配置片段 + 分享链接; ECH 闸门) ----
    "server.node.export": {
        "supported": True, "since": 12, "isolated": False, "isolation": iso,
        "options": ["--name", "--format", "--host", "--user", "--reveal"],
        "readonly": True, "root_required": False, "restarts_service": False,
        "defaults": {"format": "all", "host": "自动(节点 share.txt > 内核出口源地址 > hostname -I)",
                     "user": "不指定——auth.type=userpass 的节点会返回 NEED_USER + users[]",
                     "reveal": "关(凭据脱敏: 单口令保留前 6 位 / userpass 用户口令保留前 3 位)"},
        "note": "从节点 yaml + 本机证书/指纹/obfs/ECH **只读**生成四类客户端配置 + 分享链接。"
                "auth 事实**只**来自面板 node_auth_detail()(机器入口 __auth_creds), kctl 不另写 YAML auth 解析;"
                "server nodes 的 auth{type,password_set,user_count,users[]} 与这里同源同口径。"
                "userpass(多用户)节点: 必须 --user <用户名>(auth.userpass 的 key), 客户端 auth 渲染成 "
                "\"用户名:口令\"(hysteria/mihomo/sing-box/xray 四家同一形态); "
                "不给 --user → ok:false code=NEED_USER + data{users[](只有名字),user_count,hint,panel_path:'1→1→6',example} / exit 2; "
                "给了不存在的用户 → USER_NOT_FOUND/exit 4 + users[]; 单口令节点给 --user → INVALID_ARGUMENT/exit 2。"
                "口令只在 --reveal 时完整给出, 否则脱敏(userpass 的用户口令保留前 3 位+…); "
                "userpass 节点未 --reveal 时**不生成分享链接**(链接必须含完整「用户名:口令」, 与其给半脱敏的"
                "废链接不如明确说明, formats.share_url.reason 写原因); 单口令节点的分享链接保持既有行为"
                "(始终完整凭据 + data.contains_credentials=true + warnings 标注《请勿公开》)。"
                "data.auth 现在带 {auth_type,user,user_count,users[],credential_form,source}。"
                "--format: hysteria(原生 yaml) | mihomo(proxies 片段) | sing-box(outbounds JSON) | "
                "xray(整份客户端配置, 协议名 hysteria, 需 ≥26.3.27) | share-url(hysteria2:// URI) | "
                "all(默认, 全给)。"
                "凭据默认脱敏（auth/obfs 只给前缀+…），--reveal 才给完整；**分享链接例外**："
                "里面必须是完整凭据才能用 → data.contains_credentials=true + warnings 明确标注"
                "『请勿公开』。sni/insecure/pinSHA256 与面板 node_export_client 同口径"
                "（sni 取证书 SAN，≠masquerade 域名；自签/未知签发者 → insecure=true + pinSHA256）。"
                "端口跳跃: URI 用 mport=<起-止>，mihomo 用 ports+hop-interval，sing-box 用 "
                "server_ports=['起:止']（注意 sing-box 是冒号），xray 用 "
                "finalmask.quicParams.udpHop{ports,interval(秒,必填 ≥5)}。"
                "ECH 闸门: 节点 ech 开启时，只有能携带 tls.ech 的客户端才给配置；实测 hysteria v2.12.3 / "
                "mihomo 1.19.32(ech-opts.config) / sing-box 1.14.7(tls.ech.config, 必须 PEM) / "
                "xray 26.3.27(tlsSettings.echConfigList) 四家都支持（xray 用假 ECH 值实测会 "
                "CRYPTO_ERROR 0x150 malformed ECHConfigList，证明字段真被读）。"
                "实测同时证明: 节点开 ECH **不是访问控制**（不带 ECH 的客户端照样连上，只是 SNI 明文）。"
                "xray 注意: `run -test` 通过不代表字段生效（未知/搬家字段只 warning 或被静默丢弃）；"
                "udpHop 漏 interval 时 -test 仍 OK、客户端拨号即 panic。"
                "data: {name,host,port,port_spec,hop{},auth{password_set,password_masked},"
                "obfs{},tls{sni,insecure,pin_sha256,ech{enabled,public_name,config_list,gate{}}},"
                "formats{hysteria,mihomo,sing-box,xray,share_url}{supported,config,share_url,reason},"
                "warnings[],share_url,contains_credentials,masked}",
    },
    "server.upgrade": {
        "supported": True, "since": 13, "isolated": False, "isolation": iso,
        "options": ["--to", "--allow-downgrade", "--reinstall", "--from-file",
                    "--sha256", "--dry-run", "--progress-file"],
        "readonly": False, "root_required": True, "restarts_service": True,
        "idempotent": True, "auto_upgrade": False, "rollback": True,
        "defaults": {"to": "latest(显式调用才升级, 绝不自动)", "dry_run": "关",
                     "reinstall": "关(目标产物 sha256 == 当前二进制 → NOOP, 不重启)",
                     "allow_downgrade": "关(降级需显式)", "from_file": "不给(走上游 release)"},
        "note": "★ 内核版本升级的唯一机器入口。状态机: 解析目标版本 → 下载 → 校验 sha256"
                "(与上游 release 的 asset digest 比对; 没有 digest 就用 hashes.txt; 两者都没有 → **拒绝安装**, "
                "不'大概相等') → 配置预检(每个节点 yaml 都用**新二进制**在空闲端口真解析一次, "
                "出现 'server up and running' 才算过; 任一节点 FATAL/invalid config → 中止且**不换二进制**) → "
                "备份旧二进制 + 记录全部单元状态 + 生成 restore.sh → 同目录 install+rename 原子替换 → "
                "systemctl daemon-reload → 逐个重启**升级前是 active** 的单元(停着的保持停着, 不改用户意图) → "
                "每个单元验证: is-active + MainPID≠0 **稳定 1.5s** 且 UDP 首端口在 /proc/net/udp 里监听 → "
                "成功; 任一步失败 → 自动把备份换回 + 重启全部受影响单元 + 复核(单元状态回到升级前 && 端口在听)。"
                "终态五态 data.code: OK / NOOP(目标产物与当前二进制 sha256 相同: 不下载、不替换、不重启) / "
                "PREFLIGHT_FAILED(下载/校验/预检/备份阶段失败, 生产未动) / ROLLED_BACK(已自动回退且复核通过) / "
                "ROLLBACK_FAILED(回退也失败, data.manual_commands 给可直接粘贴的手工命令)。"
                "data: from_version/to_version/target_tag/asset/binary_path/binary_sha256_before/"
                "binary_sha256_after/binary_backup/backup_dir/units[]/per_node[]/rolled_back/"
                "rollback_verified/rollback_sha256/kernel_error/errors[]/log_tail[]/estimate{}/"
                "verify{mode,expected_sha256,upstream_digest,...}/manual_commands[]/elapsed_ms/changed。"
                "--dry-run: 只读预演(不下载/不替换/不重启), 报 from/to/upgradable/会重启哪些单元/断流预估, "
                "非 root 也能跑。--from-file 装本地产物(离线/内网镜像), 没有上游 digest 可比对 → "
                "verify.mode=local-file 如实标注(给了 --sha256 就按它校验)。"
                "--progress-file: 进度 JSONL(stage/pct/detail), PCC 靠它显示进度, 不传则一行都不写。"
                "退出码: 0 OK|NOOP / 2 参数 / 3 不支持(架构/无 systemd) / 4 版本不存在 / "
                "5 冲突(降级被拒/预检拒/校验失败/并发升级) / 6 非 root / 7 缺依赖(含取不到上游) / "
                "8 超时 / 1 ROLLED_BACK|ROLLBACK_FAILED。**绝不自动升级**: 只有显式调用才会动二进制。",
    },
    # ---- 写: 用量数据开关（hysteria2 的 trafficStats; 默认关闭）----
    "server.stats": {
        "supported": stats_supported,
        **({"reason": stats_reason} if not stats_supported else {}),
        "since": 15, "isolated": False, "isolation": iso,
        "options": ["enable", "disable", "status"],
        "root_required": True, "restarts_service": True, "idempotent": True, "rollback": True,
        "readonly": False, "network": False,
        "defaults": {"enable": "关闭（默认）", "primary_port": "19002",
                     "extra_port_base": "19020（第 2 个节点起, 19020-19099 内顺延）",
                     "granularity": "aggregate", "format": "hy2-traffic",
                     "secret": "32 hex, 写 $INSTALL_DIR/.traffic-stats.secret (0600)"},
        "endpoint_format": "http://127.0.0.1:<port>（GET /traffic 与 /online 都要 Authorization: <secret_file 内容>）",
        "note": ("默认关闭的用量数据开关: 给每个服务端节点 yaml 幂等加 "
                 "`trafficStats: {listen: 127.0.0.1:<port>, secret: <32 hex>}`, 然后 daemon-reload + "
                 "重启**所有**改前 active 的 hysteria-server@<node> 实例并逐个确认 active（模板实例, 不只一个）; "
                 "任一实例起不来 → 回滚全部改动（yaml 用写前备份逐字节复原）并复核。"
                 "**只加/只删 trafficStats 这一个键**, listen/tls/auth/masquerade/quic/acl… 一个字都不动; "
                 "未 enable 时节点 yaml **逐字节不变**（回执给每节点 sha256 前后值）。"
                 "secret 只写 0600 文件并只回文件路径, 绝不回显明文。"
                 "端口只绑 127.0.0.1（契约红线）; 主节点用契约端口 19002, 其余节点从 19020 起顺延 —— "
                 "hysteria 是每节点一个进程（app/cmd/server.go: fillTrafficLogger → go runTrafficStatsServer）, "
                 "绑定失败走 logger.Fatal → 进程退出, 多节点共用同一端口会让后启动的节点起不来。"
                 "★ 内核限制（如实标注, 不允许包装成 per-node）: auth.type=password 时 client id 恒为 user, "
                 "/traffic 只有一个聚合计数桶 → granularity=aggregate, 没有 per-user / per-node 粒度。"
                 "status 只读（非 root 可跑）: enabled=false 时给 reason 与每个节点的实况 + sha256; "
                 "enable/disable 幂等; 失败终态 ROLLED_BACK / ROLLBACK_FAILED(exit 1), "
                 "内核预检拒绝 → PREFLIGHT_FAILED(exit 5, 生产未动)。"
                 "非 root → exit 6; 没节点 → exit 4; 端口找不到 → CONFLICT/exit 5。"),
    },
    # ---- 写: 节点启停 (systemd 单元; 状态机在面板 node_ctl_core, 唯一实现) ----
    "server.node.start": {
        "supported": True, "since": 7, "isolated": False, "isolation": iso,
        "options": ["--name"], "root_required": True, "restarts_service": True,
        "idempotent": True,
        "note": "单元映射: default → hysteria-server.service, 其余 → hysteria-server@<name>.service。"
                "等价 `systemctl enable --now <unit>`; **成功判据不是 systemctl 返回码**: "
                "启动后轮询 is-active (0.5s×10s) 看到 active 才算成功 (进程可能立刻 FATAL 退出)。"
                "失败返回内核 FATAL 原文 (journalctl -u <unit> -n 20) + final_state, "
                "code=START_FAILED/exit 1; 本来就 active → ok:true changed:false 不重复启动。"
                "建节点不会自动启动 (先看再动), 所以刚建完的节点必须显式 start。"
                "data: ok/code/message/action/name/unit/file/changed/previous_state/final_state/"
                "enabled/kernel_error/log_tail[]",
    },
    "server.node.stop": {
        "supported": True, "since": 7, "isolated": False, "isolation": iso,
        "options": ["--name"], "root_required": True, "restarts_service": True,
        "idempotent": True, "destructive": True,
        "note": "`systemctl stop <unit>` (不 disable: 单元仍 enabled =「已停止」, 下次开机还会起来; "
                "disable 只在删除节点时做)。幂等: 本来就没跑 → ok:true changed:false (exit 0)。"
                "停止会断掉所有在线连接 (改配置前先停是常规操作)。",
    },
    "server.node.restart": {
        "supported": True, "since": 7, "isolated": False, "isolation": iso,
        "options": ["--name"], "root_required": True, "restarts_service": True,
        "note": "`systemctl restart <unit>`, 判据与 start 相同 (轮询 is-active 看到 active); "
                "失败 code=RESTART_FAILED + kernel_error/log_tail + final_state, exit 1。",
    },
    "server.config.validate": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": ["--name"], "note": "包装 validate_node_cfg，返回 {ok, errors[]}",
    },
    # ---- 只读: 一键体检（一次调用读全 14 项，PCC 的「体检」按钮只发一次请求）----
    "server.doctor": {
        "supported": True, "since": 11, "isolated": False, "isolation": iso,
        "options": ["--name"], "readonly": True, "root_required": False,
        "restarts_service": False, "network": False,
        "defaults": {"name": "不给 --name 时：优先 default，其次在跑的节点，再其次第一个节点"},
        "note": "只读聚合: 一次返回 14 项检查 (service.running / port.listening / firewall.first_port / "
                "firewall.range_hint / cert.mode / cert.readable / ech.config / obfs / hop.conflict / "
                "ipv6.quic / relay.state / auth.users / disk.space / kctl.version)，"
                "每项给 level(ok|warn|error|unknown) + detail + evidence + why + docs + "
                "fix{kind:action|command|none,action,params,command}。"
                "**读不到就 unknown + 原因**（不填默认值假装正常）；unknown 的 fix 一律 kind=none + "
                "look_at（不给修复按钮）。fix 只是'怎么修'的说明, kctl 绝不自动执行修复。"
                "数据来源全部复用既有只读实现: server nodes / server firewall / server certs / relay list, "
                "kctl 不另写第二份判定。每个子进程都带 timeout, 不做网络请求, 非 root 可跑, 不改任何文件。"
                "data: {role,version{core,panel,kctl},scope{mode,node,nodes,other_nodes,note},"
                "summary{ok,warn,error,unknown},checks[14],nodes[{name,level,unit,active,state,enabled,"
                "reasons[]}],timing{}}",
    },
    # ---- 只读: 中继（tcpForwarding/udpForwarding）----
    "server.relay.list": {
        "supported": True, "since": 3, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": False,
        "note": "汇总 relay.conf / relay-server.conf / client-relay.yaml / "
                "hysteria-relayclient.service 的状态；认证密码只回 auth_set，不回显明文。"
                "每条 mapping 额外给 local/port/enabled（enabled = 已写进 client-relay.yaml），"
                "并给 pending_apply/pending_count（有映射还没应用）",
    },
    "server.relay.probe": {
        "supported": True, "since": 7, "isolated": False, "isolation": iso,
        "options": ["--host", "--port", "--proto"], "readonly": True,
        "root_required": False, "restarts_service": False,
        "note": "在**本机**测一次目标可达性 (只发探测包/建连接, 不写文件、不改路由)。"
                "TCP: 真建连接, 握手成功 = reachable:true (evidence=tcp_connect_ok); "
                "超时/被拒/解析失败 = ok:false code=UNREACHABLE exit 1, 并给 evidence "
                "(tcp_timeout|tcp_refused|dns_error|tcp_error)。"
                "UDP: **只能证明去程包已发出** (evidence=udp_sent_only, reachable:null), "
                "唯一负证据是对端 ICMP port unreachable (evidence=udp_icmp_unreachable, exit 1); "
                "不要把 UDP 的 ok:true 当成'对端可达'。",
    },
    "server.relay.mapping.list": {
        "supported": True, "since": 8, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": False,
        "note": "映射明细: index/line/local/remote/proto/enabled/port/malformed + "
                "pending_apply/pending_count/applied_count + service{unit,active,enabled}。"
                "enabled = 这条映射已写进 client-relay.yaml（真正生效还需单元 active）",
    },
    "server.relay.mapping.add": {
        "supported": True, "since": 8, "isolated": False, "isolation": iso,
        "options": ["--local", "--remote", "--proto"], "root_required": True,
        "restarts_service": False, "idempotent": True,
        "note": "写 $INSTALL_DIR/relay.conf（行格式保持 \"tcp 127.0.0.1:8080 10.0.0.6:80\"）。"
                "--local 是**客户端本机**监听（端口或 host:port，默认 127.0.0.1），"
                "--remote 是**从服务端看**的目标 host:port（最容易填错的就是这个）。"
                "校验: local 1-65535 且本机端口必须空着（复用面板 pick_free_hop_range 的口径: "
                "ss + v4/v6 真 bind）→ 被占 CONFLICT/exit 5；remote 必须 host:port；proto 只 tcp|udp。"
                "重复映射（同 proto+同 local+同 remote）→ added:false + exit 0（幂等, 不重复写）；"
                "同 local 已指向另一个 remote → CONFLICT/exit 5。"
                "写前备份 relay.conf 到 /tmp/hy2-relay-bak；备份失败拒绝写 (code=BACKUP_FAILED)。"
                "只改文件不重启: 要让映射生效必须再跑 server relay apply。",
    },
    "server.relay.mapping.remove": {
        "supported": True, "since": 8, "isolated": False, "isolation": iso,
        "options": ["--index", "--local"], "root_required": True,
        "restarts_service": False, "destructive": True,
        "note": "按编号（与 server relay list 的 index 一致）或按本地端口删一条；"
                "越界/不存在 → NOT_FOUND/exit 4；--index 与 --local 互斥 (exit 2)。"
                "写前备份 relay.conf；只改文件不重启（删完要 apply 才生效）。",
    },
    "server.relay.apply": {
        "supported": True, "since": 8, "isolated": False, "isolation": iso,
        "options": [], "root_required": True, "restarts_service": True,
        "note": "中继下发的**唯一状态机**（与面板菜单『客户端→9.中继管理→6 启动』同一实现）: "
                "relay_render_client_config(唯一实现) → 备份旧 client-relay.yaml/单元 → "
                "写 client-relay.yaml → 写/更新 hysteria-relayclient.service → daemon-reload → "
                "restart → **轮询 is-active**（沿用 node start 的稳定性判据: active+running+"
                "MainPID≠0 稳定 1.5s）→ 成功才算 ok。失败返回内核 FATAL 原文 + final_state，"
                "并自动回滚到写前配置、回滚后也要确认 active (code=ROLLED_BACK/ROLLBACK_FAILED)。"
                "relay.conf 0 条映射 → 终态是\"已停止\"(停掉并 disable 中继客户端), code=OK/stopped:true。"
                "返回 {ok,code,applied,restarted,stopped,final_state,generated,service,"
                "kernel_error,log_tail[],rolled_back,backup,conf_file}",
    },
    # ---- 中继服务端（relay-server.conf）: 只读 show / 唯一写 set ----
    "server.relay.server.show": {
        "supported": True, "since": 9, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": False, "restarts_service": False,
        "note": "只读展示中继服务端配置（$INSTALL_DIR/relay-server.conf 的 RS_ADDR/RS_AUTH/RS_SNI/RS_NODE）。"
                "认证密码只回 auth_set，**绝不回显明文**；把关联节点(RS_NODE)的 obfs/ECH/端口跳跃事实也一并给出。"
                "文件不存在时会像面板 relay_server_info 一样回退到本机 default 节点（fallback.used=true 明示）。"
                "data: {conf_file,present,addr,sni,auth_set,node,fallback{},association{},"
                "client_config{present},service{active,enabled},ready,pending_apply,note}",
    },
    "server.relay.server.set": {
        "supported": True, "since": 9, "isolated": False, "isolation": iso,
        "options": ["--addr", "--auth", "--sni", "--from-node"],
        "root_required": True, "restarts_service": False, "idempotent": True,
        "note": "写 $INSTALL_DIR/relay-server.conf（面板 relay_server_info 直接 source 的同一个文件）。"
                "这是 PCC『中继与分流』向导第 1 步（服务端）**可编辑**的后端能力——本版之前 relay 只有只读"
                "命令，第 1 步因此只能是空白。"
                "--from-node <本机节点名>: 自动抄该节点的首端口(127.0.0.1:端口)、auth 密码、证书 SAN 当 sni，"
                "并写 RS_NODE=<节点名>（渲染中继配置时靠它抄 obfs/ECH/跳跃）。显式 --addr/--auth/--sni 覆盖导入值。"
                "局部更新: 没给的字段保持原值（只改 addr 不会丢 SNI/auth）。"
                "写前把旧文件备份到 /tmp/hy2-relay-server-bak（备份失败 → BACKUP_FAILED/exit 1 且拒绝写）；"
                "原子写（同目录临时文件 + fsync + rename，权限 0600）；内容没变 → changed:false + exit 0（幂等）。"
                "**只改文件不重启**：要让配置生效还得跑 server relay apply。"
                "非 root → exit 6；--addr 必须是 host:port（v6 用 [::1]:端口）；端口越界/非法 → INVALID_ARGUMENT/exit 2。"
                "data: {ok,code,changed,conf_file,backup,addr,sni,node,auth_set,association{},pending_apply,note}",
    },
    "server.relay.add": {
        "supported": False, "isolated": False, "deprecated": True,
        "alias_of": "server.relay.mapping.add",
        "reason": "已改名为 server.relay.mapping.add（旧键保留以兼容只读方, 不再有独立含义）",
    },
    "server.relay.remove": {
        "supported": False, "isolated": False, "deprecated": True,
        "alias_of": "server.relay.mapping.remove",
        "reason": "已改名为 server.relay.mapping.remove（旧键保留以兼容只读方）",
    },
    # ---- 只读: 某节点的 ACL 分流 ----
    "server.shunt.show": {
        "supported": True, "since": 3, "isolated": False, "isolation": iso,
        "options": ["--name"], "readonly": True, "root_required": False,
        "note": "读 /etc/hysteria/<name>.yaml 的 acl(inline/rules/file) 与 outbounds 结构；"
                "只回 username/password 是否存在，不回显明文",
    },
    "server.shunt.add": {
        "supported": False, "isolated": False,
        "reason": "加出站/加规则要交互输入代理地址与用户名密码，并需在写完后 systemctl restart 该节点才生效；"
                  "请在面板『服务端→5.分流管理』里做",
    },
    # ---- 写: 分流 ACL + 出站 (全部复用面板 shunt_*_core, 唯一实现) ----
    "server.shunt.outbound.add": {
        "supported": True, "since": 4, "isolated": False, "isolation": iso,
        "options": ["--name", "--tag", "--type", "--addr", "--port", "--user", "--pass"],
        "root_required": True, "restarts_service": False,
        "note": "复用面板 shunt_outbound_add_core（菜单与 kctl 同一实现）；写完不重启，"
                "需另跑 server shunt apply 才生效；先备份到 /tmp/hy2-shunt-bak；"
                "口令只回 has_user/has_pass，不回显明文；"
                "--tag 只接受 [A-Za-z0-9_]（hysteria ACL 解析器不认 - . @ : 等字符），"
                "非法 → INVALID_ARGUMENT/exit 2 且不写文件",
    },
    "server.shunt.rule.add": {
        "supported": True, "since": 4, "isolated": False, "isolation": iso,
        "options": ["--name", "--match", "--value", "--outbound"],
        "root_required": True, "restarts_service": False, "idempotent": True,
        "match_types": ["domain", "keyword", "ip", "regexp", "user"],
        "note": "复用面板 shunt_rule_add_core；默认写 legacy inline 语法 出口(匹配器:值)；"
                "--outbound 必须在节点 outbounds 里或为内建 direct/reject，否则 exit 4；"
                "同一规则重复添加 → added:false + exit 0。"
                "**--match user**（本次新增）= 按用户分流：--value 是 auth.userpass 里的用户名，"
                "写进 acl.rules 的 `auth.id == \"用户名\"`（同一节点、不同用户不同出口）。"
                "需要内核 >= 2.14.0：旧版(实测 2.12.3)会把 acl.rules **静默忽略**（配置能起、规则不生效），"
                "所以旧内核一律 UNSUPPORTED/exit 3，data 给 {required_kernel,kernel_version}。"
                "老节点若是 acl.inline 会整体迁进 acl.rules 的 legacy 块（内核不允许两者并存，"
                "实测报 invalid config: acl: only one of ...）；acl.file/acl.rulesFile 节点拒绝写(5)。"
                "写完不重启（再跑 server shunt apply）。data.acl_syntax 回报实际用的是 inline 还是 rules。",
    },
    "server.shunt.rule.delete": {
        "supported": True, "since": 4, "isolated": False, "isolation": iso,
        "options": ["--name", "--index", "--value"],
        "root_required": True, "restarts_service": False,
        "note": "复用面板 shunt_rule_del_core；--index 与 --value 二选一；越界/找不到 → exit 4；"
                "删掉最后一条规则时 acl 段整体移除（回到 direct）",
    },
    "server.shunt.apply": {
        "supported": True, "since": 4, "isolated": False, "isolation": iso,
        "options": ["--name", "--backup"], "root_required": True, "restarts_service": True,
        "note": "复用面板 shunt_apply_core：静态校验 + 内核预检（候选副本跑真内核解析）都通过才 "
                "restart 该节点的 hysteria-server@<name>（default → hysteria-server）；"
                "重启后轮询 systemctl is-active，必须看到 active 才算成功；"
                "失败自动用写前备份回滚（--backup 可指定，默认取该节点最新备份）并再次确认 active；"
                "结构化结果 ok/code/validated/restarted/rolled_back/unit/errors[]/log_tail；"
                "code=ROLLED_BACK（回滚成功）或 ROLLBACK_FAILED（回滚后仍不 active）→ exit 1，"
                "message 里带内核 FATAL 原文与手工恢复命令",
    },
    "server.shunt.clear": {
        "supported": True, "since": 4, "isolated": False, "isolation": iso,
        "options": ["--name", "--yes-i-mean-it"], "root_required": True,
        "restarts_service": False, "destructive": True,
        "note": "复用面板 shunt_clear_core：删 acl + outbounds 两段（其余配置保留，默认回到 direct）；"
                "必须带 --yes-i-mean-it，否则 exit 2；先备份到 /tmp/hy2-shunt-bak",
    },
    "share.create": {
        "supported": True, "since": 20, "isolated": False, "isolation": iso,
        "options": ["--content-file", "--all", "--name", "--format", "--ttl", "--max-uses"],
        "root_required": True, "restarts_service": False, "idempotent": False,
        "defaults": {"ttl": "86400 秒", "max_uses": "1", "format": "uri"},
        "note": "联合公共 Share-Service(provider=hysteria2)，链接优先 public_base 域名。"
                "内容来源三选一: --content-file F(不透明文件) | --all(全部当前 active 节点，现导出) | "
                "--name N 可重复。--format uri(默认，一行一个 hysteria2://)|mihomo|sing-box|hysteria(仅单节点)。"
                "已发分享内容不可变: 节点增删/改端点不会刷新旧分享，要含新节点必须重新 create 并吊销旧的。"
                "ttl 单位秒(0=永久)，max_uses 默认 1 会被一次拉取耗尽，长期分享须显式传参。"
                "回执 data{token,url,ttl,expires_at,max_uses,nodes,format,content_bytes}，顶层保留 url/token 兼容旧调用方。",
    },
    "share.list": {
        "supported": True, "since": 20, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": True,
        "note": "列 provider=hysteria2 的分享（data 与顶层 shares 同内容，兼容旧调用方）。",
    },
    "share.revoke": {
        "supported": True, "since": 20, "isolated": False, "isolation": iso,
        "options": ["--token"], "root_required": True, "idempotent": True,
        "note": "吊销分享；token 不存在时 ok=true 但 data.revoked=false/already_gone=true（如实报，不假成功）。缺 --token exit 2。",
    },
    "share.ensure": {
        "supported": True, "since": 20, "isolated": False, "isolation": iso,
        "options": [], "root_required": True,
        "note": "检测公共 Share-Service 健康，缺失时自动安装（HY2_SHARE_AUTO_INSTALL=0 可关，关且缺失 exit 7）。",
    },
    # ---- WARP 可选增强（唯一实现 src/warp.py；只调用 warp-core CLI）----
    "warp.status": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": False,
        "restarts_service": False,
        "note": "warp-core 安装/注册/标记/域名/落地/feeder/watchdog 状态；没装时"
                " warnings 明确提示未安装、建节点正常走原出口，不假成功。",
    },
    "warp.ensure": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": [], "root_required": True, "restarts_service": False,
        "note": "检测 warp-core（capabilities+status registered），缺失自动一键"
                "安装 curl raw install.sh + register，独立账号 "
                "WARP_CORE_HOME=<install>/warp-core-home；HY2_WARP_AUTO_INSTALL=0 "
                "或 auto-install off 时 WARP_NOT_INSTALLED/exit 7。",
    },
    "warp.mark": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": ["<node>", "on|off"], "root_required": True,
        "restarts_service": True, "idempotent": True,
        "note": "标记节点全部流量经 warp_feeder(socks5 127.0.0.1:19093) 进本地 "
                "sing-box feeder 出 WARP（IPv4-only+IPv6 护栏 reject）；"
                "拥有段标记注释合并进节点 yaml，原 acl/outbounds 非 warp 段保留；"
                "启用时 ensure 自动装 warp-core；删节点自动摘引用。",
    },
    "warp.landing": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": ["<node>", "<host:port>|off", "--user", "--password"],
        "root_required": True, "restarts_service": True, "idempotent": True,
        "note": "落地 socks5 出站 warp_landing，acl all 优先于域名/标记；"
                "凭据只进 warp.json(0600)，status 只回 addr+has_auth。",
    },
    "warp.domain": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": ["add|remove|list", "<域名>"], "root_required": True,
        "restarts_service": True, "idempotent": True,
        "note": "域名 suffix 名单：全部节点 acl 前置 warp_feeder(suffix:域名)，"
                "feeder 保留域名解析（ipv4_only 防 DNS 泄漏）；顺序落地>域名>标记>直连。",
    },
    "warp.fail-open": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": ["on|off"], "root_required": True, "restarts_service": True,
        "defaults": {"fail_open": "开"},
        "note": "默认开：feeder selector[warp,warp-direct-v4]+warp-core watchdog "
                "真查 trace 切换，WARP 坏回原 IPv4、恢复切回；关=closed 坏时不通不泄漏。",
    },
    "warp.landing-failover": {
        "supported": False, "since": 21, "isolated": False, "isolation": iso,
        "options": ["on|off"],
        "reason": "HY2 无可靠落地优先级回退机制，落地故障自动切 WARP 不支持；"
                  "landing-failover on 明确 UNSUPPORTED/exit 3（默认开仅为契约口径，"
                  "落地优先本身生效，落地坏时不通不泄漏）",
    },
    "warp.auto-install": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": ["on|off"], "root_required": True, "restarts_service": False,
        "defaults": {"auto_install": "开"},
        "note": "启用标记/域名/落地时缺 warp-core 是否自动一键安装；关时明确报错不假成功。",
    },
    "warp.cleanup": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": [], "root_required": True, "restarts_service": True,
        "idempotent": True,
        "note": "清标记/域名/落地引用、摘节点 yaml 拥有段恢复直连、停 feeder/watchdog、"
                "删 feeder 配置；之后可安全卸载 warp-core。",
    },
    "warp.uninstall-check": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": False,
        "note": "有标记/域名/落地/拥有段/feeder 配置引用时 can_uninstall=false 且 "
                "exit 1，先 cleanup 再卸载，不留悬空配置。",
    },
    "warp.watchdog": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": ["status|start|stop"], "root_required": True,
        "note": "fail-open 切换器（warp-core watchdog 真查 trace 经 Clash API 切 "
                "selector）；未启用或 fail-open 关时 start 明确冲突报错。",
    },
    "warp.menu": {
        "supported": True, "since": 21, "isolated": False, "isolation": iso,
        "options": [], "root_required": True,
        "note": "终端 WARP 子菜单（面板服务端菜单 11 同入口）；没装时明确提示未安装。",
    },
    "service.start": ro, "service.stop": ro, "service.restart": ro,
    # ---- 客户端: 局域网监听（写能力只有这一条; 唯一实现在面板 client_lan_apply_core）----
    "client.lan": {
        "supported": True, "since": 14, "isolated": False, "isolation": iso,
        "options": ["--listen", "--proto", "--allow-lan", "--no-verify", "--http-listen"],
        "root_required": True, "restarts_service": True, "idempotent": True,
        "destructive": False, "rollback": True,
        "defaults": {"proto": "both", "allow_lan": "关（写 0.0.0.0 必须显式开）",
                     "verify": "开（本机 curl --socks5 拿出口 IP；失败不算操作失败）"},
        "note": "改 HY2 客户端配置里的 socks5.listen / http.listen（唯一实现在面板 "
                "hy2-panel-b.sh:client_lan_apply_core()，菜单 2 客户端→3 代理设置 走同一个 core）。"
                "流程: 备份 current.yaml → 校验 listen(0.0.0.0 / 局域网私有 IP / 127.0.0.1; port 1-65535 且未占用, "
                "排除 hysteria 自己) → 写 → validate_client_cfg → 重启 hysteria-client.service → "
                "轮询 is-active 且 active+running+MainPID≠0 **稳定 1.5s**（与 server node start 同一口径）→ "
                "ss 复核新地址真的在监听 →（socks5 且未 --no-verify）本机 curl --socks5 拿出口 IP。"
                "失败自动回滚: 恢复写前备份 → 重启 → 复核 active；"
                "终态 data.code: OK / ROLLED_BACK（含 data.failed_step=validate 的'没重启就回滚'）/ "
                "ROLLBACK_FAILED（data.manual_commands 可粘贴）。"
                "--proto both: socks5 用 --listen 给的地址端口, http **只换 host、保留自己的端口**"
                "（端口撞上就用 port+1）；只想改一个协议就 --proto socks5|http。"
                "安全: 写 0.0.0.0 必须带 --allow-lan，且结果里必带 data.warning"
                "（会暴露到局域网, 勿在不可信网络使用）；不带 --allow-lan → INVALID_ARGUMENT/exit 2 且一个字节都不写。"
                "改回仅本机: `client lan --listen 127.0.0.1:<port> --proto both`（127.0.0.1 不需要 --allow-lan）。"
                "退出码: 0 OK / 2 参数 / 4 未安装客户端（无 current.yaml 或无内核二进制）/ "
                "5 端口冲突 / 6 非 root / 7 缺 systemctl / 1 ROLLED_BACK|ROLLBACK_FAILED。",
    },
    "client.lan.show": {
        "supported": True, "since": 14, "isolated": False, "isolation": iso,
        "options": [], "readonly": True, "root_required": False, "restarts_service": False,
        "note": "只读: current.yaml 的 socks5/http listen + 各自 scope(loopback|lan|wildcard) + "
                "lan_open/lan_urls/lan_ip + 单元 active/enabled + 本机网卡 IPv4 + "
                "warning(0.0.0.0 暴露告警) + close_command(怎么改回仅本机)。"
                "唯一实现是面板 client_lan_show_core()（机器入口 __client_lan_show）；"
                "面板不可用（非 root / 没装面板）时 kctl 用只读兜底，data.source=kctl-fallback。",
    },
    "client.lan.set": {
        "supported": True, "since": 14, "isolated": False, "isolation": iso,
        "options": ["--listen", "--proto", "--allow-lan", "--no-verify", "--http-listen"],
        "root_required": True, "restarts_service": True, "alias_of": "client.lan",
    },
    # 旧版泛化键：客户端其余动作仍由面板交互管理（保留键位以兼容只读方）
    "client.list": ro, "client.import": ro, "client.remove": ro,
    "client.check": ro, "client.apply": ro,
    # 旧版泛化键：不再单独支持，保留键位以兼容只读方
    "server.node": {"supported": False, "isolated": False,
                    "reason": "请用 server nodes / server node create|delete|start|stop|restart / "
                              "server config validate"},
}

# ------------------------------------------------------------------ 真实能力门控
#   supported 必须等于「这台机器现在真的能执行」：未安装/缺二进制/缺面板/面板太旧/
#   缺 systemctl/缺防火墙工具时一律 supported:false + reason（不再硬编码 true）。
#   已安装且组件齐全时保持原有 supported:true 与其它字段不变。
def _why_missing_server():
    miss = []
    if not bin_present:
        miss.append("找不到 hysteria 内核二进制")
    if not etc_exists and nodes_yaml == 0:
        miss.append("/etc/hysteria 目录不存在且无节点 yaml")
    return "未安装/不完整 HY2 服务端：" + "；".join(miss or ["服务端文件未就绪"])

SERVER_WHY = _why_missing_server()
CLIENT_WHY = "未检测到 HY2 客户端配置（current.yaml 不存在）"
PANEL_WHY = "缺少 hy2-panel-b.sh（机器入口不可用；先安装/更新面板）"

def _panel_why(marker):
    if not panel_present:
        return PANEL_WHY
    return ("hy2-panel-b.sh 版本过旧：缺少机器入口 %s（把面板更新到与 kctl 同一版本）" % marker)

def gate(key, conds):
    """按依赖顺序判定；只改目前 true 的项，不覆盖 deprecated/既有 false 的 reason。"""
    c = cmds.get(key)
    if not isinstance(c, dict) or not c.get("supported"):
        return
    for ok, why in conds:
        if not ok:
            c["supported"] = False
            c["reason"] = why
            return

SRV = (server_installed, SERVER_WHY)
BIN = (bin_present, "缺少 hysteria 内核二进制（/usr/local/bin/hysteria 或 $HY2_ROOT/hysteria）")
SYS = (has_systemctl, "缺少 systemctl：无法启停/验证 systemd 单元")
CURL = (has_curl, "缺少 curl：无法查询/下载内核版本（--from-file 离线路径仍可用）")
FW = (has_firewall_tool, "主机未安装 ufw/nft/iptables 任一防火墙工具（allow/deny 没有可改的后端）")
CLI = (client_installed, CLIENT_WHY)

def marker_cond(name):
    return (panel_present and name in markers, _panel_why(name))

gate("server.nodes", [SRV])
gate("server.certs", [SRV])
gate("server.firewall", [SRV])
gate("server.firewall.status", [SRV])
gate("server.firewall.plan", [SRV])
for _k in ("server.firewall.allow", "server.firewall.deny"):
    gate(_k, [SRV, FW])
gate("server.ports.free", [SRV, marker_cond("__pick_hop_range")])
gate("server.node.create", [SRV, marker_cond("__node_create")])
gate("server.auth.users.list", [SRV, marker_cond("__auth_users")])
for _k in ("server.node.delete", "server.node.remove"):
    gate(_k, [SRV, marker_cond("__node_delete")])
gate("server.node.export", [SRV, marker_cond("__auth_creds")])
gate("server.upgrade", [SRV, BIN, SYS, CURL])
gate("server.node.start", [SRV, SYS, marker_cond("__node_start")])
gate("server.node.stop", [SRV, SYS, marker_cond("__node_stop")])
gate("server.node.restart", [SRV, SYS, marker_cond("__node_restart")])
gate("server.config.validate", [SRV, BIN, marker_cond("__config_validate")])
gate("server.doctor", [SRV])
gate("server.relay.list", [SRV])
gate("server.relay.probe", [SRV])
gate("server.relay.mapping.list", [SRV])
gate("server.relay.mapping.add", [SRV, marker_cond("__relay_mapping_add")])
gate("server.relay.mapping.remove", [SRV, marker_cond("__relay_mapping_remove")])
gate("server.relay.apply", [SRV, SYS, marker_cond("__relay_apply")])
gate("server.relay.server.show", [SRV])
gate("server.relay.server.set", [SRV])
gate("server.shunt.show", [SRV])
gate("server.shunt.outbound.add", [SRV, marker_cond("__shunt_outbound_add")])
gate("server.shunt.rule.add", [SRV, marker_cond("__shunt_rule_add")])
gate("server.shunt.rule.delete", [SRV, marker_cond("__shunt_rule_del")])
gate("server.shunt.apply", [SRV, SYS, marker_cond("__shunt_apply")])
gate("server.shunt.clear", [SRV, marker_cond("__shunt_clear")])
for _k in ("share.create", "share.list", "share.revoke", "share.ensure"):
    gate(_k, [SRV])
for _k in ("warp.ensure", "warp.mark", "warp.landing", "warp.domain",
           "warp.fail-open", "warp.auto-install", "warp.cleanup",
           "warp.watchdog", "warp.menu"):
    gate(_k, [SRV])
gate("server.install", [marker_cond("__install")])
gate("server.uninstall", [marker_cond("__uninstall")])
for _k in ("client.lan", "client.lan.set"):
    gate(_k, [CLI, SYS, marker_cond("client_lan_apply_core")])
gate("client.lan.show", [CLI])

print(json.dumps({
    "schema": schema, "role": "server",
    "installed": installed,
    "server_installed": server_installed,
    "client_installed": client_installed,
    "runtime": {
        "binary": bin_present,
        "nodes_yaml": nodes_yaml,
        "etc_dir": etc_exists,
        "panel": panel_present,
        "panel_markers": sorted(markers),
        "systemctl": has_systemctl,
        "curl": has_curl,
        "openssl": has_openssl,
        "firewall_tool": has_firewall_tool,
        "client_config": client_installed,
    },
    # 面板入口：无参数=主菜单，带角色参数直达（PCC 从内核入口点进来不再二次选择）
    "entrypoints": {
        "menu": "hy2-panel-b.sh",
        "server": "hy2-panel-b.sh server",
        "client": "hy2-panel-b.sh client",
        "shortcut": "catmihy2 [server|client]",
    },
    "commands": cmds,
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ status (service + nodes)
_kctl_cmd_status() {
  _kctl_emit "$(python3 - "$(_kctl_etc_dir)" <<'PY'
import json, subprocess, glob, os, re, shutil, sys

etc_dir = sys.argv[1]

def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=8)
        return r.stdout.strip(), r.returncode, r.stderr.strip()
    except Exception as e:
        return "", 1, str(e)

def is_placeholder(text):
    # 官方样本占位: 未注释的 your.domain.net / your@email.com(与面板同口径)
    for raw in text.splitlines():
        if raw.lstrip().startswith("#"):
            continue
        if "your.domain.net" in raw or "your@email.com" in raw:
            return True
    return False

def unit_state(unit):
    active, rc, err = run(["systemctl", "is-active", unit])
    if rc != 0:
        if "Failed to connect" in err or "not been booted" in err:
            active = "unknown"
        else:
            active = active or "inactive"
    enabled, rc2, _ = run(["systemctl", "is-enabled", unit])
    if rc2 != 0:
        enabled = enabled or "unknown"
    return active, enabled

# nodes: 只登记真节点; 样本占位 config.yaml 单列 placeholder_default, 不计入
nodes = []
placeholder = None
for path in sorted(glob.glob(os.path.join(etc_dir, "*.yaml"))):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except Exception:
        continue
    base = os.path.splitext(os.path.basename(path))[0]
    name = "default" if base == "config" else base
    if name == "default" and is_placeholder(text):
        b_active, b_enabled = unit_state("hysteria-server.service")
        placeholder = {"present": True, "file": path,
                       "unit": "hysteria-server.service",
                       "active": b_active, "enabled": b_enabled,
                       "counted": False,
                       "note": "官方样本占位配置, 不是真节点; 不计入节点/服务状态, 安装/更新时自动隔离并禁用裸单元"}
        continue
    listen = ""
    sni = ""
    cert = ""
    for raw in text.splitlines():
        t = raw.strip()
        if not t or t.startswith("#"):
            continue
        if t.startswith("listen:") and not listen:
            listen = t.split(":", 1)[1].strip().strip('"').strip("'")
        if t.startswith("sni:") and not sni:
            sni = t.split(":", 1)[1].strip().strip('"').strip("'")
        if t.startswith("cert:") and not cert:
            cert = t.split(":", 1)[1].strip().strip('"').strip("'")
    if not sni and cert and os.path.exists(cert):
        # 与 server nodes/export 同口径: sni 取证书 SAN（yaml 里通常没有 sni 字段）
        try:
            _out = subprocess.run(["openssl", "x509", "-in", cert, "-noout",
                                   "-ext", "subjectAltName"],
                                  capture_output=True, text=True, timeout=5).stdout
            for _part in _out.replace("\n", ",").split(","):
                _part = _part.strip()
                if _part.startswith("DNS:"):
                    sni = _part[4:].strip().lower()
                    break
        except Exception:
            pass
    unit = "hysteria-server.service" if name == "default" else "hysteria-server@%s.service" % name
    st, en = unit_state(unit)
    nodes.append({"name": name, "file": path, "listen": listen, "sni": sni,
                  "unit": unit, "state": st, "enabled": en})
nodes.sort(key=lambda n: (n["name"] != "default", n["name"]))

out, rc3, _ = run(["systemctl", "list-units", "--all", "--plain", "hysteria-server@*"])
instances = []
if rc3 == 0:
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0].startswith("hysteria-server@") and parts[0].endswith(".service"):
            instances.append(parts[0])
instances = sorted(set(instances))

# service 聚合只看真节点: 任一 active → active; 全 failed → failed; 否则 inactive/unknown
# (模板裸单元 failed/enabled 只进 placeholder_default, 不污染这里)
if any(n["state"] == "active" for n in nodes):
    active = "active"
elif nodes and all(n["state"] == "failed" for n in nodes):
    active = "failed"
elif nodes and all(n["state"] == "unknown" for n in nodes):
    active = "unknown"
else:
    active = "inactive"
if any(n["enabled"] == "enabled" for n in nodes):
    enabled = "enabled"
elif nodes and all(n["enabled"] == "unknown" for n in nodes):
    enabled = "unknown"
else:
    enabled = "disabled"
primary = next((n["unit"] for n in nodes if n["state"] == "active"),
               nodes[0]["unit"] if nodes else "hysteria-server.service")

bin_found = False
hy2_root = os.environ.get("HY2_ROOT", "")
cands = []
if hy2_root:
    cands.append(os.path.join(hy2_root, "hysteria"))
cands += ["/usr/local/bin/hysteria", "/usr/bin/hysteria"]
for c in cands:
    if c and os.path.isfile(c) and os.access(c, os.X_OK):
        bin_found = True
        break
if not bin_found:
    try:
        if shutil.which("hysteria"):
            bin_found = True
    except Exception:
        pass
installed = bin_found or bool(nodes)

data = {
    "installed": installed,
    "service": {
        "primary": primary,
        "active": active,
        "enabled": enabled,
        "instances": instances,
        "placeholder_default": placeholder,
    },
    "nodes": nodes,
}
print(json.dumps(data, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ service
_kctl_cmd_service_status() {
  _kctl_emit "$(python3 - "$(_kctl_etc_dir)" <<'PY'
import json, subprocess, glob, os, re, shutil, sys

etc_dir = sys.argv[1]

def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=8)
        return r.stdout.strip(), r.returncode, r.stderr.strip()
    except Exception as e:
        return "", 1, str(e)

def is_placeholder(text):
    # 官方样本占位: 未注释的 your.domain.net / your@email.com(与面板同口径)
    for raw in text.splitlines():
        if raw.lstrip().startswith("#"):
            continue
        if "your.domain.net" in raw or "your@email.com" in raw:
            return True
    return False

def unit_state(unit):
    active, rc, err = run(["systemctl", "is-active", unit])
    if rc != 0:
        if "Failed to connect" in err or "not been booted" in err:
            active = "unknown"
        else:
            active = active or "inactive"
    enabled, rc2, _ = run(["systemctl", "is-enabled", unit])
    if rc2 != 0:
        enabled = enabled or "unknown"
    return active, enabled

# nodes: 只登记真节点; 样本占位 config.yaml 单列 placeholder_default, 不计入
nodes = []
placeholder = None
for path in sorted(glob.glob(os.path.join(etc_dir, "*.yaml"))):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except Exception:
        continue
    base = os.path.splitext(os.path.basename(path))[0]
    name = "default" if base == "config" else base
    if name == "default" and is_placeholder(text):
        b_active, b_enabled = unit_state("hysteria-server.service")
        placeholder = {"present": True, "file": path,
                       "unit": "hysteria-server.service",
                       "active": b_active, "enabled": b_enabled,
                       "counted": False,
                       "note": "官方样本占位配置, 不是真节点; 不计入节点/服务状态, 安装/更新时自动隔离并禁用裸单元"}
        continue
    listen = ""
    sni = ""
    cert = ""
    for raw in text.splitlines():
        t = raw.strip()
        if not t or t.startswith("#"):
            continue
        if t.startswith("listen:") and not listen:
            listen = t.split(":", 1)[1].strip().strip('"').strip("'")
        if t.startswith("sni:") and not sni:
            sni = t.split(":", 1)[1].strip().strip('"').strip("'")
        if t.startswith("cert:") and not cert:
            cert = t.split(":", 1)[1].strip().strip('"').strip("'")
    if not sni and cert and os.path.exists(cert):
        # 与 server nodes/export 同口径: sni 取证书 SAN（yaml 里通常没有 sni 字段）
        try:
            _out = subprocess.run(["openssl", "x509", "-in", cert, "-noout",
                                   "-ext", "subjectAltName"],
                                  capture_output=True, text=True, timeout=5).stdout
            for _part in _out.replace("\n", ",").split(","):
                _part = _part.strip()
                if _part.startswith("DNS:"):
                    sni = _part[4:].strip().lower()
                    break
        except Exception:
            pass
    unit = "hysteria-server.service" if name == "default" else "hysteria-server@%s.service" % name
    st, en = unit_state(unit)
    nodes.append({"name": name, "file": path, "listen": listen, "sni": sni,
                  "unit": unit, "state": st, "enabled": en})
nodes.sort(key=lambda n: (n["name"] != "default", n["name"]))

out, rc3, _ = run(["systemctl", "list-units", "--all", "--plain", "hysteria-server@*"])
instances = []
if rc3 == 0:
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0].startswith("hysteria-server@") and parts[0].endswith(".service"):
            instances.append(parts[0])
instances = sorted(set(instances))

# service 聚合只看真节点: 任一 active → active; 全 failed → failed; 否则 inactive/unknown
# (模板裸单元 failed/enabled 只进 placeholder_default, 不污染这里)
if any(n["state"] == "active" for n in nodes):
    active = "active"
elif nodes and all(n["state"] == "failed" for n in nodes):
    active = "failed"
elif nodes and all(n["state"] == "unknown" for n in nodes):
    active = "unknown"
else:
    active = "inactive"
if any(n["enabled"] == "enabled" for n in nodes):
    enabled = "enabled"
elif nodes and all(n["enabled"] == "unknown" for n in nodes):
    enabled = "unknown"
else:
    enabled = "disabled"
primary = next((n["unit"] for n in nodes if n["state"] == "active"),
               nodes[0]["unit"] if nodes else "hysteria-server.service")

bin_found = False
hy2_root = os.environ.get("HY2_ROOT", "")
cands = []
if hy2_root:
    cands.append(os.path.join(hy2_root, "hysteria"))
cands += ["/usr/local/bin/hysteria", "/usr/bin/hysteria"]
for c in cands:
    if c and os.path.isfile(c) and os.access(c, os.X_OK):
        bin_found = True
        break
if not bin_found:
    try:
        if shutil.which("hysteria"):
            bin_found = True
    except Exception:
        pass
installed = bin_found or bool(nodes)

data = {
    "installed": installed,
    "service": {
        "primary": primary,
        "active": active,
        "enabled": enabled,
        "instances": instances,
        "placeholder_default": placeholder,
    },
}
print(json.dumps(data, ensure_ascii=False))
PY
)" "ok"
}

_kctl_cmd_service() {
  local op="${1:-status}"
  case "$op" in
    status) _kctl_cmd_service_status ;;
    start|stop|restart)
      _json_fail UNSUPPORTED "PCC 不接管 HY2 服务控制（HY2 由 SSH 手工管理）" "null" 3 ;;
    *) _json_fail INVALID_ARGUMENT "未知操作: $op" "null" 2 ;;
  esac
}

# ------------------------------------------------------------------ server (只读 + 节点写)
# 节点目录: 生产 /etc/hysteria；设置 HY2_ROOT 时映射为 $HY2_ROOT/etc/hysteria（伪根测试）
_kctl_etc_dir() {
  if [[ -n "${HY2_ROOT:-}" ]]; then printf '%s/etc/hysteria' "$HY2_ROOT"; else printf '/etc/hysteria'; fi
}

# 只读证书事实: 每个证书/私钥的 copy|link、源路径、副本是否落后、服务用户是否可读、
# 被哪个节点引用 —— server nodes 与 server certs **共用同一份**实现（只有这里算一次）。
# 输出: {etc_dir, install_dir, service_user, certs:[...], nodes:{名: {...}}}
_kctl_cert_facts_json() {
  local etc install svc
  etc="$(_kctl_etc_dir)"
  install="$(_kctl_install_dir)"
  svc="${HY2_SERVICE_USER:-hysteria}"
  python3 - "$etc" "$install" "$svc" <<'PY'
import datetime, glob, hashlib, json, os, pwd, re, subprocess, sys

etc, install, svc = sys.argv[1:4]
meta_dir = os.path.join(install, "certmeta")


def sha(p):
    try:
        h = hashlib.sha256()
        with open(p, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 16), b""):
                h.update(chunk)
        return h.hexdigest()
    except Exception:
        return ""


uid = gid = None
try:
    _pw = pwd.getpwnam(svc)
    uid, gid = _pw.pw_uid, _pw.pw_gid
except Exception:
    pass


def readable(p):
    """以服务用户身份试读; None = 无法判定(用户或工具缺失 / 当前不是 root)"""
    if uid is None or not p:
        return None
    if os.geteuid() != 0:
        # 非 root 切不了身份：setpriv/runuser 都会失败。**不要**把"没权限试"说成"服务用户读不到"。
        return None
    for cmd in (["setpriv", "--reuid", str(uid), "--regid", str(gid), "--clear-groups", "test", "-r", p],
                ["runuser", "-u", svc, "--", "test", "-r", p],
                ["sudo", "-n", "-u", svc, "test", "-r", p]):
        try:
            r = subprocess.run(cmd, capture_output=True, timeout=5)
        except FileNotFoundError:
            continue
        except Exception:
            return None
        return r.returncode == 0
    return None


def domain_of(p):
    if not p or not os.path.exists(p):
        return ""
    try:
        out = subprocess.run(["openssl", "x509", "-in", p, "-noout", "-ext", "subjectAltName"],
                             capture_output=True, text=True, timeout=5).stdout
        for part in out.replace("\n", ",").split(","):
            part = part.strip()
            if part.startswith("DNS:"):
                return part[4:].strip().lower()
        out = subprocess.run(["openssl", "x509", "-in", p, "-noout", "-subject"],
                             capture_output=True, text=True, timeout=5).stdout
        if "CN" in out:
            cn = out.split("CN", 1)[1].lstrip(" =").split(",")[0].strip()
            if cn:
                return cn.lower()
    except Exception:
        pass
    return ""


def meta_for(name):
    try:
        with open(os.path.join(meta_dir, name + ".json"), encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}


# 元数据索引: 按"证书/私钥的实际路径"精确匹配（同一域名可能有多份副本, 不能只按域名猜）
meta_index = {}
meta_by_domain = {}
for mp in sorted(glob.glob(os.path.join(meta_dir, "*.json"))):
    try:
        m = json.load(open(mp, encoding="utf-8"))
    except Exception:
        continue
    for k in ("cert_path", "key_path"):
        val = m.get(k) or ""
        if val:
            meta_index.setdefault(os.path.abspath(val), m)
    if m.get("domain"):
        meta_by_domain.setdefault(m["domain"], []).append(m)


def meta_lookup(path):
    m = meta_index.get(os.path.abspath(path))
    if m:
        return m
    dom = domain_of(path)
    cands = meta_by_domain.get(dom) or []
    return cands[0] if len(cands) == 1 else {}


def cert_is_self_signed(path):
    """issuer == subject 才算自签；读不到返回 None（不猜）。"""
    try:
        out = subprocess.run(["openssl", "x509", "-in", path, "-noout",
                              "-subject", "-issuer", "-nameopt", "RFC2253"],
                             capture_output=True, text=True, timeout=5).stdout
        vals = {}
        for ln in out.splitlines():
            if "=" in ln:
                k, v = ln.split("=", 1)
                vals[k.strip()] = v.strip()
        if vals.get("subject") and vals.get("issuer"):
            return vals["subject"] == vals["issuer"]
    except Exception:
        pass
    return None


def guess_source(domain, kind):
    """续期型目录里按域名猜源证书 (老节点没有 certmeta 元数据时用)"""
    if not domain:
        return ""
    if kind == "key":
        cands = ["/home/web/certs/%s_key.pem" % domain]
    else:
        cands = ["/home/web/certs/%s_cert.pem" % domain,
                 "/etc/letsencrypt/live/%s/fullchain.pem" % domain,
                 "/etc/letsencrypt/live/%s/cert.pem" % domain,
                 "/root/.acme.sh/%s_ecc/fullchain.cer" % domain,
                 "/root/.acme.sh/%s/fullchain.cer" % domain]
    for c in cands:
        if os.path.isfile(c):
            return c
    return ""


# ---- 节点 yaml: 名字 → 证书/私钥路径 ----
node_certs = {}
for path in sorted(glob.glob(os.path.join(etc, "*.yaml"))):
    base = os.path.basename(path)[:-5]
    name = "default" if base == "config" else base
    crt = key = echkey = ""
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except Exception:
        text = ""
    # 样本占位 default 不是真节点: 不登记证书事实(免得报证书缺失/failed)
    if name == "default" and any(
            ("your.domain.net" in ln or "your@email.com" in ln)
            for ln in text.splitlines() if not ln.lstrip().startswith("#")):
        continue
    for raw in text.splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("cert:") and not crt:
            crt = s.split(":", 1)[1].strip().strip('"').strip("'")
        elif s.startswith("key:") and not key:
            key = s.split(":", 1)[1].strip().strip('"').strip("'")
        elif s.startswith("keyPath:") and not echkey:
            echkey = s.split(":", 1)[1].strip().strip('"').strip("'")
    node_certs[name] = {"cert": crt, "key": key, "ech": echkey}

# 反向: 文件 → 引用它的节点
used_by = {}
for name, pair in node_certs.items():
    for p in (pair["cert"], pair["key"], pair["ech"]):
        if p:
            used_by.setdefault(os.path.realpath(p) if os.path.islink(p) else p, []).append(name)

# ---- 证书文件事实 ----
def file_facts(path, kind):
    link = os.path.islink(path)
    target = os.path.realpath(path) if link else path
    dom = domain_of(path) if kind in ("cert", "unknown") else ""
    meta = meta_lookup(path)
    if kind == "ech":
        mode, source, guessed = "ech", "", False
    elif link:
        mode, source, guessed = "link", target, False
    elif meta.get("mode"):
        mode, source, guessed = meta["mode"], (meta.get("cert_source") if kind != "key" else meta.get("key_source")) or "", False
    elif os.path.basename(path).startswith("server-"):
        # server-<node>.crt 只是落盘命名: 公共 CA 证书复制进来也长这样，
        # 不能按文件名判自签（LE 证书曾被误报 selfsigned）。按 issuer 实判。
        _crt = path if kind != "key" else re.sub(r"\.key$", ".crt", path)
        _ss = cert_is_self_signed(_crt) if os.path.exists(_crt) else None
        if _ss is False:
            mode, source, guessed = "public-ca", "", False
        elif _ss is True:
            mode, source, guessed = "selfsigned", "", False
        else:
            mode, source, guessed = "unknown", "", False
    elif os.path.basename(path).startswith("cert-") or os.path.basename(path).startswith("key-"):
        mode = "copy"
        source = guess_source(dom, kind)
        guessed = bool(source)
    else:
        mode, source, guessed = "unknown", "", False
    stale = None
    source_missing = False
    if mode == "copy" and source:
        if os.path.exists(source):
            stale = sha(target) != sha(source)
        else:
            source_missing = True
    if mode == "link" and not os.path.exists(target):
        source_missing = True
    try:
        stt = os.stat(target if os.path.exists(target) else path)
        mtime = datetime.datetime.fromtimestamp(stt.st_mtime).astimezone().isoformat(timespec="seconds")
        size = stt.st_size
    except Exception:
        mtime, size = "", 0
    return {
        "path": path, "target": target if link else path, "kind": kind,
        "mode": mode, "source": source, "source_guessed": guessed,
        "stale": stale, "source_missing": source_missing,
        "readable_by_service": readable(path),
        "domain": dom, "size": size, "mtime": mtime,
        "is_symlink": link, "sha256": sha(path),
        "used_by": sorted(set(used_by.get(path, []) + used_by.get(os.path.realpath(path), []))),
    }


certs = []
for path in sorted(glob.glob(os.path.join(etc, "*"))):
    base = os.path.basename(path)
    if base.startswith(".hy2-wprobe") or not (os.path.isfile(path) or os.path.islink(path)):
        continue
    if base.endswith((".crt", ".cer", ".pem", ".key")):
        if base.startswith("ech"):
            kind = "ech"
        elif base.endswith(".key"):
            kind = "key"
        elif base.endswith((".crt", ".cer", ".pem")):
            kind = "cert"
        else:
            kind = "unknown"
        certs.append(file_facts(path, kind))

# ---- 节点视角的证书事实 ----
nodes_facts = {}
for name, pair in node_certs.items():
    crt = pair["cert"]
    entry = {"cert": crt, "key": pair["key"], "cert_mode": "", "cert_source": "",
             "cert_stale": None, "cert_source_guessed": False,
             "cert_source_missing": False, "cert_readable_by_service": None,
             "cert_key_readable_by_service": None}
    if crt:
        hit = next((c for c in certs if c["path"] == crt), None)
        if hit is None and os.path.exists(crt):
            hit = file_facts(crt, "cert")      # 节点引用了 $HY2_ETC 之外的路径
        if hit:
            entry.update({
                "cert_mode": hit["mode"], "cert_source": hit["source"],
                "cert_stale": hit["stale"], "cert_source_guessed": hit["source_guessed"],
                "cert_source_missing": hit["source_missing"],
                "cert_readable_by_service": hit["readable_by_service"],
            })
        else:
            entry["cert_mode"] = "missing"
            entry["cert_source_missing"] = True
    if pair["key"]:
        khit = next((c for c in certs if c["path"] == pair["key"]), None)
        entry["cert_key_readable_by_service"] = khit["readable_by_service"] if khit else readable(pair["key"])
    nodes_facts[name] = entry

print(json.dumps({
    "etc_dir": etc, "install_dir": install, "service_user": svc,
    "certs": certs, "nodes": nodes_facts,
}, ensure_ascii=False))
PY
}

_kctl_cmd_server_nodes() {
  local etc facts fw authmap; etc="$(_kctl_etc_dir)"; facts="$(_kctl_cert_facts_json)"
  # 每节点的 firewall{}（first_port_open / hop_range_open / backend / auto_rules）：
  # 判定只算一次，复用 server firewall 的同一份探测实现（不抄第二份后端识别）。
  fw="$(_kctl_fw_probe_json "$etc")"
  # 每节点的 auth{type,password_set,user_count,users[]}：同样只算一次，
  # 来自面板 node_auth_summary()（机器入口 __auth_users --all）——与
  # `server node export` 的 auth 是**同一份解析**（唯一实现），kctl 不另写 YAML 扫描。
  # 面板不可用/版本过旧时降级为 auth 未知（auth_source=unavailable），不假装有数据。
  authmap="$(_kctl_auth_users_all_json raw)"
  _kctl_emit "$(python3 - "$etc" "$facts" "$fw" "$authmap" <<'PY'
import glob, json, os, re, subprocess, sys

etc, facts_raw = sys.argv[1], sys.argv[2]
try:
    facts = json.loads(facts_raw)
except Exception:
    facts = {"certs": [], "nodes": {}}
try:
    fw_probe = json.loads(sys.argv[3] if len(sys.argv) > 3 else "{}") or {}
except Exception:
    fw_probe = {}
try:
    auth_doc = json.loads(sys.argv[4] if len(sys.argv) > 4 else "{}") or {}
except Exception:
    auth_doc = {}
auth_by_name = {}
for _n in (auth_doc.get("nodes") or []):
    if isinstance(_n, dict) and _n.get("name"):
        auth_by_name[str(_n["name"])] = _n.get("auth") or {}
auth_source = "panel:node_auth_summary()" if auth_doc.get("ok") else "unavailable"
auth_error = "" if auth_doc.get("ok") else str(auth_doc.get("error") or auth_doc.get("code") or "")
fw_backend = (fw_probe.get("backend") or "")
fw_by_node = {n.get("name"): n for n in (fw_probe.get("nodes") or []) if isinstance(n, dict)}
fw_auto_all = fw_probe.get("auto_rules") or []

def run(cmd, timeout=5):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip()
    except Exception:
        return ""

def ech_config_info(b64):
    """解析 ECHConfigList(单条) → {version, config_id, kem_id, public_name}; 失败返回 None。
    这不是'能不能连'的判定, 只是把 pem 里已经登记的 configList 给人看 (含外层幌子域名)。"""
    import base64
    try:
        raw = base64.b64decode(b64 + "=" * (-len(b64) % 4))
    except Exception:
        return None
    try:
        if len(raw) < 4:
            return None
        total = int.from_bytes(raw[0:2], "big")
        body = raw[2:2 + total]
        if len(body) < 4:
            return None
        ver = int.from_bytes(body[0:2], "big")
        clen = int.from_bytes(body[2:4], "big")
        c = body[4:4 + clen]
        i = 1                                     # config_id
        config_id = c[0]
        kem_id = int.from_bytes(c[i:i + 2], "big"); i += 2
        pk_len = int.from_bytes(c[i:i + 2], "big"); i += 2 + pk_len
        cs_len = int.from_bytes(c[i:i + 2], "big"); i += 2 + cs_len
        i += 1                                    # maximum_name_length
        pn_len = c[i]; i += 1
        public_name = c[i:i + pn_len].decode("ascii", "replace")
        return {"version": "0x%04x" % ver, "config_id": config_id, "kem_id": "0x%04x" % kem_id,
                "public_name": public_name}
    except Exception:
        return None


def ip6_globals():
    """本机全局 IPv6 (排除 link-local / 回环)"""
    out = run(["ip", "-6", "addr", "show", "scope", "global"])
    addrs, dev = [], ""
    for line in out.splitlines():
        line = line.rstrip()
        if line and not line[0].isspace():
            m = re.match(r"^\d+:\s+(\S+?)[@:]", line)
            dev = m.group(1) if m else ""
            continue
        m = re.match(r"^\s+inet6\s+([0-9a-fA-F:]+)/(\d+)", line)
        if m:
            a = m.group(1).lower()
            if a.startswith("fe80") or a == "::1":
                continue
            addrs.append({"addr": a, "prefix": int(m.group(2)), "dev": dev,
                          "scope": "global"})
    return addrs


def v6_src_for(dst):
    """内核回包/出包实际会选的源地址: ip -6 route get <dst>"""
    out = run(["ip", "-6", "route", "get", dst], timeout=4)
    m = re.search(r"\bsrc\s+([0-9a-fA-F:]+)", out)
    if not m:
        return "", out
    return m.group(1).lower(), out


def listen_host_kind(listen):
    """:p / 0.0.0.0:p → dual; [::]:p → v6; 具体地址 → 对应族"""
    h = listen
    if h.startswith("["):
        host = h[1:h.find("]")] if "]" in h else ""
      # host 可以是 :: (v6 all) 或具体 v6
        if host in ("::", "0:0:0:0:0:0:0:0"):
            return "v6", ""
        return ("v6" if ":" in host else "v4"), host
    if ":" in h:
        host = h.rsplit(":", 1)[0]
        if host in ("", "*"):
            return "dual", ""
        if host in ("0.0.0.0",):
            return "v4", ""
        return ("v6" if ":" in host else "v4"), host
    return "unknown", ""


def cert_domain(crt):
    if not crt or not os.path.isfile(crt):
        return ""
    out = run(["openssl", "x509", "-in", crt, "-noout", "-ext", "subjectAltName"])
    for part in out.replace("\n", ",").split(","):
        part = part.strip()
        if part.startswith("DNS:"):
            return part[4:].strip().lower()
    out = run(["openssl", "x509", "-in", crt, "-noout", "-subject"])
    if "CN" in out:
        cn = out.split("CN", 1)[1].lstrip(" =").split(",")[0].strip()
        if cn:
            return cn.lower()
    return ""

install_dir = (os.environ.get("HY2_INSTALL_DIR") or os.environ.get("INSTALL_DIR")
              or "/root/catmi/hy2")
nodes = []
placeholder_default = None
for path in sorted(glob.glob(os.path.join(etc, "*.yaml"))):
    base = os.path.basename(path)[:-5]
    name = "default" if base == "config" else base
    listen = sni = cert = ""
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except Exception:
        text = ""
    # 样本占位 default 不是真节点: 不进 nodes/count, 单列 placeholder_default
    # (counted=false), doctor/status 只反映真节点, 不误报无端口/证书/failed。
    if name == "default" and any(
            ("your.domain.net" in ln or "your@email.com" in ln)
            for ln in text.splitlines() if not ln.lstrip().startswith("#")):
        placeholder_default = {
            "present": True, "file": path, "unit": "hysteria-server.service",
            "state": run(["systemctl", "is-active", "hysteria-server.service"]) or "unknown",
            "enabled": run(["systemctl", "is-enabled", "hysteria-server.service"]) or "unknown",
            "counted": False,
            "note": "官方样本占位配置, 不是真节点; 安装/更新时自动隔离并禁用裸单元",
        }
        continue
    for raw in text.splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("listen:") and not listen:
            listen = s.split(":", 1)[1].strip().strip('"').strip("'")
        elif s.startswith("sni:") and not sni:
            sni = s.split(":", 1)[1].strip().strip('"').strip("'")
        elif s.startswith("cert:") and not cert:
            cert = s.split(":", 1)[1].strip().strip('"').strip("'")
    # ---- obfs / auth 摘要 (PCC 中继向导"从我的节点导入"要展示 obfs/ECH/认证是否开了) ----
    #   只报"有没有/什么类型", 绝不回显口令 (与 relay list 的 auth_set 同口径)
    obfs_type, obfs_set = "", False
    in_obfs = False
    for raw in text.splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if not raw.startswith((" ", "\t")):
            in_obfs = raw.startswith("obfs:")
            continue
        if not in_obfs:
            continue
        if s.startswith("type:"):
            obfs_type = s.split(":", 1)[1].strip().strip('"').strip("'")
        elif s.startswith("password:"):
            obfs_set = bool(s.split(":", 1)[1].strip().strip('"').strip("'"))
    # ---- auth: 由面板 node_auth_summary() 统一解析（见本函数开头 auth_by_name），
    #      这里不再就地扫描 yaml —— 那份重复解析正是 export 对 userpass 渲染空 auth 的根因。
    if not sni:
        sni = cert_domain(cert)
    # ---- 端口跳跃(hop): listen 形如 ":30000-30009" / "[::]:30000-30009" / "0.0.0.0:30000-30009" ----
    #   单端口 ":32112" → enabled=false, range_length=1 (first_port 仍给出来, PCC 据此判端口冲突)
    _lp = re.search(r":(\d+)(?:-(\d+))?$", listen)
    if _lp:
        _first = int(_lp.group(1))
        _last = int(_lp.group(2)) if _lp.group(2) else _first
        _ranged = bool(_lp.group(2))
        hop = {"enabled": _ranged,
               "range": ("%d-%d" % (_first, _last)) if _ranged else "",
               "first_port": _first,
               "range_length": (_last - _first + 1) if _ranged else 1}
    else:
        hop = {"enabled": False, "range": "", "first_port": 0, "range_length": 0}
    unit = "hysteria-server.service" if name == "default" else "hysteria-server@%s.service" % name
    state = run(["systemctl", "is-active", unit]) or "unknown"
    if state not in ("active", "inactive", "failed", "activating", "deactivating"):
        state = "unknown"
    # enabled: 「已停止」与「未启用」的区别就在这里 ——
    #   inactive + enabled  = 曾经起来过、现在停了 (跟着机器自启)
    #   inactive + disabled = 建完从没启动过 (kctl 建节点不启动), 开机也不会起来
    enabled = run(["systemctl", "is-enabled", unit]) or "unknown"
    cf = (facts.get("nodes") or {}).get(name) or {}
    # ---- ECH: 服务端只写 keyPath; configList 就在 pem 的 ECH CONFIGS 块里 (不再靠翻启动日志) ----
    ech_path = ""
    for raw in text.splitlines():
        if raw.strip().startswith("keyPath:") and "ech" in raw[:40].lower():
            ech_path = raw.split("keyPath:", 1)[1].strip().strip('"').strip("'")
    if not ech_path:
        # yaml 里 ech: 下一行的 keyPath (不依赖缩进风格)
        lines = text.splitlines()
        for i, raw in enumerate(lines):
            if raw.strip() == "ech:":
                for nxt in lines[i + 1:i + 4]:
                    if nxt.strip().startswith("keyPath:"):
                        ech_path = nxt.split("keyPath:", 1)[1].strip().strip('"').strip("'")
                        break
    ech_info = {"enabled": False, "key_path": ech_path, "config_list": "",
                "config_list_source": "", "public_name": "", "parse_ok": None,
                "dns_verified": None, "note": ""}
    if ech_path:
        ech_info["enabled"] = True
        try:
            pem = open(ech_path, encoding="utf-8", errors="replace").read()
        except Exception:
            pem = ""
        m = re.search(r"BEGIN ECH CONFIGS-----?(.*?)-----END ECH CONFIGS", pem, re.S)
        if m:
            ech_info["config_list"] = "".join(m.group(1).split())
            ech_info["config_list_source"] = "pem:ECH CONFIGS"
        if ech_info["config_list"]:
            info = ech_config_info(ech_info["config_list"])
            if info:
                ech_info["public_name"] = info["public_name"]
                ech_info["parse_ok"] = True
                ech_info["config_list_detail"] = info
            else:
                ech_info["parse_ok"] = False
        else:
            ech_info["note"] = "ech 已配置但没能从 pem 里取到 ECH CONFIGS 块"
    # ---- 防火墙: 每个节点自带一份判定 + 由 pcc-auto 标记的规则（PCC 据此画「放行端口」/「撤销放行」）
    #   没读到就是 null / 空列表，**不猜**（"没放行"和"没读到"在排障里是两件事）。
    _fw = fw_by_node.get(name) or {}
    entry = {
        "ech": ech_info,
        "name": name,
        "file": path,
        "listen": listen,
        # 端口跳跃: enabled/range/first_port/range_length (从 listen 的 起-止 解析, 只读)
        "hop": hop,
        # obfs{type,enabled,password_set} / auth{type,password_set}: 只报存在性, 不回显口令
        "obfs": {"type": obfs_type, "enabled": bool(obfs_type and obfs_type != "none"),
                 "password_set": obfs_set},
        # auth{type, password_set, user_count, users[]}: users 只有名字, 不含口令;
        # user_count 供 PCC 判"这个节点能不能做按用户分流" (userpass 且 >=2 个用户才有意义)
        "auth": auth_by_name.get(name) or {"type": "", "password_set": False,
                                           "user_count": 0, "users": []},
        "sni": sni,
        "protocol": "hysteria2",          # HY2 服务端只有 hysteria2 一种协议
        "state": state,
        "active": state == "active",
        # enabled/disabled/not-found/static: PCC 用 active+enabled 判「运行中·已停止·未启用」
        "enabled": enabled,
        "unit": unit,
        # 证书: 副本(copy) 还是直引(link)、源路径、副本是否已落后于源 (cert_stale=true 就是坑)
        "cert": cert,
        "cert_mode": cf.get("cert_mode") or "",
        "cert_source": cf.get("cert_source") or "",
        "cert_source_guessed": bool(cf.get("cert_source_guessed")),
        "cert_stale": cf.get("cert_stale"),
        "cert_source_missing": bool(cf.get("cert_source_missing")),
        "cert_readable_by_service": cf.get("cert_readable_by_service"),
        "cert_key_readable_by_service": cf.get("cert_key_readable_by_service"),
        # firewall{first_port_open, hop_range_open, backend, auto_rules[]}:
        #   first_port_open  = 首端口是否已被宿主防火墙放行（跳跃时宿主只需首端口）
        #   hop_range_open   = 整段是否都放行（宿主不必，但云安全组要）
        #   backend          = 本机生效的防火墙后端（ufw|nftables|iptables|multiple|none）
        #   auto_rules       = 本节点区间内带 pcc-auto- 标记的规则（生成本该字段时是 []）
        "firewall": {
            "first_port_open": (None if _fw.get("first_port_open") is None
                                else bool(_fw.get("first_port_open"))),
            "hop_range_open": (None if _fw.get("hop_range_open") is None
                               else bool(_fw.get("hop_range_open"))),
            "backend": fw_backend,
            "auto_rules": _fw.get("auto_rules") or [],
            "available": bool(fw_backend),
        },
    }
    # ---- IPv6 / QUIC 源地址诊断 (只读; 绝不改路由) ----
    # 背景: 机器上有多个全局 IPv6 时, hysteria 监听 [::]/:: 只决定"收"; 回包的源地址由内核按路由挑。
    #       若内核挑的 src ≠ 客户端拨号的目标地址, QUIC 客户端会因"回包源地址不符"丢包 → 握手超时。
    #       这是操作系统路由行为, 不是 hysteria 配置问题; 修法是给 v6 默认路由固定 src。
    host_kind, host_addr = listen_host_kind(listen)
    # hysteria 用的是 apernet/quic-go 的 OOBCapablePacketConn: 读 IP_PKTINFO/IPV6_PKTINFO,
    # 回包源地址 = 客户端拨号的目标地址 (不按路由挑) → 多 v6 机器上 QUIC 照样能握手。
    # 实测 v2.12.3: 从外部连"非默认 src 的 v6 地址"能连上; 同机裸 UDP 服务则回包源地址不符。
    hbin = ""
    for cand in ("/usr/local/bin/hysteria", "/usr/bin/hysteria"):
        if os.path.isfile(cand):
            hbin = cand
            break
    hver = ""
    if hbin:
        m = re.search(r"(\d+\.\d+\.\d+)", run([hbin, "version"], timeout=5))
        hver = m.group(1) if m else ""
    oob_ok = None
    if hver:
        try:
            p1, p2, p3 = (int(x) for x in hver.split("."))
            oob_ok = (p1, p2, p3) >= (2, 12, 3)      # 2.12.3 起实测带 OOB 源地址保留
        except Exception:
            oob_ok = None
    globals6 = ip6_globals()
    g6_addrs = [a["addr"] for a in globals6]
    src6, route_line = v6_src_for("2606:4700:4700::1111")      # 内核出/回包实际会用的 v6 源地址
    if not src6:
        src6, route_line = v6_src_for("2001:4860:4860::8888")
    share_host = ""
    for cand in (os.path.join(install_dir, "nodes", name, "share.txt"),
                 os.path.join(install_dir, "nodes", name, "client.yaml")):
        try:
            m = re.search(r"@\[([0-9a-fA-F:]+)\]:", open(cand, encoding="utf-8", errors="replace").read())
            if m:
                share_host = m.group(1).lower()
                break
        except Exception:
            continue
    addr_eff = None
    if host_kind == "v6" and host_addr:
        addr_eff = host_addr
    elif host_kind == "v4":
        addr_eff = None
    elif share_host:
        addr_eff = share_host
    elif len(g6_addrs) == 1:
        addr_eff = g6_addrs[0]
    # else: 双栈/全 v6 且本机多个 v6 → 对外用哪个是"多选", 不能瞎猜, addr 留 null

    risk, note, match = "unknown", "", None
    if not g6_addrs:
        risk = "no_v6_route"
        note = "本机没有全局 IPv6 地址: 客户端用 v6 连必然失败 (Network is unreachable)"
    elif not src6:
        risk = "no_v6_route"
        note = "ip -6 route get 取不到 IPv6 源地址 (可能没有 v6 默认路由): v6 出/回包不可用"
    elif host_kind == "v4":
        risk, match = "ok", None
        note = "节点只监听 IPv4, 不涉及 IPv6 源地址问题"
    elif addr_eff:
        match = (addr_eff == src6)
        if match:
            risk = "ok"
            note = "内核回包源地址与节点地址一致 (%s), QUIC 无源地址错配风险" % src6
        else:
            risk = "src_mismatch"
            note = ("内核回包源地址 %s ≠ 节点地址 %s: 客户端连该 v6 会 QUIC 握手超时。"
                    "修法(需你确认后执行, kctl 不会改): ip -6 route replace default via <GW> dev <DEV> src %s"
                    % (src6, addr_eff, addr_eff))
    else:
        # 多 v6 / 双栈: 内核默认会用一个固定的 src 回包 (裸 UDP 服务会因此错配)
        bad = [a for a in g6_addrs if a != src6]
        if not bad:
            risk, match = "ok", True
            note = "所有全局 IPv6 都与内核回包源地址一致 (%s)" % src6
        else:
            match = False
            if oob_ok:
                risk = "os_src_mismatch_mitigated"
                note = ("OS 层面: 本机有 %d 个全局 IPv6, 内核默认用 %s 回包 (裸 UDP 服务会有源地址错配); "
                        "但 hysteria %s 用 quic-go 的 OOB(IPV6_PKTINFO) 保留回包源地址 = 客户端拨号的目标地址, "
                        "实测从外部连 %s 也能正常握手。同一台机器上非 OOB 的 UDP 服务(某些 sing-box/TUIC 版本)才会"
                        "出现『ping 通、QUIC 握手超时』。若仍超时, 按 quic_risk_note 的判别步骤先排除防火墙"
                        % (len(g6_addrs), src6, hver, g6_addrs[0]))
    entry["ipv6"] = {
        "globals": g6_addrs,
        "globals_detail": globals6,
        "listen_host_kind": host_kind,          # dual | v4 | v6 | unknown
        "share_host_v6": share_host,
        "addr_v6_effective": addr_eff,          # 多个 v6 时为 null (不能瞎猜)
        "kernel_src_v6": src6 or None,
        "os_src_mismatch": (None if host_kind in ("v4", "unknown") or not g6_addrs else
                            any(a != src6 for a in (g6_addrs if not addr_eff else [addr_eff]))),
        "hysteria_version": hver or None,
        "oob_src_preserved": oob_ok,            # quic-go OOB: 回包源地址 = 拨号目标地址
        "mitigation": "hysteria/quic-go 的 OOBCapablePacketConn 用 IPV6_PKTINFO 保留回包源地址; "
                      "实测 v2.12.3 从外部连非默认 v6 地址可正常 QUIC 握手",
        "safe_v6_addr": src6 or None,           # 唯一能正常回包的 v6 (多个 v6 时)
        "src_v6_match": match,
        "quic_risk": risk,
        "quic_risk_note": note,
        "route_probe": route_line,
        "fix_hint": (None if risk not in ("src_mismatch", "os_src_mismatch_mitigated") else
                     "ip -6 route replace default via <GW> dev <DEV> src %s  # 只读建议, kctl 不会执行" %
                     (addr_eff or "<节点对外 v6>")),
    }

    stale = entry["cert_stale"]
    notes = []
    if stale is True:
        notes.append("副本与源证书内容不一致（续期后未重新复制）: 重新 node create 或改用 --cert-mode link")
    if entry["cert_source_missing"]:
        notes.append("证书源路径已不存在（link 断了或源被删）")
    if entry["cert_readable_by_service"] is False:
        notes.append("服务用户读不到证书: chmod 644 / setfacl -m u:<svc>:r--")
    if entry["cert_key_readable_by_service"] is False:
        notes.append("服务用户读不到私钥: chown root:<svc> + chmod 640 / setfacl -m u:<svc>:r--")
    if notes:
        entry["cert_notes"] = notes
    nodes.append(entry)
nodes.sort(key=lambda n: (n["name"] != "default", n["name"]))   # default 恒在首位（与面板一致）
# auth_source: 每节点 auth{} 的唯一来源是面板 node_auth_summary()；不可用时降级为空的 auth{}，
# 且这里明说"读不到"，不把缺数据装成"这个节点没有用户"。
doc = {"count": len(nodes), "nodes": nodes, "auth_source": auth_source,
       "placeholder_default": placeholder_default}
if auth_error:
    doc["auth_error"] = auth_error
print(json.dumps(doc, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ server certs (只读)
# 列出 $HY2_ETC 里的证书/私钥: 来源(copy 副本 vs link 直引)、源路径、服务用户是否可读、
# 副本是否已落后于源、被哪个节点引用。**只读**: 不复制、不改权限、不重启。
_kctl_cmd_server_certs() {
  local facts; facts="$(_kctl_cert_facts_json)"
  _kctl_emit "$(python3 - "$facts" <<'PY'
import json, sys
try:
    doc = json.loads(sys.argv[1])
except Exception:
    doc = {"certs": [], "nodes": {}, "etc_dir": "", "service_user": ""}

certs = doc.get("certs") or []
nodes = doc.get("nodes") or {}
stale = [c["path"] for c in certs if c.get("stale") is True]
unreadable = [c["path"] for c in certs if c.get("readable_by_service") is False]
missing = [c["path"] for c in certs if c.get("source_missing")]
print(json.dumps({
    "etc_dir": doc.get("etc_dir", ""),
    "service_user": doc.get("service_user", ""),
    "count": len(certs),
    "stale_count": len(stale),
    "unreadable_count": len(unreadable),
    "source_missing_count": len(missing),
    "certs": certs,
    "nodes": nodes,
    "note": "只读视图: 不复制、不改权限。stale=true 表示副本内容已和源证书不一致（续期后没重新复制）；"
            "link 模式请确认源文件在续期后仍对服务用户可读（续期目录建议 setfacl -d -m u:<svc>:r--）。",
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ ports free (只读)
# 给 PCC「填个数自动挑跳跃区间 / 自动挑一个空闲端口」用的**只读**命令。
#   * 探测逻辑**不在这里重复实现**：全部交给面板 pick_free_hop_range（唯一实现），
#     本函数只做参数校验 + 把面板 payload 收成 PCC 约定的 data 形状；
#   * 不写文件、不常驻 bind、不碰防火墙 → 非 root 也能跑；
#   * 找不到连续窗口 → CONFLICT/exit 5 并带建议（提高 --min / 减小 --count / 换 --min --max）。
_kctl_cmd_server_ports_free() {
  local count="" minp="10000" maxp="65000" proto="both"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --count) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--count 缺少取值" "null" 2; return 2; }; count="$2"; shift 2 ;;
      --min)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--min 缺少取值" "null" 2; return 2; }; minp="$2"; shift 2 ;;
      --max)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--max 缺少取值" "null" 2; return 2; }; maxp="$2"; shift 2 ;;
      --proto) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--proto 缺少取值" "null" 2; return 2; }; proto="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1 (server ports free 只认 --count/--min/--max/--proto)" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$count" ]] || { _json_fail INVALID_ARGUMENT "缺少 --count N (要找几个连续空闲端口, 1-100)" "null" 2; return 2; }
  [[ "$count" =~ ^[0-9]+$ ]] && (( count >= 1 && count <= 100 )) || {
    _json_fail INVALID_ARGUMENT "--count 应为 1-100 的整数 (当前 '$count')" "null" 2; return 2; }
  case "$proto" in
    udp|tcp|both) ;;
    *) _json_fail INVALID_ARGUMENT "--proto 只允许 udp|tcp|both (当前 '$proto')" "null" 2; return 2 ;;
  esac
  for _p in "$minp" "$maxp"; do
    [[ "$_p" =~ ^[0-9]+$ ]] || { _json_fail INVALID_ARGUMENT "端口必须是整数: '$_p'" "null" 2; return 2; }
  done
  (( minp >= 1024 )) || { _json_fail INVALID_ARGUMENT "--min 要 ≥1024 (低于它是系统保留端口): $minp" "null" 2; return 2; }
  (( maxp <= 65535 )) || { _json_fail INVALID_ARGUMENT "--max 要 ≤65535: $maxp" "null" 2; return 2; }
  (( minp <= maxp )) || { _json_fail INVALID_ARGUMENT "--min ($minp) 不能大于 --max ($maxp)" "null" 2; return 2; }
  (( maxp - minp + 1 >= count )) || {
    _json_fail INVALID_ARGUMENT "区间 $minp-$maxp 只有 $((maxp - minp + 1)) 个端口, 装不下 $count 个: 调小 --count 或放宽 --min/--max" "null" 2
    return 2; }

  _kctl_require_installed || return $?
  # 唯一实现: 面板 pick_free_hop_range (ss 口径 + 别的节点 listen 整段 + TCP/UDP bind)
  _hy2_machine_call __pick_hop_range --count "$count" --base "$minp-$maxp" --proto "$proto"
  local prc=$?
  if [[ $prc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
  fi
  local shaped prc2
  # 面板 payload 收成 PCC 约定的 data 形状; python 先吐退出码, 再吐 code/message/data。
  # (用 argv 传 payload: 这里同时用了 heredoc 当程序, stdin 已被占用)
  shaped=$(python3 - "${_HY2_PAYLOAD:-}" "$proto" "$minp" "$maxp" "$count" <<'PY'
import json, sys
raw, proto, minp, maxp, count = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
try:
    d = json.loads(raw or "null")
except Exception:
    d = None
if not isinstance(d, dict):
    d = {}
# 失败时面板把明细放在 payload 里 (message 单独给), 这里合并回来
if isinstance(d.get("payload"), dict):
    merged = dict(d["payload"])
    merged.setdefault("code", d.get("code"))
    merged.setdefault("message", d.get("message"))
    d = merged
ok = bool(d.get("ok")) and str(d.get("code") or "").upper() not in ("CONFLICT", "INVALID_ARGUMENT", "INTERNAL")
data = {
    "range": d.get("range") or "",
    "start": d.get("start"),
    "end": d.get("end"),
    "count": d.get("count", count),
    "scanned_ms": d.get("scanned_ms"),
    "skipped": d.get("skipped") or [],
    "skipped_count": d.get("skipped_count", 0),
    "methods": d.get("methods") or [],
    "proto": d.get("proto") or proto,
    "base": d.get("base") or [minp, maxp],
    "candidates_scanned": d.get("candidates_scanned"),
    "candidates_truncated": d.get("candidates_truncated"),
    "probed_ports": d.get("probed_ports"),
    "other_node_ranges": d.get("other_node_ranges") or [],
}
if d.get("suggestion"):
    data["suggestion"] = d["suggestion"]
if ok:
    print(0)
    print(json.dumps(data, ensure_ascii=False))
else:
    code = str(d.get("code") or "CONFLICT")
    if code not in ("CONFLICT", "INVALID_ARGUMENT"):
        code = "CONFLICT"
    print(2 if code == "INVALID_ARGUMENT" else 5)
    print(code)
    print(d.get("message") or "在 %d-%d 里找不到连续 %d 个全空闲的端口" % (minp, maxp, count))
    print(json.dumps(data, ensure_ascii=False))
PY
)
  prc2=$(printf '%s\n' "$shaped" | sed -n '1p')
  if [[ "$prc2" == "0" ]]; then
    _kctl_emit "$(printf '%s\n' "$shaped" | sed -n '2p')" "ok"
    return 0
  fi
  local ecode emsg edata
  ecode=$(printf '%s\n' "$shaped" | sed -n '2p')
  emsg=$(printf '%s\n' "$shaped" | sed -n '3p')
  edata=$(printf '%s\n' "$shaped" | sed -n '4p')
  if ! [[ "$prc2" =~ ^[0-9]+$ ]]; then
    prc2=5; ecode="CONFLICT"; edata="null"
    emsg="端口区间探测没有返回可用结果（面板输出无法解析）: ${_HY2_ERRLOG:-无}"
  fi
  [[ -n "$ecode" && "$ecode" != "null" ]] || ecode="CONFLICT"
  [[ -n "$edata" && "$edata" != "null" ]] || edata="null"
  _json_fail "$ecode" "${emsg:-在 $minp-$maxp 里找不到连续 $count 个全空闲的端口: 提高 --min / 减小 --count / 换 --min --max}" "$edata" "$prc2"
  return "$prc2"
}

# ------------------------------------------------------------------ firewall (只读)
# 端口跳跃/节点的 UDP 端口到底被谁放行了? 只读探测, 不写任何规则。
# 判定口径 (与用户机器现状对齐, 三套并存时如实报 multiple):
#   ufw 装了: command -v ufw 或 command -v iptables
#   ufw 在跑: ufw status 含 "Status: active" 或 iptables -S 有 ^-A|ufw
#             或 nft list table inet filter 命中 'ct state|comment "ufw|"ufw'
#   nft 装了: command -v nft
#   nft 在跑: systemctl is-active nftables / nftables-ufw-panel.service
#             或 nft list ruleset 命中 'polkadot|ufw-panel|ct state'
#   启用的单元: systemctl is-enabled ufw / nftables (enabled|static|indirect)
# ★ 一定要识别用户机器上的自定义单元 nftables-ufw-panel.service:
#   RemainAfterExit=yes → active(exited) 表示规则已加载, 不是"防火墙没开"
#
# ★ 结构化探测是**唯一实现**（_kctl_fw_probe_json）：`server firewall`（只读命令）与
#   `server nodes`（每节点 firewall{}）都吃同一份判定 —— 两处各抄一遍后端识别必然漂移。
_kctl_fw_probe_json() {  # $1=etc → 打印 JSON
  python3 - "$1" <<'PY'
import json, os, re, subprocess, sys

etc = sys.argv[1]


def run(cmd, timeout=6):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout or ""
    except Exception:
        return ""


def have(b):
    return bool(run(["bash", "-c", "command -v %s 2>/dev/null" % b]).strip())


def unit_state(u):
    act = run(["systemctl", "is-active", u]).strip().splitlines()
    act = act[0].strip() if act else ""
    en = run(["systemctl", "is-enabled", u]).strip().splitlines()
    en = en[0].strip() if en else ""
    for bad in ("not be booted", "Failed to", "No such file"):
        if bad in act:
            act = "unknown"
        if bad in en:
            en = "unknown"
    return {"unit": u, "active": act or "unknown", "enabled": en or "unknown",
            "running": act in ("active", "activating", "reloading", "exited")}


installed = {"ufw": have("ufw") or have("iptables"), "iptables": have("iptables"),
             "nft": have("nft"), "firewalld": have("firewall-cmd")}
ufw_status = run(["ufw", "status"])
ufw_verbose = run(["ufw", "status", "verbose"])
iptables_S = run(["iptables", "-S"])
nft_ruleset = run(["nft", "list", "ruleset"])
nft_inet = run(["nft", "list", "table", "inet", "filter"])

signals = {"ufw": [], "nftables": []}
if "Status: active" in ufw_status:
    signals["ufw"].append("ufw status = Status: active")
if re.search(r"^-A\s+\S*ufw", iptables_S, re.M):
    signals["ufw"].append("iptables -S 里有 ufw 链")
if re.search(r'ct state|comment "ufw|"ufw', nft_inet):
    signals["ufw"].append("nft inet filter 命中 ufw 规则 (ct state/comment ufw)")
if unit_state("nftables")["running"]:
    signals["nftables"].append("systemctl is-active nftables")
if unit_state("nftables-ufw-panel.service")["running"]:
    signals["nftables"].append("systemctl is-active nftables-ufw-panel.service (自定义 RemainAfterExit 单元)")
if re.search(r"polkadot|ufw-panel", nft_ruleset):
    signals["nftables"].append("nft list ruleset 命中 polkadot/ufw-panel")
if re.search(r"ct state", nft_ruleset):
    signals["nftables"].append("nft list ruleset 命中 ct state (注意: ufw 的 inet filter 规则也长这样)")

active = {"ufw": bool(installed["ufw"]) and bool(signals["ufw"]),
          "nftables": bool(installed["nft"]) and bool(signals["nftables"])}
active["iptables"] = bool(installed["iptables"]) and bool(iptables_S.strip()) and not active["ufw"]

units = {u: unit_state(u) for u in ("ufw", "nftables", "nftables-ufw-panel.service")}

backends = [b for b, v in active.items() if v]
if len(backends) > 1:
    backend = "multiple"
elif backends:
    backend = backends[0]
else:
    backend = "none"


def port_range(spec):
    spec = spec.strip()
    m = re.match(r"^(\d+)(?:[:\-](\d+))?$", spec)
    if not m:
        return None
    a = int(m.group(1)); b = int(m.group(2) or m.group(1))
    return (a, b)


opened = []
# ---- ufw ----
for line in ufw_status.splitlines():
    m = re.match(r"^\s*(\S+)\s+(ALLOW|DENY|REJECT|LIMIT)\b", line)
    if m:
        spec = m.group(1)
        action = m.group(2)
        rng = None
        proto = ""
        if "/" in spec:
            spec2, proto = spec.split("/", 1)
            rng = port_range(spec2)
        else:
            rng = port_range(spec)
            for p in ("tcp", "udp"):
                if " %s " % p in line or line.rstrip().endswith(p):
                    proto = p
                    break
        if rng:
            opened.append({"source": "ufw", "action": action, "start": rng[0], "end": rng[1],
                           "proto": proto or "any", "raw": line.strip()})
# ---- iptables (ufw 落下来的 ACCEPT 也在这里) ----
for line in iptables_S.splitlines():
    if "ACCEPT" not in line and "REDIRECT" not in line:
        continue
    m = re.search(r"--dport\s+(\d+)(?::(\d+))?", line)
    if not m:
        continue
    proto = "tcp" if "-p tcp" in line else ("udp" if "-p udp" in line else "any")
    kind = "ACCEPT" if "ACCEPT" in line else "REDIRECT"
    opened.append({"source": "iptables", "action": kind, "start": int(m.group(1)),
                   "end": int(m.group(2) or m.group(1)), "proto": proto, "raw": line.strip()})
# ---- nft (内核自己建的 hysteria_<hash> 表是 REDIRECT; ufw 的 inet filter 是 ACCEPT) ----
for line in nft_ruleset.splitlines():
    m = re.search(r"(udp|tcp)?\s*dport\s+(\d+)(?:-(\d+))?\s+(accept|redirect to :(\d+))", line)
    if not m:
        continue
    proto = m.group(1) or "any"
    opened.append({"source": "nft", "action": "REDIRECT" if m.group(4).startswith("redirect") else "ACCEPT",
                   "start": int(m.group(2)), "end": int(m.group(3) or m.group(2)),
                   "proto": proto, "raw": line.strip(),
                   "note": "内核自建 hysteria_* 表: 把区间端口 REDIRECT 到主端口 (不是放行)"})


def covered(port, proto):
    for o in opened:
        if o["action"] != "ACCEPT":
            continue
        if o["start"] <= port <= o["end"] and o["proto"] in (proto, "any"):
            return o
    return None


# INPUT 链 policy=accept 且该端口没有显式 drop = 已放行（没有 ACCEPT 规则也通）。
# 只认显式 ACCEPT 会把 policy-accept 的机器误报成"没放行/连不上"（实测 RN 即此型:
# INPUT policy accept、仅 8799 被 drop，节点 UDP 端口外部真连通却报 first_port_open=false）。
_input_policies = []
for _m in re.finditer(r"hook\s+input\b[^;{]*;\s*policy\s+(accept|drop)", nft_ruleset):
    _input_policies.append(_m.group(1))
for _ln in iptables_S.splitlines():
    _m = re.match(r"^-P\s+INPUT\s+(ACCEPT|DROP)\b", _ln.strip())
    if _m:
        _input_policies.append(_m.group(1).lower())
_input_policy_accept = bool(_input_policies) and all(p == "accept" for p in _input_policies)
_dropped = []
for _ln in (nft_ruleset + "\n" + iptables_S).splitlines():
    if not re.search(r"\b(drop|reject|DROP|REJECT)\b", _ln):
        continue
    _m = re.search(r"(?:--dport|dport)\s+(\d+)(?:[:\-](\d+))?", _ln)
    if not _m:
        continue
    _proto = "tcp" if re.search(r"\btcp\b|-p tcp", _ln) else ("udp" if re.search(r"\budp\b|-p udp", _ln) else "any")
    _dropped.append((int(_m.group(1)), int(_m.group(2) or _m.group(1)), _proto))


def port_open(port, proto):
    """返回 (open_bool, via): explicit|policy-accept|dropped|None"""
    if covered(port, proto):
        return True, "explicit"
    for a, b, p in _dropped:
        if a <= port <= b and p in (proto, "any"):
            return False, "dropped"
    if _input_policy_accept:
        return True, "policy-accept"
    return False, None


# ---- pcc-auto 标记规则: `kctl server firewall allow` 自己加的, `deny` 只删这些 ----
#   标记写死成 pcc-auto-<port> 两个后端都认: ufw 的规则注释 / iptables 的 -m comment /
#   nft 独立表 inet pcc_auto 里的 rule comment。deny 只按这个标记删 → 不碰用户手加的规则。
#   ★ 用户机器上还有别的自动化写下的注释 (实测有 catSafety-auto), 那些**不是我们的**, 不能删。
nft_pcc_auto = run(["nft", "list", "table", "inet", "pcc_auto"])
pcc_auto_table_present = bool(nft_pcc_auto.strip()) and "No such file" not in nft_pcc_auto \
    and "not found" not in nft_pcc_auto.lower()
auto_rules = []
for line in ufw_status.splitlines():
    if "pcc-auto-" not in line:
        continue
    # `443/tcp (v6)   ALLOW IN   Anywhere (v6)  # ...`：ufw 的一条规则在 status 里是 v4+v6 两行，
    # 两行都列出来（auto_rules 是"我们的规则清单"，少一行会让人以为 v6 没放行）
    m = re.match(r"^\s*(\S+?)(?:\s+\(v6\))?\s+(ALLOW|DENY|REJECT|LIMIT)\b", line)
    if not m:
        continue
    spec = m.group(1)
    p_port, p_proto = spec, ""
    if "/" in spec:
        p_port, p_proto = spec.split("/", 1)
    auto_rules.append({"backend": "ufw", "action": m.group(2),
                       "port": int(p_port) if re.match(r"^\d+$", p_port) else 0,
                       "proto": p_proto or "both", "v6": "(v6)" in line,
                       "raw": line.strip()})
for line in iptables_S.splitlines():
    if "pcc-auto-" not in line:
        continue
    m = re.search(r"--dport\s+(\d+)", line)
    proto = "tcp" if "-p tcp" in line else ("udp" if "-p udp" in line else "any")
    auto_rules.append({"backend": "iptables", "action": "ACCEPT" if "ACCEPT" in line else "OTHER",
                       "port": int(m.group(1)) if m else 0, "proto": proto, "raw": line.strip()})
for line in nft_pcc_auto.splitlines():
    if "pcc-auto-" not in line:
        continue
    m = re.search(r"(?:udp|tcp)?\s*dport\s+(\d+)", line)
    proto = "tcp" if re.search(r"\btcp\b", line) else ("udp" if re.search(r"\budp\b", line) else "any")
    auto_rules.append({"backend": "nftables", "action": "accept" if "accept" in line else "other",
                       "port": int(m.group(1)) if m else 0, "proto": proto, "raw": line.strip()})

def auto_for(start, end):
    return [r for r in auto_rules if r["port"] and start <= r["port"] <= end]

# ---- 每个节点的端口/区间放行情况 ----
nodes = []
for fn in sorted(os.listdir(etc)) if os.path.isdir(etc) else []:
    if not fn.endswith(".yaml"):
        continue
    name = "default" if fn == "config.yaml" else fn[:-5]
    text = ""
    try:
        text = open(os.path.join(etc, fn), encoding="utf-8", errors="replace").read()
    except Exception:
        pass
    if name == "default" and any(
            ("your.domain.net" in ln or "your@email.com" in ln)
            for ln in text.splitlines() if not ln.lstrip().startswith("#")):
        continue    # 样本占位不是真节点, 不算端口/放行判定
    m = re.search(r'^[ \t]*listen:[ \t]*["\']?[^:"\']*:(\d+)(?:-(\d+))?', text, re.M)
    if not m:
        continue
    start = int(m.group(1)); end = int(m.group(2) or m.group(1))
    first, first_via = port_open(start, "udp")
    if end == start:
        full = first
        missing = []
    else:
        missing = [p for p in range(start, end + 1) if not port_open(p, "udp")[0]][:10]
        full = first if not missing else None
    # 非 root 时 ufw/nft 往往读不到：那时 covered() 的 None 是"读不到"，**不是"没放行"**。
    # 两者必须区分（否则会把"非 root"说成"端口没开"）→ 非 root 一律 None，让上层判 unknown。
    _root = os.geteuid() == 0
    nodes.append({
        "name": name, "listen": "%d-%d" % (start, end) if end != start else str(start),
        "port": start, "hop": end != start,
        "first_port_open": (bool(first) if _root else None),
        "first_port_open_via": (first_via if _root else None),
        "hop_range_open": ((bool(full) if end != start else bool(first)) if _root else None),
        "missing_sample": missing,
        # 这个节点区间内由 pcc-auto 标记的规则（kctl 自己加的，可被 deny 回收）
        "auto_rules": auto_for(start, end),
    })

# ---- nft 的 accept 不是终态：别的表里若有 policy drop / 针对端口的 drop，独立表里的 accept 救不了 ----
# 与 firewall allow/deny 的复查同一口径（那边是逐端口取证，这里是全局取证）；只读 ruleset，
# 读不到就 None（不冒充结论）。
nft_shadow = None
nft_blocked = False
if installed["nft"]:
    _rs = run(["nft", "list", "ruleset"], timeout=6)
    if _rs:
        _hard = [ln.strip() for ln in _rs.splitlines()
                 if re.search(r"dport\s+\d+", ln) and re.search(r"\b(drop|reject)\b", ln)]
        _input_drop = bool(re.search(r"hook\s+input\b[^;{]*;\s*policy\s+drop", _rs))
        nft_shadow = {"policy_drop_present": _input_drop,
                      "input_policy_drop": _input_drop,
                      "dport_drop_rule_count": len(_hard),
                      "dport_drop_rules": _hard[:5]}
        nft_blocked = _input_drop

notes = []
if not os.geteuid() == 0:
    notes.append("非 root 运行: ufw status / nft list ruleset 可能读不到, 判定会不完整 (用 root 再跑一次)")
if not installed["ufw"] and not installed["nft"] and not installed["iptables"]:
    notes.append("没装 ufw/nft/iptables: 本机没有主机防火墙, 端口是否可达取决于云厂商安全组")
if units["nftables-ufw-panel.service"]["active"] == "active":
    notes.append("检测到 nftables-ufw-panel.service (active): 这是 RemainAfterExit 型单元, "
                 "active(exited) 表示规则已加载, 不要当成'防火墙没开'")
if signals["nftables"] and all("ct state" in x for x in signals["nftables"]):
    notes.append("nftables 的判定只靠 'ct state' 一条命中, 而这条通常是 ufw 自己的 inet filter 规则: "
                 "真正常驻的防火墙其实只有 ufw (systemd nftables 单元未启用) —— 两套同时命中时按 multiple 如实报, 但排障只看 ufw")
if any(n["hop"] for n in nodes):
    notes.append("端口跳跃: 宿主侧只需放行区间**首端口** —— 内核在 PREROUTING(dstnat) 就把其它端口 "
                 "REDIRECT 到首端口, 且 nat 先于 filter/INPUT; 但**云安全组/NAT 网关在主机之外, 必须放行整段 UDP**")
if any(n["hop"] and not n["hop_range_open"] and n["first_port_open"] for n in nodes):
    notes.append("有节点开着跳跃但区间没在宿主防火墙整段放行: 宿主侧仍可用(靠 REDIRECT), "
                 "云安全组若只放首端口 → 客户端跳到其它端口时被丢, 表现为 QUIC 握手超时")
if any(n["hop"] and not n["first_port_open"] for n in nodes):
    notes.append("有节点的跳跃**首端口**都没放行: 客户端必然连不上")

print(json.dumps({
    "backend": backend,
    "backends_active": backends,
    "installed": {"ufw": installed["ufw"], "nftables": installed["nft"],
                  "iptables": installed["iptables"], "firewalld": installed["firewalld"]},
    "active": active,
    "units": units,
    "signals": signals,
    "ufw_status_head": [l for l in ufw_status.splitlines()][:4],
    "ports_open": opened[:80],
    "ports_open_count": len(opened),
    "nodes": nodes,
    # pcc-auto 标记的规则（allow 自己加的、deny 只删这些）+ 独立表是否已存在
    "auto_rules": auto_rules,
    "auto_rules_count": len(auto_rules),
    # nft 语义取证：nft 的 accept 不是终态（别的表 policy drop / 端口 drop 会盖住它）
    "nft_shadow": nft_shadow,
    "nft_blocked": nft_blocked,
    "pcc_auto_table_present": pcc_auto_table_present,
    "marker_prefix": "pcc-auto-",
    "hop_range_open": all(n["hop_range_open"] for n in nodes if n["hop"]) if any(n["hop"] for n in nodes) else None,
    "notes": notes,
    "scope": "只读: 不写 ufw/nft/iptables 规则, 不改任何配置",
}, ensure_ascii=False))
PY
}

_kctl_cmd_server_firewall() {
  local etc; etc="$(_kctl_etc_dir)"
  _kctl_emit "$(_kctl_fw_probe_json "$etc")" "ok"
}

_kctl_cmd_server_firewall_status() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)
        [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }
        name="$2"; shift 2 ;;
      --json) shift ;; # 全局已处理; 容错
      *) _json_fail INVALID_ARGUMENT "未知参数: $1 (server firewall status 只认 --name/--json)" "null" 2; return 2 ;;
    esac
  done
  local etc; etc="$(_kctl_etc_dir)"
  local probe
  probe="$(_kctl_fw_probe_json "$etc")"
  local out
  out="$(python3 - "$probe" "$name" "$(id -u)" <<'PY'
import json, os, shutil, subprocess, sys

probe = json.loads(sys.argv[1] or "{}")
name = sys.argv[2] or ""
try:
    uid = int(sys.argv[3] or "1")
except Exception:
    uid = 1

def run(cmd, timeout=6):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return (r.stdout or "").strip()
    except Exception:
        return ""

def have(b):
    return bool(shutil.which(b))

# ---- catSafety 探测 (与 allow/deny 同一口径: command -v / which) ----
catsafety_bin = ""
for cand in ("catSafety", "catsafety"):
    p = shutil.which(cand)
    if p:
        catsafety_bin = p
        break
catsafety_exec = bool(catsafety_bin) and os.path.exists(catsafety_bin) and os.access(catsafety_bin, os.X_OK)

# ---- firewalld 探测 (probe 只记录 installed; status 需要 active 状态) ----
installed = probe.get("installed") or {}
firewalld_installed = bool(installed.get("firewalld")) or have("firewall-cmd")
firewalld_active = False
firewalld_state = ""
if have("firewall-cmd"):
    firewalld_state = run(["firewall-cmd", "--state"], timeout=6)
    # 只把 "running" 视为生效; 其它输出(not running/错误)不冒充
    firewalld_active = (firewalld_state == "running")

# ---- backend: 复用 probe 判定, 补上 firewalld active 的情况 ----
backend = probe.get("backend") or "none"
backends_active = [b for b in (probe.get("backends_active") or []) if b in ("ufw", "nftables", "iptables")]
if firewalld_active and "firewalld" not in backends_active:
    backends_active = backends_active + ["firewalld"]
    if backend == "none":
        backend = "firewalld"
    elif backend in ("ufw", "nftables", "iptables", "firewalld"):
        backend = "multiple"
    # 已是 multiple 则保持

# ---- writable / reason ----
is_root = (uid == 0)
active_map = probe.get("active") or {}
has_native = bool(active_map.get("ufw") or active_map.get("nftables") or active_map.get("iptables")) \
    or any(b in ("ufw", "nftables", "iptables") for b in backends_active)

notes = []
for n in (probe.get("notes") or []):
    if isinstance(n, str) and n and n not in notes:
        notes.append(n)

if catsafety_exec:
    notes.append("catSafety 已检测到: %s (allow/deny 会优先尝试 catSafety, 失败回退内置逻辑)".format(catsafety_bin))
elif catsafety_bin:
    notes.append("catSafety 已发现但不可执行: %s".format(catsafety_bin))
else:
    notes.append("catSafety 未检测到: 沿用内置防火墙逻辑 (非阻断); 建议安装 catSafety 统一管理端口。")

if firewalld_active:
    notes.append("firewalld 状态: running (已探测)")
elif firewalld_installed:
    notes.append("firewalld 已安装但未处于 running 状态 (firewall-cmd --state=%s)".format(firewalld_state or "unknown"))

if backend == "none":
    notes.append("未检测到生效的主机防火墙: 端口可达性可能取决于云厂商安全组/NAT 网关 (PCC 无法直接修改)")

writable = False
reason = ""
if not is_root:
    writable = False
    if catsafety_exec or has_native or firewalld_active:
        reason = "检测到防火墙后端, 但当前非 root: allow/deny 需要 root 权限 (ufw/nft/iptables/catSafety 均需提权)"
    elif backend == "none" and not catsafety_exec:
        reason = "未检测到生效的防火墙后端, 且当前非 root; 本机可能无主机防火墙或由云安全组控制"
    else:
        reason = "当前非 root, 无法修改防火墙"
else:
    if catsafety_exec:
        writable = True
        reason = "检测到 catSafety (可执行): allow/deny 将优先走 catSafety (owner=hysteria2), 失败时回退内置后端逻辑"
    elif has_native:
        native_list = [b for b in backends_active if b in ("ufw", "nftables", "iptables")]
        if not native_list:
            # probe backend 可能是 multiple/单后端但 backends_active 未同步时, 兜底用 active_map
            for k in ("ufw", "nftables", "iptables"):
                if active_map.get(k):
                    native_list.append("nftables" if k == "nftables" else k)
        writable = True
        reason = "检测到可写的本机防火墙后端 (%s): allow/deny 可按内置逻辑写入" % (",".join(native_list) or backend)
    elif firewalld_active:
        writable = False
        reason = "检测到 firewalld 处于 running, 但内置 allow/deny 暂不直接写 firewalld; 需 catSafety 或手工处理"
    elif backend == "none":
        writable = False
        reason = "未检测到生效的防火墙后端 (ufw/nftables/iptables/firewalld 均未生效): 本机可能不拦端口, 或由云安全组/NAT 网关控制 (PCC 无法直接修改)"
    else:
        writable = False
        reason = "检测到后端=%s, 但当前没有可用的写入路径" % backend

out = {
    "name": name or None,
    "backend": backend,
    "writable": writable,
    "reason": reason,
    "notes": notes,
    # 附加字段 (只读诊断, 不影响 allow/deny)
    "catsafety": {"detected": bool(catsafety_bin), "executable": catsafety_exec, "bin": catsafety_bin or None},
    "firewalld": {"installed": firewalld_installed, "active": firewalld_active, "state": firewalld_state or None},
    "backends_active": backends_active,
    "probe_backend": probe.get("backend") or "none",
    "scope": "只读: 不写 ufw/nft/iptables/firewalld 规则, 不改任何配置",
}
print(json.dumps(out, ensure_ascii=False))
PY
)"
  _kctl_emit "$out" "ok"
}

_kctl_cmd_server_firewall_plan() {  # 只读: 计算 allow/deny 将做什么，不写规则、不调用 allow/deny
  local op="" name="" port="" proto="udp"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --op)    [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--op 缺少取值 (allow|deny)" "null" 2; return 2; }; op="$2"; shift 2 ;;
      --name)
        [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }
        name="$2"; shift 2 ;;
      --port)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--port 缺少取值" "null" 2; return 2; }; port="$2"; shift 2 ;;
      --proto) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--proto 缺少取值" "null" 2; return 2; }; proto="$2"; shift 2 ;;
      --json) shift ;; # 全局已处理; 容错
      *) _json_fail INVALID_ARGUMENT "未知参数: $1 (server firewall plan 只认 --op/--port/--proto/--name/--json)" "null" 2; return 2 ;;
    esac
  done
  case "$op" in
    allow|deny) ;;
    "") _json_fail INVALID_ARGUMENT "缺少 --op (allow|deny)" "null" 2; return 2 ;;
    *) _json_fail INVALID_ARGUMENT "--op 只允许 allow|deny（当前 '$op'）" "null" 2; return 2 ;;
  esac
  [[ -n "$port" ]] || { _json_fail INVALID_ARGUMENT "缺少 --port P（只放行单个端口；端口跳跃只传首端口）" "null" 2; return 2; }
  if [[ "$port" =~ ^[0-9]+[:\-][0-9]+$ ]]; then
    _json_fail INVALID_ARGUMENT \
      "只接受单个端口，收到区间 '$port'：宿主侧只需放行跳跃区间的**首端口**（内核在 PREROUTING 就把其它端口 REDIRECT 到首端口），传首端口即可。云安全组要整段，但它在主机之外，PCC/kctl 改不到，只能去云控制台放行" \
      "null" 2
    return 2
  fi
  [[ "$port" =~ ^[0-9]+$ ]] || { _json_fail INVALID_ARGUMENT "端口非法: '$port'（1-65535 的整数）" "null" 2; return 2; }
  port=$((10#$port))
  (( port >= 1 && port <= 65535 )) || { _json_fail INVALID_ARGUMENT "端口越界: $port（1-65535）" "null" 2; return 2; }
  case "$proto" in
    udp|tcp|both) ;;
    *) _json_fail INVALID_ARGUMENT "--proto 只允许 udp|tcp|both（当前 '$proto'）" "null" 2; return 2 ;;
  esac

  local etc probe
  etc="$(_kctl_etc_dir)"
  probe="$(_kctl_fw_probe_json "$etc")"
  local out
  out="$(python3 - "$probe" "$op" "$port" "$proto" "$name" "$(id -u)" <<'PY'
import json, os, re, shutil, subprocess, sys

probe = json.loads(sys.argv[1] or "{}")
op = sys.argv[2]
port = int(sys.argv[3])
proto_arg = sys.argv[4]
name = sys.argv[5] or ""
try:
    uid = int(sys.argv[6] or "1")
except Exception:
    uid = 1

protos = ["udp", "tcp"] if proto_arg == "both" else [proto_arg]
marker = "pcc-auto-%d" % port
comment = marker

def have(b):
    return bool(shutil.which(b))

def run(cmd, timeout=6):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return (r.stdout or "").strip()
    except Exception:
        return ""

# ---- catSafety 探测 (与 status/allow 同口径: command -v / which) ----
catsafety_bin = ""
for cand in ("catSafety", "catsafety"):
    p = shutil.which(cand)
    if p:
        catsafety_bin = p
        break
catsafety_exec = bool(catsafety_bin) and os.path.exists(catsafety_bin) and os.access(catsafety_bin, os.X_OK)

# ---- firewalld 探测 (与 status 同口径) ----
installed = probe.get("installed") or {}
firewalld_installed = bool(installed.get("firewalld")) or have("firewall-cmd")
firewalld_active = False
firewalld_state = ""
if have("firewall-cmd"):
    firewalld_state = run(["firewall-cmd", "--state"], timeout=6)
    firewalld_active = (firewalld_state == "running")

backend = probe.get("backend") or "none"
backends_active = [b for b in (probe.get("backends_active") or []) if b in ("ufw", "nftables", "iptables")]
if firewalld_active and "firewalld" not in backends_active:
    backends_active = backends_active + ["firewalld"]
    if backend == "none":
        backend = "firewalld"
    elif backend in ("ufw", "nftables", "iptables", "firewalld"):
        backend = "multiple"

is_root = (uid == 0)
active_map = probe.get("active") or {}
has_native = bool(active_map.get("ufw") or active_map.get("nftables") or active_map.get("iptables")) \
    or any(b in ("ufw", "nftables", "iptables") for b in backends_active)

# ---- writable/reason (与 status 同口径) ----
writable = False
reason = ""
if not is_root:
    writable = False
    if catsafety_exec or has_native or firewalld_active:
        reason = "检测到防火墙后端, 但当前非 root: allow/deny 需要 root 权限 (ufw/nft/iptables/catSafety 均需提权)"
    elif backend == "none" and not catsafety_exec:
        reason = "未检测到生效的防火墙后端, 且当前非 root; 本机可能无主机防火墙或由云安全组控制"
    else:
        reason = "当前非 root, 无法修改防火墙"
else:
    if catsafety_exec:
        writable = True
        reason = "检测到 catSafety (可执行): allow/deny 将优先走 catSafety (owner=hysteria2), 失败时回退内置后端逻辑"
    elif has_native:
        native_list = [b for b in backends_active if b in ("ufw", "nftables", "iptables")]
        if not native_list:
            for k in ("ufw", "nftables", "iptables"):
                if active_map.get(k):
                    native_list.append("nftables" if k == "nftables" else k)
        writable = True
        reason = "检测到可写的本机防火墙后端 (%s): allow/deny 可按内置逻辑写入" % (",".join(native_list) or backend)
    elif firewalld_active:
        writable = False
        reason = "检测到 firewalld 处于 running, 但内置 allow/deny 暂不直接写 firewalld; 需 catSafety 或手工处理"
    elif backend == "none":
        writable = False
        reason = "未检测到生效的防火墙后端 (ufw/nftables/iptables/firewalld 均未生效): 本机可能不拦端口, 或由云安全组/NAT 网关控制 (PCC 无法直接修改)"
    else:
        writable = False
        reason = "检测到后端=%s, 但当前没有可用的写入路径" % backend

# ---- 复用 probe 里的规则证据做"将要做什么"的只读推演 ----
ports_open = probe.get("ports_open") or []
auto_rules = probe.get("auto_rules") or []

def ufw_matches(proto):
    ours, others = [], []
    for line in [r.get("raw", "") for r in ports_open if r.get("source") == "ufw" and r.get("action") == "ALLOW"]:
        # probe ports_open 里 ufw 行保留 raw; 也用 auto_rules 更精确
        pass
    # 用 auto_rules + ports_open 组合判断
    # ours: auto_rules 中 backend==ufw 且 port==port 且 proto 匹配
    for r in auto_rules:
        if r.get("backend") != "ufw":
            continue
        if int(r.get("port") or 0) != port:
            continue
        rp = r.get("proto") or "any"
        if rp not in (proto, "any", "both"):
            continue
        ours.append(r.get("raw") or ("ufw pcc-auto-%d/%s" % (port, proto)))
    # others: ports_open 里 ufw ACCEPT 命中端口但不是我们的标记
    for o in ports_open:
        if o.get("source") != "ufw" or o.get("action") != "ALLOW":
            continue
        if not (int(o.get("start", -1)) <= port <= int(o.get("end", -2))):
            continue
        op_proto = o.get("proto") or "any"
        if op_proto not in (proto, "any"):
            continue
        raw = o.get("raw") or ""
        if marker not in raw:
            others.append(raw)
    # 去重
    def dedup(xs):
        seen=set(); out=[]
        for x in xs:
            if x in seen: continue
            seen.add(x); out.append(x)
        return out
    return dedup(ours), dedup(others)

def ipt_matches(proto):
    ours, others = [], []
    for r in auto_rules:
        if r.get("backend") != "iptables":
            continue
        if int(r.get("port") or 0) != port:
            continue
        rp = r.get("proto") or "any"
        if rp not in (proto, "any", "both"):
            continue
        ours.append(r.get("raw") or ("iptables pcc-auto-%d/%s" % (port, proto)))
    for o in ports_open:
        if o.get("source") != "iptables" or o.get("action") != "ACCEPT":
            continue
        if not (int(o.get("start", -1)) <= port <= int(o.get("end", -2))):
            continue
        op_proto = o.get("proto") or "any"
        if op_proto not in (proto, "any"):
            continue
        raw = o.get("raw") or ""
        if marker not in raw:
            others.append(raw)
    def dedup(xs):
        seen=set(); out=[]
        for x in xs:
            if x in seen: continue
            seen.add(x); out.append(x)
        return out
    return dedup(ours), dedup(others)

def nft_live_from_probe():
    # probe 里没有 nft handle 列表，但有 auto_rules(backend=nftables) 和 pcc_auto_table_present
    rows = []
    for r in auto_rules:
        if r.get("backend") != "nftables":
            continue
        rows.append({
            "raw": r.get("raw") or "",
            "port": int(r.get("port") or 0),
            "proto": r.get("proto") or "any",
            "marker": (marker in (r.get("raw") or "")) or (int(r.get("port") or 0) == port),
        })
    return rows

actions = []
risks = []
notes = []

# 通用 notes（与 allow/deny 一致的关键信息）
notes.append("本命令为只读 plan: 不写 ufw/nft/iptables 规则, 不调用 allow/deny, 不创建备份。")
notes.append("云安全组 / NAT 网关在主机之外：实际 allow/deny 也只改本机防火墙，云控制台那层需人工放行（端口跳跃要放行整段 UDP，宿主侧只需首端口）。")
if catsafety_exec:
    notes.append("检测到 catSafety (%s): 实际 allow/deny 会优先尝试 catSafety (owner=hysteria2, --family both --tag pcc-hy2 --json)；失败再回退内置逻辑。" % catsafety_bin)
elif catsafety_bin:
    notes.append("检测到 catSafety 但不可执行 (%s): 实际 allow/deny 会回退内置逻辑。" % catsafety_bin)
else:
    notes.append("未检测到 catSafety: 实际 allow/deny 将沿用内置防火墙逻辑（非阻断）。")

# backend 选择（与 allow/deny 同口径）
plan_backends = [b for b in backends_active if b in ("ufw", "nftables", "iptables")]
if "ufw" in plan_backends and "iptables" in plan_backends:
    plan_backends = [b for b in plan_backends if b != "iptables"]
    notes.append("ufw 生效时实际 allow/deny 不会额外写 iptables：ufw 规则本身就落在 iptables 上，写两套会撤不干净。")
if not plan_backends and backend in ("ufw", "nftables", "iptables"):
    plan_backends = [backend]

if catsafety_exec:
    # allow/deny 实际会先走 catSafety（只要 bin 存在且可执行），成功则不走内置后端
    actions.append({
        "engine": "catsafety",
        "op": op,
        "proto": proto_arg,
        "command": "catSafety port %s hysteria2 %d --proto %s --family both --tag pcc-hy2 --json" % (op, port, proto_arg),
        "note": "优先路径；若 catSafety 调用失败，自动回退到下方内置后端计划。",
    })

if not plan_backends and not catsafety_exec:
    if backend == "none":
        risks.append("NO_FIREWALL: 未检测到生效的防火墙后端（ufw/nftables/iptables）；实际 allow/deny 会返回 exit 7（除非 catSafety 可用）。")
    elif firewalld_active:
        risks.append("FIREWALLD_ONLY: firewalld running 但内置 allow/deny 暂不直接写 firewalld；实际 allow/deny 会返回 exit 7/不可写（除非 catSafety 可用）。")
    else:
        risks.append("NO_WRITABLE_BACKEND: 未找到可写的内置后端；实际 allow/deny 可能失败。")

# 对每个后端推演动作（内置逻辑）
for b in plan_backends:
    for p in protos:
        if b == "ufw":
            ours, others = ufw_matches(p)
            if op == "allow":
                if ours:
                    actions.append({"engine": "ufw", "op": op, "proto": p, "action": "skip", "reason": "already_present", "evidence": ours[:2],
                                    "command": "ufw allow %d/%s comment '%s'" % (port, p, comment)})
                elif others:
                    actions.append({"engine": "ufw", "op": op, "proto": p, "action": "skip", "reason": "already_allowed_by_others", "evidence": others[:2],
                                    "command": "ufw allow %d/%s comment '%s'" % (port, p, comment)})
                    risks.append("端口 %d/%s 已被用户规则放行(ufw): 实际 allow 不会重复添加，也不会加 pcc-auto 标记；deny 不会删除该规则。" % (port, p))
                else:
                    actions.append({"engine": "ufw", "op": op, "proto": p, "action": "add",
                                    "command": "ufw allow %d/%s comment '%s'" % (port, p, comment),
                                    "verify": "ufw status | grep pcc-auto-%d" % port})
            else:
                ours, _others = ufw_matches(p)
                if ours:
                    actions.append({"engine": "ufw", "op": op, "proto": p, "action": "delete_marked",
                                    "reason": "remove_only_pcc_auto",
                                    "evidence": ours[:3],
                                    "command": "ufw --force delete <按 ufw status numbered 定位的 pcc-auto-%d 规则编号>" % port,
                                    "verify": "ufw status | grep pcc-auto-%d (应无)" % port})
                else:
                    actions.append({"engine": "ufw", "op": op, "proto": p, "action": "skip", "reason": "not_present",
                                    "command": "ufw --force delete <编号> (无匹配 pcc-auto 规则)"})
        elif b == "nftables":
            rows = [r for r in nft_live_from_probe() if int(r.get("port") or 0) == port and r.get("proto") in (p, "any")]
            ours = [r for r in rows if r.get("marker")]
            same = rows
            if op == "allow":
                if ours:
                    actions.append({"engine": "nftables", "op": op, "proto": p, "action": "skip", "reason": "already_present",
                                    "evidence": [r.get("raw") for r in ours[:2]],
                                    "command": "nft add rule inet pcc_auto input %s dport %d accept comment \"%s\"" % (p, port, comment)})
                elif same:
                    actions.append({"engine": "nftables", "op": op, "proto": p, "action": "skip", "reason": "already_present_in_pcc_auto",
                                    "evidence": [r.get("raw") for r in same[:2]],
                                    "command": "nft add rule inet pcc_auto input %s dport %d accept comment \"%s\"" % (p, port, comment)})
                else:
                    need_table = not bool(probe.get("pcc_auto_table_present"))
                    actions.append({"engine": "nftables", "op": op, "proto": p, "action": "add",
                                    "command": "nft add rule inet pcc_auto input %s dport %d accept comment \"%s\"" % (p, port, comment),
                                    "pre_steps": (["add table inet pcc_auto", "add chain inet pcc_auto input { type filter hook input priority 10 ; policy accept ; }"] if need_table else []),
                                    "verify": "nft -a list table inet pcc_auto | grep pcc-auto-%d" % port})
            else:
                targets = [r for r in rows if r.get("marker")]
                if targets:
                    actions.append({"engine": "nftables", "op": op, "proto": p, "action": "delete_marked",
                                    "reason": "remove_only_pcc_auto",
                                    "evidence": [r.get("raw") for r in targets[:3]],
                                    "command": "nft delete rule inet pcc_auto input handle <handle> (仅 pcc-auto-%d)" % port,
                                    "post_step": "若表空则 delete table inet pcc_auto",
                                    "verify": "nft list table inet pcc_auto (应无该规则)"})
                else:
                    actions.append({"engine": "nftables", "op": op, "proto": p, "action": "skip", "reason": "not_present",
                                    "command": "nft delete rule ... (无匹配 pcc-auto 规则)"})
        elif b == "iptables":
            ours, others = ipt_matches(p)
            if op == "allow":
                if ours:
                    actions.append({"engine": "iptables", "op": op, "proto": p, "action": "skip", "reason": "already_present",
                                    "evidence": ours[:2],
                                    "command": "iptables -I INPUT 1 -p %s --dport %d -m comment --comment %s -j ACCEPT" % (p, port, comment)})
                elif others:
                    actions.append({"engine": "iptables", "op": op, "proto": p, "action": "skip", "reason": "already_allowed_by_others",
                                    "evidence": others[:2],
                                    "command": "iptables -I INPUT 1 -p %s --dport %d -m comment --comment %s -j ACCEPT" % (p, port, comment)})
                    risks.append("端口 %d/%s 已被用户规则放行(iptables): 实际 allow 不会重复添加，也不会加 pcc-auto 标记；deny 不会删除该规则。" % (port, p))
                else:
                    actions.append({"engine": "iptables", "op": op, "proto": p, "action": "add",
                                    "command": "iptables -I INPUT 1 -p %s --dport %d -m comment --comment %s -j ACCEPT" % (p, port, comment),
                                    "verify": "iptables -S INPUT | grep pcc-auto-%d" % port})
            else:
                ours, _others = ipt_matches(p)
                if ours:
                    actions.append({"engine": "iptables", "op": op, "proto": p, "action": "delete_marked",
                                    "reason": "remove_only_pcc_auto",
                                    "evidence": ours[:3],
                                    "command": "iptables -D INPUT ... (仅带 comment pcc-auto-%d 的规则)" % port,
                                    "verify": "iptables -S INPUT | grep pcc-auto-%d (应无)" % port})
                else:
                    actions.append({"engine": "iptables", "op": op, "proto": p, "action": "skip", "reason": "not_present",
                                    "command": "iptables -D INPUT ... (无匹配 pcc-auto 规则)"})

# ---- risks / notes ----
if not is_root:
    risks.append("当前非 root: 实际 allow/deny 会被拒绝(exit 6)；plan 只是只读预览。")
if backend == "none" and not catsafety_exec:
    risks.append("当前无生效主机防火墙后端: 实际 allow/deny 会返回 NO_FIREWALL/exit 7。")
if "iptables" in plan_backends:
    notes.append("iptables 规则不持久化：重启后需要重新放行（或 iptables-persistent）。")
if "nftables" in plan_backends:
    notes.append("nftables 实际写入只动独立表 inet pcc_auto（不改别人的表/链）；该表不自动持久化。")
    shadow = probe.get("nft_shadow")
    if shadow and (shadow.get("policy_drop_present") or shadow.get("dport_drop_rule_count")):
        risks.append("nft shadow: 检测到别的表有 policy drop / dport drop 规则；inet pcc_auto 的 accept 可能被覆盖，allow 后复查可能 NOT_VERIFIED/实际不通。")
if firewalld_active and not catsafety_exec:
    risks.append("firewalld running 但内置逻辑不写 firewalld；若无 catSafety，实际 allow/deny 不可写。")
if op == "deny":
    notes.append("deny 只删带 pcc-auto-%d 标记的规则；用户手加规则不会被删除。" % port)
if op == "allow":
    notes.append("allow 幂等：已存在的 pcc-auto 规则会 skipped(already_present)；用户手加的同端口放行也会 skipped(already_allowed_by_others)。")
notes.append("实际 allow/deny 执行前会先落规则集快照到 ${PCC_FW_BACKUP_DIR:-/tmp/pcc-fw-backup}/<UTC>-<action><port>/。")
notes.append("实际 allow/deny 写后会复查（ufw status / nft list / iptables -S），复查不到会报 NOT_VERIFIED/exit 5。")

out = {
    "op": op,
    "port": port,
    "proto": proto_arg,
    "protos": protos,
    "name": name or None,
    "backend": backend,
    "backends_active": plan_backends,
    "catsafety": {"detected": bool(catsafety_bin), "executable": catsafety_exec, "bin": catsafety_bin or None},
    "firewalld": {"installed": firewalld_installed, "active": firewalld_active, "state": firewalld_state or None},
    "writable": writable,
    "reason": reason,
    "planned_actions": actions,
    "risks": risks,
    "notes": notes,
    "evidence": {
        "probe_backend": probe.get("backend") or "none",
        "probe_backends_active": probe.get("backends_active") or [],
        "pcc_auto_table_present": bool(probe.get("pcc_auto_table_present")),
        "auto_rules_count": int(probe.get("auto_rules_count") or 0),
        "nft_shadow": probe.get("nft_shadow"),
        "nft_blocked": bool(probe.get("nft_blocked")),
    },
    "scope": "只读: 计算 plan/预览, 不写 ufw/nft/iptables 规则, 不调用 allow/deny, 不创建备份",
}
print(json.dumps(out, ensure_ascii=False))
PY
)"
  _kctl_emit "$out" "ok"
}

# ------------------------------------------------------------------ firewall allow / deny (写)
# 用户原话: "你做的这个启动放行我很喜欢, 但是它没有自动去开放端口。有什么好的方法吗?"
# 所以这一节补的是**唯一会因为我们的命令行而改主机防火墙**的地方。安全约束写死：
#   * 先探测后端（复用 _kctl_fw_probe_json，唯一判定），不猜；
#   * ufw 生效 → `ufw allow <port>/<proto> comment 'pcc-auto-<port>'`（幂等：已有则 skipped）；
#   * nftables 生效 → 只建/改**独立表 inet pcc_auto**，绝不碰别人的表/链；
#   * iptables 生效 → `-I INPUT -p <proto> --dport <port> -m comment --comment pcc-auto-<port>`；
#   * multiple → 在**每个生效后端**上各做一次，逐后端报告 applied/skipped/failed；
#   * none → NO_FIREWALL（exit 7）：没主机防火墙，本来就不拦，不假装改了；
#   * 只放行**单个端口**：区间语法（39871-39880 / 39871:39880）→ exit 2 + "只传首端口即可"
#     （实测结论：跳跃区间在宿主侧只需首端口，内核 PREROUTING 就 REDIRECT；云安全组要整段）；
#   * allow 之后**必须复查**（ufw status / nft list / iptables -S），复查不到 = NOT_VERIFIED；
#   * deny 只删带 `pcc-auto-` 标记的规则 —— 用户手加的规则一条都不动
#     （用户机器上还有 `catSafety-auto` 等别的自动化写的注释，那些也不是我们的）。
# 退出码: 0 OK / 2 参数(含区间) / 5 部分成功或复查未通过 / 6 非 root / 7 没后端 / 1 全失败
# 改防火墙前**先落一份规则集快照**（只读导出，不改任何东西）：
#   ${PCC_FW_BACKUP_DIR:-/tmp/pcc-fw-backup}/<UTC>-<action><port>/
#     nft.ruleset / ufw.status / iptables.save / meta.json(含恢复提示)
# deny 也备份：撤销同样是一次改动，撤错了要能回到撤之前。
_kctl_fw_backup_ruleset() {  # $1=port $2=action → 打印备份目录（失败打印空）
  local port="$1" action="$2" base dir ts
  base="${PCC_FW_BACKUP_DIR:-/tmp/pcc-fw-backup}"
  ts="$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || echo 0)"
  dir="$base/$ts-${action}${port}"
  mkdir -p "$dir" 2>/dev/null || return 1
  { nft list ruleset 2>/dev/null || true; } > "$dir/nft.ruleset" 2>/dev/null || true
  { ufw status numbered 2>/dev/null || true; } > "$dir/ufw.status" 2>/dev/null || true
  { iptables-save 2>/dev/null || true; } > "$dir/iptables.save" 2>/dev/null || true
  printf '{\n  "action": "%s",\n  "port": %s,\n  "at": "%s",\n  "restore_hint": "ufw: ufw --force delete <编号> 或 ufw delete allow %s/udp; nft: nft -f %s/nft.ruleset 会**整份覆盖**规则集，只在你确认要回到快照时用; iptables: iptables-restore < %s/iptables.save"\n}\n' \
    "$action" "$port" "$ts" "$port" "$dir" "$dir" > "$dir/meta.json" 2>/dev/null || true
  printf '%s' "$dir"
  return 0
}

_kctl_cmd_server_firewall_op() {  # $1=allow|deny，其余为参数
  local action="$1"; shift || true
  local port="" proto="udp" comment=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)    [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--port 缺少取值" "null" 2; return 2; }; port="$2"; shift 2 ;;
      --proto)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--proto 缺少取值" "null" 2; return 2; }; proto="$2"; shift 2 ;;
      --comment) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--comment 缺少取值" "null" 2; return 2; }; comment="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1 (server firewall $action 只认 --port/--proto/--comment)" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$port" ]] || { _json_fail INVALID_ARGUMENT "缺少 --port P（只放行单个端口；端口跳跃只传首端口）" "null" 2; return 2; }
  if [[ "$port" =~ ^[0-9]+[:\-][0-9]+$ ]]; then
    _json_fail INVALID_ARGUMENT \
      "只接受单个端口，收到区间 '$port'：宿主侧只需放行跳跃区间的**首端口**（内核在 PREROUTING 就把其它端口 REDIRECT 到首端口），传首端口即可。云安全组要整段，但它在主机之外，PCC/kctl 改不到，只能去云控制台放行" \
      "null" 2
    return 2
  fi
  [[ "$port" =~ ^[0-9]+$ ]] || { _json_fail INVALID_ARGUMENT "端口非法: '$port'（1-65535 的整数）" "null" 2; return 2; }
  port=$((10#$port))
  (( port >= 1 && port <= 65535 )) || { _json_fail INVALID_ARGUMENT "端口越界: $port（1-65535）" "null" 2; return 2; }
  case "$proto" in
    udp|tcp|both) ;;
    *) _json_fail INVALID_ARGUMENT "--proto 只允许 udp|tcp|both（当前 '$proto'）" "null" 2; return 2 ;;
  esac
  if [[ -n "$comment" ]]; then
    if [[ "$comment" == *$'\n'* || "$comment" == *$'\r'* ]]; then
      _json_fail INVALID_ARGUMENT "--comment 里不能有换行" "null" 2; return 2
    fi
    case "$comment" in
      *[\"\'\#\;\{\}]*)
        _json_fail INVALID_ARGUMENT "--comment 里不能有引号 / # / ; / {} （会被 ufw/nft/iptables 当语法）: '$comment'" "null" 2
        return 2 ;;
    esac
    (( ${#comment} <= 120 )) || { _json_fail INVALID_ARGUMENT "--comment 太长（≤120 字符）" "null" 2; return 2; }
  fi

  # ★ 先判权限再探测：非 root 时 `ufw status` / `nft list` 读不全，会误报成"没有防火墙"，
  #   那就会把"要 root"说成"没后端"。所以 6 排在 7 前面。
  if [[ "$(id -u)" != "0" ]]; then
    _json_fail PERMISSION "改防火墙要 root（ufw / nft / iptables 都要）" \
      "$(printf '{"port":%d,"proto":"%s","action":"%s"}' "$port" "$proto" "$action")" 6
    return 6
  fi
  local etc probe backend
  etc="$(_kctl_etc_dir)"
  probe="$(_kctl_fw_probe_json "$etc")"
  # 改防火墙前先落一份规则集快照（见 _kctl_fw_backup_ruleset）；失败也继续，但会写进 notes
  local fw_backup=""
  fw_backup="$(_kctl_fw_backup_ruleset "$port" "$action" 2>/dev/null || true)"
  backend="$(printf '%s' "$probe" | python3 -c 'import json,sys
try:
    print((json.load(sys.stdin) or {}).get("backend") or "none")
except Exception:
    print("none")' 2>/dev/null || true)"
  [[ -n "$backend" ]] || backend="none"
  # catSafety 集成（PCC 治理要求）：有则优先用 catSafety（owner=hysteria2），
  # 无则沿用原逻辑 + 非阻断提示；不写死 SSH 端口，不扩大主工作流。
  # ★ 先检测 catSafety 再做 backend=none 判定：backend=none 但 catSafety 存在时
  #   交给 catSafety 决定（它有自己的后端检测/能力判断）；同时避免 set -u 下未定义变量。
  local catsafety_bin=""
  if command -v catSafety >/dev/null 2>&1; then
    catsafety_bin="$(command -v catSafety)"
  elif command -v catsafety >/dev/null 2>&1; then
    catsafety_bin="$(command -v catsafety)"
  fi
  if [[ "$backend" == "none" && -z "$catsafety_bin" ]]; then
    _json_fail NO_FIREWALL \
      "没检测到生效的防火墙后端（ufw / nftables / iptables 都没有在跑）：本机可能本来就不拦端口，或者拦截发生在云安全组 / NAT 网关那一层 —— 那一层 PCC 改不到，只能去云控制台放行" \
      "$(printf '{"backend":"none","port":%d,"proto":"%s","action":"%s"}' "$port" "$proto" "$action")" 7
    return 7
  fi
  local out
  out="$(python3 - "$probe" "$action" "$port" "$proto" "$comment" "$fw_backup" "$catsafety_bin" <<'PY'
import json, re, shlex, subprocess, sys

probe = json.loads(sys.argv[1] or "{}")
action = sys.argv[2]
port = int(sys.argv[3])
proto_arg = sys.argv[4]
user_comment = sys.argv[5] if len(sys.argv) > 5 else ""
backup_dir = sys.argv[6] if len(sys.argv) > 6 else ""
catsafety_bin = sys.argv[7] if len(sys.argv) > 7 else ""
marker = "pcc-auto-%d" % port
# 标记永远在最前面：deny 靠它认领规则；用户给的 --comment 只作为人类可读的尾巴
comment = marker + ((" " + user_comment) if user_comment else "")
protos = ["udp", "tcp"] if proto_arg == "both" else [proto_arg]
backend = (probe.get("backend") or "none")
backends = [b for b in (probe.get("backends_active") or []) if b in ("ufw", "nftables", "iptables")]
# ★ ufw 生效时不再往 iptables 里插：ufw 的规则本来就落在 iptables 上，
#   两套都写 = 撤的时候容易只撤一半，而且 ufw reload 会把直接插入的理解成"外来的"
if "ufw" in backends and "iptables" in backends:
    backends = [b for b in backends if b != "iptables"]
if not backends:
    backends = [backend] if backend in ("ufw", "nftables", "iptables") else []

catsafety = {"detected": bool(catsafety_bin), "bin": catsafety_bin, "used": False,
             "owner": "hysteria2", "note": ""}


def run(cmd, timeout=25):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout or ""), (r.stderr or "")
    except Exception as e:                     # noqa: BLE001 - 命令缺失/超时都算这一后端的失败
        return 1, "", "%s: %s" % (type(e).__name__, e)


def try_catsafety(action_name, proto_value):
    """优先使用 catSafety（owner=hysteria2）。返回 (result_dict|None, note)。"""
    if not catsafety_bin:
        return None, "catSafety 未检测到：沿用内置防火墙逻辑（非阻断）；建议安装 catSafety 统一管理端口。"
    import os, shutil
    exe = catsafety_bin
    if not os.path.isabs(exe):
        resolved = shutil.which(exe)
        if resolved:
            exe = resolved
    if not (os.path.exists(exe) and os.access(exe, os.X_OK)):
        return None, "catSafety 不可执行(%s)：沿用内置防火墙逻辑（非阻断）。" % exe
    cmd = [exe, "port", action_name, "hysteria2", str(port),
           "--proto", proto_value, "--family", "both", "--tag", "pcc-hy2", "--json"]
    rc, out, err = run(cmd, timeout=30)
    raw = (out or "").strip()
    parsed = None
    if raw:
        # 取最后一行可解析 JSON（兼容可能的前置输出）
        for line in reversed(raw.splitlines()):
            line = line.strip()
            if not line:
                continue
            try:
                parsed = json.loads(line)
                break
            except Exception:
                continue
    if rc == 0 and isinstance(parsed, dict):
        return {"ok": True, "rc": rc, "cmd": cmd, "result": parsed, "stderr": (err or "").strip()}, ""
    # 失败：不阻断，回退原逻辑
    detail = ""
    if isinstance(parsed, dict):
        detail = str(parsed.get("message") or parsed.get("error") or parsed.get("code") or "")
    if not detail:
        detail = ((err or "").strip() or (out or "").strip() or "exit %d" % rc)
    detail = detail[:300]
    return None, ("catSafety 检测到但本次调用失败(%s)：沿用内置防火墙逻辑（非阻断）。原因：%s"
                  % (exe, detail))


def nft_write(script):
    try:
        r = subprocess.run(["nft", "-f", "-"], input=script, capture_output=True,
                           text=True, timeout=25)
        return r.returncode, (r.stdout or ""), (r.stderr or "")
    except Exception as e:                     # noqa: BLE001
        return 1, "", "%s: %s" % (type(e).__name__, e)


# ------------------------------------------------------------------ ufw
# 行格式: `443/tcp                    ALLOW IN    Anywhere                   # catSafety-web`
#         `443/tcp (v6)               ALLOW IN    Anywhere (v6)              # catSafety-web`
#         `[ 1] 80/tcp                ALLOW IN    Anywhere                   # catSafety-web`
UFW_ROW = re.compile(r"^\s*(?:\[\s*(\d+)\]\s+)?(\S+?)(?:\s+\(v6\))?\s+(ALLOW|DENY|REJECT|LIMIT)\b(.*)$")


def ufw_status():
    return run(["ufw", "status"])[1]


def ufw_numbered():
    return run(["ufw", "status", "numbered"])[1]


def ufw_matches(proto):
    """→ (ours: 带 pcc-auto 标记的规则行, others: 用户自己放行的规则行)"""
    ours, others = [], []
    for line in ufw_status().splitlines():
        m = UFW_ROW.match(line)
        if not m:
            continue
        spec, act = m.group(2), m.group(3)
        if act != "ALLOW":
            continue
        p, pr = (spec.split("/", 1) + [""])[:2] if "/" in spec else (spec, "")
        if not re.match(r"^\d+$", p) or int(p) != port:
            continue
        if pr and pr not in (proto, "any"):
            continue
        (ours if marker in line else others).append(line.strip())
    return ours, others


# ------------------------------------------------------------------ nftables（独立表 inet pcc_auto）
NFT_TABLE = "inet pcc_auto"
NFT_CHAIN = "input"


def nft_show(handles=True):
    cmd = ["nft"] + (["-a"] if handles else []) + ["list", "table", "inet", "pcc_auto"]
    return run(cmd)


def nft_live():
    """独立表里现有的规则（只解析我们那张表，绝不 list ruleset 再按文本删别人的东西）"""
    rc, out, err = nft_show(True)
    if rc != 0:
        return []
    rows = []
    for line in out.splitlines():
        if "dport" not in line:
            continue
        m = re.search(r"dport\s+(\d+)(?:\s*-\s*(\d+))?", line)
        if not m:
            continue
        h = re.search(r"#\s*handle\s+(\d+)", line)
        rows.append({"raw": line.strip(), "port": int(m.group(1)),
                     "end": int(m.group(2) or m.group(1)),
                     "proto": ("tcp" if re.search(r"\btcp\b", line) else
                               ("udp" if re.search(r"\budp\b", line) else "any")),
                     "marker": marker in line,
                     "handle": int(h.group(1)) if h else 0})
    return rows


def nft_shadow():
    """nft 的 accept **不是终态**：别的表里若有 policy drop / drop 规则，独立表里的 accept 救不了。
    这里只做取证（读 ruleset），不做任何修改；读不到就返回 None（不冒充结论）。"""
    rc, out, err = run(["nft", "list", "ruleset"], timeout=25)
    if rc != 0:
        return None
    hard = [ln.strip() for ln in out.splitlines()
            if re.search(r"dport\s+%d\b" % port, ln) and re.search(r"\b(drop|reject)\b", ln)]
    return {"policy_drop_present": bool(re.search(r"policy\s+drop", out)),
            "dport_drop_rules": hard[:5]}


# ------------------------------------------------------------------ iptables
def ipt_list():
    return run(["iptables", "-S", "INPUT"])[1]


def ipt_matches(proto):
    ours, others = [], []
    for line in ipt_list().splitlines():
        if not line.startswith("-A INPUT"):
            continue
        m = re.search(r"--dport\s+(\d+)", line)
        if not m or int(m.group(1)) != port:
            continue
        lp = "tcp" if "-p tcp" in line else ("udp" if "-p udp" in line else "any")
        if lp not in (proto, "any"):
            continue
        (ours if marker in line else others).append(line.strip())
    return ours, others


# ------------------------------------------------------------------ allow
def allow(backend_name, proto):
    if backend_name == "ufw":
        ours, others = ufw_matches(proto)
        if ours:
            return {"backend": "ufw", "proto": proto, "rule": ours[0],
                    "changed": False, "skipped": "already_present"}
        if others:
            return {"backend": "ufw", "proto": proto, "rule": others[0],
                    "changed": False, "skipped": "already_allowed_by_others"}
        spec = "%d/%s" % (port, proto)
        rc, out, err = run(["ufw", "allow", spec, "comment", comment])
        if rc != 0:
            raise RuntimeError((err or out).strip() or "ufw allow 返回 %d" % rc)
        return {"backend": "ufw", "proto": proto,
                "rule": "ufw allow %s comment '%s'" % (spec, comment), "changed": True}

    if backend_name == "nftables":
        rc, out, _ = nft_show(False)
        table_present = rc == 0
        script = ""
        if not table_present:
            script += "add table inet pcc_auto\n"
        if not table_present or "chain input" not in out:
            script += ("add chain inet pcc_auto input { type filter hook input priority 10 ; "
                       "policy accept ; }\n")
        if script:
            rc, out, err = nft_write(script)
            if rc != 0:
                raise RuntimeError((err or out).strip() or "nft 建表/建链返回 %d" % rc)
        same = [r for r in nft_live() if r["port"] == port and r["proto"] in (proto, "any")]
        ours = [r for r in same if r["marker"]]
        if ours:
            return {"backend": "nftables", "proto": proto, "rule": ours[0]["raw"],
                    "changed": False, "skipped": "already_present"}
        if same:
            return {"backend": "nftables", "proto": proto, "rule": same[0]["raw"],
                    "changed": False, "skipped": "already_present_in_pcc_auto"}
        rc, out, err = nft_write('add rule inet pcc_auto input %s dport %d accept comment "%s"\n'
                                 % (proto, port, comment))
        if rc != 0:
            raise RuntimeError((err or out).strip() or "nft add rule 返回 %d" % rc)
        return {"backend": "nftables", "proto": proto,
                "rule": 'nft add rule inet pcc_auto input %s dport %d accept comment "%s"'
                        % (proto, port, comment), "changed": True}

    if backend_name == "iptables":
        ours, others = ipt_matches(proto)
        if ours:
            return {"backend": "iptables", "proto": proto, "rule": ours[0],
                    "changed": False, "skipped": "already_present"}
        if others:
            return {"backend": "iptables", "proto": proto, "rule": others[0],
                    "changed": False, "skipped": "already_allowed_by_others"}
        cmd = ["iptables", "-I", "INPUT", "1", "-p", proto, "--dport", str(port),
               "-m", "comment", "--comment", comment, "-j", "ACCEPT"]
        rc, out, err = run(cmd)
        if rc != 0:
            raise RuntimeError((err or out).strip() or "iptables -I 返回 %d" % rc)
        return {"backend": "iptables", "proto": proto, "rule": " ".join(cmd), "changed": True}

    raise RuntimeError("未知后端: %s" % backend_name)


# ------------------------------------------------------------------ deny（只删带标记的）
def deny(backend_name, proto):
    if backend_name == "ufw":
        ours, _ = ufw_matches(proto)
        if not ours:
            return {"backend": "ufw", "proto": proto, "rule": "", "changed": False,
                    "skipped": "not_present"}
        # 按编号删（从大到小，删一条后面编号会挪）：只删带 pcc-auto 标记的那几行
        victims = []
        for line in ufw_numbered().splitlines():
            m = re.match(r"^\s*\[\s*(\d+)\]\s+(\S+?)(?:\s+\(v6\))?\s+(ALLOW|DENY|REJECT|LIMIT)\b", line)
            if not m or m.group(3) != "ALLOW" or marker not in line:
                continue
            spec = m.group(2)
            p, pr = (spec.split("/", 1) + [""])[:2] if "/" in spec else (spec, "")
            if not re.match(r"^\d+$", p) or int(p) != port:
                continue
            if pr and pr not in (proto, "any"):
                continue
            victims.append((int(m.group(1)), line.strip()))
        if not victims:
            return {"backend": "ufw", "proto": proto, "rule": ours[0], "changed": False,
                    "skipped": "not_present"}
        for idx, _raw in sorted(victims, reverse=True):
            rc, out, err = run(["ufw", "--force", "delete", str(idx)])
            if rc != 0:
                raise RuntimeError((err or out).strip() or "ufw delete %d 返回 %d" % (idx, rc))
        return {"backend": "ufw", "proto": proto,
                "rule": "ufw --force delete %s (规则: %s)"
                        % (",".join(str(i) for i, _ in sorted(victims, reverse=True)), ours[0]),
                "changed": True}

    if backend_name == "nftables":
        targets = [r for r in nft_live()
                   if r["port"] == port and r["proto"] in (proto, "any") and r["marker"]]
        if not targets:
            return {"backend": "nftables", "proto": proto, "rule": "", "changed": False,
                    "skipped": "not_present"}
        handles = []
        for r in targets:
            if not r["handle"]:
                continue
            rc, out, err = nft_write("delete rule inet pcc_auto input handle %d\n" % r["handle"])
            if rc != 0:
                raise RuntimeError((err or out).strip() or "nft delete rule 返回 %d" % rc)
            handles.append(r["handle"])
        # 我们自己的表空了就整表删掉（这张表是 kctl 建的，不留给谁）
        if not nft_live():
            nft_write("delete table inet pcc_auto\n")
        return {"backend": "nftables", "proto": proto,
                "rule": "nft delete rule inet pcc_auto input handle %s"
                        % ",".join(str(h) for h in handles),
                "changed": True}

    if backend_name == "iptables":
        ours, _ = ipt_matches(proto)
        if not ours:
            return {"backend": "iptables", "proto": proto, "rule": "", "changed": False,
                    "skipped": "not_present"}
        removed = []
        for raw in ours:
            toks = shlex.split(raw)             # -S 会给带空格的 comment 加引号，别用 split()
            if toks[:2] != ["-A", "INPUT"]:
                continue
            rc, out, err = run(["iptables", "-D", "INPUT"] + toks[2:])
            if rc != 0:
                raise RuntimeError((err or out).strip() or "iptables -D 返回 %d" % rc)
            removed.append(raw)
        return {"backend": "iptables", "proto": proto,
                "rule": "iptables -D INPUT ... (规则: %s)" % (removed[0] if removed else ""),
                "changed": bool(removed)}

    raise RuntimeError("未知后端: %s" % backend_name)


# ------------------------------------------------------------------ 复查（命令返回码不算数）
def verify(backend_name, proto):
    """→ {"present": 该端口此刻是否被 ACCEPT 规则放行(任何人的规则都算),
          "owned": 其中是否有 pcc-auto 标记的规则}"""
    if backend_name == "ufw":
        ours, others = ufw_matches(proto)
        return {"present": bool(ours or others), "owned": bool(ours)}
    if backend_name == "iptables":
        ours, others = ipt_matches(proto)
        return {"present": bool(ours or others), "owned": bool(ours)}
    if backend_name == "nftables":
        rows = [r for r in nft_live() if r["port"] == port and r["proto"] in (proto, "any")]
        ours = [r for r in rows if r["marker"]]
        return {"present": bool(rows), "owned": bool(ours)}
    return {"present": False, "owned": False}


# ------------------------------------------------------------------ 执行
applied, skipped, failed = [], [], []
cs_result, cs_note = (None, "")
if catsafety_bin:
    cs_result, cs_note = try_catsafety(action, proto_arg)
    catsafety["note"] = cs_note
    if isinstance(cs_result, dict):
        catsafety["used"] = True
        catsafety["result"] = cs_result.get("result")
        catsafety["stderr"] = cs_result.get("stderr") or ""
        # 将 catSafety 结果映射到既有 applied/skipped 形状（保持外层契约稳定）
        r = cs_result.get("result") or {}
        changed = bool(r.get("changed", True))
        replayed = bool(r.get("replayed"))
        item = {
            "backend": "catsafety",
            "proto": proto_arg,
            "rule": "catSafety port %s hysteria2 %d --proto %s --family both --tag pcc-hy2 --json" % (
                action, port, proto_arg),
            "changed": changed and not replayed,
            "catsafety": {
                "owner": "hysteria2",
                "replayed": replayed,
                "code": r.get("code"),
                "message": r.get("message"),
            },
        }
        if replayed or not changed:
            item["skipped"] = "already_present" if action == "allow" else "not_present"
            skipped.append(item)
        else:
            applied.append(item)
    else:
        # catSafety 存在但调用失败：不阻断，回退原逻辑
        catsafety["fallback_reason"] = cs_note
else:
    catsafety["note"] = "catSafety 未检测到：沿用内置防火墙逻辑（非阻断）；建议安装 catSafety 统一管理端口。"

if not catsafety.get("used"):
    if not catsafety_bin:
        # 无 catSafety：原逻辑
        pass
    # 原逻辑（无 catSafety 或 catSafety 失败回退）
    for b in backends:
        for p in protos:
            try:
                item = allow(b, p) if action == "allow" else deny(b, p)
            except Exception as e:                 # noqa: BLE001 - 单后端失败不影响别的后端
                failed.append({"backend": b, "proto": p, "error": str(e)})
                continue
            if item.get("skipped"):
                skipped.append(item)
            else:
                applied.append(item)

ver = {"by_backend": {}}
for b in backends:
    ver["by_backend"][b] = {p: verify(b, p) for p in protos}

owned = any(v["owned"] for b in ver["by_backend"].values() for v in b.values())
present = any(v["present"] for b in ver["by_backend"].values() for v in b.values())
shadow = None
nft_blocked = False
if "nftables" in backends:
    shadow = nft_shadow()
    nft_blocked = bool(shadow and (shadow["policy_drop_present"] or shadow["dport_drop_rules"]))
    ver["nft_note"] = ("nft 的 accept 不是终态：独立表 inet pcc_auto 里的 accept 不能覆盖别的表里的 "
                       "policy drop / drop 规则（nftables 语义如此），所以这一条只算『显式记录』")
    ver["nft_shadow"] = shadow
    ver["nft_blocked"] = nft_blocked

# 每个后端现在是否**真的**放行着这个端口（nft 独立表被别的表 drop 盖住时不算）
effective = {}
for b, pv in ver["by_backend"].items():
    hit = any(v["present"] for v in pv.values())
    effective[b] = hit and not (b == "nftables" and nft_blocked)

# allow: port_open = 有生效的放行规则（你手加的也算 —— 目标达成）；deny: port_open = 我们的规则还在
ver["port_open"] = bool(any(effective.values())) if action == "allow" else bool(owned)
ver["owned"] = bool(owned)
ver["effective_backends"] = [b for b, hit in effective.items() if hit]
ver["still_allowed_by_others"] = bool(present and not owned)

if catsafety.get("used"):
    ver["source"] = "catsafety"
    ver["catsafety_owner"] = "hysteria2"
    # catSafety 已执行并返回成功；后端探测作为补充证据，不把 catSafety 成功误判为失败
    if not backends:
        ver["port_open"] = (action == "allow")
        ver["note"] = "未探测到本机 ufw/nft/iptables 后端，结果以 catSafety 回执为准"
    else:
        if action == "allow" and not ver["port_open"]:
            ver["port_open"] = True
            ver["note"] = "后端探测未直接命中规则，但 catSafety 已成功执行（以 catSafety 为准）"
        if action == "deny" and ver["port_open"] and not ver["owned"]:
            # 仍有他人规则放行不算本次 deny 失败；port_open 表示 owned 语义已在上面处理
            pass

notes = []
notes.append("云安全组 / NAT 网关在主机之外：这次只改了**本机**防火墙，云控制台那层必须你自己放行"
             "（端口跳跃要放行整段 UDP，宿主侧只需首端口）")
if catsafety.get("used"):
    notes.append("本次通过 catSafety 执行端口操作（owner=hysteria2）；catSafety 负责 SSH 保护/回滚/账本。")
elif catsafety_bin:
    notes.append(catsafety.get("fallback_reason") or catsafety.get("note") or
                 "catSafety 已检测到但未使用成功：已回退内置防火墙逻辑（非阻断）。")
else:
    notes.append(catsafety.get("note") or "catSafety 未检测到：沿用内置防火墙逻辑（非阻断）。")
if catsafety.get("used"):
    notes.append("端口账本/规则由 catSafety(owner=hysteria2) 管理；回滚/撤销可用同一条 kctl firewall deny 命令（会再次优先走 catSafety）。")
else:
    notes.append("标记 pcc-auto-%d 是回收凭据：`server firewall deny --port %d` 只删带这个标记的规则，"
                 "不会动你手加的规则" % (port, port))
if "ufw" in backends and "iptables" in backends:
    notes.append("ufw 生效时没有额外写 iptables：ufw 的规则本身就落在 iptables 上，写两套会撤不干净")
if "iptables" in backends:
    notes.append("iptables 规则**不持久化**：重启后需要重新放行（或用 iptables-persistent 自己存一份）")
if "nftables" in backends:
    notes.append("nftables 规则写在独立表 inet pcc_auto（不改别人的表/链），但该表不会自动持久化；"
                 "另外它覆盖不了别的表里的 drop")
if shadow and (shadow["policy_drop_present"] or shadow["dport_drop_rules"]):
    notes.append("检测到别的表里有 policy drop / drop 规则：独立表里的 accept 打不开端口，"
                 "真正生效的是 ufw/iptables 那一侧；要纯 nft 生效只能在你自己那张 filter 表里放行")
if backup_dir:
    notes.append("改之前的规则集快照：%s（nft.ruleset / ufw.status / iptables.save，恢复提示在 meta.json）"
                 % backup_dir)
else:
    notes.append("规则集快照没写成（/tmp 不可写?）：这次改动没有留底，撤销请按 rollback_hint 手工做")
if action == "allow" and any(s.get("skipped") == "already_allowed_by_others" for s in skipped):
    notes.append("这个端口本来就被你手加的规则放行了：没有重复添加，也没有加 pcc-auto 标记 —— "
                 "deny 不会删除它")

ok = not failed and (ver["port_open"] if action == "allow" else not ver["port_open"])
if not failed and not ok:
    code, rc = "NOT_VERIFIED", 5
    if action == "allow" and nft_blocked and ver["by_backend"].get("nftables"):
        msg = ("规则写进了独立表 inet pcc_auto，但别的表里有 policy drop / drop 规则 —— "
               "nftables 的 accept 不是终态，独立表的 accept 打不开端口；"
               "只能在你自己那张 filter 表里放行，或改用 ufw/iptables")
    else:
        msg = ("规则写进去了但复查没看到：%s" % ("该端口仍没有 ACCEPT 规则" if action == "allow"
                                              else "pcc-auto 规则仍然存在"))
elif failed and applied:
    code, rc = "PARTIAL_APPLY", 5
    msg = ("部分后端成功：%s 成功；%s 失败（见 failed）"
           % ("/".join(sorted({a["backend"] for a in applied})) or "无",
              "/".join(sorted({f["backend"] for f in failed}))))
elif failed and not applied:
    code, rc = "APPLY_FAILED", 1
    msg = "失败：%s（内核原文见 failed）" % "/".join(sorted({f["backend"] for f in failed}))
else:
    code, rc = "OK", 0
    if action == "allow":
        parts = ["%s %s" % (b, "已放行并复查到规则" if any(v["owned"] for v in pv.values())
                            else ("本来就已放行（你手加的规则）" if b not in ver["effective_backends"]
                                  else "本来就已放行")) for b, pv in ver["by_backend"].items()]
        msg = "端口 %d/%s：%s" % (port, proto_arg, "；".join(parts))
        if nft_blocked and "nftables" in ver["by_backend"]:
            msg += "（注意：nft 独立表那条只算记录，别的表里有 drop，真正生效的是 %s）" % (
                "/".join(ver["effective_backends"]) or "无")
        if any(s.get("skipped") == "already_present" for s in skipped):
            msg += "（幂等：重复放行没有新增规则）"
    else:
        msg = "端口 %d/%s：pcc-auto 规则已撤销并复查不到（用户手加的规则未动）" % (port, proto_arg)

data = {
    "action": action,
    "port": port,
    "proto": proto_arg,
    "protos": protos,
    "comment": comment,
    "marker": marker,
    "backend": backend,
    "backends_active": backends,
    "applied": applied,
    "skipped": skipped,
    "failed": failed,
    "verified": ver,
    "changed": bool([a for a in applied if a.get("changed")]),
    "backup": backup_dir,
    "rollback_hint": ("kctl.sh server firewall deny --port %d --proto %s"
                      % (port, proto_arg) if action == "allow"
                      else "kctl.sh server firewall allow --port %d --proto %s" % (port, proto_arg)),
    "notes": notes,
    "catsafety": catsafety,
    "scope": ("本次优先使用 catSafety(owner=hysteria2) 管理端口；若 catSafety 不可用/失败则回退内置防火墙逻辑（ufw 注释 pcc-auto-<port> / nft 独立表 inet pcc_auto / iptables 带 comment ACCEPT）。"
              "不改 /etc/hysteria，不写死 SSH 端口；云安全组/NAT 需人工处理。"),
    "cloud_security_group": True,
}
# 4 行协议（与 server ports free 同一套收口）: rc / code / message / data(纯 JSON)
print(rc)
print(code)
print(msg)
print(json.dumps(data, ensure_ascii=False))
PY
)"

  local prc code msg data
  prc=$(printf '%s\n' "$out" | sed -n '1p')
  code=$(printf '%s\n' "$out" | sed -n '2p')
  msg=$(printf '%s\n' "$out" | sed -n '3p')
  data=$(printf '%s\n' "$out" | sed -n '4p')
  if ! [[ "$prc" =~ ^[0-9]+$ ]]; then
    _json_fail INTERNAL "防火墙 ${action} 没有产出可用结果（python3 未安装?）: ${out:-无输出}" "null" 1
    return 1
  fi
  if [[ "$prc" == "0" ]]; then
    _kctl_emit "$data" "${msg:-ok}"
    return 0
  fi
  _json_fail "${code:-INTERNAL}" "${msg:-防火墙操作失败}" "${data:-null}" "$prc"
  return "$prc"
}

# ------------------------------------------------------------------ server doctor (只读聚合)
# 用户原话："PCC 面板界面很简单、清晰度足够高，操作自由度也很高，但要有很高的防呆，而且要足够简洁。"
# 所以这里做的是**一次调用读全 14 项**，让 PCC 的「体检」按钮只发一次请求：
#   * 每项都真读（systemctl / ss / 证书文件 / 防火墙探测 / relay 文档 / df），
#     读不到就是 unknown + 一句"为什么读不到"，**绝不填默认值假装正常**；
#   * 每项带 fix{kind: action|command|none}：action 是 PCC 可以派发的**既有写命令**
#     （PCC 二次确认 + 影响预览后才执行，kctl 自己绝不自动修）；command 是可复制命令；
#     unknown 一律 kind=none + look_at（"先去这里看"），不给修复按钮；
#   * 全部子进程带 timeout、不做任何网络请求、不改任何文件、非 root 可跑。
# 每项的判定依据（读什么 / 什么情况算 warn|error）写在 docs/FEATURES.zh.md §3.28。
_kctl_cmd_server_doctor() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1 (server doctor 只认 --name N)" "null" 2; return 2 ;;
    esac
  done
  if [[ -n "$name" && ! "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]]; then
    _json_fail INVALID_ARGUMENT "节点名非法: '$name'（小写字母/数字/下划线/短横，1-24 位）" "null" 2
    return 2
  fi
  local etc nodes_doc fw relay_doc install self_path rev
  etc="$(_kctl_etc_dir)"
  install="$(_kctl_install_dir)"
  self_path="${BASH_SOURCE[0]}"
  rev="${_KCTL_REV:-11}"
  # 复用既有只读实现，不抄第二份：server nodes（节点/cert/ech/hop/ipv6/firewall 事实）、
  # server firewall（后端与放行判定）、relay list（映射/单元/待下发）。
  nodes_doc="$(_kctl_cmd_server_nodes)"
  fw="$(_kctl_fw_probe_json "$etc")"
  relay_doc="$(_kctl_relay_doc)"
  _kctl_emit "$(python3 - "$etc" "$install" "$self_path" "$rev" "$nodes_doc" "$fw" "$relay_doc" "$name" <<'PY'
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

etc, install, self_path, rev_s, nodes_raw, fw_raw, relay_raw, want = sys.argv[1:9]
try:
    REV = int(rev_s)
except Exception:
    REV = 0

LEVELS = ("ok", "warn", "error", "unknown")
RANK = {"ok": 0, "unknown": 1, "warn": 2, "error": 3}


def run(cmd, timeout=5):
    """子进程一律带超时；不做网络请求（只有 ss/systemctl/openssl/df 这类本机命令）。"""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return (r.stdout or ""), (r.stderr or ""), r.returncode
    except FileNotFoundError:
        return "", "not-found", 127
    except subprocess.TimeoutExpired:
        return "", "timeout", 124
    except Exception as e:                                   # noqa: BLE001 - 读不到就如实说
        return "", str(e), 1


def read(p):
    try:
        with open(p, encoding="utf-8", errors="replace") as f:
            return f.read()
    except Exception:
        return ""


def js(raw, default):
    try:
        d = json.loads(raw)
        return d if isinstance(d, dict) else default
    except Exception:
        return default


def sha(p):
    try:
        h = hashlib.sha256()
        with open(p, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 16), b""):
                h.update(chunk)
        return h.hexdigest()
    except Exception:
        return ""


# ---- 上游只读文档（节点 / 防火墙 / 中继）：解析失败 = 这一批检查项统一 unknown ----
nodes_doc = js(nodes_raw, {})
nodes = []
nodes_err = ""
if nodes_doc.get("ok") is False:
    nodes_err = str(nodes_doc.get("message") or nodes_doc.get("code") or "kctl server nodes 失败")
elif isinstance((nodes_doc.get("data") or {}).get("nodes"), list):
    nodes = [n for n in nodes_doc["data"]["nodes"] if isinstance(n, dict)]
else:
    nodes_err = "kctl server nodes 没给出 nodes 列表"
fw = js(fw_raw, {})
relay = js(relay_raw, {})
relay_doc = relay if isinstance(relay, dict) else {}

# ---- 本次体检针对哪个节点 ----
names = [str(n.get("name") or "") for n in nodes if n.get("name")]
if want:
    target = next((n for n in nodes if str(n.get("name")) == want), None)
    scope_mode = "name"
else:
    # 不指定时优先 default（default 是"这台机器的主节点"），否则跑着的，再否则第一个。
    target = (next((n for n in nodes if str(n.get("name")) == "default"), None)
              or next((n for n in nodes if n.get("active")), None)
              or (nodes[0] if nodes else None))
    scope_mode = "auto"
target_name = str(target.get("name")) if target else None
others = [x for x in names if x != target_name]
if not nodes:
    scope_note = "本机没有节点配置（%s/*.yaml 为空）：只有磁盘与 kctl 版本两项能查" % etc
elif want and target is None:
    _ph = (nodes_doc.get("data") or {}).get("placeholder_default")
    if want == "default" and isinstance(_ph, dict) and _ph.get("present"):
        scope_note = ("default 是官方样本占位配置, 不是真节点（不计入体检）: "
                      "节点相关的检查项全部标为 unknown（不拿别的节点顶替）")
    else:
        scope_note = "节点 %r 不存在：节点相关的检查项全部标为 unknown（不拿别的节点顶替）" % want
elif scope_mode == "auto" and len(names) > 1:
    scope_note = ("本机有 %d 个节点，本次针对 %s（用 --name 指定其它节点）；其它节点：%s"
                  % (len(names), target_name, "、".join(others)))
else:
    scope_note = "本次针对节点 %s" % target_name


def check(cid, level, title, detail, evidence=None, fix=None, why="", docs=""):
    level = level if level in LEVELS else "unknown"
    if level == "unknown":
        # 防呆硬约束：unknown 一律不给修复按钮（哪怕上游给了 action）
        fix = fix or {}
        if fix.get("kind") in ("action", "command"):
            fix = {"kind": "none", "hint": fix.get("hint") or "状态读不到，先别动",
                   "look_at": fix.get("look_at") or "按 detail 里的原因先把状态读出来"}
    return {
        "id": cid, "level": level, "title": title, "detail": detail,
        "evidence": evidence if isinstance(evidence, dict) else {},
        "fix": fix or {"kind": "none"},
        "why": why, "docs": docs,
    }


def act(action, params, command, label, impact):
    return {"kind": "action", "action": action, "params": params or {},
            "command": command, "label": label, "impact": impact}


def cmd(command, label, impact):
    return {"kind": "command", "command": command, "label": label, "impact": impact}


def look(hint, look_at):
    return {"kind": "none", "hint": hint, "look_at": look_at}


# ---- ssh helpers ----
def ss_ports(flag):
    """`ss -lnu` / `ss -lnt` → (set(ports), reason)。ss 不可用时 ports=None + reason。"""
    out, err, rc = run(["ss", flag], timeout=6)
    if rc != 0:
        return None, "ss %s 跑不起来（rc=%s）: %s" % (flag, rc, (err or "").strip()[:120])
    ports = set()
    for line in out.splitlines()[1:]:
        parts = line.split()
        if len(parts) < 4:
            continue
        local = parts[3] if len(parts) >= 5 else parts[-1]
        m = re.search(r":(\d+)$", local)
        if m:
            ports.add(int(m.group(1)))
    if not out.strip():
        return None, "ss %s 没有输出（可能没有权限或内核不支持）" % flag
    return ports, ""


def hyst_version():
    for cand in ("/usr/local/bin/hysteria", "/usr/bin/hysteria",
                 os.path.join(install, "hysteria")):
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            out, _err, rc = run([cand, "version"], timeout=5)
            if rc == 0:
                m = re.search(r"(\d+\.\d+\.\d+)", out)
                if m:
                    return m.group(1)
    return ""


def panel_version():
    for p in (os.path.join(install, "VERSION"), os.path.join(os.path.dirname(self_path), "VERSION"),
              "/root/catmi/hy2/VERSION", "/opt/hysteria/VERSION", "/etc/hysteria/VERSION"):
        if os.path.isfile(p):
            v = read(p).strip().splitlines()
            if v and v[0].strip():
                return v[0].strip(), p
    return "", ""


PANEL_VER, PANEL_FILE = panel_version()

HYST_VER = hyst_version()

checks = []


# ================================================================ 1) service.running
def ck_service():
    if target is None:
        return check("service.running", "unknown", "服务在运行", scope_note, {"nodes": names},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.17 多节点"))
    unit = str(target.get("unit") or "")
    state = str(target.get("state") or "unknown")
    enabled = str(target.get("enabled") or "unknown")
    active = bool(target.get("active"))
    kind = "default" if target_name == "default" else "instance"
    pid, since = "", ""
    out, _e, rc = run(["systemctl", "show", "-p", "MainPID", "--value", unit], timeout=4)
    if rc == 0:
        pid = out.strip()
    out, _e, rc = run(["systemctl", "show", "-p", "ActiveEnterTimestamp", "--value", unit], timeout=4)
    if rc == 0:
        since = out.strip()
    ev = {"unit": unit, "unit_kind": kind, "unit_state": state, "enabled": enabled,
          "main_pid": pid or None, "since": since or None,
          "unit_mapping": ("default 节点 → 单实例单元 hysteria-server.service"
                           if kind == "default" else
                           "命名节点 → 多实例单元 hysteria-server@<名>.service（各节点互不影响）")}
    fix_start = act("server.node.start", {"name": target_name},
                    "kctl server node start --name %s" % target_name,
                    "启动节点", "启动后该节点立刻开始监听端口；不会改动配置/证书")
    if state == "unknown":
        return check("service.running", "unknown", "服务在运行",
                     "读不到 %s 的单元状态（无 systemd / systemctl 不可用 / D-Bus 异常）；"
                     "不能据此认为它正常" % unit, ev,
                     look("先确认这台机器有 systemd：systemctl status %s" % unit,
                          "FEATURES.zh.md §3.17"),
                     why="节点进程由 systemd 托管；单元没在跑，客户端就一定连不上。",
                     docs="FEATURES.zh.md §3.17")
    if active:
        return check("service.running", "ok", "服务在运行",
                     "%s is active（%s）" % (unit, ("since " + since) if since else "启动时间读不到"),
                     ev, {"kind": "none"},
                     why="节点进程由 systemd 托管；active 才代表它在监听并处理连接。",
                     docs="FEATURES.zh.md §3.17")
    if state == "failed":
        return check("service.running", "error", "服务在运行",
                     "%s is failed（enabled=%s）：进程启动后崩了，配置错误最常见" % (unit, enabled),
                     ev, act("server.node.restart", {"name": target_name},
                             "kctl server node restart --name %s" % target_name,
                             "重启节点", "重启会短暂断开该节点上的所有在线连接"),
                     why="节点进程由 systemd 托管；failed 说明它尝试启动过但没能稳定跑起来。",
                     docs="FEATURES.zh.md §3.17")
    level = "error" if enabled not in ("enabled", "enabled-runtime") else "warn"
    detail = ("%s is %s（enabled=%s）：配置在，但服务没在跑" % (unit, state, enabled))
    if enabled in ("enabled", "enabled-runtime"):
        detail += "；单元是 enabled 的，机器重启后会自己起来"
    else:
        detail += "；单元也没 enabled，开机不会自己起来（建节点不会自动启动）"
    return check("service.running", level, "服务在运行", detail, ev, fix_start,
                 why="节点进程由 systemd 托管；停着的节点谁来都连不上。",
                 docs="FEATURES.zh.md §3.17")


checks.append(ck_service())


# ================================================================ 2) port.listening
UDP_PORTS, UDP_ERR = ss_ports("-lnu")
TCP_PORTS, TCP_ERR = ss_ports("-lnt")


def ck_port():
    if target is None:
        return check("port.listening", "unknown", "监听端口",
                     scope_note, {}, look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.1"))
    listen = str(target.get("listen") or "")
    hop = target.get("hop") or {}
    first = int(hop.get("first_port") or 0)
    ev = {"listen": listen, "first_port": first, "expected_udp": [first] if first else [],
          "hop": hop, "ss_available": UDP_PORTS is not None}
    if not first:
        return check("port.listening", "unknown", "监听端口",
                     "节点 yaml 的 listen 读不到端口（listen=%r）：可能由 acme/默认值接管，kctl 不猜"
                     % listen, ev,
                     look("看一眼 %s" % (target.get("file") or "节点 yaml"),
                          "FEATURES.zh.md §3.1"),
                     why="监听端口是客户端拨号的入口；读不到就无法判断连不连得上。",
                     docs="FEATURES.zh.md §3.1")
    if UDP_PORTS is None:
        return check("port.listening", "unknown", "监听端口",
                     "读不到本机 UDP 监听表（%s），无法判断 %d 是否在监听" % (UDP_ERR, first),
                     ev, look("手工跑一遍：ss -lnu | grep :%d" % first, "FEATURES.zh.md §3.1"),
                     why="监听端口是客户端拨号的入口；读不到监听表就无法判断。",
                     docs="FEATURES.zh.md §3.1")
    listening = first in UDP_PORTS
    ev["udp_expected_listening"] = listening
    ev["udp_in_range"] = sorted(p for p in UDP_PORTS
                                if first <= p <= first + max(0, int(hop.get("range_length") or 1)) - 1)
    if not target.get("active"):
        return check("port.listening", "unknown", "监听端口",
                     "服务没在运行，端口自然不会监听（先把 service.running 修好，再回来看这一项）",
                     ev, look("先修「服务在运行」这一项", "FEATURES.zh.md §3.1"),
                     why="监听只有在服务跑起来之后才有意义；现在判它等于白白误报。",
                     docs="FEATURES.zh.md §3.1")
    if listening:
        extra = ""
        if hop.get("enabled"):
            extra = ("；跳跃区间 %s 里内核只绑首端口，其余端口靠 PREROUTING REDIRECT 到首端口"
                     % (hop.get("range") or ""))
        return check("port.listening", "ok", "监听端口",
                     "ss 显示 UDP :%d 正在监听（配置 listen=%s）%s" % (first, listen, extra),
                     ev, {"kind": "none"},
                     why="监听端口是客户端拨号的入口；UDP 在听，握手才有机会成功。",
                     docs="FEATURES.zh.md §3.1")
    detail = "服务是 active 的，但 ss 里没有 UDP :%d（配置 listen=%s）" % (first, listen)
    if first in (TCP_PORTS or ()):
        detail += "；该端口只有 TCP 在听（Hysteria 走 UDP，TCP 不算数）"
    return check("port.listening", "error", "监听端口", detail, ev,
                 act("server.node.restart", {"name": target_name},
                     "kctl server node restart --name %s" % target_name,
                     "重启节点", "重启会短暂断开该节点上的所有在线连接"),
                 why="监听端口是客户端拨号的入口；服务在跑却没在听，客户端 100% 连不上。",
                 docs="FEATURES.zh.md §3.1")


checks.append(ck_port())


# ================================================================ 3) firewall.first_port
FW_BACKEND = str(fw.get("backend") or "")
FW_BACKENDS = [str(x) for x in (fw.get("backends_active") or [])]
FW_NODES = {str(x.get("name")): x for x in (fw.get("nodes") or []) if isinstance(x, dict)}


def ck_firewall_first():
    if target is None:
        return check("firewall.first_port", "unknown", "首端口已放行", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.2.1"))
    nfw = target.get("firewall") or {}
    first = int((target.get("hop") or {}).get("first_port") or 0)
    open_ = nfw.get("first_port_open")
    backend = str(nfw.get("backend") or FW_BACKEND or "")
    ev = {"port": first, "first_port_open": open_, "backend": backend,
          "backends_active": FW_BACKENDS,
          "ufw_active": bool((fw.get("active") or {}).get("ufw")),
          "nftables_active": bool((fw.get("active") or {}).get("nftables")),
          "iptables_active": bool((fw.get("active") or {}).get("iptables")),
          "auto_rules": nfw.get("auto_rules") or [],
          # nft 语义事实：nft 的 accept 不是终态（policy drop / 端口 drop 会盖住独立表里的 accept）
          "nft_blocked": bool(fw.get("nft_blocked")),
          "nft_shadow": fw.get("nft_shadow"),
          "notes": (fw.get("notes") or [])[:6]}
    if not first:
        return check("firewall.first_port", "unknown", "首端口已放行",
                     "读不到节点端口，无法判断放行状态", ev,
                     look("先修「监听端口」这一项", "FEATURES.zh.md §3.2.1"),
                     why="云主机默认只开很少的端口；没放行的话包在主机门口就被丢了。",
                     docs="FEATURES.zh.md §3.2.1")
    fix_allow = act("server.firewall.allow", {"node": target_name, "port": first, "proto": "udp"},
                    "kctl server firewall allow --port %d --proto udp" % first,
                    "放行 UDP %d" % first,
                    "只改本机防火墙（ufw/nft/iptables），不动配置、不重启服务；"
                    "云安全组在主机之外，仍需你手工放行")
    if backend in ("", "none"):
        # 非 root 时 ufw/nft 本来就读不到：这时候说"没有防火墙"是**假结论**，必须标 unknown。
        if os.geteuid() != 0:
            return check("firewall.first_port", "unknown", "首端口已放行",
                         "非 root 运行：ufw status / nft list 读不到，判断不了首端口是否放行"
                         "（用 root 再跑一次）", ev,
                         look("root 下跑一次体检，或手工 ufw status | grep %d" % first,
                              "FEATURES.zh.md §3.2.1"),
                         why="云主机默认只开很少的端口；读不到防火墙就没法判断，不能当正常。",
                         docs="FEATURES.zh.md §3.2.1")
        level = "warn" if backend == "none" else "unknown"
        detail = ("本机没有生效的主机防火墙（ufw/nft/iptables 都没检测到）；"
                  "端口是否可达取决于云安全组" if backend == "none" else
                  "读不到防火墙后端，无法判断首端口是否放行")
        return check("firewall.first_port", level, "首端口已放行", detail, ev,
                     look("到云控制台安全组确认 UDP %d 已放行" % first, "FEATURES.zh.md §3.2.1"),
                     why="云主机默认只开很少的端口；主机防火墙与云安全组两道门都要开。",
                     docs="FEATURES.zh.md §3.2.1")
    if open_ is True:
        detail = "UDP %d 已被本机防火墙放行（后端=%s）" % (first, backend)
        if backend == "multiple":
            detail += "；注意本机同时有多个后端生效（%s），判定按并集" % "+".join(FW_BACKENDS)
        # nft 单独生效时，nft 的 accept 不是终态 → 放行可能是假象（黄标，不是红标）
        if backend == "nftables" and fw.get("nft_blocked"):
            return check("firewall.first_port", "warn", "首端口已放行",
                         detail + "；但 nft 里有 policy drop / 针对端口的 drop 规则："
                         "nft 独立表里的 accept 盖不过别的表，实际可能仍然不通", ev,
                         cmd("nft list ruleset | grep -n -E 'policy drop|dport %d'" % first,
                             "先确认是哪条规则在挡（只读命令）",
                             "只读命令；确认后手工调整那条 drop 规则，kctl 不会替你删别人的规则"),
                         why="云主机默认只开很少的端口；nft 语义下 accept 不是终态。",
                         docs="FEATURES.zh.md §3.2.1")
        return check("firewall.first_port", "ok", "首端口已放行", detail, ev, {"kind": "none"},
                     why="云主机默认只开很少的端口；主机这一道已经放行。",
                     docs="FEATURES.zh.md §3.2.1")
    if open_ is False:
        return check("firewall.first_port", "error", "首端口已放行",
                     "UDP %d 没有在本机防火墙上放行（后端=%s）：客户端连不上" % (first, backend),
                     ev, fix_allow,
                     why="云主机默认只开很少的端口；没放行的话包在主机门口就被丢了。",
                     docs="FEATURES.zh.md §3.2.1")
    return check("firewall.first_port", "unknown", "首端口已放行",
                 "防火墙探测没有给出首端口判定（first_port_open=None），不猜", ev,
                 look("手工看：ufw status / nft list ruleset", "FEATURES.zh.md §3.2.1"),
                 why="云主机默认只开很少的端口；读不到就无法判断。",
                 docs="FEATURES.zh.md §3.2.1")


checks.append(ck_firewall_first())


# ================================================================ 4) firewall.range_hint
def ck_firewall_range():
    if target is None:
        return check("firewall.range_hint", "unknown", "跳跃区间整段放行", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.2.1"))
    hop = target.get("hop") or {}
    nfw = target.get("firewall") or {}
    first = int(hop.get("first_port") or 0)
    rng = str(hop.get("range") or "")
    backend = str(nfw.get("backend") or FW_BACKEND or "")
    ev = {"hop_enabled": bool(hop.get("enabled")), "range": rng, "first_port": first,
          "hop_range_open": nfw.get("hop_range_open"), "first_port_open": nfw.get("first_port_open"),
          "backend": backend,
          "why_host_needs_first_only": ("端口跳跃的 REDIRECT 由内核在 nat/PREROUTING 里做，"
                                        "nat 先于 filter/INPUT：宿主防火墙只需放行首端口；"
                                        "但云安全组/NAT 网关在主机之外，会被先丢包，必须放行整段 UDP")}
    if not hop.get("enabled"):
        return check("firewall.range_hint", "ok", "跳跃区间整段放行",
                     "节点是单端口（%s），不需要整段放行" % (str(target.get("listen") or "?")),
                     ev, {"kind": "none"},
                     why="只有开了端口跳跃才涉及区间；单端口没有这个问题。",
                     docs="FEATURES.zh.md §3.2.1")
    if nfw.get("first_port_open") is None:
        return check("firewall.range_hint", "unknown", "跳跃区间整段放行",
                     "连首端口是否放行都读不到（见「首端口已放行」），区间判定没有意义", ev,
                     look("先让「首端口已放行」这一项能读到判定", "FEATURES.zh.md §3.2.1"),
                     why="跳跃区间靠整段可达；首端口都判不了就不用谈整段。",
                     docs="FEATURES.zh.md §3.2.1")
    if nfw.get("hop_range_open") is None:
        return check("firewall.range_hint", "unknown", "跳跃区间整段放行",
                     "读不到区间放行判定（防火墙探测没有给出 hop_range_open），不猜", ev,
                     look("手工看：ufw status | grep %s" % (rng or "<区间>"),
                          "FEATURES.zh.md §3.2.1"),
                     why="跳跃区间靠整段可达；读不到就无法判断。",
                     docs="FEATURES.zh.md §3.2.1")
    if nfw.get("hop_range_open"):
        return check("firewall.range_hint", "ok", "跳跃区间整段放行",
                     "%s 整段放行（后端=%s）；宿主本来只需首端口，你放全了更省事" % (rng, backend),
                     ev, {"kind": "none"},
                     why="跳跃区间靠整段可达；放全了不会坏事。",
                     docs="FEATURES.zh.md §3.2.1")
    # 只提示：宿主侧确实只需首端口，真正需要整段的是云安全组 → 黄标不是红标
    host_ok = nfw.get("first_port_open") is True
    detail = ("区间 %s 没有在宿主防火墙整段放行；" % rng) + (
        "宿主侧仍可用（只需首端口 + 内核 REDIRECT），但**云安全组必须整段放行 UDP**，"
        "否则客户端跳到其它端口时会被丢，表现为 QUIC 握手超时" if host_ok else
        "连首端口都没放行（见「首端口已放行」），先把首端口修好")
    fix = (act("server.firewall.allow", {"node": target_name, "port": first, "proto": "udp"},
               "kctl server firewall allow --port %d --proto udp" % first,
               "放行首端口 UDP %d" % first,
               "只改本机防火墙；云安全组在主机之外，仍需你手工放行整段")
           if backend not in ("", "none") and not host_ok else
           look("宿主侧不必整段；到云控制台安全组放行 UDP %s（整段）" % rng,
                "FEATURES.zh.md §3.2.1 端口跳跃 × 防火墙"))
    return check("firewall.range_hint", "warn", "跳跃区间整段放行", detail, ev, fix,
                 why="端口跳跃会让客户端换端口；云安全组不认内核的 REDIRECT，只认它自己放行的范围。",
                 docs="FEATURES.zh.md §3.2.1")


checks.append(ck_firewall_range())


# ================================================================ 5) cert.mode（含 cert.stale）
def ck_cert_mode():
    if target is None:
        return check("cert.mode", "unknown", "证书模式与副本新鲜度", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.5"))
    cert = str(target.get("cert") or "")
    mode = str(target.get("cert_mode") or "")
    stale = target.get("cert_stale")
    ev = {"cert": cert, "mode": mode, "source": target.get("cert_source") or "",
          "source_guessed": bool(target.get("cert_source_guessed")),
          "source_missing": bool(target.get("cert_source_missing")),
          "stale": stale, "is_symlink": bool(target.get("cert_mode") == "link")}
    if not cert:
        return check("cert.mode", "unknown", "证书模式与副本新鲜度",
                     "节点 yaml 里没有 cert 字段（可能由 acme/内核自签提供），kctl 不猜", ev,
                     look("看节点 yaml 的 tls 段：%s" % (target.get("file") or "?"),
                          "FEATURES.zh.md §3.5"),
                     why="证书决定 TLS 握手能不能过；读不到证书路径就无法判断。",
                     docs="FEATURES.zh.md §3.5")
    if mode in ("", "unknown"):
        return check("cert.mode", "unknown", "证书模式与副本新鲜度",
                     "认不出证书模式（既不是 link 也没有 certmeta 元数据），不猜", ev,
                     look("kctl server certs 里看这份证书的来源", "FEATURES.zh.md §3.5.1"),
                     why="copy 副本不跟随续期，link 才跟随；认不出就没法告诉你续期后会不会失效。",
                     docs="FEATURES.zh.md §3.5.1")
    if mode == "missing" or target.get("cert_source_missing"):
        src = str(target.get("cert_source") or "")
        return check("cert.mode", "error", "证书模式与副本新鲜度",
                     "证书源路径不存在（%s）：link 断了或源文件被删，节点启动/握手会失败"
                     % (src or cert), ev,
                     cmd("ls -l %s" % (cert or "<证书路径>"), "先确认证书文件还在不在",
                         "只读命令；确认源被删后重建节点/重新签发证书"),
                     why="证书是 TLS 的根；证书文件不在，握手必然失败。",
                     docs="FEATURES.zh.md §3.5.1")
    if stale is True:
        src = str(target.get("cert_source") or "<源证书>")
        return check("cert.mode", "warn", "证书模式与副本新鲜度",
                     "副本已落后于源证书：源续期过了，/etc/hysteria 里还是旧内容（客户端可能报证书过期）",
                     ev,
                     cmd("install -m 0644 %s %s && kctl server node restart --name %s"
                         % (src, cert, target_name),
                         "把源证书重新复制过来并重启节点",
                         "只改证书副本并重启该节点（会短暂断开连接）；或改用 --cert-mode link 一劳永逸"),
                     why="copy 副本不跟随续期；续期后不重新复制，客户端会看到过期证书。",
                     docs="FEATURES.zh.md §3.5.1")
    if mode == "copy":
        return check("cert.mode", "ok", "证书模式与副本新鲜度",
                     "copy 副本与源一致；但它**不跟随续期**，源续期后要重新复制（建节点时用 --cert-mode link 可一劳永逸）",
                     ev,
                     cmd("kctl server certs", "看全部证书的 copy/link 与新鲜度",
                         "只读命令，不改任何文件"),
                     why="copy 副本不跟随续期；link 直引源证书才会自动跟随。",
                     docs="FEATURES.zh.md §3.5.1")
    if mode == "link":
        return check("cert.mode", "ok", "证书模式与副本新鲜度",
                     "link 直引源证书（%s），续期自动跟随" % (target.get("cert_source") or "?"),
                     ev, {"kind": "none"},
                     why="link 直引源证书，续期自动跟随，不会出现旧副本。",
                     docs="FEATURES.zh.md §3.5.1")
    if mode == "selfsigned":
        return check("cert.mode", "ok", "证书模式与副本新鲜度",
                     "自签证书（不在续期链路上，没有副本落后问题）", ev, {"kind": "none"},
                     why="自签证书由本机生成，不涉及续期复制。",
                     docs="FEATURES.zh.md §3.5")
    if mode == "public-ca":
        return check("cert.mode", "warn", "证书模式与副本新鲜度",
                     "公共 CA 证书副本（非自签，issuer 实判）：不在续期链路上，源证书续期后这份副本不会自动更新，过期前要重新复制/重建节点",
                     ev, {"kind": "none"},
                     why="副本不跟随续期；到期后客户端会报证书过期。link 直引源证书才自动跟随。",
                     docs="FEATURES.zh.md §3.5.1")
    return check("cert.mode", "ok", "证书模式与副本新鲜度", "证书模式 %s，未发现副本落后" % mode,
                 ev, {"kind": "none"},
                 why="证书模式决定续期链路；当前未发现异常。",
                 docs="FEATURES.zh.md §3.5")


checks.append(ck_cert_mode())


# ================================================================ 6) cert.readable
def ck_cert_readable():
    if target is None:
        return check("cert.readable", "unknown", "服务用户能读证书/私钥", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.5"))
    crt = target.get("cert_readable_by_service")
    key = target.get("cert_key_readable_by_service")
    cert = str(target.get("cert") or "")
    ev = {"cert": cert, "cert_readable_by_service": crt,
          "cert_key_readable_by_service": key,
          "service_user": "hysteria（或 HY2_SERVICE_USER）"}
    if not cert:
        return check("cert.readable", "unknown", "服务用户能读证书/私钥",
                     "节点 yaml 里没有 cert 字段，不知道要检查哪份文件", ev,
                     look("看节点 yaml 的 tls 段", "FEATURES.zh.md §3.5"),
                     why="服务用户读不到证书/私钥，节点起来也会 FATAL 退出。",
                     docs="FEATURES.zh.md §3.5")
    if crt is None and key is None:
        _why_none = ("当前不是 root：切不到服务用户身份去试读（用 root 跑一次）"
                     if os.geteuid() != 0 else
                     "缺 setpriv/runuser，或机器上没有 hysteria 用户")
        return check("cert.readable", "unknown", "服务用户能读证书/私钥",
                     "无法以服务用户身份试读（%s）：不知道读不读得到，不填默认值" % _why_none, ev,
                     look("root 下手工：setpriv --reuid hysteria --regid hysteria --clear-groups "
                          "test -r %s" % (cert or "<证书>"), "FEATURES.zh.md §3.5"),
                     why="hysteria 以服务用户身份运行；它读不到的证书等于没有证书。",
                     docs="FEATURES.zh.md §3.5")
    bad = []
    if crt is False:
        bad.append("证书")
    if key is False:
        bad.append("私钥")
    if bad:
        return check("cert.readable", "error", "服务用户能读证书/私钥",
                     "hysteria 用户读不到%s：节点会启动失败（FATAL 读文件失败）" % "与".join(bad), ev,
                     cmd("setfacl -m u:hysteria:r-- %s" % (cert or "<证书>"),
                         "给服务用户补读权限",
                         "只改文件 ACL，不重启；改完重启节点才生效"
                         "（私钥还需要 chown root:hysteria + chmod 640）"),
                     why="hysteria 以服务用户身份运行；它读不到的证书等于没有证书。",
                     docs="FEATURES.zh.md §3.5")
    detail = "hysteria 用户可以读证书与私钥"
    if crt is None or key is None:
        detail += "（其中%s的判定缺失：试读工具不可用）" % ("证书" if crt is None else "私钥")
    return check("cert.readable", "ok", "服务用户能读证书/私钥", detail, ev, {"kind": "none"},
                 why="hysteria 以服务用户身份运行；读得到才轮得到握手。",
                 docs="FEATURES.zh.md §3.5")


checks.append(ck_cert_readable())


# ================================================================ 7) ech.config
def ck_ech():
    if target is None:
        return check("ech.config", "unknown", "ECH 配置", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.4"))
    ech = target.get("ech") or {}
    enabled = bool(ech.get("enabled"))
    ev = {"enabled": enabled, "key_path": ech.get("key_path") or "",
          "parse_ok": ech.get("parse_ok"), "public_name": ech.get("public_name") or "",
          "config_list_len": len(str(ech.get("config_list") or "")),
          "config_list_source": ech.get("config_list_source") or ""}
    if not enabled:
        return check("ech.config", "ok", "ECH 配置", "未开启 ECH（无需检查）", ev, {"kind": "none"},
                     why="ECH 是可选项；没开就没有可坏的地方。",
                     docs="FEATURES.zh.md §3.4")
    kp = str(ech.get("key_path") or "")
    if kp and os.path.isfile(kp) and not os.access(kp, os.R_OK):
        return check("ech.config", "unknown", "ECH 配置",
                     "ECH 已配置，但当前用户读不到密钥 pem（%s）：判断不了 configList" % kp, ev,
                     look("root 下跑一次体检；或看该 pem 的权限" , "FEATURES.zh.md §3.4.3"),
                     why="ECH 参数在 pem 里；读不到就不能说它好或坏。",
                     docs="FEATURES.zh.md §3.4.3")
    if not kp or not os.path.isfile(kp):
        return check("ech.config", "warn", "ECH 配置",
                     "ECH 已配置但密钥文件不存在（%s）：内核会启动失败/回退" % (kp or "空"),
                     ev, look("看节点 yaml 的 ech.keyPath；文件丢了要重建节点重新生成",
                              "FEATURES.zh.md §3.4.3"),
                     why="ECH 开启时内核要读 keyPath 里的密钥；读不到会 FATAL。",
                     docs="FEATURES.zh.md §3.4.3")
    if not ech.get("config_list"):
        return check("ech.config", "warn", "ECH 配置",
                     "ech 已配置，但没能从 pem 里取到 ECH CONFIGS 块：客户端拿不到 configList",
                     ev, look("看 pem 里是否有 BEGIN ECH CONFIGS 块；没有就重建节点（--ech-mode own）",
                              "FEATURES.zh.md §3.4.3"),
                     why="客户端要拿 configList 才能加密 SNI；服务端 pem 里没有就等于没发布。",
                     docs="FEATURES.zh.md §3.4.3")
    if ech.get("parse_ok") is False:
        return check("ech.config", "warn", "ECH 配置",
                     "ECH configList 解析失败（形状不对）：客户端可能握手失败或退回明文 SNI", ev,
                     look("重建节点（--ech-mode own）让内核重新生成 configList",
                          "FEATURES.zh.md §3.4"),
                     why="configList 是客户端加密 SNI 的参数；解不出来就用不了。",
                     docs="FEATURES.zh.md §3.4")
    pn = str(ech.get("public_name") or "")
    return check("ech.config", "ok", "ECH 配置",
                 "ECH configList 解析成功；public_name=%s（外层幌子域名）" % (pn or "未读到"),
                 ev, {"kind": "none"},
                 why="ECH 加密 SNI；解析成功说明客户端能拿到可用参数。",
                 docs="FEATURES.zh.md §3.4")


checks.append(ck_ech())


# ================================================================ 8) obfs
def ck_obfs():
    if target is None:
        return check("obfs", "unknown", "obfs 混淆", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.3"))
    ob = target.get("obfs") or {}
    enabled = bool(ob.get("enabled"))
    typ = str(ob.get("type") or "")
    pwd = bool(ob.get("password_set"))
    ev = {"enabled": enabled, "type": typ, "password_set": pwd}   # 只报布尔，绝不回显口令
    if not enabled:
        return check("obfs", "ok", "obfs 混淆", "未开启 obfs（无需检查）", ev, {"kind": "none"},
                     why="obfs 是可选项；没开就没有可坏的地方。",
                     docs="FEATURES.zh.md §3.3")
    if typ in ("", "none"):
        return check("obfs", "warn", "obfs 混淆",
                     "obfs 段存在但没有 type：内核/客户端都会拒绝", ev,
                     look("看节点 yaml 的 obfs 段", "FEATURES.zh.md §3.3"),
                     why="obfs 靠 type+password 一起工作；缺一个就握不上手。",
                     docs="FEATURES.zh.md §3.3")
    if not pwd:
        return check("obfs", "error", "obfs 混淆",
                     "%s 已开启但没设密码：客户端与服务端都连不上" % typ, ev,
                     look("重建节点时带 --obfs <密码>", "FEATURES.zh.md §3.3"),
                     why="salamander 混淆必须有密码；缺密码等于这把钥匙是空的。",
                     docs="FEATURES.zh.md §3.3")
    return check("obfs", "ok", "obfs 混淆", "%s 已开启，密码已设置（不回显）" % typ, ev,
                 {"kind": "none"},
                 why="obfs 掩盖 QUIC 特征；配置齐全就没问题。",
                 docs="FEATURES.zh.md §3.3")


checks.append(ck_obfs())


# ================================================================ 9) hop.conflict
def ck_hop_conflict():
    if target is None:
        return check("hop.conflict", "unknown", "跳跃区间不冲突", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.2"))
    hop = target.get("hop") or {}
    ev = {"hop_enabled": bool(hop.get("enabled")), "range": hop.get("range") or "",
          "first_port": hop.get("first_port") or 0}
    if not hop.get("enabled"):
        return check("hop.conflict", "ok", "跳跃区间不冲突",
                     "节点是单端口（%s），没有区间可冲突" % (str(hop.get("first_port") or "")),
                     ev, {"kind": "none"},
                     why="只有开了端口跳跃才涉及区间冲突。",
                     docs="FEATURES.zh.md §3.2")
    lo = int(hop.get("first_port") or 0)
    hi = lo + int(hop.get("range_length") or 1) - 1
    overlaps = []
    for n2 in nodes:
        if str(n2.get("name")) == target_name:
            continue
        h2 = n2.get("hop") or {}
        f2 = int(h2.get("first_port") or 0)
        if not f2:
            continue
        l2 = f2 + int(h2.get("range_length") or 1) - 1
        if not (hi < f2 or l2 < lo):
            overlaps.append({"node": str(n2.get("name")), "range": "%d-%d" % (f2, l2)})
    ev["other_node_overlaps"] = overlaps
    if overlaps:
        return check("hop.conflict", "error", "跳跃区间不冲突",
                     "区间 %d-%d 与其它节点重叠：%s（同一台机器上两个节点抢同一批端口）"
                     % (lo, hi, "、".join("%s(%s)" % (o["node"], o["range"]) for o in overlaps)),
                     ev,
                     look("改其中一个节点的跳跃区间（重建节点时换 --hop 或 --hop-count）",
                          "FEATURES.zh.md §3.2"),
                     why="同一台机器上区间重叠，两个节点会抢同一批端口，谁先起谁赢。",
                     docs="FEATURES.zh.md §3.2")
    if UDP_PORTS is None:
        return check("hop.conflict", "unknown", "跳跃区间不冲突",
                     "与本机其它节点的区间不重叠；但读不到监听表（%s），没法判断其它进程占用"
                     % UDP_ERR, ev,
                     look("手工跑：ss -lnu | grep -E ':(%d|%d)'" % (lo, hi),
                          "FEATURES.zh.md §3.2"),
                     why="跳跃区间里如果有别的进程在收包，跳到那些端口就废了。",
                     docs="FEATURES.zh.md §3.2")
    udp_in = sorted(p for p in UDP_PORTS if lo < p <= hi)    # lo 是本节点自己的首端口
    tcp_in = sorted(p for p in (TCP_PORTS or ()) if lo <= p <= hi)
    ev["udp_occupied_in_range"] = udp_in[:20]
    ev["tcp_listening_in_range"] = tcp_in[:20]
    if udp_in:
        return check("hop.conflict", "error", "跳跃区间不冲突",
                     "区间 %d-%d 里这些 UDP 端口已经被别的进程监听：%s（客户端跳到这些端口时包会被别人先收走）"
                     % (lo, hi, "、".join(str(p) for p in udp_in[:8])), ev,
                     look("先确认这些端口属于谁（ss -lnup 需 root，或逐个 ss -lnu | grep）",
                          "FEATURES.zh.md §3.2"),
                     why="跳跃靠整段端口；区间里被别人占着，等于随机丢包。",
                     docs="FEATURES.zh.md §3.2")
    if tcp_in:
        return check("hop.conflict", "warn", "跳跃区间不冲突",
                     "区间 %d-%d 里有 TCP 监听（%s）；Hysteria 走 UDP，不算冲突，但同一端口号被别的程序"
                     "占着时排障容易看错" % (lo, hi, "、".join(str(p) for p in tcp_in[:8])), ev,
                     {"kind": "none"},
                     why="TCP 与 UDP 是两套端口空间；这里只提醒，不影响 HY2。",
                     docs="FEATURES.zh.md §3.2")
    return check("hop.conflict", "ok", "跳跃区间不冲突",
                 "区间 %d-%d 没有与其它节点/本机监听冲突" % (lo, hi), ev, {"kind": "none"},
                 why="跳跃靠整段端口；没人抢就稳。",
                 docs="FEATURES.zh.md §3.2")


checks.append(ck_hop_conflict())


# ================================================================ 10) ipv6.quic
def ck_ipv6():
    if target is None:
        return check("ipv6.quic", "unknown", "IPv6 / QUIC 源地址", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.1.1"))
    v6 = target.get("ipv6") or {}
    risk = str(v6.get("quic_risk") or "unknown")
    ev = {"quic_risk": risk, "listen_host_kind": v6.get("listen_host_kind"),
          "globals": v6.get("globals") or [], "addr_v6_effective": v6.get("addr_v6_effective"),
          "kernel_src_v6": v6.get("kernel_src_v6"),
          "os_src_mismatch": v6.get("os_src_mismatch"),
          "hysteria_version": v6.get("hysteria_version"),
          "oob_src_preserved": v6.get("oob_src_preserved")}
    why = "多 IPv6 的机器上，内核挑的回包源地址可能与客户端拨号的目标地址不一致，QUIC 就会握手超时。"
    docs = "FEATURES.zh.md §3.1.1"
    if risk == "ok":
        return check("ipv6.quic", "ok", "IPv6 / QUIC 源地址", str(v6.get("quic_risk_note") or "无 v6 源地址错配风险"),
                     ev, {"kind": "none"}, why=why, docs=docs)
    if risk == "no_v6_route":
        return check("ipv6.quic", "warn", "IPv6 / QUIC 源地址",
                     str(v6.get("quic_risk_note") or "本机没有可用的全局 IPv6：v6 客户端连不上"), ev,
                     {"kind": "none", "hint": "如果你只用 v4，把客户端地址改成 v4 即可；要用 v6 先修 v6 路由",
                      "look_at": "FEATURES.zh.md §3.1.1"},
                     why=why, docs=docs)
    if risk == "os_src_mismatch_mitigated":
        return check("ipv6.quic", "warn", "IPv6 / QUIC 源地址",
                     str(v6.get("quic_risk_note") or
                         "本机有多个全局 IPv6，内核默认回包源地址只有一个；"
                         "hysteria 的 OOB 机制已实测能保留回包源地址，属于黄标"), ev,
                     cmd(str(v6.get("fix_hint") or
                             "ip -6 route replace default via <GW> dev <DEV> src <节点对外 v6>"),
                         "固定 v6 默认路由的源地址（可选）",
                         "改的是本机 v6 默认路由的 src，会影响本机所有 v6 出包；"
                         "hysteria v2.12.3 起 OOB 已缓解，非必需"),
                     why=why, docs=docs)
    if risk == "src_mismatch":
        return check("ipv6.quic", "warn", "IPv6 / QUIC 源地址",
                     str(v6.get("quic_risk_note") or "内核回包源地址与节点地址不一致"), ev,
                     cmd(str(v6.get("fix_hint") or
                             "ip -6 route replace default via <GW> dev <DEV> src <节点对外 v6>"),
                         "固定 v6 默认路由的源地址",
                         "改的是本机 v6 默认路由的 src，会影响本机所有 v6 出包"),
                     why=why, docs=docs)
    return check("ipv6.quic", "unknown", "IPv6 / QUIC 源地址",
                 "读不到 IPv6 源地址判定（quic_risk=%s），不猜" % risk, ev,
                 look("看 kctl server nodes --json 里该节点的 ipv6 块", docs),
                 why=why, docs=docs)


checks.append(ck_ipv6())


# ================================================================ 11) relay.state
def ck_relay():
    rl = relay_doc.get("relay") or {}
    svc = relay_doc.get("service") or {}
    srv = relay_doc.get("server") or {}
    count = int(rl.get("count") or 0)
    pending = int(rl.get("pending_count") or 0)
    active = str(svc.get("active") or "unknown")
    unit_present = bool(svc.get("unit_file_present"))
    ev = {"count": count, "applied_count": int(rl.get("applied_count") or 0),
          "pending_count": pending, "pending_apply": bool(rl.get("pending_apply")),
          "unit": str(svc.get("unit") or ""), "unit_file": str(svc.get("unit_file") or ""),
          "unit_file_present": unit_present, "unit_active": active,
          "unit_enabled": str(svc.get("enabled") or "unknown"),
          "server_conf_present": bool(srv.get("present")),
          "server_addr_set": bool(srv.get("addr")), "server_auth_set": bool(srv.get("auth_set")),
          "server_source": str(srv.get("source") or ""), "ready": bool(relay_doc.get("ready"))}
    why = "中继是「本地端口 → 服务端内网」的转发；映射写了不 apply、或中继客户端没跑，转发就不生效。"
    docs = "FEATURES.zh.md §3.15"
    fix_apply = act("server.relay.apply", {},
                    "kctl server relay apply",
                    "应用映射（重新生成并重启中继客户端）",
                    "会重写 client-relay.yaml 并重启 hysteria-relayclient.service，"
                    "短暂断开经中继转发的连接；失败会自动回滚")
    if count == 0:
        return check("relay.state", "ok", "中继状态", "没有中继映射（未使用中继功能）", ev,
                     {"kind": "none"}, why=why, docs=docs)
    if not unit_present:
        return check("relay.state", "error", "中继状态",
                     "有 %d 条中继映射，但没有 hysteria-relayclient.service 单元文件：映射不会生效" % count,
                     ev, fix_apply, why=why, docs=docs)
    if active != "active":
        return check("relay.state", "error", "中继状态",
                     "中继客户端单元是 %s（有 %d 条映射）：经中继的转发目前不通" % (active, count),
                     ev, fix_apply, why=why, docs=docs)
    if not (srv.get("addr") and srv.get("auth_set")):
        return check("relay.state", "error", "中继状态",
                     "relay-server.conf 没就绪（缺 %s）：中继客户端连不上服务端"
                     % "、".join(x for x, ok in (("RS_ADDR", bool(srv.get("addr"))),
                                                 ("RS_AUTH", bool(srv.get("auth_set")))) if not ok),
                     ev,
                     look("到「中继与分流」向导第 1 步填服务端地址（或 kctl server relay server set --addr H:P --auth PWD）",
                          "FEATURES.zh.md §3.26"),
                     why=why, docs=docs)
    if pending:
        return check("relay.state", "warn", "中继状态",
                     "有 %d 条映射还没应用（relay.conf 里有、client-relay.yaml 里没有）" % pending,
                     ev, fix_apply, why=why, docs=docs)
    return check("relay.state", "ok", "中继状态",
                 "%d 条映射都已应用，中继客户端 active" % count, ev, {"kind": "none"},
                 why=why, docs=docs)


checks.append(ck_relay())


# ================================================================ 12) auth.users
def ck_auth():
    if target is None:
        return check("auth.users", "unknown", "认证与用户", scope_note, {},
                     look("先建一个节点，或指定 --name", "FEATURES.zh.md §3.27"))
    a = target.get("auth") or {}
    typ = str(a.get("type") or "")
    pwd = bool(a.get("password_set"))
    users = a.get("users") if isinstance(a.get("users"), list) else []
    n_users = int(a.get("user_count") or len(users))
    ev = {"type": typ, "password_set": pwd, "user_count": n_users,
          "users": [str(x) for x in users][:20],          # 只有用户名，绝不含口令
          "users_truncated": len(users) > 20}
    why = "认证是入口的钥匙；没有有效凭据，客户端就是连上也会被拒。"
    docs = "FEATURES.zh.md §3.27"
    if typ == "userpass":
        if n_users == 0:
            return check("auth.users", "warn", "认证与用户",
                         "认证方式是 userpass，但一个用户都没有：谁都连不上", ev,
                         look("在内核面板给该节点加用户（或重建节点时设置 userpass）", docs),
                         why=why, docs=docs)
        return check("auth.users", "ok", "认证与用户",
                     "userpass：%d 个用户（%s）" % (n_users, "、".join(str(x) for x in users[:5])
                                                   + ("…" if len(users) > 5 else "")),
                     ev, {"kind": "none"}, why=why, docs=docs)
    if typ in ("password", "") and pwd:
        return check("auth.users", "ok", "认证与用户",
                     "密码认证已设置（单口令；没法按用户区分流量）", ev, {"kind": "none"},
                     why=why, docs=docs)
    if typ in ("password", "") and not pwd:
        return check("auth.users", "warn", "认证与用户",
                     "没有读到有效认证口令（auth.type=%s，password_set=false）：客户端会被拒/内核可能拒启"
                     % (typ or "空"), ev,
                     look("看节点 yaml 的 auth 段，或重建节点时设置口令", docs),
                     why=why, docs=docs)
    if typ == "external":
        return check("auth.users", "ok", "认证与用户",
                     "external 认证（由外部 HTTP 服务校验，节点侧没有用户表）", ev, {"kind": "none"},
                     why=why, docs=docs)
    return check("auth.users", "unknown", "认证与用户",
                 "认不出认证方式（auth.type=%r），不猜" % typ, ev,
                 look("看节点 yaml 的 auth 段", docs), why=why, docs=docs)


checks.append(ck_auth())


# ================================================================ 13) disk.space
def ck_disk():
    targets = [("etc", etc), ("install", install)]
    ev = {"threshold_mb": 200, "paths": {}}
    seen = {}
    free_mb = None
    for label, p in targets:
        try:
            u = shutil.disk_usage(p)
        except Exception as e:                        # noqa: BLE001
            ev["paths"][label] = {"path": p, "error": str(e)[:120]}
            continue
        info = {"path": p, "total_mb": round(u.total / 1048576), "free_mb": round(u.free / 1048576),
                "used_pct": round(u.used * 100.0 / u.total, 1) if u.total else None,
                "device": (os.stat(p).st_dev if os.path.exists(p) else None)}
        ev["paths"][label] = info
        free_mb = info["free_mb"] if free_mb is None else min(free_mb, info["free_mb"])
    ev["free_mb"] = free_mb
    if free_mb is None:
        return check("disk.space", "unknown", "磁盘空间",
                     "读不到 /etc/hysteria 与安装目录所在分区（df 失败：%s）" % "、".join(
                         "%s=%s" % (k, v.get("error")) for k, v in ev["paths"].items()),
                     ev, look("手工看：df -h /etc/hysteria %s" % install, "FEATURES.zh.md §3.28"),
                     why="证书续期、ECH 密钥、日志都要落盘；分区满了会写失败并让节点起不来。",
                     docs="FEATURES.zh.md §3.28")
    why = "证书续期、ECH 密钥、日志都要落盘；分区满了会写失败并让节点起不来。"
    if free_mb < 200:
        return check("disk.space", "warn", "磁盘空间",
                     "剩余空间不足 200MB（最紧的分区只剩 %dMB）" % free_mb, ev,
                     cmd("journalctl --vacuum-size=200M",
                         "清掉多余的系统日志（可直接复制执行）",
                         "只删旧 journal 日志，不动 /etc/hysteria；执行前先 journalctl --disk-usage 看占用"),
                     why=why, docs="FEATURES.zh.md §3.28")
    return check("disk.space", "ok", "磁盘空间",
                 "最紧的分区剩余 %dMB（阈值 200MB）" % free_mb, ev, {"kind": "none"},
                 why=why, docs="FEATURES.zh.md §3.28")


checks.append(ck_disk())


# ================================================================ 14) kctl.version
def ck_versions():
    core = HYST_VER
    panel = PANEL_VER
    self_sha = sha(self_path)
    inst_kctl = os.path.join(install, "kctl.sh")
    inst_sha = sha(inst_kctl) if os.path.isfile(inst_kctl) else ""
    ev = {"core": core or None, "panel": panel or None, "panel_file": PANEL_FILE or None,
          "kctl": REV, "self": self_path, "self_sha256": self_sha[:12] if self_sha else None,
          "install_kctl": inst_kctl if os.path.isfile(inst_kctl) else None,
          "install_kctl_sha256": inst_sha[:12] if inst_sha else None,
          "versions_match": bool(inst_sha and self_sha and inst_sha == self_sha)}
    why = ("PCC 调用的是安装目录里的 kctl.sh；它比面板/文档旧时，PCC 会缺能力（按钮变灰或直接不可用），"
           "而且不同版本的判定口径可能不一样。")
    docs = "FEATURES.zh.md §3.28"
    EXPECTED = (
        "version", "status", "capabilities", "service.status",
        "server.nodes", "server.certs", "server.firewall", "server.firewall.status",
        "server.firewall.plan", "server.firewall.allow", "server.firewall.deny", "server.ports.free", "server.node.create",
        "server.node.delete", "server.node.start", "server.node.stop", "server.node.restart",
        "server.node.export", "server.config.validate", "server.install", "server.uninstall",
        "server.relay.list", "server.relay.probe",
        "server.relay.apply", "server.relay.mapping.list", "server.relay.mapping.add",
        "server.relay.mapping.remove", "server.relay.server.show", "server.relay.server.set",
        "server.auth.users.list", "server.shunt.show", "server.shunt.outbound.add",
        "server.shunt.rule.add", "server.shunt.rule.delete", "server.shunt.apply",
        "server.shunt.clear", "server.doctor", "server.stats",
    )
    if not os.path.isfile(inst_kctl) and not (os.path.isdir(install) and os.access(install, os.R_OK)):
        return check("kctl.version", "unknown", "面板 / kctl 版本匹配",
                     "读不到安装目录 %s（权限/非 root）：判断不了 PCC 调用的 kctl.sh 是哪一份" % install,
                     ev, look("root 下跑一次体检", docs), why=why, docs=docs)
    if not os.path.isfile(inst_kctl):
        return check("kctl.version", "warn", "面板 / kctl 版本匹配",
                     "安装目录没有 kctl.sh（%s）：PCC 找不到它，会认为 hysteria2 内核不可用" % inst_kctl,
                     ev,
                     cmd("bash install.sh", "重跑安装脚本把 kctl.sh 装到安装目录",
                         "只补装 CLI 适配层/面板文件；不改任何现有节点配置"),
                     why=why, docs=docs)
    if inst_sha and self_sha and inst_sha == self_sha:
        if not panel:
            return check("kctl.version", "unknown", "面板 / kctl 版本匹配",
                         "kctl 与安装目录那份一致，但读不到面板 VERSION 文件：无法确认版本匹配",
                         ev, look("看 %s/VERSION 是否存在" % install, docs), why=why, docs=docs)
        return check("kctl.version", "ok", "面板 / kctl 版本匹配",
                     "面板 %s / kctl rev %d / 内核 %s；运行的就是安装目录那份" %
                     (panel, REV, core or "未知"), ev, {"kind": "none"}, why=why, docs=docs)
    # 两份不一样：读安装目录那份的 capabilities，列出它缺哪些能力（真正影响 PCC）
    out, err, rc = run(["bash", inst_kctl, "capabilities", "--json"], timeout=8)
    inst_caps = js(out, {})
    if not inst_caps:
        ev["install_capabilities_error"] = (err or out or "").strip()[:160] or "rc=%s" % rc
        return check("kctl.version", "warn", "面板 / kctl 版本匹配",
                     "运行中的 kctl 与安装目录那份不是同一个文件，而且读不出安装目录那份的能力清单"
                     "（rc=%s）：PCC 可能调到一个旧版本" % rc, ev,
                     look("对比两份文件：sha256sum %s %s" % (self_path, inst_kctl), docs),
                     why=why, docs=docs)
    inst_cmds = ((inst_caps.get("data") or {}).get("commands") or {})
    missing = [k for k in EXPECTED
               if not bool(((inst_cmds.get(k) or {}).get("supported")))]
    ev["install_missing_capabilities"] = missing
    if missing:
        return check("kctl.version", "warn", "面板 / kctl 版本匹配",
                     "安装目录的 kctl.sh 是旧版：缺 %d 项能力（%s%s）。PCC 调用的是安装目录那份，"
                     "相关按钮会变灰/不可用" % (
                         len(missing), "、".join(missing[:6]), "…" if len(missing) > 6 else ""),
                     ev,
                     cmd("bash install.sh", "重跑安装脚本，把新 kctl.sh 装到安装目录",
                         "只更新 CLI 适配层/面板文件；不动 /etc/hysteria 里的节点与证书"),
                     why=why, docs=docs)
    return check("kctl.version", "ok", "面板 / kctl 版本匹配",
                 "两份 kctl.sh 内容不同，但安装目录那份的能力清单齐全（没有缺项）", ev,
                 {"kind": "none"}, why=why, docs=docs)


checks.append(ck_versions())


# ================================================================ 汇总
# 每项"为什么重要"与文档章节的兜底表：即使目标节点不存在/读不到，也要给一句人话 + 去哪看，
# 不能让 unknown 项留空（用户要的是"为什么 + 怎么修"，不是一串 id）。
CHECK_META = {
    "service.running": ("节点进程由 systemd 托管；单元没在跑，客户端就一定连不上。",
                        "FEATURES.zh.md §3.17 多节点"),
    "port.listening": ("监听端口是客户端拨号的入口；端口没在听，握手 100% 失败。",
                       "FEATURES.zh.md §3.1 监听端口"),
    "firewall.first_port": ("云主机默认只开很少的端口；没放行的话包在主机门口就被丢了。",
                            "FEATURES.zh.md §3.2.1 端口跳跃 × 防火墙"),
    "firewall.range_hint": ("端口跳跃会让客户端换端口；云安全组不认内核 REDIRECT，只认它自己放行的范围。",
                            "FEATURES.zh.md §3.2.1 端口跳跃 × 防火墙"),
    "cert.mode": ("copy 副本不跟随续期，link 才跟随；续期后不重拷客户端会看到过期证书。",
                  "FEATURES.zh.md §3.5.1 证书直引 vs 复制"),
    "cert.readable": ("hysteria 以服务用户身份运行；它读不到的证书等于没有证书。",
                      "FEATURES.zh.md §3.5 SNI 与证书"),
    "ech.config": ("ECH 加密 SNI；客户端要拿 configList 才能用，服务端 pem 里没有就等于没发布。",
                   "FEATURES.zh.md §3.4 ECH"),
    "obfs": ("obfs 靠 type + password 一起工作；缺一个就握不上手。",
             "FEATURES.zh.md §3.3 obfs / salamander"),
    "hop.conflict": ("跳跃靠整段端口；区间被别人占着或与别的节点重叠，等于随机丢包。",
                     "FEATURES.zh.md §3.2 端口跳跃"),
    "ipv6.quic": ("多 IPv6 机器上回包源地址可能不一致，QUIC 会握手超时（这是 OS 路由行为）。",
                  "FEATURES.zh.md §3.1.1 QUIC 源地址问题"),
    "relay.state": ("中继是「本地端口 → 服务端内网」；映射写了不 apply、或中继客户端没跑，转发就不生效。",
                    "FEATURES.zh.md §3.15 relay_*"),
    "auth.users": ("认证是入口的钥匙；没有有效凭据，客户端连上也会被拒。",
                   "FEATURES.zh.md §3.27 按用户分流"),
    "disk.space": ("证书续期、ECH 密钥、日志都要落盘；分区满了写失败会让节点起不来。",
                   "FEATURES.zh.md §3.28 一键体检"),
    "kctl.version": ("PCC 调用的是安装目录里的 kctl.sh；它比面板/文档旧时 PCC 会缺能力、判定口径也会漂。",
                     "FEATURES.zh.md §3.28 一键体检"),
}
for _c in checks:
    _wm = CHECK_META.get(_c.get("id")) or ("", "FEATURES.zh.md §3.28 一键体检")
    if not _c.get("why"):
        _c["why"] = _wm[0]
    if not _c.get("docs"):
        _c["docs"] = _wm[1]

summary = {"ok": 0, "warn": 0, "error": 0, "unknown": 0}
for c in checks:
    summary[c["level"]] = summary.get(c["level"], 0) + 1

# 每个节点一盏健康灯（PCC 的节点行直接用它，避免两处口径不一致）：
#   error = 有 error 级检查项（服务/端口/证书/首端口）；warn = 只有 warn；ok = 都没问题
#   注意：这盏灯只反映**服务侧可读的事实**，不是"体检全过"。
node_health = []
for n in nodes:
    nm = str(n.get("name"))
    level = "ok"
    reasons = []
    if not n.get("active"):
        # 与 service.running 同一口径：停着但 enabled（开机自启）是黄标，不是红标
        if str(n.get("enabled") or "") in ("enabled", "enabled-runtime"):
            level = "warn"
            reasons.append("service.stopped_but_enabled")
        else:
            level = "error"
            reasons.append("service.not_running")
    nfw = n.get("firewall") or {}
    if nfw.get("first_port_open") is False and str(nfw.get("backend") or "") not in ("", "none"):
        level = "error"
        reasons.append("firewall.first_port")
    if str(n.get("cert_mode")) == "missing" or n.get("cert_source_missing"):
        level = "error"
        reasons.append("cert.missing")
    if n.get("cert_stale") is True or n.get("cert_readable_by_service") is False \
            or n.get("cert_key_readable_by_service") is False:
        if level != "error":
            level = "warn"
        reasons.append("cert.stale_or_unreadable")
    if (n.get("ech") or {}).get("enabled") and (n.get("ech") or {}).get("parse_ok") is False:
        if level != "error":
            level = "warn"
        reasons.append("ech.parse")
    node_health.append({"name": nm, "level": level, "unit": str(n.get("unit") or ""),
                        "active": bool(n.get("active")), "state": str(n.get("state") or ""),
                        "enabled": str(n.get("enabled") or ""), "reasons": reasons})

print(json.dumps({
    "role": "server",
    "version": {"core": HYST_VER or "unknown", "panel": PANEL_VER or "unknown",
                "kctl": REV},
    "scope": {"mode": scope_mode, "node": target_name, "nodes": names,
              "other_nodes": others, "note": scope_note},
    "summary": summary,
    "checks": checks,
    "nodes": node_health,
    "timing": {"read_only": True, "network": False,
               "note": "每项子进程都带 timeout（systemctl/ss/openssl/写盘检查）；一次调用读全，PCC 只发一次请求"},
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ node export (只读)
# 单节点导出：从**节点 yaml + 本机证书/指纹/obfs/ECH** 生成四类客户端配置片段 + 分享链接。
#
# 设计约束（与全项目一致）：
#   * **纯只读**：不写文件、不重启、不改任何配置、不需要 root；
#   * 事实来源只有三处：节点 yaml（listen/tls/auth/obfs/ech/bandwidth）、证书文件（SAN + DER 指纹）、
#     ECH pem（ECH CONFIGS 块）。sni / insecure / pinSHA256 的判定口径与面板 node_export_client 一致
#     （sni 必须等于证书 SAN，否则 quic-go 服务端 TLS 校验直接 CRYPTO_ERROR 0x150）；
#   * 凭据默认**脱敏**（auth/obfs 只给前缀 + …，--reveal 才给完整）；但分享链接例外：
#     用户明确要"能直接用的链接"，链接里必须有完整凭据 → 结果里 warnings 明确标注含凭据；
#   * ECH 闸门：节点开了 ECH 时，只有**能把 tls.ech 带走**的客户端才给配置。
#     实测（v2.12.3 / mihomo 1.19.32 / sing-box 1.14.7 / xray 26.3.27，真机差分测试见
#     docs/ECH-GATE.md）：四家都支持；xray 的字段是 tlsSettings.echConfigList。
_kctl_export_default_host() {  # $1=install_dir $2=name → 默认对外地址（**不含端口**）
  local install="$1" name="$2" f raw="" h=""
  # 1) 面板导出过的 share.txt / client.yaml 里的地址最可信（它知道本机对外该用哪个 v6）
  for f in "$install/nodes/$name/share.txt" "$install/nodes/$name/client.yaml"; do
    [[ -f "$f" ]] || continue
    # 链接形态：hysteria2://<auth>@<host[:port]>?...#tag → 取 @ 与 ?/# 之间
    raw="$(sed -n 's|^hysteria2://[^@]*@\([^/?#]*\).*|\1|p' "$f" 2>/dev/null | head -1)"
    [[ -n "$raw" ]] && break
    # 客户端 yaml 形态：server: <host>:<port|起-止>
    raw="$(sed -n 's/^server: *\(.*\)$/\1/p' "$f" 2>/dev/null | head -1 | tr -d '"'"'"' ')"
    [[ -n "$raw" ]] && break
  done
  if [[ -n "$raw" ]]; then
    # 去端口（bracket-aware：裸 v6 有多个冒号，不能按第一个冒号切）
    case "$raw" in
      \[*\]:*) h="${raw%%]*}"; h="${h#[}" ;;   # [v6]:port / [v6]:起-止
      \[*\])   h="${raw#[}"; h="${h%]}" ;;      # [v6]
      *:*:*)     h="$raw" ;;                     # 裸 v6（例如 2001:db8::1）
      *:*)       h="${raw%%:*}" ;;               # host:port
      *)         h="$raw" ;;
    esac
    h="${h%.}"                       # 去掉 FQDN 末尾的点
    [[ -n "$h" ]] && { printf '%s' "$h"; return 0; }
  fi
  # 2) 内核实际选中的出口源地址（不联网、不查外网 API）
  h="$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)"
  [[ -n "$h" ]] && { printf '%s' "$h"; return 0; }
  # 3) 兜底 hostname -I 第一个非回环地址
  h="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^$' | head -1)"
  printf '%s' "${h:-127.0.0.1}"
}

_kctl_cmd_node_export() {
  local name="" fmt="all" host="" reveal=0 user=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --format) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--format 缺少取值" "null" 2; }; fmt="$2"; shift 2 ;;
      --host)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--host 缺少取值" "null" 2; }; host="$2"; shift 2 ;;
      --user)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--user 缺少取值" "null" 2; }; user="$2"; shift 2 ;;
      --reveal) reveal=1; shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1 (支持 --name N --format <hysteria|mihomo|sing-box|xray|share-url|all> --host H --user U --reveal)" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  if [[ -n "$user" ]]; then
    # 用户名来自节点 auth.userpass 的 key；构成客户端的 "用户:口令"，不能含冒号/空白
    printf '%s' "$user" | grep -Eq '^[^:[:space:]]{1,64}$' \
      || { _json_fail INVALID_ARGUMENT "--user 非法: '$user'（要求 ≤64 字符且不含冒号/空白）" "null" 2; return 2; }
  fi
  case "$fmt" in
    hysteria|mihomo|sing-box|xray|share-url|all) ;;
    *) _json_fail INVALID_ARGUMENT "--format 只支持 hysteria|mihomo|sing-box|xray|share-url|all（收到 '$fmt'）" "null" 2; return 2 ;;
  esac
  if [[ -n "$host" ]]; then
    # 只接受 IP / 域名（不含空格、不含 scheme）；v6 由 python 侧补方括号
    # 只接受纯 IP/域名（可带 v6 方括号）；用 grep -E 而不是 [[ =~ ]]：后者的 [] 转义在各 bash 版本里不一致
    printf '%s' "$host" | grep -Eq '^[A-Za-z0-9._:][A-Za-z0-9._:[:space:]-]*$|^\[[0-9A-Fa-f:.]+\]$' \
      || { _json_fail INVALID_ARGUMENT "--host 非法（要求纯 IP/域名）: '$host'" "null" 2; return 2; }
  fi

  local f; f="$(_kctl_node_yaml "$name")"
  if [[ ! -f "$f" ]]; then
    _json_fail NOT_FOUND "节点不存在: $f（server nodes 可以看现有节点名）" "null" 4
    return 4
  fi

  local etc install defhost
  etc="$(_kctl_etc_dir)"; install="$(_kctl_install_dir)"
  defhost="$(_kctl_export_default_host "$install" "$name")"

  # ---- auth 事实：只从面板 node_auth_detail()（机器入口 __auth_creds）取，kctl 不解析 yaml ----
  local authjson arc atype chosen ausers
  authjson="$(_kctl_node_auth_json "$name" "$user")"; arc=$?
  case "$arc" in
    0) ;;
    7) _json_fail MISSING_DEPENDENCY "缺少依赖: ${_KCTL_AUTH_ERR:-hy2-panel-b.sh}（节点 auth 的唯一实现在面板 node_auth_detail；export 不再自己解析 YAML）" "null" 7; return 7 ;;
    4) _json_fail NOT_FOUND "节点不存在: $f（server nodes 可以看现有节点名）" "null" 4; return 4 ;;
    *) _json_fail INVALID_ARGUMENT "${_KCTL_AUTH_ERR:-读取节点 auth 失败}" "null" 2; return 2 ;;
  esac
  atype="$(_json_field "$authjson" type)"
  ausers="$(_json_field "$authjson" users)"
  [[ -n "$atype" ]] || atype="password"
  [[ -n "$ausers" ]] || ausers="[]"
  if [[ "$atype" == "userpass" ]]; then
    if [[ -z "$user" ]]; then
      # 多用户节点但不指定用户：四种格式都渲染不出 auth —— 明确告诉调用方去选用户，
      # 只列名字（口令一个都不给），并给出面板里看口令的路径 1→1→6。
      _json_fail NEED_USER \
        "该节点是多用户认证（auth.type=userpass），请指定 --user <用户名>；或到面板 1→1→6 查看口令" \
        "$(python3 - "$name" "$ausers" <<'PY'
import json, sys
name, raw = sys.argv[1], sys.argv[2]
try:
    users = [str(u) for u in (json.loads(raw) or [])]
except Exception:
    users = []
print(json.dumps({
    "name": name, "auth_type": "userpass", "needs_user": True,
    "users": users, "user_count": len(users),
    "hint": "该节点是多用户认证，请指定 --user <用户名>；或到面板 1→1→6 查看口令",
    "panel_path": "1→1→6",
    "example": "kctl.sh server node export --name %s --user %s --reveal"
               % (name, users[0] if users else "<用户名>"),
}, ensure_ascii=False))
PY
)" 2
      return 2
    fi
    chosen="$(_json_field "$authjson" user)"
    if [[ -z "$chosen" ]]; then
      _json_fail USER_NOT_FOUND "该节点没有用户 '$user'（auth.userpass 里只有列表里这些）" \
        "$(python3 - "$name" "$user" "$ausers" <<'PY'
import json, sys
name, user, raw = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    users = [str(u) for u in (json.loads(raw) or [])]
except Exception:
    users = []
print(json.dumps({"name": name, "auth_type": "userpass", "needs_user": True,
                  "requested_user": user, "users": users, "user_count": len(users),
                  "hint": "用户名区分大小写；现有用户见 users[]"}, ensure_ascii=False))
PY
)" 4
      return 4
    fi
  elif [[ -n "$user" ]]; then
    # 单口令节点也接受 --user（面板菜单会统一问），但只有该用户真的是 userpass 用户才有意义
    _json_fail INVALID_ARGUMENT "该节点是单口令认证（auth.type=$atype），不支持 --user；去掉 --user 直接导出" "null" 2
    return 2
  fi

  _kctl_emit "$(python3 - "$etc" "$f" "$name" "$fmt" "$host" "$reveal" "$defhost" "$install" "$authjson" <<'PY'
import base64, hashlib, json, os, re, subprocess, sys, urllib.parse

etc, nodefile, name, fmt, host_override, reveal_s, pubhost, install, authraw = sys.argv[1:10]
reveal = reveal_s == "1"
try:
    AUTH = json.loads(authraw or "{}")
except Exception:
    AUTH = {}

HOP_INTERVAL = "30s"
MIHOMO_HOP_INTERVAL = 10
CERT_TRUST_ISSUERS = r"Let.?s Encrypt|ZeroSSL|Sectigo|Google Trust|DigiCert|GlobalSign|R[0-9]{2,}"

# ------------------------------------------------------------------ 只读探测
def run(cmd, text=True):
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=8)
        if text:
            return r.stdout.decode("utf-8", "replace").strip()
        return r.stdout
    except Exception:
        return "" if text else b""

def read(p):
    try:
        return open(p, encoding="utf-8", errors="replace").read()
    except Exception:
        return ""

def der_sha256(p):
    raw = run(["openssl", "x509", "-in", p, "-outform", "der"], text=False)
    if not raw:
        return ""
    h = hashlib.sha256(raw).hexdigest()
    # openssl 失败时 stdout 也为空 → 空 DER 的哈希要当"没有"
    if h == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855":
        return ""
    return h

def cert_domain(p):
    if not p or not os.path.isfile(p):
        return ""
    out = run(["openssl", "x509", "-in", p, "-noout", "-ext", "subjectAltName"])
    for part in out.replace("\n", ",").split(","):
        part = part.strip()
        if part.startswith("DNS:"):
            v = part[4:].strip().lower()
            if v and "*" not in v:
                return v
    out = run(["openssl", "x509", "-in", p, "-noout", "-subject"])
    m = re.search(r"CN\s*=\s*([^,/]+)", out)
    if m:
        return m.group(1).strip().lower()
    return ""

def cert_trusted(p):
    if not p or not os.path.isfile(p):
        return False
    out = run(["openssl", "x509", "-in", p, "-noout", "-issuer"])
    return bool(re.search(CERT_TRUST_ISSUERS, out, re.I))

def ech_config_detail(b64):
    """解析 ECHConfigList(单条) → {version, config_id, kem_id, public_name}；失败 None。只读展示用。"""
    try:
        raw = base64.b64decode(b64 + "=" * (-len(b64) % 4))
        if len(raw) < 4:
            return None
        total = int.from_bytes(raw[0:2], "big")
        body = raw[2:2 + total]
        ver = int.from_bytes(body[0:2], "big")
        clen = int.from_bytes(body[2:4], "big")
        c = body[4:4 + clen]
        i = 1
        config_id = c[0]
        kem_id = int.from_bytes(c[i:i + 2], "big"); i += 2
        pk_len = int.from_bytes(c[i:i + 2], "big"); i += 2 + pk_len
        cs_len = int.from_bytes(c[i:i + 2], "big"); i += 2 + cs_len
        i += 1
        pn_len = c[i]; i += 1
        return {"version": "0x%04x" % ver, "config_id": config_id,
                "kem_id": "0x%04x" % kem_id,
                "public_name": c[i:i + pn_len].decode("ascii", "replace")}
    except Exception:
        return None

# ------------------------------------------------------------------ 节点 yaml 事实
text = read(nodefile)
lines = text.splitlines()

def top_block(key):
    """顶层 key 下的缩进子行（不含空行/注释）。"""
    out, on = [], False
    for raw in lines:
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if not raw.startswith((" ", "\t")):
            on = (raw.split(":", 1)[0].strip() == key)
            continue
        if on:
            out.append(raw)
    return out

def block_get(block, key):
    for raw in block:
        s = raw.strip()
        if s.startswith(key + ":"):
            return s.split(":", 1)[1].strip().strip('"').strip("'")
    return ""

listen = ""
for raw in lines:
    if raw.startswith("listen:"):
        listen = raw.split(":", 1)[1].strip().strip('"').strip("'")
        break

tls_block = top_block("tls")
cert = block_get(tls_block, "cert")
keyp = block_get(tls_block, "key")
# ---- auth 事实: **只**来自面板 node_auth_detail()（bash 侧 __auth_creds 取回）----
#   本文件不再解析 yaml 的 auth 段：以前这里另写了一份"只认 auth.password"的解析，
#   与 server nodes 的解析各自漂移，userpass 节点就渲染出 auth: ""。
auth_type = str(AUTH.get("type") or "password")
auth_users = [str(u) for u in (AUTH.get("users") or [])]
auth_user = str(AUTH.get("user") or "")
auth_pw = ""
auth_cred = ""
if auth_type == "userpass":
    # userpass 节点: 客户端 auth = "用户名:口令"（hysteria/mihomo/sing-box/xray 同一口径）
    auth_pw = str(AUTH.get("user_password") or "")
    auth_cred = ("%s:%s" % (auth_user, auth_pw)) if (auth_user and auth_pw) else ""
else:
    auth_pw = str(AUTH.get("password") or "")
    auth_cred = auth_pw
obfs_block = top_block("obfs")
obfs_type = block_get(obfs_block, "type")
obfs_pw = block_get(obfs_block, "password") if obfs_type == "salamander" else ""
ech_block = top_block("ech")
ech_path = block_get(ech_block, "keyPath")
bw_block = top_block("bandwidth")
bw_up_raw = block_get(bw_block, "up")
bw_down_raw = block_get(bw_block, "down")
bw_ignore = block_get(bw_block, "ignoreClientBandwidth")
masq = ""
m = re.search(r"url:\s*https?://([^/\s]+)", text)
if m:
    masq = m.group(1)

# ---- 端口 / 跳跃 ----
lp = re.search(r":(\d+)(?:-(\d+))?$", listen)
first_port = int(lp.group(1)) if lp else 0
last_port = int(lp.group(2)) if (lp and lp.group(2)) else first_port
is_hop = bool(lp and lp.group(2))
port_spec = ("%d-%d" % (first_port, last_port)) if is_hop else str(first_port)

# ---- 证书事实（sni / insecure / pin）----
sni = cert_domain(cert)
if not sni:
    sni = masq
pin = der_sha256(cert) if cert else ""
trusted = cert_trusted(cert)
insecure = not trusted
# sni 优先级与面板 node_export_client 一致: 证书 SAN > masquerade 域名

# ---- ECH 事实 ----
ech_b64 = ""
ech_detail = None
ech_note = ""
if ech_path:
    pem = read(ech_path)
    mm = re.search(r"BEGIN ECH CONFIGS-----?(.*?)-----END ECH CONFIGS", pem, re.S)
    if mm:
        ech_b64 = "".join(mm.group(1).split())
        ech_detail = ech_config_detail(ech_b64)
    else:
        ech_note = "节点写了 ech.keyPath 但 pem 里没有 ECH CONFIGS 块（配置不完整）"
ech_enabled = bool(ech_path)

# ---- 带宽（与面板同口径: 服务端 up/down 对偶给客户端 down/up）----
def bw_num(v):
    m = re.match(r"\s*([0-9.]+)", v or "")
    return m.group(1) if m else ""

cli_up = bw_num(bw_down_raw)      # server.down → client.up
cli_down = bw_num(bw_up_raw)      # server.up   → client.down

# ------------------------------------------------------------------ 对外地址
host = (host_override or pubhost or "").strip()
if not host:
    import urllib.request
    for _u in ("https://api.ipify.org", "https://api64.ipify.org"):
        try:
            host = urllib.request.urlopen(_u, timeout=5).read().decode().strip(); break
        except Exception:
            pass
    host = host or "127.0.0.1"
if host.startswith("[") and host.endswith("]"):
    host = host[1:-1]
is_v6 = ":" in host
host_disp = ("[%s]" % host) if is_v6 else host

# ------------------------------------------------------------------ 凭据脱敏
def mask(v, keep=6):
    if not v:
        return ""
    if reveal:
        return v
    return v[:keep] + "…"

# userpass 节点: auth 是 "用户名:口令"。用户名不是秘密（server auth users list 本来就列名），
# 只把**口令**按 --reveal 脱敏（前 3 位 + …），用户名保持可读——不然用户不知道这份配置是谁的。
AUTH_USER_MASK_KEEP = 3
if auth_type == "userpass":
    auth_disp = ("%s:%s" % (auth_user, mask(auth_pw, AUTH_USER_MASK_KEEP))) if auth_pw else ""
else:
    auth_disp = mask(auth_pw)
obfs_disp = mask(obfs_pw)

warnings = []
if auth_type == "userpass":
    if auth_pw:
        warnings.append(
            "该节点是多用户认证（auth.userpass）：本次导出的是用户 %s，客户端 auth 必须写成 "
            "\"用户名:口令\" 的形态；口令%s"
            % (auth_user,
               "已完整给出（--reveal）" if reveal
               else "已脱敏（只留前 %d 位，要能直接跑请重新加 --reveal）" % AUTH_USER_MASK_KEEP))
        others = [u for u in auth_users if u != auth_user]
        if others:
            warnings.append("同一节点的其它用户（口令各不相同，别混用）：%s" % "、".join(others))
    else:
        warnings.append("节点是多用户认证（auth.userpass），但没取到所选用户的口令："
                        "先 `server auth users list --name %s` 核对用户名，或节点 yaml 被改坏了" % name)
else:
    if auth_pw:
        warnings.append("该节点的授权密码在配置里%s；要能直接用的完整配置请加 --reveal"
                        % ("已完整给出（--reveal）" if reveal else "已脱敏（只显示前缀）"))
    else:
        warnings.append("节点 yaml 里没有 auth.password（被手工改坏了？）：导出的配置连不上，先修节点")
# userpass 节点默认（未 --reveal）**不给分享链接**：链接里必须含完整「用户名:口令」，
# 半脱敏的链接只会让人复制出一个连不上的地址。单口令节点的既有行为（链接始终完整 + 警告）不变。
MASK_SHARE_FOR_USERPASS = (auth_type == "userpass" and not reveal)
if MASK_SHARE_FOR_USERPASS:
    warnings.append("分享链接本次没生成：userpass 的 hysteria2:// 链接必须带完整「用户名:口令」，"
                    "而口令默认脱敏；要可直接导入的链接请加 --reveal（单口令节点的链接行为不变）")
else:
    warnings.append("分享链接（hysteria2://）里含**完整**授权密码与 obfs 密码，请勿公开发布")
if is_hop:
    warnings.append("节点开了端口跳跃（%s）：分享链接用 mport=%s，mihomo 用 ports，sing-box 用 "
                    "server_ports，xray 用 finalmask.quicParams.udpHop{ports,interval}；"
                    "客户端需每 30s 换端口才有抗封锁效果" % (port_spec, port_spec))
if insecure:
    warnings.append("证书不是公共 CA 签发（自签/未知签发者）：客户端必须 insecure=true，已附 pinSHA256 供校验")
if ech_enabled:
    warnings.append("节点已启用 ECH：只有能带 tls.ech 的客户端才能真正隐藏 SNI。实测 v2.12.3 / mihomo 1.19.32 / "
                    "sing-box 1.14.7 都支持；不支持 tls.ech 的客户端仍能连上，但 SNI 明文暴露（ECH 不是访问控制）")
if ech_note:
    warnings.append(ech_note)

# ------------------------------------------------------------------ hysteria 原生 yaml
def hysteria_yaml():
    L = []
    L.append("# Hysteria 2 原生客户端配置 — 节点 %s（kctl server node export 生成）" % name)
    L.append("# 用法: 存成 client.yaml, 然后 `hysteria client -c client.yaml`")
    if not reveal and auth_pw:
        L.append("# 注意: auth 已脱敏（只显示前缀），要能直接跑请重新用 --reveal 导出")
    L.append("server: %s:%s" % (host_disp, port_spec))
    L.append("auth: \"%s\"" % auth_disp)
    L.append("tls:")
    L.append("  sni: %s" % (sni or host))
    L.append("  insecure: %s" % ("true" if insecure else "false"))
    if insecure and pin:
        L.append("  pinSHA256: %s" % pin)
    if ech_b64:
        L.append("  ech: %s" % ech_b64)
        L.append("  # 上面这行是 ECH CONFIGS 的 base64（hysteria 的 tls.ech 收 base64 字符串；")
        L.append("  # 也接受 pem 文件路径，但 base64 更省事。ECHKeys 里的私钥只留在服务端）")
    if obfs_pw:
        L.append("obfs:")
        L.append("  type: salamander")
        L.append("  salamander:")
        L.append("    password: \"%s\"" % obfs_disp)
    if is_hop:
        L.append("transport:")
        L.append("  udp:")
        L.append("    hopInterval: %s" % HOP_INTERVAL)
    L.append("socks5:")
    L.append("  listen: 127.0.0.1:1080")
    L.append("http:")
    L.append("  listen: 127.0.0.1:8080")
    return "\n".join(L) + "\n"

# ------------------------------------------------------------------ mihomo 片段
def mihomo_yaml():
    L = ["# mihomo(Clash.Meta) proxies 片段 — 节点 %s" % name, "proxies:", "  - name: %s" % name,
         "    type: hysteria2",
         "    server: %s" % host_disp,
         "    port: %d" % first_port,
         "    password: \"%s\"" % auth_disp,
         "    sni: %s" % (sni or host),
         "    skip-cert-verify: %s" % ("true" if insecure else "false")]
    if insecure and pin:
        L.append("    fingerprint: %s" % pin)
    if obfs_pw:
        L.append("    obfs: salamander")
        L.append("    obfs-password: \"%s\"" % obfs_disp)
    if is_hop:
        L.append("    ports: %s" % port_spec)
        L.append("    hop-interval: %d" % MIHOMO_HOP_INTERVAL)
    if cli_up and cli_down:
        L.append("    up: \"%s Mbps\"" % cli_up)
        L.append("    down: \"%s Mbps\"" % cli_down)
    if ech_b64:
        L.append("    ech-opts:")
        L.append("      enable: true")
        L.append("      config: \"%s\"" % ech_b64)
    L.append("    alpn:")
    L.append("      - h3")
    return "\n".join(L) + "\n"

# ------------------------------------------------------------------ sing-box 片段
def singbox_json():
    ob = {"type": "hysteria2", "tag": name, "server": host, "server_port": first_port,
          "password": auth_disp}
    if is_hop:
        # sing-box 的端口跳跃: server_ports 用**冒号**（"59860:59875"；用连字符会
        # FATAL bad port range），实测还必须一起给 hop_interval 才稳定连上
        ob["server_ports"] = ["%d:%d" % (first_port, last_port)]
        ob["hop_interval"] = 30
    if cli_up:
        try:
            ob["up_mbps"] = int(float(cli_up))
        except Exception:
            pass
    if cli_down:
        try:
            ob["down_mbps"] = int(float(cli_down))
        except Exception:
            pass
    if obfs_pw:
        ob["obfs"] = {"type": "salamander", "password": obfs_disp}
    tls = {"enabled": True, "server_name": sni or host, "insecure": bool(insecure),
           "alpn": ["h3"]}
    if insecure and pin:
        # sing-box 没有 pinSHA256 字段；用 certificate_public_key_sha256 只能校验证书公钥，
        # 这里给官方支持的口径：insecure + 提示
        tls["insecure"] = True
    if ech_b64:
        tls["ech"] = {"enabled": True,
                      "config": "-----BEGIN ECH CONFIGS-----\n%s\n-----END ECH CONFIGS-----\n" % ech_b64}
    ob["tls"] = tls
    return json.dumps({"outbounds": [ob]}, ensure_ascii=False, indent=2) + "\n"

# ------------------------------------------------------------------ xray 客户端配置
#
# ★ 下面每个字段名都是 **client-b 上真 xray 26.3.27 实测**出来的，不是照抄文档
#   （早前把 xray 判成"不支持 HY2"，就是把协议名写成了 hysteria2 得出的假结论）。
#   docs/XRAY-HY2-EXPORT.md 里有逐条证据（谁生效、谁被静默丢弃、谁会让实例起不来）：
#
#   1) 协议名是 "hysteria"（**不是** hysteria2 —— 写成 hysteria2 才是
#      `unknown config id: hysteria2`）。settings 只放 version/address/port；
#      **auth 只认 streamSettings.hysteriaSettings.auth**：只写 settings.auth 时
#      握手报 `auth failed`（实测 G 变体），所以两处都不能放错。
#   2) 传输：26.3.27 **只认 streamSettings.network="hysteria"**。
#      只写 method → 退回 TCP，日志 `dialing to tcp:198.51.100.10:59860` →
#      `connection refused`（那是 UDP 端口）。network+method 双写与只写 network
#      等价、无副作用；新版（main）反过来只认 method —— 所以两个都写。
#   3) 带宽：真正生效的是 finalmask.quicParams.brutalUp/brutalDown，值是**带单位的字符串**
#      （"50mbps"）。裸数字 "50" 被当 50 字节/秒 → 整份配置拒收：
#      `BrutalUp must be at least 65536 bytes per second`；写 "bogus" →
#      `strconv.ParseFloat: parsing "": invalid syntax`。会报错 ⇒ 这两个键确实被读。
#      对照：hysteriaSettings.up/down **只打一行 warning**、`run -test` 仍 rc=0 ——
#      所以"`-test` 通过"完全不能证明带宽被采纳（本仓库吃过这个亏）。
#   4) 端口跳跃：26.3.27 的位置是 finalmask.quicParams.udpHop={ports,interval}，
#      interval 是**数字秒**且 ≥5（写 1 → `Interval must be at least 5`）。
#      **漏写 interval 不报错**，但客户端一拨号就 panic：
#      udphop.hopLoop → `panic: non-positive interval for NewTicker` ——
#      等于整个 xray 实例起不来，而 `-test` 依然 rc=0。这条是实测踩出来的坑。
#      新版文档里的 `finalmask.udp:[{type:"udphop"}]` 在 26.3.27 **不存在**：
#      整份配置拒收 `failed to build mask with type udphop > unknown config id: udphop`
#      （同一个 "unknown config id" 句式，但这次是真的没有）。所以这里只发 quicParams
#      形态：老版本真生效，新版本最坏是"不跳端口但能连"，不会像 mask 形态那样把配置打到起不来。
#   5) 混淆：节点开 salamander 时客户端必须带
#      finalmask.udp=[{type:"salamander",settings:{password}}]（全小写 finalmask，
#      写 finalMask 不报错也不生效=静默失效）；不带就握手失败。
#   6) ECH：tlsSettings.echConfigList，值是 std base64 的 ECHConfigList
#      （就是节点 ech pem 里 ECH CONFIGS 块那串）。26.3.27 真的会用它：
#      填 "AAAA" → 握手 `CRYPTO_ERROR 0x150 (local): tls: malformed ECHConfigList`；
#      填真值 → 204。所以 ECH 闸门对 xray 也是 True。
#   7) 自签证书：allowInsecure 已被内核移除（`The feature "allowInsecure" has been removed
#      and migrated to "pinnedPeerCertSha256"`），钉扎键是 tlsSettings.pinnedPeerCertSha256，
#      类型是**字符串**（26.3.27 喂数组 → `cannot unmarshal array … of type string`），
#      值是叶子证书 DER 的 sha256 十六进制（实测钉真证书哈希 → 204）。
XRAY_BW_MIN_BPS = 65536          # brutalUp/brutalDown 的下限（字节/秒）= 0.5 Mbps
XRAY_HOP_INTERVAL = 30           # 秒；与 hysteria 原生 / mihomo hop-interval 同一口径

def xray_bandwidth(mbps):
    """<n> Mbps → xray 认的 "Nmbps" 字符串。低于内核下限就抬到 0.5Mbps。

    不抬的后果不是"这条带宽不生效"，而是**整份 xray 配置拒收**（实例起不来），
    所以宁可抬高 + 警告，也不能把 0.1Mbps 原样发下去。
    """
    try:
        v = float(mbps)
    except (TypeError, ValueError):
        return "", None
    if v <= 0:
        return "", None
    warn = None
    if v * 1024 * 1024 / 8 < XRAY_BW_MIN_BPS:
        warn = ("节点带宽 %s Mbps 低于 xray 的硬下限（brutalUp/brutalDown 必须 ≥65536 B/s ≈ 0.5Mbps，"
                "否则整份配置被拒收），xray 配置里已抬到 0.5 Mbps；其它客户端仍按原值" % mbps)
        v = 0.5
    return ("%g" % round(v, 3)) + "mbps", warn

def xray_json():
    ss = {
        # 两个都写：26.3.27 认 network，新版认 method（只写一个会在另一边退化）
        "network": "hysteria", "method": "hysteria",
        "security": "tls",
    }
    tls = {"serverName": sni or host, "alpn": ["h3"]}
    if insecure and pin:
        # allowInsecure 已被移除；自签/未知签发者只能钉扎（字符串，不是数组）
        tls["pinnedPeerCertSha256"] = pin
    if ech_b64:
        tls["echConfigList"] = ech_b64
    ss["tlsSettings"] = tls
    ss["hysteriaSettings"] = {"version": 2, "auth": auth_disp}
    fm = {}
    qp = {}
    up_txt, up_warn = xray_bandwidth(cli_up)       # client.up   = server.down
    dn_txt, dn_warn = xray_bandwidth(cli_down)     # client.down = server.up
    if up_warn:
        warnings.append(up_warn)
    if dn_warn and dn_warn != up_warn:
        warnings.append(dn_warn)
    if up_txt:
        qp["brutalUp"] = up_txt
    if dn_txt:
        qp["brutalDown"] = dn_txt
    if is_hop:
        # interval 是数字秒、必须 ≥5 —— 漏写会让客户端 panic（见上面第 4 条）
        qp["udpHop"] = {"ports": port_spec, "interval": XRAY_HOP_INTERVAL}
    if qp:
        fm["quicParams"] = qp
    if obfs_pw:
        # 全小写 finalmask.udp；节点开了 salamander 而客户端不带 = 握手一定失败
        fm["udp"] = [{"type": "salamander", "settings": {"password": obfs_disp}}]
    if fm:
        ss["finalmask"] = fm
    outbound = {
        "tag": "hy2-" + name,
        "protocol": "hysteria",
        "settings": {"version": 2, "address": host, "port": first_port},
        "streamSettings": ss,
    }
    # 完整可跑配置（xray 不接受"只有 outbound"的片段；其它格式给片段是因为能直接粘）
    cfg = {
        "log": {"loglevel": "warning"},
        "inbounds": [
            {"tag": "socks-in", "listen": "127.0.0.1", "port": 1080, "protocol": "socks",
             "settings": {"udp": True}},
            {"tag": "http-in", "listen": "127.0.0.1", "port": 8080, "protocol": "http"},
        ],
        "outbounds": [outbound, {"tag": "direct", "protocol": "freedom"}],
    }
    return json.dumps(cfg, ensure_ascii=False, indent=2) + "\n"

# ------------------------------------------------------------------ 分享链接（URI）
def share_uri():
    q = ["insecure=%d" % (1 if insecure else 0), "sni=%s" % urllib.parse.quote(sni or host, safe=""),
         "alpn=h3"]
    if obfs_pw:
        q.append("obfs=salamander")
        q.append("obfs-password=%s" % urllib.parse.quote(obfs_pw, safe=""))
    else:
        q.append("obfs=none")
    if cli_up and cli_down:
        q.append("upmbps=%s" % cli_up)
        q.append("downmbps=%s" % cli_down)
    if is_hop:
        q.append("mport=%s" % port_spec)
    if ech_b64:
        q.append("ech=%s" % urllib.parse.quote(ech_b64, safe=""))
    # userpass 节点的 auth 是 "用户名:口令"：':' 必须原样留在 userinfo 里（百分号编码后
    # 整个 auth 会落进 Username()，客户端拿到的仍是 "用户名:口令"，实测同一条链接可用）
    return "hysteria2://%s@%s:%d/?%s#%s" % (
        urllib.parse.quote(auth_cred, safe=":"), host_disp, first_port, "&".join(q),
        urllib.parse.quote(name, safe=""))

uri = share_uri() if (auth_cred and not MASK_SHARE_FOR_USERPASS) else ""

# ------------------------------------------------------------------ ECH 闸门
ECH_UNSUPPORTED_REASON = (
    "节点已启用 ECH：需要客户端提供 tls.ech 配置列表，而该客户端格式没有 ECH 字段；"
    "如要跨客户端使用请关闭 ECH 或改用自签+pin")
ECH_GATE_POLICY = (
    "ECH 闸门只对『能不能把 tls.ech 带走』生效，不是访问控制。实测：节点开 ECH 时，"
    "不带 ECH 的客户端**照样能连上**（服务端对 ECH 协商失败会回退到明文 SNI）——"
    "所以别把 ECH 当白名单。")
ech_support = {
    "hysteria": {"supported": True, "field": "tls.ech(base64)"},
    "mihomo": {"supported": True, "field": "ech-opts.config(base64)"},
    "sing-box": {"supported": True, "field": "tls.ech.config(ECH CONFIGS pem)"},
    # xray 26.3.27 实测：tlsSettings.echConfigList 是**真字段**、真的被用来握手
    # （填 "AAAA" → CRYPTO_ERROR 0x150 "tls: malformed ECHConfigList"；填真值 → 204）。
    # 「-test 通过」不算证据（未知字段也会 Configuration OK），上面的负向实验才算。
    "xray": {"supported": True, "field": "tlsSettings.echConfigList(base64)"},
}

def gate_for(client):
    """返回 (supported, reason)。ECH 关闭时不影响任何格式。"""
    if not ech_enabled:
        return True, ""
    ok = ech_support.get(client, {}).get("supported", False)
    if ok:
        return True, ""
    return False, ECH_UNSUPPORTED_REASON

# ------------------------------------------------------------------ 组装输出
formats = {}

def want(k):
    return fmt in ("all", k)

if want("hysteria"):
    ok, reason = gate_for("hysteria")
    formats["hysteria"] = {
        "supported": ok, "label": "hysteria 原生（官方客户端 / 支持 ECH 与端口跳跃）",
        "config": hysteria_yaml() if ok else None,
        "share_url": uri or None,
        "lang": "yaml", "download_name": "%s.hysteria.client.yaml" % name,
        "ech": {"supported": True, "embedded": bool(ech_b64),
                "field": "tls.ech", "value": ech_b64 or None},
        "credentials_masked": (not reveal) and bool(auth_cred),
        "reason": reason,
    }
if want("mihomo"):
    ok, reason = gate_for("mihomo")
    formats["mihomo"] = {
        "supported": ok, "label": "mihomo / Clash.Meta（proxies 片段）",
        "config": mihomo_yaml() if ok else None,
        "share_url": uri or None,
        "lang": "yaml", "download_name": "%s.mihomo.yaml" % name,
        "ech": {"supported": True, "embedded": bool(ech_b64),
                "field": "ech-opts.config", "value": ech_b64 or None},
        "credentials_masked": (not reveal) and bool(auth_cred),
        "reason": reason,
        "note": "mihomo 可以直接吃 hysteria2:// 链接（share_url），也可以粘贴上面的 proxies 片段",
    }
if want("sing-box"):
    ok, reason = gate_for("sing-box")
    formats["sing-box"] = {
        "supported": ok, "label": "sing-box（outbounds 片段）",
        "config": singbox_json() if ok else None,
        "share_url": None,
        "lang": "json", "download_name": "%s.singbox.json" % name,
        "ech": {"supported": True, "embedded": bool(ech_b64),
                "field": "tls.ech.config",
                "value": ("-----BEGIN ECH CONFIGS-----\n%s\n-----END ECH CONFIGS-----\n" % ech_b64) if ech_b64 else None},
        "credentials_masked": (not reveal) and bool(auth_cred),
        "reason": reason,
        "note": "sing-box 不认 hysteria2:// 链接（没有 share_url），只能用这段 JSON；"
                "tls.ech.config 必须是 PEM（base64 会报 invalid ECH configs pem）",
    }
if want("xray"):
    ok, reason = gate_for("xray")
    formats["xray"] = {
        "supported": ok, "label": "xray（≥26.x；协议名是 hysteria）",
        "config": xray_json() if ok else None,
        "share_url": None,
        "lang": "json", "download_name": "%s.xray.json" % name,
        "ech": {"supported": True, "embedded": bool(ech_b64),
                "field": "tlsSettings.echConfigList", "value": ech_b64 or None},
        "credentials_masked": (not reveal) and bool(auth_cred),
        "reason": reason,
        "min_version": "xray ≥26.3.27（client-b 真机实测通过；finalmask/hysteria 传输是 26.x 才有）",
        "contract": {
            "protocol": "hysteria",
            "settings": ["version", "address", "port"],
            "streamSettings.effective": "network",
            "streamSettings.method": "双写（新版认 method；26.3.27 只认 network）",
            "auth_field": "streamSettings.hysteriaSettings.auth",
            "bandwidth_field": "streamSettings.finalmask.quicParams.brutalUp/brutalDown（带单位字符串）",
            "hop_field": "streamSettings.finalmask.quicParams.udpHop{ports,interval(秒,≥5)}",
            "obfs_field": "streamSettings.finalmask.udp[0]{type:salamander,settings:{password}}",
            "ech_field": "streamSettings.tlsSettings.echConfigList",
            "pin_field": "streamSettings.tlsSettings.pinnedPeerCertSha256（字符串/hex，allowInsecure 已移除）",
        },
        "note": "给的是**整份**客户端配置（xray 没有片段形态）：outbounds[0] 就是本节点，"
                "落盘后 `xray run -c <file>` 直接用，SOCKS 127.0.0.1:1080 / HTTP 127.0.0.1:8080。"
                "两个坑：① `run -test` 通过**不代表**字段生效（未知/搬家的字段只打 warning 或"
                "被静默丢弃），带宽/端口跳跃/混淆都要看运行时行为；② 端口跳跃的 udpHop.interval "
                "漏写不会报配置错，但客户端拨号时直接 panic（整个实例起不来）。",
    }
if want("share-url"):
    formats["share_url"] = {
        "supported": bool(uri), "label": "分享链接（hysteria2:// URI，mihomo/Clash 可直接导入）",
        "config": None, "share_url": uri or None, "lang": "uri", "download_name": "",
        "ech": {"supported": True, "embedded": bool(ech_b64), "field": "ech=", "value": ech_b64 or None},
        "credentials_masked": False,
        "reason": "" if uri else (
            "口令已脱敏（默认）：userpass 的分享链接必须带完整「用户名:口令」，加 --reveal 再导出"
            if MASK_SHARE_FOR_USERPASS else
            "节点缺 auth 凭据（auth.password，或 userpass 节点的 --user 口令），生成不了链接"),
        "contains_credentials": True,
    }

doc = {
    "name": name,
    "file": nodefile,
    "host": host,
    "port": first_port,
    "port_spec": port_spec,
    "hop": {"enabled": is_hop, "range": port_spec if is_hop else "", "first_port": first_port,
            "last_port": last_port, "range_length": (last_port - first_port + 1) if is_hop else 1,
            "mihomo_field": "ports", "singbox_field": "server_ports", "uri_field": "mport",
            "xray_field": "finalmask.quicParams.udpHop.ports（+interval 秒，必填）"},
    "auth": {"auth_type": auth_type, "password_set": bool(auth_pw),
             "password_masked": auth_disp,
             "reveal": reveal, "needs_user": False,
             "user": auth_user or None,
             "user_count": len(auth_users) if auth_type == "userpass" else 0,
             "users": auth_users if auth_type == "userpass" else [],
             "credential_form": ("user:password" if auth_type == "userpass" else "password"),
             "source": "panel:node_auth_detail()"},
    "obfs": {"type": obfs_type or "none", "enabled": bool(obfs_type and obfs_type != "none"),
             "password_set": bool(obfs_pw), "password_masked": mask(obfs_pw)},
    "tls": {
        "sni": sni or host, "insecure": insecure, "cert_trusted": trusted,
        "pin_sha256": pin or None, "cert": cert or None, "key": keyp or None,
        "cert_mode": "public-ca" if trusted else ("selfsigned-or-unknown" if cert else "missing"),
        "ech": {
            "enabled": ech_enabled, "key_path": ech_path or None,
            "public_name": (ech_detail or {}).get("public_name", ""),
            "config_list": ech_b64 or None,
            "config_detail": ech_detail,
            "gate": {
                "active": ech_enabled,
                "policy": ECH_GATE_POLICY,
                "clients": ech_support,
                "unsupported_reason": ECH_UNSUPPORTED_REASON,
            },
        },
    },
    "bandwidth": {"up": bw_up_raw or None, "down": bw_down_raw or None,
                  "client_up": cli_up or None, "client_down": cli_down or None,
                  "ignore_client_bandwidth": (bw_ignore == "true")},
    "formats": formats,
    "warnings": warnings,
    "share_url": uri or None,
    "contains_credentials": True,
    "masked": not reveal,
    "notes": [
        "只读导出：没有写任何文件、没有重启服务。",
        "sni/insecure/pinSHA256 的口径与面板 node_export_client 一致（sni 取证书 SAN，"
        "不是 masquerade 域名——两者不一致时 quic-go 会 CRYPTO_ERROR 0x150）。",
    ],
}
print(json.dumps(doc, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ relay server set/show (写 relay-server.conf)
# 面板里"中继服务端"配置只活在一个文件里：$INSTALL_DIR/relay-server.conf
#   RS_ADDR / RS_AUTH / RS_SNI / RS_NODE    （panel relay_server_info 直接 source 它）
# PCC 向导第 1 步（服务端）一直空白，就是因为**没有任何 kctl 命令能写这个文件**，
# 而本版 relay list/show 又都是只读。这里补上写能力，并保持与面板同一份文件格式。
_kctl_relay_server_file() { printf '%s/relay-server.conf' "$(_kctl_install_dir)"; }

_kctl_cmd_relay_server_show() {
  local f; f="$(_kctl_relay_server_file)"
  _kctl_emit "$(python3 - "$f" "$(_kctl_install_dir)" "$(_kctl_etc_dir)" <<'PY'
import json, os, re, subprocess, sys

conf, install, etc = sys.argv[1:4]

def read(p):
    try:
        return open(p, encoding="utf-8", errors="replace").read()
    except Exception:
        return ""

def node_file(name):
    if not name:
        return ""
    return os.path.join(etc, "config.yaml" if name == "default" else "%s.yaml" % name)

vals = {}
present = os.path.isfile(conf)
if present:
    for line in read(conf).splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        vals[k.strip()] = v.strip().strip('"').strip("'")

addr = vals.get("RS_ADDR", "")
auth = vals.get("RS_AUTH", "")
sni = vals.get("RS_SNI", "")
node = vals.get("RS_NODE", "")

# 与面板 relay_server_info 一致的回退：文件缺项时回退到本机服务端 default 节点
fallback = {"used": False, "source": ""}
if not addr or not auth:
    cfg = read(os.path.join(etc, "config.yaml"))
    if cfg:
        fallback["used"] = True
        fallback["source"] = os.path.join(etc, "config.yaml")
        if not addr:
            m = re.search(r'^listen:\s*"?([^"\n]+)"?', cfg, re.M)
            if m:
                spec = m.group(1).strip()
                pm = re.search(r":(\d+)", spec)
                if pm:
                    addr = "127.0.0.1:" + pm.group(1)
        if not auth:
            m = re.search(r"^auth:\s*\n\s+password:\s*(.+)$", cfg, re.M)
            if m and not auth:
                auth = m.group(1).strip().strip('"')

# 关联节点（RS_NODE）的 obfs / ECH / 跳跃事实：中继渲染配置时要靠它抄对
assoc = {"node": node or None, "file": None, "obfs": {"enabled": False, "type": ""},
         "ech": {"enabled": False, "key_path": None, "config_list": None},
         "hop": {"enabled": False, "range": ""}}
nf = node_file(node)
if node and os.path.isfile(nf):
    t = read(nf)
    assoc["file"] = nf
    ob = re.search(r"^obfs:\s*\n\s+type:\s*(\S+)", t, re.M)
    if ob:
        assoc["obfs"] = {"enabled": True, "type": ob.group(1).strip().strip('"')}
    ep = re.search(r"^ech:\s*\n\s+keyPath:\s*(.+)$", t, re.M)
    if ep:
        p = ep.group(1).strip().strip('"')
        assoc["ech"] = {"enabled": True, "key_path": p, "config_list": None}
        pem = read(p)
        m = re.search(r"BEGIN ECH CONFIGS-----?(.*?)-----END ECH CONFIGS", pem, re.S)
        if m:
            assoc["ech"]["config_list"] = "".join(m.group(1).split())
    lm = re.search(r'^listen:\s*"?[^"\n]*?:(\d+)(?:-(\d+))"?\s*$', t, re.M)
    if lm and lm.group(2):
        assoc["hop"] = {"enabled": True, "range": "%s-%s" % (lm.group(1), lm.group(2))}

# 中继客户端配置 / 单元状态（只读）
cr = os.path.join(install, "client-relay.yaml")
unit = "hysteria-relayclient.service"

def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
        return r.stdout.strip()
    except Exception:
        return ""

print(json.dumps({
    "ok": True,
    "conf_file": conf,
    "present": present,
    "addr": addr,
    "sni": sni,
    "auth_set": bool(auth),
    "node": node or None,
    "fallback": fallback,
    "association": assoc,
    "client_config": {"file": cr, "present": os.path.isfile(cr)},
    "service": {"unit": unit, "active": run(["systemctl", "is-active", unit]) or "unknown",
                "enabled": run(["systemctl", "is-enabled", unit]) or "unknown"},
    "ready": bool(addr) and bool(auth),
    "pending_apply": True,
    "note": "改完 relay-server.conf 不会自动生效：要跑 server relay apply "
            "（或面板『客户端→9.中继管理→6 启动』）重新生成 client-relay.yaml 并重启单元。",
}, ensure_ascii=False))
PY
)" "ok"
}

_kctl_cmd_relay_server_set() {
  local addr="" auth="" sni="" from_node="" have_auth=0 have_sni=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --addr)      [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--addr 缺少取值" "null" 2; return 2; }; addr="$2"; shift 2 ;;
      --auth)      [[ $# -ge 2 ]] || { _json_fail INVALID_ARGUMENT "--auth 缺少取值" "null" 2; return 2; }; auth="$2"; have_auth=1; shift 2 ;;
      --sni)       [[ $# -ge 2 ]] || { _json_fail INVALID_ARGUMENT "--sni 缺少取值" "null" 2; return 2; }; sni="$2"; have_sni=1; shift 2 ;;
      --from-node) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--from-node 缺少取值" "null" 2; return 2; }; from_node="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1 (支持 --addr H:P --auth PWD --sni S --from-node NAME)" "null" 2; return 2 ;;
    esac
  done
  if [[ -n "$from_node" ]]; then
    [[ "$from_node" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$from_node'" "null" 2; return 2; }
    local nf; nf="$(_kctl_node_yaml "$from_node")"
    [[ -f "$nf" ]] || { _json_fail NOT_FOUND "节点不存在: $nf" "null" 4; return 4; }
    # 地址默认指向本机该节点（中继客户端与服务端同机时就是 127.0.0.1:首端口）
    if [[ -z "$addr" ]]; then
      local spec; spec="$(awk '/^listen:/{print $2; exit}' "$nf" | tr -d '"' | sed 's/.*://; s/^0\.0\.0\.0://')"
      local first="${spec%%-*}"
      [[ "$first" =~ ^[0-9]+$ ]] || { _json_fail INVALID_ARGUMENT "从节点 $from_node 的 listen 里取不到端口（listen 缺失或格式异常）" "null" 2; return 2; }
      addr="127.0.0.1:$first"
    fi
    if (( ! have_auth )); then
      auth="$(sed -n 's/^  password: //p' "$nf" | head -1 | tr -d '"')"
      have_auth=1
    fi
    if (( ! have_sni )); then
      local cert; cert="$(awk '/^  cert:/{print $2; exit}' "$nf" | tr -d '"')"
      if [[ -n "$cert" && -f "$cert" ]]; then
        sni="$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | sed -n 's/.*DNS:\([^,]*\).*/\1/p' | head -1)"
        # 导入到值就算"显式给了"：否则 python 侧会用旧值把它覆盖回空
        [[ -n "$sni" ]] && have_sni=1
      fi
    fi
  fi

  # ---- 校验（先校验再落盘: 校验不过一个字节都不写）----
  if [[ -z "$addr" && -z "$auth" && -z "$sni" ]]; then
    _json_fail INVALID_ARGUMENT "至少给 --addr / --auth / --sni 之一，或 --from-node <节点名>" "null" 2; return 2
  fi
  if [[ -n "$addr" ]]; then
    printf '%s' "$addr" | grep -Eq '^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+):[0-9]{1,5}(-[0-9]{1,5})?$' \
      || { _json_fail INVALID_ARGUMENT "--addr 必须是 host:port（v6 用 [::1]:端口；端口范围写 起始-结束）: '$addr'" "null" 2; return 2; }
    local p0; p0="$(printf '%s' "$addr" | sed -E 's/^.*://; s/-.*$//')"
    (( 10#$p0 >= 1 && 10#$p0 <= 65535 )) \
      || { _json_fail INVALID_ARGUMENT "--addr 端口越界: $p0" "null" 2; return 2; }
  fi
  if [[ -n "$from_node" && -z "$auth" ]]; then
    _json_fail INVALID_ARGUMENT "节点 $from_node 的 yaml 里没有 auth.password；请显式给 --auth" "null" 2; return 2
  fi

  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  local f; f="$(_kctl_relay_server_file)"
  local dir; dir="$(dirname "$f")"
  [[ -d "$dir" ]] || { _json_fail NOT_FOUND "安装目录不存在: $dir" "null" 4; return 4; }

  _kctl_emit "$(python3 - "$f" "$addr" "$auth" "$sni" "$from_node" "$have_auth" "$have_sni" "$(_kctl_etc_dir)" <<'PY'
import json, os, re, shutil, sys, tempfile, time

conf, addr, auth, sni, node, have_auth, have_sni, etc = sys.argv[1:9]
have_auth = have_auth == "1"; have_sni = have_sni == "1"

# ---- 读旧值（未显式给的字段保持原样 = 幂等/局部更新）----
old = {}
if os.path.isfile(conf):
    for line in open(conf, encoding="utf-8", errors="replace").read().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        old[k.strip()] = v.strip()

if not addr:
    addr = old.get("RS_ADDR", "")
if not have_auth:
    auth = old.get("RS_AUTH", "")
if not have_sni:
    sni = old.get("RS_SNI", "")
# RS_NODE: --from-node 给了就用它；没给则保留旧值（手工改 addr 不丢节点关联）
if not node:
    node = old.get("RS_NODE", "")

body = "# 中继服务端（HY2 中继客户端要连的对端）\n" \
       "# 由 kctl server relay server set 写入；面板 relay_server_info 直接 source 这个文件\n" \
       "RS_ADDR=%s\nRS_AUTH=%s\nRS_SNI=%s\nRS_NODE=%s\n" % (addr, auth, sni, node)

# ---- 幂等：内容没变就不写、不备份 ----
try:
    cur = open(conf, encoding="utf-8", errors="replace").read()
except Exception:
    cur = None
changed = (cur != body)
backup = ""
if changed:
    # ---- 备份（备份失败一律拒绝写，和 relay.conf 同一口径）----
    if cur is not None:
        bak_dir = "/tmp/hy2-relay-server-bak"
        try:
            os.makedirs(bak_dir, exist_ok=True)
            backup = os.path.join(bak_dir, "%s-relay-server.conf" % time.strftime("%Y%m%d-%H%M%S", time.gmtime()))
            shutil.copy2(conf, backup)
        except Exception as e:
            print(json.dumps({"ok": False, "code": "BACKUP_FAILED",
                              "message": "备份 relay-server.conf 失败，拒绝写入: %s" % e,
                              "conf_file": conf}, ensure_ascii=False))
            raise SystemExit(0)
    # ---- 原子写：同目录临时文件 + fsync + rename ----
    try:
        fd, tmp = tempfile.mkstemp(prefix=".relay-server.", dir=os.path.dirname(conf) or ".", text=True)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(body)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, conf)
        try:
            os.chmod(conf, 0o600)   # 里面有 auth 密码
        except Exception:
            pass
    except Exception as e:
        print(json.dumps({"ok": False, "code": "WRITE_FAILED",
                          "message": "写 relay-server.conf 失败: %s" % e, "conf_file": conf},
                         ensure_ascii=False))
        raise SystemExit(0)

# ---- 关联节点事实（obfs/ECH/跳跃），让用户一眼看出"这条中继会抄到哪些参数" ----
assoc = {"node": node or None, "obfs": {"enabled": False, "type": ""},
         "ech": {"enabled": False}, "hop": {"enabled": False, "range": ""}}
nf = ""
if node:
    nf = os.path.join(etc, "config.yaml" if node == "default" else "%s.yaml" % node)
    if os.path.isfile(nf):
        t = open(nf, encoding="utf-8", errors="replace").read()
        ob = re.search(r"^obfs:\s*\n\s+type:\s*(\S+)", t, re.M)
        if ob:
            assoc["obfs"] = {"enabled": True, "type": ob.group(1).strip().strip('"')}
        if re.search(r"^ech:\s*\n\s+keyPath:", t, re.M):
            assoc["ech"] = {"enabled": True}
        lm = re.search(r'^listen:\s*"?[^"\n]*?:(\d+)(?:-(\d+))"?\s*$', t, re.M)
        if lm and lm.group(2):
            assoc["hop"] = {"enabled": True, "range": "%s-%s" % (lm.group(1), lm.group(2))}

print(json.dumps({
    "ok": True, "code": "OK", "changed": changed,
    "conf_file": conf, "backup": backup or None,
    "addr": addr, "sni": sni, "node": node or None,
    "auth_set": bool(auth),
    "association": assoc,
    "node_file": nf or None,
    "message": ("已写入 %s（%s）" % (conf, "有变更" if changed else "内容未变，幂等跳过")),
    "pending_apply": True,
    "note": "relay-server.conf 改完**不会**自动生效：跑 server relay apply 重新生成 "
            "client-relay.yaml 并重启 hysteria-relayclient 才算应用（PCC 向导第 3 步）。",
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ relay probe (只读)
# 「中继连不上, 到底是本机到服务端不通, 还是别的原因?」—— 在**本机**测一次目标可达性。
#   本命令只发探测包/建连接: 不写文件、不改路由、不启停服务。
#   TCP: 真建一次连接 (三次握手成功 = 对端在该端口监听且本机可达它)。
#   UDP: 只能说"去程包已发出" —— UDP 是无连接协议, 对端不监听也不会主动回包;
#        唯一能拿到的负证据是对端回 ICMP port unreachable (connected socket 上表现为 ECONNREFUSED),
#        所以 UDP 的 reachable 默认是 null(未知), 不拿"没报错"冒充"通了"。
_kctl_cmd_relay_probe() {
  local host="" port="" proto="tcp"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --host) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--host 缺少取值" "null" 2; return 2; }; host="$2"; shift 2 ;;
      --port) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--port 缺少取值" "null" 2; return 2; }; port="$2"; shift 2 ;;
      --proto) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--proto 缺少取值" "null" 2; return 2; }; proto="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$host" ]] || { _json_fail INVALID_ARGUMENT "缺少 --host" "null" 2; return 2; }
  [[ -n "$port" ]] || { _json_fail INVALID_ARGUMENT "缺少 --port" "null" 2; return 2; }
  if ! [[ "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
    _json_fail INVALID_ARGUMENT "端口非法: '$port' (1-65535)" "null" 2; return 2
  fi
  proto=$(printf '%s' "$proto" | tr 'A-Z' 'a-z')
  if [[ "$proto" != "tcp" && "$proto" != "udp" ]]; then
    _json_fail INVALID_ARGUMENT "协议非法: '$proto' (只支持 tcp|udp)" "null" 2; return 2
  fi

  local doc rc
  doc=$(python3 - "$host" "$port" "$proto" "$_KCTL_SCHEMA" <<'PYPROBE'
import json, socket, sys, time

host, port, proto, schema = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
res = {"host": host, "port": port, "proto": proto, "reachable": None, "sent": False,
       "evidence": "", "elapsed_ms": 0, "errno": None, "error": "", "note": "",
       "scope": "在本机发起的一次探测; 不写文件、不改路由、不启停服务"}
t0 = time.time()


def done(ok, code, message, rc):
    res["elapsed_ms"] = int((time.time() - t0) * 1000)
    print(json.dumps({"ok": ok, "code": code, "message": message, "data": res,
                      "meta": {"schema": schema, "project": "hysteria2"}},
                     ensure_ascii=False))
    raise SystemExit(rc)


if proto == "tcp":
    try:
        s = socket.create_connection((host, port), timeout=5)
        s.close()
        res.update(reachable=True, sent=True, evidence="tcp_connect_ok")
        done(True, "OK", "TCP 连接成功 %s:%d (对端在该端口监听且本机可达)" % (host, port), 0)
    except socket.timeout:
        res.update(reachable=False, evidence="tcp_timeout",
                   error="timeout: 5s 内 TCP 握手没完成")
        res["note"] = ("SYN 没有回应: 端口没开 / 防火墙 DROP / 路由黑洞 —— 本机分不出是哪一个; "
                       "云安全组只放行了别的端口时也长这样")
        done(False, "UNREACHABLE", "TCP %s:%d 不可达 (超时)" % (host, port), 1)
    except ConnectionRefusedError as e:
        res.update(reachable=False, evidence="tcp_refused", errno=e.errno, error=str(e))
        res["note"] = "收到 RST: 包能到对端主机, 但那个端口没人监听 (或被 REJECT 规则拒绝)"
        done(False, "UNREACHABLE", "TCP %s:%d 被拒绝 (端口没监听)" % (host, port), 1)
    except socket.gaierror as e:
        res.update(reachable=False, evidence="dns_error",
                   error=str(e), note="域名没解析出来, 连包都没发出去")
        done(False, "UNREACHABLE", "解析不了主机名 %s: %s" % (host, e), 1)
    except OSError as e:
        res.update(reachable=False, evidence="tcp_error", errno=e.errno, error=str(e))
        res["note"] = "连 TCP 都没建立起来 (没有路由 / 网络不可达)"
        done(False, "UNREACHABLE", "TCP %s:%d 失败: %s" % (host, port, e), 1)
else:
    # UDP: 诚实口径 —— 只证明"去程包已发出"
    note_ok = ("UDP 无连接: 这里只证明**去程包已从本机发出**, 不能证明对端在监听/放行 "
               "(UDP 不主动回包)。要判断 HY2 是否真的可用, 用真实客户端 "
               "hysteria client -c 跑一次看有没有 connected to server")
    try:
        fam = socket.AF_INET6 if ":" in host else socket.AF_INET
        sock = socket.socket(fam, socket.SOCK_DGRAM)
        sock.settimeout(1.5)
        ai = socket.getaddrinfo(host, port, fam, socket.SOCK_DGRAM)[0]
        sock.connect(ai[4][:2])
        sock.send(b"\x00" * 1200)          # 1200B: QUIC Initial 的典型大小, 只为穿过常见 MTU
        res.update(sent=True, evidence="udp_sent_only", reachable=None, note=note_ok)
        try:
            sock.recv(2048)
            res.update(evidence="udp_reply", reachable=True,
                       note="收到对端 UDP 回包: 对端确实在回 (HY2 正常时不会有明文回包)")
        except socket.timeout:
            pass
        except ConnectionRefusedError as e:
            res.update(reachable=False, evidence="udp_icmp_unreachable",
                       errno=e.errno, error=str(e),
                       note=("收到 ICMP port unreachable: 对端主机在, 但该 UDP 端口没监听 "
                             "(或被 REJECT)。这是 UDP 唯一能拿到的负证据"))
        except OSError:
            pass
        finally:
            sock.close()
        if res["reachable"] is False:
            done(False, "UNREACHABLE",
                 "UDP %s:%d 收到 ICMP 不可达 (端口没监听/被拒)" % (host, port), 1)
        done(True, "OK",
             "UDP 探测包已发出 %s:%d (仅证明去程, 不代表对端可达)" % (host, port), 0)
    except socket.gaierror as e:
        res.update(sent=False, reachable=False, evidence="dns_error", error=str(e),
                   note="域名没解析出来, 包没发出去")
        done(False, "UNREACHABLE", "解析不了主机名 %s: %s" % (host, e), 1)
    except OSError as e:
        res.update(sent=False, reachable=False, evidence="udp_send_failed",
                   errno=e.errno, error=str(e), note="包都没发出去 (没有路由 / 网络不可达)")
        done(False, "UNREACHABLE", "UDP %s:%d 发送失败: %s" % (host, port, e), 1)
PYPROBE
)
  rc=$?
  if [[ -z "$doc" ]]; then
    _json_fail INTERNAL "relay probe 没有产出结果 (python3 未安装?)" "null" 1; return 1
  fi
  if [[ "${JSON:-0}" == "1" ]]; then
    printf '%s\n' "$doc"
  else
    _human "$doc"
  fi
  return "$rc"
}

# ------------------------------------------------------------------ relay (只读)
# 中继 = Hysteria **客户端**的 tcpForwarding / udpForwarding：在客户端机器监听本地端口，
# 经隧道转发到服务器网络里的目标地址。面板把它做成"客户端→9.中继管理"，
# 产物散在 4 个地方（relay.conf / relay-server.conf / client-relay.yaml / systemd 单元），
# 本命令只把这些文件的状态汇总成一份 JSON，不写、不重启、不回显认证密码。
_kctl_install_dir() {
  if [[ -n "${HY2_ROOT:-}" ]]; then
    printf '%s/root/catmi/hy2' "$HY2_ROOT"
  else
    printf '%s' "${INSTALL_DIR:-/root/catmi/hy2}"
  fi
}

_kctl_unit_dir() {
  if [[ -n "${HY2_ROOT:-}" ]]; then
    printf '%s/etc/systemd/system' "$HY2_ROOT"
  else
    printf '/etc/systemd/system'
  fi
}

# 中继只读汇总（唯一实现）：列表 / mapping list 共用这一份 python，
#   mapping 明细里的 `enabled` = 这条映射已经写进 client-relay.yaml（真正生效还需单元 active）。
_kctl_relay_doc() {
  local install etc unitd
  install="$(_kctl_install_dir)"
  etc="$(_kctl_etc_dir)"
  unitd="$(_kctl_unit_dir)"
  python3 - "$install" "$etc" "$unitd" <<'PY'
import json, os, re, subprocess, sys

install_dir, etc_dir, unit_dir = sys.argv[1:4]
UNIT = "hysteria-relayclient.service"
LOCAL_RE = re.compile(r"^\[?([A-Za-z0-9._:-]+)\]?:(\d{1,5})$")

def read(p):
    try:
        with open(p, encoding="utf-8", errors="replace") as f:
            return f.read()
    except Exception:
        return ""

def run(cmd, timeout=5):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip(), r.returncode
    except Exception:
        return "", 1

# ---- client-relay.yaml: 实际喂给原生客户端的配置（先读, mapping 的 enabled 要用）----
client_relay = os.path.join(install_dir, "client-relay.yaml")
cr = {"file": client_relay, "present": os.path.isfile(client_relay),
      "tcp_forwarding": 0, "udp_forwarding": 0, "has_socks5": False}
text = read(client_relay)
applied_triples = set()
if cr["present"]:
    section = ""
    cur = {}
    for raw in text.splitlines():
        if re.match(r"^[A-Za-z]", raw):
            section = raw.split(":", 1)[0].strip()
            continue
        s = raw.strip()
        if s.startswith("- listen:"):
            if cur.get("listen") and cur.get("remote"):
                applied_triples.add((cur.get("proto"), cur["listen"], cur["remote"]))
            cur = {"listen": s.split(":", 1)[1].strip(),
                   "proto": "tcp" if section == "tcpForwarding" else
                            ("udp" if section == "udpForwarding" else "")}
            if section == "tcpForwarding":
                cr["tcp_forwarding"] += 1
            elif section == "udpForwarding":
                cr["udp_forwarding"] += 1
        elif s.startswith("remote:") and cur:
            cur["remote"] = s.split(":", 1)[1].strip()
    if cur.get("listen") and cur.get("remote"):
        applied_triples.add((cur.get("proto"), cur["listen"], cur["remote"]))
    cr["has_socks5"] = bool(re.search(r"(?m)^socks5:", text))

# ---- relay.conf: 每行 "<proto> <listen> <remote>"（面板 relay_add / kctl mapping add 写入）----
conf = os.path.join(install_dir, "relay.conf")
mappings = []
if os.path.isfile(conf):
    for physical, raw in enumerate(read(conf).splitlines(), start=1):
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        parts = s.split()
        item = {
            "index": len(mappings) + 1,   # 面板 relay_list 的编号（按非空行计数）
            "line": physical,             # 物理行号（保留注释/空行的删除要用它）
            "proto": parts[0].lower() if parts else "",
            "raw": s,
        }
        if len(parts) >= 3:
            item["listen"], item["remote"] = parts[1], parts[2]
            item["local"] = parts[1]
            m = LOCAL_RE.match(parts[1])
            item["port"] = int(m.group(2)) if m else 0
            # enabled = 这条映射已经写进了 client-relay.yaml（应用过）
            item["enabled"] = (item["proto"], item["listen"], item["remote"]) in applied_triples
        else:
            item["malformed"] = True       # 少于 3 段: 面板会静默跳过, 这里标出来
            item["local"] = ""
            item["port"] = 0
            item["enabled"] = False
        mappings.append(item)
pending = [m for m in mappings if not m.get("enabled")]

# ---- relay-server.conf: RS_ADDR / RS_AUTH / RS_SNI（只报是否已设, 不回显值）----
srv_conf = os.path.join(install_dir, "relay-server.conf")
srv = {"file": srv_conf, "present": os.path.isfile(srv_conf),
       "source": "relay-server.conf", "addr": "", "auth_set": False, "sni": ""}
if srv["present"]:
    for raw in read(srv_conf).splitlines():
        s = raw.strip()
        if not s or s.startswith("#") or "=" not in s:
            continue
        k, v = s.split("=", 1)
        k = k.strip()
        v = v.strip().strip('"').strip("'")
        if k == "RS_ADDR":
            srv["addr"] = v
        elif k == "RS_AUTH":
            srv["auth_set"] = bool(v)
        elif k == "RS_SNI":
            srv["sni"] = v
        elif k == "RS_NODE":
            srv["node"] = v
else:
    # 与面板 relay_server_info 一致的回退: 本机客户端 config.yaml + 服务端 default 节点
    srv["source"] = "local_default"
    for raw in read(os.path.join(install_dir, "config.yaml")).splitlines():
        if raw.startswith("server:"):
            srv["addr"] = raw.split(":", 1)[1].strip()
            break
    cfg = read(os.path.join(etc_dir, "config.yaml"))
    port = ""
    for raw in cfg.splitlines():
        if raw.strip().startswith("listen:"):
            m = re.search(r"(\d+)", raw.split(":", 1)[1])
            port = m.group(1) if m else ""
            break
    if port and not srv["addr"]:
        srv["addr"] = "127.0.0.1:" + port
    m = re.search(r"url:\s*https://([^/\s]+)", cfg)
    if m:
        srv["sni"] = m.group(1)
    for raw in cfg.splitlines():
        if raw.startswith("  password:"):
            srv["auth_set"] = bool(raw.split(":", 1)[1].strip())
            break

# ---- systemd 单元（只读查询）----
unit_path = os.path.join(unit_dir, UNIT)
active, rc1 = run(["systemctl", "is-active", UNIT])
enabled, rc2 = run(["systemctl", "is-enabled", UNIT])
service = {
    "unit": UNIT,
    "unit_file": unit_path,
    "unit_file_present": os.path.isfile(unit_path),
    "active": active or "unknown",
    "enabled": enabled or "unknown",
}

data = {
    "install_dir": install_dir,
    "relay": {"conf_file": conf, "present": os.path.isfile(conf),
              "count": len(mappings), "mappings": mappings,
              "applied_count": len(applied_triples),
              "pending_count": len(pending),
              "pending_apply": bool(pending)},
    "server": srv,
    "client_config": cr,
    "service": service,
    "ready": bool(mappings) and bool(srv["addr"]) and srv["auth_set"],
}
print(json.dumps(data, ensure_ascii=False))
PY
}

_kctl_cmd_relay_list() {
  _kctl_emit "$(_kctl_relay_doc)" "ok"
}

# 只取映射明细（PCC 的「映射表」用；与 relay list 同一份 python，不另写解析）
_kctl_cmd_relay_mapping_list() {
  local doc; doc="$(_kctl_relay_doc)"
  _kctl_emit "$(printf '%s' "$doc" | python3 -c '
import json, sys
d = json.load(sys.stdin)
relay = d.get("relay") or {}
svc = d.get("service") or {}
srv = d.get("server") or {}
print(json.dumps({
    "conf_file": relay.get("conf_file", ""),
    "present": bool(relay.get("present")),
    "count": relay.get("count", 0),
    "applied_count": relay.get("applied_count", 0),
    "pending_count": relay.get("pending_count", 0),
    "pending_apply": bool(relay.get("pending_apply")),
    "mappings": relay.get("mappings") or [],
    "server": {"addr": srv.get("addr", ""), "sni": srv.get("sni", ""),
               "auth_set": bool(srv.get("auth_set")),
               "source": srv.get("source", "")},
    "service": {"unit": svc.get("unit", ""), "unit_file": svc.get("unit_file", ""),
                "unit_file_present": bool(svc.get("unit_file_present")),
                "active": svc.get("active", "unknown"),
                "enabled": svc.get("enabled", "unknown")},
}, ensure_ascii=False))')" "ok"
}

# ------------------------------------------------------------------ relay 写命令
#   三条写命令都只做**参数校验 + 退出码映射**，真正的校验/备份/写文件/重启在面板
#   hy2-panel-b.sh 的 relay_mapping_*_core / relay_apply_core（唯一实现，菜单共用）。
_hy2_machine_relay() {  # $1=成功消息; 其余=机器入口参数
  local okmsg="$1"; shift
  _hy2_machine_call "$@"
  local spawn_rc=$?
  local prc="${_HY2_RC:-1}"
  # 只有"面板根本没跑起来"才是 spawn_rc=7；面板自己返回 7（缺 systemd）必须原样透传,
  # 否则 apply 的 MISSING_DEPENDENCY 会被误报成"缺少 hy2-panel-b.sh"。
  if [[ $spawn_rc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7
    return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code msg rc
    code="$(_hy2_payload_field code)"; [[ -z "$code" ]] && code="INTERNAL"
    msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8          # timeout(1) → 8 超时
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  _kctl_emit "$_HY2_PAYLOAD" "$okmsg"
}

_kctl_cmd_relay_mapping_add() {
  local local_spec="" remote="" proto="tcp"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --local)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--local 缺少取值" "null" 2; return 2; }; local_spec="$2"; shift 2 ;;
      --remote) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--remote 缺少取值" "null" 2; return 2; }; remote="$2"; shift 2 ;;
      --proto)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--proto 缺少取值" "null" 2; return 2; }; proto="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$local_spec" ]] || { _json_fail INVALID_ARGUMENT "缺少 --local <端口|host:port>" "null" 2; return 2; }
  [[ -n "$remote" ]] || { _json_fail INVALID_ARGUMENT "缺少 --remote <host:port>（从服务端视角的目标地址）" "null" 2; return 2; }
  proto=$(printf '%s' "$proto" | tr 'A-Z' 'a-z')
  [[ "$proto" == "tcp" || "$proto" == "udp" ]] \
    || { _json_fail INVALID_ARGUMENT "协议非法: '$proto' (只支持 tcp|udp)" "null" 2; return 2; }

  # ---- 参数校验（本地先挡住, 不把明显错的串递给面板）----
  local lport="" lhost=""
  if [[ "$local_spec" =~ ^[0-9]{1,5}$ ]]; then
    lhost="127.0.0.1"; lport="$local_spec"
  elif [[ "$local_spec" =~ ^\[?([A-Za-z0-9._:-]+)\]?:([0-9]{1,5})$ ]]; then
    lhost="${BASH_REMATCH[1]}"; lport="${BASH_REMATCH[2]}"
  else
    _json_fail INVALID_ARGUMENT "本地监听应为端口或 host:port（如 8080 / 127.0.0.1:8080）: '$local_spec'" "null" 2; return 2
  fi
  [[ "$lhost" =~ ^[A-Za-z0-9._:-]+$ ]] \
    || { _json_fail INVALID_ARGUMENT "本地监听地址非法: '$lhost'" "null" 2; return 2; }
  (( 10#$lport >= 1 && 10#$lport <= 65535 )) \
    || { _json_fail INVALID_ARGUMENT "本地端口非法: '$lport'（1-65535）" "null" 2; return 2; }
  if [[ ! "$remote" =~ ^\[?([A-Za-z0-9._:-]+)\]?:([0-9]{1,5})$ ]]; then
    _json_fail INVALID_ARGUMENT "远端地址必须是 host:port（从**服务端**看的地址，如 10.0.0.6:80）: '$remote'" "null" 2
    return 2
  fi
  local rport="${BASH_REMATCH[2]}"
  (( 10#$rport >= 1 && 10#$rport <= 65535 )) \
    || { _json_fail INVALID_ARGUMENT "远端端口非法: '$rport'（1-65535）" "null" 2; return 2; }

  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  _hy2_machine_relay "added" __relay_mapping_add --local "$local_spec" --remote "$remote" --proto "$proto"
}

_kctl_cmd_relay_mapping_remove() {
  local index="" local_port=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --index) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--index 缺少取值" "null" 2; return 2; }; index="$2"; shift 2 ;;
      --local) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--local 缺少取值" "null" 2; return 2; }; local_port="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  if [[ -n "$index" && -n "$local_port" ]]; then
    _json_fail INVALID_ARGUMENT "--index 与 --local 二选一" "null" 2; return 2
  fi
  if [[ -z "$index" && -z "$local_port" ]]; then
    _json_fail INVALID_ARGUMENT "缺少 --index N 或 --local P" "null" 2; return 2
  fi
  if [[ -n "$index" ]]; then
    [[ "$index" =~ ^[0-9]+$ ]] && (( 10#$index >= 1 )) \
      || { _json_fail INVALID_ARGUMENT "序号非法: '$index'（从 1 开始）" "null" 2; return 2; }
  else
    [[ "$local_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$local_port >= 1 && 10#$local_port <= 65535 )) \
      || { _json_fail INVALID_ARGUMENT "本地端口非法: '$local_port'（1-65535）" "null" 2; return 2; }
  fi
  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  if [[ -n "$index" ]]; then
    _hy2_machine_relay "removed" __relay_mapping_remove --index "$index"
  else
    _hy2_machine_relay "removed" __relay_mapping_remove --local "$local_port"
  fi
}

_kctl_cmd_relay_apply() {
  if [[ $# -gt 0 ]]; then
    _json_fail INVALID_ARGUMENT "server relay apply 不接受参数（配置来自 relay.conf / relay-server.conf）: $1" "null" 2
    return 2
  fi
  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  _hy2_machine_relay "applied" __relay_apply
}

# ------------------------------------------------------------------ client lan
# HY2 客户端「局域网监听」(socks5 / http 的 listen)
#
#   为什么 kctl 不自己写 current.yaml：改 listen 不是"改一行"——要
#   备份 → 写 → 校验 → 重启 hysteria-client → 轮询 is-active 稳定 1.5s → ss 复核
#   → 失败自动回滚。这一整套的**唯一实现**在面板：client_lan_apply_core()
#   （机器入口 __client_lan_set，菜单 2 客户端 → 3 代理设置 走的是同一个 core）。
#   kctl 只做：参数校验 → 调用机器入口 → 退出码/JSON 透传。
#
#   三态（与 server upgrade / node start 同一套，PCC 只按 data.code 上色）：
#     OK               写了 + 单元稳定 active + ss 里能看到新地址
#     ROLLED_BACK      任一步失败 → 恢复写前备份 → 重启 → 复核 active 通过
#     ROLLBACK_FAILED  回滚后仍不 active（data.manual_commands 可粘贴）
_kctl_client_dir() {  # 与面板 CLIENT_DIR 同源（默认 /root/catmi/hy2/client, 旧 hy2_client 软链兼容）
  if [[ -n "${CLIENT_DIR:-}" ]]; then printf '%s' "$CLIENT_DIR";
  else printf '%s/client' "${INSTALL_DIR:-/root/catmi/hy2}"; fi
}

_kctl_cmd_client_lan() {
  local sub="${1:-}"
  case "$sub" in
    show) shift || true; _kctl_cmd_client_lan_show "$@" ;;
    set)  shift || true; _kctl_cmd_client_lan_set "$@" ;;
    *)    _kctl_cmd_client_lan_set "$@" ;;      # `client lan --listen ...`
  esac
}

# ---- show（只读；非 root 可跑）----
_kctl_cmd_client_lan_show() {
  if [[ $# -gt 0 ]]; then
    _json_fail INVALID_ARGUMENT "client lan show 不接受参数: $1" "null" 2; return 2
  fi
  # 先让面板给（唯一口径）；面板跑不起来（非 root / 没装面板 / 面板太旧不认这个机器入口）时
  # 用 kctl 的只读兜底（data.source=kctl-fallback，口径与面板 client_lan_show_core 一致）。
  if _hy2_panel_supports '__client_lan_show'; then
    _hy2_machine_call __client_lan_show
    if [[ -n "${_HY2_PAYLOAD:-}" ]]; then
      local _ok; _ok="$(_hy2_payload_field ok)"
      if [[ "$_ok" == "True" || "$_ok" == "true" ]]; then
        _kctl_emit "$_HY2_PAYLOAD" "ok"
        return 0
      fi
    fi
  fi
  _kctl_client_lan_show_fallback
}

# 只读兜底：直接解析 current.yaml 的 socks5/http 段 + systemd + 本机网卡。
# ★ 只读、不写、不重启；data.source 会标 "kctl-fallback"，
#   与面板 client_lan_show_core() 的区别只在于"谁读的文件"，口径完全一致。
_kctl_client_lan_show_fallback() {
  local conf; conf="$(_kctl_client_dir)/current.yaml"
  _kctl_emit "$(python3 - "$conf" "hysteria-client.service" <<'PY'
import json, os, subprocess, sys

conf, unit = sys.argv[1], sys.argv[2]

def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=8)
        return r.stdout.strip()
    except Exception:
        return ""

def read_listen(proto):
    try:
        with open(conf, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except OSError:
        return ""
    inb = False
    for line in text.splitlines():
        if line and not line[0].isspace() and not line.startswith("#"):
            inb = line.startswith(proto + ":")
            continue
        if inb and line.lstrip().startswith("listen:"):
            parts = line.split()
            return parts[1] if len(parts) > 1 else ""
    return ""

def scope_of(v):
    if not v or ":" not in v:
        return "unknown"
    h = v.rsplit(":", 1)[0]
    if h in ("127.0.0.1", "localhost"):
        return "loopback"
    if h in ("0.0.0.0", "::", "*"):
        return "wildcard"
    return "lan"

ips = []
for line in run(["ip", "-4", "-o", "addr", "show"]).splitlines():
    parts = line.split()
    if len(parts) >= 4 and "/" in parts[3] and parts[1] != "lo":
        ips.append(parts[3].split("/")[0])
lan_ip = ""
for ip in ips:
    if ip.startswith(("10.", "192.168.", "172.16.", "172.17.", "172.18.", "172.19.",
                      "172.2", "172.30.", "172.31.", "100.6", "100.7", "100.8", "100.9")):
        lan_ip = ip
        break
s5, hp = read_listen("socks5"), read_listen("http")
s5_scope, hp_scope = scope_of(s5), scope_of(hp)
urls = []
for scheme, listen, scope in (("socks5", s5, s5_scope), ("http", hp, hp_scope)):
    if not listen:
        continue
    host, _, port = listen.rpartition(":")
    if scope == "lan":
        urls.append("%s://%s:%s" % (scheme, host, port))
    elif scope == "wildcard" and lan_ip:
        urls.append("%s://%s:%s" % (scheme, lan_ip, port))
urls = sorted(set(urls))
lan_open = any(s in ("lan", "wildcard") for s in (s5_scope, hp_scope))
warn = ""
if "wildcard" in (s5_scope, hp_scope):
    warn = "监听 0.0.0.0 = 代理暴露到整个局域网（无认证即为开放代理）：勿在不可信网络使用"
p0 = (s5 or hp).rpartition(":")[2] if (s5 or hp) else ""
print(json.dumps({
    "ok": True, "code": "OK",
    "message": ("已开放到局域网: " + " ".join(urls)) if lan_open else "当前只监听本机（局域网设备连不上）",
    "conf": conf, "unit": unit, "source": "kctl-fallback",
    "installed": os.path.isfile(conf),
    "binary": os.access("/usr/local/bin/hysteria", os.X_OK),
    "listen": {"socks5": s5, "http": hp},
    "scope": {"socks5": s5_scope, "http": hp_scope},
    "lan_open": lan_open, "lan_urls": urls, "lan_ip": lan_ip, "local_ips": ips,
    "service": {"active": run(["systemctl", "is-active", unit]) or "unknown",
                "enabled": run(["systemctl", "is-enabled", unit]) or "unknown"},
    "warning": warn,
    "close_command": ("" if not lan_open or not p0 else
                      "bash kctl.sh client lan --listen 127.0.0.1:%s --proto both" % p0),
}, ensure_ascii=False))
PY
)" "ok"
}

# ---- set（写；root；唯一实现在面板）----
_kctl_cmd_client_lan_set() {
  local listen="" proto="both" allow_lan=0 verify=1 http_listen=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --listen)      [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--listen 缺少取值" "null" 2; return 2; }; listen="$2"; shift 2 ;;
      --proto)       [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--proto 缺少取值" "null" 2; return 2; }; proto="$2"; shift 2 ;;
      --http-listen) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--http-listen 缺少取值" "null" 2; return 2; }; http_listen="$2"; shift 2 ;;
      --allow-lan)   allow_lan=1; shift ;;
      --no-verify)   verify=0; shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$listen" ]] || {
    _json_fail INVALID_ARGUMENT "缺少 --listen <addr:port>（例: kctl.sh client lan --listen 192.0.2.20:26542 --proto both --allow-lan）" "null" 2
    return 2
  }
  proto=$(printf '%s' "$proto" | tr 'A-Z' 'a-z')
  case "$proto" in
    socks5|http|both) ;;
    *) _json_fail INVALID_ARGUMENT "协议非法: '$proto'（只支持 socks5|http|both）" "null" 2; return 2 ;;
  esac

  # ---- 参数校验（本地先挡住明显错的，面板仍是权威闸）----
  if [[ "$listen" != *:* || "$listen" == *:*:* ]]; then
    _json_fail INVALID_ARGUMENT "监听地址必须是 host:port（IPv4）: '$listen'" "null" 2; return 2
  fi
  local host="${listen%%:*}" port="${listen##*:}"
  [[ -n "$host" ]] || { _json_fail INVALID_ARGUMENT "监听地址缺主机部分: '$listen'" "null" 2; return 2; }
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
    _json_fail INVALID_ARGUMENT "端口非法: '$port'（1-65535，不支持区间）" "null" 2; return 2
  fi
  if [[ "$host" != "0.0.0.0" && "$host" != "localhost" && ! "$host" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    _json_fail INVALID_ARGUMENT "只接受 IPv4 字面量 / localhost / 0.0.0.0: '$host'" "null" 2; return 2
  fi
  # 0.0.0.0 = 暴露到局域网：必须显式 --allow-lan（写进内核的安全闸，kctl 也挡一道）
  if [[ "$host" == "0.0.0.0" && $allow_lan -ne 1 ]]; then
    _json_fail INVALID_ARGUMENT "监听 0.0.0.0 会把代理暴露给整个局域网（无认证 = 开放代理）：确认要这么做请显式加 --allow-lan" "null" 2
    return 2
  fi

  # ---- 客户端装没装（未安装客户端 → 4）----
  local conf; conf="$(_kctl_client_dir)/current.yaml"
  if [[ ! -f "$conf" && -z "${HY2_ROOT:-}" ]]; then
    _json_fail NOT_INSTALLED "本机没有 HY2 客户端配置（$conf 不存在）: 先在面板装客户端内核 / 导入节点" "null" 4
    return 4
  fi

  _kctl_require_root || return $?

  # 面板太旧（只有机器入口、没有 client lan 的实现）→ 明确说要更新哪一半
  if ! _hy2_panel_supports 'client_lan_apply_core'; then
    local _panel; _panel="$(_hy2_panel_path)" || _panel="（未找到）"
    _json_fail UNSUPPORTED "hy2-panel-b.sh 版本过旧（${_panel} 里没有 client_lan_apply_core）: 请把面板更新到与本 kctl 同一版本（内核仓库 pcc/2.1-min-fixes 的 hy2-panel-b.sh）；PCC 的 install.sh 会把发布版面板（vendor/kctl/hysteria2/hy2-panel-b.sh）与 kctl.sh 一起下发到安装目录，重跑一次「更新」即可" "null" 3
    return 3
  fi

  local -a _a=(__client_lan_set --listen "$listen" --proto "$proto")
  (( allow_lan == 1 )) && _a+=(--allow-lan)
  (( verify == 0 )) && _a+=(--no-verify)
  [[ -n "$http_listen" ]] && _a+=(--http-listen "$http_listen")
  _hy2_machine_call "${_a[@]}"
  local prc="${_HY2_RC:-1}"
  if [[ -z "${_HY2_PAYLOAD:-}" ]]; then
    if [[ "$prc" == "7" ]]; then
      _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
    fi
    local msg="${_HY2_ERRLOG:-hy2-panel-b.sh 机器入口调用失败 (rc=$prc)}"
    _json_fail INTERNAL "$msg" "null" 1; return 1
  fi
  # 面板的 ok/code 是权威：ok:false 一律按失败返回（ROLLED_BACK / ROLLBACK_FAILED 也是失败）
  local ok code msg
  ok="$(_hy2_payload_field ok)"
  code="$(_hy2_payload_field code)"
  msg="$(_hy2_payload_field message)"
  if [[ "$ok" == "True" || "$ok" == "true" ]]; then
    _kctl_emit "$_HY2_PAYLOAD" "${msg:-ok}"
    return 0
  fi
  [[ -z "$code" ]] && code="INTERNAL"
  [[ "$prc" == "0" || -z "$prc" ]] && prc=1
  [[ "$prc" == "124" ]] && prc=8
  _json_fail "$code" "${msg:-客户端局域网监听写入失败}" "$_HY2_PAYLOAD" "$prc"
  return "$prc"
}

# client 子命令总入口：目前只有 lan 是能力，其余保持 UNSUPPORTED（与历史行为一致）
_kctl_client() {
  local sub="${1:-}"
  case "$sub" in
    lan) shift || true; _kctl_cmd_client_lan "$@" ;;
    "")
      _json_fail UNSUPPORTED "HY2 客户端由内核面板管理（client 只有 lan/both 这一个写能力）：kctl.sh client lan [show|--listen ...]" "null" 3 ;;
    *)
      _json_fail UNSUPPORTED "HY2 客户端暂不支持 'client ${sub}'：现有能力是 client lan show / client lan --listen <addr:port>" "null" 3 ;;
  esac
}

# ------------------------------------------------------------------ shunt (只读)
# 分流 = 服务端 yaml 里的 acl(+ outbounds)。面板"服务端→5.分流管理"按节点编辑，
# 这里只把某个节点当前的 ACL/出站结构读出来给 PCC 展示；不写、不重启。
_kctl_node_yaml() {  # $1=节点名 → 节点 yaml 路径（与面板 node_file 一致: default → config.yaml）
  local etc; etc="$(_kctl_etc_dir)"
  if [[ "$1" == "default" ]]; then printf '%s/config.yaml' "$etc"; else printf '%s/%s.yaml' "$etc" "$1"; fi
}

_kctl_cmd_shunt_show() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }

  local f; f="$(_kctl_node_yaml "$name")"
  if [[ ! -f "$f" ]]; then
    _json_fail NOT_FOUND "节点不存在: $f" "null" 4; return 4
  fi
  _kctl_emit "$(python3 - "$f" "$name" <<'PY'
import json, re, sys

path, name = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8", errors="replace") as fh:
        lines = fh.read().splitlines()
except Exception as e:
    print(json.dumps({"name": name, "file": path, "unreadable": str(e)}, ensure_ascii=False))
    raise SystemExit(0)

def indent_of(s):
    return len(s) - len(s.lstrip(" "))

def redact_url(u):
    """http 出站把账号密码写在 url 里 (http://user:pass@host:port)，JSON 里必须脱敏。"""
    m = re.match(r"^([A-Za-z][A-Za-z0-9+.\-]*://)([^/@]+)@(.*)$", u)
    if not m:
        return u, False, False
    userinfo = m.group(2)
    return m.group(1) + "***@" + m.group(3), bool(userinfo), ":" in userinfo

def block(start, base_indent):
    """返回 (结束行号, 子行列表)；子行保留原样。"""
    out = []
    i = start + 1
    while i < len(lines):
        s = lines[i]
        if not s.strip():
            out.append(s)
            i += 1
            continue
        if indent_of(s) <= base_indent:
            break
        out.append(s)
        i += 1
    return i, out

listen = ""
for s in lines:
    if s.startswith("listen:"):
        listen = s.split(":", 1)[1].strip().strip('"').strip("'")
        break

# ---------------- ACL ----------------
acl = {"present": False, "syntax": "none", "count": 0, "rules": [],
       "file": "", "rules_file": ""}
for idx, s in enumerate(lines):
    if s.rstrip() != "acl:":
        continue
    acl["present"] = True
    _, body = block(idx, 0)
    key = ""
    for raw in body:
        st = raw.strip()
        if not st:
            continue
        ind = indent_of(raw)
        if ind <= 2 and st.endswith(":"):
            key = st[:-1].strip()
            if key in ("inline", "rules"):
                acl["syntax"] = "inline" if key == "inline" else "rules"
            continue
        if ind <= 2 and ":" in st:
            k, v = st.split(":", 1)
            k = k.strip(); v = v.strip().strip('"').strip("'")
            if k == "file":
                acl["file"] = v
                if acl["syntax"] == "none":
                    acl["syntax"] = "file"
            elif k == "rulesFile":
                acl["rules_file"] = v
                if acl["syntax"] == "none":
                    acl["syntax"] = "rulesFile"
            key = ""
            continue
        if st.startswith("- "):
            val = st[2:].strip()
            if key == "rules":
                item = {}
                k2, _, v2 = val.partition(":")
                if k2.strip() in ("outbound", "match", "hijack", "sniff"):
                    item[k2.strip()] = v2.strip()
            else:
                acl["rules"].append(val)
    break

if acl["syntax"] == "rules":
    # 新版 acl.rules 是 "列表项为 map" 的写法, 逐项收 {outbound, match, ...}
    acl["rule_objects"] = []
    for idx, s in enumerate(lines):
        if s.rstrip() != "acl:":
            continue
        _, body = block(idx, 0)
        cur = None
        key = ""
        for raw in body:
            st = raw.strip()
            ind = indent_of(raw)
            if ind <= 2 and st.endswith(":"):
                key = st[:-1].strip()
                continue
            if key == "rules" and st.startswith("- "):
                cur = {}
                acl["rule_objects"].append(cur)
                k2, _, v2 = st[2:].partition(":")
                if k2.strip():
                    cur[k2.strip()] = v2.strip()
                continue
            if key == "rules" and cur is not None and ":" in st:
                k2, v2 = st.split(":", 1)
                cur[k2.strip()] = v2.strip()
        break
    acl["count"] = len(acl["rule_objects"])
else:
    acl["count"] = len(acl["rules"])

# ---------------- outbounds ----------------
ob = {"present": False, "count": 0, "default": "", "items": []}
for idx, s in enumerate(lines):
    if s.rstrip() != "outbounds:":
        continue
    ob["present"] = True
    _, body = block(idx, 0)
    cur = None
    sect = ""
    for raw in body:
        st = raw.strip()
        if not st:
            continue
        if st.startswith("- name:") or st.startswith("-  name:"):
            cur = {"name": st.split(":", 1)[1].strip().strip('"').strip("'"),
                   "type": "", "addr": "", "url": "",
                   "has_username": False, "has_password": False}
            ob["items"].append(cur)
            sect = ""
            continue
        if cur is None:
            continue
        if st.endswith(":") and indent_of(raw) <= 4:
            sect = st[:-1].strip()
            continue
        if ":" in st:
            k, v = st.split(":", 1)
            k = k.strip(); v = v.strip().strip('"').strip("'")
            if k == "name":
                cur["name"] = v
            elif k == "type":
                cur["type"] = v
            elif k == "addr" and not cur["addr"]:
                cur["addr"] = v
            elif k == "url" and not cur["url"]:
                safe, u_has_user, u_has_pass = redact_url(v)
                cur["url"] = safe
                cur["has_username"] = cur["has_username"] or u_has_user
                cur["has_password"] = cur["has_password"] or u_has_pass
            elif k == "username":
                cur["has_username"] = bool(v)
            elif k == "password":
                cur["has_password"] = bool(v)   # 只报是否存在, 不回显密码
    break
ob["count"] = len(ob["items"])
if ob["items"]:
    ob["default"] = ob["items"][0].get("name", "")

if acl["present"] and ob["present"]:
    mode = "acl+outbounds"
elif acl["present"]:
    mode = "acl"
elif ob["present"]:
    mode = "outbounds"
else:
    mode = "direct"

print(json.dumps({
    "name": name,
    "file": path,
    "listen": listen,
    "mode": mode,                       # direct = 没有 ACL/出站, 全走直连
    "shunted": bool(acl["present"] or ob["present"]),
    "acl": acl,
    "outbounds": ob,
    # 出站不参与命中判定时, Hysteria 只走 outbounds 第一项; 有 ACL 时未命中规则也是第一项
    "note": "ACL 规则自上而下命中第一条; 都不命中时走 outbounds 第一项(default)",
}, ensure_ascii=False))
PY
)" "ok"
}

_kctl_require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    _json_fail PERMISSION "该命令需要 root 权限（HY2 节点写在 /etc/hysteria）" "null" 6
    return 6
  fi
  return 0
}

# 写命令的前置: 本机必须已安装 HY2（有内核或 /etc/hysteria/*.yaml），否则拒绝。
# 伪根（HY2_ROOT，回归测试）放行。这样在"没装 HY2 的机器"上 kctl 写命令
# 直接 exit 7，不会去拉起面板脚本。
_kctl_require_installed() {
  if [[ -n "${HY2_ROOT:-}" ]] || _kctl_is_installed; then return 0; fi
  _json_fail MISSING_DEPENDENCY "本机未检测到 HY2 安装（无 hysteria 二进制且 /etc/hysteria/*.yaml 不存在）" "null" 7
  return 7
}

# 找面板脚本（**唯一**路径规则）: kctl.sh 与面板不一定在同一个目录。
#   client-b 实测的布局: PCC 把 kctl.sh 分发到 manifest 的 client install_dir
#   (旧 /root/catmi/hy2_client/，现为软链)，而面板装在 /root/catmi/hy2/ —— 只认"自己旁边"会让
#   **所有写命令**在客户端机器上直接 MISSING_DEPENDENCY（client.lan.open 就是这么假成功的）。
#   顺序: 显式环境变量 > 自己旁边 > 服务端安装目录 > INSTALL_DIR > /opt 兜底。
#   版本闸门: 老版面板不认机器入口，会被当成"无参数"进交互主菜单（取 flock/写快捷方式），
#   所以先静态确认机器入口存在，绝不把老面板拉起来。
#
#   候选表只有这一份（`_hy2_panel_candidates`）：找面板与"找不到时怎么报"共用它，
#   否则报错与真实查找会飘。server-a 2026-12-08 现场报的就是
#   "找过 /root/catmi/hy2/、/root/catmi/hy2/、INSTALL_DIR"：
#     * 同一目录被两条规则各命中一次 —— kctl.sh 自己就在 /root/catmi/hy2/，
#       "自己旁边"与"服务端安装目录"其实是同一个目录；
#     * $INSTALL_DIR 没设时被当成字面量打出来（那是变量名，不是路径）。
#   现在：按**目录真实路径**去重（同一处只算一条），变量为空整条不算候选，
#   报错里给的也全是真正的文件路径。
_hy2_panel_candidates() {
  local _cand _dir _seen="|"
  for _cand in "${HY2_PANEL_B:-}" \
               "${_KCTL_SCRIPT_DIR:-.}/hy2-panel-b.sh" \
               "/root/catmi/hy2/hy2-panel-b.sh" \
               "${_HY2_INSTALL_DIR:+$_HY2_INSTALL_DIR/hy2-panel-b.sh}" \
               "/opt/hy2-panel/hy2-panel-b.sh" "/opt/hysteria2/hy2-panel-b.sh"; do
    [[ -n "$_cand" ]] || continue
    _dir="$(cd -- "$(dirname -- "$_cand")" 2>/dev/null && pwd -P)" || _dir=""
    [[ -n "$_dir" ]] || _dir="$(dirname -- "$_cand")"
    [[ "$_seen" == *"|$_dir|"* ]] && continue
    _seen="${_seen}${_dir}|"
    printf '%s\n' "${_dir%/}/$(basename -- "$_cand")"
  done
}

_hy2_panel_path() {
  local _cand
  while IFS= read -r _cand; do
    [[ -n "$_cand" && -f "$_cand" ]] || continue
    grep -q '__HY2_JSON__' "$_cand" 2>/dev/null || continue
    printf '%s' "$_cand"
    return 0
  done < <(_hy2_panel_candidates)
  return 1
}

# 找不到面板时的**准确**原因：列出真正找过的路径（去重后，一条不多），
# 并给出补救方向（把发布版面板放到安装目录 / 用 HY2_PANEL_B 指过去），
# 不再只丢一个变量名让用户猜。
_hy2_panel_hint() {
  local _c _list=""
  while IFS= read -r _c; do
    _list="${_list}${_list:+、}${_c}"
  done < <(_hy2_panel_candidates)
  [[ -n "$_list" ]] || _list="（没有候选：HY2_PANEL_B 与 _KCTL_SCRIPT_DIR 都为空）"
  printf '%s' "缺少可用的 hy2-panel-b.sh（找过 ${_list}；需要含 __HY2_JSON__ 的 2.1.6+ 面板：把发布版面板放到安装目录，或用 HY2_PANEL_B 指过去）"
}

# 面板有没有某个机器子命令的实现（静态探测：只 grep，不执行）
#   为什么要这条: 面板与 kctl.sh 是**同一份发布产物里的两件东西**，但面板可能比
#   kctl 旧（历史机器上装着老面板、kctl 已被 PCC 更新过）。
#   机器上 kctl 新、面板旧时必须给出"面板太旧，请更新 hy2-panel-b.sh"，
#   而不是让面板回 "未知机器子命令"（用户看不懂该改哪一半）。
_hy2_panel_supports() {  # $1=函数名/机器子命令标记
  local panel
  panel="$(_hy2_panel_path)" || return 1
  grep -q "$1" "$panel" 2>/dev/null
}

# 调用面板的机器入口: $1=__子命令, 其余=选项
#   结果: _HY2_PAYLOAD(最后一行 JSON) / _HY2_RC / _HY2_ERRLOG(面板 stderr 尾部)
_hy2_machine_call() {
  local sub="$1"; shift
  _HY2_PAYLOAD=""; _HY2_RC=1; _HY2_ERRLOG=""

  local panel; panel="$(_hy2_panel_path)" || {
    _HY2_ERRLOG="$(_hy2_panel_hint)"
    return 7
  }
  local errf out rc
  errf="$(mktemp 2>/dev/null || printf '/tmp/.kctl-hy2-%s.err' "$$")"
  # 超时保护: 有 coreutils timeout 就限 120s，避免面板异常时挂住 PCC
  local -a _pre=()
  command -v timeout >/dev/null 2>&1 && _pre=(timeout 120)
  # HY2_ETC / INSTALL_DIR 为空时面板用生产默认值（/etc/hysteria、/root/catmi/hy2）
  out=$(HY2_ROOT="${HY2_ROOT:-}" \
        HY2_ETC="${_HY2_ETC:-}" \
        INSTALL_DIR="${_HY2_INSTALL_DIR:-}" \
        HY2_PANEL_LOCK="${_HY2_PANEL_LOCK:-/tmp/hy2-panel-machine.lock}" \
        "${_pre[@]}" bash "$panel" "$sub" "$@" 2>"$errf"); rc=$?
  _HY2_RC="$rc"
  _HY2_ERRLOG="$(tail -n 6 "$errf" 2>/dev/null)"
  [[ $rc -eq 124 ]] && _HY2_ERRLOG="面板机器入口执行超时(120s); stderr 尾部: ${_HY2_ERRLOG}"
  rm -f "$errf"
  _HY2_PAYLOAD="$(printf '%s\n' "$out" | grep -F '__HY2_JSON__' | tail -1 | sed 's/^.*__HY2_JSON__//')"
  return 0
}

_hy2_payload_field() {  # $1=字段名 → 字符串 (JSON 里没有则空)
  printf '%s' "${_HY2_PAYLOAD:-}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); raise SystemExit(0)
v = d.get(sys.argv[1])
print("" if v is None else (json.dumps(v, ensure_ascii=False) if isinstance(v, (list, dict)) else v))' "$1"
}

_json_field() {  # $1=JSON 文本 $2=字段名 → 标量原样 / 列表·对象给紧凑 JSON / 没有给空
  printf '%s' "${1:-}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); raise SystemExit(0)
v = d.get(sys.argv[2]) if isinstance(d, dict) else None
print("" if v is None else (json.dumps(v, ensure_ascii=False) if isinstance(v, (list, dict)) else v))' -- "$2"
}

# 节点 auth 事实（**唯一实现在面板 node_auth_detail / 机器入口 __auth_creds**）
#   $1=节点名 [$2=用户名]
#   成功: stdout 一行 auth JSON {type,user_count,users[],password_set,password,user,user_password}
#   失败: 返回码 = 2 参数 / 4 节点不存在 / 7 缺面板 / 1 其它; 原因放 _KCTL_AUTH_ERR
#   ★ kctl 绝不自己解析节点 yaml 的 auth：export 曾经只认 auth.password（重复实现），
#     userpass 节点因此导出空的 auth —— 收敛到面板这一份之后，server nodes 的
#     auth{user_count,users[]} 与 export 的 auth 永远同源同口径。
_kctl_node_auth_json() {
  local name="$1" user="${2:-}"
  _KCTL_AUTH_ERR=""
  local -a args=(--name "$name")
  [[ -n "$user" ]] && args+=(--user "$user")
  _hy2_machine_call __auth_creds "${args[@]}"
  local rc=$?
  if [[ $rc -eq 7 ]]; then
    _KCTL_AUTH_ERR="${_HY2_ERRLOG:-hy2-panel-b.sh}"
    return 7
  fi
  local code; code="$(_hy2_payload_field code)"
  if [[ -n "$code" ]]; then
    _KCTL_AUTH_ERR="$(_hy2_payload_field message)"
    case "$code" in
      NOT_FOUND) return 4 ;;
      INVALID_ARGUMENT) return 2 ;;
      *) return 1 ;;
    esac
  fi
  local auth; auth="$(_hy2_payload_field auth)"
  [[ -n "$auth" && "$auth" != "null" ]] || auth='{"type":"","user_count":0,"users":[],"password_set":false,"password":"","user":"","user_password":""}'
  printf '%s' "$auth"
  return 0
}

# 所有节点的 auth 摘要（只列名，不含口令）—— 一次面板调用取回（__auth_users --all）。
#   $1（可选）= "raw"：失败时也打印 {"ok":false,...} 供调用方降级（server nodes 用）。
_kctl_auth_users_all_json() {
  local keep_raw="${1:-}"
  _hy2_machine_call __auth_users --all
  local rc=$?
  local failjson
  if [[ $rc -eq 7 ]]; then
    failjson="$(python3 -c 'import json,sys; print(json.dumps({"ok": False, "code": "MISSING_DEPENDENCY", "error": sys.argv[1], "nodes": [], "count": 0}, ensure_ascii=False))' "${_HY2_ERRLOG:-hy2-panel-b.sh}")"
    [[ "$keep_raw" == "raw" ]] && printf '%s' "$failjson"
    return 7
  fi
  local code; code="$(_hy2_payload_field code)"
  if [[ -n "$code" ]]; then
    failjson="$(python3 -c 'import json,sys; print(json.dumps({"ok": False, "code": sys.argv[1], "error": sys.argv[2], "nodes": [], "count": 0}, ensure_ascii=False))' "$code" "$(_hy2_payload_field message)")"
    [[ "$keep_raw" == "raw" ]] && printf '%s' "$failjson"
    return 1
  fi
  printf '%s' "$_HY2_PAYLOAD"
  return 0
}

_kctl_cmd_node_create() {
  local name="" domain="" cert="" key="" port="" obfs="" bw=""
  local hop="" ech="" ech_domain="" congestion="" bbr_profile="" cert_mode=""
  local hop_count="" hop_base="" ech_mode="" ech_public_name="" hop_pick="" listen_host=""
  local masq_type="" masq_dir="" obfs_type="" mimic="" quic_max_idle="" quic_disable_pmtu=""
  local speed_test="" realm_uri="" realm_stun="" disable_udp="" udp_idle_timeout="" resolver="" sniff=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)       [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --domain)     [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--domain 缺少取值" "null" 2; return 2; }; domain="$2"; shift 2 ;;
      --cert)       [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--cert 缺少取值" "null" 2; return 2; }; cert="$2"; shift 2 ;;
      --key)        [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--key 缺少取值" "null" 2; return 2; }; key="$2"; shift 2 ;;
      --port)       [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--port 缺少取值" "null" 2; return 2; }; port="$2"; shift 2 ;;
      --obfs)       [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--obfs 缺少取值" "null" 2; return 2; }; obfs="$2"; shift 2 ;;
      --bandwidth)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--bandwidth 缺少取值" "null" 2; return 2; }; bw="$2"; shift 2 ;;
      --hop)        [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--hop 缺少取值" "null" 2; return 2; }; hop="$2"; shift 2 ;;
      --hop-count)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--hop-count 缺少取值" "null" 2; return 2; }; hop_count="$2"; shift 2 ;;
      --hop-base)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--hop-base 缺少取值" "null" 2; return 2; }; hop_base="$2"; shift 2 ;;
      --ech-mode)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--ech-mode 缺少取值" "null" 2; return 2; }; ech_mode="$2"; shift 2 ;;
      --ech-public-name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--ech-public-name 缺少取值" "null" 2; return 2; }; ech_public_name="$2"; shift 2 ;;
      --listen-host) [[ $# -ge 2 ]] || { _json_fail INVALID_ARGUMENT "--listen-host 缺少取值" "null" 2; return 2; }; listen_host="$2"; shift 2 ;;
      --ech)        [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--ech 缺少取值" "null" 2; return 2; }; ech="$2"; shift 2 ;;
      --ech-domain) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--ech-domain 缺少取值" "null" 2; return 2; }; ech_domain="$2"; shift 2 ;;
      --congestion) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--congestion 缺少取值" "null" 2; return 2; }; congestion="$2"; shift 2 ;;
      --bbr-profile) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--bbr-profile 缺少取值" "null" 2; return 2; }; bbr_profile="$2"; shift 2 ;;
      --cert-mode)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--cert-mode 缺少取值" "null" 2; return 2; }; cert_mode="$2"; shift 2 ;;
      --masq-type)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--masq-type 缺少取值" "null" 2; return 2; }; masq_type="$2"; shift 2 ;;
      --masq-dir)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--masq-dir 缺少取值" "null" 2; return 2; }; masq_dir="$2"; shift 2 ;;
      --obfs-type)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--obfs-type 缺少取值" "null" 2; return 2; }; obfs_type="$2"; shift 2 ;;
      --mimic)      [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--mimic 缺少取值" "null" 2; return 2; }; mimic="$2"; shift 2 ;;
      --quic-max-idle) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--quic-max-idle 缺少取值" "null" 2; return 2; }; quic_max_idle="$2"; shift 2 ;;
      --quic-disable-pmtu) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--quic-disable-pmtu 缺少取值" "null" 2; return 2; }; quic_disable_pmtu="$2"; shift 2 ;;
      --speed-test) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--speed-test 缺少取值" "null" 2; return 2; }; speed_test="$2"; shift 2 ;;
      --realm-uri) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--realm-uri 缺少取值" "null" 2; return 2; }; realm_uri="$2"; shift 2 ;;
      --realm-stun) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--realm-stun 缺少取值" "null" 2; return 2; }; realm_stun="$2"; shift 2 ;;
      --disable-udp) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--disable-udp 缺少取值" "null" 2; return 2; }; disable_udp="$2"; shift 2 ;;
      --udp-idle-timeout) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--udp-idle-timeout 缺少取值" "null" 2; return 2; }; udp_idle_timeout="$2"; shift 2 ;;
      --resolver) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--resolver 缺少取值" "null" 2; return 2; }; resolver="$2"; shift 2 ;;
      --sniff) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--sniff 缺少取值" "null" 2; return 2; }; sniff="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name' (a-z0-9_- , 1-24 位)" "null" 2; return 2; }
  if [[ -n "$cert" || -n "$key" ]]; then
    [[ -n "$cert" && -n "$key" ]] || { _json_fail INVALID_ARGUMENT "--cert 与 --key 必须同时提供" "null" 2; return 2; }
    [[ -z "$domain" ]] || { _json_fail INVALID_ARGUMENT "--domain 与 --cert/--key 二选一" "null" 2; return 2; }
  elif [[ -z "$domain" ]]; then
    _json_fail INVALID_ARGUMENT "需要 --domain（自签证书）或 --cert/--key（已有证书）" "null" 2; return 2
  fi
  [[ -n "$cert_mode" && ( -z "$cert" ) ]] && { _json_fail INVALID_ARGUMENT "--cert-mode 只能与 --cert/--key 一起用" "null" 2; return 2; }

  # ---- 端口跳跃: --hop 与 --hop-count 互斥 (同时给 → exit 2, 不猜用户意图) ----
  [[ -n "$hop" && -n "$hop_count" ]] && {
    _json_fail INVALID_ARGUMENT "--hop 与 --hop-count 互斥: --hop 是你自己填起止 (如 30000-31000), --hop-count 是只填个数让面板自动找空闲区间 (如 10); 二选一" "null" 2
    return 2; }
  [[ -n "$hop_base" && -z "$hop_count" ]] && {
    _json_fail INVALID_ARGUMENT "--hop-base 只能与 --hop-count 一起用" "null" 2; return 2; }
  if [[ -n "$hop_count" ]]; then
    [[ "$hop_count" =~ ^[0-9]+$ ]] && (( hop_count >= 1 && hop_count <= 100 )) || {
      _json_fail INVALID_ARGUMENT "--hop-count 应为 1-100 的整数 (当前 '$hop_count')" "null" 2; return 2; }
    [[ -n "$port" ]] && { [[ "$port" =~ ^[0-9]+$ ]] || { _json_fail INVALID_ARGUMENT "端口非法: '$port'" "null" 2; return 2; }; }
    _kctl_require_root || return $?
    _kctl_require_installed || return $?
    # 自动找区间: 只读探测, 唯一实现在面板 pick_free_hop_range (ss + TCP/UDP 双栈 bind)
    # 默认基准 = 10000-65000: 与用户「五位数以上」一致, 不再从 30000 起(那是面板交互的旧默认)
    local -a _pargs=(__pick_hop_range --count "$hop_count" --base "${hop_base:-10000-65000}")
    [[ -n "$port" ]] && _pargs+=(--start "$port")
    _hy2_machine_call "${_pargs[@]}"
    local prc=$?
    if [[ $prc -eq 7 ]]; then _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7; fi
    hop_pick="$_HY2_PAYLOAD"
    local pick_ok; pick_ok="$(_hy2_payload_field ok)"
    # _hy2_payload_field 把 JSON 布尔交给 python print → "True"/"False"; 两种写法都认
    if [[ "$pick_ok" != "true" && "$pick_ok" != "True" ]]; then
      local pcode pmsg; pcode="$(_hy2_payload_field code)"; pmsg="$(_hy2_payload_field message)"
      # 面板 / 探测脚本: 2 参数, 5 找不到连续空闲窗口 (CONFLICT) → 原样透给 PCC
      [[ "$pcode" == "CONFLICT" ]] || pcode="INVALID_ARGUMENT"
      local prc2=2; [[ "$pcode" == "CONFLICT" ]] && prc2=5
      _json_fail "$pcode" "${pmsg:-找不到连续空闲端口区间}" "${_HY2_PAYLOAD:-null}" "$prc2"
      return "$prc2"
    fi
    hop=$(printf '%s' "$_HY2_PAYLOAD" | python3 -c 'import json,sys;print(json.load(sys.stdin)["range"])' 2>/dev/null)
    [[ "$hop" =~ ^[0-9]+-[0-9]+$ ]] || { _json_fail INTERNAL "自动挑选端口区间失败: 面板返回里没有 range" "$_HY2_PAYLOAD" 1; return 1; }
  fi

  # ---- 端口跳跃区间: 格式/范围/跨度 (与面板 hop_validate_range strict 同规则, 先本地挡) ----
  local hop_start="" hop_end=""
  if [[ -n "$hop" ]]; then
    [[ "$hop" =~ ^[0-9]+-[0-9]+$ ]] || { _json_fail INVALID_ARGUMENT "端口跳跃区间格式应为 起始-结束 (如 30000-31000): '$hop'" "null" 2; return 2; }
    hop_start="${hop%%-*}"; hop_end="${hop##*-}"
    (( hop_start >= 1024 )) || { _json_fail INVALID_ARGUMENT "端口跳跃起始端口必须 ≥1024 (当前 $hop_start)" "null" 2; return 2; }
    (( hop_start <= hop_end )) || { _json_fail INVALID_ARGUMENT "端口跳跃区间起点大于终点: $hop" "null" 2; return 2; }
    (( hop_end <= 65535 )) || { _json_fail INVALID_ARGUMENT "端口跳跃结束端口必须 ≤65535 (当前 $hop_end)" "null" 2; return 2; }
    (( hop_end - hop_start <= 10000 )) || { _json_fail INVALID_ARGUMENT "端口跳跃跨度过大: $((hop_end - hop_start)) 个端口 (上限 10000)" "null" 2; return 2; }
    if [[ -z "$port" ]]; then port="$hop_start"
    elif [[ "$port" != "$hop_start" ]]; then
      _json_fail INVALID_ARGUMENT "--port ($port) 与 --hop 起点 ($hop_start) 不一致: 端口跳跃时主监听端口恒为区间起点, 请把 --port 设为 $hop_start 或省略" "null" 2
      return 2
    fi
  fi
  [[ "$port" =~ ^[0-9]+$ ]] || { _json_fail INVALID_ARGUMENT "缺少或非法 --port: '$port' (给了 --hop 时可省略, 取区间起点)" "null" 2; return 2; }

  # ---- ECH: 三种模式 off|own|public (--ech on|off 是兼容别名: on == own) ----
  #   off   : 不写 ech 块 (默认; 内核 v2.12.3 支持但必须自己生成密钥, 没有"默认 ECH")
  #   own   : hysteria ech 生成自有密钥对 → 服务端 ech.keyPath, 客户端拿 configList
  #   public: 自有密钥对 + 校验 --ech-domain 的 HTTPS 记录里发布的 ech= 就是本节点这把
  #           (别人的公开 ECH 私钥不在你手里 → 服务端解不开, 面板会拒绝)
  case "${ech:-off}" in
    on|off) ech="${ech:-off}" ;;
    *) _json_fail INVALID_ARGUMENT "--ech 只允许 on|off (当前 '$ech')" "null" 2; return 2 ;;
  esac
  [[ "$ech" == "on" && "$ech_mode" == "off" ]] && {
    _json_fail INVALID_ARGUMENT "--ech on 与 --ech-mode off 互相矛盾: 二选一" "null" 2; return 2; }
  case "${ech_mode:-}" in
    ""|off|own|public) ;;
    *) _json_fail INVALID_ARGUMENT "--ech-mode 只允许 off|own|public (当前 '$ech_mode')" "null" 2; return 2 ;;
  esac
  # 归一: mode 为空时由 --ech 推导
  if [[ -z "$ech_mode" ]]; then
    [[ "$ech" == "on" ]] && ech_mode="own" || ech_mode="off"
  fi
  [[ "$ech_mode" != "off" ]] && ech="on"
  if [[ "$ech_mode" == "public" && -z "$ech_domain" ]]; then
    _json_fail INVALID_ARGUMENT "--ech-mode public 必须给 --ech-domain <你实际连的域名, 其 HTTPS 记录里要有 ech=>" "null" 2; return 2
  fi
  for _d in "$ech_domain" "$ech_public_name"; do
    [[ -n "$_d" ]] || continue
    [[ "$_d" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { _json_fail INVALID_ARGUMENT "域名非法: '$_d'" "null" 2; return 2; }
  done
  if [[ "$ech_mode" == "off" && ( -n "$ech_domain" || -n "$ech_public_name" ) ]]; then
    _json_fail INVALID_ARGUMENT "--ech-domain/--ech-public-name 需要 --ech-mode own|public (当前 off)" "null" 2; return 2
  fi
  if [[ -n "$ech_public_name" && "$ech_mode" == "off" ]]; then
    _json_fail INVALID_ARGUMENT "--ech-public-name 需要 --ech-mode own|public" "null" 2; return 2
  fi

  # ---- 拥塞控制: 内核只认 type=bbr|reno, bbrProfile=standard|aggressive|conservative ----
  case "${congestion:-}" in
    ""|bbr|reno) ;;
    *) _json_fail INVALID_ARGUMENT "--congestion 只允许 bbr|reno (当前 '$congestion')" "null" 2; return 2 ;;
  esac
  case "${bbr_profile:-}" in
    "") ;;
    standard|aggressive|conservative)
      [[ "$congestion" == "bbr" ]] || { _json_fail INVALID_ARGUMENT "--bbr-profile 只能与 --congestion bbr 一起用" "null" 2; return 2; } ;;
    *) _json_fail INVALID_ARGUMENT "--bbr-profile 只允许 standard|aggressive|conservative (当前 '$bbr_profile')" "null" 2; return 2 ;;
  esac

  # ---- 监听地址: 空 = 双栈 wildcard (":端口"); 可给 :: / 0.0.0.0 / 具体 IPv4|IPv6 ----
  if [[ -n "$listen_host" ]]; then
    listen_host="${listen_host#[}"; listen_host="${listen_host%]}"
    local _ok=1
    python3 -c 'import ipaddress,sys
try: ipaddress.ip_address(sys.argv[1])
except Exception: raise SystemExit(1)' "$listen_host" 2>/dev/null || _ok=0
    (( _ok == 1 )) || {
      _json_fail INVALID_ARGUMENT "--listen-host 非法: '$listen_host' (只接受 :: / 0.0.0.0 / IPv4 / IPv6 字面量)" "null" 2; return 2; }
  fi

  # ---- 证书安装模式 (默认 auto: 续期目录直引, 其它复制) ----
  case "${cert_mode:-auto}" in
    copy|link|auto) cert_mode="${cert_mode:-auto}" ;;
    *) _json_fail INVALID_ARGUMENT "--cert-mode 只允许 copy|link|auto (当前 '$cert_mode')" "null" 2; return 2 ;;
  esac

  _kctl_require_root || return $?
  _kctl_require_installed || return $?

  # 用数组传参: 避免 ${x:+--opt "$x"} 展开后被空白二次分词
  local -a _hargs=(__node_create --name "$name" --port "$port")
  [[ -n "$domain" ]] && _hargs+=(--domain "$domain")
  [[ -n "$cert" ]] && _hargs+=(--cert "$cert" --key "$key")
  [[ -n "$obfs" ]] && _hargs+=(--obfs "$obfs")
  [[ -n "$bw" ]] && _hargs+=(--bandwidth "$bw")
  [[ -n "$hop" ]] && _hargs+=(--hop "$hop")
  [[ "$ech" == "on" ]] && _hargs+=(--ech on)
  [[ -n "$ech_domain" ]] && _hargs+=(--ech-domain "$ech_domain")
  [[ -n "$ech_mode" ]] && _hargs+=(--ech-mode "$ech_mode")
  [[ -n "$ech_public_name" ]] && _hargs+=(--ech-public-name "$ech_public_name")
  [[ -n "$congestion" ]] && _hargs+=(--congestion "$congestion")
  [[ -n "$bbr_profile" ]] && _hargs+=(--bbr-profile "$bbr_profile")
  [[ -n "$cert" ]] && _hargs+=(--cert-mode "$cert_mode")
  [[ -n "$listen_host" ]] && _hargs+=(--listen-host "$listen_host")
  [[ -n "$masq_type" ]] && _hargs+=(--masq-type "$masq_type")
  [[ -n "$masq_dir" ]] && _hargs+=(--masq-dir "$masq_dir")
  [[ -n "$obfs_type" ]] && _hargs+=(--obfs-type "$obfs_type")
  [[ -n "$mimic" ]] && _hargs+=(--mimic "$mimic")
  [[ -n "$quic_max_idle" ]] && _hargs+=(--quic-max-idle "$quic_max_idle")
  [[ -n "$quic_disable_pmtu" ]] && _hargs+=(--quic-disable-pmtu "$quic_disable_pmtu")
  [[ -n "$speed_test" ]] && _hargs+=(--speed-test "$speed_test")
  [[ -n "$realm_uri" ]] && _hargs+=(--realm-uri "$realm_uri")
  [[ -n "$realm_stun" ]] && _hargs+=(--realm-stun "$realm_stun")
  [[ -n "$disable_udp" ]] && _hargs+=(--disable-udp "$disable_udp")
  [[ -n "$udp_idle_timeout" ]] && _hargs+=(--udp-idle-timeout "$udp_idle_timeout")
  [[ -n "$resolver" ]] && _hargs+=(--resolver "$resolver")
  [[ -n "$sniff" ]] && _hargs+=(--sniff "$sniff")
  _hy2_machine_call "${_hargs[@]}"
  local prc=$?
  # _hy2_machine_call 只在缺面板时返回 7; 面板自己的退出码在 _HY2_RC 里
  [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
  if [[ $prc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code; code="$(_hy2_payload_field code)"
    [[ -z "$code" ]] && code="INTERNAL"
    local msg; msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    # 面板 rc: 1 校验/内部, 2 参数, 5 冲突 → 与 kctl 退出码一致
    local rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8          # timeout(1) → 8 超时
    # 注意: 不能用 `A && _json_fail || _json_fail` —— _json_fail 会返回 rc(非0), 会二次输出
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  # 把自动挑选端口区间的探测细节 (选中区间/被跳过候选/扫描耗时) 并进返回
  if [[ -n "${hop_pick:-}" ]]; then
    _HY2_PAYLOAD=$(python3 - "$_HY2_PAYLOAD" "$hop_pick" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1]); p = json.loads(sys.argv[2])
except Exception:
    print(sys.argv[1]); raise SystemExit(0)
d["hop_pick"] = p
print(json.dumps(d, ensure_ascii=False))
PY
)
  fi
  _kctl_emit "$_HY2_PAYLOAD" "created"
}

_kctl_cmd_node_delete() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  [[ "$name" == "default" ]] && { _json_fail CONFLICT "default 节点不通过 kctl 删除（走面板卸载流程）" "null" 5; return 5; }

  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  _hy2_machine_call __node_delete --name "$name"
  local prc=$?
  # _hy2_machine_call 只在缺面板时返回 7; 面板自己的退出码在 _HY2_RC 里
  [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
  if [[ $prc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code; code="$(_hy2_payload_field code)"; [[ -z "$code" ]] && code="INTERNAL"
    local msg; msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    local rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8          # timeout(1) → 8 超时
    # 注意: 不能用 `A && _json_fail || _json_fail` —— _json_fail 会返回 rc(非0), 会二次输出
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  _kctl_emit "$_HY2_PAYLOAD" "deleted"   # 幂等: removed:false 也是 OK/exit 0
}

_kctl_cmd_node_ctl() {
  # $1=start|stop|restart; 其余 --name N
  # 服务控制转交面板机器入口 __node_start|__node_stop|__node_restart
  # （状态机在 hy2-panel-b.sh 的 node_ctl_core，唯一实现：必须轮询到 active 才算成功）
  local action="$1"; shift || true
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  local msg="ok"
  case "$action" in
    start)   msg="started" ;;
    stop)    msg="stopped" ;;
    restart) msg="restarted" ;;
  esac
  _kctl_shunt_machine "$msg" "__node_${action}" --name "$name"
}

_kctl_cmd_config_validate() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }

  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  _hy2_machine_call __config_validate --name "$name"
  local prc=$?
  # _hy2_machine_call 只在缺面板时返回 7; 面板自己的退出码在 _HY2_RC 里
  [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
  if [[ $prc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code; code="$(_hy2_payload_field code)"; [[ -z "$code" ]] && code="INTERNAL"
    local msg; msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    if [[ "$name" == "default" && "$code" == "NOT_FOUND" ]]; then
      msg="没有 default 节点（官方样本占位 config.yaml 已隔离或不存在，不是真节点）；用 server nodes 看现有节点名"
    fi
    local rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8          # timeout(1) → 8 超时
    # 注意: 不能用 `A && _json_fail || _json_fail` —— _json_fail 会返回 rc(非0), 会二次输出
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  _kctl_emit "$_HY2_PAYLOAD" "ok"     # data.ok = 配置是否合法; 命令本身成功即 exit 0
}

# ------------------------------------------------------------------ auth (只读)
# 列出节点 auth.userpass 里的用户名 —— **只列名, 绝不回显口令**。
# 唯一实现是面板 node_auth_summary()（机器入口 __auth_users）: kctl 不另写一份 YAML 解析,
# "按用户分流"的候选名单与 server nodes 的 auth.users[] 因此永远同源同口径。
# 用途: ① PCC 做「按用户分流」时给下拉候选; ② 运维核对"到底有哪些用户能用这个出口"。
_kctl_cmd_server_auth_users() {
  # 用法: server auth users list [--name N | --all]
  local name="" want_all=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --all)  want_all=1; shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  if [[ -n "$name" ]]; then
    _kctl_shunt_node_name_ok "$name" || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  fi
  _kctl_require_installed || return $?
  local etc; etc="$(_kctl_etc_dir)"
  local -a names=()
  if [[ -n "$name" ]]; then
    names=("$name")
  else
    local f b
    for f in "$etc"/*.yaml; do
      [[ -f "$f" ]] || continue
      b="$(basename -- "$f" .yaml)"
      if [[ "$b" == "config" ]]; then
        _kctl_placeholder_config "$f" && continue   # 样本占位不登记
        b="default"
      fi
      names+=("$b")
    done
    if [[ ${#names[@]} -eq 0 ]]; then
      _json_fail NOT_FOUND "没有任何节点配置: ${etc}/*.yaml" "null" 4; return 4
    fi
  fi
  local rows="" n auth file code msg erc
  for n in "${names[@]}"; do
    _hy2_machine_call __auth_users --name "$n"
    if [[ $? -eq 7 ]]; then
      _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
    fi
    code="$(_hy2_payload_field code)"
    if [[ -n "$code" ]]; then
      msg="$(_hy2_payload_field message)"
      if [[ -n "$name" ]]; then      # 点名要的那个节点不存在 → 直接失败, 不静默跳过
        erc=1
        case "$code" in NOT_FOUND) erc=4 ;; INVALID_ARGUMENT) erc=2 ;; esac
        _json_fail "$code" "${msg:-节点不存在: $n}" "null" "$erc"; return "$erc"
      fi
      continue
    fi
    auth="$(_hy2_payload_field auth)"
    [[ -n "$auth" && "$auth" != "null" ]] || auth='{"type":"","user_count":0,"users":[]}'
    file="$(_hy2_payload_field file)"
    rows+="${n}"$'\t'"${file}"$'\t'"${auth}"$'\n'
  done
  _kctl_emit "$(printf '%s' "$rows" | python3 -c '
import json, sys
nodes = []
for line in sys.stdin.read().splitlines():
    if not line.strip():
        continue
    parts = line.split("\t")
    if len(parts) < 3:
        continue
    name, path, raw = parts[0], parts[1], parts[2]
    try:
        a = json.loads(raw)
    except Exception:
        a = {"type": "", "user_count": 0, "users": []}
    nodes.append({"name": name, "file": path or None, "auth": a})
total = sum(int((n["auth"] or {}).get("user_count") or 0) for n in nodes)
print(json.dumps({"count": len(nodes), "user_total": total,
                  "mode": ("all" if not len(sys.argv) > 1 else sys.argv[1]),
                  "nodes": nodes}, ensure_ascii=False))
' "$([[ -n "$name" ]] && echo single || echo all)")" "ok"
}

# ------------------------------------------------------------------ shunt 写命令
# 分流写命令一律转交面板机器入口 (hy2-panel-b.sh __shunt_*)：
#   配置生成 / 备份 / 校验 / 重启都只有面板那一份实现（shunt_*_core），
#   kctl 只做参数校验 + 退出码映射 + 单行 JSON 包装。
_kctl_shunt_machine() {  # $1=成功消息; 其余=机器入口参数
  local okmsg="$1"; shift
  _hy2_machine_call "$@"
  local prc=$?
  # _hy2_machine_call 只在缺面板时返回 7; 面板自己的退出码在 _HY2_RC 里
  [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
  if [[ $prc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7
    return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code msg rc
    code="$(_hy2_payload_field code)"; [[ -z "$code" ]] && code="INTERNAL"
    msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8          # timeout(1) → 8 超时
    # 注意: 不能用 `A && _json_fail || _json_fail` —— _json_fail 返回 rc(非0), 会二次输出
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  _kctl_emit "$_HY2_PAYLOAD" "$okmsg"
}

_kctl_shunt_node_name_ok() {  # 与面板 sanitize_node_name 的合法集合一致
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]]
}

# ---- 出站名(tag)字符集: 与面板 shunt_tag_check() 同一套规则, kctl 侧只做快速失败 ----
#   权威闸在面板 shunt_outbound_add_core / shunt_rule_add_core / shunt_rule_del_core,
#   这里重复一份是为了在"还没调用面板"时就给出同样的 INVALID_ARGUMENT/exit 2。
#   依据(真实内核 v2.14.0 实测): ACL 解析器只认 Go 的 \w = [0-9A-Za-z_],
#   名字里带 - . @ : 空格 / + 或中文 → 内核 FATAL invalid syntax, 节点起不来。
_kctl_shunt_tag_desc() {
  printf 'ASCII 字母 A-Z a-z、数字 0-9、下划线 _'
}

_kctl_shunt_tag_msg() {  # $1=取值 $2=角色 [$3=1 允许内建名] → 非法时打印消息并返回 1
  local tag="${1:-}" what="${2:-出站名}" allow_builtin="${3:-0}" bad
  if [[ -z "$tag" ]]; then
    printf '%s不能为空。允许的字符集: %s（1-32 位）' "$what" "$(_kctl_shunt_tag_desc)"
    return 1
  fi
  if [[ "$tag" =~ [^A-Za-z0-9_] ]]; then
    bad=$(printf '%s' "$tag" | grep -ao '[^A-Za-z0-9_]' | tr -d '\n' | head -c 24)
    printf "%s含非法字符 '%s': '%s'。允许的字符集 = %s（1-32 位）; hysteria 的 ACL 解析器只认这一集; 连字符 -、点 .、@、冒号 :、空格、斜杠 /、加号 +、中文都会让内核 FATAL『invalid syntax』导致节点起不来。请改用例如 pccs5 / pcc_ccs_s5" \
      "$what" "$bad" "$tag" "$(_kctl_shunt_tag_desc)"
    return 1
  fi
  if (( ${#tag} > 32 )); then
    printf '%s过长: %d 字符（最多 32 位）。允许的字符集: %s' "$what" "${#tag}" "$(_kctl_shunt_tag_desc)"
    return 1
  fi
  if [[ "$allow_builtin" != "1" ]]; then
    case "$tag" in
      direct|reject|default)
        printf "%s '%s' 是内核内建名 (direct / reject / default), 不能作为新的出站名; 请换一个（允许的字符集: %s）" \
          "$what" "$tag" "$(_kctl_shunt_tag_desc)"
        return 1 ;;
    esac
  fi
  return 0
}

_kctl_shunt_rule_tag_prefix() {  # $1=规则文本/表达式 → 是 TAG(matcher:...) 形态则打印 TAG
  local v="${1:-}"
  if [[ "$v" =~ ^([^()[:space:]]+)\((domain|suffix|keyword|ip|regexp|geoip|geosite|all): ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  elif [[ "$v" =~ ^([^()[:space:]]+)\(all\)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
  return 0
}

_kctl_shunt_require_root_installed() {  # 写命令公共前置: root + 已安装
  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  return 0
}

_kctl_cmd_shunt_outbound_add() {
  local name="" tag="" typ="" addr="" port="" usr="" pwd=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --tag)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--tag 缺少取值" "null" 2; return 2; }; tag="$2"; shift 2 ;;
      --type) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--type 缺少取值" "null" 2; return 2; }; typ="$2"; shift 2 ;;
      --addr) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--addr 缺少取值" "null" 2; return 2; }; addr="$2"; shift 2 ;;
      --port) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--port 缺少取值" "null" 2; return 2; }; port="$2"; shift 2 ;;
      --user) [[ $# -ge 2 ]] || { _json_fail INVALID_ARGUMENT "--user 缺少取值" "null" 2; return 2; }; usr="$2"; shift 2 ;;
      --pass) [[ $# -ge 2 ]] || { _json_fail INVALID_ARGUMENT "--pass 缺少取值" "null" 2; return 2; }; pwd="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  _kctl_shunt_node_name_ok "$name" || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  [[ -n "$tag" ]] || { _json_fail INVALID_ARGUMENT "缺少 --tag（出站名）" "null" 2; return 2; }
  local tagmsg
  if ! tagmsg="$(_kctl_shunt_tag_msg "$tag" "出站名" 0)"; then
    _json_fail INVALID_ARGUMENT "$tagmsg" "null" 2; return 2
  fi
  case "$typ" in
    socks5|http) ;;
    "") _json_fail INVALID_ARGUMENT "缺少 --type（socks5|http）" "null" 2; return 2 ;;
    *) _json_fail INVALID_ARGUMENT "--type 只支持 socks5|http: '$typ'" "null" 2; return 2 ;;
  esac
  [[ -n "$addr" ]] || { _json_fail INVALID_ARGUMENT "缺少 --addr（代理主机名/IP）" "null" 2; return 2; }
  if [[ "$addr" == *"://"* || "$addr" == *[[:space:]]* ]]; then
    _json_fail INVALID_ARGUMENT "--addr 只写主机名/IP（不要协议前缀/空格；http 的 URL 由 user/pass 自动拼）: '$addr'" "null" 2
    return 2
  fi
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || { _json_fail INVALID_ARGUMENT "缺少或非法 --port: '$port'" "null" 2; return 2; }
  (( 10#$port >= 1 && 10#$port <= 65535 )) || { _json_fail INVALID_ARGUMENT "--port 越界: $port（应为 1-65535）" "null" 2; return 2; }

  _kctl_shunt_require_root_installed || return $?
  local -a _hargs=(__shunt_outbound_add --name "$name" --tag "$tag" --type "$typ" --addr "$addr" --port "$port")
  [[ -n "$usr" ]] && _hargs+=(--user "$usr")
  [[ -n "$pwd" ]] && _hargs+=(--pass "$pwd")
  _kctl_shunt_machine "added" "${_hargs[@]}"
}

_kctl_cmd_shunt_rule_add() {
  local name="" match="" value="" ob=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)     [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --match)    [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--match 缺少取值" "null" 2; return 2; }; match="$2"; shift 2 ;;
      --value)    [[ $# -ge 2 ]] || { _json_fail INVALID_ARGUMENT "--value 缺少取值" "null" 2; return 2; }; value="$2"; shift 2 ;;
      --outbound) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--outbound 缺少取值" "null" 2; return 2; }; ob="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  _kctl_shunt_node_name_ok "$name" || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  case "$match" in
    domain|keyword|ip|regexp|user) ;;
    "") _json_fail INVALID_ARGUMENT "缺少 --match（domain|keyword|ip|regexp|user）" "null" 2; return 2 ;;
    *) _json_fail INVALID_ARGUMENT "--match 只支持 domain|keyword|ip|regexp|user: '$match'" "null" 2; return 2 ;;
  esac
  if [[ "$match" == "user" ]]; then
    # 按用户分流: --value 是 auth.userpass 里的用户名, 会写进 `auth.id == "<名字>"` 表达式
    [[ -n "$value" ]] || { _json_fail INVALID_ARGUMENT "缺少 --value（用户名 / auth.id, 区分大小写）" "null" 2; return 2; }
    (( ${#value} <= 64 )) || { _json_fail INVALID_ARGUMENT "--value 用户名过长: ${#value} 字符（最多 64）" "null" 2; return 2; }
    [[ "$value" != *'"'* && "$value" != *'\'* && "$value" != *[[:cntrl:]]* ]] \
      || { _json_fail INVALID_ARGUMENT "--value 用户名不能含双引号 / 反斜杠 / 控制字符（它要写进 auth.id == \"...\" 表达式）: '$value'" "null" 2; return 2; }
  else
    [[ -n "$value" ]] || { _json_fail INVALID_ARGUMENT "缺少 --value（匹配表达式）" "null" 2; return 2; }
    [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] || { _json_fail INVALID_ARGUMENT "--value 不能含换行" "null" 2; return 2; }
  fi
  [[ -n "$ob" ]] || { _json_fail INVALID_ARGUMENT "缺少 --outbound（出站名 / direct / reject）" "null" 2; return 2; }
  local tagmsg
  if ! tagmsg="$(_kctl_shunt_tag_msg "$ob" "规则里的出站名" 1)"; then
    _json_fail INVALID_ARGUMENT "$tagmsg" "null" 2; return 2
  fi

  _kctl_shunt_require_root_installed || return $?
  _kctl_shunt_machine "added" __shunt_rule_add --name "$name" --match "$match" --value "$value" --outbound "$ob"
}

_kctl_cmd_shunt_rule_delete() {
  local name="" index="" value="" has_index=0 has_value=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)  [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --index) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--index 缺少取值" "null" 2; return 2; }; index="$2"; has_index=1; shift 2 ;;
      --value) [[ $# -ge 2 ]] || { _json_fail INVALID_ARGUMENT "--value 缺少取值" "null" 2; return 2; }; value="$2"; has_value=1; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  _kctl_shunt_node_name_ok "$name" || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  (( has_index + has_value == 1 )) || { _json_fail INVALID_ARGUMENT "--index 与 --value 必须且只能给一个" "null" 2; return 2; }
  if (( has_index )); then
    [[ "$index" =~ ^[0-9]{1,6}$ ]] && (( 10#$index >= 1 )) \
      || { _json_fail INVALID_ARGUMENT "--index 非法: '$index'（从 1 开始）" "null" 2; return 2; }
  else
    [[ -n "$value" ]] || { _json_fail INVALID_ARGUMENT "--value 不能为空" "null" 2; return 2; }
    local vtag tagmsg
    vtag="$(_kctl_shunt_rule_tag_prefix "$value")"
    if [[ -n "$vtag" ]] && ! tagmsg="$(_kctl_shunt_tag_msg "$vtag" "规则里的出站名" 1)"; then
      _json_fail INVALID_ARGUMENT "$tagmsg；如需删除历史遗留的非法出站名规则, 请改用 --index <编号> 按编号删除 (编号见 server shunt show)" "null" 2
      return 2
    fi
  fi

  _kctl_shunt_require_root_installed || return $?
  local -a _hargs=(__shunt_rule_del --name "$name")
  if (( has_index )); then _hargs+=(--index "$index"); else _hargs+=(--value "$value"); fi
  _kctl_shunt_machine "removed" "${_hargs[@]}"
}

_kctl_cmd_shunt_apply() {
  local name="" backup="" has_backup=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)   [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --backup) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--backup 缺少取值" "null" 2; return 2; }; backup="$2"; has_backup=1; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  _kctl_shunt_node_name_ok "$name" || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  if (( has_backup )); then
    [[ -f "$backup" && -s "$backup" ]] || { _json_fail INVALID_ARGUMENT "--backup 不是存在的非空文件: $backup" "null" 2; return 2; }
  fi

  _kctl_shunt_require_root_installed || return $?
  local -a _hargs=(__shunt_apply --name "$name")
  (( has_backup )) && _hargs+=(--backup "$backup")
  # 机器入口返回 0=APPLIED / 1=失败(五态之一, code 在 payload 里) → _kctl_shunt_machine
  # 会把 code/errors/log_tail 原样放进 data 并透传 exit 1 (ROLLED_BACK / ROLLBACK_FAILED 同理)
  _kctl_shunt_machine "applied" "${_hargs[@]}"
}

_kctl_cmd_shunt_clear() {
  local name="" guard=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --yes-i-mean-it) guard=1; shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  _kctl_shunt_node_name_ok "$name" || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  # 清空不可逆: 必须显式带护栏参数
  (( guard == 1 )) || { _json_fail INVALID_ARGUMENT "清空分流是不可逆操作, 必须带 --yes-i-mean-it" "null" 2; return 2; }

  _kctl_shunt_require_root_installed || return $?
  _kctl_shunt_machine "cleared" __shunt_clear --name "$name" --yes-i-mean-it
}

_kctl_cmd_lifecycle() {  # $1=install|uninstall; 其余原样交给面板机器入口
  local action="$1"; shift || true
  case "$action" in
    install|uninstall) ;;
    *) _json_fail INVALID_ARGUMENT "未知生命周期动作: $action (仅 install|uninstall)" "null" 2; return 2 ;;
  esac
  _kctl_require_root || return $?
  _hy2_machine_call "__${action}" "$@"
  local spawn_rc=$?
  local prc="${_HY2_RC:-1}"
  if [[ $spawn_rc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7
    return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code; code="$(_hy2_payload_field code)"; [[ -z "$code" ]] && code="INTERNAL"
    local msg; msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    local rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  local ok; ok="$(_hy2_payload_field ok)"
  if [[ "$ok" != "true" && "$ok" != "True" ]]; then
    local code; code="$(_hy2_payload_field code)"; [[ -z "$code" ]] && code="INTERNAL"
    local msg; msg="$(_hy2_payload_field message)"; [[ -z "$msg" ]] && msg="生命周期命令失败"
    local rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    return "$rc"
  fi
  local msg="ok"
  [[ "$action" == "install" ]] && msg="installed"
  [[ "$action" == "uninstall" ]] && msg="uninstalled"
  _kctl_emit "$_HY2_PAYLOAD" "$msg"
  return 0
}

_kctl_server() {
  local sub="${1:-}"; [[ $# -gt 0 ]] && shift || true
  case "$sub" in
    install) _kctl_cmd_lifecycle install "$@" ;;
    uninstall) _kctl_cmd_lifecycle uninstall "$@" ;;
    nodes)  _kctl_cmd_server_nodes ;;
    doctor) _kctl_cmd_server_doctor "$@" ;;
    certs)  _kctl_cmd_server_certs ;;
    auth)   # 只读: 节点 auth.userpass 的用户名 (server auth users list)
      local aop="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$aop" in
        users)
          local aop2="${1:-}"; [[ $# -gt 0 ]] && shift || true
          case "$aop2" in
            list|"") _kctl_cmd_server_auth_users "$@" ;;
            add)
              local name="" user="" password=""
              while [[ $# -gt 0 ]]; do
                case "$1" in
                  --name) name="$2"; shift 2 ;;
                  --user) user="$2"; shift 2 ;;
                  --password) password="$2"; shift 2 ;;
                  *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
                esac
              done
              [[ -n "$name" && -n "$user" && -n "$password" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name/--user/--password" "null" 2; return 2; }
              _hy2_machine_call __auth_user_add --name "$name" --user "$user" --password "$password"
              local prc=$?; [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
              if [[ $prc -ne 0 ]]; then _json_fail INTERNAL "添加用户失败" "null" "$prc"; return "$prc"; fi
              _json_ok "{"name":$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$name"),"user":$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$user")}" ;;
            remove)
              local name="" user=""
              while [[ $# -gt 0 ]]; do
                case "$1" in
                  --name) name="$2"; shift 2 ;;
                  --user) user="$2"; shift 2 ;;
                  *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
                esac
              done
              [[ -n "$name" && -n "$user" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name/--user" "null" 2; return 2; }
              _hy2_machine_call __auth_user_remove --name "$name" --user "$user"
              local prc=$?; [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
              if [[ $prc -ne 0 ]]; then _json_fail INTERNAL "删除用户失败" "null" "$prc"; return "$prc"; fi
              _json_ok "{"name":$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$name"),"user":$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$user")}" ;;
            *) _json_fail INVALID_ARGUMENT "未知操作: server auth users $aop2 (list|add|remove)" "null" 2 ;;
          esac ;;
        "") _json_fail INVALID_ARGUMENT "缺少操作: server auth users list" "null" 2 ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server auth $aop (仅 users list)" "null" 2 ;;
      esac ;;
    ports)  # 只读: 连续空闲端口探测 (供 PCC 填个数自动挑)
      local op="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$op" in
        free) _kctl_cmd_server_ports_free "$@" ;;
        "") _json_fail INVALID_ARGUMENT "缺少操作: server ports {free}" "null" 2 ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server ports $op (仅 free 只读)" "null" 2 ;;
      esac ;;
    firewall)  # 无子命令 = 只读探测; status/plan = 只读治理/预览; allow|deny = 唯一会改主机防火墙的两个写命令
      local fwop="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$fwop" in
        status) _kctl_cmd_server_firewall_status "$@" ;;
        plan)   _kctl_cmd_server_firewall_plan "$@" ;;
        allow)  _kctl_cmd_server_firewall_op allow "$@" ;;
        deny)   _kctl_cmd_server_firewall_op deny "$@" ;;
        "")     _kctl_cmd_server_firewall ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server firewall $fwop (status/plan 只读 / allow --port P / deny --port P)" "null" 2 ;;
      esac ;;
    node)
      local op="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$op" in
        create)         _kctl_cmd_node_create "$@" ;;
        set-endpoint)
          # Argo attach 契约命令：HY2 是 UDP/QUIC，物理上不能进
          # Cloudflare 隧道。明确 UNSUPPORTED(3)，绝不假装改了端点。
          _json_fail UNSUPPORTED "Hysteria2 是 UDP/QUIC，Argo/Cloudflare 隧道只转发 HTTP 系传输，节点不能挂隧道域名，请走直连" "null" 3 ;;
        export)         _kctl_cmd_node_export "$@" ;;
        delete|remove)  _kctl_cmd_node_delete "$@" ;;
        start)          _kctl_cmd_node_ctl start "$@" ;;
        stop)           _kctl_cmd_node_ctl stop "$@" ;;
        restart)        _kctl_cmd_node_ctl restart "$@" ;;
        "") _json_fail INVALID_ARGUMENT "缺少操作: server node {create|delete|start|stop|restart|export|set-endpoint}" "null" 2 ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server node $op (create|delete|start|stop|restart|export|set-endpoint)" "null" 2 ;;
      esac ;;
    stats)  # 用量数据开关（hysteria2 的 trafficStats）: status 只读 / enable / disable
      local sop="${1:-status}"; [[ $# -gt 0 ]] && shift || true
      case "$sop" in
        status|"") _kctl_cmd_server_stats_status "$@" ;;
        enable)    _kctl_stats_enable "$@" ;;
        disable)   _kctl_stats_disable "$@" ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server stats $sop（status 只读 / enable / disable）" "null" 2 ;;
      esac ;;
    config)
      local op="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$op" in
        validate) _kctl_cmd_config_validate "$@" ;;
        "") _json_fail INVALID_ARGUMENT "缺少操作: server config {validate}" "null" 2 ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server config $op (validate)" "null" 2 ;;
      esac ;;
    upgrade) _kctl_cmd_server_upgrade "$@" ;;
    relay)   # 中继: list/probe 只读; mapping add|remove|list 与 apply 是写命令(转交面板)
      local op="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$op" in
        list)  _kctl_cmd_relay_list "$@" ;;
        probe) _kctl_cmd_relay_probe "$@" ;;
        mapping)
          local op2="${1:-}"; [[ $# -gt 0 ]] && shift || true
          case "$op2" in
            add)    _kctl_cmd_relay_mapping_add "$@" ;;
            remove|delete|rm) _kctl_cmd_relay_mapping_remove "$@" ;;
            list)   _kctl_cmd_relay_mapping_list "$@" ;;
            "") _json_fail INVALID_ARGUMENT "缺少操作: server relay mapping {list|add|remove}" "null" 2 ;;
            *) _json_fail INVALID_ARGUMENT "未知操作: server relay mapping $op2 (list|add|remove)" "null" 2 ;;
          esac ;;
        server)
          # 中继**服务端**（relay-server.conf）: show 只读 / set 写（PCC 向导第 1 步）
          local op3="${1:-}"; [[ $# -gt 0 ]] && shift || true
          case "$op3" in
            show) _kctl_cmd_relay_server_show "$@" ;;
            set)  _kctl_cmd_relay_server_set "$@" ;;
            "") _json_fail INVALID_ARGUMENT "缺少操作: server relay server {show|set}" "null" 2 ;;
            *) _json_fail INVALID_ARGUMENT "未知操作: server relay server $op3 (show 只读 / set 写)" "null" 2 ;;
          esac ;;
        apply) _kctl_cmd_relay_apply "$@" ;;
        "") _json_fail INVALID_ARGUMENT "缺少操作: server relay {list|mapping list|mapping add|mapping remove|relay server show|relay server set|apply|probe}" "null" 2 ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server relay $op (list 汇总 / mapping list|add|remove / server show|set / apply 下发 / probe 本机探测)" "null" 2 ;;
      esac ;;
    shunt)   # 某节点的 ACL/outbounds: show 只读, 其余写命令转交面板 shunt_*_core
      local op="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$op" in
        show) _kctl_cmd_shunt_show "$@" ;;
        outbound)
          local op2="${1:-}"; [[ $# -gt 0 ]] && shift || true
          case "$op2" in
            add) _kctl_cmd_shunt_outbound_add "$@" ;;
            "") _json_fail INVALID_ARGUMENT "缺少操作: server shunt outbound {add}" "null" 2 ;;
            *) _json_fail INVALID_ARGUMENT "未知操作: server shunt outbound $op2 (add)" "null" 2 ;;
          esac ;;
        rule)
          local op2="${1:-}"; [[ $# -gt 0 ]] && shift || true
          case "$op2" in
            add)           _kctl_cmd_shunt_rule_add "$@" ;;
            delete|remove) _kctl_cmd_shunt_rule_delete "$@" ;;
            "") _json_fail INVALID_ARGUMENT "缺少操作: server shunt rule {add|delete}" "null" 2 ;;
            *) _json_fail INVALID_ARGUMENT "未知操作: server shunt rule $op2 (add|delete)" "null" 2 ;;
          esac ;;
        apply) _kctl_cmd_shunt_apply "$@" ;;
        clear) _kctl_cmd_shunt_clear "$@" ;;
        "") _json_fail INVALID_ARGUMENT "缺少操作: server shunt {show|outbound add|rule add|rule delete|apply|clear}" "null" 2 ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server shunt $op (show|outbound add|rule add|rule delete|apply|clear)" "null" 2 ;;
      esac ;;
    "") _json_fail INVALID_ARGUMENT "缺少子命令: server {doctor|nodes|certs|firewall|ports free|node|config|stats|relay|shunt}" "null" 2 ;;
    *) _json_fail INVALID_ARGUMENT "未知 server 子命令: $sub (doctor|nodes|certs|firewall[ allow|deny]|ports free|auth users list|node|config|stats[ status|enable|disable]|relay[ list|mapping|apply|probe]|shunt)" "null" 2 ;;
  esac
}


# ================================================================== 内核升级 (server upgrade)
# ------------------------------------------------------------------ 设计说明
# `kctl server upgrade` = 内核版本升级的**一份可复用状态机**：
#     备份 → 下载 → 校验 sha256 → 配置预检 → 原子替换 → daemon-reload →
#     逐个重启 active 单元 → 每个都验证（is-active 稳定 1.5s + 端口在听）→
#     成功 / 任一步失败则**自动回退到旧二进制并复核回到升级前状态**
#
# 为什么在 kctl 里实现，而不是转交面板：
#   面板的「4.系统与内核 → 1.内核安装/升级」(hy2-panel-b.sh:update_hysteria()) 只有
#   `bash <(curl get.hy2.sh)` + 无脑重启，**不备份、不校验、不回退** —— 新内核把节点
#   弄挂了只能手工救。2026-12-07 在 server-a 上手工做过一次 2.12.3→2.14.0（45s、单节点
#   断流 ~2.5s、靠一份手写回滚脚本兜底），这套流程就是那次经验的固化。
#   面板那条交互菜单**保留不动**（human 入口；它不会自动升级，也不会假装能回退）。
#
# 终态五态（data.code —— PCC 按它分三种颜色显示，不在前端重新推断）：
#   OK               升级成功：全部受影响单元 active + 首端口在听
#   NOOP             目标产物与当前二进制 sha256 相同（同版本重装）→ 不下载、不替换、不重启
#   PREFLIGHT_FAILED 下载 / 校验 / 预检 / 备份 阶段失败 → **生产一根汗毛都没动**
#   ROLLED_BACK      替换后重启或验证失败 → 已自动回退旧二进制，且单元复核回到升级前状态
#   ROLLBACK_FAILED  回退也失败 → 必须人工；data.manual_commands 给可直接粘贴的命令
#
# 退出码：0 OK|NOOP / 2 参数 / 3 不支持(架构、无 systemd) / 4 版本不存在 /
#         5 冲突(降级被拒、预检拒、校验失败、并发升级) / 6 非 root / 7 缺依赖(含取不到上游) /
#         8 超时 / 1 ROLLED_BACK|ROLLBACK_FAILED|内部
# ★ 绝不自动升级：只有显式 `kctl server upgrade` 才会动 /usr/local/bin/hysteria。
# ★ 校验 sha256 是硬门槛：上游既没 asset digest 也没有 hashes.txt → 拒绝安装（不"大概相等"）。
#   本地文件（--from-file）没有上游 digest 可比对，如实标注 verify.mode=local-file。
#
# 演练/镜像挂钩（生产不需要设置，全部只影响升级命令本身）：
#   HY2_UPGRADE_ASSET_URL   覆盖下载地址（演练用：指向错误产物即可验证"校验失败会中止"）
#   HY2_UPGRADE_API         上游 API 基址（默认 api.github.com/repos/apernet/hysteria）
#   HY2_UPGRADE_BAK_DIR     备份目录（默认 /tmp/hy2-kernel-backup）
#   HY2_UPGRADE_PROGRESS    进度 JSONL 落点（同 --progress-file；PCC 靠它显示进度）

# 上游产物按 uname -m 命名：hysteria-linux-<arch>（不是 tar.gz，是裸二进制）
_kctl_upgrade_arch() {
  case "$(uname -m 2>/dev/null || true)" in
    x86_64|amd64)        printf 'amd64' ;;
    aarch64|arm64)       printf 'arm64' ;;
    armv7l|armv7|arm)    printf 'arm' ;;
    armv6l)              printf 'armv5' ;;
    i386|i486|i586|i686) printf '386' ;;
    riscv64)             printf 'riscv64' ;;
    loongarch64|loong64) printf 'loong64' ;;
    s390x)               printf 's390x' ;;
    mipsle)              printf 'mipsle' ;;
    mips64le|mips64)     printf 'mips64le' ;;
    *)                   printf '' ;;
  esac
}

_kctl_upgrade_now_ms() {  # 毫秒时间戳（date 的 %N 不可用时退化为秒*1000）
  local n
  n="$(date +%s%N 2>/dev/null || true)"
  [[ "$n" =~ ^[0-9]+$ ]] || { printf '%s000' "$(date +%s)"; return 0; }
  printf '%s' "$((n / 1000000))"
}

_kctl_upgrade_stamp() { date -u +%Y%m%dT%H%M%SZ 2>/dev/null || date +%Y%m%d%H%M%S; }

_kctl_upgrade_sha() {  # $1=文件 → sha256 小写；失败返回空
  [[ -f "$1" ]] || return 0
  sha256sum "$1" 2>/dev/null | awk '{print tolower($1)}'
}

_kctl_upgrade_ver_of_bin() {  # $1=二进制 → 2.14.0 / 空
  [[ -n "$1" && -f "$1" ]] || return 0
  "$1" version 2>/dev/null | sed -n 's/^Version:[[:space:]]*//p' | head -n1 \
    | sed 's/^v//' | tr -d '\r'
}

# 进度事件（JSONL）。PCC 每 300ms 读一次显示"现在做到哪一步"；不传 --progress-file
# 时整个函数是空操作（不产生任何文件）。
_kctl_upgrade_progress() {  # $1=stage $2=pct $3=detail
  [[ -n "${_UP_PROGRESS:-}" ]] || return 0
  python3 - "$_UP_PROGRESS" "$1" "${2:-0}" "${3:-}" <<'PY' 2>/dev/null || true
import json, sys, time
path, stage, pct, detail = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
line = json.dumps({"ts": round(time.time(), 3), "stage": stage,
                   "pct": int(pct), "detail": detail}, ensure_ascii=False)
with open(path, "a", encoding="utf-8") as fh:
    fh.write(line + "\n")
PY
}

_kctl_upgrade_add_error() {  # $1=一行错误 → 进 errors.json（多种失败都往里堆）
  [[ -n "${_UP_WORK:-}" ]] || return 0
  printf '%s\n' "$1" >>"$_UP_WORK/errors.txt" 2>/dev/null || true
}

# ---- 受影响单元清单：hysteria-server.service(default) + hysteria-server@<name>.service ----
#   `--all` 才能看到 inactive/dead 的实例（server-a 上 rnhy2no 就是停着的）：
#   停着的**不重启**，但状态要记录 —— 回退后要能核对它仍然是停着的（升级不改用户意图）。
_kctl_upgrade_units_list() {
  local u
  # 无真 default 节点(样本占位/无 config.yaml)时裸单元不进升级重启清单:
  # 它是官方模板残留, 重启只会 failed 并污染升级结论。
  local _etc="${HY2_ETC:-/etc/hysteria}"
  [[ -n "${HY2_ROOT:-}" ]] && _etc="$HY2_ROOT/etc/hysteria"
  local _bare_ok=0
  if [[ -f "$_etc/config.yaml" ]] && ! _kctl_placeholder_config "$_etc/config.yaml"; then
    _bare_ok=1
  fi
  if [[ -n "${HY2_ROOT:-}" ]]; then
    for u in "$HY2_ROOT"/etc/systemd/system/hysteria-server*.service; do
      [[ -f "$u" ]] || continue
      [[ "$(basename -- "$u")" == "hysteria-server.service" && "$_bare_ok" -eq 0 ]] && continue
      basename "$u" .service
    done 2>/dev/null | sort -u
    return 0
  fi
  {
    if [[ "$_bare_ok" -eq 1 ]]; then
      systemctl list-units 'hysteria-server.service' --all --no-legend --no-pager 2>/dev/null \
        | awk '{print $1}'
    fi
    systemctl list-units 'hysteria-server@*.service' --all --no-legend --no-pager 2>/dev/null \
      | awk '{print $1}'
    # list-units 只列"已加载"的：磁盘上可能存在还没被加载的实例单元
    ls /etc/systemd/system/hysteria-server@*.service 2>/dev/null | xargs -r -n1 basename 2>/dev/null
  } | sed 's/\.service$//' | grep -aE '^hysteria-server(@[a-z0-9][a-z0-9_-]*)?$' | sort -u
}

_kctl_upgrade_unit_state() {  # $1=unit(不带 .service) → active/inactive/failed/unknown
  [[ -n "${HY2_ROOT:-}" ]] && { printf 'unknown'; return 0; }
  local s
  s="$(systemctl is-active "$1.service" 2>/dev/null | head -n1 | tr -d '\r\n')"
  [[ -n "$s" ]] || s="unknown"
  printf '%s' "$s"
}

_kctl_upgrade_unit_pid() {
  [[ -n "${HY2_ROOT:-}" ]] && { printf '0'; return 0; }
  systemctl show -p MainPID --value "$1.service" 2>/dev/null | head -n1 | tr -d '\r\n'
}

# 单元 → 节点名（default 单元 = config.yaml = 节点名 "default"，与面板 node_file 口径一致）
_kctl_upgrade_unit_node() {
  local u="$1"
  if [[ "$u" == "hysteria-server" ]]; then printf 'default'; return 0; fi
  printf '%s' "${u#hysteria-server@}"
}

# UDP 端口是否真的在监听（hysteria 只开 UDP/QUIC）。
# 用 /proc/net/udp{6} 而不是 ss：ss 在精简系统上可能没有，/proc 一定在。
# 返回 0 在听 / 1 没在听 / 2 判不了（两者都读不到）。
_kctl_upgrade_port_listening() {  # $1=port
  python3 - "$1" <<'PY' 2>/dev/null
import sys
port = int(sys.argv[1])
found = False
seen = False
for path in ("/proc/net/udp", "/proc/net/udp6"):
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except OSError:
        continue
    seen = True
    for line in lines[1:]:
        f = line.split()
        if len(f) < 4 or ":" not in f[1]:
            continue
        try:
            p = int(f[1].rsplit(":", 1)[1], 16)
        except ValueError:
            continue
        if p == port:
            found = True
            break
if not seen:
    raise SystemExit(2)
raise SystemExit(0 if found else 1)
PY
}

# 轮询 systemctl is-active，直到 active+MainPID≠0 **稳定 stable_ms 毫秒**。
# 为什么不能只看 systemctl restart 的返回码：进程可能起来就 FATAL 退出
# （shunt apply / node start 踩过同一个坑），必须"看到它稳住了"。
_kctl_upgrade_wait_active() {  # $1=unit $2=stable_ms $3=timeout_s
  local unit="$1" stable="${2:-1500}" tmo="${3:-25}"
  local deadline stable_since="" now pid st
  deadline=$(( $(_kctl_upgrade_now_ms) + tmo * 1000 ))
  while :; do
    st="$(_kctl_upgrade_unit_state "$unit")"
    pid="$(_kctl_upgrade_unit_pid "$unit")"
    if [[ "$st" == "active" && -n "$pid" && "$pid" != "0" ]]; then
      [[ -n "$stable_since" ]] || stable_since="$(_kctl_upgrade_now_ms)"
      now="$(_kctl_upgrade_now_ms)"
      (( now - stable_since >= stable )) && return 0
    else
      stable_since=""
      # failed / inactive(dead) 是终态：再等也不会自己变 active（单元没有 Restart=），
      # 立刻判失败，别让用户对着一个已经崩掉的单元空等 25s 超时。
      [[ "$st" == "failed" ]] && return 1
    fi
    now="$(_kctl_upgrade_now_ms)"
    (( now >= deadline )) && return 1
    sleep 0.2
  done
}

_kctl_upgrade_kernel_log() {  # $1=unit → journalctl 原文尾部（去颜色）
  [[ -n "${HY2_ROOT:-}" ]] && return 0
  journalctl -u "$1.service" -n 25 --no-pager -o cat 2>/dev/null \
    | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' 2>/dev/null | tail -n 20
}

# 预检候选：把 listen 换成一段空闲高位端口（只看"新二进制能不能解析这份 yaml"，
# 不碰生产端口、不碰生产文件）。端口跳跃保持区间长度整体平移。
#   与面板 shunt 预检同一思路，但不共用实现：预检必须跑在**尚未安装的**新二进制上
#   （面板只认 HY2_HYSTERIA_BIN，那条路只给"当前已装的二进制"用），kctl 手里就有产物路径。
_kctl_upgrade_preflight_candidate() {  # $1=源 yaml $2=输出候选 → 打印候选端口
  python3 - "$1" "$2" <<'PY'
import random, re, socket, sys

src, out = sys.argv[1], sys.argv[2]
try:
    text = open(src, encoding="utf-8").read()
except Exception as e:
    sys.exit("读取节点配置失败: %s" % e)


def port_free(p):
    for typ in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        s = socket.socket(socket.AF_INET, typ)
        try:
            s.bind(("127.0.0.1", p))
        except OSError:
            return False
        finally:
            s.close()
    return True


def free_high_port(span=0):
    hi = 60999 - span
    if hi > 30000:
        for _ in range(200):
            p = random.randint(30000, hi)
            if port_free(p):
                return p
    for _ in range(50):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.bind(("127.0.0.1", 0))
            return s.getsockname()[1]
        finally:
            s.close()
    raise SystemExit("找不到空闲端口")


m = re.search(r'^([ \t]*)listen:[ \t]*(.*)$', text, flags=re.M)
if not m:
    raise SystemExit("配置里没有 listen 行")
raw = m.group(2).split("#", 1)[0].strip()
quote = ""
if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in "\"'":
    quote, raw = raw[0], raw[1:-1]
part = raw.rsplit(":", 1)[-1]
rng = re.match(r'^(\d+)(?:-(\d+))?$', part)
if not rng:
    raise SystemExit("listen 端口形态无法解析: %r" % m.group(2))
start = int(rng.group(1))
end = int(rng.group(2) or rng.group(1))
newport = free_high_port(end - start)
ports = str(newport) if end == start else "%d-%d" % (newport, newport + (end - start))
text = text[:m.start(2)] + "%s:%s%s" % (quote, ports, quote) + text[m.end(2):]
open(out, "w", encoding="utf-8").write(text)
print(ports)
PY
}

# 用**新二进制**解析一份节点 yaml：0 通过 / 1 拒绝 / 2 跳过(判不了)
#   判据与面板 _shunt_preflight_run 一致：出现 "server up and running" = 解析通过；
#   FATAL / invalid config = 拒绝；环境级失败（容器缺 nftables/Netlink）或超时 = 跳过。
_kctl_upgrade_preflight_one() {  # $1=新二进制 $2=yaml $3=工作目录
  local bin="$1" yaml="$2" dir="$3" cand logf pid limit waited=0 verdict=""
  _UP_PF_LOG=""; _UP_PF_WHY=""; _UP_PF_PORT=""
  cand="$dir/candidate.yaml"
  if ! _UP_PF_PORT="$(_kctl_upgrade_preflight_candidate "$yaml" "$cand" 2>"$dir/candidate.err")"; then
    _UP_PF_WHY="无法生成预检候选: $(tail -n1 "$dir/candidate.err" 2>/dev/null)"
    return 2
  fi
  logf="$dir/preflight.log"
  : >"$logf"
  "$bin" server --disable-update-check -c "$cand" >"$logf" 2>&1 &
  pid=$!
  limit=80                                  # 80 × 0.1s = 8s
  while (( waited < limit )); do
    if grep -aq "server up and running" "$logf"; then verdict="ok"; break; fi
    if grep -aq "invalid config\|FATAL" "$logf"; then verdict="failed"; break; fi
    if ! kill -0 "$pid" 2>/dev/null; then verdict="gone"; break; fi
    sleep 0.1
    waited=$((waited + 1))
  done
  kill -TERM "$pid" 2>/dev/null
  waited=0
  while kill -0 "$pid" 2>/dev/null && (( waited < 20 )); do sleep 0.1; waited=$((waited + 1)); done
  kill -KILL "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  _UP_PF_LOG="$(sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "$logf" 2>/dev/null | tail -n 14)"
  # 进程可能在第一次 grep 之前就退出（输出还没落盘）→ 用落盘后的日志再判一次，
  # 免得把"真 FATAL"误判成"判不了"（which 会把一次确定的拒绝说成 skipped）
  if [[ "$verdict" != "ok" ]]; then
    if grep -aq "server up and running" <<<"$_UP_PF_LOG"; then
      verdict="ok"
    elif grep -aq "invalid config\|FATAL" <<<"$_UP_PF_LOG"; then
      verdict="failed"
    fi
  fi
  case "$verdict" in
    ok) return 0 ;;
    failed)
      if grep -aq "address already in use\|bind: " <<<"$_UP_PF_LOG"; then
        _UP_PF_WHY="预检端口被抢占（判不了，重试无意义）"; return 2
      fi
      if grep -aq "nft \[\|Netlink\|operation not permitted\|permission denied" <<<"$_UP_PF_LOG"; then
        _UP_PF_WHY="新内核因本机环境限制而启动失败（非配置语法问题），判不了"; return 2
      fi
      return 1 ;;
    *)
      _UP_PF_WHY="8s 内既没看到 'server up and running' 也没看到 FATAL（二进制跑不起来？），判不了"
      return 2 ;;
  esac
}

# ------------------------------------------------------------------ 目标版本解析
# 结果写全局：_UP_VER/_UP_TAG/_UP_ASSET/_UP_URL/_UP_DIGEST/_UP_SIZE/
#            _UP_HASHES_URL/_UP_PUBLISHED
# 返回 0 成功 / 3 架构不支持 / 4 版本不存在 / 7 取不到上游（网络/缺 curl）
_kctl_upgrade_resolve() {  # $1=latest|版本号
  local target="$1" base arch f code rc
  base="${HY2_UPGRADE_API:-https://api.github.com/repos/apernet/hysteria}"
  arch="$(_kctl_upgrade_arch)"
  if [[ -z "$arch" ]]; then
    _UP_RESOLVE_ERR="不支持的 CPU 架构: $(uname -m 2>/dev/null)（上游没有这个架构的产物）"
    return 3
  fi
  command -v curl >/dev/null 2>&1 || { _UP_RESOLVE_ERR="缺少 curl，无法查询上游 release"; return 7; }
  local tmp; tmp="$(mktemp -d "${TMPDIR:-/tmp}/hy2-upgrade-resolve.XXXXXX" 2>/dev/null)" || {
    _UP_RESOLVE_ERR="无法创建临时目录"; return 7; }
  f="$tmp/release.json"
  if [[ "$target" == "latest" ]]; then
    code="$(curl -sSL -m "${HY2_UPGRADE_NET_TIMEOUT:-30}" -o "$f" -w '%{http_code}' \
            -H 'Accept: application/vnd.github+json' "$base/releases/latest" 2>"$tmp/err")"
  else
    code="$(curl -sSL -m "${HY2_UPGRADE_NET_TIMEOUT:-30}" -o "$f" -w '%{http_code}' \
            -H 'Accept: application/vnd.github+json' "$base/releases/tags/app/v${target}" 2>"$tmp/err")"
  fi
  rc=$?
  if (( rc != 0 )); then
    _UP_RESOLVE_ERR="访问上游 release 失败（curl rc=$rc）：$(tail -n2 "$tmp/err" 2>/dev/null | tr '\n' ' ')"
    rm -rf "$tmp"; return 7
  fi
  case "$code" in
    200) : ;;
    404)
      if [[ "$target" == "latest" ]]; then
        _UP_RESOLVE_ERR="上游没有 latest release"
      else
        _UP_RESOLVE_ERR="版本不存在: $target（上游 tag 形如 app/v$target）"
      fi
      rm -rf "$tmp"; return 4 ;;
    *)
      _UP_RESOLVE_ERR="上游返回 HTTP $code（$(head -c 160 "$f" 2>/dev/null | tr '\n' ' ')）"
      rm -rf "$tmp"; return 7 ;;
  esac
  local parsed
  parsed="$(python3 - "$f" "$arch" <<'PY'
import json, sys
path, arch = sys.argv[1], sys.argv[2]
try:
    doc = json.load(open(path, encoding="utf-8"))
except Exception as e:
    print(json.dumps({"error": "bad_json", "message": str(e)})); raise SystemExit(0)
tag = str(doc.get("tag_name") or "")
ver = tag
if ver.startswith("app/v"):
    ver = ver[5:]
elif ver.startswith("v"):
    ver = ver[1:]
assets = {a.get("name"): a for a in (doc.get("assets") or []) if isinstance(a, dict)}
want = "hysteria-linux-%s" % arch
a = assets.get(want)
if a is None:
    print(json.dumps({"error": "asset_missing", "asset": want,
                      "available": sorted(k for k in assets if k.startswith("hysteria-linux"))}))
    raise SystemExit(0)
dig = str(a.get("digest") or "")
if dig.startswith("sha256:"):
    dig = dig[7:]
print(json.dumps({
    "version": ver, "tag": tag, "asset": want,
    "url": a.get("browser_download_url") or "", "digest": dig.lower(),
    "size": a.get("size") or 0, "published": doc.get("published_at") or "",
    "hashes_url": (assets.get("hashes.txt") or {}).get("browser_download_url") or "",
}))
PY
)"
  rm -rf "$tmp"
  local ver; ver="$(_json_field "$parsed" version)"
  if [[ -z "$ver" ]]; then
    _UP_RESOLVE_ERR="上游 release 解析失败: $(printf '%s' "$parsed" | head -c 200)"
    return 7
  fi
  _UP_VER="$ver"
  _UP_TAG="$(_json_field "$parsed" tag)"
  _UP_ASSET="$(_json_field "$parsed" asset)"
  _UP_URL="$(_json_field "$parsed" url)"
  _UP_DIGEST="$(_json_field "$parsed" digest)"
  _UP_SIZE="$(_json_field "$parsed" size)"
  _UP_HASHES_URL="$(_json_field "$parsed" hashes_url)"
  _UP_PUBLISHED="$(_json_field "$parsed" published)"
  [[ -n "$_UP_URL" ]] || { _UP_RESOLVE_ERR="上游 release 里没有该架构的下载地址（$_UP_ASSET）"; return 3; }
  return 0
}

# 下载失败的产物一律删掉（不留半截二进制给下一次误用）
_kctl_upgrade_download() {  # $1=url $2=输出文件
  local url="$1" out="$2" rc
  curl -fL --retry 2 --retry-delay 1 --connect-timeout 15 -m "${HY2_UPGRADE_DL_TIMEOUT:-600}" \
    -o "$out" -H 'Accept: application/octet-stream' "$url" 2>"$out.err"
  rc=$?
  if (( rc != 0 )) || [[ ! -s "$out" ]]; then
    _UP_DL_ERR="下载失败（curl rc=$rc）：$(tail -n2 "$out.err" 2>/dev/null | tr '\n' ' ')"
    rm -f "$out" "$out.err"
    return 1
  fi
  rm -f "$out.err"
  return 0
}

# hashes.txt 兜底（个别 release 的 asset 没有 digest 字段时）：
# 格式 "<sha256>  build/<文件名>"
_kctl_upgrade_sha_from_hashes() {  # $1=hashes.txt URL $2=asset 名
  [[ -n "$1" ]] || return 0
  curl -fsSL -m "${HY2_UPGRADE_NET_TIMEOUT:-30}" "$1" 2>/dev/null \
    | awk -v n="$2" '$2 == "build/" n {print tolower($1); exit}'
}

# ------------------------------------------------------------------ 语义版本比较
# 输出 -1 / 0 / 1；解析不了给空（调用方据此拒绝比较，不猜）
_kctl_upgrade_vercmp() {  # $1 $2
  python3 - "$1" "$2" <<'PY' 2>/dev/null || true
import re, sys


def norm(v):
    v = (v or "").strip().lstrip("vV")
    m = re.match(r'^(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:[-+].*)?$', v)
    if not m:
        return None
    return tuple(int(x or 0) for x in m.groups())


a, b = norm(sys.argv[1]), norm(sys.argv[2])
if a is None or b is None:
    raise SystemExit(0)
print(-1 if a < b else (0 if a == b else 1))
PY
}

# ------------------------------------------------------------------ 状态采集
# 采集"某阶段的单元状态"：单元 → active 状态 + MainPID + 节点 yaml/首端口。
# 结果落 snapshot-<phase>.json；"before" 那份就是回退后的复核基准。
_kctl_upgrade_snapshot() {  # $1=before|after
  local phase="$1"
  python3 - "$(_kctl_etc_dir)" "$_UP_WORK" "$phase" "$(_kctl_upgrade_units_list | tr '\n' ' ')" <<'PY'
import json, os, re, subprocess, sys

etc, work, phase, units_s = sys.argv[1:5]
units = [u for u in units_s.split() if u]


def sh(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=10).stdout.strip()
    except Exception:
        return ""


def node_of(unit):
    if unit == "hysteria-server":
        return "default"
    return unit.split("@", 1)[1] if "@" in unit else unit


def node_file(name):
    return os.path.join(etc, "config.yaml" if name == "default" else name + ".yaml")


def first_port(path):
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except Exception:
        return None
    m = re.search(r'^[ \t]*listen:[ \t]*(.+)$', text, flags=re.M)
    if not m:
        return None
    raw = m.group(1).split("#", 1)[0].strip().strip('"').strip("'")
    part = raw.rsplit(":", 1)[-1]
    rng = re.match(r'^(\d+)(?:-(\d+))?$', part)
    return int(rng.group(1)) if rng else None


rows = []
for u in sorted(units):
    n = node_of(u)
    f = node_file(n)
    rows.append({"unit": u, "node": n, "file": f, "exists": os.path.isfile(f),
                 "state": sh(["systemctl", "is-active", u + ".service"]) or "unknown",
                 "pid": sh(["systemctl", "show", "-p", "MainPID", "--value", u + ".service"]),
                 "port": first_port(f)})
json.dump(rows, open(os.path.join(work, "snapshot-%s.json" % phase), "w", encoding="utf-8"),
          ensure_ascii=False)
print(len(rows))
PY
}

# units.json：把"升级前快照 + 每个单元的重启结果"合成前端直接可画的一张表
_kctl_upgrade_render_units() {  # $1=before|after
  python3 - "$_UP_WORK" <<'PY'
import json, os, sys

work = sys.argv[1]


def load(name, default):
    try:
        return json.load(open(os.path.join(work, name), encoding="utf-8"))
    except Exception:
        return default


before = load("snapshot-before.json", [])
after = load("snapshot-after.json", [])
restarts = {}
for name in os.listdir(work):
    if name.startswith("restart-") and name.endswith(".json"):
        r = load(name, None)
        if isinstance(r, dict) and r.get("unit"):
            restarts[r["unit"]] = r
by_unit = {r.get("unit"): r for r in after}
try:
    rollback_done = set(l.strip() for l in
                        open(os.path.join(work, "rollback-restarted.txt"), encoding="utf-8")
                        if l.strip())
except Exception:
    rollback_done = set()
rows = []
for r in before:
    u = r.get("unit")
    rr = restarts.get(u) or {}
    now = by_unit.get(u) or {}
    rows.append({
        "name": (u if u.endswith(".service") else u + ".service"),
        "unit": u,
        "node": r.get("node"),
        "kind": "default" if r.get("node") == "default" else "instance",
        "state_before": r.get("state"),
        "state_after": (now.get("state") or rr.get("state_after") or r.get("state")),
        "left_untouched": r.get("state") != "active" and not rr,
        "rollback_restarted": u in rollback_done,
        "restarted": bool(rr),
        "restart_ms": rr.get("restart_ms"),
        "verify_ok": rr.get("verify_ok"),
        "port": r.get("port"),
        "port_listening": rr.get("port_listening"),
        "pid_after": (now.get("pid") if now else None),
    })
json.dump(rows, open(os.path.join(work, "units.json"), "w", encoding="utf-8"), ensure_ascii=False)
PY
}

# estimate.json：断流预估（dry-run 与真升级共用）
_kctl_upgrade_estimate() {
  local n_active=0 n_all=0 a b
  _kctl_upgrade_snapshot before >/dev/null 2>&1 || true
  if [[ -f "$_UP_WORK/snapshot-before.json" ]]; then
    read -r n_active n_all < <(python3 - "$_UP_WORK/snapshot-before.json" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1], encoding="utf-8"))
print(sum(1 for r in rows if r.get("state") == "active"), len(rows))
PY
)
  fi
  [[ -n "${n_active:-}" ]] || n_active=0
  [[ -n "${n_all:-}" ]] || n_all=0
  local restart_units
  restart_units="$(python3 - "$_UP_WORK/snapshot-before.json" <<'PY'
import json, sys
try:
    rows = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    rows = []
print(json.dumps([r.get("unit") for r in rows if r.get("state") == "active"], ensure_ascii=False))
PY
)"
  python3 - "$_UP_WORK/estimate.json" "$n_active" "$n_all" "${restart_units:-[]}" <<'PY'
import json, sys
path, active, total = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
try:
    restart_units = json.loads(sys.argv[4])
except Exception:
    restart_units = []
# 单节点断流按 2026-12-07 server-a 实测（2.12.3→2.14.0）取 2.5s 上界：
# 判据是 is-active 稳定 1.5s + 端口在听，实测重启 + 握手在 1.2~2.5s 之间。
per = 2500
json.dump({"active_units": active, "units": total,
           "per_unit_ms": per, "sequential_ms": per * active,
           "mode": "serial", "restart_units": restart_units,
           "note": ("逐个单元串行重启：单节点断流上界≈%dms（2026-12-07 server-a 实测：restart+is-active 稳 1.5s "
                    "合计 1.8~2.2s，UDP 端口空窗 0.1~0.3s），全部单元累计≈%.1fs；"
                    "只重启**升级前是 active** 的 %d 个单元（停着的实例保持停着，不启动）")
                   % (per, per * active / 1000.0, active)},
          open(path, "w", encoding="utf-8"), ensure_ascii=False)
PY
}

# ------------------------------------------------------------------ 输出
# data 由工作目录里的 JSON + _UP_* 标量组成：五种终态走同一段代码，字段永远齐。
_kctl_upgrade_data_json() {
  _kctl_upgrade_collect_common
  python3 - "$_UP_WORK" \
     "${_UP_CODE:-OK}" "${_UP_DRY:-0}" "${_UP_STAGE:-}" "${_UP_REASON:-}" "${_UP_CHANGED:-false}" \
     "${_UP_FROM:-}" "${_UP_TO:-}" "${_UP_TAG:-}" "${_UP_ASSET:-}" \
     "${_UP_BIN:-}" "${_UP_BAK:-}" "${_UP_BAK_DIR:-}" "${_UP_SHA_BEFORE:-}" "${_UP_SHA_AFTER:-}" \
     "${_UP_ROLLED:-false}" "${_UP_RB_VERIFIED:-false}" "${_UP_RB_SHA:-}" "${_UP_KERNEL_ERR:-}" \
     "${_UP_VERIFY_MODE:-}" "${_UP_VERIFY_EXPECT:-}" "${_UP_DIGEST:-}" "${_UP_SIZE:-}" \
     "${_UP_PUBLISHED:-}" "${_UP_URL:-}" "${_UP_DL_URL:-}" "${_UP_ELAPSED_MS:-0}" \
     "${_UP_LOCK:-}" "${_UP_UPGRADABLE:-}" <<'PY'
import json, os, sys

(work, code, dry, stage, reason, changed, frm, to, tag, asset, binary, bak, bak_dir,
 sha_before, sha_after, rolled, rb_verified, rb_sha, kernel_err, verify_mode,
 verify_expect, digest, size, published, url, dl_url, elapsed_ms, lock,
 upgradable) = (sys.argv[1:] + [""] * 29)[:29]


def load(name, default):
    p = os.path.join(work, name)
    try:
        return json.load(open(p, encoding="utf-8"))
    except Exception:
        return default


def num(v):
    try:
        return int(v)
    except Exception:
        return 0


data = {
    "code": code,
    "dry_run": dry == "1",
    "upgradable": (upgradable == "true" if upgradable else None),
    "stage": stage,
    "reason": reason,
    "changed": changed == "true",
    "from_version": frm,
    "to_version": to,
    "target_tag": tag,
    "asset": asset,
    "binary_path": binary,
    "binary_sha256_before": sha_before,
    "binary_sha256_after": sha_after,
    "binary_backup": bak,
    "backup_dir": bak_dir,
    "units": load("units.json", []),
    "per_node": load("per_node.json", []),
    "rolled_back": rolled == "true",
    "rollback_verified": rb_verified == "true",
    "rollback_sha256": rb_sha,
    "kernel_error": kernel_err,
    "errors": load("errors.json", []),
    "log_tail": load("log_tail.json", []),
    "verify": {"mode": verify_mode, "expected_sha256": verify_expect,
               "upstream_digest": digest, "size": num(size),
               "published_at": published, "asset_url": url, "download_url": dl_url},
    "estimate": load("estimate.json", {}),
    "manual_commands": load("manual_commands.json", []),
    "elapsed_ms": num(elapsed_ms),
    "lock": lock,
    "notes": load("notes.json", []),
}
print(json.dumps(data, ensure_ascii=False))
PY
}

# 统一收尾：$1=code $2=ok(true|false) $3=message → 打印一份合法 doc 并返回退出码
_kctl_upgrade_finish() {  # $1=code $2=ok $3=message
  local code="$1" ok="$2" msg="$3" doc rc
  doc="$(_kctl_upgrade_data_json)"
  case "$code" in
    OK)   rc=0 ;;
    NOOP) rc=0 ;;
    PREFLIGHT_FAILED) rc=5 ;;
    ROLLED_BACK) rc=1 ;;
    ROLLBACK_FAILED) rc=1 ;;
    *) rc=1 ;;
  esac
  if [[ "$code" == "OK" || "$code" == "NOOP" ]]; then
    if [[ "${JSON:-0}" == "1" ]]; then
      python3 - "$doc" "$code" "$msg" "${_KCTL_SCHEMA:-1}" "${_KCTL_PROJECT:-hysteria2}" <<'PY'
import json, sys
data, code, msg, schema, project = sys.argv[1:6]
print(json.dumps({"ok": True, "code": code, "message": msg, "data": json.loads(data),
                  "meta": {"schema": int(schema), "project": project}}, ensure_ascii=False))
PY
    else
      _human "$(python3 - "$doc" "$code" "$msg" "${_KCTL_SCHEMA:-1}" "${_KCTL_PROJECT:-hysteria2}" <<'PY'
import json, sys
data, code, msg, schema, project = sys.argv[1:6]
print(json.dumps({"ok": True, "code": code, "message": msg, "data": json.loads(data),
                  "meta": {"schema": int(schema), "project": project}}, ensure_ascii=False))
PY
)"
    fi
    return "$rc"
  fi
  _json_fail "$code" "$msg" "$doc" "$rc"
  return "$rc"
}

# 预检/备份/下载阶段失败：生产未动（code=PREFLIGHT_FAILED / exit 5）
_kctl_upgrade_finish_preflight() {  # $1=message
  _UP_CODE="PREFLIGHT_FAILED"
  _UP_CHANGED="false"
  _UP_ROLLED="false"
  _UP_ELAPSED_MS=$(( $(_kctl_upgrade_now_ms) - ${_UP_T0:-$(_kctl_upgrade_now_ms)} ))
  _kctl_upgrade_snapshot before >/dev/null 2>&1 || true
  _kctl_upgrade_render_units
  _kctl_upgrade_finish PREFLIGHT_FAILED false "$1"
}

# 公共字段落盘（errors/log_tail/notes/per_node/units/estimate/manual_commands）
_kctl_upgrade_collect_common() {
  [[ -n "${_UP_WORK:-}" ]] || return 0
  [[ -n "${_UP_ERRORS_EXTRA:-}" ]] && { printf '%s' "$_UP_ERRORS_EXTRA" >>"$_UP_WORK/errors.txt"; _UP_ERRORS_EXTRA=""; }
  python3 - "$_UP_WORK" "${_UP_KERNEL_ERR:-}" <<'PY'
import json, os, sys
work, kernel_err = sys.argv[1], sys.argv[2]


def lines(name):
    try:
        return [l for l in open(os.path.join(work, name), encoding="utf-8").read().splitlines()
                if l.strip()]
    except Exception:
        return []


errs = lines("errors.txt")
tail = lines("log_tail.txt")
if kernel_err:
    tail += [l for l in kernel_err.splitlines() if l.strip()][-20:]
json.dump(errs, open(os.path.join(work, "errors.json"), "w", encoding="utf-8"), ensure_ascii=False)
json.dump(tail, open(os.path.join(work, "log_tail.json"), "w", encoding="utf-8"), ensure_ascii=False)
PY
  local f
  for f in notes.json per_node.json manual_commands.json; do
    [[ -f "$_UP_WORK/$f" ]] || printf '[]' >"$_UP_WORK/$f"
  done
  [[ -f "$_UP_WORK/units.json" ]] || printf '[]' >"$_UP_WORK/units.json"
  [[ -f "$_UP_WORK/estimate.json" ]] || printf '{}' >"$_UP_WORK/estimate.json"
}

# ------------------------------------------------------------------ 回退
# 回退 = 备份二进制换回来 + daemon-reload + 重启**升级前是 active 的每一个**单元 +
# 复核"单元状态回到升级前 + 端口在听"。已经重启过的单元也要再重启一次（它们现在
# 加载的是新二进制）—— 这是"回到升级前状态"与"只把文件换回来"的区别。
_kctl_upgrade_rollback() {  # $1=触发原因
  local reason="$1"
  _UP_ROLLED="true"
  _UP_STAGE="rollback"
  _kctl_upgrade_progress rollback 88 "自动回退: $reason"
  _kctl_upgrade_add_error "回退原因: $reason"
  local rb_err=""
  if [[ -z "${_UP_BAK:-}" || ! -s "$_UP_BAK" ]]; then
    rb_err="备份不存在: ${_UP_BAK:-}（无法自动回退）"
  else
    if install -m 0755 -- "$_UP_BAK" "${_UP_BIN}.pcc-rollback-$$" 2>/dev/null \
       && mv -f -- "${_UP_BIN}.pcc-rollback-$$" "$_UP_BIN" 2>/dev/null; then
      :
    else
      rm -f -- "${_UP_BIN}.pcc-rollback-$$" 2>/dev/null
      rb_err="把备份换回 $_UP_BIN 失败"
    fi
  fi
  _UP_RB_SHA="$(_kctl_upgrade_sha "$_UP_BIN")"
  if [[ -n "$_UP_SHA_BEFORE" && "$_UP_RB_SHA" != "$_UP_SHA_BEFORE" ]]; then
    rb_err="${rb_err:+$rb_err；}回退后二进制 sha256 与升级前不一致（期望 $_UP_SHA_BEFORE 实际 ${_UP_RB_SHA:-空}）"
  fi
  systemctl daemon-reload >/dev/null 2>&1 || true
  local u state_before
  while IFS=$'\t' read -r u state_before; do
    [[ -n "$u" ]] || continue
    [[ "$state_before" == "active" ]] || continue
    _kctl_upgrade_progress rollback 92 "回退: 重启 ${u}.service"
    systemctl restart "$u.service" >/dev/null 2>&1 || true
    _kctl_upgrade_wait_active "$u" 1500 25 || true
    printf '%s\n' "$u" >>"$_UP_WORK/rollback-restarted.txt" 2>/dev/null || true
  done < <(python3 - "$_UP_WORK/snapshot-before.json" <<'PY'
import json, sys
for r in json.load(open(sys.argv[1], encoding="utf-8")):
    print("%s\t%s" % (r.get("unit", ""), r.get("state", "")))
PY
)
  _kctl_upgrade_snapshot after >/dev/null 2>&1 || true
  _kctl_upgrade_render_units
  local mismatch port_bad
  mismatch="$(python3 - "$_UP_WORK/snapshot-before.json" "$_UP_WORK/snapshot-after.json" <<'PY'
import json, sys
before = {r["unit"]: r for r in json.load(open(sys.argv[1], encoding="utf-8"))}
after = {r["unit"]: r for r in json.load(open(sys.argv[2], encoding="utf-8"))}
bad = []
for u, b in before.items():
    a = after.get(u) or {}
    if a.get("state") != b.get("state"):
        bad.append("%s:%s→%s" % (u, b.get("state"), a.get("state")))
print(",".join(bad))
PY
)"
  port_bad="$(python3 - "$_UP_WORK/snapshot-before.json" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1], encoding="utf-8"))
ports = set()
for path in ("/proc/net/udp", "/proc/net/udp6"):
    try:
        for line in open(path, encoding="utf-8").read().splitlines()[1:]:
            f = line.split()
            if len(f) >= 4 and ":" in f[1]:
                try:
                    ports.add(int(f[1].rsplit(":", 1)[1], 16))
                except ValueError:
                    pass
    except OSError:
        pass
bad = []
for r in rows:
    if r.get("state") == "active" and r.get("port"):
        if int(r["port"]) not in ports:
            bad.append("%s:%s" % (r.get("unit"), r["port"]))
print(",".join(bad))
PY
)"
  _UP_RB_VERIFIED="false"
  if [[ -z "$rb_err" && -z "$mismatch" && -z "$port_bad" ]]; then _UP_RB_VERIFIED="true"; fi
  _UP_ELAPSED_MS=$(( $(_kctl_upgrade_now_ms) - ${_UP_T0:-$(_kctl_upgrade_now_ms)} ))
  if [[ "$_UP_RB_VERIFIED" == "true" ]]; then
    _UP_CHANGED="false"          # 回到升级前状态 = 没有净变化
    _UP_SHA_AFTER="$_UP_SHA_BEFORE"
    _kctl_upgrade_progress rollback 100 "已回退并复核"
    _kctl_upgrade_finish ROLLED_BACK false \
      "升级失败（$reason）→ 已自动回退到 $_UP_FROM，全部单元复核回到升级前状态"
    return 1
  fi
  _UP_STAGE="rollback"
  _kctl_upgrade_add_error "${rb_err:-回退后复核未通过}"
  [[ -n "$mismatch" ]] && _kctl_upgrade_add_error "回退后状态与升级前不一致: $mismatch"
  [[ -n "$port_bad" ]] && _kctl_upgrade_add_error "回退后端口未监听: $port_bad"
  _kctl_upgrade_manual_commands
  _kctl_upgrade_finish ROLLBACK_FAILED false \
    "升级失败且自动回退未通过复核：需要人工处理（data.manual_commands 可直接粘贴）"
  return 1
}

# 手工命令：回滚失败时用户能照着救回来（路径都是本次真实路径，不猜）
_kctl_upgrade_manual_commands() {
  python3 - "$_UP_WORK/manual_commands.json" "${_UP_BAK:-}" "${_UP_BIN:-}" \
    "${_UP_BAK_DIR:-}" "$_UP_WORK/snapshot-before.json" <<'PY'
import json, sys
path, bak, binary, bak_dir, snap = sys.argv[1:6]
try:
    rows = json.load(open(snap, encoding="utf-8"))
except Exception:
    rows = []
units = [r["unit"] + ".service" if not r["unit"].endswith(".service") else r["unit"]
         for r in rows if r.get("state") == "active"]
cmds = []
if bak and binary:
    cmds.append("install -m 0755 %s %s.pcc-restore && mv -f %s.pcc-restore %s"
                % (bak, binary, binary, binary))
cmds.append("systemctl daemon-reload")
cmds += ["systemctl restart %s" % u for u in units]
cmds += ["systemctl is-active %s" % u for u in units]
if binary:
    cmds.append("%s version" % binary)
if bak_dir:
    cmds.append("bash %s/restore.sh" % bak_dir)
json.dump(cmds, open(path, "w", encoding="utf-8"), ensure_ascii=False)
PY
}

# 回滚脚本：真出事时人可以照着跑一遍（手工演练留下的那份东西的自动化版本）
_kctl_upgrade_write_restore_script() {
  local s="$_UP_BAK_DIR/restore.sh"
  {
    printf '#!/usr/bin/env bash\n'
    printf '# 内核回滚脚本（kctl server upgrade 自动生成，%s）\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
    printf '#   把 %s 换回 %s，并重启升级前是 active 的单元。\n' "$_UP_BIN" "$_UP_FROM"
    printf '#   仅在升级结果异常、而自动回退也没救回来时手工使用。\n'
    printf 'set -u\n'
    printf 'BIN=%q\n' "$_UP_BIN"
    printf 'BAK=%q\n' "$_UP_BAK"
    printf 'install -m 0755 -- "$BAK" "$BIN.pcc-restore-$$" && mv -f -- "$BIN.pcc-restore-$$" "$BIN" || { echo "替换失败"; exit 1; }\n'
    printf 'systemctl daemon-reload\n'
    printf 'rc=0\n'
    printf 'for u in'
    local u
    for u in $(python3 - "$_UP_WORK/snapshot-before.json" <<'PY'
import json, sys
for r in json.load(open(sys.argv[1], encoding="utf-8")):
    if r.get("state") == "active":
        print(r.get("unit"))
PY
    ); do
      printf ' %q' "$u"
    done
    printf '; do\n'
    printf '  systemctl restart "$u.service" || rc=1\n'
    printf '  echo "已重启: $u"\n'
    printf 'done\n'
    printf 'echo "回滚完成（rc=$rc）；复核: systemctl is-active <unit>.service / %s version"\n' "$_UP_BIN"
    printf 'exit $rc\n'
  } >"$s" 2>/dev/null && chmod 0755 "$s" 2>/dev/null || true
}

# ------------------------------------------------------------------ 主流程
_kctl_upgrade_run() {
  _UP_WORK=""
  _UP_CODE=""
  _UP_STAGE=""
  _UP_REASON=""
  _UP_CHANGED="false"
  _UP_ROLLED="false"
  _UP_RB_VERIFIED="false"
  _UP_RB_SHA=""
  _UP_KERNEL_ERR=""
  _UP_SHA_AFTER=""
  _UP_UPGRADABLE=""
  _UP_ERRORS_EXTRA=""
  [[ -n "${_UP_T0:-}" ]] || _UP_T0="$(_kctl_upgrade_now_ms)"

  # ---- 1. 前置：root / 已安装 / systemd / 二进制 ----
  if [[ "${_UP_DRY:-0}" != "1" ]]; then
    _kctl_require_root || return 6
  fi
  _kctl_require_installed || return 7
  if [[ -z "${HY2_ROOT:-}" ]] && ! command -v systemctl >/dev/null 2>&1; then
    _json_fail UNSUPPORTED "本机没有 systemd（systemctl 不存在）：内核升级要靠 systemctl 重启单元" \
      '{"stage":"precheck"}' 3
    return 3
  fi
  _UP_BIN="$(_kctl_bin_path)"
  if [[ -z "$_UP_BIN" ]]; then
    _json_fail NOT_FOUND "找不到已安装的 hysteria 二进制（/usr/local/bin/hysteria 等）" \
      '{"stage":"precheck"}' 4
    return 4
  fi
  _UP_SHA_BEFORE="$(_kctl_upgrade_sha "$_UP_BIN")"
  _UP_FROM="$(_kctl_upgrade_ver_of_bin "$_UP_BIN")"
  [[ -n "$_UP_FROM" ]] || _UP_FROM="unknown"

  # ---- 2. 并发锁：同一时间只允许一个升级在跑（两个人同时点也不会互相踩） ----
  _UP_LOCK=""
  if [[ "${_UP_DRY:-0}" != "1" ]]; then
    local lockf="${HY2_UPGRADE_LOCK:-/tmp/.hy2-kernel-upgrade.lock}" lockfd=""
    if command -v flock >/dev/null 2>&1 && exec {lockfd}>"$lockf" 2>/dev/null; then
      if ! flock -n "$lockfd" 2>/dev/null; then
        _json_fail CONFLICT "另一个内核升级正在进行（锁 $lockf）：等它结束再试" \
          '{"stage":"lock","lock":"/tmp/.hy2-kernel-upgrade.lock"}' 5
        return 5
      fi
      _UP_LOCK="$lockf"
    fi
  fi

  _UP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/hy2-kernel-upgrade.XXXXXX" 2>/dev/null)" || {
    _json_fail DEPENDENCY_MISSING "无法创建临时工作目录" 'null' 7; return 7; }
  chmod 700 "$_UP_WORK" 2>/dev/null || true    # 预检候选里有 auth 口令，别让别的用户读到
  : >"$_UP_WORK/errors.txt"
  : >"$_UP_WORK/log_tail.txt"

  # ---- 3. 目标版本 ----
  _UP_STAGE="resolve"
  _kctl_upgrade_progress resolve 8 "解析目标版本"
  local want_sha=""
  if [[ -n "${_UP_FROM_FILE:-}" ]]; then
    _UP_VER="$(_kctl_upgrade_ver_of_bin "$_UP_FROM_FILE")"
    _UP_VERIFY_MODE="local-file"
    _UP_VERIFY_EXPECT="$(_kctl_upgrade_sha "$_UP_FROM_FILE")"
    _UP_ASSET="$(basename "$_UP_FROM_FILE")"
    _UP_STAGE="verify"
    if [[ -z "$_UP_VER" ]]; then
      _UP_REASON="binary_unreadable"
      _kctl_upgrade_add_error "本地产物跑不起来或没有 Version 行: $_UP_FROM_FILE"
      _kctl_upgrade_finish_preflight "本地产物不是可用的 hysteria 二进制，已中止（生产未动）"
      return 5
    fi
    if [[ -n "${_UP_SHA_ARG:-}" && "${_UP_SHA_ARG,,}" != "$_UP_VERIFY_EXPECT" ]]; then
      _UP_REASON="checksum_mismatch"
      _kctl_upgrade_add_error "本地文件 sha256 与 --sha256 不一致：期望 ${_UP_SHA_ARG,,} 实际 $_UP_VERIFY_EXPECT"
      _kctl_upgrade_finish_preflight "本地产物校验失败（sha256 不一致），已中止（生产未动）"
      return 5
    fi
    want_sha="$_UP_VERIFY_EXPECT"
  else
    _kctl_upgrade_resolve "$_UP_TO"
    local rrc=$?
    if (( rrc != 0 )); then
      local rcode="NETWORK_ERROR"
      (( rrc == 4 )) && rcode="VERSION_NOT_FOUND"
      _json_fail "$rcode" "${_UP_RESOLVE_ERR:-解析目标版本失败}" \
        "$(python3 - "$_UP_TO" <<'PY'
import json, sys
print(json.dumps({"stage": "resolve", "requested": sys.argv[1]}))
PY
)" "$rrc"
      return "$rrc"
    fi
    _UP_VERIFY_MODE="release-digest"
    _UP_VERIFY_EXPECT="$_UP_DIGEST"
    if [[ -z "$_UP_VERIFY_EXPECT" ]]; then
      _UP_VERIFY_EXPECT="$(_kctl_upgrade_sha_from_hashes "$_UP_HASHES_URL" "$_UP_ASSET")"
    fi
    if [[ -z "$_UP_VERIFY_EXPECT" ]]; then
      _UP_STAGE="verify"; _UP_REASON="digest_unavailable"
      _kctl_upgrade_add_error "上游 release 既没有 asset digest 也没有 hashes.txt：无法校验，按规矩拒绝安装（不装作校验过）"
      _kctl_upgrade_finish_preflight "上游没有可用的 sha256，拒绝安装未校验的二进制（生产未动）"
      return 5
    fi
    want_sha="$_UP_VERIFY_EXPECT"
  fi
  _UP_TO="$_UP_VER"

  # ---- 4. 降级闸门（要显式 --allow-downgrade） ----
  if [[ -z "${_UP_FROM_FILE:-}" && "$_UP_FROM" != "unknown" ]]; then
    local cmp; cmp="$(_kctl_upgrade_vercmp "$_UP_TO" "$_UP_FROM")"
    if [[ "$cmp" == "-1" && "${_UP_ALLOW_DOWNGRADE:-0}" != "1" ]]; then
      _UP_REASON="downgrade_refused"
      _UP_STAGE="resolve"
      _json_fail CONFLICT \
        "目标版本 $_UP_TO 低于当前 $_UP_FROM：降级必须显式带 --allow-downgrade" \
        "$(python3 - "$_UP_FROM" "$_UP_TO" <<'PY'
import json, sys
print(json.dumps({"stage": "resolve", "from_version": sys.argv[1], "to_version": sys.argv[2],
                  "hint": "kctl server upgrade --to %s --allow-downgrade" % sys.argv[2]}))
PY
)" 5
      return 5
    fi
  fi

  # ---- 5. 同产物 → NOOP（在**下载之前**用上游 digest 判掉：不浪费 25MB，也不重启） ----
  _kctl_upgrade_estimate
  if [[ -n "$want_sha" && "$want_sha" == "$_UP_SHA_BEFORE" && "${_UP_REINSTALL:-0}" != "1" ]]; then
    _UP_STAGE="noop"
    _UP_REASON="same_artifact"
    _UP_UPGRADABLE="false"
    _UP_CODE="NOOP"
    _UP_CHANGED="false"
    _kctl_upgrade_render_units
    _kctl_upgrade_progress noop 100 "目标产物与当前二进制完全相同，无需动作"
    _UP_ELAPSED_MS=$(( $(_kctl_upgrade_now_ms) - _UP_T0 ))
    if [[ "${_UP_DRY:-0}" == "1" ]]; then
      _UP_STAGE="dry-run"
      _kctl_upgrade_finish NOOP true \
        "可升级=false：当前 $_UP_FROM 就是目标版本，且产物 sha256 与线上二进制相同（${_UP_SHA_BEFORE:0:12}…）→ 不会下载/替换/重启；要演练完整升级路径加 --reinstall"
    else
      _kctl_upgrade_finish NOOP true \
        "已是目标版本且产物一致：没有下载、没有替换、没有重启（要强制重装同版本请加 --reinstall）"
    fi
    return $?
  fi

  # ---- dry-run：只读预演（不下载、不替换、不重启、不写任何生产文件） ----
  if [[ "${_UP_DRY:-0}" == "1" ]]; then
    _UP_UPGRADABLE="true"
    _UP_CODE="OK"
    _UP_STAGE="dry-run"
    _UP_ELAPSED_MS=$(( $(_kctl_upgrade_now_ms) - _UP_T0 ))
    _kctl_upgrade_render_units
    _kctl_upgrade_progress dry-run 100 "只读预演：未下载、未替换、未重启"
    _kctl_upgrade_finish OK true \
      "可升级=true：$([[ "$_UP_FROM" == "unknown" ]] && echo '当前版本未知' || echo "当前 $_UP_FROM") → 目标 $_UP_TO（未做任何改动）"
    return $?
  fi

  # ---- 6. 下载 ----
  _UP_STAGE="download"
  _kctl_upgrade_progress download 22 "下载 $_UP_ASSET"
  if [[ -n "${_UP_FROM_FILE:-}" ]]; then
    if ! cp -f -- "$_UP_FROM_FILE" "$_UP_WORK/artifact" 2>/dev/null; then
      _UP_REASON="download_failed"
      _kctl_upgrade_add_error "复制本地产物失败: $_UP_FROM_FILE"
      _kctl_upgrade_finish_preflight "本地产物读取失败，已中止（生产未动）"
      return 5
    fi
    _UP_DL_URL="file://$_UP_FROM_FILE"
  else
    _UP_DL_URL="${HY2_UPGRADE_ASSET_URL:-$_UP_URL}"
    if ! _kctl_upgrade_download "$_UP_DL_URL" "$_UP_WORK/artifact"; then
      _UP_REASON="download_failed"
      _kctl_upgrade_add_error "${_UP_DL_ERR:-下载失败}"
      _kctl_upgrade_finish_preflight "下载失败，已中止（生产未动）"
      return 5
    fi
  fi

  # ---- 7. 校验 sha256（与上游 release digest 比对） + 产物自证版本 ----
  _UP_STAGE="verify"
  _kctl_upgrade_progress verify 38 "校验 sha256"
  local got; got="$(_kctl_upgrade_sha "$_UP_WORK/artifact")"
  if [[ -z "$got" ]]; then
    _UP_REASON="checksum_failed"
    _kctl_upgrade_add_error "算不出产物 sha256"
    _kctl_upgrade_finish_preflight "产物无法校验，已中止（生产未动）"
    return 5
  fi
  if [[ -n "$want_sha" && "$got" != "$want_sha" ]]; then
    _UP_REASON="checksum_mismatch"
    _kctl_upgrade_add_error "sha256 不一致：期望 $want_sha 实际 $got（产物被替换/镜像损坏，已丢弃，未安装）"
    rm -f -- "$_UP_WORK/artifact"
    _kctl_upgrade_finish_preflight "sha256 与上游 release digest 不一致：已中止（生产未动）"
    return 5
  fi
  _UP_SHA_AFTER="$got"
  chmod 0755 "$_UP_WORK/artifact" 2>/dev/null || true
  local artver; artver="$(_kctl_upgrade_ver_of_bin "$_UP_WORK/artifact")"
  if [[ -n "${_UP_FROM_FILE:-}" ]]; then
    _UP_VER="$artver"; _UP_TO="$artver"
  fi
  if [[ "$artver" != "$_UP_TO" ]]; then
    _UP_REASON="version_mismatch"
    _kctl_upgrade_add_error "产物自称版本 '${artver:-无法执行}'，与目标 $_UP_TO 不一致（上游产物错/被替换）"
    _kctl_upgrade_finish_preflight "产物版本与目标不一致，已中止（生产未动）"
    return 5
  fi

  # ---- 8. 配置预检：**每个节点的 yaml 都用新二进制真解析一次**，任一失败即中止 ----
  _UP_STAGE="preflight"
  _kctl_upgrade_progress preflight 55 "用新二进制解析每个节点 yaml"
  local etc u node yaml pfr pfdir port pf_failed=0 pf_ok=0 pf_skip=0
  etc="$(_kctl_etc_dir)"
  : >"$_UP_WORK/per_node.ndjson"
  for u in $(_kctl_upgrade_units_list); do
    node="$(_kctl_upgrade_unit_node "$u")"
    yaml="$etc/$([[ "$node" == "default" ]] && echo config.yaml || echo "$node.yaml")"
    if [[ ! -f "$yaml" ]]; then
      python3 - "$node" "$yaml" "$u" <<'PY' >>"$_UP_WORK/per_node.ndjson"
import json, sys
print(json.dumps({"name": sys.argv[1], "file": sys.argv[2], "unit": sys.argv[3],
                  "exists": False, "preflight": "skipped",
                  "reason": "节点 yaml 不存在（配置文件被移走？）",
                  "config_ok": None, "listen_port": None, "log_tail": []}, ensure_ascii=False))
PY
      pf_skip=$((pf_skip + 1))
      continue
    fi
    pfdir="$(mktemp -d "$_UP_WORK/pf-XXXXXX" 2>/dev/null)"
    _kctl_upgrade_preflight_one "$_UP_WORK/artifact" "$yaml" "$pfdir"
    pfr=$?
    port="$(_kctl_upgrade_node_port "$yaml")"
    case "$pfr" in
      0) pf_ok=$((pf_ok + 1)) ;;
      1) pf_failed=$((pf_failed + 1)) ;;
      *) pf_skip=$((pf_skip + 1)) ;;
    esac
    python3 - "$node" "$yaml" "$u" "$pfr" "${_UP_PF_WHY:-}" "${_UP_PF_PORT:-}" \
             "${_UP_PF_LOG:-}" <<'PY' >>"$_UP_WORK/per_node.ndjson"
import json, re, sys
node, path, unit, rc, why, pfport, log = sys.argv[1:8]
rc = int(rc)
try:
    text = open(path, encoding="utf-8", errors="replace").read()
    m = re.search(r'^[ \t]*listen:[ \t]*(.+)$', text, flags=re.M)
    raw = m.group(1).split("#", 1)[0].strip().strip('"').strip("'") if m else ""
    p = raw.rsplit(":", 1)[-1]
    mm = re.match(r'^(\d+)(?:-(\d+))?$', p)
    listen_port = int(mm.group(1)) if mm else None
except Exception:
    listen_port = None
print(json.dumps({
    "name": node, "file": path, "unit": unit, "exists": True,
    "preflight": {0: "ok", 1: "failed"}.get(rc, "skipped"),
    "reason": why, "config_ok": (True if rc == 0 else (False if rc == 1 else None)),
    "listen_port": listen_port,
    "preflight_port": (int(pfport.split("-")[0]) if pfport and pfport.split("-")[0].isdigit() else None),
    "log_tail": [l for l in (log or "").splitlines() if l.strip()][-12:],
}, ensure_ascii=False))
PY
    rm -rf "$pfdir"
  done
  python3 - "$_UP_WORK/per_node.ndjson" "$_UP_WORK/per_node.json" <<'PY'
import json, sys
rows = []
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if not line:
        continue
    try:
        rows.append(json.loads(line))
    except ValueError:
        continue
json.dump(rows, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False)
PY
  if (( pf_failed > 0 )); then
    local bad
    bad="$(python3 - "$_UP_WORK/per_node.json" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1], encoding="utf-8"))
print(", ".join(str(r.get("name")) for r in rows if r.get("preflight") == "failed"))
PY
)"
    _UP_REASON="config_rejected"
    _kctl_upgrade_add_error "新二进制解析不了这些节点的配置: $bad（已中止，生产仍是旧内核）"
    _kctl_upgrade_finish_preflight "配置预检失败：新内核解析不了节点 yaml，已中止（生产未动）"
    return 5
  fi
  if (( pf_ok == 0 && pf_skip > 0 )); then
    printf '%s' '["配置预检全部被跳过（判不了）：升级会继续，但这一道没起作用；真正的判据是重启后的 is-active + 端口监听，失败会回退"]' \
      >"$_UP_WORK/notes.json"
  fi

  # ---- 9. 备份（旧二进制 + 全部单元状态 + 能直接跑的回滚脚本） ----
  _UP_STAGE="backup"
  _kctl_upgrade_progress backup 68 "备份旧二进制与单元状态"
  _UP_BAK_DIR="${HY2_UPGRADE_BAK_DIR:-/tmp/hy2-kernel-backup}/$(_kctl_upgrade_stamp)-${_UP_FROM}"
  if ! mkdir -p "$_UP_BAK_DIR" 2>/dev/null; then
    _UP_REASON="backup_failed"
    _kctl_upgrade_add_error "无法创建备份目录 $_UP_BAK_DIR（没有备份就绝不替换二进制）"
    _kctl_upgrade_finish_preflight "备份失败，已中止（生产未动）"
    return 5
  fi
  _UP_BAK="$_UP_BAK_DIR/hysteria-${_UP_FROM}"
  if ! cp -a -- "$_UP_BIN" "$_UP_BAK" 2>/dev/null; then
    _UP_REASON="backup_failed"
    _kctl_upgrade_add_error "复制旧二进制到备份失败: $_UP_BAK"
    _kctl_upgrade_finish_preflight "备份失败，已中止（生产未动）"
    return 5
  fi
  if [[ "$(_kctl_upgrade_sha "$_UP_BAK")" != "$_UP_SHA_BEFORE" ]]; then
    _UP_REASON="backup_failed"
    _kctl_upgrade_add_error "备份文件 sha256 与线上二进制不一致（备份不可信，拒绝继续）"
    _kctl_upgrade_finish_preflight "备份校验失败，已中止（生产未动）"
    return 5
  fi
  _kctl_upgrade_snapshot before >/dev/null 2>&1 || true
  if [[ -z "$(_kctl_upgrade_units_list)" ]]; then
    printf '%s' '["本机没有 hysteria-server / hysteria-server@<name> 单元：本次只替换二进制，没有任何单元需要重启"]' \
      >"$_UP_WORK/notes.json"
  fi
  _kctl_upgrade_write_restore_script

  # ---- 10. 原子替换（同目录 install + rename：不会有"半截二进制"窗口） ----
  _UP_STAGE="replace"
  _kctl_upgrade_progress replace 76 "替换 $_UP_BIN"
  local newbin="${_UP_BIN}.pcc-upgrade-$$"
  if ! install -m 0755 -- "$_UP_WORK/artifact" "$newbin" 2>/dev/null; then
    rm -f -- "$newbin" 2>/dev/null
    _UP_REASON="replace_failed"
    _kctl_upgrade_add_error "无法把新二进制写到 $newbin（磁盘满/只读？）"
    _kctl_upgrade_finish_preflight "写入新二进制失败，已中止（生产未动）"
    return 5
  fi
  sync 2>/dev/null || true
  if ! mv -f -- "$newbin" "$_UP_BIN" 2>/dev/null; then
    rm -f -- "$newbin" 2>/dev/null
    _UP_REASON="replace_failed"
    _kctl_upgrade_add_error "原子替换 $_UP_BIN 失败"
    _kctl_upgrade_finish_preflight "替换二进制失败，已中止（生产未动）"
    return 5
  fi
  _UP_CHANGED="true"
  _UP_SHA_AFTER="$(_kctl_upgrade_sha "$_UP_BIN")"
  if [[ -n "$want_sha" && "$_UP_SHA_AFTER" != "$want_sha" ]]; then
    _UP_REASON="replace_verify_failed"
    _kctl_upgrade_add_error "替换后二进制 sha256 与期望不一致（期望 $want_sha 实际 $_UP_SHA_AFTER）"
    _kctl_upgrade_rollback "替换后校验不一致"
    return 1
  fi

  # ---- 11. daemon-reload + 逐个重启 active 单元，每个都验证 ----
  _kctl_upgrade_progress reload 80 "systemctl daemon-reload"
  systemctl daemon-reload >/dev/null 2>&1 || true
  local before_json="$_UP_WORK/snapshot-before.json" fails=0 t0 t1 ok portv state_before
  while IFS=$'\t' read -r u state_before; do
    [[ -n "$u" ]] || continue
    [[ "$state_before" == "active" ]] || continue      # 升级前没跑 → 不重启，也不改意图
    _kctl_upgrade_progress restart 84 "重启 ${u}.service"
    portv="$(python3 - "$before_json" "$u" <<'PY'
import json, sys
for r in json.load(open(sys.argv[1], encoding="utf-8")):
    if r.get("unit") == sys.argv[2]:
        print(r.get("port") or ""); break
PY
)"
    t0="$(_kctl_upgrade_now_ms)"; ok=0
    systemctl restart "$u.service" >/dev/null 2>&1 || ok=1
    (( ok == 0 )) && { _kctl_upgrade_wait_active "$u" 1500 25 || ok=2; }
    if (( ok == 0 )) && [[ -n "$portv" ]]; then
      _kctl_upgrade_port_listening "$portv"
      case $? in
        0) : ;;
        1) ok=3 ;;
        *) : ;;                      # 判不了（读不到 /proc）→ 不算失败，如实记 null
      esac
    fi
    t1="$(_kctl_upgrade_now_ms)"
    python3 - "$_UP_WORK/restart-$u.json" "$u" "$state_before" "$ok" "${portv:-}" \
             "$((t1 - t0))" "$(_kctl_upgrade_unit_state "$u")" "$(_kctl_upgrade_unit_pid "$u")" <<'PY'
import json, sys
path, unit, sb, ok, port, ms, sa, pid = sys.argv[1:9]
json.dump({"unit": unit, "state_before": sb, "state_after": sa, "restarted": True,
           "verify_ok": int(ok) == 0, "verify_code": int(ok),
           "port": (int(port) if port.isdigit() else None),
           "port_listening": (None if not port.isdigit() else int(ok) in (0,)),
           "restart_ms": int(ms), "pid": pid}, open(path, "w", encoding="utf-8"),
          ensure_ascii=False)
PY
    if (( ok != 0 )); then
      fails=$((fails + 1))
      _UP_KERNEL_ERR="$(_kctl_upgrade_kernel_log "$u")"
      case "$ok" in
        1) _UP_REASON="restart_failed" ;;
        2) _UP_REASON="not_stable" ;;
        3) _UP_REASON="port_not_listening" ;;
      esac
      _kctl_upgrade_add_error "重启后验证失败: ${u}.service（$_UP_REASON，端口 ${portv:-n/a}）"
      [[ -n "$_UP_KERNEL_ERR" ]] && printf '%s\n' "$_UP_KERNEL_ERR" >>"$_UP_WORK/log_tail.txt"
      break
    fi
  done < <(python3 - "$before_json" <<'PY'
import json, sys
for r in json.load(open(sys.argv[1], encoding="utf-8")):
    print("%s\t%s" % (r.get("unit", ""), r.get("state", "")))
PY
)
  _kctl_upgrade_snapshot after >/dev/null 2>&1 || true
  _kctl_upgrade_render_units

  if (( fails > 0 )); then
    _UP_STAGE="restart"
    _kctl_upgrade_progress verify 86 "重启后验证失败 → 自动回退"
    _kctl_upgrade_rollback "重启后验证失败: $_UP_REASON"
    return 1
  fi

  # ---- 12. 收尾复核：每个重启过的单元都必须 verify_ok ----
  _UP_STAGE="verify"
  _kctl_upgrade_progress verify 96 "复核"
  local allbad
  allbad="$(python3 - "$_UP_WORK" <<'PY'
import json, os, sys
work = sys.argv[1]
bad = []
for name in os.listdir(work):
    if not (name.startswith("restart-") and name.endswith(".json")):
        continue
    try:
        r = json.load(open(os.path.join(work, name), encoding="utf-8"))
    except Exception:
        continue
    if not r.get("verify_ok"):
        bad.append(r.get("unit"))
print(",".join(bad))
PY
)"
  if [[ -n "$allbad" ]]; then
    _UP_REASON="verify_failed"
    _kctl_upgrade_add_error "复核发现未通过验证的单元: $allbad"
    _kctl_upgrade_rollback "升级后复核未通过（$allbad）"
    return 1
  fi
  _UP_CODE="OK"
  _UP_ELAPSED_MS=$(( $(_kctl_upgrade_now_ms) - _UP_T0 ))
  _kctl_upgrade_progress ok 100 "升级完成: $_UP_FROM → $_UP_TO"
  _kctl_upgrade_finish OK true "升级成功: $_UP_FROM → $_UP_TO（耗时 ${_UP_ELAPSED_MS}ms）"
  return 0
}

# ================================================================== server stats (trafficStats 开关)
# R3-B2（契约 R3-CONTRACT §2.1 / §2.3）: 面板要读 hysteria2 的用量数据, 内核唯一出口是自带的
#   trafficStats HTTP 端点:  `GET http://127.0.0.1:19002/traffic -H "Authorization: <secret>"`
#   → {"user":{"tx":…,"rx":…}}；`/online` → {"user":1}。没配 trafficStats 的节点**根本没有**这个端点,
#   所以这里给一个**默认关闭**的开关, 未 enable 时内核行为逐字节不变。
#
# 三条硬约束（违反任何一条都是真机事故）:
#   1. **默认关闭**: 未 enable → 节点 yaml 一个字节都不改; status 纯只读（连临时文件都不进 etc 目录）。
#   2. **只碰 trafficStats 这一个键**: 加的是紧跟一行标记注释的小块, 删的就是这一块;
#      listen/tls/auth/masquerade/quic/acl… 一个字都不动 → 前后 sha256 可核对。
#   3. **只绑 127.0.0.1**: 契约红线（这些端点没有强鉴权, 绝不能 0.0.0.0）。
#
# ★ 为什么是"每个节点一个端口", 而不是所有节点都写 19002:
#   hy2 的节点是**每节点一个 systemd 实例**（hysteria-server@<node>）, trafficStats 监听在进程内
#   （内核源码 app/cmd/server.go: fillTrafficLogger → go runTrafficStatsServer）,
#   绑定失败走的是 logger.Fatal → **进程直接退出**: 同一台机第二个节点就起不来了。
#   所以: 主节点（优先当前在跑的那个, 没有再取第一个）拿契约指定的 19002, 其余节点从 19020 起顺延;
#   `endpoint` 给主节点, `endpoints[]` 给全部 —— 粒度仍然是 aggregate（见下）。
#
# ★ 内核限制（契约要求必须写进说明, 不许包装成 per-node）:
#   auth.type=password 时客户端 id 恒为 "user", /traffic 只有**一个聚合计数桶**,
#   没有 per-user、也没有 per-node 粒度（/online 同理只有 {"user":1}）。
#
# 回执形状（三条 B 线的共同契约）:
#   data{enabled, endpoint, granularity:"aggregate", format:"hy2-traffic",
#        secret_file, config_ref, reason}  + 本线的证据字段（nodes[]/units[]/verify[]/changes[]…）

# ---- 小工具 --------------------------------------------------------
_kctl_stats_secret_file() { printf '%s/.traffic-stats.secret' "$(_kctl_install_dir)"; }

_kctl_stats_one_line() {  # $1=文本 → 单行化（结果行用 \x1f 分隔, 值里不能出现分隔符/换行）
  printf '%s' "${1:-}" | tr '\n\r\t\037' '    '
}

_kctl_stats_read_secret() {  # $1=文件 → stdout 32 位 hex; 不存在/不合法 → 空 + rc=1
  local s=""
  [[ -f "$1" ]] || return 1
  s="$(tr -d ' \t\r\n' <"$1" 2>/dev/null || true)"
  [[ "$s" =~ ^[0-9a-f]{32}$ ]] || return 1
  printf '%s' "$s"
}

_kctl_stats_new_secret() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex 16; return 0; fi
  if command -v od >/dev/null 2>&1; then od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; return 0; fi
  python3 -c 'import secrets; print(secrets.token_hex(16))'
}

_kctl_stats_write_secret_file() {  # $1=路径 $2=secret（原子写, 0600 root）
  local f="$1" s="$2" tmp
  [[ -n "$s" ]] || return 1
  mkdir -p -- "${f%/*}" 2>/dev/null || true
  tmp="$(mktemp "${f%/*}/.traffic-stats.secret.XXXXXX" 2>/dev/null)" || return 1
  if ! ( umask 077; printf '%s' "$s" >"$tmp" ); then rm -f -- "$tmp"; return 1; fi
  chmod 600 -- "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
  chown root:root -- "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
  return 0
}

_kctl_stats_file_mode() {  # $1=文件 → 八进制权限（读不到 → 空）
  [[ -e "$1" ]] || return 1
  stat -c '%a' -- "$1" 2>/dev/null || stat -f '%Lp' -- "$1" 2>/dev/null || true
}

_kctl_stats_unit_of() {  # $1=节点名 → systemd 单元（default 用裸单元, 其余用模板实例）
  if [[ "$1" == "default" ]]; then printf 'hysteria-server.service'
  else printf 'hysteria-server@%s.service' "$1"; fi
}

_kctl_stats_unit_state() {  # $1=单元 → active|inactive|failed|unknown
  command -v systemctl >/dev/null 2>&1 || { printf 'unknown'; return 0; }
  timeout 5 systemctl is-active "$1" 2>/dev/null | head -n1 | tr -d ' \r' || true
}

_kctl_stats_tcp_listening() {  # $1=端口 → 0 在听 / 1 没在听 / 2 判不了
  local p="$1" out
  [[ -n "$p" ]] || return 2
  command -v ss >/dev/null 2>&1 || return 2
  out="$(ss -lnt 2>/dev/null || true)"
  [[ -n "$out" ]] || return 2
  printf '%s\n' "$out" | awk '{print $4}' | grep -Eq "[:.]${p}\$" && return 0
  return 1
}

_kctl_stats_listening_tri() {  # $1=端口 → true|false|unknown
  _kctl_stats_tcp_listening "$1"
  case $? in
    0) printf 'true' ;;
    1) printf 'false' ;;
    *) printf 'unknown' ;;
  esac
}

_kctl_stats_wait_active() {  # $1=单元 [$2=最多等几秒, 默认 20] → 0 active 稳定 1.5s
  local u="$1" secs="${2:-20}" waited=0 stable=0 limit
  limit=$(( secs * 10 ))
  while (( waited < limit )); do
    if [[ "$(_kctl_stats_unit_state "$u")" == "active" ]]; then
      stable=$(( stable + 1 ))
      (( stable >= 15 )) && return 0
    else
      stable=0
    fi
    sleep 0.1
    waited=$(( waited + 1 ))
  done
  return 1
}

_kctl_stats_jget() {  # $1=json $2=key → 值（bool 打印 True/False）
  python3 - "$1" "$2" <<'PY' 2>/dev/null || true
import json, sys
try:
    doc = json.loads(sys.argv[1])
except Exception:
    raise SystemExit(0)
v = doc.get(sys.argv[2]) if isinstance(doc, dict) else None
if isinstance(v, bool):
    sys.stdout.write("True" if v else "False")
elif isinstance(v, (dict, list)):
    sys.stdout.write(json.dumps(v, ensure_ascii=False))
elif v is not None:
    sys.stdout.write(str(v))
PY
}

_kctl_stats_kv() {  # $1=结果行文件 $2=key $3=type(b|n|s|null) $4=value
  printf 'K\x1f%s\x1f%s\x1f%s\n' "$2" "$3" "$(_kctl_stats_one_line "${4:-}")" >>"$1"
}

_kctl_stats_row() {  # $1=结果行文件; 其余=列（第一列是 kind）
  local buf="$1"; shift
  local out="" col first=1
  for col in "$@"; do
    if (( first )); then out="$(_kctl_stats_one_line "$col")"; first=0
    else out="$out"$'\x1f'"$(_kctl_stats_one_line "$col")"; fi
  done
  printf '%s\n' "$out" >>"$buf"
}

_kctl_stats_fail() {  # $1=code $2=msg $3=data $4=rc  （顺手清临时目录）
  [[ -n "${_STATS_TMP:-}" ]] && rm -rf -- "$_STATS_TMP" 2>/dev/null
  _json_fail "$1" "$2" "${3:-null}" "${4:-1}"
}

# ---- python helper（每次命令生成一份临时文件; 里面没有任何密钥, secret 只走 stdin）----
_kctl_stats_make_helper() {  # $1=落点 → 0 ok
  local out="$1"
  cat >"$out" <<'PYEOF'
import hashlib
import json
import os
import re
import socket
import sys
import tempfile
import urllib.error
import urllib.request

MARKER_RE = re.compile(r"^#\s*pcc-traffic-stats:")
LEAD_RE = re.compile(r"lead_nl=(\d)")
TS_ANY = re.compile(r"^trafficStats:")
HEX32 = re.compile(r"^[0-9a-f]{32}$")
MARKER_FMT = ('# pcc-traffic-stats: managed by kctl (lead_nl=%d); do not edit; '
              'remove via "kctl server stats disable"\n')


def jprint(doc):
    sys.stdout.write(json.dumps(doc, ensure_ascii=False) + "\n")


def read_text(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def sha256_file(path):
    h = hashlib.sha256()
    try:
        with open(path, "rb") as fh:
            for chunk in iter(lambda: fh.read(65536), b""):
                h.update(chunk)
    except Exception:
        return ""
    return h.hexdigest()


def indent_of(line):
    return len(line) - len(line.lstrip(" \t"))


def block_end(lines, idx):
    end = idx + 1
    j = idx + 1
    while j < len(lines):
        s = lines[j]
        if s.strip() == "":
            j += 1
            continue
        if indent_of(s) > 0:
            end = j + 1
            j += 1
            continue
        break
    return end


def parse_ts(lines):
    out = {"listen": "", "secret": "", "listen_set": False, "secret_set": False,
           "parse_ok": True, "block_idx": None, "marker_idx": None, "near": False}
    for i, ln in enumerate(lines):
        if TS_ANY.match(ln):
            out["block_idx"] = i
            break
    for i, ln in enumerate(lines):
        if MARKER_RE.match(ln):
            out["marker_idx"] = i
            break
    bi = out["block_idx"]
    if bi is None:
        return out
    mi = out["marker_idx"]
    out["near"] = bool(mi is not None and mi < bi and bi - mi <= 3)
    rest = lines[bi].split(":", 1)[1].strip() if ":" in lines[bi] else ""
    rest = rest.split(" #", 1)[0].strip()
    if rest.startswith("{"):
        body = rest.strip()
        if body.startswith("{"):
            body = body[1:]
        if body.rstrip().endswith("}"):
            body = body.rstrip()[:-1]
        for part in body.split(","):
            if ":" not in part:
                continue
            k, v = part.split(":", 1)
            k = k.strip().strip("\"'")
            v = v.strip().strip("\"'")
            if k == "listen":
                out["listen"], out["listen_set"] = v, bool(v)
            elif k == "secret":
                out["secret"], out["secret_set"] = v, bool(v)
        return out
    if rest and not rest.startswith("#"):
        out["parse_ok"] = False
        return out
    end = block_end(lines, bi)
    for ln in lines[bi + 1:end]:
        m = re.match(r"^[ \t]+([A-Za-z0-9_.-]+):[ \t]*(.*)$", ln)
        if not m:
            continue
        k = m.group(1)
        v = m.group(2).split(" #", 1)[0].strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        if k == "listen":
            out["listen"], out["listen_set"] = v, bool(v)
        elif k == "secret":
            out["secret"], out["secret_set"] = v, bool(v)
    return out


def is_loopback(listen):
    if not listen:
        return False
    addr = listen.rsplit(":", 1)[0].strip().strip("[]")
    return addr in ("127.0.0.1", "::1", "localhost")


def port_of(listen):
    if not listen:
        return ""
    p = listen.rsplit(":", 1)[-1].strip()
    return p if re.match(r"^\d{1,5}$", p) else ""


def yaml_ok_after(original, new):
    try:
        import yaml
    except Exception:
        return True
    try:
        yaml.safe_load(original)
    except Exception:
        return True          # 原本就解析不了: 不拿它当闸门（不替用户背锅）
    try:
        yaml.safe_load(new)
        return True
    except Exception:
        return False


def write_atomic(path, text):
    d = os.path.dirname(os.path.abspath(path)) or "."
    st = os.stat(path)
    fd, tmp = tempfile.mkstemp(prefix=".pcc-stats-", suffix=".yaml", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, st.st_mode & 0o7777)
        try:
            os.chown(tmp, st.st_uid, st.st_gid)
        except Exception:
            pass
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except Exception:
            pass
        raise


def node_name(path):
    base = os.path.basename(path)
    if base == "config.yaml":
        return "default"
    return base[:-5] if base.endswith(".yaml") else base


# ---------------------------------------------------------------- facts（只读）
def cmd_facts(secret_file, files):
    try:
        file_secret = read_text(secret_file).strip()
    except Exception:
        file_secret = ""
    for path in files:
        name = node_name(path)
        try:
            text = read_text(path)
        except Exception:
            print("\x1f".join([name, path, "0", "", "0", "0", "0", "0", "0", "", "", "", "0"]))
            continue
        lines = text.splitlines(keepends=True)
        ts = parse_ts(lines)
        present = 1 if ts["block_idx"] is not None else 0
        marker = 1 if (present and ts["near"]) else 0
        ours = 0
        if present:
            if marker:
                ours = 1
            elif (ts["secret_set"] and file_secret
                  and ts["secret"] == file_secret and is_loopback(ts["listen"])):
                ours = 1
        lead = 0
        if ts["marker_idx"] is not None:
            m = LEAD_RE.search(lines[ts["marker_idx"]])
            if m:
                lead = int(m.group(1))
        fp = hashlib.sha256(ts["secret"].encode()).hexdigest()[:8] if ts["secret_set"] else ""
        row = [name, path, str(present), ts["listen"] or "",
               "1" if is_loopback(ts["listen"]) else "0",
               "1" if ts["secret_set"] else "0", str(ours), str(marker), str(lead),
               sha256_file(path), fp, port_of(ts["listen"]),
               "1" if ts["parse_ok"] else "0"]
        print("\x1f".join(row))
    return 0


# ---------------------------------------------------------------- add（只加一个键）
def cmd_add(path, listen, secret):
    if not HEX32.match(secret or ""):
        jprint({"ok": False, "err": "secret 不是 32 位十六进制"})
        return 1
    if not is_loopback(listen):
        jprint({"ok": False, "err": "listen 必须是回环地址（契约红线）: %r" % listen})
        return 1
    try:
        text = read_text(path)
    except Exception as e:
        jprint({"ok": False, "err": "读取失败: %s" % e})
        return 1
    lines = text.splitlines(keepends=True)
    ts = parse_ts(lines)
    if ts["block_idx"] is not None:
        has_secret = bool(ts["secret"])
        jprint({"ok": True, "changed": False, "reason": "already_present",
                "listen": ts["listen"], "secret_set": has_secret,
                "sha256": sha256_file(path)})
        return 0

    lead = 0 if (text == "" or text.endswith("\n")) else 1
    marker = MARKER_FMT % lead
    block = ["trafficStats:\n", "  listen: %s\n" % listen, "  secret: %s\n" % secret]
    orphan = ts["marker_idx"]
    if orphan is not None:
        m = LEAD_RE.search(lines[orphan])
        if m:
            lead = int(m.group(1))
        old = lines[orphan].rstrip("\n")
        old = LEAD_RE.sub("lead_nl=%d" % lead, old)
        marker = old + "\n"
        new_text = "".join(lines[:orphan] + [marker] + block + lines[orphan + 1:])
        how = "replaced_orphan_marker"
    else:
        new_text = text + ("\n" if lead else "") + marker + "".join(block)
        how = "appended"
    if not yaml_ok_after(text, new_text):
        jprint({"ok": False, "err": "写入后 YAML 无法解析, 已放弃（原文件未改）"})
        return 1
    try:
        write_atomic(path, new_text)
    except Exception as e:
        jprint({"ok": False, "err": "写入失败: %s" % e})
        return 1
    jprint({"ok": True, "changed": True, "reason": how, "lead_nl": lead,
            "listen": listen, "sha256": sha256_file(path)})
    return 0


# ---------------------------------------------------------------- remove（只删这一个键）
def cmd_remove(path, secret_file):
    try:
        text = read_text(path)
    except Exception as e:
        jprint({"ok": False, "err": "读取失败: %s" % e})
        return 1
    try:
        file_secret = read_text(secret_file).strip()
    except Exception:
        file_secret = ""
    lines = text.splitlines(keepends=True)
    ts = parse_ts(lines)
    if ts["block_idx"] is None:
        if ts["marker_idx"] is not None:
            new_text = "".join(lines[:ts["marker_idx"]] + lines[ts["marker_idx"] + 1:])
            try:
                write_atomic(path, new_text)
            except Exception as e:
                jprint({"ok": False, "err": "写入失败: %s" % e})
                return 1
            jprint({"ok": True, "changed": True, "reason": "removed_orphan_marker",
                    "removed": 1, "sha256": sha256_file(path)})
            return 0
        jprint({"ok": True, "changed": False, "reason": "absent", "sha256": sha256_file(path)})
        return 0

    ours = ts["near"] or (ts["secret_set"] and file_secret
                          and ts["secret"] == file_secret and is_loopback(ts["listen"]))
    if not ours:
        jprint({"ok": True, "changed": False, "reason": "foreign_block",
                "listen": ts["listen"], "sha256": sha256_file(path)})
        return 0

    end = block_end(lines, ts["block_idx"])
    start = ts["block_idx"]
    lead = 0
    if ts["near"]:
        start = ts["marker_idx"]
        m = LEAD_RE.search(lines[ts["marker_idx"]])
        if m:
            lead = int(m.group(1))
    new_text = "".join(lines[:start] + lines[end:])
    if lead == 1 and new_text.endswith("\n"):
        new_text = new_text[:-1]
    if not yaml_ok_after(text, new_text):
        jprint({"ok": False, "err": "删除后 YAML 无法解析, 已放弃（原文件未改）"})
        return 1
    try:
        write_atomic(path, new_text)
    except Exception as e:
        jprint({"ok": False, "err": "写入失败: %s" % e})
        return 1
    jprint({"ok": True, "changed": True, "reason": "removed", "removed": end - start,
            "lead_nl": lead, "sha256": sha256_file(path)})
    return 0


# ------------------------------------------------ secret-from-blocks（只用来回收既有 secret）
def cmd_secret_from_blocks(secret_file, files):
    try:
        cur = read_text(secret_file).strip()
        if HEX32.match(cur):
            jprint({"ok": True, "wrote": False, "reason": "already_present"})
            return 0
    except Exception:
        pass
    secrets = set()
    for path in files:
        try:
            ts = parse_ts(read_text(path).splitlines(keepends=True))
        except Exception:
            continue
        if ts["block_idx"] is not None and ts["secret_set"]:
            secrets.add(ts["secret"])
    if len(secrets) != 1:
        jprint({"ok": True, "wrote": False,
                "reason": "no_existing_secret" if not secrets else "conflict"})
        return 0
    secret = secrets.pop()
    if not HEX32.match(secret):
        jprint({"ok": True, "wrote": False, "reason": "existing_secret_not_hex"})
        return 0
    d = os.path.dirname(os.path.abspath(secret_file)) or "."
    try:
        fd, tmp = tempfile.mkstemp(prefix=".pcc-stats-secret-", dir=d)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(secret)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, secret_file)
    except Exception as e:
        jprint({"ok": False, "err": "写 secret 文件失败: %s" % e})
        return 1
    jprint({"ok": True, "wrote": True, "reason": "recovered_from_yaml"})
    return 0


# ---------------------------------------------------------------- 端口挑选
def tcp_free(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("127.0.0.1", port))
        return True
    except OSError:
        return False
    finally:
        s.close()


def udp_free(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.bind(("127.0.0.1", port))
        return True
    except OSError:
        return False
    finally:
        s.close()


def cmd_alloc_port(count, used_csv):
    used = set()
    for part in (used_csv or "").split(","):
        part = part.strip()
        if part.isdigit():
            used.add(int(part))
    out = []
    if count > 0 and 19002 not in used and tcp_free(19002):
        out.append(19002)
        used.add(19002)
    p = 19020
    while len(out) < count and p <= 19099:
        if p not in used and tcp_free(p):
            out.append(p)
            used.add(p)
        p += 1
    print(",".join(str(x) for x in out))
    return 0


# ---------------------------------------------------------------- 预检候选（只改端口, 不碰生产文件）
def cmd_candidate(src, dst):
    text = read_text(src)
    has_acme = bool(re.search(r"^acme:", text, flags=re.M))
    m = re.search(r"^([ \t]*)listen:[ \t]*(.*)$", text, flags=re.M)
    if not m:
        jprint({"ok": False, "reason": "配置里没有 listen 行（占位配置, 无法预检）",
                "has_acme": has_acme})
        return 0
    raw = m.group(2).split("#", 1)[0].strip()
    quote = ""
    if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in "\"'":
        quote, raw = raw[0], raw[1:-1]
    portpart = raw.rsplit(":", 1)[-1]
    rng = re.match(r"^(\d+)(?:-(\d+))?$", portpart)
    if not rng:
        jprint({"ok": False, "reason": "listen 端口形态无法解析: %r" % m.group(2)[:40],
                "has_acme": has_acme})
        return 0

    def pick(span=0):
        for _ in range(300):
            p = 30000
            import random
            p = random.randint(30000, 60999 - span)
            if tcp_free(p) and udp_free(p):
                return p
        raise SystemExit("找不到空闲端口")

    start = int(rng.group(1))
    end = int(rng.group(2) or rng.group(1))
    span = end - start
    newport = pick(span)
    ports = str(newport) if span == 0 else "%d-%d" % (newport, newport + span)
    newval = "%s:%s%s" % (quote, ports, quote)
    text = text[:m.start(2)] + newval + text[m.end(2):]
    lines = text.splitlines(keepends=True)
    stats_listen = ""
    ts = parse_ts(lines)
    if ts["block_idx"] is not None:
        sp = pick(0)
        stats_listen = "127.0.0.1:%d" % sp
        bi = ts["block_idx"]
        rest = lines[bi].split(":", 1)[1].strip()
        if rest.startswith("{"):
            lines[bi] = re.sub(r"listen\s*:\s*[^,}]+",
                               'listen: "%s"' % stats_listen, lines[bi], count=1)
        else:
            bend = block_end(lines, bi)
            for j in range(bi + 1, bend):
                if re.match(r"^[ \t]+listen:", lines[j]):
                    pre = lines[j].split("listen:", 1)[0]
                    tail = "\n" if lines[j].endswith("\n") else ""
                    lines[j] = pre + "listen: " + stats_listen + tail
                    break
        text = "".join(lines)
    d = os.path.dirname(os.path.abspath(dst)) or "."
    fd, tmp = tempfile.mkstemp(prefix=".pcc-cand-", suffix=".yaml", dir=d)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.chmod(tmp, 0o600)
    os.replace(tmp, dst)
    jprint({"ok": True, "port": ports, "stats_listen": stats_listen,
            "has_acme": has_acme, "sha256": sha256_file(dst)})
    return 0


# ---------------------------------------------------------------- 本机探测（不打印 secret）
def http_get(url, secret, timeout=3):
    req = urllib.request.Request(url, headers={"Authorization": secret})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.getcode(), r.read(8192).decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, ""
    except Exception:
        return None, ""


def cmd_probe(base, secret):
    code, body = http_get(base.rstrip("/") + "/traffic", secret)
    parsed = None
    try:
        doc = json.loads(body) if body else None
        if isinstance(doc, dict):
            parsed = doc
    except Exception:
        parsed = None
    ocode, obody = http_get(base.rstrip("/") + "/online", secret)
    ok = code == 200 and parsed is not None
    jprint({"ok": ok, "http_status": code, "body": body[:300],
            "parsed": parsed, "online_status": ocode, "online_body": obody[:120]})
    return 0


def main():
    if len(sys.argv) < 2:
        jprint({"ok": False, "err": "缺少 mode"})
        return 2
    mode = sys.argv[1]
    if mode == "facts":
        return cmd_facts(sys.argv[2], sys.argv[3:])
    if mode == "add":
        return cmd_add(sys.argv[2], sys.argv[3], sys.stdin.read().strip())
    if mode == "remove":
        return cmd_remove(sys.argv[2], sys.argv[3])
    if mode == "secret-from-blocks":
        return cmd_secret_from_blocks(sys.argv[2], sys.argv[3:])
    if mode == "alloc-port":
        return cmd_alloc_port(int(sys.argv[2]), sys.argv[3] if len(sys.argv) > 3 else "")
    if mode == "candidate":
        return cmd_candidate(sys.argv[2], sys.argv[3])
    if mode == "probe":
        return cmd_probe(sys.argv[2], sys.stdin.read().strip())
    jprint({"ok": False, "err": "未知 mode: %s" % mode})
    return 2


if __name__ == "__main__":
    sys.exit(main())
PYEOF
  chmod 600 -- "$out" 2>/dev/null || true
  [[ -s "$out" ]] || return 1
  return 0
}

# ---- 节点表（active 优先 → 主节点拿 19002；再按文件名）----------------------
_kctl_stats_order_files() {  # 设置 _ORD_FILES / _ORD_NAMES（调用方需先 local -a）
  _ORD_FILES=(); _ORD_NAMES=()
  local etc f n st pass
  etc="$(_kctl_etc_dir)"
  local -a all=()
  for f in "$etc"/*.yaml; do
    [[ -f "$f" ]] || continue
    [[ "$(basename -- "$f")" == "config.yaml" ]] && _kctl_placeholder_config "$f" && continue
    all+=("$f")
  done
  for pass in 0 1; do
    for f in ${all[@]+"${all[@]}"}; do
      n="$(_kctl_stats_node_name "$f")"
      st="$(_kctl_stats_unit_state "$(_kctl_stats_unit_of "$n")")"
      if { [[ $pass -eq 0 && "$st" == "active" ]] || [[ $pass -eq 1 && "$st" != "active" ]]; }; then
        _ORD_FILES+=("$f"); _ORD_NAMES+=("$n")
      fi
    done
  done
  (( ${#_ORD_FILES[@]} > 0 ))
}

_kctl_stats_node_name() {  # $1=yaml → 节点名（config.yaml = default）
  local b
  b="$(basename -- "$1" .yaml)"
  [[ "$b" == "config" ]] && b="default"
  printf '%s' "$b"
}

_kctl_stats_fill_facts() {  # $1=helper $2=secret_file ; 其余=files（顺序=优先级）
  local helper="$1" secret_file="$2"; shift 2
  local out="" a b c d e f g h i j k l m
  out="$(python3 "$helper" facts "$secret_file" "$@" 2>/dev/null)" || return 1
  while IFS=$'\x1f' read -r a b c d e f g h i j k l m; do
    [[ -n "$a" ]] || continue
    _S_NAME+=("$a"); _S_FILE+=("$b"); _S_PRESENT+=("$c"); _S_LISTEN+=("$d")
    _S_LO+=("$e"); _S_SECRET+=("$f"); _S_OURS+=("$g"); _S_MARKER+=("$h")
    _S_LEAD+=("$i"); _S_SHA+=("$j"); _S_FP+=("$k"); _S_PORT+=("$l")
  done <<<"$out"
  return 0
}

# ---- 备份 / 回滚 -----------------------------------------------------------
_kctl_stats_restore_files() {  # $1=备份目录 ; 其余=要恢复的文件
  local bdir="$1"; shift
  local f rc=0
  for f in "$@"; do
    if [[ -f "$bdir/$(basename -- "$f")" ]]; then
      cp -p -- "$bdir/$(basename -- "$f")" "$f" || rc=1
    else
      rc=1
    fi
  done
  return $rc
}

_kctl_stats_unit_states_snapshot() {  # 填 _U_NAME/_U_UNIT/_U_STATE_BEFORE（调用方 local -a 三个数组）
  local i u
  for i in "${!_S_NAME[@]}"; do
    u="$(_kctl_stats_unit_of "${_S_NAME[$i]}")"
    _U_NAME+=("${_S_NAME[$i]}")
    _U_UNIT+=("$u")
    _U_STATE_BEFORE+=("$(_kctl_stats_unit_state "$u")")
  done
}

_kctl_stats_restart_units() {  # 重启**所有**改前 active 的实例, 逐个确认 active 稳定 1.5s
  local i u before
  for i in "${!_U_NAME[@]}"; do
    u="${_U_UNIT[$i]}"
    before="${_U_STATE_BEFORE[$i]:-unknown}"
    if [[ "$before" != "active" ]]; then
      _U_STATE_AFTER[$i]="$before"
      _U_RESTARTED[$i]="false"
      _U_VERIFIED[$i]="true"      # 没在跑的不动它（不改用户意图）, 也不算失败
      continue
    fi
    timeout 30 systemctl restart "$u" >/dev/null 2>&1 || true
    _U_RESTARTED[$i]="true"
    if _kctl_stats_wait_active "$u" 20; then
      _U_STATE_AFTER[$i]="active"
      _U_VERIFIED[$i]="true"
    else
      _U_STATE_AFTER[$i]="$(_kctl_stats_unit_state "$u")"
      _U_VERIFIED[$i]="false"
    fi
  done
}

_kctl_stats_units_all_ok() {  # 0 = 每个改前 active 的实例都 active
  local i
  for i in "${!_U_NAME[@]}"; do
    [[ "${_U_VERIFIED[$i]:-false}" == "true" ]] || return 1
  done
  return 0
}

_kctl_stats_unit_log_tail() {  # $1=unit → 最后 20 行（失败取证）
  timeout 10 journalctl -u "$1" -n 20 --no-pager 2>/dev/null | tail -n 20 || true
}

# ---- 内核预检（候选副本: 只换端口, 用真内核解析一遍）------------------------
_kctl_stats_preflight() {  # $1=helper $2=yaml $3=tmpdir $4=tag $5=名字
  # 设置 _PF_RES_STATE(ok|warn|failed|skipped) _PF_RES_DETAIL _PF_RES_LOG
  _PF_RES_STATE="skipped"; _PF_RES_DETAIL=""; _PF_RES_LOG=""
  local helper="$1" src="$2" tmp="$3" tag="$4" name="$5"
  local bin
  bin="$(_kctl_bin_path)"
  if [[ -z "$bin" ]]; then
    _PF_RES_DETAIL="找不到 hysteria 二进制, 跳过内核预检（改完靠重启确认）"
    return 0
  fi
  local cand="$tmp/cand-$tag.yaml" res=""
  if ! python3 "$helper" candidate "$src" "$cand" >"$tmp/cand-$tag.json" 2>"$tmp/cand-$tag.err"; then
    _PF_RES_DETAIL="预检候选生成失败: $(tail -n 1 "$tmp/cand-$tag.err" 2>/dev/null)"
    return 0
  fi
  res="$(cat "$tmp/cand-$tag.json" 2>/dev/null || true)"
  if [[ "$(_kctl_stats_jget "$res" ok)" != "True" ]]; then
    _PF_RES_DETAIL="跳过内核预检: $(_kctl_stats_jget "$res" reason)"
    return 0
  fi
  if [[ "$(_kctl_stats_jget "$res" has_acme)" == "True" ]]; then
    _PF_RES_DETAIL="节点用 ACME 签证书: 预检会真去申请证书/占 80 端口, 跳过（靠重启确认）"
    return 0
  fi
  local logf="$tmp/pf-$tag.log" pid waited=0 limit=100 verdict=""
  : >"$logf" 2>/dev/null || true
  "$bin" server --disable-update-check -c "$cand" >"$logf" 2>&1 &
  pid=$!
  while (( waited < limit )); do
    if grep -aq "server up and running" "$logf" 2>/dev/null; then verdict="ok"; break; fi
    if grep -aq "invalid config\|FATAL" "$logf" 2>/dev/null; then verdict="failed"; break; fi
    if grep -aq "unknown flag\|flag provided but not defined" "$logf" 2>/dev/null; then
      verdict="skip-flag"; break
    fi
    kill -0 "$pid" 2>/dev/null || { verdict="gone"; break; }
    sleep 0.1
    waited=$(( waited + 1 ))
  done
  if [[ -n "$pid" ]]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  case "$verdict" in
    ok)
      if grep -aq "traffic stats server up and running" "$logf" 2>/dev/null; then
        _PF_RES_STATE="ok"
        _PF_RES_DETAIL="内核解析通过, 且真的起了 trafficStats 监听 $(_kctl_stats_jget "$res" stats_listen)"
      else
        _PF_RES_STATE="warn"
        _PF_RES_DETAIL="内核解析通过（日志里没有 traffic stats 行, 该内核版本可能不认这个键; 生产仍会写入, 由重启后的 /traffic 探测判定）"
      fi ;;
    failed|gone)
      if grep -aq "server up and running" "$logf" 2>/dev/null; then
        _PF_RES_STATE="ok"; _PF_RES_DETAIL="内核解析通过"
      else
        _PF_RES_STATE="failed"
        _PF_RES_LOG="$(tail -n 20 "$logf" 2>/dev/null)"
        _PF_RES_DETAIL="内核拒绝候选配置（生产 yaml 将立即回滚, 不重启）"
      fi ;;
    skip-flag)
      _PF_RES_DETAIL="内核版本不认 --disable-update-check, 跳过预检" ;;
    *)
      _PF_RES_DETAIL="预检超时（${limit}00ms 内没等到内核启动日志）, 跳过" ;;
  esac
  return 0
}

# ---- 结果行 → 单行 JSON ------------------------------------------------
_kctl_stats_render() {  # $1=结果行文件
  python3 - "$1" <<'PY'
import json, sys

path = sys.argv[1]
BOOL = {"present", "loopback", "secret_set", "ours", "restarted", "verified", "ok"}
INT = {"http_status"}
TRI = {"port_listening"}
KIND_FIELDS = {
    "node": ["name", "file", "present", "listen", "loopback", "secret_set", "ours",
             "port_listening", "unit", "unit_state", "sha256", "port"],
    "unit": ["name", "unit", "state_before", "state_after", "restarted", "verified",
             "port", "port_listening"],
    "preflight": ["name", "state", "detail"],
    "verify": ["name", "url", "ok", "http_status", "body", "error", "online"],
    "change": ["name", "action", "file", "sha256_before", "sha256_after"],
    "endpoint": ["name", "url", "port"],
    "warning": ["message"],
    "error": ["message"],
    "note": ["message"],
}
LIST_NAME = {"node": "nodes", "unit": "units", "preflight": "preflight",
             "verify": "verify", "change": "changes", "endpoint": "endpoints",
             "warning": "warnings", "error": "errors", "note": "notes"}


def conv(field, raw):
    raw = "" if raw is None else raw
    if field in BOOL:
        return raw == "true"
    if field in TRI:
        if raw in ("true", "false"):
            return raw == "true"
        return None
    if field in INT:
        try:
            return int(raw)
        except Exception:
            return None
    if raw == "" and field in ("http_status",):
        return None
    return raw


data = {}
lists = {}
try:
    fh = open(path, encoding="utf-8")
except Exception:
    print(json.dumps({}, ensure_ascii=False))
    raise SystemExit(0)
for line in fh:
    line = line.rstrip("\n")
    if not line:
        continue
    parts = line.split("\x1f")
    tag = parts[0]
    if tag == "K" and len(parts) >= 3:
        key, typ = parts[1], parts[2]
        val = parts[3] if len(parts) > 3 else ""
        if typ == "b":
            data[key] = val == "true"
        elif typ == "n":
            try:
                data[key] = int(val)
            except Exception:
                data[key] = None
        elif typ == "null":
            data[key] = None
        elif typ == "j":
            try:
                data[key] = json.loads(val)
            except Exception:
                data[key] = val
        else:
            data[key] = val
    elif tag in KIND_FIELDS:
        fields = KIND_FIELDS[tag]
        obj = {}
        for i, name in enumerate(fields):
            obj[name] = conv(name, parts[i + 1] if len(parts) > i + 1 else "")
        lists.setdefault(LIST_NAME[tag], []).append(obj)
for k, v in lists.items():
    data[k] = v
print(json.dumps(data, ensure_ascii=False))
PY
}

# ---- 公共尾巴: 汇总 unit / verify / change 行 ---------------------------
_kctl_stats_emit_units() {  # $1=buf
  local buf="$1" i
  [[ ${#_U_NAME[@]} -eq 0 ]] && return 0
  for i in "${!_U_NAME[@]}"; do
    _kctl_stats_row "$buf" unit "${_U_NAME[$i]}" "${_U_UNIT[$i]}" \
      "${_U_STATE_BEFORE[$i]:-unknown}" "${_U_STATE_AFTER[$i]:-unknown}" \
      "${_U_RESTARTED[$i]:-false}" "${_U_VERIFIED[$i]:-false}" \
      "${_S_PORT[$i]:-}" "$(_kctl_stats_listening_tri "${_S_PORT[$i]:-}")"
  done
}

_kctl_stats_emit_nodes() {  # $1=buf $2=secret_file
  local buf="$1" secret_file="$2" i listen port
  for i in "${!_S_NAME[@]}"; do
    listen="${_S_LISTEN[$i]:-}"
    port="${_S_PORT[$i]:-}"
    _kctl_stats_row "$buf" node "${_S_NAME[$i]}" "${_S_FILE[$i]}" \
      "$([[ "${_S_PRESENT[$i]}" == "1" ]] && printf true || printf false)" \
      "$listen" \
      "$([[ "${_S_LO[$i]}" == "1" ]] && printf true || printf false)" \
      "$([[ "${_S_SECRET[$i]}" == "1" ]] && printf true || printf false)" \
      "$([[ "${_S_OURS[$i]}" == "1" ]] && printf true || printf false)" \
      "$(_kctl_stats_listening_tri "$port")" \
      "$(_kctl_stats_unit_of "${_S_NAME[$i]}")" \
      "$(_kctl_stats_unit_state "$(_kctl_stats_unit_of "${_S_NAME[$i]}")")" \
      "${_S_SHA[$i]:-}" "$port"
  done
}

# ---- 公共前置: 目录/临时区/helper/facts --------------------------------
_kctl_stats_prelude() {  # 设置 _STATS_TMP/_STATS_HELPER/_STATS_BUF/_STATS_ETC/_STATS_INSTALL/_STATS_SECRET_FILE
  _STATS_TMP=""; _STATS_HELPER=""; _STATS_BUF=""
  _STATS_ETC="$(_kctl_etc_dir)"
  _STATS_INSTALL="$(_kctl_install_dir)"
  _STATS_SECRET_FILE="$_STATS_INSTALL/.traffic-stats.secret"
  command -v python3 >/dev/null 2>&1 || return 7
  _STATS_TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-stats.XXXXXX" 2>/dev/null)" || return 1
  _STATS_HELPER="$_STATS_TMP/helper.py"
  _STATS_BUF="$_STATS_TMP/result.tsv"
  : >"$_STATS_BUF" 2>/dev/null || true
  _kctl_stats_make_helper "$_STATS_HELPER" || { rm -rf -- "$_STATS_TMP"; _STATS_TMP=""; return 1; }
  return 0
}

# ---- status（只读）----------------------------------------------------
_kctl_cmd_server_stats_status() {
  local _STATS_TMP=""
  [[ $# -eq 0 ]] || { _json_fail INVALID_ARGUMENT "status 不接受参数" "null" 2; return 2; }
  _kctl_stats_prelude || {
    if [[ $? -eq 7 ]]; then _json_fail MISSING_DEPENDENCY "缺少 python3（读节点 yaml 依赖它）" "null" 7; return 7; fi
    _json_fail INTERNAL "无法准备临时工作区" "null" 1; return 1
  }

  local -a _ORD_FILES=() _ORD_NAMES=()
  if ! _kctl_stats_order_files; then
    rm -rf -- "$_STATS_TMP"
    _json_fail NOT_FOUND "没有任何服务端节点 yaml（${_STATS_ETC}/*.yaml）" "null" 4; return 4
  fi
  local -a _S_NAME=() _S_FILE=() _S_PRESENT=() _S_LISTEN=() _S_LO=() _S_SECRET=() \
            _S_OURS=() _S_MARKER=() _S_LEAD=() _S_SHA=() _S_FP=() _S_PORT=()
  if ! _kctl_stats_fill_facts "$_STATS_HELPER" "$_STATS_SECRET_FILE" "${_ORD_FILES[@]}"; then
    rm -rf -- "$_STATS_TMP"
    _json_fail INTERNAL "读取节点 yaml 失败" "null" 1; return 1
  fi

  local buf="$_STATS_BUF" i total=${#_S_NAME[@]} present=0 lo_bad=0 secret_missing=0
  local primary=-1 p_port="" listen="" endpoint="" enabled=false reason="" cfg_ref="" cfg_files=""
  for i in "${!_S_NAME[@]}"; do
    if [[ "${_S_PRESENT[$i]}" == "1" ]]; then
      present=$(( present + 1 ))
      [[ "${_S_LO[$i]}" == "1" ]] || lo_bad=$(( lo_bad + 1 ))
      [[ "${_S_SECRET[$i]}" == "1" ]] || secret_missing=$(( secret_missing + 1 ))
    fi
  done
  # 主节点: 端口 19002 的持有者；否则第一个有 trafficStats 的节点；否则第一个节点
  for i in "${!_S_NAME[@]}"; do
    if [[ "${_S_PRESENT[$i]}" == "1" && "${_S_PORT[$i]}" == "19002" ]]; then primary=$i; break; fi
  done
  if (( primary < 0 )); then
    for i in "${!_S_NAME[@]}"; do
      [[ "${_S_PRESENT[$i]}" == "1" ]] && { primary=$i; break; }
    done
  fi
  (( primary < 0 )) && primary=0
  listen="${_S_LISTEN[$primary]:-}"
  p_port="${_S_PORT[$primary]:-}"
  cfg_ref="${_S_FILE[$primary]:-}"
  for i in "${!_S_NAME[@]}"; do cfg_files+="${_S_FILE[$i]}"$'\n'; done
  cfg_files="${cfg_files%$'\n'}"

  local secret_file_val="null"
  local secret_mode="" secret_len=0
  local sk=""
  if sk="$(_kctl_stats_read_secret "$_STATS_SECRET_FILE")"; then
    secret_file_val="$_STATS_SECRET_FILE"
    secret_len=${#sk}
    secret_mode="$(_kctl_stats_file_mode "$_STATS_SECRET_FILE")"
  fi

  if (( total > 0 && present == total && lo_bad == 0 && secret_missing == 0 )); then
    enabled=true
    [[ -n "$listen" ]] && endpoint="http://${listen}"
  else
    if (( total == 0 )); then
      reason="未启用（默认关闭）: 一个服务端节点 yaml 都没有"
    elif (( present == 0 )); then
      reason="未启用（默认关闭）: 节点 yaml 里没有 trafficStats 段（这是内核默认: 不配就没有 /traffic 端点）"
    elif (( present < total )); then
      local miss=""
      for i in "${!_S_NAME[@]}"; do
        [[ "${_S_PRESENT[$i]}" == "1" ]] || miss+="${_S_NAME[$i]} "
      done
      reason="只有 ${present}/${total} 个节点有 trafficStats（缺: ${miss% }）: 未完整启用"
    elif (( lo_bad > 0 )); then
      reason="有 trafficStats 但 listen 不是回环地址（契约红线只允许 127.0.0.1）: 不算启用"
    else
      reason="有 trafficStats 但没读到 secret: 不算启用（secret 只在节点 yaml 里, 面板需要的 secret_file 缺失）"
    fi
    if [[ -z "$secret_file_val" || "$secret_file_val" == "null" ]]; then
      reason="$reason; secret_file 不存在（enable 会生成 0600 的 32 hex 文件）"
    fi
  fi

  local limitation="auth.type=password 时 client id 恒为 user，只有聚合、没有 per-user/per-node 粒度"
  local msg
  if [[ "$enabled" == "true" ]]; then
    msg="已启用: 主端点 ${endpoint}（granularity=aggregate, format=hy2-traffic）。粒度说明: ${limitation}"
  else
    msg="${reason}。默认关闭时节点 yaml 逐字节不变。粒度说明: ${limitation}"
  fi

  _kctl_stats_kv "$buf" enabled b "$enabled"
  if [[ -n "$endpoint" ]]; then _kctl_stats_kv "$buf" endpoint s "$endpoint"
  else _kctl_stats_kv "$buf" endpoint null ""; fi
  _kctl_stats_kv "$buf" granularity s "aggregate"
  _kctl_stats_kv "$buf" format s "hy2-traffic"
  if [[ "$secret_file_val" != "null" ]]; then _kctl_stats_kv "$buf" secret_file s "$secret_file_val"
  else _kctl_stats_kv "$buf" secret_file null ""; fi
  _kctl_stats_kv "$buf" config_ref s "$cfg_ref"
  _kctl_stats_kv "$buf" reason s "$reason"
  _kctl_stats_kv "$buf" action s "status"
  _kctl_stats_kv "$buf" changed b false
  _kctl_stats_kv "$buf" node_count n "$total"
  _kctl_stats_kv "$buf" node_with_traffic_stats n "$present"
  _kctl_stats_kv "$buf" primary_node s "${_S_NAME[$primary]:-}"
  _kctl_stats_kv "$buf" port s "$p_port"
  _kctl_stats_kv "$buf" port_listening s "$(_kctl_stats_listening_tri "$p_port")"
  _kctl_stats_kv "$buf" secret_file_present b "$([[ "$secret_file_val" != "null" ]] && printf true || printf false)"
  _kctl_stats_kv "$buf" secret_file_mode s "$secret_mode"
  _kctl_stats_kv "$buf" secret_length n "$secret_len"
  _kctl_stats_kv "$buf" granularity_note s "$limitation"
  _kctl_stats_kv "$buf" endpoint_hint s "GET /traffic 与 /online 都要带 Authorization: <secret_file 内容>"
  _kctl_stats_kv "$buf" config_files j "$(python3 - "$cfg_files" <<'PY'
import json, sys
print(json.dumps([x for x in sys.argv[1].split("\n") if x], ensure_ascii=False))
PY
)"
  _kctl_stats_kv "$buf" readonly b true
  _kctl_stats_kv "$buf" root_required b false

  if [[ "$enabled" == "true" ]] && [[ "$(_kctl_stats_listening_tri "$p_port")" != "true" ]]; then
    _kctl_stats_row "$buf" warning "配置已在, 但本机 ${p_port:-?} 端口没有监听: 节点当前没在跑（没进程就没有 /traffic）; 启动节点后再读"
  fi
  if (( present > 0 )); then
    local multi=""
    for i in "${!_S_NAME[@]}"; do
      [[ "${_S_PRESENT[$i]}" == "1" ]] && multi+="${_S_NAME[$i]}=${_S_LISTEN[$i]} "
    done
    if (( present > 1 )); then
      _kctl_stats_row "$buf" warning "每个节点各自一个回环监听（hysteria 是每节点一个进程, 共用端口会让后启动的节点 FATAL 退出）: ${multi% }"
    fi
  fi
  if [[ "${_S_OURS[$primary]:-0}" == "0" && "${_S_PRESENT[$primary]:-0}" == "1" ]]; then
    _kctl_stats_row "$buf" warning "主节点的 trafficStats 不是 kctl 加的（无标记, secret 也对不上）: disable 不会删它"
  fi
  _kctl_stats_row "$buf" endpoint "${_S_NAME[$primary]:-}" "$endpoint" "$p_port"
  for i in "${!_S_NAME[@]}"; do
    [[ "${_S_PRESENT[$i]}" == "1" ]] || continue
    local u="http://${_S_LISTEN[$i]}"
    _kctl_stats_row "$buf" endpoint "${_S_NAME[$i]}" "$u" "${_S_PORT[$i]:-}"
  done
  _kctl_stats_emit_nodes "$buf" "$_STATS_SECRET_FILE"
  local payload
  payload="$(_kctl_stats_render "$buf" 2>/dev/null || printf '{}')"
  rm -rf -- "$_STATS_TMP"
  _kctl_emit "$payload" "$msg"
  return 0
}

# ---- enable（默认关闭 → 打开）------------------------------------------
_kctl_stats_enable() {
  local _t0=$SECONDS
  local _STATS_TMP=""
  [[ $# -eq 0 ]] || { _json_fail INVALID_ARGUMENT "enable 不接受参数（端口与 secret 自动分配, 见 capabilities.server.stats）" "null" 2; return 2; }
  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  if ! command -v systemctl >/dev/null 2>&1; then
    _json_fail MISSING_DEPENDENCY "缺 systemctl: 无法 daemon-reload / 重启节点实例" "null" 7; return 7
  fi
  _kctl_stats_prelude
  case $? in
    0) : ;;
    7) _json_fail MISSING_DEPENDENCY "缺少 python3（写节点 yaml 依赖它）" "null" 7; return 7 ;;
    *) _json_fail INTERNAL "无法准备临时工作区" "null" 1; return 1 ;;
  esac

  local -a _ORD_FILES=() _ORD_NAMES=()
  if ! _kctl_stats_order_files; then
    rm -rf -- "$_STATS_TMP"
    _json_fail NOT_FOUND "没有任何服务端节点 yaml（${_STATS_ETC}/*.yaml）" "null" 4; return 4
  fi
  local -a _S_NAME=() _S_FILE=() _S_PRESENT=() _S_LISTEN=() _S_LO=() _S_SECRET=() \
            _S_OURS=() _S_MARKER=() _S_LEAD=() _S_SHA=() _S_FP=() _S_PORT=()
  if ! _kctl_stats_fill_facts "$_STATS_HELPER" "$_STATS_SECRET_FILE" "${_ORD_FILES[@]}"; then
    rm -rf -- "$_STATS_TMP"
    _json_fail INTERNAL "读取节点 yaml 失败" "null" 1; return 1
  fi

  local i k need_n
  local -a _need=() _warn=()
  for i in "${!_S_NAME[@]}"; do
    [[ "${_S_PRESENT[$i]}" == "1" ]] || _need+=("$i")
  done

  # ---- secret: 已有文件 > 从既有 trafficStats 回收 > 新生成 32 hex ----
  local secret="" secret_created=false
  secret="$(_kctl_stats_read_secret "$_STATS_SECRET_FILE" || true)"
  if [[ -z "$secret" ]]; then
    python3 "$_STATS_HELPER" secret-from-blocks "$_STATS_SECRET_FILE" "${_ORD_FILES[@]}" >/dev/null 2>&1 || true
    secret="$(_kctl_stats_read_secret "$_STATS_SECRET_FILE" || true)"
  fi
  if [[ -z "$secret" ]]; then
    secret="$(_kctl_stats_new_secret | tr -d ' \r\n')"
    if ! [[ "$secret" =~ ^[0-9a-f]{32}$ ]]; then
      rm -rf -- "$_STATS_TMP"
      _json_fail INTERNAL "随机 secret 生成失败（openssl/od/python3 都不可用?）" "null" 1; return 1
    fi
    if ! _kctl_stats_write_secret_file "$_STATS_SECRET_FILE" "$secret"; then
      rm -rf -- "$_STATS_TMP"
      _json_fail BACKUP_FAILED "写 secret 文件失败: ${_STATS_SECRET_FILE}（拒绝继续写节点 yaml）" "null" 1; return 1
    fi
    secret_created=true
  fi

  # ---- 端口规划: 主节点 19002（契约端口）, 其余 19020 起顺延 ----
  local used="" alloc=""
  for i in "${!_S_PORT[@]}"; do
    [[ -n "${_S_PORT[$i]:-}" ]] && used+="${_S_PORT[$i]},"
  done
  if (( ${#_need[@]} > 0 )); then
    alloc="$(python3 "$_STATS_HELPER" alloc-port "${#_need[@]}" "$used" 2>/dev/null || true)"
    if [[ -z "$alloc" ]]; then
      rm -rf -- "$_STATS_TMP"
      _json_fail CONFLICT "找不到可用回环端口（19002 与 19020-19099 都被占用）: 先释放端口再试" "null" 5; return 5
    fi
    case ",$alloc," in
      *,19002,*) : ;;
      *) _warn+=("契约端口 19002 被别的进程占用, 主节点改用 $alloc（端点见 endpoints[]）") ;;
    esac
  fi

  # ---- 备份（只备份要改的文件）----
  local backdir="/tmp/hy2-stats-bak/$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || date +%s)-enable-$$"
  local changed=0
  local -a _changed_files=()
  if (( ${#_need[@]} > 0 )); then
    mkdir -p -- "$backdir" 2>/dev/null || {
      rm -rf -- "$_STATS_TMP"
      _json_fail BACKUP_FAILED "无法创建备份目录 ${backdir}（拒绝继续写）" "null" 1; return 1
    }
    for i in "${_need[@]}"; do
      if ! cp -p -- "${_S_FILE[$i]}" "$backdir/$(basename -- "${_S_FILE[$i]}")"; then
        rm -rf -- "$_STATS_TMP"
        _json_fail BACKUP_FAILED "备份节点 yaml 失败: ${_S_FILE[$i]}（拒绝继续写, 生产未动）" "null" 1; return 1
      fi
    done
  fi

  # ---- 写 trafficStats（幂等: 已存在的键不动）----
  local out="" rc=0 port="" why=""
  k=0
  for i in "${_need[@]}"; do
    port="$(printf '%s' "$alloc" | cut -d, -f$(( k + 1 )))"
    out="$(printf '%s' "$secret" | python3 "$_STATS_HELPER" add "${_S_FILE[$i]}" "127.0.0.1:${port}" 2>/dev/null)"
    rc=$?
    if (( rc != 0 )) || [[ "$(_kctl_stats_jget "$out" changed)" != "True" ]]; then
      _kctl_stats_restore_files "$backdir" ${_changed_files[@]+"${_changed_files[@]}"} || true
      [[ "$secret_created" == "true" ]] && rm -f -- "$_STATS_SECRET_FILE"
      why="$(_kctl_stats_jget "$out" err)"
      [[ -n "$why" ]] || why="$(_kctl_stats_jget "$out" reason)"
      rm -rf -- "$_STATS_TMP"
      _json_fail APPLY_FAILED "写节点 yaml 失败（已把已写的文件回滚）: ${_S_NAME[$i]}: ${why:-未知原因}" "null" 1
      return 1
    fi
    _changed_files+=("${_S_FILE[$i]}")
    changed=$(( changed + 1 ))
    k=$(( k + 1 ))
  done

  # ---- 内核预检（候选副本, 只换端口; 不通过 → 回滚, 不重启）----
  local -a _PF_NAME=() _PF_STATE=() _PF_DETAIL=() _PF_LOG=()
  local pf_bad=0
  for i in "${!_S_NAME[@]}"; do
    _kctl_stats_preflight "$_STATS_HELPER" "${_S_FILE[$i]}" "$_STATS_TMP" "$i" "${_S_NAME[$i]}"
    _PF_NAME+=("${_S_NAME[$i]}")
    _PF_STATE+=("$_PF_RES_STATE")
    _PF_DETAIL+=("$_PF_RES_DETAIL")
    if [[ "$_PF_RES_STATE" == "failed" ]]; then pf_bad=1; _PF_LOG+=("$_PF_RES_LOG"); else _PF_LOG+=(""); fi
  done

  local buf="$_STATS_BUF" limitation="auth.type=password 时 client id 恒为 user，只有聚合、没有 per-user/per-node 粒度"
  if (( pf_bad )); then
    _kctl_stats_restore_files "$backdir" ${_changed_files[@]+"${_changed_files[@]}"} || true
    [[ "$secret_created" == "true" ]] && rm -f -- "$_STATS_SECRET_FILE"
    local j=0
    for j in "${!_PF_NAME[@]}"; do _kctl_stats_row "$buf" preflight "${_PF_NAME[$j]}" "${_PF_STATE[$j]}" "${_PF_DETAIL[$j]}"; done
    for j in "${!_PF_NAME[@]}"; do
      [[ "${_PF_STATE[$j]}" == "failed" ]] || continue
      _kctl_stats_row "$buf" error "${_PF_NAME[$j]}: 内核拒绝新配置（已回滚, 未重启任何实例）"
      [[ -n "${_PF_LOG[$j]}" ]] && _kctl_stats_row "$buf" error "$(printf '%s' "${_PF_LOG[$j]}" | tail -n 3 | tr '\n' ' ')"
    done
    _kctl_stats_kv "$buf" enabled b false
    _kctl_stats_kv "$buf" endpoint null ""
    _kctl_stats_kv "$buf" granularity s "aggregate"
    _kctl_stats_kv "$buf" format s "hy2-traffic"
    _kctl_stats_kv "$buf" secret_file null ""
    _kctl_stats_kv "$buf" config_ref s "${_S_FILE[0]:-}"
    _kctl_stats_kv "$buf" reason s "内核预检不通过, 已回滚: 生产 yaml 与 enable 前逐字节一致, 实例未被重启"
    _kctl_stats_kv "$buf" action s "enable"
    _kctl_stats_kv "$buf" changed b false
    _kctl_stats_kv "$buf" rolled_back b true
    _kctl_stats_kv "$buf" backup_dir s "$backdir"
    _kctl_stats_kv "$buf" granularity_note s "$limitation"
    local payload; payload="$(_kctl_stats_render "$buf" 2>/dev/null || printf '{}')"
    rm -rf -- "$_STATS_TMP"
    _json_fail PREFLIGHT_FAILED "内核预检失败: 已回滚全部改动, 未重启任何实例（生产 yaml 与 enable 前一致）" "$payload" 5
    return 5
  fi

  # ---- daemon-reload + 重启所有改前 active 的模板实例, 逐个确认 active ----
  local dr="ok"
  timeout 15 systemctl daemon-reload >/dev/null 2>&1 || dr="failed"
  local -a _U_NAME=() _U_UNIT=() _U_STATE_BEFORE=() _U_STATE_AFTER=() _U_RESTARTED=() _U_VERIFIED=()
  _kctl_stats_unit_states_snapshot
  if (( changed > 0 )); then
    _kctl_stats_restart_units
  else
    for i in "${!_U_NAME[@]}"; do
      _U_STATE_AFTER[$i]="${_U_STATE_BEFORE[$i]}"
      _U_RESTARTED[$i]="false"
      _U_VERIFIED[$i]="true"
    done
  fi

  local rolled=false rb_verified=false fail_detail=""
  if ! _kctl_stats_units_all_ok; then
    for i in "${!_U_NAME[@]}"; do
      [[ "${_U_VERIFIED[$i]}" == "true" ]] && continue
      fail_detail+="${_U_UNIT[$i]} 未 active（最后状态: ${_U_STATE_AFTER[$i]:-unknown}）: $(_kctl_stats_unit_log_tail "${_U_UNIT[$i]}" | grep -a 'FATAL\|error\|invalid' | tail -n 2 | tr '\n' ' ')"$'\n'
    done
    _kctl_stats_restore_files "$backdir" ${_changed_files[@]+"${_changed_files[@]}"} || true
    timeout 15 systemctl daemon-reload >/dev/null 2>&1 || true
    _kctl_stats_restart_units
    _kctl_stats_units_all_ok && rb_verified=true
    [[ "$secret_created" == "true" ]] && rm -f -- "$_STATS_SECRET_FILE"
    rolled=true
  fi

  # ---- 回收最终事实（sha / 幂等都要能核对）----
  _S_NAME=(); _S_FILE=(); _S_PRESENT=(); _S_LISTEN=(); _S_LO=(); _S_SECRET=()
  _S_OURS=(); _S_MARKER=(); _S_LEAD=(); _S_SHA=(); _S_FP=(); _S_PORT=()
  _kctl_stats_fill_facts "$_STATS_HELPER" "$_STATS_SECRET_FILE" "${_ORD_FILES[@]}" || true

  # ---- 本机真读一次 /traffic + /online（read-only 证据; 只对在跑的节点）----
  local -a _V_NAME=() _V_URL=() _V_OK=() _V_CODE=() _V_BODY=() _V_ERR=() _V_ONLINE=()
  local probes=0 probe_bad=0 active_with_stats=0 pres=""
  if [[ "$rolled" == "false" && -n "$secret" ]]; then
    for i in "${!_S_NAME[@]}"; do
      [[ "${_S_PRESENT[$i]}" == "1" ]] || continue
      [[ "$(_kctl_stats_unit_state "$(_kctl_stats_unit_of "${_S_NAME[$i]}")")" == "active" ]] || continue
      active_with_stats=$(( active_with_stats + 1 ))
      local vurl="http://${_S_LISTEN[$i]}"
      pres="$(printf '%s' "$secret" | python3 "$_STATS_HELPER" probe "$vurl" 2>/dev/null || true)"
      probes=$(( probes + 1 ))
      local vok vcode vbody verr vonline
      vok="$(_kctl_stats_jget "$pres" ok)"
      vcode="$(_kctl_stats_jget "$pres" http_status)"
      vbody="$(_kctl_stats_jget "$pres" body)"
      verr="$(_kctl_stats_jget "$pres" error)"
      vonline="$(_kctl_stats_jget "$pres" online_body)"
      _V_NAME+=("${_S_NAME[$i]}"); _V_URL+=("$vurl/traffic")
      _V_OK+=("$([[ "$vok" == "True" ]] && printf true || printf false)")
      _V_CODE+=("$vcode"); _V_BODY+=("$vbody"); _V_ERR+=("$verr"); _V_ONLINE+=("$vonline")
      [[ "$vok" == "True" ]] || probe_bad=$(( probe_bad + 1 ))
    done
  fi

  local enabled=false endpoint="" prepared=""
  for i in "${!_S_NAME[@]}"; do
    if [[ "${_S_PRESENT[$i]}" == "1" ]]; then prepared=true; break; fi
  done
  if [[ "$rolled" == "false" && "$prepared" == "true" && ${#_S_NAME[@]} -gt 0 ]]; then enabled=true; fi
  for i in "${!_S_NAME[@]}"; do
    if [[ "${_S_PRESENT[$i]}" == "1" && "${_S_PORT[$i]}" == "19002" ]]; then
      endpoint="http://${_S_LISTEN[$i]}"; break
    fi
  done
  if [[ -z "$endpoint" && "$prepared" == "true" ]]; then
    for i in "${!_S_NAME[@]}"; do
      [[ "${_S_PRESENT[$i]}" == "1" ]] && { endpoint="http://${_S_LISTEN[$i]}"; break; }
    done
  fi

  local ready="null" msg="" code="OK"
  if [[ "$rolled" == "true" ]]; then
    code="ROLLED_BACK"
    if [[ "$rb_verified" == "true" ]]; then
      msg="启用失败: 有实例重启后没进入 active, 已回滚全部改动并复核回到 enable 前状态"
    else
      code="ROLLBACK_FAILED"
      msg="启用失败且回滚后仍有实例不是 active: 需要人工; 备份: ${backdir}"
    fi
  else
    if (( probes > 0 )); then
      if (( probe_bad == 0 )); then ready="true"; else ready="false"; fi
    fi
    if [[ "$changed" == "0" ]]; then
      msg="已是启用状态（幂等 no-op, 未改任何 yaml、未重启实例）; 主端点 ${endpoint:-null}。粒度说明: ${limitation}"
    else
      msg="已启用 trafficStats: 主端点 ${endpoint:-null}（granularity=aggregate, format=hy2-traffic）; 改了 ${changed} 个节点 yaml, 重启 $(printf '%s' "${_U_RESTARTED[*]:-}" | grep -o 'true' | wc -l) 个实例。粒度说明: ${limitation}"
    fi
    if (( active_with_stats == 0 )); then
      msg="$msg 当前没有任何节点在跑: 配置已写, 启动节点后才有 /traffic 监听。"
    elif [[ "$ready" == "false" ]]; then
      msg="$msg ⚠ 配置已生效, 但本机 /traffic 探测没通过（见 verify[]）: 端点可能被别的进程占着, 或 secret 不一致。"
    fi
  fi

  # ---- 组装 ----
  _kctl_stats_kv "$buf" enabled b "$enabled"
  if [[ -n "$endpoint" && "$rolled" == "false" ]]; then _kctl_stats_kv "$buf" endpoint s "$endpoint"
  else _kctl_stats_kv "$buf" endpoint null ""; fi
  _kctl_stats_kv "$buf" granularity s "aggregate"
  _kctl_stats_kv "$buf" format s "hy2-traffic"
  if [[ -f "$_STATS_SECRET_FILE" ]]; then _kctl_stats_kv "$buf" secret_file s "$_STATS_SECRET_FILE"
  else _kctl_stats_kv "$buf" secret_file null ""; fi
  _kctl_stats_kv "$buf" config_ref s "${_S_FILE[0]:-}"
  local reason=""
  [[ "$rolled" == "true" ]] && reason="启用失败已回滚（$code）: 生产 yaml 回到 enable 前逐字节状态"
  _kctl_stats_kv "$buf" reason s "$reason"
  _kctl_stats_kv "$buf" action s "enable"
  _kctl_stats_kv "$buf" changed b "$([[ "$changed" -gt 0 ]] && printf true || printf false)"
  _kctl_stats_kv "$buf" rolled_back b "$rolled"
  _kctl_stats_kv "$buf" rollback_verified b "$rb_verified"
  _kctl_stats_kv "$buf" backup_dir s "$backdir"
  _kctl_stats_kv "$buf" daemon_reload s "$dr"
  _kctl_stats_kv "$buf" ready s "$ready"
  _kctl_stats_kv "$buf" probes n "$probes"
  _kctl_stats_kv "$buf" probes_failed n "$probe_bad"
  _kctl_stats_kv "$buf" active_nodes_with_stats n "$active_with_stats"
  _kctl_stats_kv "$buf" secret_file_created b "$secret_created"
  _kctl_stats_kv "$buf" secret_file_mode s "$(_kctl_stats_file_mode "$_STATS_SECRET_FILE")"
  _kctl_stats_kv "$buf" secret_length n "${#secret}"
  _kctl_stats_kv "$buf" granularity_note s "$limitation"
  _kctl_stats_kv "$buf" endpoint_hint s "GET /traffic 与 /online 都要带 Authorization: <secret_file 内容>"
  _kctl_stats_kv "$buf" elapsed_ms n "$(( (SECONDS - _t0) * 1000 ))"
  local j=0
  for j in "${!_PF_NAME[@]}"; do
    _kctl_stats_row "$buf" preflight "${_PF_NAME[$j]}" "${_PF_STATE[$j]}" "${_PF_DETAIL[$j]}"
  done
  for j in "${!_V_NAME[@]}"; do
    _kctl_stats_row "$buf" verify "${_V_NAME[$j]}" "${_V_URL[$j]}" "${_V_OK[$j]}" \
      "${_V_CODE[$j]}" "${_V_BODY[$j]}" "${_V_ERR[$j]}" "${_V_ONLINE[$j]}"
  done
  local sk2
  if sk2="$(_kctl_stats_read_secret "$_STATS_SECRET_FILE")"; then
    for i in "${!_S_NAME[@]}"; do
      [[ "${_S_PRESENT[$i]}" == "1" ]] || continue
      _kctl_stats_row "$buf" endpoint "${_S_NAME[$i]}" "http://${_S_LISTEN[$i]}" "${_S_PORT[$i]:-}"
    done
  fi
  for i in "${!_S_NAME[@]}"; do
    local act="skipped" sha_after="${_S_SHA[$i]:-}"
    if [[ "${_S_PRESENT[$i]}" == "1" ]]; then
      if [[ "${_S_OURS[$i]}" == "1" ]]; then act="trafficstats_present"; else act="foreign_trafficstats_kept"; fi
    else
      act="not_configured"
    fi
    local sha_before="${_S_SHA[$i]:-}"
    for j in "${!_changed_files[@]}"; do
      if [[ "${_changed_files[$j]}" == "${_S_FILE[$i]}" && -f "$backdir/$(basename -- "${_S_FILE[$i]}")" ]]; then
        sha_before="$(sha256sum "$backdir/$(basename -- "${_S_FILE[$i]}")" 2>/dev/null | awk '{print $1}')"
        [[ "${_S_PRESENT[$i]}" == "1" ]] && act="trafficstats_added"
        break
      fi
    done
    _kctl_stats_row "$buf" change "${_S_NAME[$i]}" "$act" "${_S_FILE[$i]}" "$sha_before" "$sha_after"
  done
  _kctl_stats_emit_units "$buf"
  _kctl_stats_emit_nodes "$buf" "$_STATS_SECRET_FILE"
  for i in "${!_warn[@]}"; do _kctl_stats_row "$buf" warning "${_warn[$i]}"; done
  if (( pf_bad == 0 )); then :; fi
  if [[ -n "$fail_detail" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] && _kctl_stats_row "$buf" error "$line"
    done <<<"$fail_detail"
  fi
  if (( probe_bad > 0 )); then
    _kctl_stats_row "$buf" warning "有 ${probe_bad} 个节点的 /traffic 探测失败: 配置已写, 但读数不通（见 verify[]）"
  fi
  _kctl_stats_row "$buf" note "所有节点各自一个回环监听: 主节点 19002（契约端口）, 其余 19020 起顺延 —— hysteria 每节点一个进程, 端口重复会让后启动的节点 FATAL 退出"

  local payload
  payload="$(_kctl_stats_render "$buf" 2>/dev/null || printf '{}')"
  rm -rf -- "$_STATS_TMP"
  if [[ "$rolled" == "true" ]]; then
    _json_fail "$code" "$msg" "$payload" 1
    return 1
  fi
  _kctl_emit "$payload" "$msg"
  return 0
}

# ---- disable（删掉自己加的那一段）--------------------------------------
_kctl_stats_disable() {
  local _t0=$SECONDS
  local _STATS_TMP=""
  [[ $# -eq 0 ]] || { _json_fail INVALID_ARGUMENT "disable 不接受参数" "null" 2; return 2; }
  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  if ! command -v systemctl >/dev/null 2>&1; then
    _json_fail MISSING_DEPENDENCY "缺 systemctl: 无法 daemon-reload / 重启节点实例" "null" 7; return 7
  fi
  _kctl_stats_prelude
  case $? in
    0) : ;;
    7) _json_fail MISSING_DEPENDENCY "缺少 python3（改节点 yaml 依赖它）" "null" 7; return 7 ;;
    *) _json_fail INTERNAL "无法准备临时工作区" "null" 1; return 1 ;;
  esac
  local -a _ORD_FILES=() _ORD_NAMES=()
  if ! _kctl_stats_order_files; then
    rm -rf -- "$_STATS_TMP"
    _json_fail NOT_FOUND "没有任何服务端节点 yaml（${_STATS_ETC}/*.yaml）" "null" 4; return 4
  fi
  local -a _S_NAME=() _S_FILE=() _S_PRESENT=() _S_LISTEN=() _S_LO=() _S_SECRET=() \
            _S_OURS=() _S_MARKER=() _S_LEAD=() _S_SHA=() _S_FP=() _S_PORT=()
  if ! _kctl_stats_fill_facts "$_STATS_HELPER" "$_STATS_SECRET_FILE" "${_ORD_FILES[@]}"; then
    rm -rf -- "$_STATS_TMP"
    _json_fail INTERNAL "读取节点 yaml 失败" "null" 1; return 1
  fi

  local i j
  local -a _targets=() _warn=()
  for i in "${!_S_NAME[@]}"; do
    if [[ "${_S_PRESENT[$i]}" == "1" && "${_S_OURS[$i]}" == "1" ]]; then
      _targets+=("$i")
    elif [[ "${_S_PRESENT[$i]}" == "1" && "${_S_OURS[$i]}" != "1" ]]; then
      _warn+=("${_S_NAME[$i]} 的 trafficStats 不是 kctl 加的（无标记且 secret 对不上）: 保留不动")
    fi
  done

  local backdir="/tmp/hy2-stats-bak/$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || date +%s)-disable-$$"
  local changed=0
  local -a _changed_files=()
  if (( ${#_targets[@]} > 0 )); then
    mkdir -p -- "$backdir" 2>/dev/null || {
      rm -rf -- "$_STATS_TMP"
      _json_fail BACKUP_FAILED "无法创建备份目录 ${backdir}（拒绝继续写）" "null" 1; return 1
    }
    for i in "${_targets[@]}"; do
      if ! cp -p -- "${_S_FILE[$i]}" "$backdir/$(basename -- "${_S_FILE[$i]}")"; then
        rm -rf -- "$_STATS_TMP"
        _json_fail BACKUP_FAILED "备份节点 yaml 失败: ${_S_FILE[$i]}（拒绝继续写）" "null" 1; return 1
      fi
    done
  fi

  local out="" rc=0 why=""
  for i in "${_targets[@]}"; do
    out="$(python3 "$_STATS_HELPER" remove "${_S_FILE[$i]}" "$_STATS_SECRET_FILE" 2>/dev/null)"
    rc=$?
    if (( rc != 0 )) || [[ "$(_kctl_stats_jget "$out" changed)" != "True" && "$(_kctl_stats_jget "$out" reason)" != "absent" ]]; then
      _kctl_stats_restore_files "$backdir" ${_changed_files[@]+"${_changed_files[@]}"} || true
      why="$(_kctl_stats_jget "$out" err)"
      [[ -n "$why" ]] || why="$(_kctl_stats_jget "$out" reason)"
      rm -rf -- "$_STATS_TMP"
      _json_fail APPLY_FAILED "删 trafficStats 失败（已回滚已删的文件）: ${_S_NAME[$i]}: ${why:-未知原因}" "null" 1
      return 1
    fi
    [[ "$(_kctl_stats_jget "$out" changed)" == "True" ]] || continue
    _changed_files+=("${_S_FILE[$i]}")
    changed=$(( changed + 1 ))
  done

  local dr="ok"
  timeout 15 systemctl daemon-reload >/dev/null 2>&1 || dr="failed"
  local -a _U_NAME=() _U_UNIT=() _U_STATE_BEFORE=() _U_STATE_AFTER=() _U_RESTARTED=() _U_VERIFIED=()
  _kctl_stats_unit_states_snapshot
  if (( changed > 0 )); then
    _kctl_stats_restart_units
  else
    for i in "${!_U_NAME[@]}"; do
      _U_STATE_AFTER[$i]="${_U_STATE_BEFORE[$i]}"
      _U_RESTARTED[$i]="false"
      _U_VERIFIED[$i]="true"
    done
  fi

  local rolled=false rb_verified=false fail_detail=""
  if ! _kctl_stats_units_all_ok; then
    for i in "${!_U_NAME[@]}"; do
      [[ "${_U_VERIFIED[$i]}" == "true" ]] && continue
      fail_detail+="${_U_UNIT[$i]} 未 active（最后状态: ${_U_STATE_AFTER[$i]:-unknown}）: $(_kctl_stats_unit_log_tail "${_U_UNIT[$i]}" | grep -a 'FATAL\|error\|invalid' | tail -n 2 | tr '\n' ' ')"$'\n'
    done
    _kctl_stats_restore_files "$backdir" ${_changed_files[@]+"${_changed_files[@]}"} || true
    timeout 15 systemctl daemon-reload >/dev/null 2>&1 || true
    _kctl_stats_restart_units
    _kctl_stats_units_all_ok && rb_verified=true
    rolled=true
  fi

  # 全部删干净才回收 secret / 备份里的标记文件
  local still=0
  _S_NAME=(); _S_FILE=(); _S_PRESENT=(); _S_LISTEN=(); _S_LO=(); _S_SECRET=()
  _S_OURS=(); _S_MARKER=(); _S_LEAD=(); _S_SHA=(); _S_FP=(); _S_PORT=()
  _kctl_stats_fill_facts "$_STATS_HELPER" "$_STATS_SECRET_FILE" "${_ORD_FILES[@]}" || true
  for i in "${!_S_NAME[@]}"; do [[ "${_S_PRESENT[$i]}" == "1" ]] && still=$(( still + 1 )); done
  local secret_removed=false
  if [[ "$rolled" == "false" && "$still" == "0" && -f "$_STATS_SECRET_FILE" ]]; then
    rm -f -- "$_STATS_SECRET_FILE" && secret_removed=true
  fi

  local limitation="auth.type=password 时 client id 恒为 user，只有聚合、没有 per-user/per-node 粒度"
  local code="OK" msg="" enabled=false
  [[ "$still" -gt 0 ]] && enabled=true
  if [[ "$rolled" == "true" ]]; then
    code="ROLLED_BACK"
    [[ "$rb_verified" == "true" ]] || code="ROLLBACK_FAILED"
    msg="关闭失败: 有实例重启后没进入 active, 已回滚（$code）"
  elif (( changed == 0 )); then
    msg="本来就是关闭状态（幂等 no-op, 未改任何 yaml、未重启实例）; secret_file $([[ "$secret_removed" == "true" ]] && printf '已清理' || printf '不存在')。粒度说明: ${limitation}"
  else
    msg="已关闭 trafficStats: 删了 ${changed} 个节点里的 trafficStats 段（只删这个键, 其它字段未动）, 重启 $(printf '%s' "${_U_RESTARTED[*]:-}" | grep -o 'true' | wc -l) 个实例; secret_file $([[ "$secret_removed" == "true" ]] && printf '已删除' || printf '保留（仍有不是 kctl 加的同名块）')。粒度说明: ${limitation}"
  fi

  local buf="$_STATS_BUF"
  _kctl_stats_kv "$buf" enabled b "$enabled"
  _kctl_stats_kv "$buf" endpoint null ""
  _kctl_stats_kv "$buf" granularity s "aggregate"
  _kctl_stats_kv "$buf" format s "hy2-traffic"
  if [[ -f "$_STATS_SECRET_FILE" ]]; then _kctl_stats_kv "$buf" secret_file s "$_STATS_SECRET_FILE"
  else _kctl_stats_kv "$buf" secret_file null ""; fi
  _kctl_stats_kv "$buf" config_ref s "${_S_FILE[0]:-}"
  _kctl_stats_kv "$buf" reason s "$([[ "$enabled" == "true" ]] && printf '仍有节点带 trafficStats（不是 kctl 加的）' || printf '')"
  _kctl_stats_kv "$buf" action s "disable"
  _kctl_stats_kv "$buf" changed b "$([[ "$changed" -gt 0 ]] && printf true || printf false)"
  _kctl_stats_kv "$buf" rolled_back b "$rolled"
  _kctl_stats_kv "$buf" rollback_verified b "$rb_verified"
  _kctl_stats_kv "$buf" backup_dir s "$backdir"
  _kctl_stats_kv "$buf" daemon_reload s "$dr"
  _kctl_stats_kv "$buf" secret_file_removed b "$secret_removed"
  _kctl_stats_kv "$buf" nodes_with_traffic_stats n "$still"
  _kctl_stats_kv "$buf" granularity_note s "$limitation"
  _kctl_stats_kv "$buf" elapsed_ms n "$(( (SECONDS - _t0) * 1000 ))"
  for i in "${!_S_NAME[@]}"; do
    local act="absent" sha_before="${_S_SHA[$i]:-}" f="${_S_FILE[$i]}" t=0
    for j in "${!_changed_files[@]}"; do [[ "${_changed_files[$j]}" == "$f" ]] && t=1; done
    if (( t )); then
      act="trafficstats_removed"
      [[ -f "$backdir/$(basename -- "$f")" ]] && sha_before="$(sha256sum "$backdir/$(basename -- "$f")" 2>/dev/null | awk '{print $1}')"
    elif [[ "${_S_PRESENT[$i]}" == "1" ]]; then
      act="foreign_trafficstats_kept"
    fi
    _kctl_stats_row "$buf" change "${_S_NAME[$i]}" "$act" "$f" "$sha_before" "${_S_SHA[$i]:-}"
  done
  _kctl_stats_emit_units "$buf"
  _kctl_stats_emit_nodes "$buf" "$_STATS_SECRET_FILE"
  for i in "${!_warn[@]}"; do _kctl_stats_row "$buf" warning "${_warn[$i]}"; done
  if [[ -n "$fail_detail" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] && _kctl_stats_row "$buf" error "$line"
    done <<<"$fail_detail"
  fi

  local payload
  payload="$(_kctl_stats_render "$buf" 2>/dev/null || printf '{}')"
  rm -rf -- "$_STATS_TMP"
  if [[ "$rolled" == "true" ]]; then
    _json_fail "$code" "$msg" "$payload" 1
    return 1
  fi
  _kctl_emit "$payload" "$msg"
  return 0
}

# ---- 分发（_kctl_server 的 stats 分支指向这里）--------------------------
_kctl_cmd_server_stats() {
  local op="${1:-status}"
  [[ $# -gt 0 ]] && shift || true
  case "$op" in
    status)  _kctl_cmd_server_stats_status "$@" ;;
    enable)  _kctl_stats_enable "$@" ;;
    disable) _kctl_stats_disable "$@" ;;
    "") _json_fail INVALID_ARGUMENT "缺少操作: server stats {status|enable|disable}" "null" 2 ;;
    *) _json_fail INVALID_ARGUMENT "未知操作: server stats $op（status 只读 / enable / disable）" "null" 2 ;;
  esac
}

# ---- capabilities 门控（按真实依赖: 二进制 / 节点 yaml / python3 / systemctl）----
_kctl_stats_support() {  # 设置 _STATS_SUPPORTED(true|false) _STATS_SUPPORT_REASON
  local -a miss=()
  [[ -n "$(_kctl_bin_path)" ]] || miss+=("hysteria 二进制")
  local etc; etc="$(_kctl_etc_dir)"
  local have=0 f
  for f in "$etc"/*.yaml; do [[ -f "$f" ]] && have=1; done
  (( have )) || miss+=("节点 yaml")
  command -v python3 >/dev/null 2>&1 || miss+=("python3")
  command -v systemctl >/dev/null 2>&1 || miss+=("systemctl")
  if (( ${#miss[@]} == 0 )); then
    _STATS_SUPPORTED="true"; _STATS_SUPPORT_REASON=""
  else
    _STATS_SUPPORTED="false"
    _STATS_SUPPORT_REASON="缺少依赖: $(printf '%s、' "${miss[@]}")（trafficStats 开关要写节点 yaml 并重启实例）"
  fi
}

# ------------------------------------------------------------------ 参数入口
_kctl_cmd_server_upgrade() {
  local to="" allow_dg=0 dry=0 reinstall=0 from_file="" sha_arg="" progress=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --to) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--to 缺少取值（latest 或 2.14.0）" "null" 2; return 2; }
            to="$2"; shift 2 ;;
      --allow-downgrade) allow_dg=1; shift ;;
      --dry-run)    dry=1; shift ;;
      --reinstall)  reinstall=1; shift ;;
      --from-file) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--from-file 缺少取值" "null" 2; return 2; }
            from_file="$2"; shift 2 ;;
      --sha256) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--sha256 缺少取值" "null" 2; return 2; }
            sha_arg="$2"; shift 2 ;;
      --progress-file) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--progress-file 缺少取值" "null" 2; return 2; }
            progress="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（支持 --to <latest|版本> [--allow-downgrade] [--dry-run] [--reinstall] [--from-file F [--sha256 HEX]] [--progress-file F]）" "null" 2; return 2 ;;
    esac
  done
  if [[ -n "$from_file" && -n "$to" ]]; then
    _json_fail INVALID_ARGUMENT "--to 与 --from-file 互斥（本地产物自带版本号）" "null" 2; return 2
  fi
  if [[ -n "$from_file" ]]; then
    [[ -f "$from_file" ]] || { _json_fail NOT_FOUND "指定的本地产物不存在: $from_file" "null" 4; return 4; }
    [[ -s "$from_file" ]] || { _json_fail INVALID_ARGUMENT "本地产物是空文件: $from_file" "null" 2; return 2; }
    from_file="$(cd -- "$(dirname -- "$from_file")" 2>/dev/null && pwd)/$(basename -- "$from_file")"
  fi
  if [[ -n "$sha_arg" && ! "$sha_arg" =~ ^[0-9a-fA-F]{64}$ ]]; then
    _json_fail INVALID_ARGUMENT "--sha256 必须是 64 位十六进制" "null" 2; return 2
  fi
  if [[ -z "$to" && -z "$from_file" ]]; then to="latest"; fi
  if [[ -n "$to" && "$to" != "latest" ]]; then
    to="${to#v}"; to="${to#V}"
    [[ "$to" =~ ^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z.]+)?$ ]] || {
      _json_fail INVALID_ARGUMENT "版本号形态非法: $to（示例: 2.14.0 / latest）" "null" 2; return 2; }
  fi

  _UP_T0="$(_kctl_upgrade_now_ms)"
  _UP_TO="$to"
  _UP_DRY="$dry"
  _UP_REINSTALL="$reinstall"
  _UP_ALLOW_DOWNGRADE="$allow_dg"
  _UP_FROM_FILE="$from_file"
  _UP_SHA_ARG="$sha_arg"
  _UP_PROGRESS="${progress:-${HY2_UPGRADE_PROGRESS:-}}"
  if [[ -n "$_UP_PROGRESS" ]]; then : >"$_UP_PROGRESS" 2>/dev/null || true; fi

  _kctl_upgrade_run
  return $?
}

# ------------------------------------------------------------------ 分发
main() {
  # ---- 保存调用方 shell 选项：source 后调用 main 不得污染调用方 ----
  local _saved_opts="$-" _saved_pipefail="off"
  [[ -o pipefail ]] && _saved_pipefail="on"

  # ---- 全部状态收敛为本函数的 local（bash 动态作用域，子函数可见）----
  #   这样顶层只有函数定义，source 两次幂等、不改变调用方环境。
  local _KCTL_SCHEMA=1
  # 能力修订号（capabilities 里最大的 since）：server upgrade(内核升级状态机) = 13；12 = node export --user。
  # 15 = server.stats（trafficStats 开关, R3-B2）; 14 = client.lan（此前漏改此常量, 一并校正）
  local _KCTL_REV=15
  local _KCTL_PROJECT="hysteria2"
  local JSON=0
  local _KCTL_SCRIPT_DIR
  _KCTL_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" \
    || _KCTL_SCRIPT_DIR="$PWD"

  # ---- 伪根/测试挂钩（HY2_ROOT）：同时映射节点目录与产物目录，交给面板机器入口 ----
  #   生产不设置 HY2_ROOT 时三者均为空 → 面板用 /etc/hysteria、/root/catmi/hy2 默认值。
  local _HY2_ETC="" _HY2_INSTALL_DIR="" _HY2_PANEL_LOCK=""
  if [[ -n "${HY2_ROOT:-}" ]]; then
    _HY2_ETC="$HY2_ROOT/etc/hysteria"
    _HY2_INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"
    _HY2_PANEL_LOCK="$HY2_ROOT/tmp/hy2-panel-machine.lock"
    mkdir -p "$HY2_ROOT/tmp" 2>/dev/null || true
  elif [[ -n "${HY2_ETC:-}" ]]; then
    # 与面板一致: HY2_ETC 本身也是可测试性挂钩 (伪根验证直接指到目录)
    _HY2_ETC="$HY2_ETC"
    _HY2_INSTALL_DIR="${INSTALL_DIR:-}"
    _HY2_PANEL_LOCK="${HY2_PANEL_LOCK:-/tmp/hy2-panel-machine.lock}"
  elif [[ -n "${INSTALL_DIR:-}" ]]; then
    # 只给 INSTALL_DIR (真机验证: 产物写临时目录, 节点配置仍读 /etc/hysteria):
    # 必须把它透给面板, 否则 kctl 读的是临时目录、面板写的却是生产目录 —— 两份真相。
    _HY2_INSTALL_DIR="$INSTALL_DIR"
    _HY2_ETC=""
    _HY2_PANEL_LOCK="${HY2_PANEL_LOCK:-/tmp/hy2-panel-machine.lock}"
  fi

  set -u
  set -o pipefail

  # ★ --json 必须在任何可能失败的逻辑**之前**解析
  local _a
  local -a _rest=()
  for _a in "$@"; do
    if [[ "$_a" == "--json" ]]; then JSON=1; else _rest+=("$_a"); fi
  done
  set -- ${_rest[@]+"${_rest[@]}"}

  local CMD="${1:-}"
  shift || true

  local _rc=0
  case "$CMD" in
    version)      _kctl_cmd_version;      _rc=$? ;;
    capabilities) _kctl_cmd_capabilities; _rc=$? ;;
    status)       _kctl_cmd_status;       _rc=$? ;;
    client)
      _kctl_client "$@"; _rc=$? ;;
    server)
      _kctl_server "$@"; _rc=$? ;;
    share)
      if [[ "$JSON" == "1" ]]; then
        python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/src/share_client.py" "$@" --json; _rc=$?
      else
        python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/src/share_client.py" "$@"; _rc=$?
      fi ;;
    warp)
      if [[ "$JSON" == "1" ]]; then
        python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/src/warp.py" "$@" --json; _rc=$?
      else
        python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/src/warp.py" "$@"; _rc=$?
      fi ;;
    service)
      local op="${1:-status}"; [[ $# -gt 0 ]] && shift || true
      _kctl_cmd_service "$op"; _rc=$? ;;
    ""|-h|--help)
      echo "用法: kctl.sh {version|capabilities|status|client|server|service|share|warp} [--json]" >&2
      echo "      kctl.sh client lan show [--json]        # 只读: 客户端 socks5/http 监听/范围/lan_urls/warning" >&2
      echo "      kctl.sh client lan --listen <addr:port> [--proto socks5|http|both] [--allow-lan]   # 改监听(备份→写→校验→重启→ss复核→失败回滚)" >&2
      echo "      kctl.sh server doctor [--name N] [--json]   # 一键体检: 一次读全 14 项 (只读, 不修)" >&2
      echo "      kctl.sh server install [--source-dir DIR] [--skip-kernel] [--kernel-installer FILE|URL] [--dry-run] [--json]" >&2
      echo "      kctl.sh server uninstall --yes-i-mean-it [--backup-dir DIR] [--dry-run] [--json]   # 先备份再删 HY2 自己的文件" >&2
      echo "      kctl.sh server {nodes|certs|firewall|ports free|node create|node delete|node start|node stop|node restart|config validate|relay list|relay mapping|relay apply|relay probe|shunt ...} ..." >&2
      echo "      kctl.sh server firewall status [--name N] [--json]   # 防火墙治理状态(只读: catSafety/ufw/nft/iptables/firewalld)" >&2
      echo "      kctl.sh server firewall plan --op allow|deny --port P [--proto udp|tcp|both] [--name N] [--json]   # 只读预览: 计算动作/风险, 不改规则" >&2
      echo "      kctl.sh server firewall allow|deny --port P [--proto udp|tcp|both] [--comment X]   # 放行/撤销单个端口" >&2
      echo "      kctl.sh server node start|stop|restart --name N   # 启停节点 (轮询 is-active 确认; stop 幂等)" >&2
      echo "      kctl.sh server relay probe --host H --port P [--proto tcp|udp]   # 本机测目标可达性" >&2
      echo "      kctl.sh server relay mapping add --local P --remote H:P [--proto tcp|udp]  # 加一条映射(写 relay.conf)" >&2
      echo "      kctl.sh server relay mapping remove (--index N | --local P)      # 删一条映射" >&2
      echo "      kctl.sh server relay apply                                      # 重新生成配置+重启+确认 active(失败回滚)" >&2
      echo "      kctl.sh server relay server show|set --addr H:P [--auth P] [--sni S] [--from-node N]   # 中继服务端(写 relay-server.conf)" >&2
      echo "      kctl.sh server node export --name N --format hysteria|mihomo|sing-box|xray|share-url|all [--host H] [--reveal]   # 单节点导出" >&2
      echo "      kctl.sh server ports free --count N [--min 10000] [--max 65000] [--proto both]   # 只读探测连续空闲端口" >&2
      echo "      kctl.sh server node create --hop-count N   # 只填个数, 自动找连续 N 个空闲端口" >&2
      echo "      kctl.sh server node create --ech-mode own|public --ech-domain D   # ECH 三种模式" >&2
      echo "      kctl.sh server shunt {show|outbound add|rule add|rule delete|apply|clear} --name N ..." >&2
      echo "      kctl.sh share {ensure|create|list|revoke} [--all|--name N|--content-file F] [--format uri|mihomo|sing-box|hysteria] [--ttl 秒] [--max-uses N] [--token T] [--json]" >&2
      echo "      kctl.sh warp {status|ensure|mark <node> on/off|landing <node> <host:port>|off|domain add/remove/list|fail-open on/off|landing-failover on/off|auto-install on/off|cleanup|uninstall-check|watchdog|menu} [--json]" >&2
      echo "      kctl.sh server upgrade [--to latest|版本] [--allow-downgrade] [--reinstall] [--dry-run] [--from-file F]   # 内核升级: 备份→校验→预检→替换→重启→验证→失败自动回退" >&2
      if [[ "$CMD" == "-h" || "$CMD" == "--help" ]]; then
        if [[ "$JSON" == "1" ]]; then
          _kctl_emit '{"usage":"kctl.sh {version|capabilities|status|client|server|service|share|warp} [--json]"}' "ok"; _rc=0
        else
          _rc=0
        fi
      elif [[ "$JSON" == "1" ]]; then
        _json_fail INVALID_ARGUMENT "缺少命令" "null" 2; _rc=$?
      else
        _rc=2
      fi ;;
    *)
      _json_fail INVALID_ARGUMENT "未知命令: $CMD" "null" 2; _rc=$? ;;
  esac

  # ---- 恢复调用方 shell 选项（sourced 场景 main 结束后不得残留 -u / pipefail）----
  case "$_saved_opts" in
    *u*) set -u ;;
    *)   set +u ;;
  esac
  if [[ "$_saved_pipefail" == "on" ]]; then set -o pipefail; else set +o pipefail; fi

  # 直接执行时脚本退出码 = 本返回值；sourced 时返回给调用方而不是 exit。
  return "$_rc"
}

# 只有被直接执行时才进入 dispatch；被 source 时仅定义函数，不改变调用方状态。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

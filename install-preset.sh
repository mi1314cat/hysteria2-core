#!/usr/bin/env bash
# ============================================================================
# install-preset.sh — hysteria2 内核「无交互预设安装」
#
#   契约: handoff/_tasks/20261214-pcc-presets/output/CONTRACT-install-preset.md
#   唯一配置真源: hy2-panel-b.sh server node create（本脚本**不拼 yaml、不写 yaml**）
#
# ★★ 本内核没有字段表 ★★
#   hysteria2 是**单协议内核**（只有 hysteria2 一种协议）：
#     * `server node schema` / 协议矩阵在本内核**不存在**，PCC 侧只能走自绘表单；
#     * 所以这里的「预设」= **几套推荐的参数组合**（端口/上下行带宽/拥塞控制/obfs 混淆/
#       证书模式/masquerade 来源），不是多协议矩阵；data.nodes[].proto 恒为 "hysteria2"，
#       预设名放在 data.preset / data.profile。
#     * 预设清单与取值**由本脚本 + presets/defaults.conf 维护**（不是从内核字段表生成）。
#   建节点仍靠 hy2-panel-b.sh server node create 的 18 个 flag：
#     --name --domain --cert --key --port --obfs --bandwidth --hop --hop-count --hop-base
#     --ech-mode --ech-public-name --listen-host --ech --ech-domain --congestion
#     --bbr-profile --cert-mode
#
# 退出码（契约 §5；hy2-cli 原生码 → 契约码的翻译在 _cli_rc_to_ours）：
#   0 成功 ｜ 2 参数错误 ｜ 3 不支持/缺依赖/非 root ｜ 4 冲突(端口/重名)
#   6 需要人工介入(证书/域名缺失、备份失败) ｜ 1 内部错误/超时
#   hy2-cli 原生: 2→2 ｜ 5(冲突)→4 ｜ 6(权限)/7(缺依赖)/3(不支持)→3 ｜ 8(超时)/1→1
#
# 契约 §10「一整套」模式（hy2 只有 4 套预设，档位最简单）：
#   --profile minimal      = default
#   --profile recommended  = default,obfs              （默认档：直连 + 公网抗探测）
#   --profile loopback     = cdn-friendly              （回源档：只听 127.0.0.1）
#   --profile full         = default,obfs,cdn-friendly,high-bandwidth（全量 4 套）
#   组合表在 presets/profiles.conf（PCC 只读；--list-profiles 输出同一份）；
#   --profile 与 --preset 互斥（同时给退 2）；逐档串行、逐节点 ok/err、失败进 skipped/err。
#   本内核没有"内部用途档"（INTERNAL=""），--include-internal 是空操作。
#
# 不接管系统（契约 §6.3）：不装 nginx、不改主机防火墙规则、不写 shell 启动脚本、不起隧道。
# ============================================================================
set -uo pipefail

SCHEMA=1
PROJECT="hysteria2"
PROTOCOL="hysteria2"          # 单协议内核：恒为此值
JSON=0
DRY_RUN=0

# ---------------------------------------------------------------- 路径发现
_self="${BASH_SOURCE[0]:-$0}"
if [[ -L "$_self" ]]; then
  _d="$(cd -P "$(dirname "$_self")" && pwd)"
  _r="$(readlink "$_self")"
  [[ "$_r" == /* ]] && _self="$_r" || _self="$_d/$_r"
fi
SELF_DIR="$(cd -P "$(dirname "$_self")" && pwd)"
HY2_PANEL="${HY2_PANEL:-$SELF_DIR/hy2-panel-b.sh}"
DEF_CONF="$SELF_DIR/presets/defaults.conf"
PROFILE_FILE="$SELF_DIR/presets/profiles.conf"
HY2_ROOT="${HY2_ROOT:-}"
if [[ -z "$HY2_ROOT" ]]; then
  if [[ -d /root/catmi/hy2 ]]; then HY2_ROOT=/root/catmi/hy2; else HY2_ROOT="$SELF_DIR"; fi
fi
HY2_ETC="${HY2_ETC:-/etc/hysteria}"
BACKUP_BASE="${PRESET_BACKUP_DIR:-$HY2_ROOT/out/preset-backup}"

# ---------------------------------------------------------------- 预设定义
PRESETS="default cdn-friendly high-bandwidth obfs"

_preset_params() {  # $1=name → 打印该预设改动的 KEY=VALUE 行
  case "${1:-}" in
    default)
      # 端口自动 + 自签(--domain)或复用证书；不锁带宽 → 内核默认 BBR
      printf '%s\n' "TIER=loopback" "CERT_MODE=auto" "OBFS=" "BANDWIDTH=" \
                    "CONGESTION=" "BBR_PROFILE="
      ;;
    cdn-friendly)
      # 回源友好：只听 127.0.0.1（同机入口回源）+ 不混淆 + BBR 稳妥档
      # 不写 bandwidth: 回源带宽未知，写死会锁死速率（Brutal）
      printf '%s\n' "TIER=loopback" "CERT_MODE=link" "OBFS=" "BANDWIDTH=" \
                    "CONGESTION=bbr" "BBR_PROFILE=conservative"
      ;;
    high-bandwidth)
      # 带宽写死 → hy2 语义：有 bandwidth 即走 Brutal
      # 因此**不写 congestion.type**（写了会把 Brutal 覆盖成 bbr/bbrProfile）
      printf '%s\n' "TIER=public" "CERT_MODE=auto" "OBFS=" "BANDWIDTH=1000:1000" \
                    "CONGESTION=" "BBR_PROFILE="
      ;;
    obfs)
      # 公网直连首选：salamander 混淆（抗主动探测）+ BBR 标准档
      printf '%s\n' "TIER=public" "CERT_MODE=auto" "OBFS=auto" "BANDWIDTH=" \
                    "CONGESTION=bbr" "BBR_PROFILE=standard"
      ;;
    *) return 1 ;;
  esac
}

_preset_desc() {
  case "${1:-}" in
    default)        printf '端口自动 + 自签/复用证书 + 不锁带宽（内核默认 BBR）' ;;
    cdn-friendly)   printf '回源档：只听 127.0.0.1、不混淆、BBR 稳妥档、证书直引续期目录（hy2 过不了 CDN）' ;;
    high-bandwidth) printf '锁带宽 1000:1000 Mbps（内核走 Brutal），适合高带宽直连' ;;
    obfs)           printf 'salamander 混淆 + BBR 标准档，适合公网直连抗探测' ;;
    *) printf '' ;;
  esac
}

_profile_desc() {
  case "${1:-}" in
    minimal)     printf '最少能用：一套直连默认（default）' ;;
    recommended) printf '默认档：直连默认 + 公网抗探测混淆（default,obfs）' ;;
    loopback)    printf '回源档：只听 127.0.0.1，给本机 nginx/隧道回源（cdn-friendly）' ;;
    full)        printf '全量：直连/抗探测/回源/高带宽 4 套全装' ;;
    *)           printf '自定义档（来自 -f 或 presets/profiles.conf）' ;;
  esac
}

_preset_wants_tier() {
  case "${1:-}" in
    default|cdn-friendly) printf 'loopback' ;;
    high-bandwidth|obfs)  printf 'public' ;;
    *) printf '' ;;
  esac
}

# ---------------------------------------------------------------- 输出
log()  { if [[ "$JSON" == "1" ]]; then printf '%s\n' "$*" >&2; else printf '%s\n' "$*"; fi; }
err()  { printf '%s\n' "$*" >&2; }   # 错误一律 stderr（契约 §3：未知参数必须是 stderr 一行）
warn() { printf '警告: %s\n' "$*" >&2; }

usage() {
  cat <<'EOF'
install-preset.sh — hysteria2 内核无交互预设安装（PCC / 终端 / CI 用这一条命令）

★★ 本内核没有字段表 ★★
  hysteria2 是单协议内核：`server node schema`、协议矩阵在本内核**不存在**，
  PCC 侧只能走自绘表单。因此这里的「预设」= **几套推荐的参数组合**（端口/上下行带宽/
  拥塞控制/obfs 混淆/证书模式/masquerade 来源），不是多协议矩阵。
  data.nodes[].proto 恒为 "hysteria2"，预设名放在 data.preset / data.profile。
  预设清单与取值由**本脚本 + presets/defaults.conf** 维护；档位(profile)组合表在
  **presets/profiles.conf**；都不从内核字段表生成。

用法:
  # 单档
  install-preset.sh [-f FILE] [--preset NAME] [--proto P] [--port N] [--domain D]
                    [--tag-prefix S] [--tier loopback|public] [--count N]
                    [--cdn off|nginx|argo] [--on-exist reuse|recreate]
                    [--dry-run] [--json] [--force] [-h|--help]
  # 一整套（与 --preset 互斥）
  install-preset.sh --profile minimal|recommended|loopback|full [--dry-run] [--json] [-f FILE]
                    [--count N] [--tier loopback|public] [--domain D]
                    [--on-exist reuse|recreate] [--include-internal]

契约参数:
  -f FILE            额外的默认值文件（优先级高于 presets/defaults.conf）
  --preset NAME      单档预设名，见 --list-presets（留空 = default；cdn-friendly 是回源档）
  --profile NAME     一整套组合，见 --list-profiles（minimal|recommended|loopback|full，或用 -f 自定义）
                     **与 --preset 互斥**：同时给 → 退 2。组合表在 presets/profiles.conf。
                     hy2 是单协议内核，档位就是 4 套预设的不同子集：
                       minimal     = default
                       recommended = default,obfs     （默认档：直连 + 公网抗探测）
                       loopback    = cdn-friendly     （回源档：只听 127.0.0.1）
                       full        = default,obfs,cdn-friendly,high-bandwidth（全量 4 套）
                     注意 cdn-friendly 名字里的 CDN 是历史叫法：hy2 走 UDP/QUIC，
                     过不了 nginx 也过不了 Cloudflare/Argo，这一档只是 loopback 回源。
  --list-profiles    列出内置档位及每档组合（退出码 0；PCC 只读这份，不另维护组合表）
  --include-internal 内部用途档开关；本内核没有内部档（INTERNAL 为空）→ 空操作
  --proto P          本内核只有 hysteria2 一种协议；只接受空/hysteria2/hy2，其它退 2
  --port N           监听端口；留空 = 自动挑空闲端口（hy2-cli server ports free，只读探测）
  --domain D         自签证书用的域名（hy2-cli --domain）；与 --cert/--key 二选一
  --tag-prefix S     节点名前缀，默认 pcc；最终 tag = <前缀>-<预设>-<序号>（≤24 字符）
  --tier loopback|public
                     loopback = 只听 127.0.0.1；public = 双栈 wildcard（:端口）
  --count N          一次建 N 个（1-10），tag 序号 1..N
  --cdn off|nginx|argo
                     入口意图。**hysteria2 走 UDP/QUIC，nginx 与 Cloudflare(Argo)
                     只能反代 HTTP(S)，物理上无法中转 hy2** → nginx/argo 在本内核
                     **明确拒绝并退 3**，stderr 会写清原因（不是「没配好」）；
                     off（默认）正常建节点。
  --on-exist reuse|recreate
                     同 tag 已存在：reuse = 复用（**不重新生成凭据**，客户端不失效，默认）；
                     recreate = 先备份再删了重建
  --dry-run          只打印「会做什么 + 最终传给 hy2-cli 的逐参数列表」，不建/不改/不重启
  --json             stdout 只有一个 JSON 对象（信封见契约 §4），人类日志全走 stderr
  --force            与 --on-exist recreate 同义
  -h, --help         本帮助（退出码 0）

本内核扩展参数（非契约，按需覆盖预设）:
  --obfs PW          salamander 混淆密码（'auto' = 随机生成，不回显）
  --bandwidth U:D    服务端带宽，如 100:200 或 100mbps:200mbps（写了它内核走 Brutal）
  --congestion bbr|reno         拥塞控制（显式写会覆盖 Brutal）
  --bbr-profile standard|aggressive|conservative   （仅 --congestion bbr）
  --cert FILE --key FILE        复用已有证书（与 --domain 二选一）
  --cert-mode copy|link|auto    仅配合 --cert/--key（自签模式不接受该参数）
  --listen-host IP              覆盖 --tier 推出的监听地址
  --hop A-B          端口跳跃区间（起点即主端口，给了它就忽略 --port）
  --port-min N --port-max N     自动挑端口的区间，默认 10000-65000
  --cdn-remove SLUG  本内核从不落地 nginx 片段 → 明确退 3（没有可移除的 pcc-managed 片段）

默认值文件（presets/defaults.conf，可被 -f 覆盖）只允许大写 KEY=VALUE 与注释：
  PRESET= PROTO= TIER= PORT= DOMAIN= TAG_PREFIX= COUNT= CDN_MODE= ON_EXIST=
  以及本内核扩展项 CERT= KEY= CERT_MODE= OBFS= BANDWIDTH= CONGESTION= BBR_PROFILE=
       HOP= ECH_MODE= ECH_DOMAIN= LISTEN_HOST= PORT_MIN= PORT_MAX=
优先级: 命令行参数 > -f FILE > presets/defaults.conf > 内置预设 > 脚本内建默认
        （--dry-run / data.params 会逐项标出来源，可直接核对）

退出码: 0 成功 | 2 参数错误 | 3 不支持/缺依赖/非 root | 4 冲突(端口/重名)
        6 需要人工介入(证书/域名缺失、备份失败) | 1 内部错误/超时

--profile 的跳过语义（契约 §10.1）：某一档缺条件时只跳过那一档并记进 data.skipped[]，
不整单失败。但本内核是 TLS-only 单协议，**证书是整单前置**：一档证书都没有时按
NEED_MANUAL/退 6 报（逐档写进 skipped），绝不"什么都没装却退 0"。

示例:
  # 只看看会干什么（不落任何文件）
  ./install-preset.sh --preset default --domain example.com --dry-run
  # 真装一套 obfs 预设（端口自动、公网）
  ./install-preset.sh --preset obfs --tier public --domain example.com --json
  # CI 用：-f 喂一整套值
  ./install-preset.sh -f /path/to/my.conf --json
EOF
}

list_presets() {
  local p kv t c o b g
  printf 'hysteria2 单协议内核：预设 = 推荐的参数组合（本脚本维护，非内核字段表）\n\n'
  printf '%-16s %-10s %-9s %-12s %-11s %-13s %s\n' \
         PRESET 建议tier 证书模式 obfs 带宽 拥塞 说明
  for p in $PRESETS; do
    kv="$(_preset_params "$p")"
    t="$(_preset_wants_tier "$p")"
    c="$(printf '%s\n' "$kv" | sed -n 's/^CERT_MODE=//p')"
    o="$(printf '%s\n' "$kv" | sed -n 's/^OBFS=//p')"
    b="$(printf '%s\n' "$kv" | sed -n 's/^BANDWIDTH=//p')"
    g="$(printf '%s\n' "$kv" | sed -n 's/^CONGESTION=//p')"
    [[ -n "$c" ]] || c="-"
    [[ -n "$o" ]] || o="-"
    [[ -n "$b" ]] || b="-"
    [[ -n "$g" ]] || g="-"
    [[ "$o" == "auto" ]] && o="salamander"
    printf '%-16s %-10s %-9s %-12s %-11s %-13s %s\n' \
           "$p" "$t" "$c" "$o" "$b" "$g" "$(_preset_desc "$p")"
  done
  printf '\n%s\n' '注: cdn-friendly 是【回源档】——只听 127.0.0.1，给本机 nginx/隧道回源用。'
  printf '%s\n' '    hy2 走 UDP/QUIC，过不了 nginx 也过不了 Cloudflare/Argo；名字里的 CDN 是历史叫法。'
  printf '\n注意: presets/defaults.conf 里的 TIER 比预设建议值优先级高；\n'
  printf '      若想让 high-bandwidth/obfs 走公网，加 --tier public 或注释掉该文件的 TIER。\n'
  printf '入口: hy2 是 UDP/QUIC，--cdn nginx|argo 在本内核一律退 3（协议层不支持，不是配置问题）。\n'
}

_presets_json() {
  local p
  for p in $PRESETS; do
    printf '%s\t%s\t%s\t%s\n' "$p" "$(_preset_wants_tier "$p")" \
      "$(printf '%s' "$(_preset_params "$p")" | tr '\n' ';')" "$(_preset_desc "$p")"
  done | python3 -c '
import json, sys
out = []
for line in sys.stdin:
    p = line.rstrip("\n").split("\t")
    if len(p) < 4: continue
    params = {}
    for kv in p[2].split(";"):
        if "=" in kv:
            k, v = kv.split("=", 1)
            params[k] = "<auto>" if (k == "OBFS" and v == "auto") else v
    out.append({"name": p[0], "tier_hint": p[1], "params": params, "desc": p[3]})
print(json.dumps({
    "project": "hysteria2", "field_schema": False,
    "preset_source": "script:install-preset.sh + presets/defaults.conf",
    "note": "本内核是单协议内核，没有字段表；预设是本脚本维护的参数组合",
    "presets": out,
}, ensure_ascii=False))'
}

# ---------------------------------------------------------------- 信封
_emit() {  # $1=ok(0|1) $2=code $3=message $4=data-json
  local ok="$1" code="$2" msg="$3" data="$4"
  [[ "$JSON" == "1" ]] || return 0
  python3 - "$ok" "$code" "$msg" "$data" "$SCHEMA" "$PROJECT" <<'PY'
import json, sys
ok, code, msg, data, schema, project = sys.argv[1:7]
try:
    d = json.loads(data) if data else None
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": ok == "1", "code": code, "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project},
}, ensure_ascii=False) + "\n")
PY
}

_fail() {  # $1=code $2=message $3=rc [$4=data-json]
  local code="$1" msg="$2" rc="$3" data="${4:-}"
  [[ -z "$data" ]] && data='{"step":"unknown"}'
  err "错误[$code]: $msg"
  _emit 0 "$code" "$msg" "$data"
  exit "$rc"
}

# ---------------------------------------------------------------- 参数表格
TRACKED=(PRESET PROFILE PROTO TIER PORT DOMAIN TAG_PREFIX COUNT CDN_MODE ON_EXIST
         CERT KEY CERT_MODE OBFS BANDWIDTH CONGESTION BBR_PROFILE HOP
         ECH_MODE ECH_DOMAIN LISTEN_HOST PORT_MIN PORT_MAX)

declare -A BUILTIN=(
  [PRESET]="" [PROFILE]="" [PROTO]="" [TIER]="loopback" [PORT]="" [DOMAIN]="" [TAG_PREFIX]="pcc"
  [COUNT]="1" [CDN_MODE]="off" [ON_EXIST]="reuse"
  [CERT]="" [KEY]="" [CERT_MODE]="" [OBFS]="" [BANDWIDTH]="" [CONGESTION]=""
  [BBR_PROFILE]="" [HOP]="" [ECH_MODE]="" [ECH_DOMAIN]="" [LISTEN_HOST]=""
  [PORT_MIN]="10000" [PORT_MAX]="65000"
)
declare -A VAL=() SRC=()
declare -A FDEF=() FUSR=()
declare -A CLI=()

V() { printf '%s' "${VAL[$1]:-}"; }

# ---------------------------------------------------------------- 文件解析
_validate_kv_file() {  # $1=file → 0 ok / 1 bad（原因进 _KV_ERR）
  local f="$1" line n=0
  _KV_ERR=""
  [[ -r "$f" ]] || { _KV_ERR="文件不可读: $f"; return 1; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    [[ -z "${line//[[:space:]]/}" ]] && continue
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    if ! [[ "$line" =~ ^[[:space:]]*[A-Z_][A-Z0-9_]*= ]]; then
      _KV_ERR="$f:$n 只允许大写 KEY=VALUE 与注释: $line"; return 1
    fi
    case "$line" in
      *'$('*|*'`'*|*';'*|*'&&'*|*'||'*|*'>'*|*'<'*)
        _KV_ERR="$f:$n 默认值文件不许出现命令/重定向: $line"; return 1 ;;
    esac
  done < "$f"
  return 0
}

_read_layer() {  # $1=file $2=label $3=assoc-name → 回填该层，来源记该 label
  local f="$1" label="$2" dest="$3" out rc k v known
  _validate_kv_file "$f" || return 1
  out="$(
    set +u
    # shellcheck disable=SC1090
    source "$f" >/dev/null 2>&1 || exit 97
    local kk
    for kk in "${TRACKED[@]}"; do
      if [[ -v "$kk" ]]; then printf '%s\t%s\n' "$kk" "${!kk}"; fi
    done
  )"; rc=$?
  if ((rc == 97)); then _KV_ERR="source 失败: $f"; return 1; fi
  ((rc != 0)) && { _KV_ERR="读取失败: $f"; return 1; }
  while IFS=$'\t' read -r k v; do
    [[ -z "${k:-}" ]] && continue
    known=0
    for known in "${TRACKED[@]}"; do [[ "$known" == "$k" ]] && break; done
    if [[ "$known" == "$k" ]]; then
      eval "$dest[\"\$k\"]=\"\$v\""
    else
      warn "$label 里有本脚本不认识的键（已忽略）: $k"
    fi
  done <<< "$out"
  return 0
}

# ---------------------------------------------------------------- 档位（profile）表
# presets/profiles.conf：PROFILE_<NAME>="a,b,c"；另可写 INTERNAL="..."（内部用途档，本内核为空）
declare -A PROFILES=() PROF_SRC=()
PROFILE_ORDER=()
INTERNAL_LIST=""
INTERNAL_SRC=""

_load_profile_file() {  # $1=file $2=label → 按文件行序收进 PROFILES/PROFILE_ORDER（后写覆盖先写）
  local f="$1" label="$2" line k v name
  [[ -f "$f" ]] || return 0
  _validate_kv_file "$f" || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line//[[:space:]]/}" ]] && continue
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[1]}"
    v="${BASH_REMATCH[2]}"
    v="${v%\"}"; v="${v#\"}"
    case "$k" in
      INTERNAL) INTERNAL_LIST="$v"; INTERNAL_SRC="$label" ;;
      PROFILE_*)
        name="$(printf '%s' "${k#PROFILE_}" | tr 'A-Z' 'a-z' | tr '_' '-')"
        [[ -z "$name" ]] && continue
        PROFILES["$name"]="$v"; PROF_SRC["$name"]="$label"
        case " ${PROFILE_ORDER[*]:-} " in
          *" $name "*) ;;
          *) PROFILE_ORDER+=("$name") ;;
        esac
        ;;
    esac
  done < "$f"
  return 0
}

list_profiles() {
  local p m
  printf 'hysteria2 单协议内核：档位 = 一次装一整套预设组合（组合表在 presets/profiles.conf）\n\n'
  printf '%-14s %-6s %-50s %s\n' "PROFILE" "档数" "组合" "说明"
  for p in "${PROFILE_ORDER[@]}"; do
    m="${PROFILES[$p]//,/ }"
    printf '%-14s %-6s %-50s %s\n' "$p" "$(wc -w <<< "$m")" "$m" "$(_profile_desc "$p")"
  done
  printf '\n%s\n' "内部用途档(INTERNAL): ${INTERNAL_LIST:-<空>}（本内核没有内部档，--include-internal 是空操作）"
  printf '%s\n' "--profile 与 --preset 互斥；组合来源: $PROFILE_FILE"
}

_profiles_json() {
  local p
  for p in "${PROFILE_ORDER[@]}"; do
    printf '%s\t%s\t%s\t%s\n' "$p" "${PROFILES[$p]}" "${PROF_SRC[$p]}" "$(_profile_desc "$p")"
  done | python3 -c '
import json, sys
out = []
for line in sys.stdin:
    q = line.rstrip("\n").split("\t")
    if len(q) < 4: continue
    members = [x for x in q[1].replace(",", " ").split() if x]
    out.append({"name": q[0], "presets": members, "count": len(members), "source": q[2], "desc": q[3]})
print(json.dumps({
    "project": "hysteria2", "field_schema": False,
    "profile_source": "script:presets/profiles.conf",
    "internal": [], "internal_note": "本内核没有内部用途档（INTERNAL 为空）",
    "note": "本内核是单协议内核：一个档位 = 若干套参数预设的组合，不是多协议矩阵",
    "profiles": out,
}, ensure_ascii=False))'
}

# ---------------------------------------------------------------- 命令行解析
USER_FILE=""
HELP=0
LIST=0
LIST_PROFILES=0
INCLUDE_INTERNAL=0
CDN_REMOVE=""

for _a in "$@"; do [[ "$_a" == "--json" ]] && JSON=1; done

_need_val() {  # $1=flag $2=剩余个数 $3=值
  if (( ${2:-0} < 2 )) || [[ -z "${3:-}" ]]; then
    _fail "INVALID_ARGUMENT" "$1 缺少取值" 2 "{\"step\":\"args\",\"arg\":\"$1\"}"
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--file)       _need_val "$1" "$#" "${2:-}"; USER_FILE="$2"; shift 2 ;;
    --preset)        _need_val "$1" "$#" "${2:-}"; CLI[PRESET]="$2"; shift 2 ;;
    --profile)       _need_val "$1" "$#" "${2:-}"; CLI[PROFILE]="$2"; shift 2 ;;
    --include-internal) INCLUDE_INTERNAL=1; shift ;;
    --proto)         _need_val "$1" "$#" "${2:-}"; CLI[PROTO]="$2"; shift 2 ;;
    --port)          _need_val "$1" "$#" "${2:-}"; CLI[PORT]="$2"; shift 2 ;;
    --domain)        _need_val "$1" "$#" "${2:-}"; CLI[DOMAIN]="$2"; shift 2 ;;
    --tag-prefix)    _need_val "$1" "$#" "${2:-}"; CLI[TAG_PREFIX]="$2"; shift 2 ;;
    --tier)          _need_val "$1" "$#" "${2:-}"; CLI[TIER]="$2"; shift 2 ;;
    --count)         _need_val "$1" "$#" "${2:-}"; CLI[COUNT]="$2"; shift 2 ;;
    --cdn)           _need_val "$1" "$#" "${2:-}"; CLI[CDN_MODE]="$2"; shift 2 ;;
    --on-exist)      _need_val "$1" "$#" "${2:-}"; CLI[ON_EXIST]="$2"; shift 2 ;;
    --obfs)          _need_val "$1" "$#" "${2:-}"; CLI[OBFS]="$2"; shift 2 ;;
    --bandwidth)     _need_val "$1" "$#" "${2:-}"; CLI[BANDWIDTH]="$2"; shift 2 ;;
    --congestion)    _need_val "$1" "$#" "${2:-}"; CLI[CONGESTION]="$2"; shift 2 ;;
    --bbr-profile)   _need_val "$1" "$#" "${2:-}"; CLI[BBR_PROFILE]="$2"; shift 2 ;;
    --cert)          _need_val "$1" "$#" "${2:-}"; CLI[CERT]="$2"; shift 2 ;;
    --key)           _need_val "$1" "$#" "${2:-}"; CLI[KEY]="$2"; shift 2 ;;
    --cert-mode)     _need_val "$1" "$#" "${2:-}"; CLI[CERT_MODE]="$2"; shift 2 ;;
    --listen-host)   _need_val "$1" "$#" "${2:-}"; CLI[LISTEN_HOST]="$2"; shift 2 ;;
    --hop)           _need_val "$1" "$#" "${2:-}"; CLI[HOP]="$2"; shift 2 ;;
    --port-min)      _need_val "$1" "$#" "${2:-}"; CLI[PORT_MIN]="$2"; shift 2 ;;
    --port-max)      _need_val "$1" "$#" "${2:-}"; CLI[PORT_MAX]="$2"; shift 2 ;;
    --dry-run)       DRY_RUN=1; shift ;;
    --json)          JSON=1; shift ;;
    --force)         CLI[ON_EXIST]="recreate"; shift ;;
    --list-presets)  LIST=1; shift ;;
    --list-profiles) LIST_PROFILES=1; shift ;;
    --cdn-remove)    _need_val "$1" "$#" "${2:-}"; CDN_REMOVE="$2"; shift 2 ;;
    -h|--help)       HELP=1; shift ;;
    *)
      err "unknown arg: $1"
      _emit 0 "INVALID_ARGUMENT" "unknown arg: $1" \
            "{\"step\":\"args\",\"arg\":$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1")}"
      exit 2
      ;;
  esac
done

if [[ "$HELP" == "1" ]]; then usage; exit 0; fi
if [[ "$LIST" == "1" ]]; then
  if [[ "$JSON" == "1" ]]; then
    _emit 1 "OK" "presets" "$(_presets_json)"
  else
    list_presets
  fi
  exit 0
fi

if [[ -n "$CDN_REMOVE" ]]; then
  err "hysteria2 走 UDP/QUIC：本脚本从不落地 nginx 片段（没有 # pcc-managed 文件可移除）。"
  err "没有需要卸载的入口改造；节点配置在 $HY2_ETC/<name>.yaml，删节点请用 hy2-cli server node delete。"
  _emit 0 "UNSUPPORTED" "本内核不落地 nginx 片段，--cdn-remove 无对象" \
        "{\"step\":\"cdn-remove\",\"slug\":\"$CDN_REMOVE\",\"removed\":false,\"reason\":\"hysteria2 是 UDP/QUIC，nginx 无法反代，本脚本从不写 nginx 配置\"}"
  exit 3
fi

# ------------------------------------------------------- 文件层
if [[ -f "$DEF_CONF" ]]; then
  _read_layer "$DEF_CONF" "defaults.conf" FDEF || \
    _fail "INVALID_ARGUMENT" "默认值文件有问题: $_KV_ERR" 2 '{"step":"defaults.conf"}'
fi
if [[ -n "$USER_FILE" ]]; then
  [[ -f "$USER_FILE" ]] || \
    _fail "INVALID_ARGUMENT" "-f 文件不存在: $USER_FILE" 2 "{\"step\":\"-f\"}"
  _read_layer "$USER_FILE" "-f" FUSR || \
    _fail "INVALID_ARGUMENT" "-f 文件有问题: $_KV_ERR" 2 "{\"step\":\"-f\"}"
fi

# 档位组合表（presets/profiles.conf；可被 -f 追加/覆盖自定义档 PROFILE_MINE=...）
_load_profile_file "$PROFILE_FILE" "profiles.conf" || \
  _fail "INVALID_ARGUMENT" "presets/profiles.conf 有问题: $_KV_ERR" 2 '{"step":"profiles.conf"}'
if [[ -n "$USER_FILE" ]]; then
  _load_profile_file "$USER_FILE" "-f" || \
    _fail "INVALID_ARGUMENT" "-f 文件里的档位定义有问题: $_KV_ERR" 2 '{"step":"-f"}'
fi

if [[ "$LIST_PROFILES" == "1" ]]; then
  if [[ "$JSON" == "1" ]]; then _emit 1 "OK" "profiles" "$(_profiles_json)"; else list_profiles; fi
  exit 0
fi

# ------------------------------------------------------- 层叠: 内建 → 预设 → defaults.conf → -f → CLI
_pick_raw() {  # $1=key → 优先级取值
  local k="$1"
  if [[ -n "${CLI[$k]+set}" ]]; then printf '%s' "${CLI[$k]}"
  elif [[ -n "${FUSR[$k]+set}" ]]; then printf '%s' "${FUSR[$k]}"
  elif [[ -n "${FDEF[$k]+set}" ]]; then printf '%s' "${FDEF[$k]}"
  else printf '%s' "${BUILTIN[$k]}"; fi
}
_pick_src() {
  local k="$1"
  if [[ -n "${CLI[$k]+set}" ]]; then printf '命令行'
  elif [[ -n "${FUSR[$k]+set}" ]]; then printf '%s' "-f"
  elif [[ -n "${FDEF[$k]+set}" ]]; then printf 'defaults.conf'
  else printf '内建'; fi
}

# ---- 预设 / 档位：二选一（契约 §10：--profile 与 --preset 互斥）----
PRESET_RAW="$(_pick_raw PRESET)"
PROFILE="$(_pick_raw PROFILE)"
if [[ -n "$PRESET_RAW" && -n "$PROFILE" ]]; then
  _fail "INVALID_ARGUMENT" "--profile 与 --preset 互斥：要么装一整套（--profile），要么装单档（--preset）；同时给不猜意图" 2 \
        "{\"step\":\"args\",\"preset\":\"$PRESET_RAW\",\"profile\":\"$PROFILE\"}"
fi
PROFILE_MODE=0
RUN_PRESETS=()
_w=()

if [[ -n "$PROFILE" ]]; then
  [[ -n "${PROFILES[$PROFILE]+set}" ]] || \
    _fail "INVALID_ARGUMENT" "未知档位: '$PROFILE'（可用: ${PROFILE_ORDER[*]:-无}；看全部用 --list-profiles）" 2 \
          "{\"step\":\"args\",\"profile\":\"$PROFILE\"}"
  PROFILE_MODE=1
  for _w in ${PROFILES[$PROFILE]//,/ }; do RUN_PRESETS+=("$_w"); done
  if [[ "$INCLUDE_INTERNAL" == "1" ]]; then
    if [[ -n "$INTERNAL_LIST" ]]; then
      for _w in ${INTERNAL_LIST//,/ }; do RUN_PRESETS+=("$_w"); done
    else
      err "注意: 本内核没有内部用途档（INTERNAL 为空），--include-internal 是空操作"
    fi
  fi
  if ((${#RUN_PRESETS[@]} == 0)); then
    _fail "INVALID_ARGUMENT" "档位 '$PROFILE' 是空的（presets/profiles.conf 里没有成员）" 2 \
          "{\"step\":\"args\",\"profile\":\"$PROFILE\"}"
  fi
  for _w in "${RUN_PRESETS[@]}"; do
    case " $PRESETS " in
      *" $_w "*) ;;
      *) _fail "INVALID_ARGUMENT" "档位 '$PROFILE' 里引用了未知预设: '$_w'（可用: $PRESETS）" 2 \
               "{\"step\":\"args\",\"profile\":\"$PROFILE\",\"preset\":\"$_w\"}" ;;
    esac
  done
else
  PRESET="${PRESET_RAW:-default}"
  case " $PRESETS " in
    *" $PRESET "*) ;;
    *) _fail "INVALID_ARGUMENT" "未知预设: '$PRESET'（可用: $PRESETS；看全部用 --list-presets）" 2 \
             "{\"step\":\"args\",\"preset\":\"$PRESET\"}" ;;
  esac
  RUN_PRESETS=("$PRESET")
fi

# ---- 层叠: 内建 → 预设 → defaults.conf → -f → CLI（每套预设各算一遍，无副作用）----
PRESET=""
_apply_layers() {  # $1=预设名 → 重建 VAL/SRC（含 LISTEN_HOST 推导）
  local k kv
  PRESET="$1"
  for k in "${!BUILTIN[@]}"; do VAL[$k]="${BUILTIN[$k]}"; SRC[$k]="内建"; done
  while IFS='=' read -r k kv; do
    [[ -z "${k:-}" ]] && continue
    VAL[$k]="$kv"; SRC[$k]="预设:$PRESET"
  done < <(_preset_params "$PRESET")
  for k in "${TRACKED[@]}"; do
    [[ -n "${FDEF[$k]+set}" ]] && { VAL[$k]="${FDEF[$k]}"; SRC[$k]="defaults.conf"; }
  done
  for k in "${TRACKED[@]}"; do
    [[ -n "${FUSR[$k]+set}" ]] && { VAL[$k]="${FUSR[$k]}"; SRC[$k]="-f"; }
  done
  for k in "${TRACKED[@]}"; do
    [[ -n "${CLI[$k]+set}" ]] && { VAL[$k]="${CLI[$k]}"; SRC[$k]="命令行"; }
  done
  SRC[PRESET]="$(_pick_src PRESET)"
  if [[ -z "$(V LISTEN_HOST)" ]]; then
    case "$(V TIER)" in
      loopback) VAL[LISTEN_HOST]="127.0.0.1"; SRC[LISTEN_HOST]="tier=loopback" ;;
      public)   VAL[LISTEN_HOST]="";         SRC[LISTEN_HOST]="tier=public(双栈 wildcard :端口)" ;;
    esac
  fi
}

_gen_obfs_for_preset() {  # 只在需要时生成 obfs 密码（obfs 预设用 auto）
  OBFS_PW=""
  if [[ "$(V OBFS)" == "auto" ]]; then
    OBFS_PW="$(_gen_obfs_pw)"
    [[ -n "$OBFS_PW" ]] || _fail "INTERNAL" "生成 obfs 密码失败" 1 '{"step":"obfs"}'
  fi
}

# ------------------------------------------------------- 校验
_mk_tag() {  # $1=index → <prefix>-<preset>-<i>（小写，非法字符转 -）
  local s
  s="$(_sanitize "$(V TAG_PREFIX)")-$(_sanitize "$PRESET")-$1"
  printf '%s' "$s"
}
_sanitize() { printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9_-' '-'; }

_validate() {
  local e i c k tag
  case "$(V PROTO)" in
    ""|hysteria2|hy2) PROTOCOL="hysteria2" ;;
    *) _fail "UNSUPPORTED" "本内核是单协议内核，--proto 只接受 hysteria2/hy2（当前 '$(V PROTO)'）；没有协议矩阵，也没有字段表" 3 \
              "{\"step\":\"args\",\"proto\":\"$(V PROTO)\"}" ;;
  esac
  case "$(V TIER)" in
    loopback|public) ;;
    *) _fail "INVALID_ARGUMENT" "--tier 只允许 loopback|public（当前 '$(V TIER)'）" 2 "{\"step\":\"args\"}" ;;
  esac
  case "$(V ON_EXIST)" in
    reuse|recreate) ;;
    *) _fail "INVALID_ARGUMENT" "--on-exist 只允许 reuse|recreate（当前 '$(V ON_EXIST)'）" 2 "{\"step\":\"args\"}" ;;
  esac
  case "$(V CDN_MODE)" in
    off|nginx|argo) ;;
    *) _fail "INVALID_ARGUMENT" "--cdn 只允许 off|nginx|argo（当前 '$(V CDN_MODE)'）" 2 "{\"step\":\"args\"}" ;;
  esac
  e="$(V COUNT)"
  if ! [[ "$e" =~ ^[0-9]+$ ]] || (( e < 1 || e > 10 )); then
    _fail "INVALID_ARGUMENT" "--count 应为 1-10 的整数（当前 '$e'）" 2 "{\"step\":\"args\"}"
  fi
  for e in PORT_MIN PORT_MAX; do
    [[ "$(V "$e")" =~ ^[0-9]+$ ]] || \
      _fail "INVALID_ARGUMENT" "$e 必须是整数（当前 '$(V "$e")'）" 2 "{\"step\":\"args\"}"
  done
  (( $(V PORT_MIN) >= 1024 )) || \
    _fail "INVALID_ARGUMENT" "--port-min 必须 ≥1024（当前 $(V PORT_MIN)）" 2 "{\"step\":\"args\"}"
  if (( $(V PORT_MAX) > 65535 || $(V PORT_MIN) > $(V PORT_MAX) )); then
    _fail "INVALID_ARGUMENT" "自动端口区间非法: $(V PORT_MIN)-$(V PORT_MAX)" 2 "{\"step\":\"args\"}"
  fi
  e="$(V PORT)"
  if [[ -n "$e" ]]; then
    if ! [[ "$e" =~ ^[0-9]+$ ]] || (( e < 1024 || e > 65535 )); then
      _fail "INVALID_ARGUMENT" "--port 应为 1024-65535（当前 '$e'）" 2 "{\"step\":\"args\"}"
    fi
  fi
  e="$(V DOMAIN)"
  if [[ -n "$e" && ! "$e" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    _fail "INVALID_ARGUMENT" "--domain 非法: '$e'（只允许字母/数字/./-）" 2 "{\"step\":\"args\"}"
  fi
  c="$(V CERT)"; k="$(V KEY)"
  if [[ -n "$c" || -n "$k" ]]; then
    [[ -n "$c" && -n "$k" ]] || \
      _fail "INVALID_ARGUMENT" "--cert 与 --key 必须同时提供" 2 "{\"step\":\"args\"}"
    [[ -z "$(V DOMAIN)" ]] || \
      _fail "INVALID_ARGUMENT" "--domain 与 --cert/--key 二选一（自签 vs 复用证书）" 2 "{\"step\":\"args\"}"
    [[ -f "$c" ]] || _fail "NEED_MANUAL" "证书不存在: $c" 6 "{\"step\":\"cert\"}"
    [[ -f "$k" ]] || _fail "NEED_MANUAL" "私钥不存在: $k" 6 "{\"step\":\"cert\"}"
  fi
  case "$(V CERT_MODE)" in
    ""|copy|link|auto) ;;
    *) _fail "INVALID_ARGUMENT" "--cert-mode 只允许 copy|link|auto（当前 '$(V CERT_MODE)'）" 2 "{\"step\":\"args\"}" ;;
  esac
  case "$(V CONGESTION)" in
    ""|bbr|reno) ;;
    *) _fail "INVALID_ARGUMENT" "--congestion 只允许 bbr|reno（当前 '$(V CONGESTION)'）" 2 "{\"step\":\"args\"}" ;;
  esac
  case "$(V BBR_PROFILE)" in
    "") ;;
    standard|aggressive|conservative)
      [[ "$(V CONGESTION)" == "bbr" ]] || \
        _fail "INVALID_ARGUMENT" "--bbr-profile 只能与 --congestion bbr 一起用" 2 "{\"step\":\"args\"}" ;;
    *) _fail "INVALID_ARGUMENT" "--bbr-profile 只允许 standard|aggressive|conservative" 2 "{\"step\":\"args\"}" ;;
  esac
  e="$(V OBFS)"
  if [[ -n "$e" && "$e" != "auto" ]] && [[ ! "$e" =~ ^[A-Za-z0-9._~+/=-]{1,128}$ ]]; then
    _fail "INVALID_ARGUMENT" "--obfs 密码只允许 A-Za-z0-9 . _ ~ + / = -（1-128 位）" 2 "{\"step\":\"args\"}"
  fi
  e="$(V BANDWIDTH)"
  if [[ -n "$e" ]]; then
    local bu bd
    bu="${e%%:*}"; bd="${e#*:}"
    if [[ "$e" != *:* || -z "$bu" || -z "$bd" ]]; then
      _fail "INVALID_ARGUMENT" "--bandwidth 格式应为 up:down（如 100:200 或 100mbps:200mbps）" 2 "{\"step\":\"args\"}"
    fi
    for bu in "$bu" "$bd"; do
      [[ "$bu" =~ ^[0-9.]+[[:space:]]*(bps|kbps|mbps|gbps)?$ ]] || \
        _fail "INVALID_ARGUMENT" "--bandwidth 单位非法（只允许 bps/kbps/mbps/gbps）: $e" 2 "{\"step\":\"args\"}"
    done
  fi
  e="$(V HOP)"
  if [[ -n "$e" ]]; then
    [[ "$e" =~ ^[0-9]+-[0-9]+$ ]] || \
      _fail "INVALID_ARGUMENT" "--hop 格式应为 起始-结束（如 30000-31000）" 2 "{\"step\":\"args\"}"
    local hs="${e%%-*}" he="${e##*-}"
    (( hs >= 1024 && he <= 65535 && hs <= he )) || \
      _fail "INVALID_ARGUMENT" "--hop 区间非法: $e" 2 "{\"step\":\"args\"}"
    (( he - hs <= 10000 )) || \
      _fail "INVALID_ARGUMENT" "--hop 跨度过大（上限 10000 个端口）: $e" 2 "{\"step\":\"args\"}"
    if [[ -n "$(V PORT)" && "$(V PORT)" != "$hs" ]]; then
      _fail "INVALID_ARGUMENT" "--port ($(V PORT)) 与 --hop 起点 ($hs) 不一致：端口跳跃时主端口恒为区间起点" 2 "{\"step\":\"args\"}"
    fi
  fi
  [[ -n "$(V TAG_PREFIX)" ]] || _fail "INVALID_ARGUMENT" "--tag-prefix 不能为空" 2 "{\"step\":\"args\"}"

  for ((i = 1; i <= $(V COUNT); i++)); do
    tag="$(_mk_tag "$i")"
    if [[ ! "$tag" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]]; then
      _fail "INVALID_ARGUMENT" "节点名非法: '$tag'（只允许 a-z0-9_-，1-24 位；缩短 --tag-prefix 或预设名）" 2 \
            "{\"step\":\"args\",\"tag\":$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$tag")}"
    fi
  done
}

# ------------------------------------------------------- §9：CDN 模式（hy2 必须拒绝）
_cdn_gate() {
  local mode; mode="$(V CDN_MODE)"
  case "$mode" in
    off) return 0 ;;
    nginx)
      err '本内核不支持 --cdn nginx：hysteria2 走 UDP/QUIC，nginx 只能反代 HTTP(S)，物理上无法中转 hy2。'
      err '（不是「没配好」：QUIC 跑在 UDP 上，nginx 没有 UDP 反代能力，改配置也变不出来。）'
      err '可用做法：hy2 直连（--cdn off）；或对 TCP 类协议（vless/trojan 等）改用面向 TCP 的内核再接 nginx。'
      _emit 0 "UNSUPPORTED" "hysteria2 走 UDP/QUIC，无法经 nginx 反代；--cdn nginx 在本内核不支持" \
        "{\"step\":\"cdn\",\"cdn\":{\"mode\":\"nginx\",\"applied\":false,\"host\":\"none\",\"snippet\":\"\",\"existing_sites\":[],\"upstream\":\"\",\"verify\":{\"http_code\":null},\"reason\":\"hysteria2 是 UDP/QUIC；nginx 只反代 HTTP(S)，无法中转 hy2\"},\"suggest\":[\"--cdn off（直连）\",\"改用面向 TCP 的内核（如 xray）再用 --cdn nginx\"]}"
      exit 3
      ;;
    argo)
      err '本内核不支持 --cdn argo：Cloudflare Argo/隧道只回源 HTTP(S)，hysteria2 的 UDP/QUIC 过不去。'
      err '（同样不是「没配好」：CDN 边缘对 hysteria2 没有 UDP 代理能力。）'
      err '可用做法：hy2 直连（--cdn off）；本脚本也不会替你起隧道或写隧道 state。'
      _emit 0 "UNSUPPORTED" "hysteria2 走 UDP/QUIC，Cloudflare Argo 等 HTTP 隧道无法中转；--cdn argo 在本内核不支持" \
        "{\"step\":\"cdn\",\"cdn\":{\"mode\":\"argo\",\"applied\":false,\"host\":\"none\",\"snippet\":\"\",\"existing_sites\":[],\"upstream\":\"\",\"verify\":{\"http_code\":null},\"reason\":\"hysteria2 是 UDP/QUIC；Argo/Cloudflare 隧道只回源 HTTP(S)，无法中转 hy2\"},\"suggest\":[\"--cdn off（直连）\",\"改用面向 TCP 的内核（如 xray）再用 --cdn argo\"]}"
      exit 3
      ;;
  esac
}

# ------------------------------------------------------- hy2-cli 调用
_cli_json() { bash "$HY2_PANEL" --json "$@" 2>/dev/null; }

_cli_rc_to_ours() {
  case "$1" in
    0) printf '0' ;;
    2) printf '2' ;;
    5) printf '4' ;;      # 冲突 → 契约 4
    6|7|3) printf '3' ;;  # 权限/缺依赖/不支持 → 契约 3
    8|124) printf '1' ;;  # 超时
    *) printf '1' ;;
  esac
}

_nodes_snapshot() {  # → name<TAB>port<TAB>file
  local out rc
  out="$(_cli_json server nodes)"; rc=$?
  ((rc != 0)) && return "$rc"
  printf '%s' "$out" | python3 -c '
import json, sys, re
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(1)
if not d.get("ok"): raise SystemExit(1)
for n in (d.get("data") or {}).get("nodes") or []:
    port = ""
    m = re.search(r":(\d+)\s*$", str(n.get("listen") or ""))
    if m: port = m.group(1)
    if not port:
        p = (n.get("hop") or {}).get("first_port")
        if p: port = str(p)
    print("%s\t%s\t%s\t%s" % (n.get("name") or "", port, n.get("file") or "", n.get("listen") or ""))
'
}

_node_exists()   { printf '%s\n' "$1" | awk -F'\t' -v t="$2" '$1==t{f=1} END{exit !f}'; }
_node_port_of()  { printf '%s\n' "$1" | awk -F'\t' -v t="$2" '$1==t{print $2; exit}'; }
_node_file_of()  { printf '%s\n' "$1" | awk -F'\t' -v t="$2" '$1==t{print $3; exit}'; }
_node_listen_of(){ printf '%s\n' "$1" | awk -F'\t' -v t="$2" '$1==t{print $4; exit}'; }

_pick_free_port_from() {  # $1=区间下界 → 打印一个空闲端口；失败返回 hy2-cli rc
  local lo="${1:-$(V PORT_MIN)}" out rc
  (( lo < $(V PORT_MIN) )) && lo="$(V PORT_MIN)"
  (( lo > $(V PORT_MAX) )) && return 5
  out="$(_cli_json server ports free --count 1 --min "$lo" --max "$(V PORT_MAX)" --proto both)"; rc=$?
  ((rc != 0)) && return "$rc"
  printf '%s' "$out" | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(1)
if not d.get("ok"): raise SystemExit(1)
p = (d.get("data") or {}).get("start")
if p is None: raise SystemExit(1)
print(int(p))
'
}

_probe_port_free() {  # $1=port → 0 空闲 / 5 冲突 / 其它=hy2-cli 错
  local p="$1" rc
  _cli_json server ports free --count 1 --min "$p" --max "$p" --proto both >/dev/null
  rc=$?
  return "$rc"
}

_gen_obfs_pw() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 16 2>/dev/null && return 0
  fi
  python3 -c 'import secrets;print(secrets.token_hex(16))' 2>/dev/null && return 0
  date +%s%N | sha256sum | cut -c1-32
}

# 证书来源: domain(自签) | cert(复用/自动)
resolve_cert() {  # 设 CERT_*；失败 return 1 并留 CERT_ERR（由调用方决定退 6 还是记 skipped）
  CERT_ERR=""
  local d c k out pick
  d="$(V DOMAIN)"; c="$(V CERT)"; k="$(V KEY)"
  CERT_KIND=""; CERT_PATH=""; CERT_KEY=""; CERT_SRC_DESC=""
  if [[ -n "$d" ]]; then
    CERT_KIND="domain"; CERT_SRC_DESC="自签(domain=$d)"
    return 0
  fi
  if [[ -n "$c" && -n "$k" ]]; then
    CERT_KIND="cert"; CERT_PATH="$c"; CERT_KEY="$k"
    CERT_SRC_DESC="复用(显式 --cert/--key)"
    return 0
  fi
  # 机器上"唯一一对"可用证书才敢自动复用；多对/0 对 → 退 6，不猜
  out="$(_cli_json server certs)"
  if [[ -n "${out:-}" ]]; then
    pick="$(printf '%s' "$out" | python3 -c '
import json, sys, os
try: d = json.load(sys.stdin)
except Exception: raise SystemExit(1)
certs = ((d.get("data") or {}).get("certs") or [])
pairs = {}
for it in certs:
    pth = it.get("path") or ""
    if it.get("stale") is True or it.get("source_missing") is True: continue
    kind = it.get("kind")
    if kind not in ("cert", "key"): continue
    base = os.path.basename(pth)
    for pre in ("cert-", "key-"):
        if base.startswith(pre): base = base[len(pre):]
    for suf in (".crt", ".pem", ".key"):
        if base.endswith(suf): base = base[:-len(suf)]
    pairs.setdefault(base, {})[kind] = it
ok = []
for base, v in pairs.items():
    a, b = v.get("cert"), v.get("key")
    if a and b:
        ok.append({"domain": a.get("domain") or base, "cert": a.get("path"), "key": b.get("path")})
if len(ok) == 1:
    print(json.dumps(ok[0], ensure_ascii=True))
')"
    if [[ -n "$pick" ]]; then
      CERT_KIND="cert"
      CERT_PATH="$(printf '%s' "$pick" | python3 -c 'import json,sys;print(json.load(sys.stdin)["cert"])')"
      CERT_KEY="$(printf '%s' "$pick" | python3 -c 'import json,sys;print(json.load(sys.stdin)["key"])')"
      CERT_SRC_DESC="复用(机器上唯一一对可用证书: $(printf '%s' "$pick" | python3 -c 'import json,sys;print(json.load(sys.stdin)["domain"])'))"
      return 0
    fi
  fi
  CERT_ERR="需要人工指定证书：本机没有唯一可复用的证书对，也没给 --domain / --cert / --key（自签: --domain example.com；复用: --cert/--key）"
  return 1
}

# ------------------------------------------------------- argv
declare -a ARGV=() AV_SRC=()
_obfs_masked() {  # 打印遮罩后的参数表（供 JSON 回执，凭据/证书路径不外泄）
  local i a out=""
  for ((i = 0; i < ${#ARGV[@]}; i++)); do
    a="${ARGV[i]}"
    if (( i > 0 )); then
      case "${ARGV[i-1]}" in
        --obfs) a="<hidden>" ;;
        --cert|--key) a="<cert>" ;;
      esac
    fi
    out+="$(printf '%s' "$a" | base64 -w0)"$'\n'
  done
  printf '%s' "$out" | python3 -c '
import sys, base64, json
vals = [base64.b64decode(l.strip()).decode("utf-8") for l in sys.stdin if l.strip()]
print(json.dumps(["hy2-panel-b.sh", "--json"] + vals if vals else [], ensure_ascii=False))'
}

_build_argv() {  # $1=tag $2=port
  local tag="$1" port="$2" mode lh o b g p h em ed
  ARGV=(server node create --name "$tag" --port "$port")
  AV_SRC=("--name=$tag  ← 由 <前缀>-<预设>-<序号> 生成" \
          "--port=$port  ← ${PORT_SRC_DESC:-自动挑空闲端口}")
  if [[ "$CERT_KIND" == "domain" ]]; then
    ARGV+=(--domain "$(V DOMAIN)")
    AV_SRC+=("--domain=$(V DOMAIN)  ← 自签；来源:${SRC[DOMAIN]}")
    AV_SRC+=("（自签模式不传 --cert-mode：hy2-cli 只在 --cert/--key 时接受它）")
  else
    ARGV+=(--cert "$CERT_PATH" --key "$CERT_KEY")
    AV_SRC+=("--cert/--key=<复用证书>  ← 来源:${SRC[CERT]:-自动复用}")
    mode="$(V CERT_MODE)"
    if [[ -n "$mode" ]]; then
      ARGV+=(--cert-mode "$mode"); AV_SRC+=("--cert-mode=$mode  ← 来源:${SRC[CERT_MODE]}")
    fi
  fi
  lh="$(V LISTEN_HOST)"
  [[ -n "$lh" ]] && { ARGV+=(--listen-host "$lh"); AV_SRC+=("--listen-host=$lh  ← 来源:${SRC[LISTEN_HOST]}"); }
  o="$(V OBFS)"
  if [[ -n "$o" ]]; then
    [[ "$o" == "auto" ]] && o="$OBFS_PW"
    ARGV+=(--obfs "$o"); AV_SRC+=("--obfs=<已设置，不回显>  ← 来源:${SRC[OBFS]}")
  fi
  b="$(V BANDWIDTH)"; g="$(V CONGESTION)"; p="$(V BBR_PROFILE)"
  [[ -n "$b" ]] && { ARGV+=(--bandwidth "$b"); AV_SRC+=("--bandwidth=$b  ← 来源:${SRC[BANDWIDTH]}"); }
  [[ -n "$g" ]] && { ARGV+=(--congestion "$g"); AV_SRC+=("--congestion=$g  ← 来源:${SRC[CONGESTION]}"); }
  [[ -n "$p" ]] && { ARGV+=(--bbr-profile "$p"); AV_SRC+=("--bbr-profile=$p  ← 来源:${SRC[BBR_PROFILE]}"); }
  h="$(V HOP)"
  [[ -n "$h" ]] && { ARGV+=(--hop "$h"); AV_SRC+=("--hop=$h  ← 来源:${SRC[HOP]}"); }
  em="$(V ECH_MODE)"; ed="$(V ECH_DOMAIN)"
  [[ -n "$em" ]] && { ARGV+=(--ech-mode "$em"); AV_SRC+=("--ech-mode=$em  ← 来源:${SRC[ECH_MODE]}"); }
  [[ -n "$ed" ]] && { ARGV+=(--ech-domain "$ed"); AV_SRC+=("--ech-domain=$ed  ← 来源:${SRC[ECH_DOMAIN]}"); }
}

_argv_display() {  # 人读：obfs 打码后拼成可粘贴命令
  local -a shown=("$@")
  local i q re='^[A-Za-z0-9_./:=@%+<>-]+$'
  for ((i = 0; i < ${#shown[@]}; i++)); do
    if [[ "${shown[i]}" == "--obfs" ]] && (( i + 1 < ${#shown[@]} )); then
      shown[i + 1]="<hidden>"
    fi
  done
  for q in "${shown[@]}"; do
    if [[ "$q" =~ $re ]]; then printf '%s ' "$q"; else printf "'%s' " "$q"; fi
  done
}

# ------------------------------------------------------- 结果收集
declare -a RT_TAG=() RT_PORT=() RT_ACTION=() RT_OK=() RT_ERR=() RT_FILE=()
declare -a RT_LISTEN=() RT_OBFS=() RT_CONG=() RT_BBRP=() RT_BW=() RT_CMODE=()
declare -a RT_CERTDESC=() RT_ARGVJSON=() RT_PLAN_CMD=() RT_PLAN_SRC=() RT_PRESET=()
declare -a SKIPPED=()   # "preset<TAB>reason" → data.skipped[]（契约 §10.2）
CUR_PRESET=""
PLAN_CMD_CUR=""; PLAN_SRC_CUR=""

_add_result() {  # tag port action ok err file listen obfs cong bbrp bw cmode certdesc argvjson
  RT_TAG+=("$1"); RT_PORT+=("$2"); RT_ACTION+=("$3"); RT_OK+=("$4"); RT_ERR+=("$5")
  RT_FILE+=("${6:-}"); RT_LISTEN+=("${7:-}"); RT_OBFS+=("${8:-false}")
  RT_CONG+=("${9:-}"); RT_BBRP+=("${10:-}"); RT_BW+=("${11:-}")
  RT_CMODE+=("${12:-}"); RT_CERTDESC+=("${13:-}"); RT_ARGVJSON+=("${14:-[]}")
  RT_PLAN_CMD+=("${PLAN_CMD_CUR:-}"); RT_PLAN_SRC+=("${PLAN_SRC_CUR:-}")
  RT_PRESET+=("${CUR_PRESET:-}")
  PLAN_CMD_CUR=""; PLAN_SRC_CUR=""
}

_nodes_json() {
  local i
  for ((i = 0; i < ${#RT_TAG[@]}; i++)); do
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "${RT_TAG[i]}" "${RT_PORT[i]}" "${RT_ACTION[i]}" "${RT_OK[i]}" \
      "$(printf '%s' "${RT_ERR[i]}" | tr -d '\t\n')" "${RT_FILE[i]}" "${RT_LISTEN[i]}" \
      "${RT_OBFS[i]}" "${RT_CONG[i]}" "${RT_BBRP[i]}" "${RT_BW[i]}" \
      "${RT_CMODE[i]}" "${RT_CERTDESC[i]}" "${RT_ARGVJSON[i]}" "${RT_PRESET[i]}"
  done | python3 -c '
import json, sys
rows = []
for line in sys.stdin:
    line = line.rstrip("\n")
    if not line: continue
    p = line.split("\t"); p += [""] * (15 - len(p))
    tag, port, action, ok, err, cfg, listen, obfs, cong, bbrp, bw, cmode, certdesc, argvs, pset = p[:15]
    try: argv = json.loads(argvs)
    except Exception: argv = []
    rows.append({
        "tag": tag, "preset": pset, "proto": "hysteria2",
        "port": int(port) if port.isdigit() else port,
        "transport": "", "security": "tls", "enc": False,
        "reused": action == "reused", "ok": ok == "true",
        "err": err, "action": action, "config": cfg, "listen": listen,
        "obfs": obfs == "true", "congestion": cong, "bbr_profile": bbrp,
        "bandwidth": bw, "cert_mode": cmode, "cert_source": certdesc,
        "argv": argv,
    })
print(json.dumps(rows, ensure_ascii=False))'
}

_params_json() {
  local k
  for k in "${TRACKED[@]}"; do
    printf '%s\t%s\t%s\n' "$k" "$(V "$k")" "${SRC[$k]:-}"
  done | python3 -c '
import json, sys
out = {}
for line in sys.stdin:
    p = line.rstrip("\n").split("\t")
    if len(p) < 3: continue
    k, v, s = p[0], p[1], p[2]
    if k == "OBFS" and v and v != "auto": v = "<已设置>"
    if k in ("CERT", "KEY") and v: v = "<已设置>"
    out[k] = {"value": v, "source": s}
print(json.dumps(out, ensure_ascii=False))'
}

_data_json() {  # $1=cdn-json $2=created $3=fail $4=service [$5=skipped-json]
  local skipped_json="${5:-[]}"
  python3 - "$PRESET" "$(V TIER)" "$DRY_RUN" "$(V ON_EXIST)" "$(_nodes_json)" \
           "$(_params_json)" "$1" "$2" "$3" "$4" "$(_preset_wants_tier "$PRESET")" \
           "$PROFILE" "$PROFILE_MODE" "$skipped_json" "${RUN_PRESETS[*]}" <<'PY'
import json, sys
(preset, tier, dry, on_exist, nodes, params, cdn, created, fail, service,
 tier_hint, profile, profile_mode, skipped_json, presets_csv) = sys.argv[1:16]
d = json.loads(nodes)
try:
    skipped = json.loads(skipped_json) if skipped_json else []
except Exception:
    skipped = []
first_error = None
for n in d:
    if not n.get("ok"):
        first_error = {"tag": n.get("tag"), "preset": n.get("preset"), "message": n.get("err")}
        break
cdn_d = json.loads(cdn)
if cdn_d.get("mode") == "off" and tier == "loopback" and d:
    p0 = d[0].get("port")
    if isinstance(p0, int):
        cdn_d["upstream"] = "127.0.0.1:%d" % p0
is_profile = profile_mode == "1" and bool(profile)
data = {
    "project": "hysteria2",
    # 契约 §10.2：profile 模式给 profile 并把 preset 置 null；单档模式反过来
    "profile": profile if is_profile else None,
    "preset": None if is_profile else preset,
    "presets": [x for x in presets_csv.split() if x],
    "tier": tier,
    "dry_run": dry == "1",
    "on_exist": on_exist,
    "nodes": d,
    "count": len(d),
    "ok_count": sum(1 for n in d if n.get("ok")) if dry == "1" else int(created),
    "fail_count": int(fail),
    "skipped": skipped,
    "skipped_count": len(skipped),
    "service": service,
    "cdn": cdn_d,
    "preset_tier_hint": tier_hint,
    "field_schema": False,
    "preset_source": "script:install-preset.sh + presets/profiles.conf + presets/defaults.conf",
    "params": json.loads(params),
}
if first_error:
    data["first_error"] = first_error
print(json.dumps(data, ensure_ascii=False))
PY
}

_CDN_JSON='{"mode":"off","applied":false,"host":"none","snippet":"","existing_sites":[],"upstream":"","verify":{"http_code":null},"reason":"未请求入口改造（hysteria2 是 UDP/QUIC，不能经 nginx/Cloudflare 反代）"}'

# ------------------------------------------------------- 人读输出
_dry_head() {
  log "=============================================================="
  log " [dry-run] 不会建节点 / 不改文件 / 不重启任何服务"
  log " 内核: hysteria2（单协议，无字段表；预设由本脚本维护）"
  if [[ "$PROFILE_MODE" == "1" ]]; then
    log " 档位: $PROFILE = ${RUN_PRESETS[*]}（${#RUN_PRESETS[@]} 套预设 × $(V COUNT) 个）"
  else
    log " 预设: $PRESET — $(_preset_desc "$PRESET")"
  fi
  log " tier: $(V TIER) ｜ cdn: $(V CDN_MODE) ｜ on-exist: $(V ON_EXIST)"
  local hint; hint="$(_preset_wants_tier "$PRESET")"
  if [[ -n "$hint" && "$hint" != "$(V TIER)" ]]; then
    log " 提示: 当前预设建议 tier=$hint，但 tier=$(V TIER)（来源: ${SRC[TIER]}）；要公网监听请加 --tier $hint"
  fi
  log "=============================================================="
}

_dry_node() {  # $1=序号 $2=tag $3=port $4=action
  local i="$1" tag="$2" port="$3" action="$4" a idx
  idx=$((${#RT_TAG[@]} - 1))
  log ""
  log "[$i/$(V COUNT)] preset=${CUR_PRESET:-$PRESET}  tag=$tag  action=$action  port=$port"
  if [[ "$action" == "reuse" ]]; then
    log "  已存在 → 复用：不重建、不重新生成凭据（客户端配置不失效）"
    return 0
  fi
  log "  将要执行:"
  log "    $HY2_PANEL $(printf '%s' "${RT_PLAN_CMD[idx]}")"
  log "  逐参数（= 最终传给 hy2-cli 的每一项）:"
  while IFS= read -r a; do
    [[ -n "$a" ]] && log "    $a"
  done <<< "${RT_PLAN_SRC[idx]}"
}

_human_summary() {  # $1=service $2=created $3=reused [$4=fail]
  local service="$1" created="$2" reused="$3" fail="${4:-0}" i n
  n=${#RT_TAG[@]}
  if [[ "$PROFILE_MODE" == "1" ]]; then
    printf '== hysteria2 整套(profile) 安装 ==\n'
    printf 'profile: %s = %s\n' "$PROFILE" "${RUN_PRESETS[*]}"
  else
    printf '== hysteria2 预设安装 ==\n'
    printf 'preset : %s — %s\n' "$PRESET" "$(_preset_desc "$PRESET")"
  fi
  printf 'tier   : %s ｜ cdn: %s ｜ on-exist: %s\n' "$(V TIER)" "$(V CDN_MODE)" "$(V ON_EXIST)"
  printf 'nodes  :\n'
  for ((i = 0; i < n; i++)); do
    printf '  %d) %-24s %-15s %-22s %-10s %s\n' "$((i + 1))" "${RT_TAG[i]}" \
      "${RT_PRESET[i]:-$PRESET}" "${RT_LISTEN[i]:-:${RT_PORT[i]}}" "${RT_ACTION[i]}" \
      "$([[ "${RT_OK[i]}" == "true" ]] && echo "" || echo "✗ ${RT_ERR[i]}")"
  done
  if [[ ${#SKIPPED[@]} -gt 0 ]]; then
    printf 'skipped:\n'
    for ((i = 0; i < ${#SKIPPED[@]}; i++)); do
      printf '  - %s\n' "${SKIPPED[i]//$'\t'/: }"
    done
  fi
  printf 'service: %s ｜ 新建 %d，复用 %d，失败 %d\n' "$service" "$created" "$reused" "$fail"
}

# ------------------------------------------------------- 主流程
preflight() {
  [[ -f "$HY2_PANEL" ]] || _fail "UNSUPPORTED" "找不到 hy2-panel-b.sh: $HY2_PANEL（它才是唯一配置真源）" 3 '{"step":"preflight"}'
  command -v python3 >/dev/null 2>&1 || _fail "UNSUPPORTED" "缺少依赖: python3" 3 '{"step":"preflight"}'
  if [[ "$DRY_RUN" != "1" && "${EUID:-$(id -u)}" -ne 0 ]]; then
    _fail "UNSUPPORTED" "真装机需要 root（--dry-run 才可非 root 跑）" 3 '{"step":"preflight","need":"root"}'
  fi
}

_backup_node() {  # $1=tag → 打印备份目录；失败非 0
  local tag="$1" ts d got=0
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  d="$BACKUP_BASE/$ts-$tag"
  mkdir -p "$d" 2>/dev/null || return 1
  if [[ -f "$HY2_ETC/$tag.yaml" ]]; then
    cp -a "$HY2_ETC/$tag.yaml" "$d/" 2>/dev/null || return 1
    got=1
  fi
  if [[ -d "$HY2_ROOT/nodes/$tag" ]]; then
    cp -a "$HY2_ROOT/nodes/$tag" "$d/nodes-$tag" 2>/dev/null || return 1
    got=1
  fi
  ((got == 1)) || return 1
  printf '%s' "$d"
}

# ------------------------------------------------------- hy2-cli 回执解析（顶层，避免内嵌 python 受缩进影响）
_payload_fields() {  # $1=JSON → 只留白名单字段的 JSON
  python3 - "$1" <<'PY'
import json, sys
raw = sys.argv[1] if len(sys.argv) > 1 else ""
try:
    d = json.loads(raw)
except Exception:
    print("{}"); raise SystemExit(0)
data = d.get("data") or {}
keep = {k: data[k] for k in ("file", "listen", "listen_host", "unit", "cert_mode",
                             "congestion", "bbr_profile", "bandwidth", "obfs", "port")
        if k in data}
print(json.dumps(keep, ensure_ascii=False))
PY
}

_payload_get() {  # $1=fields-JSON $2=key → 值（去掉 hy2-cli 多包的一层引号）
  python3 - "$1" "$2" <<'PY'
import json, sys
raw = sys.argv[1] if len(sys.argv) > 1 else ""
key = sys.argv[2] if len(sys.argv) > 2 else ""
try:
    d = json.loads(raw)
except Exception:
    print(""); raise SystemExit(0)
v = d.get(key)
if v is None:
    v = ""
elif v is True:
    v = "true"
elif v is False:
    v = "false"
else:
    v = str(v).strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ("\"", "'"):
        v = v[1:-1]
print(v)
PY
}

_payload_msg() {  # $1=JSON → message（压成一行，给日志/回执用）
  python3 - "$1" <<'PY'
import json, sys
raw = sys.argv[1] if len(sys.argv) > 1 else ""
try:
    d = json.loads(raw)
except Exception:
    print(""); raise SystemExit(0)
print((d.get("message") or "").replace("\t", " ").replace("\n", " "))
PY
}

main() {
  # ---- 阶段 A：逐预设"解析 + 校验"（零副作用）；任一档不合法 → 整体退 2，一个节点都不建 ----
  local p i tag port action hop_start="" created=0 reused=0 fail=0 first_rc=0 snap=""
  local skipped_json="[]"
  for p in "${RUN_PRESETS[@]}"; do
    _apply_layers "$p"
    _validate
  done
  _cdn_gate
  preflight

  # ---- 证书：hy2 是 TLS-only 单协议 → 证书是**整单前置**，不是逐档条件 ----
  if ! resolve_cert; then
    local sj="[" _why="缺证书/域名：本内核每一档都走 TLS，没有证书一档也装不了"
    for p in "${RUN_PRESETS[@]}"; do
      sj+="{\"preset\":\"$p\",\"proto\":\"hysteria2\",\"reason\":\"$_why\"},"
    done
    skipped_json="${sj%,}]"
    err "错误[NEED_MANUAL]: ${CERT_ERR:-$_why}"
    if [[ "$PROFILE_MODE" == "1" ]]; then
      err "（--profile $PROFILE 的每一档都已记进 data.skipped，整单未安装）"
    fi
    _emit 0 "NEED_MANUAL" "缺证书/域名：本内核所有预设都需证书，整单未安装" \
          "$(_data_json "$_CDN_JSON" 0 0 "none" "$skipped_json")"
    exit 6
  fi

  local AUTO_MIN; AUTO_MIN="$(V PORT_MIN)"
  snap="$(_nodes_snapshot)" || snap=""

  [[ "$DRY_RUN" == "1" ]] && _dry_head

  for p in "${RUN_PRESETS[@]}"; do
    _apply_layers "$p"
    CUR_PRESET="$p"
    _gen_obfs_for_preset
    hop_start=""
    if [[ -n "$(V HOP)" ]]; then
      local _h; _h="$(V HOP)"; hop_start="${_h%%-*}"
    fi
    if (( ${#RUN_PRESETS[@]} > 1 )); then
      log ""
      log "---- [$p] tier=$(V TIER) ｜ $(_preset_desc "$p") ----"
    fi
    for ((i = 1; i <= $(V COUNT); i++)); do
      tag="$(_mk_tag "$i")"
      action="create"
      port=""

      # ---- 幂等：同 tag 已存在 ----
      if [[ -n "$snap" ]] && _node_exists "$snap" "$tag"; then
        if [[ "$(V ON_EXIST)" == "reuse" ]]; then
          port="$(_node_port_of "$snap" "$tag")"
          local efile elisten; efile="$(_node_file_of "$snap" "$tag")"; elisten="$(_node_listen_of "$snap" "$tag")"
          log "[$i/$(V COUNT)] $tag 已存在 → 复用（不重建、不重新生成凭据）端口=${port:-?}"
          _add_result "$tag" "${port:-0}" "reused" "true" "" "$efile" "$elisten" "false" \
            "$(V CONGESTION)" "$(V BBR_PROFILE)" "$(V BANDWIDTH)" "$(V CERT_MODE)" \
            "复用: 保持原凭据（未改动任何配置）" "[]"
          reused=$((reused + 1))
          [[ "$DRY_RUN" == "1" ]] && _dry_node "$i" "$tag" "${port:-?}" "reuse"
          continue
        fi
        action="recreate"
      fi

      # ---- 端口 ----
      if [[ -n "$hop_start" ]]; then
        port="$hop_start"
        [[ -n "$(V PORT)" ]] && port="$(V PORT)"
      elif [[ -n "$(V PORT)" ]]; then
        port="$(V PORT)"
        (( $(V COUNT) > 1 )) && port=$((port + i - 1))
        if (( port > 65535 )); then
          _add_result "$tag" "0" "$action" "false" "端口超出 65535（--port 加序号溢出）" "" "" "false" "" "" "" "" "" "[]"
          fail=$((fail + 1)); [[ $first_rc -eq 0 ]] && first_rc=2
          continue
        fi
      else
        local prc=0
        port="$(_pick_free_port_from "$AUTO_MIN")" || prc=$?
        if ((prc != 0)) || [[ -z "$port" ]]; then
          log "[$i/$(V COUNT)] $tag 自动挑端口失败（hy2-cli server ports free rc=$prc）"
          _add_result "$tag" "0" "$action" "false" "自动挑空闲端口失败（rc=$prc）" "" "" "false" "" "" "" "" "" "[]"
          fail=$((fail + 1))
          [[ $first_rc -eq 0 ]] && first_rc="$(_cli_rc_to_ours "${prc:-1}")"
          continue
        fi
        # 下一个节点从这个端口之后开始找：一批节点端口不重样（否则 dry-run 会重复报同一个端口）
        AUTO_MIN=$((port + 1))
      fi

      # 显式端口：hy2-cli 的 create 只写配置不查占用（占用要到 start 才炸），
      # 所以先用它的只读探测（server ports free）挡一道 → 契约 §8 ⑦ 的「占用端口退 4」
      if [[ -n "$hop_start" || -n "$(V PORT)" ]]; then
        local _probe_port _prc
        if [[ -n "$hop_start" ]]; then _probe_port="$hop_start"; else _probe_port="$(V PORT)"; fi
        (( $(V COUNT) > 1 )) && [[ -z "$hop_start" ]] && _probe_port=$((_probe_port + i - 1))
        (( _probe_port <= 65535 )) && _probe_port_free "$_probe_port"; _prc=$?
        if ((_prc == 5)); then
          log "[$i/$(V COUNT)] $tag 端口 $_probe_port 已被占用 → 冲突，未创建任何文件"
          _add_result "$tag" "$_probe_port" "create" "false" "端口 $_probe_port 已被占用（hy2-cli server ports free 探测为 CONFLICT）" "" "" "false" \
            "" "" "" "" "" "[]"
          fail=$((fail + 1)); [[ $first_rc -eq 0 ]] && first_rc=4
          continue
        elif ((_prc != 0)); then
          log "[$i/$(V COUNT)] $tag 端口探测失败（rc=$_prc）"
          _add_result "$tag" "$_probe_port" "create" "false" "端口占用探测失败（rc=$_prc）" "" "" "false" \
            "" "" "" "" "" "[]"
          fail=$((fail + 1)); [[ $first_rc -eq 0 ]] && first_rc="$(_cli_rc_to_ours "$_prc")"
          continue
        fi
      fi

      if [[ -n "$hop_start" ]]; then
        PORT_SRC_DESC="端口跳跃起点（--hop）"
      elif [[ -n "$(V PORT)" ]]; then
        PORT_SRC_DESC="显式端口（来源:${SRC[PORT]}）"
      else
        PORT_SRC_DESC="自动挑空闲端口（hy2-cli server ports free）"
      fi
      _build_argv "$tag" "$port"
      local argvjson; argvjson="$(_obfs_masked)"

      # ---- dry-run ----
      if [[ "$DRY_RUN" == "1" ]]; then
        PLAN_CMD_CUR="$(_argv_display "${ARGV[@]}")"
        PLAN_SRC_CUR="$(printf '%s\n' "${AV_SRC[@]}")"
        _add_result "$tag" "$port" "$action" "true" "" "" "" \
          "$([[ -n "$(V OBFS)" ]] && echo true || echo false)" \
          "$(V CONGESTION)" "$(V BBR_PROFILE)" "$(V BANDWIDTH)" "$(V CERT_MODE)" \
          "$CERT_SRC_DESC" "$argvjson"
        _dry_node "$i" "$tag" "$port" "$action"
        continue
      fi

      # ---- recreate：先备份再删（删前必须能回滚）----
      if [[ "$action" == "recreate" ]]; then
        local backup_dir
        if ! backup_dir="$(_backup_node "$tag")"; then
          log "[$i/$(V COUNT)] $tag 备份失败 → 拒绝删除重建"
          _add_result "$tag" "$port" "$action" "false" "备份失败，拒绝删除重建（节点未动）" "" "" "false" \
            "" "" "" "" "" "$argvjson"
          fail=$((fail + 1)); [[ $first_rc -eq 0 ]] && first_rc=6
          continue
        fi
        log "[$i/$(V COUNT)] $tag 已备份: $backup_dir → 删除重建"
        local del_out del_rc
        del_out="$(_cli_json server node delete --name "$tag")"; del_rc=$?
        if ((del_rc != 0)); then
          log "[$i/$(V COUNT)] $tag 删除旧节点失败（rc=$del_rc）"
          _add_result "$tag" "$port" "$action" "false" "recreate 删除旧节点失败（rc=$del_rc）" "" "" "false" \
            "" "" "" "" "" "$argvjson"
          fail=$((fail + 1)); [[ $first_rc -eq 0 ]] && first_rc="$(_cli_rc_to_ours "$del_rc")"
          continue
        fi
      fi

      # ---- 建节点：唯一真源 hy2-cli server node create ----
      log "[$i/$(V COUNT)] $tag 创建中: port=$port"
      local out rc
      out="$(_cli_json "${ARGV[@]}")"; rc=$?
      if ((rc != 0)); then
        local pmsg ours
        pmsg="$(_payload_msg "$out")"
        ours="$(_cli_rc_to_ours "$rc")"
        [[ -z "$pmsg" ]] && pmsg="hy2-cli server node create 失败（rc=$rc）"
        log "[$i/$(V COUNT)] $tag 失败: $pmsg（hy2-cli rc=$rc → 契约码 $ours）"
        _add_result "$tag" "$port" "$action" "false" "$pmsg" "" "" \
          "$([[ -n "$(V OBFS)" ]] && echo true || echo false)" \
          "$(V CONGESTION)" "$(V BBR_PROFILE)" "$(V BANDWIDTH)" "$(V CERT_MODE)" "$CERT_SRC_DESC" "$argvjson"
        fail=$((fail + 1)); [[ $first_rc -eq 0 ]] && first_rc="$ours"
        continue
      fi

      # ---- 只取白名单字段（回执里绝不含 client_yaml/凭据/证书路径）----
      local fields; fields="$(_payload_fields "$out")"
      _jget() { _payload_get "$fields" "$1"; }
      local f_file f_listen f_lh f_cmode f_cong f_bbrp f_bw f_obfs f_port
      f_file="$(_jget file)"; f_listen="$(_jget listen)"; f_lh="$(_jget listen_host)"
      f_cmode="$(_jget cert_mode)"
      f_cong="$(_jget congestion)"; f_bbrp="$(_jget bbr_profile)"; f_bw="$(_jget bandwidth)"
      f_obfs="$(_jget obfs)"; f_port="$(_jget port)"
      [[ -n "$f_port" ]] && port="$f_port"
      # listen 兜底：hy2-cli 回执里 listen 有时被多包一层引号，取不到就用 listen_host + port 拼
      [[ -z "$f_listen" && -n "$f_lh" ]] && f_listen="$f_lh:$port"
      [[ -z "$f_listen" ]] && f_listen=":$port"

      # ---- 启起来：hy2-cli server node start（面板 node_ctl_core 唯一实现，幂等且复核 active）----
      local sout src2
      sout="$(_cli_json server node start --name "$tag")"; src2=$?
      if ((src2 != 0)); then
        local smsg bind_conflict=0 ours
        smsg="$(_payload_msg "$sout")"
        case "$smsg" in
          *"address already in use"*|*"已被占用"*) bind_conflict=1 ;;
        esac
        ours="$(_cli_rc_to_ours "${src2:-1}")"
        ((bind_conflict == 1)) && ours=4
        # 本次新建却起不来：删掉，别把半死节点留在机器上
        local cleaned="回滚失败，节点仍在" bnote=""
        if _cli_json server node delete --name "$tag" >/dev/null 2>&1; then cleaned="已删除本次新建的半成品节点"; fi
        ((bind_conflict == 1)) && bnote="（端口冲突）"
        log "[$i/$(V COUNT)] $tag 启动失败${bnote}，$cleaned: ${smsg:-rc=$src2}"
        _add_result "$tag" "$port" "rolled-back" "false" \
          "启动失败${bnote}: ${smsg:-rc=$src2}；$cleaned" \
          "" "" "${f_obfs:-false}" "$f_cong" "$f_bbrp" "$f_bw" "$f_cmode" \
          "$CERT_SRC_DESC" "$argvjson"
        fail=$((fail + 1)); [[ $first_rc -eq 0 ]] && first_rc="$ours"
        continue
      fi

      log "[$i/$(V COUNT)] $tag 完成: ${f_listen:-:$port}"
      _add_result "$tag" "$port" "$action" "true" "" "$f_file" "$f_listen" \
        "${f_obfs:-false}" "$f_cong" "$f_bbrp" "$f_bw" "$f_cmode" "$CERT_SRC_DESC" "$argvjson"
      created=$((created + 1))
    done
  done

  # ---- 收尾 ----
  local service
  if [[ "$DRY_RUN" == "1" ]]; then service="planned"
  elif ((fail > 0 && created > 0)); then service="partial"
  elif ((fail > 0)); then service="none"
  elif ((created > 0)); then service="started"
  else service="unchanged"; fi

  local cdnjson="$_CDN_JSON"
  if [[ "$(V TIER)" == "loopback" ]]; then
    cdnjson='{"mode":"off","applied":false,"host":"none","snippet":"","existing_sites":[],"upstream":"127.0.0.1","verify":{"http_code":null},"reason":"未请求入口改造；tier=loopback 已适合同机入口回源"}'
  fi
  local data; data="$(_data_json "$cdnjson" "$created" "$fail" "$service" "$skipped_json")"

  if [[ "$DRY_RUN" == "1" ]]; then
    log ""
    log "[dry-run] 结束：以上均未执行。"
    if ((fail == 0)); then
      _emit 1 "OK" "planned" "$data"
      exit 0
    fi
    # 计划阶段就失败（挑不到端口等）→ 不许报 ok:true
    local dcode="INTERNAL"
    case "$first_rc" in
      2) dcode="INVALID_ARGUMENT" ;;
      3) dcode="UNSUPPORTED" ;;
      4) dcode="CONFLICT" ;;
      6) dcode="NEED_MANUAL" ;;
      *) dcode="INTERNAL" ;;
    esac
    ((first_rc != 0)) || first_rc=1
    log "结果: 有 $fail 个节点无法规划 → 退出码 $first_rc"
    _emit 0 "$dcode" "dry-run 计划失败: $fail 个节点无法规划" "$data"
    exit "$first_rc"
  fi

  if ((fail == 0)); then
    [[ "$JSON" != "1" ]] && _human_summary "$service" "$created" "$reused"
    _emit 1 "OK" "installed" "$data"
    exit 0
  fi

  local code="INTERNAL"
  case "$first_rc" in
    2) code="INVALID_ARGUMENT" ;;
    3) code="UNSUPPORTED" ;;
    4) code="CONFLICT" ;;
    6) code="NEED_MANUAL" ;;
    *) code="INTERNAL" ;;
  esac
  ((first_rc != 0)) || first_rc=1
  [[ "$JSON" != "1" ]] && _human_summary "$service" "$created" "$reused" "$fail"
  log "结果: 有 $fail 个节点未完成 → 退出码 $first_rc"
  _emit 0 "$code" "部分失败: $fail 个节点未完成" "$data"
  exit "$first_rc"
}

main "$@"

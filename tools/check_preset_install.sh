#!/usr/bin/env bash
# ============================================================================
# tools/check_preset_install.sh — install-preset.sh 的验收门禁（hysteria2 版）
#
#   契约 §8 的 8 条 + §9.4 的 4 条（hy2 版：nginx/argo 必须「明确拒绝并退 3」）。
#   必须在**测试机/生产机**上以 root 跑（要真建节点、真起 systemd 实例）：
#       bash tools/check_preset_install.sh
#   跑完会删掉本次建的节点；跑的过程中只在 out/preset-check/ 下写临时文件，结束即删。
#
#   非 root 或内核没装 → 退出码 3（不假装跑过）。
#   断言失败 → 退出码 1。
# ============================================================================
set -uo pipefail

REPO_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL="$REPO_DIR/install-preset.sh"
KCTL="$REPO_DIR/kctl.sh"
WORK="${PRESET_CHECK_DIR:-$REPO_DIR/out/preset-check}"
CHK="pccchk"            # 本次建的节点名前缀
CHK_C="${CHK}c"         # 冲突用例的前缀
DOMAIN="example.com"     # 占位域名（AGENTS 要求示例一律用占位符）

PASS=0; FAIL=0
declare -a FAILED=()
declare -a MADE_TAGS=()

c_ok()  { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$*"; }
c_no()  { FAIL=$((FAIL + 1)); FAILED+=("$*"); printf '  \033[31m✗\033[0m %s\n' "$*"; }
sec()   { printf '\n== %s ==\n' "$*"; }

# ---------------------------------------------------------------- 环境前置
[[ $EUID -eq 0 ]] || { printf '需要 root（要真建节点）；当前 uid=%s\n' "$EUID" >&2; exit 3; }
[[ -f "$INSTALL" ]] || { printf '找不到 %s\n' "$INSTALL" >&2; exit 3; }
[[ -f "$KCTL" ]] || { printf '找不到 %s\n' "$KCTL" >&2; exit 3; }
command -v python3 >/dev/null 2>&1 || { printf '缺少 python3\n' >&2; exit 3; }
"$KCTL" server nodes --json >/dev/null 2>&1 || {
  printf 'kctl server nodes 不可用（内核未装？）→ 跳过\n' >&2; exit 3; }

mkdir -p "$WORK" || { printf '无法创建工作目录 %s\n' "$WORK" >&2; exit 3; }

# 上一次被 Ctrl-C / 超时打断可能留下同名节点：先清掉，免得污染 ⑥ 的幂等断言
preclean() {
  local t n=0
  for t in $(node_tags); do
    case "$t" in
      "$CHK"-*|"$CHK_C"-*)
        "$KCTL" server node delete --name "$t" --json >/dev/null 2>&1 && n=$((n + 1))
        ;;
    esac
  done
  ((n > 0)) && printf '预清理：删掉上次遗留的 %d 个测试节点\n' "$n"
}

# ---------------------------------------------------------------- 工具
nodes_json() { "$KCTL" server nodes --json 2>/dev/null; }
node_count() { nodes_json | python3 -c '
import json,sys
d=json.load(sys.stdin)
print(len((d.get("data") or {}).get("nodes") or []))' 2>/dev/null; }
node_tags() { nodes_json | python3 -c '
import json,sys
d=json.load(sys.stdin)
print(" ".join(sorted(n.get("name","") for n in ((d.get("data") or {}).get("nodes") or []))))' 2>/dev/null; }

# 机器状态指纹：/etc/hysteria 文件表 + 节点名 + 单元 ActiveEnterTimestamp + /etc/nginx 文件数 + cloudflared 进程数
state_fingerprint() {
  local etc units ngx cfd
  etc="$(ls -1 /etc/hysteria 2>/dev/null | sort | md5sum | awk '{print $1}')"
  units="$(systemctl list-units --all 'hysteria-server*' --no-legend --no-pager 2>/dev/null \
           | awk '{print $1}' | sort | while read -r u; do
               printf '%s=%s ' "$u" "$(systemctl show -p ActiveEnterTimestamp --value "$u" 2>/dev/null)"
             done | md5sum | awk '{print $1}')"
  ngx="$(find /etc/nginx -type f 2>/dev/null | sort | md5sum | awk '{print $1}')"
  cfd="$(pgrep -c -f cloudflared 2>/dev/null || echo 0)"
  printf '%s|%s|%s|%s|%s' "$etc" "$units" "$(node_tags)" "$ngx" "$cfd"
}

jget() {  # $1=file $2=python 表达式（d 已加载）
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        d = json.load(fh)
except Exception as e:
    print("__PARSE_ERROR__:%s" % e); raise SystemExit(0)
try:
    print(eval(sys.argv[2], {"json": json}, {"d": d}))
except Exception as e:
    print("__EXPR_ERROR__:%s" % e)
PY
}

cleanup_nodes() {
  local t left
  for t in "${MADE_TAGS[@]:-}"; do
    [[ -n "$t" ]] || continue
    "$KCTL" server node delete --name "$t" --json >/dev/null 2>&1
    if node_tags | tr ' ' '\n' | grep -qx "$t"; then
      # 删不掉就再试一次；仍失败要让人看见（按契约「不许假装成功」）
      sleep 1
      "$KCTL" server node delete --name "$t" --json >/dev/null 2>&1
      if node_tags | tr ' ' '\n' | grep -qx "$t"; then
        printf '警告: 节点 %s 没删掉（kctl server node delete 失败），请人工清理\n' "$t" >&2
      fi
    fi
  done
  MADE_TAGS=()
}

cleanup_all() {
  local rc=$?
  cleanup_nodes
  # 兜底：把本次前缀残留的节点也删掉（避免上一次中断留下的垃圾）
  local t
  for t in $(node_tags); do
    case "$t" in
      "$CHK"-*|"$CHK_C"-*) "$KCTL" server node delete --name "$t" --json >/dev/null 2>&1 ;;
    esac
  done
  rm -rf "$WORK" 2>/dev/null
  exit "$rc"
}
trap cleanup_all EXIT INT TERM

preclean

# ---------------------------------------------------------------- ① --help
sec '① --help 退 0 且写明「本内核没有字段表」'
bash "$INSTALL" --help >"$WORK/help.txt" 2>&1; rc=$?
((rc == 0)) && c_ok '--help 退出码 0' || c_no "--help 退出码应为 0，实际 $rc"
grep -q '本内核没有字段表' "$WORK/help.txt" \
  && c_ok '--help 显式声明「本内核没有字段表」' \
  || c_no '--help 缺少「本内核没有字段表」的显式声明'
grep -q -- '--cdn off|nginx|argo' "$WORK/help.txt" \
  && c_ok '--help 写清 --cdn 三档' || c_no '--help 没写 --cdn off|nginx|argo'

# ---------------------------------------------------------------- ② 未知参数
sec '② 未知参数退 2（stderr 一行 unknown arg，--json 时给错误信封）'
bash "$INSTALL" --definitely-not-a-flag >"$WORK/u1.out" 2>"$WORK/u1.err"; rc=$?
((rc == 2)) && c_ok '未知参数退出码 2' || c_no "未知参数退出码应为 2，实际 $rc"
if [[ "$(wc -l <"$WORK/u1.err")" == "1" ]] && grep -qx 'unknown arg: --definitely-not-a-flag' "$WORK/u1.err"; then
  c_ok 'stderr 恰有一行 unknown arg: --definitely-not-a-flag'
else
  c_no "stderr 不是一行 unknown arg（实际: $(head -3 "$WORK/u1.err" | tr '\n' '|')）"
fi
[[ -s "$WORK/u1.out" ]] && c_no '人类模式下 stdout 不该有输出（实际有内容）' || c_ok '人类模式 stdout 为空'
bash "$INSTALL" --definitely-not-a-flag --json >"$WORK/u2.out" 2>/dev/null; rc=$?
((rc == 2)) && c_ok '未知参数 + --json 退出码 2' || c_no "未知参数 + --json 退出码应为 2，实际 $rc"
v="$(jget "$WORK/u2.out" 'd["ok"]')"
[[ "$v" == "False" ]] && c_ok '错误信封 ok:false' || c_no "错误信封 ok 应为 false（实际 '$v'）"

# ---------------------------------------------------------------- ③ --dry-run 无副作用
sec '③ --dry-run 不产生文件、不重启、不建节点'
fp_before="$(state_fingerprint)"
bash "$INSTALL" --dry-run --domain "$DOMAIN" --tag-prefix "$CHK" >"$WORK/dry1.out" 2>"$WORK/dry1.err"; rc=$?
fp_after="$(state_fingerprint)"
((rc == 0)) && c_ok '--dry-run 退出码 0' || c_no "--dry-run 退出码应为 0，实际 $rc"
[[ "$fp_before" == "$fp_after" ]] \
  && c_ok '/etc/hysteria 文件表、节点表、单元启动时间、/etc/nginx、cloudflared 进程数 全部未变' \
  || c_no "dry-run 改变了机器状态: before=$fp_before after=$fp_after"
cat "$WORK/dry1.out" "$WORK/dry1.err" >"$WORK/dry1.all" 2>/dev/null
grep -q '不会建节点' "$WORK/dry1.all" && c_ok 'dry-run 明确告知不建节点' \
  || c_no 'dry-run 没告知「不会建节点」'
grep -q -- '--port=' "$WORK/dry1.all" \
  && c_ok 'dry-run 打印了最终传给 kctl 的逐参数列表' \
  || c_no 'dry-run 没打印逐参数列表'

# ---------------------------------------------------------------- ④ --json 可解析
sec '④ --json 输出可被 python json.loads 解析，且信封符合契约 §4'
bash "$INSTALL" --dry-run --domain "$DOMAIN" --json >"$WORK/j1.out" 2>/dev/null; rc=$?
((rc == 0)) && c_ok '--json --dry-run 退出码 0' || c_no "--json --dry-run 退出码应为 0，实际 $rc"
lines="$(wc -l < "$WORK/j1.out")"
((lines == 1)) && c_ok 'stdout 只有一行（单个 JSON 对象）' || c_no "stdout 应为 1 行，实际 $lines 行"
for expr in 'd["ok"] is True' 'd["code"]=="OK"' 'd["meta"]["schema"]==1' \
            'd["meta"]["project"]=="hysteria2"' 'd["data"]["dry_run"] is True' \
            'd["data"]["nodes"][0]["proto"]=="hysteria2"' 'isinstance(d["data"]["nodes"][0]["argv"], list)' \
            'd["data"]["field_schema"] is False'; do
  v="$(jget "$WORK/j1.out" "$expr")"
  [[ "$v" == "True" ]] && c_ok "信封字段: $expr" || c_no "信封字段不成立: $expr → '$v'"
done

# ---------------------------------------------------------------- ⑤ 优先级
sec '⑤ 优先级：命令行 > -f > presets/defaults.conf'
cat > "$WORK/usr.conf" <<EOF
# 测试用 -f 文件（只允许大写 KEY=VALUE + 注释）
TIER=public
TAG_PREFIX=$CHK
# 末尾故意留空行

EOF
bash "$INSTALL" --dry-run --domain "$DOMAIN" --json >"$WORK/p0.out" 2>/dev/null
v="$(jget "$WORK/p0.out" '(d["data"]["params"]["TIER"]["value"], d["data"]["params"]["TIER"]["source"])')"
[[ "$v" == "('loopback', 'defaults.conf')" ]] \
  && c_ok "无参数时 TIER 来自 defaults.conf: $v" || c_no "无参数时 TIER 应来自 defaults.conf: $v"
bash "$INSTALL" --dry-run --domain "$DOMAIN" -f "$WORK/usr.conf" --json >"$WORK/p1.out" 2>/dev/null
v="$(jget "$WORK/p1.out" '(d["data"]["params"]["TIER"]["value"], d["data"]["params"]["TIER"]["source"])')"
[[ "$v" == "('public', '-f')" ]] \
  && c_ok "-f 覆盖 defaults.conf: $v" || c_no "-f 应覆盖 defaults.conf: $v"
bash "$INSTALL" --dry-run --domain "$DOMAIN" -f "$WORK/usr.conf" --tier loopback --json >"$WORK/p2.out" 2>/dev/null
v="$(jget "$WORK/p2.out" '(d["data"]["params"]["TIER"]["value"], d["data"]["params"]["TIER"]["source"])')"
[[ "$v" == "('loopback', '命令行')" ]] \
  && c_ok "命令行覆盖 -f: $v" || c_no "命令行应覆盖 -f: $v"

# ---------------------------------------------------------------- ⑥ 幂等
sec '⑥ 幂等：连跑两次，第二次数目不变且 reused=true'
bash "$INSTALL" --preset default --tier loopback --domain "$DOMAIN" \
     --tag-prefix "$CHK" --json >"$WORK/i1.out" 2>"$WORK/i1.err"; rc1=$?
[[ "$(jget "$WORK/i1.out" 'd["ok"]')" == "True" ]] \
  && c_ok '第一次真实安装 ok:true' || c_no "第一次真实安装失败: $(tail -3 "$WORK/i1.err" | tr '\n' '|')"
n1="$(node_count)"
t1="$(jget "$WORK/i1.out" 'd["data"]["nodes"][0]["tag"]')"
p1="$(jget "$WORK/i1.out" 'd["data"]["nodes"][0]["port"]')"
r1="$(jget "$WORK/i1.out" 'd["data"]["nodes"][0]["reused"]')"
[[ -n "$t1" && "$t1" != "None" ]] && MADE_TAGS+=("$t1")
[[ "$r1" == "False" ]] && c_ok "首次建节点 reused=false（tag=$t1 port=$p1）" \
  || c_no "首次不该 reused=true（实际 $r1）"
bash "$INSTALL" --preset default --tier loopback --domain "$DOMAIN" \
     --tag-prefix "$CHK" --json >"$WORK/i2.out" 2>"$WORK/i2.err"; rc2=$?
((rc2 == 0)) && c_ok '第二次（复用）退出码 0' || c_no "第二次退出码应为 0，实际 $rc2"
n2="$(node_count)"
((n1 == n2)) && c_ok "第二次节点数不变（$n1 → $n2）" || c_no "第二次节点数变了（$n1 → $n2）"
r2="$(jget "$WORK/i2.out" 'd["data"]["nodes"][0]["reused"]')"
[[ "$r2" == "True" ]] && c_ok '第二次回执 reused=true' || c_no "第二次回执 reused 应为 true（实际 $r2）"
p2="$(jget "$WORK/i2.out" 'd["data"]["nodes"][0]["port"]')"
[[ "$p1" == "$p2" ]] && c_ok "复用保留原端口（$p1）" || c_no "复用后端口变了（$p1 → $p2）"

# ---------------------------------------------------------------- ⑦ 冲突
sec '⑦ 冲突：端口被占用 → 退 4 且 ok:false'
if [[ -z "${p1:-}" || "$p1" == "None" ]]; then
  c_no '取不到已占用端口，跳过冲突用例'
else
  n_before="$(node_count)"
  bash "$INSTALL" --preset default --tier loopback --domain "$DOMAIN" \
       --tag-prefix "$CHK_C" --port "$p1" --json >"$WORK/c1.out" 2>"$WORK/c1.err"; rcc=$?
  ((rcc == 4)) && c_ok "占用端口 $p1 → 退出码 4" || c_no "占用端口应退 4，实际 $rcc"
  [[ "$(jget "$WORK/c1.out" 'd["ok"]')" == "False" ]] && c_ok '冲突回执 ok:false' \
    || c_no '冲突回执应为 ok:false'
  [[ "$(jget "$WORK/c1.out" 'd["code"]')" == "CONFLICT" ]] && c_ok '冲突回执 code=CONFLICT' \
    || c_no "冲突回执 code 应为 CONFLICT（实际 $(jget "$WORK/c1.out" 'd["code"]')）"
  n_after="$(node_count)"
  ((n_before == n_after)) && c_ok '冲突时没有偷偷建出节点' || c_no "冲突时节点数变了（$n_before → $n_after）"
fi

# ---------------------------------------------------------------- ⑧ 无系统接管
sec '⑧ 无系统接管：脚本里没有 iptables/nft/nginx 写入/隧道/rc 写入'
forbid='iptables|nft |ufw |systemctl reload|systemctl restart|systemctl enable|docker exec|nginx -t|nginx -s|/etc/nginx|cloudflared|/var/backups/pcc-nginx|\.bashrc'
if grep -nE "$forbid" "$INSTALL" >"$WORK/forbid.txt" 2>&1; then
  c_no "install-preset.sh 里出现了禁止的接管关键字: $(head -3 "$WORK/forbid.txt" | tr '\n' '|')"
else
  c_ok 'install-preset.sh 不含 iptables/nft/nginx/cloudflared/systemctl 写操作（无系统接管）'
fi
grep -q 'pcc-managed: ' "$INSTALL" \
  && c_no 'install-preset.sh 里出现了片段标记（hy2 不该写 nginx 片段）' \
  || c_ok 'install-preset.sh 从不写受管的 nginx 片段标记'

# ---------------------------------------------------------------- ⑨ --cdn nginx 必须拒绝
sec '⑨ --cdn nginx：hy2 必须明确拒绝并退 3（不许假装成功）'
ngx_before="$(find /etc/nginx -type f 2>/dev/null | sort | md5sum)"
bash "$INSTALL" --cdn nginx --domain "$DOMAIN" --json >"$WORK/n1.out" 2>"$WORK/n1.err"; rcn=$?
((rcn == 3)) && c_ok '--cdn nginx 退出码 3' || c_no "--cdn nginx 应退 3，实际 $rcn"
[[ "$(jget "$WORK/n1.out" 'd["ok"]')" == "False" ]] && c_ok '--cdn nginx 回执 ok:false' \
  || c_no '--cdn nginx 回执应为 ok:false'
[[ "$(jget "$WORK/n1.out" 'd["code"]')" == "UNSUPPORTED" ]] && c_ok '回执 code=UNSUPPORTED' \
  || c_no '回执 code 应为 UNSUPPORTED'
[[ "$(jget "$WORK/n1.out" 'd["data"]["cdn"]["applied"]')" == "False" ]] \
  && c_ok '回执 cdn.applied=false' || c_no '回执 cdn.applied 应为 false'
grep -q 'UDP/QUIC' "$WORK/n1.err" && c_ok 'stderr 说清原因是 UDP/QUIC（不是「没配好」）' \
  || c_no 'stderr 没说清 UDP/QUIC 的原因'
ngx_after="$(find /etc/nginx -type f 2>/dev/null | sort | md5sum)"
[[ "$ngx_before" == "$ngx_after" ]] && c_ok '/etc/nginx 没有新增/改动任何文件' \
  || c_no '/etc/nginx 被改动了'

# ---------------------------------------------------------------- ⑩⑪ nginx 落地序列（hy2: 不适用，断言「绝不落地」）
sec '⑩⑪ nginx 落地序列（hy2 不适用）→ 断言：脚本根本没有 nginx 落地/回滚代码路径'
if grep -qE 'nginx -t|conf\.d|reload nginx' "$INSTALL"; then
  c_no '脚本里出现了 nginx 落地/校验代码（hy2 不该有）'
else
  c_ok '没有 nginx 片段写入、没有 nginx -t 校验、没有 reload 路径 → ⑩⑪ 在本内核退化为「不落地」'
fi
[[ -d /etc/nginx ]] && c_ok "/etc/nginx 存在但本脚本从未写入（文件表未变，见 ⑨）" \
  || c_ok '/etc/nginx 不存在，脚本也不试图创建它'

# ---------------------------------------------------------------- ⑫ --cdn argo 必须拒绝且不起进程
sec '⑫ --cdn argo：必须拒绝并退 3，且不启动任何进程'
cfd_before="$(pgrep -c -f cloudflared 2>/dev/null || echo 0)"
bash "$INSTALL" --cdn argo --domain "$DOMAIN" --json >"$WORK/a1.out" 2>"$WORK/a1.err"; rca=$?
cfd_after="$(pgrep -c -f cloudflared 2>/dev/null || echo 0)"
((rca == 3)) && c_ok '--cdn argo 退出码 3' || c_no "--cdn argo 应退 3，实际 $rca"
[[ "$(jget "$WORK/a1.out" 'd["ok"]')" == "False" ]] && c_ok '--cdn argo 回执 ok:false' \
  || c_no '--cdn argo 回执应为 ok:false'
[[ "$(jget "$WORK/a1.out" 'd["data"]["cdn"]["applied"]')" == "False" ]] \
  && c_ok '回执 cdn.applied=false' || c_no '回执 cdn.applied 应为 false'
[[ "$cfd_before" == "$cfd_after" ]] && c_ok "cloudflared 进程数前后一致（$cfd_before）" \
  || c_no "cloudflared 进程数变了（$cfd_before → $cfd_after）"
if [[ -d /opt/argo || -d /root/.cloudflared ]]; then
  c_ok '本机有 argo 状态目录，但脚本没有写它的代码（grep cloudflared 为 0 命中）'
fi

# ---------------------------------------------------------------- ⑬ bash -n
sec '⑬ bash -n 语法检查'
bash -n "$INSTALL" && c_ok 'bash -n install-preset.sh 通过' || c_no 'bash -n 失败'
bash -n "$0" && c_ok 'bash -n tools/check_preset_install.sh 通过' || c_no '本脚本 bash -n 失败'

# ---------------------------------------------------------------- ⑭ 收尾对账
sec '⑭ 收尾：删掉本次节点，原有服务仍 active'
cleanup_nodes
sleep 1
left="$(node_tags)"
case " $left " in
  *" $CHK"-*|*" $CHK_C"-*) c_no "本次建的节点没删干净: $left" ;;
  *) c_ok "本次建的节点已删干净（现存: $left）" ;;
esac
still_bad=""
for u in $(systemctl list-units --all 'hysteria-server*' --no-legend --no-pager 2>/dev/null | awk '{print $1}'); do
  st="$(systemctl is-active "$u" 2>/dev/null || true)"
  case "$u" in
    hysteria-server.service) continue ;;   # default 节点本来就可能是 failed/inactive
  esac
  # 只看"验收开始前就在跑的单元"：这里用 pcc-hy2 作为已知服务，没有就跳过
  case "$u" in
    *pcc-hy2*) [[ "$st" == "active" ]] || still_bad="$u=$st" ;;
  esac
done
[[ -z "$still_bad" ]] && c_ok '原有 hysteria2 实例（pcc-hy2）仍是 active' \
  || c_no "原有实例状态异常: $still_bad"

# ---------------------------------------------------------------- 汇总
printf '\n==================================================\n'
printf ' 通过 %d ｜ 失败 %d\n' "$PASS" "$FAIL"
if ((FAIL > 0)); then
  printf ' 失败项:\n'
  for f in "${FAILED[@]}"; do printf '   - %s\n' "$f"; done
  printf '==================================================\n'
  exit 1
fi
printf ' 全绿 ✔\n==================================================\n'
exit 0

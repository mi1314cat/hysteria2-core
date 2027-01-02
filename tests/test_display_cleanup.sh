#!/usr/bin/env bash
# 显示层清仓回归 (2.5.3): 剥成对引号/中文列宽/人话状态/中文标签/JSON 无色
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-disp.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc/hysteria"; INSTALL_DIR="$TMP/root/catmi/hy2"; NODES_OUT_DIR="$TMP/nodes"
CLIENT_DIR="$TMP/client"; CLIENT_NODE_DIR="$CLIENT_DIR/nodes"
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$NODES_OUT_DIR" "$CLIENT_NODE_DIR"

# gecko 节点, 各字段带 YAML 引号
cat > "$HY2_ETC/gnode.yaml" <<'EOF'
listen: ":23401"
tls:
  cert: "/tmp/c.crt"
auth:
  type: password
  password: "testpw"
obfs:
  type: "gecko"
  gecko:
    password: "testobfs"
bandwidth:
  up: "100 mbps"
  down: "200 mbps"
  ignoreClientBandwidth: false
ech:
  keyPath: "/tmp/ech.pem"
masquerade:
  type: proxy
  proxy:
    url: "https://example.com"
EOF
[[ "$(node_get "$HY2_ETC/gnode.yaml" bw_down)" == "200 mbps" ]] && ok "bw_down 剥引号" || bad "bw_down ($(node_get "$HY2_ETC/gnode.yaml" bw_down))"
[[ "$(node_get "$HY2_ETC/gnode.yaml" bw_up)" == "100 mbps" ]] && ok "bw_up 剥引号" || bad "bw_up"
[[ "$(node_get "$HY2_ETC/gnode.yaml" obfs_type)" == "gecko" ]] && ok "obfs_type 剥引号" || bad "obfs_type"
[[ "$(node_get "$HY2_ETC/gnode.yaml" obfs_pw)" == "testobfs" ]] && ok "obfs_pw 剥引号" || bad "obfs_pw"
[[ "$(node_get "$HY2_ETC/gnode.yaml" ech_key)" == "/tmp/ech.pem" ]] && ok "ech_key 剥引号" || bad "ech_key"
[[ "$(node_get "$HY2_ETC/gnode.yaml" auth)" == "testpw" ]] && ok "auth 剥引号" || bad "auth"
# 只剥成对: 内部引号不动
[[ "$(hy2_unquote '"a"b')" == '"a"b' ]] && ok "不成对不剥" || bad "不成对不剥"
[[ "$(hy2_unquote "'x'")" == "x" ]] && ok "单引号成对剥" || bad "单引号成对剥"
# 中文列宽: 出口(4列)+6空格=10
[[ "$(hy2_pad "出口" 10)" == "出口      " ]] && ok "中文列宽补齐" || bad "中文列宽补齐"
[[ "$(hy2_pad "WARP" 10)" == "WARP      " ]] && ok "英文列宽补齐" || bad "英文列宽补齐"
[[ -n "${CYAN:-}" ]] && ok "CYAN 已定义" || bad "CYAN 已定义"
[[ "$(hy2_onoff false)" == "关" && "$(hy2_onoff true)" == "开" ]] && ok "开/关人话" || bad "开/关人话"

# 真渲染节点表: gecko 不误报无, 无引号, 出口列对齐
out=$(node_list 2>&1)
[[ "$out" == *"gecko / example.com"* ]] && ok "节点表 gecko 显示" || bad "节点表 gecko 显示"
[[ "$out" != *'"gecko"'* && "$out" != *'":23401"'* ]] && ok "节点表无引号" || bad "节点表无引号"
echo "$out" | sed 's/\x1b\[[0-9]*m//g'

# 客户端列表/选择: gecko + srv 剥引号 + 0返回/输错重问
cat > "$CLIENT_NODE_DIR/cnode.yaml" <<'EOF'
server: "198.51.100.10:23401"
tls:
  sni: "example.com"
obfs:
  type: "gecko"
bandwidth:
  up: "45 mbps"
  down: "150 mbps"
EOF
cp "$CLIENT_NODE_DIR/cnode.yaml" "$CLIENT_DIR/current.yaml"
out=$(client_node_list 2>&1)
[[ "$out" == *"gecko"* && "$out" != *"混淆: 无"* ]] && ok "客户端列表 gecko 不误报无" || bad "客户端列表 gecko"
[[ "$out" != *'"198.51.100.10'* ]] && ok "客户端列表 srv 无引号" || bad "客户端列表 srv 无引号"
echo "$out" | sed 's/\x1b\[[0-9]*m//g'
pick=$(printf '9\n1\n' | client_node_pick 2>"$TMP/pick.err"); perr=$(cat "$TMP/pick.err")
[[ "$pick" == "cnode" ]] && ok "客户端选择输错重问后选中" || bad "客户端选择输错重问 ($pick)"
[[ "$perr" == *"0) 返回"* ]] && ok "客户端选择有 0 返回" || bad "客户端选择有 0 返回"
printf '0\n' | client_node_pick >/dev/null 2>&1; [[ $? -eq 2 ]] && ok "客户端选择 0 取消" || bad "客户端选择 0 取消"

# 中文标签
[[ "$(print_ok x)" == *"[成功]"* && "$(print_info x)" == *"[提示]"* && "$(print_warning x)" == *"[警告]"* && "$(print_error x)" == *"[错误]"* ]] \
  && ok "print 中文标签" || bad "print 中文标签"
grep -q '逐个启动并确认运行中' "$PANEL" && grep -q '逐个停止并确认已停止' "$PANEL" \
  && ok "批量启停人话" || bad "批量启停人话"
grep -q 'echo "✓  客户端进程' "$PANEL" && ! grep -q 'echo "PASS  ' "$PANEL" \
  && ok "健康检查 ✓/✗" || bad "健康检查 ✓/✗"
# install 全中文进度 (抽查英文残留)
! grep -qE 'print_(info|warn|error) "(panel|downloading|download|install|kernel|shortcut|must)' "$HERE/../install.sh" \
  && ok "install 进度中文" || bad "install 进度中文"
# JSON 无颜色
bash "$PANEL" --json capabilities >"$TMP/j.out" 2>"$TMP/j.err"
if grep -q $'\033' "$TMP/j.out" || grep -q $'\033' "$TMP/j.err"; then bad "JSON 无颜色"; else ok "JSON 无颜色"; fi

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

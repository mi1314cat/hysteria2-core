#!/usr/bin/env bash
# 创建流程省问回归 (2027-01-02 陈平):
# 1) 伪装域名与 SNI/证书域名合并只问一次: 真证书不问伪装, 自签只问一个域名
# 2) 生成客户端必须问地址 (IPv4/IPv6/域名/自定义), 存节点导出沿用
# 隔离假数据, 不动现网。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-askmerge.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3')"; }
hasnt() { [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1 (不该有 '$3')"; }

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc/hysteria"
INSTALL_DIR="$TMP/root/catmi/hy2"
NODES_OUT_DIR="$TMP/nodes"
HY2_ROOT="$TMP"
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$NODES_OUT_DIR"

# 造一张真证书形态的自签 (extract 域名用; trusted 判定靠 cert_is_trusted, 这里
# 只测 ask_cert 手动路径把 MASQ 跟随证书域名, 不问伪装)
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$HY2_ETC/k.key" -out "$HY2_ETC/c.crt" \
    -subj "/CN=node.example.com" -addext "subjectAltName=DNS:node.example.com" \
    -days 365 >/dev/null 2>&1

# --- 1a) 手动真证书: 只输方案3+两路径, 不出现伪装域名提问 ---
out=$(printf '3\n%s\n%s\n' "$HY2_ETC/c.crt" "$HY2_ETC/k.key" | { ask_cert; echo "rc=$? masq=$MASQ_DOMAIN cert=$CERT_DOMAIN"; } 2>&1)
has "真证书 MASQ 跟随证书域名" "$out" "masq=node.example.com cert=node.example.com"
hasnt "真证书不问伪装域名" "$out" "选择伪装域名"
hasnt "真证书不问共用域名" "$out" "SNI 与伪装共用)"

# --- 1b) 自签: 方案回车 + 域名回车随机, 只问一次域名 ---
out=$(printf '\n\n' | { ask_cert; echo "rc=$? masq=$MASQ_DOMAIN cert=$CERT_DOMAIN"; } 2>&1)
has "自签问共用域名" "$out" "选择域名 (SNI 与伪装共用)"
n_ask=$(printf '%s' "$out" | grep -c "选择域名 (SNI 与伪装共用)")
[[ "$n_ask" == "1" ]] && ok "自签域名只问一次" || bad "自签域名只问一次 (问了 $n_ask 次)"
masq_v=$(printf '%s' "$out" | sed -n 's/.*masq=\([^ ]*\) cert=\([^ ]*\).*/\1/p')
cert_v=$(printf '%s' "$out" | sed -n 's/.*masq=\([^ ]*\) cert=\([^ ]*\).*/\2/p')
[[ -n "$masq_v" && "$masq_v" == "$cert_v" ]] && ok "自签 SNI=伪装同域名" || bad "自签 SNI=伪装同域名 ($masq_v/$cert_v)"

# --- 1c) 自签选自定义域名 ---
out=$(printf '1\n5\nmy.example.org\n' | { ask_cert; echo "rc=$? masq=$MASQ_DOMAIN"; } 2>&1)
has "自签自定义域名" "$out" "masq=my.example.org"

# --- 2a) 地址选择: 注入实测 v4/v6, 表格列出, 回车默认 v4 ---
export HY2_EXPORT_IPV4="198.51.100.10" HY2_EXPORT_IPV6="2001:db8::10" HY2_EXPORT_NO_PROBE=1
out=$(printf '\n' | { ask_client_host "node.example.com"; echo "rc=$? host=$CLIENT_HOST"; } 2>&1)
has "地址表含 IPv4" "$out" "198.51.100.10"
has "地址表含 IPv6" "$out" "2001:db8::10"
has "地址表含域名" "$out" "node.example.com"
has "回车默认 IPv4" "$out" "host=198.51.100.10"

# --- 2b) 选 IPv6 ---
out=$(printf '2\n' | { ask_client_host "node.example.com"; echo "host=$CLIENT_HOST"; } 2>&1)
has "选 IPv6" "$out" "host=2001:db8::10"

# --- 2c) 无 v4 时默认 v6, 无证书域名时不列域名 ---
out=$(HY2_EXPORT_IPV4="" HY2_EXPORT_HOST="" NODE_PUBLIC_IP="" bash -c '
    source "'"$TMP"'/panel-fns.sh"
    HY2_EXPORT_IPV6="2001:db8::10" HY2_EXPORT_NO_PROBE=1
    printf "\n" | { ask_client_host ""; echo "host=$CLIENT_HOST"; }
' 2>&1)
has "无v4默认v6" "$out" "host=2001:db8::10"
hasnt "无真证书不列域名行" "$out" "真证书域名"

# --- 2d) 地址落盘与导出沿用 (IPv6: mihomo 裸引号 / URI 带 []) ---
mkdir -p "$NODES_OUT_DIR/v6node"
cat > "$HY2_ETC/v6node.yaml" <<EOF
listen: :19525
tls:
  cert: $HY2_ETC/c.crt
  key: $HY2_ETC/k.key
auth:
  type: password
  password: testpass123
masquerade:
  type: proxy
  proxy:
    url: https://node.example.com
EOF
node_save_client_host v6node "2001:db8::10"
[[ "$(node_saved_client_host v6node)" == "2001:db8::10" ]] && ok "地址落盘读回" || bad "地址落盘读回"
HY2_SKIP_FLAG=1 node_export_client v6node >/dev/null 2>&1
has "mihomo IPv6 裸引号" "$(cat "$NODES_OUT_DIR/v6node/mihomo.yaml")" 'server: "2001:db8::10"'
has "分享链接 IPv6 带括号" "$(cat "$NODES_OUT_DIR/v6node/share.txt")" "@[2001:db8::10]:19525"
has "原生配置 IPv6 带括号" "$(cat "$NODES_OUT_DIR/v6node/client.yaml")" "server: [2001:db8::10]:19525"
out=$(print_node_delivery v6node 2>&1)
has "交付页显示客户端地址" "$out" "客户端地址"

# --- 2e) 老节点无记录: saved 为空走原逻辑 ---
[[ -z "$(node_saved_client_host nosuchnode)" ]] && ok "老节点无记录为空" || bad "老节点无记录为空"

echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))

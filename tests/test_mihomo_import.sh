#!/usr/bin/env bash
# HY2→Mihomo(M内核)导入 (2027-01-01 陈平实测): M 客户端「添加节点」
# 直粘 hysteria2:// 不认, 只吃 proxies: YAML。导出须单独产出可整段
# 粘贴的 mihomo.yaml (proxies+proxy-groups), 完成页直接打印, CLI 带正文。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-mihomo.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc"; INSTALL_DIR="$TMP/install"; NODES_OUT_DIR="$TMP/nodes"
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$NODES_OUT_DIR"
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$TMP/k.key" -out "$TMP/c.crt" \
  -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
cat > "$HY2_ETC/mnode.yaml" <<EOF
listen: :18914
tls:
  cert: $TMP/c.crt
  key: $TMP/k.key
auth:
  type: password
  password: testpass123
bandwidth:
  up: 150 mbps
  down: 45 mbps
obfs:
  type: gecko
  gecko:
    password: obfspass456
masquerade:
  type: proxy
  proxy:
    url: https://example.com
EOF
NODE_PUBLIC_IP=198.51.100.10
HY2_SKIP_FLAG=1
out=$(node_export_client mnode 2>&1)
[[ -f "$NODES_OUT_DIR/mnode/mihomo.yaml" ]] && ok "产出独立 mihomo.yaml" || bad "产出独立 mihomo.yaml"
python3 - "$NODES_OUT_DIR/mnode/mihomo.yaml" <<'PY' && ok "mihomo.yaml 字段完整可解析" || bad "mihomo.yaml 字段完整可解析"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
p = d["proxies"][0]
assert p["name"] == "mnode" and p["server"] == "198.51.100.10" and p["port"] == 18914
assert p["type"] == "hysteria2" and p["sni"] == "example.com"
assert p["password"] == "testpass123" and p["skip-cert-verify"] is True
assert len(p["fingerprint"]) == 64
assert p["obfs"] == "gecko" and p["obfs-password"] == "obfspass456"
assert p["up"] == "45 Mbps" and p["down"] == "150 Mbps"  # server up/down 对偶
assert p["alpn"] == ["h3"]
g = d["proxy-groups"][0]
assert g["name"] == "节点选择" and g["type"] == "select" and g["proxies"] == ["mnode"]
PY
[[ "$out" == *"Mihomo(M内核)客户端"* && "$out" == *"proxy-groups:"* ]] \
  && ok "完成页直接打印 Mihomo 粘贴段" || bad "完成页直接打印 Mihomo 粘贴段"
src=$(cat "$PANEL")
[[ "$src" == *'mihomo_config'* ]] && ok "CLI 回执带 mihomo_config" || bad "CLI 回执带 mihomo_config"
[[ "$src" != *'name: HY2-x'* ]] && ok "节点名不再写死 HY2-x" || bad "节点名不再写死 HY2-x"
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

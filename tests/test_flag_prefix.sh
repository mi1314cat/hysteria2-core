#!/usr/bin/env bash
# 节点显示名国家旗帜前缀 (2027-01-01 陈平, 对齐 SB/X)
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-flag.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "[ OK ] $*"; }; bad(){ FAIL=$((FAIL+1)); echo "[FAIL] $*"; }
sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc"; INSTALL_DIR="$TMP/install"; NODES_OUT_DIR="$TMP/nodes"
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$NODES_OUT_DIR"
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$TMP/k.key" -out "$TMP/c.crt" \
  -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
cat > "$HY2_ETC/fnode.yaml" <<EOF
listen: :18915
tls:
  cert: $TMP/c.crt
  key: $TMP/k.key
auth:
  type: password
  password: <redacted>
masquerade:
  type: proxy
  proxy:
    url: https://example.com
EOF
NODE_PUBLIC_IP=198.51.100.10
export HY2_FLAG_EMOJI="🇯🇵"; node_export_client fnode
grep -q "name: 🇯🇵 fnode" "$NODES_OUT_DIR/fnode/mihomo.yaml" && ok "mihomo name 带旗帜" || bad "mihomo name 带旗帜"
grep -q -- "- 🇯🇵 fnode" "$NODES_OUT_DIR/fnode/mihomo.yaml" && ok "proxy-groups 引用带旗帜名" || bad "proxy-groups 引用"
grep -q "%F0%9F%87%AF%F0%9F%87%B5%20fnode" "$NODES_OUT_DIR/fnode/share.txt" && ok "分享链接 fragment 带旗帜" || bad "分享链接 fragment"
# 缓存: 写缓存后无 env 也读缓存
unset HY2_FLAG_EMOJI; mkdir -p "$INSTALL_DIR/share-state"; printf '🇺🇸' > "$INSTALL_DIR/share-state/flag"
[[ "$(hy2_display_name abc)" == "🇺🇸 abc" ]] && ok "缓存旗帜复用" || bad "缓存旗帜复用"
[[ "$(HY2_SKIP_FLAG=1 hy2_display_name abc)" == "abc" ]] && ok "跳过开关不加" || bad "跳过开关"
[[ "$(HY2_FLAG_EMOJI='🇯🇵' hy2_display_name '🇺🇸 abc')" == "🇺🇸 abc" ]] && ok "已有旗帜不重复" || bad "已有旗帜不重复"
echo "PASS=$PASS FAIL=$FAIL"; [[ $FAIL -eq 0 ]]

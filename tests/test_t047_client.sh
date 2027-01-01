#!/usr/bin/env bash
# T-047 回归: 客户端默认 listen 不选 docker 网桥 / 导出 URI 补 pin
# 手法: 伪根 + 假 ip/hostname 模拟网桥环境, 只 source 面板函数。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
PANEL="$REPO/hy2-panel-b.sh"
[[ "${EUID:-$(id -u)}" -ne 0 ]] && { echo "[SKIP] 需要 root"; exit 0; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-t047.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
eq()  { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (want=$3 got=$2)"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3': $2)"; }
hasnt(){ [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1 (不该有 '$3')"; }

export HY2_ROOT="$TMP/root"
ETC="$HY2_ROOT/etc/hysteria"
INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"
mkdir -p "$ETC" "$INSTALL_DIR" "$TMP/bin" "$TMP/out"
ln -s "$REPO/hy2-panel-b.sh" "$INSTALL_DIR/hy2-panel-b.sh"
ln -s "$REPO/hy2-panel-b.sh" "$INSTALL_DIR/hy2-panel-b.sh"
ln -s "$REPO/src" "$INSTALL_DIR/src"
export INSTALL_DIR HY2_ETC="$ETC" HY2_SERVICE_USER=root
export HY2_WARP_FEEDER_MODE=off
unset HY2_WARP_CORE_BIN HY2_ADV_DEFAULTS_FILE HY2_MIMIC_BIN || true

# ---- 假 ip/hostname: docker0 排第一, hostname -I 第一个也是网桥 ----
cat > "$TMP/bin/ip" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  *"route show default"*)
    [[ "${FAKE_NO_LAN:-}" == "1" ]] && exit 0
    echo "default via 192.168.1.1 dev eth0 proto dhcp src 192.168.1.10 metric 100" ;;
  *"route get"*)
    echo "1.1.1.1 via 172.17.0.1 dev docker0 src 172.17.0.1 uid 0" ;;
  *"addr show"*)
    echo "3: docker0    inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0"
    echo "4: br-abc123  inet 172.18.0.1/16 brd 172.18.255.255 scope global br-abc123"
    if [[ "${FAKE_NO_LAN:-}" != "1" ]]; then
      echo "2: eth0    inet 192.168.1.10/24 brd 192.168.1.255 scope global eth0"
    fi ;;
  *) exit 0 ;;
esac
FAKE
cat > "$TMP/bin/hostname" <<'FAKE'
#!/usr/bin/env bash
[[ "${1:-}" == "-I" ]] && { echo "172.17.0.1 192.168.1.10"; exit 0; }
echo fakehost
FAKE
cat > "$TMP/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  is-active) echo active ;;
  show) echo active ;;
  *) exit 0 ;;
esac
FAKE
chmod +x "$TMP/bin/ip" "$TMP/bin/hostname" "$TMP/bin/systemctl"
export PATH="$TMP/bin:$PATH"

openssl req -x509 -nodes -newkey rsa:2048 -keyout "$TMP/example.com.key" \
  -out "$TMP/example.com.crt" -subj "/CN=example.com" \
  -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
PIN=$(openssl x509 -in "$TMP/example.com.crt" -outform der 2>/dev/null | sha256sum | awk '{print tolower($1)}')

cat > "$ETC/alpha.yaml" <<YAML
listen: ":10001"
tls:
  cert: $TMP/example.com.crt
  key: $TMP/example.com.key
auth:
  type: password
  password: testpass123
masquerade:
  type: proxy
  proxy:
    url: https://example.com
YAML

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$ETC"; INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"; NODES_OUT_DIR="$TMP/out"

# ================= 1) 默认 listen 不选网桥 =================
eq "detect_lan_ip 默认回环" "$(detect_lan_ip)" "127.0.0.1"
eq "CLIENT_LAN_IP 默认回环 (网桥环境)" "$CLIENT_LAN_IP" "127.0.0.1"
eq "显式 LAN 候选排除 docker/br- 选 eth0" "$(detect_explicit_lan_ip)" "192.168.1.10"
eq "client_lan_first_lan_ip 排除网桥" "$(client_lan_first_lan_ip)" "192.168.1.10"
out=$(FAKE_NO_LAN=1 detect_explicit_lan_ip)
eq "只有网桥时显式 LAN 候选为空" "$out" ""
hy2_is_bridge_iface docker0 && ok "docker0 判网桥" || bad "docker0 未判网桥"
hy2_is_bridge_iface eth0 && bad "eth0 误判网桥" || ok "eth0 非网桥"

# ================= 2) 导出 URI 补 pin =================
NODE_PUBLIC_IP="198.51.100.10"
node_export_client alpha >/dev/null 2>&1; rc=$?
eq "自签节点导出成功" "$rc" "0"
link=$(cat "$TMP/out/alpha/share.txt")
has "自签 URI insecure=1" "$link" "insecure=1"
has "自签 URI 带 pin" "$link" "&pin=${PIN}"
yaml=$(cat "$TMP/out/alpha/client.yaml")
has "YAML pinSHA256 保留" "$yaml" "pinSHA256: ${PIN}"
has "mihomo fingerprint 保留" "$yaml" "fingerprint: ${PIN}"
has "导出客户端默认 listen 回环" "$yaml" "listen: 127.0.0.1:26542"
hasnt "导出客户端不听网桥" "$yaml" "172.17.0.1"
hasnt "导出客户端不默认 0.0.0.0" "$yaml" "listen: 0.0.0.0"

# 真证书口径: insecure=0 且不加 pin
cert_is_trusted() { return 0; }
node_export_client alpha >/dev/null 2>&1; rc=$?
eq "真证书节点导出成功" "$rc" "0"
link=$(cat "$TMP/out/alpha/share.txt")
has "真证书 URI insecure=0" "$link" "insecure=0"
hasnt "真证书 URI 不带 pin" "$link" "pin="

echo "----------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

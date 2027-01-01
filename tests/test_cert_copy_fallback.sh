#!/usr/bin/env bash
# 证书 auto/link 目录不可达自动降级 copy 回归 (2027-01-01 生产机实测):
# 源证书在 mode=700 的上级目录下 (如 /root/catmi/mihomo/conf/certs),
# auto 猜 link 会因服务用户缺 x 位失败; 应自动降级 copy 并明说不跟随续期,
# 不退回自签、不改源目录权限; 副本 644/600 属主服务用户且可读。
# 显式 link 同样全自动降级。跑法: bash tests/test_cert_copy_fallback.sh (需 root)
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
[[ "${EUID:-$(id -u)}" -ne 0 ]] && { echo "[SKIP] 需要 root"; exit 0; }
id -u nobody >/dev/null 2>&1 || { echo "[SKIP] 无 nobody 用户"; exit 0; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-certfb.XXXXXX")" || exit 1
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
eq()  { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (want=$3 got=$2)"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3': $2)"; }

# 模拟 /root(mode700)/catmi/mihomo/conf/certs 布局 (example.com 占位)
SRC_DIR="$TMP/rootlike/catmi/mihomo/conf/certs"
mkdir -p "$SRC_DIR" "$TMP/etc" "$TMP/install"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout "$SRC_DIR/key-example.com.key" -out "$SRC_DIR/cert-example.com.crt" \
  -days 30 -subj "/CN=example.com" >/dev/null 2>&1 || { echo "openssl 生成测试证书失败"; exit 1; }
chmod 755 "$TMP" "$TMP/etc" "$TMP/install" \
  "$TMP/rootlike/catmi" "$TMP/rootlike/catmi/mihomo" \
  "$TMP/rootlike/catmi/mihomo/conf" "$SRC_DIR"
chmod 644 "$SRC_DIR/cert-example.com.crt"; chmod 600 "$SRC_DIR/key-example.com.key"
chmod 700 "$TMP/rootlike"

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
export HY2_SERVICE_USER=nobody
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc"; INSTALL_DIR="$TMP/install"

# ---- auto: 应降级 copy 成功
cert_install_core auto node1 "$SRC_DIR/cert-example.com.crt" "$SRC_DIR/key-example.com.key" example.com
rc=$?
eq "auto 不可达降级 copy 成功" "$rc" "0"
eq "CERT_MODE=copy" "${CERT_MODE:-}" "copy"
has "明说自动降级" "${CERT_INSTALL_NOTE:-}" "已自动降级为复制(copy)"
has "明说 timer 跟随续期" "${CERT_INSTALL_NOTE:-}" "自动跟随续期"
[[ -f "$CERT_PATH" && ! -L "$CERT_PATH" ]] && ok "证书副本是普通文件非链接" || bad "证书副本形态不对: $CERT_PATH"
[[ -f "$KEY_PATH" && ! -L "$KEY_PATH" ]] && ok "私钥副本是普通文件非链接" || bad "私钥副本形态不对: $KEY_PATH"
eq "证书副本 mode 644" "$(stat -c %a "$CERT_PATH")" "644"
eq "私钥副本 mode 600" "$(stat -c %a "$KEY_PATH")" "600"
eq "证书副本属主 nobody" "$(stat -c %U "$CERT_PATH")" "nobody"
eq "私钥副本属主 nobody" "$(stat -c %U "$KEY_PATH")" "nobody"
hy2_can_read_as_svc "$CERT_PATH" && ok "服务用户可读证书副本" || bad "服务用户读不到证书副本"
hy2_can_read_as_svc "$KEY_PATH" && ok "服务用户可读私钥副本" || bad "服务用户读不到私钥副本"
eq "源上级目录权限未改 (仍 700)" "$(stat -c %a "$TMP/rootlike")" "700"
cmp -s "$SRC_DIR/cert-example.com.crt" "$CERT_PATH" && ok "副本内容与源一致" || bad "副本内容不一致"

# ---- 显式 link: 同样全自动降级 copy (菜单/CLI/预设一致, 不让用户手动改权限)
rm -f "$TMP/etc/cert-example.com.crt" "$TMP/etc/key-example.com.key"
cert_install_core link node1 "$SRC_DIR/cert-example.com.crt" "$SRC_DIR/key-example.com.key" example.com
rc=$?
eq "显式 link 不可达自动降级成功" "$rc" "0"
eq "显式 link 降级后 CERT_MODE=copy" "${CERT_MODE:-}" "copy"
has "显式 link 降级明说" "${CERT_INSTALL_NOTE:-}" "已自动降级为复制(copy)"
eq "显式 link 降级私钥 mode 600" "$(stat -c %a "$KEY_PATH")" "600"

# ---- in-place: HY2_ETC 内证书权限自动设好
cp "$SRC_DIR/cert-example.com.crt" "$TMP/etc/inplace.crt"
cp "$SRC_DIR/key-example.com.key" "$TMP/etc/inplace.key"
chown root:root "$TMP/etc/inplace.crt" "$TMP/etc/inplace.key"
chmod 600 "$TMP/etc/inplace.crt" "$TMP/etc/inplace.key"
cert_fix_inplace_perms "$TMP/etc/inplace.crt" "$TMP/etc/inplace.key"; rc=$?
eq "in-place 权限自动修复成功" "$rc" "0"
eq "in-place 证书 mode 644" "$(stat -c %a "$TMP/etc/inplace.crt")" "644"
eq "in-place 私钥 mode 600" "$(stat -c %a "$TMP/etc/inplace.key")" "600"
eq "in-place 私钥属主 nobody" "$(stat -c %U "$TMP/etc/inplace.key")" "nobody"

echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]

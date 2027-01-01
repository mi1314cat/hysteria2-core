#!/usr/bin/env bash
# 2.3.2 证书续期跟随: root 默认 link 直引 /root-like 700 目录; timer 同步 copy、
# link 源变化重启、配对失败不覆盖。需 root。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"; PANEL="$HERE/../hy2-panel-b.sh"
[[ "${EUID:-$(id -u)}" -ne 0 ]] && { echo "[SKIP] 需要 root"; exit 0; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-certfollow.XXXXXX")"; trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "[ OK ] $*"; }; bad(){ FAIL=$((FAIL+1)); echo "[FAIL] $*"; }
eq(){ [[ "$2" == "$3" ]] && ok "$1" || bad "$1 want=$3 got=$2"; }
SRC="$TMP/rootlike/certs"; mkdir -p "$SRC" "$TMP/etc" "$TMP/install" "$TMP/systemd"
gen(){ openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1" -out "$2" -days 30 -subj "/CN=example.com" >/dev/null 2>&1; }
gen "$SRC/key.pem" "$SRC/cert.pem"; chmod 700 "$TMP/rootlike"
sed '/^main "\$@"$/d' "$PANEL" > "$TMP/fns.sh"
export HY2_SYSTEMD_DIR="$TMP/systemd" HY2_SYSTEMD_DIR_EXPLICIT=1
# shellcheck disable=SC1091
source "$TMP/fns.sh"
HY2_ETC="$TMP/etc"; INSTALL_DIR="$TMP/install"
eq "默认服务用户 hysteria" "$HY2_SERVICE_USER" "hysteria"
HY2_SERVICE_USER=root  # 本测试后半验证 root 配置兼容; 生产默认 hysteria+copy timer
# auto -> link 直引 700 目录下源文件
cert_install_core auto node1 "$SRC/cert.pem" "$SRC/key.pem" example.com; eq "auto link 成功" "$?" "0"
eq "CERT_MODE=link" "$CERT_MODE" "link"
[[ -L "$CERT_PATH" ]] && ok "证书是直引链接" || bad "非链接"
[[ -f "$TMP/systemd/hy2-cert-sync.timer" ]] && ok "timer 已安装" || bad "timer 缺失"
grep -q "User=root" "$TMP/systemd/hysteria-server@.service.d/10-catmi-service-user.conf" && ok "drop-in User=root" || bad "drop-in 缺 User=root"
grep -q "ProtectHome=false" "$TMP/systemd/hysteria-server@.service.d/10-catmi-service-user.conf" && ok "ProtectHome=false 可读 /root" || bad "ProtectHome 未关"
# 模拟续期: 源换新证书, sync 应重启节点
export HY2_CERT_SYNC_RESTART_CMD="$TMP/restart.sh"
printf '#!/bin/bash\necho "$1" >> %s/restarted\n' "$TMP" > "$TMP/restart.sh"; chmod +x "$TMP/restart.sh"
gen "$SRC/key2.pem" "$SRC/cert2.pem"; cp "$SRC/cert2.pem" "$SRC/cert.pem"; cp "$SRC/key2.pem" "$SRC/key.pem"
cert_sync_run >/dev/null; eq "link 续期 sync 成功" "$?" "0"
grep -qx node1 "$TMP/restarted" && ok "link 续期已重启节点" || bad "未重启"
# copy 兜底: 显式 copy 后源再续期, 副本自动同步
cert_install_core copy node2 "$SRC/cert.pem" "$SRC/key.pem" example.com; eq "copy 成功" "$?" "0"
gen "$SRC/key3.pem" "$SRC/cert3.pem"; cp "$SRC/cert3.pem" "$SRC/cert.pem"; cp "$SRC/key3.pem" "$SRC/key.pem"
cert_sync_run >/dev/null; eq "copy sync 成功" "$?" "0"
cmp -s "$SRC/cert.pem" "$TMP/etc/cert-example.com.crt" && ok "copy 副本已同步新证书" || bad "副本未同步"
eq "copy 私钥 600" "$(stat -c %a "$TMP/etc/key-example.com.key")" "600"
# 配对失败不覆盖
cp "$TMP/etc/cert-example.com.crt" "$TMP/before.crt"
gen "$TMP/other.key" "$TMP/other.crt"; cp "$TMP/other.crt" "$SRC/cert.pem"  # cert 换了 key 没换
cert_sync_run >/dev/null; [[ $? -ne 0 ]] && ok "配对失败 sync 报错" || bad "配对失败未报错"
cmp -s "$TMP/before.crt" "$TMP/etc/cert-example.com.crt" && ok "配对失败旧副本未覆盖" || bad "旧副本被覆盖"
# 状态可查
cert_sync_status_json | grep -q '"service_user": "root"' && ok "sync-status 可查" || bad "status 异常"
echo "PASS=$PASS FAIL=$FAIL"; [[ "$FAIL" -eq 0 ]]

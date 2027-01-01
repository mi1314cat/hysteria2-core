#!/usr/bin/env bash
# 建节点防火墙自检提示: ufw 未放行/已放行、firewalld 未放行。伪根+假工具。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd -- "$HERE/.." && pwd)"
PANEL="$REPO/hy2-panel-b.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HY2_ROOT="$TMP/root" INSTALL_DIR="$TMP/root/root/catmi/hy2"
export HY2_ETC="$HY2_ROOT/etc/hysteria" CLIENT_DIR="$INSTALL_DIR/client"
export HY2_SERVICE_USER=root
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$TMP/bin"
ln -s "$REPO/src" "$INSTALL_DIR/src" 2>/dev/null || true
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "[ OK ] $*"; }; bad(){ FAIL=$((FAIL+1)); echo "[FAIL] $*"; }
j(){ python3 -c 'import json,sys;d=json.load(sys.stdin);print(eval(sys.argv[1]))' "$1"; }

cat > "$TMP/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  is-active) echo inactive; exit 3 ;;
  is-enabled) echo disabled ;;
  *) exit 0 ;;
esac
FAKE
# 假 ufw: active, 只放行 22/tcp (节点 UDP 未放行); FAKE_UFW_OPEN=1 时放行节点端口
cat > "$TMP/bin/ufw" <<'FAKE'
#!/usr/bin/env bash
echo "Status: active"
echo "22/tcp                     ALLOW       Anywhere"
[[ "${FAKE_UFW_OPEN:-}" == "1" ]] && echo "${FAKE_UFW_PORT:-10011}/udp                  ALLOW       Anywhere"
exit 0
FAKE
chmod +x "$TMP/bin/systemctl" "$TMP/bin/ufw"
export PATH="$TMP/bin:$PATH"
printf '#!/bin/sh\n[ "$1" = version ] && echo "Version: v2.14.1"\n' > "$HY2_ROOT/hysteria"; chmod +x "$HY2_ROOT/hysteria"

# 1) ufw active 未放行 -> blocked + 放行命令, 不自动改
out=$(bash "$PANEL" --json server node create --name fw1 --port 10011 --domain example.com)
[[ "$(echo "$out"|j 'd["ok"]')" == True ]] && ok "create ok" || bad "create: $out"
[[ "$(echo "$out"|j 'd["data"]["firewall"]["status"]')" == blocked ]] \
  && ok "ufw 未放行 status=blocked" || bad "fw status: $out"
[[ "$(echo "$out"|j 'd["data"]["firewall"]["allow_command"]')" == *"ufw allow 10011/udp"* ]] \
  && ok "allow_command 明确" || bad "allow_command: $out"
[[ "$(echo "$out"|j 'd["data"]["firewall"]["auto_modified"]')" == False \
   && "$(echo "$out"|j 'd["data"]["firewall"]["udp_open"]')" == False ]] \
  && ok "不自动改防火墙" || bad "auto_modified: $out"
[[ "$(echo "$out"|j 'd["data"]["firewall"]["hint"]')" == *"安全组"* ]] \
  && ok "hint 含云安全组提醒" || bad "hint: $out"
[[ "$(printf '%s' "$out" | wc -l)" -le 1 ]] && ok "单行 JSON" || bad "多行 JSON"

# 2) ufw 已放行 -> open
out=$(FAKE_UFW_OPEN=1 FAKE_UFW_PORT=10012 bash "$PANEL" --json server node create --name fw2 --port 10012 --domain example.com)
[[ "$(echo "$out"|j 'd["data"]["firewall"]["status"]')" == open ]] \
  && ok "ufw 已放行 status=open" || bad "fw open: $out"

# 3) firewalld running 未放行 (ufw 改 inactive) -> blocked + firewall-cmd 命令
cat > "$TMP/bin/ufw" <<'FAKE'
#!/usr/bin/env bash
echo "Status: inactive"
FAKE
cat > "$TMP/bin/firewall-cmd" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  --state) echo running ;;
  --query-port=*) exit 1 ;;
  *) exit 0 ;;
esac
FAKE
chmod +x "$TMP/bin/ufw" "$TMP/bin/firewall-cmd"
out=$(bash "$PANEL" --json server node create --name fw3 --port 10013 --domain example.com)
[[ "$(echo "$out"|j 'd["data"]["firewall"]["status"]')" == blocked \
   && "$(echo "$out"|j 'd["data"]["firewall"]["allow_command"]')" == *"firewall-cmd --permanent --add-port=10013/udp"* ]] \
  && ok "firewalld 未放行 blocked+命令" || bad "firewalld: $out"

# 4) 菜单侧函数同源: source 后直接调 firewall_node_check
out=$(bash -c 'source "$1" >/dev/null 2>&1; firewall_node_check fw3 10013 ""; echo "$FW_CHECK_STATUS|$FW_CHECK_TEXT"' _ "$PANEL" 2>/dev/null | tail -n1)
[[ "$out" == blocked*"firewall-cmd"* ]] && ok "菜单 firewall_node_check 同源" || bad "menu check: $out"

echo "----------------------------------------"; echo "PASS=$PASS FAIL=$FAIL"; (( FAIL==0 ))

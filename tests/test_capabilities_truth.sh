#!/usr/bin/env bash
# ============================================================================
# hy2-cli capabilities 真实性门禁（不装内核、不改主机）
#
# 覆盖:
#   A 未安装（无二进制、无节点 yaml）→ 服务端写/读能力 supported:false + reason；
#     version/status/capabilities/service.status 仍可用。
#   B 已安装（伪根里的二进制 + 节点 yaml）→ node.create/delete/firewall.allow/upgrade
#     等恢复 true；client.lan 因无客户端配置为 false；补上 current.yaml 后为 true。
#   C 单文件自包含（只拷 hy2-panel-b.sh 到空目录）→ 原生 CLI 能力不依赖旁文件。
#   D 旧面板文件（无原生 CLI）→ capabilities 本身不可用，不假成功。
#
# 用法: bash tests/test_capabilities_truth.sh   （root；只用临时伪根，不碰 /etc/hysteria）
# ============================================================================
set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/.." && pwd)"
HY2CLI="$REPO/hy2-panel-b.sh"
PANEL="$REPO/hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-cap-truth.XXXXXX")" || exit 1
cleanup() { rm -rf -- "$TMP"; }
trap cleanup EXIT

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$*"; }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (want=$3 got=$2)"; fi; }

# 假外部工具：让能力判定不依赖宿主是否装了 systemctl/curl/ufw
FAKEBIN="$TMP/bin"; mkdir -p "$FAKEBIN"
for n in systemctl curl ufw; do
  printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/$n"
  chmod +x "$FAKEBIN/$n"
done

jget() {  # $1=json 文件 $2=python 表达式（d=解析后的 data）
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))["data"]
    print(eval(sys.argv[2], {"d": d, "json": json}))
except Exception as exc:
    print("__ERR__:%s" % exc)
PY
}

run_caps() {  # $1=根  $2=输出文件 [$3=hy2-cli 路径] [其余=额外环境赋值由调用方 env 传]
  local root="$1" out="$2" k="${3:-$HY2CLI}"
  env -u HY2_ETC -u INSTALL_DIR -u HY2_PANEL_B -u CLIENT_DIR -u HY2_ROOT \
      PATH="$FAKEBIN:$PATH" HY2_ROOT="$root" \
      bash "$k" capabilities --json > "$out" 2>"$out.err"
}

# ---------------------------------------------------------------- A 未安装
ROOT="$TMP/uninstalled"; mkdir -p "$ROOT"
run_caps "$ROOT" "$TMP/a.json"
assert_eq "A rc=0" "$?" "0"
assert_eq "A installed=false" "$(jget "$TMP/a.json" 'd["installed"]')" "False"
assert_eq "A server_installed=false" "$(jget "$TMP/a.json" 'd["server_installed"]')" "False"
for key in server.node.create server.node.delete server.firewall.allow server.upgrade server.nodes; do
  assert_eq "A $key supported=false" "$(jget "$TMP/a.json" "d['commands']['$key']['supported']")" "False"
  got="$(jget "$TMP/a.json" "d['commands']['$key'].get('reason','')")"
  [[ -n "$got" && "$got" != "None" ]] && ok "A $key 有 reason" || bad "A $key 缺 reason: $got"
done
for key in version status capabilities service.status; do
  assert_eq "A $key 仍 true" "$(jget "$TMP/a.json" "d['commands']['$key']['supported']")" "True"
done
assert_eq "A server.install 有面板即可用" "$(jget "$TMP/a.json" "d['commands']['server.install']['supported']")" "True"

# ---------------------------------------------------------------- B 已安装（伪根）
ROOT="$TMP/installed"; mkdir -p "$ROOT/etc/hysteria"
printf '#!/bin/sh\n[ "$1" = version ] && echo "v2.14.0"\nexit 0\n' > "$ROOT/hysteria"
chmod +x "$ROOT/hysteria"
printf 'listen: ":443"\n' > "$ROOT/etc/hysteria/config.yaml"
run_caps "$ROOT" "$TMP/b.json"
assert_eq "B installed=true" "$(jget "$TMP/b.json" 'd["installed"]')" "True"
assert_eq "B server_installed=true" "$(jget "$TMP/b.json" 'd["server_installed"]')" "True"
for key in server.node.create server.node.delete server.firewall.allow server.upgrade server.stats; do
  assert_eq "B $key supported=true" "$(jget "$TMP/b.json" "d['commands']['$key']['supported']")" "True"
done
assert_eq "B client.lan 无客户端配置=false" "$(jget "$TMP/b.json" "d['commands']['client.lan']['supported']")" "False"
client_root="$TMP/client"; mkdir -p "$client_root"
printf 'server: example.com:443\n' > "$client_root/current.yaml"
env -u HY2_ETC -u INSTALL_DIR -u HY2_PANEL_B -u HY2_ROOT -u CLIENT_DIR \
    PATH="$FAKEBIN:$PATH" HY2_ROOT="$ROOT" CLIENT_DIR="$client_root" \
    bash "$HY2CLI" capabilities --json > "$TMP/b2.json" 2>/dev/null
assert_eq "B2 client.lan 有 current.yaml=true" "$(jget "$TMP/b2.json" "d['commands']['client.lan']['supported']")" "True"
assert_eq "B2 client.lan.show=true" "$(jget "$TMP/b2.json" "d['commands']['client.lan.show']['supported']")" "True"

# ---------------------------------------------------------------- C 单文件自包含
SINGLE="$TMP/single"; mkdir -p "$SINGLE"
cp -- "$HY2CLI" "$SINGLE/hy2-panel-b.sh"
run_caps "$ROOT" "$TMP/c.json" "$SINGLE/hy2-panel-b.sh"
assert_eq "C 单文件 node.create=true" "$(jget "$TMP/c.json" "d['commands']['server.node.create']['supported']")" "True"
assert_eq "C 单文件 upgrade=true" "$(jget "$TMP/c.json" "d['commands']['server.upgrade']['supported']")" "True"

# ---------------------------------------------------------------- D 旧面板无原生 CLI
OLDP="$TMP/oldpanel"; mkdir -p "$OLDP"
{ echo '#!/bin/bash'; echo '# __HY2_JSON__'; } > "$OLDP/hy2-panel-b.sh"
run_caps "$ROOT" "$TMP/d.json" "$OLDP/hy2-panel-b.sh"
[[ ! -s "$TMP/d.json" ]] && ok "D 旧面板无 capabilities 输出（不假成功）" || bad "D 旧面板竟有输出: $(cat "$TMP/d.json")"

echo "---------------------------------------"
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0

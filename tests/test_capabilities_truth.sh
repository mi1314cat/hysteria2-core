#!/usr/bin/env bash
# ============================================================================
# kctl capabilities 真实性门禁（不装内核、不改主机）
#
# 覆盖:
#   A 未安装（无二进制、无节点 yaml）→ 服务端写/读能力 supported:false + reason；
#     version/status/capabilities/service.status 仍可用。
#   B 已安装（伪根里的二进制 + 节点 yaml）→ node.create/delete/firewall.allow/upgrade
#     等恢复 true；client.lan 因无客户端配置为 false；补上 current.yaml 后为 true。
#   C 缺面板（kctl 旁边没有 hy2-panel-b.sh）→ 依赖面板的能力 false 且 reason 指明缺面板。
#   D 面板旧（缺机器入口 __node_create）→ node.create false 且 reason 指明版本过旧。
#
# 用法: bash tests/test_capabilities_truth.sh   （root；只用临时伪根，不碰 /etc/hysteria）
# ============================================================================
set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/.." && pwd)"
KCTL="$REPO/kctl.sh"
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

run_caps() {  # $1=根  $2=输出文件 [$3=kctl 路径] [其余=额外环境赋值由调用方 env 传]
  local root="$1" out="$2" k="${3:-$KCTL}"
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
    bash "$KCTL" capabilities --json > "$TMP/b2.json" 2>/dev/null
assert_eq "B2 client.lan 有 current.yaml=true" "$(jget "$TMP/b2.json" "d['commands']['client.lan']['supported']")" "True"
assert_eq "B2 client.lan.show=true" "$(jget "$TMP/b2.json" "d['commands']['client.lan.show']['supported']")" "True"

# ---------------------------------------------------------------- C 缺面板
NOPANEL="$TMP/nopanel"; mkdir -p "$NOPANEL"
cp -- "$KCTL" "$NOPANEL/kctl.sh"
run_caps "$ROOT" "$TMP/c.json" "$NOPANEL/kctl.sh"
assert_eq "C node.create=false" "$(jget "$TMP/c.json" "d['commands']['server.node.create']['supported']")" "False"
got="$(jget "$TMP/c.json" "d['commands']['server.node.create'].get('reason','')")"
[[ "$got" == *hy2-panel-b.sh* ]] && ok "C 缺面板 reason 指明面板" || bad "C reason: $got"
assert_eq "C upgrade 不依赖面板仍 true" "$(jget "$TMP/c.json" "d['commands']['server.upgrade']['supported']")" "True"

# ---------------------------------------------------------------- D 面板旧
OLDP="$TMP/oldpanel"; mkdir -p "$OLDP"
cp -- "$KCTL" "$OLDP/kctl.sh"
{ echo '#!/bin/bash'; echo '# __HY2_JSON__'; } > "$OLDP/hy2-panel-b.sh"
run_caps "$ROOT" "$TMP/d.json" "$OLDP/kctl.sh"
assert_eq "D old panel node.create=false" "$(jget "$TMP/d.json" "d['commands']['server.node.create']['supported']")" "False"
got="$(jget "$TMP/d.json" "d['commands']['server.node.create'].get('reason','')")"
[[ "$got" == *版本过旧* && "$got" == *__node_create* ]] && ok "D reason 指明面板过旧/缺入口" \
    || bad "D reason: $got"
assert_eq "D old panel server.install=false" "$(jget "$TMP/d.json" "d['commands']['server.install']['supported']")" "False"

echo "---------------------------------------"
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0

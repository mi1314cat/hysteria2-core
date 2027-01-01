#!/usr/bin/env bash
# T-048 原生 CLI：旧 kctl 文件不存在、菜单对等新命令、PCC 16 条命令面
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd -- "$HERE/.." && pwd)"
PANEL="$REPO/hy2-panel-b.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HY2_ROOT="$TMP" INSTALL_DIR="$TMP/root/catmi/hy2" HY2_ETC="$TMP/etc/hysteria" CLIENT_DIR="$TMP/root/catmi/hy2/client"
mkdir -p "$HY2_ETC" "$INSTALL_DIR"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "[ OK ] $*"; }; bad(){ FAIL=$((FAIL+1)); echo "[FAIL] $*"; }
[[ ! -e "$REPO/kctl.sh" ]] && ok "kctl.sh 已删除" || bad "kctl.sh 还在"
grep -rq "kctl" "$REPO" --exclude-dir=.git --exclude-dir=__pycache__ --exclude=test_t048_native_cli.sh && bad "全仓仍有 kctl 残留" || ok "全仓 kctl 残留清零"
j(){ python3 -c 'import json,sys;d=json.load(sys.stdin);print(eval(sys.argv[1]))' "$1"; }
out=$(bash "$PANEL" --json version); [[ "$(echo "$out"|j 'd["ok"]')" == True ]] && ok "version 信封" || bad "version: $out"
out=$(bash "$PANEL" capabilities --json)
for k in server.node.create server.node.export share.create client.lan.show; do
  [[ "$(echo "$out"|j "'$k' in d['data']['commands']")" == True ]] && ok "capabilities 含 $k（未安装态如实 supported 状态）" || bad "capabilities 缺 $k"
done
for k in server.logs client.import client.switch server.advanced-defaults.set; do
  [[ "$(echo "$out"|j "d['data']['commands']['$k']['supported']")" == True ]] && ok "capabilities $k" || bad "capabilities $k"
done
out=$(bash "$PANEL" --json server advanced-defaults set --key OBFS_ENABLED --value true)
[[ "$(echo "$out"|j 'd["data"]["obfs_enabled"]')" == true ]] && ok "advanced-defaults set" || bad "adv: $out"
out=$(bash "$PANEL" --json client import --name t1 --uri 'hysteria2://pw@198.51.100.10:443?insecure=1&sni=bing.com')
[[ "$(echo "$out"|j 'd["ok"]')" == True ]] && ok "client import" || bad "import: $out"
out=$(bash "$PANEL" --json client list)
[[ "$(echo "$out"|j 'len(d["data"]["nodes"])')" == 1 ]] && ok "client list" || bad "list: $out"
out=$(bash "$PANEL" --json client switch --name t1 --no-restart)
[[ "$(echo "$out"|j 'd["data"]["current"]')" == t1 ]] && ok "client switch" || bad "switch: $out"
out=$(bash "$PANEL" --json client remove --name t1 --yes)
[[ "$(echo "$out"|j 'd["ok"]')" == True ]] && ok "client remove" || bad "remove: $out"
bash "$PANEL" --json bogus >/dev/null 2>&1; [[ $? -eq 2 ]] && ok "未知命令 rc2" || bad "未知命令 rc"
echo "----------------------------------------"; echo "PASS=$PASS FAIL=$FAIL"; (( FAIL==0 ))

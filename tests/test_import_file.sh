#!/usr/bin/env bash
# client import --file: URI 文件自动转配置 / 多行逐条 / 合法 yaml / 坏内容不落盘
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd -- "$HERE/.." && pwd)"
PANEL="$REPO/hy2-panel-b.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HY2_ROOT="$TMP" INSTALL_DIR="$TMP/root/catmi/hy2" HY2_ETC="$TMP/etc/hysteria" CLIENT_DIR="$TMP/root/catmi/hy2/client"
mkdir -p "$HY2_ETC" "$INSTALL_DIR"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "[ OK ] $*"; }; bad(){ FAIL=$((FAIL+1)); echo "[FAIL] $*"; }
j(){ python3 -c 'import json,sys;d=json.load(sys.stdin);print(eval(sys.argv[1]))' "$1"; }

# 1 单行 URI 文件 -> 转配置, list server 非空
printf 'hysteria2://pw@198.51.100.10:443?insecure=1&sni=bing.com#node-a\n' > "$TMP/one.txt"
out=$(bash "$PANEL" --json client import --name f1 --file "$TMP/one.txt")
[[ "$(echo "$out"|j 'd["ok"]')" == True && "$(echo "$out"|j 'd["data"]["count"]')" == 1 ]] && ok "单行 URI 文件导入" || bad "单行: $out"
out=$(bash "$PANEL" --json client list)
[[ "$(echo "$out"|j '[n["server"] for n in d["data"]["nodes"] if n["name"]=="f1"][0]')" == "198.51.100.10:443" ]] && ok "list server 非空" || bad "list: $out"

# 2 多行 URI -> 逐条, 首条 --name 其余取片段
printf 'hysteria2://pw@198.51.100.11:443?insecure=1#first\nhysteria2://pw@198.51.100.12:8443?insecure=1#second-node\n\n' > "$TMP/multi.txt"
out=$(bash "$PANEL" --json client import --name multi --file "$TMP/multi.txt")
[[ "$(echo "$out"|j 'd["data"]["count"]')" == 2 ]] && ok "多行 count=2" || bad "多行: $out"
out=$(bash "$PANEL" --json client list)
[[ "$(echo "$out"|j 'sorted(n["name"] for n in d["data"]["nodes"])')" == "['f1', 'multi', 'second-node']" ]] && ok "多行命名" || bad "多行命名: $out"
[[ "$(echo "$out"|j '[n["server"] for n in d["data"]["nodes"] if n["name"]=="second-node"][0]')" == "198.51.100.12:8443" ]] && ok "第二条 server" || bad "第二条: $out"

# 3 合法 yaml 文件照常导入
printf 'server: 198.51.100.13:443\nauth: pw\ntls:\n  insecure: true\n' > "$TMP/good.yaml"
out=$(bash "$PANEL" --json client import --name y1 --file "$TMP/good.yaml")
[[ "$(echo "$out"|j 'd["ok"]')" == True ]] && ok "合法 yaml 导入" || bad "yaml: $out"

# 4 坏内容报错 rc2 且不落盘
printf 'hello not a node\n' > "$TMP/bad.txt"
bash "$PANEL" --json client import --name bad1 --file "$TMP/bad.txt" >/dev/null 2>&1; rc=$?
[[ $rc -eq 2 && ! -f "$CLIENT_DIR/nodes/bad1.yaml" ]] && ok "坏内容 rc2 不落盘" || bad "坏内容 rc=$rc"

# 5 URI 混非 URI 报错不落盘; 坏 URI 多行全不落盘
printf 'hysteria2://pw@198.51.100.14:443?insecure=1\ngarbage\n' > "$TMP/mixed.txt"
bash "$PANEL" --json client import --name mix1 --file "$TMP/mixed.txt" >/dev/null 2>&1; rc=$?
[[ $rc -eq 2 && ! -f "$CLIENT_DIR/nodes/mix1.yaml" ]] && ok "混合内容 rc2 不落盘" || bad "混合 rc=$rc"
printf 'hysteria2://pw@198.51.100.15:443?insecure=1\nhysteria2://broken\n' > "$TMP/baduri.txt"
bash "$PANEL" --json client import --name bu1 --file "$TMP/baduri.txt" >/dev/null 2>&1; rc=$?
[[ $rc -eq 2 && ! -f "$CLIENT_DIR/nodes/bu1.yaml" ]] && ok "坏 URI 整批不落盘" || bad "坏URI rc=$rc"

echo "----------------------------------------"; echo "PASS=$PASS FAIL=$FAIL"; (( FAIL==0 ))

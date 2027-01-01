#!/usr/bin/env bash
# UX 完成即交付回归 (2027-01-01 陈平生产机实测): 建节点完成页只给
# client.yaml/share.txt 路径让人自己 cat, 应直接打印分享链接+配置正文,
# 路径只作附注。菜单完成页/一键部署/查看页共用 print_node_delivery;
# CLI create JSON 带 share_url/client_config 正文。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-ux.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3')"; }

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
NODES_OUT_DIR="$TMP/nodes"
mkdir -p "$NODES_OUT_DIR/node1"
echo 'hysteria2://example@198.51.100.10:443/?insecure=0&sni=example.com#node1' > "$NODES_OUT_DIR/node1/share.txt"
printf 'server: 198.51.100.10:443\nauth: example\n' > "$NODES_OUT_DIR/node1/client.yaml"

out=$(print_node_delivery node1)
has "直接打印分享链接正文" "$out" 'hysteria2://example@198.51.100.10:443'
has "直接打印客户端配置正文" "$out" 'server: 198.51.100.10:443'
has "路径作附注" "$out" "文件保存在: $NODES_OUT_DIR/node1/mihomo.yaml"
# 正文在路径附注之前
link_line=$(printf '%s\n' "$out" | grep -n 'hysteria2://' | cut -d: -f1)
path_line=$(printf '%s\n' "$out" | grep -n '文件保存在' | cut -d: -f1)
[[ "$link_line" -lt "$path_line" ]] && ok "正文先于路径附注" || bad "正文先于路径附注"

src=$(cat "$PANEL")
has "建节点完成页走交付函数" "$src" 'print_node_delivery "$name"'
has "一键部署走交付函数" "$src" 'print_node_delivery default'
has "CLI create JSON 带 share_url 正文" "$src" 'share_url'
has "CLI create JSON 带 client_config 正文" "$src" 'client_config'
[[ "$src" != *'echo "  分享链接  : ${NODES_OUT_DIR}/${name}/share.txt"'* ]] \
  && ok "旧只给路径文案已清" || bad "旧只给路径文案已清"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

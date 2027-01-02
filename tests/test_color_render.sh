#!/usr/bin/env bash
# 颜色码裸露回归 (2027-01-02 陈平实测: 表格打印字面 \033[32m, 监听带引号)
# 根因: 颜色变量是字面 \033 字符串, printf %s 不解释; listen 带 YAML 引号未剥。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-color.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc/hysteria"; INSTALL_DIR="$TMP/root/catmi/hy2"; NODES_OUT_DIR="$TMP/nodes"
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$NODES_OUT_DIR"
# 带引号 listen (真机 YAML 写法) + salamander
cat > "$HY2_ETC/node1.yaml" <<'EOF'
listen: ":13418"
tls:
  cert: "/tmp/c.crt"
  key: "/tmp/c.key"
auth:
  type: password
  password: testpw
obfs:
  type: salamander
  salamander:
    password: testobfs
masquerade:
  type: proxy
  proxy:
    url: "https://example.com"
EOF
cp "$HY2_ETC/node1.yaml" "$HY2_ETC/config.yaml"

# 颜色变量必须是真 ESC 字节
[[ "$GREEN" == $'\033[32m' && "$PLAIN" == $'\033[0m' && "$RED" == $'\033[31m' ]] \
  && ok "颜色变量真 ESC" || bad "颜色变量真 ESC"
# install.sh 同类定义
grep -q "GREEN=\$'\\\\033\[32m'" "$HERE/../install.sh" && ok "install.sh 真 ESC" || bad "install.sh 真 ESC"
# listen/masq 剥引号
[[ "$(node_get "$HY2_ETC/node1.yaml" listen)" == ":13418" ]] && ok "listen 剥引号" || bad "listen 剥引号 ($(node_get "$HY2_ETC/node1.yaml" listen))"
[[ "$(node_get "$HY2_ETC/node1.yaml" masq)" == "example.com" ]] && ok "masq 剥引号" || bad "masq 剥引号"

# 真渲染 node_list/node_pick 捕获输出
out=$(node_list 2>&1)
[[ "$out" != *'\033'* ]] && ok "node_list 无字面 \\033" || bad "node_list 无字面 \\033"
[[ "$out" == *$'\033[32m'* ]] && ok "node_list 含真 ESC 颜色" || bad "node_list 含真 ESC 颜色"
[[ "$out" != *'":13418"'* && "$out" == *":13418"* ]] && ok "node_list 监听无引号" || bad "node_list 监听无引号"
pick=$(printf '1\n' | node_pick 2>"$TMP/pick.err"); perr=$(cat "$TMP/pick.err")
[[ "$perr" != *'\033'* ]] && ok "node_pick 无字面 \\033" || bad "node_pick 无字面 \\033"
[[ "$perr" != *'":13418"'* ]] && ok "node_pick 监听无引号" || bad "node_pick 监听无引号"
[[ -n "$pick" ]] && ok "node_pick 选中 $pick" || bad "node_pick 选中"
# echo -e 处不双重转义: print_ok 输出无字面 \033
po=$(print_ok "测试" 2>&1)
[[ "$po" != *'\033'* && "$po" == *$'\033['* ]] && ok "print_ok 真颜色不裸露" || bad "print_ok 真颜色不裸露"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

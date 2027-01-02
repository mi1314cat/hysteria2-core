#!/usr/bin/env bash
# 删除确认 Y/N 回归 (2027-01-02 陈平: 确认只打一个字母 Y/N, 禁 DEL 打字确认)
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }

# 无打字确认残留: 面板/install/src 无 DEL 确认、无输名字确认
if grep -rn '输入大写 DEL\|输入 DEL 确认\|== "DEL"\|!= "DEL"' "$REPO/hy2-panel-b.sh" "$REPO/install.sh" "$REPO/src" >/dev/null 2>&1; then
    bad "仍有 DEL 打字确认残留"
else ok "无 DEL 打字确认残留"; fi
grep -q 'ask_yn "确认删除以上' "$REPO/hy2-panel-b.sh" && ok "服务端删节点 Y/N" || bad "服务端删节点非 Y/N"
grep -q 'ask_yn "删除已导入的客户端节点' "$REPO/hy2-panel-b.sh" && ok "客户端删节点 Y/N" || bad "客户端删节点非 Y/N"

# ask_yn 行为: 回车=N(危险默认), y=Y, 输错重问, EOF 取消(rc2)
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-delyn.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
sed '/^main "\$@\"$/d' "$REPO/hy2-panel-b.sh" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
out=$(printf '\n' | { ask_yn "确认删除节点 x?" false; echo "rc=$? yn=$ASK_YN"; } 2>&1)
[[ "$out" == *"回车=N"* && "$out" == *"yn=false"* ]] && ok "回车=N 不删" || bad "回车默认: $out"
out=$(printf 'y\n' | { ask_yn "确认删除节点 x?" false; echo "yn=$ASK_YN"; } 2>&1)
[[ "$out" == *"yn=true"* ]] && ok "输 y 确认" || bad "输 y: $out"
out=$(printf 'DEL\ny\n' | { ask_yn "确认删除节点 x?" false; echo "yn=$ASK_YN"; } 2>&1)
[[ "$out" == *"只输入 Y 或 N"* && "$out" == *"yn=true"* ]] && ok "输 DEL 重问后 y" || bad "输错重问: $out"
out=$(printf '' | { ask_yn "确认删除节点 x?" false; echo "rc=$?"; } 2>&1)
[[ "$out" == *"rc=2"* ]] && ok "EOF 取消" || bad "EOF: $out"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

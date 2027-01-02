#!/usr/bin/env bash
# 角色记忆回归 (2027-01-02 陈平): 首次选服务端/客户端后记住, 之后直达不再问。
# 1) 有记录不问直达 2) 无记录按资产推断并写入 3) 显式参数覆盖
# 4) 切换角色更新记录 5) 首次问是表格选择 (表头/说明/回车=1)
# 隔离假目录, 不动现网。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-role.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3')"; }
hasnt() { [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1 (不该有 '$3')"; }
eq() { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (得 '$2' 期 '$3')"; }

# 面板函数隔离加载 (同 test_create_ask_merge 方式)
sed '/^main "\$@"$/d' "$REPO/hy2-panel-b.sh" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc/hysteria"
INSTALL_DIR="$TMP/root/catmi/hy2"
HY2_ROOT="$TMP"
unset HY2_ROLE_FILE CLIENT_DIR
mkdir -p "$HY2_ETC" "$INSTALL_DIR"

# --- 1) 无记录无资产: resolve 为空 (调用方才问) ---
out=$(hy2_role_resolve); rc=$?
[[ $rc -ne 0 && -z "$out" ]] && ok "无记录无资产不推断" || bad "无记录无资产不推断 (rc=$rc out=$out)"

# --- 2) 表格选择: 回车=1 服务端, 表头/说明齐全 ---
out=$(printf '\n' | { hy2_role_pick "退出"; echo "rc=$? picked=$HY2_ROLE_PICKED"; } 2>&1)
has "角色表表头" "$out" "编号 角色"
has "服务端说明" "$out" "这台开放入口给别人连"
has "客户端说明" "$out" "这台连别人的节点"
# read -p 提示管道下不回显, 查源码文案
grep -q '选择角色 \[1-2, 回车=1, 0=${zero_label}\]' "$REPO/hy2-panel-b.sh" \
    && ok "回车默认明示" || bad "回车默认明示"
has "回车=服务端" "$out" "picked=server"

# --- 3) 表格选择: 输错重问, 选 2=客户端; 选 0 返回 ---
out=$(printf '9\n2\n' | { hy2_role_pick "返回"; echo "picked=$HY2_ROLE_PICKED"; } 2>&1)
has "输错重问后选客户端" "$out" "picked=client"
out=$(printf '0\n' | { hy2_role_pick "返回"; echo "rc=$?"; } 2>&1)
has "选0返回" "$out" "rc=1"

# --- 4) 保存后有记录直达 (resolve 不问) ---
hy2_role_save server
eq "role.txt 落盘" "$(cat "$INSTALL_DIR/role.txt")" "server"
out=$(hy2_role_resolve </dev/null)
eq "有记录直达服务端" "$out" "server"

# --- 5) 显式覆盖: save client 后 resolve=client; 非法值拒绝 ---
hy2_role_save client
eq "显式覆盖更新记录" "$(hy2_role_resolve)" "client"
hy2_role_save bogus 2>/dev/null && bad "非法角色应拒绝" || ok "非法角色应拒绝"
eq "非法覆盖不改记录" "$(hy2_role_resolve)" "client"

# --- 6) 无记录推断: 有服务端节点→server 并写入 ---
rm -f "$INSTALL_DIR/role.txt"
printf 'listen: :19525\n' > "$HY2_ETC/node1.yaml"
eq "有服务端节点推断 server" "$(hy2_role_resolve)" "server"
eq "推断结果写入记录" "$(cat "$INSTALL_DIR/role.txt")" "server"

# --- 7) 无记录推断: 只有客户端配置→client; 样本占位不算服务端节点 ---
rm -f "$INSTALL_DIR/role.txt" "$HY2_ETC/node1.yaml"
printf 'listen: :443\ntls:\n  cert: your.domain.net\n' > "$HY2_ETC/config.yaml"
mkdir -p "$INSTALL_DIR/client"
printf 'server: example.com:443\n' > "$INSTALL_DIR/client/current.yaml"
eq "只有客户端配置推断 client" "$(hy2_role_resolve)" "client"
eq "客户端推断写入记录" "$(cat "$INSTALL_DIR/role.txt")" "client"

# --- 8) 切换角色: 表格选服务端 → 记录更新 + HY2_ROLE_NEXT 置位 ---
HY2_ROLE_NEXT=""
out=$(printf '1\n' | { hy2_role_switch; echo "next=$HY2_ROLE_NEXT"; } 2>&1)
has "切换置 HY2_ROLE_NEXT" "$out" "next=server"
eq "切换更新记录" "$(cat "$INSTALL_DIR/role.txt")" "server"
# 切换选 0 不改记录
HY2_ROLE_NEXT=""
printf '0\n' | hy2_role_switch >/dev/null 2>&1
eq "切换取消不改记录" "$(cat "$INSTALL_DIR/role.txt")" "server"

# --- 9) install.sh: 有记录不问 / 推断 / 显式覆盖 (隔离根, 非交互) ---
# server.sh/client.sh 入口会进菜单: 用假菜单? install 末尾 exec 入口脚本,
# 隔离根里入口是真面板菜单, 给 stdin 0 让菜单返回退出; 断言不出现角色提问。
run_install() { # $1=stdin $2...=参数; 输出合并
    local input="$1"; shift
    printf '%s' "$input" | HY2_INSTALL_ROOT="$TMP/inst" HY2_ETC="$TMP/inst-etc" \
        HY2_SHIM="$TMP/bin/catmihy2" HY2_UNIT_DIR="$TMP/units" \
        bash "$REPO/install.sh" --skip-kernel "$@" 2>&1
}
mkdir -p "$TMP/inst" "$TMP/inst-etc"
printf 'server\n' > "$TMP/inst/role.txt"
out=$(run_install '0\n')
has "install 有记录直达提示" "$out" "已记住角色: 服务端"
hasnt "install 有记录不问角色" "$out" "选择角色 [1-2"
eq "install 更新不覆盖记录" "$(cat "$TMP/inst/role.txt")" "server"

out=$(run_install '0\n' client)
eq "install 显式 client 覆盖记录" "$(cat "$TMP/inst/role.txt")" "client"

rm -f "$TMP/inst/role.txt"
printf 'listen: :19525\n' > "$TMP/inst-etc/node1.yaml"
out=$(run_install '0\n')
has "install 按资产推断提示" "$out" "按现有资产推断角色: 服务端"
hasnt "install 推断不问角色" "$out" "选择角色 [1-2"
eq "install 推断写入记录" "$(cat "$TMP/inst/role.txt")" "server"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

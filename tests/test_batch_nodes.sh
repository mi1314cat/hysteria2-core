#!/usr/bin/env bash
# 表格选择 + 批量删除回归 (2027-01-02 陈平: 选择处没表难看/无批量删除)
# 隔离目录造假节点, 不动现网: HY2_ETC/NODES_OUT_DIR 全指临时目录。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-batch.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3')"; }

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc/hysteria"
INSTALL_DIR="$TMP/root/catmi/hy2"
NODES_OUT_DIR="$TMP/nodes"
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$NODES_OUT_DIR"
for n in alpha beta gamma delta; do
    cat > "$HY2_ETC/$n.yaml" <<EOF
listen: :19001
tls:
  cert: $TMP/c.crt
  key: $TMP/c.key
auth:
  type: password
  password: testpass123
masquerade:
  type: proxy
  proxy:
    url: https://example.com
EOF
    mkdir -p "$NODES_OUT_DIR/$n"
    echo "share-$n" > "$NODES_OUT_DIR/$n/share.txt"
done
# default 节点 (config.yaml) 同样可删 (陈平 2027-01-02)
cp "$HY2_ETC/alpha.yaml" "$HY2_ETC/config.yaml"

# --- 多选解析 ---
sel=$(parse_node_selection "1,3,5-7" 7 | paste -sd, -)
[[ "$sel" == "1,3,5,6,7" ]] && ok "多选解析 1,3,5-7" || bad "多选解析 1,3,5-7 (得 $sel)"
sel=$(parse_node_selection "3 1 3" 7 | paste -sd, -)
[[ "$sel" == "1,3" ]] && ok "多选去重排序" || bad "多选去重排序 (得 $sel)"
parse_node_selection "9" 7 >/dev/null 2>&1; [[ $? -eq 1 ]] && ok "越界拒绝" || bad "越界拒绝"
parse_node_selection "abc" 7 >/dev/null 2>&1; [[ $? -eq 1 ]] && ok "非法拒绝" || bad "非法拒绝"
parse_node_selection "0" 7 >/dev/null 2>&1; [[ $? -eq 2 ]] && ok "0=取消" || bad "0=取消"

# --- 表格渲染 (列表/选择共用) ---
scan_nodes
out=$(node_table_render)
has "表格表头" "$out" "编号"
has "表格含节点" "$out" "alpha"
has "表格总数" "$out" "共 5 个节点"
out2=$(node_list)
has "node_list 走表格" "$out2" "混淆 / 伪装"

# --- node_pick 表格选择 ---
picked=$(printf '2\n' | node_pick 2>"$TMP/pick.err")
[[ "$picked" == "alpha" ]] && ok "node_pick 编号选" || bad "node_pick 编号选 (得 $picked)"
has "node_pick 显示表格" "$(cat "$TMP/pick.err")" "编号"

# --- 批量删除: 选 beta+delta (编号 3,5), 确认 Y ---
printf '3,4\ny\n' | node_batch_delete > "$TMP/del.out" 2>&1
[[ ! -f "$HY2_ETC/beta.yaml" && ! -f "$HY2_ETC/delta.yaml" ]] \
  && ok "批量删除删掉选中" || bad "批量删除删掉选中"
[[ -f "$HY2_ETC/alpha.yaml" && -f "$HY2_ETC/gamma.yaml" && -f "$HY2_ETC/config.yaml" ]] \
  && ok "未选/default 保留" || bad "未选/default 保留"
[[ ! -d "$NODES_OUT_DIR/beta" ]] && ok "导出目录联动删除" || bad "导出目录联动删除"
has "批量删除报结果" "$(cat "$TMP/del.out")" "删除完成: 成功 2 个"

# --- 批量删除: 回车=N 不删 ---
printf '2\n\n' | node_batch_delete > "$TMP/del2.out" 2>&1
[[ -f "$HY2_ETC/alpha.yaml" ]] && ok "回车=N 不删除" || bad "回车=N 不删除"

# --- 删除 default: 回车=N 不删, Y 删且备份明示, 其他节点保留 ---
mkdir -p "$NODES_OUT_DIR/default"; echo share-default > "$NODES_OUT_DIR/default/share.txt"
printf '1\n\n' | node_batch_delete > "$TMP/del3.out" 2>&1
[[ -f "$HY2_ETC/config.yaml" ]] && ok "default 回车=N 不删" || bad "default 回车=N 不删"
printf '1\ny\n' | node_batch_delete > "$TMP/del4.out" 2>&1
[[ ! -f "$HY2_ETC/config.yaml" ]] && ok "default 可删除" || bad "default 可删除"
[[ ! -d "$NODES_OUT_DIR/default" ]] && ok "default 导出目录联动删除" || bad "default 导出目录联动删除"
[[ -f "$HY2_ETC/alpha.yaml" && -f "$HY2_ETC/gamma.yaml" ]] && ok "删 default 不误伤其他节点" || bad "删 default 不误伤其他节点"
has "default 删除备份明示" "$(cat "$TMP/del4.out")" "备份:"
scan_nodes
[[ " ${NODE_NAMES[*]} " != *" default "* ]] && ok "删后列表无 default" || bad "删后列表无 default"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

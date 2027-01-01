#!/usr/bin/env bash
# T-044 P1 回归: 出口进节点流程 / 高级默认值 Y/N / 导出合并只问 v4/v6
# 手法: 伪根 HY2_ROOT + 假 systemctl, 只 source 面板函数, 不碰真 systemd/现网。
# 跑法: bash tests/test_t044_p1.sh (需 root, 面板开头有 root 检查)
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
PANEL="$REPO/hy2-panel-b.sh"
[[ "${EUID:-$(id -u)}" -ne 0 ]] && { echo "[SKIP] 需要 root"; exit 0; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-t044.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
eq()  { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (want=$3 got=$2)"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3')"; }
hasnt(){ [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1 (不该有 '$3')"; }

# ---- 伪根布局 (与 hy2-cli HY2_ROOT 口径一致)
export HY2_ROOT="$TMP/root"
ETC="$HY2_ROOT/etc/hysteria"
INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"
mkdir -p "$ETC" "$INSTALL_DIR" "$TMP/bin" "$TMP/out"
ln -s "$REPO/hy2-panel-b.sh" "$INSTALL_DIR/hy2-panel-b.sh"
ln -s "$REPO/hy2-panel-b.sh" "$INSTALL_DIR/hy2-panel-b.sh"
ln -s "$REPO/src" "$INSTALL_DIR/src"
export INSTALL_DIR HY2_ETC="$ETC" HY2_SERVICE_USER=root
export HY2_EXPORT_IPV4="198.51.100.10" HY2_EXPORT_IPV6="2001:db8::10"
unset HY2_WARP_CORE_BIN HY2_ADV_DEFAULTS_FILE || true

cat > "$TMP/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  is-active) echo "${FAKE_UNIT_STATE:-active}"; [[ "${FAKE_UNIT_STATE:-active}" == "active" ]] ;;
  show)
    case "$*" in
      *ActiveState*) echo "${FAKE_UNIT_STATE:-active}" ;;
      *SubState*) [[ "${FAKE_UNIT_STATE:-active}" == "active" ]] && echo running || echo dead ;;
      *MainPID*) [[ "${FAKE_UNIT_STATE:-active}" == "active" ]] && echo 4242 || echo 0 ;;
      *) echo "" ;;
    esac ;;
  *) exit 0 ;;
esac
FAKE
cat > "$TMP/bin/journalctl" <<'FAKE'
#!/usr/bin/env bash
echo "fake journal line"
FAKE
chmod +x "$TMP/bin/systemctl" "$TMP/bin/journalctl"
export PATH="$TMP/bin:$PATH"

openssl req -x509 -nodes -newkey rsa:2048 -keyout "$TMP/example.com.key" \
  -out "$TMP/example.com.crt" -subj "/CN=example.com" \
  -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1

cat > "$ETC/alpha.yaml" <<YAML
listen: ":10001"
tls:
  cert: $TMP/example.com.crt
  key: $TMP/example.com.key
auth:
  type: password
  password: test-auth-value-123
masquerade:
  type: proxy
  proxy:
    url: https://example.com
    rewriteHost: true
obfs:
  type: gecko
  gecko:
    password: test-obfs-value-456
quic:
  maxIdleTimeout: 30s
  disablePathMTUDiscovery: false
YAML
sed 's/10001/10002/' "$ETC/alpha.yaml" > "$ETC/beta.yaml"
# beta 已有落地 → 出口菜单应出现 3) 落地, 列表标落地
cat > "$INSTALL_DIR/warp.json" <<'JSON'
{"version":1,"marked_nodes":[],"pending_nodes":[],"domains":[],"fail_open":true,
 "landing_failover":true,"auto_install":true,
 "landing_nodes":{"beta":{"addr":"198.51.100.20:1080"}},
 "feeder_port":19093,"probe_port":19094,"clash_port":19095,"clash_secret":""}
JSON
chmod 600 "$INSTALL_DIR/warp.json"

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$ETC"; INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"; NODES_OUT_DIR="$TMP/out"

# ================= 1) 高级默认值预设 (Y/N+数字, 持久化 0600) =================
out=$(printf 'Y\nY\n1\nN\nN\nN\n\n\nY\n1\nN\n\nN\n2\n1\n' | adv_defaults_menu 2>&1)
has "默认值菜单标注只影响新建" "$out" "只影响之后新建的节点"
has "默认值保存成功" "$out" "高级默认值已保存"
hasnt "默认值流程不手打 true/false" "$out" "true/false"
[[ -f "$INSTALL_DIR/advanced-defaults.env" ]] && ok "默认值文件落盘" || bad "默认值文件没落盘"
eq "默认值文件 0600" "$(stat -c %a "$INSTALL_DIR/advanced-defaults.env")" "600"
load_adv_defaults
eq "默认混淆开已持久化" "$ADV_OBFS_ENABLED" "true"
eq "默认嗅探开已持久化" "$ADV_SNIFF" "true"
eq "默认拥塞 BBR 已持久化" "$ADV_CONGESTION" "bbr"
apply_adv_defaults
[[ -n "$OBFS_PASSWORD" ]] && ok "新节点吃默认混淆 (生成密码)" || bad "新节点没吃默认混淆"
eq "新节点吃默认拥塞" "$SRV_CONGESTION" "bbr"
# 改默认不动已快照的变量 (老节点不动的机制)
sed -i "s/OBFS_ENABLED='true'/OBFS_ENABLED='false'/" "$INSTALL_DIR/advanced-defaults.env"
[[ -n "$OBFS_PASSWORD" ]] && ok "改默认不回写已建节点快照" || bad "改默认动了已建节点"
load_adv_defaults; apply_adv_defaults
eq "再建新节点吃新默认 (混淆关)" "$OBFS_PASSWORD" ""

# ================= 2) 出口选择: WARP 未装 → pending 不假成功 =================
out=$(printf '2\nN\n' | { ask_node_egress "直连" 2>&1; echo "choice=$EGRESS_CHOICE"; })
has "WARP 未装明说" "$out" "WARP 还没装好"
has "选 N 记 pending" "$out" "choice=warp-pending"
has "pending 明说走直连" "$out" "当前走直连"
apply_node_egress alpha warp-pending
eq "列表标签 WARP待定" "$(hy2_egress_label alpha)" "WARP待定"
eq "beta 标签落地" "$(hy2_egress_label beta)" "落地"
out=$(INSTALL_DIR="$INSTALL_DIR" HY2_ETC="$ETC" python3 "$REPO/src/warp.py" status --json)
has "warp status 报 pending_nodes" "$out" '"pending_nodes": ["alpha"]'
hasnt "pending 不冒充已标记" "$out" '"marked_nodes": ["alpha"]'

# 有落地时出口菜单出现 3, 选落地复用已有地址
out=$(printf '3\n' | { ask_node_egress "直连" 2>&1; echo "choice=$EGRESS_CHOICE addr=$EGRESS_LANDING_ADDR"; })
has "有落地才显示落地选项" "$out" "3) 落地链出口"
has "选落地复用已有地址" "$out" "choice=landing addr=198.51.100.20:1080"

# ================= 3) 修改节点第一项改出口 (不只 default) =================
out=$(printf '1\n1\n1\n0\n' | node_modify_menu 2>&1)
has "修改菜单第一项改出口" "$out" "1. 改出口"
has "改出口结果回显" "$out" "WARP待定 → 直连"
eq "alpha 已回直连" "$(hy2_egress_label alpha)" "直连"

# ================= 4) 列表出口列 + 混淆真实类型 =================
out=$(node_list 2>&1)
has "列表有出口列" "$out" "出口:"
has "列表落地可见" "$out" "落地"
has "列表混淆显示真实类型 gecko" "$out" "混淆: gecko"

# ================= 5) 导出合并: 只问 IPv4/IPv6 =================
export FAKE_UNIT_STATE=inactive
out=$(printf 'y\n2\n' | node_export_unified alpha 2>&1)
has "停用节点导出先提醒连不上" "$out" "现在连不上"
has "导出只问地址族" "$out" "用哪个地址连?"
has "IPv6 链接带方括号" "$out" "[2001:db8::10]:10001"
has "导出给分享链接" "$out" "hysteria2://"
has "导出给 mihomo 配置" "$out" "mihomo"
has "导出给 sing-box 配置" "$out" "sing-box"
has "导出完整凭据 (不脱敏)" "$out" "test-auth-value-123"
hasnt "导出不再问格式" "$out" "导出格式"
hasnt "导出不再问脱敏" "$out" "脱敏(默认)"
hasnt "导出文案不暴露内部名" "$out" "hy2-cli"

out=$(printf 'n\n' | node_export_unified alpha 2>&1)
has "停用节点可取消导出" "$out" "已取消导出"
hasnt "取消不给链接" "$out" "hysteria2://"

export FAKE_UNIT_STATE=active
out=$(printf '1\n' | node_export_unified alpha 2>&1)
has "IPv4 链接地址正确" "$out" "198.51.100.10:10001"
hasnt "IPv4 不带方括号" "$out" "[198.51.100.10]"

# 9/10 旧入口跳转同一路径
out=$(printf '1\n1\n' | node_export_menu 2>&1)
has "旧 9 入口提示已合并" "$out" "已合并到 多节点管理→6"
has "旧 9 入口仍能导出" "$out" "hysteria2://"

# ================= 6) 单节点高级编辑短输入 =================
out=$(printf '1\nY\n1\nN\n\nN\n' | FAKE_UNIT_STATE=active node_advanced_edit alpha 2>&1)
has "高级编辑保存成功" "$out" "高级设置已写入"
hasnt "高级编辑不手打 true/false" "$out" "true/false"
eq "混淆类型已改 salamander" "$(node_get "$ETC/alpha.yaml" obfs_type)" "salamander"
out=$(printf '1\nN\nN\n\nN\n' | FAKE_UNIT_STATE=active node_advanced_edit alpha 2>&1)
has "关混淆明说列表显示无" "$out" "混淆: 无"
eq "关混淆后配置无 obfs 密码" "$(node_get "$ETC/alpha.yaml" obfs_pw)" ""


# ================= 8) 新增节点全流程 stdin: 选 WARP待定 + 高级选 N =================
export NODE_PUBLIC_IP="198.51.100.10" FAKE_UNIT_STATE=active
out=$(printf 'gamma\n1\n1\n\nN\nN\n2\nN\nN\nN\n' | node_add 2>&1)
has "新增流程出现出口选择" "$out" "出口选择"
has "新增流程高级只问一句" "$out" "修改高级配置?"
hasnt "新增流程不逐项问高级" "$out" "speedTest"
[[ -f "$ETC/gamma.yaml" ]] && ok "gamma 节点已创建" || bad "gamma 节点没创建"
eq "gamma 出口 WARP待定" "$(hy2_egress_label gamma)" "WARP待定"
eq "gamma 高级按默认混淆关" "$(node_get "$ETC/gamma.yaml" obfs_pw)" ""
has "创建结果回显出口" "$out" "出口      : WARP待定"

# ================= 7) 静态门禁: 菜单/node_add 文案 =================
menu_seg=$(sed -n '/^node_menu()/,/^}/p' "$PANEL" | grep -v '^[[:space:]]*#')
hasnt "多节点菜单不暴露内部名" "$menu_seg" "hy2-cli"
has "菜单 11 是高级默认值" "$menu_seg" "11. 高级设置默认值"
add_seg=$(sed -n '/^node_add()/,/^node_add_noninteractive/p' "$PANEL")
has "新增节点含出口选择" "$add_seg" "ask_node_egress"
has "新增节点只问是否改高级" "$add_seg" "修改高级配置?"
hasnt "新增节点不再逐项手打 true/false" "$add_seg" "(true/false)"

echo "----------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

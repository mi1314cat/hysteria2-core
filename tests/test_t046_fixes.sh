#!/usr/bin/env bash
# T-046 回归: EOF取消 / 出口四态互斥 / 高级编辑保注释 / 证书配对与未生效 /
# pending不假成功 / 导出地址严格校验 / mimic目录冒充 / 自由文本YAML转义
# 手法: 伪根 HY2_ROOT + 假 systemctl, 只 source 面板函数, 不碰真 systemd/现网。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
PANEL="$REPO/hy2-panel-b.sh"
[[ "${EUID:-$(id -u)}" -ne 0 ]] && { echo "[SKIP] 需要 root"; exit 0; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-t046.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
eq()  { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (want=$3 got=$2)"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3': $2)"; }
hasnt(){ [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1 (不该有 '$3')"; }

export HY2_ROOT="$TMP/root"
ETC="$HY2_ROOT/etc/hysteria"
INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"
mkdir -p "$ETC" "$INSTALL_DIR" "$TMP/bin" "$TMP/out"
ln -s "$REPO/hy2-panel-b.sh" "$INSTALL_DIR/hy2-panel-b.sh"
ln -s "$REPO/hy2-panel-b.sh" "$INSTALL_DIR/hy2-panel-b.sh"
ln -s "$REPO/src" "$INSTALL_DIR/src"
export INSTALL_DIR HY2_ETC="$ETC" HY2_SERVICE_USER=root
export HY2_WARP_FEEDER_MODE=off
export HY2_EXPORT_IPV4=198.51.100.10 HY2_EXPORT_NO_PROBE=1
unset HY2_WARP_CORE_BIN HY2_ADV_DEFAULTS_FILE HY2_MIMIC_BIN || true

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

mknode() { # name port
cat > "$ETC/$1.yaml" <<YAML
listen: ":$2"
tls:
  cert: $TMP/example.com.crt
  key: $TMP/example.com.key
auth:
  type: password
  password: test-auth-value-123
masquerade:
  type: string
  string:
    content: "Hello: world"
    headers:
      x-custom: keepme
    statusCode: 418
obfs:
  type: gecko
  gecko:
    password: test-obfs-value-123
    minPaddingSize: 111
    maxPaddingSize: 222
acl:
  inline:
    # HY2-WARP-OWNED-BEGIN
    - warp_feeder(all)
    # HY2-WARP-OWNED-END
    - direct(all)
outbounds:
  # HY2-WARP-OWNED-BEGIN
  - name: warp_feeder
    type: socks5
    socks5:
      addr: 127.0.0.1:19093
  # HY2-WARP-OWNED-END
quic:
  initStreamReceiveWindow: 8388608
  maxIdleTimeout: 45s
  disablePathMTUDiscovery: true
YAML
}
mknode alpha 10001
mknode beta 10002
mknode gamma 10003
echo '{}' > "$INSTALL_DIR/warp-feeder.json"; chmod 600 "$INSTALL_DIR/warp-feeder.json"

sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$ETC"; INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"; NODES_OUT_DIR="$TMP/out"

set_warp() { printf '%s' "$1" > "$INSTALL_DIR/warp.json"; chmod 600 "$INSTALL_DIR/warp.json"; }

# ================= 1) EOF != 回车 =================
out=$(printf '' | { ask_yn "q?" true; echo "rc=$?"; } 2>&1); has "ask_yn EOF 取消 rc2" "$out" "rc=2"
out=$(printf '\n' | { ask_yn "q?" true; echo "rc=$? yn=$ASK_YN"; } 2>&1); has "ask_yn 回车=默认" "$out" "rc=0 yn=true"
out=$(printf '' | { ask_choice "q?" 3 2; echo "rc=$?"; } 2>&1); has "ask_choice EOF 取消 rc2" "$out" "rc=2"
out=$(printf '\n' | { ask_choice "q?" 3 2; echo "rc=$? c=$ASK_CHOICE"; } 2>&1); has "ask_choice 回车=默认" "$out" "rc=0 c=2"
out=$(printf '' | { ask_text "q?" def; echo "rc=$?"; } 2>&1); has "ask_text EOF 取消 rc2" "$out" "rc=2"
out=$(printf '\n' | { ask_text "q?" def; echo "rc=$? t=$ASK_TEXT"; } 2>&1); has "ask_text 回车=默认" "$out" "rc=0 t=def"
# 高级默认值菜单 EOF 不落盘
rm -f "$INSTALL_DIR/advanced-defaults.env"
out=$(printf '' | adv_defaults_menu 2>&1)
[[ ! -f "$INSTALL_DIR/advanced-defaults.env" ]] && ok "默认值菜单 EOF 不落盘" || bad "默认值菜单 EOF 落盘了"
# node_add EOF 立即取消: 无节点文件无自签孤儿
out=$(printf '' | node_add 2>&1)
has "node_add EOF 取消" "$out" "EOF"
[[ -z "$(ls "$ETC" | grep -E '^hnode' || true)" ]] && ok "node_add EOF 无节点/证书孤儿" || bad "node_add EOF 留了文件: $(ls "$ETC")"
# 出口选择 EOF 不死循环
out=$(timeout 5 bash -c 'printf "" | { ask_node_egress "直连"; echo rc=$?; }' 2>&1)
# 上面子 shell 没 source 函数, 改在本进程测:
out=$(printf '' | { ask_node_egress "直连"; echo "rc=$?"; } 2>&1); has "出口选择 EOF 取消" "$out" "rc=1"

# ================= 2) 出口四态互斥 =================
# marked+landing 并存选直连必须真直连
set_warp '{"version":1,"marked_nodes":["alpha"],"pending_nodes":[],"domains":[],"landing_nodes":{"alpha":{"addr":"198.51.100.20:1080"}}}'
apply_node_egress alpha direct >/dev/null 2>&1; rc=$?
eq "marked+landing 选直连成功" "$rc" "0"
eq "marked+landing 选直连真直连" "$(hy2_egress_label alpha)" "直连"
eq "直连后三层全清" "$(hy2_egress_sets alpha)" ""
# 无落地时菜单不显示 3) 落地 (空列表 bug)
set_warp '{"version":1,"marked_nodes":[],"pending_nodes":[],"domains":[],"landing_nodes":{}}'
out=$(printf '1\n' | { ask_node_egress "直连" 2>&1; echo "choice=$EGRESS_CHOICE"; })
hasnt "无落地不显示落地选项" "$out" "3) 落地"
has "无落地选直连" "$out" "choice=direct"
# warp.py 层: landing 清 marked、mark 清 landing、pending 已 marked 不报待定、落地复用 auth
echo '{}' > "$INSTALL_DIR/warp-feeder.json"; chmod 600 "$INSTALL_DIR/warp-feeder.json"
out=$(INSTALL_DIR="$INSTALL_DIR" HY2_ETC="$ETC" HY2_ROOT="$HY2_ROOT" python3 - "$REPO" <<'PY' 2>&1
import importlib.util, json, os, sys
from types import SimpleNamespace
spec = importlib.util.spec_from_file_location("warp", sys.argv[1] + "/src/warp.py")
w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
w.ensure = lambda env, data=None: {"installed": True, "registered": True}
env = w.Env()
def cmd(action, target, value, **kw):
    return w.cmd_warp(env, SimpleNamespace(action=action, target=target,
                                           value=value, no_restart=True, **kw))
# beta 落地带 auth
cmd("landing", "beta", "198.51.100.20:1080", user="u1", password="p1")
# gamma 复用同一落地地址不给 auth -> 不抹用户名密码
cmd("landing", "gamma", "198.51.100.20:1080")
st = w.load_state(env)
print("gamma_auth", st["landing_nodes"]["gamma"].get("username"))
# gamma 选 WARP -> landing 残留清掉
cmd("mark", "gamma", "on")
st = w.load_state(env)
print("gamma_after_mark", "gamma" in st["marked_nodes"], "gamma" in st["landing_nodes"])
# 已 marked 再 pending -> 不报待定
rc, code, msg, d = cmd("pending", "gamma", "on")
print("pending_marked", d.get("pending"), msg)
# beta 选落地后 marked 残留清: 先 mark beta 再 landing
cmd("mark", "beta", "on")
cmd("landing", "beta", "198.51.100.21:1080")
st = w.load_state(env)
print("beta_after_landing", "beta" in st["marked_nodes"], "beta" in st["landing_nodes"],
      st["landing_nodes"]["beta"].get("username"))
PY
)
has "落地复用不抹 auth" "$out" "gamma_auth u1"
has "选 WARP 清 landing 残留" "$out" "gamma_after_mark True False"
has "已 marked 不报待定" "$out" "pending_marked False"
has "选落地清 marked 残留" "$out" "beta_after_landing False True"

# ================= 5) pending/ghost =================
# 同名重建不继承 ghost: warp.json 有 delta pending, 节点文件不存在
set_warp '{"version":1,"marked_nodes":[],"pending_nodes":["delta"],"domains":[],"landing_nodes":{}}'
MIMIC_ENABLED=false
node_add_noninteractive delta example.com "" "" 10009; rc=$?
eq "非交互建 delta 成功" "$rc" "0"
eq "同名重建不继承 ghost pending" "$(hy2_egress_label delta)" "直连"
# 新建选直连清残留: epsilon ghost marked, node_add 全流程选直连
set_warp '{"version":1,"marked_nodes":["epsilon"],"pending_nodes":[],"domains":[],"landing_nodes":{}}'
export NODE_PUBLIC_IP="198.51.100.10" FAKE_UNIT_STATE=active
out=$(printf 'epsilon\n1\n1\n\nN\nN\n1\nN\n\n' | node_add 2>&1)
[[ -f "$ETC/epsilon.yaml" ]] && ok "epsilon 已创建" || bad "epsilon 没创建: $out"
eq "新建选直连清 ghost marked" "$(hy2_egress_label epsilon)" "直连"

# ================= 3) 高级编辑保注释/当前值 =================
set_warp '{"version":1,"marked_nodes":["alpha"],"pending_nodes":[],"domains":[],"landing_nodes":{}}'
# 全回车保持: masq string(3) content回车, obfs Y gecko(2), mimic N, quic回车, pmtu回车
out=$(printf '3\n\nY\n2\nN\n\n\n' | FAKE_UNIT_STATE=active node_advanced_edit alpha 2>&1)
has "高级编辑全回车保存" "$out" "高级设置已写入"
has "WARP marker 注释保留" "$(cat "$ETC/alpha.yaml")" "HY2-WARP-OWNED-BEGIN"
has "masq string 当前值保持" "$(cat "$ETC/alpha.yaml")" "Hello: world"
has "masq headers 保持" "$(cat "$ETC/alpha.yaml")" "x-custom"
has "gecko padding 保持" "$(cat "$ETC/alpha.yaml")" "minPaddingSize: 111"
has "quic 其它键保持" "$(cat "$ETC/alpha.yaml")" "initStreamReceiveWindow"
python3 -c "import yaml; yaml.safe_load(open('$ETC/alpha.yaml'))" && ok "高级编辑后 YAML 合法" || bad "高级编辑后 YAML 坏了"
[[ -z "$(ls -a "$ETC" | grep adv-bak || true)" ]] && ok "成功后备份已清理" || bad "备份残留"
# 重启失败恢复备份: 假 systemctl is-active 恒 failed -> node_ctl_core restart 失败
cp "$ETC/alpha.yaml" "$TMP/alpha-before.yaml"
out=$(printf '1\nN\nN\n\nN\n' | FAKE_UNIT_STATE=failed node_advanced_edit alpha 2>&1)
has "重启失败恢复原配置" "$out" "已恢复修改前配置"
cmp -s "$ETC/alpha.yaml" "$TMP/alpha-before.yaml" && ok "恢复后与修改前逐字节一致" || bad "恢复后配置不一致"

# ================= 4) 证书配对/未生效/软链/ask_cert =================
CERT="$TMP/certs"; mkdir -p "$CERT"/{valid,other,le/live/example.com}
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$CERT/valid/key.pem" -out "$CERT/valid/cert.pem" \
  -days 56 -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" >/dev/null 2>&1
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$CERT/other/key.pem" -out "$CERT/other/cert.pem" \
  -days 56 -subj "/CN=other.example.com" >/dev/null 2>&1
# 别人的 key 放同目录冒充
cp "$CERT/other/key.pem" "$CERT/valid/privkey.pem"
cert_classify "$CERT/valid/cert.pem" "$CERT/other/key.pem"; rc=$?
eq "显式给错 key 报不配对" "$CERT_CLASS" "keymismatch"
eq "find_key 不配别人的 key" "$(find_key_for_cert "$CERT/valid/cert.pem")" "$CERT/valid/key.pem"
rm "$CERT/valid/key.pem"
eq "只有别人的 key 时 find_key 为空" "$(find_key_for_cert "$CERT/valid/cert.pem")" ""
cert_classify "$CERT/valid/cert.pem" auto
eq "只有别人的 key 分类 nokey" "$CERT_CLASS" "nokey"
# 未生效证书 (openssl ca startdate 未来)
mkdir -p "$CERT/ca/newcerts"; cd "$CERT/ca" || exit 1
touch index.txt; echo 1000 > serial
cat > ca.cnf <<'EOF'
[ca]
default_ca=CA_default
[CA_default]
database=index.txt
serial=serial
new_certs_dir=newcerts
private_key=ca.key
certificate=ca.crt
default_md=sha256
policy=policy_any
unique_subject=no
[policy_any]
commonName=supplied
[req]
distinguished_name=dn
[dn]
[v3]
subjectAltName=DNS:example.com
basicConstraints=critical,CA:FALSE
EOF
openssl req -x509 -newkey rsa:2048 -keyout ca.key -out ca.crt -days 3650 -nodes \
  -subj "/CN=Test CA" -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
openssl req -newkey rsa:2048 -keyout "$CERT/future.key" -out leaf.csr -nodes -subj "/CN=example.com" >/dev/null 2>&1
mkdir -p "$CERT/future"
openssl ca -batch -config ca.cnf -in leaf.csr -out "$CERT/future/cert.pem" \
  -startdate 20280101000000Z -enddate 20290101000000Z -extensions v3 >/dev/null 2>&1
cp "$CERT/future.key" "$CERT/future/key.pem"
cd "$TMP" || exit 1
cert_classify "$CERT/future/cert.pem" auto; rc=$?
eq "未生效证书分类 notyet" "$CERT_CLASS" "notyet"
eq "未生效返回码 5" "$rc" "5"
# LE 软链扫描: live/example.com/fullchain.pem -> ../../archive/...
mkdir -p "$CERT/le/archive/example.com"
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$CERT/le/archive/example.com/privkey1.pem" \
  -out "$CERT/le/archive/example.com/fullchain1.pem" -days 56 -subj "/CN=example.com" \
  -addext "subjectAltName=DNS:example.com" -addext "basicConstraints=critical,CA:FALSE" >/dev/null 2>&1
ln -s ../../archive/example.com/fullchain1.pem "$CERT/le/live/example.com/fullchain.pem"
ln -s ../../archive/example.com/privkey1.pem "$CERT/le/live/example.com/privkey.pem"
HY2_CERT_SCAN_DIRS="$CERT/le/live" scan_certs >/dev/null 2>&1
joined=$(printf '%s\n' "${FOUND_CERTS[@]}")
has "LE 软链证书被扫到" "$joined" "example.com/fullchain.pem"
# ask_cert: 非法重问后 0 返回, 不取陈旧全局; EOF 取消
CERT_PATH="/stale/path.crt"; KEY_PATH="/stale/path.key"; MASQ_DOMAIN="example.com"
out=$(printf '9\n0\n' | { ask_cert example.com; echo "rc=$? cert=$CERT_PATH"; } 2>&1)
has "ask_cert 非法重问 0 返回" "$out" "rc=1"
hasnt "ask_cert 不取陈旧全局" "$out" "cert=/stale/path.crt"
out=$(printf '' | { ask_cert example.com; echo "rc=$?"; } 2>&1)
has "ask_cert EOF 取消 rc2" "$out" "rc=2"

# ================= 6) 导出地址严格校验 =================
hy2_is_public_ip "999.1.1.1" 4 && bad "999 地址应拒绝" || ok "999 地址拒绝"
hy2_is_public_ip ":::" 6 && bad "::: 应拒绝" || ok "::: 拒绝"
hy2_is_public_ip "192.168.1.1" 4 && bad "私网应拒绝" || ok "私网拒绝"
hy2_is_public_ip "fd00::1" 6 && bad "ULA 应拒绝" || ok "ULA 拒绝"
hy2_is_public_ip "fe80::1" 6 && bad "链路本地应拒绝" || ok "链路本地拒绝"
hy2_is_public_ip "198.51.100.10" 4 && ok "文档段测试地址放行" || bad "文档段应放行"
out=$(HY2_EXPORT_IPV4="192.168.1.1" detect_export_host 4 2>/dev/null); rc=$?
# 环境注入私网时应继续探测, 探测结果若有也必须是公网; 无公网则 rc1
if [[ $rc -eq 0 ]]; then
  hy2_is_public_ip "$out" 4 && ok "导出探测不回退私网" || bad "导出探测回退了私网: $out"
else
  ok "导出探测不到公网如实失败"
fi

out=$(bash "$REPO/hy2-panel-b.sh" server node export --name alpha --host 999.1.1.1 --json 2>/dev/null); rc=$?
eq "hy2-cli --host 999 退出 2" "$rc" "2"
out=$(bash "$REPO/hy2-panel-b.sh" server node export --name alpha --host ::: --json 2>/dev/null); rc=$?
eq "hy2-cli --host ::: 退出 2" "$rc" "2"

# ================= 7) mimic 目录冒充 / 非法参数 =================
mkdir -p "$TMP/fakebin/mimic"
out=$(HY2_MIMIC_PATH="$TMP/fakebin" bash -c '
  sed "/^main \"\\\$@\"$/d" "'"$PANEL"'" > "'"$TMP"'/p2.sh"; source "'"$TMP"'/p2.sh"
  mimic_precheck "" && echo PRECHECK-OK || echo "PRECHECK-FAIL $MIMIC_ERR"' 2>&1)
has "mimic 目录冒充被拒绝" "$out" "PRECHECK-FAIL"
out=$(HY2_MIMIC_PATH="$TMP/fakebin" bash "$REPO/hy2-panel-b.sh" server node create --name zeta --port 10010 --domain example.com --mimic true --json 2>/dev/null); rc=$?
eq "hy2-cli mimic 目录冒充退出 7" "$rc" "7"
out=$(bash "$REPO/hy2-panel-b.sh" server node create --name zeta --port 10010 --domain example.com --mimic banana --json 2>/dev/null); rc=$?
eq "hy2-cli --mimic 非法值退出 2" "$rc" "2"
has "hy2-cli --mimic 非法值报参数错" "$out" "INVALID_ARGUMENT"
MIMIC_ENABLED=banana
node_add_noninteractive zeta example.com "" "" 10010 2>/dev/null; rc=$?
eq "面板机器入口 --mimic 非法值返回 2" "$rc" "2"
[[ ! -f "$ETC/zeta.yaml" ]] && ok "非法 mimic 不建节点" || bad "非法 mimic 建了节点"
MIMIC_ENABLED=false

# ================= 8) 自由文本 YAML 转义 =================
load_adv_defaults
ADV_MASQ_TYPE=string; ADV_MASQ_STRING='Hello: world # "quoted"'
apply_adv_defaults
MASQ_DOMAIN="example.com"; CERT_PATH="$TMP/example.com.crt"; KEY_PATH="$TMP/example.com.key"
AUTH_PASSWORD="test-auth"; PORT=10020; HOP_RANGE=""; ECH_ENABLED=false; ECH_PEM=""
OBFS_PASSWORD=""; MIMIC_ENABLED=false; SPEED_TEST=false; DISABLE_UDP=false
UDP_IDLE_TIMEOUT=""; RESOLVER="https://example.com/dns-query?x=1&y=2"; SNIFF=false
REALM_URI=""; REALM_STUN=""; SRV_CONGESTION=default; SRV_BW_UP=""; SRV_BW_DOWN=""
QUIC_MAX_IDLE_TIMEOUT="30s"; QUIC_DISABLE_PMTU=false
create_server_config "$TMP/free-text.yaml"
out=$(python3 -c "
import yaml
d = yaml.safe_load(open('$TMP/free-text.yaml'))
print(d['masquerade']['string']['content'])
print(d['resolver'])" 2>&1)
has "Hello: world 转义后可解析且值不变" "$out" 'Hello: world # "quoted"'

echo "----------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

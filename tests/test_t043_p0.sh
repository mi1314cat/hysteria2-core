#!/usr/bin/env bash
# T-043 P0 回归: mimic 门禁 / node_pick 0 返回 / 证书分类六用例 / 启动失败日志
# 手法: 假 systemctl/journalctl + HY2_MIMIC_PATH 指向空目录模拟无 mimic,
#       只 source 面板函数 (去掉 main), 不碰真 systemd/真节点。
# 跑法: bash tests/test_t043_p0.sh (需 root, 面板开头有 root 检查)
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
HY2CLI="$HERE/../hy2-panel-b.sh"
[[ "${EUID:-$(id -u)}" -ne 0 ]] && { echo "[SKIP] 需要 root"; exit 0; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-t043.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
eq()  { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (want=$3 got=$2)"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3': $2)"; }
hasnt(){ [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1 (不该有 '$3')"; }

# ---- 假 systemctl/journalctl + 假节点目录
mkdir -p "$TMP/bin" "$TMP/nodes" "$TMP/emptybin"
cat > "$TMP/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  is-active) echo "${FAKE_UNIT_STATE:-failed}"; [[ "${FAKE_UNIT_STATE:-failed}" == "active" ]] ;;
  show) echo "" ;;
  *) exit 0 ;;
esac
FAKE
cat > "$TMP/bin/journalctl" <<'FAKE'
#!/usr/bin/env bash
if [[ "${FAKE_JOURNAL:-ok}" == "empty" ]]; then exit 0; fi
echo "Jan 01 16:23:00 host hysteria[1]: FATAL failed to start mimic: mimic not found in PATH"
FAKE
chmod +x "$TMP/bin/systemctl" "$TMP/bin/journalctl"
export PATH="$TMP/bin:$PATH"
export HY2_MIMIC_PATH="$TMP/emptybin"   # 服务 PATH 里没有 mimic
unset HY2_MIMIC_BIN || true

cat > "$TMP/nodes/alpha.yaml" <<'YAML'
listen: :10001
tls:
  cert: /tmp/example.com.crt
  key: /tmp/example.com.key
auth:
  type: password
  password: example-password
YAML
cat > "$TMP/nodes/beta.yaml" <<'YAML'
listen: :10002
mimic:
  enabled: true
  interface: eth0
tls:
  cert: /tmp/example.com.crt
  key: /tmp/example.com.key
auth:
  type: password
  password: example-password
YAML

# ---- source 面板函数 (去掉 main 调用)
sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/nodes"; NODES_OUT_DIR="$TMP/out"; mkdir -p "$NODES_OUT_DIR"

# ================= 1) mimic 门禁 =================
MIMIC_ENABLED=true
out=$(printf '1\n' | { mimic_gate_interactive "" 2>&1; echo "rc=$? enabled=$MIMIC_ENABLED"; })
has "mimic 无二进制当场拦截并说明" "$out" "mimic 未安装"
has "选 1 关掉 mimic 继续" "$out" "rc=0 enabled=false"

MIMIC_ENABLED=true
out=$(printf '0\n' | { mimic_gate_interactive "" 2>&1; echo "rc=$? enabled=$MIMIC_ENABLED"; })
has "选 0 返回不保存" "$out" "rc=1 enabled=true"

MIMIC_ENABLED=true
out=$(printf '' | { mimic_gate_interactive "" 2>&1; echo "rc=$?"; })
has "EOF 默认取消不写坏配置" "$out" "rc=1"

# 非交互: mimic 缺失明确报错且不建节点文件
MIMIC_ENABLED=true; MIMIC_INTERFACE=eth0
node_add_noninteractive gamma example.com "" "" 10003 2>/dev/null; rc=$?
eq "非交互 mimic 缺失返回 7" "$rc" "7"
has "非交互报错点名 mimic" "${NI_ERR:-}" "mimic 未安装"
[[ ! -f "$TMP/nodes/gamma.yaml" ]] && ok "非交互拦截不留半成品节点" || bad "非交互拦截留了半成品"
MIMIC_ENABLED=false

# hy2-cli --mimic 临时拦截 (真跑 hy2-cli, 不碰 systemd: 拦截在 require 之前)
out=$(HY2_MIMIC_PATH="$TMP/emptybin" bash "$HY2CLI" server node create --name gamma --port 10003 --domain example.com --mimic true --json 2>/dev/null); rc=$?
eq "hy2-cli --mimic 缺失退出 7" "$rc" "7"
has "hy2-cli 报错 MISSING_DEPENDENCY" "$out" "MISSING_DEPENDENCY"

# 已有坏配置: validate 明确指出 mimic 缺失
out=$(validate_node_cfg "$TMP/nodes/beta.yaml" 2>&1); rc=$?
eq "坏 mimic 配置校验失败" "$rc" "1"
has "校验点名 mimic 缺失" "$out" "mimic 已启用但不可用"

# ================= 2) node_pick 0 返回 =================
out=$(printf '0\n' | node_pick 2>"$TMP/pick.err"); rc=$?
eq "node_pick 0 返回码 2 (取消)" "$rc" "2"
eq "node_pick 0 不选节点" "$out" ""
has "node_pick 显示 0 返回" "$(cat "$TMP/pick.err")" "0) 返回"
has "node_pick 列表标启动失败" "$(cat "$TMP/pick.err")" "启动失败"

out=$(printf '99\n1\n' | node_pick 2>/dev/null); rc=$?
eq "node_pick 选错重问后可选" "$out" "alpha"

# ================= 3) 启动失败诊断 =================
NODE_CTL_LOG_TAIL="FATAL failed to start mimic: mimic not found in PATH"
out=$(print_node_start_failure beta hysteria-server@beta.service 2>&1)
has "失败同屏打真实日志尾部" "$out" "mimic not found in PATH"
has "失败人话对应" "$out" "不是端口也不是证书"
hasnt "失败不再猜端口/证书" "$out" "常见原因"
hasnt "失败不再指错菜单号" "$out" "菜单9"

NODE_CTL_LOG_TAIL=""; FAKE_JOURNAL=empty
out=$(FAKE_JOURNAL=empty print_node_start_failure alpha hysteria-server@alpha.service 2>&1)
has "取不到日志如实说" "$out" "取不到该节点日志"
has "取不到日志给正确命令" "$out" "journalctl -u hysteria-server@alpha.service"

out=$(show_node_logs alpha 2>&1)
has "节点日志入口打日志" "$out" "mimic not found"

# ================= 4) 证书分类六用例 =================
CERT="$TMP/certs"; mkdir -p "$CERT"/{valid,expiring,expired,bundle,privkey,nokey,acme/example.com_ecc}
mkcert() { # dir days cn
  openssl req -x509 -newkey rsa:2048 -keyout "$1/key.pem" -out "$1/cert.pem" \
    -days "$2" -nodes -subj "/CN=$3" -addext "subjectAltName=DNS:$3" >/dev/null 2>&1
}
mkcert "$CERT/valid" 56 example.com
mkcert "$CERT/expiring" 1 example.com
# 过期证书: openssl ca 指定过去 enddate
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
openssl req -newkey rsa:2048 -keyout "$CERT/expired/key.pem" -out leaf.csr -nodes -subj "/CN=example.com" >/dev/null 2>&1
openssl ca -batch -config ca.cnf -in leaf.csr -out "$CERT/expired/cert.pem" \
  -startdate 20250101000000Z -enddate 20260101000000Z -extensions v3 >/dev/null 2>&1
# bundle: CA 在前、叶子在后 (旧逻辑只判第一张)
openssl req -newkey rsa:2048 -keyout "$CERT/bundle/key.pem" -out leaf2.csr -nodes -subj "/CN=example.com" >/dev/null 2>&1
openssl ca -batch -config ca.cnf -in leaf2.csr -out leaf2.crt -days 56 -extensions v3 >/dev/null 2>&1
cat ca.crt leaf2.crt > "$CERT/bundle/fullchain.pem"
cp ca.crt "$CERT/ca.crt"
cd "$TMP" || exit 1
# privkey.pem 配对 (letsencrypt 命名)
openssl req -x509 -newkey rsa:2048 -keyout "$CERT/privkey/privkey.pem" -out "$CERT/privkey/fullchain.pem" \
  -days 56 -nodes -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" >/dev/null 2>&1
# 无密钥
openssl req -x509 -newkey rsa:2048 -keyout "$TMP/nokey.key" -out "$CERT/nokey/cert.pem" \
  -days 56 -nodes -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" >/dev/null 2>&1
# acme 子目录
openssl req -x509 -newkey rsa:2048 -keyout "$CERT/acme/example.com_ecc/example.com.key" \
  -out "$CERT/acme/example.com_ecc/fullchain.cer" -days 56 -nodes -subj "/CN=example.com" \
  -addext "subjectAltName=DNS:example.com" -addext "basicConstraints=critical,CA:FALSE" >/dev/null 2>&1
echo "not a cert" > "$CERT/broken.pem"

cert_classify "$CERT/valid/cert.pem" auto; rc=$?
eq "用例1 有效证书 ok" "$CERT_CLASS" "ok"
has "用例1 显示路径/enddate/剩余天数" "$CERT_CLASS_DETAIL" "剩 5"
cert_classify "$CERT/expiring/cert.pem" auto; rc=$?
eq "用例2 <24h 临期不报过期" "$CERT_CLASS" "expiring"
eq "用例2 返回码 3" "$rc" "3"
cert_classify "$CERT/expired/cert.pem" auto; rc=$?
eq "用例3 已过期" "$CERT_CLASS" "expired"
cert_classify "$CERT/bundle/fullchain.pem" auto; rc=$?
eq "用例4 bundle 判叶子证书 ok" "$CERT_CLASS" "ok"
cert_classify "$CERT/privkey/fullchain.pem" auto; rc=$?
eq "用例5 privkey.pem 配对 ok" "$CERT_CLASS" "ok"
cert_classify "$CERT/nokey/cert.pem" auto; rc=$?
eq "用例6 无密钥 nokey 不报过期" "$CERT_CLASS" "nokey"
cert_classify "$CERT/broken.pem" auto; rc=$?
eq "不可读文件 unreadable" "$CERT_CLASS" "unreadable"
cert_classify "$CERT/valid/cert.pem" "$CERT/valid/key.pem"; rc=$?
eq "显式 key 路径 ok" "$CERT_CLASS" "ok"

# find_key 认 key.pem / privkey.pem
eq "find_key 认 key.pem" "$(find_key_for_cert "$CERT/valid/cert.pem")" "$CERT/valid/key.pem"
eq "find_key 认 privkey.pem" "$(find_key_for_cert "$CERT/privkey/fullchain.pem")" "$CERT/privkey/privkey.pem"

# acme 子目录递归扫描
HY2_CERT_SCAN_DIRS="$CERT/acme" scan_certs >/dev/null 2>&1
joined=$(printf '%s\n' "${FOUND_CERTS[@]}")
has "acme 子目录递归扫到" "$joined" "example.com_ecc/fullchain.cer"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

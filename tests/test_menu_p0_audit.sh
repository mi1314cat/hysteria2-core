#!/usr/bin/env bash
# 菜单审计 P0 回归 (2027-01-01 menu-audit §0-1..5):
#  1 relay_add EOF 死循环  2 modify_config 非2输入落改/假成功/明文回显
#  3 node_auth_manage 假成功/覆盖删空无提示/YAML重序列化抹marker/不提示重启
#  4 realms_create_node 只跑一遍 (核实)  5 shunt_clear 已加确认 (核实)
# 伪根 + 假 systemctl, 逐项喂 EOF/0/乱输/取消/确认, 断言哈希不变或真落盘。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd -- "$HERE/.." && pwd)"
PANEL="$REPO/hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-menu-p0.XXXXXX")" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
trap 'rm -rf "$TMP"' EXIT

ETC="$TMP/etc/hysteria"; INST="$TMP/root/catmi/hy2"
mkdir -p "$TMP/bin" "$ETC" "$INST"
cat > "$TMP/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  is-active) [[ "$*" == *--quiet* ]] && exit 0; echo active ;;
  is-enabled) echo enabled ;;
  status) echo "fake unit status active (running)" ;;
  list-units) echo "hysteria-server.service loaded active running" ;;
  show) case "$*" in *SubState*) echo running ;; *MainPID*) echo 4242 ;; *) echo active ;; esac ;;
  *) exit 0 ;;
esac
FAKE
printf '#!/usr/bin/env bash\necho "fake journal line"\n' > "$TMP/bin/journalctl"
chmod +x "$TMP/bin/"*
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$ETC/server.key" -out "$ETC/server.crt" \
  -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1

mk_default() {  # $1=port $2=pw $3=domain
  cat > "$ETC/config.yaml" <<EOF
listen: ":$1"
tls:
  cert: $ETC/server.crt
  key: $ETC/server.key
auth:
  type: password
  password: $2
masquerade:
  type: proxy
  proxy:
    url: https://$3
    rewriteHost: true
EOF
  cat > "$INST/config.yaml" <<EOF
proxies:
  - name: hy2
    type: hysteria2
    server: 198.51.100.10
    port: $1
    password: $2
    sni: $3
# hysteria2://$2@198.51.100.10:$1?sni=$3#hy2
EOF
}
mk_beta() {
  cat > "$ETC/beta.yaml" <<EOF
listen: ":10002"
tls:
  cert: $ETC/server.crt
  key: $ETC/server.key
auth:
  type: userpass
  userpass:
    alice: testpw-alice
    bob: testpw-bob
# warp-marker: keep-me
masquerade:
  type: proxy
  proxy:
    url: https://example.com
acl:
  inline:
    - direct(all)
outbounds:
  - name: direct
    type: direct
EOF
}
mk_solo() {
  cat > "$ETC/solo.yaml" <<EOF
listen: ":10005"
tls:
  cert: $ETC/server.crt
  key: $ETC/server.key
auth:
  type: userpass
  userpass:
    only: testpw-only
masquerade:
  type: proxy
  proxy:
    url: https://example.com
EOF
}
mk_default 10003 testpw-default example.com
mk_beta; mk_solo

cat > "$TMP/driver.sh" <<EOF
export HY2_ROOT="$TMP" INSTALL_DIR="$INST" HY2_ETC="$ETC"
export CLIENT_DIR="\$INSTALL_DIR/client" HY2_SERVICE_USER=root
export HY2_SKIP_FLAG=1 HY2_DIST_SRC="$REPO" CATMIHY2_PATH="$TMP/catmihy2"
export RELAY_CONF="$TMP/relay.conf" RELAY_BAK_DIR="$TMP/relay-bak"
export PATH="$TMP/bin:\$PATH"
mkdir -p "\$HY2_ETC" "\$INSTALL_DIR" "\$CLIENT_DIR"
source "$PANEL"
NODES_OUT_DIR="\$INSTALL_DIR/nodes"
ensure_node_dirs
EOF

OUT=""; RC=0; CASE_ENV=""
run_case() {  # inputs cmd...
  local inputs="$1"; shift
  OUT=$(printf '%b' "$inputs" | CASE_ENV="$CASE_ENV" timeout 10 bash -c \
    'source "$1"; eval "${CASE_ENV:-}"; shift; "$@"' _ "$TMP/driver.sh" "$@" 2>&1); RC=$?
  CASE_ENV=""
  OUT=$(printf '%s' "$OUT" | sed -e 's/\x1b\[[0-9;]*m//g')
}
hash() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }
contains() { [[ "$OUT" == *"$1"* ]]; }
assert() {  # desc condition...
  local desc="$1"; shift
  if "$@" && [[ $RC -ne 124 ]]; then ok "$desc"; else
    bad "$desc (rc=$RC)"; printf '%s\n' "$OUT" | tail -n 30
  fi
}
unchanged() { [[ "$(hash "$1")" == "$2" ]]; }

[[ "$(cat "$REPO/VERSION")" == "2.3.15" ]] && ok "VERSION 2.3.15" || bad "VERSION 未 bump 到 2.3.15"

# ================= 1. relay_add EOF/乱输/取消不死循环不落盘 =================
rm -f "$TMP/relay.conf"
run_case '' relay_add
assert "relay EOF 立即取消不死循环" contains "EOF"
[[ ! -f "$TMP/relay.conf" ]] && ok "relay EOF 未落盘" || bad "relay EOF 落盘了"
run_case '1\n\n' relay_add
assert "relay 端口步 EOF 取消 (旧死循环点)" contains "EOF"
[[ ! -f "$TMP/relay.conf" ]] && ok "relay 端口步 EOF 未落盘" || bad "relay 端口步 EOF 落盘了"
run_case '9\n0\n' relay_add
assert "relay 协议乱输重问后 0 返回" contains "已取消"
run_case '1\n0\n' relay_add
assert "relay 监听地址 0 返回" contains "已取消"
run_case '1\n\nabc\n0\n' relay_add
assert "relay 端口非法重问后 0 返回" contains "端口必须是"
run_case '2\n\n18080\n127.0.0.1:80\n' relay_add
assert "relay 正常添加 UDP 映射" contains "已添加: udp 127.0.0.1:18080"
grep -q "18080" "$TMP/relay.conf" && ok "relay 映射真落盘" || bad "relay 映射未落盘"

# ================= 2. modify_config =================
mk_default 10003 testpw-default example.com
H0=$(hash "$ETC/config.yaml"); HC0=$(hash "$INST/config.yaml")
for spec in '0\n:选0返回' '9\n0\n:乱输重问后0返回' ':EOF取消' \
            '1\n:端口步EOF取消' '1\n10099\n:密码步EOF取消' \
            '1\n10099\nnewpw123\nnewpw123\nn\n:确认选否取消' \
            '2\n0\n:改域名选0取消'; do
  inputs="${spec%%:*}"; desc="${spec#*:}"
  run_case "$inputs" modify_config
  if unchanged "$ETC/config.yaml" "$H0" && unchanged "$INST/config.yaml" "$HC0" \
     && ! contains "testpw-default" && [[ $RC -ne 124 ]]; then
    ok "modify $desc: 配置哈希不变且不回显密码"
  else bad "modify $desc (rc=$RC)"; printf '%s\n' "$OUT" | tail -n 20; fi
done

run_case '1\n10099\nnewpw123\nnewpw123\ny\n' modify_config
assert "modify 改端口密码成功并重启确认" contains "已重启默认节点并确认 active"
grep -q 'listen: ":10099"' "$ETC/config.yaml" && grep -q 'password: "newpw123"' "$ETC/config.yaml" \
  && ok "modify 服务端端口/密码真落盘" || bad "modify 服务端未落盘"
grep -q 'port: 10099' "$INST/config.yaml" && grep -q 'hysteria2://newpw123@198.51.100.10:10099' "$INST/config.yaml" \
  && ok "modify 客户端端口/分享链接已同步" || bad "modify 客户端未同步"
if ! contains "newpw123" && ! contains "testpw-default"; then
  ok "modify 成功输出不回显新旧密码"
else bad "modify 成功输出回显了密码"; fi
ls -d "$ETC"/.hy2-modify-bak.* >/dev/null 2>&1 \
  && ok "modify 写前备份保留" || bad "modify 无写前备份"

# 校验失败回滚: 证书路径指不存在文件, 改端口应校验失败并恢复原样
mk_default 10003 testpw-default example.com
sed -i "s|cert: .*|cert: $ETC/no-such.crt|" "$ETC/config.yaml"
H0=$(hash "$ETC/config.yaml")
run_case '1\n10098\n\ny\n' modify_config
assert "modify 校验失败明说已恢复" contains "配置校验失败，已恢复"
unchanged "$ETC/config.yaml" "$H0" && ok "modify 校验失败哈希恢复原样" \
  || bad "modify 校验失败未回滚"

# 改域名成功: 证书+masquerade+客户端 sni 联动
mk_default 10003 testpw-default example.com
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$ETC/server.key" -out "$ETC/server.crt" \
  -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
run_case '2\n1\ny\n' modify_config
assert "modify 改伪装域名成功" contains "伪装域名已修改为 bing.com"
grep -q 'url: https://bing.com' "$ETC/config.yaml" && grep -q 'sni: bing.com' "$INST/config.yaml" \
  && openssl x509 -in "$ETC/server.crt" -noout -ext subjectAltName 2>/dev/null | grep -q bing.com \
  && ok "modify 域名三处联动 (证书/masquerade/sni)" || bad "modify 域名联动不全"

# ================= 3. node_auth_manage / core =================
mk_beta
H0=$(hash "$ETC/beta.yaml")
run_case '' node_auth_user_remove beta nosuchuser
if [[ $RC -eq 4 ]] && unchanged "$ETC/beta.yaml" "$H0"; then
  ok "auth core 删不存在用户 rc=4 且不落盘"
else bad "auth core 删不存在用户 rc=$RC"; printf '%s\n' "$OUT" | tail -n 20; fi

mkdir -p "$TMP/noyaml"; printf 'raise ImportError("no yaml in test")\n' > "$TMP/noyaml/yaml.py"
CASE_ENV="export PYTHONPATH=\"$TMP/noyaml\""
run_case '' node_auth_user_add beta carol testpw-carol
if [[ $RC -ne 0 ]] && unchanged "$ETC/beta.yaml" "$H0" && ! contains "已添加"; then
  ok "auth core 无 PyYAML 添加失败不假成功 (rc=$RC)"
else bad "auth core 无 PyYAML 应失败 rc=$RC"; printf '%s\n' "$OUT" | tail -n 20; fi

run_case '2\n' node_auth_manage
assert "auth 菜单 EOF 取消" contains "EOF"
unchanged "$ETC/beta.yaml" "$H0" && ok "auth 菜单 EOF 未落盘" || bad "auth 菜单 EOF 落盘了"
run_case '2\n1\n' node_auth_manage
unchanged "$ETC/beta.yaml" "$H0" && ok "auth 添加用户名步 EOF 未落盘" || bad "auth 添加 EOF 落盘了"

run_case '2\n1\ncarol\ntestpw-carol\ntestpw-carol\ny\n' node_auth_manage
assert "auth 菜单添加用户并重启生效" contains "已重启 beta 并确认 active"
grep -q '"carol": "testpw-carol"' "$ETC/beta.yaml" \
  && grep -q '# warp-marker: keep-me' "$ETC/beta.yaml" \
  && grep -q '^acl:' "$ETC/beta.yaml" \
  && ok "auth 添加真落盘且 WARP marker/acl 保留" || bad "auth 添加落盘或 marker 丢失"
contains "testpw-carol" && bad "auth 添加回显了口令" || ok "auth 添加不回显口令"

H0=$(hash "$ETC/beta.yaml")
run_case '2\n1\nalice\nn\n' node_auth_manage
assert "auth 覆盖已有用户先确认, 选否取消" contains "已取消覆盖"
unchanged "$ETC/beta.yaml" "$H0" && ok "auth 覆盖取消未落盘" || bad "auth 覆盖取消落盘了"

run_case '2\n1\nalice\ny\ntestpw-alice2\ntestpw-alice2\nn\n' node_auth_manage
assert "auth 覆盖确认后写入且不重启明说未生效" contains "尚未生效"
grep -q '"alice": "testpw-alice2"' "$ETC/beta.yaml" \
  && grep -q '# warp-marker: keep-me' "$ETC/beta.yaml" \
  && ok "auth 覆盖真落盘且 marker 保留" || bad "auth 覆盖未落盘/marker 丢失"

H0=$(hash "$ETC/beta.yaml")
run_case '2\n2\n2\nn\n' node_auth_manage
assert "auth 编号删用户确认选否取消" contains "已取消"
unchanged "$ETC/beta.yaml" "$H0" && ok "auth 删除取消未落盘" || bad "auth 删除取消落盘了"

run_case '2\n2\n2\ny\nn\n' node_auth_manage
assert "auth 编号删 bob 成功" contains "已删除用户 bob"
if ! grep -q 'bob' "$ETC/beta.yaml" && grep -q '# warp-marker: keep-me' "$ETC/beta.yaml"; then
  ok "auth 删除真落盘且 marker 保留"
else bad "auth 删除未落盘/marker 丢失"; fi

mk_solo; H0=$(hash "$ETC/solo.yaml")
run_case '3\n2\n1\nn\n' node_auth_manage
assert "auth 删最后一个用户有删空提示" contains "最后一个用户"
unchanged "$ETC/solo.yaml" "$H0" && ok "auth 删空取消未落盘" || bad "auth 删空取消落盘了"
run_case '3\n2\n1\ny\nn\n' node_auth_manage
assert "auth 删空确认后明说无用户可登录" contains "无用户可登录"
grep -q 'userpass: {}' "$ETC/solo.yaml" && ok "auth 删空后 userpass 为空映射" \
  || bad "auth 删空后格式不对"

# ================= 4. realms_create_node 只跑一遍 (核实) =================
body=$(awk '/^realms_create_node\(\) \{/,/^}/' "$PANEL")
[[ $(printf '%s' "$body" | grep -c 'create_server_config') -eq 1 \
   && $(printf '%s' "$body" | grep -c 'printf "节点名称') -eq 1 ]] \
  && ok "realms 创建只问一轮只建一次 (并行路已修, 未重复改)" \
  || bad "realms 创建疑似仍跑两遍"

# ================= 5. shunt_clear 已加确认 (核实) =================
mk_beta; H0=$(hash "$ETC/beta.yaml")
run_case 'n\n' shunt_clear "$ETC/beta.yaml" beta
assert "shunt_clear 选否取消" contains "已取消清空分流"
unchanged "$ETC/beta.yaml" "$H0" && ok "shunt_clear 取消未落盘" || bad "shunt_clear 取消落盘了"
run_case '' shunt_clear "$ETC/beta.yaml" beta
unchanged "$ETC/beta.yaml" "$H0" && [[ $RC -ne 124 ]] \
  && ok "shunt_clear EOF 不清空" || bad "shunt_clear EOF 清空了 (rc=$RC)"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

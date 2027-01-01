#!/usr/bin/env bash
# FED-20270101-HY2-001 回归: 软链同名/CLI 软链解析/客户端同名导入/坏链接/
# 导出 password/share 隔离/带宽污染/菜单编号/客户端实际出口。伪根隔离。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
PANEL="$REPO/hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-fed001.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (缺 '$3': $2)"; }

export HY2_ROOT="$TMP/root"
ETC="$HY2_ROOT/etc/hysteria"
INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"
mkdir -p "$ETC" "$INSTALL_DIR" "$TMP/bin" "$TMP/client/nodes"
export INSTALL_DIR HY2_ETC="$ETC" HY2_WARP_PROBE=0 HY2_CLIENT_EGRESS_PROBE=0
unset SHARE_SERVICE_URL || true

openssl req -x509 -nodes -newkey rsa:2048 -keyout "$TMP/k.key" \
  -out "$TMP/c.crt" -subj "/CN=example.com" \
  -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
cat > "$ETC/alpha.yaml" <<YAML
listen: ":10001"
tls:
  cert: $TMP/c.crt
  key: $TMP/k.key
auth:
  type: password
  password: testpass123
masquerade:
  type: proxy
  proxy:
    url: https://example.com
YAML

# ---- 5) 导出 password 字段: reveal 完整且与链接一致, 脱敏只给前缀 ----
out=$(bash "$PANEL" --json server node export --name alpha --host 198.51.100.10 --reveal 2>/dev/null)
printf '%s' "$out" | python3 -c '
import json,sys,urllib.parse
d=json.load(sys.stdin)["data"]
assert d["password"]=="testpass123", d.get("password")
assert d["auth"]["password"]=="testpass123"
assert d["auth"]["password_masked"]!="testpass123" and "testpass123" not in d["auth"]["password_masked"], d["auth"]["password_masked"]
uri=d["share_url"]; userinfo=uri.split("://",1)[1].split("@",1)[0]
assert urllib.parse.unquote(userinfo)==d["password"], uri
' && ok "导出 reveal password 与链接一致" || bad "导出 reveal password: $out"
out=$(bash "$PANEL" --json server node export --name alpha --host 198.51.100.10 2>/dev/null)
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)["data"]
assert d["password"] and "testpass123" not in d["password"], d["password"]
assert d["masked"] is True and d["auth"]["reveal"] is False
assert d["share_url"] is None and d["contains_credentials"] is False
assert "testpass123" not in __import__("json").dumps(d), "masked export leaks plaintext"
' && ok "导出脱敏 password 只给前缀" || bad "导出脱敏 password: $out"
# 2.3.16 export-all 默认 reveal=false 掩码不泄明文, --reveal 才给
out=$(bash "$PANEL" --json server export-all --host 198.51.100.10 2>/dev/null)
[[ "$out" != *"testpass123"* ]] && printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)["data"]
assert d["reveal"] is False and d["masked"] is True, d
r=d["exports"][0]["result"]["data"]
assert r["auth"]["reveal"] is False and r["share_url"] is None, r
assert "testpass123" not in r["auth"]["password_masked"]
' && ok "export-all 默认掩码不泄明文" || bad "export-all 默认: $out"
out=$(bash "$PANEL" --json server export-all --host 198.51.100.10 --reveal 2>/dev/null)
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)["data"]
assert d["reveal"] is True and d["masked"] is False, d
r=d["exports"][0]["result"]["data"]
assert r["password"]=="testpass123" and r["share_url"], r
assert "testpass123" not in r["auth"]["password_masked"], r["auth"]
' && ok "export-all --reveal 给明文但 password_masked 仍掩码" || bad "export-all reveal: $out"

# ---- 3/4) 客户端导入: 同名冲突/force/坏链接/坏 listen 不落盘不切 ----
URI1='hysteria2://pw-one@198.51.100.10:10001?insecure=1&sni=example.com#n1'
URI2='hysteria2://pw-two@198.51.100.11:10002?insecure=1&sni=example.com#n1'
out=$(bash "$PANEL" --json client import --name n1 --uri "$URI1" 2>/dev/null); rc=$?
[[ $rc -eq 0 ]] && ok "client import 首导入" || bad "首导入 rc=$rc $out"
NODEFILE=$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["file"])')
CURSUM=$(md5sum "$(dirname "$NODEFILE")/../current.yaml" | awk '{print $1}')
out=$(bash "$PANEL" --json client import --name n1 --uri "$URI2" 2>/dev/null); rc=$?
[[ $rc -eq 5 ]] && has "同名导入冲突 exit5" "$out" "CONFLICT" || bad "同名导入 rc=$rc $out"
grep -q "pw-one" "$NODEFILE" && ok "同名冲突未覆盖原节点" || bad "同名冲突覆盖了原节点"
out=$(bash "$PANEL" --json client import --name n1 --uri "$URI2" --force 2>/dev/null); rc=$?
[[ $rc -eq 0 ]] && grep -q "pw-two" "$NODEFILE" && ok "--force 覆盖" || bad "--force rc=$rc $out"
grep -q "pw-two" "$(dirname "$NODEFILE")/../current.yaml" \
  && ok "覆盖当前节点同步 current" || bad "current 未同步"
for baduri in 'hysteria2://pw@:10001?insecure=1' \
              'hysteria2://pw@198.51.100.10:99999?insecure=1' \
              'hysteria2://pw@198.51.100.10:abc?insecure=1' \
              'hysteria2://@198.51.100.10:10001?insecure=1' \
              'hysteria2://pw@198.51.100.10:10001?obfs=bogus&obfs-password=x' \
              'hysteria2://pw@198.51.100.10:10001?upmbps=fast' \
              'realms://tok@example.com/realm1' ; do
  out=$(bash "$PANEL" --json client import --name badnode --uri "$baduri" 2>/dev/null); rc=$?
  [[ $rc -eq 2 && ! -f "$(dirname "$NODEFILE")/badnode.yaml" ]] \
    && ok "坏链接拒绝不落盘: $baduri" || bad "坏链接 rc=$rc $baduri $out"
done
out=$(bash "$PANEL" --json client import --name badlisten --uri "$URI1" --socks5 'bad addr' 2>/dev/null); rc=$?
[[ $rc -eq 2 && ! -f "$(dirname "$NODEFILE")/badlisten.yaml" ]] \
  && ok "坏 listen 拒绝不落盘" || bad "坏 listen rc=$rc $out"

# ---- 10) client list/current: current 标记 + egress 测不到明说 ----
out=$(bash "$PANEL" --json client list 2>/dev/null)
printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)["data"]
assert d["current_name"]=="n1", d
assert [n for n in d["nodes"] if n["current"]][0]["name"]=="n1"
assert d["egress"]["ip"] is None and "探测已关" in d["egress"]["error"], d["egress"]
' && ok "client list current+egress" || bad "client list: $out"
out=$(bash "$PANEL" --json client current 2>/dev/null)
has "client current 含 egress" "$out" '"egress"'

# ---- 6) share 隔离逃逸: HY2_ROOT 下 --auto-install 拒绝 ----
out=$(bash "$PANEL" --json share create --name alpha --auto-install 2>/dev/null); rc=$?
[[ $rc -eq 7 ]] && has "share 隔离拒绝自动安装" "$out" "隔离环境" || bad "share 隔离 rc=$rc $out"

# ---- 2) CLI 经软链解析 src/ + 快捷方式同名不静默 ----
ln -s "$PANEL" "$TMP/bin/catmihy2"
out=$(bash "$TMP/bin/catmihy2" --json warp status 2>/dev/null); rc=$?
[[ $rc -eq 0 ]] && has "软链调用 warp status 找到 src/warp.py" "$out" '"ok": true' \
  || bad "软链 warp rc=$rc $out"
sed '/^main "\$@"$/d' "$PANEL" > "$TMP/panel-fns.sh"
out=$(bash -c '
source "$1"; INSTALL_DIR="$2"; CATMIHY2_PATH="$3"
echo "mine" > "$CATMIHY2_PATH"
create_shortcut
cat "$CATMIHY2_PATH"' _ "$TMP/panel-fns.sh" "$INSTALL_DIR" "$TMP/bin/mine" 2>&1)
has "快捷方式普通文件明说未覆盖" "$out" "未覆盖"
has "快捷方式原文件保留" "$out" "mine"
out=$(bash -c '
source "$1"; INSTALL_DIR="$2"; CATMIHY2_PATH="$3"
ln -s /bin/true "$CATMIHY2_PATH"
create_shortcut
readlink "$CATMIHY2_PATH"' _ "$TMP/panel-fns.sh" "$INSTALL_DIR" "$TMP/bin/other" 2>&1)
has "快捷方式异向软链明说未改动" "$out" "未改动"
has "快捷方式异向软链保留" "$out" "/bin/true"

# ---- 9) 带宽输入: 错误不污染值, 0 取消 ----
out=$(printf 'bogus!!\n100 mbps\n' | bash -c 'source "$1"; bw_read_field "up"' _ "$TMP/panel-fns.sh" 2>/dev/null)
[[ "$out" == "100 mbps" ]] && ok "带宽输错重问值不污染" || bad "带宽污染: [$out]"
printf '0\n' | bash -c 'source "$1"; bw_read_field "up" >/dev/null' _ "$TMP/panel-fns.sh" 2>/dev/null
[[ $? -eq 2 ]] && ok "带宽 0 取消 rc2" || bad "带宽 0 取消 rc=$?"

# ---- 9) 菜单编号连续无重复项 ----
grep -q "9. 高级设置默认值" "$PANEL" && grep -q "12. 分享服务管理" "$PANEL" \
  && ! grep -q "单节点导出 (已合并到 6)" "$PANEL" \
  && ok "多节点菜单去重编号 1-12" || bad "多节点菜单编号"
grep -q "9.\${PLAIN} 配置中继服务端" "$PANEL" \
  && ok "中继菜单去重编号 1-9" || bad "中继菜单编号"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

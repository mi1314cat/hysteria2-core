#!/usr/bin/env bash
# T-049 菜单-CLI 对等缺口: 节点高级/客户端流量·Parrot·跳跃/健康/内核/realms
# + share 只读不自动安装 + PCC 16 条信封/退出码抽查。伪根+假工具,不碰现网。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd -- "$HERE/.." && pwd)"
PANEL="$REPO/hy2-panel-b.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HY2_ROOT="$TMP/root" INSTALL_DIR="$TMP/root/root/catmi/hy2"
export HY2_ETC="$HY2_ROOT/etc/hysteria" CLIENT_DIR="$INSTALL_DIR/client"
export HY2_CLIENT_BIN="$TMP/client-hysteria" HY2_SERVICE_USER=root
export SHARE_SERVICE_URL="http://127.0.0.1:9"
unset HY2_SHARE_AUTO_INSTALL || true
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$TMP/bin"
ln -s "$REPO/src" "$INSTALL_DIR/src" 2>/dev/null || true
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "[ OK ] $*"; }; bad(){ FAIL=$((FAIL+1)); echo "[FAIL] $*"; }
j(){ python3 -c 'import json,sys;d=json.load(sys.stdin);print(eval(sys.argv[1]))' "$1"; }
single_json(){ [[ "$(printf '%s' "$1" | wc -l)" -le 1 ]] && printf '%s' "$1" | python3 -c 'import json,sys;json.load(sys.stdin)' 2>/dev/null; }

export FAKE_STATE="$TMP/unit-state"; echo active > "$FAKE_STATE"
cat > "$TMP/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
st=$(cat "$FAKE_STATE" 2>/dev/null || echo active)
case "${1:-}" in
  is-active) [[ "$*" == *--quiet* ]] && { [[ "$st" == active ]]; exit $?; }; echo "$st"; [[ "$st" == active ]] ;;
  is-enabled) echo enabled ;;
  show) case "$*" in *ActiveState*) echo "$st";; *SubState*) [[ "$st" == active ]] && echo running || echo dead;; *MainPID*) [[ "$st" == active ]] && echo 4242 || echo 0;; *) echo "";; esac ;;
  stop) echo inactive > "$FAKE_STATE" ;;
  start|restart|enable) echo active > "$FAKE_STATE" ;;
  cat) exit 0 ;;
  list-units) echo "hysteria-server@alpha.service loaded active running" ;;
  *) exit 0 ;;
esac
FAKE
printf '#!/usr/bin/env bash\necho "fake journal line"\n' > "$TMP/bin/journalctl"
chmod +x "$TMP/bin/systemctl" "$TMP/bin/journalctl"
export PATH="$TMP/bin:$PATH"
printf '#!/bin/sh\n[ "$1" = version ] && echo "Version: v2.14.1"\n' > "$HY2_ROOT/hysteria"; chmod +x "$HY2_ROOT/hysteria"

openssl req -x509 -nodes -newkey rsa:2048 -keyout "$TMP/example.com.key" \
  -out "$TMP/example.com.crt" -subj "/CN=example.com" \
  -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
cat > "$HY2_ETC/alpha.yaml" <<YAML
listen: ":10001"
tls:
  cert: $TMP/example.com.crt
  key: $TMP/example.com.key
auth:
  type: password
password: <redacted>
masquerade:
  type: proxy
  proxy:
    url: "https://bing.com"
    rewriteHost: true
obfs:
  type: salamander
  salamander:
password: <redacted>
quic:
  maxIdleTimeout: "30s"
  initStreamReceiveWindow: 8388608
acl:
  inline:
    # HY2-WARP-OWNED-BEGIN
    - warp_feeder(all)
    # HY2-WARP-OWNED-END
YAML

# ---- 存量节点高级 show/set ----
out=$(bash "$PANEL" --json server node advanced show --name alpha)
single_json "$out" && [[ "$(echo "$out"|j 'd["data"]["obfs_type"]')" == salamander ]] && ok "advanced show" || bad "advanced show: $out"
out=$(bash "$PANEL" --json server node advanced set --name alpha --masq-type string --masq-string "Hello: cli" --obfs-type gecko --gecko-min 10 --gecko-max 900 --quic-idle 45s --quic-disable-pmtu on --no-restart)
single_json "$out" && [[ "$(echo "$out"|j 'd["data"]["obfs_type"]')" == gecko && "$(echo "$out"|j 'd["data"]["restarted"]')" == False ]] \
  && ok "advanced set --no-restart" || bad "advanced set: $out"
grep -q "HY2-WARP-OWNED-BEGIN" "$HY2_ETC/alpha.yaml" && grep -q "initStreamReceiveWindow" "$HY2_ETC/alpha.yaml" \
  && ok "advanced 保 marker/其它键" || bad "advanced 抹了 marker/其它键"
out=$(bash "$PANEL" --json server node advanced set --name alpha --obfs-type off)
[[ "$(echo "$out"|j 'd["data"]["restarted"]')" == True ]] && ok "advanced set 重启确认" || bad "advanced restart: $out"
bash "$PANEL" --json server node advanced set --name alpha --mimic on >/dev/null 2>&1
[[ $? -eq 7 ]] && ok "advanced mimic 未装 rc7 不改" || bad "advanced mimic rc"
bash "$PANEL" --json server node advanced set --name alpha --bogus x >/dev/null 2>&1
[[ $? -eq 2 ]] && ok "advanced 未知参数 rc2" || bad "advanced 未知参数 rc"
bash "$PANEL" --json server node advanced show --name nope >/dev/null 2>&1
[[ $? -eq 4 ]] && ok "advanced 节点不存在 rc4" || bad "advanced 不存在 rc"

# ---- realms 导入 + 客户端流量/Parrot/跳跃 ----
out=$(bash "$PANEL" --json client import --name r1 --uri 'realms://tok123@198.51.100.10/myrealm?auth=pw&insecure=1&pin=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
single_json "$out" && [[ "$(echo "$out"|j 'd["ok"]')" == True ]] && ok "realms import" || bad "realms import: $out"
[[ "$(grep -c '^socks5:' "$CLIENT_DIR/nodes/r1.yaml")" == 1 ]] && ok "realms 无重复 socks5 段" || bad "realms socks5 重复"
out=$(bash "$PANEL" --json client traffic set --congestion bbr --bbr-profile aggressive --up 45 --down 150 --parrot off --hop-interval 30s)
single_json "$out" && [[ "$(echo "$out"|j 'd["data"]["congestion"]')" == bbr && "$(echo "$out"|j 'd["data"]["chrome_parrot"]')" == False ]] \
  && ok "client traffic set" || bad "traffic set: $out"
out=$(bash "$PANEL" client parrot set on)
[[ "$out" == *"chrome_parrot: True"* ]] && ok "client parrot set on（无 --json 人读）" || bad "parrot on: $out"
out=$(bash "$PANEL" --json client hop-interval set --min 5s --max 30s)
[[ "$(echo "$out"|j 'd["data"]["hop_min_interval"]')" == 5s ]] && ok "hop-interval 随机" || bad "hop: $out"
grep -q "Realms P2P" "$CLIENT_DIR/current.yaml" && ok "traffic 定向修改保注释" || bad "traffic 抹注释"
cmp -s "$CLIENT_DIR/current.yaml" "$CLIENT_DIR/nodes/r1.yaml" && ok "traffic 同步 nodes 文件" || bad "traffic 未同步 nodes"
bash "$PANEL" --json client traffic set --congestion bogus >/dev/null 2>&1
[[ $? -eq 2 ]] && ok "traffic 非法拥塞 rc2" || bad "traffic 非法 rc"
out=$(bash "$PANEL" --json client traffic set --bandwidth off --hop off)
[[ "$(echo "$out"|j 'd["data"]["bandwidth_up"]')" == "" && "$(echo "$out"|j 'd["data"]["hop_min_interval"]')" == "" ]] \
  && ok "traffic 关带宽/跳跃" || bad "traffic off: $out"

# ---- 健康检查结构化（假环境必然有失败项，如实 HEALTH_FAILED）----
out=$(bash "$PANEL" --json client health); rc=$?
single_json "$out" && [[ $rc -eq 1 && "$(echo "$out"|j 'd["code"]')" == HEALTH_FAILED && "$(echo "$out"|j 'len(d["data"]["checks"])')" -gt 0 ]] \
  && ok "client health 结构化失败" || bad "health rc=$rc: $out"

# ---- 客户端内核 ----
bash "$PANEL" --json client kernel version >/dev/null 2>&1; [[ $? -eq 4 ]] && ok "kernel version 未装 rc4" || bad "kernel version rc"
printf '#!/bin/sh\n[ "$1" = version ] && echo "Version: v2.14.1"\n' > "$TMP/fake-hysteria"; chmod +x "$TMP/fake-hysteria"
out=$(bash "$PANEL" --json client kernel install --from-file "$TMP/fake-hysteria")
[[ "$(echo "$out"|j 'd["data"]["version"]')" == v2.14.1 && -f "$TMP/fake-hysteria" ]] \
  && ok "kernel install --from-file（复制不移动）" || bad "kernel install: $out"
out=$(bash "$PANEL" --json client kernel version)
[[ "$(echo "$out"|j 'd["data"]["installed"]')" == True ]] && ok "kernel version" || bad "kernel version: $out"
printf 'not-a-binary' > "$TMP/bad-hysteria"; chmod +x "$TMP/bad-hysteria"
bash "$PANEL" --json client kernel install --from-file "$TMP/bad-hysteria" >/dev/null 2>&1
[[ $? -ne 0 && "$("$HY2_CLIENT_BIN" version)" == *"v2.14.1"* ]] && ok "kernel 坏产物拒绝且旧版保留" || bad "kernel 坏产物"

# ---- share 只读不自动安装 ----
out=$(bash "$PANEL" --json share list); rc=$?
single_json "$out" && [[ $rc -eq 7 && "$(echo "$out"|j 'd["code"]')" == MISSING_DEPENDENCY ]] \
  && ok "share list 缺失 rc7 不自动装" || bad "share list rc=$rc: $out"
out=$(bash "$PANEL" --json share ensure); rc=$?
[[ $rc -eq 7 ]] && ok "share ensure 无 --auto-install rc7" || bad "share ensure rc=$rc: $out"
python3 - "$REPO" <<'PY' && ok "share ensure(auto_install=True) 才调安装" || bad "share auto-install 单元"
import sys, unittest.mock as mock
sys.path.insert(0, sys.argv[1] + "/src")
import share_client as sc
with mock.patch.object(sc, "req", return_value=(0, {})), \
     mock.patch.object(sc.subprocess, "run") as run:
    assert sc.ensure(auto_install=False) is None and run.call_count == 0
    assert sc.ensure(auto_install=True) is None and run.call_count == 1
PY

# ---- capabilities 新键 ----
out=$(bash "$PANEL" capabilities --json)
for k in server.node.advanced.set client.traffic.set client.parrot.set client.hop-interval.set client.health client.kernel.install; do
  [[ "$(echo "$out"|j "d['data']['commands']['$k']['supported']")" == True ]] && ok "capabilities $k" || bad "capabilities $k"
done

# ---- PCC 16 条信封/退出码抽查（单行 JSON）----
pcc(){ local desc="$1" wantrc="$2"; shift 2
  local o r; o=$(bash "$PANEL" --json "$@" 2>/dev/null); r=$?
  if single_json "$o" && [[ ",$wantrc," == *",$r,"* ]]; then ok "PCC $desc rc=$r"; else bad "PCC $desc rc=$r want=$wantrc out=$o"; fi }
pcc status 0 status
pcc capabilities 0 capabilities
pcc nodes 0 server nodes
pcc export 0 server node export --name alpha --format share-url --host 198.51.100.10 --reveal
pcc validate 0,1 server config validate --name alpha
pcc start 0 server node start --name alpha
pcc restart 0 server node restart --name alpha
pcc stop 0 server node stop --name alpha
pcc share-list 7 share list
pcc share-revoke 7 share revoke --token x --yes
pcc upgrade-bad 2 server upgrade --to bogus!!
pcc lan-show 0,4 client lan show
pcc create-bad 2 server node create --name Bad_Name --port 10002 --domain example.com
pcc delete-missing-idempotent 0 server node delete --name nope

# ---- 菜单直调 panel_cli_run ----
out=$(bash -c 'source "$1"; panel_cli_run server logs --name alpha --lines 5' _ "$PANEL" 2>&1)
[[ "$out" == *"[OK]"* ]] && ok "panel_cli_run 直调" || bad "panel_cli_run: $out"

echo "----------------------------------------"; echo "PASS=$PASS FAIL=$FAIL"; (( FAIL==0 ))

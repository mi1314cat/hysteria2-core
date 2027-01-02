#!/usr/bin/env bash
# 全面菜单逐项验证 (2027-01-01 陈平实测: 多节点 5 导出选 IPv4/IPv6 后无限
# 循环; 找不到分享服务入口)。伪根 + 假 systemctl/journalctl/curl(回显全死)/
# hostname(只有私网)/ip(只有私网) + 假分享服务, 逐菜单喂输入冒烟:
# 服务端 1-12、多节点 1-12、WARP 子菜单、分享子菜单、导出 5/6、
# 证书、日志。断言: 不超时、不 command not found、标记文案出现、能退回。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd -- "$HERE/.." && pwd)"
PANEL="$REPO/hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-menu-walk.XXXXXX")" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
cleanup() { [[ -f "$TMP/svc.pid" ]] && kill "$(cat "$TMP/svc.pid")" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

mkdir -p "$TMP/bin" "$TMP/root/etc/hysteria" "$TMP/root/root/catmi/hy2"
cat > "$TMP/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  is-active) [[ "$*" == *--quiet* ]] && exit 0; echo active ;;
  is-enabled) echo enabled ;;
  status) echo "fake unit status active (running)" ;;
  list-units) echo "hysteria-server@alpha.service loaded active running" ;;
  show) echo "ActiveState=active" ;;
  *) exit 0 ;;
esac
FAKE
printf '#!/usr/bin/env bash\necho "fake journal line: server started"\n' > "$TMP/bin/journalctl"
cat > "$TMP/bin/curl" <<'FAKE'
#!/usr/bin/env bash
# 公网回显全死 (生产机场景); FAKE_CURL_PUBLIC=1 时 ifconfig 源回公网 IP
if [[ "${FAKE_CURL_PUBLIC:-}" == "1" && "$*" == *ifconfig* ]]; then
  echo "198.51.100.99"; exit 0
fi
echo "curl: (7) failed" >&2; exit 7
FAKE
cat > "$TMP/bin/hostname" <<'FAKE'
#!/usr/bin/env bash
if [[ "${1:-}" == "-I" ]]; then echo "10.0.0.5 fd00::1"; else echo testhost; fi
FAKE
cat > "$TMP/bin/ip" <<'FAKE'
#!/usr/bin/env bash
if [[ "$1" == "-6" ]]; then echo "2: eth0    inet6 fd00::1/64 scope global"
else echo "2: eth0    inet 10.0.0.5/24 scope global eth0"; fi
FAKE
chmod +x "$TMP/bin/"*

ETC="$TMP/root/etc/hysteria"
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$ETC/server.key" -out "$ETC/server.crt" \
  -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
mk_node() {
  cat > "$ETC/$1.yaml" <<EOF
listen: :$2
tls:
  cert: $ETC/server.crt
  key: $ETC/server.key
$3
masquerade:
  type: proxy
  proxy:
    url: https://example.com
EOF
}
mk_node config 10003 "auth:
  type: password
  password: testpw-default"
mk_node alpha 10001 "auth:
  type: password
  password: testpw-alpha"
mk_node beta 10002 "auth:
  type: userpass
  userpass:
    alice: testpw-alice
    bob: testpw-bob"

# 假分享服务 (同 test_share_delivery 契约, list 带 meta/expires/uses)
PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
cat > "$TMP/fake_share.py" <<'PY'
import json, secrets, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse
PORT = int(sys.argv[1]); TOKEN = "test-admin-token"; shares = {}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def _auth(self): return self.headers.get("Authorization") == "Bearer " + TOKEN
    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/api/v1/health":
            return self._json(200, {"status": "ok", "port": PORT, "public_base": ""})
        if u.path == "/api/v1/shares":
            if not self._auth(): return self._json(401, {"error": "unauthorized"})
            lst = [{"token": t, "provider": r["provider"], "url": "",
                    "url_path": "/share/" + t, "meta": r["meta"],
                    "expires_at": r["expires_at"], "uses": r["uses"],
                    "max_uses": r["max_uses"]} for t, r in shares.items()]
            return self._json(200, {"provider": "hysteria2", "count": len(lst), "shares": lst})
        if u.path.startswith("/share/"):
            rec = shares.get(u.path.split("/")[2])
            if not rec or rec["uses"] >= rec["max_uses"]:
                return self._json(404, {"error": "not found"})
            rec["uses"] += 1
            body = rec["content"].encode()
            self.send_response(200); self.send_header("Content-Length", str(len(body)))
            self.end_headers(); self.wfile.write(body); return
        return self._json(404, {"error": "not found"})
    def do_POST(self):
        if urlparse(self.path).path != "/api/v1/shares" or not self._auth():
            return self._json(401, {"error": "unauthorized"})
        d = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        tok = secrets.token_hex(16)
        shares[tok] = {"provider": d.get("provider"), "content": d.get("content", ""),
                       "uses": 0, "max_uses": d.get("max_uses", 1),
                       "meta": d.get("meta") or {},
                       "expires_at": int(time.time()) + int(d.get("ttl") or 86400)}
        return self._json(201, {"token": tok, "url": "", "url_path": "/share/" + tok,
                                "expires_at": shares[tok]["expires_at"]})
    def do_DELETE(self):
        if not self._auth(): return self._json(401, {"error": "unauthorized"})
        tok = urlparse(self.path).path.rsplit("/", 1)[-1]
        if tok in shares:
            del shares[tok]; return self._json(200, {"deleted": tok})
        return self._json(404, {"error": "not found"})
ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY
python3 "$TMP/fake_share.py" "$PORT" >/dev/null 2>&1 &
echo $! > "$TMP/svc.pid"; sleep 1

cat > "$TMP/driver.sh" <<EOF
export HY2_ROOT="$TMP/root" INSTALL_DIR="$TMP/root/root/catmi/hy2"
export HY2_ETC="$ETC" CLIENT_DIR="\$INSTALL_DIR/client"
export HY2_SERVICE_USER=root HY2_SKIP_FLAG=1 HY2_DIST_SRC="$REPO"
export CATMIHY2_PATH="$TMP/catmihy2" HY2_WARP_PROBE=0
export PATH="$TMP/bin:\$PATH"
export SHARE_SERVICE_URL="http://127.0.0.1:$PORT" SHARE_ADMIN_TOKEN="test-admin-token"
export SHARE_ETC="$TMP/share-etc" SHARE_ENV_FILE="$TMP/share-etc/env" SHARE_PORT_FILE="$TMP/share-port" SHARE_ADMIN_TOKEN_FILE="$TMP/no-admin-token"
export HY2_SHARE_PUBLIC_BASE="http://127.0.0.1:$PORT"
mkdir -p "\$HY2_ETC" "\$INSTALL_DIR" "\$CLIENT_DIR"
source "$PANEL"
NODES_OUT_DIR="\$INSTALL_DIR/nodes"
ensure_node_dirs
EOF

CASE_ENV=""
run_case() { # name inputs marker cmd...
  local name="$1" inputs="$2" marker="$3"; shift 3
  local out rc
  out=$(printf '%b' "$inputs" | CASE_ENV="$CASE_ENV" timeout 25 bash -c \
    'source "$1"; eval "${CASE_ENV:-}"; shift; "$@"' _ "$TMP/driver.sh" "$@" 2>&1); rc=$?
  CASE_ENV=""
  out=$(printf '%s' "$out" | sed -e 's/\x1b\[[0-9;]*m//g')
  if [[ $rc -eq 124 ]]; then bad "$name: 超时(疑似循环)"; return; fi
  if [[ $rc -ne 0 ]]; then bad "$name: rc=$rc"; printf '%s\n' "$out" | tail -n 60; return; fi
  if printf '%s' "$out" | grep -q "command not found"; then
    bad "$name: command not found"; printf '%s\n' "$out" | grep "command not found" | head -3; return
  fi
  if [[ "$out" == *"$marker"* ]]; then ok "$name"; else
    bad "$name: 缺标记 [$marker]"; printf '%s\n' "$out" | tail -n 60
  fi
}

# ---- 静态: 分享入口显眼 + 版本 ----
grep -q "12.*分享服务管理" "$PANEL" && grep -q "12. 分享服务管理" "$PANEL" \
  && ok "分享入口: 服务端12 + 多节点12" || bad "分享入口缺失"
[[ "$(cat "$REPO/VERSION")" == "2.5.1" ]] && ok "VERSION 2.5.1" || bad "VERSION 未 bump"
grep -q "src/share_client.py:644" "$PANEL" && ok "share_client.py 进分发清单" || bad "share_client.py 不在分发清单"

# ---- 导出探测: 多源/手动校验单元 ----
out=$(timeout 15 bash -c 'source "$1"; FAKE_CURL_PUBLIC=1 detect_export_host 4' _ "$TMP/driver.sh" 2>&1)
[[ "$out" == "198.51.100.99" ]] && ok "detect 多源: ipify死/ifconfig活命中" || bad "detect 多源: $out"
out=$(timeout 15 bash -c 'source "$1"; detect_export_host 4; echo rc=$?; detect_export_host 6; echo rc=$?' _ "$TMP/driver.sh" 2>&1)
[[ "$out" == *"rc=1"* && "$out" != *"10.0.0.5"* ]] && ok "detect 全死明确失败不冒充私网" || bad "detect 全死: $out"
for v in "198.51.100.10" "example.com" "[2001:db8::1]"; do
  out=$(timeout 10 bash -c 'source "$1"; validate_export_host_manual "$2"' _ "$TMP/driver.sh" "$v" 2>&1)
  [[ -n "$out" && "$out" != *"格式不对"* && "$out" != *"私网"* ]] \
    && ok "手动地址合法: $v -> $out" || bad "手动地址合法 $v: $out"
done
for v in "10.0.0.5" "127.0.0.1" "localhost" "not a host!!"; do
  timeout 10 bash -c 'source "$1"; validate_export_host_manual "$2" >/dev/null 2>&1' _ "$TMP/driver.sh" "$v"
  [[ $? -ne 0 ]] && ok "手动地址拒绝: $v" || bad "手动地址应拒绝: $v"
done

# ---- 陈平原场景: 导出全部双族探测失败 -> 手动域名 -> 全节点完成不循环 ----
run_case "导出全部 v4失败→改试v6失败→手动域名" \
  '5\n1\n2\n1\nexample.com\n1\n\n0\n' "导出全部完成: 成功 3 个, 未完成 0 个" node_menu
run_case "导出全部 0返回" '5\n0\n\n0\n' "多节点管理" node_menu
run_case "导出手动私网拒绝后0返回" '5\n3\n10.0.0.5\n0\n\n0\n' "私网/回环" node_menu
run_case "导出手动连错3次有限退出" '5\n3\nbad!!\nbad!!\nbad!!\n\n0\n' "手动输入 3 次都不合格" node_menu
run_case "导出某节点6 手动IP+分享链接" \
  '6\n2\n3\n198.51.100.10\n\n0\n' "M内核(Mihomo)客户端导入: http://127.0.0.1:$PORT/share/" node_menu
run_case "多节点9 高级默认值(重复导出项已删)" '9\nn\n\n0\n' "高级设置默认值" node_menu
# 分享交付失败不卡导出全部 (死分享+禁自动安装)
CASE_ENV='export SHARE_SERVICE_URL="http://127.0.0.1:9" HY2_SHARE_AUTO_INSTALL=0 HY2_SHARE_PUBLIC_BASE=""'
run_case "导出全部 分享失败跳过续跑汇总" \
  '5\n3\nexample.com\n1\n\n0\n' "导出全部完成: 成功 3 个" node_menu

# ---- 服务端菜单 1-12 ----
run_case "服务端菜单显示+无效选项+返回" '99\n\n0\n' "12. 分享服务管理" server_menu
run_case "服务端1 多节点进出" '1\n0\n\n0\n' "12. 分享服务管理" server_menu
run_case "服务端2 日志选节点" '2\n2\n\n0\n' "fake journal line" server_menu
run_case "服务端3 服务管理返回" '3\n0\n\n0\n' "服务管理" server_menu
run_case "服务端3 指定节点重启(假systemctl)" '3\n2\n2\n3\n\n0\n' "已重启" server_menu
run_case "服务端4 客户端配置菜单" '4\n3\n\n0\n\n0\n' "客户端管理 (服务端侧)" server_menu
run_case "服务端5 分流查看" '5\n2\n1\n\n0\n\n0\n' "分流管理 (节点: alpha)" server_menu
run_case "服务端6 防火墙查看" '6\n1\n\n0\n\n0\n' "防火墙后端" server_menu
run_case "服务端6 找空闲端口" '6\n4\n3\n\n\n\n0\n\n0\n' "连续 3 个空闲端口" server_menu
run_case "服务端6 放行非法端口拦截" '6\n2\nabc\n0\n\n0\n' "端口非法" server_menu
run_case "服务端7 预设q取消" '7\nq\n\n0\n' "已取消" server_menu
run_case "服务端7 预设非法档位报错不卡" '7\n9\n\n0\n' "无效档位" server_menu
run_case "服务端8 流量统计状态" '8\n1\n\n0\n' "trafficStats" server_menu
run_case "服务端9 一键部署可取消" '9\nn\n\n0\n' "已取消一键部署" server_menu
run_case "服务端10 Realms说明" '10\n4\n\n0\n\n0\n' "Realms P2P 中转" server_menu
run_case "服务端11 WARP菜单刷新/卸载检查/空标记/返回" \
  '11\n1\n11\n4\n0\n\n0\n' "WARP 管理" server_menu
run_case "服务端12 分享状态+说明+列表" \
  '12\n1\n\n5\n\n3\n\n0\n\n0\n' "分享服务: 已安装并运行" server_menu

# ---- 分享子菜单: 生成(手动host)/查看/撤销 + 未装状态 ----
run_case "分享生成 alpha(探测失败手动IP)" \
  '12\n2\n2\n1\n1\n198.51.100.10\n\n3\n\n0\n\n0\n' "节点=alpha" server_menu
run_case "分享撤销列表选第1条" \
  '12\n4\n1\ny\n\n0\n\n0\n' "已撤销该分享链接" server_menu
CASE_ENV='export SHARE_SERVICE_URL="http://127.0.0.1:9" HY2_SHARE_PUBLIC_BASE=""'
run_case "分享未装状态明说+自动安装提示" \
  '12\n1\n\n3\n\n0\n\n0\n' "未安装/未运行" server_menu
out=$(SHARE_SERVICE_URL="http://127.0.0.1:9" timeout 10 bash "$PANEL" --json share status 2>/dev/null)
[[ "$out" == *'"installed": false'* ]] && ok "CLI share status 未装 installed=false" || bad "CLI share status: $out"
out=$(timeout 15 bash "$PANEL" --json capabilities 2>/dev/null)
[[ "$out" == *'"share.status"'* ]] && ok "capabilities 含 share.status" || bad "capabilities 缺 share.status"

# ---- 多节点菜单 1-12 ----
run_case "多节点1 列表" '1\n\n0\n' "01) default" node_menu
run_case "多节点2 新增取消" '2\n0\n\n0\n' "已取消新增节点" node_menu
CASE_ENV='export HY2_EXPORT_IPV4=198.51.100.10 HY2_EXPORT_NO_PROBE=1'
run_case "多节点2 新增gamma全流程" \
  '2\ngamma\n1\n1\n10004\nn\nn\n1\nn\n\n\n0\n' "节点 gamma 出口" node_menu
[[ -f "$ETC/gamma.yaml" ]] && ok "gamma 节点落盘" || bad "gamma 节点未落盘"
run_case "多节点3 状态+配置验证" '3\n2\n5\n\n0\n' "配置验证通过" node_menu
run_case "多节点4 删除gamma(DEL确认)" '4\n4\nDEL\n\n0\n' "节点 gamma 已删除" node_menu
run_case "多节点4 删除取消不删" '4\n2\nNO\n\n0\n' "多节点管理" node_menu
[[ -f "$ETC/alpha.yaml" ]] && ok "删除取消 alpha 还在" || bad "删除取消误删 alpha"
run_case "多节点7 修改菜单返回(无字面转义)" '7\n2\n0\n\n0\n' "修改节点 alpha" node_menu
run_case "多节点8 证书清单" '8\n\n0\n' "证书清单" node_menu
run_case "多节点9 高级默认值不改" '9\nn\n\n0\n' "高级设置默认值" node_menu
run_case "多节点9 高级默认值回车走完保存" \
  'y\n\n\n\n\n\n\n\n\n\n\n\n\n' "高级默认值已保存" adv_defaults_menu
run_case "多节点10 多用户列表" '10\n3\n0\n\n0\n' "alice" node_menu
run_case "多节点11 节点日志" '11\n2\n\n0\n' "fake journal line" node_menu
run_case "多节点12 分享菜单状态" '12\n1\n\n0\n\n0\n' "分享服务管理" node_menu

# ---- 子菜单深挖: 中继/分流取消/Realms/WARP其余/改出口/流量开关 ----
run_case "中继菜单 列表+服务端菜单无效+导入节点" \
  '1\n\n9\n9\n\n9\n2\n198.51.100.10:16680\ntestpw\n\n\n0\n' "中继服务端已保存" relay_menu
run_case "分流 添加出站/规则/删规则/清空 均可取消" \
  '5\n2\n2\n0\n\n4\n0\n\n5\n0\n\n6\nn\n\n0\n\n0\n' "已取消清空分流" server_menu
run_case "Realms 创建节点只走一遍+导出链接" \
  '2\nrealm://tok123@example.com/\nrealmtest1\n\nrealmnode1\n1\n1\n\n3\n4\n\n0\n' "一键导入链接" realms_menu
run_case "WARP 其余项 取消/空列表/卸载检查" \
  '2\nn\n3\n0\n5\n0\n6\n7\n0\n8\n11\n12\nn\n0\n' "已取消" warp_menu
run_case "多节点7 改出口直连" '7\n2\n1\n1\n0\n\n0\n' "出口: 直连" node_menu
run_case "服务端8 流量统计启用后禁用" '8\n2\n\n8\n3\n\n0\n' "已关闭 trafficStats" server_menu

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

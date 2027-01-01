#!/usr/bin/env bash
# 分享服务转交闭环 (2027-01-01 陈平: HY2 没用分享服务是槽点, 服务端↔
# 客户端转交靠它)。隔离假分享服务 (同契约 health/create/list/revoke/
# GET /share/<token>) 验证: 未装自动安装、建节点完成页打印 M内核+HY2
# 两版转交链接、M 版内容是 proxies 整段、客户端 --url 拉链接导入、
# list/revoke 真通、无域名时链接用节点对外主机不拼回环。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-share.XXXXXX")" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
cleanup() { [[ -f "$TMP/svc.pid" ]] && kill "$(cat "$TMP/svc.pid")" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
cat > "$TMP/fake_share.py" <<'PY'
import json, os, secrets, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs
PORT = int(sys.argv[1]); TOKEN = "test-admin-token"
shares = {}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def _auth(self):
        return self.headers.get("Authorization") == "Bearer " + TOKEN
    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/api/v1/health":
            return self._json(200, {"status": "ok", "port": PORT, "public_base": ""})
        if u.path == "/api/v1/shares":
            if not self._auth(): return self._json(401, {"error": "unauthorized"})
            lst = [{"token": t, "provider": r["provider"], "url": "",
                    "url_path": "/share/" + t} for t, r in shares.items()]
            return self._json(200, {"provider": "hysteria2", "count": len(lst), "shares": lst})
        if u.path.startswith("/share/"):
            rec = shares.get(u.path.split("/")[2])
            if not rec or rec["uses"] >= rec["max_uses"]:
                return self._json(404, {"error": "not found"})
            rec["uses"] += 1
            body = rec["content"].encode()
            self.send_response(200)
            self.send_header("Content-Type", rec["content_type"])
            self.send_header("Content-Length", str(len(body))); self.end_headers()
            self.wfile.write(body); return
        return self._json(404, {"error": "not found"})
    def do_POST(self):
        u = urlparse(self.path)
        if u.path != "/api/v1/shares": return self._json(404, {"error": "x"})
        if not self._auth(): return self._json(401, {"error": "unauthorized"})
        d = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        tok = secrets.token_hex(16)
        shares[tok] = {"provider": d.get("provider"), "content": d.get("content", ""),
                       "content_type": d.get("content_type", "text/plain"),
                       "uses": 0, "max_uses": d.get("max_uses", 1)}
        return self._json(201, {"token": tok, "url": "", "url_path": "/share/" + tok,
                                "expires_at": 9999999999})
    def do_DELETE(self):
        u = urlparse(self.path)
        if not self._auth(): return self._json(401, {"error": "unauthorized"})
        tok = u.path.rsplit("/", 1)[-1]
        if tok in shares:
            del shares[tok]; return self._json(200, {"deleted": tok})
        return self._json(404, {"error": "not found"})
HTTPServer(("127.0.0.1", PORT), H).serve_forever()
PY

export HY2_ROOT="$TMP/root" INSTALL_DIR="$TMP/root/root/catmi/hy2" HY2_ETC="$TMP/root/etc/hysteria"
export SHARE_SERVICE_URL="http://127.0.0.1:$PORT" SHARE_ADMIN_TOKEN="test-admin-token"
# 隔离: 本机若真装了分享服务, admin.token 文件会抢在 env 前面污染假服务
export SHARE_ETC="$TMP/share-etc" SHARE_ENV_FILE="$TMP/share-etc/env" SHARE_PORT_FILE="$TMP/share-port" SHARE_ADMIN_TOKEN_FILE="$TMP/no-admin-token"
export SHARE_SERVICE_INSTALL_CMD="nohup python3 $TMP/fake_share.py $PORT >/dev/null 2>&1 & echo \$! > $TMP/svc.pid; sleep 1"
mkdir -p "$HY2_ETC" "$INSTALL_DIR" "$TMP/nodes" "$TMP/client/nodes"
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$TMP/k.key" -out "$TMP/c.crt" \
  -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
cat > "$HY2_ETC/snode.yaml" <<EOF
listen: :18914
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
EOF

# 1) 服务未装: share create 默认自动安装 (install cmd 拉起假服务) 并真创建
out=$(bash "$PANEL" --json share create --name snode --format uri --host 198.51.100.10 2>"$TMP/err1"); rc=$?
[[ $rc -eq 0 ]] && ok "未装自动安装后 create 成功" || { bad "未装自动安装后 create 成功 rc=$rc"; cat "$TMP/err1"; echo "$out"; }
url1=$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["url"])' 2>/dev/null)
[[ "$url1" == "http://198.51.100.10:$PORT/share/"* ]] \
  && ok "无域名链接用节点对外主机+分享端口 (不拼回环)" || bad "链接主机不对: $url1"

# 2) 完成页打印两版转交链接 (公开前缀指向隔离服务便于拉取验证)
sed '/^main "\$@\"$/d' "$PANEL" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/root/etc/hysteria"; INSTALL_DIR="$TMP/root/root/catmi/hy2"; NODES_OUT_DIR="$TMP/nodes"
export HY2_SHARE_PUBLIC_BASE="http://127.0.0.1:$PORT"
NODE_PUBLIC_IP=198.51.100.10
out=$(node_export_client snode 2>&1)
[[ "$out" == *"分享服务转交链接"* && "$out" == *"M内核(Mihomo)客户端导入: http://127.0.0.1:$PORT/share/"* ]] \
  && ok "完成页打印 M内核转交链接" || { bad "完成页打印 M内核转交链接"; echo "$out" | head -n 30; }
[[ "$out" == *"HY2 客户端导入:"*"http://127.0.0.1:$PORT/share/"* ]] \
  && ok "完成页打印 HY2 转交链接" || bad "完成页打印 HY2 转交链接"
murl=$(printf '%s\n' "$out" | sed -n 's/.*M内核(Mihomo)客户端导入: //p' | head -1)
uurl=$(printf '%s\n' "$out" | sed -n 's/.*HY2 客户端导入:[[:space:]]*//p' | head -1)

# 3) M 版内容 = proxies 整段 + proxy-groups (M 客户端可导入)
mbody=$(curl -fsS "$murl")
[[ "$mbody" == *"proxies:"* && "$mbody" == *"type: hysteria2"* && "$mbody" == *"proxy-groups:"* ]] \
  && ok "M 版分享内容是 proxies 整段" || bad "M 版分享内容: $mbody"

# 4) 客户端 --url 拉分享链接导入闭环
CLIENT_DIR="$TMP/client"; CLIENT_NODE_DIR="$TMP/client/nodes"
out=$(bash "$PANEL" --json client import --url "$uurl" 2>&1); rc=$?
# CLI 子进程用默认客户端目录, 伪根下应收进 HY2_ROOT; 只断言成功信封
[[ $rc -eq 0 && "$out" == *'"ok": true'* ]] \
  && ok "client import --url 分享链接导入成功" || { bad "client import --url rc=$rc"; echo "$out"; }

# 5) list / revoke 真通
out=$(bash "$PANEL" --json share list 2>/dev/null)
cnt=$(printf '%s' "$out" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["data"]["count"])' 2>/dev/null)
[[ "${cnt:-0}" -ge 3 ]] && ok "share list 真通 (count=$cnt)" || bad "share list count=$cnt"
tok="${uurl##*/}"
out=$(bash "$PANEL" --json share revoke --token "$tok" 2>/dev/null); rc=$?
[[ $rc -eq 0 && "$out" == *'"revoked": true'* ]] && ok "share revoke 真通" || bad "share revoke: $out"
curl -fsS "$uurl" >/dev/null 2>&1 && bad "吊销后链接应失效" || ok "吊销后链接失效"

# 6) --no-auto-install 缺失明确报错不假成功 (换死端口)
out=$(SHARE_SERVICE_URL="http://127.0.0.1:1" bash "$PANEL" --json share create \
  --name snode --no-auto-install 2>/dev/null); rc=$?
[[ $rc -eq 7 && "$out" == *MISSING_DEPENDENCY* ]] \
  && ok "禁用自动安装时缺失 exit7 明说" || bad "no-auto-install rc=$rc $out"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

#!/usr/bin/env python3
"""Share-Service adapter: provider=hysteria2. Detect -> auto-install -> create/list/revoke."""
import argparse, json, os, subprocess, sys, urllib.request, urllib.error

BASE = os.environ.get("SHARE_SERVICE_URL", "http://127.0.0.1:9443")
PROVIDER = "hysteria2"

def req(method, path, body=None, token=None):
    r = urllib.request.Request(BASE + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Content-Type": "application/json", **({"Authorization": "Bearer " + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=10) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        try: return e.code, json.loads(e.read() or b"{}")
        except Exception: return e.code, {}

def token():
    for p in (os.environ.get("SHARE_ADMIN_TOKEN_FILE", ""), "/opt/proxy-share-service/admin.token",
              "/etc/proxy-share-service/admin.token"):
        if p and os.path.exists(p):
            return open(p).read().strip()
    return os.environ.get("SHARE_ADMIN_TOKEN", "")

def ensure():
    try:
        st, h = req("GET", "/api/v1/health")
        if st == 200: return h
    except Exception:
        pass
    if os.environ.get("HY2_SHARE_AUTO_INSTALL", "1") == "0":
        print(json.dumps({"ok": False, "error": "share service missing"})); sys.exit(1)
    subprocess.run("curl -fsSL https://raw.githubusercontent.com/mi1314cat/Share-Service/main/install.sh | bash",
                   shell=True, check=False)
    st, h = req("GET", "/api/v1/health")
    if st != 200:
        print(json.dumps({"ok": False, "error": "share service install failed"})); sys.exit(1)
    return h

def main():
    ap = argparse.ArgumentParser(prog="kctl share")
    ap.add_argument("op", choices=["create", "list", "revoke", "ensure"])
    ap.add_argument("--content-file")
    # --ttl 单位: 秒。Share-Service API 字段名是 ttl（秒，0=永久）；
    # 曾误发 ttl_seconds，未知字段被服务端忽略 → ttl=0 变永久链接。
    ap.add_argument("--ttl", type=int, default=86400)
    ap.add_argument("--max-uses", type=int, default=1); ap.add_argument("--token")
    ap.add_argument("--json", action="store_true"); ap.add_argument("--yes", action="store_true")
    a = ap.parse_args()
    h = ensure()
    if a.op == "ensure":
        print(json.dumps({"ok": True, "health": h})); return 0
    tk = token()
    if not tk:
        print(json.dumps({"ok": False, "error": "admin token not found"})); return 1
    if a.op == "create":
        if not a.content_file or not os.path.exists(a.content_file):
            print(json.dumps({"ok": False, "error": "content file required"})); return 2
        if a.ttl < 0 or a.max_uses < 0:
            print(json.dumps({"ok": False, "error": "--ttl/--max-uses must be >= 0"})); return 2
        content = open(a.content_file).read()
        st, r = req("POST", "/api/v1/shares",
                    {"provider": PROVIDER, "type": "node", "content": content,
                     "ttl": a.ttl, "max_uses": a.max_uses}, tk)
        if st not in (200, 201):
            print(json.dumps({"ok": False, "status": st, "resp": r})); return 1
        base = (h.get("public_base") or BASE).rstrip("/")
        print(json.dumps({"ok": True, "token": r.get("token"),
                          "url": f"{base}/share/{r.get('token')}",
                          "ttl": a.ttl, "expires_at": r.get("expires_at"),
                          "max_uses": a.max_uses}))
        return 0
    if a.op == "list":
        st, r = req("GET", f"/api/v1/shares?provider={PROVIDER}", token=tk)
        print(json.dumps({"ok": st == 200, "shares": r})); return 0 if st == 200 else 1
    if a.op == "revoke":
        if not a.token:
            print(json.dumps({"ok": False, "error": "--token required"})); return 2
        st, r = req("DELETE", f"/api/v1/shares/{a.token}?provider={PROVIDER}", token=tk)
        print(json.dumps({"ok": st in (200, 204, 404), "status": st})); return 0 if st in (200, 204, 404) else 1

if __name__ == "__main__":
    sys.exit(main())

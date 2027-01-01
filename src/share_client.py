#!/usr/bin/env python3
"""Share-Service adapter: provider=hysteria2. Detect -> create/list/revoke.

只读/普通命令不自动安装（T-049）：Share-Service 缺失明确 MISSING_DEPENDENCY/exit 7；
只有显式 --auto-install（或 HY2_SHARE_AUTO_INSTALL=1）才自动安装。

Contract (hy2-cli share): single-line JSON envelope {ok,code,message,data,meta}
plus legacy top-level keys (url/token/shares/health) for existing callers.
create accepts exactly one content source:
  --content-file F          opaque file content (legacy)
  --all                     all currently active nodes, exported fresh
  --name N [--name N...]    named nodes, exported fresh
--format uri|mihomo|sing-box|hysteria applies to --all/--name (default uri:
one hysteria2:// URI per line). Node add/delete does not mutate already
issued shares (content is immutable in Share-Service); re-create to refresh.
"""
import argparse, json, os, subprocess, sys, urllib.request, urllib.error

BASE = os.environ.get("SHARE_SERVICE_URL", "http://127.0.0.1:9443")
PROVIDER = "hysteria2"
META = {"schema": 1, "project": "hysteria2"}


def emit(ok, code, message, data, legacy=None):
    out = {"ok": ok, "code": code, "message": message, "data": data, "meta": META}
    if legacy:
        out.update(legacy)
    print(json.dumps(out, ensure_ascii=False))
    return 0 if ok else 1


def fail(code, message, rc, data=None, legacy=None):
    out = {"ok": False, "code": code, "message": message, "data": data, "meta": META}
    if legacy:
        out.update(legacy)
    print(json.dumps(out, ensure_ascii=False))
    return rc


class Parser(argparse.ArgumentParser):
    def error(self, message):
        if "--json" in sys.argv:
            sys.exit(fail("INVALID_ARGUMENT", message, 2))
        super().error(message)


def req(method, path, body=None, token=None):
    r = urllib.request.Request(BASE + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Content-Type": "application/json",
                 **({"Authorization": "Bearer " + token} if token else {})})
    try:
        with urllib.request.urlopen(r, timeout=10) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except Exception:
            return e.code, {}


def admin_token():
    for p in (os.environ.get("SHARE_ADMIN_TOKEN_FILE", ""),
              "/opt/proxy-share-service/admin.token",
              "/etc/proxy-share-service/admin.token"):
        if p and os.path.exists(p):
            return open(p).read().strip()
    return os.environ.get("SHARE_ADMIN_TOKEN", "")


def ensure(auto_install=False):
    """Return health dict, or None after emitting an error envelope.

    缺失时默认不自动安装（只读命令尤其不许有安装副作用）；
    auto_install=True（--auto-install 或 HY2_SHARE_AUTO_INSTALL=1）才装。
    """
    try:
        st, h = req("GET", "/api/v1/health")
        if st == 200:
            return h
    except Exception:
        pass
    if not (auto_install or os.environ.get("HY2_SHARE_AUTO_INSTALL") == "1"):
        fail("MISSING_DEPENDENCY",
             "share service missing（未自动安装；要装请显式 share ensure --auto-install）", 7)
        return None
    subprocess.run("curl -fsSL https://raw.githubusercontent.com/mi1314cat/Share-Service/main/install.sh | bash",
                   shell=True, check=False)
    try:
        st, h = req("GET", "/api/v1/health")
    except Exception:
        st, h = 0, {}
    if st != 200:
        fail("MISSING_DEPENDENCY", "share service install failed", 7)
        return None
    return h


def hy2_cli(*args):
    here = os.path.dirname(os.path.abspath(__file__))
    script = os.path.join(os.path.dirname(here), "hy2-panel-b.sh")
    r = subprocess.run(["bash", script, "--json"] + list(args),
                       capture_output=True, text=True, timeout=120,
                       stdin=subprocess.DEVNULL)
    try:
        doc = json.loads(r.stdout.strip().splitlines()[-1])
    except Exception:
        doc = {}
    return r.returncode, doc


def build_content(names, fmt):
    """Export named nodes fresh via hy2-cli; return (content, error_tuple)."""
    uris, proxies, outbounds, native = [], [], [], []
    for name in names:
        export_fmt = "share-url" if fmt in ("uri", "share-url") else fmt
        rc, doc = hy2_cli("server", "node", "export", "--name", name,
                       "--format", export_fmt, "--reveal")
        data = doc.get("data") or {}
        formats = data.get("formats") or {}
        entry = (formats.get("share_url") if export_fmt == "share-url"
                 else formats.get(fmt) or formats.get(fmt.replace("-", "_"))) or {}
        if rc != 0 or not doc.get("ok") or not entry.get("supported"):
            return None, ("NOT_FOUND" if rc == 4 else "INTERNAL",
                          "节点 %s 导出失败: %s" % (name, doc.get("message") or entry.get("reason") or rc),
                          4 if rc == 4 else 1)
        if fmt in ("uri", "share-url"):
            uri = entry.get("share_url") or data.get("share_url")
            if not uri:
                return None, ("INTERNAL", "节点 %s 没有 share_url" % name, 1)
            uris.append(uri)
        elif fmt == "mihomo":
            try:
                import yaml
                frag = yaml.safe_load(entry.get("config") or "") or {}
            except Exception as e:
                return None, ("INTERNAL", "mihomo 产物解析失败: %s" % e, 1)
            proxies.extend(frag.get("proxies") or [])
        elif fmt == "sing-box":
            try:
                frag = json.loads(entry.get("config") or "{}")
            except Exception as e:
                return None, ("INTERNAL", "sing-box 产物解析失败: %s" % e, 1)
            outbounds.extend(frag.get("outbounds") or [frag])
        elif fmt == "hysteria":
            native.append(entry.get("config") or "")
    if fmt in ("uri", "share-url"):
        return "\n".join(uris) + "\n", None
    if fmt == "mihomo":
        import yaml
        return yaml.safe_dump({"proxies": proxies}, allow_unicode=True,
                              sort_keys=False), None
    if fmt == "sing-box":
        return json.dumps({"outbounds": outbounds}, ensure_ascii=False,
                          indent=2) + "\n", None
    if len(native) != 1:
        return None, ("INVALID_ARGUMENT",
                      "hysteria 原生格式一份配置只能含一个节点；多节点请用 --format uri|mihomo|sing-box", 2)
    return native[0], None


def main():
    ap = Parser(prog="hy2 share")
    ap.add_argument("op", choices=["create", "list", "revoke", "ensure"])
    ap.add_argument("--content-file")
    ap.add_argument("--all", action="store_true",
                    help="create: 含全部当前 active 节点（现导出，不用旧产物）")
    ap.add_argument("--name", action="append", default=[],
                    help="create: 指定节点，可重复")
    ap.add_argument("--format", default="uri",
                    choices=["uri", "share-url", "mihomo", "sing-box", "hysteria"],
                    help="--all/--name 的产物格式（默认 uri，一行一个节点）")
    # --ttl 单位: 秒。Share-Service API 字段名是 ttl（秒，0=永久）；
    # 曾误发 ttl_seconds，未知字段被服务端忽略 → ttl=0 变永久链接。
    ap.add_argument("--ttl", type=int, default=86400)
    ap.add_argument("--max-uses", type=int, default=1)
    ap.add_argument("--token")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--yes", action="store_true")
    ap.add_argument("--auto-install", action="store_true",
                    help="Share-Service 缺失时允许自动安装（默认不装，明确 exit 7）")
    a = ap.parse_args()

    h = ensure(auto_install=a.auto_install)
    if h is None:
        return 7
    if a.op == "ensure":
        return emit(True, "OK", "ok", h, {"health": h})
    tk = admin_token()
    if not tk:
        return fail("MISSING_DEPENDENCY", "admin token not found", 7)

    if a.op == "create":
        sources = bool(a.content_file) + bool(a.all) + bool(a.name)
        if sources != 1:
            return fail("INVALID_ARGUMENT",
                        "create 必须且只能给一个内容来源: --content-file F | --all | --name N [--name N...]", 2)
        if a.ttl < 0 or a.max_uses < 0:
            return fail("INVALID_ARGUMENT", "--ttl/--max-uses must be >= 0", 2)
        names = []
        if a.content_file:
            if not os.path.exists(a.content_file):
                return fail("INVALID_ARGUMENT", "content file required", 2)
            content = open(a.content_file, encoding="utf-8").read()
        else:
            if a.all:
                rc, doc = hy2_cli("server", "nodes")
                nodes = (doc.get("data") or {}).get("nodes") or []
                names = [n["name"] for n in nodes if n.get("active")]
                if rc != 0 or not names:
                    return fail("NOT_FOUND", "没有 active 节点可分享（先 server nodes 看状态）", 4)
            else:
                names = a.name
            content, err = build_content(names, a.format)
            if err:
                return fail(err[0], err[1], err[2])
        ctype = {"uri": "text/plain", "yaml": "text/yaml",
                 "json": "application/json"}.get(getattr(a, "format", ""), "text/plain")
        st, r = req("POST", "/api/v1/shares",
                    {"provider": PROVIDER, "type": "node", "content": content,
                     "content_type": ctype,
                     "ttl": a.ttl, "max_uses": a.max_uses}, tk)
        if st not in (200, 201):
            return fail("SHARE_ERROR", "share create failed (HTTP %s)" % st, 1,
                        {"status": st, "resp": r}, {"status": st, "resp": r})
        base = (h.get("public_base") or BASE).rstrip("/")
        data = {"token": r.get("token"), "url": "%s/share/%s" % (base, r.get("token")),
                "ttl": a.ttl, "expires_at": r.get("expires_at"),
                "max_uses": a.max_uses, "provider": PROVIDER,
                "nodes": names, "format": a.format if names else "content-file",
                "content_bytes": len(content.encode("utf-8"))}
        return emit(True, "OK", "ok", data,
                    {"token": data["token"], "url": data["url"], "ttl": a.ttl,
                     "expires_at": data["expires_at"], "max_uses": a.max_uses})

    if a.op == "list":
        st, r = req("GET", "/api/v1/shares?provider=%s" % PROVIDER, token=tk)
        if st != 200:
            return fail("SHARE_ERROR", "share list failed (HTTP %s)" % st, 1,
                        {"status": st}, {"shares": r})
        return emit(True, "OK", "ok", r, {"shares": r})

    if a.op == "revoke":
        if not a.token:
            return fail("INVALID_ARGUMENT", "--token required", 2)
        st, r = req("DELETE", "/api/v1/shares/%s?provider=%s" % (a.token, PROVIDER),
                    token=tk)
        if st in (200, 204):
            return emit(True, "OK", "revoked",
                        {"status": st, "revoked": True, "already_gone": False},
                        {"status": st})
        if st == 404:
            # 幂等吊销不算失败，但必须如实说这次没有吊销掉任何东西
            return emit(True, "OK", "already gone (not found)",
                        {"status": st, "revoked": False, "already_gone": True},
                        {"status": st})
        return fail("SHARE_ERROR", "share revoke failed (HTTP %s)" % st, 1,
                    {"status": st, "revoked": False}, {"status": st})
    return 2


if __name__ == "__main__":
    sys.exit(main())

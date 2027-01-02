#!/usr/bin/env python3
"""Share-Service adapter: provider=hysteria2. Detect -> create/list/revoke.

建分享/ensure 默认自动安装 Share-Service（陈平 2027-01-01：转交靠分享服务，
不让用户手动装）；HY2_SHARE_AUTO_INSTALL=0 或 --no-auto-install 才禁用。
list/revoke 只读/清理不自动安装，缺失明确 MISSING_DEPENDENCY/exit 7。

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
import argparse, json, os, re, subprocess, sys, urllib.parse, urllib.request, urllib.error

# 隔离环境 (HY2_ROOT 伪根): 分享服务路径一律收进伪根, 不探测/不安装真系统
# 服务 (FED-001/6)。显式 SHARE_SERVICE_URL = 调用方明确指向的服务才允许连;
# 显式 SHARE_ETC/SHARE_PORT_FILE 同理视为明确指定。
HY2_ROOT = os.environ.get("HY2_ROOT", "").strip()
ISOLATED = bool(HY2_ROOT)
ETC = os.environ.get("SHARE_ETC") or (
    os.path.join(HY2_ROOT, "etc/proxy-share-service") if ISOLATED
    else "/etc/proxy-share-service")
ENV_FILE = os.environ.get("SHARE_ENV_FILE", os.path.join(ETC, "env"))
PORT_FILE = os.environ.get("SHARE_PORT_FILE") or (
    os.path.join(HY2_ROOT, "run/proxy-share-service/port") if ISOLATED
    else "/run/proxy-share-service/port")


def isolated_blocked():
    """伪根下且未显式指定服务地址: 禁止碰真分享服务/真系统安装。"""
    return ISOLATED and not os.environ.get("SHARE_SERVICE_URL", "").strip()


def _env_file_val(key):
    try:
        for line in open(ENV_FILE, encoding="utf-8"):
            line = line.strip()
            if line.startswith(key + "="):
                return line.split("=", 1)[1].strip().strip('"').strip("'")
    except OSError:
        pass
    return ""


def admin_base():
    """管理 API 恒回环（显式 SHARE_SERVICE_URL 除外）；端口走端口文件>env>9443，
    不写死 9443（端口回避后实际端口不同，旧版写死是没真用上的原因之一）。"""
    v = os.environ.get("SHARE_SERVICE_URL", "").strip().rstrip("/")
    if v:
        return v
    port = ""
    try:
        port = open(PORT_FILE, encoding="utf-8").read().strip()
    except OSError:
        pass
    port = port or _env_file_val("SHARE_PORT") or os.environ.get("SHARE_PORT", "9443")
    return "http://127.0.0.1:%s" % port


def public_base(health=None, record=None, content=""):
    """公开链接前缀: env > 服务 env 文件 > health.public_base > 记录 url >
    内容里节点对外主机+分享端口（无域名时也能转交，不拼回环冒充）。"""
    for v in (os.environ.get("HY2_SHARE_PUBLIC_BASE", ""),
              os.environ.get("SHARE_PUBLIC_BASE", ""),
              _env_file_val("SHARE_PUBLIC_BASE"),
              (health or {}).get("public_base") or ""):
        v = str(v).strip().rstrip("/")
        if v:
            return v, "configured"
    rec_url = str((record or {}).get("url") or "").strip()
    if rec_url:
        return rec_url.rsplit("/share/", 1)[0], "record"
    host = os.environ.get("HY2_SHARE_PUBLIC_HOST", "").strip()
    if not host and content:
        m = re.search(r"hysteria2://[^@\s]+@\[([^\]]+)\]", content) or \
            re.search(r"hysteria2://[^@\s]+@([^:\s/?#]+)", content)
        if m:
            host = m.group(1).strip("[]")
        else:
            # Mihomo YAML: 真解析 proxies[0].server (字符串才算)。
            # 旧正则 `server:\s*(\S+)` 在 server 是列表时跨行抓到 "-",
            # 拼出 http://-:9443 这种没地址的链接 (陈平 2027-01-02 实测)。
            try:
                import yaml
                frag = yaml.safe_load(content) or {}
                proxies = frag.get("proxies") or []
                if proxies and isinstance(proxies[0], dict):
                    srv = proxies[0].get("server")
                    if isinstance(srv, str):
                        host = srv.strip().strip("[]")
            except Exception:
                pass
            if not host:
                m = re.search(r"^[^\S\n]*server:[^\S\n]*([^\s]+)", content, re.M)
                if m and m.group(1) not in ("-", "[]"):
                    host = m.group(1).strip("\"'[]")
    if host and host not in ("127.0.0.1", "localhost", "::1", "-", "[]") \
            and re.fullmatch(r"[A-Za-z0-9._:-]+", host):
        port = urllib.parse.urlparse(admin_base()).port or 9443
        shown = "[%s]" % host if ":" in host else host
        return "http://%s:%s" % (shown, port), "node-host"
    return admin_base(), "loopback"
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
    r = urllib.request.Request(admin_base() + path, method=method,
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
    cands = [os.environ.get("SHARE_ADMIN_TOKEN_FILE", ""),
             os.path.join(ETC, "admin.token")]
    if not ISOLATED:
        cands.append("/opt/proxy-share-service/admin.token")
    for p in cands:
        if p and os.path.exists(p):
            return open(p).read().strip()
    return os.environ.get("SHARE_ADMIN_TOKEN", "")


def ensure(auto_install=None):
    """Return health dict, or None after emitting an error envelope.

    auto_install=None 表示按命令默认（create/ensure 自动装，list/revoke 不装）；
    HY2_SHARE_AUTO_INSTALL=0 全局禁用自动安装，=1 全局允许。
    """
    if isolated_blocked():
        # 伪根/隔离: 不探测真服务 (127.0.0.1:9443 可能是现网), 不自动安装
        # 到真系统路径。显式 SHARE_SERVICE_URL 指向隔离服务才放行 (见上)。
        fail("MISSING_DEPENDENCY",
             "隔离环境 (HY2_ROOT=%s) 下拒绝自动安装/连接真分享服务；"
             "如需在隔离内测分享，请显式设 SHARE_SERVICE_URL 指向隔离服务，"
             "或去掉 HY2_ROOT 在真机执行 share ensure" % HY2_ROOT, 7,
             {"isolated": True, "hy2_root": HY2_ROOT})
        return None
    try:
        st, h = req("GET", "/api/v1/health")
        if st == 200:
            return h
    except Exception:
        pass
    env = os.environ.get("HY2_SHARE_AUTO_INSTALL", "")
    allowed = env == "1" or (env != "0" and bool(auto_install))
    if not allowed:
        fail("MISSING_DEPENDENCY",
             "分享服务未安装/未运行（未自动安装；建分享默认会自动安装，"
             "或显式 share ensure --auto-install）", 7)
        return None
    print("分享服务未检测到，正在自动安装…", file=sys.stderr)
    cmd = os.environ.get("SHARE_SERVICE_INSTALL_CMD") or (
        "curl -fsSL https://raw.githubusercontent.com/mi1314cat/Share-Service/main/install.sh | bash")
    subprocess.run(cmd, shell=True, check=False,
                   stdout=sys.stderr, stderr=sys.stderr)
    try:
        st, h = req("GET", "/api/v1/health")
    except Exception:
        st, h = 0, {}
    if st != 200:
        fail("MISSING_DEPENDENCY",
             "分享服务自动安装后仍不可用（检查网络/systemd 后重试 share ensure）", 7)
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


def build_content(names, fmt, host="", user=""):
    """Export named nodes fresh via hy2-cli; return (content, error_tuple)."""
    uris, proxies, outbounds, native = [], [], [], []
    for name in names:
        export_fmt = "share-url" if fmt in ("uri", "share-url") else fmt
        args = ["server", "node", "export", "--name", name,
                "--format", export_fmt, "--reveal"]
        if host:
            args += ["--host", host]
        if user:
            args += ["--user", user]
        rc, doc = hy2_cli(*args)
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
        names_out = [p.get("name") for p in proxies if isinstance(p, dict) and p.get("name")]
        return yaml.safe_dump(
            {"proxies": proxies,
             "proxy-groups": [{"name": "节点选择", "type": "select",
                               "proxies": names_out}]},
            allow_unicode=True, sort_keys=False), None
    if fmt == "sing-box":
        return json.dumps({"outbounds": outbounds}, ensure_ascii=False,
                          indent=2) + "\n", None
    if len(native) != 1:
        return None, ("INVALID_ARGUMENT",
                      "hysteria 原生格式一份配置只能含一个节点；多节点请用 --format uri|mihomo|sing-box", 2)
    return native[0], None


def main():
    ap = Parser(prog="hy2 share")
    ap.add_argument("op", choices=["create", "list", "revoke", "ensure", "status"])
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
                    help="Share-Service 缺失时自动安装（create/ensure 本就默认自动装）")
    ap.add_argument("--no-auto-install", action="store_true",
                    help="禁用自动安装（缺失明确 exit 7）")
    ap.add_argument("--host", default="", help="create --name/--all: 节点对外地址（IPv4/IPv6）")
    ap.add_argument("--user", default="", help="create --name: 多用户节点选用户")
    a = ap.parse_args()

    if a.op == "status":
        # 只读状态 (菜单「分享服务管理→状态」/ CLI share status): 不自动安装,
        # 没装也 ok=true 如实报 installed=false + 应在的地址/端口, 不假成功。
        base = admin_base()
        parsed = urllib.parse.urlparse(base)
        health, installed = {}, False
        if not isolated_blocked():
            try:
                st, h = req("GET", "/api/v1/health")
                if st == 200 and isinstance(h, dict):
                    health, installed = h, True
            except Exception:
                pass
        pub, pub_src = public_base(health)
        data = {"installed": installed, "running": installed,
                "admin_base": base, "host": parsed.hostname or "",
                "port": parsed.port or health.get("port"),
                "public_base": pub, "public_base_source": pub_src,
                "provider": PROVIDER, "health": health,
                "isolated": ISOLATED,
                "auto_install": os.environ.get("HY2_SHARE_AUTO_INSTALL", "") != "0",
                "hint": ("" if installed else
                         "隔离环境 (HY2_ROOT) 未探测真分享服务; 显式设 "
                         "SHARE_SERVICE_URL 指向隔离服务才连接"
                         if isolated_blocked() else
                         "分享服务未安装/未运行; 生成链接或 share ensure 会自动安装")}
        return emit(True, "OK", "ok" if installed else "not installed", data,
                    {"health": health, "installed": installed})
    auto = False if a.no_auto_install else (True if a.auto_install or a.op in ("create", "ensure") else False)
    h = ensure(auto_install=auto)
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
            content, err = build_content(names, a.format, a.host, a.user)
            if err:
                return fail(err[0], err[1], err[2])
        ctype = {"uri": "text/plain", "share-url": "text/plain",
                 "mihomo": "text/yaml", "hysteria": "text/yaml",
                 "sing-box": "application/json"}.get(a.format, "text/plain")
        st, r = req("POST", "/api/v1/shares",
                    {"provider": PROVIDER, "type": "node", "content": content,
                     "content_type": ctype,
                     "ttl": a.ttl, "max_uses": a.max_uses,
                     "meta": {"source": "hy2-panel", "nodes": names,
                              "format": a.format}}, tk)
        if st not in (200, 201):
            return fail("SHARE_ERROR", "share create failed (HTTP %s)" % st, 1,
                        {"status": st, "resp": r}, {"status": st, "resp": r})
        base, base_src = public_base(h, r, content)
        data = {"token": r.get("token"), "url": "%s/share/%s" % (base, r.get("token")),
                "public_base": base, "public_base_source": base_src,
                "url_is_loopback": base_src == "loopback",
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
        base, base_src = public_base(h)
        shares = r.get("shares") if isinstance(r, dict) else r
        if isinstance(shares, list):
            for rec in shares:
                if isinstance(rec, dict) and rec.get("token") and not rec.get("url"):
                    rec["url"] = "%s/share/%s" % (base, rec["token"])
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

#!/usr/bin/env python3
"""HY2 接入 warp-core（可选增强，hy2-cli warp 的唯一实现）。

只调用 warp-core CLI/JSON 契约，不实现注册/WireGuard。形态：
  HY2 节点 yaml --acl--> warp_feeder(socks5 127.0.0.1:<feeder_port>)
                --> 本地 sing-box feeder（socks inbound 保留域名 ->
                    endpoint warp / selector[warp, warp-direct-v4]）
fail-open 默认开：feeder selector + warp-core watchdog 真查 trace 切换；
closed 时 feeder 直连 warp endpoint，无直连回退。落地故障切 WARP
（landing-failover）HY2 无可靠优先级机制，明确报错不支持。
规则顺序：落地 > 域名 suffix > 节点标记 > 原 acl/直连。
出站 IPv4-only 由 feeder endpoint 严格单族 + feeder 内 IPv6 目标 reject 保证
（HY2 acl 不能放 CIDR 护栏：reject(::/0) 会对域名目标解析后匹配、误杀有 AAAA 的域名，RN 真机实测）；
入站 listen 双栈不动。没装 warp-core 时不生成拥有配置、不调用，
建节点正常走原出口；启用标记/域名/落地时 ensure 自动一键安装（可关）。
状态 <install>/warp.json（0600）；独立账号 WARP_CORE_HOME=<install>/warp-core-home。
"""
import argparse
import contextlib
import fcntl
import builtins
import ipaddress
import json
import os
import re
import secrets
import socket
import shutil
import subprocess
import sys
import time
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

META = {"schema": 1, "project": "hysteria2"}
INSTALL_URL = "https://raw.githubusercontent.com/mi1314cat/warp-core/main/install.sh"
# 转化器二进制不进 HY2 仓/包: 缺失时从对应内核项目 GitHub 一键拉取安装后调用
FEEDER_INSTALL_URLS = {
    "sing-box": "https://raw.githubusercontent.com/mi1314cat/sb-panel/main/install.sh",
    "xray": "https://raw.githubusercontent.com/mi1314cat/xray-panel/main/install.sh",
}
FEEDER_TAG = "warp_feeder"      # HY2 ACL 出站名只认 [A-Za-z0-9_]，不能带 -
LANDING_TAG = "warp_landing"
DIRECT_V4_TAG = "warp_direct_v4"  # 未标记直连 IPv4 护栏出站
OWNED_BEGIN = "warp-core owned begin (hy2 warp; cleanup removes)"
OWNED_BEGIN_LEGACY = "warp-core owned begin (" + chr(107) + "ctl warp; cleanup removes)"  # T-048 前旧标记兼容识别
OWNED_END = "warp-core owned end"
EXIT_OK, EXIT_FAIL, EXIT_USAGE, EXIT_UNSUPPORTED = 0, 1, 2, 3
EXIT_NOT_FOUND, EXIT_CONFLICT, EXIT_MISSING = 4, 5, 7
_DOMAIN_RE = re.compile(
    r"^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$")
_NODE_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.-]*$")


class WarpError(Exception):
    def __init__(self, code, message, rc=EXIT_FAIL, data=None):
        super().__init__(message)
        self.code, self.message, self.rc, self.data = code, message, rc, data


# ------------------------------------------------------------------ 环境/路径
class Env:
    def __init__(self, environ=None):
        e = os.environ if environ is None else environ
        self.e = e
        root = (e.get("HY2_ROOT") or "").strip()
        self.root = root
        install = (e.get("HY2_WARP_INSTALL_ROOT") or "").strip()
        if not install:
            install = (str(Path(root) / "root/catmi/hy2") if root
                       else (e.get("INSTALL_DIR") or "/root/catmi/hy2"))
        self.install = Path(install)
        etc = (e.get("HY2_ETC") or "").strip()
        if root and (not etc or etc == "/etc/hysteria"):
            etc = str(Path(root) / "etc/hysteria")
        self.etc = Path(etc or "/etc/hysteria")
        home = (e.get("HY2_WARP_HOME") or "").strip()
        self.warp_home = Path(home) if home else self.install / "warp-core-home"
        self.production = str(self.etc) == "/etc/hysteria" and not root

    @property
    def state_path(self):
        return self.install / "warp.json"

    @property
    def feeder_config(self):
        return self.install / "warp-feeder.json"

    @property
    def feeder_config_xray(self):
        return self.install / "warp-feeder-xray.json"

    def feeder_config_for(self, kernel):
        return (self.feeder_config_xray if kernel == "xray"
                else self.feeder_config)

    @property
    def watchdog_pid(self):
        return self.install / "warp-watchdog.pid"

    @property
    def watchdog_log(self):
        return self.install / "warp-watchdog.log"

    @property
    def watchdog_state(self):
        return self.install / "warp-watchdog-state.json"

    @property
    def feeder_pid(self):
        return self.install / "warp-feeder.pid"

    @property
    def feeder_log(self):
        return self.install / "warp-feeder.log"

    @property
    def events_log(self):
        return self.install / "warp-events.log"


def node_file(env, name):
    return env.etc / ("config.yaml" if name == "default" else f"{name}.yaml")


def _is_placeholder(path):
    try:
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.lstrip().startswith("#"):
                continue
            if "your.domain.net" in line or "your@email.com" in line:
                return True
    except OSError:
        pass
    return False


def list_nodes(env):
    names = []
    if not env.etc.is_dir():
        return names
    cfg = env.etc / "config.yaml"
    if cfg.is_file() and not _is_placeholder(cfg):
        names.append("default")
    for f in sorted(env.etc.glob("*.yaml")):
        if f.name != "config.yaml":
            names.append(f.stem)
    return names


# ------------------------------------------------------------------ 状态
def normalize_feeder_kernel(raw):
    v = str(raw or "").strip().lower()
    if v in ("sing-box", "singbox", "sb"):
        return "sing-box"
    if v == "xray":
        return "xray"
    raise WarpError("INVALID_ARGUMENT",
                    f"HY2_WARP_FEEDER_KERNEL 不合法: {raw!r}"
                    "（要 xray|singbox）", EXIT_USAGE)


def default_state():
    return {"version": 1, "marked_nodes": [], "pending_nodes": [], "domains": [],
            "fail_open": True, "landing_failover": True,
            "auto_install": True, "landing_nodes": {},
            "feeder_port": 19093, "probe_port": 19094, "clash_port": 19095,
            "clash_secret": "", "ip_history": {}, "recovery": {},
            "feeder_kernel": "sing-box", "feeder_mode_outbound": "warp",
            "ports_env_base": {}}


def normalize_domain(raw):
    d = str(raw or "").strip().lower()
    d = re.sub(r"^[a-z][a-z0-9+.-]*://", "", d)
    d = d.split("/")[0].split(":")[0].lstrip("*.").rstrip(".")
    if not _DOMAIN_RE.match(d):
        raise WarpError("INVALID_ARGUMENT",
                        f"域名不合法: {raw!r}（要 example.com 形式，不要 IP/通配）",
                        EXIT_USAGE)
    return d


def validate_listen_addr(raw):
    """客户端 socks5/http listen 校验：host:port / [ipv6]:port / :port。

    与 hy2-panel-b.sh client_listen_validate 同一套规则（改一处改两处）。
    返回规范化地址；非法抛 WarpError(INVALID_ARGUMENT)。
    """
    s = str(raw or "").strip()
    err = WarpError("INVALID_ARGUMENT",
                    f"监听地址不合法: {raw!r}（要 host:port，如 127.0.0.1:1080、"
                    "[::1]:1080，端口 1-65535）", EXIT_USAGE)
    if not s or any(c.isspace() for c in s) or "://" in s or "/" in s:
        raise err
    if s.startswith("["):
        m = re.fullmatch(r"\[([0-9A-Fa-f:]+)\]:(\d+)", s)
        if not m:
            raise err
        host, port = m.group(1), int(m.group(2))
        try:
            ipaddress.IPv6Address(host)
        except ValueError:
            raise err
    else:
        if s.count(":") != 1:
            raise err
        host, _, p = s.partition(":")
        if not p.isdigit():
            raise err
        port = int(p)
        if host:
            try:
                ipaddress.IPv4Address(host)
            except ValueError:
                if not re.fullmatch(
                        r"[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?"
                        r"(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*", host):
                    raise err
    if not 1 <= port <= 65535:
        raise err
    return s


def _normalize_landing(raw):
    if raw is None:
        return {}
    if not isinstance(raw, dict):
        raise WarpError("INTERNAL", "warp.json landing_nodes 损坏，拒绝继续")
    out = {}
    for node, v in raw.items():
        if isinstance(v, str):
            v = {"addr": v}
        if not isinstance(v, dict) or not v.get("addr"):
            raise WarpError("INTERNAL", f"warp.json landing_nodes[{node}] 损坏")
        entry = {"addr": validate_listen_addr(v["addr"])}
        if v.get("username"):
            entry["username"] = str(v["username"])
        if v.get("password"):
            entry["password"] = str(v["password"])
        out[str(node)] = entry
    return out


def normalize_state(data, env=None):
    if data is None:
        out = default_state()
    else:
        if not isinstance(data, dict):
            raise WarpError("INTERNAL", "warp.json 损坏（不是对象），拒绝继续")
        out = default_state()
        marked = data.get("marked_nodes", data.get("marked", []))
        if isinstance(marked, dict):
            marked = [k for k, v in marked.items() if v]
        if not isinstance(marked, list) or not all(
                isinstance(x, str) for x in marked):
            raise WarpError("INTERNAL", "warp.json marked_nodes 损坏，拒绝继续")
        out["marked_nodes"] = list(dict.fromkeys(marked))
        pending = data.get("pending_nodes", [])
        if not isinstance(pending, list) or not all(
                isinstance(x, str) for x in pending):
            raise WarpError("INTERNAL", "warp.json pending_nodes 损坏，拒绝继续")
        # 已真正标记的节点不再是待定
        out["pending_nodes"] = [x for x in dict.fromkeys(pending)
                                if x not in out["marked_nodes"]]
        domains = data.get("domains", [])
        if isinstance(domains, str):
            domains = [d for d in domains.split(",") if d.strip()]
        if not isinstance(domains, list):
            raise WarpError("INTERNAL", "warp.json domains 损坏，拒绝继续")
        out["domains"] = list(dict.fromkeys(
            normalize_domain(d) for d in domains))
        if "fail_open" in data:
            out["fail_open"] = bool(data["fail_open"])
        elif data.get("fail_mode") in ("open", "closed"):
            out["fail_open"] = data["fail_mode"] == "open"
        out["landing_failover"] = bool(data.get("landing_failover", True))
        out["auto_install"] = bool(data.get("auto_install", True))
        out["landing_nodes"] = _normalize_landing(
            data.get("landing_nodes", data.get("landing")))
        # 出口四态互斥 (T-046): 落地 > WARP标记 > 待定, 低优先级残留直接摘除,
        # 避免 marked+landing 并存时选直连只摘一层又变回 WARP 的假迁移。
        out["marked_nodes"] = [x for x in out["marked_nodes"]
                               if x not in out["landing_nodes"]]
        out["pending_nodes"] = [x for x in out["pending_nodes"]
                                if x not in out["landing_nodes"]
                                and x not in out["marked_nodes"]]
        out["clash_secret"] = str(data.get("clash_secret") or "")
        out["feeder_kernel"] = normalize_feeder_kernel(
            data.get("feeder_kernel") or "sing-box")
        mode_out = str(data.get("feeder_mode_outbound") or "warp")
        if mode_out not in ("warp", "direct"):
            raise WarpError("INTERNAL",
                            "warp.json feeder_mode_outbound 损坏，拒绝继续")
        out["feeder_mode_outbound"] = mode_out
        hist = data.get("ip_history") or {}
        out["ip_history"] = hist if isinstance(hist, dict) else {}
        rec = data.get("recovery") or {}
        out["recovery"] = rec if isinstance(rec, dict) else {}
        for k in ("feeder_port", "probe_port", "clash_port"):
            try:
                v = int(data.get(k) or out[k])
            except (TypeError, ValueError):
                raise WarpError("INTERNAL", f"warp.json {k} 损坏，拒绝继续")
            if not 1 <= v <= 65535:
                raise WarpError("INTERNAL", f"warp.json {k} 不合法: {v}")
            out[k] = v
        peb = data.get("ports_env_base") or {}
        if isinstance(peb, dict):
            out["ports_env_base"] = {k: int(v) for k, v in peb.items()
                                     if k in ("feeder_port", "probe_port",
                                              "clash_port")
                                     and str(v).isdigit()}
    if env is not None:
        if env.e.get("HY2_WARP_FEEDER_KERNEL"):
            out["feeder_kernel"] = normalize_feeder_kernel(
                env.e["HY2_WARP_FEEDER_KERNEL"])
        for k, var in (("feeder_port", "HY2_WARP_FEEDER_PORT"),
                       ("probe_port", "HY2_WARP_PROBE_PORT"),
                       ("clash_port", "HY2_WARP_CLASH_PORT")):
            if env.e.get(var):
                try:
                    ev = int(env.e[var])
                except ValueError:
                    raise WarpError("INVALID_ARGUMENT",
                                    f"{var} 不合法: {env.e[var]!r}", EXIT_USAGE)
                # 顺延结果优先: env 仍是当初顺延的基准值时, 不覆盖已落盘顺延口;
                # env 改成新值才重新生效并清基准。
                if out.get("ports_env_base", {}).get(k) == ev \
                        and out[k] != ev:
                    pass
                else:
                    out[k] = ev
                    out.setdefault("ports_env_base", {}).pop(k, None)
    return out


def load_state(env):
    p = env.state_path
    if not p.exists():
        return normalize_state(None, env)
    try:
        return normalize_state(json.loads(p.read_text(encoding="utf-8")), env)
    except WarpError:
        raise
    except (OSError, json.JSONDecodeError) as ex:
        raise WarpError("INTERNAL", f"warp.json 损坏，拒绝继续: {p}: {ex}")


def _write_0600(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def save_state(env, data):
    data = normalize_state(data, env)
    _write_0600(env.state_path,
                json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    return data


def effective_auto_install(env, data):
    if env.e.get("HY2_WARP_AUTO_INSTALL", "1") == "0":
        return False
    return bool(data.get("auto_install", True))


def is_active(data):
    return bool(data["marked_nodes"] or data["domains"]
                or data["landing_nodes"])


# ------------------------------------------------------------------ warp-core 调用
def warp_binary(env):
    v = (env.e.get("HY2_WARP_CORE_BIN") or "").strip()
    if v:
        p = Path(v)
        return str(p) if p.is_file() and os.access(p, os.X_OK) else None
    cand = env.warp_home / "bin" / "warp-core"
    if cand.is_file() and os.access(cand, os.X_OK):
        return str(cand)
    return shutil.which("warp-core")


def _run(env, cmd, timeout=60, extra_env=None):
    e = dict(os.environ)
    e.update({k: v for k, v in env.e.items() if isinstance(v, str)})
    e["WARP_CORE_HOME"] = str(env.warp_home)
    if extra_env:
        e.update(extra_env)
    return subprocess.run([str(c) for c in cmd], capture_output=True, stdin=subprocess.DEVNULL,
                          text=True, timeout=timeout, env=e)


def detect(env):
    binary = warp_binary(env)
    info = {"installed": False, "binary": binary, "version": None,
            "registered": False, "home": str(env.warp_home)}
    if not binary:
        return info
    try:
        r = _run(env, [binary, "capabilities", "--json"], 30)
        doc = json.loads(r.stdout)
        if r.returncode == 0 and doc.get("ok"):
            info["installed"] = True
            info["version"] = doc.get("version") or (
                doc.get("data") or {}).get("version")
    except Exception:
        return info
    if info["installed"]:
        try:
            r = _run(env, [binary, "status", "--json"], 30)
            doc = json.loads(r.stdout)
            info["registered"] = bool(
                (doc.get("data") or {}).get("registered"))
        except Exception:
            info["registered"] = False
    return info


def _warp_json(env, args, timeout=60):
    binary = warp_binary(env)
    if not binary:
        raise WarpError(
            "WARP_NOT_INSTALLED",
            "warp-core 未安装：WARP 标记/域名不可用（建节点不受影响，走原出口）。"
            f"手动一键安装: curl -fsSL {INSTALL_URL} | bash 后重试，"
            "或开启自动安装（hy2-cli warp auto-install on）", EXIT_MISSING)
    try:
        r = _run(env, [binary, *args, "--json"], timeout)
    except (OSError, subprocess.SubprocessError) as ex:
        raise WarpError("INTERNAL", f"warp-core 调用失败: {ex}")
    try:
        doc = json.loads(r.stdout)
    except (json.JSONDecodeError, TypeError):
        doc = None
    if r.returncode != 0 or not isinstance(doc, dict) or not doc.get("ok"):
        msg = (doc or {}).get("message") or (r.stderr or r.stdout).strip()
        raise WarpError("INTERNAL",
                        f"warp-core {' '.join(args)} 失败: {str(msg)[:300]}")
    return doc.get("data") or {}


def ensure(env, data=None):
    data = load_state(env) if data is None else data
    info = detect(env)
    installed_now = registered_now = False
    if not info["installed"]:
        if not effective_auto_install(env, data):
            raise WarpError(
                "WARP_NOT_INSTALLED",
                "warp-core 未安装，且自动安装已关闭"
                "（HY2_WARP_AUTO_INSTALL=0 或 auto-install off）；"
                "WARP 标记/域名不可用，建节点不受影响走原出口。手动安装: "
                f"curl -fsSL {INSTALL_URL} | bash", EXIT_MISSING)
        env.warp_home.mkdir(parents=True, exist_ok=True)
        local = (env.e.get("HY2_WARP_INSTALLER") or "").strip()
        if local:
            if not Path(local).is_file():
                raise WarpError("INTERNAL", f"本地 warp-core 安装器不存在: {local}")
            cmd = ["bash", local]
        else:
            url = env.e.get("HY2_WARP_INSTALL_URL") or INSTALL_URL
            cmd = ["bash", "-c", 'set -o pipefail; curl -fsSL "$1" | bash',
                   "bash", url]
        try:
            r = _run(env, cmd, 300)
        except (OSError, subprocess.SubprocessError) as ex:
            raise WarpError("INTERNAL", f"warp-core 自动安装失败: {ex}")
        if r.returncode != 0:
            raise WarpError("INTERNAL", "warp-core 自动安装失败: "
                            f"{(r.stderr or r.stdout).strip()[-300:]}")
        installed_now = True
        info = detect(env)
        if not info["installed"]:
            raise WarpError("INTERNAL",
                            "warp-core 自动安装后仍检测不到，未启用 WARP")
    if not info["registered"]:
        _warp_json(env, ["register"], 180)
        registered_now = True
        info = detect(env)
        if not info["registered"]:
            raise WarpError("INTERNAL", "warp-core 注册后仍未注册，未启用 WARP")
    return {**info, "installed_now": installed_now,
            "registered_now": registered_now,
            "auto_install": effective_auto_install(env, data)}


def _provider(env, kind, **kw):
    """warp-core gen 片段（provider 抽象供单测注入假片段）。"""
    if kind == "sb_outbound":
        return _warp_json(env, ["gen", "outbound", "--kernel", "sing-box",
                                "--tag", "warp", "--ip-preference", "ipv4"])
    if kind == "sb_dns":
        return _warp_json(env, ["gen", "dns", "--kernel", "sing-box",
                                "--inbound-tag", "warp-feeder",
                                "--tag", "warp", "--ip-preference", "ipv4"])
    if kind == "sb_route":
        return _warp_json(env, ["gen", "route", "--kernel", "sing-box",
                                "--inbound-tag", "warp-feeder",
                                "--egress", "warp",
                                "--fail-mode", kw["fail_mode"],
                                "--ip-preference", "ipv4", "--tag", "warp",
                                "--no-landing-failover"])
    if kind == "xray_outbound":
        return _warp_json(env, ["gen", "outbound", "--kernel", "xray",
                                "--tag", "warp", "--ip-preference", "ipv4"])
    if kind == "hy2_outbound":
        return _warp_json(env, ["gen", "outbound", "--kernel", "hy2",
                                "--tag", FEEDER_TAG,
                                "--socks-port", str(kw["feeder_port"]),
                                "--ip-preference", "ipv4"])
    if kind == "hy2_route":
        args = ["gen", "route", "--kernel", "hy2",
                "--inbound-tag", kw.get("node", "warp"),
                "--egress", kw["egress"], "--fail-mode", kw["fail_mode"],
                "--ip-preference", "ipv4", "--tag", FEEDER_TAG,
                "--landing-tag", LANDING_TAG, "--no-landing-failover"]
        if kw.get("landing_first"):
            args.append("--landing-first")
        if kw.get("domains"):
            args += ["--domains", ",".join(kw["domains"])]
        return _warp_json(env, args)
    raise WarpError("INTERNAL", f"未知 fragment kind: {kind}")


def _fragment(data):
    if isinstance(data, dict) and "fragment" in data:
        return data["fragment"], data.get("notes") or [], data.get("requires") or []
    return data, [], []


# ------------------------------------------------------------------ 节点 yaml 拥有段
def _section_bounds(lines, key):
    """顶层 key: 段的 (start, end) 行号；无此段 None。"""
    start = None
    for i, ln in enumerate(lines):
        if start is None:
            if re.match(rf"^{re.escape(key)}:[ \t]*(#.*)?$", ln.rstrip("\n")):
                start = i
        elif re.match(r"^[A-Za-z0-9_][^ \t]*:", ln) and not ln.startswith((" ", "\t")):
            return start, i
    return (start, len(lines)) if start is not None else None


def acl_mode(text):
    """none|inline|rules|file|rulesFile|mixed"""
    lines = text.splitlines(keepends=True)
    sec = _section_bounds(lines, "acl")
    if sec is None:
        return "none"
    keys = []
    for ln in lines[sec[0] + 1:sec[1]]:
        m = re.match(r"^[ \t]+(inline|rules|file|rulesFile):", ln)
        if m and m.group(1) not in keys:
            keys.append(m.group(1))
    if len(keys) > 1:
        return "mixed"
    return keys[0] if keys else "none"


def _strip_marker_blocks(lines):
    out, skipping = [], False
    for ln in lines:
        if OWNED_BEGIN in ln or OWNED_BEGIN_LEGACY in ln:
            skipping = True
            continue
        if OWNED_END in ln:
            skipping = False
            continue
        if not skipping:
            out.append(ln)
    return out


def _strip_reserved_outbounds(lines):
    sec = _section_bounds(lines, "outbounds")
    if sec is None:
        return lines
    body = lines[sec[0] + 1:sec[1]]
    kept, i = [], 0
    while i < len(body):
        m = re.match(r"^[ \t]*-[ \t]+name:[ \t]*[\"']?([\w]+)[\"']?[ \t]*$",
                     body[i].rstrip("\n"))
        if m and m.group(1) in (FEEDER_TAG, LANDING_TAG, DIRECT_V4_TAG):
            i += 1
            while i < len(body) and not re.match(r"^[ \t]*-[ \t]+", body[i]) \
                    and (body[i].startswith((" ", "\t")) or not body[i].strip()):
                i += 1
            continue
        kept.append(body[i])
        i += 1
    return lines[:sec[0] + 1] + kept + lines[sec[1]:]


def _drop_empty_section(lines, key, subkeys):
    sec = _section_bounds(lines, key)
    if sec is None:
        return lines
    leftover = [ln.strip() for ln in lines[sec[0] + 1:sec[1]] if ln.strip()]
    if all(any(re.fullmatch(rf"{sk}:[ \t]*(#.*)?", s) for sk in subkeys)
           for s in leftover):
        return lines[:sec[0]] + lines[sec[1]:]
    return lines


def strip_owned(text):
    """移除本接入层拥有段（标记块 + 保留名出站），恢复原 acl/outbounds。"""
    lines = text.splitlines(keepends=True)
    lines = _strip_marker_blocks(lines)
    lines = _strip_reserved_outbounds(lines)
    lines = _drop_empty_section(lines, "acl", ("inline", "rules"))
    lines = _drop_empty_section(lines, "outbounds", ())
    out = "".join(lines)
    # 追加拥有段时垫的空行在摘除后会残留尾部空行；收敛到单换行，
    # cleanup 后与启用前逐字节一致（先内核后 WARP 不重建的判据）
    return out.rstrip("\n") + "\n" if out.strip() else out


def owned_rules_for(node, data):
    """该节点拥有 acl 规则（顺序：落地 > 域名 > 标记）。

    IPv6 字面目标护栏不在 acl：HY2 acl CIDR 规则会对域名解析后匹配
    （reject(::/0) 误杀有 AAAA 的域名、reject(ip:::/0) 直接 invalid CIDR），
    改由 feeder sing-box route ip_version=6 reject 兜底，标记/域名流量
    必经 feeder，字面 v6 进 feeder 即拒，不暴露服务器 IPv6。
    """
    rules = []
    landing = data["landing_nodes"].get(node)
    marked = node in data["marked_nodes"]
    if landing:
        rules.append(f"{LANDING_TAG}(all)")
    rules += [f"{FEEDER_TAG}(suffix:{d})" for d in data["domains"]]
    if marked and not landing:
        rules.append(f"{FEEDER_TAG}(all)")
    return rules


def _yaml_scalar(v):
    return json.dumps(str(v), ensure_ascii=False)


def owned_outbounds_for(node, data, has_original_outbounds, has_original_acl):
    """拥有出站条目文本行。feeder/landing 追加在原出站之后（不抢默认首项）。"""
    entries = []
    landing = data["landing_nodes"].get(node)
    # 域名规则引用 feeder 出站（即使被落地 all 遮蔽也必须存在，否则 acl 悬空）
    need_feeder = bool(data["domains"]) or (
        node in data["marked_nodes"] and not landing)
    if landing:
        e = [f"  - name: {LANDING_TAG}", "    type: socks5", "    socks5:",
             f"      addr: {_yaml_scalar(landing['addr'])}"]
        if landing.get("username"):
            e.append(f"      username: {_yaml_scalar(landing['username'])}")
        if landing.get("password"):
            e.append(f"      password: {_yaml_scalar(landing['password'])}")
        entries.append(e)
    if need_feeder:
        entries.append([f"  - name: {FEEDER_TAG}", "    type: socks5",
                        "    socks5:",
                        f"      addr: 127.0.0.1:{data['feeder_port']}"])
    return entries


def apply_to_node_text(text, node, data):
    """把拥有段合并进节点 yaml 文本；返回新文本。原非 warp 段原样保留。"""
    mode = acl_mode(text)
    if mode in ("file", "rulesFile", "mixed"):
        raise WarpError(
            "CONFLICT",
            f"节点 {node} 用 acl.{mode} 引外部规则/混用，WARP 接入拒绝改写"
            "（先把 acl 迁成 inline/rules 再启用）", EXIT_CONFLICT)
    stripped = strip_owned(text)
    rules = owned_rules_for(node, data)
    lines0 = stripped.splitlines(keepends=True)
    has_ob = _section_bounds(lines0, "outbounds") is not None
    has_acl = _section_bounds(lines0, "acl") is not None
    entries = owned_outbounds_for(node, data, has_ob, has_acl)
    if rules and not entries and not has_ob:
        entries = []
    # 未标记直连 IPv4 护栏：WARP 启用时 plain 节点（无原 acl/outbounds）
    # 未命中域名规则的流量走 mode:4 direct 出站，只出 IPv4、不暴露服务器
    # IPv6；双栈域名解析 A 记录正常走，不误杀。有用户自定义 acl/outbounds
    # 时不覆盖其路由（护栏不生效，需用户自配）。
    if is_active(data) and not has_ob and not has_acl \
            and node not in data["marked_nodes"] \
            and node not in data["landing_nodes"]:
        rules = rules + [f"{DIRECT_V4_TAG}(all)"]
        entries = entries + [[f"  - name: {DIRECT_V4_TAG}",
                               "    type: direct",
                               "    direct:",
                               "      mode: 4"]]
    if not rules and not entries:
        return stripped
    lines = list(lines0)
    # ---- outbounds：追加到段尾（原首项仍是默认出站）----
    if entries:
        block = [f"  # {OWNED_BEGIN}\n"]
        for e in entries:
            block += [ln + "\n" for ln in e]
        block.append(f"  # {OWNED_END}\n")
        sec = _section_bounds(lines, "outbounds")
        if sec is None:
            if lines and not lines[-1].endswith("\n"):
                lines[-1] += "\n"
            lines += ["\noutbounds:\n"] + block
        else:
            pos = sec[1]
            while pos > sec[0] + 1 and not lines[pos - 1].strip():
                pos -= 1
            lines[pos:pos] = block
    # ---- acl：拥有规则前置，原规则保留其后 ----
    if rules:
        sec = _section_bounds(lines, "acl")
        if sec is None:
            if lines and not lines[-1].endswith("\n"):
                lines[-1] += "\n"
            block = ["\nacl:\n", "  inline:\n", f"    # {OWNED_BEGIN}\n"]
            block += [f"    - {r}\n" for r in rules]
            block.append(f"    # {OWNED_END}\n")
            lines += block
        elif mode == "rules":
            ridx = next(i for i in range(sec[0], sec[1])
                        if re.match(r"^[ \t]+rules:", lines[i]))
            block = [f"    # {OWNED_BEGIN}\n", "    - legacy: |\n"]
            block += [f"        {r}\n" for r in rules]
            block.append(f"    # {OWNED_END}\n")
            lines[ridx + 1:ridx + 1] = block
        else:  # inline / acl 段无子键
            iidx = next((i for i in range(sec[0], sec[1])
                         if re.match(r"^[ \t]+inline:", lines[i])), None)
            block = [f"    # {OWNED_BEGIN}\n"]
            block += [f"    - {r}\n" for r in rules]
            block.append(f"    # {OWNED_END}\n")
            if iidx is None:
                lines[sec[0] + 1:sec[0] + 1] = ["  inline:\n"] + block
            else:
                lines[iidx + 1:iidx + 1] = block
    out = "".join(lines)
    return out if out.endswith("\n") else out + "\n"


def has_owned(text):
    return OWNED_BEGIN in text or OWNED_BEGIN_LEGACY in text or re.search(
        rf"-[ \t]+name:[ \t]*[\"']?({FEEDER_TAG}|{LANDING_TAG}|{DIRECT_V4_TAG})[\"']?[ \t]*$",
        text, re.M) is not None


# ------------------------------------------------------------------ feeder 配置
def build_feeder_config(data, provider):
    """sing-box feeder：socks inbound(保留域名) + probe + endpoint warp +
    selector[warp,warp-direct-v4](fail-open) + Clash API + DNS ipv4_only。"""
    fail_mode = "open" if data["fail_open"] else "closed"
    target = "warp-fallback" if data["fail_open"] else "warp"
    notes, requires = [], []
    ob_frag, n, r = _fragment(provider("sb_outbound"))
    notes += n; requires += r
    route_frag, n, r = _fragment(provider("sb_route", fail_mode=fail_mode))
    notes += n; requires += r
    dns_frag, n, r = _fragment(provider("sb_dns"))
    notes += n; requires += r
    # hy2 片段校验契约（acl 形态以 warp-core gen route --kernel hy2 为准）
    rep = (data["marked_nodes"] or list(data["landing_nodes"])
           or ["warp-domain"])[0]
    egress = ("landing" if rep in data["landing_nodes"]
              and rep not in data["marked_nodes"]
              else "warp" if rep in data["marked_nodes"] else "direct")
    hy2_frag, n, r = _fragment(provider(
        "hy2_route", node=rep, egress=egress, fail_mode=fail_mode,
        landing_first=rep in data["landing_nodes"],
        domains=data["domains"]))
    notes += n; requires += r
    acl_lines = ((hy2_frag.get("acl") or {}).get("inline") or [])
    if data["domains"] and not any("(suffix:" in x for x in acl_lines):
        raise WarpError("INTERNAL", "warp-core hy2 route 片段缺域名 suffix 规则")
    hy2_ob, n, r = _fragment(provider("hy2_outbound",
                                      feeder_port=data["feeder_port"]))
    notes += n; requires += r
    ob_names = [o.get("name") for o in hy2_ob.get("outbounds") or []]
    if FEEDER_TAG not in ob_names:
        raise WarpError("INTERNAL", "warp-core hy2 outbound 片段异常")

    outbounds = []
    if data["fail_open"]:
        for ob in route_frag.get("outbounds") or []:
            ob = json.loads(json.dumps(ob))
            # fail-open 回直连不得暴露服务器 IPv6: warp-core 片段的直连
            # 出站可能没带 domain_resolver, 强制 IPv4-only 解析 (FED-001/8)
            if ob.get("tag") == "warp-direct-v4" or ob.get("type") == "direct":
                ob["domain_resolver"] = {"server": "local",
                                         "strategy": "ipv4_only"}
                # fail-open 直连强制 IPv4 靠 domain_resolver ipv4_only +
                # 全局 ip_version=6 reject (RN 实测成立); sing-box 1.14
                # direct 出站无 network_strategy 字段, 写了 check 失败
                # feeder 起不来 (2.3.17 P0)。摘片段可能带的 v6 绑定。
                ob.pop("network_strategy", None)
                ob.pop("inet6_bind_address", None)
            outbounds.append(ob)
        if not any(o.get("tag") == "warp-fallback" for o in outbounds):
            raise WarpError("INTERNAL",
                            "warp-core sing-box route 片段缺 warp-fallback selector")
    else:
        outbounds.append({"type": "direct", "tag": "warp-direct-v4",
                          "domain_resolver": {"server": "local",
                                              "strategy": "ipv4_only"}})
    dns_servers = []
    for s in (dns_frag.get("dns") or {}).get("servers") or []:
        s = json.loads(json.dumps(s))
        if s.get("tag") == "warp-dns":
            s["detour"] = target
        dns_servers.append(s)
    if not any(s.get("tag") == "local" for s in dns_servers):
        dns_servers.append({"type": "local", "tag": "local"})
    cfg = {
        "log": {"level": "warn"},
        "dns": {"servers": dns_servers,
                "rules": [{"domain": ["engage.cloudflareclient.com"],
                           "server": "local"}],
                "strategy": "ipv4_only", "final": "warp-dns"},
        "inbounds": [
            {"type": "socks", "tag": "warp-feeder", "listen": "127.0.0.1",
             "listen_port": data["feeder_port"]},
            {"type": "mixed", "tag": "warp-probe", "listen": "127.0.0.1",
             "listen_port": data["probe_port"]},
        ],
        "endpoints": ob_frag.get("endpoints") or [],
        "outbounds": outbounds,
        "route": {
            "rules": [
                {"action": "sniff"},
                # 全局拒 IPv6 目标 (不只 feeder/probe 入站): 内部 DNS detour/
                # fail-open 直连等非入站流量同样不得以服务器 IPv6 出去
                {"ip_version": 6, "action": "reject"},
                {"inbound": ["warp-probe"], "outbound": "warp"},
                {"inbound": ["warp-feeder"], "outbound": target},
            ],
            "final": target,
            "default_domain_resolver": {"server": "local",
                                        "strategy": "ipv4_only"},
        },
        "experimental": {"clash_api": {
            "external_controller": f"127.0.0.1:{data['clash_port']}",
            "secret": data.get("clash_secret") or ""}},
    }
    if not cfg["endpoints"]:
        raise WarpError("INTERNAL", "warp-core sing-box outbound 片段缺 endpoint")
    report = {"target": target, "fail_mode": fail_mode,
              "notes": list(dict.fromkeys(notes)),
              "requires": list(dict.fromkeys(requires))}
    return cfg, report


def singbox_candidates(env):
    """feeder sing-box 候选路径（按序）: catmi 布局各内核目录 > 常见安装位。
    含 sing-box-client 二进制名与 core/sing-box 子目录形态 (柒柒 CC 实测布局)。
    HY2_ROOT 伪根下只看伪根内, 不泄漏宿主 /root/catmi (隔离测试不碰现网)。"""
    def expand(base):
        out = [base / "sing-box" / "sing-box",
               base / "sing-box-client" / "sing-box",
               base / "sing-box" / "core" / "sing-box",
               base / "sing-box-client" / "core" / "sing-box",
               base / "core" / "sing-box",
               base / "sing-box-client",
               base / "sing-box"]
        try:
            out += sorted(base.glob("*/sing-box"))
            out += sorted(base.glob("*/sing-box-client"))
            out += sorted(base.glob("*/core/sing-box"))
            out += sorted(base.glob("*/sing-box-client/sing-box"))
            out += sorted(base.glob("*/sing-box-client/core/sing-box"))
        except OSError:
            pass
        return out
    cands = expand(env.install.parent)
    if env.root:
        cands += expand(Path(env.root) / "root/catmi")
    else:
        cands += expand(Path("/root/catmi"))
        cands += [Path("/usr/local/bin/sing-box"),
                  Path("/usr/local/bin/sing-box-client"),
                  Path("/usr/bin/sing-box"), Path("/usr/bin/sing-box-client"),
                  Path("/opt/sing-box/sing-box"),
                  Path("/opt/sing-box/core/sing-box"),
                  Path("/opt/catmi/sing-box/sing-box"),
                  Path("/opt/catmi/core/sing-box"),
                  Path.home() / ".local/bin/sing-box",
                  Path.home() / ".local/bin/sing-box-client"]
    seen, out = set(), []
    for c in cands:
        if str(c) not in seen:
            seen.add(str(c)); out.append(c)
    return out

def singbox_binary(env):
    """feeder sing-box 探测: 显式 env > PATH > catmi 统一布局 > 常见路径。
    catmi 布局服务端 /root/catmi/sing-box/sing-box 不在 PATH, 必须默认探测;
    找不到返回 None, 调用方明确报错不假成功。"""
    v = (env.e.get("HY2_WARP_SINGBOX_BIN") or "").strip()
    if v:
        return v if Path(v).is_file() and os.access(v, os.X_OK) else None
    found = shutil.which("sing-box") or shutil.which("sing-box-client")
    if found:
        return found
    for cand in singbox_candidates(env):
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


def _validate_hy2_fragments(data, provider, fail_mode):
    notes, requires = [], []
    rep = (data["marked_nodes"] or list(data["landing_nodes"])
           or ["warp-domain"])[0]
    egress = ("landing" if rep in data["landing_nodes"]
              and rep not in data["marked_nodes"]
              else "warp" if rep in data["marked_nodes"] else "direct")
    hy2_frag, n, r = _fragment(provider(
        "hy2_route", node=rep, egress=egress, fail_mode=fail_mode,
        landing_first=rep in data["landing_nodes"],
        domains=data["domains"]))
    notes += n; requires += r
    acl_lines = ((hy2_frag.get("acl") or {}).get("inline") or [])
    if data["domains"] and not any("(suffix:" in x for x in acl_lines):
        raise WarpError("INTERNAL", "warp-core hy2 route 片段缺域名 suffix 规则")
    hy2_ob, n, r = _fragment(provider("hy2_outbound",
                                      feeder_port=data["feeder_port"]))
    notes += n; requires += r
    if FEEDER_TAG not in [o.get("name") for o in hy2_ob.get("outbounds") or []]:
        raise WarpError("INTERNAL", "warp-core hy2 outbound 片段异常")
    return notes, requires


def build_feeder_config_xray(data, provider):
    """Xray feeder: socks(UDP,保域名)+probe -> WG warp / freedom direct。
    无 Clash selector: feeder_mode_outbound 持久化, 切换重写路由+重启。"""
    fail_mode = "open" if data["fail_open"] else "closed"
    mode_out = data.get("feeder_mode_outbound") or "warp"
    target = mode_out if data["fail_open"] else "warp"
    ob_frag, notes, requires = _fragment(provider("xray_outbound"))
    if not isinstance(ob_frag, dict) or ob_frag.get("protocol") != "wireguard":
        raise WarpError("INTERNAL", "warp-core xray outbound 片段缺 wireguard")
    warp_ob = json.loads(json.dumps(ob_frag)); warp_ob["tag"] = "warp"
    # IPv4-only 护栏 (与 sing-box 侧 ip_version=6 reject 对齐): 目标域名
    # 本地强制只解析 IPv4, 纯 AAAA 域名直接失败不回退 AsIs 泄漏 v6。
    # 官方口径: Use* 解析不到目标族会回退 AsIs (Go 拨号优先 v6),
    # 只有 Force* 才硬失败。RN 真 xray 26.12.22 实测 UseIPv4 泄漏、
    # ForceIPv4 堵住 (api6 失败/IPv4 正常)。
    warp_ob["targetStrategy"] = "ForceIPv4"
    n, r = _validate_hy2_fragments(data, provider, fail_mode)
    notes += n; requires += r
    cfg = {
        "log": {"loglevel": "warning"},
        "dns": {"servers": [{"address": "localhost",
                              "queryStrategy": "UseIPv4"}],
                "queryStrategy": "UseIPv4"},
        "inbounds": [
            {"tag": "warp-feeder", "listen": "127.0.0.1",
             "port": data["feeder_port"], "protocol": "socks",
             "settings": {"auth": "noauth", "udp": True},
             "sniffing": {"enabled": True,
                          "destOverride": ["http", "tls"],
                          "routeOnly": True}},
            {"tag": "warp-probe", "listen": "127.0.0.1",
             "port": data["probe_port"], "protocol": "socks",
             "settings": {"auth": "noauth", "udp": True},
             "sniffing": {"enabled": True,
                          "destOverride": ["http", "tls"],
                          "routeOnly": True}},
        ],
        "outbounds": [warp_ob,
                      # direct 必须 ForceIPv4 不能 UseIPv4: Use* 在域名
                      # 无 A 记录 (如 api6 纯 AAAA) 时回退 AsIs, Go 拨号
                      # 优先 IPv6 直接泄漏 (2.4.2 RN 实测复现)。settings
                      # 兼容旧版 freedom, sockopt 为新版 Direct 官方口径,
                      # 双写保两代 xray 都生效。
                      {"tag": "direct", "protocol": "freedom",
                       "settings": {"domainStrategy": "ForceIPv4"},
                       "streamSettings": {"sockopt": {
                           "domainStrategy": "ForceIPv4"}}},
                      {"tag": "block", "protocol": "blackhole"}],
        "routing": {"domainStrategy": "IPOnDemand", "rules": [
            {"type": "field", "ip": ["::/0"], "outboundTag": "block"},
            {"type": "field", "inboundTag": ["warp-probe"],
             "outboundTag": "warp"},
            {"type": "field", "inboundTag": ["warp-feeder"],
             "outboundTag": target},
        ]},
    }
    return cfg, {"target": target, "fail_mode": fail_mode,
                 "feeder_kernel": "xray",
                 "notes": list(dict.fromkeys(notes)),
                 "requires": list(dict.fromkeys(requires))}


def build_feeder_config_for(data, provider):
    if data.get("feeder_kernel") == "xray":
        return build_feeder_config_xray(data, provider)
    cfg, report = build_feeder_config(data, provider)
    report["feeder_kernel"] = "sing-box"
    return cfg, report


def xray_candidates(env):
    """多内核同机复用已有 Xray: catmi 各内核目录/core 子目录/常见位。
    伪根只看伪根内, 不泄漏宿主路径。"""
    def expand(base):
        out = [base / "xray" / "xray", base / "xray" / "core" / "xray",
               base / "xray" / "kernel" / "xray",
               base / "core" / "xray", base / "kernel" / "xray",
               base / "xray"]
        try:
            out += sorted(base.glob("*/xray"))
            out += sorted(base.glob("*/core/xray"))
            out += sorted(base.glob("*/kernel/xray"))
        except OSError:
            pass
        return out
    cands = []
    cands += expand(env.install.parent)
    if env.root:
        cands += expand(Path(env.root) / "root/catmi")
    else:
        cands += expand(Path("/root/catmi"))
        cands += [Path("/usr/local/bin/xray"), Path("/usr/bin/xray"),
                  Path("/opt/xray/xray"), Path("/opt/catmi/xray/xray"),
                  Path.home() / ".local/bin/xray"]
    seen, out = set(), []
    for c in cands:
        if str(c) not in seen:
            seen.add(str(c)); out.append(c)
    return out


def xray_binary(env):
    v = (env.e.get("HY2_WARP_XRAY_BIN") or "").strip()
    if v:
        return v if Path(v).is_file() and os.access(v, os.X_OK) else None
    found = shutil.which("xray")
    if found and not env.root:
        return found
    for cand in xray_candidates(env):
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


def feeder_binary(env, kernel):
    return xray_binary(env) if kernel == "xray" else singbox_binary(env)


def sbcli_binary(env):
    """sbcli 可发现入口: 可执行 wrapper 或 sb-panel 的 conf/sbcli.py。

    拉取安装不生成二进制旁的 sbcli wrapper (RN 2.4.3 实测), 只认
    wrapper 会找不到; conf/sbcli.py 用当前 python 解释器调用。"""
    v = (env.e.get("HY2_SBCLI_BIN") or "").strip()
    if v:
        p = Path(v)
        if p.is_file() and (os.access(v, os.X_OK) or v.endswith(".py")):
            return v
        return None
    if not env.root:
        found = shutil.which("sbcli")
        if found:
            return found
    for cand in singbox_candidates(env):
        for base in (cand.parent, cand.parent.parent):
            cli = base / "sbcli"
            if cli.is_file() and os.access(cli, os.X_OK):
                return str(cli)
            for py in (base / "conf" / "sbcli.py", base / "sbcli.py"):
                if py.is_file():
                    return str(py)
    return None


def _sbcli_cmd(cli):
    return [sys.executable, cli] if str(cli).endswith(".py") else [cli]


_SBCLI_FEEDER_CACHE = {}


def sbcli_supports_feeder(cli):
    """旧版 sbcli 没有 feeder 子命令 (陈平 RN 实测 invalid choice: 'feeder')。
    先探能力, 不支持就当 sbcli 不存在, 走 sing-box 二进制直启/自动拉取新版,
    不许拿旧 sbcli 硬调 feeder 然后整单失败。"""
    if cli in _SBCLI_FEEDER_CACHE:
        return _SBCLI_FEEDER_CACHE[cli]
    ok = False
    try:
        r = subprocess.run([*_sbcli_cmd(cli), "feeder", "--help"],
                           capture_output=True, stdin=subprocess.DEVNULL,
                           text=True, timeout=15)
        ok = r.returncode == 0
    except Exception:
        ok = False
    _SBCLI_FEEDER_CACHE[cli] = ok
    return ok


def usable_sbcli(env):
    cli = sbcli_binary(env)
    return cli if cli and sbcli_supports_feeder(cli) else None


def ensure_feeder_binary(env, kernel, data):
    """探测已有 -> 缺失从对应内核项目 GitHub 一键非交互安装 -> 再探测。
    HY2 不 vendoring/不打包转化器二进制。隔离/非生产不自动拉取。"""
    binary = feeder_binary(env, kernel)
    if binary:
        return binary, "reuse"
    if kernel == "sing-box" and usable_sbcli(env):
        return usable_sbcli(env), "sbcli"
    auto = env.e.get("HY2_FEEDER_AUTO_FETCH")
    if auto == "0" or not effective_auto_install(env, data):
        return None, None
    if not env.production and auto != "1":
        return None, None
    var = ("HY2_FEEDER_XRAY_INSTALL_URL" if kernel == "xray"
           else "HY2_FEEDER_SINGBOX_INSTALL_URL")
    url = env.e.get(var) or FEEDER_INSTALL_URLS[kernel]
    local = (env.e.get("HY2_FEEDER_INSTALLER") or "").strip()
    # 各内核项目 install.sh 参数不同: xray-panel 只认 --role, sb-panel 认位置参数
    args = (["--role", "server", "--non-interactive"] if kernel == "xray"
            else ["server", "--noninteractive"])
    cmd = (["bash", local, *args] if local else
           ["bash", "-c",
            'set -o pipefail; url="$1"; shift; curl -fsSL "$url" | bash -s -- "$@"',
            "bash", url, *args])
    r = _run(env, cmd, 300)
    if r.returncode != 0:
        raise WarpError("MISSING_DEPENDENCY",
                        f"{kernel} feeder 自动拉取安装失败（{url}）: "
                        f"{(r.stderr or r.stdout).strip()[-300:]}",
                        EXIT_MISSING)
    binary = feeder_binary(env, kernel)
    if not binary and kernel == "sing-box":
        binary = usable_sbcli(env)
    return binary, "github-fetch" if binary else None


def _pid_running(pid_file, needle):
    try:
        pid = int(pid_file.read_text().strip())
        cmdline = Path(f"/proc/{pid}/cmdline").read_bytes() \
            .replace(b"\0", b" ").decode(errors="replace")
        return pid if needle in cmdline else None
    except Exception:
        return None


def _kill_pid(pid_file, needle):
    pid = _pid_running(pid_file, needle)
    if pid:
        try:
            os.kill(pid, 15)
        except OSError:
            pass
    pid_file.unlink(missing_ok=True)
    return pid


def _systemctl(env, *args, timeout=30):
    return subprocess.run(["systemctl", *args], capture_output=True,
                          stdin=subprocess.DEVNULL, text=True, timeout=timeout)


def feeder_mode(env):
    mode = (env.e.get("HY2_WARP_FEEDER_MODE") or "auto").strip()
    if mode != "auto":
        return mode
    return "systemd" if env.production else "process"


def _kernel_from_text(text):
    """从进程 cmdline / unit ExecStart 判真实运行内核, 判不出回 None。"""
    if "warp-feeder-xray.json" in text:
        return "xray"
    if "warp-feeder.json" in text:
        return "sing-box"
    for tok in text.replace("=", " ").split():
        base = Path(tok.strip("\"'")).name
        if base == "xray":
            return "xray"
        if base in ("sing-box", "sing-box-client"):
            return "sing-box"
    return None


def _running_feeder(env):
    """真实运行态 (running, pid, actual_kernel): 看进程/unit 本身,
    不看配置里写的 feeder_kernel (切内核失败时两者会不一致)。"""
    def from_pid():
        pid = _pid_running(env.feeder_pid, "warp-feeder")
        if not pid:
            return None
        try:
            cmdline = Path(f"/proc/{pid}/cmdline").read_bytes() \
                .replace(b"\0", b" ").decode(errors="replace")
        except Exception:
            cmdline = ""
        return True, pid, _kernel_from_text(cmdline)

    def from_units():
        if not shutil.which("systemctl"):
            return None
        # hy2-warp-feeder: HY2 直启; sb-feeder-hy2: sbcli feeder run 建的
        for unit in ("hy2-warp-feeder.service", "sb-feeder-hy2.service"):
            try:
                if _systemctl(env, "is-active", "--quiet",
                              unit).returncode != 0:
                    continue
            except Exception:
                continue
            actual = None
            for base in ("/etc/systemd/system", "/run/systemd/system"):
                try:
                    actual = _kernel_from_text(
                        (Path(base) / unit).read_text(errors="replace"))
                except OSError:
                    pass
                if actual:
                    break
            if not actual and unit.startswith("sb-feeder"):
                actual = "sing-box"
            return True, None, actual
        return None

    order = (from_units, from_pid) if feeder_mode(env) == "systemd" \
        else (from_pid, from_units)
    for probe in order:
        got = probe()
        if got:
            return got
    return False, None, None


def feeder_status(env, data):
    mode = feeder_mode(env)
    configured = data.get("feeder_kernel") or "sing-box"
    running, pid, actual = _running_feeder(env)
    # kernel 报真实运行内核; 没在跑时回配置值并以 actual_kernel=None 明示
    kernel = actual if running and actual else configured
    cfg = env.feeder_config_for(kernel)
    binary = feeder_binary(env, kernel)
    return {"config": str(cfg), "config_present": cfg.is_file(),
            "kernel": kernel, "configured_kernel": configured,
            "actual_kernel": actual if running else None,
            "kernel_mismatch": bool(running and actual
                                    and actual != configured),
            "binary": binary,
            "binary_source": "reuse" if binary else None,
            "port": data["feeder_port"], "probe_port": data["probe_port"],
            "clash_port": data["clash_port"], "mode": mode,
            "running": running, "pid": pid,
            "singbox": singbox_binary(env), "xray": xray_binary(env)}


def _feeder_stop(env):
    if shutil.which("systemctl"):
        if feeder_mode(env) == "systemd":
            _systemctl(env, "stop", "hy2-warp-feeder.service")
        # sbcli feeder run 建的 unit 只停指向本 feeder 配置的, 防误停别人
        try:
            unit_txt = Path("/etc/systemd/system/"
                            "sb-feeder-hy2.service").read_text(
                                errors="replace")
        except OSError:
            unit_txt = ""
        if str(env.feeder_config) in unit_txt:
            _systemctl(env, "stop", "sb-feeder-hy2.service")
    _kill_pid(env.feeder_pid, "warp-feeder")


def _feeder_start(env, data):
    """启动/重启 feeder；生产缺二进制明确报错不假成功。"""
    mode = feeder_mode(env)
    if mode == "off":
        return {**feeder_status(env, data), "skipped": "HY2_WARP_FEEDER_MODE=off"}
    kernel = data.get("feeder_kernel") or "sing-box"
    cfg = env.feeder_config_for(kernel)
    binary, _src = ensure_feeder_binary(env, kernel, data)
    if kernel == "sing-box" and usable_sbcli(env):
        cli = usable_sbcli(env)
        for sub, extra in (("check", ["--config", str(cfg)]),
                           ("ensure", []),
                           ("run", ["--config", str(cfg), "--name", "hy2"])):
            r = subprocess.run([*_sbcli_cmd(cli), "feeder", sub, *extra,
                                "--json"], capture_output=True,
                               stdin=subprocess.DEVNULL, text=True, timeout=60)
            if r.returncode != 0:
                raise WarpError("INTERNAL",
                                f"sbcli feeder {sub} 失败: "
                                f"{(r.stderr or r.stdout).strip()[-300:]}")
        return {**feeder_status(env, data), "running": True,
                "kernel": "sing-box", "actual_kernel": "sing-box",
                "kernel_mismatch": False, "via": "sbcli feeder"}
    if not binary:
        if env.production:
            cands = (xray_candidates(env) if kernel == "xray"
                     else singbox_candidates(env))
            searched = "、".join(str(c) for c in cands[:8])
            var = "HY2_WARP_XRAY_BIN" if kernel == "xray" else "HY2_WARP_SINGBOX_BIN"
            raise WarpError(
                "MISSING_DEPENDENCY",
                f"feeder 需要 {kernel} 二进制，未找到（已探测 PATH 与 {searched} 等）；"
                f"同机已有 {kernel} 内核会自动复用，或设 {var}=<路径> 后重试",
                EXIT_MISSING)
        return {**feeder_status(env, data),
                "skipped": f"{kernel} 未找到（非生产环境跳过启动）"}
    check_cmd = ([binary, "run", "-test", "-c", str(cfg)] if kernel == "xray"
                 else [binary, "check", "-c", str(cfg)])
    check = subprocess.run(check_cmd, capture_output=True,
                           stdin=subprocess.DEVNULL, text=True, timeout=30)
    if check.returncode != 0:
        gate = "xray run -test" if kernel == "xray" else "sing-box check"
        raise WarpError("INTERNAL", f"feeder 配置 {gate} 失败: "
                        f"{(check.stderr or check.stdout).strip()[-300:]}")
    if mode == "systemd":
        unit = Path("/etc/systemd/system/hy2-warp-feeder.service")
        unit.write_text(
            f"[Unit]\nDescription=HY2 WARP feeder ({kernel}, warp-core)\n"
            "After=network-online.target\n\n[Service]\n"
            f"ExecStart={binary} run -c {cfg}\n"
            "Restart=on-failure\nRestartSec=3\nMemoryMax=256M\n\n"
            "[Install]\nWantedBy=multi-user.target\n", encoding="utf-8")
        _systemctl(env, "daemon-reload")
        _systemctl(env, "enable", "hy2-warp-feeder.service")
        _systemctl(env, "restart", "hy2-warp-feeder.service")
        for _ in range(20):
            if _systemctl(env, "is-active", "--quiet",
                          "hy2-warp-feeder.service").returncode == 0:
                return feeder_status(env, data)
            time.sleep(0.25)
        raise WarpError("INTERNAL", "hy2-warp-feeder 启动后未 active，"
                        "查 journalctl -u hy2-warp-feeder")
    _kill_pid(env.feeder_pid, "warp-feeder")
    env.install.mkdir(parents=True, exist_ok=True)
    log_fh = open(env.feeder_log, "a", encoding="utf-8")
    proc = subprocess.Popen([binary, "run", "-c", str(cfg)],
                            stdout=log_fh, stderr=subprocess.STDOUT,
                            stdin=subprocess.DEVNULL, start_new_session=True)
    env.feeder_pid.write_text(str(proc.pid), encoding="utf-8")
    os.chmod(env.feeder_pid, 0o600)
    time.sleep(0.3)
    if proc.poll() is not None:
        raise WarpError("INTERNAL",
                        f"feeder 启动后退出 rc={proc.returncode}，见 {env.feeder_log}")
    return feeder_status(env, data)


def watchdog_status(env):
    pid = _pid_running(env.watchdog_pid, "watchdog")
    state = {}
    if env.watchdog_state.is_file():
        try:
            state = json.loads(env.watchdog_state.read_text())
        except Exception:
            state = {}
    running = pid is not None
    if not running and feeder_mode(env) == "systemd" \
            and shutil.which("systemctl"):
        try:
            running = _systemctl(env, "is-active", "--quiet",
                                 "hy2-warp-watchdog.service").returncode == 0
        except Exception:
            pass
    return {"running": running, "pid": pid,
            "current": state.get("current"), "healthy": state.get("healthy"),
            "switches": state.get("switches")}


def _watchdog_stop(env):
    if feeder_mode(env) == "systemd" and shutil.which("systemctl"):
        _systemctl(env, "stop", "hy2-warp-watchdog.service")
    _kill_pid(env.watchdog_pid, "watchdog")


def _watchdog_sync(env, data, active):
    if not (active and data["fail_open"]):
        _watchdog_stop(env)
        return watchdog_status(env)
    if watchdog_status(env)["running"]:
        # 内核切换后旧 watchdog 类型不对 (Clash vs 自带) 必须换掉
        want_self = data.get("feeder_kernel") == "xray"
        pid = _pid_running(env.watchdog_pid, "watchdog")
        is_self = bool(pid and _pid_running(env.watchdog_pid,
                                            "feeder-watchdog"))
        if pid and is_self == want_self:
            return watchdog_status(env)
        if not pid and feeder_mode(env) == "systemd":
            try:
                unit_txt = Path("/etc/systemd/system/"
                                "hy2-warp-watchdog.service").read_text()
            except OSError:
                unit_txt = ""
            if ("feeder-watchdog" in unit_txt) == want_self:
                return watchdog_status(env)
        _watchdog_stop(env)
    if feeder_mode(env) == "off":
        return {**watchdog_status(env), "skipped": "HY2_WARP_FEEDER_MODE=off"}
    if data.get("feeder_kernel") == "xray":
        # Xray 无 Clash API: HY2 自带 watchdog 探 probe trace, 重启切换
        cmd = [sys.executable, str(Path(__file__).resolve()),
               "feeder-watchdog"]
        return _watchdog_launch(env, data, cmd)
    binary = warp_binary(env)
    if not binary:
        raise WarpError("WARP_NOT_INSTALLED",
                        "fail-open watchdog 无法启动：warp-core 未安装",
                        EXIT_MISSING)
    cmd = [binary, "watchdog",
           "--api", f"http://127.0.0.1:{data['clash_port']}",
           "--selector", "warp-fallback",
           "--probe-socks", f"127.0.0.1:{data['probe_port']}",
           "--interval", "5", "--fail-threshold", "2",
           "--recover-threshold", "2",
           "--state-file", str(env.watchdog_state),
           "--log-file", str(env.watchdog_log)]
    return _watchdog_launch(env, data, cmd)


def _watchdog_launch(env, data, cmd):
    if feeder_mode(env) == "systemd":
        env_file = env.install / "warp-watchdog.env"
        _write_0600(env_file, "WARP_WATCHDOG_API_SECRET="
                    f"{data.get('clash_secret') or ''}\n")
        unit = Path("/etc/systemd/system/hy2-warp-watchdog.service")
        unit.write_text(
            "[Unit]\nDescription=HY2 WARP fail-open watchdog (warp-core)\n"
            "After=hy2-warp-feeder.service\n\n[Service]\n"
            f"EnvironmentFile={env_file}\n"
            f"Environment=WARP_CORE_HOME={env.warp_home}\n"
            f"Environment=HY2_WARP_INSTALL_ROOT={env.install}\n"
            f"Environment=HY2_ETC={env.etc}\n"
            f"ExecStart={' '.join(str(c) for c in cmd)}\n"
            "Restart=on-failure\nRestartSec=3\n\n"
            "[Install]\nWantedBy=multi-user.target\n", encoding="utf-8")
        _systemctl(env, "daemon-reload")
        _systemctl(env, "enable", "hy2-warp-watchdog.service")
        _systemctl(env, "restart", "hy2-warp-watchdog.service")
        return watchdog_status(env)
    env.install.mkdir(parents=True, exist_ok=True)
    log_fh = open(env.watchdog_log, "a", encoding="utf-8")
    proc = subprocess.Popen(
        [str(c) for c in cmd], stdout=log_fh, stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL, start_new_session=True,
        env={**os.environ,
             **{k: v for k, v in env.e.items() if isinstance(v, str)},
             "WARP_CORE_HOME": str(env.warp_home),
             "WARP_WATCHDOG_API_SECRET": data.get("clash_secret") or ""})
    env.watchdog_pid.write_text(str(proc.pid), encoding="utf-8")
    os.chmod(env.watchdog_pid, 0o600)
    time.sleep(0.3)
    if proc.poll() is not None:
        raise WarpError("INTERNAL",
                        f"watchdog 启动后退出 rc={proc.returncode}，见 {env.watchdog_log}")
    return watchdog_status(env)


# ------------------------------------------------------------------ apply 事务
def _restart_nodes(env, names, no_restart):
    restarted, skipped = [], []
    if no_restart or env.e.get("HY2_WARP_NO_RESTART") == "1":
        return restarted, list(names)
    if not env.production or not shutil.which("systemctl"):
        return restarted, list(names)
    for name in names:
        unit = ("hysteria-server.service" if name == "default"
                else f"hysteria-server@{name}.service")
        try:
            active = _systemctl(env, "is-active", "--quiet", unit).returncode == 0
        except Exception:
            active = False
        if not active:
            skipped.append(name)
            continue
        _systemctl(env, "restart", unit, timeout=60)
        ok = False
        for _ in range(20):
            if _systemctl(env, "is-active", "--quiet", unit).returncode == 0:
                ok = True
                break
            time.sleep(0.25)
        if not ok:
            raise WarpError("INTERNAL",
                            f"节点 {name} 重启后未 active（{unit}），已回滚配置")
        restarted.append(name)
    return restarted, skipped


def _port_free(port):
    try:
        with socket.socket() as sk:
            sk.bind(("127.0.0.1", port))
        return True
    except OSError:
        return False


def _allocate_feeder_ports(env, data):
    """多内核同机端口隔离: 本 feeder 没在跑而端口被占, 顺延找空闲口。"""
    if feeder_mode(env) == "off" or feeder_status(env, data)["running"]:
        return data
    keys = ["feeder_port", "probe_port"]
    if data.get("feeder_kernel") != "xray":
        keys.append("clash_port")
    if all(_port_free(data[k]) for k in keys):
        return data
    base = data["feeder_port"]
    for off in range(1, 200):
        cand = {k: data[k] + off for k in keys}
        if max(cand.values()) > 65535:
            break
        if all(_port_free(v) for v in cand.values()):
            peb = dict(data.get("ports_env_base") or {})
            for k in keys:
                peb[k] = data[k]
            data["ports_env_base"] = peb
            data.update(cand)
            return data
    raise WarpError("INTERNAL",
                    f"feeder 端口 {base} 起 200 个内无空闲组合，拒绝撞端口启动")


def apply_state(env, data, provider=None, no_restart=False):
    """按 data 重建 feeder + 全部节点拥有段；失败回滚文件与状态由调用方负责。

    无标记/域名/落地：只清理拥有段、停 feeder/watchdog、删 feeder 配置，
    不调用 warp-core（没装也能建节点/清理）。
    """
    nodes = list_nodes(env)
    data = normalize_state(data, env)
    data["marked_nodes"] = [m for m in data["marked_nodes"] if m in nodes]
    data["landing_nodes"] = {k: v for k, v in data["landing_nodes"].items()
                             if k in nodes}
    data["pending_nodes"] = [m for m in data["pending_nodes"] if m in nodes]
    active = is_active(data)
    if active:
        data = _allocate_feeder_ports(env, data)
    if active and not data.get("clash_secret"):
        data["clash_secret"] = secrets.token_urlsafe(24)
    # 先落盘再起 feeder/watchdog: 自带 watchdog 启动即 load_state 判活,
    # 顺延端口也要先持久化, 否则 watchdog 读旧状态自退被误报、
    # feeder-switch 连旧 clash 端口。失败回滚由调用方恢复旧状态。
    save_state(env, data)
    # 先在内存里算全部新文本，任一节点 acl 不可写则整体不落盘
    new_texts, old_texts = {}, {}
    for name in nodes:
        f = node_file(env, name)
        old = f.read_text(encoding="utf-8", errors="replace")
        old_texts[name] = old
        new = apply_to_node_text(old, name, data)
        if new != old:
            new_texts[name] = new
    feeder_report, feeder_st = {}, None
    feeder_kernel_requested = data.get("feeder_kernel") or "sing-box"
    old_configs = {k: (env.feeder_config_for(k).read_bytes()
                       if env.feeder_config_for(k).is_file() else None)
                   for k in ("sing-box", "xray")}
    cfg_path = env.feeder_config_for(data.get("feeder_kernel") or "sing-box")
    try:
        if active:
            info = detect(env)
            if info["installed"] and info["registered"]:
                prov = provider or (lambda kind, **kw: _provider(env, kind, **kw))
                cfg, feeder_report = build_feeder_config_for(data, prov)
                _write_0600(cfg_path,
                            json.dumps(cfg, ensure_ascii=False, indent=2) + "\n")
            elif provider is not None:
                cfg, feeder_report = build_feeder_config_for(data, provider)
                _write_0600(cfg_path,
                            json.dumps(cfg, ensure_ascii=False, indent=2) + "\n")
            elif cfg_path.is_file():
                feeder_report = {"warning": "warp-core 未安装/未注册，沿用现有 "
                                  "feeder 配置；先 hy2-cli warp ensure 或 cleanup"}
            else:
                raise WarpError(
                    "WARP_NOT_INSTALLED",
                    "warp-core 未安装且无 feeder 配置，拒绝生成悬空 WARP 引用；"
                    "先 hy2-cli warp ensure，或 hy2-cli warp cleanup 回直连",
                    EXIT_MISSING)
            def _fallback_singbox(reason):
                # X 有问题用 SB 兜底: 切 sing-box 重建并明说, 不静默
                prov = provider or (lambda kind, **kw: _provider(env, kind, **kw))
                data["feeder_kernel"] = "sing-box"
                data["feeder_mode_outbound"] = "warp"
                cfg, report = build_feeder_config_for(data, prov)
                _write_0600(env.feeder_config,
                            json.dumps(cfg, ensure_ascii=False, indent=2) + "\n")
                st = _feeder_start(env, data)
                report["fallback"] = (
                    f"⚠ Xray feeder 起不来（{reason}），"
                    "已回退 sing-box 兜底（缺失时从 sb-panel GitHub 拉取）")
                return st, report

            try:
                feeder_st = _feeder_start(env, data)
            except Exception as ex:
                if data.get("feeder_kernel") != "xray":
                    raise
                feeder_st, feeder_report = _fallback_singbox(
                    getattr(ex, "message", ex))
                feeder_st = {**feeder_st, "fallback": feeder_report["fallback"]}
            else:
                # 非生产缺二进制走 skipped 不抛错 (RN 2.4.3 实测): 旧进程
                # 还在跑却回执 actual=xray 是谎报, 必须同样回退 sing-box
                if (data.get("feeder_kernel") == "xray"
                        and feeder_st.get("skipped")
                        and "未找到" in feeder_st["skipped"]):
                    feeder_st, feeder_report = _fallback_singbox(
                        feeder_st["skipped"])
                    feeder_st = {**feeder_st,
                                 "fallback": feeder_report["fallback"]}
        else:
            _watchdog_stop(env)
            _feeder_stop(env)
            env.feeder_config.unlink(missing_ok=True)
            env.feeder_config_xray.unlink(missing_ok=True)
        for name, text in new_texts.items():
            f = node_file(env, name)
            tmp = f.with_name(f.name + ".warp-tmp")
            tmp.write_text(text, encoding="utf-8")
            try:
                os.chmod(tmp, f.stat().st_mode & 0o777)
            except OSError:
                pass
            os.replace(tmp, f)
        restarted, skipped = _restart_nodes(env, sorted(new_texts), no_restart)
        watchdog = _watchdog_sync(env, data, active)
    except Exception:
        for name in new_texts:
            try:
                node_file(env, name).write_text(old_texts[name], encoding="utf-8")
            except OSError:
                pass
        for k, old in old_configs.items():
            path = env.feeder_config_for(k)
            if old is None:
                path.unlink(missing_ok=True)
            else:
                _write_0600(path, old.decode("utf-8", "replace"))
        raise
    save_state(env, data)
    # actual 只认真实运行态, 不抄配置: skipped 未生效时为仍在跑的旧
    # 内核或 None, 绝不谎报已切到 requested (RN 2.4.3 回退误报)
    if feeder_st and feeder_st.get("running"):
        feeder_kernel_actual = (feeder_st.get("actual_kernel")
                                or feeder_st.get("kernel"))
    elif feeder_st and feeder_st.get("skipped"):
        feeder_kernel_actual = feeder_st.get("actual_kernel")
        feeder_report = {**feeder_report,
                         "warning": feeder_report.get("warning") or (
                             f"feeder 未生效: {feeder_st['skipped']}; "
                             f"实际运行内核 {feeder_kernel_actual or '无'}")}
    elif active:
        feeder_kernel_actual = data.get("feeder_kernel") or "sing-box"
    else:
        feeder_kernel_actual = None
    feeder_report = {**feeder_report,
                     "feeder_kernel_requested": feeder_kernel_requested,
                     "feeder_kernel_actual": feeder_kernel_actual,
                     "feeder_kernel": feeder_kernel_actual}
    return {"applied": active, "nodes_touched": sorted(new_texts),
            "restarted": restarted, "restart_skipped": skipped,
            # 顶层旧字段与 actual 一致 (回退时 sing-box/未生效 None),
            # 覆盖 mutator 带回的 requested, 只读旧字段不误读
            "feeder_kernel": feeder_kernel_actual,
            "feeder_kernel_requested": feeder_kernel_requested,
            "feeder_kernel_actual": feeder_kernel_actual,
            "feeder": feeder_st or feeder_status(env, data),
            "feeder_report": feeder_report, "watchdog": watchdog}


def _apply_mutation(env, mutator, ensure_needed=False, no_restart=False,
                    provider=None):
    old = load_state(env)
    if ensure_needed:
        ensure(env, old)
    data = json.loads(json.dumps(old))
    result = mutator(data) or {}
    try:
        report = apply_state(env, data, provider=provider,
                             no_restart=no_restart)
    except Exception:
        save_state(env, old)
        raise
    return {**result, **report, "warp": status_data(env)}


def reconcile(env, no_restart=False, provider=None):
    """重装/更新后自动恢复原 WARP 标记（install.sh 覆盖安装后调用）。

    warp.json/warp-core-home/节点 yaml 本就不被覆盖安装删除；缺的是
    feeder/watchdog 若已停、warp-core 若丢失，没人拉起。本函数：
    无状态/无标记域名落地（含仅 pending）直接 no-op 不装东西；
    一切健康（已装已注册+feeder 在跑+watchdog 在跑+节点 ACL 与
    标记一致）no-op 不重启；否则 ensure（缺失自动装/注册，尊重
    auto-install 开关）+ apply_state 重建 feeder/ACL/watchdog。
    auto-install 关且 warp-core 缺失但 feeder 配置还在时，沿用旧
    feeder 配置拉起并在回执里明说，不假成功。"""
    if not env.state_path.is_file():
        return {"reconciled": False, "active": False,
                "reason": "无 warp.json，未启用过 WARP，不做任何事"}
    data = normalize_state(load_state(env), env)
    nodes = list_nodes(env)
    stale = [m for m in data["marked_nodes"] if m not in nodes]
    data["marked_nodes"] = [m for m in data["marked_nodes"] if m in nodes]
    data["landing_nodes"] = {k: v for k, v in data["landing_nodes"].items()
                             if k in nodes}
    if not is_active(data):
        return {"reconciled": False, "active": False,
                "pending_nodes": [m for m in data["pending_nodes"]
                                  if m in nodes],
                "reason": "无标记/域名/落地（含仅待定），不装不改"}
    info = detect(env)
    feeder = feeder_status(env, data)
    watchdog = watchdog_status(env)
    acl_ok = all(
        apply_to_node_text(node_file(env, n).read_text(
            encoding="utf-8", errors="replace"), n, data)
        == node_file(env, n).read_text(encoding="utf-8", errors="replace")
        for n in nodes)
    healthy = (info["installed"] and info["registered"]
               and feeder["running"] and feeder["config_present"]
               and (not data["fail_open"] or watchdog["running"])
               and acl_ok and not stale)
    base = {"active": True, "marked_nodes": data["marked_nodes"],
            "domains": data["domains"],
            "landing_nodes": sorted(data["landing_nodes"])}
    if healthy:
        # 进程在跑 != 隧道通：有标记时实测实际出口，off 就自动恢复
        if data["marked_nodes"] and env.e.get("HY2_WARP_PROBE") != "0" \
                and env.e.get("HY2_WARP_AUTO_RECOVER") != "0":
            eg = egress_data(env, data, info, feeder)
            if eg.get("actual_warp") != "on":
                rec = recover_warp(env, no_restart=no_restart)
                return {**base, "reconciled": True,
                        "healed": bool(rec.get("recovered")),
                        "already_ok": False, "recovery": rec,
                        "feeder": feeder_status(env, load_state(env)),
                        "watchdog": watchdog_status(env)}
        return {**base, "reconciled": True, "healed": False,
                "already_ok": True, "feeder": feeder, "watchdog": watchdog}
    ensure_info, warning = None, None
    if provider is None:
        try:
            ensure_info = ensure(env, data)
        except WarpError as ex:
            if ex.code != "WARP_NOT_INSTALLED" or not env.feeder_config.is_file():
                raise
            warning = (f"warp-core 缺失且自动安装未启用（{ex.message}）；"
                       "沿用现有 feeder 配置拉起，WARP 出口待装回 warp-core 后复核")
    report = apply_state(env, data, provider=provider,
                         no_restart=no_restart)
    out = {**base, "reconciled": True, "healed": True,
           "already_ok": False, "ensure": ensure_info, **report}
    if warning:
        out["warning"] = warning
    return out


# ------------------------------------------------------------------ status/命令
def _masked_landing(data):
    return {k: {"addr": v["addr"], "has_auth": bool(v.get("username"))}
            for k, v in data["landing_nodes"].items()}



# ------------------------------------------------------------------ 出口 IP
TRACE_URL = "https://www.cloudflare.com/cdn-cgi/trace"

def humanize_probe_error(raw):
    """probe 原始异常 -> 人话。原始串只进 error_raw，不直接糊用户脸上。"""
    t = str(raw or "")
    low = t.lower()
    if "探测已关" in t or "未实测" in t or "无 curl" in t:
        return t
    if "handshake" in low and ("timed out" in low or "timeout" in low):
        return "WARP 隧道连不上（握手超时，多为网络 UDP 出站被拦或 WARP 入口暂时不可达）"
    if "timed out" in low or "timeout" in low or "curl: (28)" in low:
        return "连接 WARP 超时（隧道没通或入口不可达）"
    if "connection refused" in low or "curl: (7)" in low:
        return "本地转发口连不上（转发进程可能没在监听）"
    if "name or service not known" in low or "temporary failure in name" in low \
            or "curl: (6)" in low:
        return "域名解析失败（本机 DNS 暂时不可用）"
    if "ssl" in low or "certificate" in low or "curl: (35)" in low:
        return "加密连接失败（隧道没通时常见）"
    if "trace 无 ip" in t:
        return "出口检测没返回 IP（隧道可能没通）"
    return "出口检测失败（隧道可能没通）"

def _now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

def _trace_probe(env, proxy_port=None):
    """trace 实测出口；proxy_port 给定时经 feeder probe 口（强制 WARP 出站）。
    失败如实回 ip=None+error，不拿旧值冒充当前。"""
    if env.e.get("HY2_WARP_PROBE") == "0":
        return {"ip": None, "warp": None, "loc": None, "colo": None,
                "error": "探测已关 (HY2_WARP_PROBE=0)", "checked_at": _now()}
    try:
        if proxy_port:
            opener = urllib.request.build_opener(urllib.request.ProxyHandler(
                {"http": f"http://127.0.0.1:{proxy_port}",
                 "https": f"http://127.0.0.1:{proxy_port}"}))
        else:
            opener = urllib.request.build_opener(
                urllib.request.ProxyHandler({}))
        req = urllib.request.Request(TRACE_URL,
                                     headers={"User-Agent": "hy2-warp/1"})
        with opener.open(req, timeout=8) as r:
            body = r.read().decode("utf-8", "replace")
        kv = dict(line.split("=", 1) for line in body.splitlines()
                  if "=" in line)
        if not kv.get("ip"):
            raise ValueError("trace 无 ip 字段")
        return {"ip": kv["ip"], "warp": kv.get("warp"),
                "loc": kv.get("loc"), "colo": kv.get("colo"),
                "error": None, "checked_at": _now()}
    except Exception as ex:
        return {"ip": None, "warp": None, "loc": None, "colo": None,
                "error": humanize_probe_error(f"{type(ex).__name__}: {ex}"),
                "error_raw": f"{type(ex).__name__}: {ex}"[:200],
                "checked_at": _now()}

def _trace_probe_socks(env, socks_port):
    """经 feeder socks 口实测节点实际出口（fail-open 切直连时这里是
    warp=off；probe 口强制 WARP 测不到这点，状态页不能只看 probe）。"""
    if env.e.get("HY2_WARP_PROBE") == "0":
        return {"ip": None, "warp": None, "loc": None, "colo": None,
                "error": "探测已关 (HY2_WARP_PROBE=0)", "checked_at": _now()}
    curl = shutil.which("curl")
    if not curl:
        return {"ip": None, "warp": None, "loc": None, "colo": None,
                "error": "无 curl，未实测实际出口", "checked_at": _now()}
    try:
        r = subprocess.run(
            [curl, "-fsS", "--max-time", "10", "-x",
             f"socks5h://127.0.0.1:{socks_port}", TRACE_URL],
            capture_output=True, stdin=subprocess.DEVNULL, text=True, timeout=15)
        kv = dict(line.split("=", 1) for line in r.stdout.splitlines()
                  if "=" in line)
        if r.returncode != 0 or not kv.get("ip"):
            raise ValueError((r.stderr or "trace 无 ip 字段").strip()[-150:])
        return {"ip": kv["ip"], "warp": kv.get("warp"),
                "loc": kv.get("loc"), "colo": kv.get("colo"),
                "error": None, "checked_at": _now()}
    except Exception as ex:
        return {"ip": None, "warp": None, "loc": None, "colo": None,
                "error": humanize_probe_error(f"{type(ex).__name__}: {ex}"),
                "error_raw": f"{type(ex).__name__}: {ex}"[:200],
                "checked_at": _now()}

def egress_data(env, data, info, feeder):
    """当前 WARP IP / 原出口 IP / 上次 IP。实测成功才更新持久化记录：
    current 与记录不同时旧值降为 previous（rotate 前后对比靠它）。"""
    hist = dict(data.get("ip_history") or {})
    warp_probe = direct_probe = actual_probe = None
    if info["installed"] and info["registered"] and feeder.get("running"):
        warp_probe = _trace_probe(env, data["probe_port"])
        actual_probe = _trace_probe_socks(env, data["feeder_port"])
    direct_probe = _trace_probe(env)
    changed = False
    if warp_probe and warp_probe["ip"]:
        if hist.get("current_warp_ip") not in (None, warp_probe["ip"]):
            hist["previous_warp_ip"] = hist["current_warp_ip"]
        hist["current_warp_ip"] = warp_probe["ip"]
        hist["warp_checked_at"] = warp_probe["checked_at"]
        changed = True
    if direct_probe and direct_probe["ip"]:
        hist["direct_ip"] = direct_probe["ip"]
        hist["direct_checked_at"] = direct_probe["checked_at"]
        changed = True
    if changed and env.state_path.exists():
        data["ip_history"] = hist
        try:
            save_state(env, data)
        except Exception:
            pass
    return {"warp_ip": (warp_probe or {}).get("ip"),
            "warp_on": (warp_probe or {}).get("warp"),
            "warp_loc": (warp_probe or {}).get("loc"),
            "warp_colo": (warp_probe or {}).get("colo"),
            "warp_probe_error": (warp_probe or {}).get(
                "error", "转发进程未运行，未实测"),
            "warp_probe_error_raw": (warp_probe or {}).get("error_raw"),
            "actual_ip": (actual_probe or {}).get("ip"),
            "actual_warp": (actual_probe or {}).get("warp"),
            "actual_loc": (actual_probe or {}).get("loc"),
            "actual_colo": (actual_probe or {}).get("colo"),
            "actual_probe_error": (actual_probe or {}).get(
                "error", "转发进程未运行，未实测"),
            "actual_probe_error_raw": (actual_probe or {}).get("error_raw"),
            "direct_ip": direct_probe.get("ip"),
            "direct_probe_error": direct_probe.get("error"),
            "previous_warp_ip": hist.get("previous_warp_ip"),
            "last_known_warp_ip": hist.get("current_warp_ip"),
            "last_rotate": hist.get("last_rotate"),
            "checked_at": _now()}

def rotate_warp(env, no_restart=False):
    """换 WARP 出口 IP：记旧 IP -> warp-core rotate -> 重建 feeder -> 复测对比。"""
    data = load_state(env)
    info = detect(env)
    if not (info["installed"] and info["registered"]):
        raise WarpError("WARP_NOT_INSTALLED",
                        "warp-core 未安装/未注册，先启用 WARP 标记或 ensure",
                        EXIT_MISSING)
    before = egress_data(env, data, info, feeder_status(env, data))
    before_ip = before["warp_ip"] or before["last_known_warp_ip"]
    result = _warp_json(env, ["rotate"], 300)
    # rotate 换了账号/endpoint，feeder 配置必须重建才吃新出口
    report = {}
    if is_active(data):
        report = apply_state(env, data, no_restart=no_restart)
        data = load_state(env)
    after = egress_data(env, data, detect(env), feeder_status(env, data))
    hist = dict(data.get("ip_history") or {})
    if before_ip:
        hist["previous_warp_ip"] = before_ip
    hist["last_rotate"] = {"before_ip": before_ip,
                           "after_ip": after["warp_ip"], "at": _now(),
                           "changed": bool(before_ip and after["warp_ip"]
                                           and before_ip != after["warp_ip"])}
    data["ip_history"] = hist
    save_state(env, data)
    after["previous_warp_ip"] = hist.get("previous_warp_ip")
    after["last_rotate"] = hist["last_rotate"]
    msg = (f"WARP 出口 IP: {before_ip or '未知'} -> "
           f"{after['warp_ip'] or '复测失败'}"
           + ("（已变化）" if hist["last_rotate"]["changed"]
              else "（未变化或复测未确认）"))
    return msg, {"before_ip": before_ip, "after_ip": after["warp_ip"],
                 "changed": hist["last_rotate"]["changed"],
                 "egress": after, "rotate": result, "apply": report}

# ------------------------------------------------------------------ 自动恢复
@contextlib.contextmanager
def _feeder_switch_lock(env):
    """feeder-switch 与 watchdog 切换互斥, 防撞车改配置/重启。"""
    env.install.mkdir(parents=True, exist_ok=True)
    fh = open(env.install / "warp-feeder-switch.lock", "a+")
    try:
        fcntl.flock(fh, fcntl.LOCK_EX)
        yield
    finally:
        fcntl.flock(fh, fcntl.LOCK_UN)
        fh.close()


def feeder_switch(env, value, provider=None):
    with _feeder_switch_lock(env):
        return _feeder_switch_locked(env, value, provider)


def _feeder_switch_locked(env, value, provider=None):
    """Xray feeder 重启切换 warp|direct（无 Clash selector）。失败回滚。"""
    if value not in ("warp", "direct"):
        raise WarpError("INVALID_ARGUMENT",
                        f"feeder-switch 需要 warp|direct，收到 {value!r}",
                        EXIT_USAGE)
    data = load_state(env)
    if data.get("feeder_kernel") != "xray":
        return _selector_switch(env, data,
                                "warp" if value == "warp"
                                else "warp-direct-v4")
    if not data["fail_open"] and value == "direct":
        raise WarpError("CONFLICT", "fail-open 已关，不切直连回退",
                        EXIT_CONFLICT)
    old_mode = data.get("feeder_mode_outbound") or "warp"
    if old_mode == value and feeder_status(env, data)["running"]:
        return {"switched": False, "mode": value, "kernel": "xray"}
    old_cfg = (env.feeder_config_xray.read_bytes()
               if env.feeder_config_xray.is_file() else None)
    data["feeder_mode_outbound"] = value
    try:
        prov = provider or (lambda kind, **kw: _provider(env, kind, **kw))
        cfg, _rep = build_feeder_config_xray(data, prov)
        _write_0600(env.feeder_config_xray,
                    json.dumps(cfg, ensure_ascii=False, indent=2) + "\n")
        st = _feeder_start(env, data)
    except Exception:
        data["feeder_mode_outbound"] = old_mode
        if old_cfg is None:
            env.feeder_config_xray.unlink(missing_ok=True)
        else:
            _write_0600(env.feeder_config_xray,
                        old_cfg.decode("utf-8", "replace"))
            try:
                _feeder_start(env, data)
            except Exception:
                pass
        save_state(env, data)
        raise
    save_state(env, data)
    _log_warp_event(env, f"feeder-switch:{value}",
                    f"Xray feeder 出口已切换到 {value}（重启切换）")
    return {"switched": True, "mode": value, "kernel": "xray",
            "feeder": st}


def feeder_watchdog_loop(env):
    """Xray fail-open 自带 watchdog: 探 probe trace, 阈值2 重启切换。"""
    fails = oks = idle = 0
    while True:
        data = load_state(env)
        if not is_active(data) or not data["fail_open"] \
                or data.get("feeder_kernel") != "xray":
            idle += 1
            if idle >= 3:  # 状态落盘/切换瞬态不自退, 连续3轮才退出
                return EXIT_OK
            time.sleep(5); continue
        idle = 0
        tr = _trace_probe_socks(env, data["probe_port"])
        mode = data.get("feeder_mode_outbound") or "warp"
        if tr.get("warp") == "on":
            oks += 1; fails = 0
            if mode == "direct" and oks >= 2:
                feeder_switch(env, "warp"); oks = 0
        else:
            fails += 1; oks = 0
            if mode == "warp" and fails >= 2:
                feeder_switch(env, "direct"); fails = 0
        state = {"current": mode, "healthy": tr.get("warp") == "on",
                 "kernel": "xray"}
        try:
            _write_0600(env.watchdog_state,
                        json.dumps(state, ensure_ascii=False) + "\n")
        except OSError:
            pass
        time.sleep(5)


def _selector_switch(env, data, value="warp"):
    """sing-box 经 Clash API 切 selector; xray 走重启切换。"""
    if data.get("feeder_kernel") == "xray":
        feeder_switch(env, "warp" if value == "warp" else "direct")
        return True
    req = urllib.request.Request(
        f"http://127.0.0.1:{data['clash_port']}/proxies/warp-fallback",
        data=json.dumps({"name": value}).encode(), method="PUT",
        headers={"Content-Type": "application/json"})
    if data.get("clash_secret"):
        req.add_header("Authorization", f"Bearer {data['clash_secret']}")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            r.read()
    except Exception as ex:
        raise WarpError(
            "INTERNAL",
            f"feeder selector 切换失败（clash 端口 {data['clash_port']} "
            f"连不上: {type(ex).__name__}），转发进程可能未运行或端口已顺延，"
            "先看 warp status 实际端口") from None
    return True


def _egress_now(env, data):
    return egress_data(env, load_state(env), detect(env),
                       feeder_status(env, data))


def _wait_actual_on(env, data, wait_s):
    """等实际出口变 warp=on（watchdog 防抖/隧道握手都要几秒）。"""
    eg = _egress_now(env, data)
    deadline = time.time() + max(0, wait_s)
    while eg.get("actual_warp") != "on" and time.time() < deadline:
        time.sleep(2)
        eg = _egress_now(env, data)
    return eg


def recover_warp(env, no_restart=False, force=False):
    """实际出口 warp=off/测不到时自动恢复，有限步不死循环：
    1) 隧道通但 selector 卡直连 -> 切回 warp
    2) 重建 feeder 重连（重解析 WARP 入口、重握手）
    3) rotate 换账号/入口再重建
    每步复测实际出口，通了就停；全失败明说人话原因+下一步。
    自动触发带冷却（默认 900 秒，HY2_WARP_RECOVER_COOLDOWN 可调，
    HY2_WARP_AUTO_RECOVER=0 关）；手动 warp recover / 菜单修复 force。"""
    data = load_state(env)
    nodes = list_nodes(env)
    marked = [m for m in data["marked_nodes"] if m in nodes]
    if not marked and not data["domains"]:
        return {"recovered": False, "needed": False,
                "reason": "没有走 WARP 的节点/域名，无需恢复"}
    info = detect(env)
    if not (info["installed"] and info["registered"]):
        return {"recovered": False, "needed": True,
                "reason": "WARP 还没装好/没注册，先在节点出口里重新选一次 WARP 自动安装"}
    eg = _egress_now(env, data)
    if eg.get("actual_warp") == "on":
        return {"recovered": True, "needed": False, "egress": eg,
                "reason": "实际出口已是 WARP，无需恢复"}
    if env.e.get("HY2_WARP_PROBE") == "0":
        return {"recovered": False, "needed": True, "egress": eg,
                "reason": "出口探测已关，无法判断是否走 WARP，未自动恢复"}
    rec = dict(data.get("recovery") or {})
    cooldown = int(env.e.get("HY2_WARP_RECOVER_COOLDOWN") or 900)
    if not force and rec.get("last_at") and \
            time.time() - float(rec["last_at"]) < cooldown:
        return {"recovered": False, "needed": True, "egress": eg,
                "cooldown": True,
                "reason": f"刚自动恢复过仍未通，{cooldown // 60} 分钟内不重复折腾；"
                          "可在 WARP 管理选「修复 WARP 出口」立即重试"}
    wait_s = int(env.e.get("HY2_WARP_RECOVER_WAIT") or 20)
    steps = []

    def finish(ok, eg, reason):
        data2 = load_state(env)
        data2["recovery"] = {"last_at": time.time(), "last_ok": ok,
                             "last_reason": reason,
                             "attempts_total": int(rec.get("attempts_total") or 0) + 1}
        try:
            save_state(env, data2)
        except Exception:
            pass
        return {"recovered": ok, "needed": True, "steps": steps,
                "egress": eg, "reason": reason}

    # 1) 隧道通（probe 口 on）但实际 off = selector 卡直连
    if eg.get("warp_on") == "on" and data["fail_open"]:
        try:
            _selector_switch(env, data, "warp")
            steps.append("切回 WARP 出口（之前被自动切到直连后没切回来）")
            eg = _wait_actual_on(env, data, wait_s)
            if eg.get("actual_warp") == "on":
                return finish(True, eg, "已切回 WARP，实际出口恢复")
        except Exception as ex:
            steps.append(f"切回 WARP 出口失败（{humanize_probe_error(ex)}）")
    # 2) 重建 feeder 重连
    try:
        apply_state(env, load_state(env), no_restart=no_restart)
        steps.append("重启转发进程重新连接 WARP")
        eg = _wait_actual_on(env, data, wait_s)
        if eg.get("actual_warp") == "on":
            return finish(True, eg, "重连后实际出口已恢复 WARP")
        if eg.get("warp_on") == "on" and data["fail_open"]:
            try:
                _selector_switch(env, data, "warp")
                eg = _wait_actual_on(env, data, wait_s)
                if eg.get("actual_warp") == "on":
                    return finish(True, eg, "重连后已切回 WARP，实际出口恢复")
            except Exception:
                pass
    except Exception as ex:
        steps.append(f"重启转发进程失败（{getattr(ex, 'message', ex)}）")
    # 3) rotate 换账号/入口
    try:
        rotate_warp(env, no_restart=no_restart)
        steps.append("换 WARP 入口（新账号重新连接）")
        eg = _wait_actual_on(env, data, wait_s)
        if eg.get("actual_warp") == "on":
            return finish(True, eg, "换入口后实际出口已恢复 WARP")
        if eg.get("warp_on") == "on" and data["fail_open"]:
            try:
                _selector_switch(env, data, "warp")
                eg = _wait_actual_on(env, data, wait_s)
                if eg.get("actual_warp") == "on":
                    return finish(True, eg, "换入口后已切回 WARP，实际出口恢复")
            except Exception:
                pass
    except Exception as ex:
        steps.append(f"换 WARP 入口失败（{getattr(ex, 'message', ex)}）")
    why = eg.get("warp_probe_error") or eg.get("actual_probe_error") or "隧道没通"
    return finish(False, eg,
                  f"自动恢复没成功：{why}。下一步：确认这台机器 UDP 出站没被拦"
                  "（家里网络/防火墙常见），稍后在 WARP 管理选「修复 WARP 出口」重试；"
                  "仍不行把 WARP 管理页截图发回排查")


def selector_status(env, data, feeder=None):
    """feeder selector 当前值 (Clash API): watchdog 切直连后 now=warp-direct-v4。
    查不到如实回 now=None+error, 不拿标记意图冒充实际出口 (FED-001/1)。"""
    if not data["fail_open"]:
        return {"now": "warp", "direct": False, "error": None,
                "note": "fail-open 关, feeder 直连 warp 无直连回退"}
    if data.get("feeder_kernel") == "xray":
        now = data.get("feeder_mode_outbound") or "warp"
        return {"now": now, "direct": now == "direct", "error": None,
                "kernel": "xray", "note": "重启切换（无 Clash selector）"}
    if feeder is not None and not feeder.get("running"):
        return {"now": None, "direct": False,
                "error": "转发进程未运行, selector 未查"}
    req = urllib.request.Request(
        f"http://127.0.0.1:{data['clash_port']}/proxies/warp-fallback")
    if data.get("clash_secret"):
        req.add_header("Authorization", f"Bearer {data['clash_secret']}")
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            now = (json.loads(r.read()) or {}).get("now")
    except Exception as ex:
        return {"now": None, "direct": False,
                "error": f"selector 查询失败: {type(ex).__name__}"}
    return {"now": now, "direct": bool(now and now != "warp"), "error": None}


def _log_warp_event(env, key, message):
    """fail-open 切直连/恢复落事件日志 (状态变化才写, 防菜单刷新刷屏)。"""
    try:
        env.install.mkdir(parents=True, exist_ok=True)
        state_file = env.install / "warp-alert-state.json"
        try:
            last = json.loads(state_file.read_text(encoding="utf-8"))
        except Exception:
            last = {}
        if last.get("key") == key:
            return
        with open(env.events_log, "a", encoding="utf-8") as fh:
            fh.write(f"{_now()} {message}\n")
        os.chmod(env.events_log, 0o600)
        _write_0600(state_file, json.dumps(
            {"key": key, "at": _now()}, ensure_ascii=False) + "\n")
    except OSError:
        pass


def status_data(env):
    data = load_state(env)
    info = detect(env)
    nodes = list_nodes(env)
    marked = [m for m in data["marked_nodes"] if m in nodes]
    stale = [m for m in data["marked_nodes"] if m not in nodes]
    warnings = []
    if not info["installed"]:
        warnings.append(
            "warp-core 未安装：WARP 标记/域名不可用，建节点正常走原出口；"
            "启用标记/域名时"
            + ("将自动一键安装" if effective_auto_install(env, data)
               else "自动安装已关，需手动安装"))
    elif not info["registered"]:
        warnings.append("warp-core 已安装未注册：启用标记/域名时自动注册（独立账号）")
    if stale:
        warnings.append(f"标记引用了不存在的节点（已忽略）: {stale}")
    pending = [m for m in data["pending_nodes"] if m in nodes]
    if pending:
        warnings.append(f"WARP 待定节点（当前走直连，装好 warp-core 后在"
                        f"节点出口里重新选 WARP 生效）: {pending}")
    feeder = feeder_status(env, data)
    egress = egress_data(env, data, info, feeder)
    selector = selector_status(env, data, feeder)
    recovery = None
    want_warp = bool(marked or data["domains"])
    # 生产环境 (或显式 HY2_WARP_AUTO_RECOVER=1) 发现实际没走 WARP 就当场
    # 自动恢复 (带冷却), 不只报警; 域名-only 同样触发, 不再静默直连。
    # 非生产/探测关/HY2_WARP_AUTO_RECOVER=0 不触发, status 保持只读。
    if (want_warp and (egress.get("actual_warp") != "on"
                       or selector.get("direct"))
            and (env.production
                 or env.e.get("HY2_WARP_AUTO_RECOVER") == "1")
            and env.e.get("HY2_WARP_AUTO_RECOVER") != "0"
            and env.e.get("HY2_WARP_PROBE") != "0"
            and info["installed"] and info["registered"]):
        try:
            recovery = recover_warp(env)
            egress = recovery.get("egress") or egress
            feeder = feeder_status(env, load_state(env))
            selector = selector_status(env, load_state(env), feeder)
        except Exception as ex:
            recovery = {"recovered": False,
                        "reason": f"自动恢复出错：{getattr(ex, 'message', ex)}"}
    if recovery and recovery.get("recovered") and recovery.get("needed"):
        warnings.append("已自动恢复 WARP 出口：" + str(recovery.get("reason")))
        _log_warp_event(env, "recovered",
                        "WARP 出口已自动恢复: " + str(recovery.get("reason")))
    elif want_warp and (egress.get("actual_warp") == "off"
                        or selector.get("direct")):
        who = "标记节点" if marked else "WARP 域名"
        sel = (f"（出口开关当前={selector['now']}）"
               if selector.get("direct") else "")
        msg = (f"⚠ {who}实际出口不是 WARP，当前走直连{sel}："
               + str((recovery or {}).get("reason")
                     or ("WARP 隧道是通的，但出口被切到直连后没切回来"
                         if egress.get("warp_on") == "on"
                         else egress.get("warp_probe_error")
                         or "WARP 隧道没通"))
               + "；可在 WARP 管理选「修复 WARP 出口」立即重试")
        warnings.append(msg)
        _log_warp_event(env, f"direct:{selector.get('now')}:"
                        f"{egress.get('actual_warp')}", msg)
    elif want_warp and not egress.get("actual_ip"):
        who = "标记节点" if marked else "WARP 域名"
        warnings.append(
            f"⚠ {who}实际出口未测到（"
            + str(egress.get("actual_probe_error") or "未知")
            + "），不能确认已走 WARP")
    elif want_warp and egress.get("actual_warp") == "on" \
            and not selector.get("direct"):
        _log_warp_event(env, "on", "WARP 实际出口正常 (warp=on)")
    if feeder.get("kernel_mismatch"):
        warnings.append(
            f"⚠ feeder 配置内核 {feeder['configured_kernel']} 未生效，"
            f"实际运行 {feeder['actual_kernel']}（切换失败/二进制缺失？）")
    return {**info, "enabled": bool(marked or data["domains"]
                                    or data["landing_nodes"]),
            "nodes": nodes, "marked_nodes": marked, "pending_nodes": pending,
            "stale_marked_nodes": stale, "domains": data["domains"],
            "landing_nodes": _masked_landing(data),
            "fail_open": data["fail_open"],
            # 顶层旧字段与 actual 一致 (没跑为 None), 配置单独给
            "feeder_kernel": feeder.get("actual_kernel"),
            "feeder_kernel_configured": feeder.get("configured_kernel") or (
                data.get("feeder_kernel") or "sing-box"),
            "feeder_kernel_actual": feeder.get("actual_kernel"),
            "feeder_mode_outbound": data.get("feeder_mode_outbound"),
            "landing_failover": data["landing_failover"],
            "landing_failover_supported": False,
            "auto_install": effective_auto_install(env, data),
            "state_path": str(env.state_path),
            "feeder": feeder,
            "selector": selector,
            "egress": egress,
            "recovery": recovery,
            "watchdog": watchdog_status(env), "warnings": warnings}


def _resolve_node(env, name):
    if not name or not _NODE_RE.match(name):
        raise WarpError("INVALID_ARGUMENT", f"节点名非法: {name!r}", EXIT_USAGE)
    if name not in list_nodes(env):
        raise WarpError("NOT_FOUND", f"节点不存在: {name}", EXIT_NOT_FOUND)
    return name


def _on_off(v, what):
    if v not in ("on", "off"):
        raise WarpError("INVALID_ARGUMENT", f"{what} 需要 on|off，收到 {v!r}",
                        EXIT_USAGE)
    return v == "on"


def cmd_warp(env, args):
    """返回 (rc, code, message, data)。"""
    action = args.action
    no_restart = bool(getattr(args, "no_restart", False))
    if action == "status":
        d = status_data(env)
        return EXIT_OK, "OK", "；".join(d["warnings"]) or "ok", d
    if action == "feeder-kernel":
        kernel = normalize_feeder_kernel(args.value)
        def mutate(data):
            data["feeder_kernel"] = kernel
            if kernel == "xray":
                data["feeder_mode_outbound"] = "warp"
            return {"feeder_kernel": kernel}
        active = is_active(load_state(env))
        d = _apply_mutation(env, mutate, ensure_needed=active,
                            no_restart=no_restart)
        return EXIT_OK, "OK", f"feeder 内核已切到 {kernel}（迁移失败自动回退）", d
    if action == "feeder-switch":
        d = feeder_switch(env, args.value)
        return EXIT_OK, "OK", f"feeder 出口已切到 {args.value}", d
    if action == "feeder-watchdog":
        return feeder_watchdog_loop(env), "OK", "watchdog exited", {}
    if action == "rotate":
        msg, d = rotate_warp(env, no_restart=no_restart)
        return EXIT_OK, "OK", msg, d
    if action == "recover":
        d = recover_warp(env, no_restart=no_restart, force=True)
        ok = bool(d.get("recovered")) or not d.get("needed")
        msg = ("；".join(d.get("steps") or []) + "；" if d.get("steps") else "") \
            + str(d.get("reason") or "")
        return (EXIT_OK if ok else EXIT_FAIL,
                "OK" if ok else "WARP_RECOVER_FAILED", msg, d)
    if action == "reconcile":
        d = reconcile(env, no_restart=no_restart)
        msg = ("原 WARP 标记已自动恢复" if d.get("healed")
               else "WARP 标记本就正常，无需恢复" if d.get("already_ok")
               else "未启用 WARP 标记，无需恢复")
        if d.get("warning"):
            msg += "；⚠ " + d["warning"]
        return EXIT_OK, "OK", msg, d
    if action == "ensure":
        d = ensure(env)
        return EXIT_OK, "OK", f"warp-core 已就绪 {d.get('version') or ''}", d
    if action == "mark":
        node = _resolve_node(env, args.target) if _on_off(args.value, "mark") \
            else args.target
        on = args.value == "on"
        if not on and (not node or not _NODE_RE.match(node)):
            raise WarpError("INVALID_ARGUMENT", f"节点名非法: {node!r}",
                            EXIT_USAGE)

        def mutate(data):
            if on:
                if node not in data["marked_nodes"]:
                    data["marked_nodes"].append(node)
                # 四态互斥: 选 WARP 必须摘落地/待定, 不残留
                data["landing_nodes"].pop(node, None)
            else:
                data["marked_nodes"] = [m for m in data["marked_nodes"]
                                        if m != node]
            data["pending_nodes"] = [m for m in data["pending_nodes"]
                                     if m != node]
            return {"node": node, "marked": on}
        d = _apply_mutation(env, mutate, ensure_needed=on,
                            no_restart=no_restart)
        return EXIT_OK, "OK", f"节点 {node} WARP 标记 {'开' if on else '关'}", d
    if action == "landing":
        node = _resolve_node(env, args.target)
        value = args.value
        if value == "off":
            def mutate(data):
                data["landing_nodes"].pop(node, None)
                return {"node": node, "landing": None}
            d = _apply_mutation(env, mutate, no_restart=no_restart)
            return EXIT_OK, "OK", f"节点 {node} 落地已取消", d
        addr = validate_listen_addr(value)
        entry = {"addr": addr}
        if getattr(args, "user", ""):
            entry["username"] = args.user
        if getattr(args, "password", ""):
            entry["password"] = args.password

        def mutate(data):
            # 复用已有落地地址时不抹原 auth (T-046): 本次没给 user/pass,
            # 就沿用同节点或同 addr 落地的用户名密码。
            if not entry.get("username"):
                prev = data["landing_nodes"].get(node) or {}
                if prev.get("addr") != addr or not prev.get("username"):
                    prev = next((v for v in data["landing_nodes"].values()
                                 if v.get("addr") == addr
                                 and v.get("username")), {})
                if prev.get("username"):
                    entry["username"] = prev["username"]
                    if prev.get("password"):
                        entry["password"] = prev["password"]
            data["landing_nodes"][node] = entry
            # 四态互斥: 选落地摘标记/待定
            data["marked_nodes"] = [m for m in data["marked_nodes"]
                                    if m != node]
            data["pending_nodes"] = [m for m in data["pending_nodes"]
                                     if m != node]
            return {"node": node, "landing": {"addr": addr,
                                              "has_auth": bool(entry.get("username"))}}
        d = _apply_mutation(env, mutate, ensure_needed=True,
                            no_restart=no_restart)
        return EXIT_OK, "OK", f"节点 {node} 落地 {addr}（优先于域名/标记）", d
    if action == "pending":
        # WARP 待定: 只记意图, 不装 warp-core、不改节点配置, 当前走直连。
        # 装好后由用户在节点出口重选 WARP (mark on) 才真正生效, 不假成功。
        node = _resolve_node(env, args.target)
        on = _on_off(args.value, "pending")
        data = load_state(env)
        if on and node in data["marked_nodes"]:
            # 已真正走 WARP 就不许报待定 (T-046 不假成功)
            return EXIT_OK, "OK", f"节点 {node} 已在走 WARP，无需待定", \
                {"node": node, "pending": False, "marked": True,
                 "warp": status_data(env)}
        if on and node in data["landing_nodes"]:
            # 待定=当前直连意图, 与落地互斥: 先摘落地并同步拥有段再记待定
            def mutate(d):
                d["landing_nodes"].pop(node, None)
                d["marked_nodes"] = [m for m in d["marked_nodes"] if m != node]
                if node not in d["pending_nodes"]:
                    d["pending_nodes"].append(node)
                return {"node": node, "pending": True}
            d = _apply_mutation(env, mutate, no_restart=no_restart)
            return EXIT_OK, "OK", f"节点 {node} 已记为 WARP 待定（当前走直连）", d
        if on and node not in data["pending_nodes"]:
            data["pending_nodes"].append(node)
        if not on:
            data["pending_nodes"] = [m for m in data["pending_nodes"]
                                     if m != node]
        save_state(env, data)
        return EXIT_OK, "OK", (f"节点 {node} 已记为 WARP 待定（当前走直连）"
                               if on else f"节点 {node} WARP 待定已取消"), \
            {"node": node, "pending": on, "warp": status_data(env)}
    if action == "domain":
        sub = args.value
        if sub == "list":
            domains = load_state(env)["domains"]
            return EXIT_OK, "OK", "域名名单: " + (", ".join(domains) or "（空）"), \
                {"domains": domains}
        if sub not in ("add", "remove"):
            raise WarpError("INVALID_ARGUMENT",
                            "warp domain 需要 add|remove|list", EXIT_USAGE)
        domain = normalize_domain(args.target)
        if sub == "add":
            def mutate(data):
                if domain not in data["domains"]:
                    data["domains"].append(domain)
                return {"domain": domain, "domains": list(data["domains"])}
            d = _apply_mutation(env, mutate, ensure_needed=True,
                                no_restart=no_restart)
            return EXIT_OK, "OK", f"域名 {domain} 已加入 WARP 名单", d

        def mutate(data):
            if domain not in data["domains"]:
                raise WarpError("NOT_FOUND", f"域名不在名单中: {domain}",
                                EXIT_NOT_FOUND)
            data["domains"] = [x for x in data["domains"] if x != domain]
            return {"domain": domain, "domains": list(data["domains"])}
        d = _apply_mutation(env, mutate, no_restart=no_restart)
        return EXIT_OK, "OK", f"域名 {domain} 已移出 WARP 名单", d
    if action in ("fail-open", "landing-failover", "auto-install"):
        on = _on_off(args.value, action)
        if action == "landing-failover" and on:
            raise WarpError(
                "UNSUPPORTED",
                "HY2 无可靠落地优先级回退机制（feeder selector 只能切 WARP/直连，"
                "切不了落地链），落地故障自动切 WARP 不支持；"
                "落地优先本身仍生效，落地坏时该节点不通不泄漏", EXIT_UNSUPPORTED)
        key = {"fail-open": "fail_open", "landing-failover": "landing_failover",
               "auto-install": "auto_install"}[action]
        if action in ("auto-install", "landing-failover"):
            data = load_state(env)
            data[key] = on
            save_state(env, data)
            return EXIT_OK, "OK", f"{action} {'开' if on else '关'}", \
                {key: on, "warp": status_data(env)}

        def mutate(data):
            data[key] = on
            return {key: on}
        active = is_active(load_state(env))
        d = _apply_mutation(env, mutate, ensure_needed=active,
                            no_restart=no_restart)
        return EXIT_OK, "OK", f"{action} {'开' if on else '关'}", d
    if action == "cleanup":
        before = load_state(env)

        def mutate(data):
            data["marked_nodes"] = []
            data["pending_nodes"] = []
            data["domains"] = []
            data["landing_nodes"] = {}
            return {"removed_marked_nodes": before["marked_nodes"],
                    "removed_domains": before["domains"],
                    "removed_landing_nodes": sorted(before["landing_nodes"])}
        d = _apply_mutation(env, mutate, no_restart=no_restart)
        return EXIT_OK, "OK", "WARP 引用已清理，节点回原出口；现在可安全卸载 warp-core", d
    if action == "uninstall-check":
        st = status_data(env)
        owned = [n for n in st["nodes"]
                 if node_file(env, n).is_file()
                 and has_owned(node_file(env, n).read_text(
                     encoding="utf-8", errors="replace"))]
        refs = {"marked_nodes": st["marked_nodes"], "domains": st["domains"],
                "landing_nodes": sorted(st["landing_nodes"]),
                "owned_in_nodes": owned,
                "feeder_config": st["feeder"]["config_present"]}
        can = not (refs["marked_nodes"] or refs["domains"]
                   or refs["landing_nodes"] or owned
                   or refs["feeder_config"])
        d = {"can_uninstall": can, "references": refs,
             "installed": st["installed"], "registered": st["registered"],
             "home": st["home"],
             "hint": ("无引用，可安全卸载 warp-core" if can else
                      "先 hy2-cli warp cleanup 清理引用回直连，再卸载 warp-core")}
        if not can:
            raise WarpError("CONFLICT", d["hint"], EXIT_FAIL, d)
        return EXIT_OK, "OK", d["hint"], d
    if action == "watchdog":
        sub = args.value or "status"
        if sub == "status":
            d = watchdog_status(env)
            return EXIT_OK, "OK", f"watchdog running={d['running']} " \
                f"current={d['current']} healthy={d['healthy']}", d
        if sub == "stop":
            _watchdog_stop(env)
            return EXIT_OK, "OK", "watchdog 已停", watchdog_status(env)
        if sub == "start":
            data = load_state(env)
            if not is_active(data) or not data["fail_open"]:
                raise WarpError("CONFLICT",
                                "WARP 未启用或 fail-open 已关，watchdog 不需要运行",
                                EXIT_CONFLICT)
            return EXIT_OK, "OK", "watchdog 已启动", \
                _watchdog_sync(env, data, True)
        raise WarpError("INVALID_ARGUMENT",
                        "warp watchdog 需要 status|start|stop", EXIT_USAGE)
    if action == "prune-node":
        return EXIT_OK, "OK", "已摘引用", prune_node(env, args.target)
    if action == "validate-listen":
        addr = validate_listen_addr(args.target)
        return EXIT_OK, "OK", "ok", {"listen": addr}
    raise WarpError("INVALID_ARGUMENT",
                    "warp 需要 status|ensure|reconcile|mark|landing|domain|fail-open|"
                    "landing-failover|auto-install|cleanup|uninstall-check|"
                    "watchdog|rotate|menu", EXIT_USAGE)


def prune_node(env, name):
    """删节点后摘标记/落地引用并同步拥有段（不依赖 warp-core 在线生成）。"""
    if not env.state_path.exists():
        return {"pruned": False}
    data = load_state(env)
    if name not in data["marked_nodes"] and name not in data["landing_nodes"] \
            and name not in data["pending_nodes"]:
        return {"pruned": False}
    data["marked_nodes"] = [m for m in data["marked_nodes"] if m != name]
    data["pending_nodes"] = [m for m in data["pending_nodes"] if m != name]
    data["landing_nodes"].pop(name, None)
    save_state(env, data)  # 先摘引用落盘；同步拥有段失败不回滚引用摘除
    try:
        report = apply_state(env, data)
    except WarpError as ex:
        return {"pruned": True, "apply_error": ex.message}
    return {"pruned": True, **report}


def _yn(v):
    return "是" if v else "否"

def _onoff(v):
    return "开" if v else "关"

# 配色沿用面板主菜单变量 (hy2-panel-b.sh): RED/GREEN/YELLOW/BLUE(青)/PLAIN
RED = "\033[31m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
BLUE = "\033[36m"
PLAIN = "\033[0m"


def _c(color, text):
    return f"{color}{text}{PLAIN}"


def _state_word(ok, yes, no, bad=RED):
    """正常绿、异常红/黄，一眼分清。"""
    return _c(GREEN, yes) if ok else _c(bad, no)


def _ip_word(ip, missing="未测到"):
    return _c(BLUE, ip) if ip else _c(YELLOW, missing)


def _egress_label(st, node):
    """节点当前出口的人话标签（带色），列表选择与状态页共用。"""
    if node in (st.get("landing_nodes") or {}):
        return _c(BLUE, "落地出口")
    if node in (st.get("marked_nodes") or []):
        if (st.get("selector") or {}).get("direct"):
            return _c(RED, "WARP⚠当前直连")
        return _c(GREEN, "WARP")
    if node in (st.get("pending_nodes") or []):
        return _c(YELLOW, "WARP 待定 (当前直连)")
    return "直连"


def print_warp_status(st):
    # 样式照面板服务端主菜单: 标题 / 分隔线 / 编号带点 / 括号说明
    # 配色: 绿=正常 黄=警告/未测到 红=异常 青=IP/标题，不白字一片
    eg = st.get("egress") or {}
    print(f"\n  {_c(BLUE, 'WARP 管理')} (标记节点走 WARP 出口, 其余走原出口)")
    print("  ----------------------")
    print(f"  状态: {_state_word(st['installed'], '已安装', '未安装', YELLOW)} · "
          f"{_state_word(st['registered'], '已注册', '未注册', YELLOW)} · "
          f"{_state_word(st['enabled'], '已启用', '未启用', YELLOW)}")
    print(f"  当前 WARP 出口 IP: {_ip_word(eg.get('warp_ip'))}"
          + (f" ({_state_word(eg['warp_on'] == 'on', 'warp=on', 'warp=off')}"
             + (f", {eg['warp_loc']}/{eg['warp_colo']}" if eg.get("warp_loc") else "")
             + ")" if eg.get("warp_ip") else
             f" ({eg.get('warp_probe_error') or '未实测'})"))
    if st.get("marked_nodes") or st.get("domains"):
        print(f"  标记节点实际出口 IP: {_ip_word(eg.get('actual_ip'))}"
              + (f" ({_state_word(eg['actual_warp'] == 'on', 'warp=on', 'warp=off')})"
                 if eg.get("actual_ip") else
                 f" ({eg.get('actual_probe_error') or '未实测'})")
              + (_c(RED, "  ⚠ 不是 WARP，当前走直连")
                 if eg.get("actual_warp") == "off" else ""))
    print(f"  上次 WARP 出口 IP: {_ip_word(eg.get('previous_warp_ip'), '无记录')}")
    print(f"  原出口 IP（直连）: {_ip_word(eg.get('direct_ip'))}"
          + ("" if eg.get("direct_ip") else
             f" ({eg.get('direct_probe_error') or '未实测'})"))
    lr = eg.get("last_rotate") or {}
    if lr:
        print(f"  上次换 IP: {_ip_word(lr.get('before_ip'), '?')} -> "
              f"{_ip_word(lr.get('after_ip'), '?')} ({lr.get('at') or ''})")
    print(f"  转发内核: {_c(BLUE, st.get('feeder_kernel') or st.get('feeder_kernel_configured') or 'sing-box')}"
          + (f" ({st['feeder'].get('binary')})"
             if (st.get('feeder') or {}).get('binary') else ""))
    print(f"  走 WARP 的节点: "
          f"{_c(GREEN, ', '.join(st['marked_nodes'])) if st['marked_nodes'] else '无'}")
    if st.get("pending_nodes"):
        print(f"  待定节点 (当前直连): {_c(YELLOW, ', '.join(st['pending_nodes']))}")
    print(f"  走 WARP 的域名: "
          f"{_c(BLUE, ', '.join(st['domains'])) if st['domains'] else '无'}")
    print(f"  落地节点: "
          f"{_c(BLUE, ', '.join(sorted(st['landing_nodes']))) if st['landing_nodes'] else '无'}")
    # 有标记却没在跑 = 异常红；没启用时未运行只是黄
    feeder_bad = RED if st.get("marked_nodes") else YELLOW
    print(f"  WARP 坏时回直连: {_state_word(st['fail_open'], '开', '关', YELLOW)} · "
          f"自动安装: {_state_word(st['auto_install'], '开', '关', YELLOW)} · "
          f"转发进程: {_state_word(st['feeder']['running'], '运行中', '未运行', feeder_bad)} · "
          f"健康监测: {_state_word(st['watchdog']['running'], '运行中', '未运行', feeder_bad)}")
    sel = st.get("selector") or {}
    if sel.get("direct"):
        print(f"  {_c(RED, '⚠ 出口开关当前在直连 (' + str(sel.get('now')) + ')，标记流量没走 WARP')}")
    for w in st["warnings"]:
        print(f"  {_c(RED if '⚠' in w else YELLOW, '提示:')} "
              f"{_c(RED, w) if '⚠' in w else w}")


_ORIG_INPUT = builtins.input


def _menu_input(prompt=""):
    """逐字节读一行: Python input() 的缓冲会把管道里后续行整块吞掉,
    返回上级 bash 菜单时输入就没了 (逐菜单模拟实测)。EOF 抛 EOFError。"""
    if builtins.input is not _ORIG_INPUT:
        return builtins.input(prompt)  # 测试/嵌入方 mock 了 input 时尊重它
    if prompt:
        sys.stdout.write(prompt); sys.stdout.flush()
    buf = bytearray()
    while True:
        ch = os.read(0, 1)
        if not ch:
            if buf:
                break
            raise EOFError
        if ch == b"\n":
            break
        buf += ch
    return buf.decode("utf-8", "replace").rstrip("\r")


def _pick_from_list(title, rows, empty_msg):
    """编号列表选择（不手打名字）：rows=[(值, 显示后缀)]，0/q 返回 None，
    选错重问，EOF 上抛给菜单退出。空列表明说后返回 None，不卡输入。"""
    if not rows:
        print(f"  {_c(YELLOW, empty_msg)}")
        return None
    print(f"\n  {_c(BLUE, title)}")
    print("  ----------------------")
    for i, (value, suffix) in enumerate(rows, 1):
        print(f"  {_c(GREEN, f'{i}.')} {value}" + (f"  {suffix}" if suffix else ""))
    print(f"  {_c(GREEN, '0.')} 返回")
    print("  ----------------------")
    while True:
        choice = _menu_input(f"请选择 [0-{len(rows)}]: ").strip()
        if choice in ("0", "q", "Q"):
            return None
        if choice.isdigit() and 1 <= int(choice) <= len(rows):
            return rows[int(choice) - 1][0]
        print(_c(YELLOW, f"无效的选项: '{choice}' (输入 1-{len(rows)} 选择, 0 返回)"))


def _pick_node(st, env, title, only=None, empty_msg="没有节点可选"):
    """列节点编号选，带当前出口状态；only 给定则只列这些节点。"""
    nodes = only if only is not None else (st.get("nodes") or list_nodes(env))
    rows = [(n, f"出口: {_egress_label(st, n)}") for n in nodes]
    return _pick_from_list(title, rows, empty_msg)

def warp_menu(env):
    while True:
        st = status_data(env)
        print_warp_status(st)
        print("  ----------------------")
        print(f"  {GREEN}1.{PLAIN} 刷新状态 / IP")
        print(f"  {GREEN}2.{PLAIN} 换 WARP 出口 IP  (换后显示新旧对比)")
        print(f"  {GREEN}3.{PLAIN} 标记节点走 WARP")
        print(f"  {GREEN}4.{PLAIN} 取消标记  (恢复原出口)")
        print(f"  {GREEN}5.{PLAIN} 添加域名走 WARP")
        print(f"  {GREEN}6.{PLAIN} 删除域名")
        print(f"  {GREEN}7.{PLAIN} 设置落地出口  (socks5)")
        print(f"  {GREEN}8.{PLAIN} 取消落地出口")
        print(f"  {GREEN}9.{PLAIN} WARP 坏时回直连  (开关)")
        print(f"  {GREEN}10.{PLAIN} 自动安装  (开关)")
        print(f"  {GREEN}11.{PLAIN} 卸载检查")
        print(f"  {GREEN}12.{PLAIN} 清理全部引用  (全部恢复直连)")
        print(f"  {GREEN}13.{PLAIN} 修复 WARP 出口  (实际没走 WARP 时自动重连/换入口)")
        print(f"  {GREEN}14.{PLAIN} 切换转发内核  (当前 {st.get('feeder_kernel') or st.get('feeder_kernel_configured') or 'sing-box'})")
        print(f"  {GREEN}0.{PLAIN} 返回")
        print("  ----------------------")
        try:
            choice = _menu_input("请输入选项 [0-14]: ").strip()
        except EOFError:
            print()
            return EXIT_OK
        try:
            def run(action, target="", value=""):
                a = argparse.Namespace(action=action, target=target,
                                       value=value, user="", password="",
                                       no_restart=False)
                rc, _code, msg, data = cmd_warp(env, a)
                # 失败红字、带 ⚠ 警告黄/红字, 不许丢返回码假报绿 (FED-001/1)
                print(_c(RED if rc != 0 else
                         YELLOW if "⚠" in msg else GREEN, msg))
                for w in ((data or {}).get("warp") or {}).get("warnings") or []:
                    if "⚠" in w and w not in msg:
                        print(_c(RED, "  " + w))
            if choice in ("0", "q", "exit"):
                return EXIT_OK
            elif choice == "1":
                continue
            elif choice == "2":
                if _menu_input("确认换 WARP 出口 IP? [y/N]: ").strip().lower() == "y":
                    run("rotate")
                else:
                    print("已取消")
            elif choice == "3":
                node = _pick_node(st, env, "选择要标记走 WARP 的节点",
                                  empty_msg="还没有节点，先去多节点管理新增节点")
                if node:
                    run("mark", node, "on")
            elif choice == "4":
                node = _pick_node(st, env, "选择要取消标记的节点 (恢复原出口)",
                                  only=st.get("marked_nodes") or [],
                                  empty_msg="没有走 WARP 的节点，无需取消标记")
                if node:
                    run("mark", node, "off")
            elif choice == "5":
                # 新域名只能手打；0/空取消
                domain = _menu_input("要走 WARP 的域名 (0 返回): ").strip()
                if domain and domain != "0":
                    run("domain", domain, "add")
            elif choice == "6":
                domain = _pick_from_list(
                    "选择要删除的域名",
                    [(d, "") for d in st.get("domains") or []],
                    "没有走 WARP 的域名，无需删除")
                if domain:
                    run("domain", domain, "remove")
            elif choice == "7":
                node = _pick_node(st, env, "选择要设置落地出口的节点",
                                  empty_msg="还没有节点，先去多节点管理新增节点")
                if node:
                    # 落地地址是新值只能手打；0/空取消
                    addr = _menu_input("落地 socks5 host:port (0 返回): ").strip()
                    if addr and addr != "0":
                        run("landing", node, addr)
            elif choice == "8":
                node = _pick_node(st, env, "选择要取消落地出口的节点",
                                  only=sorted(st.get("landing_nodes") or {}),
                                  empty_msg="没有设置落地出口的节点，无需取消")
                if node:
                    run("landing", node, "off")
            elif choice in ("9", "10"):
                cur = st["fail_open"] if choice == "9" else st["auto_install"]
                run("fail-open" if choice == "9" else "auto-install", "",
                    "off" if cur else "on")
            elif choice == "11":
                run("uninstall-check")
            elif choice == "13":
                run("recover")
            elif choice == "14":
                cur = st.get("feeder_kernel") or st.get("feeder_kernel_configured") or "sing-box"
                pick = _pick_from_list(
                    "选择转发内核 (迁移失败自动回退)",
                    [("xray", "X 内核" + ("  当前" if cur == "xray" else "")),
                     ("singbox", "sing-box" + ("  当前" if cur != "xray" else ""))],
                    "无可选内核")
                if pick:
                    run("feeder-kernel", "", pick)
            elif choice == "12":
                if _menu_input("确认清理全部 WARP 引用回直连? [y/N]: ").strip().lower() == "y":
                    run("cleanup")
                else:
                    print("已取消")
            else:
                print(_c(YELLOW, f"无效选项 {choice}"))
        except WarpError as ex:
            print(_c(RED, f"错误[{ex.code}]: {ex.message}"))
        except EOFError:
            print()
            return EXIT_OK


def build_parser():
    p = argparse.ArgumentParser(prog="hy2 warp", description=__doc__)
    p.add_argument("--json", action="store_true")
    p.add_argument("--no-restart", action="store_true",
                   help="只写配置不重启节点（测试/批量）")
    sub = p.add_subparsers(dest="action")
    for name in ("status", "ensure", "reconcile", "cleanup", "uninstall-check", "rotate", "recover", "menu"):
        sub.add_parser(name)
    sp = sub.add_parser("mark")
    sp.add_argument("target"); sp.add_argument("value", choices=["on", "off"])
    sp = sub.add_parser("pending")
    sp.add_argument("target"); sp.add_argument("value", choices=["on", "off"])
    sp = sub.add_parser("landing")
    sp.add_argument("target"); sp.add_argument("value")
    sp.add_argument("--user", default=""); sp.add_argument("--password", default="")
    sp = sub.add_parser("domain")
    sp.add_argument("value", choices=["add", "remove", "list"])
    sp.add_argument("target", nargs="?", default="")
    sp = sub.add_parser("feeder-kernel")
    sp.add_argument("value", choices=["xray", "singbox", "sing-box"])
    sp = sub.add_parser("feeder-switch")
    sp.add_argument("value", choices=["warp", "direct"])
    sub.add_parser("feeder-watchdog")
    for name in ("fail-open", "landing-failover", "auto-install"):
        sp = sub.add_parser(name)
        sp.add_argument("value", choices=["on", "off"])
    sp = sub.add_parser("watchdog")
    sp.add_argument("value", nargs="?", default="status",
                    choices=["status", "start", "stop"])
    sp = sub.add_parser("prune-node")
    sp.add_argument("target")
    sp = sub.add_parser("validate-listen")
    sp.add_argument("target")
    for sp in sub.choices.values():
        sp.add_argument("--json", action="store_true", default=argparse.SUPPRESS)
        sp.add_argument("--no-restart", action="store_true",
                        default=argparse.SUPPRESS)
    return p


def main(argv=None, env=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    json_out = "--json" in argv
    env = env or Env()
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
        if not args.action:
            raise WarpError("INVALID_ARGUMENT",
                            "warp 需要 status|ensure|reconcile|recover|mark|landing|domain|"
                            "fail-open|landing-failover|auto-install|cleanup|rotate|recover|"
                            "uninstall-check|watchdog|menu", EXIT_USAGE)
        if args.action == "menu":
            return warp_menu(env)
        rc, code, message, data = cmd_warp(env, args)
    except WarpError as ex:
        rc, code, message, data = ex.rc, ex.code, ex.message, ex.data
    except Exception as ex:  # 不抛 traceback, 走 JSON 信封
        rc, code, message, data = EXIT_FAIL, "INTERNAL", \
            f"内部错误: {type(ex).__name__}: {ex}", None
    except SystemExit as ex:  # argparse 参数错
        if json_out:
            print(json.dumps({"ok": False, "code": "INVALID_ARGUMENT",
                              "message": "参数错误（--help 查看用法）",
                              "data": None, "meta": META},
                             ensure_ascii=False))
            return EXIT_USAGE
        return int(ex.code or EXIT_USAGE)
    if json_out:
        print(json.dumps({"ok": rc == 0, "code": code, "message": message,
                          "data": data, "meta": META}, ensure_ascii=False))
    else:
        if rc == 0:
            print(message)
            if isinstance(data, dict) and data:
                print(json.dumps(data, ensure_ascii=False, indent=2))
        else:
            print(f"错误[{code}]: {message}", file=sys.stderr)
    return rc


if __name__ == "__main__":
    sys.exit(main())

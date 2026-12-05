#!/usr/bin/env bash
# kctl.sh —— hysteria2-core 的统一 CLI 薄适配层（PCC Core CLI v1.0）
#
# 设计约束（严格遵守）：
#   * 本文件**不实现**任何配置生成 / 证书 / 服务控制逻辑；
#   * 只做三件事：参数校验 → 读本项目已有产物/系统状态（写命令转交面板既有函数）→ 输出 JSON；
#   * 绝不 source hy2-panel*.sh / fast-hy2.sh（它们末尾直接 main "$@"）：
#     写命令以**独立进程 + 机器入口**调用 `hy2-panel-b.sh __node_create|__node_delete|__config_validate`
#     （机器入口不打印 banner、不写 catmihy2、不进交互菜单，复用 create_server_config /
#      node_delete_core / validate_node_cfg 等既有实现）；
#   * HY2 只有服务端写能力（节点级）；客户端 / 服务控制仍为 UNSUPPORTED。
#
# ★ 可 source 约束（V-66 / V-67 / V-68）：
#   本文件允许被外部脚本 source 后调用 main()，因此必须做到
#     (a) 顶层**不产生任何变量赋值或 shell 选项变更**，只定义函数；
#     (b) main() 自行保存/恢复 $- 与 pipefail，结束时不污染调用方；
#     (c) _json_fail 只 return 不 exit（sourced 时 exit 会杀掉调用方 shell），
#         进程退出码由「直接执行时脚本状态 = main 的返回值」保证。
#   验证方式：
#     bash -c 'source ./kctl.sh; main version --json; echo rc=$?; echo flags=$-'
#     bash -c 'source ./kctl.sh; source ./kctl.sh; echo survived'
#
# 用法：
#   kctl.sh version [--json]
#   kctl.sh capabilities [--json]
#   kctl.sh status [--json]
#   kctl.sh service status [--json]
#   kctl.sh service start|stop|restart          -> UNSUPPORTED
#   kctl.sh server nodes [--json]               -> 节点列表 (只读)
#   kctl.sh server node create --name N --port P (--domain D | --cert C --key K) [--obfs PW] [--bandwidth up:down] [--json]
#   kctl.sh server node delete --name N [--json]        （幂等；备份到 /tmp/hy2-node-del-bak）
#   kctl.sh server node remove --name N [--json]        （delete 的别名）
#   kctl.sh server config validate --name N [--json]    -> {ok, errors[]}
#   kctl.sh client *                            -> UNSUPPORTED
#
# 参数入口（面板侧）：hy2-panel-b.sh server | client | (无参数=主菜单)；catmihy2 会透传参数。
#
# 退出码：0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 8 超时 / 1 内部

# ------------------------------------------------------------------ 输出
# 注意：_KCTL_PROJECT / _KCTL_SCHEMA 由 main() 以 local 形式提供（bash 动态作用域）；
# 若本函数在 main() 之外被调用（sourced 后手工触发），用兜底默认值，不依赖全局变量。
_json_fail() {  # $1=code $2=message $3=data(json或空) $4=返回码
  local code="$1" msg="$2" data="${3:-null}" rc="${4:-1}"
  python3 - "$code" "$msg" "$data" "${_KCTL_PROJECT:-hysteria2}" "${_KCTL_SCHEMA:-1}" <<'PY'
import json, sys
code, msg, data, project, schema = sys.argv[1:6]
try:
    d = json.loads(data) if data and data != "null" else None
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": False, "code": code, "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project},
}, ensure_ascii=False) + "\n")
PY
  # ★ 绝不 exit：被 source 时 exit 会把调用方 shell 一起干掉。
  #   这里只 return，退出码由 main() 末尾统一 return（直接执行时即脚本退出码）。
  return "$rc"
}

_json_ok() {  # $1=data(json) $2=message
  python3 - "$1" "${2:-}" "${_KCTL_PROJECT:-hysteria2}" "${_KCTL_SCHEMA:-1}" <<'PY'
import json, sys
data, msg, project, schema = sys.argv[1:5]
try:
    d = json.loads(data)
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": True, "code": "OK", "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project},
}, ensure_ascii=False) + "\n")
PY
}

_human() {
  python3 - "$1" <<'PY'
import json, sys
doc = json.loads(sys.argv[1])
d = doc.get("data")
if not doc.get("ok"):
    print(f"错误[{doc['code']}]: {doc.get('message','')}", file=sys.stderr)
    sys.exit(0)
if isinstance(d, dict):
    for k, v in d.items():
        if isinstance(v, (dict, list)):
            print(f"{k}:")
            print(json.dumps(v, ensure_ascii=False, indent=2))
        else:
            print(f"{k}: {v}")
elif isinstance(d, list):
    for it in d:
        print(json.dumps(it, ensure_ascii=False) if not isinstance(it, str) else it)
PY
}

_kctl_emit() {  # $1=json-string $2=message
  # JSON 由 main() 以 local 提供；main() 之外调用时默认人类可读输出
  if [[ "${JSON:-0}" == "1" ]]; then _json_ok "$1" "${2:-}"; else _human "$(_json_ok "$1" "${2:-}")"; fi
}

# ------------------------------------------------------------------ 路径发现
# 路径均通过 main() 的 local _KCTL_SCRIPT_DIR 动态获得，无顶层副作用。
_kctl_bin_path() {
  local c
  for c in "${HY2_ROOT:+$HY2_ROOT/hysteria}" /usr/local/bin/hysteria /usr/bin/hysteria; do
    [[ -n "${c:-}" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  command -v hysteria 2>/dev/null || true
}

_kctl_version_file() {
  local c
  for c in "${HY2_ROOT:+$HY2_ROOT/VERSION}" "${_KCTL_SCRIPT_DIR:-}/VERSION" /root/catmi/hy2/VERSION /opt/hysteria/VERSION /etc/hysteria/VERSION; do
    [[ -n "${c:-}" && -f "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

_kctl_is_installed() {
  local b; b="$(_kctl_bin_path)"
  [[ -n "$b" ]] && return 0
  compgen -G "/etc/hysteria/*.yaml" >/dev/null 2>&1 && return 0
  return 1
}

# ------------------------------------------------------------------ version
_kctl_cmd_version() {
  local ver="unknown" core="unknown" installed="false"
  local vf
  if vf="$(_kctl_version_file)"; then
    ver="$(head -n1 "$vf" 2>/dev/null)"
    [[ -z "$ver" ]] && ver="unknown"
  fi
  local b
  if b="$(_kctl_bin_path)"; then
    [[ -n "$b" ]] && core="$("$b" version 2>/dev/null | head -n1)"
    [[ -z "$core" ]] && core="unknown"
  fi
  if _kctl_is_installed; then installed="true"; fi
  _kctl_emit "$(python3 - "$_KCTL_PROJECT" "$ver" "$core" "$_KCTL_SCHEMA" "$installed" <<'PY'
import json, sys
p, v, c, s, inst = sys.argv[1:6]
print(json.dumps({"project": p, "project_version": v, "core_version": c,
                  "schema": int(s), "installed": inst == "true"}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ capabilities
_kctl_cmd_capabilities() {
  local reason="HY2 由 SSH 手工管理，PCC 仅只读"
  _kctl_emit "$(python3 - "$_KCTL_SCHEMA" "$reason" <<'PY'
import json, sys
schema = int(sys.argv[1]); reason = sys.argv[2]
ro = {"supported": False, "reason": reason, "isolated": False}
iso = "HY2 没有来源/订阅概念：节点就是 /etc/hysteria/<name>.yaml，不按来源隔离（isolated 恒为 false）"
cmds = {
    "version": {"supported": True, "since": 1},
    "status": {"supported": True, "since": 1},
    "capabilities": {"supported": True, "since": 1},
    "service.status": {"supported": True, "since": 1},
    "server.nodes": {"supported": True, "since": 2, "isolated": False, "isolation": iso},
    "server.node.create": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": ["--name", "--domain", "--cert", "--key", "--port",
                    "--obfs", "--bandwidth"],
        "note": "复用面板 create_server_config / node_add_noninteractive；创建后不启停服务",
    },
    "server.node.delete": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": ["--name"], "idempotent": True,
        "note": "复用 node_delete_core；先备份到 /tmp/hy2-node-del-bak 再删",
    },
    "server.node.remove": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": ["--name"], "alias_of": "server.node.delete",
    },
    "server.config.validate": {
        "supported": True, "since": 2, "isolated": False, "isolation": iso,
        "options": ["--name"], "note": "包装 validate_node_cfg，返回 {ok, errors[]}",
    },
    "service.start": ro, "service.stop": ro, "service.restart": ro,
    "client.list": ro, "client.import": ro, "client.remove": ro,
    "client.check": ro, "client.apply": ro,
    # 旧版泛化键：不再单独支持，保留键位以兼容只读方
    "server.node": {"supported": False, "isolated": False,
                    "reason": "请用 server nodes / server node create|delete / server config validate"},
}
print(json.dumps({
    "schema": schema, "role": "server",
    # 面板入口：无参数=主菜单，带角色参数直达（PCC 从内核入口点进来不再二次选择）
    "entrypoints": {
        "menu": "hy2-panel-b.sh",
        "server": "hy2-panel-b.sh server",
        "client": "hy2-panel-b.sh client",
        "shortcut": "catmihy2 [server|client]",
    },
    "commands": cmds,
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ status (service + nodes)
_kctl_cmd_status() {
  _kctl_emit "$(python3 <<'PY'
import json, subprocess, glob, os, shutil

def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=8)
        return r.stdout.strip(), r.returncode, r.stderr.strip()
    except Exception as e:
        return "", 1, str(e)

# service
active, rc, err = run(["systemctl", "is-active", "hysteria-server.service"])
if rc != 0:
    if "Failed to connect" in err or "not been booted" in err:
        active = "unknown"
    else:
        active = active or "inactive"
enabled, rc2, _ = run(["systemctl", "is-enabled", "hysteria-server.service"])
if rc2 != 0:
    enabled = enabled or "unknown"

out, rc3, _ = run(["systemctl", "list-units", "--all", "--plain", "hysteria-server@*"])
instances = []
if rc3 == 0:
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0].startswith("hysteria-server@") and parts[0].endswith(".service"):
            instances.append(parts[0])
instances = sorted(set(instances))

# nodes
nodes = []
for path in sorted(glob.glob("/etc/hysteria/*.yaml")):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except Exception:
        continue
    listen = ""
    sni = ""
    for raw in text.splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("listen:"):
            listen = s.split(":", 1)[1].strip().strip('"').strip("'")
        if s.startswith("sni:") and not sni:
            sni = s.split(":", 1)[1].strip().strip('"').strip("'")
    nodes.append({"name": os.path.splitext(os.path.basename(path))[0],
                  "file": path, "listen": listen, "sni": sni})

# installed
bin_found = False
hy2_root = os.environ.get("HY2_ROOT", "")
cands = []
if hy2_root:
    cands.append(os.path.join(hy2_root, "hysteria"))
cands += ["/usr/local/bin/hysteria", "/usr/bin/hysteria"]
for c in cands:
    if c and os.path.isfile(c) and os.access(c, os.X_OK):
        bin_found = True
        break
if not bin_found:
    try:
        if shutil.which("hysteria"):
            bin_found = True
    except Exception:
        pass
config_found = bool(glob.glob("/etc/hysteria/*.yaml"))
installed = bin_found or config_found

data = {
    "installed": installed,
    "service": {
        "primary": "hysteria-server.service",
        "active": active,
        "enabled": enabled,
        "instances": instances,
    },
    "nodes": nodes,
}
print(json.dumps(data, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ service
_kctl_cmd_service_status() {
  _kctl_emit "$(python3 <<'PY'
import json, subprocess, glob, os, shutil

def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=8)
        return r.stdout.strip(), r.returncode, r.stderr.strip()
    except Exception as e:
        return "", 1, str(e)

active, rc, err = run(["systemctl", "is-active", "hysteria-server.service"])
if rc != 0:
    if "Failed to connect" in err or "not been booted" in err:
        active = "unknown"
    else:
        active = active or "inactive"
enabled, rc2, _ = run(["systemctl", "is-enabled", "hysteria-server.service"])
if rc2 != 0:
    enabled = enabled or "unknown"

out, rc3, _ = run(["systemctl", "list-units", "--all", "--plain", "hysteria-server@*"])
instances = []
if rc3 == 0:
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0].startswith("hysteria-server@") and parts[0].endswith(".service"):
            instances.append(parts[0])
instances = sorted(set(instances))

bin_found = False
hy2_root = os.environ.get("HY2_ROOT", "")
cands = []
if hy2_root:
    cands.append(os.path.join(hy2_root, "hysteria"))
cands += ["/usr/local/bin/hysteria", "/usr/bin/hysteria"]
for c in cands:
    if c and os.path.isfile(c) and os.access(c, os.X_OK):
        bin_found = True
        break
if not bin_found:
    try:
        if shutil.which("hysteria"):
            bin_found = True
    except Exception:
        pass
config_found = bool(glob.glob("/etc/hysteria/*.yaml"))
installed = bin_found or config_found

data = {
    "installed": installed,
    "service": {
        "primary": "hysteria-server.service",
        "active": active,
        "enabled": enabled,
        "instances": instances,
    },
}
print(json.dumps(data, ensure_ascii=False))
PY
)" "ok"
}

_kctl_cmd_service() {
  local op="${1:-status}"
  case "$op" in
    status) _kctl_cmd_service_status ;;
    start|stop|restart)
      _json_fail UNSUPPORTED "PCC 不接管 HY2 服务控制（HY2 由 SSH 手工管理）" "null" 3 ;;
    *) _json_fail INVALID_ARGUMENT "未知操作: $op" "null" 2 ;;
  esac
}

# ------------------------------------------------------------------ server (只读 + 节点写)
# 节点目录: 生产 /etc/hysteria；设置 HY2_ROOT 时映射为 $HY2_ROOT/etc/hysteria（伪根测试）
_kctl_etc_dir() {
  if [[ -n "${HY2_ROOT:-}" ]]; then printf '%s/etc/hysteria' "$HY2_ROOT"; else printf '/etc/hysteria'; fi
}

_kctl_cmd_server_nodes() {
  local etc; etc="$(_kctl_etc_dir)"
  _kctl_emit "$(python3 - "$etc" <<'PY'
import glob, json, os, subprocess, sys

etc = sys.argv[1]

def run(cmd, timeout=5):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip()
    except Exception:
        return ""

def cert_domain(crt):
    if not crt or not os.path.isfile(crt):
        return ""
    out = run(["openssl", "x509", "-in", crt, "-noout", "-ext", "subjectAltName"])
    for part in out.replace("\n", ",").split(","):
        part = part.strip()
        if part.startswith("DNS:"):
            return part[4:].strip().lower()
    out = run(["openssl", "x509", "-in", crt, "-noout", "-subject"])
    if "CN" in out:
        cn = out.split("CN", 1)[1].lstrip(" =").split(",")[0].strip()
        if cn:
            return cn.lower()
    return ""

nodes = []
for path in sorted(glob.glob(os.path.join(etc, "*.yaml"))):
    base = os.path.basename(path)[:-5]
    name = "default" if base == "config" else base
    listen = sni = cert = ""
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except Exception:
        text = ""
    for raw in text.splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if s.startswith("listen:") and not listen:
            listen = s.split(":", 1)[1].strip().strip('"').strip("'")
        elif s.startswith("sni:") and not sni:
            sni = s.split(":", 1)[1].strip().strip('"').strip("'")
        elif s.startswith("cert:") and not cert:
            cert = s.split(":", 1)[1].strip().strip('"').strip("'")
    if not sni:
        sni = cert_domain(cert)
    unit = "hysteria-server.service" if name == "default" else "hysteria-server@%s.service" % name
    state = run(["systemctl", "is-active", unit]) or "unknown"
    if state not in ("active", "inactive", "failed", "activating", "deactivating"):
        state = "unknown"
    nodes.append({
        "name": name,
        "file": path,
        "listen": listen,
        "sni": sni,
        "protocol": "hysteria2",          # HY2 服务端只有 hysteria2 一种协议
        "state": state,
        "active": state == "active",
        "unit": unit,
    })
nodes.sort(key=lambda n: (n["name"] != "default", n["name"]))   # default 恒在首位（与面板一致）
print(json.dumps({"count": len(nodes), "nodes": nodes}, ensure_ascii=False))
PY
)" "ok"
}

_kctl_require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    _json_fail PERMISSION "该命令需要 root 权限（HY2 节点写在 /etc/hysteria）" "null" 6
    return 6
  fi
  return 0
}

# 写命令的前置: 本机必须已安装 HY2（有内核或 /etc/hysteria/*.yaml），否则拒绝。
# 伪根（HY2_ROOT，回归测试）放行。这样在"没装 HY2 的机器"上 kctl 写命令
# 直接 exit 7，不会去拉起面板脚本。
_kctl_require_installed() {
  if [[ -n "${HY2_ROOT:-}" ]] || _kctl_is_installed; then return 0; fi
  _json_fail MISSING_DEPENDENCY "本机未检测到 HY2 安装（无 hysteria 二进制且 /etc/hysteria/*.yaml 不存在）" "null" 7
  return 7
}

# 调用面板的机器入口: $1=__子命令, 其余=选项
#   结果: _HY2_PAYLOAD(最后一行 JSON) / _HY2_RC / _HY2_ERRLOG(面板 stderr 尾部)
_hy2_machine_call() {
  local sub="$1"; shift
  _HY2_PAYLOAD=""; _HY2_RC=1; _HY2_ERRLOG=""

  local panel="${_KCTL_SCRIPT_DIR:-.}/hy2-panel-b.sh"
  if [[ ! -f "$panel" ]]; then
    _HY2_ERRLOG="缺少 hy2-panel-b.sh (应在 ${_KCTL_SCRIPT_DIR:-.}/)"
    return 7
  fi
  # 版本闸门: 老版面板不认机器入口，会被当成"无参数"进交互主菜单（取 flock/写快捷方式）。
  # 先静态确认机器入口存在，绝不把老面板拉起来。
  if ! grep -q '__HY2_JSON__' "$panel" 2>/dev/null; then
    _HY2_ERRLOG="hy2-panel-b.sh 版本过旧: 不支持机器入口（需要含 __HY2_JSON__ 的 2.1.6+ 面板）"
    return 7
  fi
  local errf out rc
  errf="$(mktemp 2>/dev/null || printf '/tmp/.kctl-hy2-%s.err' "$$")"
  # 超时保护: 有 coreutils timeout 就限 120s，避免面板异常时挂住 PCC
  local -a _pre=()
  command -v timeout >/dev/null 2>&1 && _pre=(timeout 120)
  # HY2_ETC / INSTALL_DIR 为空时面板用生产默认值（/etc/hysteria、/root/catmi/hy2）
  out=$(HY2_ETC="${_HY2_ETC:-}" \
        INSTALL_DIR="${_HY2_INSTALL_DIR:-}" \
        HY2_PANEL_LOCK="${_HY2_PANEL_LOCK:-/tmp/hy2-panel-machine.lock}" \
        "${_pre[@]}" bash "$panel" "$sub" "$@" 2>"$errf"); rc=$?
  _HY2_RC="$rc"
  _HY2_ERRLOG="$(tail -n 6 "$errf" 2>/dev/null)"
  [[ $rc -eq 124 ]] && _HY2_ERRLOG="面板机器入口执行超时(120s); stderr 尾部: ${_HY2_ERRLOG}"
  rm -f "$errf"
  _HY2_PAYLOAD="$(printf '%s\n' "$out" | grep -F '__HY2_JSON__' | tail -1 | sed 's/^.*__HY2_JSON__//')"
  return 0
}

_hy2_payload_field() {  # $1=字段名 → 字符串 (JSON 里没有则空)
  printf '%s' "${_HY2_PAYLOAD:-}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); raise SystemExit(0)
v = d.get(sys.argv[1])
print("" if v is None else (json.dumps(v, ensure_ascii=False) if isinstance(v, (list, dict)) else v))' "$1"
}

_kctl_cmd_node_create() {
  local name="" domain="" cert="" key="" port="" obfs="" bw=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)      [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      --domain)    [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--domain 缺少取值" "null" 2; return 2; }; domain="$2"; shift 2 ;;
      --cert)      [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--cert 缺少取值" "null" 2; return 2; }; cert="$2"; shift 2 ;;
      --key)       [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--key 缺少取值" "null" 2; return 2; }; key="$2"; shift 2 ;;
      --port)      [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--port 缺少取值" "null" 2; return 2; }; port="$2"; shift 2 ;;
      --obfs)      [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--obfs 缺少取值" "null" 2; return 2; }; obfs="$2"; shift 2 ;;
      --bandwidth) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--bandwidth 缺少取值" "null" 2; return 2; }; bw="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name' (a-z0-9_- , 1-24 位)" "null" 2; return 2; }
  [[ "$port" =~ ^[0-9]+$ ]] || { _json_fail INVALID_ARGUMENT "缺少或非法 --port: '$port'" "null" 2; return 2; }
  if [[ -n "$cert" || -n "$key" ]]; then
    [[ -n "$cert" && -n "$key" ]] || { _json_fail INVALID_ARGUMENT "--cert 与 --key 必须同时提供" "null" 2; return 2; }
    [[ -z "$domain" ]] || { _json_fail INVALID_ARGUMENT "--domain 与 --cert/--key 二选一" "null" 2; return 2; }
  elif [[ -z "$domain" ]]; then
    _json_fail INVALID_ARGUMENT "需要 --domain（自签证书）或 --cert/--key（已有证书）" "null" 2; return 2
  fi

  _kctl_require_root || return $?
  _kctl_require_installed || return $?

  # 用数组传参: 避免 ${x:+--opt "$x"} 展开后被空白二次分词
  local -a _hargs=(__node_create --name "$name" --port "$port")
  [[ -n "$domain" ]] && _hargs+=(--domain "$domain")
  [[ -n "$cert" ]] && _hargs+=(--cert "$cert" --key "$key")
  [[ -n "$obfs" ]] && _hargs+=(--obfs "$obfs")
  [[ -n "$bw" ]] && _hargs+=(--bandwidth "$bw")
  _hy2_machine_call "${_hargs[@]}"
  local prc=$?
  # _hy2_machine_call 只在缺面板时返回 7; 面板自己的退出码在 _HY2_RC 里
  [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
  if [[ $prc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code; code="$(_hy2_payload_field code)"
    [[ -z "$code" ]] && code="INTERNAL"
    local msg; msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    # 面板 rc: 1 校验/内部, 2 参数, 5 冲突 → 与 kctl 退出码一致
    local rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8          # timeout(1) → 8 超时
    # 注意: 不能用 `A && _json_fail || _json_fail` —— _json_fail 会返回 rc(非0), 会二次输出
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  _kctl_emit "$_HY2_PAYLOAD" "created"
}

_kctl_cmd_node_delete() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }
  [[ "$name" == "default" ]] && { _json_fail CONFLICT "default 节点不通过 kctl 删除（走面板卸载流程）" "null" 5; return 5; }

  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  _hy2_machine_call __node_delete --name "$name"
  local prc=$?
  # _hy2_machine_call 只在缺面板时返回 7; 面板自己的退出码在 _HY2_RC 里
  [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
  if [[ $prc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code; code="$(_hy2_payload_field code)"; [[ -z "$code" ]] && code="INTERNAL"
    local msg; msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    local rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8          # timeout(1) → 8 超时
    # 注意: 不能用 `A && _json_fail || _json_fail` —— _json_fail 会返回 rc(非0), 会二次输出
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  _kctl_emit "$_HY2_PAYLOAD" "deleted"   # 幂等: removed:false 也是 OK/exit 0
}

_kctl_cmd_config_validate() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) [[ $# -ge 2 && -n "$2" ]] || { _json_fail INVALID_ARGUMENT "--name 缺少取值" "null" 2; return 2; }; name="$2"; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2; return 2 ;;
    esac
  done
  [[ -n "$name" ]] || { _json_fail INVALID_ARGUMENT "缺少 --name" "null" 2; return 2; }
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || { _json_fail INVALID_ARGUMENT "节点名非法: '$name'" "null" 2; return 2; }

  _kctl_require_root || return $?
  _kctl_require_installed || return $?
  _hy2_machine_call __config_validate --name "$name"
  local prc=$?
  # _hy2_machine_call 只在缺面板时返回 7; 面板自己的退出码在 _HY2_RC 里
  [[ $prc -ne 7 ]] && prc="${_HY2_RC:-1}"
  if [[ $prc -eq 7 ]]; then
    _json_fail MISSING_DEPENDENCY "缺少依赖: ${_HY2_ERRLOG:-hy2-panel-b.sh}" "null" 7; return 7
  fi
  if [[ $prc -ne 0 || -z "$_HY2_PAYLOAD" ]]; then
    local code; code="$(_hy2_payload_field code)"; [[ -z "$code" ]] && code="INTERNAL"
    local msg; msg="$(_hy2_payload_field message)"
    [[ -z "$msg" ]] && msg="hy2-panel-b.sh 机器入口调用失败 (rc=$prc) ${_HY2_ERRLOG}"
    local rc="$prc"; [[ "$rc" == "0" || -z "$rc" ]] && rc=1
    [[ "$rc" == "124" ]] && rc=8          # timeout(1) → 8 超时
    # 注意: 不能用 `A && _json_fail || _json_fail` —— _json_fail 会返回 rc(非0), 会二次输出
    if ((${#_HY2_PAYLOAD})); then
      _json_fail "$code" "$msg" "$_HY2_PAYLOAD" "$rc"
    else
      _json_fail "$code" "$msg" "null" "$rc"
    fi
    return "$rc"
  fi
  _kctl_emit "$_HY2_PAYLOAD" "ok"     # data.ok = 配置是否合法; 命令本身成功即 exit 0
}

_kctl_server() {
  local sub="${1:-}"; [[ $# -gt 0 ]] && shift || true
  case "$sub" in
    nodes)  _kctl_cmd_server_nodes ;;
    node)
      local op="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$op" in
        create)         _kctl_cmd_node_create "$@" ;;
        delete|remove)  _kctl_cmd_node_delete "$@" ;;
        "") _json_fail INVALID_ARGUMENT "缺少操作: server node {create|delete}" "null" 2 ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server node $op (create|delete)" "null" 2 ;;
      esac ;;
    config)
      local op="${1:-}"; [[ $# -gt 0 ]] && shift || true
      case "$op" in
        validate) _kctl_cmd_config_validate "$@" ;;
        "") _json_fail INVALID_ARGUMENT "缺少操作: server config {validate}" "null" 2 ;;
        *) _json_fail INVALID_ARGUMENT "未知操作: server config $op (validate)" "null" 2 ;;
      esac ;;
    "") _json_fail INVALID_ARGUMENT "缺少子命令: server {nodes|node|config}" "null" 2 ;;
    *) _json_fail INVALID_ARGUMENT "未知 server 子命令: $sub (nodes|node|config)" "null" 2 ;;
  esac
}

# ------------------------------------------------------------------ 分发
main() {
  # ---- 保存调用方 shell 选项：source 后调用 main 不得污染调用方 ----
  local _saved_opts="$-" _saved_pipefail="off"
  [[ -o pipefail ]] && _saved_pipefail="on"

  # ---- 全部状态收敛为本函数的 local（bash 动态作用域，子函数可见）----
  #   这样顶层只有函数定义，source 两次幂等、不改变调用方环境。
  local _KCTL_SCHEMA=1
  local _KCTL_PROJECT="hysteria2"
  local JSON=0
  local _KCTL_SCRIPT_DIR
  _KCTL_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" \
    || _KCTL_SCRIPT_DIR="$PWD"

  # ---- 伪根/测试挂钩（HY2_ROOT）：同时映射节点目录与产物目录，交给面板机器入口 ----
  #   生产不设置 HY2_ROOT 时三者均为空 → 面板用 /etc/hysteria、/root/catmi/hy2 默认值。
  local _HY2_ETC="" _HY2_INSTALL_DIR="" _HY2_PANEL_LOCK=""
  if [[ -n "${HY2_ROOT:-}" ]]; then
    _HY2_ETC="$HY2_ROOT/etc/hysteria"
    _HY2_INSTALL_DIR="$HY2_ROOT/root/catmi/hy2"
    _HY2_PANEL_LOCK="$HY2_ROOT/tmp/hy2-panel-machine.lock"
    mkdir -p "$HY2_ROOT/tmp" 2>/dev/null || true
  fi

  set -u
  set -o pipefail

  # ★ --json 必须在任何可能失败的逻辑**之前**解析
  local _a
  local -a _rest=()
  for _a in "$@"; do
    if [[ "$_a" == "--json" ]]; then JSON=1; else _rest+=("$_a"); fi
  done
  set -- ${_rest[@]+"${_rest[@]}"}

  local CMD="${1:-}"
  shift || true

  local _rc=0
  case "$CMD" in
    version)      _kctl_cmd_version;      _rc=$? ;;
    capabilities) _kctl_cmd_capabilities; _rc=$? ;;
    status)       _kctl_cmd_status;       _rc=$? ;;
    client)
      local sub="${1:-}"; [[ $# -gt 0 ]] && shift || true
      _json_fail UNSUPPORTED "HY2 由 SSH 手工管理，PCC 仅只读 (client${sub:+ $sub})" "null" 3
      _rc=$? ;;
    server)
      _kctl_server "$@"; _rc=$? ;;
    service)
      local op="${1:-status}"; [[ $# -gt 0 ]] && shift || true
      _kctl_cmd_service "$op"; _rc=$? ;;
    ""|-h|--help)
      echo "用法: kctl.sh {version|capabilities|status|client|server|service} [--json]" >&2
      echo "      kctl.sh server {nodes|node create|node delete|config validate} ..." >&2
      if [[ "$JSON" == "1" ]]; then
        _json_fail INVALID_ARGUMENT "缺少命令" "null" 2; _rc=$?
      else
        _rc=2
      fi ;;
    *)
      _json_fail UNSUPPORTED "未知命令: $CMD" "null" 3; _rc=$? ;;
  esac

  # ---- 恢复调用方 shell 选项（sourced 场景 main 结束后不得残留 -u / pipefail）----
  case "$_saved_opts" in
    *u*) set -u ;;
    *)   set +u ;;
  esac
  if [[ "$_saved_pipefail" == "on" ]]; then set -o pipefail; else set +o pipefail; fi

  # 直接执行时脚本退出码 = 本返回值；sourced 时返回给调用方而不是 exit。
  return "$_rc"
}

# 只有被直接执行时才进入 dispatch；被 source 时仅定义函数，不改变调用方状态。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

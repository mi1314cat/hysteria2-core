#!/usr/bin/env bash
# kctl.sh —— hysteria2-core 的统一 CLI 薄适配层（PCC Core CLI v1.0）
#
# 设计约束（严格遵守）：
#   * 本文件**不实现**任何配置生成 / 证书 / 服务控制逻辑；
#   * HY2 已被产品决策排除在 PCC 完整管理之外：仅只读查询；
#   * 只做三件事：参数校验 → 读本项目已有产物/系统状态 → 输出 JSON；
#   * 绝不 source hy2-panel*.sh / fast-hy2.sh（它们末尾直接 main "$@"）；
#   * 写操作一律返回 UNSUPPORTED。
#
# 用法：
#   kctl.sh version [--json]
#   kctl.sh capabilities [--json]
#   kctl.sh status [--json]
#   kctl.sh service status [--json]
#   kctl.sh service start|stop|restart   -> UNSUPPORTED
#   kctl.sh client * / server nodes|node -> UNSUPPORTED
#
# 退出码：0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 8 超时 / 1 内部

SCHEMA=1
PROJECT="hysteria2"

# ★ --json 在 main() 内、任何可能失败的逻辑**之前**解析。
# ★ set -u / set -o pipefail 也只在 main() 内开启：本文件允许被外部脚本 source，
#   若放在顶层会把 shell 选项泄漏给调用方，顶层 dispatch 更会在 source 时 exit 掉调用方。
JSON=0

# ------------------------------------------------------------------ 输出
_json_fail() {  # $1=code $2=message $3=data(json或空) $4=exit
  local code="$1" msg="$2" data="${3:-null}" rc="${4:-1}"
  python3 - "$code" "$msg" "$data" "$PROJECT" "$SCHEMA" <<'PY'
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
  exit "$rc"
}

_json_ok() {  # $1=data(json) $2=message
  python3 - "$1" "${2:-}" "$PROJECT" "$SCHEMA" <<'PY'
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

emit() {  # $1=json-string $2=message
  if [[ "$JSON" == "1" ]]; then _json_ok "$1" "${2:-}"; else _human "$(_json_ok "$1" "${2:-}")"; fi
}

# ------------------------------------------------------------------ 路径发现
_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bin_path() {
  local c
  for c in "${HY2_ROOT:+$HY2_ROOT/hysteria}" /usr/local/bin/hysteria /usr/bin/hysteria; do
    [[ -n "${c:-}" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  command -v hysteria 2>/dev/null || true
}

version_file() {
  local c
  for c in "${HY2_ROOT:+$HY2_ROOT/VERSION}" "$_script_dir/VERSION" /root/catmi/hy2/VERSION /opt/hysteria/VERSION /etc/hysteria/VERSION; do
    [[ -n "${c:-}" && -f "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

is_installed() {
  local b; b="$(bin_path)"
  [[ -n "$b" ]] && return 0
  compgen -G "/etc/hysteria/*.yaml" >/dev/null 2>&1 && return 0
  return 1
}

# ------------------------------------------------------------------ version
cmd_version() {
  local ver="unknown" core="unknown" installed="false"
  local vf
  if vf="$(version_file)"; then
    ver="$(head -n1 "$vf" 2>/dev/null)"
    [[ -z "$ver" ]] && ver="unknown"
  fi
  local b
  if b="$(bin_path)"; then
    [[ -n "$b" ]] && core="$("$b" version 2>/dev/null | head -n1)"
    [[ -z "$core" ]] && core="unknown"
  fi
  if is_installed; then installed="true"; fi
  emit "$(python3 - "$PROJECT" "$ver" "$core" "$SCHEMA" "$installed" <<'PY'
import json, sys
p, v, c, s, inst = sys.argv[1:6]
print(json.dumps({"project": p, "project_version": v, "core_version": c,
                  "schema": int(s), "installed": inst == "true"}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ capabilities
cmd_capabilities() {
  local reason="HY2 由 SSH 手工管理，PCC 仅只读"
  emit "$(python3 - "$SCHEMA" "$reason" <<'PY'
import json, sys
schema = int(sys.argv[1]); reason = sys.argv[2]
cmds = {
    "version": {"supported": True, "since": 1},
    "status": {"supported": True, "since": 1},
    "capabilities": {"supported": True, "since": 1},
    "service.status": {"supported": True, "since": 1},
}
for k in ["service.start", "service.stop", "service.restart",
          "client.list", "client.import", "client.remove", "client.check", "client.apply",
          "server.nodes", "server.node", "server.node.create", "server.node.remove"]:
    cmds[k] = {"supported": False, "reason": reason}
# role 是统一契约的必填项：HY2 没有 PCC 侧的客户端管理，固定 server。
print(json.dumps({"schema": schema, "role": "server", "commands": cmds}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ status (service + nodes)
cmd_status() {
  emit "$(python3 <<'PY'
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
cmd_service_status() {
  emit "$(python3 <<'PY'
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

cmd_service() {
  local op="${1:-status}"
  case "$op" in
    status) cmd_service_status ;;
    start|stop|restart)
      _json_fail UNSUPPORTED "PCC 不接管 HY2 服务控制（HY2 由 SSH 手工管理）" "null" 3 ;;
    *) _json_fail INVALID_ARGUMENT "未知操作: $op" "null" 2 ;;
  esac
}

# ------------------------------------------------------------------ 分发
main() {
  set -u
  set -o pipefail

  # ★ --json 必须在任何可能失败的逻辑**之前**解析
  local _a _rest=()
  for _a in "$@"; do
    if [[ "$_a" == "--json" ]]; then JSON=1; else _rest+=("$_a"); fi
  done
  set -- ${_rest[@]+"${_rest[@]}"}

  local CMD="${1:-}"
  shift || true

  case "$CMD" in
    version)      cmd_version ;;
    capabilities) cmd_capabilities ;;
    status)       cmd_status ;;
    client)
      local sub="${1:-}"; [[ $# -gt 0 ]] && shift || true
      _json_fail UNSUPPORTED "HY2 由 SSH 手工管理，PCC 仅只读 (client${sub:+ $sub})" "null" 3 ;;
    server)
      local sub="${1:-}"; [[ $# -gt 0 ]] && shift || true
      _json_fail UNSUPPORTED "HY2 由 SSH 手工管理，PCC 仅只读 (server${sub:+ $sub})" "null" 3 ;;
    service)
      local op="${1:-status}"; [[ $# -gt 0 ]] && shift || true
      cmd_service "$op" ;;
    ""|"-h"|"--help")
      echo "用法: kctl.sh {version|capabilities|status|client|server|service} [--json]" >&2
      [[ "$JSON" == "1" ]] && _json_fail INVALID_ARGUMENT "缺少命令" "null" 2
      exit 2 ;;
    *) _json_fail UNSUPPORTED "未知命令: $CMD" "null" 3 ;;
  esac
}

# 只有被直接执行时才进入 dispatch；被 source 时仅定义函数，不改变调用方状态。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

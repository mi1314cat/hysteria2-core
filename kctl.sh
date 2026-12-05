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
#   kctl.sh service start|stop|restart   -> UNSUPPORTED
#   kctl.sh client * / server nodes|node -> UNSUPPORTED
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
      local sub="${1:-}"; [[ $# -gt 0 ]] && shift || true
      _json_fail UNSUPPORTED "HY2 由 SSH 手工管理，PCC 仅只读 (server${sub:+ $sub})" "null" 3
      _rc=$? ;;
    service)
      local op="${1:-status}"; [[ $# -gt 0 ]] && shift || true
      _kctl_cmd_service "$op"; _rc=$? ;;
    ""|-h|--help)
      echo "用法: kctl.sh {version|capabilities|status|client|server|service} [--json]" >&2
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

#!/usr/bin/env bash
# ============================================================================
# 官方样本占位 default 根治门禁 (2.2.2)
# 背景: get.hy2.sh 留 config.yaml 样本(your.domain.net/your@email.com,
# listen 注释→默认 UDP 443)+裸单元; 曾被登记成 default 节点(无端口/证书
# 失败/failed/enabled), 污染 status/nodes/doctor, 开机误启撞 443。
# 覆盖: 占位识别 / scan_nodes / 面板状态聚合 / 隔离清理(只碰裸单元) /
#       hy2-cli status·server nodes·validate·doctor·node start / install.sh 隔离。
# 全程临时目录 + 假 systemctl, 不碰真 systemd/真节点。
# 用法: bash tests/test_placeholder_default.sh (root)
# ============================================================================
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/.." && pwd)"
[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "[SKIP] 需要 root"; exit 0; }
T="$(mktemp -d "${TMPDIR:-/tmp}/hy2-placeholder-test.XXXXXX")" || exit 1
trap 'rm -rf -- "$T"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
eq()  { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (want=$3 got=$2)"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1 (输出里没有 '$3')"; }
hasnt() { [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1 (输出里不该有 '$3')"; }

# ---- 假 systemctl: 裸单元 failed/enabled, @node-a active/enabled ----
mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
echo "systemctl $*" >> "${FAKE_SYSTEMCTL_LOG:-/dev/null}"
case "${1:-}" in
  list-units)
    echo "hysteria-server.service loaded failed failed Hysteria Server Service (config.yaml)"
    echo "hysteria-server@node-a.service loaded active running Hysteria Server Service (node-a.yaml)"
    exit 0 ;;
  is-active)
    unit="${!#}"
    if [[ "$unit" == "hysteria-server.service" ]]; then echo failed; exit 3; fi
    echo active; exit 0 ;;
  is-enabled) echo enabled; exit 0 ;;
  show)
    case "$*" in
      *MainPID*) echo 4242 ;;
      *ActiveEnterTimestamp*) echo "Wed 2026-12-30 00:00:00 UTC" ;;
      *) echo "" ;;
    esac
    exit 0 ;;
  cat) echo "[Service]"; exit 0 ;;
  *) exit 0 ;;
esac
FAKE
chmod +x "$T/bin/systemctl"
export PATH="$T/bin:$PATH"
export FAKE_SYSTEMCTL_LOG="$T/systemctl.log"
: > "$FAKE_SYSTEMCTL_LOG"

SAMPLE='# listen: :443

acme:
  domains:
    - your.domain.net
  email: your@email.com

auth:
  type: password
  password: sample-only
'

# ============================================================ A 面板函数
ETC_A="$T/etc-a"; mkdir -p "$ETC_A"
printf '%s' "$SAMPLE" > "$ETC_A/config.yaml"
cat > "$ETC_A/node-a.yaml" <<EOF
listen: ":30443"
tls:
  cert: $ETC_A/server-node-a.crt
  key: $ETC_A/server-node-a.key
auth:
  type: password
  password: test-only
EOF
printf 'dummy-cert\n' > "$ETC_A/server-node-a.crt"
printf 'dummy-key\n' > "$ETC_A/server-node-a.key"

SRC="$T/panel-funcs.sh"
grep -v '^main "\$@"$' "$REPO/hy2-panel-b.sh" > "$SRC"
export HY2_ETC="$ETC_A" INSTALL_DIR="$T/install-a" CLIENT_DIR="$T/install-a/client"
mkdir -p "$INSTALL_DIR" "$CLIENT_DIR"
# shellcheck disable=SC1090
source "$SRC" || { echo "[FAIL] source 面板失败" >&2; exit 1; }

hy2_placeholder_config "$ETC_A/config.yaml" \
    && ok "A1 官方样本判占位" || bad "A1 官方样本判占位"
printf 'listen: ":443"\nacme:\n  domains: [your.domain.net]\n' > "$T/sample-listen.yaml"
hy2_placeholder_config "$T/sample-listen.yaml" \
    && ok "A2 样本加 listen 仍判占位" || bad "A2 样本加 listen 仍判占位"
printf 'listen: ":443"\nacme:\n  domains: [example.com]\n  email: admin@example.com\n' > "$T/real-acme.yaml"
hy2_placeholder_config "$T/real-acme.yaml" \
    && bad "A3 真 ACME 不误判" || ok "A3 真 ACME 不误判"
printf '# your.domain.net / your@email.com 只是注释\nlisten: ":8443"\n' > "$T/commented.yaml"
hy2_placeholder_config "$T/commented.yaml" \
    && bad "A4 注释占位串不误判" || ok "A4 注释占位串不误判"

scan_nodes
eq "A5 scan_nodes 只登记真节点" "${NODE_NAMES[*]}" "node-a"

hy2_server_state_text > "$T/state.out"
has "A6 面板状态运行中" "$(cat "$T/state.out")" "运行中"
eq "A7 面板状态计数不含模板" "$HY2_SERVER_ACTIVE/$HY2_SERVER_TOTAL" "1/1"

# 隔离清理: 只碰裸单元
: > "$FAKE_SYSTEMCTL_LOG"
HY2_FORCE_SYSTEMCTL=1 hy2_quarantine_placeholder_default > "$T/quar.out"
eq "A8 隔离返回 0" "$?" "0"
[[ ! -e "$ETC_A/config.yaml" ]] && ok "A9 样本已移走" || bad "A9 样本已移走"
compgen -G "$ETC_A/config.yaml.placeholder-bak-*" >/dev/null \
    && ok "A10 样本备份保留" || bad "A10 样本备份保留"
[[ -f "$ETC_A/node-a.yaml" ]] && ok "A11 真节点文件不动" || bad "A11 真节点文件不动"
log="$(cat "$FAKE_SYSTEMCTL_LOG")"
has "A12 裸单元 stop" "$log" "systemctl stop hysteria-server.service"
has "A13 裸单元 disable" "$log" "systemctl disable hysteria-server.service"
has "A14 裸单元 reset-failed" "$log" "systemctl reset-failed hysteria-server.service"
hasnt "A15 不碰 @ 真节点单元" "$log" "hysteria-server@node-a"

# 幂等 + 真 default 不动
printf '%s' "$SAMPLE" > "$ETC_A/config.yaml"
HY2_FORCE_SYSTEMCTL=1 hy2_quarantine_placeholder_default >/dev/null
printf 'listen: ":8443"\ntls:\n  cert: %s\n  key: %s\n' \
    "$ETC_A/server-node-a.crt" "$ETC_A/server-node-a.key" > "$ETC_A/config.yaml"
: > "$FAKE_SYSTEMCTL_LOG"
HY2_FORCE_SYSTEMCTL=1 hy2_quarantine_placeholder_default > "$T/quar2.out"
[[ -f "$ETC_A/config.yaml" ]] && ok "A16 真 default 不隔离" || bad "A16 真 default 不隔离"
eq "A17 真 default 不调 systemctl" "$(cat "$FAKE_SYSTEMCTL_LOG")" ""
scan_nodes
eq "A18 真 default 正常登记" "${NODE_NAMES[*]}" "default node-a"

# ============================================================ B hy2-cli
ROOT="$T/root"; ETC="$ROOT/etc/hysteria"
mkdir -p "$ETC" "$ROOT/root/catmi/hy2"
printf '%s' "$SAMPLE" > "$ETC/config.yaml"
cat > "$ETC/node-a.yaml" <<EOF
listen: ":30443"
tls:
  cert: $ETC/server-node-a.crt
  key: $ETC/server-node-a.key
auth:
  type: password
  password: test-only
masquerade:
  type: proxy
  proxy:
    url: https://example.com
    rewriteHost: true
EOF
printf 'dummy-cert\n' > "$ETC/server-node-a.crt"
printf 'dummy-key\n' > "$ETC/server-node-a.key"
printf '#!/bin/sh\necho "Version: 2.14.1"\n' > "$ROOT/hysteria"; chmod +x "$ROOT/hysteria"
cp "$REPO/hy2-panel-b.sh" "$REPO/hy2-panel-b.sh" "$REPO/VERSION" "$ROOT/root/catmi/hy2/"

run_cli() {  # $1=输出文件 其余=args
    local out="$1"; shift
    env -u HY2_ETC -u INSTALL_DIR -u CLIENT_DIR \
        PATH="$T/bin:$PATH" HY2_ROOT="$ROOT" HY2_SERVICE_USER=root \
        HY2_PANEL_LOCK="$T/panel.lock" TMPDIR="$T" \
        FAKE_SYSTEMCTL_LOG="$FAKE_SYSTEMCTL_LOG" \
        bash "$REPO/hy2-panel-b.sh" "$@" > "$out" 2>"$out.err"
    return $?
}
jqf() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"; }

run_cli "$T/status.json" status --json; rc=$?
eq "B1 status rc" "$rc" "0"
eq "B2 status 只登记真节点" "$(jqf "$T/status.json" '[n["name"] for n in d["data"]["nodes"]]')" "['node-a']"
eq "B3 status 服务 active(真节点)" "$(jqf "$T/status.json" 'd["data"]["service"]["active"]')" "active"
eq "B4 status primary 是真节点单元" "$(jqf "$T/status.json" 'd["data"]["service"]["primary"]')" "hysteria-server@node-a.service"
eq "B5 status 模板单列不计入" "$(jqf "$T/status.json" 'd["data"]["service"]["placeholder_default"]["counted"]')" "False"
eq "B6 status 模板真实状态如实单列" "$(jqf "$T/status.json" 'd["data"]["service"]["placeholder_default"]["active"]')" "failed"

run_cli "$T/nodes.json" server nodes --json; rc=$?
eq "B7 server nodes rc" "$rc" "0"
eq "B8 server nodes count=1" "$(jqf "$T/nodes.json" 'd["data"]["count"]')" "1"
eq "B9 server nodes 真节点" "$(jqf "$T/nodes.json" '[n["name"] for n in d["data"]["nodes"]]')" "['node-a']"
eq "B10 server nodes 模板单列" "$(jqf "$T/nodes.json" 'd["data"]["placeholder_default"]["present"]')" "True"

run_cli "$T/val-default.json" server config validate --name default --json; rc=$?
eq "B11 validate 样本 default rc=4" "$rc" "4"
eq "B12 validate 样本 default NOT_FOUND" "$(jqf "$T/val-default.json" 'd["code"]')" "NOT_FOUND"

run_cli "$T/val-real.json" server config validate --name node-a --json; rc=$?
eq "B13 validate 真节点 rc" "$rc" "0"
eq "B14 validate 真节点 ok" "$(jqf "$T/val-real.json" 'd["data"]["ok"]')" "True"

run_cli "$T/doctor.json" server doctor --json; rc=$?
eq "B15 doctor rc" "$rc" "0"
eq "B16 doctor 自动对准真节点" "$(jqf "$T/doctor.json" 'd["data"]["scope"]["node"]')" "node-a"
eq "B17 doctor 服务检查 ok" "$(jqf "$T/doctor.json" '[c["level"] for c in d["data"]["checks"] if c["id"]=="service.running"][0]')" "ok"

# node start 样本 default: 拒绝 + 隔离, 绝不 enable 裸单元
: > "$FAKE_SYSTEMCTL_LOG"
run_cli "$T/start-default.json" server node start --name default --json; rc=$?
eq "B18 start 样本 default rc=4" "$rc" "4"
hasnt "B19 未 enable 裸单元" "$(cat "$FAKE_SYSTEMCTL_LOG")" "enable"
[[ ! -e "$ETC/config.yaml" ]] && ok "B20 start 尝试后样本已隔离" || bad "B20 start 尝试后样本已隔离"
compgen -G "$ETC/config.yaml.placeholder-bak-*" >/dev/null \
    && ok "B21 隔离备份保留" || bad "B21 隔离备份保留"
run_cli "$T/status2.json" status --json
eq "B22 隔离后无模板残留登记" "$(jqf "$T/status2.json" 'd["data"]["service"]["placeholder_default"]')" "None"
eq "B23 隔离后真节点仍 active" "$(jqf "$T/status2.json" 'd["data"]["service"]["active"]')" "active"

# ============================================================ C install.sh
ETC_C="$T/etc-c"; mkdir -p "$ETC_C"
printf '%s' "$SAMPLE" > "$ETC_C/config.yaml"
printf 'listen: ":30443"\n' > "$ETC_C/node-a.yaml"
: > "$FAKE_SYSTEMCTL_LOG"
env PATH="$T/bin:$PATH" FAKE_SYSTEMCTL_LOG="$FAKE_SYSTEMCTL_LOG" \
    HY2_INSTALL_ROOT="$T/install-c" HY2_SHIM="$T/bin/catmihy2" \
    HY2_UNIT_DIR="$T/unit-c" HY2_ETC="$ETC_C" HY2_FORCE_SYSTEMCTL=1 \
    bash "$REPO/install.sh" --skip-kernel </dev/null > "$T/install-c.log" 2>&1
eq "C1 install rc" "$?" "0"
[[ ! -e "$ETC_C/config.yaml" ]] && ok "C2 install 隔离样本" || bad "C2 install 隔离样本"
compgen -G "$ETC_C/config.yaml.placeholder-bak-*" >/dev/null \
    && ok "C3 install 样本备份保留" || bad "C3 install 样本备份保留"
[[ -f "$ETC_C/node-a.yaml" ]] && ok "C4 install 真节点不动" || bad "C4 install 真节点不动"
has "C5 install 禁用裸单元" "$(cat "$FAKE_SYSTEMCTL_LOG")" "systemctl disable hysteria-server.service"
hasnt "C6 install 不碰 @ 单元" "$(cat "$FAKE_SYSTEMCTL_LOG")" "hysteria-server@node-a"

printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))

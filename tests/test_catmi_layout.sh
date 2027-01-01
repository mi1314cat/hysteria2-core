#!/usr/bin/env bash
# /root/catmi 统一布局隔离测试: 旧 /opt/hy2-panel + 旧 hy2_client 迁移、
# 旧路径软链、命令软链、权限、systemd 单元路径更新。全部在临时目录模拟,
# 不碰真实 /root/catmi、/opt、/etc。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/.." && pwd)"
[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "[SKIP] 需要 root"; exit 0; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-catmi-test.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }
eq()  { [[ "$2" == "$3" ]] && ok "$1" || bad "$1 (want=$3 got=$2)"; }

ROOT="$TMP/root/catmi/hy2"
LEGACY="$TMP/opt/hy2-panel"
LEGACY_CLIENT="$TMP/root/catmi/hy2_client"
SHIM="$TMP/usr/local/bin/catmihy2"
UNIT_DIR="$TMP/etc/systemd/system"
mkdir -p "$LEGACY/nodes/oldnode" "$LEGACY_CLIENT/nodes" "$UNIT_DIR" "$ROOT/client"
# 旧程序目录里的数据 + 过期程序文件
printf 'CLIENT_BW_UP=11\n' > "$LEGACY/bw.env"
printf 'server: example.com:443\n' > "$LEGACY/nodes/oldnode/client.yaml"
printf 'stale\n' > "$LEGACY/hy2-panel.sh"
# 旧客户端数据; 新 client 已有 current.yaml 应不被旧覆盖
printf 'server: old.example.com:443\n' > "$LEGACY_CLIENT/current.yaml"
printf 'server: node.example.com:443\n' > "$LEGACY_CLIENT/nodes/node.yaml"
printf 'server: new.example.com:443\n' > "$ROOT/client/current.yaml"
chmod 644 "$ROOT/client/current.yaml" "$LEGACY/bw.env"
# 旧客户端单元指旧路径
cat > "$UNIT_DIR/hysteria-client.service" <<EOF
[Service]
ExecStart=/usr/local/bin/hysteria client -c $LEGACY_CLIENT/current.yaml
WorkingDirectory=$LEGACY_CLIENT
EOF

HY2_INSTALL_ROOT="$ROOT" HY2_LEGACY_ROOT="$LEGACY" HY2_LEGACY_CLIENT="$LEGACY_CLIENT" \
HY2_SHIM="$SHIM" HY2_UNIT_DIR="$UNIT_DIR" \
    bash "$REPO/install.sh" --skip-kernel </dev/null >"$TMP/install.log" 2>&1
rc=$?
eq "install 退出码" "$rc" "0"
[[ -f "$ROOT/hy2-panel-b.sh" && -f "$ROOT/hy2-panel-b.sh" ]] && ok "程序落新根" || bad "程序落新根"
eq "旧 bw.env 迁移" "$(cat "$ROOT/bw.env" 2>/dev/null)" "CLIENT_BW_UP=11"
[[ -f "$ROOT/nodes/oldnode/client.yaml" ]] && ok "旧节点产物迁移" || bad "旧节点产物迁移"
[[ ! -e "$ROOT/hy2-panel.sh" ]] && ok "过期程序文件不残留" || bad "过期程序文件不残留"
eq "新 client current 不被旧覆盖" "$(cat "$ROOT/client/current.yaml")" "server: new.example.com:443"
[[ -f "$ROOT/client/nodes/node.yaml" ]] && ok "旧客户端节点迁移" || bad "旧客户端节点迁移"
eq "旧程序路径软链" "$(readlink "$LEGACY" 2>/dev/null)" "$ROOT"
eq "旧客户端路径软链" "$(readlink "$LEGACY_CLIENT" 2>/dev/null)" "$ROOT/client"
eq "命令软链" "$(readlink "$SHIM" 2>/dev/null)" "$ROOT/hy2-panel-b.sh"
eq "安装根权限 700" "$(stat -c %a "$ROOT")" "700"
eq "client 权限 700" "$(stat -c %a "$ROOT/client")" "700"
eq "current.yaml 权限 600" "$(stat -c %a "$ROOT/client/current.yaml")" "600"
eq "bw.env 权限 600" "$(stat -c %a "$ROOT/bw.env")" "600"
grep -qF "$ROOT/client/current.yaml" "$UNIT_DIR/hysteria-client.service" \
    && ok "单元路径更新到新 client" || bad "单元路径更新到新 client"
grep -qF "$LEGACY_CLIENT" "$UNIT_DIR/hysteria-client.service" \
    && bad "单元仍含旧路径" || ok "单元无旧路径残留"

# 幂等重跑: 软链已就位不报错, 数据不丢
HY2_INSTALL_ROOT="$ROOT" HY2_LEGACY_ROOT="$LEGACY" HY2_LEGACY_CLIENT="$LEGACY_CLIENT" \
HY2_SHIM="$SHIM" HY2_UNIT_DIR="$UNIT_DIR" \
    bash "$REPO/install.sh" --skip-kernel </dev/null >"$TMP/install2.log" 2>&1
eq "重跑退出码" "$?" "0"
eq "重跑后 bw.env 不丢" "$(cat "$ROOT/bw.env" 2>/dev/null)" "CLIENT_BW_UP=11"
eq "重跑后旧路径仍软链" "$(readlink "$LEGACY" 2>/dev/null)" "$ROOT"

# 默认根必须是 /root/catmi/hy2 (只查脚本默认, 不真装)
grep -q 'HY2_INSTALL_ROOT:-/root/catmi/hy2' "$REPO/install.sh" \
    && ok "默认根 /root/catmi/hy2" || bad "默认根 /root/catmi/hy2"

printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))

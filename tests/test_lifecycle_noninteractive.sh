#!/usr/bin/env bash
# ============================================================================
# 非交互生命周期门禁：install / uninstall / status 可用、参数化、有备份/回滚/日志
#
# 全程在临时 HY2_ROOT 里操作；systemctl 用假命令（不碰真实 systemd/服务/配置）。
# 覆盖:
#   A install --dry-run 不写任何文件；install --skip-kernel 铺面板/hy2-cli/presets。
#   B install 带本地假内核安装器：成功→二进制就位；失败→回滚面板文件（旧内容恢复）。
#   C uninstall 缺 --yes-i-mean-it → 参数错且不删；--dry-run 不删。
#   D uninstall 真删：先备份（tar 含 /etc/hysteria、二进制、unit），停/禁用单元，
#     删 HY2 自己的文件但保留面板/hy2-cli；再次 uninstall 幂等 changed:false。
#   E status / capabilities 在安装后与真实文件相符。
#
# 用法: bash tests/test_lifecycle_noninteractive.sh   （root；伪根隔离）
# ============================================================================
set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/.." && pwd)"
HY2CLI="$REPO/hy2-panel-b.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/hy2-life-test.XXXXXX")" || exit 1
cleanup() { rm -rf -- "$T"; }
trap cleanup EXIT
mkdir -p "$T/tmp" "$T/bin"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$*"; }
eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (want=$3 got=$2)"; fi; }

# 假 systemctl：记录调用；list-units 给一条实例；stop 后 is-active 变 inactive
cat > "$T/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
state="${FAKE_SYSTEMCTL_STATE:-/nonexistent}"
echo "systemctl $*" >> "${FAKE_SYSTEMCTL_LOG:-/dev/null}"
case "${1:-}" in
  list-units) echo "hysteria-server@demo.service loaded active running Hysteria"; exit 0 ;;
  is-active)
    unit="${!#}"
    if [[ -f "$state/stopped-$unit" ]]; then exit 3; fi
    exit 0 ;;
  is-enabled) exit 0 ;;
  stop) unit="${2:-}"; touch "$state/stopped-$unit" 2>/dev/null; exit 0 ;;
  disable) exit 0 ;;
  start) unit="${2:-}"; rm -f "$state/stopped-$unit" 2>/dev/null; exit 0 ;;
  *) exit 0 ;;
esac
FAKE
chmod +x "$T/bin/systemctl"
mkdir -p "$T/state"

run_cli() {  # $1=HY2_ROOT $2=输出文件 其余=args
  local root="$1" out="$2"; shift 2
  env -u HY2_ETC -u INSTALL_DIR -u HY2_PANEL_B -u CLIENT_DIR -u HY2_ROOT \
      PATH="$T/bin:$PATH" HY2_ROOT="$root" HY2_BACKUP_ROOT="$root/backups" \
      HY2_PANEL_LOCK="$T/tmp/panel.lock" TMPDIR="$T/tmp" \
      FAKE_SYSTEMCTL_STATE="$T/state" FAKE_SYSTEMCTL_LOG="$T/systemctl.log" \
      bash "$HY2CLI" "$@" > "$out" 2>"$out.err"
  return $?
}

jget() {  # $1=json 文件 $2=python 表达式（顶层 d）
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    print(eval(sys.argv[2], {"d": json.load(open(sys.argv[1], encoding="utf-8")), "json": json}))
except Exception as exc:
    print("__ERR__:%s" % exc)
PY
}

# ---------------------------------------------------------------- A dry-run
R="$T/rootA"
run_cli "$R" "$T/a.json" server install --skip-kernel --source-dir "$REPO" --dry-run --json
eq "A dry-run rc=0" "$?" "0"
eq "A dry-run ok" "$(jget "$T/a.json" 'd["ok"]')" "True"
eq "A dry-run 标记" "$(jget "$T/a.json" 'd["data"]["dry_run"]')" "True"
[[ ! -e "$R/root/catmi/hy2" ]] && ok "A dry-run 未写安装目录" || bad "A dry-run 写了安装目录"

# ---------------------------------------------------------------- B 安装
R="$T/rootB"; mkdir -p "$R"
cat > "$T/fake-kernel-ok.sh" <<'FAKE'
#!/usr/bin/env bash
printf '#!/bin/sh\n[ "$1" = version ] && echo "v2.14.0"\nexit 0\n' > "$HY2_ROOT/hysteria"
chmod +x "$HY2_ROOT/hysteria"
echo "fake kernel installed"
FAKE
cat > "$T/fake-kernel-fail.sh" <<'FAKE'
#!/usr/bin/env bash
echo "fake kernel failure" >&2
exit 1
FAKE
run_cli "$R" "$T/b1.json" server install --source-dir "$REPO" --kernel-installer "$T/fake-kernel-ok.sh" --json
eq "B install rc=0" "$?" "0"
eq "B install ok" "$(jget "$T/b1.json" 'd["ok"]')" "True"
eq "B 内核版本" "$(jget "$T/b1.json" 'd["data"]["kernel"]["version"]')" "v2.14.0"
[[ -x "$R/root/catmi/hy2/hy2-panel-b.sh" && -x "$R/root/catmi/hy2/hy2-panel-b.sh" ]] && ok "B 面板/hy2-cli 已落盘" || bad "B 面板/hy2-cli 未落盘"
[[ -x "$R/hysteria" ]] && ok "B 伪根二进制已就位" || bad "B 伪根二进制缺失"
okfile="$R/root/catmi/hy2/hy2-panel-b.sh"
before_sha="$(sha256sum "$okfile" | awk '{print $1}')"

# 构造一个内容有变化的源目录，用失败的内核安装器验证回滚恢复旧内容
SRC2="$T/src2"; mkdir -p "$SRC2/presets" "$SRC2/tools"
for rel in hy2-panel-b.sh hy2-panel-b.sh install-preset.sh presets/defaults.conf presets/profiles.conf presets/_README.md tools/check_preset_install.sh VERSION; do
  cp -- "$REPO/$rel" "$SRC2/$rel"
done
printf '\n# changed-for-rollback-test\n' >> "$SRC2/hy2-panel-b.sh"
run_cli "$R" "$T/b2.json" server install --source-dir "$SRC2" --kernel-installer "$T/fake-kernel-fail.sh" --json
eq "B 失败安装 rc=1" "$?" "1"
eq "B 失败安装 ok=false" "$(jget "$T/b2.json" 'd["ok"]')" "False"
eq "B 失败码" "$(jget "$T/b2.json" 'd["code"]')" "KERNEL_INSTALL_FAILED"
eq "B rolled_back" "$(jget "$T/b2.json" 'd["data"]["rolled_back"]')" "True"
after_sha="$(sha256sum "$okfile" | awk '{print $1}')"
eq "B 失败后 hy2-panel-b.sh 恢复为旧内容" "$after_sha" "$before_sha"
grep -q 'changed-for-rollback-test' "$okfile" && bad "B 源改动残留" || ok "B 源改动未残留"

# ---------------------------------------------------------------- C 卸载确认/dry-run
mkdir -p "$R/etc/hysteria" "$R/etc/systemd/system" "$R/root/catmi/hy2/nodes/x" \
         "$R/root/catmi/hy2/out" "$R/root/catmi/hy2/certmeta"
printf 'listen: ":443"\n' > "$R/etc/hysteria/config.yaml"
touch "$R/etc/systemd/system/hysteria-server.service" "$R/etc/systemd/system/hysteria-server@.service"
run_cli "$R" "$T/c1.json" server uninstall --json
eq "C 无确认 rc=2" "$?" "2"
eq "C 无确认 code" "$(jget "$T/c1.json" 'd["code"]')" "INVALID_ARGUMENT"
[[ -f "$R/etc/hysteria/config.yaml" ]] && ok "C 无确认未删配置" || bad "C 无确认却删了配置"
run_cli "$R" "$T/c2.json" server uninstall --yes-i-mean-it --dry-run --json
eq "C dry-run rc=0" "$?" "0"
eq "C dry-run 不删" "$(q=; [[ -f "$R/etc/hysteria/config.yaml" ]] && echo kept || echo gone)" "kept"
eq "C dry-run 标记" "$(jget "$T/c2.json" 'd["data"]["dry_run"]')" "True"

# ---------------------------------------------------------------- D 真卸载
run_cli "$R" "$T/d.json" server uninstall --yes-i-mean-it --json
eq "D uninstall rc=0" "$?" "0"
eq "D uninstall ok" "$(jget "$T/d.json" 'd["ok"]')" "True"
eq "D changed" "$(jget "$T/d.json" 'd["data"]["changed"]')" "True"
[[ ! -e "$R/etc/hysteria" ]] && ok "D /etc/hysteria 已删" || bad "D /etc/hysteria 仍在"
[[ ! -e "$R/hysteria" ]] && ok "D 二进制已删" || bad "D 二进制仍在"
[[ ! -e "$R/etc/systemd/system/hysteria-server.service" ]] && ok "D unit 文件已删" || bad "D unit 文件仍在"
[[ ! -e "$R/root/catmi/hy2/nodes" && ! -e "$R/root/catmi/hy2/out" && ! -e "$R/root/catmi/hy2/certmeta" ]] \
  && ok "D 生成产物已删" || bad "D 生成产物残留"
[[ -f "$R/root/catmi/hy2/hy2-panel-b.sh" && -f "$R/root/catmi/hy2/hy2-panel-b.sh" ]] \
  && ok "D 面板/hy2-cli 保留" || bad "D 面板/hy2-cli 被删"
bak="$(jget "$T/d.json" 'd["data"]["backup"]')"
[[ -n "$bak" && -f "$bak" ]] && ok "D 备份 tar 存在" || bad "D 备份 tar 不存在: $bak"
tar -tzf "$bak" 2>/dev/null | grep -q 'etc/hysteria/config.yaml' && ok "D 备份含配置文件" || bad "D 备份缺配置文件"
logf="$(jget "$T/d.json" 'd["data"]["log_file"]')"
[[ -f "$logf" && -s "$logf" ]] && ok "D 日志文件存在非空" || bad "D 日志文件缺失: $logf"
grep -q 'systemctl stop hysteria-server.service' "$T/systemctl.log" && ok "D 走了 systemctl stop" || bad "D 未调用 stop"
run_cli "$R" "$T/d2.json" server uninstall --yes-i-mean-it --json
eq "D 二次卸载 rc=0" "$?" "0"
eq "D 二次卸载幂等 changed=false" "$(jget "$T/d2.json" 'd["data"]["changed"]')" "False"

# ---------------------------------------------------------------- E status/capabilities 一致
R="$T/rootE"; mkdir -p "$R/root/catmi/hy2" "$R/etc/hysteria"
printf 'listen: ":8443"\n' > "$R/etc/hysteria/nodeA.yaml"
run_cli "$R" "$T/e.json" status --json
eq "E status 见节点" "$(jget "$T/e.json" 'len(d["data"]["nodes"])')" "1"
# 没二进制 → capabilities 不应声称可写
run_cli "$R" "$T/e2.json" capabilities --json
eq "E 无二进制 server_installed=false" "$(jget "$T/e2.json" 'd["data"]["server_installed"]')" "False"
eq "E 无二进制 node.create=false" "$(jget "$T/e2.json" 'd["data"]["commands"]["server.node.create"]["supported"]')" "False"

echo "---------------------------------------"
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0

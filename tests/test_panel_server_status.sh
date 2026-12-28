#!/usr/bin/env bash
# =============================================================
# hy2-panel-b.sh 自测：服务端状态聚合 + catmihy2 幂等
#
# 为什么需要它（2026-12-10 真机验证报告 PANEL-AND-GATE.md B-4）:
#   1. 面板状态行查的是裸单元 `hysteria-server.service`，而真机是多实例
#      `hysteria-server@<node>.service` → 面板**恒显「● 未运行」**（误报）；
#   2. 面板每次启动都往 /usr/local/bin 写 catmihy2（用户没要的副作用）。
#
# 手法：假 systemctl（PATH 前置），不碰真 systemd，也不需要真节点。
#   面板脚本**只 source 函数定义**（去掉末尾的 main "$@"），所以不会打印菜单、
#   不会写任何系统文件。
#
# 覆盖:
#   A. 有实例 active        → 运行中
#   B. 实例全部 inactive    → 未运行
#   C. systemctl 查询失败   → 判不了
#   D. catmihy2 不存在 → 创建；已存在 → 不重写；写不了 → 只 warn 不报错
#
# 跑法:  bash tests/test_panel_server_status.sh
#        （必须 root：面板开头有 root 检查）
# =============================================================
set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PANEL="$HERE/../hy2-panel-b.sh"
[[ -f "$PANEL" ]] || { echo "[FAIL] 找不到面板: $PANEL" >&2; exit 1; }

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "[SKIP] 需要 root（面板自身有 root 检查）"
    exit 0
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-status-test.XXXXXX")" || exit 1
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); printf '[ OK ] %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$*"; }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1（want=$3 got=$2）"; fi; }
has()  { if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1（输出里没有 '$3'：$2）"; fi; }

# ------------------------------------------------------------ 假 systemctl
FAKE_BIN="$TMP/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/systemctl" <<'FAKE'
#!/usr/bin/env bash
# 假 systemctl：行为全部由 FAKE_HY2_MODE 决定（active / inactive / fail）
printf '%s\n' "systemctl $*" >> "${FAKE_SYSTEMCTL_LOG:-/dev/null}"
MODE="${FAKE_HY2_MODE:-active}"
UNITS=$'hysteria-server@cc-hy2.service\nhysteria-server@rn-hy2.service'
case "${1:-}" in
    list-units)
        if [[ "$MODE" == "fail" ]]; then
            echo "Failed to list units: Access denied" >&2
            exit 1
        fi
        if [[ "$MODE" == "empty" ]]; then
            echo "0 loaded units listed."
            exit 0
        fi
        while IFS= read -r u; do
            if [[ "$MODE" == "active" ]]; then
                printf '  %s loaded active running Hysteria 2 (%s)\n' "$u" "${u##*@}"
            else
                printf '  %s loaded inactive dead Hysteria 2 (%s)\n' "$u" "${u##*@}"
            fi
        done <<< "$UNITS"
        exit 0
        ;;
    is-active)
        unit="${!#}"                     # 最后一个参数就是单元名（跳过 --quiet）
        if [[ "$MODE" == "fail" ]]; then exit 3; fi
        if [[ "$MODE" == "empty" ]]; then echo "inactive"; exit 1; fi
        if [[ "$unit" == hysteria-server@* ]]; then
            if [[ "$MODE" == "active" ]]; then echo "active"; exit 0; fi
            echo "inactive"; exit 3
        fi
        echo "inactive"; exit 3
        ;;
    *)
        exit 0
        ;;
esac
FAKE
chmod +x "$FAKE_BIN/systemctl"

# ------------------------------------------------------------ 只加载函数
# 去掉末尾 `main "$@"`：面板的 main 会打印 banner / 建快捷方式 / 进菜单。
SRC="$TMP/panel-funcs.sh"
grep -v '^main "\$@"$' "$PANEL" > "$SRC"
# shellcheck disable=SC1090
source "$SRC" || { echo "[FAIL] source 面板函数失败" >&2; exit 1; }

export PATH="$FAKE_BIN:$PATH"
export FAKE_SYSTEMCTL_LOG="$TMP/systemctl.log"

# ------------------------------------------------------------ A/B/C 状态聚合
# 注意：不能用 out="$(hy2_server_state_text)" —— 命令替换是子 shell，函数里的
#       HY2_SERVER_ACTIVE/TOTAL 带不出来。改成重定向到文件再读。
run_state() {                   # $1 = FAKE_HY2_MODE；直接在**当前 shell**里跑，别用 $()
    export FAKE_HY2_MODE="$1"
    hy2_server_state_text > "$TMP/state.out"
}
state_out() { cat "$TMP/state.out"; }

run_state active
has "A 有实例 active → 运行中" "$(state_out)" "运行中"
eq  "A 计数 active/total" "$HY2_SERVER_ACTIVE/$HY2_SERVER_TOTAL" "2/2"

run_state inactive
has "B 全部 inactive → 未运行" "$(state_out)" "未运行"
eq  "B 计数 active/total" "$HY2_SERVER_ACTIVE/$HY2_SERVER_TOTAL" "0/2"

run_state fail
has "C 查询失败 → 判不了" "$(state_out)" "判不了"

run_state empty
has "C2 没有任何单元 → 未运行" "$(state_out)" "未运行"

grep -q 'list-units' "$FAKE_SYSTEMCTL_LOG" \
    && ok "状态查询真的走了 systemctl list-units" \
    || bad "状态查询没调用 systemctl list-units"

# ------------------------------------------------------------ D catmihy2 幂等
export CATMIHY2_PATH="$TMP/localbin/catmihy2"
mkdir -p "$TMP/localbin"

export FAKE_HY2_MODE=active
create_shortcut >/dev/null 2>&1
[[ -f "$CATMIHY2_PATH" ]] && ok "D1 不存在时创建 catmihy2" || bad "D1 该创建却没创建"
first_sum="$(md5sum "$CATMIHY2_PATH" 2>/dev/null | awk '{print $1}')"
first_mtime="$(stat -c %Y "$CATMIHY2_PATH" 2>/dev/null)"

sleep 1.1                                   # 让"是否重写"可被 mtime 分辨
create_shortcut >/dev/null 2>&1
second_sum="$(md5sum "$CATMIHY2_PATH" 2>/dev/null | awk '{print $1}')"
second_mtime="$(stat -c %Y "$CATMIHY2_PATH" 2>/dev/null)"
eq  "D2 已存在时内容不变" "$second_sum" "$first_sum"
eq  "D3 已存在时 mtime 不变（幂等，不重写）" "$second_mtime" "$first_mtime"

# 写不了（父路径被普通文件占住）→ 只 warn，函数必须返回 0
printf 'x\n' > "$TMP/blocker"
export CATMIHY2_PATH="$TMP/blocker/catmihy2"
"$SRC" >/dev/null 2>&1   # 占位：不重跑面板，保持 state 干净
create_shortcut >"$TMP/ro.out" 2>&1
rc=$?
eq  "D4 落盘失败不阻断（返回 0）" "$rc" "0"
[[ ! -e "$CATMIHY2_PATH" ]] && ok "D5 落盘失败没留下半个文件" || bad "D5 留下了残留文件"
export CATMIHY2_PATH="$TMP/localbin/catmihy2"

# 已存在的文件（用户自己放的）不许被覆盖
printf 'user-owned\n' > "$TMP/localbin/mine"
CATMIHY2_PATH="$TMP/localbin/mine" create_shortcut >/dev/null 2>&1
eq "D6 已存在的用户文件不被覆盖" "$(cat "$TMP/localbin/mine")" "user-owned"

# ------------------------------------------------------------ 汇总
echo "---------------------------------------"
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
(( FAIL == 0 )) || exit 1
exit 0

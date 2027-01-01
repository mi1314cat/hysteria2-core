#!/bin/bash
# ==============================================================
# lib.sh — HY2-Panel 公共库（新模块化结构）
# 与 SB-Panel conf/lib.sh 交互约定对齐：
#   - UI 打印全部输出到 stderr
#   - 路径可被上层环境变量覆盖
#   - HY2_BATCH=1 / HY2_NONINTERACTIVE=1 控制非交互
# ==============================================================
# HY2_ROOT 是面板/hy2-cli 的伪根测试变量, 这里绝不能占用 (会让引擎把 /etc 收进伪根)
HY2_HOME="${HY2_HOME:-/root/catmi/hy2}"
HY2_CLIENT_ROOT="${HY2_CLIENT_ROOT:-$HY2_HOME/client}"
HY2_CONFIG_DIR="${HY2_CONFIG_DIR:-/etc/hysteria}"
HY2_BIN="${HY2_BIN:-/usr/local/bin/hysteria}"
HY2_SERVICE="${HY2_SERVICE:-hysteria-server}"
HY2_PANEL="${HY2_PANEL:-$HY2_HOME/hy2-panel-b.sh}"
HY2_REPO_API="${HY2_REPO_API:-https://api.github.com/repos/mi1314cat/hysteria2-core}"

export HY2_HOME HY2_CLIENT_ROOT HY2_CONFIG_DIR HY2_BIN HY2_SERVICE HY2_PANEL HY2_REPO_API

# ---- 颜色（真实 ESC 字节）----
_hy2_esc() { printf '%b' "$1"; }
RED="$(_hy2_esc '\e[31m')"
GREEN="$(_hy2_esc '\e[32m')"
YELLOW="$(_hy2_esc '\e[33m')"
CYAN="$(_hy2_esc '\e[96m')"
MAGENTA="$(_hy2_esc '\e[95m')"
BOLD="$(_hy2_esc '\e[1m')"
RESET="$(_hy2_esc '\e[0m')"

print_info()  { printf "${CYAN}[Info]${RESET} %s\n" "$1" >&2; }
print_ok()    { printf "${GREEN}[OK]${RESET} %s\n" "$1" >&2; }
print_warn()  { printf "${YELLOW}[Warn]${RESET} %s\n" "$1" >&2; }
print_error() { printf "${RED}[Error]${RESET} %s\n" "$1" >&2; }

print_title() {
    printf "${MAGENTA}${BOLD}" >&2
    printf "╔══════════════════════════════════════════════╗\n" >&2
    printf "║ %-44s ║\n" "$1" >&2
    printf "╚══════════════════════════════════════════════╝\n" >&2
    printf "${RESET}" >&2
}

# ---- 输入工具 ----
clean_input() { printf '%s' "$1" | tr -d '\000-\037' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }

safe_read() { # safe_read <prompt> <default> -> stdout
    local input
    if [[ -n "${HY2_NONINTERACTIVE:-}" ]]; then
        print_error "非交互模式下禁止隐藏输入: $1"; return 1
    fi
    if [[ -n "${HY2_BATCH:-}" ]]; then
        printf '%s (batch→默认: %s)\n' "$1" "$2" >&2
        printf '%s\n' "$2"; return 0
    fi
    printf '%s (默认: %s): ' "$1" "$2" >&2
    read -r input || { echo; return 1; }
    input="$(clean_input "$input")"
    printf '%s\n' "${input:-$2}"
}

safe_read_port() { # safe_read_port <prompt> <default>
    local p
    p="$(safe_read "$1" "$2")" || return 1
    if ! [[ "$p" =~ ^[0-9]+$ ]] || (( p < 1024 || p > 65535 )); then
        print_error "端口必须为 1024-65535"; return 1
    fi
    if ss -tuln 2>/dev/null | grep -q ":${p}\b"; then
        print_error "端口 $p 已被占用"; return 1
    fi
    printf '%s\n' "$p"
}

confirm() { # confirm <prompt> -> 0 yes / 1 no
    local ans
    if [[ -n "${HY2_NONINTERACTIVE:-}" ]]; then
        print_error "非交互模式下禁止确认: $1"; return 1
    fi
    if [[ -n "${HY2_BATCH:-}" ]]; then
        # 批量模式默认 N（破坏性操作需显式）
        return 1
    fi
    printf '%s [y/N]: ' "$1" >&2
    read -r ans || { echo; return 1; }
    [[ "$(clean_input "$ans")" =~ ^[Yy]$ ]]
}

# ---- 备份/恢复 ----
hy2_backup_dir() { printf '%s/backup/%s\n' "$HY2_HOME" "$(date +%Y%m%d-%H%M%S)"; }

backup_path() { # backup_path <src> <backup_dir>
    local src="$1" bdir="$2"
    [[ -e "$src" ]] || return 0
    mkdir -p "$bdir"
    cp -a "$src" "$bdir/$(basename "$src")" 2>/dev/null
}

# ---- 配置校验与重载（委托引擎函数）----
hy2_engine_source() {
    # source 引擎（不自动 main）
    if [[ -z "${HY2_ENGINE_SOURCED:-}" ]]; then
        # shellcheck disable=SC1090
        source "${HY2_PANEL:-$HY2_HOME/hy2-panel-b.sh}"
        HY2_ENGINE_SOURCED=1
        export HY2_ENGINE_SOURCED
    fi
}

hy2_config_validate() { # hy2_config_validate <name>
    hy2_engine_source
    if declare -F validate_node_cfg >/dev/null 2>&1; then
        validate_node_cfg "$1"; return $?
    fi
    print_error "引擎缺少 validate_node_cfg"; return 1
}

hy2_config_reload() { # hy2_config_reload (soft reload all)
    if systemctl list-units --type=service 2>/dev/null | grep -q hysteria-server; then
        systemctl daemon-reload 2>/dev/null
        systemctl restart 'hysteria-server*' 2>/dev/null
        return 0
    fi
    print_warn "未发现 hysteria-server 服务"; return 0
}

# ---- 状态栏 ----
hy2_status_bar() {
    local svc ver nodes
    svc="$(systemctl is-active hysteria-server.service 2>/dev/null || echo unknown)"
    ver="$("$HY2_BIN" version 2>/dev/null | head -1 | awk '{print $NF}')"
    [[ -z "$ver" ]] && ver="未安装"
    nodes="$(ls "$HY2_CONFIG_DIR"/*.yaml 2>/dev/null | wc -l)"
    printf "${CYAN}服务: ${RESET}%s  ${CYAN}内核: ${RESET}%s  ${CYAN}节点: ${RESET}%s\n" "$svc" "$ver" "$nodes" >&2
}

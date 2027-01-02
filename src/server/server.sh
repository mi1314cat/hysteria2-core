#!/bin/bash
# ==============================================================
# server.sh — HY2-Panel 服务端入口（新模块化结构）
# SB-Panel 交互约定：编号菜单 / 0 返回 / 状态栏 / 颜色语义。
# 业务实现委托给 proven engine (hy2-panel-b.sh) 的 server_menu。
# ==============================================================
export TERM="${TERM:-xterm}"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
HY2_ROOT_DIR="$(cd "$SELF_DIR/../.." && pwd)"
LIB="${HY2_LIB:-$HY2_ROOT_DIR/src/lib.sh}"
ENGINE="${HY2_ENGINE:-$HY2_ROOT_DIR/hy2-panel-b.sh}"
[[ -f "$LIB" ]] && source "$LIB"
[[ -f "$ENGINE" ]] && source "$ENGINE"

if [[ -n "${HY2_NONINTERACTIVE:-}" ]]; then
    print_error "非交互模式请使用 hy2-panel-b.sh 或 hy2-panel-b.sh 的机器入口 (__*)"
    exit 2
fi

hy2_status_bar 2>/dev/null || true
# 角色记忆: 进服务端即记 server; 菜单里切换角色后直达新角色菜单
declare -F hy2_role_save >/dev/null 2>&1 && { hy2_role_save server || true; }
_role=server
while true; do
    case "$_role" in
        server)
            if declare -F server_menu >/dev/null 2>&1; then server_menu
            else print_error "引擎未提供 server_menu ($ENGINE)"; exit 1; fi ;;
        client)
            if declare -F client_dashboard >/dev/null 2>&1; then client_dashboard
            else print_error "引擎未提供 client_dashboard ($ENGINE)"; exit 1; fi ;;
    esac
    [[ -n "${HY2_ROLE_NEXT:-}" ]] || break
    _role="$HY2_ROLE_NEXT"; HY2_ROLE_NEXT=""
done

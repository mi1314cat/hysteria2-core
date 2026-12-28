#!/bin/bash
# install.sh - HY2-Panel installer (modular)
set -euo pipefail
HY2_INSTALL_ROOT="${HY2_INSTALL_ROOT:-/opt/hy2-panel}"
HY2_PANEL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RED="\033[31m"; GREEN="\033[32m"; YELLOW="\033[33m"; CYAN="\033[36m"; PLAIN="\033[0m"
print_info() { echo -e "${GREEN}[Info]${PLAIN} $1"; }
print_warn() { echo -e "${YELLOW}[Warn]${PLAIN} $1"; }
print_error() { echo -e "${RED}[Error]${PLAIN} $1"; }

[[ $EUID -ne 0 ]] && { print_error "must be root"; exit 1; }

SKIP_KERNEL=0
ROLE=""
for a in "$@"; do
    case "$a" in
        server|client) ROLE="$a" ;;
        --skip-kernel) SKIP_KERNEL=1 ;;
        --help|-h) echo "usage: bash install.sh [server|client] [--skip-kernel]"; exit 0 ;;
    esac
done

print_info "install root: $HY2_INSTALL_ROOT"
mkdir -p "$HY2_INSTALL_ROOT"
cp -a "$HY2_PANEL_ROOT"/. "$HY2_INSTALL_ROOT"/
chmod +x "$HY2_INSTALL_ROOT/hy2-panel-b.sh" 2>/dev/null || true
chmod +x "$HY2_INSTALL_ROOT/src/server/server.sh" "$HY2_INSTALL_ROOT/src/client/client.sh" 2>/dev/null || true

cat > /usr/local/bin/catmihy2 <<SHIM
#!/bin/bash
exec bash "$HY2_INSTALL_ROOT/hy2-panel-b.sh" "\$@"
SHIM
chmod +x /usr/local/bin/catmihy2
print_info "shortcut /usr/local/bin/catmihy2 created"

if [[ "$SKIP_KERNEL" -eq 0 ]]; then
    if [[ ! -x /usr/local/bin/hysteria ]]; then
        print_info "installing Hysteria 2 kernel (official installer)"
        bash <(curl -fsSL https://get.hy2.sh/) 2>&1 | tail -5 || print_warn "kernel install failed; install manually"
    else
        print_info "kernel already present, skip"
    fi
fi

print_info "install done"
if [[ -z "$ROLE" ]]; then
    if [[ -r /dev/tty ]]; then
        echo "请选择角色: 1) 服务端  2) 客户端  0) 退出" >/dev/tty
        read -r _sel </dev/tty || _sel=0
        case "$_sel" in 1) ROLE=server;; 2) ROLE=client;; 0) exit 0;; *) echo "无效选择" >&2; exit 2;; esac
    else
        echo "usage: bash install.sh [server|client] [--skip-kernel]" >&2; exit 2
    fi
fi
case "$ROLE" in
    server) exec bash "$HY2_INSTALL_ROOT/src/server/server.sh" ;;
    client) exec bash "$HY2_INSTALL_ROOT/src/client/client.sh" ;;
    *) exec bash "$HY2_INSTALL_ROOT/hy2-panel-b.sh" ;;
esac

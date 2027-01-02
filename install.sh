#!/bin/bash
# install.sh - HY2-Panel installer (modular)
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/install.sh || curl --noproxy '*' -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/install.sh)  # 失效代理时直连兜底
#   bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/install.sh) server
#   bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/install.sh) client
#
# 一键 (curl 管道) 时本机没有整仓文件, 必须自己从 GitHub 拉整包;
# 在已克隆的仓库里跑则直接用本地文件 (不联网拉面板)。
set -euo pipefail

# 失效代理变量自愈: 历史遗留 http_proxy 指向已停端口时 curl 全走死代理,
# 一键/内核下载第一步就挂。显式设置也要验活: TCP 连不上摘除回落直连。
hy2_proxy_alive() { # $1=代理URL; 解析不出 host:port 返回 0 (不乱摘)
    local v="$1" hostport host port
    hostport="${v#*://}"; hostport="${hostport%%/*}"; hostport="${hostport##*@}"
    if [[ "$hostport" == \[*\]:* ]]; then
        host="${hostport%%]*}"; host="${host#[}"; port="${hostport##*:}"
    elif [[ "$hostport" == *:* ]]; then
        host="${hostport%:*}"; port="${hostport##*:}"
    else
        host="$hostport"; port=""
        case "$v" in socks*) port=1080 ;; https://*) port=443 ;; *) port=80 ;; esac
    fi
    [[ -n "$host" && "$port" =~ ^[0-9]+$ ]] || return 0
    timeout 2 bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null
}
hy2_proxy_sanitize() {
    local var val
    for var in https_proxy http_proxy all_proxy HTTPS_PROXY HTTP_PROXY ALL_PROXY; do
        val="${!var:-}"
        [[ -n "$val" ]] || continue
        if ! hy2_proxy_alive "$val"; then
            echo -e "\033[33m[Warn]\033[0m 代理变量 $var=$val 连不上 (失效端口?), 已摘除, 改走直连" >&2
            unset "$var"
        fi
    done
}
hy2_proxy_sanitize
# 统一布局: 程序+数据默认 /root/catmi/hy2 (客户端数据在其 client/ 子目录);
# 节点配置仍 /etc/hysteria、systemd 单元仍 /etc/systemd/system, 不搬。
# 旧布局 /opt/hy2-panel 与 /root/catmi/hy2_client 在安装时迁移并留软链兼容。
# 显式指定 HY2_INSTALL_ROOT (隔离测试/自定义) 时默认不碰真实旧路径,
# 需迁移时显式给 HY2_LEGACY_ROOT / HY2_LEGACY_CLIENT。
HY2_INSTALL_ROOT="${HY2_INSTALL_ROOT:-/root/catmi/hy2}"
HY2_SHIM="${HY2_SHIM:-/usr/local/bin/catmihy2}"
HY2_UNIT_DIR="${HY2_UNIT_DIR:-/etc/systemd/system}"
# 节点配置目录: 生产 /etc/hysteria。自定义安装根(隔离测试)且未显式给
# HY2_ETC 时, 占位隔离不碰真 /etc/hysteria。
if [[ -n "${HY2_ETC:-}" ]]; then
    HY2_ETC_EXPLICIT=1
else
    HY2_ETC="/etc/hysteria"; HY2_ETC_EXPLICIT=0
fi
if [[ "$HY2_INSTALL_ROOT" == "/root/catmi/hy2" ]]; then
    HY2_LEGACY_ROOT="${HY2_LEGACY_ROOT:-/opt/hy2-panel}"
    HY2_LEGACY_CLIENT="${HY2_LEGACY_CLIENT:-/root/catmi/hy2_client}"
else
    HY2_LEGACY_ROOT="${HY2_LEGACY_ROOT:-}"
    HY2_LEGACY_CLIENT="${HY2_LEGACY_CLIENT:-}"
fi
HY2_REPO="${HY2_REPO:-mi1314cat/hysteria2-core}"
HY2_BRANCH="${HY2_BRANCH:-main}"

RED="\033[31m"; GREEN="\033[32m"; YELLOW="\033[33m"; CYAN="\033[36m"; PLAIN="\033[0m"
print_info() { echo -e "${GREEN}[Info]${PLAIN} $1"; }
print_warn() { echo -e "${YELLOW}[Warn]${PLAIN} $1"; }
print_error() { echo -e "${RED}[Error]${PLAIN} $1"; }

# 角色记忆 (与面板 hy2_role_* 同一文件/语义): $HY2_INSTALL_ROOT/role.txt
# 更新重装覆盖清单不含 role.txt, 记录保留。无记录按资产推断, 都无才问一次。
hy2_role_file() { printf '%s' "${HY2_ROLE_FILE:-$HY2_INSTALL_ROOT/role.txt}"; }
hy2_role_read() {
    local f v; f="$(hy2_role_file)"
    [[ -f "$f" ]] || return 1
    v=$(tr -d '[:space:]' < "$f" 2>/dev/null)
    case "$v" in server|client) printf '%s' "$v" ;; *) return 1 ;; esac
}
hy2_role_save() {
    local f; f="$(hy2_role_file)"
    case "${1:-}" in server|client) ;; *) return 1 ;; esac
    mkdir -p "$(dirname "$f")" 2>/dev/null || return 1
    printf '%s\n' "$1" > "$f" 2>/dev/null || return 1
    chmod 600 "$f" 2>/dev/null || true
}
hy2_role_infer() {  # 有服务端节点→server, 有客户端配置→client, 都无返回 1
    local f b
    if [[ -f "$HY2_ETC/config.yaml" ]] \
       && ! grep -vE '^[[:space:]]*#' "$HY2_ETC/config.yaml" 2>/dev/null \
            | grep -qE 'your\.domain\.net|your@email\.com'; then
        printf 'server'; return 0
    fi
    shopt -s nullglob
    for f in "$HY2_ETC"/*.yaml; do
        b=$(basename "$f" .yaml)
        [[ "$b" == config ]] && continue
        shopt -u nullglob; printf 'server'; return 0
    done
    if [[ -f "$HY2_INSTALL_ROOT/client/current.yaml" ]]; then
        shopt -u nullglob; printf 'client'; return 0
    fi
    for f in "$HY2_INSTALL_ROOT"/client/nodes/*.yaml; do
        shopt -u nullglob; printf 'client'; return 0
    done
    shopt -u nullglob
    return 1
}

# 旧目录 -> 新目录: 内容合并 (新目录已有文件不覆盖, 数据以新为准),
# 成功后旧路径换成指向新目录的软链, 旧脚本/旧 unit/肌肉记忆继续可用。
# 守卫: 旧路径不能是 /、不能是新目录本身或其祖先, 防误删。
hy2_migrate_legacy() { # $1=旧目录 $2=新目录
    local legacy="$1" dst="$2"
    [[ -n "$legacy" && -n "$dst" ]] || return 0
    [[ "$legacy" != "$dst" ]] || return 0
    case "$legacy" in /|/root|/opt|/etc|/usr|/usr/local) print_warn "拒绝迁移危险旧路径: $legacy"; return 0;; esac
    case "$dst/" in "$legacy"/*) print_warn "旧路径是新目录祖先, 跳过迁移: $legacy"; return 0;; esac
    if [[ -L "$legacy" ]]; then
        # 已是软链: 指向新目录就好; 指向别处不擅自改, 只提示
        [[ "$(readlink -f "$legacy" 2>/dev/null)" == "$(readlink -f "$dst" 2>/dev/null)" ]] \
            || print_warn "旧路径 $legacy 已是软链 -> $(readlink "$legacy"), 未改动"
        return 0
    fi
    [[ -d "$legacy" ]] || return 0
    mkdir -p "$dst" || { print_warn "迁移目标建不了: $dst (旧目录保留)"; return 0; }
    if cp -a -n "$legacy/." "$dst/" 2>/dev/null; then
        print_info "旧目录已迁移: $legacy -> $dst (已有文件不覆盖)"
    else
        print_warn "旧目录迁移不完整: $legacy (保留原目录, 不建软链)"; return 0
    fi
    # 迁移成功才换软链; 删不掉/建不了都不阻断安装, 数据已在新目录
    if rm -rf "$legacy" && ln -s "$dst" "$legacy" 2>/dev/null; then
        print_info "旧路径软链兼容: $legacy -> $dst"
    else
        print_warn "旧路径 $legacy 未能换成软链 (数据已迁移到 $dst)"
    fi
}

# 官方内核安装器样本占位隔离: get.hy2.sh 会留 config.yaml 样本
# (your.domain.net/your@email.com, listen 注释→默认 UDP 443) + 裸单元
# hysteria-server.service。样本不是真 default 节点: 移走备份(不删)+
# 停用/禁用/清 failed 裸单元, 免得状态污染与开机误启撞 443。
# 真 default 节点(非占位)不动; @ 实例不动。幂等, 重装/更新自愈残留。
hy2_quarantine_placeholder_default() {
    if [[ "$HY2_INSTALL_ROOT" != "/root/catmi/hy2" && "$HY2_ETC_EXPLICIT" -eq 0 ]]; then
        return 0    # 隔离/自定义根: 不碰真 /etc/hysteria
    fi
    local cfg="$HY2_ETC/config.yaml"
    if [[ -f "$cfg" ]] && grep -vE '^[[:space:]]*#' "$cfg" 2>/dev/null \
            | grep -qE 'your\.domain\.net|your@email\.com'; then
        local bak="${cfg}.placeholder-bak-$(date +%Y%m%d%H%M%S)"
        if mv -- "$cfg" "$bak" 2>/dev/null; then
            print_info "官方样本 config.yaml 已隔离备份到 $bak (不是真节点)"
        else
            print_warn "官方样本 config.yaml 隔离失败(移不走): $cfg"
            return 0
        fi
    elif [[ -f "$cfg" ]]; then
        return 0    # 真 default 节点: 什么都不动
    fi
    if { [[ "$HY2_ETC" == "/etc/hysteria" ]] || [[ "${HY2_FORCE_SYSTEMCTL:-}" == "1" ]]; } \
       && command -v systemctl >/dev/null 2>&1; then
        systemctl stop hysteria-server.service >/dev/null 2>&1 || true
        systemctl disable hysteria-server.service >/dev/null 2>&1 || true
        systemctl reset-failed hysteria-server.service >/dev/null 2>&1 || true
        print_info "裸单元 hysteria-server.service 已停用并禁用 (无真 default 节点)"
    fi
    return 0
}

[[ $EUID -ne 0 ]] && { print_error "must be root"; exit 1; }
command -v curl >/dev/null || { print_error "缺少 curl"; exit 1; }
command -v tar >/dev/null || { print_error "缺少 tar"; exit 1; }

SKIP_KERNEL=0
ROLE=""
for a in "$@"; do
    case "$a" in
        server|client) ROLE="$a" ;;
        --skip-kernel) SKIP_KERNEL=1 ;;
        --help|-h) echo "usage: bash install.sh [server|client] [--skip-kernel]"; exit 0 ;;
        *) print_error "未知参数: $a (usage: bash install.sh [server|client] [--skip-kernel])"; exit 2 ;;
    esac
done

# 面板源: 脚本旁边真有整仓文件才算本地源。
# curl 一键时 BASH_SOURCE 是 /dev/fd/63, dirname 是 /dev/fd —— 以前直接
# cp -a /dev/fd/. 必炸 (cannot stat '/dev/fd/./4'), 一键从来装不上。
_self_real="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || echo "${BASH_SOURCE[0]:-$0}")"
_src_dir="$(cd "$(dirname "$_self_real")" 2>/dev/null && pwd || echo "")"
if [[ -n "$_src_dir" && -f "$_src_dir/hy2-panel-b.sh" \
      && -f "$_src_dir/src/server/server.sh" && -f "$_src_dir/src/client/client.sh" ]]; then
    HY2_PANEL_ROOT="$_src_dir"
    print_info "panel source: local $HY2_PANEL_ROOT"
else
    _tmp="$(mktemp -d)"
    trap 'rm -rf "$_tmp"' EXIT
    _tar="$_tmp/panel.tar.gz"
    _ok=0
    # 整包源链: codeload 直连优先 (实时), 镜像兜底
    for _url in \
        "https://codeload.github.com/${HY2_REPO}/tar.gz/refs/heads/${HY2_BRANCH}" \
        "https://ghproxy.net/https://github.com/${HY2_REPO}/archive/refs/heads/${HY2_BRANCH}.tar.gz" \
        "https://gh-proxy.com/https://github.com/${HY2_REPO}/archive/refs/heads/${HY2_BRANCH}.tar.gz"; do
        print_info "downloading panel: $_url"
        if { curl -fsSL --connect-timeout 10 --max-time 120 "$_url" -o "$_tar" \
             || curl --noproxy '*' -fsSL --connect-timeout 10 --max-time 120 "$_url" -o "$_tar"; } \
           && tar -tzf "$_tar" >/dev/null 2>&1; then
            _ok=1; break
        fi
        print_warn "download failed, trying next source"
    done
    [[ "$_ok" -eq 1 ]] || { print_error "面板整包下载失败 (GitHub 与镜像都不通)"; exit 1; }
    mkdir -p "$_tmp/x"
    tar -xzf "$_tar" -C "$_tmp/x" --strip-components=1
    HY2_PANEL_ROOT="$_tmp/x"
    # 落盘前验关键文件齐全, 缺了宁可报错也不要装一个半成品面板
    for _f in hy2-panel-b.sh src/server/server.sh src/client/client.sh; do
        [[ -f "$HY2_PANEL_ROOT/$_f" ]] || { print_error "下载的整包缺文件: $_f"; exit 1; }
    done
    print_info "panel source: github ${HY2_REPO}@${HY2_BRANCH}"
fi

print_info "install root: $HY2_INSTALL_ROOT"
mkdir -p "$HY2_INSTALL_ROOT"
# 旧布局迁移 (程序目录先迁, 随即被新程序文件覆盖; 客户端数据迁入 client/)
hy2_migrate_legacy "$HY2_LEGACY_ROOT" "$HY2_INSTALL_ROOT"
hy2_migrate_legacy "$HY2_LEGACY_CLIENT" "$HY2_INSTALL_ROOT/client"
# 先清程序目录再覆盖: tar 叠加会让已删除/改名的旧文件永久残留新旧混装。
# 只清程序项; 节点数据在 /etc/hysteria, bw.env 等状态文件不在清单内。
if [[ "$HY2_PANEL_ROOT" != "$HY2_INSTALL_ROOT" ]]; then
    for _d in src presets docs tools tests; do
        [[ -d "$HY2_INSTALL_ROOT/$_d" && ! -L "$HY2_INSTALL_ROOT/$_d" ]] \
            && rm -rf "$HY2_INSTALL_ROOT/$_d"
    done
fi
# 排除 .git: 本地源时别把仓库历史塞进安装目录; 源=安装根时不自拷贝
if [[ "$HY2_PANEL_ROOT" != "$HY2_INSTALL_ROOT" ]]; then
    # 清旧程序文件防新旧混装 (数据文件 bw.env/nodes/client 等不在清单)
    for _f in hy2-panel-b.sh hy2-panel.sh install.sh install-preset.sh \
              fast-hy2.sh log.sh unlog.sh; do
        rm -f "$HY2_INSTALL_ROOT/$_f"
    done
    ( cd "$HY2_PANEL_ROOT" && tar --exclude='./.git' -cf - . ) | ( cd "$HY2_INSTALL_ROOT" && tar -xf - )
fi
chmod +x "$HY2_INSTALL_ROOT/hy2-panel-b.sh" \
         "$HY2_INSTALL_ROOT/install.sh" "$HY2_INSTALL_ROOT/install-preset.sh" 2>/dev/null || true
chmod +x "$HY2_INSTALL_ROOT/src/server/server.sh" "$HY2_INSTALL_ROOT/src/client/client.sh" 2>/dev/null || true
# 落盘校验: 没真替换就明确报错, 不静默装半成品/旧文件
if [[ "$HY2_PANEL_ROOT" != "$HY2_INSTALL_ROOT" ]]; then
    cmp -s "$HY2_PANEL_ROOT/hy2-panel-b.sh" "$HY2_INSTALL_ROOT/hy2-panel-b.sh" \
        || { print_error "面板文件复制校验失败 (仍是旧版?), 中止"; exit 1; }
fi

mkdir -p "$(dirname "$HY2_SHIM")"
# 命令软链 (统一方案): 直接指向安装根面板, 更新面板即更新命令, 无 wrapper 漂移。
# 同名已存在不得静默覆盖 (FED-001/2): 已指向本面板=幂等; 指向别处/普通
# 文件先备份再换链并明说; 目录不碰。
_hy2_shim_target="$HY2_INSTALL_ROOT/hy2-panel-b.sh"
if [[ -d "$HY2_SHIM" && ! -L "$HY2_SHIM" ]]; then
    print_warn "命令路径 $HY2_SHIM 是目录, 跳过软链 (未改动)"
elif [[ -L "$HY2_SHIM" && "$(readlink -f "$HY2_SHIM" 2>/dev/null)" == "$(readlink -f "$_hy2_shim_target" 2>/dev/null)" ]]; then
    print_info "shortcut $HY2_SHIM -> $_hy2_shim_target (已就位)"
elif [[ -e "$HY2_SHIM" || -L "$HY2_SHIM" ]]; then
    _hy2_shim_bak="${HY2_SHIM}.bak-$(date +%Y%m%d%H%M%S)"
    if cp -a "$HY2_SHIM" "$_hy2_shim_bak" 2>/dev/null; then
        ln -sfn "$_hy2_shim_target" "$HY2_SHIM"
        print_warn "命令路径 $HY2_SHIM 原有内容已备份到 $_hy2_shim_bak, 现改为软链 -> $_hy2_shim_target"
    else
        print_warn "命令路径 $HY2_SHIM 已存在且备份失败, 未覆盖 (面板在 $_hy2_shim_target)"
    fi
else
    ln -s "$_hy2_shim_target" "$HY2_SHIM"
    print_info "shortcut $HY2_SHIM -> $_hy2_shim_target"
fi
# 权限: 安装根含节点产物/客户端配置/中继认证, root-only; 脚本可执行。
chmod 0700 "$HY2_INSTALL_ROOT" 2>/dev/null; chmod g-s "$HY2_INSTALL_ROOT" 2>/dev/null || true
for _d in client client/nodes nodes out certmeta backup; do
    [[ -d "$HY2_INSTALL_ROOT/$_d" ]] && { chmod 0700 "$HY2_INSTALL_ROOT/$_d" 2>/dev/null; chmod g-s "$HY2_INSTALL_ROOT/$_d" 2>/dev/null; } || true
done
for _f in config.yaml bw.env relay.conf relay-server.conf client-relay.yaml \
          .traffic-stats.secret client/current.yaml; do
    [[ -f "$HY2_INSTALL_ROOT/$_f" ]] && chmod 600 "$HY2_INSTALL_ROOT/$_f" 2>/dev/null || true
done
find "$HY2_INSTALL_ROOT/nodes" "$HY2_INSTALL_ROOT/client/nodes" \
     -type f \( -name '*.yaml' -o -name 'share.txt' \) -exec chmod 600 {} + 2>/dev/null || true
# systemd 单元留 /etc/systemd/system; 客户端单元若还指旧 hy2_client 路径,
# 改指新 client/ 并 daemon-reload, 原本在跑才重启 (不擅自拉起停着的服务)。
_client_unit="$HY2_UNIT_DIR/hysteria-client.service"
if [[ -n "$HY2_LEGACY_CLIENT" && -f "$_client_unit" ]] \
   && grep -qF "$HY2_LEGACY_CLIENT" "$_client_unit" 2>/dev/null; then
    _was_active=0
    [[ "$HY2_UNIT_DIR" == "/etc/systemd/system" ]] && command -v systemctl >/dev/null 2>&1 \
        && systemctl is-active -q hysteria-client.service 2>/dev/null && _was_active=1
    sed -i "s|$HY2_LEGACY_CLIENT|$HY2_INSTALL_ROOT/client|g" "$_client_unit" \
        && print_info "客户端单元路径已更新: $_client_unit -> $HY2_INSTALL_ROOT/client"
    if [[ "$HY2_UNIT_DIR" == "/etc/systemd/system" ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload 2>/dev/null || true
        [[ "$_was_active" -eq 1 ]] && { systemctl restart hysteria-client.service 2>/dev/null \
            && print_info "hysteria-client 已按新路径重启" \
            || print_warn "hysteria-client 重启失败, 请手动 systemctl restart hysteria-client"; }
    fi
fi
# 面板数据根跟随安装根 (自定义根时不写回默认 /root/catmi/hy2)
export INSTALL_DIR="$HY2_INSTALL_ROOT" CLIENT_DIR="$HY2_INSTALL_ROOT/client"

if [[ "$SKIP_KERNEL" -eq 0 ]]; then
    if [[ ! -x /usr/local/bin/hysteria ]]; then
        print_info "installing Hysteria 2 kernel (official installer)"
        { bash <(curl -fsSL https://get.hy2.sh/) || bash <(curl --noproxy '*' -fsSL https://get.hy2.sh/); } 2>&1 | tail -5 || print_warn "kernel install failed; install manually"
    else
        print_info "kernel already present, skip"
    fi
fi
# 无论内核新装/已存在/跳过: 样本占位残留一律隔离自愈(真节点不动)
hy2_quarantine_placeholder_default
# 2.3.2: 服务保持 hysteria 普通用户 + copy 证书 timer 自动同步续期 (每日低频)。
if [[ "$HY2_UNIT_DIR" == "/etc/systemd/system" && "$HY2_ETC" == "/etc/hysteria" ]] && command -v systemctl >/dev/null 2>&1; then
    INSTALL_DIR="$HY2_INSTALL_ROOT" HY2_ETC="$HY2_ETC" bash "$HY2_INSTALL_ROOT/hy2-panel-b.sh" --json server cert sync-install >/dev/null 2>&1 \
        && print_info "证书续期 timer (hy2-cert-sync.timer, 每日低频) 已安装" \
        || print_warn "证书续期 timer 安装失败, 建节点时会自动重试"
fi

# 2.3.9: 重装/更新后原 WARP 标记自动恢复。warp.json/warp-core-home 与
# /etc/hysteria 节点 yaml 本就不被覆盖安装删除; 这里补 feeder/watchdog
# 拉起与 warp-core 缺失自动装/注册 (无标记时 reconcile 直接 no-op)。
# 失败只警告不阻断安装, 进 WARP 管理看实际出口复核。
if [[ -f "$HY2_INSTALL_ROOT/warp.json" ]] && { { [[ "$HY2_UNIT_DIR" == "/etc/systemd/system" && "$HY2_ETC" == "/etc/hysteria" ]] && command -v systemctl >/dev/null 2>&1; } || [[ "${HY2_WARP_RECONCILE:-}" == "1" ]]; }; then
    INSTALL_DIR="$HY2_INSTALL_ROOT" HY2_ETC="$HY2_ETC" bash "$HY2_INSTALL_ROOT/hy2-panel-b.sh" --json warp reconcile >/dev/null 2>&1 \
        && print_info "原 WARP 标记已自动恢复 (feeder/watchdog 已确认)" \
        || print_warn "WARP 标记自动恢复未完成, 进面板 WARP 管理看实际出口, 或手动: catmihy2 warp reconcile"
fi

print_info "install done"
# 角色记忆: 显式参数覆盖并更新记录; 无参先读记录直达, 无记录按资产推断
# 并写入, 都无才表格问一次并保存 (之后更新重跑不再问)。
if [[ -n "$ROLE" ]]; then
    hy2_role_save "$ROLE" || true
elif ROLE=$(hy2_role_read); then
    print_info "已记住角色: $([[ "$ROLE" == server ]] && echo 服务端 || echo 客户端), 直接进入 (菜单里可切换)"
    # 非交互 (无 tty): 安装已成功, 不进菜单冒充失败, 给入口提示退出
    if ! { exec 3<>/dev/tty; } 2>/dev/null; then
        echo "面板入口: $HY2_SHIM (已记住角色, 直达$([[ "$ROLE" == server ]] && echo 服务端 || echo 客户端)菜单)"
        exit 0
    fi
    exec 3>&- 3<&-
elif ROLE=$(hy2_role_infer); then
    hy2_role_save "$ROLE" || true
    print_info "按现有资产推断角色: $([[ "$ROLE" == server ]] && echo 服务端 || echo 客户端), 已记住, 直接进入 (菜单里可切换)"
    if ! { exec 3<>/dev/tty; } 2>/dev/null; then
        echo "面板入口: $HY2_SHIM (已记住角色, 直达$([[ "$ROLE" == server ]] && echo 服务端 || echo 客户端)菜单)"
        exit 0
    fi
    exec 3>&- 3<&-
else
    ROLE=""
    # -r /dev/tty 不够: 无控制终端时文件可读但 open 报 ENXIO, set -e 直接带走
    if { exec 3<>/dev/tty; } 2>/dev/null; then
        while [[ -z "$ROLE" ]]; do
            cat >&3 <<'ROLEART'
                       |\__/,|   (\
                     _.|o o  |_   ) )
   -------------(((---(((-------------------
                   catmi.hysteria2
   -----------------------------------------
HY2-Panel — Hysteria2 管理脚本   [ 选择角色 ]
----------------------
  选择角色 (只问第一次, 之后直达; 菜单里可切换)
  ----------------------------------------------------------------------
  编号 角色       说明
  ----------------------------------------------------------------------
  01) 服务端     这台开放入口给别人连
  02) 客户端     这台连别人的节点
  ----------------------------------------------------------------------
  0) 退出
ROLEART
            printf '选择角色 [1-2, 回车=1, 0=退出]: ' >&3
            read -r _sel <&3 || _sel=0
            case "$_sel" in
                ""|1) ROLE=server ;;
                2)    ROLE=client ;;
                0)    exec 3>&- 3<&-; exit 0 ;;
                *)    echo -e "${RED}无效的选项 ${_sel}${PLAIN} (输 1/2, 回车=1, 0=退出)" >&3 ;;
            esac
        done
        exec 3>&- 3<&-
        hy2_role_save "$ROLE" || true
    else
        # 非交互 (ssh 无 tty / 脚本调用): 安装已经成功, 别用 exit 2 冒充失败
        echo "usage: bash install.sh [server|client] [--skip-kernel]"
        echo "面板入口: $HY2_SHIM [server|client]"
        exit 0
    fi
fi
case "$ROLE" in
    server) exec bash "$HY2_INSTALL_ROOT/src/server/server.sh" ;;
    client) exec bash "$HY2_INSTALL_ROOT/src/client/client.sh" ;;
    *) exec bash "$HY2_INSTALL_ROOT/hy2-panel-b.sh" ;;
esac

#!/bin/bash

# 颜色变量定义
RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
BLUE="\033[36m"
PLAIN="\033[0m"

# 检查是否为root用户
[[ $EUID -ne 0 ]] && echo -e "${RED}错误：${PLAIN} 必须使用root用户运行此脚本！\n" && exit 1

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


# 系统信息
SYSTEM_NAME=$(grep -i pretty_name /etc/os-release | cut -d \" -f2)
CORE_ARCH=$(arch)

# 配置目录 (在 /root/catmi 下为本脚本单独建立)
# 允许外部覆盖: kctl.sh 用 HY2_ROOT 做伪根回归测试时把产物也收进伪根, 生产环境不设置=原值。
INSTALL_DIR="${INSTALL_DIR:-/root/catmi/hy2}"

# =========================================================
# 无交互预设安装产物 (install-preset.sh / presets/ / tools/check_preset_install.sh)
#
# hy2 是四核里唯一没有 install.sh 的：安装入口就是本面板（curl 后直接跑、本身
# 不落盘），所以仓库根新加的分发文件不会自动出现在安装根。这里在交互启动时
# 幂等补齐（源优先本地检出，其次 GitHub raw）；失败只 warn，绝不挡面板。
# 文件清单只在 HY2_DIST_FILES 维护一份（相对路径:权限）。
# =========================================================
HY2_DIST_BASE="${HY2_DIST_BASE:-https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main}"
HY2_DIST_FILES=(
  "install-preset.sh:755"
  "presets/defaults.conf:644"
  "presets/profiles.conf:644"
  "presets/_README.md:644"
  "tools/check_preset_install.sh:755"
  "src/warp.py:644"
)

# =========================================================
# 节点配置目录 (生产固定 /etc/hysteria, 与 systemd 单元 hysteria-server@.service 的约定)
# HY2_ETC 只作为可测试性挂钩: 手工/生产不设置 → /etc/hysteria (行为与旧版完全一致);
# kctl.sh 在 HY2_ROOT 伪根下调用机器入口时把它指向 $HY2_ROOT/etc/hysteria。
# ★ 不允许把生产节点搬到别的目录: catmihy2 / 包提供的 @ 模板 / 卸载流程都写死 /etc/hysteria。
# =========================================================
HY2_ETC="${HY2_ETC:-/etc/hysteria}"

# =========================================================
# 带宽参数 (唯一持久化默认值源; 单位 Mbps, 数值型)
# 语义: CLIENT_BW_(UP|DOWN) = 客户端角度
#   CLIENT_BW_UP   = 客户端 → 服务端   (官方: client.up; 同时 = server.down)
#   CLIENT_BW_DOWN = 服务端 → 客户端   (官方: client.down; 同时 = server.up)
# 服务端 bandwidth 仅在用户显式开启 CLIENT_AS_SERVER_LIMIT=true 时生成
# 并按方向换算写入 (server.up=CLIENT_BW_DOWN, server.down=CLIENT_BW_UP)。
# 持久化: $INSTALL_DIR/bw.env, 面板主菜单 'b' 修改; 0 表示该方向不设置/不限速。
# ============================================================
BW_ENV_FILE="${BW_ENV_FILE:-$INSTALL_DIR/bw.env}"
CLIENT_BW_UP=${CLIENT_BW_UP:-45}
CLIENT_BW_DOWN=${CLIENT_BW_DOWN:-150}
CLIENT_AS_SERVER_LIMIT=${CLIENT_AS_SERVER_LIMIT:-false}
load_bw_env() {
    [[ -f "$BW_ENV_FILE" ]] && . "$BW_ENV_FILE"
    # 防呆: 数值非法时回落默认 (高级场景可直接手改 bw.env)
    echo "${CLIENT_BW_UP:-}" | grep -qE '^[0-9]+(\.[0-9]+)?$' || CLIENT_BW_UP=45
    echo "${CLIENT_BW_DOWN:-}" | grep -qE '^[0-9]+(\.[0-9]+)?$' || CLIENT_BW_DOWN=150
}
save_bw_env() {
    mkdir -p "$(dirname "$BW_ENV_FILE")"
    cat > "$BW_ENV_FILE" <<EOF
# 面板带宽默认值 (单位 Mbps; 0=该方向不设置). 上一轮编辑: $(date +"%F %T")
CLIENT_BW_UP=${CLIENT_BW_UP}
CLIENT_BW_DOWN=${CLIENT_BW_DOWN}
CLIENT_AS_SERVER_LIMIT=${CLIENT_AS_SERVER_LIMIT}
SRV_IGNORE_CBW_ON=${SRV_IGNORE_CBW_ON:-false}
EOF
    chmod 600 "$BW_ENV_FILE" 2>/dev/null
}

# ================================
# 带宽参数菜单 (主菜单 b)
# 语义: 这里输入的是 CLIENT 带宽 (client.up / client.down, 官方方向)
#   client.up   = 客户端→服务端 = server.down
#   client.down = 服务端→客户端 = server.up
# 只作为"新生成的配置/链接/订阅"的默认值; 已有节点需在客户端面板重导入生效。
# ============================================================
bw_menu() {
    load_bw_env
    echo ""
    echo "${GREEN}客户端带宽默认值${PLAIN} ────────────"
    echo ""
    echo "当前默认值"
    echo "  上传 : ${CLIENT_BW_UP} Mbps"
    echo "  下载 : ${CLIENT_BW_DOWN} Mbps"
    echo "  同时写入服务端限速 : ${CLIENT_AS_SERVER_LIMIT}"
    echo ""
    echo "说明 : 用于以后新增/导入节点的默认带宽; 已有节点不受影响。"
    echo "       上方数字=这台设备向服务器申报的最大带宽, 宁小勿大。"
    echo "       对应方向填了非 0 数字才会启用 Brutal; 0 = 该方向普通 BBR。"
    echo ""
    echo "${GREEN}1.${PLAIN} 修改上传带宽"
    echo "${GREEN}2.${PLAIN} 修改下载带宽"
    echo "${GREEN}3.${PLAIN} 恢复默认值 (45 / 150)"
    echo "${GREEN}4.${PLAIN} 应用到当前节点"
    echo "${GREEN}0.${PLAIN} 返回"
    echo ""
    read -p "请输入选项 [0-4]: " bwop || { echo "输入被中断, 安全退出"; exit 130; }
    case "$bwop" in
        0) return ;;
        1)
            read -p "上传 Mbps (0=不设置, 回车保留 ${CLIENT_BW_UP}): " u || return 130
            u=$(echo "${u:-}" | xargs); [[ -z "$u" ]] && u=$CLIENT_BW_UP
            echo "$u" | grep -qE '^[0-9]+(\.[0-9]+)?$' || { print_error "数字无效 (例如 100 或 45.5, 0=不设置)"; return 1; }
            CLIENT_BW_UP="$u" ;;
        2)
            read -p "下载 Mbps (0=不设置, 回车保留 ${CLIENT_BW_DOWN}): " d || return 130
            d=$(echo "${d:-}" | xargs); [[ -z "$d" ]] && d=$CLIENT_BW_DOWN
            echo "$d" | grep -qE '^[0-9]+(\.[0-9]+)?$' || { print_error "数字无效"; return 1; }
            CLIENT_BW_DOWN="$d" ;;
        3) CLIENT_BW_UP=45; CLIENT_BW_DOWN=150 ;;
        4) bw_apply_to_current; return ;;
        *) print_error "无效的选项"; return ;;
    esac
    read -p "同时写入服务端限速 (当前 ${CLIENT_AS_SERVER_LIMIT}, y/N): " sl || sl=""
    case "$(echo "${sl:-}" | xargs | tr 'A-Z' 'a-z')" in
        y|yes) CLIENT_AS_SERVER_LIMIT=true ;;
        n|no) CLIENT_AS_SERVER_LIMIT=false ;;
        *) : ;;
    esac
    if [[ "$CLIENT_AS_SERVER_LIMIT" == "true" ]]; then
        read -p "服务端忽略客户端带宽提示 (当前 ${SRV_IGNORE_CBW_ON:-false}, y/N): " icbw || icbw=""
        case "$(echo "${icbw:-}" | xargs | tr 'A-Z' 'a-z')" in
            y|yes) SRV_IGNORE_CBW_ON=true ;;
            n|no) SRV_IGNORE_CBW_ON=false ;;
            *) : ;;
        esac
    fi
    save_bw_env
    print_ok "✓ 已保存: 上传 ${CLIENT_BW_UP} / 下载 ${CLIENT_BW_DOWN} Mbps"
    print_info "生效范围: 以后新建/导入的节点; 已有节点请用『4. 应用到当前节点』或客户端→当前节点设置"
}

# 把 bw.env 默认带宽写入当前客户端节点 (current.yaml), 可选立即重启
bw_apply_to_current() {
    [[ -f "${CLIENT_DIR}/current.yaml" ]] || { print_warning "本机还没有导入任何节点, 无契约可应用"; return; }
    python3 - "${CLIENT_DIR}/current.yaml" "${CLIENT_BW_UP}" "${CLIENT_BW_DOWN}" <<'PYEOF'
import re,sys
p,u,d=sys.argv[1],sys.argv[2],sys.argv[3]
t=open(p).read()
t=re.sub(r"^bandwidth:\n(?:[ \t].*\n)+","",t,flags=re.M)
t=re.sub(r"\n\n\n","\n\n",t)
u=u if float(u)>0 else ""
d=d if float(d)>0 else ""
if u or d:
    lines="bandwidth:\n"
    if u: lines+=f"  up: {u} mbps\n"
    if d: lines+=f"  down: {d} mbps\n"
    t=t.rstrip()+"\n\n"+lines
open(p,"w").write(t)
PYEOF
    print_ok "✓ 已把默认带宽应用到当前节点 (${CLIENT_BW_UP}/${CLIENT_BW_DOWN} Mbps)"
    read -p "是否立即重启客户端使生效? (y/N): " ap || ap="n"
    case "$(echo "${ap:-n}" | xargs | tr 'A-Z' 'a-z')" in
        y) systemctl restart hysteria-client.service && print_ok "✓ 客户端已重启, 带宽已生效" ;;
        *) print_info "未重启; 带宽已写入 current.yaml, 请自行在客户端→4 重启" ;;
    esac
}

# 伪装域名候选列表 (内置 4 个, 可选自定义或回车随机)
MASQ_DOMAINS=("bing.com" "cloudflare.com" "microsoft.com" "apple.com")

# 介绍信息
show_banner() {
    clear
    cat << "EOF"
                       |\__/,|   (\\
                     _.|o o  |_   ) )
       -------------(((---(((-------------------
                    catmi.Hysteria 2 
       -----------------------------------------
EOF
    echo -e "${GREEN}System: ${PLAIN}${SYSTEM_NAME}"
    echo -e "${GREEN}Architecture: ${PLAIN}${CORE_ARCH}"
    echo -e "${GREEN}Version: ${PLAIN}2.2.4 (multi-node + client + status + bw-v2)"
    echo -e "----------------------------------------"
}

# 打印带颜色的消息
print_info() {
    echo -e "${GREEN}[Info]${PLAIN} $1"
}

print_error() {
    echo -e "${RED}[Error]${PLAIN} $1"
}

print_ok() {
    echo -e "${GREEN}[OK]${PLAIN} $1"
}

print_warning() {
    echo -e "${YELLOW}[Warning]${PLAIN} $1"
}

print_title() {
    echo -e "\n${CYAN:-}==== $1 ====${PLAIN}"
}

# safe_read "提示" "默认值" -> stdout 只输出最终值, 提示走 stderr (供 $() 捕获)
# 历史 bug: 此函数被多处调用却从未定义, 高级设置/Realms/新增节点高级项全拿到空值,
# 还把空 quic.maxIdleTimeout 写进配置重启杀节点。EOF 时回落默认值, 不写空。
safe_read() {
    local prompt="$1" def="${2:-}" v=""
    printf '%s [%s]: ' "$prompt" "$def" >&2
    read -r v || v=""
    v=$(printf '%s' "$v" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    printf '%s' "${v:-$def}"
}

# URL percent-encode (分享链接 auth/obfs-password 等 base64 含 + / =; 不编码会被第三方 parse_qsl 吃掉)
uri_encode() {
    python3 - "$1" <<'PYEOF' 2>/dev/null
import sys, urllib.parse
sys.stdout.write(urllib.parse.quote(sys.argv[1], safe=""))
PYEOF
}


# 生成端口的函数
generate_port() {
    local protocol="$1" user_input port udp_used
    # 注意: 本函数 stdout 只允许出现最终端口号; 任何提示一律走 stderr (历史 bug: 提示被 command substitution 写进 listen)
    udp_used=$(ss -ulHn 2>/dev/null | awk '{print $4}' | grep -oE '[0-9]+$' | sort -un; grep -h '^listen:' /etc/hysteria/*.yaml 2>/dev/null | sed 's/[^0-9-]/ /g' | tr ' -' '\n' | grep -E '^[0-9]+$' | sort -un)
    tcp_used=$(ss -tlHn 2>/dev/null | awk '{print $4}' | grep -oE '[0-9]+$' | sort -un)
    while :; do
        port=$((RANDOM % 10001 + 10000))
        read -p "请为 ${protocol} 输入监听端口(默认为随机生成): " user_input
        port=$(echo "${user_input:-$port}" | xargs | tr -d '"')
        if ! echo "$port" | grep -qE '^[0-9]+$'; then
            echo "端口应为纯数字 (1-65535), 例如 45131; 你输入的是 '$port'" >&2
            continue
        fi
        if (( port < 1 || port > 65535 )); then
            echo "端口越界 (1-65535): $port" >&2
            continue
        fi
        if echo "$udp_used" | grep -qE "^${port}$"; then
            echo "UDP 端口 $port 已被其它程序占用了, 请换一个" >&2
            continue
        fi
        if echo "$tcp_used" | grep -qE "^${port}$"; then
            echo "TCP 端口 $port 已被占用 (HY2 只用 UDP, 一般可忽略; 建议另选端口避免误导)" >&2
            continue
        fi
        echo "$port"; return 0
    done
    return 1
}

# 选择伪装域名 (内置列表 / 自定义 / 回车随机) -> 全局 MASQ_DOMAIN
select_masq_domain() {
    echo "请选择伪装域名: "
    for i in "${!MASQ_DOMAINS[@]}"; do
        echo "$((i + 1)). ${MASQ_DOMAINS[$i]}"
    done
    echo "$((${#MASQ_DOMAINS[@]} + 1)). 自定义域名"
    read -p "请输入选项 [1-$((${#MASQ_DOMAINS[@]} + 1))], 直接回车随机: " domain_choice

    if [[ -z "$domain_choice" ]]; then
        # 回车 -> 随机
        MASQ_DOMAIN=${MASQ_DOMAINS[$((RANDOM % ${#MASQ_DOMAINS[@]}))]}
        print_info "已随机选择伪装域名: ${MASQ_DOMAIN}"
    elif [[ "$domain_choice" =~ ^[0-9]+$ ]] && (( domain_choice >= 1 && domain_choice <= ${#MASQ_DOMAINS[@]} )); then
        MASQ_DOMAIN=${MASQ_DOMAINS[$((domain_choice - 1))]}
        print_info "已选择伪装域名: ${MASQ_DOMAIN}"
    elif [[ "$domain_choice" =~ ^[0-9]+$ ]] && (( domain_choice == ${#MASQ_DOMAINS[@]} + 1 )); then
        read -p "请输入自定义伪装域名 (如 example.com): " MASQ_DOMAIN
        [[ -z "$MASQ_DOMAIN" ]] && MASQ_DOMAIN="bing.com"
        print_info "已设置自定义伪装域名: ${MASQ_DOMAIN}"
    else
        MASQ_DOMAIN=${MASQ_DOMAINS[$((RANDOM % ${#MASQ_DOMAINS[@]}))]}
        print_info "输入无效, 已随机选择: ${MASQ_DOMAIN}"
    fi
}

# ================================
# 从证书提取域名 (SAN → CN → 文件名, 与 X/M 内核版一致)
# ================================
extract_cert_domain() {
    local crt="$1" dom=""
    if command -v openssl >/dev/null 2>&1 && [[ -f "$crt" ]]; then
        dom=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null |
            grep -oE "DNS:[^,]+" | head -1 | cut -d: -f2 | tr '[:upper:]' '[:lower:]')
        [[ -z "$dom" ]] && dom=$(openssl x509 -in "$crt" -noout -subject 2>/dev/null |
            grep -oE "CN *= *[^,]+" | head -1 | sed 's/.*CN *= *//' | tr -d '"' | tr '[:upper:]' '[:lower:]')
    fi
    [[ -z "$dom" ]] && dom=$(basename "$crt" | sed -E 's/\.(crt|pem)$//; s/_cert$//' | sed 's/^cert-//')
    echo "$dom"
}

cert_not_expired() {
    [[ -f "$1" ]] || return 1
    openssl x509 -in "$1" -noout -checkend 86400 >/dev/null 2>&1
}

cert_is_trusted() {
    openssl x509 -in "$1" -noout -issuer 2>/dev/null | \
        grep -qiE "Let.?s Encrypt|ZeroSSL|Sectigo|Google Trust|DigiCert|GlobalSign|R[0-9]{2,}"
}

find_key_for_cert() {
    local crt="$1" k
    k="${crt%.crt}.key"; [[ -f "$k" ]] && { echo "$k"; return; }
    k="${crt%.pem}.key"; [[ -f "$k" ]] && { echo "$k"; return; }
    k="${crt%_cert.pem}_key.pem"; [[ -f "$k" ]] && { echo "$k"; return; }
    k="$(dirname "$crt")/server.key"; [[ -f "$k" ]] && { echo "$k"; return; }
    echo ""
}

clean_input2() { echo "$1" | tr -d '\000-\037'; }

# ================================
# 真证书扫描 (多路径 + key 配对 + 过期剔除; hysteria 无 SAFE_PATHS, 真证书直接引用原路径)
# ================================
scan_certs() {
    FOUND_CERTS=()
    SEEN_TMP=()
    local f k d i src cid
    shopt -s nullglob
    local -a search_dirs=() labels=()
    [[ -d /root/catmi/cloudflare/certs ]] && { search_dirs+=(/root/catmi/cloudflare/certs); labels+=(cf-origin); }
    [[ -d /root/catmi/mihomo/conf/certs ]] && { search_dirs+=(/root/catmi/mihomo/conf/certs); labels+=(mihomo-certs); }
    [[ -f /etc/hysteria/server.crt ]] && { search_dirs+=(/etc/hysteria); labels+=(hysteria-self); }
    [[ -d /root/catmi ]] && { search_dirs+=(/root/catmi); labels+=(catmi-root); }
    [[ -d /etc/v2ray-agent/tls ]] && { search_dirs+=(/etc/v2ray-agent/tls); labels+=(v2ray-agent); }
    [[ -d /root/.acme.sh ]] && { search_dirs+=(/root/.acme.sh); labels+=(acme.sh); }
    [[ -d /etc/nginx/certs ]] && { search_dirs+=(/etc/nginx/certs); labels+=(nginx-certs); }
    [[ -d /home/web/certs ]] && { search_dirs+=(/home/web/certs); labels+=(web-certs); }
    # 现役证书: 旧 hysteria 配置里 tls.cert 引用 (提取 CERT_PATH, 用于 CA:TRUE 放行 + 在用标注)
    REF_CERT=""
    [[ -f /etc/hysteria/config.yaml ]] && REF_CERT=$(awk "/^  cert:/{print \$2; exit}" /etc/hysteria/config.yaml 2>/dev/null)
    [[ -z "$REF_CERT" && -f /etc/hysteria/config_server.yaml ]] && REF_CERT=$(awk "/^  cert:/{print \$2; exit}" /etc/hysteria/config_server.yaml 2>/dev/null)

    if command -v docker >/dev/null 2>&1; then
        cid=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -i nginx | head -1)
        if [[ -n "$cid" ]]; then
            src=$(docker inspect "$cid" --format '{{range .Mounts}}{{if eq .Destination "/etc/nginx/certs"}}{{.Source}}{{end}}{{end}}' 2>/dev/null)
            [[ -n "$src" && -d "$src" ]] && { search_dirs+=("$src"); labels+=("docker-nginx($cid)"); }
        fi
    fi
    for ((i=0; i<${#search_dirs[@]}; i++)); do
        d="${search_dirs[$i]}"
        for f in "$d"/*.pem "$d"/*.crt; do
            [[ -f "$f" ]] || continue
            [[ "$f" == *_key.pem || "$f" == *key*.pem ]] && continue
            case "$(basename "$f")" in
                ca.cer|fullchain.cer|*.issuer.cer|chain.cer|key.pem) continue ;;
            esac
            local dup=false sf
            for sf in "${SEEN_TMP[@]:-}"; do [[ "$sf" == "$f" ]] && dup=true && break; done
            $dup && continue
            SEEN_TMP+=("$f")
            # CA 证书默认跳过; 但若它是现役在用证书(被现有配置引用)则放行
            if openssl x509 -in "$f" -noout -text 2>/dev/null | grep -q "CA:TRUE"; then
                [[ "$f" == "$REF_CERT" ]] || continue
            fi
            cert_not_expired "$f" || continue
            k=$(find_key_for_cert "$f")
            FOUND_CERTS+=("$f|$k|${labels[$i]}")
        done
    done
    shopt -u nullglob

    # ---- 优化: 按证书内容去重 + 识别"现役在用"优先排序 ----
    if ((${#FOUND_CERTS[@]} > 0)); then
        local DEDUP=() seen_tp="" tp pair_k lbl2 inuse_cfg
        # "在用"判定来源1: 旧 hysteria 配置里 tls.cert 引用
        local used_paths=""
        for p in $(grep -hoE '^  cert: .*' /etc/hysteria/config.yaml 2>/dev/null | awk '{print $2}'); do
            used_paths+="$p "
        done
        # 来源2: mihomo 子配置里的 cert 引用 (1451 编排链)
        for p in $(grep -rhoE 'cert: *[^ ]' /root/catmi/mihomo/conf/config.d/ 2>/dev/null | grep -oE '/[^ ]+'); do
            used_paths+="$p "
        done
        local -a NEW=()
        local -A TP_SEEN=()
        for pair in "${FOUND_CERTS[@]}"; do
            local f="${pair%%|*}" rest
            tp=$(openssl x509 -in "$f" -noout -fingerprint -sha256 2>/dev/null | md5sum | cut -d' ' -f1)
            if [[ -n "${TP_SEEN[$tp]:-}" ]]; then
                # 同一内容证书: 保留第一条, 补充来源标注
                lbl2=""
                [[ "$used_paths" == *" $f "* ]] && lbl2="YES"
                continue
            fi
            TP_SEEN[$tp]=1
            local pair_rest="${pair#*|}"
            local orig_lbl="${pair_rest##*|}"
            local is_inuse=""
            local f_tp
            f_tp=$(openssl x509 -in "$f" -noout -fingerprint -sha256 2>/dev/null | md5sum | cut -d' ' -f1)
            for p in $used_paths; do
                [[ "$p" == "$f" ]] && is_inuse="⚑在用"
                # 多副本场景: 引用路径不同但证书相同也算在用
                [[ -f "$p" ]] && [[ "$f_tp" == "$(openssl x509 -in "$p" -noout -fingerprint -sha256 2>/dev/null | md5sum | cut -d' ' -f1)" ]] && is_inuse="⚑在用"
            done
            local final_lbl="$orig_lbl"
            [[ -n "$is_inuse" ]] && final_lbl="${orig_lbl}($is_inuse)"
            NEW+=("$f|${pair_rest%%|*}|$final_lbl")
        done
        # 排序: 在用 → 普通证书
        local -a IN=() NORM=()
        for pair in "${NEW[@]}"; do
            [[ "${pair##*|}" == *"⚑在用"* ]] && IN+=("$pair") || NORM+=("$pair")
        done
        FOUND_CERTS=()
        [[ ${#IN[@]} -gt 0 ]] && FOUND_CERTS+=("${IN[@]}")
        [[ ${#NORM[@]} -gt 0 ]] && FOUND_CERTS+=("${NORM[@]}")
    fi
}

# =========================================================
# 证书安装核心 (copy 副本 / link 符号链接) —— 唯一实现
#   面板交互流程 (ask_cert / node_add) 与 kctl 机器入口 (node_add_noninteractive)
#   都调用这里；不再各自写一份 cp/chown，避免"一处修好一处还坏"。
#   目标: 证书/私钥装到 $HY2_ETC 后，服务用户 (hysteria) 必须可读；
#         失败时给出可操作原因 (哪一步 / 哪个用户 / 缺什么权限)。
#   ★ 安全底线: 不把私钥放宽成"所有人可读"，只做 0644(证书)/0640(私钥) + 属组 hysteria，
#     或 setfacl u:hysteria:r--；任何一步做不到就如实拒绝，不静默降级。
# =========================================================
HY2_SERVICE_USER="${HY2_SERVICE_USER:-hysteria}"   # 伪根回归测试可覆盖；生产恒为 hysteria
CERT_INSTALL_NAME="default"                        # 调用方设置: 证书元数据按节点名存

hy2_svc_user_exists() { id -u "$HY2_SERVICE_USER" >/dev/null 2>&1; }

# 服务用户的主组名 (chown root:<组> 用; 有的系统没有同名组, 如 nobody→nogroup)
hy2_svc_group() {
    local g
    g=$(id -gn "$HY2_SERVICE_USER" 2>/dev/null) && [[ -n "$g" ]] && { printf '%s' "$g"; return 0; }
    printf '%s' "$HY2_SERVICE_USER"
}

hy2_can_read_as_svc() {  # $1=文件 → 0 可读 / 1 不可读 / 2 无法判定(服务用户或工具缺失)
    local f="$1" uid gid
    [[ -n "$f" && -e "$f" ]] || return 1
    hy2_svc_user_exists || return 2
    uid=$(id -u "$HY2_SERVICE_USER" 2>/dev/null) || return 2
    gid=$(id -g "$HY2_SERVICE_USER" 2>/dev/null) || return 2
    if command -v setpriv >/dev/null 2>&1; then
        setpriv --reuid="$uid" --regid="$gid" --clear-groups test -r "$f" 2>/dev/null && return 0 || return 1
    fi
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$HY2_SERVICE_USER" -- test -r "$f" >/dev/null 2>&1 && return 0 || return 1
    fi
    if command -v sudo >/dev/null 2>&1; then
        sudo -n -u "$HY2_SERVICE_USER" test -r "$f" >/dev/null 2>&1 && return 0 || return 1
    fi
    return 2
}

hy2_stat_brief() {  # $1=路径 → 一行权限摘要 (错误信息里带上，用户能自己核对)
    stat -c 'mode=%a owner=%U:%G type=%F' "$1" 2>/dev/null || printf 'stat 失败: %s' "$1"
}

hy2_mount_of() {  # $1=路径 → 所在挂载点 + 只读标记 (EROFS 定位用)
    awk -v d="$1" '
        { mp=$5; ro=($6 ~ /^ro,/ || $6 == "ro"); sub(/\\040/," ",mp);
          if (index(d, mp) == 1 && length(mp) > length(best)) { best=mp; r=ro } }
        END { if (best != "") printf "%s%s", best, (r ? " (ro 只读挂载)" : "") }' /proc/self/mountinfo 2>/dev/null
}

# 纯函数: 把"写目标失败"的原始错误翻译成可操作原因 (单测见 /tmp 证据; 只做文本映射, 不碰文件)
hy2_explain_write_error() {  # $1=目录 $2=原始错误文本 → stdout 输出人话原因
    local d="$1" raw="${2:-}" why out
    why="$(printf '%s' "$raw" | tail -1 | sed -E 's/^(bash|sh|cp|ln|chown|chmod): ([^:]*): //; s/^(bash|sh|cp|ln|chown|chmod): //')"
    why="${why:-未知错误(无 stderr)}"
    out="目录不可写: $d（$why）"
    if printf '%s' "$raw" | grep -qiE "read-only file system|只读文件系统|EROFS"; then
        out+="；该目录所在挂载点: $(hy2_mount_of "$d")。"
        out+="常见根因: 调用方进程的 /etc 被只读保护（systemd ProtectSystem=full|strict，或容器 ro 挂载），"
        out+="例如 PCC 的 pcc-server.service。处理: 在该服务单元加 ReadWritePaths=$d 后 "
        out+="systemctl daemon-reload && systemctl restart <单元名>；或改用 root SSH 会话执行面板/kctl。"
    elif printf '%s' "$raw" | grep -qiE "permission denied|权限不够|operation not permitted"; then
        out+="；当前身份 uid=$(id -u)($(id -un 2>/dev/null))，需要 $d 的写权限"
        out+="（以 root 执行仍报这个说明是挂载只读/ACL 限制，不是普通权限）"
    elif printf '%s' "$raw" | grep -qiE "no space left|空间不足"; then
        out+="；磁盘/inode 已满，先 df -h / df -i 清理"
    elif printf '%s' "$raw" | grep -qiE "not a directory|no such file"; then
        out+="；路径上级不存在或不是目录，先确认 $d 存在且是目录"
    fi
    printf '%s' "$out"
}

# 目标目录可写性预检: 先探针再动手，避免"cp 到一半才失败"。
hy2_dir_writable() {  # $1=目录 → 0 可写 / 1 不可写(原因写 HY2_WRITE_WHY)
    local d="$1" f out
    HY2_WRITE_WHY=""
    if [[ ! -d "$d" ]]; then
        HY2_WRITE_WHY="目标目录不存在: $d（先装内核或用面板建一次节点，会创建 $HY2_ETC）"
        return 1
    fi
    f="${d}/.hy2-wprobe.$$.$RANDOM"
    if out=$( { : > "$f"; } 2>&1 ); then rm -f "$f" 2>/dev/null; return 0; fi
    HY2_WRITE_WHY="$(hy2_explain_write_error "$d" "$out")"
    return 1
}

# 服务用户能否进入某个目录 (属组匹配 或 other 有 x 位)
hy2_svc_can_traverse() {  # $1=目录 → 0 可进入 / 1 不可
    local d="$1" mode gid
    mode=$(stat -c '%a' "$d" 2>/dev/null) || return 0
    [[ "$mode" =~ ^[0-7]+$ ]] || return 0
    if (( (8#$mode & 8#001) != 0 )); then return 0; fi
    gid=$(stat -c '%g' "$d" 2>/dev/null) || return 1
    id -G "$HY2_SERVICE_USER" 2>/dev/null | tr ' ' '\n' | grep -qx "$gid" || return 1
    (( (8#$mode & 8#010) != 0 ))
}

# 找第一个"服务用户进不去"的父目录 (报错用; 没有则空)
hy2_path_blocker() {  # $1=文件 → stdout 输出阻断目录
    local p; p="$(dirname "$1" 2>/dev/null)"
    while [[ -n "$p" && "$p" != "/" ]]; do
        if ! hy2_svc_can_traverse "$p"; then printf '%s' "$p"; return 0; fi
        p="$(dirname "$p")"
    done
    return 1
}

# 给服务用户加读权限 (优先 ACL, 退路属组)。成功动作写进 HY2_PERM_ACTIONS。
hy2_grant_svc_read() {  # $1=文件 → 0 已可读 / 1 失败 / 2 无法判定
    local f="$1" u="$HY2_SERVICE_USER" rc=0
    hy2_can_read_as_svc "$f"; rc=$?
    (( rc == 0 )) && return 0
    (( rc == 2 )) && return 2
    if command -v setfacl >/dev/null 2>&1; then
        if setfacl -m "u:${u}:r--" "$f" 2>/dev/null && hy2_can_read_as_svc "$f"; then
            HY2_PERM_ACTIONS+="setfacl -m u:${u}:r-- $f; "
            return 0
        fi
    fi
    # 退路: 属组换成服务用户的主组并 g+r (对私钥的暴露面等价于 ACL u:用户:r--)
    local g; g="$(hy2_svc_group)"
    if [[ -n "$g" ]] && chgrp "$g" "$f" 2>/dev/null && chmod g+r "$f" 2>/dev/null && hy2_can_read_as_svc "$f"; then
        HY2_PERM_ACTIONS+="chgrp ${g} $f; chmod g+r $f; "
        return 0
    fi
    return 1
}

# 续期目录默认 ACL: 让续期生成的新文件也带服务用户读权限 (尽力而为，失败只警告)
hy2_grant_dir_default_acl() {  # $1=目录 → 0 已设置/已存在 / 1 不需要或失败
    local d="$1" u="$HY2_SERVICE_USER"
    [[ -d "$d" ]] || return 1
    command -v setfacl >/dev/null 2>&1 || return 1
    getfacl -p "$d" 2>/dev/null | grep -q "^default:user:${u}:" && return 0
    setfacl -d -m "u:${u}:r--" "$d" 2>/dev/null || return 1
    HY2_PERM_ACTIONS+="setfacl -d -m u:${u}:r-- $d (续期新文件继承读权限); "
    return 0
}

# 续期管理型目录: 这些目录里的证书由 ACME/面板自动续期，默认直引(link)而不是复制
hy2_cert_renewal_dir() {  # $1=路径 → 0 = 续期目录
    case "$1" in
        /home/web/certs/*|/root/.acme.sh/*|/etc/letsencrypt/live/*|/etc/letsencrypt/archive/*|\
        /var/lib/caddy/*|/root/.local/share/caddy/*|/etc/caddy/certs/*|/etc/nginx/ssl/acme/*|\
        */acme.sh/*|*/letsencrypt/live/*|*/certs/*)
            return 0 ;;
    esac
    return 1
}

cert_mode_guess() {  # $1=证书路径 → auto 模式的默认值 (link|copy)
    if hy2_cert_renewal_dir "$1"; then printf 'link'; else printf 'copy'; fi
}

_cert_abs() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$PWD" "$1" ;; esac; }

cert_meta_dir() { printf '%s/certmeta' "$INSTALL_DIR"; }

# 证书元数据 (kctl server nodes / server certs 用它判断 copy|link、源路径、副本是否落后)
cert_meta_write() {  # $1=节点名 $2=mode $3=证书源 $4=私钥源 $5=证书目标 $6=私钥目标 $7=域名
    local d; d="$(cert_meta_dir)"
    mkdir -p "$d" 2>/dev/null || return 0
    python3 - "$d/$1.json" "$@" <<'PY' 2>/dev/null || true
import datetime, hashlib, json, os, sys
path, name, mode, crt_src, key_src, crt_dst, key_dst, domain = sys.argv[1:9]
def sha(p):
    try:
        h = hashlib.sha256()
        with open(p, "rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        return h.hexdigest()
    except Exception:
        return ""
doc = {
    "name": name, "mode": mode, "domain": domain,
    "cert_source": crt_src, "key_source": key_src,
    "cert_path": crt_dst, "key_path": key_dst,
    "cert_sha256": sha(crt_dst), "key_sha256": sha(key_dst),
    "source_cert_sha256": sha(crt_src), "source_key_sha256": sha(key_src),
    "installed_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(doc, f, ensure_ascii=False, indent=2)
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY
    return 0
}

# cert_install_core <copy|link|auto> <节点名> <证书> <私钥> <域名>
#   0 = 安装完成 (CERT_PATH / KEY_PATH / CERT_MODE 就绪, CERT_INSTALL_NOTE 为人话说明)
#   1 = 失败 (CERT_INSTALL_STEP=失败步骤, CERT_INSTALL_ERR=可操作原因)
#   2 = 参数/源文件问题
#   只改 $HY2_ETC 里新建的副本；link 模式在源文件上仅加"服务用户可读"(ACL/属组)。
cert_install_core() {
    local mode="$1" name="$2" crt="$3" key="$4" domain="$5"
    local crt_src key_src crt_dst key_dst uid_txt rc out f
    CERT_PATH=""; KEY_PATH=""; CERT_MODE=""; CERT_INSTALL_ERR=""; CERT_INSTALL_STEP=""
    CERT_INSTALL_NOTE=""; CERT_INSTALL_WARN=""; HY2_PERM_ACTIONS=""
    uid_txt="uid=$(id -u)($(id -un 2>/dev/null))"

    [[ -n "$mode" ]] || mode="auto"
    case "$mode" in copy|link|auto) ;; *) CERT_INSTALL_STEP="参数"; CERT_INSTALL_ERR="证书安装模式非法: '$mode' (只允许 copy|link|auto)"; return 2 ;; esac
    CERT_INSTALL_NAME="${name:-default}"

    if [[ -z "$crt" || -z "$key" ]]; then
        CERT_INSTALL_STEP="参数"; CERT_INSTALL_ERR="缺少证书或私钥路径 (cert='$crt' key='$key')"; return 2
    fi
    [[ -e "$crt" ]] || { CERT_INSTALL_STEP="源文件"; CERT_INSTALL_ERR="证书不存在: $crt"; return 2; }
    [[ -e "$key" ]] || { CERT_INSTALL_STEP="源文件"; CERT_INSTALL_ERR="私钥不存在: $key"; return 2; }
    if [[ ! -r "$crt" ]]; then
        CERT_INSTALL_STEP="读源文件"
        CERT_INSTALL_ERR="读不到证书源文件: $crt ($(hy2_stat_brief "$crt")); 当前身份 $uid_txt; 需要让执行用户先可读 (chmod a+r 或 chown 给执行用户)"
        return 1
    fi
    if [[ ! -r "$key" ]]; then
        CERT_INSTALL_STEP="读源文件"
        CERT_INSTALL_ERR="读不到私钥源文件: $key ($(hy2_stat_brief "$key")); 当前身份 $uid_txt; 需要让执行用户先可读"
        return 1
    fi

    crt_src="$(_cert_abs "$crt")"; key_src="$(_cert_abs "$key")"
    [[ -n "$domain" ]] || domain="$(extract_cert_domain "$crt_src")"
    [[ -n "$domain" ]] || domain="$(basename "$crt_src" | sed -E 's/\.(crt|pem|cer)$//')"
    crt_dst="${HY2_ETC}/cert-${domain}.crt"
    key_dst="${HY2_ETC}/key-${domain}.key"

    local auto_note=""
    if [[ "$mode" == "auto" ]]; then
        mode="$(cert_mode_guess "$crt_src")"
        auto_note="未指定证书模式，按源路径自动选择 mode=$mode"
    fi
    CERT_MODE="$mode"

    if ! hy2_dir_writable "$HY2_ETC"; then
        CERT_INSTALL_STEP="写目标目录"
        CERT_INSTALL_ERR="证书安装失败[$mode]：$HY2_WRITE_WHY"
        return 1
    fi

    if [[ "$mode" == "link" ]]; then
        # ---- 直引: 先排除"路径进不去"，再解决可读，最后建链接（绝不先建断链）----
        local blk0=""; blk0="$(hy2_path_blocker "$crt_src" 2>/dev/null)"
        if [[ -z "$blk0" ]]; then blk0="$(hy2_path_blocker "$key_src" 2>/dev/null)"; fi
        if [[ -n "$blk0" ]]; then
            CERT_INSTALL_STEP="授权源文件"
            CERT_INSTALL_ERR="直引(link)失败：目录 $blk0 ($(hy2_stat_brief "$blk0")) 对 ${HY2_SERVICE_USER} 缺 x 位，进不去源文件所在目录。"
            CERT_INSTALL_ERR+="修正: chmod o+x $blk0，或 chgrp $(hy2_svc_group) $blk0 && chmod g+x $blk0。"
            CERT_INSTALL_ERR+="未改动任何源文件权限，也未降级为复制；确需复制请显式 --cert-mode copy。"
            return 1
        fi
        for f in "$crt_src" "$key_src"; do
            hy2_can_read_as_svc "$f" && continue
            if ! hy2_grant_svc_read "$f"; then
                CERT_INSTALL_STEP="授权源文件"
                local blk; blk="$(hy2_path_blocker "$f" 2>/dev/null)"
                CERT_INSTALL_ERR="直引(link)失败：${HY2_SERVICE_USER} 用户读不到源文件 $f ($(hy2_stat_brief "$f"))。"
                if [[ -n "$blk" ]]; then
                    CERT_INSTALL_ERR+="路径遍历被阻断: 目录 $blk ($(hy2_stat_brief "$blk")) 对 ${HY2_SERVICE_USER} 缺 x 位（进不去子目录）。"
                    CERT_INSTALL_ERR+="修正: chmod o+x $blk，或 chgrp $(hy2_svc_group) $blk && chmod g+x $blk。"
                fi
                CERT_INSTALL_ERR+="需要: setfacl -m u:${HY2_SERVICE_USER}:r-- $f（或 chgrp $(hy2_svc_group) $f && chmod g+r $f）。"
                CERT_INSTALL_ERR+="已拒绝静默降级为复制（复制不跟随续期，正是你要避免的问题）；确需复制请显式 --cert-mode copy。"
                return 1
            fi
        done
        # 续期后新文件也带读权限: 给续期目录加默认 ACL (尽力而为)
        local dflt_note=""
        if hy2_cert_renewal_dir "$crt_src"; then
            if hy2_grant_dir_default_acl "$(dirname "$crt_src")"; then
                dflt_note="已给 $(dirname "$crt_src") 加默认 ACL"
            else
                CERT_INSTALL_WARN+="续期目录 $(dirname "$crt_src") 未设置默认 ACL: 续期若生成新文件可能丢 ${HY2_SERVICE_USER} 读权限，届时需重新授权; "
            fi
        fi
        out=$(ln -sfn -- "$crt_src" "$crt_dst" 2>&1); rc=$?
        if (( rc != 0 )); then
            CERT_INSTALL_STEP="建符号链接"
            CERT_INSTALL_ERR="建证书符号链接失败: $crt_dst -> $crt_src (ln rc=$rc: ${out:-无输出})。目标已存在且不是普通文件/链接? 先手工 rm -f $crt_dst 再试"
            return 1
        fi
        out=$(ln -sfn -- "$key_src" "$key_dst" 2>&1); rc=$?
        if (( rc != 0 )); then
            rm -f -- "$crt_dst" 2>/dev/null
            CERT_INSTALL_STEP="建符号链接"
            CERT_INSTALL_ERR="建私钥符号链接失败: $key_dst -> $key_src (ln rc=$rc: ${out:-无输出})"
            return 1
        fi
        if [[ ! -L "$crt_dst" || ! -L "$key_dst" ]]; then
            CERT_INSTALL_STEP="建符号链接"
            CERT_INSTALL_ERR="建链接后目标不是符号链接: $crt_dst ($(hy2_stat_brief "$crt_dst")); 该路径可能被目录占用，先 rm -rf $crt_dst $key_dst 再重试"
            return 1
        fi
        # 链接建立后再核一次最终可读性（防源路径某一级目录缺 x 位）
        for f in "$crt_dst" "$key_dst"; do
            if ! hy2_can_read_as_svc "$f"; then
                CERT_INSTALL_STEP="校验可读性"
                CERT_INSTALL_ERR="直引(link)已建立但 ${HY2_SERVICE_USER} 仍读不到 $f (源 $(readlink -f "$f" 2>/dev/null); 检查源路径每一级目录的 x 位)"
                rm -f -- "$crt_dst" "$key_dst" 2>/dev/null
                return 1
            fi
        done
        CERT_PATH="$crt_dst"; KEY_PATH="$key_dst"
        CERT_INSTALL_NOTE="${auto_note:+$auto_note；}直引(link): $crt_dst -> $crt_src；源证书续期后链接自动指向新内容（目标路径不变），但 hysteria 只在启动时读证书 → 续期后需重启节点"
        [[ -n "$HY2_PERM_ACTIONS" ]] && CERT_INSTALL_NOTE+="；已授权: $HY2_PERM_ACTIONS"
        [[ -n "$dflt_note" ]] && CERT_INSTALL_NOTE+="；$dflt_note"
        cert_meta_write "$CERT_INSTALL_NAME" link "$crt_src" "$key_src" "$crt_dst" "$key_dst" "$domain"
        return 0
    fi

    # ---- 复制: 副本进 $HY2_ETC, 属主 root:hysteria, 证书 0644 / 私钥 0640 ----
    # 目标若是上次 link 模式留下的符号链接, 必须先删链接: 否则 cp 会顺着链接写穿到源文件
    # (cp 会直接报 "are the same file")。
    for f in "$crt_dst" "$key_dst"; do
        if [[ -L "$f" ]]; then
            out=$(rm -f -- "$f" 2>&1) || true
            [[ -e "$f" ]] && { CERT_INSTALL_STEP="复制证书"; CERT_INSTALL_ERR="切换 copy 模式时无法删除旧的符号链接 $f"; return 1; }
        fi
    done
    out=$(cp -f -- "$crt_src" "$crt_dst" 2>&1); rc=$?
    if (( rc != 0 )); then
        CERT_INSTALL_STEP="复制证书"
        CERT_INSTALL_ERR="复制证书失败: $crt_src -> $crt_dst (cp rc=$rc: ${out:-无输出}); 当前身份 $uid_txt; 目标目录 $(hy2_stat_brief "$HY2_ETC")"
        CERT_INSTALL_ERR+="；$(hy2_explain_write_error "$HY2_ETC" "$out")"
        return 1
    fi
    if [[ ! -f "$crt_dst" ]]; then
        CERT_INSTALL_STEP="复制证书"
        CERT_INSTALL_ERR="复制后目标不是普通文件: $crt_dst ($(hy2_stat_brief "$crt_dst"))；该路径可能被目录占用，先 rm -rf $crt_dst 再重试"
        return 1
    fi
    out=$(cp -f -- "$key_src" "$key_dst" 2>&1); rc=$?
    if (( rc != 0 )); then
        rm -f -- "$crt_dst" 2>/dev/null
        CERT_INSTALL_STEP="复制私钥"
        CERT_INSTALL_ERR="复制私钥失败: $key_src -> $key_dst (cp rc=$rc: ${out:-无输出}); 当前身份 $uid_txt"
        CERT_INSTALL_ERR+="；$(hy2_explain_write_error "$HY2_ETC" "$out")"
        return 1
    fi
    if [[ ! -f "$key_dst" ]]; then
        CERT_INSTALL_STEP="复制私钥"
        CERT_INSTALL_ERR="复制后私钥目标不是普通文件: $key_dst ($(hy2_stat_brief "$key_dst"))；该路径可能被目录占用，先 rm -rf $key_dst 再重试"
        return 1
    fi
    if ! hy2_svc_user_exists; then
        CERT_INSTALL_STEP="chown"
        CERT_INSTALL_ERR="系统里没有 ${HY2_SERVICE_USER} 用户（hysteria 内核未安装？）。先装内核，或创建该用户后再建节点"
        return 1
    fi
    if ! out=$(chown "root:$(hy2_svc_group)" "$crt_dst" "$key_dst" 2>&1); then
        CERT_INSTALL_STEP="chown"
        CERT_INSTALL_ERR="复制后改属主失败: chown root:$(hy2_svc_group) $crt_dst $key_dst (${out:-无输出})"
        return 1
    fi
    chmod 644 "$crt_dst" 2>/dev/null
    chmod 640 "$key_dst" 2>/dev/null
    for f in "$crt_dst" "$key_dst"; do
        if ! hy2_can_read_as_svc "$f"; then
            CERT_INSTALL_STEP="校验可读性"
            CERT_INSTALL_ERR="复制完成但 ${HY2_SERVICE_USER} 读不到 $f ($(hy2_stat_brief "$f"))；修正: chown root:$(hy2_svc_group) $f && chmod 640 $f (或 setfacl -m u:${HY2_SERVICE_USER}:r-- $f)"
            return 1
        fi
    done
    CERT_PATH="$crt_dst"; KEY_PATH="$key_dst"
    CERT_INSTALL_NOTE="${auto_note:+$auto_note；}复制(copy): $crt_src -> $crt_dst (root:$(hy2_svc_group) 644/640)"
    if hy2_cert_renewal_dir "$crt_src"; then
        CERT_INSTALL_WARN+="源证书位于续期目录 $(dirname "$crt_src"): 副本不随续期更新，续期后需重新复制/重建节点（想自动跟随请用 --cert-mode link）; "
    fi
    cert_meta_write "$CERT_INSTALL_NAME" copy "$crt_src" "$key_src" "$crt_dst" "$key_dst" "$domain"
    return 0
}

# ================================
# 证书方案选择 (默认自签; 扫描/手动可选)
# 输出全局: CERT_PATH, KEY_PATH, CERT_DOMAIN, CERT_TRUSTED
# ================================
ask_cert() {
    CERT_TRUSTED=false
    CERT_MODE=""; CERT_INSTALL_NOTE=""; CERT_INSTALL_WARN=""
    local choice f pair lbl default_choice="" usable=()
    echo "  证书方案：" >&2
    echo "  1) 自签证书 (默认, ECDSA+SAN, 无需域名)" >&2
    echo "  2) 扫描本机已有证书 (ACME/nginx/CF Origin CA, CA可信)" >&2
    echo "  3) 手动输入证书路径" >&2
    printf "  选择 (默认1): " >&2
    read -r choice
    choice=$(clean_input2 "$choice")

    case "$choice" in
        2)
            scan_certs
            if ((${#FOUND_CERTS[@]} == 0)); then
                print_warning "未扫描到可用证书, 退回自签"
                CERT_PATH="/etc/hysteria/server.crt"; KEY_PATH="/etc/hysteria/server.key"; CERT_DOMAIN="$MASQ_DOMAIN"; CERT_TRUSTED=false
                return 0
            fi
            echo "  检测到已有证书:" >&2
            local i=1
            usable=()
            for pair in "${FOUND_CERTS[@]}"; do
                f="${pair%%|*}"; k="${pair#*|}"; k="${k%%|*}"; lbl="${pair##*|}"
                if [[ -n "$k" && -f "$k" ]] && cert_not_expired "$f"; then
                    echo "    $i) $(extract_cert_domain "$f") (有密钥, 来源: $lbl)" >&2
                    [[ -z "$default_choice" ]] && default_choice="$i"
                    usable+=("$i|${f%%|*}|$k")
                else
                    echo "    $i) $(extract_cert_domain "$f") (无密钥或已过期, 忽略)" >&2
                fi
                ((i++))
            done
            echo "    $i) 手动输入路径" >&2
            echo "    $((i+1))) 退回自签" >&2
            printf "  选择 (默认 ${default_choice:-1}): " >&2
            read -r choice
            choice=$(clean_input2 "$choice")
            [[ -z "$choice" ]] && choice="$default_choice"

            # 手动路径 / 退回自签
            if [[ "$choice" =~ ^[0-9]+$ ]] && [[ "$choice" == "$i" || "$choice" == "$((i+1))" ]]; then
                if [[ "$choice" == "$i" ]]; then
                    printf "  证书 crt 路径: " >&2; read -r f
                    CERT_PATH=$(clean_input2 "$f")
                    printf "  证书 key 路径: " >&2; read -r f
                    KEY_PATH=$(clean_input2 "$f")
                    if [[ -f "$CERT_PATH" ]] && [[ -f "$KEY_PATH" ]] && cert_not_expired "$CERT_PATH"; then :; else
                        print_warning "路径无效, 退回自签"
                        CERT_PATH="/etc/hysteria/server.crt"; KEY_PATH="/etc/hysteria/server.key"; CERT_DOMAIN="$MASQ_DOMAIN"; CERT_TRUSTED=false
                        return 0
                    fi
                else
                    CERT_PATH="/etc/hysteria/server.crt"; KEY_PATH="/etc/hysteria/server.key"; CERT_DOMAIN="$MASQ_DOMAIN"; CERT_TRUSTED=false
                    return 0
                fi
            fi

            # 选号查表 (覆盖所有显示序号)
            local matched="" p
            for p in "${usable[@]}"; do
                if [[ "${p%%|*}" == "$choice" ]]; then matched="$p"; break; fi
            done
            if [[ -n "$matched" ]]; then
                CERT_PATH="${matched#*|}"; CERT_PATH="${CERT_PATH%%|*}"
                KEY_PATH="${matched##*|}"
            elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice < i )); then
                print_error "序号 $choice 的证书无可用 key 或已过期, 退回自签"
                CERT_PATH="/etc/hysteria/server.crt"; KEY_PATH="/etc/hysteria/server.key"; CERT_DOMAIN="$MASQ_DOMAIN"; CERT_TRUSTED=false
                return 0
            fi

            # 通用校验 + 安装 (copy 副本 / link 直引; 装完必须 hysteria 可读)
            CERT_DOMAIN=$(extract_cert_domain "$CERT_PATH")
            cert_is_trusted "$CERT_PATH" && CERT_TRUSTED=true
            if [[ "$CERT_PATH" != "${HY2_ETC}/"* ]]; then
                if cert_install_core auto "$CERT_INSTALL_NAME" "$CERT_PATH" "$KEY_PATH" "$CERT_DOMAIN"; then
                    print_info "$CERT_INSTALL_NOTE"
                    [[ -n "$CERT_INSTALL_WARN" ]] && print_warning "$CERT_INSTALL_WARN"
                else
                    print_error "证书安装失败 (步骤: $CERT_INSTALL_STEP): $CERT_INSTALL_ERR"
                    print_warning "已退回自签证书 (节点仍可用, 但客户端需锁指纹)"
                    CERT_PATH="${HY2_ETC}/server.crt"; KEY_PATH="${HY2_ETC}/server.key"; CERT_DOMAIN="$MASQ_DOMAIN"; CERT_TRUSTED=false
                    return 0
                fi
            fi
            print_ok "使用证书: $CERT_DOMAIN (crt=$CERT_PATH key=$KEY_PATH mode=${CERT_MODE:-in-place})"
            return 0
            ;;
        3)
            printf "  证书 crt 路径: " >&2; read -r f
            CERT_PATH=$(clean_input2 "$f")
            printf "  证书 key 路径: " >&2; read -r f
            KEY_PATH=$(clean_input2 "$f")
            if [[ -f "$CERT_PATH" && -f "$KEY_PATH" ]] && cert_not_expired "$CERT_PATH"; then
                CERT_DOMAIN=$(extract_cert_domain "$CERT_PATH")
                cert_is_trusted "$CERT_PATH" && CERT_TRUSTED=true
                if [[ "$CERT_PATH" != "${HY2_ETC}/"* ]]; then
                    if cert_install_core auto "$CERT_INSTALL_NAME" "$CERT_PATH" "$KEY_PATH" "$CERT_DOMAIN"; then
                        print_info "$CERT_INSTALL_NOTE"
                        [[ -n "$CERT_INSTALL_WARN" ]] && print_warning "$CERT_INSTALL_WARN"
                    else
                        print_error "证书安装失败 (步骤: $CERT_INSTALL_STEP): $CERT_INSTALL_ERR"
                        print_warning "已退回自签证书 (节点仍可用, 但客户端需锁指纹)"
                        CERT_PATH="${HY2_ETC}/server.crt"; KEY_PATH="${HY2_ETC}/server.key"; CERT_DOMAIN="$MASQ_DOMAIN"; CERT_TRUSTED=false
                        return 0
                    fi
                fi
                print_ok "使用手动证书: $CERT_DOMAIN (mode=${CERT_MODE:-in-place})"
                return 0
            fi
            print_warning "路径无效或证书已过期, 退回自签"
            CERT_PATH="/etc/hysteria/server.crt"; KEY_PATH="/etc/hysteria/server.key"; CERT_DOMAIN="$MASQ_DOMAIN"; CERT_TRUSTED=false
            return 0
            ;;
    esac

    # 默认: 自签
    CERT_PATH="/etc/hysteria/server.crt"
    KEY_PATH="/etc/hysteria/server.key"
    CERT_DOMAIN="$MASQ_DOMAIN"
    CERT_TRUSTED=false
    return 0
}


# ================================
# 参数校验核心 (交互面板与 kctl 机器入口共用, 唯一实现)
# ================================

# 从 yaml 的 listen 值里取出"端口/区间"部分 (唯一实现)
#   ":32111" / "[::]:32112" / "0.0.0.0:32111" / "127.0.0.1:32111" / "32111" → 32111
#   ":30000-31000" → 30000-31000
# 老写法 `sed 's/^[^0-9]*//'` 只对"以非数字开头"的 listen 成立 —— `--listen-host 0.0.0.0`
# 生成的 "0.0.0.0:32111" 会原样留下, 被误判成非法; 改成"去引号/空格后取最后一个冒号之后"。
listen_portspec() {
    local v="${1:-}"
    v=$(printf '%s' "$v" | tr -d ' "'"'"'')
    [[ -z "$v" ]] && { printf '%s' ""; return 0; }
    if [[ "$v" == *:* ]]; then printf '%s' "${v##*:}"; else printf '%s' "$v"; fi
}

# 是否合法 IP 字面量 (IPv4/IPv6; 用于 --listen-host)
hy2_is_ip_literal() {
    local a="${1:-}"
    [[ -z "$a" ]] && return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress,sys
try: ipaddress.ip_address(sys.argv[1])
except Exception: raise SystemExit(1)' "$a" 2>/dev/null && return 0 || return 1
    fi
    [[ "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && return 0
    [[ "$a" == *:* && "$a" =~ ^[0-9a-fA-F:]+$ ]] && return 0
    return 1
}

# 端口跳跃区间校验: <区间> [strict|warn]
#   0 = 合法 (HOP_RANGE/HOP_START/HOP_END 就绪; 跨度 >10000 时 HOP_WARN 为提示语)
#   2 = 非法 (HOP_ERR 为原因; strict 模式把"跨度过大"也算非法 → kctl exit 2)
hop_validate_range() {
    local range="$1" strictness="${2:-warn}" start end
    HOP_RANGE=""; HOP_START=""; HOP_END=""; HOP_ERR=""; HOP_WARN=""
    [[ -n "$range" ]] || { HOP_ERR="端口跳跃区间为空 (形如 30000-31000)"; return 2; }
    if ! [[ "$range" =~ ^[0-9]+-[0-9]+$ ]]; then
        HOP_ERR="端口跳跃区间格式应为 起始-结束 (如 30000-31000): '$range'"; return 2
    fi
    start="${range%%-*}"; end="${range##*-}"
    (( start >= 1024 )) || { HOP_ERR="端口跳跃起始端口必须 ≥1024 (当前 $start)"; return 2; }
    (( start <= end )) || { HOP_ERR="端口跳跃区间起点大于终点: $range"; return 2; }
    (( end <= 65535 )) || { HOP_ERR="端口跳跃结束端口必须 ≤65535 (当前 $end)"; return 2; }
    if (( end - start > 10000 )); then
        HOP_WARN="端口跳跃跨度 $((end - start)) 个端口偏大 (建议 1-2 千; 每个端口一条防火墙规则)"
        [[ "$strictness" == "strict" ]] && { HOP_ERR="$HOP_WARN (超过 10000 上限)"; return 2; }
    fi
    HOP_RANGE="$range"; HOP_START="$start"; HOP_END="$end"
    return 0
}

# ================================
# 空闲端口区间探测 (只读) —— "--hop-count N / 填个数自动找区间 / kctl server ports free"
# 的**唯一实现** (kctl 不另写探测逻辑, 只经 __pick_hop_range 机器入口调这里)
#   调用: pick_free_hop_range <count> [基准区间] [强制起点] [udp|tcp|both]
#     成功: 0; 结果 JSON 写 HOP_PICK_JSON, 供上层取 range/skipped/methods/scanned_ms
#     参数/基准非法: 2 (HOP_PICK_ERR);  找不到连续空闲窗口: 5 (CONFLICT, HOP_PICK_ERR 带建议)
#   口径与面板既有实现一致:
#     · 已占用来源 1: generate_port 用的 `ss -lun/-ltn` 口径 (只看首端口, 因为内核对区间只 bind 起点)
#     · 已占用来源 2: 别的节点 yaml 里 `listen:` 的整个区间 (内核 nft REDIRECT 会把整段都收走)
#     · 探测方式: 对每个候选端口做 TCP/UDP bind (0.0.0.0 / [::]), 与
#       _shunt_preflight_candidate 里的 port_free 同一思路, 但收敛为"双栈一次探";
#       第 4 参 proto: both(默认, 保守) | udp | tcp —— hysteria 是 UDP, 但同端口号
#       可能被别的程序的 TCP 监听占着, 所以默认两边都探, `kctl server ports free` 可收窄
#   只读: 不 bind 常驻、不写文件、不碰防火墙; TOCTOU 由内核启动时二次校验兜底
# ================================
pick_free_hop_range() {
    local count="${1:-}" base="${2:-30000-31000}" forced="${3:-}" proto="${4:-both}" base_start base_end
    HOP_PICK_JSON=""; HOP_PICK_ERR=""
    case "$proto" in
        udp|tcp|both) ;;
        *) HOP_PICK_ERR="探测协议只允许 udp|tcp|both (当前 '$proto')"; return 2 ;;
    esac
    [[ -n "$count" ]] || { HOP_PICK_ERR="缺少跳跃端口个数"; return 2; }
    if ! [[ "$count" =~ ^[0-9]+$ ]] || (( count < 1 || count > 100 )); then
        HOP_PICK_ERR="跳跃端口个数应为 1-100 的整数 (当前 '$count')"; return 2
    fi
    # 基准区间只是**扫描窗口**, 不是最终的跳跃区间: 所以这里用 warn 而不是 strict
    # (strict 的"跨度 ≤10000"是针对最终 hop range 的防火墙规则数; 扫描窗口
    #  10000-65000 这种大窗口是正常的, 选出来的区间仍会被 hop_validate_range strict 收口)
    if ! hop_validate_range "$base" warn; then
        HOP_PICK_ERR="基准区间非法: $HOP_ERR"; return 2
    fi
    base_start="$HOP_START"; base_end="$HOP_END"
    if [[ -n "$forced" ]]; then
        if ! [[ "$forced" =~ ^[0-9]+$ ]] || (( forced < 1024 || forced > 65535 )); then
            HOP_PICK_ERR="固定起点端口非法: '$forced' (1024-65535)"; return 2
        fi
        if (( forced + count - 1 > 65535 )); then
            HOP_PICK_ERR="固定起点 $forced + $count 个端口越过 65535"; return 2
        fi
    fi
    if (( forced == 0 )) && (( base_end - base_start + 1 < count )); then
        HOP_PICK_ERR="基准区间 $base_start-$base_end 只有 $((base_end - base_start + 1)) 个端口, 装不下 $count 个: 换更大的基准区间或用 --hop-base 指定"
        return 2
    fi
    local json rc
    json=$(python3 - "$count" "$base_start" "$base_end" "$forced" "$HY2_ETC" "$proto" <<'PY'
import errno, json, os, re, socket, subprocess, sys, time

t0 = time.time()
count = int(sys.argv[1]); bstart = int(sys.argv[2]); bend = int(sys.argv[3])
forced = int(sys.argv[4] or 0); etc = sys.argv[5]
proto = (sys.argv[6] or "both").lower()
if proto not in ("udp", "tcp", "both"):
    proto = "both"
# 要探的 socket 类型 / ss 口径 / 人读标签 (proto 只影响"探哪半边", 不影响结果形状)
SOCK_TYPES = {"udp": (socket.SOCK_DGRAM,), "tcp": (socket.SOCK_STREAM,),
              "both": (socket.SOCK_STREAM, socket.SOCK_DGRAM)}[proto]
SS_ARGS = {"udp": (["ss", "-H", "-lun"],), "tcp": (["ss", "-H", "-ltn"],),
           "both": (["ss", "-H", "-lun"], ["ss", "-H", "-ltn"])}[proto]
SS_LABEL = {"udp": "ss -lun", "tcp": "ss -ltn", "both": "ss -lun/-ltn"}[proto]
BIND_LABEL = {"udp": "UDP", "tcp": "TCP", "both": "TCP+UDP"}[proto]
BUDGET = float(os.environ.get("HY2_HOP_SCAN_BUDGET", "3"))   # 扫描时间预算(秒)
MAX_CAND = 500


def out(doc, rc):
    print(json.dumps(doc, ensure_ascii=False))
    sys.exit(rc)


def reason_of(p):
    return reason.get(p, "")


# ---- 已占用: ss 口径 (与 generate_port 一致) + 其它节点 listen 区间 ----
reason = {}
ss_out = ""
for args in SS_ARGS:
    try:
        ss_out += subprocess.run(args, capture_output=True, text=True, timeout=5).stdout
    except Exception:
        pass
for line in ss_out.splitlines():
    f = line.split()
    if len(f) < 4:
        continue
    loc = f[3] if f[0] in ("UNCONN", "LISTEN", "ESTAB", "CLOSE-WAIT", "SYN-SENT", "TIME-WAIT") else f[0]
    m = re.search(r":(\d+)$", loc)
    if m:
        reason[int(m.group(1))] = "ss 里已有监听"

# 其它节点 yaml 的 listen 区间: 内核对区间只在起点 bind, 但整段都会被 nft REDIRECT 收走
node_ranges = []
try:
    for fn in sorted(os.listdir(etc)):
        if not fn.endswith(".yaml"):
            continue
        try:
            text = open(os.path.join(etc, fn), encoding="utf-8", errors="replace").read()
        except Exception:
            continue
        m = re.search(r'^[ \t]*listen:[ \t]*["\']?[^:"\']*:(\d+)(?:-(\d+))?', text, re.M)
        if not m:
            continue
        s = int(m.group(1)); e = int(m.group(2) or m.group(1))
        node_ranges.append((fn, s, e))
        for p in range(s, min(e, 65535) + 1):
            reason.setdefault(p, "被节点 %s 的 listen %d-%d 占用" % (fn[:-5], s, e))
except Exception:
    pass

cache = {}


def bindable(p):
    """本 proto 下能 bind 才算空闲; 优先双栈 :: (v6only=0) 一次覆盖 v4/v6"""
    if p in cache:
        return cache[p]
    ok = True
    probed_any = False
    # ★ 必须**两个族都探**: 实测(Linux 6.x) 在 0.0.0.0:p 已被别的进程占用时,
    #   bind(::, v6only=0) 仍然成功 —— 所以"v6 双栈 bind 成功就算空闲"是错的,
    #   会漏掉纯 IPv4 的占用者(用户报的"手动填端口各种冲突"就是这一类)。
    #   原先这里 v6 成功就 break, 现已改成 v4/v6 都探, 任一失败即视为被占。
    for fam, addr, dual in ((socket.AF_INET, "0.0.0.0", False), (socket.AF_INET6, "::", True)):
        fam_usable = True
        for typ in SOCK_TYPES:
            s = socket.socket(fam, typ)
            try:
                if dual:
                    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                s.bind((addr, p))
            except OSError as e:
                if fam == socket.AF_INET6 and e.errno in (errno.EAFNOSUPPORT, errno.EADDRNOTAVAIL, errno.EPROTONOSUPPORT):
                    fam_usable = False
                    break
                ok = False
            finally:
                s.close()
        if fam_usable:
            probed_any = True
    cache[p] = ok and probed_any
    return cache[p]


def window_blocked(start):
    blocked = []
    for p in range(start, start + count):
        if not bindable(p):
            blocked.append({"port": p, "why": reason_of(p) or ("%s bind 失败 (有程序在监听)" % BIND_LABEL)})
    return blocked


cands = [forced] if forced else range(bstart, min(bend, 65535) - count + 2)
skipped = []
n_cand = 0
truncated = False
for start in cands:
    n_cand += 1
    if n_cand > MAX_CAND:
        truncated = True
        break
    if time.time() - t0 > BUDGET:
        truncated = True
        break
    blocked = window_blocked(start)
    if not blocked:
        out({
            "ok": True, "range": "%d-%d" % (start, start + count - 1), "start": start,
            "end": start + count - 1, "count": count,
            "base": [bstart, bend], "forced_start": forced or None,
            "mode": "forced" if forced else "scan",
            "proto": proto,
            "scanned_ms": int((time.time() - t0) * 1000),
            "candidates_scanned": n_cand, "candidates_truncated": truncated,
            "skipped": skipped[:20], "skipped_count": len(skipped),
            "probed_ports": len(cache),
            "other_node_ranges": [{"node": n, "listen": "%d-%d" % (s, e)} for n, s, e in node_ranges],
            "methods": [SS_LABEL, "%s bind (0.0.0.0 & [::])" % BIND_LABEL, "/etc/hysteria/*.yaml listen 区间"],
        }, 0)
    skipped.append({"start": start, "range": "%d-%d" % (start, start + count - 1),
                    "blocked_count": len(blocked), "blocked": blocked[:5]})

hint = ("；换基准区间 (--hop-base 起始-结束, 如 %d-%d) 或减小 N" %
        (bstart + 1000, bstart + 2000)) if not forced else \
       ("；固定起点 %d 起连续 %d 个端口里有被占用的: 换一个 --port, 或去掉 --port 让面板自动找" % (forced, count))
out({
    "ok": False, "code": "CONFLICT",
    "message": "在基准区间 %d-%d 里找不到连续 %d 个全空闲的端口 (%s)%s" % (bstart, bend, count, BIND_LABEL, hint),
    "count": count, "base": [bstart, bend], "forced_start": forced or None,
    "proto": proto,
    "scanned_ms": int((time.time() - t0) * 1000), "candidates_scanned": n_cand,
    "skipped": skipped[:20], "skipped_count": len(skipped), "probed_ports": len(cache),
    "methods": [SS_LABEL, "%s bind (0.0.0.0 & [::])" % BIND_LABEL, "/etc/hysteria/*.yaml listen 区间"],
    "suggestion": hint.lstrip("；"),
}, 5)
PY
)
    rc=$?
    HOP_PICK_JSON="$json"
    if (( rc != 0 )); then
        HOP_PICK_ERR=$(printf '%s' "$json" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("message",""))' 2>/dev/null)
        [[ -n "$HOP_PICK_ERR" ]] || HOP_PICK_ERR="端口区间探测失败"
        return "$rc"
    fi
    HOP_RANGE=$(printf '%s' "$json" | python3 -c 'import json,sys;print(json.load(sys.stdin)["range"])' 2>/dev/null)
    hop_validate_range "$HOP_RANGE" strict || { HOP_PICK_ERR="探测结果非法: $HOP_ERR"; return 1; }
    return 0
}

# ECH 版本闸门: 0 = 内核 ≥2.12.3 支持 ECH; 1 = 不支持/取不到版本 (原因写 ECH_GATE_ERR)
ech_version_ok() {
    local bin ver major minor patch
    ECH_GATE_ERR=""; ECH_KERNEL_VER="unknown"
    bin="$(_shunt_find_hysteria 2>/dev/null)" || { ECH_GATE_ERR="未找到 hysteria 二进制, 无法确认是否支持 ECH"; return 1; }
    ver=$("$bin" version 2>/dev/null | grep -wiE 'Version' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    [[ -n "$ver" ]] || { ECH_GATE_ERR="读不到 hysteria 版本, 无法确认是否支持 ECH"; return 1; }
    ECH_KERNEL_VER="$ver"
    major="${ver%%.*}"; minor=$(echo "$ver" | cut -d. -f2); patch=$(echo "$ver" | cut -d. -f3)
    if (( major > 2 || (major == 2 && (minor > 12 || (minor == 12 && patch >= 3))) )); then return 0; fi
    ECH_GATE_ERR="ECH 需要 hysteria >= 2.12.3 (当前: $ver)"
    return 1
}

# ECH 密钥生成 (唯一实现): <输出 pem> <public-name> → 0 成功并把 configList 打到 stdout; 1 失败(ECH_GEN_ERR)
ech_gen_pem() {
    local out="$1" pn="$2" bin res ecfg
    ECH_GEN_ERR=""; ECH_CONFIG=""
    bin="$(_shunt_find_hysteria 2>/dev/null)" || { ECH_GEN_ERR="未找到 hysteria 二进制, 无法生成 ECH 密钥"; return 1; }
    mkdir -p "$(dirname "$out")" 2>/dev/null
    res=$("$bin" ech --public-name "$pn" -o "$out" --overwrite 2>&1)
    [[ -f "$out" ]] || { ECH_GEN_ERR="hysteria ech 未生成 $out: $(printf '%s' "$res" | tail -1)"; return 1; }
    ecfg=$(awk '/BEGIN ECH CONFIGS/{f=1;next}/END ECH CONFIGS/{f=0}f' "$out" 2>/dev/null | tr -d '\n')
    [[ -z "$ecfg" ]] && ecfg=$(printf '%s' "$res" | grep -oE '[A-Za-z0-9+/=]{200,}' | head -1)
    chown "root:$(hy2_svc_group)" "$out" 2>/dev/null
    chmod 640 "$out" 2>/dev/null
    ECH_CONFIG="$ecfg"
    printf '%s' "$ecfg"
    return 0
}

# ================================
# ECH 公网发布核查 (只读) —— "公开 ECH" 模式的唯一实现
#   背景(实测): ECH 的 configList 里带的是**服务端持有的私钥对应的公钥**。
#     · 别人的域名发布的 ech=（cloudflare.com / crypto.cloudflare.com / tls-ech.dev…）
#       对应的是**人家边缘节点的私钥**，你的自建 hysteria 服务端解不开 → 用了必定握手失败。
#     · 所以"公开 ECH" = 你自己把**本节点的** ECHConfigList 发布到你自己域名的 HTTPS/SVCB 记录里,
#       好处只是分发（客户端/工具可从 DNS 拿到, 可轮换），不是"借用大厂的 ECH"。
#   ech_dns_config_list <域名>  → stdout 第一个 ech= 的 base64; 没有则空 + ECH_DNS_ERR
#   ech_public_verify <域名> <configList> → 0 一致 / 2 域名没发布 ECH / 5 发布了但不是本节点这把
# ================================
_ech_b64norm() {  # 去掉空白与 base64 尾部 padding 再比 (dig 出来的常不带 '=')
    printf '%s' "$1" | tr -d ' \t\r\n' | sed 's/=*$//'
}

ech_dns_config_list() {
    local d="${1:-}" doh=""
    ECH_DNS_ERR=""; ECH_DNS_SOURCE=""
    [[ -n "$d" ]] || { ECH_DNS_ERR="域名为空"; return 1; }
    if command -v dig >/dev/null 2>&1; then
        doh=$(dig +short +time=3 +tries=1 HTTPS "$d" 2>/dev/null \
              | tr ' ' '\n' | grep -oE 'ech=[A-Za-z0-9+/=_-]+' | head -1 | cut -d= -f2-)
        [[ -n "$doh" ]] && ECH_DNS_SOURCE="dig +short HTTPS $d"
    fi
    if [[ -z "$doh" ]] && command -v curl >/dev/null 2>&1; then
        doh=$(curl -s --max-time 6 -H 'accept: application/dns-json' \
              "https://cloudflare-dns.com/dns-query?name=${d}&type=HTTPS" 2>/dev/null \
              | grep -oE '"data":"[^"]*ech=[A-Za-z0-9+/=_-]+' | head -1 | sed 's/.*ech=//')
        [[ -n "$doh" ]] && ECH_DNS_SOURCE="DoH (cloudflare-dns.com) HTTPS $d"
    fi
    if [[ -z "$doh" ]]; then
        ECH_DNS_ERR="域名 $d 的 HTTPS/SVCB 记录里没有 ech= 参数 (该域名没有发布 ECH)"
        return 1
    fi
    printf '%s' "$doh"
    return 0
}

ech_public_verify() {
    local d="${1:-}" cfg="${2:-}" published
    ECH_PUB_ERR=""; ECH_PUB_CONFIG=""
    [[ -n "$d" && -n "$cfg" ]] || { ECH_PUB_ERR="公开 ECH 校验缺参数 (域名或 configList 为空)"; return 2; }
    if ! published=$(ech_dns_config_list "$d"); then
        ECH_PUB_ERR="$ECH_DNS_ERR。公开 ECH 要求该域名真的发布了 ECH: 先把本节点的 ECHConfigList 发布成 $d 的 HTTPS 记录 ech=（先把 --ech-mode own 生成的 configList 登记到 DNS），或用 --ech-mode own 直接分发给客户端"
        return 2
    fi
    ECH_PUB_CONFIG="$published"
    if [[ "$(_ech_b64norm "$published")" == "$(_ech_b64norm "$cfg")" ]]; then
        return 0
    fi
    ECH_PUB_ERR="域名 $d 发布的 ECHConfigList 与本节点私钥不匹配 (来源: ${ECH_DNS_SOURCE:-DNS})。公网 ECH 的私钥在发布者手里, 自建服务端解不开 —— 不能借用 Cloudflare/大厂域名的公开 ECH; 只能把本节点自己的 configList 发布到你的域名, 或改用 --ech-mode own"
    return 5
}

# ================================
# 端口跳跃 (hysteria 2.8+ 原生端口区间监听, 默认不开启)
# 开启后 listen=:起始-结束 (内核自动配 nft/iptables, 关闭时自动清理)
# 6 道防呆与 X/M 内核版一致
# ================================
ask_port_hopping() {
    HOP_RANGE=""
    local yn range used_ports conflicts pick_err
    printf "是否开启 UDP 端口跳跃? (默认: 否, y/N): " >&2
    read -r yn
    case "$(clean_input2 "$yn")" in
        y|Y) ;;
        *) return 0 ;;
    esac

    used_ports=$(ss -ulHn 2>/dev/null | awk '{print $4}' | grep -oE '[0-9]+$' | sort -un)
    while true; do
        printf "跳跃范围 (默认: 30000-31000; 也可只填个数如 10 = 在 10000 以上自动找连续 10 个空闲端口): " >&2
        read -r range
        range=$(clean_input2 "$range")
        [[ -z "$range" ]] && range="30000-31000"

        # —— 只填数字 = 选个数, 自动找空闲连续区间 (pick_free_hop_range 唯一实现) ——
        if [[ "$range" =~ ^[0-9]+$ ]]; then
            # 只填个数时默认在 10000 以上找 (五位数以上; 低位端口更容易撞系统/别的服务)
            if pick_free_hop_range "$range" "10000-65000"; then
                # pick_free_hop_range 内部已写好 HOP_RANGE/HOP_START/HOP_END
                range="$HOP_RANGE"
                local pick_ms skipped_n
                pick_ms=$(printf '%s' "$HOP_PICK_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["scanned_ms"])' 2>/dev/null)
                skipped_n=$(printf '%s' "$HOP_PICK_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("skipped_count",0))' 2>/dev/null)
                print_info "已自动选中连续 $((HOP_END - HOP_START + 1)) 个空闲端口: $range (扫描 ${pick_ms:-?} ms, 跳过 ${skipped_n:-0} 个含占用端口的候选)"
                break
            fi
            print_error "$HOP_PICK_ERR"
            continue
        fi

        if ! hop_validate_range "$range" warn; then
            print_error "$HOP_ERR"
            continue
        fi
        [[ -n "$HOP_WARN" ]] && print_warning "$HOP_WARN"

        conflicts=$(seq "$HOP_START" "$HOP_END" | grep -Fxf <(echo "$used_ports") | head -5 | paste -sd' ')
        [[ -n "$conflicts" ]] && { print_error "范围 $range 与已监听 UDP 服务冲突: $conflicts"; continue; }

        if iptables -t nat -S PREROUTING 2>/dev/null | grep -qE "dport ${HOP_START}:${HOP_END}"; then
            print_error "iptables 已有 $HOP_START:$HOP_END 的转发规则 (可能与内核自动规则冲突)"; continue
        fi
        # 内核在 nft 可用时**不写 iptables**, 而是自建 `table ip|ip6 hysteria_<hash>`
        # (实测 v2.12.3: `nft list ruleset` 里 `udp dport 起始+1-结束 redirect to :起始`) → 这里必须也查 nft
        if command -v nft >/dev/null 2>&1 && \
           nft list ruleset 2>/dev/null | grep -qE "udp dport [0-9]+-([0-9]+) redirect to :${HOP_START}$"; then
            print_error "nft 已有指向 :$HOP_START 的端口跳跃转发规则 (可能与内核自动规则冲突)"; continue
        fi

        break
    done

    HOP_RANGE="$range"
    PORT="$HOP_START"   # 主端口 = 区间第一个端口 (内核行为)
    print_info "端口跳跃已开启: $range (主端口 $HOP_START, 由 hysteria 内核自动配置防火墙)"
    command -v nft >/dev/null || command -v iptables >/dev/null || \
        print_warning "未检测到 nft/iptables, hysteria 内核将无法自动配置端口转发"
    print_warning "宿主防火墙/云安全组仍需自己放行整段 UDP (本面板不会替你改 ufw/nft/iptables; 详见 docs/FEATURES.zh.md §3.2.1)"
}

# ================================
# obfs 混淆 (salamander, 默认不开)
# 输出全局: OBFS_PASSWORD
# ================================
ask_obfs() {
    OBFS_PASSWORD=""
    local yn
    printf "是否开启 salamander 流量混淆? (默认: 否, y/N): " >&2
    read -r yn
    case "$(clean_input2 "$yn")" in
        y|Y) ;;
        *) return 0 ;;
    esac
    OBFS_PASSWORD=$(openssl rand -hex 16)
    print_info "obfs salamander 已开启"
}

# ================================
# ECH (hysteria >= 2.12.3, 默认不开)
# 输出全局: ECH_ENABLED, ECH_PUBLIC_NAME
# 注意: ECH 只对官方 hysteria 客户端生效, mihomo/v2rayN 等不支持
# ================================
ask_ech() {
    ECH_ENABLED=false
    local yn pn
    printf "是否开启 ECH (加密 SNI)? (默认: 否, y/N): " >&2
    read -r yn
    case "$(clean_input2 "$yn")" in
        y|Y) ;;
        *) return 0 ;;
    esac
    if ! ech_version_ok; then
        print_error "$ECH_GATE_ERR, 已跳过"
        return 1
    fi
    ECH_ENABLED=true

    # ECH 外层伪装域名 (public-name): 与伪装域名解耦, 可独立选择
    echo "" >&2
    echo "  ECH 外层伪装域名 (public-name, 需为未墙的热门大域名):" >&2
    echo "  1) 当前伪装域名: $MASQ_DOMAIN (默认)" >&2
    echo "  2) cloudflare.com" >&2
    echo "  3) www.google.com" >&2
    echo "  4) www.apple.com" >&2
    echo "  5) www.microsoft.com" >&2
    echo "  6) www.amazon.com" >&2
    printf "  选择或直接输入域名 (默认1): " >&2
    read -r pn
    pn=$(clean_input2 "$pn")
    case "$pn" in
        ""|1) ECH_PUBLIC_NAME="$MASQ_DOMAIN" ;;
        2) ECH_PUBLIC_NAME="cloudflare.com" ;;
        3) ECH_PUBLIC_NAME="www.google.com" ;;
        4) ECH_PUBLIC_NAME="www.apple.com" ;;
        5) ECH_PUBLIC_NAME="www.microsoft.com" ;;
        6) ECH_PUBLIC_NAME="www.amazon.com" ;;
        *)
            if [[ "$pn" =~ ^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$ ]]; then
                ECH_PUBLIC_NAME="$pn"
            else
                print_warning "非法域名格式, 使用伪装域名 $MASQ_DOMAIN"
                ECH_PUBLIC_NAME="$MASQ_DOMAIN"
            fi
            ;;
    esac
    print_info "ECH 将在安装完成后用 'hysteria ech' 生成密钥 (外层=$ECH_PUBLIC_NAME)"
    print_info "  客户端侧: hysteria / sing-box 填 tls.ech (sing-box 必须给 ECH CONFIGS PEM, base64 会 FATAL), mihomo 用 ech-opts.config; xray 没有 hy2 出站"
    print_info "  ⚠️ ECH 不是访问控制: 不配 tls.ech 的客户端照样能连 (只是 SNI 明文)"
    return 0
}

# ========= 证书密钥类型检查 (chrome parrot 兼容性: RSA/ECDSA ok, Ed25519 警告) =========
cert_key_type() {
    local crt="$1" out
    command -v openssl >/dev/null 2>&1 || { echo "unknown"; return; }
    out=$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null | openssl pkey -pubin -text -noout 2>/dev/null)
        if echo "$out" | grep -qi "ED25519"; then echo "ed25519"
    elif echo "$out" | grep -qiE "ASN1 OID: (prime|secp|P-)"; then echo "ecdsa"
    elif echo "$out" | grep -qE "(Private|Public)-Key: \([0-9]+ bit\)|RSA (Public|PRIVATE)"; then echo "rsa"
    else echo "unknown"
    fi
}

# ========= 带宽输入: 接受 bps/kbps/mbps/gbps (1000 进制, 官方语义), 空为未设置 =========
bw_read_field() { # $1=字段名(Up_BAND/…) $2=提示默认值
    local v
    printf "%s (如 100 mbps / 2 gbps / 500000 kbps, 直接回车=不设置): " "$1" >&2
    if ! read -r v; then return 1; fi
    v=$(echo "$v" | tr 'A-Z' 'a-z' | xargs)
    if [[ -z "$v" ]]; then echo ""; return 0; fi
    if [[ -z $(echo "$v" | tr -d ' ') ]] || ! echo "$v" | grep -qE '^[0-9]+(\.[0-9]+)? ?(bps|kbps|mbps|gbps)$'; then
        print_error "格式无效: $v (应为 数字 + bps/kbps/mbps/gbps)"; bw_read_field "$1" "$2"; return 0
    fi
    echo "$v"
}

# ========= 服务端: 拥塞控制 + bandwidth (v2.8.0 语义, 实测内核 v2.12.3) =========
# 内核支持 congestion.type: bbr|reno; brutal 不是 type —— 设置 bandwidth 后默认使用 Brutal 算法
# 输出全局: SRV_CC (default|bbr|reno), SRV_BBR_PROFILE, SRV_BW_UP, SRV_BW_DOWN, SRV_IGNORE_CBW, SRV_DISABLE_LOSSCOMP
ask_srv_congestion() {
    SRV_CONGESTION="default" SRV_BBR_PROFILE="" SRV_BW_UP="" SRV_BW_DOWN="" SRV_IGNORE_CBW=false SRV_DISABLE_LOSSCOMP=false
    local c
    echo "  限速/拥塞方式 (不熟悉就选 1 默认):" >&2
    echo "  1) 默认/自动 (有 bandwidth=Brutal, 无=BBR)" >&2
    echo "  2) BBR (可带 profile)" >&2
    echo "  3) Reno" >&2
    printf "  选择 (默认1): " >&2
    read -r c || return 1
    c=$(clean_input2 "$c")
    case "$c" in
        2) SRV_CONGESTION="bbr"
           local pf
           printf "  BBR 调优风格: 1) 标准 (默认)  2) 稳妥  3) 激进 (选号即可): " >&2
           read -r pf || pf=""
           case "$(clean_input2 "$pf")" in ""|1) SRV_BBR_PROFILE="standard";; 2) SRV_BBR_PROFILE="conservative";; 3) SRV_BBR_PROFILE="aggressive";; *) SRV_BBR_PROFILE="standard";; esac
           ;;
        3) SRV_CONGESTION="reno" ;;
        *) SRV_CONGESTION="default" ;;
    esac
    local yn
    printf "  设置服务端 bandwidth (up/down)? (默认: 否, y/N): " >&2
    read -r yn || return 0
    case "$(clean_input2 "$yn")" in y|Y)
        SRV_BW_UP=$(bw_read_field "  上传 (服务端 up, 即客户端的上传方向)") || return 0
        [[ -z "$SRV_BW_UP" ]] && { print_warning "bandwidth 需同时设置 up/down, 已跳过"; return 0; }
        SRV_BW_DOWN=$(bw_read_field "下载 (服务端 down, 注意: 与客户端上传方向相对)") || return 0
        [[ -z "$SRV_BW_DOWN" ]] && { print_warning "bandwidth 需同时设置 up/down, 已跳过"; return 0; }
        printf "  ignoreClientBandwidth (忽略客户端带宽提示)? (y/N): " >&2
        read -r yn || return 0
        case "$(clean_input2 "$yn")" in y|Y) SRV_IGNORE_CBW=true; print_info "已设置: 客户端 bandwidth 提示将被忽略 (BTW: 官方语义 server_bw.down 决定客户端 down)";;
            *) SRV_IGNORE_CBW=false;; esac
        printf "  Brutal 丢包补偿 (有丢包时略微提速硬凑设定值)? 1) 启用(默认)  2) 停用: " >&2
        read -r yn || return 0
        case "$(clean_input2 "$yn")" in 2) SRV_DISABLE_LOSSCOMP=true;; *) SRV_DISABLE_LOSSCOMP=false;; esac
        ;;
    esac
}

# ========= 客户端: bandwidth + 拥塞 + Chrome Parrot (写入 current.yaml 或导入) =========
# 输出全局: CLI_CONGESTION, CLI_BBR_PROFILE, CLI_BW_UP, CLI_BW_DOWN, CLI_DISABLE_LOSSCOMP, CHROME_PARROT_ON
ask_cli_traffic() {
    load_bw_env
    CLI_CONGESTION="default" CLI_BBR_PROFILE="" CLI_BW_UP="" CLI_BW_DOWN="" CHROME_PARROT_ON=true
    local c yn
    echo "  客户端拥塞控制 (默认/自动: 有 bandwidth=Brutal; 内核 type 仅 bbr/reno):" >&2
    echo "  1) 默认/自动  2) BBR (带 profile)  3) Reno" >&2
    printf "  选择 (默认1): " >&2
    read -r c || return 1
    case "$(clean_input2 "$c")" in
        2) CLI_CONGESTION="bbr"
           printf "  BBR 调优风格: 1) 标准 (默认)  2) 稳妥  3) 激进 (选号即可): " >&2
           read -r c || return 1
           case "$(clean_input2 "$c")" in 2) CLI_BBR_PROFILE="conservative";; 3) CLI_BBR_PROFILE="aggressive";; *) CLI_BBR_PROFILE="standard";; esac ;;
        3) CLI_CONGESTION="reno" ;;
    esac
    local yn
    printf "  设置客户端 bandwidth (up/down)? (默认: 不显式设置, 由服务端协商; y/N): " >&2
    read -r yn || return 0
    case "$(clean_input2 "$yn")" in y|Y)
        printf "  上传 (客户端 up, 默认 %s Mbps, 回车保留): " "$CLIENT_BW_UP" >&2
        CLI_BW_UP=$(bw_read_field "上传" "") || CLI_BW_UP=$CLIENT_BW_UP
        [[ -z "$CLI_BW_UP" ]] && CLI_BW_UP=$CLIENT_BW_UP
        printf "  下载 (客户端 down, 默认 %s Mbps, 回车保留): " "$CLIENT_BW_DOWN" >&2
        CLI_BW_DOWN=$(bw_read_field "下载" "") || CLI_BW_DOWN=$CLIENT_BW_DOWN
        [[ -z "$CLI_BW_DOWN" ]] && CLI_BW_DOWN=$CLIENT_BW_DOWN
        printf "  Brutal 丢包补偿 (有丢包时略微提速硬凑设定值)? 1) 启用(默认)  2) 停用: " >&2
        read -r yn || return 0
        case "$(clean_input2 "$yn")" in 2) CLI_DISABLE_LOSSCOMP=true;; *) CLI_DISABLE_LOSSCOMP=false;; esac
        ;;
    esac
}

cli_traffic_block() { # 生成 client yaml 增量块 (bandwidth/congestion/quic.disableChromeParrot)
    local up="$CLI_BW_UP" down="$CLI_BW_DOWN" lc="$CLI_DISABLE_LOSSCOMP"
    local out=""
    # 自动补单位: 若用户只填了数字 (45) → 45 mbps (官方要求 "45 mbps")
    [[ "$up" =~ ^[0-9.]+$ ]] && up="${up} mbps"
    [[ "$down" =~ ^[0-9.]+$ ]] && down="${down} mbps"
    if [[ -n "$up" || -n "$down" ]]; then
        out+="bandwidth:"
        [[ -n "$up" ]] && out+=$'\n  up: '"$up"
        [[ -n "$down" ]] && out+=$'\n  down: '"$down"
        [[ "$lc" == "true" ]] && out+=$'\n  disableLossCompensation: true'
    fi
    if [[ "$CLI_CONGESTION" != "default" ]]; then
        out+=$'\n\ncongestion:\n  type: '"$CLI_CONGESTION"
        # 内核字段名是 bbrProfile（app/cmd/client.go: mapstructure:"bbrProfile"）。
        # 历史写法 `profile:` 会被 viper 静默忽略 → 选"稳妥/激进"实际一直等于 standard。
        [[ -n "$CLI_BBR_PROFILE" && "$CLI_CONGESTION" == "bbr" ]] && out+=$'\n  bbrProfile: '"$CLI_BBR_PROFILE"
    fi
    if [[ "$CHROME_PARROT_ON" != "true" ]]; then
        out+=$'\n\nquic:\n  disableChromeParrot: true'
    fi
    printf "%s" "$out"
}


# 生成服务端 bandwidth/congestion yaml 块 (依据 ask_srv_congestion 取好的全局值)
srv_cc_block() {
    local out=""
    # "同时写入服务端限速" 模式 (bw_menu 开启 CLIENT_AS_SERVER_LIMIT 且本节点未手动设服务端 bw):
    # 按官方方向换算自动生成 (server.up = client.down, server.down = client.up)
    if [[ -z "$SRV_BW_UP" && "${CLIENT_AS_SERVER_LIMIT:-false}" == "true" && "$CLIENT_BW_UP" != 0 && "$CLIENT_BW_UP" != 0.0 && "$CLIENT_BW_DOWN" != 0 && "$CLIENT_BW_DOWN" != 0.0 ]]; then
        SRV_BW_UP="${CLIENT_BW_DOWN} mbps"
        SRV_BW_DOWN="${CLIENT_BW_UP} mbps"
        SRV_IGNORE_CBW="${SRV_IGNORE_CBW_ON:-false}"
    fi
    if [[ -n "$SRV_BW_UP" ]]; then
        out="bandwidth:
  up: ${SRV_BW_UP}
  down: ${SRV_BW_DOWN}"
        [[ "$SRV_IGNORE_CBW" == "true" ]] && out+='
  ignoreClientBandwidth: true'
        [[ "$SRV_DISABLE_LOSSCOMP" == "true" ]] && out+='
  disableLossCompensation: true'
    fi
    if [[ "$SRV_CONGESTION" != "default" ]]; then
        [[ -n "$out" ]] && out+='

'
        out+="congestion:
  type: ${SRV_CONGESTION}"
        [[ "$SRV_CONGESTION" == "bbr" && -n "$SRV_BBR_PROFILE" ]] && out+='
  bbrProfile: '"${SRV_BBR_PROFILE}"
    fi
    printf "%s" "$out"
}

# 生成自签证书 (CN 与伪装域名一致)
gen_selfsigned_cert() {
    local domain="$1"
CERT_PATH="${HY2_ETC}/server.crt"; KEY_PATH="${HY2_ETC}/server.key"
    openssl req -x509 -nodes -newkey rsa:2048 \
    -keyout "$KEY_PATH" -out "$CERT_PATH" \
    -subj "/CN=${domain}" -addext "subjectAltName=DNS:${domain}" -days 36500 && \
    chown "root:$(hy2_svc_group)" "$KEY_PATH" "$CERT_PATH" 2>/dev/null
    chmod 644 "$CERT_PATH" 2>/dev/null
    chmod 640 "$KEY_PATH" 2>/dev/null
    print_info "已生成自签证书 (CN=${domain})"
}

# ---------- 无交互预设安装产物的根分发自铺 ----------
#
# 为什么是"自铺"而不是加进某个 manifest: hy2 没有 install.sh（见 docs/PROJECT.md
# §3），安装入口就是本面板；面板由 curl 执行，不落盘，所以仓库根文件不会自动
# 出现在 $INSTALL_DIR。全新装机/整机重装后靠这里补齐；幂等，已就位就不联网。
_hy2_dist_self_dir() {
    local s="${BASH_SOURCE[0]:-$0}" d
    d="$(cd -P "$(dirname "$s")" 2>/dev/null && pwd)" || return 1
    printf '%s' "$d"
}

_hy2_dist_local_src() {
    local d self=""
    self="$(_hy2_dist_self_dir 2>/dev/null || true)"
    for d in "${HY2_DIST_SRC:-}" "$self" "$INSTALL_DIR/src-upstream" "$PWD"; do
        [[ -n "$d" && -f "$d/install-preset.sh" && -f "$d/presets/defaults.conf" ]] || continue
        # 必须是本内核的 install-preset.sh（PWD 可能是别的内核仓库的检出）。
        grep -q '^PROJECT="hysteria2"$' "$d/install-preset.sh" 2>/dev/null \
            && { printf '%s' "$d"; return 0; }
    done
    return 1
}

hy2_sync_dist_files() {
    local srcroot="" rel spec mode dst tmp src need=0
    srcroot="$(_hy2_dist_local_src 2>/dev/null || true)"

    # 先快速判断有没有要补/要更新的；都齐了就零网络、零写入返回。
    for spec in "${HY2_DIST_FILES[@]}"; do
        rel="${spec%:*}"; dst="$INSTALL_DIR/$rel"
        if [[ -f "$dst" ]]; then
            [[ -n "$srcroot" ]] || continue
            cmp -s "$srcroot/$rel" "$dst" 2>/dev/null && continue
        fi
        need=1; break
    done
    (( need )) || return 0

    tmp="$(mktemp -d "${TMPDIR:-/tmp}/hy2-dist.XXXXXX")" || {
        print_warning "跳过预设分发文件补齐：建不了临时目录（不影响面板）"
        return 1
    }

    for spec in "${HY2_DIST_FILES[@]}"; do
        rel="${spec%:*}"; mode="${spec##*:}"; dst="$INSTALL_DIR/$rel"
        src=""
        if [[ -n "$srcroot" ]]; then
            src="$srcroot/$rel"
            [[ -f "$dst" ]] && cmp -s "$src" "$dst" 2>/dev/null && continue
        else
            # 远程模式只补缺，不主动覆盖已有版本（避免每次启动都联网改文件）。
            [[ -f "$dst" ]] && continue
            mkdir -p "$tmp/$(dirname "$rel")" 2>/dev/null
            src="$tmp/$rel"
            if ! curl -fsSL --connect-timeout 8 --max-time 45 -H 'Cache-Control: no-cache' \
                 "$HY2_DIST_BASE/$rel" -o "$src" 2>/dev/null || [[ ! -s "$src" ]]; then
                print_warning "预设分发文件没取到: $rel（下次启动会再试）"
                src=""; continue
            fi
        fi
        [[ -n "$src" && -f "$src" ]] || { print_warning "预设分发文件不存在: $rel"; continue; }
        case "$rel" in
            *.sh) bash -n "$src" 2>/dev/null \
                      || { print_warning "预设分发文件语法不过: $rel（跳过）"; continue; } ;;
        esac
        mkdir -p "$(dirname "$dst")" 2>/dev/null \
            || { print_warning "预设分发目录建不了: $(dirname "$dst")"; continue; }
        local _t="$(dirname "$dst")/.$(basename "$dst").new.$$"
        if cp -f "$src" "$_t" 2>/dev/null \
           && chmod "$mode" "$_t" 2>/dev/null \
           && mv -f "$_t" "$dst" 2>/dev/null; then
            print_info "预设分发文件已就位: $dst"
        else
            rm -f "$_t" 2>/dev/null
            print_warning "预设分发文件落地失败: $rel"
        fi
    done
    rm -rf "$tmp" 2>/dev/null
    return 0
}

# 创建快捷方式 (必须指向本脚本 hy2-panel-b.sh —— 旧版 hy2-panel.sh 已停止迭代)
#
# 2026-12-10 (P1)：面板**每次启动**都无条件重写 /usr/local/bin/catmihy2 —— 这是
# 用户没要的副作用（真机验证报告 B-4 缺陷 2：开工前机器上只有 catmiup，跑一次面板
# 就凭空多出 catmihy2）。现在的约定：
#   * **只在不存在时创建**（幂等）：已存在就一个字节都不动，不刷 mtime；
#   * **失败不阻断面板启动**：没有 root 写权限 / /usr/local/bin 只读 / mktemp 失败
#     → 只 warn 一行，函数始终返回 0，面板照常进菜单。
#: 快捷方式落点（只为自测可注入；生产不设 = /usr/local/bin/catmihy2）
CATMIHY2_PATH="${CATMIHY2_PATH:-/usr/local/bin/catmihy2}"

create_shortcut() {
    local target="$CATMIHY2_PATH" panel="$INSTALL_DIR/hy2-panel-b.sh" tmp
    # 已是软链 (统一方案) 或用户自备文件: 不动。旧 curl wrapper 且本地面板
    # 已就位时换成软链, 命令随安装根更新, 不再每次联网拉面板。
    if [[ -L "$target" ]]; then
        return 0
    fi
    if [[ -e "$target" ]]; then
        if [[ -f "$panel" ]] && grep -q 'raw.githubusercontent.com/mi1314cat/hysteria2-core/main/hy2-panel-b.sh' "$target" 2>/dev/null; then
            ln -sfn "$panel" "$target" 2>/dev/null \
                && print_info "快捷方式 'catmihy2' 已改为软链 -> $panel"
        fi
        return 0
    fi
    mkdir -p "$(dirname "$target")" 2>/dev/null
    if [[ -f "$panel" ]]; then
        if ln -s "$panel" "$target" 2>/dev/null; then
            print_info "快捷方式 'catmihy2' 已创建 (软链 -> $panel)"
        else
            print_warning "跳过快捷方式创建：$target 不可写（不影响面板使用）"
        fi
        return 0
    fi
    # 本地面板还没落盘 (curl 直跑): 保留联网 wrapper 兜底
    tmp=$(mktemp "${target}.XXXXXX" 2>/dev/null) || {
        print_warning "跳过快捷方式创建：/usr/local/bin 不可写（不影响面板使用）"
        return 0
    }
    if ! cat > "$tmp" << 'EOF'
#!/bin/bash
# 透传参数: catmihy2 server|client 直接进对应菜单 (无参数=主菜单)
bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main/hy2-panel-b.sh) "$@"
EOF
    then
        rm -f "$tmp" 2>/dev/null
        print_warning "跳过快捷方式创建：写入临时文件失败（不影响面板使用）"
        return 0
    fi
    if ! chmod +x "$tmp" 2>/dev/null || ! mv -f "$tmp" "$target" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null
        print_warning "跳过快捷方式创建：落盘 $target 失败（不影响面板使用）"
        return 0
    fi
    print_info "快捷方式 'catmihy2' 已创建，可使用 'catmihy2' 命令运行脚本"
    return 0
}

# 安装 Hysteria 2
install_hysteria() {
    print_info "开始安装 Hysteria 2..."

    # ---- 单节点防呆: 已有真节点检测 + 确认替换 + 自动备份 ----
    # 官方样本占位 config.yaml 不是真节点, 不弹替换确认(下面隔离清理)。
    if [[ -f /etc/hysteria/config.yaml ]] && ! hy2_placeholder_config /etc/hysteria/config.yaml; then
        local old_port old_cert old_masq
        old_port=$(awk "/^listen:/{print \$2; exit}" /etc/hysteria/config.yaml 2>/dev/null | tr -d ':')
        old_cert=$(awk "/^  cert:/{print \$2; exit}" /etc/hysteria/config.yaml 2>/dev/null)
        old_masq=$(awk "/url: https:\/\//{print \$2}" /etc/hysteria/config.yaml 2>/dev/null | cut -d/ -f3)
        local svc_state="停止"
        systemctl is-active --quiet hysteria-server.service && svc_state="运行中"
        echo -e "${YELLOW}!! 检测到已有 Hysteria 2 节点 (单节点模型将被以下新节点替换) !!${PLAIN}"
        echo "    端口: $old_port  证书: $old_cert  伪装域名: $old_masq  服务: $svc_state"
        local TS_BAK; TS_BAK=$(date +%m%d%H%M%S)
        local BAK="/tmp/hysteria-preinst-${TS_BAK}.tar.gz"
        tar -czf "$BAK" /etc/hysteria "$INSTALL_DIR" 2>/dev/null &&             echo "旧节点已自动备份: $BAK (恢复: tar -C / -xzf $BAK 之后 systemctl restart hysteria-server)"
        printf "是否停用当前节点并安装新节点? 1) 继续(默认) 2) 取消安装: "
        read -r rep_choice
        rep_choice=${rep_choice:-1}
        if [[ "$rep_choice" != "1" ]]; then
            print_warning "已取消安装, 原节点保持不变"
            return 1
        fi
        systemctl is-active --quiet hysteria-server.service && {
            print_info "停止并备份现有 hysteria-server..."
            systemctl stop hysteria-server.service
            systemctl disable hysteria-server.service 2>/dev/null
        }
    fi

    mkdir -p "$INSTALL_DIR"
    # 整机初始化/重装也补齐预设分发文件（用户可能绕过服务端菜单直接进这里）。
    hy2_sync_dist_files || true

    # 安装依赖
    if ! bash <(curl -fsSL --max-time 120 https://get.hy2.sh/); then
    print_error "内核安装失败 (网络不通或安装源异常), 已中止配置生成; 请检查网络后重试"
    return 1
  fi
    # 官方安装器会留样本 config.yaml + 裸单元: 先隔离, 后面生成真配置再启用。
    hy2_quarantine_placeholder_default || true

    # 选择伪装域名
    select_masq_domain

    # 生成自签证书 (CN = 伪装域名)
    gen_selfsigned_cert "$MASQ_DOMAIN"

    # 证书方案 (默认自签; 真证书/手动路径可选)
    ask_cert "$MASQ_DOMAIN"

    # 生成随机密码
    AUTH_PASSWORD=$(openssl rand -base64 16)

    # 提示输入监听端口号
    PORT=$(generate_port "Hysteria")

    # 可选特性 (全部默认不配置)
    ask_port_hopping      # 可选: hysteria 原生端口区间监听
    ask_obfs              # 可选: salamander 混淆
    ask_ech               # 可选: ECH (需 hysteria >= 2.12.3)
    echo ""
    ask_srv_congestion    # 拥塞控制 / 服务端 bandwidth (v2.8.0+ 语义)

    # 获取公网 IP 地址
    PUBLIC_IP_V4=$(curl -s https://api.ipify.org)
    PUBLIC_IP_V6=$(curl -s https://api64.ipify.org)
    echo "公网 IPv4 地址: $PUBLIC_IP_V4"
    echo "公网 IPv6 地址: $PUBLIC_IP_V6"

    # 选择使用哪个公网 IP 地址
    echo "请选择要使用的公网 IP 地址:"
    echo "1. $PUBLIC_IP_V4 (默认)"
    echo "2. $PUBLIC_IP_V6"
    echo "3. 自定义 IP"
    read -p "请输入对应的数字选择: " IP_CHOICE

    case "$IP_CHOICE" in
        1)
            PUBLIC_IP=$PUBLIC_IP_V4
            ;;
        2)
            PUBLIC_IP=$PUBLIC_IP_V6
            ;;
        3)
            read -p "请输入自定义的公网 IP 地址: " PUBLIC_IP
            ;;
        *)
            PUBLIC_IP=$PUBLIC_IP_V4
            ;;
    esac

    # ECH 密钥生成 (hysteria >= 2.12.3 官方 'hysteria ech' 子命令, 唯一实现 ech_gen_pem)
    ECH_PEM=""; ECH_CONFIG=""; ECH_PUBLIC_NAME="${ECH_PUBLIC_NAME:-$MASQ_DOMAIN}"
    if [[ "$ECH_ENABLED" == "true" ]]; then
        ECH_PEM="${HY2_ETC}/ech.pem"
        ECH_PUBLIC_NAME="${ECH_PUBLIC_NAME:-$MASQ_DOMAIN}"
        print_info "生成 ECH 密钥 (public-name=$ECH_PUBLIC_NAME)..."
        mkdir -p "$HY2_ETC"
        if ech_gen_pem "$ECH_PEM" "$ECH_PUBLIC_NAME" >/dev/null; then
            if [[ -n "$ECH_CONFIG" ]]; then
                print_info "ECH configList 提取成功 (已写入分享链接参数)"
            else
                print_warning "未能从 hysteria ech 输出解析 configList, 链接未带 ech 参数"
            fi
        else
            print_warning "$ECH_GEN_ERR (ECH 未生效, 已按无 ECH 继续)"
            ECH_ENABLED=false; ECH_PEM=""
        fi
    fi

    # 创建服务端配置
    create_server_config

    # 创建客户端配置
    create_client_config

    # 启动服务 (已在运行时必须 restart 才能加载新配置)
    if systemctl is-active --quiet hysteria-server.service; then
        systemctl restart hysteria-server.service
    else
        systemctl enable --now hysteria-server.service
    fi

    print_info "Hysteria 2 安装完成！"
    print_info "服务器地址：${PUBLIC_IP}"
    print_info "端口：${PORT}"
    print_info "密码：${AUTH_PASSWORD}"
    print_info "伪装域名：${MASQ_DOMAIN}"
    print_info "配置文件已保存到：${INSTALL_DIR}/config.yaml"
    [[ -n "$HOP_RANGE" ]] && print_info "端口跳跃：$HOP_RANGE (内核原生, 防火墙自动配置/清理)"
    [[ -n "$OBFS_PASSWORD" ]] && print_info "obfs salamander 混淆：已开启"
    [[ "$ECH_ENABLED" == "true" ]] && print_info "ECH：已开启 (客户端 tls.ech=${ECH_CONFIG:-见 server 日志}; hysteria/sing-box 用 tls.ech, mihomo 用 ech-opts.config; 不配 ECH 的客户端也能连 = 不是访问控制)"
}

# 创建服务端配置
# create_server_config [输出文件]  —— 不传参数时写 $HY2_ETC/config.yaml (与旧版一致);
# kctl 的非交互建节点复用它, 传入 $HY2_ETC/<name>.yaml (不重新实现配置生成)。
create_server_config() {
    local _out="${1:-${HY2_ETC}/config.yaml}"
    # 端口跳跃: hysteria 原生端口区间监听 (开启时 listen=:起始-结束)
    # 监听地址: LISTEN_HOST 为空 = 双栈 wildcard (":端口" 内核会绑 v4+v6);
    #   "::" / "0.0.0.0" / 具体地址 → 写成 "[::]:端口" / "0.0.0.0:端口" (真机 v2.12.3 接受)
    local _lh="${LISTEN_HOST:-}"
    _lh="${_lh#[}"; _lh="${_lh%]}"
    local HY2_BIND=""
    if [[ -n "$_lh" ]]; then
        [[ "$_lh" == *:* ]] && HY2_BIND="[$_lh]" || HY2_BIND="$_lh"
    fi
    local HY2_LISTEN="${HY2_BIND}:$PORT"
    [[ -n "$HOP_RANGE" ]] && HY2_LISTEN="${HY2_BIND}:${HOP_RANGE}"
    [[ -n "${REALM_URI:-}" ]] && HY2_LISTEN="${REALM_URI}"

    # obfs 混淆块 (默认无)
    local OBFS_BLOCK=""
    if [[ -n "$OBFS_PASSWORD" ]]; then
        local _obfs_type="${OBFS_TYPE:-salamander}"
        case "$_obfs_type" in
            gecko)
                OBFS_BLOCK="obfs:
  type: gecko
  gecko:
    password: $OBFS_PASSWORD
    minPaddingSize: ${OBFS_GECKO_MIN_PADDING:-0}
    maxPaddingSize: ${OBFS_GECKO_MAX_PADDING:-800}" ;;
            *)
                OBFS_BLOCK="obfs:
  type: salamander
  salamander:
    password: $OBFS_PASSWORD" ;;
        esac
    fi

    # ECH 块 (默认无)
    local ECH_BLOCK=""
    [[ "$ECH_ENABLED" == "true" && -n "$ECH_PEM" && -f "$ECH_PEM" ]] && ECH_BLOCK="ech:
  keyPath: $ECH_PEM"

    # speedTest (内置测速, 默认关闭)
    local SPEED_TEST_BLOCK=""
    [[ "${SPEED_TEST:-false}" == "true" ]] && SPEED_TEST_BLOCK="speedTest: true"

    # disableUDP / udpIdleTimeout
    local UDP_BLOCK=""
    [[ "${DISABLE_UDP:-false}" == "true" ]] && UDP_BLOCK="${UDP_BLOCK}disableUDP: true
"
    [[ -n "${UDP_IDLE_TIMEOUT:-}" ]] && UDP_BLOCK="${UDP_BLOCK}udpIdleTimeout: ${UDP_IDLE_TIMEOUT}
"

    # resolver (自定义 DNS)
    local RESOLVER_BLOCK=""
    [[ -n "${RESOLVER:-}" ]] && RESOLVER_BLOCK="resolver: ${RESOLVER}"

    # sniff (协议嗅探)
    local SNIFF_BLOCK=""
    if [[ "${SNIFF:-false}" == "true" ]]; then
        SNIFF_BLOCK="sniff:
  enable: true
  timeout: ${SNIFF_TIMEOUT:-2s}
  rewriteDomain: ${SNIFF_REWRITE:-false}"
    fi

    # realm (Realms P2P 调优, 仅在设置时写入)
    local REALM_BLOCK=""
    if [[ -n "${REALM_STUN:-}" || -n "${REALM_HEARTBEAT:-}" ]]; then
        REALM_BLOCK="realm:"
        [[ -n "${REALM_STUN:-}" ]] && REALM_BLOCK="${REALM_BLOCK}
  stunServers:
$(printf '%s\n' "${REALM_STUN}" | tr ',' '\n' | sed 's/^/    - /')"
        [[ -n "${REALM_HEARTBEAT:-}" ]] && REALM_BLOCK="${REALM_BLOCK}
  heartbeatInterval: ${REALM_HEARTBEAT}"
        [[ -n "${REALM_INSECURE:-}" ]] && REALM_BLOCK="${REALM_BLOCK}
  insecure: ${REALM_INSECURE}"
    fi

    # masquerade 块 (proxy 默认; file/string 可选)
    local MASQ_BLOCK=""
    local _mt="${MASQ_TYPE:-proxy}"
    case "$_mt" in
        file)
            MASQ_BLOCK="masquerade:
  type: file
  file:
    dir: ${MASQ_DIR:-/var/www/html}" ;;
        string)
            MASQ_BLOCK="masquerade:
  type: string
  string:
    content: ${MASQ_STRING:-Hello}
    headers:
      content-type: text/plain
    statusCode: 200" ;;
        *)
            MASQ_BLOCK="masquerade:
  type: proxy
  proxy:
    url: https://${MASQ_DOMAIN}
    rewriteHost: true" ;;
    esac

    # mimic 块 (Linux 伪装 TCP, 2.12.0+; 仅在启用时写入)
    local MIMIC_BLOCK=""
    if [[ "${MIMIC_ENABLED:-false}" == "true" ]]; then
        MIMIC_BLOCK="mimic:
  enabled: true
  interface: ${MIMIC_INTERFACE:-eth0}"
    fi

   cat << EOF > "$_out"
listen: "${HY2_LISTEN}"

tls:
  cert: $CERT_PATH
  key: $KEY_PATH

auth:
  type: password
  password: $AUTH_PASSWORD

${MASQ_BLOCK}
$OBFS_BLOCK
$ECH_BLOCK
$MIMIC_BLOCK
$SPEED_TEST_BLOCK
$UDP_BLOCK
$RESOLVER_BLOCK
$SNIFF_BLOCK
$REALM_BLOCK
$(srv_cc_block
)
quic:
  initStreamReceiveWindow: ${QUIC_INIT_STREAM_RW:-8388608}
  maxStreamReceiveWindow: ${QUIC_MAX_STREAM_RW:-8388608}
  initConnReceiveWindow: ${QUIC_INIT_CONN_RW:-20971520}
  maxConnReceiveWindow: ${QUIC_MAX_CONN_RW:-20971520}
  maxIdleTimeout: ${QUIC_MAX_IDLE_TIMEOUT:-30s}
  maxIncomingStreams: ${QUIC_MAX_INCOMING_STREAMS:-1024}
  disablePathMTUDiscovery: ${QUIC_DISABLE_PMTU:-false}
EOF

}

# 创建客户端配置 (Clash Meta 格式 + 分享链接)
create_client_config() {
    # 证书指纹: 自签时用 pin(锁叶子证书); 真证书不用
    local CERT_PIN=""
    CERT_PIN=$(openssl x509 -in "$CERT_PATH" -outform der 2>/dev/null | sha256sum | awk '{print tolower($1)}')
    [[ "$CERT_PIN" == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" ]] && CERT_PIN=""
    local PIN_PART=""
    [[ "$CERT_TRUSTED" != "true" && -n "$CERT_PIN" ]] && PIN_PART="&pin=${CERT_PIN}"

    # SNI: 真证书用证书里的域名; 自签用伪装域名
    local sni="$MASQ_DOMAIN"
    [[ "$CERT_TRUSTED" == "true" && -n "$CERT_DOMAIN" ]] && sni="$CERT_DOMAIN"

    # mihomo 客户端 TLS 字段 (真证书: 正常校验; 自签: skip + fingerprint 锁证书)
    local fp_lines="    skip-cert-verify: false"
    [[ "$CERT_TRUSTED" != "true" ]] && fp_lines="    skip-cert-verify: true"$'\n'"    fingerprint: $CERT_PIN"

    # 端口跳跃 (mihomo 字段)
    local ports_lines=""
    [[ -n "$HOP_RANGE" ]] && ports_lines="    ports: $HOP_RANGE"$'\n'"    hop-interval: 10"

    # obfs (mihomo 字段)
    local obfs_lines=""
    [[ -n "$OBFS_PASSWORD" ]] && obfs_lines="    obfs: salamander"$'\n'"    obfs-password: $OBFS_PASSWORD"

    # 链接参数
    local link_obfs="obfs=none"
    [[ -n "$OBFS_PASSWORD" ]] && link_obfs="obfs=salamander&obfs-password=$(uri_encode "$OBFS_PASSWORD")"
    local insecure="insecure=0"
    [[ "$CERT_TRUSTED" != "true" ]] && insecure="insecure=1"

    # ECH (仅官方 hysteria 客户端; mihomo/v2rayN 不识别)
    local ech_note="" ech_link=""
    if [[ "$ECH_ENABLED" == "true" && -n "$ECH_CONFIG" ]]; then
        ech_link="&ech=$(uri_encode "$ECH_CONFIG")"
        ech_note="   注意: ECH 仅官方 hysteria 客户端支持, mihomo/v2rayN 等不识别该参数"
    fi
    # bandwidth (server bandwidth.up/down ↔ 客户端 up/down 互换, v2.8.0 协商语义)
    load_bw_env
    local bw_up_cl="$CLIENT_BW_UP" bw_dn_cl="$CLIENT_BW_DOWN"
    [[ -n "$SRV_BW_UP" && -n "$SRV_BW_DOWN" ]] && {
        bw_up_cl="${SRV_BW_DOWN% *}"; bw_dn_cl="${SRV_BW_UP% *}"
    }

    cat << EOF > "$INSTALL_DIR/config.yaml"

  - name: Hy2-Hysteria2
    server: $PUBLIC_IP
    port: $PORT
    type: hysteria2
    up: "$bw_up_cl Mbps"
    down: "$bw_dn_cl Mbps"
    sni: $sni
    password: $AUTH_PASSWORD
$fp_lines
$ports_lines
$obfs_lines
    alpn:
      - h3

**********************************************************************************************************************
   hysteria2://$(uri_encode "$AUTH_PASSWORD")@$PUBLIC_IP:$PORT?$insecure&sni=${sni}&alpn=h3&$link_obfs&upmbps=$bw_up_cl&downmbps=$bw_dn_cl${PIN_PART}${ech_link}#HY2
$ech_note

EOF
    mkdir -p "$INSTALL_DIR/out" "$INSTALL_DIR/../out"
    cp "$INSTALL_DIR/config.yaml" "$INSTALL_DIR/out/hy2_client.yaml"
    # 或在上方文件中找分享链接出来
}

# =====================================================================
# 多节点架构 (v2.0) — default 节点 = /etc/hysteria/config.yaml (hysteria-server.service, 向后兼容)
# 新节点 = /etc/hysteria/hy2-<name>.yaml + hysteria-server@hy2-<名称>.service (官方 @ 模板)
# 客户端导出 = /root/catmi/hy2/nodes/<name>/{client.yaml, share.txt}
# =====================================================================
NODES_OUT_DIR="${INSTALL_DIR}/nodes"

ensure_node_dirs() {
    mkdir -p "$NODES_OUT_DIR" "$INSTALL_DIR/out" "$HY2_ETC"
}

sanitize_node_name() {
    local nm="$1"
    nm=$(echo "$nm" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g' | cut -c1-24)
    case "$nm" in
        ""|config|hysteria|server)
            echo "__illegal__"
            return;;
    esac
    echo "$nm"
}

# 官方内核安装器留下的样本 config.yaml (acme 占位域名/邮箱, listen 被注释
# → 内核默认 UDP 443): 它不是真节点。把它算作 default 会让节点列表/状态/
# 体检误判"默认节点无端口、证书失败、单元 failed", 一旦被 enable 还会在
# 开机时撞 443 必失败。未注释的占位域名/邮箱任一出现即判样本: 真节点
# 不可能用 your.domain.net / your@email.com 跑通 ACME, 不会误伤真配置
# (注释里提到占位串不算)。
hy2_placeholder_config() {  # $1=文件 → 0 是样本占位 / 1 不是
    local f="$1"
    [[ -f "$f" ]] || return 1
    grep -vE '^[[:space:]]*#' "$f" 2>/dev/null \
        | grep -qE 'your\.domain\.net|your@email\.com'
}

# 样本占位隔离清理: config.yaml 是官方样本(或根本不存在)时, default 不是
# 真节点 —— 把样本移走备份(不删, 改名后不再被 *.yaml 扫描登记), 并停用+
# 禁用+清 failed 裸单元 hysteria-server.service, 开机不再误启撞 443。
# 只碰裸单元, 绝不碰 hysteria-server@<name> 真节点实例; 真 default 节点
# (非占位 config.yaml) 直接返回不动。幂等: 无样本且裸单元已禁用时无副作用。
# HY2_ROOT 伪根/非 /etc/hysteria 时只做文件隔离, 不碰真 systemd。
# stdout: 一行说明(做了什么); 返回 0=已清理/无需清理, 1=清理失败。
HY2_PLACEHOLDER_BAK=""
hy2_quarantine_placeholder_default() {
    HY2_PLACEHOLDER_BAK=""
    local etc="$HY2_ETC"
    # 伪根下 HY2_ETC 没被显式指向伪根时, 绝不碰真 /etc/hysteria
    if [[ -n "${HY2_ROOT:-}" && "$etc" == "/etc/hysteria" ]]; then
        etc="${HY2_ROOT}/etc/hysteria"
    fi
    local cfg="${etc}/config.yaml"
    if [[ -f "$cfg" ]] && ! hy2_placeholder_config "$cfg"; then
        return 0    # 真 default 节点: 什么都不动
    fi
    local did=""
    if [[ -f "$cfg" ]]; then
        local bak="${cfg}.placeholder-bak-$(date +%Y%m%d%H%M%S)"
        if mv -- "$cfg" "$bak" 2>/dev/null; then
            HY2_PLACEHOLDER_BAK="$bak"
            did="官方样本 config.yaml 已隔离备份到 $bak"
        else
            echo "官方样本 config.yaml 隔离失败(移不走): $cfg" >&2
            return 1
        fi
    fi
    if { [[ "$etc" == "/etc/hysteria" && -z "${HY2_ROOT:-}" ]] \
         || [[ "${HY2_FORCE_SYSTEMCTL:-}" == "1" ]]; } \
       && command -v systemctl >/dev/null 2>&1; then
        # 裸单元没有真 default 配置可跑: stop+disable+reset-failed,
        # 单元文件保留(将来建真 default 还要用), 只是不再 enabled/failed。
        systemctl stop hysteria-server.service >/dev/null 2>&1 || true
        systemctl disable hysteria-server.service >/dev/null 2>&1 || true
        systemctl reset-failed hysteria-server.service >/dev/null 2>&1 || true
        did="${did:+$did; }裸单元 hysteria-server.service 已停用并禁用(无真 default 节点)"
    fi
    [[ -n "$did" ]] && printf '%s\n' "$did"
    return 0
}

# 节点名列表 (default 恒在首位; 样本占位 config.yaml 不算节点)
scan_nodes() {
    NODE_NAMES=()
    if [[ -f "${HY2_ETC}/config.yaml" ]] && ! hy2_placeholder_config "${HY2_ETC}/config.yaml"; then
        NODE_NAMES+=("default")
    fi
    local f
    shopt -s nullglob
    for f in "${HY2_ETC}"/*.yaml; do
        local b=$(basename "$f" .yaml)
        [[ "$b" == config ]] && continue      # default 节点单独注册
        NODE_NAMES+=("$b")
    done
    shopt -u nullglob
}

node_file() {
    [[ "$1" == "default" ]] && echo "${HY2_ETC}/config.yaml" || echo "${HY2_ETC}/$1.yaml"
}

# 从节点 yaml 提取元素 (本脚本生成的固定结构可安全 awk)
node_get() {
    local f="$1" key="$2"
    case "$key" in
        listen)   awk '/^listen:/{print $2; exit}' "$f";;
        cert)     awk '/^  cert:/{print $2; exit}' "$f";;
        auth)     sed -n 's/^  password: //p' "$f" | head -1;;
        masq)     awk '/url: https:\/\//{print $2; exit}' "$f" | cut -d/ -f3;;
        obfs_pw)  awk '/^obfs:/{f=1;next} f&&/^  (salamander|gecko):/{g=1;next} g&&/^    password:/{print $2; exit} /^quic:|^ech:|^masquerade:/{f=0;g=0}' "$f";;
        ech_key)  awk '/^ech:/{f=1;next} f&&/^  keyPath:/{print $2; exit}' "$f";;
        bw_up)    awk '/^bandwidth:/{f=1;next} f&&/^  up:/{print $2, $3; exit} f&&/^[a-z]/&&!/bandwidth/{exit}' "$f" | tr -d '"' ;;
        bw_down)  awk '/^bandwidth:/{f=1;next} f&&/^  down:/{print $2, $3; exit}' "$f" ;;
        bw_ign)   awk '/^bandwidth:/{f=1} f&&/^  ignoreClientBandwidth:/{print $3; exit}' "$f" ;;
        listen_clean) node_get "$f" listen | tr -d ':" ';;
    esac
}

# 本机对外的 IP 地址 (服务端导出客户端时使用, 越准确越好)
detect_public_ip() {
    NODE_PUBLIC_IP=${NODE_PUBLIC_IP:-$(curl -4 -s --max-time 5 https://api.ipify.org || hostname -I 2>/dev/null | awk '{print $1}')}
    if [[ "$NODE_PUBLIC_IP" == 104.28.* || "$NODE_PUBLIC_IP" == "" ]]; then
        NODE_PUBLIC_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    fi
}

# 生成节点客户端配置 + 分享链接 (服务端唯一来源)
node_export_client() {
    local name="$1"
    local sf; sf=$(node_file "$name")
    [[ -f "$sf" ]] || { print_error "节点 $name 不存在, 无法导出"; return 1; }
    ensure_node_dirs
    detect_public_ip

    local listen cert authp masq obfs_pw ech_pem sni pinhex port_start rest
    listen=$(node_get "$sf" listen)
    cert=$(node_get "$sf" cert)
    authp=$(node_get "$sf" auth)
    masq=$(node_get "$sf" masq)
    obfs_pw=$(node_get "$sf" obfs_pw)
    ech_pem=$(node_get "$sf" ech_key)

    # sni 必须等于服务器 TLS 证书里的域名 (CN/SAN), 否则 quic-go 服务端 TLS 校验拒绝 (CRYPTO_ERROR 0x150)
    # ← 之前真证书分支误用 masquerade 域名, 造成 sni 与证书不一致连不上
    sni=$(extract_cert_domain "$cert")
    [[ "$sni" == *.* ]] || sni=""
    [[ -z "$sni" ]] && sni="$masq"

    pinhex=$(openssl x509 -in "$cert" -outform der 2>/dev/null | sha256sum | awk '{print tolower($1)}')
    [[ "$pinhex" == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" ]] && pinhex=""

    local out_dir="${NODES_OUT_DIR}/${name}"
    local outc="$out_dir/client.yaml" outl="$out_dir/share.txt"
    mkdir -p "$out_dir"

    # 端口/跳跃 (剥引号; 单口或区间)
    local clean
    clean=$(listen_portspec "$listen")
    local rest port_start is_range=false
    if [[ "$clean" =~ ^[0-9]+\-[0-9]+$ ]]; then
        is_range=true
        rest="$clean"
        port_start="${clean%%-*}"
    else
        rest="$clean"
        port_start="$clean"
    fi

    local obfs_block=""
    if [[ -n "$obfs_pw" ]]; then
        obfs_block="obfs:
  type: salamander
  salamander:
    password: ${obfs_pw}"
    fi

    local ech_line_client="" ech_param=""
    if [[ -n "$ech_pem" && -f "$ech_pem" ]]; then
        local ecfg
        ecfg=$(awk '/BEGIN ECH CONFIGS/{f=1;next}/END ECH CONFIGS/{f=0}f' "$ech_pem" | tr -d '\n')
        if [[ -n "$ecfg" ]]; then
            ech_line_client="  ech: ${ecfg}"
            # URI 参数里的 ech base64 含 + / =, 必须百分号编码 (否则第三方 parse_qsl 把 + 当空格)
            ech_param="ech=$(uri_encode "$ecfg")"
        fi
    fi

    local insec_field=false link_insec="insecure=0" pin_field=""
    # 用本函数(实际可信 CA)判定, 不再引用未定义的 $issuer (历史 bug: 真证书节点被恒标 insecure)
    if cert_is_trusted "$cert"; then
        : # 真证书, mihomo 不需要 skip
    else
        insec_field=true
        link_insec="insecure=1"
        [[ -n "$pinhex" ]] && pin_field="  pinSHA256: ${pinhex}"
    fi

        local authp
    authp=$(node_get "$sf" auth 2>/dev/null | tr -d '"')
    if [[ -z "$authp" ]]; then
        print_error "节点 auth 缺失 (yaml 被手工改坏?), 拒绝导出分享链接 — 请先恢复配置"
        return 1
    fi
# 带宽 (mihomo up/down + 链接 upmbps/downmbps): 方向取“客户端 up / down" (服务器 up → 客户客户端 down 的对偶)
    load_bw_env
    local bw_up_note bw_dn_note bw_lines_mihomo
    if node_get "$sf" bw_ign 2>/dev/null | grep -q true; then
        bw_up_note="ignoreClientBandwidth=true 生效时, 链接带宽仅参考 (服务端忽略 client 提示)"
    fi
    local srv_bw_up srv_bw_down
    srv_bw_up=$(node_get "$sf" bw_up 2>/dev/null | tr -d '":')
    srv_bw_down=$(node_get "$sf" bw_down 2>/dev/null | tr -d '":')
    if [[ -n "$srv_bw_up" && -n "$srv_bw_down" ]]; then
        bw_up_cl="${srv_bw_down% *}"    # server.down → client.up   (官方方向对偶)
        bw_dn_cl="${srv_bw_up% *}"      # server.up   → client.down
    else
        load_bw_env
        CLIENT_BW_UP="${CLIENT_BW_UP:-0}"; CLIENT_BW_DOWN="${CLIENT_BW_DOWN:-0}"
        if [[ "$CLIENT_BW_UP" != "0" && "$CLIENT_BW_UP" != "0.0" ]]; then bw_up_cl="$CLIENT_BW_UP"; else bw_up_cl=""; fi
        if [[ "$CLIENT_BW_DOWN" != "0" && "$CLIENT_BW_DOWN" != "0.0" ]]; then bw_dn_cl="$CLIENT_BW_DOWN"; else bw_dn_cl=""; fi
    fi
    if [[ -n "$bw_up_cl" && -n "$bw_dn_cl" ]]; then
        bw_lines_mihomo=$(printf '    up: "%s Mbps"\n    down: "%s Mbps"' "$bw_up_cl" "$bw_dn_cl")
    else
        bw_lines_mihomo=""
    fi
    local hop_lines="" mport_param=""
    if $is_range; then
        if [[ -n "${HY2_MIN_HOP_INTERVAL:-}" && -n "${HY2_MAX_HOP_INTERVAL:-}" ]]; then
            hop_lines="transport:
  udp:
    minHopInterval: ${HY2_MIN_HOP_INTERVAL}
    maxHopInterval: ${HY2_MAX_HOP_INTERVAL}"
        else
            hop_lines="transport:
  udp:
    hopInterval: ${HY2_HOP_INTERVAL:-30s}"
        fi
        mport_param="&mport=${rest}"
    fi

    # ---------- 客户端 yaml (官方内核 + mihomo 样例两种形态合一) ----------
    cat > "$outc" <<EOF
# ============================================================
# HY2 节点 [${name}] 客户端配置 (服务端 hy2-panel 导出, $(date +"%F %T"))
# 服务端节点文件: $sf
# ============================================================

# ---------- mihomo / Clash.Meta 用这一段 ----------
proxies:
  - name: HY2-x
    server: ${NODE_PUBLIC_IP}
    port: ${port_start}
    type: hysteria2
    sni: ${sni}
    password: ${authp}
    skip-cert-verify: ${insec_field}
$( [[ "$insec_field" == "true" && -n "$pinhex" ]] && echo "    fingerprint: ${pinhex}" )
$( $is_range && echo "    ports: ${rest}" && echo "    hop-interval: 10" || echo "" )
$( [[ -n "$obfs_pw" ]] && echo "    obfs: salamander" && echo "    obfs-password: ${obfs_pw}" || echo "" )
${bw_lines_mihomo}
    alpn:
      - h3

# ---------- 官方 hysteria 内核客户端 (支持 ECH/socks5+http 同口) ----------
server: ${NODE_PUBLIC_IP}:${rest}
auth: ${authp}

tls:
  sni: ${sni}
  insecure: ${insec_field}
${pin_field}
${ech_line_client}

$( [[ -n "$obfs_pw" ]] && echo "obfs:
  type: salamander
  salamander:
    password: ${obfs_pw}" || echo "# obfs: 未启用" )
$( [[ -n "$hop_lines" ]] && echo "" && cat <<< "$hop_lines" )

socks5:
  listen: ${CLIENT_LAN_IP:-0.0.0.0}:26542

http:
  listen: ${CLIENT_LAN_IP:-0.0.0.0}:26543
EOF
    

    # ---------- share link ----------
    local link
    link="hysteria2://$(uri_encode "$authp")@${NODE_PUBLIC_IP}:${port_start}?${link_insec}&sni=${sni}&alpn=h3"
    if [[ -n "$obfs_pw" ]]; then
        link="${link}&obfs=salamander&obfs-password=$(uri_encode "$obfs_pw")"
    else
        link="${link}&obfs=none"
    fi
    # 带宽: bw_up_cl/bw_dn_cl 已在上方解析 (server bw 存在→方向对偶; 否则取面板默认 CLIENT_BW_UP/DOWN)
    if [[ "$(node_get "$sf" bw_ign 2>/dev/null)" == "true" ]]; then
        print_info "该节点 ignoreClientBandwidth=true: 服务端忽略客户端带宽提示, 分享链接里 upmbps/downmbps 只是参考值"
    fi
    [[ -n "$bw_up_note" ]] && print_info "$bw_up_note"
    local link_bw=""
    [[ -n "$bw_up_cl" && -n "$bw_dn_cl" ]] && link_bw="&upmbps=$bw_up_cl&downmbps=$bw_dn_cl"
    link="${link}${link_bw}"
    [[ -n "$mport_param" ]] && link="${link}${mport_param}"
    [[ -n "$ech_param" ]] && link="${link}&${ech_param}"
    link="${link}#${name}"
    echo "$link" > "$outl"
    printf "导出完成: %s\n        %s\n" "$outc" "$outl"
}

node_export_all() {
    ensure_node_dirs
    scan_nodes
    local n
    for n in "${NODE_NAMES[@]:-}"; do
        node_export_client "$n" | sed "s/^/  [$n] /"
    done
}

# =====================================================================
# 新增节点 (多节点流程, 复用单节点交互组件; official @ systemd 模板)
# =====================================================================

# 生成某节点专属自签证书 (CN/SAN = 域名, 每节点独立一张)
# 输出: NODE_CERT / NODE_KEY (路径一律落在 $HY2_ETC, 与 node_add / 机器入口共用)
gen_node_selfsigned_cert() {  # $1=节点名 $2=域名
    local n="$1" dom="$2"
    NODE_CERT="${HY2_ETC}/server-${n}.crt"
    NODE_KEY="${HY2_ETC}/server-${n}.key"
    openssl req -x509 -nodes -newkey rsa:2048 \
        -keyout "$NODE_KEY" -out "$NODE_CERT" \
        -subj "/CN=${dom}" -addext "subjectAltName=DNS:${dom}" -days 36500 >/dev/null 2>&1 || return 1
    chown "root:$(hy2_svc_group)" "$NODE_CERT" "$NODE_KEY" 2>/dev/null
    chmod 644 "$NODE_CERT" 2>/dev/null
    chmod 640 "$NODE_KEY" 2>/dev/null
    return 0
}

node_add() {
    ensure_node_dirs
    MASQ_TYPE="proxy"; OBFS_TYPE="salamander"; MIMIC_ENABLED="false"; MIMIC_INTERFACE="eth0"
    QUIC_MAX_IDLE_TIMEOUT="30s"; QUIC_DISABLE_PMTU="false"
    SPEED_TEST="false"; REALM_URI=""; REALM_STUN=""; DISABLE_UDP="false"; UDP_IDLE_TIMEOUT=""; RESOLVER=""; SNIFF="false"
    printf "节点名称 (默认 hnode%s): " "$(date +%H%M)"
    read -r name
    name=$(sanitize_node_name "${name:-hnode$(date +%H%M)}")
    local sf; sf=$(node_file "$name")
    [[ -f "$sf" ]] && { print_error "节点 $name 已存在 ($sf), 先删除或换名"; return 1; }

    # —— 伪装域名
    select_masq_domain

    # —— 证书方案 (真证书走副本; 自签则本节点独立一张)
    ask_cert "$MASQ_DOMAIN"
    local ncert="$CERT_PATH" nkey="$KEY_PATH"
    if [[ "$CERT_TRUSTED" != "true" ]]; then
        ncert="${HY2_ETC}/server-${name}.crt"
        nkey="${HY2_ETC}/server-${name}.key"
        gen_node_selfsigned_cert "$name" "$CERT_DOMAIN" || { print_error "自签证书生成失败: $ncert"; return 1; }
        CERT_PATH="$ncert"; KEY_PATH="$nkey"; CERT_TRUSTED=false
    fi

    local nauth nport
    # Chrome Parrot 兼容性: 证书密钥类型检查 (仅警告, 不自动改证书)
    local ktype; ktype=$(cert_key_type "$ncert")
    [[ "$ktype" == "ed25519" ]] && print_warning "证书为 Ed25519: 实测 v2.12.3 时开启 Chrome Parrot 会握手失败 (CRYPTO_ERROR 0x128); 关闭 Chrome Parrot 后可正常连接 — 请在客户端同步关闭 Chrome Parrot"
    nauth=$(openssl rand -base64 16)
    nport=$(generate_port "Hysteria")

    # 端口跳跃 / obfs / ECH (复用现有交互函数)
    HOP_RANGE=""
    ask_port_hopping || return 1
    OBFS_PASSWORD=""
    ask_obfs
    ECH_ENABLED=false; ECH_PUBLIC_NAME="$MASQ_DOMAIN"
    ask_ech

    # —— 新增上游功能 (masquerade type / obfs type / mimic / QUIC) ——
    echo ""
    print_info "高级选项 (回车使用默认):"
    local _st; _st=$(safe_read "启用内置 speedTest (true/false)" "false"); SPEED_TEST="$_st"
    local _realm; _realm=$(safe_read "启用 Realms P2P 模式? (留空=否, 输入 realm URI=是)" "")
    if [[ -n "$_realm" ]]; then
        REALM_URI="$_realm"
        local _rs; _rs=$(safe_read "STUN 服务器 (逗号分隔, 留空用默认)" ""); REALM_STUN="$_rs"
        print_warning "Realms 模式: TLS 无法按域名验证, 推荐使用自签证书 + pinSHA256 (运行 hysteria cert 生成)"
    fi
    local _du; _du=$(safe_read "禁用 UDP 转发 (true/false)" "false"); DISABLE_UDP="$_du"
    local _uit; _uit=$(safe_read "UDP 空闲超时 (如 60s, 留空默认)" ""); UDP_IDLE_TIMEOUT="$_uit"
    local _res; _res=$(safe_read "自定义 resolver (如 https://1.1.1.1/dns-query, 留空默认)" ""); RESOLVER="$_res"
    local _sn; _sn=$(safe_read "启用协议嗅探 sniff (true/false)" "false"); SNIFF="$_sn"
    local _mt; _mt=$(safe_read "masquerade 类型 (proxy/file/string)" "proxy"); MASQ_TYPE="$_mt"
    if [[ "$MASQ_TYPE" == "file" ]]; then
        local _md; _md=$(safe_read "静态文件目录" "/var/www/html"); MASQ_DIR="$_md"
    elif [[ "$MASQ_TYPE" == "string" ]]; then
        local _ms; _ms=$(safe_read "返回字符串内容" "Hello"); MASQ_STRING="$_ms"
    fi
    local _ot; _ot=$(safe_read "obfs 类型 (salamander/gecko)" "salamander"); OBFS_TYPE="$_ot"
    local _mim; _mim=$(safe_read "启用 mimic 伪装 TCP (true/false, Linux)" "false"); MIMIC_ENABLED="$_mim"
    if [[ "$MIMIC_ENABLED" == "true" ]]; then
        local _mi; _mi=$(safe_read "mimic 网卡接口" "eth0"); MIMIC_INTERFACE="$_mi"
    fi
    local _qi; _qi=$(safe_read "QUIC maxIdleTimeout" "30s"); QUIC_MAX_IDLE_TIMEOUT="$_qi"
    local _qp; _qp=$(safe_read "QUIC disablePathMTUDiscovery (true/false)" "false"); QUIC_DISABLE_PMTU="$_qp"

    # —— 拥塞控制 / bandwidth / chrome parrot (v2.8.0+ 语义, 内核实测 v2.12.3) ——
    echo ""
    ask_srv_congestion
    if [[ -n "$SRV_BW_UP" && "$SRV_CONGESTION" == "bbr" ]]; then
        print_info "注意: 服务端同时设置 bandwidth 与 congestion: BBR (bandwidth 将仅作为客户端提示对端协商参照, 服务端发送被 congestion 接管)"
    fi

    local nech_pem=""
    if [[ "$ECH_ENABLED" == "true" ]]; then
        nech_pem="${HY2_ETC}/ech-${name}.pem"
        print_info "生成 ECH 密钥 (public-name=$ECH_PUBLIC_NAME)..."
        if ech_gen_pem "$nech_pem" "$ECH_PUBLIC_NAME" >/dev/null; then
            print_info "ECH configList 提取成功 (已写入分享链接参数)"
        else
            print_warning "$ECH_GEN_ERR (ECH 未生效, 已按无 ECH 继续)"
            ECH_ENABLED=false; nech_pem=""
        fi
    fi

    # 统一走唯一配置生成器 create_server_config (不再在本函数里拼第二份 yaml)
    AUTH_PASSWORD="$nauth"
    PORT="$nport"
    ECH_PEM="$nech_pem"
    create_server_config "$(node_file "$name")" || { print_error "配置写入失败: $(node_file "$name")"; return 1; }

    SERVER_PUBLIC_IP_CUSTOM=""
    node_export_client "$name" >/dev/null

    printf "立即启动此节点? (y/N): "
    read -r runyn || runyn="n"
    local PRECHECK_FAILED=false
    if ! validate_node_cfg "$(node_file "$name")"; then
        PRECHECK_FAILED=true
        print_error "✗ 配置未通过预检, 已阻止启动 (上面列出的原因); 文件仍保留在 ${NODES_OUT_DIR}/"
    elif [[ "$(clean_input2 "${runyn:-n}")" =~ ^[Yy] ]]; then
        systemctl enable --now "hysteria-server@${name}.service" >/dev/null 2>&1
        sleep 2
        if systemctl is-active --quiet "hysteria-server@${name}.service"; then
            print_ok "节点 $name 已启动, 服务端口: $(node_get "$(node_file "$name")" listen)"
        else
            print_error "启动失败 —— 常见原因: 端口被占用 / 证书文件没权限。用『菜单9 服务端日志』看最后一行: journalctl -u hysteria-server@${name}.service -n 20"
        fi
    else
        print_info "暂不启动 (之后可在 多节点管理 3 里启动)"
    fi
    echo
    if [[ "${PRECHECK_FAILED:-false}" == "true" ]]; then
        print_info "修正问题后可在『多节点管理 3.节点 启停』里再次启动"
    else
        echo "  客户端配置: ${NODES_OUT_DIR}/${name}/client.yaml"
        echo "  分享链接  : ${NODES_OUT_DIR}/${name}/share.txt"
    fi
}
# (配置/链接路径在 validate 失败时已单独提示错误; 不静默覆盖)

# =====================================================================
# 非交互新增节点 (kctl.sh `server node create` 的唯一实现)
#   与 node_add 的区别: 不读任何 stdin, 参数由 argv 给出; 配置生成复用 create_server_config。
#   $1=name $2=domain $3=cert $4=key $5=port $6=obfs_password $7=bandwidth(up:down)
#   $8=hop(起始-结束|空)  端口跳跃区间, 起点即主监听端口 (port 与 hop 至少给一个)
#   $9=ech(on|off)        ECH 开关 (需内核 ≥2.12.3); 等价于 --ech-mode own/off
#   ${10}=ech_domain      own: ECH 外层 public-name(幌子); public: 要校验 DNS 的域名
#   ${11}=congestion      bbr|reno (空 = 内核默认)
#   ${12}=bbr_profile     standard|aggressive|conservative (仅 bbr)
#   ${13}=cert_mode       copy|link|auto (空 = auto: 续期目录直引, 其它复制)
#   ${14}=ech_mode        off|own|public (空 = 由 $9 推导: on→own, 否则 off)
#   ${15}=ech_public_name 外层幌子域名 (own/public 均可, 空 = ${10} 或伪装域名)
#   成功: 返回 0, 输出 NI_FILE/NI_CERT/NI_KEY/NI_SNI/NI_UNIT/NI_UNIT_TEMPLATE/NI_CLIENT/NI_BW
#         以及 NI_HOP/NI_ECH/NI_ECH_PUB/NI_ECH_MODE/NI_ECH_CONFIG/NI_ECH_DNS_VERIFIED/
#         NI_CONGESTION/NI_BBR_PROFILE/NI_CERT_MODE/NI_CERT_SOURCE/NI_CERT_NOTE/NI_CERT_WARN
#   失败: 返回 1(内部/校验) 2(参数) 5(冲突: 节点已存在 / 公网 ECH 与本节点密钥不符), 原因写 NI_ERR
#   行为: 预检失败会回滚本次新建的 yaml/自签证书/ECH 密钥/导出目录 (不留半成品, 不伪造成功)
# =====================================================================
node_add_noninteractive() {
    local name="${1:-}" domain="${2:-}" cert="${3:-}" key="${4:-}" port="${5:-}" obfs_pw="${6:-}" bw="${7:-}"
    local hop="${8:-}" ech="${9:-}" ech_domain="${10:-}" congestion="${11:-}" bbr_profile="${12:-}" cert_mode="${13:-}"
    local ech_mode="${14:-}" ech_public_name="${15:-}" listen_host="${16:-}"
    NI_ERR=""; NI_ERRORS=""; NI_FILE=""; NI_CERT=""; NI_KEY=""; NI_SNI=""
    NI_UNIT=""; NI_UNIT_TEMPLATE=false; NI_CLIENT=""; NI_BW=""; NI_GENERATED_CERT=false
    NI_HOP=""; NI_ECH=false; NI_ECH_PUB=""; NI_CONGESTION=""; NI_BBR_PROFILE=""
    NI_ECH_MODE=""; NI_ECH_CONFIG=""; NI_ECH_DNS_VERIFIED=false; NI_LISTEN_HOST=""
    NI_CERT_MODE=""; NI_CERT_SOURCE=""; NI_CERT_NOTE=""; NI_CERT_WARN=""; NI_CERT_STEP=""
    local sname; sname=$(sanitize_node_name "$name")
    if [[ -z "$name" || "$sname" == "__illegal__" || "$sname" != "$name" ]]; then
        NI_ERR="节点名非法: '$name' (只允许 a-z0-9_- , 1-24 位, 且不能是 default/config/hysteria/server)"
        return 2
    fi
    # 域名字符集 (避免换行/冒号等把值注入到生成的 YAML)
    if [[ -n "$domain" && ! "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
        NI_ERR="域名非法: '$domain' (只允许字母/数字/./-)"; return 2
    fi
    # obfs 密码将原样写入 yaml 的 password 字段: 只收 URL-safe 字符
    if [[ -n "$obfs_pw" && ! "$obfs_pw" =~ ^[A-Za-z0-9._~+/=-]{1,128}$ ]]; then
        NI_ERR="obfs 密码非法 (只允许 A-Za-z0-9 . _ ~ + / = -, 1-128 位)"; return 2
    fi
    # 证书路径不允许空白/控制字符 (会破坏 yaml 标量)
    if [[ "$cert" == *[[:space:]]* || "$key" == *[[:space:]]* ]]; then
        NI_ERR="证书/私钥路径不能含空白字符: '$cert' / '$key'"; return 2
    fi
    # —— 端口跳跃区间 (复用 hop_validate_range; strict: 跨度超 10000 直接拒绝) ——
    if [[ -n "$hop" ]]; then
        if ! hop_validate_range "$hop" strict; then NI_ERR="$HOP_ERR"; return 2; fi
        if [[ -z "$port" ]]; then
            port="$HOP_START"
        elif [[ "$port" != "$HOP_START" ]]; then
            NI_ERR="--port ($port) 与 --hop 起点 ($HOP_START) 不一致: 端口跳跃时主监听端口恒为区间起点, 请把 --port 设为 $HOP_START 或省略 --port"
            return 2
        fi
    fi
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        NI_ERR="端口非法: '$port' (应为 1-65535)"; return 2
    fi
    # —— 监听地址 (--listen-host): 空 = 双栈 wildcard; :: / 0.0.0.0 / 具体 IPv4|IPv6 ——
    listen_host="${listen_host#[}"; listen_host="${listen_host%]}"
    if [[ -n "$listen_host" ]]; then
        if [[ "$listen_host" == *[[:space:]]* ]] || ! hy2_is_ip_literal "$listen_host"; then
            NI_ERR="--listen-host 非法: '$listen_host' (只接受 :: / 0.0.0.0 / IPv4 / IPv6 字面量)"; return 2
        fi
    fi
    LISTEN_HOST="$listen_host"; NI_LISTEN_HOST="$listen_host"

    # —— 拥塞控制枚举 (内核只认 bbr|reno; bbrProfile 只认 standard|aggressive|conservative) ——
    case "$congestion" in
        "") SRV_CONGESTION="default" ;;
        bbr|reno) SRV_CONGESTION="$congestion" ;;
        *) NI_ERR="--congestion 只允许 bbr|reno (当前 '$congestion')"; return 2 ;;
    esac
    case "$bbr_profile" in
        "") ;;
        standard|aggressive|conservative)
            [[ "$SRV_CONGESTION" == "bbr" ]] || { NI_ERR="--bbr-profile 只能与 --congestion bbr 一起使用"; return 2; }
            SRV_BBR_PROFILE="$bbr_profile" ;;
        *) NI_ERR="--bbr-profile 只允许 standard|aggressive|conservative (当前 '$bbr_profile')"; return 2 ;;
    esac
    # —— ECH 开关 + 外层域名 (版本闸门在生成密钥前统一判) ——
    # --ech-mode off|own|public 是新入口; --ech on|off 保留为兼容别名 (on == own)
    case "$ech" in
        ""|off) ech="off" ;;
        on) ;;
        *) NI_ERR="--ech 只允许 on|off (当前 '$ech')"; return 2 ;;
    esac
    case "$ech_mode" in
        "") [[ "$ech" == "on" ]] && ech_mode="own" || ech_mode="off" ;;
        off|own|public) ;;
        *) NI_ERR="--ech-mode 只允许 off|own|public (当前 '$ech_mode')"; return 2 ;;
    esac
    # 两种写法同时给且互相矛盾 → 参数错误 (不猜用户意图)
    if [[ "$ech" == "on" && "$ech_mode" == "off" ]]; then
        NI_ERR="--ech on 与 --ech-mode off 互相矛盾: 二选一"; return 2
    fi
    [[ "$ech_mode" == "off" && -n "$ech_domain" ]] && { NI_ERR="--ech-domain 需要 --ech-mode own|public (当前 off)"; return 2; }
    if [[ -n "$ech_domain" ]]; then
        [[ "$ech_domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || {
            NI_ERR="--ech-domain 域名非法: '$ech_domain' (只允许字母/数字/./-)"; return 2; }
    fi
    if [[ "$ech_mode" == "public" && -z "$ech_domain" ]]; then
        NI_ERR="--ech-mode public 必须给 --ech-domain <要校验 DNS 的域名>"; return 2
    fi
    if [[ -n "$ech_public_name" ]]; then
        [[ "$ech_mode" != "off" ]] || { NI_ERR="--ech-public-name 需要 --ech-mode own|public"; return 2; }
        [[ "$ech_public_name" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || {
            NI_ERR="--ech-public-name 域名非法: '$ech_public_name'"; return 2; }
    fi
    [[ "$ech_mode" == "on" ]] && ech_mode="own"
    [[ "$ech_mode" != "off" ]] && ech="on"
    # —— 证书安装模式 ——
    case "${cert_mode:-auto}" in
        copy|link|auto) cert_mode="${cert_mode:-auto}" ;;
        *) NI_ERR="--cert-mode 只允许 copy|link|auto (当前 '$cert_mode')"; return 2 ;;
    esac

    ensure_node_dirs
    local sf; sf=$(node_file "$sname")
    [[ -f "$sf" ]] && { NI_ERR="节点已存在: $sf"; return 5; }

    # —— 证书: 外部真证书 (复制副本) 或 自签 (每节点独立一张) ——
    if [[ -n "$cert" || -n "$key" ]]; then
        [[ -n "$cert" && -n "$key" ]] || { NI_ERR="--cert 与 --key 必须同时提供"; return 2; }
        [[ -f "$cert" && -f "$key" ]] || { NI_ERR="证书/私钥不存在: $cert / $key"; return 2; }
        cert_not_expired "$cert" || { NI_ERR="证书已过期或不可读: $cert"; return 2; }
        CERT_DOMAIN=$(extract_cert_domain "$cert")
        CERT_TRUSTED=false; cert_is_trusted "$cert" && CERT_TRUSTED=true
        if [[ "$cert" != "${HY2_ETC}/"* || "$key" != "${HY2_ETC}/"* ]]; then
            # 唯一安装实现: copy 副本 / link 直引 (续期目录默认 link) + 保证 hysteria 可读
            if ! cert_install_core "$cert_mode" "$sname" "$cert" "$key" "$CERT_DOMAIN"; then
                NI_ERR="$CERT_INSTALL_ERR"
                NI_CERT_STEP="$CERT_INSTALL_STEP"
                return 1
            fi
            NI_CERT_MODE="$CERT_MODE"; NI_CERT_SOURCE="$cert"
            NI_CERT_NOTE="$CERT_INSTALL_NOTE"; NI_CERT_WARN="$CERT_INSTALL_WARN"
        else
            CERT_PATH="$cert"; KEY_PATH="$key"
            NI_CERT_MODE="in-place"; NI_CERT_SOURCE="$cert"
            NI_CERT_NOTE="证书已在本机 ${HY2_ETC} 内, 原地引用"
        fi
    else
        [[ -n "$domain" ]] || { NI_ERR="缺少证书: 用 --domain 生成自签证书, 或 --cert/--key 指定已有证书"; return 2; }
        CERT_DOMAIN="$domain"; CERT_TRUSTED=false
        gen_node_selfsigned_cert "$sname" "$CERT_DOMAIN" || { NI_ERR="自签证书生成失败: ${HY2_ETC}/server-${sname}.crt"; return 1; }
        CERT_PATH="$NODE_CERT"; KEY_PATH="$NODE_KEY"; NI_GENERATED_CERT=true
        NI_CERT_MODE="selfsigned"; NI_CERT_SOURCE="$NODE_CERT"
    fi

    # —— create_server_config 的输入全局 (与 install_hysteria 的调用约定一致) ——
    MASQ_DOMAIN="${domain:-$CERT_DOMAIN}"
    # 新增上游功能: 默认值 (可通过环境变量覆盖)
    : "${MASQ_TYPE:=proxy}"
    : "${OBFS_TYPE:=salamander}"
    : "${MIMIC_ENABLED:=false}"
    PORT="$port"
    HOP_RANGE="$hop"
    AUTH_PASSWORD=$(openssl rand -base64 16)
    OBFS_PASSWORD="$obfs_pw"
    ECH_ENABLED=false; ECH_PEM=""
    SRV_BW_UP=""; SRV_BW_DOWN=""; SRV_IGNORE_CBW=false; SRV_DISABLE_LOSSCOMP=false
    if [[ -n "$bw" ]]; then
        local bup="${bw%%:*}" bdn="${bw#*:}"
        if [[ "$bw" != *:* || -z "$bup" || -z "$bdn" ]]; then
            NI_ERR="--bandwidth 格式应为 up:down (如 100mbps:200mbps)"; return 2
        fi
        [[ "$bup" =~ ^[0-9.]+$ ]] && bup="${bup} mbps"
        [[ "$bdn" =~ ^[0-9.]+$ ]] && bdn="${bdn} mbps"
        if ! [[ "$bup" =~ ^[0-9.]+[[:space:]]*(bps|kbps|mbps|gbps)$ && "$bdn" =~ ^[0-9.]+[[:space:]]*(bps|kbps|mbps|gbps)$ ]]; then
            NI_ERR="--bandwidth 单位非法: '$bw' (bps/kbps/mbps/gbps)"; return 2
        fi
        SRV_BW_UP="$bup"; SRV_BW_DOWN="$bdn"; NI_BW="${bup}/${bdn}"
    fi
    NI_HOP="$HOP_RANGE"; NI_CONGESTION="$SRV_CONGESTION"; NI_BBR_PROFILE="$SRV_BBR_PROFILE"

    # —— ECH 密钥 (唯一实现 ech_gen_pem; 版本闸门 ≥2.12.3) ——
    #    own   : 生成密钥对, 客户端靠 configList 引导 (推荐)
    #    public: 生成密钥对 + 校验该域名的 HTTPS 记录确实发布了**本节点这把** configList
    #            (别人的公开 ECH 私钥不在你手里, 服务端解不开 → 直接拒绝并说明)
    if [[ "$ech" == "on" ]]; then
        if ! ech_version_ok; then
            NI_ERR="--ech-mode $ech_mode 不可用: $ECH_GATE_ERR"; return 2
        fi
        local pn="${ech_public_name:-${ech_domain:-$MASQ_DOMAIN}}"
        [[ "$ech_mode" == "public" && -z "$ech_public_name" && -n "$ech_domain" ]] && pn="$MASQ_DOMAIN"
        ECH_PEM="${HY2_ETC}/ech-${sname}.pem"
        if ! ech_gen_pem "$ECH_PEM" "$pn" >/dev/null; then
            NI_ERR="ECH 密钥生成失败: $ECH_GEN_ERR"; return 2
        fi
        ECH_ENABLED=true; NI_ECH=true; NI_ECH_PUB="$pn"; NI_ECH_MODE="$ech_mode"; NI_ECH_CONFIG="$ECH_CONFIG"
        if [[ "$ech_mode" == "public" ]]; then
            local prc
            ech_public_verify "$ech_domain" "$ECH_CONFIG"; prc=$?
            if (( prc != 0 )); then
                rm -f "$ECH_PEM" 2>/dev/null
                ECH_ENABLED=false; ECH_PEM=""; NI_ECH=false
                NI_ERR="公开 ECH 校验失败: $ECH_PUB_ERR"
                return "$prc"     # 2 = 域名没发布 ECH / 5 = 发布了但不是本节点密钥
            fi
            NI_ECH_DNS_VERIFIED=true
        fi
    fi

    # —— 复用既有配置生成器写节点 yaml (唯一实现, 不重复拼配置) ——
    create_server_config "$sf" || { NI_ERR="配置写入失败: $sf"; return 1; }
    NI_FILE="$sf"; NI_CERT="$CERT_PATH"; NI_KEY="$KEY_PATH"
    NI_LISTEN=$(node_get "$sf" listen 2>/dev/null)
    NI_SNI=$(extract_cert_domain "$CERT_PATH")
    [[ "$NI_SNI" == *.* ]] || NI_SNI="$MASQ_DOMAIN"
    NI_UNIT="hysteria-server@${sname}.service"
    # 非 default 节点的单元由安装包提供的 hysteria-server@.service 模板实例化
    # (node_add 同样不生成单元文件); 这里只如实探测模板是否存在, 不动 systemd。
    local f
    for f in /etc/systemd/system/hysteria-server@.service /usr/lib/systemd/system/hysteria-server@.service /lib/systemd/system/hysteria-server@.service; do
        [[ -f "$f" ]] && { NI_UNIT_TEMPLATE=true; break; }
    done

    # —— 预检: 与交互流程一致 (validate_node_cfg), 失败即回滚本次新建 ——
    local vout vrc
    vout=$(validate_node_cfg "$sf" 2>&1); vrc=$?
    NI_ERRORS="$vout"
    if (( vrc != 0 )); then
        rm -f "$sf"
        rm -rf "${NODES_OUT_DIR:?}/${sname}" 2>/dev/null
        rm -f "$(cert_meta_dir)/${sname}.json" 2>/dev/null
        [[ -n "$ECH_PEM" ]] && rm -f "$ECH_PEM" 2>/dev/null
        if [[ "$NI_GENERATED_CERT" == "true" ]]; then
            rm -f "${HY2_ETC}/server-${sname}.crt" "${HY2_ETC}/server-${sname}.key"
        fi
        NI_ERR="配置预检未通过, 已回滚本次新建 (节点未创建)"
        return 1
    fi

    # —— 客户端产物 (client.yaml / share.txt); 失败不影响节点本身 ——
    if node_export_client "$sname" >/dev/null 2>&1; then
        NI_CLIENT="${NODES_OUT_DIR}/${sname}/client.yaml"
    fi
    return 0
}

node_list() {
    scan_nodes
    ((${#NODE_NAMES[@]} == 0)) && { print_warning "未发现节点 (请先执行 '1 服务端→1 安装' 或 '→2 多节点管理→2 新增节点')"; return; }
    local n uf st i=1 num
    echo "节点列表"
    echo "----------------------"
    for n in "${NODE_NAMES[@]}"; do
        uf=$(node_file "$n")
        if [[ "$n" == "default" ]]; then
            st=$(systemctl is-active hysteria-server.service 2>/dev/null || echo inactive)
        else
            st=$(systemctl is-active "hysteria-server@${n}.service" 2>/dev/null || echo inactive)
        fi
        num=$(printf "%02d" "$i")
        local ob="无"
        [[ -n "$(node_get "$uf" obfs_pw 2>/dev/null)" ]] && ob="Salamander"
        echo -e "  ${GREEN}${num})${PLAIN} $(printf '%-14s' "$n") ${BLUE}$(printf '%-27s' "$(node_get "$uf" listen 2>/dev/null)")${PLAIN} $( [[ $st == active ]] && echo -e "${GREEN}● 运行中${PLAIN}" || echo -e "${RED}○ 停止${PLAIN}" )  混淆: $(printf '%-10s' "$ob") 伪装: $(node_get "$uf" masq 2>/dev/null)"
        ((i++))
    done
}

node_pick() {
    scan_nodes
    ((${#NODE_NAMES[@]} == 0)) && { print_warning "无节点" >&2; return 1; }
    local n c num
    echo "节点列表" >&2
    echo "----------------------" >&2
    local i=1 uf st ob
    for n in "${NODE_NAMES[@]}"; do
        uf=$(node_file "$n")
        if [[ "$n" == "default" ]]; then
            st=$(systemctl is-active hysteria-server.service 2>/dev/null || echo inactive)
        else
            st=$(systemctl is-active "hysteria-server@${n}.service" 2>/dev/null || echo inactive)
        fi
        num=$(printf "%02d" "$i")
        ob="无"; [[ -n "$(node_get "$uf" obfs_pw 2>/dev/null)" ]] && ob="Salamander"
        echo -e "  ${GREEN}${num})${PLAIN} $(printf '%-14s' "$n") ${BLUE}$(printf '%-24s' "$(node_get "$uf" listen 2>/dev/null)")${PLAIN} $( [[ $st == active ]] && echo -e "${GREEN}● 运行中${PLAIN}" || echo -e "${RED}○ 停止${PLAIN}" )  混淆: $ob" >&2
        ((i++))
    done
    printf "选择节点 (1-%d): " "${#NODE_NAMES[@]}" >&2
    if ! read -r c; then
        print_error "输入流被中断, 已安全退出" >&2; return 1
    fi
    if [[ "$c" =~ ^[0-9]+$ ]] && (( c>=1 && c<=${#NODE_NAMES[@]} )); then
        echo "${NODE_NAMES[$((c-1))]}"
        return 0
    fi
    print_error "无效的选项" >&2; return 1
}


# 查看某节点的客户端配置 + 分享链接 (单独节点视图)
node_show_client() {
    local n; n=$(node_pick) || { print_warning "无节点"; return; }
    ensure_node_dirs
    local d="${NODES_OUT_DIR}/${n}"
    if [[ -f "${d}/client.yaml" ]]; then
        echo "==================== 节点 $n 客户端配置 (client.yaml) ===================="
        cat "${d}/client.yaml"
    else
        print_warning "$n 尚未导出过; 先执行菜单 5 一键导出"
    fi
    if [[ -f "${d}/share.txt" ]]; then
        echo ""
        echo "分享链接:"
        cat "${d}/share.txt"
    fi
}

# =====================================================================
# 删除节点核心 (非交互; 供 多节点管理→4 与 kctl 机器入口共用, 唯一删除路径)
#   备份目录固定 /tmp/hy2-node-del-bak (与旧菜单一致); 幂等: 不存在不算错误
#   $1=节点名
#   输出全局: HY2_DEL_EXISTED(true|false) HY2_DEL_BACKUP(备份|空) HY2_DEL_FILES(逗号分隔)
#   退出码: 0=已删除或本就不存在 / 1=备份失败(拒绝删除) / 2=节点名非法 / 4=default 不走这里
# =====================================================================
node_delete_core() {
    local n="${1:-}"
    HY2_DEL_EXISTED=false; HY2_DEL_BACKUP=""; HY2_DEL_FILES=""
    [[ "$n" == "default" ]] && return 4
    n=$(sanitize_node_name "$n")
    [[ "$n" == "__illegal__" ]] && return 2

    local -a pres=()
    local f
    for f in "${HY2_ETC}/${n}.yaml" "${HY2_ETC}/hy2-${n}.yaml" \
             "${HY2_ETC}/server-${n}.crt" "${HY2_ETC}/server-${n}.key" "${HY2_ETC}/ech-${n}.pem"; do
        [[ -e "$f" ]] && pres+=("$f")
    done
    [[ -d "${NODES_OUT_DIR}/${n}" ]] && pres+=("${NODES_OUT_DIR}/${n}")
    if ((${#pres[@]} == 0)); then
        hy2_warp_prune_node "$n"   # 幂等: 文件没了也要摘 WARP 引用
        return 0
    fi

    HY2_DEL_EXISTED=true
    mkdir -p /tmp/hy2-node-del-bak
    # 只把 $HY2_ETC 下的配置/证书/ECH 打进备份 (导出目录可再生, 不入包)
    local -a rel=()
    for f in "${pres[@]}"; do
        case "$f" in "${HY2_ETC}"/*) rel+=("${f#"${HY2_ETC}"/}") ;; esac
    done
    if ((${#rel[@]})); then
        local bak="/tmp/hy2-node-del-bak/node-${n}-$(date +%m%d%H%M%S).tar.gz"
        tar -czf "$bak" -C "$HY2_ETC" "${rel[@]}" 2>/dev/null && HY2_DEL_BACKUP="$bak"
        # 无备份不删除 (旧菜单也是先打包再删)
        [[ -z "$HY2_DEL_BACKUP" ]] && { HY2_DEL_EXISTED=false; return 1; }
    fi

    # 系统单元操作只对真机 /etc/hysteria 生效; 伪根 (kctl 回归测试) 不碰 systemd
    if [[ "$HY2_ETC" == "/etc/hysteria" ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl stop "hysteria-server@${n}.service" 2>/dev/null
        systemctl disable "hysteria-server@${n}.service" 2>/dev/null
    fi
    rm -f "${HY2_ETC}/${n}.yaml" "${HY2_ETC}/hy2-${n}.yaml" \
          "${HY2_ETC}/server-${n}.crt" "${HY2_ETC}/server-${n}.key" "${HY2_ETC}/ech-${n}.pem"
    rm -rf "${NODES_OUT_DIR:?}/${n}"
    if [[ "$HY2_ETC" == "/etc/hysteria" ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload 2>/dev/null
    fi
    HY2_DEL_FILES=$(printf '%s,' "${pres[@]}"); HY2_DEL_FILES="${HY2_DEL_FILES%,}"
    hy2_warp_prune_node "$n"
    return 0
}


traffic_stats_menu() {
    # kctl server stats 是全节点开关 (不接受 --name), 面板别再让用户盲选节点
    echo "流量统计 (trafficStats, 全节点)"
    echo "1) 状态  2) 启用  3) 禁用  0) 返回"
    read -p "选择: " op || return
    case "$op" in
        1|2|3)
            local _op=status; [[ "$op" == 2 ]] && _op=enable; [[ "$op" == 3 ]] && _op=disable
            panel_kctl_run server stats "$_op" ;;
        0) return ;;
        *) print_error "无效选项" ;;
    esac
}

node_auth_manage() {
    local n; n=$(node_pick) || { print_warning "无节点"; return; }
    local uf; uf=$(node_file "$n")
    [[ -f "$uf" ]] || { print_error "节点文件不存在"; return; }
    local atype
    atype=$(python3 - "$uf" /tmp/.atype_out 2>/dev/null <<'PYEOF'
import yaml, sys
d=yaml.safe_load(open(sys.argv[1])) or {}
t=(d.get("auth") or {}).get("type","password")
open(sys.argv[2],"w").write(t)
PYEOF
)
    atype=$(cat /tmp/.atype_out 2>/dev/null)
    if [[ "$atype" != "userpass" ]]; then
        print_warning "该节点 auth.type=$atype，不是 userpass 多用户。"
        return
    fi
    echo "当前用户:"
    python3 -c "import yaml,sys; d=yaml.safe_load(open(sys.argv[1])) or {}; up=(d.get('auth') or {}).get('userpass') or {}; [print('  ',u) for u in up]" "$uf"
    echo "1) 添加用户  2) 删除用户  0) 返回"
    read -p "选择: " op || return
    case "$op" in
        1)
            printf "用户名: "; read -r u
            printf "口令: "; read -r pw
            [[ -z "$u" || -z "$pw" ]] && { print_error "用户名/口令不能为空"; return; }
            python3 - "$uf" "$u" "$pw" <<'PYEOF'
import sys, yaml
f,u,pw=sys.argv[1:]
d=yaml.safe_load(open(f)) or {}
auth=d.setdefault("auth",{})
auth["type"]="userpass"
up=auth.setdefault("userpass",{})
up[u]=pw
yaml.safe_dump(d, open(f,"w"), default_flow_style=False, sort_keys=False, allow_unicode=True)
print("OK")
PYEOF
            validate_node_cfg "$uf" && print_ok "已添加用户 $u" ;;
        2)
            printf "要删除的用户名: "; read -r u
            python3 - "$uf" "$u" <<'PYEOF'
import sys, yaml
f,u=sys.argv[1:]
d=yaml.safe_load(open(f)) or {}
auth=d.get("auth",{})
up=auth.get("userpass",{})
if u in up:
    del up[u]
    yaml.safe_dump(d, open(f,"w"), default_flow_style=False, sort_keys=False, allow_unicode=True)
    print("OK")
else:
    print("NOTFOUND")
PYEOF
            validate_node_cfg "$uf" && print_ok "已删除用户 $u" ;;
        0) return ;;
        *) print_error "无效选项" ;;
    esac
}


node_menu() {
    while true; do
        echo -e "
  ${GREEN}多节点管理${PLAIN} (默认节点 default 也算其中之一)
  ----------------------
  1. 列出节点 / 状态
  2. 新增节点
  3. 节点 启动/停止/重启/状态
  4. 删除节点
  5. 导出全部客户端配置
  6. 查看某节点的客户端配置 + 分享链接
  7. 修改节点配置
  8. 证书清单 (只读: 每个证书/私钥的 copy|link、源路径、副本是否落后、被哪个节点用)
  9. 单节点导出 (四类客户端配置 + 分享链接: hysteria / mihomo / sing-box / URI)
  10. 单节点导出/分享 (kctl 统一实现: 问格式/是否暴露凭据/--user; userpass 节点按用户导出)
  11. 高级设置 (masquerade/obfs type/mimic/QUIC)
  12. 多用户管理 (auth.userpass)
  0. 返回
  ----------------------"
        read -p "请输入选项 [0-12]: " nc || { echo "输入流已结束(EOF), 退出"; exit 130; }
        case "$nc" in
            0) return ;;
            1) node_list ;;
            2) node_add ;;
            6) node_show_client ;;
            7) server_edit_config ;;
            3)
                local n; n=$(node_pick) || { print_warning "无节点"; continue; }
                local uf=$(node_file "$n")
                local un="hysteria-server@${n}.service"
                [[ "$n" == "default" ]] && un="hysteria-server.service"
                echo "节点 $n 选项: 1)启动 2)停止 3)重启 4)状态 5)配置验证"
                read -p "选择 [1-5]: " op
                case "$op" in
                    1|3)
                        # 启停走 node_ctl_core (与 kctl server node start|restart 同一实现):
                        # 必须轮询到"真的 active 并稳得住"才算成功, 起来就死的进程不会被报成功。
                        local act="start"; [[ "$op" == "3" ]] && act="restart"
                        if validate_node_cfg "$uf"; then
                            node_ctl_core "$act" "$n"
                            if [[ "${NODE_CTL_OK:-}" == "true" ]]; then
                                print_ok "${NODE_CTL_MSG}"
                            else
                                print_error "✗ ${NODE_CTL_ERR}"
                                printf '%s\n' "${NODE_CTL_LOG_TAIL:-}" | tail -n 8
                            fi
                        else
                            print_error "✗ 启动被拦截, 原因见上方红字; 修好后重试"
                        fi;;
                    2)
                        # 停止同样走 node_ctl_core: 停止后确认 inactive, 本来没跑 → 幂等
                        node_ctl_core stop "$n"
                        if [[ "${NODE_CTL_OK:-}" == "true" ]]; then print_ok "${NODE_CTL_MSG}"
                        else print_error "✗ ${NODE_CTL_ERR}"; fi ;;
                    4) systemctl status "${un}" --no-pager | head -12 ;;
                    5) validate_node_cfg "$uf" && print_ok "配置验证通过" ;;
                esac ;;
            4)
                local n; n=$(node_pick) || continue
                [[ "$n" == "default" ]] && { print_error "默认节点请用主菜单 2 (卸载)"; continue; }
                printf "确认删除节点 %s? 输入大写 DEL 确认: " "$n"
                read -r dc || dc=""
                if [[ "$dc" == "DEL" ]]; then
                    node_delete_core "$n"
                    case $? in
                        0)
                            if [[ "$HY2_DEL_EXISTED" == "true" ]]; then
                                print_info "已把该节点配置备份到 ${HY2_DEL_BACKUP} (防止误删后找不回)"
                                print_ok "节点 $n 已删除 (配置已备份到 /tmp/hy2-node-del-bak/)"
                            else
                                print_warning "节点 $n 不存在 (可能已被删除), 无需操作"
                            fi ;;
                        1) print_error "备份失败, 已中止删除 (先检查 /tmp/hy2-node-del-bak 可写)" ;;
                        2) print_error "节点名非法: $n" ;;
                        *) print_error "删除节点 $n 失败" ;;
                    esac
                fi ;;
            5)
                ensure_node_dirs
                node_export_all
                ;;
            8) cert_list_menu ;;
            9) node_export_menu ;;
            10) node_export_share_menu ;;
            11) node_advanced_edit ;;
            12) node_auth_manage ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# =====================================================================
# 配置验证器 (启动前通用)
# validate_node_cfg <服务端yaml>  → 0=通过 1=失败 (stderr 打印具体错误)
# =====================================================================
validate_node_cfg() {
    local f="$1"
    local errs=0
    [[ -f "$f" ]] || { echo "节点文件不存在: $f"; return 1; }
    # 官方样本占位不是真节点: 如实报根因, 不报一串 listen/证书缺失误导排障。
    if hy2_placeholder_config "$f"; then
        echo "官方样本占位配置 (your.domain.net/your@email.com), 不是真节点: $f"
        return 1
    fi

    # YAML 语法 (python3 yaml 可用则深度校验)
    if command -v python3 >/dev/null && python3 -c "import yaml" 2>/dev/null; then
        if ! python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" "$f" 2>/dev/null; then
            echo "YAML 语法错误"; errs=$((errs+1))
        fi
    fi

    # quic.maxIdleTimeout 空/非法 duration 内核会 FATAL (高级设置曾写空杀节点)
    if grep -qE "^[[:space:]]*maxIdleTimeout:[[:space:]]*(''|\"\")?[[:space:]]*$" "$f"; then
        echo "quic.maxIdleTimeout 为空 (内核 invalid duration)"; errs=$((errs+1))
    fi

    # listen
    local listen; listen=$(node_get "$f" listen)
    [[ -z "$listen" ]] && { echo "listen 字段缺失/为空"; errs=$((errs+1)); }
    local clean; clean=$(listen_portspec "$listen")
    [[ -n "$clean" && "$clean" =~ ^[0-9]+(-[0-9]+$)?$ ]] || { echo "listen 格式非法: $listen"; errs=$((errs+1)); }
    # 起止端口：必须 local（旧写法的 local 变量名是 sp_v/ep_v 的笔误，sp/ep 实际泄漏成全局）
    local sp ep
    sp="${clean%%-*}"; [[ "$clean" =~ - ]] && ep="${clean##*-}" || ep="$sp"
    sp="${sp:-0}"; ep="${ep:-0}"
    if [[ -n "$clean" ]]; then
        (( sp >= 1 && sp <= 65535 && ep >= 1 && ep <= 65535 && sp <= ep )) || { echo "listen 端口越界 (应为 1-65535 或 起点-终点): ${listen:0:60}"; errs=$((errs+1)); }
    fi

    # cert/key 可读且被服务用户 (hysteria) 可读；link 模式指向链外文件，检查必须跟随链接
    local cert key
    cert=$(node_get "$f" cert)
    key=$(awk '/^  key:/{print $2; exit}' "$f")
    [[ -f "$cert" ]] || { echo "证书不存在: $cert"; errs=$((errs+1)); }
    [[ -f "$key" ]] || { echo "私钥不存在: $key"; errs=$((errs+1)); }
    if ! hy2_svc_user_exists; then
        # 用户不存在时 sudo/setpriv 都会失败, 旧版会误报"私钥不可读"; 这里如实报根因
        echo "系统里没有 ${HY2_SERVICE_USER} 用户，无法确认证书可读性（hysteria 内核是否已安装？）"
        errs=$((errs+1))
    fi
    if [[ -f "$key" ]]; then
        hy2_can_read_as_svc "$key"; local krc=$?
        (( krc == 1 )) && { echo "私钥 ${HY2_SERVICE_USER} 用户不可读 (chown root:$(hy2_svc_group) $key && chmod 640 $key，或 setfacl -m u:${HY2_SERVICE_USER}:r-- $key)"; errs=$((errs+1)); }
    fi
    if [[ -f "$cert" ]]; then
        hy2_can_read_as_svc "$cert"; local crc=$?
        (( crc == 1 )) && { echo "证书 ${HY2_SERVICE_USER} 用户不可读 (chmod 644 $cert 或 setfacl -m u:${HY2_SERVICE_USER}:r-- $cert)"; errs=$((errs+1)); }
    fi

    # obfs
    local obfspw; obfspw=$(node_get "$f" obfs_pw)
    if grep -q "^obfs:" "$f" && [[ -z "$obfspw" ]]; then
        echo "obfs 块存在但密码字段缺失"; errs=$((errs+1))
    fi

    # ech keyPath 存在性
    local echp=$(awk '/^ech:/{f=1;next} f&&/^  keyPath:/{print $2; exit}' "$f")
    [[ -n "$echp" && ! -f "$echp" ]] && { echo "ech keyPath 文件不存在: $echp"; errs=$((errs+1)); }

    # 端口冲突 (排除本节点自己已监听的端口)
    if [[ -n "$clean" ]]; then
        local sp ep=""
        if [[ "$clean" =~ - ]]; then sp="${clean%%-*}"; ep="${clean##*-}"; else sp="$clean"; fi
        # ---- ①其它 hysteria 节点 yaml 的端口 (剥离自身 listen) ----
        local other_used="" clash=""
        while IFS= read -r ul; do
            # 旧写法 `sed 's/[": ]//g'` 对 "[::]:32112" 会得到 "[]32112"、对 "0.0.0.0:32171" 得到
            # "0.0.0.032171", 后面拿它做算术就会报 "syntax error: invalid arithmetic operator" → 统一用 listen_portspec
            local norm; norm=$(listen_portspec "${ul#listen:}")
            [[ -z "$norm" || "$norm" == "$clean" ]] && continue
            other_used+=" $norm "
        done < <(grep -h '^listen:' "${HY2_ETC}"/*.yaml 2>/dev/null)
        for up in $other_used; do
            local us="${up%%-*}" ue="${up##*-}"
            [[ "$us" =~ ^[0-9]+$ ]] || continue
            (( sp <= ue && ${ep:-$sp} >= us )) && { clash+=" hy节点$us"; }
        done
        # ---- ②非 hysteria 进程的 UDP 监听 (hysteria 的 ss 行含 users:(("hysteria" 排除) ----
        local hycount=0
        hycount=$(ss -ulHn 2>/dev/null | awk '{print $4}' | grep -oE '[0-9]+$' | sort -un | wc -l)
        local nu_hy=$(ss -ulHnp 2>/dev/null | grep -vF 'users:(("hysteria"' | awk '{print $4}' | grep -oE '[0-9]+$' | sort -un)
        for p in $nu_hy; do
            [[ "$p" =~ ^[0-9]+$ ]] && (( p >= sp && p <= ${ep:-$sp} )) && { clash+=" $p"; }
        done
        clash=$(echo "$clash" | tr -s ' ' | xargs)
        if [[ -n "$clash" ]]; then echo "端口与其它服务冲突: $clash"; errs=$((errs+1)); fi
    fi

    return $(( errs > 0 ? 1 : 0 ))
}

# 客户端 yaml 验证器 (结构 + ECH 版本 + 端口)
validate_client_cfg() {
    local f="$1" errs=0
    [[ -f "$f" ]] || { echo "客户端配置不存在: $f"; return 1; }
    local server auth sni ech obfspw
    server=$(awk '/^server:/{print $2; exit}' "$f")
    authp=$(sed -n 's/^auth: //p' "$f" | head -1)
    sni=$(awk '/^  sni:/{print $2; exit}' "$f")
    ech=$(awk '/^  ech:/{print $2; exit}' "$f")
    obfspw=$(awk '/salamander:/{f=1} f&&/^    password:/{print $2; exit}' "$f")

    [[ -z "$server" ]] && { echo "server 字段缺失"; errs=$((errs+1)); }
    [[ -z "$authp" ]] && { echo "auth 字段缺失"; errs=$((errs+1)); }
    [[ -z "$sni" && -z "$ech" ]] && { echo "sni 缺失(无 ECH 时必须显式给 sni)"; errs=$((errs+1)); }
    # ECH 版本
    if [[ -n "$ech" && -x "$CLIENT_BIN" ]]; then
        local ver=$($CLIENT_BIN version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
        local mg=${ver%%.*}
        local mid=$(echo "$ver" | cut -d. -f2)
        if (( mg < 2 || (mg == 2 && mid < 12) )); then
            echo "ECH 需要 hysteria >= 2.12.x, 当前: ${ver:-未检测到内核}"; errs=$((errs+1))
        fi
    fi
    return $(( errs > 0 ? 1 : 0 ))
}
# =====================================================================
# 客户端模块 (本机作 HY2 客户端, 适合 client-b)
# 目录: $INSTALL_DIR/client/{nodes,current.yaml} (默认 /root/catmi/hy2/client);
# 旧 /root/catmi/hy2_client 迁移后留软链兼容。内核: /usr/local/bin/hysteria
# systemd: hysteria-client.service (单元留 /etc/systemd/system, 使用 current.yaml)
# =====================================================================
CLIENT_DIR="${CLIENT_DIR:-$INSTALL_DIR/client}"

# 本机局域网 IP (默认监听用; 取默认路由出口地址, 失败回落 0.0.0.0)
detect_lan_ip() {
    # 只认 RFC1918 私网地址: 公网 VPS 上默认路由 src 是公网 IP, 拿它当默认
    # socks/http 监听 = 无认证开放代理暴露公网。无私网地址回落回环,
    # 用户要局域网分发可在代理设置里显式改 (默认值可改, 不写死)。
    local ip
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '/src/ {print $7; exit}')
    case "$ip" in
        10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) echo "$ip"; return ;;
    esac
    ip=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' | head -1)
    echo "${ip:-127.0.0.1}"
}
CLIENT_LAN_IP=$(detect_lan_ip)

CLIENT_NODE_DIR="${CLIENT_DIR}/nodes"
CLIENT_BIN="/usr/local/bin/hysteria"

ensure_client_dirs() {
    # 旧客户端目录迁移: 仅默认布局 (或显式 HY2_LEGACY_CLIENT) 时动真实旧路径,
    # 隔离测试的自定义 INSTALL_DIR/CLIENT_DIR 不碰 /root/catmi/hy2_client。
    local legacy="${HY2_LEGACY_CLIENT:-}"
    [[ -z "$legacy" && "$INSTALL_DIR" == "/root/catmi/hy2" ]] && legacy="/root/catmi/hy2_client"
    if [[ -n "$legacy" && "$legacy" != "$CLIENT_DIR" && -d "$legacy" && ! -L "$legacy" ]]; then
        mkdir -p "$CLIENT_DIR" 2>/dev/null
        if cp -a -n "$legacy/." "$CLIENT_DIR/" 2>/dev/null; then
            rm -rf "$legacy" && ln -s "$CLIENT_DIR" "$legacy" 2>/dev/null \
                && print_info "旧客户端目录已迁移: $legacy -> $CLIENT_DIR (旧路径软链兼容)"
        else
            print_warning "旧客户端目录迁移不完整: $legacy (保留原目录)"
        fi
    fi
    mkdir -p "$CLIENT_NODE_DIR"
    chmod 0700 "$CLIENT_DIR" "$CLIENT_NODE_DIR" 2>/dev/null; chmod g-s "$CLIENT_DIR" "$CLIENT_NODE_DIR" 2>/dev/null || true
}

hy_client_arch() {
    case "$(uname -m)" in
        x86_64) echo amd64 ;;
        aarch64|armv8) echo arm64 ;;
        *) echo "unknown-$(uname -m)"; return 1 ;;
    esac
}

# ---------- 内核 ----------
client_kernel_install() {
    local at; at=$(hy_client_arch) || { print_error "未知架构: $(uname -m)"; return 1; }
    if [[ -x "$CLIENT_BIN" ]]; then
        print_info "已安装内核: $($CLIENT_BIN version 2>/dev/null | grep -i '^Version' | head -1)"
    else
        print_warning "未检测到内核 ($CLIENT_BIN)"
    fi
    echo "  1) 从 GitHub 自动下载/更新 (官方 latest, linux-${at})"
    echo "  2) 手动指定内核路径 (如 scp from 服务器)"
    echo "  3) 检查当前内核版本"
    read -p "选择 (默认1): " ck
    case "${ck:-1}" in
        1)
            print_info "下载: https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-${at}.tar.gz"
            mkdir -p /tmp/hy2cli
            if curl -fL --connect-timeout 15 -o /tmp/hy2cli/hy2.tar.gz "https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-${at}.tar.gz" 2>&1; then
                tar -xzf /tmp/hy2cli/hy2.tar.gz -C /tmp/hy2cli
                mv /tmp/hy2cli/hysteria "$CLIENT_BIN" && chmod +x "$CLIENT_BIN"
                print_ok "安装完成."
                rm -rf /tmp/hy2cli
            else
                print_error "GitHub 直连失败 (本机可能无 github 出口). 请在服务器执行:"
                echo "  # 在服务器(x86_64/aarch64 对应)执行后 scp:"
                echo "  curl -L -o /tmp/stage.tar.gz https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-${at}.tar.gz"
                echo "  tar -zxf /tmp/stage.tar.gz -C /tmp && scp /tmp/hysteria root@<客户端IP>:/usr/local/bin/hysteria"
                echo "然后回本菜单选 2 手动指定路径"
            fi ;;
        2)
            read -p "已存在内核的绝对路径: " p
            if [[ -x "$p" ]]; then
                mv "$p" "$CLIENT_BIN" 2>/dev/null || cp "$p" "$CLIENT_BIN"
                chmod +x "$CLIENT_BIN"
                print_ok "内核已就位: $CLIENT_BIN -> $($CLIENT_BIN version | grep -i '^Version')"
            else
                print_error "文件不存在或不可执行: $p"
            fi ;;
    esac
}

# ---------- hysteria2:// URI 解析 -> 节点 yaml ----------
realms_parse_link() {
    local link="$1"
    python3 - "$link" <<'PY'
import sys, urllib.parse
link = sys.argv[1].strip()
# realms://token@host/realm-name?auth=...&insecure=1&pin=...
body = link.split("://", 1)[1]
# split auth? realms link has token@host, no auth in userinfo (auth is query param)
if "@" in body.split("?",1)[0]:
    userinfo, rest = body.split("@", 1)
    token = userinfo
else:
    token = ""
    rest = body
hostpart, _, query = rest.partition("?")
hostpart = hostpart.rstrip("/")  # hysteria2://auth@host:port/?query 形态
if "/" in hostpart:
    host, realm_name = hostpart.split("/", 1)
else:
    host, realm_name = hostpart, ""
# parse query
q = {}
for kv in query.split("&"):
    if "=" in kv:
        k, v = kv.split("=", 1)
        q[k] = urllib.parse.unquote(v)
auth = q.get("auth", "")
insecure = q.get("insecure", "1")
pin = q.get("pin", "")
sni = q.get("sni", host)
if not host or not realm_name:
    print("链接解析失败: 缺少 host 或 realm-name", file=sys.stderr); sys.exit(1)
lines = []
lines.append(f"server: realm://{token}@{host}/{realm_name}")
lines.append(f"auth: {auth}")
lines.append("")
lines.append("tls:")
lines.append(f"  sni: {sni}")
lines.append(f"  insecure: {'true' if insecure in ('1','true') else 'false'}")
if pin:
    pinctr = ':'.join(pin[i:i+2] for i in range(0, len(pin), 2))
    lines.append(f"  pinSHA256: {pinctr.upper()}")
lines.append("")
lines.append("socks5:")
lines.append("  listen: 127.0.0.1:1080")
print("
".join(lines))
PY
}

client_parse_uri() {
    local uri="$1"
    python3 - "$uri" "$CLIENT_DIR" <<'PYEOF'
import sys, urllib.parse, json, base64, os
uri = sys.argv[1].strip()
outdir = sys.argv[2]
# 手动分拆: auth(base64 含 / + =) 与 host:port?query 分离; base64 不含 @,所以首个 @ 之后必是 host
uri = uri.split("#", 1)[0]          # 去掉 #fragment 标签
body = uri.split("://", 1)[1]
auth_part, rest = body.split("@", 1)
hostpart, _, query = rest.partition("?")
hostpart = hostpart.rstrip("/")  # hysteria2://auth@host:port/?query 形态
# IPv6 literal minors [addr]:port
if hostpart.startswith("["):
    _addr, _, _rest = hostpart[1:].partition("]")
    host = _addr
    port_s = _rest[1:] if _rest.startswith(":") else ""
elif ":" in hostpart:
    host, port_s = hostpart.rsplit(":", 1)
else:
    host, port_s = hostpart, ""
port = int(port_s) if port_s.isdigit() else 443
auth = urllib.parse.unquote(auth_part)
# 手动解析: 不用 parse_qsl (会把 base64 的 + 当空格), unquote 不做 + 转空格
q = {}
for _kv in query.split("&"):
    if "=" in _kv:
        _k, _v = _kv.split("=", 1)
        q[_k] = urllib.parse.unquote(_v)
get = lambda k, d="": q.get(k, d)
mport = get("mport")
sni = get("sni", host)
insecure = get("insecure", "0")
pin = get("pin", "")
ech = get("ech", "")
obfs = get("obfs", "none")
obfspw = get("obfs-password", "")
if not auth or not host:
    print("链接解析失败: 缺认证或主机", file=sys.stderr); sys.exit(1)
# server 地址
import re as _re
server = f"{host}:{port}"
if mport:
    if not _re.fullmatch(r"\d+(?:-\d+)?", mport):
        print(f"链接解析失败: mport 格式非法 '{mport}' (应为 数字 或 数字-数字, 如 45200-45300)", file=sys.stderr); sys.exit(1)
    server = f"{host}:{mport}"
lines = []
lines.append(f"server: {server}")
lines.append(f"auth: {auth}")
lines.append("")
lines.append("tls:")
lines.append(f"  sni: {sni}")
lines.append(f"  insecure: {'true' if insecure in ('1','true') else 'false'}")
if pin:
    # hex -> colon-separated form per doc
    pinctr = ':'.join(pin[i:i+2] for i in range(0, len(pin), 2))
    lines.append(f"  pinSHA256: {pinctr.upper()}")
if ech:
    lines.append(f"  ech: {ech}")
lines.append("")
if obfs != "none" and obfspw:
    lines.append(f"obfs:\n  type: {obfs}\n  {obfs}:\n    password: {obfspw}")
# hopInterval: 若 mport 是 range
if get("mport"):
    lines.append("")
    lines.append("transport:\n  udp:\n    hopInterval: 30s")
# 带宽 (服务端分享链接有值可直接用; 支持单方向 Brutal)
up = get("upmbps"); down = get("downmbps")
bw_lines = []
if up:
    bw_lines.append(f"  up: {up} mbps")
if down:
    bw_lines.append(f"  down: {down} mbps")
if bw_lines:
    lines.append("")
    lines.append("bandwidth:\n" + "\n".join(bw_lines))
print("\n".join(lines), file=os.sys.stdout)
PYEOF
}

# 从分享 URL 拉取全部 hysteria2:// URI (一行一个, 兼容 base64 订阅体)
fetch_share_uris() {  # $1=url
    python3 - "$1" <<'PYEOF'
import base64, re, sys, urllib.request
url = sys.argv[1]
req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
try:
    body = urllib.request.urlopen(req, timeout=20).read().decode("utf-8", "replace")
except Exception as e:
    print(f"拉取分享链接失败: {e}", file=sys.stderr); sys.exit(1)
uris = re.findall(r"hysteria2://[^\s\"'<>]+", body)
if not uris:
    try:
        dec = base64.b64decode(body.strip() + "===").decode("utf-8", "replace")
        uris = re.findall(r"hysteria2://[^\s\"'<>]+", dec)
    except Exception:
        pass
if not uris:
    print("分享内容里没有 hysteria2:// 节点", file=sys.stderr); sys.exit(1)
print("\n".join(uris))
PYEOF
}

# 批量导入分享 URL 里的全部节点; 名称取 URI #片段, 重名加后缀
client_batch_import_url() {
    ensure_client_dirs
    printf "粘贴分享 URL (https://.../share/...): "
    read -r url
    [[ "$url" == http://* || "$url" == https://* ]] || { print_error "✗ 不是 http(s) 分享 URL"; return 1; }
    client_listen_validate "${CLIENT_LAN_IP}:26542" && client_listen_validate "${CLIENT_LAN_IP}:26543" \
        || { print_error "本地代理监听地址不合法: ${CLIENT_LAN_IP}:26542 (未导入任何节点)"; return 1; }
    local uris; uris=$(fetch_share_uris "$url") || return 1
    local ok=0 fail=0 first="" uri frag name base i gen
    while IFS= read -r uri; do
        [[ -n "$uri" ]] || continue
        frag="${uri##*#}"; [[ "$frag" == "$uri" ]] && frag=""
        frag=$(printf '%s' "$frag" | python3 -c 'import sys,urllib.parse;print(urllib.parse.unquote(sys.stdin.read()))')
        base=$(sanitize_node_name "${frag:-hy2-$((ok+fail+1))}")
        [[ "$base" == "__illegal__" || -z "$base" ]] && base="hy2-$((ok+fail+1))"
        name="$base"; i=2
        while [[ -f "${CLIENT_NODE_DIR}/${name}.yaml" ]]; do name="${base}-${i}"; i=$((i+1)); done
        gen=$(client_parse_uri "${uri%%#*}") || { fail=$((fail+1)); print_error "✗ 解析失败跳过: ${base}"; continue; }
        cat > "${CLIENT_NODE_DIR}/${name}.yaml" <<EOF
# [${name}] (分享 URL 批量导入, "$(date +"%F %T")")
${gen}
socks5:
  listen: ${CLIENT_LAN_IP}:26542
http:
  listen: ${CLIENT_LAN_IP}:26543
EOF
        ok=$((ok+1)); [[ -z "$first" ]] && first="$name"
        print_ok "节点 $name 已导入"
    done <<< "$uris"
    print_info "批量导入完成: 成功 $ok, 失败 $fail"
    [[ $ok -gt 0 ]] || return 1
    if [[ ! -f "${CLIENT_DIR}/current.yaml" && -n "$first" ]]; then
        cp "${CLIENT_NODE_DIR}/${first}.yaml" "${CLIENT_DIR}/current.yaml"
        client_ensure_unit
        systemctl enable hysteria-client.service >/dev/null 2>&1 || true
        systemctl restart hysteria-client.service >/dev/null 2>&1 || true
        if systemctl is-active --quiet hysteria-client.service; then
            print_ok "✓ 当前节点已设为 $first, 客户端已启动"
        else
            print_warning "当前节点已设为 $first, 客户端未启动, 请到『客户端→启动』手动启动"
        fi
    fi
}

# >>> CLIENT_LISTEN_VALIDATE_BEGIN
# 客户端 socks5/http listen 校验: host:port / [ipv6]:port / :port, 端口 1-65535。
# 与 src/warp.py validate_listen_addr 同一套规则 (改一处改两处)。
# 写前校验: 输错不落盘, 不等切换节点重启才暴露坏 listen。
client_listen_validate() {  # $1=地址 -> 0 合法 / 1 非法
    local s="${1:-}" host port
    [[ -n "$s" ]] || return 1
    case "$s" in *[[:space:]]*|*://*|*/*) return 1 ;; esac
    if [[ "$s" == \[* ]]; then
        [[ "$s" =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]+)$ ]] || return 1
        host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"
        case "$host" in *:*) ;; *) return 1 ;; esac
    else
        [[ "$s" =~ ^([^:]*):([0-9]+)$ ]] || return 1
        host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"
        if [[ -n "$host" && ! "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; then
            return 1
        fi
    fi
    (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
    return 0
}
# <<< CLIENT_LISTEN_VALIDATE_END

# 带校验读一个 listen: 空回车=默认; 输错明确提示重输 (最多 3 次), EOF/超次返回 1 不落盘
client_read_listen() {  # $1=提示 $2=默认值 $3=结果变量名
    local _prompt="$1" _def="$2" _v="" _try
    local -n _out="$3"
    for _try in 1 2 3; do
        if ! read -p "$_prompt" _v; then
            echo "" >&2
            print_error "输入被中断, 已取消导入 (未写入任何配置)"
            return 1
        fi
        _v="${_v:-$_def}"
        if client_listen_validate "$_v"; then
            _out="$_v"
            return 0
        fi
        print_error "监听地址不合法: '$_v' (要 host:port, 如 127.0.0.1:1080 / [::1]:1080, 端口 1-65535; 直接回车用默认 $_def)"
    done
    print_error "监听地址连续输错, 已取消导入 (未写入任何配置)"
    return 1
}

# 代理设置专用读 listen: 纯端口自动补默认 host; 输错重输最多3次, EOF取消不落盘
client_read_proxy_listen() {  # $1=提示 $2=默认值 $3=默认host $4=结果变量名
    local _prompt="$1" _def="$2" _host="$3" _v="" _try
    local -n _out="$4"
    for _try in 1 2 3; do
        if ! read -p "$_prompt" _v; then
            echo "" >&2; print_error "输入被中断, 已取消代理设置 (未写入任何配置)"; return 1
        fi
        _v="${_v:-$_def}"
        [[ "$_v" == *:* ]] || _v="${_host}:${_v}"
        if client_listen_validate "$_v"; then _out="$_v"; return 0; fi
        print_error "监听地址不合法: '$_v' (填 host:port 或纯端口, 端口 1-65535; 直接回车用默认 $_def)"
    done
    print_error "监听地址连续输错, 已取消代理设置 (未写入任何配置)"; return 1
}

# 校验节点文件 socks5/http listen (切换/导入共用): 坏值返回1并报错, 不落盘
client_node_listen_check() {  # $1=yaml文件
    local _lk _lv
    while read -r _lk _lv; do
        [[ -n "$_lv" ]] || continue
        if ! client_listen_validate "$_lv"; then
            print_error "节点 $_lk listen 不合法: '$_lv' (要 host:port, 端口 1-65535)"
            return 1
        fi
    done < <(awk '/^socks5:/{s="socks5"} /^http:/{s="http"} /^[A-Za-z]/{if($0!~/^(socks5|http):/)s=""} s&&/^[ \t]+listen:/{print s, $2}' "$1")
    return 0
}

# 从 URI 或 yaml 导入节点到客户端
client_node_import_menu() {
    ensure_client_dirs
    echo "节点导入:"
    echo "  1) 粘贴 hysteria2:// 分享链接"
    echo "  2) 导入已有的 yaml 文件 (服务器导出的 client.yaml 或自己写)"
    echo "  3) 粘贴 realms:// Realms P2P 链接"
    echo "  4) 粘贴分享 URL 批量导入全部节点"
    read -p "选择 (默认1): " im
    if [[ "${im:-1}" == "4" ]]; then client_batch_import_url; return $?; fi
    local name
    printf "节点名称 (标识用): "
    read -r name
    name=$(sanitize_node_name "${name:-n$(date +%H%M%S)}")
    if [[ "$name" == "__illegal__" || -z "$name" ]]; then
        print_error "✗ 节点名称无效: 不能是 config / hysteria / server, 也不能为空"
        return 1
    fi
    local fp="${CLIENT_NODE_DIR}/${name}.yaml"
    if [[ ! -d "$fp" ]]; then :; fi
    case "${im:-1}" in
        1)
            printf "粘贴链接: "
            read -r uri
            [[ "$uri" == hysteria2://* || "$uri" == *hysteria2://* ]] || { print_error "✗ 不是 hysteria2 链接 —— 复制时可能丢了开头, 正确样例: hysteria2://密码@1.2.3.4:36712?insecure=1&sni=..."; return 1; }
            uri=$(echo "$uri" | grep -oE "hysteria2://[^#]+" | head -1)
            local gen
            gen=$(client_parse_uri "$uri") || return 1
            # 本地代理监听 (默认自动跳过被占端口)
            local d_s5="${CLIENT_LAN_IP}:26542" d_hp="${CLIENT_LAN_IP}:26543"
            cc_addr_free "$d_s5" || { d_s5=$(cc_find_free "$d_s5"); print_info "默认 socks5 10808 被占用, 已自动调节为空闲端口 $d_s5"; }
            cc_addr_free "$d_hp" || { d_hp=$(cc_find_free "$d_hp"); print_info "默认 http 8080 被占用, 已自动调节为空闲端口 $d_hp"; }
            echo ""
            echo "---- 本地代理监听 (socks5 / http) ----"
            local s5="" hp=""
            client_read_listen "socks5 监听 (默认 $d_s5, 直接回车即用): " "$d_s5" s5 || return 1
            client_read_listen "http   监听 (默认 $d_hp, 直接回车即用): " "$d_hp" hp || return 1
            if [[ "$s5" == "$hp" ]]; then
                print_error "socks5 与 http 监听不能相同: $s5 (未写入任何配置)"
                return 1
            fi
            echo "本地代理: socks5=$s5  http=$hp"
            echo "------------------------------------"
            [[ "$s5" == 0.0.0.0:* || "$s5" == :* || "$hp" == 0.0.0.0:* || "$hp" == :* ]] && \
                print_warning "监听 0.0.0.0 = 本机全接口暴露, 请自行确认!"
            # —— 高级客户端流量设置 (bandwidth/congestion/Chrome Parrot), 空回车=保持链接默认 (parrot on) ——
            local atvb=""
            printf "进阶: 拥塞/带宽/ChromeParrot? (默认: 否, y/N): " >&2
            if ! read -r adv || [[ "$adv" == "" ]]; then adv=""; fi
            adv=$(clean_input2 "$adv")
            case "$adv" in y|Y)
                ask_cli_traffic || return 1
                echo "" >&2
                echo "  Chrome 握手伪装 (Chrome Parrot; 默认开, 让 QUIC 握手包看起来像 Google Chrome):" >&2
                echo "  1) 启用 (默认)  2) 停用" >&2
                printf "  选择 (默认1): " >&2
                read -r adv || adv=""
                case "$(clean_input2 "$adv")" in 2) CHROME_PARROT_ON=false;; *) CHROME_PARROT_ON=true;; esac
                atvb=$'\n'"$(cli_traffic_block)"
                ;;
            esac
            cat > "${CLIENT_NODE_DIR}/${name}.yaml" <<EOF
# [${name}] (来自 hysteria2 链接导入, "$(date +"%F %T")")
${gen}${atvb}
socks5:
  listen: ${s5:-${CLIENT_LAN_IP}:26542}
http:
  listen: ${hp:-${CLIENT_LAN_IP}:26543}
EOF
            if [[ -n "$atvb" ]]; then
                python3 - "${CLIENT_NODE_DIR}/${name}.yaml" <<'PYEOF'
import re,sys
path=sys.argv[1]
t=open(path).read()
import re
t=re.sub(r"\nbandwidth:\n(?:[ \t].*\n)+","",t,count=1) if t.count("bandwidth:")>1 else t
open(path,"w").write(t)
PYEOF
                sed -i "/^bandwidth:/{x;/./d;}" /dev/null 2>/dev/null
                python3 - "${CLIENT_NODE_DIR}/${name}.yaml" <<'PYEOF'
import re,sys
path=sys.argv[1]
t=open(path).read()
t=t.replace("\n\n\n","\n\n")
open(path,"w").write(t)
PYEOF
            fi
            print_ok "节点 $name 已导入 -> ${CLIENT_NODE_DIR}/${name}.yaml"
            # 若本机还没有"当前节点", 引导一步到位: 询问是否立刻切换到这个节点
            if [[ ! -f "${CLIENT_DIR}/current.yaml" ]]; then
                printf "本机还没有在用的节点, 是否把 %s 设为当前节点并重启客户端? (Y/n): " "$name"
                read -r sc || sc=""
                case "$(echo "${sc:-y}" | xargs | tr 'A-Z' 'a-z')" in
                    n|no) print_info "已保留; 之后请在『节点管理→3.切换当前节点』自行切换" ;;
                    *)
                        cp "${CLIENT_NODE_DIR}/${name}.yaml" "${CLIENT_DIR}/current.yaml"
                        client_ensure_unit
                        systemctl enable hysteria-client.service >/dev/null 2>&1 || true
                        systemctl restart hysteria-client.service
                        if systemctl is-active --quiet hysteria-client.service; then
                            print_ok "✓ 当前节点已设为 $name, 客户端已重启"
                        else
                            print_error "✗ 客户端重启失败; 请先在『5.诊断→1.健康检查』里看原因"
                        fi
                        ;;
                esac
            fi
            ;;
        2)
            read -p "yaml 文件路径: " yp
            [[ -f "$yp" ]] || { print_error "文件不存在: $yp"; return 1; }
            client_node_listen_check "$yp" || { print_error "未导入, 先改好 yaml 再来"; return 1; }
            cp "$yp" "${CLIENT_NODE_DIR}/${name}.yaml"
            print_ok "节点 $name 已从文件导入";;
        3)
            printf "粘贴 realms:// 链接: "; read -r rlink
            rlink=$(echo "$rlink" | tr -d '[:space:]')
            [[ "$rlink" == realms://* ]] || { print_error "✗ 不是 realms:// 链接"; return 1; }
            local rgen
            rgen=$(realms_parse_link "$rlink") || return 1
            cat > "${CLIENT_NODE_DIR}/${name}.yaml" <<EOF
# [${name}] (Realms P2P 导入, "$(date +"%F %T")")
${rgen}
socks5:
  listen: 127.0.0.1:1080
EOF
            print_ok "节点 $name 已从 Realms 链接导入 -> ${CLIENT_NODE_DIR}/${name}.yaml" ;;
    esac
}

# ---- 当前节点 拥塞/带宽/Chrome Parrot 调整 (就地编辑 current.yaml 与对应 nodes/<名>.yaml) ----
cc_traffic_tune() {
    [[ -f "${CLIENT_DIR}/current.yaml" ]] || { print_error "尚未设置当前节点 (菜单 4)"; return 1; }
    echo "当前节点流量设置摘要:"
    grep -E "^\s*(bandwidth|  up:|  down:|congestion|  type:|  (bbr)?[Pp]rofile:|disableChromeParrot|quic:)" "${CLIENT_DIR}/current.yaml" 2>/dev/null | head -10
    local cur="${CLIENT_DIR}/current.yaml"
    local matched=""
    if [[ -f "$cur" ]]; then
        local ch y cf
        ch=$(md5sum "$cur" 2>/dev/null | awk '{print $1}')
        for cf in "${CLIENT_DIR}"/nodes/*.yaml; do
            [[ -f "$cf" ]] || break
            y=$(md5sum "$cf" 2>/dev/null | awk '{print $1}')
            [[ "$y" == "$ch" ]] && { NODE_MATCH="$cf"; break; }
            NODE_MATCH=""
        done
    fi
    ask_cli_traffic || return 1
    echo "" >&2
    echo "  Chrome 握手伪装 (Chrome Parrot; 默认开):" >&2
    echo "  1) 启用 (默认)  2) 停用" >&2
    printf "  选择 (默认1): " >&2
    read -r adj || adj=""
    case "$(clean_input2 "$adj")" in 2) CHROME_PARROT_ON=false;; *) CHROME_PARROT_ON=true;; esac
    # python 就地替换: 删除旧 bandwidth/congestion/quic 顶层块, 追加新块
    python3 - "${cur}" "$(cli_traffic_block)" <<'PYEOF'
import re,sys
path=sys.argv[1]; add=sys.argv[2] if len(sys.argv)>2 else ""
t=open(path).read()
# remove old top-level blocks
t=re.sub(r"\nbandwidth:\n(?:[ \t].*\n)+","",t)
t=re.sub(r"\ncongestion:\n(?:[ \t].*\n)+","",t)
t=re.sub(r"\nquic:\n(?:[ \t].*\n)+","",t)
t=t.rstrip("\n")
if add:
    if add.startswith("\n"): pass
    else: add="\n"+add
    t=t+add.replace("\n\n","\n",1)+"\n"
t=re.sub(r"\n{3,}","\n\n",t)
open(path,"w").write(t)
PYEOF
    # 同步 nodes/<名>.yaml (若 current 与某节点文件一致)
    if [[ -n "${NODE_MATCH:-}" ]]; then
        cp "$cur" "$NODE_MATCH"
        print_info "已同步到节点文件: $NODE_MATCH"
    fi
    print_ok "流量设置已写入 current.yaml (重启客户端后生效)"
}

client_node_pick() {
    ensure_client_dirs
    local y f c num
    local -a CL=()
    shopt -s nullglob
    CL=()
    for y in "${CLIENT_NODE_DIR}"/*.yaml; do
        CL+=("$(basename "$y" .yaml)")
    done
    shopt -u nullglob
    ((${#CL[@]} == 0)) && { print_warning "暂无节点, 请先导入 (菜单 3)" >&2; return 1; }
    local i=1
    echo "节点列表" >&2
    echo "----------------------" >&2
    for f in "${CL[@]}"; do
        num=$(printf "%02d" "$i")
        local srv
        srv=$(awk '/^server:/{print $2; exit}' "${CLIENT_NODE_DIR}/${f}.yaml")
        echo -e "  ${GREEN}${num})${PLAIN} $(printf '%-16s' "$f") ${BLUE}${srv}${PLAIN}" >&2
        ((i++))
    done
    printf "选择节点 (1-%d): " "${#CL[@]}" >&2
    if ! read -r c; then
        print_error "输入流被中断, 已安全退出" >&2; return 1
    fi
    if [[ "$c" =~ ^[0-9]+$ ]] && (( c>=1 && c<=${#CL[@]} )); then
        echo "${CL[$((c-1))]}"
        return 0
    fi
    print_error "无效的选项" >&2; return 1
}

# systemd unit
client_ensure_unit() {
    local unit_dir="${HY2_UNIT_DIR:-/etc/systemd/system}"
    mkdir -p "$unit_dir" 2>/dev/null
    cat > "$unit_dir/hysteria-client.service" <<EOF
[Unit]
Description=Hysteria 2 Client (managed by hy2-panel)
After=network.target

[Service]
Type=simple
ExecStart=${CLIENT_BIN} client -c ${CLIENT_DIR}/current.yaml
Restart=on-failure
RestartSec=3
WorkingDirectory=${CLIENT_DIR}

[Install]
WantedBy=multi-user.target
EOF
    [[ "$unit_dir" == "/etc/systemd/system" ]] && command -v systemctl >/dev/null 2>&1 \
        && systemctl daemon-reload
    return 0
}

client_start() {
    if ! validate_client_cfg "$CLIENT_DIR/current.yaml"; then
        print_error "客户端配置验证失败, 已阻止启动 (见上方错误)"
        return 1
    fi
    client_ensure_unit
    systemctl enable --now hysteria-client.service; sleep 2
    systemctl is-active hysteria-client.service
}
client_stop()     { systemctl stop hysteria-client.service; }
client_restart()  { client_ensure_unit; systemctl restart hysteria-client.service; }
client_status()   { systemctl status hysteria-client.service --no-pager | head -12; }

# 客户端节点列表 (nodes/*.yaml)
client_node_list() {
    ensure_client_dirs
    local i=1 f name num
    echo "节点列表"
    echo "----------------------"
    local has=0
    for f in "${CLIENT_NODE_DIR}"/*.yaml; do
        [[ -f "$f" ]] || { echo "  (空 — 还没有任何节点)"; return; }
        name="${f##*/}"; name="${name%.yaml}"
        num=$(printf "%02d" "$i")
        local srv bwup bwdn obfs sni
        srv=$(awk '/^server:/{print $2; exit}' "$f")
        bwup=$(awk '/^bandwidth:/{f=1;next} f&&/^  up:/{print $2; exit}' "$f")
        bwdn=$(awk '/^bandwidth:/{f=1;next} f&&/^  down:/{print $2; exit}' "$f")
        obfs=$(awk '/^obfs:/{f=1;next} f&&/^  type:/{print $2; exit}' "$f")
        sni=$(awk '/^tls:/{f=1;next} f&&/^  sni:/{print $2; exit}' "$f")
        local obs="无"
        [[ "$obfs" == "salamander" ]] && obs="Salamander"
        printf "  ${GREEN}%s${PLAIN}) %-16s ${BLUE}%-26s${PLAIN} 上/下: ${YELLOW}%-9s${PLAIN} 混淆: ${CYAN}%-9s${PLAIN} 伪装: %s\n" \
            "$num" "$name" "${srv:-?}" "${bwup:-自动}/${bwdn:-自动}" "$obs" "${sni:-?}"
        has=1; ((i++))
    done
    [[ -f "${CLIENT_DIR}/current.yaml" ]] && {
        local cur
        cur=$(awk '/^server:/{print $2; exit}' "${CLIENT_DIR}/current.yaml")
        echo "  当前节点出口 : ${cur:-?}"
    }
}

client_logs()     { journalctl -u hysteria-client.service -n 40 --no-pager ${1:+-f} ; }

# 健康检查 (进程/监听/真实出站: HTTP/HTTPS/UDP/IPv4/IPv6, 出口 IP 一致性验证)
client_health() {
    echo "${GREEN}----------- 客户端健康检查 (真实出站) -----------${PLAIN}"
    local ok=0 fail=0 item cur="${CLIENT_DIR}/current.yaml"
    # 1 进程
    if systemctl is-active --quiet hysteria-client.service; then ok=$((ok+1)); echo "PASS  客户端进程 hysteria-client.service 运行中"; else fail=$((fail+1)); echo "FAIL  客户端进程未运行"; fi
    # 2 本地端口 listening: 精确匹配 ss 第4列 (端口子串会假阳, e.g. 1080 匹配 10808)
    local ports=$(awk '/^socks5:|^http:/{f=1} f&&/^  listen:/{print $2}' "${cur}" 2>/dev/null | sort -u)
    local p hostp
    for p in $ports; do
        # 精确等值比较: grep -Fx (避免 1080 匹配 10808 的子串假 PASS)
        if ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qx "^${p}$"; then ok=$((ok+1)); echo "PASS  本地代理监听 $p"; else fail=$((fail+1)); echo "FAIL  本地代理未监听 $p"; fi
    done
    # 3 真实出站: 隧道断但本机可直连时, 端口探活会假 PASS → 以"隧道出口 IP 一致性"为准
    local sp hp
    sp=$(awk '/^socks5:/{f=1} f&&/^  listen:/{print $2; exit}' "${cur}" 2>/dev/null)
    hp=$(awk '/^http:/{f=1}  f&&/^  listen:/{print $2; exit}' "${cur}" 2>/dev/null)
    [[ -n "$sp" ]] || sp="${CLIENT_LAN_IP}:26542"
    [[ -n "$hp" ]] || hp="${CLIENT_LAN_IP}:26543"
    local s5="socks5h://${sp}" eip1 eip2 direct
    eip1=$(curl -4 -sx "$s5" --max-time 12 https://api.ipify.org 2>/dev/null)
    if [[ -n "$eip1" && "$eip1" != 127.* ]]; then ok=$((ok+1)); echo "PASS  SOCKS5 → HTTPS 出站 (出口 IPv4: $eip1)"; else fail=$((fail+1)); echo "FAIL  SOCKS5 → HTTPS 出站失败"; fi
    eip2=$(curl -4 -sx "http://${hp}" --max-time 12 https://api.ipify.org 2>/dev/null)
    if [[ -n "$eip2" && "$eip2" == "$eip1" ]]; then ok=$((ok+1)); echo "PASS  HTTP CONNECT 出站 (出口与 SOCKS5 一致: $eip2)"; else fail=$((fail+1)); echo "FAIL  HTTP CONNECT 出站失败或出口不一致 ($eip2 vs $eip1)"; fi
    direct=$(curl -4 -s --max-time 8 http://api.ipify.org 2>/dev/null)
    if [[ -z "$eip1" ]]; then
        : # 出站失败已在上一行计数
    elif [[ -z "$direct" ]]; then
        ok=$((ok+1)); echo "SKIP+PASS  本机无直连参照, 以出口连通判定"
    elif [[ "$eip1" != "$direct" ]]; then
        ok=$((ok+1)); echo "PASS  出口不等于本机直连出口 (验证流量确实走隧道)"
    else
        fail=$((fail+1)); echo "FAIL  隧道出口与本机直连出口相同, 疑似未走隧道"
    fi
    # 4 IPv6 出站
    # AAAA-only 域名 (api6.ipify.org) 强制远端走 IPv6; curl -6 会错误作用于本地到(v4字面量)代理的连接 → 必假失败
    local v6; v6=$(curl -sx "$s5" --max-time 12 https://api6.ipify.org 2>/dev/null)
    local v4x; v4x=$(curl -4 -sx "$s5" --max-time 12 https://api.ipify.org 2>/dev/null)
    if [[ -n "$v6" && "$v6" == *:* ]]; then ok=$((ok+1)); echo "PASS  隧道 IPv6 出站 ($v6)"; else fail=$((fail+1)); echo "FAIL/无  隧道 IPv6 出站不可用 (INFO: ${v6:-无返回})"; fi
    # 5 UDP 出站 (SOCKS5 UDP ASSOCIATE → DNS 1.1.1.1)
    local udpc
    udpc=$(python3 - "$sp" <<'PYEOF' 2>/dev/null
import socket, struct, sys
PROXY=sys.argv[1]
ph,_,pp=PROXY.partition(":")
try:
    s=socket.create_connection((ph,int(pp)),8); s.sendall(b"\x05\x01\x00")
    r=s.recv(2)
    if r[:2]!=b"\x05\x00": raise SystemExit(0)
    s.sendall(b"\x05\x03\x00\x01"+b"\x00"*4+struct.pack("!H",0))
    resp=s.recv(256)
    if resp[1]!=0: raise SystemExit(0)
    u=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); u.settimeout(5)
    qname=b"".join(bytes([len(w)])+w for w in b"example.com".split(b"."))+b"\x00"
    dnsq=b"\xab\xcd\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00"+qname+b"\x00\x00\x01\x00\x01"
    hdr=b"\x00\x00\x00\x01"+socket.inet_aton("1.1.1.1")+struct.pack("!H",53)
    u.sendto(hdr+dnsq,(socket.inet_ntoa(resp[4:8]),struct.unpack("!H",resp[8:10])[0]))
    data,_=u.recvfrom(512)
    print("UDP-DNS OK %d bytes qid=%s" % (len(data), data[10:12].hex()))
except SystemExit: pass
except Exception: pass
PYEOF
)
    if [[ "$udpc" == "UDP-DNS OK "* ]]; then ok=$((ok+1)); echo "PASS  SOCKS5 UDP 出站 ($udpc)"; else fail=$((fail+1)); echo "FAIL  SOCKS5 UDP 出站失败 (DNS 探测超时)"; fi
    echo "失败数: $fail, 通过数: $ok"
    echo "出口 IP 快照: IPv4=$eip1 IPv6=$v6  (时间: $(date +"%F %T"))"
}

# 修改本地代理监听 (socks5/http 地址+端口; 0.0.0.0 = LAN 暴露, 警告)
client_ports_edit() {
    [[ -f "$CLIENT_DIR/current.yaml" ]] || { print_error "尚未设置当前节点 (菜单 4)"; return 1; }
    local cur_s5 cur_hp
    cur_s5=$(awk '/^socks5:/{f=1} f&&/^  listen:/{print $2; exit}' "$CLIENT_DIR/current.yaml")
    cur_hp=$(awk '/^http:/{f=1} f&&/^  listen:/{print $2; exit}' "$CLIENT_DIR/current.yaml")
    print_info "当前: socks5=${cur_s5:-未设置}  http=${cur_hp:-未设置}"
    local lanip=$(hostname -I 2>/dev/null | awk '{print $1}')
    local def_host="${lanip:-127.0.0.1}" def_s5 def_hp s5="" hp=""
    def_s5="$cur_s5"; client_listen_validate "$def_s5" || def_s5="${def_host}:26542"
    def_hp="$cur_hp"; client_listen_validate "$def_hp" || def_hp="${def_host}:26543"
    client_read_proxy_listen "socks5 监听 [host:port 或纯端口, 默认: ${def_s5}]: " "$def_s5" "$def_host" s5 || return 1
    client_read_proxy_listen "http   监听 [host:port 或纯端口, 默认: ${def_hp}]: " "$def_hp" "$def_host" hp || return 1
    if [[ "$s5" == "$hp" ]]; then
        print_error "socks5 与 http 监听不能相同: $s5 (未写入任何配置)"; return 1
    fi
    # 占用预检 (排除 hysteria 自身; 若已占用给候选空闲端口)
    if ! cc_addr_free "$s5"; then
        local alt=$(cc_find_free "$s5")
        print_warning "socks5 $s5 已被其他进程占用"
        read -p "改用候选空闲端口 ${alt:-无} 吗? (y/N): " sw
        [[ "$(clean_input2 "${sw:-n}")" =~ ^[Yy] && -n "$alt" ]] && s5="$alt"
    fi
    if ! cc_addr_free "$hp"; then
        local alt2=$(cc_find_free "$hp")
        print_warning "http $hp 已被其他进程占用"
        read -p "改用候选空闲端口 ${alt2:-无} 吗? (y/N): " sw2
        [[ "$(clean_input2 "${sw2:-n}")" =~ ^[Yy] && -n "$alt2" ]] && hp="$alt2"
    fi
    if [[ "$s5" == 0.0.0.0:* || "$hp" == 0.0.0.0:* ]]; then
        print_warning "!!! 监听 0.0.0.0 = 代理暴露给整个局域网/公网, 无认证将成为开放代理, 请确认!"
        read -p "确认继续? (y/N): " cc
        [[ "$(clean_input2 "${cc:-n}")" =~ ^[Yy] ]] || { print_error "已取消"; return 1; }
    fi
    # ★ 写 + 重启 + 复核**只有一份实现**（kctl `client lan` 走同一个 core）：
    #   以前这里自己 awk 写一遍、自己 restart 一遍 —— kctl 若也要写就只能复制第二份，
    #   两份必然漂移（"PCC 说改了、ss 里还是老地址"就是这么来的）。
    local allow_lan=0
    [[ "$s5" == 0.0.0.0:* || "$hp" == 0.0.0.0:* ]] && allow_lan=1   # 上面已经让用户确认过
    client_lan_menu_apply "$s5" both "$allow_lan" "$hp" || return 1
    echo
    echo "mihomo/Clash 出站片段 (在其他设备的 mihomo 中, 指向本机):"
    show_proxy_snippet
    client_write_lan_mihomo >/dev/null 2>&1 && print_info "已写入文件: ${CLIENT_DIR}/out/mihomo-lan-hy2.yaml"
}

# =====================================================================
# 客户端「局域网监听」(socks5 / http 的 listen) —— 唯一实现
#
#   为什么有这一段：client-b 上 HY2 客户端原来只听 127.0.0.1（socks5 26542 / http 26543），
#   局域网里的手机/电视连不上。PCC 的「开放到局域网」按钮因此只能"给出命令"
#   （操作日志里 client.lan.open 返回 ok，界面却是黄色告警）——那是**假成功**。
#   这里把"改 listen"收敛成一份实现：
#     · 面板 2 客户端 → 3 代理设置      → client_ports_edit()
#     · kctl `client lan --listen ...`  → 机器入口 __client_lan_set → client_lan_apply_core()
#   两者共用 client_ports_write_core() 写文件、client_lan_parse() 校验、
#   _node_ctl_wait_state() 判活（与 server node start / relay apply **同一口径**）。
#
#   三态（与 server upgrade / node start 同一套；PCC 只按 code 上色，前端不重算）：
#     OK               写入了 + hysteria-client 稳定 active + ss 里真能看到新地址
#     ROLLED_BACK      任一步失败 → 恢复写前备份 → 重启 → 复核 active 通过
#     ROLLBACK_FAILED  回滚后仍不 active（data.manual_commands 给可直接粘贴的命令）
#   另外两种"没到重启就失败"的诚实终态（都算失败、都保证用户配置没被改坏）：
#     PREFLIGHT 阶段失败（参数/占用/未安装）→ 一个字节都没写
#     VALIDATION_FAILED → 写完了但 validate_client_cfg 不过 → 立刻恢复备份（服务没重启）
#                        （code 仍写 ROLLED_BACK + data.failed_step=validate，PCC 只按 code 上色）
# =====================================================================
CLIENT_UNIT="${CLIENT_UNIT:-hysteria-client.service}"
CLIENT_LAN_BAK_DIR="${CLIENT_LAN_BAK_DIR:-/tmp/hy2-client-lan-bak}"
CLIENT_LAN_VERIFY_URL="${CLIENT_LAN_VERIFY_URL:-https://api.ipify.org}"
# 监听地址出现的等待上限（秒）。**为什么要等**：hysteria 客户端的 socks5/http 监听
# 是**握手成功之后**才 bind 的（真机实测 client-b: 17:02:05 重启 → 17:02:30 才出现
# "SOCKS5 server listening"，中间 25s 都在连服务端）。只看 is-active 会立刻"成功"，
# 然后 ss 里什么都没有 —— 那正是"PCC 说改了、ss 还是老地址"的另一半真相。
CLIENT_LAN_SS_WAIT_SECS="${CLIENT_LAN_SS_WAIT_SECS:-30}"

# 读当前监听（socks5 / http 的 listen 值）—— 只认**段内**的 listen，不跨段误读
client_lan_read() {  # $1=socks5|http [$2=配置文件] → 打印 listen 值（没有则空）
    local proto="${1:-socks5}" f="${2:-$CLIENT_DIR/current.yaml}"
    [[ -f "$f" ]] || return 1
    awk -v p="$proto" '
        /^[^[:space:]#]/ { inb = ($0 ~ ("^" p ":")); next }
        inb && /^[[:space:]]+listen:/ { print $2; exit }
    ' "$f"
}

# 写配置（**唯一写实现**）：只改 socks5/http 段里的 listen，其它一个字节都不动。
#   $1=文件 $2=socks5 新值(空=不改) $3=http 新值(空=不改)
#   段不存在时补一个（只补被要求的那一段）；段在但没有 listen 行时插到段首。
#   返回 0 = 已写或内容本来相同（CLIENT_LAN_CHANGED=true/false）；1 = 失败（CLIENT_LAN_WRITE_ERR）
client_ports_write_core() {
    local f="$1" s5="${2:-}" hp="${3:-}" tmpf
    CLIENT_LAN_WRITE_ERR=""; CLIENT_LAN_CHANGED="false"
    [[ -n "$f" && -f "$f" ]] || { CLIENT_LAN_WRITE_ERR="客户端配置不存在: ${f:-（空）}"; return 1; }
    if [[ -z "$s5" && -z "$hp" ]]; then
        CLIENT_LAN_WRITE_ERR="没有要改的监听（socks5/http 都给空）"; return 1
    fi
    tmpf="${f}.new.$$"
    awk -v s5="$s5" -v hp="$hp" '
        function flush_missing() {
            if (b == 1 && s5 != "" && !got1) { print "  listen: " s5; got1 = 1 }
            if (b == 2 && hp != "" && !got2) { print "  listen: " hp; got2 = 1 }
        }
        /^[^[:space:]#]/ {                     # 顶格行 = 新的顶层段
            flush_missing(); b = 0
            if ($0 ~ /^socks5:/) { b = 1; print; next }
            if ($0 ~ /^http:/)   { b = 2; print; next }
            print; next
        }
        {
            if (b == 1 && /^[[:space:]]+listen:/) {
                if (s5 != "") { print "  listen: " s5; got1 = 1 } else print
                next
            }
            if (b == 2 && /^[[:space:]]+listen:/) {
                if (hp != "") { print "  listen: " hp; got2 = 1 } else print
                next
            }
            print
        }
        END { flush_missing() }
    ' "$f" > "$tmpf" 2>/dev/null || {
        CLIENT_LAN_WRITE_ERR="改写 $f 失败（awk 退出码 $?）"; rm -f "$tmpf" 2>/dev/null; return 1; }
    # 段整个不存在 → 补一段（只补被要求的那段）
    if [[ -n "$s5" ]] && ! grep -qE '^socks5:' "$tmpf"; then
        printf 'socks5:\n  listen: %s\n' "$s5" >> "$tmpf"
    fi
    if [[ -n "$hp" ]] && ! grep -qE '^http:' "$tmpf"; then
        printf 'http:\n  listen: %s\n' "$hp" >> "$tmpf"
    fi
    if cmp -s "$f" "$tmpf" 2>/dev/null; then
        rm -f "$tmpf" 2>/dev/null
        CLIENT_LAN_WRITE_ERR=""; CLIENT_LAN_CHANGED="false"; return 0
    fi
    # 保留原文件权限（current.yaml 直接喂给内核，权限别漂）
    chmod --reference="$f" "$tmpf" 2>/dev/null || chmod 644 "$tmpf" 2>/dev/null
    mv -f -- "$tmpf" "$f" 2>/dev/null || {
        CLIENT_LAN_WRITE_ERR="写回 $f 失败"; rm -f "$tmpf" 2>/dev/null; return 1; }
    CLIENT_LAN_WRITE_ERR=""; CLIENT_LAN_CHANGED="true"; return 0
}

# 备份 current.yaml（写前必做；备份失败一律拒绝写）
client_lan_backup() {  # $1=配置文件 [$2=备份目录] → 0 成功(CLIENT_LAN_BAK=备份路径) / 1 失败
    local f="$1" dir="${2:-$CLIENT_LAN_BAK_DIR}" b
    CLIENT_LAN_BAK=""
    mkdir -p -- "$dir" 2>/dev/null || { CLIENT_LAN_WRITE_ERR="建备份目录 $dir 失败"; return 1; }
    b="${dir}/current.yaml-$(date +%Y%m%d-%H%M%S)-$$.yaml"
    cp -p -- "$f" "$b" 2>/dev/null || { CLIENT_LAN_WRITE_ERR="备份 $f 到 $b 失败"; return 1; }
    CLIENT_LAN_BAK="$b"; return 0
}

# 本机网卡上的 IPv4（只读；用来判断"这个局域网 IP 是不是真在本机"）
client_lan_local_ips() {
    ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1
}

# 本机第一个局域网 IPv4（给 wildcard 监听拼 LAN URL 用；没有则空）
client_lan_first_lan_ip() {
    client_lan_local_ips | awk '
        /^127\./ { next }
        /^169\.254\./ { next }
        /^(10\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)/ { print; exit }
        /^172\.(1[6-9]|2[0-9]|3[01])\./ { print; exit }
    ' | head -n 1
}

# 校验 listen 值：0 合法（CLIENT_LAN_HOST/PORT/SCOPE 落定）；1 非法（CLIENT_LAN_ERR 放原因）
#   合法集合（客户端监听只有这几种有意义）：
#     127.0.0.1:port / localhost:port   仅本机（= 收回局域网开放）
#     0.0.0.0:port                      wildcard（必须显式 --allow-lan 才写）
#     局域网私有 IP:port                10/8、172.16/12、192.168/16、100.64/10
#     本机网卡上的 IP:port              任意已配置在本机网卡上的 IPv4
#   一律拒绝：公网 IP 字面量（客户端监听公网地址只可能是配错了）、IPv6、域名、区间端口
client_lan_parse() {  # $1=listen 值
    local v="${1:-}" host port scope
    CLIENT_LAN_HOST=""; CLIENT_LAN_PORT=""; CLIENT_LAN_SCOPE=""; CLIENT_LAN_ERR=""
    if [[ -z "$v" ]]; then
        CLIENT_LAN_ERR="缺少监听地址（形如 192.0.2.20:26542 或 127.0.0.1:26542）"; return 1
    fi
    if [[ "$v" == \[* ]]; then
        CLIENT_LAN_ERR="只接受 IPv4 字面量（IPv6 监听请用面板手工改 current.yaml）: '$v'"; return 1
    fi
    if [[ "$v" != *:* ]]; then
        CLIENT_LAN_ERR="监听地址必须带端口: '$v'（例: 192.0.2.20:26542）"; return 1
    fi
    if [[ "$v" == *:*:* ]]; then
        CLIENT_LAN_ERR="监听地址格式非法（IPv4 只能有一个冒号）: '$v'"; return 1
    fi
    host="${v%%:*}"; port="${v##*:}"
    [[ -n "$host" ]] || { CLIENT_LAN_ERR="监听地址缺主机部分: '$v'"; return 1; }
    if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
        CLIENT_LAN_ERR="端口非法: '$port'（必须是 1-65535 的数字，不支持区间）"; return 1
    fi
    port=$((10#$port))
    if [[ "$host" == "localhost" ]]; then
        host="127.0.0.1"
    fi
    if [[ "$host" != "0.0.0.0" && ! "$host" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        CLIENT_LAN_ERR="只接受 IPv4 字面量或 localhost: '$host'"; return 1
    fi
    if [[ "$host" != "0.0.0.0" ]]; then
        local o1 o2 o3 o4 bad=0 p
        IFS=. read -r o1 o2 o3 o4 <<< "$host"
        for p in "$o1" "$o2" "$o3" "$o4"; do (( 10#$p >= 0 && 10#$p <= 255 )) || bad=1; done
        (( bad == 0 )) || { CLIENT_LAN_ERR="IPv4 地址非法: '$host'"; return 1; }
    fi
    case "$host" in
        0.0.0.0)   scope="wildcard" ;;
        127.*)     scope="loopback" ;;
        *)
            local priv=0
            if [[ "$host" == 10.* || "$host" == 192.168.* ]] \
               || [[ "$host" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] \
               || [[ "$host" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then
                priv=1
            fi
            if client_lan_local_ips | grep -qxF "$host"; then
                scope="lan"
            elif (( priv )); then
                scope="lan"          # 私有段但不在本机网卡：允许写，交给内核 bind 判定真伪
            else
                CLIENT_LAN_ERR="拒绝监听公网地址 '$host'：客户端只该监听 127.0.0.1 / 0.0.0.0 / 局域网私有 IP"; return 1
            fi ;;
    esac
    CLIENT_LAN_HOST="$host"; CLIENT_LAN_PORT="$port"; CLIENT_LAN_SCOPE="$scope"
    return 0
}

# 端口是否被**别的**进程占用（排除 hysteria 自己：这次改的就是它自己的端口）
#   $1=host $2=port → 0 冲突（CLIENT_LAN_CONFLICT 放占用者描述）/ 1 空闲
client_lan_port_conflict() {
    local host="$1" port="$2" line
    CLIENT_LAN_CONFLICT=""
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    # 同一端口号上：别的进程监听在同一地址、或监听 wildcard，都会让本次 bind 失败
    line=$(ss -tlnHp 2>/dev/null | awk -v p=":${port}" '
        { addr = $4 }
        addr !~ (p "$") { next }
        $0 ~ /users:\(\("hysteria/ { next }
        { print; exit }
    ')
    if [[ -n "$line" ]]; then
        CLIENT_LAN_CONFLICT=$(printf '%s' "$line" | sed -E 's/^[[:space:]]+//' | cut -c1-160)
        return 0
    fi
    return 1
}

# ss 复核：$1=host $2=port → 0 该地址真的在监听
client_lan_ss_has() {
    local host="$1" port="$2"
    [[ -n "$port" ]] || return 1
    ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qxE "(${host}:${port}|0\.0\.0\.0:${port}|\*:${port}|\[::\]:${port})"
}

# ss 里该端口上所有监听地址（复核失败时给人看）
client_lan_ss_all() {  # $1=port
    ss -tlnH 2>/dev/null | awk -v p=":$1" '$4 ~ (p "$") {print $4}' | sort -u | tr '\n' ' '
}

# 等新增的监听地址**真的出现**（见 CLIENT_LAN_SS_WAIT_SECS 的注释：客户端要先握手成功才 bind）
#   $1..=host:port 列表 → 0 全部在听 / 1 超时或单元掉线（CLIENT_LAN_WAIT_WHY 放原因）
client_lan_wait_listen() {
    local want=("$@") deadline a miss
    CLIENT_LAN_WAIT_WHY=""
    deadline=$(( $(_node_ctl_now_ms) + CLIENT_LAN_SS_WAIT_SECS * 1000 ))
    while :; do
        miss=""
        for a in ${want[@]+"${want[@]}"}; do
            [[ -z "$a" ]] && continue
            client_lan_ss_has "${a%%:*}" "${a##*:}" || miss="$miss $a"
        done
        [[ -z "$miss" ]] && return 0
        local st; st="$(_shunt_unit_state "$CLIENT_UNIT")"
        if [[ "$st" != "active" && "$st" != "activating" ]]; then
            CLIENT_LAN_WAIT_WHY="单元状态变成 $st（等待监听时）"
            return 1
        fi
        if (( $(_node_ctl_now_ms) >= deadline )); then
            CLIENT_LAN_WAIT_WHY="等了 ${CLIENT_LAN_SS_WAIT_SECS}s 仍没有监听:${miss}（单元 $st）。客户端是**握手成功之后**才 bind 的: 连不上服务端时 socks5/http 不会出现（这是内核行为, 不是配置没写进去）"
            return 1
        fi
        sleep 0.5
    done
}

# 本机 curl 验证（可选）：走 socks5 真发一次请求，拿出口 IP。失败**不算**本次操作失败。
#   $1=连接用 host（0.0.0.0 → 127.0.0.1）$2=port
#   → 0 拿到 CLIENT_LAN_EXIT_IP；1 失败（原因放 CLIENT_LAN_VERIFY_ERR）
client_lan_curl_verify() {
    local host="$1" port="$2" out rc
    CLIENT_LAN_EXIT_IP=""; CLIENT_LAN_VERIFY_ERR=""
    command -v curl >/dev/null 2>&1 || { CLIENT_LAN_VERIFY_ERR="本机没有 curl，跳过出站验证"; return 1; }
    [[ "$host" == "0.0.0.0" ]] && host="127.0.0.1"
    out=$(timeout 18 curl -s --max-time 12 --socks5 "${host}:${port}" "$CLIENT_LAN_VERIFY_URL" 2>&1); rc=$?
    if (( rc == 0 )) && [[ "$out" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        CLIENT_LAN_EXIT_IP="$out"; return 0
    fi
    CLIENT_LAN_VERIFY_ERR="curl --socks5 ${host}:${port} 没拿到出口 IP（rc=$rc）: $(printf '%s' "$out" | tr -d '\r\n' | cut -c1-120)"
    return 1
}

# 结果 → 一行 JSON（kctl 机器入口直接用；交互封装只取字段打印）
_client_lan_render() {
    local conf="$CLIENT_DIR/current.yaml" unit="$CLIENT_UNIT"
    local now_s5 now_hp active enabled lan_ip
    now_s5="$(client_lan_read socks5 "$conf" 2>/dev/null)"
    now_hp="$(client_lan_read http "$conf" 2>/dev/null)"
    active="$(_shunt_unit_state "$unit")"
    enabled="$(systemctl is-enabled "$unit" 2>/dev/null | head -n 1 | tr -d '\r\n')"
    lan_ip="$(client_lan_first_lan_ip)"
    CLIENT_LAN_JSON=$(python3 - "$conf" "${CLIENT_LAN_CODE:-}" "${CLIENT_LAN_MSG:-}" \
        "${CLIENT_LAN_OK:-}" "${CLIENT_LAN_CHANGED:-false}" "${CLIENT_LAN_BAK:-}" \
        "${CLIENT_LAN_FAILED_BAK:-}" "$now_s5" "$now_hp" "$active" "${enabled:-unknown}" \
        "$unit" "${CLIENT_LAN_RESTARTED:-}" "${CLIENT_LAN_FINAL:-}" \
        "${CLIENT_LAN_ROLLED_BACK:-}" "${CLIENT_LAN_ROLLBACK_VERIFIED:-}" \
        "${CLIENT_LAN_KERNEL_ERROR:-}" "${CLIENT_LAN_LOG_TAIL:-}" "${CLIENT_LAN_WARN:-}" \
        "${CLIENT_LAN_MANUAL:-}" "${CLIENT_LAN_STEP:-}" "${CLIENT_LAN_HOST:-}" \
        "${CLIENT_LAN_PORT:-}" "${CLIENT_LAN_SCOPE:-}" "$lan_ip" <<'PY'
import json, sys
(a_conf, a_code, a_msg, a_ok, a_changed, a_bak, a_badbak, a_s5, a_hp, a_active,
 a_enabled, a_unit, a_restarted, a_final, a_rolled, a_rb_verified, a_kerr, a_tail,
 a_warn, a_manual, a_step, a_host, a_port, a_scope, a_lan_ip) = sys.argv[1:26]

def scope_of(v):
    if not v or ":" not in v:
        return "unknown"
    h = v.rsplit(":", 1)[0]
    if h in ("127.0.0.1", "localhost"):
        return "loopback"
    if h in ("0.0.0.0", "::", "*"):
        return "wildcard"
    return "lan"

s5_scope, hp_scope = scope_of(a_s5), scope_of(a_hp)
urls = []
for scheme, listen, scope in (("socks5", a_s5, s5_scope), ("http", a_hp, hp_scope)):
    if not listen:
        continue
    host, _, port = listen.rpartition(":")
    if scope == "lan":
        urls.append("%s://%s:%s" % (scheme, host, port))
    elif scope == "wildcard" and a_lan_ip:
        urls.append("%s://%s:%s" % (scheme, a_lan_ip, port))
urls = sorted(set(urls))
lan_open = any(s in ("lan", "wildcard") for s in (s5_scope, hp_scope))
data = {
    "conf": a_conf, "unit": a_unit,
    "listen": {"socks5": a_s5, "http": a_hp},
    "scope": {"socks5": s5_scope, "http": hp_scope},
    "lan_open": lan_open,
    "lan_urls": urls,
    "lan_ip": a_lan_ip,
    "service": {"active": a_active, "enabled": a_enabled},
    "changed": a_changed == "true",
    "restarted": a_restarted == "true",
    "final_state": a_final,
    "backup": a_bak,
    "failed_config_backup": a_badbak,
    "rolled_back": a_rolled == "true",
    "rollback_verified": a_rb_verified == "true",
    "failed_step": a_step,
    "kernel_error": a_kerr,
    "log_tail": a_tail,
    "warning": a_warn,
    "manual_commands": [c for c in a_manual.split("; ") if c],
}
if a_host and a_port:
    data["requested"] = {"host": a_host, "port": int(a_port), "scope": a_scope}
code = a_code or ("OK" if a_ok == "true" else "INTERNAL")
# ★ 扁平输出（与 _node_ctl_render 同一形状）: ok/code/message + 业务字段，不套 data 层。
#   kctl 机器入口把它当 data 再包一层外层信封；PCC 读的是这一层。
doc = {"ok": a_ok == "true", "code": code, "message": a_msg}
doc.update(data)
print(json.dumps(doc, ensure_ascii=False))
PY
)
}

# ---- 状态机: kctl `client lan` / 面板交互共用的唯一写入口 ----
#   $1=listen  $2=proto(socks5|http|both)  $3=allow_lan(0|1)  $4=verify(0|1)
#   $5=http 专用监听（可选；面板交互里 socks5/http 想各写各的端口时才给）
#   返回码: 0 OK / 1 失败(含 ROLLED_BACK/ROLLBACK_FAILED) / 2 参数 / 4 未装客户端 /
#           5 端口冲突 / 7 缺 systemctl
#   输出全局: CLIENT_LAN_JSON（一行 JSON）与 CLIENT_LAN_* 各字段
client_lan_apply_core() {
    local listen="${1:-}" proto="${2:-both}" allow_lan="${3:-0}" do_verify="${4:-1}"
    local http_override="${5:-}"
    CLIENT_LAN_JSON=""; CLIENT_LAN_OK=""; CLIENT_LAN_CODE=""; CLIENT_LAN_MSG=""
    CLIENT_LAN_WARN=""; CLIENT_LAN_MANUAL=""
    CLIENT_LAN_BAK=""; CLIENT_LAN_FAILED_BAK=""; CLIENT_LAN_CHANGED="false"
    CLIENT_LAN_RESTARTED=""; CLIENT_LAN_FINAL=""; CLIENT_LAN_ROLLED_BACK=""
    CLIENT_LAN_ROLLBACK_VERIFIED=""; CLIENT_LAN_FAIL_STATE=""; CLIENT_LAN_STEP=""
    CLIENT_LAN_KERNEL_ERROR=""; CLIENT_LAN_LOG_TAIL=""
    CLIENT_LAN_HOST=""; CLIENT_LAN_PORT=""; CLIENT_LAN_SCOPE=""
    local conf="$CLIENT_DIR/current.yaml" unit="$CLIENT_UNIT"
    local cur_s5 cur_hp tgt_s5 tgt_hp hp_port out rc

    # ---- 0) 参数 ----
    case "$proto" in
        socks5|http|both) ;;
        *) CLIENT_LAN_CODE="INVALID_ARGUMENT"; CLIENT_LAN_STEP="preflight"
           CLIENT_LAN_MSG="--proto 非法: '$proto'（只支持 socks5|http|both）"
           _client_lan_render; return 2 ;;
    esac
    if ! client_lan_parse "$listen"; then
        CLIENT_LAN_CODE="INVALID_ARGUMENT"; CLIENT_LAN_STEP="preflight"
        CLIENT_LAN_MSG="$CLIENT_LAN_ERR"
        _client_lan_render; return 2
    fi
    local new_host="$CLIENT_LAN_HOST" new_port="$CLIENT_LAN_PORT" scope="$CLIENT_LAN_SCOPE"
    if [[ "$scope" == "wildcard" && "$allow_lan" != "1" ]]; then
        CLIENT_LAN_CODE="INVALID_ARGUMENT"; CLIENT_LAN_STEP="preflight"
        CLIENT_LAN_MSG="监听 0.0.0.0 会把代理暴露给整个局域网（无认证就是开放代理）: 必须显式加 --allow-lan 才写配置；本次一个字节都没改"
        _client_lan_render; return 2
    fi
    if [[ "$scope" == "wildcard" ]]; then
        CLIENT_LAN_WARN="监听 0.0.0.0 = 代理暴露到整个局域网（无认证即为开放代理）：勿在不可信网络（公共 WiFi / 云主机公网网卡）使用；不用时改回 127.0.0.1"
    fi

    # ---- 1) 客户端装了吗（未安装 → 4，与 kctl 的 NOT_FOUND 同码） ----
    if [[ ! -f "$conf" ]]; then
        CLIENT_LAN_CODE="NOT_INSTALLED"; CLIENT_LAN_STEP="preflight"
        CLIENT_LAN_MSG="本机没有 HY2 客户端配置（$conf 不存在）: 先在面板 2 客户端里装内核 / 导入节点"
        _client_lan_render; return 4
    fi
    if [[ ! -x "$CLIENT_BIN" ]]; then
        CLIENT_LAN_CODE="NOT_INSTALLED"; CLIENT_LAN_STEP="preflight"
        CLIENT_LAN_MSG="本机没有 HY2 客户端内核（$CLIENT_BIN 不存在或不可执行）: 先在面板 2 客户端里装内核"
        _client_lan_render; return 4
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        CLIENT_LAN_CODE="MISSING_DEPENDENCY"; CLIENT_LAN_STEP="preflight"
        CLIENT_LAN_MSG="systemctl 不存在: 无法重启/验证 $unit（配置未改）"
        _client_lan_render; return 7
    fi

    # ---- 2) 目标监听（proto=both 时 http 只换 host、保留自己的端口） ----
    cur_s5="$(client_lan_read socks5 "$conf")"
    cur_hp="$(client_lan_read http "$conf")"
    tgt_s5="$cur_s5"; tgt_hp="$cur_hp"
    case "$proto" in
        socks5) tgt_s5="${new_host}:${new_port}" ;;
        http)   tgt_hp="${new_host}:${new_port}" ;;
        both)
            tgt_s5="${new_host}:${new_port}"
            if [[ -n "$http_override" ]]; then
                tgt_hp="$http_override"          # 面板交互: 两个监听各写各的（已由菜单规范化过）
            else
                hp_port="${cur_hp##*:}"
                if [[ ! "$hp_port" =~ ^[0-9]{1,5}$ ]] || (( 10#$hp_port < 1 || 10#$hp_port > 65535 )); then
                    hp_port=$(( new_port + 1 ))
                fi
                (( 10#$hp_port == 10#$new_port )) && hp_port=$(( new_port + 1 ))
                tgt_hp="${new_host}:${hp_port}"
            fi
            ;;
    esac

    # ---- 3) 幂等: 两个监听都没变 → 不写、不重启 ----
    if [[ "$tgt_s5" == "$cur_s5" && "$tgt_hp" == "$cur_hp" ]]; then
        CLIENT_LAN_OK="true"; CLIENT_LAN_CODE="OK"; CLIENT_LAN_CHANGED="false"
        CLIENT_LAN_FINAL="$(_shunt_unit_state "$unit")"; CLIENT_LAN_RESTARTED="false"
        CLIENT_LAN_STEP="noop"
        CLIENT_LAN_MSG="socks5/http 监听已经是 ${tgt_s5:-（无）} / ${tgt_hp:-（无）}: 未做任何改动、未重启"
        _client_lan_render; return 0
    fi

    # ---- 4) 端口占用预检（排除 hysteria 自己）—— 冲突 exit 5，一个字节都不写 ----
    local -a _tgts=()
    [[ "$proto" == "socks5" || "$proto" == "both" ]] && _tgts+=("$tgt_s5")
    [[ "$proto" == "http"   || "$proto" == "both" ]] && _tgts+=("$tgt_hp")
    local chk seen=" "
    for chk in ${_tgts[@]+"${_tgts[@]}"}; do
        [[ -z "$chk" ]] && continue
        [[ "$seen" == *" $chk "* ]] && continue
        seen="$seen$chk "
        if client_lan_port_conflict "${chk%%:*}" "${chk##*:}"; then
            CLIENT_LAN_CODE="CONFLICT"; CLIENT_LAN_STEP="preflight"
            CLIENT_LAN_MSG="端口 ${chk##*:} 已被别的进程占用（${CLIENT_LAN_CONFLICT}）: 换个端口，或在面板 2→3 让它自动挑空闲端口；配置未改、服务未重启"
            _client_lan_render; return 5
        fi
    done

    # ---- 5) 备份（写前必做；失败就拒绝写） ----
    CLIENT_LAN_STEP="backup"
    if ! client_lan_backup "$conf"; then
        CLIENT_LAN_CODE="BACKUP_FAILED"
        CLIENT_LAN_MSG="${CLIENT_LAN_WRITE_ERR:-备份 current.yaml 失败}（配置没有改动, 服务没有重启）"
        _client_lan_render; return 1
    fi

    # ---- 6) 写 ----
    CLIENT_LAN_STEP="write"
    if ! client_ports_write_core "$conf" "$tgt_s5" "$tgt_hp"; then
        cp -p -- "$CLIENT_LAN_BAK" "$conf" 2>/dev/null
        CLIENT_LAN_CODE="INTERNAL"
        CLIENT_LAN_MSG="${CLIENT_LAN_WRITE_ERR:-写 ${conf} 失败}；已尝试用备份 ${CLIENT_LAN_BAK} 恢复；服务没有重启"
        _client_lan_render; return 1
    fi

    # ---- 7) 校验（客户端有校验就必须过；不过 → 立刻恢复备份，不重启） ----
    CLIENT_LAN_STEP="validate"
    local verr=""
    if declare -F validate_client_cfg >/dev/null 2>&1; then
        if ! verr=$(validate_client_cfg "$conf" 2>&1); then
            cp -p -- "$CLIENT_LAN_BAK" "$conf" 2>/dev/null
            CLIENT_LAN_CODE="ROLLED_BACK"; CLIENT_LAN_OK=""
            CLIENT_LAN_ROLLED_BACK="true"; CLIENT_LAN_ROLLBACK_VERIFIED="true"
            CLIENT_LAN_RESTARTED="false"
            CLIENT_LAN_FINAL="$(_shunt_unit_state "$unit")"
            CLIENT_LAN_MSG="写完后客户端配置校验没过，已用写前备份恢复（${CLIENT_LAN_BAK}），$unit 没有重启。校验原文: ${verr:-无}"
            CLIENT_LAN_MANUAL="cp ${CLIENT_LAN_BAK} ${conf} && systemctl restart ${unit}"
            _client_lan_render; return 1
        fi
    fi

    # ---- 8) 重启 + 轮询 active（成功判据只看 is-active，不看 systemctl 返回码） ----
    CLIENT_LAN_STEP="restart"
    out=$(timeout "$NODE_CTL_TIMEOUT" systemctl restart "$unit" 2>&1); rc=$?
    if _node_ctl_wait_state "$unit" active "$NODE_CTL_WAIT_SECS"; then
        CLIENT_LAN_FINAL="${NODE_CTL_STATE:-active}"
        # ---- 9) ss 复核: 监听地址真的出现了才算成功 ----
        #   注意: is-active 立刻就是 active，但 socks5/http 要**握手成功之后**才 bind
        #   （真机 25s），所以这里必须等，不能"看到 active 就宣布成功"。
        CLIENT_LAN_STEP="verify_listen"
        if client_lan_wait_listen "$tgt_s5" "$tgt_hp"; then
            CLIENT_LAN_RESTARTED="true"; CLIENT_LAN_OK="true"; CLIENT_LAN_CODE="OK"
            local vnote=""
            if [[ "$do_verify" == "1" && ( "$proto" == "socks5" || "$proto" == "both" ) ]]; then
                CLIENT_LAN_STEP="verify_egress"
                if client_lan_curl_verify "$new_host" "$new_port"; then
                    vnote="；本机 curl --socks5 ${new_host}:${new_port} 出口 IP=${CLIENT_LAN_EXIT_IP}"
                else
                    vnote="；本机出站验证没成功（不影响监听已生效）: ${CLIENT_LAN_VERIFY_ERR}"
                fi
            fi
            CLIENT_LAN_MSG="已写入并确认生效: socks5=${tgt_s5:-（无）} http=${tgt_hp:-（无）} ($unit=${CLIENT_LAN_FINAL})${vnote}"
            if [[ -n "$CLIENT_LAN_WARN" ]]; then
                CLIENT_LAN_MSG="$CLIENT_LAN_MSG。⚠ ${CLIENT_LAN_WARN}"
            fi
            _client_lan_render; return 0
        fi
        out="${out}"$'\n'"${CLIENT_LAN_WAIT_WHY:-ss 里没有本次要的监听地址}（实际: $(client_lan_ss_all "$new_port")）"
    fi

    # ---- 10) 失败 → 恢复备份 → 重启 → 复核（三态后两态） ----
    CLIENT_LAN_STEP="rollback"
    CLIENT_LAN_LOG_TAIL="$(_shunt_journal_tail "$unit")"
    [[ -n "$CLIENT_LAN_LOG_TAIL" ]] || CLIENT_LAN_LOG_TAIL=$(printf '%s\n' "$out" | tail -n 20)
    CLIENT_LAN_KERNEL_ERROR="$(_shunt_fatal_text "$CLIENT_LAN_LOG_TAIL")"
    CLIENT_LAN_FAIL_STATE="$(_shunt_unit_state "$unit")"
    local fail_msg="写入 socks5=${tgt_s5:-（无）} http=${tgt_hp:-（无）} 后没确认成功"
    fail_msg="$fail_msg (最后状态: ${CLIENT_LAN_FAIL_STATE}; 期望: $unit active 且 ss 里有新地址)"
    (( rc != 0 )) && [[ -n "$out" ]] && fail_msg="$fail_msg; systemctl restart: $(printf '%s\n' "$out" | tail -n 1)"
    [[ -n "$CLIENT_LAN_KERNEL_ERROR" ]] && fail_msg="$fail_msg。内核原文: ${CLIENT_LAN_KERNEL_ERROR}"

    # 坏配置留证据（回滚也不丢）
    mkdir -p -- "$CLIENT_LAN_BAK_DIR" 2>/dev/null
    local badcfg="${CLIENT_LAN_BAK_DIR}/current.yaml-failed-$(date +%Y%m%d-%H%M%S)-$$.yaml"
    cp -p -- "$conf" "$badcfg" 2>/dev/null && CLIENT_LAN_FAILED_BAK="$badcfg"

    if ! cp -p -- "$CLIENT_LAN_BAK" "$conf" 2>/dev/null; then
        CLIENT_LAN_CODE="ROLLBACK_FAILED"; CLIENT_LAN_ROLLED_BACK="true"
        CLIENT_LAN_ROLLBACK_VERIFIED="false"; CLIENT_LAN_FINAL="$CLIENT_LAN_FAIL_STATE"
        CLIENT_LAN_MSG="$fail_msg; 回滚失败: 无法把备份写回 $conf。备份: ${CLIENT_LAN_BAK}"
        CLIENT_LAN_MANUAL="cp ${CLIENT_LAN_BAK} ${conf}; systemctl restart ${unit}"
        _client_lan_render; return 1
    fi
    out=$(timeout "$NODE_CTL_TIMEOUT" systemctl restart "$unit" 2>&1); rc=$?
    if _node_ctl_wait_state "$unit" active "$NODE_CTL_WAIT_SECS"; then
        CLIENT_LAN_CODE="ROLLED_BACK"; CLIENT_LAN_ROLLED_BACK="true"
        CLIENT_LAN_ROLLBACK_VERIFIED="true"; CLIENT_LAN_RESTARTED="true"
        CLIENT_LAN_FINAL="${NODE_CTL_STATE:-active}"
        CLIENT_LAN_MSG="$fail_msg; 已用写前备份回滚并确认 $unit active（${CLIENT_LAN_BAK}）"
        CLIENT_LAN_MANUAL="cp ${CLIENT_LAN_BAK} ${conf}; systemctl restart ${unit}"
        _client_lan_render; return 1
    fi
    CLIENT_LAN_CODE="ROLLBACK_FAILED"; CLIENT_LAN_ROLLED_BACK="true"
    CLIENT_LAN_ROLLBACK_VERIFIED="false"
    CLIENT_LAN_FINAL="$(_shunt_unit_state "$unit")"
    CLIENT_LAN_MSG="$fail_msg; 回滚到 ${CLIENT_LAN_BAK} 后 ${unit} 仍未 active (最后状态: ${CLIENT_LAN_FINAL})"
    CLIENT_LAN_MANUAL="cp ${CLIENT_LAN_BAK} ${conf}; systemctl restart ${unit}; journalctl -u ${unit} -n 50"
    _client_lan_render; return 1
}

# ---- 只读视图（kctl `client lan show` 的唯一实现；非 root 也能跑，不写任何文件） ----
client_lan_show_core() {
    local conf="$CLIENT_DIR/current.yaml" unit="$CLIENT_UNIT"
    local installed="false" bin="false" active enabled s5 hp lan_ip
    [[ -f "$conf" ]] && installed="true"
    [[ -x "$CLIENT_BIN" ]] && bin="true"
    s5="$(client_lan_read socks5 "$conf" 2>/dev/null)"
    hp="$(client_lan_read http "$conf" 2>/dev/null)"
    active="$(_shunt_unit_state "$unit")"
    enabled="$(systemctl is-enabled "$unit" 2>/dev/null | head -n 1 | tr -d '\r\n')"
    lan_ip="$(client_lan_first_lan_ip)"
    CLIENT_LAN_JSON=$(python3 - "$conf" "$unit" "$installed" "$bin" "$s5" "$hp" \
        "$active" "${enabled:-unknown}" "$lan_ip" "$(client_lan_local_ips | tr '\n' ' ')" "$INSTALL_DIR" <<'PY'
import json, sys
(a_conf, a_unit, a_installed, a_bin, a_s5, a_hp, a_active, a_enabled, a_lan_ip,
 a_ips, a_install) = sys.argv[1:12]

def scope_of(v):
    if not v or ":" not in v:
        return "unknown"
    h = v.rsplit(":", 1)[0]
    if h in ("127.0.0.1", "localhost"):
        return "loopback"
    if h in ("0.0.0.0", "::", "*"):
        return "wildcard"
    return "lan"

s5_scope, hp_scope = scope_of(a_s5), scope_of(a_hp)
urls = []
for scheme, listen, scope in (("socks5", a_s5, s5_scope), ("http", a_hp, hp_scope)):
    if not listen:
        continue
    host, _, port = listen.rpartition(":")
    if scope == "lan":
        urls.append("%s://%s:%s" % (scheme, host, port))
    elif scope == "wildcard" and a_lan_ip:
        urls.append("%s://%s:%s" % (scheme, a_lan_ip, port))
urls = sorted(set(urls))
lan_open = any(s in ("lan", "wildcard") for s in (s5_scope, hp_scope))
warn = ""
if "wildcard" in (s5_scope, hp_scope):
    warn = "监听 0.0.0.0 = 代理暴露到整个局域网（无认证即为开放代理）：勿在不可信网络使用"
close_cmd = ""
if lan_open and (a_s5 or a_hp):
    p = (a_s5 or a_hp).rpartition(":")[2]
    close_cmd = ("bash %s/kctl.sh client lan --listen 127.0.0.1:%s --proto both"
                 % (a_install, p))
print(json.dumps({
    "ok": True, "code": "OK",
    "message": ("已开放到局域网: %s" % " ".join(urls)) if lan_open else "当前只监听本机（局域网设备连不上）",
    "conf": a_conf, "unit": a_unit, "source": "panel",
    "installed": a_installed == "true",
    "binary": a_bin == "true",
    "listen": {"socks5": a_s5, "http": a_hp},
    "scope": {"socks5": s5_scope, "http": hp_scope},
    "lan_open": lan_open,
    "lan_urls": urls,
    "lan_ip": a_lan_ip,
    "local_ips": [x for x in a_ips.split() if x],
    "service": {"active": a_active, "enabled": a_enabled},
    "warning": warn,
    "close_command": close_cmd,
}, ensure_ascii=False))
PY
)
}

# ---- 交互封装: 面板 2 客户端 → 3 代理设置 也走同一个 core（不再自己 awk 写一份） ----
client_lan_menu_apply() {  # $1=listen $2=proto $3=allow_lan [$4=http 专用监听]
    client_lan_apply_core "$1" "$2" "${3:-0}" 1 "${4:-}"
    local rc=$?
    if [[ "${CLIENT_LAN_CODE}" == "OK" ]]; then
        print_ok "✓ ${CLIENT_LAN_MSG}"
    else
        print_error "✗ ${CLIENT_LAN_MSG}"
        [[ -n "${CLIENT_LAN_WARN}" ]] && print_warning "${CLIENT_LAN_WARN}"
        [[ -n "${CLIENT_LAN_LOG_TAIL}" ]] && printf '%s\n' "${CLIENT_LAN_LOG_TAIL}" | tail -n 8
    fi
    return "$rc"
}

# 输出 mihomo/Clash outbound 片段 (由 current.yaml 监听推导; 127.0.0.1 会自动替换为本机 LAN IP)

# 把 LAN mihomo 片段写成文件 ( 局域网其他 mihomo/Clash 客户端直接引用 )
client_write_lan_mihomo() {
    local f="${CLIENT_DIR}/out/mihomo-lan-hy2.yaml"
    local snippet=$(show_proxy_snippet 2>/dev/null)
    [[ -z "$snippet" ]] && return 1
    mkdir -p "$(dirname "$f")"
    { echo "# 局域网其它设备把下面这段加进自己的 mihomo 配置 (proxies: 列表里) 即可使用本机 HY2 通"
      echo "# 生成时间: $(date +"%F %T")  服务端当前节点: $( awk "/^server:/{print \$2; exit}" "${CLIENT_DIR}/current.yaml" 2>/dev/null )"
      echo "proxies:"
      echo "$snippet"
      echo ""
      echo "proxy-groups:"
      echo "  - name: HY2-LAN"
      echo "    type: select"
      echo "    proxies:"
      echo "      - HY2-SOCKS5"
      echo "      - HY2-HTTP"
      echo ""
      echo "rules:"
      echo "  - MATCH,HY2-LAN"
    } > "$f"
}

show_proxy_snippet() {
    [[ -f "$CLIENT_DIR/current.yaml" ]] || return 1
    local ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    local s5 hp
    s5=$(awk '/^socks5:/{f=1} f&&/^  listen:/{print $2; exit}' "$CLIENT_DIR/current.yaml")
    hp=$(awk '/^http:/{f=1} f&&/^  listen:/{print $2; exit}' "$CLIENT_DIR/current.yaml" 2>/dev/null)
    local sip="${s5%%:*}"; [[ "$sip" == "$s5" || "$sip" == 127.0.0.1 ]] && sip="${lanip:-$ip}"
    local hip="${hp%%:*}"; [[ "$hip" == "$hp" || "$hip" == 127.0.0.1 ]] && hip="${lanip:-$ip}"
    if [[ -n "$s5" ]]; then
        echo "  - name: HY2-SOCKS5"
        echo "    type: socks5"
        echo "    server: ${sip:-未知IP}"
        echo "    port: ${s5##*:}"
        echo "    udp: true"
    fi
    if [[ -n "$hp" ]]; then
        echo "  - name: HY2-HTTP"
        echo "    type: http"
        echo "    server: ${hip:-未知IP}"
        echo "    port: ${hp##*:}"
    fi
}


# TCP 地址:端口 是否空闲 (排除 hysteria-client 自身监听)
cc_addr_free() {
    local a="$1" p="${1##*:}"
    local used
    used=$(ss -tlnHpn 2>/dev/null | grep -vF 'users:(("hysteria"' | awk '{print $4}' | grep -oE "[0-9]+\$" | sort -un | tr "\n" " ")
    echo "$used" | grep -qw "$p" && return 1 || return 0
}
# 找第一个空闲端口: 输入 host:port; 递增至 +100
cc_find_free() {
    local a="${1%%:*}" p="${1##*:}"
    local used
    used=$(ss -tlnHpn 2>/dev/null | grep -vF 'users:(("hysteria"' | awk '{print $4}' | grep -oE "[0-9]+\$" | sort -un | tr "\n" " ")
    for (( i=0; i<100; i++ )); do
        (( p++ ))
        if ! echo "$used" | grep -qw "${p}"; then
            echo "$a:$p"; return 0
        fi
    done
    return 1   # 100 内无空闲
}


# ---- 命名一致性补齐 ----
client_ctl_menu() {
    while true; do
        echo "  1) 启动  2) 停止  3) 重启  4) 状态  5) 测试拨号  0) 返回"
        read -p "选择 [0-5]: " c8 || { echo "输入流已结束(EOF), 退出"; exit 130; }
        case "$c8" in
            0) return ;;
            1) client_start ;;
            2) client_stop ;;
            3) client_restart ;;
            4) client_status ;;
            5) client_do_proxy_probe ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

client_do_logs() {
    echo "1) 最近 40 行  2) 实时跟随 (-f)"
    read -p "选择 (1): " lm || return 1
    case "$lm" in 2) client_logs follow;; *) client_logs;; esac
}

client_kernel_version() {
    if [[ -x "$CLIENT_BIN" ]]; then
        echo "  内核路径 : $CLIENT_BIN"
        local kv; kv=$("$CLIENT_BIN" version 2>/dev/null | grep -a "^Version" | head -1 | tr -d "\t")
        echo "  内核版本 : ${kv#Version:}"
    else
        print_warning "客户端内核未安装 (请使用 1.安装 / 更新内核)"
    fi
}

client_node_switch() {
    ensure_client_dirs
    local n; n=$(client_node_pick) || return 1
    [[ -f "${CLIENT_NODE_DIR}/${n}.yaml" ]] || { print_error "节点文件不存在: ${n}.yaml"; return 1; }
    client_node_listen_check "${CLIENT_NODE_DIR}/${n}.yaml" || { print_error "已取消切换 (当前节点未改动); 先在代理设置/导入时修好 listen 再切换"; return 1; }
    cp "${CLIENT_NODE_DIR}/${n}.yaml" "${CLIENT_DIR}/current.yaml" || { print_error "切换失败: 复制节点文件出错"; return 1; }
    print_ok "当前节点切换为: $n"
    client_write_lan_mihomo >/dev/null 2>&1 && print_info "已更新 LAN mihomo 文件: ${CLIENT_DIR}/out/mihomo-lan-hy2.yaml"
    # 切换后自动启动/重启客户端, 不让用户误以为已生效
    client_ensure_unit
    systemctl enable hysteria-client.service >/dev/null 2>&1 || true
    systemctl restart hysteria-client.service >/dev/null 2>&1 || true
    if systemctl is-active --quiet hysteria-client.service; then
        print_ok "✓ 客户端已启动并使用节点 $n"
    else
        print_warning "客户端未启动, 请到『客户端→启动』手动启动后才生效"
    fi
}
client_show_current() {
    if [[ -f "${CLIENT_DIR}/current.yaml" ]]; then
        echo "── hysteria 内核配置摘要 (current.yaml) ──"
        grep -E "^(server:|auth:|  sni:|  insecure:|  ech:|  pinSHA256:|type: salamander|    password: |  hopInterval: )" "${CLIENT_DIR}/current.yaml" | head -12
        echo
        echo "── 本机代理入口 ──"
        awk '/^socks5:/{f=1;next} f&&/^  listen:/{print "  socks5: "$2; f=0}' "${CLIENT_DIR}/current.yaml"
        awk '/^http:/{f=1;next} f&&/^  listen:/{print "  http  : "$2; f=0}' "${CLIENT_DIR}/current.yaml"
        echo
        echo "── mihomo/Clash 出站片段 (贴进其他设备 proxies) ──"
        show_proxy_snippet
    else
        print_warning "尚未设置当前节点 (菜单 4)"
    fi
}

# 代理链路探活: socks5 http/https、UDP 由 nginx http 探活可佐证
client_do_proxy_probe() {
    [[ -f "${CLIENT_DIR}/current.yaml" ]] || { print_error "请先选择当前节点 (菜单 4)"; return 1; }
    local sp=$(awk '/^socks5:/{f=1} f&&/listen:/{print $2; exit}' "${CLIENT_DIR}/current.yaml")
    local hpl=$(awk '/^http:/{f=1} f&&/listen:/{print $2; exit}' "${CLIENT_DIR}/current.yaml")
    local s5h="socks5h://${sp:-${CLIENT_LAN_IP}:26542}"
    echo -n " socks5 TCP  : "; curl -sx "$s5h" -o /dev/null -w "HTTP %{http_code} %{time_total}s\n" --max-time 10 https://www.gstatic.com/generate_204
    echo -n " HTTPS CONNECT: "; curl -sx socks5h://"${sp:-${CLIENT_LAN_IP}:26542}" -o /dev/null -w "HTTP %{http_code}\n" --max-time 10 --connect-to ::https://www.google.com https://www.debian.org 2>/dev/null || \
        curl -sx http://"${hpl:-${CLIENT_LAN_IP}:26543}" -o /dev/null -w "HTTP %{http_code}\n" --max-time 10 https://www.debian.org
    echo -n " HTTP 代理   : "; curl -sx http://"${hpl:-${CLIENT_LAN_IP}:26543}" -o /dev/null -w "HTTP %{http_code} %{time_total}s\n" --max-time 10 http://example.com
    echo -n " IPv4 连接   : "; curl -4 -sx socks5h://"${sp:-${CLIENT_LAN_IP}:26542}" -o /dev/null -w "%{http_code}\n" --max-time 10 https://api.ip.sb/ip 2>/dev/null || echo FAIL
    echo -n " IPv6 连接   : "; curl -sx socks5h://"${sp:-${CLIENT_LAN_IP}:26542}" -o /dev/null -w "%{http_code}\n" --max-time 10 https://api6.ipify.org 2>/dev/null || echo FAIL
}

# 卸载 Hysteria 2
uninstall_hysteria() {
    echo -e "${RED}!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!${PLAIN}"
    echo -e "${RED}!!  危险: 即将彻底卸载 Hysteria 2 并删除
!!  会删除: /etc/hysteria (所有自签证书/节点配置) 和程序本体
!!  不会删除: 你自己的 nginx / CF Origin CA 等外部证书 (只引用过路径)${PLAIN}"
    echo -e "${RED}!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!${PLAIN}"
    printf "确认要继续? (y/N): "
    local confirm
    read -r confirm
    confirm=$(echo "$confirm" | xargs | tr '[:upper:]' '[:lower:]')
    confirm="${confirm:-n}"
    case "$confirm" in
        y|yes) : ;;
        *) print_warning "已取消 (未删除任何东西)"; return 1 ;;
    esac
    mkdir -p /tmp/hysteria-uninstall-bak
    tar -czf /tmp/hysteria-uninstall-bak/hysteria-$(date +%m%d%H%M).tar.gz /etc/hysteria "$INSTALL_DIR" 2>/dev/null
    print_info "卸载前已自动备份到 /tmp/hysteria-uninstall-bak/"
    print_info "开始卸载 Hysteria 2..."
    print_info "正在停止所有 hysteria-server@* 节点实例..."
    local un
    while IFS= read -r un; do
        [[ -n "$un" ]] || continue
        systemctl stop "$un" 2>/dev/null
        systemctl disable "$un" 2>/dev/null
        print_info "  已停止并禁用: $un"
    done < <(systemctl list-units "hysteria-server@*" --type=service --all --no-legend 2>/dev/null | awk '{print $1}')
    systemctl stop hysteria-server.service 2>/dev/null
    systemctl disable hysteria-server.service 2>/dev/null
    systemctl stop hysteria-client.service 2>/dev/null
    systemctl disable hysteria-client.service 2>/dev/null
    systemctl stop $RELAY_SERVICE 2>/dev/null
    systemctl disable $RELAY_SERVICE 2>/dev/null
    rm -f /etc/systemd/system/$RELAY_SERVICE
    systemctl daemon-reload
    rm -rf /etc/hysteria
    # 避免面板脚本自杀导致 VPS 断连后无法恢复: 保留自己与节点导出目录
    rm -rf "${INSTALL_DIR:?}/nodes" "${INSTALL_DIR:?}/out"
    rm -f /etc/systemd/system/${RELAY_SERVICE}.service 2>/dev/null
    systemctl daemon-reload
    print_info "Hysteria 2 服务已卸载完成 (面板脚本与卸载备份保留在原处; /tmp/hysteria-uninstall-bak/ 可用于恢复)"
}

# 启动/重启前门禁: 配置校验不过绝不 restart, 否则坏配置把还在跑的
# 旧进程也弄死。$1=单元 $2=start|restart
hy2_unit_ctl_checked() {
    local unit="$1" action="$2" name cfg
    if [[ "$unit" == "hysteria-client.service" ]]; then
        cfg="${CLIENT_DIR:-$INSTALL_DIR}/current.yaml"
        [[ -f "$cfg" ]] || cfg="$INSTALL_DIR/config.yaml"
        if [[ -f "$cfg" ]] && ! validate_client_cfg "$cfg" >/dev/null 2>&1; then
            print_error "客户端配置校验未通过, 未${action} (旧进程保持不动): $cfg"
            return 1
        fi
    else
        name="default"
        [[ "$unit" =~ ^hysteria-server@(.+)\.service$ ]] && name="${BASH_REMATCH[1]}"
        cfg="$(node_file "$name")"
        if [[ -f "$cfg" ]] && ! validate_node_cfg "$cfg" >/dev/null 2>&1; then
            print_error "节点 $name 配置校验未通过, 未${action} (旧进程保持不动): $cfg"
            return 1
        fi
    fi
    systemctl "$action" "$unit"
}

# 更新 Hysteria 2
update_hysteria() {
    print_info "开始更新 Hysteria 2 内核..."
    if ! bash <(curl -fsSL --max-time 120 https://get.hy2.sh/); then
        print_error "内核下载/安装失败 (网络问题?) —— 现有服务未动, 稍后再试"
        return 1
    fi
    # 官方安装器可能(重新)留下样本 config.yaml: 隔离+禁用裸单元, 不误启撞 443。
    hy2_quarantine_placeholder_default || true
    print_info "内核已更新, 正在重启运行中的节点实例..."
    # 只重启本来在跑的: 停着的实例不擅自拉起; 每个先过配置校验门禁。
    local un
    while IFS= read -r un; do
        [[ -n "$un" ]] || continue
        systemctl is-active -q "$un" 2>/dev/null || continue
        if hy2_unit_ctl_checked "$un" restart 2>/dev/null; then
            print_info "  已重启: $un"
        else
            print_warning "  未重启 (校验未过或失败): $un"
        fi
    done < <(systemctl list-units "hysteria-server@*" "hysteria-server.service" "hysteria-client.service" --type=service --no-legend 2>/dev/null | awk '{print $1}' | grep -a "^hysteria-")
}

# 从服务端配置解析当前值 (供客户端管理/修改配置使用)
server_port()    { grep -oP '(?<=listen: ":)[0-9]+' /etc/hysteria/config.yaml; }
server_password(){ grep -oP '(?<=^  password: ).*' /etc/hysteria/config.yaml; }
server_domain()  { grep -oP '(?<=url: https://)[^/]+' /etc/hysteria/config.yaml; }
client_server()  { grep -oP '(?<=server: ).*' "$INSTALL_DIR/config.yaml" | head -1; }

# 查看客户端配置
view_client_config() {
    if [ -f "$INSTALL_DIR/config.yaml" ]; then
        cat "$INSTALL_DIR/config.yaml"
    else
        print_error "客户端配置文件不存在, 请先安装"
    fi
}

# ============== 中继 (TCP/UDP Forwarding, 客户端功能) ==============
# 中继是 Hysteria 客户端的能力: 在客户端机器监听本地端口, 经隧道转发到服务器网络上的任意地址
# RELAY_CONF 允许外部覆盖: 真机验证时用临时 relay.conf 避免碰生产映射;
# 伪根(HY2_ROOT)下交给 kctl.sh 把 INSTALL_DIR 指到伪根, 本行自动跟着走。
RELAY_CONF="${RELAY_CONF:-$INSTALL_DIR/relay.conf}"
# 中继服务端信息 (可指定任意 HY2 服务端; 未配置时回退到本机服务端)
RELAY_SERVER_CONF="${RELAY_SERVER_CONF:-$INSTALL_DIR/relay-server.conf}"
RELAY_SERVICE="${RELAY_SERVICE:-hysteria-relayclient.service}"
# 中继产物写前备份目录 (备份失败一律拒绝写, 不允许"没备份就改")
RELAY_BAK_DIR="${RELAY_BAK_DIR:-/tmp/hy2-relay-bak}"

# 单元文件路径 (HY2_ROOT 伪根下收进伪根: 本机回归测试不会碰真正的 /etc/systemd/system)
relay_unit_path() { printf '%s/etc/systemd/system/%s' "${HY2_ROOT:-}" "$RELAY_SERVICE"; }

relay_list() {
    echo "==================== 当前中继映射 ===================="
    if [ ! -f "$RELAY_CONF" ]; then
        echo "  (无, relay.conf 不存在)"
        return
    fi
    local n=0
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        n=$((n + 1))
        echo "  [$n] $line"
    done < "$RELAY_CONF"
    [[ $n -eq 0 ]] && echo "  (无)"
}

relay_add() {
    # 菜单入口只做 read 输入 + 打印; 校验/备份/写入全部走 relay_mapping_add_core
    # （与 kctl `server relay mapping add` 同一实现, 不存在第二份写 relay.conf 的代码）
    print_info "添加中继映射 (客户端机器上: 监听本地端口 -> 转发到服务器网络上的地址)"
    echo "协议: 1) TCP  2) UDP"
    read -p "请选择协议 [1-2]: " proto
    case "$proto" in
        2) proto="udp" ;;
        *) proto="tcp" ;;
    esac

    read -p "客户端本地监听地址 (默认 127.0.0.1): " listen_addr
    listen_addr=${listen_addr:-127.0.0.1}
    read -p "客户端本地监听端口: " listen_port
    while [[ ! "$listen_port" =~ ^[0-9]+$ ]] || [ -z "$listen_port" ]; do
        read -p "端口必须是数字, 重新输入: " listen_port
    done

    read -p "远端地址 (服务器网络上的目标, 如 127.0.0.1:80 或 10.0.0.6:6600): " remote
    [[ -z "$remote" ]] && { print_error "远端地址不能为空"; return; }

    local rc=0
    relay_mapping_add_core "${listen_addr}:${listen_port}" "$remote" "$proto" || rc=$?
    case "$rc" in
        0)
            if [[ "$(_relay_field "$RELAY_RESULT_JSON" added)" == "false" ]]; then
                print_info "这条映射已经存在（幂等, 没有重复写入）"
            else
                print_info "已添加: $proto ${listen_addr}:${listen_port} -> $remote"
                [[ -n "$RELAY_BAK_FILE" ]] && print_info "写前备份: $RELAY_BAK_FILE"
            fi ;;
        5) print_error "${RELAY_ERR:-端口冲突}" ;;
        *) print_error "${RELAY_ERR:-添加失败}" ;;
    esac
    print_warning "中继是客户端功能, 请在客户端机器使用生成的原生客户端配置 (不是 Clash 格式)"
}

relay_del() {
    relay_list
    read -p "输入要删除的编号 [回车取消]: " num
    [[ "$num" =~ ^[0-9]+$ ]] || { print_info "已取消"; return; }
    local rc=0
    relay_mapping_remove_core index "$num" || rc=$?
    if (( rc == 0 )); then
        print_info "${RELAY_RESULT_JSON:+$(_relay_field "$RELAY_RESULT_JSON" message)}"
        [[ -n "$RELAY_BAK_FILE" ]] && print_info "写前备份: $RELAY_BAK_FILE"
    else
        print_error "${RELAY_ERR:-删除失败}"
    fi
}

# 读取中继服务端信息 (优先自定义 relay-server.conf, 否则回退本机服务端)
relay_server_info() {
    unset RS_ADDR RS_AUTH RS_SNI RS_NODE
    if [ -f "$RELAY_SERVER_CONF" ]; then
        # shellcheck disable=SC1090
        . "$RELAY_SERVER_CONF"
    fi
    if [ -z "$RS_ADDR" ]; then
        RS_ADDR="$(client_server):$(server_port)"
    fi
    if [ -z "$RS_AUTH" ]; then
        RS_AUTH="$(server_password)"
    fi
    if [ -z "$RS_SNI" ]; then
        RS_SNI="$(server_domain)"
    fi
}

# =====================================================================
# 中继客户端配置生成 (唯一实现: relay_gen_config / relay_start 都走 relay_render_client_config)
#   ★ 2026-12 用户实测: 旧版只写 server/auth/tls.sni/insecure, **漏了 obfs / ECH / 端口跳跃**,
#     于是"带混淆/带 ECH/开跳跃"的节点生成出来的中继配置**必然连不上**:
#       漏 obfs → 服务端 salamander 解不出包 → 客户端 FATAL "timeout: no recent network activity"
#       漏 ECH  → 能连(退化成明文 SNI), 但用户以为开了 ECH(安全预期落空)
#       漏跳跃  → 只连首端口, 抗封锁能力打折
#   现在这三项都从**目标节点自己的 yaml** 抄: obfs(type/password)、ech.keyPath → pem 的
#   ECH CONFIGS 块、listen 的 起-止 区间; sni 取证书 SAN(与 node_export_client 同一口径,
#   sni 必须等于证书域名否则 quic-go 服务端 TLS 校验直接拒)。
# =====================================================================

# 中继对端是哪个本机节点: 1) relay-server.conf 的 RS_NODE 2) auth 密码匹配 3) 本机地址+端口匹配
#   匹配不到返回 1: 说明用户填的是**外部**服务端, 没有本地 yaml 可抄 → 只能写 server/auth/tls
relay_target_node() {
    local n f pw host port lip
    if [[ -n "${RS_NODE:-}" ]] && [[ -f "$(node_file "$RS_NODE")" ]]; then
        printf '%s' "$RS_NODE"; return 0
    fi
    # 认证密码是随机生成且每节点唯一的 → 最可靠的匹配依据
    if [[ -n "${RS_AUTH:-}" ]]; then
        scan_nodes
        for n in "${NODE_NAMES[@]}"; do
            f=$(node_file "$n")
            pw=$(node_get "$f" auth 2>/dev/null | tr -d '"')
            if [[ -n "$pw" && "$pw" == "$RS_AUTH" ]]; then printf '%s' "$n"; return 0; fi
        done
    fi
    # 端口兜底: 只在中继地址确实是本机时做 (外网同端口不是同一个节点, 抄错了会连不上)
    host="${RS_ADDR%%:*}"; port="${RS_ADDR##*:}"; port="${port%%-*}"
    if [[ -n "$port" ]]; then
        local is_local=0
        case "$host" in
            127.0.0.1|127.*|localhost|::1|"[::1]") is_local=1 ;;
        esac
        if (( ! is_local )); then
            for lip in $(hostname -I 2>/dev/null); do
                [[ "$lip" == "$host" ]] && { is_local=1; break; }
            done
        fi
        if (( is_local )); then
            scan_nodes
            for n in "${NODE_NAMES[@]}"; do
                f=$(node_file "$n")
                local spec
                spec=$(listen_portspec "$(node_get "$f" listen 2>/dev/null)")
                if [[ "${spec%%-*}" == "$port" ]]; then printf '%s' "$n"; return 0; fi
            done
        fi
    fi
    return 1
}

relay_render_client_config() {
    # 生成中继客户端配置正文 → stdout; 失败返回 1 且原因写 RELAY_RENDER_ERR
    RELAY_RENDER_ERR=""
    [[ -f "$RELAY_CONF" ]] || { RELAY_RENDER_ERR="没有中继映射, 请先添加 (relay.conf 不存在)"; return 1; }
    relay_server_info
    if [[ -z "${RS_ADDR:-}" ]] || [[ -z "${RS_AUTH:-}" ]]; then
        RELAY_RENDER_ERR="中继服务端信息不完整, 请先安装本机服务端或配置中继服务端(选项5)"
        return 1
    fi
    local host port server_spec sni insecure pin_field ech_cfg obfs_pw tsp_hop
    host="${RS_ADDR%%:*}"; port="${RS_ADDR##*:}"; port="${port%%-*}"
    [[ -z "$host" && -n "$RS_ADDR" ]] && host="$RS_ADDR"
    [[ -z "$port" ]] && port="$RS_SNI"
    sni="${RS_SNI:-$host}"
    insecure="true"; pin_field=""; ech_cfg=""; obfs_pw=""; tsp_hop=""

    local tn="" tnf=""
    tn=$(relay_target_node) && tnf=$(node_file "$tn") || tnf=""
    if [[ -n "$tnf" && -f "$tnf" ]]; then
        local obfs_typ
        obfs_typ=$(awk '/^obfs:/{f=1;next} f&&/^  type:/{print $2; exit}' "$tnf" 2>/dev/null)
        obfs_pw=$(node_get "$tnf" obfs_pw 2>/dev/null)
        [[ "$obfs_typ" != "salamander" ]] && obfs_pw=""
        # ECH: 服务端 yaml 只写 keyPath; 客户端要的是 pem 里 ECH CONFIGS 块的 base64
        local epem
        epem=$(node_get "$tnf" ech_key 2>/dev/null)
        if [[ -n "$epem" && -f "$epem" ]]; then
            ech_cfg=$(awk '/BEGIN ECH CONFIGS/{f=1;next}/END ECH CONFIGS/{f=0}f' "$epem" | tr -d '\n')
        fi
        # 端口跳跃: 节点 listen 的 起-止; 只有区间起点 == 中继地址端口时才照抄
        # (用户在中继里手填了别的端口, 就不能硬套节点的跳跃区间)
        local spec
        spec=$(listen_portspec "$(node_get "$tnf" listen 2>/dev/null)")
        if [[ "$spec" =~ ^([0-9]+)-([0-9]+)$ ]] && [[ "${BASH_REMATCH[1]}" == "$port" ]]; then
            tsp_hop="$spec"
        fi
        # sni 必须等于证书域名 (与 node_export_client 同一口径)
        local cert cdom
        cert=$(node_get "$tnf" cert 2>/dev/null)
        cdom=$(extract_cert_domain "$cert" 2>/dev/null)
        [[ -n "$cdom" && "$cdom" == *.* ]] && sni="$cdom"
        if [[ -n "$cert" && -f "$cert" ]] && cert_is_trusted "$cert"; then
            insecure="false"
        elif [[ -n "$cert" && -f "$cert" ]]; then
            local ph
            ph=$(openssl x509 -in "$cert" -outform der 2>/dev/null | sha256sum | awk '{print tolower($1)}')
            [[ "$ph" == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" ]] && ph=""
            [[ -n "$ph" ]] && pin_field="  pinSHA256: ${ph}"
        fi
    fi
    server_spec="${host}:${tsp_hop:-$port}"

    echo "# Hysteria 2 客户端配置 (含中继端口映射)"
    echo "# generated-by: hy2-panel relay_gen_config (template v2) — 手工改过的文件不会被静默覆盖"
    echo "# 用法: 拷贝到客户端机器, hysteria client -c client-relay.yaml 运行"
    echo "# 注意: 中继需要原生 hysteria 客户端, Clash 不支持 tcpForwarding/udpForwarding"
    if [[ -n "$tn" ]]; then
        echo "# 服务端节点: ${tn} (${tnf}) — obfs/ECH/端口跳跃都从这个 yaml 抄"
    else
        echo "# 服务端节点: 外部/未知 (没有本地 yaml 可抄 → 只能写 server/auth/tls)"
    fi
    echo "server: $server_spec"
    echo "auth: $RS_AUTH"
    echo "tls:"
    echo "  sni: $sni"
    echo "  insecure: $insecure"
    [[ -n "$pin_field" ]] && echo "$pin_field"
    [[ -n "$ech_cfg" ]] && echo "  ech: $ech_cfg"
    if [[ -n "$obfs_pw" ]]; then
        echo "obfs:"
        echo "  type: salamander"
        echo "  salamander:"
        echo "    password: $obfs_pw"
    fi
    if [[ -n "$tsp_hop" ]]; then
        echo "transport:"
        echo "  udp:"
        if [[ -n "${HY2_MIN_HOP_INTERVAL:-}" && -n "${HY2_MAX_HOP_INTERVAL:-}" ]]; then echo "    minHopInterval: ${HY2_MIN_HOP_INTERVAL}"; echo "    maxHopInterval: ${HY2_MAX_HOP_INTERVAL}"; else echo "    hopInterval: ${HY2_HOP_INTERVAL:-30s}"; fi
    fi
    echo "socks5:"
    echo "  listen: 127.0.0.1:1080"
    echo "tcpForwarding:"
    local line proto laddr remote
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        set -- $line
        proto=$1; laddr=$2; remote=$3
        if [[ "$proto" == "tcp" ]]; then
            echo "  - listen: $laddr"
            echo "    remote: $remote"
        fi
    done < "$RELAY_CONF"
    echo "udpForwarding:"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        set -- $line
        proto=$1; laddr=$2; remote=$3
        if [[ "$proto" == "udp" ]]; then
            echo "  - listen: $laddr"
            echo "    remote: $remote"
            echo "    timeout: 20s"
        fi
    done < "$RELAY_CONF"
}

# 生成客户端中继配置
#   $1: --force        内容不一致也直接覆盖 (仍会先备份)
#       --no-overwrite 内容不一致时只备份 + 提示, 不覆盖 (relay_start 用: 不静默改写手工配置)
#   退出码: 0 已写入/本来就一致 / 1 失败 / 2 检测到手工修改且按参数保留 (不是错误)
relay_gen_config() {
    local mode="ask"
    case "${1:-}" in
        --force) mode="force" ;;
        --no-overwrite) mode="keep" ;;
        "") ;;
        *) print_error "未知参数: $1"; return 1 ;;
    esac
    local body
    body=$(relay_render_client_config) || { print_error "${RELAY_RENDER_ERR:-配置不完整, 无法生成}"; return 1; }
    local out_file="$INSTALL_DIR/client-relay.yaml"
    mkdir -p "$INSTALL_DIR" 2>/dev/null

    if [[ -f "$out_file" ]]; then
        local old
        old=$(cat "$out_file" 2>/dev/null)
        if [[ "$old" == "$body" ]]; then
            print_info "中继配置与模板一致: $out_file (未改动)"
            return 0
        fi
        # 内容与模板不一致 = 手工改过 / 旧模板 → 先备份, 再按 mode 决定
        local bak_dir="/tmp/hy2-relay-bak" bak=""
        mkdir -p "$bak_dir" 2>/dev/null
        bak="${bak_dir}/client-relay-$(date +%m%d%H%M%S)-$$.yaml"
        cp -p "$out_file" "$bak" 2>/dev/null || bak=""
        if grep -q "generated-by: hy2-panel" "$out_file" 2>/dev/null; then
            print_warning "现有 $out_file 与当前模板不一致 (旧模板, 或生成后被手工改过)"
        else
            print_warning "现有 $out_file 不是内核生成的 (手工创建/手工改过)"
        fi
        [[ -n "$bak" ]] && print_info "已备份现有内容: $bak" || print_warning "备份失败 (目录 $bak_dir 不可写)"
        if [[ "$mode" == "keep" ]]; then
            print_warning "本次**不覆盖**: 手工修改优先 (要按模板重写请用菜单 4 生成, 它会问你 y/N)"
            return 2
        fi
        if [[ "$mode" != "force" ]]; then
            local ans=""
            printf "用内核模板覆盖? (y/N): "
            read -r ans || ans="n"
            case "$ans" in
                [Yy]*) ;;
                *) print_info "已保留现有配置${bak:+ (备份: $bak)}"; return 2 ;;
            esac
        fi
    fi

    printf '%s\n' "$body" > "$out_file" || { print_error "写入失败: $out_file"; return 1; }
    print_info "已生成原生客户端配置: $out_file"
    # 把"抄了什么"讲清楚 —— 这三项漏一项用户就会遇到"连不上/以为开了其实没开"
    if grep -q "^obfs:" "$out_file"; then print_info "已带上 obfs(salamander) 混淆"; else print_warning "该节点没开 obfs → 客户端配置里没有 obfs"; fi
    if grep -q "^  ech: " "$out_file"; then print_info "已带上 ECH configList (tls.ech)"; else print_info "该节点没开 ECH → 客户端配置里没有 tls.ech"; fi
    if grep -q "^    hopInterval: " "$out_file"; then print_info "已带上端口跳跃区间: $(grep '^server:' "$out_file" | cut -d' ' -f2)"; fi
    cat "$out_file"
    return 0
}

# 配置中继服务端 (手动指定任意 HY2 服务端 IP:端口 + 认证密码)
relay_server_set() {
    relay_server_info
    echo "==================== 中继服务端配置 ===================="
    echo "当前: 地址=${RS_ADDR:-未设置}  认证=${RS_AUTH:-未设置}  SNI=${RS_SNI:-未设置}  节点=${RS_NODE:-未记录}"
    echo ""
    echo "  1) 从本机服务端节点导入 (自动填 地址+认证+SNI, 并记下节点名好抄 obfs/ECH/跳跃)"
    echo "  2) 手动输入"
    read -p "选择 (默认1): " rs_mode || rs_mode="1"
    local new_node="${RS_NODE:-}"
    if [[ "${rs_mode:-1}" == "1" ]]; then
        local rn; rn=$(node_pick) || { print_warning "无节点"; return; }
        local rnf="/etc/hysteria/${rn}.yaml"
        [[ "$rn" == "default" ]] && rnf="/etc/hysteria/config.yaml"
        new_addr="127.0.0.1:$(listen_portspec "$(node_get "$rnf" listen 2>/dev/null)" | sed 's/-.*$//')"
        new_auth=$(node_get "$rnf" auth 2>/dev/null | head -n1 | tr -d '\"')
        new_sni=$(node_get "$rnf" masq 2>/dev/null | head -n1 | tr -d '\"')
        new_node="$rn"
        printf "已就绪: 地址=%s 认证=%s SNI=%s (回车往下)\n" "$new_addr" "$new_auth" "$new_sni"
    else
    echo "(直接回车保持不变)"
    read -p "服务端地址 (IP:端口, 如 1.2.3.4:16680): " new_addr
    read -p "认证密码: " new_auth
    read -p "SNI 域名 (伪装域名, 可空): " new_sni
    new_addr=${new_addr:-$RS_ADDR}
    new_auth=${new_auth:-$RS_AUTH}
    new_sni=${new_sni:-$RS_SNI}
    new_node=""
    fi
    if [ -z "$new_addr" ] || [ -z "$new_auth" ]; then
        print_error "地址和认证密码不能都为空"
        return
    fi
    cat > "$RELAY_SERVER_CONF" << EOF
RS_ADDR=$new_addr
RS_AUTH=$new_auth
RS_SNI=$new_sni
RS_NODE=$new_node
EOF
    print_info "中继服务端已保存: $RELAY_SERVER_CONF (目标节点: ${new_node:-手动输入/外部})"
    print_warning "运行中继前请先执行 '生成客户端中继配置' (选项4)"
}

# 单元文件正文 (单一定义: 落盘 / 比较 / 备份都读这一份)
relay_service_unit_content() {
    cat <<EOF
[Unit]
Description=Hysteria 2 Relay Client
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/hysteria client -c $INSTALL_DIR/client-relay.yaml
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

# 写入单元文件 (菜单/apply 都走这里; 真正的写与比较在 relay_apply_core)
relay_service_unit() {
    local dst; dst="$(relay_unit_path)"
    mkdir -p "$(dirname "$dst")" 2>/dev/null
    relay_service_unit_content > "$dst"
}

# =====================================================================
# 中继映射写核心 (`kctl server relay mapping add|remove` 与菜单 2/3 的**唯一实现**)
#   用户原话: "中继这个功能我不知道怎么用 … 希望能在 Web 界面上直观使用"。
#   要能被 PCC 非交互调用, 就必须把"校验 → 备份 → 写 relay.conf"收敛成一份。
#   返回码: 0 成功 / 1 备份·写入失败 / 2 参数 / 4 目标不存在 / 5 冲突
#   输出全局: RELAY_ERR(人话原因) / RELAY_RESULT_JSON(给 kctl 的原样数据) / RELAY_BAK_FILE
# =====================================================================

# relay.conf 的唯一读写器 (python): 解析/判重/判冲突/追加/按序号或端口删
_relay_conf_tool() {
    # $1=list                                  → {ok,count,entries[]}
    # $1=judge  <proto> <port> <remote>        → {state:ok|dup|conflict,...}
    # $1=find   index|local <值>               → {state:ok|not_found,entry}
    # $1=append <proto> <listen> <remote> <bak>→ {ok,added,index,count,mapping}
    # $1=remove index|local <值> <bak>         → {ok,removed,index,count,mapping}
    local conf="$RELAY_CONF" action="${1:-list}"; shift || true
    python3 - "$conf" "$action" "$@" <<'PY'
import json, os, re, sys, tempfile

conf, action = sys.argv[1], sys.argv[2]
args = sys.argv[3:]
LOCAL_RE = re.compile(r"^\[?([A-Za-z0-9._:-]+)\]?:(\d{1,5})$")


def out(doc, rc=0):
    print(json.dumps(doc, ensure_ascii=False))
    raise SystemExit(rc)


def read_lines():
    try:
        with open(conf, encoding="utf-8", errors="replace") as fh:
            return fh.read().splitlines()
    except FileNotFoundError:
        return []
    except OSError as e:
        out({"ok": False, "code": "INTERNAL", "err": "读取 relay.conf 失败: %s" % e,
             "message": "读取 relay.conf 失败: %s" % e}, 1)


def parse(raw):
    parts = raw.split()
    item = {"proto": parts[0].lower() if parts else "",
            "listen": parts[1] if len(parts) >= 2 else "",
            "remote": parts[2] if len(parts) >= 3 else "",
            "raw": raw, "port": 0, "remote_port": 0, "malformed": True}
    if len(parts) < 3:
        return item
    lm = LOCAL_RE.match(item["listen"])
    rm = LOCAL_RE.match(item["remote"])
    if lm:
        item["port"] = int(lm.group(2))
    if rm:
        item["remote_port"] = int(rm.group(2))
    item["malformed"] = not (lm and rm)
    return item


def entries():
    out_ = []
    for physical, raw in enumerate(read_lines(), start=1):
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        item = parse(s)
        item["index"] = len(out_) + 1     # 面板 relay_list 的编号 (按非空行计数)
        item["line"] = physical           # 物理行号 (删的时候要保留注释/空行)
        item["local"] = item["listen"]
        out_.append(item)
    return out_


def write_lines(lines):
    d = os.path.dirname(conf) or "."
    try:
        os.makedirs(d, exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=".relay.conf.", dir=d)
    except OSError as e:
        out({"ok": False, "code": "INTERNAL", "err": "创建临时文件失败: %s" % e,
             "message": "创建临时文件失败: %s" % e}, 1)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + ("\n" if lines else ""))
        os.replace(tmp, conf)
    except OSError as e:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        out({"ok": False, "code": "INTERNAL", "err": "写入 relay.conf 失败: %s" % e,
             "message": "写入 relay.conf 失败: %s" % e}, 1)


def same_slot(es, proto, port):
    return [e for e in es if not e["malformed"] and e["proto"] == proto and e["port"] == port]


def brief(e):
    return {"index": e.get("index"), "line": e.get("line"), "proto": e.get("proto"),
            "local": e.get("listen") or e.get("local"), "remote": e.get("remote")}


if action == "list":
    es = entries()
    out({"ok": True, "conf_file": conf, "present": os.path.isfile(conf),
         "count": len(es), "entries": es})

elif action == "judge":
    proto = (args[0] if args else "").lower()
    try:
        port = int(args[1])
    except (IndexError, ValueError):
        out({"ok": False, "code": "INVALID_ARGUMENT", "message": "本地端口非法"}, 2)
    remote = args[2] if len(args) > 2 else ""
    same = same_slot(entries(), proto, port)
    for e in same:
        if e["remote"] == remote:
            out({"ok": True, "state": "dup", "added": False, "dup": True,
                 "index": e["index"], "count": len(entries()), "mapping": brief(e),
                 "message": "这条映射已经存在（幂等：没有重复写入）"})
    if same:
        c = same[0]
        out({"ok": False, "code": "CONFLICT", "state": "conflict",
             "conflict_with": brief(c),
             "message": ("本地端口 %d 已经有一条 %s 映射指向 %s（#%d）；同一个本地端口不允许"
                         "同时指向两个远端。要么先删掉它，要么换一个本地端口。")
                        % (port, c["proto"], c["remote"], c["index"])}, 5)
    out({"ok": True, "state": "ok"})

elif action in ("find", "remove"):
    mode = args[0] if args else ""
    raw = args[1] if len(args) > 1 else ""
    bak = args[2] if len(args) > 2 else ""
    es = entries()
    try:
        val = int(raw)
    except ValueError:
        out({"ok": False, "code": "INVALID_ARGUMENT", "message": "序号/端口必须是整数"}, 2)
    target = None
    for e in es:
        if e["malformed"]:
            continue
        if mode == "index" and e["index"] == val:
            target = e
            break
        if mode == "local" and e["port"] == val:
            target = e
            break
    if mode not in ("index", "local"):
        out({"ok": False, "code": "INVALID_ARGUMENT",
             "message": "只能按 index 或 local 删除"}, 2)
    if target is None:
        where = ("序号 #%d" % val) if mode == "index" else ("本地端口 %d" % val)
        out({"ok": False, "code": "NOT_FOUND", "state": "not_found",
             "message": "没有找到 %s 对应的中继映射（relay.conf 里共 %d 条）" % (where, len(es))}, 4)
    if action == "find":
        out({"ok": True, "state": "ok", "mapping": brief(target)})
    lines = read_lines()
    del lines[target["line"] - 1]
    write_lines(lines)
    out({"ok": True, "removed": True, "index": target["index"],
         "count": len(entries()), "mapping": brief(target),
         "conf_file": conf, "backup": bak,
         "message": "已删除映射 #%d（%s %s -> %s）"
                    % (target["index"], target["proto"], target["listen"], target["remote"])})

elif action == "append":
    proto, listen, remote = args[0].lower(), args[1], args[2]
    bak = args[3] if len(args) > 3 else ""
    lm = LOCAL_RE.match(listen)
    port = int(lm.group(2)) if lm else 0
    same = same_slot(entries(), proto, port) if port else []
    for e in same:
        if e["remote"] == remote:
            out({"ok": True, "added": False, "dup": True, "index": e["index"],
                 "count": len(entries()), "mapping": brief(e),
                 "conf_file": conf, "backup": "",
                 "message": "这条映射已经存在（幂等：没有重复写入）"})
    if same:
        c = same[0]
        out({"ok": False, "code": "CONFLICT", "state": "conflict",
             "conflict_with": brief(c),
             "message": "本地端口 %d 已有一条 %s 映射指向 %s" % (port, c["proto"], c["remote"])}, 5)
    lines = read_lines()
    lines.append("%s %s %s" % (proto, listen, remote))
    write_lines(lines)
    es = entries()
    out({"ok": True, "added": True, "index": es[-1]["index"], "count": len(es),
         "mapping": brief(es[-1]), "conf_file": conf, "backup": bak,
         "message": "已添加映射 #%d（%s %s -> %s）"
                    % (es[-1]["index"], proto, listen, remote)})

else:
    out({"ok": False, "code": "INVALID_ARGUMENT", "message": "未知动作: %s" % action}, 2)
PY
}

_relay_field() {  # $1=JSON 文本 $2=字段名 → 标量文本 (没有则空)
    python3 -c '
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print(""); raise SystemExit(0)
v = d.get(sys.argv[2])
if isinstance(v, bool):
    print("true" if v else "false")
elif isinstance(v, dict):
    print(json.dumps(v, ensure_ascii=False))
else:
    print("" if v is None else v)' "$1" "$2"
}

# 备份单个中继产物 (fail-closed: 备份失败/备份为空 → 拒绝写)
relay_backup_file() {  # $1=文件 $2=标签 → 0 成功(RELAY_BAK_FILE) / 1 失败(RELAY_ERR)
    local src="$1" label="$2" ts base bak i=1
    RELAY_BAK_FILE=""
    [[ -f "$src" ]] || return 0
    # 0 字节的文件没有可丢的内容（例如 relay.conf 删空了）: 不算"备份失败", 也不用备份
    [[ -s "$src" ]] || return 0
    mkdir -p "$RELAY_BAK_DIR" 2>/dev/null \
        || { RELAY_ERR="无法创建备份目录 $RELAY_BAK_DIR, 拒绝写入"; RELAY_ERR_KIND="backup"; return 1; }
    ts=$(date +%Y%m%d-%H%M%S)
    base="$RELAY_BAK_DIR/${label}-${ts}-$$"
    bak="$base"
    while [[ -e "$bak" ]]; do bak="$base-${i}"; i=$((i + 1)); done
    cp -p -- "$src" "$bak" 2>/dev/null \
        || { rm -f -- "$bak"; RELAY_ERR="备份失败, 拒绝写入: $src"; RELAY_ERR_KIND="backup"; return 1; }
    [[ -s "$bak" ]] \
        || { rm -f -- "$bak"; RELAY_ERR="备份为空, 拒绝写入: $src"; RELAY_ERR_KIND="backup"; return 1; }
    RELAY_BAK_FILE="$bak"
    return 0
}

# 本机端口占用探测 (与 pick_free_hop_range 同一口径: ss 之外再真 bind 一次 v4+v6;
#   区别只有一处 —— pick_free_hop_range 的 forced 起点要求 ≥1024, 而中继本地端口允许 1-65535,
#   所以低位端口走这一份同口径探测, 高位端口仍复用 pick_free_hop_range)
relay_port_busy() {  # $1=port $2=tcp|udp → 0 空闲 / 1 被占 (RELAY_PORT_WHY)
    local res
    res=$(python3 - "$1" "$2" <<'PY'
import errno, socket, sys
port, proto = int(sys.argv[1]), sys.argv[2]
types = (socket.SOCK_STREAM,) if proto == "tcp" else (socket.SOCK_DGRAM,)
busy = False
for fam, addr, dual in ((socket.AF_INET, "0.0.0.0", False),
                        (socket.AF_INET6, "::", True)):
    usable = True
    for typ in types:
        s = socket.socket(fam, typ)
        try:
            if dual:
                s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            s.bind((addr, port))
        except OSError as e:
            if fam == socket.AF_INET6 and e.errno in (errno.EAFNOSUPPORT,
                                                      errno.EADDRNOTAVAIL,
                                                      errno.EPROTONOSUPPORT):
                usable = False
                break
            busy = True
        finally:
            s.close()
print("busy" if busy else "free")
PY
)
    RELAY_PORT_WHY=""
    if [[ "$res" == "busy" ]]; then
        RELAY_PORT_WHY="本地端口 $1 在 $2 上已经被占用 (ss 口径 + 真 bind 都探过)"
        return 1
    fi
    return 0
}

# 本地端口占用预检: ≥1024 复用 pick_free_hop_range(唯一实现), <1024 用同口径 relay_port_busy
relay_check_local_free() {  # $1=port $2=tcp|udp → 0 空闲 / 1 被占 (RELAY_ERR)
    local port="$1" proto="$2"
    RELAY_ERR=""; RELAY_PICK_DETAIL=""
    if (( port >= 1024 )); then
        if pick_free_hop_range 1 "1024-65535" "$port" "$proto"; then
            RELAY_PICK_DETAIL=""
            return 0
        fi
        # 这里只留"为什么不行"的人话; 探测细节(ss/skipped)放 RELAY_PICK_DETAIL 由上层带回
        RELAY_PICK_DETAIL="${HOP_PICK_ERR:-}"
        RELAY_ERR="本地端口 ${port} 已被占用（ss 口径 + 真 bind 都探过: 同端口号可能被别的程序的 TCP/UDP 监听占着）。换一个本地端口，或用『自动挑一个空闲端口』。"
        return 1
    fi
    if relay_port_busy "$port" "$proto"; then
        return 0
    fi
    RELAY_ERR="${RELAY_PORT_WHY}。换一个本地端口。"
    return 1
}

# 添加一条映射: <local:sport|host:port> <remote:host:port> [proto=tcp]
relay_mapping_add_core() {
    local local_spec="${1:-}" remote="${2:-}" proto="${3:-tcp}"
    local lhost="" lport="" listen="" rport="" judge state
    RELAY_ERR=""; RELAY_RESULT_JSON=""; RELAY_BAK_FILE=""; RELAY_ERR_KIND=""
    proto=$(printf '%s' "$proto" | tr 'A-Z' 'a-z')
    if [[ "$proto" != "tcp" && "$proto" != "udp" ]]; then
        RELAY_ERR="协议只支持 tcp|udp（当前 '$proto'）"; return 2
    fi
    # 本地监听: "8080"（=127.0.0.1:8080）或 "127.0.0.1:8080" / "0.0.0.0:8080" / "[::1]:8080"
    if [[ "$local_spec" =~ ^[0-9]{1,5}$ ]]; then
        lhost="127.0.0.1"; lport="$local_spec"
    elif [[ "$local_spec" =~ ^\[?([A-Za-z0-9._:-]+)\]?:([0-9]{1,5})$ ]]; then
        lhost="${BASH_REMATCH[1]}"; lport="${BASH_REMATCH[2]}"
    else
        RELAY_ERR="本地监听应为端口或 host:port（如 8080 / 127.0.0.1:8080）: '$local_spec'"; return 2
    fi
    [[ "$lhost" =~ ^[A-Za-z0-9._:-]+$ ]] || { RELAY_ERR="本地监听地址非法: '$lhost'"; return 2; }
    (( 10#$lport >= 1 && 10#$lport <= 65535 )) \
        || { RELAY_ERR="本地端口非法: '$lport'（1-65535）"; return 2; }
    lport=$((10#$lport))
    # IPv6 要带方括号写 (hysteria 的 listen 解析器认 [::1]:8080 这种形态)
    if [[ "$lhost" == *:* ]]; then listen="[${lhost}]:${lport}"; else listen="${lhost}:${lport}"; fi
    # 远端: 必须是 host:port（从服务端视角可达的地址）
    if [[ "$remote" =~ ^\[?([A-Za-z0-9._:-]+)\]?:([0-9]{1,5})$ ]]; then
        rport="${BASH_REMATCH[2]}"
    else
        RELAY_ERR="远端地址必须是 host:port（从**服务端**看的地址，如 10.0.0.6:80）: '${remote:-<空>}'"; return 2
    fi
    (( 10#$rport >= 1 && 10#$rport <= 65535 )) \
        || { RELAY_ERR="远端端口非法: '$rport'（1-65535）"; return 2; }
    rport=$((10#$rport)); remote="$(printf '%s' "$remote" | sed -E 's/:[0-9]+$/:/')${rport}"

    # 1) 幂等 / 冲突（同一 proto + 同一本地端口）
    #    注意: 冲突时 _relay_conf_tool 以 rc=5 退出, 不能把它当成"读失败"
    judge="$(_relay_conf_tool judge "$proto" "$lport" "$remote")"
    local jrc=$?
    if (( jrc != 0 && jrc != 5 )); then
        RELAY_ERR="读取 relay.conf 失败: $(printf '%s' "$judge" | head -c 300)"; return 1
    fi
    state="$(_relay_field "$judge" state)"
    if [[ "$state" == "dup" ]]; then
        RELAY_RESULT_JSON="$judge"          # added:false + 原样数据（幂等 → exit 0）
        RELAY_ERR=""
        return 0
    fi
    if [[ "$state" == "conflict" ]]; then
        RELAY_RESULT_JSON="$judge"
        RELAY_ERR="$(_relay_field "$judge" message)"
        return 5
    fi

    # 2) 本地端口必须真的空着（复用 pick_free_hop_range 的口径）
    relay_check_local_free "$lport" "$proto" || {
        RELAY_RESULT_JSON=$(printf '{"ok":false,"code":"CONFLICT","message":%s,"local":%s,"remote":%s,"proto":%s,"port_check":"busy","port_check_detail":%s}' \
            "$(hy2_json_str "$RELAY_ERR")" "$(hy2_json_str "$listen")" \
            "$(hy2_json_str "$remote")" "$(hy2_json_str "$proto")" \
            "$(hy2_json_str "${RELAY_PICK_DETAIL:-}")")
        return 5
    }

    # 3) 先备份, 备份失败拒绝写
    relay_backup_file "$RELAY_CONF" relay.conf || return 1
    local bak="$RELAY_BAK_FILE"

    # 4) 追加（写入前后都在同一份实现里判重, 防止两次 kctl 并发写重）
    RELAY_RESULT_JSON="$(_relay_conf_tool append "$proto" "$listen" "$remote" "$bak")"
    local rc=$?
    if (( rc != 0 )); then
        RELAY_ERR="$(_relay_field "$RELAY_RESULT_JSON" message)"
        [[ -z "$RELAY_ERR" ]] && RELAY_ERR="写入 relay.conf 失败"
        return "$rc"
    fi
    if [[ "$(_relay_field "$RELAY_RESULT_JSON" added)" == "false" && -n "$bak" ]]; then
        # 并发下另一条同内容映射先写进去了: 本次没写, 把没用上的备份删掉
        rm -f -- "$bak" 2>/dev/null
        RELAY_BAK_FILE=""
        RELAY_RESULT_JSON="$(python3 - "$RELAY_RESULT_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
d["backup"] = ""
print(json.dumps(d, ensure_ascii=False))
PY
)"
    fi
    RELAY_ERR=""
    return 0
}

# 删除一条映射: --index N | --local P
relay_mapping_remove_core() {
    local mode="${1:-}" value="${2:-}" found target bak
    RELAY_ERR=""; RELAY_RESULT_JSON=""; RELAY_BAK_FILE=""; RELAY_ERR_KIND=""
    case "$mode" in
        index|local) ;;
        *) RELAY_ERR="删除必须给序号(--index N)或本地端口(--local P)"; return 2 ;;
    esac
    [[ "$value" =~ ^[0-9]+$ ]] || { RELAY_ERR="序号/端口必须是整数: '$value'"; return 2; }
    if [[ "$mode" == "index" ]] && (( 10#$value < 1 )); then
        RELAY_ERR="序号从 1 开始（当前 $value）"; return 2
    fi
    if [[ "$mode" == "local" ]] && (( 10#$value < 1 || 10#$value > 65535 )); then
        RELAY_ERR="本地端口非法: $value（1-65535）"; return 2
    fi
    found="$(_relay_conf_tool find "$mode" "$value")"
    local frc=$?
    if (( frc != 0 && frc != 4 && frc != 2 )); then
        RELAY_ERR="读取 relay.conf 失败"; return 1
    fi
    if [[ "$(_relay_field "$found" state)" != "ok" ]]; then
        RELAY_RESULT_JSON="$found"
        RELAY_ERR="$(_relay_field "$found" message)"
        return 4
    fi
    relay_backup_file "$RELAY_CONF" relay.conf || return 1
    bak="$RELAY_BAK_FILE"
    RELAY_RESULT_JSON="$(_relay_conf_tool remove "$mode" "$value" "$bak")"
    local rc=$?
    if (( rc != 0 )); then
        RELAY_ERR="$(_relay_field "$RELAY_RESULT_JSON" message)"
        [[ -z "$RELAY_ERR" ]] && RELAY_ERR="删除映射失败"
        return "$rc"
    fi
    return 0
}

# 生成配置的摘要（给“应用结果”用: 写了几条 tcp/udp、带没带 obfs/ECH/跳跃）
relay_config_summary() {  # $1=配置正文 → 一行 JSON
    # ★ 正文必须走参数而不是 stdin: 这个函数体本身就是 `python3 - <<'PY'`, heredoc
    #   会把 stdin 占掉, 管道喂进来的正文根本读不到 (实测 bytes=0)。
    python3 - "$1" <<'PY'
import hashlib, json, re, sys
text = sys.argv[1]
section, tcp, udp = "", 0, 0
for raw in text.splitlines():
    if re.match(r"^[A-Za-z]", raw):
        section = raw.split(":", 1)[0].strip()
        continue
    if raw.strip().startswith("- listen:"):
        if section == "tcpForwarding":
            tcp += 1
        elif section == "udpForwarding":
            udp += 1
m = re.search(r"(?m)^server:\s*(\S+)$", text)
server = m.group(1) if m else ""
hop = ""
hm = re.search(r"^server:\s*\S*:(\d+-\d+)$", text, re.M)
if hm:
    hop = hm.group(1)
print(json.dumps({
    "tcp": tcp, "udp": udp,
    "server": server, "hop": hop,
    "obfs": bool(re.search(r"(?m)^obfs:", text)),
    "ech": bool(re.search(r"(?m)^  ech: ", text)),
    "socks5": bool(re.search(r"(?m)^socks5:", text)),
    "bytes": len(text.encode("utf-8")),
    "sha256": hashlib.sha256(text.encode("utf-8")).hexdigest()[:16],
}, ensure_ascii=False))
PY
}

# 单元状态 (现读): 必须在下发**之后**取, 否则 apply 成功还报旧的 inactive
relay_service_state_json() {
    python3 - "$RELAY_SERVICE" "$(relay_unit_path)" <<'PY'
import json, subprocess, sys

unit, unit_file = sys.argv[1], sys.argv[2]


def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
        return r.stdout.strip(), r.returncode
    except Exception:
        return "", 1


active, _ = run(["systemctl", "is-active", unit])
enabled, _ = run(["systemctl", "is-enabled", unit])
print(json.dumps({"unit": unit, "unit_file": unit_file,
                  "active": active or "unknown", "enabled": enabled or "unknown"},
                 ensure_ascii=False))
PY
}

_relay_apply_render() {
    python3 - \
        "${RELAY_APPLY_OK:-false}" "${RELAY_APPLY_CODE:-INTERNAL}" "${RELAY_APPLY_MSG:-}" \
        "${RELAY_APPLY_APPLIED:-false}" "${RELAY_APPLY_RESTARTED:-false}" \
        "${RELAY_APPLY_STOPPED:-false}" "${RELAY_APPLY_FINAL:-unknown}" \
        "${RELAY_APPLY_ROLLED_BACK:-false}" "${RELAY_APPLY_GEN:-{\}}" \
        "$(relay_service_state_json)" "${RELAY_APPLY_KERNEL_ERROR:-}" \
        "${RELAY_APPLY_LOG_TAIL:-}" "${RELAY_APPLY_CONF:-}" \
        "${RELAY_APPLY_BAK:-}" "${RELAY_APPLY_FAILED_BAK:-}" <<'PY'
import json, sys
(ok, code, msg, applied, restarted, stopped, final, rolled,
 gen, svc, kerr, tail, conf, bak, failed_bak) = sys.argv[1:16]


def b(v):
    return str(v).strip().lower() in ("true", "1", "yes", "on")


def load(v, default):
    try:
        return json.loads(v)
    except Exception:
        return default


print(json.dumps({
    "ok": b(ok), "code": code, "message": msg,
    "applied": b(applied), "restarted": b(restarted), "stopped": b(stopped),
    "final_state": final, "rolled_back": b(rolled),
    "generated": load(gen, {}), "service": load(svc, {}),
    "kernel_error": kerr,
    "log_tail": [x for x in tail.splitlines() if x.strip()][-20:],
    "conf_file": conf, "backup": bak, "failed_config_backup": failed_bak,
}, ensure_ascii=False))
PY
}

# systemd 可用性闸门: 没有 systemd 就没有"启动并确认 active"这回事 → 不写任何文件
_relay_systemd_check() {
    local sysd=""
    if ! command -v systemctl >/dev/null 2>&1; then
        RELAY_APPLY_CODE="MISSING_DEPENDENCY"
        RELAY_APPLY_FINAL="unknown"
        RELAY_APPLY_MSG="这台机器没有 systemctl: 无法启动/验证 $RELAY_SERVICE（配置一个字节都没动）"
        return 1
    fi
    sysd=$(systemctl is-system-running 2>/dev/null | head -n 1 | tr -d '\r\n')
    case "$sysd" in
        running|degraded|starting|initializing|maintenance) return 0 ;;
    esac
    RELAY_APPLY_CODE="MISSING_DEPENDENCY"
    RELAY_APPLY_FINAL="$(_shunt_unit_state "$RELAY_SERVICE")"
    RELAY_APPLY_MSG="systemd 不可用（systemctl is-system-running=${sysd:-空}）: 无法启动/验证 $RELAY_SERVICE，配置一个字节都没动"
    return 1
}

relay_apply_core() {
    # 中继下发的**唯一状态机**（菜单 6「启动中继客户端」与 kctl `server relay apply` 共用）：
    #   1) 用 relay_render_client_config（唯一实现）渲染配置正文
    #   2) 先备份旧 client-relay.yaml + 旧单元（备份失败拒绝写）
    #   3) 写配置（内容相同则不写）/ 写单元（内容相同则不写）
    #   4) daemon-reload → restart(失败再 enable --now) → **轮询 is-active**
    #      成功判据沿用 node start: active + running + MainPID≠0 稳定 1.5s
    #   5) 失败: 带内核 FATAL 原文 + final_state, 自动回滚到写前配置并重启确认
    #   ★ 没有映射（relay.conf 0 条）时终态是**停止**: 停掉并 disable 中继客户端 ——
    #     这是"删完最后一条映射再 apply"的正确结果, 不是错误。
    #   返回码: 0 成功(含"没有映射 → 已停止") / 1 失败 / 2 配置不完整 / 7 缺 systemctl
    #   输出全局: RELAY_APPLY_JSON / RELAY_APPLY_MSG / RELAY_APPLY_* 各字段
    RELAY_APPLY_JSON=""; RELAY_APPLY_OK=""; RELAY_APPLY_CODE=""; RELAY_APPLY_MSG=""
    RELAY_APPLY_APPLIED=""; RELAY_APPLY_RESTARTED=""; RELAY_APPLY_STOPPED=""
    RELAY_APPLY_FINAL=""; RELAY_APPLY_ROLLED_BACK=""; RELAY_APPLY_GEN="{}"
    RELAY_APPLY_SVC="{}"; RELAY_APPLY_LOG_TAIL=""; RELAY_APPLY_KERNEL_ERROR=""
    RELAY_APPLY_BAK=""; RELAY_APPLY_FAILED_BAK=""
    RELAY_APPLY_CONF="$INSTALL_DIR/client-relay.yaml"
    local conf="$RELAY_APPLY_CONF" unit="$RELAY_SERVICE" unit_file count list body
    unit_file="$(relay_unit_path)"

    # ---- 读到映射条数: 0 条 → 终态是"停止"（见函数头注释）
    list="$(_relay_conf_tool list)" || {
        RELAY_APPLY_CODE="INTERNAL"; RELAY_APPLY_MSG="读取 relay.conf 失败"
        RELAY_APPLY_FINAL="unknown"; RELAY_APPLY_JSON="$(_relay_apply_render)"
        return 1; }
    count="$(_relay_field "$list" count)"
    [[ "$count" =~ ^[0-9]+$ ]] || count=0

    if (( count == 0 )); then
        local st; st="$(_shunt_unit_state "$unit")"
        if [[ "$st" == "active" || "$st" == "activating" ]]; then
            # 要真的停服务 → 必须有可用的 systemd（这里才需要它）
            _relay_systemd_check || { RELAY_APPLY_JSON="$(_relay_apply_render)"; return 7; }
            timeout "$NODE_CTL_TIMEOUT" systemctl stop "$unit" >/dev/null 2>&1
            systemctl disable "$unit" >/dev/null 2>&1
            if _node_ctl_wait_state "$unit" inactive "$NODE_CTL_WAIT_SECS"; then
                RELAY_APPLY_OK="true"; RELAY_APPLY_CODE="OK"
                RELAY_APPLY_APPLIED="true"; RELAY_APPLY_STOPPED="true"
                RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
                RELAY_APPLY_MSG="relay.conf 里没有映射: 已停止并 disable 中继客户端（$unit=inactive）"
                RELAY_APPLY_JSON="$(_relay_apply_render)"
                return 0
            fi
            RELAY_APPLY_CODE="STOP_FAILED"
            RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
            RELAY_APPLY_LOG_TAIL="$(_shunt_journal_tail "$unit")"
            RELAY_APPLY_MSG="停止后 $unit 仍是 ${RELAY_APPLY_FINAL}（预期 inactive）"
            RELAY_APPLY_JSON="$(_relay_apply_render)"
            return 1
        fi
        RELAY_APPLY_OK="true"; RELAY_APPLY_CODE="OK"
        RELAY_APPLY_APPLIED="false"; RELAY_APPLY_STOPPED="false"
        RELAY_APPLY_FINAL="$st"
        RELAY_APPLY_MSG="relay.conf 里没有映射, 中继客户端本来就没在运行（$unit=${st}），无需下发"
        RELAY_APPLY_JSON="$(_relay_apply_render)"
        return 0
    fi

    # >0 条映射：要写配置 + 写单元 + 重启并确认 active —— 没有 systemd 就一个字节都不写
    _relay_systemd_check || { RELAY_APPLY_JSON="$(_relay_apply_render)"; return 7; }

    # ---- 1) 渲染配置正文（唯一实现 relay_render_client_config）
    RELAY_RENDER_ERR=""
    body=$(relay_render_client_config)
    if [[ -z "$body" ]]; then
        RELAY_APPLY_CODE="VALIDATION_FAILED"
        RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
        RELAY_APPLY_MSG="${RELAY_RENDER_ERR:-中继配置不完整, 无法生成（先补映射或中继服务端信息）}"
        RELAY_APPLY_JSON="$(_relay_apply_render)"
        return 2
    fi
    RELAY_APPLY_GEN="$(relay_config_summary "$body")"
    RELAY_APPLY_GEN="$(python3 - "$RELAY_APPLY_GEN" "$conf" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    d = {}
d["path"] = sys.argv[2]
print(json.dumps(d, ensure_ascii=False))
PY
)"

    local old="" unit_old="" unit_body conf_bak="" unit_bak="" generated_written="false" unit_written="false"
    [[ -f "$conf" ]] && old=$(cat -- "$conf" 2>/dev/null)
    unit_body="$(relay_service_unit_content)"
    [[ -f "$unit_file" ]] && unit_old=$(cat -- "$unit_file" 2>/dev/null)

    # ---- 2) 备份（只有真的要写才备份；备份失败拒绝写）
    if [[ "$old" != "$body" ]]; then
        if ! relay_backup_file "$conf" client-relay.yaml; then
            RELAY_APPLY_CODE="BACKUP_FAILED"; RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
            RELAY_APPLY_MSG="${RELAY_ERR}（配置没有改动, 服务没有重启）"
            RELAY_APPLY_JSON="$(_relay_apply_render)"
            return 1
        fi
        conf_bak="$RELAY_BAK_FILE"
    fi
    if [[ "$unit_old" != "$unit_body" ]]; then
        if ! relay_backup_file "$unit_file" "$RELAY_SERVICE"; then
            RELAY_APPLY_CODE="BACKUP_FAILED"; RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
            RELAY_APPLY_MSG="${RELAY_ERR}（配置没有改动, 服务没有重启）"
            RELAY_APPLY_JSON="$(_relay_apply_render)"
            return 1
        fi
        unit_bak="$RELAY_BAK_FILE"
    fi
    [[ -n "$conf_bak" ]] && RELAY_APPLY_BAK="$conf_bak"

    # ---- 3) 写配置 / 写单元（内容相同就不写: generated.written 如实为 false）
    mkdir -p "$INSTALL_DIR" 2>/dev/null
    if [[ "$old" != "$body" ]]; then
        if ! printf '%s\n' "$body" > "$conf" 2>/dev/null; then
            RELAY_APPLY_CODE="INTERNAL"; RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
            RELAY_APPLY_MSG="写入 $conf 失败（旧配置备份在 ${conf_bak:-（无）}）"
            RELAY_APPLY_JSON="$(_relay_apply_render)"
            return 1
        fi
        generated_written="true"
    fi
    if [[ "$unit_old" != "$unit_body" ]]; then
        mkdir -p "$(dirname "$unit_file")" 2>/dev/null
        if ! printf '%s\n' "$unit_body" > "$unit_file" 2>/dev/null; then
            RELAY_APPLY_CODE="INTERNAL"; RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
            RELAY_APPLY_MSG="写入单元 $unit_file 失败（旧单元备份在 ${unit_bak:-（无）}）"
            RELAY_APPLY_JSON="$(_relay_apply_render)"
            return 1
        fi
        unit_written="true"
    fi
    RELAY_APPLY_GEN="$(python3 - "$RELAY_APPLY_GEN" "$generated_written" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    d = {}
d["written"] = sys.argv[2] == "true"
try:
    d["bytes"] = int(d.get("bytes") or 0)
except Exception:
    pass
print(json.dumps(d, ensure_ascii=False))
PY
)"

    # ---- 4) reload + 重启 + 轮询（判据 = node start 的稳定 active，不是 systemctl 返回码）
    timeout "$NODE_CTL_TIMEOUT" systemctl daemon-reload >/dev/null 2>&1
    local out rc
    out=$(timeout "$NODE_CTL_TIMEOUT" systemctl restart "$unit" 2>&1); rc=$?
    if (( rc != 0 )); then
        out="$out"$'\n'"$(timeout "$NODE_CTL_TIMEOUT" systemctl enable --now "$unit" 2>&1)"
    fi
    if _node_ctl_wait_state "$unit" active "$NODE_CTL_WAIT_SECS"; then
        systemctl enable "$unit" >/dev/null 2>&1
        RELAY_APPLY_OK="true"; RELAY_APPLY_CODE="OK"
        RELAY_APPLY_APPLIED="true"; RELAY_APPLY_RESTARTED="true"
        RELAY_APPLY_FINAL="${NODE_CTL_STATE:-active}"
        RELAY_APPLY_MSG="中继客户端已重启并确认 active（$unit=${RELAY_APPLY_FINAL}）"
        RELAY_APPLY_JSON="$(_relay_apply_render)"
        return 0
    fi

    # ---- 5) 失败: 收内核原文 → 回滚 → 回滚也要重新确认
    RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
    [[ "$RELAY_APPLY_FINAL" == "unknown" || -z "$RELAY_APPLY_FINAL" ]] \
        && RELAY_APPLY_FINAL="${NODE_CTL_STATE:-unknown}"
    RELAY_APPLY_LOG_TAIL="$(_shunt_journal_tail "$unit")"
    [[ -n "$RELAY_APPLY_LOG_TAIL" ]] || RELAY_APPLY_LOG_TAIL=$(printf '%s\n' "$out" | tail -n 20)
    RELAY_APPLY_KERNEL_ERROR="$(_shunt_fatal_text "$RELAY_APPLY_LOG_TAIL")"
    local fail_msg="apply 后 $unit 没稳定在 active（最终状态: ${RELAY_APPLY_FINAL}）"
    [[ -n "$RELAY_APPLY_KERNEL_ERROR" ]] && fail_msg="$fail_msg。内核原文: ${RELAY_APPLY_KERNEL_ERROR}"
    [[ -z "$RELAY_APPLY_KERNEL_ERROR" ]] \
        && fail_msg="$fail_msg。没有内核 FATAL 原文, 看 log_tail 或 journalctl -u ${unit} -n 50"

    # 坏配置另存一份（证据不丢）
    if [[ "$generated_written" == "true" ]]; then
        mkdir -p "$RELAY_BAK_DIR" 2>/dev/null
        local badcfg="${RELAY_BAK_DIR}/client-relay-failed-$(date +%Y%m%d-%H%M%S)-$$.yaml"
        cp -p -- "$conf" "$badcfg" 2>/dev/null && RELAY_APPLY_FAILED_BAK="$badcfg"
    fi

    if [[ -z "$conf_bak" ]]; then
        # 本来就没有上一份配置 → 没有可回滚的东西: 停掉刚拉起的服务, 不删坏配置(留证据)
        timeout "$NODE_CTL_TIMEOUT" systemctl stop "$unit" >/dev/null 2>&1
        RELAY_APPLY_CODE="APPLY_FAILED"; RELAY_APPLY_ROLLED_BACK="false"
        RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
        RELAY_APPLY_MSG="$fail_msg; 这是第一次下发（没有上一份 client-relay.yaml 可回滚）, 已停掉中继客户端。坏配置已另存: ${RELAY_APPLY_FAILED_BAK:-${conf}}"
        RELAY_APPLY_JSON="$(_relay_apply_render)"
        return 1
    fi

    # 回滚到写前配置（单元也回滚: 单元没有旧版就删掉本次新建的）
    if ! cp -p -- "$conf_bak" "$conf" 2>/dev/null || ! cmp -s -- "$conf_bak" "$conf"; then
        RELAY_APPLY_CODE="ROLLBACK_FAILED"; RELAY_APPLY_ROLLED_BACK="true"
        RELAY_APPLY_MSG="$fail_msg; 回滚失败: 无法把 ${conf_bak} 写回 ${conf}。手工恢复: cp ${conf_bak} ${conf} && systemctl restart ${unit}"
        RELAY_APPLY_JSON="$(_relay_apply_render)"
        return 1
    fi
    if [[ -n "$unit_bak" ]]; then
        cp -p -- "$unit_bak" "$unit_file" 2>/dev/null
    elif [[ "$unit_written" == "true" ]]; then
        rm -f -- "$unit_file" 2>/dev/null
    fi
    timeout "$NODE_CTL_TIMEOUT" systemctl daemon-reload >/dev/null 2>&1
    out=$(timeout "$NODE_CTL_TIMEOUT" systemctl restart "$unit" 2>&1); rc=$?
    if _node_ctl_wait_state "$unit" active "$NODE_CTL_WAIT_SECS"; then
        RELAY_APPLY_CODE="ROLLED_BACK"; RELAY_APPLY_ROLLED_BACK="true"
        RELAY_APPLY_RESTARTED="true"
        RELAY_APPLY_FINAL="${NODE_CTL_STATE:-active}"
        RELAY_APPLY_MSG="$fail_msg; 已用写前备份回滚并确认 active（备份: ${conf_bak}）"
        RELAY_APPLY_JSON="$(_relay_apply_render)"
        return 1
    fi
    RELAY_APPLY_CODE="ROLLBACK_FAILED"; RELAY_APPLY_ROLLED_BACK="true"
    RELAY_APPLY_FINAL="$(_shunt_unit_state "$unit")"
    local rt; rt="$(_shunt_journal_tail "$unit")"
    [[ -n "$rt" ]] && RELAY_APPLY_LOG_TAIL="${RELAY_APPLY_LOG_TAIL}"$'\n'"${rt}"
    RELAY_APPLY_MSG="$fail_msg; 回滚到 ${conf_bak} 后 $unit 仍未 active（最后状态: ${RELAY_APPLY_FINAL}）。手工恢复: cp ${conf_bak} ${conf} && systemctl restart ${unit}; 查日志: journalctl -u ${unit} -n 50"
    RELAY_APPLY_JSON="$(_relay_apply_render)"
    return 1
}

relay_start() {
    # 菜单 6「启动中继客户端」= kctl `server relay apply`（同一状态机, 唯一实现）。
    #   ★ 行为变化: 以前这里用 --no-overwrite 保留手工改过的 client-relay.yaml;
    #     现在 apply 的语义就是"按当前 relay.conf/relay-server.conf 重新生成并下发",
    #     手改的内容会在**先备份**之后被覆盖（备份路径打印在结果里）。
    echo "---------------------- 应用中继配置 ----------------------"
    local rc=0
    relay_apply_core || rc=$?
    case "$rc" in
        0) print_info "${RELAY_APPLY_MSG:-中继配置已应用}" ;;
        2) print_error "${RELAY_APPLY_MSG:-配置不完整, 无法下发}" ;;
        7) print_error "${RELAY_APPLY_MSG:-缺少 systemctl}" ;;
        *)
            print_error "${RELAY_APPLY_MSG:-下发失败}"
            [[ -n "$RELAY_APPLY_KERNEL_ERROR" ]] && print_error "内核原文: ${RELAY_APPLY_KERNEL_ERROR}"
            [[ -n "$RELAY_APPLY_BAK" ]] && print_info "写前备份: ${RELAY_APPLY_BAK}"
            ;;
    esac
    return "$rc"
}

relay_stop() {
    if systemctl is-active --quiet $RELAY_SERVICE; then
        systemctl disable --now $RELAY_SERVICE >/dev/null 2>&1
        print_info "中继客户端已停止"
    else
        print_info "中继客户端未在运行"
    fi
}

relay_status() {
    echo "==================== 中继客户端状态 ===================="
    if systemctl is-active --quiet $RELAY_SERVICE; then
        echo -e "  运行状态: ${GREEN}运行中${PLAIN} (systemd: $RELAY_SERVICE)"
    else
        echo -e "  运行状态: ${RED}未运行${PLAIN}"
    fi
    echo "  服务端: $( [ -f "$RELAY_SERVER_CONF" ] && grep RS_ADDR "$RELAY_SERVER_CONF" | cut -d= -f2 || echo '本机服务端' )"
    echo "  监听映射: $( [ -f "$RELAY_CONF" ] && grep -c . "$RELAY_CONF" || echo 0 ) 条"
    echo "  最近日志:"
    journalctl -u $RELAY_SERVICE --no-pager -n 3 2>/dev/null | tail -3 || echo "  (无日志)"
}

relay_menu() {
    while true; do
        relay_status_short=$(systemctl is-active $RELAY_SERVICE 2>/dev/null)
        if [ "$relay_status_short" = "active" ]; then
            rs_text="${GREEN}运行中${PLAIN}"
        else
            rs_text="${RED}未运行${PLAIN}"
        fi
        echo -e "
  ${GREEN}中继端口映射 (客户端功能: TCP/UDP Forwarding)${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 查看中继映射
  ${GREEN}2.${PLAIN} 添加中继映射
  ${GREEN}3.${PLAIN} 删除中继映射
  ${GREEN}4.${PLAIN} 生成客户端中继配置
  ${GREEN}5.${PLAIN} 配置中继服务端 (IP:端口 + 认证)
  ${GREEN}6.${PLAIN} 启动中继客户端 (= 应用配置 apply: 重新生成 client-relay.yaml 并重启)
  ${GREEN}7.${PLAIN} 停止中继客户端
  ${GREEN}8.${PLAIN} 查看中继客户端状态
  ${GREEN}9.${PLAIN} 测目标可达性 (只读: 本机到中继服务端/目标通不通)
  ${GREEN}10.${PLAIN} 配置中继服务端 (kctl relay server set/show: addr/auth/sni 或从本机节点导入; 改完需 apply)
  ${GREEN}0.${PLAIN} 返回
  ----------------------
  中继客户端: ${rs_text}
  ----------------------"
        read -p "请输入选项 [0-10]: " rc || { echo "输入流已结束(EOF), 退出"; exit 130; }
        case "$rc" in
            0) return ;;
            1) relay_list ;;
            2) relay_add ;;
            3) relay_del ;;
            4) relay_gen_config ;;
            5) relay_server_set ;;
            6) relay_start ;;
            7) relay_stop ;;
            8) relay_status ;;
            9) relay_probe_menu ;;
            10) relay_server_menu ;;
            *) echo -e "${RED}无效的选项 ${rc}${PLAIN}" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}


# =========================================================
# v2.3 信息架构重构: 一级菜单 = 服务端 / 客户端 / 状态与诊断 / 系统与内核
# =========================================================
# 服务端
# =========================================================
# 面板 → kctl 薄调用层（复用同一份实现，不复制第二份逻辑）
#   为什么是"调 kctl"而不是在面板里再写一遍：
#     · 防火墙放行/撤销（ufw / nftables / iptables 三后端识别 + 改前规则集快照 + 改后复查）
#       与 `server certs`（copy|link / stale / 服务用户可读性）的**唯一实现**在 kctl.sh，
#       面板里再写一份必然与它漂移；
#     · kctl 的这两条命令不会回调面板机器入口，所以面板→kctl 不会递归；
#     · 找不到 kctl.sh（老机器只装了面板）时**不假装做了**，给出一条可直接粘贴的命令。
# =========================================================
panel_kctl_bin() {
    local c
    local _sd; _sd="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
    for c in "${PANEL_KCTL:-}" "${_sd:+$_sd/kctl.sh}" "$INSTALL_DIR/kctl.sh" \
             /root/catmi/hy2/kctl.sh /opt/hy2-panel/kctl.sh /usr/local/bin/kctl.sh; do
        [[ -n "$c" && -f "$c" ]] && { printf '%s' "$c"; return 0; }
    done
    c="$(command -v kctl 2>/dev/null)" && [[ -n "$c" ]] && { printf '%s' "$c"; return 0; }
    return 1
}

panel_kctl_run() {  # 其余参数原样交给 kctl（自动补 --json）；输出人读摘要
    local k out rc hint
    hint="kctl.sh server ${*}"
    if ! k=$(panel_kctl_bin); then
        print_error "✗ 本机没找到 kctl.sh（应在 $INSTALL_DIR/kctl.sh）"
        print_info "  这条能力只有一份实现（kctl.sh），面板不另写。装好 kctl.sh 后重试，或直接执行:"
        print_info "    bash kctl.sh ${*}"
        return 7
    fi
    out="$(bash "$k" "$@" --json 2>&1)"; rc=$?
    printf '%s\n' "$out" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
try:
    d = json.loads(raw.splitlines()[-1]) if raw else {}
except Exception:
    print(raw)
    raise SystemExit(0)
ok = d.get("ok")
code = d.get("code") or ""
msg = d.get("message") or ""
print(("  [OK] " if ok else "  [FAIL %s] " % code) + (msg or ("ok" if ok else "失败")))
data = d.get("data")
if isinstance(data, dict):
    def line(label, val):
        if val in (None, "", [], {}):
            return
        print("    %-22s %s" % (label + ":", val))
    line("防火墙后端", data.get("backend") or data.get("backends_active"))
    line("节点/端口", data.get("nodes") and len(data.get("nodes")) or data.get("ports_open_count"))
    line("自动放行规则", data.get("auto_rules"))
    line("证书数", data.get("count"))
    line("落后副本", data.get("stale_count"))
    line("不可读", data.get("unreadable_count"))
    # server relay server show|set: 只打摘要; auth 只报"是否已设置"，绝不回显口令
    line("服务端地址", data.get("addr"))
    line("SNI", data.get("sni"))
    line("认证口令", "已设置" if data.get("auth_set") else "未设置")
    line("关联节点", data.get("node"))
    line("配置文件", data.get("conf_file"))
    line("备份", data.get("backup"))
    # server node export: 四种格式的可复制片段 + 分享链接（kctl 原样给什么就打什么，
    # 面板不生成也不改写配置；敏感值是否完整由 kctl 的 --reveal 决定）
    fmts = data.get("formats")
    if isinstance(fmts, dict):
        for _key, _label in (("hysteria", "hysteria 原生 yaml"), ("mihomo", "mihomo / Clash proxies"),
                             ("sing-box", "sing-box outbounds"), ("xray", "xray 客户端配置")):
            f = fmts.get(_key) or {}
            if f.get("supported") and f.get("config"):
                cfg = f["config"]
                if len(cfg) > 6000:
                    cfg = cfg[:6000] + "\n    ... (太长已截断; 完整内容用 kctl --json)"
                print("\n    ---- %s ----\n%s" % (_label, cfg))
            elif f.get("reason"):
                print("\n    ---- %s: 没生成 (%s) ----" % (_label, f["reason"]))
        _su = (fmts.get("share_url") or {})
        _u = data.get("share_url") or _su.get("share_url") or ""
        print("\n    ---- 分享链接 (hysteria2://, 含完整凭据) ----")
        print(_u if _u else "    没生成: %s" % (_su.get("reason") or "见上面的提示"))
        if data.get("masked") is True:
            print("    注意: 本次是脱敏导出(没加 --reveal)，上面 yaml/JSON 里的 auth 只是前缀占位，连不上")
    # NEED_USER / USER_NOT_FOUND: 把可选用户列出来（只有名字）
    if isinstance(data.get("users"), list) and data["users"]:
        print("    可选用户: %s%s" % ("、".join(str(u) for u in data["users"]),
                                  "（口令在 --reveal 后会出现在输出里）" if data.get("needs_user") else ""))
    if data.get("pending_apply") is True:
        print("    · relay-server.conf 已写但还没生效: 跑一次 apply 才生效"
              "（菜单 6 启动中继客户端 / kctl server relay apply）")
    for n in (data.get("notes") or [])[:6]:
        print("    · %s" % n)
    for n in (data.get("nodes") if isinstance(data.get("nodes"), list) else [])[:8]:
        if isinstance(n, dict) and n.get("name"):
            print("    · 节点 %s: listen=%s 首端口放行=%s 区间全放行=%s"
                  % (n.get("name"), n.get("listen"), n.get("first_port_open"), n.get("hop_range_open")))
    errs = d.get("errors")
    if isinstance(errs, list):
        for e in errs[:6]:
            print("    ! %s" % e)
'
    return "$rc"
}

# 防火墙 / 端口（唯一实现: kctl server firewall*；空闲端口探测: 面板 pick_free_hop_range）
firewall_menu() {
    local fw_port fw_proto fw_comment cnt base proto
    while true; do
        echo -e "
  ${GREEN}防火墙与端口${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 查看防火墙状态 (只读: 后端 + 已放行端口 + 每个节点的首端口/跳跃段是否放行)
  ${GREEN}2.${PLAIN} 放行端口 (按后端自动写规则, 带 pcc-auto-<端口> 标记, 改前先快照)
  ${GREEN}3.${PLAIN} 撤销放行 (只删带 pcc-auto-<端口> 标记的规则, 你自己的规则一条不动)
  ${GREEN}4.${PLAIN} 找连续空闲端口 (只读: 填个数, 自动挑五位数以上且 v4/v6 都能 bind 的区间)
  ${GREEN}0.${PLAIN} 返回
  ----------------------
  提示: 云安全组在主机之外, 面板/kctl 都改不到, 要去云控制台放行 (端口跳跃要整段 UDP)"
        read -p "请输入选项 [0-4]: " fw || { echo "输入被中断, 安全退出"; exit 130; }
        case "$fw" in
            0) return ;;
            1) panel_kctl_run server firewall ;;
            2)
                read -r -p "  端口 (单个端口; 跳跃只放首端口): " fw_port || return 130
                fw_port=$(printf '%s' "$fw_port" | tr -d '[:space:]')
                [[ "$fw_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$fw_port >= 1 && 10#$fw_port <= 65535 )) \
                    || { print_error "端口非法: '$fw_port' (1-65535; 区间请只填首端口)"; continue; }
                read -r -p "  协议 [udp/tcp/both, 默认 udp]: " fw_proto || fw_proto=""
                fw_proto="${fw_proto:-udp}"
                case "$fw_proto" in udp|tcp|both) ;; *) print_error "协议只支持 udp|tcp|both"; continue ;; esac
                read -r -p "  备注 (可选, 写进规则注释便于回收): " fw_comment || fw_comment=""
                ((${#fw_comment} > 60)) && fw_comment="${fw_comment:0:60}"
                if [[ -n "$fw_comment" ]]; then
                    panel_kctl_run server firewall allow --port "$fw_port" --proto "$fw_proto" --comment "$fw_comment"
                else
                    panel_kctl_run server firewall allow --port "$fw_port" --proto "$fw_proto"
                fi ;;
            3)
                read -r -p "  要撤销放行的端口: " fw_port || return 130
                fw_port=$(printf '%s' "$fw_port" | tr -d '[:space:]')
                [[ "$fw_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$fw_port >= 1 && 10#$fw_port <= 65535 )) \
                    || { print_error "端口非法: '$fw_port'"; continue; }
                read -r -p "  协议 [udp/tcp/both, 默认 udp]: " fw_proto || fw_proto=""
                panel_kctl_run server firewall deny --port "$fw_port" --proto "${fw_proto:-udp}" ;;
            4)
                read -r -p "  要连续几个空闲端口 [1-100, 默认 10]: " cnt || cnt=""
                cnt="${cnt:-10}"
                read -r -p "  搜索范围 [默认 10000-65000]: " base || base=""
                base="${base:-10000-65000}"
                read -r -p "  探测协议 [udp/tcp/both, 默认 both]: " proto || proto=""
                proto="${proto:-both}"
                if pick_free_hop_range "$cnt" "$base" "" "$proto"; then
                    local rng; rng=$(printf '%s' "${HOP_PICK_JSON:-}" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
print(d.get("range") or "")' 2>/dev/null)
                    print_ok "✓ 连续 ${cnt} 个空闲端口: ${rng:-未知}"
                    print_info "  用这个区间做端口跳跃: 节点里 listen 写 :${rng}；宿主防火墙只需放行首端口, 云安全组要放行整段 UDP"
                    if [[ -n "$rng" ]]; then
                        print_info "  一键放行首端口: 选 2) 放行端口 → 填 ${rng%%-*}"
                    fi
                else
                    print_error "✗ 找不到连续空闲窗口: ${HOP_PICK_ERR:-原因未知}"
                    print_info "  建议: 提高搜索起点 (如 20000-65000) / 减小个数 / 换一段范围再试"
                fi ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# 证书清单（只读；唯一实现: kctl server certs）
cert_list_menu() {
    panel_kctl_run server certs
    print_info "  说明: copy=副本(续期后可能变旧) / link=直引(源文件更新即生效); stale=true 表示副本已落后于源"
}

# 单节点导出（四类客户端配置 + 分享链接；唯一实现: kctl server node export）
#   与「6 查看某节点的客户端配置 + 分享链接」的区别: 6 是面板自己渲染的一份（够用）;
#   这里给的是"按客户端格式分别生成 + 带 sni/insecure/pinSHA256/ECH 闸门 + 分享 URI"的完整套件,
#   只在装了 kctl.sh 的机器上可用（面板不复制一份渲染逻辑）。
node_export_menu() {
    local n fmt host reveal k out
    n=$(node_pick) || { print_warning "无节点"; return; }
    echo "  导出格式: 1) 全部(默认) 2) hysteria 原生 yaml 3) mihomo/Clash proxies 4) sing-box outbounds 5) 分享链接(URI)"
    read -r -p "选择 [1-5, 默认1]: " fmt || fmt=""
    case "${fmt:-1}" in
        2) fmt="hysteria" ;; 3) fmt="mihomo" ;; 4) fmt="sing-box" ;; 5) fmt="share-url" ;; *) fmt="all" ;;
    esac
    read -r -p "对外地址 (填 IP/域名; 留空=自动: 节点 share.txt > 内核出口源地址 > hostname): " host || host=""
    host=$(printf '%s' "${host:-}" | tr -d '[:space:]')
    read -r -p "凭据明文显示? 1) 脱敏(默认) 2) 完整(--reveal): " reveal || reveal=""
    if ! k=$(panel_kctl_bin); then
        print_error "✗ 本机没找到 kctl.sh（应在 $INSTALL_DIR/kctl.sh）"
        print_info "  这条能力只有一份实现（kctl.sh），面板不另写副本来保证不漂移。"
        print_info "  也可以手工执行: bash kctl.sh server node export --name $n --format $fmt --json"
        return 7
    fi
    # ⚠️ 已知限制（源自 kctl 侧实现，面板不复制一份渲染逻辑，所以这里只提示）：
    #   `server node export` 目前按**单口令** `auth.password` 渲染客户端 auth；
    #   对 `auth.type: userpass` 的多用户节点会渲染出空 auth + 一条"没有 auth.password"的警告。
    #   这种情况请改用 6) 查看该节点的客户端配置，或手填 `auth: 用户名:口令`。
    local _atype
    _atype=$(node_auth_summary "$(node_file "$n")" 2>/dev/null | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("type") or "")
except Exception: print("")' 2>/dev/null)
    if [[ "$_atype" == "userpass" ]]; then
        print_warning "该节点是 userpass 多用户: kctl 导出现在只认单口令 auth.password，导出的 auth 会是空的"
        print_info "  客户端要自己写 auth: 用户名:口令（用户名见 8 或 kctl server auth users list）"
        print_info "  或者改用 6) 查看该节点的客户端配置（面板自己渲染的那份）"
    fi
    local -a _a=(server node export --name "$n" --format "$fmt")
    [[ -n "$host" ]] && _a+=(--host "$host")
    [[ "${reveal:-1}" == "2" ]] && _a+=(--reveal)
    out="$(bash "$k" "${_a[@]}" --json 2>&1)"
    printf '%s\n' "$out" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
try:
    d = json.loads(raw.splitlines()[-1]) if raw else {}
except Exception:
    print(raw); raise SystemExit(0)
if not d.get("ok"):
    print("  ✗ [%s] %s" % (d.get("code") or "", d.get("message") or "导出失败"))
    raise SystemExit(0)
data = d.get("data") or {}
fmts = data.get("formats") or {}
print("  ✓ %s" % (d.get("message") or "ok"))
print("    节点: %s  对外: %s:%s" % (data.get("name"), data.get("host"), data.get("port")))
if data.get("hop", {}).get("enabled"):
    print("    端口跳跃: %s" % (data.get("hop") or {}).get("range"))
for w in (data.get("warnings") or [])[:8]:
    print("    ! %s" % w)
for key, label in (("hysteria", "hysteria 原生 yaml"), ("mihomo", "mihomo / Clash proxies"),
                   ("sing-box", "sing-box outbounds"), ("share_url", "分享链接 (hysteria2://)")):
    f = fmts.get(key) or {}
    if key == "share_url":
        u = data.get("share_url") or f.get("share_url") or ""
        if u:
            print("\n  ---- %s ----\n%s" % (label, u))
        else:
            print("\n  ---- %s: 生成不了 (%s) ----" % (label, f.get("reason") or "见 kctl 提示"))
        continue
    if f.get("supported") and f.get("config"):
        if len(f["config"]) > 4000:
            print("\n  ---- %s (截断, 完整请用 kctl --json) ----\n%s\n... (truncated)" % (label, f["config"][:4000]))
        else:
            print("\n  ---- %s ----\n%s" % (label, f["config"]))
    elif f.get("reason"):
        print("\n  ---- %s: 不支持 (%s) ----" % (label, f["reason"][:200]))
    # 没生成、也没原因的（本次 --format 没点它）就不打印，免得看起来像"这个格式不支持"
print("\n  提示: 分享链接里有完整凭据, 别贴到公开的地方; ECH 不是访问控制（不带 ECH 的客户端照样能连, 只是 SNI 明文）")
'
}

# 单节点导出/分享（**唯一实现** = kctl `server node export`；这里是 panel_kctl_run 薄封装）
#   与 9) 的区别：这里把"格式 / 是否暴露凭据 / 用哪个用户"都问全，并额外支持
#     auth.type: userpass 的多用户节点（先列用户名，再 kctl --user <名> 导出；
#     不选用户时 kctl 会返回 NEED_USER + users[]，不会给一份空的 auth: ""）。
#   输出是**可直接复制**的片段/URI；敏感值默认打码，选 2 才带 --reveal。
node_export_share_menu() {
    local n fmt host reveal user summary atype users
    n=$(node_pick) || { print_warning "无节点"; return; }
    summary="$(node_auth_summary "$(node_file "$n")" 2>/dev/null)"
    atype="$(printf '%s' "$summary" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("type") or "password")
except Exception:
    print("password")' 2>/dev/null)"
    users="$(printf '%s' "$summary" | python3 -c '
import json, sys
try:
    print("、".join(str(u) for u in (json.load(sys.stdin).get("users") or [])))
except Exception:
    print("")' 2>/dev/null)"

    echo "  导出格式: 1) 全部(默认) 2) hysteria 原生 yaml 3) mihomo/Clash 4) sing-box 5) xray 6) 只给分享链接"
    read -r -p "选择 [1-6, 默认1]: " fmt || fmt=""
    case "${fmt:-1}" in
        2) fmt="hysteria" ;; 3) fmt="mihomo" ;; 4) fmt="sing-box" ;;
        5) fmt="xray" ;; 6) fmt="share-url" ;; *) fmt="all" ;;
    esac
    read -r -p "  对外地址 (IP/域名; 留空=自动): " host || host=""
    host=$(printf '%s' "${host:-}" | tr -d '[:space:]')
    read -r -p "  凭据: 1) 脱敏(默认, 只留前缀) 2) 完整(--reveal, 别外传): " reveal || reveal=""
    user=""
    if [[ "$atype" == "userpass" ]]; then
        print_info "  该节点是多用户认证 (auth.userpass)，现有用户: ${users:-无}"
        read -r -p "  用哪个用户导出 (必填; 留空则让 kctl 返回 NEED_USER 并列出现有用户): " user || user=""
        user=$(printf '%s' "${user:-}" | tr -d '[:space:]')
    fi
    local -a _a=(server node export --name "$n" --format "$fmt")
    [[ -n "$host" ]] && _a+=(--host "$host")
    [[ -n "$user" ]] && _a+=(--user "$user")
    [[ "${reveal:-1}" == "2" ]] && _a+=(--reveal)
    panel_kctl_run "${_a[@]}"
    print_info "  上面就是可直接复制的片段/URI；默认脱敏，选 2) 才是能直接跑的完整凭据（别贴到公开的地方）"
}

# 中继目标可达性（只读；唯一实现: kctl server relay probe）
relay_probe_menu() {
    local h p proto
    relay_server_info 2>/dev/null || true
    local defh="${RS_ADDR:-}" defp=""
    [[ "$defh" == *:* && "$defh" != *:*:* ]] && { defp="${defh##*:}"; defh="${defh%%:*}"; }
    [[ "$defh" == \[*\]:* ]] && { defp="${defh##*]:}"; defh="${defh#[}"; defh="${defh%]}"; }
    read -r -p "  目标主机 [${defh:-中继服务端地址}]: " h || return 130
    h="${h:-$defh}"
    [[ -n "$h" ]] || { print_error "目标主机不能为空"; return 1; }
    read -r -p "  目标端口 [${defp:-443}]: " p || p=""
    p="${p:-${defp:-443}}"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] || { print_error "端口非法: '$p'"; return 1; }
    read -r -p "  协议 [tcp/udp, 默认 tcp]: " proto || proto=""
    panel_kctl_run server relay probe --host "$h" --port "$p" --proto "${proto:-tcp}"
}

# 配置中继服务端（**唯一实现** = kctl `relay server set|show`；panel_kctl_run 薄封装）
#   面板不再自己 cat > relay-server.conf（那是第二份实现，会跟 kctl 的备份/原子写/幂等漂移）。
#   ● show 先看当前值（认证只回 auth_set，不回显口令）；
#   ● "从本机节点导入" 走 kctl `--from-node N`（自动抄 127.0.0.1:首端口 / auth.password / 证书 SAN）；
#   ● 保存后 relay-server.conf 不会自动生效：要 apply（菜单 6 / kctl server relay apply）。
#   ● userpass 多用户节点：中继服务端导入只认单口令 auth.password，这里明确提示改用手动填写。
one_click_deploy() {
    print_title "一键部署 Hysteria2"
    # 1) 内核
    if [[ ! -x /usr/local/bin/hysteria ]]; then
        print_info "未检测到 hysteria 内核, 开始安装..."
        if ! bash <(curl -fsSL --max-time 120 https://get.hy2.sh/); then
            print_error "内核安装失败"; return 1
        fi
    else
        print_ok "内核已安装: $(/usr/local/bin/hysteria version 2>/dev/null | grep -i version | head -1)"
    fi
    # 2) 默认节点。官方安装器留下的样本 config.yaml 不是真节点:
    #    以前见文件就跳过创建 → 校验必失败、服务起不来, 还打印"部署完成"。
    local cfg="${HY2_ETC}/config.yaml" created=false
    if [[ -f "$cfg" ]] && ! hy2_placeholder_config "$cfg"; then
        print_info "默认节点已存在, 跳过创建"
    else
        if [[ -f "$cfg" ]]; then
            local bak="${cfg}.placeholder-bak-$(date +%Y%m%d%H%M%S)"
            mv "$cfg" "$bak" || { print_error "样本配置备份失败: $cfg"; return 1; }
            print_info "检测到官方安装器样本配置 (占位域名, 非真节点), 已备份到 $bak"
        fi
        # 端口: 443 空闲就用 443; 被占 (如同机已有其它服务) 自动挑空闲高位端口,
        # 不硬撞。判定同时看 ss 监听与其它节点 yaml 的 listen。
        local port=443 tries=0
        while (( tries < 50 )); do
            if ! ss -ulnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$" \
               && ! grep -hs '^listen:' "${HY2_ETC}"/*.yaml 2>/dev/null | grep -qE "[:\"]${port}[\"-]|:${port}$"; then
                break
            fi
            port=$((RANDOM % 10001 + 10000)); tries=$((tries+1))
        done
        print_info "创建默认节点 (端口 $port, 自签证书, salamander 随机密码, BBR, masquerade bing.com)"
        MASQ_DOMAIN="bing.com"
        MASQ_TYPE="proxy"
        OBFS_PASSWORD="$(openssl rand -base64 16)"
        OBFS_TYPE="salamander"
        PORT="$port"
        HOP_RANGE=""; LISTEN_HOST=""
        SRV_CONGESTION="bbr"; SRV_BBR_PROFILE="standard"
        SRV_BW_UP=""; SRV_BW_DOWN=""; SRV_IGNORE_CBW=false; SRV_DISABLE_LOSSCOMP=false
        AUTH_PASSWORD="$(openssl rand -base64 16)"
        ECH_ENABLED=false; ECH_PEM=""
        SPEED_TEST=false; REALM_URI=""; REALM_STUN=""; DISABLE_UDP=false
        UDP_IDLE_TIMEOUT=""; RESOLVER=""; SNIFF=false
        MIMIC_ENABLED=false; MIMIC_INTERFACE="eth0"
        QUIC_MAX_IDLE_TIMEOUT="30s"; QUIC_DISABLE_PMTU=false
        ensure_node_dirs
        gen_selfsigned_cert "$MASQ_DOMAIN" >/dev/null 2>&1 \
            || { print_error "自签证书生成失败"; return 1; }
        create_server_config "$cfg" || { print_error "配置生成失败"; return 1; }
        created=true
        print_ok "默认节点配置已生成 (端口 $port)"
    fi
    # 3) 校验 + 启动: 失败如实报失败并返回 1, 不再假报"部署完成"
    if ! validate_node_cfg "$cfg"; then
        print_error "配置校验失败, 部署未完成 (修正后可在 多节点管理 里启动)"
        return 1
    fi
    systemctl daemon-reload 2>/dev/null
    systemctl enable hysteria-server.service >/dev/null 2>&1
    if ! hy2_unit_ctl_checked hysteria-server.service restart; then
        print_error "服务启动失败, 请检查 journalctl -u hysteria-server"
        return 1
    fi
    sleep 1
    if ! systemctl is-active --quiet hysteria-server.service 2>/dev/null; then
        print_error "服务启动后未保持 active, 请检查 journalctl -u hysteria-server"
        return 1
    fi
    print_ok "服务已启动"
    # 4) 导出客户端配置/分享链接 + 输出连接信息
    ensure_node_dirs
    SERVER_PUBLIC_IP_CUSTOM=""
    node_export_client default >/dev/null 2>&1 || true
    echo ""
    print_info "部署完成。默认节点配置: $cfg (listen/masquerade 以该文件为准)"
    if [[ -f "${NODES_OUT_DIR}/default/share.txt" ]]; then
        print_info "客户端配置: ${NODES_OUT_DIR}/default/client.yaml"
        print_info "分享链接  : ${NODES_OUT_DIR}/default/share.txt (节点管理 → 6 也可查看)"
    else
        print_info "客户端分享链接请在 节点管理 → 导出 中获取"
    fi
    systemctl status hysteria-server.service --no-pager 2>/dev/null | head -5
    return 0
}

realms_menu() {
    while true; do
        echo -e "
  ${GREEN}Realms P2P 中转${PLAIN} (无公网 IP 场景)
  ----------------------
  介绍服务器 = 公网 VPS (介绍人, 不转发流量)
  服务端     = 无公网 IP 的 HY2 服务端 (注册 realm)
  客户端     = 通过 realm 连接服务端
  ----------------------
  ${GREEN}1.${PLAIN} 部署 rendezvous 介绍服务  (先做这步, 拿到 realm:// 链接)
  ${GREEN}2.${PLAIN} 创建 Realms 服务节点   (粘贴介绍服务器链接, 生成节点)
  ${GREEN}3.${PLAIN} 导出客户端配置/链接     (复制到客户端导入)
  ${GREEN}4.${PLAIN} 说明与防呆提示
  ${GREEN}0.${PLAIN} 返回
  ----------------------
  流程: 部署介绍服务 → 复制 rendezvous 链接 → 创建服务节点 → 导出客户端链接 → 客户端导入使用
  注意: 对称 NAT 无法打洞 (见说明 4); TLS 必须用 pinSHA256; 公共 rendezvous 仅测试"
        read -p "请输入选项 [0-4]: " rc || { echo "输入被中断, 安全退出"; exit 130; }
        case "$rc" in
            0) return ;;
            1) realms_deploy_rendezvous ;;
            2) realms_create_node ;;
            3) realms_export_client ;;
            4) realms_help ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

realms_deploy_rendezvous() {
    print_title "部署 Realms Rendezvous 介绍服务"
    print_info "rendezvous 是介绍服务, 不转发流量, 仅帮助双方互相认识"
    print_info "推荐自建 (生产): https://github.com/apernet/hysteria-realm-server"
    print_info "公共 rendezvous (仅测试): realm.hy2.io , token: public (无 SLA)"
    echo ""
    print_warning "自建步骤:"
    echo "  1) 在公网 VPS 上 clone hysteria-realm-server"
    echo "  2) 按 README 部署, 监听 443 (HTTPS) 或 80 (HTTP, 仅开发)"
    echo "  3) 设置强 token (如 my-secret-token-abc123)"
    echo "  4) 确保防火墙开放 443/80 (由独立防火墙项目负责)"
    echo ""
    # 生成 rendezvous 链接模板
    local rv_host rv_token
    rv_host=$(safe_read "Rendezvous 介绍服务器主机 (域名或 IP)" "")
    [[ -z "$rv_host" ]] && { print_error "主机不能为空"; return; }
    rv_token=$(safe_read "Rendezvous token" "public")
    local template="realm://${rv_token}@${rv_host}/"
    echo ""
    print_ok "Rendezvous 链接模板 (复制到服务端):"
    echo "  ${template}<realm-name>"
    echo ""
    print_info "服务端创建节点时, 将此链接粘贴到 'Rendezvous 链接' 提示"
    print_info "realm-name 由 B 服务器自行选择 (6-64 字符)"
}

realms_create_node() {
    print_title "创建 Realms 服务节点 (服务端)"
    print_warning "Realms 模式: 服务端无公网 IP, 通过 rendezvous 介绍"
    print_warning "TLS 无法按域名验证, 推荐自签证书 + pinSHA256"
    echo ""
    # 1. 输入 rendezvous 介绍服务器的链接
    local rv_link rv_name
    printf "粘贴 Rendezvous 链接 (格式: realm://token@host/): "
    read -r rv_link
    rv_link=$(echo "$rv_link" | tr -d '[:space:]')
    [[ -z "$rv_link" ]] && { print_error "链接不能为空"; return; }
    # 解析链接
    if ! [[ "$rv_link" =~ ^realm(\+http)?://[^@]+@[^/]+/?$ ]]; then
        print_error "链接格式非法, 应为 realm://token@host/ 或 realm+http://token@host/"
        return
    fi
    # 提取 token 和 host
    local rv_token rv_host
    rv_token=$(echo "$rv_link" | sed -E 's#realm(\+http)?://([^@]+)@.*##')
    rv_host=$(echo "$rv_link" | sed -E 's#realm(\+http)?://[^@]+@([^/]+)/?##')
    print_info "Rendezvous 主机: $rv_host"
    print_info "Rendezvous token: $rv_token"

    # 2. Realm 名称
    rv_name=$(safe_read "Realm 名称 (6-64 字符, 字母/数字/-/_)" "")
    if ! [[ "$rv_name" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{5,63}$ ]]; then
        print_error "Realm 名称非法: 必须 6-64 字符, 以字母/数字开头, 仅含字母/数字/-/_"
        return
    fi
    local realm_uri="realm://${rv_token}@${rv_host}/${rv_name}"
    print_info "Realm URI: $realm_uri"

    # 3. STUN
    local stun; stun=$(safe_read "STUN 服务器 (逗号分隔, 留空用默认)" "")
    # 4. 节点名称
    printf "节点名称 (默认 realm-node): "; read -r name
    name=$(sanitize_node_name "${name:-realm-node}")
    local sf; sf=$(node_file "$name")
    [[ -f "$sf" ]] && { print_error "节点 $name 已存在"; return; }

    # 5. 证书 (自签推荐)
    MASQ_DOMAIN="bing.com"
    select_masq_domain
    ask_cert "$MASQ_DOMAIN"
    local ncert="$CERT_PATH" nkey="$KEY_PATH"
    if [[ "$CERT_TRUSTED" != "true" ]]; then
        ncert="${HY2_ETC}/server-${name}.crt"
        nkey="${HY2_ETC}/server-${name}.key"
        gen_node_selfsigned_cert "$name" "$CERT_DOMAIN" || { print_error "自签证书生成失败"; return; }
        CERT_PATH="$ncert"; KEY_PATH="$nkey"; CERT_TRUSTED=false
    fi
    local nauth
    nauth=$(openssl rand -base64 16)

    # 6. 全局设置
    REALM_URI="$realm_uri"
    REALM_STUN="$stun"
    MASQ_TYPE="proxy"
    OBFS_PASSWORD=""
    OBFS_TYPE="salamander"
    ECH_ENABLED=false; ECH_PEM=""
    AUTH_PASSWORD="$nauth"
    PORT="443"
    create_server_config "$sf" || { print_error "配置写入失败"; return; }
    print_ok "节点 $name 已创建 (Realms 模式)"
    print_info "Realm URI: $realm_uri"
    mkdir -p "${NODES_OUT_DIR}/${name}" 2>/dev/null
    echo "$realm_uri" > "${NODES_OUT_DIR}/${name}/realm_uri.txt"
    echo "$AUTH_PASSWORD" > "${NODES_OUT_DIR}/${name}/auth.txt"
    echo "$CERT_PATH" > "${NODES_OUT_DIR}/${name}/cert.txt"
    echo "$KEY_PATH" > "${NODES_OUT_DIR}/${name}/key.txt"
    print_info "运行 hysteria cert 查看 pinSHA256, 然后在 导出客户端 中获取客户端配置"

    # STUN
    local stun; stun=$(safe_read "STUN 服务器 (逗号分隔, 留空用默认)" "")
    # 节点名称
    printf "节点名称 (默认 realm-node): "; read -r name
    name=$(sanitize_node_name "${name:-realm-node}")
    local sf; sf=$(node_file "$name")
    [[ -f "$sf" ]] && { print_error "节点 $name 已存在"; return; }

    # 证书 (自签推荐)
    MASQ_DOMAIN="bing.com"
    select_masq_domain
    ask_cert "$MASQ_DOMAIN"
    local ncert="$CERT_PATH" nkey="$KEY_PATH"
    if [[ "$CERT_TRUSTED" != "true" ]]; then
        ncert="${HY2_ETC}/server-${name}.crt"
        nkey="${HY2_ETC}/server-${name}.key"
        gen_node_selfsigned_cert "$name" "$CERT_DOMAIN" || { print_error "自签证书生成失败"; return; }
        CERT_PATH="$ncert"; KEY_PATH="$nkey"; CERT_TRUSTED=false
    fi
    local nauth nport
    nauth=$(openssl rand -base64 16)
    nport=""  # Realms 不需要端口

    # 全局设置
    REALM_URI="$realm_uri"
    REALM_STUN="$stun"
    MASQ_TYPE="proxy"
    OBFS_PASSWORD=""
    OBFS_TYPE="salamander"
    ECH_ENABLED=false; ECH_PEM=""
    AUTH_PASSWORD="$nauth"
    PORT="443"
    create_server_config "$sf" || { print_error "配置写入失败"; return; }
    print_ok "节点 $name 已创建 (Realms 模式)"
    print_info "Realm URI: $realm_uri"
    print_info "请运行 hysteria cert 查看 pinSHA256, 然后在 导出客户端 中获取客户端配置"
    # 保存 realm info for export
    echo "$realm_uri" > "${NODES_OUT_DIR}/${name}/realm_uri.txt" 2>/dev/null
    mkdir -p "${NODES_OUT_DIR}/${name}" 2>/dev/null
    echo "$realm_uri" > "${NODES_OUT_DIR}/${name}/realm_uri.txt"
}

realms_export_client() {
    print_title "导出客户端配置 (Realms)"
    local n; n=$(node_pick) || { print_warning "无节点"; return; }
    local uf; uf=$(node_file "$n")
    [[ -f "$uf" ]] || { print_error "节点文件不存在"; return; }
    local realm_uri; realm_uri=$(cat "${NODES_OUT_DIR}/${n}/realm_uri.txt" 2>/dev/null)
    [[ -z "$realm_uri" ]] && { print_error "该节点不是 Realms 模式 (无 realm_uri)"; return; }
    local pw; pw=$(cat "${NODES_OUT_DIR}/${n}/auth.txt" 2>/dev/null)
    [[ -z "$pw" ]] && pw=$(awk '/^  password:/{print $2; exit}' "$uf")
    local crt; crt=$(cat "${NODES_OUT_DIR}/${n}/cert.txt" 2>/dev/null)
    [[ -z "$crt" ]] && crt="${HY2_ETC}/server-${n}.crt"
    local pin; pin=$(openssl x509 -in "$crt" -outform der 2>/dev/null | sha256sum | awk '{print toupper($1)}' | sed 's/../&:/g;s/:$//')
    local rv_host rv_token rv_name
    rv_token=$(echo "$realm_uri" | sed -E 's#realm://([^@]+)@.*#\1#')
    rv_host=$(echo "$realm_uri" | sed -E 's#realm://[^@]+@([^/]+)/.*#\1#')
    rv_name=$(echo "$realm_uri" | sed -E 's#.*/##')
    echo ""
    print_info "=== 客户端配置 (复制到客户端保存为 client.yaml) ==="
    echo "server: ${realm_uri}"
    echo "auth: ${pw}"
    echo "tls:"
    echo "  sni: ${rv_host}"
    echo "  insecure: true"
    [[ -n "$pin" ]] && echo "  pinSHA256: ${pin}"
    echo "socks5:"
    echo "  listen: 127.0.0.1:1080"
    echo ""
    print_info "=== 一键导入链接 (客户端 Realms 导入) ==="
    echo "realms://${rv_token}@${rv_host}/${rv_name}?auth=$(python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))" "$pw")\&insecure=1\&pin=${pin}"
    echo ""
    print_warning "Realms 模式下, CC 需将以上 yaml 保存为 client.yaml, 然后运行: hysteria client -c client.yaml"
    print_info "或在客户端菜单 → 节点导入 → 选择 Realms 导入, 粘贴以上链接"
}

realms_help() {
    print_title "Realms P2P 使用说明"
    echo ""
    echo "=== 什么是 Realms P2P? ==="
    echo "Realms 是 Hysteria2 的 P2P 模式, 适用于服务端没有公网 IP 的场景。"
    echo "介绍服务器 (rendezvous) 只做'介绍', 不转发流量。"
    echo "服务端与客户端通过 UDP 打洞直接连接, 流量不经过介绍服务器。"
    echo ""
    echo "=== 三种角色 ==="
    echo "  介绍服务器 = 公网 VPS (运行 rendezvous 服务, 仅介绍, 不转发流量)"
    echo "  服务端     = 无公网 IP 的 HY2 服务端 (注册 realm, 提供代理)"
    echo "  客户端     = 通过 realm 连接服务端"
    echo ""
    echo "=== 对称 NAT 无法打洞 是什么意思? ==="
    echo "  UDP 打洞需要双方都能发现自己的公网 UDP 地址并互相发送。"
    echo "  对称 NAT (Symmetric NAT) 为每个目标分配不同的外部端口,"
    echo "  导致双方无法互相到达, 打洞失败。"
    echo "  这是 UDP 打洞的固有限制, 不是 Hysteria 的 bug。"
    echo "  如果你的网络是对称 NAT, Realms 不可用, 请用传统中转。"
    echo ""
    echo "=== 公共 vs 自建 rendezvous ==="
    echo "  公共 (realm.hy2.io, token=public):"
    echo "    - Hysteria 项目提供的免费服务, 无 SLA"
    echo "    - 仅用于测试, 可能下线/限流/被屏蔽"
    echo "    - 所有 realm 名称公开可见, 无隐私"
    echo "  自建 (推荐生产):"
    echo "    - 你控制 uptime、限流、日志"
    echo "    - 用强 token, 只有知道 token 的人才能注册/连接"
    echo "    - 参考: https://github.com/apernet/hysteria-realm-server"
    echo ""
    echo "=== TLS 说明 ==="
    echo "  Realms 模式下客户端无法按域名验证服务端证书"
    echo "  (连接的是 rendezvous 返回的 IP, 不是域名)"
    echo "  解决方法:"
    echo "    1) 自签证书 + pinSHA256 (运行 hysteria cert 生成)"
    echo "    2) 真实 CA 证书 + tls.sni 覆盖"
    echo "    3) 仅自建 rendezvous 时, 为 rendezvous 主机名签发证书"
    echo ""
    echo "=== 故障排查 ==="
    echo "  1) HYSTERIA_LOG_LEVEL=debug 运行双方, 附日志"
    echo "  2) 检查 NAT 类型 (对称 NAT 无法打洞)"
    echo "  3) 检查 STUN 是否可达"
    echo "  4) 检查 rendezvous 是否可达 (TCP 443/80)"
    echo "  5) 检查 TLS 配置 (pinSHA256 是否匹配)"
    echo ""
    echo "=== 如果 Realms 不可用 (对称 NAT) ==="
    echo "  使用传统中转: 介绍服务器运行 HY2 服务端, 服务端作为客户端连接并开启 relay"
}
server_menu() {
    local mode node addr auth sni atype
    echo "  == 当前中继服务端配置 =="
    panel_kctl_run server relay server show
    echo "  1) 从本机服务端节点导入 (自动填 地址+认证+SNI，并记下节点名好抄 obfs/ECH/跳跃)"
    echo "  2) 手动填写 (addr / auth / sni；直接回车=保留原值)"
    read -r -p "选择 [1/2, 默认1]: " mode || mode="1"
    case "${mode:-1}" in
        1)
            node=$(node_pick) || { print_warning "无节点"; return; }
            atype="$(node_auth_summary "$(node_file "$node")" 2>/dev/null | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("type") or "password")
except Exception:
    print("password")' 2>/dev/null)"
            if [[ "$atype" == "userpass" ]]; then
                print_warning "该节点是 userpass 多用户：中继服务端导入只认单口令 auth.password"
                print_info "  请改选 2) 手动填写，认证填成『用户名:口令』（用户名见 kctl server auth users list）"
                return 1
            fi
            panel_kctl_run server relay server set --from-node "$node" ;;
        2)
            read -r -p "  服务端地址 (IP:端口, 如 1.2.3.4:16680；留空=保留): " addr || addr=""
            read -r -p "  认证口令 (留空=保留；userpass 节点填 用户名:口令): " auth || auth=""
            read -r -p "  SNI 域名 (伪装域名，可空): " sni || sni=""
            if [[ -z "$addr" && -z "$auth" && -z "$sni" ]]; then
                print_error "addr / auth / sni 至少要填一个"
                return 1
            fi
            local -a _a=(server relay server set)
            [[ -n "$addr" ]] && _a+=(--addr "$addr")
            [[ -n "$auth" ]] && _a+=(--auth "$auth")
            [[ -n "$sni" ]] && _a+=(--sni "$sni")
            panel_kctl_run "${_a[@]}" ;;
        *) print_error "无效的选项" >&2; return 1 ;;
    esac
    print_info "  提示: relay-server.conf 改完**不会自动生效** —— 需 apply 一次"
    print_info "    菜单 6 启动中继客户端（或 kctl server relay apply）才重新生成 client-relay.yaml 并重启单元"
}


# 按预设安装（无交互 install-preset.sh 的终端入口）
#   - 档位清单来自 install-preset.sh 自己的 --list-profiles（面板不维护第二份组合表）；
#   - 空回车 = recommended（与 PCC / 契约默认一致）；q = 取消；
#   - 显式 </dev/null：install-preset.sh 本身不读 stdin，这里再兜一层，避免面板终端被下游脚本读走；
#   - 不加 --json：人类菜单要读日志，JSON 只给 PCC / CI；
#   - 不在这里 pause：server_menu 每轮末尾已有「按回车键继续...」。
preset_install_menu() {
    local ips="$INSTALL_DIR/install-preset.sh" p
    if [[ ! -f "$ips" ]]; then
        print_error "找不到 $ips（进服务端菜单会自动补齐；也可重跑面板或手动放置分发文件）"
        return 0
    fi
    echo "  档位: minimal / recommended / loopback / full（完整清单: bash $ips --list-profiles）"
    read -r -p "请选择档位（回车=recommended；q=取消）: " p \
        || { echo "  输入被中断，已取消"; return 0; }
    case "$p" in
        q|Q) echo "  已取消"; return 0 ;;
        "") p=recommended ;;
    esac
    bash "$ips" --profile "$p" </dev/null
    local rc=$?
    ((rc == 0)) || print_warning "install-preset 退出码 $rc（见上面的错误信息）"
    return 0
}

server_menu() {
    # 进服务端菜单时补齐无交互预设安装产物（全新装机/整机重装后 install-preset.sh
    # 必须在安装根，PCC 的"按预设安装"才找得到）。已就位时零网络、零写入；失败只
    # warn，绝不挡菜单。不进 main 的 client 分支，机器入口(kctl)也不走这里。
    hy2_sync_dist_files || true
    while true; do
        echo -e "
  ${GREEN}服务端${PLAIN} (这台机器开放的 HY2 入口)
  ----------------------
  ${GREEN}1.${PLAIN} 多节点管理  (列表 / 新增 / 启停 / 删除 / 导出 / 修改)
  ${GREEN}2.${PLAIN} 服务端日志
  ${GREEN}3.${PLAIN} 服务管理
  ${GREEN}4.${PLAIN} 查看客户端配置 (Clash / 分享链接)
  ${GREEN}5.${PLAIN} 分流管理 (ACL / 出站)
  ${GREEN}6.${PLAIN} 防火墙与端口 (查看/放行/撤销 + 找空闲端口)
  ${GREEN}7.${PLAIN} 按预设安装 (install-preset.sh · profile 一整套)
  ${GREEN}8.${PLAIN} 流量统计 (trafficStats 开关/状态)
  ${GREEN}9.${PLAIN} 一键部署 (安装内核 + 默认节点 + 启动)
  ${GREEN}10.${PLAIN} Realms P2P 中转 (无公网 IP 场景)
  ${GREEN}11.${PLAIN} WARP 管理 (warp-core 可选增强: 标记/域名/落地出口)
  ${GREEN}0.${PLAIN} 返回
  ----------------------
  (整机初始化 / 重装 默认节点 在 4.系统与内核 → 3)"
        read -p "请输入选项 [0-11]: " sm || { echo "输入被中断, 安全退出"; exit 130; }
        case "$sm" in
            0) return ;;
            1) node_menu ;;
            2) server_logs ;;
            3) server_ctl_menu ;;
            4) client_menu ;;
            5) shunt_menu ;;
            6) firewall_menu ;;
            7) preset_install_menu ;;
            8) traffic_stats_menu ;;
            9) one_click_deploy ;;
            10) realms_menu ;;
            11) warp_menu ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# 服务管理 (范围明示)
server_ctl_menu() {
    echo -e "
  ${GREEN}服务管理${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 默认节点 启动 / 停止 / 重启
  ${GREEN}2.${PLAIN} 指定节点 启动 / 停止 / 重启
  ${GREEN}3.${PLAIN} 重启全部节点
  ${GREEN}0.${PLAIN} 返回"
    read -p "请输入选项 [0-3]: " sm2 || { echo "输入被中断, 安全退出"; exit 130; }
    case "$sm2" in
        1)
            echo "  1) 启动  2) 停止  3) 重启"
            read -p "选择: " op2 || op2=""
            case "$op2" in
                1) hy2_unit_ctl_checked hysteria-server.service start && print_ok "✓ 默认节点已启动" ;;
                2) systemctl stop hysteria-server.service && print_ok "✓ 默认节点已停止" ;;
                3) hy2_unit_ctl_checked hysteria-server.service restart && print_ok "✓ 默认节点已重启" ;;
            esac ;;
        2)
            local sn; sn=$(node_pick) || { print_warning "无节点"; return; }
            local un="hysteria-server@${sn}.service"
            [[ "$sn" == "default" ]] && un="hysteria-server.service"
            echo "  1) 启动  2) 停止  3) 重启"
            read -p "选择: " op3 || op3=""
            case "$op3" in
                1) hy2_unit_ctl_checked "${un}" start && print_ok "✓ ${sn} 已启动" ;;
                2) systemctl stop "${un}" && print_ok "✓ ${sn} 已停止" ;;
                3) hy2_unit_ctl_checked "${un}" restart && print_ok "✓ ${sn} 已重启" ;;
            esac ;;
        3)
            local un
            while IFS= read -r un; do
                [[ "$un" =~ ^hysteria- ]] || continue
                # 只重启运行中的, 停着的不拉起; 逐个过配置校验门禁
                systemctl is-active -q "$un" 2>/dev/null || continue
                hy2_unit_ctl_checked "$un" restart 2>/dev/null && print_info "  已重启: $un" || print_warning "  未重启 (校验未过或失败): $un"
            done < <(systemctl list-units "hysteria-server*" --type=service --no-legend 2>/dev/null | awk '{print $1}')
            print_ok "✓ 运行中节点已重启" ;;
    esac
}

# 修改节点配置 → default 走 modify_config; 其它节点如实说明
server_edit_config() {
    local sn; sn=$(node_pick) || { print_warning "无节点"; return; }
    if [[ "$sn" == "default" ]]; then
        modify_config
    else
        print_warning "『修改配置』目前只支持默认节点 (default)。"
        print_info "节点 ${sn}: 可手工编辑 /etc/hysteria/${sn}.yaml, 然后在 1.服务端→2.多节点管理→3.节点→5 配置验证; 分享链接用 2→5 重新导出。"
    fi
}

# 状态与诊断
diag_menu() {
    while true; do
        echo -e "
  ${GREEN}状态与诊断${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 总状态
  ${GREEN}2.${PLAIN} 服务端状态 (节点列表)
  ${GREEN}3.${PLAIN} 客户端状态
  ${GREEN}4.${PLAIN} 网络健康检查
  ${GREEN}5.${PLAIN} 系统服务检查
  ${GREEN}0.${PLAIN} 返回
  ----------------------"
        read -p "请输入选项 [0-5]: " dm || { echo "输入被中断, 安全退出"; exit 130; }
        case "$dm" in
            0) return ;;
            1) show_status_overview ;;
            2) node_list ;;
            3) client_status ;;
            4)
                if command -v hysteria >/dev/null 2>&1; then client_health; else print_warning "本机未安装客户端内核, 无法做隧道健康检查"; fi ;;
            5)
                systemctl --failed --no-legend 2>/dev/null | head -10
                systemctl --failed --no-legend 2>/dev/null | wc -l | xargs -I{} echo "  失败的 systemd 服务数: {}" ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# ========= WARP 管理 (warp-core 可选增强, 唯一实现 src/warp.py) =========
hy2_warp_py() {
    local d
    d="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
    if [[ -f "$INSTALL_DIR/src/warp.py" ]]; then printf '%s' "$INSTALL_DIR/src/warp.py"
    elif [[ -n "$d" && -f "$d/src/warp.py" ]]; then printf '%s' "$d/src/warp.py"
    else return 1; fi
}

warp_menu() {
    local py
    if ! py=$(hy2_warp_py); then
        print_warning "WARP 接入模块 src/warp.py 不在安装根 (更新面板后重试); 建节点不受影响走原出口"
        return 1
    fi
    INSTALL_DIR="$INSTALL_DIR" HY2_ETC="$HY2_ETC" python3 "$py" menu
}

# 删节点后摘 WARP 标记/落地引用并同步拥有段; 失败只警告不挡删除 (status 会报 stale)
hy2_warp_prune_node() {  # $1=节点名
    local py
    py=$(hy2_warp_py) || return 0
    [[ -f "$INSTALL_DIR/warp.json" ]] || return 0
    INSTALL_DIR="$INSTALL_DIR" HY2_ETC="$HY2_ETC" \
        python3 "$py" prune-node "$1" --json >/dev/null 2>&1 \
        || print_warning "WARP 引用摘除未完成 (节点 $1); 跑 kctl warp status 查看, cleanup 可清理"
}

# ========= 服务端分流 (ACL + Outbounds) =========
# 语义: 每个节点一份 server.yaml → 分流本来就是"按节点"的粒度
# 出站类型: direct / socks5 / http (官方协议; 无 HY2-native 出站, 想链 HY2 时用 socks5 接下游 HY2 client)
shunt_menu() {
    local sn; sn=$(node_pick) || { print_warning "无节点"; return; }
    SHUNT_NODE="$sn"
    local nf; nf=$(node_file "$sn")
    while true; do
        echo -e "
  ${GREEN}分流管理${PLAIN} (节点: $sn)
  说明: 每个节点一份独立配置, 规则/出站只作用于这个节点; 修改需重启生效
  ----------------------
  ${GREEN}1.${PLAIN} 查看当前分流 (出站 + 规则)
  ${GREEN}2.${PLAIN} 添加 socks5 出站
  ${GREEN}3.${PLAIN} 添加 http 出站
  ${GREEN}4.${PLAIN} 添加分流规则
  ${GREEN}5.${PLAIN} 删除分流规则
  ${GREEN}6.${PLAIN} 清空此节点分流 (回到 direct 直连)
  ${GREEN}7.${PLAIN} 按用户分流出站 (同一节点不同出口; 需内核 >=2.14.0)
  ${GREEN}0.${PLAIN} 返回
  ----------------------"
        read -p "请输入选项 [0-7]: " so || { echo "输入被中断, 安全退出"; exit 130; }
        case "$so" in
            0) return ;;
            1) shunt_show "$nf" ;;
            2) shunt_add_outbound "$nf" socks5 ;;
            3) shunt_add_outbound "$nf" http ;;
            4) shunt_add_rule "$nf" ;;
            5) shunt_del_rule "$nf" ;;
            6) shunt_clear "$nf" "$sn" ;;
            7) shunt_add_user_rule "$nf" ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# 节点 auth 解析 —— **唯一实现**。
#   面板菜单(按用户分流的候选名单 / 单节点导出菜单) 与
#   kctl `server nodes` / `server auth users list` / `server node export` 全部走这里;
#   kctl 与面板都不许再写第二份 YAML auth 解析(历史上 export 只认 auth.password,
#   userpass 节点因此导出空的 auth —— 那份重复解析就是根因)。
#
#   node_auth_detail <节点 yaml> [用户名] → 一行 JSON:
#     {"type","user_count","users":[...],"password_set",
#      "password":"","user":"","user_password":""}
#   约定:
#     * users[] 恒**只有名字**，不带口令（server nodes / auth users list 就吃这个）；
#     * password 只在单口令节点给出（auth.password），userpass 节点恒为空；
#     * user_password 只有显式传入的用户名命中 auth.userpass 时才给出该用户的口令
#       （供 kctl `server node export --user` 用；没传/没命中 → 空）。
#   同时认 block 与 flow 两种写法（有 pyyaml 时走真解析；没有则纯缩进扫描兜底）:
#     auth: {type: userpass, userpass: {alice: pw1, bob: pw2}}
#     auth:
#       type: userpass
#       userpass:
#         alice: pw1
node_auth_detail() {  # $1=节点 yaml [$2=用户名]
    local f="$1" want="${2:-}"
    [[ -f "$f" ]] || { printf '{"type":"","user_count":0,"users":[],"password_set":false,"password":"","user":"","user_password":""}'; return 1; }
    python3 - "$f" "$want" <<'PYEOF'
import json, re, sys

p = sys.argv[1]
want = sys.argv[2] if len(sys.argv) > 2 else ""
try:
    text = open(p, encoding="utf-8", errors="replace").read()
except Exception:
    text = ""

atype, users, passwords, password = "password", [], {}, ""


def emit():
    doc = {
        "type": atype or "password",
        "user_count": len(users),
        "users": users,
        "password_set": bool(password) or any(bool(v) for v in passwords.values()),
        "password": password,
        "user": want if want in users else "",
        "user_password": passwords.get(want, "") if want in passwords else "",
    }
    print(json.dumps(doc, ensure_ascii=False))
    raise SystemExit(0)


def clean(v):
    return str(v).strip().strip('"').strip("'")


def flow_users(blob):
    """flow 风格 userpass: userpass: {alice: pw1, bob: pw2} → {名字: 口令}；没有则 None。"""
    m = re.search(r"userpass\s*:\s*\{([^}]*)\}", blob)
    if not m:
        return None
    out = {}
    for part in m.group(1).split(","):
        if ":" not in part:
            continue
        k, v = part.split(":", 1)
        k = clean(k)
        if k:
            out[k] = clean(v)
    return out


# ---- 1) pyyaml 可用: 真解析 (flow/block 都认) ----
try:
    import yaml
    doc = yaml.safe_load(text) or {}
    a = doc.get("auth") if isinstance(doc, dict) else None
    if isinstance(a, dict):
        atype = str(a.get("type") or "password")
        up = a.get("userpass") or {}
        if isinstance(up, dict):
            for k, v in up.items():
                users.append(str(k))
                passwords[str(k)] = "" if v is None else str(v)
        pw = a.get("password")
        if pw is not None and not isinstance(pw, (dict, list)):
            password = str(pw)
    emit()
except SystemExit:
    raise
except Exception:
    users, passwords, password, atype = [], {}, "", "password"

# ---- 2) 兜底: 纯缩进扫描 (与面板自己写出来的格式一致) ----
in_auth = in_up = False
base_up = -1
seen_type = False
for raw in text.splitlines():
    if not raw.strip() or raw.lstrip().startswith("#"):
        continue
    k = len(raw) - len(raw.lstrip(" \t"))
    s = raw.strip()
    if k == 0:
        in_auth, in_up = s.startswith("auth:"), False
        if in_auth and "{" in s:
            mt = re.search(r"(?:^|[{,]\s*)type\s*:\s*([A-Za-z_][\w-]*)", s)
            if mt and not seen_type:
                atype, seen_type = mt.group(1), True
            fu = flow_users(s)
            if fu is not None:
                users = list(fu.keys())
                passwords.update(fu)
            else:
                mp = re.search(r"(?:^|[{,]\s*)password\s*:\s*(\"[^\"]*\"|\'[^\']*\'|[^,}\s]+)", s)
                if mp:
                    password = clean(mp.group(1))
        continue
    if not in_auth:
        continue
    if not in_up:
        if s.startswith("userpass:"):
            rest = s.split(":", 1)[1].strip()
            fu = flow_users(s)
            if fu is not None:
                users = list(fu.keys())
                passwords.update(fu)
            elif rest in ("", "{}"):
                in_up, base_up = True, k
            continue
        if s.startswith("type:") and not seen_type:
            atype = clean(s.split(":", 1)[1]) or "password"
            seen_type = True
            continue
        if s.startswith("password:") and atype != "userpass":
            password = clean(s.split(":", 1)[1])
            continue
        continue
    if k <= base_up:
        in_up = False
        if s.startswith("type:") and not seen_type:
            atype = clean(s.split(":", 1)[1]) or "password"
            seen_type = True
        elif s.startswith("password:") and atype != "userpass":
            password = clean(s.split(":", 1)[1])
        continue
    if ":" in s:
        key = clean(s.split(":", 1)[0])
        if key:
            users.append(key)
            passwords[key] = clean(s.split(":", 1)[1])

emit()
PYEOF
}

# 只列名版本（面板菜单 / kctl `server auth users list` 用；**绝不回显口令**）
node_auth_summary() {  # $1=节点 yaml → 一行 JSON {"type","password_set","user_count","users":[...]}
    local f="$1"
    [[ -f "$f" ]] || { printf '{"type":"","password_set":false,"user_count":0,"users":[]}'; return 1; }
    node_auth_detail "$f" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
print(json.dumps({"type": d.get("type") or "password",
                  "password_set": bool(d.get("password_set")),
                  "user_count": int(d.get("user_count") or 0),
                  "users": [str(u) for u in (d.get("users") or [])]}, ensure_ascii=False))'
}

node_auth_users() {  # $1=节点 yaml → 每行一个用户名; 非 userpass / 读不到 → 空
    node_auth_summary "$1" 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for u in (d.get("users") or []):
    print(u)'
}

shunt_show() {
    local nf="$1"
    python3 - "$nf" <<'PYEOF'
import re, sys
t = open(sys.argv[1]).read()
m = re.search(r"^outbounds:\n(?:[\t ].*\n)+", t, flags=re.M)
if not m:
    print("出站: 无显式定义 (默认 direct 直连)")
else:
    print("出站列表:")
    for ln in m.group(0).splitlines():
        s = ln.strip()
        # `- name: xxx` 是列表项的第一行（老逻辑只认 "name:"，出站名一直没显示出来）
        if s.startswith("- name:"):
            print("   ", s[2:].strip())
            continue
        if s.startswith(("name:", "type:", "addr:", "url:", "username:")):
            print("   ", s)
print()
m = re.search(r"^acl:\n(?:[\t ].*\n)+", t, flags=re.M)
if not m:
    print("规则: (无, 全部走默认出口=direct)")
    raise SystemExit(0)
body = m.group(0)
# 语法判定: 2.14+ 的 acl.rules (表达式) / 老 acl.inline (legacy 规则) / 外部文件
has_rules = re.search(r"^[ \t]+rules:", body, flags=re.M)
has_inline = re.search(r"^[ \t]+inline:", body, flags=re.M)
ext = re.search(r"^[ \t]+(file|rulesFile):[ \t]*(.+)$", body, flags=re.M)
if ext:
    print("规则: 引用外部文件 %s: %s (面板不改外部文件; 用 hysteria acl translate 看内容)"
          % (ext.group(1), ext.group(2).strip()))
    raise SystemExit(0)
if not has_rules and not has_inline:
    print("规则: (acl 段为空, 全部走默认出口)")
    raise SystemExit(0)
if has_inline:
    print("规则 (legacy inline 语法):")
    i = 0
    for ln in body.splitlines():
        s = ln.strip()
        if s.startswith("- "):
            i += 1
            print("  [%d] %s" % (i, s[2:]))
    raise SystemExit(0)
# acl.rules: 逐条打印 [编号] outbound + match / legacy 块
print("规则 (acl.rules 表达式语法, 需要内核 >=2.14.0):")
items = []
cur = None
for ln in body.splitlines():
    if re.match(r"^[ \t]{4}-[ \t]+", ln):
        if cur is not None:
            items.append(cur)
        cur = [ln.strip()[1:].strip()]
        continue
    if cur is not None:
        cur.append(ln.strip())
if cur is not None:
    items.append(cur)
for i, rows in enumerate(items, 1):
    first = rows[0]
    if first.startswith("legacy:"):
        print("  [%d] legacy 规则组:" % i)
        for r in rows[1:]:
            if r:
                print("        %s" % r)
        if first.split(":", 1)[1].strip() and first.split(":", 1)[1].strip() not in ("|", "|-", ">", ">-"):
            print("        %s" % first.split(":", 1)[1].strip())
        continue
    print("  [%d] %s" % (i, first))
    for r in rows[1:]:
        if r:
            print("      %s" % r)
PYEOF
}

# =====================================================================
# 分流写入核心 (非交互): 交互菜单 与 kctl 机器入口 的**唯一共用实现**
#   kctl: `server shunt outbound add | rule add | rule delete | apply | clear`
#         全部以独立进程调 hy2-panel-b.sh __shunt_* 机器入口 → 落到下面这几个函数;
#   菜单: `1 服务端 → 5 分流管理` 只负责 read 输入 + 打印, 不再自己拼 yaml。
#   返回码: 0 成功 / 1 备份·写入·校验·重启失败 / 2 参数非法 / 4 目标不存在 / 5 冲突
#   输出全局: SHUNT_BAK_FILE(备份路径) SHUNT_ERR(错误文本) SHUNT_ERRORS(校验错误多行)
#             SHUNT_RESULT_JSON(核心结果) SHUNT_UNIT(重启目标单元)
# =====================================================================
SHUNT_BAK_DIR="${SHUNT_BAK_DIR:-/tmp/hy2-shunt-bak}"

shunt_backup_core() {
    # $1=节点标签 $2=节点 yaml → 0 成功(SHUNT_BAK_FILE=备份路径) / 1 失败(fail-closed)
    # 唯一备份实现: 所有分流写命令(菜单 / kctl)都经过这里, 备份失败一律拒绝写。
    local node="$1" f="$2" bak i=1 ts
    SHUNT_BAK_FILE=""
    [[ -f "$f" ]] || { SHUNT_ERR="节点文件不存在, 拒绝写入: $f"; return 1; }
    mkdir -p "$SHUNT_BAK_DIR" 2>/dev/null || { SHUNT_ERR="无法创建备份目录: $SHUNT_BAK_DIR"; return 1; }
    ts=$(date +%Y%m%d-%H%M%S)
    bak="${SHUNT_BAK_DIR}/${node}-${ts}.yaml"
    while [[ -e "$bak" ]]; do
        bak="${SHUNT_BAK_DIR}/${node}-${ts}-${i}.yaml"
        i=$((i + 1))
    done
    # 无备份不改配置: 备份失败/备份为空一律拒绝写入
    cp -p -- "$f" "$bak" 2>/dev/null || { rm -f -- "$bak"; SHUNT_ERR="备份失败, 拒绝写入: $f"; return 1; }
    [[ -s "$bak" ]] || { rm -f -- "$bak"; SHUNT_ERR="备份为空, 拒绝写入: $f"; return 1; }
    SHUNT_BAK_FILE="$bak"
    return 0
}

shunt_node_label() {  # $1=节点 yaml 路径 → 节点标签 (default 节点的文件名是 config.yaml)
    local b; b=$(basename -- "$1" 2>/dev/null)
    b="${b%.yaml}"
    [[ "$b" == "config" ]] && b="default"
    printf '%s' "${b:-unknown}"
}

_shunt_result_field() {  # $1=JSON 文本 $2=字段名
    python3 -c '
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    d = {}
v = d.get(sys.argv[2])
if isinstance(v, bool):
    print("true" if v else "false")
elif v is None:
    print("")
elif isinstance(v, (list, dict)):
    print(json.dumps(v, ensure_ascii=False))
else:
    print(v)' "$1" "$2" 2>/dev/null
}

# =====================================================================
# 出站名(tag)字符集闸 —— 面板菜单与 kctl 的**唯一**校验实现
#   依据 (2026-12-05 用真实内核 hysteria v2.14.0 linux-amd64 实测, 证据在
#   /tmp/hy2-shuntfix/exp/ 的 acl-charset.out / acl-charset-detail.out):
#     hysteria 的 ACL 解析器 extras/outbounds/acl/parse.go 里
#       linePattern = ^(\w+)\s*\(([^,]+)...\)$
#     Go 正则的 \w = [0-9A-Za-z_] —— 只有 ASCII 字母/数字/下划线。
#     名字里一旦出现 - . @ : 空格 / + 或中文, 内核直接
#       FATAL failed to load server config
#       {"error":"invalid config: acl.inline: invalid syntax at line N: TAG(domain:...)"}
#     服务起不来。这正是 2026-12-05 server-a 事件 (tag=pcc-ccs-s5) 的根因。
#   所以出站名只接受 [A-Za-z0-9_], 长度 1-32 (32 是面板自限, 内核无长度限制)。
#   direct / reject / default 是内核内建名 (extras/outbounds/acl.go: outboundsToMap):
#   direct/reject 可以在规则里引用, 但都不允许作为新出站名(会覆盖内建语义)。
#   ★ 内核把出站名 lower() 后放进 map, 名字大小写不敏感 → 查重必须忽略大小写。
# =====================================================================
SHUNT_TAG_CHARSET_DESC='ASCII 字母 A-Z a-z、数字 0-9、下划线 _'
SHUNT_TAG_LEN_MAX=32

shunt_tag_check() {
    # $1=取值 $2=角色描述 (默认 出站名) $3=1 时允许引用内建名 (direct/reject/default)
    # → 0 合法 / 2 非法 (SHUNT_ERR 已填; 错误信息里一定带"允许的字符集")
    local tag="${1:-}" what="${2:-出站名}" allow_builtin="${3:-0}" bad=""
    SHUNT_ERR=""
    if [[ -z "$tag" ]]; then
        SHUNT_ERR="${what}不能为空。允许的字符集: ${SHUNT_TAG_CHARSET_DESC}（1-${SHUNT_TAG_LEN_MAX} 位）"
        return 2
    fi
    # 先判字符集: 中文/符号都落到这里, 报错里点名非法字符
    if [[ "$tag" =~ [^A-Za-z0-9_] ]]; then
        bad=$(printf '%s' "$tag" | grep -ao '[^A-Za-z0-9_]' | tr -d '\n' | head -c 24)
        SHUNT_ERR="${what}含非法字符 '${bad}': '$tag'。允许的字符集 = ${SHUNT_TAG_CHARSET_DESC}（1-${SHUNT_TAG_LEN_MAX} 位）; hysteria 的 ACL 解析器只认这一集: 连字符 -、点 .、@、冒号 :、空格、斜杠 /、加号 +、中文都会让内核 FATAL『invalid config: ... invalid syntax』导致节点起不来。请改用例如 pccs5 / pcc_ccs_s5"
        return 2
    fi
    if (( ${#tag} > SHUNT_TAG_LEN_MAX )); then
        SHUNT_ERR="${what}过长: ${#tag} 字符（最多 ${SHUNT_TAG_LEN_MAX} 位）。允许的字符集: ${SHUNT_TAG_CHARSET_DESC}"
        return 2
    fi
    case "$tag" in
        direct|reject|default)
            if [[ "$allow_builtin" != "1" ]]; then
                SHUNT_ERR="${what} '$tag' 是内核内建名 (direct / reject / default), 不能作为新的出站名; 请换一个（允许的字符集: ${SHUNT_TAG_CHARSET_DESC}）"
                return 2
            fi ;;
    esac
    return 0
}

shunt_tag_prefix_of_rule() {
    # $1=规则文本/表达式 → 若是 `TAG(known-matcher:...)` 形态则打印 TAG, 否则打印空。
    # 只认 legacy 语法里已知的匹配器关键字, 这样 `regexp:^ads\.(x|y)$` 这类表达式
    # 不会被误当成"出站名带括号"而拒绝 (表达式里本来就可以有括号)。
    local v="${1:-}"
    if [[ "$v" =~ ^([^()[:space:]]+)\((domain|suffix|keyword|ip|regexp|geoip|geosite|all): ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    elif [[ "$v" =~ ^([^()[:space:]]+)\(all\)$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    fi
    return 0
}

# =====================================================================
# 按用户分流 (acl.rules + auth.id) —— 内核版本闸 + 用户名闸
#   上游文档 https://v2.hysteria.network/docs/advanced/ACL/ (2026-12-06 拉取, 原文):
#     "Starting with version 2.14.0, ACL rules are written as expressions that can look at
#      the destination, the protocol, the client's address and the client's authentication ID."
#   写法: acl.rules 下的表达式 `match: auth.id == "alice"`；legacy 语法(2.14 之前)的地址
#   类型里**没有** user: 这一类匹配器 (只有 IP/CIDR/域名/后缀/geoip/geosite/all)。
#
#   2026-12-06 真机实测 (server-a, 两用户 + 两出站, 同一节点同一目标 http://127.0.0.1:39002):
#     hysteria 2.14.0: alice → socks5 出站(假 socks5 收到 CONNECT), bob → direct → 出口确实不同
#     hysteria 2.12.3(生产机现役):
#       ① 写 acl.rules + auth.id → **静默忽略**: 配置照常启动("server up and running"), 但
#          一条规则都没被读进去 → 谁都不匹配 → 默认出站(=outbounds 第一项)接管, A/B 全走 socks5;
#       ② 写 legacy `viasocks(user:alice)` → 也照常启动, 但 user:alice 永不匹配 → 两者都落到 direct(all)。
#     也就是说 <2.14.0 上做这件事**不报错、不生效**, 比报错更危险 → 必须硬闸在写入前。
#   证据: /tmp/hy2-sync/exp/2123-reject.txt、2123-functional.txt、2140-probe.txt
# =====================================================================
USER_ACL_MIN_VER="2.14.0"
USER_ACL_GATE_ERR=""
USER_ACL_KERNEL_VER="unknown"

user_acl_version_ok() {  # → 0 支持 / 1 不支持 (USER_ACL_GATE_ERR 里写清原因与版本)
    local bin ver major minor patch
    USER_ACL_GATE_ERR=""; USER_ACL_KERNEL_VER="unknown"
    bin="$(_shunt_find_hysteria 2>/dev/null)" || {
        USER_ACL_GATE_ERR="未找到 hysteria 二进制, 无法确认是否支持按用户分流 (需要 >= ${USER_ACL_MIN_VER})"
        return 1
    }
    ver=$("$bin" version 2>/dev/null | grep -wiE 'Version' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    [[ -n "$ver" ]] || {
        USER_ACL_GATE_ERR="读不到 hysteria 版本 ($bin), 无法确认是否支持按用户分流 (需要 >= ${USER_ACL_MIN_VER})"
        return 1
    }
    USER_ACL_KERNEL_VER="$ver"
    major="${ver%%.*}"; minor=$(echo "$ver" | cut -d. -f2); patch=$(echo "$ver" | cut -d. -f3)
    if (( major > 2 || (major == 2 && (minor > 14 || (minor == 14 && patch >= 0))) )); then
        return 0
    fi
    USER_ACL_GATE_ERR="按用户分流需要 hysteria >= ${USER_ACL_MIN_VER} (当前: ${ver}, 二进制: ${bin}); 该版本 ACL 没有 auth.id 匹配器, 写进去不报错但不生效"
    return 1
}

# 用户名 (auth.id) 闸: 名字会以 `auth.id == "<名字>"` 写进 YAML 表达式, 所以只挡会破坏
# 表达式 / YAML 的字符 (双引号 / 反斜杠 / 控制符), 其余 (含中文) 原样保留。
shunt_user_name_check() {  # $1=用户名 → 0 合法 / 2 非法 (SHUNT_ERR)
    local u="${1:-}"
    SHUNT_ERR=""
    [[ -n "$u" ]] || { SHUNT_ERR="用户名不能为空 (取 auth.userpass 里的用户名, 区分大小写)"; return 2; }
    if (( ${#u} > 64 )); then
        SHUNT_ERR="用户名过长: ${#u} 字符 (最多 64 位)"; return 2
    fi
    case "$u" in
        *'"'*|*'\'*|*[[:cntrl:]]*)
            SHUNT_ERR="用户名不能含双引号 / 反斜杠 / 控制字符: '$u'（它要写进 auth.id == \"...\" 表达式）"
            return 2 ;;
    esac
    return 0
}

_shunt_yaml_edit() {
    # $1=mode
    #   check_outbound_add | check_rule_add | check_rule_del | check_clear  (只读, 写前预检)
    #   outbound_add | rule_add | rule_del | clear                          (真正写 yaml)
    #   check_rule_add_user | rule_add_user            (按用户分流: acl.rules + auth.id)
    # 其余=参数。stdout: 一行 JSON（成功=结果 / 失败={"err":...}）; 退出码 0/2/4/5
    # 写模式一律「临时文件 + os.replace」原子替换, 且写前用 yaml.safe_load 自检新内容。
    python3 - "$@" <<'PYEOF'
import json, os, re, sys, tempfile
from urllib.parse import quote

mode, args = sys.argv[1], sys.argv[2:]


def emit(doc, rc=0):
    sys.stdout.write(json.dumps(doc, ensure_ascii=False) + "\n")
    raise SystemExit(rc)


def fail(msg, rc=1):
    emit({"err": msg}, rc)


def read(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read()
    except Exception as e:
        fail("读取节点配置失败: %s" % e, 4)


def yaml_state(text):
    """None=无 pyyaml 无法判断; True/False=能否被 yaml.safe_load 解析"""
    try:
        import yaml
    except Exception:
        return None
    try:
        yaml.safe_load(text)
        return True
    except Exception:
        return False


def tidy(text):
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.rstrip("\n") + "\n"


def commit(path, original, text):
    # 写前自检: 原文件本来合法 → 新内容也必须能被 YAML 解析, 否则放弃写入
    if yaml_state(original) is True and yaml_state(text) is not True:
        fail("生成的 YAML 无法解析, 已放弃写入 (原文件未改)", 1)
    d = os.path.dirname(os.path.abspath(path)) or "."
    try:
        fd, tmp = tempfile.mkstemp(prefix=".shunt-", suffix=".yaml", dir=d)
    except Exception as e:
        fail("创建临时文件失败: %s" % e, 1)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        try:
            os.chmod(tmp, os.stat(path).st_mode & 0o7777)
        except Exception:
            os.chmod(tmp, 0o600)
        os.replace(tmp, path)   # 原子替换: 不会留下半截文件
    except Exception as e:
        try:
            os.unlink(tmp)
        except Exception:
            pass
        fail("写入失败: %s" % e, 1)


def indent(s):
    return len(s) - len(s.lstrip(" \t"))


def block_end(lines, header_idx):
    """段尾插入位置: 最后一条属于该段的非空行之后 (跳过段内/段后空行)"""
    base = indent(lines[header_idx])
    end = header_idx + 1
    j = header_idx + 1
    while j < len(lines):
        s = lines[j]
        if s.strip() == "":
            j += 1
            continue
        if indent(s) > base:
            end = j + 1
            j += 1
            continue
        break
    return end


def section(lines, key):
    for idx, ln in enumerate(lines):
        if re.match(r"^" + re.escape(key) + r":[ \t]*(#.*)?$", ln.rstrip("\n")):
            return idx, block_end(lines, idx)
    return None


def unquote(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] == '"':
        try:
            return json.loads(v)
        except Exception:
            return v[1:-1]
    if len(v) >= 2 and v[0] == v[-1] == "'":
        return v[1:-1].replace("''", "'")
    return v


def scalar(v):
    """YAML 标量: 安全就裸写(与面板旧风格一致), 否则 JSON 双引号转义"""
    v = str(v)
    plain = (
        v != ""
        and v == v.strip()
        and not re.search(r"[\x00-\x1f\x7f]", v)
        and ": " not in v
        and " #" not in v
        and " " not in v
        and not v.endswith(":")
        and v[0] not in "-?:,[]{}#&*!|>'\"%@`"
    )
    return v if plain else json.dumps(v, ensure_ascii=False)


def outbound_items(lines):
    sec = section(lines, "outbounds")
    if not sec:
        return None, []
    start, end = sec
    items = []
    for j in range(start + 1, end):
        m = re.match(r"[ \t]*-[ \t]+name:[ \t]*(.+?)[ \t]*$", lines[j].rstrip("\n"))
        if m:
            items.append(unquote(m.group(1)))
    return sec, items


def acl_items(lines):
    """返回 (acl 段, inline 行号, [(start, end, raw_rule_text)])"""
    sec = section(lines, "acl")
    if not sec:
        return None, None, []
    start, end = sec
    inline = None
    for j in range(start + 1, end):
        if re.match(r"^[ \t]+inline:[ \t]*(#.*)?$", lines[j].rstrip("\n")):
            inline = j
            break
    if inline is None:
        return sec, None, []
    base = indent(lines[inline])
    items = []
    j = inline + 1
    while j < len(lines):
        s = lines[j]
        if s.strip() == "":
            j += 1
            continue
        if indent(s) <= base:
            break
        if re.match(r"^[ \t]*-[ \t]+", s):
            start = j
            end = j + 1
            k = j + 1
            while k < len(lines):
                t = lines[k]
                if t.strip() == "":
                    k += 1
                    continue
                if indent(t) > base and not re.match(r"^[ \t]*-[ \t]+", t):
                    end = k + 1
                    k += 1
                    continue
                break
            items.append((start, end, unquote(s.strip()[1:].strip())))
            j = end
            continue
        j += 1
    return sec, inline, items


# ---------------------------------------------------------------------
# acl.rules (2.14+ 表达式语法) 的读写辅助
#   内核硬约束(真机实测 2.14.0): acl.file / acl.inline / acl.rules / acl.rulesFile
#   **四选一**, 同时给两个 → "invalid config: acl: only one of acl.file, acl.inline,
#   acl.rules and acl.rulesFile can be set"。所以给老节点加"按用户"规则时, 必须把
#   已有 acl.inline 迁进 acl.rules 的 `legacy:` 条目(2.14 起 rules 里允许混 legacy),
#   不能两段并存。真机实测: `- legacy: |` 多行块按原顺序生效 (证据 2140-legacy-migration.txt)。
# ---------------------------------------------------------------------
def acl_mode(lines):
    """acl 段用的是哪种语法 → (mode, acl段) ; mode ∈ none|inline|rules|file|rulesFile|mixed:..."""
    sec = section(lines, "acl")
    if not sec:
        return "none", None
    start, end = sec
    found = []
    for j in range(start + 1, end):
        m = re.match(r"^[ \t]+(inline|rules|file|rulesFile)[ \t]*:", lines[j].rstrip("\n"))
        if m:
            found.append(m.group(1))
    if not found:
        return "none", sec
    if len(found) > 1:
        return "mixed:" + "+".join(found), sec
    return found[0], sec


def yaml_expr(expr):
    """表达式写成 YAML 标量: 能单引号就近单引号(可读), 否则 JSON 双引号转义"""
    if "'" not in expr and "\\" not in expr and "\n" not in expr:
        return "'" + expr + "'"
    return json.dumps(expr, ensure_ascii=False)


def user_expr(user):
    """auth.id 表达式: 用户名按 JSON 转义, 由 yaml_expr 再套一层 YAML 引号"""
    return "auth.id == " + json.dumps(user, ensure_ascii=False)


def user_of_match(expr):
    """match 表达式形如 auth.id == "alice" 时取出 alice; 否则空串"""
    m = re.match(r"^\s*auth\.id\s*==\s*(.+?)\s*$", expr or "")
    if not m:
        return ""
    lit = m.group(1)
    if len(lit) >= 2 and lit[0] == lit[-1] and lit[0] in "\"'":
        try:
            return json.loads(lit) if lit[0] == '"' else lit[1:-1].replace("''", "'")
        except Exception:
            return lit[1:-1]
    return ""


def parse_rule_entry(block):
    """acl.rules 的一个顶层条目 → dict(kind/outbound/match/legacy/legacyFile/raw)"""
    raw = "".join(block)
    first = re.sub(r"^[ \t]*-[ \t]+", "", block[0].rstrip("\n"))
    rows = [first] + [ln.rstrip("\n") for ln in block[1:]]
    d = {"kind": "rule", "outbound": "", "match": "", "legacy": [],
         "legacyFile": "", "raw": raw, "lines": block}
    i = 0
    while i < len(rows):
        s = rows[i].strip()
        if not s:
            i += 1
            continue
        if s.startswith("legacy:"):
            d["kind"] = "legacy"
            val = s.split(":", 1)[1].strip()
            if val in ("|", ">", "|-", ">-", "|+", ">+"):
                base = indent(rows[i])
                i += 1
                buf = []
                while i < len(rows) and (not rows[i].strip() or indent(rows[i]) > base):
                    if rows[i].strip():
                        buf.append(rows[i].strip())
                    i += 1
                d["legacy"] = buf
                continue
            if val:
                d["legacy"] = [unquote(val)]
            i += 1
            continue
        if s.startswith("legacyFile:"):
            d["kind"] = "legacyFile"
            d["legacyFile"] = unquote(s.split(":", 1)[1].strip())
            i += 1
            continue
        m = re.match(r"^(outbound|match|hijack)[ \t]*:[ \t]*(.*)$", s)
        if m:
            d[m.group(1)] = unquote(m.group(2).strip())
        i += 1
    return d


def rules_items(lines):
    """acl.rules 的顶层条目 → (acl段, rules 行号, [parse_rule_entry...])"""
    mode, sec = acl_mode(lines)
    if sec is None:
        return None, None, []
    start, end = sec
    ridx = None
    for j in range(start + 1, end):
        if re.match(r"^[ \t]+rules:[ \t]*(#.*)?$", lines[j].rstrip("\n")):
            ridx = j
            break
    if ridx is None:
        return sec, None, []
    dash = indent(lines[ridx]) + 2          # 与面板风格一致: `  rules:` 下 `    - outbound:`
    items = []
    j = ridx + 1
    while j < end:
        s = lines[j]
        if not s.strip():
            j += 1
            continue
        m = re.match(r"^([ \t]*)-[ \t]+", s)
        if not m or len(m.group(1)) < dash:
            break
        i0 = j
        j += 1
        while j < end:
            t = lines[j]
            if not t.strip():
                k = j
                while k < end and not lines[k].strip():
                    k += 1
                if k >= end:
                    break
                m2 = re.match(r"^([ \t]*)-[ \t]+", lines[k])
                if m2 and len(m2.group(1)) <= len(m.group(1)):
                    break
                if indent(lines[k]) <= len(m.group(1)) and not m2:
                    break
                j = k
                continue
            m2 = re.match(r"^([ \t]*)-[ \t]+", t)
            if m2 and len(m2.group(1)) <= len(m.group(1)):
                break
            if indent(t) <= len(m.group(1)) and not m2:
                break
            j += 1
        d = parse_rule_entry(lines[i0:j])
        d["start"] = i0          # 行号: 删除时按 start/end 精确切片
        d["end"] = j
        items.append(d)
        j = j if j > i0 else i0 + 1
    return sec, ridx, items


def rule_label(d):
    if d["kind"] == "legacy":
        return "legacy: " + " | ".join(d["legacy"])
    if d["kind"] == "legacyFile":
        return "legacyFile: " + d["legacyFile"]
    lbl = "outbound: %s" % (d["outbound"] or "?")
    if d["match"]:
        lbl += "  match: %s" % d["match"]
    if d.get("hijack"):
        lbl += "  hijack: %s" % d["hijack"]
    return lbl


def acl_guard_writable(lines):
    """给 acl 加/改规则前的语法闸: mixed / file / rulesFile 一律不改 (改必坏)"""
    mode, _sec = acl_mode(lines)
    if mode.startswith("mixed:"):
        fail("该节点 acl 段同时有 %s: 内核只允许 acl.file/inline/rules/rulesFile 四选一, "
             "这份配置本来就起不来; 请先手工把多余的那段删掉再改" % mode.split(":", 1)[1], 5)
    if mode in ("file", "rulesFile"):
        fail("该节点用 acl.%s 引外部规则文件, 面板不碰外部文件; 请先 `hysteria acl translate <文件>` "
             "把内容翻成 acl.rules 贴进 %s 再改" % (mode, "节点配置"), 5)
    return mode


def fmt_rule_entry(tag, expr, dash="    "):
    return "%s- outbound: %s\n%s  match: %s\n" % (dash, scalar(tag), dash, yaml_expr(expr))


def fmt_legacy_entry(rule, dash="    "):
    return "%s- legacy: %s\n" % (dash, scalar(rule))


def build_rule(tag, match, value):
    # all 是唯一不需要参数的匹配器 (reject(all)); 其余一律 匹配器:表达式
    return "%s(all)" % tag if match == "all" else "%s(%s:%s)" % (tag, match, value)


def pick_rule(items, index, value):
    """按编号或表达式挑一条规则; 失败直接 fail(2/4)"""
    if index:
        try:
            n = int(index)
        except Exception:
            fail("规则编号非法: %s" % index, 2)
        if n < 1 or n > len(items):
            fail("规则编号越界: %d (共 %d 条)" % (n, len(items)), 4)
        return items[n - 1], n
    want = (value or "").strip()
    if not want:
        fail("需要规则编号或表达式", 2)
    cands = []
    for it in items:
        text = it[2]
        if text == want:
            cands.append(it)
            continue
        m = re.match(r"^[^(]*\((.*)\)$", text)
        if m and (m.group(1) == want or m.group(1).split(":", 1)[-1] == want):
            cands.append(it)
    if not cands:
        fail("未找到匹配的规则: %s" % want, 4)
    target = cands[0]
    return target, items.index(target) + 1


def mode_check_outbound_add(path, tag):
    original = read(path)
    _sec, names = outbound_items(original.splitlines(keepends=True))
    # 内核 outboundsToMap() 会把 name 全部 lower() 后放进 map (大小写不敏感),
    # 所以 `Foo` 与已有的 `foo` 实际是同一个出站 —— 查重必须忽略大小写, 否则
    # 后写入的会静默覆盖前一个 (ACL 命中的是谁完全看 yaml 顺序)。
    hit = [n for n in names if n.lower() == tag.lower()]
    emit({"exists": bool(hit), "conflict_with": hit[0] if hit else "", "names": names})


def mode_check_rule_add(path, match, value, tag):
    original = read(path)
    lines = original.splitlines(keepends=True)
    _sec, names = outbound_items(lines)
    # direct / reject / default 是内核内建出口 (extras/outbounds/acl.go: outboundsToMap),
    # 不用在 outbounds 里显式定义: direct=直连, reject=拒绝, default=outbounds 第一项。
    if tag not in names and tag not in ("direct", "reject", "default"):
        fail("出站不存在: %s (现有: %s; 内建: direct, reject, default)" % (tag, ", ".join(names) or "无"), 4)
    mode = acl_guard_writable(lines)          # acl.file/rulesFile/混用 → 5, 绝不写坏配置
    rule = build_rule(tag, match, value)
    if mode == "rules":
        # 已是规则表达式语法: 老写法只能作为 legacy 条目追加(2.14 起 rules 里允许混 legacy)
        _acl, _ridx, ritems = rules_items(lines)
        for d in ritems:
            if d["kind"] == "legacy" and rule in d["legacy"]:
                emit({"exists": True, "added": False, "duplicate": True, "rule": rule,
                      "index": len(ritems), "acl_mode": "rules"})
        emit({"exists": False, "rule": rule, "index": len(ritems) + 1, "acl_mode": "rules"})
    _acl, _inline, items = acl_items(lines)
    for _s, _e, text in items:
        if text == rule:
            emit({"exists": True, "added": False, "duplicate": True, "rule": rule, "index": len(items), "acl_mode": "inline"})
    emit({"exists": False, "rule": rule, "index": len(items) + 1, "acl_mode": "inline"})


def mode_check_rule_del(path, index, value):
    original = read(path)
    lines = original.splitlines(keepends=True)
    mode, _sec = acl_mode(lines)
    _acl, _inline, items = acl_items(lines)
    if mode == "rules":
        _s, _r, ritems = rules_items(lines)
        if not ritems:
            fail("该节点没有可删除的 acl.rules 条目", 4)
        d, n, label, line_no = pick_rule_rules(ritems, index, value)
        if d["kind"] == "legacy" and len(d["legacy"]) > 1 and line_no:
            # 多行 legacy 块里删单行: 只去掉那一行, 条目本身保留
            emit({"found": True, "rule": line_no, "index": n, "remaining": len(ritems),
                  "acl_mode": "rules", "partial_legacy": True, "label": label})
        emit({"found": True, "rule": label, "index": n, "remaining": len(ritems) - 1,
              "acl_mode": "rules", "partial_legacy": False, "label": label})
    if not items:
        fail("该节点没有可删除的分流规则", 4)
    target, n = pick_rule(items, index, value)
    emit({"found": True, "rule": target[2], "index": n, "remaining": len(items) - 1, "acl_mode": "inline"})


def pick_rule_rules(ritems, index, value):
    """按编号/取值在 acl.rules 条目里定位 → (条目, 编号, 展示文本, 命中的 legacy 行文本)

    取值可以是: 表达式原文(`auth.id == "alice"`) / `user:alice` / `alice`
               / legacy 行原文(`reject(geoip:cn)`) / `legacyFile` 路径
    """
    def user_tag(d):
        return user_of_match(d.get("match", ""))

    def accepts(d):
        u = user_tag(d)
        for cand in (d.get("match", ""), d.get("outbound", ""), d.get("legacyFile", "")):
            if cand and cand == want:
                return "", d
        if u:
            for cand in (u, "user:" + u, "user=" + u):
                if want.lower() == cand.lower():
                    return "", d
        if d["kind"] == "legacy":
            for ln in d["legacy"]:
                if ln == want:
                    return ln, d
        return None, None

    if index:
        try:
            n = int(index)
        except Exception:
            fail("规则编号非法: %s" % index, 2)
        if n < 1 or n > len(ritems):
            fail("规则编号越界: %d (共 %d 条)" % (n, len(ritems)), 4)
        d = ritems[n - 1]
        return d, n, rule_label(d), ""
    want = (value or "").strip()
    if not want:
        fail("需要规则编号或表达式", 2)
    for i, d in enumerate(ritems):
        ln, dd = accepts(d)
        if dd is not None:
            label = rule_label(d)
            return d, i + 1, label, ln
    fail("未找到匹配的规则: %s (编号见 shunt show / server shunt show)" % want, 4)



def mode_check_clear(path):
    original = read(path)
    lines = original.splitlines(keepends=True)
    emit({"removed_acl": section(lines, "acl") is not None,
          "removed_outbounds": section(lines, "outbounds") is not None})


def mode_outbound_add(path, tag, typ, addr, port, usr, pwd):
    original = read(path)
    lines = original.splitlines(keepends=True)
    sec, names = outbound_items(lines)
    if tag in names:
        fail("出站名已存在: %s" % tag, 5)

    block = ["  - name: %s\n" % scalar(tag), "    type: %s\n" % scalar(typ), "    %s:\n" % typ]
    if typ == "socks5":
        host = addr
        if host.count(":") >= 2 and not host.startswith("["):
            host = "[%s]" % host
        block.append("      addr: %s\n" % scalar("%s:%s" % (host, port)))
        if usr:
            block.append("      username: %s\n" % scalar(usr))
        if pwd:
            block.append("      password: %s\n" % scalar(pwd))
    else:
        if "://" in addr:
            url = addr
        else:
            auth = ""
            if usr:
                auth = quote(usr, safe="")
                if pwd:
                    auth += ":" + quote(pwd, safe="")
                auth += "@"
            host = addr
            if host.count(":") >= 2 and not host.startswith("["):
                host = "[%s]" % host
            url = "http://%s%s:%s" % (auth, host, port)
        block.append("      url: %s\n" % scalar(url))

    if sec is None:
        text = original.rstrip("\n") + "\n\noutbounds:\n" + "".join(block)
    else:
        pos = sec[1]
        lines[pos:pos] = block
        text = "".join(lines)
    commit(path, original, tidy(text))
    emit({"added": True, "tag": tag, "type": typ})


def mode_rule_add(path, match, value, tag):
    original = read(path)
    lines = original.splitlines(keepends=True)
    _sec, names = outbound_items(lines)
    if tag not in names and tag not in ("direct", "reject", "default"):
        fail("出站不存在: %s (现有: %s; 内建: direct, reject, default)" % (tag, ", ".join(names) or "无"), 4)

    rule = build_rule(tag, match, value)
    mode = acl_guard_writable(lines)
    if mode == "rules":
        # 节点已经在用 acl.rules (多半是因为加了"按用户"规则): 老写法追加成 legacy 条目,
        # 不再碰 acl.inline —— 内核不允许 inline 与 rules 并存 (实测 2.14.0)。
        _acl, ridx, ritems = rules_items(lines)
        for d in ritems:
            if d["kind"] == "legacy" and rule in d["legacy"]:
                emit({"added": False, "duplicate": True, "rule": rule, "index": len(ritems), "acl_mode": "rules"})
        if ridx is None:                      # acl 段存在但没有 rules: (理论上不会走到)
            fail("acl 段里没有 rules: 列表, 无法追加", 1)
        pos = block_end(lines, ridx)
        lines.insert(pos, fmt_legacy_entry(rule))
        commit(path, original, tidy("".join(lines)))
        emit({"added": True, "duplicate": False, "rule": rule, "index": len(ritems) + 1,
              "acl_mode": "rules", "as": "legacy"})

    acl_sec, inline, items = acl_items(lines)
    for _s, _e, text in items:
        if text == rule:
            emit({"added": False, "duplicate": True, "rule": rule, "index": len(items), "acl_mode": "inline"})

    new_line = "    - %s\n" % scalar(rule)
    if acl_sec is None:
        text = original.rstrip("\n") + "\n\nacl:\n  inline:\n" + new_line
    elif inline is None:
        pos = acl_sec[1]
        lines.insert(pos, "  inline:\n")
        lines.insert(pos + 1, new_line)
        text = "".join(lines)
    else:
        pos = block_end(lines, inline)
        lines.insert(pos, new_line)
        text = "".join(lines)
    commit(path, original, tidy(text))
    emit({"added": True, "duplicate": False, "rule": rule, "index": len(items) + 1, "acl_mode": "inline"})


def mode_rule_del(path, index, value):
    original = read(path)
    lines = original.splitlines(keepends=True)
    mode, _a = acl_mode(lines)
    if mode == "rules":
        _s, _r, ritems = rules_items(lines)
        if not ritems:
            fail("该节点没有可删除的 acl.rules 条目", 4)
        d, n, label, hit_line = pick_rule_rules(ritems, index, value)
        if d["kind"] == "legacy" and hit_line and len(d["legacy"]) > 1:
            # 多行 legacy 块里删单行: 保留其余行 (整块删会把别的规则一起带走)
            block = list(d["lines"])
            keep = []
            removed = False
            for ln in block:
                if not removed and ln.strip() == hit_line:
                    removed = True
                    continue
                keep.append(ln)
            lines[d["start"]:d["end"]] = keep
            commit(path, original, tidy("".join(lines)))
            _s2, _r2, left = rules_items(lines)
            emit({"removed": True, "rule": hit_line, "index": n, "remaining": len(left),
                  "acl_mode": "rules", "partial_legacy": True})
        del lines[d["start"]:d["end"]]
        # 删空后若 acl 段只剩 `rules:` 空壳, 整段删掉 (回到 direct 默认)
        sec2, _r2, left2 = rules_items(lines)
        if sec2 is not None and not left2:
            leftover = [ln for ln in lines[sec2[0] + 1:sec2[1]] if ln.strip()]
            if all(re.match(r"^[ \t]*rules:[ \t]*$", ln.rstrip("\n")) for ln in leftover):
                del lines[sec2[0]:sec2[1]]
        commit(path, original, tidy("".join(lines)))
        emit({"removed": True, "rule": label, "index": n, "remaining": len(left2), "acl_mode": "rules"})

    _acl, _inline, items = acl_items(lines)
    if not items:
        fail("该节点没有可删除的分流规则", 4)
    target, n = pick_rule(items, index, value)

    del lines[target[0]:target[1]]
    # 删空后若 acl 段只剩 `inline:` 空壳, 整段删掉 (回到 direct 默认)
    sec2, _inline2, items2 = acl_items(lines)
    if sec2 is not None and not items2:
        leftover = [ln for ln in lines[sec2[0] + 1:sec2[1]] if ln.strip()]
        if all(re.match(r"^[ \t]*inline:[ \t]*$", ln.rstrip("\n")) for ln in leftover):
            del lines[sec2[0]:sec2[1]]
    commit(path, original, tidy("".join(lines)))
    emit({"removed": True, "rule": target[2], "index": n, "remaining": len(items2), "acl_mode": "inline"})


# ---------------------------------------------------------------- 按用户分流
#   写出来的形态 (示例):
#     acl:
#       rules:
#         - outbound: viasocks
#           match: 'auth.id == "alice"'
#         - legacy: |
#             reject(geoip:cn)        ← 老 inline 规则原样搬进来, 顺序不变
#         - outbound: direct
#   顺序: 新的按用户规则**插在最前面**(按用户规则优先于后面那些 catch-all),
#         老的 legacy 条目留在原位; 老 inline 规则整体搬成第一个 legacy 块。
def mode_check_rule_add_user(path, user, tag):
    original = read(path)
    lines = original.splitlines(keepends=True)
    _sec, names = outbound_items(lines)
    if tag not in names and tag not in ("direct", "reject", "default"):
        fail("出站不存在: %s (现有: %s; 内建: direct, reject, default)" % (tag, ", ".join(names) or "无"), 4)
    mode = acl_guard_writable(lines)
    expr = user_expr(user)
    if mode == "rules":
        _a, _r, ritems = rules_items(lines)
        for i, d in enumerate(ritems):
            if d["kind"] == "rule" and d["match"] == expr:
                if d["outbound"].lower() == tag.lower():
                    emit({"exists": True, "added": False, "duplicate": True,
                          "rule": "%s(user:%s)" % (tag, user), "match": expr,
                          "index": i + 1, "acl_mode": "rules"})
                fail("用户 %s 已经有一条按用户规则 (出站 %s), 先删掉它再换出站" % (user, d["outbound"] or "?"), 5)
    emit({"exists": False, "rule": "%s(user:%s)" % (tag, user), "match": expr,
          "index": 1, "acl_mode": "rules", "migrate_from": mode})


def mode_rule_add_user(path, user, tag):
    original = read(path)
    lines = original.splitlines(keepends=True)
    _sec, names = outbound_items(lines)
    if tag not in names and tag not in ("direct", "reject", "default"):
        fail("出站不存在: %s" % tag, 4)
    mode = acl_guard_writable(lines)
    expr = user_expr(user)
    entry = fmt_rule_entry(tag, expr)
    if mode in ("none", "inline"):
        # 迁移: 老 inline 规则逐条搬进 rules 的一个 legacy:| 块 (保持原顺序),
        # 再把按用户规则插到最前面。内核不允许 inline 与 rules 并存。
        _a, _inline, items = acl_items(lines)
        legacy_lines = [t for _s, _e, t in items]
        body = ["acl:\n", "  rules:\n", entry]
        if legacy_lines:
            body.append("    - legacy: |\n")
            for t in legacy_lines:
                body.append("        %s\n" % t)
        _mode2, acl_sec = acl_mode(lines)
        if acl_sec is None:
            text = original.rstrip("\n") + "\n\n" + "".join(body)
        else:
            lines[acl_sec[0]:acl_sec[1]] = body
            text = "".join(lines)
        commit(path, original, tidy(text))
        emit({"added": True, "duplicate": False, "rule": "%s(user:%s)" % (tag, user),
              "match": expr, "index": 1, "acl_mode": "rules",
              "migrated_legacy_rules": len(legacy_lines), "migrate_from": mode})

    # mode == rules: 插到最前面 (按用户规则优先)
    _a, ridx, ritems = rules_items(lines)
    for i, d in enumerate(ritems):
        if d["kind"] == "rule" and d["match"] == expr:
            if d["outbound"].lower() == tag.lower():
                emit({"added": False, "duplicate": True, "rule": "%s(user:%s)" % (tag, user),
                      "match": expr, "index": i + 1, "acl_mode": "rules"})
            fail("用户 %s 已经有一条按用户规则 (出站 %s), 先删掉它再换出站" % (user, d["outbound"] or "?"), 5)
    if ridx is None:
        fail("acl 段里没有 rules: 列表 (acl 段可能是 acl.file/rulesFile), 拒绝写入", 5)
    lines.insert(ridx + 1, entry)
    commit(path, original, tidy("".join(lines)))
    emit({"added": True, "duplicate": False, "rule": "%s(user:%s)" % (tag, user),
          "match": expr, "index": 1, "acl_mode": "rules"})



def mode_clear(path):
    original = read(path)
    lines = original.splitlines(keepends=True)
    had = {"acl": False, "outbounds": False}
    # 先删后面的段, 避免行号错位
    for key in ("outbounds", "acl"):
        sec = section(lines, key)
        if sec:
            had[key] = True
            del lines[sec[0]:sec[1]]
    commit(path, original, tidy("".join(lines)))
    emit({"cleared": True, "removed_acl": had["acl"], "removed_outbounds": had["outbounds"]})


path = args[0] if args else ""
if mode == "check_outbound_add":
    mode_check_outbound_add(path, args[1])
elif mode == "check_rule_add":
    mode_check_rule_add(path, args[1], args[2], args[3])
elif mode == "check_rule_del":
    mode_check_rule_del(path, args[1], args[2])
elif mode == "check_clear":
    mode_check_clear(path)
elif mode == "outbound_add":
    mode_outbound_add(path, *args[1:7])
elif mode == "rule_add":
    mode_rule_add(path, args[1], args[2], args[3])
elif mode == "check_rule_add_user":
    mode_check_rule_add_user(path, args[1], args[2])
elif mode == "rule_add_user":
    mode_rule_add_user(path, args[1], args[2])
elif mode == "rule_del":
    mode_rule_del(path, args[1], args[2])
elif mode == "clear":
    mode_clear(path)
else:
    fail("未知编辑模式: %s" % mode, 2)
PYEOF
}

# 分流写核心: 预检(只读) → 备份(fail-closed) → 写入(原子替换 + YAML 自检)
# 预检保证「重复 / 越界」这类请求不产生写入, 也不留无意义的备份。

shunt_outbound_add_core() {
    # $1=yaml $2=tag $3=type(socks5|http) $4=addr $5=port $6=user $7=pass
    # http 类型允许 $4 直接给完整 URL (面板菜单的输入形态); kctl 传 host+port 由核心拼 URL
    local f="$1" tag="$2" typ="$3" addr="$4" port="$5" usr="${6:-}" pwd="${7:-}"
    SHUNT_ERR=""; SHUNT_RESULT_JSON=""; SHUNT_BAK_FILE=""
    [[ -n "$f" && -f "$f" ]] || { SHUNT_ERR="节点文件不存在: ${f:-<空>}"; return 4; }
    # 第一道闸: 字符集 (面板菜单与 kctl 都走这里, 不合法 → exit 2 且不写文件)
    shunt_tag_check "$tag" "出站名" || return 2
    case "$typ" in socks5|http) ;; *) SHUNT_ERR="出站类型只支持 socks5|http: '$typ'"; return 2 ;; esac
    [[ -n "$addr" ]] || { SHUNT_ERR="出站地址不能为空"; return 2; }
    if [[ "$typ" != "http" || "$addr" != *"://"* ]]; then
        [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) \
            || { SHUNT_ERR="端口非法: '${port}' (应为 1-65535)"; return 2; }
    fi

    local chk rc
    chk="$(_shunt_yaml_edit check_outbound_add "$f" "$tag")"; rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$chk" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="读取节点配置失败 (rc=$rc)"
        return "$rc"
    fi
    if [[ "$(_shunt_result_field "$chk" exists)" == "true" ]]; then
        local cf; cf="$(_shunt_result_field "$chk" conflict_with)"
        if [[ -n "$cf" && "$cf" != "$tag" ]]; then
            SHUNT_ERR="出站名已存在(大小写不敏感): '$tag' 与已有的 '$cf' 是同一个出站 (内核会把名字转小写), 请换一个"
        else
            SHUNT_ERR="出站名已存在: $tag"
        fi
        return 5
    fi

    shunt_backup_core "$(shunt_node_label "$f")" "$f" || return 1
    SHUNT_RESULT_JSON="$(_shunt_yaml_edit outbound_add "$f" "$tag" "$typ" "$addr" "$port" "$usr" "$pwd")"
    rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$SHUNT_RESULT_JSON" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="写入出站失败 (rc=$rc)"
        return "$rc"
    fi
    return 0
}

shunt_rule_add_core() {
    # $1=yaml $2=match(domain|suffix|keyword|ip|regexp|geoip|geosite|all|user) $3=value $4=outbound
    #   match=user 时 $3=用户名 (auth.userpass 里的名字), 走 acl.rules + auth.id (需要内核 >=2.14.0)
    local f="$1" match="$2" value="$3" tag="$4"
    SHUNT_ERR=""; SHUNT_RESULT_JSON=""; SHUNT_BAK_FILE=""
    [[ -n "$f" && -f "$f" ]] || { SHUNT_ERR="节点文件不存在: ${f:-<空>}"; return 4; }
    if [[ "$match" == "user" ]]; then
        shunt_user_rule_add_core "$f" "$value" "$tag"
        return $?
    fi
    case "$match" in
        domain|suffix|keyword|ip|regexp|geoip|geosite|all) ;;
        *) SHUNT_ERR="匹配类型不支持: '$match' (可用: domain|suffix|keyword|ip|regexp|geoip|geosite|all|user)"; return 2 ;;
    esac
    if [[ "$match" != "all" && -z "$value" ]]; then SHUNT_ERR="表达式不能为空"; return 2; fi
    case "$value" in
        # 值里允许括号: idiomatic 正则 ^ads\.(x|y)$ 必须带括号, 而 hysteria 用「第一个 ( 到
        # 最后一个 )」定界 (实测 reject(regexp:^ads\.(x|y)$) 可正常加载)。只挡换行, 防注入。
        *$'\n'*|*$'\r'*) SHUNT_ERR="表达式里不能有换行: '$value'"; return 2 ;;
    esac
    # 引用型校验: 出站名允许内建 direct/reject/default (内核内建出口, 不必显式定义),
    # 但仍必须是 [A-Za-z0-9_] —— 否则内核 ACL 解析器连行都读不进去。
    shunt_tag_check "$tag" "规则里的出站名" 1 || return 2

    local chk rc
    chk="$(_shunt_yaml_edit check_rule_add "$f" "$match" "$value" "$tag")"; rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$chk" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="读取节点配置失败 (rc=$rc)"
        return "$rc"
    fi
    if [[ "$(_shunt_result_field "$chk" exists)" == "true" ]]; then
        # 幂等: 同一条规则重复添加 → 不写、不备份, 直接返回 added:false
        SHUNT_RESULT_JSON="$chk"
        return 0
    fi

    shunt_backup_core "$(shunt_node_label "$f")" "$f" || return 1
    SHUNT_RESULT_JSON="$(_shunt_yaml_edit rule_add "$f" "$match" "$value" "$tag")"
    rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$SHUNT_RESULT_JSON" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="写入规则失败 (rc=$rc)"
        return "$rc"
    fi
    return 0
}

shunt_rule_del_core() {
    # $1=yaml $2=编号(可空) $3=表达式(可空); 二选一
    local f="$1" index="${2:-}" value="${3:-}"
    SHUNT_ERR=""; SHUNT_RESULT_JSON=""; SHUNT_BAK_FILE=""
    [[ -n "$f" && -f "$f" ]] || { SHUNT_ERR="节点文件不存在: ${f:-<空>}"; return 4; }
    if [[ -z "$index" && -z "$value" ]]; then SHUNT_ERR="需要规则编号或表达式"; return 2; fi
    if [[ -n "$index" && -n "$value" ]]; then SHUNT_ERR="编号与表达式只能二选一"; return 2; fi
    if [[ -n "$index" ]]; then
        [[ "$index" =~ ^[0-9]{1,6}$ ]] && (( 10#$index >= 1 )) \
            || { SHUNT_ERR="规则编号非法: '$index'"; return 2; }
    fi
    # --value 若整条规则文本 (TAG(matcher:...)) 形态, TAG 部分同样要过字符集闸:
    #   历史遗留的非法名 (如 pcc-ccs-s5(...)) 会在这里被拦, 错误信息里给出
    #   "用 --index 按编号删除" 的替代路径, 不会因此删不掉旧规则。
    if [[ -n "$value" ]]; then
        local vtag; vtag="$(shunt_tag_prefix_of_rule "$value")"
        if [[ -n "$vtag" ]] && ! shunt_tag_check "$vtag" "规则里的出站名" 1; then
            SHUNT_ERR="${SHUNT_ERR}；如需删除历史遗留的非法出站名规则, 请改用 --index <编号> 按编号删除 (编号见 server shunt show)"
            return 2
        fi
    fi

    local chk rc
    chk="$(_shunt_yaml_edit check_rule_del "$f" "$index" "$value")"; rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$chk" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="读取节点配置失败 (rc=$rc)"
        return "$rc"
    fi

    shunt_backup_core "$(shunt_node_label "$f")" "$f" || return 1
    SHUNT_RESULT_JSON="$(_shunt_yaml_edit rule_del "$f" "$index" "$value")"
    rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$SHUNT_RESULT_JSON" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="删除规则失败 (rc=$rc)"
        return "$rc"
    fi
    return 0
}

shunt_user_rule_add_core() {
    # $1=yaml $2=用户名 (auth.userpass 里的名字, 区分大小写) $3=出站名
    # 语义: "这个用户的所有流量走 <出站>" → acl.rules 里插一条 `auth.id == "<用户名>"`。
    # 三种典型用法: 出站=某个 socks5/http 出站(不同出口) / direct(直连) / reject(封掉该用户)。
    # 返回: 0 成功 / 2 参数 / 3 内核不支持(<2.14.0) / 4 出站不存在 / 5 冲突 / 1 备份·写入失败
    local f="$1" user="$2" tag="$3"
    SHUNT_ERR=""; SHUNT_RESULT_JSON=""; SHUNT_BAK_FILE=""
    [[ -n "$f" && -f "$f" ]] || { SHUNT_ERR="节点文件不存在: ${f:-<空>}"; return 4; }
    # 第一道闸: 内核版本 (2.12.3 上写 acl.rules 会被静默忽略 → 必须拒绝)
    if ! user_acl_version_ok; then
        SHUNT_ERR="$USER_ACL_GATE_ERR"
        return 3
    fi
    shunt_user_name_check "$user" || return 2
    shunt_tag_check "$tag" "规则里的出站名" 1 || return 2

    local chk rc
    chk="$(_shunt_yaml_edit check_rule_add_user "$f" "$user" "$tag")"; rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$chk" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="读取节点配置失败 (rc=$rc)"
        return "$rc"
    fi
    if [[ "$(_shunt_result_field "$chk" exists)" == "true" ]]; then
        # 幂等: 同一用户同一出站的规则重复添加 → 不写、不备份
        SHUNT_RESULT_JSON="$chk"
        return 0
    fi

    shunt_backup_core "$(shunt_node_label "$f")" "$f" || return 1
    SHUNT_RESULT_JSON="$(_shunt_yaml_edit rule_add_user "$f" "$user" "$tag")"
    rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$SHUNT_RESULT_JSON" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="写入按用户分流规则失败 (rc=$rc)"
        return "$rc"
    fi
    return 0
}

shunt_clear_core() {
    # $1=yaml → 删除 acl + outbounds 两段 (保留 listen/cert/masquerade 等其它配置)
    local f="$1"
    SHUNT_ERR=""; SHUNT_RESULT_JSON=""; SHUNT_BAK_FILE=""
    [[ -n "$f" && -f "$f" ]] || { SHUNT_ERR="节点文件不存在: ${f:-<空>}"; return 4; }

    local chk rc
    chk="$(_shunt_yaml_edit check_clear "$f")"; rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$chk" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="读取节点配置失败 (rc=$rc)"
        return "$rc"
    fi
    if [[ "$(_shunt_result_field "$chk" removed_acl)" == "false" \
       && "$(_shunt_result_field "$chk" removed_outbounds)" == "false" ]]; then
        # 已经是纯 direct: 幂等返回, 不写不备份
        SHUNT_RESULT_JSON='{"cleared":true,"removed_acl":false,"removed_outbounds":false}'
        return 0
    fi

    shunt_backup_core "$(shunt_node_label "$f")" "$f" || return 1
    SHUNT_RESULT_JSON="$(_shunt_yaml_edit clear "$f")"
    rc=$?
    if (( rc != 0 )); then
        SHUNT_ERR="$(_shunt_result_field "$SHUNT_RESULT_JSON" err)"
        [[ -z "$SHUNT_ERR" ]] && SHUNT_ERR="清空分流失败 (rc=$rc)"
        return "$rc"
    fi
    return 0
}

# =====================================================================
# apply 状态机: 静态校验 → 内核预检 → 重启 → 轮询确认 → 失败回滚 → 回滚校验
#   旧实现的缺陷 (2026-12-05 server-a 事故): `systemctl restart` 返回 0 就报 restarted:true,
#   但进程可能**立刻** FATAL 退出 → 调用方得到"成功", 真机上节点其实已经挂了。
#   新判据: restart 之后必须轮询 `systemctl is-active`, 看到 active 才算成功;
#           否则用**本次写前备份**回滚, 回滚后同样必须再看到 active 才算回滚成功。
#   五态 (SHUNT_APPLY_STATE / code / 退出码):
#     APPLIED           ok:true  code:OK               exit 0  新配置已 active
#     VALIDATION_FAILED ok:false code:VALIDATION_FAILED exit 1 静态校验不过 (不重启)
#     PREFLIGHT_FAILED  ok:false code:PREFLIGHT_FAILED exit 1  内核预检不过 (生产文件未改/未重启)
#     RESTART_FAILED    ok:false code:RESTART_FAILED   exit 1  重启失败且无备份可回滚 (人工介入)
#     ROLLED_BACK       ok:false code:ROLLED_BACK      exit 1  已回滚到写前备份且回滚后 active
#     ROLLBACK_FAILED   ok:false code:ROLLBACK_FAILED  exit 1  回滚后仍不 active (message 带手工命令)
# 输出全局 (机器入口直接打包成 JSON; 菜单读同一批变量打印):
#   SHUNT_APPLY_STATE/CODE/MSG/JSON, SHUNT_UNIT, SHUNT_UNIT_STATE,
#   SHUNT_PREFLIGHT(ok|failed|skipped)/DETAIL, SHUNT_LOG_TAIL, SHUNT_KERNEL_ERROR,
#   SHUNT_ROLLBACK_BAK, SHUNT_FAILED_CFG_BAK, SHUNT_VALIDATED/RESTARTED/ROLLED_BACK
# =====================================================================
SHUNT_APPLY_WAIT_SECS="${SHUNT_APPLY_WAIT_SECS:-10}"      # 轮询 is-active 上限 (秒)
SHUNT_APPLY_POLL_SECS="${SHUNT_APPLY_POLL_SECS:-0.5}"     # 轮询间隔 (秒)
SHUNT_PREFLIGHT_TIMEOUT="${SHUNT_PREFLIGHT_TIMEOUT:-5}"   # 内核预检最长等待 (整秒)
SHUNT_RESTART_TIMEOUT="${SHUNT_RESTART_TIMEOUT:-30}"      # systemctl restart 超时 (秒)
# 超时预算: kctl 对机器入口的总超时是 120s → 预检5 + restart30 + 轮询10 + 回滚restart30 + 轮询10 = 85s, 留余量
SHUNT_PREFLIGHT_LOG=""
SHUNT_PREFLIGHT_REASON=""
SHUNT_PREFLIGHT_PORT=""

_shunt_strip_ansi() {  # 去掉内核日志里的颜色控制符 (journalctl 里常见)
    sed 's/\x1b\[[0-9;]*[A-Za-z]//g' 2>/dev/null
}

_shunt_unit_state() {  # $1=unit → is-active 的输出 (active/failed/activating/inactive/unknown)
    local s
    s=$(systemctl is-active "$1" 2>/dev/null | head -n 1 | tr -d '\r\n')
    printf '%s' "${s:-unknown}"
}

_shunt_wait_unit_active() {
    # $1=unit $2=超时秒 → 0 看到 active / 1 其余 (SHUNT_UNIT_STATE=最后一次看到的状态)
    local unit="$1" limit="${2:-10}" deadline state
    deadline=$(( $(date +%s%N 2>/dev/null || echo $(( $(date +%s) * 1000000000 ))) / 1000000 + limit * 1000 ))
    SHUNT_UNIT_STATE=""
    while :; do
        state="$(_shunt_unit_state "$unit")"
        SHUNT_UNIT_STATE="$state"
        [[ "$state" == "active" ]] && return 0
        [[ "$state" == "failed" ]] && return 1     # 明确失败: 不必等满 10s
        (( $(date +%s%N 2>/dev/null || echo $(( $(date +%s) * 1000000000 ))) / 1000000 >= deadline )) && return 1
        sleep "$SHUNT_APPLY_POLL_SECS"
    done
}

_shunt_journal_tail() {  # $1=unit → 最近 20 行内核日志 (优先 journalctl, 退回 systemctl status)
    local unit="$1" out=""
    if command -v journalctl >/dev/null 2>&1; then
        out=$(journalctl -u "$unit" -n 20 --no-pager 2>/dev/null)
    fi
    [[ -z "$out" ]] && out=$(systemctl status "$unit" --no-pager -n 20 2>&1)
    printf '%s\n' "$out" | _shunt_strip_ansi | tail -n 20
}

_shunt_fatal_text() {  # $1=日志文本 → FATAL 原文(去掉控制符); 没有 FATAL 就取最后一条非空行
    local line
    line=$(printf '%s\n' "$1" | grep -a 'FATAL' | tail -n 1)
    [[ -z "$line" ]] && line=$(printf '%s\n' "$1" | grep -av '^[[:space:]]*$' | tail -n 1)
    printf '%s\n' "$line" | _shunt_strip_ansi | sed 's/^[[:space:]]*//' | head -n 1
}

_shunt_latest_backup() {
    # $1=节点标签 $2=当前节点 yaml → 打印最新一份"写前"备份 (无则空)
    # 备份用 cp -p 复制, mtime = 写前那一刻的 yaml mtime, 所以正常写流程里
    # 备份一定比当前 yaml 旧。反过来, 若某人手工用 cp -p 把老备份盖回去,
    # 当前 yaml 的 mtime 会变老, 这时"比当前配置还新"的备份就不是写前状态了 ——
    # 跳过它, 宁可回不了滚(RESTART_FAILED)也不要把更晚的坏状态覆盖回去。
    local label="$1" ref="${2:-}" b best=""
    [[ -d "$SHUNT_BAK_DIR" ]] || return 0
    shopt -s nullglob
    for b in "$SHUNT_BAK_DIR/$label"-*.yaml; do
        [[ -s "$b" ]] || continue
        [[ -n "$ref" && -f "$ref" && "$b" -nt "$ref" ]] && continue
        if [[ -z "$best" || "$b" -nt "$best" ]]; then best="$b"; fi
    done
    shopt -u nullglob
    printf '%s' "$best"
}

_shunt_restore_file() {  # $1=备份 $2=目标 → 0 且目标内容与备份逐字节一致
    local src="$1" dst="$2" tmp
    [[ -s "$src" && -f "$dst" ]] || return 1
    tmp="$(dirname "$dst")/.shunt-restore-$$.yaml"
    rm -f -- "$tmp" 2>/dev/null
    cp -p -- "$src" "$tmp" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null; return 1; }
    mv -f -- "$tmp" "$dst" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null; return 1; }
    cmp -s -- "$src" "$dst"
}

_shunt_find_hysteria() {  # 找到内核二进制 (HY2_HYSTERIA_BIN 可覆盖: 测试/非常规安装)
    local c
    for c in "${HY2_HYSTERIA_BIN:-}" "${HY2_ROOT:+$HY2_ROOT/hysteria}" /usr/local/bin/hysteria /usr/bin/hysteria; do
        [[ -n "$c" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
    done
    c=$(command -v hysteria 2>/dev/null) && [[ -n "$c" ]] && { printf '%s' "$c"; return 0; }
    return 1
}

_shunt_preflight_candidate() {
    # $1=节点 yaml $2=输出候选文件 → 0 成功并打印给内核用的端口(可能带区间)
    # 只改 listen, 且为了"不误判"把监听地址收敛成 :端口 (不绑原 host —— 预检只验证解析,
    # 原 host 可能是本机没有的地址)。端口跳跃区间保持区间长度、整体平移到随机高位段。
    python3 - "$1" "$2" <<'PY'
import random
import re
import socket
import sys

src, out = sys.argv[1], sys.argv[2]
try:
    text = open(src, encoding="utf-8").read()
except Exception as e:
    sys.exit("读取节点配置失败: %s" % e)


def port_free(p):
    """TCP 与 UDP 都能 bind 才算没人占 (hysteria 同时占 TCP/UDP)"""
    for typ in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        s = socket.socket(socket.AF_INET, typ)
        try:
            s.bind(("127.0.0.1", p))
        except OSError:
            return False
        finally:
            s.close()
    return True


def free_high_port(span=0):
    """在 30000-60999 里随机挑一个"当前没人监听"的高位端口; span=端口跳跃区间长度。
    先直接探测高位段, 探不到才退回让内核分配 (沙箱的 ephemeral 段可能是低位)。"""
    hi = 60999 - span
    if hi > 30000:
        for _ in range(200):
            p = random.randint(30000, hi)
            if port_free(p):
                return p
    for _ in range(50):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.bind(("127.0.0.1", 0))
            return s.getsockname()[1]
        finally:
            s.close()
    raise SystemExit("找不到空闲端口")


m = re.search(r'^([ \t]*)listen:[ \t]*(.*)$', text, flags=re.M)
if not m:
    raise SystemExit("配置里没有 listen 行")
raw = m.group(2).split("#", 1)[0].strip()
quote = ""
if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in "\"'":
    quote, raw = raw[0], raw[1:-1]
portpart = raw.rsplit(":", 1)[-1]
rng = re.match(r'^(\d+)(?:-(\d+))?$', portpart)
if not rng:
    raise SystemExit("listen 端口形态无法解析: %r" % m.group(2))
start = int(rng.group(1))
end = int(rng.group(2) or rng.group(1))
newport = free_high_port(end - start)
ports = str(newport) if end == start else "%d-%d" % (newport, newport + (end - start))
newval = "%s:%s%s" % (quote, ports, quote)
text = text[:m.start(2)] + newval + text[m.end(2):]   # 只替换值本身, 保留原缩进/空格
open(out, "w", encoding="utf-8").write(text)
print(ports)
PY
}

_shunt_preflight_run() {
    # $1=候选 yaml → 0 解析通过 / 1 内核拒绝(SHUNT_PREFLIGHT_LOG 有原文) / 2 跳过 / 3 端口被抢,可重试
    #   判据: 出现 "server up and running" = 解析通过 (随即 SIGTERM);
    #         出现 FATAL / invalid config = 解析失败; 二进制缺失/超时/旧内核不认标志 = 跳过。
    local cand="$1" bin logf pid waited limit verdict="" reason=""
    SHUNT_PREFLIGHT_LOG=""; SHUNT_PREFLIGHT_REASON=""
    bin="$(_shunt_find_hysteria)" || { SHUNT_PREFLIGHT_REASON="未找到 hysteria 二进制, 降级跳过预检"; return 2; }
    logf=$(mktemp "${TMPDIR:-/tmp}/hy2-preflight-log.XXXXXX" 2>/dev/null) || { SHUNT_PREFLIGHT_REASON="无法创建预检日志, 降级跳过"; return 2; }
    "$bin" server --disable-update-check -c "$cand" >"$logf" 2>&1 &
    pid=$!
    limit=$(( SHUNT_PREFLIGHT_TIMEOUT * 10 ))
    while (( waited < limit )); do
        if grep -aq "server up and running" "$logf"; then verdict="ok"; break; fi
        if grep -aq "invalid config\|FATAL" "$logf"; then verdict="failed"; break; fi
        if grep -aq "unknown flag\|flag provided but not defined" "$logf"; then
            verdict="skip"; reason="内核版本不认 --disable-update-check, 降级跳过预检"; break
        fi
        kill -0 "$pid" 2>/dev/null || { verdict="gone"; break; }
        sleep 0.1
        waited=$((waited + 1))
    done
    kill -TERM "$pid" 2>/dev/null
    waited=0
    while kill -0 "$pid" 2>/dev/null && (( waited < 20 )); do sleep 0.1; waited=$((waited + 1)); done
    kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    SHUNT_PREFLIGHT_LOG=$(cat "$logf" 2>/dev/null | _shunt_strip_ansi | tail -n 20)
    rm -f -- "$logf" 2>/dev/null
    # 进程可能在第一次 grep 之前就退出(且最后一行还没落盘) → 收尾时再判一次, 避免把
    # "真 FATAL" 误判成"既没 up 也没 FATAL"而悄悄降级
    if [[ "$verdict" != "ok" ]]; then
        if grep -aq "server up and running" <<<"$SHUNT_PREFLIGHT_LOG"; then
            verdict="ok"
        elif grep -aq "invalid config\|FATAL" <<<"$SHUNT_PREFLIGHT_LOG"; then
            verdict="failed"
        fi
    fi
    case "$verdict" in
        ok) return 0 ;;
        failed)
            if grep -aq "address already in use\|bind: " <<<"$SHUNT_PREFLIGHT_LOG"; then
                SHUNT_PREFLIGHT_REASON="预检端口被抢占, 重试中"; return 3
            fi
            # ★ 环境级失败 (沙箱/容器缺 nftables/Netlink、没权限) 不是配置错误:
            #   降级为跳过, 否则会把"真机上能起来"的配置误拦在 apply 之前。
            if grep -aq "nft \[\|Netlink\|operation not permitted\|permission denied" <<<"$SHUNT_PREFLIGHT_LOG"; then
                SHUNT_PREFLIGHT_REASON="内核因本机环境限制而启动失败 (非配置语法问题), 降级跳过预检"
                return 2
            fi
            return 1 ;;
        skip) SHUNT_PREFLIGHT_REASON="$reason"; return 2 ;;
        *) SHUNT_PREFLIGHT_REASON="${SHUNT_PREFLIGHT_TIMEOUT}s 内既没看到 'server up and running' 也没看到 FATAL, 降级跳过预检"; return 2 ;;
    esac
}

_shunt_preflight() {  # $1=节点 yaml $2=工作目录 → 0 ok / 1 内核拒绝 / 2 跳过
    local src="$1" dir="$2" try=1 cand rc
    while (( try <= 2 )); do
        cand="$dir/candidate-$try.yaml"
        if ! SHUNT_PREFLIGHT_PORT=$(_shunt_preflight_candidate "$src" "$cand" 2>"$dir/candidate.err"); then
            SHUNT_PREFLIGHT_REASON="无法生成预检候选: $(tail -n 1 "$dir/candidate.err" 2>/dev/null)"
            return 2
        fi
        _shunt_preflight_run "$cand"; rc=$?
        (( rc == 3 )) || return "$rc"
        try=$((try + 1))
    done
    SHUNT_PREFLIGHT_REASON="预检端口连续被抢占, 降级跳过预检"
    return 2
}

_shunt_apply_render() {
    # 用当前全局状态拼一行 JSON (五种终态各调用一次; 字段固定, 前端可直接消费)
    local ok="false" errs_json tail_json
    [[ "${SHUNT_APPLY_STATE:-}" == "APPLIED" ]] && ok="true"
    errs_json=$(printf '%s\n' "${SHUNT_ERRORS:-}" | hy2_json_list)
    tail_json=$(printf '%s\n' "${SHUNT_LOG_TAIL:-}" | hy2_json_list)
    SHUNT_APPLY_JSON="{\"ok\":$ok,\"code\":$(hy2_json_str "${SHUNT_APPLY_CODE:-INTERNAL}"),\"message\":$(hy2_json_str "${SHUNT_APPLY_MSG:-${SHUNT_ERR:-}}"),\"name\":$(hy2_json_str "${SHUNT_APPLY_NAME:-}"),\"file\":$(hy2_json_str "${SHUNT_APPLY_FILE:-}"),\"unit\":$(hy2_json_str "${SHUNT_UNIT:-}"),\"validated\":$(hy2_bool "${SHUNT_VALIDATED:-}"),\"preflight\":$(hy2_json_str "${SHUNT_PREFLIGHT:-skipped}"),\"preflight_detail\":$(hy2_json_str "${SHUNT_PREFLIGHT_DETAIL:-}"),\"restarted\":$(hy2_bool "${SHUNT_RESTARTED:-}"),\"rolled_back\":$(hy2_bool "${SHUNT_ROLLED_BACK:-}"),\"rollback_verified\":$(hy2_bool "${SHUNT_ROLLBACK_VERIFIED:-}"),\"rollback_restarted\":$(hy2_bool "${SHUNT_ROLLBACK_RESTARTED:-}"),\"rollback_backup\":$(hy2_json_str "${SHUNT_ROLLBACK_BAK:-}"),\"failed_config_backup\":$(hy2_json_str "${SHUNT_FAILED_CFG_BAK:-}"),\"unit_state\":$(hy2_json_str "${SHUNT_FAIL_STATE:-${SHUNT_UNIT_STATE:-}}"),\"final_state\":$(hy2_json_str "${SHUNT_FINAL_STATE:-${SHUNT_UNIT_STATE:-}}"),\"kernel_error\":$(hy2_json_str "${SHUNT_KERNEL_ERROR:-}"),\"errors\":$errs_json,\"log_tail\":$tail_json}"
}

shunt_apply_core() {
    # $1=yaml $2=节点名 [$3=回滚备份路径; 空=自动取该节点"最新一份备份"]
    # → 0 已生效(active) / 1 任一失败(含已回滚) / 2 参数 / 4 文件不存在
    # 注意: 这里只重启, 不写 yaml; 写 yaml 的是 shunt_*_add/del/clear_core。
    local f="$1" node="${2:-}" bak_hint="${3:-}" out rc unit label
    SHUNT_ERR=""; SHUNT_ERRORS=""; SHUNT_UNIT=""; SHUNT_APPLY_STATE=""; SHUNT_APPLY_CODE=""; SHUNT_APPLY_MSG=""
    SHUNT_APPLY_JSON=""; SHUNT_ROLLBACK_BAK=""; SHUNT_ROLLBACK_VERIFIED=""; SHUNT_ROLLBACK_RESTARTED=""
    SHUNT_FAILED_CFG_BAK=""; SHUNT_UNIT_STATE=""; SHUNT_LOG_TAIL=""; SHUNT_KERNEL_ERROR=""
    SHUNT_FAIL_STATE=""; SHUNT_FINAL_STATE=""
    SHUNT_VALIDATED=""; SHUNT_RESTARTED=""; SHUNT_ROLLED_BACK=""
    SHUNT_PREFLIGHT="skipped"; SHUNT_PREFLIGHT_DETAIL=""; SHUNT_PREFLIGHT_PORT=""
    SHUNT_APPLY_NAME="$node"; SHUNT_APPLY_FILE="$f"

    [[ -f "$f" ]] || { SHUNT_ERR="节点文件不存在: ${f:-<空>}"; return 4; }
    [[ -n "$node" ]] || { SHUNT_ERR="缺少节点名"; return 2; }
    unit="hysteria-server@${node}.service"
    [[ "$node" == "default" ]] && unit="hysteria-server.service"
    SHUNT_UNIT="$unit"
    label="$(shunt_node_label "$f")"

    # 回滚目标: 显式给的备份优先; 否则取该节点最新一份备份 (= 本次写操作写前留的那份)。
    # kctl 的写与 apply 是两次独立进程, 靠这个约定把"写前状态"接上; 也可用 --backup 指定。
    if [[ -n "$bak_hint" ]]; then
        [[ -s "$bak_hint" ]] && SHUNT_ROLLBACK_BAK="$bak_hint"
    else
        SHUNT_ROLLBACK_BAK="$(_shunt_latest_backup "$label" "$f")"
    fi

    # 1) 静态校验 (原有行为: 不通过绝不重启; 半截配置 + 重启 = 直接断流)
    if ! out=$(validate_node_cfg "$f" 2>&1); then
        SHUNT_ERRORS="$out"
        SHUNT_APPLY_STATE="VALIDATION_FAILED"; SHUNT_APPLY_CODE="VALIDATION_FAILED"
        SHUNT_ERR="配置校验失败, 未重启 $unit"
        SHUNT_APPLY_MSG="$SHUNT_ERR"
        _shunt_apply_render
        return 1
    fi
    SHUNT_VALIDATED="true"

    # 2) 内核预检 (必修 3): 候选副本(随机高位端口) → 真内核解析一遍, 不写生产文件、不占生产端口
    local dir
    dir=$(mktemp -d "${TMPDIR:-/tmp}/hy2-preflight.XXXXXX" 2>/dev/null)
    if [[ -n "$dir" ]]; then
        local pf
        _shunt_preflight "$f" "$dir"; pf=$?
        rm -rf -- "$dir" 2>/dev/null
        case "$pf" in
            0) SHUNT_PREFLIGHT="ok"; SHUNT_PREFLIGHT_DETAIL="内核解析通过 (候选副本 listen :${SHUNT_PREFLIGHT_PORT})" ;;
            1)
                SHUNT_PREFLIGHT="failed"
                SHUNT_PREFLIGHT_DETAIL="内核拒绝候选副本 (listen :${SHUNT_PREFLIGHT_PORT}); 生产文件未改, 未重启 $unit"
                SHUNT_ERRORS="$SHUNT_PREFLIGHT_LOG"
                SHUNT_KERNEL_ERROR="$(_shunt_fatal_text "$SHUNT_PREFLIGHT_LOG")"
                SHUNT_LOG_TAIL="$SHUNT_PREFLIGHT_LOG"
                SHUNT_APPLY_STATE="PREFLIGHT_FAILED"; SHUNT_APPLY_CODE="PREFLIGHT_FAILED"
                SHUNT_ERR="内核预检失败, 已拒绝 apply (生产文件未改、未重启 $unit)。内核原文: ${SHUNT_KERNEL_ERROR:-见 log_tail}"
                SHUNT_APPLY_MSG="$SHUNT_ERR"
                _shunt_apply_render
                return 1 ;;
            2) SHUNT_PREFLIGHT="skipped"; SHUNT_PREFLIGHT_DETAIL="${SHUNT_PREFLIGHT_REASON:-未执行预检}" ;;
            *) SHUNT_PREFLIGHT="skipped"; SHUNT_PREFLIGHT_DETAIL="预检异常退出($pf), 降级跳过" ;;
        esac
    else
        SHUNT_PREFLIGHT="skipped"; SHUNT_PREFLIGHT_DETAIL="无法创建预检临时目录, 降级跳过"
    fi

    # 3) 重启 + 轮询: 唯一成功判据 = is-active 看到 active (restart 的返回码不作数)
    #   没有 systemctl 就没有"重启/回滚后验证"这回事: 直接失败, 不去做无意义的回滚
    if ! command -v systemctl >/dev/null 2>&1; then
        SHUNT_APPLY_STATE="RESTART_FAILED"; SHUNT_APPLY_CODE="RESTART_FAILED"
        SHUNT_FAIL_STATE="unknown"
        SHUNT_ERR="systemctl 不存在, 无法重启/验证 ${unit} (配置未改, 服务未动)"
        SHUNT_APPLY_MSG="$SHUNT_ERR"
        _shunt_apply_render
        return 1
    fi
    out=$(timeout "$SHUNT_RESTART_TIMEOUT" systemctl restart "$unit" 2>&1); rc=$?
    if _shunt_wait_unit_active "$unit" "$SHUNT_APPLY_WAIT_SECS"; then
        SHUNT_APPLY_STATE="APPLIED"; SHUNT_APPLY_CODE="OK"; SHUNT_RESTARTED="true"
        SHUNT_FINAL_STATE="${SHUNT_UNIT_STATE:-active}"
        SHUNT_APPLY_MSG="已重启并确认 ${unit} 为 active (预检: ${SHUNT_PREFLIGHT})"
        _shunt_apply_render
        return 0
    fi

    # 4) 失败: 收集内核原文 → 备份坏配置 → 回滚 → 回滚也要验证 active
    SHUNT_LOG_TAIL="$(_shunt_journal_tail "$unit")"
    [[ -n "$SHUNT_LOG_TAIL" ]] || SHUNT_LOG_TAIL=$(printf '%s\n' "$out" | tail -n 20)
    SHUNT_KERNEL_ERROR="$(_shunt_fatal_text "$SHUNT_LOG_TAIL")"
    # unit_state 字段记录"失败那一刻看到的状态"(failed/activating), 便于直接看出根因;
    # 回滚后的最终状态另放 final_state (顶层由 _shunt_apply_render 取 SHUNT_FINAL_STATE)
    SHUNT_FAIL_STATE="${SHUNT_UNIT_STATE:-unknown}"
    local fail_msg="重启后 $unit 未进入 active (最后状态: ${SHUNT_UNIT_STATE:-unknown})"
    [[ -n "$out" ]] && fail_msg="$fail_msg; systemctl restart: $(printf '%s\n' "$out" | tail -n 1)"

    if [[ -z "$SHUNT_ROLLBACK_BAK" ]]; then
        SHUNT_APPLY_STATE="RESTART_FAILED"; SHUNT_APPLY_CODE="RESTART_FAILED"
        SHUNT_ERRORS="${SHUNT_KERNEL_ERROR:-$(printf '%s\n' "$SHUNT_LOG_TAIL" | grep -av '^[[:space:]]*$' | tail -n 1)}"
        SHUNT_ERR="$fail_msg; 未找到可回滚备份 (目录 ${SHUNT_BAK_DIR}, 前缀 ${label}-) → 需人工修复。内核原文: ${SHUNT_KERNEL_ERROR:-无}"
        SHUNT_APPLY_MSG="$SHUNT_ERR"
        _shunt_apply_render
        return 1
    fi

    # 回滚前把"坏配置"另存一份: 即使回滚到较旧备份, 证据也不会丢
    mkdir -p -- "$SHUNT_BAK_DIR" 2>/dev/null
    local badcfg="${SHUNT_BAK_DIR}/${label}-failed-$(date +%Y%m%d-%H%M%S)-$$.yaml"
    cp -p -- "$f" "$badcfg" 2>/dev/null && SHUNT_FAILED_CFG_BAK="$badcfg"

    if ! _shunt_restore_file "$SHUNT_ROLLBACK_BAK" "$f"; then
        SHUNT_APPLY_STATE="ROLLBACK_FAILED"; SHUNT_APPLY_CODE="ROLLBACK_FAILED"
        SHUNT_ERRORS="${SHUNT_KERNEL_ERROR:-$(printf '%s\n' "$SHUNT_LOG_TAIL" | grep -av '^[[:space:]]*$' | tail -n 1)}"
        SHUNT_ERR="$fail_msg; 回滚失败: 无法把备份写回 ${f}。备份: ${SHUNT_ROLLBACK_BAK}。手工恢复: cp ${SHUNT_ROLLBACK_BAK} ${f} && systemctl restart ${unit}"
        SHUNT_APPLY_MSG="$SHUNT_ERR"
        _shunt_apply_render
        return 1
    fi

    # 回滚后必须再确认 active, 否则不算回滚成功
    out=$(timeout "$SHUNT_RESTART_TIMEOUT" systemctl restart "$unit" 2>&1); rc=$?
    if _shunt_wait_unit_active "$unit" "$SHUNT_APPLY_WAIT_SECS"; then
        SHUNT_APPLY_STATE="ROLLED_BACK"; SHUNT_APPLY_CODE="ROLLED_BACK"
        SHUNT_ROLLED_BACK="true"; SHUNT_ROLLBACK_VERIFIED="true"; SHUNT_ROLLBACK_RESTARTED="true"
        SHUNT_FINAL_STATE="${SHUNT_UNIT_STATE:-active}"
        SHUNT_ERRORS="${SHUNT_KERNEL_ERROR:-$(printf '%s\n' "$SHUNT_LOG_TAIL" | grep -av '^[[:space:]]*$' | tail -n 1)}"
        SHUNT_ERR="$fail_msg; 已用写前备份回滚并确认 active: ${SHUNT_ROLLBACK_BAK}。内核原文: ${SHUNT_KERNEL_ERROR:-见 log_tail}"
        SHUNT_APPLY_MSG="$SHUNT_ERR"
        _shunt_apply_render
        return 1
    fi

    # 回滚后仍起不来: 给出手工恢复命令 + 备份路径
    local rt
    rt="$(_shunt_journal_tail "$unit")"
    [[ -n "$rt" ]] && SHUNT_LOG_TAIL="${SHUNT_LOG_TAIL}"$'\n'"${rt}"
    SHUNT_APPLY_STATE="ROLLBACK_FAILED"; SHUNT_APPLY_CODE="ROLLBACK_FAILED"; SHUNT_ROLLED_BACK="true"
    SHUNT_FINAL_STATE="${SHUNT_UNIT_STATE:-unknown}"
    SHUNT_ERRORS="${SHUNT_KERNEL_ERROR:-$(printf '%s\n' "$SHUNT_LOG_TAIL" | grep -av '^[[:space:]]*$' | tail -n 1)}"
    SHUNT_ERR="$fail_msg; 回滚到 ${SHUNT_ROLLBACK_BAK} 后 ${unit} 仍未 active (最后状态: ${SHUNT_UNIT_STATE:-unknown})。手工恢复: cp ${SHUNT_ROLLBACK_BAK} ${f} && systemctl restart ${unit}; 查日志: journalctl -u ${unit} -n 50; 备份目录: ${SHUNT_BAK_DIR}${SHUNT_FAILED_CFG_BAK:+; 坏配置已存: ${SHUNT_FAILED_CFG_BAK}}"
    SHUNT_APPLY_MSG="$SHUNT_ERR"
    _shunt_apply_render
    return 1
}

# =====================================================================
# 节点启停核心 (`kctl server node start|stop|restart` 的唯一实现)
#   为什么单独一步: 建节点只写 yaml、不碰服务 (先看再动), 所以刚建完的节点
#   一定是"未启用"。要它跑起来必须显式 start —— 但 systemctl 的返回码**不能**
#   当成功判据: 进程可能立刻 FATAL 退出 (端口被占 / 证书没权限 / 配置被改坏),
#   退出码却是 0。判据与 shunt apply 同一套:
#     * start / restart 后轮询 `systemctl is-active` (0.5s × 10s), 看到 active 才算成功;
#     * 失败把内核 FATAL 原文 (`journalctl -u <unit> -n 20`) 与 final_state 一起返回;
#     * stop 幂等: 本来就没在跑 → ok:true / changed:false;
#     * stop **不** disable: 单元仍 enabled =「已停止」(下次开机还会起来);
#       disable 只发生在删除节点 (node_delete_core) 里。
#   $1=start|stop|restart  $2=节点名
#   退出码: 0 OK / 1 失败 (code=START_FAILED|RESTART_FAILED|STOP_FAILED) /
#           2 参数 / 4 节点不存在 / 7 缺 systemctl 或单元模板
#   输出全局: NODE_CTL_JSON(机器入口原样透传) / NODE_CTL_ERR / NODE_CTL_CODE
# =====================================================================
NODE_CTL_WAIT_SECS="${NODE_CTL_WAIT_SECS:-10}"     # 轮询 is-active 上限 (秒)
NODE_CTL_POLL_SECS="${NODE_CTL_POLL_SECS:-0.5}"    # 轮询间隔 (秒)
NODE_CTL_SETTLE_SECS="${NODE_CTL_SETTLE_SECS:-1.5}" # 看到 active 后再稳定观察这么久 (秒)
NODE_CTL_TIMEOUT="${NODE_CTL_TIMEOUT:-30}"         # systemctl start/stop/restart 超时 (秒)

node_unit() {  # $1=节点名 → 单元名 (default → hysteria-server.service, 其余走 @ 模板)
    [[ "${1:-}" == "default" ]] && printf 'hysteria-server.service' || printf 'hysteria-server@%s.service' "$1"
}

_node_ctl_now_ms() { date +%s%N 2>/dev/null | cut -c1-13 || echo $(( $(date +%s) * 1000 )); }

# 「真的 active」= ActiveState=active 且 SubState=running 且 MainPID≠0, 并且**稳得住**。
#   ★ 真机实测 (2026-12-05 server-a): 端口被占时 hysteria 进程起来立刻 FATAL 退出
#     ("listen udp :59860: bind: address already in use"), 但 `systemctl enable --now`
#     返回后第一次采样读到的仍是 active —— 只看一次 is-active 会把"起来就死"当成成功。
#     所以看到 active 后还要连续观察到 NODE_CTL_SETTLE_SECS 仍是 running 才算成功。
_node_ctl_settle_active() {  # $1=unit → 0 稳定 active / 1 掉出 active 或进程没了
    local unit="$1" deadline st sub pid
    deadline=$(( $(_node_ctl_now_ms) + ${NODE_CTL_SETTLE_SECS%.*} * 1000 ))
    while :; do
        st=$(systemctl show -p ActiveState --value "$unit" 2>/dev/null | head -n 1 | tr -d '\r\n')
        sub=$(systemctl show -p SubState --value "$unit" 2>/dev/null | head -n 1 | tr -d '\r\n')
        pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null | head -n 1 | tr -d '\r\n')
        NODE_CTL_STATE="${st:-unknown}"
        [[ "$st" == "active" && "$sub" == "running" && -n "$pid" && "$pid" != "0" ]] || return 1
        (( $(_node_ctl_now_ms) >= deadline )) && return 0
        sleep "$NODE_CTL_POLL_SECS"
    done
}

_node_ctl_wait_state() {  # $1=unit $2=期望状态(active|inactive) $3=超时秒 → 0 到达且(active 时)稳定
    # 先轮询到期望状态 (看到 failed 立刻失败, 不必等满 10s); 期望 active 时再做稳定性确认。
    local unit="$1" want="$2" limit="${3:-$NODE_CTL_WAIT_SECS}" deadline state seen=0
    deadline=$(( $(_node_ctl_now_ms) + limit * 1000 ))
    NODE_CTL_STATE=""
    while :; do
        state="$(_shunt_unit_state "$unit")"
        NODE_CTL_STATE="$state"
        if [[ "$state" == "$want" ]]; then seen=1; break; fi
        [[ "$want" == "active" && "$state" == "failed" ]] && return 1
        (( $(_node_ctl_now_ms) >= deadline )) && return 1
        sleep "$NODE_CTL_POLL_SECS"
    done
    (( seen )) || return 1
    [[ "$want" != "active" ]] && return 0
    _node_ctl_settle_active "$unit"
}

_node_ctl_render() {  # 把 NODE_CTL_* 变量收敛成一行 JSON (字段与 shunt apply 同一套命名)
    local tail_json='[]' ok=false
    [[ -n "${NODE_CTL_LOG_TAIL:-}" ]] && tail_json=$(printf '%s\n' "$NODE_CTL_LOG_TAIL" | hy2_json_list)
    [[ "${NODE_CTL_OK:-}" == "true" ]] && ok=true
    NODE_CTL_JSON="{\"ok\":$ok,\"code\":$(hy2_json_str "${NODE_CTL_CODE:-INTERNAL}"),\"message\":$(hy2_json_str "${NODE_CTL_MSG:-${NODE_CTL_ERR:-}}"),\"action\":$(hy2_json_str "${NODE_CTL_ACTION:-}"),\"name\":$(hy2_json_str "${NODE_CTL_NAME:-}"),\"unit\":$(hy2_json_str "${NODE_CTL_UNIT:-}"),\"file\":$(hy2_json_str "${NODE_CTL_FILE:-}"),\"changed\":$(hy2_bool "${NODE_CTL_CHANGED:-}"),\"previous_state\":$(hy2_json_str "${NODE_CTL_PREV:-}"),\"final_state\":$(hy2_json_str "${NODE_CTL_FINAL:-}"),\"enabled\":$(hy2_json_str "${NODE_CTL_ENABLED:-}"),\"kernel_error\":$(hy2_json_str "${NODE_CTL_KERNEL_ERROR:-}"),\"log_tail\":$tail_json}"
}

node_ctl_core() {
    local action="${1:-}" name="${2:-}" f unit prev enabled out rc
    NODE_CTL_JSON=""; NODE_CTL_ERR=""; NODE_CTL_CODE=""; NODE_CTL_MSG=""
    NODE_CTL_OK=""; NODE_CTL_CHANGED=""; NODE_CTL_PREV=""; NODE_CTL_FINAL=""
    NODE_CTL_KERNEL_ERROR=""; NODE_CTL_LOG_TAIL=""; NODE_CTL_STATE=""
    NODE_CTL_UNIT=""; NODE_CTL_ENABLED=""; NODE_CTL_ACTION="$action"; NODE_CTL_NAME="$name"
    case "$action" in
        start|stop|restart) ;;
        *) NODE_CTL_ERR="动作非法: '$action' (只支持 start|stop|restart)"; return 2 ;;
    esac
    if ! [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]]; then
        NODE_CTL_ERR="节点名非法: '$name'"; return 2
    fi
    f=$(node_file "$name")
    NODE_CTL_FILE="$f"
    [[ -f "$f" ]] || { NODE_CTL_ERR="节点不存在: $f"; return 4; }
    # 样本占位 default 不是真节点: 绝不 enable/start 裸单元(默认撞 UDP 443 必
    # failed); 顺手隔离清理, 按节点不存在报, 不假装启停成功。
    if [[ "$name" == "default" ]] && hy2_placeholder_config "$f"; then
        hy2_quarantine_placeholder_default >/dev/null 2>&1 || true
        NODE_CTL_UNIT="hysteria-server.service"
        NODE_CTL_ERR="default 是官方样本占位配置, 不是真节点 (已隔离样本并禁用裸单元; 建真节点走一键部署/多节点管理)"
        return 4
    fi
    unit=$(node_unit "$name")
    NODE_CTL_UNIT="$unit"
    if ! command -v systemctl >/dev/null 2>&1; then
        NODE_CTL_ERR="systemctl 不存在, 无法启停 $unit (节点文件 $f 未动)"
        return 7
    fi
    # 单元模板必须在: 没有它 start 只会得到 "Unit not found" 这种看不懂的错
    if ! systemctl cat "$unit" >/dev/null 2>&1; then
        NODE_CTL_ERR="缺少单元 $unit (hysteria-server@.service 模板未安装): 先重跑面板安装; 节点文件 $f 仍在, 未做任何改动"
        return 7
    fi

    prev="$(_shunt_unit_state "$unit")"
    NODE_CTL_PREV="$prev"
    enabled="$(systemctl is-enabled "$unit" 2>/dev/null | head -n 1 | tr -d '\r\n')"
    NODE_CTL_ENABLED="${enabled:-unknown}"

    # ---- 已经是目标状态: 幂等, 什么都不做 ----
    if [[ "$action" == "start" && "$prev" == "active" ]]; then
        NODE_CTL_OK="true"; NODE_CTL_CHANGED=""; NODE_CTL_CODE="OK"
        NODE_CTL_FINAL="active"
        NODE_CTL_MSG="节点 $name 本来就在运行 ($unit=active), 未做任何改动"
        _node_ctl_render; return 0
    fi
    if [[ "$action" == "stop" && "$prev" != "active" && "$prev" != "activating" ]]; then
        # stop 幂等: 本来就没跑 → ok:true changed:false (final_state 取实际值, 不编)
        NODE_CTL_OK="true"; NODE_CTL_CHANGED=""; NODE_CTL_CODE="OK"
        NODE_CTL_FINAL="$prev"
        NODE_CTL_MSG="节点 $name 本来就没在运行 ($unit=$prev), 未做任何改动"
        _node_ctl_render; return 0
    fi

    # ---- 执行 ----
    case "$action" in
        start)   out=$(timeout "$NODE_CTL_TIMEOUT" systemctl enable --now "$unit" 2>&1); rc=$? ;;
        restart) out=$(timeout "$NODE_CTL_TIMEOUT" systemctl restart "$unit" 2>&1); rc=$? ;;
        stop)    out=$(timeout "$NODE_CTL_TIMEOUT" systemctl stop "$unit" 2>&1); rc=$? ;;
    esac

    local want="active"
    [[ "$action" == "stop" ]] && want="inactive"
    if _node_ctl_wait_state "$unit" "$want" "$NODE_CTL_WAIT_SECS"; then
        NODE_CTL_OK="true"; NODE_CTL_CHANGED="true"; NODE_CTL_CODE="OK"
        NODE_CTL_FINAL="${NODE_CTL_STATE:-$want}"
        # enabled 要**动作之后**重读: start 走的是 enable --now, 动作前读到的会是 disabled
        NODE_CTL_ENABLED="$(systemctl is-enabled "$unit" 2>/dev/null | head -n 1 | tr -d '\r\n')"
        NODE_CTL_ENABLED="${NODE_CTL_ENABLED:-unknown}"
        case "$action" in
            stop)    NODE_CTL_MSG="节点 $name 已停止并确认 inactive ($unit=${NODE_CTL_FINAL})" ;;
            restart) NODE_CTL_MSG="节点 $name 已重启并确认 active ($unit=${NODE_CTL_FINAL})" ;;
            *)       NODE_CTL_MSG="节点 $name 已启动并确认 active ($unit=${NODE_CTL_FINAL})" ;;
        esac
        _node_ctl_render; return 0
    fi

    # ---- 失败: 收集内核原文 + final_state (不回滚: 配置没改过, 没什么可回滚的) ----
    # final_state 必须**重新读一次真实状态**: 进程"起来就死"时轮询曾经看到过 active,
    # 把那个值报成 final_state 会骗人 (真机实测: 端口冲突 → active 一瞬间 → failed)。
    NODE_CTL_FINAL="$(_shunt_unit_state "$unit")"
    [[ "$NODE_CTL_FINAL" == "unknown" || -z "$NODE_CTL_FINAL" ]] && NODE_CTL_FINAL="${NODE_CTL_STATE:-unknown}"
    NODE_CTL_LOG_TAIL="$(_shunt_journal_tail "$unit")"
    [[ -n "$NODE_CTL_LOG_TAIL" ]] || NODE_CTL_LOG_TAIL=$(printf '%s\n' "$out" | tail -n 20)
    NODE_CTL_KERNEL_ERROR="$(_shunt_fatal_text "$NODE_CTL_LOG_TAIL")"
    case "$action" in
        start)   NODE_CTL_CODE="START_FAILED" ;;
        restart) NODE_CTL_CODE="RESTART_FAILED" ;;
        stop)    NODE_CTL_CODE="STOP_FAILED" ;;
    esac
    local failmsg
    if [[ "$action" == "stop" ]]; then
        failmsg="停止后 $unit 仍是 ${NODE_CTL_FINAL} (预期 inactive)"
    else
        failmsg="${action} 后 $unit 没稳定在 active (最终状态: ${NODE_CTL_FINAL})"
    fi
    # 只有 systemctl 自己报错才把它的输出贴进来 (成功建 symlink 的噪音没必要)
    (( rc != 0 )) && [[ -n "$out" ]] && failmsg="$failmsg; systemctl: $(printf '%s\n' "$out" | tail -n 1)"
    if [[ -n "$NODE_CTL_KERNEL_ERROR" ]]; then
        failmsg="$failmsg。内核原文: ${NODE_CTL_KERNEL_ERROR}"
    else
        failmsg="$failmsg。没有内核 FATAL 原文, 看 log_tail 或 journalctl -u ${unit} -n 50"
    fi
    NODE_CTL_ERR="$failmsg"; NODE_CTL_MSG="$failmsg"
    _node_ctl_render
    return 1
}

# ---------- 交互菜单 (只做 read 输入 + 打印; 配置生成一律走上面的 core) ----------
shunt_add_outbound() {
    # $1=yaml  $2=type(socks5/http)
    local nf="$1" typ="$2" name addr usr pwd url host port
    if [[ "$typ" == "socks5" ]]; then
        print_info "预设 socks01: 127.0.0.1:33934 用户 DfD42wmG (直接回车即用此预设)"
    fi
    printf "出口名称: "
    read -r name || return 130
    name=$(echo "$name" | xargs)
    if [[ "$typ" == "socks5" ]]; then
        printf "SOCKS 服务地址 (回车=默认 127.0.0.1:33934): "
        read -r addr || return 130
        addr=$(echo "${addr:-127.0.0.1:33934}" | xargs)
        host="${addr%:*}"
        port="${addr##*:}"
        if [[ "$addr" != *:* || -z "$host" || ! "$port" =~ ^[0-9]+$ ]]; then
            print_error "地址格式应为 host:port"; return
        fi
        printf "用户名: "
        read -r usr || return 130
        printf "密码: "
        read -r pwd || return 130
    else
        printf "HTTP 代理 URL (例: http://user:pass@1.2.3.4:8080): "
        read -r url || return 130
        addr=$(echo "$url" | xargs)
        # http 形态: core 的 addr 参数就是完整 URL (由 core 原样写入 url:), 不需要 host/port
        host="$addr"; port=""
    fi
    if ! shunt_outbound_add_core "$nf" "$name" "$typ" "$host" "$port" "${usr:-}" "${pwd:-}"; then
        print_error "✗ 写入失败: ${SHUNT_ERR:-未知错误}"
        return 1
    fi
    print_ok "✓ 已写入出站 $name ($typ; 备份: ${SHUNT_BAK_FILE:-无})"
    print_info "⚠ 没有分流到该出口的请求统一走第一个 outbounds 列表项作为默认;"
    print_info "  若只想分流部分站点而剩余直连, 请在规则里加一行 direct(all) 且放在其它规则之后"
    local bak="${SHUNT_BAK_FILE:-}"
    shunt_apply "$nf" "$SHUNT_NODE" "$bak"
}

shunt_add_rule() {
    local nf="$1" sr1 mt match value tag
    echo "  1) reject(geoip:cn)        拒绝中国 IP"
    echo "  2) direct(geoip:cn)        中国 IP 直连"
    echo "  3) 自由填写 (匹配类型 + 表达式 + 出口)"
    read -p "选择: " sr1 || return 130
    case "$sr1" in
        1) match="geoip"; value="cn"; tag="reject" ;;
        2) match="geoip"; value="cn"; tag="direct" ;;
        3)
            echo "  匹配类型: 1)domain 2)suffix 3)keyword 4)regexp 5)ip 6)geoip 7)geosite 8)all"
            read -r -p "选择: " mt || return 130
            case "$mt" in
                1) match="domain" ;; 2) match="suffix" ;; 3) match="keyword" ;;
                4) match="regexp" ;; 5) match="ip" ;; 6) match="geoip" ;;
                7) match="geosite" ;; 8) match="all" ;;
                *) print_error "无效的匹配类型"; return ;;
            esac
            if [[ "$match" == "all" ]]; then
                value=""
            else
                read -r -p "表达式 (如 example.com / 1.2.3.0/24 / cn): " value || return 130
                value=$(echo "$value" | xargs)
            fi
            read -r -p "出口 (出站名 / direct / reject): " tag || return 130
            tag=$(echo "$tag" | xargs)
            ;;
        *) print_error "无效"; return ;;
    esac
    if ! shunt_rule_add_core "$nf" "$match" "$value" "$tag"; then
        print_error "✗ 写入失败: ${SHUNT_ERR:-未知错误}"
        return 1
    fi
    local added rule
    added="$(_shunt_result_field "$SHUNT_RESULT_JSON" added)"
    rule="$(_shunt_result_field "$SHUNT_RESULT_JSON" rule)"
    local bak="${SHUNT_BAK_FILE:-}"
    if [[ "$added" == "true" ]]; then
        print_ok "✓ 已写入规则 $rule (备份: ${SHUNT_BAK_FILE:-无})"
    else
        print_warning "规则 $rule 已存在, 未重复写入 (幂等)"
    fi
    shunt_apply "$nf" "$SHUNT_NODE" "$bak"
}

shunt_del_rule() {
    local nf="$1" dn
    read -p "要删除的规则编号: " dn || return 130
    [[ "$dn" =~ ^[0-9]+$ ]] || { print_error "编号必须是数字"; return; }
    if ! shunt_rule_del_core "$nf" "$dn" ""; then
        print_error "✗ 删除失败: ${SHUNT_ERR:-未知错误}"
        return 1
    fi
    local bak="${SHUNT_BAK_FILE:-}"
    print_ok "✓ 已删除规则 #$dn: $(_shunt_result_field "$SHUNT_RESULT_JSON" rule)"
    print_info "  剩余规则: $(_shunt_result_field "$SHUNT_RESULT_JSON" remaining) 条 (备份: ${SHUNT_BAK_FILE:-无})"
    shunt_apply "$nf" "$SHUNT_NODE" "$bak"
}

shunt_add_user_rule() {
    # 菜单薄封装: 只负责读输入 + 打印, 写入落到 shunt_user_rule_add_core (与 kctl
    # `server shunt rule add --match user` 同一实现)。
    local nf="$1" kind mu ob u i
    if ! user_acl_version_ok; then
        print_error "✗ ${USER_ACL_GATE_ERR}"
        print_info "  说明: 内核 <2.14.0 时 acl.rules + auth.id 会被**静默忽略**(配置能启动但不生效),"
        print_info "        所以这里拒绝写入。升级入口: 4.系统与内核 → 1.内核安装/升级(会重启全部节点)。"
        return 1
    fi
    print_info "当前内核: ${USER_ACL_KERNEL_VER} (按用户分流需要 >= ${USER_ACL_MIN_VER})"
    local -a _us=(); mapfile -t _us < <(node_auth_users "$nf")
    if ((${#_us[@]})); then
        echo "  该节点 auth.userpass 里的用户 (改用户要重启节点):"
        i=0
        for u in "${_us[@]}"; do i=$((i + 1)); echo "    $i) $u"; done
        echo "    （也可以直接输入列表外的用户名）"
    else
        print_warning "该节点的 auth 不是 userpass 多用户 (或没有用户): 按用户分流只对 auth.type=userpass 生效"
    fi
    read -r -p "用户名 (auth.id, 区分大小写): " mu || return 130
    mu=$(echo "$mu" | xargs 2>/dev/null || true)
    [[ -n "$mu" ]] || { print_error "用户名不能为空"; return 1; }
    echo "  三种做法:"
    echo "    1) 这个用户走**某个出站**(不同出口; 出站名见 1.查看当前分流)"
    echo "    2) 这个用户走 direct 直连 (其余人走出站)"
    echo "    3) 直接封掉这个用户 (reject)"
    read -r -p "选择 [1-3, 默认1]: " kind || return 130
    case "${kind:-1}" in
        1) read -r -p "  出站名 (socks5/http 出站, 或 direct/reject): " ob || return 130
           ob=$(echo "$ob" | xargs) ;;
        2) ob="direct" ;;
        3) ob="reject" ;;
        *) print_error "无效选择"; return 1 ;;
    esac
    [[ -n "$ob" ]] || { print_error "出站名不能为空"; return 1; }
    if ! shunt_user_rule_add_core "$nf" "$mu" "$ob"; then
        print_error "✗ 写入失败: ${SHUNT_ERR:-未知错误}"
        return 1
    fi
    local added rule migr
    added="$(_shunt_result_field "$SHUNT_RESULT_JSON" added)"
    rule="$(_shunt_result_field "$SHUNT_RESULT_JSON" rule)"
    migr="$(_shunt_result_field "$SHUNT_RESULT_JSON" migrated_legacy_rules)"
    local bak="${SHUNT_BAK_FILE:-}"
    if [[ "$added" == "true" ]]; then
        print_ok "✓ 已写入按用户规则 $rule (备份: ${SHUNT_BAK_FILE:-无})"
        [[ "${migr:-0}" != "0" ]] && print_info "  已把 $migr 条老的 inline 规则整体搬进 acl.rules 的 legacy 块 (内核不允许 inline 与 rules 并存)"
    else
        print_warning "规则 $rule 已存在, 未重复写入 (幂等)"
    fi
    shunt_apply "$nf" "$SHUNT_NODE" "$bak"
}

shunt_apply() {
    # $1=yaml $2=节点名(默认当前分流节点) $3=回滚备份(写前那份; 空=取该节点最新备份)
    local nf="$1" sn="${2:-$SHUNT_NODE}" bak="${3:-}"
    if shunt_apply_core "$nf" "$sn" "$bak"; then
        print_ok "✓ 已重启并确认 active, 分流生效 (节点 $sn, 单元 ${SHUNT_UNIT}; 预检 ${SHUNT_PREFLIGHT})"
    else
        case "${SHUNT_APPLY_STATE:-}" in
            ROLLED_BACK)
                print_warning "⚠ 新配置未起来, 已自动回滚到写前备份并确认 active (节点 $sn)"
                print_info "  备份: ${SHUNT_ROLLBACK_BAK:-无}"
                [[ -n "${SHUNT_KERNEL_ERROR:-}" ]] && print_info "  内核原文: ${SHUNT_KERNEL_ERROR}"
                ;;
            ROLLBACK_FAILED)
                print_error "✗ 回滚后 ${SHUNT_UNIT:-该节点} 仍不 active, 需要手工介入"
                printf '%s\n' "${SHUNT_ERR:-}" | sed 's/^/    /'
                ;;
            *)
                print_error "✗ ${SHUNT_ERR:-配置验证失败, 未重启}"
                ;;
        esac
        [[ -n "${SHUNT_ERRORS:-}" ]] && printf '%s\n' "$SHUNT_ERRORS" | sed 's/^/    /'
    fi
    return 0
}

shunt_clear() {
    local nf="$1" sn="$2"
    if ! shunt_clear_core "$nf"; then
        print_error "✗ 清空失败: ${SHUNT_ERR:-未知错误}"
        return 1
    fi
    local bak="${SHUNT_BAK_FILE:-}"
    print_ok "✓ 已将节点 $sn 回到纯 direct 直连 (删了 acl + outbounds; 备份: ${SHUNT_BAK_FILE:-无})"
    shunt_apply "$nf" "$sn" "$bak"
}

# (sys_kernel_menu 在此之下)

sys_kernel_version() {
    if command -v hysteria >/dev/null 2>&1; then
        echo "  内核路径 : $(command -v hysteria)"
        local kv; kv=$(hysteria version 2>/dev/null | grep -a "^Version" | head -1 | tr -d "\t")
        echo "  内核版本 : ${kv#Version:}  (主机底层)"
    else
        print_warning "未安装内核; 可在 3.整机初始化 安装"
    fi
}

sys_kernel_menu() {
    echo -e "
  ${GREEN}系统与内核${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 内核安装 / 升级 (同时会重启全部节点)
  ${GREEN}2.${PLAIN} 核查内核版本
  ${GREEN}3.${PLAIN} 整机初始化 / 重装 (装内核 + 默认节点, 覆盖式)
  ${GREEN}4.${PLAIN} 卸载全部 (危险)
  ${GREEN}0.${PLAIN} 返回
  (客户端内核在 2.客户端 → 7.内核管理)"
    read -p "请输入选项 [0-4]: " km || { echo "输入被中断, 安全退出"; exit 130; }
    case "$km" in
        1) update_hysteria ;;
        2) sys_kernel_version ;;
        3) install_hysteria ;;
        4) uninstall_hysteria ;;
    esac
}

# 客户端 (统一功能中心)
client_dashboard() {
    while true; do
        load_bw_env
        local cct="● 未运行"
        systemctl is-active --quiet hysteria-client.service 2>/dev/null && cct="${GREEN}● 运行中${PLAIN}"
        echo -e "
  ${GREEN}客户端${PLAIN} (本机作为 HY2 客户端)
  ----------------------
  状态: ${cct}
  ----------------------
  ${GREEN}1.${PLAIN} 节点管理
  ${GREEN}2.${PLAIN} 当前节点设置
  ${GREEN}3.${PLAIN} 代理设置
  ${GREEN}4.${PLAIN} 客户端服务
  ${GREEN}5.${PLAIN} 诊断
  ${GREEN}6.${PLAIN} 日志
  ${GREEN}7.${PLAIN} 内核管理
  ${GREEN}8.${PLAIN} 带宽默认值
  ${GREEN}9.${PLAIN} 中继管理
  ${GREEN}0.${PLAIN} 返回
  ----------------------"
        read -p "请输入选项 [0-9]: " cd || { echo "输入被中断, 安全退出"; exit 130; }
        case "$cd" in
            0) return ;;
            1) cli_node_menu ;;
            2) cli_node_settings ;;
            3) client_ports_edit ;;
            4) client_ctl_menu ;;
            5) cli_diag_menu ;;
            6) client_do_logs ;;
            7) cli_kernel_menu ;;
            8) bw_menu ;;
            9) relay_menu ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# 客户端 节点管理
cli_node_menu() {
    while true; do
        echo -e "
  ${GREEN}节点管理 (客户端)${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 添加 / 导入节点
  ${GREEN}2.${PLAIN} 节点列表
  ${GREEN}3.${PLAIN} 切换当前节点
  ${GREEN}4.${PLAIN} 当前节点信息
  ${GREEN}5.${PLAIN} 删除节点
  ${GREEN}0.${PLAIN} 返回
  ----------------------"
        read -p "请输入选项 [0-5]: " cn1 || { echo "输入被中断, 安全退出"; exit 130; }
        case "$cn1" in
            0) return ;;
            1) client_node_import_menu ;;
            2) client_node_list ;;
            3) client_node_switch ;;
            4) client_show_current ;;
            5) client_node_delete ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# 客户端 当前节点设置 (正式入口, 替代隐藏的 t)
cli_hop_interval_edit() {
    local cur="${CLIENT_DIR}/current.yaml"
    [[ -f "$cur" ]] || { print_warning "还没有导入任何节点。"; return; }
    echo "1) 固定间隔 (hopInterval)  2) 随机间隔 (min/max)  0) 返回"
    read -p "选择: " op || return
    case "$op" in
        1)
            printf "hopInterval (如 30s): "; read -r v
            v="${v:-30s}"
            python3 - "$cur" "$v" <<'PY'
import sys, yaml
f,v=sys.argv[1:]
d=yaml.safe_load(open(f)) or {}
t=d.setdefault("transport",{}).setdefault("udp",{})
t.pop("minHopInterval",None); t.pop("maxHopInterval",None)
t["hopInterval"]=v
yaml.safe_dump(d, open(f,"w"), default_flow_style=False, sort_keys=False, allow_unicode=True)
print("OK")
PY
            print_ok "已设置 hopInterval=$v" ;;
        2)
            printf "minHopInterval (如 5s): "; read -r mn
            printf "maxHopInterval (如 30s): "; read -r mx
            mn="${mn:-5s}"; mx="${mx:-30s}"
            python3 - "$cur" "$mn" "$mx" <<'PY'
import sys, yaml
f,mn,mx=sys.argv[1:]
d=yaml.safe_load(open(f)) or {}
t=d.setdefault("transport",{}).setdefault("udp",{})
t.pop("hopInterval",None)
t["minHopInterval"]=mn; t["maxHopInterval"]=mx
yaml.safe_dump(d, open(f,"w"), default_flow_style=False, sort_keys=False, allow_unicode=True)
print("OK")
PY
            print_ok "已设置 min=$mn max=$mx" ;;
        0) return ;;
        *) print_error "无效选项" ;;
    esac
}

cli_node_settings() {
    while true; do
        load_bw_env
        local cur="${CLIENT_DIR}/current.yaml"
        if [[ ! -f "$cur" ]]; then
            print_warning "还没有导入任何节点。请先在『1. 节点管理』里添加节点。"
            return
        fi
        local b d cg parrot
        bwval() { awk -v k="$2" '/^bandwidth:/{f=1} f&&/^  '"$2"':/{ if ($3=="") print $2; else print $2" "$3; exit }' "$1" 2>/dev/null; }
        b=$(bwval "$cur" up)
        d=$(bwval "$cur" down)
        cg=$(awk '/^congestion:/{f=1;next} f&&/^  type:/{print $2; exit}' "$cur" 2>/dev/null)
        [[ -z "$cg" ]] && cg="未设置 (自动)"
        if grep -q "disableChromeParrot: true" "$cur" 2>/dev/null; then
            parrot="已停用"
        else
            parrot="已启用 (默认)"
        fi
        echo -e "
  ${GREEN}当前节点设置${PLAIN}
  ----------------------
  上传带宽: ${b:-未设置 (自动)}
  下载带宽: ${d:-未设置 (自动)}
  拥塞控制: ${cg}
  Chrome Parrot 握手伪装: ${parrot}
  ----------------------
  ${GREEN}1.${PLAIN} 拥塞控制 / 带宽设置
  ${GREEN}2.${PLAIN} Chrome Parrot
  ${GREEN}3.${PLAIN} 端口跳跃间隔 (固定/随机)
  ${GREEN}0.${PLAIN} 返回
  ----------------------
  说明: 修改后需要重启客户端服务才能生效。"
        read -p "请输入选项 [0-3]: " cv || { echo "输入被中断, 安全退出"; exit 130; }
        case "$cv" in
            0) return ;;
            1) cc_traffic_tune ;;
            2) cli_parrot_toggle ;;
            3) cli_hop_interval_edit ;;
            *) print_error "无效的选项" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# 客户端 诊断
cli_diag_menu() {
    echo -e "
  ${GREEN}诊断${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 健康检查 (进程 / 监听 / HTTPS / UDP / IPv4 / IPv6)
  ${GREEN}2.${PLAIN} 测试拨号
  ${GREEN}3.${PLAIN} 总状态页
  ${GREEN}0.${PLAIN} 返回"
    read -p "请输入选项 [0-3]: " cdm || { echo "输入被中断, 安全退出"; exit 130; }
    case "$cdm" in
        1) client_health ;;
        2) client_do_proxy_probe ;;
        3) show_status_overview ;;
    esac
}

# 客户端 内核管理
cli_kernel_menu() {
    echo -e "
  ${GREEN}内核管理 (客户端)${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 安装 / 更新内核
  ${GREEN}2.${PLAIN} 查看版本
  ${GREEN}0.${PLAIN} 返回"
    read -p "请输入选项 [0-2]: " ckm || { echo "输入被中断, 安全退出"; exit 130; }
    case "$ckm" in
        1) client_kernel_install ;;
        2) client_kernel_version ;;
    esac
}

# Chrome Parrot 单项开关 (当前节点)
cli_parrot_toggle() {
    local cur="${CLIENT_DIR}/current.yaml"
    [[ -f "$cur" ]] || { print_warning "还没有任何节点"; return; }
    echo "  1) 启用 (握手伪装成 Chrome, 默认)"
    echo "  2) 停用 (QUIC 使用标准客户端指纹)"
    printf "选择 (默认1): "
    local sel; read -r sel || sel=""
    sel=$(echo "${sel:-1}" | xargs)
    python3 - "$cur" "$sel" <<'PYEOF'
import re,sys
p,sel=sys.argv[1],sys.argv[2]
t=open(p).read()
t=re.sub(r"^quic:\n(?:[ \t].*\n)+","",t,flags=re.M)
t=re.sub(r"\n\n\n","\n\n",t)
val = "false" if sel=="2" else "true"
t=t.rstrip()+"\n\nquic:\n  disableChromeParrot: "+val+"\n"
open(p,"w").write(t)
PYEOF
    if [[ "$sel" == "2" ]]; then
        print_ok "✓ Chrome Parrot 已停用 (写入 current.yaml)"
    else
        print_ok "✓ Chrome Parrot 已恢复启用 (默认)"
    fi
    print_info "重启客户端 (客户端→4.客户端服务) 后生效"
}

# 客户端 节点删除
client_node_delete() {
    local n; n=$(client_node_pick) || { print_warning "没有可删除的节点"; return; }
    printf "删除已导入的客户端节点 %s? 输入 DEL 确认: " "$n"
    local dc; read -r dc || dc=""
    if [[ "$dc" != "DEL" ]]; then print_info "已取消"; return; fi
    rm -f "${CLIENT_NODE_DIR}/${n}.yaml"
    print_ok "✓ 已删除 ${n}.yaml (如它正是当前使用的节点, 请重新导入或切换其它节点)"
}

# (旧 client_menu 保留: 服务端→6 复用)


# 客户端管理子菜单
client_menu() {
    while true; do
        echo -e "
  ${GREEN}客户端管理 (服务端侧)${PLAIN}
  ----------------------
  ${GREEN}1.${PLAIN} 查看客户端配置 (Clash 格式 + 分享链接)
  ${GREEN}2.${PLAIN} 中继端口映射 (TCP/UDP Forwarding)
  ${GREEN}3.${PLAIN} 查看全部节点导出的客户端文件 (含分享链接)
  ${GREEN}0.${PLAIN} 返回
  ----------------------"
        read -p "请输入选项 [0-3]: " cc || { echo "输入流已结束(EOF), 退出"; exit 130; }
        case "$cc" in
            0) return ;;
            1) view_client_config ;;
            2) relay_menu ;;
            3)
                ensure_node_dirs
                for f in "${NODES_OUT_DIR}"/*/share.txt; do
                    [[ -f "$f" ]] && { echo "=== $(basename "$(dirname "$f")") ==="; cat "$f"; }
                done
                ;;
            *) echo -e "${RED}无效的选项 ${cc}${PLAIN}" ;;
        esac
        echo && read -p "按回车键继续..." && echo
    done
}

# 修改配置
modify_config() {
    # 获取当前的端口和密码
    current_port=$(server_port)
    current_password=$(server_password)
    current_domain=$(server_domain)

    echo "当前配置: 端口=${current_port}, 伪装域名=${current_domain}"
    echo "1) 修改端口和密码"
    echo "2) 修改伪装域名 (重新生成证书, 需同步更新客户端)"
    read -p "请选择 [1-2]: " mtype

    if [[ "$mtype" == "2" ]]; then
        # ---- 修改伪装域名 (证书 + masquerade + 客户端 sni 三处联动) ----
        select_masq_domain
        gen_selfsigned_cert "$MASQ_DOMAIN"
        sed -i "s|^    url: https://.*|    url: https://${MASQ_DOMAIN}|" /etc/hysteria/config.yaml
        # 同步客户端配置中的 sni
        sed -i "s|^    sni: .*|    sni: ${MASQ_DOMAIN}|" "$INSTALL_DIR/config.yaml"
        sed -i "s|sni=[^&]*|sni=${MASQ_DOMAIN}|" "$INSTALL_DIR/config.yaml"
        systemctl restart hysteria-server.service
        print_info "伪装域名已修改为: ${MASQ_DOMAIN} (证书/masquerade/客户端已同步)"
        return
    fi

    read -p "请输入新的端口号 (当前: ${current_port}, 默认随机生成): " new_port
    new_port=${new_port:-$(generate_port "Hysteria")}

    read -p "请输入新的密码 (当前: ${current_password}, 默认随机生成): " new_password
    new_password=${new_password:-$(openssl rand -base64 16)}

    # 输出修改前的配置
    echo "修改前服务端配置内容:"
    cat /etc/hysteria/config.yaml

    # 修改服务端配置，保持 listen 行格式
    if sed -i "s|^listen: \":[0-9]*\"|listen: \":${new_port}\"|" /etc/hysteria/config.yaml; then
        echo "成功修改服务端的端口号"
    else
        echo "修改服务端的端口号失败"
        return 1
    fi

    # 修改服务端密码 (只改 auth: 块内的 password 行; 盲改全局 password 会破坏 obfs 密码)
    if grep -q '^auth:' /etc/hysteria/config.yaml && sed -i "/^auth:/{n;s|^ *password: .*|  password: ${new_password}|;}" /etc/hysteria/config.yaml; then
        echo "成功修改服务端的密码"
    else
        echo "修改服务端的密码失败"
        return 1
    fi

    # 客户端配置
    # (原 7890 逻辑为误写, 已移除)

    # 修改客户端中的代理端口为服务端新端口
    if sed -i "s|^\s*port: [0-9]*$|    port: ${new_port}|" "$INSTALL_DIR/config.yaml"; then
        echo "成功修改客户端的端口号"
    else
        echo "修改客户端的端口号失败"
        return 1
    fi

    # 修改客户端密码
    if sed -i "s|^\s*password: .*|    password: ${new_password}|" "$INSTALL_DIR/config.yaml"; then
        echo "成功修改客户端的密码"
    else
        echo "修改客户端的密码失败"
        return 1
    fi

    # 同步分享链接中的端口和密码
    if sed -i "s|hysteria2://[^@]*@|hysteria2://${new_password}@|" "$INSTALL_DIR/config.yaml" && \
       sed -i "s|:[0-9]*?sni=|:${new_port}?sni=|" "$INSTALL_DIR/config.yaml"; then
        echo "成功同步分享链接"
    else
        echo "分享链接同步失败 (可忽略, 手动更新)"
    fi

    # 输出修改后的配置
    echo "修改后服务端配置内容:"
    cat /etc/hysteria/config.yaml
    echo "修改后客户端配置内容:"
    cat "$INSTALL_DIR/config.yaml"

    echo "配置已修改为："
    echo "端口：${new_port}"
    echo "密码：${new_password}"

    # 重启服务
    if systemctl restart hysteria-server.service; then
        echo "服务已重启"
    else
        echo "重启服务失败"
    fi
}


# ============== 总状态页 (Server/Client/版本/特性一览 + 真实出站探测) ==============
# =====================================================================
# 服务端状态聚合 (2026-12-10, P0-2)
# ---------------------------------------------------------------------
# 真机是**多实例**: 每个节点一个 `hysteria-server@<node>.service`，只有 default
# 节点才用裸单元 `hysteria-server.service`。旧状态行只查裸单元 →
# 两个 @ 实例都 active 也恒显「● 未运行」（误报，用户以为全挂了）。
#
# 现在的口径（真机实测，见 handoff/verify-2026-12-10/PANEL-AND-GATE.md B-4）:
#   任一实例 active          → 运行中 (n/m 实例)
#   实例全部 inactive/failed → 未运行
#   查询失败 / 读不到状态     → 判不了（显式写出来，不猜）
# 查询用真实的 systemctl：
#   `systemctl list-units 'hysteria-server*.service' --all` 拿单元清单（含裸单元），
#   再对每个单元 `systemctl is-active`。
# =====================================================================
HY2_SRV_UNIT_GLOB="hysteria-server*.service"
HY2_SERVER_STATE="unknown"    # active | inactive | unknown
HY2_SERVER_TOTAL=0
HY2_SERVER_ACTIVE=0

hy2_server_units() {  # stdout: 一行一个真节点单元名（真 default 裸单元 + 全部 @ 实例，去重）
    local raw rc
    raw=$(systemctl list-units "$HY2_SRV_UNIT_GLOB" --type=service --all \
              --no-legend --no-pager 2>/dev/null)
    rc=$?
    (( rc != 0 )) && return "$rc"
    # 无真 default 节点(样本占位/无 config.yaml)时裸单元不计入状态:
    # 它 failed/enabled 只是官方模板残留, 不能把真节点状态污染成 1/2。
    local bare_ok=0
    if [[ -f "${HY2_ETC}/config.yaml" ]] && ! hy2_placeholder_config "${HY2_ETC}/config.yaml"; then
        bare_ok=1
    fi
    printf '%s\n' "$raw" | awk -v bare_ok="$bare_ok" '
        { for (i = 1; i <= NF; i++)
              if ($i ~ /^hysteria-server(@[^.]+)?\.service$/) {
                  if ($i == "hysteria-server.service" && !bare_ok) break
                  print $i; break } }' \
        | sort -u
    return 0
}

hy2_server_state_text() {  # stdout = 彩色状态文本；副作用见 HY2_SERVER_*
    local units total=0 active=0 unknown=0 u st
    HY2_SERVER_STATE="unknown"; HY2_SERVER_TOTAL=0; HY2_SERVER_ACTIVE=0
    if ! command -v systemctl >/dev/null 2>&1; then
        printf '%s' "${YELLOW}● 判不了${PLAIN}"
        return 0
    fi
    if ! units=$(hy2_server_units); then
        printf '%s' "${YELLOW}● 判不了${PLAIN}"
        return 0
    fi
    while IFS= read -r u; do
        [ -n "$u" ] || continue
        total=$((total + 1))
        st=$(systemctl is-active "$u" 2>/dev/null | head -n 1)
        case "$st" in
            active) active=$((active + 1)) ;;
            inactive|failed) ;;                 # 明确"没在跑"
            *) unknown=$((unknown + 1)) ;;      # 空 / unknown → 判不了
        esac
    done <<< "$units"
    HY2_SERVER_TOTAL=$total
    HY2_SERVER_ACTIVE=$active
    if (( active > 0 )); then
        HY2_SERVER_STATE="active"
        printf '%s' "${GREEN}● 运行中${PLAIN} (${active}/${total} 实例)"
    elif (( unknown > 0 )); then
        HY2_SERVER_STATE="unknown"
        printf '%s' "${YELLOW}● 判不了${PLAIN} (${unknown}/${total} 实例状态读不到)"
    elif (( total == 0 )); then
        HY2_SERVER_STATE="inactive"
        printf '%s' "${RED}● 未运行${PLAIN} (没有 hysteria-server 单元)"
    else
        HY2_SERVER_STATE="inactive"
        printf '%s' "${RED}● 未运行${PLAIN} (0/${total} 实例)"
    fi
    return 0
}

show_status_overview() {
    clear
    local hyv
    hyv=$(/usr/local/bin/hysteria version 2>/dev/null | grep -wm1 Version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')
    [[ -z "$hyv" ]] && hyv="未安装"
    local sst cct="● 未启动"
    # 多实例聚合（旧代码查裸单元 hysteria-server.service，多节点机恒显"停止"）
    sst=$(hy2_server_state_text)
    systemctl is-active --quiet hysteria-client.service 2>/dev/null && cct="${GREEN}● 运行中${PLAIN}" || cct="${RED}● 未启动${PLAIN}"
    # 服务端节点特性
    scan_nodes quiet 2>/dev/null
    echo -e "${GREEN}══════════ HY2 总状态 ══════════${PLAIN}"
    echo -e "  ${BLUE}[服务端]${PLAIN} (本机开放的入口) $sst"
    if (( ${#NODE_NAMES[@]} > 0 )); then
        for n in "${NODE_NAMES[@]}"; do
            local st="● 停止"
            if [[ "$n" == "default" ]]; then
                systemctl is-active --quiet hysteria-server.service 2>/dev/null && st="${GREEN}● 运行中${PLAIN}"
            else
                systemctl is-active --quiet "hysteria-server@$n.service" 2>/dev/null && st="${GREEN}● 运行中${PLAIN}"
            fi
            local uf; uf=$(node_file "$n")
            local lsn ob ex
            lsn=$(node_get "$uf" listen | tr -d '"')
            [[ -n "$(node_get "$uf" obfs_pw)" ]] && ob="Salamander" || ob="无"
            grep -q '^ech:' "$uf" 2>/dev/null && ex="${GREEN}ECH开${PLAIN}" || ex="ECH关"
            echo -e "   $st $(printf '%-12s' "$n") 端口 $(printf '%-12s' "$lsn") 伪装: $(printf '%-16s' "$(node_get "$uf" masq 2>/dev/null)") 混淆: $(printf '%-3s' "$ob") $ex"
        done
    fi
    echo
    echo -e "  ${BLUE}[客户端]${PLAIN} (本机出网隧道) $cct"
    local cn="(未导入)" y cf ch found=""
    if [[ -f "$CLIENT_DIR/current.yaml" ]]; then
        ch=$(md5sum "$CLIENT_DIR/current.yaml" 2>/dev/null | awk '{print $1}')
        cn="(手动编辑/未匹配)"
        for cf in "${CLIENT_DIR}"/nodes/*.yaml; do
            [[ -f "$cf" ]] || break
            y=$(md5sum "$cf" 2>/dev/null | awk '{print $1}')
            if [[ "$y" == "$ch" ]]; then cn="${cf##*/}"; cn="${cn%.yaml}"; found=1; break; fi
        done
    fi
    # 客户端 → 服务端入口映射 (读 current.yaml 的 server)
    local csr sym=""; csr=$(awk '/^server:/{print $2; exit}' "$CLIENT_DIR/current.yaml" 2>/dev/null)
    local sp hm
    sp=$(awk '/^socks5:/{f=1} f&&/^  listen:/{print $2; exit}' "$CLIENT_DIR/current.yaml" 2>/dev/null)
    hp=$(awk '/^http:/{f=1} f&&/^  listen:/{print $2; exit}' "$CLIENT_DIR/current.yaml" 2>/dev/null)
    echo -e "  当前节点 : $cn"
    if [[ -n "$csr" ]]; then
        sym=""
        for n in "${NODE_NAMES[@]:-}"; do
            [[ -z "$n" ]] && continue
            local nls=$(listen_portspec "$(node_get "$(node_file "$n")" listen 2>/dev/null)" | sed 's/-.*//')
            [[ -n "$nls" && "$csr" == *":$nls" ]] && { sym="$n"; break; }
        done
        if [[ -n "$sym" ]]; then
            echo -e "  ${GREEN}→ 出网入口 $csr = 本机服务端节点 '$sym'${PLAIN}"
        elif (( ${#NODE_NAMES[@]} > 0 )); then
            echo -e "  ${GREEN}→ 出网入口 $csr (来自第三方服务器, 不在本机节点表里)${PLAIN}"
        else
            echo -e "  ${GREEN}→ 出网入口 $csr (这是一台纯客户端机器)${PLAIN}"
        fi
    fi
    echo -e "  HY2 版本  : ${hyv}"
    [[ -n "$sp" ]] && echo -e "  SOCKS5           : $sp"
    [[ -n "$hp" ]] && echo -e "  HTTP Proxy       : $hp"
    echo
    # 真实出站探测 (Quick 数秒, 不拖慢菜单)
    if [[ -n "$sp" ]]; then
        local s5="socks5h://${sp}" eip4 eip6
        printf "  IPv4 (隧道 v4)   : 检测中"
        eip4=$(curl -4 -sx "$s5" --max-time 10 https://api.ipify.org 2>/dev/null)
        [[ -n "$eip4" ]] && printf "\r  IPv4 隧道   : ${GREEN}✓ 通了${PLAIN} (出口 $eip4)\n" || printf "\r  IPv4 隧道   : ${RED}✗ 不通${PLAIN} (看看节点是否被墙/账号对不对)\n"
        printf "  IPv6 (隧道 v6)   : 检测中"
        eip6=$(curl -sx "$s5" --max-time 10 https://api6.ipify.org 2>/dev/null)
        [[ -n "$eip6" && "$eip6" == *:* ]] && printf "\r  IPv6 隧道   : ${GREEN}✓ 通了${PLAIN} (出口 $eip6)\n" || printf "\r  IPv6 隧道   : ${RED}✗ 不通${PLAIN} (本机没有 IPv6 可忽略)\n"
        printf "  UDP (SOCKS5 UDP) : 检测中"
        local udpcs
        udpcs=$(python3 - "$sp" <<'PYEOF' 2>/dev/null
import socket, struct, sys
try:
    ph,_,pp=sys.argv[1].partition(":")
    s=socket.create_connection((ph,int(pp)),8); s.sendall(b"\x05\x01\x00")
    r=s.recv(2)
    if r[:2]!=b"\x05\x00": raise SystemExit
    s.sendall(b"\x05\x03\x00\x01"+b"\x00"*4+struct.pack("!H",0))
    resp=s.recv(256)
    if resp[1]!=0: raise SystemExit
    u=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); u.settimeout(5)
    qname=b"".join(bytes([len(w)])+w for w in b"example.com".split(b"."))+b"\x00"
    dnsq=b"\xab\xcd\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00"+qname+b"\x00\x00\x01\x00\x01"
    hdr=b"\x00\x00\x00\x01"+socket.inet_aton("1.1.1.1")+struct.pack("!H",53)
    u.sendto(hdr+dnsq,(socket.inet_ntoa(resp[4:8]),struct.unpack("!H",resp[8:10])[0]))
    data,_=u.recvfrom(512); print("PASS")
except Exception: pass
PYEOF
)
        [[ "$udpcs" == "PASS" ]] && printf "\r  UDP 通道    : ${GREEN}✓ 通了${PLAIN}\n" || printf "\r  UDP 通道    : ${RED}✗ 不通${PLAIN}\n"
        echo -e "  探测时间          : $(date +"%F %T")"
    fi
    echo -e "${GREEN}════════════════════════════════════════${PLAIN}"
}

# ============== 服务端/内核日志快查 (旧版缺失, 仅 status) ==============
server_logs() {
    local cur
    printf "查看哪个节点日志? (直接回车=default, 输入节点名): "
    if ! read -r ln; then return 1; fi
    ln=$(clean_input2 "${ln:-}")
    if [[ -z "$ln" ]]; then
        journalctl -u hysteria-server -n 40 --no-pager
    else
        journalctl -u "hysteria-server@$ln" -n 40 --no-pager
    fi
}

# 主菜单
show_menu() {
    # 获取服务状态（多实例聚合：任一 @ 实例 active 就是运行中，见 hy2_server_state_text）
    hysteria_server_status_text=$(hy2_server_state_text)
    hysteria_server_status="$HY2_SERVER_STATE"
    local cct="● 未运行"
    systemctl is-active --quiet hysteria-client.service 2>/dev/null && cct="${GREEN}● 运行中${PLAIN}"

    # 显示菜单
    echo -e "
  ${GREEN}Hysteria 2 管理面板${PLAIN}
  ============================
  ${GREEN}1.${PLAIN} 服务端        (多节点 / 分流 / 日志)
  ${GREEN}2.${PLAIN} 客户端        (节点 / 当前节点设置 / 中继)
  ${GREEN}3.${PLAIN} 状态与诊断
  ${GREEN}4.${PLAIN} 系统与内核    (内核更新 / 整机初始化)
  ${GREEN}0.${PLAIN} 退出
  ----------------------
  服务端状态: ${hysteria_server_status_text}
  本机客户端状态: ${cct}
  ----------------------
  (快捷兼容: s=总状态c=客户端面板 b=带宽默认值)"
    read -p "请输入选项 [1-4 / 0]: " choice || { clear;echo;echo "输入流被中断, 已安全退出"; exit 130; }
    case "$choice" in
        0) clear;exit 0 ;;
        1) server_menu ;;
        2) client_dashboard ;;
        3) diag_menu ;;
        4) sys_kernel_menu ;;
        s|S) show_status_overview ;;
        c|C) client_dashboard ;;
        b|B) bw_menu ;;
        *) echo -e "${RED}无效的选项 ${choice}${PLAIN}" ;;
    esac

    echo && read -p "按回车键继续..." && echo
}

# =====================================================================
# 机器入口 (kctl.sh 专用; 非交互, 不进任何菜单)
#   形式: hy2-panel-b.sh __node_create|__node_delete|__config_validate [选项]
#   约定: stdout 只输出一行 "__HY2_JSON__<payload>"; 人类日志/错误一律 stderr;
#         退出码交给 kctl.sh 映射 (0 OK / 1 内部或校验 / 2 参数 / 4 不存在 / 5 冲突)
# =====================================================================
hy2_json_str() {  # 任意文本 → 安全 JSON 字符串 (带引号)
    python3 -c 'import json,sys; sys.stdout.write(json.dumps(sys.argv[1], ensure_ascii=False))' "$1"
}
hy2_json_list() {  # 换行分隔文本 → JSON 数组
    python3 -c 'import json,sys; print(json.dumps([l for l in sys.stdin.read().splitlines() if l.strip()], ensure_ascii=False))'
}
hy2_machine_emit() {  # $1=payload(JSON 文本)
    printf '__HY2_JSON__%s\n' "$1"
}
hy2_machine_err() {  # $1=code $2=message $3=exit  [$4=errors JSON 数组] [$5=data JSON]
    local code="$1" msg="$2" rc="${3:-1}" errs="${4:-[]}" data="${5:-null}"
    printf '__HY2_JSON__{"ok":false,"code":%s,"message":%s,"errors":%s,"data":%s}\n' \
        "$(hy2_json_str "$code")" "$(hy2_json_str "$msg")" "$errs" "$data"
    return "$rc"
}

hy2_machine_pick_hop_range() {
    # kctl `--hop-count N` / `kctl server ports free` 的唯一实现入口:
    # 只读探测, 不写任何文件、不改防火墙、不 bind 常驻
    #   --count N        连续空闲端口个数 (1-100)
    #   --base 起-止     基准区间 (默认 30000-31000, 与面板交互默认一致)
    #   --start P        强制起点 (= 已指定 --port 时, 只试这一个窗口)
    #   --proto P        探测协议 udp|tcp|both (默认 both: 同端口号被 TCP 占也算冲突)
    local count="" base="30000-31000" start="" proto="both"
    while (($#)); do
        case "$1" in
            --count|--base|--start|--proto)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "$1 缺少取值" 2; return 2; fi
                case "$1" in
                    --count) count="$2" ;; --base) base="$2" ;; --start) start="$2" ;;
                    --proto) proto="$2" ;;
                esac
                shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    pick_free_hop_range "$count" "$base" "$start" "$proto"
    local rc=$?
    if (( rc != 0 )); then
        local code="INVALID_ARGUMENT"
        (( rc == 5 )) && code="CONFLICT"
        hy2_machine_emit "{\"ok\":false,\"code\":\"$code\",\"message\":$(hy2_json_str "${HOP_PICK_ERR:-端口区间探测失败}"),\"payload\":${HOP_PICK_JSON:-null}}"
        return "$rc"
    fi
    hy2_machine_emit "$HOP_PICK_JSON"
    return 0
}

hy2_machine_node_create() {
    local name="" domain="" cert="" key="" port="" obfs="" bw=""
    local hop="" ech="" ech_domain="" congestion="" bbr_profile="" cert_mode=""
    local ech_mode="" ech_public_name="" listen_host=""
    local masq_type="" masq_dir="" obfs_type="" mimic="" quic_max_idle="" quic_disable_pmtu=""
    local speed_test="" realm_uri="" realm_stun="" disable_udp="" udp_idle_timeout="" resolver="" sniff=""
    while (($#)); do
        case "$1" in
            --name|--domain|--cert|--key|--port|--obfs|--bandwidth|\
            --hop|--ech|--ech-domain|--ech-mode|--ech-public-name|--congestion|--bbr-profile|--cert-mode|--listen-host|\
            --masq-type|--masq-dir|--obfs-type|--mimic|--quic-max-idle|--quic-disable-pmtu|\
            --speed-test|--realm-uri|--realm-stun|--disable-udp|--udp-idle-timeout|--resolver|--sniff)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "$1 缺少取值" 2; return 2; fi
                case "$1" in
                    --name) name="$2" ;; --domain) domain="$2" ;; --cert) cert="$2" ;;
                    --key) key="$2" ;; --port) port="$2" ;; --obfs) obfs="$2" ;; --bandwidth) bw="$2" ;;
                    --hop) hop="$2" ;; --ech) ech="$2" ;; --ech-domain) ech_domain="$2" ;;
                    --ech-mode) ech_mode="$2" ;; --ech-public-name) ech_public_name="$2" ;;
                    --listen-host) listen_host="$2" ;;
                    --congestion) congestion="$2" ;; --bbr-profile) bbr_profile="$2" ;;
                    --cert-mode) cert_mode="$2" ;;
                    --masq-type) masq_type="$2" ;; --masq-dir) masq_dir="$2" ;;
                    --obfs-type) obfs_type="$2" ;; --mimic) mimic="$2" ;;
                    --quic-max-idle) quic_max_idle="$2" ;; --quic-disable-pmtu) quic_disable_pmtu="$2" ;;
                    --speed-test) speed_test="$2" ;; --realm-uri) realm_uri="$2" ;;
                    --realm-stun) realm_stun="$2" ;; --disable-udp) disable_udp="$2" ;;
                    --udp-idle-timeout) udp_idle_timeout="$2" ;; --resolver) resolver="$2" ;;
                    --sniff) sniff="$2" ;;
                esac
                shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    # 名称严格校验 (与 sanitize_node_name 一致但不做静默改写)
    if ! [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]]; then
        hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name' (只允许 a-z0-9_- , 1-24 位, 首字符不得为 -)" 2; return 2
    fi
    # 端口跳跃时端口可以被区间起点替代; 其余情况仍要求 --port
    if [[ -z "$port" && -z "$hop" ]]; then
        hy2_machine_err INVALID_ARGUMENT "缺少 --port (或改用 --hop 起始-结束, 起点即主端口)" 2; return 2
    fi
    # 新增上游功能参数 → 全局 (create_server_config 读取)
    [[ -n "$masq_type" ]] && MASQ_TYPE="$masq_type"
    [[ -n "$masq_dir" ]] && MASQ_DIR="$masq_dir"
    [[ -n "$obfs_type" ]] && OBFS_TYPE="$obfs_type"
    [[ -n "$mimic" ]] && MIMIC_ENABLED="$mimic"
    [[ -n "$quic_max_idle" ]] && QUIC_MAX_IDLE_TIMEOUT="$quic_max_idle"
    [[ -n "$quic_disable_pmtu" ]] && QUIC_DISABLE_PMTU="$quic_disable_pmtu"
    [[ -n "$speed_test" ]] && SPEED_TEST="$speed_test"
    [[ -n "$realm_uri" ]] && REALM_URI="$realm_uri"
    [[ -n "$realm_stun" ]] && REALM_STUN="$realm_stun"
    [[ -n "$disable_udp" ]] && DISABLE_UDP="$disable_udp"
    [[ -n "$udp_idle_timeout" ]] && UDP_IDLE_TIMEOUT="$udp_idle_timeout"
    [[ -n "$resolver" ]] && RESOLVER="$resolver"
    [[ -n "$sniff" ]] && SNIFF="$sniff"
    node_add_noninteractive "$name" "$domain" "$cert" "$key" "$port" "$obfs" "$bw" \
        "$hop" "$ech" "$ech_domain" "$congestion" "$bbr_profile" "$cert_mode" \
        "$ech_mode" "$ech_public_name" "$listen_host"
    local rc=$?
    if (( rc != 0 )); then
        local errs="[]"
        [[ -n "${NI_ERRORS:-}" ]] && errs=$(printf '%s\n' "$NI_ERRORS" | hy2_json_list)
        local code="INTERNAL"
        (( rc == 2 )) && code="INVALID_ARGUMENT"
        (( rc == 5 )) && code="CONFLICT"
        if (( rc == 1 )) && [[ -n "${NI_ERRORS:-}" ]]; then code="VALIDATION_FAILED"; fi
        hy2_machine_emit "{\"ok\":false,\"code\":$(hy2_json_str "$code"),\"message\":$(hy2_json_str "${NI_ERR:-创建失败}"),\"name\":$(hy2_json_str "$name"),\"cert_mode\":$(hy2_json_str "${NI_CERT_MODE:-}"),\"failed_step\":$(hy2_json_str "${NI_CERT_STEP:-}"),\"errors\":$errs}"
        return "$rc"
    fi
    hy2_machine_emit "{\"ok\":true,\"created\":true,\"started\":false,\"name\":$(hy2_json_str "$name"),\"file\":$(hy2_json_str "$NI_FILE"),\"cert\":$(hy2_json_str "$NI_CERT"),\"key\":$(hy2_json_str "$NI_KEY"),\"sni\":$(hy2_json_str "$NI_SNI"),\"port\":$PORT,\"listen\":$(hy2_json_str "$NI_LISTEN"),\"listen_host\":$(hy2_json_str "$NI_LISTEN_HOST"),\"hop\":$(hy2_json_str "$NI_HOP"),\"obfs\":$([[ -n "$obfs" ]] && echo true || echo false),\"ech\":$NI_ECH,\"ech_mode\":$(hy2_json_str "$NI_ECH_MODE"),\"ech_public_name\":$(hy2_json_str "$NI_ECH_PUB"),\"ech_config_list\":$(hy2_json_str "$NI_ECH_CONFIG"),\"ech_dns_verified\":$NI_ECH_DNS_VERIFIED,\"congestion\":$(hy2_json_str "$NI_CONGESTION"),\"bbr_profile\":$(hy2_json_str "$NI_BBR_PROFILE"),\"cert_mode\":$(hy2_json_str "$NI_CERT_MODE"),\"cert_source\":$(hy2_json_str "$NI_CERT_SOURCE"),\"cert_note\":$(hy2_json_str "$NI_CERT_NOTE"),\"cert_warn\":$(hy2_json_str "$NI_CERT_WARN"),\"bandwidth\":$(hy2_json_str "$NI_BW"),\"unit\":$(hy2_json_str "$NI_UNIT"),\"unit_template\":$NI_UNIT_TEMPLATE,\"validated\":true,\"client_yaml\":$(hy2_json_str "$NI_CLIENT")}"
    return 0
}

hy2_machine_node_delete() {
    local name=""
    while (($#)); do
        case "$1" in
            --name)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--name 缺少取值" 2; return 2; fi
                name="$2"; shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    if ! [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]]; then
        hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2; return 2
    fi
    [[ "$name" == "default" ]] && { hy2_machine_err CONFLICT "default 节点不通过 kctl 删除 (走面板卸载流程)" 5; return 5; }

    node_delete_core "$name"
    local rc=$?
    case "$rc" in
        0)
            if [[ "$HY2_DEL_EXISTED" == "true" ]]; then
                hy2_machine_emit "{\"ok\":true,\"removed\":true,\"name\":$(hy2_json_str "$name"),\"backup\":$(hy2_json_str "$HY2_DEL_BACKUP"),\"backup_dir\":\"/tmp/hy2-node-del-bak\",\"unit\":$(hy2_json_str "hysteria-server@${name}.service"),\"removed_paths\":$(printf '%s' "$HY2_DEL_FILES" | tr ',' '\n' | hy2_json_list)}"
            else
                hy2_machine_emit "{\"ok\":true,\"removed\":false,\"name\":$(hy2_json_str "$name"),\"reason\":\"not_found\"}"
            fi ;;
        2) hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2 ;;
        4) hy2_machine_err CONFLICT "default 节点不通过 kctl 删除" 5 ;;
        *) hy2_machine_err INTERNAL "删除失败 (备份失败或无权限)" 1 ;;
    esac
    return "$rc"
}

hy2_machine_config_validate() {
    local name=""
    while (($#)); do
        case "$1" in
            --name)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--name 缺少取值" 2; return 2; fi
                name="$2"; shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    if ! [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]]; then
        hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2; return 2
    fi
    local f; f=$(node_file "$name")
    [[ -f "$f" ]] || { hy2_machine_err NOT_FOUND "节点不存在: $f" 4; return 4; }
    # 样本占位 default 不算节点: validate 报 NOT_FOUND, 不报一串假失败项。
    if [[ "$name" == "default" ]] && hy2_placeholder_config "$f"; then
        hy2_machine_err NOT_FOUND "default 是官方样本占位配置, 不是真节点: $f" 4; return 4
    fi

    local out rc errs
    out=$(validate_node_cfg "$f" 2>&1); rc=$?
    errs=$(printf '%s\n' "$out" | hy2_json_list)
    hy2_machine_emit "{\"ok\":$([[ $rc -eq 0 ]] && echo true || echo false),\"name\":$(hy2_json_str "$name"),\"file\":$(hy2_json_str "$f"),\"errors\":$errs}"
    return 0
}

hy2_bool() {  # 非空 → true / 空 → false
    [[ -n "${1:-}" ]] && printf 'true' || printf 'false'
}

# ---- 分流写命令机器入口 (kctl: server shunt outbound add / rule add / rule delete / apply / clear) ----
#   本层只做参数解析 + JSON 输出 + 返回码映射；配置生成/校验/重启全部转交上文 shunt_*_core
#   （与面板菜单『服务端 → 5 分流管理』同一实现，不存在第二份写 yaml 的代码）。
_hy2_machine_require_root() {
    [[ "${EUID:-$(id -u)}" -eq 0 ]] && return 0
    hy2_machine_err PERMISSION "写命令需要 root 权限（节点配置在 /etc/hysteria、中继单元在 /etc/systemd/system）" 6
    return 6
}

_hy2_machine_node_path() {
    # $1=节点名 → 0 且输出 yaml 路径 / 2 名称非法 / 4 节点不存在
    local name="$1" f
    [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,23}$ ]] || return 2
    f=$(node_file "$name")
    [[ -f "$f" ]] || return 4
    # 样本占位 default 不是真节点(auth/shunt/export 等一律按不存在)
    if [[ "$name" == "default" ]] && hy2_placeholder_config "$f"; then
        return 4
    fi
    printf '%s' "$f"
    return 0
}

hy2_machine_shunt_outbound_add() {
    local name="" tag="" typ="" addr="" port="" usr="" pwd=""
    while (($#)); do
        case "$1" in
            --name|--tag|--type|--addr|--port|--user|--pass)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "$1 缺少取值" 2; return 2; fi
                case "$1" in
                    --name) name="$2" ;; --tag) tag="$2" ;; --type) typ="$2" ;;
                    --addr) addr="$2" ;; --port) port="$2" ;;
                    --user) usr="$2" ;; --pass) pwd="$2" ;;
                esac
                shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    _hy2_machine_require_root || return $?
    local f rc
    f=$(_hy2_machine_node_path "$name"); rc=$?
    case "$rc" in
        0) ;;
        2) hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name' (只允许 a-z0-9_- , 1-24 位)" 2; return 2 ;;
        *) hy2_machine_err NOT_FOUND "节点不存在: $(node_file "$name")" 4; return 4 ;;
    esac

    shunt_outbound_add_core "$f" "$tag" "$typ" "$addr" "$port" "$usr" "$pwd"
    rc=$?
    case "$rc" in
        0) hy2_machine_emit "{\"ok\":true,\"added\":true,\"name\":$(hy2_json_str "$name"),\"tag\":$(hy2_json_str "$tag"),\"type\":$(hy2_json_str "$typ"),\"addr\":$(hy2_json_str "$addr"),\"port\":$(hy2_json_str "$port"),\"has_user\":$(hy2_bool "$usr"),\"has_pass\":$(hy2_bool "$pwd"),\"file\":$(hy2_json_str "$f"),\"backup\":$(hy2_json_str "${SHUNT_BAK_FILE:-}"),\"applied\":false}" ;;
        2) hy2_machine_err INVALID_ARGUMENT "${SHUNT_ERR:-参数非法}" 2 ;;
        4) hy2_machine_err NOT_FOUND "${SHUNT_ERR:-节点不存在}" 4 ;;
        5) hy2_machine_err CONFLICT "${SHUNT_ERR:-出站名重复}" 5 ;;
        1)
            if [[ -z "${SHUNT_BAK_FILE:-}" ]]; then
                hy2_machine_err BACKUP_FAILED "${SHUNT_ERR:-备份失败, 已拒绝写入}" 1
            else
                hy2_machine_err INTERNAL "${SHUNT_ERR:-写入失败}" 1
            fi ;;
        *) hy2_machine_err INTERNAL "${SHUNT_ERR:-写入失败}" 1 ;;
    esac
    return "$rc"
}

hy2_machine_shunt_rule_add() {
    local name="" match="" value="" ob=""
    while (($#)); do
        case "$1" in
            --name|--match|--value|--outbound)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "$1 缺少取值" 2; return 2; fi
                case "$1" in
                    --name) name="$2" ;; --match) match="$2" ;;
                    --value) value="$2" ;; --outbound) ob="$2" ;;
                esac
                shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    _hy2_machine_require_root || return $?
    local f rc
    f=$(_hy2_machine_node_path "$name"); rc=$?
    case "$rc" in
        0) ;;
        2) hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2; return 2 ;;
        *) hy2_machine_err NOT_FOUND "节点不存在: $(node_file "$name")" 4; return 4 ;;
    esac

    shunt_rule_add_core "$f" "$match" "$value" "$ob"
    rc=$?
    case "$rc" in
        0)
            local added idx acl_mode migr
            added=$(_shunt_result_field "$SHUNT_RESULT_JSON" added)
            idx=$(_shunt_result_field "$SHUNT_RESULT_JSON" index)
            acl_mode=$(_shunt_result_field "$SHUNT_RESULT_JSON" acl_mode)
            migr=$(_shunt_result_field "$SHUNT_RESULT_JSON" migrated_legacy_rules)
            hy2_machine_emit "{\"ok\":true,\"added\":$added,\"duplicate\":$([[ "$added" == "true" ]] && printf false || printf true),\"name\":$(hy2_json_str "$name"),\"rule\":$(hy2_json_str "$(_shunt_result_field "$SHUNT_RESULT_JSON" rule)"),\"match\":$(hy2_json_str "$match"),\"value\":$(hy2_json_str "$value"),\"outbound\":$(hy2_json_str "$ob"),\"index\":${idx:-0},\"acl_syntax\":$(hy2_json_str "${acl_mode:-inline}"),\"migrated_legacy_rules\":${migr:-0},\"file\":$(hy2_json_str "$f"),\"backup\":$(hy2_json_str "${SHUNT_BAK_FILE:-}"),\"applied\":false}" ;;
        2) hy2_machine_err INVALID_ARGUMENT "${SHUNT_ERR:-参数非法}" 2 ;;
        3) hy2_machine_err UNSUPPORTED "${SHUNT_ERR:-内核不支持按用户分流}" 3 "[]" \
               "{\"required_kernel\":$(hy2_json_str "$USER_ACL_MIN_VER"),\"kernel_version\":$(hy2_json_str "$USER_ACL_KERNEL_VER"),\"feature\":\"shunt-user\"}" ;;
        4) hy2_machine_err NOT_FOUND "${SHUNT_ERR:-出站或节点不存在}" 4 ;;
        5) hy2_machine_err CONFLICT "${SHUNT_ERR:-规则冲突}" 5 ;;
        1)
            if [[ -z "${SHUNT_BAK_FILE:-}" ]]; then
                hy2_machine_err BACKUP_FAILED "${SHUNT_ERR:-备份失败, 已拒绝写入}" 1
            else
                hy2_machine_err INTERNAL "${SHUNT_ERR:-写入失败}" 1
            fi ;;
        *) hy2_machine_err INTERNAL "${SHUNT_ERR:-写入失败}" 1 ;;
    esac
    return "$rc"
}

hy2_machine_shunt_rule_del() {
    local name="" index="" value=""
    while (($#)); do
        case "$1" in
            --name|--index|--value)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "$1 缺少取值" 2; return 2; fi
                case "$1" in
                    --name) name="$2" ;; --index) index="$2" ;; --value) value="$2" ;;
                esac
                shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    _hy2_machine_require_root || return $?
    if [[ -n "$index" && -n "$value" ]]; then
        hy2_machine_err INVALID_ARGUMENT "--index 与 --value 只能二选一" 2; return 2
    fi
    local f rc
    f=$(_hy2_machine_node_path "$name"); rc=$?
    case "$rc" in
        0) ;;
        2) hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2; return 2 ;;
        *) hy2_machine_err NOT_FOUND "节点不存在: $(node_file "$name")" 4; return 4 ;;
    esac

    shunt_rule_del_core "$f" "$index" "$value"
    rc=$?
    case "$rc" in
        0)
            hy2_machine_emit "{\"ok\":true,\"removed\":true,\"name\":$(hy2_json_str "$name"),\"rule\":$(hy2_json_str "$(_shunt_result_field "$SHUNT_RESULT_JSON" rule)"),\"index\":$(_shunt_result_field "$SHUNT_RESULT_JSON" index),\"remaining\":$(_shunt_result_field "$SHUNT_RESULT_JSON" remaining),\"file\":$(hy2_json_str "$f"),\"backup\":$(hy2_json_str "${SHUNT_BAK_FILE:-}"),\"applied\":false}" ;;
        2) hy2_machine_err INVALID_ARGUMENT "${SHUNT_ERR:-参数非法}" 2 ;;
        4) hy2_machine_err NOT_FOUND "${SHUNT_ERR:-规则或节点不存在}" 4 ;;
        1)
            if [[ -z "${SHUNT_BAK_FILE:-}" ]]; then
                hy2_machine_err BACKUP_FAILED "${SHUNT_ERR:-备份失败, 已拒绝写入}" 1
            else
                hy2_machine_err INTERNAL "${SHUNT_ERR:-写入失败}" 1
            fi ;;
        *) hy2_machine_err INTERNAL "${SHUNT_ERR:-写入失败}" 1 ;;
    esac
    return "$rc"
}

hy2_machine_shunt_apply() {
    local name="" backup=""
    while (($#)); do
        case "$1" in
            --name|--backup)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "$1 缺少取值" 2; return 2; fi
                case "$1" in
                    --name) name="$2" ;; --backup) backup="$2" ;;
                esac
                shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    _hy2_machine_require_root || return $?
    local f rc
    f=$(_hy2_machine_node_path "$name"); rc=$?
    case "$rc" in
        0) ;;
        2) hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2; return 2 ;;
        *) hy2_machine_err NOT_FOUND "节点不存在: $(node_file "$name")" 4; return 4 ;;
    esac
    # 显式回滚目标必须是真实存在的非空文件: 指错了就拒绝, 不猜 (回滚到空文件 = 把节点配置清空)
    if [[ -n "$backup" ]] && [[ ! -s "$backup" ]]; then
        hy2_machine_err INVALID_ARGUMENT "--backup 不是存在的非空文件: $backup" 2; return 2
    fi

    # apply 的核心状态机在 shunt_apply_core (菜单与 kctl 同一实现):
    #   0=APPLIED / 1=失败(五态之一, 详见 payload code) / 2·4=参数·不存在
    shunt_apply_core "$f" "$name" "$backup"
    rc=$?
    case "$rc" in
        0|1)
            # ok / code / validated / restarted / rolled_back / unit / errors[] / log_tail
            # 全在 payload 里, 机器入口只负责原样输出 + 透传退出码
            if [[ -n "${SHUNT_APPLY_JSON:-}" ]]; then
                hy2_machine_emit "$SHUNT_APPLY_JSON"
            else
                hy2_machine_err INTERNAL "${SHUNT_ERR:-apply 失败}" 1
            fi
            return "$rc" ;;
        2) hy2_machine_err INVALID_ARGUMENT "${SHUNT_ERR:-参数非法}" 2; return 2 ;;
        4) hy2_machine_err NOT_FOUND "${SHUNT_ERR:-节点不存在}" 4; return 4 ;;
        *) hy2_machine_err INTERNAL "${SHUNT_ERR:-apply 失败}" 1 ;;
    esac
    return "$rc"
}

hy2_machine_auth_user_add() {
    local name="" user="" password=""
    while (($#)); do
        case "$1" in
            --name) name="$2"; shift 2 ;;
            --user) user="$2"; shift 2 ;;
            --password) password="$2"; shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    [[ -n "$name" && -n "$user" && -n "$password" ]] || { hy2_machine_err INVALID_ARGUMENT "缺少 --name/--user/--password" 2; return 2; }
    node_auth_user_add "$name" "$user" "$password" >/dev/null 2>&1
    local rc=$?
    if (( rc != 0 )); then hy2_machine_err INTERNAL "添加用户失败" "$rc"; return "$rc"; fi
    hy2_machine_emit "{"ok":true,"name":$(hy2_json_str "$name"),"user":$(hy2_json_str "$user")}"
    return 0
}

hy2_machine_auth_user_remove() {
    local name="" user=""
    while (($#)); do
        case "$1" in
            --name) name="$2"; shift 2 ;;
            --user) user="$2"; shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    [[ -n "$name" && -n "$user" ]] || { hy2_machine_err INVALID_ARGUMENT "缺少 --name/--user" 2; return 2; }
    node_auth_user_remove "$name" "$user" >/dev/null 2>&1
    local rc=$?
    if (( rc != 0 )); then hy2_machine_err INTERNAL "删除用户失败" "$rc"; return "$rc"; fi
    hy2_machine_emit "{"ok":true,"name":$(hy2_json_str "$name"),"user":$(hy2_json_str "$user")}"
    return 0
}

hy2_machine_auth_users() {
    # 只读: 列出节点 auth.userpass 的用户名 (只列名, 绝不回显口令)
    #   kctl `server auth users list --name N` / `server nodes` 的唯一实现入口。
    #   --all: 一次返回所有节点 (kctl `server nodes` 用它把"每节点的 auth 摘要"一次取回,
    #          避免 N 个节点起 N 个面板进程)。输出 {ok,count,nodes:[{name,file,auth}]}
    local name="" want_all=0
    while (($#)); do
        case "$1" in
            --name)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--name 缺少取值" 2; return 2; fi
                name="$2"; shift 2 ;;
            --all) want_all=1; shift ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    if (( want_all )); then
        [[ -z "$name" ]] || { hy2_machine_err INVALID_ARGUMENT "--name 与 --all 互斥" 2; return 2; }
        scan_nodes
        local n f summary rows=() count=0
        for n in ${NODE_NAMES[@]+"${NODE_NAMES[@]}"}; do
            f="$(node_file "$n")"
            summary="$(node_auth_summary "$f" 2>/dev/null)"
            [[ -n "$summary" ]] || summary='{"type":"","password_set":false,"user_count":0,"users":[]}'
            rows+=("{\"name\":$(hy2_json_str "$n"),\"file\":$(hy2_json_str "$f"),\"auth\":$summary}")
            count=$((count + 1))
        done
        local joined
        joined="$(IFS=,; printf '%s' "${rows[*]}")"
        hy2_machine_emit "{\"ok\":true,\"count\":$count,\"nodes\":[$joined]}"
        return 0
    fi
    [[ -n "$name" ]] || { hy2_machine_err INVALID_ARGUMENT "缺少 --name（或 --all）" 2; return 2; }
    local f rc summary
    f=$(_hy2_machine_node_path "$name"); rc=$?
    case "$rc" in
        0) ;;
        2) hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2; return 2 ;;
        *) hy2_machine_err NOT_FOUND "节点不存在: $(node_file "$name")" 4; return 4 ;;
    esac
    summary="$(node_auth_summary "$f" 2>/dev/null)"
    [[ -n "$summary" ]] || summary='{"type":"","password_set":false,"user_count":0,"users":[]}'
    hy2_machine_emit "{\"ok\":true,\"name\":$(hy2_json_str "$name"),\"file\":$(hy2_json_str "$f"),\"auth\":$summary}"
    return 0
}

hy2_machine_auth_creds() {
    # 只读: 节点 auth 的**带口令**版本 —— 仅 `kctl server node export` 用（唯一实现 = node_auth_detail）。
    #   --name N        必填
    #   --user U        可选: 只把 U 的口令带出来（userpass 节点不给 --user 时 user_password 为空）
    # 输出 auth:{type,user_count,users[],password_set,password,user,user_password}
    #   * password: 单口令节点的 auth.password（userpass 节点恒空）
    #   * user_password: 只有 --user 命中 auth.userpass 才有值（其余情况恒空）
    # 这是**唯一**会把节点口令取出来的机器入口；kctl 负责脱敏（默认只留前几位）。
    local name="" user=""
    while (($#)); do
        case "$1" in
            --name)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--name 缺少取值" 2; return 2; fi
                name="$2"; shift 2 ;;
            --user)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--user 缺少取值" 2; return 2; fi
                user="$2"; shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    [[ -n "$name" ]] || { hy2_machine_err INVALID_ARGUMENT "缺少 --name" 2; return 2; }
    local f rc detail
    f=$(_hy2_machine_node_path "$name"); rc=$?
    case "$rc" in
        0) ;;
        2) hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2; return 2 ;;
        *) hy2_machine_err NOT_FOUND "节点不存在: $(node_file "$name")" 4; return 4 ;;
    esac
    detail="$(node_auth_detail "$f" "$user" 2>/dev/null)"
    [[ -n "$detail" ]] || detail='{"type":"","user_count":0,"users":[],"password_set":false,"password":"","user":"","user_password":""}'
    hy2_machine_emit "{\"ok\":true,\"name\":$(hy2_json_str "$name"),\"file\":$(hy2_json_str "$f"),\"auth\":$detail}"
    return 0
}

hy2_machine_shunt_clear() {
    local name="" guard=0
    while (($#)); do
        case "$1" in
            --name)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--name 缺少取值" 2; return 2; fi
                name="$2"; shift 2 ;;
            --yes-i-mean-it) guard=1; shift ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    _hy2_machine_require_root || return $?
    # 清空是不可逆的破坏性操作: 机器入口自己也要护栏, 不依赖上层
    (( guard == 1 )) || { hy2_machine_err INVALID_ARGUMENT "清空分流需要 --yes-i-mean-it" 2; return 2; }
    local f rc
    f=$(_hy2_machine_node_path "$name"); rc=$?
    case "$rc" in
        0) ;;
        2) hy2_machine_err INVALID_ARGUMENT "节点名非法: '$name'" 2; return 2 ;;
        *) hy2_machine_err NOT_FOUND "节点不存在: $(node_file "$name")" 4; return 4 ;;
    esac

    shunt_clear_core "$f"
    rc=$?
    case "$rc" in
        0)
            hy2_machine_emit "{\"ok\":true,\"cleared\":true,\"name\":$(hy2_json_str "$name"),\"removed_acl\":$(_shunt_result_field "$SHUNT_RESULT_JSON" removed_acl),\"removed_outbounds\":$(_shunt_result_field "$SHUNT_RESULT_JSON" removed_outbounds),\"file\":$(hy2_json_str "$f"),\"backup\":$(hy2_json_str "${SHUNT_BAK_FILE:-}"),\"applied\":false}" ;;
        2) hy2_machine_err INVALID_ARGUMENT "${SHUNT_ERR:-参数非法}" 2 ;;
        4) hy2_machine_err NOT_FOUND "${SHUNT_ERR:-节点不存在}" 4 ;;
        1)
            if [[ -z "${SHUNT_BAK_FILE:-}" ]]; then
                hy2_machine_err BACKUP_FAILED "${SHUNT_ERR:-备份失败, 已拒绝写入}" 1
            else
                hy2_machine_err INTERNAL "${SHUNT_ERR:-写入失败}" 1
            fi ;;
        *) hy2_machine_err INTERNAL "${SHUNT_ERR:-写入失败}" 1 ;;
    esac
    return "$rc"
}

hy2_machine_client_lan_show() {
    # kctl `client lan show` 的唯一实现（**只读**：不写文件、不重启、不改权限）
    #   与写命令共用 client_lan_read() / _shunt_unit_state() / client_lan_first_lan_ip()，
    #   所以"看到的监听"和"能改的监听"是同一份口径。
    if (($#)); then
        hy2_machine_err INVALID_ARGUMENT "client lan show 不接受参数: $1" 2; return 2
    fi
    client_lan_show_core
    if [[ -z "${CLIENT_LAN_JSON:-}" ]]; then
        hy2_machine_err INTERNAL "读取客户端监听失败（$CLIENT_DIR/current.yaml）" 1; return 1
    fi
    hy2_machine_emit "$CLIENT_LAN_JSON"
    return 0
}

hy2_machine_client_lan_set() {
    # kctl `client lan --listen <addr:port> [--proto socks5|http|both] [--allow-lan]
    #                       [--no-verify] [--http-listen H:P]`
    #   唯一状态机在 client_lan_apply_core（面板 2→3 代理设置用的是同一个 core）。
    #   退出码: 0 OK / 1 失败(ROLLED_BACK|ROLLBACK_FAILED) / 2 参数 / 4 未装客户端 /
    #           5 端口冲突 / 7 缺 systemctl
    local listen="" proto="both" allow_lan=0 verify=1 http_listen=""
    while (($#)); do
        case "$1" in
            --listen)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--listen 缺少取值" 2; return 2; fi
                listen="$2"; shift 2 ;;
            --proto)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--proto 缺少取值" 2; return 2; fi
                proto="$2"; shift 2 ;;
            --http-listen)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--http-listen 缺少取值" 2; return 2; fi
                http_listen="$2"; shift 2 ;;
            --allow-lan) allow_lan=1; shift ;;
            --no-verify) verify=0; shift ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    [[ -n "$listen" ]] || { hy2_machine_err INVALID_ARGUMENT "缺少 --listen <addr:port>（例: 192.0.2.20:26542）" 2; return 2; }
    _hy2_machine_require_root || return $?
    client_lan_apply_core "$listen" "$proto" "$allow_lan" "$verify" "$http_listen"
    local rc=$?
    if [[ -n "${CLIENT_LAN_JSON:-}" ]]; then
        hy2_machine_emit "$CLIENT_LAN_JSON"
    else
        hy2_machine_err INTERNAL "${CLIENT_LAN_MSG:-写入客户端监听失败}" 1
    fi
    return "$rc"
}

hy2_machine_node_ctl() {
    # kctl `server node start|stop|restart` 的机器入口 (状态机在 node_ctl_core, 唯一实现)
    local action="${1:-}" name=""
    case "$action" in
        start|stop|restart) ;;
        *) hy2_machine_err INVALID_ARGUMENT "未知动作: '$action' (start|stop|restart)" 2; return 2 ;;
    esac
    shift || true
    while (($#)); do
        case "$1" in
            --name)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "--name 缺少取值" 2; return 2; fi
                name="$2"; shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    _hy2_machine_require_root || return $?
    node_ctl_core "$action" "$name"
    local rc=$?
    case "$rc" in
        0|1)
            # ok/code/changed/previous_state/final_state/enabled/kernel_error/log_tail 全在 payload
            if [[ -n "${NODE_CTL_JSON:-}" ]]; then
                hy2_machine_emit "$NODE_CTL_JSON"
            else
                hy2_machine_err INTERNAL "${NODE_CTL_ERR:-启停失败}" 1
            fi
            return "$rc" ;;
        2) hy2_machine_err INVALID_ARGUMENT "${NODE_CTL_ERR:-参数非法}" 2; return 2 ;;
        4) hy2_machine_err NOT_FOUND "${NODE_CTL_ERR:-节点不存在}" 4; return 4 ;;
        7) hy2_machine_err MISSING_DEPENDENCY "${NODE_CTL_ERR:-缺 systemctl 或单元模板}" 7; return 7 ;;
        *) hy2_machine_err INTERNAL "${NODE_CTL_ERR:-启停失败}" 1; return 1 ;;
    esac
}


# 注意: 不要用 `hy2_machine_emit "${VAR:-{\"ok\":true}}"` —— bash 会把默认值里的
# `}` 当成参数展开结束符, 多出来的 `}` 会变成字面量, 输出就多一个大括号 (JSON 直接坏掉)。
hy2_machine_relay_emit() {
    local payload="$1"
    [[ -z "$payload" ]] && payload='{"ok":true}'
    hy2_machine_emit "$payload"
}

# ---- 中继写命令机器入口 (kctl: server relay mapping add|remove / server relay apply) ----
#   本层只做参数解析 + JSON 输出 + 返回码映射; 校验/备份/写 relay.conf/下发全部转交
#   relay_*_core（与面板菜单『客户端 → 9 中继管理』同一实现）。
hy2_machine_relay_mapping_add() {
    local local_spec="" remote="" proto="tcp"
    while (($#)); do
        case "$1" in
            --local|--remote|--proto)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "$1 缺少取值" 2; return 2; fi
                case "$1" in
                    --local) local_spec="$2" ;; --remote) remote="$2" ;; --proto) proto="$2" ;;
                esac
                shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    _hy2_machine_require_root || return $?
    local rc=0
    relay_mapping_add_core "$local_spec" "$remote" "$proto" || rc=$?
    case "$rc" in
        0)
            hy2_machine_relay_emit "${RELAY_RESULT_JSON:-}"
            return 0 ;;
        2) hy2_machine_err INVALID_ARGUMENT "${RELAY_ERR:-参数非法}" 2 ;;
        5)
            if [[ -n "${RELAY_RESULT_JSON:-}" ]]; then
                hy2_machine_relay_emit "$RELAY_RESULT_JSON"
            else
                hy2_machine_err CONFLICT "${RELAY_ERR:-本地端口冲突}" 5
            fi
            return 5 ;;
        4)
            if [[ -n "${RELAY_RESULT_JSON:-}" ]]; then
                hy2_machine_relay_emit "$RELAY_RESULT_JSON"
            else
                hy2_machine_err NOT_FOUND "${RELAY_ERR:-映射不存在}" 4
            fi
            return 4 ;;
        1)
            if [[ "${RELAY_ERR_KIND:-}" == "backup" ]]; then
                hy2_machine_err BACKUP_FAILED "${RELAY_ERR:-备份失败, 已拒绝写入}" 1
            else
                hy2_machine_err INTERNAL "${RELAY_ERR:-写入失败}" 1
            fi ;;
        *) hy2_machine_err INTERNAL "${RELAY_ERR:-写入失败}" 1 ;;
    esac
    return "$rc"
}

hy2_machine_relay_mapping_remove() {
    local index="" local_port=""
    while (($#)); do
        case "$1" in
            --index|--local)
                if (($# < 2)); then hy2_machine_err INVALID_ARGUMENT "$1 缺少取值" 2; return 2; fi
                case "$1" in
                    --index) index="$2" ;; --local) local_port="$2" ;;
                esac
                shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1" 2; return 2 ;;
        esac
    done
    if [[ -n "$index" && -n "$local_port" ]]; then
        hy2_machine_err INVALID_ARGUMENT "--index 与 --local 二选一（同时给等于没说清删哪条）" 2
        return 2
    fi
    if [[ -z "$index" && -z "$local_port" ]]; then
        hy2_machine_err INVALID_ARGUMENT "缺少 --index N 或 --local P" 2
        return 2
    fi
    _hy2_machine_require_root || return $?
    local rc=0 mode value
    if [[ -n "$index" ]]; then mode="index"; value="$index"; else mode="local"; value="$local_port"; fi
    relay_mapping_remove_core "$mode" "$value" || rc=$?
    case "$rc" in
        0) hy2_machine_relay_emit "${RELAY_RESULT_JSON:-}"; return 0 ;;
        2) hy2_machine_err INVALID_ARGUMENT "${RELAY_ERR:-参数非法}" 2 ;;
        4)
            if [[ -n "${RELAY_RESULT_JSON:-}" ]]; then
                hy2_machine_relay_emit "$RELAY_RESULT_JSON"
            else
                hy2_machine_err NOT_FOUND "${RELAY_ERR:-映射不存在}" 4
            fi
            return 4 ;;
        1)
            if [[ "${RELAY_ERR_KIND:-}" == "backup" ]]; then
                hy2_machine_err BACKUP_FAILED "${RELAY_ERR:-备份失败, 已拒绝写入}" 1
            else
                hy2_machine_err INTERNAL "${RELAY_ERR:-删除失败}" 1
            fi ;;
        *) hy2_machine_err INTERNAL "${RELAY_ERR:-删除失败}" 1 ;;
    esac
    return "$rc"
}

hy2_machine_relay_apply() {
    if (($#)); then
        hy2_machine_err INVALID_ARGUMENT "server relay apply 不接受参数（配置来自 relay.conf / relay-server.conf）: $1" 2
        return 2
    fi
    _hy2_machine_require_root || return $?
    local rc=0
    relay_apply_core || rc=$?
    if [[ -n "${RELAY_APPLY_JSON:-}" ]]; then
        hy2_machine_emit "$RELAY_APPLY_JSON"
    else
        hy2_machine_err INTERNAL "${RELAY_APPLY_MSG:-apply 失败}" 1
    fi
    return "$rc"
}

# =====================================================================
# 非交互生命周期：安装 / 卸载（机器入口 __install / __uninstall）
#
# 边界（与原生交互面板共存，不重写它的生成/节点逻辑）：
#   * 内核安装器是**外部**的（默认 https://get.hy2.sh/）；这里先下载到临时文件再 bash 执行，
#     便于审计（不 curl|bash）；--kernel-installer 可指本地文件/URL，--skip-kernel 只铺面板。
#   * 只铺生产约定的面板/kctl/presets 分发文件；不生成节点配置、不创建证书、不启停真节点
#     (唯一例外: 官方样本占位 config.yaml 隔离备份 + 禁用裸单元, 见 hy2_quarantine_placeholder_default)。
#     建节点继续走 kctl `server node create`（必须显式 --port 且 --domain 或 --cert/--key）。
#   * 卸载必须显式 --yes-i-mean-it；先备份（/etc/hysteria、节点产物、二进制、unit 文件），
#     备份不成功一个字节都不删；只动 HY2 自己的路径，保留面板/kctl/用户外部证书/nginx/其它内核。
#   * 机器模式 stdout 只输出一行 __HY2_JSON__<payload>；人类日志一律 stderr（并写 --log-file）。
# =====================================================================

_hy2_life_etc_dir() {
    if [[ -n "${HY2_ETC:-}" ]]; then printf '%s' "$HY2_ETC"
    elif [[ -n "${HY2_ROOT:-}" ]]; then printf '%s/etc/hysteria' "$HY2_ROOT"
    else printf '/etc/hysteria'; fi
}

_hy2_life_install_dir() {
    printf '%s' "${INSTALL_DIR:-/root/catmi/hy2}"
}

_hy2_life_unit_dir() {
    if [[ -n "${HY2_ROOT:-}" ]]; then printf '%s/etc/systemd/system' "$HY2_ROOT"
    else printf '/etc/systemd/system'; fi
}

_hy2_life_bin_path() {
    if [[ -n "${HY2_ROOT:-}" && -f "${HY2_ROOT}/hysteria" ]]; then printf '%s/hysteria' "$HY2_ROOT"
    elif [[ -f /usr/local/bin/hysteria ]]; then printf '/usr/local/bin/hysteria'
    elif [[ -n "${HY2_ROOT:-}" ]]; then printf '%s/hysteria' "$HY2_ROOT"
    else printf '/usr/local/bin/hysteria'; fi
}

_HY2_LIFE_LOG=""
_hy2_life_log() {
    printf '[hy2] %s\n' "$*" >&2
    if [[ -n "${_HY2_LIFE_LOG:-}" ]]; then
        printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo 0)" "$*" \
            >> "$_HY2_LIFE_LOG" 2>/dev/null || true
    fi
}

_hy2_life_download() {  # $1=url $2=输出文件
    local url="$1" out="$2"
    command -v curl >/dev/null 2>&1 || return 1
    mkdir -p "$(dirname -- "$out")" 2>/dev/null || return 1
    curl -fsSL --connect-timeout 10 --max-time 90 -H 'Cache-Control: no-cache' \
        "$url" -o "$out" 2>/dev/null && [[ -s "$out" ]]
}

_hy2_life_validate_file() {  # $1=相对路径 $2=文件
    local rel="$1" f="$2"
    [[ -f "$f" && -s "$f" ]] || return 1
    case "$rel" in
        *.sh)
            bash -n "$f" 2>/dev/null || return 1
            ;;
    esac
    case "$rel" in
        hy2-panel-b.sh) grep -q '__HY2_JSON__' "$f" 2>/dev/null || return 1 ;;
        kctl.sh)        grep -q '_kctl_cmd_capabilities' "$f" 2>/dev/null || return 1 ;;
    esac
    return 0
}

_hy2_life_put_file() {  # $1=源 $2=目标 $3=权限
    local src="$1" dst="$2" mode="$3" tmp
    mkdir -p "$(dirname -- "$dst")" 2>/dev/null || return 1
    tmp="$(dirname -- "$dst")/.$(basename -- "$dst").new.$$"
    cp -f -- "$src" "$tmp" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null; return 1; }
    chmod "$mode" "$tmp" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null; return 1; }
    mv -f -- "$tmp" "$dst" 2>/dev/null || { rm -f -- "$tmp" 2>/dev/null; return 1; }
    return 0
}

hy2_machine_install() {
    local install_dir; install_dir="$(_hy2_life_install_dir)"
    local src_dir="${HY2_INSTALL_SOURCE:-}" skip_kernel=0 dry=0
    local kernel_installer="https://get.hy2.sh/"
    local backup_dir="" log_file="" dist_base="${HY2_DIST_BASE:-https://raw.githubusercontent.com/mi1314cat/hysteria2-core/main}"
    while (($#)); do
        case "$1" in
            --install-dir) [[ $# -ge 2 && -n "$2" ]] || { hy2_machine_err INVALID_ARGUMENT "--install-dir 缺少取值" 2; return 2; }; install_dir="$2"; shift 2 ;;
            --source-dir) [[ $# -ge 2 && -n "$2" ]] || { hy2_machine_err INVALID_ARGUMENT "--source-dir 缺少取值" 2; return 2; }; src_dir="$2"; shift 2 ;;
            --skip-kernel) skip_kernel=1; shift ;;
            --kernel-installer) [[ $# -ge 2 && -n "$2" ]] || { hy2_machine_err INVALID_ARGUMENT "--kernel-installer 缺少取值" 2; return 2; }; kernel_installer="$2"; shift 2 ;;
            --backup-dir) [[ $# -ge 2 && -n "$2" ]] || { hy2_machine_err INVALID_ARGUMENT "--backup-dir 缺少取值" 2; return 2; }; backup_dir="$2"; shift 2 ;;
            --log-file) [[ $# -ge 2 && -n "$2" ]] || { hy2_machine_err INVALID_ARGUMENT "--log-file 缺少取值" 2; return 2; }; log_file="$2"; shift 2 ;;
            --dist-base) [[ $# -ge 2 && -n "$2" ]] || { hy2_machine_err INVALID_ARGUMENT "--dist-base 缺少取值" 2; return 2; }; dist_base="$2"; shift 2 ;;
            --dry-run) dry=1; shift ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1（server install 支持 --install-dir/--source-dir/--skip-kernel/--kernel-installer/--backup-dir/--log-file/--dist-base/--dry-run）" 2; return 2 ;;
        esac
    done

    if [[ -z "$backup_dir" ]]; then
        local broot="${HY2_BACKUP_ROOT:-/var/backups/hy2}"
        backup_dir="$broot/$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || date +%Y%m%d%H%M%S)-install"
    fi
    _HY2_LIFE_LOG=""

    # 源目录发现：显式 --source-dir >（本脚本所在目录 / 安装目录）里齐了 hy2-panel-b.sh + kctl.sh + VERSION
    local src_mode="" self_dir=""
    self_dir="$(_hy2_dist_self_dir 2>/dev/null || true)"
    if [[ -n "$src_dir" ]]; then
        [[ -f "$src_dir/hy2-panel-b.sh" && -f "$src_dir/kctl.sh" && -f "$src_dir/VERSION" ]] \
            || { hy2_machine_err INVALID_ARGUMENT "--source-dir 里缺少 hy2-panel-b.sh/kctl.sh/VERSION: $src_dir" 2; return 2; }
        src_mode="local"
    elif [[ -n "$self_dir" && -f "$self_dir/hy2-panel-b.sh" && -f "$self_dir/kctl.sh" && -f "$self_dir/VERSION" ]]; then
        src_dir="$self_dir"; src_mode="local"
    elif [[ -f "$install_dir/hy2-panel-b.sh" && -f "$install_dir/kctl.sh" && -f "$install_dir/VERSION" ]]; then
        src_dir="$install_dir"; src_mode="local"
    else
        src_mode="download"; src_dir=""
    fi

    local -a specs=(
        "hy2-panel-b.sh:755"
        "kctl.sh:755"
        "install-preset.sh:755"
        "presets/defaults.conf:644"
        "presets/profiles.conf:644"
        "presets/_README.md:644"
        "tools/check_preset_install.sh:755"
        "VERSION:644"
    )

    # 干跑：只报告将读哪里、写哪些文件、要不要联网；不建目录、不下载、不写日志。
    if (( dry )); then
        local -a planned=()
        local spec rel
        for spec in "${specs[@]}"; do
            rel="${spec%:*}"
            planned+=("$rel")
        done
        hy2_machine_emit "$(python3 - "$install_dir" "$src_mode" "$src_dir" "$backup_dir" \
            "$skip_kernel" "$kernel_installer" "$(printf '%s\n' "${planned[@]}")" <<'PY'
import json, sys
install_dir, src_mode, src_dir, backup_dir = sys.argv[1:5]
skip_kernel = sys.argv[5] == "1"
installer = sys.argv[6]
files = [x for x in sys.argv[7].splitlines() if x]
print(json.dumps({
    "ok": True, "action": "install", "dry_run": True, "changed": False,
    "install_dir": install_dir,
    "source": {"mode": src_mode, "dir": src_dir or None},
    "files": files,
    "kernel": {"skipped": skip_kernel, "installer": None if skip_kernel else installer},
    "backup_dir": backup_dir,
    "node_created": False,
    "next_steps": [
        "显式建节点：bash kctl.sh server node create --name <名字> --port <P> --domain <D>（或 --cert/--key） --json",
        "手工放行端口：bash kctl.sh server firewall allow --port <P> --proto udp --json",
        "启动节点：bash kctl.sh server node start --name <名字> --json",
    ],
    "why": "dry-run 只读，不复制文件、不执行安装器、不建备份目录",
}, ensure_ascii=False))
PY
)"
        return 0
    fi

    # 实际执行：目录/日志/临时区
    mkdir -p -- "$install_dir" "$backup_dir" 2>/dev/null || {
        hy2_machine_err INTERNAL "无法创建安装目录或备份目录: $install_dir / $backup_dir" 1; return 1; }
    local tmp; tmp="$(mktemp -d "${TMPDIR:-/tmp}/hy2-install.XXXXXX" 2>/dev/null)" || {
        hy2_machine_err INTERNAL "无法创建临时目录" 1; return 1; }
    _HY2_LIFE_LOG="${log_file:-$backup_dir/install.log}"
    : > "$_HY2_LIFE_LOG" 2>/dev/null || true
    _hy2_life_log "install 开始: install_dir=$install_dir source=$src_mode${src_dir:+ ($src_dir)}"

    # 1) 备份将被覆盖的已有文件（tar 供人工恢复；rollback 副本供本次失败自动回滚）
    local -a existing=() touched=()
    local spec rel dst
    for spec in "${specs[@]}"; do
        rel="${spec%:*}"; dst="$install_dir/$rel"
        if [[ -f "$dst" ]]; then
            existing+=("$rel")
            mkdir -p "$tmp/rollback/$(dirname -- "$rel")" 2>/dev/null
            cp -p -- "$dst" "$tmp/rollback/$rel" 2>/dev/null || {
                _hy2_life_log "备份现有文件失败，拒绝继续: $dst"
                rm -rf -- "$tmp" 2>/dev/null
                hy2_machine_err BACKUP_FAILED "备份现有文件失败（拒绝写入）: $dst" 1
                return 1
            }
        fi
    done
    local backup_archive=""
    if ((${#existing[@]})); then
        backup_archive="$backup_dir/install-files.tar.gz"
        if ! tar -czf "$backup_archive" -C "$install_dir" "${existing[@]}" 2>/dev/null \
           || [[ -z "$(tar -tzf "$backup_archive" 2>/dev/null | head -n1)" ]]; then
            _hy2_life_log "备份包生成/校验失败，拒绝继续: $backup_archive"
            rm -rf -- "$tmp" 2>/dev/null
            hy2_machine_err BACKUP_FAILED "备份包生成或校验失败（拒绝写入）: $backup_archive" 1
            return 1
        fi
        _hy2_life_log "已备份现有面板文件: $backup_archive"
    else
        _hy2_life_log "安装目录没有已有面板文件，无需备份"
    fi

    # 本次失败时回滚：恢复已覆盖文件、删除本次新建文件；返回 0 且逐字节复核通过才算成功
    local rb_ok=0
    _hy2_life_rollback_files() {
        local r bad=0
        for r in "${touched[@]}"; do
            if [[ -f "$tmp/rollback/$r" ]]; then
                _hy2_life_put_file "$tmp/rollback/$r" "$install_dir/$r" 644 2>/dev/null \
                    || bad=1
                chmod --reference="$tmp/rollback/$r" "$install_dir/$r" 2>/dev/null || true
                cmp -s -- "$tmp/rollback/$r" "$install_dir/$r" || bad=1
            else
                rm -f -- "$install_dir/$r" 2>/dev/null || true
                [[ -e "$install_dir/$r" ]] && bad=1
            fi
        done
        return "$bad"
    }

    # 2) 取得并校验每个文件（本地源优先；缺的从 dist_base 下载）
    local -a updated=() created=() unchanged=()
    local mode failed=0 fail_rel="" got=""
    for spec in "${specs[@]}"; do
        rel="${spec%:*}"; mode="${spec##*:}"; dst="$install_dir/$rel"
        got=""
        if [[ -n "$src_dir" && -f "$src_dir/$rel" ]]; then
            got="$src_dir/$rel"
        elif [[ -n "$src_dir" && "$rel" == "VERSION" && -f "$src_dir/$rel" ]]; then
            got="$src_dir/$rel"
        else
            if _hy2_life_download "$dist_base/$rel" "$tmp/dl/$rel"; then
                got="$tmp/dl/$rel"
            fi
        fi
        if [[ -z "$got" ]] || ! _hy2_life_validate_file "$rel" "$got"; then
            fail_rel="$rel"; failed=1
            break
        fi
        if [[ -f "$dst" ]] && cmp -s -- "$got" "$dst"; then
            unchanged+=("$rel"); continue
        fi
        if [[ -f "$dst" ]]; then
            updated+=("$rel")
        else
            created+=("$rel")
        fi
        touched+=("$rel")
        if ! _hy2_life_put_file "$got" "$dst" "$mode"; then
            fail_rel="$rel"; failed=1
            break
        fi
    done
    if (( failed )); then
        _hy2_life_log "写入文件失败: $fail_rel；开始回滚本次写入"
        rb_ok=0; _hy2_life_rollback_files || rb_ok=1
        rm -rf -- "$tmp" 2>/dev/null
        hy2_machine_emit "$(python3 - "$install_dir" "$fail_rel" "$backup_archive" "$_HY2_LIFE_LOG" "$rb_ok" <<'PY'
import json, sys
install_dir, fail_rel, backup, log, rb = sys.argv[1:6]
code = "ROLLBACK_FAILED" if rb == "1" else "INSTALL_FAILED"
print(json.dumps({"ok": False, "code": code,
                  "message": "写入 %s 失败（%s）" % (fail_rel, "回滚失败，需手工恢复" if rb == "1" else "已回滚本次写入的面板文件"),
                  "action": "install", "install_dir": install_dir,
                  "rolled_back": rb != "1",
                  "rollback_verified": rb != "1",
                  "backup": backup or None, "log_file": log},
                 ensure_ascii=False))
PY
)"
        return 1
    fi
    _hy2_life_log "面板/kctl/presets 已就位: updated=${#updated[@]} created=${#created[@]} unchanged=${#unchanged[@]}"

    # 3) 内核安装（外部安装器；默认 get.hy2.sh）
    local kernel_ran=0 kernel_version="" kernel_log="" kernel_bin=""
    if (( skip_kernel == 0 )); then
        kernel_ran=1
        local ksrc="" kfile
        if [[ "$kernel_installer" == http://* || "$kernel_installer" == https://* ]]; then
            kfile="$tmp/kernel-installer.sh"
            if ! _hy2_life_download "$kernel_installer" "$kfile"; then
                _hy2_life_log "内核安装器下载失败: $kernel_installer；回滚面板文件"
                rb_ok=0; _hy2_life_rollback_files || rb_ok=1
                rm -rf -- "$tmp" 2>/dev/null
                hy2_machine_emit "$(python3 - "$install_dir" "$kernel_installer" "$backup_archive" "$_HY2_LIFE_LOG" "$rb_ok" <<'PY'
import json, sys
install_dir, installer, backup, log, rb = sys.argv[1:6]
code = "ROLLBACK_FAILED" if rb == "1" else "KERNEL_DOWNLOAD_FAILED"
print(json.dumps({"ok": False, "code": code,
                  "message": "内核安装器下载失败: %s（%s）" % (installer, "回滚失败，需手工恢复" if rb == "1" else "已回滚本次写入的面板文件"),
                  "action": "install", "install_dir": install_dir,
                  "rolled_back": rb != "1", "rollback_verified": rb != "1",
                  "backup": backup or None, "log_file": log}, ensure_ascii=False))
PY
)"
                return 1
            fi
        else
            kfile="$kernel_installer"
            if [[ ! -f "$kfile" ]]; then
                _hy2_life_log "内核安装器不存在: $kfile；回滚面板文件"
                rb_ok=0; _hy2_life_rollback_files || rb_ok=1
                rm -rf -- "$tmp" 2>/dev/null
                hy2_machine_emit "$(python3 - "$install_dir" "$kernel_installer" "$backup_archive" "$_HY2_LIFE_LOG" "$rb_ok" <<'PY'
import json, sys
install_dir, installer, backup, log, rb = sys.argv[1:6]
code = "ROLLBACK_FAILED" if rb == "1" else "KERNEL_DOWNLOAD_FAILED"
print(json.dumps({"ok": False, "code": code,
                  "message": "内核安装器文件不存在: %s（%s）" % (installer, "回滚失败，需手工恢复" if rb == "1" else "已回滚本次写入的面板文件"),
                  "action": "install", "install_dir": install_dir,
                  "rolled_back": rb != "1", "rollback_verified": rb != "1",
                  "backup": backup or None, "log_file": log}, ensure_ascii=False))
PY
)"
                return 1
            fi
        fi
        kernel_log="$backup_dir/kernel-install.log"
        _hy2_life_log "运行外部内核安装器: $kernel_installer"
        bash "$kfile" >"$kernel_log" 2>&1
        local krc=$?
        echo "--- kernel installer rc=$krc ---" >> "$_HY2_LIFE_LOG" 2>/dev/null || true
        kernel_bin="$(_hy2_life_bin_path)"
        if (( krc != 0 )) || [[ ! -x "$kernel_bin" ]]; then
            _hy2_life_log "内核安装失败 (rc=$krc, binary=$kernel_bin)，回滚面板文件"
            rb_ok=0; _hy2_life_rollback_files || rb_ok=1
            rm -rf -- "$tmp" 2>/dev/null
            hy2_machine_emit "$(python3 - "$install_dir" "$kernel_installer" "$krc" "$kernel_log" "$backup_archive" "$_HY2_LIFE_LOG" "$rb_ok" <<'PY'
import json, sys
install_dir, installer, rc, klog, backup, log, rb = sys.argv[1:8]
code = "ROLLBACK_FAILED" if rb == "1" else "KERNEL_INSTALL_FAILED"
print(json.dumps({"ok": False, "code": code,
                  "message": "外部内核安装器失败 (rc=%s)：%s（%s；内核侧残留需看 kernel_log）" % (
                      rc, installer, "面板文件回滚失败，需手工恢复" if rb == "1" else "面板文件已回滚"),
                  "action": "install", "install_dir": install_dir,
                  "rolled_back": rb != "1", "rollback_verified": rb != "1",
                  "rollback_scope": "panel-files", "kernel_rc": int(rc),
                  "kernel_log": klog, "backup": backup or None, "log_file": log},
                 ensure_ascii=False))
PY
)"
            return 1
        fi
        kernel_version="$("$kernel_bin" version 2>/dev/null | head -n1 | tr -d '\r')"
        _hy2_life_log "内核已安装: $kernel_bin (${kernel_version:-unknown})"
    else
        _hy2_life_log "按 --skip-kernel 跳过内核安装；只铺面板/kctl/presets"
    fi

    # 4) 样本占位隔离: 官方安装器留下的 config.yaml 不是真节点, 移走备份+
    #    禁用裸单元, 免得 status/体检把模板 failed 算到真节点头上、开机撞 443。
    #    真 default 节点不动; @ 实例不动。清理失败不假装成功: 如实进回执。
    local placeholder_note="" placeholder_bak=""
    # 不用 $() 子 shell: HY2_PLACEHOLDER_BAK 要带回当前 shell 进回执
    if hy2_quarantine_placeholder_default >"$tmp/placeholder.note" 2>>"$_HY2_LIFE_LOG"; then
        placeholder_note="$(cat "$tmp/placeholder.note" 2>/dev/null)"
    else
        placeholder_note="官方样本占位隔离失败, 请手工处理 /etc/hysteria/config.yaml 与 hysteria-server.service"
    fi
    placeholder_bak="${HY2_PLACEHOLDER_BAK:-}"
    [[ -n "$placeholder_note" ]] && _hy2_life_log "$placeholder_note"

    local file_list
    file_list="$(printf '%s\n' "${updated[@]}" "${created[@]}" | sed '/^$/d')"
    local payload
    payload="$(python3 - "$install_dir" "$src_mode" "$src_dir" "$backup_archive" "$_HY2_LIFE_LOG" \
        "$kernel_ran" "$skip_kernel" "$kernel_installer" "$kernel_bin" "$kernel_version" \
        "$kernel_log" "$file_list" "${#unchanged[@]}" "$placeholder_bak" "$placeholder_note" <<'PY'
import json, sys
(install_dir, src_mode, src_dir, backup, log, kernel_ran, skip_kernel, installer,
 kernel_bin, kernel_version, klog, files, unchanged, ph_bak, ph_note) = sys.argv[1:16]
fl = [x for x in files.splitlines() if x]
print(json.dumps({
    "ok": True, "action": "install", "changed": bool(fl), "dry_run": False,
    "install_dir": install_dir,
    "source": {"mode": src_mode, "dir": src_dir or None},
    "files": fl, "unchanged_count": int(unchanged),
    "backup": backup or None,
    "kernel": {
        "ran": kernel_ran == "1", "skipped": skip_kernel == "1",
        "installer": None if skip_kernel == "1" else installer,
        "binary": kernel_bin or None, "version": kernel_version or None,
        "log": klog or None,
    },
    "log_file": log, "node_created": False,
    "placeholder_default": {
        "quarantined_backup": ph_bak or None,
        "note": ph_note or None,
    },
    "next_steps": [
        "显式建节点（必须给端口 + 证书/域名）：bash kctl.sh server node create --name <名字> --port <P> --domain <D>（或 --cert/--key） --json",
        "手工放行端口：bash kctl.sh server firewall allow --port <P> --proto udp --json",
        "启动节点：bash kctl.sh server node start --name <名字> --json",
    ],
}, ensure_ascii=False))
PY
)"
    rm -rf -- "$tmp" 2>/dev/null
    _hy2_life_log "install 完成"
    hy2_machine_emit "$payload"
    return 0
}

hy2_machine_uninstall() {
    local yes=0 dry=0 backup_dir="" log_file=""
    while (($#)); do
        case "$1" in
            --yes-i-mean-it) yes=1; shift ;;
            --dry-run) dry=1; shift ;;
            --backup-dir) [[ $# -ge 2 && -n "$2" ]] || { hy2_machine_err INVALID_ARGUMENT "--backup-dir 缺少取值" 2; return 2; }; backup_dir="$2"; shift 2 ;;
            --log-file) [[ $# -ge 2 && -n "$2" ]] || { hy2_machine_err INVALID_ARGUMENT "--log-file 缺少取值" 2; return 2; }; log_file="$2"; shift 2 ;;
            *) hy2_machine_err INVALID_ARGUMENT "未知参数: $1（server uninstall 支持 --yes-i-mean-it/--backup-dir/--log-file/--dry-run）" 2; return 2 ;;
        esac
    done
    if (( yes == 0 )); then
        hy2_machine_err INVALID_ARGUMENT "非交互卸载必须显式 --yes-i-mean-it（不会读 stdin 等你确认）" 2
        return 2
    fi
    if [[ -z "$backup_dir" ]]; then
        local broot="${HY2_BACKUP_ROOT:-/var/backups/hy2}"
        backup_dir="$broot/$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || date +%Y%m%d%H%M%S)-uninstall"
    fi
    _HY2_LIFE_LOG=""

    local install_dir etc_dir unit_dir bin_path
    install_dir="$(_hy2_life_install_dir)"
    etc_dir="$(_hy2_life_etc_dir)"
    unit_dir="$(_hy2_life_unit_dir)"
    bin_path="$(_hy2_life_bin_path)"

    local -a unit_files=(
        "$unit_dir/hysteria-server.service"
        "$unit_dir/hysteria-server@.service"
        "$unit_dir/hysteria-client.service"
        "$unit_dir/hysteria-relayclient.service"
    )
    local -a rm_paths=()
    local p
    for p in "$etc_dir" "$install_dir/nodes" "$install_dir/out" "$install_dir/certmeta"; do
        [[ -e "$p" ]] && rm_paths+=("$p")
    done
    [[ -e "$bin_path" ]] && rm_paths+=("$bin_path")
    local -a unit_existing=()
    local uf
    for uf in "${unit_files[@]}"; do
        [[ -e "$uf" ]] && unit_existing+=("$uf")
    done
    # 没有可删/可备份的东西：幂等成功，不动任何状态
    if (( ${#rm_paths[@]} == 0 && ${#unit_existing[@]} == 0 )); then
        hy2_machine_emit "$(python3 - "$install_dir" "$etc_dir" "$bin_path" "${#rm_paths[@]}" <<'PY'
import json, sys
install_dir, etc, binary, n = sys.argv[1:5]
print(json.dumps({"ok": True, "action": "uninstall", "changed": False, "removed": [],
                  "reason": "未检测到 HY2 安装残留（无 /etc/hysteria、无节点产物、无内核二进制或 unit 文件）",
                  "install_dir": install_dir, "etc_dir": etc, "binary": binary,
                  "panel_kept": True}, ensure_ascii=False))
PY
)"
        return 0
    fi

    local -a targets=("${rm_paths[@]}" "${unit_existing[@]}")
    if (( dry )); then
        hy2_machine_emit "$(python3 - "$install_dir" "$backup_dir" "$(printf '%s\n' "${targets[@]}")" <<'PY'
import json, sys
install_dir, backup, paths = sys.argv[1:4]
pl = [x for x in paths.splitlines() if x]
print(json.dumps({"ok": True, "action": "uninstall", "dry_run": True, "changed": False,
                  "would_remove": pl, "backup_dir": backup, "panel_kept": True,
                  "note": "dry-run 只读：不建备份、不删文件、不停单元"}, ensure_ascii=False))
PY
)"
        return 0
    fi

    mkdir -p -- "$backup_dir" 2>/dev/null || {
        hy2_machine_err INTERNAL "无法创建备份目录: $backup_dir（拒绝删除）" 1; return 1; }
    _HY2_LIFE_LOG="${log_file:-$backup_dir/uninstall.log}"
    : > "$_HY2_LIFE_LOG" 2>/dev/null || true
    _hy2_life_log "uninstall 开始: install_dir=$install_dir etc=$etc_dir bin=$bin_path"

    # 1) 备份（tar 可恢复）—— 备份失败或为空包 → 直接中止，一个字节都不删
    local backup_tar="$backup_dir/uninstall-backup.tar.gz"
    local -a rels=()
    for p in "${targets[@]}"; do rels+=("${p#/}"); done
    if ! tar -czf "$backup_tar" -C / "${rels[@]}" 2>/dev/null \
       || [[ -z "$(tar -tzf "$backup_tar" 2>/dev/null | head -n1)" ]]; then
        _hy2_life_log "备份失败/为空包，拒绝删除: $backup_tar"
        hy2_machine_err BACKUP_FAILED "卸载前备份失败（拒绝删除任何文件）: $backup_tar" 1
        return 1
    fi
    local restore_cmd="tar -C / -xzf '$backup_tar' && systemctl daemon-reload"
    _hy2_life_log "已备份: $backup_tar"

    # 2) 记录单元状态并停止/禁用 HY2 自己的单元（default + 实例 + client + relay）
    local -a units=("hysteria-server.service" "hysteria-client.service" "hysteria-relayclient.service")
    local un
    while IFS= read -r un; do
        [[ -n "$un" ]] && units+=("$un")
    done < <(systemctl list-units 'hysteria-server@*' --type=service --all --no-legend 2>/dev/null \
             | awk '{print $1}' | grep -E '^hysteria-server@[^.]+\.service$' || true)
    local -a uniq_units=() active_before=() enabled_before=()
    local -A seen_u=()
    for un in "${units[@]}"; do
        [[ -n "${seen_u[$un]:-}" ]] && continue
        seen_u[$un]=1; uniq_units+=("$un")
        if systemctl is-active --quiet "$un" 2>/dev/null; then active_before+=("$un"); fi
        if systemctl is-enabled --quiet "$un" 2>/dev/null; then enabled_before+=("$un"); fi
    done
    local stop_failed=0
    for un in "${uniq_units[@]}"; do
        systemctl stop "$un" 2>/dev/null || true
        systemctl disable "$un" 2>/dev/null || true
    done
    # 停止后复核：之前 active 的单元必须不再 active（systemd 不可用/无单元时忽略）
    if command -v systemctl >/dev/null 2>&1; then
        for un in "${active_before[@]}"; do
            if systemctl is-active --quiet "$un" 2>/dev/null; then
                stop_failed=1
                _hy2_life_log "单元停止后仍 active: $un"
            fi
        done
    fi
    if (( stop_failed )); then
        _hy2_life_log "停止单元失败，未删除任何文件"
        hy2_machine_emit "$(python3 - "$install_dir" "$backup_tar" "$_HY2_LIFE_LOG" <<'PY'
import json, sys
install_dir, backup, log = sys.argv[1:4]
print(json.dumps({"ok": False, "code": "STOP_FAILED",
                  "message": "停止 HY2 单元失败（尚未删除文件；备份仍在）",
                  "action": "uninstall", "install_dir": install_dir, "changed": False,
                  "backup": backup, "log_file": log, "rolled_back": False},
                 ensure_ascii=False))
PY
)"
        return 1
    fi

    # 3) 删除（只删列出的 HY2 路径）
    local remove_failed=0
    for p in "${rm_paths[@]}"; do
        case "$p" in
            ""|"/"|"."|"..") remove_failed=1; continue ;;
        esac
        rm -rf -- "$p" 2>/dev/null || remove_failed=1
    done
    for uf in "${unit_existing[@]}"; do
        rm -f -- "$uf" 2>/dev/null || remove_failed=1
    done
    systemctl daemon-reload 2>/dev/null || true

    # 4) 复核：目标路径/单元文件必须都没了
    local verify_failed=0
    for p in "${rm_paths[@]}"; do [[ -e "$p" ]] && verify_failed=1; done
    for uf in "${unit_existing[@]}"; do [[ -e "$uf" ]] && verify_failed=1; done
    if (( remove_failed || verify_failed )); then
        # 自动回滚：恢复备份 + 恢复之前 active/enabled 的单元
        _hy2_life_log "删除/复核失败，尝试从备份回滚"
        local rb_ok=1
        tar -C / -xzf "$backup_tar" 2>/dev/null || rb_ok=0
        systemctl daemon-reload 2>/dev/null || true
        for un in "${enabled_before[@]}"; do systemctl enable "$un" 2>/dev/null || true; done
        for un in "${active_before[@]}"; do systemctl start "$un" 2>/dev/null || true; done
        if (( rb_ok )); then
            for p in "${rm_paths[@]}"; do [[ -e "$p" ]] || rb_ok=0; done
            for uf in "${unit_existing[@]}"; do [[ -e "$uf" ]] || rb_ok=0; done
        fi
        local code="ROLLED_BACK" rc=1
        (( rb_ok )) || { code="ROLLBACK_FAILED"; rc=1; }
        _hy2_life_log "卸载失败，回滚结果=$code"
        hy2_machine_emit "$(python3 - "$code" "$install_dir" "$backup_tar" "$restore_cmd" "$_HY2_LIFE_LOG" <<'PY'
import json, sys
code, install_dir, backup, restore, log = sys.argv[1:6]
print(json.dumps({"ok": False, "code": code,
                  "message": "卸载失败（%s）；备份: %s" % (code, backup),
                  "action": "uninstall", "install_dir": install_dir,
                  "changed": code == "ROLLBACK_FAILED", "rolled_back": code == "ROLLED_BACK",
                  "backup": backup, "restore_command": restore, "log_file": log},
                 ensure_ascii=False))
PY
)"
        return "$rc"
    fi

    local removed_list; removed_list="$(printf '%s\n' "${targets[@]}")"
    local stopped_list; stopped_list="$(printf '%s\n' "${uniq_units[@]}")"
    local active_list; active_list="$(printf '%s\n' "${active_before[@]}")"
    _hy2_life_log "uninstall 完成；保留面板/kctl 与备份"
    hy2_machine_emit "$(python3 - "$install_dir" "$etc_dir" "$bin_path" "$backup_tar" "$restore_cmd" \
        "$_HY2_LIFE_LOG" "$removed_list" "$stopped_list" "$active_list" <<'PY'
import json, sys
(install_dir, etc, binary, backup, restore, log, removed, stopped, active) = sys.argv[1:10]
def lines(s): return [x for x in s.splitlines() if x]
print(json.dumps({
    "ok": True, "action": "uninstall", "changed": True,
    "removed": lines(removed), "units_stopped": lines(stopped),
    "units_active_before": lines(active),
    "backup": backup, "restore_command": restore, "log_file": log,
    "install_dir": install_dir, "etc_dir": etc, "binary": binary,
    "panel_kept": True,
    "kept": [install_dir, backup, "用户外部证书 / nginx / 其它内核未被触碰"],
}, ensure_ascii=False))
PY
)"
    return 0
}

_hy2_machine_dispatch() {
    local sub="${1:-}"; (($#)) && shift
    case "$sub" in
        __install)         hy2_machine_install "$@" ;;
        __uninstall)       hy2_machine_uninstall "$@" ;;
        __node_create)     hy2_machine_node_create "$@" ;;
        __node_delete)     hy2_machine_node_delete "$@" ;;
        __pick_hop_range)  hy2_machine_pick_hop_range "$@" ;;
        __config_validate) hy2_machine_config_validate "$@" ;;
        __client_lan_show)    hy2_machine_client_lan_show "$@" ;;
        __client_lan_set)     hy2_machine_client_lan_set "$@" ;;
        __node_start)         hy2_machine_node_ctl start "$@" ;;
        __node_stop)          hy2_machine_node_ctl stop "$@" ;;
        __node_restart)       hy2_machine_node_ctl restart "$@" ;;
        __shunt_outbound_add) hy2_machine_shunt_outbound_add "$@" ;;
        __shunt_rule_add)     hy2_machine_shunt_rule_add "$@" ;;
        __shunt_rule_del)     hy2_machine_shunt_rule_del "$@" ;;
        __shunt_apply)        hy2_machine_shunt_apply "$@" ;;
        __shunt_clear)        hy2_machine_shunt_clear "$@" ;;
        __auth_users)         hy2_machine_auth_users "$@" ;;
        __auth_user_add)      hy2_machine_auth_user_add "$@" ;;
        __auth_user_remove)   hy2_machine_auth_user_remove "$@" ;;
        __auth_creds)         hy2_machine_auth_creds "$@" ;;
        __relay_mapping_add)    hy2_machine_relay_mapping_add "$@" ;;
        __relay_mapping_remove) hy2_machine_relay_mapping_remove "$@" ;;
        __relay_apply)          hy2_machine_relay_apply "$@" ;;
        *) hy2_machine_err INVALID_ARGUMENT "未知机器子命令: $sub" 2 ;;
    esac
}

# 主程序
main() {
    # ---- 入口角色: 支持按角色直达 (PCC 从内核入口一键进面板, 不再二次选择) ----
    #   bash hy2-panel-b.sh server  → 服务端菜单 server_menu
    #   bash hy2-panel-b.sh client  → 客户端面板 client_dashboard
    #   无参数 / 未知参数            → 主菜单 show_menu (与旧行为一致)
    #   __node_*|__config_validate   → kctl.sh 机器入口 (非交互, 无 banner/快捷方式)
    local _role="menu" _machine=""
    # >>> HY2_ARGV_PARSE_BEGIN
    case "${1:-}" in
        server)        _role="server" ;;
        client)        _role="client" ;;
        deploy)        _role="deploy" ;;
        status)        _role="status" ;;
        check)         _role="check" ;;
        __node_create|__node_delete|__node_start|__node_stop|__node_restart|__config_validate|__pick_hop_range|__shunt_outbound_add|__shunt_rule_add|__shunt_rule_del|__shunt_apply|__shunt_clear|__relay_mapping_add|__relay_mapping_remove|__relay_apply|__auth_users|__auth_creds|__auth_user_add|__auth_user_remove|__client_lan_show|__client_lan_set|__install|__uninstall) _machine="$1" ;;
        *)             _role="menu" ;;
    esac
    # <<< HY2_ARGV_PARSE_END

    # 并发保护: 同一时刻只允许一个面板
    # 机器入口用独立锁: PCC 的写操作不应被 SSH 上已打开的交互面板挡死
    local lockf
    if [[ -n "$_machine" ]]; then
        lockf="${HY2_PANEL_LOCK:-/tmp/hy2-panel-machine.lock}"
    else
        lockf="${HY2_PANEL_LOCK:-/tmp/hy2-panel.lock}"
    fi
    exec 9>"$lockf"
    if ! flock -n 9 2>/dev/null; then
        echo "另一个 hy2 管理面板正在运行 ($lockf), 请先关闭它再操作。"; exit 1
    fi
    load_bw_env

    # 机器入口: 不打印 banner / 不写 catmihy2 快捷方式 / 不进交互菜单
    if [[ -n "$_machine" ]]; then
        _hy2_machine_dispatch "$@"
        return $?
    fi

    # CLI 子命令 (deploy/status/check) 不打印 banner / 不写快捷方式
    if [[ "$_role" == "menu" || "$_role" == "server" || "$_role" == "client" ]]; then
        show_banner
        create_shortcut
    fi

    # >>> HY2_ARGV_ROUTE_BEGIN
    case "$_role" in
        server) server_menu ;;   # 自带 while 循环; 返回即退出面板
        client) client_dashboard ;;
        deploy) one_click_deploy ;;
        status) sys_status 2>/dev/null; echo "节点:"; node_list 2>/dev/null ;;
        check)  scan_nodes; for n in ${NODE_NAMES[@]+"${NODE_NAMES[@]}"}; do uf="$(node_file "$n")"; echo "== $n"; if validate_node_cfg "$uf" 2>/dev/null; then echo "  OK"; else echo "  FAIL"; fi; done ;;
        *)      while true; do show_menu; done ;;
    esac
    # <<< HY2_ARGV_ROUTE_END
}

node_advanced_edit() {
    local n; n=$(node_pick) || { print_warning "无节点"; return; }
    local uf; uf=$(node_file "$n")
    [[ -f "$uf" ]] || { print_error "节点文件不存在: $uf"; return; }
    python3 - "$uf" <<'PY'
import sys, yaml
f=sys.argv[1]
d=yaml.safe_load(open(f)) or {}
m=d.get("masquerade",{}) or {}
print("当前 masquerade.type:", m.get("type","proxy"))
o=d.get("obfs",{}) or {}
print("当前 obfs:", o.get("type","(无)"))
mm=d.get("mimic",{}) or {}
print("当前 mimic.enabled:", mm.get("enabled",False))
q=d.get("quic",{}) or {}
print("当前 quic.maxIdleTimeout:", q.get("maxIdleTimeout","30s"))
print("当前 quic.disablePathMTUDiscovery:", q.get("disablePathMTUDiscovery",False))
PY
    local mt; mt=$(safe_read "masquerade type (proxy/file/string)" "$(python3 -c "import yaml; d=yaml.safe_load(open('$uf')) or {}; print((d.get('masquerade') or {}).get('type','proxy'))")")
    local md=""
    if [[ "$mt" == "file" ]]; then md=$(safe_read "静态文件目录" "/var/www/html"); fi
    local ot; ot=$(safe_read "obfs type (salamander/gecko/空=不改)" "$(python3 -c "import yaml; d=yaml.safe_load(open('$uf')) or {}; print((d.get('obfs') or {}).get('type',''))")")
    local obfspw=""
    if [[ -n "$ot" ]]; then
        obfspw=$(python3 -c "import yaml; d=yaml.safe_load(open('$uf')) or {}; o=d.get('obfs') or {}; t=o.get('type'); inner=o.get(t) or {}; print(inner.get('password',''))")
        if [[ -z "$obfspw" ]]; then obfspw=$(safe_read "obfs 密码" ""); fi
    fi
    local mim; mim=$(safe_read "mimic enabled (true/false)" "$(python3 -c "import yaml; d=yaml.safe_load(open('$uf')) or {}; print(str((d.get('mimic') or {}).get('enabled',False)).lower())")")
    local mi="eth0"
    if [[ "$mim" == "true" ]]; then mi=$(safe_read "mimic interface" "eth0"); fi
    local qidle; qidle=$(safe_read "quic maxIdleTimeout" "$(python3 -c "import yaml; d=yaml.safe_load(open('$uf')) or {}; print((d.get('quic') or {}).get('maxIdleTimeout','30s'))")")
    local qp; qp=$(safe_read "quic disablePathMTUDiscovery (true/false)" "$(python3 -c "import yaml; d=yaml.safe_load(open('$uf')) or {}; print(str((d.get('quic') or {}).get('disablePathMTUDiscovery',False)).lower())")")

    python3 - "$uf" "$mt" "$md" "$ot" "$obfspw" "$mim" "$mi" "$qidle" "$qp" <<'PYEOF'
import sys, yaml
f, mt, md, ot, obfspw, mim, mi, qidle, qp = sys.argv[1:]
d = yaml.safe_load(open(f)) or {}
if mt:
    m = d.get("masquerade") or {}
    m["type"] = mt
    if mt == "file":
        m["file"] = {"dir": md or "/var/www/html"}
        m.pop("proxy", None); m.pop("string", None)
    elif mt == "proxy":
        m.setdefault("proxy", {"url": "https://bing.com", "rewriteHost": True})
        m.pop("file", None); m.pop("string", None)
    elif mt == "string":
        m["string"] = {"content": "Hello", "headers": {"content-type": "text/plain"}, "statusCode": 200}
        m.pop("proxy", None); m.pop("file", None)
    d["masquerade"] = m
if ot:
    if obfspw:
        d["obfs"] = {"type": ot, ot: {"password": obfspw}}
    else:
        d.pop("obfs", None)
if mim in ("true","false"):
    if mim == "true":
        d["mimic"] = {"enabled": True, "interface": mi}
    else:
        d.pop("mimic", None)
q = d.get("quic") or {}
q["maxIdleTimeout"] = qidle or "30s"
q["disablePathMTUDiscovery"] = (qp == "true")
d["quic"] = q
yaml.safe_dump(d, open(f, "w"), default_flow_style=False, sort_keys=False, allow_unicode=True)
print("OK")
PYEOF
    if [[ $? -eq 0 ]]; then
        if validate_node_cfg "$uf"; then
            print_ok "高级设置已写入并校验通过"
            local un="hysteria-server@${n}.service"
            [[ "$n" == "default" ]] && un="hysteria-server.service"
            systemctl restart "$un" 2>/dev/null
            sleep 1
            if systemctl is-active --quiet "$un"; then print_ok "已重启 $n 并确认 active"
            else print_error "重启后节点未 active, 请查 journalctl -u $un"; return 1; fi
        else
            print_error "配置校验失败"
        fi
    else
        print_error "写入失败"
    fi
}


node_auth_user_add() {  # $1=node $2=user $3=password
    local n="$1" u="$2" pw="$3"
    local uf; uf=$(node_file "$n")
    [[ -f "$uf" ]] || { print_error "节点文件不存在"; return 1; }
    python3 - "$uf" "$u" "$pw" <<'PYEOF'
import sys, yaml
f,u,pw=sys.argv[1:]
d=yaml.safe_load(open(f)) or {}
auth=d.setdefault("auth",{})
auth["type"]="userpass"
up=auth.setdefault("userpass",{})
up[u]=pw
yaml.safe_dump(d, open(f,"w"), default_flow_style=False, sort_keys=False, allow_unicode=True)
print("OK")
PYEOF
    validate_node_cfg "$uf"
}

node_auth_user_remove() {  # $1=node $2=user
    local n="$1" u="$2"
    local uf; uf=$(node_file "$n")
    [[ -f "$uf" ]] || { print_error "节点文件不存在"; return 1; }
    python3 - "$uf" "$u" <<'PYEOF'
import sys, yaml
f,u=sys.argv[1:]
d=yaml.safe_load(open(f)) or {}
auth=d.get("auth",{})
up=auth.get("userpass",{})
if u in up:
    del up[u]
    yaml.safe_dump(d, open(f,"w"), default_flow_style=False, sort_keys=False, allow_unicode=True)
    print("OK")
else:
    print("NOTFOUND")
PYEOF
    validate_node_cfg "$uf"
}



# 允许被新模块结构 source 而不自动执行 main（模块化重构）
if [[ "${BASH_SOURCE[0]:-$0}" == "${0}" ]]; then
    main "$@"
fi

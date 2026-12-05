#!/bin/bash

# 配置文件路径
SERVICE_NAME="hysteria-server"
OVERRIDE_DIR="/etc/systemd/system/${SERVICE_NAME}.service.d"
OVERRIDE_FILE="${OVERRIDE_DIR}/override.conf"
LOG_FILE="/root/hy2/logfile.txt"
CLEANUP_SCRIPT="/usr/local/bin/cleanup_logs.sh"
# 统一周期: 每天凌晨 1 点（与 unlog.sh 的撤销口径一致）
CRON_JOB="0 1 * * * $CLEANUP_SCRIPT"

# 检查是否以root用户运行
if [ "$EUID" -ne 0 ]; then
    echo "请以 root 用户运行此脚本"
    exit 1
fi

# 创建日志目录（如果不存在）
mkdir -p /root/hy2

# 确保日志文件存在并设置权限
touch "$LOG_FILE"
chmod 664 "$LOG_FILE"

# 创建 override 配置文件目录
echo "Creating override configuration in $OVERRIDE_FILE..."
mkdir -p "$OVERRIDE_DIR"

# 写入日志配置到 override 文件
cat <<EOF | sudo tee "$OVERRIDE_FILE" > /dev/null
[Service]
StandardOutput=append:$LOG_FILE
StandardError=append:$LOG_FILE
EOF

# 重新加载 systemd 配置
echo "Reloading systemd daemon..."
sudo systemctl daemon-reload

# 重启服务以应用日志配置
echo "Restarting $SERVICE_NAME service..."
sudo systemctl restart "$SERVICE_NAME"

# 检查服务状态
echo "Service $SERVICE_NAME status with new logging configuration:"
sudo systemctl status "$SERVICE_NAME" --no-pager

# 创建清理脚本
# 注意: 日志由 hysteria 以 append 方式持续写入，mtime 永远是新的，
# 因此**不能**用 `find -mtime`（谓词恒假）也**不能** rm 整个文件（进程仍持 fd，
# 空间要重启才释放）。这里就地裁剪：按行保留尾部 KEEP_LINES 行，
# 并用字节上限 MAX_BYTES 兜底；截断保留同一 inode，hysteria 无需重启即可继续写。
cat << 'EOF' > "$CLEANUP_SCRIPT"
#!/bin/bash
# cleanup_logs.sh —— hysteria2 日志裁剪脚本（由 log.sh 生成，请勿手工修改）
# 可用环境变量覆盖: HY2_LOG_FILE / HY2_LOG_KEEP_LINES / HY2_LOG_MAX_BYTES / HY2_LOG_CLEANUP_LOG
LOG_FILE="${HY2_LOG_FILE:-/root/hy2/logfile.txt}"
KEEP_LINES="${HY2_LOG_KEEP_LINES:-2000}"
MAX_BYTES="${HY2_LOG_MAX_BYTES:-16777216}"
RUN_LOG="${HY2_LOG_CLEANUP_LOG:-/var/log/cleanup_logs.log}"

ts() { date '+%F %T'; }
log() { echo "$(ts): $*" >> "$RUN_LOG" 2>/dev/null; }

# 保证文件末尾有换行，避免后续 append 与上一行粘连
ensure_newline() {
    [ -s "$LOG_FILE" ] || return 0
    if [ "$(tail -c 1 "$LOG_FILE" | wc -l)" -eq 0 ]; then
        echo >> "$LOG_FILE"
    fi
}

trim_lines() {  # $1=保留尾部行数
    local n="$1" tmp
    tmp=$(mktemp) || return 1
    if tail -n "$n" "$LOG_FILE" > "$tmp" 2>/dev/null; then
        cat "$tmp" > "$LOG_FILE"
    fi
    rm -f "$tmp"
    ensure_newline
}

trim_bytes() {  # $1=保留尾部字节数
    local n="$1" tmp
    tmp=$(mktemp) || return 1
    if tail -c "$n" "$LOG_FILE" > "$tmp" 2>/dev/null; then
        cat "$tmp" > "$LOG_FILE"
    fi
    rm -f "$tmp"
    ensure_newline
}

if [ ! -f "$LOG_FILE" ]; then
    log "日志文件未找到：$LOG_FILE"
    exit 0
fi

if ! [[ "$KEEP_LINES" =~ ^[0-9]+$ ]]; then
    log "配置非法 KEEP_LINES=$KEEP_LINES，跳过本次裁剪"
    exit 0
fi
if ! [[ "$MAX_BYTES" =~ ^[0-9]+$ ]]; then
    MAX_BYTES=16777216
fi

inode_before=$(stat -c %i "$LOG_FILE" 2>/dev/null)
size_before=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
lines_before=$(wc -l < "$LOG_FILE" 2>/dev/null | tr -d ' ')
lines_before=${lines_before:-0}

action=""
if [ "$KEEP_LINES" -eq 0 ]; then
    : > "$LOG_FILE"
    action="已就地截断为 0 字节 (KEEP_LINES=0)"
elif [ "$lines_before" -gt "$KEEP_LINES" ]; then
    if trim_lines "$KEEP_LINES"; then
        action="保留尾部 $KEEP_LINES 行"
    else
        action="按行裁剪失败"
    fi
fi

size_now=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
if [ "$size_now" -gt "$MAX_BYTES" ]; then
    if trim_bytes "$MAX_BYTES"; then
        action="${action:+$action；}超出 $MAX_BYTES 字节，仅保留尾部字节"
    fi
fi
[ -n "$action" ] || action="无需裁剪"

size_after=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
inode_after=$(stat -c %i "$LOG_FILE" 2>/dev/null)
log "裁剪完成：$action；行 $lines_before；字节 ${size_before:-?} -> ${size_after:-?}；inode ${inode_before:-?} -> ${inode_after:-?}"
exit 0
EOF

# 赋予清理脚本执行权限
chmod +x "$CLEANUP_SCRIPT"

# 添加 cron 任务（幂等：先删掉所有指向该脚本的旧行，再写入唯一一行）
# 旧版本用 `grep -q || crontab -`，周期变更不会生效、也可能重复追加；这里改为重写。
install_cron() {
    local tmp
    tmp=$(mktemp) || return 1
    crontab -l 2>/dev/null | grep -v -F "$CLEANUP_SCRIPT" > "$tmp" || true
    printf '%s\n' "$CRON_JOB" >> "$tmp"
    crontab "$tmp"
    local rc=$?
    rm -f "$tmp"
    return $rc
}

if install_cron; then
    echo "清理脚本已创建，并配置为每天凌晨1点自动执行（保留尾部 2000 行，超 16MB 兜底裁剪）。"
else
    echo "警告：cron 安装失败，请手工执行 crontab -e 添加: $CRON_JOB" >&2
fi

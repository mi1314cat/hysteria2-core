#!/bin/bash
# unlog.sh —— 撤销 log.sh 的日志配置（幂等：重复执行不报错、不重复动作）
#
# 撤销内容（与 log.sh 一一对应）：
#   1. 移除 systemd drop-in：/etc/systemd/system/hysteria-server.service.d/override.conf
#   2. systemctl daemon-reload + 重启受影响的单元（仅 hysteria-server.service）
#   3. 移除 cron 中的 cleanup_logs.sh 任务行
#   4. 删除 /usr/local/bin/cleanup_logs.sh
# 不删除历史日志 /root/hy2/logfile.txt（内容归用户，需手工清理）。

LOG_FILE="/root/hy2/logfile.txt"
SERVICE_NAME="hysteria-server"
OVERRIDE_DIR="/etc/systemd/system/${SERVICE_NAME}.service.d"
OVERRIDE_FILE="${OVERRIDE_DIR}/override.conf"
CLEANUP_SCRIPT="/usr/local/bin/cleanup_logs.sh"

# >>> dropin-judge（可整段抽取测试） >>>
# 判据（V-65 放宽）：drop-in 里存在 StandardOutput / StandardError 且值为 `append:` 前缀，
# 即认为是 log.sh 写的那一类（**不绑定具体日志路径**——LOG_FILE 被改过也能撤销，
# 否则路径一换就跳过删除、日志配置永久残留）。非 append（journal/console 等）不动。
_is_pcc_log_dropin() {  # $1=drop-in 文件；是 log.sh 那类 append: 配置则返回 0
    local f="$1"
    [ -f "$f" ] || return 1
    grep -Eq '^[[:space:]]*(StandardOutput|StandardError)[[:space:]]*=[[:space:]]*append:' "$f" 2>/dev/null
}
# <<< dropin-judge <<<

# 检查是否以root用户运行
if [ "$EUID" -ne 0 ]; then
    echo "请以 root 用户运行此脚本"
    exit 1
fi

# ---- 1. 移除 override.conf -------------------------------------------------
# 只删除确实由 log.sh 写入的 drop-in（StandardOutput/StandardError = append:），
# 避免误删用户自定义的 override 内容。
REMOVED_OVERRIDE=0
if [ -f "$OVERRIDE_FILE" ]; then
    if _is_pcc_log_dropin "$OVERRIDE_FILE"; then
        if rm -f "$OVERRIDE_FILE"; then
            REMOVED_OVERRIDE=1
            echo "已移除 $OVERRIDE_FILE"
        else
            echo "移除 $OVERRIDE_FILE 失败，终止" >&2
            exit 1
        fi
    else
        echo "跳过 $OVERRIDE_FILE：未发现 StandardOutput/StandardError=append: 配置（疑似用户自定义），保持不动"
    fi
else
    echo "未发现 $OVERRIDE_FILE，无需移除"
fi

# 空目录清理（目录为空才删，不影响用户其它 drop-in）
if [ -d "$OVERRIDE_DIR" ] && [ -z "$(ls -A "$OVERRIDE_DIR" 2>/dev/null)" ]; then
    rmdir "$OVERRIDE_DIR" 2>/dev/null && echo "已移除空目录 $OVERRIDE_DIR"
fi

# ---- 2. daemon-reload + restart（只动受影响的单元） ------------------------
# log.sh 写的 drop-in 位于 hysteria-server.service.d，对该单元生效；
# hysteria-server@*.service（多节点实例）从未装过该 drop-in，重启它们只会造成
# 无谓的隧道中断，因此这里不碰 @ 实例。
# 仅当单元当前处于 active 时才 restart：对已停止的服务做 start 是副作用。
if [ "$REMOVED_OVERRIDE" -eq 1 ]; then
    systemctl daemon-reload && echo "已 systemctl daemon-reload"
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        if systemctl restart "${SERVICE_NAME}.service"; then
            echo "已重启 ${SERVICE_NAME}.service（日志回到 journald）"
        else
            echo "重启 ${SERVICE_NAME}.service 失败，请手工检查" >&2
        fi
    else
        echo "${SERVICE_NAME}.service 当前未运行，跳过 restart（下次启动即不再写 $LOG_FILE）"
    fi
else
    echo "无需 daemon-reload / restart"
fi

# >>> cron-match（log.sh / unlog.sh 必须保持一致；测试可整段抽取） >>>
# 只认「5 段标准时间字段 + 命令字段第一个 token 恰好等于 $CLEANUP_SCRIPT」的行。
# 不用 `grep -F` 子串过滤：那会把任何提到该路径的**注释行**或包装脚本行一起删掉（V-65）。
_cron_is_ours() {  # $1=crontab 行；是我们自己的清理任务则返回 0
    local line="${1%$'\r'}"
    # 去掉首尾空白
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    # 空行、注释行永不匹配（用户在任何注释里写路径都不该被删）
    [ -n "$line" ] || return 1
    [ "${line:0:1}" != "#" ] || return 1
    local f1 f2 f3 f4 f5 rest
    read -r f1 f2 f3 f4 f5 rest <<< "$line" || return 1
    [ -n "${f5:-}" ] && [ -n "${rest:-}" ] || return 1
    # 时间字段只允许 cron 字符集，避免把命令里的路径误当成时间字段
    local t='^[0-9*][0-9*/,-]*$'
    [[ "$f1" =~ $t && "$f2" =~ $t && "$f3" =~ $t && "$f4" =~ $t && "$f5" =~ $t ]] || return 1
    # 命令字段第一个 token 必须**恰好**等于脚本路径（.bak / 前缀目录等变体不算）
    local cmd="${rest%%[[:space:]]*}"
    [ "$cmd" = "$CLEANUP_SCRIPT" ] || return 1
    local tail="${rest#"$cmd"}"
    tail="${tail#"${tail%%[![:space:]]*}"}"
    [ -n "$tail" ] || return 0
    # 脚本路径之后只允许输出重定向，不允许串联其它命令；
    # 这里刻意用单引号匹配**字面量** $( 和反引号，不做任何展开。
    # shellcheck disable=SC2016
    case "$tail" in
        *';'*|*'&&'*|*'||'*|*'`'*|*'$('*) return 1 ;;
    esac
    return 0
}

# 把当前 crontab 打到 stdout；「没有 crontab」视为空表（不是错误）。
_cron_read() {
    local err out rc
    err="$(mktemp)" || { echo "警告：mktemp 失败，无法读取 crontab" >&2; return 1; }
    out="$(mktemp)" || { rm -f "$err"; echo "警告：mktemp 失败，无法读取 crontab" >&2; return 1; }
    crontab -l > "$out" 2> "$err"; rc=$?
    if [ "$rc" -ne 0 ] && ! grep -qi 'no crontab' "$err" 2>/dev/null; then
        echo "警告：读取 crontab 失败（rc=$rc）：$(tr '\n' ' ' < "$err" 2>/dev/null)" >&2
        rm -f "$err" "$out"
        return 1
    fi
    cat "$out"
    rm -f "$err" "$out"
    return 0
}
# <<< cron-match <<<

# ---- 3. 移除 cron（只删自己那一条，保留用户其它条目） ----------------------
# 旧版按路径子串过滤，会连带删掉含该路径的注释行/用户包装行；新版按
# 「时间字段 + 命令字段首个 token」精确匹配。
CUR_CRON=$(mktemp) || { echo "警告：mktemp 失败，已跳过 cron 清理" >&2; CUR_CRON=""; }
if [ -z "$CUR_CRON" ]; then
    :
elif ! _cron_read > "$CUR_CRON"; then
    # 读不到 crontab 时绝不能走 `crontab -r` 分支，否则会清空用户全部任务
    echo "警告：无法读取 crontab，已跳过 cron 清理；请手工执行 crontab -e 删除含 $CLEANUP_SCRIPT 的行" >&2
else
    KEPT_CRON=$(mktemp) || { echo "警告：mktemp 失败，已跳过 cron 清理" >&2; KEPT_CRON=""; }
    if [ -n "$KEPT_CRON" ]; then
        REMOVED_CRON=0
        _line=""
        while IFS= read -r _line || [ -n "$_line" ]; do
            if _cron_is_ours "$_line"; then
                REMOVED_CRON=$((REMOVED_CRON + 1))
                continue
            fi
            printf '%s\n' "$_line"
        done < "$CUR_CRON" > "$KEPT_CRON"
        if [ "$REMOVED_CRON" -eq 0 ]; then
            echo "cron 中未发现清理任务，无需修改"
        elif [ -s "$KEPT_CRON" ]; then
            if crontab "$KEPT_CRON"; then
                echo "已从 cron 移除清理任务（$REMOVED_CRON 条，其余条目保留）"
            else
                echo "警告：更新 crontab 失败（请手工执行 crontab -e 删除含 $CLEANUP_SCRIPT 的行）" >&2
            fi
        else
            if crontab -r 2>/dev/null; then
                echo "已从 cron 移除清理任务（用户 crontab 无其它条目，整体清除）"
            else
                echo "警告：crontab -r 失败，请手工执行 crontab -e 检查" >&2
            fi
        fi
        rm -f "$KEPT_CRON"
    fi
fi
[ -n "$CUR_CRON" ] && rm -f "$CUR_CRON"

# ---- 4. 删除清理脚本 -------------------------------------------------------
if [ -f "$CLEANUP_SCRIPT" ]; then
    rm -f "$CLEANUP_SCRIPT" && echo "已删除 $CLEANUP_SCRIPT"
else
    echo "未发现 $CLEANUP_SCRIPT，无需删除"
fi

echo "完成：日志配置已撤销；历史日志 $LOG_FILE 保留，如需清理请手工处理。"
exit 0

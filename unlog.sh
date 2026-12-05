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

# 检查是否以root用户运行
if [ "$EUID" -ne 0 ]; then
    echo "请以 root 用户运行此脚本"
    exit 1
fi

# ---- 1. 移除 override.conf -------------------------------------------------
# 只删除确实由 log.sh 写入的 drop-in（含 append:<LOG_FILE>），
# 避免误删用户自定义的 override 内容。
REMOVED_OVERRIDE=0
if [ -f "$OVERRIDE_FILE" ]; then
    if grep -qF "append:${LOG_FILE}" "$OVERRIDE_FILE" 2>/dev/null; then
        if rm -f "$OVERRIDE_FILE"; then
            REMOVED_OVERRIDE=1
            echo "已移除 $OVERRIDE_FILE"
        else
            echo "移除 $OVERRIDE_FILE 失败，终止" >&2
            exit 1
        fi
    else
        echo "跳过 $OVERRIDE_FILE：未发现指向 $LOG_FILE 的 append 配置（疑似用户自定义），保持不动"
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

# ---- 3. 移除 cron（保留用户其它条目） --------------------------------------
# 用重写方式删除所有指向 cleanup_logs.sh 的行：旧版 crontab 可能是
# `0 1 * * *` 或 `0 1 */3 * *`，周期变更后按整行匹配抓不到，故按路径匹配。
TMP_CRON=$(mktemp) || { echo "mktemp 失败" >&2; exit 1; }
crontab -l 2>/dev/null | grep -v -F "$CLEANUP_SCRIPT" > "$TMP_CRON" || true
if [ -s "$TMP_CRON" ]; then
    if crontab "$TMP_CRON"; then
        echo "已从 cron 移除清理任务（其余条目保留）"
    else
        echo "更新 crontab 失败，请手工执行 crontab -e 删除含 $CLEANUP_SCRIPT 的行" >&2
    fi
else
    if crontab -r 2>/dev/null; then
        echo "已从 cron 移除清理任务（用户 crontab 无其它条目，整体清除）"
    else
        echo "cron 中未发现清理任务"
    fi
fi
rm -f "$TMP_CRON"

# ---- 4. 删除清理脚本 -------------------------------------------------------
if [ -f "$CLEANUP_SCRIPT" ]; then
    rm -f "$CLEANUP_SCRIPT" && echo "已删除 $CLEANUP_SCRIPT"
else
    echo "未发现 $CLEANUP_SCRIPT，无需删除"
fi

echo "完成：日志配置已撤销；历史日志 $LOG_FILE 保留，如需清理请手工处理。"
exit 0

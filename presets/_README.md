# 目录说明：presets/

- 用途：`install-preset.sh` 的默认值文件（`defaults.conf`），可被 `-f` 覆盖
- 创建者：hysteria2 内核子代理（PCC 预设任务）
- 创建时间：2026-12-14
- 来源任务：`handoff/_tasks/20261214-pcc-presets/`，契约 `CONTRACT-install-preset.md` §2
- 可否删除：需保留（`install-preset.sh` 依赖它；删掉只是失去出厂默认值，脚本仍可用内置值）
- 保留期限：永久
- 内容概要：
  - `defaults.conf` — 纯 `大写KEY=VALUE` + 注释；契约 §2 的 9 个键（PRESET/PROTO/TIER/PORT/
    DOMAIN/TAG_PREFIX/COUNT/CDN_MODE/ON_EXIST）+ 本内核扩展项（CERT/KEY/CERT_MODE/OBFS/
    BANDWIDTH/CONGESTION/BBR_PROFILE/HOP/ECH_*/LISTEN_HOST/PORT_*/）的注释样例。
  - 本内核是**单协议内核**，没有字段表；「预设」= 推荐的参数组合，由脚本 + 本目录维护。

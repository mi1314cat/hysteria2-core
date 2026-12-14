# 目录说明：tools/

- 用途：内核仓库的验收/门禁脚本（纯 bash，无需额外依赖）
- 创建者：hysteria2 内核子代理（PCC 预设任务）
- 创建时间：2026-12-14
- 来源任务：`handoff/_tasks/20261214-pcc-presets/`，契约 `CONTRACT-install-preset.md` §8 + §9.4
- 可否删除：需保留（进 RN 门禁）
- 保留期限：永久
- 内容概要：
  - `check_preset_install.sh` — `install-preset.sh` 的验收门禁：契约 §8 的 8 条 +
    §9.4 的 4 条（hy2 版：`--cdn nginx|argo` 必须**明确拒绝并退 3**，且不落地任何入口配置）。
    必须在测试机以 root 跑（会真建节点、真起 systemd 实例），跑完自动删掉本次建的节点。
    非 root / 内核未装 → 退出码 3；断言失败 → 退出码 1。
    用法：`bash tools/check_preset_install.sh`

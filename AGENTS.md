# AGENTS.md — hysteria2 内核封装

> 项目级规矩。全局规矩（`~/.dsh/AGENTS.md`）优先。示例值一律 `example.com` / `198.51.100.10`。

## 这个仓库是什么

## 机器接口（原生 CLI，菜单全功能对等见 docs/MENU-CLI-PARITY.md）
```
bash hy2-panel-b.sh --json <命令...>      # 单行 JSON 信封：{ok,code,message,data,meta:{schema:1}}
```
退出码：`0` 成功 / `1` 内部错 / `2` 参数错 / `3` 不支持 / `4` 未找到 / `6` 超时 / `7` 依赖缺失。
**能力表不许撒谎**：`capabilities.data.commands[X].supported` 必须等于"现在真的能用"，做不到就报 false + reason。

## 怎么测
- `bash tests/test_panel_server_status.sh`（面板状态）
- `bash tools/check_preset_install.sh`（install-preset 契约门禁：profile/cdn/…）
- 原生 CLI 自检：`bash hy2-panel-b.sh --json capabilities` / `bash hy2-panel-b.sh --json server doctor`；T-048 门禁 `bash tests/test_t048_native_cli.sh`

真机验证在**测试服务器**上做（`ssh <测试机>`），不要在开发工作站跑批量/长时间测试。

## 架构里不明显的地方
1. 节点是 **systemd 模板实例** `hysteria-server@<name>`，改配置后要 `daemon-reload` + 重启**所有**实例并逐个验证 active。
2. `masquerade` 目前只写 `type: proxy`（反代外站）；**没有 `type: file`**（本地静态目录）。
3. `trafficStats` 的 secret 只落 0600 文件，`status` 只回文件路径，绝不回显明文。
4. `auth.type=password` 时 client id 恒为 `user`，只有聚合粒度。

## 五个通用黄金规则
1. **验证后才说完成。** 改业务逻辑跑测试，改界面真打开看。
2. **跟随周围代码。** 模仿已有文件的命名与结构。
3. **最小改动。** 不做顺手重构，不新增未经同意的依赖。
4. **大错之前先问。** 改公共接口（原生 CLI 命令/回执形状）、删数据、改安装器 —— 先出计划。
5. **每个绿灯就提交。** 完成一个可验证的小步就 commit。

## 红线
- `git commit -F 文件`（`-m` 里带反引号会被 shell 执行）。
- 提交前跑仓库自己的检查器；示例一律用占位符，**不许**真实 IP/域名/凭据。
- 原生 CLI 的 `--json` 输出必须单行、可被 `jq` 解析；日志一律走 stderr。

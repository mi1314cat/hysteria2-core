# 测试

## 本地
- `bash tests/test_panel_server_status.sh` — 面板状态聚合 + catmihy2 幂等。
- `bash tests/test_capabilities_truth.sh` — capabilities 真实性门禁。
- `bash tests/test_lifecycle_noninteractive.sh` — 安装/卸载生命周期。
- `tools/check_preset_install.sh` — 预设安装契约。

## RN (Debian 13, ssh rn)
- 独立目录/端口，不碰现有服务。
- hy2-cli capabilities/doctor、节点 create→validate→delete smoke。
- 模块化安装 smoke (HY2_INSTALL_ROOT 临时目录)。

## 已知未验证
- 客户端真实连接 (需独立客户端环境)。
- 内核升级回滚 (RN 无标准路径 hysteria 二进制)。
- Gecko/mimic/masquerade file/random hop intervals (新实现, 未实测)。

## 环境限制
- 测试用 /tmp 仅限项目测试；正式产物放 _tasks runs/。
- CC 受保护，只读。

## RN/CC 验证 (2026-12-26)
- RN: hysteria 二进制已安装 (v2.14.1, /usr/local/bin/hysteria); 节点 create/start/status ok; 升级 --reinstall 与 downgrade/up 回 ok; 客户端真实连接在 CC 验证通过 (SOCKS5, IP 经隧道)。
- CC: 受保护; 仅临时配置/进程/端口, 测试后清理, 未修改现有配置。

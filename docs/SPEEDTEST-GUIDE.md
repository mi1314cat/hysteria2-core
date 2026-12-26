# 内置测速 (Speed Test) 使用指南

## 原理
Hysteria2 内置测速工具, 客户端测试与服务端的上/下行带宽。
- 服务端需开启 `speedTest: true`
- 客户端执行 `hysteria speedtest`
- 测速遵循配置中的 bandwidth 设置 (Brutal 模式下不会探测最大带宽)

## 服务端配置
```yaml
speedTest: true
```
本面板: 节点新增时 "启用内置 speedTest (true/false)" 或 节点高级设置。

## 客户端使用
```bash
# 默认: 时间模式, 各方向 10s
hysteria speedtest -c client.yaml

# 自定义时长
hysteria speedtest --duration 30s

# 大小模式: 各方向传输 200MB
hysteria speedtest --data-size 209715200

# 跳过上传/下载
hysteria speedtest --skip-upload
hysteria speedtest --skip-download

# 用 B/s 而非 b/s
hysteria speedtest --use-bytes
```

## 注意
- 测速流量计入该用户的 trafficStats
- 不受 ACL/outbounds 影响 (内核内部处理)
- Brutal 模式下不会探测最大带宽 (遵循 bandwidth 设置)

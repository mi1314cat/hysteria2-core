# Realms P2P 模式使用指南

## 适用场景
- 服务端没有公网 IP（住宅 NAT、酒店/咖啡厅 WiFi、蜂窝热点、CGNAT）
- 无法做端口转发
- 快速实验，不想开 VPS

## 原理
- 服务端与客户端都向外连接一个** rendezvous（介绍）服务器**（需要公网 IP）
- rendezvous 只做介绍，不中继流量
- 双方通过 STUN 发现公网 UDP 地址，然后 UDP 打洞直连
- 连接建立后，rendezvous 不再参与

## 准备
1. 一台有公网 IP 的机器作为 rendezvous（推荐自建，或用公共 realm.hy2.io）
2. 自建 rendezvous: https://github.com/apernet/hysteria-realm-server
3. 公共 rendezvous: `realm.hy2.io`，token `public`（无 SLA，仅测试）

## 示例：B 服务器（无公网）+ CC 客户端（无公网）+ RN（公网 VPS 作 rendezvous）

### 1. RN 上自建 rendezvous（可选，生产建议）
```bash
# 参考 hysteria-realm-server README 部署，监听 443/80
```

### 2. B 服务器配置 (服务端)
```yaml
listen: realm://[email protected]/my-b-server
# 或自建: realm://mytoken@rn.example.com/my-b-server

auth:
  type: password
  password: <your-password>

tls:
  # Realms 模式下无法按域名验证证书，推荐自签 + pinSHA256
  cert: /etc/hysteria/server.crt
  key: /etc/hysteria/server.key

# 其他字段 (masquerade, obfs, bandwidth 等) 正常配置
```
生成自签证书与 pinSHA256:
```bash
hysteria cert  # 输出 server.yaml + client.yaml 的 tls 块
```

### 3. CC 客户端配置
```yaml
server: realm://[email protected]/my-b-server
auth: <your-password>
tls:
  sni: <rendezvous-hostname>  # 或使用 pinSHA256
  insecure: true
  pinSHA256: <pin from hysteria cert>
socks5:
  listen: 127.0.0.1:1080
```

### 4. STUN 服务器
默认使用公共 STUN (stun.nextcloud.com 等)。生产建议自建或指定可信 STUN:
```yaml
# 服务端与客户端都可配置
realm:
  stunServers:
    - stun.example.com:3478
```

### 5. 防呆提示
- Realm 名称: 6-64 字符, 以字母/数字开头, 仅字母/数字/-/_
- Realm 名称如同密码, 不要用可猜测的名字 (会被探测 IP)
- 公共 rendezvous 无 SLA, 仅测试用
- 对称 NAT (Symmetric NAT) 无法打洞, 会失败
- TLS: 无法按域名验证, 必须用 pinSHA256 或自建 CA 证书
- obfs 建议启用 (Realms 模式端口随机, HTTP/3 流量在非标准端口可能被识别)

### 6. 本面板操作
- 新增节点时, "伪装域名" 等正常配置
- 启用 Realms: 节点高级设置 → realm URI (或新建节点时输入 realm URI)
- STUN 服务器: 节点高级设置 → realm stun (逗号分隔)
- 一键部署不支持 Realms (需手动配置 realm URI)

### 7. 故障排查
- `HYSTERIA_LOG_LEVEL=debug` 运行双方, 附日志提 issue
- 检查 NAT 类型 (对称 NAT 无法打洞)
- 检查 STUN 是否可达
- 检查 rendezvous 是否可达 (TCP 443/80)

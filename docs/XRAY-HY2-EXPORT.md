# xray 导出 HY2 节点的实测契约（谁生效、谁被静默丢弃、谁会让实例起不来）

> 上一轮的错误结论：把 xray 判成"不支持 HY2"，依据是 `run -test` 报 `unknown config id: hysteria2`。
> **那个结论是把协议名写成了 `hysteria2` 得出的假结论。** Xray 侧协议名就是
> `protocol: "hysteria"`（`version: 2` 即 HY2），传输是 `streamSettings.method/network = "hysteria"`。
> 改名之后 **client-b 真机 xray 26.3.27 一次连通、拿到 204**。
>
> 本文的每一条都是 client-b（`192.0.2.20`，aarch64）上**真 xray 客户端 → server-a 生产 HY2 节点**跑出来的，
> 不是照抄文档；文档与旧注释在这一块有多处对不上（下面用 ❌ 标出）。
> 证据目录：`/tmp/xray-hy2/`（每次运行的 `run.log` / `test.log` 都在其中）。

## 1. 环境

| 角色 | 机器 | 组件 | 版本 |
|---|---|---|---|
| 服务端 | server-a `198.51.100.10` | hysteria（`--config /etc/hysteria/rnhy2-1.yaml`，pid 3422112） | v2.12.3 |
| 客户端 | client-b `192.0.2.20`（armbian aarch64） | **xray**（`/opt/xray-browser-dialer/bin/xray`，只读调用） | `26.3.27` d2758a0 (go1.26.1) |
| 回显 | `http://cp.cloudflare.com/generate_204` / `https://www.cloudflare.com/cdn-cgi/trace` | — | — |

节点 `rnhy2-1` 的真实形态（决定了导出必须带哪些字段）：

| 项 | 值 |
|---|---|
| listen | `:59860-59875`（**端口跳跃**，nft 把 59861-59875 redirect 到 59860） |
| tls | Let's Encrypt 证书，SAN = `example.com` |
| auth | `password`（`auth.type: password`） |
| **obfs** | `salamander`（**开了混淆就必须客户端也跟着开**） |
| **ech** | `keyPath: /etc/hysteria/ech-rnhy2-1.pem`（public_name = `www.microsoft.com`） |
| bandwidth | **无**（所以实测走 BBR：日志 `congestion bbr`） |

## 2. 导出契约（逐条，标出实测生效）

`hy2-cli server node export --format xray` 生成**整份**客户端配置（xray 没有"片段"形态），
`outbounds[0]` 就是本节点：

```json
{
  "outbounds": [{
    "tag": "hy2-rnhy2-1",
    "protocol": "hysteria",
    "settings": { "version": 2, "address": "198.51.100.10", "port": 59860 },
    "streamSettings": {
      "network": "hysteria",
      "method": "hysteria",
      "security": "tls",
      "tlsSettings": {
        "serverName": "example.com",
        "alpn": ["h3"],
        "echConfigList": "AET+…",
        "pinnedPeerCertSha256": "<叶子证书 DER 的 sha256 hex，仅自签/未知签发者时下发>"
      },
      "hysteriaSettings": { "version": 2, "auth": "<password>" },
      "finalmask": {
        "quicParams": {
          "brutalUp": "50mbps",
          "brutalDown": "100mbps",
          "udpHop": { "ports": "59860-59875", "interval": 30 }
        },
        "udp": [ { "type": "salamander", "settings": { "password": "<obfs 密码>" } } ]
      }
    }
  }]
}
```

| # | 字段 | 取值 | 实测结论 |
|---|---|---|---|
| 1 | `protocol` | `"hysteria"` | ✅ **必须**是 `hysteria`。写 `hysteria2` → `unknown config id: hysteria2`（上一轮的假结论来源） |
| 2 | `settings.version` | `2` | ✅ 只认 2；其它值构建期直接失败 |
| 3 | `settings.address/port` | 节点地址 / `first_port` | ✅ 端口跳跃时这里填**起始端口** |
| 4 | `streamSettings.network` | `"hysteria"` | ✅ **26.3.27 上真正生效的是这个**。日志 `dialing to udp:…:59860` |
| 5 | `streamSettings.method` | `"hysteria"` | ⚠️ 双写保险：**26.3.27 只写 method 会退回 TCP**（`dialing to tcp:…` → `connection refused`，因为服务端是 UDP 端口）；新版（main）反过来只认 method。两个都写 = 26.3.27 上与只写 network 等价、无副作用 |
| 6 | `streamSettings.security` | `"tls"` | ✅ HY2 自带 QUIC-TLS，但 streamSettings 仍要声明 security=tls 才会读 tlsSettings |
| 7 | `tlsSettings.serverName` | 证书 SAN | ✅ 必须等于证书 SAN（≠ masquerade 域名），否则服务端 TLS 校验 CRYPTO_ERROR 0x150 |
| 8 | `tlsSettings.alpn` | `["h3"]` | ✅ QUIC 的 ALPN |
| 9 | `tlsSettings.allowInsecure` | ❌ **不发** | 内核已移除：`The feature "allowInsecure" has been removed and migrated to "pinnedPeerCertSha256"` |
| 10 | `tlsSettings.pinnedPeerCertSha256` | 叶子证书 DER 的 sha256 **hex 字符串** | ✅ 实测钉真证书哈希 → 204。⚠️ 类型是 **string**：喂数组 → `cannot unmarshal array … of type string`。另：**没有** `pinnedPeerCertificateChainSha256` 这个键（26.3.27 二进制里不存在该名） |
| 11 | `tlsSettings.echConfigList` | std base64 的 ECHConfigList（ech pem 里 `ECH CONFIGS` 块那串） | ✅ **xray 支持 ECH 且真的会用**：填 `"AAAA"` → 握手 `CRYPTO_ERROR 0x150 (local): tls: malformed ECHConfigList`；填真值 → 204 |
| 12 | `streamSettings.hysteriaSettings.version` | `2` | ✅ |
| 13 | `streamSettings.hysteriaSettings.auth` | 节点 auth.password | ✅ **auth 只认这里**。只写 `settings.auth` → 握手 `auth failed`（实测 G 变体）。⚠️ 两种 auth 位置只差一处，症状却是"能握手但一直失败" |
| 14 | `finalmask.quicParams.brutalUp` / `brutalDown` | **带单位的字符串**（`"50mbps"`） | ✅ 真正生效的带宽字段。裸数字 `"50"` = 50 字节/秒 → **整份配置拒收** `BrutalUp must be at least 65536 bytes per second`；`"bogus"` → `strconv.ParseFloat: parsing "": invalid syntax`。会报错 ⇒ 键确实被读 |
| 15 | `hysteriaSettings.up/down` | ❌ **不发** | 26.3.27 只打一行 warning 就丢掉：`congestion & up & down & udphop move to finalmask/quicParams`，而 `run -test` **照样 rc=0** —— **`-test` 通过不能证明带宽被采纳**（本仓库吃过这个亏） |
| 16 | `finalmask.quicParams.udpHop.ports` | `"59860-59875"` | ✅ 端口跳跃。实测日志依次 `dialing to udp:…:59865` / `:59860` / `:59873`（每次换端口） |
| 17 | `finalmask.quicParams.udpHop.interval` | **数字秒**，`30`（≥5） | ✅/⚠️ 两个坑：写 `1` → 构建期 `Interval must be at least 5`；**漏写不报错**，但客户端一拨号就 `panic: non-positive interval for NewTicker`（`hysteria/udphop.conn.go:125 hopLoop`）——**整个 xray 实例起不来，而 `-test` 依然 rc=0** |
| 18 | `finalmask.udp[]` 里的 `{"type":"udphop"}` | ❌ **不发** | 26.3.27 **没有**这个 mask：整份配置拒收 `failed to build mask with type udphop > unknown config id: udphop`（同一个 `unknown config id` 句式，但这次是真的没有）。新版文档只写这种形态 —— 所以这里选"老版本真生效、新版本最坏退化成不跳端口"的 `quicParams` 形态 |
| 19 | `finalmask.udp[]` 里的 `{"type":"salamander",…}` | `[{"type":"salamander","settings":{"password":…}}]` | ✅ 节点开了 salamander 就**必须**带（不带 = 握手失败）。字段名全小写 `finalmask`：写 `finalMask` 不报错也不生效（静默失效） |
| 20 | `settings.auth` | ❌ 不单独发 | 见 #13 |
| 21 | `congestion` | 不发（留空 = brutal 家族，服务端没广播带宽时自动退回 BBR） | ✅ 实测节点无带宽 → 日志 `congestion bbr` |

**版本要求**：`xray ≥ 26.3.27`（本文实测版本）。`finalmask` / `hysteria` 传输 / `pinnedPeerCertSha256`
都是 26.x 的东西；更老的版本连 `hysteria` 协议都没有。

## 3. client-b 真机实测输出（本轮最重要的证据）

配置 = `hy2-cli server node export --name rnhy2-1 --format xray --reveal` 的输出，
**只把两个本地入站端口改成 18460/18461**（1080/8080 被 client-b 上常驻的 xray-client 占用，
不能抢它的端口），其余字段一字未改。

```
### xray: Xray 26.3.27 (Xray, Penetrates Everything.) d2758a0 (go1.26.1 linux/arm64)
### xray run -test:
Configuration OK.
xray_pid=3064950                      # 精确 PID，结束时按它 kill
warmup#1 http_code=000
warmup#2 http_code=000
warmup#3 http_code=204
request#1 http_code=204 exit_ip=198.51.100.10 loc=US
request#2 http_code=204 exit_ip=198.51.100.10 loc=US
request#3 http_code=204 exit_ip=198.51.100.10 loc=US
--- 运行日志关键行 ---
[Debug] transport/internet: dialing to udp:198.51.100.10:59865      # 跳跃端口（第一次握手超时）
… failed to process outbound traffic > proxy/hysteria: … RoundTrip err > timeout: no recent network activity
[Debug] transport/internet: dialing to udp:198.51.100.10:59860      # 又换一个跳跃端口
… RoundTrip err > timeout: no recent network activity
[Debug] transport/internet: dialing to udp:198.51.100.10:59873
[Debug] transport/internet/hysteria: congestion bbr                  # 节点无带宽 → BBR
[Info] proxy/hysteria: tunneling request to tcp:cp.cloudflare.com:80 via TCP:198.51.100.10:59860
panic_count=0
cleanup: killed exact pid 3064950 (alive=no)
```

* **204 + 出口 IP `198.51.100.10`（US）**：client-b 本机直连出口是 `198.51.100.20`，
  出口 IP 变成 server-a 的地址 ⇒ 流量确实从 server-a 出去。
* 三次连测都是 204（QUIC 连接建立后同一条连接复用）。
* `panic_count=0`，清理按**精确 PID**（没有 `pkill`、没碰 client-b 上既有的 `xray-client.service`）。

### 3.1 关于开头那两个 `000`

client-b → server-a 的**首次** QUIC 握手经常 10s 超时（`timeout: no recent network activity`），重试即通；
这条与配置无关，已用对照实验确认：

| 变体 | 首请求 | 后续 |
|---|---|---|
| `A_full`（network+method，无跳跃无 ECH，手写） | 28s 后通 | 正常 |
| `B_netonly`（只写 network） | 1s 通 | 正常 |
| `Q3_sal_only`（只留 salamander） | 1s 通 | 正常 |
| `Z2`（hy2-cli 导出 + 跳跃） | 第 3 次通 | 6/6 连测 5 次成功 |
| `Z3`（同配置**去掉**跳跃） | 第 1 次 000 | 同样 5 次成功 |

⇒ 跳跃开/关都出现"首握超时、重试即通"，所以判为 client-b 家宽侧 UDP 首包/回程的环境抖动，
**不是导出字段的问题**。生产上表现为"第一次连慢一下"，不影响可用性。

## 4. 否定实验（证明字段真的被读，而不是被静默丢弃）

| 变体 | 改动 | 结果 | 说明 |
|---|---|---|---|
| `C_methodonly` | 只写 `method`，不写 `network` | `dialing to tcp:…:59860` → `connection refused` | 26.3.27 认 network |
| `G_auth_in_settings` | auth 只放 `settings.auth` | 三次 `RoundTrip err`，最后一次 `auth failed` | auth 只认 hysteriaSettings |
| `L_bare_number` | `brutalUp: "50"` | `BrutalUp must be at least 65536 bytes per second` | 带宽键被读 |
| `M_bogus` | `brutalUp: "bogus"` | `strconv.ParseFloat: parsing "": invalid syntax` | 同上 |
| `P1/P2` | `udpHop.intervalMin/intervalMax`（数字/字符串） | `-test` OK，**运行即 panic** | 这两个键名在客户端 udphop 上不存在 |
| `P3` | `udpHop.interval: 30` | 换端口 + 204 | 正确形态 |
| `R1` | `udpHop.interval: 1` | `Interval must be at least 5` | 秒、下限 5 |
| `R2` | `udpHop.interval: 0` | `-test` OK → 运行 panic | 0 不报错但会炸 |
| `R3` | `pinnedPeerCertSha256: [hex]` | `cannot unmarshal array … of type string` | 是字符串 |
| `R4` | `pinnedPeerCertSha256: "<hex>"` | 204 | 钉扎生效 |
| `E1` | `echConfigList` = 真值 | 204 | ECH 生效 |
| `E2` | `echConfigList: "AAAA"` | `CRYPTO_ERROR 0x150 (local): tls: malformed ECHConfigList` | ECH 键被读 |
| `Q1/Q2` | `finalmask.udp` 里加 `{"type":"udphop"}` | `unknown config id: udphop`（整份拒收） | 26.3.27 没有这个 mask |

## 5. ECH 结论

| 客户端 | ECH 字段 | 结论 |
|---|---|---|
| hysteria 原生 v2.12.3 | `tls.ech`（base64） | ✅ |
| mihomo 1.19.32 | `ech-opts.config`（base64） | ✅ |
| sing-box 1.14.7 | `tls.ech.config`（**必须 PEM**） | ✅ |
| **xray 26.3.27** | **`tlsSettings.echConfigList`（std base64）** | ✅ **支持**（旧结论"xray 不支持"是错的；负向实验见上表 E2） |

ECH 仍然**不是访问控制**：不带 ECH 的 xray 客户端（变体 `A_full`/`B_netonly`）也能连上、也拿到 204，
只是 SNI 明文。xray 侧 SNI 是否真被隐藏没有做抓包验证（见"未验证项"）。

## 6. 未验证 / 已知边界

1. **带宽真的生效没有**：节点 `rnhy2-1` 的 yaml 没有 `bandwidth:`，服务端不广播 → 客户端即使
   配了 `brutalUp/brutalDown` 也只走 BBR（日志 `congestion bbr`）。本轮只证明了"字段被读 +
   不合法值会被拒"，**没有**证明"配了 50Mbps 就真有 50Mbps"（要一台配了 bandwidth 的服务端）。
2. **xray 26.11.9 及更新版本未实测**：`udpHop` 在新版文档里只出现在 `finalmask.udp[]` 的
   `udphop` mask 上；26.3.27 拒绝那形态，所以这里只能发 `quicParams` 形态。新版本上最坏的
   退化是"不跳端口但连得上"（不是起不来）。要钉死得再找一台 ≥26.11.9 的机器复测。
3. **ECH 是否真的隐藏了 SNI**：只验证了"带着 ECH 能连"和"假 ECH 会报 malformed"，没有抓包
   对比 ClientHello 的 SNI 明文。
4. **服务端侧的 IP / 域名**：文档里的真实 IP/域名只出现在本文件与实验记录里（仓库里其它文档
   一律占位符）；本文件是为了让"实测可复现"而保留的，若要发布请先替换。

## 7. 复现步骤（只读，不上服务）

```bash
# 1) 在 client-b 上准备一份临时目录（不写系统任何地方）
mkdir -p /tmp/xray-test && cd /tmp/xray-test

# 2) 把 hy2-cli 导出的配置落盘（把本地入站端口改成不冲突的）
hy2-panel-b.sh --json server node export --name rnhy2-1 --format xray --reveal \
  | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["formats"]["xray"]["config"])' \
  > cfg.json

# 3) 先静态校验（注意：通过 ≠ 字段生效）
/opt/xray-browser-dialer/bin/xray run -test -c cfg.json

# 4) 真连（前台跑；结束时按 PID kill，不要 pkill）
/opt/xray-browser-dialer/bin/xray run -c cfg.json & PID=$!
curl -s -o /dev/null -w '%{http_code}\n' --max-time 20 \
  -x socks5h://127.0.0.1:1080 http://cp.cloudflare.com/generate_204     # 期望 204
curl -s --max-time 20 -x socks5h://127.0.0.1:1080 https://www.cloudflare.com/cdn-cgi/trace | grep '^ip='
kill -TERM "$PID"
```

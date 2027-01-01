# ECH 闸门的实测依据：谁支持 HY2+ECH，谁不支持

> 结论先行：**节点开 ECH 不是访问控制**。不带 ECH 的客户端（hysteria 原生 / mihomo / sing-box / xray 都测了）
> 照样能连上，只是 SNI 变成明文；而 **hysteria / mihomo / sing-box / xray 四家都能真的用上 ECH**，
> 所以 `server node export` 的 ECH 闸门对四家都给配置（带各自的 ech 字段）。
>
> ⚠️ 本文件 2026-12-06 更正过一条**错的结论**：早前把 xray 判成"不支持 HY2、恒 supported:false"，
> 那其实是把协议名写成 `hysteria2` 得出的假结论。Xray 侧协议名是 `hysteria`，
> 详见 `docs/XRAY-HY2-EXPORT.md`（client-b 真机 xray 26.3.27 → 204，含 ECH 的负向实验）。

## 1. 环境（全部真机，非模拟）

| 角色 | 机器 | 组件 | 版本 |
|---|---|---|---|
| 服务端 | server-a `198.51.100.10` | hysteria（服务端） | `v2.12.3`（Go 1.26.8，linux/amd64，commit e1366b1） |
| 客户端 A | server-a 本机回环（同一用户态，排除网络抖动） | hysteria | `v2.12.3` |
| 客户端 B | server-a 本机回环 | mihomo | `v1.19.32`（linux/amd64） |
| 客户端 C | server-a 本机回环 | sing-box | `1.14.7`（linux/amd64） |
| 客户端 D | client-b `192.0.2.20`（用户点名要的真机） | mihomo | `v1.19.32`（linux/arm64） |
| 客户端 E | client-b | sing-box | `1.14.7`（linux/arm64） |
| 客户端 F | client-b（同上） | **xray** | `26.3.27`（d2758a0，go1.26.1 linux/arm64） |

测试节点（都是生产机 server-a 上真实存在的）：

| 节点 | 端口 | obfs | ECH | 证书 | 用途 |
|---|---|---|---|---|---|
| `hnode2113` | 17528 | salamander | **开**（public_name=`bing.com`） | 公共 CA（`example.com`） | ECH 组 |
| `rnhy2-1` | **59860-59875**（跳跃） | salamander | **开**（public_name=`www.microsoft.com`） | 公共 CA | 导出+跳跃验证 |
| `rnhy2no` | 59880-59895（跳跃） | 无 | **关** | 公共 CA | 对照组 |

## 2. 服务端到底会不会"只认 ECH 客户端"？不会

server-a 本机回环（排除网络因素），服务端 `hnode2113`（ECH 开）：

| 客户端配置 | 结果 | 证据 |
|---|---|---|
| hysteria 原生，**完全不配 `tls.ech`** | ✅ `http=204`，日志 `connected to server {"ech": false}` | 服务端对未协商 ECH 的握手走明文 SNI 分支，连接正常建立 |
| hysteria 原生，配 `tls.ech` = 本节点 ECH CONFIGS base64 | ✅ `http=204` | 同上 |
| hysteria 原生，配**别的** ECH CONFIGS（错密钥） | ❌ `FATAL failed to initialize client: connect error: CRYPTO_ERROR 0x150 (remote): tls: internal error` | 服务端**确实在解 ECH**，解不开才 0x150 |
| mihomo，不配 `ech-opts` | ✅ `http=204` | — |
| mihomo，`ech-opts.config` = 正确 base64 | ✅ `http=204` | — |
| mihomo，`ech-opts.config` = 错误 base64 | ❌ `502 … CRYPTO_ERROR 0x150 (remote): tls: internal error` | **说明 mihomo 真的把 ECH 发出去了**（忽略该字段的话会 204） |
| sing-box，不配 `tls.ech` | ✅ `http=204` | — |
| sing-box，`tls.ech.config` = 正确 **PEM** | ✅ `http=204` | — |
| sing-box，`tls.ech.config` = 错误 PEM | ❌ `502 … CRYPTO_ERROR 0x150 (remote): tls: internal error` | 同上，真的用了 ECH |
| sing-box，`tls.ech.config` = 纯 base64（非 PEM） | ❌ `FATAL create service: initialize outbound[0]: invalid ECH configs pem` | **sing-box 只吃 PEM**，导出必须给 PEM |

对照：`rnhy2no`（ECH 关）三家全部 `http=204`，无异常。

差分测试是这里的关键手法：**"错的 ECH 配置必须失败"** 才能证明客户端真的把 ECH 带上了；
只看"对的配置能连"分不清"用了 ECH"和"忽略 ECH 照样连"。

## 3. 用 `server node export` 导出的配置，真客户端能连（server-a 回环）

节点 `rnhy2-1`（ECH 开 + 端口跳跃 59860-59875）导出的片段，包装成完整配置后直接跑：

| 导出格式 | 客户端 | 结果 |
|---|---|---|
| `hysteria`（原生 yaml，含 `tls.ech` base64 + `transport.udp.hopInterval` + `server: IP:59860-59875`） | hysteria v2.12.3 | ✅ `http=204`；`connected to server {"addr":"198.51.100.10:59860-59875","ech": false}` |
| `mihomo`（`proxies:` 片段：`ports: 59860-59875` + `hop-interval: 10` + `ech-opts`） | mihomo v1.19.32 | ✅ `http=204` |
| `sing-box`（`outbounds` 片段：`server_ports:["59860:59875"]` + `hop_interval:30` + `tls.ech` PEM） | sing-box 1.14.7 | ✅ `http=204`（`sing-box check` 也过） |

踩到的两个坑（已写进导出实现）：

1. **sing-box 的 `server_ports` 必须用冒号**：`["59860-59875"]` → `FATAL initialize outbound[0]: bad port range: 59860-59875`；
   `["59860:59875"]` 才对。并且**要同时给 `hop_interval`**：只给 `server_ports` 不带 `hop_interval` 时实测连接超时（`context deadline exceeded`），
   加上 `hop_interval: 30` 后稳定 204。
2. **sing-box 的 `tls.ech.config` 只接受 PEM**（`-----BEGIN ECH CONFIGS-----`），给 base64 会 `invalid ECH configs pem`；
   而 hysteria 的 `tls.ech` 反过来**只接受 base64 字符串**（给 map 会 `expected type 'string'`，给文件路径则静默不生效）。
   两家的格式要求相反，导出层必须分开处理——这就是 `formats.sing-box.ech.value` 与 `formats.hysteria.ech.value` 不同的原因。

## 4. client-b 真机验证（用户点名要的那台）

client-b 是家用宽带（中国移动 IPv4 `198.51.100.20`、IPv6 2001:db8::10）后的 armbian 盒子，到 server-a 的 RTT ≈ 215 ms。

**先量了这条链路的 UDP 往返质量**（这点很重要，否则会把网络问题误判成客户端问题）：

```
# client-b → server-a:41000 简单 UDP echo，发 10 个等回包
ok= 1 /10        # 只有 1 个往返成功
```

- **去程**没问题：`tcpdump` 在 server-a 上按大小统计，client-b 发的 100/500/900/1100/1200/1400 字节 UDP 全部到齐（各 20/20）；
- **回程/往返**极不稳定（≈10%），所以任何 QUIC 握手都可能超时 —— 与客户端配置无关。

在这个前提下用**导出的配置片段**在 client-b 上跑：

| 场景 | 结果（含重试） | 说明 |
|---|---|---|
| mihomo v1.19.32（arm64）+ 导出片段，节点 `rnhy2-1`（ECH 开 + 跳跃） | ✅ **第 1 次就 204** | 证明导出片段在真机可用 |
| mihomo + 导出片段，节点 `rnhy2no`（ECH 关 + 跳跃 59880-59895） | ✅ 第 5 次 204（前 4 次 502 `context deadline exceeded`） | 只放行了首端口 59880，跳跃到未放行端口就失败；这是**防火墙/云安全组**问题，不是配置问题 |
| sing-box 1.14.7（arm64）+ 导出片段，两个节点 | ❌ 6/6 `http=000`，日志只有 `context deadline exceeded` | 受上面 ≈10% 往返成功率影响；同一份配置在 server-a 回环 204、`check` 通过 |
| xray 26.3.27（协议名 `hysteria`） | ✅ 第 3 次 204（前两次 `timeout: no recent network activity`，链路往返 ≈10% 的已知抖动，见本节开头） | 详见 `docs/XRAY-HY2-EXPORT.md`；**旧的"unknown config id: hysteria2"是因为协议名写错** |

> client-b 上的 q=000 不能当作"配置错"的证据：同一份 sing-box 配置在 server-a 回环 204。
> 结论以"server-a 回环（确定性）+ client-b 上 mihomo 真连成功 + 链路往返质量实测"三条一起看。

## 5. ECH 闸门的最终语义（导出的实现口径）

| 客户端 | 能否携带 tls.ech | 节点 ECH 开时 | 导出里怎么体现 |
|---|---|---|---|
| hysteria | ✅ `tls.ech: <base64>` | 给配置 | `formats.hysteria.ech = {supported:true, field:"tls.ech", value:<base64>}` |
| mihomo | ✅ `ech-opts: {enable:true, config:<base64>}` | 给配置 | `formats.mihomo.ech = {field:"ech-opts.config"}` |
| sing-box | ✅ `tls.ech: {enabled:true, config:<PEM>}` | 给配置 | `formats["sing-box"].ech = {field:"tls.ech.config", value:<PEM>}` |
| xray | ✅ `tlsSettings.echConfigList: <base64>` | 给配置 | `formats.xray.ech = {field:"tlsSettings.echConfigList", value:<base64>}` |

`data.tls.ech.gate` 里同时给出：

- `policy`：闸门**只对"能不能带走 tls.ech"生效，不是访问控制**（含实测说明）；
- `clients`：每个客户端的 `supported` + 字段名；
- `unsupported_reason`：给"不支持 ECH 的客户端格式"用的统一理由文案
  （当前四家都支持，没有这种格式，保留给未来的客户端格式）。

> xray 的 ECH 也是**差分实验**证明的：`echConfigList: "AAAA"` → 握手
> `CRYPTO_ERROR 0x150 (local): tls: malformed ECHConfigList`（内核真的解析了它），
> 填真值 → 204。**只跑 `xray run -test` 不算证据**——未知/搬家的字段在 26.x 上
> 常常照样 `Configuration OK`（带宽 `hysteriaSettings.up/down` 就是例子）。

## 6. 复现命令

```bash
# 1) 导出（在服务端机器上；--reveal 才会给完整凭据）
bash hy2-panel-b.sh server node export --name rnhy2-1 --host 198.51.100.10 --reveal --format all --json
# 2) 把 formats.hysteria.config / formats.mihomo.config / formats["sing-box"].config 各存一份
# 3) 原生：hysteria client -c client.yaml   → 日志应有 "connected to server"
# 4) mihomo: 片段前面加 mixed-port/allow-lan/mode，后面加 rules: [- MATCH,<name>]
#    mihomo -d <dir> -f <cfg>；curl -x http://127.0.0.1:<port> http://www.gstatic.com/generate_204
# 5) sing-box: 把 outbounds 片段包成 {"inbounds":[{"type":"mixed",...}],"outbounds":[...],"route":{"final":...}}
#    sing-box check -c cfg.json && sing-box run -c cfg.json
# 6) xray: formats.xray.config 已经是**整份**配置，直接
#    xray run -test -c cfg.json && xray run -c cfg.json（注意 -test 通过不代表字段生效）
```

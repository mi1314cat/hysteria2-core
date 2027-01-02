#!/usr/bin/env bash
# 回归 (陈平 2027-01-02 实测): IPv6 节点导出 Mihomo 配置整批被内核拒绝 +
# M 分享链接 http://-:9443 + gecko obfs 导出丢失 + 两节点密码相同。
# 根因: mihomo server 写 [v6] 带括号 → YAML 解析成列表; share public_base
# 正则跨行抓到 "-"; CLI 导出只认 salamander 把 gecko 丢了。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hy2-v6.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '[ OK ] %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '[FAIL] %s\n' "$*"; }

mkdir -p "$TMP/etc/hysteria" "$TMP/install"
openssl req -x509 -nodes -newkey rsa:2048 -keyout "$TMP/k.key" -out "$TMP/c.crt" \
  -subj "/CN=example.com" -addext "subjectAltName=DNS:example.com" -days 365 >/dev/null 2>&1
cat > "$TMP/etc/hysteria/mnode.yaml" <<EOF
listen: :18914
tls:
  cert: $TMP/c.crt
  key: $TMP/k.key
auth:
  type: password
  password: testpass123
obfs:
  type: gecko
  gecko:
    password: obfspass456
masquerade:
  type: proxy
  proxy:
    url: https://example.com
EOF

HY2_ROOT="$TMP" HY2_SKIP_FLAG=1 bash "$REPO/hy2-panel-b.sh" --json \
  server node export --name mnode --format all --host 2001:db8::1 --reveal \
  > "$TMP/out.json" 2>"$TMP/err"
[[ $? -eq 0 ]] && ok "IPv6 节点导出成功" || bad "IPv6 节点导出成功"

HY2_ROOT="$TMP" SHARE_ENV_FILE="$TMP/no-share-env" python3 - "$TMP/out.json" "$REPO" <<'PY' && ok "mihomo server 裸 IPv6 + gecko obfs 齐全" || bad "mihomo server 裸 IPv6 + gecko obfs 齐全"
import json, sys, yaml
d = json.load(open(sys.argv[1]))
fmts = d["data"]["formats"]
cfg = fmts["mihomo"]["config"]
assert "server: [2001" not in cfg, cfg
p = yaml.safe_load(cfg)["proxies"][0]
assert p["server"] == "2001:db8::1", repr(p["server"])
assert p["obfs"] == "gecko" and p["obfs-password"] == "obfspass456", p
uri = fmts["share_url"]["share_url"]
assert "@[2001:db8::1]:18914" in uri and "obfs=gecko" in uri, uri
hy = fmts["hysteria"]["config"]
assert "type: gecko" in hy and "gecko:" in hy, hy
# 分享内容 roundtrip 后 public_base 必须带真地址, 不能是 http://-:9443
sys.path.insert(0, sys.argv[2] + "/src")
import share_client as s
frag = yaml.safe_load(cfg)
dumped = yaml.safe_dump({"proxies": frag["proxies"],
    "proxy-groups": [{"name": "x", "type": "select", "proxies": ["mnode"]}]},
    allow_unicode=True, sort_keys=False)
base, src = s.public_base({}, {}, dumped)
assert base == "http://[2001:db8::1]:9443", (base, src)
# 旧坏内容 (server 列表) 也不能再拼出 http://-
bad_content = "proxies:\n- name: mnode\n  server:\n  - 2001:db8::1\n"
base2, _ = s.public_base({}, {}, bad_content)
assert "-:9443" not in base2, base2
PY

# 两节点密码不相同: 生成器避开已有节点密码与当前全局密码
sed '/^main "\$@"$/d' "$REPO/hy2-panel-b.sh" > "$TMP/panel-fns.sh"
# shellcheck disable=SC1091
source "$TMP/panel-fns.sh"
HY2_ETC="$TMP/etc/hysteria"
AUTH_PASSWORD="testpass123"; OBFS_PASSWORD="obfspass456"
p1=$(hy2_gen_unique_password); p2=$(hy2_gen_unique_password)
[[ -n "$p1" && -n "$p2" && "$p1" != "$p2" ]] && ok "连续生成两密码不相同" || bad "连续生成两密码不相同"
[[ "$p1" != "testpass123" && "$p1" != "obfspass456" ]] && ok "新密码避开已有节点密码" || bad "新密码避开已有节点密码"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]

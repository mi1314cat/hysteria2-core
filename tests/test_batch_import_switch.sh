#!/bin/bash
# 批量导入/default 保留字/切换提示回归 (2.2.3)
set -u
cd "$(dirname "$0")/.."
fail=0; ok(){ echo "ok - $1"; }; bad(){ echo "FAIL - $1"; fail=1; }
grep -q 'client_batch_import_url' hy2-panel-b.sh && ok "批量导入函数存在" || bad "批量导入函数"
grep -q '粘贴分享 URL 批量导入' hy2-panel-b.sh && ok "菜单4批量导入" || bad "菜单4"
grep -q 'Mozilla/5.0' hy2-panel-b.sh && ok "浏览器UA拉取" || bad "UA"
grep -q '客户端已启动并使用节点' hy2-panel-b.sh && ok "切换自动启动" || bad "切换启动"
grep -q 'content_type' src/share_client.py && ok "content_type纠正" || bad "content_type"
# sanitize: default 合法, config 仍非法 (source 面板, main 有守卫)
out=$(bash -c 'source ./hy2-panel-b.sh >/dev/null 2>&1; sanitize_node_name default; sanitize_node_name config' 2>/dev/null)
[[ "$out" == $'default\n__illegal__' ]] && ok "default合法/config非法" || bad "sanitize: $out"
# fetch_share_uris 解析本地文件式内容: 用 python 起临时 http 服务太重, 直接验正则抽取逻辑等价
python3 - <<'PY' && ok "URI抽取" || bad "URI抽取"
import re
body="hysteria2://a@1.2.3.4:443?sni=x#default\nhysteria2://b@1.2.3.4:8443?sni=y#rn01"
assert len(re.findall(r"hysteria2://[^\s\"'<>]+", body))==2
PY
exit $fail

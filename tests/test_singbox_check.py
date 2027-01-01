#!/usr/bin/env python3
"""真 sing-box check 门禁 (2.3.17 P0): feeder 配置必须能被真 sing-box
`check` 接受。2.3.16 给 direct 出站写了不存在的 network_strategy 字段,
sing-box 1.14.12 check 失败、feeder 起不来, 而假 provider 断言测不出。

有 sing-box 二进制才跑 (HY2_WARP_SINGBOX_BIN > PATH sing-box/sing-box-client
> catmi 布局候选, 与生产探测同一口径 warp.singbox_binary); 无二进制
skipTest 明说跳过, 不假装验过。RN/CC 真机有二进制时本门禁真跑。
"""
import json, pathlib, subprocess, sys, tempfile, unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "src"))
import warp

# 占位 WireGuard 密钥 (32 字节全零 base64), 只为过 check 的格式校验
_DUMMY_KEY = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="


def check_provider(kind, **kw):
    """字段齐全的假片段: 形态对齐 warp-core 真片段, 值全占位。"""
    if kind == "sb_outbound":
        return {"fragment": {"endpoints": [
            {"type": "wireguard", "tag": "warp", "mtu": 1280,
             "address": ["172.16.0.2/32"], "private_key": _DUMMY_KEY,
             "peers": [{"address": "198.51.100.10", "port": 51820,
                        "public_key": _DUMMY_KEY,
                        "allowed_ips": ["0.0.0.0/0"]}]}]},
            "notes": [], "requires": []}
    if kind == "sb_route":
        obs = []
        if kw.get("fail_mode") == "open":
            obs = [{"type": "selector", "tag": "warp-fallback",
                    "outbounds": ["warp", "warp-direct-v4"],
                    "default": "warp"},
                   # 故意带错字段模拟旧片段: build 必须摘掉, 否则
                   # 真 check 在这里就该红 (2.3.16 P0 回归)
                   {"type": "direct", "tag": "warp-direct-v4",
                    "network_strategy": "ipv4_only",
                    "inet6_bind_address": "::"}]
        return {"fragment": {"outbounds": obs, "route": {"rules": []}},
                "notes": [], "requires": []}
    if kind == "sb_dns":
        return {"fragment": {"dns": {"servers": [
            {"type": "local", "tag": "local"},
            {"type": "https", "tag": "warp-dns", "server": "1.1.1.1"}]}},
            "notes": [], "requires": []}
    if kind == "hy2_outbound":
        return {"fragment": {"outbounds": [
            {"name": "warp_feeder", "type": "socks5"}]},
            "notes": [], "requires": []}
    if kind == "hy2_route":
        return {"fragment": {"acl": {"inline": ["warp_feeder(all)"]}},
                "notes": [], "requires": []}
    raise AssertionError(kind)


class SingboxCheckTest(unittest.TestCase):
    def _check(self, fail_open):
        binary = warp.singbox_binary(warp.Env())
        if not binary:
            self.skipTest("无 sing-box 二进制 (HY2_WARP_SINGBOX_BIN/PATH/"
                          "catmi 布局均未找到), 真 check 跳过未验")
        data = warp.default_state()
        data["marked_nodes"] = ["default"]
        data["fail_open"] = fail_open
        cfg, _ = warp.build_feeder_config(data, check_provider)
        for ob in cfg["outbounds"]:
            self.assertNotIn("network_strategy", ob, ob)
        with tempfile.TemporaryDirectory() as td:
            p = pathlib.Path(td) / "feeder.json"
            p.write_text(json.dumps(cfg))
            ver = subprocess.run([binary, "version"], capture_output=True,
                                 text=True, timeout=30)
            r = subprocess.run([binary, "check", "-c", str(p)],
                               capture_output=True, text=True, timeout=30)
        self.assertEqual(
            r.returncode, 0,
            f"sing-box check 失败 fail_open={fail_open} "
            f"binary={binary} version={ver.stdout.strip()!r} "
            f"stderr={r.stderr.strip()!r}")

    def test_feeder_fail_open_passes_real_check(self):
        self._check(True)

    def test_feeder_fail_closed_passes_real_check(self):
        self._check(False)


if __name__ == "__main__":
    unittest.main(verbosity=2)

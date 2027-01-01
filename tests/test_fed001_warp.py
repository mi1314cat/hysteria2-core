#!/usr/bin/env python3
"""FED-20270101-HY2-001 回归 (warp.py): selector 直连警告/域名-only 不静默/
事件日志/IPv6 护栏/sing-box 探测路径。假 provider + mock, 不碰真机网络。"""
import io, json, pathlib, re, sys, tempfile, unittest
from contextlib import redirect_stdout
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "src"))
import warp


def fake_provider(kind, **kw):
    if kind == "sb_outbound":
        return {"fragment": {"endpoints": [
            {"type": "wireguard", "tag": "warp",
             "address": ["172.16.0.2/32"],
             "peers": [{"allowed_ips": ["0.0.0.0/0"]}]}]},
            "notes": [], "requires": []}
    if kind == "sb_route":
        obs = []
        if kw.get("fail_mode") == "open":
            # 故意不带 domain_resolver: 模拟 warp-core 片段漏护栏
            obs = [{"type": "selector", "tag": "warp-fallback",
                    "outbounds": ["warp", "warp-direct-v4"], "default": "warp"},
                   {"type": "direct", "tag": "warp-direct-v4"}]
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


class Fed001WarpTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = pathlib.Path(self.tmp.name)
        self.env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(root / "hy2"),
                             "HY2_ETC": str(root / "etc"),
                             "HY2_WARP_FEEDER_MODE": "off"})
        self.env.install.mkdir(parents=True)
        self.env.etc.mkdir(parents=True)
        (self.env.etc / "config.yaml").write_text("listen: :443\n")

    def tearDown(self):
        self.tmp.cleanup()

    def _status(self, marked, domains):
        data = warp.default_state()
        data["marked_nodes"] = marked
        data["domains"] = domains
        warp.save_state(self.env, data)
        with mock.patch.object(warp, "detect", return_value={
                "installed": True, "registered": True, "binary": "x",
                "version": "0.5.1", "home": "/tmp"}), \
             mock.patch.object(warp, "feeder_status",
                               return_value={"running": True}), \
             mock.patch.object(warp, "selector_status", return_value={
                 "now": "warp-direct-v4", "direct": True, "error": None}), \
             mock.patch.object(warp, "_trace_probe", side_effect=lambda e, p=None: {
                 "ip": "198.51.100.7", "warp": "on" if p else "off",
                 "loc": "JP", "colo": "NRT", "error": None,
                 "checked_at": "t"}), \
             mock.patch.object(warp, "_trace_probe_socks", return_value={
                 "ip": "203.0.113.9", "warp": "off", "loc": "JP",
                 "colo": "NRT", "error": None, "checked_at": "t"}):
            return warp.status_data(self.env)

    def test_domains_only_direct_not_silent(self):
        st = self._status([], ["example.com"])
        self.assertTrue(st["selector"]["direct"])
        self.assertTrue(any("⚠" in w and "直连" in w
                            for w in st["warnings"]), st["warnings"])
        buf = io.StringIO()
        with redirect_stdout(buf):
            warp.print_warp_status(st)
        plain = re.sub(r"\033\[[0-9;]*m", "", buf.getvalue())
        self.assertIn("出口开关当前在直连", plain)
        self.assertIn("\033[31m", buf.getvalue())  # 红字
        # 事件日志落盘
        log = (self.env.install / "warp-events.log").read_text()
        self.assertIn("直连", log)

    def test_marked_direct_warns_with_selector(self):
        st = self._status(["default"], [])
        self.assertTrue(any("warp-direct-v4" in w for w in st["warnings"]))
        label = warp._egress_label(st, "default")
        self.assertIn("当前直连", re.sub(r"\033\[[0-9;]*m", "", label))

    def test_feeder_ipv6_guard_and_direct_resolver(self):
        data = warp.default_state()
        data["marked_nodes"] = ["default"]
        cfg, _ = warp.build_feeder_config(data, fake_provider)
        self.assertIn({"ip_version": 6, "action": "reject"},
                      cfg["route"]["rules"])
        direct = [o for o in cfg["outbounds"]
                  if o.get("tag") == "warp-direct-v4"][0]
        self.assertEqual(direct["domain_resolver"],
                         {"server": "local", "strategy": "ipv4_only"})
        self.assertEqual(cfg["dns"]["strategy"], "ipv4_only")
        # 2.3.17: sing-box 1.14 direct 无 network_strategy, 写了 check
        # 失败 feeder 起不来; 直连 IPv4 靠 resolver + 全局 v6 reject
        self.assertNotIn("network_strategy", direct)
        self.assertNotIn("inet6_bind_address", direct)
        self.assertEqual(cfg["route"]["default_domain_resolver"],
                         {"server": "local", "strategy": "ipv4_only"})

    def test_singbox_probe_client_and_core_paths(self):
        # 2.3.16: sing-box-client 二进制名 + core/sing-box 子目录
        for rel in ("sing-box-client", "sb/core/sing-box",
                    "sing-box-client/core/sing-box", "core/sing-box"):
            root = pathlib.Path(self.tmp.name) / rel.replace("/", "_")
            sb = root / "catmi" / rel
            sb.parent.mkdir(parents=True)
            sb.write_text("#!/bin/sh\n"); sb.chmod(0o755)
            env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(root / "catmi" / "hy2"),
                            "PATH": "/nonexistent"})
            self.assertEqual(warp.singbox_binary(env), str(sb), rel)

    def test_singbox_probe_other_kernel_dir(self):
        root = pathlib.Path(self.tmp.name)
        sb = root / "catmi" / "sb-kernel" / "sing-box"
        sb.parent.mkdir(parents=True)
        sb.write_text("#!/bin/sh\n"); sb.chmod(0o755)
        env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(root / "catmi" / "hy2"),
                        "PATH": "/nonexistent"})
        self.assertEqual(warp.singbox_binary(env), str(sb))

    def test_singbox_probe_isolated_no_host_leak(self):
        root = pathlib.Path(self.tmp.name)
        env = warp.Env({"HY2_ROOT": str(root / "fakeroot"),
                        "PATH": "/nonexistent"})
        cands = [str(c) for c in warp.singbox_candidates(env)]
        self.assertFalse(any(c.startswith("/root/catmi") for c in cands),
                         cands)
        self.assertTrue(any("fakeroot" in c for c in cands))


if __name__ == "__main__":
    unittest.main()

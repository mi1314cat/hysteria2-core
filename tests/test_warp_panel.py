#!/usr/bin/env python3
"""WARP 管理页: 人话状态 / 当前+上次+原出口 IP / rotate 新旧对比。"""
import io, json, os, sys, tempfile, unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))
import warp


class WarpPanelTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(root / "hy2"),
                             "HY2_ETC": str(root / "etc"),
                             "HY2_WARP_FEEDER_MODE": "off"})
        self.env.install.mkdir(parents=True)
        self.env.etc.mkdir(parents=True)
        (self.env.etc / "hnode1.yaml").write_text("listen: :443\n")
        data = warp.default_state()
        data["marked_nodes"] = ["hnode1"]
        warp.save_state(self.env, data)

    def tearDown(self):
        self.tmp.cleanup()

    def _probe(self, warp_ip):
        def fake(env, proxy_port=None):
            if proxy_port:
                return {"ip": warp_ip, "warp": "on", "loc": "JP",
                        "colo": "NRT", "error": None, "checked_at": "t"}
            return {"ip": "203.0.113.9", "warp": "off", "loc": "JP",
                    "colo": "NRT", "error": None, "checked_at": "t"}
        return fake

    def test_status_egress_and_human_menu(self):
        with mock.patch.object(warp, "detect", return_value={
                "installed": True, "registered": True, "binary": "x",
                "version": "0.5.1", "home": "/tmp"}), \
             mock.patch.object(warp, "feeder_status",
                               return_value={"running": True}), \
             mock.patch.object(warp, "_trace_probe",
                               side_effect=self._probe("198.51.100.7")):
            st = warp.status_data(self.env)
        eg = st["egress"]
        self.assertEqual(eg["warp_ip"], "198.51.100.7")
        self.assertEqual(eg["warp_on"], "on")
        self.assertEqual(eg["direct_ip"], "203.0.113.9")
        buf = io.StringIO()
        with redirect_stdout(buf):
            warp.print_warp_status(st)
        out = buf.getvalue()
        self.assertIn("当前 WARP 出口 IP: 198.51.100.7", out)
        self.assertIn("上次 WARP 出口 IP:", out)
        self.assertIn("原出口 IP（直连）: 203.0.113.9", out)
        self.assertIn("走 WARP 的节点: hnode1", out)
        self.assertNotIn("True", out)
        self.assertNotIn("False", out)
        self.assertNotIn("fail-open=", out)
        # 样式照服务端主菜单: 分隔线 / 绿色标题 / 两空格缩进
        self.assertIn("  ----------------------", out)
        self.assertIn("\033[32mWARP 管理\033[0m", out)
        self.assertNotIn("landing-failover", out)

    def test_rotate_before_after_persisted(self):
        ips = iter(["198.51.100.7", "198.51.100.99"])
        # egress_data 调两次: rotate 前/后; 每次 warp+direct 两探针
        seq = []
        def fake(env, proxy_port=None):
            if proxy_port:
                ip = seq[0] if seq else "198.51.100.7"
                return {"ip": ip, "warp": "on", "loc": "JP", "colo": "NRT",
                        "error": None, "checked_at": "t"}
            return {"ip": "203.0.113.9", "warp": "off", "loc": "JP",
                    "colo": "NRT", "error": None, "checked_at": "t"}
        seq.append("198.51.100.7")
        def fake_rotate(env, args, timeout=60):
            seq[0] = "198.51.100.99"
            return {"rotated": True}
        with mock.patch.object(warp, "detect", return_value={
                "installed": True, "registered": True, "binary": "x",
                "version": "0.5.1", "home": "/tmp"}), \
             mock.patch.object(warp, "feeder_status",
                               return_value={"running": True}), \
             mock.patch.object(warp, "_trace_probe", side_effect=fake), \
             mock.patch.object(warp, "_warp_json", side_effect=fake_rotate), \
             mock.patch.object(warp, "apply_state",
                               return_value={"applied": True}):
            msg, d = warp.rotate_warp(self.env)
        self.assertEqual(d["before_ip"], "198.51.100.7")
        self.assertEqual(d["after_ip"], "198.51.100.99")
        self.assertTrue(d["changed"])
        self.assertIn("198.51.100.7 -> 198.51.100.99", msg)
        hist = warp.load_state(self.env)["ip_history"]
        self.assertEqual(hist["previous_warp_ip"], "198.51.100.7")
        self.assertEqual(hist["current_warp_ip"], "198.51.100.99")
        self.assertTrue(hist["last_rotate"]["changed"])

    def test_rotate_not_installed_honest(self):
        with mock.patch.object(warp, "detect", return_value={
                "installed": False, "registered": False, "binary": None,
                "version": None, "home": "/tmp"}):
            with self.assertRaises(warp.WarpError) as cm:
                warp.rotate_warp(self.env)
        self.assertEqual(cm.exception.code, "WARP_NOT_INSTALLED")

    def test_actual_egress_off_warns_not_warp(self):
        # probe 口强制 WARP 显示 on, 但 feeder 实际口 warp=off
        # (fail-open 切直连) 时必须警告, 不能只显示 WARP IP 假装生效
        with mock.patch.object(warp, "detect", return_value={
                "installed": True, "registered": True, "binary": "x",
                "version": "0.5.1", "home": "/tmp"}), \
             mock.patch.object(warp, "feeder_status",
                               return_value={"running": True}), \
             mock.patch.object(warp, "_trace_probe",
                               side_effect=self._probe("198.51.100.7")), \
             mock.patch.object(warp, "_trace_probe_socks", return_value={
                 "ip": "203.0.113.9", "warp": "off", "loc": "JP",
                 "colo": "NRT", "error": None, "checked_at": "t"}):
            st = warp.status_data(self.env)
        self.assertEqual(st["egress"]["actual_warp"], "off")
        self.assertTrue(any("实际出口不是 WARP" in w
                            for w in st["warnings"]))
        buf = io.StringIO()
        with redirect_stdout(buf):
            warp.print_warp_status(st)
        self.assertIn("标记节点实际出口 IP: 203.0.113.9", buf.getvalue())
        self.assertIn("不是 WARP，当前走直连", buf.getvalue())

    def test_menu_style_like_server_menu(self):
        # 菜单编号带点逐行, 不挤一行; 提示语同主菜单
        with mock.patch.object(warp, "status_data", return_value={
                "installed": True, "registered": True, "enabled": True,
                "marked_nodes": [], "pending_nodes": [], "domains": [],
                "landing_nodes": {}, "fail_open": True,
                "auto_install": True, "feeder": {"running": True},
                "watchdog": {"running": True}, "warnings": [],
                "egress": {}}), \
             mock.patch("builtins.input", return_value="0") as inp:
            buf = io.StringIO()
            with redirect_stdout(buf):
                warp.warp_menu(self.env)
        out = buf.getvalue()
        for n in range(1, 13):
            self.assertIn(f"\033[32m{n}.\033[0m", out)
        self.assertIn("\033[32m0.\033[0m 返回", out)
        self.assertEqual(inp.call_args[0][0], "请输入选项 [0-12]: ")
        self.assertNotIn("1 刷新", out)

    def test_cli_rotate_parser(self):
        args = warp.build_parser().parse_args(["rotate", "--json"])
        self.assertEqual(args.action, "rotate")


if __name__ == "__main__":
    unittest.main()

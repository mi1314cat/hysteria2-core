#!/usr/bin/env python3
"""WARP 管理页: 人话状态 / 当前+上次+原出口 IP / rotate 新旧对比。"""
import io, json, os, re, sys, tempfile, unittest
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
        plain = re.sub(r"\033\[[0-9;]*m", "", out)
        self.assertIn("当前 WARP 出口 IP: 198.51.100.7", plain)
        self.assertIn("上次 WARP 出口 IP:", plain)
        self.assertIn("原出口 IP（直连）: 203.0.113.9", plain)
        self.assertIn("走 WARP 的节点: hnode1", plain)
        self.assertNotIn("True", plain)
        self.assertNotIn("False", plain)
        self.assertNotIn("fail-open=", plain)
        # 样式照服务端主菜单: 分隔线 / 青标题 / 两空格缩进
        self.assertIn("  ----------------------", out)
        self.assertIn("\033[36mWARP 管理\033[0m", out)
        self.assertNotIn("landing-failover", plain)
        # 配色: IP 青 / 正常绿，不白字一片
        self.assertIn("\033[36m198.51.100.7\033[0m", out)
        self.assertIn("\033[32m已安装\033[0m", out)
        self.assertIn("\033[32mwarp=on\033[0m", out)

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
        out = buf.getvalue()
        plain = re.sub(r"\033\[[0-9;]*m", "", out)
        self.assertIn("标记节点实际出口 IP: 203.0.113.9", plain)
        self.assertIn("不是 WARP，当前走直连", plain)
        # 异常红: warp=off 与警告
        self.assertIn("\033[31mwarp=off\033[0m", out)
        self.assertIn("\033[31m", out.split("不是 WARP")[0].rsplit("\n", 1)[-1])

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
        for n in range(1, 14):
            self.assertIn(f"\033[32m{n}.\033[0m", out)
        self.assertIn("\033[32m0.\033[0m 返回", out)
        self.assertEqual(inp.call_args[0][0], "请输入选项 [0-13]: ")
        self.assertNotIn("1 刷新", out)

    def _menu_status(self, **kw):
        st = {"installed": True, "registered": True, "enabled": True,
              "nodes": ["hnode1", "hnode2"], "marked_nodes": ["hnode1"],
              "pending_nodes": [], "domains": ["example.com", "example.org"],
              "landing_nodes": {"hnode2": {"host": "198.51.100.1"}},
              "fail_open": True, "auto_install": True,
              "feeder": {"running": True}, "watchdog": {"running": True},
              "warnings": [], "egress": {}}
        st.update(kw)
        return st

    def _run_menu(self, inputs, st=None):
        calls = []
        def fake_cmd(env, a):
            calls.append((a.action, a.target, a.value))
            return 0, "OK", "ok", {}
        with mock.patch.object(warp, "status_data",
                               return_value=st or self._menu_status()), \
             mock.patch.object(warp, "cmd_warp", side_effect=fake_cmd), \
             mock.patch("builtins.input", side_effect=inputs) as inp:
            buf = io.StringIO()
            with redirect_stdout(buf):
                warp.warp_menu(self.env)
        prompts = [c[0][0] for c in inp.call_args_list]
        return calls, buf.getvalue(), prompts

    def test_mark_pick_from_list_not_type_name(self):
        # 3 标记 -> 选错 9 重问 -> 选 2 (hnode2) -> 0 退出
        calls, out, prompts = self._run_menu(["3", "9", "2", "0"])
        self.assertEqual(calls, [("mark", "hnode2", "on")])
        plain = re.sub(r"\033\[[0-9;]*m", "", out)
        self.assertIn("1. hnode1  出口: WARP", plain)
        self.assertIn("2. hnode2  出口: 落地出口", plain)
        self.assertIn("0. 返回", plain)
        self.assertIn("无效的选项: '9'", plain)
        self.assertNotIn("节点名", "".join(prompts))

    def test_unmark_and_landing_off_list_only_relevant(self):
        calls, out, prompts = self._run_menu(["4", "1", "8", "1", "0"])
        self.assertEqual(calls, [("mark", "hnode1", "off"),
                                 ("landing", "hnode2", "off")])
        self.assertNotIn("节点名", "".join(prompts))

    def test_domain_remove_pick_from_list(self):
        calls, out, prompts = self._run_menu(["6", "2", "0"])
        self.assertEqual(calls, [("domain", "example.org", "remove")])
        plain = re.sub(r"\033\[[0-9;]*m", "", out)
        self.assertIn("1. example.com", plain)
        self.assertIn("2. example.org", plain)

    def test_pick_zero_returns_without_action(self):
        calls, out, prompts = self._run_menu(["3", "0", "0"])
        self.assertEqual(calls, [])

    def test_pick_empty_list_no_input_stuck(self):
        st = self._menu_status(marked_nodes=[], domains=[], landing_nodes={})
        calls, out, prompts = self._run_menu(["4", "6", "8", "0"], st=st)
        self.assertEqual(calls, [])
        plain = re.sub(r"\033\[[0-9;]*m", "", out)
        self.assertIn("没有走 WARP 的节点", plain)
        self.assertIn("没有走 WARP 的域名", plain)
        self.assertIn("没有设置落地出口的节点", plain)

    def test_probe_error_humanized(self):
        raw = ("URLError: <urlopen error _ssl.c:1012: "
               "The handshake operation timed out>")
        out = warp.humanize_probe_error(raw)
        self.assertIn("握手超时", out)
        self.assertNotIn("URLError", out)
        self.assertNotIn("_ssl", out)
        self.assertIn("转发口", warp.humanize_probe_error(
            "URLError: <urlopen error [Errno 111] Connection refused>"))

    def _recover_env(self):
        self.env.e["HY2_WARP_RECOVER_WAIT"] = "0"
        return self.env

    def test_recover_feeder_restart_heals(self):
        # 隧道断(probe 超时/actual off) -> 重启 feeder 后 actual on, 不 rotate
        state = {"on": False}
        def fake_probe(env, proxy_port=None):
            if proxy_port:
                return ({"ip": "198.51.100.7", "warp": "on", "loc": "JP",
                         "colo": "NRT", "error": None, "checked_at": "t"}
                        if state["on"] else
                        {"ip": None, "warp": None, "loc": None, "colo": None,
                         "error": warp.humanize_probe_error(
                             "URLError: handshake timed out"),
                         "checked_at": "t"})
            return {"ip": "203.0.113.9", "warp": "off", "loc": "JP",
                    "colo": "NRT", "error": None, "checked_at": "t"}
        def fake_socks(env, port):
            return ({"ip": "198.51.100.7", "warp": "on", "loc": "JP",
                     "colo": "NRT", "error": None, "checked_at": "t"}
                    if state["on"] else
                    {"ip": "203.0.113.9", "warp": "off", "loc": "JP",
                     "colo": "NRT", "error": None, "checked_at": "t"})
        def fake_apply(env, data, provider=None, no_restart=False):
            state["on"] = True
            return {"applied": True}
        with mock.patch.object(warp, "detect", return_value={
                "installed": True, "registered": True, "binary": "x",
                "version": "0.5.1", "home": "/tmp"}), \
             mock.patch.object(warp, "feeder_status",
                               return_value={"running": True}), \
             mock.patch.object(warp, "_trace_probe", side_effect=fake_probe), \
             mock.patch.object(warp, "_trace_probe_socks",
                               side_effect=fake_socks), \
             mock.patch.object(warp, "apply_state", side_effect=fake_apply), \
             mock.patch.object(warp, "rotate_warp") as rot:
            d = warp.recover_warp(self._recover_env(), force=True)
        self.assertTrue(d["recovered"])
        self.assertEqual(d["egress"]["actual_warp"], "on")
        rot.assert_not_called()

    def test_recover_rotate_after_restart_fails_and_cooldown(self):
        # 重启仍 off -> rotate 后 on; 失败路径人话+冷却不重复
        state = {"on": False}
        def fake_probe(env, proxy_port=None):
            if proxy_port and not state["on"]:
                return {"ip": None, "warp": None, "loc": None, "colo": None,
                        "error": "WARP 隧道连不上（握手超时）",
                        "checked_at": "t"}
            return {"ip": "198.51.100.7" if proxy_port else "203.0.113.9",
                    "warp": "on" if proxy_port else "off", "loc": "JP",
                    "colo": "NRT", "error": None, "checked_at": "t"}
        def fake_socks(env, port):
            return {"ip": "198.51.100.7" if state["on"] else "203.0.113.9",
                    "warp": "on" if state["on"] else "off", "loc": "JP",
                    "colo": "NRT", "error": None, "checked_at": "t"}
        def fake_rotate(env, no_restart=False):
            state["on"] = True
            return "ok", {}
        with mock.patch.object(warp, "detect", return_value={
                "installed": True, "registered": True, "binary": "x",
                "version": "0.5.1", "home": "/tmp"}), \
             mock.patch.object(warp, "feeder_status",
                               return_value={"running": True}), \
             mock.patch.object(warp, "_trace_probe", side_effect=fake_probe), \
             mock.patch.object(warp, "_trace_probe_socks",
                               side_effect=fake_socks), \
             mock.patch.object(warp, "apply_state",
                               return_value={"applied": True}), \
             mock.patch.object(warp, "rotate_warp", side_effect=fake_rotate):
            d = warp.recover_warp(self._recover_env(), force=True)
        self.assertTrue(d["recovered"])
        self.assertTrue(any("换 WARP 入口" in x for x in d["steps"]))

    def test_recover_all_fail_human_next_step(self):
        def fake_probe(env, proxy_port=None):
            if proxy_port:
                return {"ip": None, "warp": None, "loc": None, "colo": None,
                        "error": warp.humanize_probe_error(
                            "URLError: <urlopen error _ssl.c:1012: "
                            "The handshake operation timed out>"),
                        "checked_at": "t"}
            return {"ip": "203.0.113.9", "warp": "off", "loc": "JP",
                    "colo": "NRT", "error": None, "checked_at": "t"}
        with mock.patch.object(warp, "detect", return_value={
                "installed": True, "registered": True, "binary": "x",
                "version": "0.5.1", "home": "/tmp"}), \
             mock.patch.object(warp, "feeder_status",
                               return_value={"running": True}), \
             mock.patch.object(warp, "_trace_probe", side_effect=fake_probe), \
             mock.patch.object(warp, "_trace_probe_socks", return_value={
                 "ip": "203.0.113.9", "warp": "off", "loc": "JP",
                 "colo": "NRT", "error": None, "checked_at": "t"}), \
             mock.patch.object(warp, "apply_state",
                               return_value={"applied": True}), \
             mock.patch.object(warp, "rotate_warp",
                               return_value=("ok", {})):
            d = warp.recover_warp(self._recover_env(), force=True)
            self.assertFalse(d["recovered"])
            self.assertIn("UDP 出站", d["reason"])
            self.assertNotIn("URLError", d["reason"])
            # 非 force 立即再来应被冷却挡住, 不重复 rotate
            d2 = warp.recover_warp(self.env)
            self.assertTrue(d2.get("cooldown"))

    def test_cli_rotate_parser(self):
        args = warp.build_parser().parse_args(["rotate", "--json"])
        self.assertEqual(args.action, "rotate")


if __name__ == "__main__":
    unittest.main()

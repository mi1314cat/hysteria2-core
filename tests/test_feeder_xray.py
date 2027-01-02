"""2.4.0 feeder 可选 Xray: 开关/配置/复用探测/重启切换/迁移回退/门禁。"""
import importlib.util, json, os, pathlib, shutil, tempfile, unittest
ROOT = pathlib.Path(__file__).parent.parent
spec = importlib.util.spec_from_file_location("hy2_warp", ROOT / "src/warp.py")
warp = importlib.util.module_from_spec(spec); spec.loader.exec_module(warp)

def provider(kind, **kw):
    if kind == "xray_outbound":
        return {"fragment": {"protocol": "wireguard", "tag": "warp",
                "settings": {"secretKey": "x", "address": ["172.16.0.2/32"],
                "peers": [{"publicKey": "y", "endpoint": "engage.cloudflareclient.com:2408",
                           "allowedIPs": ["0.0.0.0/0"]}],
                "mtu": 1280, "reserved": [0,0,0], "noKernelTun": True}},
                "notes": [], "requires": []}
    if kind == "hy2_outbound":
        return {"fragment": {"outbounds": [{"name": "warp_feeder", "type": "socks5",
                "socks5": {"addr": f"127.0.0.1:{kw['feeder_port']}"}}]},
                "notes": [], "requires": []}
    if kind == "hy2_route":
        return {"fragment": {"acl": {"inline": ["warp_feeder(all)"]}},
                "notes": [], "requires": []}
    raise AssertionError(kind)

class FeederXrayTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); base = pathlib.Path(self.tmp.name)
        self.install, self.etc = base/"catmi/hy2", base/"etc"
        self.etc.mkdir(parents=True)
        (self.etc/"nodeA.yaml").write_text('listen: ":8443"\nauth:\n  type: password\n  password: x\n')
        self.env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(self.install),
            "HY2_ETC": str(self.etc), "HY2_WARP_FEEDER_MODE": "off",
            "HY2_WARP_NO_RESTART": "1", "PATH": "/usr/bin:/bin"})
    def tearDown(self): self.tmp.cleanup()
    def data(self, **kw):
        d = warp.default_state(); d["marked_nodes"] = ["nodeA"]
        d["feeder_kernel"] = "xray"; d.update(kw); return d

    def test_kernel_switch_normalize_and_illegal(self):
        self.assertEqual(warp.normalize_feeder_kernel("singbox"), "sing-box")
        self.assertEqual(warp.normalize_feeder_kernel("xray"), "xray")
        with self.assertRaises(warp.WarpError):
            warp.normalize_feeder_kernel("mihomo")
        env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(self.install),
                        "HY2_ETC": str(self.etc),
                        "HY2_WARP_FEEDER_KERNEL": "xray"})
        self.assertEqual(warp.load_state(env)["feeder_kernel"], "xray")
        self.assertEqual(warp.load_state(self.env)["feeder_kernel"], "sing-box")

    def test_xray_config_udp_ipv6_probe_direct(self):
        cfg, rep = warp.build_feeder_config_xray(self.data(), provider)
        self.assertEqual(rep["target"], "warp")
        ins = {i["tag"]: i for i in cfg["inbounds"]}
        self.assertTrue(ins["warp-feeder"]["settings"]["udp"])
        self.assertEqual(cfg["dns"]["queryStrategy"], "UseIPv4")
        rules = cfg["routing"]["rules"]
        self.assertEqual(rules[0]["ip"], ["::/0"])  # IPv6 护栏
        self.assertEqual(rules[0]["outboundTag"], "block")
        self.assertEqual(rules[1]["outboundTag"], "warp")  # probe
        direct = [o for o in cfg["outbounds"] if o["tag"] == "direct"][0]
        self.assertEqual(direct["settings"]["domainStrategy"], "ForceIPv4")
        self.assertEqual(direct["streamSettings"]["sockopt"]["domainStrategy"], "ForceIPv4")
        cfg2, rep2 = warp.build_feeder_config_xray(
            self.data(feeder_mode_outbound="direct"), provider)
        self.assertEqual(rep2["target"], "direct")  # fail-open 重启切换态
        cfg3, rep3 = warp.build_feeder_config_xray(
            self.data(fail_open=False, feeder_mode_outbound="direct"), provider)
        self.assertEqual(rep3["target"], "warp")  # fail-closed 不回直连

    def test_xray_binary_reuse_multi_kernel(self):
        # 同机已有 catmi Xray 内核: 复用其二进制, 不动其目录
        xdir = self.install.parent / "xray"; xdir.mkdir(parents=True)
        xbin = xdir / "xray"; xbin.write_text("#!/bin/sh\necho xray\n")
        xbin.chmod(0o755)
        self.assertEqual(warp.xray_binary(self.env), str(xbin))
        st = warp.feeder_status(self.env, self.data())
        self.assertEqual(st["kernel"], "xray")
        self.assertEqual(st["binary_source"], "reuse")
        self.assertTrue(st["config"].endswith("warp-feeder-xray.json"))

    def test_port_isolation_shifts_when_occupied(self):
        import socket
        with socket.socket() as sk:
            sk.bind(("127.0.0.1", 0)); port = sk.getsockname()[1]
            d = self.data(feeder_port=port, probe_port=port+1)
            env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(self.install),
                "HY2_ETC": str(self.etc), "HY2_WARP_FEEDER_MODE": "process",
                "PATH": "/usr/bin:/bin"})
            out = warp._allocate_feeder_ports(env, d)
            self.assertNotEqual(out["feeder_port"], port)

    def test_feeder_switch_restart_and_rollback(self):
        warp.save_state(self.env, self.data())
        orig = warp._feeder_start
        warp._feeder_start = lambda e, d: {"running": True}
        try:
            r = warp.feeder_switch(self.env, "direct", provider=provider)
            self.assertTrue(r["switched"])
            self.assertEqual(warp.load_state(self.env)["feeder_mode_outbound"],
                             "direct")
            cfg = json.loads(self.env.feeder_config_xray.read_text())
            self.assertEqual(cfg["routing"]["rules"][2]["outboundTag"], "direct")
            def boom(e, d): raise warp.WarpError("INTERNAL", "start fail")
            warp._feeder_start = boom
            with self.assertRaises(warp.WarpError):
                warp.feeder_switch(self.env, "warp", provider=provider)
            self.assertEqual(warp.load_state(self.env)["feeder_mode_outbound"],
                             "direct")  # 回滚旧模式
        finally:
            warp._feeder_start = orig

    def test_selector_status_xray(self):
        sel = warp.selector_status(self.env,
                                   self.data(feeder_mode_outbound="direct"))
        self.assertTrue(sel["direct"]); self.assertEqual(sel["now"], "direct")

    def test_xray_run_test_gate(self):
        binary = shutil.which("xray")
        if not binary:
            self.skipTest("无 xray 二进制, run -test 门禁未验（明说跳过）")
        cfg, _ = warp.build_feeder_config_xray(self.data(), provider)
        f = pathlib.Path(self.tmp.name)/"x.json"; f.write_text(json.dumps(cfg))
        import subprocess
        r = subprocess.run([binary, "run", "-test", "-c", str(f)],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr[-300:])

if __name__ == "__main__":
    unittest.main()

class RnFixTest(FeederXrayTest):
    def test_apply_persists_state_before_watchdog(self):
        # RN bug1: watchdog 启动读旧状态自退误报; 落盘须在 sync 前
        seen = {}
        orig_start, orig_sync = warp._feeder_start, warp._watchdog_sync
        warp._feeder_start = lambda e, d: {"running": True}
        def sync(e, d, active):
            st = warp.load_state(e)
            seen["kernel"] = st["feeder_kernel"]
            seen["marked"] = st["marked_nodes"]
            seen["feeder_port"] = st["feeder_port"]
            return {"running": True}
        warp._watchdog_sync = sync
        try:
            d = self.data(feeder_port=29993, probe_port=29994)
            warp.apply_state(self.env, d, provider=provider)
        finally:
            warp._feeder_start, warp._watchdog_sync = orig_start, orig_sync
        self.assertEqual(seen, {"kernel": "xray", "marked": ["nodeA"],
                                "feeder_port": 29993})

    def test_selector_switch_bad_clash_port_json_envelope(self):
        # RN bug2: 顺延后旧 clash 端口连不上不抛 traceback
        import io, contextlib
        d = warp.default_state(); d["marked_nodes"] = ["nodeA"]
        d["clash_port"] = 1  # 必连不上
        warp.save_state(self.env, d)
        with self.assertRaises(warp.WarpError):
            warp.feeder_switch(self.env, "direct")
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = warp.main(["feeder-switch", "direct", "--json"], env=self.env)
        self.assertNotEqual(rc, 0)
        out = json.loads(buf.getvalue())
        self.assertFalse(out["ok"]); self.assertIn("clash", out["message"])

class RnFix240Test(FeederXrayTest):
    def test_xray_kernel_layout_candidate(self):
        kdir = self.install.parent / "xrayproj" / "kernel"
        kdir.mkdir(parents=True)
        xbin = kdir / "xray"; xbin.write_text("#!/bin/sh\n"); xbin.chmod(0o755)
        self.assertIn(xbin, warp.xray_candidates(self.env))
        self.assertEqual(warp.xray_binary(self.env), str(xbin))

    def test_env_port_shifted_persisted_wins(self):
        import socket
        with socket.socket() as sk:
            sk.bind(("127.0.0.1", 0)); port = sk.getsockname()[1]
            env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(self.install),
                "HY2_ETC": str(self.etc), "HY2_WARP_FEEDER_MODE": "process",
                "HY2_WARP_FEEDER_PORT": str(port),
                "HY2_WARP_PROBE_PORT": str(port+1), "PATH": "/usr/bin:/bin"})
            d = warp.load_state(env); d.update(self.data())
            d["feeder_port"], d["probe_port"] = port, port+1
            out = warp._allocate_feeder_ports(env, d)
            shifted = out["feeder_port"]
            self.assertNotEqual(shifted, port)
            warp.save_state(env, out)
            self.assertEqual(warp.load_state(env)["feeder_port"], shifted)
            raw = json.loads(env.state_path.read_text())
            self.assertEqual(raw["feeder_port"], shifted)

    def test_feeder_switch_lock_serializes(self):
        import threading, time
        warp.save_state(self.env, self.data())
        orig = warp._feeder_start
        order = []
        def slow(e, d):
            order.append("start"); time.sleep(0.3); order.append("end")
            return {"running": True}
        warp._feeder_start = slow
        try:
            ts = [threading.Thread(target=warp.feeder_switch,
                  args=(self.env, v), kwargs={"provider": provider})
                  for v in ("direct", "warp")]
            [t.start() for t in ts]; [t.join() for t in ts]
        finally:
            warp._feeder_start = orig
        self.assertEqual(order, ["start", "end", "start", "end"])

class CcFix241Test(unittest.TestCase):
    def test_install_urls_correct_repos(self):
        self.assertIn("mi1314cat/xray-panel/", warp.FEEDER_INSTALL_URLS["xray"])
        self.assertIn("mi1314cat/sb-panel/", warp.FEEDER_INSTALL_URLS["sing-box"])
    def test_xray_routing_ipondemand(self):
        d = warp.default_state(); d["marked_nodes"] = ["n"]; d["feeder_kernel"] = "xray"
        cfg, _ = warp.build_feeder_config_xray(d, provider)
        self.assertEqual(cfg["routing"]["domainStrategy"], "IPOnDemand")
    def test_unmarked_plain_node_direct_v4(self):
        d = warp.default_state(); d["marked_nodes"] = ["other"]
        text = 'listen: ":8443"\nauth:\n  type: password\n  password: x\n'
        out = warp.apply_to_node_text(text, "nodeB", d)
        self.assertIn("warp_direct_v4(all)", out)
        self.assertIn("mode: 4", out)
        # cleanup 恢复原样
        self.assertEqual(warp.strip_owned(out), text)
    def test_unmarked_custom_acl_not_overridden(self):
        d = warp.default_state(); d["marked_nodes"] = ["other"]
        text = 'listen: ":8443"\nacl:\n  inline:\n    - direct(all)\n'
        out = warp.apply_to_node_text(text, "nodeB", d)
        self.assertNotIn("warp_direct_v4", out)

class CcFix242Test(unittest.TestCase):
    def test_xray_sniffing_and_dns_object(self):
        d = warp.default_state(); d["marked_nodes"] = ["n"]; d["feeder_kernel"] = "xray"
        cfg, _ = warp.build_feeder_config_xray(d, provider)
        for ib in cfg["inbounds"]:
            self.assertTrue(ib["sniffing"]["enabled"])
            self.assertEqual(ib["sniffing"]["destOverride"], ["http", "tls"])
            self.assertTrue(ib["sniffing"]["routeOnly"])
        self.assertIsInstance(cfg["dns"]["servers"][0], dict)
        self.assertEqual(cfg["dns"]["servers"][0]["queryStrategy"], "UseIPv4")
        self.assertEqual(cfg["routing"]["rules"][0]["ip"], ["::/0"])
    def test_install_args_per_kernel(self):
        src = pathlib.Path(warp.__file__).read_text()
        self.assertIn('"--role", "server", "--non-interactive"', src)
        self.assertIn('"server", "--noninteractive"', src)
    def test_sbcli_args(self):
        src = pathlib.Path(warp.__file__).read_text()
        self.assertIn('("ensure", [])', src)
        self.assertIn('"--name", "hy2"', src)
    def test_receipt_requested_actual(self):
        src = pathlib.Path(warp.__file__).read_text()
        self.assertIn('"feeder_kernel_requested": feeder_kernel_requested', src)
        self.assertIn('"feeder_kernel_actual": feeder_kernel_actual', src)


class CcFix243Test(unittest.TestCase):
    def test_force_ipv4_no_asis_fallback(self):
        # 2.4.2 RN 实测: UseIPv4 对纯 AAAA 域名回退 AsIs 泄漏 IPv6;
        # 必须 ForceIPv4 (settings+ sockopt 双写), warp 目标同样强制 v4
        d = warp.default_state(); d["marked_nodes"] = ["n"]; d["feeder_kernel"] = "xray"
        cfg, _ = warp.build_feeder_config_xray(d, provider)
        obs = {o["tag"]: o for o in cfg["outbounds"]}
        self.assertEqual(obs["direct"]["settings"]["domainStrategy"], "ForceIPv4")
        self.assertEqual(obs["direct"]["streamSettings"]["sockopt"]["domainStrategy"],
                         "ForceIPv4")
        self.assertEqual(obs["warp"]["targetStrategy"], "ForceIPv4")
        self.assertNotIn("UseIPv4", json.dumps(
            [obs["direct"], obs["warp"]]))

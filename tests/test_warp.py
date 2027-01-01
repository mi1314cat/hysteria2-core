"""HY2 warp 接入单测：状态/规则顺序/ensure关报错/landing-failover报错/
cleanup/客户端 listen 校验。假 provider + 假 warp-core，不碰真机/网络。"""
import importlib.util
import inspect
import json
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).parent.parent


def load(name, rel):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


warp = load("hy2_warp", "src/warp.py")
we = load("warp_egress", "tools/warp_egress.py")

NODE = """listen: ":443"
tls:
  cert: /etc/hysteria/server.crt
  key: /etc/hysteria/server.key
auth:
  type: password
  password: example-password
outbounds:
  - name: myproxy
    type: socks5
    socks5:
      addr: 127.0.0.1:1080
acl:
  inline:
    - reject(geoip:cn)
    - myproxy(suffix:video.example)
"""


def fake_provider(kind, **kw):
    if kind == "sb_outbound":
        return {"fragment": {"endpoints": [
            {"type": "wireguard", "tag": "warp", "address": ["172.16.0.2/32"],
             "peers": [{"allowed_ips": ["0.0.0.0/0"]}]}]},
            "notes": [], "requires": []}
    if kind == "sb_route":
        obs = []
        if kw.get("fail_mode") == "open":
            obs = [{"type": "selector", "tag": "warp-fallback",
                    "outbounds": ["warp", "warp-direct-v4"], "default": "warp"},
                   {"type": "direct", "tag": "warp-direct-v4",
                    "domain_resolver": {"server": "local",
                                        "strategy": "ipv4_only"}}]
        return {"fragment": {"outbounds": obs, "route": {"rules": []}},
                "notes": [], "requires": []}
    if kind == "sb_dns":
        return {"fragment": {"dns": {"servers": [
            {"type": "https", "tag": "warp-dns", "server": "1.1.1.1",
             "detour": "warp"},
            {"type": "local", "tag": "local"}]}},
            "notes": [], "requires": []}
    if kind == "hy2_outbound":
        return {"fragment": {"outbounds": [
            {"name": "warp_feeder", "type": "socks5",
             "socks5": {"addr": f"127.0.0.1:{kw['feeder_port']}"}}]},
            "notes": [], "requires": []}
    if kind == "hy2_route":
        acl = []
        if kw.get("landing_first"):
            acl.append("warp_landing(all)")
        acl += [f"warp_feeder(suffix:{d})" for d in kw.get("domains") or []]
        acl.append("warp_feeder(all)" if kw.get("egress") == "warp"
                   else "direct(all)")
        return {"fragment": {"acl": {"inline": acl}}, "notes": [], "requires": []}
    raise AssertionError(kind)


class WarpTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = pathlib.Path(self.tmp.name)
        self.install = base / "install"
        self.etc = base / "etc"
        self.etc.mkdir(parents=True)
        (self.etc / "config.yaml").write_text(NODE)
        (self.etc / "nodeA.yaml").write_text(NODE.replace('":443"', '":8443"'))
        (self.etc / "nodeB.yaml").write_text(
            'listen: ":9443"\nauth:\n  type: password\n  password: x\n')
        self.env = warp.Env({
            "HY2_WARP_INSTALL_ROOT": str(self.install),
            "HY2_ETC": str(self.etc),
            "HY2_WARP_FEEDER_MODE": "off",
            "HY2_WARP_NO_RESTART": "1",
            "PATH": "/usr/bin:/bin",
        })

    def tearDown(self):
        self.tmp.cleanup()

    def apply(self, data):
        return warp.apply_state(self.env, data, provider=fake_provider,
                                no_restart=True)

    # ---- 状态默认值与 0600 ----
    def test_state_defaults_and_mode(self):
        st = warp.load_state(self.env)
        self.assertTrue(st["fail_open"])
        self.assertTrue(st["landing_failover"])   # 默认开（但开启报错）
        self.assertTrue(st["auto_install"])
        self.assertEqual(st["marked_nodes"], [])
        self.assertEqual(st["landing_nodes"], {})
        warp.save_state(self.env, st)
        mode = stat.S_IMODE(os.stat(self.env.state_path).st_mode)
        self.assertEqual(mode, 0o600)

    def test_status_not_installed_hint_no_owned_config(self):
        d = warp.status_data(self.env)
        self.assertFalse(d["installed"])
        self.assertTrue(any("未安装" in w for w in d["warnings"]))
        self.assertFalse(self.env.feeder_config.exists())
        self.assertFalse(d["landing_failover_supported"])

    # ---- ensure 自动安装关 -> WARP_NOT_INSTALLED 不假成功 ----
    def test_ensure_auto_install_off_errors(self):
        st = warp.load_state(self.env)
        st["auto_install"] = False
        warp.save_state(self.env, st)
        with self.assertRaises(warp.WarpError) as cm:
            warp.ensure(self.env)
        self.assertEqual(cm.exception.code, "WARP_NOT_INSTALLED")
        self.assertEqual(cm.exception.rc, 7)

    def test_ensure_env_off_errors_and_mark_no_mutation(self):
        env = warp.Env({**self.env.e, "HY2_WARP_AUTO_INSTALL": "0"})
        args = type("A", (), {"action": "mark", "target": "nodeA",
                              "value": "on", "no_restart": True})()
        with self.assertRaises(warp.WarpError) as cm:
            warp.cmd_warp(env, args)
        self.assertEqual(cm.exception.code, "WARP_NOT_INSTALLED")
        self.assertEqual(warp.load_state(env)["marked_nodes"], [])
        self.assertNotIn("warp_feeder",
                         (self.etc / "nodeA.yaml").read_text())

    def test_ensure_installer_and_register(self):
        home = self.install / "warp-core-home"
        installer = pathlib.Path(self.tmp.name) / "install.sh"
        installer.write_text(
            "#!/bin/bash\nmkdir -p \"$WARP_CORE_HOME/bin\"\n"
            "cat > \"$WARP_CORE_HOME/bin/warp-core\" <<'EOS'\n"
            "#!/bin/bash\n"
            "case \"$1\" in\n"
            " capabilities) echo '{\"ok\":true,\"version\":\"0.3.2\",\"data\":{}}';;\n"
            " status) if [ -f \"$WARP_CORE_HOME/registered\" ]; then "
            "echo '{\"ok\":true,\"data\":{\"registered\":true}}'; "
            "else echo '{\"ok\":true,\"data\":{\"registered\":false}}'; fi;;\n"
            " register) touch \"$WARP_CORE_HOME/registered\"; "
            "echo '{\"ok\":true,\"data\":{}}';;\n"
            "esac\nEOS\nchmod +x \"$WARP_CORE_HOME/bin/warp-core\"\n")
        env = warp.Env({**self.env.e, "HY2_WARP_INSTALLER": str(installer)})
        d = warp.ensure(env)
        self.assertTrue(d["installed"] and d["registered"])
        self.assertTrue(d["installed_now"] and d["registered_now"])
        self.assertEqual(d["home"], str(home))

    # ---- landing-failover 开启明确报错 ----
    def test_landing_failover_on_unsupported(self):
        args = type("A", (), {"action": "landing-failover", "value": "on",
                              "target": "", "no_restart": True})()
        with self.assertRaises(warp.WarpError) as cm:
            warp.cmd_warp(self.env, args)
        self.assertEqual(cm.exception.code, "UNSUPPORTED")
        self.assertEqual(cm.exception.rc, 3)
        args.value = "off"
        rc, *_ = warp.cmd_warp(self.env, args)
        self.assertEqual(rc, 0)
        self.assertFalse(warp.load_state(self.env)["landing_failover"])

    # ---- 规则顺序: 落地 > 域名 > 标记 > 原 acl（v6护栏在 feeder） ----
    def test_rule_order_and_preserve_original(self):
        st = warp.load_state(self.env)
        st["marked_nodes"] = ["nodeA"]
        st["domains"] = ["example.com"]
        st["landing_nodes"] = {"nodeA": {"addr": "127.0.0.1:2080"}}
        self.apply(st)
        text = (self.etc / "nodeA.yaml").read_text()
        i_land = text.index("warp_landing(all)")
        i_dom = text.index("warp_feeder(suffix:example.com)")
        i_orig = text.index("reject(geoip:cn)")
        self.assertLess(i_land, i_dom)
        self.assertLess(i_dom, i_orig)
        self.assertIn("myproxy(suffix:video.example)", text)   # 原规则保留
        self.assertIn("name: myproxy", text)                   # 原出站保留
        self.assertLess(text.index("name: myproxy"),
                        text.index("name: warp_landing"))     # 不抢默认首项
        # 域名规则引用 feeder 出站（被落地遮蔽也必须存在，否则 acl 悬空）
        self.assertIn("name: warp_feeder", text)

    def test_marked_node_no_acl_cidr_guard_feeder_rejects_v6(self):
        # RN 真机: acl reject(ip:::/0) invalid CIDR 起不来; reject(::/0)
        # 对域名解析后匹配误杀有 AAAA 的域名。护栏只能在 feeder 内。
        st = warp.load_state(self.env)
        st["marked_nodes"] = ["nodeA"]
        st["domains"] = ["example.com"]
        self.apply(st)
        text = (self.etc / "nodeA.yaml").read_text()
        self.assertLess(text.index("warp_feeder(suffix:example.com)"),
                        text.index("warp_feeder(all)"))
        self.assertNotIn("::/0", text)
        self.assertIn("addr: 127.0.0.1:19093", text)
        feeder = json.loads((self.install / "warp-feeder.json").read_text())
        # FED-001/8: feeder+probe 两入站都拒 IPv6, fail-open 回直连不暴露 v6
        self.assertIn({"inbound": ["warp-feeder", "warp-probe"],
                       "ip_version": 6,
                       "action": "reject"}, feeder["route"]["rules"])
        # 未标记 default 只有域名规则，无 warp(all)
        dtext = (self.etc / "config.yaml").read_text()
        self.assertIn("warp_feeder(suffix:example.com)", dtext)
        self.assertNotIn("warp_feeder(all)", dtext)
        # 无原 acl/outbounds 的 nodeB: 域名规则 + direct(all) 兜底
        btext = (self.etc / "nodeB.yaml").read_text()
        self.assertLess(btext.index("warp_feeder(suffix:example.com)"),
                        btext.index("direct(all)"))

    def test_strip_owned_roundtrip_preserves_blank_lines(self):
        orig = 'listen: ":443"\n\n\n\n\nquic:\n  maxIdleTimeout: 30s\n'
        st = warp.default_state()
        st["marked_nodes"] = ["nodeA"]
        st["domains"] = ["example.com"]
        new = warp.apply_to_node_text(orig, "nodeA", st)
        self.assertIn("warp_feeder(all)", new)
        self.assertEqual(warp.strip_owned(new), orig)

    def test_feeder_config_fail_open_and_closed(self):
        st = warp.load_state(self.env)
        st["marked_nodes"] = ["nodeA"]
        cfg, _ = warp.build_feeder_config(st, fake_provider)
        tags = [o["tag"] for o in cfg["outbounds"]]
        self.assertIn("warp-fallback", tags)
        sel = next(o for o in cfg["outbounds"] if o["tag"] == "warp-fallback")
        self.assertEqual(sel["outbounds"], ["warp", "warp-direct-v4"])
        self.assertEqual(cfg["inbounds"][0]["type"], "socks")
        self.assertEqual(cfg["inbounds"][0]["listen_port"], 19093)
        self.assertEqual(cfg["route"]["rules"][1]["ip_version"], 6)
        self.assertEqual(cfg["route"]["rules"][1]["action"], "reject")
        self.assertEqual(cfg["dns"]["strategy"], "ipv4_only")
        st["fail_open"] = False
        cfg, _ = warp.build_feeder_config(st, fake_provider)
        self.assertNotIn("warp-fallback", [o["tag"] for o in cfg["outbounds"]])
        self.assertEqual(cfg["route"]["final"], "warp")

    def test_acl_rules_mode_legacy_block(self):
        (self.etc / "nodeB.yaml").write_text(
            'listen: ":9443"\nacl:\n  rules:\n'
            '    - outbound: direct\n      match: \'auth.id == "alice"\'\n')
        st = warp.load_state(self.env)
        st["marked_nodes"] = ["nodeB"]
        self.apply(st)
        text = (self.etc / "nodeB.yaml").read_text()
        self.assertIn("- legacy: |", text)
        self.assertLess(text.index("warp_feeder(all)"),
                        text.index('auth.id == "alice"'))
        # cleanup 后恢复
        warp.apply_state(self.env, warp.default_state(),
                         provider=fake_provider, no_restart=True)
        text = (self.etc / "nodeB.yaml").read_text()
        self.assertNotIn("warp_feeder", text)
        self.assertIn('auth.id == "alice"', text)

    def test_acl_file_mode_rejected_no_write(self):
        orig = 'listen: ":9443"\nacl:\n  file: /etc/hysteria/acl.txt\n'
        (self.etc / "nodeB.yaml").write_text(orig)
        st = warp.load_state(self.env)
        st["marked_nodes"] = ["nodeB"]
        with self.assertRaises(warp.WarpError):
            self.apply(st)
        self.assertEqual((self.etc / "nodeB.yaml").read_text(), orig)

    # ---- cleanup 恢复直连 + uninstall-check ----
    def test_cleanup_and_uninstall_check(self):
        st = warp.load_state(self.env)
        st["marked_nodes"] = ["nodeA"]
        st["domains"] = ["example.com"]
        self.apply(st)
        self.assertTrue(self.env.feeder_config.exists())
        args = type("A", (), {"action": "uninstall-check", "target": "",
                              "value": "", "no_restart": True})()
        with self.assertRaises(warp.WarpError) as cm:
            warp.cmd_warp(self.env, args)
        self.assertFalse(cm.exception.data["can_uninstall"])
        args.action = "cleanup"
        rc, _, _, d = warp.cmd_warp(self.env, args)
        self.assertEqual(rc, 0)
        text = (self.etc / "nodeA.yaml").read_text()
        self.assertNotIn("warp_feeder", text)
        self.assertIn("reject(geoip:cn)", text)      # 原 acl 恢复
        self.assertIn("name: myproxy", text)         # 原出站恢复
        self.assertFalse(self.env.feeder_config.exists())
        args.action = "uninstall-check"
        rc, _, _, d = warp.cmd_warp(self.env, args)
        self.assertTrue(d["can_uninstall"])

    def test_prune_deleted_node(self):
        st = warp.load_state(self.env)
        st["marked_nodes"] = ["nodeA"]
        st["landing_nodes"] = {"nodeA": {"addr": "127.0.0.1:2080"}}
        self.apply(st)
        (self.etc / "nodeA.yaml").unlink()
        d = warp.prune_node(self.env, "nodeA")
        self.assertTrue(d["pruned"])
        st = warp.load_state(self.env)
        self.assertEqual(st["marked_nodes"], [])
        self.assertEqual(st["landing_nodes"], {})

    def test_domain_validation(self):
        self.assertEqual(warp.normalize_domain("HTTPS://Example.COM/x"),
                         "example.com")
        for bad in ("1.2.3.4", "nodot", "-bad.com", ""):
            with self.assertRaises(warp.WarpError):
                warp.normalize_domain(bad)

    # ---- 客户端 listen 校验（python + 面板 shell 同规则）----
    def test_client_listen_validate(self):
        for good in ("127.0.0.1:1080", "0.0.0.0:26542", "[::1]:1080",
                     "localhost:8080", ":1080", "192.168.1.5:65535"):
            self.assertEqual(warp.validate_listen_addr(good), good)
        for bad in ("127.0.0.1:0", "127.0.0.1:65536", "127.0.0.1:abc",
                    "127.0.0.1", "http://127.0.0.1:1080", "a b:1080",
                    "127.0.0.1:1080/x", "[::1]1080", "", "host:12a"):
            with self.assertRaises(warp.WarpError, msg=bad):
                warp.validate_listen_addr(bad)

    def test_panel_listen_validate_shell(self):
        panel = (ROOT / "hy2-panel-b.sh").read_text()
        begin = panel.index("# >>> CLIENT_LISTEN_VALIDATE_BEGIN")
        end = panel.index("# <<< CLIENT_LISTEN_VALIDATE_END")
        fn = panel[begin:end]
        script = fn + """
for a in "127.0.0.1:1080" "[::1]:1080" ":1080" "localhost:8080"; do
  client_listen_validate "$a" || { echo "BAD-GOOD $a"; exit 1; }
done
for a in "127.0.0.1:0" "127.0.0.1:65536" "127.0.0.1:abc" "127.0.0.1" "a b:1080" ""; do
  client_listen_validate "$a" && { echo "BAD-BAD $a"; exit 1; }
done
echo SHELL_VALIDATE_OK
"""
        r = subprocess.run(["bash", "-c", script], capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("SHELL_VALIDATE_OK", r.stdout)
        # 导入流程写前校验 + 分隔提示在位
        self.assertIn("client_read_listen", panel)
        self.assertIn("本地代理监听 (socks5 / http)", panel)
        # 输错重输、EOF 中止不落盘（抽函数模拟菜单输入）
        begin = panel.index("client_read_listen()")
        end = panel.index("# 从 URI 或 yaml 导入节点到客户端")
        helpers = panel[panel.index("# >>> CLIENT_LISTEN_VALIDATE_BEGIN"):
                        panel.index("# <<< CLIENT_LISTEN_VALIDATE_END")]
        script = ("print_error(){ echo \"ERR $1\" >&2; }\n" + helpers
                  + panel[begin:end] + """
v=""
printf 'bad-addr\\n127.0.0.1:1080\\n' | { client_read_listen "socks5: " "127.0.0.1:26542" v && echo "GOT=$v"; }
printf '' | { client_read_listen "socks5: " "127.0.0.1:26542" v && echo SHOULD_NOT || echo EOF_ABORT; }
""")
        r = subprocess.run(["bash", "-c", script], capture_output=True,
                           text=True, timeout=30)
        self.assertIn("GOT=127.0.0.1:1080", r.stdout, r.stdout + r.stderr)
        self.assertIn("EOF_ABORT", r.stdout)


    def test_feeder_singbox_catmi_layout_probe(self):
        # catmi 布局: <catmi>/hy2 安装根旁 <catmi>/sing-box/sing-box 不在 PATH 也能找到
        catmi = pathlib.Path(self.tmp.name) / "catmi"
        sb = catmi / "sing-box" / "sing-box"
        sb.parent.mkdir(parents=True)
        sb.write_text("#!/bin/sh\n")
        sb.chmod(0o755)
        env = warp.Env({"HY2_WARP_INSTALL_ROOT": str(catmi / "hy2"),
                        "PATH": "/nonexistent"})
        self.assertEqual(warp.singbox_binary(env), str(sb))
        # 显式 env 优先且坏路径不回退假成功
        env2 = warp.Env({"HY2_WARP_INSTALL_ROOT": str(catmi / "hy2"),
                         "HY2_WARP_SINGBOX_BIN": "/nonexistent/sing-box",
                         "PATH": "/nonexistent"})
        self.assertIsNone(warp.singbox_binary(env2))

    def test_panel_proxy_and_switch_listen_guards(self):
        panel = (ROOT / "hy2-panel-b.sh").read_text()
        # 代理设置: 输错重输/纯端口补host/EOF取消; 切换: 坏 listen 拒绝不覆盖
        self.assertIn("client_read_proxy_listen", panel)
        self.assertIn("client_node_listen_check", panel)
        begin = panel.index("# >>> CLIENT_LISTEN_VALIDATE_BEGIN")
        end = panel.index("# 从 URI 或 yaml 导入节点到客户端")
        script = ("print_error(){ echo \"ERR $1\" >&2; }\n" + panel[begin:end] + """
v=""
printf '0\\nbad\\n26599\\n' | { client_read_proxy_listen "http: " "127.0.0.1:26543" "127.0.0.1" v && echo "GOT=$v"; }
printf '0\\n0\\n0\\n' | { client_read_proxy_listen "http: " "127.0.0.1:26543" "127.0.0.1" v && echo SHOULD_NOT || echo RETRY_ABORT; }
printf '' | { client_read_proxy_listen "http: " "127.0.0.1:26543" "127.0.0.1" v && echo SHOULD_NOT || echo EOF_ABORT; }
printf 'socks5:\\n  listen: 127.0.0.1:26542\\nhttp:\\n  listen: 127.0.0.1:0\\n' > /tmp/hy2-bad-node.yaml
client_node_listen_check /tmp/hy2-bad-node.yaml && echo SHOULD_NOT || echo SWITCH_REJECT
printf 'socks5:\\n  listen: 127.0.0.1:26542\\nhttp:\\n  listen: 127.0.0.1:26543\\n' > /tmp/hy2-good-node.yaml
client_node_listen_check /tmp/hy2-good-node.yaml && echo SWITCH_OK
""")
        r = subprocess.run(["bash", "-c", script], capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        for marker in ("GOT=127.0.0.1:26599", "RETRY_ABORT", "EOF_ABORT",
                       "SWITCH_REJECT", "SWITCH_OK"):
            self.assertIn(marker, r.stdout, r.stdout + r.stderr)

    # ---- warp_egress 修复 ----
    def test_warp_egress_fail_open_default_and_merge(self):
        self.assertEqual(
            inspect.signature(we.apply_mark).parameters["fail_mode"].default,
            "open")
        cfg = {"outbounds": [{"name": "mine", "type": "socks5"}],
               "acl": {"inline": ["reject(geoip:cn)"]}}
        frag = {"outbound": {"outbounds": [{"name": "warp", "type": "socks5",
                                            "socks5": {"addr": "127.0.0.1:1"}}]},
                "route": {"acl": {"inline": ["warp(all)"]}}}
        out = we.apply_mark(cfg, "n1", "warp", provider=lambda k: frag[k])
        self.assertEqual([o["name"] for o in out["outbounds"]],
                         ["mine", "warp"])          # 原首项不被抢
        self.assertEqual(out["acl"]["inline"],
                         ["warp(all)", "reject(geoip:cn)"])  # 合并前置保留原 acl

    # ---- hy2-cli 转发 + capabilities 登记（伪根）----
    def test_cli_warp_status_and_capabilities(self):
        env = {**os.environ, "HY2_ROOT": self.tmp.name,
               "HY2_WARP_FEEDER_MODE": "off", "PATH": "/usr/bin:/bin"}
        # 伪根节点目录
        etc = pathlib.Path(self.tmp.name) / "etc/hysteria"
        etc.mkdir(parents=True)
        (etc / "config.yaml").write_text(NODE)
        r = subprocess.run(["bash", str(ROOT / "hy2-panel-b.sh"), "warp", "status",
                            "--json"], capture_output=True, text=True,
                           timeout=60, env=env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        doc = json.loads(r.stdout.strip().splitlines()[-1])
        self.assertTrue(doc["ok"])
        self.assertFalse(doc["data"]["installed"])
        r = subprocess.run(["bash", str(ROOT / "hy2-panel-b.sh"), "capabilities",
                            "--json"], capture_output=True, text=True,
                           timeout=60, env=env)
        doc = json.loads(r.stdout.strip().splitlines()[-1])
        cmds = doc["data"]["commands"]
        self.assertIn("warp.mark", cmds)
        self.assertFalse(cmds["warp.landing-failover"]["supported"])
        r = subprocess.run(["bash", str(ROOT / "hy2-panel-b.sh"), "warp",
                            "landing-failover", "on", "--json"],
                           capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(r.returncode, 3)
        self.assertFalse(json.loads(r.stdout.strip())["ok"])

    # ---- 重装/更新后标记自动恢复 (reconcile, 2.3.9) ----
    def test_reconcile_no_state_and_pending_noop(self):
        d = warp.reconcile(self.env, provider=fake_provider)
        self.assertFalse(d["active"]); self.assertFalse(d["reconciled"])
        st = warp.default_state(); st["pending_nodes"] = ["nodeA"]
        warp.save_state(self.env, st)
        d = warp.reconcile(self.env, provider=fake_provider)
        self.assertFalse(d["active"])
        self.assertEqual(d["pending_nodes"], ["nodeA"])  # 待定不被擅自启用
        self.assertNotIn("warp_feeder",
                         (self.etc / "nodeA.yaml").read_text())

    def test_reconcile_heals_marked_after_reinstall(self):
        # 模拟重装前: nodeA 已标记、ACL 已注入、feeder 配置在
        st = warp.default_state(); st["marked_nodes"] = ["nodeA"]
        self.apply(st)
        self.assertIn("warp_feeder(all)",
                      (self.etc / "nodeA.yaml").read_text())
        # 模拟覆盖安装后 ACL 被还原/feeder 没起 (mode=off 恒未运行):
        # reconcile 应按 warp.json 把 ACL 重注入, 标记不丢
        (self.etc / "nodeA.yaml").write_text(
            NODE.replace('":443"', '":8443"'))
        env = warp.Env({**self.env.e, "HY2_WARP_AUTO_INSTALL": "0"})
        d = warp.reconcile(env, provider=fake_provider, no_restart=True)
        self.assertTrue(d["healed"]); self.assertEqual(d["marked_nodes"],
                                                       ["nodeA"])
        self.assertIn("warp_feeder(all)",
                      (self.etc / "nodeA.yaml").read_text())
        self.assertEqual(warp.load_state(env)["marked_nodes"], ["nodeA"])

    def test_install_sh_hooks_reconcile_and_preserves_state(self):
        text = (ROOT / "install.sh").read_text()
        self.assertIn("warp reconcile", text)
        self.assertIn('"$HY2_INSTALL_ROOT/warp.json"', text)
        # 覆盖安装只清程序项, 不删 warp 状态/账号/节点配置
        for keep in ("warp.json", "warp-core-home", "warp-feeder.json"):
            self.assertNotIn(f"rm -rf \"$HY2_INSTALL_ROOT/{keep}", text)
            self.assertNotIn(f"rm -f \"$HY2_INSTALL_ROOT/{keep}", text)


if __name__ == "__main__":
    unittest.main()

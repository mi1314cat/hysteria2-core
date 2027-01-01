#!/usr/bin/env python3
"""HY2 分享 ttl 字段 + set-endpoint 不支持声明的回归测试。

ttl 部分只做静态断言：src/share_client.py 含自动安装的 shell 管道，
测试里绝不执行/导入它。Share-Service API 的字段是 ttl（秒），
ttl_seconds 是未知字段会被服务端忽略，导致链接变永久。
"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class TestShareTtlField(unittest.TestCase):
    def test_create_body_uses_ttl_seconds_field_name_ttl(self):
        src = (ROOT / "src" / "share_client.py").read_text(encoding="utf-8")
        self.assertIn('"ttl": a.ttl', src)
        self.assertNotIn('"ttl_seconds":', src)
        self.assertIn('default=86400', src)  # --ttl 单位秒，默认 24h


class TestSetEndpointUnsupported(unittest.TestCase):
    def run_hy2_cli(self, *args):
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "HY2_ROOT": tmp}
            return subprocess.run(
                ["bash", str(ROOT / "hy2-panel-b.sh"), *args],
                capture_output=True, text=True, env=env, timeout=60)

    def test_set_endpoint_exit3_unsupported(self):
        p = self.run_hy2_cli("server", "node", "set-endpoint", "--name", "n1",
                          "--server", "tunnel.example.com",
                          "--sni", "tunnel.example.com", "--port", "443",
                          "--json")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        payload = json.loads(p.stdout)
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["code"], "UNSUPPORTED")
        self.assertIn("UDP", payload["message"])

    def test_capabilities_declares_set_endpoint_false(self):
        p = self.run_hy2_cli("capabilities", "--json")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        payload = json.loads(p.stdout)
        cmds = payload["data"]["commands"]
        entry = cmds["server.node.set-endpoint"]
        self.assertFalse(entry["supported"])
        self.assertIn("UDP", entry["reason"])


if __name__ == "__main__":
    unittest.main()

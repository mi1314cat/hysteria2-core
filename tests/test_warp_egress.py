import importlib.util, pathlib, unittest
p=pathlib.Path(__file__).parent.parent/"tools"/"warp_egress.py"
spec=importlib.util.spec_from_file_location("we",p); we=importlib.util.module_from_spec(spec); spec.loader.exec_module(we)
FRAG={
 "sing-box":{"outbound":{"endpoints":[{"type":"wireguard","tag":"warp"}]},
             "route":{"route":{"rules":[{"inbound":["n1"],"outbound":"warp"}]}}},
 "xray":{"outbound":{"protocol":"wireguard","tag":"warp"},
         "route":{"routing":{"rules":[{"type":"field","inboundTag":["n1"],"outboundTag":"warp"}]}}},
 "mihomo":{"outbound":"proxies:\n  - name: warp\n    type: wireguard\n",
           "route":"rules:\n  - IN-NAME,n1,warp\n"},
 "hy2":{"outbound":{"outbounds":[{"name":"warp","type":"socks5","socks5":{"addr":"127.0.0.1:40001"}}]},
        "route":{"acl":{"inline":["warp(all)"]}}},
}
class T(unittest.TestCase):
    def test_warp_mark(self):
        cfg="rules:\n  - MATCH,DIRECT\n" if we.KERNEL=="mihomo" else {}
        out=we.apply_mark(cfg,"n1","warp",provider=lambda k: FRAG[we.KERNEL][k])
        s=str(out); self.assertIn("warp",s)
    def test_bad_egress(self):
        with self.assertRaises(ValueError): we.parse_egress("bogus")
    def test_landing_parse(self):
        self.assertEqual(we.parse_egress("landing:hk"),("landing","hk"))
if __name__=="__main__": unittest.main()

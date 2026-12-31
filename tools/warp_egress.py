#!/usr/bin/env python3
"""WARP egress marking (test version). Calls warp-core CLI gen; no WARP logic here.
Node egress: direct | warp | landing:<tag>. Priority landing > warp > direct.
Usage: warp_egress.py --inbound-tag TAG --egress warp [--warp-core BIN] < config.json
Mihomo: stdin/stdout YAML text. Others: JSON.
"""
import argparse, json, subprocess, sys
KERNEL = "hy2"
PRIORITY = {"landing": 0, "warp": 1, "direct": 2}
def parse_egress(v):
    if v.startswith("landing:"): return "landing", v.split(":",1)[1]
    if v in ("warp","direct"): return v, "landing"
    raise ValueError(f"bad egress: {v}")
def wc_fragment(kind, inbound_tag, egress, landing_tag, warp_core, fail_mode="open"):
    cmd=[warp_core,"gen",kind,"--kernel",KERNEL,"--json","--fail-mode",fail_mode]
    if kind=="route": cmd+=["--inbound-tag",inbound_tag,"--egress",egress,"--landing-tag",landing_tag]
    r=subprocess.run(cmd,capture_output=True,text=True,timeout=30)
    if r.returncode!=0: raise RuntimeError(f"warp-core gen {kind} failed: {r.stdout} {r.stderr}")
    return json.loads(r.stdout)["data"]["fragment"]
def apply_mark(config, inbound_tag, egress_value, warp_core="warp-core", fail_mode="open", provider=None):
    egress, landing_tag = parse_egress(egress_value)
    get = provider or (lambda kind: wc_fragment(kind,inbound_tag,egress,landing_tag,warp_core,fail_mode))
    if KERNEL=="mihomo":
        text=config
        if egress=="warp" and "name: warp" not in text:
            frag=get("outbound"); proxies=frag.split("proxies:\n",1)[1]
            text=text.replace("rules:", "proxies:\n"+proxies+"rules:",1) if "proxies:" not in text else text
        rule=get("route")
        lines=[l for l in rule.splitlines() if "IN-NAME" in l]
        if lines and lines[0].strip() not in text:
            text=text.replace("  - MATCH,", lines[0]+"\n  - MATCH,",1) if "  - MATCH," in text else text.rstrip()+"\n"+lines[0]+"\n"
        return text
    cfg=json.loads(json.dumps(config))
    if egress=="warp":
        frag=get("outbound")
        if KERNEL=="sing-box":
            eps=cfg.setdefault("endpoints",[])
            for e in frag.get("endpoints",[]):
                if e["tag"] not in [x.get("tag") for x in eps]: eps.append(e)
        elif KERNEL=="xray":
            obs=cfg.setdefault("outbounds",[])
            if frag["tag"] not in [x.get("tag") for x in obs]: obs.append(frag)
        elif KERNEL=="hy2":
            # 保留原 outbounds 顺序（首项是默认出站），warp 追加末尾不抢默认
            cfg["outbounds"]=[o for o in cfg.get("outbounds",[]) if o.get("name")!="warp"]+frag["outbounds"]
    route=get("route")
    if KERNEL=="sing-box":
        rules=cfg.setdefault("route",{}).setdefault("rules",[])
        for r in route["route"]["rules"]:
            if r not in rules: rules.append(r)
    elif KERNEL=="xray":
        rules=cfg.setdefault("routing",{}).setdefault("rules",[])
        for r in route["routing"]["rules"]:
            if r not in rules: rules.append(r)
    elif KERNEL=="hy2":
        # 合并前置：拥有规则排前，原 acl.inline 保留其后，不覆盖
        owned=list((route.get("acl") or {}).get("inline") or [])
        orig=list(((config.get("acl") or {}).get("inline")) or [])
        merged=owned+[r for r in orig if r not in owned]
        acl=dict(config.get("acl") or {}); acl["inline"]=merged
        cfg["acl"]=acl
    return cfg
def main():
    ap=argparse.ArgumentParser(); ap.add_argument("--inbound-tag",required=True)
    ap.add_argument("--egress",required=True); ap.add_argument("--warp-core",default="warp-core")
    ap.add_argument("--fail-mode",default="open",choices=["open","closed"]); a=ap.parse_args()
    raw=sys.stdin.read()
    cfg=raw if KERNEL=="mihomo" else json.loads(raw)
    out=apply_mark(cfg,a.inbound_tag,a.egress,a.warp_core,a.fail_mode)
    print(out if isinstance(out,str) else json.dumps(out,ensure_ascii=False,indent=2))
if __name__=="__main__": main()

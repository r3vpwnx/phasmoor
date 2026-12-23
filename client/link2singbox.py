#!/usr/bin/env python3
"""Convert a Phasmoor / VLESS + Reality link into a sing-box client config (TUN mode).

Private mode: DNS over TCP through the tunnel, UDP allowed.
Anonymous mode (gl=anon): FakeIP DNS, so domain names travel to the server and Tor resolves them at the exit;
no real DNS query ever leaves the machine.

  link2singbox.py 'vless://...' [--api-secret S] [--log FILE] [--tun gl0] > client.json
"""
import argparse, json, os, sys
from urllib.parse import urlsplit, parse_qs, unquote


def parse(link: str) -> dict:
    u = urlsplit(link.strip())
    if u.scheme != "vless":
        raise ValueError("not a vless:// link")
    q = {k: v[0] for k, v in parse_qs(u.query).items()}
    if q.get("security") != "reality":
        raise ValueError("only Reality links are supported")
    for k in ("pbk", "sni"):
        if not q.get(k):
            raise ValueError(f"link is missing {k}")
    mode = q.get("pm", q.get("gl", "private"))
    if mode not in ("anon", "private"):
        raise ValueError(f"unknown mode gl={mode}")
    return {"uuid": unquote(u.username or ""), "host": u.hostname, "port": u.port or 443, "sni": q["sni"],
            "pbk": q["pbk"], "sid": q.get("sid", ""), "fp": q.get("fp", "chrome"),
            "flow": q.get("flow", "xtls-rprx-vision"), "mode": mode, "name": unquote(u.fragment or "phasmoor")}


def config(p: dict, api_secret: str, log: str | None, tun: str = "gl0") -> dict:
    proxy = {"type": "vless", "tag": "proxy", "server": p["host"], "server_port": p["port"], "uuid": p["uuid"],
             "flow": p["flow"],
             "tls": {"enabled": True, "server_name": p["sni"], "utls": {"enabled": True, "fingerprint": p["fp"]},
                     "reality": {"enabled": True, "public_key": p["pbk"], "short_id": p["sid"]}}}
    if p["mode"] == "anon":
        # sing-box does not accept FakeIP as the default server, so the default is DNS through the tunnel
        # (and so through Tor), used only for record types FakeIP cannot answer; A/AAAA always get a fake address.
        dns = {"servers": [{"type": "tcp", "tag": "remote", "server": "1.1.1.1", "detour": "proxy"},
                           {"type": "fakeip", "tag": "fakeip", "inet4_range": "198.18.0.0/15"}],
               "rules": [{"query_type": ["A", "AAAA"], "server": "fakeip"}],
               "final": "remote", "strategy": "ipv4_only"}
    else:
        dns = {"servers": [{"type": "tcp", "tag": "remote", "server": "1.1.1.1", "detour": "proxy"}],
               "strategy": "ipv4_only"}
    route_rules = [{"action": "sniff"}, {"protocol": "dns", "action": "hijack-dns"}]
    if p["mode"] == "anon":
        route_rules.append({"network": "udp", "action": "reject"})     # Tor carries TCP only: fail fast, never leak
    return {
        "log": {"level": "warn", **({"output": log} if log else {})},
        "dns": dns,
        "inbounds": [{"type": "tun", "tag": "tun-in", "interface_name": tun, "address": ["172.19.0.1/30"],
                      "auto_route": True, "strict_route": True, "stack": "system"}],
        "outbounds": [proxy, {"type": "direct", "tag": "direct"}],
        "route": {"rules": route_rules, "final": "proxy", "auto_detect_interface": True,
                  "default_domain_resolver": "remote"},
        "experimental": {"clash_api": {"external_controller": "127.0.0.1:9090", "secret": api_secret},
                         **({"cache_file": {"enabled": True, "store_fakeip": False}} if p["mode"] == "anon" else {})},
    }


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("link")
    ap.add_argument("--api-secret", default=os.urandom(16).hex())
    ap.add_argument("--log")
    ap.add_argument("--tun", default="gl0")
    ap.add_argument("--info", action="store_true", help="print the parsed link instead of a config")
    a = ap.parse_args()
    try:
        p = parse(a.link)
    except ValueError as e:
        sys.exit(f"error: {e}")
    print(json.dumps(p if a.info else config(p, a.api_secret, a.log, a.tun), indent=2))

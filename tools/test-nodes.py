#!/usr/bin/env python3
"""Test VLESS + Reality links for real: one throwaway, unprivileged sing-box per link (SOCKS on 127.0.0.1, no TUN,
no route changes), then fetch through it: exit IP/country, time to first byte, 2 MB download speed.

  test-nodes.py [--singbox PATH] [--jobs 4] links.txt|nodes.json|-
"""
import argparse, json, os, socket, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlsplit, parse_qs, unquote


def parse(link):
    u = urlsplit(link.strip())
    q = {k: v[0] for k, v in parse_qs(u.query).items()}
    if u.scheme != "vless":
        raise ValueError("not vless")
    t = q.get("type", "tcp")
    out = {"type": "vless", "tag": "proxy", "server": u.hostname, "server_port": u.port or 443,
           "uuid": unquote(u.username or ""), "packet_encoding": "xudp"}
    if q.get("flow"):
        out["flow"] = q["flow"]
    sec = q.get("security", "none")
    if sec in ("reality", "tls"):
        tls = {"enabled": True, "server_name": q.get("sni") or u.hostname,
               "utls": {"enabled": True, "fingerprint": q.get("fp") or "chrome"}}
        if sec == "reality":
            tls["reality"] = {"enabled": True, "public_key": q.get("pbk", ""), "short_id": q.get("sid", "")}
        if q.get("alpn"):
            tls["alpn"] = q["alpn"].split(",")
        out["tls"] = tls
    if t == "ws":
        out["transport"] = {"type": "ws", "path": q.get("path", "/"), "headers": {"Host": q.get("host", "")} if q.get("host") else {}}
    elif t == "grpc":
        out["transport"] = {"type": "grpc", "service_name": q.get("serviceName", "")}
    elif t in ("http", "h2"):
        out["transport"] = {"type": "http", "path": q.get("path", "/")}
    elif t not in ("tcp", "raw"):
        raise ValueError(f"transport {t} not handled")
    return out, {"name": unquote(u.fragment or ""), "security": sec, "type": t, "host": f"{u.hostname}:{u.port}"}


def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


def curl(port, url, extra=()):
    r = subprocess.run(["curl", "-s", "-m", "25", "--socks5-hostname", f"127.0.0.1:{port}", *extra, url],
                       capture_output=True, text=True)
    return r.returncode, r.stdout


def test(singbox, link):
    try:
        ob, meta = parse(link)
    except Exception as e:
        return {"link": link, "ok": False, "error": f"unsupported: {e}"}
    port = free_port()
    cfg = {"log": {"level": "error"}, "inbounds": [{"type": "mixed", "listen": "127.0.0.1", "listen_port": port}],
           "outbounds": [ob], "route": {"final": "proxy"}}
    d = tempfile.mkdtemp(dir=os.environ.get("TMPDIR"))
    path = os.path.join(d, "c.json")
    json.dump(cfg, open(path, "w"))
    res = {**meta, "link": link}
    chk = subprocess.run([singbox, "check", "-c", path], capture_output=True, text=True)
    if chk.returncode:
        return {**res, "ok": False, "error": "config: " + (chk.stderr or chk.stdout).strip()[-200:]}
    p = subprocess.Popen([singbox, "run", "-c", path], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    try:
        time.sleep(1.2)
        t0 = time.time()
        rc, out = curl(port, "https://api.country.is/")
        if rc != 0:
            return {**res, "ok": False, "error": f"no traffic through the node (curl rc {rc})"}
        res["ttfb_ms"] = int((time.time() - t0) * 1000)
        try:
            j = json.loads(out); res["exit_ip"], res["country"] = j.get("ip"), j.get("country")
        except ValueError:
            res["exit_ip"] = out[:40]
        rc, out = curl(port, "https://speed.cloudflare.com/__down?bytes=2000000", ("-o", "/dev/null", "-w", "%{speed_download}"))
        res["speed_kBps"] = int(float(out or 0) / 1024) if rc == 0 else 0
        res["ok"] = True
        return res
    finally:
        p.terminate()
        try:
            p.wait(3)
        except subprocess.TimeoutExpired:
            p.kill()
        subprocess.run(["rm", "-rf", d])


def read_links(src):
    data = sys.stdin.read() if src == "-" else open(src).read()
    if src.endswith(".json"):
        return [n["link"] for n in json.loads(data)]
    return sorted({l.strip() for l in data.split() if l.strip().startswith("vless://")})


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("--singbox", default="sing-box")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    links = read_links(a.src)
    with ThreadPoolExecutor(a.jobs) as ex:
        results = list(ex.map(lambda l: test(a.singbox, l), links))
    for r in sorted(results, key=lambda r: (not r["ok"], r.get("ttfb_ms", 1e9))):
        if r["ok"]:
            print(f"OK    {r.get('ttfb_ms'):>5} ms  {r.get('speed_kBps', 0):>6} KB/s  exit {r.get('exit_ip')} ({r.get('country')})  "
                  f"[{r['security']}/{r['type']}] {r['name']}  {r['host']}")
        else:
            print(f"FAIL  {r.get('error')}  [{r.get('security', '?')}/{r.get('type', '?')}] {r.get('name', '')}  {r.get('host', '')}")
    json.dump(results, open(os.environ.get("OUT", "/dev/null"), "w"), indent=1)

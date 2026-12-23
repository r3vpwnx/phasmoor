# Phase 0 spike: results (2026-12-23)

Lab: one box (pwn, Kali rolling, kernel 6.19), two network namespaces. `gl-srv` plays the VPS (Xray + Tor, internet through host NAT). `gl-cli` plays the user on a censored network: its only reachable address is the server (10.77.0.1:443), because the server namespace does not forward. Scripts: `spike/lab.sh`, `spike/gen.sh`, `spike/run.sh`. Raw output: `spike/results/<mode>/summary.txt`.

Versions: sing-box 1.14.11 (client, TUN mode), Xray 26.12.22 (server, VLESS + Reality, `xtls-rprx-vision`), Tor 0.4.9.16 (server side, from the Kali package, run unprivileged).

## Results

| Check | Private | Anonymous | Notes |
|---|---|---|---|
| Tunnel up, exit IP | PASS (server's public IP) | PASS (Tor exit; check.torproject.org `IsTor: true`) | |
| DNS through the tunnel | PASS | PASS | System resolver -> TUN -> DNS hijack -> DNS over TCP through the tunnel |
| UDP (non-DNS probe, NTP) | passes through (expected) | blocked (expected) | Tor carries TCP only; the server blackholes the anon user's UDP |
| IPv6 | blocked | blocked | |
| Throughput (10 MB) | 1.0 MB/s (earlier run 6.9 MB/s) | 0.6 MB/s | Lab uplink is Wi-Fi; numbers are indicative only |
| Live stats API | connection list OK; byte counters wrong (see finding 3) | connection list and per-second counters OK | |
| Tor circuit info | n/a | PASS, 17 built circuits with relay nicknames | Read from the server's control port (see finding 4) |
| Kill switch (core killed) | PASS: HTTPS and DNS blocked, TUN gone | PASS | |
| Leak capture (outbound packets on the uplink not to server:443, whole run) | **0 packets** | **0 packets** | |

Mode 3 (Tor-blocked sites: Tor first, then the server) was **not** tested: it needs a server reachable from Tor exits, which the lab server behind NAT is not. It needs one real VPS.

## Findings that change the design

1. **Kill switch: firewall plus IPv6 off.** A default-drop nftables output policy that allows only `lo`, the TUN interface and server:443 held in every test, including with the core killed. IPv6 must also be disabled on the uplink before the interface comes up; relying on the firewall alone for kernel-generated ICMPv6 is not enough. The privileged helper does both, and restores them on disconnect and at start-up after a crash.
2. **DNS hijack hides UDP.** sing-box answers DNS packets to any IP through its own DNS. Good for leaks, but the leak test must use a non-DNS UDP probe, or it reports UDP as open in Anonymous mode when it is not.
3. **Live speed must come from the TUN interface, not only the API.** With `xtls-rprx-vision` in Private mode, the sing-box API saw the connection but its byte counters stayed near zero while 10 MB downloaded. (The Vision flow likely moves the payload around the counted path.) The app will read `/sys/class/net/gl0/statistics/{rx,tx}_bytes` for speed and session totals, and use the API for the connection list and per-node data.
4. **Tor circuit view needs the server.** In Anonymous mode Tor runs on the server, so the desktop cannot see circuits by itself. Options: (a) the server exposes a small read-only status endpoint inside the tunnel (circuit relays and countries, NEWNYM), authenticated by the user's UUID; (b) show only "Tor verified" plus the exit IP and country. v1 does (b) and adds (a) in Phase 3.
5. **Tor DNS handling.** Tor warned that it received IP addresses instead of hostnames, because the client resolved names first (DNS over TCP to 1.1.1.1, through Tor). It works and does not leak to the ISP, but the better design for Anonymous mode is FakeIP on the client plus sniffed domains passed to the server, so Tor resolves names at the exit and no DNS query exists at all. Phase 1 change: Anonymous mode uses sing-box FakeIP, and the server keeps the domain (sniffing with `routeOnly: false`) when sending to Tor.
6. **Tor must run as its own user.** Tor refuses a root process with a data directory owned by another user, correctly. The server installer creates a dedicated `phasmoor-tor` user and directory (0700).
7. **Config formats move.** Xray 26.12 removed the old `settings.servers` form of the SOCKS outbound. Pin core versions, and have the config generator validate (`xray run -test`, `sing-box check`) before every start. The app shows a clear error, never a silent failure.
8. **Tor reachability from this network.** Tor bootstrapped directly from the lab's network, but check.torproject.org was unreachable without the tunnel. In places that block Tor relays, the server-side Tor in Anonymous mode avoids the problem, because the client never talks to Tor directly. This is the main selling point of Anonymous mode.

## Next (Phase 1, Server MVP)

- `install.sh`: Debian/Ubuntu, pinned Xray + Tor, dedicated tor user, VLESS + Reality, users private/anon routed as in this spike, FakeIP-friendly sniffing for anon, firewall, QR output.
- `phasmoor-server status|add-user|revoke|rotate|update`.
- Re-run this spike's checks against the installer's output on a fresh VM, then on one real VPS (adds Mode 3).

---

# Phase 1 (Server MVP): test results, 2026-12-23

Target: a fresh Debian 12 genericcloud VM (QEMU/KVM, cloud-init, 1.5 GB RAM), like a new VPS. The client checks ran from a namespace that could reach only the VM's tcp/443 (`server/test/client-check.sh`), with the client config produced from the printed link by `client/link2singbox.py`.

| Test | Result |
|---|---|
| `sudo bash install.sh --address ... --user alice --mode anon` on the fresh VM | Installed in 145 s: packages, Xray (checksum verified), dedicated Tor instance, firewall (SSH + 443 only), first user, link + QR |
| `phasmoor-server status` | xray active, listening, tor active, bootstrap 100%, firewall on |
| Anonymous user (alice) | Exit is a Tor exit (`IsTor: true`); DNS is FakeIP (`198.18.x`), so names are resolved by Tor at the exit; UDP blocked; private addresses blocked by the server; 2.1 MB/s; kill switch held; 0 leaked packets |
| Private user (bob) | Exit is the server; DNS through the tunnel; UDP works; private addresses blocked; 6.9 MB/s; kill switch held; 0 leaked packets |
| `revoke bob` | bob's link stops working |
| `rotate` | old link stops working, new link works |
| `--uninstall`, then a fresh install on the same VM | uninstall leaves no service, file, listener, firewall table or user; reinstall works |

Bugs found and fixed during the run:
1. The kill-switch rules in the test harness had an nftables syntax error and the harness did not check that they loaded, so one run had no kill switch and leaked DNS when the core was stopped. The harness now refuses to test unless the drop policy is confirmed active. **The desktop helper gets the same rule: if the kill switch cannot be confirmed, do not connect.**
2. Debian keeps the Tor instance's control cookie at `/run/tor-instances/<name>/control.authcookie`; status now reads that path.
3. `apply` waited for "active" only; Xray can be active before it has bound the port. It now waits for the listener too.
4. sing-box 1.14 does not accept FakeIP as the default DNS server and requires `route.default_domain_resolver`; the generator sets a tunnelled default resolver and uses FakeIP for A/AAAA only.

Not covered yet: Ubuntu 22.04/24.04 and arm64 runs, a real VPS (needed for Mode 3), and a VM with ufw already active.

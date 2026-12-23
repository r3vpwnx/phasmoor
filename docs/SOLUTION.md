# Phasmoor: solution document

Working name: **Phasmoor**. A desktop app plus a one-command server installer that gets a normal user from "I have nothing" to "I am connected through VLESS and Tor, and the app proves there are no leaks" in under ten minutes, without editing a config file.

Owner: r3vpwnx
Status: design, v0.1 (2026-12-23)
License: MIT (Phasmoor code). Bundled and downloaded components keep their own licenses: see THIRD_PARTY_NOTICES.md.

---

## 1. The problem

V2Ray-family protocols (VMess, VLESS, Reality) are among the strongest tools against censorship and ISP inspection, and Tor is the strongest tool for anonymity. Today, using them together means:

- choosing between a dozen cores, panels and clients with overlapping names (V2Ray, Xray, sing-box, v2rayN, NekoBox, Hiddify, 3x-ui, Marzban);
- hand-editing JSON with UUIDs, short IDs, public keys, SNI, fingerprints and routing rules;
- working out on your own which order of "VLESS then Tor" or "Tor then VLESS" gives you what you actually want;
- no feedback: nothing tells you whether DNS, WebRTC, UDP or IPv6 is leaking around the tunnel.

Most guides blur three different goals: **getting past censorship**, **hiding what you do from your ISP**, and **anonymity**. A mistake costs a normal user nothing visible until it costs them a lot.

## 2. What Phasmoor is

Two pieces that work together:

1. **Phasmoor Server**: one command on a fresh VPS installs and hardens Xray (VLESS + Reality) and Tor, and prints a QR code and a link.
2. **Phasmoor Desktop**: a GUI app with an icon in the top bar (Kali, Ubuntu, Debian first; Windows and macOS later). Paste the link or scan the QR code, choose what you want to protect against, press Connect. A live dashboard shows status, speed, time connected, data used, nodes and Tor circuits, and a built-in leak test turns the result green or red.

### Goals

- Anyone can install and use it: no terminal needed on the desktop, one copy-paste command on the server.
- The user picks a **goal**, not a protocol. The app picks the chain.
- **Fail closed**: if Tor or the tunnel is down, traffic stops; it never silently falls back to the open internet.
- Every claim the app makes is checked live (leak test, exit IP, Tor check).
- No telemetry, no accounts, no central servers run by the project.

### Non-goals (v1)

- Not a new protocol and not a fork of Xray, sing-box or Tor. Phasmoor drives existing, audited cores.
- Not a commercial VPN service; users bring their own server (or a server a friend shares with them).
- No mobile client in v1 (existing clients such as v2rayNG and Hiddify-Next can import Phasmoor links already).
- No promise of protection against a global passive adversary or a compromised endpoint. The app says so.

## 3. Modes (the user's choice, in plain words)

The first-run wizard and the main screen ask "What do you want?" and map the answer to a chain.

| Mode in the app | Plain-language promise | Chain | Who sees what |
|---|---|---|---|
| **Private** (default) | "My ISP and Wi-Fi owner cannot see or block what I do." | You -> VLESS+Reality -> your server -> internet | ISP sees TLS to an ordinary-looking site. Websites see your server's IP. Your server provider can link the server to you. Not anonymous. |
| **Anonymous** | "Websites cannot tell who I am, and my ISP cannot see that I use Tor." | You -> VLESS+Reality -> your server -> Tor -> internet | ISP sees ordinary TLS. Websites see a Tor exit. The server sees encrypted Tor traffic only. Works like a private, unlisted Tor bridge. |
| **Tor-blocked sites** | "Reach sites that block Tor, while keeping my real IP hidden." | You -> Tor -> VLESS -> your server -> internet | Sites see your server IP. Tor hides your real IP from the server. Your server is a fixed identity across sessions, so this is weaker than Anonymous; the app says so. |

Each mode card shows "Protects against" and "Does NOT protect against" in two short lists. Switching mode reconnects and reruns the leak test.

## 4. Desktop app

### 4.1 Top-bar icon (tray)

- Uses the StatusNotifierItem / AppIndicator standard, so it shows on the Kali Xfce panel (Status Tray plugin, present by default), KDE, and GNOME with the AppIndicator extension. The installer checks for the GNOME extension and offers to enable it.
- Icon states: grey = off, amber (animated) = connecting / building Tor circuit, green = connected and leak test passed, red = connected but a leak or error was found, or the kill switch is holding traffic.
- Hover tooltip: mode, exit country, live down/up speed.
- Menu: Connect / Disconnect, Mode (submenu), Node (submenu with latency), New Tor identity, Run leak test, Open dashboard, Quit.
- Desktop notifications on connect, disconnect, leak found, node change.

### 4.2 Dashboard (main window)

One screen, no tabs needed for daily use:

- **Status card**: big state indicator, mode, connected-for timer (live session time), exit IP and country flag, "Tor: verified" badge in Anonymous mode.
- **Live speed**: download and upload graphs (last 60 s), current and peak speed, data used this session and today.
- **Nodes**: list of servers from links or subscriptions, with latency (ms), last check, and a "best node" auto-select switch. Add by paste, QR (webcam or screenshot), or subscription URL.
- **Tor circuit** (Anonymous and Tor-blocked modes): the three relays of the current circuit with country and nickname, circuit age, "New identity" button.
- **Leak test** panel: IP, DNS, IPv6, WebRTC, UDP, each a green tick or red cross, with a "why this matters" line for any red item.
- **Kill switch** toggle (on by default) and "Start on login" / "Connect on start" switches.

Secondary screens: Settings, Logs (with one-click "copy redacted log" for bug reports), About (versions of sing-box and Tor, update status).

### 4.3 First-run wizard

1. Welcome: one paragraph on what the app does and does not do.
2. "Do you have a Phasmoor link?" Paste / Scan QR / Import subscription / "No, help me set up a server" (opens section 6.3).
3. Choose a mode (the three cards).
4. Connect, run the leak test, show the green result.
5. Offer "Start on login" and the tray tip.

Target: a new user connected in under 2 minutes once they have a link.

## 5. Desktop architecture

```
+--------------------------- Phasmoor Desktop ---------------------------+
|  UI (Tauri v2 webview: Svelte or React)   Tray (Tauri tray plugin, SNI) |
|          |  IPC (Tauri commands/events)                                 |
|  Core service (Rust)                                                    |
|   - profile store (encrypted at rest)   - mode -> config generator     |
|   - process supervisor (sing-box, tor)  - stats poller                  |
|   - leak tester                         - updater (signature-checked)  |
|          |  local only: Clash API (127.0.0.1), Tor control port         |
|  sing-box (bundled)  <---->  tor (bundled)                              |
|          |                                                              |
|  Privileged helper (phasmoor-helper, polkit): TUN device, routes,      |
|  nftables kill switch, DNS. The GUI itself never runs as root.          |
+-------------------------------------------------------------------------+
```

### 5.1 Technology choices

| Part | Choice | Why |
|---|---|---|
| App shell | **Tauri v2** (Rust backend, web UI) | Small binaries, native tray support on Linux/Windows/macOS, one codebase. |
| UI | Svelte (or React) + a chart library for live graphs | Fast to build a polished dashboard. |
| Proxy core | **sing-box** (bundled, pinned version) | Supports VLESS, VMess, Reality, TUN mode, outbound chaining (detour), and a local Clash-compatible API for live traffic and connection stats. |
| Tor | Official **tor** binary (bundled, pinned) | Run as a local client with a control port for circuit info and NEWNYM. |
| Privileges | Small Rust helper started through **polkit** | Only the helper touches TUN, routes and nftables. Clear, auditable boundary. |
| Packaging | **.deb** (Kali/Debian/Ubuntu) first, then AppImage, then Flatpak; MSI/DMG later | Kali users expect `apt install` or a .deb double-click. |

### 5.2 How the live numbers are produced

- Speed and data used: sing-box's local Clash-compatible API streams traffic counters; the core service turns them into per-second rates and session totals. The API listens on 127.0.0.1 only, with a random secret per session.
- Session time: started when the tunnel and (in Tor modes) the first circuit are both up.
- Node latency: sing-box URL tests through each node, run on demand and every few minutes while idle.
- Tor circuit: Tor control port (cookie auth, local only): circuit status, relay descriptors for country and nickname, NEWNYM for "New identity".
- Exit IP and country: fetched through the tunnel from a check endpoint (see 7.2), never directly.

### 5.3 Traffic capture: TUN by default

System-proxy mode misses apps that ignore proxy settings, which is a leak. Phasmoor uses **TUN mode** by default: all traffic goes into the tunnel, and the kill switch drops anything that tries to leave another way. A "proxy only" mode exists for advanced users and is labelled "may leak".

## 6. Server

### 6.1 One command

```
curl -fsSL https://get.phasmoor.example/install.sh -o install.sh
sha256sum install.sh   # compare with the value on the release page
sudo bash install.sh
```

(The real domain and signing method come with the first release; the script is also published in the repository and signed.)

The installer:

1. Checks the OS (Debian 12+/Ubuntu 22.04+ first), architecture, RAM, open ports.
2. Installs pinned Xray-core and Tor from verified sources; enables automatic security updates for the OS.
3. Configures **VLESS + Reality** on 443 with a sensible camouflage target and a fresh key pair, UUID and short IDs. No domain and no certificate are needed.
4. Configures Tor as a local client on the server with a SOCKS port bound to 127.0.0.1 only, and routes the "Anonymous" user's traffic to it. Exit traffic from the "Private" user goes straight out.
5. Locks the firewall down: only 443 (and SSH) open; Tor and admin ports bound to localhost.
6. Prints a `phasmoor://` link (standard `vless://` links too, for other clients) and a QR code in the terminal, plus a short "next steps" text.

### 6.2 Server management (no panel needed)

```
phasmoor-server status        # health, connected clients, Tor bootstrap
phasmoor-server add-user NAME # new link + QR for a friend/device
phasmoor-server revoke NAME
phasmoor-server rotate        # new Reality keys and short IDs
phasmoor-server update        # pinned, signature-checked updates
```

Optional, later: a small web status page bound to localhost, reached over SSH port forwarding only.

### 6.3 "Help me set up a server" (from the desktop app)

The desktop wizard asks for the VPS IP, SSH user and password or key, connects over SSH, shows the installer output live, and imports the resulting link automatically. The SSH credentials are used once and not stored unless the user ticks "remember".

## 7. Safety design (the part that has to be right)

### 7.1 Fail closed

- Kill switch on by default: nftables rules allow only the tunnel endpoint and loopback; everything else is dropped while Phasmoor is "on", including during reconnects and mode switches.
- In Tor modes, if Tor is not bootstrapped, nothing leaves. No fallback to Private mode without the user choosing it.
- IPv6: tunnelled or blocked, never left bare.
- DNS: always resolved through the tunnel (through Tor in Tor modes). The system resolver is replaced while connected and restored on disconnect or crash (the helper restores state on start-up too).
- UDP: Tor carries TCP only, so in Tor modes UDP and QUIC are blocked (browsers fall back to TCP). The UI explains why voice/video calls may not work in Anonymous mode.

### 7.2 Leak test

Built in, runs after every connect and on demand:

- Exit IP and country through the tunnel; in Tor modes, confirm the exit is a Tor exit (Tor Project's check service).
- DNS leak: resolve unique random names and see which resolver asked (needs a project-run or self-hosted test resolver; until then, use the user's own server as the authoritative resolver for a test zone).
- IPv6 and WebRTC: a local test page opened in the default browser reports any address that is not the exit.
- UDP: attempt an outbound UDP probe; it must fail in Tor modes.

The tray turns red and the dashboard explains any failure.

### 7.3 Honest wording

- The app never says "anonymous" in Private mode.
- Each mode shows what it does not protect against (browser fingerprinting, logging in to your own accounts, malware on the device, a compromised server).
- Anonymous mode recommends Tor Browser for browsing, because system-wide Tor does not fix browser fingerprinting.

### 7.4 Supply chain and local security

- Signed releases, reproducible builds where possible, pinned and checksum-verified sing-box and Tor binaries.
- Profiles (links contain keys) encrypted at rest with the OS keyring.
- No telemetry. Update checks can be turned off and go through the tunnel when connected.
- The local API and the Tor control port listen on loopback only, with per-session secrets.

## 8. Testing plan

All tests run in a lab (pwn), never against third-party networks.

| Test | How |
|---|---|
| Leak tests | Scripted VM with Wireshark/tcpdump on the host bridge: any packet that is not to the server IP while "on" is a failure. Run on connect, disconnect, mode switch, sing-box crash, Tor crash, network change (Wi-Fi drop), suspend/resume. |
| Censorship simulation | A lab router with nftables blocking public Tor relay IPs and known proxy ports, plus nDPI/Zeek to check whether Reality traffic is classified as anything other than ordinary TLS. |
| Usability | Five people who have never used V2Ray install and connect from a link with no help; target: all connected in under 5 minutes; every place they hesitate becomes a fix. |
| Packaging | Fresh Kali, Debian 12, Ubuntu 24.04 (Xfce, GNOME, KDE): install the .deb, icon appears, connect, uninstall leaves nothing behind. |

## 9. Roadmap

| Phase | Scope | Done when |
|---|---|---|
| **0. Spike** (1 week) | sing-box + Tor chain by hand for all three modes; kill switch rules; leak test script | Three modes pass the lab leak test from the command line |
| **1. Server MVP** | install.sh, add-user/revoke/rotate/status, QR output | Fresh VPS to working link in one command |
| **2. Desktop MVP** (Linux) | Tauri app, tray with states, connect/disconnect, three modes, kill switch, live speed and timer, node list, leak test, .deb | A non-technical user connects from a link on Kali in under 5 minutes |
| **3. Polish** | first-run wizard, Tor circuit view, "set up my server" over SSH, subscriptions, auto-best-node, notifications | Usability test passes |
| **4. Release** | signed packages, docs site, threat-model page, security audit request (e.g. a free audit programme for open-source privacy tools) | v1.0 tag |
| **5. Later** | Windows and macOS builds, Flatpak, VMess+WS+TLS behind a CDN as a fallback when Reality is blocked, Snowflake/WebTunnel as Tor fallbacks | - |

## 10. Risks

- **Moving target**: censors adapt and Xray/Reality evolve. Pin versions, track upstream, keep the server rotate command easy.
- **User harm from bugs**: a leak can endanger users in censored countries. Fail-closed defaults, the leak test and honest wording are release blockers, not features.
- **Abuse reports to the user's VPS** in Private mode (their server IP is the visible exit). Document provider choice and the Anonymous mode trade-off.
- **Maintenance load**: keep the scope narrow (one core, one Tor, three modes) and reuse existing clients' link formats so other apps keep working.

## 11. Existing projects and how Phasmoor differs

| Project | What it does well | Gap Phasmoor fills |
|---|---|---|
| Xray-core, sing-box | The engines | No GUI, no guidance; Phasmoor drives sing-box |
| v2rayN, NekoBox, Hiddify-Next | Multi-protocol GUI clients | Protocol-first, not goal-first; Tor chaining and leak verification are manual |
| 3x-ui, Marzban, Hiddify-Manager | Server panels | Web panels to manage; no Tor egress mode; no desktop pairing |
| Tor Browser + bridges (obfs4, Snowflake, WebTunnel) | Anonymity, public bridges | Public bridges get enumerated and blocked; Phasmoor's Anonymous mode is a private bridge on your own server |

## 12. Open questions for the owner

1. Name: keep "Phasmoor" or choose another (check for trademark and package-name clashes first).
2. UI framework: Svelte (lighter) or React (bigger ecosystem)?
3. Hosting for the install script and the DNS leak-test zone: GitHub Releases plus a small VPS, or GitHub only at first?
4. Scope of v1 platforms: Linux only, or Linux + Windows from the start?

---

Next step after approval: Phase 0 spike in the lab (three modes by hand, kill switch rules, leak-test script), then the repository scaffold for Server MVP and Desktop MVP.

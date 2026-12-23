# Phasmoor

Phasmoor connects you through your own VLESS + Reality server, optionally on to Tor, with a kill switch and a
leak test that proves the connection is safe. One command sets up the server; a desktop app with a top-bar icon
does the rest. No config files to edit.

![Phasmoor desktop: connected in Anonymous mode, exit in Amsterdam, leak test passed](docs/screenshot.png)

<sub>IP addresses are masked in this screenshot.</sub>

The ghost in the top bar shows the state at a glance: off, connecting, connected, blocked (traffic stopped, nothing leaks).

![Tray icon states: off, connecting, connected, blocked](docs/tray-states.png)

## What you get

- **Three modes, chosen by goal, not protocol**
  - **Private**: your network (ISP, Wi-Fi owner) cannot see or block what you do. Websites see your server.
  - **Anonymous**: your server passes everything on to Tor. Websites see a Tor exit, and your network cannot see
    that you use Tor: the server works like a private, unlisted Tor bridge.
  - **Third-party nodes**: any VLESS + Reality link works too. Whoever runs that server can see which sites you
    visit, and the app says so.
- **Kill switch, always on.** If the tunnel drops, traffic stops instead of leaking. IPv6 is switched off while
  connected.
- **Leak test after every connect**: kill switch, exit address, Tor, DNS, IPv6, UDP, each green or red.
- **Live dashboard**: status, time connected, download/upload speed and totals, a world map with the exit location.
- **Exit control (Anonymous mode)**: pick the Tor exit country and change the exit every N minutes.
- **Nodes**: add many links at once, test each one for real (country, response time, speed), switch with a click.

## Install

### Server (Debian 12/13, Ubuntu 22.04/24.04; amd64 or arm64)

```
curl -fsSL -o install.sh https://github.com/r3vpwnx/phasmoor/releases/latest/download/install.sh
sudo bash install.sh
```

It installs Xray (checksum-verified) and a dedicated Tor instance, turns on a firewall (SSH and 443 only), creates
the first user and prints a link and QR code. Manage it afterwards with:

```
sudo phasmoor-server status
sudo phasmoor-server add-user NAME [--mode anon|private]
sudo phasmoor-server link NAME
sudo phasmoor-server revoke NAME
sudo phasmoor-server rotate
sudo bash install.sh --uninstall
```

### Desktop (Linux: Kali, Debian, Ubuntu)

Install the `.deb` from the releases page, start Phasmoor, paste the link from your server and press Connect.
The icon appears in the top bar (Xfce and KDE show it directly; GNOME needs the AppIndicator extension).

## Limits, in plain words

- Private mode is not anonymous: your server provider can link the server to you.
- Anonymous mode does not fix browser fingerprinting; use Tor Browser for browsing that must not be linked to you.
- Tor carries TCP only, so calls and games do not work in Anonymous mode.
- Pinning an exit country makes you easier to pick out; the app shows how many exits that country has.
- Exit-control settings apply to everyone using the same server in Anonymous mode.

## Build from source

Requirements: Rust (stable), Node 22+, and on Debian/Kali `libwebkit2gtk-4.1-dev libayatana-appindicator3-dev librsvg2-dev`.

```
cargo build --release -p phasmoor-helper
cd desktop && npm install && npx tauri build      # produces the .deb
```

Place the sing-box release binary at `vendor/sing-box` before bundling.

## Security

See [SECURITY.md](SECURITY.md) to report a vulnerability privately.

## License

MIT, see [LICENSE](LICENSE). Bundled and downloaded components keep their own licenses: see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

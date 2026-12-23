#!/usr/bin/env bash
# Phasmoor Server installer.
# Installs Xray (VLESS + Reality) and a dedicated Tor instance on a fresh Debian/Ubuntu server, creates the
# first user and prints a link and QR code for the Phasmoor desktop app (or any VLESS client).
#
#   sudo bash install.sh [--address HOST] [--port 443] [--sni www.example.org] [--user NAME] [--mode anon|private]
#                        [--no-firewall] [--yes]
#   sudo bash install.sh --uninstall
set -euo pipefail

GL_VERSION="0.1.0"
XRAY_VERSION="26.12.22"
declare -A XRAY_ZIP=([amd64]="Xray-linux-64.zip" [arm64]="Xray-linux-arm64-v8a.zip")
declare -A XRAY_SHA256=(
  [amd64]="70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e"
  [arm64]="8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6"
)
LIB=/usr/local/lib/phasmoor
ETC=/etc/phasmoor
TOR_INSTANCE=phasmoor

ADDRESS="" PORT=443 SNI="www.debian.org" FIRST_USER="me" MODE="anon" FIREWALL=1 YES=0 UNINSTALL=0

c_ok()   { printf '\033[32m[ok]\033[0m %s\n' "$*"; }
c_info() { printf '\033[36m[..]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[33m[!!]\033[0m %s\n' "$*"; }
die()    { printf '\033[31m[xx]\033[0m %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --address) ADDRESS="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --sni) SNI="$2"; shift 2 ;;
    --user) FIRST_USER="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --no-firewall) FIREWALL=0; shift ;;
    --yes|-y) YES=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "run as root: sudo bash $0"
command -v systemctl >/dev/null || die "systemd is required"

uninstall() {
  c_info "removing Phasmoor Server"
  systemctl disable --now phasmoor-xray.service phasmoor-ctl.service phasmoor-firewall.service 2>/dev/null || true
  systemctl disable --now "tor@$TOR_INSTANCE.service" 2>/dev/null || true
  rm -rf "/etc/tor/instances/$TOR_INSTANCE" "/var/lib/tor-instances/$TOR_INSTANCE" "/run/tor-instances/$TOR_INSTANCE"
  getent passwd "_tor-$TOR_INSTANCE" >/dev/null && userdel "_tor-$TOR_INSTANCE" 2>/dev/null || true
  nft delete table inet phasmoor_egress 2>/dev/null || true
  nft delete table inet phasmoor_fw 2>/dev/null || true
  rm -f /etc/systemd/system/phasmoor-xray.service /etc/systemd/system/phasmoor-ctl.service /etc/systemd/system/phasmoor-firewall.service
  rm -rf /var/lib/phasmoor-ctl
  rm -f /usr/local/sbin/phasmoor-server
  rm -rf "$LIB"
  for u in phasmoor phasmoor-ctl; do
    [ -f "$ETC/.created-$u" ] && id "$u" >/dev/null 2>&1 && userdel "$u" 2>/dev/null || true
  done
  rm -rf /etc/phasmoor-ctl "$ETC"
  systemctl daemon-reload
  c_ok "removed (the tor and nftables packages are left installed)"
}
[ "$UNINSTALL" -eq 1 ] && { uninstall; exit 0; }

# ---------------------------------------------------------------- checks
. /etc/os-release
case "$ID:${VERSION_ID:-}" in
  debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) c_ok "OS: $PRETTY_NAME" ;;
  *) [ "$YES" -eq 1 ] || die "untested OS: ${PRETTY_NAME:-unknown} (Debian 12/13, Ubuntu 22.04/24.04 supported; --yes to try anyway)"
     c_warn "untested OS: ${PRETTY_NAME:-unknown}" ;;
esac
ARCH=$(dpkg --print-architecture)
[ -n "${XRAY_ZIP[$ARCH]:-}" ] || die "unsupported architecture: $ARCH (amd64, arm64)"
case "$MODE" in anon|private) ;; *) die "--mode must be anon or private" ;; esac
[[ "$FIRST_USER" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "--user must be 1-32 letters, digits, _ or -"
[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "--port must be 1-65535"
[[ "$SNI" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]] || die "--sni must be a hostname"
[ -z "$ADDRESS" ] || [[ "$ADDRESS" =~ ^[A-Za-z0-9.:-]{1,253}$ ]] || die "--address must be a hostname or IP address"
if [ -f "$ETC/state.json" ]; then die "already installed (use phasmoor-server, or --uninstall first)"; fi
if ss -Hltn "sport = :$PORT" | grep -q .; then die "port $PORT is already in use: $(ss -Hltnp "sport = :$PORT" | head -1)"; fi

# ---------------------------------------------------------------- packages
c_info "installing packages"
TOR_WAS_INSTALLED=0; dpkg -s tor >/dev/null 2>&1 && TOR_WAS_INSTALLED=1
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl unzip nftables tor tor-geoipdb qrencode python3 iproute2 >/dev/null
if [ "$TOR_WAS_INSTALLED" -eq 0 ]; then
  # Debian/Ubuntu start a default Tor client on install; Phasmoor uses its own instance instead.
  systemctl disable --now tor.service tor@default.service 2>/dev/null || true
fi
c_ok "packages installed"

# ---------------------------------------------------------------- xray
c_info "downloading Xray $XRAY_VERSION ($ARCH)"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
curl -fsSL --retry 3 -o "$TMP/xray.zip" \
  "https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/${XRAY_ZIP[$ARCH]}"
echo "${XRAY_SHA256[$ARCH]}  $TMP/xray.zip" | sha256sum -c --quiet || die "Xray download failed its checksum; not installing"
unzip -q -o "$TMP/xray.zip" xray geoip.dat geosite.dat -d "$TMP/x"
install -d -m 0755 "$LIB"
install -m 0755 "$TMP/x/xray" "$LIB/xray"
install -m 0644 "$TMP/x/geoip.dat" "$TMP/x/geosite.dat" "$LIB/"
c_ok "Xray $("$LIB/xray" version | head -1 | awk '{print $2}') installed (checksum verified)"

# ---------------------------------------------------------------- users, dirs
CREATED=""
for u in phasmoor phasmoor-ctl; do
  id "$u" >/dev/null 2>&1 || { useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$u"; CREATED="$CREATED $u"; }
done
install -d -m 0750 -o root -g phasmoor "$ETC"
install -d -m 0750 -o root -g phasmoor-ctl /etc/phasmoor-ctl
for u in $CREATED; do touch "$ETC/.created-$u"; done

# ---------------------------------------------------------------- tor (own instance, own user)
c_info "configuring Tor"
tor-instance-create "$TOR_INSTANCE" >/dev/null 2>&1 || true
cat > "/etc/tor/instances/$TOR_INSTANCE/torrc" <<EOF
# Managed by Phasmoor. Local only: never expose these ports.
SocksPort 127.0.0.1:19050
ControlPort 127.0.0.1:19051
CookieAuthentication 1
CookieAuthFileGroupReadable 1
EOF
systemctl enable --now "tor@$TOR_INSTANCE.service" >/dev/null 2>&1
systemctl restart "tor@$TOR_INSTANCE.service"
c_ok "Tor instance '$TOR_INSTANCE' started (SOCKS 127.0.0.1:19050)"

# ---------------------------------------------------------------- exit control service
cat > "$LIB/phasmoor-ctl" <<'CTLEOF'
#!/usr/bin/env python3
"""phasmoor-ctl: exit country and exit rotation for this server's Tor.

Reachable only through the tunnel: Xray routes 192.0.2.53:80 (Host ctl.phasmoor) to 127.0.0.1:19080, for
authenticated VLESS users only; nothing listens on a public address. Every request needs the user's control key
(Authorization: Bearer <pmk>); only SHA-256 hashes of the keys are stored on the server.
Tor settings are per server: a country or rotation set by one user applies to all Anonymous users here.
"""
import hashlib, hmac, json, os, re, socket, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

COOKIE = "/run/tor-instances/phasmoor/control.authcookie"
CTRL = ("127.0.0.1", 19051)
TOKENS = "/etc/phasmoor-ctl/tokens.json"
STATE = os.path.join(os.environ.get("STATE_DIRECTORY", "/var/lib/phasmoor-ctl"), "exit.json")
CC = re.compile(r"[a-z]{2}")  # used with fullmatch: no trailing newline can reach the Tor control port
MIN_ROTATE, MAX_ROTATE, NEWNYM_GAP = 30, 86400, 10
KEEP = -1                 # rotate == -1: keep the same exit (no timer, longest circuit lifetime Tor allows)
KEEP_DIRTINESS = 2592000  # 30 days, Tor's upper limit for MaxCircuitDirtiness
lock = threading.Lock()
cache = {"at": 0, "countries": {}, "total": 0}


class Tor:
    def __init__(self):
        self.s = socket.create_connection(CTRL, timeout=20)
        self.f = self.s.makefile("rb")
        self.cmd(f"AUTHENTICATE {open(COOKIE, 'rb').read().hex()}")

    def cmd(self, c):
        self.s.sendall((c + "\r\n").encode())
        out = []
        while True:
            line = self.f.readline().decode(errors="replace").rstrip("\r\n")
            if not line:
                raise OSError("tor closed the control connection")
            if len(line) >= 4 and line[3] == "+":          # multi-line data block, ends with "."
                out.append(line[4:])
                while True:
                    d = self.f.readline().decode(errors="replace").rstrip("\r\n")
                    if d == ".":
                        break
                    out.append(d)
                continue
            out.append(line[4:])
            if len(line) >= 4 and line[3] == " ":
                if not line.startswith("250"):
                    raise RuntimeError(line)
                return out

    def close(self):
        try:
            self.s.sendall(b"QUIT\r\n"); self.s.close()
        except OSError:
            pass


def tor(*cmds):
    t = Tor()
    try:
        return [t.cmd(c) for c in cmds]
    finally:
        t.close()


def load():
    try:
        with open(STATE) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {"country": None, "rotate": 0, "last_rotate": 0}


def save(st):
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, STATE)


state = load()


def apply_rotation(sec):
    """Tor reuses a circuit for new connections for MaxCircuitDirtiness seconds (default 600). Matching it to the
    chosen interval makes the interval exact both ways: shorter rotates sooner, longer keeps the exit longer."""
    if sec == KEEP:
        tor(f"SETCONF MaxCircuitDirtiness={KEEP_DIRTINESS}")
    elif sec:
        tor(f"SETCONF MaxCircuitDirtiness={int(sec)}")
    else:
        tor("RESETCONF MaxCircuitDirtiness")


def apply_country(cc):
    if cc:
        tor(f"SETCONF ExitNodes={{{cc}}} StrictNodes=1")
    else:
        tor("RESETCONF ExitNodes StrictNodes")


def newnym(force=False):
    now = time.time()
    if not force and now - state.get("last_rotate", 0) < NEWNYM_GAP:
        return False
    tor("SIGNAL NEWNYM")
    state["last_rotate"] = now
    save(state)
    return True


def countries():
    """Relays with the Exit flag (and not BadExit) per country, from the consensus Tor already has. Cached 1 h."""
    if time.time() - cache["at"] < 3600 and cache["countries"]:
        return cache
    lines = tor("GETINFO ns/all")[0]
    ips, ip = [], None
    for l in lines:
        if l.startswith("r "):
            p = l.split()
            ip = p[6] if len(p) > 6 else None
        elif l.startswith("s ") and ip:
            flags = l.split()[1:]
            if "Exit" in flags and "BadExit" not in flags:
                ips.append(ip)
            ip = None
    counts = {}
    for i in range(0, len(ips), 200):
        keys = " ".join(f"ip-to-country/{x}" for x in ips[i:i + 200])
        for l in tor(f"GETINFO {keys}")[0]:
            m = re.match(r"ip-to-country/[0-9.]+=([a-z?]{2})", l)
            if m and m.group(1) != "??":
                counts[m.group(1)] = counts.get(m.group(1), 0) + 1
    cache.update(at=time.time(), countries=counts, total=len(ips))
    return cache


def view():
    st = dict(state)
    st["next_rotate"] = (st["last_rotate"] + st["rotate"]) if (st.get("rotate") or 0) > 0 else None
    st["now"] = time.time()
    try:
        m = re.search(r"PROGRESS=(\d+)", " ".join(tor("GETINFO status/bootstrap-phase")[0]))
        st["bootstrap"] = int(m.group(1)) if m else None
    except Exception:
        st["bootstrap"] = None
    return st


def worker():
    """Rotation timer, and re-apply the country if Tor restarted (SETCONF is not persistent)."""
    last_check = 0
    while True:
        time.sleep(1)
        try:
            with lock:
                if (state.get("rotate") or 0) > 0 and time.time() >= state.get("last_rotate", 0) + state["rotate"]:
                    newnym(force=True)
                if time.time() - last_check > 5:   # re-apply quickly after a Tor restart
                    last_check = time.time()
                    want = state.get("country")
                    got = " ".join(tor("GETCONF ExitNodes")[0])
                    if (want and f"{{{want}}}" not in got) or (not want and "ExitNodes=" in got and "{" in got):
                        apply_country(want)
                    dirty = " ".join(tor("GETCONF MaxCircuitDirtiness")[0])
                    r = state.get("rotate") or 0
                    want_d = str(KEEP_DIRTINESS if r == KEEP else r) if r else "600"
                    if f"MaxCircuitDirtiness={want_d}" not in dirty and not (want_d == "600" and dirty.strip() == "MaxCircuitDirtiness"):
                        apply_rotation(state.get("rotate") or 0)
        except Exception:
            pass


def authorised(h):
    auth = h.headers.get("Authorization", "")
    if not auth.startswith("Bearer "):
        return False
    digest = hashlib.sha256(auth[7:].strip().encode()).hexdigest()
    try:
        with open(TOKENS) as f:
            known = json.load(f)
    except (OSError, ValueError):
        return False
    return any(hmac.compare_digest(digest, k) for k in known)


class H(BaseHTTPRequestHandler):
    server_version = "phasmoor-ctl"
    timeout = 10                     # a slow client cannot hold a thread

    def log_message(self, *a):
        pass

    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n < 0 or n > 4096:
            raise ValueError("request too large")
        return json.loads(self.rfile.read(n) or b"{}")

    def do_GET(self):
        if not authorised(self):
            return self.reply(401, {"error": "bad or missing control key"})
        try:
            with lock:
                if self.path == "/v1/exit":
                    return self.reply(200, view())
                if self.path == "/v1/countries":
                    c = countries()
                    return self.reply(200, {"countries": c["countries"], "total": c["total"]})
            self.reply(404, {"error": "not found"})
        except Exception as e:
            self.reply(503, {"error": f"tor: {e}"})

    def do_POST(self):
        if not authorised(self):
            return self.reply(401, {"error": "bad or missing control key"})
        try:
            req = self.body()
            with lock:
                if self.path == "/v1/exit":
                    cc = req.get("country")
                    if cc is not None:
                        cc = str(cc).lower()
                        if not CC.fullmatch(cc):
                            return self.reply(400, {"error": "country must be a two-letter code"})
                        if countries()["countries"].get(cc, 0) == 0:
                            return self.reply(400, {"error": f"Tor has no exit relays in {cc.upper()} right now"})
                    apply_country(cc)
                    state["country"] = cc
                    newnym(force=True)
                    return self.reply(200, view())
                if self.path == "/v1/rotate":
                    sec = int(req.get("seconds", 0))
                    if sec not in (0, KEEP) and not (MIN_ROTATE <= sec <= MAX_ROTATE):
                        return self.reply(400, {"error": f"interval must be 0 (Tor default), -1 (keep the exit) or {MIN_ROTATE}-{MAX_ROTATE} seconds"})
                    apply_rotation(sec)
                    if sec == KEEP:
                        newnym(force=True)   # start from one fresh circuit, so all new connections stick to it
                    state["rotate"] = sec
                    if sec > 0:
                        state["last_rotate"] = time.time()
                    save(state)
                    return self.reply(200, view())
                if self.path == "/v1/newnym":
                    if not newnym():
                        return self.reply(429, {"error": f"wait {NEWNYM_GAP} seconds between exit changes"})
                    return self.reply(200, view())
            self.reply(404, {"error": "not found"})
        except (ValueError, TypeError) as e:
            self.reply(400, {"error": str(e)})
        except Exception as e:
            self.reply(503, {"error": f"tor: {e}"})


if __name__ == "__main__":
    for _ in range(60):                       # wait for Tor, then restore the saved country
        try:
            apply_country(state.get("country"))
            apply_rotation(state.get("rotate") or 0)
            break
        except Exception:
            time.sleep(2)
    threading.Thread(target=worker, daemon=True).start()
    class Server(ThreadingHTTPServer):
        slots = threading.BoundedSemaphore(32)   # at most 32 requests at once

        def process_request(self, request, client_address):
            if not self.slots.acquire(blocking=False):
                self.shutdown_request(request)
                return
            super().process_request(request, client_address)

        def process_request_thread(self, request, client_address):
            try:
                super().process_request_thread(request, client_address)
            finally:
                self.slots.release()

    Server(("127.0.0.1", 19080), H).serve_forever()
CTLEOF
chmod 0755 "$LIB/phasmoor-ctl"
cat > /etc/systemd/system/phasmoor-ctl.service <<EOF
[Unit]
Description=Phasmoor exit control (local only, reached through the tunnel)
After=tor@$TOR_INSTANCE.service
Wants=tor@$TOR_INSTANCE.service

[Service]
User=phasmoor-ctl
Group=phasmoor-ctl
SupplementaryGroups=_tor-$TOR_INSTANCE
ExecStart=/usr/bin/python3 $LIB/phasmoor-ctl
IPAddressAllow=localhost
IPAddressDeny=any
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
RestrictNamespaces=true
LockPersonality=true
MemoryDenyWriteExecute=true
SystemCallFilter=@system-service
SystemCallArchitectures=native
MemoryMax=128M
StateDirectory=phasmoor-ctl
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF

# ---------------------------------------------------------------- management tool
cat > /usr/local/sbin/phasmoor-server <<'PYEOF'
#!/usr/bin/env python3
"""phasmoor-server: manage a Phasmoor server (users, links, keys, status)."""
import argparse, hashlib, ipaddress, json, os, re, secrets, shutil, socket, subprocess, sys, tempfile, time, uuid
from datetime import datetime, timezone
from urllib.parse import quote

ETC = "/etc/phasmoor"; STATE = f"{ETC}/state.json"; XCONF = f"{ETC}/xray.json"
XRAY = "/usr/local/lib/phasmoor/xray"; TOR_UNIT = "tor@phasmoor.service"; XRAY_UNIT = "phasmoor-xray.service"
CTL_UNIT = "phasmoor-ctl.service"; CTL_TOKENS = "/etc/phasmoor-ctl/tokens.json"; CTL_IP = "192.0.2.53"
TOR_COOKIE = "/run/tor-instances/phasmoor/control.authcookie"
NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")

def die(msg):
    print(f"error: {msg}", file=sys.stderr); sys.exit(1)

def load():
    try:
        with open(STATE) as f: return json.load(f)
    except FileNotFoundError: die("not installed (no /etc/phasmoor/state.json)")

def save(st):
    fd, tmp = tempfile.mkstemp(dir=ETC); os.close(fd)
    with open(tmp, "w") as f: json.dump(st, f, indent=2)
    os.chmod(tmp, 0o600); os.replace(tmp, STATE)

def run(*cmd, check=True):
    return subprocess.run(cmd, capture_output=True, text=True, check=check)

def keypair():
    out = run(XRAY, "x25519").stdout.splitlines()
    vals = [l.split(":", 1)[1].strip() for l in out if ":" in l]
    if len(vals) < 2: die("could not parse 'xray x25519' output")
    return vals[0], vals[1]

def short_id():
    return os.urandom(8).hex()

def xray_config(st):
    users = st["users"]; anon = sorted(n for n, u in users.items() if u["mode"] == "anon")
    admins = sorted(n for n, u in users.items() if u.get("admin") and u["mode"] == "anon")
    rules = []
    if admins:
        # the exit control service: only admin Anonymous users, at a reserved address (Tor settings are server-wide)
        rules += [{"type": "field", "user": admins, "ip": [f"{CTL_IP}/32"], "port": "80", "outboundTag": "ctl"},
                  {"type": "field", "user": admins, "domain": ["full:ctl.phasmoor"], "port": "80", "outboundTag": "ctl"}]
    rules += [
        {"type": "field", "ip": [f"{CTL_IP}/32"], "outboundTag": "block"},
        {"type": "field", "domain": ["full:ctl.phasmoor"], "outboundTag": "block"},
        # never let a client reach the server itself or private networks (Tor control port, SSH on localhost, cloud metadata)
        {"type": "field", "ip": ["geoip:private"], "outboundTag": "block"},
    ]
    if anon:
        rules += [
            {"type": "field", "user": anon, "network": "udp", "outboundTag": "block"},
            {"type": "field", "user": anon, "protocol": ["bittorrent"], "outboundTag": "block"},
        ]
        # one Tor SOCKS identity per user: Tor isolates circuits by SOCKS credentials (IsolateSOCKSAuth), so users
        # of one server never share circuits and cannot be linked to each other by an exit
        rules += [{"type": "field", "user": [n], "outboundTag": f"tor-{n}"} for n in anon]
    return {
        "log": {"loglevel": "error", "access": "none"},   # no destinations in the journal
        "inbounds": [{
            "listen": "::", "port": st["port"], "protocol": "vless",   # IPv4 and IPv6
            "settings": {"decryption": "none", "clients": [
                {"id": u["uuid"], "flow": "xtls-rprx-vision", "email": n} for n, u in sorted(users.items())]},
            "streamSettings": {"network": "tcp", "security": "reality", "realitySettings": {
                "dest": f"{st['sni']}:443", "serverNames": [st["sni"]],
                "privateKey": st["private_key"], "shortIds": st["short_ids"]}},
            # routeOnly false: the sniffed domain replaces the IP, so Tor resolves names at the exit
            "sniffing": {"enabled": True, "destOverride": ["http", "tls"], "routeOnly": False}}],
        "outbounds": [
            {"protocol": "freedom", "tag": "direct"},
            *[{"protocol": "socks", "tag": f"tor-{n}", "settings": {"address": "127.0.0.1", "port": 19050,
               "user": f"pm-{n}", "pass": "isolate"}} for n in anon],
            # Xray blocks loopback targets for VLESS users by default; allow exactly the control service, nothing else
            {"protocol": "freedom", "tag": "ctl", "settings": {"redirect": "127.0.0.1:19080", "firewall": [
                {"action": "allow", "network": "tcp", "ip": ["127.0.0.1/32"], "port": "19080"}]}},
            {"protocol": "blackhole", "tag": "block"}],
        "routing": {"domainStrategy": "AsIs", "rules": rules},
    }

def write_tokens(st):
    """Only SHA-256 hashes of the control keys are stored where the control service can read them."""
    hashes = sorted(hashlib.sha256(u["ctl_token"].encode()).hexdigest() for u in st["users"].values()
                    if u.get("ctl_token") and u.get("admin") and u["mode"] == "anon")
    fd, tmp = tempfile.mkstemp(dir=ETC); os.close(fd)
    with open(tmp, "w") as f: json.dump(hashes, f)
    shutil.chown(tmp, "root", "phasmoor-ctl"); os.chmod(tmp, 0o640); os.replace(tmp, CTL_TOKENS)

def apply(st):
    changed = False
    for u in st["users"].values():
        if u.get("admin") and u["mode"] == "anon" and not u.get("ctl_token"):
            u["ctl_token"] = secrets.token_hex(16); changed = True
    if changed: save(st)
    write_tokens(st)
    cfg = json.dumps(xray_config(st), indent=2)
    fd, tmp = tempfile.mkstemp(dir=ETC, suffix=".json"); os.close(fd)
    with open(tmp, "w") as f: f.write(cfg)
    t = run(XRAY, "run", "-test", "-c", tmp, check=False)
    if t.returncode != 0:
        os.unlink(tmp); die("generated Xray config failed validation:\n" + (t.stdout + t.stderr)[-800:])
    shutil.chown(tmp, "root", "phasmoor"); os.chmod(tmp, 0o640); os.replace(tmp, XCONF)
    run("systemctl", "restart", XRAY_UNIT)
    for _ in range(40):     # active AND listening: systemd reports active before Xray has bound the port
        active = run("systemctl", "is-active", XRAY_UNIT, check=False).stdout.strip() == "active"
        if active and run("ss", "-Hltn", f"sport = :{st['port']}", check=False).stdout.strip(): return
        time.sleep(0.5)
    die("phasmoor-xray did not start listening: journalctl -u phasmoor-xray -n 30")

def host_for_link(addr):
    try:
        if ipaddress.ip_address(addr).version == 6: return f"[{addr}]"
    except ValueError: pass
    return addr

def link(st, name):
    u = st["users"][name]
    q = (f"encryption=none&flow=xtls-rprx-vision&security=reality&sni={quote(st['sni'])}&fp=chrome"
         f"&pbk={st['public_key']}&sid={st['short_ids'][0]}&type=tcp&pm={u['mode']}"
         + (f"&pmk={u['ctl_token']}" if u.get("ctl_token") and u.get("admin") and u["mode"] == "anon" else ""))
    return f"vless://{u['uuid']}@{host_for_link(st['address'])}:{st['port']}?{q}#{quote('phasmoor-' + name)}"

def show_link(st, name, qr=True):
    l = link(st, name); mode = st["users"][name]["mode"]
    print(f"\nUser: {name}   Mode: {mode} ({'websites see a Tor exit' if mode == 'anon' else 'websites see this server'})")
    print(f"\n{l}\n")
    if qr and shutil.which("qrencode"):
        subprocess.run(["qrencode", "-t", "ansiutf8", "-m", "2", l])
    print("Import this link (or scan the QR code) in Phasmoor Desktop, or in any VLESS + Reality client.\n"
          "Keep it private: anyone with the link can use this server.")

def cmd_init(a):
    if os.path.exists(STATE): die("already initialised")
    priv, pub = keypair()
    st = {"version": 1, "address": a.address, "port": a.port, "sni": a.sni, "private_key": priv, "public_key": pub,
          "short_ids": [short_id()], "users": {}, "created": datetime.now(timezone.utc).isoformat(timespec="seconds")}
    save(st); print("initialised")

def cmd_add(a):
    st = load()
    if not NAME_RE.match(a.name): die("name must be 1-32 letters, digits, _ or -")
    if a.name in st["users"]: die(f"user {a.name} exists (use 'link {a.name}')")
    admin = bool(a.admin)
    st["users"][a.name] = {"uuid": str(uuid.uuid4()), "mode": a.mode, "admin": admin,
                           **({"ctl_token": secrets.token_hex(16)} if admin and a.mode == "anon" else {}),
                           "created": datetime.now(timezone.utc).isoformat(timespec="seconds")}
    save(st); apply(st); show_link(st, a.name, qr=not a.no_qr)

def cmd_revoke(a):
    st = load()
    if a.name not in st["users"]: die(f"no user {a.name}")
    del st["users"][a.name]; save(st); apply(st); print(f"revoked {a.name}; its link no longer works")

def cmd_list(_a):
    st = load()
    for n, u in sorted(st["users"].items()): print(f"{n:20} {u['mode']:8} created {u['created']}")
    if not st["users"]: print("no users")

def cmd_link(a):
    st = load()
    if a.name not in st["users"]: die(f"no user {a.name}")
    show_link(st, a.name, qr=not a.no_qr)

def cmd_rotate(_a):
    st = load(); st["private_key"], st["public_key"] = keypair(); st["short_ids"] = [short_id()]
    save(st); apply(st)
    print("new Reality keys and short ID are active. Every old link stopped working; new links:")
    for n in sorted(st["users"]): print(f"  {n}: {link(st, n)}")

def tor_bootstrap():
    try:
        cookie = open(TOR_COOKIE, "rb").read().hex()
        s = socket.create_connection(("127.0.0.1", 19051), timeout=3)
        s.sendall(f"AUTHENTICATE {cookie}\r\nGETINFO status/bootstrap-phase\r\nQUIT\r\n".encode())
        out = b""
        while True:
            b = s.recv(4096)
            if not b: break
            out += b
        m = re.search(rb"PROGRESS=(\d+)", out)
        return f"{int(m.group(1))}%" if m else "unknown"
    except Exception as e:
        return f"unreachable ({type(e).__name__})"

def cmd_status(_a):
    st = load(); ok = True
    def line(label, val, good):
        nonlocal ok; ok &= good
        print(f"  {'OK ' if good else 'BAD'}  {label:22} {val}")
    print(f"Phasmoor Server  {st['address']}:{st['port']}  sni={st['sni']}")
    xa = run("systemctl", "is-active", XRAY_UNIT, check=False).stdout.strip()
    line("xray service", xa, xa == "active")
    listening = bool(run("ss", "-Hltn", f"sport = :{st['port']}", check=False).stdout.strip())
    line("listening", f"tcp/{st['port']}", listening)
    ta = run("systemctl", "is-active", TOR_UNIT, check=False).stdout.strip()
    line("tor service", ta, ta == "active")
    tb = tor_bootstrap(); line("tor bootstrap", tb, tb == "100%")
    ca = run("systemctl", "is-active", CTL_UNIT, check=False).stdout.strip()
    line("exit control", ca, ca == "active")
    fw = run("nft", "list", "table", "inet", "phasmoor_fw", check=False).returncode == 0
    print(f"  {'OK ' if fw else '-- '}  {'firewall':22} {'on' if fw else 'off'}")
    print(f"  users: {len(st['users'])} ({', '.join(sorted(st['users'])) or 'none'})")
    sys.exit(0 if ok else 2)

p = argparse.ArgumentParser(prog="phasmoor-server", description="Manage a Phasmoor server.")
sp = p.add_subparsers(dest="cmd", required=True)
i = sp.add_parser("init"); i.add_argument("--address", required=True); i.add_argument("--port", type=int, default=443)
i.add_argument("--sni", required=True); i.set_defaults(f=cmd_init)
x = sp.add_parser("add-user", help="create a user and print its link"); x.add_argument("name")
x.add_argument("--mode", choices=["anon", "private"], default="anon"); x.add_argument("--no-qr", action="store_true")
x.add_argument("--admin", action="store_true", help="may change the server's Tor exit country and rotation")
x.set_defaults(f=cmd_add)
x = sp.add_parser("revoke", help="delete a user; its link stops working"); x.add_argument("name"); x.set_defaults(f=cmd_revoke)
sp.add_parser("list", help="list users").set_defaults(f=cmd_list)
x = sp.add_parser("link", help="show a user's link and QR code"); x.add_argument("name")
x.add_argument("--no-qr", action="store_true"); x.set_defaults(f=cmd_link)
sp.add_parser("rotate", help="new Reality keys; all links change").set_defaults(f=cmd_rotate)
sp.add_parser("status", help="health check").set_defaults(f=cmd_status)
sp.add_parser("apply", help="regenerate and reload the Xray config").set_defaults(f=lambda a: apply(load()))
a = p.parse_args()
if os.geteuid() != 0: die("run as root (sudo phasmoor-server ...)")
a.f(a)
PYEOF
chmod 0755 /usr/local/sbin/phasmoor-server

# ---------------------------------------------------------------- xray service
cat > "$ETC/egress.nft" <<'EOF'
# Phasmoor: the Xray process (user phasmoor) may reach the internet, local DNS and its two local services, but
# no private, loopback or link-local address (cloud metadata, the VPC, other local services). A second layer behind
# Xray's own block, independent of Xray defaults and of the inbound firewall.
table inet phasmoor_egress
delete table inet phasmoor_egress
table inet phasmoor_egress {
  chain out {
    type filter hook output priority 0; policy accept;
    meta skuid != "phasmoor" accept
    ct state established,related accept   # replies to clients, wherever they connect from
    th dport 53 accept
    ip daddr 127.0.0.1 tcp dport { 19050, 19080 } accept
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } drop
    ip6 daddr { ::/128, ::1/128, ::ffff:0:0/96, fc00::/7, fe80::/10, ff00::/8 } drop
  }
}
EOF
cat > /etc/systemd/system/phasmoor-xray.service <<EOF
[Unit]
Description=Phasmoor Xray (VLESS + Reality)
After=network-online.target tor@$TOR_INSTANCE.service
Wants=network-online.target

[Service]
User=phasmoor
Group=phasmoor
ExecStartPre=+/usr/sbin/nft -f $ETC/egress.nft
ExecStart=$LIB/xray run -c $ETC/xray.json
Restart=on-failure
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LimitNOFILE=65535
Environment=XRAY_LOCATION_ASSET=$LIB

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable phasmoor-xray.service >/dev/null 2>&1

# ---------------------------------------------------------------- address
if [ -z "$ADDRESS" ]; then
  ADDRESS=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -1)
  if [ -z "$ADDRESS" ] || python3 -c "import ipaddress,sys;sys.exit(0 if ipaddress.ip_address('$ADDRESS').is_private else 1)"; then
    c_info "server is behind NAT; asking a public echo service for the public IP"
    ADDRESS=$(curl -4 -fsS -m 10 https://api.ipify.org || true)
  fi
  [ -n "$ADDRESS" ] || die "could not detect the public address; rerun with --address <ip-or-hostname>"
fi
c_ok "public address: $ADDRESS"

# Reality needs a real TLS 1.3 site to imitate, and the server contacts it during EVERY client handshake:
# a slow or flaky site makes connections fail at random. Measure it a few times.
SNI_FAIL=0; SNI_SLOW=0
for _ in 1 2 3 4 5; do
  T=$(curl -fsS -m 5 --tlsv1.3 -o /dev/null -w '%{time_appconnect}' "https://$SNI/" 2>/dev/null) || { SNI_FAIL=$((SNI_FAIL+1)); continue; }
  python3 -c "import sys; sys.exit(0 if float('$T') < 0.4 else 1)" || SNI_SLOW=$((SNI_SLOW+1))
done
if [ "$SNI_FAIL" -gt 0 ] || [ "$SNI_SLOW" -gt 1 ]; then
  c_warn "https://$SNI is unreliable from this server ($SNI_FAIL of 5 handshakes failed, $SNI_SLOW slow)."
  c_warn "Connections may drop at random. Reinstall with --sni set to a large TLS 1.3 site close to this server."
else
  c_ok "camouflage site $SNI: TLS 1.3 and fast from this server"
fi

phasmoor-server init --address "$ADDRESS" --port "$PORT" --sni "$SNI" >/dev/null

# ---------------------------------------------------------------- firewall
if [ "$FIREWALL" -eq 1 ]; then
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    c_warn "ufw is active; not adding a second firewall. Allow tcp/$PORT in ufw: ufw allow $PORT/tcp"
  else
    SSH_PORTS=$( { (sshd -T 2>/dev/null || true) | awk '/^port /{print $2}'
                   [ -n "${SSH_CONNECTION:-}" ] && echo "${SSH_CONNECTION##* }"
                   ss -Hltnp 2>/dev/null | awk '/"(sshd|dropbear)"/ {n=split($4,a,":"); print a[n]}'
                 } | grep -E '^[0-9]+$' | sort -un | paste -sd, -)
    [ -n "$SSH_PORTS" ] || SSH_PORTS=22
    cat > "$ETC/firewall.nft" <<EOF
table inet phasmoor_fw
delete table inet phasmoor_fw
table inet phasmoor_fw {
  chain input {
    type filter hook input priority 0; policy drop;
    iif lo accept
    ct state established,related accept
    ct state invalid drop
    meta l4proto { icmp, ipv6-icmp } accept
    tcp dport { $SSH_PORTS, $PORT } accept
  }
}
EOF
    cat > /etc/systemd/system/phasmoor-firewall.service <<EOF
[Unit]
Description=Phasmoor firewall (allow SSH $SSH_PORTS and tcp/$PORT only)
Before=phasmoor-xray.service
After=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $ETC/firewall.nft
ExecStop=/usr/sbin/nft delete table inet phasmoor_fw

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now phasmoor-firewall.service >/dev/null 2>&1
    c_ok "firewall on: inbound only SSH ($SSH_PORTS) and tcp/$PORT"
  fi
fi

# ---------------------------------------------------------------- first user, wait for Tor
c_info "waiting for Tor to connect (up to 2 minutes)"
for _ in $(seq 1 60); do
  phasmoor-server status >/dev/null 2>&1 && break
  python3 - <<'EOF' 2>/dev/null | grep -q '^100%$' && break
import socket,re
c=open("/run/tor-instances/phasmoor/control.authcookie","rb").read().hex()
s=socket.create_connection(("127.0.0.1",19051),timeout=3)
s.sendall(f"AUTHENTICATE {c}\r\nGETINFO status/bootstrap-phase\r\nQUIT\r\n".encode()); o=b""
while True:
    b=s.recv(4096)
    if not b: break
    o+=b
m=re.search(rb"PROGRESS=(\d+)",o); print(f"{int(m.group(1))}%" if m else "?")
EOF
  sleep 2
done

systemctl daemon-reload
systemctl enable phasmoor-ctl.service >/dev/null 2>&1
phasmoor-server add-user "$FIRST_USER" --mode "$MODE" --admin
systemctl restart phasmoor-ctl.service
echo
phasmoor-server status || c_warn "status reports a problem (see above)"
cat <<EOF

Phasmoor Server $GL_VERSION is installed.
  More users:     sudo phasmoor-server add-user NAME [--mode anon|private] [--admin]
  Show a link:    sudo phasmoor-server link NAME
  New keys:       sudo phasmoor-server rotate
  Health:         sudo phasmoor-server status
  Remove:         sudo bash install.sh --uninstall
EOF

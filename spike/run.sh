#!/bin/bash
# Phase 0 checks for one mode: start server + client, then
#   1 exit IP / Tor check   2 DNS through the tunnel   3 UDP behaviour   4 IPv6 blocked
#   5 live stats from the local API   6 throughput   7 kill switch (client core killed)
#   8 leak capture: every packet on the client's "ISP" link that is not to 10.77.0.1:443
# Usage: sudo ./run.sh private|anon
set -uo pipefail
M=${1:?mode}; D=${GL_DIR:-/scratch/phasmoor-spike}; B=$D/bin; C=$D/conf; R=$D/results/$M
mkdir -p "$R"; source "$C/secrets.env"
cli() { ip netns exec gl-cli "$@"; }
srv() { ip netns exec gl-srv "$@"; }
say() { echo "== $*" | tee -a "$R/summary.txt"; }
: > "$R/summary.txt"

# server side
srv "$B/xray" run -c "$C/server.json" > "$D/xray.log" 2>&1 &
if [ "$M" = anon ]; then
  chmod 700 "$D/tor"; pgrep -f "$B/tor -f $C/torrc" >/dev/null || srv runuser -u "${SUDO_USER:-r3vpwnx}" -- "$B/tor" -f "$C/torrc" >/dev/null 2>&1 &
  for i in $(seq 1 90); do grep -q "Bootstrapped 100" "$D/tor/notice.log" 2>/dev/null && break; sleep 2; done
  say "tor bootstrap: $(grep -o 'Bootstrapped [0-9]*%' "$D/tor/notice.log" | tail -1)"
fi

# kill switch in the client namespace: only lo, the tun, and the server endpoint may send
cli nft -f - <<'EOF'
table inet glks
delete table inet glks
table inet glks {
  chain out { type filter hook output priority 0; policy drop;
    oif lo accept; oifname "gl0" accept; ip daddr 10.77.0.1 tcp dport 443 accept; }
}
EOF

# leak capture on the client's uplink
cli tcpdump -Q out -i gl-c0 -nn -U -w "$R/leak.pcap" 'not arp and not (host 10.77.0.1 and tcp port 443)' >/dev/null 2>&1 &
TD=$!; sleep 1

cli "$B/sing-box" run -c "$C/client-$M.json" > "$R/sing-box.out" 2>&1 &
SB=$!; sleep 4
T0=$(date +%s)

say "1 exit"
echo "exit ip: $(cli curl -s -m 30 https://api.ipify.org)" | tee -a "$R/summary.txt"
echo "tor check: $(cli curl -s -m 30 https://check.torproject.org/api/ip || echo unreachable)" | tee -a "$R/summary.txt"
say "2 dns (system resolver -> tun -> hijack -> remote over tunnel)"
cli getent hosts example.com | tee -a "$R/summary.txt"
say "3 udp probe (NTP to 162.159.200.1:123, not DNS, so the DNS hijack cannot answer it)"
cli python3 - <<'PY' | tee -a "$R/summary.txt"
import socket
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.settimeout(6)
try: s.sendto(b'\x1b'+47*b'\0',("162.159.200.1",123)); print("udp: answer", len(s.recv(512)), "bytes")
except Exception as e: print("udp: no answer (", type(e).__name__, ")")
PY
say "4 ipv6"
cli curl -6 -s -m 8 https://ipv6.icanhazip.com && echo || echo "ipv6: blocked (expected)" | tee -a "$R/summary.txt"
say "5+6 live stats from the local API while a 10 MB download runs"
cli timeout 8 curl -s -N -H "Authorization: Bearer $API_SECRET" http://127.0.0.1:9090/traffic > "$R/traffic.jsonl" &
ST=$!; sleep 1
cli curl -s -m 120 -o /dev/null -w 'download: %{speed_download} B/s, %{size_download} bytes, %{time_total}s\n' \
  "https://speed.cloudflare.com/__down?bytes=10000000" | tee -a "$R/summary.txt" &
DL=$!
sleep 3; cli curl -s -H "Authorization: Bearer $API_SECRET" http://127.0.0.1:9090/connections | \
  python3 -c "import json,sys;d=json.load(sys.stdin);print('open connections:',len(d.get('connections') or []),'| session down',d.get('downloadTotal'),'up',d.get('uploadTotal'))" | tee -a "$R/summary.txt"
wait $DL; wait $ST
echo "traffic samples (bytes/s): $(python3 -c "import json;print([json.loads(l)[\"down\"] for l in open(\"$R/traffic.jsonl\") if l.strip()])")" | tee -a "$R/summary.txt"
say "session time so far: $(( $(date +%s) - T0 )) s"

if [ "$M" = anon ]; then
  say "tor circuits (server-side control port)"
  srv python3 - "$D/tor/control_auth_cookie" <<'PY' | tee -a "$R/summary.txt"
import socket,sys
c=open(sys.argv[1],'rb').read().hex(); s=socket.create_connection(("127.0.0.1",9051))
s.sendall(f"AUTHENTICATE {c}\r\nGETINFO circuit-status\r\nQUIT\r\n".encode()); out=b""
while True:
    b=s.recv(4096)
    if not b: break
    out+=b
lines=[l for l in out.decode(errors="replace").splitlines() if " BUILT " in l]
print(len(lines),"built circuits; first:", (lines[0][:160] if lines else "-"))
PY
fi

say "7 kill switch: client core killed, then try to reach the internet"
pkill -f "sing-box run -c $C/client-$M.json"; sleep 2
cli ip link show gl0 >/dev/null 2>&1 && echo "tun still up" | tee -a "$R/summary.txt" || echo "core stopped, tun gone" | tee -a "$R/summary.txt"
cli curl -s -m 8 https://example.com -o /dev/null && echo "LEAK: request succeeded with core down" | tee -a "$R/summary.txt" \
  || echo "killswitch: request blocked (expected)" | tee -a "$R/summary.txt"
cli getent hosts example.org >/dev/null && echo "LEAK: dns resolved with core down" | tee -a "$R/summary.txt" \
  || echo "killswitch: dns blocked (expected)" | tee -a "$R/summary.txt"

sleep 1; kill $TD 2>/dev/null; sleep 1
say "8 leak capture: packets on uplink not to 10.77.0.1:443"
N=$(tcpdump -nn -r "$R/leak.pcap" 2>/dev/null | wc -l); echo "leaked packets: $N" | tee -a "$R/summary.txt"
[ "$N" -gt 0 ] && tcpdump -nn -r "$R/leak.pcap" 2>/dev/null | head -20 | tee -a "$R/summary.txt"

cli nft delete table inet glks 2>/dev/null
pkill -f "$B/xray run -c $C/server.json" 2>/dev/null
echo "done: $R/summary.txt"

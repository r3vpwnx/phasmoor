#!/bin/bash
# Run the Phase 0 client checks against a real server, from a namespace that can reach ONLY the server.
#   sudo ./client-check.sh '<vless link>' <out-dir>
# The namespace gl2-cli uses the gl2-c end of the veth that vm.sh created (host side 10.88.0.1).
set -uo pipefail
LINK=${1:?link}; R=${2:?out dir}; D=${GL_DIR:-/scratch/phasmoor-p1}; B=${GL_BIN:-/scratch/phasmoor-spike/bin}
mkdir -p "$R"; : > "$R/summary.txt"
say() { echo "== $*" | tee -a "$R/summary.txt"; }
cli() { ip netns exec gl2-cli "$@"; }
SRV=$(python3 "$D/client/link2singbox.py" "$LINK" --info | python3 -c "import json,sys;print(json.load(sys.stdin)['host'])")
MODE=$(python3 "$D/client/link2singbox.py" "$LINK" --info | python3 -c "import json,sys;print(json.load(sys.stdin)['mode'])")
SECRET=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
python3 "$D/client/link2singbox.py" "$LINK" --api-secret "$SECRET" --log "$R/sing-box.log" > "$R/client.json"
"$B/sing-box" check -c "$R/client.json" || { echo "client config invalid"; exit 1; }

ip netns add gl2-cli 2>/dev/null || true
ip link set gl2-c netns gl2-cli 2>/dev/null || true
cli sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 net.ipv6.conf.gl2-c.disable_ipv6=1
cli ip addr add 10.88.0.2/30 dev gl2-c 2>/dev/null || true; cli ip link set gl2-c up; cli ip link set lo up
cli ip route replace default via 10.88.0.1
mkdir -p /etc/netns/gl2-cli; echo "nameserver 1.1.1.1" > /etc/netns/gl2-cli/resolv.conf
cli nft -f - <<EOF || { echo "FATAL: kill switch rules did not load; refusing to test"; exit 1; }
table inet glks
delete table inet glks
table inet glks {
  chain out {
    type filter hook output priority 0; policy drop;
    oif lo accept
    oifname "gl0" accept
    ip daddr $SRV tcp dport 443 accept
  }
}
EOF
cli nft list chain inet glks out | grep -q "policy drop" || { echo "FATAL: kill switch not active"; exit 1; }
echo "kill switch loaded" >> "$R/summary.txt"
cli tcpdump -Q out -i gl2-c -nn -U -w "$R/leak.pcap" "not arp and not (host $SRV and tcp port 443)" >/dev/null 2>&1 &
sleep 1
cli "$B/sing-box" run -c "$R/client.json" > "$R/sing-box.out" 2>&1 &
sleep 4
say "mode: $MODE  server: $SRV"
say "exit"; echo "exit ip: $(cli curl -s -m 40 https://api.ipify.org)" | tee -a "$R/summary.txt"
echo "tor check: $(cli curl -s -m 40 https://check.torproject.org/api/ip || echo unreachable)" | tee -a "$R/summary.txt"
say "dns"; cli getent hosts example.com | head -2 | tee -a "$R/summary.txt"
say "udp (NTP)"; cli python3 -c "
import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.settimeout(6)
try: s.sendto(b'\x1b'+47*b'\0',('162.159.200.1',123)); print('udp: answer',len(s.recv(512)),'bytes')
except Exception as e: print('udp: no answer (',type(e).__name__,')')" | tee -a "$R/summary.txt"
say "private-network block on the server (10.0.2.2:22 = the VM host's SSH, reachable only from the server side)"
B=$(cli timeout 8 bash -c 'exec 3<>/dev/tcp/10.0.2.2/22 && head -c 20 <&3' 2>/dev/null | tr -dc '[:print:]')
[ -n "$B" ] && echo "LEAK: reached a private address through the server ($B)" | tee -a "$R/summary.txt" || echo "private address: blocked (expected)" | tee -a "$R/summary.txt"
say "throughput"; RX0=$(cli cat /sys/class/net/gl0/statistics/rx_bytes)
cli curl -s -m 120 -o /dev/null -w 'download: %{speed_download} B/s, %{size_download} bytes\n' "https://speed.cloudflare.com/__down?bytes=10000000" | tee -a "$R/summary.txt"
echo "tun rx bytes during download: $(( $(cli cat /sys/class/net/gl0/statistics/rx_bytes) - RX0 ))" | tee -a "$R/summary.txt"
say "kill switch"; pkill -f "sing-box run -c $R/client.json"; sleep 2
cli curl -s -m 8 -o /dev/null https://example.com && echo "LEAK: request worked with core down" | tee -a "$R/summary.txt" || echo "killswitch: blocked (expected)" | tee -a "$R/summary.txt"
sleep 1; pkill -f "tcpdump -Q out -i gl2-c"; sleep 1
say "leaked packets: $(tcpdump -nn -r "$R/leak.pcap" 2>/dev/null | wc -l)"
cli nft delete table inet glks

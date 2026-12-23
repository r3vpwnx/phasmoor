#!/bin/bash
# Runs INSIDE the desktop test VM as root, detached (the kill switch cuts the test SSH session while connected).
# Results go to /var/tmp/gl-suite.txt. Expects: phasmoor 0.1.0 installed, the app running in tester's
# desktop session, ~/Phasmoor_0.1.1_amd64.deb and ~/p2-dana.txt in /home/debian.
set -u
OUT=/var/tmp/gl-suite.txt; : > "$OUT"
log() { echo "$*" | tee -a "$OUT"; }
IF=$(ip route show default | awk '{print $5; exit}')
X() { sudo -u tester env DISPLAY=:0 XAUTHORITY=/home/tester/.Xauthority "$@"; }
helper_as() {  # helper_as USER JSON
  local who=$1; shift
  printf '%s\n' "$1" | sudo -u "$who" python3 -c 'import socket,sys;s=socket.socket(socket.AF_UNIX);s.connect("/run/phasmoor/helper.sock");s.sendall(sys.stdin.buffer.read());print(s.recv(8192).decode().strip()[:140])'
}
phase() { helper_as root '{"cmd":"status"}' | grep -o '"phase":"[a-z]*"'; }
ks() { nft list chain inet phasmoor_ks out 2>/dev/null | grep -c "policy drop"; }
v6() { cat /proc/sys/net/ipv6/conf/$IF/disable_ipv6; }
LINK=$(cat /home/debian/p2-dana.txt)
log "== suite start $(date -u +%FT%TZ)  nic=$IF  ipv6 before=$(v6)"

# --- leak capture for everything while connected/blocked
rm -f /var/tmp/leak.pcap
tcpdump -Q out -i "$IF" -nn -U -w /var/tmp/leak.pcap "not arp and not (host 10.88.0.1 and tcp port 443) and not (tcp src port 22)" >/dev/null 2>&1 &
TD=$!; sleep 1

# --- 1. connect from the GUI (click in tester's active session: polkit allow_active, no password)
X xdotool mousemove 195 435 click 1; sleep 30
log "1 GUI connect: $(phase)  killswitch=$(ks)  ipv6 now=$(v6)"
log "  exit: $(sudo -u tester curl -s -m 30 https://api.country.is/)"
log "  dns:  $(getent hosts example.com | head -1)"
log "  ipv6 reach: $(curl -6 -s -m 6 -o /dev/null -w %{http_code} https://[2606:4700:4700::1111]/ || echo blocked)"

# --- 2. polkit: callers without an active session are refused
log "2 status as debian (ssh-less, no session): $(helper_as debian '{"cmd":"status"}')"
log "  disconnect as mallory (other user, no session): $(helper_as mallory '{"cmd":"disconnect"}')"
log "  phase after mallory: $(phase)"

# --- 3. container-style forwarded traffic (netns + veth + masquerade, like docker0)
ip netns add ctr; ip link add vh type veth peer name vc; ip link set vc netns ctr
ip addr add 172.31.99.1/30 dev vh; ip link set vh up
ip -n ctr addr add 172.31.99.2/30 dev vc; ip -n ctr link set vc up; ip -n ctr link set lo up; ip -n ctr route add default via 172.31.99.1
mkdir -p /etc/netns/ctr; echo "nameserver 1.1.1.1" > /etc/netns/ctr/resolv.conf
sysctl -qw net.ipv4.ip_forward=1
nft -f - <<EOF
table ip ctrnat {
  chain post {
    type nat hook postrouting priority srcnat;
    ip saddr 172.31.99.0/30 masquerade
  }
}
EOF
log "3 container while connected: exit=$(ip netns exec ctr curl -s -m 25 https://api.country.is/ || echo none)"
pkill -x sing-box; sleep 3
log "  core killed: $(phase) killswitch=$(ks)"
log "  container while BLOCKED: $(ip netns exec ctr curl -s -m 8 -o /dev/null -w %{http_code} https://example.com || true) (000 = blocked)"
log "  host while BLOCKED:      $(curl -s -m 8 -o /dev/null -w %{http_code} https://example.com || true) (000 = blocked)"

# --- 4. upgrade to 0.1.1 while connected: the kill switch must survive
log "4 reconnect: $(helper_as root "{\"cmd\":\"connect\",\"link\":\"$LINK\",\"allow_lan\":false}")"
sleep 3; log "  before upgrade: $(phase) killswitch=$(ks)"
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq /home/debian/Phasmoor_0.1.1_amd64.deb >/var/tmp/upgrade.log 2>&1
log "  upgrade rc=$? version=$(dpkg-query -W -f '${Version}' phasmoor)"
sleep 3
log "  after upgrade: $(phase) killswitch=$(ks)  traffic=$(curl -s -m 8 -o /dev/null -w %{http_code} https://example.com || true) (000 = still protected)"
log "  reconnect after upgrade: $(helper_as root "{\"cmd\":\"connect\",\"link\":\"$LINK\",\"allow_lan\":false}")"
sleep 3; log "  exit: $(curl -s -m 30 https://api.country.is/)"

# --- leak count for the protected period
sleep 1; kill $TD; sleep 1
log "5 leaked packets while connected/blocked: $(tcpdump -nn -r /var/tmp/leak.pcap 2>/dev/null | wc -l)"
tcpdump -nn -r /var/tmp/leak.pcap 2>/dev/null | head -5 | tee -a "$OUT"

# --- 6. remove: everything undone
ip netns del ctr; nft delete table ip ctrnat; ip link del vh 2>/dev/null; rm -rf /etc/netns/ctr
DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq phasmoor >/var/tmp/remove.log 2>&1
log "6 remove rc=$? killswitch tables=$(nft list tables | grep -c phasmoor) ipv6=$(v6) helper=$(systemctl is-active phasmoor-helper 2>/dev/null) run_dir=$(ls /run/phasmoor 2>/dev/null | wc -l)"
log "  internet after remove: $(curl -s -m 15 -o /dev/null -w %{http_code} https://example.com)"
log "== suite end"

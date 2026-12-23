#!/bin/bash
# Runs INSIDE a test VM as root, detached (the kill switch cuts the test SSH session while connected).
# Package install + helper behaviour without a desktop: connect as root, leak checks, blocked state, ruleset flush,
# polkit refusal for a sessionless user, disconnect, remove. Results: /var/tmp/pm-headless.txt
# Expects /home/debian/Phasmoor_0.1.0_amd64.deb and /home/debian/link.txt
set -u
OUT=/var/tmp/pm-headless.txt; : > "$OUT"
log() { echo "$*" | tee -a "$OUT"; }
IF=$(ip route show default | awk '{print $5; exit}')
call() {  # call USER JSON
  printf '%s\n' "$2" | sudo -u "$1" python3 -c 'import socket,sys;s=socket.socket(socket.AF_UNIX);s.connect("/run/phasmoor/helper.sock");s.sendall(sys.stdin.buffer.read());print(s.recv(8192).decode().strip()[:140])'
}
phase() { call root '{"cmd":"status"}' | grep -o '"phase":"[a-z]*"'; }
ks() { nft list chain inet phasmoor_ks out 2>/dev/null | grep -c "policy drop"; }
v6() { cat /proc/sys/net/ipv6/conf/$IF/disable_ipv6; }
LINK=$(cat /home/debian/link.txt)
log "== headless suite $(. /etc/os-release; echo $PRETTY_NAME) glibc=$(ldd --version | head -1 | awk '{print $NF}')"

DEBIAN_FRONTEND=noninteractive apt-get install -y -qq /home/debian/Phasmoor_0.1.0_amd64.deb >/var/tmp/pm-install.log 2>&1
log "1 install rc=$? version=$(dpkg-query -W -f '${Version}' phasmoor) helper=$(systemctl is-active phasmoor-helper) missing_libs=$(ldd /usr/bin/phasmoor-desktop | grep -c 'not found')"
log "  ipv6 before=$(v6)"

rm -f /var/tmp/leak.pcap
tcpdump -Q out -i "$IF" -nn -U -w /var/tmp/leak.pcap "not arp and not (host 10.88.0.1 and tcp port 443) and not (tcp src port 22)" >/dev/null 2>&1 &
TD=$!; sleep 1
log "2 connect: $(call root "{\"cmd\":\"connect\",\"link\":\"$LINK\",\"allow_lan\":false}")"
sleep 3
log "  $(phase) killswitch=$(ks) ipv6=$(v6)"
log "  exit: $(curl -s -m 30 https://api.country.is/)"
log "  dns:  $(getent hosts example.com | head -1)"
log "  ipv6 reach: $(curl -6 -s -m 6 -o /dev/null -w %{http_code} https://[2606:4700:4700::1111]/ || echo blocked)"
timeout 12 tcpdump -i any -nn -c 30 udp port 123 > /var/tmp/udp-any.txt 2>&1 &
sleep 1
log "  udp: $(python3 -c "
import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.settimeout(5)
try:
    s.sendto(b'\x1b'+47*b'\0',('162.159.200.1',123)); d,a=s.recvfrom(512); print('answer from', a, len(d), 'bytes')
except Exception as e: print('blocked')")"
sleep 6; log "  udp/123 seen on any interface:"; grep -v -E "^(tcpdump|listening)" /var/tmp/udp-any.txt | tee -a "$OUT"
log "3 sessionless user asks for status: $(call debian '{"cmd":"status"}')"
pkill -x sing-box; sleep 2
log "4 core killed: $(phase) killswitch=$(ks) traffic=$(curl -s -m 6 -o /dev/null -w %{http_code} https://example.com || true)"
nft flush ruleset; sleep 2
log "5 ruleset flushed while blocked: killswitch=$(ks) traffic=$(curl -s -m 6 -o /dev/null -w %{http_code} https://example.com || true)"
sleep 1; kill $TD; sleep 1
log "6 leaked packets: $(tcpdump -nn -r /var/tmp/leak.pcap 2>/dev/null | wc -l)"
tcpdump -nn -r /var/tmp/leak.pcap 2>/dev/null | head -5 | tee -a "$OUT"
log "7 disconnect: $(call root '{"cmd":"disconnect"}') killswitch=$(ks) ipv6=$(v6)"
DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq phasmoor >/var/tmp/pm-remove.log 2>&1
log "8 remove rc=$? helper=$(systemctl is-active phasmoor-helper 2>/dev/null) tables=$(nft list tables | grep -c phasmoor) run_dir=$(ls -d /run/phasmoor 2>/dev/null | wc -l) internet=$(curl -s -m 15 -o /dev/null -w %{http_code} https://example.com)"
log "== end"

#!/bin/bash
# Phasmoor Phase 0 lab: two network namespaces on one box.
#   host <-veth-> gl-srv (the "VPS": Xray + Tor, internet via host NAT)
#   gl-srv <-veth-> gl-cli (the "user": can reach ONLY 10.77.0.1, like a censored network)
# gl-srv has forwarding OFF, so gl-cli has no path to the internet except the tunnel.
# Usage: sudo ./lab.sh up | down | status
set -euo pipefail
D=${GL_DIR:-/scratch/phasmoor-spike}
WAN=$(ip route show default | awk '{print $5; exit}')

up() {
  ip netns add gl-srv; ip netns add gl-cli
  ip link add gl-h type veth peer name gl-s0; ip link set gl-s0 netns gl-srv
  ip addr add 10.66.0.1/30 dev gl-h; ip link set gl-h up
  ip -n gl-srv addr add 10.66.0.2/30 dev gl-s0; ip -n gl-srv link set gl-s0 up
  ip -n gl-srv link set lo up; ip -n gl-srv route add default via 10.66.0.1
  ip link add gl-s1 netns gl-srv type veth peer name gl-c0 netns gl-cli
  ip -n gl-srv addr add 10.77.0.1/30 dev gl-s1; ip -n gl-srv link set gl-s1 up
  # IPv6 off on the client uplink BEFORE it comes up: kernel ND/MLD packets otherwise leave even with an nft drop policy
  ip netns exec gl-cli sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 net.ipv6.conf.gl-c0.disable_ipv6=1
  ip -n gl-cli addr add 10.77.0.2/30 dev gl-c0; ip -n gl-cli link set gl-c0 up
  ip -n gl-cli link set lo up; ip -n gl-cli route add default via 10.77.0.1
  ip netns exec gl-srv sysctl -qw net.ipv4.ip_forward=0
  ip netns exec gl-cli sysctl -qw net.ipv6.conf.all.disable_ipv6=1
  # host side: NAT only the srv subnet, in our own table (removed on down)
  cat /proc/sys/net/ipv4/ip_forward > "$D/.host_ip_forward"; sysctl -qw net.ipv4.ip_forward=1
  nft -f - <<EOF
table ip phasmoor {
  chain glpost { type nat hook postrouting priority srcnat; ip saddr 10.66.0.0/30 oifname "$WAN" masquerade; }
  chain glfwd { type filter hook forward priority filter - 1; policy accept;
    iifname "gl-h" ip saddr != 10.66.0.0/30 drop; }
}
EOF
  mkdir -p /etc/netns/gl-cli /etc/netns/gl-srv
  echo "nameserver 1.1.1.1" > /etc/netns/gl-cli/resolv.conf
  cp /etc/resolv.conf /etc/netns/gl-srv/resolv.conf
  echo "lab up (wan=$WAN)"
}

down() {
  ip netns pids gl-cli 2>/dev/null | xargs -r kill 2>/dev/null || true
  ip netns pids gl-srv 2>/dev/null | xargs -r kill 2>/dev/null || true
  sleep 1
  ip netns del gl-cli 2>/dev/null || true; ip netns del gl-srv 2>/dev/null || true
  ip link del gl-h 2>/dev/null || true
  nft delete table ip phasmoor 2>/dev/null || true
  [ -f "$D/.host_ip_forward" ] && sysctl -qw net.ipv4.ip_forward="$(cat "$D/.host_ip_forward")" && rm -f "$D/.host_ip_forward"
  rm -rf /etc/netns/gl-cli /etc/netns/gl-srv
  echo "lab down"
}

status() { ip netns list | grep gl- || echo "no lab"; nft list table ip phasmoor >/dev/null 2>&1 && echo "nat table present"; }

"${1:-status}"

#!/bin/bash
# Generate server (Xray) and client (sing-box) configs for the spike.
# Two users on one VLESS+Reality inbound: "private" -> direct, "anon" -> local Tor SOCKS (UDP blocked).
# Usage: ./gen.sh   (writes $D/conf/*.json and $D/conf/secrets.env)
set -euo pipefail
D=${GL_DIR:-/scratch/phasmoor-spike}; B=$D/bin; C=$D/conf; mkdir -p "$C" "$D/tor"
SNI=${GL_SNI:-www.debian.org}

KEYS=$("$B/xray" x25519)
PRIV=$(echo "$KEYS" | awk -F': *' 'NR==1{print $2}')
PUB=$(echo "$KEYS"  | awk -F': *' 'NR==2{print $2}')
U_PRIV=$("$B/xray" uuid); U_ANON=$("$B/xray" uuid)
SID=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')
API_SECRET=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
printf 'PRIV=%s\nPUB=%s\nU_PRIV=%s\nU_ANON=%s\nSID=%s\nAPI_SECRET=%s\nSNI=%s\n' \
  "$PRIV" "$PUB" "$U_PRIV" "$U_ANON" "$SID" "$API_SECRET" "$SNI" > "$C/secrets.env"; chmod 600 "$C/secrets.env"

cat > "$C/server.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "listen": "10.77.0.1", "port": 443, "protocol": "vless",
    "settings": {"decryption": "none", "clients": [
      {"id": "$U_PRIV", "flow": "xtls-rprx-vision", "email": "private"},
      {"id": "$U_ANON", "flow": "xtls-rprx-vision", "email": "anon"}]},
    "streamSettings": {"network": "tcp", "security": "reality", "realitySettings": {
      "dest": "$SNI:443", "serverNames": ["$SNI"], "privateKey": "$PRIV", "shortIds": ["$SID"]}},
    "sniffing": {"enabled": true, "destOverride": ["http", "tls"], "routeOnly": true}}],
  "outbounds": [
    {"protocol": "freedom", "tag": "direct"},
    {"protocol": "socks", "tag": "tor", "settings": {"address": "127.0.0.1", "port": 9050}},
    {"protocol": "blackhole", "tag": "block"}],
  "routing": {"rules": [
    {"type": "field", "user": ["anon"], "network": "udp", "outboundTag": "block"},
    {"type": "field", "user": ["anon"], "outboundTag": "tor"}]}
}
EOF

cat > "$C/torrc" <<EOF
DataDirectory $D/tor
SocksPort 127.0.0.1:9050
ControlPort 127.0.0.1:9051
CookieAuthentication 1
Log notice file $D/tor/notice.log
EOF

client() {   # $1 = mode name, $2 = uuid
cat > "$C/client-$1.json" <<EOF
{
  "log": {"level": "warn", "output": "$D/sb-$1.log"},
  "dns": {"servers": [{"type": "tcp", "tag": "remote", "server": "1.1.1.1", "detour": "proxy"}],
          "strategy": "ipv4_only"},
  "inbounds": [{"type": "tun", "tag": "tun-in", "interface_name": "gl0", "address": ["172.19.0.1/30"],
                "auto_route": true, "strict_route": true, "stack": "system"}],
  "outbounds": [
    {"type": "vless", "tag": "proxy", "server": "10.77.0.1", "server_port": 443, "uuid": "$2",
     "flow": "xtls-rprx-vision",
     "tls": {"enabled": true, "server_name": "$SNI", "utls": {"enabled": true, "fingerprint": "chrome"},
             "reality": {"enabled": true, "public_key": "$PUB", "short_id": "$SID"}}},
    {"type": "direct", "tag": "direct"}],
  "route": {"rules": [{"action": "sniff"}, {"protocol": "dns", "action": "hijack-dns"}],
            "final": "proxy", "auto_detect_interface": true},
  "experimental": {"clash_api": {"external_controller": "127.0.0.1:9090", "secret": "$API_SECRET"}}
}
EOF
}
client private "$U_PRIV"; client anon "$U_ANON"

"$B/xray" run -test -c "$C/server.json" >/dev/null || { echo "server.json INVALID"; "$B/xray" run -test -c "$C/server.json" | tail -3; exit 1; }; echo "server.json OK"
for m in private anon; do "$B/sing-box" check -c "$C/client-$m.json" && echo "client-$m.json OK"; done
echo "vless://$U_ANON@10.77.0.1:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$SNI&fp=chrome&pbk=$PUB&sid=$SID&type=tcp#phasmoor-anon" > "$C/link-anon.txt"

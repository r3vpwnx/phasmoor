//! Phasmoor core: link parsing, sing-box client config and kill-switch rules.
//! Shared by the privileged helper (which is the only thing that uses the output) and the desktop app
//! (which only parses links to show them). The helper never accepts a raw sing-box config from the GUI:
//! it builds one here from a parsed link, so an unprivileged caller cannot make root write files or open
//! listeners through config options.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::net::IpAddr;

pub const TUN: &str = "pm0";
pub const KS_TABLE: &str = "phasmoor_ks";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    Private,
    Anon,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Node {
    pub name: String,
    pub uuid: String,
    pub host: String,
    pub port: u16,
    pub sni: String,
    pub public_key: String,
    pub short_id: String,
    pub fingerprint: String,
    pub flow: String,
    pub mode: Mode,
    /// key for the server's exit control service (pmk=); never sent to the helper's sing-box config
    #[serde(default)]
    pub ctl_token: Option<String>,
    /// the link carries phasmoor-server's pm= parameter. Only a HINT: anyone can add it to a link, so whether a
    /// node is the user's own server is decided by the user on import, never by this field.
    #[serde(default)]
    pub phasmoor_link: bool,
}

fn valid(s: &str, extra: &str) -> bool {
    !s.is_empty() && s.len() <= 255 && s.chars().all(|c| c.is_ascii_alphanumeric() || extra.contains(c))
}

/// Parse a `vless://` Reality link (as printed by phasmoor-server or other panels).
/// Characters that change how text is displayed (bidi overrides, zero-width): used to spoof names.
fn is_format_char(c: char) -> bool {
    matches!(c as u32, 0x00AD | 0x061C | 0x180E | 0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF)
}

pub fn parse_link(link: &str) -> Result<Node, String> {
    if link.len() > 2048 {
        return Err("link is too long".into());
    }
    let u = url::Url::parse(link.trim()).map_err(|e| format!("not a valid link: {e}"))?;
    if u.scheme() != "vless" {
        return Err("not a vless:// link".into());
    }
    let q: std::collections::HashMap<String, String> = u.query_pairs().into_owned().collect();
    let get = |k: &str| q.get(k).cloned().unwrap_or_default();
    if get("security") != "reality" {
        return Err("only VLESS + Reality links are supported".into());
    }
    if !get("type").is_empty() && get("type") != "tcp" {
        return Err(format!("transport '{}' is not supported yet (tcp only)", get("type")));
    }
    let mode_param = if q.contains_key("pm") { get("pm") } else { get("gl") };
    let mode = match mode_param.as_str() {
        "" | "private" => Mode::Private,
        "anon" => Mode::Anon,
        m => return Err(format!("unknown mode pm={m}")),
    };
    let host = u.host_str().ok_or("link has no server address")?.trim_matches(['[', ']']).to_string();
    let node = Node {
        name: urlencoding_decode(u.fragment().unwrap_or("phasmoor")),
        uuid: urlencoding_decode(u.username()),
        host,
        port: u.port().unwrap_or(443),
        sni: get("sni"),
        public_key: get("pbk"),
        short_id: get("sid"),
        fingerprint: if get("fp").is_empty() { "chrome".into() } else { get("fp") },
        flow: if get("flow").is_empty() { "xtls-rprx-vision".into() } else { get("flow") },
        mode,
        ctl_token: Some(if q.contains_key("pmk") { get("pmk") } else { get("glk") }).filter(|t| !t.is_empty()),
        phasmoor_link: !mode_param.is_empty(),
    };
    // strict validation: these values end up in a config run as root
    if !valid(&node.uuid, "-") || node.uuid.len() != 36 {
        return Err("bad user id in link".into());
    }
    if !valid(&node.host, ".-:") {
        return Err("bad server address in link".into());
    }
    if let Ok(ip) = node.host.parse::<IpAddr>() {
        let local = match ip {
            IpAddr::V4(v) => v.is_loopback() || v.is_unspecified() || v.is_link_local() || v.is_multicast() || v.is_broadcast(),
            IpAddr::V6(v) => v.is_loopback() || v.is_unspecified() || v.is_multicast() || (v.segments()[0] & 0xffc0) == 0xfe80,
        };
        if local {
            return Err("server address is a local or special address".into());
        }
    }
    if node.port == 0 {
        return Err("bad port in link".into());
    }
    if !valid(&node.sni, ".-") {
        return Err("bad sni in link".into());
    }
    if !valid(&node.public_key, "-_") {
        return Err("bad public key in link".into());
    }
    if !node.short_id.is_empty() && !node.short_id.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("bad short id in link".into());
    }
    if !valid(&node.fingerprint, "_") || !valid(&node.flow, "-") {
        return Err("bad fingerprint or flow in link".into());
    }
    if let Some(t) = &node.ctl_token {
        if t.len() != 32 || !t.chars().all(|c| c.is_ascii_hexdigit()) {
            return Err("bad control key in link".into());
        }
    }
    if node.name.len() > 64 || node.name.chars().any(|c| c.is_control() || is_format_char(c)) {
        return Err("bad name in link".into());
    }
    Ok(node)
}

fn urlencoding_decode(s: &str) -> String {
    url::form_urlencoded::parse(format!("x={}", s.replace('+', "%2B")).as_bytes())
        .next()
        .map(|(_, v)| v.into_owned())
        .unwrap_or_default()
}

/// The VLESS + Reality outbound for a node; `server` is an address or hostname.
pub fn vless_outbound(node: &Node, server: &str) -> Value {
    json!({
        "type": "vless", "tag": "proxy", "server": server, "server_port": node.port,
        "uuid": node.uuid, "flow": node.flow,
        "tls": {"enabled": true, "server_name": node.sni,
                "utls": {"enabled": true, "fingerprint": node.fingerprint},
                "reality": {"enabled": true, "public_key": node.public_key, "short_id": node.short_id}}
    })
}

/// Unprivileged test config: a local SOCKS/HTTP port into the node (password-protected, so other local users
/// cannot use or impersonate it), no TUN, no routes.
pub fn singbox_test_config(node: &Node, port: u16, user: &str, pass: &str) -> Value {
    json!({
        "log": {"level": "error"},
        "inbounds": [{"type": "mixed", "tag": "in", "listen": "127.0.0.1", "listen_port": port,
                      "users": [{"username": user, "password": pass}]}],
        "outbounds": [vless_outbound(node, &node.host)],
        "route": {"final": "proxy"}
    })
}

/// sing-box client config (TUN mode). `server_ip` is the resolved address of `node.host`.
pub fn singbox_config(node: &Node, server_ip: IpAddr) -> Value {
    let proxy = vless_outbound(node, &server_ip.to_string());
    let remote_dns = json!({"type": "tcp", "tag": "remote", "server": "1.1.1.1", "detour": "proxy"});
    let (dns, mut rules) = match node.mode {
        // Anonymous: A/AAAA get FakeIP answers, so names travel to the server and Tor resolves them at the exit.
        Mode::Anon => (
            json!({"servers": [remote_dns, {"type": "fakeip", "tag": "fakeip", "inet4_range": "198.18.0.0/15"}],
                   "rules": [{"query_type": ["A", "AAAA"], "server": "fakeip"}],
                   "final": "remote", "strategy": "ipv4_only"}),
            vec![json!({"action": "sniff"}), json!({"protocol": "dns", "action": "hijack-dns"})],
        ),
        Mode::Private => (
            json!({"servers": [remote_dns], "strategy": "ipv4_only"}),
            vec![json!({"action": "sniff"}), json!({"protocol": "dns", "action": "hijack-dns"})],
        ),
    };
    if node.mode == Mode::Anon {
        rules.push(json!({"network": "udp", "action": "reject"})); // Tor is TCP only: fail fast
    }
    json!({
        "log": {"level": "warn"},
        "dns": dns,
        "inbounds": [{"type": "tun", "tag": "tun-in", "interface_name": TUN, "address": ["172.19.0.1/30"],
                      "auto_route": true, "strict_route": true, "stack": "system"}],
        "outbounds": [proxy, {"type": "direct", "tag": "direct"}],
        "route": {"rules": rules, "final": "proxy", "auto_detect_interface": true,
                  "default_domain_resolver": "remote"}
    })
}

const LAN: &str = "10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10";

/// nftables kill switch. While loaded, nothing leaves except loopback, the tunnel and the one server address:port,
/// for local processes (output) AND forwarded traffic (containers, VMs). DHCP is allowed only as broadcast, so
/// leases still renew. With `allow_lan`, the local network is reachable but DNS to it is not (a LAN or ISP
/// resolver would see every lookup). IPv6 is dropped except to an IPv6 server.
/// `server = None` gives a drop-only table (used when the helper finds an old kill switch with no node).
/// `block_udp` (Anonymous mode): Tor carries TCP only, so the kernel drops every UDP packet into the tunnel except
/// DNS to port 53 (answered by the tunnel itself with FakeIP). Enforced here as well as in sing-box and on the server.
pub fn killswitch_rules(server: Option<IpAddr>, port: u16, allow_lan: bool, block_udp: bool) -> String {
    let udp = if block_udp { format!("    oifname \"{TUN}\" udp dport != 53 drop\n") } else { String::new() };
    let mut r = format!(
        "table inet {t}\ndelete table inet {t}\ntable inet {t} {{\n  chain out {{\n    type filter hook output priority 0; policy drop;\n    oif lo accept\n{udp}    oifname \"{tun}\" accept\n",
        t = KS_TABLE, tun = TUN
    );
    // the counters give real on-the-wire byte counts for the dashboard
    match server {
        Some(IpAddr::V4(ip)) => r += &format!("    ip daddr {ip} tcp dport {port} counter accept comment \"pm-up\"\n"),
        Some(IpAddr::V6(ip)) => r += &format!("    ip6 daddr {ip} tcp dport {port} counter accept comment \"pm-up6\"\n"),
        None => {}
    }
    r += "    ip daddr 255.255.255.255 udp sport 68 udp dport 67 accept\n";
    if allow_lan {
        r += &format!("    ip daddr {{ {LAN} }} th dport {{ 53, 853 }} drop\n    ip daddr {{ {LAN} }} accept\n");
    }
    r += &format!(
        "  }}\n  chain forward {{\n    type filter hook forward priority 0; policy drop;\n{udp}    oifname \"{tun}\" accept\n    iifname \"{tun}\" accept\n    th dport {{ 53, 853 }} drop\n    ip saddr {{ {LAN} }} ip daddr {{ {LAN} }} accept\n  }}\n",
        tun = TUN
    );
    r += "  chain in {\n    type filter hook input priority 0; policy accept;\n";
    match server {
        Some(IpAddr::V4(ip)) => r += &format!("    ip saddr {ip} tcp sport {port} counter comment \"pm-down\"\n"),
        Some(IpAddr::V6(ip)) => r += &format!("    ip6 saddr {ip} tcp sport {port} counter comment \"pm-down6\"\n"),
        None => {}
    }
    r += "  }\n}\n";
    r
}

#[cfg(test)]
mod tests {
    use super::*;
    const L: &str = "vless://3f6dfb10-de4c-40af-ae1f-a452d04bb2ac@10.88.0.1:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.debian.org&fp=chrome&pbk=UXHT39RPzoIESsl5whyFSiYQMjxRDUbnYi0YkHZpfB4&sid=b7b6c638dc1fe24d&type=tcp&pm=anon#phasmoor-alice";

    #[test]
    fn parses_phasmoor_link() {
        let n = parse_link(L).unwrap();
        assert_eq!(n.mode, Mode::Anon);
        assert_eq!(n.port, 443);
        assert_eq!(n.name, "phasmoor-alice");
        assert_eq!(n.short_id, "b7b6c638dc1fe24d");
        assert_eq!(n.ctl_token, None);
        let k = parse_link(&L.replace("&pm=anon", "&pm=anon&pmk=b1a55f9276943dd312a002f5791712a0")).unwrap();
        assert_eq!(k.ctl_token.as_deref(), Some("b1a55f9276943dd312a002f5791712a0"));
        assert!(parse_link(&L.replace("&pm=anon", "&pm=anon&pmk=zz")).is_err());
        // links printed before the rename (gl=/glk=) still work
        let old = parse_link(&L.replace("&pm=anon", "&gl=anon&glk=b1a55f9276943dd312a002f5791712a0")).unwrap();
        assert_eq!(old.mode, Mode::Anon);
        assert_eq!(old.ctl_token.as_deref(), Some("b1a55f9276943dd312a002f5791712a0"));
    }

    #[test]
    fn rejects_injection() {
        assert!(parse_link(&L.replace("sni=www.debian.org", "sni=a%22b")).is_err());
        assert!(parse_link(&L.replace("security=reality", "security=tls")).is_err());
        assert!(parse_link("http://example.com").is_err());
    }

    #[test]
    fn killswitch_has_drop_policy() {
        let r = killswitch_rules(Some("10.88.0.1".parse().unwrap()), 443, false, false);
        assert!(r.contains("type filter hook output priority 0; policy drop;"));
        assert!(r.contains("type filter hook forward priority 0; policy drop;"));
        assert!(r.contains("ip daddr 10.88.0.1 tcp dport 443 counter accept"));
        assert!(r.contains("comment \"pm-down\""));
        assert!(r.contains("ip daddr 255.255.255.255 udp sport 68 udp dport 67 accept"));
        let out_chain = r.split("chain forward").next().unwrap();
        assert!(!out_chain.contains("ip daddr { 10.0.0.0/8"), "LAN must not be open in the output chain without allow_lan");
        let lan = killswitch_rules(Some("10.88.0.1".parse().unwrap()), 443, true, false);
        let dns = lan.find("th dport { 53, 853 } drop").unwrap();
        assert!(dns < lan.find("ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10 } accept").unwrap());
        let none = killswitch_rules(None, 0, false, false);
        let anon = killswitch_rules(Some("10.88.0.1".parse().unwrap()), 443, false, true);
        assert!(anon.find("oifname \"pm0\" udp dport != 53 drop").unwrap() < anon.find("oifname \"pm0\" accept").unwrap());
        assert_eq!(anon.matches("udp dport != 53 drop").count(), 2, "output and forward chains");
        assert!(!none.contains("tcp dport"));
    }

    /// The rules must parse with the real nft (dry run, no changes). Skipped where nft is not installed.
    #[test]
    fn killswitch_rules_parse_with_nft() {
        if std::process::Command::new("nft").arg("--version").output().is_err() {
            return;
        }
        for (srv, lan, udp) in [(Some("10.88.0.1"), false, false), (Some("10.88.0.1"), true, true), (Some("2001:db8::1"), false, true), (None, false, false)] {
            let r = killswitch_rules(srv.map(|s| s.parse().unwrap()), 443, lan, udp).replace("delete table inet phasmoor_ks\n", "");
            let mut c = std::process::Command::new("nft").args(["-c", "-f", "-"]).stdin(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped()).spawn().unwrap();
            std::io::Write::write_all(c.stdin.as_mut().unwrap(), r.as_bytes()).unwrap();
            let o = c.wait_with_output().unwrap();
            let err = String::from_utf8_lossy(&o.stderr);
            assert!(o.status.success() || err.contains("Operation not permitted"), "nft rejected rules ({srv:?}, lan={lan}): {err}\n{r}");
        }
    }

    #[test]
    fn rejects_spoofing_and_local_targets() {
        assert!(parse_link(&L.replace("#phasmoor-alice", "#ghost%E2%80%AEecila")).is_err()); // RLO
        assert!(parse_link(&L.replace("@10.88.0.1:443", "@127.0.0.1:22")).is_err());
        assert!(parse_link(&L.replace("@10.88.0.1:443", "@169.254.169.254:443")).is_err());
        assert!(parse_link(&L.replace("@10.88.0.1:443", "@10.88.0.1:0")).is_err());
        assert!(parse_link(&format!("{L}{}", "x".repeat(3000))).is_err());
        assert!(parse_link(L).unwrap().phasmoor_link);
    }
}

//! phasmoor-helper: the only privileged part of Phasmoor Desktop (runs as root under systemd).
//!
//! It owns the kill switch, IPv6 state and the sing-box process. The GUI sends one JSON request per connection on
//! /run/phasmoor/helper.sock. Every request is authorised with polkit using the caller's kernel-reported
//! pid/start-time/uid, captured the moment the connection is accepted:
//!   - org.phasmoor.manage        (active session: allowed)  connect/disconnect/status by the tunnel's owner
//!   - org.phasmoor.manage-other  (admin password)           any other user touching an existing tunnel
//!
//! Fail closed: once connected, the kill switch stays loaded until the owner disconnects. If sing-box dies, the
//! rules disappear, or the helper restarts and finds them, the state is "blocked": nothing leaves the machine, and
//! the watchdog keeps re-applying the exact rules in every state except "off".

use phasmoor_core as core;
use serde_json::{json, Value};
use std::fs;
use std::io::{Read, Write};
use std::net::{IpAddr, ToSocketAddrs};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[cfg(all(feature = "dev-noauth", not(debug_assertions)))]
compile_error!("dev-noauth is for debug lab builds only; it must never be built in release mode");

const RUN: &str = "/run/phasmoor";
const SOCK: &str = "/run/phasmoor/helper.sock";
const V6_STATE: &str = "/run/phasmoor/ipv6.json";
const ACTION: &str = "org.phasmoor.manage";
const ACTION_OTHER: &str = "org.phasmoor.manage-other";
const MAX_CLIENTS: usize = 16;
const REQ_DEADLINE: Duration = Duration::from_secs(2);
const REQ_MAX: usize = 16 * 1024;

#[derive(Default)]
struct State {
    child: Option<Child>,
    node: Option<core::Node>,
    phase: &'static str, // off | connected | blocked
    reason: String,
    since: u64,
    owner: Option<u32>,
    rules: Option<String>, // the exact kill switch in force, re-applied by the watchdog
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn nft(input: Option<&str>, args: &[&str]) -> Result<String, String> {
    let mut c = Command::new("nft");
    c.args(args).stdout(Stdio::piped()).stderr(Stdio::piped());
    if input.is_some() {
        c.stdin(Stdio::piped());
    }
    let mut p = c.spawn().map_err(|e| format!("nft: {e}"))?;
    if let Some(i) = input {
        p.stdin.take().unwrap().write_all(i.as_bytes()).map_err(|e| e.to_string())?;
    }
    let o = p.wait_with_output().map_err(|e| e.to_string())?;
    if o.status.success() {
        Ok(String::from_utf8_lossy(&o.stdout).into())
    } else {
        Err(String::from_utf8_lossy(&o.stderr).trim().to_string())
    }
}

fn killswitch_active() -> bool {
    nft(None, &["list", "chain", "inet", core::KS_TABLE, "out"]).map(|s| s.contains("policy drop")).unwrap_or(false)
}

fn load_rules(rules: &str) -> Result<(), String> {
    nft(Some(rules), &["-f", "-"])?;
    if killswitch_active() { Ok(()) } else { Err("kill switch could not be confirmed".into()) }
}

/// (download, upload) bytes on the wire to/from the server, from the kill switch's counters.
fn wire_counters() -> (u64, u64) {
    let Ok(out) = nft(None, &["-j", "list", "table", "inet", core::KS_TABLE]) else { return (0, 0) };
    let v: Value = serde_json::from_str(&out).unwrap_or(json!({}));
    let (mut down, mut up) = (0u64, 0u64);
    for item in v["nftables"].as_array().into_iter().flatten() {
        let rule = &item["rule"];
        let comment = rule["comment"].as_str().unwrap_or("");
        let bytes = rule["expr"].as_array().into_iter().flatten().find_map(|e| e["counter"]["bytes"].as_u64()).unwrap_or(0);
        if comment.starts_with("pm-down") { down += bytes } else if comment.starts_with("pm-up") { up += bytes }
    }
    (down, up)
}

fn tun_up() -> bool {
    std::path::Path::new(&format!("/sys/class/net/{}", core::TUN)).exists()
}

fn singbox_bin() -> String {
    std::env::var("PHASMOOR_SINGBOX").unwrap_or_else(|_| "/usr/lib/phasmoor/sing-box".into())
}

fn stop_child(st: &mut State) {
    if let Some(mut c) = st.child.take() {
        unsafe { libc::kill(c.id() as i32, libc::SIGTERM) };
        let t = Instant::now();
        while t.elapsed() < Duration::from_secs(3) {
            if matches!(c.try_wait(), Ok(Some(_))) {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let _ = c.kill();
        let _ = c.wait();
    }
}

// ---------------------------------------------------------------- IPv6 (persisted, per interface, lo untouched)
fn v6_ifaces() -> Vec<String> {
    let mut v: Vec<String> = fs::read_dir("/proc/sys/net/ipv6/conf").into_iter().flatten().flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n != "lo" && n != "all" && n != core::TUN)
        .collect();
    v.sort();
    v
}

fn v6_disable() {
    // Save the user's original values only once (the file survives helper restarts and upgrades, never a
    // reboot), so a later reconnect can never record "already disabled" as the original. Disable every time.
    let saved_already = fs::metadata(V6_STATE).is_ok();
    let mut saved = serde_json::Map::new();
    for i in v6_ifaces() {
        let k = format!("/proc/sys/net/ipv6/conf/{i}/disable_ipv6");
        if let Ok(v) = fs::read_to_string(&k) {
            saved.insert(i, json!(v.trim()));
            let _ = fs::write(&k, "1");
        }
    }
    if !saved_already {
        let _ = write_private(V6_STATE, serde_json::to_string(&saved).unwrap().as_bytes());
    }
}

fn v6_restore() {
    let Ok(s) = fs::read_to_string(V6_STATE) else { return };
    if let Ok(Value::Object(m)) = serde_json::from_str::<Value>(&s) {
        for (i, v) in m {
            if i.contains('/') || i.contains("..") {
                continue;
            }
            let _ = fs::write(format!("/proc/sys/net/ipv6/conf/{i}/disable_ipv6"), v.as_str().unwrap_or("0"));
        }
    }
    let _ = fs::remove_file(V6_STATE);
}

/// Owner-only file, never following an existing path (removed first).
fn write_private(path: &str, data: &[u8]) -> std::io::Result<()> {
    let _ = fs::remove_file(path);
    let mut f = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
    f.write_all(data)
}

// ---------------------------------------------------------------- commands
struct ConnectPlan {
    node: core::Node,
    server_ip: IpAddr,
    allow_lan: bool,
}

/// Parse and resolve OUTSIDE the state lock: DNS can be slow.
fn plan_connect(req: &Value) -> Result<ConnectPlan, String> {
    let node = core::parse_link(req["link"].as_str().unwrap_or(""))?;
    let ips: Vec<IpAddr> = (node.host.as_str(), node.port).to_socket_addrs()
        .map_err(|e| format!("cannot resolve {}: {e} (while blocked, use a link with an IP address or disconnect first)", node.host))?
        .map(|s| s.ip()).collect();
    let server_ip = *ips.iter().find(|i| i.is_ipv4()).or(ips.first()).ok_or("server has no address")?;
    Ok(ConnectPlan { node, server_ip, allow_lan: req["allow_lan"].as_bool().unwrap_or(false) })
}

fn connect(st: &mut State, plan: ConnectPlan, uid: u32) -> Value {
    let ConnectPlan { node, server_ip, allow_lan } = plan;
    stop_child(st); // switching nodes: the old rules stay loaded until the new ones replace them atomically
    // 1. kill switch for exactly this server address, confirmed before anything else
    let rules = core::killswitch_rules(Some(server_ip), node.port, allow_lan, node.mode == core::Mode::Anon);
    if let Err(e) = load_rules(&rules) {
        if st.phase == "off" {
            let _ = nft(None, &["delete", "table", "inet", core::KS_TABLE]);
        }
        return json!({"ok": false, "error": format!("kill switch failed to load, not connecting: {e}")});
    }
    st.rules = Some(rules);
    st.owner = Some(uid);
    // 2. IPv6 off on physical interfaces (kernel ND/MLD would otherwise leave around the firewall),
    //    unless the server itself is IPv6 (then the inet drop policy alone guards IPv6)
    if server_ip.is_ipv4() {
        v6_disable();
    }
    // 3. config built here from the parsed link (never taken from the caller), then the core
    let path = format!("{RUN}/sing-box.json");
    if let Err(e) = write_private(&path, &serde_json::to_vec_pretty(&core::singbox_config(&node, server_ip)).unwrap()) {
        return blocked(st, Some(node), format!("cannot write config: {e}"));
    }
    let log = {
        let p = format!("{RUN}/sing-box.log");
        let _ = fs::remove_file(&p);
        fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(p).ok()
    };
    let mut cmd = Command::new(singbox_bin());
    cmd.args(["run", "-c", &path]).stdin(Stdio::null());
    match log {
        Some(l) => { cmd.stdout(l.try_clone().map(Stdio::from).unwrap_or(Stdio::null())).stderr(Stdio::from(l)); }
        None => { cmd.stdout(Stdio::null()).stderr(Stdio::null()); }
    }
    match cmd.spawn() {
        Ok(c) => st.child = Some(c),
        Err(e) => return blocked(st, Some(node), format!("cannot start sing-box: {e}")),
    }
    let t = Instant::now();
    while t.elapsed() < Duration::from_secs(10) {
        if let Some(c) = st.child.as_mut() {
            if let Ok(Some(_)) = c.try_wait() {
                break;
            }
        }
        if tun_up() {
            st.node = Some(node);
            st.phase = "connected";
            st.reason.clear();
            st.since = now();
            return json!({"ok": true});
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    stop_child(st);
    let tail = fs::read_to_string(format!("{RUN}/sing-box.log")).unwrap_or_default();
    let last = tail.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").chars().take(300).collect::<String>();
    blocked(st, Some(node), format!("The tunnel did not come up: {last}"))
}

fn blocked(st: &mut State, node: Option<core::Node>, reason: String) -> Value {
    st.phase = "blocked";
    st.reason = reason.clone();
    if node.is_some() {
        st.node = node;
    }
    json!({"ok": false, "blocked": true, "error": reason})
}

fn disconnect(st: &mut State) -> Value {
    stop_child(st);
    let _ = nft(None, &["delete", "table", "inet", core::KS_TABLE]);
    v6_restore();
    let _ = fs::remove_file(format!("{RUN}/sing-box.json"));
    *st = State { phase: "off", ..Default::default() };
    json!({"ok": true})
}

fn status(st: &State) -> Value {
    let (down, up) = wire_counters();
    json!({
        "ok": true, "phase": st.phase, "reason": st.reason, "since": st.since,
        "killswitch": killswitch_active(), "tun": tun_up(), "wire_down": down, "wire_up": up,
        "node": st.node.as_ref().map(|n| json!({"name": n.name, "host": n.host, "port": n.port, "mode": n.mode})),
    })
}

// ---------------------------------------------------------------- peers and authorisation
struct Peer {
    pid: i32,
    uid: u32,
    start: String,
}

/// Credentials and process start time, read immediately after accept (before the request is read).
fn peer(s: &UnixStream) -> Option<Peer> {
    let mut cred = libc::ucred { pid: 0, uid: 0, gid: 0 };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let r = unsafe {
        libc::getsockopt(s.as_raw_fd(), libc::SOL_SOCKET, libc::SO_PEERCRED, &mut cred as *mut _ as *mut libc::c_void, &mut len)
    };
    if r != 0 || cred.pid <= 0 {
        return None;
    }
    let stat = fs::read_to_string(format!("/proc/{}/stat", cred.pid)).ok()?;
    let start = stat.rsplit_once(')')?.1.split_whitespace().nth(19)?.to_string();
    start.parse::<u64>().ok()?;
    Some(Peer { pid: cred.pid, uid: cred.uid, start })
}

#[cfg(not(feature = "dev-noauth"))]
fn authorized(p: &Peer, action: &str) -> bool {
    if p.uid == 0 {
        return true;
    }
    Command::new("pkcheck")
        .args(["--action-id", action, "--process", &format!("{},{},{}", p.pid, p.start, p.uid), "--allow-user-interaction"])
        .stdout(Stdio::null()).stderr(Stdio::null())
        .status().map(|s| s.success()).unwrap_or(false)
}

#[cfg(feature = "dev-noauth")]
fn authorized(p: &Peer, action: &str) -> bool {
    // debug lab builds only (see compile_error above): trust exactly one uid, and never for "manage-other"
    action == ACTION && std::env::var("PHASMOOR_DEV_UID").ok().and_then(|v| v.parse::<u32>().ok()) == Some(p.uid)
}

/// One request line within a total deadline (not per read), capped in size.
fn read_request(s: &UnixStream) -> Option<Value> {
    let deadline = Instant::now() + REQ_DEADLINE;
    let mut buf = Vec::with_capacity(512);
    let mut chunk = [0u8; 1024];
    let mut r = s;
    loop {
        let left = deadline.checked_duration_since(Instant::now())?;
        r.set_read_timeout(Some(left.max(Duration::from_millis(1)))).ok()?;
        let n = r.read(&mut chunk).ok()?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
        if buf.contains(&b'\n') || buf.len() > REQ_MAX {
            break;
        }
    }
    if buf.len() > REQ_MAX {
        return None;
    }
    let line = buf.split(|b| *b == b'\n').next()?;
    serde_json::from_slice(line).ok()
}

fn handle(s: UnixStream, p: Peer, state: &Arc<Mutex<State>>) {
    let Some(req) = read_request(&s) else { return };
    let cmd = req["cmd"].as_str().unwrap_or("");
    let resp = (|| {
        if !matches!(cmd, "connect" | "disconnect" | "status") {
            return json!({"ok": false, "error": "unknown command"});
        }
        if !authorized(&p, ACTION) {
            return json!({"ok": false, "error": "not authorised (polkit org.phasmoor.manage)"});
        }
        // another user touching an existing tunnel needs an administrator
        let owner = state.lock().unwrap().owner;
        if cmd != "status" && owner.is_some() && owner != Some(p.uid) && !authorized(&p, ACTION_OTHER) {
            return json!({"ok": false, "error": "this tunnel belongs to another user (administrator authentication required)"});
        }
        match cmd {
            "connect" => match plan_connect(&req) {
                Ok(plan) => connect(&mut state.lock().unwrap(), plan, p.uid),
                Err(e) => json!({"ok": false, "error": e}),
            },
            "disconnect" => disconnect(&mut state.lock().unwrap()),
            _ => status(&state.lock().unwrap()),
        }
    })();
    let mut w = &s;
    let _ = w.write_all(format!("{resp}\n").as_bytes());
}

fn cleanup() {
    // package removal: undo everything without a running helper
    let _ = nft(None, &["delete", "table", "inet", core::KS_TABLE]);
    v6_restore();
    let _ = fs::remove_dir_all(RUN); // the service is already stopped; nothing of Phasmoor stays in /run
}

fn main() {
    if unsafe { libc::geteuid() } != 0 {
        eprintln!("phasmoor-helper must run as root (systemd service)");
        std::process::exit(1);
    }
    unsafe { libc::umask(0o077) }; // every file this process creates is owner-only
    if std::env::args().nth(1).as_deref() == Some("cleanup") {
        cleanup();
        return;
    }
    let _ = fs::create_dir_all(RUN);
    let _ = fs::set_permissions(RUN, fs::Permissions::from_mode(0o755));
    let _ = fs::remove_file(SOCK);
    let listener = UnixListener::bind(SOCK).expect("bind socket");
    // anyone may connect; every request is authorised with polkit on the peer's kernel credentials
    let _ = fs::set_permissions(SOCK, fs::Permissions::from_mode(0o666));

    let mut init = State { phase: "off", ..Default::default() };
    if killswitch_active() {
        // a kill switch from before a restart or upgrade: stay closed until someone disconnects
        init.phase = "blocked";
        init.reason = "The kill switch from the previous session is still on.".into();
        let drop_only = core::killswitch_rules(None, 0, false, false);
        if load_rules(&drop_only).is_ok() {
            init.rules = Some(drop_only);
        }
    }
    let state = Arc::new(Mutex::new(init));

    // watchdog: if sing-box exits, stay blocked; in every state but "off", keep the exact rules loaded
    let w = state.clone();
    std::thread::spawn(move || loop {
        std::thread::sleep(Duration::from_millis(500));
        let mut st = w.lock().unwrap();
        if st.phase == "off" {
            continue;
        }
        if st.phase == "connected" {
            let dead = match st.child.as_mut() { Some(c) => matches!(c.try_wait(), Ok(Some(_))), None => true };
            if dead {
                stop_child(&mut st);
                st.phase = "blocked";
                st.reason = "The tunnel stopped.".into();
            }
        }
        if !killswitch_active() {
            let rules = st.rules.clone().unwrap_or_else(|| core::killswitch_rules(None, 0, false, false));
            let _ = load_rules(&rules);
            if st.phase == "connected" {
                stop_child(&mut st);
                st.phase = "blocked";
            }
            st.reason = "The kill switch rules were removed by something else and have been put back.".into();
        }
    });

    eprintln!("phasmoor-helper listening on {SOCK}");
    let clients = Arc::new(AtomicUsize::new(0));
    for conn in listener.incoming() {
        let s = match conn {
            Ok(s) => s,
            Err(_) => {
                std::thread::sleep(Duration::from_millis(100)); // e.g. EMFILE: back off instead of spinning
                continue;
            }
        };
        let Some(p) = peer(&s) else { continue };
        if clients.fetch_add(1, Ordering::SeqCst) >= MAX_CLIENTS {
            clients.fetch_sub(1, Ordering::SeqCst);
            continue; // drop: too many clients at once
        }
        let (st, c) = (state.clone(), clients.clone());
        let spawned = std::thread::Builder::new().spawn(move || {
            handle(s, p, &st);
            c.fetch_sub(1, Ordering::SeqCst);
        });
        if spawned.is_err() {
            clients.fetch_sub(1, Ordering::SeqCst);
        }
    }
}

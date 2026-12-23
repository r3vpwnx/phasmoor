//! Phasmoor Desktop backend: node store, helper client, live stats, leak test and the tray icon.
//! The GUI runs as the normal user. Everything privileged goes through phasmoor-helper.

use phasmoor_core as core;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpStream, ToSocketAddrs, UdpSocket};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::image::Image;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, State};

const SOCK: &str = "/run/phasmoor/helper.sock";
const ICON_OFF: &[u8] = include_bytes!("../icons/tray-off.png");
const ICON_BUSY: &[u8] = include_bytes!("../icons/tray-busy.png");
const ICON_ON: &[u8] = include_bytes!("../icons/tray-on.png");
const ICON_BAD: &[u8] = include_bytes!("../icons/tray-bad.png");

#[derive(Clone, Serialize, Deserialize)]
struct Saved {
    id: String,
    link: String,
    added: u64,
    /// set by the user on import ("this is my own phasmoor-server"), never taken from the link
    #[serde(default)]
    owned: bool,
}

#[derive(Clone, Serialize, Deserialize, Default)]
struct Settings {
    allow_lan: bool,
    selected: Option<String>,
}

#[derive(Default)]
struct App {
    nodes: Vec<Saved>,
    settings: Settings,
    busy: bool,
    leak: Option<Value>,
    last_phase: String,
}

struct Shared(Mutex<App>);

#[derive(Serialize)]
struct NodeView {
    id: String,
    name: String,
    host: String,
    port: u16,
    mode: core::Mode,
    owned: bool,
    selected: bool,
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn store_dir(app: &AppHandle) -> Option<PathBuf> {
    let d = app.path().app_config_dir().ok()?;
    std::fs::create_dir_all(&d).ok()?;
    std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o700)).ok()?;
    Some(d)
}

fn save(app: &AppHandle, a: &App) {
    let Some(d) = store_dir(app) else { return };
    for (name, val) in [("nodes.json", json!(a.nodes)), ("settings.json", json!(a.settings))] {
        // node links hold the user's credentials: owner-only, written to a temp file and renamed (atomic)
        let tmp = d.join(format!(".{name}.tmp"));
        let _ = std::fs::remove_file(&tmp);
        let ok = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)
            .and_then(|mut f| f.write_all(&serde_json::to_vec_pretty(&val).unwrap()).and_then(|_| f.sync_all()));
        if ok.is_ok() {
            let _ = std::fs::rename(&tmp, d.join(name));
        }
    }
}

fn rand_hex(n: usize) -> String {
    let mut b = vec![0u8; n];
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        let _ = std::io::Read::read_exact(&mut f, &mut b);
    }
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// JSON from an HTTP response, read with a size cap (a hostile server could stream forever).
fn read_json(r: ureq::Response) -> Result<Value, String> {
    serde_json::from_reader(std::io::Read::take(r.into_reader(), 256 * 1024)).map_err(|e| e.to_string())
}

fn load(app: &AppHandle) -> App {
    let Some(d) = store_dir(app) else { return App::default() };
    let read = |n: &str| std::fs::read(d.join(n)).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok());
    App {
        nodes: read("nodes.json").and_then(|v| serde_json::from_value(v).ok()).unwrap_or_default(),
        settings: read("settings.json").and_then(|v| serde_json::from_value(v).ok()).unwrap_or_default(),
        ..Default::default()
    }
}

fn helper(req: Value) -> Result<Value, String> {
    let mut s = UnixStream::connect(SOCK)
        .map_err(|_| "the Phasmoor helper service is not running (systemctl status phasmoor-helper)".to_string())?;
    s.set_read_timeout(Some(Duration::from_secs(40))).ok();
    s.write_all(format!("{req}\n").as_bytes()).map_err(|e| e.to_string())?;
    let mut line = String::new();
    BufReader::new(&s).read_line(&mut line).map_err(|e| e.to_string())?;
    let v: Value = serde_json::from_str(&line).map_err(|_| "bad answer from helper".to_string())?;
    if v["ok"].as_bool() == Some(true) {
        Ok(v)
    } else {
        Err(v["error"].as_str().unwrap_or("helper error").to_string())
    }
}

fn view(a: &App) -> Vec<NodeView> {
    a.nodes
        .iter()
        .filter_map(|s| {
            core::parse_link(&s.link).ok().map(|n| NodeView {
                id: s.id.clone(), name: n.name, host: n.host, port: n.port, mode: n.mode, owned: s.owned,
                selected: a.settings.selected.as_deref() == Some(&s.id),
            })
        })
        .collect()
}

#[tauri::command]
fn list_nodes(st: State<Shared>) -> Vec<NodeView> {
    view(&st.0.lock().unwrap())
}

#[tauri::command]
fn add_node(app: AppHandle, st: State<Shared>, link: String, owned: bool) -> Result<Vec<NodeView>, String> {
    let n = core::parse_link(&link)?;
    let mut a = st.0.lock().unwrap();
    if a.nodes.iter().any(|s| core::parse_link(&s.link).map(|x| x.uuid == n.uuid && x.host == n.host).unwrap_or(false)) {
        return Err("this node is already in the list".into());
    }
    let id = rand_hex(8);
    a.nodes.push(Saved { id: id.clone(), link: link.trim().to_string(), added: now(), owned });
    if a.settings.selected.is_none() {
        a.settings.selected = Some(id);
    }
    save(&app, &a);
    Ok(view(&a))
}

#[tauri::command]
fn remove_node(app: AppHandle, st: State<Shared>, id: String) -> Vec<NodeView> {
    let mut a = st.0.lock().unwrap();
    a.nodes.retain(|s| s.id != id);
    if a.settings.selected.as_deref() == Some(&id) {
        a.settings.selected = a.nodes.first().map(|s| s.id.clone());
    }
    save(&app, &a);
    view(&a)
}

#[tauri::command]
fn select_node(app: AppHandle, st: State<Shared>, id: String) -> Vec<NodeView> {
    let mut a = st.0.lock().unwrap();
    if a.nodes.iter().any(|s| s.id == id) {
        a.settings.selected = Some(id);
        save(&app, &a);
    }
    view(&a)
}

fn singbox_path() -> String {
    std::env::var("PHASMOOR_SINGBOX").unwrap_or_else(|_| "/usr/lib/phasmoor/sing-box".into())
}

/// Real end-to-end test of one node: a throwaway unprivileged sing-box with a local SOCKS port (no TUN, no
/// route changes), then an exit lookup and a 1 MB download through it. Only possible while disconnected:
/// while connected, the kill switch lets traffic reach the active server only.
fn node_test(link: &str) -> Result<Value, String> {
    let n = core::parse_link(link)?;
    let port = std::net::TcpListener::bind("127.0.0.1:0").and_then(|l| l.local_addr()).map(|a| a.port())
        .map_err(|e| e.to_string())?;
    // a fresh private directory: random name, created exclusively (fails if anything already exists), 0700
    let base = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).unwrap_or_else(std::env::temp_dir);
    let dir = base.join(format!("phasmoor-test-{}", rand_hex(12)));
    std::fs::DirBuilder::new().mode(0o700).create(&dir).map_err(|e| format!("cannot create test dir: {e}"))?;
    let (user, pass) = (rand_hex(8), rand_hex(16));
    let cfg = dir.join("c.json");
    let written = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&cfg)
        .and_then(|mut f| f.write_all(&serde_json::to_vec(&core::singbox_test_config(&n, port, &user, &pass)).unwrap()));
    if let Err(e) = written {
        let _ = std::fs::remove_dir_all(&dir);
        return Err(format!("cannot write test config: {e}"));
    }
    let mut cmd = std::process::Command::new(singbox_path());
    cmd.args(["run", "-c", cfg.to_str().unwrap()])
        .stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    // the throwaway core dies with the app, even on a crash
    unsafe {
        cmd.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            Ok(())
        });
    }
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => { let _ = std::fs::remove_dir_all(&dir); return Err(format!("cannot start sing-box: {e}")); }
    };
    let result = (|| {
        // wait for the local port
        let t = Instant::now();
        while TcpStream::connect(("127.0.0.1", port)).is_err() {
            if t.elapsed() > Duration::from_secs(5) { return Err("sing-box did not start".to_string()); }
            std::thread::sleep(Duration::from_millis(100));
        }
        let agent = ureq::AgentBuilder::new()
            .proxy(ureq::Proxy::new(format!("socks5://{user}:{pass}@127.0.0.1:{port}")).map_err(|e| e.to_string())?)
            .timeout(Duration::from_secs(25)).build();
        let t0 = Instant::now();
        let exit = read_json(agent.get("https://api.country.is/").call()
            .map_err(|e| format!("no traffic through this node ({e})"))?)?;
        let ms = t0.elapsed().as_millis() as u64;
        let t1 = Instant::now();
        let mut body = agent.get("https://speed.cloudflare.com/__down?bytes=1000000").call()
            .map_err(|e| e.to_string())?.into_reader();
        let bytes = std::io::copy(&mut body, &mut std::io::sink()).unwrap_or(0);
        let kbps = (bytes as f64 / 1024.0 / t1.elapsed().as_secs_f64().max(0.001)) as u64;
        Ok(json!({"ok": true, "ms": ms, "kbps": kbps, "exit_ip": exit["ip"], "country": exit["country"]}))
    })();
    let _ = child.kill();
    let _ = child.wait();
    let _ = std::fs::remove_dir_all(&dir);
    result
}

#[tauri::command]
async fn test_node(st: State<'_, Shared>, id: String) -> Result<Value, String> {
    let link = st.0.lock().unwrap().nodes.iter().find(|s| s.id == id).map(|s| s.link.clone()).ok_or("no such node")?;
    let phase = tauri::async_runtime::spawn_blocking(|| helper(json!({"cmd": "status"})))
        .await.map_err(|e| e.to_string())?.ok().and_then(|s| s["phase"].as_str().map(String::from)).unwrap_or_default();
    if phase == "connected" || phase == "blocked" {
        return Err("disconnect to test nodes: while connected the kill switch only allows the active server".into());
    }
    tauri::async_runtime::spawn_blocking(move || node_test(&link)).await.map_err(|e| e.to_string())?
}

#[tauri::command]
fn get_settings(st: State<Shared>) -> Settings {
    st.0.lock().unwrap().settings.clone()
}

#[tauri::command]
fn set_allow_lan(app: AppHandle, st: State<Shared>, value: bool) -> Settings {
    let mut a = st.0.lock().unwrap();
    a.settings.allow_lan = value;
    save(&app, &a);
    a.settings.clone()
}

async fn do_connect(app: AppHandle) -> Result<(), String> {
    let (link, allow_lan) = {
        let st = app.state::<Shared>();
        let mut a = st.0.lock().unwrap();
        let id = a.settings.selected.clone().ok_or("add a node first (paste the link from your server)")?;
        let link = a.nodes.iter().find(|s| s.id == id).map(|s| s.link.clone()).ok_or("selected node is gone")?;
        a.busy = true;
        a.leak = None;
        (link, a.settings.allow_lan)
    };
    set_tray(&app, "connecting", None);
    let r = tauri::async_runtime::spawn_blocking(move || {
        helper(json!({"cmd": "connect", "link": link, "allow_lan": allow_lan}))
    }).await.map_err(|e| e.to_string())?;
    app.state::<Shared>().0.lock().unwrap().busy = false;
    r?;
    // first leak test as soon as the tunnel is up
    let a2 = app.clone();
    tauri::async_runtime::spawn(async move {
        let _ = run_leak(a2).await;
    });
    Ok(())
}

#[tauri::command]
async fn connect(app: AppHandle) -> Result<(), String> {
    do_connect(app).await
}

#[tauri::command]
async fn disconnect(app: AppHandle) -> Result<(), String> {
    tauri::async_runtime::spawn_blocking(|| helper(json!({"cmd": "disconnect"}))).await.map_err(|e| e.to_string())??;
    app.state::<Shared>().0.lock().unwrap().leak = None;
    Ok(())
}

fn http_json(url: &str) -> Result<Value, String> {
    read_json(ureq::AgentBuilder::new().timeout(Duration::from_secs(20)).build().get(url).call().map_err(|e| e.to_string())?)
}

/// Every check goes through the normal network stack, i.e. through the tunnel and the kill switch,
/// exactly like any other app on the machine.
fn leak_test(mode: core::Mode, killswitch: bool) -> Value {
    let mut checks = vec![];
    let mut add = |id: &str, label: &str, ok: Option<bool>, detail: String| {
        checks.push(json!({"id": id, "label": label, "ok": ok, "detail": detail}));
    };
    add("killswitch", "Kill switch", Some(killswitch),
        if killswitch { "active: only the tunnel can reach the internet".into() } else { "NOT active".into() });

    // Exit location as websites see it, looked up THROUGH the tunnel (so the lookup service sees the exit,
    // never this computer). ipwho.is gives city + coordinates; api.country.is is the country-only fallback.
    let ipwho = || http_json("https://ipwho.is/").ok().filter(|v| v["success"].as_bool() == Some(true));
    let geo = ipwho().or_else(ipwho);
    let (ip, cc, country, city, lat, lon) = match &geo {
        Some(g) => (g["ip"].as_str().unwrap_or("").to_string(), g["country_code"].as_str().unwrap_or("").to_string(),
                    g["country"].as_str().unwrap_or("").to_string(), g["city"].as_str().unwrap_or("").to_string(),
                    g["latitude"].as_f64(), g["longitude"].as_f64()),
        None => {
            let e = http_json("https://api.country.is/").ok();
            (e.as_ref().and_then(|v| v["ip"].as_str()).unwrap_or("").to_string(),
             e.as_ref().and_then(|v| v["country"].as_str()).unwrap_or("").to_string(), String::new(), String::new(), None, None)
        }
    };
    add("exit", "Exit address", Some(!ip.is_empty()),
        if ip.is_empty() { "could not reach the internet through the tunnel".into() }
        else { format!("{ip} ({}{cc})", if city.is_empty() { String::new() } else { format!("{city}, ") }) });

    if mode == core::Mode::Anon {
        let tor = http_json("https://check.torproject.org/api/ip").ok();
        let is_tor = tor.as_ref().and_then(|v| v["IsTor"].as_bool());
        add("tor", "Tor", Some(is_tor == Some(true)), match is_tor {
            Some(true) => "websites see a Tor exit".into(),
            Some(false) => "NOT a Tor exit: check the server".into(),
            None => "could not reach the Tor check service".into(),
        });
    }

    let dns = ("example.com", 443).to_socket_addrs().map(|a| a.map(|s| s.ip()).collect::<Vec<_>>());
    match (mode, dns) {
        (core::Mode::Anon, Ok(ips)) => {
            let fake = !ips.is_empty() && ips.iter().all(|i| i.to_string().starts_with("198.18.") || i.to_string().starts_with("198.19."));
            add("dns", "DNS", Some(fake), if fake { "no DNS query leaves this computer: names are resolved by Tor at the exit".into() }
                                         else { format!("unexpected real answer {ips:?}") });
        }
        // a lookup that works says nothing about where it went: report what guarantees it instead
        (core::Mode::Private, Ok(_)) => add("dns", "DNS", None, "lookups are answered inside the tunnel; the kill switch drops DNS to any other server, LAN included".into()),
        (_, Err(e)) => add("dns", "DNS", Some(false), format!("lookup failed: {e}")),
    }

    let v6 = TcpStream::connect_timeout(&"[2606:4700:4700::1111]:443".parse().unwrap(), Duration::from_secs(3));
    add("ipv6", "IPv6", Some(v6.is_err()), if v6.is_err() { "blocked".into() } else { "IPv6 reached the internet: LEAK".into() });

    let udp = (|| -> std::io::Result<usize> {
        let s = UdpSocket::bind("0.0.0.0:0")?;
        s.set_read_timeout(Some(Duration::from_secs(4)))?;
        let mut q = [0u8; 48];
        q[0] = 0x1b;
        s.send_to(&q, "162.159.200.1:123")?;
        let mut b = [0u8; 512];
        s.recv(&mut b)
    })();
    match mode {
        core::Mode::Anon => add("udp", "UDP", Some(udp.is_err()),
            if udp.is_err() { "blocked (Tor carries TCP only; calls and games will not work in this mode)".into() }
            else { "UDP got an answer: check the server".into() }),
        core::Mode::Private => add("udp", "UDP", None,
            if udp.is_ok() { "works through the tunnel".into() } else { "no answer".into() }),
    }
    let pass = checks.iter().all(|c| c["ok"].as_bool() != Some(false));
    json!({"pass": pass, "at": now(), "exit_ip": ip, "country": cc, "country_name": country, "city": city,
           "lat": lat, "lon": lon, "checks": checks})
}

async fn run_leak(app: AppHandle) -> Result<Value, String> {
    let s = tauri::async_runtime::spawn_blocking(|| helper(json!({"cmd": "status"}))).await.map_err(|e| e.to_string())??;
    if s["phase"] != "connected" {
        return Err("connect first".into());
    }
    let mode: core::Mode = serde_json::from_value(s["node"]["mode"].clone()).unwrap_or(core::Mode::Private);
    let ks = s["killswitch"].as_bool().unwrap_or(false);
    let r = tauri::async_runtime::spawn_blocking(move || leak_test(mode, ks)).await.map_err(|e| e.to_string())?;
    app.state::<Shared>().0.lock().unwrap().leak = Some(r.clone());
    let _ = app.emit("leak", r.clone());
    Ok(r)
}

#[tauri::command]
async fn leak_test_now(app: AppHandle) -> Result<Value, String> {
    run_leak(app).await
}

// ---------------------------------------------------------------- exit control (Anonymous mode)
// The server's control service is reachable only through the tunnel, at a reserved address that Xray routes
// to 127.0.0.1 on the server. Requests carry the link's control key (pmk).
const CTL_URL: &str = "http://192.0.2.53";

/// The control key of the node the tunnel is connected to RIGHT NOW, if that node is the user's own Anonymous
/// server. Never the selected node: selecting a node while connected elsewhere must not send its key out.
fn connected_ctl_token(app: &AppHandle) -> Result<String, String> {
    let s = helper(json!({"cmd": "status"}))?;
    if s["phase"] != "connected" {
        return Err("exit control needs an active connection".into());
    }
    let (host, port, name) = (s["node"]["host"].as_str().unwrap_or(""), s["node"]["port"].as_u64().unwrap_or(0),
                              s["node"]["name"].as_str().unwrap_or(""));
    let st = app.state::<Shared>();
    let a = st.0.lock().unwrap();
    let saved = a.nodes.iter().find(|sv| core::parse_link(&sv.link)
        .map(|n| n.host == host && n.port as u64 == port && n.name == name).unwrap_or(false))
        .ok_or("the connected node is not in the list")?;
    let n = core::parse_link(&saved.link)?;
    if !saved.owned || n.mode != core::Mode::Anon {
        return Err("exit control is only for your own server in Anonymous mode".into());
    }
    n.ctl_token.ok_or_else(|| "this link has no control key: copy it again with 'sudo phasmoor-server link NAME'".into())
}

fn ctl(app: &AppHandle, method: &str, path: &str, body: Option<Value>) -> Result<Value, String> {
    let agent = ureq::AgentBuilder::new().timeout(Duration::from_secs(30)).build();
    // Each request is a new tunnel connection with its own Reality handshake, which can fail when the server's
    // link to the imitated site is slow. Retry only reads, and re-check before every try that we are still
    // connected to the same own node, so the key never leaves through anything but that tunnel.
    let mut tries = 0u64;
    let resp = loop {
        let token = connected_ctl_token(app)?;
        let req = agent.request(method, &format!("{CTL_URL}{path}"))
            .set("Host", "ctl.phasmoor").set("Authorization", &format!("Bearer {token}"));
        let r = match body.clone() {
            Some(b) => req.send_json(b),
            None => req.call(),
        };
        tries += 1;
        match r {
            Err(ureq::Error::Transport(_)) if method == "GET" && tries < 3 => std::thread::sleep(Duration::from_millis(400 * tries)),
            other => break other,
        }
    };
    match resp {
        Ok(r) => read_json(r),
        Err(ureq::Error::Status(code, r)) => {
            let v: Value = read_json(r).unwrap_or(json!({}));
            Err(v["error"].as_str().map(|e| e.chars().take(200).collect()).unwrap_or(format!("server answered {code}")))
        }
        Err(e) => Err(format!("cannot reach the server's exit control: {e}")),
    }
}

async fn ctl_async(app: AppHandle, method: &'static str, path: &'static str, body: Option<Value>) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || ctl(&app, method, path, body)).await.map_err(|e| e.to_string())?
}

fn refresh_exit_later(app: AppHandle, secs: u64) {
    tauri::async_runtime::spawn(async move {
        let _ = tauri::async_runtime::spawn_blocking(move || std::thread::sleep(Duration::from_secs(secs))).await;
        let _ = run_leak(app).await;
    });
}

#[tauri::command]
async fn exit_info(app: AppHandle) -> Result<Value, String> {
    ctl_async(app, "GET", "/v1/exit", None).await
}

#[tauri::command]
async fn exit_countries(app: AppHandle) -> Result<Value, String> {
    ctl_async(app, "GET", "/v1/countries", None).await
}

#[tauri::command]
async fn exit_set_country(app: AppHandle, country: Option<String>) -> Result<Value, String> {
    let r = ctl_async(app.clone(), "POST", "/v1/exit", Some(json!({"country": country}))).await?;
    refresh_exit_later(app, 4);
    Ok(r)
}

#[tauri::command]
async fn exit_set_rotation(app: AppHandle, seconds: i64) -> Result<Value, String> {
    // 0 = Tor default, -1 = keep the same exit, 30..86400 = exact interval (the server validates too)
    if !(seconds == 0 || seconds == -1 || (30..=86400).contains(&seconds)) {
        return Err("interval must be Tor default, Off, or 30 seconds to 24 hours".into());
    }
    ctl_async(app, "POST", "/v1/rotate", Some(json!({"seconds": seconds}))).await
}

#[tauri::command]
async fn exit_new_now(app: AppHandle) -> Result<Value, String> {
    let r = ctl_async(app.clone(), "POST", "/v1/newnym", None).await?;
    refresh_exit_later(app, 4);
    Ok(r)
}

#[tauri::command]
fn last_leak(st: State<Shared>) -> Option<Value> {
    st.0.lock().unwrap().leak.clone()
}

fn set_tray(app: &AppHandle, phase: &str, tip: Option<String>) {
    if let Some(t) = app.tray_by_id("main") {
        let bytes = match phase { "connected" => ICON_ON, "blocked" => ICON_BAD, "connecting" => ICON_BUSY, _ => ICON_OFF };
        if let Ok(img) = Image::from_bytes(bytes) {
            let _ = t.set_icon(Some(img));
        }
        let _ = t.set_tooltip(Some(tip.unwrap_or_else(|| format!("Phasmoor: {phase}"))));
    }
}

fn human(rate: f64) -> String {
    let u = ["B/s", "KB/s", "MB/s", "GB/s"];
    let mut r = rate;
    let mut i = 0;
    while r >= 1024.0 && i < 3 { r /= 1024.0; i += 1; }
    format!("{r:.1} {}", u[i])
}

/// 1 Hz loop: helper status + TUN counters -> "tick" event for the dashboard, tray icon and tooltip.
fn ticker(app: AppHandle, toggle: MenuItem<tauri::Wry>, status_item: MenuItem<tauri::Wry>) {
    std::thread::spawn(move || {
        let mut last: Option<(Instant, u64, u64)> = None;
        loop {
            let st = helper(json!({"cmd": "status"}));
            let busy = app.state::<Shared>().0.lock().unwrap().busy;
            let (phase, payload) = match &st {
                Ok(s) => {
                    let phase = if busy { "connecting".to_string() } else { s["phase"].as_str().unwrap_or("off").to_string() };
                    // bytes on the wire to/from the server (kill-switch counters), not TUN counters:
                    // with the system stack every packet crosses the TUN twice
                    let (mut rx_rate, mut tx_rate) = (0.0, 0.0);
                    let rx = s["wire_down"].as_u64().unwrap_or(0);
                    let tx = s["wire_up"].as_u64().unwrap_or(0);
                    if let Some((t0, r0, x0)) = last {
                        let dt = t0.elapsed().as_secs_f64().max(0.2);
                        rx_rate = rx.saturating_sub(r0) as f64 / dt;
                        tx_rate = tx.saturating_sub(x0) as f64 / dt;
                    }
                    last = if rx > 0 || tx > 0 { Some((Instant::now(), rx, tx)) } else { None };
                    (phase.clone(), json!({
                        "phase": phase, "reason": s["reason"], "since": s["since"], "now": now(),
                        "node": s["node"], "killswitch": s["killswitch"], "tun": s["tun"],
                        "rx_rate": rx_rate, "tx_rate": tx_rate, "rx_total": rx, "tx_total": tx,
                    }))
                }
                Err(e) => ("nohelper".to_string(), json!({"phase": "nohelper", "reason": e, "now": now()})),
            };
            let _ = app.emit("tick", payload.clone());
            let tip = match phase.as_str() {
                "connected" => format!("Phasmoor: connected ({})\n\u{2193} {}  \u{2191} {}",
                    payload["node"]["mode"].as_str().unwrap_or(""), human(payload["rx_rate"].as_f64().unwrap_or(0.0)),
                    human(payload["tx_rate"].as_f64().unwrap_or(0.0))),
                "blocked" => "Phasmoor: BLOCKED (traffic stopped, nothing leaks)".into(),
                "connecting" => "Phasmoor: connecting...".into(),
                "nohelper" => "Phasmoor: helper service not running".into(),
                _ => "Phasmoor: off".into(),
            };
            set_tray(&app, if phase == "nohelper" { "blocked" } else { &phase }, Some(tip));
            {
                let shared = app.state::<Shared>();
                let mut a = shared.0.lock().unwrap();
                if a.last_phase != phase {
                    a.last_phase = phase.clone();
                    let _ = toggle.set_text(if phase == "connected" || phase == "blocked" { "Disconnect" } else { "Connect" });
                    let _ = status_item.set_text(format!("Status: {phase}"));
                }
            }
            std::thread::sleep(Duration::from_secs(1));
        }
    });
}

fn show_main(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.show();
        let _ = w.unminimize();
        let _ = w.set_focus();
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .setup(|app| {
            let h = app.handle().clone();
            let state = load(&h);
            app.manage(Shared(Mutex::new(state)));

            let status_item = MenuItem::with_id(app, "status", "Status: ...", false, None::<&str>)?;
            let toggle = MenuItem::with_id(app, "toggle", "Connect", true, None::<&str>)?;
            let leak = MenuItem::with_id(app, "leak", "Run leak test", true, None::<&str>)?;
            let open = MenuItem::with_id(app, "open", "Open Phasmoor", true, None::<&str>)?;
            let quit = MenuItem::with_id(app, "quit", "Quit (the connection stays as it is)", true, None::<&str>)?;
            let about = MenuItem::with_id(app, "about",
                format!("Phasmoor {} \u{00B7} MIT \u{00B7} r3vpwnx", env!("CARGO_PKG_VERSION")), false, None::<&str>)?;
            let sep = PredefinedMenuItem::separator(app)?;
            let sep2 = PredefinedMenuItem::separator(app)?;
            let menu = Menu::with_items(app, &[&status_item, &sep, &toggle, &leak, &open, &quit, &sep2, &about])?;
            TrayIconBuilder::with_id("main")
                .icon(Image::from_bytes(ICON_OFF)?)
                .tooltip("Phasmoor")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(|app, ev| match ev.id().as_ref() {
                    "toggle" => {
                        let a = app.clone();
                        tauri::async_runtime::spawn(async move {
                            let phase = a.state::<Shared>().0.lock().unwrap().last_phase.clone();
                            let r = if phase == "connected" || phase == "blocked" { disconnect(a.clone()).await } else { do_connect(a.clone()).await };
                            if let Err(e) = r { let _ = a.emit("error", e); }
                        });
                    }
                    "leak" => {
                        let a = app.clone();
                        tauri::async_runtime::spawn(async move { let _ = run_leak(a).await; });
                    }
                    "open" => show_main(app),
                    "quit" => app.exit(0),
                    _ => {}
                })
                .on_tray_icon_event(|tray, ev| {
                    if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } = ev {
                        show_main(tray.app_handle());
                    }
                })
                .build(app)?;
            ticker(h, toggle, status_item);
            Ok(())
        })
        .on_window_event(|w, ev| {
            // closing the window keeps Phasmoor in the tray
            if let tauri::WindowEvent::CloseRequested { api, .. } = ev {
                api.prevent_close();
                let _ = w.hide();
            }
        })
        .invoke_handler(tauri::generate_handler![
            list_nodes, add_node, remove_node, select_node, test_node, get_settings, set_allow_lan,
            connect, disconnect, leak_test_now, last_leak,
            exit_info, exit_countries, exit_set_country, exit_set_rotation, exit_new_now
        ])
        .run(tauri::generate_context!())
        .expect("error while running Phasmoor");
}

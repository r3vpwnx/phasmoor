<script>
  import { onMount } from "svelte";
  import { invoke } from "@tauri-apps/api/core";
  import { listen } from "@tauri-apps/api/event";
  import SpeedChart from "./SpeedChart.svelte";
  import WorldMap from "./WorldMap.svelte";
  import ExitControl from "./ExitControl.svelte";

  let tick = $state({ phase: "off", now: 0 });
  let nodes = $state([]);
  let leak = $state(null);
  let leakRunning = $state(false);
  let settings = $state({ allow_lan: false });
  let linkInput = $state("");
  let error = $state("");
  let busy = $state(false);
  let ownedInput = $state(false);
  let tests = $state({}); // id -> { running } | { ok, ms, kbps, exit_ip, country } | { error }
  let history = $state([]); // last 60 s of [down, up]

  const phase = $derived(tick.phase);
  const connected = $derived(phase === "connected");
  // while connected, show the node the tunnel actually uses (the selection can differ for a moment while switching)
  const connectedNode = $derived(connected && tick.node
    ? nodes.find((n) => n.host === tick.node.host && n.port === tick.node.port && n.name === tick.node.name) : null);
  const selected = $derived(connectedNode ?? nodes.find((n) => n.selected));
  const exitControlActive = $derived(!!(connectedNode && connectedNode.owned && connectedNode.mode === "anon"));
  const elapsed = $derived(connected && tick.since ? Math.max(0, tick.now - tick.since) : 0);

  const LABEL = {
    off: "Not connected",
    connecting: "Connecting...",
    connected: "Connected",
    blocked: "Blocked",
    nohelper: "Helper not running",
  };
  const MODE = {
    anon: { name: "Anonymous", promise: "Websites see a Tor exit. Your network cannot see that you use Tor." },
    private: { name: "Private", promise: "Your network cannot see or block what you do. Websites see your server." },
  };

  function fmtTime(s) {
    const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), x = s % 60;
    return [h, m, x].map((v) => String(v).padStart(2, "0")).join(":");
  }
  function fmtRate(b) {
    const u = ["B/s", "KB/s", "MB/s", "GB/s"]; let i = 0;
    while (b >= 1024 && i < 3) { b /= 1024; i++; }
    return `${b.toFixed(i ? 1 : 0)} ${u[i]}`;
  }
  function fmtBytes(b) {
    const u = ["B", "KB", "MB", "GB", "TB"]; let i = 0;
    while (b >= 1024 && i < 4) { b /= 1024; i++; }
    return `${b.toFixed(i ? 1 : 0)} ${u[i]}`;
  }
  function flag(cc) {
    if (!cc || cc.length !== 2 || cc === "T1" || cc === "XX") return "";
    return String.fromCodePoint(...[...cc.toUpperCase()].map((c) => 127397 + c.charCodeAt(0)));
  }

  // no automatic pings: contacting every listed server on startup would reveal this computer's real IP to all
  // of them; node tests run only when the user asks
  async function refreshNodes() { nodes = await invoke("list_nodes"); }
  async function addNode() {
    error = "";
    const links = linkInput.split(/\s+/).filter((l) => l.startsWith("vless://"));
    if (!links.length) { error = "no vless:// link found in the text"; return; }
    let added = 0, failed = [];
    for (const link of links) {
      try { nodes = await invoke("add_node", { link, owned: ownedInput }); added++; } catch (e) { failed.push(String(e)); }
    }
    linkInput = ""; ownedInput = false;
    if (failed.length) error = `added ${added} of ${links.length}; skipped: ${[...new Set(failed)].join("; ")}`;
    refreshNodes();
  }
  async function testNode(id) {
    tests[id] = { running: true };
    try { tests[id] = await invoke("test_node", { id }); } catch (e) { tests[id] = { error: String(e) }; }
  }
  async function testAll() {
    for (let i = 0; i < nodes.length; i += 3) await Promise.all(nodes.slice(i, i + 3).map((n) => testNode(n.id)));
  }
  async function removeNode(id) { nodes = await invoke("remove_node", { id }); }
  let cursor = $state(null); // keyboard highlight while connected (Enter switches to it)
  async function selectNode(id) { nodes = await invoke("select_node", { id }); }
  // click / Enter: select; while connected this switches the tunnel to that node (kill switch stays on)
  async function useNode(id, connectNow = false) {
    const already = nodes.find((n) => n.id === id)?.selected;
    if (!already) await selectNode(id);
    cursor = null;
    if (phase === "connecting" || busy) return;
    if ((connected || phase === "blocked") && !already) {
      busy = true; error = "";
      try { await invoke("connect"); } catch (e) { error = String(e); }
      busy = false;
    } else if (connectNow && !connected) {
      toggle();
    }
  }
  function onListKey(e) {
    if (!nodes.length) return;
    const cur = cursor ?? nodes.findIndex((n) => n.selected);
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      const next = Math.max(0, Math.min(nodes.length - 1, (cur < 0 ? 0 : cur) + (e.key === "ArrowDown" ? 1 : -1)));
      if (connected || phase === "blocked") cursor = next;      // highlight only; Enter switches
      else { cursor = null; selectNode(nodes[next].id); }
      document.getElementById(`node-${nodes[next].id}`)?.scrollIntoView({ block: "nearest" });
    } else if (e.key === "Enter") {
      e.preventDefault();
      const target = cursor ?? nodes.findIndex((n) => n.selected);
      if (target >= 0) useNode(nodes[target].id, true);
    } else if (e.key === "Escape") { cursor = null; }
  }

  async function toggle() {
    error = ""; busy = true;
    try {
      if (phase === "connected" || phase === "blocked") await invoke("disconnect");
      else await invoke("connect");
    } catch (e) { error = String(e); }
    busy = false;
  }
  async function runLeak() {
    leakRunning = true; error = "";
    try { leak = await invoke("leak_test_now"); } catch (e) { error = String(e); }
    leakRunning = false;
  }
  async function setLan(v) { settings = await invoke("set_allow_lan", { value: v }); }

  onMount(() => {
    refreshNodes();
    invoke("get_settings").then((s) => (settings = s));
    invoke("last_leak").then((l) => (leak = l));
    const un = [
      listen("tick", (e) => {
        tick = e.payload;
        history = [...history, [tick.rx_rate || 0, tick.tx_rate || 0]].slice(-60);
        if (tick.phase !== "connected") leak = tick.phase === "connecting" ? null : leak;
      }),
      listen("leak", (e) => { leak = e.payload; leakRunning = false; }),
      listen("error", (e) => (error = String(e.payload))),
    ];
    return () => un.forEach((p) => p.then((f) => f()));
  });
</script>

<main>
  <header>
    <div class="brand"><span class="dot {phase}"></span><span>Phas<span class="accent">moor</span></span></div>
    <div class="pill {phase}">{LABEL[phase] ?? phase}</div>
  </header>

  {#if phase === "blocked"}
    <div class="banner bad">
      <b>Traffic is blocked.</b> {tick.reason || "The tunnel stopped."} Nothing leaves this computer until you reconnect or turn Phasmoor off.
      <div class="row">
        <button onclick={() => invoke("connect").catch((e) => (error = String(e)))}>Reconnect</button>
        <button class="ghost" onclick={() => invoke("disconnect").catch((e) => (error = String(e)))}>Turn off and unblock</button>
      </div>
    </div>
  {/if}
  {#if phase === "nohelper"}
    <div class="banner bad">The Phasmoor helper service is not running. Run <code>sudo systemctl start phasmoor-helper</code> or reinstall the package.</div>
  {/if}
  {#if error}<div class="banner warn" role="alert">{error} <button class="x" onclick={() => (error = "")}>dismiss</button></div>{/if}

  <section class="grid">
    <div class="card status">
      <div class="ring {phase}">
        <div class="ring-inner">
          <div class="state">{LABEL[phase] ?? phase}</div>
          <div class="timer">{connected ? fmtTime(elapsed) : "--:--:--"}</div>
        </div>
      </div>
      {#if selected}
        <div class="mode">
          <span class="badge {selected.owned ? selected.mode : 'third'}">{selected.owned ? MODE[selected.mode].name : "Third-party"}</span>
          <span class="muted">{selected.name}</span>
        </div>
        <p class="promise">{selected.owned ? MODE[selected.mode].promise
          : "Third-party server: your network cannot see what you do, but whoever runs this server can see which sites you visit. Not anonymous."}</p>
      {:else}
        <p class="promise">Add your server's link on the right to get started.</p>
      {/if}
      {#if connected && leak?.exit_ip}
        <div class="exit">{flag(leak.country)} {leak.exit_ip} <span class="muted">{leak.country}{leak.city ? ` · ${leak.city}` : ""}</span></div>
      {/if}
      <button class="big {connected || phase === 'blocked' ? 'stop' : 'go'}" disabled={busy || phase === "connecting" || phase === "nohelper" || (!selected && !connected)} onclick={toggle}>
        {phase === "connecting" || busy ? "Working..." : connected || phase === "blocked" ? "Disconnect" : "Connect"}
      </button>
    </div>

    <div class="card exitcard">
      <h2>Exit node</h2>
      <ExitControl active={exitControlActive}
        onrotated={() => setTimeout(() => invoke("leak_test_now").then((l) => (leak = l)).catch(() => {}), 6000)} />
    </div>

    <div class="card mapcard">
      <h2>Exit location</h2>
      <WorldMap exit={connected && leak?.exit_ip ? { lat: leak.lat, lon: leak.lon, cc: leak.country,
        city: leak.city, country: leak.country === "T1" ? "Tor network" : leak.country_name } : null} />
      {#if !connected}<p class="muted">Connect to see where websites think you are.</p>{/if}
    </div>

    <div class="card speed">
      <h2>Speed</h2>
      <div class="rates">
        <div><span class="label">Download</span><span class="val down">{fmtRate(tick.rx_rate || 0)}</span></div>
        <div><span class="label">Upload</span><span class="val up">{fmtRate(tick.tx_rate || 0)}</span></div>
      </div>
      <SpeedChart {history} />
      <div class="totals">
        <span>Session: {fmtBytes(tick.rx_total || 0)} down / {fmtBytes(tick.tx_total || 0)} up</span>
        <span class={{ ok: tick.killswitch, muted: !tick.killswitch }}>Kill switch {tick.killswitch ? "on" : "off"}</span>
      </div>
    </div>

    <div class="card nodes">
      <h2>Nodes <span class="muted">{nodes.length}</span>
        <button class="ghost small right" disabled={connected || !nodes.length} title={connected ? "Disconnect to test nodes" : ""} onclick={testAll}>Test all</button></h2>
      <div class="nodelist" role="listbox" tabindex="0" aria-label="Nodes: arrow keys to move, Enter to connect" onkeydown={onListKey}>
      {#each nodes as n, i (n.id)}
        <!-- svelte-ignore a11y_click_events_have_key_events -->
        <div id="node-{n.id}" role="option" aria-selected={n.selected} tabindex="-1"
             class={["node", { sel: n.selected, cur: cursor === i }]}
             title={connected && !n.selected ? "Click to switch the tunnel to this node" : "Click to select, double-click to connect"}
             onclick={() => useNode(n.id)} ondblclick={() => useNode(n.id, true)}>
          <span class="pick">{n.selected ? "\u25C9" : "\u25CB"}</span>
          <div class="ninfo">
            <div class="nname">{n.name}
              {#if n.owned}<span class="badge small {n.mode}">{MODE[n.mode].name}</span>{:else}<span class="badge small third">Third-party</span>{/if}
            </div>
            <div class="muted">{n.host}:{n.port}</div>
          </div>
          <div class="tres">
            {#if tests[n.id]?.running}<span class="muted">testing...</span>
            {:else if tests[n.id]?.ok}<span class="ok">{tests[n.id].country === "T1" ? "Tor exit" : `${flag(tests[n.id].country)} ${tests[n.id].country}`}</span>
              <span class="muted">{tests[n.id].ms} ms · {tests[n.id].kbps >= 1024 ? `${(tests[n.id].kbps / 1024).toFixed(1)} MB/s` : `${tests[n.id].kbps} KB/s`}</span>
            {:else if tests[n.id]?.error}<span class="bad" title={tests[n.id].error}>failed</span>
            {/if}
          </div>
          <button class="ghost small" disabled={connected || tests[n.id]?.running} title={connected ? "Disconnect to test nodes" : "Real test through this node"} onclick={(e) => { e.stopPropagation(); testNode(n.id); }}>Test</button>
          <button class="ghost small" disabled={n.selected && connected} onclick={(e) => { e.stopPropagation(); removeNode(n.id); }}>Remove</button>
        </div>
      {:else}
        <p class="muted">No nodes yet.</p>
      {/each}
      </div>
      {#if nodes.length > 1}<p class="muted hint">Click a node to select it ({connected ? "the tunnel switches to it" : "double-click to connect"}). Arrow keys move, Enter connects.</p>{/if}
      <label class="toggle owned">
        <input type="checkbox" bind:checked={ownedInput} />
        This is my own server (links printed by <code>phasmoor-server</code>). Leave unticked for links from anywhere else.
      </label>
      <div class="add">
        <textarea rows="2" placeholder="Paste one or many vless:// links (your phasmoor-server link, or any VLESS + Reality link)" bind:value={linkInput}></textarea>
        <button disabled={!linkInput.trim()} onclick={addNode}>Add node</button>
      </div>
    </div>

    <div class="card leak">
      <h2>Leak test {#if leak}<span class="badge {leak.pass ? 'okb' : 'badb'}">{leak.pass ? "PASS" : "PROBLEM"}</span>{/if}</h2>
      {#if leak}
        {#each leak.checks as c}
          <div class="check">
            <span class="ic {c.ok === true ? 'ok' : c.ok === false ? 'bad' : 'info'}">{c.ok === true ? "\u2713" : c.ok === false ? "\u2717" : "i"}</span>
            <span class="cl">{c.label}</span><span class="muted">{c.detail}</span>
          </div>
        {/each}
      {:else}
        <p class="muted">{connected ? "Running..." : "Runs automatically after you connect."}</p>
      {/if}
      <button class="ghost" disabled={!connected || leakRunning} onclick={runLeak}>{leakRunning ? "Testing..." : "Run leak test"}</button>
    </div>

    <div class="card settings">
      <h2>Settings</h2>
      <label class="toggle"><input type="checkbox" checked={settings.allow_lan} onchange={(e) => setLan(e.currentTarget.checked)} />
        Allow local network (printers, NAS) while connected <span class="muted">applies on next connect</span></label>
      <p class="muted">Kill switch is always on: if the tunnel drops, traffic stops instead of leaking. Closing this window keeps Phasmoor in the top bar.</p>
    </div>
  </section>
  <footer>Phasmoor 0.1.0 &middot; MIT License &middot; developed by <b>r3vpwnx</b></footer>
</main>

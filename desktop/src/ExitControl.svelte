<script>
  import { invoke } from "@tauri-apps/api/core";
  let { active = false, onrotated = () => {} } = $props();

  let info = $state(null);
  let countries = $state([]);
  let total = $state(0);
  let err = $state("");
  let saving = $state(false);
  let cooldown = $state(0);
  let clockOffset = 0; // server time - local time
  let now = $state(Date.now() / 1000);
  let lastRotate = 0;
  let customMin = $state(3);
  let choice = $state("0");

  // "0" = leave it to Tor: it moves new connections to a new circuit about every 10 minutes by itself
  // "0" = leave it to Tor (default, about every 10 minutes); "-1" = keep the same exit, like a VPN
  const PRESETS = [["0", "Tor default (about every 10 min)"], ["-1", "Off: keep the same exit"], ["60", "Every 1 minute"], ["120", "Every 2 minutes"],
                   ["300", "Every 5 minutes"], ["600", "Every 10 minutes"], ["1800", "Every 30 minutes"],
                   ["3600", "Every hour"], ["custom", "Custom..."]];
  const names = typeof Intl !== "undefined" && Intl.DisplayNames ? new Intl.DisplayNames(["en"], { type: "region" }) : null;
  const cname = (cc) => { try { return names?.of(cc.toUpperCase()) || cc.toUpperCase(); } catch { return cc.toUpperCase(); } };

  const next = $derived(info?.next_rotate ? Math.max(0, Math.round(info.next_rotate - (now + clockOffset))) : null);
  const fmt = (s) => `${String(Math.floor(s / 60)).padStart(2, "0")}:${String(s % 60).padStart(2, "0")}`;

  function take(i) {
    info = i;
    clockOffset = i.now - Date.now() / 1000;
    const r = String(i.rotate || 0);
    choice = PRESETS.some((p) => p[0] === r) ? r : "custom";
    if (choice === "custom") customMin = Math.round((i.rotate / 60) * 10) / 10;
    if (lastRotate && i.last_rotate && i.last_rotate !== lastRotate) onrotated();
    lastRotate = i.last_rotate || 0;
  }

  let fails = 0;
  async function load() {
    try {
      take(await invoke("exit_info"));
      if (!countries.length) {
        const c = await invoke("exit_countries");
        total = c.total;
        countries = Object.entries(c.countries).map(([cc, n]) => ({ cc, n, name: cname(cc) }))
          .sort((a, b) => a.name.localeCompare(b.name));
      }
      err = ""; fails = 0;
    } catch (e) {
      // background polling: one dropped request is not worth an error; three in a row is
      if (++fails >= 3 || !info) err = String(e);
    }
  }

  async function setCountry(cc) {
    saving = true; err = "";
    try { take(await invoke("exit_set_country", { country: cc || null })); } catch (e) { err = String(e); }
    saving = false;
  }
  async function setRotation(sec) {
    saving = true; err = "";
    try { take(await invoke("exit_set_rotation", { seconds: sec })); } catch (e) { err = String(e); }
    saving = false;
  }
  async function newNow() {
    err = ""; cooldown = 10;
    try { take(await invoke("exit_new_now")); } catch (e) { err = String(e); }
  }
  function onChoice(v) {
    choice = v;
    if (v !== "custom") setRotation(Number(v));
  }

  $effect(() => {
    if (!active) { info = null; return; }
    load();
    const poll = setInterval(load, 10000);
    const t = setInterval(() => { now = Date.now() / 1000; if (cooldown > 0) cooldown--; }, 1000);
    return () => { clearInterval(poll); clearInterval(t); };
  });

  const pinned = $derived(countries.find((c) => c.cc === info?.country));
</script>

<div class="exitctl">
  {#if !active}
    <p class="muted">Exit control works while connected to an Anonymous (Tor) node.</p>
  {:else if !info && !err}
    <p class="muted">Asking the server...</p>
  {:else}
    <label class="field">
      <span>Exit country</span>
      <select disabled={saving} value={info?.country || ""} onchange={(e) => setCountry(e.currentTarget.value)}>
        <option value="">Any country (recommended)</option>
        {#each countries as c (c.cc)}
          <option value={c.cc}>{c.name} &middot; {c.n} exits</option>
        {/each}
      </select>
    </label>
    {#if pinned}
      <p class="warn">
        Only {pinned.n} of {total} Tor exits are in {pinned.name}. A fixed exit country makes you easier to pick out and
        can be slower; if no exit there works, connections fail instead of using another country.
      </p>
    {/if}

    <label class="field">
      <span>Change exit</span>
      <select disabled={saving} value={choice} onchange={(e) => onChoice(e.currentTarget.value)}>
        {#each PRESETS as [v, l]}<option value={v}>{l}</option>{/each}
      </select>
    </label>
    {#if choice === "custom"}
      <div class="custom">
        every <input type="number" min="0.5" max="1440" step="0.5" bind:value={customMin} /> minutes
        <button class="small" disabled={saving || !(customMin >= 0.5)} onclick={() => setRotation(Math.round(customMin * 60))}>Apply</button>
      </div>
    {/if}

    <div class="row">
      <div class="next">
        {#if next !== null}<span class="muted">Next exit in</span> <b>{fmt(next)}</b>
        {:else if info?.rotate === -1}<span class="muted">The exit stays the same until you change it</span>
        {:else}<span class="muted">Tor changes the exit for new connections about every 10 minutes</span>{/if}
      </div>
      <button class="ghost small" disabled={cooldown > 0} onclick={newNow}>{cooldown > 0 ? `Wait ${cooldown}s` : "New exit now"}</button>
    </div>
    {#if info?.rotate === -1}
      <p class="muted note">Works like a VPN with a fixed address. Tor still moves to another exit if this one goes offline or does not allow a site's port. Everything you do through it shares one exit for as long as it lasts, so sites can link it together.</p>
    {/if}
    <p class="muted note">A chosen interval is exact: a long one keeps the same exit longer than Tor's default, a short one changes it sooner. Open connections keep their exit until they close; new ones use the new exit. These settings apply to everyone using this server in Anonymous mode.</p>
  {/if}
  {#if err}<p class="error">{err}</p>{/if}
</div>

<style>
  .exitctl { display: flex; flex-direction: column; gap: 10px; }
  .field { display: grid; grid-template-columns: 110px minmax(0, 1fr); align-items: center; gap: 10px; font-size: 14px; }
  .field span { color: var(--subtext0); }
  select, input { background: var(--crust); color: var(--text); border: 1px solid var(--surface0); border-radius: 8px;
                  padding: 7px 8px; font-size: 14px; font-family: inherit; }
  select:focus, input:focus { outline: 1px solid var(--mauve); }
  input { width: 80px; }
  .custom { display: flex; align-items: center; gap: 8px; font-size: 14px; color: var(--subtext0); padding-left: 120px; }
  .row { display: flex; align-items: center; justify-content: space-between; }
  .next b { color: var(--lavender); font-variant-numeric: tabular-nums; font-size: 18px; }
  .warn { margin: 0; font-size: 12.5px; color: var(--peach); background: color-mix(in srgb, var(--peach) 10%, transparent);
          border: 1px solid color-mix(in srgb, var(--peach) 30%, transparent); border-radius: 8px; padding: 8px 10px; line-height: 1.4; }
  .error { margin: 0; font-size: 13px; color: var(--red); }
  .note { margin: 0; font-size: 12px; line-height: 1.4; }
  .muted { color: var(--overlay1); font-size: 13px; }
</style>

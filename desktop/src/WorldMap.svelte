<script>
  import map from "./worldmap.json";
  // exit = { lat, lon, cc, city, country } ; server = same shape (optional) for the line from server to exit
  let { exit = null, server = null } = $props();
  const project = (lat, lon) => [((lon + 180) / 360) * map.w, ((90 - lat) / 180) * map.h];
  const pin = $derived(exit && Number.isFinite(exit.lat) && Number.isFinite(exit.lon) ? project(exit.lat, exit.lon) : null);
  const srv = $derived(server && Number.isFinite(server.lat) ? project(server.lat, server.lon) : null);
  const arc = $derived.by(() => {
    if (!pin || !srv) return "";
    const mx = (pin[0] + srv[0]) / 2, my = Math.min(pin[1], srv[1]) - Math.abs(pin[0] - srv[0]) * 0.18 - 10;
    return `M${srv[0]},${srv[1]} Q${mx},${my} ${pin[0]},${pin[1]}`;
  });
</script>

<div class="wrap">
  <!-- crop: 84N .. 58S, where people live -->
  <svg viewBox="0 {(90 - 84) / 180 * map.h} {map.w} {(84 + 58) / 180 * map.h}" aria-label="World map with the exit location">
    {#each map.countries as c (c.name)}
      <path d={c.d} class={["land", { hit: exit && c.cc === exit.cc }]}><title>{c.name}</title></path>
    {/each}
    {#if arc}<path d={arc} class="arc" />{/if}
    {#if srv}<circle cx={srv[0]} cy={srv[1]} r="4" class="srv" />{/if}
    {#if pin}
      <circle cx={pin[0]} cy={pin[1]} r="14" class="pulse" />
      <circle cx={pin[0]} cy={pin[1]} r="5" class="pin" />
    {/if}
  </svg>
  {#if exit}
    <div class="label">
      <b>{exit.cc || "??"}</b>
      {exit.city ? `${exit.city}, ` : ""}{exit.country || ""}
      {#if Number.isFinite(exit.lat) && Number.isFinite(exit.lon)}<span class="coord">{exit.lat.toFixed(2)}, {exit.lon.toFixed(2)}</span>{/if}
    </div>
  {/if}
</div>

<style>
  .wrap { position: relative; }
  svg { width: 100%; height: auto; display: block; }
  .land { fill: var(--surface0); stroke: var(--mantle); stroke-width: 0.6; transition: fill .4s; }
  .land:hover { fill: var(--surface1); }
  .land.hit { fill: var(--mauve); }
  .arc { fill: none; stroke: var(--mauve); stroke-width: 1.5; stroke-dasharray: 4 4; opacity: .8; }
  .srv { fill: var(--blue); }
  .pin { fill: var(--green); stroke: var(--crust); stroke-width: 1.5; }
  .pulse { fill: var(--green); opacity: .25; animation: p 2s ease-out infinite; transform-box: fill-box; transform-origin: center; }
  @keyframes p { from { transform: scale(.4); opacity: .5 } to { transform: scale(1.6); opacity: 0 } }
  .label { position: absolute; left: 10px; bottom: 8px; font-size: 13px; color: var(--subtext0);
           background: color-mix(in srgb, var(--crust) 80%, transparent); padding: 4px 8px; border-radius: 6px; }
  .label b { color: var(--mauve); margin-right: 4px; }
  .coord { margin-left: 8px; color: var(--overlay0); font-variant-numeric: tabular-nums; }
</style>

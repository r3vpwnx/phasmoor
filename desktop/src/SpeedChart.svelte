<script>
  let { history = [] } = $props();
  const W = 520, H = 110;
  const max = $derived(Math.max(64 * 1024, ...history.flat()));
  function path(i) {
    if (history.length < 2) return "";
    const step = W / 59, off = (60 - history.length) * step;
    return history.map((p, k) => `${k ? "L" : "M"}${(off + k * step).toFixed(1)},${(H - 4 - (p[i] / max) * (H - 12)).toFixed(1)}`).join(" ");
  }
</script>

<svg viewBox="0 0 {W} {H}" preserveAspectRatio="none" class="chart" aria-label="Speed over the last 60 seconds">
  {#each [0.25, 0.5, 0.75] as g}<line x1="0" x2={W} y1={H * g} y2={H * g} class="grid" />{/each}
  <path d={path(0)} class="down" />
  <path d={path(1)} class="up" />
</svg>

<style>
  .chart { width: 100%; height: 110px; display: block; margin: 6px 0 4px; }
  .grid { stroke: var(--line); stroke-width: 1; }
  path { fill: none; stroke-width: 2; vector-effect: non-scaling-stroke; }
  .down { stroke: var(--down); }
  .up { stroke: var(--up); }
</style>

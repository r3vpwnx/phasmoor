// Build-time only: turn Natural Earth 1:110m countries (via the world-atlas package) into one small JSON of
// SVG paths keyed by ISO 3166-1 alpha-2, in an equirectangular projection the UI can invert with plain math.
// The app ships the result; it never fetches map tiles (no third-party requests, works with the kill switch).
import { readFileSync, writeFileSync } from "node:fs";
import { feature } from "topojson-client";
import { geoEquirectangular, geoPath } from "d3-geo";
import countries from "i18n-iso-countries";

const W = 1000, H = 500;
const topo = JSON.parse(readFileSync(new URL("../node_modules/world-atlas/countries-110m.json", import.meta.url)));
const geo = feature(topo, topo.objects.countries);
const proj = geoEquirectangular().scale(W / (2 * Math.PI)).translate([W / 2, H / 2]).precision(0.5);
const path = geoPath(proj);
const out = { w: W, h: H, countries: [] };
for (const f of geo.features) {
  if (f.properties.name === "Antarctica") continue;
  const a2 = countries.numericToAlpha2(String(f.id).padStart(3, "0")) || "";
  const d = path(f);
  if (!d) continue;
  // round coordinates to 1 decimal to keep the file small
  out.countries.push({ cc: a2, name: f.properties.name, d: d.replace(/(\d+\.\d)\d+/g, "$1") });
}
writeFileSync(new URL("../src/worldmap.json", import.meta.url), JSON.stringify(out));
console.log(`worldmap.json: ${out.countries.length} countries`);

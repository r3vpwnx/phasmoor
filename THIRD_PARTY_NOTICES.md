# Third-party software

Phasmoor's own code is MIT licensed (see LICENSE). It drives, bundles or downloads these components, which keep
their own licenses:

| Component | How Phasmoor uses it | License | Source |
|---|---|---|---|
| sing-box | Bundled unmodified in the desktop package (`/usr/lib/phasmoor/sing-box`), run as a separate program | GPL-3.0-or-later | https://github.com/SagerNet/sing-box |
| Xray-core | Downloaded by the server installer from the official release (checksum pinned), run as a separate program | MPL-2.0 | https://github.com/XTLS/Xray-core |
| Tor | Installed from the operating system's packages on the server | BSD-3-Clause | https://gitlab.torproject.org/tpo/core/tor |
| Tauri | Desktop application framework | MIT or Apache-2.0 | https://github.com/tauri-apps/tauri |
| Svelte, Vite | Desktop user interface | MIT | https://github.com/sveltejs/svelte |
| Natural Earth (via world-atlas) | World map shapes, built into the app at build time | Public domain (data), ISC (world-atlas) | https://www.naturalearthdata.com, https://github.com/topojson/world-atlas |
| Catppuccin | Colour palette | MIT | https://github.com/catppuccin/catppuccin |

The sing-box binary in the desktop package is the unmodified upstream release named in the build files; its
complete source code is available at the link above for the same version. Phasmoor does not link sing-box, Xray or
Tor into its own code; it runs them as separate processes.

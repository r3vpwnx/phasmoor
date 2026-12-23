#!/usr/bin/env python3
"""Phasmoor icons: a small friendly ghost, drawn with the standard library only (zlib PNG writer).
Tray icons are coloured by state (Catppuccin Mocha); the app icon is a lavender ghost on a dark disc.
Rendered at 4x and box-filtered down for smooth edges."""
import math, struct, sys, zlib
from pathlib import Path

SS = 4  # supersampling factor


def write_png(path, size, px):
    raw = bytearray()
    for y in range(size):
        raw.append(0)
        raw += bytes(px[y * size * 4:(y + 1) * size * 4])
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    Path(path).write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
                           + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b""))


def ghost(u, v, state):
    """Return 'body', 'eye', 'mouth' or None for a point in the unit square (v grows downwards)."""
    cx, head_r, top, hem = 0.5, 0.30, 0.40, 0.80
    left, right = cx - head_r, cx + head_r
    in_head = (u - cx) ** 2 + (v - top) ** 2 <= head_r ** 2
    # wavy hem: three rounded scallops
    t = (u - left) / (right - left)
    wave = hem + 0.07 * abs(math.sin(t * math.pi * 3))   # three rounded lobes
    in_body = left <= u <= right and top <= v <= wave
    if not (in_head or in_body):
        return None
    # eyes (an X for the blocked state), and a small "o" mouth
    for ex in (cx - 0.105, cx + 0.105):
        ey = top + 0.01
        if state == "bad":
            dx, dy = u - ex, v - ey
            if abs(dx) < 0.055 and abs(dy) < 0.055 and (abs(dx - dy) < 0.022 or abs(dx + dy) < 0.022):
                return "eye"
        elif ((u - ex) / 0.045) ** 2 + ((v - ey) / 0.07) ** 2 <= 1:
            return "eye"
    if state != "bad" and ((u - cx) / 0.04) ** 2 + ((v - (top + 0.14)) / 0.035) ** 2 <= 1:
        return "mouth"
    return "body"


def render(size, body_rgb, eye_rgb, state, disc_rgb=None):
    n = size * SS
    acc = [0.0] * (size * size * 4)
    for y in range(n):
        for x in range(n):
            u, v = (x + 0.5) / n, (y + 0.5) / n
            col = None
            part = ghost((u - 0.5) / 0.86 + 0.5, (v - 0.5) / 0.86 + 0.53, state) if disc_rgb else ghost(u, v, state)
            if part == "body":
                col = body_rgb + (255,)
            elif part in ("eye", "mouth"):
                col = eye_rgb + (255,)
            elif disc_rgb and (u - 0.5) ** 2 + (v - 0.5) ** 2 <= 0.49 ** 2:
                col = disc_rgb + (255,)
            if col:
                i = ((y // SS) * size + x // SS) * 4
                a = col[3] / 255
                acc[i] += col[0] * a; acc[i + 1] += col[1] * a; acc[i + 2] += col[2] * a; acc[i + 3] += col[3]
    k = SS * SS
    out = bytearray(size * size * 4)
    for i in range(0, len(acc), 4):
        alpha = acc[i + 3] / k
        if alpha:
            f = 255 / acc[i + 3]  # un-premultiply
            out[i], out[i + 1], out[i + 2] = (min(255, int(acc[i + j] * f)) for j in range(3))
        out[i + 3] = int(alpha)
    return out


out = Path(sys.argv[1] if len(sys.argv) > 1 else "icons"); out.mkdir(parents=True, exist_ok=True)
CRUST = (17, 17, 27)
states = {  # Catppuccin Mocha
    "off": ((166, 173, 200), "off"),     # subtext0: calm grey ghost
    "busy": ((249, 226, 175), "busy"),   # yellow
    "on": ((166, 227, 161), "on"),       # green
    "bad": ((243, 139, 168), "bad"),     # red, X eyes
}
for name, (rgb, st) in states.items():
    write_png(out / f"tray-{name}.png", 64, render(64, rgb, CRUST, st))
for sz, name in ((32, "32x32.png"), (128, "128x128.png"), (256, "icon.png")):
    write_png(out / name, sz, render(sz, (180, 190, 254), CRUST, "on", disc_rgb=(49, 50, 68)))
print("icons written to", out)

#!/usr/bin/env python3
"""Slice C3 car-HUD gate checker.

Modes:
  check_carhud_fb.py normal <60|120|300> <frame.ppm> <run.log> <sram.bin>
  check_carhud_fb.py pairs <f60.ppm> <f120.ppm> <f300.ppm>
  check_carhud_fb.py wasm <60|120|300> <wasm.txt> <native.log>
  check_carhud_fb.py bench <carhud_bench.log> <flat_bench.log>

Pins demo/phys3d_carhud.lila at frames 60, 120 and 300: PPM present-tail
FNV-1a and HUDPIN glyph-plane checksum/ink. Decodes both live HUD lines,
proves the speed integer matches the chassis velocity saved to SRAM at that
frame, asserts the 2x warning is absent at low speed and present at high
speed, and decodes the world-projected "Box" label. `pairs` proves the
screen-space HUD block keeps the same anchor across frames while the world
label moves. `bench` reports HUD-on vs HUD-off full-frame medians/spreads
on the car scene and the flat scene.
"""
import math
import re
import struct
import sys

WIDTH = 320
HEIGHT = 240

PINNED_FB = {
    60: 0x8C06FAD37FD4DC3D,
    120: 0x2CC08FDF61B0AEB4,
    300: 0xFB823165BEFE1AAD,
}
PINNED_HUD = {
    60: (0xA72A7CB68600FB9F, 273),
    120: (0x9BCA46D481ED1607, 679),
    300: (0x708F21A7BD5888A3, 280),
}
# SRAM byte offset of the frame's saved (vx, vz, speed) f32 triple.
SRAM_OFF = {60: 0, 120: 12, 300: 24}
# Screen-space decodes: (x, y, glyphs, scale).
SPEED_LABEL = (8, 8, 9, 1)
FRAME_LABEL = (8, 22, 9, 1)
WARN_LABEL = (8, 40, 10, 2)
WARN = "Over Limit"
SPEED_LIMIT_KMH = 20
# World-projected "Box" label top-left per pinned frame.
WORLD_POS = {60: (160, 137), 120: (160, 150), 300: (99, 161)}
WORLD_TEXT = "Box"


def load_ppm(path):
    data = open(path, "rb").read()
    parts = data.split(b"\n", 3)
    if len(parts) != 4 or parts[0] != b"P6":
        raise SystemExit(f"FAIL: {path}: not a binary PPM")
    try:
        w, h = map(int, parts[1].split())
        maxv = int(parts[2])
    except Exception:
        raise SystemExit(f"FAIL: {path}: bad PPM header")
    px = parts[3]
    if maxv != 255 or len(px) != w * h * 3:
        raise SystemExit(f"FAIL: {path}: bad PPM dimensions/payload")
    return w, h, px


def fnv_rgba(px):
    h = 0xCBF29CE484222325
    for i in range(0, len(px), 3):
        for b in (px[i], px[i + 1], px[i + 2], 255):
            h ^= b
            h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def load_font():
    src = open("runtime/src/engine.zig").read()
    seg = src[src.index("pub fn glyph5x7"):]
    seg = seg[:seg.index("fn cam3Active")]
    font = {}
    for m in re.finditer(
        r"^\s*('(?:\\.|[^'])'|0x[0-9A-Fa-f]+)\s*=>\s*\.\{([^}]*)\}", seg, re.M
    ):
        lit, rows = m.group(1), m.group(2)
        if lit.startswith("'"):
            body = lit[1:-1]
            ch = {"\\'": "'", "\\\\": "\\"}.get(body, body)
        else:
            ch = chr(int(lit, 16))
        vals = tuple(
            int(x.strip().replace("0b", ""), 2) for x in rows.split(",") if x.strip()
        )
        if len(vals) != 7:
            raise SystemExit(f"FAIL: glyph {lit!r} has {len(vals)} rows, expected 7")
        font[ch] = vals
    rev = {}
    for ch, rows in font.items():
        if rows in rev:
            raise SystemExit(f"FAIL: glyphs {rev[rows]!r} and {ch!r} share a shape")
        rev[rows] = ch
    if len(font) != 95:
        raise SystemExit(f"FAIL: font has {len(font)} glyphs, expected 95")
    return rev


def is_white(px, w, x, y):
    if x < 0 or y < 0 or x >= w or y >= HEIGHT:
        return False
    o = (y * w + x) * 3
    return px[o] == 255 and px[o + 1] == 255 and px[o + 2] == 255


def decode_fixed(px, w, x0, y0, n, scale, rev):
    out = ""
    for k in range(n):
        rows = []
        for r in range(7):
            bits = 0
            for c in range(5):
                x = x0 + k * 6 * scale + c * scale + scale // 2
                y = y0 + r * scale + scale // 2
                bits = (bits << 1) | (1 if is_white(px, w, x, y) else 0)
            rows.append(bits)
        out += rev.get(tuple(rows), "?")
    return out


def white_pixels(px, w, y0, y1, x0=0, x1=WIDTH):
    pts = []
    for y in range(y0, y1):
        for x in range(x0, x1):
            if is_white(px, w, x, y):
                pts.append((x, y))
    return pts


def bbox(pts):
    xs = [p[0] for p in pts]
    ys = [p[1] for p in pts]
    return min(xs), min(ys), max(xs), max(ys)


def parse_log(path):
    txt = open(path, "r", errors="replace").read()
    m = re.search(
        r"HUDPIN checksum=0x([0-9A-Fa-f]+) ink=(\d+) w=(\d+) h=(\d+)", txt
    )
    if not m:
        raise SystemExit(f"FAIL: {path}: no HUDPIN line")
    st = re.search(r"state hash \(abi\): 0x([0-9A-Fa-f]+)", txt)
    return {
        "checksum": int(m.group(1), 16),
        "ink": int(m.group(2)),
        "w": int(m.group(3)),
        "h": int(m.group(4)),
        "state": int(st.group(1), 16) if st else None,
    }


def read_physics_speed(sram_path, frame):
    b = open(sram_path, "rb").read()
    if len(b) != 256:
        raise SystemExit(f"FAIL: {sram_path}: SRAM length {len(b)}, expected 256")
    vx, vz, sp = struct.unpack_from("<3f", b, SRAM_OFF[frame])
    kmh_vel = int(math.hypot(vx, vz) * 3.6)
    kmh_sp = int(sp * 3.6)
    if kmh_vel != kmh_sp:
        raise SystemExit(
            f"FAIL: frame {frame}: saved speed {sp!r} disagrees with velocity "
            f"vx={vx!r} vz={vz!r} ({kmh_sp} vs {kmh_vel} km/h)"
        )
    return vx, vz, sp, kmh_vel


def check_normal(frame, ppm_path, log_path, sram_path):
    if frame not in PINNED_FB:
        raise SystemExit(f"FAIL: unknown pinned frame {frame}")
    rev = load_font()
    w, h, px = load_ppm(ppm_path)
    if (w, h) != (WIDTH, HEIGHT):
        raise SystemExit(f"FAIL: frame is {w}x{h}, expected {WIDTH}x{HEIGHT}")
    info = parse_log(log_path)
    pin_fb = PINNED_FB[frame]
    pin_hud, pin_ink = PINNED_HUD[frame]
    got_fb = fnv_rgba(px)
    if got_fb != pin_fb:
        raise SystemExit(
            f"FAIL: frame {frame} PPM FNV 0x{got_fb:016X} != pinned 0x{pin_fb:016X}"
        )
    if info["checksum"] != pin_hud:
        raise SystemExit(
            f"FAIL: frame {frame} HUDPIN 0x{info['checksum']:016X} != pinned 0x{pin_hud:016X}"
        )
    if info["ink"] != pin_ink:
        raise SystemExit(f"FAIL: frame {frame} ink {info['ink']} != pinned {pin_ink}")
    if (info["w"], info["h"]) != (WIDTH, HEIGHT):
        raise SystemExit(f"FAIL: HUDPIN plane {info['w']}x{info['h']} != 320x240")

    vx, vz, sp, kmh = read_physics_speed(sram_path, frame)
    line1 = decode_fixed(px, w, *SPEED_LABEL, rev)
    want1 = f"Speed {kmh:03d}"
    if line1 != want1:
        raise SystemExit(
            f"FAIL: frame {frame} Speed line is {line1!r}, expected {want1!r} "
            f"(physics velocity vx={vx:.3f} vz={vz:.3f} -> {kmh} km/h)"
        )
    line2 = decode_fixed(px, w, *FRAME_LABEL, rev)
    want2 = f"Frame {frame:03d}"
    if line2 != want2:
        raise SystemExit(
            f"FAIL: frame {frame} frame line is {line2!r}, expected {want2!r}"
        )

    # 2x warning: present only above the 20 km/h limit.
    warn_pts = white_pixels(px, w, 35, 60)
    if kmh > SPEED_LIMIT_KMH:
        got_warn = decode_fixed(px, w, *WARN_LABEL, rev)
        if got_warn != WARN:
            raise SystemExit(
                f"FAIL: frame {frame} high-speed warning is {got_warn!r}, expected {WARN!r}"
            )
        if not warn_pts:
            raise SystemExit(f"FAIL: frame {frame} warning label has no glyph pixels")
        wx0, wy0, wx1, wy1 = bbox(warn_pts)
        if (wx0, wy0) != (WARN_LABEL[0], WARN_LABEL[1]):
            raise SystemExit(
                f"FAIL: frame {frame} warning block starts at ({wx0},{wy0}), "
                f"expected ({WARN_LABEL[0]},{WARN_LABEL[1]})"
            )
        warn_state = f"present {got_warn!r} box=({wx0},{wy0})-({wx1},{wy1})"
    else:
        if warn_pts:
            raise SystemExit(
                f"FAIL: frame {frame} low-speed warning is present "
                f"({len(warn_pts)} glyph pixels in y 35..59)"
            )
        warn_state = "absent"

    # World-space "Box" label (outside the screen HUD bands).
    world_pts = white_pixels(px, w, 60, HEIGHT)
    if not world_pts:
        raise SystemExit(f"FAIL: frame {frame} world label has no glyph pixels")
    wbx0, wby0, wbx1, wby1 = bbox(world_pts)
    world = decode_fixed(px, w, wbx0, wby0, 3, 1, rev)
    if world != WORLD_TEXT:
        raise SystemExit(
            f"FAIL: frame {frame} world label is {world!r}, expected {WORLD_TEXT!r}"
        )
    exp_pos = WORLD_POS[frame]
    if (wbx0, wby0) != exp_pos:
        raise SystemExit(
            f"FAIL: frame {frame} world label starts at ({wbx0},{wby0}), "
            f"expected {exp_pos}"
        )
    print(
        f"OK: frame {frame} fb=0x{got_fb:016X} hud=0x{pin_hud:016X} ink={pin_ink} "
        f"lines={[line1, line2]} warn={warn_state} "
        f"world={world!r}@({wbx0},{wby0})"
    )


def hud_line_origin(px, w, y0, y1):
    pts = white_pixels(px, w, y0, y1)
    if not pts:
        raise SystemExit(f"FAIL: HUD band y {y0}..{y1 - 1} has no glyph pixels")
    return bbox(pts)


def prefix_mask(px, w, x0, y0, n_chars, scale):
    # Fixed prefix glyph pixels (covers 5 glyphs: 30x7 at scale 1).
    return [
        is_white(px, w, x, y)
        for y in range(y0, y0 + 7 * scale)
        for x in range(x0, x0 + n_chars * 6 * scale - scale)
    ]


def find_world(px, w, rev):
    pts = white_pixels(px, w, 60, HEIGHT)
    if not pts:
        raise SystemExit("FAIL: no world label pixels")
    x0, y0, x1, y1 = bbox(pts)
    text = decode_fixed(px, w, x0, y0, 3, 1, rev)
    if text != WORLD_TEXT:
        raise SystemExit(f"FAIL: world label is {text!r}, expected {WORLD_TEXT!r}")
    return x0, y0, x1, y1


def check_pairs(p60, p120, p300):
    rev = load_font()
    frames = {}
    for f, path in ((60, p60), (120, p120), (300, p300)):
        w, h, px = load_ppm(path)
        if (w, h) != (WIDTH, HEIGHT):
            raise SystemExit(f"FAIL: {path}: {w}x{h}, expected {WIDTH}x{HEIGHT}")
        frames[f] = (w, px)
    # HUD block anchors: speed row stays at (8,8), frame row at (8,22), and
    # every HUD pixel stays inside the top-left screen-space block.
    prefixes = {60: [], 120: [], 300: []}
    for f, (w, px) in frames.items():
        x0, y0, x1, y1 = hud_line_origin(px, w, 8, 15)
        if (x0, y0) != (8, 8) or x1 > 61:
            raise SystemExit(
                f"FAIL: frame {f} Speed HUD block at ({x0},{y0})..({x1},{y1}), "
                "expected anchor (8,8) width <= 54"
            )
        x0, y0, x1, y1 = hud_line_origin(px, w, 22, 29)
        if (x0, y0) != (8, 22) or x1 > 61:
            raise SystemExit(
                f"FAIL: frame {f} Frame HUD block at ({x0},{y0})..({x1},{y1}), "
                "expected anchor (8,22) width <= 54"
            )
        outside = white_pixels(px, w, 0, 60, 140, WIDTH)
        if outside:
            raise SystemExit(
                f"FAIL: frame {f}: HUD row pixels outside the screen-space block "
                f"at {outside[:3]}"
            )
        prefixes[f].append(prefix_mask(px, w, 8, 8, 5, 1))
        prefixes[f].append(prefix_mask(px, w, 8, 22, 5, 1))
    for other in (120, 300):
        if prefixes[60] != prefixes[other]:
            raise SystemExit(
                f"FAIL: screen-space HUD prefix mask moved between frames 60 and {other}"
            )
        print(f"OK: screen-space HUD prefix mask fixed between frames 60 and {other}")

    world = {}
    for f, (w, px) in frames.items():
        world[f] = find_world(px, w, rev)
        print(f"OK: frame {f} world label {WORLD_TEXT!r} at ({world[f][0]},{world[f][1]})")
    if world[60][:2] == world[120][:2] or world[60][:2] == world[300][:2]:
        raise SystemExit(
            f"FAIL: world label did not move across pinned frames: {world}"
        )
    moved = math.hypot(world[300][0] - world[60][0], world[300][1] - world[60][1])
    if moved < 5.0:
        raise SystemExit(f"FAIL: world label moved only {moved:.1f}px")
    print(
        f"OK: screen-space HUD block stayed put while world label moved "
        f"{world[60][:2]} -> {world[120][:2]} -> {world[300][:2]} ({moved:.1f}px)"
    )


def check_wasm(frame, wasm_path, native_path):
    if frame not in PINNED_HUD:
        raise SystemExit(f"FAIL: unknown pinned frame {frame}")
    txt = open(wasm_path, "r", errors="replace").read()
    m = re.search(
        r"HUDWASM checksum=0x([0-9A-Fa-f]+) ink=(\d+) state=0x([0-9A-Fa-f]+) frames=(\d+)",
        txt,
    )
    if not m:
        raise SystemExit(f"FAIL: {wasm_path}: no HUDWASM line")
    wc, wi, ws, wf = (
        int(m.group(1), 16),
        int(m.group(2)),
        int(m.group(3), 16),
        int(m.group(4)),
    )
    info = parse_log(native_path)
    pin_hud, pin_ink = PINNED_HUD[frame]
    if wf != frame:
        raise SystemExit(f"FAIL: wasm ran {wf} frames, expected {frame}")
    if wc != pin_hud or wi != pin_ink:
        raise SystemExit(
            f"FAIL: wasm HUD 0x{wc:016X}/ink={wi} != pinned 0x{pin_hud:016X}/ink={pin_ink}"
        )
    if wc != info["checksum"] or wi != info["ink"]:
        raise SystemExit("FAIL: wasm HUD checksum/ink differs from native HUDPIN")
    if info["state"] is None:
        raise SystemExit("FAIL: native log has no state hash (abi)")
    if ws != info["state"]:
        raise SystemExit(
            f"FAIL: wasm state 0x{ws:016X} != native state 0x{info['state']:016X}"
        )
    print(
        f"OK: wasm frame {frame} hud=0x{wc:016X} ink={wi} state=0x{ws:016X} == native"
    )


def parse_bench(path):
    txt = open(path, "r", errors="replace").read()
    out = {}
    for which in ("on", "off"):
        m = re.search(
            rf"CARHUDBENCH hud={which} frames=(\d+) runs=5 median_ns=(\d+) "
            rf"min_ns=(\d+) max_ns=(\d+) per_frame_ns=([0-9.]+)",
            txt,
        )
        if not m:
            raise SystemExit(f"FAIL: {path}: missing CARHUDBENCH hud={which}")
        frames = int(m.group(1))
        med, lo, hi = int(m.group(2)), int(m.group(3)), int(m.group(4))
        per = float(m.group(5))
        if frames <= 0 or med <= 0 or not (0 < lo <= med <= hi):
            raise SystemExit(
                f"FAIL: {path} hud={which} invalid bench: "
                f"frames={frames} median={med} spread={lo}..{hi}"
            )
        out[which] = (frames, med, lo, hi, per)
    if out["on"][0] != out["off"][0]:
        raise SystemExit(
            f"FAIL: {path}: HUD on/off measured different frame counts "
            f"({out['on'][0]} vs {out['off'][0]})"
        )
    if out["on"][1] <= out["off"][1]:
        raise SystemExit(
            f"FAIL: {path}: HUD-on median {out['on'][1]}ns <= HUD-off median "
            f"{out['off'][1]}ns"
        )
    return out


def check_bench(carhud_path, flat_path):
    car = parse_bench(carhud_path)
    flat = parse_bench(flat_path)
    frames = car["on"][0]
    car_delta = car["on"][1] - car["off"][1]
    flat_delta = flat["on"][1] - flat["off"][1]
    over_flat = car_delta - flat_delta

    def fmt(d):
        return (
            f"on={d['on'][1]}ns (spread {d['on'][2]}..{d['on'][3]}ns) "
            f"off={d['off'][1]}ns (spread {d['off'][2]}..{d['off'][3]}ns) "
            f"delta={d['on'][1] - d['off'][1]}ns "
            f"({(d['on'][1] - d['off'][1]) / frames:.1f}ns/frame)"
        )

    print(f"OK: carhud bench ({frames} frames): {fmt(car)}")
    print(f"OK: flat bench ({frames} frames): {fmt(flat)}")
    print(
        f"OK: HUD delta over flat scene = {over_flat}ns "
        f"({over_flat / frames:.1f}ns/frame; carhud {car_delta}ns - flat {flat_delta}ns)"
    )


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "normal":
        check_normal(int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5])
    elif mode == "pairs":
        check_pairs(sys.argv[2], sys.argv[3], sys.argv[4])
    elif mode == "wasm":
        check_wasm(int(sys.argv[2]), sys.argv[3], sys.argv[4])
    elif mode == "bench":
        check_bench(sys.argv[2], sys.argv[3])
    else:
        raise SystemExit(f"FAIL: unknown mode {mode}")


if __name__ == "__main__":
    main()

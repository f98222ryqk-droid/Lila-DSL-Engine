#!/usr/bin/env python3
"""Slice C1 dynamic HUD gate checker.

Usage:
  check_hud_fb.py normal <10|35> <frame.ppm> <run.log>
  check_hud_fb.py pairs <frame10.ppm> <frame35.ppm>
  check_hud_fb.py wasm <10|35> <wasm.txt> <native.log>
  check_hud_fb.py bench <bench.log>

Pins the demo/phys3d_hud.lila framebuffer FNV-1a and HUDPIN glyph-plane
checksum at frames 10 and 35, decodes the three 5x7-font label rows and
verifies their exact text ("FRAME 000 LIVE" static, "FRAME NNN LIVE"
live, "DATA" from a global array). `pairs` proves the static label and
the extra-data label are frozen while the live label changes. `wasm`
compares the wasm tier's checksum/ink/state against native. `bench`
parses the 5-run median/spread from --hud-bench.
"""
import re
import sys

WIDTH = 320
HEIGHT = 240

# FNV-1a over RGBA ppm pixels (A ignored -> 255), native PPM present tail.
PINNED_FB = {
    10: 0x181CEE44C12D7877,
    35: 0x4D19903907F34E15,
}
# FNV-1a over the engine's ui_text_px u32 glyph plane (LE bytes).
PINNED_HUD = {
    10: (0x91EB8E20EF5AE923, 456),
    35: (0x12497F666419F29B, 458),
}
LABEL_XY = ((12, 10), (12, 26), (12, 42))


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
    seg = seg[:seg.index("return null;")]
    font = {}
    for ch, rows in re.findall(r"'(.)' => \.\{ ([^}]+) \}", seg):
        vals = []
        for r in rows.split(","):
            r = r.strip()
            if r:
                vals.append(int(r.replace("0b", ""), 2))
        if len(vals) == 7:
            font[tuple(vals)] = ch
    return font


def decode_label(px, w, x0, y0, n, font):
    out = ""
    for k in range(n):
        rows = []
        for r in range(7):
            bits = 0
            for c in range(5):
                o = ((y0 + r) * w + (x0 + k * 6 + c)) * 3
                # Glyphs are overlaid after the present tail as exact pure white.
                bits = (bits << 1) | (1 if px[o] == 255 and px[o + 1] == 255 and px[o + 2] == 255 else 0)
            rows.append(bits)
        if all(v == 0 for v in rows):
            out += " "
        else:
            out += font.get(tuple(rows), "?")
    return out.rstrip()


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
        "text": txt,
    }


def check_normal(frame, ppm_path, log_path):
    if frame not in PINNED_FB:
        raise SystemExit(f"FAIL: unknown pinned frame {frame}")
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
    font = load_font()
    expected = ["FRAME 000 LIVE", f"FRAME {frame:03d} LIVE", "DATA"]
    got = []
    for (x0, y0), want in zip(LABEL_XY, expected):
        text = decode_label(px, w, x0, y0, 15, font)
        got.append(text)
        if text != want:
            raise SystemExit(f"FAIL: frame {frame} label at ({x0},{y0}) is {text!r}, expected {want!r}")
    print(
        f"OK: frame {frame} fb=0x{pin_fb:016X} hud=0x{pin_hud:016X} "
        f"ink={pin_ink} labels={got}"
    )


def check_pairs(p10, p35):
    w1, _, px1 = load_ppm(p10)
    w2, _, px2 = load_ppm(p35)
    if w1 != w2:
        raise SystemExit("FAIL: pair widths differ")
    bands = (("static", 10), ("live", 26), ("extra", 42))
    for name, y0 in bands:
        a = px1[(y0 * w1) * 3 : ((y0 + 7) * w1) * 3]
        b = px2[(y0 * w1) * 3 : ((y0 + 7) * w1) * 3]
        lit = sum(1 for i in range(0, len(a), 3) if a[i] == 255 and a[i + 1] == 255 and a[i + 2] == 255)
        if lit == 0:
            raise SystemExit(f"FAIL: {name} label band has no glyph pixels")
        if name == "live":
            if a == b:
                raise SystemExit("FAIL: live label did not change between frames 10 and 35")
        else:
            if a != b:
                raise SystemExit(f"FAIL: {name} label changed between frames 10 and 35")
        print(f"OK: {name} label band lit={lit} changed={a != b}")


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
    wc, wi, ws, wf = int(m.group(1), 16), int(m.group(2)), int(m.group(3), 16), int(m.group(4))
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


def check_bench(path):
    txt = open(path, "r", errors="replace").read()
    m = re.search(
        r"HUDBENCH iters=(\d+) static_median_ns=(\d+) static_min_ns=(\d+) "
        r"static_max_ns=(\d+) dynamic_median_ns=(\d+) dynamic_min_ns=(\d+) "
        r"dynamic_max_ns=(\d+) delta_median_ns=(-?\d+) "
        r"static_ns_per_call=([0-9.]+) dynamic_ns_per_call=([0-9.]+) "
        r"delta_ns_per_call=(-?[0-9.]+)",
        txt,
    )
    if not m:
        raise SystemExit(f"FAIL: {path}: no HUDBENCH line")
    iters = int(m.group(1))
    smed, smin, smax = int(m.group(2)), int(m.group(3)), int(m.group(4))
    dmed, dmin, dmax = int(m.group(5)), int(m.group(6)), int(m.group(7))
    if iters < 5:
        raise SystemExit(f"FAIL: bench iters {iters} < 5")
    for name, med, lo, hi in (
        ("static", smed, smin, smax),
        ("dynamic", dmed, dmin, dmax),
    ):
        if not (0 < lo <= med <= hi):
            raise SystemExit(f"FAIL: {name} median/min/max invalid: {lo}/{med}/{hi}")
    if dmed > 8 * smed:
        raise SystemExit(f"FAIL: dynamic label draw unexpectedly slow ({dmed} vs {smed})")
    print(
        f"BENCH 5 runs x {iters} iters: static median={m.group(9)} ns/call "
        f"[{smin}..{smax} total], dynamic median={m.group(10)} ns/call "
        f"[{dmin}..{dmax} total], delta={m.group(11)} ns/call"
    )


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    mode = sys.argv[1]
    if mode == "normal":
        check_normal(int(sys.argv[2]), sys.argv[3], sys.argv[4])
    elif mode == "pairs":
        check_pairs(sys.argv[2], sys.argv[3])
    elif mode == "wasm":
        check_wasm(int(sys.argv[2]), sys.argv[3], sys.argv[4])
    elif mode == "bench":
        check_bench(sys.argv[2])
    else:
        raise SystemExit(f"FAIL: unknown mode {mode}")


if __name__ == "__main__":
    main()

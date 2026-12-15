#!/usr/bin/env python3
"""Slice C2 HUD text gate checker.

Modes:
  check_hud_text_fb.py normal <10|40> <frame.ppm> <run.log>
  check_hud_text_fb.py pairs <frame10.ppm> <frame40.ppm>
  check_hud_text_fb.py wasm <10|40> <wasm.txt> <native.log>
  check_hud_text_fb.py bench <bench.log>
  check_hud_text_fb.py font

Pins demo/phys3d_hud_text.lila at frames 10 and 40: framebuffer FNV-1a
and HUDPIN glyph-plane checksum/ink. Verifies the full 95-glyph printable
ASCII font is present, decodes the screen-space HUD line, the 2x and 3x
scaled labels, and the world-projected mixed-case lines with kerning on
and off. `pairs` proves the screen-space HUD band is identical across 30
frames while the projected world labels moved. `bench` parses the 5-run
median/spread lines from --hud-text-bench.
"""
import re
import sys

WIDTH = 320
HEIGHT = 240

# FNV-1a over RGBA ppm pixels (A ignored -> 255), native PPM present tail.
PINNED_FB = {
    10: 0x6A5E7E1D7C2E5A18,
    40: 0xE6FF7C0555FB0ADD,
}
# FNV-1a over the engine's ui_text_px u32 glyph plane (LE bytes).
PINNED_HUD = {
    10: (0xCD240ACC18C41753, 1388),
    40: (0x05AADBC4E4F27353, 1388),
}
# (x, y, glyph count, scale) for screen-space fixed labels.
HUD_LABEL = (10, 8, 8, 1)
S2_LABEL = (10, 26, 8, 2)
S3_LABEL = (10, 50, 8, 3)
# World-projected mixed-case labels: (kern_on, kern_off) top-left per frame.
WORLD_POS = {
    10: ((119, 136), (79, 152)),
    40: ((95, 136), (31, 152)),
}
MIXED = "Mixed AV"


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
    return font


def load_kern():
    src = open("runtime/src/engine.zig").read()
    seg = src[src.index("const KERN_PAIRS"):]
    seg = seg[:seg.index("};")]
    pairs = {}
    for a, b, px in re.findall(
        r"\.\{\s*\.a = '(.)',\s*\.b = '(.)',\s*\.px = (-?\d+)\s*\}", seg
    ):
        pairs[(a, b)] = int(px)
    return pairs


def check_font():
    font = load_font()
    missing = [chr(c) for c in range(0x20, 0x7F) if chr(c) not in font]
    if missing:
        raise SystemExit(f"FAIL: font missing printable ASCII glyphs: {missing!r}")
    if len(font) != 95:
        raise SystemExit(f"FAIL: font has {len(font)} glyphs, expected 95")
    rev = {}
    for ch, rows in font.items():
        if rows in rev:
            raise SystemExit(f"FAIL: glyphs {rev[rows]!r} and {ch!r} share a shape")
        rev[rows] = ch
    print("OK: font 95/95 printable ASCII glyphs, unique shapes")
    return font, rev


def is_white(px, w, x, y):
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


def decode_kerned(px, w, x0, y0, text, kern_on, kern, rev):
    out = ""
    gx = x0
    for k, ch in enumerate(text):
        rows = []
        for r in range(7):
            bits = 0
            for c in range(5):
                bits = (bits << 1) | (1 if is_white(px, w, gx + c, y0 + r) else 0)
            rows.append(bits)
        out += rev.get(tuple(rows), "?")
        adv = 6
        if kern_on and k + 1 < len(text):
            adv += kern.get((ch, text[k + 1]), 0)
        gx += adv
    return out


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


def check_normal(frame, ppm_path, log_path):
    if frame not in PINNED_FB:
        raise SystemExit(f"FAIL: unknown pinned frame {frame}")
    font, rev = check_font()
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

    got_hud = decode_fixed(px, w, *HUD_LABEL, rev)
    if got_hud != "Hud Lock":
        raise SystemExit(f"FAIL: frame {frame} HUD label is {got_hud!r}, expected 'Hud Lock'")
    got_s2 = decode_fixed(px, w, *S2_LABEL, rev)
    if got_s2 != "Scale 2x":
        raise SystemExit(f"FAIL: frame {frame} 2x label is {got_s2!r}, expected 'Scale 2x'")
    got_s3 = decode_fixed(px, w, *S3_LABEL, rev)
    if got_s3 != "Scale 3x":
        raise SystemExit(f"FAIL: frame {frame} 3x label is {got_s3!r}, expected 'Scale 3x'")

    kern = load_kern()
    if kern.get(("A", "V")) != -1:
        raise SystemExit("FAIL: A-V kerning pair missing from KERN_PAIRS")
    (xa, ya), (xb, yb) = WORLD_POS[frame]
    got_on = decode_kerned(px, w, xa, ya, MIXED, True, kern, rev)
    if got_on != MIXED:
        raise SystemExit(
            f"FAIL: frame {frame} kern-on mixed label is {got_on!r}, expected {MIXED!r}"
        )
    got_off = decode_kerned(px, w, xb, yb, MIXED, False, kern, rev)
    if got_off != MIXED:
        raise SystemExit(
            f"FAIL: frame {frame} kern-off mixed label is {got_off!r}, expected {MIXED!r}"
        )
    print(
        f"OK: frame {frame} fb=0x{pin_fb:016X} hud=0x{pin_hud:016X} "
        f"ink={pin_ink} labels={[got_hud, got_on, got_off, got_s2, got_s3]}"
    )


def white_band(px, w, y0, height=7):
    return [
        is_white(px, w, x, y)
        for y in range(y0, y0 + height)
        for x in range(WIDTH)
    ]


def check_pairs(p10, p40):
    w1, _, px1 = load_ppm(p10)
    w2, _, px2 = load_ppm(p40)
    if w1 != w2:
        raise SystemExit("FAIL: pair widths differ")
    # Screen-space HUD glyph mask: identical across 30 frames of camera motion.
    y0 = HUD_LABEL[1]
    a = white_band(px1, w1, y0)
    b = white_band(px2, w2, y0)
    lit = sum(1 for v in a if v)
    if lit == 0:
        raise SystemExit("FAIL: screen-space HUD band has no glyph pixels")
    if a != b:
        raise SystemExit("FAIL: screen-space HUD glyph mask changed between frames 10 and 40")
    print(f"OK: screen-space HUD still across 30 frames lit={lit}")
    # World-projected labels: glyph masks must have moved with the camera.
    for name, yband in (("world-kern", 136), ("world-off", 152)):
        a = white_band(px1, w1, yband)
        b = white_band(px2, w2, yband)
        lit = sum(1 for v in a if v)
        if lit == 0:
            raise SystemExit(f"FAIL: {name} band has no glyph pixels")
        if a == b:
            raise SystemExit(f"FAIL: {name} label did not move with the camera")
        print(f"OK: {name} moved with camera (frame10 != frame40) lit={lit}")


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
    need = ("scale1", "scale2", "scale3", "screen")
    out = []
    for name in need:
        m = re.search(
            rf"HUDTEXTBENCH label={name} iters=(\d+) median_ns=(\d+) min_ns=(\d+) "
            rf"max_ns=(\d+) ns_per_call=([0-9.]+)",
            txt,
        )
        if not m:
            raise SystemExit(f"FAIL: {path}: missing HUDTEXTBENCH label={name}")
        iters = int(m.group(1))
        med, lo, hi = int(m.group(2)), int(m.group(3)), int(m.group(4))
        per = float(m.group(5))
        if iters < 5:
            raise SystemExit(f"FAIL: bench {name} iters {iters} < 5")
        if not (lo <= med <= hi) or med <= 0:
            raise SystemExit(f"FAIL: bench {name} spread invalid: min={lo} med={med} max={hi}")
        out.append(
            f"{name}: median={med}ns ({per:.2f} ns/call) spread={lo}..{hi}ns"
        )
    print("OK: bench " + "; ".join(out))


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "normal":
        check_normal(int(sys.argv[2]), sys.argv[3], sys.argv[4])
    elif mode == "pairs":
        check_pairs(sys.argv[2], sys.argv[3])
    elif mode == "wasm":
        check_wasm(int(sys.argv[2]), sys.argv[3], sys.argv[4])
    elif mode == "bench":
        check_bench(sys.argv[2])
    elif mode == "font":
        check_font()
    else:
        raise SystemExit(f"FAIL: unknown mode {mode}")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""probe_web_add_calc.py — v40: the derivation instrument
for the ADDITIVE textured cart (demo/web_probe_add.lila — the committed
Add_f1 gate leg). Mirrors probe_web_tex_calc.py with
two differences the T fixture never models:

  * PER-DRAW ADDITIVE — the sprite's add:true token rides BOTH the
    under-fill (the stream's flat quad, painted additively by the walk's
    v39 arm) and the textured instance (pass 2.5's u_add branch: min(db +
    ((sc*a)>>8), 255) trunc under knobs=0 — the arm the T fixture never
    exercises).
  * OVERLAPPING INSTANCES — two quadds share pixels, so the model paints
    the browser's TRUE composition: ALL fills first (stream order), then
    the textured instances (draw order). The T fixture is pairwise
    disjoint, so per-draw interleaving == after-the-stream there; here it
    is NOT, and the model must be the honest one.
  * v41 (the knob states over the ADDITIVE textured composite): knobs
    thread through every put_px — gamma (bit 4) rides the engine's
    additive LINEAR-light branch L2S[lutIdx(S2L[dst] + (S2L[src]*a>>8)
    + dth)] on the modulated texel (and the same gamma branches on the
    under-fills/starfield); dither (bit 2) feeds the per-pixel Bayer site
    on both arms. Emits the full additive matrix: Add_f1 (knobs=0),
    AddG_f1 (16), AddGD_f1 (20), AddD_f1 (4).
  * v45 (the ADDITIVE atlas-texel-alpha class): #addalpha — the same
    alphatex.qoi through the ATLAS decide, on the additive arm at
    PAYLOAD coverage (hull a=139 / stripe a=95 / GHOST/VOID 0 — v40's
    additive coverage was always tint-derived 127/254). Three draws
    mirror the T cart: the standalone at (400,96) white tint, the
    additive STACK at (404,100) tint 0x80C0FF80 (tinted hull a=70 over
    the accumulated dst; the GHOST texels ride it — under gamma+dither
    the additive arm's LUT round-trip L2S[lutIdx(S2L[d] + dth)] dithers
    the DST itself, the v44-strongest class now through the atlas
    page), and the PURE instance at (204,64) — every class's single
    additive blend. The named class probes self-verify placement
    (purity/stack/star asserts, the T instrument's discipline); the
    every-texel grid walk covers the three new spans wholesale.

Emits (into a dir):
  expectations.json   { Add_f1, AddG_f1, AddGD_f1, AddD_f1, boundaries }
                      (knobs 0/16/20/4 — tol 0 everywhere)
  <cfg>.derived.raw   the full-frame 512x512 RGBA replica per config
Validate modes:
  --validate-cpu <raw> <frame> [knobs]  the replica vs the CPU raster OUTSIDE
                                 the textured spans (the flat-world anchor;
                                 knobs must match the runner flags)
  --validate <raw> <frame> [knobs]  probes vs a dump (the browser readback)
"""
import json
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "lila", "scripts"))
from probe_web_calc import base_bg, checker, chan_mul, mod_color, put_px, starfield

PACK = os.environ.get("WEBADD_PACK", "/tmp/webadd/game.forgepack")


def parse_pack(path):
    b = open(path, "rb").read()
    assert b[0:4] == b"FGP1", "bad magic"
    n = struct.unpack_from("<I", b, 4)[0]
    off = 8 + n * 12
    secs = {}
    for i in range(n):
        s = 8 + i * 12
        tag = b[s:s + 4]
        idx, ln = struct.unpack_from("<II", b, s + 4)
        secs[(bytes(tag), idx)] = b[off:off + ln]
        off += ln
    atl1 = secs[(b"ATL1", 0xFFFFFFFF)]
    pw, ph = struct.unpack_from("<II", atl1, 0)
    page = atl1[8:8 + pw * ph * 4]
    rects = {}
    atls = secs.get((b"ATLS", 0xFFFFFFFF))
    if atls:
        cnt = struct.unpack_from("<H", atls, 0)[0]
        for r in range(cnt):
            o = 2 + r * 12
            spr, tex, x, y, w, h = struct.unpack_from("<6H", atls, o)
            rects[spr] = (x, y, w, h)
    return pw, ph, page, rects


PW, PH, PAGE, RECTS = parse_pack(PACK)


def page_texel(px, py):
    o = (py * PW + px) * 4
    return tuple(PAGE[o:o + 4])


QUAD_BBOX = (-3, -3, 7, 7)
BADGE_BBOX = (-7, -7, 15, 15)
QFILL = BFILL = 0x777777
FFILL = 0x22AA44

# (spr, cx, cy, tint, bbox, fill, additive) — the cart's draw() order
DRAWS = [
    (0, 150, 380, 0xFFFFFFFF, (-4, -4, 8, 8), FFILL, False),
    (1, 100, 120, 0x80808080, QUAD_BBOX, QFILL, True),
    (1, 104, 124, 0x80808080, QUAD_BBOX, QFILL, True),
    (2, 302, 142, 0xFF8040FF, BADGE_BBOX, BFILL, True),
    (1, 152, 382, 0x80808080, QUAD_BBOX, QFILL, True),
    # v45: #addalpha (sprite 3, alphatex.qoi) — the additive arm of the
    # atlas-texel classes: the standalone (white tint — PAYLOAD coverage
    # 139/95 additive, never gated before), the STACK (tint 0x80C0FF80 —
    # tinted mid-alpha rgb over the accumulated dst, the GHOST texels
    # riding it for AddGD's LUT-dither class), the PURE instance.
    (3, 400, 96, 0xFFFFFFFF, BADGE_BBOX, QFILL, True),
    (3, 404, 100, 0x80C0FF80, BADGE_BBOX, QFILL, True),
    (3, 204, 64, 0xFFFFFFFF, BADGE_BBOX, QFILL, True),
]


def oracle_span(cx, cy, bbox):
    bx0, by0, bw, bh = bbox
    x0 = (cx * 256 + 255 * bx0) >> 8
    x1 = (cx * 256 + 255 * (bx0 + bw)) >> 8
    y0 = (cy * 256 + 255 * by0) >> 8
    y1 = (cy * 256 + 255 * (by0 + bh)) >> 8
    return x0, y0, x1, y1


def _u16(base, size, fx, dim):
    return int((base + fx * size) / dim * 65535 + 0.5)


def texel_at(draw_idx, frame, sx, sy):
    spr, cx, cy, tint, bbox, fill, add = DRAWS[draw_idx]
    bx0, by0, bw, bh = bbox
    rx, ry, rw, rh = RECTS[spr]
    x0, y0, x1, y1 = oracle_span(cx, cy, bbox)
    u0, u1 = _u16(rx, rw, 0.0, PW), _u16(rx, rw, 1.0, PW)
    v0, v1 = _u16(ry, rh, 0.0, PH), _u16(ry, rh, 1.0, PH)
    tx = (sx + 0.5 - x0) / (x1 - x0)
    ty = (sy + 0.5 - y0) / (y1 - y0)
    ua = u0 + tx * (u1 - u0)
    va = v0 + ty * (v1 - v0)
    px = min(PW - 1, int(ua * PW / 65535))
    py = min(PH - 1, int(va * PH / 65535))
    return page_texel(px, py)


def covered(draw_idx, frame, sx, sy):
    spr, cx, cy, tint, bbox, fill, add = DRAWS[draw_idx]
    x0, y0, x1, y1 = oracle_span(cx, cy, bbox)
    return x0 < sx + 0.5 < x1 and y0 < sy + 0.5 < y1


def modulated_src(draw_idx, frame, sx, sy):
    spr, cx, cy, tint, bbox, fill, add = DRAWS[draw_idx]
    t = texel_at(draw_idx, frame, sx, sy)
    mr, mg, mb, ma = (tint >> 24) & 0xFF, (tint >> 16) & 0xFF, (tint >> 8) & 0xFF, tint & 0xFF
    src = (chan_mul(t[0], mr), chan_mul(t[1], mg), chan_mul(t[2], mb))
    return src, chan_mul(t[3], ma)


def scene_bg(knobs, frame, sx, sy):
    return base_bg(knobs, frame - 1, sx, sy)


def editor_pixel(knobs, frame, sx, sy):
    """The browser's TRUE composition: the stream (every under-fill, draw
    order, per-draw additive), THEN the textured instances (draw order).
    The overlap pair makes the order matter — this is the honest model.
    v41: the knobs thread through every put_px (the engine's gamma
    linear-light branches + the dither Bayer site, both arms)."""
    gamma = bool(knobs & 16)
    dither = bool(knobs & 4)
    px = scene_bg(knobs, frame, sx, sy)
    for di, (spr, cx, cy, tint, bbox, fill, add) in enumerate(DRAWS):
        if not covered(di, frame, sx, sy):
            continue
        rgba = mod_color(fill << 8 | 0xFF, tint)
        px = put_px(px, rgba, add, dither, sx, sy, gamma)
    for di, (spr, cx, cy, tint, bbox, fill, add) in enumerate(DRAWS):
        if spr == 0 or not covered(di, frame, sx, sy):
            continue
        src, a = modulated_src(di, frame, sx, sy)
        px = put_px(px, (src[0] << 24) | (src[1] << 16) | (src[2] << 8) | a,
                    add, dither, sx, sy, gamma)
    return px


def expected_frame(knobs, frame):
    out = bytearray(512 * 512 * 4)
    for y in range(512):
        for x in range(512):
            r, g, b = editor_pixel(knobs, frame, x, y)
            gi = (y * 512 + x) * 4
            out[gi] = r
            out[gi + 1] = g
            out[gi + 2] = b
            out[gi + 3] = 255
    return out


def probe_screen(di, frame, col, row):
    """The screen pixel whose oracle uv lands in image texel (col, row)."""
    spr, cx, cy, tint, bbox, fill, add = DRAWS[di]
    bx0, by0, bw, bh = bbox
    x0, y0, x1, y1 = oracle_span(cx, cy, bbox)
    rx, ry, rw, rh = RECTS[spr]
    u0, u1 = _u16(rx, rw, 0.0, PW), _u16(rx, rw, 1.0, PW)
    v0, v1 = _u16(ry, rh, 0.0, PH), _u16(ry, rh, 1.0, PH)
    p = rx + col + 0.5
    ua = p / PW * 65535
    tx = (ua - u0) / (u1 - u0)
    p = ry + row + 0.5
    va = p / PH * 65535
    ty = (va - v0) / (v1 - v0)
    sx = x0 + tx * (x1 - x0) - 0.5
    sy = y0 + ty * (y1 - y0) - 0.5
    return round(sx), round(sy)


def star_covered(frame, sx, sy):
    for (x, y, sz, _rgba) in starfield(frame - 1):
        if x <= sx < x + sz and y <= sy < y + sz:
            return True
    return False


def probes_for(knobs, frame):
    gamma = bool(knobs & 16)
    dither = bool(knobs & 4)
    P = []

    def add(label, sx, sy, rgb, tol=0):
        if star_covered(frame, sx, sy):
            return
        P.append(dict(label=label, x=sx, y=sy, rgba=list(rgb), tol=tol, frame=frame))

    add("checker_bright", 30, 30, checker(30, 30), 0)
    stars = starfield(frame - 1)
    s0 = stars[0]
    add("star_add", s0[0], s0[1],
        put_px(checker(s0[0], s0[1]), s0[3], True, dither, s0[0], s0[1], gamma), 0)
    # the flat dst (the fill's own coverage, no texture over it)
    add("flat_dst", 147, 380, editor_pixel(knobs, frame, 147, 380), 0)

    # EVERY texel center that the oracle span actually samples (the grid
    # self-selects: probe_screen inverts the uv chain, covered() drops the
    # texels the 8-over-7 / 16-over-15 stretch never lands on)
    # v45: the three #addalpha draws join the grid wholesale
    for di, tag in ((1, "qA"), (2, "qB"), (3, "badge"), (4, "qF"),
                    (5, "atA"), (6, "atS"), (7, "atP")):
        spr = DRAWS[di][0]
        n = 8 if spr == 1 else 16
        for col in range(n):
            for row in range(n):
                sx, sy = probe_screen(di, frame, col, row)
                if not covered(di, frame, sx, sy):
                    continue
                add(f"{tag}_t{col}x{row}", sx, sy, editor_pixel(knobs, frame, sx, sy))

    # v45: the NAMED additive class probes (the v44 label doctrine — the
    # presence assert pins these; the negtests count their fires). Same
    # image coords as the T cart's AT_CLASSES, placement self-verified.
    ADA_CLASSES = [
        ("ada_opq", 7, 2, 2, "pure7"),
        ("ada_hull", 7, 8, 5, "pure7"),
        ("ada_stripe", 7, 8, 10, "pure7"),
        ("ada_ghost", 7, 2, 8, "pure7"),
        ("ada_void", 7, 13, 13, "pure7"),
        ("ada_opq_edge", 7, 4, 2, "pure7"),
        ("ada_stripe_top_edge", 7, 8, 9, "pure7"),
        ("ada_stripe_bot_edge", 7, 8, 11, "pure7"),
        ("ada_ghost_edge", 7, 4, 8, "pure7"),
        ("ada_void_edge", 7, 11, 13, "pure7"),
        ("ada_noise", 7, 14, 3, "pure7"),
        ("ada_opq_pure", 5, 2, 2, "pure5"),
        ("ada_hull_top", 5, 8, 2, "pure5"),
        ("ada_ghost_pure", 5, 2, 8, "pure5"),
        ("ada_stack_hull", 6, 6, 5, "stack"),
        ("ada_stack_stripe", 6, 6, 10, "stack"),
        ("ada_stack_opq", 6, 1, 1, "stack"),
        ("ada_stack_ghost", 6, 2, 8, "stack"),
        ("ada_void2", 6, 14, 14, "only6"),
        ("ada_noise2", 6, 13, 1, "only6"),
    ]
    for label, di, col, row, kind in ADA_CLASSES:
        sx, sy = probe_screen(di, frame, col, row)
        if kind == "pure7" and (covered(5, frame, sx, sy) or covered(6, frame, sx, sy)):
            raise SystemExit(f"v45 probe {label} drifted into a stack span")
        if kind == "pure5" and covered(6, frame, sx, sy):
            raise SystemExit(f"v45 probe {label} drifted into the stack span")
        if kind == "stack" and not (covered(5, frame, sx, sy) and covered(6, frame, sx, sy)):
            raise SystemExit(f"v45 probe {label} left the stack overlap")
        if kind == "only6" and (covered(5, frame, sx, sy) or not covered(6, frame, sx, sy)):
            raise SystemExit(f"v45 probe {label} must sit inside 6 outside 5")
        if star_covered(frame, sx, sy):
            raise SystemExit(f"v45 probe {label} star-covered — relocate the class coord")
        add(label, sx, sy, editor_pixel(knobs, frame, sx, sy))
    return P


def load_raw(path):
    b = open(path, "rb").read()
    assert len(b) >= 512 * 512 * 4, f"raw short: {len(b)}"
    return b


def validate_probes(rawpath, frame, knobs=0):
    raw = load_raw(rawpath)
    ps = probes_for(knobs, frame)
    bad = 0
    for p in ps:
        o = (p["y"] * 512 + p["x"]) * 4
        got = (raw[o], raw[o + 1], raw[o + 2])
        d = max(abs(g - w) for g, w in zip(got, p["rgba"]))
        if d > p["tol"]:
            bad += 1
            if bad <= 24:
                print(f"  {p['label']:>14} ({p['x']},{p['y']}) got={got} want={tuple(p['rgba'])} d={d} FAIL")
    print(f"{'VALIDATE PASS' if bad == 0 else 'VALIDATE FAIL'}: {len(ps) - bad}/{len(ps)} probes")
    return bad


def _tex_spans(frame):
    return [oracle_span(d[1], d[2], d[4]) for d in DRAWS if d[0] != 0]


def validate_cpu(rawpath, frame, knobs=0):
    rep = expected_frame(knobs, frame)
    raw = load_raw(rawpath)
    spans = _tex_spans(frame)
    bad = worst = 0
    n = 0
    for y in range(512):
        for x in range(512):
            if any(x0 < x + 0.5 < x1 and y0 < y + 0.5 < y1 for (x0, y0, x1, y1) in spans):
                continue
            gi = (y * 512 + x) * 4
            d = max(abs(rep[gi + k] - raw[gi + k]) for k in range(3))
            n += 1
            if d > 1:
                bad += 1
                if d > worst:
                    worst = d
    print(f"CPU-ANCHOR {'PASS' if bad == 0 else 'FAIL'}: {n} flat pixels, {bad} beyond 1 LSB (worst {worst})")
    return bad


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--validate":
        frame = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        knobs = int(sys.argv[4]) if len(sys.argv) > 4 else 0
        sys.exit(1 if validate_probes(sys.argv[2], frame, knobs) else 0)
    if len(sys.argv) > 1 and sys.argv[1] == "--validate-cpu":
        frame = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        knobs = int(sys.argv[4]) if len(sys.argv) > 4 else 0
        sys.exit(1 if validate_cpu(sys.argv[2], frame, knobs) else 0)
    if len(sys.argv) > 1 and sys.argv[1] == "--emit":
        outdir = sys.argv[2]
        os.makedirs(outdir, exist_ok=True)
        out = {"boundaries": []}
        # v41: the additive arm's full knob matrix — {gamma, legacy} x
        # {dither, no-dither}; frame 1 (the static cart)
        CONFIGS = (("Add_f1", 0), ("AddG_f1", 16), ("AddGD_f1", 20), ("AddD_f1", 4))
        for cfg, knobs in CONFIGS:
            out[cfg] = probes_for(knobs, 1)
            raw = expected_frame(knobs, 1)
            open(os.path.join(outdir, f"{cfg}.derived.raw"), "wb").write(bytes(raw))
            print(f"# {cfg}: {len(out[cfg])} probes + derived.raw ({len(raw)} B)", file=sys.stderr)
        json.dump(out, sys.stdout, indent=1)
        sys.exit(0)
    out = {
        "boundaries": [],
        "Add_f1": probes_for(0, 1),
        "AddG_f1": probes_for(16, 1),
        "AddGD_f1": probes_for(20, 1),
        "AddD_f1": probes_for(4, 1),
    }
    json.dump(out, sys.stdout, indent=1)
    n = sum(len(v) for k, v in out.items() if k != "boundaries")
    print(f"\n# {n} probes (pack: {PW}x{PH} page, rects {RECTS})", file=sys.stderr)

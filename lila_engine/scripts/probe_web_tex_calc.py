#!/usr/bin/env python3
"""probe_web_tex_calc.py — the v37 web-gate derivation instrument (textured
sprites in the browser editor).

v45 (the ATLAS-TEXEL-ALPHA class): the fixture grows THREE #alphatex
draws — the standalone at (400,96) white tint, the mid-over-mid STACK
at (404,100) tint 0x80808080, and the PURE instance at (204,64). Every
earlier atlas texel shipped from a PPM (a pinned 255), so the textured
coverage was ALWAYS tint-derived; alphatex.qoi's texels carry their own
alpha byte (hull 140 -> cov 139, stripe 96 -> 95, GHOST/VOID 0 -> the
putPx no-op, OPQ 255 -> the 254 control), and the STACK forces the
model's honest two-phase composition: the v37-40 draws are pairwise
disjoint (per-draw interleaving was provably order-equivalent), but the
STACK overlaps its partner, so editor_pixel now paints the browser's
TRUE order — every under-fill in stream order, then every textured
instance in draw order (the probe_web_add_calc.py doctrine). The
old labels' coords+values are byte-stable through the restructure (the
disjoint equivalence, proven by the pre-edit emit diff). The 15/16 uv
stretch puts the standalone's stripe/void rows inside the stack span,
so the PURE instance carries their single-blend legs; the class probes
self-verify their placement (purity/stack/star asserts below — a span
drift or a star collision fails loud, never wrong).

Replicates the exact pixel chain for demo/web_probe_tex.lila so every gate
probe AND the full-frame reference are derived from first principles:

  * THE ORACLE GEOMETRY: the engine's stream quad spans minx..maxx where
    the edge offsets ride cosA(0)=255 (the Q15 LUT's 32767>>7 — NOT 256):
    an 8-texel sprite renders 7px wide [96..103]. THE WGPU HOST renders
    the same sprite 8px wide (its analytic cos(0)*256 = 256) — the two GPU
    tiers sample DIFFERENT texels mid-quad (the 8-texels-over-7px uv
    stretch vs the host's 1:1). That is the §9.1 content-equality doctrine
    mapped precisely: the browser editor renders the ENGINE'S OWN bytes
    (lila_drawlist_expand), so the reference must be the ORACLE semantics
    — this instrument's full-frame python replica — not the wgpu host's
    raster. The wgpu dump stays as the dev-side anchor on the tier-safe
    interior (the left/top columns where both tiers land in the same
    texel) and its --determinism proves the cart on the GPU tier.
  * THE UV CHAIN (per vertex, the build_gpu rewrite): u16 = round((rect.x +
    fx*rect.w)/pw*65535) — Rust f64::round = half AWAY from zero (54612.5
    -> 54613; python round() is banker's — do not "simplify"); the
    fragment interpolates the QUANTIZED u16s in f32 across the ORACLE's
    screen span; NEAREST = floor(uv*dim). The texel comes from the
    FORGEPACK's actual ATL1 page (what ships is ground truth).
  * THE COMPOSITE (v40 — the textured pass JOINS the walk): the stream
    pass paints checker + additive starfield + each sprite's flat fill
    (mod_color, a=254, the CPU putPx /256 form); the textured instance
    then replaces the fill through the ENGINE'S OWN putPx legacy algebra
    — convex (c*a + d*na + 128)>>8 with a = chan_mul(texel.a, mod.a) —
    the same u32 form the flat tris walk (v39's GL_FS_TRI_L, the modulated
    texel riding as the source byte). Before v40 the browser used GL's
    fixed-function /255 source-over (the documented 2-LSB band); v40
    closes it: every in-mask probe demands tol 0 and the under-fill is
    modeled (the stream's flat quad under each texture — the instances
    are pairwise disjoint, so the replica's per-draw interleaving is
    order-equivalent to the browser's after-the-stream composition).
  * v43 (dusk/vignette over the textured composite): the two POST-side
    knob bits join the threaded set. sky_dusk (bit 1) swaps the clear for
    the baked Q8.8 dusk ramp (sky_q88 — the comptime SKY_ROW replica,
    BAYER_SKY at the quantization site under dither); vignette (bit 3) is
    the FRAMEBUFFER-ONLY post pass AFTER every draw: f = 256 -
    ((r2*90)>>17), out = (v*f)>>8 per RGB channel — applied ONCE to the
    FINAL composite (base + under-fills + textured spans), never inside
    the blend chain. The runner's --sky/--dither/--vignette/--gamma frames
    anchor the flat world per knob state BEFORE the browser (the
    dump-before-derive doctrine), and the full-frame derived replica
    carries the vig — the browser's post shader reads the composite fb
    and multiplies, so the whole frame must match byte-for-byte.
  * v41 (the knob states over the textured composite): knobs thread ALL
    the way through — gamma (bit 4) puts the SAME source byte (the
    modulated texel — chan_mul stays in sRGB byte space, the engine's
    fs_tex semantics) through the ENGINE'S gamma putPx branches
    (probe_web_calc.put_px with gamma=True: convex linear-light
    L2S[lutIdx((S2L[c]*a + S2L[d]*na + 128)>>8 + dth)], additive
    L2S[lutIdx(S2L[d] + (S2L[c]*a>>8) + dth)] — the dither joins the
    LINEAR index INSIDE lutIdx, no round/trunc split under gamma);
    dither (bit 2) feeds the same put_px dth sites on BOTH arms. The
    under-fills and the starfield ride their own put_px calls with the
    same flags (the stream pass models the knob, and the CPU anchor
    proves the flat world under every knob state BEFORE the browser).

Emits (into web/gate/):
  expectations.json   { T_f1, T_f4, TG_f1, TG_f4, TGD_f1, TD_f1,
                        T_C_f1, T_F_f1, boundaries }
    (knobs 0/0/16/16/20/4 + 14/30 — the v41 knob states and the v43
    dusk/vignette composition states over the textured pass)
  <cfg>.derived.raw   the full-frame 512x512 RGBA replica per config

Validate modes (the dev-side empirical anchors):
  --validate <raw> <frame> [knobs]    probes vs a dump (wgpu: tier-safe set)
  --validate-cpu <raw> <frame> [knobs] the replica vs the CPU raster OUTSIDE
                                    the textured spans (the flat-world
                                    anchor: |d| <= 1 everywhere; knobs must
                                    match the runner flags that made the dump)
  --validate-tex <raw> <frame>      the replica vs the wgpu dump on the
                                    tier-safe columns (left/top of each quad;
                                    knobs=0 — the wgpu host pins defaults)
"""
import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_web_calc import (base_bg, checker, chan_mul, mod_color, put_px,
                            sky_pixel, starfield, vig_factor)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACK = os.environ.get("WEBTEX_PACK", "/tmp/webtex/game.forgepack")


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


def chan(c, m):
    return chan_mul(c, m)


# ---------------- the fixture (mirrors demo/web_probe_tex.lila) ----------------
# sprite ids are declaration order: #flat=0, #quad=1, #badge=2, #alphatex=3.
# Local polys: quad -4..4 (8 texels), badge/alphatex -8..8 (16 texels). At
# rot 0 the stream edge offsets ride cosA(0)=255: offset_q = 255*px, screen
# = (cx*256 + 255*px)>>8.
QUAD_BBOX = (-3, -3, 7, 7)
BADGE_BBOX = (-7, -7, 15, 15)
QFILL = BFILL = 0x777777
FFILL = 0x22AA44

DRAWS = [  # (spr, cx(frame), cy, tint, bbox, fill) — the cart's draw() order
    (0, lambda f: 80, 60, 0xFFFFFFFF, (-4, -4, 8, 8), FFILL),          # flat
    (1, lambda f: 100, 120, 0xFFFFFFFF, QUAD_BBOX, QFILL),             # quadA
    (2, lambda f: 302, 142, 0xFF8040FF, BADGE_BBOX, BFILL),            # badgeB
    (1, lambda f: 112 + 4 * f, 300, 0xFFFFFFFF, QUAD_BBOX, QFILL),     # quadM
    (2, lambda f: 383, 403, 0xFFFFFFFF, BADGE_BBOX, BFILL),            # badgeC
    # v45: #alphatex (sprite 3, 16x16 alphatex.qoi through the ATLAS
    # decide — the badge bbox). atA = the standalone (white tint);
    # atS = the STACK partner (tint 0x80808080 — hull a=70 over hull
    # a=139 over the double-modulated under-fills); atP = the PURE
    # instance (every texel class unstacked — the 15/16 stretch parks
    # the standalone's stripe/void rows inside the stack span, so the
    # third instance carries their single-blend legs).
    (3, lambda f: 400, 96, 0xFFFFFFFF, BADGE_BBOX, QFILL),             # atA
    (3, lambda f: 404, 100, 0x80808080, BADGE_BBOX, QFILL),            # atS
    (3, lambda f: 204, 64, 0xFFFFFFFF, BADGE_BBOX, QFILL),             # atP
]


def oracle_span(cx, cy, bbox):
    """The stream quad's screen vert extremes (the cosA(0)=255 algebra)."""
    bx0, by0, bw, bh = bbox
    x0 = (cx * 256 + 255 * bx0) >> 8
    x1 = (cx * 256 + 255 * (bx0 + bw)) >> 8
    y0 = (cy * 256 + 255 * by0) >> 8
    y1 = (cy * 256 + 255 * (by0 + bh)) >> 8
    return x0, y0, x1, y1  # the RIGHT/BOTTOM edges truncate (255 < 256)


def _u16(base, size, fx, dim):
    return int((base + fx * size) / dim * 65535 + 0.5)


def texel_at(draw_idx, frame, sx, sy):
    """The page texel that screen pixel (sx, sy) samples in the EDITOR: the
    fragment at the pixel CENTER interpolates the QUANTIZED vertex u16s
    across the ORACLE's screen span, then NEAREST = floor(uv*dim)."""
    spr, cxf, cy, tint, bbox, fill = DRAWS[draw_idx]
    cx, cy = cxf(frame), cy
    bx0, by0, bw, bh = bbox
    rx, ry, rw, rh = RECTS[spr]
    x0, y0, x1, y1 = oracle_span(cx, cy, bbox)
    u0 = _u16(rx, rw, 0.0, PW)
    u1 = _u16(rx, rw, 1.0, PW)
    v0 = _u16(ry, rh, 0.0, PH)
    v1 = _u16(ry, rh, 1.0, PH)
    tx = (sx + 0.5 - x0) / (x1 - x0)
    ty = (sy + 0.5 - y0) / (y1 - y0)
    ua = u0 + tx * (u1 - u0)
    va = v0 + ty * (v1 - v0)
    px = min(PW - 1, int(ua * PW / 65535))
    py = min(PH - 1, int(va * PH / 65535))
    return page_texel(px, py)


def covered(draw_idx, frame, sx, sy):
    """The pixel-center coverage rule on the oracle span: minx < sx+0.5 <
    maxx (the GPU/CPU fill rules agree here for integer verts)."""
    spr, cxf, cy, tint, bbox, fill = DRAWS[draw_idx]
    x0, y0, x1, y1 = oracle_span(cxf(frame), cy, bbox)
    return x0 < sx + 0.5 < x1 and y0 < sy + 0.5 < y1


WGPU_CLEAR = (10, 14, 24)


def modulated_src(draw_idx, frame, sx, sy):
    """texel * tint per channel (the texture REPLACES the flat fill)."""
    spr, cxf, cy, tint, bbox, fill = DRAWS[draw_idx]
    t = texel_at(draw_idx, frame, sx, sy)
    mr, mg, mb, ma = (tint >> 24) & 0xFF, (tint >> 16) & 0xFF, (tint >> 8) & 0xFF, tint & 0xFF
    src = (chan(t[0], mr), chan(t[1], mg), chan(t[2], mb))
    return src, chan(t[3], ma)


def editor_pixel(knobs, frame, sx, sy):
    """The browser's TRUE composition (v45 — the honest two-phase model):
    the stream pass paints checker + stars + EVERY under-fill in draw
    order, then the textured instances replace their fills in draw
    order (the after-the-stream walk). The v37-40 draws are pairwise
disjoint, where per-draw interleaving is provably order-equivalent —
    the v45 STACK overlaps its partner, so the model must be this one.
    v41: the knobs thread through every put_px — gamma rides the engine's
    linear-light branches, dither the per-pixel Bayer site (both arms)."""
    gamma = bool(knobs & 16)
    dither = bool(knobs & 4)
    px = scene_bg(knobs, frame, sx, sy)
    for di, (spr, cxf, cy, tint, bbox, fill) in enumerate(DRAWS):
        if not covered(di, frame, sx, sy):
            continue
        rgba = mod_color(fill << 8 | 0xFF, tint)
        px = put_px(px, rgba, False, dither, sx, sy, gamma)
    for di, (spr, cxf, cy, tint, bbox, fill) in enumerate(DRAWS):
        if spr == 0 or not covered(di, frame, sx, sy):
            continue
        src, a = modulated_src(di, frame, sx, sy)
        # v40/v41/v45: the walk's putPx — the modulated texel is the
        # source byte, the modulated alpha the coverage; the knob
        # selects the engine's legacy 8-bit vs gamma linear-light arm
        px = put_px(px, (src[0] << 24) | (src[1] << 16) | (src[2] << 8) | a,
                    False, dither, sx, sy, gamma)
    return px


def scene_bg(knobs, frame, sx, sy):
    # the starfield's drift reads ADDR_FRAME at RENDER time = frame-1 (the
    # counter increments after the draw pass); the checker is f-free
    return base_bg(knobs, frame - 1, sx, sy)


# ---------------- the full-frame replica ----------------

def post_vig(knobs, rgb, x, y):
    """v43: the v16 postProcess() — the fb-only radial multiply, applied
    ONCE to the final composite (after every draw). f = 256 - ((r2*90)>>17)
    with dx=x-256, dy=y-256 on the CPU row; per channel out=(v*f)>>8."""
    if not (knobs & 8):
        return rgb
    f = vig_factor(x, y)
    return tuple((c * f) >> 8 for c in rgb)


def expected_frame(knobs, frame):
    """512*512*4 RGBA, CPU row order (row 0 = the TOP row — the reference
    convention the gate's diff indexes: ri = (y*512+x)*4). v43: the vig
    post pass rides the final composite byte."""
    out = bytearray(512 * 512 * 4)
    for y in range(512):
        for x in range(512):
            r, g, b = post_vig(knobs, editor_pixel(knobs, frame, x, y), x, y)
            gi = (y * 512 + x) * 4
            out[gi] = r
            out[gi + 1] = g
            out[gi + 2] = b
            out[gi + 3] = 255
    return out


# ---------------- probe points (oracle-coverage interiors) ----------------
# Chosen so the pixel CENTER maps into a distinct texel COLUMN/ROW of the
# oracle's stretched uv (avoiding exact texel boundaries where the f32 tie
# could flip): quad t=(sx+0.5-x0)/7 -> cols {1,2,5,6}; badge /15 -> {2,6,10,13}.
QUAD_PTS = [(2, 2), (4, 2), (2, 4), (7, 7)]        # (col, row) in image space
BADGE_PTS = [(2, 2), (5, 2), (10, 10), (13, 13)]   # diag white / green / gold / red


def probe_screen(di, frame, col, row):
    """The screen pixel whose oracle uv lands in image texel (col, row)."""
    spr, cxf, cy, tint, bbox, fill = DRAWS[di]
    cx, cy = cxf(frame), cy
    bx0, by0, bw, bh = bbox
    x0, y0, x1, y1 = oracle_span(cx, cy, bbox)
    # invert the uv chain: ua = u0 + tx*(u1-u0); texel col c spans
    # [c/dim, (c+1)/dim) of the normalized range — aim at the CENTER
    rx, ry, rw, rh = RECTS[spr]
    u0, u1 = _u16(rx, rw, 0.0, PW), _u16(rx, rw, 1.0, PW)
    v0, v1 = _u16(ry, rh, 0.0, PH), _u16(ry, rh, 1.0, PH)
    ua_target = (rx + (col + 0.5) * rw / (RECTS[spr][2] and (rw / rw) or 1)) # unused; see below
    # direct: the oracle uv at t is linear from u0 to u1; the image column
    # c covers u16 values [u(c), u(c+1)) where u(c) maps rect.x+c..: solve
    # t from the PAGE position p = rect.x + col + 0.5:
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
    vig = bool(knobs & 8)
    dusk = bool(knobs & 2)
    P = []

    def add(label, sx, sy, rgb, tol=0):
        if star_covered(frame, sx, sy):
            return
        if vig:   # v43: the post pass multiplies the final composite byte
            f = vig_factor(sx, sy)
            rgb = tuple((c * f) >> 8 for c in rgb)
        P.append(dict(label=label, x=sx, y=sy, rgba=list(rgb), tol=tol, frame=frame))

    flat_mod = mod_color(0x22AA44FF, 0xFFFFFFFF)
    add("flat_interior", 77, 57,
        put_px(base_bg(knobs, frame - 1, 77, 57), flat_mod, False, dither, 77, 57, gamma), 0)
    # the background control: the checker class, or the dusk ramp class
    # under the sky knob (the same positions the flat cart's C/F legs pin)
    if dusk:
        add("sky_row_30", 30, 30, sky_pixel(30, 30, dither), 0)
    else:
        add("checker_bright", 30, 30, checker(30, 30), 0)
    stars = starfield(frame - 1)
    s0 = stars[0]
    if dusk:
        add("star_over_sky", s0[0], s0[1],
            put_px(sky_pixel(s0[0], s0[1], dither), s0[3], True,
                   dither, s0[0], s0[1], gamma), 0)
    else:
        add("star_add", s0[0], s0[1],
            put_px(checker(s0[0], s0[1]), s0[3], True, dither, s0[0], s0[1], gamma), 0)

    for di, tag in ((1, "quadA"), (2, "badgeB"), (3, "quadM"), (4, "badgeC")):
        pts = QUAD_PTS if DRAWS[di][0] == 1 else BADGE_PTS
        for (col, row) in pts:
            sx, sy = probe_screen(di, frame, col, row)
            rgb = editor_pixel(knobs, frame, sx, sy)
            add(f"{tag}_c{col}r{row}", sx, sy, rgb)

    # v45: the ATLAS-TEXEL-ALPHA classes. (label, draw, image col, row,
    # placement kind) — probe_screen lands the pixel whose CENTER samples
    # that image texel; the placement ASSERTS itself so a span drift or a
    # star collision fails loud. atp_* = the PURE instance (draw 7): every
    # class's single convex blend, white tint. at_* = the standalone's
    # stack-free region (cols 0..3 = OPQ/GHOST; rows 2..3 = the hull top).
    # at_stack_* = the STACK (draw 6 over draw 5): the deep dst-read chains
    # at tint 0x80808080 (hull 70 over hull 139; stripe 48 over inst-1's
    # opaque noise; opq 127 tint-derived over inst-1's hull; GHOST the
    # convex no-op over live content). at_*2 = draw-6-only texels (outside
    # inst 1: the fill2-only VOID chain + the tinted-noise arm).
    AT_CLASSES = [
        ("atp_opq", 7, 2, 2, "pure7"),
        ("atp_hull", 7, 8, 5, "pure7"),
        ("atp_stripe", 7, 8, 10, "pure7"),
        ("atp_ghost", 7, 2, 8, "pure7"),
        ("atp_void", 7, 13, 13, "pure7"),
        ("atp_opq_edge", 7, 4, 2, "pure7"),
        ("atp_stripe_top_edge", 7, 8, 9, "pure7"),
        ("atp_stripe_bot_edge", 7, 8, 11, "pure7"),
        ("atp_ghost_edge", 7, 4, 8, "pure7"),
        ("atp_void_edge", 7, 11, 13, "pure7"),
        ("atp_noise", 7, 14, 3, "pure7"),
        ("at_opq", 5, 2, 2, "pure5"),
        ("at_hull_top", 5, 8, 2, "pure5"),
        ("at_hull_top_b", 5, 10, 2, "pure5"),
        ("at_ghost", 5, 2, 8, "pure5"),
        ("at_stack_hull", 6, 6, 5, "stack"),
        ("at_stack_stripe", 6, 6, 10, "stack"),
        ("at_stack_opq", 6, 1, 1, "stack"),
        ("at_stack_ghost", 6, 2, 8, "stack"),
        ("at_void2", 6, 14, 14, "only6"),
        ("at_noise2", 6, 13, 1, "only6"),
    ]
    for label, di, col, row, kind in AT_CLASSES:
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
        rgb = editor_pixel(knobs, frame, sx, sy)
        add(label, sx, sy, rgb, 0)

    if frame >= 4:
        # the vacated discriminator: the moving quad's f1 spot at f4
        add("quadM_vacated_f1", 114, 298, scene_bg(knobs, frame, 114, 298), 0)
        add("quadM_vacated_f1b", 117, 301, scene_bg(knobs, frame, 117, 301), 0)
    return P


# ---------------- the v43 composition states over the textured pass -------------
# T_C_f1 (knobs=14): dusk sky + ordered dither + vignette — the C state of
# the flat cart's letter scheme, now over the ATLAS-TEXTURED composite.
# T_F_f1 (knobs=30): the FULL composition — dusk + dither + vignette +
# gamma — the strongest state the engine's knob vocabulary can express.
# Both single-reference (the wgpu host pins default knobs — the Add
# doctrine); the CPU flat anchor under the SAME knobs carries the base.


# ---------------- validation modes ----------------

def load_raw(path):
    b = open(path, "rb").read()
    assert len(b) >= 512 * 512 * 4, f"raw short: {len(b)}"
    return b


def _cmp(label, got, want, tol):
    d = max(abs(g - w) for g, w in zip(got, want))
    return d, d <= tol


def validate_probes(rawpath, frame, knobs=0, tier_safe=False):
    """Probes vs a dump. tier_safe=False: the full editor-semantic set (the
    editor's own readback). tier_safe=True: only the probes whose oracle
    texel agrees with the wgpu host's analytic-geometry sampling (the left
    columns where the 8/7 stretch has not diverged yet)."""
    raw = load_raw(rawpath)
    ps = probes_for(knobs, frame)
    if tier_safe:
        keep = []
        for p in ps:
            ok = False
            for di, (spr, cxf, cy, tint, bbox, fill) in enumerate(DRAWS):
                if spr == 0:
                    continue
                x0, y0, x1, y1 = oracle_span(cxf(frame), cy, bbox)
                if x0 <= p["x"] < x0 + 3 and y0 <= p["y"] < y1:  # left 3 columns
                    ok = True
            if ok or p["label"] in ("flat_interior", "checker_bright", "star_add"):
                keep.append(p)
        ps = keep
    bad = 0
    for p in ps:
        o = (p["y"] * 512 + p["x"]) * 4
        got = (raw[o], raw[o + 1], raw[o + 2])
        d, okk = _cmp(p["label"], got, p["rgba"], p["tol"])
        if not okk:
            bad += 1
            print(f"  {p['label']:>18} ({p['x']},{p['y']}) got={got} want={tuple(p['rgba'])} d={d} FAIL")
    print(f"{'VALIDATE PASS' if bad == 0 else 'VALIDATE FAIL'}: {len(ps) - bad}/{len(ps)} probes")
    return bad


def _tex_spans(frame):
    spans = []
    for di, (spr, cxf, cy, tint, bbox, fill) in enumerate(DRAWS):
        if spr == 0:
            continue
        x0, y0, x1, y1 = oracle_span(cxf(frame), cy, bbox)
        spans.append((x0, y0, x1, y1))
    return spans


def validate_cpu(rawpath, frame, knobs=0):
    """The replica vs the CPU raster OUTSIDE the textured spans — the flat
    world must agree within 1 LSB (the /255-vs-/256 + edge classes). v41:
    knobs must match the runner flags that produced the dump — the anchor
    proves the flat world under EVERY knob state before the browser runs."""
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
            ri = (y * 512 + x) * 4
            d = max(abs(rep[gi + k] - raw[ri + k]) for k in range(3))
            n += 1
            if d > 1:
                bad += 1
                if d > worst:
                    worst = d
    print(f"CPU-ANCHOR {'PASS' if bad == 0 else 'FAIL'}: {n} flat pixels, {bad} beyond 1 LSB (worst {worst})")
    return bad


def validate_tex(rawpath, frame):
    """The replica vs the wgpu dump on the TIER-SAFE region: the TOP-LEFT
    3x3 texels of each quad — both the column AND the row uv stretch
    (8 texels over the 7px oracle span) diverge from the host's 1:1 past
    the third texel, so the tiers sample different texels mid-quad (the
    documented §9.1 boundary, now mapped). Plus the composite dst
    difference: the host composites over ITS clear vs the replica's
    fill+background — a_out is always 254 (chan_mul(255,255)), so the
    dst leak is |dst - clear|/255 <= 1 per channel. Total band 2.
    v45: the band's OWN assumption now selects the spans — a span whose
    anchor texels modulate to anything but 254 (the STACK's tint
    0x80808080 corners ride a=127) has a dst-leak band ~|dst-clear|/2,
    far beyond 2: the anchor would be noise, not discrimination, so the
    walk skips it (the stack's proof rides the derived replica + the
    browser bit-exact legs — the knob'd-leg doctrine: the wgpu host
    pins default knobs, the CPU flat anchor carries the flat world)."""
    rep = expected_frame(0, frame)
    raw = load_raw(rawpath)
    spans = _tex_spans(frame)
    bad = worst = 0
    n = 0
    skipped = []
    for di, (spr, cxf, cy, tint, bbox, fill) in enumerate(DRAWS):
        if spr == 0:
            continue
        x0, y0, x1, y1 = oracle_span(cxf(frame), cy, bbox)
        # v45: the anchor-band admission rule — every one of the 3x3
        # anchor texels must modulate to the a=254 leak class
        corner_ok = True
        for y in range(y0, y0 + 3):
            for x in range(x0, x0 + 3):
                if not covered(di, frame, x, y):
                    continue
                _, a = modulated_src(di, frame, x, y)
                if a != 254:
                    corner_ok = False
        if not corner_ok:
            skipped.append(di)
            continue
        for y in range(max(0, y0), min(y0 + 3, 512)):
            for x in range(max(0, x0), min(x0 + 3, 512)):
                gi = (y * 512 + x) * 4
                ri = (y * 512 + x) * 4
                d = max(abs(rep[gi + k] - raw[ri + k]) for k in range(3))
                n += 1
                if d > 2:
                    bad += 1
                    if d > worst:
                        worst = d
    if skipped:
        print(f"  (v45: anchor-band rule skipped draw(s) {skipped} — mid-alpha "
              "corners: the dst-leak band exceeds 2 by the anchor's own math)")
    print(f"WGPU-ANCHOR {'PASS' if bad == 0 else 'FAIL'}: {n} tier-safe texels, {bad} beyond 2 (worst {worst})")
    return bad


# ---------------- emit ----------------

if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--validate":
        frame = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        knobs = int(sys.argv[4]) if len(sys.argv) > 4 else 0
        sys.exit(1 if validate_probes(sys.argv[2], frame, knobs, False) else 0)
    if len(sys.argv) > 1 and sys.argv[1] == "--validate-tex":
        frame = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        sys.exit(1 if validate_tex(sys.argv[2], frame) else 0)
    if len(sys.argv) > 1 and sys.argv[1] == "--validate-cpu":
        frame = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        knobs = int(sys.argv[4]) if len(sys.argv) > 4 else 0
        sys.exit(1 if validate_cpu(sys.argv[2], frame, knobs) else 0)
    if len(sys.argv) > 1 and sys.argv[1] == "--emit":
        outdir = sys.argv[2]
        os.makedirs(outdir, exist_ok=True)
        out = {"boundaries": []}
        # v41: the knob states over the textured composite — the full
        # {legacy, gamma} x {dither, no-dither} matrix on the convex arm,
        # both motion frames under gamma (the T fixture's token bit is 0).
        # v43: the dusk/vignette composition states over the same pass.
        CONFIGS = (("T_f1", 0, 1), ("T_f4", 0, 4),
                   ("TG_f1", 16, 1), ("TG_f4", 16, 4),
                   ("TGD_f1", 20, 1), ("TD_f1", 4, 1),
                   ("T_C_f1", 14, 1), ("T_F_f1", 30, 1))
        for cfg, knobs, frame in CONFIGS:
            out[cfg] = probes_for(knobs, frame)
            raw = expected_frame(knobs, frame)
            open(os.path.join(outdir, f"{cfg}.derived.raw"), "wb").write(bytes(raw))
            print(f"# {cfg}: {len(out[cfg])} probes + derived.raw ({len(raw)} B)", file=sys.stderr)
        json.dump(out, sys.stdout, indent=1)
        sys.exit(0)
    out = {
        "boundaries": [],
        "T_f1": probes_for(0, 1),
        "T_f4": probes_for(0, 4),
        "TG_f1": probes_for(16, 1),
        "TG_f4": probes_for(16, 4),
        "TGD_f1": probes_for(20, 1),
        "TD_f1": probes_for(4, 1),
        "T_C_f1": probes_for(14, 1),
        "T_F_f1": probes_for(30, 1),
    }
    json.dump(out, sys.stdout, indent=1)
    n = sum(len(v) for k, v in out.items() if k != "boundaries")
    print(f"\n# {n} probes across 8 configs (pack: {PW}x{PH} page, rects {RECTS})", file=sys.stderr)

#!/usr/bin/env python3
"""probe_web_pgx_calc.py — v42: the derivation instrument for the PGX cart
(demo/web_probe_pgx.lila — the PGX_f1 gate leg). The texture-as-geometry
path in the BROWSER: PGX sprites never install an atlas rect; the host
builds rect quads from the PGX1 payload, maps them onto the declared
poly's local bbox, and REPLACES the draw through the post-stream
instance walk. Mirrors probe_web_add_calc.py with three new models:

  * THE PGX QUAD GEOMETRY — the PGXS rows resolve to PGX1 sections
    (u16 w,h,pal_len, RGBA32*pal, u16 n, then 9B rects). Each rect maps
    onto the declared bbox with the wgpu host's exact formula:
    mapx(v) = bx0 + round(v / iw * bw) where round is HALF AWAY FROM
    ZERO (rust f64::round) — NOT Python's banker round, NOT JS
    Math.round (the half-scale sprite's negative-side odd columns
    discriminate the three: rust keeps a 1-px band, Math.round
    collapses it to zero width).
  * THE Q24.8 INSTANCE TRANSFORM — the expansion oracle's own algebra
    (drawlist.expandInstance), replicated exactly so the browser can
    own it host-side: SIN_LUT (comptime: int(sin(i*(360/4096)*pi/180)*
    32767), trunc toward zero), sinA = LUT[ang&0xFFF]>>7, cosA =
    LUT[(ang+1024)&0xFFF]>>7, mul256(a,b) = (a*b)>>8 in i64, then
    rx = m256(co,px*256) - m256(s,py*256); ry = m256(s,px*256) +
    m256(co,py*256); rx = m256(rx,scale); ry = m256(ry,scale);
    sx = (bx + rx)>>8. The instance's bx/by carry the camera+shake
    bake; this cart pins camera 0 (world==screen), so bx = cx*256.
  * THE BATCH-TOKEN ADDITIVE — the PGX run's add bit is the SPRITE's
    first declared vert tok (the batch token, drawlist.zig:204), NOT
    the quads' own tok=0: a sprite declared add:true renders its PGX
    quads through the additive putPx arm.
  * v43 (dusk/vignette over the PGX composite): the POST-side knob bits.
    sky_dusk (bit 1) swaps the clear for the baked Q8.8 dusk ramp
    (sky_q88/BAYER_SKY under dither); vignette (bit 3) multiplies the
    FINAL composite ONCE — f = 256 - ((r2*90)>>17), out = (v*f)>>8 per
    channel — after every under-fill and instance, exactly where the
    engine's postProcess() sits and the browser's post shader reads
    the composite fb. The half-scale sprite's bg-side columns and every
    span interior carry the vig through the derived replica; the CPU
    anchor under the same knobs carries the flat world.
  * v44 (the PALETTE-ALPHA class — QOI is the door): the alpha payload
    bytes through the whole quads chain, never before fed by the PPM
    fixtures (all-opaque palettes). alpha.qoi ships FIVE palette
    entries: mid-alpha hull (a=140 -> coverage chan_mul(140,255)=139)
    + stripe (a=96 -> 95) + one opaque block + GHOST [R,G,B,0] (rects
    SHIP; putPx no-ops them — and under gamma+dither the ADDITIVE arm
    is NOT a no-op: L2S[lutIdx(S2L[d]+dth)], the DST dithers through
    the LUT round-trip) + VOID [0,0,0,0] (try_cover ships ZERO rects —
    nothing ever covers those pixels). Draws 8..11: #alpha standalone
    (tint FF), the mid-over-mid STACK (tint 0x80808080 — hull a=70
    over hull a=139 over the double-modulated under-fills), the
    additive alpha arm (#addalpha: hull 139 / stripe 95 in the
    additive trunc arm), and the additive stack (tint 0x80C0FF80 —
    tinted rgb at a=70 additive).

Composition: the browser's TRUE order — ALL under-fills (the declared
polys through the stream, draw order), then the instances (drawlist
batch order, which this cart deliberately makes equal to draw order):
the ATLAS quad first (the cross-kind interleave control), then the PGX
ships. The under-fill-then-over composition is the documented
host-composition class (v37): the wgpu host REPLACES the rows (no
under-fill) — each host owns its composition; this replica models the
BROWSER's.

Emits (into a dir):
  expectations.json   { PGX_f1, PGXG_f1, PGXGD_f1, PGXD_f1, PGX_C_f1,
                        PGX_F_f1, boundaries }
                      (knobs 0/16/20/4 + 14/30 — tol 0 everywhere)
  <cfg>.derived.raw   the full-frame 512x512 RGBA replica per config
Validate modes:
  --validate-cpu <raw> <frame> [knobs]  the replica vs the CPU raster OUTSIDE
                                 every instance span (the flat-world anchor)
  --validate <raw> <frame> [knobs]  probes vs a dump (the browser readback)
"""
import json
import math
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from probe_web_calc import (base_bg, checker, chan_mul, mod_color, put_px,
                            sky_pixel, starfield, vig_factor)

PACK = os.environ.get("WEBPGX_PACK", "/tmp/webpgx/game.forgepack")


def rust_round(v):
    """f64 round-half-away-from-zero (the wgpu host's .round())."""
    return math.floor(v + 0.5) if v >= 0 else math.ceil(v - 0.5)


# ---------------- the pack: ATL1/ATLS + PGXS/PGX1 ----------------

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
    pgx = {}
    pgxs = secs.get((b"PGXS", 0xFFFFFFFF))
    if pgxs:
        cnt = struct.unpack_from("<H", pgxs, 0)[0]
        for r in range(cnt):
            o = 2 + r * 4
            spr, tex = struct.unpack_from("<2H", pgxs, o)
            p = secs[(b"PGX1", tex)]
            w, h, pal_len = struct.unpack_from("<3H", p, 0)
            pal = []
            for k in range(pal_len):
                pal.append(struct.unpack_from("<4B", p, 6 + k * 4))
            q = 6 + pal_len * 4
            nrect = struct.unpack_from("<H", p, q)[0]
            rlist = []
            for k in range(nrect):
                x, y, w2, h2, col = struct.unpack_from("<4HB", p, q + 2 + k * 9)
                rlist.append((x, y, w2, h2, col))
            pgx[spr] = {"w": w, "h": h, "pal": pal, "rects": rlist}
    return pw, ph, page, rects, pgx


PW, PH, PAGE, RECTS, PGX = parse_pack(PACK)


def page_texel(px, py):
    o = (py * PW + px) * 4
    return tuple(PAGE[o:o + 4])


# ---------------- the cart (composition order == drawlist batch order) ------
# (kind, spr, cx, cy, rot, scale, tint, bbox, fill, add)
# kind: 'tex' = ATLS-installed (the interleave control), 'pgx' = PGX quads.
DRAWS = [
    ("tex", 0, 104.0, 124.0, 0, 1.0, 0xFFFFFFFF, (-3, -3, 7, 7), 0x777777, False),
    ("pgx", 1, 100.0, 120.0, 0, 1.0, 0xFFFFFFFF, (-8, -8, 16, 16), 0x777777, False),
    ("pgx", 1, 106.0, 126.0, 0, 1.0, 0x80808080, (-8, -8, 16, 16), 0x777777, False),
    ("pgx", 1, 300.0, 300.0, 512, 2.0, 0xFFFFFFFF, (-8, -8, 16, 16), 0x777777, False),
    ("pgx", 1, 150.0, 380.0, 0, 1.0, 0x00000000, (-8, -8, 16, 16), 0x777777, False),
    ("pgx", 2, 60.0, 80.0, 0, 1.0, 0xFFFFFFFF, (-4, -4, 8, 8), 0x445566, False),
    ("pgx", 3, 302.0, 142.0, 0, 1.0, 0xFFFFFFFF, (-8, -8, 16, 16), 0x335577, True),
    ("pgx", 3, 306.0, 146.0, 0, 1.0, 0x80C0FF80, (-8, -8, 16, 16), 0x335577, True),
    # v44: the palette-alpha draws (alpha.qoi -> PGX1 tex 4/5; sprite 4/5).
    # 1:1 mapping like ship1: mapx(v) = -8 + v, integer edges, no boundary
    # class — the blend/composition classes are the payload here.
    ("pgx", 4, 400.0, 96.0, 0, 1.0, 0xFFFFFFFF, (-8, -8, 16, 16), 0x777777, False),
    ("pgx", 4, 404.0, 100.0, 0, 1.0, 0x80808080, (-8, -8, 16, 16), 0x777777, False),
    ("pgx", 5, 400.0, 380.0, 0, 1.0, 0xFFFFFFFF, (-8, -8, 16, 16), 0x335577, True),
    ("pgx", 5, 404.0, 384.0, 0, 1.0, 0x80C0FF80, (-8, -8, 16, 16), 0x335577, True),
]

# ---------------- the Q24.8 transform (drawlist.expandInstance) -------------

SIN_LUT = []
for _i in range(4096):
    _deg = _i * (360.0 / 4096.0)
    _s = math.sin(_deg * math.pi / 180.0)
    SIN_LUT.append(int(_s * 32767.0))   # int() truncates toward zero == @intFromFloat


def sin_a(ang):
    return SIN_LUT[ang & 0xFFF] >> 7


def cos_a(ang):
    return SIN_LUT[(ang + 1024) & 0xFFF] >> 7


def mul256(a, b):
    return (a * b) >> 8


def i16(v):
    v &= 0xFFFF
    return v - 0x10000 if v >= 0x8000 else v


def transform_pt(bx, by, co, s, scale8, px, py):
    """One local pixel point -> screen i16 px (the expandInstance algebra)."""
    pxq, pyq = px * 256, py * 256
    rx = mul256(co, pxq) - mul256(s, pyq)
    ry = mul256(s, pxq) + mul256(co, pyq)
    rx = mul256(rx, scale8)
    ry = mul256(ry, scale8)
    sx = (bx + rx) >> 8
    sy = (by + ry) >> 8
    return i16(sx), i16(sy)


def draw_span(d):
    """The transformed bbox of the declared poly (the mask span)."""
    kind, spr, cx, cy, rot, scale, tint, (bx0, by0, bw, bh), fill, add = d
    bx, by = int(cx * 256), int(cy * 256)
    s8 = int(scale * 256)
    co, sn = cos_a(rot), sin_a(rot)
    corners = [transform_pt(bx, by, co, sn, s8, x, y)
               for (x, y) in ((bx0, by0), (bx0 + bw, by0), (bx0 + bw, by0 + bh), (bx0, by0 + bh))]
    xs = [p[0] for p in corners]
    ys = [p[1] for p in corners]
    return min(xs), min(ys), max(xs), max(ys), corners


# ---------------- the PGX quads per draw (precomputed, static cart) --------

def build_pgx_quads(d):
    """[(rgba, [(x,y)x4 screen corners])] — rect order, the wgpu host's
    mapping (rust_round) + the instance transform, exactly."""
    kind, spr, cx, cy, rot, scale, tint, (bx0, by0, bw, bh), fill, add = d
    g = PGX[spr]
    iw, ih = g["w"], g["h"]
    bx, by = int(cx * 256), int(cy * 256)
    s8 = int(scale * 256)
    co, sn = cos_a(rot), sin_a(rot)

    def mapx(v):
        # the wgpu host's form, verbatim: round the SUM (bx0 + v/iw*bw),
        # not the fraction — the half-scale discrimination (rust_round
        # (-2.5) = -3 vs Math.round(-2.5) = -2) lives exactly here
        return rust_round(bx0 + v / iw * bw)

    def mapy(v):
        return rust_round(by0 + v / ih * bh)

    quads = []
    for (rx, ry, rw, rh, col) in g["rects"]:
        c = g["pal"][col]
        rgba = (c[0] << 24) | (c[1] << 16) | (c[2] << 8) | c[3]
        lx0, ly0 = mapx(rx), mapy(ry)
        lx1, ly1 = mapx(rx + rw), mapy(ry + rh)
        pts = [transform_pt(bx, by, co, sn, s8, x, y)
               for (x, y) in ((lx0, ly0), (lx1, ly0), (lx1, ly1), (lx0, ly1))]
        quads.append((rgba, pts))
    return quads


PGX_QUADS = {di: build_pgx_quads(d) for di, d in enumerate(DRAWS) if d[0] == "pgx"}


def point_in_quad(pts, px, py):
    """Strictly inside the convex quad (both tris); on-edge -> False
    (those pixels are the emitted boundary class)."""
    signs = 0
    for k in range(4):
        x0, y0 = pts[k]
        x1, y1 = pts[(k + 1) & 3]
        cr = (x1 - x0) * (py - y0) - (y1 - y0) * (px - x0)
        if cr == 0:
            return False
        signs |= 1 if cr > 0 else 2
    return signs != 3


# ---------------- the ATLAS instance (the interleave control) --------------

def oracle_span(cx, cy, bbox):
    bx0, by0, bw, bh = bbox
    x0 = (int(cx * 256) + 255 * bx0) >> 8
    x1 = (int(cx * 256) + 255 * (bx0 + bw)) >> 8
    y0 = (int(cy * 256) + 255 * by0) >> 8
    y1 = (int(cy * 256) + 255 * (by0 + bh)) >> 8
    return x0, y0, x1, y1


def _u16(base, size, fx, dim):
    return int((base + fx * size) / dim * 65535 + 0.5)


def texel_at(di, frame, sx, sy):
    kind, spr, cx, cy, rot, scale, tint, bbox, fill, add = DRAWS[di]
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


def tex_covered(di, frame, sx, sy):
    kind, spr, cx, cy, rot, scale, tint, bbox, fill, add = DRAWS[di]
    x0, y0, x1, y1 = oracle_span(cx, cy, bbox)
    return x0 < sx + 0.5 < x1 and y0 < sy + 0.5 < y1


def probe_screen_tex(di, frame, col, row):
    """The screen pixel whose oracle uv lands in image texel (col, row)."""
    kind, spr, cx, cy, rot, scale, tint, bbox, fill, add = DRAWS[di]
    x0, y0, x1, y1 = oracle_span(cx, cy, bbox)
    x0f, y0f = x0 + 0.0, y0 + 0.0
    x1f, y1f = x1 + 0.0, y1 + 0.0
    rx, ry, rw, rh = RECTS[spr]
    u0, u1 = _u16(rx, rw, 0.0, PW), _u16(rx, rw, 1.0, PW)
    v0, v1 = _u16(ry, rh, 0.0, PH), _u16(ry, rh, 1.0, PH)
    ua = (rx + col + 0.5) / PW * 65535
    va = (ry + row + 0.5) / PH * 65535
    tx = (ua - u0) / (u1 - u0)
    ty = (va - v0) / (v1 - v0)
    sx = x0f + tx * (x1f - x0f) - 0.5
    sy = y0f + ty * (y1f - y0f) - 0.5
    return round(sx), round(sy)


# ---------------- the composition (the browser's TRUE order) ---------------

def scene_bg(knobs, frame, sx, sy):
    return base_bg(knobs, frame - 1, sx, sy)


def editor_pixel(knobs, frame, sx, sy):
    gamma = bool(knobs & 16)
    dither = bool(knobs & 4)
    cxs, cys = sx + 0.5, sy + 0.5
    px = scene_bg(knobs, frame, sx, sy)
    # pass 1: ALL under-fills, draw order (the stream's flat polys).
    # The declared polys are full-bbox rects, so the quad test IS the
    # poly test (the stream's tri split is same-color, no divergence).
    for d in DRAWS:
        kind, spr, cx, cy, rot, scale, tint, bbox, fill, add = d
        x0, y0, x1, y1, corners = draw_span(d)
        if not point_in_quad(corners, cxs, cys):
            continue
        rgba = mod_color(fill << 8 | 0xFF, tint)
        px = put_px(px, rgba, add, dither, sx, sy, gamma)
    # pass 2: the instances, drawlist order (== draw order for this cart)
    for di, d in enumerate(DRAWS):
        kind, spr, cx, cy, rot, scale, tint, bbox, fill, add = d
        if kind == "tex":
            if not tex_covered(di, frame, sx, sy):
                continue
            t = texel_at(di, frame, sx, sy)
            mr, mg, mb, ma = (tint >> 24) & 0xFF, (tint >> 16) & 0xFF, (tint >> 8) & 0xFF, tint & 0xFF
            src = (chan_mul(t[0], mr), chan_mul(t[1], mg), chan_mul(t[2], mb))
            a = chan_mul(t[3], ma)
            px = put_px(px, (src[0] << 24) | (src[1] << 16) | (src[2] << 8) | a,
                        add, dither, sx, sy, gamma)
        else:
            for (rgba, pts) in PGX_QUADS[di]:
                if not point_in_quad(pts, cxs, cys):
                    continue
                px = put_px(px, mod_color(rgba, tint), add, dither, sx, sy, gamma)
    return px


def expected_frame(knobs, frame):
    out = bytearray(512 * 512 * 4)
    for y in range(512):
        for x in range(512):
            r, g, b = editor_pixel(knobs, frame, x, y)
            # v43: the vig post pass multiplies the final composite byte
            if knobs & 8:
                f = vig_factor(x, y)
                r, g, b = (r * f) >> 8, (g * f) >> 8, (b * f) >> 8
            gi = (y * 512 + x) * 4
            out[gi] = r
            out[gi + 1] = g
            out[gi + 2] = b
            out[gi + 3] = 255
    return out


# ---------------- the boundaries (the rotated instance only) ----------------
# rot=0 PGX quads have INTEGER screen corners: pixel centers (half-int)
# can never land on their axis-aligned edges, so coverage is the exact
# half-open rect — deterministic, no boundary class (the Add precedent).
# The rotated instance's quads carry arbitrary-slope integer edges: a
# center can land exactly on one, where GL's fill rule and the strict
# model may disagree — every rect edge of that instance is emitted.

def boundary_segments():
    """CENTER-translated: every edge shifted by (-0.5, -0.5), so the
    gate's integer-point exemption covers exactly the pixels whose
    CENTERS lie on the original edge — for ANY slope. The v36 integer
    convention happens to work for the +1-slope fan diagonals (the
    centers on such a line ARE the lattice points); the rotated quads
    carry -1-slope edges too, where the center-line runs one unit off
    the lattice — the 27 over-band pixels the first run caught there."""
    segs = []
    d = DRAWS[3]   # the rotated ship
    for (rgba, pts) in PGX_QUADS[3]:
        for k in range(4):
            x0, y0 = pts[k]
            x1, y1 = pts[(k + 1) & 3]
            segs.append([x0 - 0.5, y0 - 0.5, x1 - 0.5, y1 - 0.5])
    return segs


# ---------------- the probes ----------------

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

    def add(label, sx, sy, tol=0):
        if star_covered(frame, sx, sy):
            return
        rgb = editor_pixel(knobs, frame, sx, sy)
        if vig:   # v43: the post pass rides the final composite byte
            f = vig_factor(sx, sy)
            rgb = tuple((c * f) >> 8 for c in rgb)
        P.append(dict(label=label, x=sx, y=sy,
                      rgba=list(rgb), tol=tol, frame=frame))

    # the controls: the checker class, or the dusk ramp class under the
    # sky knob (the flat cart's C/F positions)
    if dusk:
        add("sky_row_30", 30, 30)
    else:
        add("checker_bright", 30, 30)
    stars = starfield(frame - 1)
    s0 = stars[0]
    add("star_over_sky" if dusk else "star_add", s0[0], s0[1])
    # the tint-a=0 pair: the under-fill's modulate is a=0 too -> the raw bg
    add("passthrough_pair", 150, 380)

    # the ATLAS interleave control: every texel center the span samples
    for col in range(8):
        for row in range(8):
            sx, sy = probe_screen_tex(0, frame, col, row)
            if not tex_covered(0, frame, sx, sy):
                continue
            add(f"quad_t{col}x{row}", sx, sy)

    # ship1 (1:1 mapping): hull-top / stripe / notch / hull-bottom interiors.
    # ship's PGX1 rects: 0=hull-top 1=hull-right 2=hull-bottom 3=notch 4=stripe
    for label, ri in (("ship1_hull", 0), ("ship1_stripe", 4),
                      ("ship1_notch", 3), ("ship1_hull_lo", 2)):
        sx, sy = probe_rect(1, ri)
        add(label, sx, sy)

    # ship2 (mid tint, overlapping quad + ship1)
    for label, ri in (("ship2_hull", 0), ("ship2_stripe", 4)):
        sx, sy = probe_rect(2, ri)
        add(label, sx, sy)
    # a point inside all three of quad+ship1+ship2
    add("stack_overlap", 102, 122)

    # the rotated ship: interior points of distinct rects
    for label, ri in (("shipR_hull", 0), ("shipR_stripe", 4),
                      ("shipR_notch", 3), ("shipR_hull2", 2)):
        sx, sy = probe_rect(3, ri)
        add(label, sx, sy)

    # the half-scale mapping. The rust cover (screen px): bg-left [56,57),
    # s3 [57,58), s5 [58,59), bg-col4 DEGENERATE (the 1-px column maps to
    # zero width — a real cover class), bg-right [59,63); the seams at
    # 55 and 63 are the BASE (checker, or the dusk ramp under the sky
    # knob — v43 keeps the positions, the class follows the knob).
    # Math.round collapses BOTH stripes: mapx(3) = -2 (not -3) empties
    # s3 and WIDENS bg-left over pixel 57; mapx(5) = -1 empties s5 and
    # widens bg-mid over 58 — the probes at 57/58 fire under the wrong
    # rounding exactly where the palette colors vanish.
    add("half_bg_L", 54, 80) if dusk else add("half_checker_L", 54, 80)
    add("half_seam_L", 55, 80)
    add("half_bg_L1", 56, 80)
    add("half_stripe3", 57, 80)
    add("half_stripe5", 58, 80)
    add("half_bg_M", 60, 80)
    add("half_bg_R", 62, 80)
    add("half_seam_R", 63, 80)
    add("half_bg_R1", 64, 80) if dusk else add("half_checker_R", 64, 80)

    # the additive pair (addcross at (302,142) then (306,146), 1:1).
    # addcross rects: 0=DARK 1=CROSS-big 2=CROSS-left 3=CROSS-bottom 4=DOT
    sx, sy = probe_rect(6, 1); add("add1_cross", sx, sy)
    sx, sy = probe_rect(6, 0); add("add1_dark", sx, sy)
    sx, sy = probe_rect(6, 4); add("add1_dot", sx, sy)
    sx, sy = probe_rect(7, 4); add("add2_dot", sx, sy)
    sx, sy = probe_rect(7, 0); add("add_stack_dark", sx, sy)
    # add2's CROSS over add1's CROSS — the double-additive stack, hand
    # placed inside BOTH spans ([302,310)x[138,146) of add2 and
    # [298,306)x[134,142) of add1)
    add("add_stack_cross", 303, 140)

    # ---- v44: the PALETTE-ALPHA classes (draws 8..11, alpha.qoi) ----
    # draw 8 — #alpha @ (400,96) tint FF (the standalone payload classes).
    # PGX1 rect order (the forge's cover): 0..6 hull, 7 OPQ, 8 STRIPE,
    # 9 GHOST; the VOID corner [0,4)x[12,16) ships ZERO rects.
    for label, ri in (("alpha_hull", 0), ("alpha_hull_lo", 6),
                      ("alpha_opq", 7), ("alpha_stripe", 8),
                      ("alpha_ghost", 9)):
        sx, sy = probe_rect(8, ri)
        add(label, sx, sy)
    # the VOID corner — no rects ever: the under-fill must stand untouched
    add("alpha_void", 393, 101)
    # the PURE single-blend classes (outside A2's span [396,412)x[92,108):
    # x=394/395 < 396 — stripe1/opq1 over fill1 only, no second instance)
    add("alpha_stripe_pure", 394, 95)   # local (2,7): STRIPE, no A2
    add("alpha_opq_pure", 395, 92)      # local (3,4): OPQ, no A2
    # the half-open edges of the colored blocks INSIDE the alpha sprite:
    # each pixel is the NEIGHBOR side (hull), one step off the block's
    # rect edge — an inclusive/off-by-one rect mapx shifts it onto the
    # block's color and fires (the 1:1 mapx is exact: local == screen-392)
    add("alpha_opq_edge", 393, 90)      # local (1,2): hull, left of OPQ
    add("alpha_stripe_edge", 393, 95)    # local (1,7): hull, left of STRIPE
    add("alpha_ghost_edge", 403, 100)    # local (11,12): hull, left of GHOST

    # draw 9 — #alpha @ (404,100) tint 0x80808080 (the mid-over-mid STACK)
    for label, ri in (("alpha2_hull", 0), ("alpha2_opq", 7),
                      ("alpha2_ghost", 9)):
        sx, sy = probe_rect(9, ri)
        add(label, sx, sy)
    # the PURE hull2 draw: (410,93) is inside A2's span but OUTSIDE A1's
    # ([392,408)x[88,104)) — bg -> fill2(a=127) -> hull2(a=70), no A1 chain
    add("alpha2_hull_pure", 410, 93)
    # stack points inside BOTH alpha spans (bg -> fill1 -> fill2(a=127)
    # -> quads1 -> quads2, the deep dst-read chain through the batch):
    # (402,93): hull1(a=139) then hull2(a=70); (400,95): stripe1(a=95)
    # then opq2(a=127)
    add("alpha_stack", 402, 93)
    add("alpha_stack2", 400, 95)

    # draw 10 — #addalpha @ (400,380) tint FF (the ADDITIVE payload arm:
    # hull a=139 / stripe a=95 in the trunc additive — v42's additive
    # coverage was tint-derived only; the GHOST is the strongest class:
    # legacy = exact no-op, gamma+dither = the LUT-dither of the DST)
    for label, ri in (("adda_hull", 0), ("adda_stripe", 8),
                      ("adda_opq", 7), ("adda_ghost", 9)):
        sx, sy = probe_rect(10, ri)
        add(label, sx, sy)
    # draw 11 — #addalpha @ (404,384) tint 0x80C0FF80 (the additive stack:
    # tinted rgb at a=70 additive; the GHOST under tint stays a=0)
    for label, ri in (("adda2_hull", 0), ("adda2_ghost", 9)):
        sx, sy = probe_rect(11, ri)
        add(label, sx, sy)
    # the double-additive stack: (402,381) hull(a=139) then tinted
    # hull(a=70); (398,388) stripe1(a=95) then A4's VOID corner — no
    # second quad ever (the no-quad class inside the additive stack)
    add("adda_stack", 402, 381)
    add("adda_stack_void", 398, 388)
    return P


def local_to_screen(di, lx, ly):
    d = DRAWS[di]
    kind, spr, cx, cy, rot, scale, tint, (bx0, by0, bw, bh), fill, add = d
    g = PGX[spr]
    mx = rust_round(bx0 + lx / g["w"] * bw)
    my = rust_round(by0 + ly / g["h"] * bh)
    bx, by = int(cx * 256), int(cy * 256)
    s8 = int(scale * 256)
    sx, sy = transform_pt(bx, by, cos_a(rot), sin_a(rot), s8, mx, my)
    return sx, sy


def probe_rect(di, ri):
    """The screen pixel covering the interior of draw di's rect ri —
    placement THROUGH the model's own quads, so a probe can never land
    on a floored boundary: the engine's stream geometry floors every
    transformed corner to i16 (drawSprite's >>8), and the browser's GL
    rasterizes those same integers; a naive mid-rect point can floor
    ONTO the boundary. Candidates near the quad's centroid are tested
    with the exact coverage test until one lands strictly inside."""
    rgba, pts = PGX_QUADS[di][ri]
    cxs = sum(p[0] for p in pts) / 4
    cys = sum(p[1] for p in pts) / 4
    sx0, sy0 = int(cxs), int(cys)
    for (dx, dy) in ((0, 0), (-1, 0), (1, 0), (0, -1), (0, 1),
                     (-1, -1), (1, 1), (-1, 1), (1, -1),
                     (-2, 0), (2, 0), (0, -2), (0, 2)):
        px, py = sx0 + dx, sy0 + dy
        if point_in_quad(pts, px + 0.5, py + 0.5):
            return px, py
    raise AssertionError(f"no interior pixel for draw {di} rect {ri}")


# ---------------- validate + emit ----------------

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
                print(f"  {p['label']:>16} ({p['x']},{p['y']}) got={got} want={tuple(p['rgba'])} d={d} FAIL")
    print(f"{'VALIDATE PASS' if bad == 0 else 'VALIDATE FAIL'}: {len(ps) - bad}/{len(ps)} probes")
    return bad


def _spans():
    return [draw_span(d)[:4] for d in DRAWS]


def validate_cpu(rawpath, frame, knobs=0):
    rep = expected_frame(knobs, frame)
    raw = load_raw(rawpath)
    spans = _spans()
    bad = worst = 0
    n = 0
    for y in range(512):
        for x in range(512):
            if any(x0 <= x < x1 and y0 <= y < y1 for (x0, y0, x1, y1) in spans):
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
        out = {"boundaries": boundary_segments()}
        # the full knob matrix over the PGX composite — {gamma, legacy} x
        # {dither, no-dither}, frame 1 (the static cart) — plus the v43
        # dusk/vignette composition states (C and F over the PGX walk)
        CONFIGS = (("PGX_f1", 0), ("PGXG_f1", 16), ("PGXGD_f1", 20), ("PGXD_f1", 4),
                   ("PGX_C_f1", 14), ("PGX_F_f1", 30))
        for cfg, knobs in CONFIGS:
            out[cfg] = probes_for(knobs, 1)
            raw = expected_frame(knobs, 1)
            open(os.path.join(outdir, f"{cfg}.derived.raw"), "wb").write(bytes(raw))
            print(f"# {cfg}: {len(out[cfg])} probes + derived.raw ({len(raw)} B)", file=sys.stderr)
        json.dump(out, sys.stdout, indent=1)
        sys.exit(0)
    out = {
        "boundaries": boundary_segments(),
        "PGX_f1": probes_for(0, 1),
        "PGXG_f1": probes_for(16, 1),
        "PGXGD_f1": probes_for(20, 1),
        "PGXD_f1": probes_for(4, 1),
        "PGX_C_f1": probes_for(14, 1),
        "PGX_F_f1": probes_for(30, 1),
    }
    json.dump(out, sys.stdout, indent=1)
    n = sum(len(v) for k, v in out.items() if k != "boundaries")
    print(f"\n# {n} probes (pack: {PW}x{PH} page, rects {RECTS}, pgx {sorted(PGX)})", file=sys.stderr)

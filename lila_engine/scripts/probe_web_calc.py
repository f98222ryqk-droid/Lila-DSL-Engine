#!/usr/bin/env python3
"""probe_web_calc.py — the v36 web-gate derivation instrument.

Replicates the engine's EXACT integer pipeline for demo/web_probe.lila so
every gate probe is derived from first principles (the probe_mesh_calc.py
discipline — the values prove the pipeline MEANS what we think, on top of
the full-frame PNG diff that proves the two implementations agree).

The algebra, every step verified against the native runner's PNG output:
  * chanMul/modColor: per-channel c*ca>>8 (min 255) — the white modulate
    is NOT identity: 255*255>>8 = 254 (alpha 0xfe rides every sprite).
  * sprite transform at rot=0/scale=1.0: cosA(0) = 255 (the Q15 LUT's
    32767>>7 — NOT 256), so offset_q = 255*px exactly; screen =
    (pos_q + 255*px) >> 8 (floor).
  * draw3d: model yaw, camera yaw and pitch each multiply by cosA(0)=255
    (mul256 = floor div; divF = trunc div); depthShade per tri
    (shade = 96 + trunc(160*K/(K+e^2)), e = max(0, fwd-256), K = 400^2*256^2).
  * the token z: d = (fwd>>5)+1, 12-bit, closest-wins (LESS), additive
    tris test but never write.
  * putPx: a==255 direct write; 0<a<255 convex blend
    floor((c*a + dst*(256-a) + 128)/256); additive dst + (c*a)>>8
    clamped 255. The sprite's modulated alpha (254) routes "opaque"
    sprites through the blend — the 2/256 under-bleed is part of the
    exact expected value. v16 dither knob: the blend adds the Bayer
    offset at the engine's +128 slot (PRE-shift); the additive path
    becomes round + Bayer ((c*a + dth + 128)>>8) while dither-off
    additive stays TRUNC — two different machines (v39: the legacy GL
    shader replicates all three forms exactly, so the instrument
    models them for EVERY config and the blend probes demand tol 0).
  * v38 gamma mode (knob bit 4): RGB mixes in LINEAR light through the
    comptime sRGB LUT pair — S2L: code -> 0..65535 linear (round-half-up
    of the exact EOTF), L2S: the full 64K inverse. putPx gamma:
    a==255 direct (the fast path, no LUT); 0<a<255
    L2S[clamp((S2L[c]*a + S2L[dst]*(256-a) + 128)>>8 + dth)]; additive
    L2S[clamp(S2L[dst] + (S2L[c]*a>>8) + dth)] — the dither joins the
    LINEAR index BEFORE the clamp in both (lutIdx's exact contract).
    L2S[S2L[c]]==c for all 256 codes (asserted) — flat colors pass the
    gradient encode unchanged. Gradient tris interpolate their S2L
    codes, clampChan16-round (+BAYER_G in Q16.16 linear units), L2S
    encode, THEN putPx re-linearizes (the double conversion is the
    engine's own quantization — replicated, not smoothed away).
    pattern-2 noise darkens via darkenLin: L2S[(S2L[c]*0x70)>>8].
  * checker clear: v = 12 if (x&64)==(y&64) else 8; (v, v+2, v+10, 255).
  * dusk sky: 9-stop sRGB lerp to Q8.8 row colors, +128>>8, bayer dither
    under the knob. vignette: f = 256 - (r2*90)>>17, out = (v*f)>>8.
  * starfield: the h32 avalanche hash, 3 layers, drift +off, twinkle
    b = 140 + h32(i ^ (f>>4)*0x2722 + layer) % 116.

Emits expectations.json (the gate page's probe table):
  { config: [{label, x, y, rgba: [r,g,b], tol, frame}] }

Run: python3 scripts/probe_web_calc.py > /tmp/expectations.json
"""
import json, sys, math

# ---------------- the engine's integer helpers ----------------

def mul256(a, b):
    """mul256 = (i64(a)*i64(b))>>8 — Zig's >> on i64 is ARITHMETIC (floor)."""
    v = a * b
    return v >> 8 if v >= 0 else -((-v) // 256) if v % 256 else v // 256

def _floor_div256(v):
    return v // 256  # python >> on negatives is floor too; keep it explicit
def mul256_(a, b):
    return (a * b) >> 8  # python's >> is arithmetic — same as Zig i64

def divf(a, b):
    """divF = @divTrunc((a<<8)/b) — truncation toward zero."""
    if b == 0:
        return 0
    q = (a << 8) // b
    return q

# ---------------- v38: the comptime sRGB LUT pair (raster.zig) ----------------
# S2L: code -> linear light on 0..65535; L2S: the full 64K-entry inverse.
# Zig's @round is half-away-from-zero; every input here is non-negative, so
# floor(x+0.5) is the exact replica (python's round() is BANKER'S — the
# v37 lesson: 54612.5 must round UP).

def _round_half_up(v):
    return int(math.floor(v + 0.5))

S2L = [0] * 256
for _i in range(256):
    _s = _i / 255.0
    _lin = _s / 12.92 if _s <= 0.04045 else math.exp(2.4 * math.log((_s + 0.055) / 1.055))
    S2L[_i] = max(0, min(65535, _round_half_up(_lin * 65535.0)))

L2S = [0] * 65536
for _i in range(65536):
    _lin = _i / 65535.0
    _s = _lin * 12.92 if _lin <= 0.0031308 else 1.055 * math.exp(math.log(_lin) / 2.4) - 0.055
    L2S[_i] = max(0, min(255, _round_half_up(_s * 255.0)))

# the test_raster pin: the pair round-trips exactly, so flat colors pass
# the gradient encode byte-identical — this assert is the instrument's own
# formula-drift tripwire
for _c in range(256):
    assert L2S[S2L[_c]] == _c, f"gamma LUT round-trip broke at {_c}"

def _lut_idx(v):
    """lutIdx: clamp a (possibly dither-offset) linear index into the domain."""
    return 0 if v < 0 else (65535 if v > 65535 else v)

def darken_lin(col, amt):
    """darkenLin: the light-space multiply, L2S[(S2L[c]*amt)>>8] per channel."""
    r = L2S[(S2L[(col >> 24) & 0xFF] * amt) >> 8]
    g = L2S[(S2L[(col >> 16) & 0xFF] * amt) >> 8]
    b = L2S[(S2L[(col >> 8) & 0xFF] * amt) >> 8]
    return (r << 24) | (g << 16) | (b << 8) | (col & 0xFF)

def h32(x):
    x &= 0xFFFFFFFF
    x ^= x >> 16; x = (x * 0x7FEB352D) & 0xFFFFFFFF
    x ^= x >> 15; x = (x * 0x846CA68B) & 0xFFFFFFFF
    x ^= x >> 16
    return x

def chan_mul(x, y):
    return min((x * y) >> 8, 255)

def mod_color(va, ca):
    """per-channel va*ca>>8 — the draw's rgba modulate."""
    return (chan_mul((va >> 24) & 0xFF, (ca >> 24) & 0xFF) << 24) | \
           (chan_mul((va >> 16) & 0xFF, (ca >> 16) & 0xFF) << 16) | \
           (chan_mul((va >> 8) & 0xFF, (ca >> 8) & 0xFF) << 8) | \
           chan_mul(va & 0xFF, ca & 0xFF)

# ---------------- depthShade (render3d) ----------------
DS_NEAR, DS_REF, DS_FLOOR = 256, 400, 96
DS_K = DS_REF * DS_REF * 256 * 256
DS_SPAN = 256 - DS_FLOOR

def depth_shade(rgba, depth):
    e = max(0, depth - DS_NEAR)
    e2 = e * e
    fall = (DS_SPAN * DS_K) // (DS_K + e2)  # divTrunc on positives
    shade = DS_FLOOR + fall
    out = 0
    for sh in (24, 16, 8):
        out |= min((((rgba >> sh) & 0xFF) * shade) >> 8, 255) << sh
    return out | (rgba & 0xFF)

# ---------------- the fixture's sprite manifest (mirrors the cart) ----------------
# (px, py, rgba) per vert, fan order bl,br,tr + bl,tr,tl — the committed
# sprite declarations baked exactly as the compiler does (grad = the
# fill->mid->grad diagonal bake, verified against the engine's manifest).
FLAT = [(-32, -32, 0x22AA44FF), (32, -32, 0x22AA44FF), (32, 32, 0x22AA44FF),
        (-32, -32, 0x22AA44FF), (32, 32, 0x22AA44FF), (-32, 32, 0x22AA44FF)]
GRAD = [(-32, -32, 0x3366CCFF), (32, -32, 0x80667FFF), (32, 32, 0xCC6633FF),
        (-32, -32, 0x3366CCFF), (32, 32, 0xCC6633FF), (-32, 32, 0x80667FFF)]
GLOW = [(-16, -16, 0x4060C0FF), (16, -16, 0x4060C0FF), (16, 16, 0x4060C0FF),
        (-16, -16, 0x4060C0FF), (16, 16, 0x4060C0FF), (-16, 16, 0x4060C0FF)]
NOISY = FLAT  # same shape/color as flat; the pattern rides the token
DOT = [(-8, -8, 0xFFFFFFFF), (8, -8, 0xFFFFFFFF), (8, 8, 0xFFFFFFFF),
       (-8, -8, 0xFFFFFFFF), (8, 8, 0xFFFFFFFF), (-8, 8, 0xFFFFFFFF)]

def sprite_verts(manifest, cx_q, cy_q, rgba=0xFFFFFFFF, tok=0):
    """drawSprite at rot=0/scale=256 — offset_q = 255*px (exact)."""
    out = []
    for (px, py, vrgba) in manifest:
        out.append(((cx_q + 255 * px) >> 8, (cy_q + 255 * py) >> 8,
                    mod_color(vrgba, rgba), tok))
    return out

# ---------------- draw3d (yaw 0/pitch 0, cam (0,-64,0)) ----------------
CAMX, CAMY, CAMZ = 0, -64 * 256, 0

def draw3d_tri(local, my_q, rgba, zmode):
    """One constant-y quad tri: local = 3 (x,0,z) Q24.8 verts."""
    tris = []
    for (lx, ly, lz) in local:
        wx = mul256_(255, lx) + 0        # model yaw 0: cosA(0)=255, sinA(0)=0
        wy = mul256_(255, ly) + my_q
        wz = lz
        dx, dy, dz = wx - CAMX, wy - CAMY, wz - CAMZ
        right = mul256_(dx, 255) - mul256_(dy, 0)   # camera yaw un-rotate
        fwd0 = mul256_(dx, 0) + mul256_(dy, 255)
        fwd = mul256_(fwd0, 255) + mul256_(dz, 0)   # pitch un-rotate
        up = mul256_(dz, 255) - mul256_(fwd0, 0)
        if fwd < 64:
            return None  # near-clipped (not the case for the fixture)
        sxf = 65536 + divf(mul256_(right, 65536), fwd)
        syf = 65536 - divf(mul256_(up, 65536), fwd)
        tris.append((sxf >> 8, syf >> 8, fwd))
    mean_fwd = sum(t[2] for t in tris) // 3
    ztok = ((mean_fwd >> 5) + 1) << 4 | 8 if zmode else 0
    col = depth_shade(rgba, mean_fwd)
    return [(t[0], t[1], col, ztok) for t in tris]

# ---------------- the starfield (render.emitStarfield replica) ----------------
STAR_LAYERS = [
    dict(n=26, speed=64, col=0x3A4A5E, alpha=0x90, size=2, par=3),
    dict(n=20, speed=128, col=0x5E7891, alpha=0xA8, size=2, par=2),
    dict(n=14, speed=256, col=0x9DB8D9, alpha=0xC0, size=3, par=1),
]

_SF_CACHE = {}   # (f, w, h) -> the list — starfield is PURE (v41 memoization)

def starfield(f, w=512, h=512):
    """[(x, y, sz, rgba)] — the star quads at frame f. Memoized: a pure
    function of (f, w, h) whose 32-hash list build used to run PER PIXEL
    inside base_bg (262k/frame — it dominated the tex instrument's emit);
    callers only iterate the immutable tuples, so the cache is exact."""
    key = (f, w, h)
    if key in _SF_CACHE:
        return _SF_CACHE[key]
    out = []
    for layer, L in enumerate(STAR_LAYERS):
        off = ((f * L["speed"]) >> 8) % h
        for i in range(L["n"]):
            hx = h32(i * 0x9E37 + layer * 0x85EB + 0x2545)
            hy = h32(hx ^ 0x1234)
            x = hx % w
            y = (hy % h + off) % h
            tw = h32(i ^ ((f >> 4) * 0x2722 + layer))
            b = 140 + (tw % 116)
            col = L["col"]
            if ((hx >> 8) & 15) == 0:
                col = 0xD9B08C
            rgba = (chan_mul((col >> 16) & 0xFF, b) << 24) | \
                   (chan_mul((col >> 8) & 0xFF, b) << 16) | \
                   (chan_mul(col & 0xFF, b) << 8) | L["alpha"]
            out.append((x, y, L["size"], rgba))
    _SF_CACHE[key] = out
    return out

# ---------------- the background + post passes ----------------

def checker(x, y):
    v = 12 if (x & 64) == (y & 64) else 8
    return (v, v + 2, v + 10)

SKY_STOPS = [(0.000, 6, 8, 24), (0.100, 12, 14, 40), (0.200, 26, 24, 62),
             (0.280, 58, 32, 82), (0.330, 120, 52, 84), (0.360, 198, 108, 84),
             (0.375, 247, 172, 104), (0.500, 250, 190, 126), (1.000, 252, 204, 142)]
BAYER_M = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]

def sky_q88(y):
    """The Q8.8 row color (per channel) — the comptime SKY_ROW replica."""
    fy = y / 512
    i = 0
    while i < len(SKY_STOPS) - 1 and fy > SKY_STOPS[i + 1][0]:
        i += 1
    a, b = SKY_STOPS[i], SKY_STOPS[min(i + 1, len(SKY_STOPS) - 1)]
    span = b[0] - a[0]
    t = (fy - a[0]) / span if span > 0 else 0
    return [round((a[ch] + t * (b[ch] - a[ch])) * 256) for ch in (1, 2, 3)]

def sky_pixel(x, y, dither):
    bo = BAYER_M[(x & 3) | ((y & 3) << 2)] * 16 - 120 if dither else 0
    q = sky_q88(y)
    return tuple((c + bo + 128) >> 8 for c in q)

def vig_factor(x, y):
    r2 = (x - 256) ** 2 + (y - 256) ** 2
    return 256 - ((r2 * 90) >> 17)

# ---------------- putPx ----------------

def put_px(dst, rgba, additive, dither=False, x=0, y=0, gamma=False):
    r, g, b, a = (rgba >> 24) & 0xFF, (rgba >> 16) & 0xFF, (rgba >> 8) & 0xFF, rgba & 0xFF
    dth = BAYER_M[(x & 3) | ((y & 3) << 2)] * 16 - 120 if dither else 0
    out = list(dst[:3])
    if gamma:
        # v15 gamma paths (raster.zig putPx): RGB mixes in linear light,
        # the dither joins the LINEAR index before the lutIdx clamp; the
        # a==255 fast path bypasses the LUTs entirely (the engine's order)
        if additive:
            out = [L2S[_lut_idx(S2L[d] + ((S2L[c] * a) >> 8) + dth)]
                   for c, d in zip((r, g, b), out)]
        elif a == 255:
            out = [r, g, b]
        elif a != 0:
            na = 256 - a
            out = [L2S[_lut_idx(((S2L[c] * a + S2L[d] * na + 128) >> 8) + dth)]
                   for c, d in zip((r, g, b), out)]
    elif additive:
        if dither:
            # v16: round-to-nearest + Bayer on the src*alpha term (the
            # additive blend dithers at the same +128 site); without the
            # knob the engine TRUNCATES — modeled exactly either way
            out = [min(d + ((c * a + dth + 128) >> 8), 255)
                   for c, d in zip((r, g, b), out)]
        else:
            out = [min(d + ((c * a) >> 8), 255) for c, d in zip((r, g, b), out)]
    elif a == 255:
        out = [r, g, b]
    elif a != 0:
        na = 256 - a
        out = [(c * a + d * na + 128 + dth) >> 8 for c, d in zip((r, g, b), out)]
    return tuple(out)

# ---------------- the fixture scene at frame f ----------------

def scene_base_bg(knobs, x, y):
    if knobs & 2:  # sky_dusk
        return sky_pixel(x, y, bool(knobs & 4))
    return checker(x, y)

def base_bg(knobs, frame, x, y):
    """The background UNDER a game draw: checker/dusk sky + every star
    quad covering the pixel (additive, in star order). v39: every config
    models the engine's OWN truth — the star blends carry the per-pixel
    dither under the knob on BOTH the legacy (8-bit +128 slot) and gamma
    (linear-index) paths, so the tol-0 probes demand the exact model."""
    gamma = bool(knobs & 16)
    dither = bool(knobs & 4)   # v39: the engine dithers under the knob, either space
    px = scene_base_bg(knobs, x, y)
    for (sx, sy, sz, rgba) in starfield(frame):
        if sx <= x < sx + sz and sy <= y < sy + sz:
            px = put_px(px, rgba, True, dither, x, y, gamma)
    return px

def probe_values(knobs, frame):
    """The derived probe table for one (config, frame)."""
    zmode = bool(knobs & 1)
    dither = bool(knobs & 4)
    vig = bool(knobs & 8)
    gamma = bool(knobs & 16)
    P = []

    def add(label, x, y, rgb, tol):
        if vig:
            f = vig_factor(x, y)
            rgb = tuple((c * f) >> 8 for c in rgb)
        # v39: BOTH GL paths replicate the per-blend Bayer dither (the
        # legacy 8-bit shader at the engine's +128 slot, the v38 gamma
        # shader inside the linear index pre-clamp), so every blend
        # probe demands tol 0 on both tiers — the probe PROVES the algebra.
        P.append(dict(label=label, x=x, y=y, rgba=list(rgb), tol=tol, frame=frame))

    # the star the probe lands on (layer 0, star 0 — deterministic)
    stars = starfield(frame)
    s0 = stars[0]

    # --- background classes ---
    if knobs & 2:
        add("sky_row_100", 256, 100, sky_pixel(256, 100, dither), 0)
        add("sky_row_30", 30, 30, sky_pixel(30, 30, dither), 0)
        add("star_over_sky", s0[0], s0[1],
            put_px(scene_base_bg(knobs, s0[0], s0[1]), s0[3], True,
                   dither, s0[0], s0[1], gamma), 0)
    else:
        add("checker_bright", 30, 30, checker(30, 30), 0)
        add("checker_dark", 100, 30, checker(100, 30), 0)
        add("star_add", s0[0], s0[1],
            put_px(checker(s0[0], s0[1]), s0[3], True,
                   dither, s0[0], s0[1], gamma), 0)

    # --- the 2D quads (blends over the FULL background: sky + stars) ---
    # v39: BOTH GL paths do the blend in exact u32 algebra — the legacy
    # 8-bit shader (convex +128+dth >> 8, additive round/trunc per the
    # knob) and the v38 linear-light LUT pair — every FLAT blend is exact
    # on either tier, and a==255 direct writes (the 3D quads) always were.
    flat_rgba = mod_color(0x22AA44FF, 0xFFFFFFFF)      # (33,169,67) a=254
    ftol = 0
    add("flat_interior", 112, 140,
        put_px(base_bg(knobs, frame, 112, 140), flat_rgba, False, dither, 112, 140, gamma), ftol)
    glow_rgba = mod_color(0x4060C0FF, 0xFFFFFFFF)
    add("additive_over_flat", 112, 112,
        put_px(put_px(base_bg(knobs, frame, 112, 112), flat_rgba, False, dither, 112, 112, gamma),
               glow_rgba, True, dither, 112, 112, gamma), ftol)
    alpha_rgba = mod_color(0x22AA44FF, 0xFFFFFF80)     # alpha 127
    add("alpha128_over_bg", 400, 304,
        put_px(base_bg(knobs, frame, 400, 304), alpha_rgba, False, dither, 400, 304, gamma), ftol)
    noisy_rgba = mod_color(0xEEDD66FF, 0xFFFFFFFF)
    # pattern 2: h = (x*7+y*13)&7 < 4 darkens — sRGB *0x70>>8, or the
    # light-space darkenLin through the LUT pair under gamma (exact both)
    def noisy_px(x, y):
        h = (x * 7 + y * 13) & 7
        c = noisy_rgba
        if h < 4:
            if gamma:
                c = darken_lin(c, 0x70)
            else:
                c = ((((c >> 24) & 0xFF) * 0x70 >> 8) << 24) | \
                    ((((c >> 16) & 0xFF) * 0x70 >> 8) << 16) | \
                    ((((c >> 8) & 0xFF) * 0x70 >> 8) << 8) | (c & 0xFF)
        return put_px(base_bg(knobs, frame, x, y), c, False, dither, x, y, gamma)
    nx, ny = 300, 108   # h=0: darkened
    add("noise_darkened", nx, ny, noisy_px(nx, ny), ftol)
    nx2, ny2 = 302, 108  # h=6: crisp
    add("noise_crisp", nx2, ny2, noisy_px(nx2, ny2), ftol)

    # --- the 3D quads: near (fwd ~8157, z 255) then far (fwd ~16256, z 509) ---
    quad = [(-1600, 0, -1600), (1600, 0, -1600), (1600, 0, 1600)]
    near_tri1 = draw3d_tri(quad, -32 * 256, 0x66AAFFFF, zmode)
    near_tri2 = draw3d_tri([quad[0], quad[2], (-1600, 0, 1600)], -32 * 256, 0x66AAFFFF, zmode)
    far_tri1 = draw3d_tri(quad, 0, 0xFFAA44FF, zmode)
    far_tri2 = draw3d_tri([quad[0], quad[2], (-1600, 0, 1600)], 0, 0xFFAA44FF, zmode)
    near_col = ((near_tri1[0][2] >> 24) & 0xFF, (near_tri1[0][2] >> 16) & 0xFF,
                (near_tri1[0][2] >> 8) & 0xFF)
    far_col = ((far_tri1[0][2] >> 24) & 0xFF, (far_tri1[0][2] >> 16) & 0xFF,
               (far_tri1[0][2] >> 8) & 0xFF)
    # painter mode: far paints over near in the overlap; z: far rejected
    overlap_col = far_col if not zmode else near_col
    add("overlap_3d", 256, 256, overlap_col, 0)
    add("near_only_3d", 210, 210, near_col, 0)
    # the HUD dot (a=254 blend over whatever is under it)
    hud_rgba = mod_color(0xFF00FFFF, 0xFFFFFFFF)
    add("hud_over_3d", 243, 243,
        put_px(overlap_col, hud_rgba, False, dither, 243, 243, gamma), ftol)

    # --- the moving dot: x = 40 + 16*f, covered [dx-8 .. dx+6] x [440..454] ---
    dx = 40 + 16 * frame
    dot_rgba = mod_color(0xFFFFFFFF, 0xFFFFFFFF)   # (254,254,254) a=254
    add("dot_current", dx, 448,
        put_px(base_bg(knobs, frame, dx, 448), dot_rgba, False, dither, dx, 448, gamma), ftol)
    if frame >= 4:
        add("dot_vacated_f1", 56, 448, base_bg(knobs, frame, 56, 448), 0)

    return P

# ---------------- the gradient probes (the tolerance class) ----------------
# The GRAD quad at (416,128), screen verts TL(384,96) TR(447,96) BR(447,159)
# BL(384,159). The compiler's fan bake (verified against the engine's own
# manifest): tri1 (TL,TR,BR) carries (fill, mid, grad); tri2 (TL,BR,BL)
# carries (fill, mid, grad) — the per-tri planes differ across the shared
# diagonal y = x-288 (the boundary pixel is the fill-rule class, never
# probed). Colors are the MODULATED vertex colors (chanMul 255); the
# interpolated value rounds (clampChan) then putPx-blends a=254 over the
# base background.
FILL_M = tuple(chan_mul(c, 255) for c in (0x33, 0x66, 0xCC))
MID_M = tuple(chan_mul(c, 255) for c in (0x80, 0x66, 0x7F))
GRAD_M = tuple(chan_mul(c, 255) for c in (0xCC, 0x66, 0x33))

def gradient_px(knobs, frame, x, y):
    px, py = x + 0.5, y + 0.5
    if py < px - 288:   # upper-right: tri1 (TL, TR, BR)
        verts = [(384.0, 96.0, FILL_M), (447.0, 96.0, MID_M), (447.0, 159.0, GRAD_M)]
    else:               # lower-left: tri2 (TL, BR, BL)
        verts = [(384.0, 96.0, FILL_M), (447.0, 159.0, MID_M), (384.0, 159.0, GRAD_M)]
    (x0, y0, c0), (x1, y1, c1), (x2, y2, c2) = verts
    det = (y1 - y2) * (x0 - x2) + (x2 - x1) * (y0 - y2)
    l0 = ((y1 - y2) * (px - x2) + (x2 - x1) * (py - y2)) / det
    l1 = ((y2 - y0) * (px - x2) + (x0 - x2) * (py - y2)) / det
    l2 = 1.0 - l0 - l1
    dither = bool(knobs & 4)
    gamma = bool(knobs & 16)
    if gamma:
        # v38: RGB interpolates in LINEAR light (the S2L-converted codes
        # ride the vertices), clampChan16-rounds (+BAYER_G in Q16.16
        # linear units under the dither knob) and L2S-encodes to the
        # per-pixel code; alpha stays coverage (254 constant here).
        # The engine's Q16.16 integer ladder drifts +/-1 around this f64
        # plane — the residual the tolerance covers (the L2S encode
        # absorbs most of it: ~257 linear units per output LSB).
        bo = BAYER_M[(x & 3) | ((y & 3) << 2)] * 4096 - 30720 if dither else 0
        rgb = []
        for ch in range(3):
            lin = l0 * S2L[c0[ch]] + l1 * S2L[c1[ch]] + l2 * S2L[c2[ch]]
            idx16 = min(65535, max(0, int(math.floor(lin + bo / 65536.0 + 0.5))))
            rgb.append(L2S[idx16])
    else:
        rgb = tuple(min(255, max(0, round(l0 * c0[ch] + l1 * c1[ch] + l2 * c2[ch]))) for ch in range(3))
    rgba = (rgb[0] << 24) | (rgb[1] << 16) | (rgb[2] << 8) | 254
    return put_px(base_bg(knobs, frame, x, y), rgba, False, dither, x, y, gamma)

def gradient_probes(knobs, frame):
    P = []
    vig = bool(knobs & 8)
    dither = bool(knobs & 4)
    gamma = bool(knobs & 16)
    for label, (x, y) in {"grad_tr_region": (436, 112), "grad_bl_region": (400, 124)}.items():
        rgb = gradient_px(knobs, frame, x, y)
        if vig:
            f = vig_factor(x, y)
            rgb = tuple((c * f) >> 8 for c in rgb)
        # the shader replicates the gradient BAYER_G dither and (v39) the
        # putPx blend dither on BOTH paths — the only residual left is the
        # f32-vs-Q16.16 interpolation class (+/-1) -> tol 1.
        tol = 1
        P.append(dict(label=label, x=x, y=y, rgba=list(rgb), tol=tol, frame=frame))
    return P

# ---------------- emit ----------------

if __name__ == "__main__":
    # the fill-rule boundary segments: the fan diagonals of MULTI-COLOR
    # fans (the grad quad is the only one in the fixture — every other
    # fan carries one color per tri, so the shared edge cannot diverge).
    # The CPU's top-left rule and the GPU's fill convention may give these
    # pixels to different tris; the gate counts them as their own class.
    out = {
        "boundaries": [[384, 96, 447, 159]],
        "A_f1": probe_values(0, 1) + gradient_probes(0, 1),
        "A_f4": probe_values(0, 4) + gradient_probes(0, 4),
        "B_f1": probe_values(1, 1) + gradient_probes(1, 1),
        "C_f1": probe_values(2 | 4 | 8, 1) + gradient_probes(2 | 4 | 8, 1),
        # v38: the gamma tier — E = the knob alone (checker clear), F = the
        # full composition (dusk sky + dither + vignette + gamma). The flat
        # blend probes demand tol 0; the gradient probes stay the
        # interpolation class.
        "E_f1": probe_values(16, 1) + gradient_probes(16, 1),
        "E_f4": probe_values(16, 4) + gradient_probes(16, 4),
        "F_f1": probe_values(2 | 4 | 8 | 16, 1) + gradient_probes(2 | 4 | 8 | 16, 1),
    }
    json.dump(out, sys.stdout, indent=1)
    n = sum(len(v) for k, v in out.items() if k != "boundaries")
    print(f"\n# {n} probes across 7 configs + the boundary segments", file=sys.stderr)

#!/usr/bin/env python3
"""probe_clip_calc.py — the v64 clip-driving GPU-leg derivation instrument.

Mirrors the EXACT draw3dit projection algebra (proj0 in the wgpu host:
mul256 = floor via arithmetic shift, divF = trunc, hw = (96/2)<<8, camera
(0,-100,0) yaw 0 pitch 0) and the vs_mesh UV path (bilinear over the
containing triangle, the ATLS rect, NEAREST over the 8x8 quadrant page)
to derive every probe pin's expected texel for gpu_probe_clip.lila.

THE POSE MODEL (the cart's documented recipe, all-exact at the probed
frames — translations pure fixed lerp, rotations nlerp of identical or
exact-unit quats):
  f1  t=0.0  k=0 a=0.0   T=(0,0,0)    R=I          -> the bind pose
  f3  t=0.5  k=0 a=0.5   T=(16,0,0)   R=I          -> the mid-span lerp
  f5  t=1.0  k=1 a=0.0   T=(32,0,0)   R=I          -> key 1 (the apex)
  f9  t=2.0  k=1 a=1.0   T=(0,0,0)    R=180deg-Y   -> key 2 (the spin)
  f10 t=2.25 k=1 a=1.0   (the HOLD — byte-identical pose to f9)

The skinned vert = R * bind + T for quad A (S0 = M0) and
R * bind + T + (0,2,0)-cancelled for quad B (S1 = M1 * IBM1 = M0's R).
"""

import struct

W = 96
H = 96
CAMX, CAMY, CAMZ = 0, -100 * 256, 0
HW = (W // 2) << 8
HH = (H // 2) << 8

# the fixture geometry (Q24.8 world cells; the glb's even integers)
BIND = [
    (16, 0, -32), (48, 0, -32), (48, 0, 32), (16, 0, 32),      # quad A
    (-48, 0, -32), (-16, 0, -32), (-16, 0, -8), (-48, 0, -8),  # quad B
]
TRIS = [(0, 1, 2), (0, 2, 3), (4, 5, 6), (4, 6, 7)]

# the hand UVs (RAW 0..65535): A the quadrant mapping, B solid blue
A_UV = [(0, 65535), (65535, 65535), (65535, 0), (0, 0)]
B_UV = [(0, 65535), (16383, 65535), (16383, 49151), (0, 49151)]
UVS = A_UV + B_UV

# the tex8.ppm 8x8 quadrant page (the ATLS rect of #tex0 = the full page)
PAGE = [["red", "green"], ["blue", "white"]]  # [v-half][u-half]


def proj0(wx, wy, wz):
    """the exact draw3di projection (yaw=pitch=0 fast path)."""
    right = wx - CAMX
    up = wz - CAMZ
    fwd = wy - CAMY
    a = (right * HW) >> 8                     # mul256 (floor, arith shift)
    sxf = HW + _trunc_div(a * 256, fwd)       # divF (trunc toward 0)
    sx = sxf >> 8
    b = (up * HW) >> 8
    syf = HH - _trunc_div(b * 256, fwd)
    sy = syf >> 8
    return sx, sy


def _trunc_div(n, d):
    q = abs(n) // abs(d)
    return q if (n >= 0) == (d >= 0) else -q


def pose(frame):
    """(T, spin) for the probed frames — the cart's exact algebra."""
    if frame == 1:
        return (0, 0, 0), False
    if frame == 3:
        return (16, 0, 0), False
    if frame == 5:
        return (32, 0, 0), False
    if frame in (9, 10):
        return (0, 0, 0), True
    raise ValueError(frame)


def world_verts(frame):
    (tx, ty, tz), spin = pose(frame)
    out = []
    for (x, y, z) in BIND:
        if spin:
            x, z = -x, -z          # S = Rot180Y (diag(-1, 1, -1)), T = 0
        out.append(((x + tx) * 256, (y + ty) * 256, (z + tz) * 256))
    return out


# the static control quad: hand arrays +/-16 at model (-100,60,-20)
# (fwd 160), the standard quadrant UVs — NEVER re-poses
STAT_MODEL = (-100 * 256, 60 * 256, -20 * 256)
STAT_BIND = [(-16, 0, -16), (16, 0, -16), (16, 0, 16), (-16, 0, 16)]
STAT_UV = [(0, 65535), (65535, 65535), (65535, 0), (0, 0)]
STAT_TRIS = [(0, 1, 2), (0, 2, 3)]


def screen_verts(frame):
    return [proj0(wx, wy, wz) for (wx, wy, wz) in world_verts(frame)]


def stat_screen_verts():
    return [
        proj0(x * 256 + STAT_MODEL[0], y * 256 + STAT_MODEL[1], z * 256 + STAT_MODEL[2])
        for (x, y, z) in STAT_BIND
    ]


def sample_texel(uv_u, uv_v):
    """the vs_mesh UV path: lu = u/65535 -> page texel via the full-page
    ATLS rect (0,0,8,8), NEAREST, ClampToEdge."""
    lu = uv_u / 65535.0
    lv = uv_v / 65535.0
    pxu = 0 + lu * 8
    pyv = 0 + lv * 8
    tu = min(7, max(0, int(pxu // 1)))
    tv = min(7, max(0, int(pyv // 1)))
    return PAGE[tv // 4][tu // 4], (tu, tv)


def probe(frame, px, py):
    """expected color name at screen (px, py): find the containing tri
    (the clip mesh OR the static control), barycentric-interp the UVs
    (the GPU's piecewise-linear path), sample."""
    sv = screen_verts(frame)
    for (i0, i1, i2) in TRIS:
        c = _bary(sv[i0], sv[i1], sv[i2], (px, py))
        if c is None:
            continue
        return _sample_tri(c, UVS[i0], UVS[i1], UVS[i2])
    ssv = stat_screen_verts()
    for (i0, i1, i2) in STAT_TRIS:
        c = _bary(ssv[i0], ssv[i1], ssv[i2], (px, py))
        if c is None:
            continue
        return _sample_tri(c, STAT_UV[i0], STAT_UV[i1], STAT_UV[i2])
    return "background", None, None


def _sample_tri(c, uv0, uv1, uv2):
    (a, b, g) = c
    u = a * uv0[0] + b * uv1[0] + g * uv2[0]
    v = a * uv0[1] + b * uv1[1] + g * uv2[1]
    name, texel = sample_texel(u, v)
    return name, texel, (round(u), round(v))


def _bary(p0, p1, p2, q):
    (x0, y0), (x1, y1), (x2, y2) = p0, p1, p2
    d = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)
    if d == 0:
        return None
    a = ((x1 - q[0]) * (y2 - q[1]) - (x2 - q[0]) * (y1 - q[1])) / d
    b = ((x2 - q[0]) * (y0 - q[1]) - (x0 - q[0]) * (y2 - q[1])) / d
    g = ((x0 - q[0]) * (y1 - q[1]) - (x1 - q[0]) * (y0 - q[1])) / d
    eps = -1e-9
    if a < eps or b < eps or g < eps:
        return None
    return (a, b, g)


def main():
    print("== screen verts per probed frame (the exact proj0) ==")
    for fr in (1, 3, 5, 9):
        sv = screen_verts(fr)
        xs = [p[0] for p in sv]
        ys = [p[1] for p in sv]
        print(f"f{fr}: A x[{min(xs[0:4])},{max(xs[0:4])}] "
              f"y[{min(ys[0:4])},{max(ys[0:4])}] | "
              f"B x[{min(xs[4:8])},{max(xs[4:8])}] y[{min(ys[4:8])},{max(ys[4:8])}]")
        print(f"      verts: {sv}")

    print()
    print("== THE PIN TABLE (frame, x, y) -> expected ==")
    pins = [
        ("C1  f1 A TL red",        1, 58, 35),
        ("C2  f1 A TR green",      1, 68, 35),
        ("C3  f1 A BL blue",       1, 58, 60),
        ("C4  f1 A BR white",      1, 68, 60),
        ("C5  f1 B solid blue",    1, 32, 57),
        ("C6  f1 static TL red",   1, 15, 51),
        ("C7  f1 static BR white", 1, 20, 56),
        ("BG1 f1 center bg",       1, 46, 40),
        ("C8  f3 A moved-in",      3, 75, 40),
        ("C9  f3 A vacated bg",    3, 58, 40),
        ("C10 f5 A moved-in",      5, 82, 40),
        ("C11 f5 B rides (blue)",  5, 48, 56),
        ("C12 f9 A moved-in",      9, 31, 40),
        ("C13 f9 B moved-in",      9, 66, 35),
        ("C14 f9 B vacated bg",    9, 48, 56),
        ("C15 f9 A vacated bg",    9, 82, 40),
        ("C16 f9 static held",     9, 15, 51),
        ("BG2 f9 no-bleed bg",     9, 46, 40),
    ]
    for (name, fr, x, y) in pins:
        col, texel, uv = probe(fr, x, y)
        print(f"{name:26s} ({x:2d},{y:2d}) -> {col:10s} texel={texel} uv={uv}")

    print()
    print("== the static control (model -100,60,-20; +/-16) ==")
    ssv = stat_screen_verts()
    print(f"screen verts: {ssv}")
    for (x, y) in [(15, 51), (20, 56), (15, 56), (20, 51)]:
        print(f"  static ({x},{y}) -> {probe(1, x, y)[0]}")


if __name__ == "__main__":
    main()

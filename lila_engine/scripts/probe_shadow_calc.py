#!/usr/bin/env python3
"""gpu_probe_shadow derivation — the v35 one-cascade instrument.

Replicates, EXACTLY:
  1. the camera projection (draw3diImpl's integer algebra: mul256=floor,
     divF=trunc — the probe_mesh_calc lineage, generalized to this
     fixture's camera at (-300,-100,40) yaw0 pitch0: right=dx, fwd=dy,
     up=dz — every trig term exact);
  2. the HOST's light rig (Rust light_rig in f64: the engine's fixed v16
     sun, the look-at basis, the column-major ortho +-512 map);
  3. the shadow test (the wall point's ray toward the sun vs the caster's
     plane patch — the exact geometry the depth map encodes);
  4. the GPU lit path (fs_mesh_lit: derivative normal -> camera flip ->
     ndl = 256*max(0,cos); lit_c = min(AMB+SUN*ndl*shadow,256)/256;
     final byte = round(min(tb*m>>8,255) * lit_c) — the chan_mul doctrine);
  5. the ENGINE's oracle path (render3d.faceLight's INTEGER math for the
     oracle-control quad: the local-vert cross, the yaw rotation (identity
     at yaw 0), ndl = trunc(dot(n,L)/|n|) clamped, then the drawlist
     expansion's chan mul).

Then picks the probe pixels with margins (>=4 world units from every
region boundary; every pick re-verified by inverting the pixel center back
to world space) and emits the expectations run_probe_shadow pins.

The v35 constants (re-declared on purpose, the two-implementation pin):
SUN=(-207,124,84) Q24.8, |L|=sqrt(65281); AMB=(116,106,102);
SUNC=(140,114,60); SHADOW_HALF=512; SHADOW_RES=1024 (1 texel = 1 world
unit); BIAS=3/1024.
"""
import math

# ---------------- the fixture (gpu_probe_shadow.lila, pinned verbatim) -------
CAM = (-300, -100, 40)          # yaw 0 pitch 0
WALL = dict(x=-100, y0=100, y1=300, z0=0, z1=160, tex=0)   # receiver
CAST_BASE = 220                 # cy at frame 1 (world y in [cy-40, cy+40])
CAST = dict(x=-200, hy=40, hz=40, z0=40, z1=120)           # caster
ORAC = dict(x=-140, y0=230, y1=290, z0=100, z1=140, rgba=0xC04080FF)
SLIDE = 36                      # +36/frame from frame 5, ping-pong [220,292]
W = H = 96

SUN = (-207, 124, 84)        # Q24.8 ints (faceLight integer path)
SUNF = (-207.0, 124.0, 84.0)  # the f64 copy for the rig math
AMB = (116, 106, 102)         # ints (faceLight); floats OK in the GPU path
SUNC = (140, 114, 60)
SHADOW_HALF = 512.0
SHADOW_RES = 1024
BIAS = 3.0 / 1024.0

# tex8.ppm quadrants: (tx<4?, ty<4?) -> rgba
QUAD = {(False, False): (255, 0, 0),      # TL red   (tx<4,  ty<4)
        (True,  False): (0, 255, 0),      # TR green (tx>=4, ty<4)
        (False, True):  (0, 0, 255),      # BL blue  (tx<4,  ty>=4)
        (True,  True):  (255, 255, 255)}  # BR white

# ---------------- 1. the camera projection (exact integer algebra) ----------
def mul256(a, b):
    r = a * b
    return (r >> 8) if r >= 0 else -(((-r) + 255) >> 8)  # floor(a*b/256)

def proj_right_fwd_up(wx, wy, wz):
    # camera yaw0 pitch0: right = wx-camx, fwd = wy-camy, up = wz-camz (Q24.8)
    return ((wx - CAM[0]) * 256, (wy - CAM[1]) * 256, (wz - CAM[2]) * 256)

def screen_px(wx, wy, wz):
    right, fwd, up = proj_right_fwd_up(wx, wy, wz)
    hw = (W // 2) << 8
    hh = (H // 2) << 8
    sxf = hw + math.trunc(mul256(right, hw) * 256 / fwd)   # divF(mul256(..))
    syf = hh - math.trunc(mul256(up, hw) * 256 / fwd)
    return (math.floor(sxf / 256), math.floor(syf / 256))

def screen_q(wx, wy, wz):
    """the exact Q24.8 screen position (pre-floor) — for center inversions"""
    right, fwd, up = proj_right_fwd_up(wx, wy, wz)
    hw = (W // 2) << 8
    hh = (H // 2) << 8
    sxf = hw + math.trunc(mul256(right, hw) * 256 / fwd)
    syf = hh - math.trunc(mul256(up, hw) * 256 / fwd)
    return (sxf / 256.0, syf / 256.0)

def wall_world_at_pixel(px, py):
    """invert the pixel CENTER to the wall plane's world (y,z) — the
    sightline from the camera through ((px+.5),(py+.5)) hits x=WALL['x'];
    `right` is CONSTANT on the wall (all verts share x), so fwd follows
    from the horizontal equation, then up from the vertical. The divF
    truncation is sub-pixel slop — margins absorb it."""
    right = (WALL["x"] - CAM[0]) * 256            # Q24.8, constant
    hw = (W // 2) << 8
    hh = (H // 2) << 8
    sxf = (px + 0.5) * 256.0
    M = mul256(right, hw)                         # the constant horizontal numer.
    fwd = M * 256.0 / (sxf - hw)
    y = fwd / 256.0 + CAM[1]
    syf = (py + 0.5) * 256.0
    N = (hh - syf) * fwd / 256.0                  # = mul256(up, hw)
    up = N * 256.0 / hw                           # undo mul256's /256
    z = up / 256.0 + CAM[2]
    return (y, z)

# ---------------- 2. the light rig (Rust light_rig in f64) ------------------
def light_rig():
    l = math.sqrt(SUNF[0]**2 + SUNF[1]**2 + SUNF[2]**2)
    L = (SUNF[0]/l, SUNF[1]/l, SUNF[2]/l)       # surface -> sun (unit)
    fwd = (-L[0], -L[1], -L[2])                 # the light looks along -L
    # right = normalize(cross(world_up=(0,0,1), fwd))
    cx, cy_, cz = -fwd[1], fwd[0], 0.0
    cl = math.sqrt(cx*cx + cy_*cy_ + cz*cz)
    r = (cx/cl, cy_/cl, cz/cl)
    u = (fwd[1]*r[2] - fwd[2]*r[1],
         fwd[2]*r[0] - fwd[0]*r[2],
         fwd[0]*r[1] - fwd[1]*r[0])
    return L, r, u, fwd

L_UNIT, R_AXIS, U_AXIS, F_AXIS = light_rig()
LEN = math.sqrt(SUNF[0]**2 + SUNF[1]**2 + SUNF[2]**2)

def light_ls(p):
    """world -> light-space xyz (dot with the rig axes; origin-centered)"""
    return (p[0]*R_AXIS[0] + p[1]*R_AXIS[1] + p[2]*R_AXIS[2],
            p[0]*U_AXIS[0] + p[1]*U_AXIS[1] + p[2]*U_AXIS[2],
            p[0]*F_AXIS[0] + p[1]*F_AXIS[1] + p[2]*F_AXIS[2])

# ---------------- 3. the shadow test (the exact geometry) -------------------
def caster_y_range(cy):
    return (cy - CAST["hy"], cy + CAST["hy"])

def shadowed_on_wall(y, z, cy):
    """Is the wall point (y,z) inside the caster's projected shadow?
    The ray from (WALL.x, y, z) toward the sun hits the caster's plane
    x=CAST.x at (y_hit, z_hit); shadowed iff the hit is inside the patch.
    (Exactly what the depth map encodes; margins handle the 1-texel
    quantization — verify() enforces >=4 world-unit clearance.)"""
    t = (WALL.x - CAST.x) / L_UNIT[0]        # >0: toward the sun (-X)
    y_hit = y + t * L_UNIT[1]
    z_hit = z + t * L_UNIT[2]
    lo, hi = caster_y_range(cy)
    return (lo <= y_hit <= hi) and (CAST["z0"] <= z_hit <= CAST["z1"])

# ---------------- 4. the GPU lit path (fs_mesh_lit) -------------------------
def chan_mul(va, ca):
    return min((va * ca) >> 8, 255)

def gpu_lit_channels(normal, shadow):
    cos = max(0.0, normal[0]*L_UNIT[0] + normal[1]*L_UNIT[1] + normal[2]*L_UNIT[2])
    ndl = cos * 256.0
    out = []
    for i in range(3):
        out.append(min(float(AMB[i]) + float(SUNC[i]) * ndl * shadow / 256.0, 256.0) / 256.0)
    return out

def gpu_final_byte(texel_c, mod_c, lit_c):
    # byte = round(chan_mul(texel, mod) * lit_c)   (unorm quantization)
    return int(round(chan_mul(texel_c, mod_c) * lit_c))

def wall_texel(y, z):
    """the wall's uv -> tex8 quadrant at world (y,z). u linear in y over
    [100,300] (v0@y=100 u=0, v1@y=300 u=65535). v: the fixture's verts map
    z=160 (high) to uv_v=0 — the texture's TOP row — so v_norm counts DOWN
    from the top: v = (z1 - z)/(z1 - z0). (The first draft had this
    unflipped; the probe's first run caught it — S1's pixel came back GREEN
    LIT, the flipped-table answer, exactly.)"""
    u = (y - WALL["y0"]) / (WALL["y1"] - WALL["y0"])
    v = (WALL["z1"] - z) / (WALL["z1"] - WALL["z0"])
    tx = min(7, math.floor(u * 8))
    ty = min(7, math.floor(v * 8))
    return QUAD[(tx >= 4, ty >= 4)]

# ---------------- 5. the ENGINE oracle path (faceLight, integer) ------------
def face_light_integer(verts, idx, yaw):
    """render3d.faceLight's exact integer math for one tri. verts: local
    Q24.8 i32 (x,y,z); idx: the tri's vertex indices (a,b,c)."""
    a, b, cc = (verts[idx[0]], verts[idx[1]], verts[idx[2]])
    ux, uy, uz = b[0]-a[0], b[1]-a[1], b[2]-a[2]
    vx, vy, vz = cc[0]-a[0], cc[1]-a[1], cc[2]-a[2]
    nx, ny, nz = uy*vz - uz*vy, uz*vx - ux*vz, ux*vy - uy*vx
    m = max(abs(nx), abs(ny), abs(nz))
    if m == 0:
        return AMB
    if m > (1 << 20):
        bl = m.bit_length()
        sh = bl - 21
        nx >>= sh; ny >>= sh; nz >>= sh
    # model yaw rotation (yaw 0: msy=0, mcy=256 -> identity)
    msy, mcy = 0, 256
    wnx = mul256(nx, mcy) - mul256(ny, msy)
    wny = mul256(nx, msy) + mul256(ny, mcy)
    wnz = nz
    dot = wnx*SUN[0] + wny*SUN[1] + wnz*SUN[2]
    n2 = wnx*wnx + wny*wny + wnz*wnz
    norm = math.isqrt(n2)
    if norm == 0:
        return AMB
    ndl = dot // norm           # @divTrunc (values positive here)
    ndl = max(0, min(256, ndl))
    return (min(AMB[0] + ((SUNC[0] * ndl) >> 8), 256),
            min(AMB[1] + ((SUNC[1] * ndl) >> 8), 256),
            min(AMB[2] + ((SUNC[2] * ndl) >> 8), 256))

def oracle_row_color(verts, idx, yaw, rgba):
    """drawlist's expansion: per-channel min(base*lt>>8, 255), alpha kept"""
    lt = face_light_integer(verts, idx, yaw)
    br = min(((rgba >> 24) & 0xFF) * lt[0] >> 8, 255)
    bg = min(((rgba >> 16) & 0xFF) * lt[1] >> 8, 255)
    bb = min(((rgba >> 8) & 0xFF) * lt[2] >> 8, 255)
    al = rgba & 0xFF
    return (br, bg, bb, al)

# ---------------- verification + probe emission ------------------------------
def verify_geometry(cy):
    ok = True
    # (a) every quad's screen winding is camera-front (the draw3di cull:
    #     screen area < 0 for tri [0,1,2] with the FIXED idx [0,2,1])
    def area3(p0, p1, p2):
        return (p1[0]-p0[0])*(p2[1]-p0[1]) - (p2[0]-p0[0])*(p1[1]-p0[1])
    # local vert order in the cart: v0=(y-,z-) v1=(y+,z-) v2=(y+,z+) v3=(y-,z+)
    # (the wall at model translate; the caster/orac likewise)
    def quad_screen(x, my, mz, hy, hz):
        return [screen_px(x, my-hy, mz-hz), screen_px(x, my+hy, mz-hz),
                screen_px(x, my+hy, mz+hz), screen_px(x, my-hy, mz+hz)]
    wall_s = quad_screen(WALL["x"], 200, 80, 100, 80)
    cast_s = quad_screen(CAST["x"], cy, 80, 40, 40)
    orac_s = quad_screen(ORAC["x"], 260, 120, 30, 20)
    idx = [0, 2, 1, 0, 3, 2]
    for name, s in (("wall", wall_s), ("caster", cast_s), ("oracle", orac_s)):
        a0 = area3(s[idx[0]], s[idx[1]], s[idx[2]])
        a1 = area3(s[idx[3]], s[idx[4]], s[idx[5]])
        st = "OK " if (a0 < 0 and a1 < 0) else "CULLED!"
        if a0 >= 0 or a1 >= 0:
            ok = False
        print(f"  winding {name}: areas {a0},{a1} -> {st}")
    # (b) the light box: every relevant vertex inside +-SHADOW_HALF (margin)
    lo, hi = caster_y_range(cy)
    pts = [(WALL["x"], y, z) for y in (WALL["y0"], WALL["y1"])
           for z in (WALL["z0"], WALL["z1"])] + \
          [(CAST["x"], y, z) for y in (lo, hi) for z in (CAST["z0"], CAST["z1"])]
    for p in pts:
        ls = light_ls(p)
        if max(abs(ls[0]), abs(ls[1]), abs(ls[2])) > SHADOW_HALF - 20:
            print(f"  LIGHT BOX VIOLATION at {p}: ls={ls}")
            ok = False
    # (c) the caster's depth margin: the wall-to-caster light-space gap must
    # dwarf the bias (the acne guard)
    gap = abs(light_ls((CAST["x"], cy, 80))[2] - light_ls((WALL["x"], cy, 80))[2])
    print(f"  caster<->wall light-depth gap: {gap:.1f} world units "
          f"(bias = {BIAS*2*SHADOW_HALF:.1f} world units) -> "
          f"{'OK' if gap > 20 else 'TOO THIN'}")
    return ok

def margin_ok(y, z, cy, m=4.0):
    """the wall point is >= m world units from every shadow boundary"""
    t = (WALL["x"] - CAST["x"]) / L_UNIT[0]
    y_hit, z_hit = y + t*L_UNIT[1], z + t*L_UNIT[2]
    lo, hi = caster_y_range(cy)
    return all([lo + m <= y_hit <= hi - m or y_hit < lo - m or y_hit > hi + m,
                CAST["z0"] + m <= z_hit <= CAST["z1"] - m or z_hit < CAST["z0"] - m or z_hit > CAST["z1"] + m])

def pick(label, wy, wz, cy, want_shadow, want_normal=(-1, 0, 0), mod=255):
    """emit one probe: the screen pixel for wall world (wy,wz), the texel,
    the expected final bytes (lit or shadowed)"""
    px, py = screen_px(WALL["x"], wy, wz)
    # re-verify from the pixel CENTER (the fragment's actual world point)
    yc, zc = wall_world_at_pixel(px, py)
    if not margin_ok(yc, zc, cy):
        print(f"  !! {label}: pixel ({px},{py}) center ({yc:.1f},{zc:.1f}) "
              f"TOO CLOSE to a shadow boundary — widen the margin")
    texel = wall_texel(yc, zc)
    sh = 0.0 if want_shadow else 1.0   # shadow=0: the sun lobe drops
    lit = gpu_lit_channels(want_normal, sh)
    exp = tuple(gpu_final_byte(texel[i], mod, lit[i]) for i in range(3))
    q = "RED" if texel == (255,0,0) else "GREEN" if texel == (0,255,0) else \
        "BLUE" if texel == (0,0,255) else "WHITE"
    print(f"  S {label}: pixel ({px},{py}) world({yc:6.1f},{zc:5.1f}) {q:5s}"
          f" {'SHADOW' if want_shadow else 'LIT':6s} -> ({exp[0]:3d},{exp[1]:3d},{exp[2]:3d})")
    return (label, px, py, exp)

def main():
    print("=== the light rig (f64 replication of Rust light_rig) ===")
    print(f"  |SUN| = {LEN:.6f}   L_unit = ({L_UNIT[0]:.6f}, {L_UNIT[1]:.6f}, {L_UNIT[2]:.6f})")
    print(f"  right = ({R_AXIS[0]:.6f}, {R_AXIS[1]:.6f}, {R_AXIS[2]:.6f})")
    print(f"  up    = ({U_AXIS[0]:.6f}, {U_AXIS[1]:.6f}, {U_AXIS[2]:.6f})")
    print(f"  fwd   = ({F_AXIS[0]:.6f}, {F_AXIS[1]:.6f}, {F_AXIS[2]:.6f})")
    print(f"  wall normal (-1,0,0): cos = {L_UNIT[0]:.6f} -> ndl = {abs(L_UNIT[0])*256:.2f} Q8")

    print("=== geometry verification (f1: cy=220) ===")
    ok = verify_geometry(220)
    assert ok, "GEOMETRY FAILED — fix the fixture before probing"

    # ---------------- frame-1 probes (static; cy = 220) ----------------
    print("=== frame 1 probes (cy=220; shadow on the wall y in "
          f"[{220-40-59.9:.1f},{220+40-59.9:.1f}] z in [-0.6,79.4]) ===")
    probes = []
    # S1: LIT wall, WHITE quadrant (y>200 AND z>80 — outside the shadow's z)
    probes.append(pick("wall-lit-white", 260, 120, 220, False))
    # S2: SHADOW deep (y in [120,160], z in [10,70]; RED quadrant top-left)
    probes.append(pick("wall-shadow-deep", 140, 60, 220, True))
    # S3: SHADOW second point (the f5 VACATED probe's twin — same pixel
    #     probed again at f5 where it must be LIT)
    probes.append(pick("wall-shadow-2", 150, 40, 220, True))
    # S4: the offset discriminator: inside the caster's y-projection but
    #     ABOVE its z-range -> LIT (catches a z-less light basis)
    probes.append(pick("wall-offset-z-out", 160, 120, 220, False))
    # S5: the caster's visible face is FRONTLIT — the camera at -X sees the
    # -X face and the sun is at -X (my first draft called this backlit: a
    # fixture-design error). The ndl clamp is NOT probed (no backlit
    # surface exists in this scene) — the not-claimed list.
    # Picked OFF the u=v=0.5 texel corner: world (y=240, z=100) -> GREEN.
    cs = screen_px(CAST["x"], 240, 100)
    lit_f = gpu_lit_channels((-1, 0, 0), 1.0)  # frontlit, not self-shadowed
    expc = tuple(gpu_final_byte(0 if i != 1 else 255, 255, lit_f[i]) for i in range(3))
    print(f"  S caster-frontlit: pixel {cs} GREEN lit -> ({expc[0]},{expc[1]},{expc[2]})")
    probes.append(("caster-frontlit", cs[0], cs[1], expc))
    # S6: the oracle control — the ENGINE's integer flat Lambert
    orac_verts = [(0, -30*256, -20*256), (0, 30*256, -20*256),
                  (0, 30*256, 20*256), (0, -30*256, 20*256)]
    oc = oracle_row_color(orac_verts, [0, 2, 1], 0, ORAC["rgba"])
    os_ = screen_px(ORAC["x"], 260, 120)
    print(f"  S oracle-control: pixel {os_} xFaceLight-lit rgba -> {oc}")
    probes.append(("oracle-control", os_[0], os_[1], oc))
    # S7: background (the clear color)
    print("  S background: (5,5) -> (10,14,24)")
    probes.append(("background", 5, 5, (10, 14, 24)))

    # the contrast assert (the readable-direction doctrine): the lit lobe
    # must dominate the ambient by >100/256 on R for the red channel
    lit_r = gpu_lit_channels((-1, 0, 0), 1.0)[0]
    amb_r = gpu_lit_channels((-1, 0, 0), 0.0)[0]
    print(f"  contrast: lr_lit={lit_r:.4f} lr_shadow={amb_r:.4f} "
          f"delta={(lit_r-amb_r)*256:.1f}/256 -> {'OK' if (lit_r-amb_r)*256 > 100 else 'WEAK'}")

    # ---------------- f6 probes (frame 5: the ONE slide, cy = 220+36=256;
    # the camera is STILL static — the spin starts at frame 7) -------------
    print("=== f6 probes (cy=256; shadow y in "
          f"[{256-40-59.9:.1f},{256+40-59.9:.1f}]) ===")
    # the MOVED-SHADOW catch: the new band [200.1,236.1] must be SHADOWED
    probes.append(pick("wall-shadow-moved", 218, 40, 256, True))
    # the VACATED catch: the f1 band [120.1,156.1] must now be LIT — the
    # same pixels S2/S3 covered at f1 (a frozen map shows them shadowed)
    probes.append(pick("wall-vacated-1", 140, 60, 256, False))
    probes.append(pick("wall-vacated-2", 150, 40, 256, False))
    # caster S5 re-check at f6 (the caster moved +36: (240,100) stays on it,
    # u = (240-216)/80 = 0.3 -> tx 2, v = 0.25 -> GREEN, backlit ambient)
    c6 = screen_px(CAST["x"], 240, 100)
    print(f"  (caster probe stays valid at f6: pixel {c6} — the caster moved +36 but "
          "(240,100) is inside [216,296]x[40,120])")

    print("=== feed expectations (the probe's non-vacuity asserts) ===")
    print("  mesh_count=3, mesh_batches=3 (wall/cast/orac keys distinct)")
    print("  texturable draws=2 (wall+cast, tex 0) -> shadow_draws=2, "
          "mesh_gpu_draws=2; oracle rows=6 (the control's 2 tris x 3)")
    print("  shadow_updates: f1=1 (initial), f2..f5=0 (fully static), "
          "f6=1 (the ONE slide), f7=0 (static again), f8=0 (the camera "
          "SPINS at frame 7 — the signature EXCLUDES the camera)")
    print()
    print("PROBES (label, px, py, (r,g,b)):")
    for p in probes:
        print(f"  {p[0]:20s} ({p[1]:2d},{p[2]:2d}) {p[3]}")

if __name__ == "__main__":
    main()

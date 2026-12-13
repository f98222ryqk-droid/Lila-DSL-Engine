#!/usr/bin/env python3
"""gpu_probe_skin projection calculator — the v34 animated-geometry fixture.

Replicates draw3diImpl's exact integer algebra (mul256=floor(a*b/256),
divF=trunc(a*256/b), >>8=floor) AND the rig's identity-quat skinv chain
(zero-axis quat_aa -> identity; m4qt -> pure translation; skinv ->
bind + (DX,0,0), exact Q24.8 addition) to derive the rig quad's screen
geometry at frame 1 (DX=0) and frame 4 (DX=48), the static control quad's
position (model (-90,60,0) -> fwd 160), and the probe pixels."""
import math

def mul256(a, b):
    r = a * b
    return (r >> 8) if r >= 0 else -(((-r) + 255) >> 8)  # arithmetic shift = floor

def proj(right, up, fwd, w, h):
    hw = (w // 2) << 8
    hh = (h // 2) << 8
    a = mul256(right, hw)
    sxf = hw + math.trunc(a * 256 / fwd)
    sx = math.floor(sxf / 256)
    b = mul256(up, hw)
    syf = hh - math.trunc(b * 256 / fwd)
    sy = math.floor(syf / 256)
    return sx, sy

W = H = 96
# camera (0,-100,0) yaw0 pitch0 LOCKED: right=wx, fwd=wy-camy, up=wz
def screen(wx, wy, wz):
    return proj(wx - 0, wz - 0, wy - (-100 * 256), W, H)

# the rig quad: bind verts (+-32, 0, +-32), posed vert = bind + (DX,0,0)
# (identity quats — skinv is exact integer addition; the calculator
# replicates the chain at full precision below as a cross-check)
def skinv_identity(bind_xyz, dx_cells):
    # wm0 = T(dx,0,0) (identity rotation, Q24.8): skinv = bind + dx
    return (bind_xyz[0] + dx_cells, bind_xyz[1], bind_xyz[2])

# m4qt/m4mul/skinv full replication (identity quats) — cross-checks the
# shortcut: build wm0 = T, lm = I, wm1 = wm0*lm, skinv through both
def m4_translation(tx, ty, tz):
    m = [0] * 16
    m[0] = m[5] = m[10] = 256
    m[12], m[13], m[14], m[15] = tx, ty, tz, 256
    return m

def m4_mul(a, b):
    out = [0] * 16
    for col in range(4):
        for row in range(4):
            acc = 0
            for k in range(4):
                acc += a[k * 4 + row] * b[col * 4 + k]
            out[col * 4 + row] = acc >> 8
    return out

def skin3(m, x, y, z):
    # verts = M * (x,y,z,1): row i = sum_k M[i][k]*p_k >> 8, + translation
    return (
        ((m[0] * x + m[4] * y + m[8] * z) >> 8) + m[12],
        ((m[1] * x + m[5] * y + m[9] * z) >> 8) + m[13],
        ((m[2] * x + m[6] * y + m[10] * z) >> 8) + m[14],
    )

BIND = [(-32, 0, -32), (32, 0, -32), (32, 0, 32), (-32, 0, 32)]  # BL BR TR TL (x, y, z)

def rig_quad(dx_world):
    dx = dx_world * 256  # Q24.8
    wm0 = m4_translation(dx, 0, 0)
    lm = m4_translation(0, 0, 0)
    wm1 = m4_mul(wm0, lm)
    verts = []
    for k, (bx, by, bz) in enumerate(BIND):
        bind_q = (bx * 256, by * 256, bz * 256)
        m = wm0 if k < 2 else wm1  # root verts through wm0, child through wm1
        got = skin3(m, *bind_q)
        want = skinv_identity(bind_q, dx)
        assert got == want, f"skinv chain mismatch at vert {k}: {got} vs {want}"
        verts.append(got)
    return verts

for frame, dx_world in [(1, 0), (4, 48)]:
    verts = rig_quad(dx_world)
    pts = [screen(x, y, z) for x, y, z in verts]
    print(f"=== rig frame {frame} (DX={dx_world}) ===")
    for name, p in zip(["BL", "BR", "TR", "TL"], pts):
        print(f"  {name}: {p}")
    x0 = min(p[0] for p in pts); x1 = max(p[0] for p in pts)
    y0 = min(p[1] for p in pts); y1 = max(p[1] for p in pts)
    print(f"  span x[{x0},{x1}] y[{y0},{y1}]")
    # texel at interior points: TL(0,0) TR(65535,0) BR(65535,65535) BL(0,65535)
    # TL is min-x min-y; u grows right, v grows down (texture top = v 0)
    qw = (x1 - x0) // 4
    qh = (y1 - y0) // 4
    for label, px, py in (
        [("TL", x0 + qw, y0 + qh),
         ("TR", x0 + 3 * qw, y0 + qh),
         ("BL", x0 + qw, y0 + 3 * qh),
         ("BR", x0 + 3 * qw, y0 + 3 * qh)]
    ):
        u = (px + 0.5 - x0) / (x1 - x0)
        v = (py + 0.5 - y0) / (y1 - y0)
        tx = min(7, math.floor(u * 8)); ty = min(7, math.floor(v * 8))
        quad = "TL-red" if tx < 4 and ty < 4 else "TR-green" if tx >= 4 and ty < 4 \
            else "BL-blue" if tx < 4 else "BR-white"
        print(f"  probe {label} ({px},{py}): u={u:.4f} v={v:.4f} texel({tx},{ty}) -> {quad}")

print("=== the static control (model (-90,60,0), fwd 160) ===")
pts = [screen(-90 * 256 + bx * 256, 60 * 256, bz * 256) for bx, _, bz in BIND]
for name, p in zip(["BL", "BR", "TR", "TL"], pts):
    print(f"  {name}: {p}")
x0 = min(p[0] for p in pts); x1 = max(p[0] for p in pts)
y0 = min(p[1] for p in pts); y1 = max(p[1] for p in pts)
print(f"  span x[{x0},{x1}] y[{y0},{y1}]")
for label, px, py in [
    ("static-center-left", x0 + (x1 - x0) // 4, (y0 + y1) // 2),
    ("static-center-right", x0 + 3 * (x1 - x0) // 4, (y0 + y1) // 2),
]:
    u = (px + 0.5 - x0) / (x1 - x0)
    v = (py + 0.5 - y0) / (y1 - y0)
    tx = min(7, math.floor(u * 8)); ty = min(7, math.floor(v * 8))
    quad = "TL-red" if tx < 4 and ty < 4 else "TR-green" if tx >= 4 and ty < 4 \
        else "BL-blue" if tx < 4 else "BR-white"
    print(f"  probe {label} ({px},{py}): u={u:.4f} v={v:.4f} texel({tx},{ty}) -> {quad}")

print("=== stale-proof check ===")
# frame 4 probe pixels must lie OUTSIDE frame 1's span (a stale cache
# renders the frozen pose there and the probe sees the old texel instead)
def span_of(dx_world):
    pts = [screen(x, y, z) for x, y, z in rig_quad(dx_world)]
    return (min(p[0] for p in pts), max(p[0] for p in pts))

f1x = span_of(0)
f4x = span_of(48)
print(f"  frame 1 x span {f1x}; frame 4 x span {f4x}")
print(f"  discriminating frame-4 probes: x > {f1x[1]} (outside the frozen pose)")
print(f"  vacated region (background at frame 4): x[{f1x[0]},{min(f1x[1], f4x[0] - 1)}] — probe its middle")
# the chosen frame-4 probes (TR/BR quadrant centers, x = f4x[0] + 3*(w//4))
f4_pts = [screen(x, y, z) for x, y, z in rig_quad(48)]
y0f = min(p[1] for p in f4_pts); y1f = max(p[1] for p in f4_pts)
for name, px, py in [("f4-TR", f4x[0] + 3 * (f4x[1] - f4x[0]) // 4, y0f + (y1f - y0f) // 4),
                     ("f4-BR", f4x[0] + 3 * (f4x[1] - f4x[0]) // 4, y0f + 3 * (y1f - y0f) // 4)]:
    u = (px + 0.5 - f4x[0]) / (f4x[1] - f4x[0])
    v = (py + 0.5 - y0f) / (y1f - y0f)
    tx = min(7, math.floor(u * 8)); ty = min(7, math.floor(v * 8))
    quad = "TL-red" if tx < 4 and ty < 4 else "TR-green" if tx >= 4 and ty < 4 \
        else "BL-blue" if tx < 4 else "BR-white"
    stale_proof = "YES" if px > f1x[1] else "NO — overlaps the frozen pose"
    print(f"  probe {name} ({px},{py}): texel({tx},{ty}) -> {quad} | stale-proof: {stale_proof}")
# the vacated probe: middle of the region frame 1 covered and frame 4 does not
vac_x0, vac_x1 = f1x[0], min(f1x[1], f4x[0] - 1)
vac_px = (vac_x0 + vac_x1) // 2
f1_pts = [screen(x, y, z) for x, y, z in rig_quad(0)]
y0v = min(p[1] for p in f1_pts); y1v = max(p[1] for p in f1_pts)
for name, px, py in [("f1-TL", f1x[0] + (f1x[1] - f1x[0]) // 4, y0v + (y1v - y0v) // 4),
                     ("f1-BL", f1x[0] + (f1x[1] - f1x[0]) // 4, y0v + 3 * (y1v - y0v) // 4)]:
    u = (px + 0.5 - f1x[0]) / (f1x[1] - f1x[0])
    v = (py + 0.5 - y0v) / (y1v - y0v)
    tx = min(7, math.floor(u * 8)); ty = min(7, math.floor(v * 8))
    quad = "TL-red" if tx < 4 and ty < 4 else "TR-green" if tx >= 4 and ty < 4 \
        else "BL-blue" if tx < 4 else "BR-white"
    print(f"  probe {name} ({px},{py}): texel({tx},{ty}) -> {quad} (frame 1)")
print(f"  vacated probe ({vac_px},{(y0v + y1v) // 2}): frame 4 must show BACKGROUND there")

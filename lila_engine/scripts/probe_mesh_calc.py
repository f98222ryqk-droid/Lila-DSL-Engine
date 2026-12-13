#!/usr/bin/env python3
"""gpu_probe_mesh projection calculator — replicates draw3diImpl's exact
integer algebra (mul256=floor(a*b/256), divF=trunc(a*256/b), >>8=floor)
to derive the fixture's screen-space geometry and pick probe pixels."""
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
# camera (0,-100,0) yaw0 pitch0: right=wx, fwd=wy-camy, up=wz
def screen(wx, wy, wz):
    return proj(wx - 0, wz - 0, wy - (-100), W, H)

print("=== near quad (model 0,0,0; verts ±48) ===")
q = [(-48,-48),(48,-48),(48,48),(-48,48)]
pts = [screen(x, 0, z) for x, z in q]
print("v0 BL:", pts[0], "v1 BR:", pts[1], "v2 TR:", pts[2], "v3 TL:", pts[3])
x0 = min(p[0] for p in pts); x1 = max(p[0] for p in pts)
y0 = min(p[1] for p in pts); y1 = max(p[1] for p in pts)
print(f"span x[{x0},{x1}] y[{y0},{y1}]")
# uv at pixel center: u = (px+0.5-x_v0)/(x1-x_v0) ... TL has uv(0,0) at (x0? v3 TL is min x, min y)
# v3 TL=(x0,y0) uv(0,0); v2 TR=(x1,y0) uv(65535,0); v1 BR=(x1,y1) uv(65535,65535); v0 BL=(x0,y1) uv(0,65535)
for label, px, py in [("TL", 30, 30), ("TR", 60, 30), ("BL", 30, 60), ("BR", 60, 60), ("center", 47, 48)]:
    u = (px + 0.5 - x0) / (x1 - x0)
    v = (py + 0.5 - y0) / (y1 - y0)
    tx = min(7, math.floor(u * 8)); ty = min(7, math.floor(v * 8))
    print(f"  near {label} ({px},{py}): u={u:.4f} v={v:.4f} -> texel ({tx},{ty}) quad={'TL' if tx<4 and ty<4 else 'TR' if tx>=4 and ty<4 else 'BL' if tx<4 else 'BR'}")

print("=== far quad (model 0,60,0; verts ±96) fwd=160 ===")
pts = [screen(x, 60, z) for x, z in [(-96,-96),(96,-96),(96,96),(-96,96)]]
print("BL TR:", pts[0], pts[2])
x0f = min(p[0] for p in pts); x1f = max(p[0] for p in pts)
y0f = min(p[1] for p in pts); y1f = max(p[1] for p in pts)
print(f"span x[{x0f},{x1f}] y[{y0f},{y1f}]")
# ring probe: outside near quad, inside far quad
for label, px, py in [("ring-left", 22, 48), ("ring-top", 48, 22), ("ring-right", 74, 48), ("ring-bot", 48, 74)]:
    u = (px + 0.5 - x0f) / (x1f - x0f)
    v = (py + 0.5 - y0f) / (y1f - y0f)
    tx = min(7, math.floor(u * 8)); ty = min(7, math.floor(v * 8))
    print(f"  far {label} ({px},{py}): u={u:.4f} v={v:.4f} -> texel ({tx},{ty})")

print("=== oracle flat (model -134,100,134; verts ±48) fwd=200 ===")
pts = [screen(-134 + x, 100, 134 + z) for x, z in q]
for name, p in zip(["BL","BR","TR","TL"], pts):
    print(name, p)
x0o = min(p[0] for p in pts); x1o = max(p[0] for p in pts)
y0o = min(p[1] for p in pts); y1o = max(p[1] for p in pts)
print(f"span x[{x0o},{x1o}] y[{y0o},{y1o}]  interior probe: ({(x0o+x1o)//2},{(y0o+y1o)//2})")
# overlap with near quad?
print(f"  near overlap x[{max(x0o,x0)},{min(x1o,x1)}] y[{max(y0o,y0)},{min(y1o,y1)}]")

print("=== oracle wire (model 134,100,134) fwd=200 ===")
pts = [screen(134 + x, 100, 134 + z) for x, z in q]
for name, p in zip(["BL","BR","TR","TL"], pts):
    print(name, p)
x0w = min(p[0] for p in pts); x1w = max(p[0] for p in pts)
y0w = min(p[1] for p in pts); y1w = max(p[1] for p in pts)
print(f"span x[{x0w},{x1w}] y[{y0w},{y1w}]")
# bottom edge: from BL to BR; the band extrudes +1 in y (|dx|>|dy|)
print(f"  bottom-edge band pixels y in [{y1w},{y1w+2}), probe ({(x0w+x1w)//2},{y1w})")
print(f"  near-quad overlap: x[{max(x0w,x0)},{min(x1w,x1)}] y[{max(y0w,y0)},{min(y1w,y1)}]")

print("=== depthShade(0xC04080FF, 51200) — the oracle flat expectation ===")
def depth_shade(rgba, depth):
    DS_K = 400*400*256*256
    DS_SPAN = 256-96
    e = max(0, depth - 256)
    e2 = e*e
    fall = (DS_SPAN * DS_K) // (DS_K + e2)
    shade = 96 + fall
    def cm(x, y):
        return min((x*y) >> 8, 255)
    return (cm((rgba>>24)&0xFF, shade)<<24)|(cm((rgba>>16)&0xFF, shade)<<16)|(cm((rgba>>8)&0xFF, shade)<<8)|(rgba&0xFF)
v = depth_shade(0xC04080FF, 51200)
print(f"  0x{v:08X}  rgb=({(v>>24)&0xFF},{(v>>16)&0xFF},{(v>>8)&0xFF}) alpha={v&0xFF}")

#!/usr/bin/env python3
"""Exact SRAM pins for demo/phys3d_car.lila (A5 gate).

Pins the five chassis positions (frames 60/120/180/240/300), the
knocked-over box count, the frame-120 chassis speed, min/max chassis y,
the moved-box count and the final frame. Also asserts, loudly:
  - chassis y never went below the ground surface (min y >= 0.0);
  - all six loose boxes moved (each final position differs from start);
  - no body ends inside the wall box (x[-8,8], y[0,3], z[3.9,4.5]).
"""
import math
import struct
import sys

path, mode = sys.argv[1], sys.argv[2]
b = open(path, "rb").read()
if len(b) != 256:
    print(f"sram length {len(b)} (want 256)")
    sys.exit(1)


def u(k):
    return struct.unpack_from("<I", b, k * 4)[0]


def f(k):
    return struct.unpack_from("<f", b, k * 4)[0]


def need(k, want, what):
    got = u(k)
    if got != want:
        print(f"{what}: slot {k} bits={got:#010x} want {want:#010x}")
        sys.exit(1)


if mode != "normal":
    print(f"bad mode {mode}")
    sys.exit(2)

# Five chassis positions (x,y,z), exact raw bits.
need(0, 0xB9CC6423, "f60 chassis x")
need(1, 0x3F2B4234, "f60 chassis y")
need(2, 0xC149289B, "f60 chassis z")
need(3, 0xBD20BBA0, "f120 chassis x")
need(4, 0x3FBAC3FD, "f120 chassis y")
need(5, 0xC0C99818, "f120 chassis z")
need(6, 0x3FA54A75, "f180 chassis x")
need(7, 0x3F2EBCAC, "f180 chassis y")
need(8, 0xBFB4CCC2, "f180 chassis z")
need(9, 0x403F3486, "f240 chassis x")
need(10, 0x3F29CA23, "f240 chassis y")
need(11, 0x3F224733, "f240 chassis z")
need(12, 0x4076DB27, "f300 chassis x")
need(13, 0x3F29CAC0, "f300 chassis y")
need(14, 0x3FD5C05B, "f300 chassis z")

# Knocked-over boxes, frame-120 speed, min/max y, moved count, final frame.
need(15, 6, "knocked-over box count")
need(16, 0x40F4DF0B, "frame-120 chassis speed")
need(17, 0x3F281A2D, "minimum chassis y")
need(18, 0x3FC4A78D, "maximum chassis y")
need(19, 6, "moved box count")
need(20, 300, "final frame")

# Chassis y never below the ground surface (y=0).
if not (f(1) > 0.0 and f(4) > 0.0 and f(7) > 0.0 and f(10) > 0.0 and f(13) > 0.0):
    print("chassis y below ground surface at a sampled frame")
    sys.exit(1)
if f(17) < 0.0:
    print(f"FAIL: chassis y went below ground surface: min y={f(17)!r}")
    sys.exit(1)
if not (f(18) > 0.8):
    print(f"car did not climb the 0.8 step: max chassis y={f(18)!r}")
    sys.exit(1)

# Every loose box must move; fail loudly and name the box.
initial_boxes = [
    (0.45, 0.30, -12.7),
    (-0.45, 0.30, -12.7),
    (0.45, 0.30, -12.1),
    (-0.45, 0.30, -12.1),
    (0.45, 0.30, -11.5),
    (-0.45, 0.30, -11.5),
]
for k in range(6):
    base = 21 + (5 + k) * 3
    fx, fy, fz = f(base), f(base + 1), f(base + 2)
    ix, iy, iz = initial_boxes[k]
    dx, dy, dz = fx - ix, fy - iy, fz - iz
    if dx * dx + dy * dy + dz * dz <= 0.05 * 0.05:
        print(f"FAIL: loose box {k} never moved (final {fx:.4f},{fy:.4f},{fz:.4f})")
        sys.exit(1)

# No body ends inside the wall box x[-8,8], y[0,3], z[3.9,4.5].
# Conservative AABB half-extents per body kind.
wall_min = (-8.0, 0.0, 3.9)
wall_max = (8.0, 3.0, 4.5)
halves = [(0.9, 0.25, 1.8)] + [(0.35, 0.35, 0.35)] * 4 + [(0.47, 0.47, 0.47)] * 6
for bid in range(11):
    base = 21 + bid * 3
    px, py, pz = f(base), f(base + 1), f(base + 2)
    hx, hy, hz = halves[bid]
    inside = (
        px + hx > wall_min[0] and px - hx < wall_max[0] and
        py + hy > wall_min[1] and py - hy < wall_max[1] and
        pz + hz > wall_min[2] and pz - hz < wall_max[2]
    )
    if inside:
        print(f"FAIL: body {bid} tunnelled/ended inside the wall box at ({px:.4f},{py:.4f},{pz:.4f})")
        sys.exit(1)

for k in range(6):
    if not (f(54 + k) > -1.0001 and f(54 + k) < 1.0001):
        print(f"box {k} rotor w not in [-1,1]: {f(54 + k)!r}")
        sys.exit(1)

print(
    f"chassis f60=({f(0):.3f},{f(1):.3f},{f(2):.3f}) "
    f"f120=({f(3):.3f},{f(4):.3f},{f(5):.3f}) "
    f"f180=({f(6):.3f},{f(7):.3f},{f(8):.3f}) "
    f"f240=({f(9):.3f},{f(10):.3f},{f(11):.3f}) "
    f"f300=({f(12):.3f},{f(13):.3f},{f(14):.3f}) "
    f"speed120={f(16):.3f} knocked={u(15)} moved={u(19)} "
    f"min_y={f(17):.3f} max_y={f(18):.3f} wall=clear"
)

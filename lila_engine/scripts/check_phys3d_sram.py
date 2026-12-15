#!/usr/bin/env python3
"""check_phys3d_sram.py <sram-file> <normal|cap3>

Decodes the 256-byte SRAM dump produced by demo/phys3d.lila and asserts the
exact pinned hit ids, distances, normals and AABB bits for the gate.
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


# ray hit id 1.0, point=(0,1,t), t = point.z because origin z=0 and dir=+z
need(0, 0x3F800000, "ray hit id")
need(1, 0x00000000, "ray point.x")
need(2, 0x3F800000, "ray point.y")
need(3, 0x40297EC5, "ray distance (point.z bits)")
need(14, 678, "Q24.8 distance")
# unit outward normal of the 45-degree wall
need(4, 0xBF340717, "ray normal.x")
need(5, 0x80000000, "ray normal.y")
need(6, 0xBF36016C, "ray normal.z")
nlen = math.sqrt(f(4) * f(4) + f(5) * f(5) + f(6) * f(6))
if abs(nlen - 1.0) > 1e-6:
    print(f"normal length {nlen} is not unit")
    sys.exit(1)
# ray miss probe: -1.0f returned (-256 in Q24.8) and hit id sentinel -1.0f
need(21, 0xFFFFFF00, "ray miss Q24.8 value")
need(22, 0xBF800000, "ray miss hit-id sentinel")
# bad-argument probe: zero-radius sphere refused with status 2
need(23, 2, "bad-argument status")

if mode == "normal":
    need(20, 0, "capacity status")
    need(15, 4, "overlap hit count")
    need(7, 0x00000000, "overlap hit 0 id")
    need(8, 0xC0800000, "overlap hit 0 aabb min.x")
    need(9, 0xBF800000, "overlap hit 0 aabb min.y")
    need(10, 0xC0800000, "overlap hit 0 aabb min.z")
    need(11, 0x40800000, "overlap hit 0 aabb max.x")
    need(12, 0x00000000, "overlap hit 0 aabb max.y")
    need(13, 0x40800000, "overlap hit 0 aabb max.z")
    need(17, 0x40400000, "overlap hit 3 id")
    print(
        f"ray id={f(0):.0f} dist={f(3)!r} q24={u(14)} "
        f"normal=({f(4)!r},{f(5)!r},{f(6)!r}) "
        f"overlap count={u(15)} ids={f(7):.0f},{f(17):.0f}"
    )
elif mode == "cap3":
    need(20, 1, "capacity refusal status")
    need(15, 3, "overlap hit count after refusal")
    need(17, 0xBF800000, "out-of-range hit id sentinel")
    print(
        f"capacity status={u(20)} overlap count={u(15)} "
        f"ray id={f(0):.0f} dist={f(3)!r}"
    )
else:
    print(f"bad mode {mode}")
    sys.exit(2)

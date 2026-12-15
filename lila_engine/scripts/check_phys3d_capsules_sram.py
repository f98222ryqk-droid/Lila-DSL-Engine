#!/usr/bin/env python3
"""Exact SRAM pins for demo/phys3d_capsules.lila (A4b gate).

Pins raw 32-bit values for:
  * the crossed upper capsule settling on a static capsule (pos, rotor,
    grounded, velocity);
  * the flat upper capsule settling on a parallel static capsule (pos, rotor,
    grounded, velocity);
  * the capsule tipping off the platform edge and landing on the ground;
  * final contact point count and the frame-300 rest snapshot (no jitter).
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

# Body 0: crossed upper capsule on the static X capsule at (-5, 0.25, -5).
need(0, 0xC0A00000, "crossed upper rest x")
need(1, 0x3F3EB852, "crossed upper rest y")
need(2, 0xC0A00000, "crossed upper rest z")
need(3, 0x3F3504F3, "crossed upper rotor x")
need(4, 0x00000000, "crossed upper rotor y")
need(5, 0x00000000, "crossed upper rotor z")
need(6, 0x3F3504F4, "crossed upper rotor w")
need(7, 1, "crossed upper grounded")

# Body 1: flat upper capsule on the parallel static X capsule at (0, 0.25, 0).
need(8, 0x32C3BBF0, "flat upper rest x")
need(9, 0x3F3EB826, "flat upper rest y")
need(10, 0x00000000, "flat upper rest z")
need(11, 0x00000000, "flat upper rotor x")
need(12, 0x00000000, "flat upper rotor y")
need(13, 0xBF3504D4, "flat upper rotor z")
need(14, 0x3F350513, "flat upper rotor w")
need(15, 1, "flat upper grounded")

# Body 2: capsule tipped off the platform edge x=4.6 and landed on ground.
need(16, 0x40BEAAC4, "tip rest x")
need(17, 0x3E7AE099, "tip rest y")
need(18, 0x40400000, "tip rest z")
need(19, 0xB221F911, "tip rotor x")
need(20, 0x32440A53, "tip rotor y")
need(21, 0xBF3504D4, "tip rotor z")
need(22, 0xBF350514, "tip rotor w")
need(23, 1, "tip grounded")

# Final contact count and frame.
need(24, 5, "final contact point count")
need(25, 360, "final frame")
need(60, 2, "tip body id")

# Final linear velocities: the rest bodies are essentially stationary.
need(26, 0x00000000, "crossed upper vx")
need(27, 0x00000000, "crossed upper vy")
need(28, 0x00000000, "crossed upper vz")
need(29, 0x31800000, "flat upper vx")
need(30, 0x00000000, "flat upper vy")
need(31, 0x00000000, "flat upper vz")
need(32, 0x00000000, "tip vx")
need(33, 0x00000000, "tip vy")
need(34, 0x314F8632, "tip vz")

# Frame-300 rest snapshot.
need(35, 0xC0A00000, "snapshot crossed x")
need(36, 0x3F3EB852, "snapshot crossed y")
need(37, 0xC0A00000, "snapshot crossed z")
need(38, 0x32A3BBD4, "snapshot flat x")
need(39, 0x3F3EB826, "snapshot flat y")
need(40, 0x00000000, "snapshot flat z")
need(41, 0x40BEAAC4, "snapshot tip x")
need(42, 0x3E7AE099, "snapshot tip y")
need(43, 0x40400000, "snapshot tip z")
need(44, 300, "snapshot frame")

# Semantic checks (ranges / rest without jitter).
for vx, vy, vz, name in [
    (26, 27, 28, "crossed upper"),
    (29, 30, 31, "flat upper"),
    (32, 33, 34, "tip"),
]:
    speed = math.sqrt(f(vx) ** 2 + f(vy) ** 2 + f(vz) ** 2)
    if speed > 1e-4:
        print(f"{name} not at rest: speed={speed!r}")
        sys.exit(1)

for sx, sy, sz, fx, fy, fz, name in [
    (35, 36, 37, 0, 1, 2, "crossed upper"),
    (38, 39, 40, 8, 9, 10, "flat upper"),
    (41, 42, 43, 16, 17, 18, "tip"),
]:
    d = math.sqrt((f(sx) - f(fx)) ** 2 + (f(sy) - f(fy)) ** 2 + (f(sz) - f(fz)) ** 2)
    if d > 1e-4:
        print(f"{name} still moving from frame 300 to 360: delta={d!r}")
        sys.exit(1)
    if abs(f(fy)) > 10.0 or f(fy) < -10.0:
        print(f"{name} moved out of bounds: y={f(fy)!r}")
        sys.exit(1)

# Crossed capsule rests at the static support height (0.25 + 0.5 - slop).
if not (0.735 < f(1) < 0.755):
    print(f"crossed upper rest height out of range: y={f(1)!r}")
    sys.exit(1)
# Flat capsule rests on the support with two side contacts.
if not (0.735 < f(9) < 0.755):
    print(f"flat upper rest height out of range: y={f(9)!r}")
    sys.exit(1)
# Tipped capsule rests on the ground (radius 0.25 minus slop) past the edge.
if not (0.235 < f(17) < 0.255):
    print(f"tip rest height out of range: y={f(17)!r}")
    sys.exit(1)
if not (f(16) > 4.6):
    print(f"tip capsule did not fall past the platform edge: x={f(16)!r}")
    sys.exit(1)

print(
    f"crossed=({f(0)!r},{f(1)!r},{f(2)!r}) rot=({f(3)!r},{f(4)!r},{f(5)!r},{f(6)!r}) "
    f"flat_y={f(9)!r} tip=({f(16)!r},{f(17)!r},{f(18)!r}) "
    f"contacts={u(24)} snapshot_frame={u(44)}"
)

#!/usr/bin/env python3
"""Exact SRAM pins for demo/phys3d_spin.lila (A4a gate).

Pins raw 32-bit values: tipping box final rotor/position/up axis, head-on
sphere reversal velocities at collision frame 54, rolling sphere snapshot at
frame 90 (position, velocity, angular velocity, rotor, travel distance),
three-box stack top position/velocity, init API probes, and solver status.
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

# Tipping box (id 0): final rotor (x,y,z,w), rest position, computed up axis.
need(0, 0xAFF5A719, "tip rotor x")
need(1, 0x378C9FC4, "tip rotor y")
need(2, 0x2F4ED798, "tip rotor z")
need(3, 0x3F800000, "tip rotor w")
need(4, 0x3E8FD5D6, "tip rest x")
need(5, 0x3E7AE148, "tip rest y")
need(6, 0x36806CE7, "tip rest z")
need(7, 0xAFCED9B4, "tip up axis x")
need(8, 0x3F800000, "tip up axis y")
need(9, 0xB075A6A7, "tip up axis z")
need(62, 1, "tip grounded")
if abs(f(8) - 1.0) > 1e-6:
    print(f"tip up axis is not vertical: {f(8)!r}")
    sys.exit(1)

# Two equal spheres head-on (ids 1,2): both reverse at collision frame.
need(10, 0xC0400000, "sphere 1 vx after collision")
need(11, 0xC10D1EB9, "sphere 1 vy at collision frame")
need(12, 0x00000000, "sphere 1 vz after collision")
need(13, 0x40400000, "sphere 2 vx after collision")
need(14, 0xC10D1EB9, "sphere 2 vy at collision frame")
need(15, 0x00000000, "sphere 2 vz after collision")
need(16, 54, "head-on collision frame")
if not (f(10) < 0.0 and f(13) > 0.0):
    print(f"head-on spheres did not reverse: {f(10)!r}, {f(13)!r}")
    sys.exit(1)

# Rolling sphere (id 3) snapshot at frame 90: position, velocity, spin,
# rotor, and Euclidean travel distance from its initial position.
need(18, 0x4044177E, "roll pos x")
need(19, 0x4009DF87, "roll pos y")
need(20, 0x40900000, "roll pos z")
need(21, 0xC0677626, "roll vel x")
need(22, 0xBFBBE760, "roll vel y")
need(23, 0x00000000, "roll vel z")
need(24, 0x00000000, "roll ang vel x")
need(25, 0x00000000, "roll ang vel y")
need(26, 0x4135AE36, "roll ang vel z (spin)")
need(27, 0x00000000, "roll rotor x")
need(28, 0x00000000, "roll rotor y")
need(29, 0xBF5FCA69, "roll rotor z")
need(30, 0xBEF8A050, "roll rotor w")
need(31, 0x403F19A2, "roll travel distance")
need(32, 90, "roll snapshot frame")
if f(26) <= 1.0:
    print(f"rolling sphere did not gain spin: wz={f(26)!r}")
    sys.exit(1)
if f(31) <= 0.5:
    print(f"rolling sphere did not travel: dist={f(31)!r}")
    sys.exit(1)

# Three-box stack: top box final position and velocity (rest height pinned).
need(33, 0xC08FAC0A, "stack top x")
need(34, 0x3F9E126B, "stack top height y")
need(35, 0x40601411, "stack top z")
need(36, 0x3B375B67, "stack top vx")
need(37, 0x3C243115, "stack top vy")
need(38, 0x3AB6AC43, "stack top vz")
speed = math.sqrt(f(36) ** 2 + f(37) ** 2 + f(38) ** 2)
if not (1.20 < f(34) < 1.30):
    print(f"stack top height out of range: {f(34)!r}")
    sys.exit(1)
if speed > 0.05:
    print(f"stack top not at rest: speed={speed!r}")
    sys.exit(1)
need(53, 7, "top stack body id")
need(54, 0, "init status")

# phys_step returns the total contact point count (final frame).
need(17, 112, "final contact point count")
if u(17) <= 0:
    print("phys_step returned zero contact points")
    sys.exit(1)

# Init API probes on body 4 (impulse, torque impulse, set/get ang vel, rot).
need(40, 0x3F000000, "apply_impulse vx")
need(41, 0x00000000, "apply_impulse vy")
need(42, 0x00000000, "apply_impulse vz")
need(43, 0x00000000, "apply_torque_impulse wx")
need(44, 0x00000000, "apply_torque_impulse wy")
need(45, 0x40A00000, "apply_torque_impulse wz")
need(46, 0x00000000, "set_ang_vel wx")
need(47, 0x00000000, "set_ang_vel wy")
need(48, 0x40000000, "set_ang_vel wz")
need(49, 0x00000000, "get_rot x")
need(50, 0x00000000, "get_rot y")
need(51, 0x00000000, "get_rot z")
need(52, 0x3F800000, "get_rot w")
need(60, 2, "bad set_solver status")
need(61, 0, "valid set_solver status")

print(
    f"tip=({f(4)!r},{f(5)!r},{f(6)!r}) up=({f(7)!r},{f(8)!r},{f(9)!r}) "
    f"head=({f(10)!r},{f(13)!r})@f{u(16)} "
    f"roll_dist={f(31)!r} spin_z={f(26)!r} stack_top_y={f(34)!r} "
    f"contacts={u(17)}"
)

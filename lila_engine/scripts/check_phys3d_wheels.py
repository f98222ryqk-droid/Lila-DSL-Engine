#!/usr/bin/env python3
"""Checker for the S2 wheel visual link in demo/phys3d.lila.

SRAM slots:
  24..27 wheel spin angles (rad), 28/29 front steering angles (rad),
  30 accumulated chassis forward distance (m), 31 ray contacts (0..4),
  32 last frame chassis forward speed (m/s).
The spin law is spin_i = dist / 0.35 when all four ray contacts are live.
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


if mode not in ("frame10", "frame40", "sabotage"):
    print(f"bad mode {mode}")
    sys.exit(2)

spins = [f(24), f(25), f(26), f(27)]
steer_l, steer_r = f(28), f(29)
dist = f(30)
contacts = u(31)
fwd = f(32)
radius = 0.35

if mode == "sabotage":
    # Broken link: spins are forced to zero while the car still moves.
    if dist > 1e-4 and all(abs(x) < 1e-6 for x in spins):
        print(f"wheel link sabotage rejected: spins=0 while dist={dist:.4f} m")
        sys.exit(0)
    print(f"FAIL: sabotage did not break the link (spins={spins}, dist={dist})")
    sys.exit(1)

if mode == "frame10":
    if abs(steer_l - 0.35) > 1e-5 or abs(steer_r - 0.35) > 1e-5:
        print(f"FAIL: frame 10 front steer ({steer_l},{steer_r}) != 0.35")
        sys.exit(1)
    if contacts != 4:
        print(f"FAIL: frame 10 ray contacts {contacts} != 4 (car not on ground)")
        sys.exit(1)
    if dist <= 0.0 or fwd <= 0.0:
        print(f"FAIL: frame 10 car did not move forward (dist={dist}, fwd={fwd})")
        sys.exit(1)
    want = dist / radius
    for i, s in enumerate(spins):
        if abs(s - want) > max(0.02 * abs(want), 1e-4):
            print(f"FAIL: wheel {i} spin {s:.6f} != dist/r {want:.6f}")
            sys.exit(1)
    print(
        f"frame10: dist={dist:.4f} m, fwd={fwd:.4f} m/s, contacts={contacts}, "
        f"steer={steer_l:.3f} rad, spin={spins[0]:.4f} rad (all wheels match dist/r)"
    )
else:  # frame40: straight again
    if abs(steer_l) > 1e-6 or abs(steer_r) > 1e-6:
        print(f"FAIL: frame 40 front steer ({steer_l},{steer_r}) != 0.0")
        sys.exit(1)
    if contacts != 4 or dist <= 0.0:
        print(f"FAIL: frame 40 contacts={contacts} dist={dist}")
        sys.exit(1)
    want = dist / radius
    for i, s in enumerate(spins):
        if abs(s - want) > max(0.03 * abs(want), 1e-4):
            print(f"FAIL: frame 40 wheel {i} spin {s:.6f} != dist/r {want:.6f}")
            sys.exit(1)
    print(
        f"frame40: dist={dist:.4f} m, fwd={fwd:.4f} m/s, contacts={contacts}, "
        f"steer=0.0 rad, spin={spins[0]:.4f} rad"
    )

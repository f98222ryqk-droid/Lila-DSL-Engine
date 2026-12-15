#!/usr/bin/env python3
"""Checker for demo/phys3d_capsule_roll.lila (S2 rolling friction leg).

Normal run must stop: |w| falls from 4.0 rad/s to below 0.05 rad/s at a
measured frame in the expected band for CAPSULE_ROLL_DAMPING = 8.0 /s.
Sabotage run (--corrupt-phys-capsule-roll) skips damping, so the capsule
never stops and the checker rejects it by name.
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


if mode not in ("normal", "sabotage"):
    print(f"bad mode {mode}")
    sys.exit(2)

stop = u(1)
w = f(0)
w0 = f(6)
if mode == "sabotage":
    if stop != 0:
        print(f"FAIL: sabotage landed but capsule stopped at frame {stop} (w={w:.5f})")
        sys.exit(1)
    if not (w > 1.0):
        print(f"FAIL: sabotage removed damping but |w| decayed to {w:.5f} (friction not zero?)")
        sys.exit(1)
    print(f"sabotage: no damping, |w|={w:.5f} after 180 frames, stop={stop}")
    sys.exit(0)

if stop == 0:
    print(f"FAIL: capsule never stopped: |w|={w:.5f} after 180 frames")
    sys.exit(1)
# 1/(1+8/60)^n * 4 < 0.05 gives n ~ 27; allow generous solver/contact band.
if not (20 <= stop <= 40):
    print(f"FAIL: stop frame {stop} outside expected band 20..40 (|w|={w:.5f})")
    sys.exit(1)
if abs(w0 - 4.0) > 1e-6:
    print(f"FAIL: saved initial |w| {w0!r} != 4.0")
    sys.exit(1)
if f(1) < 0.0 or abs(f(4) - 0.75) > 0.15:
    print(f"FAIL: capsule left the support (y={f(4):.4f})")
    sys.exit(1)
print(
    f"capsule roll: w0={w0:.3f} rad/s -> |w|={w:.5f} at frame 180, "
    f"stop frame={stop}, damping=8.0/s"
)

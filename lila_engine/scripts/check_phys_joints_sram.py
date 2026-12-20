#!/usr/bin/env python3
"""check_phys_joints_sram.py <sram-file> <normal|sabotage>

Decodes the 256-byte SRAM dump of tests/phys_joints/joints.lila after 90 fixed
steps (combined five-joint + CCD + trigger scene).

normal   asserts every joint proof, CCD stop before the wall, trigger
         enter/stay/exit and unchanged probe velocity, and the hashed counters.
sabotage expects the anti-vacuous --corrupt-phys-joint-limit run: a joint limit
         must have been bypassed (hinge and slider travel past their limits).
"""
import math
import struct
import sys

path, mode = sys.argv[1], sys.argv[2]
b = open(path, "rb").read()
if len(b) != 256:
    print(f"sram length {len(b)} (want 256)")
    sys.exit(1)


def f(k):
    return struct.unpack_from("<f", b, k * 4)[0]


def i(k):
    return struct.unpack_from("<i", b, k * 4)[0]


def bad(msg):
    print(msg)
    sys.exit(1)


if i(18) != 8:
    bad(f"joint iters slot 18 = {i(18)} (want 8)")
if i(19) != 5:
    bad(f"joint count slot 19 = {i(19)} (want 5)")
if i(20) != 2:
    bad(f"trigger count slot 20 = {i(20)} (want 2)")

if mode == "normal":
    if not (0.39 <= f(0) <= 0.41) or f(1) != 1.0:
        bad(f"hinge measure={f(0)} limit_hit={f(1)} (want 0.4 / 1)")
    if not (0.49 <= f(2) <= 0.51):
        bad(f"slider measure={f(2)} (want clamped at upper limit 0.5)")
    if abs(f(4)) > 0.01:
        bad(f"spring measure={f(4)} (want settled near 0)")
    if abs(f(6)) > 0.05:
        bad(f"distance measure={f(6)} (want < 0.05)")
    if abs(f(22)) > 0.05:
        bad(f"ball anchor separation={f(22)} (want < 0.05)")
    r = math.hypot(f(7) - 12.0, f(8) - 2.0)
    if not (0.45 <= r <= 0.55):
        bad(f"ball centre radius={r} (want 0.5)")
    if not (-3.76 <= f(10) <= -3.64):
        bad(f"CCD fast box z={f(10)} (want stopped before wall at -3.70, no tunnel)")
    if i(17) <= 0:
        bad(f"CCD swept hit count slot 17 = {i(17)} (want > 0)")
    if not (18.9 <= f(11) <= 19.1):
        bad(f"trigger probe x={f(11)} (want ~19.0 after 1.5 s at 2 m/s)")
    if i(12) != 1 or i(13) != 1 or i(14) != 1:
        bad(f"trigger enter/stay/exit={i(12)}/{i(13)}/{i(14)} (want 1/1/1)")
    if i(16) != 1:
        bad(f"fast CCD trigger enter={i(16)} (want 1)")
    if i(15) != 1:
        bad(f"trigger probe velocity unchanged flag={i(15)} (want 1)")
    if i(21) != 0:
        bad(f"zero-dt step status slot 21 = {i(21)} (want 0)")
    print(
        f"joints: hinge={f(0):.6f} slider={f(2):.6f} spring={f(4):.6f} "
        f"distance={f(6):.6f} ball_anchor={f(22):.6f} ccd_z={f(10):.5f} "
        f"ccd_hits={i(17)} probe_x={f(11):.4f} trigger={i(12)}/{i(13)}/{i(14)} "
        f"vx_ok={i(15)} fast_trigger={i(16)} iters={i(18)}"
    )
elif mode == "sabotage":
    # Limits are bypassed: both limited joints must overshoot their upper limits.
    if not (f(0) > 0.45 and f(2) > 0.55):
        bad(f"sabotaged limits did not move: hinge={f(0)} slider={f(2)} (want >0.45 and >0.55)")
    print(f"sabotage state: hinge={f(0):.4f} slider={f(2):.4f} (both past limits)")
else:
    print(f"bad mode {mode}")
    sys.exit(2)

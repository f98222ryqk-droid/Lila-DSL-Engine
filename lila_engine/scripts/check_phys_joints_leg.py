#!/usr/bin/env python3
"""check_phys_joints_leg.py <sram-file> <hinge|slider|spring|distance|ball>

One native leg per Slice 7 joint type. Decodes the 256-byte SRAM dump written
by tests/phys_joints/leg_<type>.lila after 90 fixed steps and asserts the
joint kind, fixed iteration count (8), status and the joint's own proof:
  hinge    motor drives to the upper limit and limit_hit latches
  slider   motor drives along the rail to the upper limit and limit_hit latches
  spring   initial velocity is arrested, body settles at rest length
  distance rigid rod holds its rest length under tangential velocity
  ball     local anchor stays coincident (body orbits at radius 0.5)
"""
import math
import struct
import sys

path, kind = sys.argv[1], sys.argv[2]
b = open(path, "rb").read()
if len(b) != 256:
    print(f"sram length {len(b)} (want 256)")
    sys.exit(1)


def f(k):
    return struct.unpack_from("<f", b, k * 4)[0]


def i(k):
    return struct.unpack_from("<i", b, k * 4)[0]


def fail(msg):
    print(f"{kind}: {msg}")
    sys.exit(1)


if i(0) != 0:
    fail(f"joint add id {i(0)} (want 0)")
if i(1) != 0:
    fail(f"status {i(1)} (want 0 ok)")
if i(10) != 8:
    fail(f"JOINT_ITERS={i(10)} (want 8)")
want_kind = {"hinge": 0, "slider": 1, "spring": 2, "distance": 3, "ball": 4}[kind]
if int(round(f(9))) != want_kind:
    fail(f"kind {f(9)} (want {want_kind})")
for k in range(2, 10):
    if not math.isfinite(f(k)):
        fail(f"slot {k} is not finite: {f(k)}")

meas, imp, lim = f(6), f(7), f(8)
x, y, z = f(2), f(3), f(4)
vx = f(5)  # slot 5 holds body.vx raw bits
if kind == "hinge":
    if not (0.39 <= meas <= 0.41):
        fail(f"hinge measure {meas} (want limit 0.4)")
    if lim != 1.0:
        fail(f"hinge limit_hit {lim} (want 1)")
elif kind == "slider":
    if not (0.49 <= meas <= 0.51):
        fail(f"slider measure {meas} (want limit 0.5)")
    if lim != 1.0:
        fail(f"slider limit_hit {lim} (want 1)")
    if not (2.45 <= x <= 2.55):
        fail(f"slider x {x} (want ~2.5 on the rail)")
elif kind == "spring":
    if abs(meas) > 0.01:
        fail(f"spring measure {meas} (want settled at rest length 2.0)")
    if abs(y - 2.0) > 0.01:
        fail(f"spring y {y} (want 2.0; initial 2 m/s was arrested)")
elif kind == "distance":
    if abs(meas) > 0.05:
        fail(f"distance measure {meas} (want rod error near 0)")
    r = math.hypot(x - 9.0, y - 0.0)
    if not (1.95 <= r <= 2.05):
        fail(f"distance radius {r} (want rod length 2 around anchor (9,0); free body would be at x=12)")
    if x >= 11.6:
        fail(f"distance x {x} (free body would be 12.0; rod must constrain it)")
elif kind == "ball":
    if abs(meas) > 0.05:
        fail(f"ball anchor separation {meas} (want < 0.05)")
    r = math.hypot(x - 12.0, y - 2.0)
    if not (0.45 <= r <= 0.55):
        fail(f"ball centre radius {r} (want 0.5 around anchor)")
print(f"leg {kind}: measure={meas:.6f} impulse={imp:.6f} limit_hit={int(lim)} pos=({x:.4f},{y:.4f},{z:.4f}) vx={vx:.4f}")

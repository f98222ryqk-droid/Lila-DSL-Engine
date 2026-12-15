#!/usr/bin/env python3
"""check_phys3d_bodies_sram.py <sram-file> <normal|cap3>

Decodes the 256-byte SRAM dump produced by demo/phys3d_bodies.lila and asserts
the exact pinned dynamic-body results (raw f32 bit patterns, contact counts,
grounded flags, status/id probes) for the A3 gate.
"""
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


# Shared probes, true in both modes.
need(23, 2, "bad-argument status")

if mode == "normal":
    # Settled sphere (r=0.5): rest height 0.5, x unchanged at -2.0, grounded.
    need(0, 0x3EFD70A4, "sphere rest y")
    need(1, 0xC0000000, "sphere rest x")
    need(2, 1, "sphere grounded")
    # Settled box (half y=0.25): rest height 0.25, x unchanged at -0.5, grounded.
    need(3, 0x3E7AE153, "box rest y")
    need(4, 0xBF000000, "box rest x")
    need(5, 1, "box grounded")
    # Friction slider (vx=1.5, mu=0.5): rest x exact bits, rest y 0.25, grounded.
    need(6, 0xBFE0FDFA, "slider rest x")
    need(7, 0x3E7AE14A, "slider rest y")
    need(8, 1, "slider grounded")
    # Wall bounce (vx=5, restitution 0.8): first post-impact vx = -4.0 exact bits,
    # that step resolved 2 contacts (ground + wall or body/static pair count).
    need(9, 0xC0800000, "wall bounce vx")
    need(10, 5, "wall bounce contact count")
    # First rebound apex of the dropped ball (saved when vy crosses <= 0).
    need(11, 0x3F9FB732, "bounce apex y")
    # Final frame state after 300 steps: bounce ball grounded, 5 contacts resolved.
    need(12, 1, "bounce ball grounded")
    need(13, 40, "final contact count")
    # Init probes: no capacity refusal, fourth added body id = 4.
    need(20, 0, "initial status")
    need(21, 4, "body 4 id")
    print(
        f"rest sphere=({f(1)!r},{f(0)!r}) box=({f(4)!r},{f(3)!r}) "
        f"slider=({f(6)!r},{f(7)!r}) bounce_vx={f(9)!r} apex_y={f(11)!r} "
        f"wall_contacts={u(10)} final_contacts={u(13)}"
    )
elif mode == "cap3":
    # --phys-body-cap 3: the fourth body add refuses with status full (1) and
    # returns id -1; the bad-argument probe still latches bad (2).
    need(20, 1, "capacity refusal status")
    need(21, 0xFFFFFFFF, "refused body id (-1)")
    print(
        f"capacity status={u(20)} refused_id={struct.unpack_from('<i', b, 21 * 4)[0]} "
        f"bad_status={u(23)}"
    )
else:
    print(f"bad mode {mode}")
    sys.exit(2)

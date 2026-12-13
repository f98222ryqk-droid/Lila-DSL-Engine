#!/usr/bin/env python3
"""probe_pak_calc.py — the v50 derivation instrument (the file-side pin).

Parses the committed demo/forge_pak/game.lilapak IN PURE PYTHON (no engine)
and derives the expected probe table for the wgpu host's --probe-pak leg:
the region manifest, the mesh feed shape, and — the load-bearing part —
the flat-shade color of every probe pixel (top-down ortho camera, the
leg's fixed model transforms) via an EXACT f64 point-in-triangle walk over
the dequantized FGM1 geometry. The Vulkan provoking vertex (flat
interpolation) is the LAST vertex of each triangle's index triple.

The leg banks this table as constants; the leg ALSO re-derives it live
from the ENGINE's views at runtime (the two-implementation pin). If the
engine ever serves a view that disagrees with the file, the leg fails.
"""
import struct, sys, json

PAK = sys.argv[1] if len(sys.argv) > 1 else "demo/forge_pak/game.lilapak"

data = open(PAK, "rb").read()

# ---- LPAK1 header (48B) + TOC ----
magic, version, flags, n_regions, toc_off, toc_sha = struct.unpack_from("<4sHHII32s", data, 0)
assert magic == b"LPAK", magic
assert version == 1 and flags == 0 and toc_off == 48
regions = []
for i in range(n_regions):
    tag, idx, off, ln, sha = struct.unpack_from("<4sIII32s", data, 48 + i * 48)
    regions.append((tag, idx, off, ln))
print("regions: %d" % n_regions)
for i, (tag, idx, off, ln) in enumerate(regions):
    print("  [%d] %s idx=%d off=%d len=%d" % (i, tag.decode(), idx, off, ln))

# region 0 = LMAN (the JSON manifest)
assert regions[0][0] == b"LMAN"
manifest = json.loads(data[regions[0][2]:regions[0][2] + regions[0][3]])
print("\nmanifest keys:", sorted(manifest.keys()))
print(json.dumps(manifest, indent=1)[:2000])

# ---- the MESH regions (FGM1) ----
def fgm1(off, ln):
    d = data[off:off + ln]
    m = d[:4]
    assert m == b"FGM1", m
    nv, nt = struct.unpack_from("<II", d, 4)
    bb_min = struct.unpack_from("<3f", d, 12)
    bb_ext = struct.unpack_from("<3f", d, 24)
    verts_off = 36
    idx_off = 36 + nv * 12
    n_ml, = struct.unpack_from("<I", d, idx_off + nt * 12)
    ml_off = idx_off + nt * 12 + 4
    ml = []
    p = ml_off
    for k in range(n_ml):
        tf, tc, vf, vc = struct.unpack_from("<IIII", d, p)
        cx, cy, cz, r = struct.unpack_from("<4f", d, p + 16)
        ml.append((tf, tc, vf, vc))
        p += 32
    n_lod, = struct.unpack_from("<I", d, p)
    lod_off = p + 4
    verts = []
    for v in range(nv):
        qx, qy, qz = struct.unpack_from("<3h", d, verts_off + v * 12)
        verts.append((qx, qy, qz))
    idx = struct.unpack_from("<%dI" % (nt * 3), d, idx_off)
    return dict(nv=nv, nt=nt, bb_min=bb_min, bb_ext=bb_ext, verts=verts,
                idx=idx, ml=ml, n_lod=n_lod, lod_off=lod_off)

meshes = [(i, r) for i, r in enumerate(regions) if r[0] == b"MESH"]
print("\nmesh regions: %d" % len(meshes))
Ms = []
for k, (ri, r) in enumerate(meshes):
    m = fgm1(r[2], r[3])
    Ms.append(m)
    print("mesh %d (region %d): nv=%d nt=%d nml=%d nlod=%d bb_min=%r bb_ext=%r"
          % (k, ri, m["nv"], m["nt"], len(m["ml"]), m["n_lod"],
             m["bb_min"], m["bb_ext"]))

# ---- dequant + the source formulas ----
def dequant(m, v):
    q = m["verts"][v]
    return tuple(m["bb_min"][a] + q[a] / 32767.0 * m["bb_ext"][a] for a in range(3))

# beads = mesh 1 (88/128), lattice = mesh 0 (353/512) — verify by counts
lat, beads = (Ms[1], Ms[0]) if Ms[0]["nv"] == 88 else (Ms[0], Ms[1])
assert beads["nv"] == 88 and beads["nt"] == 128
assert lat["nv"] == 353 and lat["nt"] == 512

# beads source heights: (i*j)%7/256; lattice: ((3i)^(5j))%7*8
# check the first few tris' index ORDER vs the generators' source order:
print("\nbeads first 6 tris (FGM1 order):", [tuple(beads["idx"][t*3:t*3+3]) for t in range(6)])
print("lattice first 6 tris (FGM1 order):", [tuple(lat["idx"][t*3:t*3+3]) for t in range(6)])

# ---- the camera + model transforms (the leg's constants) ----
# screen 512x512; world [0,256]^2 -> px [0,512]; depth = z_world/512
# beads:  S=2048, T=(16,16,0)    -> world [16,144]^2, z [0,48]
# lattice: S=0.5,  T=(128,128,200) -> world [128,256]^2, z [200,224]
# overlap square: [128,144]^2 — beads nearer everywhere (z<=48 < 200)

PAL = {0: (40, 40, 200), 5461: (40, 90, 180), 10922: (40, 140, 160),
       16384: (60, 190, 140), 21845: (110, 235, 120), 27306: (170, 255, 110),
       32767: (230, 255, 100)}

def qz_of(m, v):
    return m["verts"][v][2]

def provoking_color(m, tri):
    return PAL.get(qz_of(m, m["idx"][tri * 3 + 2]), (255, 0, 255))

def cover(m, S, T, px, py):
    """which tri covers pixel center (px+0.5, py+0.5)? exact f64 walk."""
    wx = (px + 0.5) / 2.0
    wy = (py + 0.5) / 2.0
    # invert model: src = (world - T)/S
    sx = (wx - T[0]) / S
    sy = (wy - T[1]) / S
    best = None
    for t in range(m["nt"]):
        a, b, c = (dequant(m, m["idx"][t * 3 + i]) for i in range(3))
        # barycentric sign test (inclusive; probe points chosen strictly
        # inside so ties never occur)
        d1 = (b[0] - a[0]) * (sy - a[1]) - (b[1] - a[1]) * (sx - a[0])
        d2 = (c[0] - b[0]) * (sy - b[1]) - (c[1] - b[1]) * (sx - b[0])
        d3 = (a[0] - c[0]) * (sy - c[1]) - (a[1] - c[1]) * (sx - c[0])
        if (d1 >= 0 and d2 >= 0 and d3 >= 0) or (d1 <= 0 and d2 <= 0 and d3 <= 0):
            best = t
            break
    return best

def probe(name, m, S, T, px, py):
    t = cover(m, S, T, px, py)
    if t is None:
        print("%-34s px=(%3d,%3d) -> BACKGROUND" % (name, px, py))
        return None
    col = provoking_color(m, t)
    print("%-34s px=(%3d,%3d) -> tri %4d  color %r" % (name, px, py, t, col))
    return col

print("\n---- the probe table (bank these) ----")
# beads cells (i,j): probe at world (16i+20.25, 16j+18.25) -> px (32i+40, 32j+36)
P = {}
for (name, i, j) in [("beads c(0,0)", 0, 0), ("beads c(1,0)", 1, 0),
                     ("beads c(2,3)", 2, 3), ("beads c(5,2)", 5, 2),
                     ("beads c(7,7)", 7, 7), ("beads c(3,6)", 3, 6),
                     ("beads c(0,4)", 0, 4)]:
    P[name] = probe(name, beads, 2048.0, (16.0, 16.0, 0.0), 32 * i + 40, 32 * j + 36)

# lattice cells: S=0.5 -> cell 8 world units = 16px; probe at src
# quarter-points (16i+3.5, 16j+1.5) -> world (128+8i+1.75, 128+8j+0.75)
# -> px (2*(8i+130)-1, 2*(8j+129)-1). Cells i>=2 only: the overlap square
# [128,144]^2 (where beads win by depth) covers lattice cells 0..1.
for (name, i, j) in [("lattice c(2,2)", 2, 2), ("lattice c(3,3)", 3, 3),
                     ("lattice c(8,5)", 8, 5), ("lattice c(15,15)", 15, 15),
                     ("lattice c(12,2)", 12, 2)]:
    P[name] = probe(name, lat, 0.5, (128.0, 128.0, 200.0), 2 * (8 * i + 130) - 1, 2 * (8 * j + 129) - 1)

# the overlap square [128,144]^2: px [256,288]
P["overlap (beads nearer)"] = probe("overlap (beads nearer)", beads, 2048.0, (16.0, 16.0, 0.0), 270, 264)
P["overlap2"] = probe("overlap2", beads, 2048.0, (16.0, 16.0, 0.0), 262, 278)

# background: outside both model spans (beads [16,144]^2, lattice [128,256]^2)
probe("background", beads, 2048.0, (16.0, 16.0, 0.0), 8, 8)   # world (4.25,4.25)
probe("background", lat, 0.5, (128.0, 128.0, 200.0), 400, 120)  # world (200.25,60.25): lattice y needs >=128
probe("background", lat, 0.5, (128.0, 128.0, 200.0), 120, 400)  # world (60.25,200.25): lattice x needs >=128

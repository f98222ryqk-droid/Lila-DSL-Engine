#!/usr/bin/env python3
"""probe_pak2_calc.py — the v51 derivation instrument (the file-side pin).

Parses the committed demo/forge_quilt/game.lilapak IN PURE PYTHON (no
engine) and derives everything the wgpu host's --probe-pak2 leg banks:

  * the region manifest + the mesh feed shape + the LOD ladder (bits);
  * the ATLS rect walk + the ATL1 texel palette (the GROUND TRUTH the
    GPU samples — read from the region bytes, not the ppm);
  * the textured probe table: cell centers at the S=4096 camera land
    EXACTLY on texel centers (uv = (i/16, j/16) -> texel (i//2, j//2)),
    so a NEAREST sample is texel-exact and the two single-texel
    oddballs pin the atlas-rect mapping (an off-by-one rect flips an
    oddball cell to its neighbor's solid color);
  * the per-level LOD coverage: a cell is SOLID for level k iff both
    its tris ride the level's meshlet ranges, EMPTY iff neither (half
    cells are excluded from probes — the diagonal passes through the
    cell center);
  * the selection rule: err_px(level) = max_error * px_per_local, the
    first-fitting level per camera (the documented host policy), the
    fallback = full.

The leg banks these tables as constants; the leg ALSO re-derives them
live from the ENGINE's views at runtime (the two-implementation pin).
If the engine ever serves a view that disagrees with the file, the leg
fails.
"""
import struct, sys, json, argparse

# v52: --emit DIR writes the browser gate's expectations JSON (the quilt
# legs' probe tables + the shape/scan bits the editor's in-page walk
# re-derives live). The derivation is ONE code path: the file-side pin the
# native leg banks and the browser gate consumes are the SAME numbers.
ap = argparse.ArgumentParser()
ap.add_argument("pak", nargs="?", default="demo/forge_quilt/game.lilapak")
ap.add_argument("--emit", metavar="DIR", default=None,
                help="write <DIR>/quilt_expectations.json for the web gate")
args = ap.parse_args()
PAK = args.pak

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
meshes = manifest["meshes"]
assert len(meshes) == 1
m0 = meshes[0]
print("\nmesh: %r verts=%d tris=%d meshlets=%d lods=%d quantized=%s render=%r"
      % (m0["entity"], m0["verts"], m0["tris"], m0["meshlets"], m0["lods"],
         m0["quantized"], m0["render"]))

# ---- the ATLS rect + the ATL1 texel palette (the ground truth) ----
atl1_reg = atls_reg = None
for (tag, idx, off, ln) in regions:
    if tag == b"ATL1":
        atl1_reg = (off, ln)
    if tag == b"ATLS":
        atls_reg = (off, ln)
assert atl1_reg and atls_reg
aw, ah = struct.unpack_from("<II", data, atl1_reg[0])
print("\natlas page: %dx%d (%dB)" % (aw, ah, atl1_reg[1]))
cnt, = struct.unpack_from("<H", data, atls_reg[0])
rects = []
p = atls_reg[0] + 2
for i in range(cnt):
    sprite, tex, x, y, w, h = struct.unpack_from("<HHHHHH", data, p)
    rects.append((sprite, tex, x, y, w, h))
    p += 12
print("atls rects: %r" % (rects,))
# the manifest's mesh tex binding -> the ATLS row with tex == binding
tex_bind = m0["render"].get("tex")
row = [r for r in rects if r[1] == tex_bind]
assert len(row) == 1, "the mesh's tex binding must name exactly one ATLS row"
sprite, tex, rx, ry, rw, rh = row[0]
print("mesh tex binding: tex=%d -> rect (%d,%d %dx%d)" % (tex_bind, rx, ry, rw, rh))


def texel(x, y):
    """The ATL1 page texel (x,y) as (r,g,b,a) — the bytes the GPU samples."""
    o = atl1_reg[0] + 8 + (y * aw + x) * 4
    return tuple(data[o:o + 4])


pal = {}
for y in range(rh):
    for x in range(rw):
        c = texel(rx + x, ry + y)
        pal[(x, y)] = c
distinct = sorted(set(pal.values()))
print("rect palette (%d distinct): %r" % (len(distinct), distinct))

# ---- the MESH region (FGM1) ----
mreg = [r for r in regions if r[0] == b"MESH"]
assert len(mreg) == 1
off, ln = mreg[0][2], mreg[0][3]
d = data[off:off + ln]
assert d[:4] == b"FGM1"
nv, nt = struct.unpack_from("<II", d, 4)
bb_min = struct.unpack_from("<3f", d, 12)
bb_ext = struct.unpack_from("<3f", d, 24)
print("\nFGM1: nv=%d nt=%d bb_min=%r bb_ext=%r" % (nv, nt, bb_min, bb_ext))
verts_off = 36
idx_off = 36 + nv * 12
n_ml, = struct.unpack_from("<I", d, idx_off + nt * 12)
ml_off = idx_off + nt * 12 + 4
mls = []
p = ml_off
for k in range(n_ml):
    tf, tc, vf, vc = struct.unpack_from("<IIII", d, p)
    cx, cy, cz, r = struct.unpack_from("<4f", d, p + 16)
    mls.append((tf, tc, vf, vc, (cx, cy, cz), r))
    p += 32
n_lod, = struct.unpack_from("<I", d, p)
lod_off = p + 4
lods = []
p = lod_off
for k in range(n_lod):
    nid, = struct.unpack_from("<I", d, p)
    ids = struct.unpack_from("<%dI" % nid, d, p + 4)
    maxerr, = struct.unpack_from("<f", d, p + 4 + 4 * nid)
    c = struct.unpack_from("<3f", d, p + 8 + 4 * nid)
    rad, = struct.unpack_from("<f", d, p + 20 + 4 * nid)
    lods.append((list(ids), maxerr, c, rad))
    p += 24 + 4 * nid
print("meshlets: %r" % ([(tf, tc) for (tf, tc, *_r) in mls],))
print("ladder:")
for k, (ids, maxerr, c, rad) in enumerate(lods):
    print("  LOD%d ids=%r max_err=%.6f center=%r radius=%.6f"
          % (k, ids, maxerr, c, rad))

# verts: quant i16x3 + octa i8x2 + uv u16x2
qv = []
uv = []
for i in range(nv):
    o = verts_off + i * 12
    qx, qy, qz = struct.unpack_from("<3h", d, o)
    u, v = struct.unpack_from("<2H", d, o + 8)
    qv.append((qx, qy, qz))
    uv.append((u, v))
idx = struct.unpack_from("<%dI" % (nt * 3), d, idx_off)

# grid coords: local x = i/256, extent 0.0625 -> q = round(i*32767/16)
def grid_i(q):
    return round(q * 16 / 32767)


# each tri's 3 verts are 3 of a cell's 4 corners -> the cell
tri_cell = []
for t in range(nt):
    ii = [grid_i(qv[idx[t * 3 + k]][0]) for k in range(3)]
    jj = [grid_i(qv[idx[t * 3 + k]][1]) for k in range(3)]
    assert max(ii) - min(ii) <= 1 and max(jj) - min(jj) <= 1, (t, ii, jj)
    tri_cell.append((min(ii), min(jj)))
# both tris of cell (i,j) [OBJ order: cell (i,j) -> tris 2*(j*16+i), +1]
cell_tris = {}
for t, cell in enumerate(tri_cell):
    cell_tris.setdefault(cell, []).append(t)
for c, ts in cell_tris.items():
    assert len(ts) == 2, (c, ts)  # the quilt: every cell exactly 2 tris

# ---- the LOD levels' tri sets + per-level cell coverage ----
level_tris = []
for (ids, _e, _c, _r) in lods:
    ts = set()
    for m in ids:
        tf, tc = mls[m][0], mls[m][1]
        ts.update(range(tf, tf + tc))
    level_tris.append(ts)

def solid_cells(k):
    return {c for c, ts in cell_tris.items() if all(t in level_tris[k] for t in ts)}


def empty_cells(k):
    return {c for c, ts in cell_tris.items() if not any(t in level_tris[k] for t in ts)}


print("\n---- per-level coverage (bank these) ----")
for k in range(n_lod):
    so, em = solid_cells(k), empty_cells(k)
    print("LOD%d: %d tris, %d solid cells, %d empty cells (of 256)"
          % (k, len(level_tris[k]), len(so), len(em)))

# ---- the textured probe table (S=4096: cell centers = texel centers) ----
# camera: world = local*S + T, T=(0,0,0); px = 2*world -> cell (i,j)
# center local ((i+.5)/256,(j+.5)/256) -> px (32i+16, 32j+16).
# NOTE the page's quadrant layout (the forge decode's standing
# convention, byte-identical to the v49 fixture's atlas): rect rows 0-3
# are RED|GREEN, rows 4-7 BLUE|WHITE — the labels below name the ACTUAL
# page color each cell samples (the quadrant-boundary cells are the
# off-by-one pins: a rect lie of 1 texel flips them to the neighbor).
def cell_color(i, j):
    """NEAREST texel the cell's interior samples: uv=(i/16..) -> texel
    (i//2, j//2); exact rational margins (a quarter texel)."""
    tx, ty = i // 2, j // 2
    return pal[(tx, ty)]


print("\n---- the textured probes (S=4096, bank these) ----")
TEX_PROBES = []
for (name, i, j) in [
    ("T1 TL corner cell", 0, 0), ("T2 TL interior cell", 1, 1),
    ("T3 BL-quad top cell", 0, 8), ("T4 BL-quad interior cell", 1, 9),
    ("T5 TL quadrant (red)", 2, 2), ("T6 TR quadrant (green)", 12, 2),
    ("T7 BL quadrant (blue)", 2, 12), ("T8 BR quadrant (white)", 12, 12),
    ("T9 x-boundary last-L (blue)", 7, 8), ("T10 x-boundary first-R (green)", 8, 7),
    ("T11 y-boundary cell", 8, 8), ("T12 far corner", 15, 15),
    ("T13 left edge mid", 0, 5), ("T14 bottom edge mid", 5, 0),
    ("T15 center", 8, 8),
]:
    c = cell_color(i, j)
    px, py = 32 * i + 16, 32 * j + 16
    TEX_PROBES.append((name, px, py, c))
    print('("%s", %d, %d, [%d, %d, %d])' % (name, px, py, c[0], c[1], c[2]))

# ---- the LOD per-level probes (S=4096, cell centers) ----
print("\n---- the per-level LOD probes (S=4096, bank these) ----")
LOD_PROBES = []
for k in range(n_lod):
    so, em = sorted(solid_cells(k)), sorted(empty_cells(k))
    # 3 solid + 2 empty per level, spread across the field
    picks = [so[0], so[len(so) // 2], so[-1]] if len(so) >= 3 else so
    epicks = [em[0], em[-1]] if len(em) >= 2 else em
    for (i, j) in picks:
        c = cell_color(i, j)
        LOD_PROBES.append((k, i, j, c))
        print('LOD%d SOLID cell(%d,%d) px(%d,%d) -> %r' % (k, i, j, 32 * i + 16, 32 * j + 16, c[:3]))
    for (i, j) in epicks:
        LOD_PROBES.append((k, i, j, None))
        print('LOD%d EMPTY cell(%d,%d) px(%d,%d) -> bg' % (k, i, j, 32 * i + 16, 32 * j + 16))

# ---- the selection rule (the documented host policy) ----
# px_per_local = 2*S; err_px = max_error * px_per_local; budget = 4px
# (the card's lod_max_err_px); pick the FIRST ladder level that fits,
# else FULL. (The ladder is a merge LOG — each level's max_error is its
# own merge's bound growth, not a monotone coarseness — so a budget walk
# reaches {LOD0, LOD4, full} on this fixture; the mid levels are drawn
# explicitly by the per-level pass.)
print("\n---- the selection rule per camera (bank these) ----")
BUDGET = 4.0


def pick_level(S):
    ppx = 2.0 * S
    for k, (ids, maxerr, _c, _r) in enumerate(lods):
        if maxerr * ppx <= BUDGET:
            return k
    return None  # full


def cell_axis(S, a):
    """The probe pixel index whose center lands inside cell axis-index
    `a` at camera S (a_cam = S/128; px = (clip+1)/2*512)."""
    ac = S / 128.0
    lo = ac * a
    hi = ac * (a + 1)
    P = int(round((lo + hi) / 2.0 - 0.5))
    assert lo <= P + 0.5 < hi, (S, a, P, lo, hi)
    margin = min(P + 0.5 - lo, hi - (P + 0.5))
    assert margin >= 0.25, (S, a, P, margin)
    return P


def cell_px(S, i, j):
    return (cell_axis(S, i), cell_axis(S, j))


for S in (128.0, 260.0, 384.0):
    ppx = 2.0 * S
    why = ["L%d:%.3f" % (k, lods[k][1] * ppx) for k in range(n_lod)]
    pick = pick_level(S)
    if pick is None:
        print("S=%g: none fits (%s) -> FULL (all meshlets)" % (S, " ".join(why)))
    else:
        so = solid_cells(pick)
        print("S=%g: pick LOD%d (%s) -> %d solid cells"
              % (S, pick, " ".join(why), len(so)))

# the selection probes: near camera (S=128) picks LOD0 (93 solid cells,
# real holes); mid (S=260) picks LOD4 (all); far (S=384) picks FULL.
print("\n---- the selection probes (bank these) ----")
near = solid_cells(0)
near_empty = empty_cells(0)
for (name, i, j) in [("near SOLID (4,6)", 4, 6), ("near SOLID (11,3)", 11, 3),
                     ("near SOLID (15,9)", 15, 9),
                     ("near EMPTY (0,0)", 0, 0), ("near EMPTY (15,15)", 15, 15),
                     ("near EMPTY (8,12)", 8, 12)]:
    px, py = cell_px(128.0, i, j)
    print('S=128 %-22s cell(%d,%d) px(%d,%d) -> %s'
          % (name, i, j, px, py, "art" if (i, j) in near else "bg"))
# mid/far: everything inside the block is art, outside is bg
for (S, name, i, j) in [(260.0, "mid SOLID (8,8)", 8, 8), (260.0, "mid SOLID (2,14)", 2, 14),
                        (384.0, "far SOLID (8,8)", 8, 8), (384.0, "far SOLID (0,15)", 0, 15)]:
    px, py = cell_px(S, i, j)
    print('S=%g %-22s cell(%d,%d) px(%d,%d) -> art' % (S, name, i, j, px, py))
# outside the model block (local span 0.0625 -> world S*0.0625 = S/16
# -> px S/32; at S=260 the block is [0,32.5) px, at S=384 [0,48) px)
print('S=260 OUTSIDE block          px(40,40) -> bg')
print('S=384 OUTSIDE block          px(60,60) -> bg')

# ---- the full-image color set (the impossible-color scan) ----
print("\n---- the scan set (bg + the rect palette) ----")
bg = (8, 12, 20)
scan = sorted(set([bg] + [c[:3] for c in distinct]))
print("allowed colors: %r" % (scan,))
print("anything else in the full image = FAIL (bilinear bleed / rect lie)")

# ---------------------------------------------------------------------------
# v52: the browser gate's expectations (the editor's pak viewport legs).
# Configs (each = one chromium boot against gate/webquilt.lilapak):
#   QP_f1    S=4096, FULL mesh, textured — the texel-exact probe table
#            (cell centers land on texel centers; NEAREST is exact, tol 0)
#   QL2_f1   S=4096, explicit LOD2 — the mid-level coverage pins (a level
#            NO budget walk can reach: the merge log's errors are not
#            monotone, only the explicit selector draws it)
#   QS128_f1 S=128,  AUTO policy -> LOD0 (93 solid cells, real holes)
#   QS260_f1 S=260,  AUTO policy -> LOD4 (the terminal cluster)
#   QS384_f1 S=384,  AUTO policy -> FULL (the fallback)
# The selection rule is the documented host policy: err_px = max_error *
# 2*S, the FIRST level fitting the 4px budget, else full.
# ---------------------------------------------------------------------------
if args.emit:
    def probe(label, x, y, c, tol=0):
        return {"label": label, "x": x, "y": y, "rgba": list(c[:3]), "tol": tol}

    E = {}
    # QP_f1 — the textured table, verbatim from TEX_PROBES
    E["QP_f1"] = [probe(n, px, py, c) for (n, px, py, c) in TEX_PROBES]
    # QL2_f1 — explicit LOD2: 3 solid + 2 empty cell centers (S=4096 grid)
    E["QL2_f1"] = []
    for (k, i, j, c) in LOD_PROBES:
        if k != 2:
            continue
        px, py = 32 * i + 16, 32 * j + 16
        if c is None:
            E["QL2_f1"].append(probe("L2 EMPTY cell(%d,%d)" % (i, j), px, py, bg))
        else:
            E["QL2_f1"].append(probe("L2 SOLID cell(%d,%d)" % (i, j), px, py, c))
    # the selection legs: SOLID cells carry the cell's palette color (the
    # draws are textured), EMPTY cells and everything OUTSIDE the model
    # block carry bg
    E["QS128_f1"] = []
    for (name, i, j) in [("near SOLID (4,6)", 4, 6), ("near SOLID (11,3)", 11, 3),
                         ("near SOLID (15,9)", 15, 9),
                         ("near EMPTY (0,0)", 0, 0), ("near EMPTY (15,15)", 15, 15),
                         ("near EMPTY (8,12)", 8, 12)]:
        px, py = cell_px(128.0, i, j)
        c = cell_color(i, j) if (i, j) in near else bg
        E["QS128_f1"].append(probe(name, px, py, c))
    E["QS260_f1"] = [
        probe("mid SOLID (8,8)", *cell_px(260.0, 8, 8), cell_color(8, 8)),
        probe("mid SOLID (2,14)", *cell_px(260.0, 2, 14), cell_color(2, 14)),
        probe("mid OUTSIDE block", 40, 40, bg),
    ]
    E["QS384_f1"] = [
        probe("far SOLID (8,8)", *cell_px(384.0, 8, 8), cell_color(8, 8)),
        probe("far SOLID (0,15)", *cell_px(384.0, 0, 15), cell_color(0, 15)),
        probe("far OUTSIDE block", 60, 60, bg),
    ]
    # the shape/scan bits the gate leg asserts against the LIVE engine
    # views (the two-implementation pin: these bits re-derive in-page from
    # lila_pak_* and must match the file exactly)
    lman_raw = data[regions[0][2]:regions[0][2] + regions[0][3]]
    need = b'"render": {"kind":"mesh","tex":0}'
    assert need in lman_raw, "the manifest needle moved — update the emit"
    shape = {
        "n_regions": n_regions,
        "regions": [[t.decode(), i, l] for (t, i, _o, l) in regions],
        "meshes": [{"entity": m0["entity"], "verts": nv, "tris": nt,
                    "meshlets": n_ml, "lods": n_lod,
                    "render": m0["render"]}],
        "bbox": {"min": list(bb_min), "ext": list(bb_ext)},
        "meshlets": [[tf, tc, vf, vc] for (tf, tc, vf, vc, _c, _r) in mls],
        "ladder": [{"ids": ids, "max_error": me} for (ids, me, _c, _r) in lods],
        "atlas": {"page": [aw, ah], "rect": [rx, ry, rw, rh], "tex": tex_bind},
        "manifest_needle": need.decode(),
    }
    out = {
        "shape": shape,
        # the AUTO pick per camera scale (null = the full fallback)
        "picks": {"128": pick_level(128.0), "260": pick_level(260.0),
                  "384": pick_level(384.0)},
        "budget": BUDGET,
        "bg": list(bg),
        "scan": [list(c) for c in scan],
    }
    out.update(E)
    import os
    os.makedirs(args.emit, exist_ok=True)
    with open(os.path.join(args.emit, "quilt_expectations.json"), "w") as f:
        json.dump(out, f, indent=1)
    print("\nemitted %s/quilt_expectations.json: %s" %
          (args.emit, " ".join("%s=%d" % (k, len(E[k])) for k in E)))

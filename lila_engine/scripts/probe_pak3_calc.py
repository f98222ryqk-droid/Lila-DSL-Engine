#!/usr/bin/env python3
"""probe_pak3_calc.py — the v59 derivation instrument (the file-side pin).

Parses the committed demo/forge_multipak/game.lilapak IN PURE PYTHON (no
engine) — plus the source crate.glb itself — and derives everything the
wgpu host's --probe-pak3 leg banks and the editor's ML/MB web legs
consume:

  * the region manifest (TWO MESH regions — the multi-mesh file landed)
    + both meshes' FGM1 feeds (verts/tris/meshlets/bbox/bbox bits);
  * THE FILTER PROOF: crate.glb's own JSON carries THREE meshes ('lid',
    'box', one unnamed) while the pak carries TWO MESH regions — the
    #mesh-name selector filtered, provably (the file side of the
    non-vacuity the legs pin as mesh_count == 2);
  * the ATLS rect + the ATL1 texel palette (the ground truth the GPU
    samples — read from the region bytes, not the ppm);
  * PASS A (the tinted depth render, both meshes together):
      lid  S=16, T=(0,0,200)  -> the full 512px viewport, FAR
      box  S=8,  T=(64,64,0)  -> the center [128,384)^2 square, NEAR
    drawn near-first (box, then lid) so a broken depth test paints the
    far lid over the near box and the overlap probes fail. Probes ride
    CELL QUARTER-POINTS (strictly inside one tri, margins from the
    cell's anti-diagonal) and carry the COVERING-TRI ORDINAL — the
    tri's position in the FGM1's own (meshlet-reordered) index stream,
    so an index stream served from the wrong offset fails even if the
    pixels happen not to;
  * PASS B/C (the per-mesh textured renders, each mesh ALONE at
    S=16, T=(0,0)): cell centers land EXACTLY on texel centers (the
    lid's uv (i/8, j/8): one texel per cell; the box's uv
    ((2+i)/8, (2+j)/8): the art's CENTER 4x4 texel block, spanning both
    quadrant boundaries — a mini four-quadrant, strongly discriminant
    from the lid's render: the per-mesh selection's non-vacuity pin);
  * the impossible-color scan sets + the box-region leak bounds.

The leg banks these tables as constants; the leg ALSO re-derives them
live from the ENGINE's views at runtime (the two-implementation pin).
If the engine ever serves a view that disagrees with the file, the leg
fails.
"""
import struct, sys, json, argparse

ap = argparse.ArgumentParser()
ap.add_argument("pak", nargs="?", default="demo/forge_multipak/game.lilapak")
ap.add_argument("--glb", nargs="?", default="demo/forge_multipak/crate.glb")
ap.add_argument("--emit", metavar="DIR", default=None,
                help="write <DIR>/crate_expectations.json for the web gate")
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
assert len(meshes) == 2, "the multi pak carries exactly TWO mesh rows"
for m in meshes:
    print("\nmesh: %r verts=%d tris=%d meshlets=%d lods=%d quantized=%s render=%r"
          % (m["entity"], m["verts"], m["tris"], m["meshlets"], m["lods"],
             m["quantized"], m["render"]))

# ---- THE FILTER PROOF: the source file carries THREE meshes ----
glb = open(args.glb, "rb").read()
assert glb[0:4] == b"glTF"
jl, js = struct.unpack_from("<II", glb, 12)
doc = json.loads(glb[20:20 + jl])
file_meshes = doc["meshes"]
file_names = [m.get("name") for m in file_meshes]
assert len(file_meshes) == 3 and file_names == ["lid", "box", None], file_names
print("\nTHE FILTER: crate.glb carries 3 meshes %r (one unnamed — names are"
      " the only address); the pak carries 2 MESH regions (Lid, Box)"
      % (file_names,))

# ---- the ATLS rect + the ATL1 texel palette (the ground truth) ----
atl1_reg = atls_reg = None
for (tag, idx, off, ln) in regions:
    if tag == b"ATL1":
        atl1_reg = (off, ln)
    if tag == b"ATLS":
        atls_reg = (off, ln)
assert atl1_reg and atls_reg
aw, ah = struct.unpack_from("<II", data, atl1_reg[0])
cnt, = struct.unpack_from("<H", data, atls_reg[0])
rects = []
p = atls_reg[0] + 2
for i in range(cnt):
    sprite, tex, x, y, w, h = struct.unpack_from("<HHHHHH", data, p)
    rects.append((sprite, tex, x, y, w, h))
    p += 12
print("\natlas page: %dx%d (%dB), %d rect(s): %r" % (aw, ah, atl1_reg[1], cnt, rects))
tex_bind = meshes[0]["render"].get("tex")
row = [r for r in rects if r[1] == tex_bind]
assert len(row) == 1, "the meshes' tex binding must name exactly one ATLS row"
sprite, tex, rx, ry, rw, rh = row[0]
print("mesh tex binding: tex=%d -> rect (%d,%d %dx%d) — BOTH meshes bind it" % (tex_bind, rx, ry, rw, rh))


def texel(x, y):
    """The ATL1 page texel (x,y) as (r,g,b,a) — the bytes the GPU samples."""
    o = atl1_reg[0] + 8 + (y * aw + x) * 4
    return tuple(data[o:o + 4])


pal = {}
for y in range(rh):
    for x in range(rw):
        pal[(x, y)] = texel(rx + x, ry + y)
distinct = sorted(set(pal.values()))
print("rect palette (%d distinct): %r" % (len(distinct), distinct))

# ---- the TWO MESH regions (FGM1) ----
mreg = [(i, r) for i, r in enumerate(regions) if r[0] == b"MESH"]
assert len(mreg) == 2, "the pak must carry TWO MESH regions"

MS = []  # per-mesh derivations
for k, (ri, (tag, idx, off, ln)) in enumerate(mreg):
    d = data[off:off + ln]
    assert d[:4] == b"FGM1"
    nv, nt = struct.unpack_from("<II", d, 4)
    bb_min = struct.unpack_from("<3f", d, 12)
    bb_ext = struct.unpack_from("<3f", d, 24)
    verts_off = 36
    idx_off = 36 + nv * 12
    n_ml, = struct.unpack_from("<I", d, idx_off + nt * 12)
    ml_off = idx_off + nt * 12 + 4
    mls = []
    p = ml_off
    for kk in range(n_ml):
        tf, tc, vf, vc = struct.unpack_from("<IIII", d, p)
        mls.append((tf, tc, vf, vc))
        p += 32
    n_lod, = struct.unpack_from("<I", d, p)
    assert n_lod == 0, "the v59 fixture's meshes carry no LOD ladder"
    qv, uv = [], []
    for i in range(nv):
        o = verts_off + i * 12
        qx, qy, qz = struct.unpack_from("<3h", d, o)
        u, v = struct.unpack_from("<2H", d, o + 8)
        qv.append((qx, qy, qz))
        uv.append((u, v))
    idx = struct.unpack_from("<%dI" % (nt * 3), d, idx_off)
    # the f64 dequant (the host recipe): pos = bb_min + q/32767*bb_ext
    f64v = []
    for (qx, qy, qz) in qv:
        f64v.append((bb_min[0] + qx / 32767.0 * bb_ext[0],
                     bb_min[1] + qy / 32767.0 * bb_ext[1],
                     bb_min[2] + qz / 32767.0 * bb_ext[2]))
    f64uv = [(u / 65535.0, v / 65535.0) for (u, v) in uv]
    # the cell grid, INFERRED from the live verts (the walk's own rule):
    # the min positive delta among sorted unique dequantized x = the cell
    # step; ncells = round(ext/step)
    xs = sorted(set(round(v[0], 9) for v in f64v))
    step = round(min(b - a for a, b in zip(xs, xs[1:])), 9)
    ncells = int(round(bb_ext[0] / step))
    us = sorted(set(round(u, 9) for u, _ in f64uv))
    uv_step = round(min(b - a for a, b in zip(us, us[1:])), 9)
    print("\nMESH region %d (entity %r): nv=%d nt=%d meshlets=%r" % (ri, meshes[k]["entity"], nv, nt, mls))
    print("  bb_min=%r bb_ext=%r (ext bits %08x %08x %08x)"
          % (bb_min, bb_ext,
             struct.unpack("<I", struct.pack("<f", bb_ext[0]))[0],
             struct.unpack("<I", struct.pack("<f", bb_ext[1]))[0],
             struct.unpack("<I", struct.pack("<f", bb_ext[2]))[0]))
    print("  cell grid: step=%r ncells=%d uv_step=%r (inferred from the verts)"
          % (step, ncells, uv_step))
    # per-tri cell + side: the 3 corners are 3 of a cell's 4 corners; the
    # tri carrying the cell's MIN corner is the 'a' side, the other 'd'
    def cell_of(x, y):
        return (int(round(x / step)), int(round(y / step)))
    tri_cell = []
    for t in range(nt):
        pts = [f64v[idx[t * 3 + kk]] for kk in range(3)]
        cis = [cell_of(p[0], p[1]) for p in pts]
        ci = min(c[0] for c in cis)
        cj = min(c[1] for c in cis)
        assert max(c[0] for c in cis) - ci <= 1 and max(c[1] for c in cis) - cj <= 1
        # side: does this tri carry the cell's min-corner vert?
        has_min = any(abs(p[0] - ci * step) < 1e-9 and abs(p[1] - cj * step) < 1e-9 for p in pts)
        tri_cell.append((ci, cj, "a" if has_min else "d"))
    # the cell -> its 4 corner verts' uvs (from the two tris)
    cell_uv_min = {}
    for t, (ci, cj, _side) in enumerate(tri_cell):
        for kk in range(3):
            v = idx[t * 3 + kk]
            key = (ci, cj)
            u, vv = f64uv[v]
            cur = cell_uv_min.get(key)
            if cur is None or (u + vv) < (cur[0] + cur[1]):
                cell_uv_min[key] = (u, vv)
    MS.append({
        "entity": meshes[k]["entity"], "region": ri, "nv": nv, "nt": nt,
        "mls": mls, "bb_min": bb_min, "bb_ext": bb_ext,
        "idx": idx, "f64v": f64v, "f64uv": f64uv,
        "step": step, "ncells": ncells, "uv_step": uv_step,
        "tri_cell": tri_cell, "cell_uv_min": cell_uv_min,
    })

# ---- the cameras (the leg's constants, shared by the emit) ----
# PASS A (tinted, depth): lid S=16 T=(0,0,200) full-viewport FAR;
#                          box S=8  T=(64,64,0) center square NEAR.
# PASS B/C (textured, per-mesh alone): S=16, T=(0,0).
# screen: px = (a*x + tx/128)*256 ; py = (a*y + ty/128)*256 (top-down).
CAM_A = [(16.0, 0.0, 0.0, 200.0), (8.0, 64.0, 64.0, 0.0)]   # [lid, box]
CAM_SOLO = (16.0, 0.0, 0.0, 0.0)
TINTS = [[0, 200, 255], [255, 130, 0]]  # [lid cyan, box orange]
BG = [8, 12, 20]


def screen(m, x, y, cam):
    s, tx, ty, _tz = cam
    a = s / 128.0
    return (a * x + tx / 128.0) * 256.0, (a * y + ty / 128.0) * 256.0


def covering_ordinal(m, px, py, cam):
    """The tri (position in the FGM1's own index stream) whose interior
    contains the probe, derived by point-in-tri over the live verts."""
    s, tx, ty, _tz = cam
    a = s / 128.0
    lx = (px / 256.0 - tx / 128.0) / a
    ly = (py / 256.0 - ty / 128.0) / a
    best = None
    for t in range(m["nt"]):
        pts = [m["f64v"][m["idx"][t * 3 + kk]] for kk in range(3)]
        # barycentric containment (inclusive edges are fine: probes carry
        # large margins by construction)
        (x1, y1), (x2, y2), (x3, y3) = [(p[0], p[1]) for p in pts]
        d = (y2 - y3) * (x1 - x3) + (x3 - x2) * (y1 - y3)
        if abs(d) < 1e-12:
            continue
        l1 = ((y2 - y3) * (lx - x3) + (x3 - x2) * (ly - y3)) / d
        l2 = ((y3 - y1) * (lx - x3) + (x1 - x3) * (ly - y3)) / d
        l3 = 1.0 - l1 - l2
        if l1 >= -1e-9 and l2 >= -1e-9 and l3 >= -1e-9:
            best = t  # the LAST covering tri wins ties (probes avoid edges)
    return best


def cell_quarter_px(m, ci, cj, fx, fy, cam):
    x = (ci + fx) * m["step"]
    y = (cj + fy) * m["step"]
    return screen(m, x, y, cam)


# ---- PASS A: the tinted depth render's probe table ----
print("\n---- PASS A probes (tinted depth render; bank these) ----")
A_PROBES = []
# ring cells (lid-only; the box's screen region is [128,384)^2)
for (name, ci, cj, fx, fy) in [
    ("A1 lid ring c(0,0) q(.25,.25)", 0, 0, 0.25, 0.25),
    ("A2 lid ring c(0,0) q(.75,.75)", 0, 0, 0.75, 0.75),
    ("A3 lid ring c(7,7) q(.25,.25)", 7, 7, 0.25, 0.25),
    ("A4 lid ring c(7,0) q(.75,.75)", 7, 0, 0.75, 0.75),
    ("A5 lid ring c(1,3) q(.25,.25)", 1, 3, 0.25, 0.25),
    ("A6 lid ring c(5,1) q(.75,.75)", 5, 1, 0.75, 0.75),
]:
    px, py = cell_quarter_px(MS[0], ci, cj, fx, fy, CAM_A[0])
    o = covering_ordinal(MS[0], px, py, CAM_A[0])
    assert o is not None, (name, px, py)
    A_PROBES.append((name, 0, round(px), round(py), o, TINTS[0]))
    print('("%s", mesh=%d, px %d, %d, tri %d, %r)' % (name, 0, round(px), round(py), o, TINTS[0]))
# overlap cells (the box's region — the NEAR mesh wins the depth test)
for (name, ci, cj, fx, fy) in [
    ("A7 box overlap c(0,0) q(.25,.25)", 0, 0, 0.25, 0.25),
    ("A8 box overlap c(3,3) q(.75,.75)", 3, 3, 0.75, 0.75),
    ("A9 box overlap c(1,2) q(.75,.75)", 1, 2, 0.75, 0.75),
    ("A10 box overlap c(2,1) q(.25,.25)", 2, 1, 0.25, 0.25),
    ("A11 box overlap c(3,0) q(.75,.75)", 3, 0, 0.75, 0.75),
    ("A12 box overlap c(0,3) q(.25,.25)", 0, 3, 0.25, 0.25),
    ("A13 box edge c(0,0) q(.125,.125)", 0, 0, 0.125, 0.125),
]:
    px, py = cell_quarter_px(MS[1], ci, cj, fx, fy, CAM_A[1])
    o = covering_ordinal(MS[1], px, py, CAM_A[1])
    assert o is not None, (name, px, py)
    A_PROBES.append((name, 1, round(px), round(py), o, TINTS[1]))
    print('("%s", mesh=%d, px %d, %d, tri %d, %r)' % (name, 1, round(px), round(py), o, TINTS[1]))

# the leak bounds: the box's tint may appear only inside [126,386)^2
print("leak bounds: box-tint pixels must stay inside px [126,386)^2")
# the scan set (pass A)
scan_a = sorted(set(tuple(BG) + tuple(TINTS[0]) + tuple(TINTS[1])))
print("PASS A scan set: %r" % (scan_a,))

# ---- PASS B/C: the per-mesh textured probe tables (cell centers) ----


def cell_center_color(m, ci, cj):
    """The NEAREST texel the cell's CENTER samples: the min-corner uv
    (from the live verts) + half the uv step -> floor(*8) -> the texel."""
    u0, v0 = m["cell_uv_min"][(ci, cj)]
    uc = u0 + m["uv_step"] / 2.0
    vc = v0 + m["uv_step"] / 2.0
    tx = int(uc * 8)
    ty = int(vc * 8)
    assert 0 <= tx < 8 and 0 <= ty < 8, (ci, cj, uc, vc)
    return pal[(tx, ty)], (tx, ty)


print("\n---- PASS B probes (lid alone, textured; bank these) ----")
B_PROBES = []
for (name, ci, cj) in [
    ("B1 lid c(0,0) -> texel (0,0)", 0, 0),
    ("B2 lid c(3,0) x-boundary last-L", 3, 0),
    ("B3 lid c(4,0) x-boundary first-R", 4, 0),
    ("B4 lid c(7,0)", 7, 0),
    ("B5 lid c(0,3) y-boundary last-T", 0, 3),
    ("B6 lid c(0,4) y-boundary first-B", 0, 4),
    ("B7 lid c(4,4) both boundaries", 4, 4),
    ("B8 lid c(3,3) TL quadrant inner corner", 3, 3),
    ("B9 lid c(7,7) far corner", 7, 7),
    ("B10 lid c(2,6)", 2, 6),
    ("B11 lid c(6,2)", 6, 2),
    ("B12 lid c(5,5)", 5, 5),
]:
    c, (tx, ty) = cell_center_color(MS[0], ci, cj)
    px, py = cell_quarter_px(MS[0], ci, cj, 0.5, 0.5, CAM_SOLO)
    B_PROBES.append((name, round(px), round(py), list(c[:3])))
    print('("%s", px %d, %d, %r)  [texel (%d,%d)]' % (name, round(px), round(py), list(c[:3]), tx, ty))

print("\n---- PASS C probes (box alone, textured; bank these) ----")
C_PROBES = []
for (name, ci, cj) in [
    ("C1 box c(0,0) -> texel (1,1)", 0, 0),
    ("C2 box c(1,0)", 1, 0),
    ("C3 box c(2,0) x-boundary last-L", 2, 0),
    ("C4 box c(3,0) x-boundary first-R", 3, 0),
    ("C5 box c(0,2) y-boundary last-T", 0, 2),
    ("C6 box c(2,2)", 2, 2),
    ("C7 box c(3,3) far corner", 3, 3),
    ("C8 box c(0,3) y-boundary first-B", 0, 3),
    ("C9 box c(1,2)", 1, 2),
    ("C10 box c(3,2)", 3, 2),
]:
    c, (tx, ty) = cell_center_color(MS[1], ci, cj)
    px, py = cell_quarter_px(MS[1], ci, cj, 0.5, 0.5, CAM_SOLO)
    C_PROBES.append((name, round(px), round(py), list(c[:3])))
    print('("%s", px %d, %d, %r)  [texel (%d,%d)]' % (name, round(px), round(py), list(c[:3]), tx, ty))

scan_bc = sorted(set([tuple(BG)] + [tuple(c[:3]) for c in distinct]))
print("\nPASS B/C scan set: %r" % (scan_bc,))

# ---------------------------------------------------------------------------
# --emit: the browser gate's expectations (the editor's ML/MB pak legs).
# Configs (each = one chromium boot against gate/webcrate.lilapak):
#   ML_f1  mesh 0 (Lid) alone, S=16, FULL — the lid's texel table (one
#          texel per cell; the quadrant + boundary pins)
#   MB_f1  mesh 1 (Box) alone, S=16, FULL — the box's texel table (the
#          CENTER 4x4 texel block — a mini four-quadrant; rendering the
#          lid instead FAILS every probe: the mesh-selection pin)
# The shape pin covers BOTH meshes' feeds (the multi-mesh pak's shape).
# ---------------------------------------------------------------------------
if args.emit:
    def probe(label, x, y, c, tol=0):
        return {"label": label, "x": x, "y": y, "rgba": list(c[:3]), "tol": tol}

    lman_raw = data[regions[0][2]:regions[0][2] + regions[0][3]]
    need = b'"render": {"kind":"mesh","tex":0}'
    assert need in lman_raw, "the manifest needle moved — update the emit"
    assert b"Lid" in lman_raw and b"Box" in lman_raw, "the entity names moved"
    shape = {
        "kind": "multi",
        "n_regions": n_regions,
        "regions": [[t.decode(), i, l] for (t, i, _o, l) in regions],
        "file_meshes": file_names,  # the filter proof: 3 in the file...
        "meshes": [{
            "entity": MS[k]["entity"], "verts": MS[k]["nv"], "tris": MS[k]["nt"],
            "meshlets": len(MS[k]["mls"]), "lods": 0,
            "render": meshes[k]["render"],
            "bbox": {"min": list(MS[k]["bb_min"]), "ext": list(MS[k]["bb_ext"])},
            "meshlets_rows": [list(ml) for ml in MS[k]["mls"]],
            "ladder": [],
            "grid": [MS[k]["step"], MS[k]["ncells"], MS[k]["uv_step"]],
        } for k in range(2)],
        "atlas": {"page": [aw, ah], "rect": [rx, ry, rw, rh], "tex": tex_bind},
        "manifest_needle": need.decode(),
    }
    out = {
        "shape": shape,
        "bg": list(BG),
        "scan": [list(c) for c in scan_bc],
    }
    out["ML_f1"] = [probe(n, px, py, c) for (n, px, py, c) in B_PROBES]
    out["MB_f1"] = [probe(n, px, py, c) for (n, px, py, c) in C_PROBES]
    import os
    os.makedirs(args.emit, exist_ok=True)
    with open(os.path.join(args.emit, "crate_expectations.json"), "w") as f:
        json.dump(out, f, indent=1)
    print("\nemitted %s/crate_expectations.json: %s"
          % (args.emit, " ".join("%s=%d" % (k, len(out[k])) for k in ("ML_f1", "MB_f1"))))

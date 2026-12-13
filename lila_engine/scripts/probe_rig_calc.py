#!/usr/bin/env python3
"""probe_rig_calc.py — the v61 three-way pin (pure Python, zero engine).

THE WALK: the source .glb -> the EXPECTED rig tables (re-derived from the
file's own bytes: the parents-first reorder, the joint_remap, the Q0.8-of-256
weight law with residual absorption, the column-major IBMs) vs the ACTUAL
RIG1 region bytes inside the sealed .lilapak (parsed from its own bytes:
LPAK header, TOC, per-region sha256) — and the pairing proof: every RIG1
influence row matched to its MESH-section packed vert through the
quantized-cell identity (row i pairs with MESH vert i, the construction
law; the identification proves the ride survived the meshlet join order).

Also mirrors the runtime's own FGM1 validator (pak.zig loadMesh): the
exact-consumption law ("a trailing byte is a lie"), the meshlet tiling
laws, the index range law — so the MESH half is re-verified even though
zero engine bytes moved this rung.

Usage: probe_rig_calc.py [root] (default: the repo root; walks
demo/forge_skinrig/rigstrip.glb + game.lilapak + game.forgepack).
"""
import json
import hashlib
import math
import os
import struct
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIX = os.path.join(ROOT, "demo", "forge_skinrig")

fails = 0
checks = 0


def chk(cond, what):
    global fails, checks
    checks += 1
    if not cond:
        print("  FAIL: %s" % what)
        fails += 1


def rd_f32(p):
    return struct.unpack("<f", p)[0]


def rd_i16(p):
    return struct.unpack("<h", p)[0]


def rd_u16(p):
    return struct.unpack("<H", p)[0]


def rd_u32(p):
    return struct.unpack("<I", p)[0]


def rd_i32(p):
    return struct.unpack("<i", p)[0]


# ----------------------------------------------------------------------------
# 1. THE SOURCE WALK — rigstrip.glb decoded from its own bytes
# ----------------------------------------------------------------------------
def read_glb(path):
    blob = open(path, "rb").read()
    assert blob[0:4] == b"glTF", "not a glb"
    js_len = rd_u32(blob[12:16])
    js = json.loads(blob[20:20 + js_len])
    # GLB layout: 12B header + [8B + JSON] + [8B + BIN] — the BIN chunk's
    # header sits at 20+js_len, its payload at 28+js_len
    bin_len = rd_u32(blob[20 + js_len:24 + js_len])
    body = blob[28 + js_len:28 + js_len + bin_len]
    return js, body


def acc_bytes(js, body, ai):
    acc = js["accessors"][ai]
    view = js["bufferViews"][acc["bufferView"]]
    off = view.get("byteOffset", 0)
    n = acc["count"]
    comp, ctype = acc["type"], acc["componentType"]
    width = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}[comp]
    fmt = {5120: "b", 5121: "B", 5122: "h", 5123: "H", 5126: "f"}[ctype]
    sz = struct.calcsize("<" + fmt)
    out = []
    for i in range(n):
        vals = struct.unpack_from("<" + fmt * width, body, off + i * width * sz)
        out.append(list(vals))
    return out


def expected_rig(js, body):
    """Re-derive the landed rig: the parents-first reorder + joint_remap
    (glTF.rs's own law: stable sort by node depth, ties by original slot),
    the per-vertex joint id remap, quant_weights_q8 (round half away from
    zero on positives = floor(x + 0.5), the max-weight slot absorbs the
    residual), the IBM permutation."""
    nodes = js["nodes"]
    joints_list = js["skins"][0]["joints"]  # old slot -> node index
    njslots = len(joints_list)

    # node depth over the parent chains (walk 'children' edges)
    parent_of = {}
    for ni, nd in enumerate(nodes):
        for ch in nd.get("children", []):
            parent_of[ch] = ni

    def depth(ni):
        d, cur = 0, ni
        while cur in parent_of:
            cur = parent_of[cur]
            d += 1
        return d

    # the parents-first reorder: stable sort by (depth, original slot)
    order = sorted(range(njslots), key=lambda old: (depth(joints_list[old]), old))
    remap = [0] * njslots  # old slot -> new slot
    for new, old in enumerate(order):
        remap[old] = new

    # per-slot parent (the nearest JOINT ancestor, in NEW slots; -1 root)
    parents = []
    for old in range(njslots):
        ni = joints_list[old]
        p = parent_of.get(ni)
        par = -1
        while p is not None:
            if p in joints_list:
                # the parent's NEW slot = remap[old slot of the parent]
                par = remap[joints_list.index(p)]
                break
            p = parent_of.get(p)
        parents.append(par)
    parents_new = [None] * njslots
    for old in range(njslots):
        parents_new[remap[old]] = parents[old]

    # IBMs permuted into the new space
    mats = acc_bytes(js, body, js["skins"][0]["inverseBindMatrices"])
    mats_new = [None] * njslots
    for old in range(njslots):
        mats_new[remap[old]] = mats[old]

    # rest TRS per node, permuted
    tr_new = [None] * njslots
    rq_new = [None] * njslots
    for old in range(njslots):
        nd = nodes[joints_list[old]]
        tr_new[remap[old]] = nd.get("translation", [0.0, 0.0, 0.0])
        rq_new[remap[old]] = nd.get("rotation", [0.0, 0.0, 0.0, 1.0])

    # the per-vertex influences, remapped into the new slot space
    joints_v = acc_bytes(js, body, js["meshes"][0]["primitives"][0]["attributes"]["JOINTS_0"])
    weights_v = acc_bytes(js, body, js["meshes"][0]["primitives"][0]["attributes"]["WEIGHTS_0"])

    def q8(w):
        q = [int(math.floor(x * 256.0 + 0.5)) for x in w]
        s = sum(q)
        mi = 0
        for i in range(4):
            if w[i] > w[mi]:
                mi = i
        q[mi] += 256 - s
        return q

    rows = []
    for v in range(len(joints_v)):
        jn = [remap[joints_v[v][k]] for k in range(4)]
        wq = q8(weights_v[v])
        rows.append((jn, wq))

    positions = acc_bytes(js, body, js["meshes"][0]["primitives"][0]["attributes"]["POSITION"])
    return {
        "njslots": njslots,
        "parents": parents_new,
        "mats": mats_new,
        "rest_tr": tr_new,
        "rest_rq": rq_new,
        "rows": rows,
        "positions": positions,
        "remap": remap,
    }


# ----------------------------------------------------------------------------
# 2. THE PAK WALK — game.lilapak parsed from its own bytes
# ----------------------------------------------------------------------------
def parse_pak(path):
    blob = open(path, "rb").read()
    chk(blob[0:4] == b"LPAK", "pak magic")
    n = rd_u32(blob[8:12])
    toc_off = rd_u32(blob[12:16])
    chk(toc_off == 48, "v1 fixed TOC offset")
    regions = []
    for i in range(n):
        e = toc_off + i * 48
        tag = blob[e:e + 4].decode()
        idx = rd_u32(blob[e + 4:e + 8])
        off, ln = rd_u32(blob[e + 8:e + 12]), rd_u32(blob[e + 12:e + 16])
        dg = blob[e + 16:e + 48]
        payload = blob[off:off + ln]
        chk(hashlib.sha256(payload).digest() == dg,
            "region %d (%s#%d) sha256 lock" % (i, tag, idx))
        regions.append({"tag": tag, "index": idx, "off": off, "len": ln,
                        "payload": payload})
    # extent/overlap checks (the runtime's own laws, mirrored)
    for i, r in enumerate(regions):
        chk(r["off"] % 16 == 0, "region %d 16-alignment" % i)
        chk(r["off"] + r["len"] <= len(blob), "region %d bounds" % i)
        for j in range(i):
            o = regions[j]
            disjoint = r["off"] + r["len"] <= o["off"] or o["off"] + o["len"] <= r["off"]
            chk(disjoint, "regions %d/%d disjoint" % (i, j))
    return regions


def parse_fgm1(payload):
    """Mirror pak.zig loadMesh: header, verts, indices, meshlets, LODs —
    with the EXACT-CONSUMPTION law (a trailing byte is a lie) and the
    meshlet tiling laws."""
    chk(payload[0:4] == b"FGM1", "FGM1 magic")
    nv, nt = rd_u32(payload[4:8]), rd_u32(payload[8:12])
    bb_min = [rd_f32(payload[12 + 4 * k:16 + 4 * k]) for k in range(3)]
    bb_ext = [rd_f32(payload[24 + 4 * k:28 + 4 * k]) for k in range(3)]
    o = 36
    verts = []  # the raw 12B rows: [i16x3, i8x2, u16x2]
    for i in range(nv):
        row = payload[o + i * 12:o + i * 12 + 12]
        verts.append(row)
    o += nv * 12
    indices = [rd_u32(payload[o + 4 * i:o + 4 * i + 4]) for i in range(nt * 3)]
    o += nt * 3 * 4
    nml = rd_u32(payload[o:o + 4])
    o += 4
    meshlets = []
    for i in range(nml):
        e = o + i * 32
        meshlets.append({
            "tri_first": rd_u32(payload[e:e + 4]),
            "tri_count": rd_u32(payload[e + 4:e + 8]),
            "vert_first": rd_u32(payload[e + 8:e + 12]),
            "vert_count": rd_u32(payload[e + 12:e + 16]),
        })
    o += nml * 32
    nlod = rd_u32(payload[o:o + 4])
    o += 4
    for i in range(nlod):
        n_ids = rd_u32(payload[o:o + 4])
        o += 4 + n_ids * 4 + 4 + 12 + 4
    chk(o == len(payload), "FGM1 exact consumption (a trailing byte is a lie)")
    # the meshlet tiling laws
    tris = sorted((m["tri_first"], m["tri_first"] + m["tri_count"]) for m in meshlets)
    chk(tris[0][0] == 0 and tris[-1][1] == nt and
        all(tris[i][1] == tris[i + 1][0] for i in range(len(tris) - 1)),
        "meshlet tri ranges tile [0, nt)")
    vs = sorted((m["vert_first"], m["vert_first"] + m["vert_count"]) for m in meshlets)
    chk(vs[0][0] == 0 and vs[-1][1] == nv and
        all(vs[i][1] == vs[i + 1][0] for i in range(len(vs) - 1)),
        "meshlet vert ranges tile [0, nv)")
    chk(all(i < nv for i in indices), "indices in range")
    return {"nv": nv, "nt": nt, "bb_min": bb_min, "bb_ext": bb_ext,
            "verts": verts, "meshlets": meshlets}


def parse_rig1(payload):
    chk(payload[0:4] == b"RIG1", "RIG1 magic")
    nj, nv = rd_u32(payload[4:8]), rd_u32(payload[8:12])
    o = 12
    parents = [rd_i32(payload[o + 4 * i:o + 4 * i + 4]) for i in range(nj)]
    o += nj * 4
    mats = []
    for i in range(nj):
        mats.append([rd_f32(payload[o + 4 * k:o + 4 * k + 4]) for k in range(16)])
        o += 64
    rest_tr = []
    for i in range(nj):
        rest_tr.append([rd_f32(payload[o + 4 * k:o + 4 * k + 4]) for k in range(3)])
        o += 12
    rest_rq = []
    for i in range(nj):
        rest_rq.append([rd_f32(payload[o + 4 * k:o + 4 * k + 4]) for k in range(4)])
        o += 16
    jw = []
    for i in range(nv):
        row = payload[o + i * 12:o + i * 12 + 12]
        j = list(row[0:4])
        w = [rd_u16(row[4 + 2 * k:6 + 2 * k]) for k in range(4)]
        jw.append((j, w))
    o += nv * 12
    chk(o == len(payload), "RIG1 exact consumption (%d == %d)" % (o, len(payload)))
    return {"nj": nj, "nv": nv, "parents": parents, "mats": mats,
            "rest_tr": rest_tr, "rest_rq": rest_rq, "jw": jw}


# ----------------------------------------------------------------------------
# 3. THE PIN — expected vs actual, with the row<->vert pairing
# ----------------------------------------------------------------------------
def main():
    js, body = read_glb(os.path.join(FIX, "rigstrip.glb"))
    exp = expected_rig(js, body)

    print("== the source walk (rigstrip.glb) ==")
    chk(exp["njslots"] == 3, "3 joints")
    chk(exp["parents"] == [-1, 0, 1], "the parents-first chain: %s" % exp["parents"])
    # the reorder actually re-ordered (the file's joints array is [2,0,1])
    chk(exp["remap"] == [2, 0, 1],
        "joint_remap old->new == [2,0,1] (the file's slots were NOT parents-first): %s"
        % exp["remap"])
    ident = [1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0]
    m0 = exp["mats"][0]
    m1 = exp["mats"][1]
    m2 = exp["mats"][2]
    chk(m0 == ident, "IBM slot0 (node0 root) identity")
    chk(m1[12] == -2.0 and m1[13] == 0.0 and m1[14] == 0.0 and m1[:12] == ident[:12],
        "IBM slot1 (node1) translate(-2,0,0) in cells 12/13/14 (column-major)")
    chk(m2[12] == -2.0 and m2[13] == -2.0 and m2[14] == 0.0,
        "IBM slot2 (node2) translate(-2,-2,0)")
    chk(exp["rest_tr"] == [[0, 0, 0], [2, 0, 0], [0, 2, 0]], "rest TRS")
    chk(exp["rest_rq"] == [[0, 0, 0, 1]] * 3, "rest quats")
    # the expected influence rows, per source vert (the hand-derived table;
    # the FILE's pad slots carry old slot 0 — node2 — which remaps to NEW
    # slot 2, inert at weight 0: the pads ride the remap like any joint id)
    want_rows = [
        ([0, 2, 2, 2], [256, 0, 0, 0]),      # v0 rigid -> node0 (cell 256!)
        ([0, 1, 2, 2], [128, 128, 0, 0]),    # v1 halves
        ([0, 1, 2, 2], [84, 84, 88, 0]),     # v2 thirds, residual to slot 2
        ([2, 0, 1, 2], [88, 84, 84, 0]),     # v3 same SET, other slot order
        ([1, 2, 2, 2], [128, 128, 0, 0]),    # v4 halves on 1/2
        ([2, 2, 2, 2], [256, 0, 0, 0]),      # v5 rigid -> node2
        ([0, 2, 2, 2], [64, 192, 0, 0]),     # v6 quarter/three-quarter
        ([1, 2, 2, 2], [256, 0, 0, 0]),      # v7 rigid -> node1
    ]
    for v, (j, w) in enumerate(want_rows):
        chk(exp["rows"][v] == (j, w),
            "source row v%d == %s (got %s)" % (v, (j, w), exp["rows"][v]))
        chk(sum(exp["rows"][v][1]) == 256, "source row v%d sums to 256" % v)

    print("== the pak walk (game.lilapak) ==")
    regions = parse_pak(os.path.join(FIX, "game.lilapak"))
    tags = [(r["tag"], r["index"]) for r in regions]
    chk(tags == [("LMAN", 0), ("MESH", 0), ("RIG1", 0)],
        "the region table: LMAN + MESH#0 + RIG1#0 (got %s)" % tags)
    lman = regions[0]["payload"]
    man = json.loads(lman)
    chk(man["meshes"][0]["verts"] == 8, "LMAN meshes[0].verts == 8")

    mesh = parse_fgm1(regions[1]["payload"])
    chk(mesh["nv"] == 8, "MESH vert count == 8 (nothing welds: all positions distinct)")
    chk(mesh["nt"] == 6, "MESH tri count == 6")

    rig = parse_rig1(regions[2]["payload"])

    print("== the cross-section law ==")
    chk(rig["nv"] == mesh["nv"], "RIG1 vert_count == MESH vert_count (%d == %d)"
        % (rig["nv"], mesh["nv"]))
    chk(rig["nj"] == 3, "RIG1 joint count == 3")

    print("== the chassis pin (expected vs actual) ==")
    chk(rig["parents"] == exp["parents"], "parents")
    chk(rig["mats"] == exp["mats"], "IBMs (column-major, permuted)")
    chk(rig["rest_tr"] == exp["rest_tr"], "rest TRS")
    chk(rig["rest_rq"] == exp["rest_rq"], "rest RQ")

    print("== the pairing (row i rides MESH vert i — the construction law) ==")
    # identify each packed vert by its quantized cells (the same f32 recipe
    # the forge speaks, exact for these dyadic inputs: q = round(t*32767),
    # t = (p - min)/extent)
    bb_min, bb_ext = mesh["bb_min"], mesh["bb_ext"]
    src_of_packed = []
    for i, row in enumerate(mesh["verts"]):
        q = (rd_i16(row[0:2]), rd_i16(row[2:4]), rd_i16(row[4:6]))
        best, bestd = None, 1e9
        for v, p in enumerate(exp["positions"]):
            eq = []
            for k in range(3):
                t = (p[k] - bb_min[k]) / bb_ext[k] if bb_ext[k] > 0 else 0.0
                eq.append(int(math.floor(t * 32767.0 + 0.5)))
            d = sum((q[k] - eq[k]) ** 2 for k in range(3))
            if d < bestd:
                best, bestd = v, d
        chk(bestd == 0, "packed vert %d identified EXACTLY by its i16 cells (src v%d)"
            % (i, best if best is not None else -1))
        src_of_packed.append(best)
    chk(sorted(src_of_packed) == list(range(8)),
        "the 8 packed verts are the 8 source verts, bijection")
    # the row for each packed vert == the source vert's expected row
    for i, sv in enumerate(src_of_packed):
        j, w = rig["jw"][i]
        ej, ew = want_rows[sv]
        chk(j == ej and w == ew,
            "RIG1 row %d (src v%d) == %s (got %s)" % (i, sv, (ej, ew), (j, w)))
        chk(sum(w) == 256, "RIG1 row %d sums to 256 exactly" % i)

    print("== the loose forgepack twin ==")
    fgp = open(os.path.join(FIX, "game.forgepack"), "rb").read()
    chk(fgp[0:4] == b"FGP1", "forgepack magic")
    nsec = rd_u32(fgp[4:8])
    off = 8 + nsec * 12
    secs = []
    for i in range(nsec):
        e = 8 + i * 12
        tag = fgp[e:e + 4].decode()
        idx = rd_u32(fgp[e + 4:e + 8])
        ln = rd_u32(fgp[e + 8:e + 12])
        secs.append((tag, idx, fgp[off:off + ln]))
        off += ln
    chk([(t, i) for t, i, _ in secs] == [("MESH", 0), ("RIG1", 0)],
        "the forgepack directory: MESH#0 + RIG1#0")
    chk(secs[0][2] == regions[1]["payload"], "MESH bytes == the pak region's bytes")
    chk(secs[1][2] == regions[2]["payload"], "RIG1 bytes == the pak region's bytes")

    print("probe_rig_calc: %d checks, %d failures" % (checks, fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())

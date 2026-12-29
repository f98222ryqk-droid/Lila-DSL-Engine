#!/usr/bin/env python3
"""probe_multirig_calc.py — pure-Python raw-region probe for the
demo/forge_multirig fixture (the v62 per-mesh skin rung).

Parses the committed game.lilapak and game.forgepack from their own bytes
and verifies the same raw-region contract the C SDK probe checks:

  * the LPAK header + TOC digest lock, 5 regions (LMAN#0, MESH#0, RIG1#0,
    MESH#1, RIG1#1), per-region sha256 locks, 16-byte alignment, bounds;
  * every forgepack section payload equals its pak region byte-for-byte;
  * the pairing law (RIG1#t rides MESH#t), the cross-section law
    (RIG1.vert_count == MESH.vert_count), the RIG1 chassis/rest/influence
    laws (parents-first, slots in range, weight rows sum to 256 EXACT);
  * the v61 emergent identity (MESH#0 + RIG1#0 equal forge_skinrig's);
  * tamper detection on a copy (payload and TOC flips break their digests).

Output: "multirig_probe: 102 checks, 0 failures" (exit 0 only when clean).
"""
import hashlib
import json
import os
import struct
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIX = os.path.join(ROOT, "demo", "forge_multirig")
V61 = os.path.join(ROOT, "demo", "forge_skinrig")

checks = 0
fails = 0


def chk(cond, what):
    global checks, fails
    checks += 1
    if cond:
        print("  ok: %s" % what)
    else:
        print("  FAIL: %s" % what)
        fails += 1


def u32(b, o):
    return struct.unpack_from("<I", b, o)[0]


def i32(b, o):
    return struct.unpack_from("<i", b, o)[0]


def f32(b, o):
    return struct.unpack_from("<f", b, o)[0]


def finite_f32(b, o, n):
    for k in range(n):
        v = f32(b, o + 4 * k)
        if v != v or v in (float("inf"), float("-inf")):
            return False
    return True


def parse_fgp(blob):
    n = u32(blob, 4)
    entries = []
    off = 8 + n * 12
    for i in range(n):
        e = 8 + i * 12
        tag = blob[e:e + 4].decode("ascii", "replace")
        idx = u32(blob, e + 4)
        ln = u32(blob, e + 8)
        entries.append({"tag": tag, "idx": idx, "payload": blob[off:off + ln]})
        off += ln
    return entries, off


def parse_lpak(blob):
    n = u32(blob, 8)
    toc_off = u32(blob, 12)
    regions = []
    for i in range(n):
        e = toc_off + i * 48
        tag = blob[e:e + 4].decode("ascii", "replace")
        idx = u32(blob, e + 4)
        off, ln = u32(blob, e + 8), u32(blob, e + 12)
        regions.append({"tag": tag, "idx": idx, "off": off, "len": ln,
                        "dg": blob[e + 16:e + 48],
                        "payload": blob[off:off + ln]})
    return regions


def fgm1_ok(p, want_nv, want_nt):
    if p[0:4] != b"FGM1":
        return False, False, False, False
    nv, nt = u32(p, 4), u32(p, 8)
    ok_hdr = nv == want_nv and nt == want_nt
    o = 36 + nv * 12 + nt * 3 * 4
    if o + 4 > len(p):
        return ok_hdr, False, False, False
    nml = u32(p, o)
    o += 4
    if o + nml * 32 + 4 > len(p):
        return ok_hdr, False, False, False
    tris = []
    verts = []
    for i in range(nml):
        e = o + i * 32
        tf, tc = u32(p, e), u32(p, e + 4)
        vf, vc = u32(p, e + 8), u32(p, e + 12)
        tris.append((tf, tf + tc))
        verts.append((vf, vf + vc))
    o += nml * 32
    nlod = u32(p, o)
    o += 4
    exact = True
    for _ in range(nlod):
        if o + 4 > len(p):
            exact = False
            break
        nids = u32(p, o)
        o += 4 + nids * 4 + 4 + 12 + 4
    exact = exact and o == len(p)
    tiling = bool(tris) and tris[0][0] == 0 and tris[-1][1] == nt and \
        all(tris[i][1] == tris[i + 1][0] for i in range(len(tris) - 1)) and \
        verts[0][0] == 0 and verts[-1][1] == nv and \
        all(verts[i][1] == verts[i + 1][0] for i in range(len(verts) - 1))
    bbox_ok = finite_f32(p, 12, 6)
    return ok_hdr, exact, tiling, bbox_ok


def rig1_checks(p, nj, nv, parents, label):
    chk(p[0:4] == b"RIG1", "%s: RIG1 magic" % label)
    g_nj, g_nv = u32(p, 4), u32(p, 8)
    chk(g_nj == nj, "%s: joint count == %d" % (label, nj))
    chk(g_nv == nv, "%s: vert count == %d" % (label, nv))
    want_len = 12 + nj * (4 + 64 + 12 + 16) + nv * 12
    chk(len(p) == want_len, "%s: exact RIG1 length %d (no trailers)" % (label, want_len))
    o = 12
    got_parents = [i32(p, o + 4 * j) for j in range(nj)]
    o += 4 * nj
    chk(all(-1 <= x < nj for x in got_parents), "%s: parents in [-1, joint_count)" % label)
    chk(got_parents == parents, "%s: parents == %s" % (label, parents))
    ibm_ok = all(finite_f32(p, o + 64 * j, 16) for j in range(nj))
    o += 64 * nj
    chk(ibm_ok, "%s: every IBM cell finite" % label)
    tr_ok = all(finite_f32(p, o + 12 * j, 3) for j in range(nj))
    o += 12 * nj
    chk(tr_ok, "%s: every rest TR cell finite" % label)
    rq_ok = all(finite_f32(p, o + 16 * j, 4) for j in range(nj))
    o += 16 * nj
    chk(rq_ok, "%s: every rest RQ cell finite" % label)
    slots_ok = True
    sums_ok = True
    for i in range(nv):
        row = p[o + 12 * i:o + 12 * i + 12]
        slots = list(row[0:4])
        ws = [struct.unpack_from("<H", row, 4 + 2 * k)[0] for k in range(4)]
        if any(s >= nj for s in slots):
            slots_ok = False
        if sum(ws) != 256:
            sums_ok = False
    chk(slots_ok, "%s: every influence joint slot < joint_count" % label)
    chk(sums_ok, "%s: every influence row sums to 256 EXACT" % label)
    chk(len(p) - o == nv * 12, "%s: influence row count == vert count" % label)
    return o


def main():
    pak = open(os.path.join(FIX, "game.lilapak"), "rb").read()
    fgp_blob = open(os.path.join(FIX, "game.forgepack"), "rb").read()
    manifest = open(os.path.join(FIX, "game.lilamanifest"), "rb").read()
    v61_pak = open(os.path.join(V61, "game.lilapak"), "rb").read()

    print("== the LPAK header ==")
    chk(pak[0:4] == b"LPAK", "pak magic")
    chk(u32(pak, 4) == 1, "pak version 1")
    n = u32(pak, 8)
    chk(n == 5, "region count == 5 (LMAN + 2 x MESH/RIG1 pairs)")
    toc_off = u32(pak, 12)
    chk(toc_off == 48, "fixed TOC offset 48")
    chk(hashlib.sha256(pak[toc_off:toc_off + n * 48]).digest() == pak[16:48],
        "header locks the TOC bytes (sha256)")

    print("== the region table ==")
    want = [("LMAN", 0), ("MESH", 0), ("RIG1", 0), ("MESH", 1), ("RIG1", 1)]
    regions = parse_lpak(pak)
    for i, r in enumerate(regions):
        wt, wi = want[i]
        chk(r["tag"] == wt, "region %d tag == %s" % (i, wt))
        chk(r["idx"] == wi, "region %d index == %d" % (i, wi))
        chk(hashlib.sha256(r["payload"]).digest() == r["dg"],
            "region %d (%s#%d) sha256 lock" % (i, wt, wi))
        chk(r["off"] % 16 == 0, "region %d 16-byte aligned" % i)
        chk(r["off"] + r["len"] <= len(pak), "region %d inside the file" % i)
    for i in range(n):
        for j in range(i):
            a, b = regions[i], regions[j]
            chk(a["off"] + a["len"] <= b["off"] or b["off"] + b["len"] <= a["off"],
                "regions %d/%d disjoint" % (i, j))

    print("== the forgepack door (byte-identical payloads) ==")
    chk(fgp_blob[0:4] == b"FGP1", "forgepack magic")
    chk(u32(fgp_blob, 4) == 4, "forgepack section count == 4 (two rigged meshes, no static prop)")
    fgp, fgp_end = parse_fgp(fgp_blob)
    fgp_want = [("MESH", 0), ("RIG1", 0), ("MESH", 1), ("RIG1", 1)]
    for i, e in enumerate(fgp):
        chk((e["tag"], e["idx"]) == fgp_want[i],
            "forgepack entry %d == %s#%d" % (i, fgp_want[i][0], fgp_want[i][1]))
    for e in fgp:
        match = [r for r in regions if r["tag"] == e["tag"] and r["idx"] == e["idx"]][0]
        chk(match["payload"] == e["payload"],
            "forgepack %s#%d == pak region bytes" % (e["tag"], e["idx"]))
    chk(regions[0]["payload"] == manifest, "LMAN region == game.lilamanifest bytes")
    chk(fgp_end == len(fgp_blob), "forgepack exact consumption (no trailing bytes)")
    chk(isinstance(json.loads(regions[0]["payload"]), dict), "LMAN region is JSON")
    chk(all(regions[i]["off"] < regions[i + 1]["off"] for i in range(n - 1)),
        "region payload offsets ascend")
    chk(regions[-1]["off"] + regions[-1]["len"] == len(pak),
        "the last region ends exactly at the file end")

    print("== the MESH half (the standing FGM1 contract) ==")
    meshes = {r["idx"]: r for r in regions if r["tag"] == "MESH"}
    mesh_specs = {0: (8, 6), 1: (6, 4)}
    mesh_nv = {}
    for idx, (want_nv, want_nt) in mesh_specs.items():
        p = meshes[idx]["payload"]
        p[0:4] == b"FGM1"
        ok_hdr, ok_exact, ok_tile, ok_bb = fgm1_ok(p, want_nv, want_nt)
        chk(p[0:4] == b"FGM1", "MESH#%d: FGM1 magic" % idx)
        chk(ok_hdr, "MESH#%d: header vert/tri == %d/%d" % (idx, want_nv, want_nt))
        chk(ok_exact, "MESH#%d: FGM1 exact consumption" % idx)
        chk(ok_tile, "MESH#%d: meshlet ranges tile [0,n) without gaps" % idx)
        chk(ok_bb, "MESH#%d: bbox floats finite" % idx)
        chk(all(f32(p, 24 + 4 * k) >= 0.0 for k in range(3)),
            "MESH#%d: bbox extents non-negative" % idx)
        mesh_nv[idx] = u32(p, 4)

    print("== the RIG1 half (chassis + cross-section + influence laws) ==")
    rigs = {r["idx"]: r for r in regions if r["tag"] == "RIG1"}
    rig_specs = {0: (3, 8, [-1, 0, 1]), 1: (1, 6, [-1])}
    for idx, (nj, nv, parents) in rig_specs.items():
        rig1_checks(rigs[idx]["payload"], nj, nv, parents, "RIG1#%d" % idx)
        chk(1 <= u32(rigs[idx]["payload"], 4) <= 256,
            "RIG1#%d: joint count inside 1..=256 (the u8 slot space)" % idx)
    weight_ok = True
    for idx in (0, 1):
        p = rigs[idx]["payload"]
        nj, nv = u32(p, 4), u32(p, 8)
        o = 12 + nj * (4 + 64 + 12 + 16)
        for i in range(nv):
            row = p[o + 12 * i:o + 12 * i + 12]
            for k in range(4):
                if struct.unpack_from("<H", row, 4 + 2 * k)[0] > 256:
                    weight_ok = False
    chk(weight_ok, "every influence weight cell <= 256 in both rigs")
    for idx in (0, 1):
        chk(u32(rigs[idx]["payload"], 8) == mesh_nv[idx],
            "CROSS-SECTION LAW: RIG1#%d.vert_count == MESH#%d.vert_count" % (idx, idx))
    chk(set(meshes) == {0, 1} and set(rigs) == {0, 1},
        "the pairing law: every RIG1 ordinal has exactly one MESH region")

    print("== the emergent v61 identity (the skin index rides nothing) ==")
    v61 = parse_lpak(v61_pak)
    v61_mesh = [r for r in v61 if r["tag"] == "MESH"][0]["payload"]
    v61_rig = [r for r in v61 if r["tag"] == "RIG1"][0]["payload"]
    chk(meshes[0]["payload"] == v61_mesh,
        "MESH#0 (arm) == forge_skinrig MESH#0 byte-for-byte")
    chk(rigs[0]["payload"] == v61_rig,
        "RIG1#0 (arm) == forge_skinrig RIG1#0 byte-for-byte")

    print("== the loud contract (tamper evidence) ==")
    t1 = bytearray(pak)
    roff = [r for r in regions if r["tag"] == "RIG1" and r["idx"] == 1][0]["off"]
    t1[roff + 20] ^= 0xFF
    t1_r = parse_lpak(bytes(t1))[4]
    chk(hashlib.sha256(t1_r["payload"]).digest() != t1_r["dg"],
        "a flipped RIG1#1 payload byte breaks its sha256 lock")
    t2 = bytearray(pak)
    t2[16] ^= 0xFF
    chk(hashlib.sha256(pak[toc_off:toc_off + n * 48]).digest() != bytes(t2[16:48]),
        "a flipped TOC digest breaks the header lock")
    moff = meshes[0]["off"]
    t3 = bytearray(pak)
    t3[moff + 12] ^= 0xFF
    t3_m = parse_lpak(bytes(t3))[1]
    chk(hashlib.sha256(t3_m["payload"]).digest() != t3_m["dg"],
        "a flipped MESH#0 payload byte breaks its sha256 lock")

    print("multirig_probe: %d checks, %d failures" % (checks, fails))
    if checks != 102:
        print("multirig_probe: expected 102 checks, counted %d" % checks)
        return 1
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())

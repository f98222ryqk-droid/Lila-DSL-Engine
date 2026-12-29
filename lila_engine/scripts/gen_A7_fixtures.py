#!/usr/bin/env python3
"""Slice A7 fixture generator: export one scene description as glTF and OBJ.

Writes deterministic fixtures into the directory given as argv[1]:
  explicit.gltf/.obj       quad, explicit per-vertex normals
  missing_normals.*        two faces sharing an edge, no normals (flat rule)
  quad.*                   OBJ one quad face vs glTF fan triangulation
  dups.*                   duplicated triangle vertices (weld input)
  oob.gltf/.obj            index out of bounds (clean rejection input)

Positions and normals are exact binary values; the OBJ text and glTF f32
payload therefore decode to the same bits through both doors.
"""
import base64
import json
import os
import struct
import sys


def f32(v):
    return struct.pack("<f", float(v))


def write_gltf(path, positions, normals, indices):
    payload = bytearray()
    views = []
    accessors = []

    def add_view(blob, target):
        off = len(payload)
        payload.extend(blob)
        while len(payload) % 4:
            payload.extend(b"\x00")
        views.append({"buffer": 0, "byteOffset": off, "byteLength": len(blob), "target": target})
        return len(views) - 1

    pos_blob = b"".join(f32(x) for p in positions for x in p)
    pos_vi = add_view(pos_blob, 34962)
    accessors.append({"bufferView": pos_vi, "componentType": 5126, "count": len(positions), "type": "VEC3"})
    attrs = {"POSITION": 0}
    if normals is not None:
        nrm_blob = b"".join(f32(x) for n in normals for x in n)
        nv = add_view(nrm_blob, 34962)
        accessors.append({"bufferView": nv, "componentType": 5126, "count": len(normals), "type": "VEC3"})
        attrs["NORMAL"] = 1
    idx_vi = add_view(b"".join(struct.pack("<H", i) for i in indices), 34963)
    idx_acc = len(accessors)
    accessors.append({"bufferView": idx_vi, "componentType": 5123, "count": len(indices), "type": "SCALAR"})
    doc = {
        "asset": {"version": "2.0"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0}],
        "buffers": [{
            "byteLength": len(payload),
            "uri": "data:application/octet-stream;base64," + base64.b64encode(bytes(payload)).decode("ascii"),
        }],
        "bufferViews": views,
        "accessors": accessors,
        "meshes": [{"primitives": [{"mode": 4, "attributes": attrs, "indices": idx_acc}]}],
    }
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(doc, f, sort_keys=True, separators=(",", ":"))
        f.write("\n")


def fmt(v):
    v = float(v)
    if v == 0.0:
        return "0"
    if v == int(v):
        return str(int(v))
    return repr(v)


def write_obj(path, positions, normals, faces):
    lines = ["# A7 fixture"]
    for p in positions:
        lines.append("v " + " ".join(fmt(x) for x in p))
    if normals is not None:
        for n in normals:
            lines.append("vn " + " ".join(fmt(x) for x in n))
    for face in faces:
        if normals is not None:
            lines.append("f " + " ".join(f"{i+1}//{i+1}" for i in face))
        else:
            lines.append("f " + " ".join(str(i + 1) for i in face))
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")


def emit_scene(out, name, positions, normals, gltf_indices, obj_faces):
    write_gltf(os.path.join(out, name + ".gltf"), positions, normals, gltf_indices)
    write_obj(os.path.join(out, name + ".obj"), positions, normals, obj_faces)


def main():
    if len(sys.argv) != 2:
        print("usage: gen_A7_fixtures.py <outdir>", file=sys.stderr)
        return 2
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)

    # 1. explicit normals: coplanar quad with distinct per-vertex normals so
    # copied normals cannot be confused with synthesized flat normals.
    emit_scene(
        out, "explicit",
        [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)],
        [(0, 0, 1), (0, 0, 1), (0, 1, 0), (1, 0, 0)],
        [0, 1, 2, 0, 2, 3],
        [[0, 1, 2], [0, 2, 3]],
    )

    # 2. no normals: two non-coplanar faces sharing an edge; both doors must
    # apply the same flat-normal rule (last triangle wins on shared verts).
    emit_scene(
        out, "missing_normals",
        [(0, 0, 0), (1, 0, 0), (0, 1, 0), (0, 0, 1)],
        None,
        [0, 1, 2, 0, 1, 3],
        [[0, 1, 2], [0, 1, 3]],
    )

    # 3. non-triangulated OBJ face vs glTF fan (0,1,2 / 0,2,3).
    emit_scene(
        out, "quad",
        [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)],
        [(0, 0, 1)] * 4,
        [0, 1, 2, 0, 2, 3],
        [[0, 1, 2, 3]],
    )

    # 4. duplicated vertices: two copies of one triangle (6 raw verts, 2 tris).
    tri = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]
    emit_scene(
        out, "dups",
        tri + tri,
        [(0, 0, 1)] * 6,
        [0, 1, 2, 3, 4, 5],
        [[0, 1, 2], [3, 4, 5]],
    )

    # 5. out-of-bounds index on both doors.
    write_obj(
        os.path.join(out, "oob.obj"),
        [(0, 0, 0), (1, 0, 0), (0, 1, 0)],
        None,
        [[0, 1, 98]],
    )
    write_gltf(
        os.path.join(out, "oob.gltf"),
        [(0, 0, 0), (1, 0, 0), (0, 1, 0)],
        None,
        [0, 1, 8],
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())

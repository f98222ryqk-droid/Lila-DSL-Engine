#!/usr/bin/env python3
"""Generate deterministic multi-asset fixtures for the O3 cache gate.

Writes into <outdir>:
  mesh.gltf + mesh.bin      4x4 grid (25 verts, 32 tris) external buffer
  nav.lilascene             8x8 floor + wall NavMesh bake scene
  tone.wav                  0.50 s 44100 Hz mono 16-bit decaying 440 Hz tone
  shader_in.wgsl            synthetic valid WGSL with 300 helper functions
  scene.lila                cart using gltf_file, nav_file, sfx from wav

All bytes are deterministic; no timestamps, randomness or environment data.
"""
import math
import os
import struct
import sys


def write_gltf(outdir):
    n = 4
    vcount = (n + 1) * (n + 1)
    # positions + uv, then uint16 indices, in one external buffer
    pos = bytearray()
    uv = bytearray()
    idx = bytearray()
    half = n / 2.0
    for j in range(n + 1):
        for i in range(n + 1):
            pos += struct.pack("<fff", i - half, 0.0, j - half)
            uv += struct.pack("<ff", i / n, j / n)
    for j in range(n):
        for i in range(n):
            a = j * (n + 1) + i
            b = a + 1
            c = a + (n + 1)
            d = c + 1
            idx += struct.pack("<HHH", a, c, b)
            idx += struct.pack("<HHH", b, c, d)
    blob = bytes(pos + uv + idx)
    open(os.path.join(outdir, "mesh.bin"), "wb").write(blob)
    poff = 0
    uoff = len(pos)
    ioff = len(pos) + len(uv)
    doc = {
        "asset": {"version": "2.0", "generator": "O3 fixture generator"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"name": "Grid", "mesh": 0}],
        "meshes": [{
            "name": "Grid",
            "primitives": [{
                "attributes": {"POSITION": 0, "TEXCOORD_0": 1},
                "indices": 2, "material": 0, "mode": 4,
            }],
        }],
        "materials": [{
            "name": "Mat",
            "pbrMetallicRoughness": {
                "baseColorFactor": [0.5, 0.6, 0.7, 1.0],
                "metallicFactor": 0.0,
                "roughnessFactor": 0.5,
            },
        }],
        "accessors": [
            {"bufferView": 0, "byteOffset": 0, "componentType": 5126, "count": vcount, "type": "VEC3"},
            {"bufferView": 1, "byteOffset": 0, "componentType": 5126, "count": vcount, "type": "VEC2"},
            {"bufferView": 2, "byteOffset": 0, "componentType": 5123, "count": 3 * (2 * n * n), "type": "SCALAR"},
        ],
        "bufferViews": [
            {"buffer": 0, "byteOffset": poff, "byteLength": len(pos)},
            {"buffer": 0, "byteOffset": uoff, "byteLength": len(uv)},
            {"buffer": 0, "byteOffset": ioff, "byteLength": len(idx)},
        ],
        "buffers": [{"byteLength": len(blob), "uri": "mesh.bin"}],
    }
    import json
    open(os.path.join(outdir, "mesh.gltf"), "w").write(json.dumps(doc, indent=2))


def write_nav(outdir):
    text = """format = "lilascene"
version = 1
name = "o3_nav"
width = 128
height = 128
[[node]]
name = "Floor"
type = "3D"
position = [0.0, 0.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
body = "static"
half = [4.0, 0.5, 4.0]
[[node]]
name = "Wall"
type = "3D"
position = [0.0, 2.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
body = "static"
half = [1.0, 2.0, 1.0]
"""
    open(os.path.join(outdir, "nav.lilascene"), "w").write(text)


def write_wav(outdir):
    sr = 44100
    n = sr // 2
    data = bytearray()
    for i in range(n):
        t = i / sr
        env = math.exp(-5.0 * t)
        v = 0.65 * env * math.sin(2.0 * math.pi * 440.0 * t)
        data += struct.pack("<h", int(round(v * 32767.0)))
    hdr = b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVE"
    hdr += b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, sr, sr * 2, 2, 16)
    hdr += b"data" + struct.pack("<I", len(data))
    open(os.path.join(outdir, "tone.wav"), "wb").write(hdr + bytes(data))


def write_wgsl(outdir):
    funcs = []
    for i in range(300):
        funcs.append(
            "fn helper%d(x: vec4<f32>) -> vec4<f32> {\n"
            "  return x * 0.999 + vec4<f32>(0.001, 0.001, 0.001, 0.001);\n"
            "}\n" % i
        )
    chain = "\n".join("  v = helper%d(v);" % i for i in range(300))
    shader = "".join(funcs) + (
        "@fragment\n"
        "fn fs_main(@builtin(position) p: vec4<f32>) -> @location(0) vec4<f32> {\n"
        "  var v = p * 0.001;\n"
        + chain + "\n"
        "  return v;\n"
        "}\n"
    )
    open(os.path.join(outdir, "shader_in.wgsl"), "w").write(shader)


def write_cart(outdir):
    cart = """game { title: "O3CACHE" width: 128 height: 128 wrap: false }
render #scene { prim box boxes (8); max_prims: 8; tile: 32; }
gltf_file "mesh.lilamesh"
nav_file "nav.linav"
sound { #tone }
sfx #tone { from: "tone.wav" }
fn init() {}
fn update() { let p = nav_path_len(0); save(0, p); }
fn draw() {}
"""
    open(os.path.join(outdir, "scene.lila"), "w").write(cart)


def main():
    if len(sys.argv) != 2:
        sys.stderr.write("usage: gen_O3_fixtures.py <outdir>\n")
        return 2
    outdir = sys.argv[1]
    os.makedirs(outdir, exist_ok=True)
    write_gltf(outdir)
    write_nav(outdir)
    write_wav(outdir)
    write_wgsl(outdir)
    write_cart(outdir)
    return 0


if __name__ == "__main__":
    sys.exit(main())

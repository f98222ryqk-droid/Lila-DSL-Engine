# glTF 2.0 reader (Slice 10)

`lilac gltf <in.gltf|in.glb> -o <out.lilamesh> [--dump]` reads glTF 2.0 at
compile time and bakes a compact deterministic `.lilamesh` binary. The runtime
never reads JSON, never fetches the network, and this slice does not add
Mosaic terrain or mesh streaming (Slice 11).

## Supported features

- `.gltf` JSON with external file buffers and embedded `data:` base64 buffers.
- `.glb` binary container with JSON chunk (`0x4E4F534A`) and optional BIN
  chunk (`0x004E4942`); buffer 0 with no `uri` uses the BIN chunk.
- `buffers`, `bufferViews`, `accessors` for all component types
  (BYTE 5120, UBYTE 5121, SHORT 5122, USHORT 5123, UINT 5125, FLOAT 5126) and
  all types (`SCALAR`, `VEC2`, `VEC3`, `VEC4`, `MAT2`, `MAT3`, `MAT4`).
- Meshes with primitives, nodes, scene graph parent/child, `matrix` or TRS
  (`translation`, `rotation` quaternion, `scale`) local transforms, baked into
  world transforms.
- Materials: PBR `baseColorFactor`, `metallicFactor`, `roughnessFactor`, one
  `baseColorTexture` reference, and `KHR_materials_unlit`.
- Images: `uri` (data URI or local file) or `bufferView`; raw encoded image
  bytes are stored in `.lilamesh` without decoding pixels.
- Skin and animation stubs: skin joint node lists become the bone table, and
  animation channels/samplers become clip records (name, counts, duration).
  Skeleton data maps to the existing `.lilaskel` format from Slice 9 and clips
  map to the existing `.lilaanim` format from Slice 6b; `.lilamesh` stores the
  baked node/bone/clip records so those formats are reused, not replaced.

## Unsupported features and reasons

- Sparse accessors: rejected with `E_GLTF_UNSUPPORTED_SPARSE` in this slice.
- Primitive modes other than TRIANGLES (4), or non-indexed primitives:
  rejected with `E_GLTF_UNSUPPORTED_MODE` (only indexed triangles are baked).
- PNG/JPEG pixel decode: not done in Slice 10 because image bytes are enough
  to preserve the reference; bytes are stored verbatim.
- Network fetches at runtime: none; all reads happen in `lilac` at build time.
- Full mesh rendering: Slice 10 stops at load, node transform and hashed state
  proof; drawing baked meshes through the renderer belongs to Slice 11.
- Mosaic terrain / mesh streaming: excluded from this slice.

## `.lilamesh` format and quantisation

Header: magic `LMSH`, version `1`, counts `n_nodes, n_meshes, n_prims,
n_tris, n_mats, n_images, n_bones, n_clips` (u32 little-endian).
Then deterministic sections: nodes (parent i32, mesh i32, name, 16 f32 world
matrix), primitives (mesh/material/vertex/index counts, positions f32 x3,
normals f32 x3, UV f32 x2, joints u16 x4, weights u8 x4, indices u32),
materials (base colour f32 x4, metallic/roughness f32, texture i32, unlit u8,
name), images (length + raw bytes), bones (name + node), clips (name, channel
and sampler counts, duration f32).

Quantisation:

- Positions, normals, UVs, node matrices: f32 (locked IEEE).
- Skin weights: uint8, normalised to sum 255 (Q8.8 style 0..255).
- Skin joints: uint16; triangle indices: uint32.
- Image pixels: not decoded; raw bytes stored.
- All sections are little-endian and written in fixed index order, so the
  same input gives byte-identical output.

## Named errors

`lilac gltf` reports `error[E_GLTF_*]: message` and every message names the
offending index or offset.

| Code | Meaning |
|---|---|
| `E_GLTF_BAD_JSON` | JSON syntax error or bad JSON value (byte offset) |
| `E_GLTF_BAD_MAGIC` | `.glb` file magic is not `glTF` (offset 0) |
| `E_GLTF_BAD_VERSION` | `.glb` version or `asset.version` is not 2.0 |
| `E_GLTF_MISSING_CHUNK` | `.glb` has no JSON chunk (offset 12) |
| `E_GLTF_TRUNCATED_BUFFER` | `.glb`/buffer/image bytes shorter than declared (offset/index) |
| `E_GLTF_BAD_BUFFER` | buffer index or byteLength is invalid (index) |
| `E_GLTF_BAD_BUFFER_VIEW` | bufferView offset/length exceeds buffer (view index, offset) |
| `E_GLTF_BAD_ACCESSOR` | accessor offset/count exceeds bufferView or bad shape (accessor index, offset) |
| `E_GLTF_UNKNOWN_COMPONENT_TYPE` | componentType is not one of 5120/5121/5122/5123/5125/5126 (accessor index) |
| `E_GLTF_UNSUPPORTED_MODE` | primitive mode is not TRIANGLES or primitive has no indices (mesh/primitive index) |
| `E_GLTF_BAD_URI` | data URI/external file/buffer URI cannot be read (index) |
| `E_GLTF_BAD_REF` | node/mesh/material/texture/skin/joint reference out of range (index) |
| `E_GLTF_UNSUPPORTED_SPARSE` | sparse accessor is not supported in Slice 10 (accessor index) |

## Runtime and numbers

`gltf_file "mesh.lilamesh"` bakes nodes and primitive data into hidden
`__gltf_data` / hashed `__gltf_state`; `__gltf_init` calls `gltf_load`. The
runtime loads the node table, finds the first node that references the mesh,
transforms the first vertex by its baked world matrix into hashed state, and
stops there (full mesh drawing is Slice 11).

`scripts/test_gltf_import.sh` proves with the hand-made
`tests/gltf/two_node.gltf` fixture (two nodes, one triangle, base-color
texture reference):

- dump: `nodes=2`, `meshes=1`, `triangles=1`, `materials=1`, `images=1`;
  root world translation `(1,2,0)`, child world translation `(1,5,0)`;
- `.glb` form of the same fixture gives the same counts and transforms;
- the same input twice gives byte-identical `.lilamesh`;
- each `E_GLTF_*` broken fixture fails with its named code;
- corrupted bufferView offset `44` fails with `E_GLTF_BAD_BUFFER_VIEW`
  naming `bufferView 0 offset 44` (anti-vacuous leg);
- runtime load gives counts `(2,1,1,1)`, transformed vertex `(1,5,0)`,
  repeat hash deterministic, and Zig/Wasm hashes agree.

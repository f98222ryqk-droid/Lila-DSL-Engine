# Textures (feature B, textured 3D meshes)

## What it does

`runtime/src/texatlas.zig` holds one RGBA8 atlas outside `c.mem`, in the
OutArena section `.atlas`. `runtime/src/texraster.zig` is the software
capture/rasterizer used by the texture gates. Unbound meshes keep the old
3-cell vertex rows and draw as before. Bound meshes use additive 5-cell rows
`[x, y, z, u, v]` with Q24.8 UVs and a 20-byte stride.

- `tex_set` copies raw RGBA u32 cells from a global array into one tile and
  rebuilds that tile's mip chain.
- `mesh_tile` binds a vertex array to a tile. The 4-argument form also
  selects perspective-correct UVs and a filter mode.
- Filter modes: `0` nearest, `1` bilinear, `2` trilinear mips, `3`
  per-triangle mip level plus one bilinear fetch.
- Detailed layout, rounding and level rules are in
  [TEXTURE.md](TEXTURE.md).

## Opcodes

Both opcodes use stack arguments and no wire operand. They reuse existing
bytes that were never emitted (`0x00` was NOP, `0x7E` was reserved SIGNAL),
so no extra wire byte was taken. Stack columns are `pop → push`.

| Opcode | Hex | Stack | Language call | Meaning |
|---|---:|---|---|---|
| `MESH_TILE` | `0x00` | 3 → 0 (or 4 args packed) | `mesh_tile(verts,tile,repeat);` / `mesh_tile(verts,tile,repeat,filter);` | bind vertex array to tile `0..15`; `repeat` 1 wraps, 0 clamps |
| `TEX_SET` | `0x7E` | 5 → 0 | `tex_set(tile,src,off,w,h);` | fill tile `0..15` from `w*h` RGBA cells at global array `src`, offset `off` |

For the 4-argument `mesh_tile` call, the compiler packs the filter into the
same `repeat` stack slot:

```
flags = (repeat & 1) | ((filter & 3) << 1) | 8
```

Bit 3 marks the perspective/filter path. A 3-argument call pushes only `0`
or `1`, so it stays on the legacy linear-UV nearest path and keeps the B1
bytecode and pixels.

## Limits and rules

Sources: `runtime/src/texatlas.zig` constants (`TILE`, `MAX_TILES`, `LEVELS`,
`ATLAS_BYTES`, `MAX_ARRAYS`), `setTile`, `bindMaterial`, `texraster.zig` and
`layout.zig` section `.atlas`.

- Atlas level 0 is fixed 512 × 512 RGBA8 = 1,048,576 bytes. It holds 16
  tiles of 128 × 128 RGBA8 (65,536 bytes each). Tile 0 is the default 4 × 4
  two-grey checker.
- Mip levels are 0..7 (128, 64, 32, 16, 8, 4, 2, 1 per side). Total `.atlas`
  size is 1,398,080 bytes.
- Mip generation is integer 2 × 2 box average:
  `out = (a + b + c + d + 2) >> 2`.
- `TEX_SET` rejects (soft no-op) `tile` outside `0..15`, `w` or `h` outside
  `1..128`, bad `src`/`off`, or cells past the array capacity.
- Up to `MAX_ARRAYS = 64` vertex arrays can hold a binding. `tile < 0` or
  `tile >= 16` clears the binding. Unbound stride is 3 cells; bound stride is
  5 cells.
- UV is Q24.8: `0..256` spans one tile. `repeat=1` wraps with `mod(uv,256)`;
  `repeat=0` clamps to `0..255`. Perspective UV results are clamped to
  ±2^30 Q24.8.
- Filter modes are masked to 2 bits in the compiler and clamped to `0..3` at
  bind time. Mode 2 chooses a level from screen-space UV derivatives; the
  Q8.8 log level is clamped to `0..1792` (levels 0..7). Mode 3 chooses one
  level per triangle, clamped to `0..7`, and does one bilinear fetch.

## Demos and gates

| Slice | Demo cart | Gate script |
|---|---|---|
| B1 atlas, UV rows, nearest | `demo/phys3d_textured.lila` | `scripts/test_textured.sh` (+ `check_textured_fb.py`) |
| B2 perspective, bilinear, mips | `demo/phys3d_mips.lila` | `scripts/test_textured_mips.sh` (+ `check_textured_mips_fb.py`, `wasm_tex_frame.mjs`) |
| B3 mode 3 and textured scene | `demo/phys3d_scene.lila` | `scripts/test_scene.sh` (+ `check_scene_fb.py`) |

The gates check framebuffer pins, exact mip chains, perspective probes,
interpreter/AOT C/LLVM/wasm byte identity and sabotage teeth (`--corrupt-uv`,
`--corrupt-atlas-sample`, `--corrupt-perspective`, `--corrupt-mip-level`,
`--corrupt-lod-tri`, `--corrupt-scene-tile`).

## Performance notes

The mode-3 scene gate requires mode 3 to be under 1.5 ms over flat and at
least 2× faster than mode 2. Mode 3 picks one mip level per triangle and does
one bilinear fetch per pixel. See [TEXTURE.md](TEXTURE.md) for the measured
tables and the B2 cost split.

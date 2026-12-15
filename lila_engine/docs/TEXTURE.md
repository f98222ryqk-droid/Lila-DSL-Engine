# Textured 3D meshes (B1)

`runtime/src/texatlas.zig` owns one RGBA8 texture atlas outside `c.mem`, in
its own OutArena section `.atlas`. `runtime/src/texraster.zig` is the B1
software capture/rasterizer used by the textured gate (`--tex-ppm`,
`--tex-bench`, `--tex-flat`, `--corrupt-uv`, `--corrupt-atlas-sample`).
Nothing in module state enters the hashed state image; unbound meshes still
run through the existing stream path and keep their byte-identical output.

## Atlas layout

- Size: fixed **512 x 512 RGBA8 = 1,048,576 bytes (1 MiB)**, reserved on
  demand in `out_arena` section `.atlas` (`layout.Section.atlas`). It is
  outside `c.mem` (mmap on native, 64 KiB slab chain on wasm).
- Tiles: **16 tiles of 128 x 128 RGBA8** (16 KiB each). Tile `t` starts at
  byte `t * 16384`; row `y` starts at `y * 512`; pixel `(x,y)` is four bytes
  `R,G,B,A` at `t*16384 + y*512 + x*4`.
- Default pixels: every tile starts as a **4 x 4 checker** of two greys
  (`RGB 208,208,208` and `RGB 64,64,64`, alpha 255). Each checker cell is
  32 x 32 pixels; light when `((x/32)+(y/32))&1 == 0` (top-left light).
  Tile 0 is the built-in default tile; it needs no `tex_set` call and is used
  by the ground quad in `demo/phys3d_textured.lila`.
- `tex_set` pixels are **raw RGBA u32 cells** (`0xRRGGBBAA`) read from a
  global array: `w*h` cells starting at cell `off`. They are nearest-scaled
  to 128 x 128 (`sx = x*w/128`, `sy = y*h/128`); `w,h` must be in `1..128`.
  Invalid tile/array/range/width/height is a soft no-op (no trap).

## Tile map (demo)

| Tile | Contents |
|---|---|
| 0 | default 4 x 4 two-grey checker (ground quad, no data) |
| 1 | red checker (box front faces) |
| 2 | green checker (box back faces) |
| 3 | blue checker (box left faces) |
| 4 | yellow checker (box right faces) |
| 5 | magenta checker (box top faces) |
| 6 | cyan checker (box bottom faces) |
| 7 | steel blue/white checker (A5 car chassis) |
| 8..15 | default checker unless filled by `tex_set` |

## Mesh vertex rows and UVs

- An **unbound** vertex array keeps the 3-cell row `[x, y, z]` and stride 12
  bytes. Existing layouts and render outputs are untouched.
- A vertex array bound with `mesh_tile(verts, tile, repeat)` uses the
  additive **5-cell row `[x, y, z, u, v]`**, stride 20 bytes. The two UV
  cells are Q24.8 fixed floats (0 = 0.0, 256 = 1.0, like every fixed cell).
  The writer, transform/projection loop, rasterizer setup and B1 capture all
  use the bound stride; wasm shares the same runtime modules. There are no
  software worker groups for mesh row walking; GPU drawlist `MeshInstance`
  stays its fixed 48-byte ABI for the legacy `draw3dit`/`draw3d` capture.
- The bound cell limit is `arr_cap / 5` vertices; an unbound array stays
  `arr_cap / 3`.

## Sampling rules

- **Nearest-neighbour only**, no filtering, no mipmaps.
- UVs are interpolated per triangle with screen-space barycentric weights in
  integer fixed point (Q24.8), then sampled in the same place the flat colour
  is written: **after the depth test passes**, so depth and coverage are
  identical to an untextured draw of the same geometry.
- `repeat = 0` (default): clamp each UV to `[0,1)` (Q24.8 `0..255`, i.e. the
  last texel is index 127). `repeat = 1`: wrap modulo 1.0 (Q24.8 `mod 256`).
- Tile texel: `tx = (u_q * 128) / 256`, `ty = (v_q * 128) / 256`, both
  integer/truncated, giving nearest texel `0..127`.
- A bounded material samples its tile colour directly (no modulation);
  material `rgba` is the flat colour for unbound draws. Framebuffer alpha is
  always 255; the B1 rasterizer uses deterministic Q24.8 integer math with no
  perspective-correct UV division and no near-plane clipping (triangles with
  any corner behind the near plane are skipped). Both textured and
  untextured draws share this exact path, so the untextured pixel comparison
  is exact.

## Opcodes

The wire bytes `0x00..0xEF` and fused range `0xF0..0xFF` were full; the two
never-emitted slots were reclaimed in `spec/render_spec.toml`:
`0x00 NOP -> MESH_TILE` and `0x7E SIGNAL -> TEX_SET`. Both are stack-form
(`none,none,none`) `tier = "all"` opcodes regen'd by `cargo build --release`
in `compiler/`; interpreter, AOT C, LLVM and wasm all handle them through the
same bridge leaves (`lila_tex_set`, `lila_mesh_tile`).

### `tex_set(tile, src, off, w, h);`

Pops `(h, w, off, src_arr, tile)` from the stack (codegen pushes
`tile, arr_id, off, w, h`). Reads `w*h` raw RGBA u32 cells from global array
`src` at cell `off`, nearest-scales to 128 x 128 into `tile`. Requires
`tile` 0..15, `w`/`h` 1..128, src global array, offset inside capacity.

### `mesh_tile(verts, tile, repeat);`

Pops `(repeat, tile, verts)` (codegen pushes `arr_id, tile, repeat`). Binds
global `arr fixed` vertex buffer `verts` to `tile` (`0..15`; `tile < 0`
unbinds) with `repeat = 0` clamp or `repeat != 0` wrap. Binding wakes the
lazy atlas initialization; `tex_set` uses the same atlas.

## Worked call

```lila
global {
  arr fixed[20] quad_v       // 4 vertices x [x,y,z,u,v]
  arr u32[6] quad_i          // 2 triangles x 3 vertex indices
  arr u32[4] tile_src        // 2x2 RGBA source for a custom tile
}
fn init() {
  quad_v[0] = -100.0; quad_v[1] = -100.0; quad_v[2] = 0.0; quad_v[3] = 0.0; quad_v[4] = 0.0;
  quad_v[5] =  100.0; quad_v[6] = -100.0; quad_v[7] = 0.0; quad_v[8] = 1.0; quad_v[9] = 0.0;
  quad_v[10] = 100.0; quad_v[11] =  100.0; quad_v[12] = 0.0; quad_v[13] = 1.0; quad_v[14] = 1.0;
  quad_v[15] = -100.0; quad_v[16] = 100.0; quad_v[17] = 0.0; quad_v[18] = 0.0; quad_v[19] = 1.0;
  quad_i[0] = 0; quad_i[1] = 1; quad_i[2] = 2;
  quad_i[3] = 0; quad_i[4] = 2; quad_i[5] = 3;
  tile_src[0] = 0xFF3030FF; tile_src[1] = 0x901010FF;
  tile_src[2] = 0x901010FF; tile_src[3] = 0xFF3030FF;
  tex_set(1, tile_src, 0, 2, 2);
  mesh_tile(quad_v, 1, 0);
}
fn draw() {
  cam3(0.0, -400.0, 100.0, 0, -240);
  draw3di(quad_v, 4, quad_i, 6, 0.0, 0.0, 0.0, 0, 0xFFFFFFFF);
}
```

`tex_set` and `mesh_tile` are state-mutating statements (not allowed in
draw functions); call them in `init` or `update`.

## Runner flags and gate

- `--tex-ppm FILE`: rasterize the last captured frame and write P6 PPM;
  prints `TEXFRAME checksum=0x... w=... h=... draws=... tris=... pixels=...
  tex_samples=...` where checksum is FNV-1a over RGBA framebuffer bytes.
- `--tex-flat`: render the same captures with textures disabled (flat
  material colour) for the non-textured equivalence check.
- `--tex-bench`: warm up once, then time 5 `renderFrame` calls; prints
  `TEXBENCH mode=textured|flat median_ns=... runs_ns=...`.
- `--corrupt-uv` / `--corrupt-atlas-sample`: sabotage switches that mutate
  the sampled UV / texel, set landed flags, print
  `SABOTAGE corrupt-uv landed|missed` /
  `SABOTAGE corrupt-atlas-sample landed|missed`.

Gate `scripts/test_textured.sh` + `scripts/check_textured_fb.py` pins
`demo/phys3d_textured.lila` at 60 frames: checksum
`0xF4223339A90502C7`, 320 x 240, 15 draws, 40 triangles, 76,800 pixels,
32,015 tex samples; default checker probes, tile probes, A5 car chassis
probes, plain green mesh equivalence under `--tex-flat`, interpreter/AOT
C/LLVM byte identity, and both sabotage teeth.

### Performance (measured, no optimisation yet)

Measured with `runtime/runner` on the frozen demo at 60 frames
(`--tex-bench`, median of 5 internal render passes):

| mode | median ns | runs ns |
|---|---:|---|
| textured | 1,246,451 | 1,239,071, 1,244,730, 1,246,451, 1,248,601, 1,268,720 |
| flat (`--tex-flat`) | 796,760 | 771,581, 788,461, 796,760, 802,210, 806,430 |

Texture sampling adds **449,691 ns (~0.45 ms, ~56% over flat, ~1.56x)** on
the 320 x 240 frame (32,015 texel samples). Not optimised in this slice.

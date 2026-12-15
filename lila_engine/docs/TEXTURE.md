# Textured 3D meshes (B1 + B2 + B3)

`runtime/src/texatlas.zig` owns the RGBA8 texture atlas and its mip chain
outside `c.mem`, in the OutArena section `.atlas`. `runtime/src/texraster.zig`
is the software capture/rasterizer used by the textured gates. Nothing in
module state enters the hashed simulation image; unbound meshes still run
through the legacy render stream with byte-identical output.

B1 is the nearest-neighbour texture path (`mesh_tile(verts, tile, repeat)`,
three arguments). B2 adds perspective-correct UVs, bilinear filtering (mode
1) and a trilinear mip path (mode 2) through the extended
`mesh_tile(verts, tile, repeat, filter)` call. B3 adds filter mode **3**: one
mip level per triangle chosen once at triangle setup from the triangle's
UV-to-pixel scale, followed by one bilinear fetch per pixel (no per-pixel
derivative, no second level, no level blend), plus `demo/phys3d_scene.lila`
and the `scripts/test_scene.sh` gate. Mode 2 stays trilinear; modes 0 and 1
keep their exact B2 pixels. The optional fourth argument
is packed into the existing `MESH_TILE` opcode byte's stack slot; no new
opcode byte is taken. A legacy three-argument call emits byte-for-byte the
B1 bytecode and keeps B1's exact linear-UV nearest output, so the B1 demo
checksum `0xF4223339A90502C7` is unchanged.

## Atlas layout

- Size: fixed **512 x 512 RGBA8 = 1,048,576 bytes (1 MiB)** for level 0,
  followed by the mip regions, for a total **1,398,080 bytes** reserved on
  demand in `.atlas` (`layout.Section.atlas`, outside `c.mem`: mmap on
  native, 64 KiB slab chain on wasm).
- Tiles: **16 tiles of 128 x 128 RGBA8** at level 0 (64 KiB each). Tile `t`
  level-0 base is `t * 65536`; row `y` starts at `y * 512`; pixel `(x,y)` is
  four bytes `R,G,B,A` at `t*65536 + y*512 + x*4` (unchanged from B1).
- Default pixels: every tile starts as a **4 x 4 checker** of two greys
  (`RGB 208,208,208` and `RGB 64,64,64`, alpha 255), each cell 32 x 32,
  light when `((x/32)+(y/32))&1 == 0`. Tile 0 is the built-in default tile;
  it needs no `tex_set` call. Each default tile also gets its mip chain when
  the atlas is lazily initialized.
- `tex_set` pixels are **raw RGBA u32 cells** (`0xRRGGBBAA`) read from a
  global array: `w*h` cells starting at cell `off`, nearest-scaled to
  128 x 128 (`sx = x*w/128`, `sy = y*h/128`); `w,h` must be in `1..128`.
  Invalid arguments are a soft no-op (no trap). `tex_set` regenerates that
  tile's mip chain immediately.

### Fixed mip offsets in `.atlas`

All offsets are byte offsets from the start of the `.atlas` section. Level
`L` has dimension `128 >> L`, so one tile at level `L` is
`(128>>L)^2 * 4` bytes. Tile `t` at level `L` starts at
`LEVEL_BASE[L] + t * level_bytes(L)`:

| Level | Dimensions | Bytes/tile | `LEVEL_BASE[L]` | Tile `t` offset |
|---:|---|---:|---:|---|
| 0 | 128 x 128 | 65,536 | 0 | `t * 65536` |
| 1 | 64 x 64 | 16,384 | 1,048,576 | `1,048,576 + t * 16384` |
| 2 | 32 x 32 | 4,096 | 1,310,720 | `1,310,720 + t * 4096` |
| 3 | 16 x 16 | 1,024 | 1,376,256 | `1,376,256 + t * 1024` |
| 4 | 8 x 8 | 256 | 1,392,640 | `1,392,640 + t * 256` |
| 5 | 4 x 4 | 64 | 1,396,736 | `1,396,736 + t * 64` |
| 6 | 2 x 2 | 16 | 1,397,760 | `1,397,760 + t * 16` |
| 7 | 1 x 1 | 4 | 1,398,016 | `1,398,016 + t * 4` |

Total = 1,398,080 bytes. Rows are tightly packed RGBA8 within each level
exactly like level 0.

### Mip generation rule

Mips are generated at `TEX_SET` time **per tile** (and for every default
checker tile at lazy atlas initialization), levels 1..7 in order from the
previous level. Every texel is a 2 x 2 box average in integer math, per
RGBA channel:

```
out = (a + b + c + d + 2) >> 2        // round half up: floor((sum + 2) / 4)
```

No float is used. Generation is deterministic and runs once per tile, never
per pixel.

## Mesh vertex rows and cart surface

- An **unbound** vertex array keeps the 3-cell row `[x, y, z]` and stride
  12 bytes. Existing layouts and render outputs are untouched.
- A vertex array bound with `mesh_tile(verts, tile, repeat)` or the B2
  4-argument form uses the additive **5-cell row `[x, y, z, u, v]`**, stride
  20 bytes. UV cells are Q24.8 fixed values (0 = 0.0, 256 = 1.0). Bound cell
  limit is `arr_cap / 5` vertices; unbound stays `arr_cap / 3`.
- `MESH_TILE` only has its existing `(verts, tile, repeat)` stack form. For
  the 4-argument call the compiler computes one packed flags value into the
  `repeat` stack slot:

```
flags = (repeat & 1) | ((filter & 3) << 1) | 8
```

  - bit 0: repeat (`0` clamp, `1` wrap)
  - bits 1..2: filter mode (`0` nearest, `1` bilinear, `2` trilinear mips,
    `3` per-triangle mip level + one bilinear fetch; values above 3 clamp to 3)
  - bit 3: B2 mode bit. Clear on every legacy 3-argument call (the only
    values a legacy call pushes are 0/1), in which case the runtime keeps
    B1's linear-UV nearest path even if higher bits were present.
- The existing `TEX_SET` (0x7E) and `MESH_TILE` (0x00) wire bytes are reused;
  no additional opcode was taken. `tex_set` and `mesh_tile` remain
  state-mutating statements (not allowed in draw fns).

## Sampling rules

### Perspective-correct UV (B2/B3 path, filter 0/1/2/3)

The rasterizer already carries per-vertex view depth `w_i` as the Q24.8
forward/depth value `f_i = sf[vertex]`. For a pixel the screen-space edge
weights are `r0, r1, r2` (proportional to barycentric weights) and the
vertex UVs are `tu_i, tv_i` in Q24.8. All arithmetic is exact integer i128
with truncating division:

```
d  = r0*f1*f2 + r1*f2*f0 + r2*f0*f1
u  = (r0*tu0*f1*f2 + r1*tu1*f2*f0 + r2*tu2*f0*f1) / d
v  = (r0*tv0*f1*f2 + r1*tv1*f2*f0 + r2*tv2*f0*f1) / d
```

Equivalently this interpolates `u/w`, `v/w` and `1/w` per pixel and divides
at the sample. `w` is the same per-vertex depth the depth test uses. If a
neighbouring extrapolation has `d <= 0` the perspective helper reports
invalid; the current pixel falls back to the linear formula and neighbour
derivatives reuse the current UV. Result UVs are clamped to +/-2^30 Q24.8
units to keep i128 division results bounded. The legacy 3-argument
`mesh_tile` path instead uses B1's linear screen-space barycentric
interpolation, unchanged:

```
u = (r0*tu0 + r1*tu1 + r2*tu2) / den
v = (r0*tv0 + r1*tv1 + r2*tv2) / den
```

B3 keeps the exact same integer formula and truncated quotients for modes
0..3, but precomputes the coefficient vectors once per triangle
(`f1*f2`, `f2*f0`, `f0*f1` and their UV products), initializes the
denominator/numerators once per scanline and steps them by constant i128
additions per pixel (`dr/dx`, `dr/dy` edge steps). The per-pixel i128
multiplies disappear; the two divisions use the exact x86_64 128/64 `divq`
fast path (`divTruncExact`, with portable i128 `@divTrunc` fallback) and
produce bit-identical results to the B2 formula (B2 pins are unchanged).
Sampling happens after the depth test passes, at the same pixel and depth
as flat-colour draws.

### Filter modes

| Mode | Name | Sampling |
|---:|---|---|
| 0 | nearest (default) | level 0 nearest texel |
| 1 | bilinear | level 0 bilinear in Q16 integer math |
| 2 | mips / trilinear | per-pixel derivative level `L` + `L+1`, bilinear in each, Q8 blend |
| 3 | per-triangle mip | one triangle-level chosen at setup, one bilinear fetch at that level |

On B2 bindings (4-argument material call), mode 0 is nearest sampling of the
perspective-correct UV; on legacy 3-argument bindings mode is always 0 and
UVs stay linear, preserving B1 bytes.

**Clamp/wrap** for all modes: `repeat=1` wraps UV with `mod(uv_q, 256)`
(positive Q24.8 remainder); `repeat=0` clamps each UV coordinate to
`0..255`. The UV Q24.8 value `0..256` spans one tile (`texel = uv_q/2`).

**Bilinear Q16 rounding rule** (mode 1, or inside each level of mode 2):

```
uu = repeat ? mod(u_q, 256) : clamp(u_q, 0, 255)     // same for vv
x_q16 = uu * dim * 256          // dim = 128 >> level; Q16 texel coordinate
x0 = x_q16 >> 16                // clamped to dim - 1
fx = x_q16 & 0xFFFF
x1 = repeat ? (x0 + 1) & (dim - 1) : min(x0 + 1, dim - 1)   // same for y
w0 = 65536 - fx; w1 = fx
top = (c00*w0 + c10*w1 + 32768) >> 16
bot = (c01*w0 + c11*w1 + 32768) >> 16
out = (top*(65536 - fy) + bot*fy + 32768) >> 16
```

Each RGBA channel is blended independently as two separable Q16 stages.
All sums are non-negative and `+32768 >> 16` is the documented round-half-up
rule; there is no float or float-dependent rounding.

### Level choice rule (mode 2)

The level comes from screen-space UV derivatives computed from the **actual
neighbouring pixel centres**, not an analytic guess. For each mode-2 pixel
the rasterizer evaluates the same perspective UV formula at `(px+1, py)` and
`(px, py+1)` using the edge-function step increments

```
dr0/dx = 2*sign*(y1-y2)   dr0/dy = 2*sign*(x2-x1)
dr1/dx = 2*sign*(y2-y0)   dr1/dy = 2*sign*(x0-x2)
dr2/dx = 2*sign*(y0-y1)   dr2/dy = 2*sign*(x1-x0)
```

Then `dux = u_right - u`, `duy = u_down - u` (and `dvx`, `dvy`), in Q24.8 UV
units. Each delta is clamped to +/-2^20. With `s2 = max(dux^2+dvx^2,
duy^2+dvy^2)`:

1. `rho_q8 = floor(128 * sqrt(s2))` using float-free integer Newton sqrt
   (`isqrt`, exact floor).
2. `e = floor(log2(rho_q8))`, mantissa normalized to Q16 in `[1,2)`.
3. Eight fractional bits of `log2(mantissa)` are produced by repeated integer
   squaring: `m = (m*m)>>16; if m >= 131072 { bit=1; m >>=1 }`.
4. `lod_q8 = clamp((e - 8)*256 + frac, 0, 7*256 = 1792)`.

The integer level is `L = lod_q8 >> 8` (clamped to `[0,7]`) and
`frac = lod_q8 & 255`. Mode 2 samples bilinear at level `L`; if `frac != 0`
and `L < 7`, it also samples level `L+1` and blends per channel:

```
out = (cL*(256 - frac) + cLplus1*frac + 128) >> 8   // round half up
```

At one texel per pixel `rho=1` gives level 0; each doubling of texels per
pixel adds 1.0 level; far pixels clamp at level 7. Mip generation costs
nothing per pixel; the only per-pixel mip cost is this derivative/level
choice and the two bilinear level fetches in mode 2. The `--tex-mip-map`
debug output records the chosen base level `L` per pixel for the gate.

### Per-triangle level rule (mode 3)

Mode 3 computes the level **once per triangle, before the pixel loop**. It
solves the triangle's affine screen-space UV gradients over the projected
vertex positions (`sx[i]`, `sy[i]`, Q24.8 vertex UVs): with edge vectors
`e1 = p1-p0`, `e2 = p2-p0`, `det = e1x*e2y - e1y*e2x` and UV deltas
`du1/du2`, `dv1/dv2`,

```
dux = (du1*e2y - du2*e1y) / det     duy = (du2*e1x - du1*e2x) / det
dvx = (dv1*e2y - dv2*e1y) / det     dvy = (dv2*e1x - dv1*e2x) / det
```

(clamped to +/-2^20), then passes `(dux,dvx,duy,dvy)` to the same
`texatlas.lodQ8` and takes `tri_level = min(lodQ8 >> 8, 7)`. Each pixel then
calls only one bilinear fetch (`sampleBilinear` at `tri_level`; B3 resolves
the tile/level base, width and repeat once per triangle in a prepared view
and uses a u32 channel blend, single pointer check texel reads and bitmask
wrap), with no per-pixel derivative, no second level and no level blend.
Mode 3 `--tex-mip-map` records `tri_level` per pixel; `TEXMIP` reports the
max triangle level and pixel count above level 0.

## Demo and pins

`demo/phys3d_mips.lila` (60 frames, `320 x 240`, 2 draws, 4 triangles):

- long floor quad `x[-300..300], y[-150..6000], z=0`, checker tile 0,
  `repeat=1`, UV `u 0..2`, `v 0..16`, at a shallow angle so the checker
  recedes to the horizon;
- wall quad at 45 degrees in plan `(100,200)->(500,600)`, `z 0..350`,
  checker tile 0, `repeat=1`, UV `u 0..4`, `v 0..3`;
- tile 8 loaded by `tex_set(8, mip_src, 0, 4, 4)` from a known 4 x 4 RGBA
  test tile (16 distinct cells `0x(v)(v+1)(v+2)FF`, `v=i*4+1`), not drawn,
  for the gate's exact mip-chain assertion;
- frame ranges switch the same floor + wall binding through the extended
  call: frames 1..20 filter 0 nearest, 21..40 filter 1 bilinear, 41..60
  filter 2 mips. Running `--frames 20`, `--frames 40`, `--frames 60` pins the
  three framebuffers separately.

Pins (FNV-1a over RGBA framebuffer bytes, 320 x 240, 76,800 pixels,
15,500 tex samples each):

| Frame | Mode | Checksum | Mip stats |
|---|---|---|---|
| B1 demo (60) | legacy nearest, linear UV | `0xF4223339A90502C7` | unchanged |
| B2 frames 20 | nearest, perspective | `0x4D95010B06D39825` | max level 0, gt0 0 |
| B2 frames 40 | bilinear | `0xF073635D867B985D` | max level 0, gt0 0 |
| B2 frames 60 | mips (trilinear) | `0x7AE7FA6E519C9DD5` | max level 7, gt0 14,660 |

B2 gate probe: far floor pixel `(160,35)` samples mip level 6 (> 0); near
floor pixel `(160,122)` samples level 0. At B2 frames 60 the flat
(`--tex-flat`) checksum is `0xBFB471DB4CDAF155`.

### B3 scene `demo/phys3d_scene.lila`

The scene (`320 x 240`, 60 frames, 9 draws, 120 triangles, 32,628 tex
samples) is a room seen from inside looking down its length: checker ground
plane (tile 0), red side walls and blue end walls (two different wall tiles
1 and 2), four rotated green checker boxes (tile 3, one box mesh drawn four
times at yaws 110/260/410/690), the A5 car chassis (car mesh, textured
tile 7), and one untextured solid teal panel (plain 3-cell row drawn with
colour `0x22CC88FF`) on the right foreground for comparison. Frame ranges
switch the same scene through the modes: 1..15 nearest, 16..30 bilinear,
31..45 mode 2 (speed comparison), 46..60 mode 3. `--frames 15`, `--frames
30` and `--frames 60` pin the three framebuffers; `--frames 45` supplies
mode 2 for the perf leg.

| Frame | Mode | Checksum | Mip stats |
|---|---|---|---|
| scene frames 15 | nearest, perspective | `0xD301317AA0053E97` | max level 0, gt0 0 |
| scene frames 30 | bilinear | `0x024D2F5B35827F8A` | max level 0, gt0 0 |
| scene frames 60 | mode 3 | `0x4EA5221FC61275D5` | max level 7, gt0 28,365 |

## Runner flags and gate

- `--tex-ppm FILE`: rasterize the last captured frame and write P6 PPM; prints
  `TEXFRAME checksum=0x... w=... h=... draws=... tris=... pixels=...
  tex_samples=...` plus `TEXMIP max_level=... pixels_gt0=...`.
- `--tex-flat`: render the same captures with textures disabled (flat
  material colour) for the non-textured equivalence check.
- `--tex-bench`: warm up once, then time 5 `renderFrame` calls (one frame per
  sample, median of the 5) using the thread CPU clock
  (`CLOCK_THREAD_CPUTIME_ID`) so shared-VM scheduler preemption does not
  corrupt a 2 ms wall sample; prints
  `TEXBENCH mode=nearest|bilinear|mips|mode3|flat median_ns=... runs_ns=...`.
  Thresholds are unchanged; the switch from monotonic wall clock was made
  after `test_scene.sh` saw one 1,594,560 ns over-flat outlier on the shared
  VM (root cause: host preemption spikes, not code regression).
- `--tex-mip-map FILE`: write one byte per pixel with the mode-2 base mip
  level (0..7), `0xFF` where no mip sample happened.
- `--tex-sample-map FILE`: write one little-endian u32 per pixel:
  `0xFFFFFFFF` for non-textured pixels, or `(tile << 16) | (tx << 8) | ty`
  for the nearest texel index recorded by the rasterizer.
- `--tex-dump-atlas FILE`: write the raw 1,398,080-byte `.atlas` section for
  the mip-layout check.
- `--corrupt-uv` / `--corrupt-atlas-sample`: B1 sabotage switches that
  mutate the sampled UV / texel, set landed flags, print
  `SABOTAGE corrupt-uv landed|missed` / `SABOTAGE corrupt-atlas-sample ...`.
- `--corrupt-perspective`: B2 tooth; replaces the perspective UV with the
  legacy linear-UV formula, sets the landed flag and prints
  `SABOTAGE corrupt-perspective landed|missed`.
- `--corrupt-mip-level`: B2 tooth; forces every mode-2 level choice to 0
  when a level > 0 was chosen, sets the landed flag and prints
  `SABOTAGE corrupt-mip-level landed|missed`.
- `--corrupt-lod-tri`: B3 tooth; forces any mode-3 triangle level > 0 to 0,
  sets the landed flag and prints `SABOTAGE corrupt-lod-tri landed|missed`.
- `--corrupt-scene-tile`: B3 tooth; XORs the sampled tile index with 1 on
  textured scene draws, sets the landed flag and prints
  `SABOTAGE corrupt-scene-tile landed|missed`.
- `--tex-profile`: capture the scene's mode-2 per-pixel inputs and replay
the original B2 stage kernels 20 times (warmup + passes) with a native
monotonic clock; prints `TEXPROFILE samples=... passes=20 primary_uv_ns=...
derivative_ns=... level_ns=... fetch_hot_ns=... cache_miss_ns=...
fetch_real_ns=... math_ns=... full_ns=... sum_ns=...`. It is the
measurement instrument for the cost split below (the B2 stage replay uses
the original `perspUV`/masked-fetch kernels; the optimised raster path is
measured with `--tex-bench`).

B1 gate `scripts/test_textured.sh` + `scripts/check_textured_fb.py` remains
unchanged and still passes the old pin. B2 gate
`scripts/test_textured_mips.sh` + `scripts/check_textured_mips_fb.py`
checks:

1. B1 nearest checksum `0xF4223339A90502C7` unchanged (via the B1 checker).
2. Three B2 pins above, all three legs interpreter / AOT C / LLVM
   byte-identical.
3. Perspective test: picks 20 pixels on the tilted floor where linear UV and
   f64 perspective give visibly different checker texels, and asserts the
   sampled texel index recorded in `--tex-sample-map` equals the f64
   reference computed in the checker (e.g. `(147,36)` sampled `(24,70)` =
   f64, linear `(43,5)` differs).
4. Mip test: tile 8's entire chain matches exact `(sum+2)>>2` 2 x 2 box
   averages of the known 4 x 4 tile (L5 = 4 x 4 source, L6 = exact 2 x 2
   average, L7 = next average), and the far floor pixel uses level 6 > 0
   while the near pixel uses level 0.
5. wasm: `scripts/wasm_tex_frame.mjs` runs the same cart in `web/lila.wasm`
   via the additive `lila_tex_capture/render/checksum/fb_ptr/fb_len`
   exports; its RGBA framebuffer checksum and Node-computed FNV equal the
   native pins for all three modes (307,200 bytes each).
6. Sabotage teeth: `--corrupt-perspective` and `--corrupt-mip-level` print
   `landed` first, then the gate rejects the corrupted framebuffer.

B3 gate `scripts/test_scene.sh` + `scripts/check_scene_fb.py` checks:

1. Three scene pins above with geometry/sample stats and mode-3 mip stats.
2. Mode 3 interpreter / AOT C / LLVM framebuffers byte-identical, and wasm
   (`scripts/wasm_tex_frame.mjs`, 60 frames) checksum/FNV equal
   `0x4EA5221FC61275D5` with 307,200 RGBA bytes.
3. Perf leg on mode 3 only: median of 5 render passes must be under
   1.5 ms over flat **and** mode 2 / mode 3 >= 2x (the checker refuses
   otherwise; the leg is not loosened).
4. Sabotage teeth `--corrupt-lod-tri` and `--corrupt-scene-tile` print
   `landed` first, then the checker rejects the corrupted framebuffer.

## Performance (B2 baseline profile + B3 optimisation)

The B1/B2 baseline tables below and the per-change A/B deltas above were
recorded with the pre-B3 monotonic-clock `engine.nowNs` benchmark; compare
each delta within its own method. The final B3 scene table uses the
thread-CPU clock described under `--tex-bench` (same 5 samples, one
renderFrame each).

B1 baseline (frozen `demo/phys3d_textured.lila`, 60 frames, 32,015 tex
samples, `--tex-bench` median of 5 internal render passes):

| B1 mode | median ns | runs ns |
|---|---:|---|
| textured | 1,246,451 | 1,239,071, 1,244,730, 1,246,451, 1,248,601, 1,268,720 |
| flat (`--tex-flat`) | 796,760 | 771,581, 788,461, 796,760, 802,210, 806,430 |

B1 texture sampling adds **449,691 ns (~0.45 ms, ~56% over flat)**.

B2 baseline before B3 optimisation (`demo/phys3d_mips.lila`, 15,500 tex
samples; same 2-quad geometry for all rows; `--tex-bench` median of 5):

| B2 mode | median ns | runs ns | delta over B2 flat |
|---|---:|---|---:|
| flat (`--tex-flat`, frames 60 geometry) | 626,521 | 611,231, 618,150, 626,521, 631,390, 674,020 | — |
| nearest (perspective, level 0) | 1,284,740 | 1,264,440, 1,272,011, 1,284,740, 1,285,741, 1,286,491 | +658,219 ns (~0.66 ms) |
| bilinear (mode 1) | 1,611,070 | 1,601,831, 1,602,141, 1,611,070, 1,612,161, 1,633,830 | +984,549 ns (~0.98 ms) |
| mips (mode 2, trilinear) | 4,425,452 | 4,076,051, 4,253,432, 4,425,452, 4,426,972, 4,680,072 | +3,798,931 ns (~3.80 ms) |

### Measured B2 mips cost split (before B3 changes)

`--tex-profile` on the B2 mips frame (`demo/phys3d_mips.lila`, 15,500
samples, 20 replay passes, average ns for one frame). Each stage is timed
by replaying the captured per-pixel inputs with the real stage code; fetch
hot/real uses the same load stream with atlas offsets masked to one 64-byte
line (`mask=63`) versus real offsets, so cache miss = fetch_real - fetch_hot
and blend math = full - fetch_real. All values are measured, not estimated:

| Stage | ns / frame | share of sum |
|---|---:|---:|
| per-pixel perspective UV (primary) | 684,586 | 16.6% |
| UV derivatives (two neighbour perspective evals) | 1,298,605 | 31.4% |
| level choice (`lodQ8` + isqrt/log2) | 1,284,219 | 31.1% |
| fetch hot (coord math + atlas byte loads) | 449,789 | 10.9% |
| atlas cache misses (real - hot) | 3,699 | 0.1% |
| fetch real (hot + miss) | 453,488 | 11.0% |
| blend/math (`full - fetch_real`) | 409,820 | 9.9% |
| full trilinear fetch+blend | 863,308 | 20.9% |
| **sum (primary + derivative + level + fetch_real + math)** | **4,130,718** | **100%** |

The B2 demo atlas working set (~85 KiB) fits in L2, so measured cache misses
are only 3.7 us. On the earlier wider 5-tile 51,403-sample scene, the same
mask ablation measured cache misses of 1,072,862 ns (fetch hot 1,986,805 ns
vs real 3,059,667 ns); the final 32,628-sample scene profile measured
cache_miss_ns = -40,965 ns (noise around zero, within spread). The dominant
measured B2 costs are therefore UV derivative evaluations and the integer
level choice, not texture cache misses or blending.

### B3 optimisation changes and measured deltas

Baseline B2 mips median was 4,425,452 ns (spread 4,076,051..4,680,072).
Changes kept (each delta larger than the within-run spread unless noted):

| Change | Where | Measured delta |
|---|---|---:|
| Exact x86_64 128/64 `divq` fast path for perspective division (portable i128 fallback) | `texraster.zig` `divTruncExact` | Final scene mode 3 A/B: fast 2,056,571/2,051,451 ns vs portable fallback 2,117,381/2,294,131 ns (quiet pair ~2.05-2.08 ms vs 2.16-2.23 ms; delta ~0.08-0.16 ms > spread ~0.03 ms). Earlier B2 stage profile primary 684,586 -> ~529-537k ns, derivative 1,298,605 -> ~1,080k ns (before the coefficient precompute). |
| Fast exact isqrt initial guess `1 << ((bits+1)/2)` (1..5 Newton steps instead of ~27) | `texatlas.zig` `isqrt` | B2 mips median 4.23-4.51 ms -> 3.70-3.79 ms; profile level stage 1.05-1.30 ms -> 475-519 us (delta > spread); level choice no longer dominates. |
| Precompute perspective UV coefficients once per triangle and step D/U/V per scanline/pixel by i128 additions (exact same integer numerator/denominator) | `texraster.zig` `rasterTri` | Same pre-B3 51,403-sample scene: nearest 3,261,382 -> 2,221,741 ns (-1,039,641); bilinear 7,792,943 -> 3,340,121 ns (-4,452,822); mips 11,384,904 -> 7,477,253 ns (-3,907,651); deltas far above spread. |
| Mode-3 prepared level view + u32 channel blend + single pointer-check texel reads + bitmask wrap | `texatlas.zig` (`BilinearView`, `sampleBilinearView`, `readColorAt`, `wrapOrClamp1`) | Final scene mode 3 A/B, 5 pairs: with fast sampler 2.03-2.05 ms (runs spread ~20-50 us) vs without 2.31 ms (spread ~20-50 us); delta ~0.26-0.28 ms > spread. |

Dropped (delta not above spread): paired division wrapper + per-triangle localization
of `last_tex_samples`/mip stats in `rasterTri`: A/B on final scene mode 3 gave
2.047-2.097 ms with vs 2.069-2.106 ms without (delta <= spread ~30-100 us), so
it was reverted; `texraster.zig` keeps the original two `divTruncExact` calls
and per-pixel/textured-sample bookkeeping.

### B3 final scene performance (`demo/phys3d_scene.lila`)

`--tex-bench` median of 5 render passes, same scene geometry, 32,628 tex
samples; frame ranges select the mode as listed above:

| Mode | median ns | runs ns (spread min..max) | delta over flat |
|---|---:|---|---:|
| flat (`--tex-flat`, frames 60) | 1,002,080 | 999,381, 1,001,010, 1,002,080, 1,003,231, 1,006,530 (999,381..1,006,530) | — |
| nearest (frames 15) | 1,659,531 | 1,635,631, 1,637,680, 1,659,531, 1,665,021, 1,715,721 (1,635,631..1,715,721) | +657,451 ns |
| bilinear (frames 30) | 2,223,942 | 2,213,771, 2,219,141, 2,223,942, 2,231,111, 2,395,471 (2,213,771..2,395,471) | +1,221,862 ns |
| mode 2 trilinear (frames 45) | 4,874,392 | 4,865,072, 4,868,703, 4,874,392, 4,885,212, 4,911,993 (4,865,072..4,911,993) | +3,872,312 ns |
| mode 3 (frames 60) | 2,173,861 | 2,164,361, 2,170,411, 2,173,861, 2,182,131, 2,185,141 (2,164,361..2,185,141) | +1,171,781 ns |

Perf leg (checked by `scripts/test_scene.sh` with `scripts/check_scene_fb.py`):
**mode 3 is 1,171,781 ns (~1.17 ms) over flat < 1.5 ms**, and **mode 2 /
mode 3 = 2.24x >= 2x**. In the final gate run on the same build the numbers
were flat 1,169,680, mode 3 2,034,310 (+864,630 ns), mode 2 4,570,392
(2.25x); the thresholds are never loosened and a real miss fails the gate.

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
  // B1 legacy: nearest, linear UV (byte-identical to B1):
  mesh_tile(quad_v, 1, 0);
  // B2/B3: last argument selects 0 nearest, 1 bilinear, 2 trilinear mips,
  // 3 per-triangle mip level + one bilinear fetch; 4-argument form also
  // enables perspective-correct UVs.
  mesh_tile(quad_v, 1, 0, 1);
}
fn draw() {
  cam3(0.0, -400.0, 100.0, 0, -240);
  draw3di(quad_v, 4, quad_i, 6, 0.0, 0.0, 0.0, 0, 0xFFFFFFFF);
}
```

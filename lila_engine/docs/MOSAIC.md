# MOSAIC (the analytic pass, v72) — born QUILL (v70–71)

> **Status, as shipped (slices 1..6).** This document began as the v72 design
> record; the sections below still describe the analytic pass itself. The
> table here is the shipped state of the Mosaic run and the only part of this
> file that speaks for the current tree.

## Six slices, as shipped

| slice | commit | files | gate | proven? |
|---|---|---|---|---|
| 1. rotors, octahedral normals, meshlets | `29c2644` | `runtime/src/rotor.zig`, `octa_normal.zig`, `meshlet.zig`, `draw_rotor_octa.zig` | `scripts/test_mosaic_rotors_meshlets.sh` | yes (oracle + AOT tiers) |
| 2. octa encoder fix, loud skips, AOT proof | `de76e89` | `octa_normal.zig`, `scripts/render_gate.sh` | `scripts/render_gate.sh --strict` | yes (exit 0, no skips) |
| 3. cheap and honest culling | `4f45855` | `runtime/src/culling.zig`, `line_edge.zig`, `ffast.zig` | `scripts/test_mosaic_culling.sh` | yes (exact walk match) |
| 4. summed-area tables, eight-lane shading | `737c63c` | `runtime/src/sat.zig`, `shade_v8.zig` | `scripts/test_mosaic_sat_runs.sh` | yes (brute-force + scalar reference) |
| 5. single-pass display epilogue | `6939fda` | `runtime/src/display_epilogue.zig`, `display_epilogue.wgsl` | `scripts/test_mosaic_hdrp.sh` | yes (Zig vs WGSL bytes, software renderer only) |
| 6. turbo_rush boots through Mosaic | `e3b3440` | `runtime/src/turbo_boot.zig`, `runtime/src/runner.zig` | `scripts/test_turbo_rush_mosaic.sh` | partly (deterministic boot; the picture is a stand-in) |

## Slice 3b — oriented, non-uniform box

A box row can carry a rotation and three half extents. The draw statement is

    drawq(#slot, box, x, y, z, hx, hy, hz, rx, ry, rz, rgba);

`x,y,z,hx,hy,hz` are fixed Q24.8 cells; `rx,ry,rz` are `ang` cells (4096
units per turn, the same cells `SceneNode` stores); `rgba` is the colour.
The old 6-argument `drawq` form is unchanged.

**Rotation convention.** The three angles are a fixed-axis Euler XYZ
rotation in the engine rotor sense: rotate about world +X by `rx`, then
world +Y by `ry`, then world +Z by `rz`. The active matrix is
`R = Rz(rz) * Ry(ry) * Rx(rx)` and the quaternion is composed with the
existing rotor math (`rotor.fromAxisAngle` and `rotor.compose`). A positive
angle rotates +X toward +Y about +Z (right-handed). The leaf stores the unit
quaternion `(qx,qy,qz,qw)` in the Row64 fields and reciprocal half extents
`1/hx,1/hy,1/hz` in `p0..p2`; Mosaic (`prepFrame`/`boxTraceVec`) and the
modern `mqArmBox` kernel both consume those fields. The transform is render
data on the draw plane, outside `c.mem`, so it does not enter the state hash.
When an angle comes from scene state it is the hashed `ang` cell; the
quaternion is derived deterministically from that cell.

The wire opcode is `DRAWQ_OBOX` (`0xFE08`, extended escape, wire v20). Its
gate is `scripts/test_oriented_box.sh`.

## Opcodes

| opcode | name | code | lives in | proven by |
|---|---|---|---|---|
| f32 fused multiply-add | `FMA_F32` | `0xE6` | `runtime/src/ffast.zig` (`fma`), the compiler's lowering | `test_mosaic_rotors_meshlets.sh` (AOT C + LLVM bit-identical), `test_fp_rules.sh` (only `ffast.fma` may call `@mulAdd`) |
| rotor multiply | `ROTOR_MUL` | `0xE7` | `runtime/src/rotor.zig`, `draw_rotor_octa.zig` | `test_mosaic_rotors_meshlets.sh` |
| rotor apply to a point | `ROTOR_PT` | `0xE8` | `runtime/src/rotor.zig`, `draw_rotor_octa.zig` | `test_mosaic_rotors_meshlets.sh` |
| rotor apply to a normal | `ROTOR_NRM` | `0xE9` | `runtime/src/rotor.zig`, `draw_rotor_octa.zig` | `test_mosaic_rotors_meshlets.sh` |

**Opcode escape (`0xFE`).** Wire byte `0xFE` (`OP_EXT`) is a two-byte
prefix: the next raw 8 bits are a sub-opcode, giving logical opcodes
`0xFE00..0xFEFF` (`OP_EXT_BASE | sub`, 256 slots). `0xFF` remains
`FUSE0` (fused-only, never on the wire); the hottest 128 instructions
`0x00..0x7F` and all other single-byte ops `0x00..0xFD` keep their exact
wire bytes. Carts using any extended opcode are wire v20. `SHADOW_CASTERS`
is the first extended opcode (`0xFE00`, sub `0x00`), declared in
`spec/render_spec.toml`; proven by `scripts/test_ext_opcode.sh`.

## Spec tables

All rows are declared in `spec/render_spec.toml`; `cargo build` emits them
into `compiler/src/gen_spec_registry.rs` and `runtime/src/gen_spec_registry.zig`.

| table | what it declares | consumed in | proven by |
|---|---|---|---|
| `[[drawq_row]]` | the 24-byte draw-plane row (per archetype) | `runtime/src/lila_mosaic.zig` (`buildFromDrawq`, `frameFromDrawq`), `drawq_plane` | `render_gate.sh` (row->spec law, plane byte-identity) |
| `[[drawq_kind]]` | the kind byte and its combos | `runtime/src/lila_mosaic.zig` | `render_gate.sh` (kind-combo smoke, loud refusal) |
| `[[meshlet_row]]` | the 10-byte meshlet row | `runtime/src/meshlet.zig`, `octa_normal.zig` | `test_mosaic_rotors_meshlets.sh` |
| `[[octahedral]]` | the 2-byte normal encoding | `runtime/src/octa_normal.zig` | `test_mosaic_rotors_meshlets.sh` (random 0.628702 deg, grid 0.632357 deg, limit 0.775306) |
| `[[sat_table]]` | the f32 summed-area cell | `runtime/src/sat.zig` | `test_mosaic_sat_runs.sh` (100,000 rectangles vs f64) |
| `[[fast_math]]` | the rsqrt variants and their error bounds | `runtime/src/ffast.zig`, `test_rsqrt.zig` | `test_mosaic_sat_runs.sh` (fails above a row's own bound) |
| `[[epilogue]]` | the opt-in single-pass display order | `runtime/src/display_epilogue.zig`, `display_epilogue.wgsl` | `test_mosaic_hdrp.sh` |

## Proven / not proven

Proven by a gate: the octahedral and rotor laws against an independent
oracle; the AOT and interpreter tiers agreeing for the new opcodes; the
clamped tile walk matching the full walk; the table query matching an f64
brute force; the eight-lane shade matching the scalar shade; the single-pass
epilogue matching the five-pass epilogue; the WGSL twin matching Zig on
Dawn + SwiftShader; turbo_rush booting 300 frames through Mosaic with a
repeated state hash and the old path refused by name.

Not proven: the whole-repository AOT check (`runtime/src/aot_all.zig` is not
in this tree; only `run_diff.sh` needs it); WGSL byte identity on a real GPU
(the measurement is software rendering only, so hardware may round
differently); any speedup from the single-pass epilogue (it is 45.714 ms vs
39.892 ms at 1920x1080); that the new display order reproduces the old
picture (it does not: 1,119 pixels differ on a real frame); and the
turbo_rush art (the Mosaic boot draws flat sprite discs and glows, not the
game's textures or mesh triangles).

The analytic rendering pass of the Mosaic graphics layer, rebuilt from
zero after the AWF retirement and renamed MOSAIC in v72 by the author's
word — it joins render.zig (Mosaic 2D), render3d.zig (Mosaic 3D) and
drawlist.zig (the Mosaic GPU feed). Where AWF *marched* a distance field
(trace + snap walk + 12-iteration bisection per hit, plus a per-tile
frontier/chunk arena to schedule it all), MOSAIC **solves** — every
primitive is a closed form, and the whole per-primitive cost is one
fixed expression tree.

The brief was explicit: *very low memory AND very low compute*,
matching SOTA graphics methods on both axes. The method is a deliberate
hybrid — one idea from each family that earns its bytes:

| family | what MOSAIC takes from it |
|---|---|
| algebraic surfaces / quadrics | the solid half: ray-vs-kind is a QUADRATIC in t — closed-form roots (the numerically stable Kahan pairing), analytic-gradient normals. Kinds: ELLIPSOID, CYLINDER (elliptical, capped), CONE (elliptical frustum), PARABOLOID (capped), HYPERBOLOID-1 (capped), BOX (oriented — the degenerate quadric, 3 slabs), CAPSULE (v72: the spherocylinder — the convex-union law below) |
| vector graphics / conics | the DISC: a flat ellipse — plane solve + 2D conic inside test (~10 flops, the resolution-independent coverage primitive; a sphere's perspective image is literally a conic) |
| gaussian splatting | the GLOW: a compact C1 polynomial kernel at the ray's closest approach — additive, commutative, SORT-FREE (the starfield doctrine), and transcendental-free so it stays bit-exact |
| occupancy / indicator fields | the composition rule in miniature: a solid IS a t-interval of the ray (quadric inside-set ∩ slab interval — up to TWO branches when the line crosses both nappes); the pixel keeps the min entry, z-buffer style |
| rasterizer structure | 32x32-tile binning, counting-sort CSR lists in the frame's FRONT-TO-BACK DRAW ORDER (v72: the early-Z idea, software-side), per-kind conservative bounds (v72: the projected-corner hull for boxes), zero module statics — the one AWF structure worth keeping, sharpened |
| SDF/UDF concepts | analytic normals (no 4-tap), bounding-sphere distance rejects — with no march anywhere |

## The math that makes it cheap

- **One solve per (pixel, prim).** Reject ~8 flops (world-frame
  bounding sphere, exact vs the pack-computed radius); solid solve ~45
  flops (rotate dir to local 9, form the kind's quadratic ~12, stable
  roots + interval + select ~24; the v72 capsule ~75 — three piece
  quadratics + the union min/max, still ONE fixed tree); glow ~12;
  disc ~10. No iteration, no field evaluation, no brackets — the op
  tree is FIXED.
- **Determinism is a by-construction property, not a protocol.** AWF
  needed the canonical-field close to make two *different* algorithms
  agree bit-for-bit. MOSAIC has ONE algorithm; under
  `@setFloatMode(.strict)` the ops are +,-,*,/,sqrt,abs,min,max,select
  only (correctly-rounded IEEE on the whole deployment set — the ffast
  v69 argument), so cross-platform bit-exactness is automatic. The
  glow's fixed id-order summation is the only ordering dependency, and
  the bins contract pins it.
- **The stable quadratic.** `q = -(h + copysign(sqrt(disc), h))`;
  roots `q/A` and `C/q`. The large root adds same-sign terms (no
  cancellation), the small root arrives via the product relation —
  near-tangent rays keep full precision (pinned by the unit test's
  1e-4 : 1e4 cancellation case).

## The inside-set law (found the hard way)

The differential caught it: a near-axial ray into a *tapering* cone has
**A < 0** — the quadratic's two roots are where the line crosses the
DOUBLE surface's two nappes, and the inside-set is the *complement*,
not [t0, t1]. The general law (`quadInside` + `solidPick`):

```
A > 0, roots : inside BETWEEN the roots          (the sphere case)
A < 0, roots : inside OUTSIDE them — TWO disjoint branches
A < 0, d < 0 : inside EVERYWHERE (vertex value -disc/A < 0) —
               e.g. looking down a cylinder: the CAP is the surface
A > 0, d < 0 : never inside
A == 0       : one half-line (h != 0) / everywhere iff C < 0 (h == 0)
```
Each branch clips to the slab; the visible boundary is the first ENTRY
past S_NEAR across the (sorted) branches, or the first EXIT when the
ray starts inside. Cap/side identity rides the interval bound that won
(exact float equality — never recomputed), which is what makes cap
normals honest (the hyperboloid cap-normal bug the G2 pin caught is
the cautionary tale).

## Binning: the exact tangent-cone bound

v70's first cut used a symmetric polar-cone bound (|u|,|v| ≤
tan(ψmax)) — airtight but loose: the hero scene measured 57 prims/tile
and uniform-2K measured 1792 (91% of the frame in sphere-rejects).
The shipped bound is **exact and asymmetric** — the cross-section
tangent trick:

> the sphere's image u-extreme is the image point whose tangent line is
> parallel to v; that line spans a tangent PLANE through the origin
> containing the y-axis, and such a plane is tangent to the sphere
> **iff** its x-z trace is tangent to the sphere's x-z CROSS-SECTION
> CIRCLE (the distance conditions are the same equation). So the
> u-range is exactly `atan2(cx,cz) ± asin(rb/dist_xz)` — the 2D
> tangents. Same for v. `dist_xz ≤ rb` (or a tangent past vertical)
> means that axis is unbounded — e.g. a sphere above the camera
> genuinely spans the horizon.

Hero lists dropped 57 → 12.4/px; dense 1792 → 707. The 0.1% slack on
finite sides makes the INTEGER tile output immune to platform
asin/atan2 ulp noise (the module's only transcendentals, once per prim
per frame).

## The 8-lane pixel batcher

`renderTileVec` processes ONE prim against EIGHT rays (a tile
row-slice), `@Vector(8, f32)`. The kind stays uniform inside the loop
body — no masked-kind garbage, no cross-lane float ops — so every lane
runs the scalar expression tree verbatim: **byte-identical to the
scalar path by construction** (G7 pins it over the mixed scene and four
dense random scenes; it works as a live assertion too — the winner
re-trace `orelse unreachable`). The vector copysign mirrors the scalar
one bit-for-bit including h = -0.0 (sign-bit extraction, not `<`).
Writing G7 caught a real bug on the way: a later prim's MISS marker
(-inf) was winning the min-hit compare and wiping earlier hits — the
scalar path's `if (tracePrim()) |tr|` guard, as a mask, is the fix.

## Measured (bench_mosaic_analytic, ReleaseFast, this sandbox, single thread)

v70 first cut → v71.1 (front-to-back skip + identity fast path +
content-sized bins + the tight ellipsoid bound) → **v72 shipped**
(+ capsule + front-to-back draw order + per-kind bounds + behind-cull;
the hero scene now includes capsules in the colonnade):

| scene | res | v70 | v71.1 | **v72** | visited/px | ns/prim-pixel |
|---|---|---|---|---|---|---|
| hero48 (mixed corridor, now with capsules) | 640x360 | 3.2 | 3.2 | **3.1 ms** | 14.9 | 0.9 |
| hero48 | 1920x1080 | 27.7 | 26.7 | **26.2 ms** | 10.4 | 1.2 |
| corridor24 (16 oblong boxes + pipes) | 1920x1080 | — | — | **38.5 ms** | 12.4 | 1.5 |
| dense2048 (the 2K cap, uniform random — pathological) | 640x360 | 41.0 | 25.0 | **18.5 ms** | 736 | 0.1 |
| dense2048 | 1920x1080 | 345.0 | 196.1 | **143.3 ms** | 530 | 0.1 |

The v72 A/B arms (same scene, one variable at a time, best-of-N):

- **Draw order** (planned near-first vs v71's id-order fill): dense-1080p
  **187 → 143 ms (1.30x)**, skips 66% → 81% of visits. Hero is shallow
  (10.4 visited/px) so its win is 1.02x — the deeper the stack, the bigger
  the win, exactly like early-Z.
- **Per-kind bounds** (hull for boxes + dual-tangent for capsules vs the
  v71 sphere cone): corridor-1080p **82 → 38 ms (2.12x)**, visited/px
  69.3 → 12.4 (5.6x fewer walks). The end-on corridor pin measures the
  hull **36x tighter** than the sphere (4 vs 144 tiles). Hero/dense move
  1.06-1.07x (their boxes are compact).
- SIMD: **1.5x** (hero1080) to **3.3x** (dense1080) over the scalar path
  (same outputs, byte-identical — G7).
- v76 ABI oracle (bench_mosaic_abi, this sandbox — the bridge's
  render_tile loop, packed tile buffers, best-of-N): dense-1080p oracle
  **364.0 -> 135.2 ms (2.7x)**, corridor-1080p **50.8 -> 33.0 ms (1.5x)**,
  hero-1080p **26.5 -> 21.2 ms (1.25x)**; the full bridge frame
  (frame+bins+all tiles) dense-1080p **468 -> 148 ms**. The oracle now
  sits within 0.97-1.10x of the pure vec kernel (K3) and BEATS the
  scalar module arm on every scene — the packed tile store writes a
  cache-hot 40 KB buffer where the full-frame store scatters 83 MB.
- Binning: **8.7x** (hero1080) / **58.7x** (dense1080) vs the unbinned
  walk.
- For the record vs the retired AWF: its "4.0 ms refine + ~2 ms trace"
  1080p figure was an **8-core** estimate (its own G8 math: ~200+
  cycles per hit pixel, single thread ≈ 40+ ms). MOSAIC's 26.2 ms is
  single-thread over ALL 2.07 M pixels, and the tile loop is
  embarrassingly parallel (each tile is independent — the engine's
  compile-proven parallel-group pattern applies directly).

## Memory ledger (the whole layer, at the 2K cap)

```
resident  hot rows   2048 x 16 B =  32 KB   (binning + reject reads)
          cold rows  2048 x 48 B =  96 KB   (one 64B cache line / prim)
transient prep       2048 x 76 B = 152 KB   ONE buffer per frame
          plan       2048 x 22 B =  45 KB   ONE pass per frame (the draw
                                             order + cached tile ranges,
                                             freed after the bins fill)
          bins       host slices sized to content (~16-32K u16 entries)
```
No frontier, no chunk arena, no per-worker scratch, no derived state
that outlives the frame. At hero scale (P=48): **3 KB resident + 3 KB
prep + 1 KB plan.** Quantization stays a SERIALIZED-form idea (the AWF
v68 bench measured the dequant tax at +30% of its skip loop; the same
op-bound verdict applies — the loader may pack 8 B rows and expand at
load).

## Gates (test_mosaic_analytic.zig — 25 tests, all green)

- **G1** differential vs an independent oracle (its own sandwich-product
  rotation, its own per-kind implicits — the capsule's is a
  distance-to-segment test, deliberately NOT the product's piecewise
  union — sampling + boolean bisection): 768-ray lattice over a mixed
  9-prim scene (all kinds incl. a tilted capsule); t, id and glow
  channels agree; hit/miss disagreements are arbitrated by a fine local
  oracle (the coarse scan is blind to sub-50ms features — mosaic was
  RIGHT both times it fired).
- **G2** hand-derived pins: sphere entry t+normal, inside-sphere EXIT,
  cylinder cap t=9.000 + cap normal, box face, disc rim at EXACT dyadic
  coordinates (31/32 in, 33/32 out), glow kernel values, nearest-wins,
  the hyperboloid asymptote ray — the A==0 linear path at the exact
  rational t, entering through the z0 cap at t=5.0.
- **G3** determinism: the whole frame twice, byte-identical.
- **G4** bins: draw-ordered (bucket-nondecreasing, id-stable within a
  bucket — the v72 contract), complete, capped, OutOfMarks loud — plus
  the **conservativeness battery** (24 seeded-random spheres incl.
  edge-on and straddling; every tile whose 1024 rays can hit must be in
  the range). This is the test that would have caught AWF's 14-point
  AABB hole.
- **G5** normals: analytic gradient vs central finite differences on
  side hits of all six curved kinds (the capsule's piecewise implicit is
  C0 at the seam circles — the probes stay off them).
- **G6** numerics: near-tangent lattice, no NaN, no drift; full-frame
  stats sanity.
- **G7** the vector path is the scalar path, byte-for-byte (mixed + 4
  dense random scenes).
- **G8** (v71) the front-to-back skip is byte-invisible AND actually
  fires: the module render vs an independent no-skip reference assembled
  from the public API (its own pixel walk, traceWorld/normalWorld), over
  the mixed scene + six dense random seeds.
- **G9** (v71) the packed hot rows (q7.8, 8 B/prim transport form):
  round-trip, rb rounds UP (still containing), centers within half a grid
  step, render parity > 95% id agreement with mean |dt| at the
  quantization scale (the grazing-amplification cap documented in the
  test), out-of-range fails loudly.
- **G10** (v71.1) binPrim covers the EXACT image extremes at tile
  boundaries — the slack-direction razor gate. Constructed analytically
  (f64 conic-extreme oracle via the tangent-slope quadratic, on BOTH
  signs and both axes, edges swept across the boundary by +-0.02 px),
  because a sampling battery (G4) cannot be relied upon: the hole only
  opens when an image edge lands within 0.1% of a TILE boundary. Pins
  both razors the vs-bench caught, forever.
- **G11** (v72) the front-to-back draw order is BYTE-INVISIBLE: the
  module render (planned order) vs an independent id-order reference
  assembled from the public binPrim + countMark/fillMark, byte-equal
  over the mixed scene + six dense random seeds — these scenes carry
  ZERO exact-f32-t ties (the only thing the reorder could move); plus
  the order's structure (a real permutation, bucket-nondecreasing,
  id-stable).
- **G12** (v72) the box's projected-corner hull: 40 seeded-random
  oblong boxes x 150 surface samples each, every in-front sample's tile
  inside the range; the hull is >= 20% tighter than the sphere bound on
  that population and **36x tighter on the end-on corridor pin** (4 vs
  144 tiles); straddling boxes fall back to the sphere bound exactly;
  fully-behind boxes bin to null (v71 binned fully-behind spheres across
  the WHOLE screen).
- **G13** (v72) the capsule's dual-tangent bin: 40 seeded-random
  capsules x 168 surface samples each (side rings + both cap spheres,
  world-rotated), every in-front sample's tile inside the range.
- In-module: solveQuad edges (incl. the 1e-4/1e4 cancellation case),
  the zSlab cap identities under dz < 0, and the capsule's convex-union
  law on hand-derived rays (cap pole t=6.5, cap offset t=6.6 with the
  (0.6, 0, -0.8) normal, side t=1.5 radial, inside-exit t=1.5 outward,
  clear miss, the a!=b BadSpec, the z0==z1 sphere degenerate).

## v71 — the comparison-driven improvement round

The brief: *"Improve it further (but first compare it to other graphics
methods. Compute and memory wise)."* The comparison (below) said the
remaining compute waste is LIST WALKS that cannot win, and the memory
story was already the best in the field. So v71 attacks the walk:

- **Front-to-back skip** (the occlusion-culling idea every mapper/raster
  pipeline owns, in miniature): prep computes `t_base = |oc| - rb`, a
  LOWER bound on the prim's visible t; the pixel loop skips a prim when
  `t_base/|d| > best_t·1.001 + 1e-4` — provably unable to win (the bound
  chain accrues <5 ulp, the slack covers it ~3000x; pinned byte-invisible
  by G8). Glow rows carry the never-skip sentinel (emission is additive).
  Dense-1080p drops 345 → ~196 ms.
- **Identity fast path**: prims whose packed rotation rows are EXACTLY
  identity (checked by float equality at prep — a data property, not a
  judgment call) skip the 9-flop dir rotation in the loop (15 vector ops
  in the 8-lane path). The hero corridor (all unrotated cylinders) rides
  it everywhere.
- **Content-sized bins** (`buildBinsAlloc`): v70's 256-per-tile admission
  cap silently DROPPED glows on the dense bench (the vs-field comparison
  caught it); the cap is now the whole table and hosts size to content.
- **Packed hot rows** (G9): the transport/streaming form — q7.8 centers
  (3.9 mm grid, +-128 m), rb ceiled (still containing). 8 B/prim on the
  wire, exact decode, full determinism; the doc's "loader may pack 8 B
  rows" promise, implemented and gated.
- **The tight ellipsoid bound** (v71.1): v70's `rb = sqrt(a²+b²+c²)` was
  73% too fat for spheres (r·√3); the support of an ellipsoid is its
  longest semi-axis, `rb = max(a,b,c)` — provably containing, attained at
  the vertex. Every ellipsoid's tile range and reject sphere shrank
  (~2.5 → 2.3 visited/px hero, 82.9 → 80.1 dense-1080p).

### The binning slack law (two razors, one lesson)

v70 multiplied BOTH cone bounds by the 0.1% platform-noise slack — which
GROWS the upper bound but SHRINKS the interval whenever a LOWER bound is
positive. The first repair divided — which shrinks it whenever a lower
bound is negative. Each sign had its own razor, and each razor was ONE
firing pixel in 230,400 (640p) / 2,073,600 (1080p) losing a ~1e-6 glow
term — found by the vs-bench's splat arm (exact-cone footprint vs the
bins) as a single-ulp glow diff, autopsied to the missing contributor,
and reduced to the geometry: an image edge 1.2e-6 inside the true
tangent but 2.6e-5 outside the slacked bound. The shipped form is
sign-independent — `lo - |lo|·ε - abs`, `hi + |hi|·ε + abs` — and G10
constructs tile-boundary razors analytically on both signs so neither
can return. (v72 keeps the same law for the hull bound — the one slack
policy, module-wide.)

## v72 — "make it better; bold choices allowed": three moves, each measured

The brief: make the concept better, any family's playbook fair game.
Three moves shipped, each isolated by its own A/B arm:

### 1. The CAPSULE — the character-limb primitive, one 64 B row

A segment + radius (the spherocylinder: limbs, pills, pillars, pipes).
The trick that keeps it quadratic: **the convex-union law**. The
capsule = cylinder(z-slab) ∪ sphere@(0,0,z₀,r) ∪ sphere@(0,0,z₁,r) — a
CONVEX body, so the ray's inside-set is ONE interval:

```
T_in  = min over the three pieces of the piece's interval entry
T_out = max over the three pieces of the piece's interval exit
```

(pointwise-OR membership + convexity ⟹ one interval; no CSG tree, no
merge passes). Then the usual near/far pick. ~75 flops fixed — three
stable quadratics (one per piece) + min/max + select. The detail names
which piece produced the visible bound (side vs cap sphere — never a
flat cap, a capsule has none), and the piece priority on exact-t ties
is side > z₀-cap > z₁-cap, deterministic. The seam is
normal-continuous by construction (the sphere gradient at the seam
circle IS the cylinder's radial gradient) — no crease to shade.

**The ledger** (why it earns its row): the same shape as a 3-prim
cylinder+spheres composite costs 192 B + three list entries + three
rejects; a meshlet capsule is ~1.4 KB of vertex stream. The capsule is
ONE row (16 B hot + 48 B cold, same as every kind), one list entry,
one reject. CIRCULAR only (a == b enforced loudly at pack): the caps
are spheres — and quadratic — exactly because the cross-section is a
circle; the elliptical capsule is a quartic stadium (the torus verdict:
the wrong side of the ledger).

### 2. The front-to-back DRAW ORDER — early-Z, software-side

v71's skip (a provably-conservative "this prim cannot win" reject)
only paid off AFTER the walk happened to meet a near winner — in
id-order lists that's a random prefix of full solves. v72 sorts the
frame's prims by a t_base BUCKET (0.25 m near-first, id-stable within a
bucket — a 256-entry counting sort, ~integer cost) and fills the bins
in that order, so EVERY tile list is near-to-far: the first solves set
best_t, everything provably-far behind the winner becomes a 3-flop
skip. This is exactly the early-Z/overdraw-rejection idea every GPU and
software rasterizer owns (the z-prepass rationale), applied to the
walk order instead of the pixels.

**Determinism**: the bucket is floor() of a strict-float value
(bit-identical everywhere), the sort is integer — the order is
deterministic by construction. Glow rows carry t_base = -1e30 → bucket
0 → the emission still sums in PURE id order (bucket 0 is id-sorted,
only glows ever add) — the v71 glow sums are byte-identical, pinned by
the vs-bench's splat arm (maxdiff 0e0). The min-hit itself is
order-independent EXCEPT on exact-f32-t ties between solids (the
tie-break moves from id to (bucket, id)) — G11 pins these scenes carry
zero such ties, so the reorder is byte-invisible where it matters.
**Measured**: dense-1080p 187 → 143 ms (1.30x), skips 66% → 81%; hero
(shallow, 10.4 visited/px) 1.02x — the win scales with stack depth,
like every early-Z scheme.

### 3. Per-kind conservative bounds — the rasterizer's hull, per kind

v71 binned every prim by its bounding sphere's exact tangent cone. For
the BOX — the architectural primitive — that sphere is up to ~1.73x
too fat in angle on EVERY axis (rb = √(a²+b²+c²) vs the actual
sliver). v72 bins a box by the exact screen AABB of its **8 projected
corners**:

> the perspective image of a convex polytope whose vertices are all in
> front of the camera IS the convex hull of the projected vertices —
> proof: the gnomonic map takes q = Σλᵢvᵢ to Σμᵢπ(vᵢ) with
> μᵢ = λᵢzᵢ/Σλⱼzⱼ ≥ 0 (a convex combination, renormalized by depth).

ZERO transcendentals on that path (+,-,*,/ only — correctly rounded,
bit-identical on every platform; the 0.1% slack only covers the ½-ulp
rounding of the 8 divisions). A straddling box (any corner behind the
camera plane) falls back to the sphere bound — its image genuinely
wraps the horizon. The CAPSULE bins by the per-axis UNION of its two
end spheres' exact tangent ranges (sound: the capsule IS the convex
hull of its two cap balls, and hull(images) ⊆ AABB of the union). And
the **behind-cull**: a prim whose whole body sits at z < S_NEAR is
unreachable (the pinhole ray's t IS its z) and bins to null — v71
binned fully-behind spheres across the WHOLE screen (the tangent math
has no sign check) and then rejected them per pixel, for nothing.

**Measured**: corridor-1080p (16 oblong boxes) 82 → 38 ms (**2.12x**),
visited/px 69.3 → 12.4; the end-on pin is **36x tighter** (4 vs 144
tiles). Compact-box scenes move 1.06-1.07x — the hull pays where
oblongs live, which is where boxes live.

## MOSAIC vs the field (bench_mosaic_vs, v72 — same scenes, same sandbox)

Every family IMPLEMENTED in the bench, timed on the same content, scored
against MOSAIC's exact outputs (see bench_mosaic_vs.zig for the arms'
honest caveats — e.g. the march family simply cannot represent
paraboloid/hyperboloid/disc, and those prims drop out of its scene):

| arm (hero48 @1080p) | frame | vs MOSAIC | resident memory |
|---|---|---|---|
| **MOSAIC** | **26.6 ms** (v71.1: 27.5) | 1x | **3.1 KB** (64 B/prim) + 3.6 KB prep |
| SDF sphere trace (naive whole-field) | 9,961 ms | 374x | 3.1 KB + authored SDF per shape |
| SDF sphere trace (tile-binned march) | 749 ms | 28x | 3.1 KB |
| DDA voxel field 64³ (u16 id/voxel) | 539 ms | 20x | 516 KB (grid) + 1 MB build scratch |
| DDA voxel field 128³ | 896 ms | 34x | 4.1 MB + 8 MB build scratch |
| MESH raster (24-seg, creases) | 104 ms | 3.9x | 327 KB static + 161 KB frame |
| SPLAT (splat-major footprints) | n/a (glow arm) | — | 24 B/splat + 8 B/splat sort scratch |

| arm (dense2048 @1080p) | frame | vs MOSAIC | resident memory |
|---|---|---|---|
| **MOSAIC** | **152 ms** (v71.1: 188) | 1x | **128 KB** + 152 KB prep + content bins |
| SDF naive (quarter-res 320x180!) | 12,822 ms | 84x (at 1/36 the pixels) | 128 KB |
| SDF binned march | 17,693 ms | 116x | 128 KB |
| DDA 64³ | 3,084 ms | 20x | 627 KB |
| DDA 128³ | 3,837 ms | 25x | 4.2 MB |
| MESH raster | 4,354 ms | 29x | 13.0 MB static + 6.2 MB frame |

**Quality vs MOSAIC's exact outputs** (same-id pixels): the SDF march's
t carries its epsilon (mean 0.4 mm, max 38 mm — the family's own
accuracy limit); DDA refines exactly but picks the WRONG PRIM on 35% of
dense hit pixels (one id per voxel loses the min-hit under overlap);
MESH lands at 7 mm mean |dt| (chords) and 0.93°/3.6° mean normal error
(smooth shading across facets; box edge bands at exactly 90°). MOSAIC is
exact by construction — t, id, normals and glow all come from the same
fixed expression tree the differential pins.

**The sort-free doctrine, proven bit-exactly**: after the footprint fix,
the SPLAT arm (splat-major, id-order adds) is BYTE-IDENTICAL to MOSAIC's
ray-major glow walk, and every other arm's glow channels are
byte-identical too — additive emission composes without the sort the
blended-splat pipeline pays 28 ns/splat for (LSD radix, measured in the
bench: 8.1 µs @ 256, 1.85 ms @ 65,536, per frame).

## What it does not claim (honest, as always)

- tori, knots, gyroids stay MESHLET (the lilac rule admits per object;
  a quartic torus solve is the wrong side of the flop ledger), and the
  elliptical capsule joins them (quartic stadium — which is why the v72
  capsule is circular-only).
- the edge-on DISC is the known remaining binning fat (its bounding
  sphere over-covers a thin sliver); the exact conic-dual tangent bound
  is future work, documented at binPrim.
- no CSG unions (separate prims compose via min-hit); the only
  intersection is the slab clip that caps things.
- glow is deliberately UNOCCLUDED additive (the starfield doctrine);
  occluded emission is the host shader's job — it has the z.
- no LOD (it would break bit-exactness — the AWF verdict, kept).
- single-threaded numbers; tile-parallelism is trivial but not wired.

## Status

The AWF slot (now the Mosaic analytic slot): an engine module + the
differential gate + the bench, re-run every build
(`scripts/build_engine.sh --test`, suite `test_mosaic_analytic`;
`bench_mosaic_analytic` for the ledger, `bench_mosaic_vs` for the family
comparison) — and, since **v74, WIRED TO HOSTS**: the C ABI bridge
(`runtime/src/lila_mosaic.zig` + `lila.h`'s ABI 8 surface — build / frame /
bins / row pointers / the oracle render_tile / exact trace+normal probes,
with the wasm tier's thin twins) turns the module's outputs into the
analytic GPU feed: the engine produces the table, the per-frame constants
and the near-to-far walk lists; the host's shader evaluates the same
closed-form expression tree. The bridge gate is `test_mosaic_abi` (every
byte it serves == direct module use) + the c_host `mosaic_host` leg. Since
**v75 the feed has a REAL GPU CONSUMER in the gate**: the wgpu host's
`--probe-mosaic` leg (verify_gpu.sh leg 12) renders the whole frame with
the engine's own scalar pixel law ported op-for-op to WGSL and compares
against `lila_mosaic_render_tile` over every pixel — the winner id pinned
EXACT, zq within one 0.25mm quantum, t/normals/glow within tolerances
MEASURED on llvmpipe (it contracts FMA; an IEEE-faithful GPU should reach
byte parity). The leg's foreign-kind-byte refusal found the pre-v75
bridge TRAPPING on out-of-range kind bytes where lila.h promised -3
`bad-spec` — fixed at the bridge, pinned three ways (the ABI gate A6b,
mosaic_host.c, the GPU leg). Since **v76 the ABI oracle runs the module's
8-LANE production kernel**: `renderTilePackedVec` (the vec loop with the
packed tile store — the full-frame store the v74 oracle fell back to
scalar for) serves `lila_mosaic_render_tile`, bit-identical (G7b + A4,
which now cross-checks the vec bridge against the module's scalar path
through the ABI), 1.25x-2.7x faster per oracle frame (bench_mosaic_abi,
this sandbox; the GPU leg's parity numbers did not move by one ULP).
The VM-opcode half (game code authoring
prims directly) remains future work — the host-authored plane is the
doctrine-compatible wire (the texmap precedent: host-installed render
content). The WGSL shader path (compiler/src/opt/wgsl.rs + forge/wgslpgo.rs)
is untouched and independent.

---

## The modernization run (2026-12-14)

`opt::render` now emits a MODERN plane beside the legacy one: 64-byte drawq
rows read directly, one specialized arm per kind, per-symmetry transforms
(translate / yaw / rotor3d, a 4x4 only for the meshlet), octahedral normals,
the tile clamp and the tangent-cone cull. The same kernel is emitted as Zig
`@Vector(8, f32)` and as a scalar WGSL twin, and the two are compared word for
word.

| slice | commit | what it proves |
|---|---|---|
| 1. modern kernels | `2d17ee4` | legacy geometry byte-identical (55,693 Zig / 7,128 WGSL code bytes); 0 of 4,608 words differ; corruption caught |
| 2. wavefront compacted epilogue | `430f20e` | 0 diffs over ten real frames x four evidence patterns; compact median 28.633 ms vs the 39.892 ms bar; two corruptions caught |
| 3b. real shading | (this commit) | ground blob, GGX + Schlick rim, tail-light bloom, ACES; all four arms carry rows (box 110 / capsule 13 / sphere 24 / mesh 4); the shading law is 0 and 1 code from its f64 twin, and breaking the GGX or the shadow is caught |
| 3a. turbo_rush in real 3D | `87625b5` | the modern plane has a real caller: 151 box rows a frame, 0 discs, baseline state hash unchanged, a frame that reads as a world |
| 3c-1. the road wins, and its colour is proved | `3039c70` | six road pixels (0.3/0.5/0.7 of the half width, frames 150 and 299) read `154,159,169`, 0 codes from the row's f64 twin; the row probe runs after one frame and finds road/grass/car (0, 0, 1 codes); the road colour +8 codes fails the gate by name; seed 7 hash unchanged |
| 3c-2. the three opened frames and the preview | this commit | f0000/f0150/f0299 rendered from the final build and opened: road with its stripe lines to the horizon, the player car, green trees, one pale sphere and the HUD in all three; traffic and ramps do NOT read in any of them |

### Why the road was missing: three separate causes

1. **The world axis.** Slice 3b read the world as Y-up, so rows took their
   depth from `mz` and their height from `my`. The 8.76 x 60 road ribbon stood
   up as a 60-unit WALL, and once the camera rose the frame filled with
   near-field bodies (the "blobs" of the 3c log). The world is Z-up
   (`ba6df4f`, completed in `d1761c3`).
2. **The coplanar height.** Even axis-correct, the road's top and the field's
   top were both at 0.01, so at grazing camera angles the ribbon lost the
   nearest-hit test by centimetres. The grey ground rows are lifted 0.35 above
   the field (`155d5de`).
3. **Coverage and the sample points.** The grass tiles are 208 wide and the
   ribbon is 8.76 wide, so the road is legitimately COVERED at its outer edge
   by a ramp or a field tile. The road won at its centre the whole time; the
   old check sampled the edge, where reading grass is correct. The sample now
   sits at 0.3, 0.5 and 0.7 of the half width and the 2-code tolerance did not
   move (`3039c70`).

Still open: the meshlet arm renders the meshlet BOUND, not its triangles; no
traffic car and no ramp reads in the three opened frames; coins read as pale
spheres, not discs; turbo_rush's shading is analytic (one sun, a ground blob,
no shadow map, no GI); the HUD is flat screen-space geometry with no text.

---

## The mesh arm draws triangles (2026-12-14)

The modern plane's `mesh` arm solved the meshlet's bounding sphere: every mesh
in the world drew as a ball of radius = half its AABB diagonal. It now draws
**one triangle per row**, in world space:

| row field | triangle payload |
|---|---|
| `cx,cy,cz` | v0, a corner |
| `p0,p1,p2` | e1 = v1 - v0 |
| `qx,qy,qz` | e2 = v2 - v0 (this arm has no rotor) |
| `p3` | the octa16x2 FACE normal |
| `r` | max(|e1|,|e2|) — the cone reject only, never drawn |

The solve is a two-sided Möller–Trumbore, mul/add/sub plus one divide, the same
ops in the Zig kernel and the WGSL twin (RG10: 0 of 4,608 words differ). No new
kind and no new opcode: the 64-byte row already carried the nine floats. The
4x4 is gone, because a world-space triangle has nothing left to place.

Rows per frame, seed 7: 151/152/167 before, **726/704/765** after; the
mesh-arm instances go 4/6/6 -> 25/24/26 and the world's meshes hold 10,872 /
10,944 / 12,024 triangles. The state hash does not move: `0x10C40DB5022A35A5`.

`--corrupt-mesh-bound` draws the old bound row again (the revert lever),
`--mesh-probe` measures one dash, `--dbg-mesh1` prints the counts.

Open, and it is content rather than render: the coin is an 8-corner box mesh
and this seed never draws it (`c.y > 180`); the ramps never reach the draw
list either. The dash pixel check that was to prove the arm failed to separate
the plate from the bound sphere (its top face is a sliver at eye height and the
horizon fog is white), so it is not in the gate.

---

## Slice E1 — opt-in PCSS soft shadows (2026-12-15)

The Mosaic display tail (`runtime/src/present.zig`) now has an opt-in
percentage-closer soft-shadow (PCSS) path in `runtime/src/softshadow.zig`.
It is additive: old carts set neither opcode and keep the legacy
`Style.light_ang = 0.075` closed-form path and all 90 state hashes / 9
snapshots unchanged. Two cart opcodes come from `spec/render_spec.toml`
(generated artifacts rebuilt, never hand-edited):

- `LIGHT_RADIUS` 0xFC pops radius in Q24.8 radians raw; default 0 means a
  hard shadow. An explicit 0 uses the exact `light_ang -> 0+` limit branch
  of the existing closed-form shadow law (added in `lightVisCRow` /
  `shadowAoCRow`), so a hard frame is byte-identical to the non-PCSS hard
  path.
- `SHADOW_PCSS` 0xFD pops on/off (0/1); the runner `--soft-shadows` flag is
  the other opt-in. The 0x00..0xFB wire range was full, so 0xFC/0xFD were
  taken from the fused-op range: `FUSE0` moved 0xFC -> 0xFE and
  `FUSE_PAIRS` shrank 4 -> 2 (the last two pairs `I2F+PUSH_S8` and
  `PUSH_POOL+ADD_F` were cut; bytes below 0xFC are unchanged). Shared
  `lila_light_radius` / `lila_shadow_pcss` leaves serve interp/AOT C/LLVM/
  wasm. Generated WGSL still passes naga in `render_gate.sh --strict`.

### Map and lookup (exact counts, kernel, rounding)

- Map: fixed 256x256, 16 texels per world unit (16-world side, window
  centred on the admitted caster bounding box in light space). Light space
  basis: `axis = -normalize(light_dir)`, orthonormal `u = normalize(cross(
  axis, up))`, `v = cross(axis, u)`. All map/lookup maths is Q16.16 integer
  (`toQ16` truncates toward zero after `x*65536`, NaN -> 0; `roundQ16`
  rounds nearest half-away-from-zero; map coords floor by `>>16`).
- Casters: bounded spheres `r <= 4` (glow never casts; planes/large
  receivers skipped), projected as a disc in `(u,v)` with depth
  `center.axis - radius/2` (nearest depth wins, ties keep lower id; the
  map stores the prim id tag and the receiver skips its own id).
- Receiver depth: `pd = dot(p, axis) - 5243` (0.08 world bias, Q16.16).
- Blocker search: **16 taps** — `PATTERN[0] = (0,0)` plus 15 Vogel-disc
  points quantised to Q8.8, fixed seed phase 0x5EED1234; per pixel the
  pattern is rotated by `rot = hash(x,y,0x5EED1234) & 3` quarter turns
  (integer hash, deterministic across tiers). Search radius
  `search_tex = clamp(alpha_rad * 32, 1, 12)` texels Q16.16. Tap offset =
  `center + roundQ16(offset_q8 * search_q >> 8)` texels, nearest texel;
  outside / empty / same receiver id = lit. A tap is a blocker iff
  `map_depth < pd` (strict); blocker depth is the arithmetic floor
  `@divFloor(sum, count)` (i64). No blocker -> visibility 1.
- Penumbra estimate: `pen_tex = clamp(((pd - bd) * alpha_q16) >> 12, 0,
  20 texels)` Q16.16; the radius grows with blocker distance (the >>12
  combines the Q16.16 divide and the 16 texels/world scale).
- Filtered compare: **16 taps** (same seeded Vogel pattern and rotation)
  inside `pen_tex`: offset = `center + roundQ16(offset_q8 * pen_q >> 8)`,
  nearest texel; outside / empty / same receiver id or `pd <= depth` is
  lit, otherwise shadowed. Visibility = `lit_count / 16` (equal weights).

### Demo, gate and measured numbers

`demo/phys3d_softshadow.lila` (320x240): ground plane plus three boxes at
heights 0.9 / 1.9 / 2.9 above the ground, z staggered 10.86 / 10.16 / 9.45
so all three ground shadows cross row 176 at x~100/161/213. Frames 1..60
render hard (`shadow_pcss(0); light_radius(0.0)`), frames 61..120 render
PCSS (`shadow_pcss(1); light_radius(0.10)`).

`scripts/test_softshadow.sh` + `scripts/check_softshadow.py` +
`scripts/wasm_softshadow_frame.mjs` pin frame 60 (PPM FNV
`0x63C61823219785D0`, state `0xFA7E7C2885BE1431`) and frame 120 (PPM FNV
`0x5152D4428408E7B3`, state `0xB565DFFAF1F36B29`), and assert:

- row 176 left transition width (10%..85% of local shadow depth): hard
  0.77 / 0.75 / 0.75 px (low/mid/high blockers) vs soft 2.34 < 5.39 < 7.71
  px — strictly monotonic with blocker height;
- hard frame byte-identical to the existing non-PCSS hard path (forced
  `--soft-shadows` with radius 0 fallback);
- soft-vs-hard changed 1,136 / 76,800 pixels (472 > 2 LSB shadow, 664 at
  1 LSB AO-bin tail), above the empty-scene (ground-only) control floor of
  0 changed pixels (empty hard == empty soft);
- interp / AOT C / LLVM PPMs byte-identical, and wasm present-tail FNV and
  abi state equal native (`lila_present_frame`);
- teeth `--corrupt-softshadow-penumbra` (constant 4-texel penumbra) and
  `--corrupt-softshadow-blocker` (centre-only 1-tap blocker search) print
  `SABOTAGE softshadow-penumbra|blocker landed` then fail the checker;
- cost leg `--softshadow-bench`, 9 interleaved runs: hard median 11,467,826
  ns (spread 8,013,835..14,112,657), soft median 14,898,877 ns (spread
  11,980,136..18,378,620), delta +3,431,051 ns (+29.9%) per frame at
  320x240. The benchmark times `present.frameBinned` with PCSS map prep
  included and the same bins on both sides. The cost is real and opt-in
only; the exact cheaper version is shipped as Slice F1 below (tile marks,
map/screen bbox cull and exact tap reuse; no tap-count change).

---

## Slice E2 — every caster casts (2026-12-15)

Opt-in (`shadow_casters(1)` / runner `--all-casters`) closes three holes:

1. **Wide casters.** The old `softshadow.addCaster` refused `r > 4`
   (`runtime/src/softshadow.zig:260`); the default path keeps that 4-unit
   cap. The opt-in cap is 32 world units; rows past 32 are treated as
   receivers/planes and skipped. The map now fits the admitted caster bbox
   (one world padding, minimum 1 texel/world) instead of the fixed 16-world
   window, so a wide wall, a large mesh and text all share the 256x256 map.
2. **Mesh casters.** `draw3di` captures its mesh under the opt-in;
   `drawlist.meshBound` computes the true Q24.8 AABB from the mesh's own
   vertices (and yaw), `softshadow.meshBoundQ24` / `meshRadiusQ24` provide
   the bound/radius, and `lila_mosaic.buildFromDrawq` stages it as its true
   box. The old clamped `rowRadius` 1.1 (`turbo_boot.zig:438`) is forced
   only by the `--corrupt-mesh-radius` tooth; the default path is unchanged.
3. **World text.** `engine.drawLabelGlyphs` captures inked glyph blocks
   only when `!screen_space and cam3Active()`. `label_screen` bit 1 is the
   screen-space HUD flag and never enters the extras list, so HUD text casts
   zero shadow pixels. Opt-in carts use the Y-up `projLabelYUp` anchor
   projection and queue each block center as a small sphere caster; old carts
   keep `proj3`.

`drawq` token `0xFFFF` marks a receiver row (`OcclRow.receiver`, the reused
pad byte); `pcssPrepare` skips receivers and queues the world-label extras.
`SHADOW_CASTERS` is 0xFE in `spec/render_spec.toml`; wire was full, so
`FUSE0` moved 0xFE -> 0xFF and `FUSE_PAIRS` shrank 2 -> 1 (dropped
`I2F+PUSH_POOL`, kept `RAND_MAX+I2F`). Shared `lila_shadow_casters` leaf serves
interp/AOT C/LLVM/wasm; generated files rebuilt by cargo and naga still passes.

`demo/phys3d_casters.lila` (320x240): 10-unit wall at x=-8, indexed mesh slab
8 x 3 x 1.5 at x=0, world label `HI` at x=8, screen HUD `HUD` at (8,8), each
caster on its own `0xFFFF` receiver patch. `scripts/test_casters.sh` pins
frame 30 (PPM FNV `0x2DB1E38320ACDDA6`, state `0x75F53783A37913A3`) and
measures wall shadow span 79 px row 170 (> old 4-unit limit 53.3 px), mesh
span 111 px row 176 (8 units = 106.7 px, +/-20%), world-label shadow 98 px,
HUD removal 50 px all inside its glyph box (0 outside). Interp/AOT C/LLVM/wasm
frames are byte-identical. Teeth print `SABOTAGE caster-cap landed` and
`SABOTAGE mesh-radius landed`, then fail pin/facts. Cost (`--casters-bench`,
5 invocations x 9 interleaved off/on runs; median of the 5 run-medians): off
median 8,716,655 ns (run medians 8,671,063..9,256,225; all-run spread
8,598,144..12,244,197), on median 12,875,047 ns (run medians
12,804,667..13,684,236; all-run spread 12,698,366..21,073,111), delta
+4,158,392 ns (+47.7%) per frame at 320x240; opt-in only.

---

## Slice F1 — exact PCSS cost cut (2026-12-15)

No new opcode, no wire change, no tap-count change (default 16+16 stays),
no change to any pinned pixel. Three exact optimisations in
`runtime/src/softshadow.zig` + `runtime/src/present.zig`:

1. **Per-tile caster marks.** The 256x256 light-space map is split into
   16x16 tiles of 16x16 texels. `finish()` sets `tile_base` whenever a caster
   writes a texel, then dilates it 3x3 into `tile_any`. The max blocker search
   offset is 12 texels, so a receiver in an unmarked tile cannot sample a
   caster texel with any of the 16 taps; `lookup` returns 1.0 immediately
   (the blocker search would find zero blockers and return 1.0).
2. **Screen bounding-box cull.** `setScreenBounds` projects the caster
   shadow volume: occupied map texel bbox expanded by 20 texels (12 search
   reach + 8 padding), depth along the light axis at or past the nearest
   caster depth minus 0.25, camera z > 0. With axis.z > 0 the prism image is
   the convex hull of the 4 base-rectangle corners and the light-axis
   vanishing point, plus a 3-pixel margin. `present.frameBinned` skips whole
   32x32 pixel blocks outside that bbox; `lookup` also checks the bbox per
   pixel for partial blocks.
3. **Exact tap reuse.** The frame's `alpha_raw` is fixed, so the 4 x 16
   rotated, scaled, rounded blocker-search offsets are computed once when
   alpha changes (`ensureSearchTable`) and reused by every lookup, with
   compile-time `ROT_PATTERN` arrays shared by blocker and filter loops.
   The literal per-tile blocker-depth estimate reuse was dropped: the filter
   compare uses receiver `pd` (not `bd`), and `bd` is already computed once
   per pixel; across neighbours `pd` and the blocker set differ, so sharing
   it would not be bit-exact. No 8+8 mode was added (16+16 unchanged).

Pinned CPU (`taskset -c 0`), 5 invocations x 9 interleaved runs at 320x240;
median of the 5 run-medians (range of run medians, all-run spread):
- Soft demo `--softshadow-bench`: baseline hard median 7,688,314 ns
  (7,609,584..7,925,424; all-run 7,543,544..10,637,155), soft median
  9,927,505 ns (9,594,855..10,080,865; all-run 9,534,305..14,626,548),
  delta +2,239,191 ns (+29.1%). After trick 1: soft median 9,024,014 ns
  (-903,491 ns, -9.1%; tile_skips=205,090/9 runs). After trick 2: soft
  median 8,462,274 ns (bbox_skips=284,480/9 runs; -561,740 ns, -6.2%). After
  trick 3: soft median 8,254,825 ns (8,070,275..11,254,925; all-run
  7,915,993..14,162,657; tap_reuse=58,530/9 runs; -207,449 ns, -2.5%), hard
  median 8,320,484 ns, delta -65,659 ns (-0.8% — soft at parity with hard).
- Casters bench `--casters-bench`: baseline off median 8,644,084 ns
  (8,611,285..8,833,915; all-run 8,565,635..9,135,515), on median 12,762,027
  ns (12,717,896..13,146,277; all-run 12,625,407..13,444,417), delta
  +4,117,943 ns (+47.6%). Trick 1 on median 13,314,597 ns (tile_skips=10,450;
  small on this scene because casters fill the fitted map); trick 2 flat
  (bbox_skips=0: the single-light caster bbox spans this screen); trick 3 on
  median 11,231,946 ns (11,176,866..12,833,947; all-run 10,972,275..18,244,909;
  tap_reuse=440,140) vs off median 8,657,165 ns (8,617,424..10,638,636;
  all-run 8,532,815..13,650,907), delta +2,574,781 ns (+29.7%). On median
  improvement vs baseline -1,530,081 ns (-12.0%); delta improvement
  -1,543,162 ns (-37.5%).

All pins unchanged: E1 frame 60 PPM FNV `0x63C61823219785D0`, frame 120
`0x5152D4428408E7B3`; E2 frame 30 PPM FNV `0x2DB1E38320ACDDA6`, state
`0x75F53783A37913A3`; interp/AOT C/LLVM/wasm identical. Three new sabotage
legs in `scripts/test_softshadow.sh`: `--corrupt-tile-cull`,
`--corrupt-bbox-cull`, `--corrupt-tap-reuse` print `SABOTAGE ... landed`,
keep the exact pinned frame, and fail the bench check on their zeroed
counter (tile_skips=0 / bbox_skips=0 / tap_reuse=0).


## Slice S3 — turbo_rush full feature cart (2026-12-15)

`turbo_rush/turbo_rush_s3.libyte` (new opt-in cart; old `turbo_rush_sim`
untouched) exercises `TEX_SET`/`MESH_TILE` textures, `SHADOW_CASTERS`/
`SHADOW_PCSS`/`LIGHT_RADIUS` soft shadows, `AUDIO_*` spatial voices, and
the 95-glyph HUD in one 300-frame scene. Gate `scripts/test_turbo_rush_mosaic.sh`
pins seed 7/300f state hash `0x0B6BC0DFAF30037E`, preview
`build/turbo/preview.png`, frame-150 PPM sha256, audio WAV sha256, HUD-vs-SRAM
values at f150/f299, texture/shadow pixel diffs, and four sabotage legs.
Cost: +8.472 ms/frame for the four features (52.523 -> 60.995 ms/frame
median, 5 batches x 9 interleaved runs, 60 rendered frames).

## Part 2 slice 1 — scanline-parallel turbo_rush render (2026-12-17)

The modern `turbo_rush` runner now renders independent scanlines in
parallel on native builds (`renderGroup` / `renderScanline`; atomic cursor,
main thread participates, capped at available CPUs, honours `--threads 1`
and `LILA_NO_THREADS`; wasm path stays sequential). Each worker keeps
private telemetry, merged in fixed order after join; pixels write disjoint
rows so results are order-independent. `texatlas.ensure()` runs before
spawning. 5-run median on `turbo_rush_s3` (60 rendered frames, seed 7,
no audio): 59.2584 -> 19.9082 ms/frame (2.98x); all pinned hashes, PPM
sha256, audio sha256 and sabotage legs unchanged/green.

## Part 2 slice 2 — box near-plane clip cull (2026-12-17)

Box rows are now clipped to the kernel's near depth plane before projection;
an all-behind box is marked dead instead of being tested in every group, and
a box crossing the plane gets exact clipped screen bounds. 5-run median on
`turbo_rush_s3`: 20.2233 -> 12.3659 ms/frame; box calls 22.56M -> 3.08M.
`--no-cull` matches exactly; all four corrupt levers move pixels.

## Part 2 slice 3 — kernel fast path, shade/bloom, fixed setup (2026-12-17)

Identity-rotor box rows now use a local vector slab solve (`localBoxTraceVec`
with scalar origin, fast rsqrt/cone-alive guard and deferred local shadow
visibility) instead of the generated box call. `shadowVisS3` is inlined and
unrolled with a bounds-free interior path. Column rays are precomputed and
normalized 8 lanes at a time; ACES/transfer are vector4; texture sampling has
a native 32-bit repeat path with byte-swapped loads and a bit-exponent LOD
fast path; the ground blob grid is frame-fitted at 256x256 2-unit cells with
union-bbox and pre-divide rejects; group rects are cached for buckets; the
kernel shadow clear uses `@memset`. Parallel banded shadow build was measured
slower (0.74 vs 0.35 ms, thread spawn dominates) and not kept; group setup
runs inside the parallel render workers.

Paired same-load A/B (5 alternating runs, 60 frames, seed 7): total median
13.9214 -> 10.7858 ms/frame, spread 4.4307 -> 2.0354, delta -3.1356 ms
(-22.5%), larger than slice 2's 2.6333 ms spread. Kernel 3.6061 -> 2.2836 ms,
shade 6.5109 -> 4.5524 ms. Single-thread: 39.4034 -> 27.9680 ms (-29.0%).
Unpaired final 5-run sample: 11.9355 ms (spread 2.1649). S3 state hashes,
preview/audio pins, four S3 sabotage legs and six corrupt PPM diff legs
remain green/changing.

## Part 2 slice 4 — shade vectors, persistent pool, single-thread cuts (2026-12-17)

Tone mapping/transfer and fog run 4 lanes at a time; `shadowVisS3` hoists
its frame constants and skips the soft taps when kernel visibility is zero;
texture repeat sampling uses shift-only coordinates and one `blendRepeat4`.
The blob grid is now generation-stamped per-cell linked lists (1-unit cells,
512x512, 60000 entries) with body-ordered global merge and a conservative
ellipse/cell reject before the exact divides. Identity-rotor box normals are
cached per row (`row_box_nrm`). The persistent futex pool runs render jobs
and both shadow-map band builds behind one barrier on native multi-thread
frames; wasm and `--threads 1` compile to the sequential path. Rejected:
shadow offset precompute, shared-floor shadowVis, 4-lane direct/GGX (slower
single-thread), lazy cone `inv_r` plus RGB-only blend.

Paired alternating-order A/B (5 runs, 60 frames, seed 7): total median
14.4358 -> 10.8853 ms/frame (spread 4.7610 -> 3.0346, delta -3.5505 ms,
-24.6%); kernel 2.9571 -> 2.5607, shade 5.2382 -> 3.9941. A quieter adjacent
paired session: 9.8368 (spread 0.3037) -> 7.8941 (spread 0.8360), shadow
0.3196 -> 0.1981. Single-thread 29.7982 -> 27.8785 ms (spread 5.5166 ->
3.4135, -6.4%); shade 13.5196 -> 11.4146 (-15.6%). Parallel and
single-thread state hashes match on seeds 7 and 8. All gates, S3 pins and
six corrupt PPM diff legs remain green/changing.


## Part 2 slice 5 — texture, soft shadow, sky fast path (2026-12-17)

Texture repeat sampling keeps raw little-endian words, blends in four
u16 lanes with one final byte swap, skips the alpha blend on the RGB-only
path, bypasses the ready/tile checks at the shade call site, and derives
ground LOD from the float exponent plus a level-base table. `shadowVisS3`
precomputes its eight tap offsets once per frame and builds interior and
border tap indices in 8-lane vectors; the kernel shadow query batches its
8-lane coordinates and uses truncation instead of floor in the interior.
Blob cell stamps pack generation and head into one u32 and each node uses
per-entry SoA fields. A pure-sky group with no reachable bloom is tone
mapped once (RGB packed in one vector4) and stored eight times. Native
shadow workers still overlap bloom/blob/row-screen/bucket setup; wasm and
`--threads 1` keep the sequential paths. Rejected after measurement:
new direct/GGX branch-light path (skip-6 inside noise; earlier 4-lane
direct/GGX regressed single-thread shade), sequential shadow combine pass
(shadow stage 0.3151 -> 0.3193 ms single), and extra bucket-shift overlap
(no separate total win).

Paired final A/B (12 multi pairs, 8 single pairs): total median 8.5045 ->
7.8420 ms/frame multi (spread 2.5072 -> 2.0006; paired-delta median
-0.0557), single 25.3931 -> 25.4038 ms (spread 3.9324 -> 6.5620). The
median move 0.66 ms is below slice 4's 0.8360 ms quiet spread: this slice
is marginal by the stated rule. All state hashes, PPM frame 59, gates and
six corrupt PPM diff legs remain green/changing.


## Part 2 slice 6 — empty-group skip, slice 5 cleanup (2026-12-17)

Slice 5 quiet step A/B dropped the 16-bit vector texture blend (multi
shade +0.25 ms, single neutral); the scalar raw-word blend with the fast
RGB leaf remains (`7c4573f`). For groups whose row bucket is empty and
whose always list is empty, `renderEmptySkyGroup` now skips ray setup,
array init and the kernel completely and shades bloom plus sky directly;
when no bloom point can reach the group, one RGB vector tone map is
stored for all eight lanes. A kernel `any_box` guard skips the batched
kernel shadow query when no box hit is pending. Lane groups over the run
fall from 1,474,560 to 776,760.

Quiet paired A/B (5 alternating runs, 60 frames, seed 7) vs `ef508df`:
multi total 8.1368 -> 6.5085 ms/frame (move -1.6283, pair delta -1.5495,
all 5 faster; kernel 1.9704 -> 1.4154, shade 3.2549 -> 2.8404); single
24.8167 -> 20.9649 ms (move -3.8518, pair delta -4.0350, all 5 faster;
kernel 6.8760 -> 5.1739, shade 10.0868 -> 9.6218). An 8-pair check also
favoured the new binary on 7/8 pairs. All gates, hashes, PPM pins and six
corrupt PPM diff legs remain green/changing.


## Part 2 slice 7 — web atlas fast path (2026-12-17)

Native shade attempts (row sky tone table, bucket prefilter, unrolled
texture blend) showed no repeatable win and were dropped. The real web
single-thread cost was the atlas: on wasm each OutArena section was a
chain of 64 KiB slabs, so `atlas_ptr` stayed null and each texel byte
walked the slab chain. The `.atlas` section is now contiguous on wasm
(like `.stream`), and `atlas_ptr` is published on every target so the raw
fast RGB sampler runs on wasm. Paired A/B on `lila_turbo_frame` (512x384,
frame 59, Node): 113.644 -> 49.174 ms (-64.47 ms, 5/5 pairs faster;
confirmation 112.541 -> 48.724). Output FNV `0AF8F6D5832CCADD` and rows
863 match old and new wasm. Native timing is unchanged within noise. All
gates, including `test_out_arena.sh`, stay green.


## Part 2 slice 8 — wasm scalar tone on non-SIMD (2026-12-17)

The wasm SIMD build flag measured about 10 ms faster steady-state (5/5
pairs), but the wasm freshness gate hardcodes the non-SIMD ReleaseSmall
command and gate text edits are forbidden, so the flag was dropped. Native
box winner simplification was also dropped (wasm -0.44 ms 5/5 but native
single shade +0.24 ms); scalar box trace and wasm scalar ray setup showed no
repeatable win and were dropped.

Kept: a wasm-only scalar ACES tone and transfer path in the lane pass, bloom
helper and sky paths. With no wasm SIMD, the `Vec4f` helpers were scalarized
with spill overhead; the scalar path uses the same ACES formula and transfer
function. Native keeps the vector path. Paired wasm A/B (5 alternating pairs,
512x384, frame 59, Node): 51.422 ms (spread 0.109) -> 47.942 ms (spread
0.102), move -3.480 ms (-6.8%), pair-delta median -3.483, 5/5 faster; FNV
`0AF8F6D5832CCADD` and rows 863 match. Native single-thread 5 alternating
runs: total 19.5182 -> 19.5450 ms (spread 2.684 -> 2.594), shade 9.0133 ->
8.9901, kernel 4.8132 -> 4.8199, calls unchanged. PPM frame 59 and all six
corrupt proof PPMs match slice 7; all gates stay green.


## Part 2 slice 9 — wasm scalar box fast path + hot inline (2026-12-17)

Wasm ablations on the 47.9 ms frame: removing the fast box arm dropped
total from 46.3 to 8.7 ms (the arm accounts for 37.5 ms including the hit
shade it triggers); removing the nonempty shade block dropped it to
31.9 ms. The identity-rotor box trace/winner path was the largest wasm
stage. Added a wasm-only scalar fast path (`localBoxTraceScalar`, same
strict slab operations and order, dead-lane cone test, scalar ray arrays)
and forced `inline` on `sunDir`, `albTab`, `aces` and `transferByte`.
Scalar shadow taps (+0.55 ms), unchecked shadow pointers (native +0.80 ms
pair delta) and raw row pointers (native +1.26 ms) were rejected on
measurement.

Paired wasm A/B (7 alternating pairs, 512x384 frame 59, Node): 46.085 ms
(p10-p90 45.462-46.398) -> 41.583 ms (40.839-41.963), move -4.503 ms
(-9.8%), pair-delta median -4.435, 7/7 faster. FNV `0AF8F6D5832CCADD`
and rows 863 match. Native single-thread 9 alternating runs: total
22.4125 -> 22.1709 ms (pair delta -0.240, 6/9), shade 10.4464 -> 10.0825
(pair delta -0.243, 6/9), kernel 5.4534 -> 5.5720 (noise). PPM frame 59
and all six corrupt proof PPMs match slice 8; all gates green.


## Part 2 slice 10 — wasm scalar shade + fused tone (2026-12-17)

Three wasm-only exact changes: the kernel shadow query precompute in the
box fast branch now runs scalar per active lane (same strict operation
order); the main lane loop on wasm writes fog + ACES + transfer directly
when `bench_skip_shade == -1`, skipping the second tone pass and its
arrays; and the empty-sky-group bloom loop writes tone directly instead of
a second pass. Row sky cache, deferred winner stores, early slab exits and
scalar ray setup all rejected on measurement.

Paired wasm A/B (13 alternating pairs, 512x384 frame 59, Node): 42.259 ms
(p10-p90 41.189-48.419) -> 40.979 ms (39.762-46.724), move -1.280 ms
(-3.0%), pair-delta median -1.437, 12/13 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match. Native inline rerun: total 20.8591
-> 21.8413 ms (+0.321, 3/9), shade 9.4832 -> 9.9782 (+0.129, 3/9), kernel
5.1433 -> 5.6056 (+0.166, 0/9); identical-binary control bias was -0.691
ms (4/7), so the native gain is not confirmed. PPM frame 59 and all six
corrupt proof PPMs match slice 9; all gates green.


## Part 2 slice 11 — glyph bucketing + scalar shadow/tone (2026-12-17)

Glyph rows (kind 6) now get their exact cell rect as a screen box and enter
the per-group row buckets instead of being always-tested in every group;
the exact glyph cell test still runs and row order is unchanged. Also added
the `n_always == 0` fast row pick, scalar wasm shadow taps in
`shadowVisS3` (unrolled fast path, scalar slow path, offset arrays), a
simplified `localBoxTraceScalar` final test with zero-axis early return,
and removed redundant `@floor` in `transferByte` and `@max(...,0)` in
`aces`.

Paired wasm A/B (25 alternating pairs, 512x384 frame 59, Node): 43.303 ms
(p10-p90 39.759-58.119) -> 40.754 ms (37.357-55.697), move -2.549 ms
(-5.9%), pair-delta median -2.861, 22/25 faster; an earlier 25-pair run
gave 44.628 -> 40.891 ms (-3.738, 24/25). FNV `0AF8F6D5832CCADD` and rows
863 match. PPM frame 59 and all six corrupt proof PPMs match slice 10; all
gates green. Native timing was not measured this slice.


## Part 2 slice 12 — box winner rows + shadow offsets + sun cache (2026-12-17)

Six exact cuts kept: the wasm scalar box branch drops its `bc`/`bk`
winner stores and the shade loop reads `rows[bri[l2]]` through one row
pointer; glyph rows precompute their screen rects in `buildRowScreen` and
the row cull reuses them; `shadowVisS3` wasm fast taps compute the eight
offsets from `rt`/`rtd` instead of loading the offset arrays; the sun
direction cache starts with the exact f32 direction and ready=true; and
`s3_frame` plus `shadows and sh_ready` are hoisted before the lane loop.
A row-box-fast bool array (+1.845, 1/25), removing the `sh_ready` guard in
`shadowVisS3` (+0.433 dmed, 8/25) and a sky/glyph branch merge (identical
binary) were rejected.

Paired wasm A/B (25 alternating pairs, 512x384 frame 59, Node): 39.978 ms
(p10-p90 39.550-48.601) -> 39.029 ms (38.235-47.751), move -0.949 ms
(-2.4%), pair-delta median -1.289, 22/25 faster; an earlier quiet run gave
38.575 -> 37.093 ms (-1.482, 23/25), and an earlier combined run gave
40.946 -> 37.649 ms (-3.297, 20/25). FNV `0AF8F6D5832CCADD` and rows 863
match. Native paired once against the slice 9 runner (13 alternating
pairs, 60 frames): single-thread total 21.7871 -> 21.3319 ms (-0.455,
9/13), multi-thread total 6.8472 -> 6.2302 ms (-0.617, 9/13); kernel
5.4654 -> 5.0760 single and 1.5610 -> 1.3338 multi; shade 9.9463 ->
10.0259 single and 3.0072 -> 2.7934 multi. PPM frame 59 and all six
corrupt proof PPMs match slice 11; all gates green.


## Part 2 slice 13 — scalar shadow slow loop + box shadow scan (2026-12-17)

Two wasm cuts kept: `shadowVisS3` computes its tap coordinates (`xs`/`ys`)
once before the bounds branch, the slow border path reuses them instead
of reloading `sh_offx`/`sh_offy`, and its eight taps are unrolled with
`inline for`; the box kernel shadow query drops the `any_box` pre-scan
on wasm and scans the eight lanes once. Row-level slab precompute,
moving the normal load into the winner, fusing the box shadow query into
the shade loop (with or without `hp` reuse), texture level-0
specialisation, direct `rt` axis offsets, removing box `bn` stores and
slab-array precompute were all rejected on measurement.

Paired wasm A/B (separate alternating Node processes, 21 pairs, 512x384
frame 59): 37.640 ms (p10-p90 36.595-46.894) -> 37.409 ms
(36.542-40.598), move -0.231 ms, pair-delta median -1.160, 14/21 faster;
an earlier 21-pair run gave 39.864 -> 38.793 ms (-1.070, pair-delta
-1.471, 12/21). FNV `0AF8F6D5832CCADD` and rows 863 match. PPM frame 59
and all six corrupt proof PPMs match slice 12; all gates green.

## Part 2 slice 14 — blob entry layout + packed links (2026-12-17)

One structural cut kept in the largest measured sub-stage: blob shadow
cell entries now store all eight body fields in one `BlobBody` struct
array (`blob_ent`) instead of eight parallel arrays, and the body row and
next node share one `u32` link (`blink_pack`). One node step reads one
32-byte entry and one link word; body order and output are unchanged.

Rejected on measurement: removing the box `bid` array with a `bri`
sentinel (+0.706 pair-delta, 4/51); replacing `box_pending` with a
`bv = -1` sentinel (+0.716, 14/51); texture 64-bit paired texel loads
(+0.312, 11/51; separate-process p10 +3.183, 2/7); box lane range from
`row_bx0/bx1` (+1.354, 11/51); fusing the box shadow query into the shade
loop (separate-process p10 +0.666, 2/11, despite a noisy in-process
-0.784, 129/201).

Profile of slice 13 wasm (skip-variant separate-process p10, 7 pairs):
box arm about 31 ms of 37 ms; lane loop body about 14 ms; shadows about
3.6 ms; mesh about 0.8 ms. Inside the box arm: blob shadows about 2.1 ms
(no_blob -2.102, 7/7), texture about 1.2 ms (no_tex -1.179, 6/7), fog
about 1.0 ms (no_fog -0.965, 7/7); box query (+0.298), soft shadow
(-0.145) and GGX (+0.184) are inside the noise.

Paired wasm A/B (in-process alternating two-module pairs, 201 pairs,
512x384 frame 59): 41.282 ms (p10-p90 37.335-53.365) -> 39.130 ms
(36.092-52.472), move -2.152 ms, pair-delta median -1.329, 153/201
faster. Separate-process runs were noisy and mixed: p10 15 pairs
36.978 -> 38.366 (move +1.388, pair-delta -0.210, 9/15); median 7 pairs
38.047 -> 36.709 (move -1.338, pair-delta +0.452, 3/7). FNV
`0AF8F6D5832CCADD` and rows 863 match. Native paired once (13 pairs):
single total 22.0846 -> 21.8592 (-0.225, pair-delta -0.330, 8/13),
kernel 5.6082 -> 5.2874 (-0.321, 11/13); multi total 7.6044 -> 7.4360
(-0.168, pair-delta -0.062, 8/13). PPM frame 59 and all six corrupt
proof PPMs match slice 13; all gates green.

## Part 2 slice 15 — blob shadow union box skip (2026-12-17)

One structural cut kept in the blob shadow stage: when the frame has no
global blob bodies (`blob_nglob == 0`), the per-ground-pixel union box
bounds test is skipped; every body is in the cell grid, so the grid bounds
check alone is exact. Output and body order are unchanged.

Rejected on measurement: box row minimum distance per lane (+0.707
pair-delta, 60/201); row-level minimum distance (+2.473, 40/201); box
trace early exit after each axis (+1.745, 33/201); bloom loop inversion
into a per-point lane pass (in-process -0.871, 150/201; separate-process
p10 -0.149, 8/15; combined with blob union +0.889, 25/201); tighter bloom
lane range (+3.765, 47/201); local counter aggregation (+0.494, 69/201);
removing the `sunDir` branch (+0.036, 97/201); i32 texture sampler
(+0.647, 58/201); bloom sky fast tone (+0.048, 90/201); packed RGBA
store (-0.296, 124/201) and fog near/far branches (-0.374 to -0.457)
were below noise and not kept.

Paired wasm A/B (in-process alternating two-module pairs, 201 pairs,
512x384 frame 59): 40.618 ms (p10-p90 38.559-57.907) -> 38.567 ms
(37.232-54.167), move -2.051 ms, pair-delta median -1.588, 154/201
faster. Separate-process p10 15 pairs: 38.161 -> 37.694 ms (move
-0.467, pair-delta -0.336, 8/15). FNV `0AF8F6D5832CCADD` and rows 863
match. Native paired once (13 pairs): single total 23.3915 -> 23.5617
(+0.170, pair-delta -0.008, 7/13), shade 10.8922 -> 10.7658 (-0.126,
pair-delta -0.246, 7/13); multi total 8.0632 -> 8.1330 (+0.070,
pair-delta +0.172, 6/13). PPM frame 59 and all six corrupt proof PPMs
match slice 14; all gates green.

## Part 2 slice 16 — near fog bypass (2026-12-17)

One structural cut kept in the wasm shade lane loop: hits with `bt <= 130`
have fog factor exactly 0, so the fog divide, clamp and lerp are skipped
and the shaded colour is added directly. Mid and far hits keep the exact
original fog expression. Output is unchanged.

Rejected on measurement: remove the group row-cull check when the bucket
is active (in-process -0.311, 105/201; process p10 +0.447, 4/11); split
the box lane loop on `cearly` (+1.685, 80/201); precompute box slab
offsets per row (+1.128, 74/201); texture fast sampler with no
atlas-null check (in-process -1.042, 123/201; process p10 -0.195, 8/15,
median +0.008); blob grid-only fast path (+0.022, 100/201); far fog
branch with clamp removal (in-process -0.834, 120/201; process p10
-0.498, 7/11, median +0.115); packed RGBA store (in-process -0.296,
124/201; process p10 +0.135, 5/11).

Paired wasm A/B (in-process alternating two-module pairs, 201 pairs,
512x384 frame 59): 44.728 ms (p10-p90 37.528-56.377) -> 42.887 ms
(36.756-56.223), move -1.841 ms, pair-delta -0.688, 120/201 faster.
Separate-process p10 21 pairs: 36.768 ms (35.735-43.418) -> 35.941 ms
(35.444-37.604), move -0.827 ms, pair-delta -0.782, 16/21 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match. Native paired once (13 pairs, cut
is wasm-only so native code is unchanged): single total 21.7588 ->
22.2968 (+0.538, pair-delta +0.094, 6/13); multi total 6.9164 -> 6.7860
(-0.130, pair-delta -0.179, 8/13); load was noisy. PPM frame 59 and all
six corrupt proof PPMs match slice 15; all gates green.

## Part 2 slice 17 — remove box cone test on wasm (2026-12-17)

One structural cut kept: remove the per-lane cone test pass from the
wasm box fast lane loop. Every lane runs `localBoxTraceScalar` directly;
the slab test rejects misses and returns 0, so output is unchanged. The
row cone precompute stays in place for the native vector path.

Rejected on measurement: also skip per-frame row cone setup and lazy
rsqrt for wasm (in-process +0.469, 87/201; process p10 11 pairs +0.527,
3/11).

Paired wasm A/B (in-process alternating two-module pairs, 201 pairs,
512x384 frame 59): 41.300 ms (p10-p90 35.589-55.501) -> 40.449 ms
(34.942-51.429), move -0.851 ms, pair-delta -0.664, 144/201 faster.
Separate-process p10 21 pairs: 37.673 ms (36.297-41.334) -> 37.232 ms
(35.488-40.746), move -0.441 ms, pair-delta -0.511, 13/21 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match. Native paired once (13 pairs, cut
is wasm-only so native code path is unchanged): single total 19.8958 ->
19.5089 (-0.3869, pair-delta -0.1126, 8/13); multi total 5.9182 ->
5.8790 (-0.0392, pair-delta +0.2073, 5/13); load was noisy. PPM frame 59
and all six corrupt proof PPMs match slice 16; all gates green.

## Part 2 slice 18 — box trace early exit and axis order (2026-12-17)

Profile of the box arm (in-process 81 pairs, 512x384 frame 59, noisy
load): full frame 34.3 ms; skip box fast branch 7.35 ms, so box arm is
about 27.0 ms; skip box hit shading body while keeping trace and shadow
query saves 5.6 ms, so trace, winner update and box shadow query are
about 22 ms. Box shadow query plus soft shadow is roughly 1-2 ms. The
box slab trace is the largest part.

Kept: axis order x, z, y and early exit between axes in
`localBoxTraceScalar` when the interval is empty, fully before near or
fully beyond far. Same strict float operations per axis; output is
identical. Other variants rejected: early exit x, y, z -1.021 (78/81);
z, x, y -2.239 (77/81); y, z, x +0.135 (35/81); z, y, x +1.067 (3/81);
lane range in row screen box +0.728 (9/201).

Paired wasm A/B (in-process 201 pairs): 38.147 ms (p10-p90 34.655-43.017)
-> 34.023 ms (31.130-38.329), move -4.125 ms, pair-delta -3.845, 193/201
faster. Separate-process p10 21 pairs: 36.744 ms (34.078-38.251) ->
32.473 ms (31.144-34.324), move -4.271 ms, pair-delta -3.730, 20/21
faster. FNV `0AF8F6D5832CCADD` and rows 863 match. Native paired once
(13 pairs, cut is wasm-only; native uses the vector trace): single total
20.7330 -> 20.3978 (-0.3352, pair-delta -0.3784, 9/13); multi total
6.0622 -> 6.1824 (+0.1202, pair-delta +0.0735, 6/13); load was noisy.
PPM frame 59 and all six corrupt proof PPMs match slice 17; all gates
green.

## Part 2 slice 19 — drop bid array, skip row cull test (2026-12-17)

Two structural cuts kept. First, remove the `bid` lane array: the hit
distance `bt[lane] < 1e29` is the hit sentinel (bt starts at 1e30 and
every hit is <= FAR), so the token store, clear and reads are gone.
Second, on wasm skip the per-row `row_cull` screen-box test (the bucket
rows are a superset and the trace or kernel rejects misses; native keeps
the test and its bench counter). Output is identical.

Rejected: trace check simplifications (`nofar` -0.512 52/81, `gt` -0.170
66/81, `noxexit` +0.871, `nodup` +0.169, combined +0.543); precompute
row offsets +0.076; offsets plus ends -0.005; invert zero branch +0.082;
8-lane unroll +2.656; axis skip mask -0.176; `box_pending` sentinel
changed FNV; `row_tmin` lane skip alone -1.210 (92/101), process -0.427
(14/21), but combined with kept cut -0.033 (107/201), process -0.135
(12/21); clean wasm bench branches -0.004.

Paired wasm A/B final built (in-process 201 pairs, 512x384 frame 59):
34.911 ms (p10-p90 32.440-42.989) -> 34.137 ms (31.979-44.276), move
-0.774 ms, pair-delta -0.695, 132/201 faster. Separate-process p10:
21 pairs 33.494 ms (32.288-35.911) -> 32.986 ms (31.523-36.452), move
-0.508, pair-delta -1.135, 15/21 faster; 41 pairs 33.299 ms
(32.361-34.482) -> 32.901 ms (32.208-34.429), move -0.398, pair-delta
-0.081, 22/41 faster. Load was noisy; both process runs moved the median
down. FNV `0AF8F6D5832CCADD` and rows 863 match. Native paired once
(13 pairs, 60 frames): single total 20.5106 -> 20.0859 (-0.4247,
pair-delta -0.4799, 9/13); multi total 7.3621 -> 7.2458 (-0.1163,
pair-delta -0.0937, 8/13). PPM frame 59 and all six corrupt proof PPMs
match slice 18; all gates green.

## Part 2 slice 20 — sign-branch slab test in wasm box trace (2026-12-17)

Each axis of the scalar slab test now branches on the sign of the
projected axis direction. Positive direction updates the slab ordered
one way, negative the other, and the zero direction case is checked in
the last branch. This removes the separate zero test and min/max swaps
per axis while keeping the x, z, y order and early exits. Output is
bit-identical.

Rejected: compile out the unused wasm cone rsqrt setup `nocone` +0.239
pair-delta (35/101); drop the `lo > FAR` check `nofar` +1.337 (28/101);
`signed_nofar` similar to `signed` in-process (-5.652, 98/101) but nofar
alone regressed; lane glyph guard `frame_has_text` +0.653 (22/101); lane
dbg hoist -0.074 (52/101) neutral.

Paired wasm A/B final built (in-process 201 pairs, 512x384 frame 59):
31.670 ms (p10-p90 31.024-34.871) -> 25.834 ms (25.185-28.081), move
-5.836 ms, pair-delta -6.025, 200/201 faster. Separate-process p10:
21 pairs 32.657 ms (30.730-34.237) -> 27.627 ms (25.481-28.259), move
-5.029, pair-delta -5.765, 21/21 faster; 41 pairs 32.917 ms
(31.289-35.327) -> 26.092 ms (25.578-28.874), move -6.826, pair-delta
-6.095, 40/41 faster. FNV `0AF8F6D5832CCADD` and rows 863 match; state
hashes 90/90 + 9/9 pass. Native paired once (13 pairs, 60 frames):
single total 22.4173 -> 22.1568 (-0.2605, pair-delta -0.2342, 8/13);
multi total 6.4943 -> 6.5018 (+0.0075, pair-delta +0.0554, 5/13) —
neutral within load noise. PPM frame 59 and all six corrupt proof PPMs
match slice 19; all gates green.

## Part 2 slice 21 — lane shading and soft shadow cuts (2026-12-17)

Four exact reductions kept. Lazy albedo computes the row-colour albedo
only when the texture path does not overwrite it. The wasm soft shadow
interior path converts the 5 unique x and 5 unique y tap coordinates
once and reuses row offsets for the eight depth loads. The fast texture
blend for `sampleBilinearRepeatFastRGB` unrolls the three colour
channels and drops the redundant `@min(val, 255)` (the value is at most
255 by construction); generic and mesh sampling paths keep their old
blend. Shadow visibility returns and the wasm box shadow query use
`* 0.25` / `* 0.125` for the 0..8 lit counts instead of `/ 4.0` /
`/ 8.0` (exact power-of-two scaling).

Rejected: `preab` (in-process -2.037 but process 41 +0.222, 15/41);
`fardead` +0.644; `lanebounds` process 21 +0.819 (5/21); `rowcols`
process +0.207 (7/21); `scalar_rays` +2.123; `comp` +0.170; `nocone`
+0.239; `nofar` +1.337; `invdir` process +0.545 (5/21); `fastconst`
neutral; `texunroll` +0.327; `texuv` -0.225.

Paired wasm A/B final built (512x384 frame 59): separate-process p10
21 pairs 29.565 ms (p10-p90 27.007-32.774) -> 27.661 ms (26.665-30.247),
move -1.904 ms, pair-delta -0.934, 14/21 faster; 41 pairs 27.635 ms
(27.006-29.043) -> 27.102 ms (26.584-28.400), move -0.533 ms, pair-delta
-0.402, 27/41 faster. In-process 101 pairs under noisy load 36.411 ->
35.160 ms, pair-delta -0.222, 51/101. FNV `0AF8F6D5832CCADD` and rows
863 match; state hashes 90/90 + 9/9 pass. Native paired once (13 pairs,
60 frames): single total 21.7594 -> 21.7138 (-0.0456, pair-delta
+0.3547, 6/13); multi total 7.8108 -> 7.7777 (-0.0331, pair-delta
-0.2421, 7/13) — neutral within load noise. PPM frame 59 and all six
corrupt proof PPMs match slice 20; all gates green.

## Part 2 slice 22 — sky tone cache, fused tone byte, box tail (2026-12-17)

Three exact cuts kept. On wasm, `renderScanline` computes `scan_sky`
(three ACES+transfer bytes from `skyk`) once per row. A sky lane with
zero bloom, a bloom-free empty-sky group, and a whole-sky group reuse it
instead of running the tone map per pixel or per group. The scalar
`toneByte` fuses ACES and transfer (calls that used to be
`transferByte(aces(x))`). It drops the redundant second clamp (ACES
already yields [0, 1]) and the `max(x, 0)` guard, because shading, fog
and bloom inputs are nonnegative by construction; all other float ops
and their order are the same, and the native vector tone path is
unchanged. In `localBoxTraceScalar`, the y-axis early check already
guarantees `lo <= hi`, `hi > NEAR` and `lo <= FAR`, so the tail returns
`lo` if `lo > NEAR`, else `hi` if `hi <= FAR`, else `NEG_INF`, removing
the duplicate final test and select.

Rejected: blobfast (`blob_nglob == 0` specialization) +0.426
in-process; blobhot (body data from `blob_bodies[bi]`) process 21 pairs
+0.037 (10/21), blobhotB +0.205 (6/21); union check always +0.955;
rowshade +0.386; tex32 +0.045 neutral; texassume -0.014 neutral;
shadowdiag +0.194; unrollbox +3.470 (7/101); box axis orders xyz +0.945,
yxz +1.641, yzx +2.015, zxy -0.018 neutral, zyx +1.353; skytone alone
process +0.076 (10/21). Profile builds (output changed, not shipped):
box path ~19.3 ms, tone ~8.0 ms, shadow ~3.56 ms, texture ~2.09 ms,
blob ~1.52 ms.

Paired wasm A/B final built (512x384 frame 59): separate-process p10
21 pairs 27.036 ms (p10-p90 26.421-27.748) -> 26.013 ms (25.237-26.828),
move -1.024 ms, pair-delta -0.885, 19/21 faster; 41 pairs 26.660 ms
(26.300-27.498) -> 25.664 ms (24.999-26.457), move -0.997 ms, pair-delta
-0.982, 37/41 faster (90%). In-process 101 pairs 26.983 (26.589-28.770)
-> 25.310 (24.970-26.872), move -1.674 ms, pair-delta -1.604, 92/101.
FNV `0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9
pass. Native paired once (13 pairs, 60 frames): single total 23.6380 ->
23.6292 (-0.0088, pair-delta -0.0585, 8/13) neutral; multi 8.6401 ->
9.6217 (+0.9816, pair-delta +0.3157, 5/13) under high load (main native
tone path unchanged). PPM frame 59 and all six corrupt proof PPMs match
slice 21; all gates green.

## Part 2 slice 23 — tone cache, dead-row check, box-fast flag (2026-12-17)

Three exact cuts kept. On wasm, a 256-entry direct-mapped tone cache
(`ToneEnt` in linear memory) keys on the exact bit patterns of the
fogged/bloomed RGB floats and stores packed RGBA bytes (`out == 0` is
the sentinel; valid entries have alpha `0xFF`). A hit writes one aligned
u32 store; a miss runs `toneByte` and saves the entry. `toneByte` is a
pure function of the input floats, so an exact-bit hit returns the same
bytes and the table needs no reset. Hash:
`(rb ^ (rb >> 8) ^ (gb << 3) ^ (gb >> 13) ^ (bb << 7) ^ (bb >> 17)) & 255`.
The `row_dead[ri]` check in `renderGroup` is removed: every path of
`buildGroupBuckets` already excludes `row_dead` rows from both
`always_rows` and `bucket_rows`. `row_boxfast[ri]` is precomputed once
per row in the frame setup loop from `kind == 2`, the ident-rotor flag
and zero rotation; the group loop tests one bool instead of repeating
those checks per row-group visit.

Rejected: one-entry previous-pixel tone cache -1.137 (76/101); dm64
-0.661 (82/101); dm256 simple hash -1.532 (75/101); dm1024 -1.547
(68/101); shared tone helper for empty-sky bloom plus packed sky stores
+0.597 vs kept set (34/101); no new soft shadow cut held.

Paired wasm A/B final built (512x384 frame 59): separate-process p10
21 pairs 26.240 ms (p10-p90 25.175-26.956) -> 24.293 ms (24.070-24.658),
move -1.947 ms, pair-delta -2.009, 20/21 faster; 41 pairs 26.245 ms
(25.274-27.632) -> 24.520 ms (24.017-25.144), move -1.726 ms, pair-delta
-1.780, 41/41 faster. In-process 101 pairs 27.375 (26.563-35.816) ->
25.555 (24.719-35.880), move -1.819 ms, pair-delta -1.817, 82/101.
FNV `0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9
pass. Native paired once (13 pairs, 60 frames): single total 24.2876 ->
23.6984 (-0.5892, pair-delta -0.8979, 10/13; kernel dmed -0.4325,
10/13; shade dmed -0.3749, 10/13); multi 9.5631 -> 10.1003 (+0.5372,
pair-delta +0.8437, 4/13) in load noise (shadow rose with no shadow
source change), recheck quiet. PPM frame 59 and all six corrupt proof
PPMs match slice 22; all gates green.

## Part 2 slice 24 — interval tone reuse, shadow/setup cleanup, box lane update (2026-12-17)

Four exact cuts kept. The wasm tone path replaces the slice 23 exact-bit
table with an interval cache: once per process `initToneBounds` finds
the exact f32 bit boundary of each tone byte in `[0, 1000)` by binary
search on monotone `toneByte`, into `tone_lo`/`tone_hi`. The last output
pixel keeps the three input bit intervals and packed RGBA bytes; a pixel
whose fogged/bloomed RGB inputs lie in those intervals reuses the packed
bytes with one u32 store, otherwise `toneByte` runs and the intervals
update. Inputs outside `[0, 1000)`, negative or NaN bypass the cache.
`shadowUpdateOffsets` stores `sh_diag = 0.7071 * (sh_rt * 0.62)` once per
frame for the wasm soft shadow query; the redundant `sh_ready` test is
removed from `shadowVisS3` (caller is guarded by `shadow_on`). `sunDir`
returns its fixed cache without the always-true ready branch and
`alb_tab` is a comptime table. The wasm box lane loop drops `any_hit`
and uses one `t0 > 0.0 and take_winner and t0 < bt[lane]` condition.

Rejected: texcache +3.05 in-process; blobcell +0.234; rowrel +0.620;
boxlane +0.111; tonec3 +0.035; wasmclean weak/combo +1.80; tone cache
512 process +0.112 (18/41); toneint +0.884; tclocal +0.617; box unroll
2/4 +1.19/+1.82; boxcone +2.29; axis orders zyx process +1.85 (1/21),
xyz +2.04, yzx +3.39; boxreject +1.29; boxbl +0.224; boxsphere +0.351;
blob grid N 256/128/64/32 neutral/worse; blobbit +1.82; blk8/4/16 worse;
blobhead neutral; blobfn +0.89; tex32 process +0.393 (8/21); texblend
neutral; ssbound weak. Profiles: box rows -17.1 ms, trace+winner alone
-9.8 ms above no-box, shadeHit -2.5 ms, texture -1.8 ms, soft shadow
-1.64 ms, blob -1.58 ms, setup -0.34 ms.

Paired wasm A/B final built (512x384 frame 59): separate-process p10 41
pairs run A 24.385 ms (p10-p90 23.971-25.052) -> 24.063 ms
(23.613-25.815), move -0.321 ms, pair-delta -0.294, 29/41 faster; run B
24.262 ms (23.976-25.061) -> 23.881 ms (23.532-24.632), move -0.381 ms,
pair-delta -0.384, 32/41 faster. In-process 101 pairs 25.170
(24.320-38.204) -> 25.198 (23.755-32.847), pair-delta -0.489, 62/101.
FNV `0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9
pass. Native paired once (13 pairs, 60 frames): single total 22.6876 ->
21.5244 (-1.1632, pair-delta -1.4612, 8/13; kernel dmed -0.4809, 10/13;
shade dmed -0.5375, 7/13); multi 8.1657 -> 8.5463 (+0.3806, pair-delta
+0.4357, 5/13) under load noise. PPM frames 0/30/59 and all six corrupt
proof PPMs match slice 23; all gates green.

## Part 2 slice 25 — box slab and wasm min/max cuts (2026-12-17)

Exact cuts in the wasm box trace and hot clamps. The first scalar slab
axis assigns `lo` and `hi` directly from its two roots instead of
clamping `-inf`/`+inf`, and its `lo <= hi` test is dropped because
rounded bounds keep that axis ordered. The trace takes the lane's
current `bt[lane]` as a limit and returns after any axis when
`lo >= limit`, since every possible final hit would be at or beyond the
current winner. The remaining scalar slab updates use ordered compare
branches on wasm instead of strict `@max`/`@min`; the native vector
trace keeps `@max`/`@min`. `wmax`/`wmin` helpers use ordered compares on
wasm and keep `@max`/`@min` on native for `ndl`, `ndv`, `ndh`, rim,
ground-texture LOD, soft visibility min, fog clamp and the `toneByte`
upper clamp.

Rejected: boxpre +1.206 in-process; boxpre_o process +0.156 (10/21)
after -0.863 in-process; boxcull +0.006 (20/41); boxorder +0.014
(19/41); boxstore +0.117 (18/41); boxlate +2.075 (12/101); wasmcone
neutral/worse; shadowlocal +0.227 (14/41); blobaxis +0.259; blobdirect
+0.718; blobsh +1.687; blobunion process +0.378 (2/21) after -0.308
in-process; blobhead16 +0.236 and 524 KiB larger; blobhead16z +0.067
(43/101); texrow inconsistent (-0.277 then +0.845); texlod2 process
+0.078 (9/21); texbytes +0.229 (21/101); texlevel +0.323 (29/101).

Paired wasm A/B final built (512x384 frame 59): separate-process p10 41
pairs 24.281 ms (p10-p90 23.178-27.778) -> 15.653 ms (15.232-17.202),
move -8.628 ms, pair-delta -8.380, 41/41 faster; 21 pairs 23.500 ms
(23.272-24.242) -> 15.342 ms (15.214-15.837), pair-delta -8.164, 21/21
faster. In-process 101 pairs 31.679 ms (24.249-46.870) -> 18.990 ms
(15.848-30.316), pair-delta -10.983, 95/101. FNV
`0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9 pass.
Native paired recheck (13 pairs, 60 frames): single total 20.6061 ->
20.7599 (pair-delta +0.2965, 6/13) neutral; multi 7.2515 -> 7.2341
(pair-delta -0.2717, 8/13 faster; shade -0.1735, 9/13). PPM frames
0/30/59 and all six corrupt proof PPMs match slice 24; all gates green.

## Part 2 slice 26 — shadow row cache, near rows, setup cuts (2026-12-17)

Per-frame shadow cache and wasm near-to-far rows. `fillShadowCache`
stores each row's radius, light-space `u`/`v`/depth and inside-90 flag
once; `buildShadowMap`, `prepareShadowsPar` and native `shadowPoolJob`
share it. The double `rowRadius` call in receiver checks, the redundant
shadow kernel sqrt, duplicate build-loop clamp math, and repeated
`fy`/`fy2`, `dv`/`dv2`, row-index and kernel `kwu`/`kwv` work are gone.
Setup caches row normals, uses `wmax`/`wmin` and `rsqrtFast`, and
hoists bloom `xf`/`yf` casts. On wasm, `buildRowOrder` shell-sorts
active rows by row-center camera distance squared; bucket build and
fallback walk `row_order`, merge compares `row_rank`, and both wasm
winner loops add a row-id tie check so exact depth ties keep the lowest
row id. Native keeps identity row order.

Rejected: cone-alive skip +0.967; lane screen-box filter +0.230;
slab away reject noisy; y-axis-first + away +0.693; linear texture
blend +0.031; unroll boxfast 8 +0.653; row origin precompute +0.011;
incremental scalar process +0.204 (4/21); row bounding-sphere tmin
process +0.143 (8/21); ternary slab min/max process +0.193 (6/21);
miss sentinel process +0.210 (4/21); shadow query local hoist process
+0.141 (5/21); two-u64 shadow taps neutral; coverage mask process
+0.068 (8/21); branchless shadow sum u1 wrap FNV mismatch, fixed cast
neutral; surface-distance sort key process -0.301 (17/21) less gain;
any_box skip, comptime-out bench flags, active-only row sort, texture
address shift and group s3 flag hoist all neutral. Profiling: forcing
tone cache miss costs +0.910 in-process with identical FNV.

Paired wasm A/B final built (512x384 frame 59): separate-process p10 41
pairs 15.287 ms (p10-p90 14.949-15.824) -> 14.782 ms (14.273-15.076),
move -0.505 ms, pair-delta -0.678, 41/41 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9 pass.
Native paired recheck (13 pairs, 60 frames): single total 22.9776 ->
22.6343 (pair-delta -0.1908, 7/13); multi 7.5173 -> 7.7536 (pair-delta
+0.2042, 5/13), both neutral. PPM frames 0/30/59 and all six corrupt
proof PPMs match slice 25; all gates green.

## Part 2 slice 27 — mip-7 texture, blob fast path, shading flags (2026-12-17)

Exact cuts in texture sampling, shading and the ground blob. The fast
bilinear repeat sampler returns the single word's RGB directly when the
mip level is 7 (1x1, all four texels identical), skipping coordinate
math, four loads and the integer blend while producing the same bytes.
`sun_dir_cache` is const, `shadeHit` receives the group-local shadow
flag, the ground blob has a fast path for no global bodies, and the
conservative ellipse/footprint margin tightens from 1.001 to 1.0001
(still safe with f32 rounding).

Tone-cache trials stayed neutral: per-channel intervals process pair-delta
+0.053 (9/21); combined fast plus per-channel +0.072 (8/21); local state
hoist +0.103 in-process; two-entry RGB cache +0.056 (10/21). Other
rejected: forward-depth sort +0.273; general winner hoist +1.671;
corrupt flag param +0.120; trace check reorder neutral; limit-mode trace
split +0.097 vs cB; packed blob node +0.048; row tmin skip -0.022;
compact shadow caster list +0.103; row k0/1/2 hoist -0.117; box-surface
sort key -0.096. Profiling with fixed tone cost: shadeHit 2.68 ms (blob
1.14), soft shadow 1.49 ms, box post-shadow 0.27 ms, texture about zero.

Paired wasm A/B final built (512x384 frame 59): separate-process p10 41
pairs 14.443 ms (p10-p90 14.101-15.224) -> 14.269 ms (13.889-15.127),
move -0.173 ms, pair-delta -0.228, 30/41 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9 pass.
Native paired recheck (13 pairs, 60 frames, quiet load 0.38): single
total 20.0521 -> 19.5953 (move -0.4568, pair-delta -0.3353, 11/13
faster); multi 7.9414 -> 7.1402 (move -0.8012, pair-delta -0.7853,
11/13 faster); an earlier loaded run was neutral in spread. PPM frames
0/30/59 and all six corrupt proof PPMs match slice 26; all gates green.

## Part 2 slice 28 — soft-shadow early-out, group counters, blob node advance (2026-12-17)

Three exact cuts. `shadowVisS3` returns 1.0 when the whole 8-tap
footprint falls beyond one side of the soft-shadow map: all taps would
clamp-out and count lit, so the query skips the depth dot, diagonal
offsets, tap conversions and loads. `renderGroup` accumulates hit,
texture sample, tile mask and S3 sabotage flags in group locals and
flushes them to `ctx` once per 8-pixel group. The ground blob fast walk
advances its node before the tests and drops duplicate next stores.

Rejected box/shading trials: branchless slab sign select +0.450;
y-axis-first orders +0.456 and +0.728; z-first neutral; first-axis
entry split +0.177; deferred normals neutral; take-winner hoist
neutral; post-shadow u/v check neutral; boundary tap reuse +0.043 and
lazy load +0.186; u-before-v check neutral; min-depth front return
neutral; hit locals hoist neutral; flag hoists neutral; sunDir literals
neutral; blob cached fast flag +0.109; abs hoist neutral.

Paired wasm A/B final built (512x384 frame 59): separate-process p10 41
pairs 14.455 ms (p10-p90 14.326-14.881) -> 14.216 ms (14.059-14.455),
move -0.239 ms, pair-delta -0.246, 36/41 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9 pass.
Native paired recheck (13 pairs, 60 frames, quiet start load 0.36-0.41):
single 21.1800 -> 20.4199 (move -0.7601, pair-delta +0.0920, 6/13,
neutral in spread); multi 7.0934 -> 6.9044 (move -0.1890, pair-delta
-0.2411, 9/13; shade -0.2292, 11/13). An earlier loaded run was neutral
(6/13 each). PPM frames 0/30/59 and all six corrupt proof PPMs match
slice 27; all gates green.

## Part 2 slice 29 — projected box hull row buckets (2026-12-17)

The exact box screen box in `buildRowScreen` already projects all clipped
box corners and edge crossings to get the u/v min/max. On wasm, box-fast
rows now collect those projected points, map them to pixel coordinates,
build the convex hull with a monotone chain (at most 16 vertices, pool of
128 hulls per frame, one index per row) and keep the hull vertices.
`buildGroupBuckets` walks each live hull row's pixel rows and intersects
the row box's AABB group range with the hull's horizontal span on that
row (y slab padded 4 px, x groups expanded by 4 px), filling only those
groups. Groups the projected box misses never carry the row in their
bucket, so `renderGroup` does no hull or row work for them. The hull is
a superset of the projected box and the padding is far above f32
rounding, so output is identical.

Rejected: `lr1` per-row lane-range trim (FNV same, process 21 move +0.179,
pair-delta +0.243, 3/21; native count saved only 0.76% of lanes because
box fast calls are dominated by full-width slabs); `hull1` per-group
convex hull halfplane test (skipped 41.6% of box-fast row-group calls,
343,215 of 825,330 over 15 frames, but 4.76 edge checks per call; process
21 move +0.139, pair-delta +0.065, 8/21). Moving the hull into per-row
bucket spans removed the per-group test.

Paired wasm A/B final built (512x384 frame 59): separate-process p10 41
pairs 14.348 ms (p10-p90 14.143-14.677) -> 13.781 ms (13.632-14.531),
move -0.567 ms, pair-delta -0.572, 37/41 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9 pass.
Native paired recheck (13 pairs, 60 frames, load 0.35 at start rising to
1.38): single 21.2194 -> 21.5328 (move +0.3134, pair-delta -0.3966,
8/13, neutral in spread); multi 7.5240 -> 7.4118 (move -0.1122,
pair-delta -0.0882, 7/13, neutral). PPM frames 0/30/59 and all six
corrupt proof PPMs match slice 28; all gates green.

## Part 2 slice 30 — box top-face fast trace (2026-12-17)

Box-fast identity-rotor rows now look at frame setup for an axis where
the eye is above the box top face by more than 0.6 world units (above
the 0.5 near plane) and lies inside both other slabs. The row stores
that axis and its normalized eye coordinates. The wasm box lane loop
then computes the top-face entry on that axis with one division, using
the same strict multiply/reciprocal order as the vertical slab block,
the same FAR and limit checks, and tests the hit point against the
other two slabs. A point inside by 0.001 returns the top entry; one
outside by 0.001 returns miss; the thin boundary band falls back to the
full scalar slab trace so rounding at the edges stays exact. In Turbo
Rush this covers the three large road slabs, about 74% of box-fast row
calls, with 0.27% fallback lanes.

Rejected trials: hull padding 4->2 px and 4->1 px (pair-delta +0.015
and +0.017, 10/21 each); caching count-pass hull spans in `bucket_rows`
scratch (-0.037, 13/21, move +0.157); far-plane hull clipping (+0.082,
7/21); removing the dead wasm cone rsqrt block (+0.003, 10/21). A
per-lane hull mask was not built because hull-span buckets keep 98.06%
of lanes (3,782,160 of 3,856,920 over 15 frames). The first top-face
attempt assumed world Y is up (Turbo Rush uses Z up) and matched 0 rows.

Paired wasm A/B final built (512x384 frame 59): separate-process p10 41
pairs 13.299 ms (p10-p90 13.006-14.828) -> 13.047 ms (12.755-15.791),
move -0.252 ms, pair-delta -0.257, 29/41 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9 pass.
Native paired recheck (13 pairs, 60 frames, load 0.44 rising to 1.24):
native lane path unchanged; single 23.8124 -> 22.6748 (pair-delta
-0.7557, 9/13, noisy inside spread); multi 7.4485 -> 7.5649 (pair-delta
-0.0081, 7/13, neutral). PPM frames 0/30/59 and all six corrupt proof
PPMs match slice 29; all gates green.

## Part 2 slice 31 — box top-side fast trace (2026-12-17)

Box-fast identity-rotor rows not covered by the top-face path now check
for an eye outside the vertical Z face (above or below, clearance > 0.6)
with one of X/Y inside its slab and the other outside. Row setup stores
the transformed vertical and side face parameters and the inside axis.
`localBoxTraceTopSide` computes the vertical face entry with one division
using the same strict multiply/reciprocal order, FAR and limit checks,
and tests the hit point against the other two slabs. Inside by 0.001
returns that entry; if the point is before the side face, a second
division computes the side entry and checks the vertical and inside
slabs; outside by 0.001 returns miss; the boundary band falls back to
`localBoxTraceScalar`. In Turbo Rush this covers the 4 remaining
box-fast rows (player car row 851, row 318, two side rails), 124,065
calls over 15 wasm frames (8,271 a frame), all non-top box-fast calls.

Rejected: deferring the side-direction check to the side branch
(`topside2a`) measured pair-delta +0.191 against topside1 (7/21). No
shade-path cut was kept.

Paired wasm A/B final built (512x384 frame 59): separate-process p10 41
pairs 13.096 ms (p10-p90 12.890-14.097) -> 12.994 ms (12.720-14.146),
move -0.102 ms, pair-delta -0.080, 29/41 faster. FNV
`0AF8F6D5832CCADD` and rows 863 match; state hashes 90/90 + 9/9 pass.
Native paired recheck (13 pairs, 60 frames, load 0.44 rising to 1.20):
native lane path unchanged; single 21.4324 -> 21.4659 (pair-delta
+1.1447, 3/13, noisy inside spread); multi 6.8206 -> 7.0189 (pair-delta
+0.2110, 5/13, noisy inside spread); neutral. PPM frames 0/30/59 and
all six corrupt proof PPMs match slice 30; all gates green.

## Run report — 2026-12-17

The final Sanad part 2 run report is `docs/PERF_RUN_2026-12-17.md`.
It records run start/end, all 31 slice commits, measured wasm and native
numbers, rejected experiments, final wasm sha256/FNV/rows, output proof
and final gate results on final code head `da1d739`.

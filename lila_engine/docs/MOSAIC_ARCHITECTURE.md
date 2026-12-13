# MOSAIC — Architecture Reference

**The analytic pass of the Mosaic graphics layer** (born QUILL, the
QUadric Intersect Lightweight Layer, v70–71; renamed and upgraded v72).
This document is the architecture reference: data model, frame pipeline,
math core, determinism contract, memory ledger, public API, gates, and
measured state. The method's *why* and the family-comparison narrative
live in `docs/MOSAIC.md`; this file is the *how*, pinned to the source
(`runtime/src/mosaic.zig`, 2630 lines).

Companion artifacts:

| file | role |
|---|---|
| `runtime/src/mosaic.zig` | the module (table, prep, plan, per-kind binning, scalar + 8-lane render, packed rows) |
| `runtime/src/test_mosaic_analytic.zig` | the gate suite — 25 tests, G1–G13 + in-module edges, every build |
| `runtime/src/bench_mosaic_analytic.zig` | the perf/memory ledger bench (hero/corridor/dense, order/bound/scalar/unbinned A/B, PPM probe) |
| `runtime/src/bench_mosaic_abi.zig` | **v76: the bridge bench** — the ABI oracle's cost (full bridge frame + the K1/K2/K3 kernel arms: bridge loop vs packed scalar vs 8-lane vec, same plane, same lists) |
| `runtime/src/bench_mosaic_vs.zig` | MOSAIC vs the field — SDF march, DDA voxels, MESH raster, SPLAT arms, measured |
| `runtime/src/lila_mosaic.zig` | **v74: the host-ABI bridge plane** — the resident/prep/plan statics + the impl fns behind lila.h's ABI 8 surface (C + wasm skins) |
| `runtime/src/test_mosaic_abi.zig` | **v74: the bridge gate** — A1-A9: build/frame/bins/oracle/probe byte-parity vs direct module calls, the error contract, the hash-blind red line, the cart-load wipe |
| `hosting/examples/c_host/mosaic_host.c` | **v74: the C host proof** — the whole feed from plain C (layout static-asserts, CSR walk, oracle determinism, probes, the red line) |

---

## 1. Position in the engine

- MOSAIC occupies the **AWF slot**: a standalone engine module with its own
  differential oracle, bench, and doc. AWF's corridor-frontier *march*
  (trace + snap walk + 12-iteration bisection per hit, per-tile
  frontier/chunk arena) is deleted; MOSAIC *solves* — every primitive is a
  closed form, and the per-primitive cost is one fixed expression tree.
- **MOSAIC doctrine unchanged**: the engine does not render pixels for the
  user; it produces draw data, and the GPU host renders. MOSAIC's full-frame
  pixel solve exists in the *harness* (bench + gates) to measure and pin
  the layer. Since **v74 the production HOST-ABI feed exists**: the C ABI
  bridge (runtime/src/lila_mosaic.zig behind lila.h's ABI 8 surface —
  build/frame/bins + the row pointers + render_tile/trace/normal) serves
  the table, the per-frame constants and the near-to-far walk lists to GPU
  hosts (wasm twins included), and test_mosaic_abi pins every served byte
  against direct module use. The VM-opcode half (game code authoring
  prims) is future work; the host-authored plane follows the texmap
  precedent (host-installed render content, outside c.mem, never hashed).
- The WGSL shader path (`compiler/src/opt/wgsl.rs` +
  `compiler/src/forge/wgslpgo.rs`) is independent and untouched.
- Content cap: `MOSAIC_MAX_PRIMS = 2048` (the lilac-rule scale). Tile edge:
  `MOSAIC_TILE = 32` px.

## 2. The method (one idea per family, by design)

| family | what MOSAIC takes |
|---|---|
| algebraic surfaces / quadrics | the solid half — ray-vs-kind is a **quadratic in t**, closed-form roots, analytic-gradient normals. Kinds: ELLIPSOID, CYLINDER (elliptical, capped), CONE (elliptical frustum), PARABOLOID (capped), HYPERBOLOID-1 (capped), BOX (oriented — the degenerate quadric, 3 slabs), CAPSULE (v72 — the convex-union law, §5.3) |
| vector graphics / conics | the **DISC** — a flat ellipse: plane solve + 2D conic inside test (~10 flops); resolution-independent coverage |
| gaussian splatting | the **GLOW** — a compact C1 polynomial kernel at the ray's closest approach; additive, commutative, **sort-free**, transcendental-free |
| occupancy / indicator fields | the composition rule in miniature — a solid IS a t-interval of the ray (quadric inside-set ∩ slab interval, up to TWO branches); the pixel keeps the min entry (z-buffer semantics) |
| rasterizer structure | 32×32-tile binning, counting-sort CSR lists in the frame's FRONT-TO-BACK DRAW ORDER (v72), per-kind conservative bounds incl. the projected-corner hull for boxes (v72), zero module statics |
| SDF/UDF concepts | analytic normals (no 4-tap gradient), bounding-sphere rejects — with **no march anywhere** |

## 3. Data model

### 3.1 Author side: `PrimSpec` → `buildTable`

`PrimSpec` is the author input (center, kind, orientation quaternion, kind
params `a/b/c/r1`, slab `z0/z1`, `token`, `rgba`). `buildTable` validates,
normalizes the quaternion, and **computes the bounding radius `rb` itself**
— a wrong bound would be a silent culling bug, so the caller has no say in
it. Per-kind `rb`:

- ellipsoid: `max(a,b,c)` — the v71.1 tight bound (the support of an
  ellipsoid is its longest semi-axis; v70's `sqrt(a²+b²+c²)` was 73% too
  fat for spheres),
- cylinder/cone/paraboloid/hyperboloid/disc: extent at the worse end,
- box: `sqrt(a²+b²+c²)` (exact for a box),
- capsule (v72): `max(|z0|, |z1|) + a` — the far end sphere's far pole
  (the capsule is the segment dilated by the ball; the tight sphere),
- glow: the support radius (the kernel is compact).

### 3.2 Resident table: SoA hot/cold split

```
HotRow  (16 B)  cx, cy, cz, rb          — everything the reject + binning read
ColdRow (48 B)  quat (4)                — orientation, local→world
                k0..k3 (4)              — the kind's formula coefficients
                z0, z1 (2)              — the slab
                kind (1), flags (1), token (2), rgba (4)
```

The v68-measured doctrine: the reject path streams 16 B rows; the cold row
is touched once per solve and is exactly one 64 B cache line. **Nothing
derived is resident** — no matrices, no bounds, no scratch.

`k[]` semantics per kind (local frame, +z = the kind's axis):

| kind | k0, k1 | k2, k3 | z-slab |
|---|---|---|---|
| ellipsoid | 1/a², 1/b² | 1/c² | — (self-bounded) |
| cylinder | 1/a², 1/b² | — | [z0, z1] |
| cone | 1/a², 1/b² | m, b0 (r(z) = m·z + b0, in semi-axis units) | [z0, z1] |
| paraboloid | 1/a², 1/b² (z = k0x² + k1y²) | — | [z0, z1], z1 > 0 |
| hyperboloid | 1/a², 1/b² | 1/c² ((x/a)²+(y/b)²−(z/c)²=1) | [z0, z1] |
| box | 1/hx, 1/hy | 1/hz (reciprocal half extents — unit-cube trick) | — (3 slabs) |
| disc | 1/a², 1/b² | — | plane z = z0 |
| glow | 1/σ², 1/R² | — | — |
| capsule (v72) | 1/r² (a = b = r, enforced) | — | the segment [z0, z1] (z0 == z1 degenerates to a sphere — legal) |

### 3.3 Per-frame transient: `Prep` (76 B/prim, ONE buffer — @sizeOf-pinned; the earlier 68 B ledger line was stale)

`prepFrame(tab, cam_pos, out)` fills, per prim per frame:

- world frame: `oc = c − cam`, `oc²`, `rb²` (the reject's compare),
- `t_base = |oc| − rb` — the v71 front-to-back skip lower bound (glow rows
  carry the never-skip sentinel −1e30; emission is additive),
- `ident` — 1 when the packed rotation rows are EXACTLY the identity
  (float-equality data property; the identity fast path skips the 9-flop
  dir rotation in the loop),
- local frame: the camera position in prim-local coords (`lx, ly, lz`),
- `R⁻¹` rows (world→local), derived from the packed quaternion — R and Rᵀ
  in one storage (rows of R⁻¹ are columns of R; normals rotate back with
  the same nine floats).

### 3.4 Transport form: `HotRowPacked` (8 B/prim)

q7.8 fixed point: centers round-to-nearest (±128 m at 3.9 mm resolution),
`rb` rounds **UP** (the decoded sphere still contains the solid). Decode is
exact (i16→f32 is exact, ×2⁻⁸ is a power of two) and bit-identical on every
platform. `packHotRows`/`unpackHotRows`, gated by G9 (round-trip +
render parity + loud out-of-range).

## 4. Frame pipeline

```
PrimSpec[] --buildTable--> SoA { HotRow[] | ColdRow[] }        (load-time, immutable)
        |
        |  per frame
        v
prepFrame(cam_pos) --> Prep[]                                  (76 B/prim, one buffer)
        |
planFrame --> DrawPlan { order[] (t_base bucket, id-stable),
        |               ranges[] (ONE binPrim per prim, cached) }   (22 B/prim, one pass)
        v
buildBinsPlanned: count from ranges -> prefix -> fill in DRAW ORDER
        v
Bins (CSR: counts u16/tile, offsets u32, flat u16 id list)     (content-sized)
        |
renderTile / renderTileVec, per tile, over the tile's near-to-far list
        v
Hit[] (t, id, zq, normal, glow RGBA)                           (the harness output contract)
```

### 4.1 Binning — per-kind conservative bounds (v72)

`binPrim` dispatches per kind:

- **BOX → the projected-corner hull**: the exact screen AABB of the 8
  projected corners. The perspective image of a convex polytope whose
  vertices are all in front IS the hull of the projected vertices (the
  gnomonic map takes convex combinations to convex combinations,
  renormalized by depth: μᵢ = λᵢzᵢ/Σλⱼzⱼ). ZERO transcendentals
  (+−×÷ only — correctly rounded, bit-identical everywhere); the 0.1%
  slack only covers the ½-ulp rounding of the 8 divisions. A straddling
  box (any corner at z ≤ 0) falls back to the sphere bound; a box
  entirely behind the near plane bins to null. The end-on corridor pin
  measures the hull **36× tighter** than the sphere (4 vs 144 tiles);
  the random-oblong battery ≥ 20%.
- **CAPSULE → the dual-tangent union**: the per-axis UNION of its two end
  spheres' exact tangent ranges (sound: the capsule IS the convex hull of
  its two cap balls, and hull(images) ⊆ AABB of the union). Unbounded if
  either ball is; whole-screen if the camera is inside either ball.
- **everything else → the v71 exact tangent cone** of the bounding
  sphere, per axis (`binPrimSphere`, also public as the A/B baseline
  arm), via the **cross-section tangent trick**: the sphere's image
  u-extreme is the image point whose tangent line is parallel to v; that
  line spans a tangent plane through the origin containing the y-axis,
  and such a plane is tangent to the sphere **iff** its x-z trace is
  tangent to the sphere's x-z cross-section circle. So the u-range is
  exactly `atan2(cx, cz) ± asin(rb / dist_xz)` (same for v, y-z
  section). `dist_xz ≤ rb` (or a tangent past vertical) means that axis
  is unbounded — a sphere above the camera genuinely spans the horizon.
  Camera inside the sphere covers the whole screen.
- **the behind-cull (all kinds)**: a prim whose whole body sits at
  z < S_NEAR cannot be hit by the pinhole rays (their t IS their z), so
  it bins to null — v71 binned fully-behind spheres across the WHOLE
  screen (the tangent math has no sign check) and the per-pixel reject
  threw the entries away afterwards.

The only **transcendentals in the module** live in the cone bounds (once
or twice per prim per frame). They are NOT correctly rounded across
platforms, so the finite sides carry a **0.1% sign-independent slack**
— `lo − |lo|·ε − abs`, `hi + |hi|·ε + abs` — which makes the integer
tile output immune to asin/atan2/tan ulp noise (platform-deterministic
binning). One slack policy, module-wide (the hull path inherits it for
its ½-ulp division rounding).

The slack law has two razors in its history: v70 multiplied the LOWER
bounds by 1.001 (shrinks the interval whenever the bound is positive);
the first repair divided (shrinks it whenever the bound is negative).
Each razor fired as ONE pixel in 230,400 / 2.07 M losing a ~1e-6 glow
term — found by the vs-bench's splat arm, autopsied to the missing
contributor, reduced to geometry, and pinned forever by G10, which
constructs tile-boundary image-edge razors **analytically** (f64
conic-extreme oracle, both signs, both axes).

v70's first cut was a symmetric polar-cone bound — airtight but loose
(hero 57 prims/tile, dense 1792; 91% of the frame in sphere-rejects).
The exact asymmetric bound dropped hero lists to ~12/px and dense to
~707 at the same flop budget; the v72 per-kind bounds take the corridor
to 12.4 visited/px (from 69.3 under the sphere bound).

### 4.2 The draw plan (v72) + bins (CSR, zero statics)

`planFrame(alloc, tab, prep, cam)` produces, in ONE pass:

- `order: u16[]` — the front-to-back **draw order**: a stable 256-entry
  counting sort by `tBucket(t_base)` (0.25 m buckets over [−8, +56) m,
  near-first, id-stable within a bucket). The bucket is `floor()` of a
  strict-float value — bit-identical everywhere; the sort is integer —
  the order is deterministic by construction. Glow rows carry
  t_base = −1e30 → bucket 0 → the emission still sums in PURE id order
  (the v71 glow sums, byte-identical — pinned by the vs-bench's splat
  arm and G11).
- `ranges: ?TileRange[]` — the per-prim tile range, computed ONCE per
  frame (v71 ran binPrim twice: count pass + fill pass).

`Bins { counts u16[ntx·nty] (doubles as the fill cursor), offsets
u32[+1], flat u16[] }`: the count and fill walks are pure integer over
the cached ranges; the fill walks `order`, so every tile list is
near-to-far — the v71 skip's whole payoff (the early-Z idea applied to
the walk order). The admission cap `MOSAIC_MAX_LIST = MOSAIC_MAX_PRIMS`
drops the LATEST entries in draw order on overflow — the FARTHEST
prims, exactly the set the skip would have discarded.
`buildBinsPlanned(plan, cam, bins)` (host-sized `flat`, `OutOfMarks`
loud) and `buildBinsAlloc(alloc, tab, prep, cam)` (sizes `flat` to the
measured mark count exactly) are the two entry points.

### 4.3 The pixel loop (`renderTile`, and `renderTileVec` 8-lane)

Per pixel: pinhole ray `d = (u, v, 1)` (the ray parameter IS view depth;
`S_NEAR` 0.5 m, `S_FAR` 50.0 m, z quantized at 0.25 mm:
`zq = floor(t / 2.5e-4)`). Over the tile's near-to-far list:

1. **front-to-back skip** (v71): skip when
   `t_base · (1/|d|) > best_t · 1.001 + 1e-4` — the prim's whole t-interval
   is provably beyond the current winner (the bound chain accrues <5 ulp,
   the slack covers it ~3000×; pinned byte-invisible by G8). Glow carries
   the sentinel and never skips.
2. **world-frame bounding-sphere reject** (exact vs the pack-computed rb):
   `dmin² = oc² − (oc·d)²/|d|² > rb²` → miss.
3. **glow** (world frame, never rotated): closest approach on the
   [S_NEAR, S_FAR] segment (clamped when the parameter falls outside);
   kernel `a = max(0, 1 − dd/R²)²` — a C1 compact polynomial, no
   transcendental; accumulate `a·rgba` in id order (all glows are bucket
   0 — the sort-free doctrine, byte-identical to v71).
4. **solid solve**: rotate `d` into local (skipped verbatim when
   `ident`), then `tracePrim` — ONE code path per kind, `@setFloatMode(.strict)`.
   Winner = strict-min `t`, first-listed wins ties.
5. **winner shading**: `shadeNormal` re-executes the SAME trace (identical
   `t` by IEEE — no dual implementation to drift), then the kind's
   analytic gradient at the hit, rotated to world, normalized once.

## 5. The math core

### 5.1 The stable quadratic (`solveQuad`)

Solve `A t² + 2h t + C = 0` with the Kahan pairing:
`q = −(h + copysign(√disc, h))`; roots `q/A` and `C/q`. The large root adds
same-sign terms (no cancellation); the small root arrives via the product
relation — near-tangent rays keep full precision (the unit test pins the
1e-4 : 1e4 cancellation case). Edge paths, all explicit and NaN-free:
`A == 0` → linear `t = −C/(2h)`; `q == 0` → double root at 0 (origin
exactly on the surface; the near plane rejects it downstream). Roots
returned sorted.

### 5.2 The inside-set law (`quadInside` + `solidPick`)

Found by the G1 differential on a tapering cone with a near-axial ray
(A < 0 is real and common — the quadratic's two roots are where the line
crosses the DOUBLE surface's two nappes):

```
A > 0, roots : inside BETWEEN the roots          (the sphere case)
A < 0, roots : inside OUTSIDE them — TWO disjoint branches
A < 0, d < 0 : inside EVERYWHERE (vertex value −d/A < 0)
               e.g. looking down a cylinder: the CAP is the surface
A > 0, d < 0 : never inside
A == 0       : one half-line (h ≠ 0) / everywhere iff C < 0 (h == 0)
```

Each branch clips to the z-slab (`zSlab`, one reciprocal for both planes,
cap identities carried through `dz < 0`); `solidPick` returns the first
ENTRY past `S_NEAR` across the sorted branches, or the first EXIT when the
ray starts inside. Cap/side identity rides **the interval bound that won**
(exact float equality, never recomputed) — that is what makes cap normals
honest (the hyperboloid cap-normal bug the G2 pin caught is the cautionary
tale). `Detail` names the surface: quadric side, slab z0/z1 caps, or the
six box faces.

### 5.3 Per-kind quadratics (local frame, `l` = local origin, `d` = local dir)

| kind | A | 2h | C |
|---|---|---|---|
| ellipsoid | k0dx² + k1dy² + k2dz² | k0lx·dx + k1ly·dy + k2lz·dz | k0lx² + k1ly² + k2lz² − 1 |
| cylinder | k0dx² + k1dy² | k0lx·dx + k1ly·dy | k0lx² + k1ly² − 1 |
| cone | k0dx² + k1dy² − (k2dz)² | k0lx·dx + k1ly·dy − rz·rdz | k0lx² + k1ly² − rz²  (rz = k2lz + k3) |
| paraboloid | k0dx² + k1dy² | k0lx·dx + k1ly·dy − dz/2 | k0lx² + k1ly² − lz |
| hyperboloid | k0dx² + k1dy² − k2dz² | k0lx·dx + k1ly·dy − k2lz·dz | k0lx² + k1ly² − k2lz² − 1 |
| box | 3 slabs on the unit cube (reciprocal extents; axis-parallel rays an explicit branch) | | |
| disc | plane t = (z0 − lz)/dz, then conic inside test k0px² + k1py² ≤ 1 | | |
| capsule (v72) | the CONVEX-UNION LAW: cylinder piece (A = k0(dx²+dy²), slab-clipped) ∪ sphere@(0,0,z0) ∪ sphere@(0,0,z1); T_in = min(piece entries), T_out = max(piece exits) — ONE interval because the body is convex; then the near/far pick. A ≥ 0 on the cylinder piece (the A < 0 two-branch law never fires). ~75 flops, three stable quadratics, one fixed tree | | |

### 5.4 Normals (`shadeNormal`)

Analytic gradients of the kind's implicit at the hit point (e.g.
ellipsoid: (k0x, k1y, k2z); cone side: (k0x, k1y, −rz·k2); capsule
side: the radial (x, y, 0), capsule cap: (hit − cap_center) — the two
agree at the seam circle, so the capsule is normal-continuous by
construction), flat faces from `Detail` (caps ±z, box faces ±axis, disc
the plane's side facing the ray). Rotated to world with the prep rows,
normalized once. No finite differences anywhere (G5 pins gradient vs
central differences on all six curved kinds).

## 6. The 8-lane pixel batcher (`renderTileVec`)

ONE prim against EIGHT rays (a tile row-slice), `@Vector(8, f32)` — AVX2
ymm / two wasm v128s. The kind stays uniform inside the loop body (the
switch is per-prim, outside the lanes): no garbage lanes, no kind-mask
trees, **no cross-lane float ops** — every lane runs the scalar expression
tree verbatim, so the vector path is **bit-identical to the scalar path by
construction** (G7 pins it over the mixed scene + four dense random
scenes; the winner re-trace `orelse unreachable` is the live assert).

Details that made it exact:

- the vector `copysign` extracts the **sign bit** (`bits & 0x80000000`),
  mirroring the scalar one bit-for-bit including `h = −0.0`;
- a later prim's MISS marker (−inf) must not win the min-hit compare and
  wipe earlier hits — the scalar `if (tracePrim()) |tr|` guard, as a mask
  (`t_cand > −inf` in the better test);
- the v71 skip is per-lane; `@reduce(.And)` continues only when ALL lanes
  would skip (a lane that would skip but solves anyway cannot win — the
  skip is provably conservative — so outputs stay identical);
- out-of-frame lanes repeat the last in-frame pixel; their results are
  dropped (deterministic).

Measured SIMD factors (bench_mosaic_analytic, this sandbox): 1.7× (hero1080) to
3.3× (dense1080) over the scalar path, same outputs byte-identical.
Since v76 the ABI oracle rides this loop too: `renderTilePackedVec` is the
vec core with the packed tile store ((ox, oy, stride) — the same split
renderTileCore gives the scalar path), and `lila_mosaic_render_tile` calls
it (measured bridge-oracle speedups in docs/MOSAIC.md; bit-identity pinned
by the analytic gate's G7b packed leg and cross-checked through the ABI by
A4 — the vec bridge against the module's scalar renderTilePacked).

## 7. Determinism contract

- `@setFloatMode(.strict)` on every compute fn; the pixel path is
  **+ − × ÷ √ abs min max select only** — correctly-rounded IEEE on the
  whole deployment set (the v69 ffast argument), so cross-platform
  bit-exactness is a by-construction property, not a protocol. AWF needed
  a canonical-field close to make two different algorithms agree; MOSAIC
  has ONE algorithm.
- The only transcendentals are the cone bounds (the sphere tangent and
  the capsule's dual tangent) — once or twice per prim per frame, behind
  the 0.1% sign-independent slack, feeding INTEGER tile indices only.
  The v72 hull path has ZERO transcendentals (+−×÷ only).
- Glow accumulates in id order (all glows are bucket 0 of the draw
  order — pure id, unchanged from v71) — one fixed order is
  deterministic everywhere (float add is not associative; one order is).
- The v72 draw order is (bucket, id): the bucket is floor() of a
  strict-float value and the counting sort is integer — deterministic
  by construction. Outputs differ from v71's id-order fill ONLY when
  two solids share an EXACT f32 hit t (the min-hit tie-break moves);
  G11 pins the gate scenes carry zero such ties, so the reorder is
  byte-invisible there.
- The recompute-then-shade of the winning prim re-executes the same fixed
  ops on the same values: identical `t`, by IEEE, everywhere.
- No LOD of any kind (it would break bit-exactness — the AWF verdict,
  kept): every prim solves at full precision on every platform.
- G3 pins the whole frame twice, byte-identical.

## 8. Memory ledger (the whole layer)

```
                 hero48 (P=48)      dense2048 (P=2048, the cap)
resident  hot    48 × 16 B  = 768 B    2048 × 16 B =  32 KB
          cold   48 × 48 B  = 2304 B   2048 × 48 B =  96 KB   (one cache line / prim)
transient prep   48 × 76 B  = 3648 B   2048 × 76 B = 152 KB   (ONE buffer / frame)
          plan   48 × 22 B  = 1056 B   2048 × 22 B =  45 KB   (ONE pass / frame:
                                            order 2 B + range 20 B / prim,
                                            freed after the bins fill)
          bins   content-sized CSR (u16 ids): ~2.5 KB hero640 … ~338 KB dense1080
```

No frontier, no chunk arena, no per-worker scratch, no derived state that
outlives the frame, **zero module statics** (the host owns every buffer).
Packed transport: 8 B/prim on the wire (q7.8). The harness `Hit` output
buffer (40 B/pixel) is the measurement contract, not resident state — in
production the layer feeds draw data, not a framebuffer.

## 9. Public API

| symbol | role |
|---|---|
| `PrimSpec`, `Kind`, `buildTable(spec, hot, cold)` | author side; validates, normalizes, computes rb (capsule enforces a == b loudly) |
| `PrimTable {hot, cold}`, `count()` | the immutable resident table |
| `Camera {w, h, ut, vt}` | pinhole; rays d = (u, v, 1) |
| `Prep`, `prepFrame(tab, cam_pos, out)` | per-frame constants (one call, P rows) |
| `tBucket(t_base) u8` | the deterministic near-first bucket (floor of a strict-float value) |
| `DrawPlan {order, ranges}`, `planFrame(alloc, tab, prep, cam)`, `freePlan(alloc, plan)` | v72: the front-to-back draw order + ONE cached tile range per prim |
| `binPrim(tab, i, cam, ntx, nty) ?TileRange` | the shipped per-kind bound (hull/dual-tangent/cone + behind-cull) |
| `binPrimSphere(tab, i, cam, ntx, nty) ?TileRange` | the v71 sphere-cone bound (the A/B baseline; the straddle fallback) |
| `Bins {counts, offsets, flat}`, `beginFrame`, `countMark`, `build`, `fillMark`, `list` | CSR binning over cached ranges |
| `buildBinsPlanned(plan, cam, bins)` | the whole planned binning pass (host-sized `flat`) |
| `buildBinsAlloc(alloc, tab, prep, cam)` | planned + content-sized `flat` (admission = whole table) |
| `renderTile(tab, prep, cam, tx, ty, list, out, st?)` | scalar tile render |
| `renderTileVec(...)` | 8-lane tile render (bit-identical, G7) |
| `traceWorld(tab, prep, id, dx, dy, dz) ?Trace` | single world-ray probe vs prim `id` (the DDA-refine entry) |
| `normalWorld(tab, prep, id, dx, dy, dz, tr) [3]f32` | the hit's world normal |
| `packHotRows / unpackHotRows`, `HotRowPacked` | 8 B/prim transport form |
| `Hit {t, id, zq, nx, ny, nz, gr, gg, gb, ga}`, `NO_HIT` | the output pixel |
| `Stats {visited, rejected, skipped, glow_adds, solid_traces, solid_hits}` | the counters (opt-in) |
| constants | `MOSAIC_MAX_PRIMS 2048`, `MOSAIC_TILE 32`, `S_NEAR 0.5`, `S_FAR 50.0`, `MOSAIC_EPS 2.5e-4`, `MOSAIC_BIN_SLACK 1.001`, `MOSAIC_SKIP_R 1.001`, `MOSAIC_SKIP_A 1e-4` |

### 9.1 v74: the host-ABI bridge (lila.h ABI 8 — the feed this table flows through)

`runtime/src/lila_mosaic.zig` is the wire: a host plane of statics OUTSIDE
c.mem (the texmap/drawlist doctrine — never hashed, never snapshotted,
wiped on every cart load) plus thin impl fns over the module's own code —
`buildTable` (per-row, so a BadSpec names its row), `prepFrame`,
`planFrameInto`, `buildBinsPlanned`, `renderTilePackedVec` (v76: the 8-lane
kernel with the packed tile store — the v74 bridge called the scalar
`renderTilePacked` because the vec loop only had a full-frame store; the
split cost it 1.25x-2.7x per oracle frame, measured bench_mosaic_abi),
`traceWorld`,
`normalWorld`. The bridge adds NO math; `test_mosaic_abi` pins every
served byte against direct module calls (A1-A3 build/frame/bins parity,
A4 oracle parity on every tile in BOTH views — since v76 a vec-bridge vs
scalar-module cross-check, the strongest form of the pin — A5 probe parity over an
id×dir lattice, A6 the error contract, A7 the hash-blind red line, A8 the
cart-load wipe, A9 determinism). The C skin (lila_c.zig, ABI 8) and the
wasm skin (wasm.zig, linear-address twins) share these impls — one
implementation, two tiers. The extern row layouts (`PrimSpec` 60 B,
`HotRow` 16, `ColdRow` 48, `Prep` 76, `Hit` 40, `Stats` 48) are
comptime-pinned on the Zig side and static-asserted on the C side
(mosaic_host.c).

### 9.2 v75: the GPU consumer (verify_gpu.sh leg 12 — the feed is PROVEN drinkable)

The wgpu host's `--probe-mosaic` leg closes the loop the v74 surface
opened: a 12-prim 9-kind scene through `lila_mosaic_build`, the CSR walk
lists through `bins`, hot/cold/prep uploaded (packed into three storage
buffers — llvmpipe caps fragment-stage storage at 4), and a WGSL fragment
shader that is the module's own SCALAR pixel law ported op-for-op
(solveQuad / quadInside / zSlab / solidPick / tracePrim per kind /
shadeNormal — the same fixed expression trees lila.h documents). The
readback is compared against `lila_mosaic_render_tile` over the WHOLE
frame, every pixel, ten lanes: the WINNER ID is pinned exact (0 diffs
over 38400 px — the gameplay surface), zq within one 0.25 mm quantum, and
t / normals / glow within tolerances MEASURED on llvmpipe (t worst 98
ULP — FMA contraction amplified by near-tangent solves; normals worst
1.3e-4; glow worst 1.5e-2 relative in the kernel tail where
`1 - dd*k1` cancels catastrophically). The v27 doctrine, restated for
the analytic pass: coverage exact, floats documented, never a mystery
epsilon — an IEEE-faithful GPU should reach byte parity.

The leg also caught a REAL BRIDGE BUG on its way to green: the wire's
kind byte is foreign data, but `PrimSpec.kind` is the enum — an
out-of-range byte (the leg's kind=99 refusal, which lila.h promises
answers `-3 bad-spec`) TRAPPED the process in the switch. The v75 bridge
reads the RAW byte before the enum load and answers `-3` + the row,
never a trap — pinned three ways (test_mosaic_abi A6b at the byte level,
mosaic_host.c, and the GPU leg's own refusal).

## 10. Gates (`test_mosaic_analytic.zig`, 25 tests, every build)

- **G1** differential vs an independent oracle (its own sandwich-product
  rotation, its own per-kind implicits — the capsule's is a
  distance-to-segment predicate, not the product's piecewise union —
  sampling + boolean bisection): 768-ray lattice over a mixed 9-prim
  scene; t, id and glow channels agree; hit/miss disagreements
  arbitrated by a fine local oracle (the coarse scan is blind to sub-50
  mm features — MOSAIC was RIGHT both times it fired).
- **G2** hand-derived pins: sphere entry t+normal, inside-sphere EXIT,
  cylinder cap t = 9.000 + cap normal, box face, disc rim at EXACT dyadic
  coordinates (31/32 in, 33/32 out), glow kernel values, nearest-wins, the
  hyperboloid asymptote ray — the A == 0 linear path at the exact rational
  t, entering through the z0 cap at t = 5.0.
- **G3** determinism: the whole frame twice, byte-identical.
- **G4** bins: draw-ordered (bucket-nondecreasing, id-stable within a
  bucket), complete, capped, `OutOfMarks` loud — plus the
  conservativeness battery (24 seeded-random spheres incl. edge-on and
  straddling; every tile whose 1024 rays can hit must be in range).
- **G5** normals: analytic gradient vs central finite differences on side
  hits of all six curved kinds (the capsule's piecewise implicit is C0
  at the seam circles — probes stay off them).
- **G6** numerics: near-tangent lattice, no NaN, no drift; full-frame
  stats sanity.
- **G7** `renderTileVec` is `renderTile`, byte-for-byte (mixed + 4 dense
  random scenes).
- **G8** (v71) the front-to-back skip is byte-invisible AND actually
  fires — vs an independent no-skip reference assembled from the public
  API (its own pixel walk, `traceWorld`/`normalWorld`).
- **G9** (v71) packed hot rows: round-trip, rb rounds UP (still
  containing), render parity > 95% id agreement with mean |dt| at the
  quantization scale (grazing-amplification cap documented in the test),
  out-of-range fails loudly.
- **G10** (v71.1) `binPrim` covers the EXACT image extremes at tile
  boundaries — the slack-direction razor gate, constructed ANALYTICALLY
  (f64 conic-extreme oracle via the tangent-slope quadratic, both signs,
  both axes, edges swept ±0.02 px) because a sampling battery cannot be
  relied upon: the hole only opens when an image edge lands within 0.1% of
  a TILE boundary. Pins both razors the vs-bench caught, forever.
- **G11** (v72) the front-to-back draw order is BYTE-INVISIBLE: the
  module render (planned order) vs an independent id-order reference
  assembled from the public `binPrim` + `countMark`/`fillMark`, over the
  mixed scene + six dense random seeds (zero exact-t ties — the only
  thing the reorder could move); plus the order's structure (a real
  permutation, bucket-nondecreasing, id-stable within a bucket).
- **G12** (v72) the box hull: 40 seeded-random oblong boxes × 150
  surface samples, every in-front sample's tile in range; ≥ 20% tighter
  than the sphere bound on that population, **36× tighter on the
  end-on corridor pin** (4 vs 144 tiles); straddling → exact sphere
  fallback; fully-behind → null (the behind-cull, all kinds incl.
  glow-with-clamp-reach kept).
- **G13** (v72) the capsule's dual-tangent bin: 40 seeded-random
  capsules × 168 surface samples (side rings + both cap spheres,
  world-rotated), every in-front sample's tile in range.
- In-module: `solveQuad` edges (incl. the 1e-4/1e4 cancellation case),
  the `zSlab` cap identities under `dz < 0`, and the capsule's
  convex-union law on hand-derived rays (poles, offset cap, side,
  inside-exit, miss, the a ≠ b BadSpec, the z0 == z1 sphere).

## 11. Measured state (fresh re-run, this sandbox, single thread)

`bench_mosaic_analytic` (ReleaseFast, best-of-N):

| scene | res | frame | visited/px | ns/prim-pixel | A/B id-order | A/B sphere-bound | A/B scalar | A/B unbinned |
|---|---|---|---|---|---|---|---|---|
| hero48 (with capsules) | 640×360 | 3.1 ms | 14.9 | 0.9 | — | — | — | — |
| hero48 | 1920×1080 | 26.2 ms | 10.4 | 1.2 | 26.7 ms → 1.02× | 27.8 ms → 1.06× | 40.4 ms → 1.5× | 227 ms → 8.7× |
| corridor24 | 1920×1080 | 38.5 ms | 12.4 | 1.5 | 38.5 ms → 1.00× | 81.6 ms → 2.12× | 60.1 ms → 1.6× | 335 ms → 8.7× |
| dense2048 | 640×360 | 18.5 ms | 736 | 0.1 | — | — | — | — |
| dense2048 | 1920×1080 | 143.3 ms | 530 | 0.1 | 186.9 ms → 1.30× | 152.8 ms → 1.07× | 465.9 ms → 3.3× | 8405 ms → 58.7× |

The A/B columns isolate one variable each (same scene, best-of-N): the
id-order arm is the v71 fill order with v72 bounds (the draw-order win),
the sphere-bound arm is the v71 bound with the v72 order (the per-kind
hull win). Skips: dense 66% (id order) → 81% (planned).

`bench_mosaic_vs` (same scenes, same sandbox, all arms writing the same
`Hit` contract; see the caveats in its header — the march family simply
cannot represent paraboloid/hyperboloid/disc, and those prims drop out of
its scene):

| arm (hero48 @1080p) | frame | vs MOSAIC | resident memory |
|---|---|---|---|
| **MOSAIC** | **25.4–26.6 ms** across runs (v71.1: 27.5) | 1× | **3.1 KB** + 3.6 KB prep + bins |
| SDF sphere trace (naive whole-field) | 9,961 ms | 385× | 3.1 KB + authored SDF/shape |
| SDF sphere trace (tile-binned march) | 749 ms | 29× | 3.1 KB |
| DDA voxel 64³ (u16 id/voxel) | 539 ms | 21× | 512 KB grid + 1 MB build scratch |
| DDA voxel 128³ | 896 ms | 35× | 4 MB grid + 8 MB build scratch |
| MESH raster (24-seg, creases) | 104 ms | 4.0× | 327 KB static + 161 KB frame |

| arm (dense2048 @1080p) | frame | vs MOSAIC | resident memory |
|---|---|---|---|
| **MOSAIC** | **152 ms** (v71.1: 188) | 1× | **128 KB** + 152 KB prep + bins |
| SDF naive (quarter-res 320×180!) | 12,822 ms | 84× at 1/36 the pixels | 128 KB |
| SDF binned march | 17,693 ms | 116× | 128 KB |
| DDA 64³ | 3,084 ms | 20× | 524 KB + 1 MB scratch |
| DDA 128³ | 3,837 ms | 25× | 4.2 MB + 8 MB scratch |
| MESH raster | 4,354 ms | 29× | 13.0 MB static + 6.4 MB frame |

Quality vs MOSAIC's exact outputs (same-id pixels): the SDF march's t
carries its epsilon (mean 0.37–0.41 mm, max 38 mm); DDA refines exactly but
picks the WRONG PRIM under overlap (81 K–732 K id-mismatched hit pixels
across scenes at 64³; one id per voxel loses the min-hit); MESH lands at
7 mm mean |dt| (chords) and 0.93°–3.6° mean normal error (smooth shading
across facets; box edge bands at exactly 90°). MOSAIC is exact by
construction — t, id, normals and glow all come from the same fixed
expression tree the G1 differential pins.

The sort-free doctrine, proven bit-exactly: after the footprint fix, the
SPLAT arm (splat-major, id-order adds, exact tangent-cone footprints) is
BYTE-IDENTICAL to MOSAIC's ray-major glow walk, and every other arm's glow
channels are byte-identical too — additive emission composes without the
sort the blended-splat pipeline pays ~28 ns/splat for (LSD radix,
measured: 8.1 µs @ 256, 1.84 ms @ 65,536, per frame).

The full comparison narrative (the two engine razor bugs the bench caught,
the three bench validity fixes, the v71 improvement round they motivated,
and the v72 moves) is in `docs/MOSAIC.md` § v71, § v72 and `CHANGES.md`
v71/v72.

## 12. What it does not claim

- tori, knots, gyroids and other non-quadric implicits stay MESHLET (the
  lilac rule admits per object; a quartic torus solve is the wrong side of
  the flop ledger); the elliptical capsule joins them (quartic stadium —
  hence the circular-only, a == b capsule);
- the edge-on DISC is the known remaining binning fat (the exact
  conic-dual tangent bound is future work, documented at binPrim);
- no CSG unions (separate prims compose via min-hit); the only
  intersection is the slab clip that caps things (the capsule's union is
  inside ONE prim, not a CSG tree);
- glow is deliberately UNOCCLUDED additive (the starfield doctrine);
  occluded emission is the host shader's job — it has the z;
- no LOD (it would break bit-exactness);
- single-threaded numbers; the tile loop is embarrassingly parallel (each
  tile is independent) but not wired;
- the v74 host feed is HOST-AUTHORED (the host builds the scene and drives
  frames); no VM opcode lets game code emit analytic prims yet — that wire
  (and the language surface above it) is future work, documented here so
  the posture is a choice, not an accident.

## 13. Reproduction

```
zig test src/test_mosaic_analytic.zig -lc                    # 25 gates
zig test src/test_mosaic_abi.zig -lc                         # the v74 bridge gate (A1-A9)
zig build-exe src/bench_mosaic_analytic.zig -O ReleaseFast -lc && ./bench_mosaic_analytic
zig build-exe src/bench_mosaic_vs.zig -O ReleaseFast -lc && ./bench_mosaic_vs
bash hosting/examples/c_host/verify.sh                       # incl. the mosaic_host leg
```

(`scripts/build_engine.sh --test` runs the gate in the full suite; the
comparison is re-runnable from the tree — ~4–6 minutes, the naive march's
slowness is the finding, not a bug.)

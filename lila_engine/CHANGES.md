# LILA Engine v23 — Tiered Compilation Build

# Changelog

## What's new in v90 — THE EFFICIENCY TURN (rendering compute + memory, byte-identical)

The question: where does the render side still burn compute it does not
need? Measured, not guessed (the decomposition probe on the 1080p fused
present: full 625 ms -> walks-off 165 ms — ~74% of the tail lives in the
per-pixel caster/light walks). Five answers, all byte-identical by
construction, all gated:

* **W1/W2 — THE PER-FRAME WALK-ROW BAKE (present.zig)**: the per-pixel
  walks (shadow + AO + glow-fill + in-scatter + veil) re-derived
  PER-PRIM CONSTANTS at every pixel — the occluder bounding radius (a
  sqrt + divides per kind), the capsule/cylinder skeleton axis + radius
  + clamp bounds, the AO contact radius r*r, the glow rgba decode, the
  light's 1/k1, the veil's projected center su/sv (two divides) and its
  radius chain (a sqrt + two divides). One O(n_prims) bake at frame
  entry fills two side tables (OcclRow 44 B, LightRow 60 B per prim —
  module statics OUTSIDE c.mem, sized by the ABI 2048 ceiling; the wasm
  import graph never references the fused tail, so the wasm carries
  NONE of it — verified: the module grew +149 B total, the data section
  is 15.4 KB) and the walkers read the rows. The hoisted values are the
  SAME expressions the bodies ran — the same bits — so every walker's
  float sequences are unchanged. The public `...C` forms keep their
  signatures via on-demand-bake wrappers (tests + dbg callers untouched);
  the frame paths bake once and call the `...Row` forms.
  MEASURED (corridor, 34 prims): brute present 91.1 -> 69.7 ms (1.31x),
  binned 81.3 -> 63.4 (1.28x); dense2048 brute 6904 -> 3027 (2.28x),
  binned 5236 -> 2428 (2.16x); spread2048 binned 1881 -> 1114 (1.69x);
  fused 70.9 -> 58.7 (1.21x).
* **THE VEIL BOX PRE-REJECT (present.zig, glowKernelCRow)**: the v88 C1
  quartic veil is EXACTLY ZERO at/beyond its circle (unlike the compat
  rational's infinite tail), and the accumulated veil sums are
  non-negative — so +0.0 is the identity. A light whose u/v bounding
  box (rvu/rvv, baked) excludes the pixel is provably a no-op: the two
  divides + tail never run. Conservative (the box contains the circle):
  nothing inside is ever skipped. Bit-identical by the zero-addition
  identity.
* **R2 — THE SKY LAW HOIST (present.zig, frameBinned)**: skyAt derived
  bakeSky (a sqrt + 3 divides) + skyDomeRow (~12 flops) PER PIXEL; both
  are per-frame/per-row constants. Hoisted (the same expressions, the
  same bits). The compat tail rides the same win (~3% of frameBinned).
* **R3 — THE EMPTY-BIN TEMPLATE FILL (mosaic.zig, both tile cores)**: a
  tile whose list is empty writes the default NO_HIT Hit (40 B) for
  every pixel — the same bytes the walk writes — but as a template fill
  instead of the per-pixel ray setup (a divide + a sqrt + stores per
  pixel). Sparse scenes are the habitat (the skybox-plus-hero layout):
  MEASURED at 1080p — a 40-box spread is 1807/2040 tiles EMPTY (89%),
  10-12 ms the whole 1080p trace; a 1-prim hero scene is 97% empty
  tiles. Neutral on the dense bench scenes (0 empty tiles — the floor
  disc's projected circle covers everything).
* **R1 — THE SKY FRAME CACHE (present.zig, the fused tail's pure-sky
  walk)**: the pure-sky pixel's FINAL BYTES are a pure function of
  (style bytes, cam.ut, cam.vt, w, h, x, y) — the camera POSITION never
  enters the law. A 3 B/px byte plane + per-row lazy fill keyed by that
  tuple serves every later frame with the same intrinsics: a
  TRANSLATING camera (the common game case the temporal T1 skip cannot
  serve — any bin/camera change re-signs every tile) copies rows at
  ~3 B/px. Scope-honest: the stage-2b pure-sky fast path only owns
  pixels in tiles whose LIGHT bin is empty — a glow's influence ball
  (rb x SBIN_LIGHT_CUT = ~640 world units) spans the frame at scene
  scale, so glow-bearing fixtures serve their sky from the heavy path.
  The cache's habitat: glow-free scenes/styles — MEASURED (sky16, a
  glow-free 16-sphere scene, 1080p): cold 130.2 ms -> warm 38.9 ms
  (3.34x, 670086 tile-rows served). Ceiling 2048x1088; beyond it the
  cache degrades loudly (pub counter — "correct, just not fast").

### The memory ledger (the honesty section)

The walk rows cost 2048 x (44 + 60) = 212 KB of module statics (bss,
demand-zero; NOT in the wasm module — verified). The sky cache costs
2048 x 1088 x 3 = 6.7 MB bss at the ceiling, committed only as rows
fill (a 1080p glow-free frame touches ~1 MB of it... the byte plane
serves a 3.34x compute cut on its habitat scenes). Everything else
this turn REMOVES work without adding state: the trace pass's empty
tiles now write the same 40 B/pixel via narrower code; the wasm module
grew +149 B (the R3 template-fill branch).

### Verification

- `bash scripts/verify.sh --fast`: steps 1-7 ALL GREEN (39 engine
  suites; the compiler's 234 Rust unit tests; the AOT bit-identity
  differential 31 carts x 600 frames, C + LLVM, PASS 31 FAIL 0; the
  golden corpus 109 files zero drift; the C-ABI SDK proof; the bench
  rig linkage + live profile declarations; GPU gate honest-SKIP — no
  Vulkan ICD in the sandbox). Step 8 (the web editor gate's native PNG
  references) fails on the PRE-EXISTING v66 rot — its own header
  documents it ("the v69 tree with the changes stashed fails
  identically").
- `bash scripts/render_gate.sh`: **ALL GREEN** (the v77-v88 battery +
  the new G-P25).
- `bash scripts/render_demo_e2e.sh`: **ALL GREEN** (incl. the AOT
  tier leg).
- **G-P25** (present.zig, new gate): the sky cache — cold==warm
  byte-identity, the moving-camera law (a shifted world presents the
  pure-sky pixels byte-identically, served warm), the re-key law (a
  style change refills; never a stale row), the degrade law (a frame
  past the ceiling stays deterministic, the counter reports).
- G-P18/G-P19 (the fused-vs-sequential bit-identity gates) prove the
  walk-row bake changes zero bits; the SBIN parity probes re-measured
  the same 1-LSB bounds as v87.

## What's new in v89 — THE FOLDED-RING VARYING-FIELD FIX (the e2e tier leg, green at last)

The v88 wave shipped with a hole the e2e's record leg fell straight
through: the folded ring (v87 R3) stored 12 B rows (cx/cy/cz only)
UNCONDITIONALLY whenever the module exported DQ_CONSTS — but DQ_CONSTS
uses null to mean "NOT folded, the field varies at the call site"
(RG-DQ's own law: "no fold, the row keeps every field"). A slot with a
varying field (`drawq(#orbs, e.x, e.y, e.z, e.r, ...)` — a field-read
radius) had its r silently DROPPED on append and reconstituted as 0 by
rowFull (`c.r orelse 0`): the render_demo e2e's tier leg (the record
movie drives #fire, the orbs spawn, the r=0 spheres fail the packer's
`a > 0` validation) latched ERR_BAD_SPEC and exited 4. The twin's
literals (r=0.75) folded fully, so the SoA leg never saw it — only the
varying-field path was broken, exactly the path nothing else exercised.

* **THE FIX (drawq_plane.zig)**: the ring row strides PER SLOT —
  12 B iff the module's DQ_CONSTS baked r/rgba/token ALL non-null
  (provably constant — dropping them is bit-safe), 24 B otherwise
  (a varying field, a no-call-site slot, a SoA-bound slot, or the
  generic engine). The pool is now a byte pool (2048 x 24 B worst
  case, 4-aligned); `rowFullAt(slot, idx)` is the unified reader
  (the stored bytes + the baked constants re-injected for every
  non-null field — the exact bytes the uniform 24 B ring would have
  staged). configure() clamps BOTH the 2048-row ceiling (the loader's
  ERR_LIMIT_DRAWQ law) and the byte pool. slotRows (the typed slice)
  stays for the uniform generic ring and now REFUSES TO COMPILE in the
  folded tree (the loud guard — folded readers go through rowFullAt).
  lila_mosaic.zig (both staging bridges) and the runner's DQPL dump
  walk rowFullAt. `Row` is ALWAYS the 24 B SPEC-3 ABI shape (the type
  is the ABI; the stride is the storage).
* **THE MEASURED LEDGER (this sandbox, 640x360 style corridor)**:
  bins 89.6 -> 79.7 ms (1.1x) / dense2048 1.3x / spread2048 2.6x;
  v88 fused 80.1 -> 70.5 ms (1.14x); half-rate decimation 70.5 ->
  34.8 ms (2.02x); temporal steady-state 70.5 -> 0.078 ms (908.9x,
  240/240 tiles skipped); the scratch overlay 132 us/build, zero
  allocs/frame. binning A/B: 9.4x (corridor) .. 59.7x (dense2048).
* **THE BENCH/FRAME-GEN REPAIRS**: bench_mosaic_analytic's v88 pub
  shim declared `*const Scene` (never compiled — prepFrame writes the
  prep rows through the scene's slice) and gen_v88_frames used the
  pre-0.16 fs API; both fixed, the bench and the frame generator run.

### Verification

- `bash scripts/render_gate.sh`: **ALL GREEN** (the v77-v88 battery
  unchanged — RG-DQ's "the row keeps every field" law now actually
  holds at runtime; test_render_gen 68, present 15, mosaic analytic
  26, render_v2 14).
- `bash scripts/render_demo_e2e.sh`: **ALL GREEN** — including the
  5/4 TIER leg that was red (interp movie 60 frames + AOT replay
  bit-identical + the DQPL byte differential) and the 6/6 SoA leg
  (the alias renders the twin BYTE-IDENTICALLY, 96 frames; the bound
  slot 0 ring rows vs the twin's 4).
- `cargo test --release`: 548 passed / 0 failed.
- The frames: hero_v88_fused/half/quarter (the decimation vision
  check), soa_alias == soa_twin (the zero-copy law, byte-identical
  PNGs), render_demo_field (the record leg with the live orbs —
  the r=1.25 spheres that were r=0 before the fix).

## What's new in v88 — THE TEMPORAL & FUSION TURN (the five-features batch + the fused style tail, all gated)

The question: the v87 bins won the per-pixel loops, but the frame still
shaded EVERY tile EVERY frame (the 70-85% where nothing moved), paid
full per-pixel rate for low-frequency terms, ran the shadow/AO/glow
walks as separate loops with redundant derivations, and copied every
entity position through the drawq ring before the renderer saw it.
This wave turns all of it (docs/OPT_RENDER.md section 19).

* **T1 — TEMPORAL TILE-DIFF & FRAME-SKIP**: a per-tile FNV-1a signature
  over (camera bits, style digest, the 3x3-dilated trace admission + the
  tile's caster/light bin members and their rows). A matching signature
  = the tile's output is bit-identical BY CONSTRUCTION -> the tile is
  skipped, the previous frame's pixels stay. Double-buffer aware (two
  hash tables, `present.tile_cache_slot`); the state lives OUTSIDE c.mem
  (the drawq_plane doctrine) and clearTileHashes() rides engine.init /
  hotSwap / Snapshot.restore / parseAndRestore — RG7 and the replay
  chain stay bit-identical. MEASURED: the static-camera corridor
  250.6 ms -> **0.495 ms steady (506x, 240/240 tiles skipped)**.
* **T2 — WAVEFRAD STREAM COMPACTION**: the per-tile present pass builds
  a u32 hit mask (dilated for the silhouette borrow) and walks the heavy
  pixels densely with @ctz (the Galois-mask trick); pure-sky pixels take
  the sky-only fast path — byte-identical (G-P21). The emitted
  renderTileVecCore's 8-lane loop compacts the style wavefront the same
  way (RG1 pins the full-frame byte-identity); the WGSL gains the
  per-thread sky early-out.
* **T3 — FREQUENCY DECIMATION** (`ao: half_rate; scatter: quarter_rate;`):
  the fused shadow+AO walk and the fused glow kernel evaluate once per
  2x2 / 4x4 pixel block (the first heavy pixel computes, the rest
  share); AA / material / the filmic tail stay 1x1. AO_RATE /
  SCATTER_RATE bake into the module + the manifest (the parser's named
  refusals in the gate). MEASURED: 250.6 -> **126.0 ms (1.99x)**.
* **T4 — THE ZERO-COPY SoA ALIAS** (`prim sphere bullets (128) from
  Bullet;`): the compiler resolves the entity ordinal + the x/y/z(/r)
  field descriptors + the profile's baked addresses (comptime
  cross-checked in the bridge); the emitted module's buildFromSoa reads
  the DENSE plane directly (Q24.8 >> 8 in the walk, the META bitmap's
  ctz scan as the active list, strictly read-only). The drawq leaf skips
  the bound slots — 0 ring rows, 0 copies (the zero-bytes law forbids
  the codegen strip; the leaf-level skip is the lawful form, documented).
  RG-T4: the rows BIT-IDENTICAL to the twin cart's ring feed + the plane
  untouched; the e2e: the FULL PPM byte-identical over 96 frames.
* **T5 — THE SCRATCHPAD OVERLAY**: ONE comptime-sized static carries the
  bin counters/offsets + the wavefront queue + the decimation caches +
  the INV_GRAD rows + the temporal sigs (@compileError guards pin it);
  buildStyleBinsInto is allocator-free. The steady frame allocates
  NOTHING (552 us/build into the overlay).
* **F1-F6 — THE FUSED STYLE TAIL** (present.zig): the exposure+255 fold
  into the ACES rational (ONE division per channel, G-P17 <= 1 LSB);
  the shared-d² caster walk (lightVis + AO in ONE loop, BIT-IDENTICAL
  per effect, G-P18); the single-pass glow kernel with the C1 quartic
  veil (zero divides, the sqrt(2) width compensation, G-P19); the
  scanline-hoisted sky (byte-identical); the sphere fast AA
  (cov = 0.5 + (rb2-perp2)*INV_GRAD — one FMA, EXACT rim crossing at
  any axis, G-P20 <= 6% ramp).
* **THE LEDGER**: present 342.8 -> 250.6 ms fused (1.37x) -> 126.0 ms
  half-rate (1.99x) -> 0.495 ms steady temporal (506x static); the SoA
  slot 24 B/row + the copy -> 0 rows (the plane read); the steady frame
  0 allocations.

### Verification

- `bash scripts/render_gate.sh`: **ALL GREEN** — the full v77-v87
  battery PLUS the v88 legs: RG-T4 (buildFromSoa vs the ring feed,
  bit-identical + the plane untouched), the rate-node refusals, the
  AO_RATE/SCATTER_RATE emission + the manifest contract, the SoA cart's
  zero-bytes. test_render_gen: 68 tests (RG1-RG7 + RG-T4).
- `bash scripts/render_demo_e2e.sh`: **ALL GREEN** — PLUS the SoA-vs-twin
  leg: the alias renders the drawq twin's frame BYTE-IDENTICALLY (96
  frames, --ppm cmp) and the leaf skip holds (0 bound-slot ring rows vs
  the twin's live count).
- `zig test runtime/src/present.zig`: 15 tests — the v85-v87 battery +
  G-P17..G-P24 (the fused tail, the fused walks, the C1 veil, the fast
  AA, frameFused, the decimation, the temporal cache, the overlay).
- `cargo test --release`: 548 passed / 0 failed.
- `bench_mosaic_analytic`: the ledger above (the ratios are the
  instrument).

## What's new in v87 — THE SPATIAL TURN (five optimizations the user asked for, all gated)

The question: the v86 look is won — the material turn, the row
shrinking — but the presentation tail still walks EVERY prim per pixel
(shadows, AO, glow-light), the level geometry re-transforms 60 times a
second, the drawq ring pushes fields that never change, and the generic
shader branches on flags the manifest already knows. This wave turns
all five spatially. (docs/OPT_RENDER.md section 18, the spatial map.)

* **S15 — LIGHT & OCCLUDER CSR TILE BINS** (present.zig, the #1 CPU
  cost): the v86 style effects (lightVis / ambientOccl / glowFill /
  fogInscatter / bloomVeil) each walked the WHOLE cold plane per pixel —
  ~60M prim-evaluations per frame on dense scenes. v87 builds two
  per-tile candidate tables from the SAME cold/prep planes the kernels
  read — CASTS_SHADOW (non-glow) and EMITS_LIGHT (glow) — with a
  CONSERVATIVE admission: the tile's pixel-center frustum WEDGE (4 side
  planes through the eye; casters add the [S_NEAR, S_FAR] depth clip),
  the distance LOWER-bounded by the max positive plane distance, the
  caster SWEPT along the baked sun (the penumbra reach grows with tca —
  the influence region is the half-line from C along -L, not a ball;
  the sweep tests both endpoints per side plane, each distance affine
  in s), the AO tail at 13 r_occ (the kernels' own skeleton radius —
  occlRadius/occlExtent mirror occluderSphere's laws), the light tail
  at the SUMMED-safe 256R cutoff, the veil circle at 4 halo radii.
  Lists fill in ASCENDING ID ORDER — the float accumulation order over
  admitted prims is the brute walk's, bit for bit. **RG3-S pins it**:
  coverage (every brute-accepted caster is binned — 85/85 sampled) +
  parity (max 1 LSB on the fixtures; the spread stress corner's
  dropped-tail SUM is reported under the mean law). The kernels
  themselves are UNTOUCHED — frame() stays byte-identical, frameBinned
  is the O(list) walk. MEASURED: the corridor 1.1x (34 prims —
  everything is genuinely near), the dense2048 1.3x, the OPEN-WORLD
  spread corner 2.6x — the honest numbers; the 10-30x claim holds only
  for scenes whose extent dwarfs the prim radii.
* **R2 — THE STATIC/DYNAMIC ARCHETYPE SPLIT** (`prim static sphere
  walls (128);`): the parser takes the modifier, the manifest carries
  it, and the emitted module grows the split surface
  (buildCompactSplit / prepFrameCS / planFrameIntoCS). The statics'
  conic ranges, t-buckets and prep rows bake ONCE per camera (the
  inline bake; a same-position-different-lens camera re-bakes — the
  key is the full camera, not just the position); every later frame
  computes ONLY the dynamics and MERGES the two (bucket, id) lists —
  the lexicographic sort reproduces the all-dynamic counting sort's
  exact sequence, so the merged plan IS the plain plan.
  **RG1-S pins the full frame BYTE-IDENTICAL** (5292 tile renders x 3
  masks x 7 scenes; the bake frame AND the cache-hit frame). The O(1)
  ord map (cid -> static ordinal, rebuilt after every bake-sort) keeps
  the lookups array reads. MEASURED: prep+plan+merge 5.4 -> 2.1
  us/frame at 75% static (2.6x) — 100% of the statics'
  transform/binning compute eliminated after the first frame; their
  rows are read-only memory after the bake.
* **R3 — THE DRAWQ DEAD-FIELD FOLD**: collect() walks every
  drawq(#arch, ...) call site and folds r / rgba / tok into slot
  constants when every site passes the same LITERAL (the Q24.8 raw ->
  the exact f32 the VM leaf computes). The module exports DQ_CONSTS;
  the engine's drawq plane (@hasDecl on the STAGED mosaic.zig — the
  --render tree swaps it in) stores 12 B ring rows (cx, cy, cz — the
  pool halves at the 2048-row ceiling) and every reader reconstitutes
  the full 24 B view (rowFull) — the DQPL dump and the staged specs
  are byte-identical to the 24 B path, the zero-bytes law holds (the
  fold READS the call sites, it never rewrites them). The unstaged
  engine keeps the 24 B SPEC-3 row. **RG-DQ pins the table** (r 0.75 /
  rgba 0xFFC0A060 / tok 1 — the cart's own literals) + the view
  round-trip.
* **R4 — THE PACKED u16/f16/RGB565 STORAGE** (`prim packed sphere
  splats (192);`): SphereRowQ — 12 B (u16 centers x3 in the baked
  domain, f16 radius, RGB565 + A8) vs SphereRow's 24 B. The domain
  bakes from the first build's AABB; the unpack is the FMA form (origin
  + q * scale) — zero transcendentals, deterministic everywhere.
  **RG3-Q pins the round trip**: max |dt| 0.0065 (the u16 grid at the
  scene extent — a thousandth of a pixel), id flips only inside the
  tie tolerance, the silhouette fringe (hit<->miss and grazing-reject
  flips — the sqrt-amplified regime where a sub-pixel shift moves a
  rim hit's t by sqrt(delta*r)) counted and budgeted at 4%.
* **R5 — THE KERNEL DEAD-CODE AUDIT**: the closed boolean algebra —
  fog/quantize/glow/normal decisions are COMPILE-TIME in the
  manifest's own emission (they have been since v79; the audit now
  PINS it). The flat-light WGSL winner branch skips the surface normal
  reconstruction entirely (no re-trace, no normalize — the module's
  own kernel never reads it; the manifest's flat_normal_skip flag
  names the contract). A no-glow manifest strips the additive
  accumulation loop. **The v87_spec_tests unit gate** (3 tests in
  render_emit.rs): zero dynamic style-flag branch identifiers in any
  emitted WGSL (fog_enabled/ao_enabled/glow_count/has_alpha/
  u_style — the generic shader's warp divergence, exactly what
  synthesis exists to kill), the flat skip's call-site absence, the
  glow loop's call-site strip.
* **THE LEDGER**: style bins corridor/dense/spread 1.1x/1.3x/2.6x
  (present tail, build excluded; parity max 1 LSB on the fixtures);
  the split 2.6x on prep+plan+merge at 75% static; the drawq ring 24
  -> 12 B/row (the pool 48 -> 24 KB at the ceiling); the packed rows
  24 -> 12 B/prim (2x density — the same L2 footprint carries twice
  the splats).
* **THE FRAMES** (download/): the hero corridor through the FULL v87
  tail (the style-binned present — byte-checked against the brute walk
  at <= 1 LSB), the material kernel's own frame through the compact
  core, and the end-to-end game cart frame (the runner's --ppm, the
  v87-binned presentation).

### Verification

- `bash scripts/render_gate.sh`: **ALL GREEN** — RG1-RG7 + RG3w3 +
  RG3-M + RG-C1/C2 + RG5-C + the wave-4 loudness + the cache law +
  the spec gates + test_present (23/23) + the v2 gate + the oracle's
  26 — PLUS the v87 gates: RG1-S (5292 tile renders byte-identical),
  RG-DQ, RG3-Q (849408 pixels), RG3-S (coverage + parity).
- `bash scripts/render_demo_e2e.sh --skip-tier`: ALL GREEN (rings,
  plane, bridge 45/45, determinism).
- `cargo test --release`: 548 passed / 0 failed (545 + the 3 v87
  spec gates).
- `bench_render_ab`: the ledger above (the split leg is new).
- `bench_mosaic_analytic`: the style-bin A/B on three scenes with the
  parity laws printed per scene.

## What's new in v86 wave 4 — THE MATERIAL TURN + THE CUSTOM EQUATION + THE ROW SHRINKING (opt::render proper, EMITTER_VERSION v86)

The question: Unity/Unreal frames read as QUALITY because of three
cheap physical-material cues (the grazing-angle mirror, the crisp
plausible highlight, the ambient bounce) — what is the MINIMUM
closed-form machinery that buys the same perception in the synthesized
kernel, and how much memory can the per-archetype rows shed while
staying byte-identical? This wave answers both (docs/OPT_RENDER.md
section 18, the extended research map).

* **S11-S14, the wave-4 style nodes** (parser -> folded IR -> the fused
  kernel, Zig + WGSL + manifest): `hemi: 0xGROUND 0xSKY;` (the analytic
  hemisphere bounce — one lerp per channel, the light-probe GI at zero
  memory); `gloss: <r>;` + `metallic: <m>;` (the EXACT rational D_GGX
  `d = nh2*(ALPHA_SQ-1)+1; spec = A2_OVER_PI/(d*d)` — one divide, ZERO
  pow() calls; the spec tint = mix(white, albedo, metallic): chrome,
  gold, matte plastic and painted metal from one scalar); `rim:
  <strength> [0xTINT];` (the Schlick quintic `f2 = f*f; fres = f2*f2*f`
  — three multiplies, tinted with the hemi sky so silhouettes read as
  material INSIDE the dome); `vignette: poly c0 .. cN;` (THE CUSTOM
  EQUATION — the user's own curve over the normalized screen radius,
  emitted in Horner form, zero pow). Every constant folds in f64 at
  collect, rounds ONCE (the S7 law): ALPHA_SQ = r^4, A2_OVER_PI,
  RIM_*, HEMI_*; the kernels run divides and multiplies only.
* **v86 R1 — the per-archetype row shrinking**: the ABI-8 surface stays
  drop-in (hosts require zero changes) and the module gains the compact
  surface — SphereRow 24 B (the quat is L4-structural-dead, the k's
  S1-collapsed), GlowRow 20 B, 24 B type-specific prep rows (l = -oc and
  the identity rotation inline at the solve), buildCompact /
  prepFrameC / planFrameIntoC / renderTilePackedVecC. The
  order-preserving segregation keeps the tie law and the glow
  accumulation order — **RG-C1 pins the whole compact pipeline
  BYTE-IDENTICAL to the ABI path** (882 tiles x 2 fixtures, full Hit
  planes + stats); RG-C2 pins the row sizes/offsets; the WGSL mirror
  for sphere/glow manifests becomes the compact consumer contract
  (24/20 B rows vs the generic 140 B/prim — the 5.8x GPU storage cut).
* **THE GATES**: RG3-M (397k winner pixels vs the independent f64
  reference, <= 1 LSB, the RG3w3 intermediate-feed doctrine where the
  sharp rational would amplify ulps), RG5-C (buildCompact loudness),
  the wave-4 parser refusals (9 new named cases), the cache law (a
  material edit MISSES — the nodes are in the content-addressed key),
  and the zero-bytes law extended to the wave-4 nodes.
* **present.zig upgraded in step** (the display tail): Blinn^2^k -> the
  rational GGX (token-driven alpha mix), the 2^m rim -> the Schlick
  quintic (rim_gain 1.4 compensates the narrower lobe), the metallic
  spec tint — G-P6's f64 twin mirrors both laws; G-P1/G-P3 isolate the
  rim and recalibrate the outside-ramp instrument to the reference's
  own pixel set (the v86.4 laws lift the dark-side silhouette toward
  bg — a look improvement the v85 threshold no longer measured).
* **THE LEDGER (bench_render_ab, 320 prims, best-of-40)**: static plane
  20480 -> 8640 B (58% cut); prep 24320 -> 7680 B/frame; per-visit
  traffic 124 B -> 48/44 B; GPU storage 140 -> 24/20 B/prim; the
  compact core 1.22x FASTER than the ABI core at byte-identical outputs
  (719 vs 881 ns/mark; the generic 1656). The material kernel costs
  1.76x the plain kernel — the whole look rides ~40 flops + one divide
  per winner pixel, zero pow, zero allocations, zero extra passes.
* **THE FRAMES** (download/): the hero corridor through the v86.4 laws
  (vision-checked: "bright glossy hotspot with bloom", "rim light
  visible on the pillars"), the material kernel's own frame through the
  compact core (GGX hotspots + the custom vignette reading), the
  before/after side-by-side, and the end-to-end game cart frame.

### Verification

- `bash scripts/render_gate.sh`: **ALL GREEN** — RG1-RG7 + RG3w3 +
  RG3-M + RG-C1/C2 + RG5-C + the wave-4 loudness + the cache law + the
  spec gates + test_present (22/22) + the v2 gate + the oracle's 26.
- `bash scripts/render_demo_e2e.sh --skip-tier`: ALL GREEN (rings,
  plane, bridge 45/45, determinism).
- `cargo test --release`: 545 passed / 0 failed.
- `bench_render_ab`: the ledger above (the ratios are the instrument).


## What's new in v85 — PRESENT: the deterministic display tail (analytic coverage AA, closed-form soft shadows, glow-as-light, the filmic ACES + Bayer tail — and the `--ppm` screenshot)

**THE MODULE (runtime/src/present.zig):** the analytic pass ends at a
`Hit[]` plane; the pixels were the host's problem — and the reference
presentation was a floor-lambert + clamp (jaggies, posterized glow
rings, clipped cores, crushed blacks). v85 makes the display tail a
first-class module with the engine's own laws (closed-form,
allocation-free, strict-float, byte-deterministic):

* **Analytic coverage AA** — the pixel ray's distance to the quadric,
  linearized at the closest approach, is EDGE-EXACT for smooth kinds
  (a sphere degenerates to `r - ip` at the rim); boxes use the grazing
  half-chord; capped kinds are gated axially (side OR one cap rim — the
  ungated min was the "black pillars" bug, G-P9). The ramp runs on BOTH
  sides of the silhouette (miss pixels borrow the neighbor's id). No
  multisample, no blur: the anti-aliasing is SOLVED, not sampled.
* **Soft shadows** — the 1D penumbra law (occluder disc vs light disc,
  `occ = clamp((a + b - g)/(2a))`), evaluated at the closest SKELETON
  point for elongated kinds, visibilities folded in id order. ~10 flops
  + one sqrt per occluder per lit pixel.
* **Glow-as-light** — glow prims contribute a local diffuse fill
  (inverse-square-softened): glows stop being backdrops and start
  motivating lighting. The rim KISSES with the fill's tint.
* **Hemi + Lambert + Blinn-2^k + rim** — Blinn at exponent 2^k (k
  squarings: closed-form pow), token-driven gloss (the cold row's
  shading payload: glossy orbs, matte masonry).
* **The filmic tail** — the Narkowicz ACES fit + the 4x4 Bayer dither
  before the 8-bit quantize. Cores roll to white; banding dies.
* **Linear depth fog** on the solid leg.

**THE GATE (runtime/src/test_present.zig, render_gate.sh leg 4a):**
G-P1..G-P9 — the ramp crosses 50% at the analytic edge and matches 4x
supersampling; determinism; the squared-gradient AA metric; the
tonemap/dither laws; the shading vs an independent f64 twin within 1
LSB; the penumbra; the warm-tinted fill; the axial-gate regression.
The bench pins the penumbra footprint (the law must visibly fire).

**THE SCREENSHOT (`runner --ppm FILE`):** any cart's last frame — its
own drawq plane -> the bridge's tiles (the hosts' ABI) ->
`present.frame` -> P6. The engine can finally SHOW you its frames.

**THE REFERENCE LOOK (bench hero640.ppm, the presentScene cart):** a
night corridor — ground, colonnade, three orbs in their glows, crates,
a far beacon — iterated against a vision model to "YES, a shipped
stylized indie title frame" (8.5/10 mood, 8/10 shadows, 9/10 AA). The
look's lessons are now style literals: a -z key (a +z key leaves the
visible hemisphere ambient-only), the rim sign `-(n.vd)`, a halo is
not a lamp.

**Also in v85:** the zig toolchain re-extraction (the std/ root files
were missing — `zig test` was dead), the bench_mosaic_analytic API-drift
fix (binPrim's cam_pos arg), and the id-map debug that found the
axial-gate bug. All previous gates re-run green after the changes.

## What's new in v84 — THE FRONTEND LAYER: many host languages, one LilaFrontIr, one compiler (TypeScript + C# adapters, the 4 Universal Mapping Laws, host-line diagnostics, --emit-lila, and the render synthesis reading a .ts's world)

**THE ARCHITECTURE (docs/FRONTENDS.md):** instead of a per-language
".lila text generator", every host-language frontend is a thin pass that
parses its NATIVE syntax and lowers into ONE shared Rust data structure —
`LilaFrontIr` (compiler/src/front/, 9 modules, 49 inline tests) — which
sits right above `checker::check`. The lowering (front/lower.rs) emits
one-statement-per-line .lila text and runs it through the PRODUCTION
parser, carrying a HOST LINE MAP: a checker or spawn-budget rejection at
emitted line N renders through diag::render_with_files as the exact
`.ts`/`.cs` file, line, and excerpt with a caret — native diagnostics,
not lowered-source soup. `lilac build game.ts` / `lilac build Game.cs`
route through the same door (front::load_source) as .lila; so do watch,
render, forge, aot, and aot-llvm.

**THE 4 UNIVERSAL MAPPING LAWS** (front/laws.rs + the parse-time tables):
LAW 1 state — interfaces/structs of scalar fields become entities;
reference types (class/string/object/closures/null/module-level let) are
rejected with guided errors, and colliding field names mangle to
`Enemy__hp` while `FieldDecl.display` keeps `Enemy.hp` so diagnostics and
LilaInterop never leak the `__`. LAW 2 numbers — fixed/number/float ->
Q24.8, double -> f64, byte..ushort -> u8..u16, long -> i64; `int`/`uint`
are LOUDLY rejected (the engine's narrow ints cap at 16 bits — guidance
offers u16/s16 or i64/u64); Math.* maps onto the deterministic LUT
intrinsics (sin/cos/abs/min/max/floor/ceil/round) while Math.Sqrt/Pow/
random and every wall-clock/RNG/I/O root (DateTime, Date, Random,
console, fetch, …) is BLOCKED at compile time; unknown Math members are
"untracked host math" rejections. LAW 3 collections — FixedArray -> arr,
Pool -> pool, RingQueue/LilaStack -> queue/stack; new List<>(),
Dictionary, array literals and every `new X(...)` heap allocation are
rejected. LAW 4 systems — Update(ref T)/Update()/Draw(in T)/Draw()/Init()
map to FnKind::{UpdateEnt,Update0,DrawEnt,Draw0,Init}; Draw* purity (no
state writes) is enforced directly, with the checker's draw-safety
fixpoint as the transitive backstop.

**THE PROOF CARTS (both compile to real .libyte bytes through the real
pipeline):** demo/front/game.ts (930 B, v18) and demo/front/Game.cs
(1022 B) — the same game as demo/render_world.lila, authored natively.
`lilac front game.ts --emit-lila` prints exactly what the compiler
consumes (86 lines, host-mapped); `lilac render game.ts -o dir` runs the
FULL v80 synthesis from the TS-declared world (same manifest hash, same
cel/sun/fog baking — one structural hash, any language). The end-to-end
gate is an inline test: both fixtures MUST build via compile_source.

**THE NUMBERS:** cargo test 345 lib (+49 over v83's 296 — the frontend
suite), zero regressions; `lilac build` on the fixtures at 0.89 ms/0.80 ms.
diag.rs's render_with_files now checks map IDENTITY (not file count) so
single-host-file Sources get the file-rewriting treatment while
single .lila files keep the legacy plain rendering, byte-identical.


## What's new in v83 — OPT_RENDER v2: THE GAME-SPECIALIZED RENDERER SYNTHESIS (the six-invariant World Analyzer + rules D1-D4 + the structural cache) — and the Staged-B drawq chain fully restored end to end (a sandbox recycle had eaten the v78-v82 deltas; this rebuild recovered every gate to green, then built v2 on top)

**THE RESTORE (measured, every number at or above the v82 record):** the
recycle left the tree at v82-state minus ~150 files (the v76 base zip
re-hydrated incompletely — vm.zig, loader.zig, lila_mosaic.zig, both AOT
backends, ast.rs and the whole web/scripts tail were gone). Recovered
from the zips + the v77 patch + reconstruction from the surviving
consumers' contracts; the two REAL bugs found on the way: (1) the
loader's wire operand-form table lacked 0xE5's u8 slot operand, so every
v18 cart's bitstream desynced right after its first DRAWQ (the same
class the v23.7 TRY fix documented — now with its own comment); (2)
lila_mosaic.frameFromDrawq returned the MARK COUNT where engine.zig's
`!= ERR_OK` check demands ERR_OK-or-negative — every healthy frame
latched a false overflow. The rebuilt chain: `cargo test` 294+184 (the
v82 record was 285+184; +9 are the v2 analyzer/synth gates), the render
gate 47 tests + render_gate.sh ALL GREEN, the oracle's analytic 26/26,
`build_engine.sh --test` all suites, `run_diff.sh --all` PASS 31 FAIL 0,
and the NEW `render_demo_e2e.sh` ALL GREEN (below).

**THE DEMO E2E (the Staged-B proof, end to end):** demo/render_demo.lila
(a real game: 4 capsule beams r=0.75/tok=2.5, 4 box walls r=0.5, 1 glow
spark, cam3 pinhole) drives the plane from its own draw fns; the flood
twin (100 orbs against the 64-row ring) MUST latch and DOES (the runner
exits 4 — "dropped draws are corruption, not degradation"). The e2e's
five legs: RINGS (the latch), PLANE (--dump-drawq, the DQPL format),
BRIDGE (45 tests: the row->spec law BIT-EXACT against buildTable's own
expressions — capsule z0/z1 = -/+2.5 with rb=3.25, box k012 = 1/r with
rb = 0.8660254, the v82 record's own numbers), DETERMINISM (the cart
recompiles and the dump reruns byte-identical), TIER
(build_game.sh --render: the game runs its OWN synthesized mosaic module
with the interp-vs-AOT movies AND the drawq plane dumps byte-identical —
both tiers append through the one lila_drawq leaf). The runner now
FAILS THE RUN on the overflow latch (the documented contract engine.zig
always described).

**THE V2 THESIS (docs/OPT_RENDER.md section 14, the new architecture):**
rendering as a whole-program compilation target. The game DECLARES its
world instead of its drawing —

```
world     { space: iso_2_5d; camera: fixed_angle(35); bounds: 128 96 24; }
entities  { terrain: static_grid(2048); actors: dynamic_sprites(64); vfx: analytic_fields(32); }
lighting  { sun: directional(-4, -8, -3, soft_penumbra); lamps: dynamic_point(4); }
```

— and three new compiler stages derive the renderer: STAGE 1
(render_analyze.rs) extracts the SIX invariants (topology, camera DOF,
mutability partition, exact cardinality bounds, depth-order contract,
light algebra) and hashes them into the STRUCTURAL CACHE KEY (FNV-1a
over exactly the six: a gameplay edit HITs in <1 ms — gate-pinned; a
structural edit re-derives); STAGE 2 (render_synth.rs) applies rules
D1-D4 (topology->traversal: the heightmap column-raycast, the voxel DDA,
the MDI raster over the SoA transforms, the analytic solver REUSED;
static>50%->the load-time bake PASS 0; painter/monotonic-order->the
depth buffer DELETED — the passes never exist; the exact lights + style
DAG->ONE fused epilogue, zero G-buffer, zero post passes); STAGE 3
(render_emit_v2.rs) emits gen_render_plan.zig (comptime-pinned
invariants + @sizeOf/@offsetOf cross-pins against the LIVE drawq.Row
and mosaic SoA), gen_pass_<name>.wgsl per derived pass (naga-validated
IN the compiler — the epilogue kernel carries the REAL constants and
the REAL cel chain, first-match descending; a mid-band never falls
through to a lower threshold), lila_gpu_abi.h (the passes the rules
deleted are ABSENT from the header, not disabled), render_plan.json.

**THE V2 GATE (runtime/src/test_render_v2.zig, render_gate.sh step 4c):**
RG-A the plan's pinned constants ARE the six invariants + the structural
hash is the pinned key; RG-B the fused epilogue's f32 chain (the WGSL
kernel's line-for-line Zig twin) vs mosaic_ref.zig — an INDEPENDENT f64
oracle with hand-written constants — within 1 LSB (<= 0.0039) outside
the boundary windows, ZERO disagreements anywhere, the quantize-boundary
and cel-band-edge windows counted (the v1 RG3 doctrine); RG-C the chain
is pure (bit-stable rerun); RG-D the layout pins hold against the live
rows. The cache law is pinned from both sides: the demo's gameplay edit
HITs, its structural edit (fixed_angle -> free_6dof) MISSes AND flips
D3's verdict (monotonic_axis -> arbitrary_3d — the depth buffer
returns). All 14 green, on every run of the gate.

**THE HONEST LEDGER:** live end to end — the analyzer, the synthesizer,
the structural cache, the fused epilogue (kernel + twin + oracle), the
plan/ABI/JSON emission, the analytic traversal (the v78 module, still
RG1-pinned); scaffolded (constants + loop structure, naga-validated) —
the raycast/dda/mdi/hiz/bake kernels, whose pixel laws ride the proven
kernels the plan names. Promoting each to its own generated kernel is
the wave-5 roadmap, gated the same way. Zero .libyte bytes for any of
it (the gate pins the cart identical with and without the three new
blocks). Saved in git at every milestone from here on.


## What's new in v76 — THE ORACLE'S BOTTLENECK: the C ABI bridge's CPU oracle ran the module's SCALAR packed path while a bit-identical 8-LANE kernel sat in the same file, one store-stride parameter away — `renderTilePackedVec` closes the gap (the vec loop's packed tile store), the oracle rides the production kernel, and the bridge stops wasting 1.25x-2.7x the compute per verification frame

**THE BOTTLENECK (measured before touched, bench_mosaic_abi — the new
bridge bench, this sandbox, best-of-N, ReleaseFast):** a GPU host verifies
its shader by calling `lila_mosaic_render_tile` over every tile — and that
oracle walked every pixel SCALAR, loading the whole 76 B prep row (skip +
reject + solve data fused, two cache lines) once per PIXEL per prim. The
module's production loop (`renderTileVec`, @Vector(8, f32), BIT-IDENTICAL
to the scalar law by the G7 gate) amortizes that row over 8 pixels — but
it only had a FULL-FRAME store (`out[y*cam.w + x]`), and the bridge cannot
use it: the ledger forbids a whole-frame Hit buffer (a 1080p frame is
83 MB; the whole plane is ~330 KB) and the ABI promises row-major PACKED
tile rows. So the v74 bridge fell back to `renderTilePacked` — the scalar
twin — and paid for it on every verification frame: dense-1080p oracle
364.0 ms vs the vec kernel's 122.9 ms (**2.96x waste**), corridor-1080p
1.47x, hero-1080p 1.26x; the full bridge frame (frame + bins + all tiles,
stats on) 468 ms at dense-1080p.

**THE FIX (one store split, zero new math):** the vec renderer is now a
core with the same (origin, stride) parameters the scalar path has always
had (`renderTileVecCore`) — `renderTileVec` is the full-frame view
(origin 0, stride cam.w: the old expression verbatim, existing gates
untouched), and the NEW `renderTilePackedVec` is the packed view (origin
(px0, py0), stride npx: the ABI's row-major tile contract, mirroring
`renderTilePacked`'s relationship to `renderTileCore`). The bridge's
`renderTile` switches to it. Nothing else moves: same list assembly (same
plan, same admission), same validation, same error codes, same 16
exports, ABI stays 8, lila.h untouched (the contract never named the
kernel).

**THE PINNED LAW (outputs did not move by one bit, proven three ways):**
(1) the analytic gate's new G7b — `renderTilePackedVec` ==
`renderTilePacked` == the full-frame scalar reference, byte for byte,
every tile, over the mixed scene + four dense random seeds, at TWO
cameras including 130x99 (partial right/bottom tiles — the npx/npy < TILE
store edge the v75 GPU leg's 200px-wide frame first walked); (2) the ABI
gate's A4 — which now cross-checks the VEC bridge against the module's
SCALAR renderTilePacked through the ABI, the strongest form of the pin;
(3) the GPU gate's MOSAIC leg — the WGSL readback vs the (now vec) oracle
over the whole 38,400-px frame: winner id EXACT (0 diffs) and the SAME
measured worst-cases as the v75 record (t 98 ulps, normals 1.34e-4, glow
rel 1.46e-2 — not one ULP moved).

**THE AFTER (same bench, same sandbox):** dense-1080p oracle 364.0 ->
135.2 ms (**2.7x**), full bridge frame 468 -> 148 ms; corridor-1080p
50.8 -> 33.0 ms (1.5x); hero-1080p 26.5 -> 21.2 ms (1.25x). The oracle
now sits within 0.97-1.10x of the pure vec kernel (the visible residue
is the honest per-tile contract: the O(n) list-assembly walk + bounds
checks), and it BEATS the scalar module arm on every scene — the packed
tile store writes a cache-hot 40 KB buffer where the full-frame store
scatters across 83 MB. The module's own numbers are unchanged
(bench_mosaic_analytic dense-1080p 143.0 ms, vec speedup 3.3x — within
run noise of the v72 record). The wasm twin inherits the kernel with the
same rebuild (one implementation, two tiers): lila.wasm 235,995 ->
272,154 B (+36 KB — the 8-lane path was dead-code-eliminated from wasm
before; a browser host's CPU verification gets the same speedup class,
not measured in this sandbox), wasm_abi 241/241 pins still banked,
lila_version stays 7 (no behavior changed).

**THE FULL BATTERY (restored toolchain: zig 0.16.0 + rust 1.99.1 +
lavapipe ICD re-extracted):** compiler build + unit tests green, 38 engine
suites green (test_mosaic_analytic 26 incl. G7b; test_mosaic_abi 30), AOT
31/31, goldens 109 zero drift, c_host SDK PASS (the mosaic leg on the
fresh battery-built liblila_c), bench linkage + mem probe 2/8/24, GPU gate
ALL TWELVE LEGS PASS on lavapipe, web gate = the documented pre-existing
v66 rot (the gate's own message; PNG-dump knobs retired with the CPU
rasterizer — not this change).


## What's new in v75 — THE GPU CONSUMER LANDS: the MOSAIC analytic feed is drunk by a real GPU API in the gate (the v74 ABI 8 surface, consumed end to end — and the leg found a REAL BRIDGE BUG on its way to green: the wire's kind byte is foreign data, but the bridge's extern enum field TRAPPED the process on an out-of-range byte where lila.h promised -3 'bad-spec')

**THE ICD FIRST (the unblock):** this sandbox has no Vulkan driver, and
the wgpu gate SKIPped every run since v28 — until now. The unprivileged
recipe the gate itself documents: `apt-get download mesa-vulkan-drivers`,
`dpkg-deb -x` into `~/tools/lavapipe/lvp` (no root needed), and
verify_gpu.sh's own ICD resolver picks it up. Result: the wgpu gate ran
ALL TWELVE LEGS in this sandbox for the first time — probe, determinism,
atlas+pgx, textured-3D, skin, shadow, pak, pak2, pak3, clip (all
previously SKIP-shaped claims now measured green), plus the new leg 12.

**THE LEG (--probe-mosaic, verify_gpu.sh leg 12):** a 12-prim 9-kind
host-authored scene (the occluder WALL, a ROTATED box and capsule — the
rotation-rows path, two overlapping GLOWS, the far occluded ellipsoid,
the 200px-wide frame so the last tile column is PARTIAL) through
lila_mosaic_build/frame/tiles/bins; hot/cold/prep + the host-owned CSR
walk lists uploaded (packed into THREE storage buffers — llvmpipe caps
fragment-stage storage at 4; bins | table(35 u32/prim) | output, bitcast
reads); and a WGSL fragment shader that is mosaic.zig's OWN SCALAR PIXEL
LAW ported op-for-op — solveQuad / quadInside / zSlab / solidPick /
tracePrim per kind / shadeNormal, the same fixed expression trees lila.h
documents for embedders. The readback is compared against
lila_mosaic_render_tile — the CPU oracle — over the WHOLE frame,
38400 pixels, ten lanes.

**THE PARITY DOCTRINE (the v27 law, restated for the analytic pass):**
the WINNER ID is pinned EXACT — 0 diffs over 38400 px, the gameplay
surface is perfect — and zq within one 0.25mm quantum (the deterministic
z; a ULP of t may cross one boundary, never more). The float tails run a
few ULP hot on llvmpipe (it contracts FMA; near-tangent solves amplify,
and the glow kernel tail cancels catastrophically in 1-dd*k1), so they
are pinned within tolerances MEASURED on this stack and printed by the
leg every run: t worst 98 ULP (pinned 128), normals worst 1.34e-4
(pinned 1e-3), glow worst 1.46e-2 relative in the tail (pinned 2e-2),
glow-at-zero-sides worst 0.0. Coverage exact, floats documented, never a
mystery epsilon — an IEEE-faithful GPU should reach byte parity, and the
leg prints the measured worst-cases so a different GPU can be judged on
its own numbers.

**THE BUG THE LEG CAUGHT (the honest find, pinned three ways):** the
leg's bad-spec refusal sends kind=99 — lila.h's documented answer is -3
'bad-spec' with the row. The pre-v75 bridge TRAPPED the process
instead: PrimSpec.kind is the ENUM, so an out-of-range byte from foreign
memory is UB to even switch on — and the Zig-side gates construct typed
rows, so the hole was never crossed before a GPU host did. The fix: the
bridge reads the RAW byte before the enum load and answers -3 + the row
(lila_mosaic.zig build()). Pinned by test_mosaic_abi A6b AT THE BYTE
LEVEL (a spec row's kind byte poked to 99 through the ABI), by
mosaic_host.c's foreign-kind refusal, and by the GPU leg's own refusal.
The wasm tier shares the bridge — the browser consumer gets the fix for
free (wasm 235,977 -> 235,995 B, +18; wasm_abi 241/241 still banked).

**THE LIVENESS (the walk's mechanics all fire, proven live):** stats
summed over every tile (the bridge RESETS out_stats per call — a host
summing into one buffer gets the LAST tile only; the leg sums per-tile):
visited 102400, rejected 46995, SKIPPED 17335 (the front-to-back skip
fires on the occluder), glow_adds 18070, solid hits 9701; rotated
winners 2668 px (the rotation rows path), glow-over-solid 7503 px,
glow-only 10473 px, the partial tile column serves 256 rows; two GPU
renders byte-identical; the oracle self-deterministic x2; the hash-blind
red line (engine chain before == after the whole drive) holds.

**THE FULL GATE, POST-LEG:** lilac build+tests ok; 38 engine suites ok;
AOT bit-identity 31/31; goldens 109 zero drift; c_host SDK PASS (with
mosaic_host.c's new foreign-kind refusal); bench linkage + the mem
probe 2/8/24 at abi 8; the wgpu GPU gate ALL TWELVE LEGS PASS on
llvmpipe; wasm 241/241 + the wasm skin's own 29/29; the web editor gate
fails only on the documented pre-existing v66 rot (PNG references,
untouched by this round). Zero compiler bytes; the WGSL shader path
(wgsl.rs + wgslpgo.rs) untouched; engine version stays 28, ABI stays 8
(the fix is inside an existing export's promise). AWF references:
historical comments only.

**WHAT IT DOES NOT CLAIM (honest, as always):** byte parity on
FMA-contracting GPUs (measured-and-documented tolerances instead — the
oracle remains the contract); the VM opcode half (game code authoring
prims directly — the next rung); a WebGL2/editor consumer of the mosaic
feed (the wasm twins are pinned at the ABI level; the browser viewport
still draws the 2D layer); multi-GPU portability numbers (one stack
measured: llvmpipe/LLVM 19.1.7; the leg prints the worst-cases so other
stacks can be held to their own measured numbers).


## What's new in v74 — THE C ABI BRIDGE PROBLEM, CLOSED: the MOSAIC analytic pass is wired to hosts (the module's own Status section read "not wired into the VM or any host ABI — same integration posture AWF had" since v70; the brief: "solve the C ABI bridge problem" — the wire is a HOST-ABI feed built the texmap way: the engine PRODUCES the analytic draw data, the GPU host renders, and every byte crossing the boundary is module-computed and differential-pinned)

**THE SURFACE (lila.h ABI 8 — additive, 16 exports + the wasm twins).**
A GPU host drives the whole analytic layer in four calls + reads:
`lila_mosaic_build(specs, n)` (a C `LilaPrimSpec[]`, 60 B extern rows —
validate + pack, the bounding radius COMPUTED per kind so a caller cannot
lie), then per frame `lila_mosaic_frame(w,h,ut,vt, cam)` → the MARK COUNT,
`lila_mosaic_tiles` → the CSR shape, `lila_mosaic_bins(counts, offsets,
flat)` → the near-to-far walk lists in HOST-OWNED memory. The GPU reads
`hot_ptr` (16 B/prim) + `cold_ptr` (48 B/prim) once per scene and
`prep_ptr` (76 B/prim) once per frame, then evaluates the SAME closed-form
expression tree in its own shader (reject ~8 flops, solve ~45, glow ~12 —
+−×÷√ only, ports to any shading language). CPU-side the same surface
serves `lila_mosaic_render_tile` (the ORACLE — verify the GPU against the
engine's own math, the lila_drawlist_expand doctrine) and
`lila_mosaic_trace`/`normal` (EXACT closed-form raycasts for gameplay —
~45 flops, no acceleration structure beyond the resident table). The wasm
tier mirrors every export as linear-address twins (the v37 tier-parity
doctrine; the browser host carves its CSR in its own linear-memory arena,
the snapshot contract). lila.wasm grows 209,333 → 235,977 B (+12.7%) —
the honest price of the solver being linked into the browser tier.

**THE BRIDGE (runtime/src/lila_mosaic.zig, 500 lines): a PLANE, not an
engine change.** All state lives in module statics OUTSIDE c.mem — never
hashed, never snapshotted, never rolled back (the texmap/drawlist
doctrine); every cart load (lila_init/hot_swap) wipes it; a FAILED build
empties it (rows pack in place, so a mid-table BadSpec would otherwise
leave a franken-table — wipe-first is the honest atomic). The bridge adds
NO MATH: buildTable (row-at-a-time so `lila_mosaic_bad_row` can name the
lie), prepFrame, planFrameInto (NEW: planFrame's allocator-free core —
one counting sort, two callers), buildBinsPlanned, renderTilePacked (NEW:
renderTile's shared core, stride-parameterized — renderTile's full-frame
view is byte-identical to before, G1-G13 re-green), traceWorld,
normalWorld. Memory: exactly the module's documented ledger (resident
128 KB + prep 152 KB + plan 45 KB at the 2K cap, BSS), bins host-owned
content-sized. The extern row layouts (PrimSpec 60 / HotRow 16 / ColdRow
48 / Prep 76 / Hit 40 / Stats 48) are comptime-pinned on the Zig side and
static_assert-ed on the C side. THE 68 B PREP LEDGER LINE WAS STALE:
@sizeOf(Prep) is 76 (the vs-bench's "152 KB prep" was already the real
number) — all ledgers corrected.

**THE GATE (test_mosaic_abi.zig, 9 gates, every build) — the bridge adds
no math, PROVEN:** A1-A3 build/frame/bins outputs are byte-identical to
direct module calls over the 9-kind mixed scene; A4 the oracle equals BOTH
renderTilePacked-on-the-bins-list AND the original renderTile's
full-frame sub-rectangle, on EVERY tile (the packed view is a partition of
the frame — ntx*nty tiles, w*h rows, each exactly once); A5 trace/normal
equal traceWorld/normalWorld over an id×dir lattice (t, detail and the 12
normal bytes); A6 the error contract (ordering, bad ids, caps, cameras,
tile lens, detail codes, bad spec ROWS, count caps, name round-trips);
A7 THE RED LINE — a 30-frame state-hash chain is bit-identical with the
full mosaic pipeline (build+frame+bins+oracle+probes) driven every frame
from frame 5 on; A8 the cart-load wipe; A9 determinism (the whole chain
twice, byte-identical). Plus the C-side proof: mosaic_host.c (the new
verify.sh leg) drives the feed from plain C — layout static-asserts, the
CSR subsequence check (every tile list is a subsequence of the draw
order), two full oracle passes byte-identical, the hand-pin (axial sphere
entry t=9.0, normal −z, detail 0), glow answered BY NAME (-10), and the
red line again. TWO REAL BRIDGE BUGS THE GATE CAUGHT ON ITS WAY TO GREEN:
trace() on a glow prim reached the module's `.glow => unreachable` (glow
is an emission field handled on the pixel path only — the ABI now answers
-10 "glow" loudly instead of crashing), and a failed build left the
plane half-swapped (now wiped, pinned by A6).

**THE VERSION RIPPLE (the pin discipline firing, three times):** the ABI
bump tripped every staleness pin exactly as designed — profile_mem_probe.c
(WANT_ABI 7 → 8: the rig .so probe refused the trio until the pin moved,
its own comment says "every ENGINE_VERSION bump must touch this probe too,
or the battery says so, loudly"), pakprobe.c + rigview_probe.c (their
abi()==7 checks), and the wasm tier's own lila_version counter (6 → 7,
mirrored in wasm_abi_test.mjs — the battery banked 241/241 with the new
pin). The three bench rig .so's (default/big/huge) are recommitted
battery-built at abi 8 / engine 28.

**THE FULL GATE, POST-BRIDGE:** all 38 engine suites green (741 tests,
+30 for the ABI gate); wasm 29/29 (+2 pins: the end-to-end feed, the
hash-blind red line); the c_host SDK proof PASS incl. the mosaic leg;
the AOT bit-identity gate 31/31 over 600 frames; the golden corpus 109
files, zero drift; the mem probe 2/8/24 MB at abi 8; the bench ledger
re-run (hero640 3.08 ms, dense-1080p 144.4 ms, corridor bound 2.06x —
the documented numbers, within noise: the bridge touches no module math).
The wgpu GPU gate SKIPs honestly (no Vulkan ICD in this sandbox). The
web editor gate fails on the DOCUMENTED PRE-EXISTING v66 rot (its native
PNG references need the runner's --dump-png, retired with the CPU
rasterizer at v66 — the gate's own message says "THIS IS THE v66 ROT,
not a transient"; untouched by this round, a separate backlog item).

**WHAT IT DOES NOT CLAIM (honest, as always):** the feed is HOST-AUTHORED
— no VM opcode lets game code emit analytic prims yet (that wire, and the
language surface above it, is future work; the texmap precedent makes the
host-installed plane the doctrine-compatible first wire). The engine
version stays 28 (host surface only); ABI 7 → 8 additive. WGSL shader
path untouched; AWF references: still zero (historical comments only).


## What's new in v71 — QUILL vs THE FIELD, then the comparison-driven improvement round (the brief: "Improve it further (but first compare it to other graphics methods. Compute and memory wise)" — the comparison is a BENCH, not an essay: every family implemented in-repo, on the same scenes, in the same sandbox, scored against QUILL's exact outputs; then the improvements land where the comparison says the waste is)

**THE COMPARISON (bench_quill_vs.zig, ~2100 lines, five arms):** QUILL
vs SDF sphere tracing (naive whole-field + tile-binned march), vs
occupancy/indicator voxel fields (64^3 and 128^3 u16-prim-id grids +
Amanatides-Woo DDA + exact refine), vs triangle MESH rasterization
(24-seg tessellation, 8-lane edge functions, harmonic depth,
perspective-correct normals, crease-duplicated caps), and vs SPLATTING
(splat-major footprints + the measured radix-sort tax). MEASURED, both
axes at once (hero48/dense2048, 640x360 and 1920x1080, best-of-N,
single thread):
- COMPUTE: QUILL hero@1080p 27.5 ms — 3.6x faster than MESH raster,
  19-32x faster than the DDA fields, 28-358x faster than the SDF
  marches. Dense-2K@1080p: 188 ms — 16.6-98.8x faster than every field
  arm (and the naive march needed 1/36 the pixels to even finish).
- MEMORY: QUILL 64 B/prim resident (one cache line) — 4-100x less than
  every alternative at hero scale (MESH 488 KB, DDA 1.5-12 MB); at the
  2K cap, 128 KB total vs MESH's 19.2 MB.
- QUALITY (the part naive benchmarks skip): the SDF march's t carries
  its epsilon (0.4 mm mean, 38 mm max); the DDA field picks the WRONG
  PRIM on 35% of dense hit pixels (one id per voxel loses min-hit under
  overlap); MESH lands at 7 mm mean |dt| and 0.93-3.6 deg mean normal
  error (smooth shading + box edge bands at exactly 90 deg). QUILL is
  exact by construction — the G1 differential pins it.
- THE SORT-FREE DOCTRINE, PROVEN BIT-EXACTLY: the fixed bench's splat
  arm (splat-major, id-order adds, EXACT tangent-cone footprints) is
  BYTE-IDENTICAL to QUILL's ray-major glow walk — additive emission
  composes without the 28 ns/splat sort tax the blended pipeline pays.

**THE IMPROVEMENTS THE COMPARISON BOUGHT (v71, all pinned green):**
- FRONT-TO-BACK SKIP: prep computes t_base = |oc| - rb (a lower bound
  on the prim's visible t); the loop skips prims provably unable to win
  (0.1% slack covers the <5 ulp bound chain with ~3000x headroom;
  glow carries the never-skip sentinel). Dense-2K@1080p: 345 -> 196 ms.
- IDENTITY FAST PATH: prims whose packed rotation rows are EXACTLY
  identity (float-equality data property) skip the 9-flop dir rotation
  (15 vector ops per 8 lanes) — the hero corridor rides it everywhere.
- CONTENT-SIZED BINS: v70's 256/tile cap silently DROPPED glows on
  dense scenes (the vs-bench caught it); admission is now the whole
  table, hosts size to content (buildBinsAlloc).
- PACKED HOT ROWS: the q7.8 transport form (8 B/prim: 3.9 mm center
  grid, rb ceiled — still containing) — the doc's "loader may pack"
  promise, implemented, round-tripped and render-parity gated (G9).
- TIGHT ELLIPSOID BOUND: v70's rb = sqrt(a^2+b^2+c^2) was r*sqrt(3)
  for spheres — 73% too fat; the support of an ellipsoid is its
  longest semi-axis. Tile ranges and reject spheres shrank accordingly
  (hero visited/px 2.5 -> 2.3, dense-1080p 82.9 -> 80.1).

**TWO ENGINE BUGS THE COMPARISON CAUGHT (the discipline working):**
the binning slack multiplied the LOWER cone bounds by 1.001 too —
which SHRINKS the interval whenever a lower bound is positive (bug #1,
one firing pixel in 230,400 losing a 9.7e-7 glow term on a razor
sphere); the first repair DIVIDED — which shrinks it whenever a lower
bound is negative (bug #2, one pixel in 2.07 M at dense-1080p). Each
was a single-ulp glow diff in the vs-bench, autopsied to the missing
contributor, and reduced to geometry. The shipped slack is
sign-independent (lo - |lo|*eps - abs, hi + |hi|*eps + abs) and the
new G10 gate constructs tile-boundary image-edge razors ANALYTICALLY
(f64 conic-extreme oracle, both signs, both axes) — a sampling battery
cannot be trusted with a hole that only opens within 0.1% of a tile
boundary. Three bench VALIDITY bugs were also fixed on the way
(screen-linear mesh depth -> harmonic; shared cap rims -> crease
verts; heuristic splat bbox -> exact tangent cone) — the first run
misreported MESH normals by 27.7 deg that were really 0.93.

**THE GATE (test_quill, 19 tests, every build):** G1-G7 as before, plus
G8 (the skip is byte-invisible and actually fires, vs an independent
public-API no-skip reference), G9 (packed rows round-trip + parity),
G10 (the slack-direction razors, both signs, analytic). 281 engine
tests green total; bench_quill + bench_quill_vs re-run for the ledger.


## What's new in v70 — QUILL replaces AWF: the analytic layer stops marching and starts SOLVING (the author's brief: "very low memory usage and very low compute usage … you can combine multiple methods"; the corridor-frontier march — trace + snap walk + 12-iteration bisection per hit, plus the per-tile frontier/chunk arena that scheduled it — is DELETED, and in its slot stands a closed-form hybrid: quadric solids + slab boxes + conic discs + kernel glow, each ray-solved as a FIXED expression tree in O(1) per primitive — no march, no frontier, no iteration, no field evaluation — with an 8-lane pixel-batched SIMD path that is BYTE-IDENTICAL to the scalar path, pinned by a new gate)

**THE METHOD (one idea from each family the author named, each earning
its bytes):**
- ALGEBRAIC SURFACES/QUADRICS — ellipsoid, (elliptical, capped)
  cylinder, cone, paraboloid, one-sheet hyperboloid; ray-vs-kind is a
  quadratic in t, roots by the numerically stable Kahan pairing
  (q = -(h + copysign(sqrt(disc), h)); roots q/A and C/q — near-tangent
  rays keep full precision, pinned by the 1e-4:1e4 cancellation unit
  test). BOX = the degenerate quadric (3 slabs, oriented, unit-cube
  reciprocal trick). Normals are ANALYTIC GRADIENTS — no 4-tap.
- VECTOR GRAPHICS/CONICS — the DISC: a flat ellipse as a plane solve +
  2D conic inside test at exact dyadic coordinates (the coverage
  primitive; a sphere's perspective image IS a conic).
- GAUSSIAN SPLATTING — the GLOW: a compact C1 polynomial kernel at the
  ray's closest approach, additive and commutative so it composes
  SORT-FREE (the starfield doctrine), and transcendental-free (no exp,
  no atan) so the definition itself is bit-exact.
- OCCUPANCY/INDICATOR — in ray space: a solid IS a t-interval
  (quadric inside-set ∩ slab); the pixel keeps the min entry,
  z-buffer style; inside-at-start sees the EXIT (honest solid
  semantics).
- THE RASTERIZER'S OWN STRUCTURE — 32x32-tile binning, counting-sort
  CSR, id-sorted, zero statics, with an EXACT tangent-cone bound: the
  sphere's image u-extreme is exactly the 2D tangent from the origin to
  the sphere's x-z CROSS-SECTION CIRCLE (the tangent-plane condition
  reduces to the same equation) — asymmetric, tight, and 0.1%-slacked
  so platform asin/atan2 ulp noise can never flip a tile index.

**THREE REAL BUGS THE NEW GATE CAUGHT ON ITS WAY TO GREEN** (the
discipline working as designed — each is a case the old corpus never
exercised):
1. A<0 IS REAL: a near-axial ray into a tapering cone inverts the
   quadratic — the roots bound the gap between the DOUBLE surface's
   two nappes and the inside-set is the COMPLEMENT, up to TWO disjoint
   solid branches (the visible slice was [cap, side] = [9.0, 9.374],
   not the root interval). Fixed by the general inside-set law
   (quadInside + solidPick) — which also fixed looking-down-a-tube
   (A<0, disc<0: inside EVERYWHERE, the CAP is the surface).
2. The hyperboloid's cap normals were missing from shadeNormal (the
   G2 asymptote pin caught the diagonal-gradient-vs-flat-cap lie).
3. The SIMD min-hit compare treated the MISS marker (-inf) as a
   winning t — a later prim's miss wiped earlier hits until the update
   was masked with a real-hit predicate (G7's byte-compare found it;
   the scalar path had been safe by its `if (tracePrim()) |tr|` guard).
   Also caught in review before any run: the prepFrame rotation stored
   R's rows where R^T's rows were used (the transpose swaps the
   off-diagonal w-signs) — the rotated-prim differential pins it.

**MEASURED (bench_quill, ReleaseFast, single thread, this sandbox):**
hero48@1080p 27.7 ms (SIMD 1.8x over scalar, binning 8.3x over the
unbinned walk); dense-2048@1080p 345 ms (SIMD 4.6x, binning 30.8x);
0.3-1.1 ns per (pixel, prim) visit. For the record: the retired AWF's
"4.0 ms refine + ~2 ms trace" was an 8-CORE estimate (its own G8 math
is ~200+ cycles per hit pixel, single-thread ~40+ ms); QUILL's 27.7 ms
is single-thread over ALL 2.07 M pixels with embarrassingly-parallel
tiles. MEMORY: 64 B/prim resident (hot 16 + cold 48 = one cache line)
— 128 KB at the 2K cap, 3 KB at hero scale — plus ONE 68 B/prim
per-frame prep buffer and the host-owned bins; no frontier, no chunk
arena, no per-worker scratch, no derived state that outlives the frame.

**THE GATE (test_quill, 16 tests, every build):** G1 the differential
vs an independent oracle (its own sandwich-product rotation and
per-kind implicits, sampling + boolean bisection; 768-ray lattice; t,
id and glow channels; fine-scan arbitration for sub-step features —
quill was RIGHT both times it fired); G2 hand-derived exact pins
(caps, rim dyadics, the hyperboloid asymptote's A==0 linear path
entering through the z0 cap at t=5.0 exactly); G3 determinism
(byte-identical double render); G4 the bins conservativeness battery
(24 seeded-random edge-on/straddling spheres brute-force-checked over
all 1024 tile rays — the test that would have caught AWF's 14-point
AABB hole); G5 normals vs finite differences; G6 near-tangent numerics;
G7 the SIMD path byte-identical to scalar over the mixed scene + four
dense random scenes. AWF's own files (awf.zig, test_awf.zig,
bench_awf.zig, docs/AWF.md, the two measurement harnesses) are GONE —
nuked per the author's instruction; the WGSL shader path
(compiler/src/opt/wgsl.rs, forge/wgslpgo.rs, opt/sdf.rs) is UNTOUCHED.
Full design + ledger + honest non-claims: docs/QUILL.md.

## What's new in v69 — the MAJOR REFORMS round (the author's brief: "Go further — AND DO ACTUALLY MAJOR REFORMS? You can shift the concept to be better. Just do anything"; three structural reforms, each with the full proof discipline: the wasm ships 59% SMALLER (504,113 -> 209,333 B — the entire 299,664-byte .data segment of sentinel fills is GONE, provably dead weight the engine was shipping in every browser download), the interpreter gains decode-time SUPEROPERATOR FUSION (16 measured opcode pairs fused into single decoded ops, -1..-6% whole-cart wall time, bit-identical by three new differentials + debugger-exactness tests), and the softfloat insurance RETIRES from the shipped engine (the toaster portability concept dies with the CPU rasterizer's law: the deployment set IS the deployment set; softfloat.zig becomes a TEST-ONLY oracle, the float_native knob is deleted, a non-IEEE target is a loud PORT not a silent fallback) — every movie, WAV, golden, state hash and AOT differential is BYTE-IDENTICAL across all three reforms)

**REFORM 1 — ZERO IS THE ONLY SHIPPED INITIALIZER (wasm -58.5%).**
The discovery, made by parsing the wasm's data segments: of the module's
504,113 B, 299,664 B (59.3%) was ONE .data segment that run-length-decoded
to 512,512 then 299,008 bytes of pure 0xFFFFFFFF/0xFFFF sentinel fill —
information content 328 B (zlib). Every source of it was traced and each
fill was PROVABLY DEAD weight:
  - spatial.zig heads/tails (2 x 131,072 B of [-1] fill): every read
    happens after the scan's own `@memset(heads[0..ncells], -1)` —
    runScan AND runScanMerged clear the used prefix before building;
    the static fill never survived to a reader.
  - spatial.zig next (2,048 B): every read indexes a slot the same scan
    inserted (inserts write next[b] = -1; chains only reference in-grid
    slots).
  - spatial.zig mnext (30,720 B): the module's own proof comment already
    stated no reachable entry is read before the merged build writes it.
  - core.zig tbl_wide_fns (4,096 B of 0xFFFF): tblWideLookup's binary
    search spans [0, n), tblWideInsert shifts within [0, n) — entries at
    or past n are unreachable; tblWideReset drops its full-array sentinel
    re-fill for the same reason (counts-only now).
  - core.zig name_ent/tf/fn/pool/pf/dict (2,144 B of 0xFFFF): every
    nameCopy read is n_*-bounded before the array access. The sentinel
    moved to the LOADER — namesReset() writes 0xFFFF into [0..n_*) on
    every load (bounded, once), which also closes a latent leak the
    static fill hid: on hot-swap, an id whose new-cart name did not fit
    NAMES_BYTES used to keep the PREVIOUS cart's offset (stale label);
    it now answers "no name", the same as a first load.
Result: the wasm's .data is 656 B (was 299,664) — every remaining byte
is a value a first frame reads (the frozen LUTs stay in .rodata; the
game_w/h defaults, pool field widths and the arr sentinel bytes stay).
The native runner sheds 283,560 B of file (thread-local .tdata is
file-backed there: heads/tails/next were 264 KB of literal -1s).
Zero behavior change: 23-cart movie corpus byte-identical, 6-cart WAV
corpus byte-identical, 107-file golden seal zero drift, editor flow
13/13 on the new module, AOT differential 30/30.

**REFORM 2 — DECODE-TIME SUPEROPERATOR FUSION (the interpreter's
peephole).** The v23.9 pre-decoded cache made the fetch one struct load;
v69 makes the DISPATCH one switch for two instructions. The pair
distribution over the whole 23-cart corpus was MEASURED first (a throwaway
pairstat harness, static frequency): the stream is fixed-point expression
micro-sequences — RAND_MAX+I2F 8.6% of adjacent pairs, I2F+push 9.0%,
push+ALU ~25%, ALU+push ~20%. The top 16 pairs fuse:
  - Fused opcodes live ONLY in code_dec (0xF0..0xFF, above the wire's
    0xE4 top — a comptime guard pins the wire below FUSE0). The byte
    stream, the legacy fetch, the AOT bridge and the disassembler all
    see the original ops; a fused op reaching dispatch() is a loud panic.
  - decodeCode(fuse) decodes every slot VERBATIM first (slot i+1 keeps
    its raw decode as the jump-into-the-middle landing pad), then a
    non-overlapping peephole replaces slot i's op with FUSE0+k, packing
    the second instr's operands into the pair-inert fields (c = a2,
    extra = b2 — no fused op reads the wire's extra-words offset).
  - Each stepFast arm is EXACTLY the two shared inline handler bodies
    run back-to-back (the same fns dispatch calls — the paths cannot
    drift), then pc advances by two. RAND_MAX was lifted to the shared
    hRandMax form for the same single-source-of-truth law.
  - DEBUGGER EXACTNESS: breakpoints are (fn_idx, pc) per instruction and
    a fused op would skip the interior pc's check — so recompute_hook
    (the single choke point every arm/clear/trace-callback already
    funnels through) re-decodes UNFUSED while any hook is armed and
    re-fuses when the last one disarms; the loader fuses only when no
    hook is pre-armed. Both decodes are the same bytes with only the
    peephole differing.
  - MEASURED (median wall time, N=11, 8000 frames, --decode-unfused as
    the A/B): bench19 -6%, voidrunner -3%, showcase -1% — honest numbers
    bounded by each cart's VM share of frame time (the interpreter is
    one cost among several; the fusion removes a full step — fetch,
    bounds check, hook check, arming check, dispatch, pc store — for
    every fused pair, 8-26% of slots / 16-51% of static instructions
    per cart).
  - THREE NEW DIFFERENTIALS in test_predecode: fusion SHAPE (every fused
    slot is a real pair match with exact packing and an intact landing
    pad), fused == unfused (two cache-armed runs differing only in the
    peephole must hash identically), and debugger exactness (interior
    breakpoints of fused pairs FIRE, arming leaves zero fused ops,
    disarming restores exactly the same fusion, and the debugged
    timeline hashes like the free run). The existing fast==legacy
    differentials now run fused by construction.

**REFORM 3 — THE SOFTFLOAT RETIRES (the toaster insurance dies).**
ffast.zig's own header made the case since v23.8: the softfloat was
"insurance against platforms that do not exist in the deployment set —
and it costs 10-50x per op". v66 killed the CPU rasterizer on the same
law ("the minimum should be integrated graphics these days"). v69
finishes the thought:
  - softfloat.zig (1,276 lines) is now a TEST-ONLY ORACLE — imported by
    test_ffast.zig and test_f32.zig alone, outside every shipped import
    graph (the exact role awf.zig has held since v68). The differential
    proof SURVIVES unchanged: ffast vs softfloat over millions of
    random patterns + the corner lattice, re-run every build.
  - ffast.zig is the ONE float surface: the native paths verbatim, plus
    the two boundary conversions with no hardware instruction (f32 ->
    Q24.8 RNE, f64 -> Q24.8 RNE) moved in verbatim as pure integer math.
  - The float_native=0 profile knob is DELETED (KNOBS list, all profile
    presets, the generator line, SPEC.md). A target outside the hard-
    IEEE set (x86-64 SSE2 / aarch64 / wasm32/64) now fails the BUILD
    with a comptime wall that says what to do (restore the oracle as
    the live path — a PORT, not a knob flip). core.zig's SQRT_NATIVE
    gate drops its knob term for the same reason.

**REFORM 3.5 — THE ORDERING PROOF (the review's one open question, closed
empirically).** The external review of the softfloat retirement asked the
precise question the v69 message had not stated: "does ffast preserve float
op ORDERING — or is it fast-math?" If ffast allowed reassociation, the
differential gate could pass on a corpus that happens to agree under both
orderings and diverge on one player's AMD card. The answer, now PROVEN at
three layers:

  - STRUCTURAL: every float opcode in the VM dispatches to ONE ffast call
    (stack machine, source order — no peephole fusion across float ops);
    both AOT backends lower every float op to an OPAQUE CALL
    (`lila_f32_add(a, b)` / `call i32 @lila_f32_add(...)`) — the generated
    lila_aot.c contains ZERO float expressions (grep-verified) and the
    generated .ll contains ZERO float instructions and ZERO fast-math
    flags (no fast/nnan/ninf/nsz/arcp/contract/afn/reassoc), so no host
    compiler flag (gcc -O2, zig cc -O2) can reassociate or contract them;
    the LILA compiler itself does ZERO compile-time float arithmetic
    (literals ride as bit patterns; F32Lit negation is a sign-bit flip);
    ffast contains no `@setFloatMode(.optimized)` and no `@mulAdd` (FMA
    is not expressible in it).
  - OP-LEVEL (pre-existing): test_ffast's millions of mixed-scale
    patterns + corner lattice, ffast vs the softfloat oracle.
  - CART-LEVEL (NEW — the review's requested shape): the adversarial
    cart demo/test_fassoc_fixture.lila + suite test_fassoc.zig. Every
    probe is constructed so a different order, a contraction, a flush,
    or an identity fold yields DIFFERENT BITS: (A+B)+C vs A+(B+C) with
    A=2^24 differ by 2.0 (0x4B800000 vs 0x4B800001); x*y+z on a
    contraction-sensitive triple (two-step 0x467862CC vs fused
    0x467862CB — the fused bits are what a real -ffp-contract=fast
    codegen computes, derived by exact rational arithmetic in
    scripts/fassoc_constants.py); a 4-term dot; the 2^-149 subnormal
    chain (an FTZ/DAZ host computes zeros — the honest caveat is now a
    tripwire); x-x on inf, x/x on inf, 0*NaN, -0+0 (the four classic
    fast-math identity folds, all IEEE violations); the f64 pair
    (2^53 chain + contraction triple + inf-inf); an 11-bit comparison
    lattice that folds to exactly 2041. The suite replays every
    expression op-by-op through the softfloat oracle IN SOURCE ORDER and
    requires bit-identity with the engine's stored globals — plus a
    SENSITIVITY assertion (the oracle's two association orders MUST
    differ, or the probe set is vacuous). The cart joined run_diff.sh:
    interpreter vs AOT C vs AOT LLVM, 600 frames, per-frame state-hash
    bit-identity — the shipping path, not the unit-test path.

**FOUND ROT (out of scope, diagnosed + documented): verify_web.sh's native
reference leg died at v66 and nobody noticed until now.** This session's
sandbox is the first since v66 WITH chromium, so the web gate actually ran —
and fails at its first `gen_ref` ("frame_0000.png missing"): v66 retired the
runner's PNG dump and the --gamma/--sky/--dither/--vignette fb knobs, but
verify_web.sh still generates its full-frame native references THROUGH that
retired surface. Machines without chromium SKIP the gate honestly, which is
exactly how the rot shipped unnoticed for three versions. Proven
pre-existing: the v69 tree with this session's changes stashed fails
identically. The failure now carries the diagnosis inline and the section
header documents the fix path: a DERIVED full-frame replica as the reference
generator (probe_web_calc.py already models every pixel primitive — put_px,
starfield, checker, sky, vignette, the draw3d projection, the gamma LUT pair
— but only as point probes; the missing piece is the composition rasterizer:
draw order + span + edge + clip, the retired CPU raster's logic). The gate
stays red-by-rot on chromium machines rather than being quietly weakened
into a skip — the honest-queue item is REAL and named.

**THE NUMBERS.** wasm 504,113 -> 209,333 B (-294,780, -58.5%); runner
6,755,864 -> 6,472,304 B (-283,560); interpreter wall time -1..-6% by
cart (bench19 -6% at 8000 frames); zero cart bytes, zero wire bytes,
zero golden bytes — 23-cart movie corpus, 6-cart WAV corpus, 107-file
golden seal, editor flow 13/13, AOT differential 30/30 (C + LLVM),
C-ABI SDK PASS. New dev surface: `runner --decode-unfused` (the A/B and
debugger-parity flag) and scripts/ab_fusion.sh (the A/B harness).

## What's new in v68 — the AWF second round: the analytic layer made LIGHTWEIGHT for real (the author's brief: "you can edit the AWF to be more lightweight (I think the implementation could be improved)"; the whole pass is measured, not promised: skip loop 1.93 -> 1.61 ns/entry at the 2K cap (-20%), refine 18 -> 12 halvings (-33% per hit), resident table 112 -> 80 KB, the designed pass-1/2 scratch 100 MB -> ~51 KB per worker, binning statics 1 MB -> zero — and the differential gate now proves bit-exactness over ALL FOUR primitive kinds; runner + wasm are BYTE-IDENTICAL (AWF lives outside their import graph — the hashes prove no cart, movie, WAV or golden byte can move))

**THE PRIMITIVE TABLE, SPLIT HOT/COLD (SoA).** The v65/v66 table was a
56-byte AoS row (5 x f32 bounds + kind + [8]params) — the skip loop, the
layer's hottest code (one pass per tile list per field eval), walked a
56-byte stride to read 16 bytes. v68 splits it:
- HotRow = {cx, cy, cz, rrel} 4 x f32, 16 B — every byte the skip test
  reads. The compiler now auto-vectorizes the delta math (packed
  subps/mulps, cx,cy in one 8-byte load — visible in the disassembly).
- ColdRow = {kind, lip, [4]params} 24 B — formula coefficients, touched
  only when a primitive SURVIVES the skip test (or by the per-frame
  frontier build). params is [4] (the 8-slot form never used more than
  4; torus needs 4, every other kind 1).
- 40 B/prim resident, 80 KB at the 2K cap (was 56 B / 112 KB, -29%);
  the skip loop streams 16 B/entry (was 56, -71%).
- params[8] -> [4] and the spec/row split change the module's pub types
  (PrimTable/Prim/PrimSpec) — no in-tree consumer exists outside
  test_awf (the layer is host-facing); nothing else imports awf.zig.

**QUANTIZATION, IMPLEMENTED AND MEASURED AWAY (the honest finding).**
docs/AWF.md Fix 3 promised a 5 B/prim quantized table since v65. v68
implemented it (i16 fixed-point rows at a table-wide power-of-two scale,
ceil-rounded rrel, exact deterministic dequant) — and the bench REJECTED
it: 4 int->float converts + 4 scale multiplies per list entry cost +30%
of the skip loop (1.89 -> 2.42 ns/entry, scene B) because the loop is
op-bound, not bandwidth-bound. The finding is documented in the module
header and AWF.md; quantization remains the right move for the
SERIALIZED table (a loader may store 8 B rows and expand at load,
exactly and deterministically) — the resident path stays float.

**THE SKIP TEST, SQUARED (sqrt-free, one compare).** The skip rule was
`lb = sqrt(dx^2+dy^2+dz^2) - rrel; skip iff lb > s + k` — a sqrt per
list entry, skipped or not (it ran n+survivors times per eval). The
squared form: rhs = s + k + rrel; skip iff dist^2 > rhs^2 when rhs >= 0,
always when rhs < 0 — and the two cases fold into ONE compare via
copysign(rhs*rhs, rhs), a negative guard exactly when rhs < 0 (proof in
the code: d2 >= 0 always, and the rhs == 0 / d2 == 0 edge still
evaluates, -0.0 comparing equal to +0.0). Decisions are identical to
the linear form in every case — the seed s = 1e30 squares to +inf, so
the first entry is never skipped, exactly as before. Measured on the
same points: V1(sqrt form) == V2(squared) bit-identical on 4096/4096
sampled points, both scenes. Field evals also REUSE the skip path's
deltas and d2 (the old fieldOne recomputed them per formula).

**THE FRONTIER, CSR (the 100 MB static grid is gone).** Every Chunk
embedded a full [256]u16 contributor array: 528 B/chunk, 49.5 KB per
tile frontier, and the Frontier struct held 2048 of them — ~100 MB of
designed per-worker statics. v68: chunk lists are SLICES into one
per-tile arena (counting-sort CSR). Chunk 528 -> 32 B; TileFrontier
49.5 -> 3.0 KB; the pass-1/2 scratch is ONE reused per-worker buffer
(3 KB frontier + a 48 KB arena cap = AWF_STORE_CAP, the exact
worst-case admission of the old form — behavior with a full-size arena
is identical by construction). buildFrontier also gained a
monotonic-prefix contributor scan (intervals sorted by s0; the chunk
cursor only advances — O(m + admits) instead of O(chunks x m)), and
marchGroup's chunk-discard chord + chunk-exit bound are hoisted out of
the 8-lane round loop (loop-invariant CSE, same values).

**THE BINNING, COUNTING SORT (zero statics, zero indirect calls).**
binPrim took a mark-callback (an indirect call per covered tile, host
globals to route it) and had a LATENT PANIC: a fully-behind-camera prim
left umin/vmin at their 1e30 seeds and the @intFromFloat of the tile
math overflowed (unreachable with the old test scene — binPrim had no
test at all). v68: binPrim returns ?TileRange (clipped, inclusive; null
for behind-camera/off-screen — the overflow is impossible by
construction), and the Bins helper owns pass 0 as counting sort:
count sweep, prefix sum, fill sweep in ascending prim id (per-tile
lists are id-sorted by construction — the canonical protocol's list
contract), per-tile admission still capped at AWF_MAX_LIST. The
2048x[256]u16 static grid (1 MB) is replaced by three host-owned
slices (counts, offsets, content-sized flat) — the module itself now
allocates NOTHING.

**THE REFINE SCHEDULE, 18 -> 12.** The snap walk's bracket is
step-width by construction (0.5156 m), so 11 halvings reach the 0.25 mm
epsilon exactly; 12 ships one halving of margin (63 um << eps). The 18
constant covered a whole-span bracket the snap walk never produces
(docs/AWF.md said so since v65: "ships until a wire change is free" —
no golden wires AWF, and the differential gate uses the same constant
on both sides, so G3 holds for any value). -33% refine evals per hit;
the G8 frame math moves 6.0 -> 4.0 ms at the hero density.

**THE GATE, STRENGTHENED.** test_awf now runs the G3/G4 differential
over ALL FOUR primitive kinds at once (the hero spheres + thin pair,
plus a wobbled torus, a multi-crossing gyroid sheet and the trefoil
tube in the same tile frustum — 8 prims, corridors merged, all through
the SoA table + CSR frontier + new schedule); the skip-identity suite
also checks the eval COUNT through both paths; the gyroid clip is
asserted BIT-EXACT against the table's own rrel (not approximately);
and a new Bins suite pins the counting sort (prefix sums tight, lists
id-sorted, every (tile, prim) mark matches binPrim's range, caps hold,
behind-camera/off-screen prims carry no range). 4 suites, all green.

**NEW: bench_awf.zig** — the lightweight A/B bench: the v66 skip-loop
shape (AoS f32 + sqrt + recompute) vs the SoA table vs the v68
canonical on identical data and schedules, two scenes (hero-density
mixed kinds — field-dominated, parity expected; 2K-cap
skip-dominated — the skip rule's home turf), point-by-point
bit-identity between the sqrt and squared forms, survivors/eval, the
refine arithmetic, and the whole footprint ledger.

**VERIFICATION:**
- Gate: **37/37 suites green** (test_awf 4/4; every other suite
  untouched by construction — nothing outside test_awf imports awf.zig).
- runner + wasm REBUILT after the edits and byte-compared:
  runner sha256 f9565b7e49aac70d9515d43a73d28525b4277f7611a82cca4d7e3b21251d7961
  (6,755,864 B), wasm e1cf2061d1c181e4232c1f16310940ef0a6a54d0843392359f3e5c9b6e68dc34
  (504,113 B) — both IDENTICAL to the v67 artifacts. The binaries that
  produce movies/WAVs/goldens did not change by one bit, so every
  replay hash and the golden corpus are unchanged by construction.
- bench_awf (this machine, ReleaseFast, 3-rep min): scene B (2048
  prims/list, 78 survivors/eval) v66 shape 1.93 ns/entry -> SoA 1.57 ->
  v68 1.61 (1.20x vs v66; within noise of the pure-layout variant);
  scene A (hero density, field-dominated) parity 1.00x — no regression
  where the field formulas dominate.
- Footprint (arithmetic, printed by the bench): resident table
  112 -> 80 KB at cap; chunk 528 -> 32 B; tile frontier 49.5 -> 3.0 KB;
  per-worker pass-1/2 scratch 100 MB grid -> 3 KB + 48 KB arena;
  pass-0 lists 1 MB static grid -> three host slices, zero statics.
- docs/AWF.md updated to the v68 reality (pass 0/1 structure, Fix 3
  rewritten around the measured quantization finding, G2/G8 numbers,
  integration map + bench).

## What's new in v67 — MOSAIC gets FASTER, not just smaller: the one-goal pass over the surviving GPU-feed producers (the author's standing brief: "super lightweight, compute AND memory wise — just focus on this completely"; the CPU path is already gone, so this session went INSIDE the graphics that remains: the stream write path, the painter's sort, the text raster vocabulary lookup, and the C-host batch feed; every output byte is IDENTICAL — movies, WAVs, goldens, 30-cart differential, and a new legacy-differential test all prove it; measured: runner text −32,048 B + bss −465,648 B vs v66, wasm −8,026 B (−1.6%), demo19's global draw −65%, showcase draw −19%, painter's-sort worst case −69%, C-host 6000-vert batch rebuild −54%)

**STREAM WRITE PATH, REPACKED (render.zig).** appendVert wrote a 14-byte
vertex as SIX accessor calls (4x u16 + u32 + u16), each carrying its own
markRange page-mark, and re-read + re-wrote the stream COUNT word for
every vertex — 2 of ~8 memory ops per vert were pure cursor traffic.
Two changes, same bytes:
- **writeVertAt**: the vert packs into ONE u64 (x|y<<16|u<<32|v<<48) +
  u32 rgba + u16 tok — 3 little-endian stores + ONE markRange over the
  whole 14B span (the span marks the identical page set the six
  per-field calls marked). Field order and every bit are unchanged.
- **StreamBatch** (`begin`/`vert`/`close`): the hot loops (drawSprite's
  vertex walk, the starfield, the font quads, and ALL of render3d's
  emit paths) read the count once, walk a LOCAL cursor with the same
  per-vertex budget check and drop accounting, and sync the count word
  at close — which skips the write entirely when nothing was appended.
  The batch owns its window: every call site closes before any
  streamCount() reader (incl. draw3dit's capture check).
- **glyphOf**: the 4x5 font resolved each character by LINEAR-SCANNING
  the 41-entry glyph table, per glyph, per char, per frame — now a
  comptime 95-entry direct-map index (+96 B for O(1)).
Measured (bench_mosaic, same input): starfield 489→422 ns (−14%),
12-char text 911→372 ns (−59%), 100 sprite draws 2363→2148 ns (−9%).

**THE PAINTER'S SORT, ADAPTIVE (render3d.zig).** The stable insertion
sort was O(n + inversions): up to ~32K moves for a 256-tri draw whose
depths arrive near-to-far — the common camera sweep. Three tiers, each
producing the IDENTICAL stable order (a stable sort's output is the
unique stable order for its key — the emitted stream bytes cannot tell
which tier ran):
  1. n < 64 — insertion (lowest constant; most draws), unchanged.
  2. already far-first — an O(n) scan, done (the persistent-scene case:
     frame N's painter order is frame N-1's, slightly perturbed).
  3. otherwise — LSD radix on k = ~bits(depth) (ascending-stable on k
     IS descending-stable on depth), 4 byte-planes, skipping any plane
     that is uniform across the frame (a one-bucket counting sort is
     the identity). Ping-pong scratch: 1.5 KB bss.
Measured (256 keys): worst case (far sweep) 18,967→5,795 ns (−69%),
scrambled 9,014→5,784 ns (−36%), already-ordered ~free. The sort's
permutation equality is directly A/B-verified (bench_mosaic
sort_orders_match) and pinned end-to-end by the movies + goldens.

**THE C-HOST BATCH FEED, COMPACTED (hostopt.zig).** The counting sort
behind lila_stream_batches histogrammed the ENTIRE 16-bit token space:
two [65536]u32 arrays = **512 KB of statics** plus a **256 KB memset on
every rebuild** — every frame a C host rendered. Tokens actually
present are bounded by MAX_BATCHES, so the histogram is now an
open-addressed map (8192 slots: u16 key + u16 batch + u8 occupancy +
per-batch cursors ≈ 56 KB), cleared by walking its own inserted slots
(≤ n_batches byte clears — no bulk memset). Every probe checks
occupancy BEFORE comparing keys, so stale keys in unused slots can
never hijack a lookup; a one-time seed zeroes the map at first use.
**−456 KB statics, −54% rebuild (176.6→81.5 µs at 6000 verts).** The
scatter's 14-byte hand loop is one @memcpy. Because this feed is NOT
hashed (no movie can pin it), the rewrite carries a DIFFERENTIAL TEST
in-suite: the retired 65536-slot algorithm, verbatim, runs against the
compact map on the same streams — mixed tokens, single token, per-vert
tokens, sparse high tokens, empty — batches and sorted bytes compared
exactly (hostopt joins the permanent gate list for it: 35 suites).

**VERIFICATION (everything byte-identical):**
- demo19 (300 frames) + showcase/cinematic (600 frames): movie .lir AND
  .wav BYTE-IDENTICAL to the v66 runner (cmp clean, both carts).
- Golden corpus seal: 107 files, zero drift (the hashed stream bytes
  never moved).
- `run_diff.sh --all`: PASS 30 / FAIL 0 — every cart bit-identical
  through the C and LLVM AOT backends.
- Gate: **35 suites green** (34 + the new hostopt differential),
  incl. test_v27drawlist's expansion oracle, test_v32draw3dit, and the
  revived test_awf (AWF itself: zero bytes touched this session).
- bench_mosaic oracle: stream bytes + drop counts + drawlist captures
  hashed across every path (draw3d/draw3di/draw3dit/wireframe/clip/
  budget-drop/batches) — stable across the whole session.
- Runner: text 1,106,296 → 1,074,248 (−32,048 B), bss 76,076,008 →
  75,610,360 (−465,648 B), file 7,103,192 → 6,755,864 (−347 KB, −4.9%).
  wasm: 512,139 → 504,113 B (−8,026 B, −1.6%).
- Whole-game scheduled time: demo19 4.66 → 2.83 ms/300f (−39%, the
  global draw fn 2.74 → 0.96 ms = −65%); showcase/cinematic
  28.26 → 22.94 ms/600f (draw[type 0] 27.91 → 22.58 ms = −19%).
- Zero cart bytes, zero wire bytes, zero ABI changes (the batch feed's
  CBatch/sorted_verts layouts and every lila.h promise stand).


## What's new in v66 — MOSAIC gets its name, and the CPU rasterizer RETIRES: the engine's graphics layer is now GPU-only (the author's one-word brief: "mosaic is just the name I wanted for the graphics — that's it", plus "remove the CPU: the minimum should be integrated graphics these days"; the graphics layer is named MOSAIC everywhere it lives — module headers, hosts, docs — and the entire CPU rendering path is DELETED: raster.zig 949 lines + bench_raster.zig + test_raster.zig + the raster-only frozen LUTs (74,240 B) + the runner's fb-knob flags and PNG dump; measured: −1,573,776 B resident + −93,307 B code in the native runner, wasm byte-identical, movie+WAV byte-identical, 34-suite gate green)

**THE NAME, APPLIED.** The graphics layer is MOSAIC: render.zig (the 2D
vertex-stream producer), render3d.zig (the 3D mesh pass), drawlist.zig
(the 20B instanced GPU feed), and the hosts that consume them are the
Mosaic GPU hosts — the WebGL2 browser host, the wgpu native host, the
Unity/Unreal bridges. The doctrine the name carries: the engine PRODUCES
draw data, GPUs RENDER it. Nothing more — the name is a name, and it is
now on every module header, the README invariant list, the hosts' own
banners, and the runner's stream-profile banner.

**THE CPU RASTERIZER, RETIRED.** raster.zig was the pixel pipeline's
second implementation: a CPU uber-shader (flat/gradient fill, additive
blend, noise, z-mode per-pixel depth, gamma arms, dusk-sky clear, dither,
vignette) plus a PNG writer, living in the headless dev runner only. It
consumed the SAME stream the GPU hosts consume — a redundant renderer on
hardware (the author's call) that no longer exists downstream: every
machine that can run LILA has at least integrated graphics. Deleted whole:
- **raster.zig (949 lines)** — including the 1,048,576-byte framebuffer
  and the 524,288-byte z-buffer statics, 1.5 MB resident in every native
  runner process for pixels nothing ever displayed.
- **bench_raster.zig + test_raster.zig** — their subject is gone.
- **test_v12's raster-determinism leg** — the token-encoding leg STAYS:
  the stream's depth bits are the live GPU contract (GPU hosts'
  depth test reads them from the token).
- **The three raster-only frozen LUTs** — S2L [256]u16 (512 B),
  L2S [65536]u8 (65,536 B), SKY_ROW [512][4]i32 (8,192 B):
  **74,240 bytes** of committed tables no production path read (the wasm
  build never referenced them — Zig's lazy analysis already left them out
  of the web binary; only the native rasterizer did). gen_frozen_luts.zig
  re-frozen for the four live tables; luts_frozen.zig went 4,535 -> 717
  lines (−3,818 lines of committed literals); the three canaries retired
  with their tables, the four live pins UNCHANGED and re-proven SAME.
- **The runner's four fb-only knob flags** (--gamma/--sky/--dither/
  --vignette), the --preset fb members, the raster-profile print, and the
  4-frame PNG dump. A headless determinism harness has no pixels; the
  snapshot frames now report stream/sim counts.

**WHAT STAYED, AND WHY (the ABI is not the renderer).** The four fb-only
knob BOOLEANS and their readout/setter surface (lila_render_knobs /
lila_set_render_knob, wasm + C ABI twins) are HOST-ABI state: GPU hosts
select their own shader arms through them — the WebGL2 host's gamma/
dither arms and dusk ramp, the wgpu host's default pins — exactly the
two-implementation pin wasm.zig:424 always described. The STREAM-content
knobs stayed on the runner CLI: --zbuffer (arms tok3d depth bits — GPU
depth test), --light3d/--fog3d (emitted vertex colors), --preset
cinematic|retro (now light+fog, the stream half of the old set). And
awf.zig STAYS: the analytic-field CPU oracle is imported by the gate
suite only — zero runtime weight, and it is the WGSL GPU tracer's
bit-exactness proof (the v65 close), not a renderer.

**THE V65 UPLOAD'S HIDDEN BREAKAGE, FOUND AND FIXED.** The gate could not
run at all: awf.zig/test_awf.zig did not compile on Zig 0.16 (the code
targeted an older toolchain — @setFloatMode(.Strict) x5, a never-mutated
var, an unused const, a u0 primitive shadow, and one genuine bug:
marchGroup passed the chunk's FULL [AWF_MAX_LIST] array where canonical
takes a slice, reading the unfilled tail — the fix is the trim
chunk.list[0..chunk.n], the only form the fill code ever wrote). All
mechanical; the algorithm's f32 operation order untouched, and the
differential gate itself (G3 bit-identical corridor z, G4 completeness)
is what now runs green and proves the fixes moved nothing.

**MEASURED, NOT PAPER (old-runner-vs-new-runner, same cart, same 300
frames):** the movie (input log + v25 Merkle state-hash chain) and the
WAV are BYTE-IDENTICAL (sha256 cc807f80... from both binaries; replay
300/300 PASS) — the state hash never included the framebuffer (the four
fb-only knobs were already hash-invariant by proof), so determinism
carries through untouched. Runner binary: bss 77,649,784 -> 76,076,008
(−1,573,776 B resident), text 1,199,603 -> 1,106,296 (−93,307 B code),
file 7,248,128 -> 7,103,192 (−144,936 B, −2.0%). wasm: 512,139 B
BYTE-IDENTICAL (never imported the raster; rebuilt and cmp'd equal).
Gate: 34 suites all green (test_raster left the gate WITH its subject;
the stale entry the last session left behind is gone). Golden corpus
seal: 107 files, zero drift.

**TOOLING, HONESTLY NOTED.** The native runner no longer produces
knob-state PNG anchor dumps (the v59 probe campaigns' native anchors):
the browser host and the Python derived replicas remain as the
cross-checks. The historical campaign scripts that drove --gamma/--sky/
--dither/--vignette stay as historical records. probe_web_*.py's
browser-vs-replica comparisons are unaffected (their replicas never
read the runner).

**Verification:** bash scripts/build_engine.sh (runner + wasm rebuild
clean); bash scripts/build_engine.sh --test -> 34 suites green incl. the
revived test_awf; zig run scripts/gen_frozen_luts.zig -> SAME (re-freeze
clean, four live pins unchanged); old-vs-new runner movie+WAV cmp +
replay PASS; freeze_goldens.sh --check -> 107 files zero drift; zero
cart bytes, zero wire bytes, zero state-hash bytes moved.



## What's new in v65 — the AWF corridor-frontier march: the analytic-world field gets the rasterizer's structure (screen-space binning + per-tile quadratic corridors + teleports + a constructive bit-exactness close; NEW graphics path awf.zig (578 lines) + test_awf.zig (183 lines), the WGSL tracer's bracket refinement, and a full measurement harness — zero cart bytes, zero wire changes, zero existing-engine bytes)

**THE AWF PROBLEM, CLOSED.** A naive field march is 2.07M px x 96 steps x P
prims — 9.9 G primitive evaluations per frame at P=50, 398 G at the 2K cap.
This rung ships the fix as a NEW analytic layer with the tile rasterizer's
own shape, measured end-to-end (scripts/awf_corridor_march.py, gates G1-G8)
and pinned in-engine by a differential test suite (test_awf.zig):
- **Pass 0 binning (event clock)** — per-prim screen AABB -> 32x32 tile
  marks. NOT optional: without it the frontier is ~326 MFLOP at the 2K cap
  (a whole frame); measured WITH it: 557 KFLOP at P=48, 21 MFLOP at P=2000
  — noise against the 9 GFLOP budget at every measured density.
- **Pass 1 frontier (frame clock)** — the 4 corner rays of a tile span a
  QUADRATIC CORRIDOR in the ray parameter (every pixel ray is a convex
  combination of the corners): |s*dmean - c| <= rrel + s*rho is one
  interval per prim per tile. Intervals merge into teleport-separated
  spans; spans split at the 8-step grid into ~4 m CHUNKS with per-chunk
  contributor lists (the depth half of the binning).
- **Pass 2 march (segment-major, 8-lane groups)** — Lipschitz-weighted
  trace (t += F/Ls: never passes a root, never skips one, leftmost by
  construction, one eval discards a chunk) -> SNAP WALK on the naive step
  grid itself -> the fixed 18-iteration bisection schedule (11 suffice on
  a step bracket; 18 matches the whole-span bound).

**THE BIT-EXACTNESS CLOSE (the seventh structure, constructive).** The
canonical field is a fixed id-ordered SEQUENTIAL smin; a prim is skipped
iff its distance lower bound exceeds the RUNNING smin + k (saturated
exact-min: passes through bit-identically; the running value only
decreases, so the skip provably never changes the value). Same list +
same rule + same points => identical skip decisions on every path. The
trace proves every step boundary before its position clean, so the snap
walk's first negative boundary IS the naive marcher's detection bracket
— identical bracket + identical schedule + identical field = identical
float operations. MEASURED: 26,418 both-hit pixels, **0 quantized-z and
0 bit mismatches, 0 completeness violations**. The same close ships in
the WGSL sphere tracer (opt/wgsl.rs): the march records the first
sign-change bracket and runs a 13-halving fixed-schedule bisection on
it — still branchless, naga-validated shape unchanged.

**THE FOUR REVIEW FIXES, ALL IN:** (1) binning mandatory with the 326
MFLOP math; (2) lambda honest — measured slopes uniform 0.94 / clustered
1.02 / hier-dense 1.08 (work ~linear in P at fixed screen density; the
2K cap carries it; hierarchy saturates SPANS 1.10->1.48 at 40x P but not
per-eval survivor cost — measured 4.0/14/16 survivors-px-p99); (3) memory
told straight — 5 B/prim resident table (10 KB at cap), tile tables and
corridors frame-transient, LOD vetoed, hero-object codec positioning;
(4) the constructive z close above.

**MEASURED, NOT PAPER:** reduction vs raw naive 42x (hero) / 76x
(uniform-2K), incl. amortized binning+frontier — gate >=25x PASS; the
fair-fight number vs a BINNED naive is 5.9x/5.6x (reported honestly);
trace steps mean 3.3 / p99 13 / max 29; occupancy 0.82/0.98; the inner
loop on real AVX2 Xeon silicon (scripts/awf_bisection_bench.c): **93
cycles/group-iter sign-only (11.6/lane) vs 128 naive-field** — the
paper's 8-cycle claim was 12x optimistic, and the measured frame budget
is 6.0 ms refinement for a FULLY analytic 1080p frame (3.7 ms at the
11-iteration schedule), 2 ms trace+walk. The lilac rule cross-check:
trefoil formula 33 B resident vs 650 KB-10.4 MB meshlet at 1-4 px edges —
the formula wins by 4-5 orders; the 512-vertex expansion (6 KB) is
frame-transient.

**THE DEBUGGING LESSONS (now design rules in docs/AWF.md section 8):**
loose lower bounds break threshold prunes (5,535 lost roots -> 0 via the
running-smin rule); infinite fields need clipping (a gyroid escapes its
sphere — F = max(gyroid, sphere SDF) makes it compact AND the bound
exact; 4,717 -> 0); sign bisection is not leftmost under double
crossings — walking the naive grid is; the smin's division is a latency
hazard (multiply by 1/k).

**Verification:** python3 scripts/awf_corridor_march.py (full matrix:
hero + 3 contents x P in {50,200,1000,2000}) -> gates.json + the lambda
chart, all gates as tabled in docs/AWF.md; gcc -O2 -march=native
scripts/awf_bisection_bench.c -> the three-variant inner-loop census;
zig test src/test_awf.zig joins the permanent gate list
(scripts/build_engine.sh --test); compiler change is emission-only
(the tracer's z is a bracketed root now — regenerated shaders only,
no cart or wire bytes move).



## What's new in v64.2 — the comptime LUTs freeze to committed bytes (the v64.1 review's one leftover recommendation; engine bytes moved, ZERO movie bytes, ZERO state-hash bytes, zero cart bytes, zero wire changes — the tables' VALUES are bit-identical by construction, only WHERE they live changed)

**THE LAST OPEN ITEM from the external review closed: B7's canary made
build-host libm drift LOUD; the stronger close was to freeze the tables
as committed byte arrays so cross-build determinism holds BY CONSTRUCTION.
This rung freezes ALL SEVEN host-evaluated comptime tables — the review
pinned three (SIN_LUT @sin, ATAN_TAB std.math.atan, NOTE_STEPS
std.math.pow); the audit for this rung found four more of the same class
the review had missed: S2L/L2S (the sRGB transfer pair, @exp/@log),
LOG2_Q16 (movie codec's reported ideal-bit count, @log2), and SKY_ROW
(the dusk-sky ramp, comptime f64 lerp).**

**THE MECHANISM (three moving parts):**
`scripts/gen_frozen_luts.zig` now owns the ORIGINAL math verbatim (that
code moved out of core.zig/audio.zig/raster.zig/movie_codec.zig) — run it
(`zig run scripts/gen_frozen_luts.zig`) and it re-evaluates the math on
the CURRENT host, renders `runtime/src/luts_frozen.zig` (416KB of pure
literals: no floats, no imports), and compares: SAME on the pinning host,
DIFFERED + exit 1 anywhere whose libm would have produced different
bytes. That run IS the cross-build audit the v64.1 canary could only
approximate. The modules re-export the frozen tables
(`pub const SIN_LUT = @import("luts_frozen.zig").SIN_LUT;` and the like),
so every consumer is untouched; SKY_ROW keeps its `[H][4]i32` type in
raster.zig so an H change breaks the build loudly. And
`test_lut_canary.zig` pins all SEVEN tables' Wyhash — the three v64.1
pins UNCHANGED (proof the freeze moved not one bit), four new pins
(S2L, L2S, LOG2_Q16, SKY_ROW).

**PROOF THE VALUES DID NOT MOVE:** the generator's fresh evaluation
printed the three v64.1 pins identically (0x780f4f872ad765f7 /
0x6b43f1583f3d438f / 0xe14d6e430c009096) — the frozen bytes ARE the
bytes the engine has always carried on this host. Then the binary proof:
three carts recorded pre-freeze with the OLD runner (showcase / demo /
voidrunner — sin+atan coverage), the runner rebuilt from the frozen
sources, and the same three carts re-recorded — ALL THREE MOVIES
BYTE-IDENTICAL (sha-identical .lir files), replay 300/300 MATCH.

**Verification (all after the freeze):** generator re-run SAME
(idempotent, no .new); zig suites all green incl. canary 7/7 (805 OK
lines, exit 0); wasm snapshot 19/19; editor flow 13/13; golden contract
27/27 carts + 45/45 sources (compiler untouched this rung).

**One honest caveat:** freezing means the ENGINE no longer evaluates any
float at comptime — cross-host divergence is impossible by construction —
but a Zig version change in comptime INTEGER semantics (or a merge tool
mangling the 65536-entry L2S) is what the canary now guards. Re-run the
generator whenever either suspicion arises; on a clean host it must say
SAME.


## What's new in v64.1 — the external-review bug closes (seven verified defects, found by an independent audit of the whole tree; ZERO cart bytes, zero wire changes, zero movie bytes — every close is a loud compile error or a guarded soft-land, never a behavior change a valid cart can observe)

**Provenance: an external review built the tree from clean toolchains,
exercised every headline claim (goldens 27/27 byte-identical, movies
byte-identical, replay 300/300, wasm 18/18, 429 tests), and verified seven
defects with repros. This rung closes all seven plus the doc rot, and the
closes are pinned by new tests on both sides. THE CONTRACT HELD: after the
patches the golden corpus rebuilt byte-identically again (27/27 carts,
45/45 sources no drift) — no valid cart moved one byte, no recorded movie
changed one bit (re-recorded and re-replayed: 300/300 MATCH).**

**1. THE PARSER EOF OVERRUN (HIGH — compiler).** `next()` advanced `pos`
past the final Eof token on error-recovery paths; `peek()/line()/col()`
then indexed one past the token Vec and PANICKED on any truncated source
(the editor auto-saves half-typed files into the wasm compiler — a panic
there is a dropped edit session). Fix (parser.rs): every accessor now
clamps to the last slot — Eof is sticky at its line:col, so truncation
produces the normal "unexpected end" diagnostics. Pinned by
`parser_truncation_tests` (main.rs): the three named repros, a
every-byte-prefix sweep of a real program, and a strided sweep over the
whole demo corpus.

**2. THE SILENT INT-LITERAL DEFAULTS (checker/layout.rs).** The
int→fixed/ang/u/s widening path trusted the literal: `fixed = 10000000`
defaulted to −1734967296 (silent wrap), `u8 = 300` masked to 44 at
runtime. Now every default is checked against the cell it will ride
(Q24.8 whole units ±8388607, ang 0..65535, the resolved schema width) and
fires with the field name, the value, and the range. Same class as the
v54 f64 close; the last silent-default door is shut.

**3. THE ROW-OFFSET WRAP (checker/layout.rs).** `off_bits: u16` wrapped
silently past bit 65535 — field 257 aliased field 1's bits with zero
diagnostics. Now the per-row law fires loudly at the offending field
(65535 bits = 8191 bytes per row; split the entity or go cold), the same
law globals already had at page-0.

**4. THE LOCALE-TRAILER HANDLE TRUNCATION (checker).** The v56 trailer
keys entries by handle u8 while the checker assigns u16 handles — a game
with >256 texts and a variant on a high handle silently overrode the
WRONG string at runtime (repro: handle 299 wrote handle 43's row). The
geometry now fires at compile time: handle >255, per-locale entries
>255, and the 62-byte row law all named, with the legal half (handle
199@1) proven still compiling.

**5. THE POOL-WALK pf GUARD (runtime/vm.zig).** The push-with-init walk
read `pf` raw from the cart's extra plane and fed it to `poolLaneBase`
unvalidated — a crafted cart could integer-overflow the address math
(panic in safe builds, OOB write in fast ones). Now `pf >= pool_nfields`
soft-lands (writes nothing; the lane loop still consumes its stack cells
so the pop count stays consistent) — poolCellAddr's law applied at
dispatch. The loader mutation fuzz (test_loader) now EXECUTES loadable
mutants (4 frames + an audio pull every 16th success), not just loads
them.

**6. THE RAIL ARITHMETIC (runtime).** OP_AGG sum saturates into the i32
cell instead of trapping at @intCast; the scalar distance ops
(distF, DIST_NEAR) got the merged spatial scan's saturated pre-square
clamp (|Δ| capped at 2^31 before the square, unobservable inside the
32768px world cap); popFrame() and the dbg accessors guard fp==0 BEFORE
touching `frames[fp-1]` (host-misuse surface).

**7. THE COMPTIME LUT CANARY (runtime).** SIN_LUT/ATAN_TAB/NOTE_STEPS
are evaluated by the BUILD HOST's libm — a binary is internally
consistent but cross-build divergence was invisible. `test_lut_canary`
pins each table's Wyhash; a host whose libm rounds one last bit
differently now fails the suite loudly instead of shipping different
movies than the machine that built v23.14.

**8. THE DOC ROT.** LANGUAGE.md's duplicated world_w/world_h section
(75–93) deduped; README's wasm path now matches the script
(`web/lila.wasm`); Cargo.toml's test claim recounts to the real 452; the
lib.rs parser-fuzzing claim now points at the test that actually exists.

**Verification (all after the last patch):** cargo test 452/452; zig
suites all green incl. the new canary and the executing loader fuzz;
golden check 27/27 carts + 45/45 sources; truncation sweep 1800 prefixes
0 panics (was 61/99 on showcase alone); movies re-recorded byte-identical
and replayed 300/300; wasm gate 18/18; editor flow 13/13.


## What's new in v64 — the clip-driving GPU leg (the honest queue's named head after v63; zero engine bytes, zero compiler bytes, zero wire changes — a HOST-SIDE rung)

**The queue's named head after v63 closed: "a dedicated clip-driving GPU
leg (the weights-driven cart rides the standing draw3di re-upload
class)". THE GAP: every standing GPU mesh fixture feeds HAND-AUTHORED
arrays — the compiler-landed clip arrays (the v47 rig + the v48/v60
tracks) had NO GPU consumer. draw3di emits STREAM BYTES ONLY (no mesh
record — the v32 feed captures draw3dit calls exclusively), so the
committed clip consumers (clip_walk, morphclip) render on the CPU raster
and never on the GPU host. v64 closes it end to end: a glb-imported rig
whose "swing" clip drives the pose per LANGUAGE.md's documented recipe,
drawn through draw3dit so the v34 content-tracked re-upload class
carries the clip-driven pose to real pixels.

**The fixture (hosting/examples/wgpu_host/):** gpu_probe_clip.glb
(gen_v64_fixture_gpuclip.py, --check regen byte-exact) — a 2-joint chain
(j0 root; j1 j0's child — the parent-chain proof), 8 verts / 4 tris,
rigid binds, all-even coordinates, IBM0 = I / IBM1 = inv(T(0,2,0)), and
the "swing" clip: grid [0,1,2] s, j0 T (0,0,0)->(32,0,0)->(0,0,0), j0 R
identity->identity->the EXACT 180-degree-Y cells (0,256,0,0), j1 NO
channels (the constant-track class — its rows land as rest repeated).
gpu_probe_clip.lila plays it per the recipe (span search + HOLD past the
last key, translations in pure fixed algebra at dyadic alphas, rotations
nlerp through the f32 ops with the mandatory normalize, the
parents-first chain walk, the Sigma==256 blend from the bind copy) and
draws draw3dit with a hand-authored uv array (the skinned landing
carries none) + a STATIC control quad that never re-poses.

**The probe (--probe-clip, verify_gpu.sh leg 11 — the 11th gate leg):**
the landed-track integrity (the shared grid 0/256/512, the EXACT
180-degree quat cells, the parents-first rows, IBM1 at cell 29, the
constant rest rows, the frozen bind copy); the pose at every EXACT frame
— f1 the bind (key 0 == rest), f3 the mid-span dyadic lerp, f5 the
walk's apex, f9 the 180-degree SPIN — pinned BOTH directions (moved-in
coverage AND vacated-region background: both fail on a frozen cache; the
UVs TRAVEL with the verts, so the spin's own quadrant rotation is a
pin); the re-upload discriminator (exactly 1/frame for the clip mesh at
f2-f9, 0 at f1, 0 at f10 — the HOLD past the last key goes
content-quiet); the parent chain (j1's CONSTANT track riding the root's
walk); the engine-side pose proof (the live rig cells at hand-derived
values); f10's frame hash == f9's (the hold's pixel-level proof); the
cold-cache red line; 300x2 determinism + cross-process hash identity.
scripts/probe_clip_calc.py is the derivation instrument (the exact proj0
mirror + the containing-tri barycentric UV interpolation + the 8x8
quadrant page NEAREST sampling).

**THE DOC FIND (fixed in the same rung):** LANGUAGE.md's v47 recipe
step 3 OVERCLAIMED — "draw3di ... the GPU host mirrors the re-posed
array through the v34 same-frame-live re-upload" was false (draw3di has
no GPU feed). The recipe now documents the draw-door split by consumer
(stream-only vs the draw3dit feed), and the clips form names the
committed GPU reference (gpu_probe_clip.lila).

**The full battery, re-proven on the committed tree (zero
engine/compiler/browser bytes — the twins untouched at their banked
bytes):** lilac 161 + 268 lib; 35 engine suites ALL GREEN; run_diff
--all PASS 30 FAIL 0; goldens 107 ZERO DRIFT; c_host SDK VERDICT PASS;
bench linkage x3 + the live mem probe 2/8/24 abi 7 / engine 28; GPU
VERDICT: PASS — ALL ELEVEN legs, both pak frame hashes banked exactly
(the quilt c4ae1a564a64177e, the crate abc04e96e464bdc2); WEB 41/41 +
det x9 via the banked v59 4-stage split (every standing pixel hash
reproduced); .mjs editor_flow 13/0, wasm_abi 241/0, wasm_snapshot 19/0,
wasm_tex 4489/0, wasm_compiler 18/0/1; negtests v42-v45 SKIP (the
web-gate-workflow batteries), v46-v63 ALL GREEN.

**Not claimed:** GPU-side skinning (the cart skins in DSL; a host-side
Rust sampler/skin would be its own rung), a weights-channel GPU leg
(morphclip through draw3dit — the static-morph door's twin), slerp
(nlerp is the documented law), animation clips in the forgepack (they
note-drop, naming the cartridge door), editor rig-view UI, orbit
cameras.


## What's new in v63 — the typed rig views, RIG1 parsed + validated + served at load (the decoded-views-for-non-MESH-sections backlog item closed — the most-named item on the honest queue since v62; engine bytes moved, wire untouched, compiler untouched; engine version 27 -> 28, C ABI stays 7 additive)

**The queue's named head after v62 closed: "typed runtime rig views
(the decoded-views-for-non-MESH-sections backlog item — now the
most-named)". Landed as the smallest law that closes it: THE ENGINE'S
PAK LOADER NO LONGER STOPS AT MESH REGIONS — RIG1 is parsed at load,
validated against the full reader contract, and served as TYPED VIEWS
zero-copy into the host's borrowed buffer, exactly like the FGM1
surface. Until v63 RIG1 rode as a sealed region served RAW
(lila_pak_region/_ptr) and every host hand-decoded it (the Unity
importer's DecodeRig was the reference); now the engine is the
reference reader and the host asks it: `lila_pak_rig_count /
rig_region / rig_mesh / mesh_rig / rig_joint_count / rig_vert_count /
rig_parents / rig_ibms / rig_rest_tr / rig_rest_rq / rig_influences`
(C ABI 7 — additive, the v55/v56 discipline; the wasm twin mirrors
every one with LINEAR addresses). The weights->transforms decode
stays a HOST concern (the manifest doctrine): the engine serves
verified views, the host skins.**

**THE READER'S HALF OF THE RIG1 CONTRACT (mesh.rs::emit_rig is the
writer's), checked shallow first — a coherent lie that passes the
digest layers still dies at the named deep check:** magic "RIG1"
(-28); joint_count in 1..=256 (-30 — the u8 slot space is a FORMAT
law, not a profile knob: the influence rows address joints by u8
slot, and the importer's own ">256 joints" fire is the same law at
its door); **THE PAIRING LAW** — RIG1#t completes exactly one MESH#t,
joined BY TAG INDEX and never by TOC position (-31; three faces: an
unpaired rig, a duplicated RIG1 index, and the ambiguous duplicated
MESH index — the join scan catches all three, and a crafted
out-of-order TOC cannot confuse it); the extent lands EXACTLY on the
region end (-29 — short and trailing are the same lie); **THE
CROSS-SECTION LAW** — vert_count == the paired MESH's own n_verts
(-32, served back as a view so a host never joins the two surfaces
to check it); parents in [-1, joint_count) and PARENTS-FIRST (-33 —
the writer's reorder law; a parent at or after the child slot is a
misauthored reorder, not a layout); every IBM / rest-TR / rest-RQ
cell finite (-36 — a NaN here poisons every downstream transform
chain, the same class the FGM1 bound checks close for the mesh half);
every influence joint slot < joint_count (-34); and every influence
row summing to 256 EXACT (-35 — the quant law's reader face:
quant_weights_q8 guarantees it on the writer's side, so a row off 256
is a misauthored pack, the exact class the loud contract exists to
catch BEFORE a host skins with it).

**A STATIC MESH IS NOT AN ERROR:** `lila_pak_mesh_rig(m)` serves -1
when no RIG1 region carries m's tag index — the mixed-file law's
runtime face (the prop beside the rigs), the same "no answer" -1 the
mesh queries already serve for not-loaded/OOB (the mesh-query
convention, never one of the contract codes — those all live at load
time). A static-only pak keeps its exact pre-v63 behavior: rig_count
== 0 and every mesh reads -1 — the ADDITIVE claim, pinned on the v49
committed fixture (demo/forge_pak: MESH x2, no RIG1). The rig table
is bounded by the pairing law itself (each rig consumes a DISTINCT
mesh tag index and meshes are capped at 64), with a defensive fire
should that proof ever slip. The 12B influence row is
`LilaPakInfluence` (extern struct, byte-for-byte the RIG1 row: 4 u8
joint slots + 4 u16 Q0.8-of-256 cells; a comptime size assert pins
the ABI).

**THE ZERO-COPY IDENTITY:** every typed pointer IS the region's own
bytes at the layout's offset — parents at +12, IBMs at +12+jc*4, rest
TR/RQ at +12+jc*68/+12+jc*80, influence rows at +12+jc*96 — pinned
pointer-for-pointer by the C probe against lila_pak_region_ptr (the
typed views add VALIDATION, never a copy; nothing is repacked, the
whole section is fixed-layout). Region starts are 16-aligned and every
field offset is a multiple of 4, so the i32/f32/struct casts are
aligned by construction. The MeshRec gained the tag index (the LMAN
meshes[i] binding — the join's key) and a rig slot that completes the
join both ways.

**THE PIN MOVES (the rung's own + the missed twins — a FIND):** engine
version 27 -> 28 (ABI stays 7; the mem probe's pin moved; all three
bench rigs rebuilt fresh). v54/v55/v56 negtests' engine-version pins
moved 27 -> 28 — the v56 precedent. AND THE MISSED-PIN FIND: v61's
needle move updated v47_negtest but missed v46's and v48's TWIN rows
carrying the same retired 'the FGM1 forge door imports STATIC meshes'
fire (both batteries re-run green only after v63 moved them to the
positive landing — v61/v62 never re-ran those batteries, so the miss
stayed hidden), and v49_negtest's wasm_abi count pin had drifted
since v60 (still 166 while the battery had grown to 186 then 209 —
the v52-law pin moves the count WITH the battery; v63 moved it
166 -> 241 and re-ran green). The lesson banked: a needle move must
grep EVERY battery that carries the retired fire, not the one that
fired it; and a count pin that is never re-run is a pin that lies.

**THE PROOFS:** the engine suite `test_rig.zig` (the 35th, joined
build_engine.sh --test's single source of truth): the committed
multirig fixture cross-producer (both rigs' every field pinned
against the hand-derived table — the arm's post-weld influence rows
row-for-row, the leg's DISTINCT translation IBM), the static-only
case on the v49 fixture, the toy views against hand-placed bytes, the
coherent-lie battery (every fire with digests RECOMPUTED so the
shallow layers pass), and the error-name ledger -1..-36 with no gaps;
`scripts/rigview_probe.c` (54 C SDK checks against the committed
liblila_c.so: the join both ways, the zero-copy identity, the chassis
+ rows, the static case, the reload law, the -8 tamper BY NAME, the
clear, the engine/abi version pins); +32 wasm_abi pins (209 -> 241:
the typed views through the wasm twin incl. the coherent pairing lie
firing -31 BY NAME and the crate pak's STATIC case); the coherent-lie
battery through the C ABI (15 fires, python-crafted paks with
recomputed digests, every name rendered via lila_pak_error_name);
`scripts/v63_negtest.sh` FIRE 15 / GATES+GREEN 16 (the fixture regen
+ every standing generator untouched — zero forge bytes, the reader
moved never the writer; the 35-suite battery; the three SDK probes —
rigview 54 + multirig 102 + rig 64, the RAW surfaces unchanged
beside the typed one; the 15 fires; the wasm twin; the v54/v55/v56
pin-move re-runs + the v61/v62 re-runs; the v46/v48/v49 missed-pin
moves; green re-runs x2).

**THE FULL BATTERY:** lilac 161 + 268 lib (zero compiler bytes —
exactly v62's bank, re-confirmed); 35 engine suites ALL GREEN;
run_diff --all PASS 30 FAIL 0; goldens 107 files ZERO DRIFT; c_host
SDK VERDICT PASS; bench linkage x3 (each rig on its OWN per-profile
bench_{default,big,huge}/liblila_all.so, all rebuilt fresh) + the
live mem probe 2/8/24 abi 7 / **engine 28** (the pin moved); GPU
VERDICT: PASS — ALL legs, both pak frame hashes banked exactly (the
quilt c4ae1a564a64177e, the crate abc04e96e464bdc2); WEB 41/41 + det
x9 via the banked v59 4-stage split (every standing pixel hash
reproduced: QP/ML c5a22babcd8a2325, MB cffac638c7662325, PGX_f1
8803a96fb062c7c0, T_F_f1 4450705696a01af, PGX_F_f1 9da6b9ff13067ad5);
the five .mjs batteries — editor_flow 13/0, wasm_abi 241/0,
wasm_snapshot 19/0, wasm_tex 4489/0, wasm_compiler 18/0/1 (on the
rebuilt compiler twin — SEMANTICALLY pinned: the twin is NOT
bit-reproducible across cargo sessions, rebuilt from unchanged source
it hashes differently while every cart compiles byte-identical to the
native CLI; the committed web/lilac.wasm stays UNTOUCHED at its v62
bytes since zero compiler bytes moved); negtests v42-v45 SKIP (the
web-gate-workflow batteries, the v61/v62 convention), v46 17 (pin
moved), v47 9, v48 12 (pin moved), v49 21 (pin moved 166 -> 241), v51
4, v52 PASS, v53 PASS, v54 13 (pin moved), v55 12 (pin moved), v56 18
(pin moved), v57 17, v58 11, v59 4, v60 9, v61 4, v62 3, v63 15 —
ALL GREEN. THE TWINS: the runtime wasm twin (runtime/wasm.wasm +
web/lila.wasm) rebuilt + recommitted CARRYING v63; runtime/runner,
runtime/liblila_c.so, runtime/liblila_c.a, and the three bench
liblila_all.so rigs rebuilt fresh (engine bytes moved — all
legitimately changed content). ENVIRONMENT: the 37th wipe — restored
FIRST-TRY from the banked env_restore_36_serial.sh (copied to
env_restore_37_serial.sh): zig 0.16.0, rustc/cargo 1.99.1 + wasm32,
lavapipe 25.0.7-2+deb13u1. NOT claimed: GPU-side skinning (the host
skins — the typed views are the ask this rung closed), slerp (nlerp
is the documented law), animation clips in the forgepack (they
note-drop, naming the cartridge door), morph targets through the
forge door (still the v57 fire), streaming, a GPU-uploader host leg,
orbit cameras, editor namespace-aware navigation, editor wide-number
display, editor table-authoring tooling, editor selector UI, editor
clip tooling, editor rig tooling, editor rig-view UI (the browser
editor could surface the typed views — a separate rung); the Phase
24.5 runtime-string builtins remain the named beyond-the-backlog
rung.


## What's new in v62 — the per-mesh skin, multi-mesh SKINNED selection (the consumer-surface backlog's head after v61: the mesh's own `skin` member resolves ITS skin — a multi-skin file is legal exactly through the #mesh-name selection; the ONE-skin-per-file cap and the "only skin 0" pin retire; zero engine bytes, zero host C bytes, zero wire changes)

**The queue's named head after v61 closed: "multi-mesh SKINNED
selection (one skin per file still)". Landed as the smallest law that
closes it: THE MESH'S OWN `skin` MEMBER RESOLVES ITS SKIN. The v47-era
wholesale fire ("N skins in one file — the LILA rig is one skin per
mesh") retires; the index is no longer pinned to 0 ("only skin 0 is
claimed" retires with it); a file with several skins lands through the
same #mesh-name selection v58/v59 already speak — `mesh Arm =
file.glb#arm` + `mesh Leg = file.glb#leg` forges MESH#0 + RIG1#0 +
MESH#1 + RIG1#1 in ONE sealed .lilapak, each selection rigging its
own. ONE shared loader serves BOTH doors (the forge mapping and the
DSL `mesh x from "file.glb#arm"` — one change, the v58 splitter
discipline), zero new syntax, zero wire bytes.**

**THE SKIN INDEX IS RESOLUTION-ONLY (never in the landed bytes):** the
alone-twin proof — `#arm` from the multi file lands the byte-IDENTICAL
MESH region AND RIG1 region to the same mesh exported alone (the twin
carrying the skin renumbered to index 0) — and the EMERGENT
CROSS-CHECK: the fixture's 'arm' deliberately carries v61 rigstrip's
exact geometry + skin content, so its regions are byte-identical to
v61's committed pack (the selection is a pure view; skin 1 vs skin 0
rode nothing). Both proofs run in every `gen_v62 --check` and in the
negtest's GATE 3.

**THE MIXED-FILE LAW:** a mesh with NO `skin` member in a MULTI-mesh
file that carries skins is a deliberate STATIC mesh — the prop beside
the rigs. It lands static with the note naming the law ("mesh 'prop'
carries no 'skin' in a file with 2 skin(s) — landing STATIC (the
mixed-file law: skins bind per-mesh; this selection is the prop beside
the rigs)"); the SINGLE-mesh class keeps the v47 lost-binding fire
VERBATIM (a lone mesh beside unbound skins is the dropped-binding
signature the loud contract exists to catch — the mixed-file law
NARROWS the fire, never replaces it).

**THE LOUD CONTRACT (each a named fire, the v61 discipline):** the
multi-skin class's own fires keep biting — a `skin` index out of range
("mesh 'X': 'skin' index 2 out of range (2 skins)"), and EVERY per-skin
validation now names the RESOLVED skin (the label law:
"skin 1: no 'inverseBindMatrices'" — the hardcoded "skin 0:" labels
retired with the cap); the standing skin fires (unnormalized weights,
OOB joint ids, > 256 joints, the IBM requirement) ride unchanged. THE
PIN MOVES: v47_negtest's and v61_negtest's "two skins in one file"
rows now drive the RANGE check (their fixtures set mesh.skin=2 over 2
skins) — the retired fire's own batteries keep biting on the class's
real fire; the positive landing pins live here.

**THE REVIEW CHANNEL (the v58 selection-note discipline):** each landed
selection's notes carry the headline pair when a file offers several
rigs — `'arm' selected by #mesh-name (1 of 3 meshes in this file)` then
`the rig is skin 1 of 2 in this file (the mesh's own 'skin' member
resolves it — the per-mesh skin law)` — riding the build log through
the forge door and the report row through the cartridge door.

**THE FIXTURE (demo/forge_multirig):** multirig.gltf/.glb — ONE file,
THREE meshes, TWO skins: 'arm' (mesh 0) rigs skin 1 (si != 0 — the
retired pin) as the v61 3-joint CHAIN with the deliberate 3-cycle
listing [2, 0, 1] (the v61 find now pinned through the SELECTION door);
'leg' (mesh 1) rigs skin 0 as a 1-joint rig (the foot) with a DISTINCT
translation IBM (0, 0, -4) — a genuinely different rig shape proving
the per-mesh resolution independence; 'prop' (mesh 2) declares no
skin (the mixed-file law's subject). arm_alone.gltf — the alone twin
(the same buffer, the leg/prop bytes unaccessed — the v58 discipline).
The mapping `mesh Arm = multirig.glb#arm` + `mesh Leg =
multirig.glb#leg`; regen byte-exact via
scripts/gen_v62_fixture_multirig.py --check, which carries the
TWO-CONTAINER proof (the packs forged from the .gltf and the .glb are
byte-identical), the SELECTION-IS-A-VIEW proof at the RIG1 level, the
four-section shape check (MESH#0 + RIG1#0 + MESH#1 + RIG1#1, joint
counts 3/1), and the mixed-file gate (a #prop forge carries the note
and lands ZERO RIG1 sections).

**THE PROOFS:** +4 lib tests (268: the two_skins rejection row MOVED to
the positive landing — the multi-skin doc rigs skin 0 field-for-field
identically to the single-skin doc while skin 1's differently-shaped
presence is INERT, the resolution note naming "skin 0 of 2"; the
multi-mesh battery — 'Arm' lands the standing 2-joint rig + 'Leg'
lands a 1-joint rig whose IBM is skin 1's DISTINCT translation (the
si != 0 CONTENT pin); the mixed-file static selection + note; the OOB
and label-law fires) + the cartridge-door test (also lib-side, synth's
own module — the two-door law: 'Leg' lands seven rig arrays with skin
1's translation IBM at Q24.8 cell 1024, 'Arm' lands the 2-joint table,
BOTH rigs coexist in ONE program (14 arrays), the prop lands the
static soup + note, and the OOB fire through the cartridge door; the
161 lilac CLI tests ride unchanged); the C SDK probe scripts/multirig_probe.c
(102 checks against the committed liblila_c.so: the 5-region table,
the pairing law at BOTH ordinals, both cross-section laws, both
chassis, the leg's DISTINCT IBM, the tamper refusal -8 BY NAME on the
SECOND rig); wasm_abi_test.mjs 186 -> 209 (+23 multirig pins — the
region table, both MESH counts, both rigs' headers and chassis through
the raw region API on the UNTOUCHED runtime twin);
scripts/v62_negtest.sh FIRE 3 / GATES+GREEN 15 (the regen + every
standing fixture untouched — the inert-presence law end-to-end; BOTH
pin-move re-runs, v47 FIRE 8 / gates 9 and v61 FIRE 4 / gates 14; the
named rows; the SDK probe + the emergent cross-check; the mixed-file
gate; the named fires; the green re-runs x2). THE RUNG'S FIND: the
wasm_abi skinrig tamper loop read the lila_pak_region API row's +8
field as the region's file OFFSET — it is the region's LENGTH — so
v61's "tampered RIG1 payload" actually flipped a byte in the LMAN
region (still -8, the whole-pak seal held, the test passed by
accident); the fix reads the offset from the FILE's own TOC (row i at
48 + i*48, offset at +8), and both the skinrig and multirig tamper
pins now hit their named regions. NOT claimed: typed runtime rig views
(the decoded-views backlog item), GPU-side skinning, animation clips
in the forgepack (they note-drop, naming the cartridge door), morph
targets through the forge door (still the v57 fire), editor rig
tooling.


## What's new in v61 — skinned FGM1 (the consumer-surface backlog's head after v60: the FGM1 forge door OPENS to skins — the v47 static-mesh fire retires; the rig lands as a RIG1 section beside the bind-pose MESH section; zero engine bytes, zero host C bytes, zero wire changes)

**The queue's named head after v60 closed: "skinned FGM1" — the FGM1
door's own fire named the host importers as its consumers reading
geometry only. Landed now: a skinned glTF through the forge door
(`mesh Rig = rig.glb`) lands TWO sections at the SAME ordinal — MESH#i
(the bind-pose FGM1, the standing contract, byte-identical for
byte-identical inputs) + RIG1#i (the rig). No engine byte, no host C
byte, no wire change: the runtime pak loader parses MESH regions only,
so RIG1 rides as a sealed + sha256-locked region served RAW by
lila_pak_region/_ptr.**

**THE SECTION (forge/mesh.rs::emit_rig):** magic "RIG1", u32
joint_count, u32 vert_count (== the paired MESH section's own vert
count — the CROSS-SECTION LAW, checked loudly by every reader),
joint_count x i32 parent (-1 = the chain leaves the skin; slots are
PARENTS-FIRST, the importer's own reorder), joint_count x 16 f32 IBM
(column-major, cell-for-cell the LILA m4 order AND Unity's Matrix4x4 —
no transpose anywhere), joint_count x (3 f32 rest-tr + 4 f32 rest-rq
xyzw), then vert_count influence rows of 12 B: 4 u8 joint slots + 4 u16
Q0.8-of-256 weight cells, every row summing to 256 EXACT
(quant_weights_q8 — the cartridge landing's own law, MOVED to
forge::mesh so ONE function serves BOTH doors; a rigid 1.0 bind lands
cell 256, which is exactly why the cells are u16, not u8). Row i pairs
with MESH vert i.

**THE WELD LAW:** the influence joins the weld key — two verts sharing
pos/normal/uv but carrying different (joint slots, quantized weights)
must NOT weld (the influence is a per-vertex attribute exactly like uv;
welding them would silently drop one influence set — the exact class
the loud contract exists to prevent). Unskinned files carry a CONSTANT
influence component, so the key values — hence the collision classes,
hence the forged MESH bytes — are exactly pre-v61's (the inert-key
zero-drift law, re-proven end-to-end by the v46 three-door regen and
pinned at the unit level). Each jw row appends at the SAME branch point
as its 12 B packed vert (the meshlet join order), so the streams are
index-aligned BY CONSTRUCTION.

**THE LOUD CONTRACT:** morphs through the forge door still fire
wholesale (the v57 law VERBATIM — a skin+morph file lands neither);
a skinned file's animation CLIPS drop with a note naming the cartridge
door as the clip consumer (the materials doctrine); the importer's own
skin fires (unnormalized weights, OOB joint ids, two skins, >256
joints) ride the opened door unchanged — all pinned BY NAME in
scripts/v61_negtest.sh. The v47 needle ("the FGM1 forge door imports
STATIC meshes") retired with the fire: its battery's gate now pins the
positive LANDING (the pack builds green with MESH#0 + RIG1#0, the
report row names the rig — FIRE 8 / gates 9).

**THE FIND OF THE RUNG (a real pre-existing bug, compiler-side):** the
v48 IBM permutation applied remap where it needed remap's INVERSE —
`remap.iter().map(|&old| mats[old])` walks OLD-indexed slots taking
NEW values, correct only when the parents-first reorder is an
INVOLUTION (the historical reorder tests were 2-swaps — involutions by
construction — so the wrong direction passed by coincidence). A
NON-involution reorder (e.g. joints listed [child, root, mid] — a
3-cycle) landed each joint's IBM in the WRONG slot; the cartridge's
_ibm array and (now) the RIG1 emit both consume the one fixed array.
Caught by the v61 fixture's deliberate 3-cycle, pinned by the new unit
test skin_three_cycle_ibm_permutation_direction and the three-way walk.

**THE CONSUMER SURFACE:** the raw region API (lila.h documents the
RIG1 layout); the Unity importer's DecodeRig is the reference host
decoder — boneWeights + bindposes fold straight into the Mesh (the IBM
transposed ONCE into Unity's row-major), the bone Transforms the
host's (built from Parents/RestT/RestRq — the importer is asset-level
and never creates scene objects). No typed runtime rig views (the
"decoded views for non-MESH sections" backlog item owns those); no
GPU-side skinning.

**THE FIXTURE demo/forge_skinrig:** rigstrip.gltf/.glb — a 3-joint
chain (root -> mid -> tip) whose skin joints array is deliberately NOT
parents-first ([2, 0, 1] — the 3-cycle that caught the IBM bug), 8
verts / 6 tris / all-even coordinates, rigid binds (cell 256), halves,
thirds (the residual absorption [84, 84, 88]), the same influence SET
in a different slot order, and the file's pad slots (old slot 0)
riding the remap like any joint id (inert at weight 0 — pinned, so a
future "pad normalization" would fire the probe). rigskin.lila + the
one-line mapping; regen byte-exact via
scripts/gen_v61_fixture_skinrig.py --check, which also carries the
TWO-CONTAINER proof (the pack forged from the .gltf == the pack forged
from the .glb, byte-identical forgepack AND lilapak).

**THE PROOFS:** +5 lib tests (the landing battery — the v47 reject
test MOVED to the positive landing with every field pinned against the
hand-derived table; the weld-key split/inert pair; the quant law; the
clip-drop note; the 3-cycle IBM regression); the C SDK probe
scripts/rig_probe.c (64 checks against the committed liblila_c.so: the
region table, the cross-section law, the chassis, the row<->vert
pairing through dequantized identification, the tamper refusal -8 BY
NAME); the pure-Python three-way walk scripts/probe_rig_calc.py (84
checks — the source .glb re-derived vs the pak's own bytes, the FGM1
exact-consumption + meshlet tiling laws mirrored); wasm_abi_test.mjs
166 -> 186 (+20 skinrig pins — the RIG1 bytes read through the raw
region API on the UNTOUCHED runtime twin); scripts/v61_negtest.sh FIRE
4 / GATES+GREEN 14 (the regen + every standing fixture untouched, both
probes, the named rows, THE WELD LAW end-to-end — a crafted seam file
stays split while its same-influence twin welds — and the v47
pin-move re-run). NOT claimed: multi-mesh SKINNED selection (one skin
per file still), typed runtime rig views, GPU-side skinning, animation
clips in the forgepack (they note-drop, naming the cartridge door),
morph targets through the forge door (still the v57 fire), editor rig
tooling.

## What's new in v60 — the weights ANIMATION channel (the weights-channel door, v57's named follow-up and the queue's head after v59: a glTF channel with target.path 'weights' lands as the clip's morph weight track, in BOTH cartridge doors the morph landing serves — the rig form and the static morph form; zero engine bytes, zero host bytes, zero wire changes)

**The queue's named head after v59 closed: "the morph weights ANIMATION
channel (the weights-channel door)" — v57's own named follow-up, carried
through every NOT-claimed list since, v59's list naming it first. The
v57 landing was STATIC (the initial weights ride the `mw` row; the
channel fired by name with the message pointing at this door). Landed
now: the channel lands as a per-clip morph weight track — GARR cells,
consumed by the authored recipe (the clips recipe's translation law, a
pure fixed lerp, applied to the weight cells, then the v57 blend
idiom). No new opcodes, no wire change, no engine byte.**

**THE CHANNEL (forge/gltf.rs::decode_clips):** a `weights` channel
targets the MESH NODE — the node instantiating the LANDED mesh (the
selector's pick; the importer computes the node set + the target count
up front). The output accessor is SCALAR f32 with count == keys x
targets (the spec's own MUST, fired by name on any lie); no unit or
sign law (morph weights are unbounded — the v57 UNCLAMPED doctrine,
`round(w*256)` carries any magnitude). The track rides GltfClip.mw —
keyframe-major ([k][t] = cell k*nt+t), raw f32 as the file carried it;
the synth landing quantizes Q0.8-of-256 exactly like the static `mw`
row. The decode now runs for BOTH doors: the rig (as since v48) and
the STATIC morph door (v60: the weights channel is that door's clip
consumer — its translation/rotation channels drop with a note naming
the rig as their consumer, the materials doctrine; a static clip left
with nothing drops entirely with its own named note; a static file with
NO morph targets keeps the geometry-only contract, the drop note now
naming BOTH doors — the v48 pin moved).

**THE LOUD CONTRACT (each a named fire, the v48/v57 discipline):** a
weights channel on a mesh-less node fires (glTF requires the target to
instantiate the mesh — the v48-era "not claimed" fire's pin moved
here); a consumer channel on the landed morph-less mesh fires (the
lie); two weights channels in one clip fire (one morph weight row);
the output count lie fires; a non-finite weight fires (the Q0.8
quantizer needs finite input); STEP on the weights sampler fires (the
LINEAR-only law rides the kept loop); a VEC output fires (the SCALAR
type law rides read_f32_accessor); a divergent sampler grid fires
through the weights sampler (the shared-grid law, proven on the rig
form where two samplers can be kept); a weights channel on ANOTHER
mesh's node drops with a note (the selection landed one mesh — the
v58 doctrine). The node-range check moved BEFORE the path match (a
weights channel's routing reads the target node's `mesh` member — an
out-of-range node must fire the range fire, never a bogus
"carries no mesh").

**THE LANDINGS (synth.rs):** the rig form lands `<name>_c<i>_mw` (nk x
nt cells) beside the tr/rq tracks — only when the clip carries a
channel; the GARR budget's clip term grows `nk x (1 + 7*nj + ntw)`.
The static morph form lands `<name>_c<i>_t` + `<name>_c<i>_mw` (every
surviving static clip carries the track — the only keepable path on
that door); its budget gains the clip cells; its report row grows
`CLIPS(v60)`. The landed static `mw` row stays the INITIAL state (the
v57 law); a disciplined export authors the clip's first key == the
rest weights, so frame 1 blends identically either way (the fixture
proves it).

**THE CONSUMER (the authored recipe, LANGUAGE.md's new block):** the
SAME span search and alpha as the clips recipe, then the TRANSLATION
law applied to the weight cells — `w[t] = mwt[k*nt+t] +
(mwt[(k+1)*nt+t] - mwt[k*nt+t]) * al` — pure fixed algebra (weights
are scalars, no quat geometry), then the v57 blend from the bind copy;
PAST THE LAST KEY THE WEIGHTS HOLD (the al = 1 law).

**THE FIXTURE (demo/forge_morphclip, gen_v60_fixture_morphclip.py
--check):** wobble.gltf/.glb — the v57 banner geometry verbatim (6
verts / 4 tris / 2 targets, even integers, deltas 2048 cells so every
integer weight cell blends EXACT) + the clip 'bloom': 3 keys at 0/1/2
s, the weight rows [0.25,0.5] / [0.5,0.25] / [0.75,0.0] — every weight
dyadic (64/128/192 cells, exact in Q0.8) and every key's weight SUM
192 cells, so the pinned middle column's displacement is INVARIANT
(1536 cells) through ANY linear interp of the pair — the v57 invariant
class, proven through the clip's own track. k0 == the mesh's rest
weights (the disciplined export). The cart morphclip.lila — the
committed consumer; the clock t = tick * 0.25 s (4 frames per key,
every span alpha an exact dyadic: the fixed lerp is EXACT at every
frame).

**THE PROOFS:** +9 lib tests (250 -> 259: the decode battery — the
static land, the rig land, the mixed/tr-only/other-mesh drop-notes,
every fire by name, the .gltf == .glb two-container proof on the
weights-channel import) + 2 synth tests (both landings: the arrays,
the rows, the exact cells) + the cartridge test (160 -> 161 lilac: the
authored recipe typechecks against the landed arrays end-to-end, and
the mesh-less fire through the language door). The runtime cell probe
scripts/morphclip_probe.c — 70 checks against the committed
liblila_c.so: the baked rows (mw [64,128], the grid [0,256,512], the
weight track [64,128 | 128,64 | 192,0], the deltas, the idx fan), the
blended cells at frames 1..12 == the hand-derived table (frame 1 ==
the mw-row blend — the initial-state law; frames 9..12 the HOLD),
the frozen bind, the never-mutating baked rows. morphclip joins
run_diff as the 30th leg (600 frames, interp == C AOT == LLVM AOT,
first-try). v60_negtest.sh FIRE 9 / GATES+GREEN 13 / MISS 0: the
regen (v60 + the v46-v59 fixtures untouched), the two-container proof,
both cell probes (v60's + v57's standing), the differential, the
named notes, the RIG-form green build (a crafted skinned+morph+weights
cart — the track lands beside the tr track on one shared grid), the
drop-note classes (the static tr-only clip; the other-mesh weights
channel), the FGM1 forge door still firing the morph contract on a
VALID weights-clip file, green re-runs x2.

**THE PIN MOVES (the door-opening law):** the v48-era needles are dead
and moved — `morph weight channels are not claimed` (the unit test +
v48_negtest's path_weights) now pins the mesh-node fire; the static
drop-note (the unit test + v48_negtest's staticanims) now pins the
both-doors text. v48_negtest stays 13 fires / 11 gates ALL GREEN on
the moved needles.

**Goldens 107 ZERO DRIFT, no re-pin** — zero compiler INPUT changed
for existing carts (the fixture is subdir'd outside the flat-demo
glob, sealed by its gen --check); the report row's new text rides
notes the standing rows never carried.

NOT claimed: a dedicated clip-driving GPU leg (the weights-driven cart
rides the standing draw3di same-frame-live re-upload class), slerp
(nlerp is the documented law), GPU-side skinning or morphing,
streaming, multi-mesh SKINNED selection (one skin per file still),
skinned FGM1, editor clip tooling.

## What's new in v59 — the multi-mesh pak (the consumer-surface backlog's next named item after v58: ONE glTF file carrying THREE meshes -> TWO #mesh-name-selected MESH regions -> ONE sealed .lilapak, consumed by BOTH pak-door gate-leg families — the wgpu host's native leg + the editor's web legs; zero engine bytes, zero compiler bytes, zero wire changes — the forge door already landed selected sections in v58 and the pak builder already packed any forgepack in v49; the rung is the COMPOSITION, proven)

**The queue's named head after v58 (#mesh-name selector) closed:
"multi-mesh files through the PAK door's gate legs" — the v52-noted
class ("the tab renders per-mesh; forge_pak's two meshes are viewable
but untested by gate legs"), carried through every NOT-claimed list
since, v58's own list naming it first. Landed as a PROOF rung: a
committed fixture + the gate legs on both consumer surfaces, zero
bytes moved anywhere else.**

**THE FIXTURE (demo/forge_multipak): crate.gltf/crate.glb — ONE file,
THREE meshes, all coordinates EVEN integers, every UV dyadic — 'lid'
(an 8x8-cell grid, uv (i/8, j/8): each cell EXACTLY one texel of the
standing 8x8 four-quadrant art) + 'box' (a 4x4-cell grid — the same
footprint at a coarser subdivision: 25 verts / 32 tris vs the lid's
81/128, two genuinely different feeds — uv ((1+i)/8, (1+j)/8):
texels 1..4, the range [1/8, 5/8] deliberately NOT centered at 0.5 so
its quadrant boundary lands at screen px 384, not the lid's 256 — a
centered range would be quadrant-EQUIVALENT to the lid's map and
render pixel-identically, THE VACUOUS CATCH the fixture's first cut
fell into) + one UNNAMED fin (unselectable — names are the only
address; the file carries THREE meshes while the pak carries TWO MESH
sections: the selector's filter, provable non-vacuity). lid_alone.gltf
— the alone twin (identical buffers/views/accessors, the meshes array
alone differs) rides THE PAK-LEVEL EQUIVALENCE. The mapping `mesh Lid
= crate.glb#lid tex #tex0` + `mesh Box = crate.glb#box tex #tex0`
lands both sections bound to the atlas family;
gen_v59_fixture_multipak.py --check pins the regen byte-exact
(5 source files + game.lilapak + game.lilamanifest).**

**THE NATIVE LEG (verify_gpu.sh gate 10, --probe-pak3): both meshes
together DEPTH-TESTED (lid S=16 T=(0,0,200) fills the viewport FAR;
box S=8 T=(64,64,0) the center [128,384)^2 NEAR; drawn near-first so a
broken depth test paints the far lid over the near box and the overlap
probes fail — the v50 shape; per-mesh cyan/orange tints make the depth
winner color-distinguishable; 13 probes at cell QUARTER-points with
COVERING-TRI ORDINALS over the FGM1's own meshlet-reordered index
stream — an index stream served from the wrong offset fails even if
the pixels happen not to — plus the box-region leak scan) and each
mesh ALONE textured (passes B/C: the ATL1 page uploaded straight off
the borrowed region view, NEAREST, texel-exact: 12 lid probes + 10 box
probes with the quadrant-boundary pairs as the off-by-one pins; the
two solo renders pixel-DIFFERENT — the per-mesh selection's
non-vacuity). The THREE-WAY pin: scripts/probe_pak3_calc.py (an
independent pure-Python walk of the committed .lilapak AND the source
crate.glb — the file-side half also proves the 3-in/2-out filter)
banks the tables; the leg re-derives them LIVE from the engine's
views in f64 (the cell grid INFERRED from the live verts, the cell
color = the min-corner uv + half the uv step -> NEAREST texel); the
GPU must match both. Cross-process hash identity; the END-TO-END loud
refusal (a tampered MESH payload exits nonzero BY NAME). Frame hash
abc04e96e464bdc2 banked.**

**THE WEB LEGS (verify_web.sh, the editor's ML_f1/MB_f1): the pak
tab's mesh selector driven by the gate (`pakmesh` URL param — browser
bytes move, the ONLY bytes this rung moves outside the fixture); the
shape pin covers BOTH meshes' feeds (region table, per-mesh counts,
meshlet rows, bbox, the LIVE grid inference vs the file-side grid),
the three-way pin (crate_expectations.json / the in-page walk /
the GPU pixels), the impossible-color scan, and ML's refusals (a
tampered MESH region refuses -8 BY NAME + the reload identity —
re-walked views re-render bit-identical). ML's pixel hash
c5a22babcd8a2325 (== QP_f1's: two entirely different fixtures — the
quilt's 16x16-cell field and the crate's lid — render the SAME
four-quadrant image under the same discipline, an emergent
cross-check); MB's cffac638c7662325 (DIFFERENT — the selection
provably switches meshes); determinism x1 in a fresh chromium
process. WEB 41/41 (was 38: +ML, +MB, +det ML). The wasm twins:
wasm_abi_test.mjs 143 -> 166 (+23 crate pins: the 10-region table,
mesh_count == 2, both feeds + meshlet rows, both entity names + the
tex needle TWICE, the ATLS row, the per-mesh uv anchors, the tamper/
reload/clear contract).**

**v59_negtest.sh FIRE 4 / gates 14: the fixture regen byte-exact (the
v46/v47/v48/v49/v51/v57/v58 fixtures untouched); THE PAK-LEVEL
EQUIVALENCE (the #lid MESH region == the lid_alone.gltf region, byte
for byte, and the manifest's Lid rows equal — v58's selector-is-a-view
extended to the FGM1/region level); THE TWO-CONTAINER PROOF
(crate.gltf selectors == crate.glb selectors: byte-identical sealed
paks); the GREEN forge (both selection notes ride the log, both
meshes forge, the file-side filter proof prints); the banked probe
tables re-derive; the negative battery fires BY NAME through the
forge door (the no-match selector listing 'lid', 'box', #2 — no pak
written; the empty selector; the OBJ-door selector; no file part
before the '#'); the equivalence + two-container re-runs x2.**

**THE ADDITIVE CLAIM: zero compiler bytes, zero engine bytes, zero
wire changes — goldens 107 ZERO DRIFT trivially (no compiler input
changed; the fixture lives in a subdir, outside the flat-demo glob,
sealed by its gen --check). The runtime wasm twin rebuilds
byte-identical; the compiler twin is UNTOUCHED (no compiler change to
rebuild).**

**NOT claimed: multi-mesh SKINNED selection (one skin per file
still), skinned FGM1, the morph weights ANIMATION channel (the
weights-channel door, v57's named follow-up — now the queue's next
named item), a dedicated clip-driving GPU leg, slerp (nlerp is the
documented law), GPU-side skinning, streaming, decoded views for
non-MESH sections, a GPU-uploader host leg, orbit cameras, editor
namespace-aware navigation, editor wide-number display, editor
table-authoring tooling, editor selector UI (selecting by hand in the
tab is interactive; the gate drives it via the URL param).**

## What's new in v58 — the `#mesh-name` selector (the consumer-surface backlog's next named item: a declared mesh path carries a `#<name>` fragment selecting ONE mesh from a multi-mesh glTF by its exact `name` member; the selection is a VIEW — `#wing` from a 3-mesh file bakes the byte-identical cart to the mesh exported alone; zero engine bytes, zero host bytes, zero wire changes)

**The queue's named head after v57 (morph targets) closed: the
`#mesh-name` selector — "#mesh-name the named follow-up" on v46's
loud contract, carried through every NOT-claimed list since, and
Task 54's honest queue named it NEXT. Landed as the smallest surface
that closes the law: the selector rides the PATH STRING both doors
already parse (`mesh wing from "ship.glb#wing"` in the DSL,
`mesh Wing = ship.glb#wing` in the forge mapping — the glTF
URI-fragment convention, zero new syntax tokens), split BEFORE the
file read and the door dispatch so the extension check and content
sniff see the CLEAN path.**

**THE LAW (forge/gltf.rs): one shared splitter
(`split_mesh_selector`) feeds both doors' loaders; `load_geometry_sel`
picks the mesh by EXACT `name` match — glTF names are NOT unique, so
two same-named matches FIRE (never first-wins, the multi-mesh law's
own discipline); no selector keeps the v46 law verbatim (1 path = 1
mesh, a multi-mesh file firing by name — the message's tail now
points at the LANDED selector instead of "wait for"; the head pins the
old needle so the v46 negtest keeps biting); a no-match selector fires
listing the available meshes (unnamed ones as `#N` — names are the
only address); the malformed class (empty selector, a second `#`, no
file part) fires at the split — never a bogus file-not-found; a
selector on the OBJ door fires (an OBJ file is one soup). Each landed
selection rides the build report as the row's headline note
(`'wing' selected by #mesh-name (1 of 3 meshes in this file)`) and the
row keeps the DECLARED path (`'wing' <- ship.glb#wing`) — the review
channels both doors already speak.**

**THE PROOFS: +4 compiler tests (250 lib — the selection battery:
lands/exact-name/dup/no-match/#N-display/single-mesh-match, the split
unit cases) + the cartridge test (160 lilac: the selector-is-a-view
byte-identity, two-entities-one-file, every end-to-end fire); THE
COMMITTED FIXTURE demo/forge_multi (ship.gltf + ship.glb + the
wing_alone.gltf twin + multi_sel.lila/.libyte, regen byte-exact via
gen_v58_fixture_multi.py --check — THREE meshes: 'wing', 'hull', and
one unnamed fin that can never be selected, proving the #N display);
THE EQUIVALENCE (the rung's headline proof: `#wing`-from-multi ==
wing-alone == `.gltf#wing`, a 3-way byte-identity matrix); the
two-container proof on the selector (multi_sel's .gltf == .glb carts);
multi_sel joins run_diff as the 29th leg (600 frames, interp == C AOT
== LLVM AOT); the forge door lands BOTH selected meshes from the one
file (two MESH sections — the v52-noted "two meshes viewable but
untested" class closed on a single-file source); v58_negtest.sh FIRE
11 / gates 12 (the full loud contract through the synth door + both
forge-door fires + the green re-runs x2). THE ADDITIVE CLAIM: zero
existing carts carry a `#` in any mesh path (corpus-scanned) — goldens
107 ZERO DRIFT, no re-pin (the fixture is sealed by its gen --check,
the v47/v48/v57 structure; the goldens manifest globs flat demo/ +
runtime/src/ only).**

**NOT claimed: index selectors (`#0` — names are the only address),
the morph `weights` animation channel (still the named follow-up),
multi-mesh files through the PAK door's gate legs (the web instrument
renders per-mesh; the forge door itself lands them), skinned FGM1,
multi-mesh SKINNED selection (one skin per file still), editor
selector UI, a `#node-name`/`#scene` fragment grammar.**

## What's new in v57 — morph targets land (the consumer-surface backlog's head — the named follow-up since v46/v47/v48; the glTF door accepts `targets` + `weights`, the landing is the CARTRIDGE: per-target delta arrays + the ONE mw row consumed by the standing Q0.8 blend idiom; zero engine bytes, zero host bytes, zero wire changes)

**The queue's named head after v56 closed the 26.4 ledger: the
long-named consumer-surface backlog, morph targets first — "morph
targets (still the named follow-up)" on v47's and v48's NOT-claimed
lists, in the v46 loud contract, and in LANGUAGE.md's mesh section
since the glTF door opened. Landed as the v47/v48 doctrine's third
instance: THE AUTHOR CONSUMES THE DELTAS, THE STANDING OPS BLEND THEM.
A glTF carrying `targets` (POSITION deltas) + `weights` now imports
where v46-v56 fired "morph targets are not claimed"; the landing is
baked global arrays; the runtime consumer is the fixed-blend idiom
LILA has spoken since v12.**

**THE IMPORTER (forge/gltf.rs): per-primitive `targets` decode in the
same lockstep the NORMAL/TEXCOORD_0 attributes already speak — each
target is an attribute map, POSITION is the one claimed attribute (the
consumer is the drawn vertex stream), deltas land PER-VERTEX parallel
to `positions` (concatenated primitives appending at the vertex_base
offset, the same scheme every per-vertex attribute uses). The laws,
each a named build-time fire: a target without POSITION (normal-only
targets have no consumer here), target TANGENT (mirrors the base
attribute's fire), any other target attribute (POSITION/NORMAL only),
delta count != the primitive's POSITION count (the spec's own
parallel-accessor rule), a non-finite delta, an empty targets array,
`targets` not an array, a target that is not an object, primitive
`weights` without `targets` AND mesh `weights` without any `targets`
(both malformed glTF — weights apply to morph targets), weights count
!= targets count (the spec's own count rule, primitive- and
mesh-level), a non-finite weight, cross-primitive target-count drift
("a LILA morph landing is ONE target list" — the delta arrays
concatenate across primitives in one space), cross-primitive
weight-row drift ("ONE weight row per file"), and a primitive without
targets in a file whose other primitives morph ("a LILA morph landing
morphs EVERY primitive" — the per-vertex delta landing has no hole
representation, the rig law's twin). Target NORMAL deltas VALIDATE
(count + finite) and then DROP with a report note — the flat-shaded
consumer recomputes normals from the blended positions, so the drop is
lossless for THIS pipeline (the materials doctrine: named, never
silent). The initial weights resolve primitive-over-mesh (the glTF
rule), neither present = zeros, and land as ONE mw row.**

**THE LANDING (synth.rs), both forms the door already speaks: a
SKINNED morph file extends the v48 rig — `<name>_m<i>` (3 Q24.8
file-unit cells per vertex per target, the SAME units the rig contract
fixes) + `<name>_mw` (1 cell per target, Q0.8-of-256: round(w*256),
UNCLAMPED — glTF does not bound morph weights and the fixed blend
algebra carries any magnitude) — on top of the seven chassis arrays;
a STATIC morph file lands the INDEXED form instead of the soup (the
blend needs per-vertex addressing): `<name>` (3c/v at the static
door's scale — `scale` stays claimed, deltas and verts share it),
`<name>_idx` (u32 raw int cells, the v32.1 contract), the per-target
`_m<i>` arrays at the SAME scale, and `_mw`. The GARR budget counts
the morph cells (3c/v + 1c/t per target) in BOTH forms and the fire
names the morph half of the split. The report row names the landing
("MORPH v57: n verts / m tris / t targets; ...") and the rig row
gains "; MORPH: n targets (m0, ..., mw 1c/t Q0.8-of-256)".**

**THE RUNTIME CONSUMER IS THE STANDING VOCABULARY — ZERO ENGINE BYTES.
The recipe (demo/forge_morph/morph_blend.lila is the committed
reference; LANGUAGE.md carries the full text):
`pos = bind + Σ_i (w_i * m_i)` — the v47 Q0.8 idiom verbatim: a weight
cell is w*256, so the fixed multiply `(w_cell * delta_cell) >> 8`
renormalizes the product into cell units with NO division and NO new
opcode; POSE FROM THE BIND COPY (the v34/v47 doctrine — a blend read
from the mutated verts would accumulate every frame); the weights are
THE GAME'S INPUTS (the landed mw row is the INITIAL state — frame 1
blends with it exactly; the game animates its own weight cells from
there, deterministically). Morph weight animation channels still fire
by name — the message now names the truth: "the v57 morph landing is
static: the initial weights ride the landed `mw` row; animate the
blend in-language, or wait for the weights-channel door — the named
follow-up" (the v48-era "morph targets have no consumer" claim is
dead). The FGM1 forge door stays STATIC: a VALID morph file through
`lilac forge` fires the named static-mesh contract pointing at the
cartridge path (the v47 skin door's twin — the Unity/Unreal host
importers read geometry only).**

**THE PROOF STACK: +12 compiler tests (247 lib total, was 235): the
importer battery (per-vertex decode, .gltf == .glb byte-identity,
primitive-weights override, default zeros, the NORMAL-drop note, 16
rejections BY NAME incl. both malformed-weights directions, both
count-lie directions, both drift laws and the hole law, the count-lie
and non-finite payload lies) + the FGM1-door morph fire + the synth
landing tests (the static indexed form's cells EXACT — verts/deltas/
mw at the cart's scale, elem types; the rig+morph extension landing
9 arrays with the deltas at Q24.8 file units; the GARR budget fire
naming the morph half). THE COMMITTED FIXTURE (demo/forge_morph:
banner.gltf/.glb + morph_blend.lila/.libyte, regen byte-exact via
scripts/gen_v57_fixture_morph.py --check): the 6-vert/4-tri banner
with TWO targets — "left" moves v0..3 +8x, "right" moves v2..5 +8x,
the MIDDLE COLUMN rides BOTH at a constant weight sum, so its
displacement is INVARIANT (1536 cells) while the ends swing opposite —
every coordinate an EVEN integer, the deltas land as 2048 cells
(8 units at scale 256.0 = Q24.8, 2^11), so EVERY integer weight cell
blends EXACTLY (no rounding luck anywhere in the chain); mw
[0.25, 0.5] -> [64, 128]. THE RUNTIME CELL PROBE (scripts/
morph_probe.c — dlopen the committed liblila_c.so, lila_array_* ABI):
31 checks — the baked rows (mw, idx fan, both delta arrays), the
BLENDED cells at frames 1/3/5/9/10 == the hand-derived table (frame 1
IS the mw-driven blend; the 9-phase weight cycle keeps every cell
exact; frame 10 wraps the cycle — p = 9 % 9 = 0 reproduces frame 1),
the bind copy frozen, the baked rows never mutating. THE ADDITIVE
CLAIM: variant-free carts compile to their exact pre-v57 bytes — the
v46-era fire this rung replaces guarded a path NO existing cart
traveled (zero carts carried targets), so the corpus is untouched by
construction; the golden seal verifies 107 files ZERO DRIFT.
morph_blend joins the differential corpus as its 28th leg (600
frames, interp == C AOT == LLVM AOT). v57_negtest.sh committed:
FIRE 17 (16 synth-door fires by name + the FGM1 forge-door fire),
gates 13 (the fixture regen x3 — v47/v48 untouched, the committed
cart rebuild, THE TWO-CONTAINER PROOF on the committed fixture —
.gltf == .glb byte-identical carts, the morph cell probe 31 checks,
the v47 probe still green, the differential, the green build's named
landing note, green re-runs x2).**

**THE FIND OF THE RUNG (a recon-class rot, documented and routed
around): the committed v46/v47/v48 .gltf fixture SIBLINGS
(lattice.gltf, skin_strip.gltf, clip_walk.gltf) carry data URIs with a
`base64:` separator the loader has ALWAYS rejected (`base64,<payload>`
is the claimed form) — they are documentation artifacts that no gate
ever compiled; the two-container byte-identity proofs have been riding
the GLB containers + the unit-test docs (whose builders emit the legal
comma) since v46. NOT fixed in this rung (the files are byte-pinned
artifacts and the v46/v47/v48 regen checks must stay byte-exact);
v57's fixture uses the legal comma and its negtest GATE proves the
.gltf door end-to-end for the first time on a committed fixture.**

**FULL BATTERY 8/8 (zero engine bytes, zero host bytes, zero wire
changes — engine version 27 / ABI 7 / wire v16, all exactly banked):
lilac 159 + 247 lib (+12); all 34 engine suites; run_diff --all
PASS 28 FAIL 0 (morph_blend: C:OK LLVM:OK at 600 frames); goldens 107
files ZERO DRIFT (no re-pin — the forge_morph fixture is sealed by its
gen --check, the v47/v48 structure); c_host SDK VERDICT PASS; bench
linkage x3 + the live mem probe 2/8/24 (abi 7 / engine 27); GPU
VERDICT PASS — all nine legs on lavapipe, both pak frame hashes
EXACTLY banked (a6018c3e49a31ccf + c4ae1a564a64177e); WEB 38/38 +
det x8 via the banked 4-stage split (the banked pixel hashes
reproduced: QP c5a22babcd8a2325, PGX_f1 8803a96fb062c7c0, T_F_f1
4450705696a01af, PGX_F_f1 9da6b9ff13067ad5); .mjs batteries on the
twins exactly banked (editor_flow 13/0, wasm_abi 143/0,
wasm_snapshot 19/0, wasm_tex 4489/0, wasm_compiler 18/0/1) — the
runtime wasm twin rebuilt BYTE-IDENTICAL (deec03439f291dd6e7802066
5f37be1bde46d978258b0afac71b3071e0997e75), the compiler twin rebuilt
and recommitted (carries v57). Negtests: v46 18 (its empty-targets
needle moved to the door fire — the mem-probe law), v47 9, v48 13,
v49 21, v51 4, v52 PASS, v53 PASS, v54 13, v55 12, v56 18, v57 17 —
ALL GREEN together.**

**NOT claimed: the morph `weights` ANIMATION channel (fired by name —
the weights-channel door is the named follow-up), skinned FGM1 (the
host importers stay static), the `#mesh-name` selector (the NEXT
named backlog item), multi-mesh files, target TANGENT/NORMAL landing
(NORMAL drops with the note; TANGENT fires), per-primitive weight
ROWS (one mw row per file — drift fires), GPU-side morphing (the
v35-class candidate), and editor morph tooling.**

## What's new in v56 — the loc-ready text table, keyed by handle (P26.4 rung 4 — the LAST audit item; wire v16 + the locale trailer on flags bit 8; the module-side loc plane; the lila_loc_* host surface — the audit 26.4 line "The Phase 24 string plane matures into a loc-ready text table keyed by handle")

**The named rung since v55's close: the audit's LAST remaining 26.4 item.
The audit line: "The Phase 24 string plane matures into a loc-ready text
table keyed by handle. Each of these is a compiler-only change with
golden-byte re-proofs." Landed as the full vertical slice — the language
syntax, the checker gates, the wire trailer, the engine plane, the one
draw-site resolution, the host selection surface — and CLOSED with the
battery, the negtest, and the differential leg at THREE locales. One
hazard the rung's own recon found and closed before a line was written:
the v55 tamper floor as spelled (`ver == 15 <=> bit 7`) was a
CEILING-SHAPED law — a future version carrying wide tables (a v16 cart
with bit 7) would have been rejected as a tampered header forever. Widened
to `ver >= 15` (bit 7 requires at least v15; ver == 15 requires bit 7);
the v55 fires keep their codes, and the negtest pins a BOTH-TRAILERS cart
(bit 7 + bit 8 on one v16 header) as the closure proof. Two more silent
classes closed for the text domain: duplicate text atoms were silent
last-wins (both strings shipped, draws bound to the first, the second
rode the wire dead — the exact class v55 closed for dispatch keys), and
strings past 62 bytes were silently CLAMPED by the loader (a 100-char
label drew its first 62 glyphs, zero diagnostics — now loud at the
checker, safe because a corpus scan found no cart over the cap; the
loader's clamp stays as crafted-cart defense-in-depth).**

**1. THE LANGUAGE SURFACE.** `text { #greeting: "Hello", #greeting@1:
"Bonjour", #greeting@2: "Hola" }` — per-locale overrides of the SAME text
handle. The `@N` tag rides the text atom (a new single-character lexer
token; `@` was unused everywhere else); N is 1..=63 (locale 0 is the
un-suffixed default AND the fallback — `#a@0` is a tautology the parser
rejects by name; N past 63 fires "out of range 1..=63 (a build's
MAX_LOCALES carries 16/32/64 — the loader enforces the build's cap)", the
entities/types law). Three checker gates, each loud by name: a variant
without its locale-0 default ("no locale-0 declaration — the fallback law
requires every handle to resolve at every locale"), a duplicate (atom,
locale) pair, and the 62-byte row law (max 62 — the 64-byte text row: 1
length byte + 62 chars). The draw site is unchanged: `draw_text(#a, x,
y, rgba)` — the atom still compiles to its text-table position; the
LOCALE selects among that handle's strings at draw time, never a
different handle.

**2. THE WIRE — v16, THE LOUD VERSION GATE, THE TAMPER FLOOR.** Any
locale variant forces the header to v16 and sets flags bit 8: the LOCALE
TRAILER rides immediately after the texts section ([n_locales u8] then
per locale 1..n [n_entries u8][handle u8][len u8][bytes] — sparse: only
overridden handles, handle-ascending, the loader's order/dup door). The
texts section itself is untouched (locale 0 IS that section — the default
AND the fallback), so carts without variants compile to their exact
pre-v56 bytes (the additive claim, battery-proven: micro.lila
byte-identical; a text-bearing cart without variants stays below v16
with bit 8 clear; the golden seal re-pinned). The version is the loud
gate (a pre-v16 runtime rejects the header ERR_VERSION instead of parsing
the cart with the variants silently missing — every locale-1+ draw would
strand on the default string, the silent-data-loss class one domain down
from v55's). The flags bit is the tamper floor, enforced symmetrically:
ver 16 <=> bit 8, both directions (a v16 header with the bit cleared
fires ERR_BAD_HEADER; the bit on a sub-v16 header fires too; the full
tamper-down fires the WIDENED v55 floor first — this cart class has no
bit 7 — ERR_BAD_HEADER either way, banked by the negtest on a real cart).
The trailer is raw, never entropy-packed: variants are sparse short
lists; the packed texts section earns its dictionary over the dense
locale-0 payload, and the trailer parse stays byte-linear in both text
modes.

**3. THE ENGINE — THE MODULE-SIDE LOC PLANE + THE ONE DRAW SITE.** The
per-locale overrides live OUTSIDE c.mem in engine module state
(loc_texts, comptime sized by the new max_locales profile knob — default
16 / big 32 / huge 64 locales; a cart past the build's cap is
ERR_LIMIT_LOCALES (-25, the first new error code since v24's ERR_LIMIT_MEM),
never a silent clip): rows mirror the ADDR_TEXTS shape exactly (len byte +
up to 62 chars, the same clamp), locale 0 never rides the plane. The
texmap/asset/wide-dispatch doctrine: never hashed, never snapshotted,
never rolled back. THE DOCTRINE OF THE RUNG — locale is presentation,
not simulation: loc_active is module state, a switch writes NOTHING into
c.mem (pinned: the hash is frozen across switches pre-draw, the texts
region is byte-frozen across any number of switches, snapshots are
byte-identical across locales), and the only way a locale can move a
state hash is through the DIFFERENT STRING a subsequent draw emits into
the legitimately-hashed vertex stream (pinned: three locales carry three
distinct deterministic chains; the fallback locale — overrides only an
undrawn handle — carries a chain IDENTICAL to locale 0's). The ONE
resolution point is render.drawText (locale 0 or an unoverridden handle
takes the unchanged ADDR_TEXTS path — byte-identical to the pre-v56 code;
an override reads the plane): the interpreter VM, BOTH AOT backends (the
lila_draw_text extern), and the wasm twin all land there — single source,
zero backend changes, the v55 CALL_TBL pattern again. The reload law:
locReset() wipes the plane, the selection, and the count EVERY load (a
previous cart's French surviving into the next cart is the v29-texmap /
v55-stale-dispatch class); a FAILED load leaves n_locales 0 — nothing
selectable, every accessor gates.

**4. THE HOST SURFACE — SELECTION.** lila_loc_count / lila_loc_get /
lila_loc_set: the host reads the cart's declared locale range, the
active locale, and selects — between loads or mid-run, exactly like it
installs the texmap or grows the wide dispatch plane (host-owned input,
deterministic given the same host actions). The fallback law holds at
every selectable locale (every handle resolves); the typed red line is
ERR_BAD_HEADER (-6) for a locale past the cart's declared count (the
cart knows its locales — picking one it does not ship is a host bug,
loud by design). A fresh load resets the selection to locale 0. ABI
stays 7 (additive exports); the engine version moves 26 -> 27 (the mem
probe's pin moved with it; all three bench rigs rebuilt fresh).

**5. THE PROOF STACK.** Compiler: +12 tests (159 total — variants force
v16 + bit 8 at the byte level; the additive claim; the exact trailer
shape incl. the locale-GAP cart's empty section; @0, @64, @300, @fr,
variant-without-default, dup variant, dup text atom, oversize default
and variant strings — all by name; the BOTH-TRAILERS cart: bit 7 + bit 8
on one v16 header, the v55-floor-widening pin). Engine: test_loc.zig —
the 34th suite (the wire shape; the plane's row contracts — overrides
filled, holes zero, locale 0 empty; three distinct deterministic chains
and the fallback pin by hash equality; the switch-writes-nothing law —
hash frozen pre-draw, the texts region byte-frozen, snapshots identical
across locales; the host surface round-trip with the red line and the
failed-load rollback; the stale-plane reload law on a 39-versions-older
cart; the four tamper fires by code). Differential: demo/diff_loc.lila —
run_diff's 27th leg (a label-carrying walker, two draw_texts per frame,
600 frames, three tiers bit-identical) — run at ALL THREE locales through
the harness's new LILA_LOC env knob (applied identically to both passes;
interp == C AOT == LLVM AOT with the module-side plane active — the
single-source law made differential). Negtest: v56_negtest.sh ALL GREEN
— FIRED 18, GATES+GREEN 6, MISS 0 (nine engine fires by code — version
17 -> ERR_VERSION, the two symmetric bit-8 fires, the full tamper-down ->
the widened v55 floor, n_locales=17 -> ERR_LIMIT_LOCALES, handle 200 past
n_texts, a duplicate handle in one locale, n_locales=1 with bit 8, the
truncated trailer -> ERR_TRUNCATED; nine compiler fires by name; the
fixture regen byte-exact; the accounting hardened over v55's idiom — a
missed compiler fire now FAILS the run, the counter is the contract).
The v54/v55 negtests' ceiling pins moved with the bump (engine 27, wire
fire at 17 — the mem-probe law). The golden seal re-pinned 103 -> 107
(diff_loc + test_loc_fixture pairs).

NOT claimed: runtime-string builtins (sconcat/ssubstr/sfmt/sparse/slen/
scmp — the Phase 24.5 plane beyond the audit's 26.4 ask; the text table
is loc-ready, the byte-plane API is a separate rung), an in-language
set_loc opcode (the host selects; a game-side language menu would ride
the host bridge), locale name tags on the wire ("en"/"fr" — the host
knows its own ids), per-locale overrides of the RUNTIME string table
grown via future string builtins, editor locale-switching UI, the JS
web instrument's locale resolution (locale-0 carts render identically —
the additive claim; a variant cart through the JS raster draws locale 0
until that instrument grows the branch).


## What's new in v55 — dispatch tables above the 255-entry cap, runtime-resizable (P26.4 rung 3; wire v15 + the wide dispatch trailer on flags bit 7; u16 keys in a module-side sparse plane; the lila_table_* host surface — the audit 26.4 line's literal ask)

**The named rung since v54's close: the audit's remaining 26.4 items —
"Dispatch tables grow runtime-resizable above their 255-entry cap" (the
Phase-24 string plane's loc-ready text table stays named next). The audit
line cites checker/mod.rs:1231-1233 — the tree had moved, but the cap was
exactly where the audit left it: "table X: N entries (max 255 — u8 count
on the wire)". Landed as the full vertical slice — parser keys, checker
gates, the wire trailer, the engine plane, the host surface — and CLOSED
with the battery, the negtest, and the differential leg. Two hazards the
rung's own recon found and closed along the way: the 256th entry was
SILENT (a full narrow table's u8 count wraps to zero — the loader would
read an EMPTY table and every dispatch would call fn 0), and a cart
reload inherited the PREVIOUS cart's dispatch (the loader wrote only the
new cart's mapped keys; the direct-map plane was never cleared — the
v29-texmap stale-plane class). Also closed: duplicate keys were silent
last-wins (both entries emitted, file order won, nobody was told).**

**1. THE LANGUAGE SURFACE.** `table behaviors { 300: chase, 65535: flee }`
— keys are u16 (0..65535; a key past the range fires by name at parse
time). The entry cap moves 255 -> 65535 (distinct keys, the u16 count the
wire can spell; the 65536th entry fires by name). Duplicate keys are
LOUD — "table X: duplicate key K" — one key, one entry, one dispatch.
The call site is unchanged: `call behaviors[e.k](e)` with an int-typed
key expression; the VM masks the key cell to its low 16 bits (the one
documented truncation: an int key outside 0..65535 wraps modulo 2^16,
negative keys land on their two's-complement low half).

**2. THE WIRE — v15, THE LOUD VERSION GATE, THE TAMPER FLOOR.** Any key
above 255 OR any table with more than 255 entries forces the header to
v15 and sets flags bit 7: the WIDE DISPATCH TRAILER rides between the
legacy tables section and the scenes section ([n_wide u8] then per wide
table [table u8][n u16][entries (key u16, fn u16)...]). The legacy
section carries only the first 255 NARROW entries, byte-identical to the
pre-v55 layout — carts with narrow-only tables of <= 255 entries compile
to their exact pre-v55 bytes (the additive claim, battery-proven:
micro.lila byte-identical; a 255-narrow-entry table stays wire v1; the
256th narrow entry rides the trailer's narrow-overflow path and the
loader routes it to the same direct-map slot). The version is the loud
gate (a pre-v15 runtime rejects the header ERR_VERSION instead of parsing
the cart with the wide dispatch silently missing — every wide-keyed
behavior call would strand on an unmapped key). The flags bit is the
tamper floor, enforced SYMMETRICALLY: ver 15 <=> bit 7, both directions
(a v15 header with the bit cleared fires ERR_BAD_HEADER; the bit on a
sub-v15 header fires too). A header fully tampered down (v14 + the bit
cleared) strands the trailer's bytes in the scene/pool/huffman stream and
the misparse fires the instruction-count gate ERR_LIMIT_INSTR — banked by
the negtest on a real cart. The loader also gained the
TRAILING-CONSUMPTION GATE (a valid cart is consumed exactly; orphan bytes
after the asset trailer were silently ignored before — the loader had no
unexpected-trailing-data arm).

**3. THE ENGINE — THE FROZEN DIRECT-MAP + THE SPARSE PLANE.** The
256-slot direct-map at ADDR_TABLES is FROZEN (its flat-memory address and
stride are banked-hash territory — growing it inside c.mem would break
every recorded state hash), so wide keys live in a MODULE-SIDE sparse
plane: per table a sorted (key, fn) array, binary-search lookup, comptime
sized by the new max_wide_tbl profile knob (default 256 / big 1024 /
huge 4096 entries; a cart past it is ERR_LIMIT_TABLES, never a silent
clip). The plane follows the texmap/asset doctrine — never hashed, never
snapshotted — so it cannot perturb a single banked hash. The ONE
CALL_TBL handler consults it (keys <= 255 take the unchanged direct-map
path — the narrow hot path is byte-identical); both AOT backends fall
back to that handler (single source, no backend change — the differential
leg proves interp == C AOT == LLVM AOT at 600 frames). The reload fix:
the direct-map plane is memset-cleared EVERY load (fresh boots already
had zeros — byte-neutral for every banked hash; a reload now cleans the
previous cart's entries).

**4. THE MISS LAWS — FROZEN NARROW, BORN-LOUD WIDE.** An unmapped NARROW
key calls fn 0 (the legacy zero-fill law, deliberately frozen:
sentinel-filling the hashed direct-map would break every banked state
hash — pinned by the negtest on a dedicated 2-entry cart so the
asymmetry is documented fact). An unmapped WIDE key SKIPS the dispatch
and bumps a diagnostic counter (lila_table_misses reads it — the
pool_denied_total pattern: loud by documentation, soft-landing by
design). The dispatch key arithmetic is deterministic under both laws.

**5. THE HOST SURFACE — RUNTIME-RESIZABLE.** lila_table_count / get /
set / misses: the host reads the baked mapping, rebinds entries, and
GROWS the table beyond what the cart declared — the audit line's literal
ask. key <= 255 rebinds the direct-map slot IN the hashed flat image
(a live-patch in the strict sense — snapshots and hashes see it, the
same doctrine as live-patched globals); key > 255 rebinds/extends the
module-side plane (never hashed; two hosts making the same calls stay
bit-identical — the simulation effects are hashed through the fns that
run). A fresh load resets BOTH planes to the cart's baked mapping and
clears the counter. Red lines, typed by code: a table index past the
cart's count refuses (-6); a fn index past the cart's fn count refuses
(-8 — a mapping may only target this cart's fns); a new wide key past
the profile's plane refuses (-9). ABI stays 7 (additive exports); the
engine version moves 25 -> 26 (the mem probe's pin moved with it — the
two-implementation discipline; all three bench rigs rebuilt fresh).

**6. THE PROOF STACK.** Compiler: +13 tests (147 total — wide keys force
v15 + bit 7, the 65535 edge and the 65536 fire, the 255/256 boundary
(the count-wrap hazard), dup keys, the additive claim at the byte level,
the far edges: a LEGAL 65535-entry table compiles and a 65536-entry
table fires). Engine: test_tbl.zig — the 33rd suite (the wire shape, the
sparse plane's insert/lookup/replace contracts, the 7-phase dispatch
cycle on the 260-entry fixture — legacy, overflow, wide, miss — the
host surface round-trip with reload reset, determinism x2 across fresh
sequences AND across identical host-growth sequences, the stale-plane
reload law). Differential: demo/diff_tbl.lila — run_diff's 26th leg (a
four-entity drone swarm dispatched through a mixed narrow/wide/unmapped
key cycle, two dispatches per frame, 600 frames, three tiers
bit-identical; the miss ledger rides the hash chain in-language).
Negtest: v55_negtest.sh ALL GREEN — FIRED 12, GATES+GREEN 6, MISS 0
(four engine fires by code — version 16 -> ERR_VERSION, the two
symmetric bit-7 fires, the full tamper-down -> ERR_LIMIT_INSTR; six
compiler fires by name; the narrow-miss law pinned on its own cart;
the 255-entry boundary keeps wire v1). Fixture regen byte-exact;
micro.lila byte-identical (the additive claim); the golden seal re-pinned
99 -> 103 (the new .lila/.libyte pairs).

NOT claimed: the Phase-24 string plane's loc-ready text table (the named
next rung), narrowing the narrow-miss law (fn 0 is frozen — see 4),
host-side enumeration of a table's full key set (get is by key; a
reflection-style walker would ride the names trailer), a table0-count
API for wide planes beyond 8 tables (MAX_TABLES stays 8), editor-side
dispatch-table tooling (the browser compiler carries v55; its UI does
not surface table authoring).

## What's new in v54 — i64/u64, the 64-bit integer scalars (P26.4 rung 2: the language surface's second half; wire v14 + the 0xC6..0xE4 opcode family + schema tags 8/9; single-source semantics in core.zig — the interpreter and both AOT backends call the same code)

**The named rung since v53's close: "i64/u64 scalars (P26.4's second half —
the named next rung: wire v14 + an i64/u64 opcode family on the f64
two-cell precedent + both AOT backends + the loader gates)". The audit's
26.4 line: "i64/u64 scalars join the type system where the SoA width
contract allows." Landed as a full vertical slice — lexer, checker, codegen,
wire, engine, both AOT backends, the loader gates, and a differential corpus
cart — and CLOSED by a follow-on session (this one) that proved the committed
tree with a full fresh battery, rebuilt the three bench rigs the interrupted
session left at engine 24, and wrote the docs it never got to write.**

**1. THE TYPE SURFACE.** `i64` / `u64` are 64-bit integer scalars that ride
the f64 two-cell convention everywhere (lo pushed first, hi second): GLOBALS
(64-bit field windows — the width-aware LD/ST_GLBL), ENTITY FIELDS (64-bit
SoA lanes), POOL FIELDS (wire v14 pool schema vt tags 8/9 — two cell planes
each, width-aware push where b counts CELLS, PL_LD64/PL_ST64, and psort keys
with the tag-aware bias: SIGNED order for i64, raw-bit order for u64), ARRAY
elements (the v6 arrays schema's elem-width byte = 2 — LD/ST_GARR and
LD/ST_EARR move the (lo, hi) pair), fn PARAMS (exact + int widened through
I2I64/U2I64 — the arg-window cells count double) and fn RETURNS through the
hidden `__ret64` table (the same raw two-cell slot plane f64 returns already
ride — chained calls and compares on returned pairs work), and LOCALS
(typed by their initializer — `let a = 1000000i64`; with a rebind gate: an
int local cannot be rebound i64 in place — "cannot rebind local", the
checker's one-type-per-binder law).

**2. THE LITERAL SURFACE.** Decimal with suffix — `42i64`, `18446744073709551615u64`
— and hex with suffix, which is the ONLY way to spell i64::MIN bit-exactly
(`0x8000000000000000i64`; no suffix = the legacy negative-i32 hex read).
Overflow fires LOUDLY at lex time (one past MAX, both directions); a bad
character after the suffix fires too. In expressions the literals are
self-typed: an `i64` literal never mixes with `int` or `u64` implicitly.

**3. THE STRICT TYPING LAW + THE CAST LATTICE.** i64/u64 mix with NOTHING
implicitly — not int (`i64 + int` is a cast error, exactly like f64), not
each other (`i64 + u64` never mixes — the signednesses are part of the
type), not fixed, not the wide ternary (both arms must be the same wide
type). The lattice is explicit and total: `i64(x)` takes int/u64/f64 (the
retag is bit-exact; f64 truncates toward zero, NaN -> 0, saturates at
MIN/MAX); `u64(x)` takes int/i64/f64 (saturates [0, MAX]); `f64(x)` takes
int/fixed/f32/f64/i64/u64 (RNE — the 2^53+1 edge pinned: f64(9007199254740993i64)
rounds to 2^53); `int(x)` takes the wide ints too (the LOW-CELL wrap);
`i64()` and `u64()` REJECT fixed and bool (the checker fires by name);
`fixed()` still rejects them (cast to int or f64 first). Compound assigns
typecheck the same way (`+=`, `-=`, `<<=`, ...).

**4. THE SEMANTICS — SINGLE-SOURCE (the bit-identity guarantee).** Every
wide-int operation is a pub fn in runtime/src/core.zig (`i64Add` …
`i64GeU`, the six conversions) — the interpreter's hot handlers call them,
and BOTH AOT backends emit calls to the engine-exported mirrors
(`lila_i64_add` … declared in lila_aot_runtime.h, exported through
lila_aot_bridge.zig): one implementation, three tiers, bit-identical by
construction. The contracts mirror and extend the 32-bit DIV_I/MOD_I law:
arithmetic is WRAP-DEFINED (2^63 wrap pinned); `y == 0 -> 0` (div and rem,
soft-land); `i64::MIN / -1 -> i64::MIN` (the wrap); `i64::MIN % -1 -> 0`;
shift counts mask `& 63` (`1i64 << 70i64` is `1 << 6`); `>>` is ARITHMETIC
for i64 and LOGICAL for u64 (the signedness follows the OPERAND's type, not
the opcode — `_S`/`_U` compare pairs likewise); `& | ^` are sign-agnostic
(two's-complement bit-identical); NEG is the wrapping two's-complement
negation (which is how u64 subtraction is spelled: `u64_sub_wrap` = NEG-add
through the same op). The compare families drive 1-cell bools (FSM guards
on i64 fields work; the wide ternary lifts the strict same-type gate).

**5. WIRE V14 — THE LOUD VERSION GATE (the SEL_W hazard class, applied to
semantics).** The family is 31 no-operand stack ops, 0xC6..0xE4 (add/sub/
mul/div_s/div_u/mod_s/mod_u/neg/shl/shr_s/shr_u/and/or/xor/eq/ne/lt_s/
lt_u/gt_s/gt_u/le_s/le_u/ge_s/ge_u/i2i64/i642i/u2i64/f642i64/i642f64/
u642f64/f642u64), and the schema grows vt tags 8 (i64) / 9 (u64) on globals
and pool columns. ANY of the three — one wide opcode, one wide literal in
the constant pool, one tag-8/9 schema entry — forces the .libyte header to
v14; the loader's version allowlist stops at 14, so a pre-v14 runtime
rejects the header LOUDLY (ERR_VERSION) instead of soft-landing the new
opcodes as silent no-ops (arithmetic would lie — the exact trap the
unknown-op arm warns about), and a v14 cart with a tampered header down to
13 is caught by the v54 opcode/tag floor gates in the loader (ERR_BAD_HEADER
on the first 0xC6+ opcode or tag 8/9 at ver < 14). Version 15 (one past the
ceiling) rejects as ERR_VERSION. Engine version 25 (LILA_ENGINE_VERSION —
the mem probe's pin moved with it); C ABI stays 7 (no new host surface —
the family is internal; the interop layout hash moved 0xC7C37E25 ->
0x38B89815 with the fixture's lane reorder).

**6. THE ONE-CELL LAW + THE V54 BUG CLOSE.** i64/u64 ENTITY and POOL fields
default to 0 — an EXPLICIT default fires ("explicit defaults are one
32-bit cell wide by design — assign in init() instead"), the same law f64
pool fields always had. THE BUG CLOSE: an explicit non-+0.0 f64 default
used to flow SILENTLY (the low literal bits shipped — a denormal lie on
read-back); it fires now, the same law — found by this rung's own tests,
negtest-pinned as a named fire ("THE BUG CLOSE: silent non-+0.0 f64
default").

**7. THE PROOF STACK.** +28 compiler tests (235+134 — the v54_i64_tests
module): literals compile and force wire v14, hex MIN spelling, overflow
fires x2, bad suffix tail, plain carts keep their old version (the additive
claim), entity+global i64 fields, pool fields + the u64 defaults fire,
arrays, locals + the rebind gate, the arithmetic-with-int cast error, the
never-mix signedness, negation + compares, ternary same-type + the mixed
wide ternary fire, the cast lattice, shift signedness, the ret64 channel
(params and returns), the return mismatch fire, the f64-entity-default bug
close, and zero_f64_default still compiling. THE 32ND ENGINE SUITE
(runtime/src/test_i64.zig, 236 lines): the opcode family's contracts
directly against core.zig, and test_i64_fixture.lila -> test_i64_fixture.libyte
(regenerates byte-exact — GATE 0 of the negtest). THE CORPUS CART
(demo/diff_i64.lila, 187 lines — the 25th leg): the full surface exercised
every frame for 600 frames — globals, entity fields + an i64 entity array,
pool fields + psort by i64 AND u64 keys, params + returns (chained,
compared), the arithmetic family incl. the 2^63 wrap and all soft-lands,
signed vs unsigned compares on the same bit pattern, the RNE 2^53+1 edge,
the FSM on an i64 guard, the ternary, the SEL_W diamond — interp == C AOT
== LLVM AOT, first-try green. v54_negtest.sh: FIRED 13, GATES+GREEN 5,
MISS 0 — GATE 0 (fixture byte-exact), GATE 1 (determinism x2 + the
additive claim: micro.lila keeps its pre-v54 bytes), GATE 2 (the ENGINE
door: a fresh .so loads the v14 cart, runs frames, reports engine 25,
reproduces the state hash fa98d6448e00231e on a second load — plus the two
engine fires: version 15 -> ERR_VERSION, version 13 on a v14 cart ->
ERR_BAD_HEADER), eleven compiler fires BY NAME, and the green close.

**CLOSE-OUT (the interrupted session, completed):** the v54 code and the
artifact refresh landed under two UUID-message commits (f743845 + 495bfd9 —
wasm twins, liblila_c.so/.a, LilaInterop.cs/.h, fixtures, goldens re-pin
73 -> 99 with the newly committed demo .libytes, the cfg(test) gating) but
the rung's closing acts were missing — the same shape as the Task 45/v49
interruption. This session: the 27th wipe restored first-try (zig 0.16.0
sha 70e49664, rustc/cargo 1.99.1 exact, lavapipe; scripts/env_restore_27.sh
banked), the FULL battery re-proven on the committed tree, the three bench
rigs REBUILT at engine 25 (the interrupted session shipped the main .so/.a
but left runtime/bench_{default,big,huge} at engine 24 — the stale-rig
class the v50 mem probe exists to catch, and it did), the one v54 compiler
warning fixed (the unused import in the cfg(test) module — the 5 remaining
lib-test warnings pre-date v53, proven empirically at 991fd23 and left
alone), and the docs written (this entry, LANGUAGE.md's i64/u64 section +
Types rows, INTEGRATION.md's v54 row, the Task 51 worklog entry). The wasm
twin rebuilt from the closed tree is BYTE-IDENTICAL to the committed
web/lilac.wasm (sha 52ec16aa…) — the browser compiler provably carries v54.

**FULL BATTERY 8/8 (this session, on the committed tree):** lilac 235+134
zero failures; 32 engine suites (31 + test_i64); run_diff --all PASS 25
FAIL 0 (diff_i64 C:OK LLVM:OK); goldens 99 zero-drift; c_host SDK VERDICT
PASS; linkage x3 + live mem probe 2/8/24 (abi 7 / engine 25); GPU VERDICT
PASS — all nine legs on lavapipe, both pak frame hashes EXACTLY banked
(a6018c3e49a31ccf + c4ae1a564a64177e); WEB 38/38 + det x8 via the committed
splitter (406 exec lines order-exact; the five pak legs exactly banked; QP
determinism reproducing pixelHash AND state hash in a fresh chromium
process). .mjs on the recommitted twins: editor_flow 13/0, wasm_abi 143/0,
wasm_snapshot 19/0, wasm_tex 4489/0, wasm_compiler 17/0/1. Negtests v46
18, v47 9, v48 13, v49 21, v51 4, v52 4, v53 20, v54 13 — ALL GREEN.

NOT claimed: i128/u128 or a wide literal without suffix (the surface is
exactly the two types), mixed i64/f64 arithmetic (cast explicitly — the
strict law), vec8-style packed wide vectors, aggregation over i64 fields
(sum/min-max fire "needs a numeric field" — cast the low cell or
accumulate in f64), wide values in DICTS (the cell store is untyped —
narrow or split before mput), the wide ternary with different-typed arms
(deliberately strict), and editor i64/u64 field display formatting (the
inspector renders the raw cells; no wide-number pretty-printing yet).

## What's new in v53 — namespaces & visibility, the scope layer (P26.4 rung 1: library-scale name scoping for the language surface; compiler-only, zero engine bytes, zero wire changes — namespaces compile away byte-identically)

**The named rung since v52's close: "the language surface (P26.4:
namespaces/visibility, i64/u64) — now the head of the queue." The audit's
26.4 opens with the scope table: "Namespaces and visibility grow in the
checker — a scope table in front of the existing globally-unique field
registry, with the wire format untouched; private fns and fields compile
away exactly like #atoms already do." v53 lands exactly that first half;
i64/u64 stays the named next rung (it needs a wire bump — new opcodes —
which is its own vertical slice).**

**1. THE SCOPE LAYER (compiler/src/scope.rs — one new module between the
parser and synth).** `namespace N { ... }` blocks hold the library-scale
declaration kinds (entity/fn/global/struct/mixin/pool/dict/queue/stack,
plus nested namespaces — `fx::ui::count` is just a nested path); blocks
are OPEN (split a library across blocks freely). The parser records one
ScopeMark per namespaced (or `private`) declaration on the Program side
table; the scope layer then resolves every reference through the
namespace tree, qualifies the namespaced declaration names, enforces
privacy, and STRIPS — everything downstream (synth/states/gameplay/
checker/codegen/disasm/both AOT backends) sees a namespace-free Program
whose names are already final. Zero downstream changes; the marks survive
for the checker's typed rules.

**2. THE LOOKUP LAW (one rule, inner-to-outer).** A BARE name resolves in
the current namespace, then each enclosing one, then the root (inner
shadows outer). A QUALIFIED name resolves against the enclosing scopes
first, then as written — inside `fx`, `ui::count` finds `fx::ui::count`
before a root `ui` (the fixture caught the root-only reading as a real
bug on its first compile). Locals (params/let/loop vars) shadow
everything, exactly matching the checker's env-first resolution order —
the walker tracks binders as it rewrites, so `let score = 5` inside a
namespace that also has a global `score` still shadows it.

**3. VISIBILITY.** `private` on fns, globals (per-field or block-level on
the `global { }` keyword), entity fields, pool fields, arrays, pools,
dicts, structs, mixins, entities. Private = visible within the declaring
namespace tree only. Identifier-level privacy (everything except fields)
is enforced by the scope layer at rewrite time; private ENTITY/POOL
FIELDS need the CHECKER (base-variable types only exist there) — the
marker rides FieldDecl.private into FieldInfo/PoolFieldInfo, the fn and
entity namespaces ride FnInfo.ns/EntityInfo.ns, and five access paths
(read, write, spawn-init, pool-push, psort-key) fire through the shared
check_field_privacy. At the ROOT, `private` fires instead of silently
protecting nothing. The marker never reaches codegen or the wire.

**4. THE ROOT-ONLY LAW (loud, not silent).** Host entry fns
(init/start/update/draw, scene fns, table members) and host-level blocks
(game/sprite/music/scene/table/collide/level/signal/fsm/sdf/mesh/...)
live outside namespaces — the parser fires by name at the offending line
(a namespaced `fn update()` would otherwise silently never run; the
checker's entry-kind match reads the flat name). Engine-invoked LIBRARY
hooks — every-timers, collide handlers, signal handlers, level legends —
MAY be namespaced and are referenced qualified (the generated call chains
carry the mangled names consistently; the fixture exercises all of them).

**5. THE COMPILE-AWAY PROOF (the rung's crown).** The wire carries
INDICES, never names (the opt-in reflection trailer is the one exception
and its labels become the qualified spellings — better labels, a
documented divergence). So a namespaced cart and the same declarations
spelled flat at the root — SAME declaration order — compile to
BYTE-IDENTICAL .libyte files, private markers included.
demo/ns_libraries/ is that proof committed: LIBPATROL as a three-file
game (host + namespace weapons + namespace fx with the nested fx::ui,
a private entity field, a private every-timer, a private pool field, a
collide over a namespaced entity with a namespaced handler, a signal to
a namespaced handler, a root struct, a queue, a dict) and flat.lila, its
root-spelled twin — both build to game.libyte's exact bytes
(scripts/gen_v53_fixture_ns.py --check pins regen-exact AND the
byte-identity; the compiler suite carries a second, independent pair).
The fixture joins the differential corpus (24 carts): 600 frames,
interp == C AOT == LLVM AOT.

**6. THE LOUD DUPLICATE CONTRACT (a silent hazard closed).** Two
entities with the same name in the SAME scope used to compile SILENTLY —
the flat name-to-index map collapsed to the last declaration and the
first became unreachable (spawn resolved to the winner). The scope layer
now fires by name, root or namespaced ("duplicate entity 'A' in the root
namespace"), and entity/struct/mixin type-name clashes are scope-aware
(two namespaces may each have a `Vec2`; one scope may not). Namespace
members named after engine registers (cam_x/cam_y) fire too — a
namespaced cam_x would otherwise slip past the checker's literal-name
reserved check while shadowing the register inside its namespace.

**7. THE PARSER SURFACE.** `::` is one lexer token; qualified references
fold at every reference site (expressions, lvalues, spawn/for/call
statements, collide sides and handlers, signal handlers, level legends,
array/pool/dict/queue statement names, param and field types, mixin
`use`, prefab `from`), and parse_field_type resolves `a::Vec2` to
Ty::Struct directly (the parse-time registry knows the qualified
spelling) while a BARE `Vec2` inside the namespace arrives as Ty::Entity
and the scope layer flips the variant when resolution says struct.
`private` and `namespace` are CONTEXTUAL — a field named `private`
(`private: u8`) and a local named `namespace` still parse. Bare
expression-call names that spell builtins keep the root semantics (the
builtin wins in expression position; the namespaced fn is reached by
qualifying) — the v17 rule, preserved exactly.

**PROOF STACK: +28 compiler tests (235+106):** the two byte-identity
pairs (namespaces-compile-away and private-markers-compile-away), the
lookup law (inner-to-outer + locals shadow), privacy (fn/global/entity/
entity-field store+read/pool-field/root-fires), root-only contracts
(entry fns x4, host blocks x8, scene/table qualified refs), the duplicate
contract (root + namespaced + cross-namespace legality), engine hooks
through qualified names (every/collide/signal), unknown-qualified
diagnostics, kind mismatches, arrays/dicts/pools/queues in namespaces,
the struct flip, mixins/prefabs through namespaces, builtin precedence,
engine registers, and the two contextual-keyword disambiguations.
v53_negtest.sh: FIRE 20, gates+green 5 (the fixture proof, a second
independent byte-identity cart, the additive claim on a namespace-free
cart, and the double green close), MISS 0.

**Zero engine bytes, zero host bytes, zero wire changes, zero compiler
output drift for namespace-free carts** (the wire's indices never saw a
name). FULL BATTERY 8/8: lilac 235+106 (+28); 31 engine suites; run_diff
--all 24/24 (the ns fixture joins); goldens 73 zero-drift; c_host SDK
PASS; linkage x3 + live mem probe; GPU all legs; WEB via the committed
splitter; .mjs on the REBUILT wasm twin (recommitted v53-built — the
browser compiler carries the scope layer). ENVIRONMENT: the 25th wipe at
session start — restored first-try from the banked recipes, Gates 1-2
re-verified BEFORE the rung.

NOT claimed: i64/u64 scalars (the named next rung — wire v14 + an opcode
family + both AOT backends), namespaced entry fns/scene fns/table
members (deliberately root-only), #atom namespacing (the atom domains
are their namespace), dispatch tables above the 255-entry cap, the
Phase-24 string plane's loc table, editor namespace-aware navigation
(the browser compiler carries the feature; its UI does not surface it
yet), and a `use`d mixin whose own namespace differs from the entity's
as a gated leg (mechanically proven by the fixture's fx namespace but
not negtested).

## What's new in v52 — the editor's 3D viewport (P26.3 proper: the browser editor becomes the pak's third consumer; the pak tab consumes the verified views end-to-end — load, walk, dequant, upload, draw — with the LOD ladder; zero engine bytes, zero compiler bytes, zero wire changes)

**The named rung since v51's close: "the editor 3D viewport (P26.3
proper — the natural next rung, now with a proven textured+LOD
consumption pattern to follow)." Until v52 the pak's renderers were
NATIVE — the C probe (v49) and the wgpu host (v50/v51) — while the
browser editor, the tier with the richest verified render surface, drew
nothing from the container. v52 moves the whole consumption pattern
into the editor through the wasm ABI 6 surface that was already
complete (the engine verifies the lock chain and serves zero-copy
views; nothing under the engine had to move — and the compiler twin
rebuilds byte-identical at 68fdbcf, so nothing under it moved either):**

**1. THE PAK TAB (web/editor.html).** The inspector gains a fifth tab.
The viewport canvas COMMUTES between #stage and the panel — its WebGL2
context dies with innerHTML replacement, so the node is moved in and
out and never rebuilt. Open or drop any .lilapak: the bytes land on a
16-aligned grown wasm page (the aligned-cast contract), lila_pak_load
runs the whole lock chain through the engine (a refusal surfaces BY
NAME in the console), and the walk reads everything through the served
views — the LMAN JSON (the mesh render.tex binding pairs with the
exactly-one ATLS row), the 12B vert rows (pos = bb_min + q/32767 *
bb_extent in f64 -> f32, uv = raw/65535), the u32 index stream, the
meshlet rows, the 28B LOD ladder + its flat id arena, the bbox, and
the ATL1 page (8B w/h header + packed RGBA) — copied into JS-owned
arrays (wasm views die on the next grow; the viewport survives one).
The upload and draw ride the viewport's OWN WebGL2 context: 20B-stride
pos3+uv2 verts, u32 indices with one drawElements per meshlet range (a
LOD level draws its constituent ranges, exactly the native host's
law), the atlas NEAREST + ClampToEdge with the rect transform in the
shader (auv = uv * rect.wh/page + rect.xy/page — texel-exact), depth
tested LESS, and the wgpu host's ortho verbatim (a = S/128;
clip.x = a*x - 1, clip.y = -a*y + 1, clip.z = j*z; the pan rides
col3). Meshes without a tex binding draw a flat tint — a viewer
nicety, explicitly NOT a banked path. The controls: mesh select, LOD
select (auto / full / LODk — auto shows the live pick), the camera
scale S slider with the pick readout, drag-pan and wheel-zoom
(interactive only — the gate legs pin the fixed T=0 camera).

**2. THE FIVE GATE LEGS (verify_web.sh, `&pak=webquilt` +
pakS/paklod).** QP_f1: the textured full render at S=4096 — 15
texel-exact probes (the quadrant-boundary cells are the off-by-one
pins), the full-image impossible-color scan (bg + the rect's four
colors, nothing else), the tamper refusal (-8 BY NAME, nothing
installed), and the reload identity (clear -> reload -> the RE-WALKED
views re-render bit-identical). QL2_f1: the explicit mid level no
budget walk can reach — the merge log's per-level errors are not
monotone. QS128/QS260/QS384_f1: the AUTO selection legs (LOD0 with 93
solid cells and real holes / LOD4 the terminal cluster / the full
fallback), the live pick asserted against the banked policy
(err_px = max_error * 2*S, first level under the 4px budget, else
full). All five carry the pixel hash; QP's determinism is checked in a
fresh chromium process (pixelHash AND state hash — the rung's one
real bug was exactly here: the pak loop initially let the main loop's
GATE variable leak through, so the legs booted the pgx cart while the
determinism check booted the quilt cart — every pak probe still passed
because the pak plane is cart-orthogonal, but the state hashes
disagreed and the gate failed. The fix is one line; the gate caught
it, which is the gate doing its job).

**3. THE THREE-WAY PIN, in the browser.** probe_pak2_calc.py --emit
(the file-side derivation — ONE code path with the native leg's banked
source) writes quilt_expectations.json; the leg re-derives the shape
and the cell coverage and the colors LIVE from the engine's views (the
in-page walk: pixel -> cell -> coverage -> texel, the instrument's
rule ported to JS); the GPU readback must match BOTH, tol 0 — and a
probe's ok flag flips if EITHER the GPU or the walk disagrees with the
file. The shape pin asserts the region table, the mesh feed, the
meshlet rows, the ladder ids + max_error BITS, the bbox f32s, the
atlas page and rect, and the manifest needle — live views vs the file
derivation.

**4. THE WASM TWINS (wasm_abi_test.mjs, 119 -> 143).** The quilt's
exact views: the region table (9 tags/idx/lens), the ladder (5 levels
— ids + bit-exact max_error — and the 16-id arena), the atlas page
header + the four quadrant corner texels + the ATLS row, the LMAN
render/tex needle, the UV anchors (row 0 the origin, row 341 the
(65535,65535) far corner — the forge clusters rows BY MESHLET, not
OBJ order, a fact the first draft's twin got wrong and the engine
caught), and the quilt's own tamper/clear/reload contract. v49's
negtest count pin moves 119 -> 143 with the rung.

**5. v52_negtest.sh (FIRE 4, gates 4).** The quilt regen pin (an
editor rung moved the fixture by zero bytes), the instrument's
determinism x2, the QP green baseline, and FOUR mutations through the
SAME chromium door the gate drives: a flipped expectation color (the
GPU probe AND the walk both bite), a flipped ladder id (the shape pin
fires by name), a tampered SERVED pak (the load refuses by name at the
editor's own door), a 1-texel ATLS rect lie (the boundary probes bite)
— then the green close.

FULL BATTERY 8/8: lilac 235+78; 31 engine suites (the engine
untouched); run_diff --all 23/23; goldens 73 zero-drift; c_host SDK
PASS; linkage x3 + the pinned mem probe (2/8/24, abi 7/engine 24); GPU
PASS ALL NINE legs (both pak hashes exactly banked a6018c3e49a31ccf +
c4ae1a564a64177e, refusals end-to-end); WEB 38/38 + det x8 (the five
pak legs + QP determinism join the 25 main legs and seven det checks);
.mjs exactly banked (editor_flow 13/0, wasm_abi 143/0 — the quilt
twins, wasm_snapshot 19/0, wasm_tex 4489/0, wasm_compiler 17/0/1);
v46/v47/v48/v49/v51/v52 negtests ALL GREEN (18/9/13/21/4/4). The web
gate's stage split re-derived against the grown gate (406 executable
lines, coverage proof order-exact, four stages). ENVIRONMENT: the 24th
wipe at session start (zig/cargo/lavapipe gone, chromium survived) —
restored first-try from the banked recipes, Gates 1-2 re-verified
BEFORE the rung.

NOT claimed: orbit/rotation cameras (the ortho top-down is the pinned
law), the flat-tint fallback as a verified path, error-bounded
SIMPLIFIED LOD geometry, mipmap/LOD-chain sampling, morph targets, the
#mesh-name selector, multi-mesh files as a gated leg, slerp (nlerp is
the documented law), GPU-side skinning, a dedicated clip-driving GPU
leg, streaming, decoded views for non-MESH sections, a GPU-uploader
host leg.

## What's new in v51 — the pak's texture + LOD consumer legs (textured pak rendering + LOD-selection draws: the named pak follow-ups since v50's close; the forge grows a mesh→tex binding; the wgpu host samples the ATL1 page and selects between LOD levels; zero engine bytes, zero ABI changes, zero wire changes)

**The named rung since v50's close: "textured pak rendering and
LOD-selection draws as the natural pak follow-ups." Until v51 the
ATLS/ATL1 regions were verified bytes NO renderer sampled, and the LOD
ladder was validated + counted but never SELECTED between. v51 closes
both — through the SAME ABI (the consumer surface was already complete:
the u16 UVs ride the packed vert rows, the ladder serves
`lila_pak_mesh_lods/_lod_ids`, the regions serve `region_ptr`; the
engine treats LMAN as opaque bytes, so nothing under it had to move):**

**1. THE FORGE BINDING (compiler/src/forge/mod.rs).** The assets mapping
grows `mesh Quilt = quilt.obj tex #tex0` — an optional trailing `tex
#name` that binds the mesh's UVs to a SPRITE-BOUND ATLAS TEXTURE (the
only kind with an ATLS rect to sample; a standalone `texture` entry or
a PGX fires a named build error). The manifest's mesh render block
becomes `{"kind":"mesh","tex":N}` (N = the texture's ordinal in
textures[]; the host pairs it with the ATLS row's own tex field to get
the rect). The binding is ADDITIVE: bare-path mappings parse
byte-identically, and `gen_v49_fixture_pak.py --check` proves the
committed forge_pak outputs did not move by one byte.

**2. THE FIXTURE (demo/forge_quilt/, scripts/gen_v51_fixture_pak.py
--check pins the regen byte-exact).** The quilt: a 16x16-cell dyadic
height field (cell 1/256, h = ((i*j)%7)/256) with vt UVs (i/16, j/16)
mapping every cell onto texel (i//2, j//2) of the 8x8 four-quadrant art
— cell centers land EXACTLY on texel centers (quarter-texel margins),
so a NEAREST sample is texel-exact. 289 verts / 512 tris / 6 meshlets /
a REAL 5-level LOD ladder ({1,2}, {4,5}, {0,3}, {1,2,0,3}, all-6 —
distinct id sets at every level; the v50 fixture could only validate +
count its degenerate 1-level ladder). The atlas family (PALT/BANK/TSDF/
TNRM/ATL1/ATLS/PGXS) is byte-identical to the v49 fixture's — same art,
same page, same rect (1,1 8x8).

**3. THE TEXTURED RENDER (`--probe-pak2 --pak <game.lilapak>`, gate 9
of verify_gpu.sh).** The host reads the binding, the ATLS row, and the
ATL1 texels THROUGH THE ENGINE'S REGION VIEWS (never the file), uploads
the 1024x10 page straight off the borrowed view (`queue.write_texture`
with the 8B w/h header as the layout offset; bytes_per_row 4096 is
256-aligned by the page's own width — the alignment law is what makes
the borrow sound), and draws the dequantized verts + u16 UVs
NEAREST-SAMPLED through the rect transform (a uniform: uv*rect.wh/page
+ rect.xy/page). 15 texel-exact probes; the QUADRANT-BOUNDARY cells are
the off-by-one pins (a rect lie of one texel flips them to the
neighbor's solid color). The full-image impossible-color scan: every
pixel of every pass must be the background or one of the rect's four
colors — a bilinear bleed, a rect lie, or a corrupted uv path renders
an impossible color and fails.

**4. THE LOD-SELECTION DRAWS.** The ladder is a merge LOG (each level =
the cluster one merge created; its ids are THE MESHLETS TO DRAW — the
lila.h contract, "0 levels = full detail"). The per-level pass draws
EVERY level's constituent meshlet ranges and pins the coverage cell by
cell (a cell is SOLID iff both its tris ride the level's ranges, EMPTY
iff neither; half cells are excluded — the cell center sits on the
split diagonal). The selection pass exercises the documented host
policy: at camera scale S, err_px(level) = max_error * 2*S; draw the
FIRST level that fits the card's 4px budget (lod_max_err_px — the same
number the forge gated the ladder with), else the full mesh. Three
cameras: S=128 picks LOD0 (93 of 256 cells — REAL holes), S=260 picks
LOD4 (the terminal cluster), S=384 fits nothing (the fallback). The
merge log's per-level errors are NOT monotone (each is its own merge's
bound growth), so mid levels are unreachable by any budget walk on this
fixture — the per-level pass draws them explicitly, and the docs own
this honestly.

**5. THE THREE-WAY PIN (the v50 discipline, extended).**
`scripts/probe_pak2_calc.py` (an independent pure-Python walk of the
committed file: LPAK/TOC/FGM1/ATLS/ATL1, the texel mapping, the
per-level coverage sets, the selection picks) derives the banked tables;
the leg re-derives them LIVE from the engine's views in f64 (the cells'
coverage from the meshlet ranges + the index stream, the colors from
the uv rule + the ATL1 view's own bytes); the GPU pixels must match
both. The ladder's id lists + max_error BITS are banked too (the
engine's LodView rows are the file's own f32s — any repack drift
fails). 50 probes total (15 textured + 23 per-level + 12 selection), 0
fails, plus the scan on all 9 render passes and the drawn-tri-count
asserts per level (192/124/196/388/512).

**6. THE DISCIPLINE RED LINES, through the textured chair.** A
misaligned buffer fires -27 BY NAME; a tampered ATL1 payload fires -8
BY NAME (the offset read from the file's own TOC row — the renderer
never samples unverified texels); a failed load installs NOTHING; a
cart re-init CLEARS the plane; a reload re-renders all 9 passes
bit-identically (the combined frame hash, cross-process pinned by the
gate); `lila_pak_clear` drops it. END-TO-END in the gate: a tampered
pak FILE (one flipped byte in the ATL1 page's padding row) makes the
whole process exit nonzero with the named code.

**7. v51_negtest.sh (FIRE 4, gates 3).** The forge door's loud contract
for the NEW binding (unknown tex name, standalone-texture binding, bad
trailing keyword, missing name — each BY NAME through `lilac forge` on
staged mapping variants), the quilt regen pin, the v49 additivity pin,
and the derivation instrument's determinism (x2). The engine's own
27-code ledger is v49_negtest's (unchanged — zero engine bytes this
rung); the GPU door's tampered-ATL1 refusal is gate 9's, end-to-end.

FULL BATTERY 8/8: lilac 235+78 (+1); 31 engine suites (the engine
untouched); run_diff --all 23/23; goldens 73 zero-drift; c_host SDK
PASS; linkage x3 + live mem 2/8/24; GPU PASS ALL NINE legs (the new
textured+LOD leg: 50 probes, cross-process hash c4ae1a564a64177e, the
tampered-ATL1 refusal); WEB 32/32 + det x7; .mjs battery exactly banked
(editor_flow 13/0, wasm_abi 119/0, wasm_snapshot 19/0, wasm_tex 4489/0,
wasm_compiler 17/0/1 — web/lilac.wasm recommitted v51-built: the
compiler changed, so the wasm twin shifts by rustc's content-derived
crate metadata, module compiles corpus byte-identical to the CLI).
v46/v47/v48/v49/v51 negtests ALL GREEN (18/9/13/21/4). Zero engine
bytes, zero browser bytes, zero wire changes, zero ABI movement.

NOT claimed: the editor 3D viewport (P26.3 proper — the natural next
rung) and the language surface (P26.4: namespaces/visibility, i64/u64).
Still named on the pak plane: streaming (region-level lazy decode),
decoded views for non-MESH sections (PALT/BANK/TSDF/TNRM stay verified
bytes — the host decodes), morph targets, the #mesh-name selector,
multi-mesh files, slerp (nlerp is the documented law), GPU-side
skinning, a dedicated clip-driving GPU leg, a GPU-uploader host leg,
error-bounded SIMPLIFIED geometry for LOD levels (the committed
contract draws constituent meshlet ranges — decimation that GENERATES
coarser triangles is the named follow-up), and mipmap/LOD-chain
sampling (the leg pins NEAREST; filtered chains stay host policy).

## What's new in v50 — the pack's first renderer (P26.3's on-ramp: the wgpu host consumes the verified views — a .lilapak finally drawn by a real GPU API; the flat-interpolation trap found and routed around; the stale GPU rig found, refreshed, and pinned; zero engine bytes, zero browser bytes, zero wire changes)

**The named rung since v49's close: "the pak's FIRST RENDERER (the wgpu
host or the editor consuming the views) as the natural P26.3 on-ramp."
v50 picks the wgpu host — it already has the depth-tested pipeline, the
gate, and the headless proof culture. Until v50 the lila_pak_* surface
was proven by probe (C) and by browser twins (address decode) but
NOTHING drew a single triangle from it:**

**1. THE RENDER LEG (`--probe-pak --pak <game.lilapak>` on the wgpu
host, gate 8 of verify_gpu.sh).** dlopen the engine, `lila_pak_load`
the committed `demo/forge_pak/game.lilapak` out of a 16-byte-ALIGNED
host buffer (std::alloc with the ABI's explicit alignment — Vec's
alignment is an implementation detail, not a promise; the engine's -27
fires on exactly that class), then the full render walk: dequantize
both meshes through `lila_pak_mesh_bbox` (the recipe stays the host's
business — the manifest doctrine), upload, and draw DEPTH-TESTED on a
dedicated 512x512 target. The fixed camera is hand-derived: beads
S=2048 at world [16,144]^2 (nearer), lattice S=0.5 at [128,256]^2
(farther), an overlap square where a broken depth test paints the far
mesh over the near one — the M5 proof shape. TWO renders: the INDEXED
tinted render (the ZERO-COPY proof: the index buffers upload straight
off the engine's BORROWED views — no host-side copy, no repack; the
16-byte alignment law is what makes the borrow sound) and the EXPLODED
ladder render (the height colors, below). 26 probes, 0 fails:
9 indexed coverage/depth + 17 ladder color/walk.

**2. THE FLAT-INTERPOLATION TRAP (the rung's real find, characterized
by bisect the way vs_shadow's helper-call trap was).** The first draft
shaded each triangle by its provoking vertex's raw i16 z quant through
an @interpolate(flat) i32 attribute. On this stack (llvmpipe / wgpu 30)
the flat value tracked NO provoking convention: the SAME pixel resolved
to different vertices across two diagnostic builds whose only diff was
the attribute's VALUE (a qz-keyed palette said LAST-vertex, an
ordinal-keyed palette said FIRST-vertex, and one probe resolved to a
vertex not in its covering triangle at all — a value-dependent
garbage class, the vs_shadow trap's sibling). THE ROUTE-AROUND: the
host EXPLODES the index stream into per-triangle rows carrying the
tri's color value on ALL THREE verts — smooth interpolation of three
equal values IS the constant (a few ulps of error, snapped back by
floor(q + 0.5) in the fragment), and the provoking convention becomes
HOST-side code (the last-indexed vertex — what the banked table was
derived under). Anything off the 7-value height ladder both fixtures
quantize to (0, 5461, 10922, 16384, 21845, 27306, 32767) renders
MAGENTA — an impossible color the full-image scan trips on (0 pixels).

**3. THE THREE-WAY PIN.** `scripts/probe_pak_calc.py` (committed — an
INDEPENDENT pure-Python walk of the committed .lilapak: LPAK header,
TOC rows, FGM1 decode, exact f64 point-in-triangle) derives the banked
17-row probe table — covering-tri ordinals INCLUDED (an index stream
served from the wrong offset fails even if the pixels happen not to).
The leg re-derives the table LIVE from the engine's views in f64, and
the GPU pixels must match both. File-side derivation, engine-side
derivation, rendered output: three implementations, one table.

**4. THE DISCIPLINE RED LINES, through the renderer chair this time.**
A misaligned buffer fires -27 BY NAME; a tampered payload -8 BY NAME;
a failed load installs NOTHING (every query still says -1); a cart
load CLEARS the plane (the pairing rule); a reload re-installs and
re-renders BIT-IDENTICAL hashes; `lila_pak_clear` drops it. And
END-TO-END in the gate: a tampered pak FILE makes the whole PROCESS
exit nonzero with the named code — a renderer that draws unverified
bytes cannot pass this leg. Plus the feed-shape asserts (10 regions;
LMAN len 1516 carrying the cart sha hex + the entity bindings;
353/512/8/0 LODs + 88/128/2/1; bbox BITS exact; meshlet tiling sums;
the beads LOD ladder over both meshlets) and the dequant anchor (the
origin vert's q is exactly zero — dequant(bb_min) is bb_min,
bit-exact).

**5. THE STALE RIG (found while landing the leg — the GPU gate had
been driving a v35-ERA engine since v35).** The committed
runtime/bench_{default,big,huge}/liblila_all.so trio predated every
rung since v35: linkage passed (the binaries still resolve
liblila_all.so), the mem tiers passed (2/8/24 never changed), and
nothing else looked — four rungs of engine growth, including the whole
pak surface, invisible to the GPU gate. THE FIX, three parts: the trio
is recommitted battery-built at abi 7 / engine 24; verify_gpu.sh now
REBUILDS bench_default's .so itself before the pak leg (the staleness
guard — a stale rig dies at dlopen with "missing export
lila_pak_load", loud); and profile_mem_probe.c PINS abi/engine (the
two-implementation discipline — every ENGINE_VERSION bump must touch
the probe too, or the battery says so, loudly). Also removed: the four
unreferenced v26.3-era liblila_c.so leftovers (bench_default/big/huge
+ runtime/bench_lila_c.so — no binary NEEDS them since the v26.5
aot_all switch; the filename is never matched by any loader query;
proven by NEEDED/RUNPATH analysis of all three bench binaries).

FULL BATTERY 8/8: lilac 234+78; 31 engine suites; run_diff --all
23/23; goldens 73 zero-drift; c_host SDK PASS; linkage x3 + the PINNED
mem probe (2/8/24, abi 7/engine 24); GPU PASS ALL EIGHT legs (probe +
determinism + cross-process + atlas + textured-3D + skin + shadow +
the pak render, cross-process hash a6018c3e49a31ccf, tampered-pak
refusal by name); WEB 32/32 + det x7; .mjs battery banked; v46/v47/
v48/v49 negtests ALL GREEN together. Zero engine bytes, zero browser
bytes, zero wire changes.

NOT claimed: the editor 3D viewport (P26.3 proper — the natural next
rung), textured pak rendering (this leg is flat/ladder-colored; the
ATLS/PGX regions stay verified bytes), LOD selection driving a real
draw (the ladder is validated and counted, not selected between),
streaming, decoded views for non-MESH sections, and a
provoking-vertex convention on the GPU (the trap makes the host-side
convention the documented law; a flat attribute stays a named
candidate to re-characterize on a different stack).

## What's new in v49 — the sealed pack: .lilapak (P26.1 — the forge's sidecars become ONE digest-locked container, and the ENGINE becomes its runtime consumer: verify once at load, serve zero-copy views forever after; ABI 7 / wasm 6, zero hashed-image bytes, zero wire changes)

**The named rung since v48's close: ".lilapak (P26.1: region manifests +
FGM1's runtime consumer)." Until v49 the forge shipped TWO LOOSE FILES
(game.forgepack + game.lilamanifest) whose integrity lived in a JSON
field hosts were trusted to check, and the only FGM1 readers were the
Unity/Unreal importers — every host re-implementing the section walk,
nothing verifying integrity at load. v49 closes both halves at once:**

**1. THE CONTAINER (compiler/src/forge/pak.rs — `lilac forge` now
writes `game.lilapak` alongside the loose pair).** LPAK1: a 48-byte
header (magic, version 1, flags 0, region count, TOC offset 48, the
TOC's own sha256), then a 48-byte-per-region manifest (tag, per-tag
index, 16-byte-aligned offset, length, the region's sha256), then the
payloads. Region 0 is ALWAYS the JSON manifest itself ("LMAN" — the
decisions lockfile rides INSIDE, digest-locked like everything else;
its `libyte_sha256` binds the pak to the cartridge); regions 1..n are
the forgepack's sections IN DIRECTORY ORDER, byte-identical payloads —
one forge, one set of section bytes, two container doors. THE LOCK
CHAIN, three links: TOC bytes ← header digest; region bytes ← TOC row
digests; decisions JSON ← the LMAN region's digest (which pins
libyte + forgepack in turn). Tamper any byte anywhere and the load
refuses, by name. The 16-byte alignment law lets a host hand the whole
file to a GPU uploader or mmap it and slice regions without copies.
The hand-rolled sha256 now lives ONCE (mod.rs's hex form delegates to
pak.rs's raw form — the digest the TOC stores).

**2. THE RUNTIME CONSUMER (runtime/src/pak.zig — the engine's plane,
exported as the `lila_pak_*` C surface, ABI 7; thin wasm twins, wasm
ABI 6).** `lila_pak_load(ptr, len)` verifies the whole lock chain PLUS
the FGM1 mesh contract (the runtime half of mesh.rs::emit: layout
arithmetic in u64 so hostile counts cannot wrap on wasm32's 32-bit
usize, meshlet tri/vert ranges must TILE their streams exactly — the
writer partitions, a gap or overlap is a tamper signature — indices in
range, finite bounds, LOD ids valid and unique per level, and the whole
extent must land EXACTLY on the region end), then serves ZERO-COPY
views into the HOST's borrowed buffer: packed vert rows, u32 indices,
the 32-byte MeshletView table BYTE-FOR-CELL (extern struct, no copy),
the LOD ladder repacked into fixed 28-byte rows + a flat id arena, and
the bbox for the dequant recipe (pos = bb_min + q/32767 * bb_extent —
presentation stays the host's business, the manifest doctrine). The
plane follows the texmap rules exactly: OUTSIDE c.mem (never hashed,
never snapshotted, never on the wire), borrowed not copied (16-byte
alignment contract — malloc'd blocks and mapped files qualify), LOUD
at the door (27 NAMED codes via `lila_pak_error_name`; a failed load
installs NOTHING), and CLEARED ON EVERY CART LOAD (the manifest pins
the PREVIOUS cart's sha — a stale pairing is a silent content bug).
The loader clears the plane one line under texmap's own reset.

**3. THE REAL FIND THIS RUNG'S COMPLETION MADE: the committed pak.zig
DID NOT COMPILE ON wasm32.** The native build masked it — the FGM1
extent math is deliberately u64 (the anti-wrap rule), but three
pointer-add sites fed those u64s straight into `ptr + offset`, which
x86_64's 64-bit usize accepts silently and wasm32's 32-bit usize
REFUSES at compile time. The previous session committed the code having
built only the native tier — the browser tier's first build caught it
(this completion session). Fixed with bounds-proven usize casts (every
offset is validated < region len ≤ u32 before the cast can run); the
wasm module builds and the address twins are proven live (below). The
class is the v25 soname lesson again, one tier over: a surface claimed
on both tiers is only proven when BOTH tiers build.

**4. THE PROOF STACK.** +5 compiler tests (234: FIPS sha256 vectors,
the LPAK layout pins, the two-door byte-identity at container scale,
the lock-chain fires, the fingerprint's stability). The engine suite
grows to 31 (test_pak: 8 tests — the committed fixture loads and serves
cross-producer, the coherent-lie battery, the LOD ladder, the tiling
walks, the name ledger; +1 wasm-suite test for the value twins).
THE RUNTIME CELL PROBE (`scripts/pakprobe.c` — dlopen the committed
liblila_c.so, 71 checks): the region manifest, region 0 IS the
committed manifest's bytes, EVERY pak region IS its FGP1 section
payload (the two-door claim, runtime side), hand-derived counts
(lattice 353/512/8/0 LODs; beads 88/128/2/1), the tiling sums, the
DYADIC DEQUANT recipe on beads (bbox bit-exact, all 88 dequantized
verts on source positions, all 81 covered, the origin vert's q cells
EXACTLY zero), zero-copy bounds, the 27-code ledger, both tamper fires,
the CART PAIRING (the probe hashes the cart in C and finds its hex in
the manifest bytes), and the CART-LOAD RESET. THE BROWSER TIER
(wasm_abi_test.mjs grows 92 → 119): the same committed pak written into
linear memory at a 16-aligned page, loaded through the twin, the region
rows + views + the named fire read back through the DataView — the
address twins' decode, live. THE NEGATIVE BATTERY
(`scripts/v49_negtest.sh`: FIRE 21, gates 8, green re-runs x2): every
corruption is DIGEST-RESEALED so the shallow layers pass and the DEEP
fires are the ones proven — the FGM1 contract (magic, empty, non-finite
bbox, index range, BOTH tiling lies, the extent lie, the trailing-byte
law, LOD id + bound), the container (magic, version, truncation, the
256-region cap, TOC + payload tamper, the COHERENT bounds/overlap/
misalignment lies, the misaligned BUFFER, the not-loaded query) — each
through the ENGINE, by name. THE FIXTURE (demo/forge_pak): the
committed lattice (P26.2's exact FGM1) + beads.obj — a dyadic 8x8
height field chosen SMALL enough that the LOD ladder's first cluster
merge stays inside the desktop card's budget (the lattice is 16 world
units: its first merge blows it, 0 LODs — also a legal, probe-checked
expectation) + the atlas family; regen byte-exact via
`gen_v49_fixture_pak.py --check` (this completion fixed the check's own
staging bug: an off-by-one path rewrite plus a symlink the sandbox
policy blocks — a plain copy tree now, no rewrites; the fixture itself
was regen-exact all along).

**5. THE SURFACE DOCS.** hosting/include/lila.h declares the full pak
surface (ABI 7: the two view structs byte-for-byte, the pointer
contract, the install discipline); FORGE.md documents the container +
the engine door; the CLI's third output and the report line updated.
The wasm twins' comment fixed (28-byte LOD rows, not 24).

FULL BATTERY 8/8 (this completion session, 20th+21st-wipe restores — the
latter hit mid-session, before the battery): lilac
234+78 (+5); 31 engine suites; run_diff 23/23; goldens 73 zero-drift;
c_host SDK PASS; linkage x3 + live mem 2/8/24; GPU PASS all seven legs
(lavapipe); WEB 32/32 + det x7; .mjs battery (editor_flow 13/0,
wasm_abi 119/0 (+27), wasm_snapshot 19/0, wasm_tex 4489/0,
wasm_compiler 17/0/1 on the recommitted module). v46/v47/v48/v49
negtests ALL GREEN together (18+9+13+21 fires). Artifacts recommitted
battery-built (web/lila.wasm, web/lilac.wasm, liblila_c.so, liblila_c.a
— the .a the known embedded build-metadata class).
NOT claimed: the editor UI consuming the pak (the wgpu host / editor
rendering FROM the views — P26.3's rung), streaming (the pak is
load-whole; region-level lazy decode is a named candidate), a
GPU-uploader host leg (the alignment law is designed for it, unproven
on a real GPU), pack-side PGX/ATLAS runtime consumers beyond the mesh
views (the sections are served as verified bytes; only MESH gets
decoded views), and compression (regions are stored uncompressed —
the forge's own formats are the compression).

## What's new in v48.1 — the pre-P26.1 hygiene rung (the differential corpus restored to its intended 23; the web gate's cold-start flake gets the leg-level retry the det legs already had; three env-coupling traps closed; zero engine bytes, zero browser bytes, behavior-neutral compiler bytes)

**The user-named rung before P26.1 (.lilapak): "look at the codebase and
fix anything that needs fixing." Four real finds, all closed the same
session, all proven by the full battery:**

**1. THE DIFFERENTIAL FIXTURE ARM WAS RUNNING 1-OF-4 SINCE THE BEGINNING.**
`run_diff.sh`'s FIX loop looked for its four rebuild-from-source fixtures
in `runtime/src/` — but three of them (test_f32_fixture,
test_states_fixture, test_v20_fixture) live in `demo/`, as their own suite
docstrings (test_f32.zig, test_states.zig, test_v20.zig) have always
said. The single-path lookup plus a silent `[ -f ] || continue` skipped
all three on every run since the fixtures were first committed; the
"20/20" PASS line absorbed the rot (the intended corpus is 23: 18 carts +
bench_cpu + 4 fixtures). The fix: a two-path lookup (runtime/src/ then
demo/) and a LOUD miss — a listed fixture with no source anywhere is now
a gate failure, never a skip; the same loudness now guards the CARTS
list. All three restored fixtures pass C + LLVM AOT bit-identity at 600
frames (the committed `.libyte` binaries stay untouched — the engine
suites pin their semantics against the committed blobs, and the
committed-vs-fresh drift is the documented tolerated class).

**2. THE WEB GATE'S COLD-START FLAKE COULD FAIL A WHOLE RUN.** The 32
main legs had NO leg-level retry: run_gate retries once internally (2
fresh chromium boots), but a pressure window kills BOTH boots — observed
twice in this session's restore battery (a different PGX leg each time,
always the error-JSON verdict `{fail:1, error}` with no probes/hash).
The det legs already documented the class and retried it ("the
documented cold-start flake class gets ONE retry per determinism run");
the main legs now get the same ONE retry — and ONLY for the transient
class (empty / PARSE_FAIL / the error key; a genuine probe fail or a
cross-tier hash mismatch NEVER retries — those are the gate's
substance). The KeyError traceback noise in the probes count died with
`j.get('probes')`. Battery evidence: two consecutive full 32/32 + det
x7 runs after the fix.

**3. THREE ENV-COUPLING TRAPS IN THE NEGTESTS.** v46/v47/v48_negtest.sh
hard-coded `target/debug/lilac` — an artifact NO gate builds (verify.sh
builds release) — so any fresh env restore (this was the 19th) died with
a confusing "cart did not build" instead of a battery verdict. All three
now resolve release-first, fall back to debug, and fail LOUD with the
build command when neither exists. The negtest needles are stderr text,
profile-independent: v46 FIRE 18 / 6 gates, v47 FIRE 9 / 8, v48 FIRE 13
/ 11 — exactly banked on the release binary.

**4. THE WARNING LEDGER CLEARED.** The compiler carried one `unused_mut`
(checker/mod.rs — the reachability closure captures only shared refs);
the wgpu host carried two `dead_code` warnings (Engine.dl_dropped_total
+ Engine.input_set: loaded-never-called fn pointers, removed with their
type aliases — the host now validates exactly the ABI it calls, and the
dropped_total/input symbols stay covered by the c_host SDK gate and the
wasm_abi battery; Gpu.raw_capacity/mesh_raw_capacity/light_ubuf/
shadow_tex: stored-never-read bookkeeping, removed — the resources stay
process-alive through their bind groups and THE ONE VIEW). Both builds
are now zero-warning; `web/lilac.wasm` recommitted v48.1-built (the
byte shift is rustc's content-derived crate metadata, not codegen —
wasm_compiler_test 17/0/1: the module compiles the corpus byte-identical
to the native CLI; editor_flow 13/0 on the recommitted module).

FULL BATTERY 8/8 on the fixed tree: lilac 229+78; 30 engine suites/697;
run_diff 23/23 (the restored corpus — proven three ways: per-cart batches,
then the fixed `--all` END-TO-END in one 48s invocation, the new guards
exercised as written); goldens 73 zero-drift; c_host SDK PASS; linkage x3
+ live mem 2/8/24; GPU PASS
all seven legs (lavapipe, 19th-wipe restore); WEB 32/32 + det x7, TWICE
in a row after the fix, via the regenerated split_gate_v46.py (coverage
proof 365 executable lines order-exact over the 644-line gate, stage
scripts deleted after the run); .mjs battery exactly
banked (editor_flow 13/0, wasm_abi 92/0, wasm_snapshot 19/0, wasm_tex
4489/0, wasm_compiler 17/0/1). Zero engine bytes, zero browser bytes.
NOT claimed: nothing new — the P26.1 rung (.lilapak: region manifests +
FGM1's runtime consumer) remains the named next step, now on a tree
whose gates say what they run and run what they list.

## What's new in v48 — the clips land (animation clips + the node rest TRS import through the CARTRIDGE as baked chassis/grids/tracks arrays, posed by the standing v12 vocabulary plus an AUTHORED NLERP through the f32 software ops; slots re-ordered PARENTS-FIRST; zero engine bytes, zero host bytes, zero wire changes, the posed cells proven hand-derivable at runtime)

**The named v47 queue rung, landed: v47 shipped the rig and named the
follow-up — "animation clips (node rest TRS, channels, samplers; the
report note rides every import that drops them)." v48 lands the clips
in the same cartridge doctrine: THE AUTHOR CONSUMES KEYFRAME DATA, THE
STANDING OPS POSE IT. A skinned glTF carrying `animations` now grows
the landing from four arrays to seven plus three per clip —
`<name>_par` (1 cell/joint: the parent joint's SLOT as a fixed-integer
cell, slot×256, the root row -256; int() recovers it), `<name>_rtr`
(3 cells/joint: the node rest translation, Q24.8 file units),
`<name>_rqt` (4 cells/joint: the node rest rotation, Q24.8, glTF xyzw
= the LILA quat order CELL-FOR-CELL), and per clip `<name>_c<i>_t`
(the SHARED keyframe grid, Q24.8 SECONDS, strictly increasing),
`<name>_c<i>_tr` / `<name>_c<i>_rq` (the tracks, keyframe-major
— row `(k*nj + j)` — with an unanimated joint's row landing as its
REST value repeated: a CONSTANT TRACK, so the authored interp loop
stays branchless).**

**THE PARENTS-FIRST SLOT ORDER.** glTF's skin `joints` order is
arbitrary; a general authored chain walk needs parents posed before
children. The importer re-orders slots by (node depth, original slot)
— a stable sort — and REMAPS EVERY SLOT-INDEXED ARRAY INTO ONE SPACE:
the jw joint ids, the IBMs, the rest TRS, the parents, the clip track
rows. The authored chain walk is then ONE plain forward loop
(`par[j] < j` always, `M_j = M_{par[j]} * L_j` via m4mul, the root a
16-cell copy); the report names the re-ordering when it is
non-identity. Non-joint ANCESTORS of joints must be rest-identity
(a named fire otherwise — the walk composes joints only; include the
ancestor in the skin or export it identity), and JOINTS land TRS-only
(`matrix` joints fire even when identity — the rest arrays need the
decomposed components).

**THE AUTHORING RECIPE, three laws** (demo/forge_clips/clip_walk.lila
is the committed reference; LANGUAGE.md carries the full text):
(1) POSE FROM THE BIND COPY — the v34/v47 doctrine, unchanged;
(2) TRANSLATIONS INTERP IN PURE FIXED ALGEBRA — the span search
stops at nk-2 (rows k and k+1 always exist), PAST THE LAST KEY THE
POSE HOLDS, alpha is a fixed div of the grid cells, the lerp a fixed
mul + add; (3) ROTATIONS INTERP AS NLERP THROUGH THE f32 SOFTWARE OPS
— LILA has NO slerp opcode, so the named divergence vs glTF's
LINEAR-on-rotation (slerp) is bounded by the keyframe angle and
DOCUMENTED — and the normalize before m4qt is MANDATORY (m4qt assumes
a unit quat: an un-normalized lerp of two unit quats shrinks the pose
by up to 1-cos(θ/4)). The nlerp lives in its own `fn` (~14 of the 32
local slots a frame may hold — "split the fn" is the compiler's own
advice, and the recipe teaches it).

**THE LOUD CONTRACT:** matrix joints; non-identity scale on the rig
chain (the v12 compose is T*R); non-identity non-joint ancestors;
channel path `scale`; channel path `weights` (morph targets have no
consumer); interpolation STEP / CUBICSPLINE (LINEAR is the claimed
mode — bake them to linear keys at export); per-sampler input
divergence (a LILA clip is ONE shared keyframe grid — every sampler
must reference a byte-identical input accessor, VALIDATED BEFORE THE
CROSS-COMPARE so a NaN grid fires as non-finite, not as "inputs
differ" — a NaN compares unequal to itself under f32 partial
equality, the ordering bug the first negtest draft caught);
non-finite / negative / non-strictly-increasing times; output count
≠ input count; non-unit rotation quats (|q| checked to 1/1024, the
spec's MUST); one channel per node+path; sampler/channel index lies;
an empty clip (no channels — nothing to land); every count lie. The
DROPS-WITH-NOTES half (the materials doctrine): channels targeting
nodes outside the rig drop with a per-clip note (a camera-only clip
must not block the rig); a clip left with nothing drops entirely; a
STATIC glTF carrying animations drops them with the note naming the
rig door ("clips ride the skinned rig door; this file carries no
skin"); a skinned file through the FGM1 forge door still fires the
static-mesh contract — the forgepack's host importers read geometry
only, and the clip decode is GATED ON THE SKIN so the static path
never validates (nor rejects) clip payload it cannot consume.

**THE PROOF STACK: +10 compiler tests (229 total): the importer
battery (the two-clip landing with chassis rest + constant tracks,
.gltf == .glb byte-identity for the clips import, the flat-rig
no-parent case, the PARENTS-FIRST REORDER — jw ids, IBM permutation
and track rows all verified in NEW slot space through one remap —
the identity-ancestor skip, the non-rig channel drops (partial and
total), the static drop-note, and 23 doc/payload rejections BY NAME)
+ the synth landing test extended to the SEVEN-array chassis form and
a second test landing TWO clips cell-exact (grids at t×256, tracks
keyframe-major, constant rows, par cells, rest TRS quantization).
THE COMMITTED FIXTURE (demo/forge_clips: clip_walk.gltf/.glb +
clip_walk.lila; the v47 banner strip on a REAL node CHAIN — j1 is
j0's child — with rest TRS whose composed inverse IS the IBM pair,
TWO clips ('swing': a 3-key grid rotating j0 0→90→180 degrees about
Y while walking its translation; 'shift': j1's own 2-key grid), the
90-degree key riding the Q24.8 grid (181,181) and the 180-degree key
landing EXACT unit cells (0,256,0,0); regen byte-exact via
gen_v48_fixture_clips.py --check). THE RUNTIME CELL PROBE
(clipwalk_probe.c — dlopen the committed liblila_c.so, lila_array_*
ABI): 19 checks — the full BAKED TABLE (13 checks: the chassis, the
grids, the tracks, the IBMs from the composed rest chain, the
constant rows) plus the POSED CELLS at frames 1/3/5/7/9/11 == the
hand-derived table: the C probe re-implements the documented laws
(the f32 nlerp — C SSE floats are bit-identical to the engine's
correctly-rounded softfloat for + − × ÷ √ — with the mandatory
normalize, the fixed-domain alpha and translation lerp, the m4qt /
m4mul / skinv integer algebra with the engine's exact rules) and the
engine reproduces it — including the keyframe hits (t=0, 1s, 2s),
the mid-span nlerps, and the HOLD past the last key. The
differential corpus grows to 20 (clip_walk: 600 frames, interp == C
AOT == LLVM AOT). v48_negtest.sh committed: FIRE 13, gates 11, green
re-runs ×2 — and v47_negtest (FIRE 9 / gates 8) + v46_negtest
(FIRED 18 / 6 gates) still ALL GREEN together (the v47 fixture and
its probe are untouched; the rebuilt skin_blend cart gains only the
three inert chassis arrays, and the v47 probe still finds its arrays
by capacity). NOT claimed: morph targets (still the named follow-up),
the `#mesh-name` selector, scale channels (fired by design), slerp
(TECHNIQUE not claimed — nlerp is the documented authoring law; a
slerp opcode stays a named candidate), STEP/CUBICSPLINE (fired by
design), GPU-side skinning (the v35 candidate standing), a dedicated
clip-driving GPU probe leg (the v34 same-frame-live re-upload class
is already gated by mesh_skin/mesh_tex), and .lilapak (P26.1, the
next named rung: region manifests + FGM1's runtime consumer).

## What's new in v47 — the skinned glTF door: the rig lands (joints/weights gain their runtime consumer — JOINTS_0/WEIGHTS_0/inverseBindMatrices import through the CARTRIDGE as four baked rig arrays, posed by the standing v12 vocabulary plus a Q0.8-weighted DSL blend; zero engine bytes, zero host bytes, the posed cells proven hand-derivable at runtime)

**The named v46 queue rung, landed: v46 opened the static glTF door and
named the follow-up — "joints/weights have no runtime consumer yet."
v47 answers the design question the audit had already sketched ("bones
as quat arrays — the v12 rig opcodes extend naturally") with the one
landing site everything already speaks: THE CARTRIDGE. A skinned glTF
(.gltf or .glb, one skin per file, ≤ 256 joints) imports as FOUR baked
global arrays — `<name>` (3 Q24.8 file-unit cells per unique vertex),
`<name>_idx` (u32 raw int cells, 3 per tri — the v32.1 vacuous-cart
lesson baked into the type), `<name>_jw` (8 cells per vertex: joint
ids as FIXED-INTEGER cells — id×256, because a raw id cell would read
as the fixed VALUE id/256 and int() would truncate EVERY joint to 0,
the exact bug the runtime cell probe caught on this cart's first build —
then weights as Q0.8-of-256 cells with Σ == 256 EXACTLY: round(w·256),
the LARGEST weight absorbs the residue, so the DSL blend Σ(w_i ·
posed_i) — a fixed mul256 plus plain adds — carries NO scale error and
NO renormalize term), and `<name>_ibm` (16 Q24.8 cells per joint in
glTF's column-major order CELL-FOR-CELL — that IS the LILA m4 layout
skinv reads (row i at m[i], m[4+i], m[8+i], m[12+i]); no transpose at
landing).**

**THE RUNTIME CONSUMER IS THE STANDING v12 VOCABULARY — ZERO ENGINE
BYTES.** The author composes S_j = M_j · IBM_j with `m4mul` (poses from
`quat_aa`/`m4qt`, exactly the v34 pattern), applies each active
influence with `skinv` into a scratch row, and accumulates the
weighted blend with plain fixed muls; `draw3di` renders the re-posed
array and the GPU host mirrors it through the SAME-FRAME-LIVE
content-tracked re-upload v34 proved — no host change, no new opcode,
no wire-format change. Two authoring laws the rung's own probe caught
and the docs now carry: POSE FROM A BIND COPY (a pose read from the
mutated verts would accumulate every frame — the v34 bind-array
doctrine, now stated for imported rigs), and the joint-cell ×256
convention above. The GARR budget caps the rig (verts·3 + idx·3/vert-
tri + jw·8/vert + ibm·16/joint ≤ 32768 cells, loud with the split);
`scale` on a skinned import FIRES by name (a unit change would scale
the verts but not the IBM's translation — a silently exploding rig).**

**THE LOUD CONTRACT, EXTENDED:** the skin payload that cannot land
still fires BY NAME — inverseBindMatrices absent (glTF marks it
optional; the LILA consumer composes S_j = M_j · IBM_j, so its absence
is a named divergence, not a silent drop), > 4 influences (JOINTS_1/
WEIGHTS_1), unnormalized weights (the spec's own MUST, checked to
1/1024), negative/non-finite weights, joint ids beyond the skin's list
or past 255 (the per-vertex id lands u8-indexed), JOINTS_0/WEIGHTS_0
without a mesh `skin` (or skins[] without one — malformed both ways),
more than one skin per file, non-f32 WEIGHTS_0 (the DCC width is the
claimed width), JOINTS_0 at widths other than u8/u16 (the spec's own
set), a mesh skinning some but not all primitives (the per-vertex jw
landing has no hole representation), > 256 joints, and every count lie
(joints/weights vs POSITION, IBM vs joints, views vs buffers). A VALID
skin reaching the FGM1 forge door fires the STATIC-mesh contract by
name, pointing at the cartridge door — the Unity/Unreal importers read
geometry only, and a silent drop would be the exact class this
contract exists to prevent. Animation clips drop with a REPORT NOTE
(clips are the named follow-up; the bind pose is what this door
imports); skin.skeleton is accepted-but-unused (the node rest TRS
rides the clips rung).

**THE PROOF STACK, top to bottom:** the compiler suite grows +9 (219
unit tests): the importer battery (two-joint roundtrip, .gltf == .glb
byte-identity, u8 == in-range-u16 joints, 13 doc-level rejections by
name, payload lies firing by name — unnormalized/negative/OOB-joint/
NaN-IBM — the 257-joint fire, the clips note) + the FGM1 static-door
rejection + the synth landing test (all four arrays' cells exact:
verts Q24.8, idx, jw with Σ=256 and the blend pair 128/128, IBM
identity-diagonal 256, the elem types, the scale fire). The committed
fixture (demo/forge_skin: skin_strip.gltf/.glb + skin_blend.lila,
regen byte-exact via scripts/gen_v47_fixture_skin.py --check) is a
6-vert/4-tri/2-joint banner: rigid on joint 0, RIGID ON JOINT 1 (the
control), and the 50/50 BLEND PAIR the v12 skinv could never express —
every coordinate an EVEN integer, so the blend halves exactly. THE
RUNTIME CELL PROBE (scripts/skinblend_probe.c — dlopen the committed
liblila_c.so, load the cart, read the live array through the
lila_array_* ABI): 37 checks, the posed cells at frames 1/2/5 equal
the hand-derived table (rigid j0 +64 cells/frame, the blend +32, the
j1 control 0, y/z at bind) — the decode, the Q0.8 landing, the joint
convention, the IBM layout, and the blend algebra proven IN ONE
RUNNING ENGINE, zero engine bytes, zero host bytes. The differential
corpus grows to 19: skin_blend rides run_diff 600 frames,
interpreter == C AOT == LLVM AOT (the rig ops native on every tier).
scripts/v47_negtest.sh (committed): FIRE 9 — 7 synth-door lies + the
scale-on-rig fire + the valid-skin-through-FGM1 fire, all by name —
plus gates 7 (regen, the cell probe, the differential, green re-runs
x2). v46_negtest.sh's two skin needles updated to the new contract
(attribute-only fires the PAIR check; the FGM1 case now drives the
VALID v47 fixture so the static contract is what fires): FIRED 18,
gates 6, ALL GREEN together.

**NOT claimed:** animation clips (the named follow-up — the node rest
TRS, channels, and samplers all ride it), skinned FGM1 (the host
importers stay static), morph targets, multi-mesh files (the
'#mesh-name' selector stays named), skinned GLB with u16 joints > 255,
the '#mesh-name' selector, PBR/material parameters (dropped with notes
per v46), GPU-side skinning (the v35-named candidate, still unclaimed —
the re-upload cost stays measured O(cells)/frame), and a dedicated GPU
probe leg for a blended rig (the SAME-FRAME-LIVE class it exercises is
already proven by v34's probe-skin + mesh_skin; adding the v47 cart
to a GPU leg is named if the corpus ever shows a class the standing
proof does not cover). OBJ stays for the flat-geometry workflow.

## What's new in v46 — glTF-in: the second mesh door (the P26 content pipeline opens — a zero-dependency glTF 2.0 core-profile importer feeding the existing weld/quantize/meshlet/LOD machinery unchanged, proven byte-identical through both doors and all three containers)

**The named v45 queue rung (P26.2), landed: until v46 a mesh entered
LILA through exactly one door — Wavefront OBJ text (`mesh ball from
"sphere.obj"` for the cartridge arrays, `mesh Ball = art/ball.obj` for
the FGM1 forgepack section). v46 opens the industry door: glTF, the
format every DCC exports, in both containers (.gltf JSON + external or
data-URI buffers; .glb binary — magic, JSON chunk, BIN chunk), imported
by a hand-written reader so the zero-dependency posture is preserved
(no vendored JSON/graph-of-libraries — the same rule FORGE applies to
QOI/PGX1/WAV).**

**The importer (compiler/src/forge/gltf.rs, ~1900 lines with tests):
a strict minimal JSON parser (duplicate keys, control chars, lone
surrogates, depth cap 64 — all rejected by name), a base64 decoder, the
GLB container (unknown chunks skipped per spec, every truncation and
lie named), and accessor/bufferView decode honoring interleaved
byteStride, accessor byteOffset, u8/u16/u32 indices, and the spec's
index-interleave prohibition. It produces geometry only — positions
(f32, the spec's payload width), normals, ONE UV set, triangle
indices, plus REVIEW NOTES for everything dropped (materials,
COLOR_0, concatenated material-split primitives); the two CONSUMERS
stay untouched: forge/mesh.rs turns it into MeshIn and the existing
weld -> quantize (i16 + octahedral i8) -> vertex-cache reorder ->
meshlet (64v/124t) -> LOD ladder -> FGM1 emit chain runs UNCHANGED,
and synth.rs turns it into the Q24.8 triangle soup for the v6 baked
cold-data trailer.**

**THE TWO-DOOR PROOF — the rung's gate, three times over.** (1) The
weld-seam proof (suite): the same quad through the OBJ door (split
vt/vn tables, per-corner indices) and the glTF door (per-vertex
attributes, one shared index) — the MeshIn layouts GENUINELY DIFFER
(assert_ne) — forges BYTE-IDENTICAL FGM1. (2) The cartridge proof
(suite): the integer-coordinate pyramid through `mesh cube from
"pyr.obj"` and `"pyr.gltf"` builds BYTE-IDENTICAL .libyte carts (the
text->f64 parse equals the f32-widen for exactly-representable
coordinates — identity by construction, not rounding luck). (3) The
forge-scale proof
(scripts/v46_negtest.sh, committed): the NEW committed fixture
demo/forge_mesh/lattice.{obj,gltf,bin,glb} — a 16x16-cell integer
height field (289 verts, 512 tris, 8 meshlets, ACMR 1.00 -> 0.57),
authored ONCE by scripts/gen_v46_fixture_gltf.py (regen == committed,
byte-exact) in all THREE containers — builds three byte-identical
carts (sha256 e44f0d28...) and forges THREE BYTE-IDENTICAL FGM1 MESH
sections (sha256 d6510b6e...) in one `lilac forge` run over the
3-entry mapping.

**THE NO-NORMALS RULE, SHARED:** the forge-scale gate CAUGHT a real
door divergence on its first run — the OBJ door has synthesized flat
per-triangle normals for position-only files since v23.2 (parse_obj),
while the glTF door first shipped the weld default [0,1,0]. The fix
extracts the rule into mesh.rs::synthesize_flat_normals, shared by
BOTH doors, and the position-only two-door test (suite) now proves an
OBJ without vn and a glTF without NORMAL forge byte-identical FGM1.

**THE LOUD CONTRACT (measure-never-assume, applied to import):**
anything the pipeline cannot represent FIRES a named diagnostic at
build time — skins (JOINTS_0/WEIGHTS_0: the skinned-import door is the
named follow-up), morph targets, sparse accessors, KHR
extensionsRequired, integer POSITION/NORMAL/UV accessors, strided
indices, non-triangle draw modes, TANGENT, TEXCOORD_1, multi-mesh
files (1 path = 1 entity is the mapping contract; a `#mesh-name`
selector is the named follow-up — never silent first-wins), OOB
accessors/views/indices, byteLength lies, percent-encoded URIs, GLB
magic/truncation/version errors, missing external .bin files.
NEGATIVE-TESTED 18 ways (scripts/v46_negtest.sh, committed): 15
corrupted glTF/GLB files each firing its named error through the synth
door + 3 through the FGM1 forge door (missing OBJ, garbage OBJ, skin)
+ the checker-fires class (a tampered cart must fire the equality
gate) + green re-runs x2 — FIRE 18, gates 6, ALL GREEN.

**FULL BATTERY 8/8 (the web gate via the coverage-proven wall-clock
split — this time the splitter is a COMMITTED tool,
scripts/split_gate_v46.py, superseding the never-committed v45
provenance; the box was slow cold so stage 2 gained the NATIVE_*
hash re-derivation in its injected prelude): lilac 210+78 (was
195+76; +15 v46 tests); 30 engine suites; run_diff 18/18; goldens 73
zero-drift; c_host SDK PASS; linkage x3 + live mem 2/8/24 (the
Task-24 class standing); GPU PASS all seven legs; WEB PASS 32/32 +
determinism x7. The .mjs battery as evidence: editor_flow 13/0,
wasm_abi 92/0, wasm_snapshot 19/0, wasm_tex 4489/0 — all four exactly
banked; wasm_compiler_test 17/0/1 on the REBUILT wasm32 module (the
browser compiler carries the v46 code and still compiles every
self-contained corpus cart BYTE-IDENTICAL to the native CLI).**
Zero engine bytes (.zig untouched; liblila_c.a recommitted
battery-built — the known embedded build-metadata class), zero
browser bytes (editor.html untouched).

**NOT claimed:** skinned glTF (joints/weights have no runtime
consumer yet — the named follow-up), morph targets, animation clips,
multi-mesh files (the `#mesh-name` selector), materials/PBR
parameters (dropped with a report note — the manifest decides
rendering), vertex colors, TEXCOORD_1+, percent-encoded buffer URIs,
sparse accessors, and integer-typed POSITION/NORMAL/UV accessors
(f32 is the claimed width — DCC export width). OBJ stays for the
flat-geometry workflow; FBX does not exist in this plan (glTF won the
format war).

## What's new in v45 — the atlas-TEXEL-ALPHA class: the texel's own alpha byte gets standing legs through the whole browser atlas chain (the sibling of v44's payload rung, through the other door)

**The named v44 queue rung, landed: every atlas texel in every earlier
gated cart shipped from a PPM (the decoder pins a=255), so the textured
pass's coverage was ALWAYS tint-derived — chan_mul(255, tint_a). This
rung puts the TEXEL's own alpha byte through ATL1 -> the NEAREST sample
-> chan_mul(texel_a, tint_a) on BOTH blend arms, under every knob
state.**

**The fixture (gen_v45_fixture_qoi.py — the dead-session design,
verified byte-exact and completed): alphatex.qoi, 16x16 QOI RGBA, 141
unique colors** — the SECOND QOI asset in the tree, and the atlas
side's door: the 136-unique noise field forces the ATLAS decide
pgx::try_cover bails at MAX_COLORS=16 (the byte contest never runs),
A8 demotes on the white round-trip residual, and Palette(8) ships
lossless with the alpha byte riding the RGBA32 bank — the page is
built from decode_with(surface, Palette(8), ...), the ORIGINAL pixels,
alpha intact (proven at the pack level: the alphatex rect round-trips
72 mid-alpha + 32 zero-alpha texels byte-exact). Five structured
classes: AOPQ (255, top-left — the wgpu tier-safe anchor's a=254 class
stays whole), AHULL (140 -> cov 139), ASTRIPE (96 -> 95), GHOST
[R,G,B,0] (the convex no-op; under gamma+dither the ADDITIVE arm is
NOT a no-op — L2S[lutIdx(S2L[d]+dth)], the v44-strongest class, now
through the atlas page on AddGD), VOID [0,0,0,0].

**The carts GREW append-only (T 5 -> 8 draws, Add 5 -> 8; sprite id 3
in both, no existing draw moved): the standalone at (400,96) white
tint, the STACK at (404,100) (tint 0x80808080 convex / 0x80C0FF80
additive — hull a=70 over hull a=139 over the double-modulated
under-fills, the deep dst-read chains), and the PURE instance at
(204,64)** — the 15/16 uv stretch parks the standalone's stripe/void
rows inside the stack span, so the third instance carries every
class's single-blend leg. The STACK also forced the T instrument's
honest two-phase composition restructure (the Add doctrine: ALL fills
in stream order, then ALL textured instances in draw order — the
v37-40 draws are pairwise disjoint, where per-draw interleaving was
provably order-equivalent; every old label byte-stable through the
restructure AND the atlas rect relocation, proven by the pre-edit emit
diff).

**The anchor-band rule (the wgpu anchor's own math, now
self-enforcing): a span whose 3x3 corner texels modulate to anything
but the a=254 leak class is EXCLUDED from the tier-safe walk** — the
STACK's tint-0x80808080 corners ride a=127, and the dst-leak band
scales as |dst-clear|/2, far beyond the anchor's band 2 (first seen as
a worst-17 fire; the rule skips exactly draw 6, the remaining six
spans anchor at worst 0). The stack's proof rides the derived replica
+ the browser bit-exact legs — the knob'd-leg doctrine.

**THE GATE**: the forge reports are now CAPTURED on BOTH packs with
explicit decide asserts ('141 uniques -> palette8', once each) and
21+20 named-probe presence asserts (at_/atp_ in T_f1, ada_ in Add_f1).
No new legs — the knob matrix was complete; the same 12 T + 4 Add
configs re-derive over the grown carts: **every T leg 262,144/262,144
pixels BIT-EXACT (d1=0 over=0 worst=0) with 39/41 tol-0 probes; every
Add leg 262,144 BIT-EXACT with 1238 tol-0 probes (20 named classes +
the every-texel grid over the three new spans); the CPU flat anchor
bit-exact outside the spans under every knob state, first try; WEB
PASS 32/32 + determinism x7 — green on the FIRST full gate run.**
PROOF-rung character: zero browser bytes (editor.html untouched — the
FS already modulated tb255.a), zero engine bytes (.zig/.rs untouched).

**The model hand-verified channel-by-channel at nine positions before
the browser ran** (hull/stripe/ghost/void pure classes, the 4-deep
stack chain, the additive trunc arms) — every recomputation exact
after the hand-verify itself caught the white-tint modulation class
(chan_mul(c,255) = c-1 rides EVERY texel, the a=254 saturation's rgb
sibling).

**NEGATIVE-TESTED 9 ways (v45_negtest.sh, committed; everything
restored cmp-byte-identical and both legs re-run green)**: (1) the
sampled texel alpha pinned 255 at the fetch (both textured FSes) — the
mid-alpha classes go tint-derived AND the GHOST/VOID texels render:
16 probes + 213 over-band; (2) the legacy a==0 branch renders (oc =
sc, both FS sites) — the GHOST blocks appear: 6 + 72; (3) the convex
+128 slot dropped (both FS sites) — 33 probes; (4) the additive trunc
site rounded (+128 always, both FS sites) — the PAYLOAD additive
coverage burns wholesale: 798 probes + 1 over-band on Add_f1; (5) the
TEXTURED gamma additive arm's linear-index dither dropped (the plain-a
form discriminates the tex FS from the tri FS's uint(a) — the v44
lesson applied) — 330 probes on AddGD_f1, the GHOST LUT-dither class;
(6) the derived replica's three alphatex spans corrupted (+5) — 0
probes but 554 over-band (the v43 lesson's over-band-only class); (7)
the +5 corruption on the 21 expectations — all 21 fire at d=5; (8)+(9)
the restored tree re-runs both legs green (FIRE 0 over 0, twice).

**Full battery 8/8** (the wall-clock split of the web gate — the
v44 run-solution, re-derived for the 624-line gate with a
coverage-proven 4-stage split): lilac 195+76; 30 engine suites/697;
run_diff 18/18; goldens 73 zero-drift; c_host SDK PASS; bench linkage
x3 + live mem 2/8/24; GPU PASS all seven legs; WEB PASS 32/32 + det
x7. The .mjs battery as evidence: editor_flow 13, wasm_abi 92,
wasm_snapshot 19, wasm_tex 4489 — all exactly the banked numbers on
the byte-identical wasm module.

NOT claimed: Canvas2D, the wgpu host's own composition (it pins
default knobs — and now also excludes mid-alpha corners from its
tier-safe anchor by the band's own math), the T cart's mid-over-mid
stack under the ANCHOR (excluded honestly, proven by the derived legs),
and the PGX-vs-ATLAS decide for mid-alpha art with FEW colors
(try_cover covers it; the 141-unique field is what forces the atlas).

## What's new in v44 — the palette-alpha PGX class: the PGX1 payload's alpha byte gets standing legs through the whole quads chain (QOI is the door)

**The named v43 queue rung, landed: the three alpha classes the v42
generator explicitly did NOT claim — mid-alpha palette entries,
[R,G,B,0] (rects ship, putPx no-ops them), and [0,0,0,0] (the no-quad:
try_cover ships ZERO rects) — now have standing gate legs in the
browser, on BOTH blend arms (convex and additive), under every knob
state.** The door was named by the v42 fixture generator itself: PPM
assets carry no alpha channel, so every v42/v43 PGX palette entry was
opaque (a=255) and the payload's alpha byte had never been exercised
end-to-end — the coverage values in every prior leg were tint-derived
(chan_mul(255, tint_a)). The browser's chain (PGX1 parse -> JS
buildPgxRun -> the flat-tri putPx arms) was already general — zero
browser bytes changed, zero engine bytes changed (the proof-rung
character, again) — but "general by construction" is not "proven
against a payload that carries the byte".

**The fixture (gen_v44_fixture_qoi.py): alpha.qoi, 16x16 QOI RGBA** —
the first QOI fixture in the tree (the img.rs decoder has shipped since
the format table was written; nothing needed to change there either).
Five exact colors: a mid-alpha hull (a=140), a mid-alpha stripe (a=96),
one opaque block (the mixed-palette class), GHOST [R,G,B,0], and VOID
[0,0,0,0]. The forge decides PGX on the first try — **"5 flat colors ->
10 rect quads", twice** (the manifest maps the same image to TWO
sprites: #alpha for the convex arm, #addalpha (add:true) for the
additive arm, where the batch-token doctrine gives the quads the
declared poly's additive bit). 138B of PGX beats the strongest palette
encode (5 uniques -> 4bpp, 152B) by the full contest margin; the greedy
cover hand-traced rect-by-rect before the forge ran (7 hull + opq +
stripe + ghost, ZERO rects for the VOID corner — the no-quad rule), and
the gate now PINS the decide with an explicit forge-report assert (a
future cover regression or byte-contest change fires it).

**Four new draws on the grown cart (8 -> 12), 25 new tol-0 probes per
config, the same 6 configs**: the standalone #alpha instance (the pure
single-blend classes: hull a=139 over the under-fill, the stripe a=95,
the opaque block, the GHOST no-op, the VOID corner where NOTHING ever
draws, three half-open edge probes on the colored blocks' rect
boundaries), the mid-over-mid STACK (tint 0x80808080: hull a=70 over
hull a=139 over the double-modulated under-fills — the deep dst-read
blend chain through the batch boundary, plus the PURE hull2 draw outside
the first instance's span), the additive payload arm (#addalpha:
additive quads at PAYLOAD coverage — hull 139 / stripe 95 in the
truncating additive, never before seen; v42's additive coverage was
tint-derived only), and the additive stack (tint 0x80C0FF80: tinted
mid-alpha rgb additive over the first additive instance, plus the VOID
corner inside the stack — no second quad ever). The model was
hand-verified channel-by-channel at SEVEN probe positions before the
browser ever ran (the dump-before-derive doctrine: alpha_void 117,
alpha_hull (114,157,131), alpha_stripe_pure (162,156,103), alpha_opq_pure
(48,79,159), alpha2_hull_pure (39,51,47), the alpha_stripe and alpha_opq
deep chains — every recomputation exact).

**The strongest class the rung carries: the additive GHOST under
gamma+dither is NOT a no-op.** The engine's putPx additive gamma arm
adds the dither INSIDE the linear index unconditionally — no a==0
early-out — so a [R,G,B,0] quad dithers the DESTINATION through the LUT
round-trip (L2S[lutIdx(S2L[d]+dth)]). The instrument, the shader, and
the engine agree bit-exactly (the v38/v39 algebra), and the PGXGD_f1
leg (knobs=20) now proves it on a real payload — v42's additive quads
could never carry this class because their palettes were opaque.

**THE GATE: the six PGX legs re-derive over the grown cart and came
green on the first full run — WEB PASS 32/32 + determinism x7.** Every
leg 117/117 tol-0 probes, 262,055 pixels BIT-EXACT vs the derived
replica (d1=0 over=0 worst=0) + the 89-px center-translated boundary
class (the rotated ship's edges, unchanged from v42); the CPU flat
anchor (258,489 px outside the 12 spans) bit-exact under every knob
state on the first try; cross-tier hashes ok; both full-composition and
the plain legs reproduce pixelHash + state hash in fresh chromium
processes. The other 26 legs (flat/tex/add carts) ran untouched-green —
the append-only discipline held (sprite ids 4/5, tex ids 4/5, no
existing draw moved).

**NEGATIVE-TESTED 9 ways (v44_negtest.sh, committed; everything
restored cmp-byte-identical and both legs re-run green)**: (1) the
parser drops the payload alpha (the PGX1 palette read pinned a=255) —
the mid-alpha quads go opaque AND the GHOST quads turn visible: 22
probes + 570 over-band px fire; (2) the legacy a==0 branch renders
(putPx's hard no-op given oc = sc) — the GHOST blocks appear: 4 probes
+ 257 over-band; (3) the convex +128 slot dropped — the whole flat
world's a=254 under-fills shift: 95 probes fire; (4) the additive trunc
site rounded (+128 always) — 14 probes + 125 over-band; (5) the TRI
gamma additive arm's linear-index dither dropped — the GHOST LUT-dither
class plus every additive gamma blend shifts: 12 probes + 168 over-band
on PGXGD_f1; (6) the derived replica's alpha spans corrupted (+5 on the
emitted reference) — the browser (correct) mismatches the wrong
replica: 736 over-band px; (7) the +5 corruption on the 25 alpha
expectations — all 25 fire at d=5; (8)+(9) the restored tree re-runs
both legs green (FIRE 0 over 0, twice). Three negtest-engineering
lessons banked: the shared-FS needle class (the convex/additive/a==0
lines ship in BOTH the tri and textured-pass fragment shaders — 2x
needles, both sites corrupted, inert for the leg under test), the
uint(a) discrimination (the tri gamma FS casts uint(a), the tex FS uses
the plain a — the cast makes the dth needle tri-only), and the
pristine-flake false fire (a corruption whose needle assert FAILS
leaves the editor PRISTINE — a "frame race" cold-start error then
reads as an ERR-fire; the needle asserts must come right, and the
fire criterion still accepts probes OR over-band, never the flake
alone when the file never changed).

**NOT claimed** (the honest queue): the atlas-TEXEL mid-alpha class
(QOI through the ATLAS decide — a texture-side alpha fixture on the T
cart; the atlas shader's blend arms are the v41/v40 classes, but no
texel with 0 < a < 255 has met a gated leg either), Canvas2D, the wgpu
host's own composition (it pins default knobs), and the
palette-alpha-atlas interaction (a mid-alpha sprite deciding ATLAS
instead of PGX — the format decision is byte-driven, and alpha-carrying
flat art with many colors belongs to the palette path by construction).

## What's new in v43 — dusk/vignette over the instance composite: the post-pass composition classes get standing legs over textured AND PGX pixels

**The named v42 queue rung, landed: the two POST-side knob states —
the dusk sky (sky_dusk) and the vignette — now have standing gate
legs over the TEXTURED and PGX instance composites, not just the flat
world.** Until v43 these composition classes had coverage only on the
flat cart (the C/F legs, knobs=14/30): the instance carts ran knobs
0/4/16/20 — dusk and vignette had NEVER met an instance span in a
gated leg. The gap was honest but unproven: the browser's post shader
reads the WHOLE composite framebuffer (atlas-textured spans and PGX
quads included) and multiplies, and the dusk clear sets the base UNDER
every under-fill — both were implemented (the v16 algebra, replicated
since v36) but neither had ever been diffed against a derived replica
that models the instance composite under the composition knobs.

**Four new legs, ALL GREEN on the first full gate run** (the
proof-rung character — zero browser bytes changed, zero engine bytes
changed): T_C_f1 (knobs=14: dusk+dither+vig over the atlas-textured
cart) and T_F_f1 (knobs=30: the full composition, +gamma) — each
262,144/262,144 pixels BIT-EXACT vs the derived replica (d1=0,
over=0, worst=0), 18/18 tol-0 probes; PGX_C_f1 and PGX_F_f1 over the
PGX cart — 262,055 pixels EXACT + the 89-px center-translated
boundary class (the rotated quads' edges, unchanged from v42), 92/92
tol-0 probes per state. Cross-tier state hashes match the native hash
probe under k=14 and k=30 on both carts; both full-composition legs
reproduce pixelHash AND state hash in fresh chromium processes
(determinism x2). The web gate: 32 legs, 32 pass.

**The instruments grew the post-pass model** (probe_web_tex_calc.py +
probe_web_pgx_calc.py): the vignette multiplies the FINAL composite
byte — `f = 256 - ((r2*90)>>17)` with dx=x-256, dy=y-256 on the CPU
row, `out = (v*f)>>8` per RGB channel — applied ONCE after every
under-fill and instance, exactly where the engine's postProcess()
sits (never inside the blend chain); the dusk base swaps the
instruments' checker for the baked Q8.8 ramp (sky_q88 — the comptime
SKY_ROW replica — with the BAYER_SKY quantization-site dither under
the knob), and the probe tables grow the dusk classes (sky_row /
star_over_sky at the flat cart's C/F positions). The dump-before-
derive doctrine held per knob state: the runner's --sky --dither
--vignette [--gamma] frames anchor the replicas' flat worlds FIRST —
all four anchors bit-exact on the first try (261,680 / 259,147
pixels, worst 0), the vig/dusk model hand-verified channel-by-channel
(sky_row_30 [6,7,23] = vig(ramp+Bayer) at f=186, the flat fill at
(77,57) = vig(convex blend) at f=207 — every channel recomputed by
hand before the browser ran).

**NEGATIVE-TESTED 6 ways (v43_negtest.sh, everything restored
byte-identical after):** (1) the vignette DROPPED (the editor's post
pass pinned to a plain copy) fires 18 probes + 248,407 over-band
pixels; (2) the POST-SITE ROUNDING (the shader's outer floor — the
engine's (v*f)>>8 truncation — given a +0.5) fires 13 tol-0 probes:
the v42 quantization-site doctrine now proven on the post pass; (3)
the DUSK IGNORED (the sky quad pinned to the checker under knobs=14)
leaves most span interiors within tol but burns the frame — 261,631
over-band pixels (the full-frame diff catches what sparse probes
miss); (4) the COMPOSITION ORDER corrupted in the instrument (the vig
applied to the BASE pre-blend, the final post dropped) fires the CPU
anchor at 49 pixels / worst 33 — the anchor discriminates the ORDER,
not just the values; (5) a +5-corrupted expectation fires all 18
probes at d=5; (6) the restored tree re-runs the leg green.

**Two negtest-engineering lessons banked:** (a) the pipefail trap —
under `set -o pipefail`, `failing-python | rg -q match` returns
PYTHON's rc (1) even when rg matched, silently swallowing the fire;
capture the output first, then rg it. (b) a corruption can leave
sparse probes cold while the full-frame diff burns — a negative test's
fire criterion must accept EITHER the probe count OR any over-band
pixel (the leg's fail counter already does; the test harness must
too).

FULL BATTERY 8/8: lilac 195, all engine suites, run_diff 18/18,
goldens 73 zero-drift, c_host SDK PASS, bench linkage x3 + live mem
2/8/24, GPU PASS all seven legs (lavapipe, sun+cascade incl.), WEB
PASS 32/32 + determinism x7. Zero engine bytes changed (.zig/.rs
untouched; liblila_c.a recommitted battery-built — the known embedded
build-metadata class, every behavioral gate green on the rebuilt
artifact). NOT claimed: the palette-alpha PGX class (PPM assets carry
no alpha; QOI is the door), Canvas2D, the wgpu host's own composition
(it pins default knobs — dusk/vig never run on that tier).

## What's new in v42 — PGX sprites in the browser: the texture-as-geometry path walks the same instance machinery

**The named v41 follow-up, landed: PGX sprites (the forgepack's PGXS
rows -> PGX1 rect quads) render in the BROWSER EDITOR for the first
time.** Until v42 the browser had no such path — a PGX sprite (whose
texture IS geometry: FORGE covers flat art with <=16 colors as <=384
rects and the host rasterizes them as an indexed-quad mesh, zero texel
reads) rendered as its declared flat polys only, forever: the
under-fill with the quads never drawn. Now the editor parses PGXS +
PGX1 at boot, maps every rect onto the declared poly's local bbox with
the wgpu host's exact formula (round-half-away-from-zero on the SUM
`bx0 + x/iw*bw` — Rust's f64 `.round()`, NOT JS `Math.round`, whose
half-toward-infinity collapses the half-scale sprite's negative-side
.5 boundaries), transforms the quads host-side with the expansion
oracle's own Q24.8 algebra (the comptime SIN_LUT, mul256, the >>8
flooring to the stream's i16 geometry — BigInt-exact in JS, verified
bit-identical against Python/glibc on all 4096 sin entries), and walks
them through the FLAT putPx tri arms in the SAME post-stream instance
walk as the atlas runs — one run list, two kinds, batches sharing the
add bit + the pairwise-disjointness + the KIND; the flush picks the
program/VAO. The batch add bit is the sprite's first DECLARED vert
token (drawlist's batch token — an `add:true` PGX sprite renders its
quads additively even though the replacement verts carry tok 0,
exactly the wgpu host's `b.token` semantics); the coverage is the
modulated alpha (chan_mul(255,255)=254 — the a==255 fast path can
never fire); under gamma the modulated bytes ride S2L like any flat
tri vert. The composition stays the documented browser class
(under-fill first, then instances in draw order — the wgpu host
REPLACES the rows, no under-fill; each host owns its composition).

**The gate: 4 new legs (PGX_f1/PGXG_f1/PGXGD_f1/PGXD_f1 at knobs
0/16/20/4) + PGX determinism = 26 legs, ALL GREEN** — every PGX leg
262,055+ pixels EXACT with d1=0 over=0 worst=0 (after the
interpolation fix below), all 92 probes tol-0 green per state, cross-
tier hashes ok, the leg reproduced in a fresh chromium process. The
fixture (demo/web_probe_pgx.lila + .lilaforge + forge_pgx/*.ppm, all
deterministic PPMs hand-designed so PGX WINS the byte contest — the
2bpp palette encode of a 16x16 is only 80B, so a framed layout loses;
full-bleed hulls + stripes keep the greedy cover at 5 rects/65B) carries
BOTH instance kinds overlapping in draw order (the atlas quad + three
PGX ships — the cross-kind composition), a HALF-SCALE bbox (the
rust_round discrimination: the x=3/x=5 stripes map to 1-px bands under
Rust and COLLAPSE under Math.round), a rotated+scaled instance
(rot 512 = 45deg, scale 2 — the Q24.8 transform classes, and a trap:
sin==cos at 45deg hides a swapped-sin/cos bug from isolated tests), and
an `add:true` PGX pair (the batch-token additive arm + the overlapping
additive instance). No wgpu anchor (the Add_f1 doctrine: the wgpu
host REPLACES the rows and transforms in f32 — the tier-geometry
class); the derived replica (probe_web_pgx_calc.py — the composition
model with the same transform/mapping/coverage algebra) + the CPU flat
anchor under all four knob states carry the leg; dump-before-derive
held (the runner's frames vs the replica outside every instance span,
all worst 0, before the browser ran).

**THE SHADER FIX THE RUNG FORCED — flat tris now QUANTIZE in the
legacy tri FS:** the interpolator sums three IDENTICAL vert colors
through F32 barycentric weights whose sum can carry an epsilon on some
geometries (SwiftShader's PGX-class 45-deg small tris exposed it:
203*(1-eps)=202.99), and the FS's raw `uvec3(clamp(srcf))` TRUNCATES —
dropping the exact byte by 1 (a 275-px diagonal band at exactly 1 LSB
inside the rotated quads). The fix is the engine's own doctrine —
"flat tris ALWAYS quantize": `floor(srcf + 0.5)` in the v_grad==0
branch (a no-op for exact colors; the alpha and the gamma arm's linear
codes already carried the same +0.5 round). Every legacy leg re-ran
byte-identical after — the fix touched nothing exact.

**NEGATIVE-TESTED 6 ways (v42_negtest.sh, everything restored
byte-identical after):** (1) the v41 status quo (the PGX branch
disabled) fires the gate's own PGX-vacuous assertion; (2) a +5-corrupted
expectation fires 92 probes at d=5; (3) the sinA/cosA SWAP (the
original bug — invisible at 45deg) fires 46 probes; (4) Math.round
instead of rustRound fires EXACTLY the 2 half-scale stripe probes;
(5) the batch token pinned 0 (the quads' own tok) fires the 6 additive
probes; (6) the restored tree re-runs the leg green.

**The boundary fix the rung exposed:** the v36-era integer-endpoint
boundary segments only exempt the lattice points ON a segment — correct
for the +1-slope fan diagonals (where the centers-on-line ARE the
lattice points) but ONE OFF for -1-slope edges (the rotated quads' 27
over-band pixels): the PGX instrument emits CENTER-TRANSLATED segments
(-(0.5,0.5)), so the gate's integer-point exemption covers exactly the
pixels whose centers lie on an edge — for ANY slope.

FULL BATTERY 8/8: lilac 195, all engine suites, run_diff 18/18,
goldens 73 zero-drift, c_host SDK PASS, bench linkage x3 + live mem
2/8/24, GPU PASS all seven legs (lavapipe), WEB PASS 26/26 + determinism
x5; the .mjs battery: editor_flow 13, wasm_abi 92, wasm_snapshot 19,
wasm_tex 4489. Zero engine bytes changed (.zig/.rs untouched — the
native runner's output IS the contract). NOT claimed: the palette-
alpha PGX class (mid-alpha palette entries / alpha-0 no-quad regions —
PPM assets carry no alpha; an alpha-carrying source (QOI) is the
door), the Canvas2D fallback, the wgpu host's own composition.

## What's new in v41 — the knob states over the textured composite: gamma goes native on the textured pass, the dither knob proven on both arms

**The named v40 follow-up, landed with its queue sibling retired in the
same stroke: the GAMMA knob gets its own textured arm (GL_FS_TEX_G — the
modulated texel through the engine's linear-light putPx branches on the
same LUT pair the flat arm rides), and the DITHER knob's textured
coverage goes from "implemented but unproven" to standing gate legs on
BOTH arms. The full {legacy, gamma} x {convex, additive} x {dither,
no-dither} matrix of the textured composite now has a green leg in every
cell — six new legs (TG_f1/TG_f4, TGD_f1, TD_f1, AddG_f1, AddGD_f1,
AddD_f1), every one 262,144/262,144 pixels BIT-EXACT against the derived
replica (worst=0, d1=0), the additive legs at 450 texel-center probes
each, all tol 0. The web gate is 18 config legs + 4 determinism runs,
all green — including the gamma texture walk's determinism in a fresh
chromium process.**

The engine is untouched (zero .zig/.rs bytes — the native runner's
output IS the contract). The gamma textured algebra: the SAME source
byte (the modulated texel — chan_mul stays in sRGB byte space, the
engine's fs_tex semantics; the modulated alpha is COVERAGE and never
converted, raster.zig's own rule) through the engine's gamma putPx
branches — convex `L2S[lutIdx(((S2L[c]*a + S2L[d]*na + 128)>>8) + dth)]`
in linear light, additive `L2S[lutIdx(S2L[d] + (S2L[c]*a>>8) + dth)]`
(the truncating >>8 — no round/trunc split under gamma), the dither
joining the LINEAR index INSIDE the lutIdx clamp. The walk, batching,
and carry discipline are UNCHANGED — the triL/triG split of v38/v39
lifted onto the textured pass; the LUTs are the flat arm's own textures.

Dump-before-derive, per knob state: the CPU anchor ran under EVERY knob
state before the browser did — the native runner's --gamma /
--gamma --dither / --dither frames vs the replica outside the textured
spans, both carts, both frames: 8 anchors, all worst 0. The knob'd legs
are single-reference (the derived replica covers the in-mask region; the
wgpu host pins default knobs, so no GPU anchor for them — the Add_f1
doctrine). The instruments (probe_web_tex_calc.py, probe_web_add_calc.py)
thread the knobs through every put_px — the gamma machinery already
lived in probe_web_calc.py's put_px. En route, starfield() proved to be
rebuilt PER PIXEL inside base_bg (262k 32-hash list builds per frame) —
memoized as the pure function it is, proven BYTE-IDENTICAL against the
un-memoized emit (all six derived raws + the expectations JSON compared
equal) and 18x faster (3m29s -> 11.5s for the 6-config emit).

NEGATIVE-TESTED three ways: (1) the v40 STATUS QUO — the texture pass
pinned to the legacy arm under the gamma knob fires 9/18 TG_f1 probes +
54 over-band pixels at worst=4 (the dark-tint texels' linear-light
signature: got [253,1,1] want [253,5,5] — the new leg discriminates
exactly the state this rung closed); (2) the dither knob ignored in the
texture pass fires TD_f1 (2 probes at d=1, the +128-slot class) and
TGD_f1 (10 probes, worst=5, the linear-index class); (3) a +5-corrupted
expectation fires at exactly d=5. The LINK probe runs as a TRACKED TOOL
again — mk_shader_probe.py was lost in the post-v39 hygiene sweep while
the worklog still called it "the tracked tool" (a claim, not evidence);
recreated and committed, it probes compile+LINK for ALL 6 shader pairs
under SwiftShader.

FULL BATTERY on the session's build: cargo 195+76; all engine suites
"all engine tests passed"; run_diff 18/18; goldens 73 zero-drift;
c_host SDK PASS; bench linkage x3 + live mem 2/8/24; GPU PASS all
seven legs (lavapipe, incl. sun+cascade); WEB PASS 21/21 (the six new
knob-state legs) + determinism x4; the .mjs battery: editor_flow 13,
wasm_abi 92, wasm_snapshot 19, wasm_tex 4489.

NOT claimed: the Canvas2D fallback (no per-pixel dst read), the wgpu
host (its own f32 composition — the host-composition class), the dusk
sky / vignette composition over textured pixels (the knobs ride the
blend arms here; the post-pass composition classes stay the flat
fixture's coverage), and the gradient f32-vs-Q16.16 interpolation class
(tol 1 by nature).

## What's new in v40 — the textured pass joins the walk: the LAST blend band closed, the additive textured arm + the overlap proof gated

**The named v39 follow-up, landed: the TEXTURED sprite pass leaves GL's
fixed-function blending for the engine's own putPx algebra — the T legs
render 262,144/262,144 pixels BIT-EXACT against the derived replica
(v37's 513-px f32-blend band is GONE, d1=0 worst=0), and the additive
textured arm gets its own gate leg (Add_f1): also 262,144/262,144 EXACT
with all 450 texel-center probes at d=0. The browser pipeline has no
fixed-function blend left anywhere.**

The engine is untouched (the .zig/.rs bytes are the contract; the CPU
raster still paints flat polys — textures are host-rendered, the v29
doctrine). The work: GL_FS_TEX's store becomes the engine's legacy
putPx branch-for-branch in u32 algebra — the modulated texel is the
SOURCE byte, the modulated alpha (chan_mul(texel.a, mod.a) — 254 for
opaque texels, so the a==255 fast path can never fire and the convex
dst-leak at 2/256 is the engine's own semantics) the coverage: convex
`(c*a + d*na + 128 + dth) >> 8` (no clamp — the numerator tops at
65273), additive round+Bayer under the dither knob vs TRUNC
`min(d + ((c*a) >> 8), 255)` without it, a==0 the passthrough, the
BAYER index on the CPU's y-down row. The batching extends the v38/v39
doctrine: every textured instance samples dst, so a batch writes ONLY
via the fullscreen carry blit, instances batch per additive bit while
pairwise bbox-disjoint — and an OVERLAPPING instance forces a batch
boundary so instance N+1 reads instance N's OUTPUT, the composition
class the pairwise-disjoint T fixture could never exercise.

The new fixture (demo/web_probe_add.lila, the Add_f1 leg): the T
fixture's token bit is 0 on EVERY draw, so the additive textured arm
had no standing coverage. The additive cart discriminates mid-alpha
trunc (a=127, tint 0x80808080), the modulate + a=254 saturation class,
additive over a BRIGHT flat dst, and the OVERLAPPING quadd pair — with
the instrument (scripts/probe_web_add_calc.py) modeling the browser's
TRUE composition for the overlap (ALL fills first, then textures in
draw order; per-draw interleaving is only order-equivalent for disjoint
instances). The probe set is a full texel grid per instance,
self-selected by the uv inversion against the oracle span — 450 probes,
every one tol 0. The flat world is CPU-anchored FIRST (the replica vs
the runner's raster outside the textured spans: 261,844 px, 0 beyond
1 LSB, worst 0). No wgpu anchor for Add (the tier-geometry class makes
mid-quad host comparisons invalid; the derived replica + the CPU flat
anchor carry the leg).

The instrument for the T fixture (probe_web_tex_calc.py) drops the
/255 gl_blend model for the engine's put_px form and models the
under-fill (the stream's flat quad under each texture); every probe
demands tol 0. NEGATIVE-TESTED three ways: the additive branch flipped
trunc -> round fires 256 probes at d=1 (the badge's discriminating
texels — the exact closed form reappearing on demand); the convex
branch reverted to the v37 /255 f32 mix fires 10 probes + 286 band px
on T_f1 (the dst-leak class); a +5-corrupted expectation fires at d=5.
The shader pairs are LINK-probed (the v39 lesson — a compile-only probe
passes cross-stage uniform conflicts): both triL and tex compile AND
link under SwiftShader's GLSL ES 3.0 frontend.

FULL BATTERY on the session's build: cargo 195+76; all engine suites
"all engine tests passed"; run_diff 18/18; goldens 73 zero-drift;
c_host SDK PASS; bench linkage x3 + live mem 2/8/24; GPU PASS all
seven legs (lavapipe, incl. sun+cascade); WEB PASS 13/13 (the new
Add_f1 leg) + determinism x3; the .mjs battery: editor_flow 13,
wasm_abi 92, wasm_snapshot 19, wasm_tex 4489.

NOT claimed: the GAMMA knob over the textured pass (the pass keeps the
legacy 8-bit blend under the gamma knob — the engine has no gamma
opinion about host-owned texels; the named follow-up wants a
forge+gamma gate config), the DITHER knob over textured instances
(implemented — the same u_dither uniform feeds BAYER — but the
standing fixtures run knobs=0; the knob-on textured class is unproven),
the Canvas2D fallback (no per-pixel dst read), the wgpu host (its own
f32 composition — the host-composition class), and the gradient
f32-vs-Q16.16 interpolation class (tol 1 by nature).


## What's new in v39 — the putPx per-blend dither on the LEGACY GL path: ONE walk, two blend formulas

**The last named blend band, closed: the knob-off GL path adopts the v38
walk and renders the engine's default 8-bit putPx EXACTLY — A_f1/A_f4/B_f1
run 262,028 px exact with d2=0/over=0 (52 gradient-interior px at d1, 64
fan-diagonal boundary px), C_f1 262,078 exact with d1=2, and the v38
gamma bank holds at 262,080/262,080 on every gamma config. The gate's
band is the pure anomaly ceiling now — the v36 stacked-blend 3 exemption
is retired.**

The engine is untouched (the .zig/.rs bytes are the contract; this is a
GL-tier + instrument + gate rung). The work: the legacy tri arm leaves
GL's fixed-function blending (a/255 in f32, no per-blend dither, no
trunc — the documented 2/3-LSB band, the last one left after v38) for
the SAME per-tri ping-pong dst-read walk the gamma arm walks — opaque
tris in-place, blended tris batched while pairwise bbox-disjoint, the
fullscreen carry blit handing the frame's history to every dst-reading
batch. The knob now selects only WHICH exact putPx the fragment
computes: the legacy arm's u32 8-bit algebra — convex
`(c*a + d*na + 128 + dth) >> 8` (the BAYER_SKY dither at the engine's
+128 slot, PRE-shift), additive round+Bayer `((c*a) + dth + 128) >> 8`
under the knob vs TRUNC `(c*a) >> 8` without it, min 255 — every
numerator fitting u32 so no signed shift is ever leaned on. Gradient
tris now ALWAYS quantize at the accumulator (the v36 FS skipped the
no-dither round — a sub-LSB band rider closed here); the dead
`uniform float u_dither` in the tri VS is gone (a LINK-time type
conflict with the FS's int — compile-only probes pass link errors; the
session's lesson: probe the LINK, not just the compile).

The instrument tells the engine's truth for every config now:
`probe_web_calc.py` grew the never-modeled v16 branch (legacy additive
round + Bayer), `base_bg` models the star-blend dither for legacy too,
every blend/additive probe demands tol 0 (the v36 dither bump to tol 2
retired) — validated against the native PNGs FIRST: all 7 configs, every
tol-0 probe at d=0, gradient class d<=1. The gate: band 2 everywhere;
the full-frame classified diff shows the blend classes GONE on A/B/C
(d2=0 where v36 banked 23-32 px, over=0, worst=0); E/F byte-identical to
the v38 bank; the T legs pass unchanged (the v37 tier-geometry d1
class); cross-tier hashes all ok; determinism reproduced in fresh
chromium processes on A_f1 (the walk, not just the gamma arm), E_f1 and
T_f1. NEGATIVE-TESTED: the blend reverted to the v36 fixed-function
equivalent fires 5 probes + 32 band px on A_f1, 8 probes + 23 band px
on C_f1 — the exact closed classes reappearing on demand; a +5-corrupted
expectation fires at d=5; restored, all green. One F_f1 cold-start
flake (a SwiftShader ReadPixels stall eating the virtual-time budget)
observed once, passed on retry and on the full re-run — the documented
cold-start class, unchanged.

FULL BATTERY 8/8 on the session's build: cargo 195+76; all engine suites
"all engine tests passed"; run_diff 18/18; goldens 73 zero-drift; c_host
SDK PASS; bench linkage x3 + live mem 2/8/24; GPU PASS all seven legs
(lavapipe, incl. sun+cascade); WEB PASS 12/12 + determinism x3; the
.mjs battery: editor_flow 13, wasm_abi 92, wasm_snapshot 19, wasm_tex
4489.

NOT claimed: the per-blend dither on the TEXTURED sprite pass (the
host-composition class — still fixed-function; it could adopt the same
walk, the named follow-up), the Canvas2D fallback (no per-pixel dst
read), the wgpu host (no dither-replication claim), additive textured
sprites, and the gradient f32-vs-Q16.16 interpolation class (tol 1 by
nature — an interpolation class, not a blend class).


## What's new in v38 — gamma_blend native on the GL tier: the ping-pong dst-read blend

**The named v36 follow-up, landed: the browser editor renders the
engine's v15 linear-light blend EXACTLY — the full-frame diff runs
262,080/262,080 pixels bit-exact (worst=0) on every gamma config,
including the full dusk+dither+vignette+gamma composition. The gamma
tier is now MORE exact than the legacy GL path.**

The engine is untouched (gamma is v15 semantics; the knob surface is
v36's). The work is the GL tier: under knob bit 4 the tri pass leaves
GL's fixed-function blending — which cannot express a mix in LINEAR
light — for an explicit dst-read blend in exact u32 algebra
(GLSL ES 3.0 integer ops; the S2L/L2S comptime LUT pair rebuilt in JS
with the round-trip pin asserted at build, uploaded as R16UI/R8UI
integer textures). The S2L-converted vertex colors ride the buffer so
gradient tris interpolate in linear light; flat tris ride
`L2S[S2L[c]]==c` back to the exact code. Every putPx branch replicated
with the engine's exact parenthesization (the dither joins the linear
index INSIDE the lutIdx clamp).

TWO real design bugs the gate caught, both about WHAT a dst read means
off the CPU:

1. **The carry** — the first draft ping-ponged per RUN: a run's
   triangles only cover their own pixels, so the write target's
   untouched pixels went two runs stale and the starfield vanished
   under the next draw. The frame's history lives in the DESTINATION
   at all times on the CPU; a GPU pass that writes elsewhere must be
   HANDED that history — the fullscreen carry blit
   (`glBlitFramebuffer`, NEAREST, exact) now precedes every
   dst-reading batch.
2. **The snapshot** — within one draw, a blended tri reads the
   PRE-DRAW texture: the HUD (blended) never saw the 3D quads
   (opaque) that shared its run — 225 pixels over band with the 3D
   color missing under the blend. The order-sensitive surface is the
   TRI, not the run: opaque tris draw in-place (no read), blended
   tris batch only while pairwise bbox-disjoint (no shared pixel = no
   intra-batch dependency), one carry blit per batch.

The gate leg (verify_web.sh configs E_f1/E_f4/F_f1): the derivation
instrument grew the gamma mode (`probe_web_calc.py`: the f64 LUT pair,
`put_px_gamma` inside put_px, `darken_lin`, the linear-space gradient
path) — all 43 gamma probes validated against the native runner's
`--gamma` PNGs FIRST (0 fails, every one at d=0) before the browser
ever ran; the full-frame diff zero beyond band; the cross-tier hash
re-proven (k=16/k=30 hash identically to k=0 — fb-only, restated
live); determinism on E_f1. NEGATIVE-TESTED: the knob OFF against the
gamma expectations fires 7 probes (d up to 67) + 11,295 over-band
pixels; a +5-corrupted expectation fires (and the v36
per-channel-absolute lesson stays load-bearing). The legacy configs
(A/B/C) are byte-identical to their v36/v37 behavior — the flat path
was never touched.

NOT claimed: gamma over the textured sprite pass (the host-composition
class — the engine has no opinion about host-owned pixels), the
Canvas2D fallback (no per-pixel dst read), and the wgpu host (no gamma
at all — a GPU-tier gamma host path is unstarted).


## What's new in v37 — the atlas + instance-feed surface: textured sprites in the browser

**The P25 queue's named follow-up rung, landed: the browser editor now
consumes forgepacks — textured sprites render in the WebGL2 tier through
the engine's own instance feed, and the web gate proves it against a
full-frame derived reference.**

The wasm ABI gains the C tier's render-feed surface (the tier-parity
doctrine, additive): the v29 texture plane (`lila_texture_install`/
`rect`/`count`/`clear`), the Path-B sprite manifest
(`lila_sprite_count`/`vert_count`/`verts`), and the v27 draw-list feed
(`lila_drawlist_count`/`instances`/`dropped_frame`/`expand` plus
`lila_drawlist_scratch` — the engine provides the expansion buffer
because the wasm tier has no host malloc). Thin twins only: zero new
engine behavior. Three new wasm suite tests pin the surface: the
round-trip/count/clear/init-wipe contract, the hash-blindness of
mid-timeline installs (the test_v29texmap red line, wasm side), and the
expand-parity pin (every instance's expansion appears VERBATIM in the
frame's stream). A new .mjs battery (`scripts/wasm_tex_test.mjs`,
4489 asserts) proves the ADDRESS PATH of every export in a real wasm
instance — the native tests cannot carry a 64-bit address through an
i32, so the decode is proven live.

The editor's atlas boot (web/editor.html): parse the FGP1 pack's ATL1
page + ATLS rows in JS, upload the page as a NEAREST texture, install
the rects through the ENGINE's plane, then render textured sprite
draws from `lila_drawlist_expand` — the oracle's own bytes for
geometry, the `build_gpu` uv rewrite (quantized to u16 exactly like
the host's copy) for sampling, the texture replacing the flat fill,
the instance modulate multiplying the texel per channel.

THE SESSION'S DEEP FIND (mapped by the gate development, now
documented): the engine's stream quad spans N-1-ish pixels (the Q15
LUT's cosA(0)=255) while the wgpu host's analytic cos renders the same
sprite one pixel wider with 1:1 texel mapping — the two GPU tiers
sample DIFFERENT texels mid-quad. The browser renders the engine's own
bytes, so its reference is the ORACLE semantics: a full-frame f64
replica of the exact pixel chain, anchored bit-exact against the CPU
raster outside the textured spans AND against the wgpu raster on the
tier-safe corner. The fixture's polys are deliberately asymmetric — a
symmetric poly's odd screen span puts a pixel center at the uv
midpoint t=0.5 exactly, an f32 interpolation tie the floor can flip;
an even span makes the class structurally unreachable (three real
debugging rounds banked: the python banker's-rounding vs Rust
half-away-from-zero u16 quantization, the vertex-quantized
interpolation vs the per-pixel formula, and the f32 tie itself).

The gate leg (verify_web.sh configs T_f1/T_f4): 18/20 derived probes
per frame, the full-frame diff ZERO pixels beyond the 2-LSB band, the
cross-tier state hash (installs are hash-blind — wasm == the same-tree
.so), determinism in a fresh chromium process, the wgpu host's
`--determinism` as the GPU-tier proof for the cart. NEGATIVE-TESTED:
dead installs fail the boot loudly; corrupted rects (+8) fail 12/18
probes; the new frame-race self-check caught the virtual-time
truncation class the hard way (T_f4's first gate run).

FULL BATTERY, all 8 gates green on the session's build: cargo 195+76;
30 suites (26 wasm tests incl. the 3 new); run_diff 18/18; goldens 73
zero-drift; SDK PASS; linkage x3 + live mem 2/8/24; GPU PASS all
seven legs; WEB PASS 8/8 configs + determinism x2 (the v36 configs
unchanged and green — the editor's flat path untouched). The .mjs
battery on the rebuilt module: editor_flow 13, wasm_abi 92,
wasm_snapshot 19, wasm_tex 4489.

NOT claimed: PGX sprites in the browser (the texture-as-geometry path —
the host's PGX quad building; unmapped sprites render flat, the
documented fallback), additive textured sprites (the fixture keeps
texels opaque and non-additive; the additive textured pipeline is
unprobed), the dusk/dither/vignette composition over textured pixels
(the tex configs run knobs=0; the post pass over texture is the v38
candidate), rotation/scale in the texel-identity probes (identity
transforms only — the f32 trig classes are the wgpu host's documented
domain), the atlas surface in the CANVAS2D fallback (flat colors only,
by definition).


## What's new in v36 — the WebGL2 web tier: the editor's real renderer + the browser gate

**The P25 web rung, landed: the browser editor now renders the engine's
own vertex stream through WebGL2 — the full token vocabulary, the
fidelity knobs, and a gate that proves it equals the CPU raster through
the editor's REAL boot path.**

The editor's old Canvas2D path drew every triangle with vertex 0's flat
color — gradients collapsed, no sky, no z mode, no vignette. The new
WebGL2 renderer (`web/editor.html`) consumes the same 14-byte stream
the CPU raster consumes, with the exact integer algebra in GLSL: the
checker/dusk clear with ordered dither at the quantization site,
Gouraud runs split per (additive, zflag) token key in stream order, the
z mode's closest-wins LESS test on the 12-bit token depth (z/4096 is
exact in Depth24 — the comparison is bit-exact), pattern-2 noise,
gradient `BAYER_G` dither (flat tris stay crisp — the flat fast path
honored), and the vignette post pass on exact integer products. The
Canvas2D path stays as the documented no-WebGL2 fallback.

The knob surface: `lila_render_knobs()`/`lila_set_render_knob()` join
BOTH the wasm and the C ABI (the tier-parity doctrine) — the five
framebuffer knobs as one bitmask. Four are hash-invariant (pinned by
the new wasm suite tests: a 60-frame chain identical under all knob
states and mid-run flips); `zbuf3d` also arms `tok3d`, so 3D carts
hash differently under it (test_v12's pin, restated live: the gate's
B-config hash differs from A's on BOTH tiers, identically).

The gate (verify.sh leg 8, `scripts/verify_web.sh`): the editor's real
boot path through headless chromium + SwiftShader WebGL2, four knob
configurations of one fixture (`demo/web_probe.lila`), each proven
three ways — the derived probes (scripts/probe_web_calc.py: the
starfield h32 replica, the cosA(0)=255 sprite transform, depthShade,
the modulate/putPx blend stack — every value validated against the
native runner's PNGs first), the full-frame classified diff vs the
native CPU reference (zero pixels beyond the band; the 45-degree fan
diagonal of the multi-color gradient fan is the enumerated boundary
class), and the cross-tier state hash — the wasm module in the browser
and the native .so (built in the same gate run) hash identically.
Determinism across fresh chromium processes: identical pixel readback
hash + state hash.

The debugging that made it honest: my `+0.25` f32 "exactness guards"
CORRUPTED every fractional product near an integer (139k pixels off by
one under the vignette until the guard became a proper
round-the-texel-to-integer); the gate's probe comparison took a
signed max of per-channel deltas — swallowing every
below-expectation error — until the corrupted-expectation negative test
caught it (the negative-test discipline working on the gate itself).
Three negatives proven: dead vignette (13 probes + 239k pixels), dead
z-test (the discriminator), corrupted expectation (the probe fires).

NOT claimed (the honest list): `gamma_blend` renders the legacy blend
on GL v1 (the linear-light LUT blend needs a dst read — the named
follow-up); the putPx per-blend Bayer offset under the dither knob is
not replicated in the GL blend path (stacked blends under dither
diverge up to 3 LSB — the band, documented); alpha<255 blend values
carry the /255-vs-/256 1-LSB class (the wgpu host's class); the
atlas/textured-sprite surface is not in the wasm ABI yet (the follow-up
rung: `lila_texture_install`/`rect` twins); texels exactly on
45-degree shared fan edges follow the GPU's fill rule (the enumerated
boundary class).

Full battery on the session's build, ALL 8 GATES GREEN: cargo 195+76;
30 suites (the new wasm suite: the knob round-trip, unknown-bit no-op,
init persistence, the 60-frame hash-invariance chain); run_diff 18/18;
goldens 73 zero-drift; SDK PASS; linkage x3 + live mem 2/8/24; GPU PASS
(all seven legs); WEB PASS (the new leg: 4 configs + determinism, all
cross-tier hashes matching). The .mjs wasm battery: editor_flow 13,
wasm_abi 92, wasm_snapshot 19.

## What's new in v35 — the sun and one shadow cascade (the last 3D ladder rung)

**The P25 3D feature ladder is COMPLETE: textured meshes (v32+v33),
skeletal/animated geometry (v34), and now sun + one shadow cascade (v35).**

The engine's fixed v16 sun becomes a first-class render input end-to-end.
The `light3d` fidelity knob gains a host-chair ABI surface
(`lila_set_light3d`/`lila_light3d` — the runner's `--light3d` for
embedders; render-only STREAM policy, never hashed state), and with the
knob on, both shading chairs agree on the sun: the engine's oracle
expansion rows go flat Lambert (the v16 integer path), and the wgpu
host's textured mesh pass takes the new sun+shadow pipelines — a
1024x1024 depth-only light pass (ortho +-512 world units at the origin,
the scene-scale box) rendering the texturable instanced feed along the
sun's view, and a lit fragment shader that projects the fragment's TRUE
world position into light space and hard-compares against the map.
Per-channel response = the engine's own AMB/SUN constants (the
two-implementation pin). The map is CONTENT-TRACKED like the v34
geometry: the shadow signature covers the draw ranges + each record's
MODEL transform and EXCLUDES the baked camera (the light rig is
world-fixed) — a camera-only frame never re-renders the map, a moving
model always does; `shadow_draws`/`shadow_updates` join --stats as the
discriminators (0-forever = the vacuous shadow, 1-on-static =
over-firing).

**Two real bugs caught on the way, both by the discipline:**

1. **A v32-latent engine bug, caught by the new ABI-knob test's FIRST
   run**: draw3diImpl's UNCLIPPED lit emit hardcoded the UV params to
   zero (a copy of draw3d's untextured lit emit, where zeros are
   correct) — with light3d/fog3d on, draw3dit's stream silently lost
   the texture vocabulary on unclipped tris AND broke the
   record-is-lossless contract (the oracle expansion, which passes
   pu/pv correctly, disagreed with the stream). Invisible since v32:
   every fixture ran light-off. One line + the lit-mode differential in
   test_v32draw3dit now pins it.
2. **The v33 affine-interpolation caveat, caught by the shadow probe's
   derived positions**: the v33 mesh pipeline writes clip w=1 (the
   perspective was applied by hand), making every vertex attribute
   interpolate AFFINELY IN SCREEN SPACE — exact only for constant-depth
   triangles (the v33 module doc's own caveat; its fixtures are
   constant-depth). The shadow projection needs the fragment's true
   world position; vs_mesh_lit now outputs the true perspective form
   (w = the Q24.8 view depth) so the GPU perspective-corrects wpos.
   The screen position and depth are IDENTICAL to the v33 form after
   the divide — the banked probes re-proved vs_mesh untouched.

The v35 debugging saga itself (five confounded theories — a separate
shader module, the attribute set, the struct return, "helper calls
mis-compile", a one-frame sampling lag — every one an artifact of
degenerate-by-construction debug shaders: a YZ quad's local x=0
collapses `vec4(f32(x),..)` to a line; a debug triangle keyed on
instance_index renders three coincident points) resolved to TWO real
convention bugs, both classic and both invisible to validation: the
GL-style ortho z row vs the Vulkan [0,1] depth convention (the whole
scene near-clipped, an empty map, everything lit), and the Q24.8 scale
(the ortho half-extent must be Q24.8 or everything clips 256x outside
the light volume). The lesson banked: bisect with shaders that CANNOT
be degenerate — encode the payload into a PROVEN triangle, never
rebuild the triangle from the data under test.

Gate leg 7 (`gpu_probe_shadow.lila` + `scripts/probe_shadow_calc.py`,
the derivation instrument): the oracle control quad is the KNOB's
non-vacuity proof (it renders the engine's integer flat Lambert through
the ABI; a dead knob depthShades and S6 fails — proven by negative
test), 10 hand-derived pixel probes (wall lit green 197 vs shadow 105,
blue 149 vs 101; the offset discriminator catches a z-less light basis;
the caster frontlit on its own batch), the shadow WALKS +36 at f6 in
BOTH directions (the newly-shadowed band AND the vacated band — a
frozen map fails each way) while mesh_reuploads stays 0 (the content
and transform trackers disagree by design — asserted), and the
camera-only spin frames stay shadow_updates=0. Negative-tested 4 ways:
zero bias (acne, 2 fails), inverted compare (8), never-rendered map
(9), knob no-op (S6 exactly). Determinism 300x2 under light (the
fixture: spin + the one slide; mesh_tex: the all-oracle cart under the
knob) + cross-process x2. NOT claimed: PCF, slope-scaled bias,
multiple cascades, sprites casting/receiving, oracle rows shadowing,
fog3d on the GPU, the ndl clamp (no camera-visible surface in the
fixture faces away from the sun — a genuinely backlit probe quad is the
v36 candidate).

### Verification summary (v35)

- `cargo test --release`: 271 passed / 0 failed (the v35 ABI-knob test
  in test_v32draw3dit: round-trip + the live switch + the lit-mode
  differential that caught the UV bug).
- `bash scripts/build_engine.sh --test`: all 29 suites pass.
- `bash scripts/run_diff.sh --all`: PASS 18 FAIL 0 (the UV fix is
  lit-mode-only; the corpus runs light-off, byte-identical).
- goldens: 73 files, zero drift.
- c_host SDK: VERDICT PASS. Bench linkage x3 + live mem 2/8/24.
- wgpu GPU: VERDICT PASS — all SEVEN legs (probe, determinism,
  cross-process, atlas+pgx, textured-3D, animated-geometry, sun+cascade
  shadow: 10 probes x2 + 300x2 x2 carts under light + cross-process x2).

## What's new in v34 — animated mesh geometry (the skeletal rung)

**The queue named it "the dirty-reupload problem the v32 same-frame-live
contract documents"; v34 closes it.** The v32 mesh record references LIVE
arrays ("the arrays are game-writable; expand immediately after the
frame"), and the v12 rig vocabulary (quat_aa/qmul/m4qt/m4mul/skinv — the
game orchestrates the rig, the engine crunches the math) re-poses `verts`
every frame in update(). The engine, the stream, and the expansion
oracle were always current; the v33 GPU host cached uploaded geometry
ONCE PER CART — honest only for static arrays. A skinv-rigged cart would
have rendered FROZEN AT ITS FIRST POSE on the GPU while the CPU raster
animated: exactly the silent-wrong-render class, invisible to every
existing gate (a determinism run freezes identically in both passes;
cross-process too).

**The fix is content-tracked re-upload in the host chair — zero engine
bytes.** At feed time the host rebuilds the vertex rows from the LIVE
arrays (nv/ni still capacity-derived, the record's lossless domain) and
compares against the last-uploaded snapshot: equal rows reuse the range
(static geometry: the v33 behavior, zero extra GPU traffic), changed rows
write_buffer over the SAME range (capacities are compile-time, so a
key's nv/ni never move). The compare is memcmp-exact over the bytes that
would upload — no engine ABI, no dirty bits, no hash-collision class.
Cost: O(cells) reads per mesh per frame (768-vert worst case ~18KB,
microseconds — the host already repacks every instance row per frame).
Two adjacent fixes shipped with it: a cart re-init now clears the
geometry cache (array ids are cart-local; stale entries would carry
wrong capacities), and geometry syncs ONLY for texturable batches (an
oracle-bound batch never draws from the GPU geometry buffers — the old
flow uploaded and re-uploaded them for nothing).

**THE VACUITY CATCH #3 (the v33 gate's own claim):** proving the fix
live exposed that the banked "textured path under motion" determinism
leg had NEVER RUN THE TEXTURED PATH — the determinism flow re-inits the
cart before pass 1, every cart load clears the texture plane, and the
v33 flow never re-installed the atlas, so BOTH passes ran the all-oracle
path (0 textured gpu draws, proven live with --stats). The v32.1 lesson
repeated at the gate level: a claim about a path that never executes.
Fixed: the host installs the atlas after every cart load (a real host's
boot flow — the determinism legs now run textured under motion, both
passes, identically).

**Gate leg 6 (verify_gpu.sh):** the `gpu_probe_skin` fixture — a 2-bone
rig through the FULL v12 vocabulary (identity quats make skinv exact
integer addition, so frame 1 and frame 4 are hand-derivable;
scripts/probe_skin_calc.py is the committed derivation instrument,
m4qt/m4mul/skinv replicated and cross-checked). The rig walks +16 world
units/frame beside a STATIC control quad that never moves. The probe
asserts: frame-1 quadrant texels, then frame-4 texels in the region ONLY
the moved rig covers (a frozen cache renders background there — FAIL)
AND background where the old pose was (a frozen cache renders the old
red pose there — FAIL): the staleness catch in BOTH directions. The
re-upload DISCRIMINATOR: mesh_reuploads == exactly 1 per frame (the rig)
— 0 means the tracker never fired (the v33 freeze), 2 means it
over-fires on the static control. The engine-side pose proof (rig_v[0]
moved in the live arrays, read through lila_array_ptr), feed non-vacuity
(mesh_count=2, batches=2, textured draws=2 every probed frame), and the
cold-cache red line (re-init + re-install + re-render must reproduce
frame 1's pixels AND hash exactly). Proven to catch the disease: patched
back to the v33 stale behavior, the probe fails 6 ways (reuploads=0,
moved-region background, vacated-region old pose); restored, 12/12. The
v33 static probe still passes under staleness — the new leg catches
exactly the class the old gates were blind to. Determinism: the same
fixture 300x2 (textured re-upload under motion — the child bone rotates
from frame 5) + demo/mesh_skin.lila 300x2 (a real 2-bone articulated
rig: root swings around Z, child around X at 3x through the parent
chain, posed twice with different model transforms — the CROWD batch:
two records, one (v,uv,i,tex) key, one instanced draw — plus the wire
oracle batch), cross-process x2.

**The differential corpus grows to 18:** mesh_skin (the flagship — the
v12 rig stack + the v32 mesh pass + the v34 re-upload in one cart,
600-frame interpreter == C AOT == LLVM AOT; the rig opcodes native on
all tiers, draw3dit on the machinery fallback, bit-identity by
construction with the vertex cells moving every frame).

**Scope honesty:** zero engine/compiler bytes changed (host + fixtures +
scripts + docs only) — the v33 perf bank stands as banked, no re-bank
claimed. The one usage contract documented: ONE pose per frame per mesh
(mutate in update, draw zero or more times — crowds share the posed
geometry through per-record model transforms); mutating between draws
within a frame is not captured by any record (the same-frame-live
contract's one exclusion). NOT claimed: GPU-side skinning (bones riding
the record and skinning in vs_mesh — saves the per-vertex skinv loop and
the per-frame re-upload) is the named v35 candidate if a probe ever
shows the re-upload cost mattering; at the documented O(cells)/frame it
does not.

## What's new in v33 — the wgpu textured-3D pipeline (the P25 3D ladder's second rung)

**v32 named this rung; v33 lands it.** The wgpu host consumes the v32
mesh feed end-to-end: static geometry uploads ONCE per cart through the
`lila_array_*` ABI (lazily per (v,uv,i) triple, nv/ni derived
capacity-based EXACTLY like expandMeshInstance — the record's
lossless-encoding domain holds from the host chair too), the 48B mesh
instances repack to 64B GPU rows per frame (model transform + the baked
camera state + the atlas rect resolved live through lila_texture_rect),
and `vs_mesh` expands each instance with the EXACT draw3dit oracle
algebra in f32 — a literal transliteration (mul256 floors, divF truncs,
the analytic 12-bit brad trig; exact-integer at yaw=pitch=0, which is
what the probe cart pins).

**The pass is DEPTH-TESTED** (Depth24Plus, nearer wins — the engine's
zbuf3d knob doctrine): sprites render first without depth, meshes
second against their own buffer, and the probe's near/far overlap
proves per-pixel occlusion (a broken depth test paints the far quad
over the near one and fails M5). Wireframe (alpha 0) draws, rectless
textures, and upload-overflow instances fall back to
`lila_drawlist_mesh_expand` as pre-transformed triangles (depth Always,
no write — the oracle already painter-sorted them; the v28 mixed-token
doctrine applied to meshes). A batch containing ANY wire/rectless
instance goes wholly to the oracle: an instanced draw cannot skip
single instances, and the honest contract says so.

**Gate leg 5 (verify_gpu.sh):** the `gpu_probe_mesh` fixture (camera
yaw 0 pitch 0 — every projection hand-derivable integer math) proves
11/11: quadrant texels through the ATLS rect, the DEPTH occlusion
proof, half-modulate over the far ring, the oracle flat quad's exact
depthShade curve, the wire band's opaque stroke, background, feed-shape
asserts (mesh_count=4 — NON-VACUITY, the assert that would have caught
the v32 demo cart; array ABI cells/ptr spot-checks incl. the v32.1
raw-u32 doctrine from the host chair), and the hash red line. Plus
determinism: the rotating-camera fixture (textured path under motion,
frame 0 static for the probe) and mesh_tex (animated all-oracle path)
300 frames x 2 passes each, cross-process hash files cmp-identical.

**Session context:** v32.1 (same session) fixed the vacuous demo cart
and added the checker's element-type contract — v33's mesh_count assert
is what caught it. The wgpu host's Cargo/wgpu stack is untouched
(wgpu 30, Vulkan-only, lavapipe in the sandbox); every pre-existing
gate leg (sprite probe 9/9, atlas 11/11, voidrunner determinism,
cross-process) re-proven green on the extended gate.

## What's new in v32.1 — the vacuous-cart fix: element-type contract for the draw3di family

**The v32 demo cart shipped BROKEN, and every gate that ran it was
green.** Two compounding authoring traps, both silent at runtime:
(1) `demo/mesh_tex.lila` declared no sprites, and `draw3dit`'s strict
`tex < n_sprites` bound dropped every call — the "UV-scrolling wall"
differential ran 600 frames against an EMPTY mesh feed (360 stream
verts = the starfield service layer, nothing else); (2) its uv and
index buffers were `arr fixed`, whose Q24.8 stores land 2 as 512 —
every index past nv, every triangle dropped even with sprites present.
Caught when the v33 GPU gate's `mesh_count` assert came back 0 — the
exact "vacuous differential" lesson the v32 suite banked, repeated in
the demo cart the suite never covered.

**The fix is a CHECKER contract, not a runtime patch:** `draw3di`/
`draw3dit` now enforce element types at compile time — `verts` must be
a `fixed` array (the documented Q24.8 vocabulary), `idx`/`uvs` must be
int-cell arrays (`arr u8/u16/u32/s…`; a `fixed` buffer is a loud
error explaining the ×512 trap), and a literal `nv` beyond a narrow
index buffer's addressable width is rejected (300 verts on `arr u8`:
indices ≥ 256 store masked and point at the WRONG vertex silently).
ArrInfo now carries the ORIGINAL element `Ty` (the checker's VT
collapsed every int width to VT::Int, losing the store-mask width —
the same collapse hid this whole class). `demo/mesh_tex.lila` fixed
(3 placeholder sprites keep tex 0..2 in-domain; `arr u32` uv/idx
buffers), the 600-frame interp==C-AOT==LLVM-AOT differential re-proven
NON-vacuous (mesh_count=3, stream 432 = starfield 360 + wall/wire
tris), and the compiler's own v12/v32 test fixtures — which used the
same broken `arr fixed` shape the rule now rejects — corrected.
Zero engine bytes changed; the engine always read the planes
correctly, the language surface just let carts corrupt them silently.

## What's new in v32 — draw3dit: the textured indexed-mesh pass (the P25 3D feature ladder's first rung)

**The rung Task 23 named ("textured meshes -> skeletal -> one shadow
cascade; the bridge + z-buffer + draw3di already exist"), landed as the
v27 precedent prescribes: the ENGINE-SIDE vocabulary + capture + expand
oracle in one rung (v32); the wgpu host's textured-3D pipeline is the
named v33 follow-up.** `draw3dit(verts, uvs, nv, idx, ni, x, y, z, yaw,
tex, rgba)` — draw3di's whole pipeline plus a per-vertex UV plane (2 int
cells per unique vertex, 0..65535 sprite-local normalized — the v29
atlas convention, so the GPU host maps UVs through the texture's ATLS
rect with the SAME rewrite math sprite atlas draws get) and a texture
id (the sprite-domain atlas rect; a tex outside the cart's sprites
drops the draw — the no-trap contract).

**The architecture claim this rung proves:** the CPU raster stays the
determinism oracle and keeps painting flat/depth-shaded tris, while the
UV vocabulary rides TWO side channels the hash chain sees and the GPU
host consumes — the stream's u,v slots (per-vertex, hash-visible, the
near-clip interpolating UVs with the same t16 as positions) and a NEW
48B MeshInstance draw-list record per call (v_arr/uv_arr/i_arr/tex +
model transform + the CAMERA STATE BAKED AT DRAW TIME, the v27
per-instance bake doctrine applied to meshes). The record expands to
the draw's exact stream bytes via expandMeshInstance — an INDEPENDENT
re-implementation of the whole pipeline (transform/project/cull/clip/
sort/wire/lit/flat) written from scratch in drawlist.zig, the shade spec
constants deliberately re-declared so drift on either side fails the
suite differential (the two-implementation pin).

**The implementation discipline: ONE shared core.** draw3di and draw3dit
are one `draw3diImpl` — the untextured path zeroes the UV slots in the
same vertex loop (so no stale draw3dit scratch can leak into a later
draw3di's clip interpolation), and the byte-identity of the untextured
paths is pinned by the suite (draw3dit with zeroed UV cells == draw3di,
byte for byte — the goldens and every existing cart ride on it).

**The wire floor: v13.** OP_DRAW3DIT = 0xC5 is a brand-new 3-operand
shape (a=vert arr, b=idx arr, c=uv arr; pops rgba, tex, yaw, z, y, x,
ni, nv) — a pre-v13 loader's unknown-op arm would decode it operand-free
and desync the stream SILENTLY (the SEL_W hazard class), so any cart
carrying it is written v13 and rejected loudly by every older runtime.
Both AOT backends lower it through the machinery fallback
(lila_interpreter_step — the real handler on the shared state,
bit-identical by construction; the cbackend's own comment anticipated
this: "plus any future opcode").

**Suites + gates, all green on the fresh rig:**
* compiler 271 (195 + 76: +3 v32 tests — the v13 wire pin with the
  legacy floor held, disasm round-trip with a/b/c operands, the checker
  rule family: three distinct buffers, nv*2 uv cells, tex int, placement,
  ni%3).
* test_v32draw3dit (new, suite #29): 15 tests — the refactor byte-identity
  pin, the UV oracle (emitted verts carry the uv array's coords through
  the index buffer), the expansion differential across a 120-round LCG
  transform matrix (cameras/yaws/pitches/positions/wire+clip straddles;
  all-culled draws must capture NOTHING), wire bands u=v=0, tex OOB
  drops, mesh batches (first-appearance order, stable within,
  sorted==raw regrouped, open-addressing key table — 1024 distinct
  (mesh,tex) keys per frame, batchCount 0 + count>0 = the honest
  fallback signal), mid-draw stream truncation NOT captured +
  mesh_dropped_frame set, Snapshot.restore invalidation, and the error
  contracts (bad index/small cap/stale arrays).
* run_diff PASS 17 FAIL 0 (the new demo/mesh_tex.lila differential cart:
  a UV-scrolling wall through draw3dit + a wireframe pass + a moving
  camera so every round crosses the clip path; hash chains bit-identical
  interpreter vs C AOT vs LLVM AOT at 600 frames).
* goldens 73 zero-drift (the untextured paths are untouched bytes);
  c_host SDK PASS; GPU PASS (lavapipe restored from the wiped env);
  gate 6 linkage x3 + the live memory-declaration probe (2/8/24).
* RIG REFRESH: 3 profile .so's rebuilt from v32 source, 3 build_game
  --so trios re-proven (300-frame interp-vs-AOT bit-identical + hot-swap
  uninstalls). RE-BANK: pair@32K interp 12.42ms/74.5% (held), AOT
  7.20ms/43.2% (139fps — the documented cross-run band; the frontier
  cells below held to the digit); move@64K interp 19.29ms/115.7% (noise),
  AOT 6.55ms/39.3% (153fps — HELD); pair@64K interp 27.84ms/167.0%
  (noise), AOT 16.39ms/98.3% (61fps — HELD, the 60Hz-budget milestone
  bank of v31.2 stands).

**Files:** compiler (ast/parser/checker/codegen/libyte v13
floor/disasm/tier/forge-logic/synth/gameplay/collide_class/arena — the
Stmt::Draw3DIT surface through all 8 match arms), runtime
(core/loader ver13/vm/render3d shared-core + clip UV interpolation +
emitLitTri UV params/drawlist mesh capture + batches + the expansion
oracle/lila_c 10 new exports), lila.h (LILA_MESH_INSTANCE_STRIDE 48 +
the mesh feed + the lila_array_* geometry ABI), runtime/src/
test_v32draw3dit.zig (new suite), demo/mesh_tex.lila (new differential
cart), scripts/run_diff.sh + build_engine.sh (the two lists),
docs/LANGUAGE.md, CHANGES.md.

## What's new in v31.2.1 — the last dead big/huge memory declarations, excised: SPEC.md still shipped them

**The task title that kept surfacing in session summaries ("fix the
big/huge dead-profile memory declarations") was ruled stale twice — the
BUILD presets were fixed at v26.3 (mem_mb 8/24) and re-verified live at
v29.1 — but the ruling missed a carrier: the SPEC's own profile table
still declared `big` (4MB …) and `huge` (8MB …), the exact
dead-on-arrival numbers the v23.14 audit found.** A host integrator
reading SPEC.md to build a matching profile would recreate two presets
the core.zig comptime guard refuses to compile. Docs are shipped
surface; this entry closes the audit's first finding for real.

**The verification chain (no zig/cargo this session — toolchains wiped
by the sandbox reset again, 4th time; every claim below is
toolchain-free and re-runnable):**

* **Exact arithmetic replication** (`scripts/profile_map_math.py`): the
  comptime map derivation from core.zig re-implemented line-for-line.
  Triple-oracle: it reproduces test_map.zig's 23-rung default-profile
  ladder EXACTLY (MAP_END 0x1894C0), the v29.1 live load measurements
  (big 8MB @ 76%, huge 24MB @ 92% — the map is unchanged through v31.2;
  v30–v31.2 scratch is threadlocal, outside c.mem), and the ORIGINAL
  failure mode (big needs >= 7MB, huge >= 23MB — the v23.14 guard
  refusals, reproduced on paper).
* **Live rig probe** (`scripts/profile_mem_probe.c`, committed):
  dlopens the three shipped rig .so's and asks each engine for its own
  declaration — `lila_mem_mb()` reads 2 / 8 / 24 MB on the v31.2 rig
  (Task 23's rebuild). Catches an under-declared preset AND a bench dir
  whose .so was built from the wrong profile — the stale-rig class
  verify.sh gate 6's linkage check cannot see. Candidate gate-6
  extension once toolchains return (NOT wired now: that would claim a
  gate state the full battery can't re-prove this session).
* **Sweep**: every other surface is current — engine_profiles.sh (8/24
  + the v23.14 comments), build_engine.sh `--list`, INTEGRATION.md's
  v29.1 verified row; README/LANGUAGE.md carry no profile numbers. The
  SPEC's v7-era MAP_END narration (0x188100) also gained the missing v8
  note: the optimizer tail (FSM tables + fitted sfx) extends MAP_END to
  0x1894C0, additive.

**Files:** docs/SPEC.md (the profile table: big 4→8MB, huge 8→24MB, the
dead-on-arrival provenance, the full knob whitelist incl. v24 `asset_mb`
+ v27 `max_instances` + the fidelity switches, the v8-tail MAP_END
note), scripts/profile_mem_probe.c (new — the live declaration probe,
run from the repo root: `cc -O2 -o /tmp/p scripts/profile_mem_probe.c
-ldl && /tmp/p .`), scripts/profile_map_math.py (new — the
triple-oracle map replication), CHANGES.md (this entry).

## What's new in v31.2 — the fine-cell merged window: cellpx = ceil(rpx/2), the 5x5 gather, chain compaction — and pair@64K AOT UNDER the 60Hz budget

**The rung v31.1 named, with its exact predicted trap ("MAX_CELLS=8192
forces coarsen-by-doubling back up at r/2 for the yardstick worlds, so
this rung also touches the scratch sizing").** The v31 tight r-box window
was CELL-GRANULARITY-LIMITED at cellpx == r — measured -9.5% candidates,
not the modeled -57%, because only a cell whose ENTIRE extent is >= r
away can drop, and at cell == r that is at most the 4 corner cells (A
leeward). The fix is not more filter cleverness at the same geometry; it
is FINER CELLS in the merged pass only:

* **makeGeoFine**: cellpx = ceil(rpx/2), coarsened by doubling under a new
  MAX_CELLS_FINE = 32768 (heads/tails capacity 8192 -> 32768: 256KB
  threadlocal BSS, lazily paged; the LEGACY 8192 cap and its byte-frozen
  v26.4 ladder are untouched — the mutation-net cart and the sealed
  goldens ride them). The 512px/r6 yardstick lands at cellpx 3,
  171x171 = 29,241 cells — NO coarsen, the exact geometry the re-banked
  numbers claim.
* **The 5x5 window**: +-2 cells (sound for ANY cellpx >= ceil(rpx/2): a
  true pair has |dx| < R strictly, and R <= 2C puts the partner's clamped
  cell within +-2 — borders included, doubling only widens; the suite
  pins the property on a 9-radius x cell-boundary-lattice x LCG sweep).
  The box test is HOISTED per axis — the distance is a per-row quantity
  in y and a per-col quantity in x (10 three-way maxes + 10 SATURATED
  squares, each clamped to r before squaring so the stored square is
  i64-safe for ANY radius and ANY out-of-world A), then each of the 25
  cells costs one compare pair + add + compare.
* **Chain compaction** (the rung's second half, born from the probe
  killing the first build): a DRAINED chain swaps with the last active
  gather slot and hn shrinks. The min over chain heads is SET-BASED
  (packed (slot<<4)|row handles are unique), so the pop order is
  provably identical — the suite differentials pin it.
* **Lean build**: the merged build PREPENDS and never touches tails —
  only heads is cleared (halves the per-pass clear at 29,241 cells).

**THE HONEST A/B (probe, same boot, back-to-back, fresh-compiled
pair4096, 300 steady frames — three rounds, the instrument doing its
job):**

| build | frame med | walk-only | cand/A | ns/cand |
|---|---|---|---|---|
| baseline (v31.1) | 24,189us | 8,296us | 70.30 | 28.8 |
| fine v1 (grid+window only) | 25,996us **(+7.4%)** | 9,746us | 46.72 | 50.9 |
| + chain compaction | 24,471us | 7,298us | 46.72 | 38.1 |
| + lean build (FINAL) | **23,245us (-3.9%)** | **7,199us (-13.2%)** | **46.72 (-33.5%)** | 37.6 |

The candidate volume dropped -33.5% on the first build (deterministic,
46.72 cand/A — not the modeled -53%: the 5x5 kept area is the 9
plus-arm cells that never drop + 4 diagonal cells + a partial ring,
~215px2 effective vs the 140px2 model — the third model the probe has
banked the error of), but the frame got SLOWER: the min-pop scanned all
25 gather slots per pop, and the fine window holds ~15 shorter chains
vs the coarse 9 — the dead-slot scans ate the whole candidate win (probe
per-cand 28.8 -> 50.9ns). Chain compaction turned the scan live-chain-
proportional and recovered the win: walk-only -13.2%, frame med -944us
(-3.9%), build +3.7% after the tails clear was dropped. Volumes that
must not move did not move: touches/A 27.31, touchingA 51,407.4, enters
4,661.7/f — identical to the digit across every build.

**PROOFS.** (1) Window sufficiency as a direct property test (radii 1px,
3, 5, 6, 6.75, 9, 12, 24, 64 x every cell boundary and leeward edge x
the |dx| = R-1/R-2 fringes x 50K LCG pairs per radius — the exact
boundary |dx| = R-1 must be in-window, |dx| = R has no obligation).
(2) makeGeoFine sizing ladder pinned (yardstick 171x171, odd/ceil/sub-
pixel radii, coarsen landings, magic consistency) AND the legacy v26.4
ladder byte-frozen against an independent recomputation (a fine-grid
change may never move the sealed geometry). (3) All four v31/v31.1
differentials re-run green now CROSSING geometries (merged at r/2 vs
legacy at r — a stronger oracle than before): solo x200, multi-row x100,
the cross-row hiding construction, mutations-between-ops x60. (4)
run_diff 16/16 PASS — the corpus's 0xC4 carts (incl. kill-inside-enter
solo rows) are bit-identical under the fine window, as the class proofs
demand; goldens 73 zero-drift; 28 suites (test_spatial 34 -> 36); cargo
268; c_host SDK PASS; GPU gate PASS (probe 9/9 x2, determinism 300fx2,
cross-process, atlas 11/11 x2).

**Re-banked matrix (fresh v31.2 rig: three profile .so's + three bench
binaries rebuilt, readelf NEEDED green x3; three fresh build_game.sh
--so trios each re-proving 300-frame interp-vs-AOT + draw-list
bit-identity at build time):**

| cell (profile) | interp | dlopen AOT | v31.1 bank |
|---|---|---|---|
| pair@32K (big) | 12.49ms / 74.9% | 6.66ms / 40.0% (150fps) | 12.77/76.3 -> 6.96/41.6 |
| move@64K (huge, no-scan control) | 18.96ms / 113.7% | 6.54ms / 39.3% (153fps) | 18.99/113.5 -> 6.63/39.5 |
| pair@64K (huge) | 27.58ms / 165.5% (36fps) | **16.40ms / 98.4% (61fps)** | 29.01/173.2 -> 17.22/103.0 |

**THE HEADLINE: pair@64K AOT is UNDER the 60Hz budget — 98.4%, ceiling
61fps — and the yardstick matrix's every AOT cell is now at or under
budget** (40.0% / 39.3% / 98.4%). The no-scan control held (the win is
the scan path, not the environment); the interp cell stays honestly over
(the collide scans are engine code in both modes — AOT lifts the movement
wall, the PIC-taxed .so interp carries both). The direct-engine steady
frame (probe, non-PIC) is 23.2ms med. The remaining honest levers on
this cell: the build's grid-store pass (1.1ms — tails-clear already
halved) and the per-A fixed gather (~0.6ms of the 25-slot window) — NOT
the pop body, which v31.1+compaction have mined out.

**Files:** runtime/src/spatial.zig (MAX_CELLS_FINE + makeGeoFine + the
5x5 hoisted window + chain compaction + lean build), runtime/src/
test_spatial.zig (34 -> 36: the sizing ladder + the window-sufficiency
property).

## What's new in v31.1 — the merged-pass candidate cache: the pop stops re-reading what the compiler proved stable

**The rung the v31 roadmap named: "cutting the candidate re-read count
itself (the mid-scan-mutation contract's price)."** v31 landed the class
proofs (Pure/Add, Mut+pos_free) and used them to restructure the SCAN;
this rung uses the same proofs to restructure the CANDIDATE BODY. The
merged pop re-derived each candidate's position from c.mem per pop —
`genAtBase` + `fastLoadPair` + the handle address math — because the
legacy contract re-reads live field values (mid-scan mutation must stay
observable). For every row the compiler admits to a 0xC4 op, that re-read
is provably redundant:

* **Pure/Add rows** (the merged groups): no writes at all — positions,
  liveness, generations are ALL stable for the whole op.
* **Solo-tight rows** (Mut+pos_free, count 1): the handler cannot write
  B.x/B.y through ANY path (call-transitive `pos_free`) — positions are
  stable even though the handler may kill, spawn other types, teleport A,
  or mutate anything else.

**THE MECHANISM.** The build already loads every B position to place it
in the grid; `bcxy[slot][row]` (SLOT-MAJOR, matching mnext's layout — one
slot's 15 rows are 120 contiguous bytes, the same cache lines the chain
advance already warms) caches it, and the pop reads the cache instead of
re-deriving it. `genAtBase` moved out of the pop entirely: the
handler-arg handle `bh` is recomputed lazily at FIRE time, and only
~1% of candidates ever fire. Soundness of the lazy handle: a LIVE slot's
generation can only change via a kill of that slot (dead slots are
skipped before any fire) or a spawn into B's type (spawn-init writes
B.x/B.y → `pos_free(B)` false → that row cannot be 0xC4; Pure/Add rows
spawn nothing) — so fire-time gen == build-time gen for every fired pop,
the exact handle the legacy pop computed. **What is deliberately NOT
cached: liveness.** A solo-tight handler may KILL partners mid-scan (the
corpus's kill-inside-enter rows), and the engine cannot see class bits —
the wire has none — so the per-pop `aliveAtBase` stays for every 0xC4
row. The legacy 0xC2 path is byte-untouched; the scratch plane is
engine-owned threadlocal (60KB default / 480KB huge, .bss, never hashed,
never snapshotted, no memset — every reachable entry is written by the
op's build before any pop can read it, and stale entries from earlier
frames are unreachable because no chain references them).

**PROOFS.** (1) The new suite pin `v31.1: candidate cache survives
mutations BETWEEN ops` — 60 LCG worlds where the world is moved, killed,
and respawned (gen bumps on reused slots) between two merged ops, with
the merged counts required to equal the legacy per-pop-re-read counts on
the mutated world: a stale cache entry would scan ghosts. (2) The v31
differentials re-run green (solo-tight-vs-legacy x200, merged-vs-
sequential x100, the cross-row-hiding construction). (3) The probe's
observable volumes over 300 frames of pair4096/huge are IDENTICAL to the
digit (cand/A 70.30, touches/A 27.31, touchingA 51,407.4, enters
4,661.7). (4) Full battery all 7 gates green; the three build_game --so
trios re-proved 300-frame interp-vs-AOT + draw-list bit-identity at
build time.

**THE HONEST MEASUREMENT (probe, same boot, back-to-back,
pair4096/huge, 300 steady frames):** frame med 26,083 -> 24,753 us
(-5.1%); walk-only 10,096 -> 8,461 us (**-16.2%**); per-candidate
35.06 -> 29.41 ns (-5.65 ns — the removed gen+pair loads PLUS the
slot-major locality win; the model said 2-4 ns, the locality halved the
rest — the instrument banks the model's miss again); build +74.6 us
(the cache store, +7% on a 6% share). Volumes identical.

**Re-banked matrix (fresh v31.1 rig: all three profile .so's + bench
binaries rebuilt, readelf NEEDED green x3; three fresh `build_game.sh
--so` trios each re-proving 300-frame interp-vs-AOT bit-identity):**

| cell (profile) | interp | dlopen AOT | v31 bank |
|---|---|---|---|
| pair@32K (big) | 12.77ms / 76.3% | 6.96ms / 41.6% (144fps) | 12.95/77.6 -> 6.80/43.1 |
| move@64K (huge, no-scan control) | 18.99ms / 113.5% | 6.63ms / 39.5% (152fps) | 18.53/113.9 -> 6.13/39.6 |
| pair@64K (huge) | 29.01ms / 173.2% (35fps) | **17.22ms / 103.0% (58fps)** | 29.98/182.2 -> 18.60/113.6 |

The control held inside this sandbox's documented cross-run band (interp
+2.5%, AOT +8% — the throttling sandbox's AOT cells have swung ±8%
before); the frontier cell moved **-0.97ms interp / -1.38ms AOT
(-7.4%, 113.6% -> 103.0%)** — the largest single scan cut since v26, and
pair@64K AOT is now within ONE noise band of the 60Hz budget (p95
17.39 vs 16.67) rather than honestly over it. The next rung on this
cell is finer cells (cellpx=r/2, a 5x5 window — a documented geometry
divergence class needing the v26.4 treatment), not more pop-body work.

**Files:** runtime/src/spatial.zig (bcxy + the pop body + the lazy fire
handle), runtime/src/test_spatial.zig (the mutations-between-ops pin;
33 -> 34 tests).

## What's new in v31 — the mutation-free-handler proof: classes, the merged same-A pass, the tight window — and the honest death of the -7ms model

**The designed rung, landed — and its headline number falsified by its own
instrument.** v30 designed v31 on the probe's two-point fit: "63.5ns/A
fixed" made merging the 15 same-A scans look like -4.0ms, and a
box-vs-circle area ratio (9r² vs πr²) made the true-r window look like
5.18 -> 2.25 candidates/A (-3.0ms) — scan ~10ms -> ~3ms, pair@64K AOT to
~45% budget. The machinery is built, the semantics are proven bit-identical
by three independent oracles, and the measurement says the model was wrong
on BOTH terms. The probe banked its own model's error for the second
version running — that is the instrument doing its job.

**THE COMPILER PROOF (the part the engine cannot do alone).**
`compiler/src/collide_class.rs` classifies every fn call-transitively
(draw-safe-fixpoint style):

* **Pure** — no effect at all (no stores, no spawn/kill/audio/camera/
  save/goto/draw/collections, no state-advancing reads: rand, mnext).
  Reads are unrestricted — a Pure handler has no output channel.
* **Add** — the ONLY writes are `g = g + e` / `g += e` on an integer-family
  global (Fixed|UInt|SInt|Ang — the VM's adds WRAP, so each global lives
  in a ring Z/2^n and a multiset of increments sums order-independently).
  The order-invariant READ side is proven too: no global that ANY Add fn
  RMWs (a read of `hits` in `if (hits > 10) hits += 1` interleaved with
  another handler's `hits += 1` is observable — the positional base read
  of the RMW itself is excluded, a second read (`hits = hits + hits`)
  counts and demotes); no `touch_*` field (the engine's exact mid-pass
  write set) through a non-arg base — reads via the a/b params are proven
  order-consistent (per-A row order is preserved inside the merge),
  loop-var/lookup/call-result reads demote. Float globals are excluded
  (IEEE + is not associative).
* **pos_free(B)** — independent per (handler, B-type): no store and no
  spawn-initializer write to an x/y field of B, through any path (lookup,
  loop var, helper param, spawn with slot-reuse). Kills do NOT count (the
  per-candidate liveness re-check covers them); A-type or third-type
  position writes do NOT count (A's position is cached per A-walk in both
  paths; other types are never candidates).

The classes drive `gameplay::lower_collides`'s grouping: ADJACENT
same-(A, radius) rows whose handlers are Pure/Add merge into ONE
`OP_SPATSCAN_MERGED` (row order preserved, runs capped at 15, larger
runs split — always correct); a Mut row with pos_free(B) earns the SOLO
op (count 1 — no reordering, exactly the tight window); everything else
keeps the exact legacy `OP_SPATSCAN`. The classes never reach the wire:
the presence of a row inside the merged op IS the proof's bit — the
format-versioned surface (G0.3). **v12 wire floor** (loader allowlist +
`emitted_version`): a pre-v31 loader's unknown-op arm would decode 0xC4
as no-operand and silently desync the stream (the SEL_W hazard class);
old runtimes reject v12 loudly. v11 files read forever; legacy 0xC2
opcodes are byte-untouched. The mutation-net cart (teleporting + spawning
enter) classifies Mut + NOT-pos-free and lands on the legacy path ON
PURPOSE — its net keeps pinning the old semantics.

**THE ENGINE SIDE** (`spatial.runScanMerged`): N rows as ONE A-walk
against ONE shared uniform grid. Chains are SLOT-MAJOR across rows with
packed `(slot<<4)|row` handles — the 9-way min-pop compares slot-major
so a row's candidate hidden behind an earlier-slot blocker still pops
in the legacy slot order (a row-major packing breaks the enter argmin;
the construction case has its own suite test). ONE window gather per A
with the TIGHT r-box filter: each of the 9 clamped cells' TRUE px extent
(edge cells unbounded — exactly what colOf maps there) tested against the
r-ball around A's cached position, saturated (a single axis >= r drops
before any square could overflow); drop iff min box distance² >= r² —
the exact touch boundary (d2 == r² does NOT touch). The center cell is
kept unconditionally (conservative; survives out-of-world A). The per-
candidate body is the legacy algebra verbatim (liveness re-check, fresh
position re-read, the sqrt-free d2 < r² test with the 2^62 corner).
`mnext` is slot-major (`[MAX_ENT][15]`) so the 15 rows' links at one
slot share a cache line. AOT: the op routes through the
lila_interpreter_step fallback exactly like 0xC2 (both backends' depth
models gain the `(0,0)` entry) — cross-backend identity by construction.

**THE PROOFS (three independent oracles):**

1. **Byte-identical state A/B**: the yardstick recompiled merged (v12)
   vs the committed legacy lowering (v11), same source, 300 frames,
   full 2MB snapshots compared with the code/metadata planes masked:
   ZERO diffs across globals (hits), every entity field incl. all 15
   touch fields, the vertex stream (render output) and the audio ring;
   identical schema sig + spawn denials. Enters: 4,661.7/frame in BOTH
   (the probe's counter). (The movie-chain A/B is INVALID
   cross-lowering — the chain hashes the decoded code plane; the
   snapshot mask is the honest comparison.)
2. **Suite differentials** (test_spatial, 33 tests now): solo count=1
   vs legacy over 200 LCG worlds (borders + out-of-world + the r<cellpx
   coarsen case); 3-row merged vs sequential scans over 100 worlds; the
   cross-row-hiding construction case. 23 new cargo tests pin the class
   analysis (additive-store forms, the double-read demote, the RMW-read
   interference, float exclusion, rand, touch-read arg-paths, pos_free
   through helpers/loops/spawn-inits).
3. **The corpus gates**: run_diff 16/16 both backends 600 frames —
   diff_spat's kill-inside-enter rows are Mut+pos_free and now run the
   SOLO TIGHT path with kills mid-scan (the corpus directly exercises
   the pos_free proof); the mutation cart stays legacy by
   classification. Goldens 73 zero-drift; all 7 gates green including
   the GPU gate (lavapipe: probe 9/9 x2, determinism, cross-process,
   atlas 11/11 x2).

**THE HONEST MEASUREMENT (the model dies, the numbers live).**
Back-to-back same-state probe runs, pair4096/huge, 300 steady frames:

| | legacy (v11 cart) | merged (v12 cart) | delta |
|---|---|---|---|
| frame mean | 26.37ms | 25.90ms | **-1.8%** |
| walk-only | 10.23ms | 9.60ms | -6.1% |
| walks/frame | 61,440 | 4,096 | /15 (the merge works) |
| cand/A (per row) | 5.18 | 4.69 | **-9.5%** |
| enters/frame | 4,661.7 | 4,661.7 | identical |
| ns/candidate | 32.2 | 33.4 | ~equal |

Two model errors, both measured:

* **The tight window's granularity**: cells are INDIVISIBLE (cellpx == r),
  and with cellpx == r the orthogonal cells can never drop (their nearest
  boundary is always within r); only the 4 corner cells drop, and only
  when A sits leeward in its cell — the area-ratio fantasy (9r² vs πr²)
  applies to CONTINUOUS windows, not 9 discrete cells. The real cut is
  ~9.5% of candidates (measured 5.18 -> 4.69/row), not 57%. Reaching ~2.25
  needs finer cells (cellpx = r/2, a 5x5 window of half-size cells — a
  different fixed-cost tradeoff, future work).
* **The fixed cost was never 63.5ns on this machine**: cross-fitting the
  legacy and merged walks (61,440f + 318Kp = 10.23ms; 4,096f + 288Kp =
  9.60ms) puts today's per-walk fixed at ~6ns (the 9 window loads are
  warm-cache and superscalar) — the v30 two-point fit's dominant term was
  an artifact of that day's machine state. The 15x amortization only ever
  bought ~0.37ms; the per-pop row indirection (~+1ns, the arrays the
  legacy compiled to scalars) eats a third of it back. Net: ~-0.6ms
  walk-only.

**Re-banked matrix (fresh v31 rig: all three profile .so's + bench
binaries rebuilt from v31 source, readelf NEEDED green x3; three fresh
`build_game.sh --so` trios each re-proving 300-frame interp-vs-AOT
bit-identity at build time):**

| cell (profile) | interp | dlopen AOT | v30 bank |
|---|---|---|---|
| pair@32K (big) | 12.95ms / 77.6% | 6.80ms / 43.1% (139fps) | 12.77/78.8 -> 6.41/41.0 |
| move@64K (huge) | 18.53ms / 113.9% | 6.13ms / 39.6% (152fps) | 18.86/115.5 -> 6.07/39.5 |
| pair@64K (huge) | 29.98ms / 182.2% (33fps) | 18.60ms / 113.6% (53fps) | 30.33/184.8 -> 17.93/110.1 |

The control cell (move@64K, no scan) held within ±2%; pair cells moved
-1.2% (interp, consistent with the probe) and +3.7-6% (AOT) — inside
this machine's cross-run noise band on a throttling sandbox (the probe's
own frame medians swing ±0.7ms run-to-run). pair@64K remains THE honest
frontier cell, over budget in both modes, now measured under the merged
pass. The next real lever is NOT more scan work at cellpx == r — it is
finer cells (window granularity), or cutting the candidate re-read
count itself (the mid-scan-mutation contract's price).

**ALSO FIXED (found by the new disasm arm):** the disassembler had NO
`OP_SPATSCAN` extra-word arm at all — any spatial cart's disasm silently
desynced after the first collide op since v24 (the width-walk never
consumed the 8 extra words). Both arms now read and display their
extras; 0xC2/0xC3/0xC4 gained names in the op table. Latent, never
hit by a gate (disasm is a dev verb), but exactly the drift class the
width-walk warnings exist for.

**Files:** compiler/src/collide_class.rs (the proof, 23 tests),
gameplay.rs (the grouping), codegen.rs/libyte.rs/disasm.rs (the op + v12
+ the disasm fix), loader.zig (v12 + the decode arms), vm.zig (the
dispatch), spatial.zig (runScanMerged + the tight window + mnext),
test_spatial/test_loader (the differentials + the version pin),
probe_pair.zig (solo+merged counter totals + the v31 line), verify.sh
(test count 172 -> 195).

## What's new in v30 — the pair@64K scan wall, attributed by probe and cut where it is provably safe

**The frontier, measured before touched.** v29.1 banked pair@64K as the
only over-budget cell (31.75ms interp / 19.45ms dlopen-AOT of the 60Hz
budget) and named the scan pipeline the next frontier. v30 builds the
instrument that attributes it honestly — `runtime/src/probe_pair.zig`
(root-declares `SPAT_STATS`, arming comptime-gated counters + section
timers inside `spatial.zig`; every shipping build compiles the increment
sites out, zero frame-path cost, the engine-profiler discipline) — then
spends the attribution on the cuts that cannot move a single observable
bit, and re-banks.

**The attribution (steady-state, fill window excluded — the bank's
1000-frame mean dilutes with 170 spawn-storm frames; the probe separates
them).** On the huge profile, pair4096, 300 steady frames:

- frame 27.08ms interp: scan share 51.8%, movement+draw+engine 13.06ms
- scan = walk 10.74ms + grid build 1.36ms + handlers 0.80ms
- handler churn is NOT the wall: 4,662 enters/frame (84% of A holds
  contact; enter fires only on first-touch 0->positive transitions),
  148-172ns/call — the pre-probe theory of "40K handler calls/frame"
  was WRONG by 8x, which is exactly why it was measured instead
- two-point cost fit (r6 + r1 carts): 75.5ns fixed per A-walk +
  19.3ns per candidate, 5.18 candidates/A, 22.1ns per build step

**The three v30 cuts (all bit-exact by construction, all pinned):**

1. **Magic-reciprocal floor geometry** (`Geo` + `magicFor`). The scan's
   ~245K `@divFloor`-by-runtime-cellpx sites per frame (2 per build
   step, 2 per A-walk) were hardware idivs; each is now one mulhi+shift
   against `m = ceil(2^40/cellpx)` — the Granlund-Montgomery / Ridiculous
   Fish round-up reciprocal, EXACT for the scan domain (n = x>>8 < 2^23,
   cellpx <= 2^16 guarded with a plain-divFloor fallback: n*e < 2^39 <
   2^40, 2x margin). The negative branch returns 0 — identical to
   clampTo(divFloor(neg)) by a three-line proof. Suite pin: exhaustive
   sweep cellpx 1..1024 x n 0..65535 x both sub-pixel fringes (134M
   points) + every cellpx to 2^16 at the q*d+{-2..3} quotient lattice
   spread to the 2^23 domain ceiling + the negative corner lattice.
2. **Adjacent-pair field loads** (`ent.pairOk` + `ent.fastLoadPair`).
   (x,y) are adjacent 32-bit row fields in practice; when the descriptors
   prove it (same row geometry, byte-aligned, y at x+32bits, both 32-bit)
   one u64 window read replaces two fastLoads — the same bytes, the same
   shifts, the same sign handling, bit-identical BY CONSTRUCTION
   (fastLoad's bits==32 path IS @bitCast(@truncate(window))).
   Per-scan proof, per-candidate/walk/build-step application, generic
   fallback when not adjacent. Suite pin: pair-vs-2x-fastLoad equality
   over sign corners + LCG noise + dead rows, plus pairOk's conservative
   rejections.
3. **Window-gather clamp hoist** — the 3x3 gather clamped ar-1+dy /
   ac-1+dx for all 9 pairs (18 clamps); the 3 rows / 3 cols are clamped
   once (6) and the gather reads the identical cells in the identical
   order.

**The honest result: ~1ms, not the ~3ms modeled.** Steady interp frame
27.08 -> 26.02ms (-3.9%); fixed per-A-walk 75.5 -> 63.5ns; build step
22.1 -> 18.5ns; per-candidate 19.3 -> 19.2ns (untouched, by design —
the candidate re-reads ARE the mid-scan-mutation contract Task 15's net
pins). The idiv estimate was the big miss: modern short-divisor idiv is
~8 cycles, not the 25+ modeled. The probe banked the model's error
alongside the wins — that is the instrument doing its job.

**Re-banked matrix (fresh v30 rig: all three profile .so's + bench
binaries rebuilt; every AOT trio re-proved 300-frame bit-identity at
build time; all 7 gates green).**

| cell (profile) | interp | dlopen AOT | v29.1 bank |
|---|---|---|---|
| pair@32K (big) | 12.77ms / 78.8% | 6.41ms / 41.0% (146fps) | 13.54/81.0 -> 7.32/43.0 |
| move@64K (huge) | 18.86ms / 115.5% | 6.07ms / 39.5% (152fps) | 19.16/114.5 -> 6.60/39.4 |
| pair@64K (huge) | 30.33ms / 184.8% (32fps) | 17.93ms / 110.1% (55fps) | 31.75/190.1 -> 19.45/114.8 |

(move@64K is the no-scan control — its deltas are the day's noise band.
The .so rig carries its documented PIC tax vs a direct engine build:
the probe's direct-engine steady interp is 26.02ms where the .so bank
reads 30.33 — both numbers are honest, they answer different questions.)
pair@64K AOT steady-state: ~15.5ms estimated via the probe's scan
split + the move-cell AOT residue — under budget, no headroom.

**The next rung is now a designed, numerically justified v31 — not a
guess.** The probe says what remains: 63.5ns/A fixed (9 window loads +
3 field I/O + bitmap step — irreducible within the per-scan contract)
and 5.18 candidates/A of which only 1.82 touch (65% of candidate tests
are window overshoot: box (3r)^2 vs circle pi*r^2, inherent to uniform
grids). Both fall TOGETHER under one compiler proof the engine cannot
make alone: **mutation-free collide handlers** (the compiler's existing
purity analyzer, extended to the enter/exit fns of each collide group,
carried as a format-versioned per-group bit). With that proof: the
candidate stream becomes unobservable, so (a) the window may tighten to
the true r-neighborhood (5.18 -> ~2.25 cands/A, -3.0ms) and (b) the 15
same-A scans may merge into one A-pass (fixed cost amortized 15x,
-4.0ms) — scan ~10ms -> ~3ms, pair@64K AOT to ~45% budget. That is
format-surface work (G0.3 versioning doctrine) and gets its own entry.

**Files:** runtime/src/spatial.zig (Geo/magicFor/gather hoist/probe
hooks), runtime/src/entity.zig (pairOk/fastLoadPair),
runtime/src/probe_pair.zig + scripts/probe_pair.sh (the instrument,
committed), runtime/src/test_spatial.zig (30 tests: +2 equivalence
pins), the re-banked rigs.

## What's new in v29.1 — the big/huge profile rig refresh: dead-stale presets re-banked on v29, and the stress-cart generator restored

**The two presets, dealt with.** The `big` and `huge` build profiles were
the audit's first dead-on-arrival finding (v23.14 shipped them declaring
4MB/8MB against derived maps of 7MB/23MB — the core.zig comptime guard
refused both presets outright). The v26.3 fix (mem_mb 8/24, map load
76%/92%) had drifted into lore; this entry re-verifies it LIVE on the
v29 engine and closes the follow-on rot nobody had noticed: the bench
rig was stale.

**The stale rig (the v26.3 lesson repeating).** `runtime/bench_big` +
`bench_huge` `.so`s and the `bench/bench_host_{big,huge}` binaries were
built before v27/v28/v29 landed — three engine versions old. verify.sh
gate 6 checks LINKAGE (NEEDED liblila_all.so), not freshness: a stale
bench rig silently benches the wrong engine forever, the exact class
of rot that hid three bogus A/Bs in v26.3. Both profiles rebuilt from
v29 source (8MB/24MB maps pass the comptime guards at 76%/92% load),
all three bench binaries re-linked, SONAME checks green on all three.

**Re-banked matrix (same rig, back-to-back, 1000-frame ticks; 600 for
the 65K pair cell).** Continuity first: the v26.5 bank held to within
noise across three engine versions — the v27 draw-list capture and the
v28/v29 unhashed planes cost ZERO on the frame path at scale:

| cell (profile) | interp | dlopen AOT | v26.5 bank |
|---|---|---|---|
| pair@32K (big) | 13.54ms / 81.0% | 7.32ms / 43.0% (139fps) | 13.51/81.0 -> 7.19/43.1 |
| move@32K (big) | 9.68ms / 57.8% | 3.26ms / 20.0% (299fps) | (new cell) |
| move@64K (huge) | 19.16ms / 114.5% | 6.60ms / 39.4% (152fps) | 18.79/112.7 -> 6.60/39.6 |
| pair@64K (huge) | 31.75ms / 190.1% (32fps) | 19.45ms / 114.8% (52fps) | (new cell — the frontier) |

**The honest headline: pair@64K is OVER 60Hz in both modes.** The new
worst-case cell (65,536 entities, 15 star scans ~ 252M pair checks/
frame) measures the P24/P25 boundary: the collide scans are ENGINE code
in both modes, so AOT only lifts the movement wall (1.63x here) — the
remaining 19.45ms is the broadphase+enter pipeline itself. That is the
next optimization frontier (scan pipeline parallelism / candidate-stream
work), now with a committed yardstick to A/B against instead of lore.

**AOT bit-identity now proven at scale, on the fresh engine.** All four
stress carts got fresh `build_game.sh --so` trios on v29 (pair/move x
2048/4096): 17/17 or 2/2 fns native per cart, 300-frame interp-vs-AOT
hash chains byte-identical, and — first time at scale — the v27
draw-list byte-identical interp == AOT across all 300 frames on every
cart. The v25 Merkle state-hash chain held its settled-state cost at
the new scale: 25.4us at 32K entities on the 8MB big image, 105.7us
at 65K on the 24MB huge image — vs 617us for the legacy full-image
wyhash on the big image — the O(touched-pages) claim scales.

**The restored generator.** Every committed stress cart says "Generated
by scripts/gen_stress_cart.py" — but the script was missing from the
tree (lost in a sandbox reset, never noticed because the carts were
committed). Restored by reverse-engineering the six carts' bytes; the
`--verify` mode proves the round-trip: all six regenerate BYTE-IDENTICAL
(fill-rate ladder 16/24/32 per frame, window 140/140/170, the pair
star T0-vs-T1..15 at radius 6). `--all <dir>` regenerates the family;
`--verify` is the drift gate for hand-edited carts.

**What did NOT change:** engine code, cart bytes, goldens, the
determinism contract. This is a measurement-integrity release: the
same engine, measured by a rig that is provably current, with the two
big/huge presets verified end-to-end (map guard -> .so build -> bench
binary -> AOT table -> 60Hz numbers) for the first time since v26.2.

## What's new in v29 — runtime textures: FORGE's atlas/palette/PGX decisions become real uploads

**The step.** Task 16's queue item, closed: "the atlas/palette/PGX
decisions FORGE already computes become uploads (the u16 uv bytes
finally carry meaning)." Three halves that meet in the middle:

**FORGE** (`lilac forge`) now builds an ATLAS after the per-texture
decisions: every sprite-bound, pixel-decodable texture (palette/R8/A8/
rgb565/rgba32/host-block/gradient — everything except PGX, whose
texture IS geometry) is decoded with the SAME reference decoder its
residual was measured with and packed into ONE RGBA32 page by the
revived deterministic skyline-shelf packer (height-desc, 1px pad,
fails loudly, ships only the used rows). Three new zero-parse-cost
forgepack sections: **ATL1** (page), **ATLS** (sprite -> rect rows),
**PGXS** (sprite -> its PGX1 geometry) — all at the reserved index
u32::MAX; the manifest gains a readable "atlas" object. Standalone
textures stay per-section (no sprite binding, no row).

**The runtime** gains the TEXTURE MAPPING PLANE (`texmap.zig` — the
v23 pointer-overlay doctrine applied to textures): `lila_texture_
install/rect/count/clear` store the sprite -> atlas-rect mapping
OUTSIDE the hashed image — never hashed, never snapshotted, never on
the wire; a fresh cart load clears it (ids are cart-local). The CPU
render path never consults it — the flat-poly raster stays the
renderer of record. **test_v29texmap** (5 tests, the 28th suite) pins
the red line: the hash chain, snapshots, the render stream AND the v27
draw-list are all install-blind; restores keep the mapping
(cartridge identity, not timeline state).

**The wgpu host** consumes it all (gate leg 4): the ATLS rects are
installed through the ENGINE ABI (proving it from the host's chair —
and the probe asserts the rect VALUES round-tripped, after a
shifted-field parse bug in my own tool slipped through an rc-only
check), the page uploads once as a GPU texture (the gate VERIFIES the
upload byte-round-trips before any sampling gets blamed — the probe
discipline that isolated the real bug in one run), ATLS sprites'
GPU-side vert-table copies get their uv bytes REWRITTEN to
page-normalized coords (the u16 uv bytes carry meaning in the GPU
feed; the cart's hashed bytes keep their CPU pattern-coord meaning —
one wire format, two documented readings), and PGX sprites' rows are
REPLACED by rect quads built from PGX1 mapped onto the poly's local
bbox — literal "texture becomes geometry".

**The fixture proof** (`gpu_probe_tex.lila` + deterministic PPM
sources + sidecar, all committed): FORGE decides palette2 for the
8x8 quad art and PGX (6 rect quads) for the 16x16 badge; the gate
probes 11 points — textured probes expect the SOURCE texel colors
(Q8 modulate + putPx algebra), PGX probes expect palette colors at
the mapped quads, the flat path is asserted untouched, and the hash
red line is re-proven from the host's chair (same cart with/without
installs -> identical chain; re-init clears the plane). 11/11, twice
per gate run.

**Honest scope notes:** the atlas is the universal floor — native
hosts may still use per-section host-block (bc7) payloads instead;
NEAREST sampling in the bootstrap (bilinear hosts grow the packer
pad); PGX quads land on the poly's local bbox (content-equal per
§9.1 when source and poly disagree, exact when they agree as in the
fixture); mixed-token sprites still take the v28 expandInstance
fallback (stream-authoritative, including their flat colors).

## What's new in v28 — the wgpu headless bootstrap: the draw-list consumed by a REAL GPU API (P25 gate 7)

**The step.** Task 16 shipped the v27 instance feed with the strongest
differential in the tree — but no GPU had ever consumed it. v28 is the
audit's next ladder rung made real: a complete wgpu host
(`hosting/examples/wgpu_host`) that dlopens `liblila_all.so`, ticks a
cartridge, and renders each frame as **one instanced draw per batch**
through headless Vulkan — **lavapipe** (Mesa's software Vulkan 1.4.305,
extracted from the distro deb without root for the sandbox; any ICD on a
real machine) — proving the feed works end-to-end: sprite vert tables
upload once, 20-byte instances upload per frame (24B-aligned GPU rows;
the 20B ABI is untouched), the vertex shader runs the EXACT Q24.8 oracle
algebra in f32 (floor semantics preserved — bit-exact at rot=0/scale=256
where all intermediates are f32 integers).

**The mixed-token honesty.** `#boss`/`#powbox`-shaped sprites (flat body
+ additive core) cannot take a batch pipeline honestly — the batch token
is first-vert-only by the lila.h contract — so those batches go through
`lila_drawlist_expand` (the stream-authoritative oracle) and draw as
pre-transformed triangles in token groups, exactly the documented
fallback. Uniform sprites (the 99% case) take the instanced path: 2.5
GPU draws on voidrunner's menu state, 14x less upload than the raw
stream (2952 vs 41,328 B/frame).

**The proofs (gate 7 of verify.sh, loud-SKIP without an ICD):**
- *Probe gate*: a new analytic fixture cart (`gpu_probe.lila`: 5
  sprites — opaque x2 same-batch, additive, triangle edge, modulated
  alpha-blend, mixed-token) with hand-derived probe points replicating
  the CPU raster's exact integer algebra (modColor/putPx, default
  knobs); coverage probes are EXACT, blend values get the documented
  floor-vs-blend-unit tolerance (+/-2). 9/9 pass. (Two of my own
  expectation-helper bugs were caught BY the gate on first run — a
  missing min(255) clamp and a half-pixel center error — the renderer
  was right, the test was wrong; fixed the test.)
- *Determinism*: voidrunner 300 frames x 2 passes (fresh engine inits),
  identical per-frame readback hashes; plus cross-process determinism
  (two separate tool invocations, cmp-identical hash files).
- *VLM-verified visual sanity*: the dumped frame shows exactly what the
  draw-list says it should (enemy formation rows on the documented solid
  background — the starfield/checker/postprocess are CPU-raster service
  layers, NOT draw-list content).

**What this is NOT claiming:** pixel identity with the CPU raster (the
raster stays the renderer of record; the GPU feed follows §9.1
content-equality), within-batch instance ordering (an instanced draw
makes no such guarantee; the stream keeps it for hosts that need it),
and the pattern (noise) token bits render flat on the GPU path (the
CPU's noise dithering stays the raster's own cosmetic).

**Artifacts:** `hosting/examples/wgpu_host/` (Cargo.toml, main.rs ~1250
lines, gpu_probe.lila fixture, verify_gpu.sh); verify.sh leg 7; wgpu 30
with the Vulkan-only feature set; the tool prints its adapter so every
gate log records what it proved on (llvmpipe in the sandbox).


This is the modified v23 source tree with the full tiered-compilation
roadmap shipped. All 8 steps are complete. 233 tests pass. Byte-identical
output verified for micro/demo17/showcase against the original v23
cartridges (SHA-256).

## What's new in v27 — the draw-list: the P25 GPU instance feed (upload 18.6x down on the anchor cart, content-proven)

**The step.** Audit §9.2's first structural piece of Phase 25: "the
14-byte stream stays as the compatibility floor; a draw-list layer is
added on top — token-batched instanced quads with transform uniforms and
texture handles." Every `drawSprite` call now captures ONE 20-byte
instance record alongside its vert emission:

    { bx, by: Q24.8 screen-space quad origin (camera + shake BAKED IN at
      capture), scale: Q24.8 bit-exact with the draw's own argument,
      rgba: modulate, sprite: u16, rot: i16 low bits }

A GPU host (wgpu/GL/WebGL2) uploads 20 bytes per draw plus the cart's
static sprite vert tables (once, via the sprite manifest) and expands
quads in the vertex shader — instead of re-uploading nv*14 transformed
bytes per frame. Instances arrive pre-grouped by sprite into
first-appearance batches (the hostopt counting-sort pattern), so a
voidrunner frame's 126.8 sprite draws cost 2.5 instanced draws and
2,537 B of upload instead of 47,286 B of stream (**18.6x**; the ratio
is per-sprite geometry: 2.8x at 4-vert quads, 89.6x at 128-vert
sprites). Sim-only stress carts draw no sprites — the feed is inert
there and the stream stays authoritative, exactly as before.

**Why the record is honest.** The camera + shake bake happens at CAPTURE
time, per draw — because a game can call `camera()` between draws inside
one frame, and the stream handles that per-draw, so the list must too.
The bake algebra is exact for all signs (`floor((v - 256c)/256) ==
floor(v/256) - c`), and even when the bake wraps i32 at absurd camera
extremes, the wrap residue is congruent mod 2^24 after the shift —
which cannot touch the low 16 bits the packed stream keeps. The proof is
the strongest differential in the tree: `drawlist.expandInstance` is an
INDEPENDENT re-implementation of drawSprite's transform, and
test_v27drawlist (suite 27) proves every instance expands to its stream
slice BYTE-FOR-BYTE across a 240-draw transform matrix (rotations,
sub-unit/negative scales, extreme coords, per-channel modulates, 6-vert
sprites), mid-frame camera changes, shake, interleaved text/starfield
verts, both budget edges, and the real voidrunner cart. Interpreter and
AOT produce the identical list (same engine drawSprite — proven by
aot_so_test leg 5b: 300 frames byte-identical through the C ABI).

**The failure contract.** A draw that would overflow the vert budget is
NOT captured (the list never claims a draw the oracle dropped — and
`dropped_frame` stays 0 because the stream is equally missing it); a
capture beyond the instance budget drops and sets
`lila_drawlist_dropped_frame() != 0` — the host MUST fall back to the
raw stream for that frame (mirrors the lila_stream_batches contract).
`Snapshot.restore`/`parseAndRestore` invalidate the capture (a
partially-built frame's draws belong to a dead timeline). The list
lives OUTSIDE the hashed image — never hashed, never snapshotted,
never rolled back; the suite pins the hash chain INERT to list reads,
and reading it cannot fork the timeline.

**New ABI** (lila.h, full contract there): `lila_drawlist_count /
instances / batch_count / batches / sorted_ptr / dropped_frame /
dropped_total / expand` (the last is the oracle expansion — hosts
verify their GPU quad math against it). New profile knob
`MAX_INSTANCES` (default 4096 / big 8192 / huge 16384) sizes the capture
buffers only. bench_host gained the `[drawlist]` section (per-frame
draws, instanced-draw count, upload A/B, drops); verify.sh runs 27
suites; c_host verify leg 5 proves interp-vs-AOT list identity.

All 6 gates green (compiler 73 tests, 27 suites, AOT bit-identity 16/16
x 600f, 73-file golden seal zero drift, SDK incl. the new leg,
bench-linkage) + all 4 pre-v26 golden movies replay 600/600
bit-identical on the v27 engine (both profiles).

## What's new in v26.5 — AOT for the .so host mode (the dlopen fast path: pair@32K 81% -> 43%, move@64K 113% -> 40% of 60Hz)

**The gap.** Whole-game AOT (v23.10) proved compiled Tier-0 fns are the
native shipping model (1.64-2.41x) — but only for the STATIC binary.
Dlopen hosts (Unity P/Invoke, Unreal modules, any embedding through
liblila_c) were stuck on the PIC-taxed interpreter: pair@32K at 81% of
60Hz and move@64K OVER budget at 113%. The bridge's install API existed
(aot_all.zig even compiled engine+bridge into one .so) but no host could
SAFELY reach it: no per-cart table artifact, no pairing guard in the C
API, and an unguarded table survives an image hot-swap — fn indices are
image-RELATIVE, so that's silent corruption.

**The guarded bridge.** `engine.init/hotSwap` now stamp the loaded image's
FNV-1a (one copy — core.zig; the runner-local mirror deleted) into
`c.cart_hash`, exposed as `lila_cart_hash()`. The new
`lila_aot_install_for_cart(table, len, cart_hash)` validates the pairing
before arming the VM hook (rc>0 = N native fns; -1 count mismatch, -2
cart-hash mismatch, -3 no image — a refusal installs NOTHING), stamps it,
and `lila_hot_swap` onto a different image AUTO-UNINSTALLS (same-image
reloads keep the table — byte-hash equality is exactly "the table is
still valid"). `lila_aot_installed()` lets hosts observe all of it. The
runner's `--aot` path now routes through the guarded install too.

**The artifacts.** `build_game.sh --so <game.lila> [--profile big]` emits
the .so trio: `liblila_all.so` (engine + bridge in ONE shared object,
SONAME pinned by `--name lila_all` — run_diff's proven recipe),
`libgame_aot.so` (the cart's compiled table: DT_NEEDED liblila_all.so +
RUNPATH $ORIGIN — the pair lives side by side, the fourth entry in the
SONAME trap family, documented in lila.h), and the cartridge. The build
runs the driver proof (`aot_so_test.c`) before shipping: dlopen both,
guarded install, wrong-hash AND wrong-len refusal probes, interp-vs-AOT
hash chains byte-identical, hot-swap auto-uninstall observed. The same
driver joined c_host/verify.sh as SDK proof leg 5 — .so-AOT is a gated
invariant now, not a demo.

**The bench rig.** bench_host links liblila_all.so (was liblila_c.so) and
grew `--aot <libgame_aot.so>`: dlopen the table, install through the
guard, measure. Interp numbers unchanged (same engine code, one symbol
surface bigger — pair@32K interp re-banked 13.5ms/81.0% vs the 13.47ms/
80.6% Task-13 bank, continuity confirmed); verify.sh gate #6 now demands
NEEDED liblila_all.so on all three binaries.

**The honest bank (same binaries, back-to-back, 2000 frames):**
pair2048 @ 32K (bench_big): interp 13.51ms med (81.0%) -> dlopen-AOT
7.19ms (43.1%, ceiling 139fps, 1.88x). move4096 @ 64K (bench_huge):
interp 18.79ms (112.7% — OVER) -> dlopen-AOT 6.60ms (39.6%, ceiling
152fps, 2.85x). Rollback storms: 0 resim hashes diverged in all four
runs — the chain holds under native-code resimulation. The remaining gap
to static runner-AOT (~29%/~25%) is the PIC tax on the engine's own hot
paths, structural to .so mode. Every host mode is now under 60Hz on the
P24 stress gates.

## What's new in v25 — the incremental Merkle chain hash (state_hash: 94.8us -> 10.8us per frame)

**The problem.** The per-frame state hash — the chain behind movies, GGPO
rollback verification, dream self-checks, and run_diff bit-identity — was
one full Wyhash pass over the 2MB image every frame. Measured on the same
process, same cart: 94.79us/frame, ~48% of the whole frame contract, and
it scales linearly with MEM_MB (big/huge profiles pay 4x/12x). But only
~0.4-2.3% of pages actually change per frame (dirty-page probe:
voidrunner 174/8192, demo17 159, demo19 132, bench19 29, diff_spat 42,
asset_showcase 188).

**The fix.** Write-side dirty-page tracking + a two-level Merkle:

* Every store into `c.mem` marks its 256B page dirty. The write surface is
  fully enumerated: the `wr8/16/32` helpers (vm, engine, audio, render,
  tables, entity, pool, bridge, hostopt), `entity.zig`'s `depositBits` (the
  hot bit-packed field store path — an 8B raw window write), the AOT
  bridge's new `lila_ent_row_ptr_wr`/`lila_global_row_ptr_wr` (compiled
  vec4 stores through raw pointers are invisible to helpers; both AOT
  emitters now call the `_wr` forms for ST, plain forms for LD), and
  invalidate-all on every restore/load memcpy path (snapshot restore,
  LSA1/delta load, dream boot restores, loader installs). Marking is one
  byte store, no RMW, no branch on the common single-page path —
  concurrent FORGE workers can never lose a mark.
* `timetravel.stateHash` now rehashes ONLY dirty pages into a per-page
  Wyhash array, folds 32 page hashes per L1 node, and chains the L1
  roots in order (position sensitivity from the in-order chain, exactly a
  Merkle tree). When >3/4 of pages are dirty (restore-then-hash,
  everything-moves stress carts) it falls back to ONE streaming pass —
  the v24 cost, never worse.

**Measured (same process, voidrunner, default profile):** post-tick
settle+chain 10.83us (8.8x), settled-state re-chain 7.34us (12.9x), full
frame contract 118.69us (hash now 9.1% of it, was ~48%).

**The chain definition MOVED — and every consumer is versioned for it.**
A stream hash cannot be updated in place for scattered stores, so the
values differ from v1-v24 by design. The G0.3 doctrine applies to hash
definitions the same as to layouts: files record the definition they were
hashed with, engines verify against the definition that wrote them:

* LIR movies: version 3 = Merkle chain (current recordings); LIR1 legacy
  files and LIR2 (v<=2) replay and verify against
  `timetravel.stateHashLegacy` — the exact old full-image Wyhash, kept
  forever. The runner and c_host branch on the movie's version word.
  Proven live: b19_movie.lir + d19_movie.lir (legacy, 600/600 MATCH),
  fresh v3 recordings (600/600 MATCH).
* LIZ1 rANS movies: version 2 = Merkle final_hash (layout unchanged);
  v1 reads forever and verifies via the legacy chain.
* C ABI: new export `lila_state_hash_legacy(frame)` (lila.h, lila_c.zig)
  so embedded hosts can verify old movies exactly like the runner.
* wasm's `lila_state_hash` oracle now returns the Merkle chain over the
  current state (the editor's A/B session comparisons are same-definition
  on both sides; definition moves never affect them).

**The missed-write hazard is the only failure mode, and it is fenced.**
A stale page hash makes the chain WRONG (not slower). Defenses:

* `test_merkle` (24th suite): cold == incremental at EVERY frame boundary
  on two carts (the streaming fallback vs the incremental path over
  byte-identical images), a canary proving the differential has teeth (a
  raw bypass store MUST make them disagree), page-boundary straddles,
  single-byte sensitivity on both chain definitions, the AOT `_wr`
  surface (live store marks; stale scratch never does), snapshot
  restore round-trips, and settle bookkeeping.
* run_diff is the corpus-scale proof: the interpreter's chain and the
  AOT-compiled chain must be bit-identical on EVERY frame of all 16 carts
  (600 frames, C + LLVM) — a missed mark on either side diverges the two.
  Gate: PASS 16 / FAIL 0.
* The seal held: 73 files, zero drift (bytecode emission untouched — the
  emitter changes are AOT-source only).

**Maintenance found along the way (pre-existing, now fixed):**

* `cargo test` had silently stopped COMPILING — Tasks 6/8 added
  ast::GameDecl.spatial and checker::Ctx.assets; the three `minimal_ctx`
  test helpers never caught up, and verify.sh only ran `cargo build`.
  Fixed the initializers AND added `cargo test` to verify.sh step 1 (a
  suite that exists but isn't gated is a suite that will rot).
* demo20.lir1 / micro.lir1 / their .lir1z companions were stale pairings —
  recorded against older cart bytes, they diverged at clean HEAD before
  any v25 change (bisected on a HEAD worktree to prove it). Re-recorded
  from current sources at the same frame counts (420/106) and re-encoded
  the z companions with the new `runtime/src/lir_to_liz.zig` maintenance
  tool. b19/d19 were NOT stale and were left byte-identical.
* c_host's movie parser hardcoded "speaks v2" — caught by the SDK gate
  the moment the runner started recording v3; now accepts v1..v3 and picks
  the chain definition by version, exactly like the runner.

**Gates: ALL GREEN** — cargo build + 73 compiler unit tests, 24 engine
suites, AOT bit-identity 16/16 (600f, C + LLVM), 73-file seal zero drift,
c_host SDK proof (v3 replay + legacy path + rollback + overlays).

## What's new in v26.3 + v26.4 — the honest re-measurement round (sqrt, exact-cell broadphase, and the bench harness rot that hid the truth)

**The infra rot first (it poisoned the whole session's A/Bs).** The committed
bench_host binaries had NO `NEEDED liblila_c.so` entry — they were statically
linked at the Task-12 "bench harness refresh" and silently ignored every .so
rebuild since. Three back-to-back "A/B" benches that differed by <1% while the
runner showed the changes working were all measuring the same stale v26.2
engine. Rebuilt all three bench binaries dynamically, added
`readelf -d | grep liblila_c.so` as verify.sh gate #6, and documented the trap
(bench_host.c header) next to its sibling, the v25 SONAME trap. Separately
documented the **PIC tax**: the -fPIC .so (the dlopen/Unity path) pays
~40-60% over the non-PIC runner on the interp sim — the two host modes are
now banked separately, never mixed.

**v26.3 — bit-identical isqrt + sqrt-free touch test.** `isqrt64` (the
digit-by-digit loop behind `dist()`/OP_DIST) gained the native f64-sqrt path:
one IEEE correctly-rounded sqrt + the classical +/-1 fixup = the EXACT
integer floor on the full u64 range — a mathematical identity, immune to
FTZ/DAZ, with the pure-integer reference kept as the differential oracle
(test_v7: exhaustive < 2^18, perfect-square boundary lattice r^2-1/r^2/r^2+1,
100K high-bit LCG samples, all extremes incl. u64max). The collide scan's
touch test is now algebraic: `isqrt(d2) < r <=> d2 < r*r` (total on u64), with
distF's i32-bitcast corner (d2 >= 2^62 -> negative distance -> touches,
reachable via same-clamped-cell entities 2^31 apart) preserved explicitly and
pinned by test_spatial. Honest wall on the 32K pair cart: only ~-2% (the
residual scan cost is merge/loads, NOT sqrt — measurement corrected the
plan), but every OP_DIST call site pays ~10x less for sqrt and the proof
machinery gained a pure-integer-vs-FP differential of the strongest kind.

**v26.4 — exact-cell broadphase grid.** The scan's cell was the next power
of two >= radius: a 6px collide radius paid an 8px cell and a 24px window
for an 18px need. Cell is now the radius EXACTLY (@divFloor — same floor
semantics as the old shift), coarsened by doubling only when the grid exceeds
MAX_CELLS. Probe anatomy at 32K pair (rdtsc-based, the syscall-timer probe
v1 poisoned itself and was thrown away): candidates/A 4.45 -> 2.52 (-43%),
cand-loop 2.99 -> 1.81 ms/frame, scan total -1.24 ms/frame (-20%) — while
touches (15,201,656) and enter firings (1,869,500) are EXACTLY identical
over 600 frames x 15 scans, and all four pre-v26 golden movies (both
profiles) replay 600/600 bit-identical. Grid geometry is a documented
divergence class: observable only when a mid-scan enter handler mutates
partner positions (the not-yet-tested candidate stream narrows); true pairs,
counts, and the first-touching partner are unaffected.

**The honest gate re-bank (dynamic ReleaseSafe .so, same binary, same rig):**

* pair @ 32,768 (big): 18.18 ms (108.8% of 60Hz — OVER) -> **13.47 ms
  (80.6%, ceiling 75 fps)** — the -26% headline; the old "90.5%" bank came
  from the stale static binary
* movement @ 32,768: 9.62 ms (57.5%); movement @ 65,536 (huge): 19.0 ms
  (113.5% in the PIC-taxed .so mode) — unchanged by v26.3/v26.4 (verified
  against the v26.2 .so: identical within noise), the gate's remaining cost
  is interpreted movement, not scans
* **whole-game AOT (the native shipping model, build_game.sh --profile):**
  pair @ 32K interp 10.3 ms -> AOT **4.9 ms sim (~29% of 60Hz)**; movement @
  65K interp 13.0 ms -> AOT **4.1 ms (~25%)** — 1.64x/2.41x, with the
  embedded interp-vs-AOT movie differential byte-identical on both carts
* build_game.sh grew `--profile` (the stress carts cannot even LOAD on the
  default profile); the profile generators moved verbatim to
  scripts/engine_profiles.sh as the single source of truth shared with
  build_engine.sh, which also gained `--so <dir> [--so-mode]` so bench .so
  builds ride the same config lifecycle that kills the soname/stale traps.

**Gates: ALL GREEN** — cargo + 73 unit tests, 26 suites (test_v7 +4x isqrt
differential scale, test_spatial +2 boundary/corner tests, grid math
re-pinned to the exact division), AOT bit-identity 16/16, 73-file seal zero
drift, c_host SDK proof, bench-linkage gate, and all four pre-change golden
movies 600/600 on both profiles.

## What's new in v23.14 — VOIDRUNNER (Stage 3: a real game, and the features it flushed out)

**The game.** `demo/voidrunner.lila` — a complete arcade shooter in one
855-line cart: title screen (two-color sine-wave logo, drone parade),
four enemy archetypes (marchers, swoopers, homing divers, tanks) with a
wave director, a three-phase boss every fifth wave, combo-multiplier
scoring, S/R/1UP powerup drops, particle explosions and debris, screen
shake + hit flash, a three-track chiptune (title/gameplay/boss) with
wave-driven section switching, ten sfx, SRAM high-score table with
3-letter initials entry (a 26-glyph font from text atoms), and full
2D flight on five keys. It exercises the engine's breadth on purpose:
pools (bolts/orbs/stars/popups), entities + collide-synthesis (five
`collide ... enter` pairs), particles (three synthesized emitters),
scenes, the music tracker, the sfx synth, `shake`, `rand`, SRAM,
vec4-free fixed math — 3,535 instructions, ~16.7% of the per-frame
budget. Ships as the editor's 4th sample (mirrored by
scripts/sync_game_sample.py; editor_flow_test fails on drift).

**Features the game needed — built, not worked around:**

1. **The `emit(#name, x, y)` particle trigger was UNPARSEABLE** — the
   v20 signals branch (`emit #death;`) sat earlier in the statement
   parser and ate the keyword unconditionally, so the documented v10
   particle syntax died with "expected #atom, found LParen". The two
   forms now disambiguate on the token after `emit`. (A 4-version-old
   statement-form regression, found by the game's first compile.)
2. **Presentation helpers** (the real feature): helpers proven — by a
   two-set call-graph reachability proof (draw_reach from draw fns,
   NOT sim_reach from update/init/scene/table, plus the v17 draw_safe
   fixpoint) — to be called only from draw fns may now CONTAIN draw
   statements. Shared HUDs, glyph fonts and overlays are legal without
   widening what update() may do; a helper called from BOTH draw and
   update stays a compile error (verts emitted mid-update are
   stream-reset away — the exact silent-draw-loss footgun). En route,
   `draw`/`draw_text`/`draw_num` were NEVER gated (only draw_numz/
   draw3d were) — they now carry the same draw-pass gate, so the
   footgun is loud in every form. 4 new Rust tests pin positive,
   dual-caller, draw-in-update, and sim-stmt-in-presentation cases.
3. **Five-key input in the browser**: the editor's host mapping is now
   key-atom aware — `key { #left, #right, #up, #down, #fire }` maps by
   NAME to arrows/WASD/space via the debug report (fallback: the
   classic 4-bit map), and the on-screen chips show the declared names.
   VOIDRUNNER flies full-2D with #down on bit 3 and #fire on bit 4.
4. **MAX_TEXTS 32 -> 64** (all profiles): a 26-letter font plus HUD
   labels needs 40+ atoms. The texts plane sits far below the
   ADDR_STREAM floor, so the memory map is byte-identical — only the
   loader bound widened (test_map re-pinned).
5. **`lila_state_hash()` wasm export**: FNV-1a 64 over the flat image —
   the determinism oracle for headless hosts (the first byte-loop
   formulation trapped: ReleaseSmall vectorized it into an over-reading
   SIMD loop; the rd32-chunk form is the safe shape).

**The game's own gates.** It joined the AOT differential corpus
(14/14 carts × C+LLVM @ 600 frames, bit-identical); the whole-game
build's 4/4 differentials pass (native binary + cart from one command,
AOT 1.20× wall — draw-bound honestly); editor_flow_test gained a
scripted end-to-end session (title → play → waves clear → death →
initials entry → hall of fame → title, SRAM hiscore round-trip, and a
two-instance bit-identical replay hash) — 13/13. Browser-verified with
the key-aware mapping: logo/title/HUD/combat all render (VLM-checked),
zero page errors.

**Full regression after the compiler changes**: 243 Rust tests, all
Zig suites, golden movies 600/600 ×2, golden cartridges 5/5
byte-identical (the emit fix + gates changed zero existing-cart
bytes), diff corpus 14/14, wasm suites (compiler equivalence 17/17
incl. debug-json, ABI 92, snapshot 19, pool-stress 174, v4u 62),
editor flow 13/13.

## What's new in v23.13 — the editor polish round (Stage 2, part 2)

The v23.12 editor proved the loop (compile-in-browser → hot-swap →
play). v23.13 makes it a tool you would actually develop a game in.

**The debug report (compiler).** `compile_to_libyte` now reflects the
FINAL post-SoA Ctx — the same field offsets the .libyte schema writes —
into a `DebugInfo` on the BuildReport: globals (name/vt/bits/off_bits/
signed/cold), entities (row_bytes, cold_bytes, fields), pools (cap,
fields), sprites (the baked triangle soup with rgba+tok), texts, keys,
fns (kind/params/ret). It rides the report, never the cartridge: golden
cart rebuilds stay byte-identical (5/5 re-proven). The web build report
JSON carries it as `debug`, and the new `lilac debug-json <cart.lila>`
CLI verb is the native oracle — `wasm_compiler_test.mjs` now proves the
wasm and native debug JSONs are IDENTICAL on three carts (demo19,
diff_vec4, diff_pool).

**Memory-map exports (engine).** `lila.wasm` gains seven trivial
exports — `lila_addr_globals/meta/dense/cold`, `lila_meta_stride`,
`lila_dense_stride`, `lila_cold_stride` — so the editor decodes the
bit-packed globals block and the dense/cold entity planes from the
live image without a third copy of the layout math. Pinned by
`wasm_abi_test.mjs` (meta_stride == gens+bitmap, cold directly after
dense, 64B alignment).

**The editor surface** (`web/editor.html`, still one file, zero deps):
- Syntax highlighting: a transparent textarea over a synchronized
  `<pre>` overlay; comments, strings, #atoms, keywords, types,
  builtins, numbers; hex color literals render their actual color as a
  swatch underline. Char-accurate tokenizer so find-matches can wrap
  inside any token.
- Autocomplete: Ctrl+Space (plus auto-open after `#`) — the full
  builtin reference with signatures, plus the game's OWN symbols
  (entities, pools, globals, #atoms, fns) from the live debug report.
- F1 reference: searchable overlay of the curated language/builtin
  table (91 entries, verified against checker/expr.rs signatures).
- Inspector (tabs under the game): **watch** — engine registers (frame/
  input/scene/shake/cam) + every global, bit-unpacked and formatted
  (Q24.8 fixed, ang as raw+degrees, f32/f64 via IEEE reconstruct,
  vec4fixed as 4 lanes); **entities** — per-type live rows scanned from
  the existence bitmap, fields decoded from the packed rows; **pools**
  — the v23.7 introspection ABI with names from the report; **sprites**
  — rendered thumbnails of every sprite (click copies `#name`).
- Find bar (Ctrl+F, F3, Shift+F3) with match highlighting in the
  overlay; clickable console errors jump to the offending line.
- Timescale (0.25×–4× and an 8 ms-budget "max" turbo), a frame-cost
  sparkline, on-screen key chips, PNG screenshot, open/save .lila,
  .libyte download, and share links (source in the URL hash — reload
  restores the exact cart; verified round-trip).
- Fixed en route: the gutter renderer crashed every rAF on a truthy
  `cur = -1` (silent — async), and findGo's wrap math could skip match
  0. Both caught by the browser error listener during the E2E stress.

**Verification.** 239 Rust tests, all Zig suites, diff corpus 13/13 ×
both AOT backends @ 600 frames, golden movies 600/600 ×2, golden
cartridges 5/5 byte-identical, whole-game build 4/4 differentials, wasm
suites (ABI 92, snapshot 19, pool-stress 174, v4u 62), compiler
equivalence 17/17 (incl. debug-json), editor flow 6/6, and a scripted
browser E2E (sample switches ×3, all four inspector tabs, snapshots,
screenshot, find, share) ending with ZERO page errors.

## What's new in v23.12 — the browser editor (Stage 2: zero-install game dev)

One page, two wasm modules, no server, no install: `web/editor.html` is a
complete LILA IDE that compiles AND runs carts entirely in the browser.

**The compiler in the browser.** The Rust pipeline moved from `main.rs`
into a proper lib (`src/lib.rs` — the CLI is now a thin skin; 239 tests
unchanged), and the lib builds as a wasm32-unknown-unknown cdylib
(`web/lilac.wasm`, 1.35 MB) exposing a tiny C-shaped ABI:
`lilac_web_src_ptr/cap` (1 MiB staging), `lilac_web_compile` (0 ok /
-1 UTF-8 / -2 compile error), `lilac_web_cart_ptr/len`,
`lilac_web_err_ptr/len` (rendered errors — `diag::render` adds the
offending line + caret), `lilac_web_report` (JSON build stats).
**Equivalence is proven, not assumed**: `scripts/wasm_compiler_test.mjs`
compiles 15 corpus carts in the wasm module and byte-compares against
the native CLI — 15/15 identical (mesh_demo skipped: external assets,
no fs in the browser by design; single-file carts are the editor's
lane, the desktop CLI remains the asset pipeline).

**The editor** (`web/editor.html`, single file, zero dependencies):
source pane with line gutter + error-line highlighting, sample carts
(hello pulse / bouncer / starfield-vec4-pools — the last exercises the
pool+vec4 surface), auto-build 0.6 s after you stop typing,
Ctrl+Enter to force, pause/step/reset, F5/F9 full-state snapshots
(2 MB LSA1 images via `lila_snapshot_save/load` + `memory.grow`),
SRAM battery in localStorage, the Canvas2D vert-stream renderer +
audio ring from `web/index.html`, and a live HUD (frame/fps/ents/
verts/dropped/denied). Compile times: ~1-18 ms per cart in-browser.

**The live-edit loop needed an engine fix (two bugs in `hotSwap`).**
`lila_hot_swap` is the editor's core primitive — swap the cart under
the running engine, keep playing. Testing it surfaced:

  1. **The schema signature was entity-only.** `computeSchemaSig`
     hashed entities + the typed-field registry but NOT pools or
     arrays — so hello_pulse -> starfield (a completely different
     game with a 300-row pool) reported "state preserved" and drew
     stale planes. The sig now hashes the full mutable layout:
     pool schema (count/caps/field widths) + array schema
     (caps/widths/entity bindings). Note: this intentionally changes
     the sig stored in LSA1 snapshots — old snapshot files are
     rejected (same as a format bump); fresh ones verify.
  2. **Pools and arrays were never backed up.** The swap backed up
     the entity region + page-0, but the loader rewrites the whole
     data tail on every load (the pool plane is outright memset) —
     so even a SAME-schema swap emptied every pool and reset every
     array while claiming preservation. The fix backs up the one
     contiguous data tail `[ADDR_GARR, MEM_SIZE)` (global arrays +
     entity arrays + every pool plane) and restores it on a
     same-sig swap. Live-editing the starfield now keeps all 300
     stars falling across rebuilds (proved in
     `scripts/editor_flow_test.mjs`: pool 300 -> 300 rows).

**Verification (all green, full battery after the engine change):**
239 Rust tests, 18 Zig suites, differential corpus 13/13 carts x
C+LLVM at 600 frames, golden movies 600/600 x2, whole-game builds
3/3 with built-in differentials, wasm 4 suites (339 assertions),
--aot --rewind 60/60 + timeline fork, wasm compiler equivalence
15/15 byte-identical, editor flow 6/6 (samples run 120 frames each,
same-schema hot-swap preserves pools, cross-schema cold-resets,
snapshot round-trip), plus a headed-browser session verifying the
live-edit loop end to end (edit -> 0.6-2 ms rebuild -> hot-swap ->
stars keep falling, frame counter continuous).

## What's new in v23.11 — the f64/vec4/draw families go vreg (and the SEL_W sp leak that crashed long runs)

The v23.10 vreg pass kept the operand stack in C locals for hot ops, but
the f64, f32, vec4, and draw families still spilled: bracket a PROVEN
memory snippet with `spill_top(pops)`, run it, re-push. Rewriting those
families to native vreg arms found three real bugs hiding in and around
the spill path — one of them a shipped-segfault class.

**Bug 1 — SEL_W leaked one stack cell per execution (SEGFAULT class).**
The straight-line snippet for the multi-cell select wrote its winner into
the THEN slots and netted `sp -= N` — one cell short of the VM's
`-(N+1)` (the handler pops cond + then + else and pushes N). The stale
cond cell stayed live under the result, so every execution leaked +1 of
sp, permanently. Nothing at 180/400 frames noticed; the whole-game AOT
build of diff_vec4 segfaulted at ~500 frames (past the 512-slot ceiling,
no guard in the straight-line emitter — out-of-bounds writes). The fix
collapses the window onto the cond slot (`sp -= N+1`, results at the
window bottom, lane order bit-exact). The corpus differential's default
run length is now 600 frames — leaks are a bug class only long runs
expose, and the corpus is the gate that must hold them.

**Bugs 2+3 — the spill fallback could read STALE memory.** The fallback
materialized only the TOP `pops` cells before running a snippet, but two
snippet shapes read BELOW that window: VEC4F_ADD/SUB load a full 8-cell
window (`st->stack+st->sp-8`) — the a-vector lanes were unwritten memory
whenever they lived in C locals; and the f32 conversions (I2F32/F322I/
FIX2F32/F322FIX) poke the top in place (`st->stack[st->sp-1] = f(...)`)
while the value sat in a C local. Both were LATENT (no corpus cart hit
the combination — the vec4-heavy fns were blocked from vreg by SEL_W
itself), and both are now impossible by construction:

  * `snippet_effect` gained a PEEK GUARD: a snippet that pokes the top or
    reads below the popped window is unmodelable — the whole fn falls
    back to the straight-line memory-stack emitter (always correct). A
    text-derived effect can no longer lie about a snippet's footprint.
  * The true effects moved into the explicit `vreg_effect` table:
    VEC4F_ADD/SUB (8,4), the f32 conversions (1,1).

**The families, vreg form.** Every op now either calls a PURE bridge
helper (explicit args, no `st`) or does inline lane math in C locals —
zero `st->stack` traffic between basic-block boundaries:

  * f64 (17 ops): pop (lo,hi) pairs, pack, `lila_f64_*`, push the halves
  * f32 (16 ops): casts + `lila_f32_*` calls, conversions included
  * vec4 (7 arith + 8 LD/ST forms): lane math in locals; LD/ST via
    LILA_LD128/ST128 into local arrays; wide (f64) fields via u64 temps
  * arrays (8): GARR/EARR element access, f64 pair forms included
  * pools (8): PL_LD/ST/LEN/REM + the vec4/64 whole-value forms
  * draw (5): DRAW/TEXT/NUM/NUMZ/CAMERA — temps straight into the calls
  * SEL + SEL_W: C ternaries, one per lane

**Two qualification blockers lifted.** SEL_W (every vec4/f64 ternary) and
the for-loop family (BGN/ADV/PL/MASK — fns that iterate entities or
pools) were unmodelable, so the vec4-heavy update/draw fns never even
reached the vreg path — diff_vec4 ran 2 vreg + 2 straight-line before,
4/4 vreg now, with zero memory-stack writes. `LILA_CBACK_DEBUG=1` makes
the scan print exactly WHY a fn bailed (new permanent diagnostic).

**Benchmarks (in-session, scheduled-fn time = game logic, min of 3-5):**

| cart | interpreter | AOT | speedup |
|---|---|---|---|
| demo19 | 2.65 ms | 1.43 ms | 1.85x |
| demo17 | 18.25 ms | 4.36 ms | 4.19x |
| bench19 | 38.01 ms | 6.19 ms | 6.14x |
| bench_f32 | 649.2 ms | 167.9 ms | 3.87x |
| bench_f64 | 831.6 ms | 80.4 ms | 10.34x |
| table_f64 | 0.76 ms | 0.48 ms | 1.58x |
| diff_vec4 | 1.63 ms | 0.74 ms | 2.20x |

diff_vec4's fns could not use vreg AT ALL in v23.10 (and its whole-game
build segfaulted at ~500 frames). Honest caveats: wall-clock ratios are
lower (render/audio dominate — diff_vec4 walls at 1.02x while its logic
runs 2.2x), table_f64's hot calls were long ago replaced by baked tables
(honest floor), and cross-session absolute times are machine-noise —
only in-session A/B pairs mean anything. The f64 stack (two helper calls
per op, no cross-TU inlining without LTO) remains the next ceiling.

**Verification (all green):** 239 Rust tests, 18 Zig suites, differential
corpus 13/13 carts x C+LLVM backends at 600 frames (the SEL_W crash was
reproduced at 500 before the fix, clean after), golden movies 600/600 x2,
golden cartridges 5/5 byte-identical, whole-game builds 5/5 with their
built-in 4/4 differentials, wasm 4 suites (339 assertions), --aot under
--rewind (60/60 hash match), foreign-cart refusal, hot-swap uninstall
guard.

## What's new in v23.10 — whole-game AOT: one cart, one native binary (and the stack-to-registers pass that finally makes compiled fns faster than interpreted ones)

Three pieces that turn the AOT tier from a proof-of-concept differential
into a shipping workflow, with an honest 0.94x detour on the way.

**Piece 1 — the whole-game build (`scripts/build_game.sh`).**
`lilac aot` emitted C since v23.5, but only the diff harness ever linked
it. Now one command turns a cart into a single native game binary:

    scripts/build_game.sh demo/demo19.lila --bench

The pipeline: `lilac aot` (Tier-0 fns -> lila_aot.c + game.libyte from
ONE compile) -> `cc -O2` -> `zig build-exe runner.zig lila_aot.o`. The
compiled fn table is STATICALLY LINKED into the runner — the runner's
`--aot` flag installs it after the cart loads. The build refuses to ship
unless its own differential passes: the binary records a movie with and
without `--aot` and the two (input log + per-frame state-hash chain) must
be byte-identical, the interpreter-recorded movie must replay on the AOT
build, and a foreign cart must be REFUSED (below). `--backend llvm` swaps
in `zig cc` over the .ll. Every demo cart above went through that gate.

**Piece 2 — ABI v3: the cart-fingerprinted fn table.** A compiled table
is only valid for the exact image it was emitted from — fn indices, pool
layout and typed-field ids are all image-relative. Both backends now emit
accessor functions (`lila_aot_table_ptr/_len`, `lila_aot_cart_hash` =
FNV-1a 64 of the packed cart, `lila_aot_init`), and the runner weak-links
them: FUNCTIONS, not data symbols — a weak-undefined function reliably
reads as address 0 across linkers (a data symbol may land at a non-null
.bss address; the link probe measured it), so the same runner source
builds with or without an AOT object linked in. `--aot` with no object =
a clean error with the build recipe; `--aot` with the wrong cart = a hard
refusal on the hash. `--patch`/`--watch` hot-swaps uninstall the table
first (the patched image is not the compiled image) and say so.

**Piece 3 — the stack-to-registers pass (the "vreg" emitter), plus one
debug print.** The first whole-game benchmark came back 0.90x — compiled
code SLOWER than the interpreter. Two causes. First, a v23.5-era
`std.debug.print` sat inside the bridge's `lila_ent_set_field`: every
AOT entity-field store paid a formatted stderr write. The differential
never saw it (stderr is not in the state hash); the benchmark found it in
minutes. Second, the v23.2 C emitter transliterated the stack machine —
every push/pop was `st->stack[st->sp++]`, and since an i32 store may
alias `st->sp` under C's effective-type rules, gcc reloaded sp after
every store: the operand stack round-tripped memory even inside a basic
block. The fix is a real compiler pass: a compile-time depth simulation
(`vreg_scan`) proves per-instruction stack depth and join consistency,
then hot ops (locals/pool/const loads, stores, arithmetic, compares,
branches, calls) pop/push C locals — `int32_t t3 = (uint32_t)t1 +
(uint32_t)t2` — with explicit spills only where a bridge helper consumes
the memory stack, at basic-block boundaries, and at fn exits. Snippet-op
stack effects are DERIVED FROM THE SNIPPET TEXT (counting the sp
mutations), so the depth model cannot drift from the emitted code. The
prologue re-runs the whole fn through a new `lila_run_interpreted` bridge
export when live sp is within max_depth of the 512-slot ceiling — the
interpreter's per-push guard is the soft-land the fast path omits. A fn
falls back to the old emitter whenever the scan cannot PROVE the model
(SEL_W's runtime-width pop, disagreeing joins, depth > 96). On demo19
all 12 Tier-0 fns qualify; SPAWN's (b,0) effect is modeled so spawn-heavy
update fns qualify too.

Bit-identity rests on an architectural fact worth writing down: the
differential oracle hashes the flat IMAGE; the VM's stack/frames/sp live
in a separate threadlocal struct. Transient stack contents are
unobservable — what must match is sp/ret_val at every point anything
reads them (the spill discipline), plus every image-visible effect. The
differential then proves the rest: 13/13 carts on both backends, plus
each whole-game build's own movie compare.

**Measurements** (whole-game binary, --aot vs interpreter, min of 7,
built-in differential green on every row):

| workload | interpreter | whole-game AOT | speedup |
|---|---|---|---|
| demo19 (real game mix, audio-heavy) | 171 ms | 127 ms | 1.35x |
| demo17 | 267 ms | 161 ms | 1.66x |
| bench19 (entity stress) | 343 ms | 130 ms | 2.64x |
| bench_f32 (float stress) | 4849 ms | 1792 ms | 2.71x |
| bench_f64 (double stress) | 6120 ms | 1297 ms | 4.72x |
| table_f64 (baked-table lookups) | 91 ms | 90 ms | 1.01x |

table_f64 is the honest floor: its hot calls were already replaced by
baked-table loads in v19, so there is nothing left to compile. demo19's
wall clock is dominated by audio synthesis and render-stream writes that
both tiers pay equally — its SCHEDULED fn time went 70.5 ms -> 26.5 ms
(2.66x; per-entity update 4.4x, draw 2.95x by the --profile breakdown);
the interpreter-vs-AOT gap between scheduled time and wall time is the
engine's fixed cost, not the VM's.

**Verification (all green):** 20 Zig suites, 236 Rust tests, golden
movies 600/600 x2 (freshly rebuilt runner), AOT differential 13/13 carts
x both backends with the vreg emitter, four wasm suites (339 assertions),
six whole-game builds each passing their built-in movie differential +
replay + foreign-cart refusal, --aot exercised under --rewind (101/101
hashes), --snapshot/--load, and --patch (table uninstalls, hot-swap
proceeds on the interpreter).

## What's new in v23.9 — pre-decoded dispatch (the interpreter's fetch finally stops paying rent)

v23.8 made one float op fast and left ~9 ns of dispatch around it. v23.9
attacks the dispatch itself, in two moves, with the differential court
watching the whole time. Net effect on the stress cartridges: **1.13x
(demo19) to 1.34x (bench_f32)** — and per-instruction cost on the float
stress workload drops from 10.1 ns to 7.5 ns, bit-identically.

**Move 1 — the pre-decoded instruction cache.** The fetch phase used to
reassemble every operand from the flat byte image on EVERY execution:
`iOp` + `iA` + `iB` + `iC` = 13 byte loads plus a shift/or chain, ~91
million times per 300-frame bench_f32 run. The code section is immutable
after load (audited: loader.zig is the only writer of ADDR_CODE), so
`core.decodeCode()` now decodes all instructions into a native-word cache
(`code_dec`, one 20-byte struct per instruction, comptime-pinned to the
wire layout) once at load, and the fetch collapses to a single struct
load. A gate (`code_dec_n == instr_count`) arms the fast path only for
loaded cartridges — anything that hand-writes code bytes outside the
loader keeps the legacy byte fetch and its exact old behavior. Honest
measurement: this alone was worth only 3-5% — the operand fetch was
cheap; the switch and the call were not.

**Move 2 — hot-handler inlining (the poor man's direct threading).** An
instrumented opcode histogram (91.2M instructions on bench_f32, 781K on
demo19) showed LD_LOCAL at 38.3% and ST_LOCAL at 15.4% of dynamic
instructions — the top ten ops cover ~85%. So the hot bodies moved into
private `inline fn`s (`hLdLocal`, `hStLocal`, `hAdd`, `hCmp`, `hJz`, ...)
that are the SINGLE SOURCE OF TRUTH, called from two sites: dispatch()
— the semantic table the AOT bridge and differential tests share — and
stepFast()'s inlined switch, which executes hot ops with zero call
overhead and falls through to dispatch() for the long tail. Same
function, two call sites: the two paths cannot drift by construction.

**The bug the differential caught (and why it exists):** the first
version of the hot switch fell through to `st().pc = next` after
`else => dispatch(...)`. But dispatch's early-return arms (RET restores
the caller's ret_pc, CALL_FN jumps to the callee) set the pc themselves
before returning — and the trailing store then clobbered it. Every frame
diverged from frame 0. The fix is one word (`return`), the comment now
explains why it is load-bearing, and the failure is exactly the class of
bug the 600-frame hash-chain replays exist to catch. They caught it in
under a minute.

**The pin:** `runtime/src/test_predecode.zig` — decode fidelity (every
cached instruction field-for-field equal to the code bytes), fast-vs-
legacy differential (120 frames, state hash equal with the cache armed
and disarmed, on the v23 and f32 fixtures), gate discipline (loader
re-arms; decodeCode is idempotent; a failed load never arms), and the
failed-load/hot-swap rollback case. Also: `test_ffast` is now IN the
build_engine.sh --test gate — it existed but had drifted out of the
list, which is how suites rot.

**Measurements** (3000 frames, best of 7, same machine, v23.8 → v23.9):

| workload | before | after | speedup |
|---|---|---|---|
| demo19 (real game mix) | 188 ms | 167 ms | 1.13x |
| bench19 (entity stress) | 571 ms | 463 ms | 1.23x |
| bench_f32 (float stress, 91.2M instr) | 9206 ms | 6890 ms | 1.34x |
| bench_f64 (double stress) | 12059 ms | 9075 ms | 1.33x |
| table_f64 (baked-table lookups) | 113 ms | 108 ms | ~1.05x |

**Verification (all green):** 20 Zig suites (427 assertions incl. the new
25-test predecode suite), 236 Rust tests, golden movies 600/600 x2
(demo19, bench19 — bit-identical timelines), AOT differential 13/13
cartridges on both C and LLVM backends, all four wasm suites (339
assertions). wasm grows 108.0 KB -> 109.1 KB for the hot switch.

**What this changes about the AOT story:** nothing — it sharpens it. The
interpreter is the tier-0 baseline and the semantics oracle; AOT remains
the road to C++-engine-class logic throughput. What v23.9 does is raise
the floor: a pure-interpreter host (the wasm build, the CLI runner, a
fresh embed) now runs game logic ~1.2-1.3x faster with zero determinism
cost and zero API change. The next lever on the interpreter is true
direct threading (handler-per-function with tail calls); the measured
ceiling says that is worth at most another ~1.5x before the threadlocal
stack traffic dominates, so the AOT tier remains the right place to
spend complexity.

## What's new in v23.8 — the native IEEE fast path (and eleven softfloat bugs it flushed out)

One observation, then one module, then eleven bug fixes the module forced.

**The observation:** IEEE 754 *defines* add/sub/mul/div/sqrt as
correctly-rounded operations, and every target LILA ships on computes
them bit-identically in one instruction — x86-64 SSE2, aarch64, and
wasm32 (which MANDATES full IEEE semantics including subnormals). The
softfloat emulation was insurance against platforms outside the
deployment set, and it is good insurance: measured 6.0 ns/op (f32 mul)
and 7.5 ns/op (f64 mul) in isolation. But native is 1.67 ns/op — 3.6x
and 4.5x — and the AOT bridge calls these per float instruction, so the
gap compounds in compiled code.

**The module:** `runtime/src/ffast.zig` — the float surface vm.zig and
lila_aot_bridge.zig call. On hard-IEEE targets it executes the op on the
host FPU and canonicalizes NaN to the softfloat contract (0x7FC00000 /
0x7FF8000000000000); everywhere else (or with the `float_native=0`
profile knob) every function passes through to softfloat.zig, UNCHANGED,
which remains the reference implementation. Comparisons go straight to
hardware (NaN unordered, -0 == +0 is what the compare instructions do);
conversions are guarded wrappers (trunc + NaN->0 + saturate — never
cvttss2si's INT_MIN sentinel); toFix/f642fix (RNE-to-integer) stay in
softfloat because no hardware op is correctly rounded for them. x87
(32-bit x86) is deliberately excluded — excess precision.

**The proof:** `runtime/src/test_ffast.zig` — the differential court.
softfloat vs ffast over every op, with a generator that MIXES EXPONENT
SCALES (the old oracles drew both operands from the same range — which
is exactly why everything below was invisible) and a CORNER LATTICE
(signed zeros, signaling NaNs, subnormal boundaries, infs, saturation
edges, all pairs). Plus: movies recorded on a `float_native=0` build
replay 300/300 hash-identical on the native build (diff_f64, table_f64,
bench_f64), and the shipped goldens (demo19, bench19) replay unchanged.
wasm: all four ABI suites (339 assertions) green — the web build is
native-IEEE by spec.

### The eleven bugs (all in the shipped softfloat, all found by the differential)

The honest framing: the fast path was supposed to be a speed change.
It cannot be *just* a speed change if it is bit-identical to a reference
that is wrong — so first the reference had to be made right. Every item
below is pinned by a named test in test_ffast.zig.

1. **f64_add misrounded mixed-scale opposite-sign adds by 1-2+ ULP.**
   The v23.1 alignment shifted the smaller operand right ONE BIT AT A
   TIME into a boolean sticky — truncating it to whole significand ULPs
   even at an exponent difference of 1, and a boolean cannot carry the
   lost magnitude across a cancellation's left-normalization. Rewritten
   with the f32 core's proven shape: 3 guard bits exact for d <= 3, a
   right shift with separate sticky beyond, and a THREE-STATE sticky
   direction (none/above/below — ties resolve differently) through
   round_pack64.
2. **f642i overflowed for every value >= 4096.** The alignment loop's
   `m <<= 1` per exponent bit silently discarded the top bits once
   mant * 2^exp >= 2^64: int(f64(10000.0)) returned 1808,
   int(f64(1e6)) returned 576, int(f64(4096.0)) returned 0. The fix is
   the formula the v23.1 comment already documented: mant >> (52 - exp).
3. **f322f64 panicked (ReleaseSafe) for every f32 < 0.5.** `e - 127 +
   1023` underflowed u32; ReleaseFast wrapped to the correct value only
   by the accident of modular arithmetic. Now `e + 896`.
4. **f32 eq said 1.0 == -1.0.** The sign-magnitude equality meant for
   zeros was applied to every value; +inf == -inf too. Only +-0 pair
   across signs; every other value is bit-unique.
5. **finite * inf returned NaN in BOTH cores.** The `0 * inf` guard
   tested `mant == 0` — but an infinity's mantissa is always zero, so
   every finite x inf hit it. Invisible to random-pattern oracles: an
   exact +-inf is ~2^-31 per draw. The corner lattice caught it in one
   pass.
6. **toI32 / toFix / f642fix wrapped their u6 shift amounts** for tiny
   inputs (|x| < ~2^-40 / ~2^-46 / ~2^-44): toI32(0x2B71FD6A) returned
   the raw mantissa 0xF1FD6A instead of 0; ReleaseSafe would panic.
   Guarded at the exact rounding thresholds (24/25/54 — the mantissa
   widths plus the round-up window).
7. **f64_lt(-0, +0) was true** (the f32 core's both-zero guard was
   missing) and **f64_le / f64_ge returned true on NaN** (double
   negation through the NaN-suppressing lt).
8. **f64_add lost signed zeros** ((-0) + (-0) returned +0) and
   **f64_mul returned +0 for (-3) * 0**; the f32 core was already
   correct on both.
9. **x + (-x) returned the winner's sign instead of +0** (IEEE 6.3
   says exact opposite-sign cancellation is +0 in round-to-nearest) —
   in both cores.
10. **f322f64 propagated NaN payloads** instead of canonicalizing —
    unreproducible by native cvtss2sd on signaling NaNs (it quiets
    them, per vendor). The contract is now the canonical NaN, matching
    f642f32's documented behavior.
11. **toI32 / toFix returned 0 for +-inf** instead of saturating —
    contradicting their own doc comments, f642i, and the AOT bridge's
    stated convention.

### The honest performance picture (measured, this machine)

- **Op level** (5M-op loop, ReleaseFast): f32 mul 5.99 -> 1.67 ns,
  f64 mul 7.56 -> 1.67 ns (3.6x / 4.5x).
- **Interpreter level**: ~nothing. bench_f32/bench_f64 (60 substeps x
  128 cells of spring math per frame) move a few percent at most — the
  disassembly says why: 39 VM instructions per cell, of which SIX are
  float ops. The dispatch loop (five flat-memory loads per decoded
  instruction) costs ~9 ns/instr regardless of opcode; the arithmetic
  is noise next to it. This is not a float problem — it is THE argument
  for the AOT tier and a pre-decoded dispatch, which stay the
  interpreter performance pathway.
- **AOT level**: both backends lower every float op to a bridge call
  (lila_f32_mul, lila_f64_add, ...) — those now execute native IEEE,
  so compiled float code sheds the 3.6-4.5x without touching the
  backends. (Tier-0 purity still gates AOT to pure fns; an update()
  that reads globals stays interpreted — the tier system working as
  designed.)
- **Correctness level**: immeasurable. The eleven bugs above were live
  in every v23.x build. Any game that added mixed-scale f64s, converted
  an f64 >= 4096 to int, compared across signs, multiplied by inf, or
  widened an f32 < 0.5 was computing wrong numbers on a deterministic
  engine — the worst kind of wrong, because the hash chain still
  matched and the replay still verified.

### Files

- `runtime/src/ffast.zig` (new): the native surface + target gate +
  fallback. The whole module is one contract: same bits out, faster.
- `runtime/src/softfloat.zig`: the eleven fixes, each commented with
  its symptom and its pin. The f64 adder's alignment/rounding rewrite
  is the f32 core's architecture, finally shared (one Sticky enum).
- `runtime/src/test_ffast.zig` (new): the differential court — 200k
  full-space rounds per op class, the corner lattice, and one named
  pin per bug. 19 tests.
- `runtime/src/vm.zig`, `runtime/src/lila_aot_bridge.zig`: import swap
  (softfloat -> ffast). The AOT contract is unchanged — the bridge
  still routes every machinery opcode through the real interpreter.
- `runtime/src/engine_config.zig` + `scripts/build_engine.sh`: the
  `float_native` profile knob (default 1; `float_native=0` is the pure
  softfloat build for FTZ/DAZ-hostile environments).
- `demo/bench_f32.lila`, `demo/bench_f64.lila` (new): the float-stress
  cartridges (spring kernel + sqrt sweep), in the bench_cpu style.

Verified: 17 Zig suites (19 new tests), 236 Rust tests, all four wasm
suites (339 assertions), shipped goldens (demo19/bench19 movies)
bit-identical, cross-build movies (softfloat-recorded -> native-replay)
300/300 on diff_f64 / table_f64 / bench_f64, and the compiler's golden
cartridges (demo, demo17, demo19, showcase, micro) still rebuild
byte-identical.


## What's new in v23.7 part 5 — the forgepack gets a HOST DECODER (and the forge gets honest)

The three "remaining documented gaps" from part 4 are closed: the
forgepack Texture2D/Mesh decode stubs, the lilanet two-box rig, and the
DrawQuadBatch IDE-skeleton stub. Writing the first real host-side pack
decoder immediately flushed out THREE forge bugs that had shipped silently
since v18 — nobody had ever consumed the binary pack.

### The forgepack decoder (Unity, editor-side, complete)

`hosting/unity/Editor/LilaForgepackImporter.cs`: parses the FGP1 container
(bounds-checked — a truncated section is a loud error, never a half
import), sha256-GATES the pack against the manifest's `forgepack_sha256`
BEFORE decoding a byte, then decodes every texture format the forge can
ship — PALT (LSB-first bit-packed indices, bits derived from the BANK size
and cross-checked against the manifest's `palette{b}` string), BANK, PGX1
(rect cover rasterized; hosts that prefer the rect path read the section
directly), TGRD (bilinear from the four shipped corners — bit-matched to
the forge's own verification math, including round-half-away on the .5
texels), TR08/TA08/T565/TRGB/THST, plus the TSDF/TNRM satellites — and
FGM1 meshes (bbox dequant, octahedral normals, winding reversed to Unity's
clockwise-front, meshlet/LOD tables preserved in the pack). Decoded assets
embed as sub-assets of the token table and OVERRIDE carried-over manual
bindings (the pack is the forged truth); a decode error keeps the
carry-over and logs exactly why. `LilaManifestImporter.cs` wires it in
behind the sibling-`.forgepack` probe; no pack = the old flow unchanged.
The decoder's algorithms were validated against the REAL shipped pack byte
by byte (PGX pixel-exact vs the source PPMs, PALT indices in range, TGRD
corners exact + bilinear residual 0, satellite sizes bound to their own
texture, FGM1 dequant within the honest max_pos_err of the source OBJ) —
see `scripts/validate_forgepack_decode.py` / `validate_fgm1_decode.py`.

### Three forge bugs the decoder flushed out (all fixed)

- **Texture satellite off-by-one (v18-era, mod.rs)**: `tex_i` incremented
  BEFORE BANK/TSDF/TNRM were pushed, so every satellite section landed on
  index+1 — a host decoding by (tag, index) found no BANK for ANY palette
  texture and attached each SDF/normal map to the texture's NEIGHBOR.
  Unsurfaced until a host actually decoded the pack. All sections of a
  texture now carry the texture's manifest ordinal.
- **Gradient textures shipped NOTHING (v18-era, texture.rs)**: the
  Gradient candidate packed an EMPTY payload, so the pack got no section
  at all and no host could rebuild the gradient the manifest promised.
  The four corner texels now ship as TGRD (16 B) and the verification
  decodes from them for real (bilinear reconstruction, the exact math the
  GPU runs) — the `residual.max <= 1` gate finally measures something.
- **PGX cost undercounted (v18-era, pgx.rs)**: `bytes_of()` counted 7 B
  per rect while emit()/decode_payload() walk 9 (4x u16 + 1x u8) — the
  beat-the-palette decision compared a too-cheap PGX, so PGX could win by
  2 B/rect of accounting fiction. Fixed to 9; the format doc's "7 bytes"
  claim corrected with the arithmetic spelled out.
- **(bonus) the manifest's {:.4} float format silently truncated small
  values**: `max_pos_err: 4.8e-5` — the honest quantization error the
  whole verify pass exists to report — shipped as "0.0". fnum now prints
  the shortest round-trip repr.
- Also: true 565 packing (the old arm cloned the RGBA buffer into the
  T565 section — double-size bytes no host could read as 565; the
  reference decode now unpacks the packed bytes, so the residual measures
  the real encode->ship->decode pipeline), the mesh.rs "16 B/vertex"
  doc claims corrected to the real 12, and demo19's manifest+pack
  re-forged as a verified pair.

### The two-box rig (the lilanet socket layer finally RUNS)

`scripts/net_rig.sh` builds the engine shared lib (zig) + the UDP rollback
client (cc), then launches THREE real peers over UDP loopback on
demo17.libyte. First run ever of the socket layer: every peer joins both
others, the commit boundary, dirty scan and rollback path execute for
real, and the hash-gossip cross-check validates EVERY committed frame
against BOTH peers — 0 divergences, exit 0, determinism over a real wire.
The first run also surfaced two honesty defects, fixed in place: the loss
count treated never-configured slots as 100% input loss (18,130 phantom
"player-frames never arrived" on a clean loopback run — now excluded as
"never joined", the real loopback drops are ~130-275), and the report
claimed "60 Hz pacing" in an environment whose seccomp layer no-ops
clock_nanosleep (returns success, sleeps 0 s — verified by probe). The
sleeper now DETECTS the no-op and the report says FLAT OUT with the
reason instead of claiming pacing the wall clock disproves.

### DrawQuadBatch is no longer a stub

`LilaGraphicsBridge.cs` issues the real procedural draw: the packed
14 B/vert stream decodes CPU-side into a 20 B GPU struct (reused buffers,
power-of-two watermark, zero per-frame GC), the forge atlas binds via
TexForAtom with a 1x1 white fallback, and one Graphics.DrawProceduralNow
per token batch fires with the documented shader contract (_LilaVerts
StructuredBuffer + _LilaScreen px->clip constants, now exported through
the new LilaBridge.ScreenW/ScreenH wrappers). While in the file, a REAL
pooling defect got fixed: `_live` keyed handles by (gen<<20)|idx across
ALL entity types — two types at the same (gen, idx) collide, the second
Instantiate overwrites the first and leaks it forever, and RetireAbsent
checked every type's entities against the WRONG type's generation
counter. Live maps are per entity type now.

### LilaClient completes the loop (and the presentation wiring)

`LilaClient.cs` carried complete accumulator/input/audio logic but three
promises in its own header were unimplemented: the SRAM restore path
(the header said "see LoadSram()/SaveSram()" — neither existed), the F10
hash spot check (commented out), and — the real find — NOTHING ever
called `LilaGraphicsBridge.OnLilaFrame` or `LilaEntityView.SyncFromEngine`;
the bridge's entire render path was dead code behind a hook nobody
invoked. The client now drives both hooks (optional Inspector references)
after the LAST fixed tick of each Update — the render boundary — and
implements SRAM restore in Awake AFTER init and BEFORE the first frame
(length-guarded against a different cartridge/tier, loud on mismatch),
F10 prints the committed frame's hash in the runner's own format, and the
skeleton headers now say what is true. All six host C#/C++ files pass a
structural sanity gate (brace/string/comment balance) since no C#/UE
compiler exists in this environment — the same reviewed-not-compiled
status as always, now with far less to review.

### UE5 LilaVM reaches parity

`LilaVM.h/.cpp` (the Unreal console actor) was already complete on the
accumulator/snapshot path but called itself a skeleton and was missing
the same pieces the Unity client had: SRAM battery persistence
(RestoreSram in BeginPlay after init before frame 1, SaveSram on EndPlay,
length-guarded and loud on mismatch) and an actual audio sink — the Pcm
pull now queues into a `USoundWaveProcedural` through an UAudioComponent
(735 × i16 per tick; UE drains at its own rate, the sim's pull stays on
the hash chain). The stale "skeleton" labels across the UE glue and both
host READMEs/INTEGRATION.md now describe reality; the remaining
not-compiled-here tier is honestly scoped (Lila.Build.cs + the
LilaGraphics/LilaOverlay modules).

## What's new in v23.7 part 4 — the LAST gate lifted (vec4u8 pool fields) + three silent desyncs

### Gate 1b — vec4u8 POOL fields (no wire bump, by design)

The last remaining by-design gate is gone. A vec4u8 field is FOUR u8
lanes packed into ONE 32-bit cell (schema tag 6 — the same tag entity
fields have used since v23.1), so the SCALAR pool ops (PL_LD/PL_ST, live
since v20) address it whole-cell and the packed arithmetic (VEC4U_ADD)
rides between them. Unlike vec4fixed (four planes) there is no new pool
opcode — and NO version bump: old readers already derive width 1 from
their else-1 tag rule, so the column layout decodes identically
everywhere; a runtime too old for the packed ops fails loudly at opcode
dispatch instead. Defaults mirror entity fields exactly: an int literal
IS the packed cell (`hue: vec4u8 = 0x04030201` packs x=1 y=2 z=3 w=4);
psort by a packed key stays loudly rejected (byte-endian lane soup has no
scalar order). `demo/diff_v4u.lila` joins the differential gate as cart
#13 — all-listed + partial pushes, the per-lane mod-256 WRAP probe
(250+10→4, 200+100→44, 255+2→1), lane reads in arithmetic consumers, the
v4uadd() builtin form, psort with the packed cells riding, swap-remove,
and entity/global packed cells in the same frames — bit-identical through
interp, C and LLVM. `scripts/wasm_v4u_test.mjs` (62 checks) pins the wasm
tier's tag-6 schema addressing, the packed defaults walk, the wrap probe,
the psort row-move and the swap-remove, all hand-derived.

### Three silent desyncs the new cart flushed out (all fixed)

- **The vec4u8 lane-read leak (v23.1-era, compiler)**: `v4uy/v4uz/v4uw`
  lowered to UNPACK + drops of the lanes ABOVE the wanted one — the lanes
  BELOW it stayed on the stack (+1/+2/+3 cells) and any ARITHMETIC
  consumer paired the wanted lane with the lane under it (`sx +=
  fixed(v4uy(p))` stored x + y*256 and stranded the accumulator).
  Direct-store contexts (`tintw = v4uw(p.tint)`) were accidentally
  balanced, which is why the v23.1 suite never saw it. Lane reads now
  lower to pure arithmetic — `(v >> 8k) & 0xFF` — balanced in EVERY
  context (the 0xFF mask makes the shift's arithmetic-vs-logical flavor
  irrelevant); VEC4U_UNPACK remains wired for wire compatibility but the
  compiler no longer emits it.
- **The loader's SPAWN extra-list walk**: since v23.1 `b` counts STACK
  CELLS (an f64 field carries two, a vec4fixed four) while the extra tf
  list is per-FIELD — the loader read `b` u16s unconditionally, so any
  cart with a wide spawn field over-read the bitstream and DESYNCED EVERY
  INSTRUCTION AFTER THE SPAWN (the init fn silently turned to garbage
  past its first f64 spawn; the interpreter's saturating stack hid the
  worst of it). The decode now width-walks the tf registry exactly like
  the VM's spawn walk (tag 7 = 4 cells, >32 bits = 2, else 1); legacy
  carts (one cell per field) walk identically. The disasm's walk gains
  the same tag-7 rule.
- **The TRY operand + unwind (two halves of one break)**: the packer
  encodes TRY as (S16) ONLY — the catch-var binding lives in the landing
  pad, and the VM's try_slot register is write-only — but the loader
  over-read an 8-bit catch-var byte the packer never wrote, desyncing the
  stream after every TRY. AND the VM's unwind targeting ran the pad index
  through jumpRel although the packer's jump-rel conversion deliberately
  EXCLUDES TRY (the pad index ships ABSOLUTE) — so even a correctly
  decoded throw unwound to next + pad, a wild pc past the fn, and the
  catch never fired. Both fixed; the catch now lands, binds, and resumes.

### test_v231 is BACK IN THE GATE (and the stale-binary lesson, again)

The v23.1 suite had drifted out of `build_engine.sh --test`'s list; its
committed fixture was compiled by an older compiler and three of its
expectations were wrong against the fixture's OWN source (the c1 comment
mis-computed its own sum: 1200+230+34 = 1464, not 1234). The suite now
runs in the gate again with the fixture rebuilt fresh and every
expectation re-derived (ic/c1/e are FIXED globals — Q24.8 raw cells).
Full battery: cargo test 236/236; build_engine --test all 18 suites
(incl. test_v231's 25); run_diff --all PASS 13 FAIL 0; wasm pins 84 +
174 + 19 + 62; record/replay d19 + b19 600/600 MATCH on a freshly built
web/lila.wasm.

## What's new in v23.7 part 3 — the WASM tier's pool addressing + the Gate-1 semantic fixes

The wasm tier could not address pools AT ALL, and giving it the surface
exposed two real Gate-1 bugs that the cross-tier diff gate could never see
(all three tiers agreed on the same scrambled bytes).

### The wasm ABI 5: pool addressing (additive)

Ten new exports mirror the C host tier's pool surface — count/cap/len/
fields/fwidth/fvt/fcol plus checked per-cell read/write/addr. Metadata
returns -1 outside the schema; cell reads soft-land 0 (the stale-reads-zero
contract); cell writes report 0 landed / -1 not live. `lila_version()` is
now 5. One shared validator (`core.poolCellAddr`) means a wasm host write
lands in the exact byte the game's next PL_LD/PL_LD4 reads — the same
contract the C ABI 6 exports (`lila_pool_cell_*`, `lila_abi_version() = 6`)
give native hosts. Two node smoke tests pin the surface end to end
(`scripts/wasm_abi_test.mjs`, 84 checks; `scripts/wasm_pool_stress_test.mjs`,
174 checks — hand-derived Q24.8/divF/softfloat expectations against
`demo/diff_pool.lila`).

### The Gate-1 semantic fixes (invisible to the diff gate until now)

- **The push block was 3 cells short**: the compiler counted a vec4fixed
  push field as ONE cell. `push Cell { hue: v4f(...) }` drained hue's
  lanes from PAST the init block (stack garbage) and left 3 stale stack
  cells behind per push. The interpreter, C and LLVM all agreed on the
  same scrambled bytes — bit-identical corruption.
- **Wide-field lanes addressed the wrong cells**: `plane + lane*4` keeps
  the lanes inside lane 0's column, so lane l landed on ROW r+l's cell —
  hue[0].y clobbered hue[1].x, an f64 hi cell read the next row's lo,
  psort and swap-remove left vec4 planes behind, and rows past cap-4
  overran the column into the neighboring field's plane. The loader's
  column prefix sum always intended lane l → column fcol+l; now every
  writer and reader (VM push walk / defaults / REM / LD64/ST64 / LD4/ST4,
  the AOT bridge helpers, psort's key reads and whole-row moves) shares
  `core.poolLaneBase` — one formula, one layout.
- **psort and the bridge's REM now move rows of ANY width** (the old loops
  handled fw 1/2 only — a vec4 field's planes stayed behind on every row
  move); psort's f64 key reads the hi cell from its own column.

`demo/diff_pool.lila` joins the differential gate as cart #12: a cap-8
pool with scalar + f64 + vec4fixed fields, all-listed and partial pushes,
the ROW-7 OVERFLOW probe (a store flush against the column end, with row 2
lane 1 as the canary the old formula trashed), psort by a scalar key on a
wide pool, swap-remove mid-iteration, the f64/vec4 SEL_W paths, the whole-
vector entity/global stores, the __ret128 return channel, and a Gate-C-
shaped f64-param fn — every invariant DRAWN, so a wrong byte anywhere is a
visible pixel diff, not just a hash mismatch.

Also: `scripts/run_diff.sh`'s ZIG resolution had an sh-precedence bug
(`a || b && c` evaluates c even when a succeeds — ZIG captured two lines
the moment `command -v zig` worked); resolved explicitly now. The repo's
recorded movies (d19/b19) were regenerated against the current build (the
old ones predate the Task-13 stride change and could not replay).

And: `PL_LD4`/`PL_ST4` now lower NATIVELY in both AOT backends (C: a
`lila_pl_ld4` call into a stack buffer + four pushes; LLVM: one call into
a fn-entry `[4 x i32]` scratch alloca — per-fn, never per call site —
then four lane loads and pushes; `lila_pl_st4` after the four pops). The
pool family's interpreter fallback is now genuinely gone — Gate 1 shipped
the opcodes after M3 and they silently rode the fallback; the generated C
for diff_pool carries 9 native ld4/st4 sites, the LLVM module 11, and no
fallback dispatch entries for either opcode.

And the F5/F9 gap closed: `lila_snapshot_size/save/load` bring the C host
tier's LSA1 whole-state contract to the wasm tier (plus
`lila_screen_w/h`) — still ABI 5, additive. A host grows its linear memory
for the 2MB+44 image; the exports reject too-small buffers and any buffer
OVERLAPPING the engine's own flat window (a 2MB image cannot live inside
the 2MB it images), and wild pointers remain the wasm trap's business.
`scripts/wasm_snapshot_test.mjs` (19 checks) proves save → 10 frames →
restore lands byte-identically back on frame 0, two timelines re-merged
from one snapshot agree cell-for-cell, and every rejection is loud.

Verification: cargo test --release 236/236; build_engine --test all
suites; run_diff --all PASS 12 FAIL 0; wasm pins 84 + 174 + 19 checks OK;
record/replay 600/600 MATCH on diff_pool, diff_vec4, demo19, bench19.
Clean release build: ZERO compiler warnings (every suppression carries a
rationale comment; the v23.1 test module is now cfg(test)-gated — it used
to compile into release binaries).

## What's new in v23.7 (the wide-value select path + vec4fixed returns)

The f64/vec4fixed **ternary gate is lifted** and **functions can return
vec4fixed**. The gate existed because multi-cell values could not ride the
1-cell branchless select (`OP_SEL`, 0x4E); v23.7 wires a generalized
multi-cell select end-to-end and gives vec4fixed results a return channel
modeled on v23.6's `__ret64`. The differential gate
(`scripts/run_diff.sh --all`) proves 10 carts x 2 backends frame-for-frame
bit-identical — `diff_f64` now exercises the f64 ternary, two `SEL_W`
diamond sites (global + entity-field), and the vec4fixed return channel.

### OP_SEL_W — the multi-cell branchless select (wire v8)

- New opcode `OP_SEL_W` (0xBE): `a` = cells per value (2 = f64 lo/hi,
  4 = vec4fixed x/y/z/w). Stack: cond, then(N), else(N) pushed in order;
  the VM pops else(N), then(N), cond and pushes the N winner cells.
  Cell-wise selection pairs the i-th cell of each arm, so lane order is
  preserved bit-exactly and the winner is one whole arm — never a mix.
  Soft-landing: widths outside 1..8 no-op (codegen emits only 2 and 4).
- **Any cart containing a SEL_W forces wire v8** — a pre-v8 loader's
  unknown-opcode arm would decode it as a no-operand op and desync the
  instruction stream silently (the same hazard class as the v7 PL_PUSH
  reshuffle). Pre-v8 runtimes reject the header loudly (ERR_VERSION).
- Both AOT backends lower SEL_W natively (C: cell-wise in-place select
  over the THEN slots — the slots that become the stack top after
  `sp -= N`; LLVM: cell-wise `select i1` on the SSA stack, results pushed
  bottom-first). The differential harness caught a first-draft C lowering
  that selected over the else slots (the winner was always `then`) on
  frame 1 — the gate did its job.

### The ternary gate lift (checker)

- `cond ? a : b` now accepts **f64/f64** and **vec4fixed/vec4fixed** arm
  pairs. The ternary itself stays branchy/lazy (JZ/JMP around the arms —
  width-agnostic by construction, only the taken arm evaluates). Wide
  types still mix with NOTHING (same strictness as their arithmetic):
  a mixed pair (f64 vs fixed) is rejected loudly.
- `unify_value_types` gains the strict same-wide-type arms (used only by
  the ternary).
- The optimizer's if-diamond rewrite (subsystem 6) now rewrites
  pure-armed f64 diamonds to the 2-cell `SEL_W` — `value_class` maps
  `VT::F64` to a third (wide) class and classifies trap-free arithmetic
  arm expressions (`a + b`, `-a`). vec4fixed stays class-None until
  whole-vector entity-field stores exist (a vec4 diamond target cannot be
  assigned yet); the 4-cell SEL_W path is wired and waiting.

### v23.7 also fixes three latent optimizer bugs

The diamond rewrite had been silently dead since v23.2; unburying it
exposed two more bugs hiding underneath:

- **The `At` span wrapper hid every diamond** (v23.2 regression): the
  parser wraps every statement in `Stmt::At` (span metadata), and the
  select pass's `single_set` matcher did not unwrap it — the entire
  diamond rewrite produced 0 moves for every cart since the spans landed.
  Fixed: the matcher unwraps the span (rewrites re-wrap their output, so
  positions survive).
- **`value_class` resolved globals through the WRONG registry**: it
  indexed `typed_fields` with `global_index`, but `typed_fields` is
  [entity fields..., globals...] while `global_index` counts globals
  only — any cart with entities resolved a global's type from the WRONG
  field. (Masked since v23.2 by the dead rewrite; benign before that by
  class-mismatch luck.) Fixed: globals resolve through `ctx.globals`,
  entity fields through the owning entity's field list — name→type truth
  at every pipeline stage.
- **`let` of a vec4fixed value stored one cell of four** (silent stack
  corruption; the documented design "a vec4fixed cannot live in one
  local" intended a gate that was never wired). Fixed: loud checker gate
  — pass vec4 values to calls/returns or store lanes individually.

### vec4fixed fn returns — the __ret128 channel

- Fns returning vec4fixed are SUPPORTED. The ret register is one 32-bit
  cell and a vec4fixed is four, so the result rides a hidden global fixed
  array `__ret128` — one 4-cell slot per vec4-returning fn, in fn
  declaration order (cap = 4 x count). `return e` lowers to: eval e
  (x,y,z,w); four plain `ST_GARR` stores (descending lanes — each store
  pops idx+val); push 0; RET_V. Every expression-context call lowers to:
  CALL_FN; four ascending `LD_GARR` loads (pushes x,y,z,w).
- Plain 1-cell stores/loads only: the channel rides EVERY existing GARR
  machine — v3+ wire, snapshots/rollback, both AOT backends' native
  LD/ST_GARR. No new opcode, no wire change, no VM change for the return
  path. Snapshot-safe and reentrancy-safe under the same discipline as
  `__ret64` (per-fn slots; the reader loads immediately after the call).
- The array name `__ret128` is reserved (like `__ret64`).
- **Forge table promotion skips vec4-returning fns loudly** ("vec4fixed
  return rides __ret128 (4 cells) — not tableable yet"): the probe cache
  stores ONE ret cell per entry, so promoting a vec4 fn would bake/probe
  the dummy ret register. The ret128 slots thread through plan()/minelist
  the same way ret64 does. The vec4 builtin family (v4f, v4fadd/sub/mul/
  dot, v4u*) joined PURE_BUILTINS — they are pure value arithmetic — so
  fixed-return fns that use them internally remain tableable.
- `return;` (and fall-off-the-end) in a vec4fixed fn yields (0,0,0,0)
  via four zero stores.

### Verification (all green, fresh runs)

- `cargo test --release`: 233 passed / 0 failed (new: f64 ternary +
  SEL_W/v8 pin, vec4 ternary + return lowering shape, vec4 local gate,
  vec4 table skip, mixed-wide-pair rejection).
- `bash scripts/build_engine.sh --test`: all engine suites, 358 checks OK.
- `bash scripts/run_diff.sh --all`: PASS 10 FAIL 0 (diff_f64 C:OK +
  LLVM:OK with every v23.7 surface live; 9 legacy carts unchanged).
- Record/replay hash chains: diff_f64 240/240, diff_core 120/120,
  demo19 120/120, mesh_demo 120/120 — VERDICT: PASS — deterministic.

## What's new in v23.6 (the last two f64 gates lifted + the tier flip)

Both remaining by-design f64 limitations are gone, and the tier policy is
flipped: **f64 functions now compile NATIVELY in both AOT backends**
instead of being demoted to the interpreter tier. The differential gate
(`scripts/run_diff.sh --all`) proves 10 carts x 2 backends frame-for-frame
bit-identical — including `diff_f64`, which now exercises every f64
surface under `optimize: true` so all six code-level optimizer subsystems
run over f64 code.

### f64 pool fields (wire v7)

- Pool fields accept `f64` (two cell planes, lo + hi columns; defaults
  +0.0). The v7 pool schema derives the width from a new vt tag (5);
  vec4 pool fields stay gated (the host overlay generators have no
  multi-lane pool schema).
- New opcodes `PL_LD64` (0xBC) / `PL_ST64` (0xBD) — same operand shape as
  PL_LD/PL_ST, width-test-first drain discipline.
- `PL_PUSH` is width-aware (b counts CELLS; the listed-field count moved
  to the previously-unused c operand — legacy carts decode
  byte-identically, and any push forces v7 so old loaders reject loudly
  instead of desyncing). `PL_REM` swap-remove and the engine radix sort
  are width-aware; `psort` by an f64 field keys in IEEE-754 total order
  (8 stable byte passes over u64 keys).
- The differential harness caught this work the way it caught v23.5's:
  the first `diff_f64` run found the pool-push extra-list desync (an
  OOB write 1 MB past the image during init) and the disassembler's
  missing v7 opcode names.

### f64 returns — the baked `__ret64` table

The return register stays one 32-bit cell; an f64 result rides a hidden
global f64 array `__ret64` (one slot per f64-returning fn, fn order).
`return e` stores the (lo, hi) pair into the slot and parks a dummy 0 in
the register; every expression-context call loads the pair immediately
after `CALL_FN` (per-fn slots make recursion and `f() + g()` safe; the
table lives in the GARR plane, so snapshots/rollback/hash chains carry
it). The checker's ret-type inference unifies f64 strictly (f64 mixes
with nothing) and the old "f64 returns are not supported" gate is now an
end-to-end compile+run path.

### Baked-table f64 returns (forge/tables)

Pure f64-returning fns are TABLEABLE: `lilac forge` promotes them (the
cast builtins `f64/f32/fixed/int` are now recognized as pure value
conversions), the TBL1 pack section carries a `(ret_wide, ret_arr,
ret_slot)` trailer, the runtime bake captures each entry's (lo, hi) pair
from `__ret64` after running the REAL fn, and every probe hit rewrites
the same cells (image-identical to the real call — hash-neutral by
construction; the post-bake pass zeroes the slot so install leaves no
residue). End-to-end proof (`demo/table_f64.lila`): mine → pack →
`--tables` replay = 60/60 hash chain MATCH with 120 probe hits,
64 spot-verified re-runs, 0 mismatches. The f64-PARAM skip remains (the
(a0, a1)-keyed probe cannot key half a value).

### The tier flip — f64 fns compile natively

`is_tier1_type(VT::F64)` is now false (`thread<T>` remains the one
Tier-1 type) and `F64Lit` no longer demotes. Consequences, all proven by
the differential gate:

- Both AOT backends lower the whole f64 family (0xA0–0xB0) as calls to
  the bridge's exported softfloat helpers (`lila_f64_add` …
  `lila_f642f32`) — bit-identical to the interpreter BY CONSTRUCTION
  (the same correctly-rounded binary64 routines run in both tiers).
- The AOT path is schema-width-aware everywhere: `LD/ST_GLBL` and
  `LD/ST_ENT` on f64 fields move (lo, hi) pairs through new
  `lila_global_read64/write64`, `lila_ent_field64/set_field64` bridge
  exports, exactly like the interpreter's handlers.
- The six code-level optimizer subsystems now FIRE on f64 code
  (`demo/diff_f64.lila` runs under `optimize: true`): SoA packs the
  8-byte f64 field into the hot register window, ranges never narrows
  f64 (VT::Int-only gates), physics Chebyshev-rewrites a dist() guard in
  an fn that also does f64 math (the checker's f64 dist-arg gate remains
  the hard wall), fsm bakes a bit-plane table whose guards are f64
  compares (1-cell bools), select leaves f64 diamonds structural
  (multi-cell values cannot ride the 1-cell SEL), arena accounts the
  wider rows.
- The LLVM backend's 64-bit split/join patterns (v23.5's wide-array arms
  included) emitted self-referential SSA (`%v = trunc %v`) that clang
  rejects — all copies now use a proper three-value split/join. The C
  backend's f64 snippets were verified against the harness.

### Verification (all green, fresh runs)

- `cargo test --release`: 229 passed / 0 failed (pool-field, return,
  tier-flip, and vec4-gate tests updated/added).
- `bash scripts/build_engine.sh --test`: all engine suites, 358 checks OK.
- `bash scripts/run_diff.sh --all`: PASS 10 FAIL 0 (both backends,
  frame-for-frame bit-identity; diff_f64 now covers pool f64 fields,
  baked-table returns, native f64 math, f64 FSM guards, Chebyshev+f64,
  SoA f64 lanes, f64 psort).
- Record/replay: diff_f64 240/240, mesh_demo 120/120, demo19 120/120 —
  "VERDICT: PASS — deterministic".
- Forge loop with tables (table_f64): 60/60 hash MATCH, 120 hits,
  64 spot-checks, 0 mismatches.

See `docs/SPEC.md` for the v7 wire format and the `__ret64` return ABI.

## What's new in v23.5 (ABI v2 proof, v6 wire, f64 arrays/params)

### AOT ABI v2 — differential proof now runs GREEN on the full corpus

The shared-state ABI (compiled fns receive the LIVE interpreter state —
no per-call mirror copies) is proven frame-for-frame bit-identical
against the pure interpreter on 10 carts x 2 backends (C + LLVM):
`scripts/run_diff.sh --all` (see Verification). Bugs found and fixed by
the proof:

- `runtime/src/lila_aot_bridge.zig` — removed a leftover `std.debug.print`
  ("ook]") firing on EVERY AOT fn invocation; removed `[ldg]`/`[stg]`
  prints on every AOT array access.
- `runtime/src/timetravel.zig` — removed the `[scalars]` print firing on
  every state hash (twice per frame).
- `runtime/src/entity.zig` — removed the `[fstore]` print on every field
  store.
- `compiler/src/opt/cbackend.rs` — OP_GOTO lowered to a phantom
  `lila_goto` helper (never existed): now the machinery fallback, which
  runs the REAL scene-switch handler. OP_COLLIDE_MASK / OP_DIST_NEAR
  lowered to leaf helpers that would have read the EXTRA table at the
  fn-ENTRY pc: now the machinery fallback (iExtra needs the instruction's
  own pc). OP_SWEPT's snippet popped its 8 operands in REVERSE order:
  fixed to VM order with a new exact `lila_swept` bridge helper.
  OP_RAND_MAX read the (unused) operand and pushed WITHOUT popping
  (+1 sp per rand call): now pops the max like the VM.
- `compiler/src/opt/llvm_backend.rs` — same OP_RAND_MAX bug fixed.
- `scripts/lila_aot_diff.c` (+ new `lila_aot_diff_dbg.c` byte-diff
  debugger) — the two-pass harness now RESETS SRAM between passes: the
  battery region survives `lila_init` by design, so pass 2 inherited
  pass 1's final hi-score (demo17's `best = saved(0)` read it — a harness
  artifact that looked like an AOT divergence whose onset moved with the
  pass length).
- `scripts/run_diff.sh` — export-list snapshot instead of per-symbol
  `nm -D` re-invocation (transient short reads flagged real exports as
  phantom); `scripts/build_engine.sh` test/build lines carry the zig 0.16
  `-lc` opt-in.

### File format v6 — baked cold data (mesh import at plane scale)

`mesh name from "file.obj" scale s;` no longer generates one constant
store per cell (3 instructions/cell — hard-capped a mesh at ~150
triangles against the 8192-instruction budget). The quantized Q24.8
cells ride a v6 TRAILER (`[arr_id u16][n_cells u32][cells i32...]` per
entry, count always present) that the loader copies straight into the
GARR plane after the schema tables assign bases, before init() runs —
the exact plane bytes the old path produced, at ZERO instruction cost.
The cap is now the GARR plane itself (32768 cells = ~1819 triangles),
enforced loudly by the loader (`ERR_LIMIT_ARRAYS` covers the combined
budget). Old runtimes reject v6 by version. The v6 wire also carries the
arrays schema's new per-array ELEM-WIDTH byte (see f64 below); v1..v5
carts parse byte-identically. SPEC.md documents v5/v6. New demo:
`demo/mesh_demo.lila` (6-tri pyramid + 720-triangle UV sphere —
impossible under v23.4 — 12,960 baked cells, 23 instructions of code,
120/120 replay hash match).

### f64 arrays and fn params

- ARRAYS: `arr f64[N]` (1-D and 2-D, global and per-entity) — elements
  move TWO cells (lo, hi) in the stack's standard f64 pair order. The
  logical capacity and the mask/mod wrap semantics are unchanged; the
  plane is sized `cap * 4 * width` by the loader from the v6 width byte
  (`c.arr_wide`). VM LD/ST_GARR + LD/ST_EARR are width-aware; every path
  (live, stale handle, wrong kind) drains exactly what was pushed.
  Entity-array row zeroing on respawn is width-aware (`earrRowBytes`).
- PARAMS: `fn f(x: f64 ...)` — 2 cells pushed (lo, hi); the callee's
  frame reserves two adjacent slots (value + hidden high, the same
  convention as f64 locals). int/fixed/f32 args widen through the VM's
  deterministic I2F64 / FIX2F64 / F322F64. The call-site arg window
  widened from 8 to 16 CELLS (`b` operand of CALL_FN now counts cells);
  the checker caps a fn's total arg cells at 16 (max 7 params
  unchanged). The v19 table baker skips f64-param fns (the (a0,a1)-keyed
  probe would key half a value).
- Still gated, loudly: pool fields (32-bit lanes only) and fn RETURNS
  (the ret register is one cell) — the return error now says exactly
  that and suggests globals/entity fields/array cells.
- New proof cart `demo/diff_f64.lila`: f64 array fill/arithmetic, f64
  params with all three widenings, deterministic casts — bit-identical
  interp-vs-C-vs-LLVM on the differential harness and 240/240 replay
  hash match.

### Verification (v23.5)

```sh
cd compiler && cargo test --release        # 226 passed
bash scripts/build_engine.sh --test        # all 17 engine suites (358 checks)
bash scripts/run_diff.sh --all             # 10 carts x {C,LLVM}: bit-identical
# record/replay (determinism):
runtime/src/runner demo/mesh_demo.libyte --frames 120 --record /tmp/m.lir
runtime/src/runner demo/mesh_demo.libyte --frames 120 --replay /tmp/m.lir
runtime/src/runner demo/diff_f64.libyte --frames 240 --record /tmp/f.lir
runtime/src/runner demo/diff_f64.libyte --frames 240 --replay /tmp/f.lir
runtime/src/runner demo/demo19.libyte  --frames 120 --record /tmp/d.lir
runtime/src/runner demo/demo19.libyte  --frames 120 --replay /tmp/d.lir
```

## What's new (vs the original v23)

### New files

**Compiler** (`compiler/src/`):
- `opt/tier.rs` — tier purity fixpoint (subsystem 0). Classifies every
  fn as Tier-0 (provably pure) or Tier-1 (touches heap/threads/
  exceptions/host-callbacks). Monotone fixpoint, same shape as the
  existing draw-fn purity proof. 8 unit tests.
- `opt/cbackend.rs` — C backend (`lilac aot`). Lowers Tier-0-pure fns
  to C source. All 153 opcodes lowered. 4 unit tests.
- `opt/llvm_backend.rs` — LLVM IR backend (`lilac aot-llvm`). Lowers
  Tier-0-pure fns to textual LLVM IR. Verified with llvmlite (parse +
  verify + MCJIT compile). 2 unit tests.

**Runtime** (`runtime/src/`):
- `lila_aot_runtime.h` — C-side LilaState struct + ~100 runtime
  function declarations (the AOT C output includes this).
- `lila_aot_bridge.zig` — Zig-side `export fn` wrappers for every
  runtime helper + the runtime globals (`lila_code`, `lila_pool`, etc.).
- `lila_debug.zig` — breakpoint registry + variable inspection +
  Chrome tracing event buffer (Step 6).

**Demo** (`demo/`):
- `test_f64_tier1.lila` — proves the f64 type works end-to-end.

### Modified files

**Tier purity + gates** (Steps 0-1):
- `opt/mod.rs` — added `pub mod tier`, `pub mod cbackend`, `pub mod
  llvm_backend`; `tier_purity` field on OptReport; print line.
- `opt/ranges.rs` — gate: skip Tier-1 fns in bit-width synthesis.
- `opt/soa.rs` — gate: skip Tier-1 fns in access-density SoA repack.
- `opt/select.rs` — gate: skip Tier-1 fns in SEL superoptimization.
- `opt/physics.rs` — gate: skip Tier-1 fns in collision rewrite.
- `opt/arena.rs` — gate: skip Tier-1 fns in spawn budget + parallel
  groups proof.
- `opt/fsm.rs` — gate: skip Tier-1 fns in FSM bit-plane synthesis.
- `checker/mod.rs` — added `tier_purity_ctx: Option<TierPurityReport>`
  on Ctx.

**f64 type** (Step 2):
- `ast.rs` — `Ty::F64` variant + `Expr::F64Lit(u64)` variant.
- `lexer.rs` — `Tok::F64(u64)` token; `d` suffix lexing.
- `parser.rs` — `f64` type annotation; `Tok::F64(bits)` → `Expr::F64Lit`.
- `checker/mod.rs` — `VT::F64` in arr_elem_vt, pool fields, fn params.
- `checker/layout.rs` — `Ty::F64` → 64-bit field layout.
- `checker/expr.rs` — `Expr::F64Lit` → `VT::F64`.
- `codegen.rs` — `Expr::F64Lit` emits two-cell push (low + high 32 bits).

**SIMD vec4 types** (Step 5):
- `ast.rs` — `Ty::Vec4Fixed`, `Ty::Vec4U8`.
- `parser.rs` — `vec4fixed` / `vec4u8` type annotations.
- `checker/mod.rs` — `VT::Vec4Fixed`, `VT::Vec4U8` in all 3 sites.
- `checker/layout.rs` — vec4 field layouts (128-bit, 32-bit).
- `opt/tier.rs` — `is_tier1_type` returns false for vec4 (Tier-0).
- `codegen.rs` — 7 new opcodes `0xB1-0xB7` (vec4f add/sub/mul/dot,
  vec4u add/pack/unpack).
- `opt/cbackend.rs` — C lowering for all 7 vec4 opcodes.
- `opt/select.rs` — vec4 in the value_class None arm.

**Debugger/profiler bridge** (Step 6):
- `runtime/src/lila_debug.zig` — new file (breakpoints, inspection,
  tracing).
- `runtime/src/lila_c.zig` — 11 new C ABI exports.

**Threads** (Step 7):
- `ast.rs` — `Ty::Thread(String)`.
- `parser.rs` — `thread<FnName>` type annotation.
- `checker/mod.rs` — `VT::Thread(usize)`; resolution in param site.
- `checker/layout.rs` — `Ty::Thread` → 32-bit handle.
- `opt/tier.rs` — `is_tier1_type(VT::Thread(_))` returns true.
- `opt/select.rs` — Thread in the value_class None arm.

**Exceptions** (Step 8):
- `ast.rs` — `Stmt::TryCatch { body, catch_var, catch_body }` and
  `Stmt::Throw(Expr)`.
- `opt/tier.rs` — walk_stmts_for_tier1 detects TryCatch + Throw
  (demotes the fn to Tier-1); walk_calls recurses into try/catch bodies.
- `checker/stmt.rs` — check_stmt validates TryCatch + Throw.
- `codegen.rs` — gen_stmt emits TryCatch (body + catch_body inline) +
  Throw (evaluate expr).
- `opt/arena.rs` — collect_rw + RwAnalyzer handle TryCatch + Throw.

**C backend opcode lowering** (Part 1):
- `opt/cbackend.rs` — extended from 50 to 153 opcodes (all of them).
  Engine services (spawn/kill/draw/audio/3D/physics/FSM/pools/dicts/
  arrays/queues/stacks/noise/f32) all lowered to runtime helper calls.

**Runtime bridge** (Part 2):
- `runtime/src/lila_aot_runtime.h` — new file.
- `runtime/src/lila_aot_bridge.zig` — new file.
- `opt/cbackend.rs` — header now `#include "lila_aot_runtime.h"`; fn
  names suffixed with fn_idx for uniqueness.

**softfloat.zig binary64** (Part 3):
- `runtime/src/softfloat.zig` — extended from 604 to 872 lines. Added
  `F64` type + `f64_add/sub/mul/div/sqrt/eq/ne/lt/gt/le/ge/i2f64/
  f642i/fix2f64/f642fix` (all correctly rounded, round-to-nearest-even,
  subnormals exact, canonical NaN).
- `codegen.rs` — 17 new f64 opcodes `0xA0-0xB0`.

**LLVM IR backend** (Part 4):
- `opt/llvm_backend.rs` — new file.
- `main.rs` — `lilac aot-llvm` CLI verb + `aot_llvm_verb()` function.

## Build

```sh
cd compiler && cargo build --release
# -> target/release/lilac
```

## Usage

```sh
# Build a .libyte cartridge (unchanged from v23)
./lilac build game.lila -o game.libyte

# AOT-compile Tier-0 fns to C
./lilac aot game.lila -o out/
cc -O2 -c out/lila_aot.c -o lila_aot.o

# AOT-compile Tier-0 fns to LLVM IR
./lilac aot-llvm game.lila -o out/
clang -O2 -c out/lila_aot.ll -o lila_aot.o

# Emit pointer-overlay bridges (Unity/Unreal) — unchanged from v23
./lilac build game.lila -o game.libyte --emit-bridges bridges/
```

## Verification

- 202 tests pass (`cargo test --release`)
- Byte-identical output for micro/demo17/showcase (SHA-256 verified)
- f64 type works end-to-end (`demo/test_f64_tier1.lila` compiles)
- LLVM IR parses + verifies + MCJIT-compiles (llvmlite)

See `/home/z/my-project/download/LILA_v23_Tier_Purity_Implementation.md`
for the full implementation summary.

## What's new in v23.7 part 2 — the Task 13 completion + BOTH remaining by-design gates lifted

Task 13 (the AOT performance milestone) finished, and the two gates the
roadmap still carried — **vec4 pool fields** and **Gate C (f64 params in
table promotion)** — are now lifted, proven, and regression-pinned.

### Task 13 completed (M1-M5)

- **M1 lane-wise `V4F_DIV`** (0xBF): the scalar divF contract per lane
  (0 divisor soft-lands to 0), inline-guarded in C, bridge-called in LLVM
  (an IR select cannot guard an sdiv). Every lane bit-exact by
  construction.
- **M2 whole-vector entity/global field stores**: a vec4fixed field is
  FOUR 32-bit lane planes at off + 0/32/64/96 with the field start
  128-bit-aligned; LD/ST_GLBL + LD/ST_ENT dispatch on schema tag 7 before
  the f64 width test; the AOT backends move whole vectors through the
  never-null row-pointer helpers (`lila_ent_row_ptr` / `lila_global_row_ptr`
  — a stale access yields a per-thread zeroed scratch, so the generated
  code is branch-free). The checker lifts whole-vector Set/+=/-=/*=/= for
  entity and global fields; vec4 LOCALS and PARAMS stay gated loudly.
- **M3 native inline pool addressing**: the pool surface (LEN/LD/ST/LD64/
  ST64/REM) lowers to direct bridge helpers with the handle already
  dereferenced — the interpreter fallback for the entire pool surface is
  gone from both AOT backends.
- **M4 the fused push+init fast path**: `PL_PUSH` with an all-listed init
  block skips the defaults pass and the listed-bitmask scan outright; the
  bridge's `lila_pl_push` routes through the REAL handler, so the
  interpreter and the AOT path share the fast path bit-for-bit.
- **M5 true-SIMD vec4 math**: V4F_ADD/SUB lower to one `paddd`/`psubd`
  (C: `_mm_add_epi32` over the contiguous stack cells; LLVM: `<4 x i32>`
  add/sub) — wrapping i32 lanes match the VM's +%/-% exactly. The MUL/DOT
  forms were fixed to the VM's i64-accumulate semantics (the old i32
  forms hit signed-overflow UB under gcc -O2 and diverged on large Q24.8
  products).
- **The dense row stride doubled**: `DENSE_TYPE_STRIDE` 16384 -> 32768 and
  the cold stride 4096 -> 8192 (a vec4fixed field is 16B on its own, so an
  ordinary entity needs a 64B row budget). All access is symbolic; the
  memory-map pin test documents the shift in the v6 coldgen tradition.
  The map still fits the 2MB default profile (pool plane 88KB, comptime
  proofs intact).
- **The select subsystem's diamond rewrite reaches class 4**: with
  whole-vector stores live, a vec4fixed if-diamond
  (`if (c) { p.pos = A; } else { p.pos = B; }`) rewrites to the branchless
  4-cell `SEL_W` (the vec4 value builtins — v4f/v4fadd/v4fsub/v4fmul and
  the soft-landing v4fdiv — are the purity gate's one call carve-out; the
  lazy ternary keeps its branchy form by design).
- `demo/diff_vec4.lila` joins the differential gate as cart #11: whole-
  vector stores (entity + global + pool), the class-4 diamond rewrite,
  v4fdiv with a zero-lane soft-land, large-product MUL/DOT, the fused
  pool push, and pool field addressing — all through both AOT backends.

### Gate 1 — vec4fixed POOL fields (wire v10)

The old gate's stated reason ("host overlay generators have no multi-lane
pool schema") was stale — the interop overlay covers entity types only;
pools never had a host lane schema. A vec4fixed pool field is now FOUR
cell planes (schema tag 7, width derived from the tag): `PL_LD4` (0xC0) /
`PL_ST4` (0xC1) move the lanes whole-vector, `PL_PUSH` drains four cells
per vec4 field in the init walk, `PL_REM` swaps width-aware (a scalar
field never touches its neighbors' bytes), and `psort` rejects a vec4 key
loudly. ANY cart with a vec4 pool field or either opcode forces wire v10;
pre-v10 runtimes reject the header loudly. `vec4u8` pool fields remain
gated (no whole-vector packed-u8 pool op).

### Gate C — f64 params in table promotion (list-domain tables)

An f64 param is two stack cells with no dense integer domain — the old
probe keyed half a value, so the forge skipped such fns. Now the miner
records the distinct observed arg-cell windows per fn (MINE v2 trailer),
the forge emits a LIST-domain table (keys sorted cell-wise, binary-
searched bit-exactly by the probe), and the bake runs the REAL fn over
each observed window — f64 params compose with the `__ret64` f64-return
channel on one table. A value the corpus never showed takes the real call
(always sound); the spot-verify guards every table. End-to-end proof on
`demo/table_f64.lila` (`pulse(k: f64)`, four observed constants):
2 active tables, 1800 hits / 0 misses / 128 spot-checks / 0 mismatches,
hash chain 600/600 MATCH — image-identical to the no-tables run.

### Verification summary

- `cargo test --release`: 236 passed / 0 failed (3 new Gate C plan tests,
  the vec4-pool pin rewritten to the lifted contract).
- `bash scripts/build_engine.sh --test`: all engine suites pass (the
  loader version-mutation pin now targets v11).
- `bash scripts/run_diff.sh --all`: PASS 11 FAIL 0 — diff_vec4 exercises
  every new surface through both AOT backends bit-identically.
- Record/replay: diff_vec4 + diff_f64 VERDICT: PASS — deterministic.
- Forge with tables (table_f64, Gate C): hash chain 600/600 MATCH,
  2 active tables, 1800 probe hits / 0 misses / 128 spot-checks / 0
  mismatches.

### 2026-12-15 — v1.0 S2 deliberate golden-corpus change

`demo/phys3d.lila` gained the S2 wheel visual link (a `carstep()` helper, four
wheel bodies after the static world, and four wheel marker rows in `draw()`).
This is a deliberate cart change, and `demo/phys3d_capsule_roll.lila` is a new
demo cart, so `goldens_v23.14.sha256` was updated by
`scripts/freeze_goldens.sh --update` (124 files: the changed `demo/phys3d.lila`
line and the new demo entry). No state hash and no snapshot hash was
re-recorded: `test_state_gate.sh` remains 90/90 + 9/9 and
`runtime/state_golden.txt` / `runtime/snapshot_golden.txt` are unchanged.

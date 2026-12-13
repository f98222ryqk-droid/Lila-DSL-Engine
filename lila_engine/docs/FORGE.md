# FORGE — the whole-game optimizer (v18)

```
      source (.lila)     art (.qoi/.bmp/.ppm/.obj/.gltf/.glb/.wav)  playtests (.lir)
           │                        │                           │
           ▼                        ▼                           ▼
   ┌──────────────────────────  F O R G E  ───────────────────────────┐
   │  ANALYZE   exact facts: unique colors, alpha classes, block       │
   │            self-similarity, usage sizes from the DRAW CALLS,      │
   │            weldable verts, loop candidates, input coverage         │
   │  DECIDE    per-resource decision trees, steered by the platform    │
   │            card (desktop / mobile / cloud_min)                    │
   │  VERIFY    every lossy step round-trips; residual MEASURED and     │
   │            printed; over budget -> automatic demotion              │
   │  EMIT      game.forgepack (binary sections)                        │
   │            game.lilamanifest (JSON decisions lockfile, sha256)     │
   └───────────────────────────────────────────────────────────────────┘
           │                                        │
           ▼                                        ▼
   .libyte (UNCHANGED, byte-identical)     Unity / Unreal importers
   hash chains bit-identical forever       (token interpretation layer)
```

FORGE is `optimizer.rs` grown up. The v17 tree (`opt/`) optimized the
*simulation program* — bit widths, SoA rows, physics rewrites, FSM bit
planes, audio fits, SDF shaders. FORGE keeps every one of those passes
(the cartridge build is untouched, byte-identical, `optimize: true` games
included) and adds the missing half of the world: **assets, usage, corpus,
and the host renderer**. Its job is not "make code faster". Its job is
**make the game cheaper** — measured in sim cycles, VRAM bytes, draw
calls, disk, and load time, with every decision printed, verified, and
pinned.

## The three laws (inherited, not invented)

1. **Measure, never assume.** Every lossy transform round-trips through
   its own decoder and the residual is printed (audio residual %, texture
   max/mean channel delta, mesh position error in world units and pixels
   at usage distance, octahedral normal degrees, ADPCM SNR dB). Over the
   platform card's budget → automatic demotion to the next format. A bad
   fit is a loud build diagnostic, never a silent surprise.
2. **The cartridge never changes.** FORGE emits side-car artifacts only
   (`game.lilamanifest` + `game.forgepack`). `demo17.lila` builds
   bit-identical before and after v18 (sha256 `5424de1f…`), and every
   legacy hash chain replays unchanged. Presentation is the host's
   business; determinism is ours.
3. **The manifest is the lockfile.** Decisions are data — hash-stamped
   (`libyte_sha256`, `forgepack_sha256`, corpus digest), diffable,
   reviewable. Rebuilds are reproducible; a "sealed" build can prove
   which playtests its decisions were made against.

## The whole-game superpower: usage mining

An importer sees a PNG. FORGE sees **"a PNG that this code draws at
scale 2.0 from these three call sites, on a 512×512 screen"** — because
it reads the same AST that draws it (`forge/logic.rs`):

- every `draw(#x, …, scale)` literal → per-sprite scale ceiling
- every particle emitter → travel span (speed × life)
- the declared screen/world dims → the hard ceiling

Textures are then **usage-clamped before any other decision** — a
1024px source drawn at 64px ships as 64px. *The resolution IS the
compression.* No other asset pipeline can do this, because no other
pipeline knows how the asset is used.

## Resource classes

| class | analyzer facts | decisions (in order, first that VERIFIES wins) | emitted |
|---|---|---|---|
| texture (`img.rs`, `texture.rs`) | exact uniques, alpha class, grayscale, 8×8 block self-similarity, gradient score | procedural gradient (4 texels + GPU bilinear) → R8/A8 → palette 1/2/4/8bpp → host-block (bc7/astc) → RGB565 → RGBA32 | packed indices + shared palette banks + SDF bake + normal bake + atlas slots |
| mesh (`mesh.rs`, `gltf.rs`) | weld duplicates, bbox, quant error at usage distance, ACMR | i16 positions + octahedral i8 normals + u16 UVs (12 B/vert) with **px-at-distance budgets** | FGM1: 12B/vert packed, vertex-cache reordered, meshlets (64v/124t, bounds), LOD ladder (cluster merges) |
| audio (`audio.rs`) | loop candidate (envelope autocorrelation), lead/tail silence, DC | synth fit (O(1) voice, residual ≤ card) → IMA ADPCM 4:1 (SNR ≥ card) → raw PCM16 (flagged) | synth params (in-cartridge, zero bytes) or ADPCM bank + loop facts |
| corpus (`corpus.rs`) | input coverage, distinct masks, movie lengths, digest | (planning input for budgets) | corpus digest pinned in the manifest |
| logic (`logic.rs`) | pure-fn table candidates (side-effect scan + narrow int domains), entity mix | **report-only in v18** — table promotion emission is planned (code-gen stays untouched) | candidates list, usage bounds |

**v46 — the second mesh door.** A mesh enters through Wavefront OBJ text
(v23.2, unchanged) OR glTF 2.0 core profile (v46, P26.2): `.gltf` (JSON
+ external or data-URI buffers) and `.glb` (the binary container).
`forge/gltf.rs` is a hand-written, zero-dependency importer (a strict
minimal JSON reader, base64, the GLB chunk walk, accessor/bufferView
decode with interleave strides honored) that produces GEOMETRY ONLY
(f32 positions, normals, one UV set, u8/u16/u32 indices) and feeds
the weld/quantize/reorder/meshlet/LOD chain above UNCHANGED — the
downstream has never seen a filename. The two-door proof: identical
geometry through both doors forges BYTE-IDENTICAL FGM1 (the committed
fixture `demo/forge_mesh/lattice.{obj,gltf,bin,glb}` — a 512-tri
integer height field — builds byte-identical carts AND forges three
byte-identical MESH sections in one run, `scripts/v46_negtest.sh`).
Position-only files synthesize the same flat per-triangle normals on
either door (`mesh.rs::synthesize_flat_normals`). The loud contract:
sparse accessors, KHR extensionsRequired,
integer-typed attributes, strided indices, non-triangle modes,
multi-mesh files without a `#mesh-name` selector (v58 — see below),
and every OOB/lie/truncation
error fires a NAMED build diagnostic — dropped materials/COLOR_0 ride
the build notes instead (the manifest decides rendering). FBX is out
of the plan by the audit's rule (glTF won the format war; write the
importer, don't vendor the graph).

**v58 — the `#mesh-name` selector.** A declared mesh path — the
mapping's `mesh Wing = ship.glb#wing` exactly as the DSL's
`mesh wing from "ship.glb#wing"` — may carry a `#<name>` fragment
(the glTF URI-fragment convention riding the path string; the split
happens before the file read and the door dispatch, so the extension
and content sniff see the CLEAN path). The forge door lands the
SELECTED mesh through the identical decode: the selection is a view,
not a transform. Each landed selection rides the build log as its
headline note (`'wing' selected by #mesh-name (1 of 3 meshes in this
file)`) — the review channel the forge door already speaks. The loud
contract (all through this door too): a no-selector multi-mesh file
fires listing the meshes (unnamed as `#N`), a no-match selector fires
the same list, two same-named matches fire (glTF names are not
unique), the malformed-selector class (empty / double `#` / no file
part) fires at the split, and a selector on the OBJ door fires
(`demo/forge_multi/ship.{gltf,glb}` is the committed fixture — two
MESH sections forged from the ONE file, `scripts/v58_negtest.sh`).

**v47 — the skinned door, and where it did NOT land.** Skins now
import — but through the CARTRIDGE door (`mesh arm from "rig.glb"` in
the DSL; four baked rig arrays posed by the v12 vocabulary —
LANGUAGE.md's skinned form carries the contract). The FGM1 door stays
STATIC by design: a VALID skin reaching it fires the named
static-mesh contract ("the FGM1 forge door imports STATIC meshes…")
pointing at the cartridge path, because the Unity/Unreal importers
read geometry only and a silent rig drop would be the exact class the
loud contract exists to prevent. **v57: morph targets landed through
the CARTRIDGE door** — the glTF door accepts `targets` (POSITION
deltas) + `weights` and lands per-target delta arrays + the ONE mw
row (the v47/v48 doctrine's third instance; LANGUAGE.md's morph form
carries the contract); the FGM1 forge door stays STATIC — a VALID
morph file reaching it fires the named static-mesh contract pointing
at the cartridge path, the skin door's twin — and a morph `weights`
animation channel still fires by name (the weights-channel door is
the named follow-up). `scripts/v57_negtest.sh` fires the whole morph
battery (17 fires, 13 gates) against the committed
`demo/forge_morph` fixture.

**v61 — the skinned FGM1 door OPENS.** The v47 retirement: a skinned
glTF through the forge door (`mesh Rig = rig.glb`) no longer fires —
it lands TWO sections at the SAME ordinal. MESH#i stays the bind-pose
FGM1 exactly as v46-v60 knew it (the weld key's influence component is
a constant when no skin rides, so static files forge byte-identically —
the v46 three-door regen re-proves it every run). RIG1#i is the rig:
parents-first slots (i32 parents, -1 = the chain leaves the skin),
column-major IBMs (cell-for-cell the LILA m4 order AND Unity's
Matrix4x4 — no transpose anywhere), rest TRS, and the per-vertex
influence rows in PACKED order — 12 B/v: 4 u8 joint slots + 4 u16
Q0.8-of-256 weight cells, every row summing to 256 EXACT
(`quant_weights_q8`, the cartridge landing's own law — one function,
two doors; a rigid 1.0 bind lands cell 256, which is exactly why the
cells are u16). THE WELD LAW: the influence joins the weld key — two
verts sharing pos/normal/uv but carrying different influences must NOT
weld (a weld would silently drop one influence set); each row appends
at the same branch point as its 12 B packed vert, so the streams are
index-aligned BY CONSTRUCTION and every reader checks the cross-section
law (RIG1.vertCount == MESH.vertCount) loudly. THE LOUD CONTRACT:
morphs through the forge door still fire wholesale (the v57 law
verbatim); a skinned file's animation CLIPS drop with a note naming
the cartridge door as the clip consumer (the materials doctrine — the
rig lands, the clips ride the rig's own door). THE RUNG'S FIND: the
v48 IBM permutation applied remap where it needed remap's INVERSE —
correct only for involution reorders (the historical reorder tests
were 2-swaps, so the wrong direction passed by coincidence); the
fixture's deliberate 3-cycle (a skin whose joints array is not
parents-first, e.g. [child, root, mid]) caught it, and BOTH doors
consume the one fixed array. The runtime keeps ZERO ENGINE BYTES: the
pak loader parses MESH regions only, so RIG1 rides as a sealed +
sha256-locked region served RAW by `lila_pak_region/_ptr` (lila.h
documents the layout; the Unity importer's `DecodeRig` is the
reference host decoder — boneWeights + bindposes fold straight into
the Mesh). The committed fixture `demo/forge_skinrig` (a 3-joint chain
with the 3-cycle joints listing, rigid binds, thirds, the two-container
proof) is proven by `scripts/rig_probe.c` (64 checks through the SDK's
raw region API), `scripts/probe_rig_calc.py` (the pure-Python
three-way walk), +20 wasm_abi pins, and `scripts/v61_negtest.sh`
(FIRE 4 / GATES+GREEN 14, incl. the weld law end-to-end and the v47
pin move — the retired fire's own battery now carries the landing
gate).

**v62 — the per-mesh skin (multi-mesh SKINNED selection).** The
v47-v61 ONE-skin-per-file cap and the "only skin 0" pin retire: a
mesh's own `skin` member resolves ITS skin, so a MULTI-skin file is
legal exactly through the `#mesh-name` selection the door already
speaks (v58/v59) — `mesh Arm = file.glb#arm` + `mesh Leg =
file.glb#leg` lands TWO rigs (MESH#0 + RIG1#0 + MESH#1 + RIG1#1) from
ONE file, each selection resolving its own skin, in both doors (the
DSL `mesh x from "file.glb#arm"` speaks the same law — one shared
loader, one change). THE SKIN INDEX IS RESOLUTION-ONLY: it appears
nowhere in the landed bytes — the alone-twin proof (`#arm` from the
multi file == the mesh exported alone, MESH region AND RIG1 region
byte-for-byte, the skin renumbered to 0 in the twin) and the emergent
cross-check (the fixture's 'arm' carries v61 rigstrip's exact geometry
+ skin content, and its regions are byte-identical to v61's committed
pack) both pin it. THE MIXED-FILE LAW: a mesh with NO `skin` member in
a multi-mesh file that carries skins is a deliberate STATIC prop (the
prop beside the rigs) — it lands static with a note naming the law;
the single-mesh class keeps the v47 lost-binding fire verbatim (a lone
mesh beside unbound skins is the dropped-binding signature). THE LOUD
CONTRACT: the multi-skin class's own fires keep biting by name — a
`skin` index out of range, and every per-skin validation names the
RESOLVED skin (`skin 1: no 'inverseBindMatrices'` — the label law),
never a hardcoded "skin 0". The review channel: each landed selection
carries its note — `'arm' selected by #mesh-name (1 of 3 meshes in
this file)` then `the rig is skin 1 of 2 in this file (the mesh's own
'skin' member resolves it — the per-mesh skin law)` — the headline
pair when a file offers several rigs. Zero engine bytes, zero host C
bytes, zero wire changes (the pak loader's region skipping already
serves any number of RIG1 regions). The committed fixture
`demo/forge_multirig` (THREE meshes — 'arm' rigs skin 1 with the v61
3-cycle, 'leg' rigs skin 0 as a 1-joint rig with a DISTINCT
translation IBM, 'prop' declares none; plus the `arm_alone.gltf` twin)
is proven by `scripts/multirig_probe.c` (102 checks through the SDK's
raw region API — the 5-region table, the pairing law at BOTH ordinals,
both cross-section laws, the tamper refusal on the SECOND rig), +23
wasm_abi pins (209 total), and `scripts/v62_negtest.sh` (FIRE 3 /
GATES+GREEN 15, incl. the v47 + v61 pin moves — both retired-fire
batteries now drive the range check — and the mixed-file gate
end-to-end).

**v63 — the typed rig views (the decoded-views backlog item closed).**
The engine's pak loader no longer stops at MESH regions: RIG1 is
PARSED and VALIDATED at load, exactly like the FGM1 half, and served
as TYPED VIEWS zero-copy into the host's borrowed buffer — `lila_pak_
rig_count / rig_region / rig_mesh / mesh_rig / rig_joint_count /
rig_vert_count / rig_parents / rig_ibms / rig_rest_tr / rig_rest_rq /
rig_influences` (C ABI 7 additive; the wasm twin mirrors with LINEAR
addresses). The READER'S HALF of the RIG1 contract (emit_rig is the
writer's), checked shallow first: magic; joint_count in 1..=256 (the
u8 slot space is a FORMAT law, not a profile); THE PAIRING LAW —
RIG1#t completes exactly one MESH#t, joined BY TAG INDEX (never TOC
position — a crafted out-of-order TOC cannot confuse it), with the
unpaired, duplicated-rig, and ambiguous duplicated-mesh faces all
firing -31; the extent lands EXACTLY on the region end; THE
CROSS-SECTION LAW (vert_count == the paired MESH's own, -32); parents
in [-1, joint_count) and PARENTS-FIRST (the writer's reorder law,
-33); every IBM / rest TR / rest RQ cell finite (-36 — a NaN poisons
every downstream transform chain); every influence joint slot <
joint_count (-34); every influence row summing to 256 EXACT (the
quant law's reader face, -35). A STATIC mesh is not an error:
`lila_pak_mesh_rig` serves -1 (the mixed-file law's runtime face —
the same "no answer" -1 the mesh queries serve for not-loaded/OOB);
a static-only pak keeps its exact pre-v63 behavior (the additive
claim, pinned on the v49 fixture). The 12B influence row is
`LilaPakInfluence` (extern struct, byte-for-byte). The weights->
transforms decode stays a HOST concern (the manifest doctrine): the
engine serves verified views, the host skins. Zero wire changes, zero
compiler bytes; engine version 27 -> 28; the runtime wasm twin
rebuilt + recommitted carrying v63 (the compiler twin UNTOUCHED).
Proven by the engine suite `test_rig.zig` (the 35th — the committed
multirig fixture cross-producer, the static case, the toy views, the
coherent-lie battery with digests recomputed, the name ledger),
`scripts/rigview_probe.c` (54 C SDK checks — the join both ways, THE
ZERO-COPY IDENTITY: every typed pointer IS the region's own bytes at
the layout's offset, the chassis + influence rows, the static case,
the reload/clear/tamper contract, the version pins), +32 wasm_abi
pins (241 total, incl. the coherent pairing lie firing -31 BY NAME
through the wasm twin), and `scripts/v63_negtest.sh` (FIRE 15 /
GATES+GREEN 16 — the fixture regen, the 15 coherent-lie fires through
the C ABI, the raw-surface probes unchanged, the v54/v55/v56 engine
pin moves 27 -> 28, the v61/v62 re-runs, and the v46/v48/v49 missed-
pin moves: v61's needle move had missed v46's and v48's twin rows and
the v49 wasm_abi count pin had drifted since v60 — the standing
batteries re-run green on the moved pins).

**v49 — the sealed pack (P26.1: .lilapak).** The forge's outputs used
to ship as TWO LOOSE FILES whose integrity lived in a JSON field hosts
were trusted to check. Now `lilac forge` writes a THIRD: `game.lilapak`
— ONE self-describing container (LPAK1) holding the manifest itself as
region 0 (tag `LMAN`) plus every forgepack section as a region in
directory order, **byte-identical payloads** (one forge, one set of
section bytes, two container doors — the two-door doctrine applied to
containers). The lock chain, three links, every one digest-checked at
load: the TOC bytes are sha256-locked by the header, every region's
bytes by its TOC row, and the manifest pins the cartridge's own
`libyte_sha256` (the pairing). Region offsets are 16-byte aligned so a
host can hand the whole file to a GPU uploader or mmap it and slice
regions without copies. **The engine is the consumer** (`lila_pak_*`
C ABI 7 / wasm ABI 6): `lila_pak_load` verifies the whole chain plus
the FGM1 mesh contract once, then serves ZERO-COPY views into the
host's borrowed buffer — meshlet tables byte-for-byte, LOD ladders
repacked, the bbox for the dequant recipe (`pos = bb_min + q/32767 *
bb_extent`). Every lie fires a NAMED code (36 of them by v63 —
`lila_pak_error_name`; the RIG1 reader's nine joined at v63),
a failed load installs nothing, and a cart
load clears the plane (the texmap rule). The committed fixture
`demo/forge_pak` (the lattice + the LOD-carrying beads field + the
atlas family) is proven by `scripts/pakprobe.c` (71 checks against the
committed `.so`) and `scripts/v49_negtest.sh` (21 fires by name,
digest-resealed so the DEEP checks are the ones proven).

**v50 — the pack's first renderer (the P26.3 on-ramp).** The v49
consumer surface is now WALKED by a real GPU: the wgpu host's
`--probe-pak` leg (gate 8 of `verify_gpu.sh`) dlopens the engine,
`lila_pak_load`s the committed `demo/forge_pak/game.lilapak` out of a
16-aligned host buffer, dequantizes both meshes through
`lila_pak_mesh_bbox` (the recipe stays the host's business — the
manifest doctrine), and renders them DEPTH-TESTED on a dedicated
512x512 target. The INDEX buffers upload straight off the engine's
borrowed views (no host-side copy — the alignment law is what makes
the borrow sound); the color oracle is the 7-value height ladder both
fixtures quantize to, carried per-triangle (the llvmpipe flat-
interpolation trap is documented in the leg — the route-around is the
exploded stream, all three verts carrying the tri's value). The proof
is a THREE-WAY pin: `scripts/probe_pak_calc.py` (an independent
pure-Python walk of the committed file) derives the banked table, the
leg re-derives it live from the engine's views in f64, and the GPU
pixels must match both — covering-tri ordinals included. The
discipline red lines run through the renderer chair: a misaligned
buffer fires -27 BY NAME, a tampered payload -8 BY NAME, a failed load
installs NOTHING, a cart load clears the plane, and (end-to-end, in
the gate) a tampered pak file makes the whole PROCESS exit nonzero by
name — the renderer never draws unverified bytes.

**v51 — the pak's texture + LOD consumer legs (the named pak
follow-ups).** Both halves run through the SAME ABI (zero engine
bytes): the manifest's mesh render block now carries a `tex` binding
(the assets mapping `mesh Quilt = quilt.obj tex #tex0` — a
sprite-bound atlas texture, the only kind with an ATLS rect; anything
else fires a named build error, and bare-path mappings parse
byte-identically so the v49 fixture is unmoved), and the committed
fixture `demo/forge_quilt` (the quilt: a 16x16-cell dyadic field with
UVs putting every cell center on a texel center, plus a REAL 5-level
LOD ladder; `gen_v51_fixture_pak.py --check` pins the regen) feeds the
wgpu host's `--probe-pak2` leg (gate 9). THE TEXTURED RENDER: the host
reads the binding, the ATLS row, and the ATL1 page THROUGH THE
ENGINE'S REGION VIEWS, uploads the page straight off the borrowed view
(the 8B w/h header rides the layout offset; the page's own width keeps
bytes_per_row 256-aligned), and samples NEAREST through the rect
transform — the quilt's quarter-texel margins make the 15 probes
TEXEL-EXACT, with the quadrant-boundary cells as the off-by-one pins;
a full-image impossible-color scan guards every pass. THE LOD
SELECTION: the ladder is a merge LOG (each level's ids are THE
MESHLETS TO DRAW — "0 levels = full detail"); the per-level pass draws
every level's ranges with cell-by-cell coverage pins, and the
selection pass runs the documented host policy — err_px = max_error *
2*S at camera scale S, draw the FIRST level fitting the card's 4px
budget, else full (near -> LOD0 with real holes, mid -> the terminal
cluster, far -> the fallback). The merge log's errors are NOT
monotone (each is its own merge's bound growth), so mid levels are
unreachable by any budget walk on this fixture — the per-level pass
carries them, and simplified geometry that GENERATES coarser triangles
(error-bounded decimation) stays the named follow-up. The proof is the
v50 THREE-WAY pin extended: `scripts/probe_pak2_calc.py` derives the
banked tables (the ladder's ids + max_error bits included), the leg
re-derives them live from the engine's views, and the GPU must match
both; the red lines run through the textured chair (a tampered ATL1
payload fires -8 BY NAME — the renderer never samples unverified
texels).

**v59 — the multi-mesh pak (the v52-noted class closed: multi-mesh
files through the PAK door's gate legs).** ONE glTF file carrying
THREE meshes — `lid` (an 8x8-cell grid, one texel per cell), `box`
(a 4x4-cell grid sampling texels 1..4), and one UNNAMED fin
(unselectable: names are the only address) — lands TWO
`#mesh-name`-selected MESH regions in ONE sealed pak (`mesh Lid =
crate.glb#lid tex #tex0` + `mesh Box = crate.glb#box tex #tex0`): the
file's third mesh is FILTERED OUT (the non-vacuity both gate legs pin
as `mesh_count == 2` while the file carries 3). The committed fixture
`demo/forge_multipak` (`gen_v59_fixture_multipak.py --check` pins the
regen byte-exact; `probe_pak3_calc.py` is the file-side derivation
instrument — it parses the pak AND the source .glb in pure Python) is
consumed by BOTH pak-door gate-leg families: the wgpu host's
`--probe-pak3` leg (gate 10: both meshes together DEPTH-TESTED — the
near box wins the center square over the far lid drawn SECOND, so a
broken depth test paints the far mesh and the overlap probes fail;
13 probes carrying covering-tri ordinals over the FGM1's own
meshlet-reordered index stream + the box-region leak scan — and each
mesh ALONE textured, NEAREST, texel-exact through each mesh's own UV
set: the two solo renders pixel-DIFFERENT, the per-mesh selection's
non-vacuity — the box's uv range `[1/8, 5/8]` is deliberately NOT
centered at 0.5 so its quadrant boundary lands at screen px 384, not
the lid's 256; a centered range would be quadrant-equivalent and
render identically, the vacuous catch the fixture's first cut fell
into) and the editor's ML/MB web legs (the pak tab's mesh selector
driven by the gate: the shape pin over BOTH meshes' feeds, the
three-way pin — file JSON / in-page walk / GPU pixels — the
impossible-color scan, the tamper refusal + the reload identity). THE
PAK-LEVEL EQUIVALENCE (the negtest's headline): the MESH region forged
from `crate.glb#lid` is byte-identical to the region forged from
`lid_alone.gltf` — v58's selector-is-a-view claim extended from the
cart level to the FGM1/region level — and `crate.gltf` selectors build
the byte-identical sealed pak to `crate.glb` selectors (the
two-container proof at the container scale). Zero engine bytes, zero
compiler bytes, zero wire changes; the forge door already landed
selected sections (v58) and the pak builder already packed any
forgepack (v49) — the rung is the COMPOSITION, proven.

The derivations matter as much as the formats: **SDF bake** (alpha →
signed distance: smooth zoom, 2D shadows, outlines), **normal bake**
(sprite shading → tangent-space normals: host dynamic lights on flat
2D art), **palette banks** (runtime `SET_PALETTE` recolors — retro
palettes for free).

## The platform cards

```
desktop   bc7, 2048px, tolerance 8, SDF+normals, 0.5px mesh budget
mobile    astc-6x6, 1024px, tolerance 6, SDF, 0.75px @ 720p
cloud_min raw formats, 1024px, tolerance 4, 0.35px @ 1080p — the 2-core
          reference box class (same machine the bench suite runs on)
```

## The manifest = token interpretation layer

The manifest is not just a decisions log — it is the **rendering
contract** between the cartridge and the host:

```json
"textures": [ { "name": "ship", "sprite_atom": 14, "sprite_index": 0,
                "format": "palette2", "residual_max": 0, "sdf": true } ]
"meshes":   [ { "entity": "Enemy", "verts": 26, "tris": 48, "meshlets": 1 } ]
"fx":       [ { "name": "boom", "sprite_atom": 8, "burst": 420,
                "life_min": 10, "life_max": 34, "grav_q8": 520 } ]
```

- `sprite_atom`/`sprite_index` bind host assets to cartridge tokens —
  zero game-specific host code, any cartridge.
- `render.kind` reinterprets a token: **quad → mesh → fx → light**. The
  engine keeps emitting "token at (x,y) with tint"; the manifest decides
  what that MEANS. The same cartridge can be re-forged (HD art, 3D swaps,
  particle bursts) without touching one simulation byte.
- The **fx rules are the cosmetic layer's contract**: LILA decides WHEN
  and WHERE (deterministic, hash-covered); the host decides HOW IT LOOKS
  (render-rate, host RNG, zero feedback). Replays stay bit-identical;
  the fireworks merely differ between runs, like a real cabinet's phosphor.

## Host consumption

- **The engine itself** (v49): the `.lilapak` door — `lila_pak_load` +
  the view queries (lila.h ABI 7). The wgpu host and the editor ask
  the engine and never parse a byte; the dequant recipe stays a host
  concern (`scripts/pakprobe.c` is the reference walk). The loose
  `game.forgepack`/`game.lilamanifest` pair still ships for the
  Unity/Unreal importers — the pak is additive.
- **The wgpu host renderer** (v50): `--probe-pak` on
  `hosting/examples/wgpu_host` — the reference RENDER walk of the
  views (load → dequant → zero-copy index upload → depth-tested
  draw), the three-way probe pin, and the loud-refusal red lines. The
  first renderer a `.lilapak` ever had; the editor 3D viewport (P26.3)
  is the named follow-up.
- **Unity** (`hosting/unity/LilaGraphics/`): `LilaManifestImporter.cs`
  (editor) — forgepack → exact-format `Texture2D`/`Mesh` assets, sha256
  verified, emits `LilaTokenTable` (ScriptableObject). `LilaGraphicsBridge.cs`
  (runtime) — stream batches → one instanced draw per token; entity bridge
  → pooled prefabs; fx tokens → particle bursts (cosmetic layer).
- **Unreal** (`hosting/unreal/LilaGraphics/`): same pack format, same
  manifest; `LilaGraphicsComponent` renders path A/B and routes fx to
  Niagara.
- IDE status: complete logic over the test-verified C ABI; studio pass
  pending (the same honest status the Unity/UE glue has had since v17.1).

## The netcode dividend (hosting/net/lilanet.c)

Determinism was always for this. The reference client (two modes,
8 players, 60 simulated seconds, ground-truth referee):

| mode | predicted | rollbacks | mean cost | worst | divergences |
|---|---|---|---|---|---|
| input-delay 4 (broadband) | 100% | 3594 | **1.02 ms** | 3.4 ms | **0** |
| zero-delay stress | 100% | 3583 | **1.02 ms** | 5.6 ms | **0** |

Under a hostile 0–8 frame jitter wire with 8 players — every single frame
predicted, corrections constantly arriving late — the client converges at
~1 ms per rollback, worst 5.6 ms, with **every** corrected frame verified
against the referee's hash chain. Wire cost: 240 B/s/player of input plus
12 B/s of hash gossip. The entire netcode state is a 64-slot delta ring.
(Earlier in this very session the harness itself had three bugs — an
off-by-one restore, per-frame instead of per-prefix verification, and a
premature exit before the final rollback — each caught by exactly this
referee discipline, fixed, and now reported as measured.)

**The real wire** (`hosting/net/lilanet_udp.c` + `scripts/net_rig.sh`):
the same rollback client over actual UDP sockets, three peers on loopback,
every committed frame's hash cross-checked against BOTH peers' gossip —
0 divergences, exit 0. The referee is built in: a divergence prints the
frame, both hashes, and exits non-zero. The rig also proved the client's
honesty under a hostile ENVIRONMENT (not just a hostile wire): a sandbox
whose `clock_nanosleep` no-ops gets reported as FLAT OUT rather than
pretending 60 Hz wall pacing, and never-joined slots are reported as
absence instead of being folded into the input-loss number.

## Corpus PGO — measured by determinism (v18 reads, 19 writes)

Every `runner --record` movie is a bit-exact, infinitely re-verifiable
playtest — not a sample. v18 reads them (input coverage, digests,
durations — pinned in the manifest). The 19 step is instrumentation:
branch-exact coverage from replay, feeding table promotion and
specialization emission. When other engines profile, they interrupt
threads and hope. LILA replays ground truth.

## Command reference

```
lilac forge <game.lila>
    [--assets mapping.lilaforge]   # default: assets.lilaforge next to source
    [--corpus dir-or-file]          # LIR1 movies
    [--card desktop|mobile|cloud_min]
    [-o outdir]                     # default: source's directory
```

Writes `game.libyte` (the cartridge — unchanged by the forge run),
`game.forgepack` + `game.lilamanifest` (the loose sidecars the
Unity/Unreal importers read), `game.lilapak` (v49: both sealed into one
digest-locked container — the engine's `lila_pak_*` door), and
`game.minelist` (v19: fn indices for the runner's `--mine` pass).

Mapping grammar (the side-car that names your art):

```
sprite  #ship   = art/ship.qoi        # path-B texture for the sprite
sprite  #bullet = art/bullet.qoi 16 16 # + explicit usage clamp
texture bg      = art/bg.qoi          # standalone
mesh    Drone   = art/drone.obj       # entity -> 3D via the bridge
mesh    Rig     = art/rig.gltf       # v46: the glTF door (or .glb)
sfx     #boom   = art/boom.wav        # synth-vs-ADPCM by card
fx      #boom   = burst=420,life=10-34,grav=520,spread=5.5
```

Inputs: `.qoi`, `.bmp` (24/32), `.ppm` (P6) — anything else is one
`ffmpeg` command away; `.obj` for meshes; `.wav` PCM 16/8-bit.

## Measured on the v18 kit (demo17 + forged assets)

```
texture ship   48x48:   4 uniques -> palette2, residual max 0 (exact)
texture bullet 48x48:   usage-clamped -> 16x16 (never drawn larger)
texture bg     256x128: gradient 1.0000 -> PROCEDURAL: payload 0B,
                       4 corner texels, GPU regenerates any resolution
mesh Enemy:  34 verts -> 26 welded (12B/v), ACMR 0.54, normal err 0.40°
sfx shoot:   decaying 620Hz -> synth program, residual 4.3%,
             19404B of sample RAM never shipped
corpus:      900-frame movie: 4/32 input bits, 16 distinct masks,
             digest pinned in the manifest
logic:       fn hp_color (256 entries), fn cell_free (65536 entries)
             — table-promotion candidates, reported
```

The full pipeline runs in ~31 ms on the 2-core cloud box.

## What v19 owes

1. Table-promotion emission (codegen change, hence its own release — the
   byte-identity guarantee is not given up cheaply). **[v19: DONE — and
   without touching codegen; see the next section]**
2. Branch-exact corpus instrumentation (the movies already carry the
   input timeline it needs). **[v19: DONE for pure fns — argument-domain
   mining through the real VM]**
3. Atlas emission (the packer is tested; wiring into the importer's UV
   remap tables) and host block-compression transcodes (bc7/astc via
   engine-native import settings). **[PGX made flat-art atlases moot; the
   block transcodes remain directives]**
4. Sockets for lilanet (the CPU numbers are in; the wire is a solved
   problem elsewhere).

# v19 — EXECUTION BECOMES DATA

The v19 pass pushes the optimizer at the THEORETICAL MAXIMUM of what a
deterministic game permits: a deterministic game is a pure function of
its inputs, so everything that can be PROVEN immutable becomes data the
runtime looks up instead of work it performs. Four resource classes,
one discipline (analyze -> decide -> VERIFY -> emit), zero cartridge
bytes changed:

## 1. TBL — pure fns become VM-baked tables (code)

* **Purity is PROVEN, not assumed**: an interprocedural fixpoint over the
  AST. A tableable fn may touch params, locals and constants — nothing
  else. No global/entity/array reads (they change; a table baked at boot
  would go stale), no draws/audio/rng (they mutate), no entity iteration
  (the live set is hashed state). The v18 report-only scan allowed
  global reads; v19 does not, because v19's tables REPLACE the fn on
  every frame, not just at build time.
* **Domains come from REAL EXECUTION**: the runner mines actual argument
  values across the replay corpus (`--mine`); without a mine file the
  declared u8/s8 width is the conservative fallback. `shade(u8,u8)` is
  65,536 combinations in theory and `[0..15]x[0..15]` in the corpus —
  the pipeline knows how the game CALLS the fn, not just how it reads.
* **The VALUES are baked by the VM itself** at install: the pack ships
  ~20 bytes of decisions per table (name, fn_idx, domain, spot flag);
  `tables.installPack` runs the REAL fn once per entry and caches. There
  is no second implementation of your logic anywhere.
* **HASH NEUTRAL BY CONSTRUCTION**: the probe performs the same stack
  pops and the same ret_val store the real call's OP_RET_V would; a pure
  fn touches nothing else; the VM's stack/frames/ret_val are threadlocal
  and outside the hashed 2MB. Proof: `--replay movie --tables pack`
  reproduces the recorded hash chain bit-for-bit (300/300 on demo19).
* **Defense in depth**: out-of-domain args take the real call (the table
  is a cache, not a contract); the first 64 hits of small tables are
  spot-verified against a re-run of the real fn and the table is RETIRED
  on any mismatch. The canary caught a real reentrancy bug during v19
  development (runValue's frame guard) — the discipline works.
* **Measured** (bench19, 768 pure calls/frame, ReleaseSafe, 2-core box):
  126.7 -> 77.2 us/frame — **1.64x on the pure-call workload**. Bake
  cost: 57-66 us one-time at install.

## 2. PGX — flat sprites become rect geometry (textures)

A flat-color arcade sprite is not 2,304 texels — it is ~10 rectangles
and a palette. PGX decomposes the exact-palette (<=16 colors, no
quantization) sprite into a greedy maximal-rectangle cover per color;
transparent pixels cost nothing; the round-trip must be pixel-EXACT or
the format demotes to palette/block paths. Chosen only when its byte
count beats the next candidate: the kit's `ship.ppm` (48x48, 4 colors,
diagonal hull) = 57 rect quads / 423B vs 596B of 2bpp palette indices;
`badge.ppm` (64x40, 6 colors, pure rects) = 20 quads / 172B vs 688B —
the texture unit never touches these sprites, the host draws indexed
quads (render.kind = "pgx").

## 3. HRM — sustained tones become partial tables (audio)

The v18 gap: a NON-decaying tone (menu hum, pad, drone) cannot be a
chip voice (attack + linear decay) and correctly fell to ADPCM — 4
bits/sample forever to encode what is mathematically ~24 numbers. HRM
projects the signal onto its harmonic series (exact DFT-at-frequency
inner products — no FFT), refines f0 by phase-slope (0.1 Hz of error
over a second of window destroys the fit: measured 42 dB -> 12 dB;
the refinement recovers all of it), keeps the top-K partials, models
attack + infinite sustain, and verifies by SNR against the original:
`hum.wav` (1.5s, 220 Hz, 4 partials) = **161B partial table at 45.8 dB
SNR vs 33,073B of ADPCM — 205x smaller, infinite sustain**. A decaying
pluck or a melody fits poorly and demotes, exactly like v18.

## 4. STEPS — the shader's march loop becomes a measured constant (shader)

The WGSL tracer is branchless with a FIXED 96-step march — a hand-picked
safety number. But the camera is a pure function of time (`ang = t*0.35`
orbit around the declared eye/look), time is the frame counter, and the
frame counter is corpus-recorded: the exact ray set the shader will ever
march is KNOWN at forge time. The forge CPU-marches it with the same node
formulas the emitter emits, finds each ray's settling step (hit registers,
t passes MAX_DIST, or the march freezes inside geometry — all terminal),
and emits `STEPS = max_settling x 1.15 + 8` (margin for GPU FP variance),
verified by re-marching every sampled ray at the new count and comparing
the hit set and t: demo19's scene = **96 -> 76 steps over 13,000 sampled
rays, 0 diffs** — a straight ~20% cut of the shader's inner loop with a
proof attached, still naga-validated.

## The loop (the whole pipeline, copy-pasteable)

```
lilac build game.lila                       # cartridge (unchanged by forge)
lilac forge game.lila --corpus dir/         # report + game.minelist
runner game.libyte --replay movie.lir \
       --mine game.minelist --mine-out game.mine
lilac forge game.lila --corpus dir/ --mine-file game.mine
runner game.libyte --replay movie.lir --tables game.forgepack
# -> 300/300 hash chain MATCH = the tables changed nothing observable
```

Unity/UE hosts: `lila_tables_install(pack, len)` after init (ABI 3);
`lila_tables_stats(...)` for telemetry.

## Measured on the v19 kit (demo19 "ORBIT CELLS")

```
tables:   hp_color  [3..24]      22 entries (mined; default 256)
          shade     [0..15]x[0..15]  256 entries (mined from 65,536)
          wave_row  [1..300]     300 entries (mined from 65,536)
          bake 65 us; 4,820 hits / 0 misses / 0 mismatches over the corpus
shader:   sdf scene 96 -> 76 steps (13,000 rays, 0 diffs)
audio:    hum 161B @ 45.8 dB (vs 33,073B ADPCM — 205x)
textures: ship 48x48 -> PGX 57 rect quads, 423B (pixel-exact; vs 596B
          2bpp palette)
          badge 64x40 -> PGX 20 rect quads, 172B (vs 688B palette8)
cartridge: 1639B, byte-identical before/after the whole v19 pass
```

## What v20 owes (honesty, as always)

1. The purity fixpoint is name-based on the re-parsed AST (no checker
   context) — sound, but a fn shadowing a builtin name would confuse it.
   Wiring it into the checker's refs would make it airtight.
2. Tables are single-VM-image (the pack pins the libyte sha; hot-swap
   invalidates them — install again after `lila_hot_swap`).
3. STEPS PGO assumes the host feeds `time` as seconds-since-boot at the
   recorded frame rate; a host feeding wall-clock time voids the proof
   (documented in lila.h — determinism boundary rules already cover it).
4. PGX covers opaque rects only; anti-aliased edges stay palette/SDF.

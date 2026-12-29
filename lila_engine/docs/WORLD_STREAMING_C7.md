# C7 — deterministic world streaming

This slice adds `runtime/src/world_stream.zig`: a fixed-capacity, deterministic
chunk streaming manager, a fixture world (`runtime/src/world_stream_fixture.zig`),
a proof probe (`runtime/src/probe_world_stream.zig`), and the gate
`scripts/test_C7_streaming.sh`.

The module is a runtime law module (like `batch.zig` for B6). It is not wired
into `engine.frame()`, the compiler, `.libyte`, `.lilapak` or the shipped Wasm
ABI in this slice. No existing golden hash or gate assertion changed.

## What exists today for large worlds

- **Scene data is compile-time data.** `lilascene` text is parsed and validated
  by `compiler/src/scene_format.rs`; `lilac` bakes every node into ordinary
  entity fields, `spawn` rows and a `render` manifest inside one `.libyte`
  cartridge (`docs/SCENE_FORMAT.md`). The runtime never reads scene text.
  `engine.init` zeroes the flat 2 MB `c.mem` image, loads the whole cartridge,
  and runs every `FN_INIT`; `scene_spawn()` creates all scene entities in file
  order. Entity storage is fixed by profile (`MAX_ENT` 512 default, `MAX_TYPES`
  16). There is no chunk id, chunk table or unload path for world content.
- **World size is a fixed playfield.** The loader reads `world_w | world_h << 16`
  from the cartridge (v7) into `c.game_world_w/h`; `lila_world_w/h` exposes it
  to hosts. The simulation masks positions inside that fixed rectangle. It is a
  screen/world bound, not a streamed spatial partition.
- **`.libyte` is loaded whole.** `wasm.zig` copies the full cart into a 1 MB
  static `blob_store` before `engine.init`; the native runner and the web host
  do the same. The v11 asset trailer is copied into the asset plane before the
  first frame. Nothing is fetched during ticks.
- **The asset plane is whole-content, load-time state.** `runtime/src/asset.zig`
  is a static plane outside `c.mem` (`ASSET_MB` 16 default, 64 big, 128 huge).
  It is never hashed, snapshotted or rolled back. The loader fills it at boot;
  `lila_asset_ptr/size` lets a host write it at boot, and game code reads it
  with `asset(i)`. Reads are pure and reads past the loaded extent return 0.
  There is no per-chunk plane allocator, eviction or refill policy.
- **The pak plane is whole-pack, verified at the door.** `runtime/src/pak.zig`
  consumes `.lilapak` (built by `compiler/src/forge/pak.rs`): `lila_pak_load`
  borrows the host's 16-byte-aligned buffer, verifies the header, TOC digest
  and every region digest, and serves zero-copy region/MESH/RIG1 views. A
  failed load installs nothing. The browser export fetches `game.lilapak` in
  full at boot, calls `lila_pak_load`, then walks all regions
  (`templates/export/web/loader.js`, `docs/EXPORT_PACK.md`). All regions stay
  resident for the cart's life; there is no region chunking, demand paging or
  unload.
- **Other "streaming" is not world streaming.** `ogg.zig`, `vorbis.zig`,
  `opus_celt.zig` are bounded streaming audio decoders (PCM buffers), and
  `asset.zig` calls host writes "host streaming"; neither loads or evicts world
  chunks.
- **World-like state outside `c.mem`.** `phys3d.zig` keeps the 3D collision
  world outside the flat image; it starts empty and the cart fills it. The 2D
  broad phase (`spatial.zig`, `spatial_grid.zig`) is fixed scratch outside
  `c.mem`. These are runtime scratch/tables, not chunk residency managers.

**Where a streaming boundary would sit.** Between the content source (a
`.lilapak` region subset, host asset blob or a file/network source) and the
runtime's world tables/draw submission. The boundary must stay outside `c.mem`
so resident content is never hashed, snapshotted or rolled back. It decides
which chunk ids are resident, loads/unloads them deterministically, and exposes
to the scene/draw pass only a complete visible record or a declared placeholder.
This slice implements and proves that boundary policy and state machine, not an
IO or `.lilapak` adapter.

## What C7 adds

`runtime/src/world_stream.zig`:

- A fixed `grid_w x grid_h` row-major chunk grid derived from `world_w`,
  `world_h` and one fixed `chunk_size` in world units. Chunk id is
  `cy * grid_w + cx`; the centre is `(cx + 0.5) * chunk_size`.
- Load and unload hysteresis by f32 squared distance from the camera to the
  chunk centre: a non-resident chunk becomes a candidate when the distance is
  `<= load_radius`; a resident/loading chunk is removed only when the distance
  is `> unload_radius`. `unload_radius >= load_radius` is required.
- Tick order: (1) unload every chunk beyond `unload_radius` in ascending chunk
  id order; (2) spend up to `frame_budget` work units per tick.
- Stable load order: at most one chunk is under construction at a time. The
  next chunk is always the **lowest non-resident chunk id** inside
  `load_radius`. No dependence on slot order, hash-map order, thread timing or
  frame rate.
- A chunk's `build_cost` is work units. While `progress < build_cost` the slot
  is `.loading`; partial data may be staged in the slot's private buffer, but
  `visible()` returns the fixture-declared `placeholder` until the build
  completes. Completion atomically sets `.loaded` and exposes `content`.
  A half-built chunk is never visible.
- Fixed slot table `[MAX_RESIDENT]Slot` inside the manager (no heap
  allocation). `residentSlotBytes()` reports `n_slots * @sizeOf(Slot)`.
  Content stays outside `c.mem`.
- `frameHash(cam_x, cam_y, frame)` hashes the tick number, f32 camera position,
  chunk count, and each chunk's visible record in id order with FNV-1a 64 over
  explicit little-endian fields. Resident/loading counts are not hashed, so
  starting a build does not change the visible frame.
- All streaming math is f32. The fixture camera keeps its angle/position
  accumulator in f64 and rounds to f32 once, at the manager boundary.

### Fixture world

`runtime/src/world_stream_fixture.zig`:

- 128 x 128 world units, 8 x 8 grid, **64 chunks**, fixed chunk size **16**.
- Load radius **28**, unload radius **36**, frame budget **8**, build cost
  **16**, max resident **24**.
- Each chunk has an 80-byte `VisibleChunk`: terrain, RGBA, flags, height and
  four 16-byte features. The declared placeholder has `terrain = 0xFFFF0000 |
  id`, a checker RGBA and all-zero features; full content has a distinct
  terrain/colour/height and four deterministic features.
- Circular camera: centre (64, 64), radius 44, 240 ticks per loop (720 ticks =
  3 loops), f64 angle accumulator rounded to f32 per tick.
- Dwell camera: 5 stations, 160 ticks at each station, for the budget
  independence leg.

### API, options and error codes

`runtime/src/world_stream.zig`:

| Symbol | Meaning |
|---|---|
| `Options` | `.world_w`, `.world_h`, `.chunk_size`, `.load_radius`, `.unload_radius`, `.frame_budget`, `.max_resident` |
| `MAX_CHUNKS` / `MAX_RESIDENT` / `MAX_EVENTS_PER_TICK` | 256 / 32 / 128 |
| `ChunkSpec` | `.id`, `.build_cost`, `.placeholder`, `.content` |
| `VisibleChunk` / `Feature` | 80 / 16 bytes, exact |
| `Event` / `EventKind` | `.load` or `.unload`, with chunk id |
| `init(&mgr, opts, specs)` | validate options/specs and reset the manager; returns error code |
| `tick(&mgr, cam_x, cam_y, events)` | one deterministic tick; returns `{status, n_events}` |
| `visible(&mgr, id)` | placeholder while absent/loading; full content only when loaded |
| `frameHash(&mgr, cam_x, cam_y, frame)` | hash of the visible frame |
| `chunkState`, `isResident`, `residentCount`, `loadedCount`, `residentSlotBytes` | state queries |
| `errorName(code)` | named text for a code |

Every new option (defaults are the fixture values):

| Option | Default | Rule |
|---|---:|---|
| `world_w` | 128.0 | finite, > 0; grid width = ceil(world_w / chunk_size) <= 64 |
| `world_h` | 128.0 | finite, > 0; grid height = ceil(world_h / chunk_size) <= 64 |
| `chunk_size` | 16.0 | finite, > 0; grid product <= 256 chunks |
| `load_radius` | 28.0 | finite, >= 0 |
| `unload_radius` | 36.0 | finite, >= `load_radius` |
| `frame_budget` | 8 | > 0 work units per tick |
| `max_resident` | 24 | 1..=32 resident slots |

Every new error code (`errorName` returns the text; unknown codes return
`world stream: unknown error`):

| Code | Name | Fired when |
|---:|---|---|
| 0 | `ERR_OK` | success |
| -1 | `ERR_NOT_INIT` | `tick` before `init` |
| -2 | `ERR_BAD_OPTIONS` | non-finite/non-positive size, `unload_radius < load_radius`, zero budget, zero/over-cap `max_resident` |
| -3 | `ERR_WORLD_TOO_LARGE` | grid dim > 64, empty grid, or more than 256 chunks |
| -4 | `ERR_SPEC_MISMATCH` | spec count differs from grid, wrong id, or zero build cost |
| -5 | `ERR_RESIDENT_CAP` | a needed chunk cannot enter the slot table without exceeding `max_resident` |
| -6 | `ERR_BAD_CAMERA` | NaN or infinite camera coordinate |
| -7 | `ERR_EVENT_CAP` | caller's event slice is too small for the tick's events |

## Gate and measured numbers

`bash lila_engine/scripts/test_C7_streaming.sh` builds the probe with
`-OReleaseFast` in `build/batch_probe/c7_streaming/` and runs it twice.

Measured on the shared Linux x86-64 VM, clean probe run (ReleaseFast binary):

- **Gate result:** `C7 RESULT: 49 passed, 0 failed`; two clean runs are
  byte-identical.
- **Circular path (720 ticks, 3 loops):** **177 loads, 166 unloads, 343
  events**; exact load order and unload order pinned.
- **Peak resident chunks:** **13** (cap 24); **peak resident bytes 1,196**
  (`13 x 92`-byte `Slot`).
- **Memory:** loop-end resident slot bytes **1012 / 1012 / 1012** (11 slots);
  manager size fixed **3,024 bytes**; no heap allocation; no growth across the
  3 loops.
- **Placeholder honesty:** **177 pending ticks** in the circular run and
  **675 / 45 pending ticks** in the dwell runs, with **half_built = 0** in all
  runs.
- **Frame hashes:** 11 fixed ticks pinned (`0, 8, 16, 40, 80, 160, 240, 360,
  480, 600, 719`), e.g. frame 0 `0x3BF05AFAA689D648`, frame 719
  `0x88F7016D57202C48`.
- **Load-order / frame-timing independence:** dwell path with
  `frame_budget=1` and `frame_budget=8` both give 45 loads / 36 unloads, the
  same order hash `0xBFD66E65A267EE2A`, the same state hash
  `0x65C02FED3DC3470E`, and identical exact load/unload order strings.
- **Error codes:** `ERRORS ok=10/10` (all 8 codes exercised, by name).
- **Probe wall time:** one clean probe binary run took **5-7 ms** across the
gate's timed runs on the shared VM (includes 720 circle ticks, two 800-tickdwell runs,
  and all error legs). Build cost is a simulated work-unit count, not IO time.
- **Wasm size:** shipped `web/lila.wasm` is untouched (delta 0) because
  `world_stream.zig` is not imported by `wasm.zig` and has no shipped ABI/feature
  knob in this slice; no feature-on Wasm measurement exists.

### Sabotage leg

`bash lila_engine/scripts/test_C7_streaming.sh --sabotage` exits **1** after
both faults are proven landed and caught:

- **(a) unload order reversed:** `unloadIndex` returns `nu - 1 - order`
  instead of `order`. The pinned dwell unload order changes (starts
  `18,17,16,10,...` instead of ascending) and the gate's pinned-order check
  catches it. The circular path itself unloads at most one chunk per tick, so
  its unload order does not move under this fault; the dwell path has 9-chunk
  hops and exposes the reversal.
- **(b) frame budget removed:** `var budget = self.opts.frame_budget;` becomes
  `0xFFFFFFFF`. `pending_frames` becomes 0 and frame-0 hash changes to
  `0xBF5E9F2131E90EB6`; the gate catches both.

The shipped file is restored in an `EXIT` trap; each fault uses a fresh zig
cache directory.

## Honest benefit and limits

What is proven: deterministic, canonical load/unload ordering; hysteresis;
bounded resident count and flat manager memory; visible state is exactly full
content or declared placeholder, never a half-built chunk; settled visible
state and event order do not depend on the frame budget; all error codes fire.

What is **not** covered:

- No real filesystem, network filesystem, HTTP range request or async IO. No
  threads, worker pool, decompression or GPU upload.
- No real large assets: chunk payload is an 80-byte visible record; build cost
  is simulated units. No textures, meshes, collision, LOD, audio or entity
  spawn/despawn per chunk.
- Not wired into `engine.frame()`, `.libyte` loading, `.lilapak` regions, the
  asset plane, save/rollback, or the web/Wasm export. There is no compiler or
  ABI option; a real integration still needs a content source adapter, world
  entity/draw pass hooks, and a policy for failed reads and retries.
- Priority is canonical chunk id, not nearest-first; there is no prefetch,
  background load or multiple in-flight builds.
- One 8 x 8 fixture, one circular path, one 5-station dwell path, one camera
  per tick. No streaming benchmark on production hardware or real storage.

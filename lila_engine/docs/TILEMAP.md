# TileMap (Slice 13b)

Auto-tile TileMap with integer collision. No particles, no 2D shadows, no normal maps. One slice, one new compile-time format, one new runtime module.

## Format (`.lilatile`)

Bake in `lilac forge`:

```
lilac forge tilemap <in.toml> -o <out.lilatile> [--sabotage-mask-zero]
```

TOML source:

- `width`, `height`: grid size. Cap: `1..=64` per side and at most `4096` cells (`64x64`). `0` or over the cap gives `E_TILE_BAD_DIM`.
- `tile_size`: tile size in pixels (float converted to Q24.8 integer, `round(px * 256)`).
- `layer`: either ASCII rows (`layer = ["..A", ...]`, one string per row) or a flat integer tile-id list (`layer = [0, 1, ...]`). Row count/width or flat count mismatch gives `E_TILE_SIZE_MISMATCH`.
- `[[tile]]`: tileset entries, at most `16` (`0..=15`). Fields:
  - `ch = "A"` ASCII layer character (one char).
  - `solid = true|false` collision flag for this raw tile.
  - `sprites = [ ... 16 integer sprite ids ... ]` resolved sprite id per 4-bit mask (ids `0..=15`).
  - Entry count `0` or `>16`, missing/wrong-length `sprites`, or a sprite id outside `0..=15` gives `E_TILE_BAD_TILESET`.
- An ASCII layer char with no tileset entry, or an integer tile id outside the tileset, gives `E_TILE_BAD_CHAR`.
- `E_TILE_BAD_FILE` / `E_TILE_BAD_TOML`: unreadable or malformed bake source/file.

Binary `.lilatile`: little-endian, 16-byte header + 3 byte arrays of `width*height`:
- header: magic `LTL1` (4 bytes), version `1` (u8), `n_tiles` (u8), `width` (u16), `height` (u16), `tile_size` Q24.8 (i32), reserved u16 `0`.
- then raw layer tile ids (u8 per cell, row major), solid flag per cell (u8 0/1), resolved sprite id per cell (u8 `0..=15`). All integer.

The LILA directive `tile_file "x.lilatile"` reads the baked file at compile time, lowers hidden integer arrays (`arr u32[N] __tile_data`: dims, tile size, raw layer, solid, resolved) and generates `__tilemap_init()`, which calls `tile_load(__tile_data)` at engine init. The runtime copies the grid into `runtime/src/tilemap.zig` statics outside `c.mem` and outside the hash, like the light buffers.

## Mask rule

4-bit neighbour mask, same raw tile id test, out of bounds is not the same:

- North = bit 1, East = bit 2, South = bit 4, West = bit 8.
- For cell `(cx,cy)` with raw tile id `t`, each bit is set when the N/E/S/W neighbour is in bounds and has raw id `t`.
- Resolved sprite id = `tile.sprites[mask]`. Baked once at compile time.
- Stable: two cells with the same tile and same mask get the same sprite id. A corner cell with a different mask gets a different table entry.

## Runtime

- Knob `TILEMAP` in `runtime/src/engine_config.zig` / `scripts/engine_profiles.sh`, default `false`.
- Cap: `MAX_DIM = 64`, `MAX_CELLS = 4096` cells, `MAX_TILES = 16`, sprite ids `0..=15`. Static storage: 3 x 4096 bytes (layer, solid, resolved) plus dims.
- With `TILEMAP` off: `tile_load`, `tile_solid_at` and `tile_draw` are no-ops (`tile_solid_at` returns 0), and no existing pixel or number changes.
- Draw: `tile_draw(ox, oy, rgba)` loops cells and calls the existing `render.drawSprite` path at 1.0 scale with the resolved sprite id, so it fills the same sprite draw list / stream that 13a 2D lights shade. No new opcode.
- Collision query: `tile_solid_at(x, y)` takes a Q24.8 world point and returns **1** for a solid cell, **0** for free or outside the grid. Integer only (`i64` floor division by Q24.8 tile size; no floats in the path or hash). The result is returned to LILA and reaches the state hash through ordinary `save`/globals. No swept or step-clamped move helper in this slice; query only.
- Internal ABI added to existing `OP_PHYS_BODY` selectors `25=tile_load`, `26=tile_solid_at`, `27=tile_draw`; bridge exports `lila_tile_load`, `lila_tile_solid_at`, `lila_tile_draw`; C and LLVM AOT backends call the same bridge leaves.

## Probes (`tests/tilemap/tilemap.lila`)

Grid `6x6`, `tile_size = 16.0` (96x96 pixels on a 128x96 frame); sprites `#s0..#s15` have distinct half extents `i+1` pixels and draw white; `#mark` shows the solid query result (magenta = expected, blue = wrong through the PPM overlay). Probe pixels:
- **Corner mask change**: cell `(2,2)` has mask 4 -> sprite id 10 (half extent 11); probe `(31,40)` is inside its sprite and white. Cell `(2,3)` has mask 1 -> sprite id 2 (half extent 3); probe `(37,56)` is white there, and the same relative offset at `(31,56)` is outside. A different mask giving a different sprite id changes the pixel.
- **Same mask stable**: isolated `A` cells `(1,0)` and `(5,5)` both share mask 0 -> sprite id 1 (half extent 2); both show the same footprint: centres `(24,8)` / `(88,88)` and `+1 px` edge are white, `+2 px` edge is background.
- **Solid blocks, free does not**: `tile_solid_at(72.0,72.0)` on the solid tile `(4,4)` is 1; `tile_solid_at(8.0,8.0)` on floor `(0,0)` is 0. Marker pixels `(116,12)` and `(116,30)` both show the success colour `(255,0,255)`.
- Four-runtime state hash at tick 1: Zig, C AOT, LLVM AOT, Wasm SIMD all equal **0xE421F1EB99D535C8**. Zig/C/LLVM PPM probes pass on all three pixel-rendering legs. Wasm leg is state-hash only; the node harness does not render Wasm PPM pixels.
- Anti-vacuous: `--sabotage-mask-zero` prints `SABOTAGE tilemap mask zero landed`, writes a different `.lilatile` (mask forced 0), the sabotaged cart compiles, and the probe fails on changed sprite ids: `(31,40)` (10 -> 1) and `(37,56)` (2 -> 1) stop being white.

## Error codes

- `E_TILE_BAD_DIM`: width/height 0, missing, or over `64` / `4096` cells.
- `E_TILE_BAD_CHAR`: ASCII char or integer tile id with no tileset entry.
- `E_TILE_BAD_TILESET`: tileset entry count `0` or `>16`, bad `sprites` list, sprite id outside `0..=15`, bad tile fields.
- `E_TILE_SIZE_MISMATCH`: layer row count/width or flat cell count does not match `width x height`.
- `E_TILE_BAD_TOML`, `E_TILE_BAD_FILE`: malformed source/option, unreadable/bad `.lilatile`.
Each failing fixture is in `tests/tilemap/errors/` with a unit test in `compiler/src/tilemap_format.rs` and a CLI check in `scripts/test_tilemap.sh`.

## Not done

- No swept or step-clamped move helper (query only).
- No tile-map lighting changes beyond using the existing sprite path; no 2D shadows, particles, normal maps, or animated tiles.
- No Wasm PPM pixel rendering harness (Wasm state hash only).
- No layer parallax/offset fields, object layers, or tile rotations/flips.

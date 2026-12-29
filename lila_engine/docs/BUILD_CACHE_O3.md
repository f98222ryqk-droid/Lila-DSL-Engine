# O3 — `.lilacache/` content-hash build cache

This slice adds a local content-addressed cache for four dev-time steps.
No model, prompt or network code is involved.

## Where the expensive steps live (before O3)

| Step | Code path | What it costs (fixture, cold CLI median) | Inputs that change output |
| --- | --- | --- | --- |
| WAV fit | `compiler/src/opt/audio.rs` `parse_wav` + `fit_any`/`fit`; CLI `lilac wavfit` in `main.rs`; build-time `sfx #x { from: "y.wav" }` fit loop in `lib.rs` (`compile_source`) | 22.766 ms cold, 2.730 ms warm (includes ~2 ms process start; fixture 0.50 s mono 16-bit 440 Hz decay) | WAV file bytes |
| glTF import | `compiler/src/gltf_format.rs` `parse_gltf` + `write_lilamesh`; CLI `lilac gltf` in `main.rs` (build reads baked `.lilamesh` via `gltf_file`, not glTF) | 2.502 ms cold, 2.056 ms warm (fixture 4x4 grid, 25 verts/32 tris, external `.bin`; process start dominates) | main glTF/GLB bytes, external buffer file bytes, external image file bytes, `.glb` suffix flag |
| NavMesh bake | `compiler/src/nav_format.rs` `bake_scene`, `write_linav`/`read_linav`; CLI `lilac nav` in `main.rs` (build reads baked `.linav` via `nav_file`, not re-bake) | 2.497 ms cold, 2.129 ms warm (fixture 8x8 floor + wall; process start dominates) | `.lilascene` bytes, Q32.32 `cell`/`radius`/`height`/`slope` options |
| WGSL validate | `compiler/src/opt/wgsl.rs` `validate_wgsl_named` (naga 0.14, allcaps vectorization rewrites); CLI `lilac wgsl` in `main.rs` | 7.677 ms cold, 2.624 ms warm (fixture 37 KB, 300 helper fns; naga reports 4.35 ms cold vs 0.287 ms warm) | WGSL source bytes, `--name` option |

Cold medians are wall-clock subprocess time from the O3 gate benchmark; they
include process start. Warm medians are cache hits on the same fixture.

## Cache key

Hash function: **SHA-256** (`crate::forge::sha256` over the key buffer; entry
checksum uses `crate::forge::pak::sha256_raw`).

The key is a length-prefixed canonical field list: each field is
`u32 name_len | name bytes | u64 value_len | value bytes`. Field names and
order are the contract. Every key contains:

1. `schema` = `o3-key-v1`
2. `tool_version` = `lilac-<cargo pkg version>+naga-0.14` by default; env
   `LILA_CACHE_TOOL_VERSION` overrides it for tests
3. `step` (`wavfit` | `gltf` | `nav` | `wgsl`)
4. `algo` = per-step algorithm version (`audio-fit-v1`, `gltf-lilamesh-v1`,
   `nav-bake-v1`, `wgsl-naga-0.14-allcaps-v1`). Bump it when output-changing
   behavior changes.
5. Options and actual input bytes:
   - **wavfit**: `input:wav` = WAV bytes. No path, mtime or output name.
   - **gltf**: `option:suffix_is_glb` (1 byte bool), `input:container` = main
     file bytes, then `input:external_buffer:count` and
     `input:external_buffer:<i>` for each readable non-`data:` buffer URI in
     JSON order, then `input:external_image:count` and
     `input:external_image:<i>` for each readable non-`data:` image URI in
     JSON order. GLB BIN chunks and `data:` URIs are already inside the
     container bytes. Missing referenced files are skipped; the parse then
     errors and nothing is stored.
   - **nav**: `option:cell_raw`, `option:radius_raw`, `option:height_raw`,
     `option:slope_raw` (i64 little-endian Q32.32 raw bits), `input:scene` =
     `.lilascene` bytes. `--out`, `--dump` and path/mtime are not key fields;
     `.linav` input is not cached; `--corrupt-cell-height` bypasses the cache.
   - **wgsl**: `option:name` (the `--name` value, default input path),
     `input:wgsl` = source UTF-8 bytes. `-o` and path/mtime are not key fields.

Path and mtime are deliberately absent: copying an input to a new directory
and touching it still hits the same entry.

## Entry format and failure handling

An entry is `.lilacache/<step>/<sha256-key>.entry`:

```
"LILCACHE" (8) | format_version u32 LE (=1) | tool_version_len u32 |
tool_version bytes | key_len u32 | key bytes | payload_len u64 | payload |
SHA-256(all preceding bytes) (32)
```

- Writes use a temp file `.tmp-<pid>-<counter>` in the step directory and an
  atomic rename, so a reader never sees a partial file.
- `decode_entry` requires exact magic, format version, tool version, key,
  payload length, exact file length and whole-entry SHA-256, plus the caller's
  payload validator (`read_lilamesh`, `read_linav`, wavfit decode, or wgsl
  marker). Any mismatch removes the bad file and is treated as a **miss**:
  no error, no panic, no partial output. The command then recomputes and
  stores a clean entry. A cache write failure is ignored (still a correct
  uncached result).
- Cached payloads are binary outputs, not printed report text: `.lilamesh`
  bytes, `.linav` bytes, serialized `FitOutcome` (`WAVFIT1`, f32 bits kept),
  and the wgsl success marker `ok-v1`. On a hit the CLI prints the same
  report with the current path; `wgsl -o` writes the current source bytes.

## Where cache lives, cleaning and disabling

- Default root: nearest ancestor of the current directory containing `.git`
  or `lila_engine/`, plus `/.lilacache`; fallback is `<cwd>/.lilacache`.
  Precedence: `--cache-dir DIR` (or `--cache-dir=DIR`), then env
  `LILA_CACHE_DIR`, then the default ancestor root.
- Clean: `lilac --clean-cache <verb> ...` removes the cache root before the
  command runs; or delete the directory (`rm -rf .lilacache`). There is no
  size cap or background eviction.
- Disable: `lilac --no-cache ...` (accepted before or after the verb) or env
  `LILA_NO_CACHE=1`. Disabled lookup/store produce no trace and touch no
  files.
- Diagnostics: `LILA_CACHE_TRACE=1` prints `[cache] hit|miss|miss-invalid|store
  <step> key=<key>` to stderr.
- Library callers (cargo tests, embedded use) are uncached unless
  `LILA_CACHE_LIBRARY=1`, so library test runs do not read/write the cache.

## Cached and not cached

Cached:

- `lilac wavfit <wav>` full `FitOutcome` (Fitted or Silent; silent is still a
  measurement and prints the same report).
- Build-time `sfx #name { from: "file.wav" }` fit in `compile_source` shares
  the same `wavfit` key and payload. A cached Silent entry produces the same
  `sfx #name (...): name: wav is (near) silent` build error as a fresh run.
- `lilac gltf <gltf|glb> -o <out>` `.lilamesh` bytes (also used for `--dump`
  by reading the payload back).
- `lilac nav <scene.lilascene> --out <out>` `.linav` bytes (also `--dump`).
- `lilac wgsl <src> [--name X] [-o out]` successful validation marker.

Not cached:

- Whole-cart `lilac build` (parse, semantic checks, codegen, optimizer,
  Huffman/pack) and the generated LILA snippets from `gltf_file`/`nav_file`.
- `gltf_file`/`nav_file` reads and `.linav` input to `lilac nav`; `forge`
  .obj mesh import; terrain/tile/skel/etc. directives.
- Failed glTF/nav/wavfit/wgsl parses or invalid WGSL (failures are not
  cached; the next run retries).
- Output paths/names (`--out`, `-o`), `--dump`, mtimes, cache path itself.

## Invalidation matrix

| Change | Result | Why |
| --- | --- | --- |
| WAV bytes change | wavfit miss | `input:wav` |
| glTF main bytes change | gltf miss | `input:container` |
| External `.bin`/image bytes change | gltf miss | `input:external_buffer`/`input:external_image` |
| File copied, path/mtime changes | hit | path/mtime not in key |
| `lilac`/naga tool version changes | all miss | `tool_version` field in key + entry header |
| Entry format version changed | miss-invalid, recompute | header `format_version` check |
| Entry truncated, bit-flipped, bad checksum/magic/key | miss-invalid, recompute | exact length + SHA-256 |
| Nav `--cell`/`--radius`/`--height`/`--slope` changes | nav miss | `option:*_raw` fields |
| WGSL `--name` changes | wgsl miss | `option:name` |
| `.gltf` vs `.glb` suffix changes | gltf miss | `option:suffix_is_glb` |
| Algorithm behavior changes | miss after bump | `algo` field is the bump point |
| `--no-cache` / `LILA_NO_CACHE=1` | bypass (compute, no store) | cache disabled |
| `--clean-cache` or delete `.lilacache` | next run cold | cache root removed |

## Measured benchmark (x86_64 VM, 2026-12-29)

From `bash lila_engine/scripts/test_O3_build_cache.sh` section 8: wall-clock
subprocess medians over 7 runs per phase on the generated multi-asset fixture
(glTF 4x4 grid with external `.bin`, nav 8x8 floor+wall scene, 0.50 s WAV,
37 KB WGSL, cart with `gltf_file`+`nav_file`+`sfx from`). Cold/clean wipe
`.lilacache` before each timed run; warm runs hit the stored entry. Times in
milliseconds and include process start; **timings are noisy**.

| Step | Cold median | Clean median | Warm median | Delta (warm - cold) | Cold min | Warm min |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| wavfit | 22.766 | 23.087 | 2.730 | -20.036 | 18.616 | 2.129 |
| gltf | 2.502 | 2.895 | 2.056 | -0.446 | 2.244 | 1.849 |
| nav | 2.497 | 2.415 | 2.129 | -0.368 | 2.293 | 1.774 |
| wgsl | 7.677 | 8.505 | 2.624 | -5.053 | 7.475 | 2.311 |

Identity result from the same gate: cold, clean and warm produced identical
sha256 for `wavfit.txt`, `mesh.lilamesh`, `nav.linav`, `shader.wgsl` and
`game.libyte`, and the 30-frame runner state hash was pinned to
`0x82C138D696DFA04B` for all three.

Honest benefit: repeated unchanged runs save the measured compute on this
fixture — about 20 ms for wavfit, about 5 ms for wgsl, and under 0.5 ms for
the tiny glTF/nav fixtures (near process-start noise; clean vs cold differ by
about the same amount). Larger assets should save more, but no unmeasured
speedup is claimed. On a warm multi-asset build, only the `sfx from:` wav fit
is a cache hit; the cart compile/pack and `gltf_file`/`nav_file` reads still
run. The gate checks correctness and byte identity, not speed.

## Not verified

- Concurrent/parallel builds writing the same entry at once (atomic
  temp+rename is intended to avoid partial reads; no lock or stress test).
- Network/shared filesystems where `rename` atomicity or visibility differs.
- ARM64 (only x86_64 was measured/run).
- Disk full, permission errors, read-only cache roots (store failures are
  silently skipped; lookup failures are misses), cache corruption during a
  read, or multi-user shared cache.
- Cache size growth/eviction; users clean with `--clean-cache` or by deleting
  `.lilacache`.
- SHA-256 collisions (assumed infeasible).

## Gate

`lila_engine/scripts/test_O3_build_cache.sh` — 57 pass, 0 fail; covers
cold/clean/warm byte identity and state hash, copy/path/mtime hit, truncated
and checksum-flipped and wrong-format-version entries as misses, wrong tool
version miss, nav `--cell` option miss with changed output, wgsl `--name`
option miss, glTF external buffer change miss, `--no-cache` bypass,
`--clean-cache`, and prints the timing table. `--sabotage` simulates a stale
baseline `.linav` after a nav option change, lands a marker, and exits 107
after the inner gate fails.

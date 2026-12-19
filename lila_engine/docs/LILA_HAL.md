# liblila_hal — minimal deterministic hardware abstraction layer

Slice 5 adds a small, self-contained game/host API: **15 entry points** in
`runtime/src/lila_hal.zig`, exported with identical names from the C bridge
(`runtime/src/lila_c.zig`, declarations in `hosting/include/lila.h`) and from
the WASM module (`runtime/src/wasm.zig`). `liblila_dom` remains layered on the
same shared pure helpers and its selectors/ABI are unchanged.

The HAL owns no private simulation state. The simulation is the existing flat
10 Hz/60 Hz deterministic engine (`core.zig` / `engine.zig` / `timetravel.zig`);
presentation and audio submissions are small, fixed, module-local queues that
are **never hashed and never snapshotted**.

## ABI conventions

* C ABI: integer types are `int32_t`, `uint32_t`, `uint64_t`, `uintptr_t`;
  pointer arguments are `const uint8_t *` / `uint8_t *` / `int16_t *` with a
  byte or element count.
* WASM ABI: the same 15 export names. Pointer arguments become **linear-memory
  byte offsets** (i32); the byte/count lengths stay as given. `pull_audio`
  takes an offset aligned to 2 bytes (i16). `lila_hal_snapshot_size` returns
  `i32` in WASM and `uintptr_t`/`usize` in C.
* `spec/render_spec.toml` declares all 15 as `[[host_intrinsic]]`
  rows (`group = "hal"`, `public = true`); `compiler/src/gen_host_abi.zig` and
  the other generated files are produced by `cargo build`, never hand-edited.
* Version: `lila_hal_version()` returns `1`.
* One module instance per process/WASM instance. Module-local queues are not
  reentrant or thread-safe.
* No libm: presentation rasterization and audio synthesis are integer-only
  (Q8.8 geometry, 5x7 bitmap glyphs, the 4096-entry Q15 sine LUT), so C,
  WASM, C-AOT and LLVM-AOT tiers produce byte-identical output.

## Call surface

### Lifecycle

| Call | C signature | WASM signature |
|---|---|---|
| `lila_hal_init` | `int32_t lila_hal_init(const uint8_t *blob, uintptr_t len)` | `(i32 off, i32 len) -> i32` |
| `lila_hal_version` | `int32_t lila_hal_version(void)` | `() -> i32` |

* `lila_hal_init(blob, len)` copies up to 1 MiB of cartridge bytes into the
  HAL's internal loader buffer, clears the presentation queue, resets the
  spatial voice table and budget counters, and loads the cartridge through the
  deterministic engine loader. Returns `0` on success, `ERR_TOO_BIG` when
  `len == 0` or `len > 1 MiB`, otherwise the engine loader error code. A
  successful init is a fresh-game boundary: frame 0, state hash 0-state,
  queues empty.
* `lila_hal_version()` returns `1`.

### Simulation and rollback

| Call | C signature | WASM signature |
|---|---|---|
| `lila_hal_read_input` | `uint32_t lila_hal_read_input(void)` | `() -> i32` |
| `lila_hal_step_tick` | `int32_t lila_hal_step_tick(void)` | `() -> i32` |
| `lila_hal_state_hash` | `uint64_t lila_hal_state_hash(uint32_t frame)` | `(i32 frame) -> i64` |
| `lila_hal_snapshot_size` | `uintptr_t lila_hal_snapshot_size(void)` | `() -> i32` |
| `lila_hal_snapshot_save` | `int32_t lila_hal_snapshot_save(uint8_t *dst, uintptr_t len)` | `(i32 off, i32 len) -> i32` |
| `lila_hal_snapshot_load` | `int32_t lila_hal_snapshot_load(const uint8_t *src, uintptr_t len)` | `(i32 off, i32 len) -> i32` |

* `read_input()` returns the current deterministic input word
  (`core.ADDR_INPUT`). Bits 0..15 are the key mask; touch fields occupy the
  higher bits (bit 16 active, bits 17..23 x/0.5, bits 24..30 y/0.375). It is a
  pure read and changes nothing.
* `step_tick()` clears the presentation command queue, advances the engine by
  one fixed 60 Hz tick (`engine.frame()`), and returns the new frame counter
  (`int32_t`). Audio voices are **not** cleared by a tick; they remain queued
  until consumed by `pull_audio` or reset by `init`.
* `state_hash(frame)` returns the incremental two-level Merkle state hash
  (same definition as `lila_state_hash` / `lila_state_hash_abi`) for frame
  `frame`. Pass the frame number returned by `step_tick`. It hashes the full
  flat simulation image (including DOM hidden arrays and the DOM-JS heap) and
  never includes HAL presentation/audio module state.
* `snapshot_size()` returns the exact LSA1 image length: 44-byte header + flat
  memory (`MEM_SIZE`, profile dependent) + physics/travel trailer.
* `snapshot_save(dst, len)` serializes the full deterministic state as LSA1
  (magic/version, frame, memory size, schema signature, counters, memory
  image, trailer). Returns `0` on success, `-1` when `len` is too small. It
  does not include presentation commands or audio voices.
* `snapshot_load(src, len)` validates magic, version, size and schema,
  restores the memory image and travel state, clears the presentation queue,
  and returns the stored frame number (`>= 0`) or `-1` on failure (setting
  `lila_last_error` to the SNAP error code). Module-local audio voices are not
  part of the snapshot and are left untouched.
* Rollback guarantee: `save@F -> step -> load -> step` reproduces the same
  state hash and state bytes as `save@F -> step` on every C/WASM/AOT tier.

### Presentation submissions

All submissions append to one shared fixed queue of **256 commands**. They
validate `count` and buffer length before appending and return `-1` on
overflow/malformed input without partial silent corruption. Records are
little-endian packed bytes. Coordinates are signed Q8.8 fixed point
(256 = 1 pixel). Colours are packed `RGBA8888` (`0xRRGGBBAA`; alpha 255 opaque,
0 transparent).

| Call | C signature | WASM signature |
|---|---|---|
| `lila_hal_submit_meshlets` | `int32_t lila_hal_submit_meshlets(const uint8_t *records, uint32_t count)` | `(i32 off, i32 count) -> i32` |
| `lila_hal_submit_analytic` | `int32_t lila_hal_submit_analytic(int32_t kind, int32_t a, int32_t b, int32_t c, int32_t d, uint32_t rgba)` | same |
| `lila_hal_submit_hud_glyphs` | `int32_t lila_hal_submit_hud_glyphs(const uint8_t *records, uint32_t count)` | `(i32 off, i32 count) -> i32` |
| `lila_hal_submit_2d_quads` | `int32_t lila_hal_submit_2d_quads(const uint8_t *records, uint32_t count)` | `(i32 off, i32 count) -> i32` |
| `lila_hal_present_rgba` | `int32_t lila_hal_present_rgba(uint8_t *out, uint32_t out_len)` | `(i32 off, i32 out_len) -> i32` |

Record layouts (bytes, little-endian):

* **Meshlet — 28 bytes**: `[i32 x0][i32 y0][i32 x1][i32 y1][i32 x2][i32 y2][u32 rgba]`
  — one filled triangle in Q8.8 pixel coordinates.
* **HUD glyph — 20 bytes**: `[i32 x][i32 y][u32 codepoint][u32 scale][u32 rgba]`
  — `x,y` Q8.8 top-left; codepoint 32..126 uses the shared 5x7 bitmap font;
  `scale` is clamped to 1..8 pixels per dot.
* **2D quad — 20 bytes**: `[i32 x][i32 y][i32 w][i32 h][u32 rgba]`
  — axis-aligned rectangle in Q8.8 coordinates (negative `w`/`h` still covers
  the same span because the rasterizer normalizes it).

Guarantees and returns:

* `submit_meshlets(records, count)`: requires `count <= 256` and
  `count*28` readable bytes; queues each triangle in order; returns the total
  queued command count or `-1`.
* `submit_analytic(kind, a, b, c, d, rgba)`: `kind == 0` is a box with
  corners `(a,b)`..`(c,d)` (Q8.8); `kind == 1` is a circle centred `(a,b)` with
  radius `c` (Q8.8; `d` ignored). Returns the queued command index or `-1` for
  an unknown kind/queue full.
* `submit_hud_glyphs(records, count)`: requires `count <= 256` and
  `count*20` readable bytes; queues glyphs in order; returns total queued
  count or `-1`.
* `submit_2d_quads(records, count)`: requires `count <= 256` and
  `count*20` readable bytes; queues quads in order; returns total queued
  count or `-1`.
* `present_rgba(out, out_len)`: requires `out_len >= 12288` (64x48 RGBA8888),
  otherwise returns `-1`. It initializes the buffer to opaque black
  `(0,0,0,255)` and rasterizes every queued command in submission order with
  integer source-over alpha blending:
  `dst' = (dst*(255-a) + src*a) / 255`. It returns `12288`. It does **not**
  consume the queue; repeated calls produce identical bytes until the queue is
  cleared by `step_tick`/`init`/`snapshot_load`.

### Spatial audio

| Call | C signature | WASM signature |
|---|---|---|
| `lila_hal_play_spatial_voice` | `int32_t lila_hal_play_spatial_voice(int32_t src_x, int32_t src_z, int32_t listen_x, int32_t listen_z, int32_t gain_q8, int32_t wave, int32_t freq_hz, int32_t duration_ms)` | same |
| `lila_hal_pull_audio` | `int32_t lila_hal_pull_audio(int16_t *dst, uint32_t samples)` | `(i32 off, i32 samples) -> i32` |

* `play_spatial_voice(src_x, src_z, listen_x, listen_z, gain_q8, wave,
  freq_hz, duration_ms)` queues a deterministic voice in one of 16 fixed
  slots. Source/listener positions are Q8.8 world units. `gain_q8` is clamped
  0..256; attenuation is `256*256 / (256 + dist_px)` where `dist_px` is the
  integer Euclidean distance in pixels (`isqrt64`, floor). Pan is derived from
  the x offset and mono-folded by `256 - |pan|/2`. `wave` is clamped 0..3
  (0 sine via the shared Q15 `SIN_LUT`, 1 square, 2 sawtooth, 3 triangle);
  `freq_hz` is clamped 0..20000 and converted to the wrapping 32-bit phase
  step `freq*2^32/44100`; `duration_ms` is clamped 0..10000 and converted to
  `ms*44100/1000` samples. Returns the voice slot `0..15`, or `-1` when all 16
  slots are active. A slot with zero duration or zero final gain is reserved
  but immediately inactive.
* `pull_audio(dst, samples)` generates `samples` mono signed 16-bit PCM
  samples at 44100 Hz, mixes all active voices with integer arithmetic,
  clamps to `[-32768, 32767]`, consumes one sample of each voice's lifetime
  per output sample (voices end automatically and free their slot), and
  returns `samples`. Inactive slots contribute silence. Calling `pull_audio`
  is deterministic and does not touch simulation state or the state hash.

## Relationship to liblila_dom

`liblila_dom` (`dom_2d.zig`) is layered on the same shared pure helpers from
`lila_hal.zig`: `glyphRows` (5x7 bitmap decode), `inputDown` / `inputPressed`
(input mask/edge decode), and the blend/fixed-pixel conventions. The DOM
selectors 26..64 and the hidden arrays `__dom_state`, `__dom_prog`,
`__dom_aux` keep their existing ABI and byte-exact output; the DOM gate hashes
are unchanged. No `liblila_hal` call is required to use `liblila_dom`, and no
`liblila_dom` call is required to use `liblila_hal`.

## Minimal host loop

```c
#include "lila.h"
uint8_t cart[N]; /* cartridge bytes */
uint8_t fb[64 * 48 * 4];
int16_t pcm[735];

if (lila_hal_init(cart, sizeof cart) == 0) {
    for (int f = 0; f < 300; ++f) {
        /* host sets input word, then advances one fixed tick */
        int32_t frame = lila_hal_step_tick();
        /* submit_* calls for this frame, then present */
        lila_hal_submit_2d_quads(quads, n_quads);
        lila_hal_present_rgba(fb, sizeof fb);
        lila_hal_play_spatial_voice(0, 0, 0, 0, 256, 0, 440, 500);
        lila_hal_pull_audio(pcm, 735);
        uint64_t h = lila_hal_state_hash((uint32_t)frame);
        (void)h;
    }
}
```

Everything above is deterministic: the same input word sequence, submissions
and ticks produce identical presentation pixels, audio samples and state
hashes across native Zig, WASM, C-AOT and LLVM-AOT.

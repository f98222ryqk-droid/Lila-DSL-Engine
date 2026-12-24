# Turbo Rush compare page (original vs Lila) — parity report

`web/turbo_compare.html` runs the original WebGL Turbo Rush game (left) and
the Lila cart on `lila.wasm` (right) side by side in one page. It starts both
from the same seed, sends the same input to both, steps both one 60 Hz tick at
a time, and shows a verdict that comes from the real comparison.

## Open it

```sh
scripts/serve_turbo_compare.sh          # port 8006 by default
# Turbo Rush compare page: http://127.0.0.1:8006/web/turbo_compare.html
```

No build step. The page uses files already in the repo: `web/turbo_rush.html`,
`web/lila.wasm`, `web/turbo_rush_s3.libyte` and
`demo/turbo_rush/turbo_rush_source.html`.

## What the page does

- **Left side**: the original WebGL game. The pinned file
  `demo/turbo_rush/turbo_rush_source.html` (sha256 pinned by
  `test_turbo_rush_full.sh`, 175,236 B, unchanged on disk) is fetched and
  loaded into an iframe in memory. A test shim runs before the game script:
  `requestAnimationFrame`, `performance.now`, `Math.random` (seeded PRNG with
  the chosen seed), `localStorage` (isolated in-memory copy, quiz off) and
  `AudioContext` (no audio in the harness) are replaced, and the WebGL context
  keeps its drawing buffer. A hook at the end of the game script exposes the
  closure state (state, time, speed, dist, score, coinsGot, hearts, boost, px,
  steer, playerY, vy, invuln, shake, combo, topSpeed, traffic/coins/ramps/
  magnets/parts counts).
- **Right side**: `web/turbo_rush.html?compare=1` — the same cart
  (`turbo_rush_s3.libyte`) and the same `web/lila.wasm`, in manual step mode.
  Normal mode (`web/turbo_rush.html`, `?auto=1`, `?frame=N`) is unchanged.
  Compare mode exposes `window.__LILA_COMPARE__` (`reset`, `step(mask)`,
  `read`), does not start a rAF loop and does not auto-step.
- **Shared controls**: seed (default 7), Start/Restart, Play/Pause, Step, Go
  to frame (runs both to frame N and stops), and live keyboard input captured
  on the page (`←/A`, `→/D`, `Space/W/↑` boost, `Enter/X` restart, `P`/`Esc`
  play/pause). Every tick applies the same logical input to both sides.
- **Readouts**: frame number of each side, state hash of each side, HUD values
  each version shows, identical pixel %, different pixel count, max channel
  delta, mean absolute channel delta, and a 512x384 diff heat map.
- **Verdict**: `MATCH (exact)` only when 100% of the 512x384 pixels are equal,
  max delta is 0, and the compared state values (frame, score, speed, coins)
  are equal. Any difference shows `DIFF` with the exact numbers beside it.
- **Test hook**: `window.__COMPARE__` exposes `ready`, `state()`, `metrics()`
  for the Playwright gate.

### Seed and input conventions (conservative choices)

- Seed N seeds the original's `Math.random` (the original has no seed
  parameter; its only random source is `Math.random`).
- The Lila cart has no host RNG seed hook. Seed N enters the Lila side the
  same way the runner and `web/turbo_rush.html?auto=1&seed=N` do: XOR
  `truncate(N * 0x9E3779B97F4A7C15)` into the first 8 input words. The compare
  page masks the cart's own pause bit (bit 4) out of that input because Pause
  is the shared master transport here, and it always sends the fire/start bit
  on frame 0. Why: with seed 7 the mix has bit 4 set, which left the cart in
  its PAUSED state when driven with explicit input (the first pick ran and
  measured all-zero HUD values); masking bit 4 and forcing start on frame 0
  fixed the harness. The cart, wasm and golden hashes are unchanged.
- Frame 0 is the start tick for both. The original starts `PLAY` in the start
  event and moves during its frame 0; the Lila cart consumes its frame 0 to
  create the entities and returns (`state = 1`), so its HUD speed is still 0
  at frame 0. This one-tick start difference is cart behaviour and cannot be
  changed without moving the pinned s3 hashes.
- The original's HUD is DOM (not in its canvas pixels); the Lila cart draws
  its glyph HUD inside the 512x384 canvas. Pixel comparison is therefore
  "original WebGL canvas vs Lila canvas including its drawn HUD".

## Measured parity (real headless Chromium, seed 7)

Measured by the `turbo_compare` leg of `scripts/test_browser_pages.sh` at
512x384 pixels (196,608 pixels per frame). The gate recomputes the pixel diff
itself from both canvases and compares it with the page's numbers.

| Step | identical pixels | diff px | max delta | mean abs delta | original state hash | Lila state hash |
|---|---|---|---|---|---|---|
| frame 0 (start) | 0.0000% (0) | 196,608 | 218 | 51.554 | `8ECCB1855B79D83B` | `8E8B0E2426FE4793` |
| frame 60 (no input) | 0.0000% (0) | 196,608 | 218 | 52.447 | `C257EB89941181BA` | `E5EE21800F67999D` |
| frame 150 (no input) | 0.0000% (0) | 196,608 | 218 | 52.002 | `FD54B951A7E9282D` | `0833112A03C59407` |
| frame 0 after Restart | 0.0000% (0) | 196,608 | 218 | 51.554 | `8ECCB1855B79D83B` | `8E8B0E2426FE4793` |
| frame 60 after real `ArrowRight` from frame 20 | 0.0000% (0) | 196,608 | 218 | 53.979 | `47EA97351029C70A` | `2F0A777949C496A9` |
| frame 61 (Step from 60) | 0.0000% (0) | 196,608 | 218 | 53.169 | `1DB6943395C98DBB` | `E683EAA9280B3618` |

HUD values read at the same steps:

| Step | original (DOM HUD) | Lila (SRAM HUD) |
|---|---|---|
| frame 0 | score 0 · speed 34 km/h · hearts 3 · coins 0 | score 0 · speed 0 · dist 0 · combo x0 · coins 0 |
| frame 60 | score 11 · speed 81 km/h · hearts 3 · coins 0 | score 57 · speed 82 · dist 20 · combo x2 · coins 3 |
| frame 150 | score 32 · speed 88 km/h · hearts 3 · coins 0 | score 78 · speed 87 · dist 56 · combo x2 · coins 3 |
| frame 60 + ArrowRight | score 11 · speed 81 km/h · hearts 3 · coins 0 | score 57 · speed 82 · dist 20 · combo x2 · coins 3 |

Restart with the same seed reproduces both frame-0 state hashes and the pixel
numbers exactly. Real `ArrowRight` input reaches both sides (original `px`
moves right; both state hashes change from the no-input frame-60 run). Step
advances both frames by one; Play runs both in lockstep and Pause stops both
on the same frame.

## Verdict: DIFF — exact parity is NOT achieved

The page never shows `MATCH (exact)` for the measured runs. It shows `DIFF`
with the numbers above.

What differs and by how much:

1. **Pixels (rendering)**: 0 of 196,608 pixels are identical on every measured
   frame; max channel delta 218; mean absolute channel delta 51.554 to 53.979.
   The original clears to `[158,217,245]` and draws with its WebGL shaders and
   camera; the Lila cart renders through the Mosaic/Canvas2D stream with its
   own camera, colours, geometry and an in-canvas HUD. Even the sky/grass
   shades differ by more than 1, so no pixel matches.
2. **State / HUD (gameplay)**: the two sides are different simulations, not
   the same code path. Speed is close (81 vs 82 km/h at frame 60, 88 vs 87 at
   frame 150) but score (11 vs 57 at frame 60, 32 vs 78 at frame 150), coins
   (0 vs 3), start behaviour (frame 0 speed 34 vs 0) and HUD fields (original
   has hearts; Lila SRAM has dist and combo) differ. State hashes use
   different state spaces and algorithms (original harness hash over the
   exported closure fields; Lila engine `lila_state_hash`), so they never
   match.
3. **What was fixed in this slice** (no golden hash moved):
   - `web/turbo_rush.html` gained an opt-in `?compare=1` manual step mode
     (no rAF loop, no autostep) with `__LILA_COMPARE__`; normal play and
     pinned frame-150 hash are unchanged.
   - the compare page harness: in-memory seeded/steppable original, identical
     512x384 canvas size on both sides, same logical input mapping to both,
     seed-mix pause-bit masking (see above), restart determinism, honest
     verdict and heat map.
   - no cart, wasm, compiler or runtime file was changed.
4. **What is left (not fixed here)**: exact state/pixel parity. The right side
   is the S3 Lila cart (`turbo_rush_s3.libyte`, the cart `web/turbo_rush.html`
   runs; it has SRAM HUD readouts and the `lila_turbo_frame` canvas), not the
   transpiled sim cart `turbo_rush_sim.libyte` used in the `lila_demo.html`
   tab. The S3 cart's scoring, coin spawning, start tick and renderer are
   pinned by `test_turbo_rush_mosaic_s3.sh` (`0x0B6BC0DFAF30037E`, PPM/WAV
   pins) and the state gate; changing them would move golden hashes, which
   this slice forbids. Rendering differences between WebGL and Mosaic are a
   separate question and are measured above, not hidden.

## Browser gate leg and sabotage

`scripts/browser_pages.mjs` leg `turbo_compare` opens
`/repo/web/turbo_compare.html` and checks: frame 0, frame 60, frame 150, frame
0 after Restart, frame 60 after real `ArrowRight`, frame 61 after Step, Play/
Pause lockstep, heat map pixels, real state hash/HUD readouts, both canvases
512x384, page pixel numbers equal the gate's independent pixel diff, and the
verdict is `DIFF` and quotes the measured numbers. It records the measured
numbers in the gate log (`MEASURED ...` lines).

Sabotage twin: the server serves `web/turbo_compare.html` with the verdict
line replaced by `const ok = true; /* SABOTAGE: fake MATCH */`. The gate first
asserts the mutated file was really served (hit count + marker), then asserts
the leg fails and the specific assertion
`verdict is DIFF and matches the measured numbers` fails. A fake `MATCH` is
therefore rejected by the gate.

NOT VERIFIED: real hardware GPU and display scaling (measurements use
SwiftShader at device pixel ratio 1), sound output (audio is off in the
harness), real mobile/touch input, and key auto-repeat.

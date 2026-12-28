# E9b — Runtime oracle (partial E9 runtime half)

Commit base: `992727a4eab3914cef07e09c6316b07226caf65b` (E9 static VDG).
Design rule: report only what was executed and observed; anything not built is
named below, not claimed.

## What is built

### 1. `DifferentialHost` (Rust, `compiler/src/opt/diff_host.rs`)

One trait:

```rust
trait DifferentialHost {
    fn name(&self) -> &str;
    fn reset(&mut self, seed: u64, clock: HostClock) -> Result<(), String>;
    fn step(&mut self, input: &HostInput) -> Result<Observed, String>;
}
struct Observed { tick, state_hash, frame_rgb, ui_text, pcm }
```

Two real drivers currently implement it, forming the Star Catcher host pair:

- `Lua54Host` — unmodified stock Lua 5.4.7 (`$HOME/.local/lua/lua`) running the
  game file through `tests/e9/e9_hud_harness.lua` (`init()` then N `update()`).
- `LilaRunnerHost` — LILA native runner (`build/e9/runner_on`, built from
  `runtime/src` with `LUA=true`) executing the cart compiled by `lilac build`
  from the same `.lua` game source, with `--noauto --no-audio --frames N`.

The Turbo Rush pair reuses the existing Chromium CDP host in
`scripts/turbo_diff_fuzz.mjs` (original unmodified page in one Chromium browser
vs `web/js_cart.html?compare=1&gl=real` in a second browser). It is exposed in
the same report shape by the optional `--e9-oracle` mode; it is not routed
through the Rust trait. No second CDP layer was written.

`lilac e9-oracle ...` drives the Rust pair and emits the unified report as text
and `--json`:
`leftHost`, `rightHost`, `ticks`, `seed`, `clock`, and `channels` with
`state`, `visual`, `ui_text`, `audio` each carrying `status`
(`pass` / `fail` / `unavailable`), `checks`, `firstTick`, and detail.

### 2. Clock and RNG

- Turbo Rush: already present from E5 in `scripts/turbo_diff_fuzz.mjs` — the
  host-fed clock sets a non-zero origin and an exact f64 timestamp per tick on
  both pages (`originMs`, varied dt pattern), and a seeded xorshift32 RNG is
  injected on both sides and reset per run. The E9b clean Turbo runs use
  `r1_base40`, `r2_steer`, `r7_pointer`, `r8_touch`, `r9_click` (mixed clock
  origins/dt, pointer/touch/DOM-click inputs).
- Star Catcher: the Rust oracle passes `seed=148`, `clock origin=12345 ms`,
  `dt=1000/60 ms` to both hosts. Star Catcher has no clock/RNG API, so these
  values are recorded in the report but the game does not read them. No new
  cross-host RNG shim was added for Lua.

### 3. Unified 4-channel oracle — real vs missing

| Pair | state | visual | ui_text | audio |
|---|---|---|---|---|
| Star Catcher: stock Lua 5.4.7 vs LILA native runner | **real**: FNV-1a-64 over sorted normalized HUD numeric tokens, 30/30 checks PASS | **unavailable**: no framebuffer captured | **real**: ordered normalized `E9HUD` token lines, 30/30 checks PASS | **unavailable**: game emits no audio |
| Turbo Rush: original Chromium page vs LILA js_cart Chromium page | **real**: existing canonical state hash, 37 checks PASS | **real**: existing pixel region predicates + player body bbox `tolerance=2px` + 8×8 block mean RGB `maxDelta<=1.0`, 296 checks PASS | **real**: existing DOM text fields (ordered JSON equality), 444 checks PASS | **unavailable**: game emits no audio |
| Audio fixture: `demo/audio_mixer.lila` interpreter vs wasm | unavailable (audio-only comparison) | unavailable | unavailable | **real**: WAV bytes + software PCM compare, 176444 bytes / 88200 samples each, `diff_samples=0`, `max_abs=0`, `rms_diff=0.000000`, sha256 `1989406712026fd48492fa855f19df647e0f13fe7c32709acc17aace08bea3d0` |

The visual tolerance is the rule already used by the existing
`scripts/turbo_diff_fuzz.mjs` browser oracle (pixel predicate thresholds from
the 24-row oracle, bbox 2px, block mean 1.0); no new looser tolerance was
introduced. `scripts/browser_pages.mjs` uses ULP budget 8 on structural call
fields and remains its own gate.

Audio has no sound card and no listening test. The channel is proven on the
existing audio fixture carts: interpreter `--mix-wav` output and
`scripts/wasm_audio_mix.mjs` output are byte-identical. Neither Turbo Rush nor
Star Catcher emits audio; their audio channel is reported `unavailable` with
0 checks, never `pass`.

### 4. Runtime sabotage legs (`scripts/test_e9_oracle.sh`)

All three apply to fixtures under `tests/e9/`; each is asserted landed (file
sha differs from baseline and the mutation is present at the expected place)
before its kill is counted.

| Leg | Mutation | Landed evidence | Oracle result |
|---|---|---|---|
| (a) float op order | `px = px + vx * 0.05` → `px = (px + vx) * 0.05` in `tests/e9/star_catcher_hud_float.lua` | sha `1d4ceab0…4e8a` vs base `c9c28c08…573d`; mutated line present, base line absent | exit 3; `state` FAIL at tick 0 (30 checks), `ui_text` also FAIL; channel state in failed channels |
| (b) UI HUD order | swapped the two `print("E9HUD", ...)` lines in `tests/e9/star_catcher_hud_ui_swap.lua` | sha `fd306a14…c665`; first line now `ST`, order differs from base | exit 3; `ui_text` FAIL at tick 0 while `state` PASS; failed channels exactly `["ui_text"]` |
| (c) audio order | swapped burst voices between `frame == 2` and `frame == 12` in `tests/e9/audio_swap.lila` | sha `9a5701bc…39a4` vs baseline `f5fc5ed4…4109`; frame 2 now plays right voice 1, frame 12 plays left voice 0 | audio oracle exit 3; `audio` FAIL with byte/sample differences |

Gate `scripts/test_e9_oracle.sh`: **PASS=19 FAIL=0** (`build/e9/gate_run2.log`).

## Not built (named gaps)

- **Auto-input discovery** from live page/cart (enumerating keys, pointer,
  touch, DOM click, restart key from what the cart actually reads): not built.
  The Turbo E9 oracle runs the existing checked-in E5 scripts (`r1_base40`,
  `r2_steer`, `r7_pointer`, `r8_touch`, `r9_click`); no channel enumeration was
  added.
- **Coverage-guided fuzzer** growing inputs from discovered channels: not
  built. The existing fixed-run E5 differential fuzzer is unchanged in default
  mode and remains green.
- **Automatic delta-minimizer** (shortest input list / shortest tick count)
  and **diverging-tick-to-VDG-node mapping** (`lilac vdg --json` SSA node ids
  for the subgraph feeding the differing observable): not built. The oracle
  currently reports the first failing tick and channel only; the static VDG in
  `lilac vdg` can be run separately on the pair.
- Star Catcher visual and audio channels: not applicable to the game and still
  `unavailable`. Turbo audio: not applicable, `unavailable`.
- Rust `DifferentialHost` drivers exist only for the Lua pair; the Turbo pair
  is driven by the existing JS CDP host with an E9 report mode.

## Gates run for E9b

Existing gates (all green, no assertions/pins/goldens changed):

- `cargo test --release` (from `compiler/`): 461 passed / 0 failed; binary tests 195 passed / 0 failed / 2 ignored.
- `scripts/test_state_gate.sh`: 90/90 hashes and 9/9 snapshots match golden.
- `scripts/test_fp_rules.sh`: PASS.
- `scripts/render_gate.sh --strict`: ALL GREEN.
- `scripts/test_turbo_diff_fuzz.sh`: PASS 9 FAIL 0 (default mode unchanged, all 6 sabotage legs green).
- `scripts/test_vdg_gate.sh`: PASS 22 FAIL 0.
- `scripts/test_e9_oracle.sh`: PASS 19 FAIL 0 (`build/e9/gate_run2.log`).

Gates E9 skipped, now run:

- `scripts/test_turbo_rush_full.sh`: result **PASS 49 FAIL 0**, including browser oracle 24/24 rows, 2600/2600 trajectory frames with 0 divergences, trajectory/oracle sabotage kills, timing and memory (`build/e9/gate_turbo_rush_full.log`).
- `scripts/test_browser_pages.sh`: checks **PASS 182 FAIL 0 SKIP 0**, sabotage legs **16 landed+killed / 16 (bad 0)**, RESULT PASS; transpiled pixel identity **100.0000%** at frames 0, 60 and 150 (196608 px each, diff 0), call float budget max ULP **8.000** at frame 150 (frames 0/60: 1.000 / 2.000) (`build/e9/gate_browser_pages.log`).

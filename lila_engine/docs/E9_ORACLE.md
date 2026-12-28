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


---

# Slice E9c — auto-input discovery, coverage-guided fuzzer, delta-minimizer + VDG mapping

E9c builds the three gaps named in the E9b section above. The E9b 4-channel
oracle and its PASS 19/0 gate are unchanged; the E5 fixed-run fuzzer default
mode and `scripts/test_turbo_diff_fuzz.sh` are unchanged.

## 1. Auto-input discovery (`--e9-discover`)

Instrumentation is in the shared DOM-JS runtime (`runtime/src/dom_js.zig`),
compiled in only for the glreal wasm (`runtime/src/wasm_domjs.zig` exports
`lila_js_trace_*` and `lila_js_cover_*`; the pinned default
`web/lila_domjs.wasm` sha256 `fc9fc5e7…a1b3` is untouched):

- `addListener` logs `LISTEN|type|target` for every listener the cart registers.
- Key dispatch logs `KEYD|bit|down/up|key` when a matching keydown/keyup
  listener exists; event-object `getProp` logs `READ|prop|eventType|value` for
  `key`, `code`, `clientX`, `clientY`, `pointerId`, `pointerType`, `button`.
- Host pointer/click dispatch logs `POINTER|type|target|…` and
  `CLICK|id|dispatch`.
- `web/js_cart.html` exposes this as `traceEnable/traceReset/traceRead` on
  `__JS_COMPARE__` (unsupported on the default wasm).

`scripts/turbo_diff_fuzz.mjs --e9-discover <json>` opens the original pinned
Turbo page with `installShim({discover:true})`, which wraps
`EventTarget.prototype.addEventListener` and records every listener
registration and invocation (event type, key/code, pointer fields, element
target id). It then:

1. Probes each of the 10 runtime key bits one at a time through the cart. A key
   is "discovered" only if the cart trace shows `KEYD` for that bit and a
   `READ key` returning the key value. It is `edge` if keydown alone changes
   original page `state` (MENU→PLAY or OVER→PLAY), otherwise `held` when both
   keydown and keyup are read. The same probe on the original page confirms
   the page's key listener is invoked for exactly that key.
2. Probes canvas pointer steering, `boostBtn` pointer, and touch pointer with
   real coordinates (boostBtn rect read from the live page). A pointer/touch
   channel is recorded only when the cart trace shows `POINTER` plus consumed
   `clientX/clientY/pointerId` (touch also `pointerType=touch`). Touch is
   delivered as PointerEvent `pointerType=touch`; no touchstart/touchmove
   listeners exist, and the report records that observation.
3. Enumerates DOM click ids from listeners registered on the original page and
   in the cart, reads each element's live bounding rect, dispatches
   `__ORIG_CLICK__(id)` and `hostClick(id)` and records a channel only if the
   page listener is invoked and the cart accepts the click (`hostClick rc=1`
   plus `LISTEN click id`/`CLICK id`).
4. Probes discovered keys from `state=OVER` on the original page; the key that
   moves state to PLAY is the restart key (`restart.enter`, Enter).
5. Writes `build/e9c/discovered_channels.json` with every channel, its
   `detectedBy` trace evidence, trigger kind, consumed flags, rects and the
   discovery run that saw it.

Real discovery result (`build/e9c/gate_min/disc.json`, 34 channels):

| Kind | Channels | How found |
|---|---|---|
| keys (10) | ArrowLeft, ArrowRight, ArrowUp, ArrowDown, Space, w, a, b, Escape = held; Enter = edge | cart KEYD bit 0..9 + READ key keydown/keyup; original page listener invoked; Enter keydown changes MENU/OVER→PLAY |
| pointer (2) | `pointer.canvas.steer` (canvas pointerdown/move/up, mouse), `pointer.boost` (boostBtn pointerdown/up, rect edge) | cart POINTER + READ clientX/clientY/pointerId; original listener registration |
| touch (1) | `touch.canvas` (pointerType=touch, pointerdown/move/up) | cart POINTER(pointerType=touch) + READ pointerType/clientX/clientY; no touch* listeners registered |
| clicks (20) | againBtn, clearSetBtn, copyReport, dlBtn, dropZone, gearBtn, heartModeBtn, loadBtn, menu, modeHeart, modeSlow, muteBtn, pauseBtn, quizModeBtn, restartBtn, resumeBtn, startBtn, teach, teachClose, tplBtn | original page listener invocation + live getBoundingClientRect; cart LISTEN click id + hostClick rc=1 |
| restart (1) | `restart.enter` (Enter) | original page probe state=OVER → PLAY on Enter; cart trace confirms Enter read |

The fuzzer reads this JSON; fixed mask lists are no longer its source of truth
(the existing E5 fixed runs remain as their own default-mode regression).

## 2. Coverage-guided fuzzer (`--e9-fuzz <discovered.json>`)

Signal is real coverage from `runtime/src/cover.zig` (the same map `vm.zig`
updates through `cover.branch`/`cover.edge`): `lila_js_cover_filled`,
`lila_js_cover_events`, `lila_js_cover_distinct`, and the 64 KiB `cover.map`
slots read by `coverRead()` in `web/js_cart.html`. No random guess is labelled
coverage. `coverReset()` is called before each run and `coverRead()` after it.

Generation starts from discovered channels: a base run per seed contains the
discovered start key (`enter`, tick 0), then candidates are mutated from the
discovered keys/pointers/touch/clicks with a deterministic mulberry32 stream
keyed by `(seed, candidateIndex)`. An input is kept only if its cover map adds a
previously unseen slot; kept runs become the parent for the next candidate,
dropped runs are not extended. The gate runs seeds 11 and 22, 2 candidates per
seed, 12 ticks/run (same seed gives identical runs, coverage counters and
totals; wall time excluded).

Real gate numbers (`build/e9c/gate_min/fuzz_a/e9_fuzz.json`):

| Seed | Runs | Kept | Dropped | New cover slots per run | cover.filled | cover.events | Checks |
|---|---|---|---|---|---|---|---|
| 11 | 3 (base+2) | 2 | 1 | 55, 1, 0 | 55, 56, 56 | 33600, 34787, 34799 | 330 |
| 22 | 3 (base+2) | 3 | 0 | 0, 5, 1 | 55, 60, 61 | 34140, 34554, 35291 | 330 |
| total | 6 | 5 | 1 | — | max 61 | max 35291 | 660 |

Totals: 72 ticks, 24 samples, 660 checks, 0 mismatches, 62 unique coverage
slots, wall 22.110 s (run `fuzz_a`; repeat run `fuzz_b` wall 21.996 s; identical
selection/coverage). `--e9-max-candidates`, `--e9-ticks` and `--e9-seeds` are
CLI-overridable; defaults remain off, so the existing E5 invocation is
unchanged.

## 3. Delta-minimizer and VDG mapping (`--e9-minimize`)

Triggered on the first mismatch in a run. The minimizer is deterministic and
bounded: **at most 48 candidate evaluations and 400 tick-steps** (`boundReached`
is reported). Each evaluation reloads the pinned original page, resets the cart,
and steps tick by tick comparing canonical state, DOM text and (for visual
divergence) the same pixel predicates/bbox/block fingerprint as the oracle.

Search: greedy deletion of whole discovered-channel units (inputs/pointer/
clicks) while the candidate still fails; binary search for the shortest failing
tick count; one-tick pulse shrink for held key segments; another unit-removal
pass at the short tick count. Output is a runnable JSON reproducer plus:

- exact printed command with a seed, e.g.
  `node scripts/turbo_diff_fuzz.mjs --e9-repro build/e9c/gate_min/min_sab/e9c_minimal_repro.json --e9-seed 148 --out build/e9c/gate_min/min_sab --e9-expect-fail`
- diverging tick, channel, check and detail;
- `lilac vdg --left <clean.ssa.json> --right <mutated.ssa.json> --frontend-left js_html5 --frontend-right js_html5 --json <out>` mapping
  nodes for the subgraph feeding the differing observable. Mapping entries
  carry node id, tier, left/right term and reason; nodes whose reason is
  inconclusive/unmatched/absent/not proved are listed as `unproved` and named.
  If the pair yields no mappings, the status is `unproved` and the report says
  so rather than inventing a node. (Observed: a `keySteer`-expression swap alone
  produced 0 VDG mappings, reported `unproved`; the gate's steering→px
  coefficient corruption produces real mappings.)

Gate sabotage (`scripts/test_e9_minimize.sh`): runtime steering-bit swap
`TURBO_DIFF_FUZZ_SABOTAGE=e9_key_mutate` on the cart side, asserted landed in
the log before counting; the original HTML pin stays `b331a246…b396`. The VDG
copy is a deliberate `px` steering scale change `10.5 → 9.5` in a temp copy of
the pinned HTML (sha `599b6fe1…`), asserted different from the original pin.

Real minimizer result (`build/e9c/gate_min/min_sab/e9c_minimizer.json`):

- original: seed 148, 24 ticks, 2 inputs (`enter` 0..1, `left` 8..18)
- minimal: **9 ticks**, 2 inputs (`enter` 0..1, `left` 8..9), 2 units; `evals=11`,
  `tickSteps=123`, `boundReached=false`, wall 40.900 s
- diverging tick **8**, channel **visual**, check `pixel.canvasBlocks`,
  block mean RGB maxDelta 2.580 (original vs cart)
- printed command reruns with exit 3 and a mismatch
- VDG status **mapped**, 4 tier-2 diverged nodes (no unproved nodes):
  `jsf_184_q@b262.r4961`, `jsf_184_q@b265.r4976`, `jsf_184_q@b265.r4979`,
  `jsf_184_q@b265.r4980` — each reason `operation-tree/width divergence (f64)`,
  left term with constant `4025000000000000` (`10.5`) vs right
  `4023000000000000` (`9.5`) in the steering→px expression.

Deliberate stub leg (`TURBO_DIFF_FUZZ_MINIMIZER_STUB=1`) produces
`stub=true`, `evaluations=0`, no shrink; the same `accept_min` check rejects it,
so the gate fails if the minimizer is a stub. The corruption is asserted landed
first (log contains `SABOTAGE landed: e9_key_mutate`), then the kill is counted.

Gate `scripts/test_e9_minimize.sh`: **PASS=10 FAIL=0** (`GATE_RC=0`).


## E9c gate sweep (run one gate at a time, logs in `build/e9c/sweep/`)

- `cargo test --release` (from `compiler/`): 461 passed / 0 failed (lib); 195 passed / 0 failed / 2 ignored (bin); `CARGO_RC=0`.
- `scripts/test_state_gate.sh`: 90 hashes match golden, 9/9 snapshots; PASS.
- `scripts/test_fp_rules.sh`: PASS (float rules IEEE default, FTZ/DAZ cleared, canonF32, fast math off).
- `scripts/render_gate.sh --strict`: OPT_RENDER GATE ALL GREEN (mosaic 26/26).
- `scripts/test_turbo_diff_fuzz.sh`: PASS 9 FAIL 0.
- `scripts/test_vdg_gate.sh`: PASS 22 FAIL 0.
- `scripts/test_e9_oracle.sh`: PASS 19 FAIL 0.
- `scripts/test_e9_minimize.sh` (new E9c gate): PASS 10 FAIL 0.
- `scripts/test_turbo_rush_full.sh`: PASS 49 FAIL 0 (browser oracle rows 24/24, trajectory 2600/2600 frames 0 divergences, sabotage kills, timing and memory).
- `scripts/test_browser_pages.sh`: checks PASS 182 FAIL 0 SKIP 0; sabotage 16/16 landed+killed; RESULT PASS; transpiled pixel identity 100.0000% at frames 0/60/150 (196608 px each, diff 0); call float budget max ULP 8.000 at frame 150 (frames 0/60: 1.000 / 2.000).

Pins unchanged: original HTML `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`; default wasm `fc9fc5e735c10fbf0e5932b393c493ab66c70778d7957728241c13dfa203a1b3`; cart `0c6058ae56a9099ede7dc61f2b6dba80421d359ad0daeb3010223d6abbf9e5c1`. No gate assertions loosened, no golden re-recorded.

Heavy gate note: the first `test_turbo_rush_full.sh` run was interrupted by a Cloud runner restart at section 8a; its temporary `engine_config.zig` profile was restored from the gate's own backup and the gate was rerun from the start (logs: `rush_full_interrupted.log`, `rush_full.log`).

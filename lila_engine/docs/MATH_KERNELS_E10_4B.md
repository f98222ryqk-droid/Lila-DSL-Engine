# Slice E10.4b — live-page `?fastmath=1` runtime switch

Status: implemented on `agent/E10.4b`; opt-in switch wired on both Turbo Rush
routes; deployed from the branch to Vercel `lila-web` (production alias
`https://lila-web-one.vercel.app`).

## What changed

- `?fastmath=1` on `js_cart_ssa.html` and `js_cart.html` maps the default
  `lila_domjs_ssa.wasm` / `lila_domjs_glreal.wasm` to the opt-in fast-build
  Wasm (`lila_domjs_ssa_fastmath.wasm` / `lila_domjs_glreal_fastmath.wasm`)
  and calls `lila_fastmath_set(1)` before `lila_init()`. Without the parameter
  the page loads the same old Wasm bytes and the runtime flag stays off.
- The switch routes only `sin`, `cos`, `tan`, `atan2`, `exp`, `log` to
  `runtime/src/math_kernels.zig` (E10.4 pure-f32 kernels). Every other Math
  operation (`sqrt`, `pow`, `round`, `min`, `max`, ...) stays on the current
  path. With `FASTMATH=false` (the default build) `math_kernels.zig` is not
  linked and no fastmath export exists.
- `?diag=1` (existing SSA readout, plus the same minimal overlay added to
  `js_cart.html`) shows the active path:
  - off: `math path: current path`, `wasm: lila_domjs_ssa.wasm` (or
    `lila_domjs_glreal.wasm`)
  - on: `math path: E10.4 fast kernels (sin/cos/tan/atan2/exp/log) (?fastmath=1)`,
    `wasm: lila_domjs_ssa_fastmath.wasm` (or `lila_domjs_glreal_fastmath.wasm`)
  The legacy page also shows `aot: true` with the fast AOT Wasm.
- New opt-in runtime exports (only in `FASTMATH=true` builds):
  `lila_fastmath_set/get`, `lila_fastmath_trace_set`,
  `lila_fastmath_stats_reset/ptr/n`. The trace stats compare every routed
  call against the current `dom_js` path on the real cart values:
  6 rows (sin, cos, tan, atan2, exp, log) x 10 u32 values.
- Build flags: `scripts/build_web_js_wasm.sh` gains `--fastmath` and
  `--ssa`, and passes `--cart-lila` through to `scripts/wasm_aot_build.py`.
  The legacy fast AOT build uses `--cart-lila web/turbo_rush_html.lila` so
  its AOT cart matches the page's committed `web/turbo_rush_html.libyte`
  (length 543,042, AOT hash `0xe774075cc3b47f86`, `aot: true`). The default
  AOT builder input `turbo_rush/turbo_rush_html.lila` produces a different
  cart (540,906 B) and would make the page reject AOT for this build.
- `web/js_cart_ssa.html` also contains the existing `?diag=1` / DPR /
  context-loss changes from `agent/A12.5-ios` that were not yet on `main`;
  those hunks were included here because `?diag=1` did not exist on `main`.

Reproduce the two opt-in artifacts (default artifacts are not rebuilt):

```bash
cd lila_engine
export PATH="$HOME/.cargo/bin:$HOME/.local/zig:$PATH"
bash scripts/build_web_js_wasm.sh --ssa --fastmath web/lila_domjs_ssa_fastmath.wasm
bash scripts/build_web_js_wasm.sh --glreal --fastmath \
  --cart-lila web/turbo_rush_html.lila web/lila_domjs_glreal_fastmath.wasm
```

## Wasm artifacts and size (off / on / delta)

| artifact | off | on | delta | SHA-256 on |
|---|---:|---:|---:|---|
| legacy glreal | `lila_domjs_glreal.wasm` 6,511,042 B | `lila_domjs_glreal_fastmath.wasm` 6,556,149 B | +45,107 B | `38173c881e1263404b906a3ef5b473a5217652db49da958a6d65b7feeb3bda0b` |
| SSA | `lila_domjs_ssa.wasm` 7,878,613 B | `lila_domjs_ssa_fastmath.wasm` 7,957,827 B | +79,214 B | `3658a89b5d9880d9751ae01400925e01af56f40c1950a197196b26fc0f696312` |

Default hashes stay unchanged:
`lila_domjs_glreal.wasm` `c37a9e3f12ee11327a4b1c7c3b38c1ebe1b8e211fc980f7f4fb432bfe2c4aa79`;
`lila_domjs_ssa.wasm` `e280539b765eae08234411a4146902683fecf94112c2301de52d33274e9e99df`;
pinned `lila.wasm` `dc634d66db3c60b236fefc604105822cef64f2a7f7ec460cf2d7c29ddcaf427e`
(1,179,195 B, untouched). Default Wasm files expose no `lila_fastmath_*`
exports; both fast Wasm files expose the six-entry API.

## Switch off: zero drift

- Shipped default Wasm files are byte-identical (hashes above); pinned
  `web/lila.wasm` is untouched.
- `freeze_goldens.sh --check`: **124 files verified, zero drift**.
- No shader (`.wgsl/.glsl/.vert/.frag`), runner, old Wasm, `ffast`,
  `fmath64*`, `fmathex`, VM or AOT bridge file changed vs `main`.
- `test_export.sh --checks-only`: **PASS=34 FAIL=0**.
- Default host path loads the old Wasm and reports `math path: current path`
  in `?diag=1` on both routes.
- Default (off) state hashes with the fixed scripted input:

| route | 360 ticks | 900 ticks |
|---|---|---|
| SSA (`js_cart_ssa.html`) | `070D4B414C436A59` | `2DF575A1895B7B1D` |
| legacy (`js_cart.html`) | `343C8CF38C1774B7` | `B9BA31F19856C33D` |

The final 512x384 framebuffer hash is also unchanged off/on: SSA 900 ticks
`0x56411A2D08A17887`, legacy 900 ticks `0xC42D2108A73510A8` (360 ticks:
SSA `0x0C04B73B9342BCF2`, legacy `0x570BF26EB6D02D44`).

## Switch on: actual-cart per-kernel worst case

Measured with `scripts/e10_4b_probe.mjs` on the fixed 900-tick 60 Hz input
script, `--route ssa` and `--route legacy`, `ftrace=1`, counters reset at
tick 0. "diff calls" counts calls whose f32 result bits differ from the
current path. "max abs diff" is the exact maximum `|new - old|` on an actual
call; "same-sign ULP" is the maximum ordered-bit ULP distance for calls whose
outputs have the same sign (tiny values near zero inflate ULP; use max abs
diff as the magnitude). Sign flips are listed separately because old and new
land on opposite sides of zero.

| kernel | SSA calls | SSA diff calls | SSA max abs diff (at input) | SSA same-sign ULP / sign flips | legacy calls | legacy diff calls | legacy max abs diff (at input) | legacy same-sign ULP / sign flips |
|---|---:|---:|---|---|---|---:|---:|---|---|
| sin | 7,270 | 1,591 | 1.1920929e-7 (`x=0x406AAAB9`, 3.666670084) | 6,710,354 / 0 | 10,561 | 3,560 | 1.1920929e-7 (`x=0x406A6ABB`, 3.662764311) | 6,710,354 / 0 |
| cos | 5,470 | 233 | 1.1920929e-7 (`x=0x406D1E7F`, 3.704986334) | 239 / 4 | 968 | 16 | 5.5636107e-8 (`x=0x4096CBE4`, 4.712388992) | 46 / 4 |
| tan | 900 | 0 | 0 | 0 / 0 | 900 | 1 | 1.1920929e-7 (`x=0x3F0F8B71`, 0.560721457) | 2 / 0 |
| atan2 | 0 | 0 | 0 (not exercised) | 0 / 0 | 0 | 0 | 0 (not exercised) | 0 / 0 |
| exp | 1,800 | 0 | 0 | 0 / 0 | 0 | 0 | 0 (not exercised) | 0 / 0 |
| log | 0 | 0 | 0 (not exercised) | 0 / 0 | 0 | 0 | 0 (not exercised) | 0 / 0 |

Notes on the actual values:

- `sin`: the worst absolute difference is exactly `2^-23 = 1.1920929e-7`
  (1 ULP of a value near 0.5) at `x ≈ 3.666670` (SSA) and `x ≈ 3.662764`
  (legacy). At `x = π` (`0x40490FDB`) both results are tiny negative
  (`-1.51e-7` old vs `-8.74e-8` new, absolute difference `6.36e-8`), which
  is where the 6,710,354 same-sign ordered-bit ULP figure comes from.
- `cos`: 4 sign flips occur at the 3π/2 zero crossing; the worst absolute
  difference is 1 ULP near zero (SSA) or 5.56e-8 (legacy), never more than
  `1.1920929e-7`. The 239/46 same-sign ULP worst cases are also tiny values
  near zero.
- `tan` on SSA is bit-identical on all 900 calls. On legacy one call differs
  by 2 ULP (1.1920929e-7 abs) at `x ≈ 0.560721`.
- `exp` is bit-identical on all 1,800 SSA calls. The legacy cart made 0
  `exp` calls in this scripted run.
- `atan2` and `log` made 0 calls on both routes in this scripted run. The
  routing exists and is covered by the opt-in Wasm export surface; the
  Turbo Rush source has one `Math.atan2` call site (ramp landing) and no
  `Math.log` call. Their E10.4 synthetic bounds from the prior slice remain
  atan2 3 ULP and log 2 ULP; no actual-cart value difference was observed.
- For context, the E10.4 synthetic worst-case bounds against F2 are sin 2,
  cos 2, tan 3, atan2 3, exp 1, log 2 ULP; the table above measures the
  difference against the **current** `dom_js` path on actual cart inputs,
  not against F2.

## Visual result when on

`scripts/e10_4b_framediff.mjs` steps the default and fast pages in two
same-origin iframes in lockstep and compares every 512x384 RGBA framebuffer
(196,608 pixels) on every tick.

| route | changed frames / 900 | total pixel diffs (sum over frames) | first / last changed tick | worst frame | final tick 899 |
|---|---:|---:|---|---|---|
| legacy `js_cart.html` | **0** | 0 | none | none | pixel-identical |
| SSA `js_cart_ssa.html` | **202** | 1,970 | 340 / 852 | tick 521 | pixel-identical |

Details for SSA:

- First changed frame: tick 340, 2 pixels, largest channel delta 42/255,
  bbox `[191,136,192,142]` (probe capture; also the 1 changed sample in the
  360-tick gate run).
- Worst frame by pixel count: tick 521, **735 / 196,608 pixels = 0.37384 %**,
  largest channel delta 30/255, mean abs channel delta 0.001052/255,
  bbox `[137,67,412,327]`; first differing pixel `(198,67)` old `[72,76,89,255]`
  vs fast `[71,76,89,255]`.
- Worst channel delta: tick 549, 3 pixels, largest channel delta **58/255**,
  mean abs channel delta 0.000103/255, bbox `[164,97,251,184]`.
- Most changed frames are small: 20 of the 21 sampled changed frames in the
  360/900 probe captures had 1-37 differing pixels, usually one channel level.
- Changed ticks are concentrated at 340, 425-711, 744, 852; the final frame
  (899) and the 360-tick final frame are pixel-identical. State hashes differ
  when on (SSA 900: `DB42BDC9BBDBC1D4` vs default `2DF575A1895B7B1D`; legacy
  900: `CF613E01109F9D60` vs `B9BA31F19856C33D`) because the state hash
  covers memory bits that hold the changed math values even when the rendered
  pixels are identical.

Legacy 900-tick state hashes differ for the same reason, but every one of
900 frames and the final framebuffer are pixel-identical.

## Gate, sabotage and battery

`scripts/test_e10_4b.sh` returns **PASS=6 FAIL=0**:

1. artifacts: default/fast Wasm hashes and sizes pinned; default Wasm has no
   fastmath exports; fast Wasm has the 6-export API; Wasm size off/on/delta
   reported;
2. zero drift: goldens 124 zero drift; no shader, runner, old Wasm, or
   default math/VM/AOT-bridge file changed vs `main`;
3. `test_fp_rules.sh` PASS;
4. `test_export.sh --checks-only` PASS=34 FAIL=0, pinned 1,179,195 B artifact
   untouched;
5. both-modes SSA: old/fast Wasm mapping, active flags, `?diag=1` lines,
   pinned default/fast state hashes, final pixels identical, 360-tick stats
   and ULP bounds verified;
6. both-modes legacy: same switch/diag checks, pinned state hashes, 37/37
   sampled frames and final frame pixel-identical, stats verified.

`--sabotage` patches the SSA `math path:` diag readout in a temporary copy
with marker `SABOTAGE_E10_4B_DIAG_LANDED`, proves the marker lands in the
probe output (`live-diag old=true fast=false`, `marker_in_output=1`,
`probe_rc=3`), restores the page, and exits **1** (caught).

Full battery on `agent/E10.4b`:

- `cargo test --release` (from `compiler/`): **474 lib passed, 195 bin
  passed, 2 ignored, 0 failed**. (First run in this shared VM hit
  `/tmp/lila_v23_interop` / `/tmp/lila_inc_test` permission errors from
  another chat's files; rerun with `TMPDIR` inside this workspace passed
  cleanly.)
- `test_state_gate.sh`: **90/90 hashes, 9/9 snapshots** PASS.
- `test_fp_rules.sh`: PASS.
- `render_gate.sh --strict`: **ALL GREEN, 26/26** (generated build restored).
- `freeze_goldens.sh --check`: **124 files verified, zero drift**.
- `test_export.sh --checks-only`: **PASS=34 FAIL=0** (inside the gate).
- `test_vdg_gate.sh`: PASS=21 FAIL=1, only the known stale Turbo Rush VDG
  report pin, untouched.
- `test_e10_4b.sh`: **PASS=6 FAIL=0**; `--sabotage` exits **1** with the
  planted diag fault caught.
- The older `test_e10_4.sh` step 5 still greps for any `math_kernels` import
  and would flag this slice's deliberate opt-in conditional import in
  `dom_js.zig`; that existing gate assertion was left untouched per the
  gate-freeze rule.

No three-strike event occurred.

## Deploy target and use

- Legacy route: `https://lila-web-one.vercel.app/` (redirects to the live
  `js_cart.html` route); fast mode URL adds `?fastmath=1&diag=1` using the
  direct `js_cart.html` query below if the root redirect does not preserve a
  query string:
  `https://lila-web-one.vercel.app/js_cart.html?live=1&gl=real&cart=turbo_rush_html.libyte&wasm=lila_domjs_glreal.wasm&fastmath=1&diag=1`
- SSA route: `https://lila-web-one.vercel.app/js_cart_ssa` (redirects to
  `js_cart_ssa.html`), with fast mode and diag:
  `https://lila-web-one.vercel.app/js_cart_ssa?fastmath=1&diag=1` (or the
  direct
  `https://lila-web-one.vercel.app/js_cart_ssa.html?live=1&gl=real&cart=turbo_rush_ssa_html.libyte&wasm=lila_domjs_ssa.wasm&fastmath=1&diag=1`).

## Not covered / honest limits

- Browser checks ran in headless Chromium with SwiftShader (software WebGL)
  on this VM; no real iPhone, iOS Safari, hardware GPU or frame-rate
  measurement was done. The fast Wasm AOT path was verified as `aot: true`
  in Chromium only.
- The 900-tick scripted input is one fixed input trace; other inputs (for
  example a ramp landing that calls `atan2`, or a future cart using `log`)
  may exercise the two zero-call kernels and other trig inputs.
- No speedup claim is made for the live page in this slice; E10.4 measured
  kernel microbenchmarks, not end-to-end phone FPS.
- The fast switch is opt-in and branch-deployed from `agent/E10.4b`; it is
  not merged into `main` by this report.

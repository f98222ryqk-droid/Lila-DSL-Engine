# Slice E10.4b — live-page `?fastmath=1` runtime switch

Status: implemented on `agent/E10.4b`; opt-in switch wired on both Turbo Rush
routes; deployed from the branch to Vercel `lila-web` (production alias
`https://lila-web-one.vercel.app`).

## What changed

- `?fastmath=1` on `js_cart_ssa.html` and `js_cart.html` maps the default
  `lila_domjs_ssa.wasm` / `lila_domjs_glreal.wasm` to the opt-in fast-build
  Wasm (`lila_domjs_ssa_fastmath.wasm` / `lila_domjs_glreal_fastmath.wasm`)
  and enables all six kernels before `lila_init()`. Without the parameter
  the page loads the same old Wasm bytes and the runtime flag stays off.
- Per-kernel switch: `?fastmath=sin`, `?fastmath=cos`, `?fastmath=tan`,
  `?fastmath=atan2`, `?fastmath=exp`, `?fastmath=log`, or a comma-separated
  list routes only the named kernels. The runtime mask is
  `sin=1, cos=2, tan=4, atan2=8, exp=16, log=32`; `?fastmath=1` still means
  all six (`0x3F`). Unknown names fail page init.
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
  `lila_fastmath_set/get`, `lila_fastmath_set_mask/get_mask`,
  `lila_fastmath_trace_set`, `lila_fastmath_stats_reset/ptr/n`. The trace stats compare every routed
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
| legacy glreal | `lila_domjs_glreal.wasm` 6,511,042 B | `lila_domjs_glreal_fastmath.wasm` 6,556,256 B | +45,214 B | `a197c8f648acdbbf0e798918ccad757161785f93d6853fb92c160db5a91de94c` |
| SSA | `lila_domjs_ssa.wasm` 7,878,613 B | `lila_domjs_ssa_fastmath.wasm` 7,961,615 B | +83,002 B | `7e8321b00d1d3a028714c69645b950384fe0610173d01b01da9c31be3aa5f8cb` |

Default hashes stay unchanged:
`lila_domjs_glreal.wasm` `c37a9e3f12ee11327a4b1c7c3b38c1ebe1b8e211fc980f7f4fb432bfe2c4aa79`;
`lila_domjs_ssa.wasm` `e280539b765eae08234411a4146902683fecf94112c2301de52d33274e9e99df`;
pinned `lila.wasm` `dc634d66db3c60b236fefc604105822cef64f2a7f7ec460cf2d7c29ddcaf427e`
(1,179,195 B, untouched). Default Wasm files expose no `lila_fastmath_*`
exports; both fast Wasm files expose the fastmath API (switch, mask,
 trace and stats exports).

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

## Visual result when on — MENU-run baseline (old harness)

`scripts/e10_4b_framediff.mjs` steps the default and fast pages in two
same-origin iframes in lockstep and compares every 512x384 RGBA framebuffer
(196,608 pixels) on every tick.

These are the old harness results: the SSA cart stayed in MENU because the
harness never set a driver name, while legacy was in PLAY because its cart
build seeded `COMPARE`. The corrected PLAY-run table is in the next section.

| route | changed frames / 900 | total pixel diffs (sum over frames) | first / last changed tick | worst frame | final tick 899 |
|---|---:|---:|---|---|---|
| legacy `js_cart.html` | **0** | 0 | none | none | pixel-identical |
| SSA `js_cart_ssa.html` | **202** | 1,970 | 340 / 852 | tick 521 | pixel-identical |

Plain statement (MENU-run baseline):

- On the legacy route (`js_cart.html`), the fast path changed **0 of 900**
  frames.
- On the SSA route (`js_cart_ssa.html`), the fast path changed **202 of 900**
  frames. The worst frame changed **0.37384% of pixels** (735 of 196,608) and
  the largest channel change was **30/255**; the largest channel change on any
  SSA frame was **58/255** at tick 549 (3 pixels).
- Per-kernel isolation on SSA in the MENU run (900 ticks):

| fast kernel | frames changed / 900 | total pixel diffs | worst frame by pixels | max channel delta on that frame | worst channel delta anywhere |
|---|---:|---:|---|---:|---|
| `sin` only | 125 | 637 | tick 505: 66 px, 0.033569% | 1/255 | tick 528: 6 px, 57/255 |
| `cos` only | 152 | 771 | tick 615: 134 px, 0.068156% | 1/255 | tick 519: 7 px, 57/255 |
| all six (`?fastmath=1`) | 202 | 1,970 | tick 521: 735 px, 0.37384% | 30/255 | tick 549: 3 px, 58/255 |
- Proven cause (tick 521, worst SSA frame): pixel `(224,133)` is the player
  car wheel (`G.cyl`, uColor `C.wheel`) at draw call 481. Old value is
  `[29,33,42,255]`, fast value is `[59,36,41,255]` (a partial wheel/body
  coverage blend, delta 30/255). Only `uView` and `uModel` changed; every
  buffer and every other uniform was identical. Replacing the fast `uView`
  with the old `uView` in the trace gave **0 changed pixels** for all 735
  pixels; keeping fast `uView` and replacing every fast `uModel` with the old
  ones kept all **735** changed pixels, including `(224,133)`. So the visual
  difference is caused by the camera, not by model/vertex routing.
- Camera call chain: `render()` MENU branch (`turbo_rush_source.html` lines
  3506-3507), `a = time * 0.45`, `eyeA[0] = Math.sin(a) * 8`. At tick 521
  `a = 3.9074909687` (`0x407a1455`); old `sin` = `-0.6931847930`
  (`0xbf31748f`), fast `sin` = `-0.6931847334` (`0xbf31748e`), 1 ULP.
  `eyeA[0]` becomes `-5.545478344` (`0xc0b1748f`) vs `-5.545477867`
  (`0xc0b1748e`); `cam[0]`, `eyeCamA[0]`, then `M2.lookAt()` produce the
  `uView` uniform difference (e.g. element 0 `-0.628678858` vs `-0.628679037`,
  element 12 `0` vs `2.38e-7`). Fast `cos(a)` additionally differs by 2 ULP
  (`0xbf3883b8` vs `0xbf3883ba`); both together shift the camera in x and z
  and cross MSAA sample/quantization boundaries (12 pixels with `sin` alone,
  12 with `cos` alone, 735 combined).
- Not a routing bug: the same switch bits select the intended kernels; all
  non-matrix GL state, buffers and draw order are unchanged, and the kernel
  outputs differ by 1-4 ULP (plus the near-zero init constant below). This
  is a legitimate precision-rounded difference crossing rasterization/MSAA
  coverage boundaries, not a wrong kernel.
- Init-time note: `ROTZ90 = M.rotZ(Math.PI / 2)` is built before the frame
  loop, so `cos(PI/2)` also takes the fast path under `?fastmath=cos`:
  old `cos(1.57079637)` is implied `-4.37112e-8` vs fast `-4.3711388e-8`
  (about 47 ULP at a near-zero value). That changes the wheel `uModel`
  elements 0/2/5 but, by the override test, contributes 0 pixels at tick 521.
- Why legacy changed 0/900 in the MENU run: the two routes were not in the
  same game state under this script. At tick 2 and tick 521 the legacy route
  was already in PLAY (`uPlayerPos` x `-0.8927`, fov about 69 deg, 292 draws,
  particles), while the SSA route was still in MENU (fov 52, menu camera orbit
  and player car turntable, 162 draws). In legacy PLAY the differing `sin`
  calls feed coin bob (`* .15`) and traffic lean (`* .03`); the ULP changes
  round away before the matrices (tick 521: 18 calls, 9 `sin` bit-diffs, but
  all 936 GL records and 0 pixels identical). The reason the SSA cart stayed
  in MENU while the legacy cart started PLAY is now proven to be the harness
  seed-name difference (see Route state finding and the PLAY run below). The
  MENU-run legacy 0/900 is not a like-for-like pixel-parity result with SSA.
- MENU-run ship judgment (superseded by the PLAY run below): legitimate but
  not pixel-identical. I would not ship it as a default/replacement path;
  keep it opt-in only, or get Sanad's explicit acceptance of the MENU-run
  worst case (0.37384% pixels on one frame, one 30/255 edge pixel in that
  frame, and 58/255 on 3 pixels at tick 549).

## Visual result when on — PLAY run (E10.4c)

E10.4c changes only the compare harness (`scripts/e10_4b_framediff.mjs`):
before the first stepped frame it sets the SSA `nameInput` to `COMPARE`
through the page's `setValue` host path (the same value path real typing uses).
The legacy cart already reads its seeded `COMPARE` name at init. The harness
now asserts both old and fast iframes are in PLAY at tick 2 and tick 900
(`visibleOverlay=0` and `err=0`) and prints the state hashes. No cart, Wasm,
pin, gate or product code changed; the SSA cart keeps its empty default name.

All rows in this run assert `inPlay=true` with `visibleOverlay=0` and `err=0`
for both old and fast at tick 2 and tick 900.

| route | fastmath | tick 2 old / fast state hash | tick 900 old / fast state hash |
|---|---|---|---|
| legacy `js_cart.html` | default | `8CD4DE28F6769681` / `8CD4DE28F6769681` | `B9BA31F19856C33D` / `B9BA31F19856C33D` |
| legacy `js_cart.html` | `sin` | `8CD4DE28F6769681` / `15E1B25ADC32530A` | `B9BA31F19856C33D` / `90C445550C7F23E0` |
| legacy `js_cart.html` | `cos` | `8CD4DE28F6769681` / `E52ADDB408372107` | `B9BA31F19856C33D` / `C90A77FFA71659A2` |
| legacy `js_cart.html` | all six (`1`) | `8CD4DE28F6769681` / `F80272C8EE95D4C6` | `B9BA31F19856C33D` / `CF613E01109F9D60` |
| SSA `js_cart_ssa.html` | default | `0DE452D8D5622687` / `0DE452D8D5622687` | `572BC6BB6062091F` / `572BC6BB6062091F` |
| SSA `js_cart_ssa.html` | `sin` | `0DE452D8D5622687` / `B87FD9ED84046E4C` | `572BC6BB6062091F` / `C2144F2AA49FBDCA` |
| SSA `js_cart_ssa.html` | `cos` | `0DE452D8D5622687` / `95077EFE6C4AB2C9` | `572BC6BB6062091F` / `EF632F76978F4376` |
| SSA `js_cart_ssa.html` | all six (`1`) | `0DE452D8D5622687` / `43674BD24BF46565` | `572BC6BB6062091F` / `CF057AACB59A06FE` |

| route | fastmath | changed frames / 900 | total pixel diffs | worst frame by pixels | max channel delta on that frame | worst channel delta anywhere |
|---|---|---:|---:|---|---:|---|
| legacy `js_cart.html` | default | **0** | 0 | none | 0 | 0 |
| legacy `js_cart.html` | `sin` only | **0** | 0 | none | 0 | 0 |
| legacy `js_cart.html` | `cos` only | **0** | 0 | none | 0 | 0 |
| legacy `js_cart.html` | all six (`?fastmath=1`) | **0** | 0 | none | 0 | 0 |
| SSA `js_cart_ssa.html` | default | **0** | 0 | none | 0 | 0 |
| SSA `js_cart_ssa.html` | `sin` only | **1** | 1 | tick 197: 1 px, 0.000509% | 1/255 | tick 197: 1 px, 1/255 |
| SSA `js_cart_ssa.html` | `cos` only | **1** | 1 | tick 41: 1 px, 0.000509% | 1/255 | tick 41: 1 px, 1/255 |
| SSA `js_cart_ssa.html` | all six (`?fastmath=1`) | **110** | 234 | tick 278: 31 px, 0.015767% | 43/255 | tick 285: 3 px, 50/255 |

Plain statement (PLAY run):

- Legacy is pixel-identical in every mode: **0 of 900** frames changed in the
  default, `sin`, `cos` and all-six runs.
- SSA `sin` changes one pixel on one frame: tick 197, `(219,71)`, channel
  delta 1/255. SSA `cos` changes one pixel on one frame: tick 41, `(280,59)`,
  channel delta 1/255.
- SSA all six changes **110 of 900** frames and 234 pixels in total. The worst
  frame is tick 278 with **31 of 196,608 pixels = 0.015767%**, max channel
  delta **43/255** (`(62,42)` old `[158,160,163,255]` vs fast
  `[200,201,199,255]`). The worst channel delta anywhere is **50/255** at
  tick 285 on 3 pixels (`(491,221)` old `[42,115,58,255]` vs fast
  `[56,138,70,255]`).
- Default-math confirmation: legacy old/fast state hash at tick 900 is
  `B9BA31F19856C33D`, identical to the old MENU-run default hash. SSA old/fast
  state hash is `572BC6BB6062091F`, changed from the old MENU-run default
  hash `2DF575A1895B7B1D` because SSA is now in PLAY. This is a game-state
  change, not a default-math change: old and fast-off match exactly with 0
  changed frames and 0 pixel diffs in PLAY, and no product code, cart, Wasm
  or pin changed. No default-path red flag.
- Ship judgment (now based on this PLAY run, not the MENU run): still
  legitimate but not pixel-identical. Legacy is 0/900; SSA all-six worst is
  0.015767% pixels on one frame, 43/255 on that frame, and 50/255 on 3 pixels
  at tick 285. Keep fast math opt-in only, not the default; a default or
  replacement path would need Sanad's explicit acceptance of these PLAY-run
  numbers.

## PLAY trace (E10.4d)

E10.4d closes the PLAY trace gap for the SSA route. It is evidence only: no
cart, engine, Wasm product, gate, pin, golden or default change. Temporary
trace-enabled SSA Wasm builds were made with the existing script
(`--ssa --trace` 7,974,738 B and `--ssa --fastmath --trace` 8,053,597 B) and
kept untracked while capturing; the shipped Wasm files still report
`traceEnabled=false`. The same compare harness seeds `nameInput=COMPARE`, steps
the fixed 60 Hz input script and captures the DOMJS GL trace (764 records per
frame) plus the 512x384 framebuffer at ticks 278 and 285.

| tick | state hash old / fast | trace records old / fast | pixel diffs |
|---|---|---:|---:|
| 278 | `84BE7EB54E261B98` / `601D12E35D1742C8` | 764 / 764 | 31 |
| 285 | `B87500310EE2CF36` / `84B79DE0F0D452A2` | 764 / 764 | 3 |

The pixel counts and values match E10.4c exactly (tick 278: 31 px; tick 285:
3 px), confirming the trace build renders the same PLAY frames.

### Trace diff at ticks 278 and 285

| tick | differing GL records | differing uniforms (uploads) | differing matrices | draws with differing state |
|---|---:|---|---|---:|
| 278 | 40 = 39 `uniformMatrix4fv` + 1 `uniform3f` | `uView` 2/2 calls, `uModel` 37/226 calls, `uPlayerPos` 1/1 call | `uView`, `uModel` (`uProj` 2/2 identical) | 231 / 231 |
| 285 | 55 = 54 `uniformMatrix4fv` + 1 `uniform3f` | `uView` 2/2 calls, `uModel` 52/226 calls, `uPlayerPos` 1/1 call | `uView`, `uModel` (`uProj` 2/2 identical) | 231 / 231 |

- Both frames have the same 231 draw calls, same programs, same buffers, same
draw modes/counts/offsets, same `uColor` uploads and same other GL state. Every
draw sees the changed `uView` and `uPlayerPos`; 37 draws at tick 278 and 52 at
tick 285 also see a changed `uModel`. No draw command, program or buffer record
differs.
- First differing record: trace index 3, `uniformMatrix4fv` `u:uView`. At tick
  278 its differing elements are 1 (`-0.0018858828116208315` old vs
  `-0.001885883742943406` fast), 2 (`0.012951000593602657` vs
  `0.01295100711286068`), 8 (`-0.013087588362395763` vs
  `-0.013087594881653786`) and 12 (`0.5035812258720398` vs
  `0.5035814642906189`; delta `2.3841858e-7`). At tick 285 the same four
  elements differ, with element 12 `0.5098848342895508` vs `0.5098851323127747`
  (delta `2.9802322e-7`). All other `uView` elements are bit-identical.
- `uModel` differences begin at draw 131 in both frames (the first differing
  matrix call is at trace index 436). The largest element delta over the
  differing `uModel` calls is element 12: `4.7683716e-7` at tick 278
  (`-1.4561138153076172` vs `-1.4561142921447754`) and `5.9604645e-7` at tick
  285 (`-1.0420000553131104` vs `-1.042000651359558`).
- `uPlayerPos` x is `-0.891304612159729` (old, `0xbf642c8a`) vs
  `-0.8913050293922424` (fast, `0xbf642c91`), delta `-4.1723251e-7`, at tick
  278; at tick 285 it is `-0.7507672905921936` vs `-0.7507677674293518`,
  delta `-4.7683716e-7`.
- Exact cart expression behind the first differing value: `render()` PLAY
  branch computes the view with `M2.lookAt(eyeCamA, tgtCamA, UPV)`
  (`turbo_rush_source.html` line 3540), with
  `eyeA[0] = px * .55 - steer * .45` (line 3520) and `tgtA[0] = px * .8` (line
  3523). `px` is integrated from `steer` at line 3040, and `steer` is damped
  at line 3038 with `damp(rate, dt)`. `damp` is
  `const damp = (rate, dt) => 1 - Math.exp(-rate * dt)` (line 718). The
  upstream `Math.exp` fast-kernel difference is therefore what moves the
  camera and `uView`; the same drift is visible directly in `uPlayerPos`
  (`gl.uniform3f(ug.player, px, playerY, 0)`, line 3557).

### Tick-278 override test

At tick 278 the fast page's matrix uploads were replaced with the old values
from the old trace (all 2/2 `uView` uploads and all 226/226 `uModel` uploads
were applied in the wrapper):

| fast -> old swap | pixels vs old | pixels vs fast | `(62,42)` after swap |
|---|---:|---:|---|
| `uView` only | 1 (at `(276,50)`, 1/255) | 30 | `[158,160,163,255]` (old value restored) |
| `uModel` only | 31 | 0 | `[200,201,199,255]` (fast value kept) |

- Old `(62,42)` is `[158,160,163,255]`; fast is `[200,201,199,255]` (43/255 on
  red). Replacing the fast `uView` with old removes 30 of the 31 changed pixels
  and restores `(62,42)` exactly; one pixel `(276,50)` remains at 1/255 because
  the fast `uPlayerPos`/`uModel` uploads were not swapped. Keeping fast `uView`
  and replacing every fast `uModel` with old keeps all 31 changed pixels and
  matches the fast frame exactly (0 pixels differ from fast). **`uView` carries
  the 31-pixel frame, including the 43/255 at `(62,42)`; `uModel` carries none
  of those 31 pixels.**

### What is drawn at `(62,42)` and `(491,221)`

Per-draw `readPixels` after every draw (same raw WebGL coordinates used by the
framebuffer diff) attributes the final pixels as follows:

- Tick 278, `(62,42)`: draw 3 of 231,
  `draw(GRND.edgeL, IDENT, C.white, 1, 1)` (`turbo_rush_source.html` line 3579),
  the left white road-edge stripe on the ground program. It is a partial
  coverage blend over road `[73,78,90,255]`: old `[158,160,163,255]`, fast
  `[200,201,199,255]`. The same draw 3 produces `(62,42)` at tick 285
  (`[242,242,235,255]`).
- Tick 285, `(491,221)`: draw 53 of 231, the top leaf tier `G.box` of a scenery
  tree, `draw(G.box, M2.ts(s.x, 3.6*s.s, s.z, 1.3*s.s, 1.3*s.s, 1.3*s.s),
  s.leaf)` (line 3597), tree at `x=20.51, z=-15.67` with leaf colour
  `[0.180,0.620,0.310]`; it blends over `GRND.grassR` (draw 1). Old
  `[42,115,58,255]`, fast `[56,138,70,255]` (50/255 on red).

### Why SSA crosses thresholds in PLAY when legacy does not

The answer is not that the two builds call the kernels on different values and
legacy rounds away a differing value. It is the **`exp` kernel inside `damp`**:

| route, all six fast, through tick 285 | sin | cos | tan | atan2 | exp | log |
|---|---:|---:|---:|---:|---:|---:|
| SSA calls / bit-diff calls | 15,190 / 3,516 | 8,313 / 1,174 | 285 / 0 | 0 / 0 | **5,415 / 847** | 0 / 0 |
| SSA max abs diff | 1.1920929e-7 | 1.1920929e-7 | 0 | 0 | **3.5762787e-7** | 0 |
| legacy calls / bit-diff calls | 2,670 / 876 | 353 / 16 | 285 / 0 | 0 / 0 | **0 / 0** | 0 / 0 |
| legacy max abs diff | 1.1920929e-7 | 5.5636107e-8 | 0 | 0 | **0** | 0 |

- The SSA fast run makes 5,415 fast `exp` calls by tick 285; 847 are
  bit-different from the current path, with max same-sign ULP 6 and max absolute
  difference `3.5762786865234375e-7` (`0x34c00000`) at input
  `-0.24999995529651642` (`0xbe7ffffd`, about `-0.25 = rate * dt` for
  `damp(15, 1/60)`). `damp` feeds steering (`line 3038`), speed (`line 3022`),
  camera follow (`lines 3529-3531`), and other damping; the tiny per-step
  difference accumulates into `px` (`uPlayerPos` delta `-4.17e-7` at tick
  278), then into the camera/`uView` (first GL difference at trace index 3),
  crossing MSAA/coverage boundaries and changing 31 pixels at tick 278 and 3
  pixels at tick 285.
- Per-kernel isolation at tick 278 proves `exp` is sufficient and `sin`/`cos`
  alone are not: SSA with only `?fastmath=exp` reproduces exactly 31 changed
  pixels vs old, including `(62,42)` `[200,201,199,255]` (state hash
  `CCC9FE2D64466F22`); SSA with only `sin,cos` (no `exp`) has **0 changed
  pixels** vs old at tick 278 (state hash `1AF4F839A85290FC`, `(62,42)` stays
  `[158,160,163,255]`).
- The legacy all-six fast run makes **0** fast `exp` calls (`tan` also 0
  diffs), so its differing `sin`/`cos` calls (including coin bob and traffic
  lean) do not create the `damp`/simulation drift; legacy old vs fast at ticks
  278 and 285 has 0 changed pixels, and E10.4c measured 0/900 frames changed.
  This is the measured reason the same PLAY state shows threshold crossings on
  SSA and none on legacy. The earlier E10.4b table's note that `exp` was
  bit-identical on SSA does not describe this PLAY trace; the 5,415-call,
  847-bit-diff measurement above is the direct trace result.
- No SSA math-lowering defect was found: draw order, programs, buffers, `uProj`,
  matrices' structure and all other uniforms are identical; the differences are
  bounded fast-kernel precision differences (`exp` <= 6 ULP, `sin`/`cos`
  <= `1.1920929e-7`), and default math (old both routes) is unchanged. The
  trace therefore supports the existing fastmath opt-in limitation, not a
  default-path or lowering failure.

### Drift over a race-length run (E10.4d follow-up)

Fast `exp` inside `damp` is used in state-carrying smoothing paths (steering,
speed and camera damping), so a small kernel difference moves the game state
and the deterministic run follows a slightly different trajectory. This is
trajectory divergence, not an accumulating error in the `exp` kernel. Extending
the SSA PLAY run with all six fast kernels to tick 3600 gives: at tick 278
`uView` element-12 delta `+2.3841858e-7`, `uPlayerPos` x delta `-4.1723251e-7`,
31 pixel diffs (`0.015767%`, worst channel delta `43/255`); at tick 285
`+2.9802322e-7`, `-4.7683716e-7`, 3 pixel diffs (`0.001526%`, `50/255`); at tick
900 `+2.0861626e-7`, `-2.9057264e-7`, 0 pixel diffs (`0%`, `0/255`); at tick 1800
`-1.6391277e-6`, `+2.6971102e-6`, 0 pixel diffs (`0%`, `0/255`); at tick 2700
`-2.2947788e-6`, `+3.7103891e-6`, 1 pixel diff (`0.000509%`, `1/255`); and at
tick 3600 `+3.5762787e-7`, `-4.7683716e-7`, 0 pixel diffs (`0%`, `0/255`). Old and
fast trace record counts matched at every sample (764, 764, 848, 826, 1016 and
864 records; 231, 231, 262, 261, 313 and 277 draws), so draw structure stayed
identical; the picture stays visually equal over a race length (zero or one
pixel differs at ticks 900-3600, with worst channel delta `1/255` at tick 2700).
Fast math is opt-in only and must never be treated as a pixel-identical path.

## Route state finding (resolved in E10.4c: harness artifact)

The old MENU-run difference was a harness artifact, not an SSA input bug. The
legacy build passes `--seed-name COMPARE` to `scripts/js_front.mjs`
(`scripts/build_transpiled_turbo.sh`), which seeds virtual localStorage
`tr_name`; the SSA build does not pass it. Under the old harness the Enter-only
script started legacy PLAY with name `COMPARE`, while SSA started with an empty
name, failed the `tryStart()` name check and stayed in MENU. The SSA Enter path
works: real Enter with an empty name shows the error; real typing plus Enter
starts PLAY. E10.4c sets `nameInput` to `COMPARE` through the compare page's
`setValue` in `scripts/e10_4b_framediff.mjs`; both routes assert PLAY at ticks
2 and 900. The MENU-run numbers remain only as the earlier baseline; the
current visual result and ship judgment use the PLAY run above.

What the old MENU run proved:
- Under the same 900-tick input word, including Enter = bit 8 at tick 0,
  the legacy page (`js_cart.html`) is already in PLAY at ticks 2 and 521
  (`uPlayerPos` x `-0.8927`, fov about 69 deg, 292 draws, particles), while
  the SSA page (`js_cart_ssa.html`) is still in MENU at both ticks (fov 52,
  menu camera orbit and player car turntable, 162 draws).
- In legacy PLAY the differing `sin` calls feed coin bob (`* .15`) and
  traffic lean (`* .03`); the ULP changes round away before the matrices
  (tick 521: 18 calls, 9 `sin` bit-diffs, all 936 GL records and 0 pixels
  identical). In SSA MENU the menu camera orbit and turntable use the
  differing `sin`/`cos` values directly, producing the `uView`/pixel changes.
- Therefore legacy `0/900` is not a like-for-like pixel-parity result with
  SSA.

What the old MENU run did not prove (now resolved in E10.4c):
- Why the SSA cart stayed in MENU while the legacy cart entered PLAY under
  the same Enter bit. The cause is the missing name seed in the SSA cart build
  and the old harness's Enter-only script (see above).
- Other driver-name states or whether a later Enter on SSA starts the game.
  E10.4c tested a real name: with a name present, the first Enter starts PLAY.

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
   fastmath exports; fast Wasm exposes the fastmath switch/mask/trace/stats
   exports; Wasm size off/on/delta reported;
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

# Slice E10.4 — pure-f32 math kernels

Status: DONE; merged into `main` at `2a7fd11` (fast-forward from `8cff9a7`). The opt-in live-page runtime switch is slice E10.4b (`docs/MATH_KERNELS_E10_4B.md`); this document records the library slice.

## What is in the slice

`runtime/src/math_kernels.zig` adds pure-f32 kernels for the functions carts
call most:

- trig group: `sin`, `cos`, `tan`, `atan2`
- basic group: `sqrt`, `rsqrt`, `floor`, `ceil`, `round`
- exp/log group: `exp`, `log`, `pow`

The kernels use only `f32` values and operations, integer bit work, and the
existing explicit FMA leaf `ffast.fma`. They do not use `f64`, `std.math`,
`@sin/@cos/@tan/@exp/@log`, or libm. `sqrt`, `floor`, `ceil` and `round` are
the single correctly-rounded IEEE f32 hardware operations.

**Default path unchanged.** No engine, VM, AOT bridge, Wasm, compiler or
shader file imports `math_kernels.zig`. The shipped `fmath64/F2`, `ffast`,
`fmathex` and libm surfaces are untouched. The prebuilt `web/lila.wasm`
(1,179,195 B, SHA-256 `dc634d66...`) and `runtime/runner` keep their parent
bytes. There is no default speed or size benefit in this slice; the kernels
are measured candidates for a later opt-in path.

Commit layout on the branch: claim row; trig group; basic group; exp/log/pow
group; probe, gate and docs.

## Declared domains and contracts

| kernel | domain / contract |
|---|---|
| `sin`, `cos`, `tan` | finite `\|x\| <= 10000` rad; outside returns canonical NaN; `sin/tan(±0)=±0`, `cos(±0)=1`, `±inf`/NaN -> canonical NaN |
| `atan2` | all finite values plus IEEE special values; zero/inf/NaN conventions match F2 |
| `sqrt` | `x >= 0` finite (including subnormals), `sqrt(-0)=-0`, negative -> canonical NaN, `+inf -> +inf` |
| `rsqrt` | positive finite including subnormals; `rsqrt(+0)=+inf`, `rsqrt(-0)=-inf`, negative -> canonical NaN, `+inf -> +0`; exponent-halving estimate + 3 FMA Newton steps, `2^24` subnormal scaling |
| `exp` | finite `[-104, 89]`; overflow -> `+inf`, underflow -> `+0`; two-limb ln2 reduction, degree-7 FMA polynomial, split normal/subnormal scaling |
| `log` | every positive finite f32 (normals and subnormals); `log(±0)=-inf`, negative -> canonical NaN, `+inf -> +inf`; exact mantissa split, atanh series through `t^11`, two-limb ln2 reconstruction |
| `floor`, `ceil`, `round` | all finite and special values; `round` is nearest with ties away from zero (same as `ffast.fround`) |
| `pow` | positive finite bases and finite exponents, plus zero/±inf/integer-negative-base special cases matching F2; `y=1` returns `x`, `y=-1` returns `1/x`; positive path is `exp(y*log(\|x\|))` |

## Measured ULP bounds (worst case, not average)

Reference implementation:

- `sin/cos/tan/atan2/exp/log/pow` -> `fmath64.f32_*` (the shipped F2 path,
  itself <= 0.5 ULP against the mpmath oracle)
- `sqrt` -> current hardware `ffast.sqrt` (correctly rounded, also matches
  f64 sqrt rounded to f32)
- `rsqrt` -> f64 `1/sqrt(x)` rounded to f32
- `floor/ceil/round` -> current `ffast` hardware wrappers

Input set per kernel (fixed by `runtime/src/e10_4_probe.zig`):

1. **Fixed edges:** 38 unary values (zeros, subnormals, normals, 0.5/1/1.5/2,
   ±π, ±π/2, ±2π, ±10000, overflow/underflow thresholds, ±2^23, ±max finite,
   ±inf, canonical NaN and signaling NaN) and 32 binary special pairs.
2. **Seeded random:** 200,000 values/pairs with seed `0xE1042026C0FFEE`.
3. **Full sweep over the declared domain (dense exponent-bin sweep):**
   - trig: every exponent bin in `[-10000,10000]` with 2,048 mantissa steps,
     both signs, plus a 200,001-point dense sweep over the interval;
   - exp: every exponent bin in `[-104,89]` with 2,048 steps, both signs,
     plus a 200,001-point dense sweep;
   - log/sqrt/rsqrt: all positive finite exponent bins `0..254` x 2,048
     mantissa steps;
   - floor/ceil/round: finite exponent bins `0..254` x 1,024 steps, both signs;
   - atan2: 512x512 grid over `[-100,100]^2` plus a 256x256 exponent-bin grid
     in all four sign quadrants;
   - pow: `x in [2^-20,2^20]` (41 exponent bins x 64 mantissas) x
     `y in [-16,16]` (65 grid values).

This is a dense exponent-bin sweep, not an exhaustive 2^32 bit-pattern
enumeration. The probe prints the exact counts and the worst input bits.

| kernel | worst ULP | edge | random | sweep | sweep points | worst at | pinned bound |
|---|---:|---:|---:|---:|---:|---|---:|
| sin | 2 | 1 | 2 | 2 | 774,345 | `x=0xC61B059A` | 2 |
| cos | 2 | 1 | 2 | 2 | 774,345 | `x=0x45A3D000` | 2 |
| tan | 3 | 1 | 3 | 3 | 774,345 | `x=0x44401000` | 3 |
| atan2 | 3 | 1 | 3 | 3 | 522,244 | `y=0x42C80000 x=0xC258D46A` | 3 |
| sqrt | 0 | 0 | 0 | 0 | 522,239 | exact | 0 |
| rsqrt | 2 | 2 | 2 | 2 | 522,239 | `x=0x0083D000` | 2 |
| exp | 1 | 1 | 1 | 1 | 746,849 | `x=0x33800000` | 1 |
| log | 2 | 1 | 2 | 2 | 522,239 | `x=0x3F479000` | 2 |
| floor | 0 | 0 | 0 | 0 | 522,238 | exact | 0 |
| ceil | 0 | 0 | 0 | 0 | 522,238 | exact | 0 |
| round | 0 | 0 | 0 | 0 | 522,238 | exact | 0 |
| pow | 190 | 1 | 139 | 190 | 170,560 | `x=0x38F60000 y=0xC1080000` | 190 |

All kernels have `contract_errors=0` on the fixed edge set. The worst pow case
is 190 ULP; it comes from the f32 log error amplified by the exponent before
`exp`. The gate pins these measured worst cases.

## Measured speed against the current implementation

21 alternating-order runs, 32,768 calls per run, ReleaseFast, same VM. Values
are ns per call: median `[min,max]` over the 21 runs. The current baseline is
the shipped implementation listed above (`ffast.rsqrt` is the 2-step cheap
current path). Host load moves ranges; medians and ratios show the direction.

| kernel | new median [range] ns | current median [range] ns | new/current | slower? |
|---|---:|---:|---:|---|
| sin | 16.762 [15.353, 49.109] | 112.247 [104.594, 238.570] | 0.149x | no |
| cos | 16.107 [15.567, 20.439] | 108.894 [103.142, 176.513] | 0.148x | no |
| tan | 15.990 [15.264, 82.253] | 176.470 [168.851, 265.924] | 0.091x | no |
| atan2 | 9.253 [8.575, 12.452] | 307.232 [282.635, 524.126] | 0.030x | no |
| sqrt | 1.383 [1.365, 2.011] | 0.929 [0.908, 2.287] | 1.489x | **yes** |
| rsqrt | 6.358 [6.203, 30.211] | 2.640 [2.598, 3.586] | 2.409x | **yes** |
| exp | 12.723 [12.143, 14.876] | 92.222 [88.539, 101.094] | 0.138x | no |
| log | 7.989 [7.703, 9.699] | 94.482 [90.777, 104.636] | 0.085x | no |
| floor | 1.300 [1.289, 1.652] | 1.084 [1.072, 1.490] | 1.199x | **yes** |
| ceil | 1.303 [1.287, 3.177] | 1.082 [1.073, 1.680] | 1.204x | **yes** |
| round | 1.444 [1.412, 4.127] | 1.101 [1.072, 3.268] | 1.312x | **yes** |
| pow | 55.843 [54.558, 63.786] | 127.820 [123.188, 145.143] | 0.437x | no |

Slower kernels: `sqrt`, `rsqrt`, `floor`, `ceil`, `round`. The new wrappers add
special-case branches around operations the current hardware path already
performs in one instruction; they stay out of the default path. `rsqrt` also
uses three Newton steps while the current cheap path uses two.

The seven faster transcendental kernels are pure-f32 candidates, but they are
**also opt-in** in this slice: their results differ from the exact F2 path in
the last ULP, so wiring them into default carts would change golden bits and
shader outputs. Zero drift wins; no default call site changed. No speedup is
claimed for the shipped engine today.

## True benefit and legacy impact

- Default engine Wasm size: **0 B delta** (the module is not imported by
  `wasm.zig` or the runner; prebuilt bytes match parent).
- Default engine runtime speed/memory: **0** change.
- Golden hashes: **0** changes; `freeze_goldens.sh --check` verifies 124 files,
  zero drift.
- GLSL/WGSL/shaders: **0** files changed; no shader output changed.
- Default math/libm path (`ffast`, `fmath64/F2`, `fmathex`, VM/AOT bridge):
  **unchanged**, so existing libm reference gates keep the same bytes.
- True benefit: a measured pure-f32 kernel set with pinned worst-case ULP
  bounds, proving that cart transcendental math can run 2.3x-33x faster than
  the current f64-internal F2 path when an opt-in caller accepts its ULP bound;
  slower kernels are identified and excluded from any future default.

## Gate, sabotage and battery

`scripts/test_e10_4.sh` returns **PASS=6 FAIL=0**:

1. ReleaseFast probe build (edge + random + full exponent-bin sweep);
2. 12 ULP bounds within pinned limits, 0 contract errors;
3. 12 speed lines present, 21 interleaved runs with medians and ranges, slower
   list printed;
4. zero drift: goldens 124 zero drift; no shader, prebuilt wasm/runner, or
   default math file changed vs `main`;
5. strict-f32 source audit (no `f64`/`std.math`/libm trig), no default-path
   import, `test_fp_rules.sh` PASS;
6. `test_export.sh --checks-only` **PASS=34 FAIL=0**, pinned 1,179,195 B
   artifact untouched.

`--sabotage` changes `PI2_0` in a temporary runtime copy from `1.5703125` to
`1.57080078125`, builds the probe, and exits **1** when the probe catches it
(`ULP_FAIL sin/cos/tan`, worst ULP ~2.4 billion; gate non-zero).

Full battery on `agent/E10.4`:

- `cargo test --release` (from `compiler/`): 474 lib passed, 195 bin passed,
  2 ignored, 0 failed.
- `test_state_gate.sh`: 90/90 hashes, 9/9 snapshots.
- `test_fp_rules.sh`: PASS.
- `render_gate.sh --strict`: ALL GREEN 26/26 (generated build/render_gate
  restored afterward).
- `freeze_goldens.sh --check`: 124 files verified, zero drift.
- `test_export.sh --checks-only`: **PASS=34 FAIL=0**.
- `test_vdg_gate.sh`: PASS=21 FAIL=1, only the known stale Turbo Rush report
  pin (`FAIL: Turbo Rush VDG report values wrong`), untouched.
- `test_e10_4.sh`: PASS=6 FAIL=0; `--sabotage` exits 1 with 3 ULP failures.

No three-strike event occurred.

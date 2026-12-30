# Slice E10.3a — opt-in exact fast Q32.32 mul/div and constant-divisor magic

Status: accepted and merged to `main` by fast-forward from `agent/E10.3a`
(includes `92f285b` and `6277cb8`); opt-in only. No default build, VM, AOT,
compiler, rule, opcode, wire format, golden hash, or existing gate assertion
changed. `q32_fast.zig` stays a standalone library for future IR
lowering; it is NOT wired into IR lowering or the default build. `q32.zig`
`rawMul`/`rawDiv` keep their existing semantics.

## Rounding rule and reference

One rule everywhere: **round-to-nearest-even (RNE) on the magnitude**, then
re-apply the sign and saturate to the signed i64 raw range. A tie
(`rem == divisor / 2`) rounds to an even quotient. This differs from the old
default `q32.zig` floor/truncation contract by design; it is opt-in and
separate.

The widening reference lives only in `runtime/src/q32_fast_probe.zig`:
`refMul` computes `a * b` in `i128`, shifts by 32, applies one RNE step on the
`u128` magnitude, then saturates. `refDiv` computes `(abs(a) << 32) / abs(b)`
in `u128`, computes the exact remainder, applies one RNE step, then saturates.
The shipped library never calls the reference.

Defined hard-case behavior:

- divisor zero: returns `0` (defined, no trap, matching the F5b soft-land);
- overflow: saturates to `i64::MAX` (positive) or `i64::MIN` (negative);
- `i64::MIN` magnitude: formed as `u64(1) << 63`, never negated in signed
  arithmetic; `MIN * -1.0`, `MIN / 1.0`, `MIN / -1.0` saturate correctly;
- dividend smaller than divisor: exact RNE (e.g. `1 / 3` rounds to 0);
- divisor one raw (`1`) and Q32.32 one (`1 << 32`): exact.

## Library (`runtime/src/q32_fast.zig`)

- `mul_q32(a, b)`: 32-bit limb hot path. Split both magnitudes into lo/hi
  32-bit halves and compute the four 64-bit partial products `p00..p11`;
  combine the mid limb with explicit carries into 96-bit quotient limbs
  `(q_hi: u64, q_lo: u64)`. RNE is branchless on the discarded low 32 bits:
  `guard = bit31(rem)`, `sticky = (rem & 0x7fffffff) != 0`,
  `inc = guard & (sticky | (q_lo & 1))`. No generic 128-bit multiply and no
  floating point/`as f32` in the normal path. `absU64` is branchless. The
  u128 product is the probe reference only.
- `div_q32(a, b)`: dynamic divisor. If `abs(a) <= 0xFFFFFFFF`, the numerator
  `abs(a) << 32` fits in `u64`; when that numerator also fits after
  `clz(D)` normalization it does one `u64` divide on normalized operands;
  otherwise (numerator fits but shift does not) it still does one exact `u64`
  divide with exact remainder. If `abs(a)` does not fit, it falls back to an
  exact `u128` widening divide with exact remainder, never a truncating slow
  path. Both branches use the same RNE rule.
- `build_const_div_magic(d)` / `const_div_q32(a, m)`: Granlund-Montgomery
  magic multiply-high plus shift, built at build time for a literal or
  provably constant divisor. No u256 in the shipped path. Accepted constant
  set is now the union:
  - raw `1 <= |d| <= 65535` (old range), proven over `N in [0, 2^95]`; width
    32 suffices only for `|d| == 1`, width 64 none, width 128 the other
    131,068 divisors. The shipped path multiplies `N` (95 bits) by the
    128-bit magic using four 64x64 -> 128 partial products and keeps only the
    high terms needed at `shift >= 96` (no u256).
  - Q32.32 literals `d = k << 32` for `1 <= k <= 65535` (new range,
    including `1<<32`, `3<<32`, and largest accepted `65535<<32` =
    281,470,681,743,360), proven over `A in [0, 2^63]`; width 32 suffices
    only for `k == 1`, width 64 for the other 131,068 divisors. Here
    `qmag = round_RNE(A/k)`; the magic fits 64 bits and the shipped path uses
    one 64x64 -> 128 multiply plus shift. Divisor `±1.0` (`k == 1`) is the
    exact identity / negation with MIN saturation.
  Proof condition: `NMAX * (D - 1) < 2^shift`, `M = ceil(2^shift / D)`; a
  width too small for the exact magic is rejected, never accepted inexact.
  Out-of-range values (for example raw 65536 or `65536<<32`) are rejected
  and use the dynamic `div_q32` path.

## Gate (`scripts/test_e10_3a.sh`)

`runtime/src/q32_fast_probe.zig` is built with `zig build-exe -O ReleaseFast`
by the gate. Measured counts from the clean run:

- **Fixed vectors**: 810 mul pairs + 810 div pairs (28 edge values paired
  with all 28, plus 26 explicit RNE tie pairs), 0 mismatches.
- **Randomized sweeps**: 262,144 full-range signed pairs each for mul and
  div, seed `0xe103a5eed`, 0 mismatches.
- **Exhaustive reduced domain**: all 65,536 16-bit patterns swizzled into
  high and low halves of both operands (sign bits varied), 65,536 mul pairs
  and 65,536 div pairs, 0 mismatches.
- **Constant-divisor coverage**: whole accepted set = 131,070 raw divisors
  plus 131,070 Q32.32 scaled divisors = 262,140 accepted divisors; every
  accepted divisor's proof condition and `M = ceil(...)` rechecked
  independently; 0 build failures, 0 proof failures; width counts
  `width32=4 width64=131068 width128=131068`; 3,145,680 bit-exact const-div
  checks; raw widening (32/64 reject raw 3, 128 accepts) and scaled widening
  (32 rejects `3<<32`, 64 accepts) proven; `1<<32` and `3<<32` included;
  out-of-range rejected; zero divisor defined 0.
- **Hard edges**: explicit checks all pass (`cases_fail=0`); total checks
  `mul=328,490`, `div=3,474,170`, `total_mismatches=0`.
- **Sabotage**: `--sabotage` runs three planted faults: `bad-shift` (mul
  shift 32 -> 31, 544 mismatches), `bad-magic` (magic LSB xor 1, 18
  mismatches), and `bad-carry` (drops the `p00` high-word carry into the mid
  partial product in the new limb code, 126 mismatches). All three land and
  the probe exits 1; the gate exits non-zero (1). Normal gate exits 0.
- **Default untouched check**: gate greps `q32_fast` out of `q32.zig`,
  `vm.zig`, `lila_aot_bridge.zig` and `compiler/src`; none found.

## Speed: before and after this commit

Same shared VM, `ReleaseFast`, 131,072 random full-range cases per sample.
Before this commit: 5 interleaved fast/reference pairs, one run.
After this commit: 3 repeated runs x 11 interleaved triples (33 samples per
path), rotating fast/reference/opt order; median ns/op and range printed.
"opt" is the probe's compiler-optimized equivalent (branchless RNE formula
for mul/div; comptime `/3` magic for scaled constant 3; identity for 1.0;
`refDiv(a,3)` for raw constant 3). Before commit's probe did not have the
opt baseline column; before opt was not measured.

| path | before fast | before ref | before fast/ref | after fast | after ref | after opt | after fast/ref | after fast/opt |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `mul_q32` | 8.86 | 5.24 | 1.69x slower | 3.07 | 4.80 | 4.76 | 0.64x | 0.64x |
| `div_q32` full-range | 13.41 | 14.93 | 0.90x | 13.31 | 14.28 | 12.12 | 0.93x | 1.10x |
| `div_q32` small numerator | 16.21 | 15.65 | 1.04x | 15.58 | 18.69 | 13.29 | 0.83x | 1.17x |
| `const_div_q32` scaled `3<<32` (3.0) | (not in old range) | — | — | 1.40 | 5.21 | 4.04 | 0.27x | 0.35x |
| `const_div_q32` scaled `1<<32` (1.0) | (not in old range) | — | — | 0.28 | 0.63 | 0.28 | 0.44x | 1.00x |
| `const_div_q32` raw `3` | 14.99 | 6.44 | 2.33x slower | 5.19 | 5.45 | 5.45 | 0.95x | 0.95x |

Values are median ns/op; ratio < 1 means fast is faster. Harness total-ns
ranges for the 33 samples (divide by 131,072 for per-op range) from the clean
gate run: mul fast `[382648,661616]` ref `[597726,803271]` opt
`[590721,2763672]`; div_full fast `[1599947,5333871]` ref
`[1687126,5282188]` opt `[1498880,8361793]`; div_small fast
`[1927302,7122048]` ref `[1802059,5900562]` opt `[1656048,6833099]`;
const_scaled3 fast `[169192,280735]` ref `[659385,754199]` opt
`[505692,2633567]`; const_scaled1 fast `[35728,78450]` ref
`[82156,105679]` opt `[35876,45474]`; const_raw3 fast
`[640066,2727100]` ref `[670923,2782968]` opt `[667373,1384557]`.
Outliers on this shared VM are 2-8x; medians are stable across three clean
runs: mul fast 3.07-3.63 ns/op vs ref 4.80-6.80 and opt 4.76-6.23;
full-div fast 13.31-17.32 vs ref 14.28-17.96 (opt 12.12-15.73); small-div
fast 15.58-19.08 vs ref 16.84-18.69 (opt 13.29-16.63); scaled3 fast
1.40-1.83 vs ref 5.21-6.88 (opt 4.04-5.27); scaled1 fast 0.28-0.33 vs ref
0.63-0.79 (opt 0.28-0.34); raw3 fast 5.19-6.60 vs ref 5.45-6.90 (opt
5.45-6.91).

Div result as measured and accepted: the `div_q32` speed chase stops here.
Small and full `div_q32` are at parity to a modest gain over the widening
reference and remain behind the compiler-optimized baseline. No div speedup
is claimed beyond the numbers above.

Plainly: **`mul_q32` target is met** — limb hot path is about 0.64x the
widening reference and the compiler-optimized branchless formula in the
latest run (repeated range 0.53-0.65x, roughly 1.5-1.9x faster). The scaled
constant-divisor path is clearly faster for 3.0 (about 3-4x faster than ref
and opt) and at parity with the compiler identity for 1.0. Raw constant 3 is
at parity to slightly faster. `div_q32` full-range is around parity to
modestly faster than the widening reference (0.93-0.98x across runs) but
slower than the opt branchless baseline (about 1.10x). Small-numerator div
is around parity to modestly faster than the widening reference (0.83-1.04x
across runs) but slower than the opt baseline (1.15-1.22x). No speedup is
claimed for those div paths.

## What was tried that did not work

- Previous commit: generic u128 product for `mul_q32` was 1.69-2.07x slower
  than the widening reference (plus a runtime sabotage branch and branchy
  sign/magnitude handling). Replaced by the limb hot path and comptime
  sabotage specializations.
- Previous commit: u256 product for `const_div_q32` was 2.33-5.0x slower than
  the compiler-optimized constant division; replaced by four 64x64 -> 128
  partial products for raw constants and one 64x64 -> 128 multiply for
  scaled Q32.32 constants.
- First sabotage attempt for the limb code dropped the mid carries `c1+c2`
  into `q_hi`; it was not observable because `p11>>32` is nonzero or
  saturation hides the change (0 mismatches over all checks). Replaced by
  dropping the `p00` high-word carry into the mid limb, which the gate
  catches with 126 mismatches.
- Div small-numerator still pays one u64 divide plus clz/normalization; it is
  not faster than the compiler-optimized baseline in this probe.

## Not covered

- No IR lowering, no VM opcode, no default-build opt-in switch, no AOT/compiler
  integration; this slice ships a standalone library and its probe/gate only.
- No benchmark of real cart VM workloads; only the probe loop on this VM.
- Accepted magic set is raw `1..=65535` plus Q32.32 `k<<32` for
  `k=1..=65535`; other raw constants (for example `65536`, `1<<31`) use the
  dynamic `div_q32` path.
- No ARM64 hardware run, no Wasm build of this module, no exhaustive full
  64-bit domain (impossible), only the reduced exhaustive 16-bit swizzled
  domain plus randomized sweeps.

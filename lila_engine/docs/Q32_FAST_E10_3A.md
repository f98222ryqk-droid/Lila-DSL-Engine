# Slice E10.3a — opt-in exact fast Q32.32 mul/div and constant-divisor magic

Status: library + probe/gate implemented on `agent/E10.3a`; opt-in only. No
default build, VM, AOT, compiler, rule, opcode, wire format, golden hash, or
existing gate assertion changed. `q32_fast.zig` is a standalone library for a
future IR-lowering slice; `q32.zig` `rawMul`/`rawDiv` keep their existing
semantics and are not imported from here.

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

- `mul_q32(a, b)`: exact 64x64 -> 128 multiply (`u128` product; one hardware
  low/high multiply on x86_64/ARM64; explicit four-limb `mulU64Wide` is kept
  as a helper), a 32-bit shift and one RNE increment. No floating point, no
  `as f32` round trip.
- `div_q32(a, b)`: dynamic divisor. If `abs(a) <= 0xFFFFFFFF`, the numerator
  `abs(a) << 32` fits in `u64`; when that numerator also fits after
  `clz(D)` normalization it does one `u64` divide on normalized operands;
  otherwise (numerator fits but shift does not) it still does one exact `u64`
  divide with exact remainder. If `abs(a)` does not fit, it falls back to an
  exact `u128` widening divide with exact remainder, never a truncating slow
  path. Both branches use the same RNE rule.
- `build_const_div_magic(d)` / `const_div_q32(a, m)`: Granlund-Montgomery
  magic multiply-high plus shift, built at build time for a literal or
  provably constant divisor. Accepted constant range: `1 <= |d| <= 65535`
  raw (`d == 0` returns a defined zero-magic kind). Widths 32, 64, 128 are
  tried in order; a width that cannot hold the exact magic is rejected, never
  accepted inexact. For the 96-bit numerator domain `[0, 2^95]` the proof
  condition checked by the builder is `(2^95) * (D - 1) < 2^shift` with
  `M = ceil(2^shift / D)`; width 32 suffices only for `|d| == 1` (2
  divisors), width 64 for none of the accepted range, width 128 for the
  other 131,068 divisors.

Limits accepted on purpose: Q32.32 raw constants above 65,535 (including
`1.0 = 1 << 32`, `2.0`, `3.0`) are outside this slice's magic range and use
the dynamic `div_q32` path; widening the magic range to full i64/common
Q32.32 literals would need a wider build-time proof (u256) and is a decision
for Sanad. The 128-bit magic multiply in `const_div_q32` currently uses a
`u256` intermediate and is slower than the compiler-optimized constant
reference in the probe.

## Gate (`scripts/test_e10_3a.sh`)

`runtime/src/q32_fast_probe.zig` is built with `zig build-exe -O ReleaseFast`
by the gate. Measured counts from the clean run:

- **Fixed vectors**: 599 mul pairs + 599 div pairs (all 24 edge values paired
  with all 24, plus explicit RNE tie pairs), 0 mismatches.
- **Randomized sweeps**: 262,144 full-range signed pairs each for mul and
  div, seed `0xe103a5eed`, 0 mismatches.
- **Exhaustive reduced domain**: all 65,536 16-bit patterns swizzled into
  high and low halves of both operands (sign bits varied), 65,536 mul pairs
  and 65,536 div pairs, 0 mismatches.
- **Constant-divisor coverage**: whole accepted range `1..=65535` both signs
  = 131,070 divisors; every accepted divisor's magic proof condition and
  `M = ceil(...)` rechecked independently; 0 build failures, 0 proof
  failures; width counts `width32=2 width64=0 width128=131068`; 1,572,840
  bit-exact const-div checks; widening proven (`max_width=32` and `64` reject
  divisor 3, `128` accepts); out-of-range divisor rejected; zero divisor
  defined 0.
- **Hard edges**: explicit checks all pass (`cases_fail=0`); total checks
  `mul=328,279`, `div=1,901,119`, `total_mismatches=0`.
- **Sabotage**: `--sabotage` runs two planted faults: `bad-shift` (mul shift
  32 -> 31, 375 mismatches) and `bad-magic` (magic LSB xor 1, 20 mismatches).
  Both land and the probe exits 1; the gate exits non-zero (1). Normal gate
  exits 0.
- **Default untouched check**: gate greps `q32_fast` out of `q32.zig`,
  `vm.zig`, `lila_aot_bridge.zig` and `compiler/src`; none found.

## Speed (honest, noisy shared VM)

Wall-clock in the probe, `ReleaseFast`, 131,072 random full-range cases per
pair, 5 interleaved fast/reference pairs per measurement, median ns/op. One
clean gate run on this shared VM:

| path | fast ns/op | widening reference ns/op | ratio (fast/ref) |
|---|---:|---:|---:|
| `mul_q32` | 8.86 | 5.24 | 1.69x (slower) |
| `div_q32` full-range (fallback + fast) | 13.41 | 14.93 | 0.90x (faster) |
| `div_q32` small numerator (u64 path) | 16.21 | 15.65 | 1.04x (slightly slower) |
| `const_div_q32` divisor 3 magic | 14.99 | 6.44 | 2.33x (slower) |

Repeated runs on this VM vary by roughly 1.5-2x because the machine is
shared; earlier probe runs measured `mul` 1.69-2.07x slower, full-div
0.79-1.00x, small-div 0.75-1.20x, const-magic 2.3-5.0x slower. Plainly:
**the fast mul path is not actually faster than the widening reference yet**
(RNE magnitude/sign handling costs more than the single signed widening
multiply), the full-range div path is around parity to modestly faster, the
small-numerator div path is around parity (not reliably faster), and the
constant magic path is slower than the compiler's optimized constant
division in the probe because of its u256 multiply. No speedup is claimed
beyond these measurements.

## Not covered

- No IR lowering, no VM opcode, no default-build opt-in switch, no AOT/compiler
  integration; this slice ships a standalone library and its probe/gate only.
- No benchmark of real cart VM workloads; only the probe loop on this VM.
- Accepted magic range is only `|d| <= 65535` raw; common Q32.32 constants
  above that use dynamic division.
- No ARM64 hardware run, no Wasm build of this module, no exhaustive full
  64-bit domain (impossible), only the reduced exhaustive 16-bit swizzled
  domain plus randomized sweeps.

# B8 — the Lane B final battery

`lila_engine/scripts/test_B8.sh` is the closing gate of Lane B (B1..B8). It does
not add a new render law. It proves that every law Lane B shipped still holds on
the branch that is about to land, and that Lane B costs the shipped engine only
what it should.

## What it checks

1. **All seven Lane B gates are green**, run in parallel, one process per slice
   with its own build dir: `test_B1.sh` .. `test_B7.sh`. A gate counts only if it
   exits 0 *and* prints its own `<Bn> OK:` summary line.
2. **No golden drift.** `freeze_goldens.sh --check` must report zero drift over
   the sealed corpus, the manifest's own sha256 must not change during the run,
   and every pinned Lane B number must still be printed by its own gate:

   | gate | pinned number |
   |---|---|
   | B1 | `words=3584` (mesh twin, 512 rays x 7 words) |
   | B2 | `words=1024` (terrain twin) |
   | B3 | `0x3BD6E05517CC78B2` (bounce / no-collision frame-20 state hash) |
   | B4 | `ulp_max=2` (GGX + IBL twin bound) |
   | B5 | `0x9420DDE60E05DDF4` (bloom + ACES frame hash) |
   | B6 | `0x85AF02AABA454441` (cull + batch frame hash) |
   | B7 | `one-bone case` leg (16/16 bit-identical) |

3. **Wasm size on/off.** `PARTICLES` is the only Lane B runtime flag wired into
   the engine (`engine_config.zig`), so it is the flag that can move the shipped
   bytes. The gate copies `runtime/src`, builds `wasm.zig` twice
   (`wasm32-freestanding`, `-mcpu=generic+simd128`, `-O ReleaseSmall`,
   `-fno-entry -rdynamic`), once with the flag off (the default) and once with it
   on, and requires `on >= off` and the delta under the 8192 B ceiling.
4. **The probe-only laws cost 0 B.** `pbr_material.zig`, `postfx.zig`,
   `batch.zig` and `skinning.zig` are imported by no engine file (only by their
   `probe_*` harnesses), so they cannot add a byte to a cart that does not use
   them. The gate fails if any engine file starts importing one.

## Environment preflight

`build/` is git-ignored, so a fresh worktree has no `build/wgsl_tools`. The gate
points it at `$WGSL_TOOLS_DIR` or `$HOME/.cache/lila/wgsl_tools` before the twin
gates run. Without this the WGSL twin gates fail on a fresh checkout even though
the code is correct.

## Sabotage leg

`--sabotage` breaks one shipped law per leg, proves the break landed twice (a
grep of the patched source line, and the fault visible in the sub-gate's own
output), runs the battery on that gate through the same code path and requires
the battery to FAIL. The files are restored in an `EXIT` trap and the clean
gates must be green again afterwards.

- (a) `skinning.zig` divides by `1.0` instead of `wsum` -> B7 reports
  `norm_exact=false`, the battery exits non-zero.
- (b) `batch.zig` gives each batch `counts[kind] / 2` -> B6 reports moving
  pixels (`diff_bytes > 0`), the battery exits non-zero.

The leg itself always exits non-zero (AGENTS.md 3.2), and the whole leg takes
about 36 s.

Each fault leg compiles with its own `zig` cache dir. A shared cache was seen to
serve the pre-fault binary when the patch landed inside the same second (zig
validates an input file by its stat before it hashes it): the patched law was on
disk, and B7 still printed the clean numbers. With a fresh cache dir the fault
is always visible. This matters for the accept script, which runs the sabotage
leg immediately after the clean battery.

## Measured on 2026-12-29 (branch rebased on main at 984bacc)

| item | value |
|---|---|
| clean battery | 18 checks, 0 failed |
| wall time, seven gates in parallel | 124 s (B3 dominates: it builds runners) |
| Wasm `PARTICLES` off | 1,180,816 B |
| Wasm `PARTICLES` on | 1,183,353 B |
| delta | +2,537 B (ceiling 8,192 B) |
| golden corpus | 124 files, zero drift |
| sabotage (a) | battery exit 1, B7 `norm_exact=false` (fresh zig cache) |
| sabotage (b) | battery exit 1, B6 `diff_bytes=4192` (fresh zig cache) |
| sabotage leg wall time | ~36 s |

The B3 slice entry in `WORKLOG.md` recorded off 1,179,195 / on 1,183,058 B. The
absolute sizes moved because Lane A landed compiler and ABI changes on `main`
after B3; the flag's own cost is unchanged in kind (+3,863 B then, +2,537 B now,
both far under the ceiling).

## What is not verified

- The battery is a re-run of the seven slice gates. It does not add a GPU leg,
  an ARM64 leg or a timing claim; each slice's own "NOT VERIFIED" list still
  stands. The browser WebGPU leg for the four WGSL twins is B9
  (`scripts/test_B9.sh`, `docs/B9_VERIFY.md`), a separate gate. B9 also fixed
  B1's `--sabotage` exit convention (caught faults now exit non-zero per
  AGENTS.md 3.2) and made the B4 `lit=1024` check exact.
- `PARTICLES` is the only Lane B flag wired into the engine. The other four laws
  are probe-only modules, so "features off" for them means "not linked", which
  is proven by the import check rather than by a second build.
- The battery trusts each sub-gate's own excuse for a tolerance (B4's 2-ULP GPU
  fma bound, B7's f32-vs-f64 bound). It does not re-derive them.

# turbo_rush Mosaic render performance — the R1–R10 run

One document for the whole speed run on the modern Mosaic plane. Every number
here was measured on this machine with `scripts/render_bench.sh` (300 frames,
seed 7, 5 runs, min / median / max of the stage ms a frame unless stated) and
is copied from the slice log in [WORKLOG.md](../WORKLOG.md). Where a slice was
not a clock win, it says so.

## 1. The result

| | before (R1 base `d933e81`) | after (R9 `ba067ca`) |
|---|---|---|
| total, shadow off | **1355.92 ms** | **37.40 ms** |
| total, shadow on | 1384.68 ms | 38.85 ms |
| kernel stage, off | 1330.44 ms | 18.01 ms |
| shade stage, off | 17.75 ms | 11.71 ms |
| kernel calls a frame | 656,778 (R3) -> 2,347,499 at the start | 184,564 |
| kernel calls a group | 26.7 (sphere bound, R3) | 7.5 (R8) |

36.3x on the total, 73.9x on the kernel stage. The picture is unchanged against
the R3 reference: 0 differing pixels in 6 of 6 frames.

## 2. The slices

| slice | commit | what it did | total, off (median) | verdict |
|---|---|---|---|---|
| R1 | `ab872dd` | `--bench-render`, per-row cull by screen box | 1355.92 -> 320.74 | win |
| R2 | `9b61aa6` | lane-invariant hoists; mesh arm measured at 2.5 ms | 320.74 -> 239.01 | win |
| R3 | `7fd5a25` | box builder uses `1/h` | 239.01 -> 117.58 | **win; visible change on purpose** |
| R6 | `47882e8` | arm audit, reciprocal-convention comments only | 117.58 -> 120.96 | **no clock win** (no maths changed) |
| R4 | `303b289` | per-group row buckets (`buildGroupBuckets`) | 120.79 -> 85.27 | win |
| R5 | `f78e651` | box identity-rotor fast path; shade cuts (sunDir, albTab, bloom tiles, blob early-out) | 85.27 -> 75.07 | win |
| R7 | `4c6e6b5` | blob grid (4-unit cells), 67.5 -> 14.80 candidate tests | 75.07 -> 77.73 | **no clock win** (recorded as such) |
| R8 | `097b37d` | box screen box from the 8 corners, exact by convexity | 77.73 -> 37.40 | win |
| R9 | `ba067ca` | instrumentation: the rest of the frame measured | 37.40 -> 38.34 | **no cut, no win** (measurement) |
| R10 | this slice | stable-quadratic probe (leg 2p) + this document | 38.34 | no cut, no win |

R6, R7 and R9 did not move the clock. R7's win was in the candidate count
(67.5 -> 14.80 a pixel), which showed up as shade 13.33 vs 14.20 ms, inside the
slice's spread. R9 measured and cut nothing. R10 adds no shipping work.

**The R3 box fix moved pixels on purpose.** It replaced the per-box divide with
`1/h`, which changes the last bit of the box's distance and so changes some
edge pixels. That is the one slice where the output is not identical to the
previous slice's output; after R3 the reference became `build/r3_ref_ppm/`, and
every slice since has been compared against it and held 0 differing pixels in
6 of 6 frames.

## 3. Where the 37.4 ms sits (R9 measurement)

| part | ms a frame |
|---|---|
| total | 37.16 |
| tile loops (all groups) | 36.87 |
| — kernel stage | 17.61 |
| — shade stage | 11.46 |
| — group setup | 4.40 |
| — loop control (bucket merge, row loop) | 3.40 |
| buildGroupBuckets | 0.19 |
| buildBlobGrid | 0.04 |
| buildRowScreen | 0.013 |
| buildBloomTiles | 0.001 |
| buildRows (mesh 0.020, hud 0.003) | 0.034 |
| the bench's own clock pairs | < 0.01 |

The sum closes to the hundredth. The "7.8 ms of runner work" that sat outside
the timed stages in R8 was never the runner: it is the group setup (4.4 ms:
8 sqrts and 24 divides for the eight rays, 170–179 ns a group) and the loop's
own control (3.4 ms). The per-frame builds are 0.26 ms in total.

Inside the kernel stage: box arm 10.7 ms over 147,964 calls (72 ns a call),
mesh 2.5 ms, sphere + capsule 1,281 + 868 calls, text 361 calls. Inside the
shade stage: the loop floor 4.19 ms, the tone map 2.29 ms, the blob ~3 ms, the
rest `shadeHit`, GGX and the sun direction.

## 4. The rules we held to

- **Bits locked.** Every cut had to produce 0 differing pixels in 6 of 6 frames
  against `build/r3_ref_ppm/`, two full-frame hashes (seed 7 300 frames
  `0x10C40DB5022A35A5` off and on; seed 8 60 frames `0x6A9E38C601B558F0`), the
  state gate (90/90) and the snapshot gate (9/9), with no re-record. The one
  exception was R3, approved in advance.
- **One commit, one slice.** Pushed fast-forward, never force. Three strikes and
  the slice is reverted and split.
- **Teeth for every cut.** Each cut ships a sabotage flag (`--corrupt-cull`,
  `--corrupt-bucket`, `--corrupt-ident-rotor`, `--corrupt-bloom-tiles`,
  `--corrupt-blob-grid`, `--corrupt-exact-box`) and a leg that runs it and
  asserts pixels move: 2j 152,054, 2k 5,232, 2l general=0, 2m 257,314 / 468,
  2n 1,406, 2o 198,393.
- **Median of 5, with spread.** A slice counts as a win only when the median
  moves by more than the previous slice's spread. Nothing under ~4 ms is chased
  alone unless it is a step to a bigger cut.
- **No faked numbers.** Where a thing was not measured (the 16-lane shape in R9),
  the log says "not measured" and gives the reasoning as reasoning.

## 5. The floor

**28 ms** is the floor estimate for this frame, made in R8 from the measured
pieces: the kernel stage's box arm at its floor (a further call cut needs
occlusion), the group setup's ray maths, the shade loop (4.19) and tone map
(2.29) accepted, the mesh 2.5. At 37.4 ms measured, 10.7 ms of the gap is the
box arm and 4.4 the group setup; the remainder is inside the floors. That is
why the run stops here: no exact cut above 4 ms is left.

## 6. What was left out of scope

- **Occlusion** — a depth or visibility structure in front of the kernel would
  cut box calls further but changes the kernel's contract. Untouched by
  agreement.
- **The tone map** (2.29 ms) — accepted floor.
- **The loop overhead** (4.19 ms in the shade stage) — accepted floor.
- **16-lane groups** — not built (it needs an emitter change, all 8 fixtures
  regenerated, new bucket geometry and a new group loop). The R9 decomposition
  predicts 0–2 ms at best and a real risk of losing. Not measured, no numbers.
- **The stable-quadratic form** — the probe in R10 confirms the current form is
  better than the naive one on real rows (see WORKLOG R10), but the kernel
  already uses it; nothing to change.

## 7. Reading the log

`WORKLOG.md` has one section per slice with the full evidence. The gates are in
`scripts/test_turbo_rush_mosaic.sh` (legs 2j–2p) and the 18-gate runner is
`build/r1_gates.sh`. The bench is `scripts/render_bench.sh`
(`RUNS=5 FRAMES=300`).


## 8. Slice S3 — full-feature turbo_rush cart cost (2026-12-15)

New opt-in `turbo_rush/turbo_rush_s3.libyte` adds textures (8 atlas tiles),
soft 8-tap PCSS shadows, 3D audio voices, and the live glyph HUD on top of
the same 512x384 Mosaic scene. Measured with `--bench-render --timings
--no-audio`, seed 7, 60 rendered frames, 5 batches x 9 interleaved runs
(total = `BENCH stage=total` + `turbo total` ms/frame):

| scene | runs | median ms/frame | batch-median range | all-run spread |
|---|---:|---:|---:|---:|
| `--s3-off-all` (features off) | 23 | **52.523** | 51.356..53.944 | 47.094..60.581 |
| S3 features on | 22 | **60.995** | 59.931..62.582 | 55.679..67.858 |

Added cost of textures + shadows + audio + HUD: **+8.472 ms/frame**
(+16.1%). Gate: `scripts/test_turbo_rush_mosaic.sh` (see its S3 section).

# Slice E10.3c — opt-in v21 wire + always-on legacy lift

Status: implemented on `agent/E10.3c`; one atomic commit, not merged.

**v21 emission is opt-in.** The switch is `LILA_WIRE_V21=1` (also accepts
`true`, `yes`, `on`; unset or any other value is off). An ordinary build with
the switch off emits the legacy feature-driven wire versions v1..v20 and keeps
the shipped artifact byte-identical:

- `web/lila.wasm`: **1,179,195 B**, SHA-256
  `dc634d66db3c60b236fefc604105822cef64f2a7f7ec460cf2d7c29ddcaf427e`
- `runtime/wasm.wasm`: same bytes and hash
- `runtime/runner`: **14,792,600 B**, SHA-256
  `08aa9997d49a647dbef32cf0addf48dafc89018b3ab0c7e5b7501c8a0f44e9c2`
- `scripts/test_export.sh --checks-only`: **PASS=34 FAIL=0**, pin untouched

The prebuilt binaries are not changed by this slice. The lossless legacy lift
in the runtime loader source is always on; reading old carts cannot regress.

## Wire contract (switch on)

`spec/render_spec.toml` gains one `[[wire_version]]` entry:

```toml
[[wire_version]]
name = "latest"
version = 21
legacy_min = 1
legacy_max = 20
```

`compiler/build.rs` validates it and stamps the constants into both generated
registries during normal `cargo build` (no generated file is hand-edited):

- `compiler/src/gen_spec_registry.rs`: `WIRE_VERSION_LATEST = 21`,
  `WIRE_VERSION_LEGACY_MIN = 1`, `WIRE_VERSION_LEGACY_MAX = 20`
- `runtime/src/gen_spec_registry.zig`: same three constants

The generated `SPEC_HASH` moved from `a1a8e9aa0835a304` to
`99bcb084393ba0e5` because the manifest changed; both registries carry the new
hash.

### Native v21

With `LILA_WIRE_V21=1`, a native v21 cart keeps the v20 layout and appends one
always-present trailer after the drawq trailer. Header flags bit 10
(`0x0400`) marks it.

```
u16  slot_count
per slot:
  u16  tf index
  u8   width: bit 7 = signed, bits 0..6 = 8 | 16 | 32 | 64
```

The loader enforces `bit 10 set <=> ver >= 21` and rejects unknown width bit
patterns. A slot missing from the table means the lossless full-width 64-bit
fallback. With the switch off the compiler never emits version 21, never sets
bit 10, emits no storage-width trailer, and never runs the Q32.32 planner.

### Lossless v1..v20 lift (always on)

`libyte::upgrade_to_v21` writes an 8-byte v21 wrapper:

```
"LIBY" u16 21 u16 0x8000  +  exact original cart bytes
```

The loader sees `ver=21, flags=0x8000` at the top of `loadInner`, unwraps the
first 8 bytes and runs the original parser on the embedded cart. No section is
re-encoded, so draws, state bytes, and report values stay identical. The lift
costs exactly **+8 bytes** per cart and does not depend on the switch.

`loader.zig` also widens the v56 bit-8 tamper law from the exact ceiling
`ver == 16` to the forward-compatible floor law (bit 8 requires `ver >= 16`,
`ver == 16` still requires bit 8), so a v21 cart can carry locale variants and
the v21 trailer together.

## Storage widths from the E10.3b planner (switch on)

With `LILA_WIRE_V21=1`, `compiler/src/lib.rs` runs
`opt::q32_storage::plan_module` on the verified post-optimization SSA module
before codegen and passes its slot widths to the emitter. The emitter writes
them verbatim; no width is guessed at emission. With the switch off the planner
is not called and no width table is written.

Measured by `compiler/examples/e10_3c_probe.rs` with the switch on:

| sample | size | version | slots | width bytes | result |
|---|---|---|---|---|---|
| narrowable (no call-like clobber) | 179 B | 21 | 2 | `0x08,0x08` | unsigned 8-bit planned |
| unproven (math-fn call clobbers storage) | 179 B | 21 | 2 | `0xc0,0xc0` | signed 64-bit lossless fallback |

`LILA_WIRE_V21=1 lilac build demo/micro.lila` gives a native v21 cart: 159 B,
version 21, flags `0x0400`, storage trailer count 0 (2-byte trailer). The
default build of `demo/micro.lila` is 138 B, version 1, flags `0x0000`.

## Round-trip proof

`scripts/test_e10_3c.sh` walks every committed `.libyte` cart whose version is
1..20 (348 carts; committed versions present: 1,5,6,7,13,18,20). For each cart
it:

1. runs `e10_3c_probe upgrade IN OUT`;
2. checks the output is the v21 wrapper (`+8 B`);
3. runs a temporary new-loader runner on the original and the lifted cart for
   2 frames with `--record`;
4. compares runner exit code, every `  frame ` draw/report line, and the exact
   LIR2 movie bytes (input log + state-hash chain).

Result with the switch on: **348/348 equal, 0 mismatches**; 345 carts run with
rc 0, the other 3 invalid fixtures fail identically before and after the lift
(same rc, no movie).

## Size and speed effect (true numbers)

### Default mode (switch off): zero change

- Shipped WebAssembly artifact: **0 B change**, **1,179,195 B** SHA-256
  `dc634d66...` (pinned prebuilt, untouched).
- Shipped native runner: **0 B change**, **14,792,600 B** SHA-256 `08aa9997...`.
- Default cart bytes: legacy v1..v20 exactly as before; micro is 138 B v1.
- Planner work: **0** (not called); runtime speed: **0** change; memory: **0**.
- `test_export.sh --checks-only`: **PASS=34 FAIL=0**.

### Switch on: where the Wasm growth goes (measured rebuilds)

The earlier 14,925 B difference came from rebuilding the prebuilt Wasm, not
only from v21 code. Controlled builds with the same Zig/toolchain:

| build variant | Wasm bytes | delta vs committed |
|---|---:|---:|
| committed pinned `web/lila.wasm` | 1,179,195 | 0 |
| pristine rebuild of parent source (`30376af`) | 1,193,786 | +14,591 |
| parent + legacy-lift wrapper only | 1,193,886 | +14,691 |
| parent + allow v21 + header gates | 1,193,853 | +14,658 |
| parent + wrapper + header gates | 1,193,953 | +14,758 |
| parent + all E10.3c loader changes | 1,194,120 | +14,925 |

Breakdown of the E10.3c loader changes on top of the pristine parent rebuild:
**+334 B total**, all in the Wasm `code` section:

- legacy lift wrapper: **+100 B** (useful for every old cart; always on)
- v21 allow/header gates (allow ver 21, bit-8 floor widening, bit-10 floor):
  **+67 B** (`allow 21` alone is +0 B; the gates add +67 B)
- v21 storage-width trailer parser: **+167 B** (only used by v21 carts)

The v21 **emission path** is Rust compiler code and contributes **0 B** to
`lila.wasm`. The remaining **+14,591 B** (97.7% of the earlier 14,925 B) is a
pre-existing source-vs-prebuilt gap: rebuilding the parent source with the
current toolchain adds 22 functions, 18 types, 119 B exports, 152 B data and
14,280 B code, even with the old loader. It is not v21 code and does not occur
in default builds because the pinned prebuilt is left untouched.

- Native v21 wire size: no reduction. It adds `2 + 3 * slot_count` bytes over
  the equivalent v20 layout: **+2 B** for `demo/micro.lila` (0 planned slots),
  **+8 B** for each 2-slot probe sample. Lifting an old cart adds **+8 B**.
- Runtime speed with v21: **0** measured or expected change. The loader
  validates the width table, but the VM still uses the legacy cell layout; no
  VM packing, snapshot, or hash path changed.
- Runtime memory with v21: **0** change.
- State / golden hashes: zero drift; `freeze_goldens.sh --check` verifies 124
  files, zero drift; state gate remains 90/90 + 9/9.
- Actual narrowed VM cell packing is not wired in this slice; no speedup is
  claimed.

## Gate and sabotage

`scripts/test_e10_3c.sh` covers both modes and returns **PASS=6 FAIL=0**:

1. builds probe and a temporary new-loader runner; prereqs present;
2. switch on: spec/generated wire 21 + probe narrow/fallback widths;
3. switch on: native v21 micro builds and runs on the temporary runner;
4. switch on: all 348 old carts lift and run identically;
5. switch off: pinned artifacts unchanged, legacy micro runs, export
   `PASS=34 FAIL=0`;
6. goldens 124 files zero drift.

`--sabotage` plants two faults and exits **1** when both are caught:

- `bad-width`: rewrites unproven 64-bit slots to 8-bit; probe catches
  `mismatches=2`, rc 1.
- `bad-lift`: naive version-byte bump without wrapper; runner on a v1 cart
  returns rc 1 vs original rc 0 (movie/frame lines diverge).

## Full battery on `agent/E10.3c`

- `cargo test --release` (from `compiler/`): 474 lib passed, 195 bin passed,
  2 ignored, 0 failed.
- `test_state_gate.sh`: 90/90 hashes, 9/9 snapshots.
- `test_fp_rules.sh`: PASS.
- `render_gate.sh --strict`: ALL GREEN 26/26 (generated build/render_gate
  restored afterward).
- `freeze_goldens.sh --check`: 124 files verified, zero drift.
- `test_export.sh --checks-only`: **PASS=34 FAIL=0**, pinned Wasm check green,
  pin untouched.
- `test_vdg_gate.sh`: PASS=21 FAIL=1, only the known stale Turbo Rush report
  pin (`FAIL: Turbo Rush VDG report values wrong`), untouched.
- `test_e10_3c.sh`: PASS=6 FAIL=0; `--sabotage` both faults caught, rc=1.

The older standalone `test_e10_3b.sh` default-path grep is superseded when the
switch is on (the E10.3b planner is wired only for v21 emission); it was not
edited.

## Decisions and notes

- v21 emission is opt-in via `LILA_WIRE_V21=1`; default stays legacy and the
  prebuilt artifacts are untouched.
- `disasm` recognizes the v21 legacy wrapper and prints a banner before the
  embedded cart disassembly.
- No approach hit the three-strike rule.

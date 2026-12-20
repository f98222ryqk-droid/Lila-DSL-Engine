# omniopt-v2.40-source.zip — complete source manifest (supersedes v2.39)

440 files · 2.7MB · verified complete (archive ≡ disk inventory, nothing missing)

## Layout

| dir | files | what it is |
| --- | --- | --- |
| `soul/` | 49 | the optimizer engine (Rust): 33 modules + the NEW `omnimath/` plane (12 modules, ~3.6k lines: strict-IEEE-f32 optimizer ported from omnimath-v1, incl. `big.rs` bigint/Frac, `rng.rs` CPython-parity MT19937, `gate3.rs` compiled-C99 gate) + v2.38's `discover.rs`/`gfx.rs` + `workbench.rs` (the 8-tab wasm UI) |
| `crucible/` | 18 | the .cbl compiler target (lexer/parser/interp/JIT/vm/opt) + bench .cbl programs |
| `rust/crates/omniopt-vdp/` | 42 | the VDP crate: SAT/CEC verification (cec.rs, cert.rs, …) — the formal core |
| `src/` | 71 | the Next.js site (TS/TSX) |
| `benchmarks/` | 84 | 6 real benchmark suites (hash/json/regex/crypto/lz/cargo-text) with their C harnesses, headers, bench.json configs, and small test inputs |
| `demos/` | 45 | demo jobs / showcases |
| `scripts/` | 97 | the harness scripts (fuse-tunnel, census, bolt-lab, the wasm build script `build_wasm_demo_v238.py` lives in /home/z/my-project/scripts) |
| `docs/` | 15 | the research notes (eggcore, WPO, oracle-flat, verification-hardening, …) |
| root | 12 | README, DELIVERY-README, WORKLOGs, Cargo/package configs, Caddyfile, tsconfig … |

87 Rust files (~32,500 lines) + 120 TS/TSX + Python/JSON/C/etc.

## Deliberately NOT in the archive (not source)

- `crucible/core` — an 8.3MB core dump accidentally produced by a JIT debug run
- 8 benchmark `.in` blobs over 1MB (`ben-hash/tests/t1-big.in` 9.1M, `ben-json/t1-big.in` 5.9M, …) — generated test DATA, not source; all `.c`/`.h`/`bench.json` harnesses and the smaller inputs ARE included
- `target/`, `node_modules/`, `.next/`, `.git/` — build artifacts and VCS data
- `bun.lock` — lockfile (regenerable; `package.json` is included)

## Rebuild

- engine + workbench: `cd soul && cargo build --release` (wasm: `cargo build --target wasm32-unknown-unknown --release --features gpu` then wasm-bindgen; full pipeline in `scripts/build_wasm_demo_v238.py`)
- crucible: `cd crucible && cargo build --release`
- vdp: `cd rust && cargo build --release`
- site: `npm install && npm run build` (or serve `soul`'s wasm demo standalone — `download/omniopt-wasm-demo.html` needs no build at all)

## The v2.40 additions (this release)

- `soul/src/specfront.rs` — THE SPEC FRONT DOOR: strict OMNIJSON
  SemanticSpec schema (accept/reject/ambiguous), the example-driven
  from-scratch synthesis tier (found pack565's true arithmetic
  `or(or(b>>3,(r>>3)<<11),(g>>2)<<5)` from 5 examples, latency 21→7),
  example/constraint verification via the oracle
- `soul/src/engine.rs` — spec mode + the spec-examples gate (the ladder
  must reproduce every registered example or the seed ships)
- `soul/src/main.rs` — `soul specsynth <spec.json|->` CLI
- `download/specs/` — pack565 + xor-fold demo specs
- v2.39 additions retained: the omnimath port (12 modules, gates 1-3)

- `download/casual2spec.py` (+ `scripts/casual2spec.py`) — the
  untrusted tiny-model adapter: casual English → z-ai chat (strict JSON
  only) → envelope/fence/hex normalization → `soul specsynth`. Demoed
  live on the essay's exact phrasings: xor-fold (7/7 verified), slang
  pack565 (6/6 verified), ambiguous checksum (exit 3, zero cycles)
- `soul/src/specfront.rs` — curated const pool extended (shift amounts
  9-15, 20, 24, 40, 48, 56 for width-16 layouts); new regression test
  `from_scratch_finds_bgr565_arithmetic` (7-node arithmetic vs 20-node
  ladder on consistent examples)

# SOURCES MANIFEST v2.41

The v2.41 additions (this session):

- `soul/src/idioms.rs` (NEW, ~230 lines) — the recognized-idioms tier:
  SWAR popcount / parity / byteswap / bit-reverse (w16/32/64),
  overflow-free avg, min/max/absdiff as width-parameterized macro
  candidates; every formula numerically verified before being written
  down; the ORACLE verifies each candidate against the spec's examples
- `soul/src/specfront.rs` — idioms compete in `lower_to_job` (cheapest
  example-exact tree wins); `loo_probe` (pub, witness-UNANIMITY
  criterion — the false-positive killer after three weaker designs
  died in testing); `examples_checked` display bug fixed
- `soul/src/main.rs` — `--probe` flag: the leave-one-out consistency
  interrogation surfaced in the CLI (opt-in: evidence, not verdict)
- `scripts/casual2spec.py` + `download/casual2spec.py` — `--probe`
  passthrough; constraint-prompt contract fix (pred, not kind)
- `download/specs/popcount.spec.json`, `bgr565.spec.json` (the
  inconsistent live-demo spec), `bgr565c.spec.json` (consistent) —
  demo/repro material
- `download/WORKLOG-v2.41.md` — this session's record
- `download/omniopt-v2.41-source.zip` — the full refreshed tree

Verification: 56/56 tests green; regressions pack565 (latency 7),
xor-fold (2), popcount (15); live demos — SWAR popcount via the tiny
model (6/6), the model's arithmetic error caught by the probe
(claims 16646, the rest imply 17424).

## The v2.40 additions (retained)

- `soul/src/omnimath/` — the omnimath-v1 tool ported to Rust, zero deps:
  gates 1–3 pass at full canonical size (9.27M exact evals; 400 random
  programs bit-exact; emitted C99 compiled + bit-compared) and the corpus
  ledger matches the Python tool's report line for line (483 → 337 flops,
  13/13 BIT-EXACT)
- `soul/src/main.rs` — `soul omnimath <demo|kernel|gate1|gate2|gate3|optimize>`
- `soul/src/workbench.rs` — tab 8 · OMNIMATH (kernel picker + bit-exact
  verify + the staged prep/pixel/kernel program view)
- v2.38 additions retained: `discover.rs`, `gfx.rs`, the oracle width-mask
  fix, tabs 6/7

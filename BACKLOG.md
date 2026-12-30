# BACKLOG.md — work queue, December 29, 2026 to January 4, 2027

Rules are in `AGENTS.md`. Locks are in `COORDINATION.md`.
Mark a slice `[x]` only after it is merged on `main`. `(blocked: ...)` means wait for
the named slice.

## Lanes

- **Lane A — Agent A** (Lead Architect, PR Gatekeeper): compiler, numerics, frontends,
  AI, importers, release audit of Lane A work.
- **Lane B — Agent B**: Mosaic 3D PBR, lighting, post-FX, culling, instancing,
  animation.
- **Lane C — Agent C**: Wasm E2E, parallel CI, native WebGPU, cross-platform workers,
  world streaming, zero-config multiplayer SDK, visual studio editor, Jan 4 capstone.

## Lane A — Agent A

- [x] F5c — ABI v3 conversion matrix (i64/f64/dd/fixed) and two-word memory load/store for globals, entity fields, arrays and pools; extend `test_abi_v3.sh`; Wasm size delta. Day 1. Merged `0ce13e9` (merge `74c3a49`).
- [x] A0 — control plane bootstrap: `AGENTS.md`, `COORDINATION.md`, `BACKLOG.md`, `lila_engine/scripts/agent_accept.sh`. Day 1. Merged `e5b96fb`.
- [x] F6 — dd as source-level function parameters and returns; single-rounded `fmaDD` (Dekker/Veltkamp or TwoProd+TwoSum); 20,000-case mpmath 110-digit oracle; 3-backend differential; `--sabotage` leg. Day 1. Merged `d2f87fd`.
- [x] F6b — direct `i64(fixed)` conversion (truncating Q24.8 to i64, Q32.32 to i64); keep the v54 rule that `i64(1.5)` rejects; gate with `--sabotage`. Day 1. Merged `9116da8`.
- [x] F6c — direct dd ↔ Q32.32 conversions; decided: later slice, logged as unsupported until then. Day 3 (optional). Merged `a477c27`.
- [x] O1 — profile the 14.2 MB AOT Wasm; dead-strip unused subsystems (ddmath, Vorbis, Opus, phys3d, NavMesh, unused MATH_EXT); dedupe bridge glue; lock a lower ceiling with 100% parity. Day 3. Merged `dd1c125`.
- [x] O2 — wire forge packing and `--soul-opt` into `lilac export`; browser test with assets, audio and frame hashes. Day 3. (blocked: O1) Merged `e856a1b`
- [x] D1a — LSP: nested symbols, cross-file definition, hover types, completion; expand `test_lsp.sh`. Day 4. (editor tests: Lane C C4) Merged `22bdb5a`
- [x] D2a — Lua dynamic strings in a bounded OutArena pool plus stdlib edge cases; dedicated gate. Day 4. Merged `178b28a`
- [x] A7 — C# and Lua interop in one program; importer parity check for glTF/OBJ; gate. Day 4. Merged `3701827`.
- [x] A8 — frontend check: AI-directed code generation path uses the same verifier and gates; record any gap as a new slice. Day 4. Merged `7a794ee`.
- [x] D1b — nested Lua function child symbols in `lilac lsp` document symbols (D1a gap found by C4); gate update; docs. Merged `dd27f4b`.
- [x] A9 — fix the stale `test_export.sh` Wasm pin to the measured default `game.wasm` and ignore `.lilacache/` in root `.gitignore`. Follow-up after D3. Merged `5a30c0e`.
- [x] A10 — static `web/hardware.html` page that reports the real device, graphics hardware and a pinned cart run on whoever opens it; local static Playwright gate with `--sabotage`. Merged `8870bf0`.
- [ ] A13 — stale prebuilt refresh (needs Sanad approval): `web/lila.wasm` / `runtime/wasm.wasm` are committed at 1,179,195 B and a rebuild of the same `30376af` source is 1,193,786 B, so the shipped Wasm is 14,591 B smaller than its own source; `runtime/runner` is also not reproducible (14,792,600 B committed vs 14,999,576 B rebuilt with the E10.3c loader). Refresh the binaries and pins only after Sanad approves; leave all pins untouched until then.

## Lane B — Agent B

- [x] B1 — WGSL twin for the CSS/SDF mesh path; zero code mismatches vs the reference; gate. Day 2.
- [x] B2 — WGSL twin for terrain; zero code mismatches vs the reference; gate. Day 2.
- [x] B3 — particle tilemap/collider bounce-kill in OutArena; gate. Day 2. (blocked: D2a lock only on Lua files; no file overlap)
- [x] B4 — PBR material: full GGX specular and IBL twin parity; frame-hash gate. Day 3.
- [x] B5 — lighting: post-FX bloom and ACES tonemap WGSL twin; frame-hash parity. Day 3. (blocked: B4)
- [x] B6 — frustum culling and instancing batching; pixel-hash parity and draw count. Day 4.
- [x] B7 — animation: skeletal blend and skinning parity gate. Day 4.
- [x] B8 — Lane B final battery: all B gates green, no golden drift, Wasm size on/off. Jan 4. Merged `b4eda40`.
- [x] B9 — Lane B verification hardening: Chromium WebGPU leg for the four WGSL twins, B1 sabotage exit convention (AGENTS.md 3.2), exact B4 lit check, comment fixes. Day 1. Merged `ad6d8a9`.
- [x] B10 — second-driver gate on Mesa lavapipe 25 for the four WGSL twins and fix the PBR bit-for-bit comments (issue #12). Day 1. Merged `66f4171` (PR #13).

## Lane C — Agent C

- [x] V2 — fix `test_casters.sh`, `v62_negtest.sh`, `test_lsp.sh` timeout/race and the `wgsl_tools` preflight; unified parallel gate runner with summary and timings; all 161 gates pass. Day 2.
- [x] V1 — full `.libyte` execution end to end in Node and Playwright Chromium via `wasm.zig`; wyhash parity against the native runner; `test_wasm_libyte_e2e.sh` with 10 or more carts, 0 mismatches, 1-bit flip sabotage leg. Day 2.
- [x] V3 — ARM64 FPCR audit in `fpenv.zig` vs MXCSR `0x1F80`; QEMU/CI ARM64 leg; canonical NaN on ARM64; gate script or cross-build ready if QEMU cannot be installed (name the hardware run as not verified). Day 2.
- [x] O3 — `.lilacache/` content-hash cache for wav fit, glTF, NavMesh and WGSL validate; benchmark on a multi-asset scene; bit-identical vs clean build. Day 3. Merged `131619c`.
- [x] C4 — headless VS Code extension tests for the LSP features from D1a. Day 4. (blocked: D1a) Merged `7f6a076`.
- [x] C5 — native WebGPU backend leg with a real browser run; parity hash against the WebGL path. Day 4. Merged `faa164c`.
- [x] C6 — cross-platform worker pool for the gate battery; one command, per-gate timings, machine-readable summary. Day 5.
- [x] C7 — world streaming: chunk load/unload with bounded memory; gate with load-order independence. Day 5. Merged `722a419`.
- [x] C7b — wire the chunk boundary into `.lilapak`/asset loading and `engine.frame()`, with a nearest-first priority option; decide at that slice.
- [x] C8 — zero-config multiplayer SDK: local discovery, state sync, deterministic replay; two-process gate. Day 6. Merged `ed5896a`.
- [x] C8b — real two-process transport for the netcode (TCP on localhost in the gate, WebSocket for the browser) plus engine `timetravel` wiring; local discovery. Merged `2875139`.
- [x] C9 — visual studio editor: project open, build, run and frame preview; headless test. Day 6. Merged `01f3564`.
- [x] D3 — capstone: remove stray root artifacts only if hygiene demands (log the decision); full unified battery; additive `goldens_v24.sha256` with no existing pin change; `RELEASE_2027-01-01.md`; freeze check 0 drift; clean status. Jan 4. (blocked: all lanes) Merged `66693a9`.

## Day map

- Day 1 (Dec 29): A0, F5c, F6, F6b | B: reads docs, starts B1 | C: V2, then V1.
- Day 2 (Dec 30): V3 | B1, B2, B3.
- Day 3 (Dec 31): O1, O2, O3, F6c | B4, B5.
- Day 4 (Jan 1): D1a, D2a, A7, A8 | B6, B7 | C4, C5.
- Day 5 (Jan 2): C6, C7 | B8.
- Day 6 (Jan 3): C8, C9.
- Day 7 (Jan 4): D3 capstone, final battery, release note.

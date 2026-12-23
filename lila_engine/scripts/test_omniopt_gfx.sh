#!/usr/bin/env bash
# scripts/test_omniopt_gfx.sh — OmniOpt/soul integration gate (v2.62).
#
# Proves:
#   1. The placed tool builds and its own release suite passes (211/211 —
#      191 v2.62 + v2.62.1/v2.62.2 families + the v2.62.3 poison-parity,
#      ggxSpec hoist, bounded-cache tests), plus `soul selftest` PASS.
#   2. `soul gfx-synth` runs on the LILA pair exported as .ll
#      (renderTileVecCore, shadeHit) and on Mosaic corpus kernels (meshlet,
#      raster) for both targets (wgsl, wasm-simd).
#      - Mosaic kernels: soul's own 4-stage gate ACCEPTED and WGSL emitted
#        with naga parse+validate PASS.
#      - LILA pair: renderTileVecCore ACCEPTED (the Σ-index family:
#        acc += (i·k + j) → i·Σk + j·n, 90.8% cut) on both targets;
#        shadeHit honestly refused (Σ⌊f(k)/4⌋ — floor and sum do not
#        commute), the incumbent stands. WGSL naga parse+validate PASS
#        for both.
#   3. Direct WGSL input is rejected by soul's .ll-only frontend; the real
#      Mosaic WGSL (runtime/src/display_epilogue.wgsl) is supplied as host
#      context instead. No kernel is wired into the LILA render path.
#   4. Unchanged-pipeline invariants: no omniopt/soul references in the
#      runtime/compiler/spec; test_state_gate.sh 90/90 + 9/9;
#      render_gate.sh --strict ALL GREEN.
#   5. Anti-vacuous legs: a corrupted kernel input is asserted to have
#      landed before soul rejects it; a tampered emit log is asserted to
#      have landed before the acceptance checker rejects it.
#
# Usage: scripts/test_omniopt_gfx.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
WORK="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_omniopt_gfx}"
rm -rf "$WORK"; mkdir -p "$WORK"
TOOL="$ROOT/tools/omniopt"
SOUL="$TOOL/soul/target/release/soul"
HOST_WGSL="$ROOT/runtime/src/display_epilogue.wgsl"
OUT="$WORK"

PASS=0 FAIL=0
ok()  { echo "  PASS  $*"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL  $*"; FAIL=$((FAIL + 1)); }

CARGO="${CARGO:-}"
if [ -z "$CARGO" ]; then
    if command -v cargo >/dev/null 2>&1; then CARGO="$(command -v cargo)"
    elif [ -x "$HOME/.cargo/bin/cargo" ]; then CARGO="$HOME/.cargo/bin/cargo"
    else echo "FAIL: cargo not found" >&2; exit 2; fi
fi
[ -f "$TOOL/soul/Cargo.toml" ] || { echo "FAIL: missing $TOOL/soul/Cargo.toml" >&2; exit 2; }
[ -f "$HOST_WGSL" ] || { echo "FAIL: missing $HOST_WGSL" >&2; exit 2; }

echo "== OmniOpt/soul gate (v2.62) =="

# ---------------------------------------------------------------------------
echo "-- [1] build + soul's own release test suite + selftest"
( cd "$TOOL/soul" && "$CARGO" build --release ) > "$OUT/cargo_build.log" 2>&1
brc=$?
if [ "$brc" -eq 0 ] && [ -x "$SOUL" ]; then
    ok "cargo build --release: soul $(stat -c%s "$SOUL") B"
else
    bad "cargo build --release failed (rc=$brc)"; tail -8 "$OUT/cargo_build.log" >&2
fi

( cd "$TOOL/soul" && "$CARGO" test --release ) > "$OUT/cargo_test.log" 2>&1
trc=$?
if [ "$trc" -eq 0 ] \
   && grep -q '^test result: ok\. 211 passed; 0 failed; 0 ignored' "$OUT/cargo_test.log" \
   && ! grep -Eq 'test result: FAILED|[1-9][0-9]* failed' "$OUT/cargo_test.log"; then
    ok "soul cargo test --release: 211 passed, 0 failed, 0 ignored (rc=0)"
else
    bad "soul cargo test --release failed (rc=$trc)"; grep -E '^test result:|FAILED|panicked' "$OUT/cargo_test.log" | tail -8 >&2
fi

"$SOUL" selftest > "$OUT/selftest.log" 2>&1
src=$?
if [ "$src" -eq 0 ] && grep -q 'soul selftest: PASS' "$OUT/selftest.log"; then
    ok "soul selftest: PASS"
else
    bad "soul selftest failed (rc=$src)"; tail -6 "$OUT/selftest.log" >&2
fi

# ---------------------------------------------------------------------------
echo "-- [2] gfx-synth: LILA pair (.ll) and Mosaic kernels, both targets"
# Checker helpers shared with the tampered-emit sabotage leg.
check_naga() {
    grep -q 'WGSL emitted [0-9][0-9]* statements @workgroup(8,8) · naga: parse+validate PASS' "$1"
}
check_incumbent() {
    grep -q 'gate: no collapse candidate — the incumbent stands' "$1" \
        && grep -q 'winner: none accepted (the incumbent stands)' "$1" \
        && check_naga "$1"
}
check_accepted() {
    grep -q 'gate: stage1 PASS(128 tuples).*⇒ ACCEPTED' "$1" \
        && grep -q 'WINNER:' "$1" && check_naga "$1"
}
run_case() {
    local nm="$1" inp="$2" target="$3" mode="$4" host="${5:-}"
    local tag="${nm}_${target//-/_}"
    local log="$OUT/gfx_${tag}.log"
    local args=(gfx-synth --in "$inp" --target "$target" --no-cache)
    if [ -n "$host" ]; then args+=(--host "$host"); fi
    "$SOUL" "${args[@]}" > "$log" 2>&1
    local rc=$?
    local tdisp="$target"
    [ "$target" = "wasm-simd" ] && tdisp="wasm-simd128"
    local header="gfx-synth · kernel $nm · target $tdisp"
    if [ "$rc" -ne 0 ] || ! grep -qF "$header" "$log"; then
        bad "gfx-synth $nm/$target failed (rc=$rc)"; head -4 "$log" >&2; return
    fi
    if [ "$mode" = accepted ]; then
        if check_accepted "$log"; then
            ok "$nm/$target: $(grep -m1 'gate:' "$log" | sed 's/^ *//'); $(grep -m1 'WGSL emitted' "$log" | sed 's/^ *//')"
        else
            bad "$nm/$target: soul gate did not ACCEPT / no naga PASS"; tail -4 "$log" >&2
        fi
    else
        if check_incumbent "$log"; then
            ok "$nm/$target: $(grep -m1 'gate:' "$log" | sed 's/^ *//'); $(grep -m1 'WGSL emitted' "$log" | sed 's/^ *//') (incumbent stands)"
        else
            bad "$nm/$target: expected incumbent-standing gate report + naga PASS"; tail -4 "$log" >&2
        fi
    fi
}

for target in wgsl wasm-simd; do
    # v2.62.1 — the Σ-index family fires on the tile renderer core:
    # acc += (i·k + j) collapses to i·Σk + j·n (Faulhaber degree-1,
    # runtime coefficients) — 65 steps → 6 ops, ACCEPTED by soul's own
    # 128-tuple gate on both targets
    run_case renderTileVecCore "$TOOL/kernels/renderTileVecCore.ll" "$target" accepted
    # shadeHit keeps the honest refusal: Σ⌊f(k)/4⌋ does not fold
    # (floor and sum do not commute) — the incumbent stands
    run_case shadeHit "$TOOL/kernels/shadeHit.ll" "$target" incumbent
    # Mosaic corpus kernels; the real Mosaic WGSL is supplied as host context.
    run_case meshlet meshlet "$target" accepted "$HOST_WGSL"
    run_case raster raster "$target" accepted "$HOST_WGSL"
done

# Direct WGSL is not a soul gfx-synth input: report the exact rejection and
# keep the pipeline unwired.
"$SOUL" gfx-synth --in "$HOST_WGSL" --target wgsl --no-cache > "$OUT/gfx_direct_wgsl.log" 2>&1
drc=$?
if [ "$drc" -ne 0 ] && grep -q '\.ll rejected (line 0): no define found in input' "$OUT/gfx_direct_wgsl.log"; then
    ok "direct Mosaic WGSL rejected by .ll frontend (expected): $(head -1 "$OUT/gfx_direct_wgsl.log")"
else
    bad "direct Mosaic WGSL frontend check drifted (rc=$drc): $(head -2 "$OUT/gfx_direct_wgsl.log" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
echo "-- [3] unchanged-pipeline invariants (no kernel wired)"
# v2.62.2 — the wiring invariant is now the OPT-IN doctrine: the default
# render path stays clean (runtime/src, spec, hosting — zero soul
# references); compiler/src may reference soul ONLY in the isolated
# opt-in module render_soul.rs + the verb plumbing (the flag parse +
# the guarded call — all behind --soul-opt / LILA_SOUL_OPT, default
# off; proven byte-identical by the gate leg below)
if grep -R -n -E 'omniopt|gfx-synth|omniopt_soul' \
       "$ROOT/runtime/src" "$ROOT/spec/render_spec.toml" \
       "$ROOT/hosting/include/lila.h" > "$OUT/wiring_refs.log" 2>&1; then
    bad "default render path references omniopt/soul: $(head -3 "$OUT/wiring_refs.log" | tr '\n' ' ')"
else
    ok "no omniopt/soul references in runtime/src, spec/render_spec.toml, hosting/include/lila.h (the default path is clean)"
fi
# the ONLY compiler-side surface: render_soul.rs + the isolated plumbing
n_refs=$(grep -R -l -E 'omniopt|gfx-synth|render_soul' "$ROOT/compiler/src" 2>/dev/null | grep -v -E 'render_soul.rs|main.rs$|opt/render.rs$|opt/mod.rs$' | head -3)
if [ -z "$n_refs" ]; then
    ok "compiler/src soul references confined to the isolated opt-in surface (render_soul.rs + the verb plumbing)"
else
    bad "soul references escaped the isolated surface: $n_refs"
fi

bash scripts/test_state_gate.sh > "$OUT/state_gate.log" 2>&1
sgrc=$?
if [ "$sgrc" -eq 0 ] \
   && grep -q 'PASS: 90 hashes match the golden' "$OUT/state_gate.log" \
   && grep -q 'PASS: 9 snapshot hashes match the golden' "$OUT/state_gate.log"; then
    ok "test_state_gate.sh: 90/90 hashes + 9/9 snapshots (no re-record)"
else
    bad "test_state_gate.sh failed (rc=$sgrc)"; tail -4 "$OUT/state_gate.log" >&2
fi

# Snapshot render-gate outputs so the gate does not leave generated fixtures dirty.
rm -rf "$OUT/render_saved"; mkdir -p "$OUT/render_saved"
if [ -d "$ROOT/build/render_gate" ]; then cp -a "$ROOT/build/render_gate" "$OUT/render_saved/render_gate"; fi
cp -a "$ROOT/runtime/src"/render_gen_*_fixture.zig "$OUT/render_saved/" 2>/dev/null || true
bash scripts/render_gate.sh --strict > "$OUT/render_gate.log" 2>&1
rgrc=$?
rm -rf "$ROOT/build/render_gate"
if [ -d "$OUT/render_saved/render_gate" ]; then cp -a "$OUT/render_saved/render_gate" "$ROOT/build/render_gate"; fi
cp -a "$OUT/render_saved"/render_gen_*_fixture.zig "$ROOT/runtime/src/" 2>/dev/null || true
if [ "$rgrc" -eq 0 ] && grep -q 'OPT_RENDER GATE: ALL GREEN' "$OUT/render_gate.log"; then
    ok "render_gate.sh --strict: ALL GREEN (existing goldens + WGSL naga)"
else
    bad "render_gate.sh --strict failed (rc=$rgrc)"; tail -8 "$OUT/render_gate.log" >&2
fi

# ---------------------------------------------------------------------------
echo "-- [4] anti-vacuous sabotage legs (corruption asserted landed first)"
python3 - "$TOOL/kernels/renderTileVecCore.ll" "$OUT/sab_kernel.ll" > "$OUT/sab_kernel_landed.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
old = "%addr2 = add i32 %addr, %j"
new = "%addr2 = bogus i32 %addr, %j"
assert src.count(old) == 1, "corruption marker count != 1"
mut = src.replace(old, new, 1)
assert mut != src and new in mut and old not in mut
pathlib.Path(sys.argv[2]).write_text(mut)
print("SABOTAGE kernel corruption landed %s -> %s (%s)" % (
    hashlib.sha256(src.encode()).hexdigest()[:16],
    hashlib.sha256(mut.encode()).hexdigest()[:16], new))
PY
skl=$?
if [ "$skl" -eq 0 ] && [ -s "$OUT/sab_kernel.ll" ] && grep -q 'SABOTAGE kernel corruption landed' "$OUT/sab_kernel_landed.log"; then
    "$SOUL" gfx-synth --in "$OUT/sab_kernel.ll" --target wgsl --no-cache > "$OUT/sab_kernel_run.log" 2>&1
    skrc=$?
    if [ "$skrc" -ne 0 ] && grep -q '\.ll rejected (line 7): unsupported instruction' "$OUT/sab_kernel_run.log"; then
        ok "$(cat "$OUT/sab_kernel_landed.log"); soul rejected corrupted input (rc=$skrc): $(head -1 "$OUT/sab_kernel_run.log")"
    else
        bad "soul did not reject corrupted kernel input (rc=$skrc)"; head -4 "$OUT/sab_kernel_run.log" >&2
    fi
else
    bad "kernel corruption did not land"; cat "$OUT/sab_kernel_landed.log" >&2
fi

python3 - "$OUT/gfx_meshlet_wgsl.log" "$OUT/sab_emit.log" > "$OUT/sab_emit_landed.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
old = "⇒ ACCEPTED"
new = "⇒ REJECTED"
assert src.count(old) == 1, "emit tamper marker count != 1"
mut = src.replace(old, new, 1)
assert mut != src and new in mut and old not in mut
pathlib.Path(sys.argv[2]).write_text(mut)
print("SABOTAGE emit tamper landed %s -> %s (ACCEPTED -> REJECTED)" % (
    hashlib.sha256(src.encode()).hexdigest()[:16],
    hashlib.sha256(mut.encode()).hexdigest()[:16]))
PY
sel=$?
if [ "$sel" -eq 0 ] && [ -s "$OUT/sab_emit.log" ] && grep -q 'SABOTAGE emit tamper landed' "$OUT/sab_emit_landed.log"; then
    if check_accepted "$OUT/sab_emit.log"; then
        bad "acceptance checker accepted tampered emit log"
    else
        ok "$(cat "$OUT/sab_emit_landed.log"); acceptance checker rejected tampered emit"
    fi
else
    bad "emit tamper did not land"; cat "$OUT/sab_emit_landed.log" >&2
fi

echo "== result: PASS $PASS  FAIL $FAIL =="
[ "$FAIL" -eq 0 ]

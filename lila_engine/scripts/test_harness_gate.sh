#!/usr/bin/env bash
# scripts/test_harness_gate.sh — slice C gate: test & asset harness.
#
# Proves:
#   1. scripts/preflight_harness.sh passes on the working tree (36 suites,
#      render gate files, run_diff fixture sources, multirig.bin sha256,
#      golden manifest zero drift, no orphan suites).
#   2. A clean git archive export contains every required harness file
#      (no .gitignore/.gitattributes/export-ignore exclusion); the preflight
#      passes against the exported tree.
#   3. the forge asset gate (scripts/test_forge_fixture.sh) passes against
#      the shipped multirig.bin.
#   4. Sabotage legs: deleting test_render_gen.zig, deleting multirig.bin or
#      corrupting its bytes in a temp export prints "SABOTAGE ... landed"
#      first, then makes preflight fail with the missing/corrupt file named.
#   5. Missing-file hook: build_engine.sh, render_gate.sh and run_diff.sh
#      call preflight before doing work (grep assertion, no silent skip).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT/.." && pwd)"
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_harness_gate}"
mkdir -p "$OUT"
fail=0
ok()  { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

[ -f "$ROOT/scripts/preflight_harness.sh" ] || { echo "FAIL: missing scripts/preflight_harness.sh"; exit 2; }

echo "== 1. harness preflight on the working tree"
if bash "$ROOT/scripts/preflight_harness.sh" > "$OUT/preflight.log" 2>&1; then
    ok "$(tail -1 "$OUT/preflight.log")"
else
    bad "preflight failed"; tail -20 "$OUT/preflight.log"
fi

echo "== 2. clean git archive export contains the harness"
exp="$OUT/export"
rm -rf "$exp"; mkdir -p "$exp"
if git -C "$REPO_ROOT" archive HEAD lila_engine | tar -x -C "$exp" 2>"$OUT/archive.err"; then
    e="$exp/lila_engine"
    ntest="$(ls "$e/runtime/src"/test_*.zig 2>/dev/null | wc -l)"
    if [ "$ntest" = "36" ]; then
        ok "git archive contains 36 runtime/src/test_*.zig suites"
    else
        bad "git archive contains $ntest test suites, expected 36"
    fi
    for f in runtime/src/test_render_gen.zig demo/forge_multirig/multirig.bin \
             runtime/src/test_v23_fixture.lila demo/test_f32_fixture.lila \
             demo/test_states_fixture.lila demo/test_v20_fixture.lila \
             goldens_v23.14.sha256; do
        if [ -f "$e/$f" ]; then ok "archive has $f"; else bad "archive missing $f"; fi
    done
    if HARNESS_ROOT="$e" bash "$ROOT/scripts/preflight_harness.sh" > "$OUT/preflight_archive.log" 2>&1; then
        ok "preflight passes on the clean archive export"
    else
        bad "preflight failed on clean archive export"; tail -20 "$OUT/preflight_archive.log"
    fi
else
    bad "git archive export failed"; cat "$OUT/archive.err"
fi

echo "== 3. forge asset gate (multirig.bin)"
if bash "$ROOT/scripts/test_forge_fixture.sh" > "$OUT/forge.log" 2>&1; then
    ok "$(grep -m1 '^PASS' "$OUT/forge.log" || echo 'forge fixture gate passed')"
else
    bad "test_forge_fixture.sh failed"; tail -20 "$OUT/forge.log"
fi

echo "== 4. sabotage legs on a clean temp export"
leg() {
    name="$1"; file="$2"; how="$3"
    d="$OUT/sab_$name"
    rm -rf "$d"; mkdir -p "$d"
    cp -a "$exp/lila_engine" "$d/lila_engine"
    target="$d/lila_engine/$file"
    case "$how" in
        delete) rm -f "$target" ;;
        corrupt) printf 'X' >> "$target" ;;
    esac
    echo "  SABOTAGE $name landed"
    if HARNESS_ROOT="$d/lila_engine" bash "$ROOT/scripts/preflight_harness.sh" > "$d/preflight.log" 2>&1; then
        bad "$name: preflight still passed (vacuous harness check)"
    else
        if grep -q "$file" "$d/preflight.log"; then
            ok "$name: preflight failed and named $file"
        else
            bad "$name: preflight failed but did not name $file"
        fi
    fi
}
leg missing-test_render_gen runtime/src/test_render_gen.zig delete
leg missing-multirig-bin demo/forge_multirig/multirig.bin delete
leg corrupt-multirig-bin demo/forge_multirig/multirig.bin corrupt

echo "== 5. gates invoke preflight (hard rule: no silent missing-file skip)"
for g in scripts/build_engine.sh scripts/render_gate.sh scripts/run_diff.sh; do
    if grep -q 'preflight_harness.sh' "$ROOT/$g"; then
        ok "$g calls preflight_harness.sh"
    else
        bad "$g does not call preflight_harness.sh"
    fi
done

echo
if [ "$fail" -ne 0 ]; then
    echo "FAIL: harness gate"; exit 1
fi
echo "PASS: harness gate — preflight, clean archive export, forge asset, sabotage legs, gate hooks all green"

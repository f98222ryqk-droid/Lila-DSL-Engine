#!/usr/bin/env bash
# scripts/test_runner_fresh.sh — the TRACKED runtime/runner must match its code.
#
# `runtime/runner` is tracked in git (8 MB). When it is committed without being
# rebuilt it carries old behaviour: on a clean tree the HUD legs of
# `test_turbo_rush_mosaic.sh` failed with "no HUDG line at frame 150" and "the
# --corrupt-glyph lever did not land" while a runner built from the same
# sources passed. That is the trap this gate closes.
#
# It extracts the runner AS COMMITTED (`git show HEAD:lila_engine/runtime/runner`,
# so the working-tree copy cannot mask the problem), runs it on the HUD gate's
# own cart, and demands the two lines only a runner with the glyph arm prints:
#
#   HUDG f=150 rows=14 glyphs=14 spdK=<n> corrupt=false
#   HUDG f=150 rows=<n> glyphs=<n> spdK=<n> corrupt=true      (--corrupt-glyph)
#
# TEETH: the same checks run against the pre-refresh committed blob
# (`584f79b^`, the runner before the v97 refresh) and MUST fail there. The two
# blobs are asserted to differ first, so the teeth leg cannot pass vacuously.
#
# What it CANNOT catch:
#   - drift that leaves the glyph arm intact (the committed runner would still
#     print both lines, e.g. a later fix to the analytic plane missing from the
#     binary). Only a byte-for-byte rebuild compare would see that, and this
#     gate deliberately does not rebuild;
#   - the other tracked binaries: `web/lila.wasm` and `runtime/wasm.wasm`.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_runner_fresh.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
OUT="${LILA_GATE_TMP:-$ROOT/build/runner_fresh}"
CART="$ROOT/turbo_rush/turbo_rush_sim.libyte"
OLD_COMMIT="584f79b^" # the runner blob before the v97 refresh
mkdir -p "$OUT" || exit 2

fail=0
checks=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { checks=$((checks + 1)); echo "  ok   $*"; }

[ -f "$CART" ] || { echo "error: no cart at $CART" >&2; exit 2; }
command -v git >/dev/null 2>&1 || { echo "error: no git" >&2; exit 2; }

sha() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# The HUD lines this gate demands. Both are printed by turbo_boot's render path
# at frames 0, half and last (--frames 300 -> 0, 150, 299).
hud_lines() { # runner -> 0 when BOTH lines are present
    local run="$1" tag="$2"
    ( cd "$OUT" && "$run" "$CART" --boot mosaic --seed 7 --frames 300 --dbg-rows --ppm-dir "$OUT/ppm_$tag" ) > "$OUT/$tag.log" 2>&1
    local rc=$?
    [ "$rc" -eq 0 ] || { echo "run exited $rc"; return 1; }
    grep -qE '^HUDG f=150 rows=14 glyphs=14 spdK=[0-9]+ corrupt=false' "$OUT/$tag.log" || { echo "no clean HUDG line at frame 150"; return 1; }
    ( cd "$OUT" && "$run" "$CART" --boot mosaic --seed 7 --frames 300 --dbg-rows --corrupt-glyph --ppm-dir "$OUT/ppmc_$tag" ) > "$OUT/${tag}_corrupt.log" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || { echo "corrupt run exited $rc"; return 1; }
    grep -qE '^HUDG f=150 rows=[1-9][0-9]* glyphs=[1-9][0-9]* spdK=[0-9]+ corrupt=true' "$OUT/${tag}_corrupt.log" || { echo "no corrupt=true HUDG line at frame 150"; return 1; }
    return 0
}

echo "== 0. sabotage: the pre-refresh blob must differ from HEAD's"
git show "HEAD:lila_engine/runtime/runner" > "$OUT/committed_runner" || { echo "FAIL: cannot read the committed runner"; exit 1; }
chmod +x "$OUT/committed_runner"
git show "$OLD_COMMIT:lila_engine/runtime/runner" > "$OUT/old_runner" 2>/dev/null || { echo "FAIL: cannot read the $OLD_COMMIT runner"; exit 1; }
chmod +x "$OUT/old_runner"
new_sha="$(sha "$OUT/committed_runner")"
old_sha="$(sha "$OUT/old_runner")"
if [ "$new_sha" = "$old_sha" ]; then
    bad "the pre-refresh blob equals HEAD's ($new_sha) — the teeth leg would be vacuous"
else
    ok "committed runner $new_sha, pre-refresh $old_sha (different bytes)"
fi
wt_sha="$(sha "$ROOT/runtime/runner")"
[ "$wt_sha" = "$new_sha" ] && ok "the working tree matches the committed runner" \
    || echo "  note working-tree runner $wt_sha differs from the committed $new_sha (the committed bytes are what this gate tests)"

echo "== 1. teeth: the pre-refresh runner must FAIL the HUD lines"
if reason="$(hud_lines "$OUT/old_runner" old)"; then
    bad "the pre-refresh runner printed both HUD lines — the check has no teeth"
else
    ok "pre-refresh runner refused by name: $reason"
fi

echo "== 2. the committed runner prints both HUD lines"
if reason="$(hud_lines "$OUT/committed_runner" cur)"; then
    ok "clean:  $(grep -E '^HUDG f=150 ' "$OUT/cur.log" | head -1)"
    ok "corrupt: $(grep -E '^HUDG f=150 ' "$OUT/cur_corrupt.log" | head -1)"
else
    bad "the COMMITTED runner is older than the sources — $reason (rebuild: bash scripts/build_engine.sh mem_mb=2, then commit runtime/runner)"
fi

echo
if [ "$fail" -ne 0 ]; then
    echo "runner freshness gate: FAIL"; exit 1
fi
echo "runner freshness gate: ALL GREEN ($checks checks)"; exit 0

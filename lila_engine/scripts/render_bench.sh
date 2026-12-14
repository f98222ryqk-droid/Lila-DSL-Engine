#!/usr/bin/env bash
# scripts/render_bench.sh — R1: the Mosaic plane's per-stage cost, measured.
#
# WHAT IT MEASURES. `runner --bench-render` composes EVERY frame (not the three
# a picture run draws) and times these stages with eng.nowNs() — one
# clock_gettime(MONOTONIC) pair each, the same clock `--timings` uses:
#
#   rows        buildRows(): the instance/analytic pass
#   rows_mesh     of which: the triangle row packing (writeTriRows/writeDiscRows)
#   rows_hud    buildHudRows(): the HUD's glyph rows
#   shadow      buildShadowMap + buildKernelShadow (only with --shadows)
#   kernel      one lane group's row loop: gen.mqKernel8 a row + the winner pick
#   shade       one lane group's lane pass: bloom + shadeHit + fog + tone map +
#               transfer (they interleave per lane; the tool does not invent a
#               split — see the BENCH line's ns/call and the note below)
#   total       one pair around renderFrame
#
# The spread is the SPREAD OVER RUNS (RUNS, default 3): min / median / max of
# each stage's ms/frame. Each number includes its own clock pair; the measured
# cost of one pair is printed (`clock_pair_ns`) so it can be subtracted.
#
# NOT measured: the PPM file write, the simulator frame, the WASM tier. The
# bench writes no PPM and no hashed byte; it checks that at the end.
#
#   RUNS=5 FRAMES=300 scripts/render_bench.sh
#   LILA_GATE_TMP=/path/you/own scripts/render_bench.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
RUNNER="$ROOT/runtime/runner"
CART="$ROOT/turbo_rush/turbo_rush_sim.libyte"
OUT="${LILA_GATE_TMP:-$ROOT/build/render_bench}"
RUNS="${RUNS:-3}"
FRAMES="${FRAMES:-300}"
BASE7="0x10C40DB5022A35A5"
STAGES="rows rows_mesh rows_hud shadow kernel shade total"

fail=0
bad() { echo "FAIL: $*" >&2; fail=1; }

[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER — build the runtime first" >&2; exit 2; }
[ -f "$CART" ] || { echo "error: no cart at $CART" >&2; exit 2; }
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2

bench() { # tag, frames, extra args...
    local tag="$1" frames="$2"
    shift 2
    ( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --seed 7 --frames "$frames" \
        --bench-render --state-hash "$@" ) > "$OUT/$tag.log" 2>&1
    return $?
}

pick() { # log, stage, field
    awk -v s="$2" -v f="$3" \
        '$1=="BENCH" && $2==("stage=" s) { for (i=1;i<=NF;i++) { split($i,kv,"="); if (kv[1]==f) print kv[2] } }' \
        "$1" | head -1
}

pick_meta() { # log, field  (the BENCH kernel_calls=... line)
    awk -v f="$2" \
        '/^BENCH kernel_calls=/ { for (i=2;i<=NF;i++) { split($i,kv,"="); if (kv[1]==f) print kv[2] } }' \
        "$1" | head -1
}

hash_of() { grep -oE 'state hash: 0x[0-9a-fA-F]+' "$1" | head -1 | cut -d' ' -f3; }

median() {
    sort -n | awk '{ a[NR]=$1 } END {
        if (NR == 0) { print "n/a"; exit }
        if (NR % 2) print a[(NR+1)/2];
        else print (a[NR/2] + a[NR/2+1]) / 2
    }'
}

table() { # label, log...
    local label="$1"
    shift
    echo "   stage      min(ms)   median    max(ms)  calls/f   ns/call   [$label, $RUNS runs]"
    local st vals mn md mx cf nc
    for st in $STAGES; do
        vals=""
        for lg in "$@"; do
            vals="$vals $(pick "$lg" "$st" ms_per_frame)"
        done
        mn="$(echo $vals | tr ' ' '\n' | grep -v '^$' | sort -n | head -1)"
        md="$(echo $vals | tr ' ' '\n' | grep -v '^$' | median)"
        mx="$(echo $vals | tr ' ' '\n' | grep -v '^$' | sort -n | tail -1)"
        cf="$(pick "$1" "$st" calls)"
        nc="$(pick "$1" "$st" ns_per_call)"
        printf '   %-9s %9s %9s %9s %8s %9s\n' "$st" "${mn:-n/a}" "${md:-n/a}" "${mx:-n/a}" "${cf:-n/a}" "${nc:-n/a}"
    done
    echo "   kernel calls/frame=$(pick_meta "$1" kernel_calls) lane groups/frame=$(pick_meta "$1" lane_groups) clock pair=$(pick_meta "$1" clock_pair_ns) ns"
}

# ---- 0. ANTI-VACUOUS: the numbers need the flag --------------------------
echo "== 0. the flag is the source: a run without --bench-render prints no BENCH line"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --seed 7 --frames 8 --state-hash ) > "$OUT/noflag.log" 2>&1
if grep -q '^BENCH stage=' "$OUT/noflag.log"; then
    bad "a run WITHOUT --bench-render printed a BENCH table — the numbers do not come from the flag"
else
    echo "   CORRUPT no flag -> 0 BENCH lines (as required)"
fi

# ---- 1. shadow OFF (the accepted picture, the default) -------------------
echo "== 1. shadow off: $RUNS runs x $FRAMES frames, seed 7"
logs=()
for r in $(seq 1 "$RUNS"); do
    bench "off_$r" "$FRAMES"
    rc=$?
    [ "$rc" -eq 0 ] || bad "bench run off_$r exited $rc (see $OUT/off_$r.log)"
    logs+=("$OUT/off_$r.log")
done
table "shadow off" "${logs[@]}"

h1="$(hash_of "${logs[0]}")"
if [ -z "$h1" ]; then
    bad "the bench printed no state hash"
elif [ "$h1" != "$BASE7" ]; then
    bad "the state hash moved under --bench-render: $h1 (baseline $BASE7)"
else
    echo "   state hash $h1 (unmoved with every frame composed)"
fi

for st in rows kernel shade total; do
    v="$(pick "${logs[0]}" "$st" ms_per_frame)"
    if ! awk -v v="${v:-0}" 'BEGIN { exit !(v > 0) }'; then
        bad "stage $st measured ${v:-nothing} ms/frame — a zero stage means the clock is not in it"
    fi
done

# ---- 2. shadow ON: the shadow stage appears ------------------------------
echo "== 2. shadow on: the shadow stage must be 0.0000 off and real on"
slogs=()
for r in $(seq 1 "$RUNS"); do
    bench "on_$r" "$FRAMES" --shadows
    rc=$?
    [ "$rc" -eq 0 ] || bad "bench run on_$r exited $rc (see $OUT/on_$r.log)"
    slogs+=("$OUT/on_$r.log")
done
table "shadow on" "${slogs[@]}"

sh_off="$(pick "${logs[0]}" shadow ms_per_frame)"
sh_on="$(pick "${slogs[0]}" shadow ms_per_frame)"
if ! awk -v a="${sh_off:-1}" 'BEGIN { exit !(a == 0) }'; then
    bad "the shadow stage read $sh_off ms/frame with the flag OFF — something else is being timed"
elif ! awk -v b="${sh_on:-0}" 'BEGIN { exit !(b > 0.1) }'; then
    bad "the shadow stage read $sh_on ms/frame with the flag ON — the instrument is blind to it"
else
    echo "   CORRUPT/SENSITIVE shadow off=$sh_off on=$sh_on ms/frame (a stage that really appears)"
fi
h2="$(hash_of "${slogs[0]}")"
[ "$h2" = "$BASE7" ] || bad "the state hash moved with --shadows under the bench: ${h2:-none} (baseline $BASE7)"

# ---- 3. the total scales with the frame count ---------------------------
echo "== 3. the total scales with the frames (a constant would not)"
bench "half" $(( FRAMES / 2 ))
half_ms="$(pick "$OUT/half.log" total total_ms)"
full_ms="$(pick "${logs[0]}" total total_ms)"
if ! awk -v a="${full_ms:-0}" -v b="${half_ms:-0}" 'BEGIN { if (b <= 0) exit 1; r = a / b; exit !(r > 1.6 && r < 2.6) }'; then
    bad "total_ms did not scale with the frame count (full=${full_ms:-none} half=${half_ms:-none}, expected a ratio near 2)"
else
    awk -v a="${full_ms:-0}" -v b="${half_ms:-0}" 'BEGIN { printf "   scaled: %d frames %.2f ms vs %d frames %.2f ms (ratio %.2f, expected near 2)\n", 300, a, 150, b, a / b }'
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "RENDER BENCH PASS — logs in $OUT"
else
    echo "RENDER BENCH FAIL — logs in $OUT" >&2
fi
exit "$fail"

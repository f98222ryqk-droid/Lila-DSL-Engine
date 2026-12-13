#!/usr/bin/env bash
# scripts/test_turbo_rush_mosaic.sh — Slice 6 gate: turbo_rush boots through Mosaic.
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: a request for the old path must exit non-zero with
#      the named error E_LEGACY_PATH_REMOVED, and a different seed must give
#      a different state hash. A clean exit / equal hash there means the gate
#      would be vacuous, and it stops.
#   1. the 300-frame boot, run twice with the same seed: both runs exit 0 and
#      print the SAME state hash (determinism by construction, measured twice)
#   2. the boot log names the Mosaic analytic path and never the old one
#   3. three pictures were written, P6 512x384, and at least two differ
#   4. the per-frame timings at the start, the middle and the end, and the
#      total for 300 frames
#
#   LILA_GATE_TMP=/path/you/own scripts/test_turbo_rush_mosaic.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
RUNNER="$ROOT/runtime/runner"
CART="$ROOT/turbo_rush/turbo_rush_sim.libyte"
OUT="${LILA_GATE_TMP:-$ROOT/build/turbo_rush_mosaic}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2

fail=0
bad() { echo "FAIL: $*"; fail=1; }
need() { # what, file, regex
    if grep -qE "$3" "$2" 2>/dev/null; then return 0; fi
    bad "$1"
    return 1
}

[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER — build the runtime first" >&2; exit 2; }
[ -f "$CART" ] || { echo "error: no cart at $CART" >&2; exit 2; }

run_boot() { # seed, frames, ppm-dir, log
    ( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames "$2" --seed "$1" \
        --state-hash --timings --ppm-dir "$3" ) > "$4" 2>&1
}

hash_of() { grep -oE 'state hash: 0x[0-9a-fA-F]+' "$1" | head -1 | cut -d' ' -f3; }

# ---- 0. corruption first ----------------------------------------------
echo "== 0. corruption: the old path and a wrong seed must be caught"

( cd "$ROOT" && "$RUNNER" "$CART" --boot legacy --frames 30 --noauto ) > "$OUT/legacy.log" 2>&1
legacy_rc=$?
if [ "$legacy_rc" -eq 0 ]; then
    bad "the old path was NOT refused — --boot legacy rendered anyway"
elif ! grep -q "E_LEGACY_PATH_REMOVED" "$OUT/legacy.log"; then
    bad "the old path failed, but without the named error E_LEGACY_PATH_REMOVED"
else
    echo "   CORRUPT legacy rc=$legacy_rc ($(grep -oE 'E_LEGACY_PATH_REMOVED[^[:cntrl:]]*' "$OUT/legacy.log" | head -1))"
fi

run_boot 7 60 "$OUT/seed7" "$OUT/seed7.log"
h7="$(hash_of "$OUT/seed7.log")"
run_boot 8 60 "$OUT/seed8" "$OUT/seed8.log"
h8="$(hash_of "$OUT/seed8.log")"
if [ -z "$h7" ] || [ -z "$h8" ]; then
    bad "the seed probe printed no state hash (h7='$h7' h8='$h8')"
elif [ "$h7" = "$h8" ]; then
    bad "seed 7 and seed 8 give the SAME hash — the seed is ignored"
else
    echo "   CORRUPT seed h7=$h7 h8=$h8 (different)"
fi

# ---- 1. the clean 300-frame boot, twice -------------------------------
echo "== 1. 300 frames through Mosaic, twice with the same seed"
run_boot 7 300 "$OUT/a" "$OUT/a.log"
rc_a=$?
run_boot 7 300 "$OUT/b" "$OUT/b.log"
rc_b=$?
[ "$rc_a" -eq 0 ] || { bad "the first 300-frame boot failed (see $OUT/a.log)"; tail -4 "$OUT/a.log" | sed 's/^/   /'; }
[ "$rc_b" -eq 0 ] || { bad "the second 300-frame boot failed (see $OUT/b.log)"; tail -4 "$OUT/b.log" | sed 's/^/   /'; }
ha="$(hash_of "$OUT/a.log")"
hb="$(hash_of "$OUT/b.log")"
if [ -z "$ha" ] || [ -z "$hb" ]; then
    bad "a clean boot printed no state hash (a='$ha' b='$hb')"
else
    echo "   state hash run1=$ha run2=$hb"
    [ "$ha" = "$hb" ] || bad "the same cart and seed gave DIFFERENT state hashes"
fi

timings="$(grep -oE 'turbo timing f=[0-9]+ ms=[0-9.]+' "$OUT/a.log")"
[ -n "$timings" ] || bad "no per-frame timing lines"
echo "$timings" | sed 's/^/   /'
nt="$(echo "$timings" | grep -c 'turbo timing')"
[ "$nt" -ge 3 ] || bad "fewer than three per-frame timing lines (start, middle, end)"
total="$(grep -oE 'turbo total frames=[0-9]+ ms=[0-9.]+ ms_per_frame=[0-9.]+' "$OUT/a.log" | head -1)"
[ -n "$total" ] && echo "   $total" || bad "no total timing line"
echo "$total" | grep -q "frames=300" || bad "the run did not complete 300 frames"

# ---- 2. the boot log names Mosaic, never the old path -----------------
echo "== 2. the boot log"
boot="$(grep -oE 'boot: Mosaic analytic path[^[:cntrl:]]*' "$OUT/a.log" | head -1)"
if [ -z "$boot" ]; then
    bad "the boot log does not name the Mosaic analytic path"
else
    echo "   BOOT $boot"
fi
old_hits="$(grep -inE 'canvas|sprite overlay|pass.?through pipeline' "$OUT/a.log" | head -3)"
[ -z "$old_hits" ] || { bad "the boot log names the old renderer"; echo "$old_hits" | sed 's/^/   /'; }
# 'pass-through' may appear ONLY in the Mosaic boot line itself
pt_total="$(grep -ci 'pass-through' "$OUT/a.log" || true)"
pt_boot="$(grep -ci 'pass-through' "$OUT/b.log" || true)"
pt_in_line="$(grep -i 'boot: Mosaic analytic path' "$OUT/a.log" | grep -ci 'pass-through' || true)"
if [ "$pt_total" -ne "$pt_in_line" ]; then
    bad "'pass-through' appears outside the Mosaic boot line ($pt_total total, $pt_in_line in the line)"
else
    echo "   pass-through mentions: $pt_total (all in the Mosaic boot line)"
fi

# ---- 3. the three pictures -------------------------------------------
echo "== 3. the pictures"
nppm="$(ls -1 "$OUT/a"/turbo_f*.ppm 2>/dev/null | wc -l)"
[ "$nppm" -ge 3 ] || bad "fewer than three PPM files (found $nppm)"
first="$(ls -1 "$OUT/a"/turbo_f*.ppm 2>/dev/null | head -1)"
if [ -n "$first" ]; then
    hdr="$(head -c 20 "$first" | tr '\n' ' ')"
    echo "$hdr" | grep -q "^P6 " || bad "the pictures are not P6 PPM"
    echo "$hdr" | grep -q "512 384" || bad "the pictures are not 512x384 ($hdr)"
    nbytes="$(stat -c %s "$first" 2>/dev/null || echo 0)"
    echo "   PICTURES n=$nppm first_bytes=$nbytes differ=0"
fi
if [ "$nppm" -ge 2 ]; then
    differs=0
    set -- "$OUT"/a/turbo_f*.ppm
    firstf="$1"
    shift
    for f in "$@"; do
        if ! cmp -s "$firstf" "$f"; then differs=1; fi
    done
    [ "$differs" -eq 1 ] || bad "every picture is identical — the run draws nothing that changes"
    [ -n "$first" ] && echo "   PICTURES n=$nppm differ=$differs"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: turbo_rush boots through Mosaic (corruption caught, 300 frames, hashes, pictures, timings)"
else
    echo "FAIL: turbo_rush Mosaic boot gate"
fi
exit "$fail"

#!/usr/bin/env bash
# scripts/test_phys3d.sh — A1/A2 gate: the 3D collision world.
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: the sabotage probe's three wrong queries must each
#      land (change the result) and be caught; a clean exit there means the
#      gate would be vacuous. The gate's own checker must also reject a log
#      carrying a wrong query result.
#   1. the Zig suite (runtime/src/test_phys3d.zig): named hard cases,
#      overflow (4097 refused, not added), determinism, collider AABBs, and
#      2,500 seeded random queries against the separate f64 reference.
#   2. the built probe: fixed world counts, query lines and checksum.
#   3. the runner flag: `runtime/runner --phys-probe` prints the same output.
#   4. the cart leg (A2): demo/phys3d.lila runs on the interpreter and the
#      AOT C tier; exact hit ids/distances/normals/AABBs are decoded from the
#      SRAM dumps and both tiers' SRAM + drawq outputs are byte-identical.
#      The ray-miss sentinel is checked; the same cart on --phys-cap 3 must
#      refuse the 4th add (status=1, overlap count=3). Teeth: the runner's
#      --corrupt-phys-normal and --corrupt-phys-order probes must each report
#      landed FIRST and then make this gate's checker fail.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_phys3d.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_phys3d}"
mkdir -p "$OUT" || exit 2
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"

fail=0
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }

# ---- 0. corruption first ----------------------------------------------
echo "== 0. corruption: every wrong query must land and be caught"
( cd runtime && "$ZIG" run src/probe_phys3d_bad.zig ) > "$OUT/corrupt.log" 2>&1
rc=$?
if [ "$rc" -eq 3 ]; then
    echo "   sabotage probe exit 3 (all corruptions caught)"
else
    bad "sabotage probe exit $rc (expected 3; 0 means a wrong query slipped through)"
fi
grep -oE 'CORRUPT phys [^[:cntrl:]]*' "$OUT/corrupt.log" | sed 's/^/   /'

for leg in rotated_box tie maxdist; do
    line="$(grep -oE "CORRUPT phys $leg [^[:cntrl:]]*" "$OUT/corrupt.log" | head -1)"
    [ -n "$line" ] || { bad "corruption ($leg) printed nothing"; continue; }
    echo "$line" | grep -q 'landed=1' || bad "corruption ($leg): the sabotage did NOT land"
    echo "$line" | grep -q 'caught=1' || bad "corruption ($leg): not caught"
done
grep -q 'CORRUPT all 3 caught landed=1' "$OUT/corrupt.log" || bad "sabotage probe did not report all 3 caught"

rb="$(grep -oE 'CORRUPT phys rotated_box [^[:cntrl:]]*' "$OUT/corrupt.log" | head -1)"
tg="$(echo "$rb" | grep -oE 't_good=[0-9.]+' | cut -d= -f2)"
tb="$(echo "$rb" | grep -oE 't_bad=[0-9.]+' | cut -d= -f2)"
[ "$tg" = "5.2929" ] || bad "rotated-box good t is '$tg' (pinned 5.2929)"
[ -n "$tb" ] && [ "$tb" != "$tg" ] || bad "rotated-box sabotage landed but t did not change ($tb vs $tg)"

tl="$(grep -oE 'CORRUPT phys tie [^[:cntrl:]]*' "$OUT/corrupt.log" | head -1)"
echo "$tl" | grep -q 'id_good=0 id_bad=1' || bad "tie sabotage did not flip the winning id (want 0 -> 1)"

ml="$(grep -oE 'CORRUPT phys maxdist [^[:cntrl:]]*' "$OUT/corrupt.log" | head -1)"
echo "$ml" | grep -q 'hit_good=0 hit_bad=1' || bad "maxDist sabotage did not change hit/miss"

# ---- 1. the standalone probe (built with zig build-exe) ----------------
echo "== 1. fixed-world probe: counts, queries and checksum"
( cd runtime && "$ZIG" build-exe src/probe_phys3d.zig -O ReleaseSafe \
    -femit-bin="$OUT/phys_probe" ) > "$OUT/probe_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    bad "probe build failed (see $OUT/probe_build.log)"
    tail -6 "$OUT/probe_build.log" | sed 's/^/   /'
fi
"$OUT/phys_probe" > "$OUT/probe.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] || bad "probe exited $rc"
sed 's/^/   /' "$OUT/probe.log"

check_probe_log() { # one log path; 0 when every pinned number matches
    local log="$1"
    grep -q '^PHYS world colliders=6 boxes=2 spheres=2 capsules=2 cells=5 refs=10 large=0$' "$log" || return 1
    grep -q '^PHYS overlap centre=(0,0,5) radius=2.5 count=3 ids=0,2,4$' "$log" || return 1
    grep -q '^PHYS ray box t=9.2500 id=0 ' "$log" || return 1
    grep -q '^PHYS ray sphere t=9.0000 id=2$' "$log" || return 1
    grep -q '^PHYS ray capsule t=2.5000 id=4$' "$log" || return 1
    grep -q '^PHYS ray miss hit=0$' "$log" || return 1
    grep -q '^PHYS ray short hit=0$' "$log" || return 1
    grep -q '^PHYS checksum=0xC728233DBA8D54FC$' "$log" || return 1
    return 0
}
if check_probe_log "$OUT/probe.log"; then
    echo "   pinned counts and checksum match"
else
    bad "probe counts/checksum do not match the pinned numbers"
fi

# The checker has teeth: the same log with the wrong rotated-box t and a
# wrong checksum (a wrong query's output) MUST fail it.
sed -e 's/^PHYS ray box t=9.2500/PHYS ray box t=4.9393/' \
    -e 's/^PHYS checksum=0xC728233DBA8D54FC$/PHYS checksum=0x0000000000000000/' \
    "$OUT/probe.log" > "$OUT/wrong_query.log"
if check_probe_log "$OUT/wrong_query.log"; then
    bad "the probe checker accepted a wrong query result"
else
    echo "   wrong query result rejected by the checker (teeth)"
fi

# ---- 2. the Zig suite --------------------------------------------------
echo "== 2. test_phys3d.zig (hard cases, overflow, determinism, f64 random)"
( cd runtime && "$ZIG" test src/test_phys3d.zig ) > "$OUT/test.log" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
    ntest="$(grep -oE 'All [0-9]+ tests passed' "$OUT/test.log" | grep -oE '[0-9]+' | head -1)"
    echo "   $ntest tests passed"
    [ "$ntest" = "12" ] || bad "expected 12 tests passed, got '$ntest'"
else
    bad "test_phys3d suite failed (see $OUT/test.log)"
    tail -12 "$OUT/test.log" | sed 's/^/   /'
fi
det="$(grep -oE 'PHYS3D determinism [^[:cntrl:]]*' "$OUT/test.log" | head -1)"
[ -n "$det" ] && echo "   $det" || bad "no determinism line"
echo "$det" | grep -q 'overlap=4 rays_hit=6 same=1' || bad "determinism numbers changed: $det"
rand="$(grep -oE 'PHYS3D random [^[:cntrl:]]*' "$OUT/test.log" | head -1)"
[ -n "$rand" ] && echo "   $rand" || bad "no random-world comparison line"
for want in 'cases=2500' 'overlaps=1000' 'rays=1500' 'overlap_hits=478' \
            'ray_hits=500' 'hit_box=150' 'hit_sphere=121' 'hit_capsule=229' \
            'ambiguous_overlap=0' 'ambiguous_ray=0'; do
    echo "$rand" | grep -q "$want" || bad "random line missing '$want'"
done

# ---- 3. the runner flag ------------------------------------------------
echo "== 3. runner --phys-probe matches the built probe"
if [ -x "$RUNNER" ]; then
    "$RUNNER" --phys-probe > "$OUT/runner_probe.log" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || bad "runner --phys-probe exited $rc"
    if diff -u "$OUT/probe.log" "$OUT/runner_probe.log" > "$OUT/probe_diff.log"; then
        echo "   runner probe output is byte-identical to the built probe"
    else
        bad "runner --phys-probe output differs from the built probe"
        tail -8 "$OUT/probe_diff.log" | sed 's/^/   /'
    fi
else
    bad "no runner at $RUNNER (build it with scripts/build_engine.sh)"
fi

# ---- 4. A2 cart leg: interpreter + AOT C, exact outputs, teeth --------
echo "== 4. cart leg: demo/phys3d.lila on interpreter and AOT C"

check_sram() { python3 "$ROOT/scripts/check_phys3d_sram.py" "$1" "$2"; }

DEMO="demo/phys3d.lila"
if [ ! -x "$LILAC" ]; then
    bad "no lilac at $LILAC (cargo build --release)"
elif [ ! -x "$RUNNER" ]; then
    bad "no runner at $RUNNER (build it with scripts/build_engine.sh)"
else
    echo "   building the static AOT game binary (C backend)"
    rm -rf "$OUT/physgame" "$OUT/i" "$OUT/a" "$OUT/capi" "$OUT/capa" "$OUT/cn" "$OUT/co"
    mkdir -p "$OUT/i" "$OUT/a" "$OUT/capi" "$OUT/capa" "$OUT/cn" "$OUT/co"
    ( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/physgame" --skip-proof ) > "$OUT/game_build.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] || [ ! -x "$OUT/physgame/phys3d" ]; then
        bad "build_game.sh failed for $DEMO (see $OUT/game_build.log)"
        tail -12 "$OUT/game_build.log" | sed 's/^/   /'
    else
        GAME="$OUT/physgame/phys3d"
        CART="$OUT/physgame/game.libyte"
        FRAMES=5
        # interpreter pass
        ( cd "$OUT/i" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "interpreter demo run exited $rc"
        grep -q '^aot: .*native code' "$OUT/i/run.log" && bad "interpreter pass unexpectedly installed AOT"
        # AOT C pass
        ( cd "$OUT/a" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin --aot > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "AOT demo run exited $rc"
        grep -q '^aot: 3/3 fns run as native code' "$OUT/a/run.log" || bad "AOT tier did not install 3/3 native fns"

        if check_sram "$OUT/i/sram.bin" normal > "$OUT/i/check.txt"; then
            echo "   interpreter: $(cat "$OUT/i/check.txt")"
        else
            bad "interpreter SRAM check failed: $(cat "$OUT/i/check.txt")"
        fi
        if check_sram "$OUT/a/sram.bin" normal > "$OUT/a/check.txt"; then
            echo "   AOT C:       $(cat "$OUT/a/check.txt")"
        else
            bad "AOT C SRAM check failed: $(cat "$OUT/a/check.txt")"
        fi

        if cmp -s "$OUT/i/sram.bin" "$OUT/a/sram.bin"; then
            echo "   SRAM outputs byte-identical (256 B)"
        else
            bad "interpreter and AOT SRAM outputs differ"
        fi
        if cmp -s "$OUT/i/drawq.bin" "$OUT/a/drawq.bin"; then
            echo "   drawq outputs byte-identical ($(wc -c < "$OUT/i/drawq.bin") B)"
        else
            bad "interpreter and AOT drawq outputs differ"
        fi
        grep -v '^aot: ' "$OUT/i/run.log" > "$OUT/i/run.out"
        grep -v '^aot: ' "$OUT/a/run.log" > "$OUT/a/run.out"
        if cmp -s "$OUT/i/run.out" "$OUT/a/run.out"; then
            echo "   runner logs byte-identical after the host AOT-install line"
        else
            bad "interpreter and AOT runner logs differ"
        fi

        # capacity refusal on a small-capacity world, both tiers
        ( cd "$OUT/capi" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --phys-cap 3 --sram sram.bin > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "interpreter cap3 run exited $rc"
        ( cd "$OUT/capa" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --phys-cap 3 --sram sram.bin --aot > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "AOT cap3 run exited $rc"
        grep -q '^DIAG: phys capacity = 3 (--phys-cap)$' "$OUT/capi/run.log" || bad "cap3 interpreter did not report capacity 3"
        grep -q '^DIAG: phys capacity = 3 (--phys-cap)$' "$OUT/capa/run.log" || bad "cap3 AOT did not report capacity 3"
        if check_sram "$OUT/capi/sram.bin" cap3 > "$OUT/capi/check.txt"; then
            echo "   capacity (interp): $(cat "$OUT/capi/check.txt")"
        else
            bad "cap3 interpreter SRAM check failed: $(cat "$OUT/capi/check.txt")"
        fi
        if check_sram "$OUT/capa/sram.bin" cap3 > "$OUT/capa/check.txt"; then
            echo "   capacity (AOT):    $(cat "$OUT/capa/check.txt")"
        else
            bad "cap3 AOT SRAM check failed: $(cat "$OUT/capa/check.txt")"
        fi
        cmp -s "$OUT/capi/sram.bin" "$OUT/capa/sram.bin" || bad "cap3 interpreter and AOT SRAM outputs differ"

        # ---- teeth: each corruption must land first, then fail the checker
        ( cd "$OUT/cn" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --corrupt-phys-normal > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "corrupt-normal run exited $rc"
        nl="$(grep -E '^SABOTAGE phys-normal ' "$OUT/cn/run.log" | head -1)"
        if [ "$nl" = "SABOTAGE phys-normal landed" ]; then
            echo "   teeth: $nl"
            if check_sram "$OUT/cn/sram.bin" normal > "$OUT/cn/check.txt"; then
                bad "corrupt-normal sabotage landed but the gate accepted the SRAM"
            else
                echo "   teeth: corrupt-normal rejected by the gate ($(head -1 "$OUT/cn/check.txt"))"
            fi
        else
            bad "corrupt-normal sabotage did not land (got '$nl')"
        fi

        ( cd "$OUT/co" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --corrupt-phys-order > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "corrupt-order run exited $rc"
        ol="$(grep -E '^SABOTAGE phys-order ' "$OUT/co/run.log" | head -1)"
        if [ "$ol" = "SABOTAGE phys-order landed" ]; then
            echo "   teeth: $ol"
            if check_sram "$OUT/co/sram.bin" normal > "$OUT/co/check.txt"; then
                bad "corrupt-order sabotage landed but the gate accepted the SRAM"
            else
                echo "   teeth: corrupt-order rejected by the gate ($(head -1 "$OUT/co/check.txt"))"
            fi
        else
            bad "corrupt-order sabotage did not land (got '$ol')"
        fi
    fi
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: phys3d (corruption landed, 12 tests, 2,500 f64 cases, probe checksum, runner flag, cart interp+AOT bit-identical, capacity refusal, teeth)"
else
    echo "FAIL: phys3d gate"
fi
exit "$fail"

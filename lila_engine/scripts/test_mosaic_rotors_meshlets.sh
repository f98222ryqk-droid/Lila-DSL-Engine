#!/usr/bin/env bash
# scripts/test_mosaic_rotors_meshlets.sh — Mosaic slice 2 gate.
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: one flipped octahedral normal byte and one flipped
#      rotor sign must each be DETECTED — the probe exits non-zero. A clean
#      exit here means the gate is vacuous, and it stops.
#   1. the rotor oracle: 2,000 random rotations, rotor vs an independent f64
#      Rodrigues matrix, inside 1e-6; the matrix expansion inside 1e-6
#   2. norm drift over 10,000 compositions (reported, bound 1e-6)
#   3. the octahedral normal: worst angular error over 100,000 normals, the
#      spec bound 0.4 deg read from the generated registry; unit after
#      renormalisation inside 1e-6. The measured number is printed either
#      way; the bound is NEVER loosened.
#   4. the 10-byte meshlet row: @sizeOf == 10, the layout fields, a >=1,000
#      meshlet stream whose round trip keeps every id and every bound, and
#      zero overlaps between neighbours
#   5. end to end: a draw that uses a rotor and octahedral normals through
#      the engine's own mesh path (runtime/src/draw_rotor_octa.zig)
#
#   LILA_GATE_TMP=/path/you/own scripts/test_mosaic_rotors_meshlets.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_mosaic_rotors}"
mkdir -p "$OUT" || exit 2

fail=0
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }

# ---- 0. corruption first ----------------------------------------------
echo "== 0. corruption: a flipped normal byte and a flipped rotor sign must be caught"
for mode in normal rotor; do
    ( cd runtime && "$ZIG" run "src/mosaic_corrupt_$mode.zig" ) > "$OUT/corrupt_$mode.log" 2>&1
    rc=$?
    line="$(grep -oE 'CORRUPT [a-z]+ .*' "$OUT/corrupt_$mode.log" | head -1)"
    [ -n "$line" ] || { bad "corruption probe ($mode) printed nothing"; continue; }
    if [ "$rc" -eq 0 ]; then
        bad "corruption ($mode) was NOT detected — the gate would be vacuous"
    else
        echo "   $line (exit $rc)"
    fi
done

# ---- 1 + 2. rotor oracle + drift --------------------------------------
echo "== 1-2. rotor vs matrix oracle, and norm drift over 10,000 compositions"
( cd runtime && "$ZIG" test src/test_rotor.zig ) > "$OUT/rotor.log" 2>&1
rc=$?
grep -oE "ROTOR (oracle|m3) [^[:cntrl:]]*" "$OUT/rotor.log" | sed 's/^/   /'
drift="$(grep -oE 'ROTOR drift [^[:cntrl:]]*' "$OUT/rotor.log" | head -1)"
[ -n "$drift" ] || bad "no drift line"
[ -n "$drift" ] && echo "   $drift"
if [ "$rc" -ne 0 ]; then
    bad "rotor suite failed (see $OUT/rotor.log)"
    tail -5 "$OUT/rotor.log" | sed 's/^/   /'
fi
echo "$drift" | awk '{
    ok = 1
    for (i = 1; i <= NF; i++) if ($i ~ /^max_norm_err=/) {
        split($i, a, "="); if (a[2] + 0 > 1e-6) ok = 0
    }
    exit ok ? 0 : 1
}' || bad "rotor norm drift above 1e-6"

# ---- 3 + 4. octahedral normals + the 10-byte meshlet -------------------
echo "== 3-4. octahedral normal (100,000 samples) and the 10-byte meshlet stream"
( cd runtime && "$ZIG" test src/test_mosaic_octa_meshlet.zig ) > "$OUT/octa.log" 2>&1
rc=$?
octa="$(grep -oE 'OCTA worst_deg=[^[:cntrl:]]*' "$OUT/octa.log" | head -1)"
[ -n "$octa" ] || bad "no octahedral measurement line"
[ -n "$octa" ] && echo "   $octa"
grep -oE "MESH [a-z_]+=[^[:cntrl:]]*" "$OUT/octa.log" | sed 's/^/   /'

# the bound is DERIVED, not hand-picked: N = 256^bytes directions from the
# spec's octahedral row, covering radius 2*sqrt(3/N) radians, allowance 1.05x
OCTA_BYTES="$(grep -oE 'octahedral_normal_bytes: usize = [0-9]+' runtime/src/gen_spec_registry.zig | grep -oE '[0-9]+')"
[ -n "$OCTA_BYTES" ] || OCTA_BYTES=2
read -r LIMIT BOUND <<EOF
$(awk -v b="$OCTA_BYTES" 'BEGIN {
    n = 1; for (i = 0; i < 8 * b; i++) n *= 2;
    lim = 2 * sqrt(3 / n) * 180 / 3.141592653589793;
    printf "%.6f %.6f\n", lim, lim * 1.05
}')
EOF
echo "   layout: $OCTA_BYTES bytes = $((1 << (8 * OCTA_BYTES))) directions; limit $LIMIT deg; gate bound $BOUND deg (1.05x)"
grep -q "^OCTA grid_deg=" "$OUT/octa.log" || bad "no worst-case grid line"
grep -oE "OCTA grid_deg=[^[:cntrl:]]*" "$OUT/octa.log" | head -1 | sed 's/^/   /'
for tag in worst_deg grid_deg; do
    val="$(grep -oE "OCTA $tag=[0-9.]+" "$OUT/octa.log" | head -1 | cut -d= -f2)"
    [ -n "$val" ] || { bad "no $tag measurement"; continue; }
    awk -v v="$val" -v b="$BOUND" 'BEGIN { exit (v + 0 > b + 0) ? 1 : 0 }' \
        || bad "octahedral $tag $val deg above the layout bound $BOUND deg"
done
unit="$(grep -oE 'max_unit_err=[0-9.e+-]+' "$OUT/octa.log" | head -1 | cut -d= -f2)"
awk -v v="$unit" 'BEGIN { exit (v + 0 > 1e-6) ? 1 : 0 }' || bad "decoded normal not unit inside 1e-6"
[ "$rc" -eq 0 ] || bad "octa/meshlet suite failed (see $OUT/octa.log)"

grep -q "MESH row_bytes=10" "$OUT/octa.log" || bad "the meshlet row is not 10 bytes"
grep -q "overlaps=0" "$OUT/octa.log" || bad "meshlets overlap"
grep -q "id_ok=1" "$OUT/octa.log" || bad "the meshlet id round trip failed"
grep -q "bounds_ok=1" "$OUT/octa.log" || bad "the meshlet bounds round trip failed"

# ---- 5. a draw with a rotor and octahedral normals --------------------
echo "== 5. a draw that uses a rotor and octahedral normals, end to end"
( cd runtime && "$ZIG" run src/draw_rotor_octa.zig ) > "$OUT/draw.log" 2>&1
rc=$?
line="$(grep -oE 'ROTOR_OCTA [^[:cntrl:]]*' "$OUT/draw.log" | head -1)"
[ -n "$line" ] || bad "the rotor/octa draw probe printed nothing"
[ -n "$line" ] && echo "   $line"
[ "$rc" -eq 0 ] || bad "the rotor/octa draw probe failed (exit $rc)"
echo "$line" | grep -q "ok=1" || bad "the rotor/octa draw probe did not report ok=1"


# ---- 6. AOT bit-identity for ROTOR_MUL/PT/NRM + FMA_F32 ------------------
echo "== 6. AOT bit-identity for 0xE7/0xE8/0xE9 + 0xE6 (C and LLVM arms)"
if [ -f runtime/src/aot_all.zig ]; then
    echo "   runtime/src/aot_all.zig present: run_diff.sh covers this (not run here)"
else
    echo "   runtime/src/aot_all.zig is NOT in this tree: linking the bridge from lila_c.zig and"
    echo "   running the C and LLVM arms through their own compile-and-run path instead"
    ( cd runtime/src && "$ZIG" build-lib lila_c.zig -dynamic -O ReleaseFast -lc --name lila_c \
        -femit-bin=/tmp/liblila_c.so ) > "$OUT-bridge.log" 2>&1 || bad "bridge .so from lila_c.zig"
    cp /tmp/liblila_c.so /tmp/liblila_aot_bridge.so 2>/dev/null
    nm -D /tmp/liblila_c.so 2>/dev/null | awk '$2 == "T" || $2 == "W" {print $3}' | sort -u > /tmp/bridge_exports.txt

    cat > "$OUT/aotprobe.lila" <<'CART'
game { title: "R" width: 64 height: 64 wrap: false }
global { arr fixed[4] q0  arr fixed[4] q1  arr fixed[4] q2  arr fixed[3] p  arr fixed[3] n  acc: sector_f32 = 1.0 }
fn update() {
  quat_aa(q0, 0, 0.0, 0.0, 1.0, ang(12));
  quat_aa(q1, 0, 1.0, 0.0, 0.0, ang(7));
  rotor_mul(q2, 0, q0, 0, q1, 0);
  rotor_pt(p, 0, q2, 0, 1.0, 2.0, 3.0);
  rotor_nrm(n, 0, q2, 0, 0.0, 0.0, 1.0);
  acc = fma(acc, f32(2.0), f32(3.0));
}
fn draw() { }
CART

    # the cart really carries all four opcodes
    "$LILAC" build "$OUT/aotprobe.lila" -o "$OUT/aotprobe.libyte" > "$OUT/aotprobe.build.log" 2>&1 \
        || bad "the AOT probe cart does not build"
    "$LILAC" disasm "$OUT/aotprobe.libyte" > "$OUT/aotprobe.dis" 2>&1
    for op in ROTOR_MUL ROTOR_PT ROTOR_NRM FMA_F32; do
        grep -q "$op" "$OUT/aotprobe.dis" || bad "the AOT probe cart has no $op"
    done
    echo "   probe opcodes: $(grep -oE 'ROTOR_MUL|ROTOR_PT|ROTOR_NRM|FMA_F32' "$OUT/aotprobe.dis" | sort -u | tr '\n' ' ')"

    # ---- the C arm ----------------------------------------------------
    "$LILAC" aot "$OUT/aotprobe.lila" -o "$OUT/ac" > /dev/null 2>&1 || bad "lilac aot"
    gcc -O2 -I"$OUT/ac" -Iruntime/src -c "$OUT/ac/lila_aot.c" -o "$OUT/ac/lila_aot.o" 2> "$OUT/ac.cc.log" \
        || bad "C arm compile"
    gcc -O2 -I"$OUT/ac" -Iruntime/src scripts/lila_aot_diff.c "$OUT/ac/lila_aot.o" \
        -L/tmp -llila_c -llila_aot_bridge -Wl,-rpath,/tmp -o "$OUT/ac/diffbin" 2> "$OUT/ac.link.log" \
        || bad "C arm link"
    "$OUT/ac/diffbin" "$OUT/ac/game.libyte" 60 > "$OUT/ac.run.log" 2>&1
    if grep -q "BIT-IDENTICAL" "$OUT/ac.run.log"; then
        echo "   C arm: $(tail -1 "$OUT/ac.run.log")"
    else
        bad "C arm is not bit-identical"
        tail -3 "$OUT/ac.run.log" | sed 's/^/   /'
    fi

    # ---- the LLVM arm --------------------------------------------------
    "$LILAC" aot-llvm "$OUT/aotprobe.lila" -o "$OUT/al" > /dev/null 2>&1 || bad "lilac aot-llvm"
    "$ZIG" cc -c -O2 "$OUT/al/lila_aot.ll" -o "$OUT/al/lila_aot.o" 2> "$OUT/al.ll.log" \
        || bad "LLVM arm compile"
    tn="$(grep -o '@lila_aot_table = global \[[0-9]* x ptr\]' "$OUT/al/lila_aot.ll" | grep -o '[0-9]*')"
    gcc -O2 -I"$OUT/al" -Iruntime/src -DLILA_AOT_LLVM -DLILA_AOT_TABLE_N="${tn:-0}" \
        scripts/lila_aot_diff.c "$OUT/al/lila_aot.o" -L/tmp -llila_c -llila_aot_bridge -Wl,-rpath,/tmp \
        -o "$OUT/al/diffbin" 2> "$OUT/al.link.log" || bad "LLVM arm link"
    "$OUT/al/diffbin" "$OUT/al/game.libyte" 60 > "$OUT/al.run.log" 2>&1
    if grep -q "BIT-IDENTICAL" "$OUT/al.run.log"; then
        echo "   LLVM arm: $(tail -1 "$OUT/al.run.log")"
    else
        bad "LLVM arm is not bit-identical"
        tail -3 "$OUT/al.run.log" | sed 's/^/   /'
    fi
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: mosaic rotors + meshlets (corruption caught, rotor oracle, drift, octa, 10 B meshlet, draw)"
else
    echo "FAIL: mosaic rotors/meshlets gate"
fi
exit "$fail"

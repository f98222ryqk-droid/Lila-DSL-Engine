#!/usr/bin/env bash
# scripts/test_navmesh_bake.sh — Slice 8a gate: compile-time NavMesh bake.
#
# Proves:
#   1. flat 10x10 floor with a 2x2 wall: exact cell count and walkable gap
#   2. all named bake errors fire with their own code
#   3. NAVMESH knob off (default) refuses to bake
#   4. .linav write -> read -> dump is byte-identical
#   5. anti-vacuous sabotage: shifted cell height lands first, dump differs
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
OUT="${LILA_GATE_TMP:-/tmp/lila_navmesh_bake}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
FIX="$ROOT/tests/navmesh"
mkdir -p "$OUT" || exit 2
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cargo build --release)" >&2; exit 2; }
rm -rf "$OUT"/*
mkdir -p "$OUT" || exit 2

echo "== 1. flat 10x10 floor with 2-wide wall: cells and gap"
if LILAC_NAVMESH=1 "$LILAC" nav "$FIX/floor_wall.lilascene" --dump > "$OUT/clean.dump" 2> "$OUT/clean.err"; then
    if grep -q '^nav v1 cols=10 rows=10 .* cells=96$' "$OUT/clean.dump" \
       && [ "$(grep -c '^cell ' "$OUT/clean.dump")" = "96" ]; then
        ok "bake 10x10 floor + 2x2 wall: cols=10 rows=10 cells=96"
    else
        bad "unexpected bake header/count: $(head -1 "$OUT/clean.dump")"
    fi
    if ! grep -q '^cell r=4 c=4 ' "$OUT/clean.dump" \
       && ! grep -q '^cell r=5 c=5 ' "$OUT/clean.dump" \
       && grep -q '^cell r=0 c=4 ' "$OUT/clean.dump" \
       && grep -q '^cell r=9 c=5 ' "$OUT/clean.dump"; then
        ok "wall blocks its 2x2 cells and leaves a walkable gap north and south"
    else
        bad "wall cells or gap wrong"
    fi
else
    bad "clean bake failed: $(cat "$OUT/clean.err")"
fi

echo "== 2. named bake errors (one code each)"
check_err() {
    local name="$1" want="$2"; shift 2
    local log="$OUT/err_$name.log"
    if "$@" > "$log" 2>&1; then
        bad "$name unexpectedly passed"
    elif grep -q "\\[$want\\]" "$log"; then
        ok "$name -> $want: $(head -1 "$log")"
    else
        bad "$name did not report $want: $(cat "$log")"
    fi
}
check_err no_surface E_NAV_NO_SURFACE env LILAC_NAVMESH=1 "$LILAC" nav "$FIX/no_surface.lilascene" --dump
check_err cell_too_small E_NAV_CELL_TOO_SMALL env LILAC_NAVMESH=1 "$LILAC" nav "$FIX/floor_wall.lilascene" --cell 1 --radius 2 --dump
check_err mesh_too_large E_NAV_MESH_TOO_LARGE env LILAC_NAVMESH=1 "$LILAC" nav "$FIX/too_large.lilascene" --dump
check_err bad_input E_NAV_BAD_INPUT env LILAC_NAVMESH=1 "$LILAC" nav "$FIX/floor_wall.lilascene" --cell 0 --dump
check_err slope E_NAV_SLOPE env LILAC_NAVMESH=1 "$LILAC" nav "$FIX/slope_bad.lilascene" --slope 45 --dump
check_err unreachable E_NAV_UNREACHABLE_AREA env LILAC_NAVMESH=1 "$LILAC" nav "$FIX/split.lilascene" --dump
check_err knob_off E_NAV_KNOB_OFF env -u LILAC_NAVMESH "$LILAC" nav "$FIX/floor_wall.lilascene" --dump

echo "== 3. .linav write -> read -> dump round-trip"
if LILAC_NAVMESH=1 "$LILAC" nav "$FIX/floor_wall.lilascene" --out "$OUT/floor_wall.linav" > "$OUT/write.log" 2>&1 \
   && LILAC_NAVMESH=1 "$LILAC" nav "$OUT/floor_wall.linav" --dump > "$OUT/readback.dump" 2> "$OUT/readback.err" \
   && cmp -s "$OUT/clean.dump" "$OUT/readback.dump"; then
    ok ".linav ($(wc -c < "$OUT/floor_wall.linav") B) readback dump byte-identical"
else
    bad "linav round-trip failed: $(cat "$OUT/readback.err" 2>/dev/null)"
fi

echo "== 4. anti-vacuous sabotage: shift one baked cell height"
LILAC_NAVMESH=1 "$LILAC" nav "$FIX/floor_wall.lilascene" --corrupt-cell-height --dump > "$OUT/sab.log" 2>&1
if grep -q '^SABOTAGE nav-cell-height landed' "$OUT/sab.log"; then
    ok "sabotage printed its landed line first: $(head -1 "$OUT/sab.log")"
    tail -n +2 "$OUT/sab.log" > "$OUT/sab.dump"
    if cmp -s "$OUT/clean.dump" "$OUT/sab.dump"; then
        bad "sabotaged dump is identical to clean dump (sabotage was vacuous)"
    else
        DIFF_LINE=$(diff "$OUT/clean.dump" "$OUT/sab.dump" | grep '^[<>]' | head -2 | tr '\n' ' ')
        ok "sabotaged dump differs from clean dump as required: $DIFF_LINE"
    fi
else
    bad "sabotage did not print landed line: $(cat "$OUT/sab.log")"
fi

echo "RESULT: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]

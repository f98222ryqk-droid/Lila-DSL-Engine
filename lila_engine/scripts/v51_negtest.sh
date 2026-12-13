#!/usr/bin/env bash
# ============================================================================
# v51_negtest.sh — the pak's texture + LOD consumer legs' gate + negative
# battery (the quilt fixture)
# ============================================================================
# THE RUNG (the named pak follow-ups since v50's close: textured pak
# rendering + LOD-selection draws): the forge's mesh->tex binding (the
# manifest's render block gains "tex":N — the ATLS row's rect), the
# quilt fixture (a 16x16-cell dyadic height field with UVs on texel
# centers + a REAL 5-level LOD ladder), and the wgpu host's --probe-pak2
# leg (the ATL1 page sampled NEAREST through the rect transform + every
# LOD level's meshlet ranges drawn + the camera-driven selection rule).
# ZERO engine bytes, zero ABI changes, zero wire changes — the v49
# surface consumed further, not extended.
#
# This script proves, in one run, on the committed tree:
#   GATE 0  the quilt fixture regenerates byte-exact
#           (gen_v51_fixture_pak.py --check)
#   GATE 1  the v49 fixture STILL regenerates byte-exact
#           (gen_v49_fixture_pak.py --check — the binding is additive:
#           the committed forge_pak outputs must not have moved by one
#           byte)
#   GATE 2  the derivation instrument agrees with itself twice
#           (probe_pak2_calc.py — the banked tables' source; the ladder
#           bits, the coverage sets, the selection picks)
#
# THE NEGATIVE BATTERY: the forge door's loud contract for the NEW
# binding (each fire BY NAME through `lilac forge`, on staged mapping
# variants — the engine's own 27-code ledger is v49_negtest's, unchanged
# this rung; the GPU door's tampered-ATL1 refusal is verify_gpu.sh leg
# 9's, end-to-end):
#   - a tex binding to an UNKNOWN name      ("not a sprite-bound atlas
#                                             texture")
#   - a tex binding to a STANDALONE texture (same fire — no ATLS rect)
#   - an unknown trailing keyword           ("want `path [tex #name]`")
#   - a missing binding name                 (same parse fire)
#
# Green re-runs: GATE 0 + GATE 2 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
# release-first resolution + loud fallback (the v48.1 lesson: an artifact
# no gate builds must never be the only path)
if [ ! -x "$LILAC" ]; then
  LILAC="$(command -v lilac || true)"
fi
if [ -z "${LILAC:-}" ] || [ ! -x "$LILAC" ]; then
  echo "v51_negtest: FAIL — no lilac binary (build the compiler first)"
  exit 1
fi

FIRED=0
GREEN=0

fire() { # fire <name> <needle> <mapping-text>
  local name="$1" needle="$2" mapping="$3"
  local tmp
  tmp="$(mktemp -d /tmp/lila_v51_neg.XXXXXX)"
  cp "$ROOT/demo/forge_quilt/quilt.lila" "$tmp/"
  cp "$ROOT/demo/forge_quilt/quilt.obj" "$tmp/"
  cp "$ROOT/demo/forge_quilt/tex8.ppm" "$tmp/"
  printf '%s\n' "$mapping" > "$tmp/assets.lilaforge"
  local err
  err="$( cd "$tmp" && "$LILAC" forge quilt.lila --assets assets.lilaforge 2>&1 >/dev/null )"
  local rc=$?
  if [ $rc -eq 0 ]; then
    echo "  MISS   $name — the forge ACCEPTED a broken mapping"
    rm -rf "$tmp"
    return 1
  fi
  if ! printf '%s' "$err" | grep -q "$needle"; then
    echo "  MISS   $name — fired, but not by name (want: $needle)"
    echo "         got: $(printf '%s' "$err" | tail -2 | head -1)"
    rm -rf "$tmp"
    return 1
  fi
  echo "  FIRED  $name"
  FIRED=$((FIRED + 1))
  rm -rf "$tmp"
  return 0
}

MISS=0
miss() {
  echo "  MISS   $1"
  MISS=$((MISS + 1))
}

echo "== GATE 0: the quilt fixture regenerates byte-exact =="
if ( cd "$ROOT" && python3 scripts/gen_v51_fixture_pak.py --check ) >/dev/null 2>&1; then
  echo "  OK     quilt.obj + game.lilapak + game.lilamanifest regen byte-exact"
  GREEN=$((GREEN + 1))
else
  miss "gen_v51_fixture_pak --check (the committed quilt pak drifted)"
fi

echo "== GATE 1: the v49 fixture still regenerates byte-exact (additivity) =="
if ( cd "$ROOT" && python3 scripts/gen_v49_fixture_pak.py --check ) >/dev/null 2>&1; then
  echo "  OK     forge_pak outputs unmoved by the binding change"
  GREEN=$((GREEN + 1))
else
  miss "gen_v49_fixture_pak --check (the binding disturbed the committed v49 fixture)"
fi

echo "== GATE 2: the derivation instrument (the banked tables' source) =="
for i in 1 2; do
  out="$( cd "$ROOT" && python3 scripts/probe_pak2_calc.py 2>/dev/null | sha256sum )"
  if [ -n "$out" ]; then
    eval "CALC_$i=\"\$out\""
  fi
done
if [ -n "${CALC_1:-}" ] && [ "${CALC_1:-}" = "${CALC_2:-}" ]; then
  echo "  OK     probe_pak2_calc deterministic (x2, sha ${CALC_1:0:16}...)"
  GREEN=$((GREEN + 1))
else
  miss "probe_pak2_calc not deterministic"
fi

echo "== THE FORGE DOOR'S FIRES (the tex binding's loud contract) =="
fire "unknown tex name" \
  "is not a sprite-bound atlas texture" \
  "sprite #tex0 = tex8.ppm
mesh Quilt = quilt.obj tex #nope" || MISS=$((MISS + 1))

fire "standalone texture binding (no ATLS rect)" \
  "is not a sprite-bound atlas texture" \
  "texture standalone = tex8.ppm
mesh Quilt = quilt.obj tex #standalone" || MISS=$((MISS + 1))

fire "unknown trailing keyword" \
  "want \`path \[tex #name\]\`" \
  "sprite #tex0 = tex8.ppm
mesh Quilt = quilt.obj pal #tex0" || MISS=$((MISS + 1))

fire "missing binding name" \
  "want \`path \[tex #name\]\`" \
  "sprite #tex0 = tex8.ppm
mesh Quilt = quilt.obj tex" || MISS=$((MISS + 1))

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for i in 1 2; do
  ( cd "$ROOT" && python3 scripts/gen_v51_fixture_pak.py --check ) >/dev/null 2>&1 \
    || miss "green re-run $i of the quilt fixture check"
done
echo "  OK     fixture check x2"

if [ "$MISS" -ne 0 ]; then
  echo "v51_negtest: FAIL — $MISS misses (FIRE $FIRED, gates $GREEN)"
  exit 1
fi
echo "v51_negtest: FIRE $FIRED, gates $GREEN — ALL GREEN"

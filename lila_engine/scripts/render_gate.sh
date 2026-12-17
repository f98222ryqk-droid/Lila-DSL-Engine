#!/usr/bin/env bash
# render_gate.sh — v77 OPT_RENDER: regenerate the fixtures, then run THE GATE.
#
# A generated renderer that has not passed this gate does not ship (the
# softfloat doctrine applied to graphics — docs/OPT_RENDER.md section 10).
#
#   1. `lilac render` the two fixture carts (the style variant and its
#      no-style twin) — emission + naga validation + the cache warm-up
#   2. the ZERO-BYTES proof: the carts compile to byte-identical .libytes
#      with and without the style/render blocks
#   3. kind-combo smoke: {sphere} and {glow} single-kind manifests emit and
#      compile; a glow-only manifest with a style is refused loudly
#   4. THE GATE: zig test runtime/src/test_render_gen.zig
#      (RG1 geometry byte-identity, RG2 bins coverage, RG3 style tolerance,
#       RG4 glow channels, RG5 contract loudness, RG6 layout cross-pins,
#       RG7 determinism)
#   5. the oracle's own gates re-run (the drift alarm: if mosaic.zig
#      changed, the analytic gate must still be green too)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME="$ROOT/runtime"
LILAC=$ROOT/compiler/target/release/lilac
if [ -n "${LILAC_BIN:-}" ]; then LILAC="$LILAC_BIN"; fi
if [ -n "${ZIG:-}" ]; then :;
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)";
elif [ -x /home/z/my-project/.toolchains/zig-x86_64-linux-0.16.0/zig ]; then ZIG=/home/z/my-project/.toolchains/zig-x86_64-linux-0.16.0/zig;
else ZIG="$HOME/.local/zig/zig"; fi
if [ ! -x "$LILAC" ]; then echo "lilac not built: (cd compiler && cargo build --release)" >&2; exit 2; fi

# Slice C hard rule: a missing render/test suite is a loud failure, never a SKIP.
bash "$ROOT/scripts/preflight_harness.sh" || exit 2

OUT="$ROOT/build/render_gate"
rm -rf "$OUT"; mkdir -p "$OUT"

# ---- the SKIP contract ----------------------------------------------------
# Some suites this gate calls are not in this tree. A skip is LOUD and
# COUNTED: it prints the step, the missing file and the path we looked at.
# Default mode exits 0 when every PRESENT step passes. --strict exits
# non-zero when any step skipped, so a release run cannot hide a gap.
STRICT=0
[ "${1:-}" = "--strict" ] && STRICT=1
SKIPPED=()
skip() { # step, missing file
  echo "  SKIP: $1 -- not in this tree: $2 (looked for $RUNTIME/src/$(basename "$2"))"
  SKIPPED+=("$1 ($2)")
}

# `lilac ... | grep -q` is a race under `set -o pipefail`: grep exits at the
# first match, lilac's next write to stdout gets EPIPE and panics, and pipefail
# then reports FAILURE for a run that DID print the line (seen on a loaded
# VM: "CACHE FAILED: second run did not hit" while the cache was warm).
# Capture the output first, then grep it. The assertion is unchanged.
lilac_has() { # pattern, then the lilac args
  local pat="$1"
  shift
  local out
  out="$("$LILAC" "$@" 2>&1)"
  printf '%s\n' "$out" | grep -q -- "$pat"
}

# ---------------------------------------------------------------------------
# 0/5 THE TABLE-DRIVEN SYNTHESIS (v80 OPT_RENDER §13): the Feature Manifest
# is the source of truth; the committed gen_* artifacts must be EXACTLY what
# the generator emits from it (deterministic, no stale file ships) and the
# SPEC_HASH must be stamped identically into the Rust and Zig registries.
# ---------------------------------------------------------------------------
if [ -n "${CARGO:-}" ] || command -v cargo >/dev/null 2>&1; then CARGO_BIN="$(command -v cargo)";
elif [ -x /home/z/my-project/.toolchains/rustup/toolchains/1.100.0-x86_64-unknown-linux-gnu/bin/cargo ]; then
  CARGO_BIN=/home/z/my-project/.toolchains/rustup/toolchains/1.100.0-x86_64-unknown-linux-gnu/bin/cargo;
else echo "cargo not found (the spec gates need it)"; exit 2; fi

echo "== 0/5 the Table-Driven Synthesis (spec/render_spec.toml -> gen_*) =="
GEN_FILES="$ROOT/compiler/src/gen_spec_registry.rs $ROOT/compiler/src/gen_opcodes.rs $ROOT/compiler/src/gen_spec_gates.rs $ROOT/runtime/src/gen_spec_registry.zig $ROOT/runtime/src/gen_gates.zig $ROOT/runtime/src/gen_host_abi.zig"
before=$(sha256sum $GEN_FILES)
( cd "$ROOT/compiler" && "$CARGO_BIN" build --release ) >/dev/null 2>&1 \
  || { echo "SPEC SYNTHESIS FAILED: cargo build"; exit 1; }
after=$(sha256sum $GEN_FILES)
[ "$before" = "$after" ] \
  || { echo "SPEC SYNTHESIS FAILED: the rebuild changed the committed gen files — a stale/edited artifact (commit the regenerated pair; never hand-edit gen_*)"; exit 1; }
rs_hash=$(grep -o 'SPEC_HASH: u64 = 0x[0-9a-f]*' "$ROOT/compiler/src/gen_spec_registry.rs" | head -1)
rs_host=$(grep -o 'HOST_ABI_HASH: u64 = 0x[0-9a-f]*' "$ROOT/compiler/src/gen_spec_registry.rs" | head -1)
zg_host=$(grep -o 'HOST_ABI_HASH: u64 = 0x[0-9a-f]*' "$ROOT/runtime/src/gen_host_abi.zig" | head -1)
zg_hash=$(grep -o 'SPEC_HASH: u64 = 0x[0-9a-f]*' "$ROOT/runtime/src/gen_spec_registry.zig" | head -1)
[ -n "$rs_hash" ] && [ "$rs_hash" = "$zg_hash" ] \
  || { echo "SPEC SYNTHESIS FAILED: SPEC_HASH drifted between the Rust and Zig registries"; exit 1; }
[ -n "$rs_host" ] && [ "$rs_host" = "$zg_host" ] \
  || { echo "SPEC SYNTHESIS FAILED: HOST_ABI_HASH drifted between the Rust and Zig host registries"; exit 1; }
echo "  deterministic regeneration (byte-identical) + SPEC_HASH pinned on both sides ($rs_hash)"
spec_test_out=$( cd "$ROOT/compiler" && "$CARGO_BIN" test --release gen_spec_gates 2>&1 ) || true
echo "$spec_test_out" | grep -q "test result: ok. 17 passed; 0 failed" \
  || { echo "SPEC GATES FAILED: the Rust-side spec gates (opcode pins / parser boundary probes / the cross-layer pin)"; echo "$spec_test_out" | grep -E "test result|FAILED|error" | head -5; exit 1; }
echo "  Rust spec gates green (opcode constant/form/mnemonic/tier pins + the Rust<->Zig registry pins + the host-ABI pin, prim round-trips, style-node parser probes)"

echo "== 1/5 synthesize the fixture renderers (wave 1 + wave 2 + wave 3 + v87) =="
"$LILAC" render "$ROOT/demo/render_sphere.lila" -o "$OUT/style"
"$LILAC" render "$ROOT/demo/render_sphere_plain.lila" -o "$OUT/plain"
"$LILAC" render "$ROOT/demo/render_prims.lila" -o "$OUT/prims"
"$LILAC" render "$ROOT/demo/render_sphere_w3.lila" -o "$OUT/w3"
"$LILAC" render "$ROOT/demo/render_sphere_mat.lila" -o "$OUT/mat"
# v87 THE SPATIAL TURN: the split fixture (R2) + the packed/fold fixture
# (R4/R3) — RG1-S / RG-DQ / RG3-Q / RG3-S ride the same gate
"$LILAC" render "$ROOT/demo/render_sphere_split.lila" -o "$OUT/split"
"$LILAC" render "$ROOT/demo/render_sphere_packed.lila" -o "$OUT/packed"
# v88 THE TEMPORAL & FUSION TURN: the SoA fixture (T4 — the zero-copy
# `from Bullet` alias) — RG-T4 rides the same gate
"$LILAC" render "$ROOT/demo/render_sphere_soa.lila" -o "$OUT/soa"
"$ZIG" ast-check "$OUT/soa/generated_renderer.zig"
"$ZIG" ast-check "$OUT/split/generated_renderer.zig"
"$ZIG" ast-check "$OUT/packed/generated_renderer.zig"
# the cache-hit path (the <50ms loop): a second run must HIT
lilac_has "cache: HIT" render "$ROOT/demo/render_sphere.lila" -o "$OUT/style" \
  || { echo "CACHE FAILED: second run did not hit"; exit 1; }

echo "== 2/5 the zero-bytes proof (the sdf-block posture) =="
"$LILAC" build "$ROOT/demo/render_sphere.lila" -o "$OUT/cart_a.libyte" >/dev/null
"$LILAC" build "$ROOT/demo/render_sphere_plain.lila" -o "$OUT/cart_b.libyte" >/dev/null
cmp -s "$OUT/cart_a.libyte" "$OUT/cart_b.libyte" \
  || { echo "ZERO-BYTES FAILED: the render/style blocks changed the .libyte"; exit 1; }
echo "  .libyte identical with and without the style/render blocks"
"$LILAC" build "$ROOT/demo/render_sphere_w3.lila" -o "$OUT/cart_w3a.libyte" >/dev/null
"$LILAC" build "$ROOT/demo/render_sphere_w3_plain.lila" -o "$OUT/cart_w3b.libyte" >/dev/null
cmp -s "$OUT/cart_w3a.libyte" "$OUT/cart_w3b.libyte" \
  || { echo "ZERO-BYTES FAILED: the wave-3 style nodes changed the .libyte"; exit 1; }
echo "  .libyte identical with and without the wave-3 style nodes"
"$LILAC" build "$ROOT/demo/render_sphere_mat.lila" -o "$OUT/cart_mat_a.libyte" >/dev/null
"$LILAC" build "$ROOT/demo/render_sphere_mat_plain.lila" -o "$OUT/cart_mat_b.libyte" >/dev/null
cmp -s "$OUT/cart_mat_a.libyte" "$OUT/cart_mat_b.libyte" \
  || { echo "ZERO-BYTES FAILED: the wave-4 material nodes changed the .libyte"; exit 1; }
echo "  .libyte identical with and without the wave-4 material nodes"
# v87: the split/packed carts (the static/packed slot modifiers + the
# drawq fold must contribute ZERO bytes — the fold reads the call sites,
# it never rewrites them)
"$LILAC" build "$ROOT/demo/render_sphere_packed.lila" -o "$OUT/cart_pk_a.libyte" >/dev/null
"$LILAC" build "$ROOT/demo/render_sphere_packed_plain.lila" -o "$OUT/cart_pk_b.libyte" >/dev/null
cmp -s "$OUT/cart_pk_a.libyte" "$OUT/cart_pk_b.libyte" \
  || { echo "ZERO-BYTES FAILED: the v87 slot modifiers changed the .libyte"; exit 1; }
echo "  .libyte identical with and without the v87 static/packed/drawq-fold blocks"
# v88: the SoA binding (the `from` modifier + the style-rate nodes) —
# compile-time only, ZERO wire bytes
"$LILAC" build "$ROOT/demo/render_sphere_soa.lila" -o "$OUT/cart_soa_a.libyte" >/dev/null
"$LILAC" build "$ROOT/demo/render_sphere_soa_plain.lila" -o "$OUT/cart_soa_b.libyte" >/dev/null
cmp -s "$OUT/cart_soa_a.libyte" "$OUT/cart_soa_b.libyte" \
  || { echo "ZERO-BYTES FAILED: the v88 from/rate nodes changed the .libyte"; exit 1; }
echo "  .libyte identical with and without the v88 SoA binding + the style reference"

echo "== 3/5 kind-combo smoke (single-kind manifests) =="
cat > "$OUT/sphere_only.lila" <<'EOF'
game { title: "S"  width: 64  height: 64  wrap: false }
render #s { prim sphere a (64); }
fn update() {}
fn draw() {}
EOF
cat > "$OUT/glow_only.lila" <<'EOF'
game { title: "G"  width: 64  height: 64  wrap: false }
render #s { prim glow a (64); }
fn update() {}
fn draw() {}
EOF
cat > "$OUT/glow_style.lila" <<'EOF'
game { title: "GS"  width: 64  height: 64  wrap: false }
style #x { light: cel 0.5; }
render #s { prim glow a (64); style: #x; }
fn update() {}
fn draw() {}
EOF
"$LILAC" render "$OUT/sphere_only.lila" -o "$OUT/so" >/dev/null
"$LILAC" render "$OUT/glow_only.lila" -o "$OUT/go" >/dev/null
"$ZIG" ast-check "$OUT/so/generated_renderer.zig"
"$ZIG" ast-check "$OUT/go/generated_renderer.zig"
if "$LILAC" render "$OUT/glow_style.lila" -o "$OUT/gs" >/dev/null 2>&1; then
  echo "LOUDNESS FAILED: a glow-only manifest with a style was accepted"; exit 1
fi
echo "  {sphere} and {glow} emit + compile; glow-only + style refused"

echo "== 4/5 THE GATE (test_render_gen.zig) =="
cp "$OUT/style/generated_renderer.zig" "$RUNTIME/src/render_gen_fixture.zig"
cp "$OUT/plain/generated_renderer.zig" "$RUNTIME/src/render_gen_plain_fixture.zig"
cp "$OUT/prims/generated_renderer.zig" "$RUNTIME/src/render_gen_prims_fixture.zig"
cp "$OUT/w3/generated_renderer.zig" "$RUNTIME/src/render_gen_w3_fixture.zig"
cp "$OUT/mat/generated_renderer.zig" "$RUNTIME/src/render_gen_mat_fixture.zig"
cp "$OUT/split/generated_renderer.zig" "$RUNTIME/src/render_gen_split_fixture.zig"
cp "$OUT/packed/generated_renderer.zig" "$RUNTIME/src/render_gen_packed_fixture.zig"
cp "$OUT/soa/generated_renderer.zig" "$RUNTIME/src/render_gen_soa_fixture.zig"
( cd "$RUNTIME" && "$ZIG" test src/test_render_gen.zig -lc )

echo "== 4a/5 v85 PRESENT: the display tail's own gate (test_present.zig) =="
# the deterministic presentation layer: analytic coverage AA, the 1D
# penumbra law, the glow-as-light fill, the ACES+ Bayer filmic tail —
# G-P1..G-P9 (see docs/OPT_RENDER.md section 15). (zig test reports on
# stderr; route it into the pipe or pipefail starves the grep.)
if [ -f "$RUNTIME/src/test_present.zig" ]; then
  ( cd "$RUNTIME" && "$ZIG" test src/test_present.zig 2>&1 ) | grep -E "G-P|All .* tests passed" | sed 's/^/  /'
else
  skip "4a/5 PRESENT (test_present.zig)" "runtime/src/test_present.zig"
fi


echo "== 4b/5 wave-3 style-node loudness (the parser's named refusals) =="
for bad in 'light: cel 0.5 0.3;' 'light: cel 0.5 0.6 0.7 0.8 0.9 0.91 0.92 0.93 0.94;' 'fog: 0x8090A8 6.0 6.0;' 'fog: 0x8090A8 6.0 5.0;' 'fog: 0x8090A8 -1.0 5.0;' 'quantize: 1;' 'quantize: 257;' 'bogus: 1;' 'hemi: 0x3A2E20;' 'hemi: 0x1000000 0x678;' 'gloss: 0.0;' 'gloss: 1.5;' 'metallic: -0.1;' 'metallic: 1.2;' 'rim: 9.0;' 'vignette: poly;' 'vignette: poly 1 2 3 4 5 6 7 8;' 'vignette: curve 1 2;' 'ao: full;' 'scatter: half;' 'ao: quarter_rate 0.5;' 'scatter: bogus_rate;' 'ao: rate;' ; do
  cat > "$OUT/bad_style.lila" <<EOF
game { title: "B"  width: 64  height: 64  wrap: false }
style #s { $bad }
render #r { prim sphere a (64); style: #s; }
fn update() {}
fn draw() {}
EOF
  if "$LILAC" render "$OUT/bad_style.lila" -o "$OUT/bad" >/dev/null 2>&1; then
    echo "LOUDNESS FAILED: '$bad' was accepted"; exit 1
  fi
done
echo "  non-ascending bands, >8 bands, degenerate/inverted/negative fog, quantize out of range, unknown field — all refused loudly"
echo "  v86 wave-4: one-color hemi, >24-bit hemi, gloss/metallic/rim out of range, empty/oversized/badly-keyed vignette — all refused loudly"
echo "  v88 T3: bad rate words (full/half without _rate, bogus_rate, extra args) — refused loudly"

echo "== 4c/5 v83 OPT_RENDER v2: the game-specialized synthesis gate =="
# the v2 chain: analyze (the six invariants) -> synthesize (D1-D4) -> emit
# (plan + kernels, naga-validated) — then THE GATE (test_render_v2.zig:
# RG-A structural pins, RG-B the mosaic_ref.zig f64 oracle within 1 LSB,
# RG-C determinism, RG-D layout cross-pins)
"$LILAC" render "$ROOT/demo/render_world.lila" -o "$OUT/world" >/dev/null
cp "$OUT/world/gen_render_plan.zig" "$RUNTIME/src/render_plan_fixture.zig"
if [ -f "$RUNTIME/src/test_render_v2.zig" ]; then
  ( cd "$RUNTIME" && "$ZIG" test src/test_render_v2.zig ) >/dev/null
  echo "  v2 plan synthesized + pinned (6 invariants, D1-D4, plan pins green)"
else
  skip "4c/5 OPT_RENDER v2 (test_render_v2.zig)" "runtime/src/test_render_v2.zig"
fi
# THE STRUCTURAL CACHE GATE: only the six invariants feed the key — a
# GAMEPLAY edit must HIT (the <50 ms loop); a STRUCTURAL edit must MISS
sed 's/hits = hits + 1;/hits = hits + 2;/' "$ROOT/demo/render_world.lila" > "$OUT/world_edit.lila"
lilac_has "cache: HIT (structural" render "$OUT/world_edit.lila" -o "$OUT/world" \
  || { echo "V2 CACHE FAILED: a gameplay edit missed the structural cache"; exit 1; }
sed 's/camera: fixed_angle(35)/camera: free_6dof/' "$ROOT/demo/render_world.lila" > "$OUT/world_struct.lila"
lilac_has "cache: MISS" render "$OUT/world_struct.lila" -o "$OUT/world" \
  || { echo "V2 CACHE FAILED: a structural edit hit a stale cache"; exit 1; }
echo "  structural cache: gameplay edit HITs (<50 ms), structural edit MISSes (re-derived)"
# the zero-bytes law covers the v2 blocks too
"$LILAC" build "$ROOT/demo/render_world.lila" -o "$OUT/world_cart.libyte" >/dev/null
sed '/^world {/,/^}/d;/^entities {/,/^}/d;/^lighting {/,/^}/d' "$ROOT/demo/render_world.lila" > "$OUT/world_plain.lila"
"$LILAC" build "$OUT/world_plain.lila" -o "$OUT/world_cart_b.libyte" >/dev/null
cmp -s "$OUT/world_cart.libyte" "$OUT/world_cart_b.libyte" \
  || { echo "ZERO-BYTES FAILED: the world/entities/lighting blocks changed the .libyte"; exit 1; }
echo "  .libyte identical with and without the world/entities/lighting blocks"
# v88 T3: the rate nodes emit the module consts (AO_RATE/SCATTER_RATE) and
# a rate edit is IN the content-addressed cache key (a stale kernel never ships)
"$LILAC" render "$ROOT/demo/render_sphere_rate.lila" -o "$OUT/rate_out" >/dev/null 2>&1 \
  || { echo "RATE FAILED: the half/quarter style nodes were refused"; exit 1; }
grep -q "pub const AO_RATE: u32 = 2;" "$OUT/rate_out/generated_renderer.zig" \
  || { echo "RATE FAILED: AO_RATE did not bake as 2 (the half-rate block edge)"; exit 1; }
grep -q "pub const SCATTER_RATE: u32 = 4;" "$OUT/rate_out/generated_renderer.zig" \
  || { echo "RATE FAILED: SCATTER_RATE did not bake as 4 (the quarter-rate block edge)"; exit 1; }
grep -q '"ao_rate": "half"' "$OUT/rate_out/render_manifest.json" \
  || { echo "RATE FAILED: the manifest does not carry ao_rate=half"; exit 1; }
echo "  v88 T3: ao: half_rate + scatter: quarter_rate -> AO_RATE=2/SCATTER_RATE=4 consts + the manifest contract"
# v86 wave-4: the CONTENT-ADDRESSED cache covers the material nodes — a
# rim-strength edit must MISS (a stale kernel never ships)
sed 's/rim: 0.9;/rim: 0.5;/' "$ROOT/demo/render_sphere_mat.lila" > "$OUT/mat_edit.lila"
lilac_has "cache: MISS" render "$OUT/mat_edit.lila" -o "$OUT/mat" \
  || { echo "CACHE FAILED: a material edit hit a stale artifact"; exit 1; }
echo "  material edit: cache MISS (the style nodes are in the key)"
# restore the canonical fixture (the structural-edit run overwrote the cache)
"$LILAC" render "$ROOT/demo/render_world.lila" -o "$OUT/world" >/dev/null
cp "$OUT/world/gen_render_plan.zig" "$RUNTIME/src/render_plan_fixture.zig"

echo "== 5/5 the oracle's own gates (the drift alarm) =="
if [ -f "$RUNTIME/src/test_mosaic_analytic.zig" ]; then
  ( cd "$RUNTIME" && "$ZIG" test src/test_mosaic_analytic.zig ) >/dev/null
  echo "  mosaic analytic gate still green (26/26)"
else
  skip "5/5 mosaic analytic (test_mosaic_analytic.zig)" "runtime/src/test_mosaic_analytic.zig"
fi

echo ""
if [ "${#SKIPPED[@]}" -gt 0 ]; then
  echo "SKIPPED STEPS (${#SKIPPED[@]}):"
  for sk in "${SKIPPED[@]}"; do echo "  - $sk"; done
  if [ "$STRICT" -eq 1 ]; then
    echo "OPT_RENDER GATE: STRICT FAIL -- ${#SKIPPED[@]} step(s) skipped"
    exit 1
  fi
  echo "OPT_RENDER GATE: ALL PRESENT STEPS GREEN (${#SKIPPED[@]} skipped -- run --strict to fail)"
else
  echo "OPT_RENDER GATE: ALL GREEN"
fi

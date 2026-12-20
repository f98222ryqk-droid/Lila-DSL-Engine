#!/usr/bin/env bash
# scripts/test_time_travel.sh — Slice 4 live inspector + time-travel gate.
#
# Proves:
#   1. Static wiring: timeline ring constants, panel/status/overlay/read-only
#      selectors, docs/TIME_TRAVEL.md ring layout/memory/determinism sections.
#   2. Fresh web/editor_kit.libyte matches a fresh build of demo/editor_kit.lila.
#   3. Node proofs with real numbers: (a) pause/step hash, (b) scrub 40/back
#      100, (c) 64-frame ring drop/bound, (d) paused edit + undo after resume,
#      (e) overlay 0 hashed bytes changed.
#   4. Size pins: shared engine Wasm, editor cart, no-editor tiny cart.
#   5. Anti-vacuous: --sabotage corrupts a scrubbed byte, prints the sabotage
#      line first, fails proof (b), and exits non-zero.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
TMP="${LILA_GATE_TMP:-$(mktemp -d)}"
mkdir -p "$TMP"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC" >&2; exit 2; }
[ -x "$ROOT/runtime/runner" ] || { echo "error: no runner at $ROOT/runtime/runner" >&2; exit 2; }
command -v node >/dev/null || { echo "error: node not found" >&2; exit 2; }

echo "== [1] static time-travel wiring and docs"
for f in runtime/src/timeline.zig docs/TIME_TRAVEL.md scripts/time_travel_test.mjs \
         web/editor_app.html web/editor_host.js web/editor_kit.libyte; do
    if [ -s "$ROOT/$f" ]; then ok "$f exists"; else bad "$f missing or empty"; fi
done

if grep -q 'pub const RING: u32 = 64;' "$ROOT/runtime/src/timeline.zig" \
    && grep -q 'pub const POOL_BYTES: u32 = 8 \* 1024;' "$ROOT/runtime/src/timeline.zig" \
    && grep -q 'pub const SPARSE_BYTES: u32 = 5 \* 1024;' "$ROOT/runtime/src/timeline.zig" \
    && grep -q '@sizeOf(Storage) > MAX_BUDGET' "$ROOT/runtime/src/timeline.zig" \
    && grep -q 'live_f: u32' "$ROOT/runtime/src/timeline.zig"; then
    ok "timeline.zig has fixed 64 slots, 8 KiB pool, 2x5 KiB shadows, compile-time 1% budget check, separate live frame"
else
    bad "timeline ring constants/budget/live-frame wiring missing"
fi

if grep -q 'pub fn pausedTick()' "$ROOT/runtime/src/engine.zig" \
    && grep -q 'pub fn drawOnlyTick()' "$ROOT/runtime/src/engine.zig" \
    && grep -q 'timeline.captureFrame' "$ROOT/runtime/src/wasm.zig" \
    && grep -q 'export fn lila_timetravel_scrub' "$ROOT/runtime/src/wasm.zig" \
    && grep -q '148 => return if (timeline.overlayOn())' "$ROOT/runtime/src/ui_controls.zig" \
    && grep -q 'sel == 148' "$ROOT/runtime/src/ui_controls.zig"; then
    ok "engine paused/draw-only ticks, Wasm time-travel exports, and selector 148 int return are wired"
else
    bad "engine/wasm/ui_controls time-travel wiring missing"
fi

if grep -q 'dom_ui_tt_overlay_on' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'fn draw_overlay(n: SceneNode)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'fn wire_box(n: SceneNode, sc: fixed, kind: u8)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'call wire_box(n, 4.0, 0);' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'call wire_box(n, 3.2, 1);' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'fn update_status()' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'dom_ui_tt_depth()' "$ROOT/demo/editor_kit.lila"; then
    ok "editor_kit draws collider/hitbox wire boxes via drawq and writes frame/depth status"
else
    bad "editor_kit overlay/status wiring missing"
fi

if grep -q 'boxes.clamp(128, 256)' "$ROOT/compiler/src/scene_format.rs" \
    && grep -q 'prim box boxes (128);' "$ROOT/demo/scene_hand.lila" \
    && grep -q 'max_prims: 144;' "$ROOT/demo/scene_hand.lila"; then
    ok "scene render manifest raises box cap to 128 (scene_hand synced) for the overlay rows"
else
    bad "scene manifest box cap not raised/synced"
fi

if grep -q 'lila_timetravel_enable' "$ROOT/web/editor_app.html" \
    && grep -q 'lila_timetravel_step' "$ROOT/web/editor_host.js" \
    && grep -q 'lila_timetravel_overlay' "$ROOT/web/editor_host.js" \
    && grep -q 'isReadOnly' "$ROOT/web/ui_host.js" \
    && grep -q 'isReadOnly' "$ROOT/web/editor_host.js" \
    && grep -q 'id="tt-range"' "$ROOT/web/editor_app.html" \
    && grep -q 'id="tt-status"' "$ROOT/web/editor_app.html"; then
    ok "editor host/app expose pause/step/scrub/overlay controls and read-only gating"
else
    bad "editor host/app time-travel controls missing"
fi

if grep -q '64 slots' "$ROOT/docs/TIME_TRAVEL.md" \
    && grep -q '18,944 B' "$ROOT/docs/TIME_TRAVEL.md" \
    && grep -q '0.90% of the 2 MiB' "$ROOT/docs/TIME_TRAVEL.md" \
    && grep -q 'old u8, new u8' "$ROOT/docs/TIME_TRAVEL.md" \
    && grep -q 'Determinism guarantees' "$ROOT/docs/TIME_TRAVEL.md" \
    && grep -q 'rebase' "$ROOT/docs/TIME_TRAVEL.md"; then
    ok "docs/TIME_TRAVEL.md documents ring layout, 18,944 B memory cost, and determinism guarantees"
else
    bad "docs/TIME_TRAVEL.md missing required sections"
fi

if node --check "$ROOT/web/editor_host.js" \
    && node --check "$ROOT/web/ui_host.js" \
    && node --check "$ROOT/scripts/time_travel_test.mjs"; then
    ok "web/editor_host.js, web/ui_host.js and scripts/time_travel_test.mjs parse in Node"
else
    bad "Node syntax error in host or time-travel test"
fi

echo "== [2] fresh engine cart matches web/editor_kit.libyte"
"$LILAC" build "$ROOT/demo/editor_kit.lila" -o "$TMP/editor_kit.libyte" >"$TMP/build.log" 2>&1 || {
    echo "FAIL: build demo/editor_kit.lila"; tail -15 "$TMP/build.log"; exit 2; }
if cmp -s "$TMP/editor_kit.libyte" "$ROOT/web/editor_kit.libyte"; then
    ok "shipped web/editor_kit.libyte matches freshly built demo ($(stat -c '%s' "$ROOT/web/editor_kit.libyte") B)"
else
    bad "web/editor_kit.libyte is stale vs demo/editor_kit.lila"
fi

echo "== [3] Node time-travel proofs (five proven numbers)"
node "$ROOT/scripts/time_travel_test.mjs" \
    --wasm "$ROOT/web/lila.wasm" \
    --cart "$ROOT/web/editor_kit.libyte" >"$TMP/tt.log" 2>&1
TT_RC=$?
cat "$TMP/tt.log"
if [ "$TT_RC" -eq 0 ] \
    && grep -q 'time-travel checks: 5 passed / 0 failed' "$TMP/tt.log" \
    && grep -q 'PASS: (a) 100 straight frames vs 100 with pause/step give the same state hash' "$TMP/tt.log" \
    && grep -q 'PASS: (b) scrub to 40 and back to 100' "$TMP/tt.log" \
    && grep -q 'PASS: (c) 64-frame ring is full at 63' "$TMP/tt.log" \
    && grep -q 'PASS: (d) paused inspector edit reaches live on resume' "$TMP/tt.log" \
    && grep -q 'PASS: (e) overlay toggle changes 0 bytes of hashed state' "$TMP/tt.log"; then
    ok "time-travel Node checks passed 5/0 and all five required proofs are present"
    echo "  proven numbers:"
    grep -E 'PASS: \((a|b|c|d|e)\)' "$TMP/tt.log" | sed 's/^PASS: /    /'
else
    bad "time-travel Node checks failed (rc=$TT_RC)"
fi

echo "== [4] size pins and editor isolation"
WASM_BYTES="$(stat -c '%s' "$ROOT/web/lila.wasm")"
WASM_SHA="$(sha256sum "$ROOT/web/lila.wasm" | awk '{print $1}')"
CART_BYTES="$(stat -c '%s' "$ROOT/web/editor_kit.libyte")"
cat > "$TMP/tiny.lila" <<'LILA'
game { title: "TINY"  width: 64  height: 64  wrap: false capacity { entities: 16 } }
fn init() { }
fn update() { }
fn draw() { }
LILA
"$LILAC" build "$TMP/tiny.lila" -o "$TMP/tiny.libyte" >/dev/null 2>&1
TINY_BYTES="$(stat -c '%s' "$TMP/tiny.libyte" 2>/dev/null || echo 0)"
echo "  engine Wasm: web/lila.wasm $WASM_BYTES B sha256 $WASM_SHA"
echo "  editor cart: web/editor_kit.libyte $CART_BYTES B"
echo "  no-editor game: tiny cart $TINY_BYTES B + the same engine Wasm $WASM_BYTES B (editor adds 0 B to the engine)"
if [ "$WASM_BYTES" = "1075943" ] \
    && [ "$WASM_SHA" = "66a929e93b077313912eca9be1d883e7564bec0926773666764a4c1d3b64b7c3" ] \
    && [ "$CART_BYTES" = "12442" ] \
    && cmp -s "$ROOT/web/lila.wasm" "$ROOT/runtime/wasm.wasm" \
    && [ "$TINY_BYTES" = "108" ] \
    && ! grep -a -q 'saved by editor_kit' "$TMP/tiny.libyte"; then
    ok "engine Wasm $WASM_BYTES B ($WASM_SHA), editor cart $CART_BYTES B, tiny no-editor cart $TINY_BYTES B"
else
    bad "size pin failed (wasm=$WASM_BYTES sha=$WASM_SHA cart=$CART_BYTES tiny=$TINY_BYTES)"
fi

echo "== [5] anti-vacuous: deliberate scrub corruption must land first and fail"
node "$ROOT/scripts/time_travel_test.mjs" \
    --wasm "$ROOT/web/lila.wasm" \
    --cart "$ROOT/web/editor_kit.libyte" \
    --sabotage >"$TMP/sabotage.log" 2>&1
SAB_RC=$?
SAB_FIRST="$(head -n 1 "$TMP/sabotage.log")"
if [ "$SAB_FIRST" = "SABOTAGE time-travel landed" ] \
    && grep -q 'FAIL: (b) scrub to 40 and back to 100' "$TMP/sabotage.log" \
    && [ "$SAB_RC" -ne 0 ]; then
    ok "sabotage landed first ('$SAB_FIRST'), broke the scrub proof and exited $SAB_RC"
else
    bad "sabotage did not land first / did not fail (first='$SAB_FIRST' rc=$SAB_RC)"; cat "$TMP/sabotage.log"
fi

echo
echo "TIME-TRAVEL GATE: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

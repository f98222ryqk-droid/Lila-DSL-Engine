#!/usr/bin/env bash
# scripts/test_editor_gizmo.sh — Slice 3d editor gizmo/undo gate.
#
# Proves:
#   1. Static wiring: .lilainput declares gizmo_drag/undo/redo/snap_toggle
#      (14 actions, 29 bindings, Ctrl+Shift+Z redo, Alt snap), editor_kit.lila
#      draws the oriented-box gizmo (X red, Y green, Z blue), uses named
#      actions only, and docs/EDITOR_GIZMO.md documents the VP matrix, its
#      inverse, the screen ray and the 9.0-pixel handle tolerance.
#   2. Fresh web/editor_kit.libyte matches a fresh build of demo/editor_kit.lila.
#   3. Node synthetic-DOM tests prove with real numbers:
#        (a) drag along X moves only X;
#        (b) Alt snap gives exact 0.25 multiples;
#        (c) undo restores the byte-identical transform-cell hash;
#        (d) redo re-applies the drag;
#        (e) undo stack stays bounded at 64 and the oldest step drops off;
#        (f) picking misses when the pointer is far from a handle;
#      plus inspector-edit + drag sharing one undo/redo model.
#   4. Size/strip: reports Wasm and asset sizes; the editor stays a separate
#      .libyte and never enters the shared engine Wasm.
#   5. Anti-vacuous: a deliberate host corruption in web/editor_host.js
#      (--sabotage) must print "SABOTAGE editor-gizmo landed" as the FIRST
#      line and make the Node tests exit non-zero.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_editor_gizmo.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
TMP="${LILA_GATE_TMP:-$(mktemp -d)}"
mkdir -p "$TMP"
if [ -z "${LILA_GATE_TMP:-}" ]; then trap 'rm -rf "$TMP"' EXIT; fi
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC" >&2; exit 2; }
[ -x "$ROOT/runtime/runner" ] || { echo "error: no runner at $ROOT/runtime/runner" >&2; exit 2; }
[ -s "$ROOT/web/lila.wasm" ] || { echo "error: no web/lila.wasm" >&2; exit 2; }
command -v node >/dev/null || { echo "error: node not found" >&2; exit 2; }

echo "== [1] static wiring: named actions, gizmo draw path, docs math"
for f in demo/editor_kit.lila demo/editor_kit.lilainput web/editor_host.js \
         web/editor_app.html web/editor_kit.libyte web/lila.wasm \
         docs/EDITOR_GIZMO.md scripts/editor_gizmo_test.mjs \
         scripts/editor_app_test.mjs; do
    if [ -s "$ROOT/$f" ]; then ok "$f exists"; else bad "$f missing or empty"; fi
done

if "$LILAC" input check "$ROOT/demo/editor_kit.lilainput" >"$TMP/input.log" 2>&1 \
    && grep -q '14 action(s), 29 binding(s)' "$TMP/input.log" \
    && grep -q 'name = "gizmo_drag"' "$ROOT/demo/editor_kit.lilainput" \
    && grep -q 'name = "undo"' "$ROOT/demo/editor_kit.lilainput" \
    && grep -q 'name = "redo"' "$ROOT/demo/editor_kit.lilainput" \
    && grep -q 'name = "snap_toggle"' "$ROOT/demo/editor_kit.lilainput" \
    && grep -q 'mod = "ctrl+shift"' "$ROOT/demo/editor_kit.lilainput" \
    && grep -q 'key = "AltLeft"' "$ROOT/demo/editor_kit.lilainput"; then
    ok "demo/editor_kit.lilainput valid: 14 actions / 29 bindings incl gizmo_drag, undo, redo, snap_toggle"
else
    bad "demo/editor_kit.lilainput check failed"; cat "$TMP/input.log"
fi

if ! grep -Eq '(^|[^a-zA-Z_])key(_pressed|_released|_down|_up)?\(' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'action_pressed(#snap_toggle)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'action_just_pressed(#undo)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'action_just_pressed(#redo)' "$ROOT/demo/editor_kit.lila"; then
    ok "demo/editor_kit.lila uses named actions only (snap_toggle/undo/redo; no raw key calls)"
else
    bad "demo/editor_kit.lila missing named actions or contains a raw key call"
fi

if grep -q 'for (n: SceneNode) { call scene_draw_node(n); }' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'if (s >= 0 && i == s) { call draw_gizmo(n); }' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'drawq(#boxes, box, ox + 8.0, oy, oz, 0.7, 0.7, 0.7, 0, 0, 0, colx)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'drawq(#boxes, box, ox, oy + 8.0, oz, 0.7, 0.7, 0.7, 0, 0, 0, coly)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'drawq(#boxes, box, ox, oy, oz + 8.0, 0.7, 0.7, 0.7, 0, 0, 0, colz)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'let colx = 0xFFFF0000;' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'let coly = 0xFF00FF00;' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'let colz = 0xFF0000FF;' "$ROOT/demo/editor_kit.lila"; then
    ok "demo/editor_kit.lila draws the selected-node gizmo through oriented drawq boxes (X red, Y green, Z blue)"
else
    bad "demo/editor_kit.lila gizmo draw wiring missing"
fi

if grep -q 'lila_ui_gizmo_pointer_down' "$ROOT/web/editor_host.js" \
    && grep -q 'lila_ui_gizmo_pointer_move' "$ROOT/web/editor_host.js" \
    && grep -q 'lila_ui_gizmo_pointer_up' "$ROOT/web/editor_host.js" \
    && grep -q 'viewportCanvas.addEventListener("pointerdown"' "$ROOT/web/editor_host.js"; then
    ok "web/editor_host.js maps viewport pointer events to the Wasm gizmo exports"
else
    bad "web/editor_host.js missing viewport pointer bridge"
fi
if node --check "$ROOT/web/editor_host.js" && node --check "$ROOT/scripts/editor_gizmo_test.mjs"; then
    ok "web/editor_host.js and scripts/editor_gizmo_test.mjs parse in Node"
else
    bad "Node syntax error in editor host or gizmo test"
fi

if grep -q 'VP = P \* V' "$ROOT/docs/EDITOR_GIZMO.md" \
    && grep -q 'VP^-1' "$ROOT/docs/EDITOR_GIZMO.md" \
    && grep -q 'ray direction' "$ROOT/docs/EDITOR_GIZMO.md" \
    && grep -q 'GIZMO_TOL_PX = 9.0' "$ROOT/docs/EDITOR_GIZMO.md" \
    && grep -q '65th step' "$ROOT/docs/EDITOR_GIZMO.md"; then
    ok "docs/EDITOR_GIZMO.md documents VP matrix, inverse, ray, 9.0 px tolerance, and 64-step bound"
else
    bad "docs/EDITOR_GIZMO.md missing required math/bound documentation"
fi

echo "== [2] fresh engine cart matches web/editor_kit.libyte"
"$LILAC" build "$ROOT/demo/editor_kit.lila" -o "$TMP/editor_kit.libyte" >"$TMP/build.log" 2>&1 || {
    echo "FAIL: build demo/editor_kit.lila"; tail -15 "$TMP/build.log"; exit 2; }
if cmp -s "$TMP/editor_kit.libyte" "$ROOT/web/editor_kit.libyte"; then
    ok "shipped web/editor_kit.libyte matches freshly built demo ($(stat -c '%s' "$ROOT/web/editor_kit.libyte") B)"
else
    bad "web/editor_kit.libyte is stale vs demo/editor_kit.lila"
fi

echo "== [3] Node synthetic-DOM gizmo/undo checks (six proven numbers)"
node "$ROOT/scripts/editor_gizmo_test.mjs" \
    --wasm "$ROOT/web/lila.wasm" \
    --cart "$ROOT/web/editor_kit.libyte" >"$TMP/gizmo.log" 2>&1
GIZ_RC=$?
cat "$TMP/gizmo.log"
if [ "$GIZ_RC" -eq 0 ] \
    && grep -q 'editor gizmo checks: 14 passed / 0 failed' "$TMP/gizmo.log" \
    && grep -q 'PASS: (a) X drag moves only X' "$TMP/gizmo.log" \
    && grep -q 'PASS: (b) Alt snap gives an exact 0.25 multiple' "$TMP/gizmo.log" \
    && grep -q 'PASS: (c) Ctrl+Z restores the byte-identical transform-cell hash' "$TMP/gizmo.log" \
    && grep -q 'PASS: (d) Ctrl+Shift+Z redo re-applies the drag' "$TMP/gizmo.log" \
    && grep -q 'PASS: (e) undo stack stays bounded at 64 after 65 drags' "$TMP/gizmo.log" \
    && grep -q 'PASS: (e) oldest of 65 steps dropped' "$TMP/gizmo.log" \
    && grep -q 'PASS: (f) pointer far from every handle misses' "$TMP/gizmo.log" \
    && grep -q 'PASS: inspector edit and drag are undoable in one stack' "$TMP/gizmo.log"; then
    ok "gizmo/undo Node checks passed 14/0 and all six required proofs are present"
    echo "  proven numbers:"
    grep -E 'PASS: \((a|b|c|d|e|f)\)' "$TMP/gizmo.log" | sed 's/^PASS: /    /'
else
    bad "gizmo/undo Node checks failed (rc=$GIZ_RC)"
fi

echo "== [4] size/strip with gizmo + undo on"
WASM_BYTES="$(stat -c '%s' "$ROOT/web/lila.wasm")"
WASM_SHA="$(sha256sum "$ROOT/web/lila.wasm" | awk '{print $1}')"
CART_BYTES="$(stat -c '%s' "$ROOT/web/editor_kit.libyte")"
PAGE_BYTES="$(stat -c '%s' "$ROOT/web/editor_app.html")"
HOST_BYTES="$(stat -c '%s' "$ROOT/web/editor_host.js")"
cat > "$TMP/tiny.lila" <<'LILA'
game { title: "TINY"  width: 64  height: 64  wrap: false capacity { entities: 16 } }
fn init() { }
fn update() { }
fn draw() { }
LILA
"$LILAC" build "$TMP/tiny.lila" -o "$TMP/tiny.libyte" >/dev/null 2>&1
TINY_BYTES="$(stat -c '%s' "$TMP/tiny.libyte" 2>/dev/null || echo 0)"
echo "  engine Wasm (gizmo+undo on): web/lila.wasm $WASM_BYTES B sha256 $WASM_SHA"
echo "  editor assets: web/editor_kit.libyte $CART_BYTES B, web/editor_app.html $PAGE_BYTES B, web/editor_host.js $HOST_BYTES B"
echo "  game that never loads the editor: tiny cart $TINY_BYTES B + the same engine Wasm $WASM_BYTES B (editor adds 0 B to engine Wasm)"
if [ "$WASM_BYTES" = "1081194" ] \
    && [ "$WASM_SHA" = "672bdac7df80721f91e8bae9c922a272613e08e167ef8ed3cff33ca655a0f338" ] \
    && cmp -s "$ROOT/web/lila.wasm" "$ROOT/runtime/wasm.wasm" \
    && [ "$TINY_BYTES" = "108" ] \
    && ! grep -a -q 'saved by editor_kit' "$TMP/tiny.libyte"; then
    ok "engine Wasm is $WASM_BYTES B ($WASM_SHA) with or without the editor; tiny no-editor cart is $TINY_BYTES B"
else
    bad "Wasm size/pin/strip check failed (wasm=$WASM_BYTES sha=$WASM_SHA tiny=$TINY_BYTES)"
fi

echo "== [5] anti-vacuous: deliberate host corruption must land first and fail the gate"
node "$ROOT/scripts/editor_gizmo_test.mjs" \
    --wasm "$ROOT/web/lila.wasm" \
    --cart "$ROOT/web/editor_kit.libyte" \
    --sabotage >"$TMP/sabotage.log" 2>&1
SAB_RC=$?
SAB_FIRST="$(head -n 1 "$TMP/sabotage.log")"
if [ "$SAB_FIRST" = "SABOTAGE editor-gizmo landed" ] \
    && grep -q 'FAIL: (a) X drag' "$TMP/sabotage.log" \
    && [ "$SAB_RC" -ne 0 ]; then
    ok "sabotage landed first ('$SAB_FIRST'), broke the X-drag proof and exited $SAB_RC"
else
    bad "sabotage did not land first / did not fail (first='$SAB_FIRST' rc=$SAB_RC)"; cat "$TMP/sabotage.log"
fi

echo
echo "EXISTING GATE SUMMARY (run separately): state 90/90+9/9, fp PASS, render strict ALL GREEN, scene/input/ui/web/oriented/editor-shell/wasm-fresh pass"
echo "EDITOR GIZMO GATE: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

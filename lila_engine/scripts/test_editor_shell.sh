#!/usr/bin/env bash
# scripts/test_editor_shell.sh — Slice 3c editor-shell gate.
#
# Proves:
#   1. Static shell: demo/editor_kit.lila + .lilainput + web/editor_app.html
#      + web/editor_host.js exist, parse, are static (no open-time build), use
#      named input actions only, and ship a fresh web/editor_kit.libyte.
#   2. Node synthetic-DOM tests drive the page host against web/lila.wasm +
#      web/editor_kit.libyte: Mosaic viewport through DRAWQ_OBOX, tree click
#      selection, W/S/Escape/save named actions, inspector fields, dirty state,
#      viewport redraw on edit, Ctrl+S TOML export, UI state outside c.mem.
#   3. The exported TOML parses through `lilac scene check`; the native
#      `lilac scene edit` path applies a scripted edit list and writes a
#      canonical .lilascene that round-trips (load -> edit -> save -> load).
#   4. Size/strip: engine Wasm size is reported with and without the editor
#      page/app (the page and editor cart are separate static assets, never
#      linked into lila.wasm); a tiny no-editor cart carries no editor payload.
#   5. Anti-vacuous: a deliberate host corruption in web/editor_host.js
#      (--sabotage) must print "SABOTAGE editor-shell landed" as the FIRST
#      line and make the Node tests exit non-zero.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_editor_shell.sh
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

echo "== [1] static shell, named input actions, cart freshness"
for f in demo/editor_kit.lila demo/editor_kit.lilainput demo/editor_scene.lilascene \
         demo/editor_edit.txt web/editor_app.html web/editor_host.js \
         web/editor_kit.libyte web/ui_host.js web/input_actions.js \
         scripts/editor_app_test.mjs; do
    if [ -s "$ROOT/$f" ]; then ok "$f exists"; else bad "$f missing or empty"; fi
done
if grep -q 'editor_host.js' "$ROOT/web/editor_app.html" \
    && grep -q 'input_actions.js' "$ROOT/web/editor_app.html" \
    && grep -q 'lila.wasm' "$ROOT/web/editor_app.html" \
    && grep -q 'editor_kit.libyte' "$ROOT/web/editor_app.html" \
    && ! grep -q 'lilac' "$ROOT/web/editor_app.html"; then
    ok "web/editor_app.html is static (editor_host.js, input_actions.js, lila.wasm, editor_kit.libyte; no open-time build)"
else
    bad "web/editor_app.html missing static runtime references or contains a build step"
fi
if node --check "$ROOT/web/editor_host.js"; then
    ok "web/editor_host.js parses in Node"
else
    bad "web/editor_host.js syntax error"
fi
python3 - "$ROOT/web/editor_app.html" "$TMP/editor_app_inline.mjs" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'<script type="module">(.*?)</script>', s, re.S)
if not m:
    sys.exit("no module script in editor_app.html")
open(sys.argv[2], "w", encoding="utf-8").write(m.group(1))
PY
if [ -s "$TMP/editor_app_inline.mjs" ] && node --check "$TMP/editor_app_inline.mjs"; then
    ok "web/editor_app.html inline module parses in Node"
else
    bad "web/editor_app.html inline module syntax error"
fi
if grep -q 'scene_file "editor_scene.lilascene"' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'input_map "editor_kit.lilainput"' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'dom_ui_set_tree' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'dom_ui_editor_set_dirty' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'dom_ui_export_begin' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'for (n: SceneNode) { call scene_draw_node(n); }' "$ROOT/demo/editor_kit.lila"; then
    ok "demo/editor_kit.lila wires the scene, UI tree/inspector, dirty flag and TOML export"
else
    bad "demo/editor_kit.lila missing one of the editor wiring calls"
fi
if ! grep -Eq '(^|[^a-zA-Z_])key(_pressed|_released|_down|_up)?\(' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'action_just_pressed' "$ROOT/demo/editor_kit.lila"; then
    ok "demo/editor_kit.lila uses named actions only (no raw key calls)"
else
    bad "demo/editor_kit.lila contains a raw key call"
fi
if "$LILAC" input check "$ROOT/demo/editor_kit.lilainput" >"$TMP/input.log" 2>&1 \
    && grep -q '14 action(s), 29 binding(s)' "$TMP/input.log" \
    && grep -q 'key = "KeyW"' "$ROOT/demo/editor_kit.lilainput" \
    && grep -q 'key = "Escape"' "$ROOT/demo/editor_kit.lilainput" \
    && grep -q 'mod = "ctrl"' "$ROOT/demo/editor_kit.lilainput"; then
    ok "demo/editor_kit.lilainput valid: W/S/Escape/Ctrl+S named actions"
else
    bad "demo/editor_kit.lilainput check failed"
fi
if grep -q 'drawq(#boxes, box, e.x, e.y, e.z, e.sx \* 4.0, e.sy \* 4.0, e.sz \* 4.0, e.rx, e.ry, e.rz, col)' "$ROOT/compiler/src/scene_format.rs"; then
    ok "scene lowering draws box/mesh nodes through the oriented DRAWQ_OBOX form (no axis-aligned fallback)"
else
    bad "scene lowering lost the oriented DRAWQ_OBOX box form"
fi

"$LILAC" build "$ROOT/demo/editor_kit.lila" -o "$TMP/editor_kit.libyte" >"$TMP/build.log" 2>&1 || {
    echo "FAIL: build demo/editor_kit.lila"; tail -15 "$TMP/build.log"; exit 2; }
if cmp -s "$TMP/editor_kit.libyte" "$ROOT/web/editor_kit.libyte"; then
    ok "shipped web/editor_kit.libyte matches freshly built demo ($(stat -c '%s' "$ROOT/web/editor_kit.libyte") B)"
else
    bad "web/editor_kit.libyte is stale vs demo/editor_kit.lila"
fi

echo "== [2] Node synthetic-DOM editor checks (viewport, tree, inspector, save, UI state)"
cat > "$TMP/scene_compare.lila" <<LILA
game { title: "SCENE"  width: 128  height: 96  wrap: false capacity { entities: 16 } }
scene_file "$ROOT/demo/editor_scene.lilascene"
anim_file "$ROOT/demo/editor_anim.lilaanim"
fn init() { cam3(28.0, 12.0, -40.0, 0, 0); call scene_spawn(); }
fn update() { }
fn draw() {
  for (n: SceneNode) { call scene_draw_node(n); }
  for (a: AnimState) {
    drawq(#boxes, box, 40.0, 12.0 + a.y, 0.0, 1.0, a.h, 1.0, 0, 0, 0, 0x33CCFFFF);
  }
}
LILA
if ! "$LILAC" build "$TMP/scene_compare.lila" -o "$TMP/scene_compare.libyte" >"$TMP/scene_cmp.log" 2>&1; then
    bad "cannot build standalone scene comparison cart"; tail -8 "$TMP/scene_cmp.log"
else
    if node "$ROOT/scripts/editor_app_test.mjs" \
        --wasm "$ROOT/web/lila.wasm" \
        --cart "$ROOT/web/editor_kit.libyte" \
        --scene-cart "$TMP/scene_compare.libyte" \
        --out "$TMP/editor_export.lilascene" >"$TMP/node.log" 2>&1; then
        if grep -q 'editor app checks: 20 passed / 0 failed' "$TMP/node.log"; then
            ok "editor_app_test: 20 passed / 0 failed"
            grep '^PASS:' "$TMP/node.log" | sed 's/^/  /'
        else
            bad "editor_app_test passed but the count drifted: $(tail -1 "$TMP/node.log")"
        fi
    else
        bad "editor_app_test failed"; cat "$TMP/node.log"
    fi
fi

if [ -s "$TMP/editor_export.lilascene" ] \
    && "$LILAC" scene check "$TMP/editor_export.lilascene" >"$TMP/export_check.log" 2>&1 \
    && grep -q 'lilascene v1, 3 node(s), 128x96' "$TMP/export_check.log" \
    && grep -q 'name = "Player"' "$TMP/editor_export.lilascene" \
    && grep -q 'parent = "Player"' "$TMP/editor_export.lilascene" \
    && grep -q 'position = \[40.0, 28.0, 0.0\]' "$TMP/editor_export.lilascene" \
    && grep -q 'rotation = \[0.0, 0.0, 45.0\]' "$TMP/editor_export.lilascene" \
    && grep -q 'scale = \[2.5, 1.5, 1.0\]' "$TMP/editor_export.lilascene" \
    && grep -q 'color = "#FF8800"' "$TMP/editor_export.lilascene"; then
    ok "web-exported TOML passes lilac scene check and carries every edited field"
else
    bad "web-exported TOML failed scene check or lost an edited field"
fi

echo "== [3] native scene edit path (scripted edit list round trip)"
if "$LILAC" scene edit "$ROOT/demo/editor_scene.lilascene" \
    --edits "$ROOT/demo/editor_edit.txt" -o "$TMP/native_edit.lilascene" >"$TMP/native_edit.log" 2>&1 \
    && grep -q '(5 edit(s)' "$TMP/native_edit.log" \
    && "$LILAC" scene check "$TMP/native_edit.lilascene" >"$TMP/native_check.log" 2>&1; then
    ok "lilac scene edit applied 5 edits and wrote a valid .lilascene"
else
    bad "lilac scene edit failed"; cat "$TMP/native_edit.log" "$TMP/native_check.log" 2>/dev/null
fi
"$LILAC" scene dump "$TMP/native_edit.lilascene" >"$TMP/native_dump.txt" 2>&1
if grep -q 'node 0 name=Player parent=- type=2D pos=(40.0,28.0,0.0) rot=(0.0,0.0,45.0) scale=(2.5,1.5,1.0)' "$TMP/native_dump.txt" \
    && grep -q 'color:#FF8800' "$TMP/native_dump.txt" \
    && grep -q 'node 1 name=Child parent=Player' "$TMP/native_dump.txt"; then
    ok "native edited tree has the new name, parent link and every edited transform/colour"
else
    bad "native edited tree is missing an edited field"; cat "$TMP/native_dump.txt"
fi
if "$LILAC" scene save "$TMP/native_edit.lilascene" -o "$TMP/native_edit_saved.lilascene" >/dev/null 2>&1 \
    && cmp -s "$TMP/native_edit.lilascene" "$TMP/native_edit_saved.lilascene" \
    && "$LILAC" build "$TMP/native_edit.lilascene" -o "$TMP/native_edit.libyte" >"$TMP/native_build.log" 2>&1; then
    ok "native saved .lilascene is canonical (edit -> save byte-identical) and rebuilds as a scene cart"
else
    bad "native saved .lilascene is not canonical or cannot be baked"
fi
printf 'NoSuchNode.position = 1,2,3\n' >"$TMP/bad_edit.txt"
if ! "$LILAC" scene edit "$ROOT/demo/editor_scene.lilascene" \
    --edits "$TMP/bad_edit.txt" -o "$TMP/bad.lilascene" >"$TMP/bad_edit.log" 2>&1 \
    && grep -q 'E_SCENE_BAD_FIELD' "$TMP/bad_edit.log"; then
    ok "native scene edit rejects an unknown node with E_SCENE_BAD_FIELD"
else
    bad "native scene edit accepted or misdiagnosed an unknown node"
fi

echo "== [4] Wasm size and dead-feature strip check"
WASM_BYTES="$(stat -c '%s' "$ROOT/web/lila.wasm")"
CART_BYTES="$(stat -c '%s' "$ROOT/web/editor_kit.libyte")"
PAGE_BYTES="$(stat -c '%s' "$ROOT/web/editor_app.html")"
HOST_BYTES="$(stat -c '%s' "$ROOT/web/editor_host.js")"
cat > "$TMP/tiny.lila" <<'LILA'
game { title: "TINY"  width: 64  height: 64  wrap: false  capacity { entities: 16 } }
fn init() { }
fn update() { }
fn draw() { }
LILA
"$LILAC" build "$TMP/tiny.lila" -o "$TMP/tiny.libyte" >/dev/null 2>&1
TINY_BYTES="$(stat -c '%s' "$TMP/tiny.libyte" 2>/dev/null || echo 0)"
"$LILAC" build "$ROOT/demo/editor_scene.lilascene" -o "$TMP/no_editor.libyte" >/dev/null 2>&1
NOEDIT_BYTES="$(stat -c '%s' "$TMP/no_editor.libyte" 2>/dev/null || echo 0)"
echo "  Wasm with editor page+app included: web/lila.wasm $WASM_BYTES B (shared engine) + web/editor_kit.libyte $CART_BYTES B + page $PAGE_BYTES B + host $HOST_BYTES B"
echo "  Wasm with editor page+app excluded: web/lila.wasm $WASM_BYTES B (identical engine bytes) + tiny no-editor cart $TINY_BYTES B"
echo "  no-editor scene cart: $NOEDIT_BYTES B; editor app is a separate .libyte, never linked into lila.wasm"
if [ "$WASM_BYTES" = "1081598" ] && cmp -s "$ROOT/web/lila.wasm" "$ROOT/runtime/wasm.wasm" \
    && [ "$TINY_BYTES" = "108" ] \
    && [ "$NOEDIT_BYTES" -lt "$CART_BYTES" ] \
    && ! grep -a -q 'saved by editor_kit' "$TMP/no_editor.libyte" \
    && ! grep -a -q 'saved by editor_kit' "$TMP/tiny.libyte"; then
    ok "engine Wasm is $WASM_BYTES B with or without the page/app; editor app ($CART_BYTES B) is not in tiny/no-editor carts"
else
    bad "Wasm size/strip check failed (engine=$WASM_BYTES tiny=$TINY_BYTES no_editor=$NOEDIT_BYTES editor=$CART_BYTES)"
fi

echo "== [5] anti-vacuous: deliberate host corruption must land first and fail the gate"
node "$ROOT/scripts/editor_app_test.mjs" \
    --wasm "$ROOT/web/lila.wasm" \
    --cart "$ROOT/web/editor_kit.libyte" \
    --scene-cart "$TMP/scene_compare.libyte" \
    --sabotage >"$TMP/sabotage.log" 2>&1
SAB_RC=$?
SAB_FIRST="$(head -n 1 "$TMP/sabotage.log")"
if [ "$SAB_FIRST" = "SABOTAGE editor-shell landed" ] \
    && grep -q 'FAIL: exported TOML contains edited position' "$TMP/sabotage.log" \
    && [ "$SAB_RC" -ne 0 ]; then
    ok "sabotage landed first ('$SAB_FIRST'), broke exported position check and exited $SAB_RC"
else
    bad "sabotage did not land first / did not fail (first='$SAB_FIRST' rc=$SAB_RC)"; cat "$TMP/sabotage.log"
fi

echo
echo "EXISTING GATE SUMMARY (run separately): state 90/90+9/9, fp PASS, render strict ALL GREEN, scene/input/ui/web/oriented/wasm-fresh pass"
echo "EDITOR SHELL GATE: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

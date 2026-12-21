#!/usr/bin/env bash
# scripts/test_dev_reload.sh — Slice 5 dev fast-reload + live material/WGSL gate.
#
# Proves:
#   1. Static wiring/docs: compiler --dev + wgsl verbs, named naga errors,
#      web/dev_reload.js, editor_host reload/material bridge, editor panel
#      controls, and docs/DEV_RELOAD.md (including the soul report section).
#   2. WGSL CLI path: valid shader validated with a reported compile time;
#      broken shader rejected with E_WGSL_PARSE and -o last-good untouched.
#   3. Node harness with real numbers:
#      (a) one-file .lila change reloads new visible behaviour, preserves
#          frame/camera, and .lilascene/.lilainput changes trigger rebuilds;
#      (b) median reload time over >=5 runs + spread, machine load stated;
#      (c) material edit changes pixels with 0 hashed bytes + before/after hash;
#      (d) broken WGSL rejected with named error while last good shader stays
#          live and the viewport still renders the last good frame;
#      (e) release build unchanged by dev path: plain release build == dev
#          initial artifact, shared engine Wasm + no-editor tiny cart pinned
#          to their pre-slice bytes.
#   4. Anti-vacuous: --sabotage stubs the reload bridge, prints the sabotage
#      line BEFORE any failure, fails the one-file reload proof, exits non-zero.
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
command -v node >/dev/null || { echo "error: node not found" >&2; exit 2; }

echo "== [1] static dev-reload wiring and docs"
for f in docs/DEV_RELOAD.md web/dev_reload.js scripts/dev_reload_test.mjs scripts/test_dev_reload.sh \
         web/editor_app.html web/editor_host.js web/editor_kit.libyte; do
    if [ -s "$ROOT/$f" ]; then ok "$f exists"; else bad "$f missing or empty"; fi
done

if grep -q 'dev_watch' "$ROOT/compiler/src/main.rs" \
    && grep -q '"--dev"' "$ROOT/compiler/src/main.rs" \
    && grep -q 'dev_collect_deps' "$ROOT/compiler/src/main.rs" \
    && grep -q '"scene_file", "input_map"' "$ROOT/compiler/src/main.rs" \
    && grep -q 'dev_atomic_write' "$ROOT/compiler/src/main.rs" \
    && grep -q '^        "wgsl" =>' "$ROOT/compiler/src/main.rs"; then
    ok "compiler has --dev dependency watcher (root/includes/scene/input), atomic artifact writes, and wgsl verb"
else
    bad "compiler dev/wgsl wiring missing"
fi

if grep -q 'pub fn validate_wgsl_named' "$ROOT/compiler/src/opt/wgsl.rs" \
    && grep -q 'E_WGSL_PARSE' "$ROOT/compiler/src/opt/wgsl.rs" \
    && grep -q 'E_WGSL_VALIDATE' "$ROOT/compiler/src/opt/wgsl.rs"; then
    ok "naga validation exposes named E_WGSL_PARSE / E_WGSL_VALIDATE errors"
else
    bad "named naga WGSL errors missing"
fi

if grep -q 'reloadArtifact' "$ROOT/web/editor_host.js" \
    && grep -q 'lila_hot_swap' "$ROOT/web/editor_host.js" \
    && grep -q 'setMaterial' "$ROOT/web/editor_host.js" \
    && grep -q 'lila_ui_pointer' "$ROOT/web/editor_host.js" \
    && grep -q 'createDevReloader' "$ROOT/web/editor_app.html" \
    && grep -q 'last_good_wgsl_hash' "$ROOT/web/dev_reload.js" \
    && grep -q 'id="mat-r"' "$ROOT/web/editor_app.html" \
    && grep -q 'id="mat-roughness"' "$ROOT/web/editor_app.html" \
    && grep -q 'id="mat-intensity"' "$ROOT/web/editor_app.html"; then
    ok "editor host/app expose dev reload bridge, live material sliders, and dev_reload polling"
else
    bad "editor host/app live material/dev reload wiring missing"
fi

if grep -q 'fn draw_material_preview' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'dom_ui_slider_value(4)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'dom_ui_slider_value(8)' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'call dom_ui_set_slider(4' "$ROOT/demo/editor_kit.lila" \
    && grep -q 'call draw_material_preview(n);' "$ROOT/demo/editor_kit.lila"; then
    ok "demo/editor_kit.lila draws the live material preview from OutArena UI sliders (unhashed)"
else
    bad "demo/editor_kit.lila live material preview wiring missing"
fi

if grep -q '^## Why soul cannot enter this path yet' "$ROOT/docs/DEV_RELOAD.md" \
    && grep -q 'WGSL front end' "$ROOT/docs/DEV_RELOAD.md" \
    && grep -q 'Tier-1 collapse' "$ROOT/docs/DEV_RELOAD.md" \
    && grep -q 'estimate' "$ROOT/docs/DEV_RELOAD.md"; then
    ok "docs/DEV_RELOAD.md carries the soul report section (WGSL front end, Tier-1 collapse, estimate)"
else
    bad "docs/DEV_RELOAD.md soul report section missing"
fi

if "$LILAC" build "$ROOT/demo/editor_kit.lila" -o "$TMP/editor_kit.libyte" >"$TMP/build.log" 2>&1 \
    && cmp -s "$TMP/editor_kit.libyte" "$ROOT/web/editor_kit.libyte"; then
    ok "shipped web/editor_kit.libyte matches fresh build ($(stat -c '%s' "$ROOT/web/editor_kit.libyte") B)"
else
    bad "web/editor_kit.libyte stale vs demo/editor_kit.lila"
fi

echo "== [2] WGSL CLI: naga validate, compile time, named rejection, last good preserved"
cat > "$TMP/ok.wgsl" <<'WGSL'
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f { var p = array<vec2f, 3>(vec2f(0.0, 0.0), vec2f(0.0, 1.0), vec2f(1.0, 0.0)); return vec4f(p[i], 0.0, 1.0); }
@fragment fn fs() -> @location(0) vec4f { return vec4f(1.0, 0.5, 0.2, 1.0); }
WGSL
if "$LILAC" wgsl "$TMP/ok.wgsl" -o "$TMP/live.wgsl" >"$TMP/wgsl_ok.log" 2>&1 \
    && grep -q 'naga-validated' "$TMP/wgsl_ok.log" \
    && grep -Eq '\([0-9]+ bytes, [0-9.]+ ms, name=ok\.wgsl\)' "$TMP/wgsl_ok.log" \
    && cmp -s "$TMP/ok.wgsl" "$TMP/live.wgsl"; then
    ok "valid WGSL validated through naga: $(cat "$TMP/wgsl_ok.log")"
else
    bad "valid WGSL CLI check failed"; cat "$TMP/wgsl_ok.log"
fi
GOOD_SHA="$(sha256sum "$TMP/live.wgsl" | awk '{print $1}')"
printf '@fragment fn fs( -> vec4f { broken shader\n' > "$TMP/bad.wgsl"
"$LILAC" wgsl "$TMP/bad.wgsl" -o "$TMP/live.wgsl" >"$TMP/wgsl_bad.log" 2>&1
WGSL_RC=$?
if [ "$WGSL_RC" -ne 0 ] \
    && grep -q 'error: E_WGSL_PARSE:' "$TMP/wgsl_bad.log" \
    && [ "$(sha256sum "$TMP/live.wgsl" | awk '{print $1}')" = "$GOOD_SHA" ]; then
    ok "broken WGSL rejected with named E_WGSL_PARSE (rc=$WGSL_RC); -o last good untouched (${GOOD_SHA:0:12})"
else
    bad "broken WGSL rejection/last-good failed (rc=$WGSL_RC)"; cat "$TMP/wgsl_bad.log"
fi

echo "== [3] Node harness: reload timing, material preview, WGSL, deps"
rm -rf "$TMP/run" "$TMP/sab"
mkdir -p "$TMP/run/proj" "$TMP/sab/proj"
cp "$ROOT/demo/editor_kit.lila" "$ROOT/demo/editor_scene.lilascene" "$ROOT/demo/editor_kit.lilainput" "$ROOT/demo/editor_fsm.lilafsm" "$ROOT/demo/editor_anim.lilaanim" "$TMP/run/proj/"
cp "$ROOT/demo/editor_kit.lila" "$ROOT/demo/editor_scene.lilascene" "$ROOT/demo/editor_kit.lilainput" "$ROOT/demo/editor_fsm.lilafsm" "$ROOT/demo/editor_anim.lilaanim" "$TMP/sab/proj/"
node "$ROOT/scripts/dev_reload_test.mjs" \
    --lilac "$LILAC" --wasm "$ROOT/web/lila.wasm" \
    --project "$TMP/run/proj" --tmp "$TMP/run" --runs 7 >"$TMP/dev.log" 2>&1
NODE_RC=$?
cat "$TMP/dev.log"
if [ "$NODE_RC" -eq 0 ] \
    && grep -q 'DEV_RELOAD_GATE pass=[0-9]* fail=0 sabotage=off' "$TMP/dev.log"; then
    ok "dev-reload Node harness passed (rc=0): $(grep 'DEV_RELOAD_GATE' "$TMP/dev.log" | tail -1)"
else
    bad "dev-reload Node harness failed (rc=$NODE_RC)"
fi
if grep -Eq 'RELOAD_TIMINGS runs=[5-9]|RELOAD_TIMINGS runs=[0-9]{2,}' "$TMP/dev.log" \
    && grep -q 'PASS: (b) median reload time' "$TMP/dev.log" \
    && grep -q 'PASS: live colour+roughness+intensity edit changes viewport pixels' "$TMP/dev.log" \
    && grep -q 'PASS: material edit re-hashes 0 bytes' "$TMP/dev.log" \
    && grep -q 'PASS: broken WGSL rejected with a named error' "$TMP/dev.log" \
    && grep -q 'PASS: viewport still renders the last good frame' "$TMP/dev.log"; then
    ok "all five Slice-5 numbers are present in the harness log"
    echo "  proven numbers:"
    grep -E 'RELOAD_TIMINGS|PASS: (dev watcher initial|live colour|material edit|roughness/intensity|\(b\)|changing one|live WGSL|broken WGSL|last good WGSL|viewport still)' "$TMP/dev.log" | sed 's/^/    /'
else
    bad "one or more required Slice-5 proofs missing from harness log"
fi

echo "== [4] release build unchanged by the dev path"
cat > "$TMP/tiny.lila" <<'LILA'
game { title: "TINY"  width: 64  height: 64  wrap: false capacity { entities: 16 } }
fn init() { }
fn update() { }
fn draw() { }
LILA
"$LILAC" build "$TMP/tiny.lila" -o "$TMP/tiny.libyte" >/dev/null 2>&1
TINY_BYTES="$(stat -c '%s' "$TMP/tiny.libyte" 2>/dev/null || echo 0)"
TINY_SHA="$(sha256sum "$TMP/tiny.libyte" 2>/dev/null | awk '{print $1}')"
WASM_BYTES="$(stat -c '%s' "$ROOT/web/lila.wasm")"
WASM_SHA="$(sha256sum "$ROOT/web/lila.wasm" | awk '{print $1}')"
CART_BYTES="$(stat -c '%s' "$ROOT/web/editor_kit.libyte")"
DEV_JS_BYTES="$(stat -c '%s' "$ROOT/web/dev_reload.js" 2>/dev/null || echo 0)"
if [ -f "$TMP/run/initial_artifact.libyte" ] && cmp -s "$TMP/run/initial_artifact.libyte" "$TMP/editor_kit.libyte"; then
    ok "plain release build and --dev initial artifact are byte-identical ($CART_BYTES B): dev flag adds 0 bytes"
else
    bad "plain release build differs from --dev initial artifact"
fi
if [ "$TINY_BYTES" = "108" ] \
    && [ "$TINY_SHA" = "d15544cbaa0bdb86101687ccb92de1354e96d6674c6b3a6fadb956731ddabbd5" ] \
    && [ "$WASM_BYTES" = "1081194" ] \
    && [ "$WASM_SHA" = "672bdac7df80721f91e8bae9c922a272613e08e167ef8ed3cff33ca655a0f338" ] \
    && cmp -s "$ROOT/web/lila.wasm" "$ROOT/runtime/wasm.wasm" \
    && ! grep -a -q 'saved by editor_kit' "$TMP/tiny.libyte"; then
    ok "(e) pre-slice release artifacts unchanged: engine Wasm $WASM_BYTES B ($WASM_SHA), tiny cart 108 B; editor cart $CART_BYTES B, dev helper $DEV_JS_BYTES B are separate assets"
else
    bad "release artifact pin failed (wasm=$WASM_BYTES sha=$WASM_SHA tiny=$TINY_BYTES/$TINY_SHA)"
fi

echo "== [5] anti-vacuous: deliberate reload corruption must land first and fail"
node "$ROOT/scripts/dev_reload_test.mjs" \
    --lilac "$LILAC" --wasm "$ROOT/web/lila.wasm" \
    --project "$TMP/sab/proj" --tmp "$TMP/sab" --runs 5 --sabotage >"$TMP/sabotage.log" 2>&1
SAB_RC=$?
SAB_LINE="$(grep -n '^SABOTAGE dev-reload landed' "$TMP/sabotage.log" | head -n 1 | cut -d: -f1)"
FAIL_LINE="$(grep -n '^FAIL:' "$TMP/sabotage.log" | head -n 1 | cut -d: -f1)"
if [ -n "$SAB_LINE" ] && [ -n "$FAIL_LINE" ] && [ "$SAB_LINE" -lt "$FAIL_LINE" ] \
    && [ "$SAB_RC" -ne 0 ] \
    && grep -q 'DEV_RELOAD_GATE pass=[0-9]* fail=[1-9]' "$TMP/sabotage.log"; then
    ok "sabotage landed first (line $SAB_LINE < first FAIL line $FAIL_LINE), broke the one-file reload proof and exited $SAB_RC"
else
    bad "sabotage did not land first or did not fail (sab_line=$SAB_LINE fail_line=$FAIL_LINE rc=$SAB_RC)"; cat "$TMP/sabotage.log"
fi

echo
echo "DEV RELOAD GATE: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

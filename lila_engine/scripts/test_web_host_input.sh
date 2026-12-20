#!/usr/bin/env bash
# scripts/test_web_host_input.sh — Slice 3a: web host UI input gate.
#
# Proves, in Node with synthetic DOM events (no real browser available here)
# against the committed web/lila.wasm + web/ui_host.js + web/ui_kit.libyte:
#   - click lands on the expected controls at 3 window sizes x 2 DPRs
#   - wheel over the scroll container moves it; over another control or
#     outside the canvas does nothing
#   - drag keeps its owner control after leaving the canvas; a second finger
#     cannot steal it; pointer up releases it and the next click lands
#   - typing in the text box edits text, does not fire game actions, and a
#     held key fires once; action keys still work outside text; blur clears
#   - touch start/move/end drive the same controls; second touch ignored
#   - resize refits the backing store and keeps hit boxes correct
#   - anti-vacuous: broken coordinate scale (--sabotage) prints
#     'SABOTAGE ui-scale landed' first and the click check fails
#   - Wasm size + sha256 pins are narrow and current; shipped cart fresh
#   - existing gates pass (state, fp rules, input actions, scene format,
#     ui controls incl. render gate --strict)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/run"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -x "$ROOT/runtime/runner" ] || { echo "FAIL: no native runner at $ROOT/runtime/runner"; exit 2; }

echo "== [1] files, static preview, shipped cart freshness"
for f in web/ui_host.js web/ui_preview.html web/ui_kit.libyte docs/WEB_UI_HOST.md; do
    if [ -s "$ROOT/$f" ]; then ok "$f exists"; else bad "$f missing or empty"; fi
done
if grep -q 'ui_host.js' "$ROOT/web/ui_preview.html" \
    && grep -q 'input_actions.js' "$ROOT/web/ui_preview.html" \
    && grep -q 'ui_kit.libyte' "$ROOT/web/ui_preview.html" \
    && grep -q 'lila.wasm' "$ROOT/web/ui_preview.html" \
    && ! grep -q 'lilac' "$ROOT/web/ui_preview.html"; then
    ok "web/ui_preview.html is static (ui_host.js, input_actions.js, lila.wasm, ui_kit.libyte; no open-time build)"
else
    bad "web/ui_preview.html missing static runtime references or contains a build step"
fi
if node --check "$ROOT/web/ui_host.js" && node --check "$ROOT/web/input_actions.js"; then
    ok "web/ui_host.js and web/input_actions.js parse in Node"
else
    bad "web/ui_host.js or web/input_actions.js syntax error"
fi
if [ -s "$ROOT/web/index.html" ] && [ -s "$ROOT/web/turbo_rush.html" ] && [ -s "$ROOT/web/editor.html" ] \
    && grep -q 'lila_input_set' "$ROOT/web/index.html" \
    && grep -q 'lila_turbo_' "$ROOT/web/turbo_rush.html" \
    && grep -q 'lila_init' "$ROOT/web/editor.html" \
    && git -C "$ROOT" diff --quiet HEAD -- web/index.html web/turbo_rush.html web/editor.html; then
    ok "existing pages untouched (web/index.html, web/turbo_rush.html, web/editor.html)"
else
    bad "existing pages changed or lost their host calls"
fi

DEMO="$TMP/ui_kit.libyte"
"$LILAC" build "$ROOT/demo/ui_kit.lila" -o "$DEMO" >"$TMP/build.log" 2>&1 || {
    echo "FAIL: build demo/ui_kit.lila"; tail -10 "$TMP/build.log"; exit 2; }
if cmp -s "$DEMO" "$ROOT/web/ui_kit.libyte"; then
    ok "shipped web/ui_kit.libyte matches freshly built demo ($(stat -c '%s' "$ROOT/web/ui_kit.libyte") B)"
else
    bad "web/ui_kit.libyte is stale vs demo/ui_kit.lila"
fi

echo "== [2] Wasm pins and byte identity"
WASM_SIZE="$(stat -c '%s' "$ROOT/web/lila.wasm")"
WASM_SHA="$(sha256sum "$ROOT/web/lila.wasm" | awk '{print $1}')"
if cmp -s "$ROOT/web/lila.wasm" "$ROOT/runtime/wasm.wasm"; then
    ok "web/lila.wasm == runtime/wasm.wasm (${WASM_SIZE} B, sha256 ${WASM_SHA:0:16}...)"
else
    bad "web/lila.wasm differs from runtime/wasm.wasm"
fi
if grep -q "$WASM_SIZE" "$ROOT/scripts/test_input_actions.sh" \
    && grep -q "$WASM_SHA" "$ROOT/scripts/test_input_actions.sh" \
    && grep -q "$WASM_SIZE" "$ROOT/scripts/test_scene_format.sh" \
    && grep -q "$WASM_SHA" "$ROOT/scripts/test_scene_format.sh"; then
    ok "narrow Wasm size/sha pins in test_input_actions.sh + test_scene_format.sh match (${WASM_SIZE} B, ${WASM_SHA:0:16}...)"
else
    bad "Wasm size/sha pins stale in test_input_actions.sh or test_scene_format.sh (actual ${WASM_SIZE} B ${WASM_SHA})"
fi

echo "== [3] synthetic DOM events in Node (web/lila.wasm + web/ui_host.js)"
NODE_OUT="$(node "$ROOT/scripts/ui_host_test.mjs" --wasm "$ROOT/web/lila.wasm" --cart "$ROOT/web/ui_kit.libyte" 2>&1)"
NODE_RC=$?
printf '%s\n' "$NODE_OUT" | grep -E '^(PASS|FAIL): ' | while IFS= read -r line; do
    printf '%s\n' "$line"
done
NODE_PASS="$(printf '%s\n' "$NODE_OUT" | grep -c '^PASS: ' || true)"
NODE_FAIL="$(printf '%s\n' "$NODE_OUT" | grep -c '^FAIL: ' || true)"
PASS=$((PASS + NODE_PASS))
FAIL=$((FAIL + NODE_FAIL))
if [ "$NODE_RC" = 0 ] && [ "$NODE_FAIL" = 0 ]; then
    ok "Node synthetic DOM gate: $NODE_PASS checks passed"
else
    printf '%s\n' "$NODE_OUT" | grep -vE '^(PASS|FAIL): ' | sed 's/^/  node: /'
    bad "Node synthetic DOM gate failed (rc=$NODE_RC, pass=$NODE_PASS, fail=$NODE_FAIL)"
fi

echo "== [4] anti-vacuous: broken coordinate scale must land first and fail"
SAB_OUT="$(node "$ROOT/scripts/ui_host_test.mjs" --wasm "$ROOT/web/lila.wasm" --cart "$ROOT/web/ui_kit.libyte" --sabotage 2>&1)"
SAB_RC=$?
SAB_FIRST="$(printf '%s\n' "$SAB_OUT" | head -n 1)"
if [ "$SAB_RC" -ne 0 ] && [ "$SAB_FIRST" = "SABOTAGE ui-scale landed" ]; then
    ok "anti-vacuous: 'SABOTAGE ui-scale landed' printed first; sabotaged click missed as expected ($(printf '%s' "$SAB_OUT" | tail -n 1))"
else
    bad "anti-vacuous coordinate sabotage failed (rc=$SAB_RC first='$SAB_FIRST' out='$SAB_OUT')"
fi

echo "== [5] existing gates still pass"
STATE_OUT="$(bash "$ROOT/scripts/test_state_gate.sh" 2>&1)"; state_rc=$?
if [ "$state_rc" = 0 ] && printf '%s\n' "$STATE_OUT" | grep -q 'PASS: 90 hashes match the golden' \
    && printf '%s\n' "$STATE_OUT" | grep -q 'PASS: 9 snapshot hashes match the golden'; then
    ok "test_state_gate.sh: 90/90 hashes + 9/9 snapshots unchanged"
else
    bad "test_state_gate.sh failed (rc=$state_rc): $(printf '%s' "$STATE_OUT" | tail -3)"
fi

FP_OUT="$(bash "$ROOT/scripts/test_fp_rules.sh" 2>&1)"; fp_rc=$?
if [ "$fp_rc" = 0 ] && printf '%s\n' "$FP_OUT" | grep -q 'PASS'; then
    ok "test_fp_rules.sh: PASS"
else
    bad "test_fp_rules.sh failed (rc=$fp_rc): $(printf '%s' "$FP_OUT" | tail -3)"
fi

IA_OUT="$(bash "$ROOT/scripts/test_input_actions.sh" 2>&1)"; ia_rc=$?
if [ "$ia_rc" = 0 ] && printf '%s\n' "$IA_OUT" | grep -q 'test_input_actions: PASS 51 FAIL 0'; then
    ok "test_input_actions.sh: PASS 51 FAIL 0 (Wasm replay + pins)"
else
    bad "test_input_actions.sh failed (rc=$ia_rc): $(printf '%s' "$IA_OUT" | tail -3)"
fi

SC_OUT="$(bash "$ROOT/scripts/test_scene_format.sh" 2>&1)"; sc_rc=$?
if [ "$sc_rc" = 0 ] && printf '%s\n' "$SC_OUT" | grep -q 'SCENE FORMAT GATE: PASS 22 FAIL 0'; then
    ok "test_scene_format.sh: PASS 22 FAIL 0 (updated Wasm pin)"
else
    bad "test_scene_format.sh failed (rc=$sc_rc): $(printf '%s' "$SC_OUT" | tail -3)"
fi

UI_OUT="$(bash "$ROOT/scripts/test_ui_controls.sh" 2>&1)"; ui_rc=$?
if [ "$ui_rc" = 0 ] && printf '%s\n' "$UI_OUT" | grep -q 'UI CONTROLS GATE: PASS 55 FAIL 0' \
    && printf '%s\n' "$UI_OUT" | grep -q 'OPT_RENDER GATE: ALL GREEN'; then
    ok "test_ui_controls.sh: PASS 55 FAIL 0 (includes state + render_gate --strict ALL GREEN)"
else
    bad "test_ui_controls.sh failed (rc=$ui_rc): $(printf '%s' "$UI_OUT" | tail -5)"
fi

echo
echo "WEB HOST INPUT GATE: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

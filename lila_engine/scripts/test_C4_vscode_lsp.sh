#!/usr/bin/env bash
# C4 gate: headless VS Code extension tests for the D1a LSP features.
#
# Runs the real editors/vscode-lila/extension.js client code with a mocked
# `vscode` API in Node against the real `lilac lsp --stdio` server.
# Exact expected results and per-request timeouts live in the Node harness;
# this script writes the fixtures, enforces a 90 s outer timeout, and has a
# --sabotage leg that drops nested DocumentSymbol children in extension.js.
#
# Real VS Code is NOT run here: this machine has no display/Xvfb and the
# VS Code Electron binary cannot load its GUI shared libraries (see
# docs/VSCODE_LSP_C4.md). The harness is the honest substitute, not a claim
# of a real VS Code session.
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
NODE="${NODE:-node}"
HARNESS="$ROOT/scripts/c4_vscode_lsp_harness.mjs"
EXT="$ROOT/editors/vscode-lila/extension.js"
TIMEOUT_SECS="${C4_TIMEOUT_SECS:-90}"
SABOTAGE=0
for arg in "$@"; do
  [ "$arg" = "--sabotage" ] && SABOTAGE=1
done

if [ ! -x "$LILAC" ]; then echo "FAIL: no lilac at '$LILAC'"; exit 2; fi
if ! command -v "$NODE" >/dev/null 2>&1; then echo "FAIL: no node on PATH"; exit 2; fi
if [ ! -f "$HARNESS" ]; then echo "FAIL: no harness at '$HARNESS'"; exit 2; fi
if [ ! -f "$EXT" ]; then echo "FAIL: no extension at '$EXT'"; exit 2; fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/c4_vscode_lsp.XXXXXX")"
RESTORE=""
cleanup() {
  if [ -n "$RESTORE" ] && [ -f "$TMP/extension.js.orig" ]; then
    cp "$TMP/extension.js.orig" "$EXT" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM HUP

write_fixtures() {
  local w="$1"
  rm -rf "$w"
  mkdir -p "$w/proj" "$w/lua_hover" "$w/lua_def" "$w/empty" "$w/neg"
  cat > "$w/proj_a.lila" <<'EOF'
game { title: "a" width: 64 height: 64 }
global {
  score: fixed
}
struct Panel { w: u8  h: u8 }
namespace mathx {
  fn twice(v: fixed) {
    return v * 2;
  }
}
fn helper(x: fixed) {
  return x + 1;
}
fn init() {
  let local_delta = 2.5;
  score = helper(2.0);
  score = remote_fn(local_delta);
}
EOF
  cat > "$w/proj_b.lila" <<'EOF'
fn remote_fn(v: fixed) {
  return v * 3;
}
EOF
  cat > "$w/lua_hover/hover.lua" <<'EOF'
function triple(v)
  local result = 3
  return result
end
EOF
  cat > "$w/lua_def/lib.lua" <<'EOF'
function lua_add(a, b)
  return a + b
end
EOF
  cat > "$w/lua_def/use.lua" <<'EOF'
function caller()
  return lua_add(1, 2)
end
EOF
  cat > "$w/empty/blank.lila" <<'EOF'
// no declarations
EOF
  cat > "$w/neg/unknown.lila" <<'EOF'
fn init() {
  let x = missing_name;
}
EOF
}

# ---------------------------------------------------------------------------
# Sabotage mode: patch extension.js to drop nested DocumentSymbol children,
# prove the patch landed, run the same harness, require it to go red, restore
# extension.js, and exit 107 (a gate failure, not 2/126/127).
# ---------------------------------------------------------------------------
if [ "$SABOTAGE" -eq 1 ]; then
  echo "== C4 SABOTAGE: drop nested children and require the headless harness to go red =="
  cp "$EXT" "$TMP/extension.js.orig"
  RESTORE=1
  if ! grep -qF 'sym.children = s.children.map(toDocumentSymbol);' "$EXT"; then
    echo "SABOTAGE NOT LANDED: anchor missing in extension.js"
    exit 3
  fi
  python3 - "$EXT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
anchor = "  if (Array.isArray(s.children) && s.children.length) {\n    sym.children = s.children.map(toDocumentSymbol);\n  }"
assert anchor in s, "nested children anchor missing"
rep = "  if (false && Array.isArray(s.children) && s.children.length) { // SABOTAGE_C4_NESTED_CHILDREN_LANDED\n    sym.children = s.children.map(toDocumentSymbol);\n  }"
open(p, "w", encoding="utf-8").write(s.replace(anchor, rep, 1))
assert "SABOTAGE_C4_NESTED_CHILDREN_LANDED" in open(p, encoding="utf-8").read()
PY
  if grep -qF "SABOTAGE_C4_NESTED_CHILDREN_LANDED" "$EXT" && ! cmp -s "$TMP/extension.js.orig" "$EXT"; then
    echo "SABOTAGE landed: nested DocumentSymbol children dropped in editors/vscode-lila/extension.js (SABOTAGE_C4_NESTED_CHILDREN_LANDED)"
  else
    echo "SABOTAGE NOT LANDED: extension.js patch missing"
    cp "$TMP/extension.js.orig" "$EXT"
    RESTORE=""
    exit 3
  fi
  write_fixtures "$TMP/work"
  timeout "$TIMEOUT_SECS" "$NODE" "$HARNESS" "$LILAC" "$TMP/work" > "$TMP/sab.log" 2>&1
  SRC=$?
  if [ "$SRC" -eq 0 ]; then
    echo "SABOTAGE NOT CAUGHT: harness stayed GREEN with nested children dropped"
    cp "$TMP/extension.js.orig" "$EXT"
    RESTORE=""
    exit 3
  fi
  if ! grep -q '^FAIL: documentSymbol nested:' "$TMP/sab.log"; then
    echo "SABOTAGE NOT CAUGHT at the nested symbol assertion; harness output:"
    tail -n 20 "$TMP/sab.log"
    cp "$TMP/extension.js.orig" "$EXT"
    RESTORE=""
    exit 3
  fi
  cp "$TMP/extension.js.orig" "$EXT"
  RESTORE=""
  if grep -qF "SABOTAGE_C4_NESTED_CHILDREN_LANDED" "$EXT"; then
    echo "FAIL: extension.js still contains sabotage marker after restore"
    exit 3
  fi
  echo "SABOTAGE PROVEN: dropped nested children failed the harness at the nested symbol assertion (rc=$SRC)"
  echo "  $(grep -m1 '^FAIL: documentSymbol nested:' "$TMP/sab.log")"
  echo "SABOTAGE PROVEN: nested-children sabotage landed and the gate exits non-zero (rc=107)"
  exit 107
fi

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

echo "== 1. static checks: extension syntax and sabotage anchor"
if "$NODE" --check "$EXT" >"$TMP/nodecheck.log" 2>&1; then
  ok "node --check editors/vscode-lila/extension.js"
else
  bad "node --check failed: $(cat "$TMP/nodecheck.log")"
fi
if grep -qF 'sym.children = s.children.map(toDocumentSymbol);' "$EXT"; then
  ok "extension.js contains the nested-symbol mapping anchor used by --sabotage"
else
  bad "extension.js is missing the nested-symbol mapping anchor"
fi

echo "== 2. real extension client code + real lilac lsp --stdio through mocked vscode (timeout ${TIMEOUT_SECS}s)"
write_fixtures "$TMP/work"
timeout "$TIMEOUT_SECS" "$NODE" "$HARNESS" "$LILAC" "$TMP/work" > "$TMP/harness.log" 2>&1
HRC=$?
cat "$TMP/harness.log"
if [ "$HRC" -eq 124 ]; then
  bad "harness timed out after ${TIMEOUT_SECS}s"
elif [ "$HRC" -ne 0 ]; then
  bad "harness failed rc=$HRC"
elif grep -q '^FAIL: ' "$TMP/harness.log"; then
  bad "harness printed FAIL lines"
elif grep -q '^C4_HARNESS PASS=[0-9]* FAIL=0$' "$TMP/harness.log"; then
  HN=$(grep -c '^PASS: ' "$TMP/harness.log" || true)
  PASS=$((PASS + HN))
  ok "headless extension harness: $HN assertions passed (nested symbols, cross-file definition, hover, completion, Lua, negatives, bad request)"
else
  bad "harness output has no C4_HARNESS PASS=n FAIL=0 summary"
fi

echo "NOTE: real VS Code was not run: no display/Xvfb and Electron cannot load GUI shared libraries on this machine; see docs/VSCODE_LSP_C4.md."
echo "RESULT: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]

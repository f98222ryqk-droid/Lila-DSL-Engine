#!/usr/bin/env bash
# test_wasm_fresh.sh — the tracked wasm twins must be what a build of these
# sources makes.
#
# Why bytes and not behaviour: `node scripts/wasm_abi_test.mjs` loads
# web/lila.wasm and passed 241/0 on the OLD blob too, so it cannot see drift.
# The wasm has a better property: the ReleaseSmall module is path-independent
# (measured 2026-12-14: a build written to /tmp with -femit-bin equals the
# build in runtime/ byte for byte, unlike the native runner, which embeds its
# build directory). So "committed == a fresh build" is a strict check.
#
# Reads the COMMITTED bytes with `git show` (never the working tree), and shows
# the teeth: the pre-refresh blob (735a5c99…, commit 7fd5f80) must fail the
# same comparison by name.
#
# Usage: scripts/test_wasm_fresh.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
OUT="${TMPDIR:-/tmp}/wasm_fresh_gate"
rm -rf "$OUT"; mkdir -p "$OUT"

ZIG="${ZIG:-}"
if [ -z "$ZIG" ]; then
  if command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
  elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
  else echo "wasm freshness: FAIL — no zig"; exit 1; fi
fi

# The refresh this gate was born from, and the blob it replaced.
PRE_REFRESH="7fd5f80"
REFUSAL="the committed wasm is older than these sources"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   $*"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL $*"; }

echo "== wasm freshness gate =="

# ---- 0. a fresh build of the current sources (temp path, never the tracked file)
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry \
    -rdynamic -O ReleaseSmall -femit-bin="$OUT/fresh.wasm" ) > "$OUT/build.log" 2>&1
if [ ! -f "$OUT/fresh.wasm" ]; then
  echo "  FAIL the fresh wasm build failed"; tail -20 "$OUT/build.log"; exit 1
fi
FRESH_SHA="$(sha256sum "$OUT/fresh.wasm" | cut -d' ' -f1)"
ok "fresh build: $FRESH_SHA ($(stat -c%s "$OUT/fresh.wasm") bytes)"

# ---- 1. the twins are one build (the script copies one to the other)
git show "HEAD:lila_engine/web/lila.wasm"     > "$OUT/web.wasm"
git show "HEAD:lila_engine/runtime/wasm.wasm" > "$OUT/runtime.wasm"
WEB_SHA="$(sha256sum "$OUT/web.wasm" | cut -d' ' -f1)"
RUN_SHA="$(sha256sum "$OUT/runtime.wasm" | cut -d' ' -f1)"
if [ "$WEB_SHA" = "$RUN_SHA" ]; then
  ok "the twins are one build: $WEB_SHA"
else
  bad "web/lila.wasm ($WEB_SHA) and runtime/wasm.wasm ($RUN_SHA) are different builds — they come from one copy"
fi

# ---- 2. committed == fresh, per file, so the failure names the stale blob
if cmp -s "$OUT/web.wasm" "$OUT/fresh.wasm"; then
  ok "web/lila.wasm matches a build of these sources"
else
  bad "web/lila.wasm: $REFUSAL — rebuild (bash scripts/build_engine.sh mem_mb=2) and commit both blobs"
fi
if cmp -s "$OUT/runtime.wasm" "$OUT/fresh.wasm"; then
  ok "runtime/wasm.wasm matches a build of these sources"
else
  bad "runtime/wasm.wasm: $REFUSAL — rebuild (bash scripts/build_engine.sh mem_mb=2) and commit both blobs"
fi

# ---- 3. the teeth: the pre-refresh blob must fail the same check by name
git show "$PRE_REFRESH:lila_engine/web/lila.wasm" > "$OUT/old.wasm" 2>/dev/null
if [ -s "$OUT/old.wasm" ]; then
  OLD_SHA="$(sha256sum "$OUT/old.wasm" | cut -d' ' -f1)"
  if [ "$OLD_SHA" != "$FRESH_SHA" ]; then
    ok "teeth: the pre-refresh blob ($OLD_SHA) differs from the fresh build"
  else
    bad "teeth: the pre-refresh blob equals the fresh build — the refresh was a no-op"
  fi
  if cmp -s "$OUT/old.wasm" "$OUT/fresh.wasm"; then
    bad "teeth: the old blob PASSES the check — the check has no teeth"
  else
    ok "teeth: the same comparison refuses the old blob by name: $REFUSAL"
  fi
else
  bad "teeth: cannot read $PRE_REFRESH:lila_engine/web/lila.wasm"
fi

# ---- 4. the committed bytes are loadable and serve the pack (functional, not
#         a freshness signal: the old blob passed this too)
if command -v node >/dev/null 2>&1; then
  if node scripts/wasm_abi_test.mjs > "$OUT/abi.log" 2>&1; then
    LINE="$(grep -c 'wasm ABI 6 pool + pack addressing: 241 passed / 0 failed' "$OUT/abi.log" || true)"
    if [ "$LINE" = "1" ]; then
      ok "the committed wasm loads and serves the pack (241/0)"
    else
      bad "wasm ABI count drifted (want 241/0): $(tail -1 "$OUT/abi.log")"
    fi
  else
    bad "the committed wasm does not pass wasm_abi_test.mjs: $(tail -1 "$OUT/abi.log")"
  fi
else
  echo "  skip node is not installed — the ABI leg did not run"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "wasm freshness gate: ALL GREEN ($PASS checks)"; exit 0
fi
echo "wasm freshness gate: FAIL ($PASS ok, $FAIL failed)"; exit 1

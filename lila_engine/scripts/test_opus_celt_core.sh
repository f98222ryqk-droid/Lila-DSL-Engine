#!/usr/bin/env bash
# Slice 14d-2a gate: fixed-point Opus range decoder and CELT tables.
# Base leg reads tests/audio/opus_music.opus and compares the decoder against
# the pinned libopus range trace on its first audio packet prefix.
# Two anti-vacuous legs patch a temporary source copy, require the marker to
# land before compile, and require the sabotaged test to fail.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
export HOME="${HOME:-/tmp}"
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig"
export TMPDIR="${TMPDIR:-$HOME/tmp}"
mkdir -p "$TMPDIR"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
FIXTURE="tests/audio/opus_music.opus"
FIXTURE_SHA="34593252d36280a0676335c6fd613f60d5882ee4922a9239b3e316beca799f24"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }

# 0. Fixture pin (same bytes as 14d-1; no re-encode).
if [ "$(stat -c '%s' "$FIXTURE")" = "7295" ] && [ "$(sha256sum "$FIXTURE" | cut -d' ' -f1)" = "$FIXTURE_SHA" ]; then
  ok "fixture pinned: 7295 B sha256 $FIXTURE_SHA"
else
  bad "fixture pin mismatch"
fi

# 1. Base leg: real fixture packet prefix vs pinned libopus trace.
if "$ZIG" test runtime/src/opus_celt_core_test.zig >"$TMP/base.log" 2>&1; then
  ok "range decoder bit-for-bit on fixture packet prefix + table invariants"
else
  tail -40 "$TMP/base.log"
  bad "base range/table test failed"
fi

# 2. Anti-vacuous source sabotages. Marker must be in the temp source before
#    compile, and the sabotaged zig test must fail with a test mismatch.
sab_leg() {
  local name="$1" file="$2" old="$3" new="$4" marker="$5"
  local d="$TMP/sab_$name"
  mkdir -p "$d"
  cp runtime/src/opus_range.zig runtime/src/opus_celt_tables.zig runtime/src/opus_celt_core_test.zig "$d/"
  if ! python3 - "$d/$file" "$old" "$new" <<'PY'
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
if old not in s:
    raise SystemExit("patch target not found")
open(p, "w").write(s.replace(old, new, 1))
PY
  then
    bad "SABOTAGE $name patch failed"; return
  fi
  if grep -qF "$marker" "$d/$file"; then
    echo "SABOTAGE $name landed"
    ok "SABOTAGE $name marker landed before compile ($marker)"
  else
    bad "SABOTAGE $name marker did not land"; return
  fi
  if "$ZIG" test "$d/opus_celt_core_test.zig" >"$TMP/sab_$name.log" 2>&1; then
    bad "SABOTAGE $name survived: test still passed"
  else
    if grep -qiE 'expected|TestExpectedEqual|panic' "$TMP/sab_$name.log"; then
      ok "SABOTAGE $name caught: sabotaged range test failed"
    else
      tail -20 "$TMP/sab_$name.log"
      bad "SABOTAGE $name test failed without a mismatch/panic"
    fi
  fi
}

sab_leg icdf-short opus_range.zig \
  'if (d >= s) {' \
  'if (true) { // SABOTAGE_ICDF_SHORT_LANDED' \
  'SABOTAGE_ICDF_SHORT_LANDED'
sab_leg bitlog-invert opus_range.zig \
  'const ret: bool = d < s;' \
  'const ret: bool = !(d < s); // SABOTAGE_BITLOG_INVERT_LANDED' \
  'SABOTAGE_BITLOG_INVERT_LANDED'

echo "opus_celt_core gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

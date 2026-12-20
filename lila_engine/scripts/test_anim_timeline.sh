#!/usr/bin/env bash
# scripts/test_anim_timeline.sh — Slice 6b animation timeline gate.
#
# Proves with real numbers:
#   (a) 14+ distinct named E_ANIM_* compile-time errors, each its own code;
#   (b) sampled values at the same tick are identical on Zig VM, C AOT,
#       LLVM AOT and Wasm SIMD for a non-trivial looping clip, including exact
#       midpoints (tick 2) and non-even interpolation (tick 6);
#   (c) loop wrap (tick 12 -> 0, tick 14 -> 2) and end clamp (loop=false:
#       tick 12/14 -> 12) give exact expected Q24.8 values;
#   (d) dragging a keyframe changes the next-tick sim output (pixels + state
#       hash), and Ctrl+Z restores the exact old keyframe tick/value and state;
#   (e) selecting a keyframe and moving the playhead change 0 hashed bytes;
#   plus timeline layout/playhead outside c.mem, inspector value edit + undo,
#   and docs/ANIM_TIMELINE.md.
# Anti-vacuous: --sabotage in the Node timeline test must print
# "SABOTAGE anim-timeline landed" as its FIRST line and make the test exit non-zero.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
ZIG="${ZIG:-$(command -v zig || true)}"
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
[ -n "$ZIG" ] && [ -x "$ZIG" ] || { echo "error: zig not found (set ZIG=...)" >&2; exit 2; }
command -v node >/dev/null || { echo "error: node not found" >&2; exit 2; }

echo "== [0] static wiring + docs"
for f in tests/anim/anim_game.lila tests/anim/anim_game.lilaanim \
         tests/anim/anim_clamp.lila tests/anim/anim_clamp.lilaanim \
         demo/editor_anim.lilaanim scripts/anim_replay.mjs \
         scripts/anim_timeline_test.mjs docs/ANIM_TIMELINE.md; do
    if [ -s "$ROOT/$f" ]; then ok "$f exists"; else bad "$f missing or empty"; fi
done
if grep -q 'anim_file "editor_anim.lilaanim"' demo/editor_kit.lila \
    && grep -q 'spawn Cell { x: 24.0, y: 42.0, size: 39, 5, control: 9, ctl_id: 13 }' demo/editor_kit.lila \
    && grep -q 'call draw_anim_box(a)' demo/editor_kit.lila \
    && grep -q 'fn sync_anim_keys' demo/editor_kit.lila \
    && grep -q 'animTimeline' web/editor_host.js; then
    ok "editor_kit wires anim_file, timeline control, keyframe sync and clip-driven box"
else
    bad "editor_kit animation timeline wiring missing"
fi

echo "== [a] named E_ANIM_* compile-time errors (14+ distinct codes)"
python3 - "$TMP/errs" <<'PY'
import os, sys
d = sys.argv[1]
os.makedirs(d, exist_ok=True)
base = 'format = "lilaanim"\nversion = 1\nname = "d"\nactive = "c"\n'
def clip(extra=""):
    return base + '[[clip]]\nname = "c"\nduration = 4\nloop = true\n' + extra
cases = [
 ("E_ANIM_SYNTAX", 'format = "lilaanim"\nversion = 1\nbroken\n'),
 ("E_ANIM_MISSING_FORMAT", 'version = 1\nactive = "c"\n[[clip]]\nname = "c"\nduration = 4\nloop = true\n[[track]]\nchannel = "h"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 4\nvalue = 1.0\n'),
 ("E_ANIM_BAD_FORMAT", 'format = "nope"\nversion = 1\n'),
 ("E_ANIM_MISSING_VERSION", 'format = "lilaanim"\n'),
 ("E_ANIM_BAD_VERSION", 'format = "lilaanim"\nversion = 2\n'),
 ("E_ANIM_BAD_FIELD", base + 'bogus = 1\n'),
 ("E_ANIM_MISSING_FIELD", base + '[[clip]]\nname = "c"\n'),
 ("E_ANIM_BAD_NUMBER", 'format = "lilaanim"\nversion = abc\n'),
 ("E_ANIM_BAD_BOOL", base + '[[clip]]\nname = "c"\nduration = 4\nloop = yes\n'),
 ("E_ANIM_BAD_NAME", 'format = "lilaanim"\nversion = 1\nname = "bad name"\nactive = "c"\n'),
 ("E_ANIM_BAD_CLIP", base + '[[clip]]\nname = "bad name"\nduration = 4\nloop = true\n'),
 ("E_ANIM_BAD_CHANNEL", clip('[[track]]\nchannel = "tick"\n')),
 ("E_ANIM_BAD_DURATION", base + '[[clip]]\nname = "c"\nduration = 0\nloop = true\n'),
 ("E_ANIM_BAD_TICK", clip('[[track]]\nchannel = "h"\n[[keyframe]]\ntick = -1\nvalue = 0.0\n')),
 ("E_ANIM_BAD_VALUE", clip('[[track]]\nchannel = "h"\n[[keyframe]]\ntick = 0\nvalue = fast\n')),
 ("E_ANIM_DUP_CLIP", base + '[[clip]]\nname = "c"\nduration = 4\nloop = true\n[[clip]]\nname = "c"\nduration = 4\nloop = true\n'),
 ("E_ANIM_DUP_TRACK", clip('[[track]]\nchannel = "h"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 4\nvalue = 1.0\n[[track]]\nchannel = "h"\n')),
 ("E_ANIM_DUP_TICK", clip('[[track]]\nchannel = "h"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 0\nvalue = 1.0\n')),
 ("E_ANIM_UNSORTED_TICK", clip('[[track]]\nchannel = "h"\n[[keyframe]]\ntick = 2\nvalue = 0.0\n[[keyframe]]\ntick = 1\nvalue = 1.0\n')),
 ("E_ANIM_FIRST_TICK", clip('[[track]]\nchannel = "h"\n[[keyframe]]\ntick = 1\nvalue = 0.0\n[[keyframe]]\ntick = 4\nvalue = 1.0\n')),
 ("E_ANIM_LAST_TICK", clip('[[track]]\nchannel = "h"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 3\nvalue = 1.0\n')),
 ("E_ANIM_TICK_RANGE", clip('[[track]]\nchannel = "h"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 5\nvalue = 1.0\n')),
 ("E_ANIM_EMPTY_TRACK", clip('[[track]]\nchannel = "h"\n')),
 ("E_ANIM_NO_CLIPS", 'format = "lilaanim"\nversion = 1\nname = "d"\n'),
 ("E_ANIM_NO_ACTIVE", 'format = "lilaanim"\nversion = 1\nname = "d"\n[[clip]]\nname = "c"\nduration = 4\nloop = true\n'),
 ("E_ANIM_UNKNOWN_ACTIVE", base + '[[clip]]\nname = "z"\nduration = 4\nloop = true\n'),
]
for code, text in cases:
    open(os.path.join(d, code + ".lilaanim"), "w").write(text)
print(len(cases))
PY
CODES_OK=0
CODES_SEEN=""
for f in "$TMP/errs"/*.lilaanim; do
    code="$(basename "$f" .lilaanim)"
    if "$LILAC" anim check "$f" >"$TMP/err.out" 2>&1; then
        bad "error fixture $code was accepted"
    elif grep -q "error\[$code\]" "$TMP/err.out"; then
        CODES_OK=$((CODES_OK + 1))
        CODES_SEEN="$CODES_SEEN $code"
    else
        bad "error fixture $code produced wrong diagnostic: $(head -1 "$TMP/err.out")"
    fi
done
if [ "$CODES_OK" -ge 14 ]; then
    ok "(a) $CODES_OK distinct named E_ANIM_* errors rejected with their own code:$CODES_SEEN"
else
    bad "(a) only $CODES_OK named E_ANIM_* error fixtures passed (need 14+)"
fi

echo "== [b] build fixtures"
"$LILAC" build tests/anim/anim_game.lila -o "$TMP/anim_game.libyte" >"$TMP/build_loop.log" 2>&1 || {
    bad "anim_game build failed: $(tail -3 "$TMP/build_loop.log" | tr '\n' ' ')"; echo "anim timeline gate: PASS=$PASS FAIL=$FAIL"; exit 1; }
"$LILAC" build tests/anim/anim_clamp.lila -o "$TMP/anim_clamp.libyte" >"$TMP/build_clamp.log" 2>&1 || {
    bad "anim_clamp build failed: $(tail -3 "$TMP/build_clamp.log" | tr '\n' ' ')"; echo "anim timeline gate: PASS=$PASS FAIL=$FAIL"; exit 1; }
ok "anim_game (loop) + anim_clamp (non-loop) fixtures build"

sram_tuple() {
    python3 - "$1" <<'PY'
import struct, sys
b = open(sys.argv[1], "rb").read()
t, h, y = struct.unpack_from("<iii", b, 0)
print(f"{t} {h} {y}")
PY
}
hash_abi() { grep -oE '0x[0-9A-Fa-f]+' "$1" | tail -n 1; }
RL="$ROOT/runtime/runner"
run_zig() { # cart, frames, tag
    local cart="$1" frames="$2" tag="$3"
    rm -f "$TMP/zig_$tag.sram"
    ( cd "$TMP" && "$RL" "$cart" --noauto --no-audio --frames "$frames" --sram "zig_$tag.sram" --state-hash-abi ) >"$TMP/zig_$tag.log" 2>&1
    local rc=$?
    [ $rc -eq 0 ] || { echo "zig rc=$rc"; return 1; }
    echo "$(sram_tuple "$TMP/zig_$tag.sram") $(hash_abi "$TMP/zig_$tag.log")"
}

echo "== [b] C AOT / LLVM AOT / Wasm SIMD parity"
prepare_aot() { # backend cart-source tag
    local be="$1" src="$2" tag="$3"
    local out="$TMP/aot_${be}_${tag}"
    mkdir -p "$out"
    ( cd "$out" || exit 1
      if [ "$be" = llvm ]; then
          "$LILAC" aot-llvm "$src" -o . >build.log 2>&1 \
              && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1
      else
          "$LILAC" aot "$src" -o . >build.log 2>&1 \
              && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1
      fi ) || { bad "AOT $be object build failed ($tag): $(tail -3 "$out/build.log" | tr '\n' ' ')"; return 1; }
    ( cd "$out" && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o \
        -O ReleaseSafe -lc -femit-bin="$out/anim_$be" ) >"$out/link.log" 2>&1 \
        || { bad "AOT $be link failed ($tag): $(tail -3 "$out/link.log" | tr '\n' ' ')"; return 1; }
    cp "$TMP/anim_${tag}.libyte" "$out/game.libyte"
}
prepare_aot c "$ROOT/tests/anim/anim_game.lila" game
prepare_aot llvm "$ROOT/tests/anim/anim_game.lila" game
run_aot() { # backend frames tag
    local be="$1" frames="$2" tag="$3"
    local out="$TMP/aot_${be}_game"
    rm -f "$out/out_$frames.sram"
    ( cd "$out" && "./anim_$be" game.libyte --noauto --no-audio --frames "$frames" --aot \
        --sram "out_$frames.sram" --state-hash-abi ) >"$out/run_$frames.log" 2>&1
    local rc=$?
    [ $rc -eq 0 ] || { echo "aot $be rc=$rc"; return 1; }
    echo "$(sram_tuple "$out/out_$frames.sram") $(hash_abi "$out/run_$frames.log")"
}
run_wasm() { # cart frames
    node scripts/anim_replay.mjs "$1" "$2"
}
PARITY_OK=1
PARITY_SUMMARY=""
for N in 2 6 12 14; do
    Z="$(run_zig anim_game.libyte $N game_$N)"
    C="$(run_aot c $N game)"
    L="$(run_aot llvm $N game)"
    WOUT="$(run_wasm "$TMP/anim_game.libyte" $N 2>"$TMP/wasm_$N.err")"; WRC=$?
    W_T="$(echo "$WOUT" | grep -oE 'tick=-?[0-9]+ h_raw=-?[0-9]+ y_raw=-?[0-9]+' | sed -E 's/tick=(-?[0-9]+) h_raw=(-?[0-9]+) y_raw=(-?[0-9]+)/\1 \2 \3/')"
    W_H="$(echo "$WOUT" | grep -oE 'hash=0x[0-9A-Fa-f]+' | cut -d= -f2)"
    W="$W_T $W_H"
    PARITY_SUMMARY="$PARITY_SUMMARY; N=$N zig=[$Z] c=[$C] llvm=[$L] wasm=[$W]"
    if [ -z "$Z" ] || [ "$Z" != "$C" ] || [ "$Z" != "$L" ] || [ "$Z" != "$W" ] || [ $WRC -ne 0 ]; then
        PARITY_OK=0
        bad "parity mismatch at N=$N: zig='$Z' c='$C' llvm='$L' wasm='$W' rc=$WRC $(cat "$TMP/wasm_$N.err")"
    fi
done
echo "   parity tuples/hashes:$PARITY_SUMMARY"
if [ $PARITY_OK -eq 1 ]; then
    Z6="$(run_zig anim_game.libyte 6 game_6)"
    ok "(b) four-runtime parity on loop clip at ticks 2,6,12,14: tick2=(2,384,512), tick6=(6,487,410), tick12=(12,128,0), tick14=(14,384,512), identical on Zig, C AOT, LLVM AOT, Wasm SIMD (hash N6 $Z6)"
else
    bad "(b) four-runtime parity failed"
fi

echo "== [c] loop wrap and end clamp exact values"
T2="$(sram_tuple "$TMP/zig_game_2.sram")"
T6="$(sram_tuple "$TMP/zig_game_6.sram")"
T12="$(sram_tuple "$TMP/zig_game_12.sram")"
T14="$(sram_tuple "$TMP/zig_game_14.sram")"
if [ "$T2" = "2 384 512" ] && [ "$T6" = "6 487 410" ]; then
    ok "(b) exact midpoint tick 2 gives h_raw=384 (1.5) y_raw=512 (2.0); tick 6 non-even interpolation gives h_raw=487 y_raw=410 (trunc toward zero)"
else
    bad "unexpected loop samples: tick2='$T2' tick6='$T6'"
fi
if [ "$T12" = "12 128 0" ] && [ "$T14" = "14 384 512" ]; then
    ok "(c) loop wrap: tick 12 wraps to key 0 (h_raw=128 y_raw=0), tick 14 wraps to tick 2 (h_raw=384 y_raw=512)"
else
    bad "unexpected loop wrap: tick12='$T12' tick14='$T14'"
fi
CL12="$(run_zig anim_clamp.libyte 12 clamp12)"
CL14="$(run_zig anim_clamp.libyte 14 clamp14)"
CLW12="$(run_wasm "$TMP/anim_clamp.libyte" 12 2>/dev/null)"
CLW14="$(run_wasm "$TMP/anim_clamp.libyte" 14 2>/dev/null)"
CL12_T="$(echo "$CL12" | cut -d' ' -f1-3)"; CL14_T="$(echo "$CL14" | cut -d' ' -f1-3)"
CLW12_T="$(echo "$CLW12" | grep -oE 'tick=-?[0-9]+ h_raw=-?[0-9]+ y_raw=-?[0-9]+' | sed -E 's/tick=(-?[0-9]+) h_raw=(-?[0-9]+) y_raw=(-?[0-9]+)/\1 \2 \3/')"
CLW14_T="$(echo "$CLW14" | grep -oE 'tick=-?[0-9]+ h_raw=-?[0-9]+ y_raw=-?[0-9]+' | sed -E 's/tick=(-?[0-9]+) h_raw=(-?[0-9]+) y_raw=(-?[0-9]+)/\1 \2 \3/')"
if [ "$CL12_T" = "12 768 1536" ] && [ "$CL14_T" = "14 768 1536" ] && [ "$CLW12_T" = "12 768 1536" ] && [ "$CLW14_T" = "14 768 1536" ]; then
    ok "(c) non-loop end clamp: tick 12 and tick 14 both clamp to duration 12 -> h_raw=768 (3.0) y_raw=1536 (6.0) on Zig and Wasm SIMD"
else
    bad "unexpected clamp: zig12='$CL12' zig14='$CL14' wasm12='$CLW12_T' wasm14='$CLW14_T'"
fi

echo "== [d,e] editor timeline pixel/edit/undo/zero-hash proofs"
EDITOR_CART="$TMP/editor_kit.libyte"
"$LILAC" build demo/editor_kit.lila -o "$EDITOR_CART" >"$TMP/editor_build.log" 2>&1
if [ -s "$EDITOR_CART" ]; then
    ok "editor cart builds fresh from demo/editor_kit.lila ($(stat -c%s "$EDITOR_CART") B)"
else
    bad "editor cart build failed: $(tail -3 "$TMP/editor_build.log" | tr '\n' ' ')"
fi
node scripts/anim_timeline_test.mjs --wasm web/lila.wasm --cart "$EDITOR_CART" >"$TMP/timeline.log" 2>&1
TRC=$?
sed 's/^/   /' "$TMP/timeline.log"
if [ $TRC -eq 0 ] && grep -q 'anim timeline checks: 11 passed / 0 failed' "$TMP/timeline.log"; then
    DRAG_LINE="$(grep -oE 'next-tick sim output differs.*' "$TMP/timeline.log" | head -1)"
    ZERO_LINE="$(grep -oE 'diff_bytes=0/[0-9]+' "$TMP/timeline.log" | head -2 | tr '\n' ' ')"
    ok "(d) drag keyframe 5 tick 4->2 changes next-tick output (pixels + state hash) and undo restores exact old tick/value + state: $DRAG_LINE"
    ok "(e) keyframe selection and playhead move change 0 hashed bytes ($ZERO_LINE)"
else
    bad "anim_timeline_test failed rc=$TRC"
fi
node scripts/anim_timeline_test.mjs --wasm web/lila.wasm --cart "$EDITOR_CART" --sabotage >"$TMP/sabotage.log" 2>&1
SAB_RC=$?
SAB_FIRST="$(head -n 1 "$TMP/sabotage.log")"
if [ $SAB_RC -ne 0 ] && [ "$SAB_FIRST" = "SABOTAGE anim-timeline landed: dragged keyframe tick expectation shifted 2 -> 5" ] \
    && grep -q 'FAIL: (d) drag moves keyframe 5 tick 4 -> 2' "$TMP/sabotage.log"; then
    ok "anti-vacuous sabotage landed first ('$SAB_FIRST'), broke proof (d) and exited $SAB_RC"
else
    bad "sabotage did not land first / did not fail (first='$SAB_FIRST' rc=$SAB_RC)"
fi
echo "   SABOTAGE first line: $SAB_FIRST"
echo "   SABOTAGE FAIL line: $(grep -m1 '^FAIL:' "$TMP/sabotage.log")"

echo "== [docs] docs/ANIM_TIMELINE.md carries format, rounding rule, errors and parity"
if grep -q 'format = "lilaanim"' docs/ANIM_TIMELINE.md \
    && grep -q 'Q24.8' docs/ANIM_TIMELINE.md \
    && grep -q 'trunc' docs/ANIM_TIMELINE.md \
    && grep -q 'E_ANIM_BAD_VERSION' docs/ANIM_TIMELINE.md \
    && grep -q '487' docs/ANIM_TIMELINE.md \
    && grep -q '384' docs/ANIM_TIMELINE.md; then
    ok "docs/ANIM_TIMELINE.md documents the format, interpolation/rounding rule, named errors and parity numbers"
else
    bad "docs/ANIM_TIMELINE.md missing required sections"
fi

echo "== sizes"
echo "   engine wasm: $(stat -c%s "$ROOT/web/lila.wasm") B ; runner: $(stat -c%s "$ROOT/runtime/runner") B"
echo "   editor cart: $(stat -c%s "$ROOT/web/editor_kit.libyte") B ; fresh $EDITOR_CART: $(stat -c%s "$EDITOR_CART" 2>/dev/null || echo 0) B"
echo "   anim_game cart: $(stat -c%s "$TMP/anim_game.libyte") B ; anim_clamp cart: $(stat -c%s "$TMP/anim_clamp.libyte") B"
echo "anim_timeline gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1

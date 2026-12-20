#!/usr/bin/env bash
# scripts/test_fsm_graph.sh — Slice 6a FSM state graph gate.
#
# Proves with real numbers:
#   (a) 14+ distinct named E_FSM_* compile-time errors, each its own code;
#   (b) a recorded input replay through the FSM gives the same current state
#       and clip time at frame N on Zig VM, C AOT, LLVM AOT and Wasm SIMD
#       (plus a bit-identical Zig --replay hash chain);
#   (c) the live FSM current state reaches the graph box highlight (pixel proof);
#   (d) editing a transition trigger in the graph inspector changes sim
#       behaviour on the next tick;
#   (e) changing graph node positions/pan changes 0 bytes of hashed c.mem;
#   plus clip-time-driven oriented box pixels, editor graph selection/pan/dirty,
#   and docs/FSM_GRAPH.md.
# Anti-vacuous: --sabotage in the Node graph test must print
# "SABOTAGE fsm-graph landed" as its FIRST line and make the test exit non-zero.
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
for f in tests/fsm/fsm_game.lila tests/fsm/fsm_game.lilafsm tests/fsm/fsm_game.lilainput \
         demo/editor_fsm.lilafsm scripts/fsm_replay.mjs scripts/fsm_graph_test.mjs \
         docs/FSM_GRAPH.md; do
    if [ -s "$ROOT/$f" ]; then ok "$f exists"; else bad "$f missing or empty"; fi
done
if grep -q 'fsm_file "editor_fsm.lilafsm"' demo/editor_kit.lila \
    && grep -q 'dom_ui_fsm_set_current' demo/editor_kit.lila \
    && grep -q 'call draw_anim_box(a)' demo/editor_kit.lila \
    && grep -q 'anim_file "editor_anim.lilaanim"' demo/editor_kit.lila \
    && grep -q 'action_pressed(#graph_pan_left)' demo/editor_kit.lila \
    && grep -q 'action_pressed(#graph_pan_right)' demo/editor_kit.lila; then
    ok "editor_kit wires fsm_file, current-state highlight, animation box and graph pan actions"
else
    bad "editor_kit FSM wiring missing"
fi

echo "== [a] named E_FSM_* compile-time errors (14+ distinct codes)"
python3 - "$TMP/errs" <<'PY'
import os, sys
d = sys.argv[1]
os.makedirs(d, exist_ok=True)
cases = [
 ("E_FSM_SYNTAX", "format = \"lilafsm\"\nversion = 1\nbroken\n"),
 ("E_FSM_MISSING_FORMAT", "version = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n"),
 ("E_FSM_BAD_FORMAT", "format = \"nope\"\nversion = 1\n"),
 ("E_FSM_MISSING_VERSION", "format = \"lilafsm\"\n"),
 ("E_FSM_BAD_VERSION", "format = \"lilafsm\"\nversion = 2\n"),
 ("E_FSM_BAD_FIELD", "format = \"lilafsm\"\nversion = 1\nbogus = 1\n"),
 ("E_FSM_MISSING_FIELD", "format = \"lilafsm\"\nversion = 1\n[[state]]\nname = \"a\"\n"),
 ("E_FSM_BAD_NUMBER", "format = \"lilafsm\"\nversion = 1\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = fast\n"),
 ("E_FSM_BAD_BOOL", "format = \"lilafsm\"\nversion = 1\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = yes\nspeed = 1.0\n"),
 ("E_FSM_BAD_NAME", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"bad name\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n"),
 ("E_FSM_BAD_SPEED", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 0.0\n"),
 ("E_FSM_BAD_CLIP", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"bad clip\"\nloop = true\nspeed = 1.0\n"),
 ("E_FSM_BAD_TRIGGER", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"a\"\ntrigger = \"bad trigger\"\n"),
 ("E_FSM_BAD_CONDITION", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"a\"\ntrigger = \"next\"\nconditions = [\"bad\"]\n"),
 ("E_FSM_DUP_STATE", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n"),
 ("E_FSM_UNKNOWN_FROM", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"b\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"z\"\nto = \"b\"\ntrigger = \"next\"\n"),
 ("E_FSM_UNKNOWN_TO", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"b\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"z\"\ntrigger = \"next\"\n"),
 ("E_FSM_UNKNOWN_INITIAL", "format = \"lilafsm\"\nversion = 1\ninitial = \"z\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n"),
 ("E_FSM_SELF_TRANSITION", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"a\"\ntrigger = \"next\"\n"),
 ("E_FSM_DUP_TRANSITION", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"b\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"b\"\ntrigger = \"next\"\n[[transition]]\nname = \"t\"\nfrom = \"b\"\nto = \"a\"\ntrigger = \"back\"\n"),
 ("E_FSM_NO_STATES", "format = \"lilafsm\"\nversion = 1\n"),
 ("E_FSM_UNKNOWN_ACTION", "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"b\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"b\"\ntrigger = \"missing_action\"\n"),
]
for code, text in cases:
    open(os.path.join(d, code + ".lilafsm"), "w").write(text)
PY
CODES="$TMP/codes.txt"
: > "$CODES"
for f in "$TMP"/errs/*.lilafsm; do
    want="$(basename "$f" .lilafsm)"
    out="$("$LILAC" fsm check "$f" --input tests/fsm/fsm_game.lilainput 2>&1)"
    rc=$?
    got="$(echo "$out" | grep -oE 'E_FSM_[A-Z_]+' | head -n 1)"
    if [ $rc -ne 0 ] && [ "$got" = "$want" ] && echo "$out" | grep -q "error\[$want\]"; then
        echo "$got" >> "$CODES"
    else
        bad "FSM error fixture $want: rc=$rc got='$got' out='$out'"
    fi
done
DISTINCT="$(sort -u "$CODES" | wc -l | tr -d ' ')"
LIST="$(sort -u "$CODES" | tr '\n' ' ')"
echo "   FSM_ERROR_CODES distinct=$DISTINCT: $LIST"
if [ "$DISTINCT" -ge 14 ]; then
    ok "(a) $DISTINCT distinct E_FSM_* named errors parsed at compile time (need 14+)"
else
    bad "(a) only $DISTINCT distinct E_FSM_* codes (need 14+): $LIST"
fi

echo "== [b] build fixture + recorded input stream"
if "$LILAC" build tests/fsm/fsm_game.lila -o "$TMP/fsm_game.libyte" >"$TMP/build.log" 2>&1 \
    && "$LILAC" fsm check tests/fsm/fsm_game.lilafsm --input tests/fsm/fsm_game.lilainput >"$TMP/fsmcheck.log" 2>&1; then
    ok "fsm_game fixture builds and .lilafsm validates against input map"
else
    bad "fsm_game build/check failed: $(tail -3 "$TMP/build.log" "$TMP/fsmcheck.log" | tr '\n' ' ')"
    echo "fsm_graph gate: PASS=$PASS FAIL=$FAIL"; exit 1
fi
python3 - > "$TMP/stream.txt" <<'PY'
rows = []
for f in range(24):
    w0 = w1 = 0
    if f in (0, 1, 2, 3): w0 |= 1 << 3          # KeyD = move_x +1
    if f in (0, 1): w0 |= 1 << 4                # KeyE = go (idle->run)
    if f in (4, 5, 6): w0 |= 1 << 6             # KeyG = jump (run->jump)
    if f in (10, 11, 12): w0 |= (1 << 0) | (1 << 16)  # KeyA + KeyQ = back (jump->idle)
    rows.append(" ".join(str(x) for x in [w0, w1, 0] + [0] * 20))
print("\n".join(rows))
PY

N=8
RL="$ROOT/runtime/runner"
( cd "$TMP" && "$RL" fsm_game.libyte --noauto --frames 24 --device stream.txt --record fsm.lir ) >"$TMP/record.log" 2>&1
if ( cd "$TMP" && "$RL" fsm_game.libyte --noauto --replay fsm.lir ) >"$TMP/replay.log" 2>&1 \
    && grep -q 'hash chain: 24/24 frames MATCH' "$TMP/replay.log"; then
    ok "Zig --replay of recorded FSM movie verifies 24/24 frames bit-identical"
else
    bad "Zig --replay failed: $(tail -4 "$TMP/replay.log" | tr '\n' ' ')"
fi

run_native() { # prefix, extra flags after binary (bin, cart, args...)
    :
}
( cd "$TMP" && "$RL" fsm_game.libyte --noauto --no-audio --frames $N --device stream.txt \
    --sram zig.sram --state-hash-abi --ppm zig.ppm ) >"$TMP/zig.log" 2>&1
( cd "$TMP" && "$RL" fsm_game.libyte --noauto --no-audio --frames 12 --device stream.txt \
    --sram zig12.sram --state-hash-abi --ppm zig12.ppm ) >"$TMP/zig12.log" 2>&1
( cd "$TMP" && "$RL" fsm_game.libyte --noauto --no-audio --frames 5 --device stream.txt \
    --ppm c5.ppm ) >"$TMP/c5.log" 2>&1
( cd "$TMP" && "$RL" fsm_game.libyte --noauto --no-audio --frames 6 --device stream.txt \
    --ppm c6.ppm ) >"$TMP/c6.log" 2>&1

sram_tuple() { python3 - "$1" <<'PY'
import struct, sys
b = open(sys.argv[1], "rb").read()
s, clip = struct.unpack_from("<ii", b, 0)
print(f"{s} {clip}")
PY
}
hash_abi() { grep -oE '0x[0-9A-Fa-f]+' "$1" | tail -n 1; }
Z_TUPLE="$(sram_tuple "$TMP/zig.sram")"
Z_HASH="$(grep -E 'state hash \(abi\):' "$TMP/zig.log" | grep -oE '0x[0-9A-Fa-f]+' | tail -n 1)"
Z12_TUPLE="$(sram_tuple "$TMP/zig12.sram")"
echo "   ZIG at N=$N state/clip_raw=$Z_TUPLE hash=$Z_HASH ; at N=12 state/clip_raw=$Z12_TUPLE"

echo "== [b] C AOT / LLVM AOT / Wasm SIMD parity"
prepare_aot() { # backend
    out="$TMP/aot_$1"
    mkdir -p "$out"
    ( cd "$out" || exit 1
      if [ "$1" = llvm ]; then
          "$LILAC" aot-llvm "$ROOT/tests/fsm/fsm_game.lila" -o . >build.log 2>&1 \
              && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1
      else
          "$LILAC" aot "$ROOT/tests/fsm/fsm_game.lila" -o . >build.log 2>&1 \
              && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1
      fi ) || { bad "AOT $1 object build failed: $(tail -3 "$out/build.log" | tr '\n' ' ')"; return 1; }
    ( cd "$out" && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o \
        -O ReleaseSafe -lc -femit-bin="$out/fsm_$1" ) >"$out/link.log" 2>&1 \
        || { bad "AOT $1 link failed: $(tail -3 "$out/link.log" | tr '\n' ' ')"; return 1; }
    cp "$TMP/fsm_game.libyte" "$out/game.libyte"
}
prepare_aot c
prepare_aot llvm
for be in c llvm; do
    out="$TMP/aot_$be"
    if [ -x "$out/fsm_$be" ]; then
        ( cd "$out" && "./fsm_$be" game.libyte --noauto --no-audio --frames $N --aot \
            --device "$TMP/stream.txt" --sram "out.sram" --state-hash-abi ) >"$out/run.log" 2>&1
        rc=$?
        tuple="$(sram_tuple "$out/out.sram" 2>/dev/null || echo 'missing')"
        h="$(grep -E 'state hash \(abi\):' "$out/run.log" | grep -oE '0x[0-9A-Fa-f]+' | tail -n 1)"
        aotline="$(grep -E '^aot: ' "$out/run.log" | tail -n 1)"
        if [ $rc -eq 0 ] && [ "$tuple" = "$Z_TUPLE" ] && [ "$h" = "$Z_HASH" ]; then
            if [ "$be" = c ]; then C_TUPLE="$tuple"; C_HASH="$h"; else L_TUPLE="$tuple"; L_HASH="$h"; fi
            echo "   ${be^^}_AOT at N=$N state/clip_raw=$tuple hash=$h ($aotline)"
        else
            bad "${be^^} AOT parity mismatch rc=$rc tuple='$tuple' hash='$h' want '$Z_TUPLE' '$Z_HASH'"
        fi
    fi
done
WOUT="$(node scripts/fsm_replay.mjs "$TMP/fsm_game.libyte" "$TMP/fsm.lir" $N 2>"$TMP/wasm.log")"
WRC=$?
W_TUPLE="$(echo "$WOUT" | grep -oE 'state=-?[0-9]+ clip_raw=-?[0-9]+' | sed -E 's/state=(-?[0-9]+) clip_raw=(-?[0-9]+)/\1 \2/')"
W_HASH="$(echo "$WOUT" | grep -oE 'hash=0x[0-9A-Fa-f]+' | cut -d= -f2)"
if [ $WRC -eq 0 ] && [ "$W_TUPLE" = "$Z_TUPLE" ] && [ "$W_HASH" = "$Z_HASH" ]; then
    echo "   WASM_SIMD at N=$N state/clip_raw=$W_TUPLE hash=$W_HASH"
    ok "(b) four-runtime parity at frame N=$N: state/clip_raw=$Z_TUPLE hash=$Z_HASH on Zig, C AOT, LLVM AOT, Wasm SIMD"
else
    bad "(b) WASM parity mismatch rc=$WRC out='$WOUT' err='$(cat "$TMP/wasm.log")' want '$Z_TUPLE' '$Z_HASH'"
fi
# Expected values from the transition schedule: frame 4 (KeyG jump just pressed) enters
# jump; speed 4 clamps at 4.0 (raw 1024) because jump is non-looping.
if [ "$Z_TUPLE" = "2 1024" ] && [ "$Z12_TUPLE" = "0 256" ]; then
    ok "(b) clip time semantics: jump non-loop clamps at clip_raw=1024 (4.0) at N=8; back to idle wraps at +1.0 -> clip_raw=256 at N=12"
else
    bad "(b) unexpected clip/state schedule: N8=$Z_TUPLE (want '2 1024') N12=$Z12_TUPLE (want '0 256')"
fi
PPMDIFF="$(python3 - "$TMP/c5.ppm" "$TMP/c6.ppm" <<'PY'
import sys
a = open(sys.argv[1], "rb").read().split(b"\n", 3)[3]
b = open(sys.argv[2], "rb").read().split(b"\n", 3)[3]
d = [i // 3 for i in range(0, min(len(a), len(b)), 3) if a[i:i+3] != b[i:i+3]]
print(len(d))
PY
)"
echo "   ANIMATION box pixels changed frame5(clip0)->frame6(clip4.0, same jump state): $PPMDIFF"
if [ "${PPMDIFF:-0}" -gt 0 ]; then
    ok "animation output: clip time drives the oriented box (same state, clip 0.0 -> 4.0 changed $PPMDIFF pixels)"
else
    bad "animation box did not change with clip time (pixels=$PPMDIFF)"
fi

echo "== [c,d,e] editor graph pixel / edit / node-position proofs"
EDITOR_CART="$TMP/editor_kit.libyte"
# The raw demo paths are relative to demo/ (scene_file/input_map/fsm_file); build
# from demo/ so local includes resolve, writing the cart to $TMP.
( cd demo && "$LILAC" build editor_kit.lila -o "$EDITOR_CART" ) >"$TMP/editor_build.log" 2>&1
if [ -s "$EDITOR_CART" ]; then
    ok "editor cart builds fresh from demo/editor_kit.lila ($(stat -c%s "$EDITOR_CART") B)"
else
    bad "editor cart build failed: $(tail -3 "$TMP/editor_build.log" | tr '\n' ' ')"
fi
node scripts/fsm_graph_test.mjs --wasm web/lila.wasm --cart "$EDITOR_CART" >"$TMP/graph.log" 2>&1
GRC=$?
cat "$TMP/graph.log" | sed 's/^/   /'
if [ $GRC -eq 0 ] && grep -q 'fsm graph checks: 11 passed / 0 failed' "$TMP/graph.log"; then
    PIX="$(grep -oE 'highlighted=1 expected=1' "$TMP/graph.log" | head -1)"
    ZERO="$(grep -oE 'diff_bytes=0/[0-9]+' "$TMP/graph.log" | head -1)"
    ok "(c,d,e) editor graph checks 11/11: highlight pixel proof, trigger edit changes next-tick behaviour, node positions change 0 hashed bytes ($ZERO; $PIX)"
else
    bad "fsm_graph_test failed rc=$GRC"
fi
node scripts/fsm_graph_test.mjs --wasm web/lila.wasm --cart "$EDITOR_CART" --sabotage >"$TMP/sabotage.log" 2>&1
SAB_RC=$?
SAB_FIRST="$(head -n 1 "$TMP/sabotage.log")"
if [ $SAB_RC -ne 0 ] && [ "$SAB_FIRST" = "SABOTAGE fsm-graph landed: graph highlight expectation shifted state 1 -> 2" ] \
    && grep -q 'FAIL: (d)' "$TMP/sabotage.log"; then
    ok "anti-vacuous sabotage landed first ('$SAB_FIRST'), broke proof (d) and exited $SAB_RC"
else
    bad "sabotage did not land first / did not fail (first='$SAB_FIRST' rc=$SAB_RC)"
fi
echo "   SABOTAGE first line: $SAB_FIRST"
echo "   SABOTAGE FAIL line: $(grep -m1 '^FAIL:' "$TMP/sabotage.log")"

echo "== sizes"
echo "   editor cart: $(stat -c%s "$ROOT/web/editor_kit.libyte") B ; fresh $EDITOR_CART: $(stat -c%s "$EDITOR_CART" 2>/dev/null || echo 0) B"
echo "   engine wasm: $(stat -c%s "$ROOT/web/lila.wasm") B ; runner: $(stat -c%s "$ROOT/runtime/runner") B"
echo "fsm_graph gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1

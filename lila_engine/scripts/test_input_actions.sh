#!/usr/bin/env bash
# scripts/test_input_actions.sh — Slice 2a: named input actions gate.
#
# Proves:
#   - demo/sample.lilainput parses; every named E_INPUT_* error fires on a
#     broken copy with file:line; the map is baked (no text/keys in cart)
#   - deadzone at exact boundaries 0, edge (0.25 -> raw 64), 1.0 and negatives
#   - buttons/edges/modifiers on the native keyboard shim; touch raw bits
#   - 4 controllers: none, one, two, four connected with merged values
#   - a recorded input stream replays to the identical hash chain on native
#     runtime/runner and on the unchanged WebAssembly web/lila.wasm (Node)
#   - web/mobile shim mapping logic + WASM pool write (Node; real browser /
#     mobile hardware is not available here and is stated in the docs)
#   - anti-vacuous: --corrupt-input deadzone/merge lands its notice first and
#     the gate's expected values fail under sabotage
#   - feature-off: tiny no-input demo bytes match main head 73916d3 and the
#     runtime Wasm bytes are unchanged
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -x "$RUNNER" ] || { echo "FAIL: no runner at $RUNNER"; exit 2; }
[ -f "$ROOT/demo/sample.lilainput" ] || { echo "FAIL: missing sample map"; exit 2; }
[ -f "$ROOT/demo/input_actions.lila" ] || { echo "FAIL: missing demo cart"; exit 2; }

DEMO="$ROOT/demo/input_actions.lila"
MAP="$ROOT/demo/sample.lilainput"
SCRIPTS="$ROOT/scripts"
cd "$TMP" || exit 2

slot() { # file index
    python3 -c 'import struct,sys;d=open(sys.argv[1],"rb").read();print(struct.unpack_from("<i",d,int(sys.argv[2])*4)[0])' "$1" "$2"
}
mkdev() { # pads-python-literal -> 23-word device line
    python3 -c 'import sys;P=eval(sys.argv[1]);w=[0,0,0]
for p in P: w.extend(p)
print(" ".join(str(x) for x in w))' "$1"
}
run_dev() { # tag frames devfile
    rm -f "$TMP/$1.sram"
    "$RUNNER" "$TMP/ia.libyte" --noauto --no-audio --frames "$2" --device "$3" --sram "$TMP/$1.sram" >"$TMP/$1.log" 2>&1
}
run_keys() { # tag frames keysfile
    rm -f "$TMP/$1.sram"
    "$RUNNER" "$TMP/ia.libyte" --noauto --no-audio --frames "$2" --keys "$3" --sram "$TMP/$1.sram" >"$TMP/$1.log" 2>&1
}

echo "-- [1] files, docs, sample map parse and canonical dump"
if [ -s "$ROOT/docs/INPUT_ACTIONS.md" ] && [ -s "$ROOT/web/input_actions.js" ] && [ -s "$SCRIPTS/input_actions_replay.mjs" ] && [ -s "$SCRIPTS/input_shim_test.mjs" ]; then
    ok "demo/sample.lilainput + demo/input_actions.lila + docs/INPUT_ACTIONS.md + web shim + script helpers exist"
else
    bad "input action files or docs missing"
fi
if grep -q '^version = 1$' "$MAP" && grep -qi 'TOML' "$ROOT/docs/INPUT_ACTIONS.md" && grep -q 'first nonzero contribution wins' "$ROOT/docs/INPUT_ACTIONS.md" && grep -q 'E_INPUT_BAD_DEADZONE' "$ROOT/docs/INPUT_ACTIONS.md"; then
    ok "schema is versioned, docs state TOML, the merge rule and named errors"
else
    bad "schema/docs version, TOML rationale, merge rule or named errors missing"
fi
if "$LILAC" input check "$MAP" >"$TMP/check.log" 2>&1 && grep -q 'PASS: .*lilainput v1, 4 action(s), 22 binding(s)' "$TMP/check.log"; then
    ok "sample map parses: $(cat "$TMP/check.log")"
else
    bad "sample map rejected: $(cat "$TMP/check.log")"
fi
if "$LILAC" input dump "$MAP" >"$TMP/dump.txt" 2>&1 \
    && grep -q 'action move_x kind=axis deadzone=0.25' "$TMP/dump.txt" \
    && grep -q 'binding fire device=keyboard key=KeyF mod=shift value=1.00' "$TMP/dump.txt"; then
    ok "canonical dump lists actions, deadzone, key modifier binding ($(wc -l < "$TMP/dump.txt") lines)"
else
    bad "canonical dump missing expected action/binding rows"
fi

echo "-- [2] every named E_INPUT_* error fires on a broken copy with file:line"
expect_err() { # code line tag (fixture on stdin)
    local code="$1" line="$2" tag="$3" f="$TMP/err_$3.lainput"
    cat >"$f"
    if "$LILAC" input check "$f" >"$TMP/err.out" 2>"$TMP/err.err"; then
        bad "$code: broken fixture '$tag' was accepted"
    elif grep -Fq "$f:$line: error[$code]:" "$TMP/err.err"; then
        ok "$code fires at $(basename "$f"):$line"
    else
        bad "$code: expected $f:$line: error[$code]:, got: $(head -1 "$TMP/err.err")"
    fi
}
expect_err E_INPUT_SYNTAX 5 syntax <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
broken line
EOF
expect_err E_INPUT_MISSING_VERSION 1 missing_version <<'EOF'
format = "lilainput"
[[action]]
name = "a"
kind = "button"
EOF
expect_err E_INPUT_BAD_VERSION 1 bad_version <<'EOF'
version = 2
[[action]]
name = "a"
kind = "button"
EOF
expect_err E_INPUT_BAD_FIELD 5 bad_field <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
bogus = 1
EOF
expect_err E_INPUT_MISSING_FIELD 5 missing_field <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
[[binding]]
EOF
expect_err E_INPUT_BAD_NUMBER 5 bad_number <<'EOF'
version = 1
[[action]]
name = "a"
kind = "axis"
deadzone = 0.123
EOF
expect_err E_INPUT_BAD_DEADZONE 5 bad_deadzone <<'EOF'
version = 1
[[action]]
name = "a"
kind = "axis"
deadzone = 1.0
EOF
expect_err E_INPUT_DUP_ACTION 6 dup_action <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
[[action]]
name = "a"
kind = "button"
EOF
expect_err E_INPUT_UNKNOWN_ACTION 6 unknown_action <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
[[binding]]
action = "b"
device = "keyboard"
key = "KeyA"
EOF
expect_err E_INPUT_UNKNOWN_DEVICE 7 unknown_device <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
[[binding]]
action = "a"
device = "mouse"
key = "KeyA"
EOF
expect_err E_INPUT_UNKNOWN_KEY 8 unknown_key <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
[[binding]]
action = "a"
device = "keyboard"
key = "KeyNope"
EOF
expect_err E_INPUT_UNKNOWN_GAMEPAD 8 unknown_gamepad <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
[[binding]]
action = "a"
device = "gamepad"
button = "nope"
EOF
expect_err E_INPUT_UNKNOWN_TOUCH 8 unknown_touch <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
[[binding]]
action = "a"
device = "touch"
area = "nope"
EOF
expect_err E_INPUT_BAD_BINDING 9 bad_binding <<'EOF'
version = 1
[[action]]
name = "a"
kind = "button"
[[binding]]
action = "a"
device = "keyboard"
key = "KeyA"
value = -1.0
EOF
CODES="E_INPUT_SYNTAX E_INPUT_MISSING_VERSION E_INPUT_BAD_VERSION E_INPUT_BAD_FIELD E_INPUT_MISSING_FIELD E_INPUT_BAD_NUMBER E_INPUT_BAD_DEADZONE E_INPUT_DUP_ACTION E_INPUT_UNKNOWN_ACTION E_INPUT_UNKNOWN_DEVICE E_INPUT_UNKNOWN_KEY E_INPUT_UNKNOWN_GAMEPAD E_INPUT_UNKNOWN_TOUCH E_INPUT_BAD_BINDING"
NCODES=$(echo $CODES | wc -w)
if [ "$NCODES" = "14" ]; then
    ok "named error fixture table covers all $NCODES codes"
else
    bad "error code table count wrong ($NCODES)"
fi

echo "-- [3] demo build + bake: runtime never sees map text/keys"
if "$LILAC" build "$DEMO" -o "$TMP/ia.libyte" >"$TMP/build.log" 2>&1 && [ -s "$TMP/ia.libyte" ]; then
    ok "built demo/input_actions.lila -> $(stat -c '%s' "$TMP/ia.libyte") B ($(grep -oE '[0-9]+ instrs, [0-9]+ fns' "$TMP/build.log" | head -1))"
else
    bad "demo build failed: $(cat "$TMP/build.log")"
fi
if ! grep -a -q 'ArrowLeft' "$TMP/ia.libyte" && ! grep -a -q 'KeyF' "$TMP/ia.libyte" && ! grep -a -q 'lilainput' "$TMP/ia.libyte"; then
    ok "cart contains no .lainput text, key names or source filename (map baked as LILA)"
else
    bad "cart unexpectedly contains input map text/key names"
fi

echo "-- [4] deadzone at exact boundaries (0, edge 0.25=64, 1.0=256, negatives)"
for pair in "0:0" "64:0" "65:65" "256:256" "-64:0" "-65:-65"; do
    raw="${pair%%:*}"; want="${pair##*:}"
    mkdev "[(0,$raw,0,0,0),(0,0,0,0,0),(0,0,0,0,0),(0,0,0,0,0)]" >"$TMP/dev.txt"
    run_dev "dz_$raw" 1 "$TMP/dev.txt"
    got="$(slot "$TMP/dz_$raw.sram" 0)"
    if [ "$got" = "$want" ]; then
        ok "left_x raw $raw -> move_x $got (deadzone edge 64)"
    else
        bad "left_x raw $raw -> move_x $got, expected $want"
    fi
done

echo "-- [5] buttons, edges, modifiers (native --keys shim) and touch raw bits"
printf '0 Space down\n' >"$TMP/k1.txt"
run_keys space_f0 1 "$TMP/k1.txt"
if [ "$(slot "$TMP/space_f0.sram" 4)" = "256" ] && [ "$(slot "$TMP/space_f0.sram" 5)" = "3" ]; then
    ok "Space frame 0: jump=1.0, flags=pressed|just_pressed (3)"
else
    bad "Space frame 0: jump=$(slot "$TMP/space_f0.sram" 4) flags=$(slot "$TMP/space_f0.sram" 5), expected 256/3"
fi
printf '0 Space down\n' >"$TMP/k2.txt"
run_keys space_f1 2 "$TMP/k2.txt"
if [ "$(slot "$TMP/space_f1.sram" 4)" = "256" ] && [ "$(slot "$TMP/space_f1.sram" 5)" = "1" ]; then
    ok "Space held to frame 1: jump=1.0, flags=pressed only (1)"
else
    bad "Space held frame 1: jump=$(slot "$TMP/space_f1.sram" 4) flags=$(slot "$TMP/space_f1.sram" 5), expected 256/1"
fi
printf '0 Space down\n2 Space up\n' >"$TMP/k3.txt"
run_keys space_rel 3 "$TMP/k3.txt"
if [ "$(slot "$TMP/space_rel.sram" 4)" = "0" ] && [ "$(slot "$TMP/space_rel.sram" 5)" = "4" ]; then
    ok "Space released at frame 2: jump=0.0, flags=just_released (4)"
else
    bad "Space release: jump=$(slot "$TMP/space_rel.sram" 4) flags=$(slot "$TMP/space_rel.sram" 5), expected 0/4"
fi
printf '0 KeyF down\n' >"$TMP/k4.txt"
run_keys fire_nomod 1 "$TMP/k4.txt"
if [ "$(slot "$TMP/fire_nomod.sram" 6)" = "0" ] && [ "$(slot "$TMP/fire_nomod.sram" 7)" = "0" ]; then
    ok "KeyF without shift does not fire (modifier checked)"
else
    bad "KeyF without shift fired: value=$(slot "$TMP/fire_nomod.sram" 6) flags=$(slot "$TMP/fire_nomod.sram" 7)"
fi
printf '0 ShiftLeft down\n0 KeyF down\n' >"$TMP/k5.txt"
run_keys fire_shift 1 "$TMP/k5.txt"
if [ "$(slot "$TMP/fire_shift.sram" 6)" = "256" ] && [ "$(slot "$TMP/fire_shift.sram" 7)" = "3" ]; then
    ok "ShiftLeft+KeyF fires: fire=1.0, flags=3"
else
    bad "ShiftLeft+KeyF: fire=$(slot "$TMP/fire_shift.sram" 6) flags=$(slot "$TMP/fire_shift.sram" 7), expected 256/3"
fi
printf '0 ArrowRight down\n' >"$TMP/k6.txt"
run_keys arrow_right 1 "$TMP/k6.txt"
if [ "$(slot "$TMP/arrow_right.sram" 0)" = "256" ] && [ "$(slot "$TMP/arrow_right.sram" 1)" = "3" ]; then
    ok "ArrowRight keyboard binding: move_x=1.0, flags=3"
else
    bad "ArrowRight: move_x=$(slot "$TMP/arrow_right.sram" 0) flags=$(slot "$TMP/arrow_right.sram" 1), expected 256/3"
fi
for area in a:4:5 b:6:7; do
    name="${area%%:*}"; rest="${area#*:}"; fslot="${rest%%:*}"; v0="${rest##*:}"
    bit=4; [ "$name" = "b" ] && bit=5
    python3 -c 'import sys;w=[0,0,1<<int(sys.argv[1]),0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0];print(" ".join(str(x) for x in w))' "$bit" >"$TMP/dev.txt"
    run_dev "touch_$name" 1 "$TMP/dev.txt"
    if [ "$(slot "$TMP/touch_$name.sram" "$fslot")" = "256" ] && [ "$(slot "$TMP/touch_$name.sram" "$v0")" = "3" ]; then
        ok "touch area '$name' sets action value 1.0, flags=3"
    else
        bad "touch area '$name': value=$(slot "$TMP/touch_$name.sram" "$fslot") flags=$(slot "$TMP/touch_$name.sram" "$v0")"
    fi
done

echo "-- [6] up to 4 controllers: none, one, two, four connected with merged values"
mkdev "[(0,0,0,0,0),(0,0,0,0,0),(0,0,0,0,0),(0,0,0,0,0)]" >"$TMP/dev.txt"
run_dev ctl_none 1 "$TMP/dev.txt"
if [ "$(slot "$TMP/ctl_none.sram" 0)" = "0" ] && [ "$(slot "$TMP/ctl_none.sram" 4)" = "0" ] && [ "$(slot "$TMP/ctl_none.sram" 5)" = "0" ]; then
    ok "no controller: neutral move_x/jump, no error"
else
    bad "no controller not neutral: move_x=$(slot "$TMP/ctl_none.sram" 0) jump=$(slot "$TMP/ctl_none.sram" 4)"
fi
mkdev "[(1,128,0,0,0),(0,0,0,0,0),(0,0,0,0,0),(0,0,0,0,0)]" >"$TMP/dev.txt"
run_dev ctl_one 1 "$TMP/dev.txt"
if [ "$(slot "$TMP/ctl_one.sram" 0)" = "128" ] && [ "$(slot "$TMP/ctl_one.sram" 4)" = "256" ] && [ "$(slot "$TMP/ctl_one.sram" 5)" = "3" ]; then
    ok "one controller: left_x 0.5 + button a -> move_x=128, jump=256 flags=3"
else
    bad "one controller: move_x=$(slot "$TMP/ctl_one.sram" 0) jump=$(slot "$TMP/ctl_one.sram" 4) flags=$(slot "$TMP/ctl_one.sram" 5)"
fi
mkdev "[(0,256,0,0,0),(1,128,0,0,0),(0,0,0,0,0),(0,0,0,0,0)]" >"$TMP/dev2.txt"
run_dev ctl_two 1 "$TMP/dev2.txt"
if [ "$(slot "$TMP/ctl_two.sram" 0)" = "256" ] && [ "$(slot "$TMP/ctl_two.sram" 4)" = "256" ] && [ "$(slot "$TMP/ctl_two.sram" 5)" = "3" ]; then
    ok "two controllers: first nonzero wins (c0 left_x=1.0 beats c1 0.5) -> move_x=256; c1 button fallback jump=256"
else
    bad "two controllers: move_x=$(slot "$TMP/ctl_two.sram" 0) jump=$(slot "$TMP/ctl_two.sram" 4), expected 256/256"
fi
mkdev "[(0,0,0,0,0),(1,128,0,0,0),(0,0,0,0,0),(0,0,0,0,0)]" >"$TMP/dev.txt"
run_dev ctl_c0_neutral 1 "$TMP/dev.txt"
if [ "$(slot "$TMP/ctl_c0_neutral.sram" 0)" = "128" ] && [ "$(slot "$TMP/ctl_c0_neutral.sram" 4)" = "256" ]; then
    ok "neutral controller 0 does not block controller 1 -> move_x=128, jump=256"
else
    bad "neutral c0 blocked c1: move_x=$(slot "$TMP/ctl_c0_neutral.sram" 0) jump=$(slot "$TMP/ctl_c0_neutral.sram" 4)"
fi
mkdev "[(0,0,0,0,0),(0,0,0,0,0),(4096,-256,0,0,0),(0,128,0,0,0)]" >"$TMP/dev4.txt"
run_dev ctl_four 1 "$TMP/dev4.txt"
if [ "$(slot "$TMP/ctl_four.sram" 0)" = "-256" ] && [ "$(slot "$TMP/ctl_four.sram" 2)" = "-256" ]; then
    ok "four controllers: c2 dpad_up + left_x=-1.0 -> move_x=-256, move_y=-256 (first nonzero)"
else
    bad "four controllers: move_x=$(slot "$TMP/ctl_four.sram" 0) move_y=$(slot "$TMP/ctl_four.sram" 2), expected -256/-256"
fi

echo "-- [7] web/mobile shim mapping + WASM pool write (Node; logic only, no hardware)"
if node "$SCRIPTS/input_shim_test.mjs" "$TMP/ia.libyte" >"$TMP/shim.log" 2>&1; then
    ok "input_shim_test: $(tail -1 "$TMP/shim.log") (keyboard bits, synthetic gamepads 0/1/2/4, touch, WASM pool write)"
else
    bad "input_shim_test failed: $(cat "$TMP/shim.log")"
fi

echo "-- [8] recorded input stream replays to identical hash chain (native + Wasm)"
python3 - "$TMP/stream.txt" <<'PY'
import sys
rows=[]
for f in range(12):
    keys_lo=keys_hi=touch=0
    if f in (0,1,2): keys_lo |= 1<<3
    if f in (2,3): keys_hi |= 1<<(37-32)
    if f==4: keys_lo |= 1<<5
    if f==4: keys_hi |= 1<<13
    if f in (5,6): touch |= 1<<5
    if f in (6,7): keys_lo |= 1<<4
    pads=[[0,0,0,0,0] for _ in range(4)]
    if f<=4: pads[0]=[1 if f>=1 else 0, [0,32,64,128,256][f] if f<5 else 0, 0, 0, 0]
    if 5<=f<=8: pads[1]=[0, -32*(f-4) if f-4<=4 else 0, 64, 0, 0]
    if f>=9: pads=[ [0,0,0,0,0], [0,0,0,0,0], [4096,-256,0,0,0], [0,128,0,0,0] ]
    w=[keys_lo,keys_hi,touch]
    for p in pads: w.extend(p)
    assert len(w)==23
    rows.append(" ".join(str(x) for x in w))
open(sys.argv[1],"w").write("\n".join(rows)+"\n")
PY
rm -f "$TMP/stream.lir" "$TMP/abi_noaudio.txt" game.wav
"$RUNNER" "$TMP/ia.libyte" --noauto --frames 12 --device "$TMP/stream.txt" --record "$TMP/stream.lir" --hashes-out "$TMP/abi_noaudio.txt" >"$TMP/rec.log" 2>&1
MSIZE="$(stat -c '%s' "$TMP/stream.lir" 2>/dev/null || echo 0)"
MVER="$(python3 -c 'import struct,sys;d=open(sys.argv[1],"rb").read();print(struct.unpack_from("<I",d,4)[0]) if len(d)>=8 else -1' "$TMP/stream.lir" 2>/dev/null || echo -1)"
MFR="$(python3 -c 'import struct,sys;d=open(sys.argv[1],"rb").read();print(struct.unpack_from("<I",d,8)[0]) if len(d)>=12 else -1' "$TMP/stream.lir" 2>/dev/null || echo -1)"
if [ "$MVER" = "4" ] && [ "$MFR" = "12" ] && [ "$MSIZE" = "1260" ]; then
    ok "recorded LIR2 v4 movie: 12 frames, 104 B/frame (1260 B) with raw device stream"
else
    bad "movie header/size wrong: ver=$MVER frames=$MFR size=$MSIZE"
fi
if "$RUNNER" "$TMP/ia.libyte" --noauto --replay "$TMP/stream.lir" >"$TMP/replay.log" 2>&1 \
    && grep -q 'hash chain: 12/12 frames MATCH' "$TMP/replay.log" \
    && grep -q 'VERDICT: PASS' "$TMP/replay.log"; then
    ok "native target runtime/runner: replay hash chain 12/12 MATCH (LIR2 v4 raw stream)"
else
    bad "native replay failed: $(grep -E 'hash chain|VERDICT|divergence' "$TMP/replay.log" | head -3)"
fi
# The guest does not pull audio; --no-audio gives the matching native ABI
# hash chain for the same raw device stream (the movie's raw words are reused).
"$RUNNER" "$TMP/ia.libyte" --noauto --no-audio --frames 12 --device "$TMP/stream.txt" --hashes-out "$TMP/abi_noaudio.txt" >/dev/null 2>&1
if node "$SCRIPTS/input_actions_replay.mjs" "$TMP/ia.libyte" "$TMP/stream.lir" "$TMP/abi_noaudio.txt" >"$TMP/wasm.log" 2>&1 \
    && grep -q 'WASM_INPUT chain 12/12 MATCH' "$TMP/wasm.log"; then
    ok "Wasm target web/lila.wasm (Node, unchanged): $(cat "$TMP/wasm.log")"
else
    bad "Wasm replay failed: $(cat "$TMP/wasm.log")"
fi

echo "-- [9] anti-vacuous: sabotage lands first and breaks the gate's numbers"
"$LILAC" build "$DEMO" -o "$TMP/ia_sab_dz.libyte" --corrupt-input deadzone >"$TMP/sab_dz.log" 2>&1
FIRST_DZ="$(head -1 "$TMP/sab_dz.log")"
NEED_DZ="CORRUPT input: action 'move_x' deadzone 0.25 -> 0.0 (sabotage landed)"
if [ "$FIRST_DZ" = "$NEED_DZ" ]; then
    ok "deadzone sabotage landed: $FIRST_DZ"
else
    bad "deadzone sabotage notice missing/wrong first line: '$FIRST_DZ'"
fi
mkdev "[(0,64,0,0,0),(0,0,0,0,0),(0,0,0,0,0),(0,0,0,0,0)]" >"$TMP/dev.txt"
rm -f "$TMP/sab_dz.sram" "$TMP/clean_dz.sram"
"$RUNNER" "$TMP/ia_sab_dz.libyte" --noauto --no-audio --frames 1 --device "$TMP/dev.txt" --sram "$TMP/sab_dz.sram" >/dev/null 2>&1
"$RUNNER" "$TMP/ia.libyte" --noauto --no-audio --frames 1 --device "$TMP/dev.txt" --sram "$TMP/clean_dz.sram" >/dev/null 2>&1
CLEAN="$(slot "$TMP/clean_dz.sram" 0)"; SAB="$(slot "$TMP/sab_dz.sram" 0)"
if [ "$CLEAN" = "0" ] && [ "$SAB" = "64" ]; then
    ok "deadzone sabotage changes edge raw 64: clean move_x=0, sabotaged=64 (gate check would fail)"
else
    bad "deadzone sabotage did not move edge: clean=$CLEAN sabotaged=$SAB (expected 0/64)"
fi
"$LILAC" build "$DEMO" -o "$TMP/ia_sab_mg.libyte" --corrupt-input merge >"$TMP/sab_mg.log" 2>&1
FIRST_MG="$(head -1 "$TMP/sab_mg.log")"
NEED_MG="CORRUPT input: merge rule first-nonzero -> last-nonzero (sabotage landed)"
if [ "$FIRST_MG" = "$NEED_MG" ]; then
    ok "merge sabotage landed: $FIRST_MG"
else
    bad "merge sabotage notice missing/wrong first line: '$FIRST_MG'"
fi
rm -f "$TMP/sab_mg.sram" "$TMP/clean_mg.sram"
"$RUNNER" "$TMP/ia_sab_mg.libyte" --noauto --no-audio --frames 1 --device "$TMP/dev2.txt" --sram "$TMP/sab_mg.sram" >/dev/null 2>&1
"$RUNNER" "$TMP/ia.libyte" --noauto --no-audio --frames 1 --device "$TMP/dev2.txt" --sram "$TMP/clean_mg.sram" >/dev/null 2>&1
CLEAN_M="$(slot "$TMP/clean_mg.sram" 0)"; SAB_M="$(slot "$TMP/sab_mg.sram" 0)"
if [ "$CLEAN_M" = "256" ] && [ "$SAB_M" = "128" ]; then
    ok "merge sabotage changes two-controller move_x: clean=256, sabotaged=128 (gate check would fail)"
else
    bad "merge sabotage did not move result: clean=$CLEAN_M sabotaged=$SAB_M (expected 256/128)"
fi

echo "-- [10] feature-off: tiny no-input bytes and runtime Wasm unchanged from head 73916d3"
cat >"$TMP/tiny.lila" <<'EOF'
game { title: "TINY"  width: 64  height: 64  wrap: false  capacity { entities: 16 } }
fn init() { }
fn update() { }
fn draw() { }
EOF
"$LILAC" build "$TMP/tiny.lila" -o "$TMP/tiny.libyte" >"$TMP/tiny.log" 2>&1
TINY_BYTES="$(stat -c '%s' "$TMP/tiny.libyte" 2>/dev/null || echo 0)"
TINY_SHA="$(sha256sum "$TMP/tiny.libyte" 2>/dev/null | cut -d' ' -f1)"
if [ "$TINY_BYTES" = "108" ] && [ "$TINY_SHA" = "d15544cbaa0bdb86101687ccb92de1354e96d6674c6b3a6fadb956731ddabbd5" ]; then
    ok "tiny no-input demo: 108 B, sha256 ${TINY_SHA:0:16}... matches main head 73916d3"
else
    bad "tiny no-input demo changed: ${TINY_BYTES} B sha ${TINY_SHA:-missing}"
fi
WB="$(stat -c '%s' "$ROOT/web/lila.wasm" 2>/dev/null || echo 0)"
RB="$(stat -c '%s' "$ROOT/runtime/wasm.wasm" 2>/dev/null || echo 0)"
WSHA="$(sha256sum "$ROOT/web/lila.wasm" 2>/dev/null | cut -d' ' -f1)"
RSHA="$(sha256sum "$ROOT/runtime/wasm.wasm" 2>/dev/null | cut -d' ' -f1)"
if [ "$WB" = "983715" ] && [ "$RB" = "983715" ] && [ "$WSHA" = "cd8f103023376393a5c6d200415181d695d6799cfd2262cea61815f280a60d35" ] && [ "$RSHA" = "$WSHA" ]; then
    ok "runtime Wasm feature-off unchanged: web/lila.wasm + runtime/wasm.wasm 983,715 B, sha256 ${WSHA:0:16}..."
else
    bad "runtime Wasm changed: web=$WB runtime=$RB sha=${WSHA:-missing}/${RSHA:-missing}"
fi
if git -C "$ROOT/.." diff --quiet 73916d3 -- lila_engine/web/lila.wasm lila_engine/runtime/wasm.wasm 2>/dev/null \
    && ! grep -q 'input_actions' "$ROOT/runtime/src/wasm.zig" "$ROOT/runtime/src/engine.zig" "$ROOT/runtime/src/vm.zig"; then
    ok "git diff 73916d3 -- web/lila.wasm runtime/wasm.wasm empty; Wasm sources do not import the native input helper"
else
    bad "runtime Wasm bytes or source imports differ from feature-off baseline"
fi

echo
echo "test_input_actions: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

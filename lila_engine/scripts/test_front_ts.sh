#!/usr/bin/env bash
# scripts/test_front_ts.sh — the TypeScript frontend's acceptance gate.
#
# 1. Builds EVERY example in demo/front/*.ts with the real compiler, and runs
#    `lilac front --emit-lila` on each (which also proves the emitted LILA
#    compiles: the verb runs it through the parser, checker and codegen).
# 2. Checks that a handful of things that CANNOT fit LILA stay loud — a named
#    rejection with a fix, never a crash and never a false pass.
#
# Any failure prints the file and the compiler's message, and exits non-zero.
#
#   scripts/test_front_ts.sh
#   LILAC=/path/to/lilac scripts/test_front_ts.sh
#
# Needs the compiler built once:  cd compiler && cargo build --release

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"

if [ ! -x "$LILAC" ]; then
    echo "error: no lilac at '$LILAC'" >&2
    echo "       build it first: cd compiler && cargo build --release" >&2
    exit 2
fi

cd "$ROOT" || exit 2

n=0
fail=0
for f in demo/front/*.ts; do
    [ -e "$f" ] || continue
    n=$((n + 1))

    out="$("$LILAC" front "$f" --emit-lila 2>&1)"
    if [ $? -ne 0 ]; then
        echo "FAIL front $f"
        echo "$out" | sed 's/^/    /'
        fail=$((fail + 1))
        continue
    fi

    out="$("$LILAC" build "$f" 2>&1)"
    if [ $? -ne 0 ]; then
        echo "FAIL build $f"
        echo "$out" | sed 's/^/    /'
        fail=$((fail + 1))
        continue
    fi

    echo "ok   $f  ($(echo "$out" | head -1 | sed 's/.*(\(.*\)).*/\1/'))"
done

# ---- Math.atan2 must WORK: it lands on the CORDIC opcode -------------------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat >"$TMP/atan2.ts" <<'EOF'
let dx = 0.0;
let dy = 0.0;
function update() {
    dx = 1.0;
    dy = 2.0;
    const aim = Math.atan2(dy - 32.0, dx - 48.0);
    const sx = Math.sin(aim);
    const rad = Lila.rad(aim);
    dy = dy + sx + rad + Math.hypot(dx, dy, 4.0);
}
EOF
wired=0
out="$("$LILAC" front "$TMP/atan2.ts" --emit-lila 2>&1)"
if [ $? -ne 0 ]; then
    echo "FAIL atan2: Math.atan2 must be accepted"
    echo "$out" | sed 's/^/    /'
    fail=$((fail + 1))
elif ! echo "$out" | grep -Eq "atan2\(|__f32atan2\("; then    echo "FAIL atan2: the emitted LILA does not call atan2(...)"
    echo "$out" | sed 's/^/    /'
    fail=$((fail + 1))
elif ! "$LILAC" build "$TMP/atan2.ts" >/dev/null 2>&1; then
    echo "FAIL atan2: the emitted LILA does not compile"
    fail=$((fail + 1))
else
    wired=$((wired + 1))
    echo "ok   Math.atan2 -> atan2 (builds, emits the intrinsic)"
fi

# ---- --error-format json: one valid object per line, no panic ------------
json=0
printf 'function update( {\n' >"$TMP/broken.ts"
out="$("$LILAC" front "$TMP/broken.ts" --error-format json 2>&1)"
if [ $? -eq 0 ]; then
    echo "FAIL json: a malformed file must fail"
    fail=$((fail + 1))
elif echo "$out" | grep -qi "panicked"; then
    echo "FAIL json: the frontend crashed on a malformed file"
    fail=$((fail + 1))
elif ! echo "$out" | grep -q '^{"file":".*","line":[0-9]*,"column":[0-9]*,"code":".*","law":".*","message":".*","note":".*"}$'; then
    echo "FAIL json: the diagnostic is not one JSON object with the seven keys"
    echo "$out" | sed 's/^/    /'
    fail=$((fail + 1))
else
    json=$((json + 1))
    echo "ok   --error-format json (malformed file -> one valid object)"
fi

# ---- the rejects that must stay loud, each with a plain fix ----------------
rejects=0
expect_reject() { # name, marker in the message, source
    local name="$1" marker="$2" src="$3"
    local f="$TMP/$name.ts" out
    printf '%s\n' "$src" >"$f"
    out="$("$LILAC" front "$f" 2>&1)"
    if [ $? -eq 0 ]; then
        echo "FAIL reject $name — the frontend accepted it"
        fail=$((fail + 1))
        return
    fi
    if echo "$out" | grep -qi "panicked"; then
        echo "FAIL reject $name — the frontend crashed"
        echo "$out" | sed 's/^/    /'
        fail=$((fail + 1))
        return
    fi
    if ! echo "$out" | grep -q "$marker"; then
        echo "FAIL reject $name — the message does not say '$marker'"
        echo "$out" | sed 's/^/    /'
        fail=$((fail + 1))
        return
    fi
    rejects=$((rejects + 1))
    echo "ok   reject $name"
}

expect_reject host_object "no method" \
    'function update() { let o = 1.0; o.step(); }'
expect_reject string_value "textSource" \
    'const label = "SCORE";'
expect_reject template_value "template literal" \
    'function update() { let s = `hi ${1}`; }'
expect_reject destructure_rest "rest element" \
    'function update() { const p = { x: 1.0, y: 2.0 }; const { x, ...rest } = p; }'
expect_reject default_nonliteral "must be a literal" \
    'function f(a: number = foo()) { return a; } function update() { let x = f(); }'
expect_reject default_not_trailing "required parameter follows" \
    'function f(a: number = 2, b: number) { return a + b; } function update() { let x = f(1, 2); }'

# ---- Slice 3: general TS lowering accepts closures, new in functions and
# switch fallthrough, and proves it lowered them through the verified SSA path.
accepts=0
expect_general_accept() { # name, source
    local name="$1" src="$2"
    local f="$TMP/$name.ts" out
    printf '%s\n' "$src" >"$f"
    if ! out="$("$LILAC" front "$f" --emit-lila 2>&1)"; then
        echo "FAIL accept $name — front rejected it"
        echo "$out" | sed 's/^/    /'
        fail=$((fail + 1)); return
    fi
    if ! echo "$out" | grep -q "general TS LILA"; then
        echo "FAIL accept $name — not routed through general TS lowering"
        echo "$out" | sed 's/^/    /'
        fail=$((fail + 1)); return
    fi
    if ! "$LILAC" build "$f" >/dev/null 2>&1; then
        echo "FAIL accept $name — build failed"
        fail=$((fail + 1)); return
    fi
    accepts=$((accepts + 1))
    echo "ok   accept $name"
}
expect_general_accept closure \
    'function update() { let k = 2; const f = (x: number) => x * k; }'
expect_general_accept new_in_function \
    'class B { x: number = 0; } function update() { let b = new B(); }'
expect_general_accept switch_fallthrough \
    'function update() { let d = 1; switch (d) { case 1: d += 1; case 2: d += 2; break; } }'

# ---- a WARNING is not an error: recursion over a local array ----------------
# The local-array lowering never allocates (the cells are cart state), so a fn
# that calls itself shares them. That builds, and says so.
cat >"$TMP/recur.ts" <<'EOF'
function burst(n: number) {
    const tmp = [1.0, 2.0];
    if (n > 0) { burst(n - 1); }
}
function update() { burst(3); }
EOF
warns=0
out="$("$LILAC" build "$TMP/recur.ts" 2>&1)"
if [ $? -ne 0 ]; then
    echo "FAIL warn: a recursive fn with a local array must still build"
    echo "$out" | sed 's/^/    /'
    fail=$((fail + 1))
elif ! echo "$out" | grep -q "warning\[law-3/collections\]"; then
    echo "FAIL warn: no warning for a recursive fn with a local array"
    echo "$out" | sed 's/^/    /'
    fail=$((fail + 1))
elif ! echo "$out" | grep -q "declares a local array and calls itself"; then
    echo "FAIL warn: the warning does not say what is wrong"
    echo "$out" | sed 's/^/    /'
    fail=$((fail + 1))
else
    warns=$((warns + 1))
    echo "ok   warn recursion with a local array"
fi

# ---- debug-json must SPLICE `include`, in the order the language runs -------
# A cart with one `include` must give the SAME debug-json as the same cart
# written out flat at the directive's place. `lilac debug-json` read the file
# directly, so the parser saw the literal directive line and died with
# "expected a top-level declaration" — this leg is the oracle for the fix.
INC_SPLIT=demo/test_include_order_split.lila
INC_FLAT=demo/test_include_order_flat.lila

"$LILAC" debug-json "$INC_FLAT" >"$TMP/inc_flat.json" 2>"$TMP/inc_flat.err"
if [ $? -ne 0 ]; then
    echo "FAIL: include order — the flat oracle cart does not compile"
    sed 's/^/    /' "$TMP/inc_flat.err"
    fail=$((fail + 1))
fi

check_include_order() {
    rm -f "$TMP/inc_split.json"
    if ! "$LILAC" debug-json "$1" >"$TMP/inc_split.json" 2>"$TMP/inc_split.err"; then
        echo "FAIL: include order — debug-json failed on $1: $(head -1 "$TMP/inc_split.err")"
        return 1
    fi
    if ! cmp -s "$TMP/inc_split.json" "$TMP/inc_flat.json"; then
        echo "FAIL: include order — $1 does not match the flat cart"
        return 1
    fi
    return 0
}

inc_json=0
if out="$(check_include_order "$INC_SPLIT")"; then
    echo "ok   include order  ($(grep -o '"n":"[a-z_]*"' "$TMP/inc_split.json" | sed 's/"n":"//; s/"//' | tr '\n' ' '))"
    inc_json=$((inc_json + 1))
else
    echo "$out"
    fail=$((fail + 1))
fi

# Corruption: move the directive to the END of the cart. The included fns then
# run after update/draw, so the JSON must differ and the check must say so by
# name. A leg that cannot fail is not a leg.
INC_BAD="$TMP/inc_moved.lila"
cp demo/test_include_order_lib.lila "$TMP/test_include_order_lib.lila"
{
    grep -v '^include ' "$INC_SPLIT"
    echo 'include "test_include_order_lib.lila"'
} >"$INC_BAD"
out="$(check_include_order "$INC_BAD")"
case "$out" in
    *"FAIL: include order"*)
        echo "ok   include order corruption caught (directive moved to the end)"
        inc_json=$((inc_json + 1))
        ;;
    *)
        echo "FAIL: include order corruption NOT caught — moving the directive to the end changed nothing"
        fail=$((fail + 1))
        ;;
esac

# ---- wavfit must ANSWER for a silent WAV ----------------------------------
# A silent file is valid audio: it measures peak 0 and RMS 0, the tool says
# the file is silent, and it exits 0. It used to exit 1 with
# "wav is (near) silent".
wavfit_silence() {
    out="$("$LILAC" wavfit "$1" 2>&1)"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "FAIL: wavfit silent — exit $rc on $1: $(echo "$out" | head -1)"
        return 1
    fi
    if ! echo "$out" | grep -q "peak 0"; then
        echo "FAIL: wavfit silent — no 'peak 0' in: $(echo "$out" | head -1)"
        return 1
    fi
    if ! echo "$out" | grep -q "rms 0"; then
        echo "FAIL: wavfit silent — no 'rms 0' in: $(echo "$out" | head -1)"
        return 1
    fi
    if ! echo "$out" | grep -qi "silent"; then
        echo "FAIL: wavfit silent — the report does not say the file is silent"
        return 1
    fi
    return 0
}

wavfit_ok=0
out="$(wavfit_silence game.wav)"
if [ -z "$out" ]; then
    echo "ok   wavfit silence  (peak 0 rms 0, exit 0)"
    wavfit_ok=$((wavfit_ok + 1))
else
    echo "$out"
    fail=$((fail + 1))
fi

# Corruption: one loud sample in a copy of the same file. The check must then
# fail by name — a leg that cannot fail is not a leg.
if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import struct,sys;b=bytearray(open("game.wav","rb").read());i=b.find(b"data");assert i>0,sys.exit("no data chunk");b[i+8:i+10]=struct.pack("<h",20000);open(sys.argv[1],"wb").write(b)' "$TMP/loud.wav"
    out="$(wavfit_silence "$TMP/loud.wav")"
    case "$out" in
        *"FAIL: wavfit silent"*)
            echo "ok   wavfit silence corruption caught (one loud sample in the copy)"
            wavfit_ok=$((wavfit_ok + 1))
            ;;
        *)
            echo "FAIL: wavfit silence corruption NOT caught — a loud sample still reads peak 0"
            fail=$((fail + 1))
            ;;
    esac
else
    echo "FAIL: wavfit silence corruption NOT caught — python3 is missing, the loud copy was not made"
    fail=$((fail + 1))
fi

echo
if [ "$n" -lt 5 ]; then
    echo "FAIL: expected at least 5 TypeScript examples in demo/front/, found $n"
    exit 1
fi
if [ "$fail" -ne 0 ]; then
    echo "FAIL: $fail of $n examples / $rejects rejections did not behave"
    exit 1
fi
echo "PASS: all $n TypeScript examples build to .libyte; $wired atan2 wiring; $json json format; $rejects rejections stay loud; $accepts general-TS accepts; $warns warning checked; $inc_json include-order checks; $wavfit_ok wavfit-silence checks"

#!/usr/bin/env bash
# scripts/test_state_gate.sh — v90 STATE GATE: the byte-identity proof the zip
# does not ship.
#
# The original engine suites (`runtime/src/test_*.zig`, incl. test_map) are
# ABSENT from this checkout, so this gate stands in for them: it boots real
# demo carts through the native runner, records the per-frame state-hash chain
# (`--record` -> LIR2 movie), and compares the sampled hashes against a golden
# made from the CURRENT tree. Any change that moves simulation state — a moved
# arena, a hashing bug, a snapshot bug — changes a hash and fails here.
#
#   scripts/test_state_gate.sh --bless     rewrite the golden (ONLY when a
#                                          state change is intended and
#                                          reviewed)
#   scripts/test_state_gate.sh             compare against the golden
#
# Needs: compiler/target/release/lilac, runtime/runner (built by
# scripts/build_engine.sh), python3. Under 2 minutes.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
GOLDEN="$ROOT/runtime/state_golden.txt"
SNAP_GOLDEN="$ROOT/runtime/snapshot_golden.txt"
FRAMES=300
STEP=10
SNAP_FRAMES="0 100 200"

CARTS="diff_core micro test_states_fixture"

bless=0
[ "${1:-}" = "--bless" ] && bless=1

if [ ! -x "$LILAC" ]; then
    echo "error: no lilac at '$LILAC' — (cd compiler && cargo build --release)" >&2
    exit 2
fi
if [ ! -x "$RUNNER" ]; then
    # v92 6.22: goldens were recorded with MEM_MB=2; build that profile.
    echo "no runner — building it with mem_mb=2 (golden profile)"
    ( cd "$ROOT" && bash scripts/build_engine.sh mem_mb=2 >/dev/null 2>&1 || true )
    [ -x "$RUNNER" ] || { echo "error: cannot build the runner" >&2; exit 2; }
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
OUT="$TMP/hashes.txt"
SOUT="$TMP/snaps.txt"
: >"$OUT"
: >"$SOUT"

for name in $CARTS; do
    cart="$TMP/$name.libyte"
    "$LILAC" build "$ROOT/demo/$name.lila" -o "$cart" >/dev/null 2>&1 \
        || { echo "FAIL: cannot build demo/$name.lila"; exit 1; }
    ( cd "$TMP" && "$RUNNER" "$cart" --frames "$FRAMES" --record "$TMP/$name.lir" \
        >"$TMP/$name.log" 2>&1 ) \
        || { echo "FAIL: runner failed on demo/$name.lila"; tail -5 "$TMP/$name.log"; exit 1; }
    # one boot PER snapshot: the runner keeps a single --snapshot file
    for f in $SNAP_FRAMES; do
        sf="$TMP/$name.$f.snap"
        ( cd "$TMP" && "$RUNNER" "$cart" --frames "$FRAMES" --snapshot "$sf@$f" \
            >"$TMP/$name.$f.log" 2>&1 ) \
            || { echo "FAIL: snapshot run failed at frame $f for $name"; tail -5 "$TMP/$name.$f.log"; exit 1; }
        [ -s "$sf" ] || { echo "FAIL: no snapshot at frame $f for $name"; tail -5 "$TMP/$name.$f.log"; exit 1; }
        h="$(sha256sum "$sf" | cut -d' ' -f1)"
        echo "$name $f $h" >>"$SOUT"
    done
    python3 - "$TMP/$name.lir" "$name" "$STEP" >>"$OUT" <<'PY' || { echo "FAIL: cannot parse $name.lir"; exit 1; }
import struct, sys
path, name, step = sys.argv[1], sys.argv[2], int(sys.argv[3])
b = open(path, "rb").read()
if b[:4] != b"LIR2":
    sys.exit("bad magic")
version, n = struct.unpack("<II", b[4:12])
if version != 3:
    sys.exit("unexpected movie version %d" % version)
if len(b) != 12 + n * 12:
    sys.exit("bad movie length")
for i in range(0, n, step):
    (inp, h) = struct.unpack("<IQ", b[12 + i * 12:12 + (i + 1) * 12])
    print("%s %3d %016x" % (name, i, h))
PY
done

n="$(wc -l <"$OUT")"
sn="$(wc -l <"$SOUT")"
if [ "$n" -lt 3 ] || [ "$sn" -lt 3 ]; then
    echo "FAIL: produced $n hash samples and $sn snapshot hashes"
    exit 1
fi

if [ "$bless" -eq 1 ]; then
    cp "$OUT" "$GOLDEN"
    cp "$SOUT" "$SNAP_GOLDEN"
    echo "PASS: blessed $n hash samples + $sn snapshot hashes"
    exit 0
fi

if [ ! -s "$GOLDEN" ] || [ ! -s "$SNAP_GOLDEN" ]; then
    echo "FAIL: missing golden (runtime/state_golden.txt + runtime/snapshot_golden.txt); run --bless once and commit both" >&2
    exit 1
fi

bad=0
if diff -u "$GOLDEN" "$OUT" >"$TMP/diff.txt"; then
    :
else
    echo "FAIL: the state-hash chain moved"
    grep -E '^[-+][^-+]' "$TMP/diff.txt" | head -4 | sed 's/^/  /'
    bad=1
fi
if diff -u "$SNAP_GOLDEN" "$SOUT" >"$TMP/sdiff.txt"; then
    :
else
    echo "FAIL: the snapshot bytes moved"
    grep -E '^[-+][^-+]' "$TMP/sdiff.txt" | head -4 | sed 's/^/  /'
    bad=1
fi
if [ "$bad" -eq 0 ]; then
    echo "PASS: $n hashes match the golden ($FRAMES frames x 3 carts, every $STEP)"
    echo "PASS: $sn snapshot hashes match the golden (frames $SNAP_FRAMES)"
    exit 0
fi

# the first differing frame, in plain words
first="$(grep -m1 '^[-+][^-+]' "$TMP/diff.txt" | head -1)"
echo "FAIL: the state-hash chain moved"
grep -E '^[-+][^-+]' "$TMP/diff.txt" | head -4 | sed 's/^/  /'
echo "  (first difference above: golden '-' vs now '+')"
exit 1

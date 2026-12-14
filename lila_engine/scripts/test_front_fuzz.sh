#!/usr/bin/env bash
# scripts/test_front_fuzz.sh — Q10: the fuzzed TypeScript front end must stay
# at its recorded result.
#
# The corpus is a pure function of a fixed seed (20261214, 200 files):
# scripts/fuzz_front_ts.py writes it, and this gate requires the committed
# files to equal what the generator makes — so a drifting corpus fails, and so
# does a result that is not the one on record.
#
# Three steps per corpus file, in order: `lilac front`, `lilac front
# --emit-lila`, `lilac build`. A crash (a panic), a hang, or a result that
# differs from demo/fuzz/expected.tsv is a finding.
#
# Plus the named fixtures (demo/fuzz/cases/) with EXACT messages, and the
# teeth: a mutated expectation table must make the check fail by name.
#
# Usage: scripts/test_front_fuzz.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${TMPDIR:-/tmp}/front_fuzz_gate"
rm -rf "$OUT"; mkdir -p "$OUT"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }

if [ ! -x "$LILAC" ]; then
    echo "front fuzz gate: FAIL — no lilac at $LILAC (cd compiler && cargo build --release)"
    exit 1
fi

echo "== front fuzz gate =="

# ---- 1. the corpus: count pinned, generator == disk, every row on record ----
if python3 scripts/fuzz_front_ts.py --check > "$OUT/check.log" 2>&1; then
    if grep -q "200 files, 200 rows" "$OUT/check.log"; then
        ok "corpus: $(grep -o '200 files, 200 rows' "$OUT/check.log") — every file at its recorded result"
    else
        bad "the corpus count is not the pinned 200: $(tail -1 "$OUT/check.log")"
    fi
else
    bad "the corpus check failed"; sed 's/^/       /' "$OUT/check.log" | tail -5
fi
COUNT="$(ls demo/fuzz/corpus/*.ts 2>/dev/null | wc -l)"
if [ "$COUNT" = "200" ]; then
    ok "corpus file count on disk: $COUNT"
else
    bad "corpus file count on disk is $COUNT, want 200 (an empty corpus cannot pass)"
fi

# ---- 2. the named fixtures, with EXACT messages ----------------------------
front_out() { # front_out <file>  -> writes $OUT/f.log, echoes the exit code
    "$LILAC" front "$1" > "$OUT/f.log" 2>&1
    echo $?
}

# 2a. the open law: an int global written with a decimal is rejected by NAME
RC="$(front_out demo/fuzz/cases/int_decimal_write.ts)"
if [ "$RC" = "1" ] \
   && grep -qF 'error[law-2/numbers]: global `n` is an integer (u16) but this write produces a decimal — LILA never narrows a decimal into an integer silently' "$OUT/f.log" \
   && grep -qF 'int_decimal_write.ts:8' "$OUT/f.log"; then
    ok "fixture int_decimal_write: exit 1, law-2/numbers at the host line"
else
    bad "fixture int_decimal_write: want exit 1 + the law-2/numbers line at :8 (got exit $RC)"
    sed 's/^/       /' "$OUT/f.log" | head -3
fi

# 2b. the fixed array-cell cast: the emitted text says fixed(a)
RC="$(front_out demo/fuzz/cases/array_cell_float.ts)"
"$LILAC" front demo/fuzz/cases/array_cell_float.ts --emit-lila > "$OUT/emit_array.lila" 2>&1
if [ "$RC" = "0" ] && grep -qxF "  arr[0] = fixed(a);" "$OUT/emit_array.lila"; then
    ok "fixture array_cell_float: emits 'arr[0] = fixed(a);' and builds"
else
    bad "fixture array_cell_float: want exit 0 and the fixed(a) cell write (got exit $RC)"
fi

# 2c. the fma zero is spelled f32(0.0), and the file builds
RC="$(front_out demo/fuzz/cases/fma_zero.ts)"
"$LILAC" front demo/fuzz/cases/fma_zero.ts --emit-lila > "$OUT/emit_fma.lila" 2>&1
if [ "$RC" = "0" ] \
   && grep -qF "f32(0.0) - x" "$OUT/emit_fma.lila" \
   && "$LILAC" build demo/fuzz/cases/fma_zero.ts >/dev/null 2>&1; then
    ok "fixture fma_zero: emits 'f32(0.0) - x' and builds"
else
    bad "fixture fma_zero: want exit 0, the f32(0.0) zero and a build (got exit $RC)"
fi

# 2d. malformed input never panics: a named front/syntax diagnostic each time
check_corrupt() { # check_corrupt <file> <message marker>
    local rc
    rc="$(front_out "$1")"
    if [ "$rc" = "0" ]; then
        bad "corrupt $(basename "$1"): the front end accepted a malformed file"
        return
    fi
    if grep -qi "panicked" "$OUT/f.log"; then
        bad "corrupt $(basename "$1"): the front end CRASHED"; sed 's/^/       /' "$OUT/f.log" | head -3
        return
    fi
    if grep -qF "error[front/syntax]" "$OUT/f.log" && grep -qF "$2" "$OUT/f.log"; then
        ok "corrupt $(basename "$1"): $(head -1 "$OUT/f.log" | cut -c1-70)"
    else
        bad "corrupt $(basename "$1"): want front/syntax saying '$2'"
        sed 's/^/       /' "$OUT/f.log" | head -3
    fi
}
check_corrupt demo/fuzz/cases/corrupt_unterminated.ts "unterminated template literal"
check_corrupt demo/fuzz/cases/corrupt_stray_char.ts "unexpected character '@'"
check_corrupt demo/fuzz/cases/corrupt_bigint.ts "BigInt literals"

# ---- 3. TEETH: a flipped expectation must fail by name ----------------------
# Copy the table and turn one CLEAN row into a wrong status. The same check
# must then refuse the file by name — a check that cannot fail is not a check.
cp demo/fuzz/expected.tsv "$OUT/mutated.tsv"
python3 - "$OUT/mutated.tsv" <<'PY'
import sys
p = sys.argv[1]
rows = open(p).read().splitlines()
for i, r in enumerate(rows):
    parts = r.split("\t")
    if len(parts) >= 3 and parts[2] == "clean":
        parts[2] = "front-fail"          # the lie
        parts[3] = "warning: the gate did not notice"
        rows[i] = "\t".join(parts)
        open(p, "w").write("\n".join(rows) + "\n")
        print("mutated row:", parts[0])
        break
PY
if python3 scripts/fuzz_front_ts.py --check --expect "$OUT/mutated.tsv" > "$OUT/mutated.log" 2>&1; then
    bad "teeth: a flipped expectation PASSED — the corpus check has no teeth"
else
    if grep -q "did not behave" "$OUT/mutated.log"; then
        ok "teeth: $(grep -m1 'did not behave' "$OUT/mutated.log")"
    else
        bad "teeth: the mutated table failed, but not by name: $(tail -1 "$OUT/mutated.log")"
    fi
fi

echo
if [ "$FAIL" -eq 0 ]; then
    echo "front fuzz gate: ALL GREEN ($PASS checks)"; exit 0
fi
echo "front fuzz gate: FAIL ($PASS ok, $FAIL failed)"; exit 1

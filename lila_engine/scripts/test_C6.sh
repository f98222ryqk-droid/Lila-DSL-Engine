#!/usr/bin/env bash
# scripts/test_C6.sh — cross-platform gate worker pool gate.
#
# Proves with synthetic gates in a temp directory (fast, no compiler needed):
#   1. normal run: all gates PASS, exit 0, per-gate timings, machine-readable
#      JSON summary with schema/total/passed/failed/timeout/duration_ms/gates;
#   2. real parallelism: 3 gates sleeping 0.4s with --jobs 3 finish faster
#      than the sum of their own measured durations;
#   3. failure detection: one gate exits 1 -> pool exits 1, summary has
#      failed=1 and that gate status FAIL rc=1;
#   4. timeout: gate sleeps 5s with --timeout 1 -> status TIMEOUT rc=124,
#      pool exits 1;
#   5. --list lists selected gates; --filter narrows; --jobs rejects 0;
#   6. logs exist for every gate under <out>/logs.
#
# --sabotage: a deliberately failing gate is the subject; the pool goes RED,
# prints the SABOTAGE marker, and this gate exits non-zero.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_c6_$$}"
rm -rf "$OUT"; mkdir -p "$OUT" || exit 2
SAB=0
[ "${1:-}" = "--sabotage" ] && SAB=1
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

command -v node >/dev/null 2>&1 || { echo "test_C6: node is required" >&2; exit 2; }
NODE="$(command -v node)"

mk_gate() { # mk_gate <dir> <name> <body>
    mkdir -p "$1"
    printf '#!/usr/bin/env bash\n%s\n' "$3" > "$1/$2"
    chmod +x "$1/$2"
}

check_json() { # check_json <file> <node-js-expression over doc>
    "$NODE" -e '
const fs = require("node:fs");
const doc = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const ok = (0, eval)(process.argv[2]);
if (!ok) { console.error("json check failed: " + process.argv[2]); process.exit(1); }
' "$1" "$2"
}

if [ "$SAB" -eq 1 ]; then
    mk_gate "$OUT/gates_sab" "g_sab_fail.sh" 'echo "synthetic sabotage gate exits 1"; exit 1'
    "$NODE" scripts/gate_pool.mjs --dir "$OUT/gates_sab" --jobs 1 --out "$OUT/sab_out" --json "$OUT/sab.json" > "$OUT/sab_run.log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "SABOTAGE failing gate survived: pool exited 0"
        exit 1
    fi
    if ! grep -q 'SABOTAGE' "$OUT/sab_run.log" && ! grep -q 'g_sab_fail.sh' "$OUT/sab_run.log"; then
        echo "SABOTAGE failing gate did not show in pool output"
        exit 1
    fi
    echo "SABOTAGE failing gate landed: g_sab_fail.sh exits 1 and the pool went RED (rc=$rc)"
    grep -E 'FAIL|TOTAL=' "$OUT/sab_run.log" | tail -2
    exit 1
fi

echo "== 1. normal run: 3 synthetic gates, JSON summary, logs =="
mk_gate "$OUT/gates_pass" "g_a.sh" 'echo "gate a ok"; exit 0'
mk_gate "$OUT/gates_pass" "g_b.sh" 'sleep 0.4; echo "gate b ok"; exit 0'
mk_gate "$OUT/gates_pass" "g_c.sh" 'sleep 0.4; echo "gate c ok"; exit 0'
"$NODE" scripts/gate_pool.mjs --dir "$OUT/gates_pass" --jobs 3 --out "$OUT/out_pass" --json "$OUT/pass.json" > "$OUT/pass.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] && ok "normal run exited 0" || { bad "normal run exited $rc"; tail -8 "$OUT/pass.log"; }
if check_json "$OUT/pass.json" 'doc.schema===1 && doc.total===3 && doc.passed===3 && doc.failed===0 && doc.timeout===0 && doc.gates.length===3 && doc.gates.every(g=>g.status==="PASS" && typeof g.duration_ms==="number" && g.duration_ms>=0)'; then
    ok "summary JSON: schema 1, 3/3 PASS, per-gate duration_ms present"
else
    bad "summary JSON structure/content"; tail -5 "$OUT/pass.json"
fi
logs_ok=1
for g in g_a.sh g_b.sh g_c.sh; do [ -f "$OUT/out_pass/logs/$g.log" ] || logs_ok=0; done
[ "$logs_ok" -eq 1 ] && ok "one log file per gate under logs/" || bad "missing per-gate log file"
if check_json "$OUT/pass.json" 'doc.duration_ms > 0 && doc.gate_ms_sum >= doc.gates.reduce((s,g)=>s+g.duration_ms,0)-3'; then
    ok "timing fields: wall=$(grep -o '"duration_ms": [0-9]*' "$OUT/pass.json" | head -1 | grep -o '[0-9]*')ms, gate sum recorded"
else
    bad "timing fields"
fi

echo "== 2. parallelism: wall time < sum of gate durations =="
if check_json "$OUT/pass.json" 'const sum=doc.gates.reduce((s,g)=>s+g.duration_ms,0); doc.duration_ms + 50 < sum'; then
    ok "3 gates ran in parallel (wall < sum of durations)"
else
    bad "pool does not appear to run gates in parallel"; grep -E 'duration_ms|gate_ms_sum' "$OUT/pass.json"
fi

echo "== 3. failure detection =="
mk_gate "$OUT/gates_fail" "g_ok.sh" 'echo ok; exit 0'
mk_gate "$OUT/gates_fail" "g_fail.sh" 'echo boom; exit 1'
"$NODE" scripts/gate_pool.mjs --dir "$OUT/gates_fail" --jobs 2 --out "$OUT/out_fail" --json "$OUT/fail.json" > "$OUT/fail.log" 2>&1
rc=$?
[ "$rc" -ne 0 ] && ok "failing gate makes the pool exit non-zero (rc=$rc)" || bad "pool exited 0 with a failing gate"
if check_json "$OUT/fail.json" 'doc.total===2 && doc.passed===1 && doc.failed===1 && doc.gates.find(g=>g.name==="g_fail.sh").status==="FAIL" && doc.gates.find(g=>g.name==="g_fail.sh").rc===1'; then
    ok "summary marks g_fail.sh FAIL rc=1 and g_ok.sh PASS"
else
    bad "failure summary content"; tail -5 "$OUT/fail.json"
fi

echo "== 4. timeout detection =="
mk_gate "$OUT/gates_timeout" "g_slow.sh" 'sleep 5; exit 0'
"$NODE" scripts/gate_pool.mjs --dir "$OUT/gates_timeout" --jobs 1 --timeout 1 --out "$OUT/out_timeout" --json "$OUT/timeout.json" > "$OUT/timeout.log" 2>&1
rc=$?
[ "$rc" -ne 0 ] && ok "timed-out gate makes the pool exit non-zero (rc=$rc)" || bad "pool exited 0 with a timed-out gate"
if check_json "$OUT/timeout.json" 'doc.total===1 && doc.timeout===1 && doc.gates[0].status==="TIMEOUT" && doc.gates[0].rc===124 && doc.gates[0].duration_ms < 4000'; then
    ok "summary marks g_slow.sh TIMEOUT rc=124 and killed it near 1s"
else
    bad "timeout summary content"; tail -5 "$OUT/timeout.json"
fi

echo "== 5. CLI: --list, --filter, bad --jobs =="
"$NODE" scripts/gate_pool.mjs --dir "$OUT/gates_pass" --list > "$OUT/list.txt" 2>/dev/null
rc=$?
if [ "$rc" -eq 0 ] && [ "$(wc -l < "$OUT/list.txt")" -eq 3 ]; then
    ok "--list printed 3 gates"
else
    bad "--list output"; cat "$OUT/list.txt"
fi
"$NODE" scripts/gate_pool.mjs --dir "$OUT/gates_pass" --filter 'g_b' --out "$OUT/out_filter" --json "$OUT/filter.json" > "$OUT/filter.log" 2>&1
if [ $? -eq 0 ] && check_json "$OUT/filter.json" 'doc.total===1 && doc.gates[0].name==="g_b.sh"'; then
    ok "--filter g_b selected only g_b.sh"
else
    bad "--filter selection"; tail -5 "$OUT/filter.log"
fi
"$NODE" scripts/gate_pool.mjs --dir "$OUT/gates_pass" --jobs 0 > "$OUT/badjobs.log" 2>&1
[ $? -eq 2 ] && ok "--jobs 0 rejected with exit 2" || bad "--jobs 0 did not exit 2"

echo
echo "C6_GATE PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

#!/usr/bin/env bash
# scripts/run_gates.sh — unified gate battery runner.
#
# Discovers the gate scripts under scripts/ (every test_*.sh, v*_negtest.sh,
# v59_s*.sh, render_gate.sh, run_diff.sh, verify.sh, verify_web.sh and
# freeze_goldens.sh; build helpers and library scripts are excluded).
# Runs them in parallel workers, keeps one log per gate, measures per-gate
# wall time and writes a machine-readable summary.
#
# Usage:
#   bash scripts/run_gates.sh [options] [gate ...]
#
# Options:
#   --jobs N         parallel workers (default: min(nproc, 4))
#   --timeout SEC    per-gate timeout in seconds (default 1800)
#   --filter REGEX   only gates whose file name matches REGEX
#   --out DIR        output directory (default build/gates/<UTC stamp>)
#   --json FILE      machine-readable summary path (default <out>/summary.json)
#   --exclusive RE   comma-separated gate name regexes run one at a time
#                    (default: test_lsp.sh,test_mosaic_hdrp.sh,render_gate.sh)
#   --dir DIR        discover gates in DIR instead of scripts/ (self-test)
#   --list           list the discovered gates and exit
#   --fail-fast      stop starting new work after the first failure
#   -h, --help       this text
#
# Exit: 0 only when every selected gate exits 0.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GATE_DIR="$SCRIPT_DIR"
JOBS="$(nproc 2>/dev/null || echo 2)"
[ "$JOBS" -gt 4 ] && JOBS=4
TIMEOUT=1800
FILTER=""
OUT=""
JSON=""
EXCLUSIVE='test_lsp\.sh|test_mosaic_hdrp\.sh|render_gate\.sh'
LIST_ONLY=0
FAIL_FAST=0

while [ $# -gt 0 ]; do
  case "$1" in
    --jobs) JOBS="${2:-}"; shift 2 ;;
    --timeout) TIMEOUT="${2:-}"; shift 2 ;;
    --filter) FILTER="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    --json) JSON="${2:-}"; shift 2 ;;
    --exclusive) EXCLUSIVE="${2:-}"; shift 2 ;;
    --dir) GATE_DIR="${2:-}"; shift 2 ;;
    --list) LIST_ONLY=1; shift ;;
    --fail-fast) FAIL_FAST=1; shift ;;
    -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --*) echo "run_gates: unknown option $1" >&2; exit 2 ;;
    *) break ;;
  esac
done

case "$JOBS" in ''|*[!0-9]*|0) echo "run_gates: --jobs must be a positive integer" >&2; exit 2 ;; esac
case "$TIMEOUT" in ''|*[!0-9]*|0) echo "run_gates: --timeout must be a positive integer" >&2; exit 2 ;; esac
[ -d "$GATE_DIR" ] || { echo "run_gates: no such gate dir $GATE_DIR" >&2; exit 2; }
GATE_DIR="$(cd "$GATE_DIR" && pwd)"

discover() {
  if [ -n "${1:-}" ]; then
    for g in "$@"; do
      [ -f "$g" ] || { echo "run_gates: no such gate $g" >&2; exit 2; }
      echo "$(basename "$g")"
    done
    return
  fi
  if [ "$GATE_DIR" != "$SCRIPT_DIR" ]; then
    for f in "$GATE_DIR"/*.sh; do [ -f "$f" ] && basename "$f"; done
    return
  fi
  for f in "$GATE_DIR"/test_*.sh "$GATE_DIR"/v*_negtest.sh "$GATE_DIR"/v59_s*.sh \
           "$GATE_DIR"/render_gate.sh "$GATE_DIR"/run_diff.sh \
           "$GATE_DIR"/verify.sh "$GATE_DIR"/verify_web.sh \
           "$GATE_DIR"/freeze_goldens.sh; do
    [ -f "$f" ] || continue
    case "$(basename "$f")" in
      run_gates.sh) ;;
      *) basename "$f" ;;
    esac
  done
}

mapfile -t SELECTED < <(discover "$@" | awk '!seen[$0]++' | sort)
if [ -n "$FILTER" ]; then
  mapfile -t SELECTED < <(printf '%s\n' "${SELECTED[@]}" | grep -E -- "$FILTER" || true)
fi
[ "${#SELECTED[@]}" -gt 0 ] || { echo "run_gates: no gates selected" >&2; exit 2; }

if [ "$LIST_ONLY" -eq 1 ]; then
  printf '%s\n' "${SELECTED[@]}"
  echo "run_gates: ${#SELECTED[@]} gates" >&2
  exit 0
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT:-$ROOT/build/gates/$STAMP}"
JSON="${JSON:-$OUT/summary.json}"
mkdir -p "$OUT/logs" "$OUT/tmp" "$OUT/gate_tmp" || exit 2
RESULTS="$OUT/results.tsv"
: > "$RESULTS"
FAILFAST_MARK="$OUT/.failfast"
rm -f "$FAILFAST_MARK"

EXCLUSIVE_LIST=()
POOL_LIST=()
for g in "${SELECTED[@]}"; do
  if printf '%s' "$g" | grep -Eq -- "$EXCLUSIVE"; then
    EXCLUSIVE_LIST+=("$g")
  else
    POOL_LIST+=("$g")
  fi
done

echo "run_gates: ${#SELECTED[@]} gates, jobs=$JOBS, timeout=${TIMEOUT}s, out=$OUT"

now_ms() { date +%s%3N; }

run_one() {
  local gate="$1"
  local log="$OUT/logs/$gate.log"
  local tdir="$OUT/tmp/$gate"
  local gtmp="$OUT/gate_tmp/$gate"
  mkdir -p "$tdir" "$gtmp"
  local start end rc status
  start="$(now_ms)"
  ( cd "$ROOT" && TMPDIR="$tdir" LILA_GATE_TMP="$gtmp" \
      timeout "$TIMEOUT" bash "$GATE_DIR/$gate" ) >"$log" 2>&1
  rc=$?
  end="$(now_ms)"
  if [ "$rc" -eq 0 ]; then status="PASS"
  elif [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then status="TIMEOUT"
  else status="FAIL"; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$gate" "$status" "$rc" "$((end - start))" "$log" >> "$RESULTS"
  if [ "$status" != "PASS" ]; then
    echo "  $status $gate (rc=$rc, $((end - start))ms)"
    if [ "$FAIL_FAST" -eq 1 ]; then touch "$FAILFAST_MARK"; fi
  else
    echo "  PASS   $gate ($((end - start))ms)"
  fi
}

# 1. Source-mutating / shared-build gates run one at a time so they never
#    race on the compiler tree or the render-gate build directory.
for g in "${EXCLUSIVE_LIST[@]}"; do
  if [ "$FAIL_FAST" -eq 1 ] && [ -f "$FAILFAST_MARK" ]; then break; fi
  run_one "$g"
done

# 2. The rest run in a bounded worker pool.
active=0
for g in "${POOL_LIST[@]}"; do
  if [ "$FAIL_FAST" -eq 1 ] && [ -f "$FAILFAST_MARK" ]; then break; fi
  while [ "$active" -ge "$JOBS" ]; do
    wait -n 2>/dev/null || true
    active="$(jobs -rp | wc -l)"
  done
  run_one "$g" &
  active=$((active + 1))
done
wait

# 3. Summary + machine-readable JSON.
TOTAL=0; PASSED=0; FAILED=0; TIMEDOUT=0; TOTAL_MS=0
echo
echo "== gate summary =="
while IFS=$'\t' read -r name status rc ms log; do
  [ -n "$name" ] || continue
  TOTAL=$((TOTAL + 1)); TOTAL_MS=$((TOTAL_MS + ms))
  case "$status" in
    PASS) PASSED=$((PASSED + 1)) ;;
    TIMEOUT) TIMEDOUT=$((TIMEDOUT + 1)) ;;
    *) FAILED=$((FAILED + 1)) ;;
  esac
  printf '%-42s %-7s rc=%-3s %8sms\n' "$name" "$status" "$rc" "$ms"
done < <(sort -t $'\t' -k1,1 "$RESULTS")
echo "run_gates: TOTAL=$TOTAL PASS=$PASSED FAIL=$FAILED TIMEOUT=$TIMEDOUT WALL_MS=$TOTAL_MS"

python3 - "$RESULTS" "$JSON" "$TOTAL" "$PASSED" "$FAILED" "$TIMEDOUT" "$TOTAL_MS" <<'PY'
import json, sys
results, out, total, passed, failed, timedout, total_ms = sys.argv[1:8]
gates = []
for line in open(results, encoding="utf-8"):
    line = line.rstrip("\n")
    if not line:
        continue
    name, status, rc, ms, log = line.split("\t", 4)
    gates.append({"name": name, "status": status, "rc": int(rc),
                  "duration_ms": int(ms), "log": log})
gates.sort(key=lambda g: g["name"])
doc = {"schema": 1, "total": int(total), "passed": int(passed),
       "failed": int(failed), "timeout": int(timedout),
       "duration_ms": int(total_ms), "gates": gates}
with open(out, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
print("run_gates: summary written to %s" % out)
PY

if [ "$FAILED" -ne 0 ] || [ "$TIMEDOUT" -ne 0 ]; then
  exit 1
fi
exit 0

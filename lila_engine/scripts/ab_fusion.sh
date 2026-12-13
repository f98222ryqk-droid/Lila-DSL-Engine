#!/usr/bin/env bash
# ab_fusion.sh — interpreter A/B: fused vs --decode-unfused decode.
# Times the WHOLE runner process (nanosecond wall clock, median of N) with a
# large frame count so simulation dominates startup; both sides pay the same
# fixed overhead (load, wav write), so the delta is the interpreter's.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN="$ROOT/runtime/runner"
N="${N:-9}"
FRAMES="${FRAMES:-3000}"

run_ms() { # cart, extra-args -> median ms (echo)
  local cart="$1"; shift
  local times=()
  for i in $(seq 1 "$N"); do
    local t0 t1
    t0=$(date +%s%N)
    (cd "$ROOT/demo" && "$RUN" "$cart" --frames "$FRAMES" "$@" >/dev/null 2>&1)
    t1=$(date +%s%N)
    times+=($(( (t1 - t0) / 1000000 )))
  done
  printf '%s\n' "${times[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}'
}

for cart in bench19.libyte bench_f32.libyte demo19.libyte voidrunner.libyte showcase.libyte; do
  fu=$(run_ms "$cart")
  un=$(run_ms "$cart" --decode-unfused)
  if [ -n "$fu" ] && [ -n "$un" ] && [ "$un" -gt 0 ] 2>/dev/null; then
    pct=$(( (un - fu) * 100 / un ))
    echo "$cart: fused ${fu}ms vs unfused ${un}ms  ->  -${pct}% wall time (median, N=$N, ${FRAMES}f)"
  fi
done

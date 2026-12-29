#!/usr/bin/env bash
# Slice C7 — deterministic world chunk streaming; load/unload order, bounded
# memory, placeholder honesty and frame-timing independence.
#
# What this gate proves:
#   1. The SHIPPED runtime/src/world_stream.zig on the 8 x 8 fixture world
#      (64 chunks, 16-unit chunks, load radius 28, unload radius 36, frame
#      budget 8, build cost 16) follows the exact pinned load and unload order
#      over a 720-tick circular camera path (3 loops).
#   2. Peak resident chunks is exactly 13; resident slot bytes are identical at
#      each loop end (1012 bytes) and the manager size is fixed (3024 bytes):
#      memory does not grow across the long circular path.
#   3. Frame state hashes at fixed ticks match the pinned values, so visible
#      state is deterministic.
#   4. A loading chunk never leaks its staged partial build: absent and loading
#      chunks equal the declared placeholder; loaded chunks equal full content
#      (half_built=0 while pending_frames > 0).
#   5. The same 5-station dwell path run with frame_budget=1 and frame_budget=8
#      produces the same load/unload order and state hashes: load order and
#      settled visible state do not depend on frame timing.
#   6. All 8 WORLD_STREAM error codes, by name, are exercised (ERRORS 10/10).
#   7. Two clean runs are byte-identical.
#
# --sabotage patches the shipped law twice, proves each patch landed, and
# requires BOTH faults to be caught (gate exits NON-ZERO per AGENTS.md 3.2):
#   (a) unloadIndex reverses unload order -> pinned UNLOAD_ORDER changes;
#   (b) tick ignores frame_budget (0xFFFFFFFF) -> pending_frames becomes 0 and
#       the pinned frame-0 hash changes.
# The shipped file is restored in an EXIT trap; each fault leg uses its own zig
# cache dir so a cached pre-fault binary cannot hide the patch.
#
# Usage: bash lila_engine/scripts/test_C7_streaming.sh [--sabotage]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/batch_probe/c7_streaming"
LAW="$ROOT/runtime/src/world_stream.zig"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

EXPECTED_LOAD_ORDER='22,29,30,31,37,38,39,45,46,47,53,54,44,52,55,61,62,60,51,59,43,50,58,42,49,57,41,34,33,40,48,32,25,24,26,17,16,18,9,8,10,19,11,1,2,3,12,4,20,13,5,21,14,6,22,29,30,15,23,31,38,39,37,46,47,45,54,55,53,44,52,61,62,60,51,59,43,50,58,42,49,57,41,34,33,40,48,32,25,24,26,17,16,18,9,8,10,19,11,1,2,3,12,4,20,13,5,21,14,6,22,29,30,15,23,31,38,39,37,46,47,45,54,55,53,44,52,61,62,60,51,59,43,50,58,42,49,57,41,34,33,40,48,32,25,24,26,17,16,18,9,8,10,19,11,1,2,3,12,4,20,13,5,21,14,6,22,29,30,15,23,31,38,39,37,46,47'
EXPECTED_UNLOAD_ORDER='22,31,29,30,39,47,38,55,37,46,62,54,45,61,53,60,44,52,59,58,51,57,43,50,48,49,42,40,41,32,34,33,24,16,25,8,26,17,1,9,18,2,10,3,19,11,4,5,12,6,20,13,15,14,21,23,22,31,29,30,39,47,38,55,37,46,62,54,45,61,53,60,44,52,59,58,51,57,43,50,48,49,42,40,41,32,34,33,24,16,25,8,26,17,1,9,18,2,10,3,19,11,4,5,12,6,20,13,15,14,21,23,22,31,29,30,39,47,38,55,37,46,62,54,45,61,53,60,44,52,59,58,51,57,43,50,48,49,42,40,41,32,34,33,24,16,25,8,26,17,1,9,18,2,10,3,19,11,4,5,12,6,20,13,15,14'
EXPECTED_DWELL_LOAD_ORDER='0,1,2,8,9,10,16,17,18,5,6,7,13,14,15,21,22,23,45,46,47,53,54,55,61,62,63,40,41,42,48,49,50,56,57,58,0,1,2,8,9,10,16,17,18'
EXPECTED_DWELL_UNLOAD_ORDER='0,1,2,8,9,10,16,17,18,5,6,7,13,14,15,21,22,23,45,46,47,53,54,55,61,62,63,40,41,42,48,49,50,56,57,58'

field(){ printf '%s\n' "$1" | grep -oE "(^| )$2=[^ ]+" | head -1 | cut -d= -f2; }
build_probe(){
    local cache="$1" bin="$2"
    rm -rf "$cache"
    ( cd "$ROOT/runtime" && "$ZIG" build-exe -OReleaseFast --cache-dir "$cache" -femit-bin="$bin" src/probe_world_stream.zig ) >"$OUT/build.log" 2>&1
}
run_probe(){ local bin="$1"; ( cd "$ROOT/runtime" && "$bin" ) 2>&1; }

if [ "$SAB" -eq 1 ]; then
  cp "$LAW" "$OUT/law.bak"
  restore(){ cp "$OUT/law.bak" "$LAW"; }
  trap restore EXIT

  # ---------- fault (a): reverse unload order ------------------------------
  python3 - "$LAW" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "fn unloadIndex(nu: u32, order: u32) u32 {\n    _ = nu;\n    return order;\n}"
new = "fn unloadIndex(nu: u32, order: u32) u32 {\n    return nu - 1 - order;\n}"
if s.count(old) != 1:
    sys.exit("clean unloadIndex return not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  if grep -q 'return nu - 1 - order;' "$LAW"; then echo "SABOTAGE (a) unload order reversed landed"; else echo "SABOTAGE (a) NOT APPLIED"; restore; exit 2; fi
  if ! build_probe "$OUT/cache_a" "$OUT/probe_a"; then echo "SABOTAGE (a) build failed"; tail -20 "$OUT/build.log"; restore; exit 2; fi
  ra="$(run_probe "$OUT/probe_a")"; restore
  ua="$(printf '%s\n' "$ra" | grep '^UNLOAD_ORDER ' | head -1 | sed 's/^UNLOAD_ORDER //')"
  ud="$(printf '%s\n' "$ra" | grep '^BUDGET ' | head -1 | sed -E 's/.*dwell_unload_order=([^ ]+).*/\1/')"
  ca=0
  if [ -n "$ud" ] && [ "$ud" != "$EXPECTED_DWELL_UNLOAD_ORDER" ]; then
    ca=1
    echo "SABOTAGE (a) caught: dwell unload order changed (first ids: $(printf '%s' "$ud" | cut -d, -f1-12))"
  elif [ -n "$ua" ] && [ "$ua" != "$EXPECTED_UNLOAD_ORDER" ]; then
    ca=1
    echo "SABOTAGE (a) caught: circular unload order changed (first ids: $(printf '%s' "$ua" | cut -d, -f1-12))"
  fi

  # ---------- fault (b): ignore the frame budget ---------------------------
  python3 - "$LAW" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "    var budget: u32 = self.opts.frame_budget;\n"
new = "    var budget: u32 = 0xFFFFFFFF;\n"
if s.count(old) != 1:
    sys.exit("clean frame_budget line not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  if grep -q 'var budget: u32 = 0xFFFFFFFF;' "$LAW"; then echo "SABOTAGE (b) frame budget removed landed"; else echo "SABOTAGE (b) NOT APPLIED"; restore; exit 2; fi
  if ! build_probe "$OUT/cache_b" "$OUT/probe_b"; then echo "SABOTAGE (b) build failed"; tail -20 "$OUT/build.log"; restore; exit 2; fi
  rb="$(run_probe "$OUT/probe_b")"; restore
  sb="$(printf '%s\n' "$rb" | grep '^STREAM ' | head -1)"
  pb="$(field "$sb" pending_frames)"
  h0="$(printf '%s\n' "$rb" | grep -E '^HASH frame=0 ' | head -1 | awk '{print $3}' | cut -d= -f2)"
  cb=0
  if [ "$pb" = "0" ] || [ "$h0" != "0x3BF05AFAA689D648" ]; then
    cb=1
    echo "SABOTAGE (b) caught: pending_frames=$pb frame0_hash=$h0 (clean: 177 / 0x3BF05AFAA689D648)"
  fi

  if [ "$ca" -eq 1 ] && [ "$cb" -eq 1 ]; then
    echo "SABOTAGE OK: both faults landed and were caught (gate exits non-zero)"
    exit 1
  fi
  echo "SABOTAGE VACUOUS: caught (a)=$ca (b)=$cb"
  exit 0
fi

# ---------- clean run ------------------------------------------------------
if ! build_probe "$OUT/cache_clean" "$OUT/probe_clean"; then
  echo "FAIL: cannot build probe_world_stream"; tail -30 "$OUT/build.log"; exit 1
fi
t0=$(date +%s%N)
( cd "$ROOT/runtime" && "$OUT/probe_clean" ) >"$OUT/run1.txt" 2>&1
rc1=$?
t1=$(date +%s%N)
( cd "$ROOT/runtime" && "$OUT/probe_clean" ) >"$OUT/run2.txt" 2>&1
rc2=$?
[ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] || { echo "FAIL: probe exited rc=$rc1/$rc2"; tail -10 "$OUT/run1.txt"; exit 1; }
ms=$(( (t1 - t0) / 1000000 ))
echo "MEASURE clean_probe_ms=$ms"

O="$OUT/run1.txt"
if cmp -s "$OUT/run1.txt" "$OUT/run2.txt"; then ok "determinism: two clean runs are byte-identical"; else bad "two clean runs differ"; fi

if grep -q '^ERRORS ok=10/10$' "$O"; then ok "error codes: all 8 WORLD_STREAM codes exercised (ERRORS 10/10)"; else bad "error code leg failed: $(grep '^ERRORS ' "$O" | head -1)"; fi

S_LINE="$(grep '^STREAM ' "$O" | head -1)"
[ -n "$S_LINE" ] || { bad "probe produced no STREAM line"; echo "C7 RESULT: $PASS passed, $FAIL failed"; exit 1; }
echo "   $S_LINE"

expect_s(){
  local key="$1" want="$2" got
  got="$(field "$S_LINE" "$key")"
  if [ "$got" = "$want" ]; then ok "stream $key=$got"; else bad "stream $key: got '$got' want '$want'"; fi
}
expect_s frames 720
expect_s loads 177
expect_s unloads 166
expect_s events 343
expect_s peak_resident 13
expect_s peak_bytes 1196
expect_s manager_bytes 3024
expect_s slot_bytes 1012
expect_s mem_loop0 1012
expect_s mem_loop1 1012
expect_s mem_loop2 1012
expect_s pending_frames 177
expect_s half_built 0
expect_s errors_bad 0

LOAD="$(grep '^LOAD_ORDER ' "$O" | head -1 | sed 's/^LOAD_ORDER //')"
if [ "$LOAD" = "$EXPECTED_LOAD_ORDER" ]; then ok "exact load order matches (177 loads)"; else bad "load order differs from the pinned sequence"; fi
UNLOAD="$(grep '^UNLOAD_ORDER ' "$O" | head -1 | sed 's/^UNLOAD_ORDER //')"
if [ "$UNLOAD" = "$EXPECTED_UNLOAD_ORDER" ]; then ok "exact unload order matches (166 unloads)"; else bad "unload order differs from the pinned sequence"; fi

# frame state hashes at fixed ticks
check_hash(){
  local frame="$1" want="$2" got
  got="$(grep -E "^HASH frame=$frame " "$O" | head -1 | awk '{print $3}' | cut -d= -f2)"
  if [ "$got" = "$want" ]; then ok "frame $frame state hash $got"; else bad "frame $frame hash: got '$got' want '$want'"; fi
}
check_hash 0 0x3BF05AFAA689D648
check_hash 8 0xC84811E7B8EEAAD
check_hash 16 0x36B8A7527AD94C99
check_hash 40 0xD38AE0A6D312025
check_hash 80 0x29ECDD175E1C4527
check_hash 160 0x55C2156C86F80428
check_hash 240 0x1BFC45B21F10CE34
check_hash 360 0x6F7888FC9B7BD9FE
check_hash 480 0x56B2BA0820196E77
check_hash 600 0x2E90A119521A500B
check_hash 719 0x88F7016D57202C48

M_LINE="$(grep '^MEM ' "$O" | head -1)"
echo "   $M_LINE"
m0="$(field "$M_LINE" loop0)"; m1="$(field "$M_LINE" loop1)"; m2="$(field "$M_LINE" loop2)"
if [ -n "$m0" ] && [ "$m0" = "$m1" ] && [ "$m1" = "$m2" ]; then ok "memory does not grow: loop-end resident bytes $m0/$m1/$m2 equal"; else bad "memory changed across loops: $m0/$m1/$m2"; fi
pk="$(field "$S_LINE" peak_resident)"
if [ -n "$pk" ] && [ "$pk" -le 24 ]; then ok "peak resident chunks $pk <= max_resident 24"; else bad "peak resident chunks invalid: $pk"; fi
PEND="$(field "$S_LINE" pending_frames)"
if [ "$PEND" -gt 0 ] && [ "$(field "$S_LINE" half_built)" = "0" ]; then ok "placeholder honesty: $PEND pending ticks, half_built=0"; else bad "placeholder honesty failed"; fi

# frame-timing / load-order independence on the dwell path
D1="$(grep '^DWELL budget=1 ' "$O" | head -1)"
D8="$(grep '^DWELL budget=8 ' "$O" | head -1)"
B_LINE="$(grep '^BUDGET ' "$O" | head -1)"
echo "   $D1"
echo "   $D8"
echo "   $B_LINE"
check_d(){
  local line="$1" key="$2" want="$3" got
  got="$(field "$line" "$key")"
  if [ "$got" = "$want" ]; then ok "dwell $key=$got"; else bad "dwell $key: got '$got' want '$want'"; fi
}
check_d "$D1" frames 800
check_d "$D1" loads 45
check_d "$D1" unloads 36
check_d "$D1" pending_frames 675
check_d "$D1" half_built 0
check_d "$D1" peak 9
check_d "$D1" order_hash 0xBFD66E65A267EE2A
check_d "$D1" state_hash 0x65C02FED3DC3470E
check_d "$D8" frames 800
check_d "$D8" loads 45
check_d "$D8" unloads 36
check_d "$D8" pending_frames 45
check_d "$D8" half_built 0
check_d "$D8" peak 9
check_d "$D8" order_hash 0xBFD66E65A267EE2A
check_d "$D8" state_hash 0x65C02FED3DC3470E
EXPECTED_BUDGET="BUDGET order_equal=true state_equal=true dwell_load_order=$EXPECTED_DWELL_LOAD_ORDER dwell_unload_order=$EXPECTED_DWELL_UNLOAD_ORDER"
if [ "$B_LINE" = "$EXPECTED_BUDGET" ]; then ok "frame-timing independence: budget 1 and 8 have identical load/unload order and state hashes"; else bad "budget independence differs"; fi

echo "C7 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "C7 OK: 177 loads / 166 unloads in pinned order, peak 13 resident chunks, memory flat at 1012 B across 3 loops, placeholder honest, budget-independent (probe ${ms} ms)"
exit 0

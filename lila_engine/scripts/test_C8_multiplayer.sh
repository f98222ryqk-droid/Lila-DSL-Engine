#!/usr/bin/env bash
# Slice C8 — transport-agnostic multiplayer core + in-process reference transport.
#
# What this gate proves:
#   1. The socket-free core (`runtime/src/netcode.zig`) compiles for
#      wasm32-freestanding with no posix/net imports, and the native probe
#      builds and runs. The shipped Wasm module is not touched by this slice.
#   2. Two clients (A joins at tick 0, B joins mid-match at tick 24) against one
#      authority with deterministic latency=2 ticks and duplicate INPUT packets
#      converge to the EXACT pinned authority state hash at fixed checkpoints
#      60 and 120 under 0% packet loss and under 10% packet loss. Each client's
#      hash is read from the state bytes it reconstructed from snapshots/deltas.
#   3. Rollback depth stays bounded: max_depth <= MAX_ROLLBACK_DEPTH (16);
#      measured max_depth is 3 for both clients in both loss runs, and
#      prediction never pauses at the cap.
#   4. The mid-match joiner B starts from an authoritative snapshot at tick 24,
#      fast-forwards the join lead and reaches the same state as the authority
#      and client A at both checkpoints.
#   5. Duplicate INPUT packets are deduped (auth_dups > 0), never applied twice;
#      conflicting duplicates are rejected; no parser/transport errors occur.
#   6. All 23 C8 error checks covering all 22 named codes are exercised
#      (ERRORS ok=23 total=23).
#   7. Two clean probe processes are byte-identical.
#
# --sabotage patches the shipped core twice, proves each patch landed, and
# requires BOTH faults to be caught (gate exits NON-ZERO per AGENTS.md 3.2):
#   (a) apply every input command twice in stepTick -> pinned hashes change;
#   (b) drop the last delta entry's bytes silently in applyDelta -> client
#       state/hash diverges from the authority / pinned hashes.
# The shipped file is restored in an EXIT trap; each fault leg uses its own
# zig cache dir so a cached pre-fault binary cannot hide the patch.
#
# Usage: bash lila_engine/scripts/test_C8_multiplayer.sh [--sabotage]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/batch_probe/c8_multiplayer"
CORE="$ROOT/runtime/src/netcode.zig"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

field(){ printf '%s\n' "$1" | grep -oE "(^| )$2=[^ ]+" | head -1 | cut -d= -f2; }
build_probe(){
    local cache="$1" bin="$2"
    rm -rf "$cache"
    ( cd "$ROOT/runtime" && "$ZIG" build-exe -OReleaseFast --cache-dir "$cache" -femit-bin="$bin" src/probe_netcode.zig ) >"$OUT/build.log" 2>&1
}
run_probe(){ local bin="$1"; ( cd "$ROOT/runtime" && "$bin" ) 2>&1; }

# ---------------- pinned v1 values (measured, never guessed) ----------------
P_AUTH60='0xb104d6e1101a9faa'
P_L0_AUTH120='0x50115096b533034b'
P_L10_AUTH120='0x36d49672e946b2de'

if [ "$SAB" -eq 1 ]; then
  cp "$CORE" "$OUT/netcode.bak"
  restore(){ cp "$OUT/netcode.bak" "$CORE"; }
  trap restore EXIT

  # ---------- fault (a): apply every input command twice -------------------
  python3 - "$CORE" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "    for (cmds) |cmd| sim.inputFn(sim.ctx, cmd);\n"
new = "    for (cmds) |cmd| {\n        sim.inputFn(sim.ctx, cmd);\n        sim.inputFn(sim.ctx, cmd);\n    }\n"
if s.count(old) != 1:
    sys.exit("clean stepTick input line not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  if [ "$(grep -c 'sim.inputFn(sim.ctx, cmd);' "$CORE")" -eq 2 ] && grep -q '^        sim.inputFn(sim.ctx, cmd);$' "$CORE"; then
    echo "SABOTAGE (a) duplicate input application landed"
  else
    echo "SABOTAGE (a) NOT APPLIED"; restore; exit 2
  fi
  if ! build_probe "$OUT/cache_a" "$OUT/probe_a"; then echo "SABOTAGE (a) build failed"; tail -20 "$OUT/build.log"; restore; exit 2; fi
  ra="$(run_probe "$OUT/probe_a")"; rca=$?; restore
  sa0="$(printf '%s\n' "$ra" | grep '^SCENARIO loss=0 ' | head -1)"
  sa10="$(printf '%s\n' "$ra" | grep '^SCENARIO loss=10 ' | head -1)"
  ca=0
  if [ "$rca" -ne 0 ]; then
    ca=1; echo "SABOTAGE (a) caught: probe failed rc=$rca"
  elif [ -z "$sa0" ] || [ -z "$sa10" ]; then
    ca=1; echo "SABOTAGE (a) caught: probe produced no scenario lines"
  else
    ha60="$(field "$sa0" auth60)"; ha120="$(field "$sa0" auth120)"; ha10_120="$(field "$sa10" auth120)"
    if [ "$ha60" != "$P_AUTH60" ] || [ "$ha120" != "$P_L0_AUTH120" ] || [ "$ha10_120" != "$P_L10_AUTH120" ]; then
      ca=1
      echo "SABOTAGE (a) caught: hashes changed (loss0 auth60=$ha60 auth120=$ha120; loss10 auth120=$ha10_120; clean $P_AUTH60/$P_L0_AUTH120/$P_L10_AUTH120)"
    fi
  fi

  # ---------- fault (b): drop a delta field silently ------------------------
  python3 - "$CORE" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "        @memcpy(out_state[off .. off + len], delta[pos + 4 .. pos + 4 + len]);\n"
new = "        if (ei + 1 < entry_count) @memcpy(out_state[off .. off + len], delta[pos + 4 .. pos + 4 + len]);\n"
if s.count(old) != 1:
    sys.exit("clean applyDelta copy line not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  if grep -q 'if (ei + 1 < entry_count) @memcpy' "$CORE"; then
    echo "SABOTAGE (b) silent last-delta-field drop landed"
  else
    echo "SABOTAGE (b) NOT APPLIED"; restore; exit 2
  fi
  if ! build_probe "$OUT/cache_b" "$OUT/probe_b"; then echo "SABOTAGE (b) build failed"; tail -20 "$OUT/build.log"; restore; exit 2; fi
  rb="$(run_probe "$OUT/probe_b")"; rcb=$?; restore
  sb0="$(printf '%s\n' "$rb" | grep '^SCENARIO loss=0 ' | head -1)"
  sb10="$(printf '%s\n' "$rb" | grep '^SCENARIO loss=10 ' | head -1)"
  cb=0
  if [ "$rcb" -ne 0 ]; then
    cb=1; echo "SABOTAGE (b) caught: probe failed rc=$rcb"
  elif [ -z "$sb0" ] || [ -z "$sb10" ]; then
    cb=1; echo "SABOTAGE (b) caught: probe produced no scenario lines"
  else
    a120="$(field "$sb0" auth120)"; c0="$(field "$sb0" ca120)"; c1="$(field "$sb0" cb120)"
    a10="$(field "$sb10" auth120)"; c010="$(field "$sb10" ca120)"; c110="$(field "$sb10" cb120)"
    if [ "$c0" != "$a120" ] || [ "$c1" != "$a120" ] || [ "$c010" != "$a10" ] || [ "$c110" != "$a10" ] \
       || [ "$a120" != "$P_L0_AUTH120" ] || [ "$a10" != "$P_L10_AUTH120" ]; then
      cb=1
      echo "SABOTAGE (b) caught: client/authority divergence (loss0 auth=$a120 A=$c0 B=$c1; loss10 auth=$a10 A=$c010 B=$c110)"
    fi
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
  echo "FAIL: cannot build probe_netcode"; tail -30 "$OUT/build.log"; exit 1
fi

# core must stay socket-free and build for Web/Wasm
if grep -Eq 'std\.posix|std\.net|@cImport|socket\(|/net\.zig' "$CORE"; then
  bad "core has a socket/posix/net dependency"
else
  ok "core is socket-free: no posix/net/@cImport/socket references in netcode.zig"
fi
rm -rf "$OUT/cache_wasm"
if ( cd "$ROOT/runtime" && "$ZIG" build-obj -target wasm32-freestanding -OReleaseSmall --cache-dir "$OUT/cache_wasm" -femit-bin="$OUT/netcode_wasm.o" src/netcode.zig ) >"$OUT/wasm.log" 2>&1; then
  wb="$(wc -c < "$OUT/netcode_wasm.o" | tr -d ' ')"
  ok "core builds for wasm32-freestanding (netcode_wasm.o ${wb} bytes)"
  echo "MEASURE wasm_core_object_bytes=$wb"
else
  bad "core failed to build for wasm32-freestanding"; tail -20 "$OUT/wasm.log"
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
if cmp -s "$OUT/run1.txt" "$OUT/run2.txt"; then ok "determinism: two clean probe processes are byte-identical"; else bad "two clean probe processes differ"; fi

if grep -q '^ERRORS ok=23 total=23$' "$O"; then
  ok "error legs: all 23 C8 error checks exercised (ERRORS ok=23 total=23)"
else
  bad "error legs failed: $(grep '^ERRORS ' "$O" | head -1); $(grep '^ERROR_MISMATCH ' "$O" | head -3 | tr '\n' ' ')"
fi

S0="$(grep '^SCENARIO loss=0 ' "$O" | head -1)"
S10="$(grep '^SCENARIO loss=10 ' "$O" | head -1)"
if [ -z "$S0" ] || [ -z "$S10" ]; then
  bad "probe produced missing SCENARIO lines"; echo "C8 RESULT: $PASS passed, $FAIL failed"; exit 1
fi
echo "   $S0"
echo "   $S10"

expect(){
  local line="$1" key="$2" want="$3" label="$4" got
  got="$(field "$line" "$key")"
  if [ "$got" = "$want" ]; then ok "$label $key=$got"; else bad "$label $key: got '$got' want '$want'"; fi
}
expect_ge(){
  local line="$1" key="$2" min="$3" label="$4" got
  got="$(field "$line" "$key")"
  if [ -n "$got" ] && [ "$got" -ge "$min" ]; then ok "$label $key=$got (>= $min)"; else bad "$label $key: got '$got' want >= $min"; fi
}

check_loss(){
  local loss="$1" line="$2" p120="$3" roll0="$4" roll1="$5" frames0="$6" frames1="$7" \
        snaps0="$8" snaps1="$9" deltas0="${10}" deltas1="${11}" auth_in="${12}" dups="${13}" \
        snaps_sent="${14}" deltas_sent="${15}" sentp="${16}" sentb="${17}" delivb="${18}" dropp="${19}" delivp="${20}"
  local L="loss=$loss"
  expect "$line" ticks 120 "$L"
  expect "$line" joinb 24 "$L mid-match joiner snapshot tick"
  expect "$line" auth_joins 2 "$L joined clients"
  expect "$line" b60 1 "$L checkpoint-60 barrier"
  expect "$line" b120 1 "$L checkpoint-120 barrier"
  expect "$line" overflow 0 "$L transport overflow"
  expect "$line" auth_conflicts 0 "$L rejected input conflicts"
  expect "$line" auth_late 0 "$L late inputs ignored"
  expect "$line" perr_auth 0 "$L authority packet errors"
  expect "$line" perr_c0 0 "$L client A packet errors"
  expect "$line" perr_c1 0 "$L client B packet errors"
  expect "$line" derr0 0 "$L client A delta errors"
  expect "$line" derr1 0 "$L client B delta errors"
  expect "$line" paused0 0 "$L client A prediction cap pauses"
  expect "$line" paused1 0 "$L client B prediction cap pauses"

  # exact converged state hash at fixed frames from reconstructed client state bytes
  local a60 a120
  a60="$(field "$line" auth60)"; a120="$(field "$line" auth120)"
  expect "$line" auth60 "$P_AUTH60" "$L authority hash at frame 60"
  expect "$line" auth120 "$p120" "$L authority hash at frame 120"
  local who key
  for who in ca cb; do
    key="${who}60"
    expect "$line" "$key" "$P_AUTH60" "$L client ${who#c} hash at frame 60"
    if [ "$(field "$line" "$key")" = "$a60" ]; then ok "$L checkpoint 60 ${who} hash equals authority hash $a60"; else bad "$L checkpoint 60 ${who} hash != authority $a60"; fi
    key="${who}120"
    expect "$line" "$key" "$p120" "$L client ${who#c} hash at frame 120"
    if [ "$(field "$line" "$key")" = "$a120" ]; then ok "$L checkpoint 120 ${who} hash equals authority hash $a120"; else bad "$L checkpoint 120 ${who} hash != authority $a120"; fi
  done

  # bounded rollback depth
  local d0 d1
  d0="$(field "$line" maxdepth0)"; d1="$(field "$line" maxdepth1)"
  if [ -n "$d0" ] && [ "$d0" -ge 1 ] && [ "$d0" -le 16 ]; then ok "$L client A max rollback depth $d0 <= 16 and nonzero"; else bad "$L client A rollback depth invalid: $d0"; fi
  if [ -n "$d1" ] && [ "$d1" -ge 1 ] && [ "$d1" -le 16 ]; then ok "$L client B max rollback depth $d1 <= 16 and nonzero"; else bad "$L client B rollback depth invalid: $d1"; fi
  expect "$line" maxdepth0 3 "$L client A max rollback depth"
  expect "$line" maxdepth1 3 "$L client B max rollback depth"

  # pinned rollback / traffic measurements
  expect "$line" rollbacks0 "$roll0" "$L client A rollback count"
  expect "$line" rollbacks1 "$roll1" "$L client B rollback count"
  expect "$line" frames0 "$frames0" "$L client A rollback frames"
  expect "$line" frames1 "$frames1" "$L client B rollback frames"
  expect "$line" snaps0 "$snaps0" "$L client A snapshots applied"
  expect "$line" snaps1 "$snaps1" "$L client B snapshots applied"
  expect "$line" deltas0 "$deltas0" "$L client A deltas applied"
  expect "$line" deltas1 "$deltas1" "$L client B deltas applied"
  expect "$line" auth_inputs "$auth_in" "$L authority inputs recorded"
  expect "$line" auth_dups "$dups" "$L duplicate inputs ignored"
  expect "$line" snapshots_sent "$snaps_sent" "$L snapshots sent"
  expect "$line" deltas_sent "$deltas_sent" "$L deltas sent"
  expect "$line" sent_pkts "$sentp" "$L packets sent"
  expect "$line" sent_bytes "$sentb" "$L wire bytes attempted (incl duplicates and drops)"
  expect "$line" delivered_bytes "$delivb" "$L wire bytes delivered"
  expect "$line" drop_pkts "$dropp" "$L packets dropped"
  expect "$line" delivered_pkts "$delivp" "$L packets delivered"

  expect_ge "$line" auth_inputs 1 "$L accepted inputs (duplicates applied once)"
  expect_ge "$line" auth_dups 1 "$L deduped duplicate inputs"
  local bpt dbpt
  bpt="$(awk -v b="$sentb" -v t=120 'BEGIN{printf "%.1f", b/t}')"
  dbpt="$(awk -v b="$delivb" -v t=120 'BEGIN{printf "%.1f", b/t}')"
  echo "MEASURE loss=$loss wire_bytes_per_tick=$bpt delivered_bytes_per_tick=$dbpt rollback_depth_a=$d0 rollback_depth_b=$d1 rollbacks_a=$roll0 rollbacks_b=$roll1"
}

check_loss 0  "$S0"  "$P_L0_AUTH120"  72 75 215 223 8 8 123 99 212 212 16 224 910 38408 38140 0 904
check_loss 10 "$S10" "$P_L10_AUTH120" 61 69 182 205 6 8 105 87 209 174 14 224 876 37730 33072 96 774

echo "C8 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "C8 OK: 2 clients vs 1 authority converge at frames 60/120 under 0% and 10% packet loss; mid-match join reaches the same state; rollback depth 3 <= 16; duplicates applied once; core builds socket-free for wasm32-freestanding (probe ${ms} ms)"
exit 0

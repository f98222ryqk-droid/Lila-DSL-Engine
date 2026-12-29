#!/usr/bin/env bash
# Slice C8b — real two-process transport (TCP on localhost, WebSocket for the
# browser), loopback UDP discovery and engine timetravel rollback wiring.
#
# What this gate proves:
#   1. netcode_frame.zig framing self-test (17 checks) and a wasm32-freestanding
#      build of the frame module (socket-free shared wire format).
#   2. Two OS processes (authority + 2 clients) exchange framed LC8N packets
#      over real TCP on 127.0.0.1, with clients finding the authority through
#      the loopback UDP discovery beacon (no TCP port passed to clients).
#      Client B joins mid-match at tick 24; both checkpoints 60 and 120
#      converge to the exact pinned state hashes; 0 protocol/frame errors.
#      The whole scenario runs twice and must produce the same pinned hashes.
#   3. web/netcode_ws.js framing matches the Zig vectors; a Node 24 WebSocket
#      client and a real headless Chromium page exchange framed LC8N packets
#      with a local RFC 6455 server; a bad-checksum frame is reported and the
#      stream recovers on the next good frame.
#   4. probe_net_engine drives the real engine VM over a loopback TCP pair:
#      the 2 MB timetravel snapshot restores exactly, rollback re-simulation
#      lands on the golden hashes (0 mismatches), and the final state equals
#      the full-information golden run.
#
# --sabotage patches shipped code twice, proves both patches land, and
# requires BOTH faults to be caught (gate exits NON-ZERO):
#   (a) netcode_frame.zig ignores checksum mismatches -> framing self-test fails;
#   (b) netcode_transport_tcp.zig flips one payload byte on send -> TCP frames
#       fail their checksum and the two-process run reports errors.
# Files are restored in an EXIT trap; each leg uses its own zig cache dir.
#
# Usage: bash lila_engine/scripts/test_C8b_transport.sh [--sabotage]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="$ROOT/build/batch_probe/c8b_gate"
FRAME_SRC="$ROOT/runtime/src/netcode_frame.zig"
TCP_SRC="$ROOT/runtime/src/netcode_transport_tcp.zig"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node is required" >&2; exit 2; }
mkdir -p "$OUT"

field(){ printf '%s\n' "$1" | grep -oE "(^| )$2=[^ ]+" | head -1 | cut -d= -f2; }

build_tcp(){ # cache bin
  rm -rf "$1"
  ( cd "$ROOT/runtime" && "$ZIG" build-exe -OReleaseFast -lc --cache-dir "$1" -femit-bin="$2" src/probe_netcode_tcp.zig ) >"$OUT/build_tcp.log" 2>&1
}
build_engine(){ # cache bin
  rm -rf "$1"
  ( cd "$ROOT/runtime" && "$ZIG" build-exe -OReleaseFast -lc --cache-dir "$1" -femit-bin="$2" src/probe_net_engine.zig ) >"$OUT/build_engine.log" 2>&1
}

# Run the two-process scenario once. $1 = tag, $2 = discovery port.
# Leaves srv_$1.log, a_$1.log, b_$1.log in $OUT.
run_scenario(){
  local tag="$1" dp="$2" pid_s pid_a pid_b i
  rm -f "$OUT/srv_$tag.log" "$OUT/a_$tag.log" "$OUT/b_$tag.log"
  ( cd "$ROOT/runtime" && "$OUT/probe_tcp" server "$dp" >"$OUT/srv_$tag.log" 2>&1 ) &
  pid_s=$!
  for i in $(seq 1 100); do grep -q '^LISTEN ' "$OUT/srv_$tag.log" 2>/dev/null && break; sleep 0.05; done
  ( cd "$ROOT/runtime" && "$OUT/probe_tcp" client "$dp" 0 >"$OUT/a_$tag.log" 2>&1 ) &
  pid_a=$!
  ( cd "$ROOT/runtime" && "$OUT/probe_tcp" client "$dp" 1 >"$OUT/b_$tag.log" 2>&1 ) &
  pid_b=$!
  for i in $(seq 1 200); do
    if grep -q '^SERVER ' "$OUT/srv_$tag.log" 2>/dev/null && grep -q '^CLIENT ' "$OUT/a_$tag.log" 2>/dev/null && grep -q '^CLIENT ' "$OUT/b_$tag.log" 2>/dev/null; then break; fi
    if ! kill -0 "$pid_s" 2>/dev/null && ! kill -0 "$pid_a" 2>/dev/null && ! kill -0 "$pid_b" 2>/dev/null; then break; fi
    sleep 0.05
  done
  sleep 0.1
  kill "$pid_s" "$pid_a" "$pid_b" 2>/dev/null
  wait "$pid_s" "$pid_a" "$pid_b" 2>/dev/null
  # fail fast with logs if a process hung
  grep -q '^SERVER ' "$OUT/srv_$tag.log" 2>/dev/null || cat "$OUT/srv_$tag.log"
}

# ---------------- pinned clean values (measured, never guessed) ----------------
P_AUTH60='0xe11aff40878f7de0'
P_AUTH120='0xd7ec0284743863d'
P_ENGINE_FINAL='0xd17fa4ed7b0882f9'

if [ "$SAB" -eq 1 ]; then
  cp "$FRAME_SRC" "$OUT/frame.bak"; cp "$TCP_SRC" "$OUT/tcp.bak"
  restore(){ cp "$OUT/frame.bak" "$FRAME_SRC"; cp "$OUT/tcp.bak" "$TCP_SRC"; }
  trap restore EXIT

  # ---------- fault (a): frame decoder ignores checksum mismatches ----------
  python3 - "$FRAME_SRC" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "        if (want != got) {\n"
new = "        if (false and want != got) { // SABOTAGE_CHECKSUM_OFF_LANDED\n"
if s.count(old) != 1:
    sys.exit("checksum check line not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  if grep -q 'SABOTAGE_CHECKSUM_OFF_LANDED' "$FRAME_SRC"; then
    echo "SABOTAGE (a) checksum-off patch landed"
  else
    echo "SABOTAGE (a) NOT APPLIED"; restore; exit 2
  fi
  if ! build_tcp "$OUT/cache_sab_a" "$OUT/probe_sab_a"; then echo "SABOTAGE (a) build failed"; tail -20 "$OUT/build_tcp.log"; restore; exit 2; fi
  sa="$("$OUT/probe_sab_a" selftest 2>&1)"; restore
  ca=0
  if ! printf '%s\n' "$sa" | grep -q '^FRAME ok=17 total=17$'; then
    ca=1; echo "SABOTAGE (a) caught: framing self-test failed ($(printf '%s\n' "$sa" | grep '^FRAME ' | head -1); $(printf '%s\n' "$sa" | grep '^FRAME_MISMATCH' | head -2 | tr '\n' ' '))"
  fi

  # ---------- fault (b): TCP transport flips one payload byte on send --------
  python3 - "$TCP_SRC" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "        if (!writeAll(self.fd, buf[0..flen])) return ERR_TCP_SEND;\n"
new = "        if (flen > fr.FRAME_HEADER) buf[flen - 1] ^= 0x01; // SABOTAGE_TCP_FLIP_LANDED\n        if (!writeAll(self.fd, buf[0..flen])) return ERR_TCP_SEND;\n"
if s.count(old) != 1:
    sys.exit("tcp send line not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  if grep -q 'SABOTAGE_TCP_FLIP_LANDED' "$TCP_SRC"; then
    echo "SABOTAGE (b) tcp byte-flip patch landed"
  else
    echo "SABOTAGE (b) NOT APPLIED"; restore; exit 2
  fi
  if ! build_tcp "$OUT/cache_sab_b" "$OUT/probe_sab_b"; then echo "SABOTAGE (b) build failed"; tail -20 "$OUT/build_tcp.log"; restore; exit 2; fi
  dp=$(( 41000 + ($$ % 10000) ))
  rm -f "$OUT/srv_sb.log" "$OUT/a_sb.log" "$OUT/b_sb.log"
  ( cd "$ROOT/runtime" && "$OUT/probe_sab_b" server "$dp" >"$OUT/srv_sb.log" 2>&1 ) & pid_s=$!
  for i in $(seq 1 100); do grep -q '^LISTEN ' "$OUT/srv_sb.log" 2>/dev/null && break; sleep 0.05; done
  ( cd "$ROOT/runtime" && "$OUT/probe_sab_b" client "$dp" 0 >"$OUT/a_sb.log" 2>&1 ) & pid_a=$!
  ( cd "$ROOT/runtime" && "$OUT/probe_sab_b" client "$dp" 1 >"$OUT/b_sb.log" 2>&1 ) & pid_b=$!
  for i in $(seq 1 120); do
    if grep -q '^SERVER ' "$OUT/srv_sb.log" 2>/dev/null; then break; fi
    if ! kill -0 "$pid_s" 2>/dev/null; then break; fi
    sleep 0.05
  done
  # give clients a moment, then stop whatever is left
  sleep 0.3
  kill "$pid_s" "$pid_a" "$pid_b" 2>/dev/null; wait "$pid_s" "$pid_a" "$pid_b" 2>/dev/null
  restore
  sb_srv="$(grep '^SERVER ' "$OUT/srv_sb.log" 2>/dev/null | head -1)"
  cb=0
  if [ -z "$sb_srv" ]; then
    cb=1; echo "SABOTAGE (b) caught: authority produced no result under corrupted frames"
  else
    pa="$(field "$sb_srv" perr)"; fe="$(field "$sb_srv" frame_errs)"
    a120="$(field "$sb_srv" auth120)"
    if [ "$pa" != "0" ] || [ "$fe" != "0" ] || [ "$a120" != "$P_AUTH120" ]; then
      cb=1; echo "SABOTAGE (b) caught: corrupted TCP frames produced perr=$pa frame_errs=$fe auth120=$a120 (clean $P_AUTH120)"
    fi
  fi

  if [ "$ca" -eq 1 ] && [ "$cb" -eq 1 ]; then
    echo "SABOTAGE OK: both faults landed and were caught (gate exits non-zero)"
    exit 1
  fi
  echo "SABOTAGE VACUOUS: caught (a)=$ca (b)=$cb"
  exit 0
fi

# ---------------- clean run ------------------------------------------------------
if ! build_tcp "$OUT/cache_clean" "$OUT/probe_tcp"; then
  echo "FAIL: cannot build probe_netcode_tcp"; tail -30 "$OUT/build_tcp.log"; exit 1
fi
if ! build_engine "$OUT/cache_engine" "$OUT/probe_engine"; then
  echo "FAIL: cannot build probe_net_engine"; tail -30 "$OUT/build_engine.log"; exit 1
fi

# 1. framing self-test
ST="$("$OUT/probe_tcp" selftest 2>&1)"
if printf '%s\n' "$ST" | grep -q '^FRAME ok=17 total=17$'; then
  ok "framing self-test: FRAME ok=17 total=17"
else
  bad "framing self-test failed: $(printf '%s\n' "$ST" | grep '^FRAME ' | head -1)"
fi

# frame module stays socket-free and builds for Web/Wasm
if grep -Eq 'std\.posix|std\.net|@cImport|socket\(' "$FRAME_SRC"; then
  bad "netcode_frame.zig has a socket/posix dependency"
else
  ok "netcode_frame.zig is socket-free"
fi
rm -rf "$OUT/cache_framewasm"
if ( cd "$ROOT/runtime" && "$ZIG" build-obj -target wasm32-freestanding -OReleaseSmall --cache-dir "$OUT/cache_framewasm" -femit-bin="$OUT/netcode_frame_wasm.o" src/netcode_frame.zig ) >"$OUT/framewasm.log" 2>&1; then
  fb="$(wc -c < "$OUT/netcode_frame_wasm.o" | tr -d ' ')"
  ok "netcode_frame.zig builds for wasm32-freestanding (${fb} bytes)"
  echo "MEASURE frame_wasm_object_bytes=$fb"
else
  bad "netcode_frame.zig failed to build for wasm32-freestanding"; tail -10 "$OUT/framewasm.log"
fi

# 2. real two-process TCP scenario, twice
declare -A RUNS=()
for run in 1 2; do
  dp=$(( 42000 + (($$ + run * 37) % 9000) ))
  run_scenario "r$run" "$dp"
  s="$(grep '^SERVER ' "$OUT/srv_r$run.log" 2>/dev/null | head -1)"
  a="$(grep '^CLIENT ' "$OUT/a_r$run.log" 2>/dev/null | head -1)"
  b="$(grep '^CLIENT ' "$OUT/b_r$run.log" 2>/dev/null | head -1)"
  if [ -z "$s" ] || [ -z "$a" ] || [ -z "$b" ]; then
    bad "TCP run $run produced missing output (server='$s' clientA='$a' clientB='$b')"
    continue
  fi
  # separate OS processes: server pid, client pids were distinct (enforced by run_scenario)
  hashes_ok=0
  [ "$(field "$s" auth60)" = "$P_AUTH60" ] && [ "$(field "$s" auth120)" = "$P_AUTH120" ] && hashes_ok=1
  if [ "$hashes_ok" -eq 1 ]; then ok "TCP run $run: authority hashes match pinned 60/120 ($P_AUTH60 / $P_AUTH120)"; else bad "TCP run $run: authority hashes $(field "$s" auth60) / $(field "$s" auth120) != pinned"; fi
  for who in a b; do
    line=$(eval "echo \"\$$who\"")
    pl=${who/a/0}; pl=${pl/b/1}
    c60="$(field "$line" c60)"; c120="$(field "$line" c120)"
    if [ "$c60" = "$(field "$s" auth60)" ] && [ "$c120" = "$(field "$s" auth120)" ]; then
      ok "TCP run $run: client $pl hashes equal authority at checkpoints 60/120"
    else
      bad "TCP run $run: client $pl hashes $c60/$c120 != authority $(field "$s" auth60)/$(field "$s" auth120)"
    fi
    if [ "$(field "$line" perr)" = "0" ] && [ "$(field "$line" derr)" = "0" ] && [ "$(field "$line" frame_errs)" = "0" ]; then
      ok "TCP run $run: client $pl zero packet/delta/frame errors"
    else
      bad "TCP run $run: client $pl errors perr=$(field "$line" perr) derr=$(field "$line" derr) frame_errs=$(field "$line" frame_errs)"
    fi
    if [ "$(field "$line" ticks)" = "120" ]; then ok "TCP run $run: client $pl reached tick 120"; else bad "TCP run $run: client $pl ticks=$(field "$line" ticks)"; fi
    md="$(field "$line" maxdepth)"; rb="$(field "$line" rollbacks)"
    if [ -n "$md" ] && [ "$md" -ge 1 ] && [ "$md" -le 16 ] && [ "$rb" -ge 1 ]; then
      ok "TCP run $run: client $pl rollback exercised (rollbacks=$rb maxdepth=$md <= 16)"
    else
      bad "TCP run $run: client $pl rollback invalid rollbacks=$rb maxdepth=$md"
    fi
  done
  if [ "$(field "$s" joinb)" = "24" ] && [ "$(field "$b" jointick)" = "24" ] && [ "$(field "$a" jointick)" = "0" ]; then
    ok "TCP run $run: mid-match join B at tick 24 (A joined at 0)"
  else
    bad "TCP run $run: join ticks srv=$(field "$s" joinb) A=$(field "$a" jointick) B=$(field "$b" jointick)"
  fi
  if [ "$(field "$s" joins)" = "2" ] && [ "$(field "$s" inputs)" = "216" ] && [ "$(field "$s" conflicts)" = "0" ] && [ "$(field "$s" late)" = "0" ] && [ "$(field "$s" perr)" = "0" ] && [ "$(field "$s" frame_errs)" = "0" ] && [ "$(field "$s" disc_replies)" = "2" ] && [ "$(field "$s" b60)" = "1" ] && [ "$(field "$s" b120)" = "1" ]; then
    ok "TCP run $run: authority 2 joins, 216 inputs, 0 errors, 2 discovery replies, both barriers passed"
  else
    bad "TCP run $run: authority unexpected fields: $s"
  fi
  echo "MEASURE tcp_run$run server=$(echo "$s" | sed 's/^SERVER //') clientA=$(echo "$a" | sed 's/^CLIENT //') clientB=$(echo "$b" | sed 's/^CLIENT //')"
done

# 3. WebSocket transport (Node + Chromium)
LIBDIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
PWLIBS="${LILA_PWLIBS:-$ROOT/build/c5_pwlibs}"
export LILA_PLAYWRIGHT_DIR="$LIBDIR"
export NODE_PATH="$LIBDIR/node_modules${NODE_PATH:+:$NODE_PATH}"
export LD_LIBRARY_PATH="$LIBDIR/libs/lib/x86_64-linux-gnu:$LIBDIR/libs/usr/lib/x86_64-linux-gnu:$LIBDIR/libs/usr/lib/x86_64-linux-gnu/nss:$PWLIBS/usr/lib/x86_64-linux-gnu:$PWLIBS/lib/x86_64-linux-gnu:$HOME/sysroot/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
if timeout 90 node "$ROOT/scripts/netcode_ws_test.mjs" >"$OUT/ws.log" 2>&1; then
  wsline="$(grep '^WS ' "$OUT/ws.log" | tail -1)"
  if printf '%s\n' "$wsline" | grep -q 'ok=10 total=10 browser=passed'; then
    ok "WebSocket: $wsline"
  else
    bad "WebSocket test incomplete: $wsline"; tail -5 "$OUT/ws.log"
  fi
else
  bad "WebSocket test failed (exit $?)"; tail -8 "$OUT/ws.log"
fi
WS_OK="$(grep -c '^PASS: ' "$OUT/ws.log" 2>/dev/null || true)"
WS_FAIL="$(grep -c '^FAIL: ' "$OUT/ws.log" 2>/dev/null || true)"
echo "MEASURE ws_pass=$WS_OK ws_fail=$WS_FAIL"

# 4. engine timetravel wiring probe
if [ ! -x "$LILAC" ]; then
  bad "lilac not found at $LILAC (build compiler release first)"
else
  cat > "$OUT/net_cart.lila" <<'LILA'
// C8b engine probe fixture cart: reacts to 12 key bits (0-3 local, 8-11 remote).
game { title: "C8B_NET"  width: 64  height: 64  wrap: false }
key { #k0, #k1, #k2, #k3, #k4, #k5, #k6, #k7, #k8, #k9, #k10, #k11 }
global { t: i64  x: fixed  y: fixed  score: i64 }
fn init() { }
fn update() {
  if (key(#k0)) { x = x - 2.0; }
  if (key(#k1)) { x = x + 2.0; }
  if (key(#k2)) { y = y - 2.0; }
  if (key(#k3)) { y = y + 2.0; score = score + 1i64; }
  if (key(#k8)) { x = x + 1.0; score = score + 1i64; }
  if (key(#k9)) { x = x - 1.0; score = score + 2i64; }
  if (key(#k10)) { y = y + 1.0; }
  if (key(#k11)) { score = score + 3i64; }
  t = t + 1i64;
}
fn draw() { }
LILA
  if "$LILAC" build "$OUT/net_cart.lila" -o "$OUT/net_cart.libyte" >"$OUT/net_cart.log" 2>&1 && [ -s "$OUT/net_cart.libyte" ]; then
    ok "compiled engine probe cart ($(wc -c < "$OUT/net_cart.libyte" | tr -d ' ') B)"
    if ( cd "$OUT" && timeout 60 "$OUT/probe_engine" "$OUT/net_cart.libyte" >"$OUT/engine.log" 2>&1 ); then
      el="$(grep '^ENGINE ' "$OUT/engine.log" | head -1)"
      echo "   $el"
      echo "MEASURE engine=$(echo "$el" | sed 's/^ENGINE //')"
      if [ "$(field "$el" converged)" = "YES" ] && [ "$(field "$el" timetravel_exact)" = "YES" ] && [ "$(field "$el" mismatches)" = "0" ] && [ "$(field "$el" tcp_errors)" = "0" ] && [ "$(field "$el" golden_final)" = "$P_ENGINE_FINAL" ] && [ "$(field "$el" final)" = "$P_ENGINE_FINAL" ]; then
        ok "engine timetravel: golden=final=$P_ENGINE_FINAL, 0 mismatches, tcp 120/120, rollbacks=$(field "$el" rollbacks) maxdepth=$(field "$el" maxdepth)"
      else
        bad "engine probe outside expectations: $el"
      fi
      if [ "$(field "$el" rollbacks)" -ge 1 ] && [ "$(field "$el" maxdepth)" -le 16 ] && [ "$(field "$el" tcp_sent)" = "120" ] && [ "$(field "$el" tcp_recv)" = "120" ]; then
        ok "engine rollback: rollbacks=$(field "$el" rollbacks), resim_frames=$(field "$el" resim_frames), tcp_sent=$(field "$el" tcp_sent) tcp_recv=$(field "$el" tcp_recv)"
      else
        bad "engine rollback stats unexpected: $el"
      fi
    else
      bad "engine probe failed: $(tail -2 "$OUT/engine.log")"
    fi
  else
    bad "could not compile engine probe cart: $(tail -2 "$OUT/net_cart.log")"
  fi
fi

echo "C8B RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "C8B OK: two-process TCP transport + loopback discovery converge at ticks 60/120; WebSocket (Node+Chromium) framing matches Zig; engine timetravel rollback matches golden with 0 mismatches"
exit 0

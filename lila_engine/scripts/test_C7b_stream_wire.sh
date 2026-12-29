#!/usr/bin/env bash
# Slice C7b — wire the chunk boundary into .lilapak/asset loading and
# engine.frame(), with a nearest-first priority option.
#
# What this gate proves:
#   1. The engine knob WORLD_STREAM is off by default (the shipped Wasm/runner
#      config is untouched) and the runtime wire has no heap allocator and no
#      c.mem access (it lives outside the hashed timeline).
#   2. A real LPAK1 .lilapak with an LMAN region and two CHNK regions passes
#      the shipped pak.load verification, and probe_world_stream_wire drives
#      the REAL engine VM (engine.init/engine.frame) with the shipped
#      world_stream_runtime.zig configured from CHNK index 0 (lowest_id) and
#      index 1 (nearest).
#   3. The runtime manager ticked by engine.frame() matches an independent
#      shadow world_stream.Manager on every frame's visible hash, has
#      placeholder honesty (half_built=0), and never moves c.mem state hashes
#      (timeline state equals the unconfigured baseline).
#   4. Nearest-first priority: every new build pick equals an independent
#      nearest-chunk search, and the nearest order differs from lowest-id.
#   5. The asset plane path (blob at offset 0 and at offset 32) gives the
#      same orders as the matching .lilapak runs; all 12 named error codes
#      are exercised; a failed configure leaves the wire unconfigured.
#   6. Two clean probe runs are byte-identical.
#
# --sabotage patches shipped code twice, proves both patches landed, and
# requires BOTH faults to be caught (gate exits NON-ZERO):
#   (a) world_stream.zig ignores Manager.priority == .nearest -> nearest run
#       disagrees with the shadow manager / matches the lowest-id order;
#   (b) engine.zig skips the frameTick() call -> runtime ticks stay 0.
# Files are restored in an EXIT trap; each leg uses its own zig cache dir.
#
# Usage: bash lila_engine/scripts/test_C7b_stream_wire.sh [--sabotage]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="$ROOT/build/batch_probe/c7b_wire_gate"
CFG="$ROOT/runtime/src/engine_config.zig"
RT="$ROOT/runtime/src/world_stream_runtime.zig"
WS="$ROOT/runtime/src/world_stream.zig"
ENG="$ROOT/runtime/src/engine.zig"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

field(){ printf '%s\n' "$1" | grep -oE "(^| )$2=[^ ]+" | head -1 | cut -d= -f2; }
line_of(){ printf '%s\n' "$1" | grep -E "^$2 " | head -1; }

build_probe(){ # cache bin
  local cache="$1" bin="$2"
  rm -rf "$cache"
  cp "$CFG" "$OUT/cfg.bak"
  if ! python3 - "$CFG" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "pub const WORLD_STREAM: bool = false;"
new = "pub const WORLD_STREAM: bool = true;"
if s.count(old) != 1:
    sys.exit("WORLD_STREAM=false line not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  then
    echo "error: cannot flip WORLD_STREAM in engine_config.zig" >&2
    cp "$OUT/cfg.bak" "$CFG"
    return 2
  fi
  ( cd "$ROOT/runtime" && "$ZIG" build-exe -OReleaseFast -lc --cache-dir "$cache" -femit-bin="$bin" src/probe_world_stream_wire.zig ) >"$OUT/build.log" 2>&1
  local r=$?
  cp "$OUT/cfg.bak" "$CFG"
  return $r
}

build_cart(){
  [ -x "$LILAC" ] || return 2
  cat > "$OUT/cart.lila" <<'LILA'
// C7b engine probe fixture cart: reacts to key bits 0-3.
game { title: "C7B_STREAM"  width: 64  height: 64  wrap: false }
key { #k0, #k1, #k2, #k3 }
global { t: i64  x: fixed  y: fixed  score: i64 }
fn init() { }
fn update() {
  if (key(#k0)) { x = x - 2.0; }
  if (key(#k1)) { x = x + 2.0; }
  if (key(#k2)) { y = y - 2.0; }
  if (key(#k3)) { y = y + 2.0; score = score + 1i64; }
  t = t + 1i64;
}
fn draw() { }
LILA
  "$LILAC" build "$OUT/cart.lila" -o "$OUT/cart.libyte" >"$OUT/cart.log" 2>&1
}

if [ "$SAB" -eq 1 ]; then
  cp "$WS" "$OUT/ws.bak"; cp "$ENG" "$OUT/eng.bak"; cp "$CFG" "$OUT/cfg.bak"
  restore(){ cp "$OUT/ws.bak" "$WS"; cp "$OUT/eng.bak" "$ENG"; cp "$OUT/cfg.bak" "$CFG"; }
  trap restore EXIT

  # ---------- fault (a): nearest-first priority ignored --------------------
  python3 - "$WS" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "                    if (self.priority == .nearest) {"
new = "                    if (false and self.priority == .nearest) { // SABOTAGE_NEAREST_OFF_LANDED"
if s.count(old) != 1:
    sys.exit("nearest branch not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  if grep -q 'SABOTAGE_NEAREST_OFF_LANDED' "$WS"; then
    echo "SABOTAGE (a) nearest-off patch landed"
  else
    echo "SABOTAGE (a) NOT APPLIED"; restore; exit 2
  fi
  if ! build_probe "$OUT/cache_sab_a" "$OUT/probe_sab_a"; then
    echo "SABOTAGE (a) build failed"; tail -20 "$OUT/build.log"; restore; exit 2
  fi
  RA="$("$OUT/probe_sab_a" "$OUT/cart.libyte" 2>&1)"; restore
  low_a="$(line_of "$RA" "WIRE pak_lowest")"
  near_a="$(line_of "$RA" "WIRE pak_nearest")"
  ca=0
  ol="$(field "$low_a" order)"; on="$(field "$near_a" order)"
  nm="$(field "$near_a" mismatches)"; nl="$(field "$near_a" loads)"
  if [ -n "$near_a" ] && { [ "$on" = "$ol" ] || [ "$nm" != "0" ] || [ "$nl" != "62" ]; }; then
    ca=1
    echo "SABOTAGE (a) caught: nearest run order=$on (lowest order=$ol) mismatches=$nm loads=$nl"
  fi

  # ---------- fault (b): engine.frame() does not tick the stream -----------
  python3 - "$ENG" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = '    if (comptime @import("engine_config.zig").WORLD_STREAM) @import("world_stream_runtime.zig").frameTick();\n'
new = '    // SABOTAGE_FRAMETICK_OFF_LANDED\n'
if s.count(old) != 1:
    sys.exit("engine frameTick line not found exactly once")
open(p, "w").write(s.replace(old, new))
PY
  if grep -q 'SABOTAGE_FRAMETICK_OFF_LANDED' "$ENG"; then
    echo "SABOTAGE (b) frameTick-off patch landed"
  else
    echo "SABOTAGE (b) NOT APPLIED"; restore; exit 2
  fi
  if ! build_probe "$OUT/cache_sab_b" "$OUT/probe_sab_b"; then
    echo "SABOTAGE (b) build failed"; tail -20 "$OUT/build.log"; restore; exit 2
  fi
  RB="$("$OUT/probe_sab_b" "$OUT/cart.libyte" 2>&1)"; restore
  low_b="$(line_of "$RB" "WIRE pak_lowest")"
  cb=0
  tb="$(field "$low_b" ticks)"; mb="$(field "$low_b" mismatches)"; lb="$(field "$low_b" loads)"
  if [ -z "$low_b" ] || [ "$tb" != "240" ] || [ "$mb" != "0" ] || [ "$lb" = "0" ]; then
    cb=1
    echo "SABOTAGE (b) caught: pak_lowest ticks=$tb loads=$lb mismatches=$mb (clean: 240 / 65 / 0)"
  fi

  if [ "$ca" -eq 1 ] && [ "$cb" -eq 1 ]; then
    echo "SABOTAGE OK: both faults landed and were caught (gate exits non-zero)"
    exit 1
  fi
  echo "SABOTAGE VACUOUS: caught (a)=$ca (b)=$cb"
  exit 0
fi

# ---------------- clean run ------------------------------------------------------
if ! build_probe "$OUT/cache_clean" "$OUT/probe"; then
  echo "FAIL: cannot build probe_world_stream_wire"; tail -30 "$OUT/build.log"; exit 1
fi
if ! build_cart; then
  echo "FAIL: cannot build fixture cart with lilac at $LILAC"; tail -10 "$OUT/cart.log" 2>/dev/null; exit 1
fi
[ -s "$OUT/cart.libyte" ] || { echo "FAIL: missing cart.libyte"; exit 1; }

if grep -q 'pub const WORLD_STREAM: bool = false;' "$CFG"; then
  ok "engine_config.zig restored to default WORLD_STREAM=false"
else
  bad "engine_config.zig did not keep default WORLD_STREAM=false"
fi
if grep -Eq '@import\("core\.zig"\)|std\.heap|Allocator|page_allocator' "$RT"; then
  bad "world_stream_runtime.zig touches c.mem or a heap allocator"
else
  ok "world_stream_runtime.zig has no c.mem access and no heap allocator"
fi

t0=$(date +%s%N)
"$OUT/probe" "$OUT/cart.libyte" >"$OUT/run1.txt" 2>&1
rc1=$?
t1=$(date +%s%N)
"$OUT/probe" "$OUT/cart.libyte" >"$OUT/run2.txt" 2>&1
rc2=$?
[ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] || { echo "FAIL: probe exited rc=$rc1/$rc2"; tail -12 "$OUT/run1.txt"; exit 1; }
ms=$(( (t1 - t0) / 1000000 ))
echo "MEASURE clean_probe_2runs_ms=$ms"

O="$OUT/run1.txt"
OC="$(cat "$OUT/run1.txt")"
if cmp -s "$OUT/run1.txt" "$OUT/run2.txt"; then
  ok "determinism: two clean probe runs are byte-identical"
else
  bad "two clean probe runs differ"
fi

PAK_LINE="$(line_of "$OC" "PAK")"
echo "   $PAK_LINE"
if [ "$(field "$PAK_LINE" regions)" = "3" ] && [ "$(field "$PAK_LINE" bytes)" = "21808" ]; then
  ok "LPAK1 pak verified by pak.load: 3 regions, 21808 bytes"
else
  bad "pak.load result unexpected: $PAK_LINE"
fi

check_wire(){ # name key want
  local name="$1" key="$2" want="$3" ln got
  ln="$(line_of "$OC" "WIRE $name")"
  got="$(field "$ln" "$key")"
  if [ "$got" = "$want" ]; then
    ok "$name $key=$got"
  else
    bad "$name $key: got '$got' want '$want'"
  fi
}
echo "   $(line_of "$OC" "WIRE pak_lowest")"
echo "   $(line_of "$OC" "WIRE pak_nearest")"

# pak CHNK index 0 -> lowest_id
check_wire pak_lowest loads 65
check_wire pak_lowest unloads 54
check_wire pak_lowest ticks 240
check_wire pak_lowest mismatches 0
check_wire pak_lowest half_built 0
check_wire pak_lowest pending 65
check_wire pak_lowest peak 13
check_wire pak_lowest order 0x602a245ed91c6f44
check_wire pak_lowest unload_order 0xb0c5c6f1f83007a1
check_wire pak_lowest final_visible 0xee895c23bfa8293d
check_wire pak_lowest state 0xf55a04e7aff5807d
check_wire pak_lowest last_status 0

# asset plane offset 0 -> same as pak lowest
check_wire asset_offset0_lowest loads 65
check_wire asset_offset0_lowest unloads 54
check_wire asset_offset0_lowest ticks 240
check_wire asset_offset0_lowest mismatches 0
check_wire asset_offset0_lowest half_built 0
check_wire asset_offset0_lowest pending 65
check_wire asset_offset0_lowest order 0x602a245ed91c6f44
check_wire asset_offset0_lowest unload_order 0xb0c5c6f1f83007a1
check_wire asset_offset0_lowest final_visible 0xee895c23bfa8293d
check_wire asset_offset0_lowest state 0xf55a04e7aff5807d

# pak CHNK index 1 -> nearest-first
check_wire pak_nearest loads 62
check_wire pak_nearest unloads 51
check_wire pak_nearest ticks 240
check_wire pak_nearest mismatches 0
check_wire pak_nearest half_built 0
check_wire pak_nearest pending 62
check_wire pak_nearest peak 13
check_wire pak_nearest order 0x9c50d5f79175ebcc
check_wire pak_nearest unload_order 0xdbc77b7dc50afca9
check_wire pak_nearest final_visible 0xee895c23bfa8293d
check_wire pak_nearest state 0xf55a04e7aff5807d
check_wire pak_nearest last_status 0

# asset plane offset 32 -> same as pak nearest
check_wire asset_offset32_nearest loads 62
check_wire asset_offset32_nearest unloads 51
check_wire asset_offset32_nearest ticks 240
check_wire asset_offset32_nearest mismatches 0
check_wire asset_offset32_nearest half_built 0
check_wire asset_offset32_nearest pending 62
check_wire asset_offset32_nearest order 0x9c50d5f79175ebcc
check_wire asset_offset32_nearest unload_order 0xdbc77b7dc50afca9
check_wire asset_offset32_nearest final_visible 0xee895c23bfa8293d
check_wire asset_offset32_nearest state 0xf55a04e7aff5807d

BASE_LINE="$(line_of "$OC" "BASELINE")"
echo "   $BASE_LINE"
for kv in state=0xf55a04e7aff5807d runtime_reset=YES inert=YES errors_ok=12 errors_total=12 off_after_fail=YES off_tick=YES; do
  k="${kv%%=*}"; w="${kv#*=}"; g="$(field "$BASE_LINE" "$k")"
  if [ "$g" = "$w" ]; then ok "baseline $k=$g"; else bad "baseline $k: got '$g' want '$w'"; fi
done

NEAR_LINE="$(line_of "$OC" "NEAREST")"
echo "   $NEAR_LINE"
for kv in checks=62 mismatch=0 differs_from_lowest=9 low_vs_near_order_differs=YES asset0_matches_paklow=YES asset32_matches_paknear=YES; do
  k="${kv%%=*}"; w="${kv#*=}"; g="$(field "$NEAR_LINE" "$k")"
  if [ "$g" = "$w" ]; then ok "nearest $k=$g"; else bad "nearest $k: got '$g' want '$w'"; fi
done

if grep -q '^TIMELINE state_unchanged=YES$' "$O"; then
  ok "timeline: c.mem state hash unchanged by streaming in all 4 runs"
else
  bad "timeline: stream wiring moved the c.mem state hash"
fi
if grep -q '^WIRE_FAIL\|^WIRE_ERRFAIL\|^WIRE_ERROR' "$O"; then
  bad "probe reported WIRE_FAIL/WIRE_ERRFAIL"
else
  ok "no WIRE_FAIL/WIRE_ERRFAIL lines"
fi

echo "C7b RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

#!/usr/bin/env bash
# scripts/test_lua_frontend.sh — Slice 15a: Lua 5.4 subset front end.
#
# Proves:
#   - the Lua subset lowers to LILA-SSA and every emitted module passes the
#     static verifier (E_SSA_* rejections stay named)
#   - >= 8 deterministic .lua fixtures produce their pinned outputs through
#     the LUA_OP bridge (integer // and %, closure capture, array+hash table,
#     numeric and generic for, control flow, recursion, booleans, math/string)
#   - an unsupported feature returns its exact named E_LUA_UNSUPPORTED_* code
#     with line and column
#   - one fixture written as .lua and equivalent .lila gives the same state
#     hash after 60 ticks on Zig, C AOT and LLVM AOT
#   - Wasm size with LUA off (default pin unchanged) and on, plus dead-strip
#     proof: an off build succeeds with lua_rt.zig replaced by @compileError
#   - >= 3 anti-vacuous sabotage legs, each asserted landed before build/run,
#     each makes the fixture check fail
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
[ -x "$ZIG" ] || ZIG="$(command -v zig || true)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -x "$ZIG" ] || { echo "FAIL: no zig (set ZIG=/path/to/zig)"; exit 2; }
[ -d "$ROOT/tests/lua" ] || { echo "FAIL: missing tests/lua"; exit 2; }

PIN_BYTES=1081598
PIN_SHA="32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda"

# --- temp runtime copies -----------------------------------------------------
mkdir -p "$TMP/rt_on" "$TMP/rt_off"
cp -r "$ROOT/runtime/src/." "$TMP/rt_on/"
cp -r "$ROOT/runtime/src/." "$TMP/rt_off/"
sed -i 's/pub const LUA: bool = false;/pub const LUA: bool = true;/' "$TMP/rt_on/engine_config.zig"
grep -q 'pub const LUA: bool = true;' "$TMP/rt_on/engine_config.zig" || bad "LUA=true patch did not land in rt_on"
grep -q 'pub const LUA: bool = false;' "$TMP/rt_off/engine_config.zig" || bad "LUA=false missing in rt_off"

# --- AOT sources (fast): both the .lua and the .lila cart, so each AOT
#     executable runs its own cart with the cart-hash guard satisfied --------
for pair in "lua:samehash.lua" "lila:samehash.lila"; do
  tag="${pair%%:*}"; src="${pair##*:}"
  mkdir -p "$TMP/c_$tag" "$TMP/ll_$tag"
  if ( cd "$TMP/c_$tag" && "$LILAC" aot "$ROOT/tests/lua/$src" -o . >build.log 2>&1 \
       && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 ); then
    ok "C AOT object generated from $src"
  else bad "C AOT $src generation failed: $(tail -3 "$TMP/c_$tag/build.log")"; fi
  if ( cd "$TMP/ll_$tag" && "$LILAC" aot-llvm "$ROOT/tests/lua/$src" -o . >build.log 2>&1 \
       && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 ); then
    ok "LLVM AOT object generated from $src"
  else bad "LLVM AOT $src generation failed: $(tail -3 "$TMP/ll_$tag/build.log")"; fi
done

# --- sabotage runtime copies: patch, assert marker landed BEFORE build ------
mkdir -p "$TMP/sab_mod" "$TMP/sab_tbl" "$TMP/sab_arg"
cp -r "$TMP/rt_on/." "$TMP/sab_mod/"
cp -r "$TMP/rt_on/." "$TMP/sab_tbl/"
cp -r "$TMP/rt_on/." "$TMP/sab_arg/"
python3 - "$TMP/sab_mod/lua_rt.zig" "$TMP/sab_tbl/lua_rt.zig" "$TMP/sab_arg/vm.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="    return @bitCast(a - q * b);"
new="    return @bitCast(a - q * b + 1.0); // SABOTAGE_LUA_FLOORMOD_LANDED"
assert old in s, "floorMod anchor missing"
open(p,'w').write(s.replace(old,new,1))
p=sys.argv[2]; s=open(p).read()
old="pub fn tableGet(h_in: u32, str_key: bool, key_bits: u32) u32 {\n    if (!sa.handleValid(h_in)) return 0;"
new="pub fn tableGet(h_in: u32, str_key: bool, key_bits: u32) u32 {\n    if (!sa.handleValid(h_in)) return 0;\n    if (str_key) return 0; // SABOTAGE_LUA_TABLE_HASH_LANDED"
assert old in s, "tableGet anchor missing"
open(p,'w').write(s.replace(old,new,1))
p=sys.argv[3]; s=open(p).read()
old="            if (n >= 1) tables.mineCall(fi, args[0..@min(n, 8)], @min(n, 8));"
new="            if (n >= 2) args[1] = 0; // SABOTAGE_LUA_CALL_ARG_LANDED\n            if (n >= 1) tables.mineCall(fi, args[0..@min(n, 8)], @min(n, 8));"
assert old in s, "OP_CALL_FN anchor missing"
open(p,'w').write(s.replace(old,new,1))
PY
for pair in "sab_mod/lua_rt.zig:SABOTAGE_LUA_FLOORMOD_LANDED" "sab_tbl/lua_rt.zig:SABOTAGE_LUA_TABLE_HASH_LANDED" "sab_arg/vm.zig:SABOTAGE_LUA_CALL_ARG_LANDED"; do
  f="${pair%%:*}"; m="${pair##*:}"
  if grep -qF "$m" "$TMP/$f"; then
    echo "SABOTAGE $m landed before build/run"
  else bad "sabotage marker $m missing before build/run"; fi
done

# --- dead-strip copy: replacing lua_rt.zig with a compile error must not break
#     the LUA=false build -----------------------------------------------------
mkdir -p "$TMP/rt_strip"
cp -r "$TMP/rt_off/." "$TMP/rt_strip/"
cat > "$TMP/rt_strip/lua_rt.zig" <<'EOF'
comptime { @compileError("SABOTAGE_LUA_FRONTEND_LINKED_LANDED"); }
EOF
if grep -qF 'SABOTAGE_LUA_FRONTEND_LINKED_LANDED' "$TMP/rt_strip/lua_rt.zig"; then
  echo "SABOTAGE_LUA_FRONTEND_LINKED_LANDED strip probe landed before build"
else bad "strip probe marker missing before build"; fi

# --- builds in parallel ------------------------------------------------------
ZFLAGS=(-target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall)
( cd "$TMP/rt_on" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" ) >"$TMP/build_runner_on.log" 2>&1 &
P_RUN=$!
( cd "$TMP/sab_mod" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_mod" ) >"$TMP/build_sab_mod.log" 2>&1 &
P_S1=$!
( cd "$TMP/sab_tbl" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_tbl" ) >"$TMP/build_sab_tbl.log" 2>&1 &
P_S2=$!
( cd "$TMP/sab_arg" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_arg" ) >"$TMP/build_sab_arg.log" 2>&1 &
P_S3=$!
( cd "$TMP/rt_on" && "$ZIG" build-exe wasm.zig "${ZFLAGS[@]}" -femit-bin="$TMP/w_on.wasm" ) >"$TMP/build_w_on.log" 2>&1 &
P_WON=$!
( cd "$TMP/rt_off" && "$ZIG" build-exe wasm.zig "${ZFLAGS[@]}" -femit-bin="$TMP/w_off.wasm" ) >"$TMP/build_w_off.log" 2>&1 &
P_WOFF=$!
( cd "$TMP/rt_strip" && "$ZIG" build-exe wasm.zig "${ZFLAGS[@]}" -femit-bin="$TMP/w_strip.wasm" ) >"$TMP/build_w_strip.log" 2>&1 &
P_WSTRIP=$!
for tag in lua lila; do
  if [ -f "$TMP/c_$tag/lila_aot.o" ]; then
    ( cd "$TMP/c_$tag" && "$ZIG" build-exe "$TMP/rt_on/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c_$tag/p" ) >"$TMP/c_$tag/link.log" 2>&1 &
    eval "P_C_${tag}=$!"
  else eval "P_C_${tag}=''"; fi
  if [ -f "$TMP/ll_$tag/lila_aot.o" ]; then
    ( cd "$TMP/ll_$tag" && "$ZIG" build-exe "$TMP/rt_on/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll_$tag/p" ) >"$TMP/ll_$tag/link.log" 2>&1 &
    eval "P_LL_${tag}=$!"
  else eval "P_LL_${tag}=''"; fi
done

wait "$P_RUN"; RC=$?
if [ "$RC" -eq 0 ] && [ -x "$TMP/runner_on" ]; then ok "built native runner (LUA on)"; else bad "native runner build failed: $(tail -3 "$TMP/build_runner_on.log")"; fi
wait "$P_S1"; RC=$?
[ "$RC" -eq 0 ] && ok "built sabotaged floorMod runner" || bad "sabotaged floorMod runner build failed: $(tail -3 "$TMP/build_sab_mod.log")"
wait "$P_S2"; RC=$?
[ "$RC" -eq 0 ] && ok "built sabotaged table-hash runner" || bad "sabotaged table runner build failed: $(tail -3 "$TMP/build_sab_tbl.log")"
wait "$P_S3"; RC=$?
[ "$RC" -eq 0 ] && ok "built sabotaged call-arg runner" || bad "sabotaged call-arg runner build failed: $(tail -3 "$TMP/build_sab_arg.log")"
wait "$P_WON"; RC=$?
[ "$RC" -eq 0 ] && [ -f "$TMP/w_on.wasm" ] && ok "built Wasm (LUA on)" || bad "Wasm LUA on build failed: $(tail -3 "$TMP/build_w_on.log")"
wait "$P_WOFF"; RC=$?
[ "$RC" -eq 0 ] && [ -f "$TMP/w_off.wasm" ] && ok "built Wasm (LUA off)" || bad "Wasm LUA off build failed: $(tail -3 "$TMP/build_w_off.log")"
wait "$P_WSTRIP"; RC=$?
[ "$RC" -eq 0 ] && [ -f "$TMP/w_strip.wasm" ] && ok "Wasm LUA off builds with lua_rt.zig disabled (dead-strip proof)" || bad "Wasm off dead-strip build failed: $(tail -3 "$TMP/build_w_strip.log")"
for tag in lua lila; do
  pc="P_C_$tag"; pll="P_LL_$tag"
  if [ -n "${!pc:-}" ]; then wait "${!pc}"; [ -x "$TMP/c_$tag/p" ] && ok "linked C AOT runner ($tag cart)" || bad "C AOT $tag link failed: $(tail -3 "$TMP/c_$tag/link.log")"; else bad "C AOT $tag object missing"; fi
  if [ -n "${!pll:-}" ]; then wait "${!pll}"; [ -x "$TMP/ll_$tag/p" ] && ok "linked LLVM AOT runner ($tag cart)" || bad "LLVM AOT $tag link failed: $(tail -3 "$TMP/ll_$tag/link.log")"; else bad "LLVM AOT $tag object missing"; fi
done

# --- fixture checks ----------------------------------------------------------
extract_out() { # stderr log -> printed lines only
  sed -n '/^mosaic stream profile/{n;:a;/^lila-engine profile/q;p;n;ba}' "$1"
}
run_out() { # runner libyte outfile
  local runner="$1" lib="$2" out="$3"
  mkdir -p "$TMP/run"
  ( cd "$TMP/run" && timeout 30 "$runner" "$lib" --noauto --no-audio --frames 1 >"$out.stdout" 2>"$out.stderr" )
  local rc=$?
  extract_out "$out.stderr" > "$out"
  return $rc
}
fixture_expect() {
  case "$1" in
    arith_loop) printf '35\n3\n-4\n3\n-3\n' ;;
    closure_capture) printf '15\n50\n30\n' ;;
    control_flow) printf '2\n15\n6\n' ;;
    functions_recursion) printf '720\n55\n' ;;
    generic_for) printf '26\n8\n' ;;
    logic_bool) printf 'false\ntrue\ntrue\nfalse\ntrue\ntrue\ntrue\nfalse\nfalse\ntrue\n' ;;
    math_string) printf '7\n8\n4\n1024\n9\n3\n8\n-3\n5\nAB\ncd\nbcd\nxyxyxy\n65\nabc\n' ;;
    numeric_for) printf '30\n30\n81\n' ;;
    table_array_hash) printf '100\n15\n4\n15\n' ;;
    *) return 1 ;;
  esac
}

FIXTURES="arith_loop closure_capture control_flow functions_recursion generic_for logic_bool math_string numeric_for table_array_hash"
if [ -x "$TMP/runner_on" ]; then
  mkdir -p "$TMP/carts"
  for name in $FIXTURES; do
    src="$ROOT/tests/lua/$name.lua"
    if ! "$LILAC" build "$src" -o "$TMP/carts/$name.libyte" >"$TMP/carts/$name.build.log" 2>&1; then
      bad "$name: build failed: $(tail -2 "$TMP/carts/$name.build.log")"; continue
    fi
    # every emitted module is verified by lila_ssa::verify
    if "$LILAC" ssa "$src" --out "$TMP/carts/$name.ssa" >"$TMP/carts/$name.ssa.log" 2>&1 \
       && grep -q 'verified (version' "$TMP/carts/$name.ssa.log"; then
      ok "$name: emitted SSA verified ($(grep -o 'verified (.*)' "$TMP/carts/$name.ssa.log" | head -1))"
    else bad "$name: SSA verification failed: $(tail -2 "$TMP/carts/$name.ssa.log")"; fi
    if run_out "$TMP/runner_on" "$TMP/carts/$name.libyte" "$TMP/carts/$name.out"; then :; else
      bad "$name: runner failed"; continue
    fi
    fixture_expect "$name" > "$TMP/carts/$name.expect"
    if cmp -s "$TMP/carts/$name.out" "$TMP/carts/$name.expect"; then
      ok "$name: output pinned ($(tr '\n' ',' < "$TMP/carts/$name.out" | sed 's/,$//'))"
    else
      bad "$name: output mismatch; got [$(tr '\n' ',' < "$TMP/carts/$name.out")] want [$(tr '\n' ',' < "$TMP/carts/$name.expect")]"
    fi
  done
else
  bad "no native LUA-on runner; fixtures skipped"
fi

# --- unsupported feature exact named error ----------------------------------
printf 'goto done\n' > "$TMP/goto.lua"
out="$("$LILAC" build "$TMP/goto.lua" -o "$TMP/goto.libyte" 2>&1 || true)"
"$LILAC" build "$TMP/goto.lua" -o "$TMP/goto.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_GOTO:1:1'; then
  ok "goto returns exact E_LUA_UNSUPPORTED_GOTO:1:1"
else bad "goto unsupported error wrong: rc=$rc output=$out"; fi
printf 'pcall(f)\n' > "$TMP/pcall.lua"
out="$("$LILAC" build "$TMP/pcall.lua" -o "$TMP/pcall.libyte" 2>&1 || true)"
"$LILAC" build "$TMP/pcall.lua" -o "$TMP/pcall.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_PCALL:1:'; then
  ok "pcall returns exact E_LUA_UNSUPPORTED_PCALL with line:col"
else bad "pcall unsupported error wrong: rc=$rc output=$out"; fi

# --- verifier negative: invalid module fails with exact E_SSA_* -------------
printf '{"format":"LILA-SSA","version":99}\n' > "$TMP/bad_ssa.json"
out="$("$LILAC" ssa --verify "$TMP/bad_ssa.json" 2>&1 || true)"
"$LILAC" ssa --verify "$TMP/bad_ssa.json" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_SSA_VERSION'; then
  ok "invalid SSA module rejected with exact E_SSA_VERSION"
else bad "invalid SSA module wrong: rc=$rc output=$out"; fi

# --- same-hash proof: .lua vs .lila, 60 ticks, Zig / C AOT / LLVM AOT -------
HASH_ZIG=""; HASH_C=""; HASH_LL=""
if "$LILAC" build "$ROOT/tests/lua/samehash.lua" -o "$TMP/sh_lua.libyte" >"$TMP/sh_lua.log" 2>&1 \
   && "$LILAC" build "$ROOT/tests/lua/samehash.lila" -o "$TMP/sh_lila.libyte" >"$TMP/sh_lila.log" 2>&1; then
  ok "compiled samehash.lua and samehash.lila"
  hash_of() { # runner libyte [--aot] [--noauto?]
    ( cd "$TMP" && timeout 60 "$1" "$2" --noauto --no-audio --frames 60 --state-hash ${3:-} 2>&1 ) \
      | grep -oE 'state hash: 0x[0-9A-F]+' | tail -1 | awk '{print $NF}'
  }
  if [ -x "$TMP/runner_on" ]; then
    HL=$(hash_of "$TMP/runner_on" "$TMP/sh_lua.libyte")
    HI=$(hash_of "$TMP/runner_on" "$TMP/sh_lila.libyte")
    if [ -n "$HL" ] && [ "$HL" = "$HI" ]; then
      HASH_ZIG="$HL"; ok "Zig 60-tick state hash .lua == .lila ($HL)"
    else bad "Zig hash mismatch: lua=$HL lila=$HI"; fi
  else bad "Zig same-hash skipped (no runner)"; fi
  if [ -x "$TMP/c_lua/p" ] && [ -x "$TMP/c_lila/p" ]; then
    HL=$(hash_of "$TMP/c_lua/p" "$TMP/sh_lua.libyte" "--aot")
    HI=$(hash_of "$TMP/c_lila/p" "$TMP/sh_lila.libyte" "--aot")
    if [ -n "$HL" ] && [ "$HL" = "$HI" ]; then
      HASH_C="$HL"; ok "C AOT 60-tick state hash .lua == .lila ($HL)"
    else bad "C AOT hash mismatch: lua=$HL lila=$HI"; fi
  else bad "C AOT same-hash skipped (no binary)"; fi
  if [ -x "$TMP/ll_lua/p" ] && [ -x "$TMP/ll_lila/p" ]; then
    HL=$(hash_of "$TMP/ll_lua/p" "$TMP/sh_lua.libyte" "--aot")
    HI=$(hash_of "$TMP/ll_lila/p" "$TMP/sh_lila.libyte" "--aot")
    if [ -n "$HL" ] && [ "$HL" = "$HI" ]; then
      HASH_LL="$HL"; ok "LLVM AOT 60-tick state hash .lua == .lila ($HL)"
    else bad "LLVM AOT hash mismatch: lua=$HL lila=$HI"; fi
  else bad "LLVM AOT same-hash skipped (no binary)"; fi
  if [ -n "$HASH_ZIG" ] && [ "$HASH_ZIG" = "$HASH_C" ] && [ "$HASH_ZIG" = "$HASH_LL" ]; then
    ok "Zig == C AOT == LLVM AOT state hash at 60 ticks ($HASH_ZIG)"
  else bad "cross-runtime hash mismatch: zig=$HASH_ZIG c=$HASH_C llvm=$HASH_LL"; fi
else
  bad "samehash build failed: $(tail -2 "$TMP/sh_lua.log" "$TMP/sh_lila.log")"
fi

# --- Wasm size off/on and dead-strip pin ------------------------------------
if [ -f "$TMP/w_off.wasm" ] && [ -f "$TMP/w_on.wasm" ]; then
  SZ_OFF=$(stat -c '%s' "$TMP/w_off.wasm")
  SZ_ON=$(stat -c '%s' "$TMP/w_on.wasm")
  SHA_OFF=$(sha256sum "$TMP/w_off.wasm" | cut -d' ' -f1)
  SHA_ON=$(sha256sum "$TMP/w_on.wasm" | cut -d' ' -f1)
  echo "WASM_SIZE LUA off=$SZ_OFF sha=$SHA_OFF; on=$SZ_ON sha=$SHA_ON; delta=$((SZ_ON - SZ_OFF))"
  if [ "$SZ_OFF" = "$PIN_BYTES" ] && [ "$SHA_OFF" = "$PIN_SHA" ]; then
    ok "Wasm LUA off keeps default pin ($SZ_OFF B, sha256 ${SHA_OFF:0:16}...)"
  else bad "Wasm LUA off moved pin: $SZ_OFF B sha=$SHA_OFF"; fi
  if [ "$SZ_ON" -ge "$SZ_OFF" ]; then
    ok "Wasm LUA on size measured ($SZ_ON B, delta $((SZ_ON - SZ_OFF)) B)"
  else bad "Wasm LUA on smaller than off ($SZ_ON < $SZ_OFF)"; fi
else bad "Wasm size check skipped (missing wasm)"; fi
if [ -f "$TMP/w_strip.wasm" ]; then
  SZ_S=$(stat -c '%s' "$TMP/w_strip.wasm"); SHA_S=$(sha256sum "$TMP/w_strip.wasm" | cut -d' ' -f1)
  if [ "$SZ_S" = "$PIN_BYTES" ] && [ "$SHA_S" = "$PIN_SHA" ]; then
    ok "LUA off build succeeds with lua_rt.zig replaced by @compileError and stays byte-identical (Lua runtime not linked)"
  else bad "LUA off dead-strip build changed output: $SZ_S B sha=$SHA_S"; fi
else bad "dead-strip proof missing"; fi

# --- anti-vacuous: each sabotaged runner must make the fixture check fail ---
sab_leg() { # label runner fixture
  local label="$1" runner="$2" name="$3"
  if [ ! -x "$runner" ]; then bad "$label: sabotaged runner missing"; return; fi
  if run_out "$runner" "$TMP/carts/$name.libyte" "$TMP/sab_$name.out"; then :; else
    bad "$label: sabotaged runner crashed"; return; fi
  fixture_expect "$name" > "$TMP/sab_$name.expect"
  if cmp -s "$TMP/sab_$name.out" "$TMP/sab_$name.expect"; then
    bad "$label: sabotage did NOT change $name output — gate would be vacuous"
  else
    ok "$label: gate fails on sabotaged $name output [$(tr '\n' ',' < "$TMP/sab_$name.out")]"
  fi
}
if [ -s "$TMP/carts/arith_loop.libyte" ]; then
  sab_leg "SABOTAGE floorMod inverted (+1)" "$TMP/runner_sab_mod" "arith_loop"
else bad "sabotage floorMod leg skipped: arith_loop cart missing"; fi
if [ -s "$TMP/carts/table_array_hash.libyte" ]; then
  sab_leg "SABOTAGE table string-key get returns 0" "$TMP/runner_sab_tbl" "table_array_hash"
else bad "sabotage table leg skipped: table cart missing"; fi
if [ -s "$TMP/carts/closure_capture.libyte" ]; then
  sab_leg "SABOTAGE call arg[1] zeroed (closure upvalue/param)" "$TMP/runner_sab_arg" "closure_capture"
else bad "sabotage call-arg leg skipped: closure cart missing"; fi

echo "lua frontend gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

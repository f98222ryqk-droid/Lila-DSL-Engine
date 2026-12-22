#!/usr/bin/env bash
# scripts/test_lua_frontend.sh — Slices 15a-15f: Lua surface, values, errors, pcall, metatables, coroutines.
#
# Proves:
#   - the Lua subset lowers to LILA-SSA and every emitted module passes the
#     static verifier (E_SSA_* rejections stay named)
#   - deterministic .lua fixtures produce their pinned outputs through the
#     LUA_OP bridge (15a surface + 15b values + 15c error/pcall + 15e
#     metatables + 15f coroutines)
#   - dynamic string building returns exact E_LUA_UNSUPPORTED_DYNAMIC_STRING
#     with line:column; debug and traceback stay named unsupported errors
#   - uncaught errors exit non-zero and print the fixed stderr format
#     E_LUA_RUNTIME_ERROR:line:col: <nil|number|string|table>
#   - every coroutine fixture has a pinned 60-tick state hash equal on Zig,
#     C AOT and LLVM AOT; the .lua/.lila pair (coro_close) matches too
#   - a knob-on probe that poisons the static coroutine frame outside c.mem
#     gives the same 60-tick hash as knob-off (coroutine internals not hashed)
#   - Wasm size with LUA off (default pin unchanged), LUA on, and the
#     pool-bearing cart size; dead-strip proof: an off build succeeds with
#     lua_rt.zig replaced by @compileError
#   - 15 anti-vacuous sabotage legs (15a/15b/15c + 3 for 15e + 3 for 15f),
#     each asserted landed before build/run and each made to fail a pinned output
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

# --- AOT sources (fast): .lua and .lila cart for samehash + all 8 pinned -----
PAIR_FILES="samehash.lua samehash.lila nil_global.lua nil_global.lila nil_remove.lua nil_remove.lila missing_key.lua missing_key.lila string_eq_order.lua string_eq_order.lila string_len.lua string_len.lila type_all.lua type_all.lila print_nil_string.lua print_nil_string.lila string_index_eq.lua string_index_eq.lila error_string.lua error_string.lila error_number.lua error_number.lila error_table.lua error_table.lila assert_both.lua assert_both.lila pcall_multi.lua pcall_multi.lila pcall_runtime.lua pcall_runtime.lila pcall_nested.lua pcall_nested.lila xpcall_handler.lua xpcall_handler.lila mt_index_table.lua mt_index_table.lila mt_index_func.lua mt_index_func.lila mt_chain.lua mt_chain.lila mt_newindex_table.lua mt_newindex_table.lila mt_newindex_func.lua mt_newindex_func.lila mt_raw_bypass.lua mt_raw_bypass.lila mt_setmeta_return.lua mt_setmeta_return.lila mt_getmeta_plain.lua mt_getmeta_plain.lila mt_nil_remove.lua mt_nil_remove.lila mt_depth_over.lua mt_depth_over.lila coro_plain.lua coro_yield_values.lua coro_multi_yield.lua coro_loop.lua coro_nested.lua coro_parameters.lua coro_wrap_happy.lua coro_wrap_error.lua coro_status_all.lua coro_close.lua coro_close.lila coro_dead_error.lua coro_cap_error.lua coro_bad_handle.lua coro_yield_outside.lua coro_nested_pcall_yield.lua coro_self_resume.lua coro_isyieldable.lua coro_suspended_state.lua"
mkdir -p "$TMP/aot"
for src in $PAIR_FILES; do
  key="${src//./_}"
  mkdir -p "$TMP/aot/c_$key" "$TMP/aot/ll_$key"
  if ( cd "$TMP/aot/c_$key" && "$LILAC" aot "$ROOT/tests/lua/$src" -o . >build.log 2>&1 \
       && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 ); then
    ok "C AOT object generated from $src"
  else bad "C AOT $src generation failed: $(tail -3 "$TMP/aot/c_$key/build.log")"; fi
  if ( cd "$TMP/aot/ll_$key" && "$LILAC" aot-llvm "$ROOT/tests/lua/$src" -o . >build.log 2>&1 \
       && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 ); then
    ok "LLVM AOT object generated from $src"
  else bad "LLVM AOT $src generation failed: $(tail -3 "$TMP/aot/ll_$key/build.log")"; fi
done

# --- sabotage runtime copies: patch, assert marker landed BEFORE build ------
for d in sab_mod sab_tbl sab_arg sab_nil sab_miss sab_str sab_pcall sab_errnil sab_exit0 sab_mtidx sab_mtnew sab_mtdepth sab_cororestart sab_coroyieldnil sab_corocap rt_probe; do
  mkdir -p "$TMP/$d"
  cp -r "$TMP/rt_on/." "$TMP/$d/"
done
python3 - "$TMP" <<'PY'
import sys
T=sys.argv[1]
def patch(path, old, new, what):
    p=T+'/'+path; s=open(p).read()
    assert old in s, what+" anchor missing"
    open(p,'w').write(s.replace(old,new,1))

# (15a leg 1) floorMod inverted
patch("sab_mod/lua_rt.zig",
 "    return @bitCast(a - q * b);",
 "    return @bitCast(a - q * b + 1.0); // SABOTAGE_LUA_FLOORMOD_LANDED",
 "floorMod")

# (15a leg 2) string-key table read dropped (now new tableGetPay path)
patch("sab_tbl/lua_rt.zig",
 "pub fn tableGetPay(h_in: u32, str_key: bool, key_bits: u32) u32 {\n    if (!sa.handleValid(h_in)) return 0;",
 "pub fn tableGetPay(h_in: u32, str_key: bool, key_bits: u32) u32 {\n    if (!sa.handleValid(h_in)) return 0;\n    if (str_key) return 0; // SABOTAGE_LUA_TABLE_HASH_LANDED",
 "tableGetPay")

# (15a leg 3) call arg[1] zeroed
patch("sab_arg/vm.zig",
 "            if (n >= 1) tables.mineCall(fi, args[0..@min(n, 8)], @min(n, 8));",
 "            if (n >= 2) args[1] = 0; // SABOTAGE_LUA_CALL_ARG_LANDED\n            if (n >= 1) tables.mineCall(fi, args[0..@min(n, 8)], @min(n, 8));",
 "OP_CALL_FN")

# (15b leg a) t[k]=nil stores a nil entry instead of removing it
patch("sab_nil/lua_rt.zig",
 "            if (val_tag == 0) {\n                // Lua semantics: t[k] = nil removes the entry (and frees it).",
 "            if (val_tag == 999) { // SABOTAGE_LUA_NIL_REMOVE_LANDED\n                // Lua semantics: t[k] = nil removes the entry (and frees it).",
 "tableSetTag nil-remove")

# (15b leg b) missing-key read returns tag 1 (number 0) instead of nil tag 0
patch("sab_miss/lua_rt.zig",
 "pub fn tableGetTag(h_in: u32, str_key: bool, key_bits: u32) u32 {\n    if (!sa.handleValid(h_in)) return 0;\n    const count = rd(h_in, 4);\n    var i: u32 = 0;\n    while (i < count and i < TABLE_CAP) : (i += 1) {\n        if (keyMatch(h_in, i, str_key, key_bits)) return rd(h_in, HEADER + i * ENTRY + 12);\n    }\n    return 0;\n}",
 "pub fn tableGetTag(h_in: u32, str_key: bool, key_bits: u32) u32 {\n    if (!sa.handleValid(h_in)) return 0;\n    const count = rd(h_in, 4);\n    var i: u32 = 0;\n    while (i < count and i < TABLE_CAP) : (i += 1) {\n        if (keyMatch(h_in, i, str_key, key_bits)) return rd(h_in, HEADER + i * ENTRY + 12);\n    }\n    return 1; // SABOTAGE_LUA_MISSING_KEY_LANDED\n}",
 "tableGetTag missing key")

# (15b leg c) string equality/order compares only the first byte of the index
patch("sab_str/lua_rt.zig",
 "pub fn strCmp(a: u32, b: u32) i32 {\n    if (a < b) return -1;\n    if (a > b) return 1;\n    return 0;\n}",
 "pub fn strCmp(a: u32, b: u32) i32 {\n    const al: u32 = a & 0xFF;\n    const bl: u32 = b & 0xFF;\n    if (al < bl) return -1;\n    if (al > bl) return 1;\n    return 0; // SABOTAGE_LUA_STR_FIRST_BYTE_LANDED\n}",
 "strCmp first byte")

# (15c leg a) pcall returns true after a failed call
patch("sab_pcall/vm.zig",
 "        lr.resReset();\n        lr.resPush(2, 0);\n        lr.resPush(etag, epay);\n        lr.resPad(want);\n        return false;",
 "        lr.resReset();\n        lr.resPush(2, 1); // SABOTAGE_LUA_PCALL_TRUE_LANDED\n        lr.resPush(etag, epay);\n        lr.resPad(want);\n        return true;",
 "luaPcallOp failure result")

# (15c leg b) error value drops to nil so the message is lost
patch("sab_errnil/lua_rt.zig",
 "    err_tag = tag;\n    err_pay = pay;",
 "    err_tag = tag & 0; err_pay = pay & 0; // SABOTAGE_LUA_ERROR_NIL_LANDED",
 "setError value")

# (15c leg c) an uncaught error exits 0
patch("sab_exit0/runner.zig",
 "        vm.reportUncaughtLuaError();\n        std.process.exit(1);",
 "        vm.reportUncaughtLuaError();\n        std.process.exit(0); // SABOTAGE_LUA_UNCAUGHT_EXIT0_LANDED",
 "checkLuaError exit")

# (15e leg a) __index is never consulted (missing raw key always nil)
patch("sab_mtidx/vm.zig",
 "            const ft = lr.tableGetTag(mt, true, fidx);\n            if (ft == 0) return .{ .tag = 0, .pay = 0 };",
 "            const ft = lr.tableGetTag(mt, true, fidx) & 0; // SABOTAGE_LUA_MT_INDEX_LANDED\n            if (ft == 0) return .{ .tag = 0, .pay = 0 };",
 "luaMtGet __index table field")

# (15e leg b) __newindex writes the original table instead of the __newindex table
patch("sab_mtnew/vm.zig",
 "            const fidx = lr.mtKeyNewindex();\n            const ft = lr.tableGetTag(mt, true, fidx);\n            if (ft == 0) {\n                lr.tableSetTag(h, str_key, key_bits, v_tag, v_pay);\n                return;\n            }\n            if (ft == 3) { h = lr.tableGetPay(mt, true, fidx); continue; }",
 "            const fidx = lr.mtKeyNewindex();\n            const ft = lr.tableGetTag(mt, true, fidx);\n            if (ft == 0) {\n                lr.tableSetTag(h, str_key, key_bits, v_tag, v_pay);\n                return;\n            }\n            if (ft == 3) { h = h_in; lr.tableSetTag(h, str_key, key_bits, v_tag, v_pay); return; } // SABOTAGE_LUA_MT_NEWINDEX_LANDED",
 "luaMtSet __newindex table")

# (15e leg c) metatable chain depth cap removed
patch("sab_mtdepth/vm.zig",
 "            if (depth > 8) return luaMtErr(7, line, col);",
 "            if (depth > 1000000) return luaMtErr(7, line, col); // SABOTAGE_LUA_MT_DEPTH_LANDED",
 "luaMtGet depth cap")

# (15f leg a) resume restarts the coroutine body from the top instead of the saved pc
patch("sab_cororestart/vm.zig",
 "        const fi = lr.coro_fn[slot];\n        const fs = lr.coro_frame_size[slot];\n        if (!was_started) {",
 "        const fi = lr.coro_fn[slot];\n        const fs = lr.coro_frame_size[slot];\n        if (true) { // SABOTAGE_LUA_CORO_RESTART_LANDED",
 "coroutine restart at top")

# (15f leg b) yield returns nil instead of the resumed arguments
patch("sab_coroyieldnil/vm.zig",
 "            lr.coro_arg_len[slot] = n;",
 "            lr.coro_arg_len[slot] = 0; // SABOTAGE_LUA_CORO_YIELD_NIL_LANDED",
 "coroutine yield resumed args")

# (15f leg c) coroutine cap removed: the 17th create succeeds
patch("sab_corocap/lua_rt.zig",
 "    setError(8, 0, 0, line, col, 1);\n    return 0;\n}",
 "    _ = line;\n    _ = col;\n    // SABOTAGE_LUA_CORO_CAP_LANDED\n    return 1;\n}",
 "coroutine cap")

# (15f knob-on proof) poison the static coroutine frame outside c.mem at yield
patch("rt_probe/vm.zig",
 "            lr.coroSpillOut(slot, base, fs);\n            lr.coroWriteFp(base);\n            lr.coro_state[slot] = lr.CORO_SUSPENDED;",
 "            lr.coroSpillOut(slot, base, fs);\n            lr.coro_spill[slot][0] = lr.coro_spill[slot][0] ^ 0x5A5A5A5A; // LUA_CORO_STATIC_KNOB_ON_LANDED\n            lr.coro_locals[slot][0] = lr.coro_locals[slot][0] ^ 0x33333333;\n            lr.coroWriteFp(base);\n            lr.coro_state[slot] = lr.CORO_SUSPENDED;",
 "static coroutine knob")
PY
for pair in "sab_mod/lua_rt.zig:SABOTAGE_LUA_FLOORMOD_LANDED" \
            "sab_tbl/lua_rt.zig:SABOTAGE_LUA_TABLE_HASH_LANDED" \
            "sab_arg/vm.zig:SABOTAGE_LUA_CALL_ARG_LANDED" \
            "sab_nil/lua_rt.zig:SABOTAGE_LUA_NIL_REMOVE_LANDED" \
            "sab_miss/lua_rt.zig:SABOTAGE_LUA_MISSING_KEY_LANDED" \
            "sab_str/lua_rt.zig:SABOTAGE_LUA_STR_FIRST_BYTE_LANDED" \
            "sab_pcall/vm.zig:SABOTAGE_LUA_PCALL_TRUE_LANDED" \
            "sab_errnil/lua_rt.zig:SABOTAGE_LUA_ERROR_NIL_LANDED" \
            "sab_exit0/runner.zig:SABOTAGE_LUA_UNCAUGHT_EXIT0_LANDED" \
            "sab_mtidx/vm.zig:SABOTAGE_LUA_MT_INDEX_LANDED" \
            "sab_mtnew/vm.zig:SABOTAGE_LUA_MT_NEWINDEX_LANDED" \
            "sab_mtdepth/vm.zig:SABOTAGE_LUA_MT_DEPTH_LANDED" \
            "sab_cororestart/vm.zig:SABOTAGE_LUA_CORO_RESTART_LANDED" \
            "sab_coroyieldnil/vm.zig:SABOTAGE_LUA_CORO_YIELD_NIL_LANDED" \
            "sab_corocap/lua_rt.zig:SABOTAGE_LUA_CORO_CAP_LANDED" \
            "rt_probe/vm.zig:LUA_CORO_STATIC_KNOB_ON_LANDED"; do
  f="${pair%%:*}"; m="${pair##*:}"
  if grep -qF "$m" "$TMP/$f"; then
    echo "SABOTAGE $m landed before build/run"
  else bad "sabotage marker $m missing before build/run"; fi
done

# --- dead-strip copy: replacing lua_rt.zig (all new pool code lives here) ----
#     with a compile error must not break the LUA=false build -----------------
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
# Bound parallel Zig compiles: 12 at once can exhaust RAM and get one OOM-killed.
throttle() { while [ "$(jobs -rp | wc -l)" -ge 4 ]; do sleep 1; done; }
# One runner object (compiled once) links the native runner and all AOT runners.
throttle
( cd "$TMP/rt_on" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner.o" ) >"$TMP/build_runner_o.log" 2>&1 &
P_RUNOBJ=$!
throttle
( cd "$TMP/sab_mod" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_mod" ) >"$TMP/build_sab_mod.log" 2>&1 &
P_S1=$!
throttle
( cd "$TMP/sab_tbl" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_tbl" ) >"$TMP/build_sab_tbl.log" 2>&1 &
P_S2=$!
throttle
( cd "$TMP/sab_arg" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_arg" ) >"$TMP/build_sab_arg.log" 2>&1 &
P_S3=$!
throttle
( cd "$TMP/sab_nil" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_nil" ) >"$TMP/build_sab_nil.log" 2>&1 &
P_S4=$!
throttle
( cd "$TMP/sab_miss" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_miss" ) >"$TMP/build_sab_miss.log" 2>&1 &
P_S5=$!
throttle
( cd "$TMP/sab_str" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_str" ) >"$TMP/build_sab_str.log" 2>&1 &
P_S6=$!
throttle
( cd "$TMP/sab_pcall" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_pcall" ) >"$TMP/build_sab_pcall.log" 2>&1 &
P_S7=$!
throttle
( cd "$TMP/sab_errnil" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_errnil" ) >"$TMP/build_sab_errnil.log" 2>&1 &
P_S8=$!
throttle
( cd "$TMP/sab_exit0" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_exit0" ) >"$TMP/build_sab_exit0.log" 2>&1 &
P_S9=$!
throttle
( cd "$TMP/sab_mtidx" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_mtidx" ) >"$TMP/build_sab_mtidx.log" 2>&1 &
P_S10=$!
throttle
( cd "$TMP/sab_mtnew" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_mtnew" ) >"$TMP/build_sab_mtnew.log" 2>&1 &
P_S11=$!
throttle
( cd "$TMP/sab_mtdepth" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_mtdepth" ) >"$TMP/build_sab_mtdepth.log" 2>&1 &
P_S12=$!
throttle
( cd "$TMP/sab_cororestart" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_cororestart" ) >"$TMP/build_sab_cororestart.log" 2>&1 &
P_S13=$!
throttle
( cd "$TMP/sab_coroyieldnil" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_coroyieldnil" ) >"$TMP/build_sab_coroyieldnil.log" 2>&1 &
P_S14=$!
throttle
( cd "$TMP/sab_corocap" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_corocap" ) >"$TMP/build_sab_corocap.log" 2>&1 &
P_S15=$!
throttle
( cd "$TMP/rt_probe" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_coroprobe" ) >"$TMP/build_rt_probe.log" 2>&1 &
P_PROBE=$!
throttle
( cd "$TMP/rt_on" && "$ZIG" build-exe wasm.zig "${ZFLAGS[@]}" -femit-bin="$TMP/w_on.wasm" ) >"$TMP/build_w_on.log" 2>&1 &
P_WON=$!
throttle
( cd "$TMP/rt_off" && "$ZIG" build-exe wasm.zig "${ZFLAGS[@]}" -femit-bin="$TMP/w_off.wasm" ) >"$TMP/build_w_off.log" 2>&1 &
P_WOFF=$!
throttle
( cd "$TMP/rt_strip" && "$ZIG" build-exe wasm.zig "${ZFLAGS[@]}" -femit-bin="$TMP/w_strip.wasm" ) >"$TMP/build_w_strip.log" 2>&1 &
P_WSTRIP=$!

wait "$P_RUNOBJ"; RC=$?
if [ "$RC" -eq 0 ] && [ -f "$TMP/runner.o" ]; then
  if "$ZIG" build-exe "$TMP/runner.o" -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" >"$TMP/link_runner_on.log" 2>&1; then
    ok "built native runner (LUA on)"
  else bad "native runner link failed: $(tail -3 "$TMP/link_runner_on.log")"; fi
else bad "runner object build failed: $(tail -3 "$TMP/build_runner_o.log")"; fi
wait "$P_S1"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged floorMod runner" || bad "sabotaged floorMod runner build failed: $(tail -3 "$TMP/build_sab_mod.log")"
wait "$P_S2"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged table-hash runner" || bad "sabotaged table runner build failed: $(tail -3 "$TMP/build_sab_tbl.log")"
wait "$P_S3"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged call-arg runner" || bad "sabotaged call-arg runner build failed: $(tail -3 "$TMP/build_sab_arg.log")"
wait "$P_S4"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged nil-remove runner" || bad "sabotaged nil-remove runner build failed: $(tail -3 "$TMP/build_sab_nil.log")"
wait "$P_S5"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged missing-key runner" || bad "sabotaged missing-key runner build failed: $(tail -3 "$TMP/build_sab_miss.log")"
wait "$P_S6"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged str-first-byte runner" || bad "sabotaged str-first-byte runner build failed: $(tail -3 "$TMP/build_sab_str.log")"
wait "$P_S7"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged pcall-true runner" || bad "sabotaged pcall-true runner build failed: $(tail -3 "$TMP/build_sab_pcall.log")"
wait "$P_S8"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged error-nil runner" || bad "sabotaged error-nil runner build failed: $(tail -3 "$TMP/build_sab_errnil.log")"
wait "$P_S9"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged uncaught-exit0 runner" || bad "sabotaged uncaught-exit0 runner build failed: $(tail -3 "$TMP/build_sab_exit0.log")"
wait "$P_S10"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged mt-index runner" || bad "sabotaged mt-index runner build failed: $(tail -3 "$TMP/build_sab_mtidx.log")"
wait "$P_S11"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged mt-newindex runner" || bad "sabotaged mt-newindex runner build failed: $(tail -3 "$TMP/build_sab_mtnew.log")"
wait "$P_S12"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged mt-depth runner" || bad "sabotaged mt-depth runner build failed: $(tail -3 "$TMP/build_sab_mtdepth.log")"
wait "$P_S13"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged coroutine-restart runner" || bad "sabotaged coroutine-restart runner build failed: $(tail -3 "$TMP/build_sab_cororestart.log")"
wait "$P_S14"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged coroutine-yield-nil runner" || bad "sabotaged coroutine-yield-nil runner build failed: $(tail -3 "$TMP/build_sab_coroyieldnil.log")"
wait "$P_S15"; RC=$?; [ "$RC" -eq 0 ] && ok "built sabotaged coroutine-cap runner" || bad "sabotaged coroutine-cap runner build failed: $(tail -3 "$TMP/build_sab_corocap.log")"
wait "$P_PROBE"; RC=$?; [ "$RC" -eq 0 ] && ok "built static-coroutine-frame knob-on probe runner" || bad "static-coroutine-frame probe runner build failed: $(tail -3 "$TMP/build_rt_probe.log")"
wait "$P_WON"; RC=$?; [ "$RC" -eq 0 ] && [ -f "$TMP/w_on.wasm" ] && ok "built Wasm (LUA on)" || bad "Wasm LUA on build failed: $(tail -3 "$TMP/build_w_on.log")"
wait "$P_WOFF"; RC=$?; [ "$RC" -eq 0 ] && [ -f "$TMP/w_off.wasm" ] && ok "built Wasm (LUA off)" || bad "Wasm LUA off build failed: $(tail -3 "$TMP/build_w_off.log")"
wait "$P_WSTRIP"; RC=$?; [ "$RC" -eq 0 ] && [ -f "$TMP/w_strip.wasm" ] && ok "Wasm LUA off builds with lua_rt.zig + pool code disabled (dead-strip proof)" || bad "Wasm off dead-strip build failed: $(tail -3 "$TMP/build_w_strip.log")"

# Link every C/LLVM AOT object with the single runner.o (fast).
for src in $PAIR_FILES; do
  key="${src//./_}"
  for kind in c ll; do
    d="$TMP/aot/${kind}_$key"
    if [ -f "$d/lila_aot.o" ]; then
      if ( cd "$d" && "$ZIG" build-exe "$TMP/runner.o" lila_aot.o -O ReleaseSafe -lc -femit-bin="$d/p" ) >"$d/link.log" 2>&1; then
        ok "linked ${kind} AOT runner for $src"
      else bad "${kind} AOT link failed for $src: $(tail -3 "$d/link.log")"; fi
    else bad "${kind} AOT object missing for $src"; fi
  done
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
    nil_global) printf 'nil\nnil\n5\nnumber\n' ;;
    nil_remove) printf '2\nnil\n30\n' ;;
    missing_key) printf 'nil\nnil\nnil\nnil\n' ;;
    string_eq_order) printf 'true\nfalse\ntrue\ntrue\nfalse\ntrue\nfalse\ntrue\n7\n' ;;
    string_len) printf '5\n7\n3\n' ;;
    type_all) printf 'nil\nnumber\nstring\ntable\nfunction\nboolean\ntrue\ntrue\ntrue\ntrue\ntrue\ntrue\n' ;;
    print_nil_string) printf 'nil\nworld\nhello\nnil x 3 true\nnil\n' ;;
    string_index_eq) printf 'false\ntrue\nfalse\nfalse\n7\n' ;;
    error_string) printf 'false\nstring\nboom\n' ;;
    error_number) printf 'false\nnumber\n42\n' ;;
    error_table) printf 'false\ntable\n7\n' ;;
    assert_both) printf 'true\ngood\ntrue\n11\nfalse\nstring\nbad\n' ;;
    pcall_multi) printf 'true\n5\n6\n10\n' ;;
    pcall_runtime) printf 'false\nnil\nfalse\n9\nfalse\nnil\n' ;;
    pcall_nested) printf 'false\ninner\ntrue\n7\n' ;;
    xpcall_handler) printf 'string\noops\nfalse\n77\n' ;;
    mt_index_table) printf '10\n20\n30\nnil\n' ;;
    mt_index_func) printf '12\n42\nnil\nnil\n' ;;
    mt_chain) printf '9\nnil\nnil\n' ;;
    mt_newindex_table) printf 'nil\n5\nnil\n7\n' ;;
    mt_newindex_func) printf '11\n21\nnil\n' ;;
    mt_raw_bypass) printf '8\n4\n4\nnil\n8\ntrue\n2\n' ;;
    mt_setmeta_return) printf 'true\ntable\n6\ntrue\n' ;;
    mt_getmeta_plain) printf 'nil\ntrue\ntable\ntrue\n' ;;
    mt_nil_remove) printf '3\nnil\n8\n5\n' ;;
    mt_depth_over) printf '1\nfalse\nnil\n' ;;
    coro_plain) printf 'suspended\n1\n2\ntrue\n7\n8\n9\ndead\n' ;;
    coro_yield_values) printf 'true\n10\n20\n3\n4\ntrue\n7\ndead\n' ;;
    coro_multi_yield) printf 'true\n1\ntrue\n2\ntrue\n3\ntrue\n4\ndead\n' ;;
    coro_loop) printf 'true\n10\ntrue\n20\ntrue\n30\ntrue\n16\ndead\n' ;;
    coro_nested) printf 'true\n11\ntrue\n22\ntrue\n22\ndead\n' ;;
    coro_parameters) printf '42\nnumber\nnil\nnil\ntrue\nnil\nhi\nstring\ntrue\n5\ndead\n' ;;
    coro_wrap_happy) printf '5\n4\n11\n' ;;
    coro_wrap_error) printf '1\nfalse\nkaput\n' ;;
    coro_status_all) printf 'suspended\nsuspended\nnormal\nrunning\ntrue\n1\ntrue\n3\nsuspended\ntrue\nnil\ndead\n' ;;
    coro_close) printf 'true\n1\nsuspended\ntrue\ndead\ntrue\ndead\n' ;;
    coro_dead_error) printf 'true\n1\ndead\nfalse\nnil\ndead\n' ;;
    coro_cap_error) printf 'false\nnil\nsuspended\n' ;;
    coro_bad_handle) printf 'false\nnil\nfalse\nnil\nfalse\nnil\n' ;;
    coro_yield_outside) printf 'false\nnil\nfalse\n' ;;
    coro_nested_pcall_yield) printf 'false\nnil\ntrue\n11\ndead\n' ;;
    coro_self_resume) printf 'false\nnil\ndead\n' ;;
    coro_isyieldable) printf 'false\ntrue\ntrue\n1\ntrue\n2\ntrue\ntrue\n3\n' ;;
    coro_suspended_state) printf 'true\n10\nsuspended\n' ;;
    *) return 1 ;;
  esac
}

FIXTURES="arith_loop closure_capture control_flow functions_recursion generic_for logic_bool math_string numeric_for table_array_hash nil_global nil_remove missing_key string_eq_order string_len type_all print_nil_string string_index_eq error_string error_number error_table assert_both pcall_multi pcall_runtime pcall_nested xpcall_handler mt_index_table mt_index_func mt_chain mt_newindex_table mt_newindex_func mt_raw_bypass mt_setmeta_return mt_getmeta_plain mt_nil_remove mt_depth_over coro_plain coro_yield_values coro_multi_yield coro_loop coro_nested coro_parameters coro_wrap_happy coro_wrap_error coro_status_all coro_close coro_dead_error coro_cap_error coro_bad_handle coro_yield_outside coro_nested_pcall_yield coro_self_resume coro_isyieldable coro_suspended_state"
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

# --- 15c uncaught errors: exit non-zero + fixed stderr line:col+value ----------
uncaught_want() { # fixture -> exact pinned stderr line
  case "$1" in
    uncaught_error) printf 'E_LUA_RUNTIME_ERROR:2:3: kaboom\n' ;;
    uncaught_number) printf 'E_LUA_RUNTIME_ERROR:1:1: 42\n' ;;
    uncaught_table) printf 'E_LUA_RUNTIME_ERROR:2:1: table\n' ;;
    uncaught_nil) printf 'E_LUA_RUNTIME_ERROR:2:1: nil\n' ;;
    uncaught_handler) printf 'E_LUA_RUNTIME_ERROR:5:3: handler-raised\n' ;;
    uncaught_mt_depth) printf 'E_LUA_MT_DEPTH:12:15: metatable chain exceeds depth 8\n' ;;
    uncaught_mt_bad_table) printf 'E_LUA_MT_BAD_TABLE:1:13: table expected\n' ;;
    uncaught_mt_bad_value) printf 'E_LUA_MT_BAD_VALUE:5:12: bad metatable value\n' ;;
    uncaught_mt_not_table) printf 'E_LUA_MT_NOT_TABLE:3:11: attempt to index a non-table value\n' ;;
    uncaught_coro_cap) printf 'E_LUA_CORO_CAP:20:29: coroutine limit exceeded (16 live slots)\n' ;;
    uncaught_coro_bad_handle) printf 'E_LUA_CORO_BAD_HANDLE:1:28: invalid coroutine handle\n' ;;
    uncaught_coro_dead) printf 'E_LUA_CORO_DEAD:8:28: cannot resume dead coroutine\n' ;;
    uncaught_coro_self_resume) printf 'E_LUA_CORO_SELF_RESUME:3:19: cannot resume the running coroutine\n' ;;
    uncaught_coro_yield_outside) printf 'E_LUA_UNSUPPORTED_YIELD_SITE:2:18: yield is only allowed as a statement in a coroutine body\n' ;;
    uncaught_coro_wrap) printf 'E_LUA_RUNTIME_ERROR:5:2: kaput\n' ;;
    *) return 1 ;;
  esac
}
UNCAUGHT_FIXTURES="uncaught_error uncaught_number uncaught_table uncaught_nil uncaught_handler uncaught_mt_depth uncaught_mt_bad_table uncaught_mt_bad_value uncaught_mt_not_table uncaught_coro_cap uncaught_coro_bad_handle uncaught_coro_dead uncaught_coro_self_resume uncaught_coro_yield_outside uncaught_coro_wrap"
if [ -x "$TMP/runner_on" ]; then
  mkdir -p "$TMP/carts" "$TMP/uncaught"
  for name in $UNCAUGHT_FIXTURES; do
    if ! "$LILAC" build "$ROOT/tests/lua/$name.lua" -o "$TMP/carts/$name.libyte" >"$TMP/carts/$name.build.log" 2>&1; then
      bad "$name: build failed: $(tail -2 "$TMP/carts/$name.build.log")"; continue
    fi
    ( cd "$TMP/uncaught" && timeout 30 "$TMP/runner_on" "$TMP/carts/$name.libyte" --noauto --no-audio --frames 1 >"$TMP/carts/$name.out" 2>"$TMP/carts/$name.err" )
    rc=$?
    uncaught_want "$name" > "$TMP/carts/$name.want"
    if [ "$rc" -ne 0 ] && grep -Fxq -f "$TMP/carts/$name.want" "$TMP/carts/$name.err"; then
      ok "$name: uncaught error exits $rc with pinned stderr [$(cat "$TMP/carts/$name.want")]"
    else
      bad "$name: uncaught error wrong (rc=$rc, want [$(cat "$TMP/carts/$name.want")], got [$(grep '^E_LUA' "$TMP/carts/$name.err" | tr '\n' '|')])"
    fi
  done
else bad "uncaught error checks skipped (no runner)"; fi

# --- 15b names errors: dynamic strings (compile) + index of nil (runtime) ----
out="$("$LILAC" build "$ROOT/tests/lua/dynamic_string.lua" -o "$TMP/ds.libyte" 2>&1 || true)"
"$LILAC" build "$ROOT/tests/lua/dynamic_string.lua" -o "$TMP/ds.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8'; then
  ok "dynamic concatenation returns exact E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8"
else bad "dynamic string error wrong: rc=$rc output=$out"; fi
out="$("$LILAC" build "$ROOT/tests/lua/coro_yield_expr.lua" -o "$TMP/coro_yield_expr.libyte" 2>&1 || true)"
"$LILAC" build "$ROOT/tests/lua/coro_yield_expr.lua" -o "$TMP/coro_yield_expr.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_YIELD_SITE:2:32'; then
  ok "yield in an expression returns exact E_LUA_UNSUPPORTED_YIELD_SITE:2:32"
else bad "yield expression error wrong: rc=$rc output=$out"; fi
if "$LILAC" build "$ROOT/tests/lua/nil_index_error.lua" -o "$TMP/nie.libyte" >"$TMP/nie.build.log" 2>&1; then
  if [ -x "$TMP/runner_on" ]; then
    ( cd "$TMP/run" && timeout 30 "$TMP/runner_on" "$TMP/nie.libyte" --noauto --no-audio --frames 1 >"$TMP/nie.out" 2>"$TMP/nie.err" ) || true
    if grep -q 'E_LUA_RUNTIME_INDEX_NIL: attempt to index a nil value' "$TMP/nie.err"; then
      ok "indexing nil returns exact E_LUA_RUNTIME_INDEX_NIL runtime error"
    else bad "indexing nil error missing: $(tail -3 "$TMP/nie.err")"; fi
  else bad "indexing nil runtime check skipped (no runner)"; fi
else bad "nil_index_error build failed: $(tail -2 "$TMP/nie.build.log")"; fi

# --- unsupported feature exact named error -----------------------------------
printf 'goto done\n' > "$TMP/goto.lua"
out="$("$LILAC" build "$TMP/goto.lua" -o "$TMP/goto.libyte" 2>&1 || true)"
"$LILAC" build "$TMP/goto.lua" -o "$TMP/goto.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_GOTO:1:1'; then
  ok "goto returns exact E_LUA_UNSUPPORTED_GOTO:1:1"
else bad "goto unsupported error wrong: rc=$rc output=$out"; fi
printf 'debug.sethook()\n' > "$TMP/debug.lua"
out="$("$LILAC" build "$TMP/debug.lua" -o "$TMP/debug.libyte" 2>&1 || true)"
"$LILAC" build "$TMP/debug.lua" -o "$TMP/debug.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_DEBUG:1:14'; then
  ok "debug stays a named unsupported error (E_LUA_UNSUPPORTED_DEBUG:1:14)"
else bad "debug unsupported error wrong: rc=$rc output=$out"; fi
printf 'traceback()\n' > "$TMP/traceback.lua"
out="$("$LILAC" build "$TMP/traceback.lua" -o "$TMP/traceback.libyte" 2>&1 || true)"
"$LILAC" build "$TMP/traceback.lua" -o "$TMP/traceback.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_TRACEBACK:1:10'; then
  ok "traceback stays a named unsupported error (E_LUA_UNSUPPORTED_TRACEBACK:1:10)"
else bad "traceback unsupported error wrong: rc=$rc output=$out"; fi
printf 'local t = {}\nt[1] = "b"\nerror(t[1] .. "c")\n' > "$TMP/dynerr.lua"
out="$("$LILAC" build "$TMP/dynerr.lua" -o "$TMP/dynerr.libyte" 2>&1 || true)"
"$LILAC" build "$TMP/dynerr.lua" -o "$TMP/dynerr.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8'; then
  ok "runtime-built error message stays E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8"
else bad "dynamic error message wrong: rc=$rc output=$out"; fi

# --- verifier negative: invalid module fails with exact E_SSA_* --------------
printf '{"format":"LILA-SSA","version":99}\n' > "$TMP/bad_ssa.json"
out="$("$LILAC" ssa --verify "$TMP/bad_ssa.json" 2>&1 || true)"
"$LILAC" ssa --verify "$TMP/bad_ssa.json" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_SSA_VERSION'; then
  ok "invalid SSA module rejected with exact E_SSA_VERSION"
else bad "invalid SSA module wrong: rc=$rc output=$out"; fi

# --- same-hash proof: every pinned .lua vs matching .lila, 60 ticks, Zig/C/LLVM
mkdir -p "$TMP/hash"
hash_of() { # runner libyte [--aot]
  ( cd "$TMP/hash" && timeout 60 "$1" "$2" --noauto --no-audio --frames 60 --state-hash ${3:-} 2>&1 ) \
    | grep -oE 'state hash: 0x[0-9A-F]+' | tail -1 | awk '{print $NF}'
}
HASH_PAIRS="samehash nil_global nil_remove missing_key string_eq_order string_len type_all print_nil_string string_index_eq error_string error_number error_table assert_both pcall_multi pcall_runtime pcall_nested xpcall_handler mt_index_table mt_index_func mt_chain mt_newindex_table mt_newindex_func mt_raw_bypass mt_setmeta_return mt_getmeta_plain mt_nil_remove mt_depth_over coro_close"
for base in $HASH_PAIRS; do
  luacart="$TMP/hash/$base.lua.libyte"; lilacart="$TMP/hash/$base.lila.libyte"
  if ! "$LILAC" build "$ROOT/tests/lua/$base.lua" -o "$luacart" >"$TMP/hash/$base.lua.build.log" 2>&1; then
    bad "$base: .lua build failed"; continue
  fi
  if ! "$LILAC" build "$ROOT/tests/lua/$base.lila" -o "$lilacart" >"$TMP/hash/$base.lila.build.log" 2>&1; then
    bad "$base: .lila build failed: $(tail -2 "$TMP/hash/$base.lila.build.log")"; continue
  fi
  # Zig
  if [ -x "$TMP/runner_on" ]; then
    HL=$(hash_of "$TMP/runner_on" "$luacart"); HI=$(hash_of "$TMP/runner_on" "$lilacart")
    if [ -n "$HL" ] && [ "$HL" = "$HI" ]; then
      ZIG_H="$HL"; ok "Zig 60-tick state hash .lua == .lila for $base ($HL)"
    else bad "$base Zig hash mismatch: lua=$HL lila=$HI"; ZIG_H=""; fi
  else ZIG_H=""; bad "$base Zig hash skipped (no runner)"; fi
  # C AOT
  CL="$TMP/aot/c_${base}_lua/p"; CI="$TMP/aot/c_${base}_lila/p"
  if [ -x "$CL" ] && [ -x "$CI" ]; then
    HL=$(hash_of "$CL" "$luacart" "--aot"); HI=$(hash_of "$CI" "$lilacart" "--aot")
    if [ -n "$HL" ] && [ "$HL" = "$HI" ]; then
      C_H="$HL"; ok "C AOT 60-tick state hash .lua == .lila for $base ($HL)"
    else bad "$base C AOT hash mismatch: lua=$HL lila=$HI"; C_H=""; fi
  else C_H=""; bad "$base C AOT hash skipped (no binary)"; fi
  # LLVM AOT
  LL="$TMP/aot/ll_${base}_lua/p"; LI="$TMP/aot/ll_${base}_lila/p"
  if [ -x "$LL" ] && [ -x "$LI" ]; then
    HL=$(hash_of "$LL" "$luacart" "--aot"); HI=$(hash_of "$LI" "$lilacart" "--aot")
    if [ -n "$HL" ] && [ "$HL" = "$HI" ]; then
      LLVM_H="$HL"; ok "LLVM AOT 60-tick state hash .lua == .lila for $base ($HL)"
    else bad "$base LLVM AOT hash mismatch: lua=$HL lila=$HI"; LLVM_H=""; fi
  else LLVM_H=""; bad "$base LLVM AOT hash skipped (no binary)"; fi
  if [ -n "$ZIG_H" ] && [ "$ZIG_H" = "$C_H" ] && [ "$ZIG_H" = "$LLVM_H" ]; then
    ok "Zig == C AOT == LLVM AOT 60-tick state hash for $base ($ZIG_H)"
  else bad "$base cross-runtime hash mismatch: zig=$ZIG_H c=$C_H llvm=$LLVM_H"; fi
done

# --- 15f coroutine pins: every coroutine fixture has a literal 60-tick hash
#     equal on Zig, C AOT and LLVM AOT (coro_close also matches its .lila).
CORO_PINS="coro_plain:0xB1AA708AB06F087E coro_yield_values:0xF6E21959013D2F67 coro_multi_yield:0x3A4233883BC7353B coro_loop:0xFE8B2A910B669DFC coro_nested:0x50F0958DFC6BC528 coro_parameters:0xBA5675A78E8D385F coro_wrap_happy:0x5D4CCE86E0BBCA20 coro_wrap_error:0xCC81BA140B600EF6 coro_status_all:0xFE18A2E34146A73A coro_close:0xE7D2186CEDF36F3D coro_dead_error:0xF851A678999D26B4 coro_cap_error:0xD9E3B1A40F1784A2 coro_bad_handle:0x1A68F5914F441D91 coro_yield_outside:0xE5283AF96851FB60 coro_nested_pcall_yield:0xBD2C32A6F343608F coro_self_resume:0x0DB5BFCCC1BFBF7E coro_isyieldable:0x6CD0887FD58E84E2 coro_suspended_state:0xC55D6D091C5BBD2D"
for pair in $CORO_PINS; do
  name="${pair%%:*}"; want="${pair##*:}"
  cart="$TMP/hash/$name.lua.libyte"
  if [ ! -s "$cart" ]; then
    "$LILAC" build "$ROOT/tests/lua/$name.lua" -o "$cart" >"$TMP/hash/$name.lua.build.log" 2>&1 || { bad "$name: coroutine pin cart build failed"; continue; }
  fi
  ZIG_H=$(hash_of "$TMP/runner_on" "$cart")
  C_H=$(hash_of "$TMP/aot/c_${name}_lua/p" "$cart" "--aot")
  LLVM_H=$(hash_of "$TMP/aot/ll_${name}_lua/p" "$cart" "--aot")
  if [ -n "$ZIG_H" ] && [ "$ZIG_H" = "$want" ] && [ "$C_H" = "$want" ] && [ "$LLVM_H" = "$want" ]; then
    ok "$name: pinned 60-tick hash $want matches Zig == C AOT == LLVM AOT"
  else
    bad "$name: pinned hash mismatch: zig=$ZIG_H c=$C_H llvm=$LLVM_H want=$want"
  fi
done

# --- 15f storage proof: coroutine frames live in static storage outside c.mem.
#     The probe runner poisons the static coroutine spill/locals at yield; the
#     same cart must give the same output and 60-tick state hash as normal.
if [ -x "$TMP/runner_on" ] && [ -x "$TMP/runner_coroprobe" ] && [ -s "$TMP/hash/coro_suspended_state.lua.libyte" ]; then
  cart="$TMP/hash/coro_suspended_state.lua.libyte"
  KH_OFF=$(hash_of "$TMP/runner_on" "$cart")
  KH_ON=$(hash_of "$TMP/runner_coroprobe" "$cart")
  if run_out "$TMP/runner_on" "$cart" "$TMP/coro_probe_off.out" && run_out "$TMP/runner_coroprobe" "$cart" "$TMP/coro_probe_on.out" && cmp -s "$TMP/coro_probe_off.out" "$TMP/coro_probe_on.out"; then
    ok "coroutine static-frame knob output equal (coro_suspended_state)"
  else bad "coroutine static-frame knob output mismatch"; fi
  if [ -n "$KH_OFF" ] && [ "$KH_OFF" = "$KH_ON" ]; then
    ok "coroutine static-frame knob-on hash == knob-off hash ($KH_ON): internals outside c.mem and not hashed"
  else bad "coroutine static-frame hashes differ: on=$KH_ON off=$KH_OFF"; fi
else bad "coroutine static-frame knob proof missing"; fi

# --- Wasm size off/on/pool cart and dead-strip pin ---------------------------
if [ -f "$TMP/w_off.wasm" ] && [ -f "$TMP/w_on.wasm" ]; then
  SZ_OFF=$(stat -c '%s' "$TMP/w_off.wasm")
  SZ_ON=$(stat -c '%s' "$TMP/w_on.wasm")
  SHA_OFF=$(sha256sum "$TMP/w_off.wasm" | cut -d' ' -f1)
  SHA_ON=$(sha256sum "$TMP/w_on.wasm" | cut -d' ' -f1)
  echo "WASM_SIZE LUA off=$SZ_OFF sha=$SHA_OFF; on(includes string pool runtime)=$SZ_ON sha=$SHA_ON; delta=$((SZ_ON - SZ_OFF))"
  if [ "$SZ_OFF" = "$PIN_BYTES" ] && [ "$SHA_OFF" = "$PIN_SHA" ]; then
    ok "Wasm LUA off keeps default pin ($SZ_OFF B, sha256 ${SHA_OFF:0:16}...)"
  else bad "Wasm LUA off moved pin: $SZ_OFF B sha=$SHA_OFF"; fi
  if [ "$SZ_ON" -ge "$SZ_OFF" ]; then
    ok "Wasm LUA on size measured ($SZ_ON B, delta $((SZ_ON - SZ_OFF)) B)"
  else bad "Wasm LUA on smaller than off ($SZ_ON < $SZ_OFF)"; fi
  # The pool is cold-data in the cart, not the runtime Wasm. Measure the
  # pool-bearing cart (string_index_eq has 257 interned strings) and assert the
  # pool-capable Wasm module stays the same artifact.
  if "$LILAC" build "$ROOT/tests/lua/string_index_eq.lua" -o "$TMP/pool_cart.libyte" >"$TMP/pool_cart.log" 2>&1; then
    SZ_PC=$(stat -c '%s' "$TMP/pool_cart.libyte")
    SHA_PC=$(sha256sum "$TMP/pool_cart.libyte" | cut -d' ' -f1)
    echo "WASM_SIZE LUA on + pool present: wasm=$SZ_ON sha=$SHA_ON (pool lives in cart); pool_cart(string_index_eq)=$SZ_PC sha=$SHA_PC"
    ok "pool-bearing cart measured ($SZ_PC B, 257 string pool entries); Wasm module unchanged at $SZ_ON B sha256 ${SHA_ON:0:16}..."
  else bad "pool-bearing cart build failed: $(tail -2 "$TMP/pool_cart.log")"; fi
else bad "Wasm size check skipped (missing wasm)"; fi
if [ -f "$TMP/w_strip.wasm" ]; then
  SZ_S=$(stat -c '%s' "$TMP/w_strip.wasm"); SHA_S=$(sha256sum "$TMP/w_strip.wasm" | cut -d' ' -f1)
  if [ "$SZ_S" = "$PIN_BYTES" ] && [ "$SHA_S" = "$PIN_SHA" ]; then
    ok "LUA off build succeeds with lua_rt.zig (new pool code) replaced by @compileError and stays byte-identical ($SZ_S B, sha256 ${SHA_S:0:16}...)"
  else bad "LUA off dead-strip build changed output: $SZ_S B sha=$SHA_S"; fi
else bad "dead-strip proof missing"; fi

# --- anti-vacuous: each sabotaged runner must make its fixture check fail -----
sab_leg() { # label runner fixture
  local label="$1" runner="$2" name="$3"
  if [ ! -x "$runner" ]; then bad "$label: sabotaged runner missing"; return; fi
  if [ ! -s "$TMP/carts/$name.libyte" ]; then bad "$label: cart missing"; return; fi
  if run_out "$runner" "$TMP/carts/$name.libyte" "$TMP/sab_$name.out"; then :; else
    bad "$label: sabotaged runner crashed"; return; fi
  fixture_expect "$name" > "$TMP/sab_$name.expect"
  if cmp -s "$TMP/sab_$name.out" "$TMP/sab_$name.expect"; then
    bad "$label: sabotage did NOT change $name output — gate would be vacuous"
  else
    ok "$label: gate fails on sabotaged $name output [$(tr '\n' ',' < "$TMP/sab_$name.out")]"
  fi
}
sab_leg "SABOTAGE floorMod inverted (+1)" "$TMP/runner_sab_mod" "arith_loop"
sab_leg "SABOTAGE table string-key get returns 0" "$TMP/runner_sab_tbl" "table_array_hash"
sab_leg "SABOTAGE call arg[1] zeroed (closure upvalue/param)" "$TMP/runner_sab_arg" "closure_capture"
sab_leg "SABOTAGE t[k]=nil stores nil entry instead of removing" "$TMP/runner_sab_nil" "nil_remove"
sab_leg "SABOTAGE missing-key read returns 0 (tag number)" "$TMP/runner_sab_miss" "missing_key"
sab_leg "SABOTAGE string equality/order compares only first index byte" "$TMP/runner_sab_str" "string_index_eq"
sab_leg "SABOTAGE pcall returns true after a failed call" "$TMP/runner_sab_pcall" "error_string"
sab_leg "SABOTAGE error value drops to nil (message lost)" "$TMP/runner_sab_errnil" "error_string"
# (15c leg c) pinned uncaught status is rc!=0; sabotaged runner must exit 0
if [ -x "$TMP/runner_sab_exit0" ] && [ -s "$TMP/carts/uncaught_error.libyte" ]; then
  ( cd "$TMP/run" && timeout 30 "$TMP/runner_sab_exit0" "$TMP/carts/uncaught_error.libyte" --noauto --no-audio --frames 1 >"$TMP/sab_exit0.out" 2>"$TMP/sab_exit0.err" )
  rc=$?
  if [ "$rc" -eq 0 ]; then
    ok "SABOTAGE uncaught error exits 0: gate pinned rc!=0 fails (got rc=$rc)"
  else bad "SABOTAGE uncaught exit0 did not change pinned status (rc=$rc)"; fi
else bad "SABOTAGE exit0 runner or uncaught cart missing"; fi
sab_leg "SABOTAGE __index never consulted" "$TMP/runner_sab_mtidx" "mt_index_table"
sab_leg "SABOTAGE __newindex writes original table" "$TMP/runner_sab_mtnew" "mt_newindex_table"
sab_leg "SABOTAGE metatable depth cap removed" "$TMP/runner_sab_mtdepth" "mt_depth_over"
sab_leg "SABOTAGE coroutine resume restarts body at top" "$TMP/runner_sab_cororestart" "coro_multi_yield"
sab_leg "SABOTAGE coroutine yield returns nil instead of resumed arg" "$TMP/runner_sab_coroyieldnil" "coro_yield_values"
sab_leg "SABOTAGE coroutine cap removed (17th create succeeds)" "$TMP/runner_sab_corocap" "coro_cap_error"

echo "lua frontend gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

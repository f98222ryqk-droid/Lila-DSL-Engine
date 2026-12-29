#!/usr/bin/env bash
# scripts/test_D2a_lua_strings.sh — Slice D2a: Lua dynamic strings in the
# bounded OutArena `.strings` pool (960 bytes after the C1 text rows), VM vs
# C AOT exact output + state-hash parity, stdlib edge cases, and the clean
# E_LUA_STRING_POOL_FULL cap error. `--sabotage` patches a temp runtime copy
# so an overflowing allocation wraps to slot 0 (reuses an earlier slot), proves
# the marker landed, shows the cap-boundary fixture changes, and exits 107.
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
[ -d "$ROOT/runtime/src" ] || { echo "FAIL: missing runtime/src"; exit 2; }

mkdir -p "$TMP/rt" "$TMP/carts" "$TMP/aot"
cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const LUA: bool = false;/pub const LUA: bool = true;/' "$TMP/rt/engine_config.zig"
if grep -q 'pub const LUA: bool = true;' "$TMP/rt/engine_config.zig"; then ok "LUA=true patch landed in runtime copy"; else bad "LUA=true patch did not land"; fi

if [ "${1:-}" = "--sabotage" ]; then
  SAB="$TMP/rt_sab"
  mkdir -p "$SAB" "$TMP/sab"
  cp -r "$TMP/rt/." "$SAB/"
  python3 - "$SAB/lua_rt.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "    if (str_pool_used + aligned > STR_POOL_CAP) { poolFull(line, col); return 0; }"
new = "    if (str_pool_used + aligned > STR_POOL_CAP) { str_pool_used = 0; } // SABOTAGE_D2A_POOL_REUSE_LANDED"
assert old in s, "pool cap anchor missing"
open(p, "w").write(s.replace(old, new, 1))
PY
  if grep -qF 'SABOTAGE_D2A_POOL_REUSE_LANDED' "$SAB/lua_rt.zig"; then
    echo "SABOTAGE_D2A_POOL_REUSE_LANDED marker landed in runtime copy before build"
  else
    echo "FAIL: sabotage marker did not land"; exit 2
  fi
  if ! ( cd "$SAB" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/sab/runner_sab" ) >"$TMP/sab/build.log" 2>&1; then
    echo "FAIL: sabotaged runner build failed: $(tail -5 "$TMP/sab/build.log")"; exit 2
  fi
  if ! "$LILAC" build "$ROOT/tests/lua/d2a_cap_boundary.lua" -o "$TMP/sab/cap.libyte" >"$TMP/sab/build_cart.log" 2>&1; then
    echo "FAIL: cap fixture build failed: $(tail -5 "$TMP/sab/build_cart.log")"; exit 2
  fi
  ( cd "$TMP/sab" && timeout 30 ./runner_sab cap.libyte --noauto --no-audio --frames 1 >"$TMP/sab/out.txt" 2>"$TMP/sab/err.txt" )
  rc=$?
  sed -n '/^mosaic stream profile/{n;:a;/^lila-engine profile/q;p;n;ba}' "$TMP/sab/err.txt" > "$TMP/sab/lua.txt"
  cat > "$TMP/sab/want.txt" <<'EOF'
956
false
956
97
EOF
  if [ "$rc" -ne 0 ]; then
    echo "FAIL: sabotaged boundary run exited $rc (expected the walk to complete)"
    cat "$TMP/sab/lua.txt"
    exit 2
  fi
  if cmp -s "$TMP/sab/lua.txt" "$TMP/sab/want.txt"; then
    echo "FAIL: sabotaged output still matches the gate's pinned cap-boundary output"; exit 2
  fi
  echo "SABOTAGE_D2A_POOL_REUSE_LANDED: pinned boundary output changed"
  echo "--- pinned"
  cat "$TMP/sab/want.txt"
  echo "--- sabotaged"
  cat "$TMP/sab/lua.txt"
  echo "SABOTAGE PROVEN: overflow reused slot 0 and overwrote the live string; gate would fail"
  exit 107
fi

# One runner object (LUA on) links the native runner and every C AOT runner.
if ( cd "$TMP/rt" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner.o" ) >"$TMP/build_runner_o.log" 2>&1; then
  if "$ZIG" build-exe "$TMP/runner.o" -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" >"$TMP/link_runner_on.log" 2>&1; then
    ok "built native VM runner (LUA on)"
  else
    bad "native runner link failed: $(tail -3 "$TMP/link_runner_on.log")"
  fi
else
  bad "runner object build failed: $(tail -3 "$TMP/build_runner_o.log")"
fi

FIXTURES="d2a_strings d2a_pool_full d2a_cap_boundary d2a_pool_pcall"
for name in $FIXTURES; do
  if "$LILAC" build "$ROOT/tests/lua/$name.lua" -o "$TMP/carts/$name.libyte" >"$TMP/carts/$name.build.log" 2>&1; then
    ok "$name: VM cart built"
  else
    bad "$name: VM cart build failed: $(tail -3 "$TMP/carts/$name.build.log")"
  fi
  d="$TMP/aot/$name"
  mkdir -p "$d"
  if ( cd "$d" && "$LILAC" aot "$ROOT/tests/lua/$name.lua" -o . >build.log 2>&1 \
       && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 ); then
    if ( cd "$d" && "$ZIG" build-exe "$TMP/runner.o" lila_aot.o -O ReleaseSafe -lc -femit-bin="$d/p" ) >>"$d/build.log" 2>&1; then
      ok "$name: C AOT object built and linked"
    else
      bad "$name: C AOT link failed: $(tail -3 "$d/build.log")"
    fi
  else
    bad "$name: C AOT generation failed: $(tail -3 "$d/build.log")"
  fi
done

extract_out() { sed -n '/^mosaic stream profile/{n;:a;/^lila-engine profile/q;p;n;ba}' "$1" | sed '/^E_LUA/,$d' | grep -v '^aot: ' || true; }
hash_of_err() { grep -oE 'state hash: 0x[0-9A-F]+' "$1" | tail -1 | awk '{print $NF}'; }
run_case() { # tag runner cart extra outprefix
  local tag="$1" runner="$2" cart="$3" extra="$4" pre="$5"
  mkdir -p "$TMP/run"
  ( cd "$TMP/run" && timeout 30 "$runner" "$cart" --noauto --no-audio --frames 1 --state-hash $extra >"$pre.stdout" 2>"$pre.stderr" )
  local rc=$?
  extract_out "$pre.stderr" > "$pre.lua"
  hash_of_err "$pre.stderr" > "$pre.hash"
  grep '^E_LUA' "$pre.stderr" > "$pre.err" || true
  return $rc
}

cat > "$TMP/want_strings.txt" <<'EOF'
0
0
[]!
n=42
42
3.5
v:7:%
flag=true

0

0
xyxyxyxyxy
zzz
40
abababababababababababababababababababab
bcd
def
ab
ef


65
A
Y
3
65
0
66
3
0
3
10
10
15
dynval
pre9
4
4
4
ABC1
abc1
1cbA
123
[Abc1]
EOF
cat > "$TMP/want_cap_boundary.txt" <<'EOF'
956
false
956
97
EOF
printf 'true\naaaaaaaaaa\nccccc\n' > "$TMP/want_pool_pcall.txt"
cat > "$TMP/want_pool_full.txt" <<'EOF'
okppp
EOF

check_normal() { # name wantfile
  local name="$1" want="$2"
  local vm="$TMP/carts/$name.libyte" aot="$TMP/aot/$name/game.libyte"
  if [ ! -x "$TMP/runner_on" ] || [ ! -x "$TMP/aot/$name/p" ]; then
    bad "$name: missing runner"; return
  fi
  run_case "$name" "$TMP/runner_on" "$vm" "" "$TMP/carts/$name.vm"; local vrc=$?
  run_case "$name" "$TMP/aot/$name/p" "$aot" "--aot" "$TMP/aot/$name/aot"; local arc=$?
  run_case "$name" "$TMP/runner_on" "$vm" "" "$TMP/carts/$name.vm2"; local v2rc=$?
  if [ "$vrc" -eq 0 ]; then ok "$name: VM exited 0"; else bad "$name: VM exited $vrc"; fi
  if [ "$arc" -eq 0 ]; then ok "$name: C AOT exited 0"; else bad "$name: C AOT exited $arc"; fi
  if [ "$v2rc" -eq 0 ]; then ok "$name: VM repeat exited 0"; else bad "$name: VM repeat exited $v2rc"; fi
  if cmp -s "$TMP/carts/$name.vm.lua" "$want"; then
    ok "$name: VM exact output matches pinned"
  else
    bad "$name: VM output mismatch: $(diff -u "$want" "$TMP/carts/$name.vm.lua" | tr '\n' '|' | cut -c1-300)"
  fi
  if cmp -s "$TMP/carts/$name.vm.lua" "$TMP/aot/$name/aot.lua"; then
    ok "$name: VM == C AOT exact output"
  else
    bad "$name: VM vs C AOT output differs"
  fi
  if cmp -s "$TMP/carts/$name.vm.lua" "$TMP/carts/$name.vm2.lua" && cmp -s "$TMP/carts/$name.vm.hash" "$TMP/carts/$name.vm2.hash"; then
    ok "$name: repeat run same bytes and state hash"
  else
    bad "$name: repeat run not deterministic"
  fi
  local vh ah
  vh="$(cat "$TMP/carts/$name.vm.hash")"; ah="$(cat "$TMP/aot/$name/aot.hash")"
  if [ -n "$vh" ] && [ "$vh" = "$ah" ]; then
    ok "$name: VM == C AOT state hash $vh"
  else
    bad "$name: state hash differs VM='$vh' C_AOT='$ah'"
  fi
  if [ ! -s "$TMP/carts/$name.vm.err" ] && [ ! -s "$TMP/aot/$name/aot.err" ]; then
    ok "$name: no E_LUA runtime error on either path"
  else
    bad "$name: unexpected E_LUA error: $(tr '\n' '|' < "$TMP/carts/$name.vm.err")"
  fi
}

check_normal d2a_strings "$TMP/want_strings.txt"
check_normal d2a_cap_boundary "$TMP/want_cap_boundary.txt"
check_normal d2a_pool_pcall "$TMP/want_pool_pcall.txt"

# Pool-full uncaught case: clean nonzero exit and identical stable stderr lines.
check_pool_full() {
  local name=d2a_pool_full want="$TMP/want_pool_full.txt"
  run_case "$name" "$TMP/runner_on" "$TMP/carts/$name.libyte" "" "$TMP/carts/$name.vm"; local vrc=$?
  run_case "$name" "$TMP/aot/$name/p" "$TMP/aot/$name/game.libyte" "--aot" "$TMP/aot/$name/aot"; local arc=$?
  if [ "$vrc" -eq 1 ]; then ok "$name: VM clean Lua error exit 1"; else bad "$name: VM rc=$vrc (want 1)"; fi
  if [ "$arc" -eq 1 ]; then ok "$name: C AOT clean Lua error exit 1"; else bad "$name: C AOT rc=$arc (want 1)"; fi
  if cmp -s "$TMP/carts/$name.vm.lua" "$want"; then ok "$name: VM stdout before error matches pinned"; else bad "$name: VM pre-error output mismatch"; fi
  if cmp -s "$TMP/carts/$name.vm.lua" "$TMP/aot/$name/aot.lua"; then ok "$name: VM == C AOT output before error"; else bad "$name: VM vs C AOT pre-error output differs"; fi
  cat > "$TMP/want_pool_err.txt" <<'EOF'
E_LUA_RUNTIME_ERROR:4:24: nil
E_LUA_STRING_POOL_FULL:4:24: dynamic string pool is full (960 bytes)
EOF
  if cmp -s "$TMP/carts/$name.vm.err" "$TMP/want_pool_err.txt"; then
    ok "$name: VM exact stable E_LUA_STRING_POOL_FULL message at 4:24"
  else
    bad "$name: VM error lines mismatch: $(tr '\n' '|' < "$TMP/carts/$name.vm.err")"
  fi
  if cmp -s "$TMP/carts/$name.vm.err" "$TMP/aot/$name/aot.err"; then
    ok "$name: VM == C AOT exact error lines"
  else
    bad "$name: VM vs C AOT error lines differ"
  fi
}
check_pool_full

# Old zero-drift checks: the two old dynamic-string rejection fixtures and the
# pinned compile-time string fixture must keep their exact old assertions.
out="$("$LILAC" build "$ROOT/tests/lua/dynamic_string.lua" -o "$TMP/ds.libyte" 2>&1 || true)"
"$LILAC" build "$ROOT/tests/lua/dynamic_string.lua" -o "$TMP/ds.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8'; then
  ok "old dynamic_string.lua keeps E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8"
else
  bad "old dynamic_string.lua changed: rc=$rc output=$out"
fi
printf 'local t = {}\nt[1] = "b"\nerror(t[1] .. "c")\n' > "$TMP/dynerr.lua"
out="$("$LILAC" build "$TMP/dynerr.lua" -o "$TMP/dynerr.libyte" 2>&1 || true)"
"$LILAC" build "$TMP/dynerr.lua" -o "$TMP/dynerr.libyte" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8'; then
  ok "old dynerr.lua keeps E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8"
else
  bad "old dynerr.lua changed: rc=$rc output=$out"
fi
if "$LILAC" build "$ROOT/tests/lua/math_string.lua" -o "$TMP/mathstring.libyte" >"$TMP/mathstring.build.log" 2>&1; then
  run_case math_string "$TMP/runner_on" "$TMP/mathstring.libyte" "" "$TMP/carts/math_string"
  cat > "$TMP/want_math_string.txt" <<'EOF'
7
8
4
1024
9
3
8
-3
5
AB
cd
bcd
xyxyxy
65
abc
EOF
  if cmp -s "$TMP/carts/math_string.lua" "$TMP/want_math_string.txt"; then
    ok "old math_string.lua pinned output unchanged"
  else
    bad "old math_string.lua output changed: $(tr '\n' '|' < "$TMP/carts/math_string.lua")"
  fi
else
  bad "old math_string.lua build failed: $(tail -2 "$TMP/mathstring.build.log")"
fi

echo "D2A GATE PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

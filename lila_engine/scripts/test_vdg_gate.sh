#!/usr/bin/env bash
# scripts/test_vdg_gate.sh — Slice E9 static VDG validator gate.
#
# Proves, with PASS/FAIL counts and no stubbed numbers:
#   - Tier-2/Tier-3 parity for the real Star Catcher Lua 5.4 game and its
#     LILA DSL partner (0 mismatches, 0 unproved)
#   - Tier-1 exact algebraic proof (EGGCORE + VDP) on a u16 LILA pair
#   - JS/HTML5 Turbo Rush frontend coverage and opt-vs-source VDG parity
#   - the real game runs on an unmodified stock Lua 5.4.7 binary and through
#     the LILA pipeline (cart build + native runner state hashes .lua == .lila)
#   - 3 targeted sabotage legs (float op order, UI text order, RNG/store order)
#     are each asserted landed before their kill counts, plus a Tier-1
#     deliberate-corruption leg
#
# What this gate does NOT prove is stated in docs/E9_VDG.md: the full
# DifferentialHost/4-channel oracle and auto-input fuzzer are not built.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
[ -x "$ZIG" ] || ZIG="$(command -v zig || true)"
source "$HOME/.lila_browser_env" 2>/dev/null || true
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig:$HOME/.local/lua"
LUA54="${LUA54:-$HOME/.local/lua/lua}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
mkdir -p "$TMP/run"
cd "$ROOT"

json_assert() { # file python-expression (items available as p, l, r)
  python3 - "$1" "$2" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
p = j.get("pair") or {}
l = j.get("left") or {}
r = j.get("right") or {}
ns = {"p": p, "l": l, "r": r, "j": j}
ok = eval(sys.argv[2], {}, ns)
sys.exit(0 if ok else 1)
PY
}

# ============================================================================
# 1. clean Lua 5.4 <-> LILA DSL Star Catcher pair
# ============================================================================
if "$LILAC" vdg --left tests/e9/star_catcher.lua --right tests/e9/star_catcher.lila \
     --json "$TMP/star_pair.json" --strict >"$TMP/star.log" 2>&1; then
  ok "Star Catcher VDG pair exits 0 under --strict"
else
  bad "Star Catcher VDG pair failed --strict: $(tail -3 "$TMP/star.log")"
fi
if json_assert "$TMP/star_pair.json" \
   'l["frontend"]=="lua54" and r["frontend"]=="lila_dsl" and l["functions"]==2 and r["functions"]==2 and p["mismatches"]==0 and p["unproved"]==0 and p["tier2"]["pairs_total"]==22 and p["tier2"]["isomorphic"]==22 and p["tier2"]["divergent"]==0 and p["tier3"]["pairs_total"]==22 and p["tier3"]["order_matched"]==22 and p["tier3"]["functions_divergent"]==0'; then
  ok "Star Catcher Lua/LILA VDG: Tier2 22/22 isomorphic, Tier3 22/22 ordered, 0 mismatches, 0 unproved"
else
  bad "Star Catcher VDG report values wrong: $(python3 -c 'import json;print(json.load(open("'$TMP'/star_pair.json"))["pair"])')"
fi

# ============================================================================
# 2. Tier 1 exact algebraic pair (EGGCORE + VDP)
# ============================================================================
if "$LILAC" vdg --left tests/e9/algebra_a.lila --right tests/e9/algebra_b.lila \
     --json "$TMP/algebra.json" --strict >"$TMP/algebra.log" 2>&1; then
  ok "Tier1 algebra pair exits 0 under --strict"
else
  bad "Tier1 algebra pair failed --strict: $(tail -3 "$TMP/algebra.log")"
fi
if json_assert "$TMP/algebra.json" \
   'p["tier1"]["pairs_total"]>=1 and p["tier1"]["proved"]==p["tier1"]["pairs_total"] and p["tier1"]["refuted"]==0 and p["tier1"]["pct_proved"]==100.0 and p["mismatches"]==0'; then
  ok "Tier1 exact algebraic proof 1/1 (100.00%), 0 refuted"
else
  bad "Tier1 algebra proof values wrong: $(tail -4 "$TMP/algebra.log")"
fi

# ============================================================================
# 3. Turbo Rush JS/HTML5 frontend coverage + source-vs-opt VDG parity
# ============================================================================
SRC_PIN="b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396"
SRC_SHA="$(sha256sum demo/turbo_rush/turbo_rush_source.html | awk '{print $1}')"
if [ "$SRC_SHA" = "$SRC_PIN" ]; then
  ok "Turbo Rush source HTML pin unchanged (b331a246...b396)"
else
  bad "Turbo Rush source HTML pin changed: $SRC_SHA"
fi
if node --expose-internals scripts/js_front.mjs demo/turbo_rush/turbo_rush_source.html \
     -o "$TMP/turbo.lila" --seed-name E9 >"$TMP/js_front.log" 2>&1; then
  ok "Turbo Rush JS/HTML5 -> LILA frontend lowering succeeded"
else
  bad "Turbo Rush JS frontend failed: $(tail -3 "$TMP/js_front.log")"
fi
if "$LILAC" ssa "$TMP/turbo.lila" --format json --out "$TMP/turbo.ssa.json" >"$TMP/turbo_ssa.log" 2>&1 \
   && "$LILAC" ssa "$TMP/turbo.lila" --opt --format json --out "$TMP/turbo_opt.ssa.json" >"$TMP/turbo_opt.log" 2>&1; then
  ok "Turbo Rush LILA-SSA verified before and after optimizer"
else
  bad "Turbo Rush SSA generation/opt failed"
fi
if "$LILAC" vdg --left "$TMP/turbo_opt.ssa.json" --right "$TMP/turbo.ssa.json" \
     --frontend-left js_html5 --frontend-right js_html5 --json "$TMP/turbo.json" --strict >"$TMP/turbo_vdg.log" 2>&1; then
  ok "Turbo Rush JS/HTML5 source-vs-opt VDG pair exits 0 under --strict"
else
  bad "Turbo Rush VDG pair failed --strict: $(tail -4 "$TMP/turbo_vdg.log")"
fi
if json_assert "$TMP/turbo.json" \
   'l["frontend"]=="js_html5" and r["frontend"]=="js_html5" and l["functions"]==251 and l["insts"]==243155 and r["insts"]==244271 and l["tier1"]["int_roots"]==11128 and l["tier1"]["int_observables"]==707 and l["tier2"]["fp_roots"]==2811 and l["tier3"]["effects_total"]==20299 and p["tier1"]["pairs_total"]==707 and p["tier1"]["proved"]==707 and p["tier2"]["pairs_total"]==2811 and p["tier2"]["isomorphic"]==2811 and p["tier3"]["pairs_total"]==20299 and p["tier3"]["order_matched"]==20299 and p["mismatches"]==0 and p["unproved"]==0'; then
  ok "Turbo Rush JS/HTML5 VDG: 251 fns, Tier1 707/707, Tier2 2811/2811, Tier3 20299/20299, 0 mismatches"
else
  bad "Turbo Rush VDG report values wrong"
fi

# ============================================================================
# 4. real Lua 5.4 game runtime + LILA pipeline execution
# ============================================================================
if [ ! -x "$LUA54" ]; then
  mkdir -p "$HOME/.local/cache" "$HOME/.local/lua"
  ( cd "$HOME/.local/cache" && [ -f lua-5.4.7.tar.gz ] || curl -fsSL https://www.lua.org/ftp/lua-5.4.7.tar.gz -o lua-5.4.7.tar.gz ) >/dev/null 2>&1 || true
  if [ -f "$HOME/.local/cache/lua-5.4.7.tar.gz" ]; then
    ( cd "$HOME/.local/cache" && rm -rf lua-5.4.7 && tar xzf lua-5.4.7.tar.gz && cd lua-5.4.7 && (make linux MYCFLAGS="-fPIC" || make posix MYCFLAGS="-fPIC") >/dev/null 2>&1 && cp src/lua "$HOME/.local/lua/lua" ) >/dev/null 2>&1 || true
  fi
fi
if [ -x "$LUA54" ] && "$LUA54" -v 2>&1 | grep -q 'Lua 5\.4\.'; then
  if "$LUA54" tests/e9/run_lua54.lua tests/e9/star_catcher.lua >"$TMP/lua54.out" 2>&1 \
     && [ "$(grep -c '^E9' "$TMP/lua54.out")" -eq 5 ]; then
    ok "unmodified stock Lua 5.4.7 runs tests/e9/star_catcher.lua for 120 updates (5 sampled states)"
  else
    bad "stock Lua 5.4 game run failed: $(tail -3 "$TMP/lua54.out")"
  fi
else
  bad "no stock Lua 5.4 binary at $LUA54"
fi
if "$LILAC" build tests/e9/star_catcher.lua -o "$TMP/sc_lua.libyte" >"$TMP/sc_lua_build.log" 2>&1 \
   && "$LILAC" build tests/e9/star_catcher.lila -o "$TMP/sc_lila.libyte" >"$TMP/sc_lila_build.log" 2>&1; then
  ok "LILA pipeline built Star Catcher carts from .lua and .lila"
else
  bad "Star Catcher cart build failed: $(tail -3 "$TMP/sc_lua_build.log" "$TMP/sc_lila_build.log")"
fi
RUNNER="${RUNNER_ON:-$ROOT/build/e9/runner_on}"
if [ ! -x "$RUNNER" ]; then
  mkdir -p "$TMP/rt_on"
  cp -r "$ROOT/runtime/src/." "$TMP/rt_on/"
  sed -i 's/pub const LUA: bool = false;/pub const LUA: bool = true;/' "$TMP/rt_on/engine_config.zig"
  if grep -q 'pub const LUA: bool = true;' "$TMP/rt_on/engine_config.zig" \
     && ( cd "$TMP/rt_on" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" >"$TMP/runner_build.log" 2>&1 ); then
    RUNNER="$TMP/runner_on"
    ok "built native LUA-on runner for E9 runtime check"
  else
    bad "native LUA-on runner build failed: $(tail -3 "$TMP/runner_build.log" 2>/dev/null)"
  fi
else
  ok "using cached native LUA-on runner $RUNNER"
fi
if [ -x "$RUNNER" ] && [ -f "$TMP/sc_lua.libyte" ] && [ -f "$TMP/sc_lila.libyte" ]; then
  ( cd "$TMP/run" && timeout 30 "$RUNNER" "$TMP/sc_lua.libyte" --noauto --no-audio --frames 120 --state-hash >"$TMP/run_lua.log" 2>&1 ); RC_L=$?
  ( cd "$TMP/run" && timeout 30 "$RUNNER" "$TMP/sc_lila.libyte" --noauto --no-audio --frames 120 --state-hash >"$TMP/run_lila.log" 2>&1 ); RC_I=$?
  HL="$(grep -oE 'state hash: 0x[0-9A-F]+' "$TMP/run_lua.log" | tail -1 | awk '{print $NF}')"
  HI="$(grep -oE 'state hash: 0x[0-9A-F]+' "$TMP/run_lila.log" | tail -1 | awk '{print $NF}')"
  if [ "$RC_L" -eq 0 ] && [ "$RC_I" -eq 0 ] && [ -n "$HL" ] && [ "$HL" = "$HI" ]; then
    ok "LILA pipeline 120-tick state hash .lua == .lila ($HL)"
  else
    bad "LILA pipeline state hash mismatch rc=$RC_L/$RC_I hashes=$HL/$HI"
  fi
  # Observability probe: same game logic with HUD sampling injected into a
  # temporary copy; compare tick-30 rounded state against the stock Lua run.
  python3 - "$ROOT/tests/e9/star_catcher.lua" "$TMP/star_probe.lua" <<'PY'
import sys
s = open(sys.argv[1]).read()
s = s.replace("function update()\n", "tick = 0\nfunction update()\n  tick = tick + 1\n", 1)
i = s.rfind("\nend")
add = '''
  if tick % 30 == 0 then
    print("E9", tick, math.floor(px * 1000 + 0.5), math.floor(py * 1000 + 0.5), math.floor(vx * 1000 + 0.5), math.floor(vy * 1000 + 0.5), math.floor(star_x * 1000 + 0.5), math.floor(star_y * 1000 + 0.5), math.floor(score * 1000 + 0.5))
  end'''
s = s[:i] + add + s[i:]
assert "tick = tick + 1" in s and 'print("E9"' in s
open(sys.argv[2], "w").write(s)
PY
  if "$LILAC" build "$TMP/star_probe.lua" -o "$TMP/star_probe.libyte" >"$TMP/probe_build.log" 2>&1; then
    ( cd "$TMP/run" && timeout 30 "$RUNNER" "$TMP/star_probe.libyte" --noauto --no-audio --frames 121 >"$TMP/probe.log" 2>&1 )
    if python3 - "$TMP/lua54.out" "$TMP/probe.log" <<'PY'
import sys, re
def lines(p):
    out = {}
    for ln in open(p, errors="replace"):
        if ln.startswith("E9"):
            nums = [float(x) for x in ln.split()[1:]]
            if nums: out[int(nums[0])] = nums[1:]
    return out
a, b = lines(sys.argv[1]), lines(sys.argv[2])
assert 30 in a and 30 in b, (a.keys(), b.keys())
assert a[30] == b[30], (a[30], b[30])
# tick 0 exists only in the stock harness (the probe samples after update)
assert 0 in a, a.keys()
PY
    then
      ok "LILA pipeline probe tick-30 rounded state == stock Lua 5.4 tick-30 state (f32/f64 divergence after boundary crossing is reported in docs/E9_VDG.md)"
    else
      bad "LILA pipeline probe tick-30 state differs from Lua 5.4"
      echo "  lua54: $(grep '^E9' "$TMP/lua54.out" | head -3 | tr '\n' '|')"
      echo "  probe: $(grep '^E9' "$TMP/probe.log" | head -3 | tr '\n' '|')"
    fi
  else
    bad "probe cart build failed: $(tail -3 "$TMP/probe_build.log")"
  fi
else
  bad "LILA runtime state-hash checks skipped (missing runner or cart)"
fi

# ============================================================================
# 5. sabotage legs — assert landed BEFORE kill counts
# ============================================================================
# --- leg 1: float operation order / reassociation ---
python3 - "$ROOT/tests/e9/star_catcher.lila" "$TMP/sab_float.lila" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = "    star_y = 8.0f + (score - (score / 8.0f) * 8.0f) * 6.0f;"
new = "    star_y = 8.0f + (score - score / 8.0f * 48.0f); // E9_SABOTAGE_FLOAT_LANDED"
assert old in s, "float sabotage anchor missing"
s2 = s.replace(old, new, 1)
assert s2 != s and new in s2
open(sys.argv[2], "w").write(s2)
PY
if grep -q 'E9_SABOTAGE_FLOAT_LANDED' "$TMP/sab_float.lila" && ! cmp -s tests/e9/star_catcher.lila "$TMP/sab_float.lila"; then
  ok "sabotage leg 1 (float reassociation) landed before run"
else
  bad "sabotage leg 1 float mutation did not land"
fi
"$LILAC" vdg --left tests/e9/star_catcher.lila --right "$TMP/sab_float.lila" \
  --json "$TMP/sab_float.json" --strict >"$TMP/sab_float.log" 2>&1; RC=$?
if [ "$RC" -ne 0 ] && json_assert "$TMP/sab_float.json" \
   'p["tier2"]["divergent"]>0 and p["tier2"]["f32_divergent"]>0 and p["mismatches"]>0'; then
  DIV="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pair"]["tier2"]["divergent"])' "$TMP/sab_float.json")"
  ok "sabotage leg 1 killed: Tier2 float op-tree divergence caught (rc=$RC, divergent=$DIV)"
else
  bad "sabotage leg 1 was not killed (rc=$RC)"
fi

# --- leg 2: UI text output order ---
python3 - "$ROOT/tests/e9/ui_base.lua" "$TMP/sab_ui.lua" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = '  print("SCORE")\n  print("LIVES")\n  print("SCORE")\n'
new = '  print("SCORE")\n  print("SCORE")\n  print("LIVES") -- E9_SABOTAGE_UI_LANDED\n'
assert old in s, "UI sabotage anchor missing"
s2 = s.replace(old, new, 1)
assert s2 != s and "E9_SABOTAGE_UI_LANDED" in s2
open(sys.argv[2], "w").write(s2)
PY
if grep -q 'E9_SABOTAGE_UI_LANDED' "$TMP/sab_ui.lua" && ! cmp -s tests/e9/ui_base.lua "$TMP/sab_ui.lua"; then
  ok "sabotage leg 2 (UI text order) landed before run"
else
  bad "sabotage leg 2 UI mutation did not land"
fi
"$LILAC" vdg --left tests/e9/ui_base.lua --right "$TMP/sab_ui.lua" \
  --json "$TMP/sab_ui.json" --strict >"$TMP/sab_ui.log" 2>&1; RC=$?
if [ "$RC" -ne 0 ] && json_assert "$TMP/sab_ui.json" \
   'p["tier3"]["ui_order_mismatch"]>0 and p["mismatches"]>0'; then
  ok "sabotage leg 2 killed: Tier3 UI text order divergence caught (rc=$RC)"
else
  bad "sabotage leg 2 was not killed (rc=$RC): $(tail -3 "$TMP/sab_ui.log")"
fi

# --- leg 3: RNG draw vs store ordering ---
python3 - "$ROOT/tests/e9/rng_base.lila" "$TMP/sab_rng.lila" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = "  s = s + 1;\n  r = sim_rng_u32();\n"
new = "  r = sim_rng_u32();\n  s = s + 1; // E9_SABOTAGE_RNG_LANDED\n"
assert old in s, "RNG sabotage anchor missing"
s2 = s.replace(old, new, 1)
assert s2 != s and "E9_SABOTAGE_RNG_LANDED" in s2
open(sys.argv[2], "w").write(s2)
PY
if grep -q 'E9_SABOTAGE_RNG_LANDED' "$TMP/sab_rng.lila" && ! cmp -s tests/e9/rng_base.lila "$TMP/sab_rng.lila"; then
  ok "sabotage leg 3 (audio/RNG order) landed before run"
else
  bad "sabotage leg 3 RNG mutation did not land"
fi
"$LILAC" vdg --left tests/e9/rng_base.lila --right "$TMP/sab_rng.lila" \
  --json "$TMP/sab_rng.json" --strict >"$TMP/sab_rng.log" 2>&1; RC=$?
if [ "$RC" -ne 0 ] && json_assert "$TMP/sab_rng.json" \
   'p["tier3"]["rng_order_mismatch"]>0 and p["mismatches"]>0'; then
  ok "sabotage leg 3 killed: Tier3 RNG/store causal-order divergence caught (rc=$RC)"
else
  bad "sabotage leg 3 was not killed (rc=$RC): $(tail -3 "$TMP/sab_rng.log")"
fi

# --- deliberate Tier-1 corruption (negative control) ---
python3 - "$ROOT/tests/e9/algebra_a.lila" "$TMP/corrupt_algebra.lila" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = "  s = (s + 2) + 3;\n"
new = "  s = (s + 2) - 3; // E9_CORRUPT_ALGEBRA_LANDED\n"
assert old in s, "algebra corruption anchor missing"
s2 = s.replace(old, new, 1)
assert s2 != s and "E9_CORRUPT_ALGEBRA_LANDED" in s2
open(sys.argv[2], "w").write(s2)
PY
if grep -q 'E9_CORRUPT_ALGEBRA_LANDED' "$TMP/corrupt_algebra.lila"; then
  ok "Tier1 deliberate corruption landed before run"
else
  bad "Tier1 corruption did not land"
fi
"$LILAC" vdg --left tests/e9/algebra_a.lila --right "$TMP/corrupt_algebra.lila" \
  --json "$TMP/corrupt_algebra.json" --strict >"$TMP/corrupt_algebra.log" 2>&1; RC=$?
if [ "$RC" -ne 0 ] && json_assert "$TMP/corrupt_algebra.json" \
   'p["tier1"]["refuted"]>0 and p["mismatches"]>0'; then
  ok "deliberate Tier1 corruption killed: algebra prover REFUTED the changed store value (rc=$RC)"
else
  bad "deliberate Tier1 corruption was not killed (rc=$RC): $(tail -3 "$TMP/corrupt_algebra.log")"
fi

echo "VDG GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

#!/usr/bin/env bash
# scripts/test_e9_oracle.sh — Slice E9b runtime oracle gate.
#
# Proves, with PASS/FAIL counts and no stubbed numbers:
#   1. DifferentialHost clean pair: stock Lua 5.4.7 vs LILA native runner on
#      the same Star Catcher HUD game, 30 ticks, seed 148, clock origin 12345,
#      dt 1000/60: state and ordered UI text channels PASS, visual and audio
#      honestly reported unavailable (game emits neither).
#   2. Turbo Rush clean pair over the existing Chromium CDP host (original
#      unmodified page vs LILA js_cart) with --e9-oracle: state, visual and
#      UI text channels PASS, audio unavailable (Turbo Rush emits no audio).
#   3. Audio oracle on the existing demo/audio_mixer.lila fixture: interpreter
#      WAV vs wasm WAV byte-identical (176444 bytes, 88200 PCM samples, max_abs=0),
#      compared in software with no sound card.
#   4. Three runtime sabotage legs, each asserted landed before its kill counts:
#      (a) float op reassociation in the cart path -> state (and UI) FAIL
#      (b) HUD print line order swap -> UI FAIL while state stays PASS
#      (c) audio burst order swap -> audio FAIL with max_abs > 0
#
# Slice E9c builds auto-input discovery, the coverage-guided fuzzer on
# discovered channels and the delta-minimizer + VDG mapping; see
# scripts/test_e9_minimize.sh and docs/E9_ORACLE.md (E9c section).
#
# Env: LILA_GATE_TMP=/path/you/own (optional), RUNNER_ON=/path/to/runner_on
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
[ -x "$ZIG" ] || ZIG="$(command -v zig || true)"
source "$HOME/.lila_browser_env" 2>/dev/null || true
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig:$HOME/.local/lua"
export LILA_PLAYWRIGHT_DIR="${LILA_PLAYWRIGHT_DIR:-$HOME/browser/node_modules}"
export NODE_PATH="${NODE_PATH:-$HOME/browser/node_modules}"
LUA54="${LUA54:-$HOME/.local/lua/lua}"
TMP="${LILA_GATE_TMP:-$(mktemp -d)}"
CLEAN_TMP=0
if [ -z "${LILA_GATE_TMP:-}" ]; then CLEAN_TMP=1; fi
trap '[ "$CLEAN_TMP" = 1 ] && rm -rf "$TMP"' EXIT
mkdir -p "$TMP/run"
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -x "$LUA54" ] || { echo "FAIL: no stock Lua 5.4 at $LUA54"; exit 2; }
cd "$ROOT" || exit 2

json_check() { # file python-expression (j, c, ch available)
  python3 - "$1" "$2" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
c = j.get("channels") or {}
ch = {k: v.get("status") for k, v in c.items()}
ns = {"j": j, "c": c, "ch": ch}
ok = eval(sys.argv[2], {}, ns)
sys.exit(0 if ok else 1)
PY
}

echo "== 0. native runner (LUA-on)"
RUNNER="${RUNNER_ON:-$ROOT/build/e9/runner_on}"
if [ ! -x "$RUNNER" ]; then
  mkdir -p "$TMP/rt_on"
  cp -r "$ROOT/runtime/src/." "$TMP/rt_on/"
  sed -i 's/pub const LUA: bool = false;/pub const LUA: bool = true;/' "$TMP/rt_on/engine_config.zig"
  if grep -q 'pub const LUA: bool = true;' "$TMP/rt_on/engine_config.zig" \
     && ( cd "$TMP/rt_on" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" >"$TMP/runner_build.log" 2>&1 ); then
    RUNNER="$TMP/runner_on"
    ok "built native LUA-on runner for E9b runtime oracle"
  else
    bad "native LUA-on runner build failed: $(tail -3 "$TMP/runner_build.log" 2>/dev/null)"
  fi
else
  ok "using cached native LUA-on runner $RUNNER"
fi

# ============================================================================
# 1. clean DifferentialHost pair: stock Lua 5.4.7 vs LILA native runner
# ============================================================================
echo "== 1. Star Catcher HUD: stock Lua 5.4.7 vs LILA native runner"
"$LILAC" build tests/e9/star_catcher_hud.lua -o "$TMP/star_hud.libyte" >"$TMP/star_build.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ]; then ok "built Star Catcher HUD cart from tests/e9/star_catcher_hud.lua"; else bad "Star Catcher HUD cart build failed: $(tail -3 "$TMP/star_build.log")"; fi
"$LILAC" e9-oracle --lua54 "$LUA54" --harness tests/e9/e9_hud_harness.lua \
  --game tests/e9/star_catcher_hud.lua --runner "$RUNNER" --cart "$TMP/star_hud.libyte" \
  --workdir "$TMP/run" --ticks 30 --seed 148 --origin 12345 --dt 16.666666666666668 \
  --json "$TMP/oracle_star.json" >"$TMP/oracle_star.log" 2>&1
RC=$?
[ "$RC" -eq 0 ] && ok "clean DifferentialHost pair exits 0" || bad "clean DifferentialHost pair exited $RC: $(tail -4 "$TMP/oracle_star.log")"
grep '^E9 ORACLE' "$TMP/oracle_star.log" | sed 's/^/   /'
if json_check "$TMP/oracle_star.json" 'ch["state"]=="pass" and ch["ui_text"]=="pass" and ch["visual"]=="unavailable" and ch["audio"]=="unavailable" and c["state"]["checks"]==30 and c["ui_text"]["checks"]==30 and c["state"]["firstTick"] is None and j["pass"] is True and j["ticks"]==30 and j["seed"]==148 and j["clock"]["originMs"]==12345.0'; then
  ok "DifferentialHost clean report: state PASS 30/30, ui_text PASS 30/30, visual/audio unavailable, pass=true"
else
  bad "DifferentialHost clean report values wrong: $(python3 -c 'import json;print(json.load(open("'$TMP'/oracle_star.json"))["channels"])' 2>/dev/null)"
fi

# ============================================================================
# 2. Turbo Rush clean pair over existing CDP host (--e9-oracle)
# ============================================================================
echo "== 2. Turbo Rush: original Chromium page vs LILA js_cart Chromium page"
if node scripts/turbo_diff_fuzz.mjs --runs r1_base40,r2_steer,r7_pointer,r8_touch,r9_click \
     --out "$TMP/turbo_oracle" --e9-oracle >"$TMP/turbo_oracle.log" 2>&1; then
  ok "Turbo Rush E9 oracle run exits 0 (5 runs, 516 ticks)"
else
  bad "Turbo Rush E9 oracle run failed: $(tail -6 "$TMP/turbo_oracle.log")"
fi
grep '^E9 ORACLE' "$TMP/turbo_oracle.log" | sed 's/^/   /'
if json_check "$TMP/turbo_oracle/e9_oracle.json" 'ch["state"]=="pass" and ch["visual"]=="pass" and ch["ui_text"]=="pass" and ch["audio"]=="unavailable" and c["state"]["checks"]>0 and c["visual"]["checks"]>0 and c["ui_text"]["checks"]>0 and c["state"]["mismatches"]==0 and c["visual"]["mismatches"]==0 and c["ui_text"]["mismatches"]==0 and j["pass"] is True and len(j["runs"])==5 and j["totals"]["ticks"]==516 and j["totals"]["mismatches"]==0'; then
  ok "Turbo Rush E9 report: state/visual/ui_text PASS with 0 mismatches, audio unavailable, pass=true"
else
  bad "Turbo Rush E9 report values wrong"
fi

# ============================================================================
# 3. audio channel on demo/audio_mixer.lila: interpreter vs wasm WAV
# ============================================================================
echo "== 3. Audio channel: demo/audio_mixer.lila interpreter WAV vs wasm WAV"
mkdir -p "$TMP/audio/i" "$TMP/audio/wasm" "$TMP/audio/sab"
"$LILAC" build demo/audio_mixer.lila -o "$TMP/audio/audio_mixer.libyte" >"$TMP/audio/build.log" 2>&1
RC=$?
[ "$RC" -eq 0 ] && ok "built demo/audio_mixer.lila baseline cart" || bad "audio_mixer build failed: $(tail -3 "$TMP/audio/build.log")"
( cd "$TMP/audio/i" && timeout 30 "$RUNNER" "$TMP/audio/audio_mixer.libyte" --noauto --no-audio --frames 60 --mix-wav >run.log 2>&1 )
RC=$?
grep -q 'wrote out/mix.wav (44100 frames, 176444 bytes)' "$TMP/audio/i/run.log" && ok "interpreter rendered 44100-frame stereo WAV (176444 bytes)" || bad "interpreter audio run wrong ($RC): $(tail -3 "$TMP/audio/i/run.log" 2>/dev/null)"
node scripts/wasm_audio_mix.mjs "$TMP/audio/audio_mixer.libyte" 60 "$TMP/audio/wasm/mix.wav" >"$TMP/audio/wasm/run.log" 2>&1
RC=$?
[ "$RC" -eq 0 ] && ok "wasm audio mixer rendered WAV with no audio device" || bad "wasm audio run failed ($RC): $(tail -3 "$TMP/audio/wasm/run.log" 2>/dev/null)"
SHA_I="$(sha256sum "$TMP/audio/i/out/mix.wav" 2>/dev/null | awk '{print $1}')"
SHA_W="$(sha256sum "$TMP/audio/wasm/mix.wav" 2>/dev/null | awk '{print $1}')"
if [ "$SHA_I" = "1989406712026fd48492fa855f19df647e0f13fe7c32709acc17aace08bea3d0" ] && [ "$SHA_W" = "$SHA_I" ]; then
  ok "interpreter and wasm WAV bytes identical, sha256=$SHA_I"
else
  bad "audio WAV sha mismatch: interp=$SHA_I wasm=$SHA_W"
fi
"$LILAC" e9-oracle --audio-left "$TMP/audio/i/out/mix.wav" --audio-right "$TMP/audio/wasm/mix.wav" \
  --json "$TMP/audio/oracle.json" >"$TMP/audio/oracle.log" 2>&1
RC=$?
[ "$RC" -eq 0 ] && ok "audio oracle clean pair exits 0" || bad "audio oracle clean pair exited $RC: $(tail -3 "$TMP/audio/oracle.log")"
grep '^E9 ORACLE' "$TMP/audio/oracle.log" | sed 's/^/   /'
if json_check "$TMP/audio/oracle.json" 'ch["audio"]=="pass" and ch["state"]=="unavailable" and ch["visual"]=="unavailable" and ch["ui_text"]=="unavailable" and "wav_bytes_equal=true" in c["audio"]["detail"] and "left_bytes=176444" in c["audio"]["detail"] and "right_bytes=176444" in c["audio"]["detail"] and "left_samples=88200" in c["audio"]["detail"] and "diff_samples=0" in c["audio"]["detail"] and "max_abs=0" in c["audio"]["detail"] and j["pass"] is True'; then
  ok "audio oracle: bytes equal, 176444 bytes / 88200 samples each, diff_samples=0 max_abs=0, pass=true"
else
  bad "audio oracle clean report values wrong"
fi

# ============================================================================
# 4a. sabotage leg (a): float op reassociation in cart path
# ============================================================================
echo "== 4a. sabotage (a): float op reassociation"
BASE_SHA="$(sha256sum tests/e9/star_catcher_hud.lua | awk '{print $1}')"
FLT_SHA="$(sha256sum tests/e9/star_catcher_hud_float.lua | awk '{print $1}')"
if [ "$BASE_SHA" != "$FLT_SHA" ] \
   && grep -q 'px = (px + vx) \* 0.05' tests/e9/star_catcher_hud_float.lua \
   && ! grep -q 'px = px + vx \* 0.05' tests/e9/star_catcher_hud_float.lua; then
  echo "SABOTAGE landed: float reassociation px = (px + vx) * 0.05 in tests/e9/star_catcher_hud_float.lua sha256=$FLT_SHA (base=$BASE_SHA)"
  LANDED_A=1
else
  LANDED_A=0; bad "sabotage (a) did not land"
fi
"$LILAC" build tests/e9/star_catcher_hud_float.lua -o "$TMP/star_float.libyte" >"$TMP/float_build.log" 2>&1
RC=$?
[ "$RC" -eq 0 ] && ok "built sabotaged float cart" || bad "sabotaged float cart build failed: $(tail -3 "$TMP/float_build.log")"
"$LILAC" e9-oracle --lua54 "$LUA54" --harness tests/e9/e9_hud_harness.lua \
  --game tests/e9/star_catcher_hud.lua --runner "$RUNNER" --cart "$TMP/star_float.libyte" \
  --workdir "$TMP/run" --ticks 30 --seed 148 --origin 12345 --dt 16.666666666666668 \
  --json "$TMP/oracle_float.json" >"$TMP/oracle_float.log" 2>&1
RC=$?
grep '^E9 ORACLE' "$TMP/oracle_float.log" | sed 's/^/   /'
if [ "$LANDED_A" = 1 ] && [ "$RC" -eq 3 ] \
   && json_check "$TMP/oracle_float.json" 'ch["state"]=="fail" and c["state"]["firstTick"]==0 and c["state"]["checks"]==30 and ch["ui_text"]=="fail" and j["pass"] is False and "state" in j["failedChannels"]'; then
  ok "sabotage (a) killed by oracle: state FAIL at tick 0 (and ui_text FAIL), exit 3"
else
  bad "sabotage (a) not killed correctly (rc=$RC)"
fi

# ============================================================================
# 4b. sabotage leg (b): HUD UI text line order swap
# ============================================================================
echo "== 4b. sabotage (b): UI HUD line order swap"
UI_SHA="$(sha256sum tests/e9/star_catcher_hud_ui_swap.lua | awk '{print $1}')"
if [ "$BASE_SHA" != "$UI_SHA" ] \
   && python3 - "$ROOT" <<'PY'
import sys
root=sys.argv[1]
a=[l for l in open(root+'/tests/e9/star_catcher_hud_ui_swap.lua') if 'print("E9HUD"' in l]
b=[l for l in open(root+'/tests/e9/star_catcher_hud.lua') if 'print("E9HUD"' in l]
sys.exit(0 if len(a)==2 and a[0]==b[1] and a[1]==b[0] else 1)
PY
then
  echo "SABOTAGE landed: E9HUD print lines swapped (ST before PX) in tests/e9/star_catcher_hud_ui_swap.lua sha256=$UI_SHA (base=$BASE_SHA)"
  LANDED_B=1
else
  LANDED_B=0; bad "sabotage (b) did not land"
fi
"$LILAC" build tests/e9/star_catcher_hud_ui_swap.lua -o "$TMP/star_ui.libyte" >"$TMP/ui_build.log" 2>&1
RC=$?
[ "$RC" -eq 0 ] && ok "built sabotaged UI-order cart" || bad "sabotaged UI-order cart build failed: $(tail -3 "$TMP/ui_build.log")"
"$LILAC" e9-oracle --lua54 "$LUA54" --harness tests/e9/e9_hud_harness.lua \
  --game tests/e9/star_catcher_hud.lua --runner "$RUNNER" --cart "$TMP/star_ui.libyte" \
  --workdir "$TMP/run" --ticks 30 --seed 148 --origin 12345 --dt 16.666666666666668 \
  --json "$TMP/oracle_ui.json" >"$TMP/oracle_ui.log" 2>&1
RC=$?
grep '^E9 ORACLE' "$TMP/oracle_ui.log" | sed 's/^/   /'
if [ "$LANDED_B" = 1 ] && [ "$RC" -eq 3 ] \
   && json_check "$TMP/oracle_ui.json" 'ch["state"]=="pass" and ch["ui_text"]=="fail" and c["ui_text"]["firstTick"]==0 and c["ui_text"]["checks"]==30 and j["pass"] is False and j["failedChannels"]==["ui_text"]'; then
  ok "sabotage (b) killed by oracle: ui_text FAIL at tick 0 while state PASS, exit 3"
else
  bad "sabotage (b) not killed correctly (rc=$RC)"
fi

# ============================================================================
# 4c. sabotage leg (c): audio burst order swap
# ============================================================================
echo "== 4c. sabotage (c): audio event order swap"
AUD_BASE_SHA="$(sha256sum demo/audio_mixer.lila | awk '{print $1}')"
AUD_SAB_SHA="$(sha256sum tests/e9/audio_swap.lila | awk '{print $1}')"
if [ "$AUD_BASE_SHA" != "$AUD_SAB_SHA" ] \
   && python3 - "$ROOT" <<'PY'
import sys
root=sys.argv[1]
s=open(root+'/tests/e9/audio_swap.lila').read()
i2=s.find('if (frame == 2)')
i12=s.find('if (frame == 12)')
# frame 2 now plays the right voice (1) and frame 12 plays the left voice (0)
sys.exit(0 if i2>=0 and i12>i2 and 'audio_play(1, 256, 256, 0)' in s[i2:i12] and 'audio_play(0, 256, -256, 0)' in s[i12:] else 1)
PY
then
  echo "SABOTAGE landed: frame-2/frame-12 audio voices swapped (frame 2 now right voice 1, frame 12 now left voice 0) in tests/e9/audio_swap.lila sha256=$AUD_SAB_SHA (base=$AUD_BASE_SHA)"
  LANDED_C=1
else
  LANDED_C=0; bad "sabotage (c) did not land"
fi
"$LILAC" build tests/e9/audio_swap.lila -o "$TMP/audio/audio_swap.libyte" >"$TMP/audio/sab_build.log" 2>&1
RC=$?
[ "$RC" -eq 0 ] && ok "built sabotaged audio-order cart" || bad "sabotaged audio cart build failed: $(tail -3 "$TMP/audio/sab_build.log")"
( cd "$TMP/audio/sab" && timeout 30 "$RUNNER" "$TMP/audio/audio_swap.libyte" --noauto --no-audio --frames 60 --mix-wav >run.log 2>&1 )
RC=$?
grep -q 'wrote out/mix.wav (44100 frames, 176444 bytes)' "$TMP/audio/sab/run.log" && ok "sabotaged audio cart rendered WAV" || bad "sabotaged audio run failed ($RC): $(tail -3 "$TMP/audio/sab/run.log" 2>/dev/null)"
"$LILAC" e9-oracle --audio-left "$TMP/audio/i/out/mix.wav" --audio-right "$TMP/audio/sab/out/mix.wav" \
  --json "$TMP/audio/oracle_sab.json" >"$TMP/audio/oracle_sab.log" 2>&1
RC=$?
grep '^E9 ORACLE' "$TMP/audio/oracle_sab.log" | sed 's/^/   /'
if [ "$LANDED_C" = 1 ] && [ "$RC" -eq 3 ] \
   && json_check "$TMP/audio/oracle_sab.json" 'ch["audio"]=="fail" and c["audio"]["firstTick"]==0 and j["pass"] is False and "wav_bytes_equal=false" in c["audio"]["detail"] and "diff_samples=0" not in c["audio"]["detail"] and "max_abs=0 " not in c["audio"]["detail"]'; then
  ok "sabotage (c) killed by oracle: audio FAIL with byte/sample differences, exit 3"
else
  bad "sabotage (c) not killed correctly (rc=$RC)"
fi

echo "============================================================"
echo "E9 ORACLE GATE: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then exit 1; fi
exit 0

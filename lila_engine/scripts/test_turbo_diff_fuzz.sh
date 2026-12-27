#!/usr/bin/env bash
# scripts/test_turbo_diff_fuzz.sh — Slice E4/E5 gate: deterministic
# differential fuzzer between the unmodified original Turbo Rush page and the
# transpiled Lila cart, plus anti-vacuous sabotage legs.
#
# What it does:
#   1. runs scripts/turbo_diff_fuzz.mjs over the checked-in run list (9 seeds /
#      9 scripts: the 5 E4 key-input runs, a varied-clock + non-zero-origin run,
#      mouse-pointer drag, touch-pointer drag and DOM-button clicks; 2376 ticks,
#      70 sampled ticks, 1540 checks) against the pinned original HTML (sha256
#      b331a246...b396) and the committed cart turbo_rush/turbo_rush_html.libyte,
#      and asserts the summary + JSON.
#   2. sabotage legs (each asserts the corruption landed first, then that the
#      fuzzer exited non-zero, reported the right tick/check, saved JSON +
#      screenshots, and that the source pin was untouched):
#        orig_input        original-only Escape pause at tick 0 (run r1_base40)
#        cart_input        cart-only Escape pause at tick 0     (run r1_base40)
#        cart_byte         served cart byte 0 flipped in memory (cart_boot)
#        cart_clock_origin run r6_clock: cart clock origin +4 ms only
#        cart_pointer      run r7_pointer: cart-only sticky pointerdown tick 1
#        cart_click        run r9_click: cart-only pauseBtn DOM click tick 0
#   3. final PASS/FAIL count and exit code (0 only when every leg passed).
#
# Usage: scripts/test_turbo_diff_fuzz.sh
#   Optional: LILA_GATE_TMP=/path OUT override; LILA_PLAYWRIGHT_DIR=<node_modules>
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig"
OUT="${LILA_GATE_TMP:-$ROOT/build/turbo_diff_fuzz_gate}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2

FAIL=0
PASS=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

PIN_SHA="b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396"
SRC="$ROOT/demo/turbo_rush/turbo_rush_source.html"
len="$(wc -c < "$SRC" 2>/dev/null || echo 0)"
[ "$len" -eq 175236 ] && [ "$(sha256sum "$SRC" | cut -d' ' -f1)" = "$PIN_SHA" ] || {
  echo "FAIL: original source pin mismatch (bytes=$len)"; exit 2;
}

# Optional machine-specific browser environment (shared libs, fontconfig).
ENV_FILE="${LILA_BROWSER_ENV:-$HOME/.lila_browser_env}"
if [ -f "$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  . "$ENV_FILE"
fi
NODE_BIN="${NODE:-$(command -v node || true)}"
[ -n "$NODE_BIN" ] || { echo "FAIL: node not found"; exit 2; }
PW_DIR="${LILA_PLAYWRIGHT_DIR:-}"
if [ -z "$PW_DIR" ]; then
  for d in "$HOME/browser/node_modules" "$ROOT/node_modules" "$ROOT/../node_modules"; do
    if [ -d "$d/playwright" ]; then PW_DIR="$d"; break; fi
  done
fi
if [ -z "$PW_DIR" ] || [ ! -d "$PW_DIR/playwright" ]; then
  echo "FAIL: playwright not found (install under ~/browser/node_modules or set LILA_PLAYWRIGHT_DIR)"
  exit 2
fi
export NODE_PATH="$PW_DIR${NODE_PATH:+:$NODE_PATH}"

# The glreal wasm is a generated, gitignored build artifact; build on demand.
if [ ! -f "$ROOT/web/lila_domjs_glreal.wasm" ]; then
  if ! "$ROOT/scripts/build_web_js_wasm.sh" --glreal "$ROOT/web/lila_domjs_glreal.wasm" >"$OUT/build_glreal.log" 2>&1; then
    echo "FAIL: glreal wasm build failed"; tail -10 "$OUT/build_glreal.log"; exit 2
  fi
fi

FUZZ="$ROOT/scripts/turbo_diff_fuzz.mjs"

# ---------------------------------------------------------------------------
echo "-- [main] differential fuzz: 9 fixed runs (original HTML vs transpiled cart)"
mkdir -p "$OUT/main"
"$NODE_BIN" "$FUZZ" --repo "$ROOT" --out "$OUT/main" > "$OUT/main.log" 2>&1
mrc=$?
MAIN_OK=0
if [ "$mrc" -eq 0 ] \
    && grep -q "DIFF FUZZ source=demo/turbo_rush/turbo_rush_source.html sha256=$PIN_SHA unchanged=true pinned=$PIN_SHA" "$OUT/main.log" \
    && grep -q "DIFF FUZZ summary: runs=9 ticksPerRun=40,140,100,900,160,700,112,112,112 totalTicks=2376 samples=70 checks=1540 mismatches=0" "$OUT/main.log" \
    && [ -f "$OUT/main/summary.json" ] \
    && ! ls "$OUT/main"/mismatch_* >/dev/null 2>&1; then
  if python3 - "$OUT/main/summary.json" "$PIN_SHA" > "$OUT/main_check.log" 2>&1 <<'PY'
import json, os, sys
j = json.load(open(sys.argv[1]))
pin = sys.argv[2]
assert j["source"]["sha256Before"] == pin and j["source"]["sha256After"] == pin and j["source"]["unchanged"] is True
assert len(j["runs"]) == 9, j["runs"]
want_ids = ["r1_base40", "r2_steer", "r3_delay", "r4_quiz", "r5_mix", "r6_clock", "r7_pointer", "r8_touch", "r9_click"]
assert [r["id"] for r in j["runs"]] == want_ids, [r["id"] for r in j["runs"]]
for r in j["runs"]:
    assert r["mismatches"] == 0, r
    assert "inputScript" in r and r["inputScript"]["clock"], r
runs = {r["id"]: r for r in j["runs"]}
for rid in ("r1_base40", "r2_steer", "r3_delay", "r4_quiz", "r5_mix"):
    assert runs[rid]["inputScript"]["inputs"], runs[rid]
assert runs["r6_clock"]["inputScript"]["clock"]["originMs"] == 12345
assert runs["r6_clock"]["inputScript"]["clock"]["pattern"] == [16.666666666666668, 16.0, 17.0]
assert len(runs["r7_pointer"]["inputScript"]["pointer"]) == 6
assert all(e["pointerType"] == "mouse" for e in runs["r7_pointer"]["inputScript"]["pointer"])
assert len(runs["r8_touch"]["inputScript"]["pointer"]) == 6
assert all(e["pointerType"] == "touch" for e in runs["r8_touch"]["inputScript"]["pointer"])
assert [c["id"] for c in runs["r9_click"]["inputScript"]["clicks"]] == ["startBtn", "pauseBtn", "resumeBtn"]
assert j["totals"]["runs"] == 9
assert j["totals"]["ticks"] == 2376
assert j["totals"]["samples"] == 70
assert j["totals"]["checks"] == 1540
assert j["totals"]["mismatches"] == 0
assert os.path.exists(os.path.join(os.path.dirname(sys.argv[1]), "summary.json"))
print("MAIN_JSON_OK ticks=%d samples=%d checks=%d wallSec=%s" % (j["totals"]["ticks"], j["totals"]["samples"], j["totals"]["checks"], j["totals"]["wallSec"]))
PY
  then
    ok "differential fuzz main: $(grep -m1 'DIFF FUZZ summary:' "$OUT/main.log"); $(cat "$OUT/main_check.log")"
    MAIN_OK=1
  else
    bad "differential fuzz main JSON assertions failed: $(tail -3 "$OUT/main_check.log" | tr '\n' ' ')"
  fi
else
  bad "differential fuzz main failed (rc=$mrc): $(grep -E 'DIFF FUZZ (MISMATCH|summary|source)' "$OUT/main.log" | head -3 | tr '\n' ' ' | cut -c1-400)"
fi
if [ "$MAIN_OK" = "1" ]; then
  # The E1 fixed-gate oracle row count/artifacts stay untouched by this gate.
  [ "$(sha256sum "$SRC" | cut -d' ' -f1)" = "$PIN_SHA" ] \
    && ok "original HTML sha256=$PIN_SHA unchanged after main run" \
    || bad "original HTML sha changed during main run"
fi

# ---------------------------------------------------------------------------
# Sabotage helper: run r1_base40 with one corruption, assert landed + killed.
sab_leg() {
  local leg="$1"
  local run="${2:-r1_base40}"
  local out="$OUT/$leg"
  mkdir -p "$out"
  TURBO_DIFF_FUZZ_SABOTAGE="$leg" "$NODE_BIN" "$FUZZ" --repo "$ROOT" --runs "$run" --out "$out" > "$OUT/$leg.log" 2>&1
  local rc=$?
  echo "$rc" > "$OUT/$leg.rc"
}

check_json_common() {
  local leg="$1" want_check="$2" want_tick="$3"
  python3 - "$OUT/$leg/mismatch_r1_base40.json" "$OUT/$leg/mismatch_summary.json" "$OUT/$leg" "$leg" "$want_check" "$want_tick" "$PIN_SHA" > "$OUT/$leg.check.log" 2>&1 <<'PY'
import json, os, sys
rec = json.load(open(sys.argv[1]))
ms = json.load(open(sys.argv[2]))
d = sys.argv[3]
leg, want_check, want_tick, pin = sys.argv[4], sys.argv[5], int(sys.argv[6]), sys.argv[7]
assert rec["runId"] == "r1_base40", rec.get("runId")
assert rec["seed"] == 148, rec.get("seed")
assert rec["tick"] == want_tick, rec.get("tick")
assert rec["failedCheck"] == want_check, rec.get("failedCheck")
assert rec["sabotage"] == leg, rec.get("sabotage")
assert rec["sourceFile"]["sha256After"] == pin and rec["sourceFile"]["pinned"] == pin
for name in ("mismatch_r1_base40_original.png", "mismatch_r1_base40_cart.png"):
    p = os.path.join(d, name)
    # A blank cart error page is a small valid PNG; require a non-empty image.
    assert os.path.exists(p) and os.path.getsize(p) > 100, (name, os.path.getsize(p) if os.path.exists(p) else None)
assert os.path.exists(os.path.join(d, "mismatch_summary.json"))
assert ms["totals"]["mismatches"] == 1
assert rec.get("failures"), "no failures list"
print("SAB_JSON_OK leg=%s tick=%d check=%s failures=%d" % (leg, rec["tick"], rec["failedCheck"], len(rec["failures"])))
PY
}

# orig_input: original-only Escape pause at tick 0 -> state_hash mismatch at 0.
echo "-- [sabotage] orig_input: original-only Escape at tick 0"
sab_leg orig_input
rc="$(cat "$OUT/orig_input.rc")"
if grep -q "DIFF FUZZ SABOTAGE landed: run=r1_base40 tick=0 original-only input mask 0x970fbd00 -> 0x970fbf00 (cart keeps 0x970fbd00)" "$OUT/orig_input.log" \
    && [ "$rc" = "3" ] \
    && grep -q 'DIFF FUZZ MISMATCH run=r1_base40 seed=148 tick=0 check=state_hash .*detail=canonical state hashes differ (speedVal: original="0" cart="34"' "$OUT/orig_input.log"; then
  if check_json_common orig_input state_hash 0; then
    ok "SABOTAGE orig_input landed: $(grep -m1 'DIFF FUZZ SABOTAGE landed' "$OUT/orig_input.log"); KILLED rc=$rc $(grep -m1 'DIFF FUZZ MISMATCH run=' "$OUT/orig_input.log" | cut -c1-150); $(cat "$OUT/orig_input.check.log")"
  else
    bad "orig_input sabotage mismatch JSON/screenshot assertions failed: $(tail -3 "$OUT/orig_input.check.log" | tr '\n' ' ')"
  fi
else
  bad "orig_input sabotage did not land/kill at tick 0 (rc=$rc): $(grep -E 'DIFF FUZZ (SABOTAGE|MISMATCH)' "$OUT/orig_input.log" | head -2 | tr '\n' ' ' | cut -c1-300)"
fi

# cart_input: cart-only Escape pause at tick 0 -> state_hash mismatch at 0.
echo "-- [sabotage] cart_input: cart-only Escape at tick 0"
sab_leg cart_input
rc="$(cat "$OUT/cart_input.rc")"
if grep -q "DIFF FUZZ SABOTAGE landed: run=r1_base40 tick=0 cart-only input mask 0x970fbd00 -> 0x970fbf00 (original keeps 0x970fbd00)" "$OUT/cart_input.log" \
    && [ "$rc" = "3" ] \
    && grep -q 'DIFF FUZZ MISMATCH run=r1_base40 seed=148 tick=0 check=state_hash .*detail=canonical state hashes differ (speedVal: original="34" cart="0"' "$OUT/cart_input.log"; then
  if check_json_common cart_input state_hash 0; then
    ok "SABOTAGE cart_input landed: $(grep -m1 'DIFF FUZZ SABOTAGE landed' "$OUT/cart_input.log"); KILLED rc=$rc $(grep -m1 'DIFF FUZZ MISMATCH run=' "$OUT/cart_input.log" | cut -c1-150); $(cat "$OUT/cart_input.check.log")"
  else
    bad "cart_input sabotage mismatch JSON/screenshot assertions failed: $(tail -3 "$OUT/cart_input.check.log" | tr '\n' ' ')"
  fi
else
  bad "cart_input sabotage did not land/kill at tick 0 (rc=$rc): $(grep -E 'DIFF FUZZ (SABOTAGE|MISMATCH)' "$OUT/cart_input.log" | head -2 | tr '\n' ' ' | cut -c1-300)"
fi

# cart_byte: served cart byte 0 flipped -> cart boot fails (bad magic) at tick 0.
echo "-- [sabotage] cart_byte: served cart byte 0 flipped in memory"
sab_leg cart_byte
rc="$(cat "$OUT/cart_byte.rc")"
if grep -q "DIFF FUZZ SABOTAGE landed: served cart byte @0 0x4c -> 0xb3 (disk sha256=0c6058ae56a9099e served sha256=757bd8b76cdbc148)" "$OUT/cart_byte.log" \
    && [ "$rc" = "3" ] \
    && grep -q 'DIFF FUZZ MISMATCH run=r1_base40 seed=148 tick=0 check=cart_boot .*detail=cart did not boot: banner="lila_init failed: rc=-1 (bad magic)"' "$OUT/cart_byte.log"; then
  if check_json_common cart_byte cart_boot 0; then
    # Byte proof from the JSON: served sha differs from disk sha and equals the
    # flipped-buffer sha printed in the landed line.
    if python3 - "$OUT/cart_byte/mismatch_r1_base40.json" > "$OUT/cart_byte.byte.log" 2>&1 <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
cf = j["cartFile"]
assert cf["sha256"] == "0c6058ae56a9099ede7dc61f2b6dba80421d359ad0daeb3010223d6abbf9e5c1", cf
assert cf["servedSha256"] == "757bd8b76cdbc148" + cf["servedSha256"][16:], cf
assert cf["servedSha256"] != cf["sha256"], cf
print("BYTE_DIFF_OK disk=%s served=%s" % (cf["sha256"][:16], cf["servedSha256"][:16]))
PY
    then
      ok "SABOTAGE cart_byte landed: $(grep -m1 'DIFF FUZZ SABOTAGE landed' "$OUT/cart_byte.log"); KILLED rc=$rc $(grep -m1 'DIFF FUZZ MISMATCH run=' "$OUT/cart_byte.log" | cut -c1-140); $(cat "$OUT/cart_byte.check.log"); $(cat "$OUT/cart_byte.byte.log")"
    else
      bad "cart_byte served/disk sha proof failed: $(tail -3 "$OUT/cart_byte.byte.log" | tr '\n' ' ')"
    fi
  else
    bad "cart_byte sabotage mismatch JSON/screenshot assertions failed: $(tail -3 "$OUT/cart_byte.check.log" | tr '\n' ' ')"
  fi
else
  bad "cart_byte sabotage did not land/kill at tick 0 (rc=$rc): $(grep -E 'DIFF FUZZ (SABOTAGE|MISMATCH)' "$OUT/cart_byte.log" | head -2 | tr '\n' ' ' | cut -c1-300)"
fi

# cart_clock_origin: run r6_clock, cart initial clock origin +4 ms only.
echo "-- [sabotage] cart_clock_origin: cart clock origin +4 ms only (run r6_clock)"
sab_leg cart_clock_origin r6_clock
rc="$(cat "$OUT/cart_clock_origin.rc")"
if grep -q "DIFF FUZZ SABOTAGE landed: run=r6_clock cart clock origin 12345 -> 12349 ms (original keeps 12345)" "$OUT/cart_clock_origin.log" \
    && [ "$rc" = "3" ] \
    && grep -q 'DIFF FUZZ MISMATCH run=r6_clock seed=20261227 tick=0 check=pixel.canvasBlocks .*detail=block mean RGB maxDelta=4.650 overTolerance=43/576 tolerance=1.0' "$OUT/cart_clock_origin.log"; then
  if python3 - "$OUT/cart_clock_origin" "$PIN_SHA" > "$OUT/cart_clock_origin.check.log" 2>&1 <<'PY'
import json, os, sys
out, pin = sys.argv[1], sys.argv[2]
rec = json.load(open(os.path.join(out, "mismatch_r6_clock.json")))
ms = json.load(open(os.path.join(out, "mismatch_summary.json")))
assert rec["runId"] == "r6_clock" and rec["seed"] == 20261227, rec
assert rec["tick"] == 0 and rec["failedCheck"] == "pixel.canvasBlocks", rec
assert rec["sabotage"] == "cart_clock_origin", rec.get("sabotage")
assert rec["clock"]["originMs"] == 12345 and rec["clock"]["pattern"] == [16.666666666666668, 16.0, 17.0]
assert rec["sourceFile"]["sha256After"] == pin and rec["sourceFile"]["pinned"] == pin
for name in ("mismatch_r6_clock_original.png", "mismatch_r6_clock_cart.png"):
    p = os.path.join(out, name)
    assert os.path.exists(p) and os.path.getsize(p) > 100, (name, os.path.getsize(p) if os.path.exists(p) else None)
assert ms["totals"]["mismatches"] == 1 and rec.get("failures")
print("SAB_JSON_OK leg=cart_clock_origin tick=%d check=%s failures=%d" % (rec["tick"], rec["failedCheck"], len(rec["failures"])))
PY
  then
    ok "SABOTAGE cart_clock_origin landed: $(grep -m1 'DIFF FUZZ SABOTAGE landed' "$OUT/cart_clock_origin.log"); KILLED rc=$rc $(grep -m1 'DIFF FUZZ MISMATCH run=' "$OUT/cart_clock_origin.log" | cut -c1-160); $(cat "$OUT/cart_clock_origin.check.log")"
  else
    bad "cart_clock_origin mismatch JSON/screenshot assertions failed: $(tail -3 "$OUT/cart_clock_origin.check.log" | tr '\n' ' ')"
  fi
else
  bad "cart_clock_origin sabotage did not land/kill at tick 0 (rc=$rc): $(grep -E 'DIFF FUZZ (SABOTAGE|MISMATCH)' "$OUT/cart_clock_origin.log" | head -2 | tr '\n' ' ' | cut -c1-400)"
fi

# cart_pointer: run r7_pointer, cart-only sticky left pointerdown at tick 1.
echo "-- [sabotage] cart_pointer: cart-only sticky pointerdown at tick 1 (run r7_pointer)"
sab_leg cart_pointer r7_pointer
rc="$(cat "$OUT/cart_pointer.rc")"
if grep -q "DIFF FUZZ SABOTAGE landed: run=r7_pointer tick=1 cart-only sticky pointerdown target=c x=60 y=200 pointerId=99 pointerType=touch (original gets no pointer event at tick 1)" "$OUT/cart_pointer.log" \
    && [ "$rc" = "3" ] \
    && grep -q 'DIFF FUZZ MISMATCH run=r7_pointer seed=31337 tick=14 check=pixel.playerBodyBbox .*tolerance=2px' "$OUT/cart_pointer.log"; then
  if python3 - "$OUT/cart_pointer" "$PIN_SHA" > "$OUT/cart_pointer.check.log" 2>&1 <<'PY'
import json, os, sys
out, pin = sys.argv[1], sys.argv[2]
rec = json.load(open(os.path.join(out, "mismatch_r7_pointer.json")))
ms = json.load(open(os.path.join(out, "mismatch_summary.json")))
assert rec["runId"] == "r7_pointer" and rec["seed"] == 31337, rec
assert rec["tick"] == 14 and rec["failedCheck"] == "pixel.playerBodyBbox", rec
assert rec["sabotage"] == "cart_pointer", rec.get("sabotage")
assert rec["sourceFile"]["sha256After"] == pin and rec["sourceFile"]["pinned"] == pin
for name in ("mismatch_r7_pointer_original.png", "mismatch_r7_pointer_cart.png"):
    p = os.path.join(out, name)
    assert os.path.exists(p) and os.path.getsize(p) > 100, (name, os.path.getsize(p) if os.path.exists(p) else None)
assert ms["totals"]["mismatches"] == 1 and rec.get("failures")
print("SAB_JSON_OK leg=cart_pointer tick=%d check=%s failures=%d" % (rec["tick"], rec["failedCheck"], len(rec["failures"])))
PY
  then
    ok "SABOTAGE cart_pointer landed: $(grep -m1 'DIFF FUZZ SABOTAGE landed' "$OUT/cart_pointer.log"); KILLED rc=$rc $(grep -m1 'DIFF FUZZ MISMATCH run=' "$OUT/cart_pointer.log" | cut -c1-160); $(cat "$OUT/cart_pointer.check.log")"
  else
    bad "cart_pointer mismatch JSON/screenshot assertions failed: $(tail -3 "$OUT/cart_pointer.check.log" | tr '\n' ' ')"
  fi
else
  bad "cart_pointer sabotage did not land/kill at tick 14 (rc=$rc): $(grep -E 'DIFF FUZZ (SABOTAGE|MISMATCH)' "$OUT/cart_pointer.log" | head -2 | tr '\n' ' ' | cut -c1-400)"
fi

# cart_click: run r9_click, extra cart-only pauseBtn DOM click at tick 0.
echo "-- [sabotage] cart_click: cart-only pauseBtn DOM click at tick 0 (run r9_click)"
sab_leg cart_click r9_click
rc="$(cat "$OUT/cart_click.rc")"
if grep -q "DIFF FUZZ SABOTAGE landed: run=r9_click tick=0 cart-only DOM click pauseBtn (original clicks at tick 0: startBtn)" "$OUT/cart_click.log" \
    && [ "$rc" = "3" ] \
    && grep -q 'DIFF FUZZ MISMATCH run=r9_click seed=5150 tick=0 check=state_hash .*detail=canonical state hashes differ (speedVal: original="34" cart="0"; heartsAlive: original=3 cart=0)' "$OUT/cart_click.log"; then
  if python3 - "$OUT/cart_click" "$PIN_SHA" > "$OUT/cart_click.check.log" 2>&1 <<'PY'
import json, os, sys
out, pin = sys.argv[1], sys.argv[2]
rec = json.load(open(os.path.join(out, "mismatch_r9_click.json")))
ms = json.load(open(os.path.join(out, "mismatch_summary.json")))
assert rec["runId"] == "r9_click" and rec["seed"] == 5150, rec
assert rec["tick"] == 0 and rec["failedCheck"] == "state_hash", rec
assert rec["sabotage"] == "cart_click", rec.get("sabotage")
assert rec["sourceFile"]["sha256After"] == pin and rec["sourceFile"]["pinned"] == pin
for name in ("mismatch_r9_click_original.png", "mismatch_r9_click_cart.png"):
    p = os.path.join(out, name)
    assert os.path.exists(p) and os.path.getsize(p) > 100, (name, os.path.getsize(p) if os.path.exists(p) else None)
assert ms["totals"]["mismatches"] == 1 and rec.get("failures")
print("SAB_JSON_OK leg=cart_click tick=%d check=%s failures=%d" % (rec["tick"], rec["failedCheck"], len(rec["failures"])))
PY
  then
    ok "SABOTAGE cart_click landed: $(grep -m1 'DIFF FUZZ SABOTAGE landed' "$OUT/cart_click.log"); KILLED rc=$rc $(grep -m1 'DIFF FUZZ MISMATCH run=' "$OUT/cart_click.log" | cut -c1-160); $(cat "$OUT/cart_click.check.log")"
  else
    bad "cart_click mismatch JSON/screenshot assertions failed: $(tail -3 "$OUT/cart_click.check.log" | tr '\n' ' ')"
  fi
else
  bad "cart_click sabotage did not land/kill at tick 0 (rc=$rc): $(grep -E 'DIFF FUZZ (SABOTAGE|MISMATCH)' "$OUT/cart_click.log" | head -2 | tr '\n' ' ' | cut -c1-400)"
fi

# Final source pin check after every leg.
[ "$(sha256sum "$SRC" | cut -d' ' -f1)" = "$PIN_SHA" ] \
  && ok "original HTML sha256=$PIN_SHA unchanged after all sabotage legs" \
  || bad "original HTML sha changed during sabotage legs"

echo "== DIFF FUZZ GATE result: PASS $PASS  FAIL $FAIL =="
[ "$FAIL" -eq 0 ]

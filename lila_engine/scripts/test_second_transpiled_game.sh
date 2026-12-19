#!/usr/bin/env bash
# Slice 5 gate: second transpiled game (KESTREL RUN) + clean liblila_hal.
#
# Checks:
#   1. js_front (Acorn general frontend) transpiles the second cart source
#      (Map, Set, closures, pooled particles, Canvas2D, WebAudio,
#      liblila_sim.gridCircle/gridBox/astar) to LILA; LILA-SSA verifier before
#      lowering (bin+json) plus an anti-vacuous mutated native op check.
#   2. Temporary kestrel_domjs engine profile (restored on exit) builds the
#      runner, wasm and bridge from source; cart builds and runs 300 frames.
#      A deterministic 300-frame input movie drives the cart.
#   3. 4-tier bit-exact differential over 300 frames: Zig VM == WASM ==
#      C AOT == LLVM AOT end state hashes, sampled WASM chain, 4 KiB Merkle
#      root == full tree, Equal audio_hash/canvas counters across tiers.
#   4. HAL + rollback parity: WASM and native C call the 15-call liblila_hal
#      ABI; save@0 -> 60 -> load -> 60 == 60, step 61 differs; snapshot byte
#      corruption breaks parity (anti-vacuous). HAL submit/present/pull_audio
#      hashes are identical across C and WASM.
#   5. Visual: 300 PPM frames, no blank/white frames, every frame >= 4 colour
#      clusters, animation present. WAV: 300*735 samples, non-silent,
#      deterministic, identical across all four tiers.
#   6. Anti-vacuous sabotage legs, each asserted to have landed first:
#      source-mutation cart moves end hash + audio hash; PPM frame blanking is
#      caught by visual checker; WAV sample byte flip is caught by WAV checker.
#   7. Timing: median of 5 runs with min/max/spread (runner + WASM).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export HOME="${HOME:-/tmp}"
export TMPDIR="${TMPDIR:-/tmp}"
mkdir -p "$TMPDIR"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
ZIG="${ZIG:-$(command -v zig || echo "$HOME/.local/zig/zig")}"
OUT="$TMPDIR/lila_second_game_gate"
rm -rf "$OUT"; mkdir -p "$OUT"
SRC="$ROOT/demo/front/ts_kestrel_run.ts"
FRAMES=300
SAMPLE=30
MOVIE="$OUT/movie.txt"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS  %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$*" >&2; }
sha() { sha256sum "$1" | cut -c1-16; }

echo "== Slice 5 gate: second transpiled game (KESTREL RUN) + liblila_hal =="
if [ ! -x "$LILAC" ] || [ ! -x "$ZIG" ] || [ ! -s "$SRC" ]; then
    echo "missing tool or source: LILAC=$LILAC ZIG=$ZIG SRC=$SRC" >&2
    exit 2
fi

# Deterministic input movie: 300 frames. Bits: left=0, right=1, fire=4,
# touch active bit16, x bits17..23 (x/0.5), y bits24..30 (y/0.375).
python3 - "$MOVIE" <<'PY'
import sys
lines = []
for f in range(300):
    m = 0
    if f < 70: m |= 1 << 0
    elif f < 130: m |= 1 << 1
    elif f < 150: m |= 1 << 0
    if 40 <= f < 48 or 170 <= f < 178 or 250 <= f < 258: m |= 1 << 4
    if 180 <= f < 230:
        tx = 32 if f < 205 else 44
        m |= (1 << 16) | ((tx * 2) << 17) | (21 * 8 // 3) << 24
    if f == 299: m |= (1 << 4) | (1 << 0)
    lines.append("%08X" % m)
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
PY

# Required second-cart feature evidence (source-level, before transpilation).
missing=""
for pat in "new Map()" "new Set()" "=>" "particles" "liblila_dom_canvas" "liblila_dom_audio" "liblila_sim.gridCircle" "liblila_sim.gridBox" "liblila_sim.astar"; do
    grep -qF "$pat" "$SRC" || missing="$missing $pat"
done
if [ -z "$missing" ]; then
    ok "second cart uses Map, Set, closures, particles, Canvas2D, WebAudio, liblila_sim gridCircle/gridBox/astar ($(wc -l < "$SRC") lines, sha256 $(sha "$SRC"))"
else
    bad "second cart missing required feature(s):$missing"
fi

# ---------------------------------------------------------------------------
# 1. Transpile with js_front + LILA-SSA verifier before lowering
# ---------------------------------------------------------------------------
echo "-- [1] js_front -> LILA -> LILA-SSA verify"
LILA_CART="$OUT/kestrel_run.lila"
node --expose-internals scripts/js_front.mjs "$SRC" -o "$LILA_CART" --width 64 --height 48 --title "KESTREL RUN" \
    >"$OUT/js_front.log" 2>&1
jrc=$?
if [ "$jrc" -eq 0 ] && [ -s "$LILA_CART" ] && grep -q 'dom_js' "$LILA_CART" \
   && grep -q '__dom_state' "$LILA_CART" && grep -q '__dom_aux' "$LILA_CART"; then
    ok "js_front transpiled: $(basename "$LILA_CART") $(wc -c < "$LILA_CART") B ($(grep -oE '[0-9]+ functions' "$OUT/js_front.log" | head -1), $(grep -oE '[0-9]+ ro words' "$OUT/js_front.log" | head -1))"
else
    bad "js_front transpile failed (rc=$jrc)"; tail -6 "$OUT/js_front.log" >&2
fi

if [ -s "$LILA_CART" ]; then
    if "$LILAC" ssa "$LILA_CART" --format bin --out "$OUT/kestrel.ssa" >"$OUT/ssa_bin.log" 2>&1 \
       && "$LILAC" ssa --verify "$OUT/kestrel.ssa" >"$OUT/verify_bin.log" 2>&1 \
       && "$LILAC" ssa "$LILA_CART" --format json --out "$OUT/kestrel.json" >"$OUT/ssa_json.log" 2>&1 \
       && "$LILAC" ssa --verify "$OUT/kestrel.json" >"$OUT/verify_json.log" 2>&1; then
        ok "LILA-SSA lowered + verified before lowering (bin+json): $(grep -oE 'version [0-9]+, [0-9]+ fns, [0-9]+ blocks, [0-9]+ insts' "$OUT/verify_bin.log" | tail -1)"
    else
        bad "LILA-SSA verify failed"; tail -4 "$OUT/ssa_bin.log" "$OUT/verify_bin.log" "$OUT/verify_json.log" 2>/dev/null
    fi
    python3 - "$OUT/kestrel.json" "$OUT/kestrel_bad.json" >"$OUT/sab_ssa.log" 2>&1 <<'PY'
import hashlib, json, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes(); obj = json.loads(base)
hit = 0
for fn in obj["functions"]:
    for blk in fn["blocks"]:
        for ins in blk["insts"]:
            if ins.get("op") == "native" and ins.get("name") == "dom_canvas_fill_rect":
                ins["name"] = "dom_canvas_disable"; hit += 1; break
        if hit: break
    if hit: break
assert hit == 1, "native dom_canvas_fill_rect instruction not found"
txt = json.dumps(obj, separators=(",", ":")).encode()
assert txt != base, "mutation did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE native op dom_canvas_fill_rect -> dom_canvas_disable sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
    if [ $? -eq 0 ] && ! cmp -s "$OUT/kestrel.json" "$OUT/kestrel_bad.json"; then
        "$LILAC" ssa --verify "$OUT/kestrel_bad.json" >"$OUT/bad_native.log" 2>&1
        rc=$?
        if [ "$rc" -ne 0 ] && grep -q "E_SSA_UNKNOWN_BUILTIN" "$OUT/bad_native.log"; then
            ok "SSA anti-vacuous: $(cat "$OUT/sab_ssa.log"); rejected with E_SSA_UNKNOWN_BUILTIN"
        else
            bad "mutated native op was not rejected with E_SSA_UNKNOWN_BUILTIN (rc=$rc)"
        fi
    else
        bad "SSA native-op sabotage did not land"
    fi
fi

# ---------------------------------------------------------------------------
# 2. Temporary profile + runtime build + cart build + baseline
# ---------------------------------------------------------------------------
echo "-- [2] engine profile + js_front cart build + baseline"
ORIG_CFG="$ROOT/runtime/src/engine_config.zig"
cp "$ORIG_CFG" "$OUT/engine_config.orig.zig"
restore_cfg() { cp "$OUT/engine_config.orig.zig" "$ORIG_CFG" 2>/dev/null || true; }
trap restore_cfg EXIT
(
    source "$ROOT/scripts/engine_profiles.sh"
    load_profile custom
    apply_override mem_mb=4
    apply_override max_fns=256
    apply_override max_instr=65536
    apply_override max_pool=65535
    engine_write_config kestrel_domjs "$ORIG_CFG"
) >"$OUT/profile.log" 2>&1
if grep -q 'PROFILE_NAME: \[\]const u8 = "kestrel_domjs"' "$ORIG_CFG"; then
    ok "temporary profile kestrel_domjs (mem_mb=4 max_fns=256 max_instr=65536 max_pool=65535; restored on exit)"
else
    bad "temporary profile not written"; tail -4 "$OUT/profile.log" >&2
fi
RUNNER="$OUT/runner"
WASM="$OUT/lila.wasm"
( cd "$ROOT/runtime" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$RUNNER" ) >"$OUT/build_runner.log" 2>&1 &
b1=$!
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$WASM" ) >"$OUT/build_wasm.log" 2>&1 &
b2=$!
wait $b1; r1=$?; wait $b2; r2=$?
if [ "$r1" -eq 0 ] && [ "$r2" -eq 0 ] && [ -x "$RUNNER" ] && [ -s "$WASM" ]; then
    ok "runtime builds: runner $(stat -c%s "$RUNNER") B, wasm $(stat -c%s "$WASM") B"
else
    bad "runtime build failed (runner=$r1 wasm=$r2)"; tail -4 "$OUT/build_runner.log" "$OUT/build_wasm.log" >&2
fi

CART="$OUT/kestrel_run.libyte"
if [ -s "$LILA_CART" ] && "$LILAC" build "$LILA_CART" -o "$CART" >"$OUT/build.log" 2>&1 && [ -s "$CART" ]; then
    ok "lilac build: $(basename "$CART") $(wc -c < "$CART") B ($(grep -oE '[0-9]+ instr code' "$OUT/build.log" | head -1)), sha256 $(sha "$CART")"
else
    bad "lilac build failed"; tail -6 "$OUT/build.log" 2>&1
fi

native_end=""; base_audio=""
if [ -s "$CART" ] && [ -x "$RUNNER" ]; then
    ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$FRAMES" --movie "$MOVIE" --state-hash-abi --probe ) >"$OUT/runner_probe.log" 2>&1
    rrc=$?
    native_end=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/runner_probe.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    base_audio=$(grep -oE 'audio_hash=[0-9A-F]+' "$OUT/runner_probe.log" | tail -1 | cut -d= -f2)
    if [ "$rrc" -eq 0 ] && [ -n "$native_end" ] && [ -n "$base_audio" ] && [ "$base_audio" != "0000000000000000" ] \
       && grep -q 'js: error=0' "$OUT/runner_probe.log" && grep -q "frames_presented=$FRAMES" "$OUT/runner_probe.log"; then
        ok "Zig VM baseline: end hash=$native_end audio_hash=$base_audio js error=0 frames_presented=$FRAMES"
    else
        bad "Zig VM baseline failed (rc=$rrc end=$native_end audio=$base_audio)"; tail -6 "$OUT/runner_probe.log" >&2
    fi
fi

# ---------------------------------------------------------------------------
# 3. 4-tier differential over 300 frames (same movie)
# ---------------------------------------------------------------------------
echo "-- [3] 4-tier differential over $FRAMES frames (Zig VM + WASM + C/LLVM AOT)"
if [ -s "$CART" ] && [ -x "$RUNNER" ] && [ -s "$WASM" ]; then
    probe=$(grep -E '^simroot: ' "$OUT/runner_probe.log" | tail -1)
    echo "  PROBE $probe"
    root_tree=$(echo "$probe" | grep -oE 'tree=[0-9A-F]+' | cut -d= -f2)
    root_full=$(echo "$probe" | grep -oE 'full=[0-9A-F]+' | cut -d= -f2)
    root_win=$(echo "$probe" | grep -oE 'windows=[0-9]+' | cut -d= -f2)
    echo "$probe" | grep -q 'tree_eq_full=true' && [ -n "$root_tree" ] && [ "$root_tree" = "$root_full" ] \
        && ok "4 KiB Merkle root: tree == full == 0x$root_tree over windows=${root_win:-?}" \
        || bad "4 KiB Merkle root mismatch or missing tree_eq_full=true"
    [ "${root_win:-0}" -ge 300 ] 2>/dev/null \
        && ok "Merkle windows ${root_win} >= 300" \
        || bad "Merkle window count too small: ${root_win:-none}"

    LILA_WASM="$WASM" node scripts/wasm_diff.mjs "$CART" "$FRAMES" "$SAMPLE" --movie "$MOVIE" >"$OUT/wasm.log" 2>&1
    wrc=$?
    wasm_end=$(grep -oE "^END [^ ]+ frames=$FRAMES hash=0x[0-9A-F]+" "$OUT/wasm.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    if [ "$wrc" -eq 0 ] && [ -n "$wasm_end" ]; then
        [ "$wasm_end" = "$native_end" ] \
            && ok "WASM guest end hash = $wasm_end (bit-identical to Zig VM)" \
            || bad "WASM end hash $wasm_end != Zig VM $native_end"
    else
        bad "WASM guest run failed (rc=$wrc)"; tail -4 "$OUT/wasm.log" >&2
    fi

    native_abi_at() {
        ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$1" --movie "$MOVIE" --state-hash-abi 2>&1 ) \
            | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | tail -1
    }
    samples_ok=0; samples_bad=0; sample_bad_msg=""
    for ((k = SAMPLE; k <= FRAMES; k += SAMPLE)); do
        w=$(grep -oE "^CHAIN [^ ]+ $k 0x[0-9A-F]+" "$OUT/wasm.log" | grep -oE '0x[0-9A-F]+' | tail -1)
        n=$(native_abi_at "$k")
        if [ -n "$w" ] && [ "$w" = "$n" ]; then samples_ok=$((samples_ok+1)); else samples_bad=$((samples_bad+1)); sample_bad_msg="frame $k native=$n wasm=$w"; fi
    done
    if [ "$samples_ok" -eq $((FRAMES / SAMPLE)) ] && [ "$samples_bad" -eq 0 ]; then
        ok "state-hash chain parity: $samples_ok/$((FRAMES / SAMPLE)) sampled frames (every $SAMPLE) native == wasm"
    else
        bad "state-hash chain mismatch: $samples_bad bad ($sample_bad_msg)"
    fi

    LILA_WASM="$WASM" node scripts/wasm_dom_aux.mjs "$CART" "$FRAMES" "$MOVIE" --wav "$OUT/wav.wasm.wav" >"$OUT/wasm_aux.log" 2>&1
    wxrc=$?
    if [ "$wxrc" -eq 0 ] && grep -q '^WASM_AUX found=1 ' "$OUT/wasm_aux.log"; then
        echo "  WASM_AUX $(grep '^WASM_AUX ' "$OUT/wasm_aux.log" | tail -1)"
    else
        bad "WASM dom aux probe failed (rc=$wxrc)"; tail -3 "$OUT/wasm_aux.log" >&2
    fi

    LILA_DIFF_MOVIE="$MOVIE" LILA_DIFF_DOM_AUDIO=1 LILA_DIFF_WAV_BASE="$OUT/wav" \
        bash scripts/run_diff.sh "$LILA_CART" "$FRAMES" >"$OUT/run_diff.log" 2>&1
    drc=$?
    if [ "$drc" -eq 0 ] && grep -qE 'C:OK.*LLVM:OK' "$OUT/run_diff.log" \
       && grep -qE 'PASS 1.*FAIL 0' "$OUT/run_diff.log"; then
        ok "AOT differential: C:OK LLVM:OK over $FRAMES frames (interp == C == LLVM, PASS 1 FAIL 0, same movie)"
    else
        bad "run_diff.sh failed (rc=$drc)"; tail -8 "$OUT/run_diff.log" >&2
    fi
    aot_n="kestrel_run"; aot_work="$TMPDIR/aotdiff"
    C_LOG="$aot_work/$aot_n.c/run.log"; LL_LOG="$aot_work/$aot_n.ll/run.log"
    for tier in c ll; do
        rlog=$( [ "$tier" = c ] && echo "$C_LOG" || echo "$LL_LOG" )
        fin=$(grep -E '^FINAL abi ' "$rlog" 2>/dev/null | tail -1)
        ai_h=$(echo "$fin" | sed -nE 's/.*interp=([0-9A-Fa-f]+).*/\1/p' | tr 'a-f' 'A-F')
        aot_h=$(echo "$fin" | sed -nE 's/.*aot=([0-9A-Fa-f]+).*/\1/p' | tr 'a-f' 'A-F')
        if [ -n "$aot_h" ] && [ "0x$aot_h" = "$native_end" ] && [ "0x$ai_h" = "$native_end" ]; then
            ok "AOT $tier final ABI hash = 0x$aot_h (interp 0x$ai_h; bit-identical to Zig VM / WASM)"
        else
            bad "AOT $tier final hash interp='${ai_h:-missing}' aot='${aot_h:-missing}' != Zig VM $native_end"
        fi
    done
    if [ -s "$C_LOG" ] && [ -s "$LL_LOG" ] && [ -s "$OUT/wasm_aux.log" ]; then
        python3 - "$OUT/runner_probe.log" "$OUT/wasm_aux.log" "$C_LOG" "$LL_LOG" "$native_end" >"$OUT/tiers.log" 2>&1 <<'PY'
import re, sys
rp, wp, cp, lp, native_end = sys.argv[1:6]
def parse_z(p):
    t = open(p, errors="replace").read()
    m = re.search(r"^domaux: (.*)$", t, re.M)
    assert m, "domaux probe line missing in runner log"
    d = dict(re.findall(r"(\w+)=([^\s]+)", m.group(1)))
    d["hash"] = native_end.lstrip("0x").upper()
    return d
def parse_w(p):
    t = open(p, errors="replace").read()
    m = re.search(r"^WASM_AUX (.*)$", t, re.M)
    assert m and "found=1" in m.group(1), "WASM_AUX found=1 missing"
    return dict(re.findall(r"(\w+)=([^\s]+)", m.group(1)))
def parse_c(p):
    t = open(p, errors="replace").read()
    m = re.search(r"^DOM_AUDIO pass=aot (.*)$", t, re.M)
    assert m and "found=1" in m.group(1), "DOM_AUDIO found=1 missing in %s" % p
    return dict(re.findall(r"(\w+)=([^\s]+)", m.group(1)))
z = parse_z(rp); w = parse_w(wp); c = parse_c(cp); l = parse_c(lp)
assert w["hash"] == z["hash"], "WASM hash != Zig"
fields = ["audio_hash", "canvas_frame", "quads", "grads", "polls", "touch_starts", "touch_moves", "touch_ends", "key_down", "key_press", "touch_phase"]
def norm(d, k):
    v = d[k]
    if k in ("key_down", "key_press"):
        return "%08X" % int(v, 16)
    if k == "audio_hash":
        return v.upper()
    return str(int(float(v)))
vals = {k: {"zig": norm(z, k), "wasm": norm(w, k), "c": norm(c, k), "llvm": norm(l, k)} for k in fields}
eq = 0
for k in fields:
    v = vals[k]
    if len(set(v.values())) == 1:
        eq += 1
        print("TIER_FIELD %s=%s all_equal=1" % (k, v["zig"]))
    else:
        print("TIER_FIELD %s MISMATCH %s" % (k, v))
assert eq == len(fields), "tier field mismatch"
assert z["audio_hash"].upper() == z["audio_hash"].upper()
print("TIERS_AUX_OK fields=%d" % eq)
PY
        if [ $? -eq 0 ] && grep -q '^TIERS_AUX_OK ' "$OUT/tiers.log"; then
            while IFS= read -r line; do
                case "$line" in TIER_FIELD\ *all_equal=1) ok "tier field: ${line#TIER_FIELD }" ;; esac
            done < "$OUT/tiers.log"
            ok "4-tier auxiliary state equality: $(grep '^TIERS_AUX_OK ' "$OUT/tiers.log")"
        else
            bad "4-tier auxiliary equality failed"; tail -8 "$OUT/tiers.log" >&2
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 4. HAL + rollback parity (WASM + native C ABI)
# ---------------------------------------------------------------------------
echo "-- [4] HAL ABI + rollback parity (WASM + native C)"
wasm_rb_log=""
if [ -s "$CART" ] && [ -s "$WASM" ]; then
    cat > "$OUT/rollback.mjs" <<'MJS'
import fs from "node:fs";
const [wasmPath, cart, sabotageArg] = process.argv.slice(2);
const sabotage = sabotageArg === "--sabotage";
const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
if (ex.lila_hal_init(ptr, blob.length) !== 0) { console.error("hal init failed"); process.exit(2); }
const need = ex.lila_hal_snapshot_size();
const scratch = (ex.memory.buffer.byteLength + 15) & ~15;
const pages = Math.ceil((need + 64 + 12288 + 16384 + 32768) / 65536);
ex.memory.grow(pages);
let u8 = new Uint8Array(ex.memory.buffer);
if (ex.lila_hal_snapshot_save(scratch, need) !== 0) { console.error("hal save failed"); process.exit(2); }
const snap = u8.slice(scratch, scratch + need);
const fnv = (bytes) => { let h = 14695981039346656037n; for (const b of bytes) { h ^= BigInt(b); h = (h * 1099511628211n) & 0xFFFFFFFFFFFFFFFFn; } return h.toString(16).toUpperCase().padStart(16, "0"); };
const snapHash = fnv(snap);
if (sabotage) {
  snap[44 + 0x28] ^= 0x01;
  const after = fnv(snap);
  if (after === snapHash) { console.error("window sabotage did not land"); process.exit(2); }
  console.log(`SABOTAGE wasm snapshot byte @44+0x28 flipped (${snap.length} bytes) ${snapHash} -> ${after}`);
}
const hashAt = (f) => BigInt.asUintN(64, BigInt(ex.lila_hal_state_hash(f))).toString(16).toUpperCase().padStart(16, "0");
for (let i = 0; i < 60; i++) ex.lila_hal_step_tick();
const h60a = hashAt(60);
u8 = new Uint8Array(ex.memory.buffer);
u8.set(snap, scratch);
if (ex.lila_hal_snapshot_load(scratch, need) < 0) { console.error("hal load failed"); process.exit(2); }
for (let i = 0; i < 60; i++) ex.lila_hal_step_tick();
const h60b = hashAt(60);
u8.set(snap, scratch);
if (ex.lila_hal_snapshot_load(scratch, need) < 0) { console.error("hal reload failed"); process.exit(2); }
for (let i = 0; i < 61; i++) ex.lila_hal_step_tick();
const h61 = hashAt(61);
if (sabotage) {
  if (h60a !== h60b) { console.log(`lila_hal: wasm_snapshot_sabotage_detected=1 h60a=0x${h60a} h60b=0x${h60b}`); process.exit(0); }
  console.error("HAL rollback sabotage did NOT change the 60-frame hash"); process.exit(1);
}
if (h60a !== h60b) { console.error(`WASM HAL parity FAIL 60a=${h60a} 60b=${h60b}`); process.exit(1); }
if (h61 === h60a) { console.error("anti-vacuous FAIL: 61 == 60"); process.exit(1); }
// HAL smoke: all 5 presentation calls + spatial voice/pull_audio.
const halOff = (scratch + need + 63) & ~15;
const dv = new DataView(ex.memory.buffer);
const w32 = (o, v) => dv.setInt32(halOff + o, v, true);
const u32 = (o, v) => dv.setUint32(halOff + o, v, true);
// meshlet: 3 Q8.8 verts + rgba (28 B)
w32(0, 8*256); w32(4, 8*256); w32(8, 24*256); w32(12, 8*256); w32(16, 16*256); w32(20, 24*256); u32(24, 0xFF33CC66);
const r_mesh = ex.lila_hal_submit_meshlets(halOff, 1);
const r_an = ex.lila_hal_submit_analytic(0, 4*256, 4*256, 20*256, 16*256, 0x99FFCC33);
// 2D quad 20 B
w32(32, 2*256); w32(36, 30*256); w32(40, 20*256); w32(44, 6*256); u32(48, 0xCCFF00AA);
const r_quad = ex.lila_hal_submit_2d_quads(halOff + 32, 1);
// HUD glyph 20 B: 'A' scale 2
w32(64, 10*256); w32(68, 12*256); u32(72, 65); u32(76, 2); u32(80, 0xFFFFFFFF);
const r_glyph = ex.lila_hal_submit_hud_glyphs(halOff + 64, 1);
const outOff = halOff + 128;
const r_present = ex.lila_hal_present_rgba(outOff, 12288);
const pixelHash = fnv(new Uint8Array(ex.memory.buffer, outOff, 12288));
const r_voice = ex.lila_hal_play_spatial_voice(0, 0, 0, 0, 256, 0, 440, 735);
const audioOff = halOff + 128 + 12288;
const r_audio = ex.lila_hal_pull_audio(audioOff, 735);
const audioBytes = new Uint8Array(ex.memory.buffer, audioOff, 735 * 2);
const audioHash = fnv(audioBytes);
let peak = 0;
for (let i = 0; i < 735; i++) { const s = Math.abs(dv.getInt16(audioOff + i * 2, true)); if (s > peak) peak = s; }
const ver = ex.lila_hal_version();
const inp = ex.lila_hal_read_input() >>> 0;
if (r_mesh !== 1 || r_an !== 1 || r_quad !== 3 || r_glyph !== 4 || r_present !== 12288 || r_voice !== 0 || r_audio !== 735 || peak === 0) {
  console.error(`HAL smoke return mismatch mesh=${r_mesh} an=${r_an} quad=${r_quad} glyph=${r_glyph} present=${r_present} voice=${r_voice} audio=${r_audio} peak=${peak}`);
  process.exit(1);
}
console.log(`lila_hal: wasm_rollback_parity=1 snap_bytes=${need} save0_step60=0x${h60a} reload_step60=0x${h60b} step61=0x${h61} step61_differs=1 HAL version=${ver} input=${inp} present=${r_present} pixel_hash=${pixelHash} audio=${r_audio} audio_hash=${audioHash} peak=${peak}`);
MJS
    if node "$OUT/rollback.mjs" "$WASM" "$CART" >"$OUT/rollback_wasm.log" 2>&1; then
        wasm_rb_log=$(cat "$OUT/rollback_wasm.log")
        ok "WASM HAL rollback: $(grep -oE 'wasm_rollback_parity=1.*' "$OUT/rollback_wasm.log" | head -c 220)"
        ok "WASM HAL smoke: $(grep -oE 'HAL version=.*' "$OUT/rollback_wasm.log")"
    else
        bad "WASM HAL rollback/smoke failed"; tail -5 "$OUT/rollback_wasm.log" >&2
    fi
    if node "$OUT/rollback.mjs" "$WASM" "$CART" --sabotage >"$OUT/rollback_wasm_sab.log" 2>&1 \
       && grep -q 'wasm_snapshot_sabotage_detected=1' "$OUT/rollback_wasm_sab.log" \
       && grep -q '^SABOTAGE wasm snapshot' "$OUT/rollback_wasm_sab.log"; then
        ok "rollback anti-vacuous: $(grep '^SABOTAGE' "$OUT/rollback_wasm_sab.log"); parity mismatch detected"
    else
        bad "WASM rollback sabotage did not break parity"; tail -3 "$OUT/rollback_wasm_sab.log" >&2
    fi
fi

if [ -s "$TMPDIR/liblila_c.so" ] && command -v gcc >/dev/null 2>&1; then
    cat > "$OUT/native_rollback.c" <<'C'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int32_t lila_hal_init(const uint8_t *blob, uintptr_t len);
int32_t lila_hal_version(void);
int32_t lila_hal_submit_meshlets(const uint8_t *records, uint32_t count);
int32_t lila_hal_submit_analytic(int32_t kind, int32_t a, int32_t b, int32_t c, int32_t d, uint32_t rgba);
int32_t lila_hal_submit_hud_glyphs(const uint8_t *records, uint32_t count);
int32_t lila_hal_submit_2d_quads(const uint8_t *records, uint32_t count);
int32_t lila_hal_present_rgba(uint8_t *out, uint32_t out_len);
int32_t lila_hal_play_spatial_voice(int32_t sx, int32_t sz, int32_t lx, int32_t lz, int32_t g, int32_t w, int32_t f, int32_t ms);
int32_t lila_hal_pull_audio(int16_t *dst, uint32_t samples);
uint32_t lila_hal_read_input(void);
int32_t lila_hal_step_tick(void);
uint64_t lila_hal_state_hash(uint32_t frame);
uintptr_t lila_hal_snapshot_size(void);
int32_t lila_hal_snapshot_save(uint8_t *dst, uintptr_t len);
int32_t lila_hal_snapshot_load(const uint8_t *src, uintptr_t len);
static uint64_t fnv(const uint8_t *b, size_t n) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 1099511628211ULL; }
    return h;
}
static void w32(uint8_t *b, int off, int32_t v) { memcpy(b + off, &v, 4); }
static void u32(uint8_t *b, int off, uint32_t v) { memcpy(b + off, &v, 4); }
int main(int argc, char **argv) {
    if (argc < 2) return 2;
    int sabotage = argc > 2 && strcmp(argv[2], "--sabotage") == 0;
    FILE *f = fopen(argv[1], "rb");
    if (!f) return 2;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *blob = malloc((size_t)n);
    if (!blob || fread(blob, 1, (size_t)n, f) != (size_t)n) return 2;
    fclose(f);
    if (lila_hal_init(blob, (uintptr_t)n) != 0) return 2;
    size_t need = lila_hal_snapshot_size();
    uint8_t *snap = malloc(need);
    if (!snap || lila_hal_snapshot_save(snap, need) != 0) return 2;
    uint64_t before = fnv(snap, need);
    if (sabotage) {
        snap[44 + 0x28] ^= 0x01;
        uint64_t after = fnv(snap, need);
        if (before == after) return 2;
        printf("SABOTAGE native snapshot byte @44+0x28 flipped (%zu bytes) %016llX -> %016llX\n",
               need, (unsigned long long)before, (unsigned long long)after);
    }
    for (int i = 0; i < 60; i++) lila_hal_step_tick();
    uint64_t h60a = lila_hal_state_hash(60);
    if (lila_hal_snapshot_load(snap, need) < 0) return 2;
    for (int i = 0; i < 60; i++) lila_hal_step_tick();
    uint64_t h60b = lila_hal_state_hash(60);
    if (lila_hal_snapshot_load(snap, need) < 0) return 2;
    for (int i = 0; i < 61; i++) lila_hal_step_tick();
    uint64_t h61 = lila_hal_state_hash(61);
    if (sabotage) {
        if (h60a != h60b) {
            printf("lila_hal: native_snapshot_sabotage_detected=1 h60a=0x%016llX h60b=0x%016llX\n",
                   (unsigned long long)h60a, (unsigned long long)h60b);
            return 0;
        }
        fprintf(stderr, "native HAL rollback sabotage did NOT change the 60-frame hash\n");
        return 1;
    }
    if (h60a != h60b) { fprintf(stderr, "native HAL parity FAIL\n"); return 1; }
    if (h61 == h60a) { fprintf(stderr, "native anti-vacuous FAIL: 61 == 60\n"); return 1; }
    uint8_t rec[128]; memset(rec, 0, sizeof rec);
    int32_t r_mesh, r_an, r_quad, r_glyph;
    w32(rec, 0, 8*256); w32(rec, 4, 8*256); w32(rec, 8, 24*256); w32(rec, 12, 8*256); w32(rec, 16, 16*256); w32(rec, 20, 24*256); u32(rec, 24, 0xFF33CC66);
    r_mesh = lila_hal_submit_meshlets(rec, 1);
    r_an = lila_hal_submit_analytic(0, 4*256, 4*256, 20*256, 16*256, 0x99FFCC33);
    w32(rec, 32, 2*256); w32(rec, 36, 30*256); w32(rec, 40, 20*256); w32(rec, 44, 6*256); u32(rec, 48, 0xCCFF00AA);
    r_quad = lila_hal_submit_2d_quads(rec + 32, 1);
    w32(rec, 64, 10*256); w32(rec, 68, 12*256); u32(rec, 72, 65); u32(rec, 76, 2); u32(rec, 80, 0xFFFFFFFF);
    r_glyph = lila_hal_submit_hud_glyphs(rec + 64, 1);
    uint8_t *out = malloc(12288);
    if (!out) return 2;
    int32_t r_present = lila_hal_present_rgba(out, 12288);
    uint64_t pixel_hash = fnv(out, 12288);
    int32_t r_voice = lila_hal_play_spatial_voice(0, 0, 0, 0, 256, 0, 440, 735);
    int16_t pcm[735];
    int32_t r_audio = lila_hal_pull_audio(pcm, 735);
    uint64_t audio_hash = fnv((const uint8_t *)pcm, sizeof pcm);
    int peak = 0;
    for (int i = 0; i < 735; i++) { int s = pcm[i] < 0 ? -pcm[i] : pcm[i]; if (s > peak) peak = s; }
    int32_t ver = lila_hal_version();
    uint32_t inp = lila_hal_read_input();
    if (r_mesh != 1 || r_an != 1 || r_quad != 3 || r_glyph != 4 || r_present != 12288 || r_voice != 0 || r_audio != 735 || peak == 0) {
        fprintf(stderr, "native HAL smoke return mismatch mesh=%d an=%d quad=%d glyph=%d present=%d voice=%d audio=%d peak=%d\n",
                r_mesh, r_an, r_quad, r_glyph, r_present, r_voice, r_audio, peak);
        return 1;
    }
    printf("lila_hal: native_rollback_parity=1 snap_bytes=%zu save0_step60=0x%016llX reload_step60=0x%016llX step61=0x%016llX step61_differs=1 HAL version=%d input=%u present=%d pixel_hash=%016llX audio=%d audio_hash=%016llX peak=%d\n",
           need, (unsigned long long)h60a, (unsigned long long)h60b, (unsigned long long)h61,
           ver, inp, r_present, (unsigned long long)pixel_hash, r_audio, (unsigned long long)audio_hash, peak);
    return 0;
}
C
    if gcc -O2 "$OUT/native_rollback.c" -o "$OUT/native_rollback" \
         -L"$TMPDIR" -llila_c -Wl,-rpath,"$TMPDIR" >"$OUT/native_rb_build.log" 2>&1; then
        if "$OUT/native_rollback" "$CART" >"$OUT/rollback_native.log" 2>&1; then
            nat_rb=$(cat "$OUT/rollback_native.log")
            ok "native C HAL rollback: $(echo "$nat_rb" | grep -oE 'native_rollback_parity=1.*' | head -c 220)"
            n_pix=$(echo "$nat_rb" | grep -oE 'pixel_hash=[0-9A-F]+' | cut -d= -f2)
            n_aud=$(echo "$nat_rb" | grep -oE 'audio_hash=[0-9A-F]+' | cut -d= -f2)
            w_pix=$(echo "$wasm_rb_log" | grep -oE 'pixel_hash=[0-9A-F]+' | cut -d= -f2)
            w_aud=$(echo "$wasm_rb_log" | grep -oE 'audio_hash=[0-9A-F]+' | cut -d= -f2)
            if [ -n "$w_pix" ] && [ -n "$n_pix" ] && [ "$w_pix" = "$n_pix" ] && [ "$w_aud" = "$n_aud" ]; then
                ok "HAL C/WASM presentation+audio identical: pixel_hash=$n_pix audio_hash=$n_aud"
            else
                bad "HAL C/WASM presentation/audio mismatch: wasm=pix:$w_pix aud:$w_aud native=pix:$n_pix aud:$n_aud"
            fi
            w60=$(echo "$wasm_rb_log" | grep -oE 'save0_step60=0x[0-9A-F]+' | cut -d= -f2)
            n60=$(echo "$nat_rb" | grep -oE 'save0_step60=0x[0-9A-F]+' | cut -d= -f2)
            w61=$(echo "$wasm_rb_log" | grep -oE 'step61=0x[0-9A-F]+' | cut -d= -f2)
            n61=$(echo "$nat_rb" | grep -oE 'step61=0x[0-9A-F]+' | cut -d= -f2)
            if [ -n "$w60" ] && [ "$w60" = "$n60" ] && [ "$w61" = "$n61" ]; then
                ok "HAL rollback hashes agree across WASM and native: step60=$n60 step61=$n61"
            else
                bad "HAL rollback hashes differ: wasm=$w60/$w61 native=$n60/$n61"
            fi
        else
            bad "native C HAL rollback failed"; tail -4 "$OUT/rollback_native.log" >&2
        fi
        if "$OUT/native_rollback" "$CART" --sabotage >"$OUT/rollback_native_sab.log" 2>&1 \
           && grep -q 'native_snapshot_sabotage_detected=1' "$OUT/rollback_native_sab.log" \
           && grep -q '^SABOTAGE native snapshot' "$OUT/rollback_native_sab.log"; then
            ok "native rollback anti-vacuous: $(grep '^SABOTAGE' "$OUT/rollback_native_sab.log"); parity mismatch detected"
        else
            bad "native rollback sabotage did not break parity"; tail -3 "$OUT/rollback_native_sab.log" >&2
        fi
    else
        bad "native rollback harness build failed"; tail -4 "$OUT/native_rb_build.log" >&2
    fi
else
    bad "liblila_c.so not found in $TMPDIR; skipping native HAL rollback"
fi

# ---------------------------------------------------------------------------
# 5. Visual frames + WAV determinism (4 tiers)
# ---------------------------------------------------------------------------
echo "-- [5] visual frames (300 PPMs) + WAV determinism (4 tiers)"
cat > "$OUT/visual_check.py" <<'PY'
import pathlib, sys
d = pathlib.Path(sys.argv[1]); frames = int(sys.argv[2])
files = sorted(d.glob("dom_f*.ppm"))
errs = []
if len(files) != frames:
    errs.append("files=%d!=%d" % (len(files), frames))
W, H = 64, 48
hdr = ("P6\n%d %d\n255\n" % (W, H)).encode()
min_clusters = 9999; max_clusters = 0; blank = 0; white = 0
prev = None; changed = 0; total_clusters = 0
for p in files:
    raw = p.read_bytes()
    if not raw.startswith(hdr) or len(raw) != len(hdr) + W * H * 3:
        errs.append("%s:bad%zd" % (p.name, len(raw))); continue
    pix = raw[len(hdr):]
    cols = set()
    bright = 0
    for i in range(0, len(pix), 3):
        r, g, b = pix[i], pix[i+1], pix[i+2]
        cols.add((r >> 4, g >> 4, b >> 4))
        if r > 240 and g > 240 and b > 240: bright += 1
    nc = len(cols)
    min_clusters = min(min_clusters, nc); max_clusters = max(max_clusters, nc); total_clusters += nc
    if nc < 4: blank += 1
    if bright > W * H * 0.95: white += 1
    if prev is not None and pix != prev: changed += 1
    prev = pix
if blank: errs.append("blank=%d" % blank)
if white: errs.append("white=%d" % white)
if changed == 0: errs.append("no_animation")
if errs:
    print("bad_cells=%d frames=%d errs=%s" % (blank, len(files), ",".join(errs[:6])))
    sys.exit(1)
print("frames=%d min_clusters=%d max_clusters=%d avg_clusters=%.1f blank=0 white=0 animated_changes=%d" % (
    len(files), min_clusters, max_clusters, total_clusters / max(1, len(files)), changed))
PY
if [ -s "$CART" ] && [ -x "$RUNNER" ]; then
    rm -rf "$OUT/frames"; mkdir -p "$OUT/frames"
    ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$FRAMES" --movie "$MOVIE" --ppm-dir "$OUT/frames" ) >"$OUT/ppm.log" 2>&1
    prc=$?
    if [ "$prc" -eq 0 ]; then
        python3 "$OUT/visual_check.py" "$OUT/frames" "$FRAMES" >"$OUT/visual.log" 2>&1
        vrc=$?
        if [ "$vrc" -eq 0 ]; then ok "visual: $(cat "$OUT/visual.log")"; else bad "visual check failed: $(cat "$OUT/visual.log")"; fi
    else
        bad "PPM capture failed (rc=$prc)"; tail -4 "$OUT/ppm.log" >&2
    fi
fi

cat > "$OUT/wav_check.py" <<'PY'
import math, pathlib, struct, sys
wav = pathlib.Path(sys.argv[1]); frames = int(sys.argv[2]); expected = sys.argv[3].upper()
d = wav.read_bytes()
n = frames * 735
errs = []
if len(d) < 44: errs.append("short")
else:
    riff, riff_sz = d[0:4], struct.unpack_from("<I", d, 4)[0]
    fmt_sz, fmt, ch, sr, br, align, bits = struct.unpack_from("<IHHIIHH", d, 16)
    data_tag, data_sz = d[36:40], struct.unpack_from("<I", d, 40)[0]
    if riff != b"RIFF": errs.append("riff")
    if d[8:16] != b"WAVEfmt ": errs.append("wavefmt")
    if fmt_sz != 16 or fmt != 1 or ch != 1 or sr != 44100 or br != 88200 or align != 2 or bits != 16: errs.append("fmt")
    if data_tag != b"data": errs.append("data")
    if riff_sz != 36 + n * 2 or data_sz != n * 2 or len(d) != 44 + n * 2: errs.append("size")
pcm = struct.unpack_from("<%dh" % n, d, 44) if len(d) == 44 + n * 2 else ()
h = 14695981039346656037
for s in pcm:
    h ^= s & 0xFFFF
    h = (h * 1099511628211) & 0xFFFFFFFFFFFFFFFF
fnv = "%016X" % h
if pcm:
    peak_i = max(abs(x) for x in pcm)
    rms = math.sqrt(sum(float(x) * x for x in pcm) / len(pcm)) / 32768.0
    nz = sum(1 for x in pcm if x != 0)
    peak = peak_i / 32768.0
else:
    peak_i = 0; rms = 0.0; nz = 0; peak = 0.0
non_silent = peak > 0.001 and rms > 1e-5 and nz > n // 10 and len(pcm) == n
match = (fnv == expected) and len(pcm) == n
hdr_ok = len(errs) == 0
ok = hdr_ok and non_silent and match
print("WAV_CHECK file=%s frames=%d samples=%d got=%d size=%d rms=%.6f peak=%.6f nonzero=%d fnv=%s expected=%s match=%d header=%s non_silent=%d ok=%d" % (
    wav.name, frames, n, len(pcm), len(d), rms, peak, nz, fnv, expected, 1 if match else 0,
    "ok" if hdr_ok else "bad:" + ",".join(errs), 1 if non_silent else 0, 1 if ok else 0))
sys.exit(0 if ok else 1)
PY
if [ -s "$CART" ] && [ -s "$OUT/wav.wasm.wav" ] && [ -s "$OUT/wav.c.wav" ] && [ -s "$OUT/wav.ll.wav" ]; then
    # runner writes game.wav into its CWD; run in a clean subdir instead
    rm -rf "$OUT/zig_wav"; mkdir -p "$OUT/zig_wav"
    ( cd "$OUT/zig_wav" && "$RUNNER" "$CART" --noauto --frames "$FRAMES" --movie "$MOVIE" --state-hash-abi ) >"$OUT/zig_wav.log" 2>&1
    zrc=$?
    zig_wav_end=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/zig_wav.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    if [ "$zrc" -eq 0 ] && [ -s "$OUT/zig_wav/game.wav" ]; then
        cp "$OUT/zig_wav/game.wav" "$OUT/wav.zig.wav"
        if [ "$zig_wav_end" = "$native_end" ]; then
            ok "Zig WAV run (audio enabled): $(grep -oE 'wrote game.wav \([0-9]+ samples\)' "$OUT/zig_wav.log" | tail -1); state hash == --no-audio baseline"
        else
            bad "Zig WAV run end hash $zig_wav_end != baseline $native_end"
        fi
    else
        bad "Zig WAV run failed (rc=$zrc)"; tail -4 "$OUT/zig_wav.log" >&2
    fi
    wav_ok=1
    for tier in zig wasm c ll; do
        wf="$OUT/wav.$tier.wav"
        if [ ! -s "$wf" ]; then bad "missing $tier WAV ($wf)"; wav_ok=0; continue; fi
        python3 "$OUT/wav_check.py" "$wf" "$FRAMES" "$base_audio" >"$OUT/wav_$tier.log" 2>&1
        if [ $? -eq 0 ]; then
            ok "WAV $tier: $(cat "$OUT/wav_$tier.log")"
        else
            bad "WAV $tier check failed: $(cat "$OUT/wav_$tier.log")"; wav_ok=0
        fi
    done
    if [ "$wav_ok" -eq 1 ] && cmp -s "$OUT/wav.zig.wav" "$OUT/wav.wasm.wav" \
       && cmp -s "$OUT/wav.zig.wav" "$OUT/wav.c.wav" && cmp -s "$OUT/wav.zig.wav" "$OUT/wav.ll.wav"; then
        ok "WAV 4-tier PCM identical: Zig = WASM = C AOT = LLVM AOT ($(stat -c%s "$OUT/wav.zig.wav") B, audio_hash=$base_audio)"
    else
        bad "WAV 4-tier PCM files differ or missing"
    fi
fi

# ---------------------------------------------------------------------------
# 6. Anti-vacuous sabotage legs, each asserted landed FIRST
# ---------------------------------------------------------------------------
echo "-- [6] sabotage legs (asserted landed before gate check)"
# 6a. Cart source mutation: fire cadence changes simulation + audio; assert
#     source changed and end hash + audio hash move vs original baseline.
python3 - "$SRC" "$OUT/sab_src.ts" >"$OUT/sab_src.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_text()
old = "            fireCool = 9;"
new = "            fireCool = 41;"
assert base.count(old) == 1, "fireCool anchor missing/ambiguous"
txt = base.replace(old, new, 1)
assert txt != base, "source sabotage did not change bytes"
dst.write_text(txt)
print("SABOTAGE cart source fireCool 9 -> 41 sha=%s -> %s" % (
    hashlib.sha256(base.encode()).hexdigest()[:16], hashlib.sha256(txt.encode()).hexdigest()[:16]))
PY
if [ $? -eq 0 ] && ! cmp -s "$SRC" "$OUT/sab_src.ts"; then
    if node --expose-internals scripts/js_front.mjs "$OUT/sab_src.ts" -o "$OUT/sab_src.lila" --width 64 --height 48 --title "KESTREL RUN" >"$OUT/sab_src_front.log" 2>&1 \
       && "$LILAC" build "$OUT/sab_src.lila" -o "$OUT/sab_src.libyte" >"$OUT/sab_src_build.log" 2>&1; then
        ( cd "$OUT" && "$RUNNER" "$OUT/sab_src.libyte" --noauto --no-audio --frames "$FRAMES" --movie "$MOVIE" --state-hash-abi --probe ) >"$OUT/sab_src_run.log" 2>&1
        s_end=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/sab_src_run.log" | grep -oE '0x[0-9A-F]+' | tail -1)
        s_audio=$(grep -oE 'audio_hash=[0-9A-F]+' "$OUT/sab_src_run.log" | tail -1 | cut -d= -f2)
        if [ -n "$s_end" ] && [ -n "$native_end" ] && [ "$s_end" != "$native_end" ] && [ "$s_audio" != "$base_audio" ]; then
            ok "source mutation landed: $(cat "$OUT/sab_src.log"); end hash $native_end -> $s_end, audio_hash $base_audio -> $s_audio (baseline equality checks would fail)"
        else
            bad "source mutation did not move both end hash and audio hash (base=$native_end/$base_audio sab=$s_end/$s_audio)"
        fi
    else
        bad "sabotaged cart build failed"; tail -4 "$OUT/sab_src_front.log" "$OUT/sab_src_build.log" >&2
    fi
else
    bad "source sabotage did not land"
fi
# 6b. Visual sabotage: blank one PPM frame in a copied frame dir; assert the
#     PPM actually changed, then the visual checker must reject it.
if [ -d "$OUT/frames" ] && [ "$(ls "$OUT/frames"/dom_f*.ppm 2>/dev/null | wc -l)" -gt 0 ]; then
    rm -rf "$OUT/sab_frames"; mkdir -p "$OUT/sab_frames"
    python3 - "$OUT/frames" "$OUT/sab_frames" >"$OUT/sab_visual.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
fromdir = pathlib.Path(sys.argv[1]); todir = pathlib.Path(sys.argv[2])
files = sorted(fromdir.glob("dom_f*.ppm"))
assert files, "no frames to sabotage"
for i, p in enumerate(files):
    dst = todir / p.name
    if i == 150:
        dst.write_bytes(b"P6\n64 48\n255\n" + bytes(64 * 48 * 3))
    else:
        dst.write_bytes(p.read_bytes())
base = files[150].read_bytes(); new = (todir / files[150].name).read_bytes()
assert new != base and new == b"P6\n64 48\n255\n" + bytes(64 * 48 * 3), "frame blanking did not land"
print("SABOTAGE visual frame 150 blanked sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(new).hexdigest()[:16]))
PY
    if [ $? -eq 0 ] && ! cmp -s "$OUT/frames/dom_f0150.ppm" "$OUT/sab_frames/dom_f0150.ppm"; then
        python3 "$OUT/visual_check.py" "$OUT/sab_frames" "$FRAMES" >"$OUT/sab_visual_check.log" 2>&1
        vrc=$?
        if [ "$vrc" -ne 0 ] && grep -qE 'blank=[1-9]|bad_cells=[1-9]' "$OUT/sab_visual_check.log"; then
            ok "visual sabotage landed: $(cat "$OUT/sab_visual.log"); visual checker rejects: $(cat "$OUT/sab_visual_check.log")"
        else
            bad "visual sabotage did not fail visual checker (rc=$vrc: $(cat "$OUT/sab_visual_check.log"))"
        fi
    else
        bad "visual sabotage did not land"
    fi
fi
# 6c. WAV sabotage: flip a PCM byte in a copy; assert landed, then checker rejects.
if [ -s "$OUT/wav.zig.wav" ]; then
    cp "$OUT/wav.zig.wav" "$OUT/sab_wav.wav"
    python3 - "$OUT/sab_wav.wav" >"$OUT/sab_wav.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
p = pathlib.Path(sys.argv[1]); base = p.read_bytes(); b = bytearray(base)
b[44 + 100] ^= 0x01
txt = bytes(b); assert txt != base, "WAV byte flip did not change bytes"
p.write_bytes(txt)
print("SABOTAGE WAV PCM byte 100 flipped sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
    if [ $? -eq 0 ] && ! cmp -s "$OUT/wav.zig.wav" "$OUT/sab_wav.wav"; then
        python3 "$OUT/wav_check.py" "$OUT/sab_wav.wav" "$FRAMES" "$base_audio" >"$OUT/sab_wav_check.log" 2>&1
        wrc=$?
        if [ "$wrc" -ne 0 ] && grep -q 'match=0' "$OUT/sab_wav_check.log"; then
            ok "WAV sabotage landed: $(cat "$OUT/sab_wav.log"); WAV checker rejects: $(grep -oE 'fnv=[0-9A-F]+ expected=[0-9A-F]+ match=0' "$OUT/sab_wav_check.log")"
        else
            bad "WAV sabotage did not fail WAV checker (rc=$wrc): $(cat "$OUT/sab_wav_check.log")"
        fi
    else
        bad "WAV sabotage did not land"
    fi
fi

# ---------------------------------------------------------------------------
# 7. Timing: median of 5 runs with spread
# ---------------------------------------------------------------------------
echo "-- [7] timing (median of 5 runs, spread min..max)"
if [ -s "$CART" ] && [ -x "$RUNNER" ] && [ -s "$WASM" ]; then
    python3 - "$RUNNER" "$CART" "$FRAMES" "$ROOT" "$OUT" "$MOVIE" "$WASM" >"$OUT/timing.log" 2>&1 <<'PY'
import os, statistics, subprocess, sys, time
runner, cart, frames, root, out, movie, wasm = sys.argv[1:8]
def measure(cmd, cwd, env, label):
    samples = []
    for _ in range(5):
        t0 = time.perf_counter()
        r = subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        dt = (time.perf_counter() - t0) * 1000.0
        if r.returncode != 0: sys.exit("timing run failed rc=%d" % r.returncode)
        samples.append(dt)
    med = statistics.median(samples)
    print("TIMING %s runs=%d median_ms=%.2f min_ms=%.2f max_ms=%.2f spread_ms=%.2f samples_ms=%s" % (
        label, len(samples), med, min(samples), max(samples), max(samples) - min(samples),
        ",".join("%.2f" % s for s in samples)))
    if med <= 0 or min(samples) <= 0 or max(samples) < med: sys.exit("invalid timing measurement")
zig_cmd = [runner, cart, "--noauto", "--no-audio", "--frames", str(frames), "--movie", movie, "--state-hash-abi"]
wasm_cmd = ["node", root + "/scripts/wasm_diff.mjs", cart, str(frames), str(frames), "--movie", movie]
env_wasm = dict(os.environ, LILA_WASM=wasm)
measure(zig_cmd, out, os.environ.copy(), "runner")
measure(wasm_cmd, root, env_wasm, "node")
print("TIMING_OK median_of_5_with_spread=1")
PY
    if [ $? -eq 0 ] && grep -q '^TIMING_OK ' "$OUT/timing.log"; then
        while IFS= read -r line; do case "$line" in TIMING\ *) ok "$line" ;; esac; done < "$OUT/timing.log"
    else
        bad "timing measurement failed"; tail -3 "$OUT/timing.log" >&2
    fi
fi

echo "== result: PASS $PASS  FAIL $FAIL =="
[ "$FAIL" -eq 0 ]

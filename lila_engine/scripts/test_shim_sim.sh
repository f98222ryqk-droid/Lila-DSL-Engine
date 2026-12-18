#!/usr/bin/env bash
# Slice 2 gate: liblila_sim deterministic simulation, physics & math bridge.
#
# Checks:
#   1. LILA-SSA sits in front of lowering and verifies the Slice 2 cart
#      (binary + JSON); a mutated native op is rejected (anti-vacuous).
#   2. The cart is built and run for 360 frames (>= 300) across:
#        - Zig VM runner (state hash + 4 KiB Merkle root tree == full, windows >= 300)
#        - WASM guest (web/lila.wasm) end hash + every-10-frame chain parity
#        - C AOT + LLVM AOT via run_diff.sh (interp == C == LLVM)
#   3. Rollback restore parity on WASM AND native C ABI:
#        save@0 -> step 60 -> load -> step 60 == step 60; step 61 differs;
#        both tiers agree, snapshot carries the physics trailer.
#      A corrupted snapshot byte is asserted to break parity (anti-vacuous).
#   4. Hash-sensitive corruption of WASM input is asserted to change the end
#      hash (anti-vacuous 3-tier comparator proof).
#   5. Timing is the median of 5 runs with min..max spread (Zig VM + WASM).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export HOME="${HOME:-/tmp}"
export TMPDIR="${TMPDIR:-/tmp}"
mkdir -p "$TMPDIR"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
ZIG="${ZIG:-$(command -v zig || echo "$HOME/.local/zig/zig")}"
OUT="$TMPDIR/lila_sim_gate"
rm -rf "$OUT"; mkdir -p "$OUT"
SRC="demo/front/ts_sim_shim.ts"
FRAMES=360
SAMPLE=10
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS  %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$*" >&2; }
sha() { sha256sum "$1" | cut -c1-16; }

echo "== Slice 2 gate: liblila_sim (deterministic sim/physics/math bridge) =="
if [ ! -x "$LILAC" ] || [ ! -x "$RUNNER" ] || [ ! -x "$ZIG" ]; then
    echo "missing tool: LILAC=$LILAC RUNNER=$RUNNER ZIG=$ZIG" >&2
    exit 2
fi
if [ ! -s "$SRC" ]; then echo "missing gate cart $SRC" >&2; exit 2; fi

# ---------------------------------------------------------------------------
# 1. LILA-SSA verifier before lowering: binary + JSON + negative native op
# ---------------------------------------------------------------------------
echo "-- [1] LILA-SSA verifier on demo/front/ts_sim_shim.ts"
if "$LILAC" ssa "$SRC" --format bin --out "$OUT/sim.ssa" >"$OUT/ssa_bin.log" 2>&1 \
   && "$LILAC" ssa --verify "$OUT/sim.ssa" >"$OUT/verify_bin.log" 2>&1 \
   && "$LILAC" ssa "$SRC" --format json --out "$OUT/sim.json" >"$OUT/ssa_json.log" 2>&1 \
   && "$LILAC" ssa --verify "$OUT/sim.json" >"$OUT/verify_json.log" 2>&1; then
    ok "SSA lowered + verified (bin+json): $(grep -oE 'version [0-9]+, [0-9]+ fns, [0-9]+ blocks, [0-9]+ insts' "$OUT/verify_bin.log" | tail -1)"
else
    bad "SSA lowering/verification failed"; tail -4 "$OUT/ssa_bin.log" "$OUT/verify_bin.log" "$OUT/verify_json.log" 2>/dev/null
fi
python3 - "$OUT/sim.json" "$OUT/sim_bad_native.json" >"$OUT/sab_ssa.log" 2>&1 <<'PY'
import copy, hashlib, json, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes()
obj = json.loads(base)
hit = 0
for fn in obj["functions"]:
    for blk in fn["blocks"]:
        for ins in blk["insts"]:
            if ins.get("op") == "native" and ins.get("name") == "sim_grid_circle":
                ins["name"] = "sim_grid_disable"; hit += 1; break
        if hit: break
    if hit: break
assert hit == 1, "native sim_grid_circle instruction not found"
txt = json.dumps(obj, separators=(",", ":")).encode()
assert txt != base, "mutation did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE native op sim_grid_circle -> sim_grid_disable sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
if [ $? -eq 0 ] && ! cmp -s "$OUT/sim.json" "$OUT/sim_bad_native.json"; then
    "$LILAC" ssa --verify "$OUT/sim_bad_native.json" >"$OUT/bad_native.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] && grep -q "E_SSA_UNKNOWN_BUILTIN" "$OUT/bad_native.log"; then
        ok "SSA anti-vacuous: mutated native op rejected with E_SSA_UNKNOWN_BUILTIN ($(cat "$OUT/sab_ssa.log"))"
    else
        bad "mutated native op was not rejected with E_SSA_UNKNOWN_BUILTIN (rc=$rc)"
    fi
else
    bad "SSA native-op sabotage did not land"
fi

# ---------------------------------------------------------------------------
# 2. Build cart
# ---------------------------------------------------------------------------
echo "-- [2] build cart"
CART="$OUT/ts_sim_shim.libyte"
if "$LILAC" build "$SRC" -o "$CART" >"$OUT/build.log" 2>&1 && [ -s "$CART" ]; then
    ok "built cart: $CART ($(wc -c < "$CART") bytes, sha256 $(sha "$CART"))"
else
    bad "lilac build failed"; tail -6 "$OUT/build.log"
fi

# ---------------------------------------------------------------------------
# 3. 3-tier differential: Zig VM, C/LLVM AOT, WASM over 360 frames
# ---------------------------------------------------------------------------
echo "-- [3] 3-tier differential over $FRAMES frames (Zig VM + C/LLVM AOT + WASM)"
native_end=""
if [ -s "$CART" ]; then
    ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$FRAMES" --state-hash-abi --probe ) >"$OUT/runner_probe.log" 2>&1
    rrc=$?
    native_end=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/runner_probe.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    probe=$(grep -E '^simroot: ' "$OUT/runner_probe.log" | tail -1)
    if [ "$rrc" -eq 0 ] && [ -n "$native_end" ]; then
        ok "Zig VM runner: frame=$FRAMES state hash (abi) = $native_end"
    else
        bad "Zig VM runner failed (rc=$rrc)"; tail -4 "$OUT/runner_probe.log" >&2
    fi
    echo "  PROBE $probe"
    root_tree=$(echo "$probe" | grep -oE 'tree=[0-9A-F]+' | cut -d= -f2)
    root_full=$(echo "$probe" | grep -oE 'full=[0-9A-F]+' | cut -d= -f2)
    root_win=$(echo "$probe" | grep -oE 'windows=[0-9]+' | cut -d= -f2)
    echo "$probe" | grep -q 'tree_eq_full=true' && [ -n "$root_tree" ] && [ "$root_tree" = "$root_full" ] \
        && ok "4 KiB Merkle root: tree == full == 0x$root_tree over windows=${root_win:-?}" \
        || bad "4 KiB Merkle root mismatch or missing tree_eq_full=true"
    [ "${root_win:-0}" -ge 300 ] 2>/dev/null \
        && ok "Merkle windows ${root_win} >= 300 (covers >= 300 frames)" \
        || bad "Merkle window count too small: ${root_win:-none}"

    # WASM tier
    node scripts/wasm_diff.mjs "$CART" "$FRAMES" "$SAMPLE" >"$OUT/wasm.log" 2>&1
    wrc=$?
    wasm_end=$(grep -oE "^END [^ ]+ frames=$FRAMES hash=0x[0-9A-F]+" "$OUT/wasm.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    if [ "$wrc" -eq 0 ] && [ -n "$wasm_end" ]; then
        [ "$wasm_end" = "$native_end" ] \
            && ok "WASM guest end hash = $wasm_end (bit-identical to Zig VM)" \
            || bad "WASM end hash $wasm_end != Zig VM $native_end"
    else
        bad "WASM guest run failed (rc=$wrc)"; tail -4 "$OUT/wasm.log" >&2
    fi

    # per-sample chain parity: wasm CHAIN vs native --state-hash-abi at k frames
    native_abi_at() {
        ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$1" --state-hash-abi 2>&1 ) \
            | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | tail -1
    }
    samples_ok=0; samples_bad=0; sample_bad_msg=""
    for ((k = SAMPLE; k <= FRAMES; k += SAMPLE)); do
        w=$(grep -oE "^CHAIN [^ ]+ $k 0x[0-9A-F]+" "$OUT/wasm.log" | grep -oE '0x[0-9A-F]+' | tail -1)
        n=$(native_abi_at "$k")
        if [ -n "$w" ] && [ "$w" = "$n" ]; then
            samples_ok=$((samples_ok+1))
        else
            samples_bad=$((samples_bad+1)); sample_bad_msg="frame $k native=$n wasm=$w"
        fi
    done
    if [ "$samples_ok" -eq $((FRAMES / SAMPLE)) ] && [ "$samples_bad" -eq 0 ]; then
        ok "state-hash chain parity: $samples_ok/$((FRAMES / SAMPLE)) sampled frames (every $SAMPLE) native == wasm"
    else
        bad "state-hash chain mismatch: $samples_bad bad ($sample_bad_msg)"
    fi

    # C/LLVM AOT tier (zero input so its final state hash is directly
    # comparable with the Zig VM and WASM end hashes)
    LILA_DIFF_ZERO_INPUT=1 bash scripts/run_diff.sh "$SRC" "$FRAMES" >"$OUT/run_diff.log" 2>&1
    drc=$?
    if [ "$drc" -eq 0 ] && grep -qE 'C:OK.*LLVM:OK' "$OUT/run_diff.log" \
       && grep -qE 'PASS 1.*FAIL 0' "$OUT/run_diff.log"; then
        ok "AOT differential: C:OK LLVM:OK over $FRAMES frames (interp == C == LLVM, PASS 1 FAIL 0)"
    else
        bad "run_diff.sh failed (rc=$drc)"; tail -6 "$OUT/run_diff.log" >&2
    fi
    aot_n="${SRC##*/}"; aot_work="${TMPDIR:-/tmp}/aotdiff"
    for tier in c ll; do
        rlog="$aot_work/$aot_n.$tier/run.log"
        fin=$(grep -E '^FINAL abi ' "$rlog" 2>/dev/null | tail -1)
        ai_h=$(echo "$fin" | sed -nE 's/.*interp=([0-9A-Fa-f]+).*/\1/p')
        aot_h=$(echo "$fin" | sed -nE 's/.*aot=([0-9A-Fa-f]+).*/\1/p')
        aot_h=$(echo "$aot_h" | tr 'a-f' 'A-F'); ai_h=$(echo "$ai_h" | tr 'a-f' 'A-F')
        if [ -n "$aot_h" ] && [ "0x$aot_h" = "$native_end" ] && [ "0x$ai_h" = "$native_end" ]; then
            ok "AOT $tier final ABI hash = 0x$aot_h (interp 0x$ai_h; bit-identical to Zig VM / WASM)"
        else
            bad "AOT $tier final hash interp='${ai_h:-missing}' aot='${aot_h:-missing}' != Zig VM $native_end"
        fi
    done

    # anti-vacuous: corrupt WASM input on the last frame; end hash must move
    node scripts/wasm_diff.mjs "$CART" "$FRAMES" "$SAMPLE" --teeth >"$OUT/wasm_teeth.log" 2>&1
    trc=$?
    teeth_end=$(grep -oE "^END [^ ]+ frames=$FRAMES hash=0x[0-9A-F]+" "$OUT/wasm_teeth.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    if [ "$trc" -eq 0 ] && grep -q '^SABOTAGE input=0x1 at frame' "$OUT/wasm_teeth.log" \
       && [ -n "$teeth_end" ] && [ "$teeth_end" != "$native_end" ]; then
        ok "hash anti-vacuous: input mutation landed ($(grep '^SABOTAGE' "$OUT/wasm_teeth.log" | tail -1)); end hash moved $native_end -> $teeth_end"
    else
        bad "hash anti-vacuous: input corruption did not change end hash (teeth=$teeth_end native=$native_end)"
    fi
else
    bad "no built cart; skipping 3-tier differential"
fi

# ---------------------------------------------------------------------------
# 4. Rollback parity: WASM + native C ABI, save@0 -> 60 -> load -> 60 == 60
# ---------------------------------------------------------------------------
echo "-- [4] rollback restore parity (WASM + native C ABI)"
cat > "$OUT/rollback.mjs" <<'MJS'
import fs from "node:fs";
import crypto from "node:crypto";
const [cartPath, mode] = process.argv.slice(2);
const ROOT = process.cwd();
const sabotage = mode === "--sabotage";
const { instance } = await WebAssembly.instantiate(fs.readFileSync(ROOT + "/web/lila.wasm"), {});
const ex = instance.exports;
const blob = fs.readFileSync(cartPath);
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
if (ex.lila_init(ptr, blob.length) !== 0) { console.error("init failed"); process.exit(2); }
const need = ex.lila_snapshot_size();
const memsz = ex.lila_mem_size();
const pages = Math.ceil((need + 65536) / 65536);
const scratch = ex.memory.buffer.byteLength;
ex.memory.grow(pages);
const u8 = new Uint8Array(ex.memory.buffer);
if (ex.lila_snapshot_save(scratch, need) !== 0) { console.error("save failed"); process.exit(2); }
const snap = u8.slice(scratch, scratch + need);
const snapHash = (b) => crypto.createHash("sha256").update(b).digest("hex").slice(0, 16);
const before = snapHash(snap);
if (sabotage) {
  snap[44 + 0x28] ^= 0x01;
  const after = snapHash(snap);
  if (before === after) { console.error("snapshot sabotage did not land"); process.exit(2); }
  console.log(`SABOTAGE wasm snapshot byte @44+0x28 (RNG state) flipped (${snap.length} bytes) ${before} -> ${after}`);
}
const hash = () => BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
for (let i = 0; i < 60; i++) ex.lila_frame();
const h60a = hash();
u8.set(snap, scratch);
if (ex.lila_snapshot_load(scratch, need) !== 0) { console.error("load failed"); process.exit(2); }
for (let i = 0; i < 60; i++) ex.lila_frame();
const h60b = hash();
u8.set(snap, scratch);
if (ex.lila_snapshot_load(scratch, need) !== 0) { console.error("reload failed"); process.exit(2); }
for (let i = 0; i < 61; i++) ex.lila_frame();
const h61 = hash();
if (sabotage) {
  if (h60a !== h60b) {
    console.log(`lila_sim: wasm_snapshot_sabotage_detected=1 h60a=0x${h60a} h60b=0x${h60b}`);
    process.exit(0);
  }
  console.error("rollback sabotage did NOT change the 60-frame hash");
  process.exit(1);
}
if (h60a !== h60b) { console.error(`WASM parity FAIL 60a=${h60a} 60b=${h60b}`); process.exit(1); }
if (h61 === h60a) { console.error("anti-vacuous FAIL: 61-step hash equals 60-step hash"); process.exit(1); }
console.log(`lila_sim: wasm_rollback_parity=1 snap_bytes=${need} phys_trailer_bytes=${need - 44 - memsz} save0_step60=0x${h60a} reload_step60=0x${h60b} step61=0x${h61} step61_differs=1`);
MJS

wasm_rb_log=""
if [ -s "$CART" ]; then
    if node "$OUT/rollback.mjs" "$CART" >"$OUT/rollback_wasm.log" 2>&1; then
        wasm_rb_log=$(cat "$OUT/rollback_wasm.log")
        ok "WASM rollback: $wasm_rb_log"
    else
        bad "WASM rollback parity failed"; tail -3 "$OUT/rollback_wasm.log" >&2
    fi
    if node "$OUT/rollback.mjs" "$CART" --sabotage >"$OUT/rollback_wasm_sab.log" 2>&1 \
       && grep -q 'wasm_snapshot_sabotage_detected=1' "$OUT/rollback_wasm_sab.log" \
       && grep -q '^SABOTAGE wasm snapshot' "$OUT/rollback_wasm_sab.log"; then
        ok "rollback anti-vacuous: $(grep '^SABOTAGE' "$OUT/rollback_wasm_sab.log"); parity mismatch detected"
    else
        bad "WASM rollback sabotage did not break parity"; tail -3 "$OUT/rollback_wasm_sab.log" >&2
    fi
fi

# Native C ABI rollback harness (uses liblila_c.so built by run_diff.sh above)
BASE="${BASE:-$TMPDIR}"
if [ -s "$BASE/liblila_c.so" ] && command -v gcc >/dev/null 2>&1; then
    cat > "$OUT/native_rollback.c" <<'C'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int32_t lila_init(const void *blob, uint32_t len);
void lila_frame(void);
uint64_t lila_state_hash(uint32_t frame);
size_t lila_snapshot_size(void);
size_t lila_mem_size(void);
int32_t lila_snapshot_save(uint8_t *dst, size_t len);
int32_t lila_snapshot_load(const uint8_t *src, size_t len);
static uint64_t fnv(const uint8_t *b, size_t n) {
    uint64_t h = 1469598103934665603ULL;
    for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 1099511628211ULL; }
    return h;
}
int main(int argc, char **argv) {
    if (argc < 2) return 2;
    int sabotage = argc > 2 && strcmp(argv[2], "--sabotage") == 0;
    FILE *f = fopen(argv[1], "rb");
    if (!f) return 2;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *blob = malloc((size_t)n);
    if (fread(blob, 1, (size_t)n, f) != (size_t)n) return 2;
    fclose(f);
    if (lila_init(blob, (uint32_t)n) != 0) return 2;
    size_t need = lila_snapshot_size(), memsz = lila_mem_size();
    uint8_t *snap = malloc(need);
    if (lila_snapshot_save(snap, need) != 0) return 2;
    uint64_t before = fnv(snap, need);
    if (sabotage) {
        snap[44 + 0x28] ^= 0x01;
        uint64_t after = fnv(snap, need);
        if (before == after) return 2;
        printf("SABOTAGE native snapshot byte @44+0x28 (RNG state) flipped (%zu bytes) %016llx -> %016llx\n",
               need, (unsigned long long)before, (unsigned long long)after);
    }
    for (int i = 0; i < 60; i++) lila_frame();
    uint64_t h60a = lila_state_hash(60);
    if (lila_snapshot_load(snap, need) < 0) return 2;
    for (int i = 0; i < 60; i++) lila_frame();
    uint64_t h60b = lila_state_hash(60);
    if (lila_snapshot_load(snap, need) < 0) return 2;
    for (int i = 0; i < 61; i++) lila_frame();
    uint64_t h61 = lila_state_hash(61);
    if (sabotage) {
        if (h60a != h60b) {
            printf("lila_sim: native_snapshot_sabotage_detected=1 h60a=0x%016llX h60b=0x%016llX\n",
                   (unsigned long long)h60a, (unsigned long long)h60b);
            return 0;
        }
        fprintf(stderr, "native rollback sabotage did NOT change the 60-frame hash\n");
        return 1;
    }
    if (h60a != h60b) { fprintf(stderr, "native parity FAIL\n"); return 1; }
    if (h61 == h60a) { fprintf(stderr, "native anti-vacuous FAIL: 61 == 60\n"); return 1; }
    printf("lila_sim: native_rollback_parity=1 snap_bytes=%zu phys_trailer_bytes=%zu save0_step60=0x%016llX reload_step60=0x%016llX step61=0x%016llX step61_differs=1\n",
           need, need - 44 - memsz, (unsigned long long)h60a, (unsigned long long)h60b, (unsigned long long)h61);
    return 0;
}
C
    if gcc -O2 "$OUT/native_rollback.c" -o "$OUT/native_rollback" \
         -L"$BASE" -llila_c -Wl,-rpath,"$BASE" >"$OUT/native_rb_build.log" 2>&1; then
        if "$OUT/native_rollback" "$CART" >"$OUT/rollback_native.log" 2>&1; then
            nat_rb=$(cat "$OUT/rollback_native.log")
            ok "native C ABI rollback: $nat_rb"
            if [ -n "$wasm_rb_log" ]; then
                w60=$(echo "$wasm_rb_log" | grep -oE 'save0_step60=0x[0-9A-F]+' | cut -d= -f2)
                n60=$(echo "$nat_rb" | grep -oE 'save0_step60=0x[0-9A-F]+' | cut -d= -f2)
                w61=$(echo "$wasm_rb_log" | grep -oE 'step61=0x[0-9A-F]+' | cut -d= -f2)
                n61=$(echo "$nat_rb" | grep -oE 'step61=0x[0-9A-F]+' | cut -d= -f2)
                if [ -n "$w60" ] && [ "$w60" = "$n60" ] && [ "$w61" = "$n61" ]; then
                    ok "rollback hashes agree across WASM and native: step60=$n60 step61=$n61"
                else
                    bad "rollback hashes differ: wasm=$w60/$w61 native=$n60/$n61"
                fi
            fi
        else
            bad "native C ABI rollback failed"; tail -3 "$OUT/rollback_native.log" >&2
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
    bad "liblila_c.so not found (BASE=$BASE); skipping native C ABI rollback"
fi

# ---------------------------------------------------------------------------
# 5. Timing: median of 5 runs with spread (never a single run)
# ---------------------------------------------------------------------------
echo "-- [5] timing (median of 5 runs, spread min..max)"
if [ -s "$CART" ]; then
    python3 - "$RUNNER" "$CART" "$FRAMES" "$ROOT" "$OUT" >"$OUT/timing.log" 2>&1 <<'PY'
import statistics, subprocess, sys, time, os
runner, cart, frames, root, out = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
def measure(cmd, cwd, label):
    samples = []
    for _ in range(5):
        t0 = time.perf_counter()
        r = subprocess.run(cmd, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        dt = (time.perf_counter() - t0) * 1000.0
        if r.returncode != 0:
            sys.exit("timing run failed rc=%d" % r.returncode)
        samples.append(dt)
    med = statistics.median(samples)
    print("TIMING %s runs=%d median_ms=%.2f min_ms=%.2f max_ms=%.2f samples_ms=%s" % (
        label, len(samples), med, min(samples), max(samples),
        ",".join("%.2f" % s for s in samples)))
    return med, min(samples), max(samples)
zig_cmd = [runner, cart, "--noauto", "--no-audio", "--frames", str(frames), "--state-hash-abi"]
wasm_cmd = ["node", root + "/scripts/wasm_diff.mjs", cart, str(frames), str(frames)]
for c, cwd, label in ((zig_cmd, out, "runner"), (wasm_cmd, root, "node")):
    med, lo, hi = measure(c, cwd, label)
    if med <= 0 or lo <= 0 or hi < med:
        sys.exit("invalid timing measurement")
print("TIMING_OK median_of_5_with_spread=1")
PY
    if [ $? -eq 0 ] && grep -q '^TIMING_OK ' "$OUT/timing.log"; then
        while IFS= read -r line; do
            case "$line" in TIMING\ *) ok "$line" ;; esac
        done < "$OUT/timing.log"
    else
        bad "timing measurement failed"; tail -3 "$OUT/timing.log" >&2
    fi
fi

echo "== result: PASS $PASS  FAIL $FAIL =="
[ "$FAIL" -eq 0 ]

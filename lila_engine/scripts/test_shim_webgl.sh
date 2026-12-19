#!/usr/bin/env bash
# Slice 4 gate: liblila_dom deterministic WebGL -> Mosaic shim + GLSL subset.
#
# Checks:
#   1. LILA-SSA verifier before lowering (binary + JSON) and mutated native
#      DOM op rejected with E_SSA_UNKNOWN_BUILTIN (anti-vacuous).
#   2. TS cart with WebGL scene compiles through the normal frontend pipeline
#      (shaders compiled at parse time to Mosaic nodes / naga-validated WGSL).
#      Corrupt shader source is rejected with a named E_GLSL_* error; a changed
#      vertex byte in the TS source moves the 60-frame state hash (anti-vacuous).
#   3. 3-tier differential over 360 frames: Zig VM (hash + 4 KiB Merkle root
#      tree == full, windows >= 300), WASM guest end hash + sampled chain parity,
#      C AOT + LLVM AOT via run_diff.sh; corrupted WASM input moves the end hash.
#   4. Rollback restore parity on WASM AND native C ABI:
#      save@0 -> step 60 -> load -> step 60 == step 60; step 61 differs;
#      both tiers agree; corrupted snapshot byte breaks parity (anti-vacuous).
#   5. Visual frames: every one of the 360 frames is a 64x48 PPM, none blank
#      or all-white, each has >= 4 distinct RGB color clusters, frames animate.
#   6. RG10 parity: fragment GLSL compiles to naga-validated WGSL, Node WGSL
#      evaluator vs Zig @Vector(8, f32) node probe on 8 shared samples is 0-diff;
#      corrupting a WGSL literal is asserted to break parity (anti-vacuous).
#   7. Timing is the median of 5 runs with min..max spread (Zig VM + WASM).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export HOME="${HOME:-/tmp}"
export TMPDIR="${TMPDIR:-/tmp}"
mkdir -p "$TMPDIR"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
ZIG="${ZIG:-$(command -v zig || echo "$HOME/.local/zig/zig")}"
OUT="$TMPDIR/lila_dom_gate"
rm -rf "$OUT"; mkdir -p "$OUT"
SRC="demo/front/ts_dom_webgl_shim.ts"
FRAMES=360
SAMPLE=30
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS  %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$*" >&2; }
sha() { sha256sum "$1" | cut -c1-16; }

echo "== Slice 4 gate: liblila_dom (WebGL -> Mosaic shim + GLSL subset) =="
if [ ! -x "$LILAC" ] || [ ! -x "$RUNNER" ] || [ ! -x "$ZIG" ]; then
    echo "missing tool: LILAC=$LILAC RUNNER=$RUNNER ZIG=$ZIG" >&2
    exit 2
fi
if [ ! -s "$SRC" ]; then echo "missing gate cart $SRC" >&2; exit 2; fi

# ---------------------------------------------------------------------------
# 1. LILA-SSA verifier before lowering: binary + JSON + negative native op
# ---------------------------------------------------------------------------
echo "-- [1] LILA-SSA verifier on $SRC"
if "$LILAC" ssa "$SRC" --format bin --out "$OUT/dom.ssa" >"$OUT/ssa_bin.log" 2>&1 \
   && "$LILAC" ssa --verify "$OUT/dom.ssa" >"$OUT/verify_bin.log" 2>&1 \
   && "$LILAC" ssa "$SRC" --format json --out "$OUT/dom.json" >"$OUT/ssa_json.log" 2>&1 \
   && "$LILAC" ssa --verify "$OUT/dom.json" >"$OUT/verify_json.log" 2>&1; then
    ok "SSA lowered + verified (bin+json): $(grep -oE 'version [0-9]+, [0-9]+ fns, [0-9]+ blocks, [0-9]+ insts' "$OUT/verify_bin.log" | tail -1)"
else
    bad "SSA lowering/verification failed"; tail -4 "$OUT/ssa_bin.log" "$OUT/verify_bin.log" "$OUT/verify_json.log" 2>/dev/null
fi
python3 - "$OUT/dom.json" "$OUT/dom_bad_native.json" >"$OUT/sab_ssa.log" 2>&1 <<'PY'
import hashlib, json, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes()
obj = json.loads(base)
hit = 0
for fn in obj["functions"]:
    for blk in fn["blocks"]:
        for ins in blk["insts"]:
            if ins.get("op") == "native" and ins.get("name") == "dom_draw_elements":
                ins["name"] = "dom_draw_disable"; hit += 1; break
        if hit: break
    if hit: break
assert hit == 1, "native dom_draw_elements instruction not found"
txt = json.dumps(obj, separators=(",", ":")).encode()
assert txt != base, "mutation did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE native op dom_draw_elements -> dom_draw_disable sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
if [ $? -eq 0 ] && ! cmp -s "$OUT/dom.json" "$OUT/dom_bad_native.json"; then
    "$LILAC" ssa --verify "$OUT/dom_bad_native.json" >"$OUT/bad_native.log" 2>&1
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
# 2. Build cart + shader-source and vertex-byte anti-vacuous legs
# ---------------------------------------------------------------------------
echo "-- [2] build cart + glsl / vertex sabotage"
CART="$OUT/ts_dom_webgl_shim.libyte"
if "$LILAC" build "$SRC" -o "$CART" >"$OUT/build.log" 2>&1 && [ -s "$CART" ]; then
    ok "built cart: $CART ($(wc -c < "$CART") bytes, sha256 $(sha "$CART"))"
else
    bad "lilac build failed"; tail -6 "$OUT/build.log"
fi

# 2a. Corrupt shader source -> named GLSL compile error; gate must reject.
python3 - "$SRC" "$OUT/sab_shader.ts" >"$OUT/sab_shader.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes()
old = b"normalize(vNormal)"
new = b"bogus_fn(vNormal)"
assert base.count(old) == 1, "shader source anchor not unique/found"
txt = base.replace(old, new, 1)
assert txt != base, "shader sabotage did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE shader source normalize(vNormal) -> bogus_fn(vNormal) sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
if [ $? -eq 0 ] && ! cmp -s "$SRC" "$OUT/sab_shader.ts"; then
    "$LILAC" build "$OUT/sab_shader.ts" -o "$OUT/sab_shader.libyte" >"$OUT/sab_shader_build.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] && grep -q "E_GLSL_" "$OUT/sab_shader_build.log"; then
        ok "GLSL anti-vacuous: corrupted shader source landed and build failed with $(grep -oE 'E_GLSL_[A-Z_]+' "$OUT/sab_shader_build.log" | head -1) ($(cat "$OUT/sab_shader.log"))"
    else
        bad "corrupted shader source was not rejected with a named E_GLSL_* error (rc=$rc)"
    fi
else
    bad "shader-source sabotage did not land"
fi

# 2b. Change one vertex byte literal -> 60-frame state hash must move.
python3 - "$SRC" "$OUT/sab_vertex.ts" >"$OUT/sab_vertex.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes()
old = b"  -0.7, -0.7,  0.7,  -0.6, -0.6,  0.5,"
new = b"  -0.7, -0.2,  0.3,  -0.6, -0.6,  0.5,"
assert base.count(old) == 1, "vertex anchor not unique/found"
txt = base.replace(old, new, 1)
assert txt != base, "vertex sabotage did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE vertex byte (-0.7,0.7)->(-0.2,0.3) sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
if [ $? -eq 0 ] && ! cmp -s "$SRC" "$OUT/sab_vertex.ts"; then
    if [ -s "$CART" ] && "$LILAC" build "$OUT/sab_vertex.ts" -o "$OUT/sab_vertex.libyte" >"$OUT/sab_vertex_build.log" 2>&1; then
        base60=$( ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames 60 --state-hash-abi 2>&1 ) | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | tail -1 )
        sab60=$( ( cd "$OUT" && "$RUNNER" "$OUT/sab_vertex.libyte" --noauto --no-audio --frames 60 --state-hash-abi 2>&1 ) | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | tail -1 )
        if [ -n "$base60" ] && [ -n "$sab60" ] && [ "$base60" != "$sab60" ]; then
            ok "vertex-byte anti-vacuous: $(cat "$OUT/sab_vertex.log"); 60-frame hash moved $base60 -> $sab60"
        else
            bad "changed vertex byte did not move the 60-frame hash (base=$base60 sab=$sab60)"
        fi
    else
        bad "sabotaged vertex cart failed to build"; tail -4 "$OUT/sab_vertex_build.log" 2>/dev/null
    fi
else
    bad "vertex-byte sabotage did not land"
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

    # C/LLVM AOT tier (zero input so its final state hash matches Zig VM/WASM)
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

    # anti-vacuous: corrupt WASM input (bit0 = key "left") on last frame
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
  console.log(`SABOTAGE wasm snapshot byte @44+0x28 flipped (${snap.length} bytes) ${before} -> ${after}`);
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
    console.log(`lila_dom: wasm_snapshot_sabotage_detected=1 h60a=0x${h60a} h60b=0x${h60b}`);
    process.exit(0);
  }
  console.error("rollback sabotage did NOT change the 60-frame hash");
  process.exit(1);
}
if (h60a !== h60b) { console.error(`WASM parity FAIL 60a=${h60a} 60b=${h60b}`); process.exit(1); }
if (h61 === h60a) { console.error("anti-vacuous FAIL: 61-step hash equals 60-step hash"); process.exit(1); }
console.log(`lila_dom: wasm_rollback_parity=1 snap_bytes=${need} tail_bytes=${need - 44 - memsz} save0_step60=0x${h60a} reload_step60=0x${h60b} step61=0x${h61} step61_differs=1`);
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
        printf("SABOTAGE native snapshot byte @44+0x28 flipped (%zu bytes) %016llx -> %016llx\n",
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
            printf("lila_dom: native_snapshot_sabotage_detected=1 h60a=0x%016llX h60b=0x%016llX\n",
                   (unsigned long long)h60a, (unsigned long long)h60b);
            return 0;
        }
        fprintf(stderr, "native rollback sabotage did NOT change the 60-frame hash\n");
        return 1;
    }
    if (h60a != h60b) { fprintf(stderr, "native parity FAIL\n"); return 1; }
    if (h61 == h60a) { fprintf(stderr, "native anti-vacuous FAIL: 61 == 60\n"); return 1; }
    printf("lila_dom: native_rollback_parity=1 snap_bytes=%zu tail_bytes=%zu save0_step60=0x%016llX reload_step60=0x%016llX step61=0x%016llX step61_differs=1\n",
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
# 5. Visual frames: 360 PPMs, none blank/white, >= 4 clusters, animation
# ---------------------------------------------------------------------------
echo "-- [5] visual frames (360 PPM captures)"
if [ -s "$CART" ]; then
    mkdir -p "$OUT/frames"
    ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$FRAMES" --ppm-dir "$OUT/frames" ) >"$OUT/ppm.log" 2>&1
    prc=$?
    if [ "$prc" -eq 0 ]; then
        python3 - "$OUT/frames" "$FRAMES" >"$OUT/visual.log" 2>&1 <<'PY'
import pathlib, sys
d = pathlib.Path(sys.argv[1]); frames = int(sys.argv[2])
files = sorted(d.glob("dom_f*.ppm"))
assert len(files) == frames, f"expected {frames} PPMs, found {len(files)}"
W, H = 64, 48
blank = white = 0; min_clusters = 999; max_clusters = 0; cluster_sum = 0
min_px = 255; max_px = 0
prev = None; distinct_frames = 0
for i, p in enumerate(files):
    raw = p.read_bytes()
    hdr = f"P6\n{W} {H}\n255\n".encode()
    assert raw.startswith(hdr), f"{p.name}: bad PPM header"
    rgb = raw[len(hdr):]
    assert len(rgb) == W * H * 3, f"{p.name}: wrong pixel byte count {len(rgb)}"
    clusters = set()
    lo = 255; hi = 0; n_nonzero = 0
    for j in range(0, len(rgb), 3):
        r, g, b = rgb[j], rgb[j+1], rgb[j+2]
        clusters.add((r >> 5, g >> 5, b >> 5))  # 8 levels per channel
        m = max(r, g, b); mn = min(r, g, b)
        if m > hi: hi = m
        if mn < lo: lo = mn
        if m > 0: n_nonzero += 1
    c = len(clusters)
    min_clusters = min(min_clusters, c); max_clusters = max(max_clusters, c); cluster_sum += c
    min_px = min(min_px, lo); max_px = max(max_px, hi)
    if n_nonzero == 0 or (hi - lo) < 4: blank += 1
    if lo >= 245: white += 1
    if rgb != prev: distinct_frames += 1
    prev = rgb
print(f"VISUAL frames={len(files)} size={W}x{H} blank={blank} white={white} "
      f"clusters_min={min_clusters} clusters_max={max_clusters} clusters_avg={cluster_sum/len(files):.1f} "
      f"pixel_min={min_px} pixel_max={max_px} distinct_frames={distinct_frames}")
ok = blank == 0 and white == 0 and min_clusters >= 4 and distinct_frames >= 2
sys.exit(0 if ok else 1)
PY
        vrc=$?
        vstat=$(cat "$OUT/visual.log")
        if [ "$vrc" -eq 0 ]; then
            ok "visual: $vstat"
        else
            bad "visual frame check failed: $vstat"
        fi
    else
        bad "PPM frame capture failed (rc=$prc)"; tail -4 "$OUT/ppm.log" >&2
    fi
else
    bad "no built cart; skipping visual check"
fi

# ---------------------------------------------------------------------------
# 6. RG10 parity: WGSL evaluator vs Zig @Vector(8, f32) node probe
# ---------------------------------------------------------------------------
echo "-- [6] RG10 parity (WGSL fragment vs Zig @Vector(8,f32) node probe)"
cat > "$OUT/dom_rg10_frag.glsl" <<'GLSL'
precision mediump float;
uniform vec3 uColor;
uniform float uGain;
varying vec3 vNormal;
varying vec3 vPos;
void main() {
  vec3 n = normalize(vNormal);
  vec3 p = vPos;
  float d = max(dot(n, normalize(vec3(0.25, 0.5, 0.75))), 0.0);
  vec3 c = mix(uColor, vec3(0.75, 0.5, 0.25), clamp(d * 0.5 + p.x * 0.25, 0.0, 1.0));
  gl_FragColor = vec4(c * uGain + abs(p) * 0.125, 1.0);
}
GLSL
if "$LILAC" glsl "$OUT/dom_rg10_frag.glsl" --stage fragment --wgsl "$OUT/fs.wgsl" --nodes "$OUT/fs.nodes" >"$OUT/glsl.log" 2>&1 \
   && [ -s "$OUT/fs.wgsl" ] && [ -s "$OUT/fs.nodes" ]; then
    ok "GLSL subset compiled to WGSL ($(wc -c < "$OUT/fs.wgsl") B, naga-validated) + nodes ($(wc -c < "$OUT/fs.nodes") B)"
else
    bad "lilac glsl failed"; tail -5 "$OUT/glsl.log" >&2
fi
if "$ZIG" build-exe runtime/src/dom_rg10_probe.zig -O ReleaseSafe -lc -femit-bin="$OUT/dom_rg10_probe" >"$OUT/probe_build.log" 2>&1; then
    ok "Zig @Vector(8,f32) probe built ($(grep -c '@Vector(8, f32)' runtime/src/dom_rg10_probe.zig) SIMD type decl)"
else
    bad "Zig RG10 probe build failed"; tail -6 "$OUT/probe_build.log" >&2
fi
if [ -s "$OUT/fs.wgsl" ] && [ -x "$OUT/dom_rg10_probe" ]; then
    node scripts/wgsl_frag_rg10.mjs "$OUT/fs.wgsl" "$OUT/rg10_node.bin" >"$OUT/rg10_node.log" 2>&1
    nrc=$?
    ( cd "$OUT" && ./dom_rg10_probe fs.nodes rg10_zig.bin ) >"$OUT/rg10_zig.log" 2>&1
    zrc=$?
    if [ "$nrc" -eq 0 ] && [ "$zrc" -eq 0 ] && [ -s "$OUT/rg10_node.bin" ] && [ -s "$OUT/rg10_zig.bin" ] \
       && cmp -s "$OUT/rg10_node.bin" "$OUT/rg10_zig.bin"; then
        ok "RG10 parity 0-diff over 8 samples: $(cat "$OUT/rg10_node.log" | tr -d '\n') / $(grep dom_v8 "$OUT/rg10_zig.log" | tr -d '\n')"
    else
        bad "RG10 parity mismatch (node rc=$nrc zig rc=$zrc)"; od -An -tx4 "$OUT/rg10_node.bin" "$OUT/rg10_zig.bin" 2>/dev/null
    fi
    # anti-vacuous: corrupt one RG10-relevant WGSL literal; parity must break
    python3 - "$OUT/fs.wgsl" "$OUT/fs_bad.wgsl" >"$OUT/sab_wgsl.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes()
old = b"0.125"
new = b"0.25"
assert base.count(old) == 1, "WGSL literal 0.125 not unique/found"
txt = base.replace(old, new, 1)
assert txt != base, "WGSL sabotage did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE WGSL literal 0.125 -> 0.25 sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
    if [ $? -eq 0 ] && ! cmp -s "$OUT/fs.wgsl" "$OUT/fs_bad.wgsl" \
       && node scripts/wgsl_frag_rg10.mjs "$OUT/fs_bad.wgsl" "$OUT/rg10_bad.bin" >"$OUT/rg10_bad.log" 2>&1 \
       && ! cmp -s "$OUT/rg10_node.bin" "$OUT/rg10_bad.bin"; then
        ok "RG10 anti-vacuous: $(cat "$OUT/sab_wgsl.log"); parity broken (bad != node)"
    else
        bad "WGSL sabotage did not break RG10 parity"
    fi
fi

# ---------------------------------------------------------------------------
# 7. Timing: median of 5 runs with spread (never a single run)
# ---------------------------------------------------------------------------
echo "-- [7] timing (median of 5 runs, spread min..max)"
if [ -s "$CART" ]; then
    python3 - "$RUNNER" "$CART" "$FRAMES" "$ROOT" "$OUT" >"$OUT/timing.log" 2>&1 <<'PY'
import statistics, subprocess, sys, time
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

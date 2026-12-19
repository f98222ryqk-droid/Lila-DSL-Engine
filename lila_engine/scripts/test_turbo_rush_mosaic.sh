#!/usr/bin/env bash
# scripts/test_turbo_rush_mosaic.sh — Slice 6 gate: unmodified Turbo Rush HTML
# through the general JS -> LILA-SSA -> verify -> lilac -> Mosaic/DOM pipeline.
#
# Legs:
#   1. exact source bytes (175236 B, sha256 pinned); tampered copy sha rejected
#   2. JS frontend -> lilac ssa --verify -> lilac build; VS/FS/FSG -> naga WGSL
#   3. unmodified source builds and runs 300 frames, seeds 7 and 8, on four
#      tiers: Zig VM, WASM, C AOT, LLVM AOT (wyhash Merkle chain + end hash)
#   4. 4 KiB SimArena Merkle root tree == full over >=300 windows
#   5. rollback save0 -> 60 -> load -> 60 == 60 and step61 differs (WASM +
#      native C ABI, movie masks supplied)
#   6. frame 150 512x384 pixel regions: sky/sun, asphalt/dashes, two-tone
#      grass, brown/green trees, red car + cabin + spoiler + wheels +
#      tail-lights + soft shadow, HUD SCORE/3 hearts/speed/BOOST
#   7. visual sanity on 11 sampled frames: 0 blank, 0 white, >=4 clusters
#   8. game FS: Zig @Vector(8,f32) RG10 vs naga-validated WGSL 0-diff
#   9. toxic legs: road colour byte -> magenta copy builds + pixel check fails;
#      WGSL literal corruption breaks RG10 parity
#  10. timing: median of 5 runs with spread (runner + WASM)
#
#   LILA_GATE_TMP=/path/you/own scripts/test_turbo_rush_mosaic.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig"
ZIG="${ZIG:-zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-$ROOT/build/turbo_rush_slice6}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2

FAIL=0
PASS=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

SRC="$ROOT/demo/turbo_rush/turbo_rush_source.html"
PIN_SHA="b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396"
PIN_BYTES="175236"
FRAMES=300
SAMPLES="0,30,60,90,120,150,180,210,240,270,299"

source_ok() {
    [ -f "$1" ] && [ "$(wc -c < "$1")" -eq "$PIN_BYTES" ] \
        && [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$PIN_SHA" ]
}

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC" >&2; exit 2; }
command -v "$ZIG" >/dev/null 2>&1 || { echo "error: zig not found" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node not found" >&2; exit 2; }
command -v gcc >/dev/null 2>&1 || { echo "error: gcc not found" >&2; exit 2; }

# ---------------------------------------------------------------------------
echo "-- [1] exact source pin + tampered copy sha rejection"
if source_ok "$SRC"; then
    ok "source exact bytes=$PIN_BYTES sha256=$PIN_SHA"
else
    bad "source bytes/sha mismatch (bytes=$(wc -c < "$SRC" 2>/dev/null || echo missing))"
    exit 1
fi

TAMPER="$OUT/tampered_source.html"
cp "$SRC" "$TAMPER"
python3 - "$TAMPER" > "$OUT/tamper_source.log" 2>&1 <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = "road: rgb('#4A4F5C')"
new = "road: rgb('#FA4F5C')"
assert s.count(old) == 1, "road colour literal not unique/found"
before = s.encode()
after = s.replace(old, new, 1).encode()
assert after != before, "road colour byte corruption did not land"
p.write_bytes(after)
print("changed road literal %s -> %s bytes=%d" % (old, new, len(after)))
PY
if [ $? -eq 0 ] && [ -s "$TAMPER" ] && ! cmp -s "$SRC" "$TAMPER" && ! source_ok "$TAMPER"; then
    tsha=$(sha256sum "$TAMPER" | cut -d' ' -f1)
    ok "SABOTAGE source copy sha256 rejected: $(sha256sum "$SRC" | cut -d' ' -f1 | cut -c1-16) -> ${tsha:0:16} + $(cat "$OUT/tamper_source.log")"
else
    bad "tampered source copy did not fail sha256 check"
fi

# ---------------------------------------------------------------------------
echo "-- [2] build unmodified source: JS frontend -> LILA-SSA verify -> lilac -> WGSL"
ORIG_CFG="$ROOT/runtime/src/engine_config.zig"
cp "$ORIG_CFG" "$OUT/engine_config.orig.zig"
restore_cfg() { cp "$OUT/engine_config.orig.zig" "$ORIG_CFG" 2>/dev/null || true; }
trap restore_cfg EXIT

(
    # shellcheck source=/dev/null
    source "$ROOT/scripts/engine_profiles.sh"
    load_profile custom
    apply_override mem_mb=8
    apply_override max_fns=512
    apply_override max_instr=400000
    apply_override max_pool=65535
    engine_write_config turbo_rush_domjs "$ORIG_CFG"
) > "$OUT/profile.log" 2>&1 || bad "failed to write domjs engine profile"
grep -q 'PROFILE_NAME: \[\]const u8 = "turbo_rush_domjs"' "$ORIG_CFG" \
    && ok "temporary general profile mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 (restored on exit)" \
    || bad "temporary profile not written"

node --expose-internals scripts/js_front.mjs "$SRC" -o "$OUT/game.lila" --seed-name "Gate Driver" \
    > "$OUT/js_front.log" 2>&1
jrc=$?
if [ $jrc -eq 0 ] && [ -s "$OUT/game.lila" ]; then
    ok "js_front: unmodified HTML -> game.lila ($(wc -c < "$OUT/game.lila") B)"
else
    bad "js_front failed (rc=$jrc)"; tail -6 "$OUT/js_front.log" >&2
fi

"$LILAC" ssa "$OUT/game.lila" --format bin --out "$OUT/game.ssa" > "$OUT/ssa_build.log" 2>&1 \
    && "$LILAC" ssa --verify "$OUT/game.ssa" > "$OUT/ssa_verify.log" 2>&1
src_rc=$?
if [ $src_rc -eq 0 ] && grep -q 'verified' "$OUT/ssa_verify.log"; then
    ok "LILA-SSA: $(grep -oE 'verified \(version [0-9]+, [0-9]+ fns, [0-9]+ blocks, [0-9]+ insts' "$OUT/ssa_build.log" | head -1); $(cat "$OUT/ssa_verify.log")"
else
    bad "LILA-SSA build/verify failed"; tail -4 "$OUT/ssa_build.log" "$OUT/ssa_verify.log" >&2
fi

"$LILAC" build "$OUT/game.lila" -o "$OUT/game.libyte" > "$OUT/lilac_build.log" 2>&1
brc=$?
if [ $brc -eq 0 ] && [ -s "$OUT/game.libyte" ]; then
    ok "lilac build: game.libyte $(wc -c < "$OUT/game.libyte") B ($(grep -oE '[0-9]+ instr code' "$OUT/lilac_build.log" | head -1))"
else
    bad "lilac build failed (rc=$brc)"; tail -6 "$OUT/lilac_build.log" >&2
fi

python3 - "$SRC" "$OUT" > "$OUT/shader_extract.log" 2>&1 <<'PY'
import pathlib, re, sys
s = pathlib.Path(sys.argv[1]).read_text()
out = pathlib.Path(sys.argv[2])
for name in ("VS", "FS", "FSG"):
    m = re.search(r"const\s+" + name + r"\s*=\s*`([\s\S]*?)`;", s)
    assert m, "shader %s not found" % name
    (out / (name + ".glsl")).write_text(m.group(1))
    print("%s.glsl %d B" % (name, len(m.group(1))))
PY
sh_ok=1
for spec in "VS vertex" "FS fragment" "FSG fragment"; do
    set -- $spec
    nm="$1"; stage="$2"
    extra=""
    [ "$nm" = "FS" ] && extra="--nodes $OUT/FS.nodes"
    # shellcheck disable=SC2086
    "$LILAC" glsl "$OUT/$nm.glsl" --stage "$stage" --wgsl "$OUT/$nm.wgsl" $extra > "$OUT/glsl_$nm.log" 2>&1 || sh_ok=0
    [ -s "$OUT/$nm.wgsl" ] && grep -q 'naga-validated' "$OUT/glsl_$nm.log" || sh_ok=0
done
if [ $sh_ok -eq 1 ]; then
    ok "VS/FS/FSG -> WGSL naga-validated ($(wc -c < "$OUT/VS.wgsl")/$(wc -c < "$OUT/FS.wgsl")/$(wc -c < "$OUT/FSG.wgsl") B); FS nodes $(wc -c < "$OUT/FS.nodes") B"
else
    bad "shader WGSL/naga compile failed"; tail -4 "$OUT"/glsl_*.log >&2
fi

# runtime artifacts (general liblila_sim/liblila_dom + hosts)
(
    cd "$ROOT/runtime" && "$ZIG" build-exe src/runner.zig -O ReleaseFast -lc -femit-bin="$OUT/runner"
) > "$OUT/build_runner.log" 2>&1 &
P_RUNNER=$!
(
    cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila.wasm"
) > "$OUT/build_wasm.log" 2>&1 &
P_WASM=$!
(
    cd "$ROOT/runtime" && "$ZIG" build-lib src/aot_all.zig -dynamic -O ReleaseFast -lc --name lila_all -femit-bin="$OUT/liblila_all.so"
) > "$OUT/build_lib.log" 2>&1 &
P_LIB=$!
"$ZIG" build-exe "$ROOT/runtime/src/dom_rg10_probe.zig" -O ReleaseSafe -lc -femit-bin="$OUT/dom_rg10_probe" \
    > "$OUT/build_probe.log" 2>&1 &
P_PROBE=$!
wait $P_RUNNER; R_RUNNER=$?
wait $P_WASM; R_WASM=$?
wait $P_LIB; R_LIB=$?
wait $P_PROBE; R_PROBE=$?
if [ $R_RUNNER -eq 0 ] && [ $R_WASM -eq 0 ] && [ $R_LIB -eq 0 ] && [ $R_PROBE -eq 0 ] \
   && [ -x "$OUT/runner" ] && [ -s "$OUT/lila.wasm" ] && [ -s "$OUT/liblila_all.so" ] && [ -x "$OUT/dom_rg10_probe" ]; then
    cp "$OUT/liblila_all.so" "$OUT/liblila_c.so"
    cp "$OUT/liblila_all.so" "$OUT/liblila_aot_bridge.so"
    ok "runtime builds: runner $(stat -c%s "$OUT/runner") B, wasm $(stat -c%s "$OUT/lila.wasm") B, liblila_all.so $(stat -c%s "$OUT/liblila_all.so") B, RG10 probe"
else
    bad "runtime build failed (runner=$R_RUNNER wasm=$R_WASM lib=$R_LIB probe=$R_PROBE)"
    tail -3 "$OUT/build_runner.log" "$OUT/build_wasm.log" "$OUT/build_lib.log" "$OUT/build_probe.log" >&2
fi

# input movies: seed enters via frame-0 mask high bits; bit 8 = Enter
python3 - "$OUT" <<'PY'
import pathlib, sys
out = pathlib.Path(sys.argv[1])
for seed in (7, 8):
    lines = ["%08X" % ((seed << 16) | 0x0100)] + ["0"] * 299
    (out / ("movie_seed%d.txt" % seed)).write_text("\n".join(lines) + "\n")
PY
ok "input movies written: seed7 first=$(head -1 "$OUT/movie_seed7.txt") seed8 first=$(head -1 "$OUT/movie_seed8.txt") (300 masks each)"

# ---------------------------------------------------------------------------
echo "-- [3] launch 300-frame four-tier differentials (seeds 7 and 8) + AOT compiles"
# Zig VM seed7 captures frame 150 (512x384) + 11 sampled frames for visual sanity.
(
    cd "$OUT" && "$OUT/runner" "$OUT/game.libyte" --noauto --no-audio --frames "$FRAMES" \
        --movie "$OUT/movie_seed7.txt" --state-hash-abi --probe \
        --hashes-out "$OUT/h_vm_seed7.txt" \
        --js-ppm "$OUT/f150_seed7.ppm" --js-ppm-frame 150 --js-ppm-samples "$SAMPLES" \
        > "$OUT/run_vm_seed7.log" 2>&1
    echo $? > "$OUT/run_vm_seed7.rc"
) &
(
    cd "$OUT" && "$OUT/runner" "$OUT/game.libyte" --noauto --no-audio --frames "$FRAMES" \
        --movie "$OUT/movie_seed8.txt" --state-hash-abi --probe \
        --hashes-out "$OUT/h_vm_seed8.txt" \
        > "$OUT/run_vm_seed8.log" 2>&1
    echo $? > "$OUT/run_vm_seed8.rc"
) &
(
    cd "$ROOT" && LILA_WASM="$OUT/lila.wasm" node scripts/wasm_diff.mjs "$OUT/game.libyte" "$FRAMES" "$FRAMES" \
        --movie "$OUT/movie_seed7.txt" --hashes-out "$OUT/h_wasm_seed7.txt" \
        > "$OUT/run_wasm_seed7.log" 2>&1
    echo $? > "$OUT/run_wasm_seed7.rc"
) &
(
    cd "$ROOT" && LILA_WASM="$OUT/lila.wasm" node scripts/wasm_diff.mjs "$OUT/game.libyte" "$FRAMES" "$FRAMES" \
        --movie "$OUT/movie_seed8.txt" --hashes-out "$OUT/h_wasm_seed8.txt" \
        > "$OUT/run_wasm_seed8.log" 2>&1
    echo $? > "$OUT/run_wasm_seed8.rc"
) &

# AOT generation + parallel C/LLVM compile + link + both seeds on both backends.
(
    mkdir -p "$OUT/aotc" "$OUT/aotll"
    "$LILAC" aot "$OUT/game.lila" -o "$OUT/aotc" > "$OUT/aot_gen_c.log" 2>&1 &
    G1=$!
    "$LILAC" aot-llvm "$OUT/game.lila" -o "$OUT/aotll" > "$OUT/aot_gen_ll.log" 2>&1 &
    G2=$!
    wait $G1; RC1=$?
    wait $G2; RC2=$?
    [ $RC1 -eq 0 ] && [ $RC2 -eq 0 ] || exit 10
    gcc -c -O1 "$OUT/aotc/lila_aot.c" -I"$OUT/aotc" -I "$ROOT/runtime/src" -o "$OUT/aotc/lila_aot.o" > "$OUT/cc_c.log" 2>&1 &
    C1=$!
    "$ZIG" cc -c -O1 "$OUT/aotll/lila_aot.ll" -o "$OUT/aotll/lila_aot.o" > "$OUT/cc_ll.log" 2>&1 &
    C2=$!
    wait $C1; RC1=$?
    wait $C2; RC2=$?
    [ $RC1 -eq 0 ] && [ $RC2 -eq 0 ] || exit 11
    TN=$(grep -o '@lila_aot_table = global \[[0-9]* x ptr\]' "$OUT/aotll/lila_aot.ll" | grep -o '[0-9]*' | head -1)
    gcc -O1 -I"$OUT/aotc" -I "$ROOT/runtime/src" "$ROOT/scripts/lila_aot_diff.c" \
        "$OUT/aotc/lila_aot.o" -L"$OUT" -llila_c -llila_aot_bridge -Wl,-rpath,"$OUT" \
        -o "$OUT/aotc/diffbin" > "$OUT/link_c.log" 2>&1 || exit 12
    gcc -O1 -I"$OUT/aotll" -I "$ROOT/runtime/src" -DLILA_AOT_LLVM -DLILA_AOT_TABLE_N="$TN" \
        "$ROOT/scripts/lila_aot_diff.c" "$OUT/aotll/lila_aot.o" -L"$OUT" -llila_c -llila_aot_bridge \
        -Wl,-rpath,"$OUT" -o "$OUT/aotll/diffbin" > "$OUT/link_ll.log" 2>&1 || exit 13
    echo "$TN" > "$OUT/aot_table_n.txt"
    for seed in 7 8; do
        for tier in c ll; do
            (
                LILA_DIFF_MOVIE="$OUT/movie_seed$seed.txt" LILA_DIFF_HASHES="$OUT/h_${tier}_seed$seed.txt" \
                    "$OUT/aot$tier/diffbin" "$OUT/game.libyte" "$FRAMES" > "$OUT/run_${tier}_seed$seed.log" 2>&1
                echo $? > "$OUT/run_${tier}_seed$seed.rc"
            ) &
        done
    done
    wait
) > "$OUT/aot_phase.log" 2>&1 &
P_AOT=$!

# Rollback: WASM + native C ABI, masks supplied, save at 0 -> 60 -> load -> 60 -> 61.
cat > "$OUT/rollback.mjs" <<'MJS'
import fs from "node:fs";
const [wasmPath, cartPath, moviePath] = process.argv.slice(2);
const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), {});
const ex = instance.exports;
const blob = fs.readFileSync(cartPath);
const masks = fs.readFileSync(moviePath, "utf8").trim().split(/\s+/).filter(Boolean).map((x) => parseInt(x, 16));
if (masks.length < 61) { console.error("movie too short"); process.exit(2); }
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
if (ex.lila_init(ptr, blob.length) !== 0) { console.error("init failed"); process.exit(2); }
const need = ex.lila_snapshot_size();
const scratch = ex.memory.buffer.byteLength;
ex.memory.grow(Math.ceil((need + 65536) / 65536));
const u8 = new Uint8Array(ex.memory.buffer);
if (ex.lila_snapshot_save(scratch, need) !== 0) { console.error("save failed"); process.exit(2); }
const snap = u8.slice(scratch, scratch + need);
const hash = () => BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
function run(a, b) { for (let i = a; i < b; i++) { ex.lila_input_set(masks[i]); ex.lila_frame(); } }
run(0, 60);
const h60a = hash();
u8.set(snap, scratch);
if (ex.lila_snapshot_load(scratch, need) !== 0) { console.error("load failed"); process.exit(2); }
run(0, 60);
const h60b = hash();
u8.set(snap, scratch);
if (ex.lila_snapshot_load(scratch, need) !== 0) { console.error("load failed"); process.exit(2); }
run(0, 61);
const h61 = hash();
if (h60a !== h60b) { console.error(`WASM parity FAIL h60a=${h60a} h60b=${h60b}`); process.exit(1); }
if (h61 === h60a) { console.error("WASM anti-vacuous FAIL: step61 == step60"); process.exit(1); }
console.log(`lila_dom: wasm_rollback_parity=1 snap_bytes=${need} save0_step60=0x${h60a} reload_step60=0x${h60b} step61=0x${h61} step61_differs=1`);
MJS
cat > "$OUT/native_rollback.c" <<'C'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int32_t lila_init(const void *blob, uint32_t len);
void lila_frame(void);
void lila_input_set(uint32_t mask);
uint64_t lila_state_hash(uint32_t frame);
size_t lila_snapshot_size(void);
size_t lila_mem_size(void);
int32_t lila_snapshot_save(uint8_t *dst, size_t len);
int32_t lila_snapshot_load(const uint8_t *src, size_t len);
static uint32_t masks[8192];
static int nmasks = 0;
static void run(int a, int b) {
    for (int i = a; i < b; i++) { lila_input_set(masks[i]); lila_frame(); }
}
int main(int argc, char **argv) {
    if (argc < 3) return 2;
    FILE *f = fopen(argv[1], "rb");
    if (!f) return 2;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *blob = malloc((size_t)n);
    if (fread(blob, 1, (size_t)n, f) != (size_t)n) return 2;
    fclose(f);
    FILE *mf = fopen(argv[2], "r");
    if (!mf) return 2;
    unsigned v;
    while (nmasks < 8192 && fscanf(mf, "%x", &v) == 1) masks[nmasks++] = v;
    fclose(mf);
    if (nmasks < 61) return 2;
    if (lila_init(blob, (uint32_t)n) != 0) return 2;
    size_t need = lila_snapshot_size();
    uint8_t *snap = malloc(need);
    if (lila_snapshot_save(snap, need) != 0) return 2;
    run(0, 60);
    uint64_t h60a = lila_state_hash(60);
    if (lila_snapshot_load(snap, need) != 0) return 2;
    run(0, 60);
    uint64_t h60b = lila_state_hash(60);
    if (lila_snapshot_load(snap, need) != 0) return 2;
    run(0, 61);
    uint64_t h61 = lila_state_hash(61);
    if (h60a != h60b) { fprintf(stderr, "native parity FAIL\n"); return 1; }
    if (h61 == h60a) { fprintf(stderr, "native anti-vacuous FAIL: 61 == 60\n"); return 1; }
    printf("lila_dom: native_rollback_parity=1 snap_bytes=%zu mem_bytes=%zu save0_step60=0x%016llX reload_step60=0x%016llX step61=0x%016llX step61_differs=1\n",
           need, lila_mem_size(), (unsigned long long)h60a, (unsigned long long)h60b, (unsigned long long)h61);
    return 0;
}
C
(
    node "$OUT/rollback.mjs" "$OUT/lila.wasm" "$OUT/game.libyte" "$OUT/movie_seed7.txt" > "$OUT/rollback_wasm.log" 2>&1
    echo $? > "$OUT/rollback_wasm.rc"
    gcc -O1 "$OUT/native_rollback.c" -o "$OUT/native_rollback" -L"$OUT" -llila_c -Wl,-rpath,"$OUT" > "$OUT/native_rb_build.log" 2>&1 \
        && "$OUT/native_rollback" "$OUT/game.libyte" "$OUT/movie_seed7.txt" > "$OUT/rollback_native.log" 2>&1
    echo $? > "$OUT/rollback_native.rc"
) &

# Tampered-colour cart: builds from the single-byte-compromised colour copy and
# must fail the frame-150 pixel check (asphalt/road).
(
    node --expose-internals scripts/js_front.mjs "$TAMPER" -o "$OUT/tampered.lila" > "$OUT/sab_front.log" 2>&1 \
        && "$LILAC" build "$OUT/tampered.lila" -o "$OUT/tampered.libyte" > "$OUT/sab_build.log" 2>&1 \
        && ( cd "$OUT" && "$OUT/runner" "$OUT/tampered.libyte" --noauto --no-audio --frames 151 \
             --movie "$OUT/movie_seed7.txt" --js-ppm "$OUT/tampered_f150.ppm" --js-ppm-frame 150 > "$OUT/sab_run.log" 2>&1 )
    echo $? > "$OUT/sab.rc"
) &

# ---------------------------------------------------------------------------
# Pixel checker (frame 150) + visual checker + pixel format, written while builds run.
cat > "$OUT/check_pixels.py" <<'PY'
import pathlib, sys
from collections import deque

path = sys.argv[1]
raw = pathlib.Path(path).read_bytes()
parts = raw.split(b"\n", 3)
if len(parts) != 4 or parts[0] != b"P6":
    print("FAIL: PPM header"); sys.exit(1)
w, h = map(int, parts[1].split())
if parts[2] != b"255" or len(parts[3]) != w * h * 3 or (w, h) != (512, 384):
    print("FAIL: PPM size/payload %dx%d" % (w, h)); sys.exit(1)
rgb = parts[3]
def px(x, y):
    i = (y * w + x) * 3
    return rgb[i], rgb[i + 1], rgb[i + 2]
def cnt(x0, x1, y0, y1, pred):
    n = 0
    for y in range(y0, y1):
        base = y * w
        for x in range(x0, x1):
            i = (base + x) * 3
            if pred(rgb[i], rgb[i + 1], rgb[i + 2]):
                n += 1
    return n

fails = 0
def chk(name, n, lo, detail=""):
    global fails
    good = n >= lo
    if not good: fails += 1
    print("%s: %-24s count=%d (>=%d)%s" % ("PASS" if good else "FAIL", name, n, lo, (" " + detail) if detail else ""))

def near(c, tol):
    r0, g0, b0 = c
    return lambda r, g, b: abs(r - r0) <= tol and abs(g - g0) <= tol and abs(b - b0) <= tol

def green(r, g, b): return g > r + 25 and g > b + 25 and g > 90

# sky: source clearColor #9ED9F5 + CSS vignette corners #86BBDC + sun glow
sky = cnt(0, w, 0, 200, near((158, 217, 245), 8))
corners = cnt(0, w, 0, h, near((134, 187, 220), 8))
spec_sky = cnt(0, w, 0, 200, near((114, 182, 232), 8))
sun = cnt(430, 512, 0, 100, lambda r, g, b: r > 200 and g > 190 and b > 150)
chk("sky clear #9ED9F5", sky, 5000, "(note: spec #72B6E8 count=%d; source clearColor is .62,.85,.96)" % spec_sky)
chk("sky CSS vignette", corners, 5000)
chk("sun glow", sun, 300)

# asphalt + dashes
road = cnt(150, 360, 160, 360, near((73, 78, 90), 10))
dash = cnt(200, 312, 160, 360, lambda r, g, b: r > 225 and g > 225 and b > 215)
chk("asphalt road", road, 5000, "(source #4A4F5C -> rendered ~#494E5A; spec #4A515E)")
chk("white road dashes", dash, 100)

# two-tone grass
gl = cnt(0, 130, 180, 240, green)
gr = cnt(380, 512, 180, 240, green)
gd = cnt(0, w, 150, h, lambda r, g, b: green(r, g, b) and g < 175)
glight = cnt(0, w, 150, h, lambda r, g, b: green(r, g, b) and g >= 175)
chk("grass left/right", min(gl, gr), 2000, "left=%d right=%d" % (gl, gr))
chk("grass dark/light", min(gd, glight), 5000, "dark=%d light=%d" % (gd, glight))

# trees
brown = cnt(0, 90, 90, 200, lambda r, g, b: r > 80 and 45 < g < 120 and b < 85 and r - g > 20)
leaf_l = cnt(0, 90, 90, 200, green)
leaf_r = cnt(420, 512, 90, 200, green)
chk("tree brown trunk", brown, 20, "left tree")
chk("tree green leaves", min(leaf_l, leaf_r), 500, "left=%d right=%d" % (leaf_l, leaf_r))

# car: body, dark cabin, spoiler, wheels, tail-lights, soft shadow
car_red = cnt(180, 305, 255, 340, lambda r, g, b: r > 100 and g < 80 and b < 75 and r - g > 40)
cabin = cnt(180, 305, 255, 315, lambda r, g, b: 30 <= r <= 50 and 40 <= g <= 62 and 65 <= b <= 90)
spoiler = cnt(180, 305, 292, 301, lambda r, g, b: r > 200 and g < 95 and b < 85)
wheel_l = cnt(180, 220, 300, 328, lambda r, g, b: r < 55 and g < 55 and 35 < b < 70)
wheel_r = cnt(270, 305, 300, 328, lambda r, g, b: r < 55 and g < 55 and 35 < b < 70)
tail = lambda r, g, b: 170 <= r <= 215 and 42 <= g <= 72 and 35 <= b <= 65
tail_l = cnt(200, 255, 300, 322, tail)
tail_r = cnt(258, 305, 300, 322, tail)
shadow = cnt(180, 305, 320, 348, lambda r, g, b: 25 <= r <= 48 and 30 <= g <= 55 and 50 <= b <= 75)
chk("red car body", car_red, 1000)
chk("dark car cabin", cabin, 200)
chk("red spoiler", spoiler, 80, "band y292..300")
chk("wheels left/right", min(wheel_l, wheel_r), 30, "left=%d right=%d" % (wheel_l, wheel_r))
chk("tail-lights L/R", min(tail_l, tail_r), 100, "left=%d right=%d" % (tail_l, tail_r))
chk("soft shadow road", shadow, 100)

# HUD: SCORE, 3 hearts, speed/km/h, BOOST
mask = set()
for y in range(0, 90):
    for x in range(100, 420):
        r, g, b = px(x, y)
        if abs(r - 230) <= 12 and abs(g - 57) <= 16 and abs(b - 70) <= 16:
            mask.add((x, y))
areas = []
while mask:
    p = mask.pop(); q = [p]; area = 0
    while q:
        x, y = q.pop(); area += 1
        for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            np = (x + dx, y + dy)
            if np in mask:
                mask.remove(np); q.append(np)
    if area >= 20:
        areas.append(area)
heart_ok = len(areas) == 3 and all(a >= 150 for a in areas)
if not heart_ok: fails += 1
print("%s: %-24s components=%d areas=%s" % ("PASS" if heart_ok else "FAIL", "HUD 3 hearts", len(areas), sorted(areas)))
score_w = cnt(10, 170, 15, 80, lambda r, g, b: r > 225 and g > 225 and b > 210)
score_y = cnt(10, 170, 15, 110, lambda r, g, b: abs(r - 255) <= 15 and abs(g - 210) <= 25 and b < 130)
speed_y = cnt(0, 120, 300, 360, lambda r, g, b: abs(r - 255) <= 15 and abs(g - 210) <= 25 and b < 130)
boost_y = cnt(420, 505, 250, 365, lambda r, g, b: abs(r - 255) <= 15 and abs(g - 210) <= 25 and b < 130)
boost_n = cnt(420, 505, 250, 365, lambda r, g, b: abs(r - 23) <= 10 and abs(g - 48) <= 12 and abs(b - 107) <= 14)
chk("HUD SCORE white", score_w, 100)
chk("HUD SCORE yellow", score_y, 300)
chk("HUD speed/km/h yellow", speed_y, 500)
chk("HUD BOOST yellow", boost_y, 800)
chk("HUD BOOST navy", boost_n, 400)

print("PIXEL_RESULT frame150 512x384 fails=%d" % fails)
sys.exit(0 if fails == 0 else 1)
PY

cat > "$OUT/check_visual.py" <<'PY'
import pathlib, sys
d = pathlib.Path(sys.argv[1])
base = sys.argv[2]
nsamples = int(sys.argv[3])
files = sorted(d.glob(base + ".f*"))
if len(files) != nsamples:
    print("expected %d sampled PPMs, found %d" % (nsamples, len(files)))
    sys.exit(1)
blank = white = 0
min_cl = 999; max_cl = 0; cl_sum = 0
min_px = 255; max_px = 0
prev = None; distinct = 0
for p in files:
    raw = p.read_bytes()
    hdr = b"P6\n512 384\n255\n"
    if not raw.startswith(hdr):
        print("%s: bad PPM header" % p.name); sys.exit(1)
    rgb = raw[len(hdr):]
    if len(rgb) != 512 * 384 * 3:
        print("%s: bad payload" % p.name); sys.exit(1)
    clusters = set()
    lo = 255; hi = 0; nz = 0
    for j in range(0, len(rgb), 3):
        r, g, b = rgb[j], rgb[j + 1], rgb[j + 2]
        clusters.add((r >> 5, g >> 5, b >> 5))
        m = max(r, g, b); mn = min(r, g, b)
        if m > hi: hi = m
        if mn < lo: lo = mn
        if m > 0: nz += 1
    c = len(clusters)
    min_cl = min(min_cl, c); max_cl = max(max_cl, c); cl_sum += c
    min_px = min(min_px, lo); max_px = max(max_px, hi)
    if nz == 0 or (hi - lo) < 4: blank += 1
    if lo >= 245: white += 1
    if rgb != prev: distinct += 1
    prev = rgb
print("VISUAL frames=%d size=512x384 blank=%d white=%d clusters_min=%d clusters_max=%d clusters_avg=%.1f pixel_min=%d pixel_max=%d distinct_frames=%d"
      % (len(files), blank, white, min_cl, max_cl, cl_sum / len(files), min_px, max_px, distinct))
sys.exit(0 if blank == 0 and white == 0 and min_cl >= 4 and distinct >= 2 else 1)
PY

# wait for every launched job
wait

# ---------------------------------------------------------------------------
echo "-- [3] four-tier results: Zig VM / WASM / C AOT / LLVM AOT (300 frames, seeds 7 and 8)"
check_seed() {
    local seed="$1"
    local vm="$OUT/h_vm_seed$seed.txt" wa="$OUT/h_wasm_seed$seed.txt"
    local cc="$OUT/h_c_seed$seed.txt" ll="$OUT/h_ll_seed$seed.txt"
    local okall=1 why=""
    for label in vm wasm c ll; do
        f="$OUT/h_${label}_seed$seed.txt"
        if [ ! -s "$f" ]; then okall=0; why="$label hashes missing"; continue; fi
        n=$(wc -l < "$f")
        [ "$n" -eq "$FRAMES" ] || { okall=0; why="$label lines=$n"; }
        rc="$OUT/run_${label}_seed$seed.rc"
        if [ -f "$rc" ] && [ "$(cat "$rc")" != "0" ]; then okall=0; why="$label rc=$(cat "$rc")"; fi
    done
    if [ $okall -eq 1 ] && python3 - "$vm" "$wa" "$cc" "$ll" "$FRAMES" > "$OUT/chain_seed$seed.log" 2>&1 <<'PY'
import pathlib, sys
fs = [pathlib.Path(p).read_text().strip().upper().splitlines() for p in sys.argv[1:5]]
frames = int(sys.argv[5])
assert all(len(x) == frames for x in fs), "line counts %s" % [len(x) for x in fs]
mism = 0
for i in range(frames):
    if not (fs[0][i] == fs[1][i] == fs[2][i] == fs[3][i]):
        mism += 1
        if mism <= 4:
            print("DIFF frame %d vm=%s wasm=%s c=%s llvm=%s" % (i + 1, fs[0][i], fs[1][i], fs[2][i], fs[3][i]))
print("CHAIN seed=%s frames=%d first=%s last=%s mismatches=%d" % (sys.argv[1].split("_")[-1].split(".")[0], frames, fs[0][0], fs[0][-1], mism))
sys.exit(0 if mism == 0 else 1)
PY
    then
        ok "seed $seed 4-tier chain: $(cat "$OUT/chain_seed$seed.log" | tail -1) (Zig VM == WASM == C AOT == LLVM AOT)"
    else
        bad "seed $seed 4-tier chain failed: $why"; tail -4 "$OUT/chain_seed$seed.log" 2>/dev/null >&2
    fi
    end_vm=$(tail -1 "$vm" 2>/dev/null | tr 'a-f' 'A-F')
    end_wa=$(tail -1 "$wa" 2>/dev/null | tr 'a-f' 'A-F')
    end_cc=$(tail -1 "$cc" 2>/dev/null | tr 'a-f' 'A-F')
    end_ll=$(tail -1 "$ll" 2>/dev/null | tr 'a-f' 'A-F')
    if [ -n "$end_vm" ] && [ "$end_vm" = "$end_wa" ] && [ "$end_vm" = "$end_cc" ] && [ "$end_vm" = "$end_ll" ]; then
        ok "seed $seed final wyhash state hash = 0x$end_vm (VM, WASM, C AOT, LLVM AOT identical)"
    else
        bad "seed $seed end hash differs: vm=$end_vm wasm=$end_wa c=$end_cc llvm=$end_ll"
    fi
    log="$OUT/run_c_seed$seed.log"
    if grep -q "ALL $FRAMES FRAMES BIT-IDENTICAL" "$log" 2>/dev/null && grep -qi "FINAL abi interp=$end_vm aot=$end_cc" "$log" 2>/dev/null; then
        ok "seed $seed C AOT two-pass interp == AOT ($(grep '^FINAL abi' "$log" | tail -1))"
    else
        bad "seed $seed C AOT two-pass proof missing/mismatch"; tail -4 "$log" 2>/dev/null >&2
    fi
    log="$OUT/run_ll_seed$seed.log"
    if grep -q "ALL $FRAMES FRAMES BIT-IDENTICAL" "$log" 2>/dev/null && grep -qi "FINAL abi interp=$end_vm aot=$end_ll" "$log" 2>/dev/null; then
        ok "seed $seed LLVM AOT two-pass interp == AOT ($(grep '^FINAL abi' "$log" | tail -1))"
    else
        bad "seed $seed LLVM AOT two-pass proof missing/mismatch"; tail -4 "$log" 2>/dev/null >&2
    fi
}
check_seed 7
check_seed 8

for seed in 7 8; do
    log="$OUT/run_vm_seed$seed.log"
    if [ "$(cat "$OUT/run_vm_seed$seed.rc" 2>/dev/null)" = "0" ] && grep -q 'js: error=0' "$log" && grep -q "frames_presented=$FRAMES" "$log"; then
        ok "seed $seed Zig VM runner: js error=0 frames_presented=$FRAMES"
    else
        bad "seed $seed Zig VM runner stats missing"; tail -4 "$log" >&2
    fi
    probe=$(grep -E '^simroot: ' "$log" | tail -1)
    tree=$(echo "$probe" | grep -oE 'tree=[0-9A-F]+' | cut -d= -f2)
    full=$(echo "$probe" | grep -oE 'full=[0-9A-F]+' | cut -d= -f2)
    win=$(echo "$probe" | grep -oE 'windows=[0-9]+' | cut -d= -f2)
    if echo "$probe" | grep -q 'tree_eq_full=true' && [ -n "$tree" ] && [ "$tree" = "$full" ] && [ "${win:-0}" -ge 300 ]; then
        ok "seed $seed 4 KiB Merkle root tree == full == 0x$tree over windows=$win"
    else
        bad "seed $seed 4 KiB Merkle root mismatch/missing: $probe"
    fi
done

# ---------------------------------------------------------------------------
echo "-- [4] rollback parity (WASM + native C ABI): save0 -> 60 -> load -> 60 == 60; step61 differs"
wrc=$(cat "$OUT/rollback_wasm.rc" 2>/dev/null || echo missing)
nrc=$(cat "$OUT/rollback_native.rc" 2>/dev/null || echo missing)
if [ "$wrc" = "0" ] && grep -q 'wasm_rollback_parity=1' "$OUT/rollback_wasm.log" \
   && grep -q 'step61_differs=1' "$OUT/rollback_wasm.log"; then
    ok "WASM rollback: $(cat "$OUT/rollback_wasm.log")"
else
    bad "WASM rollback failed (rc=$wrc)"; tail -4 "$OUT/rollback_wasm.log" >&2
fi
if [ "$nrc" = "0" ] && grep -q 'native_rollback_parity=1' "$OUT/rollback_native.log" \
   && grep -q 'step61_differs=1' "$OUT/rollback_native.log"; then
    ok "native C ABI rollback: $(cat "$OUT/rollback_native.log")"
else
    bad "native C ABI rollback failed (rc=$nrc)"; tail -4 "$OUT/native_rb_build.log" "$OUT/rollback_native.log" >&2
fi
w60=$(grep -oE 'save0_step60=0x[0-9A-F]+' "$OUT/rollback_wasm.log" 2>/dev/null | cut -d= -f2)
w61=$(grep -oE 'step61=0x[0-9A-F]+' "$OUT/rollback_wasm.log" 2>/dev/null | tail -1 | cut -d= -f2)
n60=$(grep -oE 'save0_step60=0x[0-9A-F]+' "$OUT/rollback_native.log" 2>/dev/null | cut -d= -f2)
n61=$(grep -oE 'step61=0x[0-9A-F]+' "$OUT/rollback_native.log" 2>/dev/null | tail -1 | cut -d= -f2)
if [ -n "$w60" ] && [ "$w60" = "$n60" ] && [ -n "$w61" ] && [ "$w61" = "$n61" ] && [ "$w61" != "$w60" ]; then
    ok "rollback hashes agree across WASM and native: step60=$n60 step61=$n61 (step61 != step60)"
else
    bad "rollback hashes differ/vacuous: wasm=$w60/$w61 native=$n60/$n61"
fi

# ---------------------------------------------------------------------------
echo "-- [5] frame 150 pixel regions + visual sanity"
prc=$(cat "$OUT/run_vm_seed7.rc" 2>/dev/null || echo missing)
if [ "$prc" = "0" ] && [ -s "$OUT/f150_seed7.ppm" ]; then
    python3 "$OUT/check_pixels.py" "$OUT/f150_seed7.ppm" > "$OUT/pixels.log" 2>&1
    pxrc=$?
    if [ $pxrc -eq 0 ]; then
        ok "frame150 512x384 pixel regions all pass ($(tail -1 "$OUT/pixels.log"))"
        while IFS= read -r line; do echo "  $line"; done < "$OUT/pixels.log"
    else
        bad "frame150 pixel region check failed"; cat "$OUT/pixels.log" >&2
    fi
else
    bad "frame150 PPM missing (runner rc=$prc)"
fi

python3 "$OUT/check_visual.py" "$OUT" "f150_seed7.ppm" 11 > "$OUT/visual.log" 2>&1
vrc=$?
if [ $vrc -eq 0 ]; then
    ok "visual: $(cat "$OUT/visual.log")"
else
    bad "visual sanity failed: $(cat "$OUT/visual.log")"
fi

# ---------------------------------------------------------------------------
echo "-- [6] RG10: game FS Zig @Vector(8,f32) vs naga-validated WGSL"
if [ -s "$OUT/FS.wgsl" ] && [ -s "$OUT/FS.nodes" ] && [ -x "$OUT/dom_rg10_probe" ]; then
    node scripts/wgsl_frag_rg10.mjs "$OUT/FS.wgsl" "$OUT/rg_node.bin" > "$OUT/rg_node.log" 2>&1
    rgn=$?
    "$OUT/dom_rg10_probe" "$OUT/FS.nodes" "$OUT/rg_zig.bin" turbo-fs > "$OUT/rg_zig.log" 2>&1
    rgz=$?
    if [ $rgn -eq 0 ] && [ $rgz -eq 0 ] && [ -s "$OUT/rg_node.bin" ] && [ -s "$OUT/rg_zig.bin" ] \
       && cmp -s "$OUT/rg_node.bin" "$OUT/rg_zig.bin"; then
        ok "RG10 game FS 0-diff over 8 samples: $(cat "$OUT/rg_node.log" | tr -d '\n') / $(grep dom_v8 "$OUT/rg_zig.log" | tr -d '\n')"
    else
        bad "RG10 game FS parity mismatch (node rc=$rgn zig rc=$rgz)"
    fi
    python3 - "$OUT/FS.wgsl" "$OUT/FS_bad.wgsl" > "$OUT/sab_wgsl.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes()
old = b"0.52"; new = b"0.26"
assert base.count(old) == 1, "WGSL literal 0.52 not unique/found"
txt = base.replace(old, new, 1)
assert txt != base
dst.write_bytes(txt)
print("SABOTAGE WGSL literal 0.52 -> 0.26 sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
    if [ $? -eq 0 ] && node scripts/wgsl_frag_rg10.mjs "$OUT/FS_bad.wgsl" "$OUT/rg_bad.bin" > "$OUT/rg_bad.log" 2>&1 \
       && [ -s "$OUT/rg_bad.bin" ] && ! cmp -s "$OUT/rg_node.bin" "$OUT/rg_bad.bin" && ! cmp -s "$OUT/rg_zig.bin" "$OUT/rg_bad.bin"; then
        ok "RG10 anti-vacuous: $(cat "$OUT/sab_wgsl.log"); parity broken (bad != node != zig)"
    else
        bad "WGSL sabotage did not break RG10 parity"
    fi
else
    bad "RG10 inputs/probe missing"
fi

# ---------------------------------------------------------------------------
echo "-- [7] tampered-colour sabotage: build from compromised byte and fail pixel check"
sbrc=$(cat "$OUT/sab.rc" 2>/dev/null || echo missing)
if [ "$sbrc" = "0" ] && [ -s "$OUT/tampered_f150.ppm" ] && source_ok "$SRC"; then
    python3 "$OUT/check_pixels.py" "$OUT/tampered_f150.ppm" > "$OUT/tampered_pixels.log" 2>&1
    tprc=$?
    if [ $tprc -ne 0 ] && grep -q '^FAIL: asphalt road' "$OUT/tampered_pixels.log"; then
        ok "SABOTAGE road colour byte landed (source sha still pinned, tampered cart built and ran 151f); pixel check FAILED: $(grep '^FAIL: asphalt road' "$OUT/tampered_pixels.log" | head -1)"
    else
        bad "tampered-colour cart did not fail the asphalt/road pixel check (rc=$tprc)"
    fi
else
    bad "tampered-colour cart build/run failed (rc=$sbrc)"; tail -4 "$OUT/sab_front.log" "$OUT/sab_build.log" "$OUT/sab_run.log" >&2
fi

# ---------------------------------------------------------------------------
echo "-- [8] timing: median of 5 runs with spread (runner + WASM)"
python3 - "$OUT/runner" "$OUT/game.libyte" "$OUT/movie_seed7.txt" "$OUT/lila.wasm" "$ROOT" "$OUT" > "$OUT/timing.log" 2>&1 <<'PY'
import os, statistics, subprocess, sys, time
runner, cart, movie, wasm, root, out = sys.argv[1:7]
def measure(cmd, cwd, label, env=None):
    samples = []
    for _ in range(5):
        t0 = time.perf_counter()
        r = subprocess.run(cmd, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
        dt = (time.perf_counter() - t0) * 1000.0
        if r.returncode != 0:
            sys.exit("timing run failed rc=%d" % r.returncode)
        samples.append(dt)
    med = statistics.median(samples)
    spread = max(samples) - min(samples)
    print("TIMING %s runs=%d frames=5 median_ms=%.2f min_ms=%.2f max_ms=%.2f spread_ms=%.2f samples_ms=%s" % (
        label, len(samples), med, min(samples), max(samples), spread,
        ",".join("%.2f" % s for s in samples)))
    if med <= 0 or min(samples) <= 0 or max(samples) < med:
        sys.exit("invalid timing measurement")
run_cmd = [runner, cart, "--noauto", "--no-audio", "--frames", "5", "--movie", movie, "--state-hash-abi"]
wa_env = dict(os.environ, LILA_WASM=wasm)
wa_cmd = ["node", root + "/scripts/wasm_diff.mjs", cart, "5", "5", "--movie", movie]
measure(run_cmd, out, "runner")
measure(wa_cmd, root, "wasm_node", wa_env)
print("TIMING_OK median_of_5_with_spread=1")
PY
trc=$?
if [ $trc -eq 0 ] && grep -q '^TIMING_OK ' "$OUT/timing.log"; then
    while IFS= read -r line; do
        case "$line" in TIMING\ *) ok "$line" ;; esac
    done < "$OUT/timing.log"
else
    bad "timing measurement failed"; tail -4 "$OUT/timing.log" >&2
fi

echo "== result: PASS $PASS  FAIL $FAIL =="
[ "$FAIL" -eq 0 ]

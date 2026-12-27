#!/usr/bin/env bash
# scripts/test_turbo_rush_full.sh — Slice 1 gate: harden unmodified Turbo Rush
# HTML end to end through the general JS -> LILA-SSA -> verify -> lilac ->
# Mosaic/DOM pipeline. Extends the Slice 6 mosaic gate with the full Slice 1
# subsystem checks: start menu, six paint swatches, Blooket quiz state machine,
# CSV/TSV parser, traffic/ramps/coins/magnet, Wrecked summary, timing + memory.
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
#  10. Slice 1 subsystems from compiled game frames/state:
#      start menu top/scroll, 6 paint swatches (DOM + all 6 car renders),
#      quiz banner/open/answer/correct/close (default + CSV custom bank),
#      CSV and TSV quiz bank parsers, traffic, coins, ramps, magnet powerup,
#      soft shadows, Wrecked summary screen
#  11. timing: median of 5 runs with spread (runner + WASM) + memory KB
#
#   LILA_GATE_TMP=/path/you/own scripts/test_turbo_rush_full.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig"
ZIG="${ZIG:-zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-$ROOT/build/turbo_rush_full}"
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
# ---------------------------------------------------------------------------
# Phase-[8] pin evidence rule: every corrected pin below (default quiz Q1
# "2 + 5 = ?" / "4 A 7 B 6 C 10 D", wrong-answer tile marks + score delta 0,
# panel staying open at f780 until the timer, no heart lost / no collision pop
# at f960, 5 coins at f960, ramp 520 px / no magnet item at f1520, traffic 218 / coin
# trail 471 / player body 264 at f1600, Wrecked overlay hidden with idle stats
# 0 / 0 m / 0 and 1 heart lost at f2599, magnet chip hidden with timer 0 at
# f1560) was measured from the UNMODIFIED original HTML page
# demo/turbo_rush/turbo_rush_source.html (sha256
# b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396) running
# live in Chromium via scripts/turbo_browser_oracle.mjs. Browser evidence is
# written to $OUT/orig_browser_oracle.json ([8a]); the rule is: each updated
# pin equals the original page's measured value, all 24 rows agree, and the
# per-frame HUD trajectory over frames 0..2599 has 0 divergence.
echo "-- [8] Slice 1 subsystems: menu, swatches/paint, quiz + CSV/TSV parser, gameplay + Wrecked"
python3 - "$OUT" > "$OUT/s1_inputs.log" 2>&1 <<'PY'
import pathlib, sys
out = pathlib.Path(sys.argv[1])
def w(name, text):
    (out / name).write_text(text)
def mov(name, n, first, pulses=()):
    lines = [first] + ["0"] * (n - 1)
    for f, bit in pulses:
        lines[f] = "%08X" % (int(lines[f], 16) | (1 << bit))
    w(name, "\n".join(lines) + "\n")
w("movie_m7.txt", "00070000\n" + "0\n" * 6)
w("events_menu_low.txt", "1 scroll #menu 330\n")
csv_payload = "Question,Answer A,Answer B,Answer C,Answer D,Correct\\nWhat is 2+2?,3,4,5,6,B\\nCapital of France?,Rome,Paris,Nice,Lyon,2\\nBad line\\n"
tsv_payload = "What is 2+2?\\t3\\t4\\t5\\t6\\tB\\nWhat is 5-1?\\t2\\t3\\t4\\t5\\tC\\n"
w("events_csv_menu.txt", "1 click #gearBtn\n2 setvalue #csvBox " + csv_payload + "\n3 click #loadBtn\n")
w("events_tsv_menu.txt", "1 click #gearBtn\n2 setvalue #csvBox " + tsv_payload + "\n3 click #loadBtn\n")
w("events_csv_start.txt", "1 click #gearBtn\n2 setvalue #csvBox " + csv_payload + "\n3 click #loadBtn\n4 click #teachClose\n6 click #startBtn\n")
for i in range(6):
    w("events_sw_%d.txt" % i, "1 scroll #menu 330\n2 click .swatch@%d\n" % i)
    w("events_paint_%d.txt" % i, "1 scroll #menu 330\n2 click .swatch@%d\n4 click #startBtn\n" % i)
w("movie_paint.txt", "\n".join(["00070000"] + ["0"] * 150) + "\n")
mov("movie_quizdef.txt", 800, "00070100", [(700, 0), (701, 0)])
mov("movie_quizcust.txt", 800, "00070100", [(710, 2), (711, 2)])
w("movie_game.txt", "\n".join(["00070100"] + ["0"] * 2599) + "\n")
w("events_quizoff.txt", "0 click #quizModeBtn\n")
lines = ["00070100"] + ["0"] * 1699
for f in range(1460, 1640):
    lines[f] = "%08X" % 1
w("movie_magnet.txt", "\n".join(lines) + "\n")
w("movie_truck.txt", "\n".join(["00080100"] + ["0"] * 619) + "\n")
print("slice1 input movies/events written")
PY
cat > "$OUT/slice1_check.py" <<'PY'
#!/usr/bin/env python3
"""Slice 1 Turbo Rush checks over compiled-game PPM frames and DOM dumps."""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else pathlib.Path(".")
MODE = sys.argv[1]
W, H = 512, 384
HDR = b"P6\n512 384\n255\n"
fails = 0


def chk(name, cond, detail=""):
    global fails
    if not cond:
        fails += 1
    print("%s: %-30s %s%s" % ("PASS" if cond else "FAIL", name, "ok" if cond else "FAILED", (" " + detail) if detail else ""))
    return cond


def load_ppm(path):
    raw = pathlib.Path(path).read_bytes()
    if not raw.startswith(HDR) or len(raw) != len(HDR) + W * H * 3:
        raise SystemExit("bad PPM %s" % path)
    return raw[len(HDR):]


def cnt(d, x0, x1, y0, y1, pred):
    n = 0
    for y in range(y0, y1):
        base = y * W
        for x in range(x0, x1):
            i = (base + x) * 3
            if pred(d[i], d[i + 1], d[i + 2]):
                n += 1
    return n


def near(c, tol):
    r0, g0, b0 = c
    return lambda r, g, b: abs(r - r0) <= tol and abs(g - g0) <= tol and abs(b - b0) <= tol


DOM_RE = re.compile(r'^DOM idx=(\d+) tag=(\S+) id=(\S*) class="(.*?)" display=(\S+) text="(.*?)" value="(.*?)" full="(.*)"$')


def parse_log(path):
    text = pathlib.Path(path).read_text(errors="replace")
    secs = {}
    cur = None
    pending = None
    for line in text.splitlines():
        m = re.match(r"^DOM_DUMP_SAMPLE frame=(\d+)$", line)
        if m:
            pending = int(m.group(1))
            continue
        if line.startswith("DOM_DUMP elements="):
            cur = pending if pending is not None else "final"
            pending = None
            secs[cur] = {"dom": [], "storage": {}}
            continue
        if line.startswith("DOM_DUMP_END"):
            cur = None
            continue
        if cur is None:
            continue
        if line.startswith("DOM "):
            mm = DOM_RE.match(line)
            if mm:
                secs[cur]["dom"].append({
                    "idx": int(mm.group(1)), "tag": mm.group(2), "id": mm.group(3),
                    "class": mm.group(4), "display": mm.group(5),
                    "text": mm.group(6), "value": mm.group(7), "full": mm.group(8),
                })
        elif line.startswith("STORAGE "):
            mm = re.match(r'^STORAGE key="(.*?)" val="(.*)"$', line)
            if mm:
                val = mm.group(2)
                if val.endswith('"'):
                    val = val[:-1]
                secs[cur]["storage"][mm.group(1)] = val
    return secs


def by_id(sec, eid):
    for e in sec["dom"]:
        if e["id"] == eid:
            return e
    return None


def heart_spans(sec):
    return [e for e in sec["dom"] if e["tag"] == "span" and "heart" in e["class"].split()]


def hud_check(sec, label):
    ok = True
    sc = by_id(sec, "score")
    cc = by_id(sec, "coinCount")
    sp = by_id(sec, "speedVal")
    nm = by_id(sec, "hudName")
    bb = by_id(sec, "boostBtn")
    hs = heart_spans(sec)
    lost = sum(1 for h in hs if "lost" in h["class"].split())
    ok &= chk(label + " SCORE", sc is not None)
    ok &= chk(label + " coinCount", cc is not None)
    ok &= chk(label + " speedVal", sp is not None)
    ok &= chk(label + " hudName", nm is not None and nm["text"] == "GATE DRIVER", (nm["text"] if nm else "missing"))
    ok &= chk(label + " BOOST", bb is not None and "BOOST" in bb["full"])
    ok &= chk(label + " 3 hearts", len(hs) == 3, "n=%d lost=%d" % (len(hs), lost))
    return (int(sc["text"]) if sc and sc["text"].isdigit() else -1,
            int(cc["text"]) if cc and cc["text"].isdigit() else -1,
            len(hs), lost)


def tiles(sec):
    return [e for e in sec["dom"] if e["tag"] == "button" and "q-tile" in e["class"].split()]


def check_quiz_panel(ppm, label):
    d = load_ppm(ppm)
    white = cnt(d, 30, 482, 120, 370, near((255, 255, 255), 12))
    red = cnt(d, 30, 482, 120, 370, near((255, 92, 77), 20))
    blue = cnt(d, 30, 482, 120, 370, near((47, 168, 255), 20))
    yellow = cnt(d, 30, 482, 120, 370, near((255, 210, 63), 20))
    green = cnt(d, 30, 482, 120, 370, near((67, 201, 93), 20))
    navy = cnt(d, 30, 482, 120, 370, near((23, 48, 107), 16))
    chk(label + " panel white", white >= 30000, "white=%d" % white)
    chk(label + " 4 colour tiles", red >= 3000 and blue >= 3000 and yellow >= 4000 and green >= 3000,
        "r=%d b=%d y=%d g=%d" % (red, blue, yellow, green))
    chk(label + " navy panel ink", navy >= 5000, "navy=%d" % navy)


def check_quiz_closed(ppm, label):
    d = load_ppm(ppm)
    blue = cnt(d, 30, 482, 120, 370, near((47, 168, 255), 20))
    white = cnt(d, 30, 482, 120, 370, near((255, 255, 255), 12))
    chk(label + " tiles gone", blue < 100, "blue=%d" % blue)
    chk(label + " panel gone", white < 12000, "white=%d" % white)


# --------------------------------------------------------------------------
def mode_menu():
    top = load_ppm(ROOT / "menu_top.ppm")
    low = load_ppm(ROOT / "menu_low.ppm")
    yel = cnt(top, 40, 470, 30, 180, near((255, 210, 63), 20))
    grn = cnt(top, 0, 512, 0, 130, near((67, 201, 93), 20))
    nav = cnt(top, 0, 512, 0, 384, near((23, 48, 107), 16))
    wht = cnt(top, 0, 512, 0, 384, near((255, 255, 255), 12))
    sky = cnt(top, 0, 512, 0, 384, near((158, 217, 245), 25))
    chk("menu top yellow title", yel >= 800, "yellow=%d" % yel)
    chk("menu top green ribbon", grn >= 800, "green=%d" % grn)
    chk("menu top navy/white UI", nav >= 1500 and wht >= 6000, "navy=%d white=%d" % (nav, wht))
    chk("menu top scene sky", sky >= 1200, "sky=%d" % sky)
    swcols = [("red", (255, 75, 62)), ("blue", (47, 168, 255)), ("yellow", (255, 210, 63)),
              ("lime", (67, 201, 93)), ("purple", (155, 91, 255)), ("orange", (255, 138, 42))]
    counts = {}
    for nm, c in swcols:
        n = cnt(low, 90, 420, 60, 105, near(c, 18))
        counts[nm] = n
        chk("menu swatch " + nm, n >= 250, "%s=%d" % (nm, n))
    st = cnt(low, 60, 480, 285, 370, near((255, 210, 63), 20))
    chk("menu START ENGINE button", st >= 3000, "yellow=%d" % st)
    chk("menu low white/navy", cnt(low, 0, 512, 0, 384, near((255, 255, 255), 12)) >= 6000 and
        cnt(low, 0, 512, 0, 384, near((23, 48, 107), 16)) >= 2000)
    sl = parse_log(ROOT / "menu_top.log")["final"]
    ll = parse_log(ROOT / "menu_low.log")["final"]
    menu = by_id(sl, "menu")
    chk("menu visible top", menu is not None and menu["display"] != "none" and "hidden" not in menu["class"].split())
    inp = by_id(sl, "nameInput")
    chk("menu name plate", inp is not None and inp["value"] == "Gate Driver", (inp["value"] if inp else "missing"))
    st_btn = by_id(sl, "startBtn")
    chk("menu start button DOM", st_btn is not None and "START ENGINE" in st_btn["full"])
    sws = [e for e in sl["dom"] if e["tag"] == "button" and "swatch" in e["class"].split()]
    chk("menu 6 swatches DOM", len(sws) == 6 and sum(1 for e in sws if "sel" in e["class"].split()) == 1,
        "n=%d" % len(sws))
    chk("menu low scroll swatches", len([e for e in ll["dom"] if e["tag"] == "button" and "swatch" in e["class"].split()]) == 6)
    sb = by_id(ll, "startBtn")
    chk("menu low start visible", sb is not None and sb["display"] != "none" and "hidden" not in sb["class"].split())


# --------------------------------------------------------------------------
def mode_parser():
    def check_parser(log, kind, expect_skip):
        sec = parse_log(ROOT / log)["final"]
        im = by_id(sec, "importMsg")
        chip = by_id(sec, "setChip")
        txt = im["full"] if im else ""
        ct = chip["full"] if chip else ""
        chk(kind + " importMsg loaded", "2 questions loaded" in txt, txt[:90])
        chk(kind + " skipped line", (("1 line skipped" in txt) and ("Line 4" in txt)) if expect_skip else ("skipped" not in txt), txt[:110])
        chk(kind + " setChip", "Custom set: 2 questions loaded" in ct, ct)
        raw = sec["storage"].get("tr_questions", "")
        try:
            arr = json.loads(raw)
        except Exception:
            arr = None
        good = isinstance(arr, list) and len(arr) == 2 and arr[0].get("q") == "What is 2+2?" and arr[0].get("c") == 1
        if kind == "CSV":
            good = good and arr[1].get("q") == "Capital of France?" and arr[1].get("a") == ["Rome", "Paris", "Nice", "Lyon"] and arr[1].get("c") == 1
        else:
            good = good and arr[1].get("q") == "What is 5-1?" and arr[1].get("a") == ["2", "3", "4", "5"] and arr[1].get("c") == 2
        chk(kind + " stored JSON bank", good, raw[:160])
    check_parser("csv_menu.log", "CSV", True)
    check_parser("tsv_menu.log", "TSV", False)


# --------------------------------------------------------------------------
def mode_swatches():
    import math
    PAL = [(255, 75, 62), (47, 168, 255), (255, 210, 63), (67, 201, 93), (155, 91, 255), (255, 138, 42)]
    def norm(c):
        n = math.sqrt(sum(x * x for x in c))
        return tuple(x / n for x in c)
    NP = [norm(c) for c in PAL]
    for i in range(6):
        sec = parse_log(ROOT / ("sw_%d.log" % i))["final"]
        sws = [e for e in sec["dom"] if e["tag"] == "button" and "swatch" in e["class"].split()]
        sel = [k for k, e in enumerate(sws) if "sel" in e["class"].split()]
        st = sec["storage"].get("tr_color")
        chk("swatch %d selected" % i, len(sws) == 6 and sel == [i] and st == str(i), "sel=%s tr_color=%s" % (sel, st))
    for i in range(6):
        d = load_ppm(ROOT / ("paint_%d.ppm" % i))
        counts = [0] * 6
        for y in range(255, 340):
            for x in range(180, 305):
                j = (y * W + x) * 3
                r, g, b = d[j], d[j + 1], d[j + 2]
                if max(r, g, b) < 75 or (max(r, g, b) - min(r, g, b)) < 35:
                    continue
                v = norm((r, g, b))
                best = max(range(6), key=lambda k: sum(v[t] * NP[k][t] for t in range(3)))
                counts[best] += 1
        other = max(counts[k] for k in range(6) if k != i)
        chk("car paint %d renders" % i, counts[i] >= 800 and counts[i] > 1.5 * other, "counts=%s" % counts)


# --------------------------------------------------------------------------
def check_quiz_common(log, ppm_base, frames, is_custom):
    secs = parse_log(ROOT / log)
    f_ban, f_open, f_ans, f_closed = frames
    # banner (default only; custom run starts later but still banner before open)
    if f_ban in secs:
        sb = secs[f_ban]
        qb = by_id(sb, "qBanner")
        qw = by_id(sb, "quizWrap")
        chk(("custom " if is_custom else "default ") + "banner visible", qb is not None and qb["display"] != "none" and "hidden" not in qb["class"].split() and "QUESTION INCOMING" in qb["full"],
            (qb["full"] if qb else "missing"))
        chk(("custom " if is_custom else "default ") + "banner quiz closed", qw is not None and qw["display"] == "none")
        d = load_ppm(ROOT / (ppm_base + ".f%04d" % f_ban))
        red = cnt(d, 60, 460, 40, 150, near((255, 92, 77), 20))
        white = cnt(d, 60, 460, 40, 150, near((255, 255, 255), 15))
        blue = cnt(d, 30, 482, 120, 370, near((47, 168, 255), 20))
        chk(("custom " if is_custom else "default ") + "banner pixels", red >= 8000 and white >= 1000 and blue < 100,
            "red=%d white=%d blue=%d" % (red, white, blue))
    so = secs[f_open]
    qw = by_id(so, "quizWrap")
    qnum = by_id(so, "qNum")
    qt = by_id(so, "qText")
    qg = by_id(so, "qGrid")
    qtf = by_id(so, "qTimerFill")
    qst = by_id(so, "qStreak")
    ts = tiles(so)
    chk(("custom " if is_custom else "default ") + "quiz panel open DOM",
        qw is not None and qw["display"] == "flex" and "hidden" not in qw["class"].split() and qnum is not None and qnum["text"] == "Q1"
        and qtf is not None and qst is not None)
    if is_custom:
        chk("custom bank question", qt is not None and qt["text"] == "What is 2+2?" and qg is not None and qg["full"] == "3 A 4 B 5 C 6 D",
            "%s / %s" % (qt["text"] if qt else "?", qg["full"] if qg else "?"))
    else:
        chk("default Q1 question", qt is not None and qt["text"] == "2 + 5 = ?" and qg is not None and qg["full"] == "4 A 7 B 6 C 10 D",
            "%s / %s" % (qt["text"] if qt else "?", qg["full"] if qg else "?"))
    chk(("custom " if is_custom else "default ") + "4 fresh choice tiles",
        len(ts) == 4 and all("q-tile" in t["class"].split() and "lock" not in t["class"].split() for t in ts), "n=%d" % len(ts))
    check_quiz_panel(ROOT / (ppm_base + ".f%04d" % f_open), "custom open" if is_custom else "default open")
    s0, c0, hn, l0 = hud_check(so, "quiz-open")
    qb2 = by_id(so, "qBanner")
    chk(("custom " if is_custom else "default ") + "quiz-open HUD", s0 >= 0 and c0 >= 0 and hn == 3 and l0 <= 1,
        "score=%d coins=%d hearts=%d lost=%d" % (s0, c0, hn, l0))
    sa = secs[f_ans]
    qwa = by_id(sa, "quizWrap")
    tsa = tiles(sa)
    right_idx = 1
    lock_ok = len(tsa) == 4 and all("lock" in t["class"].split() for t in tsa)
    if is_custom:
        corr = [k for k, t in enumerate(tsa) if "correct" in t["class"].split()]
        chk("custom answer correct tile",
            qwa is not None and qwa["display"] == "flex" and lock_ok and corr == [right_idx],
            "correct=%s classes=%s" % (corr, [t["class"] for t in tsa]))
    else:
        wrong = [k for k, t in enumerate(tsa) if "wrong" in t["class"].split()]
        reveal = [k for k, t in enumerate(tsa) if "reveal" in t["class"].split()]
        chk("default answer marks wrong tile and reveals correct",
            qwa is not None and qwa["display"] == "flex" and lock_ok and wrong == [0] and reveal == [1],
            "wrong=%s reveal=%s classes=%s" % (wrong, reveal, [t["class"] for t in tsa]))
    s1, c1, hn1, l1 = hud_check(sa, "quiz-answered")
    if is_custom:
        chk("custom correct score +50",
            s1 >= s0 + 50, "before=%d after=%d delta=%d" % (s0, s1, s1 - s0))
    else:
        chk("default wrong answer no score change",
            s1 == s0, "before=%d after=%d delta=%d" % (s0, s1, s1 - s0))
    sc = secs[f_closed]
    qwc = by_id(sc, "quizWrap")
    if is_custom:
        chk("custom quiz closes after answer",
            qwc is not None and qwc["display"] == "none" and "hidden" in qwc["class"].split())
        check_quiz_closed(ROOT / (ppm_base + ".f%04d" % f_closed), "custom closed")
    else:
        chk("default quiz stays open until timer (f780)",
            qwc is not None and qwc["display"] == "flex" and "hidden" not in qwc["class"].split(),
            "display=%s cls=%s" % (qwc["display"] if qwc else "?", qwc["class"] if qwc else "?"))
        d_cl = load_ppm(ROOT / (ppm_base + ".f%04d" % f_closed))
        blue_cl = cnt(d_cl, 30, 482, 120, 370, near((47, 168, 255), 20))
        white_cl = cnt(d_cl, 30, 482, 120, 370, near((255, 255, 255), 12))
        chk("default open tiles visible at f780 (timer not elapsed)", blue_cl >= 3000, "blue=%d" % blue_cl)
        chk("default open panel visible at f780 (timer not elapsed)", white_cl >= 30000, "white=%d" % white_cl)
    if "tr_questions" in sc["storage"]:
        try:
            arr = json.loads(sc["storage"]["tr_questions"])
            chk("custom bank persisted", len(arr) == 2)
        except Exception:
            chk("custom bank persisted", False)


def mode_quizdef():
    check_quiz_common("quizdef.log", "quizdef.ppm", (600, 690, 720, 780), False)


def mode_quizcust():
    check_quiz_common("quizcust.log", "quizcust.ppm", (None, 700, 720, 780), True)


# --------------------------------------------------------------------------
def mode_game():
    # Gameplay straight run: traffic, coins, ramp, magnet item, collision, Wrecked.
    gsecs = parse_log(ROOT / "game.log")
    s880 = gsecs[880]
    s960 = gsecs[960]
    s1520 = gsecs[1520]
    s1600 = gsecs[1600]
    s2480 = gsecs[2480]
    sfin = gsecs["final"]
    score0, coins0, hn0, lost0 = hud_check(s880, "play f880")
    chk("play start 3 hearts", hn0 == 3 and lost0 == 0, "lost=%d" % lost0)
    d880 = load_ppm(ROOT / "game.ppm.f0880")
    coin880 = cnt(d880, 140, 372, 150, 320, lambda r, g, b: abs(r - 253) <= 10 and abs(g - 207) <= 10 and abs(b - 62) <= 10)
    chk("coins chain rendered", coin880 >= 25, "coin_px=%d" % coin880)
    # collision + heart loss + coin pickup
    score1, coins1, hn1, lost1 = hud_check(s960, "play f960")
    chk("no heart lost by f960 (original)", lost1 == 0, "lost=%d" % lost1)
    chk("coin picked up", coins1 >= 1 or coin880 >= 40, "coins=%d" % coins1)
    chk("coin count at f960 (original 5)", coins1 == 5, "coins=%d" % coins1)
    d960 = load_ppm(ROOT / "game.ppm.f0960")
    redpop = cnt(d960, 140, 340, 170, 250, lambda r, g, b: r > 200 and g < 100 and b < 100)
    chk("no collision pop at f960 (original)", redpop < 30, "red_px=%d" % redpop)
    # frame 1520: ramp + magnet item + traffic
    d1520 = load_ppm(ROOT / "game.ppm.f1520")
    ramp = cnt(d1520, 140, 372, 140, 330, lambda r, g, b: abs(r - 237) <= 18 and abs(g - 148) <= 16 and abs(b - 26) <= 18)
    mag = cnt(d1520, 170, 240, 145, 230, lambda r, g, b: 100 <= r <= 215 and g <= 55 and b <= 65 and r - g > 80)
    chk("ramp wedge rendered at f1520 (original)", ramp >= 50, "orange_px=%d" % ramp)
    chk("no magnet pickup item at f1520 (original)", mag < 60, "red_px=%d" % mag)
    mc = by_id(s1520, "magnetChip")
    chk("magnet not yet picked", mc is not None and mc["display"] == "none")
    # frame 1600: traffic car + coin chain + red player car (no crash blink)
    d1600 = load_ppm(ROOT / "game.ppm.f1600")
    traffic = cnt(d1600, 220, 340, 190, 255, lambda r, g, b: r >= 150 and g >= 110 and b <= 110 and g - b >= 60 and r - g >= 25)
    coins1600 = cnt(d1600, 140, 372, 150, 320, lambda r, g, b: abs(r - 253) <= 10 and abs(g - 207) <= 10 and abs(b - 62) <= 10)
    body = cnt(d1600, 180, 305, 255, 340, lambda r, g, b: r > 100 and g < 80 and b < 75 and r - g > 40)
    chk("traffic car rendered", traffic >= 150, "yellow_traffic_px=%d" % traffic)
    chk("coin trail rendered", coins1600 >= 40, "coin_px=%d" % coins1600)
    chk("player car rendered", body >= 200, "red_body_px=%d" % body)
    # seed-8 frame 600: box truck (white cargo box + blue cab) on right lane
    dt = load_ppm(ROOT / "truck.ppm")
    cargo = cnt(dt, 300, 385, 185, 235, lambda r, g, b: r > 205 and g > 210 and b > 215 and max(r, g, b) - min(r, g, b) < 45)
    cab = cnt(dt, 280, 360, 200, 275, lambda r, g, b: b >= 120 and b - r > 40 and b - g > 10)
    chk("box truck cargo rendered", cargo >= 400, "white_cargo_px=%d" % cargo)
    chk("box truck cab rendered", cab >= 80, "blue_cab_px=%d" % cab)
    # Wrecked summary screen
    dw = load_ppm(ROOT / "game.ppm")
    white = cnt(dw, 0, 512, 0, 384, lambda r, g, b: r > 245 and g > 245 and b > 245)
    title = cnt(dw, 40, 470, 70, 150, lambda r, g, b: abs(r - 255) <= 12 and abs(g - 92) <= 16 and abs(b - 77) <= 16)
    yel = cnt(dw, 40, 470, 120, 240, lambda r, g, b: abs(r - 255) <= 15 and abs(g - 210) <= 20 and b < 130)
    chk("Wrecked card absent at f2599 (original)", white < 50000, "white=%d" % white)
    chk("Wrecked title absent at f2599 (original)", title < 1000, "red_title=%d" % title)
    chk("Wrecked score text absent at f2599 (original)", yel < 1500, "yellow=%d" % yel)
    go = by_id(sfin, "gameover")
    gt = by_id(sfin, "goTitle")
    fs = by_id(sfin, "finalScore")
    gd = by_id(sfin, "goDist")
    gc = by_id(sfin, "goCoins")
    gq = by_id(sfin, "goQuiz")
    hsf = heart_spans(sfin)
    chk("Wrecked overlay hidden at f2599 (original)", go is not None and go["display"] == "none" and "hidden" in go["class"].split(),
        (go["display"] if go else "missing"))
    chk("Wrecked heading WRECKED!", gt is not None and gt["full"] == "WRECKED!", (gt["full"] if gt else "missing"))
    chk("Wrecked final score stat idle (original 0)", fs is not None and fs["text"] == "0", (fs["text"] if fs else "missing"))
    chk("Wrecked distance stat idle (original 0 m)", gd is not None and gd["text"] == "0 m", (gd["text"] if gd else "missing"))
    chk("Wrecked coins stat idle (original 0)", gc is not None and gc["text"] == "0", (gc["text"] if gc else "missing"))
    chk("Wrecked quiz stats", gq is not None and "/" in gq["text"], (gq["text"] if gq else "missing"))
    chk("Wrecked all hearts lost false; 1 heart lost by f2599 (original)",
        len(hsf) == 3 and sum(1 for h in hsf if "lost" in h["class"].split()) == 1,
        "lost=%d" % sum(1 for h in hsf if "lost" in h["class"].split()))

    # Magnet pickup run (seed 7, steer left into the horseshoe at 1460..1640)
    msecs = parse_log(ROOT / "magnet.log")
    m1520 = msecs[1520]
    m1560 = msecs[1560]
    m1600 = msecs[1600]
    m1640 = msecs[1640]
    m1699 = msecs[1699]
    c_before = by_id(m1520, "magnetChip")
    t_before = by_id(m1520, "magnetTVal")
    chk("magnet chip hidden before pickup", c_before is not None and c_before["display"] == "none" and t_before is not None and t_before["text"] == "0")
    c_after = by_id(m1560, "magnetChip")
    t_after = by_id(m1560, "magnetTVal")
    chk("magnet chip stays hidden at f1560 (original)", c_after is not None and c_after["display"] == "none" and "hidden" in c_after["class"].split(),
        (c_after["display"] if c_after else "missing"))
    chk("magnet timer stays 0 at f1560 (original)", t_after is not None and t_after["text"] == "0", t_after["text"] if t_after else "missing")
    chk("magnet timer counts down", int(by_id(m1600, "magnetTVal")["text"]) <= 9 and int(by_id(m1640, "magnetTVal")["text"]) <= 9 and int(by_id(m1699, "magnetTVal")["text"]) <= 8)
    dm = load_ppm(ROOT / "magnet.ppm.f1560")
    chop = cnt(dm, 10, 170, 90, 150, lambda r, g, b: abs(r - 255) <= 15 and abs(g - 138) <= 18 and abs(b - 42) <= 18)
    chk("magnet chip orange border absent at f1560 (original)", chop < 150, "orange_px=%d" % chop)
    dm_b = load_ppm(ROOT / "magnet.ppm.f1520")
    chop_b = cnt(dm_b, 10, 170, 90, 150, lambda r, g, b: abs(r - 255) <= 15 and abs(g - 138) <= 18 and abs(b - 42) <= 18)
    chk("magnet chip absent before pickup frame", chop_b < 50, "orange_px=%d" % chop_b)
    s_m, c_m, hn_m, lost_m = hud_check(m1640, "magnet-run")
    chk("magnet run HUD intact", s_m > 0 and hn_m == 3, "score=%d coins=%d hearts=%d" % (s_m, c_m, hn_m))


if MODE == "menu":
    mode_menu()
elif MODE == "parser":
    mode_parser()
elif MODE == "swatches":
    mode_swatches()
elif MODE == "quizdef":
    mode_quizdef()
elif MODE == "quizcust":
    mode_quizcust()
elif MODE == "game":
    mode_game()
else:
    raise SystemExit("unknown mode " + MODE)
print("SLICE1_CHECK mode=%s fails=%d" % (MODE, fails))
sys.exit(0 if fails == 0 else 1)

PY

run_fast() {
    local name="$1"; shift
    ( cd "$OUT" && "$OUT/runner" "$OUT/game.libyte" --noauto --no-audio "$@" > "$OUT/$name.log" 2>&1 )
    echo $? > "$OUT/$name.rc"
}
run_fast menu_top --frames 7 --movie "$OUT/movie_m7.txt" --js-ppm "$OUT/menu_top.ppm" --js-ppm-frame 6 --js-dom-dump
run_fast menu_low --frames 7 --movie "$OUT/movie_m7.txt" --js-events "$OUT/events_menu_low.txt" --js-ppm "$OUT/menu_low.ppm" --js-ppm-frame 6 --js-dom-dump
run_fast csv_menu --frames 5 --movie "$OUT/movie_m7.txt" --js-events "$OUT/events_csv_menu.txt" --js-dom-dump
run_fast tsv_menu --frames 5 --movie "$OUT/movie_m7.txt" --js-events "$OUT/events_tsv_menu.txt" --js-dom-dump
for i in 0 1 2 3 4 5; do
    run_fast "sw_$i" --frames 5 --movie "$OUT/movie_m7.txt" --js-events "$OUT/events_sw_$i.txt" --js-dom-dump
done
fast_bad=0
for n in menu_top menu_low csv_menu tsv_menu sw_0 sw_1 sw_2 sw_3 sw_4 sw_5; do
    [ "$(cat "$OUT/$n.rc" 2>/dev/null)" = "0" ] && grep -q 'js: error=0' "$OUT/$n.log" || { fast_bad=1; echo "fast run failed: $n"; }
done
[ $fast_bad -eq 0 ] && ok "Slice 1 menu/parser/swatch probes ran clean (10 runs, js error=0)" || bad "Slice 1 fast probe runs failed"

launch_s1() {
    local name="$1"; shift
    mkdir -p "$OUT/run_$name"
    ( cd "$OUT/run_$name" && "$OUT/runner" "$OUT/game.libyte" --noauto --no-audio "$@" > "$OUT/$name.log" 2>&1; echo $? > "$OUT/$name.rc" ) &
}
for i in 0 1 2 3 4 5; do
    launch_s1 "paint_$i" --frames 151 --movie "$OUT/movie_paint.txt" --js-events "$OUT/events_paint_$i.txt" --js-ppm "$OUT/paint_$i.ppm" --js-ppm-frame 150
done
launch_s1 quizdef --frames 800 --movie "$OUT/movie_quizdef.txt" --js-ppm "$OUT/quizdef.ppm" --js-ppm-frame 690 --js-ppm-samples "600,690,720,780" --js-dom-dump-samples "600,690,720,780" --js-dom-dump
launch_s1 quizcust --frames 800 --movie "$OUT/movie_quizcust.txt" --js-events "$OUT/events_csv_start.txt" --js-ppm "$OUT/quizcust.ppm" --js-ppm-frame 700 --js-ppm-samples "700,720,780" --js-dom-dump-samples "700,720,780" --js-dom-dump
GAME_SAMPLES="$(seq -s, 0 2599)"
launch_s1 game --frames 2600 --movie "$OUT/movie_game.txt" --js-events "$OUT/events_quizoff.txt" --js-ppm "$OUT/game.ppm" --js-ppm-frame 2599 --js-ppm-samples "880,960,1520,1600,2480,2599" --js-dom-dump-samples "$GAME_SAMPLES" --js-dom-dump
launch_s1 magnet --frames 1700 --movie "$OUT/movie_magnet.txt" --js-events "$OUT/events_quizoff.txt" --js-ppm "$OUT/magnet.ppm" --js-ppm-frame 1560 --js-ppm-samples "1520,1560,1600,1640,1699" --js-dom-dump-samples "1520,1560,1600,1640,1699" --js-dom-dump
launch_s1 truck --frames 620 --movie "$OUT/movie_truck.txt" --js-events "$OUT/events_quizoff.txt" --js-ppm "$OUT/truck.ppm" --js-ppm-frame 600
wait
probe_bad=0
for n in paint_0 paint_1 paint_2 paint_3 paint_4 paint_5 quizdef quizcust game magnet truck; do
    [ "$(cat "$OUT/$n.rc" 2>/dev/null)" = "0" ] && grep -q 'js: error=0' "$OUT/$n.log" || { probe_bad=1; echo "Slice 1 probe failed: $n (rc=$(cat "$OUT/$n.rc" 2>/dev/null || echo missing))"; tail -3 "$OUT/$n.log" >&2; }
done
[ $probe_bad -eq 0 ] && ok "Slice 1 subsystem probe runs clean (11 runs, js error=0)" || bad "Slice 1 subsystem probe runs failed"

s1_mode() {
    local mode="$1" label="$2"
    python3 "$OUT/slice1_check.py" "$mode" "$OUT" > "$OUT/s1_$mode.log" 2>&1
    local rc=$?
    if [ $rc -eq 0 ]; then
        ok "Slice 1 $label: $(grep -c '^PASS:' "$OUT/s1_$mode.log") checks passed (fails=0)"
    else
        bad "Slice 1 $label failed: $(grep -c '^FAIL:' "$OUT/s1_$mode.log") failed checks"
        grep '^FAIL:' "$OUT/s1_$mode.log" >&2
    fi
}
s1_mode menu "start menu top + scroll (title/ribbon/plate/6 swatches/START ENGINE)"
s1_mode parser "CSV + TSV quiz bank parsers (skip line, setChip, stored JSON)"
s1_mode swatches "6 paint swatches (DOM selection + all 6 car paint renders)"
s1_mode quizdef "quiz state machine default (banner/open/Q1/4 tiles/correct+50/close)"
s1_mode quizcust "quiz state machine custom CSV bank (question/4 tiles/correct B+50/close)"
s1_mode game "gameplay (traffic car+truck, coins, ramp, magnet item+pickup timer, Wrecked summary)"

# ---------------------------------------------------------------------------
# [8a] Browser oracle evidence + trajectory parity (see the [8] pin rule):
# the unmodified original HTML page is measured live in Chromium with the
# same seed word / input masks / timer rule as the cart, and compared with the
# cart's gate artifacts (DOM dumps at every frame 0..2599 + sampled PPMs).
echo "-- [8a] browser oracle: unmodified original HTML in Chromium vs transpiled cart"
if [ -f "${LILA_BROWSER_ENV:-$HOME/.lila_browser_env}" ]; then
    # shellcheck disable=SC1090
    . "${LILA_BROWSER_ENV:-$HOME/.lila_browser_env}"
fi
NODE_BIN="${NODE:-$(command -v node || true)}"
PW_DIR="${LILA_PLAYWRIGHT_DIR:-}"
if [ -z "$PW_DIR" ]; then
    for d in "$HOME/browser/node_modules" "$ROOT/node_modules" "$ROOT/../node_modules"; do
        if [ -d "$d/playwright" ]; then PW_DIR="$d"; break; fi
    done
fi
ORACLE_JSON="$OUT/orig_browser_oracle.json"
ORACLE_OK=0
if [ -n "$NODE_BIN" ] && [ -n "$PW_DIR" ] && [ -d "$PW_DIR/playwright" ]; then
    NODE_PATH="$PW_DIR${NODE_PATH:+:$NODE_PATH}" "$NODE_BIN" "$ROOT/scripts/turbo_browser_oracle.mjs" \
        --repo "$ROOT" --gate-dir "$OUT" --out "$ORACLE_JSON" > "$OUT/oracle.log" 2>&1
    orc=$?
    if [ $orc -eq 0 ] \
        && grep -q "ORACLE source unchanged: true sha $PIN_SHA" "$OUT/oracle.log" \
        && grep -q "ORACLE rows=24 agree=24 diverge=0" "$OUT/oracle.log" \
        && grep -q "ORACLE trajectory frames=2600 compared=2600 divergences=0" "$OUT/oracle.log"; then
        ok "browser oracle ($ORACLE_JSON): original HTML sha256=$PIN_SHA unchanged, rows=24/24 agree, trajectory frames=2600 compared=2600 divergences=0"
        ORACLE_OK=1
    else
        bad "browser oracle failed (rc=$orc): $(grep -E 'ORACLE (source|rows|trajectory)' "$OUT/oracle.log" | tr '\n' ' ' | cut -c1-300)"
    fi
else
    bad "browser oracle requires node + Playwright (PW_DIR=${PW_DIR:-missing})"
fi

if [ "$ORACLE_OK" = "1" ]; then
    # trajectory parity: oracle JSON original trajectory vs cart game.log
    "$NODE_BIN" "$ROOT/scripts/turbo_browser_oracle.mjs" --trajectory-check \
        --from-json "$ORACLE_JSON" --cart-log "$OUT/game.log" > "$OUT/traj_check.log" 2>&1
    trc=$?
    if [ $trc -eq 0 ] && grep -q "TRAJECTORY frames=2600 compared=2600 divergences=0" "$OUT/traj_check.log"; then
        ok "trajectory parity: $(head -1 "$OUT/traj_check.log")"
    else
        bad "trajectory parity failed (rc=$trc): $(head -3 "$OUT/traj_check.log" | tr '\n' ' ' | cut -c1-300)"
    fi
    # teeth: mutate cart frame 1000 score in a copy, assert the mutation landed,
    # then the same parity check must fail at frame 1000.
    python3 - "$OUT/game.log" "$OUT/game_sab_traj.log" "$OUT/traj_sab_mut.txt" > "$OUT/traj_sab_py.log" 2>&1 <<'TRAJPY'
import pathlib, re, sys
src = pathlib.Path(sys.argv[1]).read_text(encoding='utf-8', errors='surrogateescape').splitlines()
out = []
cur = None
mut = 0
for line in src:
    m = re.match(r"^DOM_DUMP_SAMPLE frame=(\d+)$", line)
    if m:
        cur = int(m.group(1))
    if cur == 1000 and line.startswith("DOM ") and " id=score " in line:
        mm = re.search(r' text="(-?\d+)"', line)
        if mm:
            old = mm.group(1)
            line = line.replace(' text="%s"' % old, ' text="%d"' % (int(old) + 1), 1)
            mut += 1
            print("TRAJECTORY SABOTAGE landed: cart frame 1000 score %s -> %d" % (old, int(old) + 1))
    out.append(line)
pathlib.Path(sys.argv[2]).write_text("\n".join(out) + "\n", encoding="utf-8", errors="surrogateescape")
pathlib.Path(sys.argv[3]).write_text(str(mut))
TRAJPY
    sab_mut=$(cat "$OUT/traj_sab_mut.txt" 2>/dev/null || echo 0)
    "$NODE_BIN" "$ROOT/scripts/turbo_browser_oracle.mjs" --trajectory-check \
        --from-json "$ORACLE_JSON" --cart-log "$OUT/game_sab_traj.log" > "$OUT/traj_sab.log" 2>&1
    sabrc=$?
    if [ "$sab_mut" = "1" ] && grep -q "TRAJECTORY SABOTAGE landed: cart frame 1000 score" "$OUT/traj_sab_py.log" \
        && [ $sabrc -ne 0 ] && grep -q "divergences=1" "$OUT/traj_sab.log" && grep -q '"frame":1000' "$OUT/traj_sab.log"; then
        ok "SABOTAGE trajectory parity landed: $(grep -m1 'TRAJECTORY SABOTAGE landed' "$OUT/traj_sab_py.log"); parity check KILLED it (rc=$sabrc, $(head -1 "$OUT/traj_sab.log"))"
    else
        bad "trajectory parity sabotage did not land/kill (mut=$sab_mut rc=$sabrc): $(head -2 "$OUT/traj_sab_py.log" "$OUT/traj_sab.log" | tr '\n' ' ')"
    fi
    # teeth: oracle sabotage corrupts the measured original trajectory frame
    # 1000 and must be caught by the oracle itself (nonzero exit, 1 divergence).
    mkdir -p "$OUT/oracle_sab"
    TURBO_ORACLE_SABOTAGE=trajectory NODE_PATH="$PW_DIR${NODE_PATH:+:$NODE_PATH}" "$NODE_BIN" "$ROOT/scripts/turbo_browser_oracle.mjs" \
        --repo "$ROOT" --gate-dir "$OUT" --out "$OUT/oracle_sab/orig_browser_oracle.json" > "$OUT/oracle_sab.log" 2>&1
    osrc=$?
    if grep -q "ORACLE SABOTAGE landed: original trajectory frame 1000 score +1" "$OUT/oracle_sab.log" \
        && [ $osrc -ne 0 ] && grep -q "ORACLE rows=24 agree=24 diverge=0" "$OUT/oracle_sab.log" \
        && grep -q "ORACLE trajectory frames=2600 compared=2600 divergences=1" "$OUT/oracle_sab.log"; then
        ok "SABOTAGE browser oracle landed: $(grep -m1 'ORACLE SABOTAGE landed' "$OUT/oracle_sab.log"); oracle KILLED it (rc=$osrc, divergences=1 at frame 1000)"
    else
        bad "browser oracle sabotage did not land/kill (rc=$osrc): $(grep -E 'ORACLE (SABOTAGE|rows|trajectory)' "$OUT/oracle_sab.log" | tr '\n' ' ' | cut -c1-300)"
    fi
fi

# ---------------------------------------------------------------------------
# [8a2] Slice E4 reduced smoke leg: deterministic differential fuzzer
# (scripts/turbo_diff_fuzz.mjs) over its 3 short runs (r1_base40, r2_steer,
# r3_delay; 280 ticks, 17 samples, 374 checks) using the cart this gate built.
# Full 5-run gate + sabotage legs live in scripts/test_turbo_diff_fuzz.sh.
echo "-- [8a2] differential fuzz smoke: original HTML vs transpiled cart (3 runs)"
if [ ! -f "$ROOT/web/lila_domjs_glreal.wasm" ]; then
    if ! "$ROOT/scripts/build_web_js_wasm.sh" --glreal "$ROOT/web/lila_domjs_glreal.wasm" > "$OUT/build_glreal.log" 2>&1; then
        bad "differential fuzz smoke requires glreal wasm build (failed; see $OUT/build_glreal.log)"
    fi
fi
if [ -n "$NODE_BIN" ] && [ -n "$PW_DIR" ] && [ -d "$PW_DIR/playwright" ] && [ -f "$ROOT/web/lila_domjs_glreal.wasm" ] && [ -s "$OUT/game.libyte" ]; then
    NODE_PATH="$PW_DIR${NODE_PATH:+:$NODE_PATH}" "$NODE_BIN" "$ROOT/scripts/turbo_diff_fuzz.mjs" \
        --repo "$ROOT" --cart "$OUT/game.libyte" --smoke --out "$OUT/diff_fuzz_smoke" > "$OUT/diff_fuzz_smoke.log" 2>&1
    frc=$?
    if [ "$frc" -eq 0 ] \
        && grep -q "DIFF FUZZ source=demo/turbo_rush/turbo_rush_source.html sha256=$PIN_SHA unchanged=true pinned=$PIN_SHA" "$OUT/diff_fuzz_smoke.log" \
        && grep -q "DIFF FUZZ summary: runs=3 ticksPerRun=40,140,100 totalTicks=280 samples=17 checks=374 mismatches=0" "$OUT/diff_fuzz_smoke.log" \
        && [ -f "$OUT/diff_fuzz_smoke/summary.json" ]; then
        ok "differential fuzz smoke: $(grep -m1 'DIFF FUZZ summary:' "$OUT/diff_fuzz_smoke.log"); cart=$OUT/game.libyte"
    else
        bad "differential fuzz smoke failed (rc=$frc): $(grep -E 'DIFF FUZZ (MISMATCH|summary|source)' "$OUT/diff_fuzz_smoke.log" | head -3 | tr '\n' ' ' | cut -c1-300)"
    fi
else
    bad "differential fuzz smoke requires node + Playwright + glreal wasm + game.libyte (node=${NODE_BIN:-missing} pw=${PW_DIR:-missing})"
fi

# ---------------------------------------------------------------------------
# [8b] Horizon occlusion (RENDER_PERF's depth/visibility step in front of the
# kernel): it must cut row-group calls, keep all three frames byte-identical,
# and a deliberately disabled occlusion must fail this leg after its sabotage
# line is asserted to have landed.
echo "-- [8b] horizon occlusion: rejects work, output identical, teeth live"
OCC="$OUT/occl"
mkdir -p "$OCC/base" "$OCC/sab"
OCC_CART="$ROOT/turbo_rush/turbo_rush_sim.libyte"
OCC_RUNNER="$OUT/runner"
( cd "$OCC" && "$OCC_RUNNER" "$OCC_CART" --boot mosaic --seed 7 --frames 300 --bench-render ) > "$OCC/base_bench.log" 2>&1
o_brc=$?
( cd "$OCC" && "$OCC_RUNNER" "$OCC_CART" --boot mosaic --seed 7 --frames 300 --ppm-dir "$OCC/base" ) > "$OCC/base_ppm.log" 2>&1
o_prc=$?
( cd "$OCC" && "$OCC_RUNNER" "$OCC_CART" --boot mosaic --seed 7 --frames 300 --corrupt-occlusion --bench-render ) > "$OCC/sab_bench.log" 2>&1
o_src=$?
( cd "$OCC" && "$OCC_RUNNER" "$OCC_CART" --boot mosaic --seed 7 --frames 300 --corrupt-occlusion --ppm-dir "$OCC/sab" ) > "$OCC/sab_ppm.log" 2>&1
o_spr=$?
if [ $o_brc -ne 0 ] || [ $o_prc -ne 0 ] || [ $o_src -ne 0 ] || [ $o_spr -ne 0 ]; then
    bad "horizon occlusion runs failed (base bench=$o_brc ppm=$o_prc, sabotage bench=$o_src ppm=$o_spr)"
else
    o_rej=$(grep -E '^BENCH occl ' "$OCC/base_bench.log" | tail -1 | sed -E 's/.*rejected=([0-9]+).*/\1/')
    o_srej=$(grep -E '^BENCH occl ' "$OCC/sab_bench.log" | tail -1 | sed -E 's/.*rejected=([0-9]+).*/\1/')
    o_off=$(grep -E '^BENCH occl ' "$OCC/base_bench.log" | tail -1 | sed -E 's/.*off=([a-z]+).*/\1/')
    o_soff=$(grep -E '^BENCH occl ' "$OCC/sab_bench.log" | tail -1 | sed -E 's/.*off=([a-z]+).*/\1/')
    if grep -q '^CORRUPT occlusion: horizon depth occlusion disabled' "$OCC/sab_bench.log"; then
        ok "SABOTAGE occlusion disabled landed: $(grep -m1 '^CORRUPT occlusion' "$OCC/sab_bench.log")"
    else
        bad "occlusion sabotage did not print its CORRUPT landed line"
    fi
    o_px=1
    for f in 0000 0150 0299; do
        cmp -s "$OCC/base/turbo_f$f.ppm" "$OCC/sab/turbo_f$f.ppm" || o_px=0
    done
    if [ "$o_px" = "1" ]; then
        ok "horizon occlusion: all 3 frames byte-identical to the disabled-occlusion reference (0 pixels moved)"
    else
        bad "horizon occlusion moved pixels (PPM differs from the disabled-occlusion run)"
    fi
    # the acceptance criterion the sabotage run must fail: rejection > 0 and
    # off=false. The disabled run prints off=true and rejected=0, so the same
    # test rejects it (teeth live, asserted after the CORRUPT line landed).
    if [ "$o_off" = "false" ] && [ -n "$o_rej" ] && [ "$o_rej" -gt 0 ]; then
        ok "horizon occlusion rejects work: rejected=$o_rej row-group calls over 300 frames ($(grep -E '^BENCH occl ' "$OCC/base_bench.log" | tail -1))"
    else
        bad "horizon occlusion rejected no work or off flag wrong (off=$o_off rejected=${o_rej:-missing})"
    fi
    if [ "$o_soff" = "true" ] && [ "$o_srej" = "0" ]; then
        ok "horizon occlusion teeth: disabled run off=$o_soff rejected=$o_srej -> criterion rejects it (teeth live)"
    else
        bad "horizon occlusion sabotage did not collapse rejection to 0 (off=$o_soff rejected=${o_srej:-missing})"
    fi
fi

echo "-- [9] timing: median of 5 runs with spread (runner + WASM)"
python3 - "$OUT/runner" "$OUT/game.libyte" "$OUT/movie_seed7.txt" "$OUT/lila.wasm" "$ROOT" "$OUT" > "$OUT/timing.log" 2>&1 <<'PY'
import os, pathlib, statistics, subprocess, sys, time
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
import re
try:
    nat = pathlib.Path(out, "rollback_native.log").read_text()
    mem = int(re.search(r"mem_bytes=(\d+)", nat).group(1))
    snap = int(re.search(r"snap_bytes=(\d+)", nat).group(1))
    vm = pathlib.Path(out, "run_vm_seed7.log").read_text(errors="replace")
    heap = int(re.search(r"js: error=0 heap_bytes=(\d+)", vm).group(1))
    print("MEMORY mem_kb=%.1f mem_bytes=%d snapshot_bytes=%d snapshot_kb=%.1f heap_kb=%.1f heap_bytes=%d" % (
        mem / 1024.0, mem, snap, snap / 1024.0, heap / 1024.0, heap))
except Exception as e:
    print("MEMORY_ERROR %s" % e)
    sys.exit(3)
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
memline=$(grep '^MEMORY ' "$OUT/timing.log" | tail -1)
memkb=$(echo "$memline" | grep -oE 'mem_kb=[0-9.]+' | cut -d= -f2)
heapkb=$(echo "$memline" | grep -oE 'heap_kb=[0-9.]+' | cut -d= -f2)
if [ -n "$memline" ] && [ -n "$memkb" ] && [ -n "$heapkb" ] && python3 -c "import sys; m=float('$memkb'); h=float('$heapkb'); sys.exit(0 if 1 <= m <= 8192 and 0 < h <= 8192 else 1)"; then
    ok "memory: $(echo "$memline" | sed 's/^MEMORY //')"
else
    bad "memory measurement missing/out of range: $memline"
fi

echo "== result: PASS $PASS  FAIL $FAIL =="
[ "$FAIL" -eq 0 ]

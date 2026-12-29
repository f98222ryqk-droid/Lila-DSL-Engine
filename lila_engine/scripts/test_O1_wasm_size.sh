#!/usr/bin/env bash
# scripts/test_O1_wasm_size.sh — Lane A slice O1 gate.
#
# Builds the AOT glreal Wasm fresh through scripts/wasm_aot_build.py, locks
# the dead-stripped size ceiling, and proves behaviour parity:
#   1. AOT Wasm size <= the locked O1 ceiling (measured after dead-strip) and
#      strictly below the measured pre-O1 AOT baseline; structural exports
#      (glreal import/set export kept, stripped bridge exports gone, no custom
#      sections).
#   2. AOT compiles/loads the fresh Turbo Rush cart and matches the fresh
#      standard web_js wasm on every frame's ABI state hash, idle and with a
#      60-frame deterministic input movie (120 frames, full hash chain).
#   3. F6b oracle cart runs in a fresh DD_KERNELS=true wasm.zig build with the
#      pinned F6b ABI state hash 0x0955DE10843CDB84 (same hash as native VM).
#      The standard DD_KERNELS=false web_js build runs the Turbo cart in (2),
#      so both sides of the DD switch build and run.
#   4. V1 .libyte e2e: 12 demo carts native vs Node vs Chromium (runs the
#      existing V1 gate unchanged).
#   5. Earlier-slice state hashes: runs test_state_gate.sh (90 hashes + 9
#      snapshots against the goldens).
#
# --sabotage: a wrong ceiling (a 1-byte-too-large wasm against the locked
# ceiling) must be rejected by the same size check, proving the ceiling is
# live; prints the sabotage marker and exits rc=1.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig"
source "$HOME/.lila_browser_env" 2>/dev/null || true
export LD_LIBRARY_PATH
OUT="${LILA_GATE_TMP:-$ROOT/build/o1_wasm_size_gate}"

# Locked measurements (see docs/WASM_SIZE.md + WORKLOG.md):
#   pre-O1 fresh AOT glreal (same fresh cart, all 336 bridge exports, phys3d +
#   render3d linked) = 6,740,292 B; old committed pre-F4 artifact =
#   14,212,595 B; post-O1 dead-stripped AOT glreal = 6,487,023 B.
O1_CEILING=6487023
O1_PRE_O1_BASELINE=6740292
O1_OLD_COMMITTED=14212595

check_ceiling() { # check_ceiling <size_bytes> <ceiling_bytes>
    [ "$1" -le "$2" ]
}

SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1

if [ "$SABOTAGE" -eq 1 ]; then
    echo "== O1 SABOTAGE: wrong ceiling must reject an over-ceiling wasm =="
    mkdir -p "$OUT"
    FAKE="$OUT/sabotage_over_ceiling.wasm"
    python3 - "$FAKE" "$((O1_CEILING + 1))" <<'PY'
import sys
p, n = sys.argv[1], int(sys.argv[2])
with open(p, "wb") as f:
    f.write(b"\x00asm\x01\x00\x00\x00")
    f.write(b"\x00" * (n - 8))
PY
    SAB_SIZE="$(stat -c %s "$FAKE")"
    echo "O1 SABOTAGE landed: $SAB_SIZE B wasm (ceiling + 1) against locked ceiling $O1_CEILING B"
    if check_ceiling "$SAB_SIZE" "$O1_CEILING"; then
        echo "O1 SABOTAGE NOT CAUGHT: size check accepted over-ceiling wasm"
        exit 3
    fi
    # Also prove a deliberately wrong (one byte lower) ceiling fails on a
    # real post-O1-sized artifact: synthetic exact-ceiling-size file.
    REAL="$OUT/sabotage_at_ceiling.wasm"
    python3 - "$REAL" "$O1_CEILING" <<'PY'
import sys
p, n = sys.argv[1], int(sys.argv[2])
with open(p, "wb") as f:
    f.write(b"\x00asm\x01\x00\x00\x00")
    f.write(b"\x00" * (n - 8))
PY
    if check_ceiling "$(stat -c %s "$REAL")" "$((O1_CEILING - 1))"; then
        echo "O1 SABOTAGE NOT CAUGHT: wrong ceiling accepted"
        exit 3
    fi
    echo "O1 SABOTAGE PROVEN: wrong ceiling $((O1_CEILING - 1)) rejects $O1_CEILING B; $SAB_SIZE B rejected by $O1_CEILING B; gate exits non-zero (rc=1)"
    exit 1
fi

rm -rf "$OUT"; mkdir -p "$OUT" || exit 2
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$ZIG" ] || { echo "test_O1_wasm_size: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { echo "test_O1_wasm_size: no lilac at $LILAC" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "test_O1_wasm_size: node is required" >&2; exit 2; }

echo "== 1. fresh AOT glreal Wasm build + size ceiling"
LILAC="$LILAC" ZIG="$ZIG" python3 "$ROOT/scripts/wasm_aot_build.py" \
    --out "$OUT/o1_aot.wasm" --cart-out "$OUT/turbo.libyte" > "$OUT/build_aot.log" 2>&1
BRC=$?
if [ "$BRC" -ne 0 ] || [ ! -s "$OUT/o1_aot.wasm" ]; then
    bad "AOT glreal wasm build failed (rc=$BRC)"
    tail -20 "$OUT/build_aot.log"
    echo "O1_WASM_SIZE_GATE_FAIL ($FAIL failed)"
    exit 1
fi
AOT_SIZE="$(stat -c %s "$OUT/o1_aot.wasm")"
SHA="$(sha256sum "$OUT/o1_aot.wasm" | cut -d' ' -f1 | cut -c1-16)"
ok "AOT glreal wasm built: $AOT_SIZE B, sha256 ${SHA}…"
if [ "$AOT_SIZE" -ge 6000000 ] && check_ceiling "$AOT_SIZE" "$O1_CEILING"; then
    ok "AOT size $AOT_SIZE B <= locked ceiling $O1_CEILING B (saves $((O1_PRE_O1_BASELINE - AOT_SIZE)) B vs fresh pre-O1 $O1_PRE_O1_BASELINE B; $((O1_OLD_COMMITTED - AOT_SIZE)) B vs old committed $O1_OLD_COMMITTED B)"
else
    bad "AOT size $AOT_SIZE B exceeds ceiling $O1_CEILING B or is implausibly small"
fi
if [ "$O1_CEILING" -lt "$O1_PRE_O1_BASELINE" ]; then
    ok "locked ceiling $O1_CEILING B is strictly below the pre-O1 baseline $O1_PRE_O1_BASELINE B"
else
    bad "ceiling is not lower than pre-O1 baseline"
fi

python3 - "$OUT/o1_aot.wasm" <<'PY' > "$OUT/struct.log" 2>&1
import sys
b = open(sys.argv[1], "rb").read()
assert b[:4] == b"\x00asm"
i = 8; custom = 0; exps = []; has_gl_import = False
def uleb(buf, i):
    n = s = 0
    while True:
        c = buf[i]; i += 1; n |= (c & 127) << s
        if not c & 128: return n, i
        s += 7
while i < len(b):
    sid = b[i]; i += 1; n, i = uleb(b, i); body = b[i:i+n]; i += n
    if sid == 0:
        custom += n
    elif sid == 2:
        j = 0; cnt, j = uleb(body, j)
        for _ in range(cnt):
            l, j = uleb(body, j); mod = body[j:j+l].decode(); j += l
            l, j = uleb(body, j); name = body[j:j+l].decode(); j += l
            kind = body[j]; j += 1
            if kind == 0: _, j = uleb(body, j)
            elif kind == 1:
                j += 1; fl, j = uleb(body, j); _, j = uleb(body, j)
                if fl & 1: _, j = uleb(body, j)
            elif kind == 2:
                fl, j = uleb(body, j); _, j = uleb(body, j)
                if fl & 1: _, j = uleb(body, j)
            elif kind == 3:
                j += 2
            if mod == "env" and name == "lila_gl_bridge":
                has_gl_import = True
    elif sid == 7:
        j = 0; cnt, j = uleb(body, j)
        for _ in range(cnt):
            l, j = uleb(body, j); exps.append(body[j:j+l].decode()); j += l
            kind = body[j]; j += 1
            _, j = uleb(body, j)
print("custom_bytes", custom)
print("exports", len(exps))
print("gl_import", has_gl_import)
assert custom == 0, "custom sections remain"
assert has_gl_import, "env.lila_gl_bridge import missing"
for e in ["lila_init", "lila_frame", "lila_state_hash", "lila_js_glreal_set",
          "lila_f64_cos", "lila_call_fn", "lila_run_interpreted"]:
    assert e in exps, "missing export " + e
assert len(exps) <= 270, "unexpectedly many exports (%d)" % len(exps)
for gone in ["lila_phys_step", "lila_phys_reset", "lila_mesh_tile"]:
    assert gone not in exps, "stripped export still present: " + gone
print("stripped_exports_absent", ",".join(["lila_phys_step", "lila_phys_reset", "lila_mesh_tile"]))
PY
if [ $? -eq 0 ]; then
    ok "structure: $(tr '\n' ' ' < "$OUT/struct.log" | sed 's/  */ /g' | cut -c1-220)"
else
    bad "structure check failed: $(tail -3 "$OUT/struct.log" | tr '\n' ' ')"
fi

echo "== 2. AOT Wasm vs fresh standard web_js Wasm: Turbo Rush cart parity"
bash "$ROOT/scripts/build_web_js_wasm.sh" "$OUT/std.wasm" > "$OUT/build_std.log" 2>&1
if [ -s "$OUT/std.wasm" ]; then
    ok "fresh standard web_js wasm: $(stat -c%s "$OUT/std.wasm") B"
else
    bad "fresh standard web_js wasm build failed"; tail -8 "$OUT/build_std.log"
fi
cat > "$OUT/run_aot.mjs" <<'JS'
import fs from "node:fs";
const [wasmPath, cartPath, framesArg, moviePath, hashesOut] = process.argv.slice(2);
const frames = parseInt(framesArg ?? "60", 10);
const imp = {};
const mod = new WebAssembly.Module(fs.readFileSync(wasmPath));
for (const im of WebAssembly.Module.imports(mod)) {
  imp[im.module] ??= {};
  if (im.kind === "function") imp[im.module][im.name] = (...a) => 0;
  else if (im.kind === "memory") imp[im.module][im.name] = new WebAssembly.Memory({ initial: 256 });
  else if (im.kind === "table") imp[im.module][im.name] = new WebAssembly.Table({ initial: 1024, element: "anyfunc" });
  else if (im.kind === "global") imp[im.module][im.name] = 0;
}
const instance = await WebAssembly.instantiate(mod, imp);
const ex = instance.exports;
const blob = fs.readFileSync(cartPath);
new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), blob.length).set(blob);
if (ex.lila_init(ex.lila_blob_ptr(), blob.length) !== 0) { console.log("INIT_FAIL"); process.exit(3); }
const hex = () => BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
let masks = [];
if (moviePath && moviePath !== "-") {
  masks = fs.readFileSync(moviePath, "utf8").split(/\r?\n/).map(l => l.trim())
    .filter(l => l && !l.startsWith("#")).map(l => parseInt(l, 16) >>> 0);
}
const hashes = [];
for (let f = 0; f < frames; f++) {
  if (masks.length) ex.lila_input_set(f < masks.length ? masks[f] : 0);
  ex.lila_frame();
  hashes.push(hex());
}
if (hashesOut) fs.writeFileSync(hashesOut, hashes.join("\n") + "\n");
console.log("END frames=" + frames + " hash=0x" + hex());
JS
python3 - "$OUT/movie.txt" <<'PY'
import sys
open(sys.argv[1], "w").write("".join("%x\n" % ((i * 2654435761) & 0xffffffff) for i in range(60)))
PY
aot_hash() { # aot_hash <frames> <movie-or-'-'> <hashes-out>
    node "$OUT/run_aot.mjs" "$OUT/o1_aot.wasm" "$OUT/turbo.libyte" "$1" "$2" "$3" 2>&1 \
        | grep -E '^END ' | tail -1 | grep -oE 'hash=0x[0-9A-Fa-f]+' | cut -d= -f2 | tr 'a-f' 'A-F'
}
std_hash() { # std_hash <frames> <movie-or-'-'> <hashes-out>
    if [ "$2" = "-" ]; then
        LILA_WASM="$OUT/std.wasm" node "$ROOT/scripts/wasm_diff.mjs" "$OUT/turbo.libyte" "$1" 1000 \
            --hashes-out "$3" 2>&1
    else
        LILA_WASM="$OUT/std.wasm" node "$ROOT/scripts/wasm_diff.mjs" "$OUT/turbo.libyte" "$1" 1000 \
            --movie "$2" --hashes-out "$3" 2>&1
    fi | grep -E '^END ' | tail -1 | grep -oE 'hash=0x[0-9A-Fa-f]+' | cut -d= -f2 | tr 'a-f' 'A-F'
}
if [ -s "$OUT/std.wasm" ] && [ -s "$OUT/o1_aot.wasm" ] && [ -s "$OUT/turbo.libyte" ]; then
    for leg in idle movie; do
        if [ "$leg" = idle ]; then FR=60; MOV="-"; else FR=60; MOV="$OUT/movie.txt"; fi
        AH="$(aot_hash "$FR" "$MOV" "$OUT/aot_${leg}_hashes.txt")"
        SH="$(std_hash "$FR" "$MOV" "$OUT/std_${leg}_hashes.txt")"
        if [ -n "$AH" ] && [ "$AH" = "$SH" ] && cmp -s "$OUT/aot_${leg}_hashes.txt" "$OUT/std_${leg}_hashes.txt"; then
            ok "AOT vs standard wasm $leg $FR frames: hash=$AH, every-frame hash chain identical"
        else
            bad "AOT vs standard wasm $leg parity failed (aot=${AH:-none} std=${SH:-none})"
        fi
    done
else
    bad "cannot run AOT parity (missing wasm or cart)"
fi

echo "== 3. F6b oracle cart: DD_KERNELS=true wasm.zig build vs pinned native ABI hash"
mkdir -p "$OUT/rt_f6b"
cp -r "$ROOT/runtime/src" "$OUT/rt_f6b/src"
python3 - "$OUT/rt_f6b/src/engine_config.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "pub const DD_KERNELS: bool = false;"
assert old in s, "DD_KERNELS knob not found in engine_config.zig"
open(p, "w").write(s.replace(old, "pub const DD_KERNELS: bool = true;", 1))
PY
( cd "$OUT/rt_f6b" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/f6b_dd_wasm.wasm" ) > "$OUT/build_f6b.log" 2>&1
"$LILAC" build tests/fixed/f6b_oracle.lila -o "$OUT/f6b_oracle.libyte" > "$OUT/build_oracle.log" 2>&1
F6B_HASH=""
if [ -s "$OUT/f6b_dd_wasm.wasm" ] && [ -s "$OUT/f6b_oracle.libyte" ]; then
    LILA_WASM="$OUT/f6b_dd_wasm.wasm" node "$ROOT/scripts/wasm_diff.mjs" "$OUT/f6b_oracle.libyte" 1 1 \
        > "$OUT/f6b_run.log" 2>&1
    F6BRC=$?
    F6B_HASH="$(grep '^END ' "$OUT/f6b_run.log" | tail -1 | grep -oE 'hash=0x[0-9A-Fa-f]+' | cut -d= -f2 | tr 'a-f' 'A-F')"
    if [ "$F6BRC" -eq 0 ] && [ "$F6B_HASH" = "0x0955DE10843CDB84" ]; then
        ok "F6b oracle (100,014 cases) on DD_KERNELS=true wasm: ABI hash $F6B_HASH == native VM pin"
    else
        bad "F6b oracle Wasm parity failed (rc=$F6BRC hash=${F6B_HASH:-none})"
        tail -5 "$OUT/f6b_run.log"
    fi
else
    bad "F6b oracle wasm/cart build failed"
    tail -6 "$OUT/build_f6b.log" "$OUT/build_oracle.log" 2>/dev/null
fi
if [ -s "$OUT/f6b_dd_wasm.wasm" ] && [ -s "$OUT/std.wasm" ]; then
    ok "DD_KERNELS legs both build and run: off (standard web_js=$(stat -c%s "$OUT/std.wasm") B) and on (wasm.zig=$(stat -c%s "$OUT/f6b_dd_wasm.wasm") B)"
else
    bad "DD_KERNELS off/on leg check failed"
fi

echo "== 4. V1 .libyte e2e (12 demo carts: native vs Node vs Chromium)"
V1OUT="$OUT/v1"
LILA_GATE_TMP="$V1OUT" LILAC="$LILAC" ZIG="$ZIG" \
    bash "$ROOT/scripts/test_wasm_libyte_e2e.sh" > "$OUT/v1.log" 2>&1
V1RC=$?
if [ "$V1RC" -eq 0 ] && grep -q 'V1_GATE carts=12 mismatches=0' "$OUT/v1.log"; then
    ok "V1 e2e: $(grep 'V1_GATE' "$OUT/v1.log" | tail -1) (12 carts x native/Node/Chromium, 30 frames)"
else
    bad "V1 e2e failed (rc=$V1RC)"
    tail -15 "$OUT/v1.log"
fi

echo "== 5. Earlier-slice state hashes and snapshots (test_state_gate.sh)"
LILAC="$LILAC" RUNNER="${RUNNER:-$ROOT/runtime/runner}" ZIG="$ZIG" \
    bash "$ROOT/scripts/test_state_gate.sh" > "$OUT/state_gate.log" 2>&1
SGRC=$?
if [ "$SGRC" -eq 0 ] && grep -q 'PASS: 90 hashes match the golden' "$OUT/state_gate.log" \
    && grep -q 'PASS: 9 snapshot hashes match the golden' "$OUT/state_gate.log"; then
    ok "state gate: 90/90 hashes + 9/9 snapshots match the goldens"
else
    bad "state gate failed (rc=$SGRC)"
    tail -10 "$OUT/state_gate.log"
fi

echo
echo "O1_WASM_SIZE_GATE aot_bytes=$AOT_SIZE ceiling=$O1_CEILING pre_o1=$O1_PRE_O1_BASELINE old_committed=$O1_OLD_COMMITTED PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -eq 0 ]; then
    echo "O1_WASM_SIZE_GATE_OK"
    exit 0
fi
echo "O1_WASM_SIZE_GATE_FAIL ($FAIL failed)"
exit 1

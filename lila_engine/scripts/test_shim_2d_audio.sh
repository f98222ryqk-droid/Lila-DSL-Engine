#!/usr/bin/env bash
# Slice 5 gate: liblila_dom Canvas 2D, WebAudio and Input shims.
#
# Checks:
#   1. LILA-SSA verifier before lowering (bin+json); mutated native op
#      rejected with E_SSA_UNKNOWN_BUILTIN (anti-vacuous).
#   2. TS cart (Canvas2D text/shapes/gradients/transforms, WebAudio node
#      graph, keyboard+touch input) built through the normal pipeline;
#      deterministic 360-frame input movie; baseline Zig probe (state hash,
#      audio hash, input/canvas counters).
#      Sabotage legs, each asserted landed and asserted to make the gate
#      check fail: text data ("LILA" -> "XILA") breaks glyph pixel check;
#      audio buffer data changes the audio hash; input movie data changes
#      the end state hash.
#   3. 4-tier differential over 360 frames with the same movie: Zig VM,
#      WASM, C AOT and LLVM AOT state hashes all equal; 4 KiB Merkle root
#      tree == full over >= 300 windows; sampled WASM chain parity; audio
#      output hash and input/canvas counters equal across all four tiers.
#   4. Rollback restore parity on WASM and native C ABI:
#      save@0 -> step 60 -> load -> step 60 == step 60; step 61 differs;
#      both tiers agree; snapshot byte corruption breaks parity.
#   5. Visual frames: 360 64x48 PPMs, 0 blank/white, every frame >= 4
#      distinct color clusters, frames animate; glyph pixel check for the
#      known string "LILA" using the engine 5x7 font bitmap (2x2 scale,
#      12 px advance).
#   6. RG10 parity: canvas-gradient fragment GLSL compiles to naga-validated
#      WGSL; Node WGSL evaluator vs Zig @Vector(8,f32) probe 0-diff over 8
#      samples; a corrupted WGSL literal breaks parity (anti-vacuous).
#   7. Timing: median of 5 runs with min/max/spread (Zig VM + WASM).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export HOME="${HOME:-/tmp}"
export TMPDIR="${TMPDIR:-/tmp}"
mkdir -p "$TMPDIR"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
ZIG="${ZIG:-$(command -v zig || echo "$HOME/.local/zig/zig")}"
OUT="$TMPDIR/lila_dom_2d_audio_gate"
rm -rf "$OUT"; mkdir -p "$OUT"
SRC="demo/front/ts_dom_2d_audio_shim.ts"
FRAMES=360
SAMPLE=30
MOVIE="$OUT/movie.txt"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS  %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$*" >&2; }
sha() { sha256sum "$1" | cut -c1-16; }

echo "== Slice 5 gate: liblila_dom (Canvas2D + WebAudio + Input shims) =="
if [ ! -x "$LILAC" ] || [ ! -x "$RUNNER" ] || [ ! -x "$ZIG" ]; then
    echo "missing tool: LILAC=$LILAC RUNNER=$RUNNER ZIG=$ZIG" >&2
    exit 2
fi
if [ ! -s "$SRC" ]; then echo "missing gate cart $SRC" >&2; exit 2; fi
if [ ! -s runtime/shims/liblila_dom_2d_audio.ts ]; then echo "missing shim runtime/shims/liblila_dom_2d_audio.ts" >&2; exit 2; fi

# deterministic input movie: keyboard bits 0..15 (left=0,right=1,fire=4),
# bit16 touch active, bits17..23 x/0.5, bits24..30 y/0.375.
python3 - "$MOVIE" <<'PY'
import sys
lines = []
for f in range(360):
    m = 0
    if f < 60: m |= 1 << 0
    elif f < 120: m |= 1 << 1
    elif f < 150: m |= 1 << 4
    if 180 <= f < 240:
        tx = 32 if f < 220 else 40
        m |= (1 << 16) | ((tx * 2) << 17) | ((21 * 8 // 3) << 24)
    if 260 <= f < 300: m |= 1 << 0
    if 300 <= f < 330: m |= 1 << 1
    if 330 <= f < 346: m |= 1 << 4
    if f == 359: m |= 1 << 4   # final frame has key_down + key_press held/edge
    lines.append("%08X" % m)
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
PY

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
# 2. Build cart + baseline probe + text/audio/input sabotage legs
# ---------------------------------------------------------------------------
echo "-- [2] build cart + baseline + sabotage legs"
CART="$OUT/ts_dom_2d_audio_shim.libyte"
if "$LILAC" build "$SRC" -o "$CART" >"$OUT/build.log" 2>&1 && [ -s "$CART" ]; then
    ok "built cart: $CART ($(wc -c < "$CART") bytes, sha256 $(sha "$CART"))"
else
    bad "lilac build failed"; tail -6 "$OUT/build.log"
fi

native_end=""; base_audio=""; base60_audio=""
if [ -s "$CART" ]; then
    ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$FRAMES" --movie "$MOVIE" --state-hash-abi --probe ) >"$OUT/runner_probe.log" 2>&1
    rrc=$?
    native_end=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/runner_probe.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    base_audio=$(grep -oE 'audio_hash=[0-9A-F]+' "$OUT/runner_probe.log" | tail -1 | cut -d= -f2)
    base60_audio=$( ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames 60 --movie "$MOVIE" --probe 2>&1 ) | grep -oE 'audio_hash=[0-9A-F]+' | tail -1 | cut -d= -f2)
    if [ "$rrc" -eq 0 ] && [ -n "$native_end" ] && [ -n "$base_audio" ] && [ "$base_audio" != "0000000000000000" ]; then
        ok "Zig VM baseline: end hash=$native_end audio_hash=$base_audio (60f audio=$base60_audio)"
    else
        bad "Zig VM baseline failed (rc=$rrc end=$native_end audio=$base_audio)"; tail -4 "$OUT/runner_probe.log" >&2
    fi
fi

# visual/glyph checker script (used by base visual + text sabotage)
cat > "$OUT/visual_check.py" <<'PY'
import pathlib, sys
mode = sys.argv[1]; d = pathlib.Path(sys.argv[2]); frames = int(sys.argv[3])
GLYPHS = {
  "L": [0b10000]*6 + [0b11111],
  "I": [0b11111] + [0b00100]*5 + [0b11111],
  "A": [0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001],
}
TEXT = "LILA"
def glyph_bad(rgb):
    bad = 0
    for k, ch in enumerate(TEXT):
        rows = GLYPHS[ch]
        for row in range(7):
            for col in range(5):
                bit = (rows[row] >> (4 - col)) & 1
                for dy in range(2):
                    for dx in range(2):
                        x = 2 + k * 12 + col * 2 + dx
                        y = 2 + row * 2 + dy
                        i = (y * 64 + x) * 3
                        b = (rgb[i] * 299 + rgb[i+1] * 587 + rgb[i+2] * 114) // 1000
                        if (bit and b < 140) or ((not bit) and b > 80):
                            bad += 1
    return bad
W, H = 64, 48
files = sorted(d.glob("dom_f*.ppm"))
if mode == "glyph-only":
    last = files[-1]
    raw = last.read_bytes(); hdr = f"P6\n{W} {H}\n255\n".encode()
    assert raw.startswith(hdr), f"{last.name}: bad PPM header"
    rgb = raw[len(hdr):]
    gb = glyph_bad(rgb)
    print(f"GLYPH text={TEXT} frame={last.name} bad_cells={gb}")
    sys.exit(0 if gb == 0 else 1)
assert len(files) == frames, f"expected {frames} PPMs, found {len(files)}"
blank = white = 0; min_clusters = 999; max_clusters = 0; cluster_sum = 0
min_px = 255; max_px = 0; prev = None; distinct_frames = 0
last_rgb = b""
for p in files:
    raw = p.read_bytes(); hdr = f"P6\n{W} {H}\n255\n".encode()
    assert raw.startswith(hdr), f"{p.name}: bad PPM header"
    rgb = raw[len(hdr):]
    assert len(rgb) == W * H * 3, f"{p.name}: wrong pixel count {len(rgb)}"
    clusters = set(); lo = 255; hi = 0; n_nonzero = 0
    for j in range(0, len(rgb), 3):
        r, g, b = rgb[j], rgb[j+1], rgb[j+2]
        clusters.add((r >> 5, g >> 5, b >> 5))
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
    prev = rgb; last_rgb = rgb
gb = glyph_bad(last_rgb)
print(f"VISUAL frames={len(files)} size={W}x{H} blank={blank} white={white} "
      f"clusters_min={min_clusters} clusters_max={max_clusters} clusters_avg={cluster_sum/len(files):.1f} "
      f"pixel_min={min_px} pixel_max={max_px} distinct_frames={distinct_frames} glyph_bad={gb}")
sys.exit(0 if (blank == 0 and white == 0 and min_clusters >= 4 and distinct_frames >= 2 and gb == 0) else 1)
PY

# 2a. text data sabotage: "LILA" -> "XILA"; build and pixel check must fail.
python3 - "$SRC" "$OUT/sab_text.ts" >"$OUT/sab_text.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes(); old = b'fillText("LILA"'; new = b'fillText("XILA"'
assert base.count(old) == 1, "text anchor not unique/found"
txt = base.replace(old, new, 1); assert txt != base, "text sabotage did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE text data LILA -> XILA sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
if [ $? -eq 0 ] && ! cmp -s "$SRC" "$OUT/sab_text.ts"; then
    if "$LILAC" build "$OUT/sab_text.ts" -o "$OUT/sab_text.libyte" >"$OUT/sab_text_build.log" 2>&1 && [ -s "$OUT/sab_text.libyte" ]; then
        rm -rf "$OUT/sab_text_frames"; mkdir -p "$OUT/sab_text_frames"
        ( cd "$OUT" && "$RUNNER" "$OUT/sab_text.libyte" --noauto --no-audio --frames "$FRAMES" --movie "$MOVIE" --ppm-dir "$OUT/sab_text_frames" ) >"$OUT/sab_text_run.log" 2>&1
        python3 "$OUT/visual_check.py" glyph-only "$OUT/sab_text_frames" "$FRAMES" >"$OUT/sab_text_glyph.log" 2>&1
        grc=$?
        if [ "$grc" -ne 0 ] && grep -q 'bad_cells=[1-9]' "$OUT/sab_text_glyph.log"; then
            ok "text sabotage landed: $(cat "$OUT/sab_text.log"); visual text check fails ($(cat "$OUT/sab_text_glyph.log"))"
        else
            bad "text sabotage did not break glyph pixel check (rc=$grc)"
        fi
    else
        bad "sabotaged-text cart failed to build"; tail -4 "$OUT/sab_text_build.log" 2>/dev/null
    fi
else
    bad "text-data sabotage did not land"
fi

# 2b. audio data sabotage: buffer sample 0.25 -> 0.75; 60f audio hash must move.
python3 - "$SRC" "$OUT/sab_audio.ts" >"$OUT/sab_audio.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes()
old = b"  0.0, 0.25, 0.5, 0.25, 0.0, -0.25, -0.5, -0.25,"
new = b"  0.0, 0.75, 0.5, 0.25, 0.0, -0.25, -0.5, -0.25,"
assert base.count(old) == 1, "audio buffer anchor not unique/found"
txt = base.replace(old, new, 1); assert txt != base, "audio sabotage did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE audio buffer data 0.25 -> 0.75 sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
if [ $? -eq 0 ] && ! cmp -s "$SRC" "$OUT/sab_audio.ts"; then
    if "$LILAC" build "$OUT/sab_audio.ts" -o "$OUT/sab_audio.libyte" >"$OUT/sab_audio_build.log" 2>&1 && [ -s "$OUT/sab_audio.libyte" ]; then
        sab60_audio=$( ( cd "$OUT" && "$RUNNER" "$OUT/sab_audio.libyte" --noauto --no-audio --frames 60 --movie "$MOVIE" --probe 2>&1 ) | grep -oE 'audio_hash=[0-9A-F]+' | tail -1 | cut -d= -f2 )
        if [ -n "$sab60_audio" ] && [ -n "$base60_audio" ] && [ "$sab60_audio" != "$base60_audio" ]; then
            ok "audio sabotage landed: $(cat "$OUT/sab_audio.log"); 60f audio hash moved $base60_audio -> $sab60_audio (gate audio equality fails)"
        else
            bad "audio sabotage did not move audio hash (base=$base60_audio sab=$sab60_audio)"
        fi
    else
        bad "sabotaged-audio cart failed to build"; tail -4 "$OUT/sab_audio_build.log" 2>/dev/null
    fi
else
    bad "audio-data sabotage did not land"
fi

# 2c. input data sabotage: mutate frame 200 touch x in the movie; end hash must move.
python3 - "$MOVIE" "$OUT/movie_bad.txt" >"$OUT/sab_input.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes(); lines = base.decode().splitlines()
assert len(lines) == 360, "movie length"
old = lines[200]; v = int(old, 16)
v &= ~(0x7F << 17); v |= (20 * 2) << 17   # touch x 32 -> 20 at frame 200
lines[200] = "%08X" % v; txt = ("\n".join(lines) + "\n").encode()
assert txt != base, "input movie sabotage did not change bytes"
dst.write_bytes(txt)
print("SABOTAGE input movie frame 200 mask %s -> %s sha=%s -> %s" % (
    old, lines[200], hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
if [ $? -eq 0 ] && ! cmp -s "$MOVIE" "$OUT/movie_bad.txt"; then
    sab_in_end=$( ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$FRAMES" --movie "$OUT/movie_bad.txt" --state-hash-abi 2>&1 ) | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | tail -1 )
    if [ -n "$sab_in_end" ] && [ -n "$native_end" ] && [ "$sab_in_end" != "$native_end" ]; then
        ok "input sabotage landed: $(cat "$OUT/sab_input.log"); end hash moved $native_end -> $sab_in_end (gate tier/input equality fails)"
    else
        bad "input sabotage did not move end state hash (base=$native_end sab=$sab_in_end)"
    fi
else
    bad "input-data sabotage did not land"
fi

# ---------------------------------------------------------------------------
# 3. 4-tier differential: Zig VM, WASM, C AOT, LLVM AOT over 360 frames
# ---------------------------------------------------------------------------
echo "-- [3] 4-tier differential over $FRAMES frames (Zig VM + WASM + C/LLVM AOT)"
if [ -s "$CART" ]; then
    probe=$(grep -E '^simroot: ' "$OUT/runner_probe.log" | tail -1)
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

    # WASM tier (state hash + chain)
    node scripts/wasm_diff.mjs "$CART" "$FRAMES" "$SAMPLE" --movie "$MOVIE" >"$OUT/wasm.log" 2>&1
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

    # WASM aux probe (audio hash + input/canvas counters)
    node scripts/wasm_dom_aux.mjs "$CART" "$FRAMES" "$MOVIE" --wav "$OUT/wav.wasm.wav" >"$OUT/wasm_aux.log" 2>&1
    wxrc=$?
    if [ "$wxrc" -eq 0 ] && grep -q '^WASM_AUX found=1 ' "$OUT/wasm_aux.log"; then
        echo "  WASM_AUX $(grep '^WASM_AUX ' "$OUT/wasm_aux.log" | tail -1)"
    else
        bad "WASM dom aux probe failed (rc=$wxrc)"; tail -3 "$OUT/wasm_aux.log" >&2
    fi

    # C/LLVM AOT with the SAME movie + aux dump
    LILA_DIFF_MOVIE="$MOVIE" LILA_DIFF_DOM_AUDIO=1 LILA_DIFF_WAV_BASE="$OUT/wav" bash scripts/run_diff.sh "$SRC" "$FRAMES" >"$OUT/run_diff.log" 2>&1
    drc=$?
    if [ "$drc" -eq 0 ] && grep -qE 'C:OK.*LLVM:OK' "$OUT/run_diff.log" \
       && grep -qE 'PASS 1.*FAIL 0' "$OUT/run_diff.log"; then
        ok "AOT differential: C:OK LLVM:OK over $FRAMES frames (interp == C == LLVM, PASS 1 FAIL 0, same movie)"
    else
        bad "run_diff.sh failed (rc=$drc)"; tail -8 "$OUT/run_diff.log" >&2
    fi
    BASE="${BASE:-$TMPDIR}"; aot_n="${SRC##*/}"; aot_work="$TMPDIR/aotdiff"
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
    # 4-tier audio hash + input/canvas counters equality
    if [ -s "$C_LOG" ] && [ -s "$LL_LOG" ] && [ -s "$OUT/wasm_aux.log" ]; then
        python3 - "$OUT/runner_probe.log" "$OUT/wasm_aux.log" "$C_LOG" "$LL_LOG" "$native_end" "$FRAMES" >"$OUT/tiers.log" 2>&1 <<'PY'
import re, sys
rp, wp, cp, lp, native_end, frames = sys.argv[1:7]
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
def parse_c(p, passn="aot"):
    t = open(p, errors="replace").read()
    m = re.search(r"^DOM_AUDIO pass=%s (.*)$" % passn, t, re.M)
    assert m and "found=1" in m.group(1), "DOM_AUDIO found=1 missing in %s" % p
    return dict(re.findall(r"(\w+)=([^\s]+)", m.group(1)))
z = parse_z(rp); w = parse_w(wp); c = parse_c(cp); l = parse_c(lp)
assert w["hash"] == z["hash"]
fields = ["audio_hash", "canvas_frame", "quads", "grads", "polls", "touch_starts", "touch_moves", "touch_ends", "key_down", "key_press", "touch_phase"]
def norm(d, k):
    v = d[k]
    if k in ("key_down", "key_press"):
        return "%08X" % int(v, 16)
    if k == "audio_hash":
        return v.upper()
    return str(int(float(v)))
vals = {k: {"zig": norm(z, k), "wasm": norm(w, k), "c": norm(c, k), "llvm": norm(l, k)} for k in fields}
bad = 0
for k in fields:
    if len(set(vals[k].values())) != 1:
        bad += 1; print("MISMATCH", k, vals[k])
print("TIERS audio_hash=%s fields_equal=%d/%d audio_samples=%s audio_peak=%s" % (
    vals["audio_hash"]["zig"], len(fields) - bad, len(fields), z.get("audio_samples", "?"), z.get("audio_peak", "?")))
sys.exit(0 if bad == 0 else 1)
PY
        trc=$?
        tstat=$(cat "$OUT/tiers.log")
        if [ "$trc" -eq 0 ]; then
            ok "4-tier audio/input parity: $tstat"
        else
            bad "4-tier audio/input parity mismatch: $tstat"
        fi
    else
        bad "missing tier logs for audio/input parity"
    fi

    # 3b. WAV output: the WebAudio aux PCM[735] is routed through the engine
    # audio pull into the runner's game.wav and the WASM/C/LLVM harnesses.
    echo "  WAV: WebAudio shim PCM -> engine audio pull -> game.wav (4 tiers)"
    cat > "$OUT/wav_check.py" <<'PY'
import math, struct, sys
wav, frames, expected = sys.argv[1], int(sys.argv[2]), sys.argv[3].upper()
d = open(wav, "rb").read()
n = frames * 735
errs = []
if len(d) < 44:
    errs.append("short")
else:
    riff, riff_sz = d[0:4], struct.unpack_from("<I", d, 4)[0]
    wavefmt = d[8:16]
    fmt_sz, fmt, ch, sr, br, align, bits = struct.unpack_from("<IHHIIHH", d, 16)
    data_tag, data_sz = d[36:40], struct.unpack_from("<I", d, 40)[0]
    if riff != b"RIFF": errs.append("riff")
    if wavefmt != b"WAVEfmt ": errs.append("wavefmt")
    if fmt_sz != 16: errs.append("fmtsize")
    if fmt != 1: errs.append("format")
    if ch != 1: errs.append("channels")
    if sr != 44100: errs.append("rate")
    if br != 88200: errs.append("byterate")
    if align != 2: errs.append("align")
    if bits != 16: errs.append("bits")
    if data_tag != b"data": errs.append("data")
    if riff_sz != 36 + n * 2: errs.append("riffsize")
    if data_sz != n * 2: errs.append("datasize")
    if len(d) != 44 + n * 2: errs.append("filesize")
if len(d) == 44 + n * 2:
    pcm = struct.unpack_from("<%dh" % n, d, 44)
else:
    pcm = struct.unpack_from("<%dh" % max(0, (len(d) - 44) // 2), d, 44) if len(d) > 44 else ()
fnv = 14695981039346656037
for s in pcm:
    fnv ^= s & 0xFFFF
    fnv = (fnv * 1099511628211) & 0xFFFFFFFFFFFFFFFF
fnv_hex = "%016X" % fnv
if pcm:
    rms = math.sqrt(sum(float(x) * x for x in pcm) / len(pcm)) / 32768.0
    peak_i = max(abs(x) for x in pcm)
    peak = peak_i / 32768.0
    nonzero = sum(1 for x in pcm if x != 0)
else:
    rms = 0.0; peak_i = 0; peak = 0.0; nonzero = 0
non_silent = peak > 0.001 and rms > 1e-5 and nonzero > n // 10 and len(pcm) == n
match = (fnv_hex == expected) and len(pcm) == n
hdr_ok = len(errs) == 0
ok = hdr_ok and non_silent and match
print("WAV_CHECK file=%s frames=%d samples=%d got_samples=%d size=%d rms=%.6f peak=%.6f peak_abs=%d nonzero=%d fnv=%s expected=%s match=%d header=%s sample_count=%s non_silent=%d ok=%d" % (
    wav.rsplit("/", 1)[-1], frames, n, len(pcm), len(d), rms, peak, peak_i, nonzero, fnv_hex, expected,
    1 if match else 0, "ok" if hdr_ok else "bad:" + ",".join(errs),
    "ok" if len(d) == 44 + n * 2 and len(pcm) == n else "bad", 1 if non_silent else 0, 1 if ok else 0))
sys.exit(0 if ok else 1)
PY
    mkdir -p "$OUT/zig_wav"; rm -f "$OUT/zig_wav/game.wav"
    ( cd "$OUT/zig_wav" && "$RUNNER" "$CART" --noauto --frames "$FRAMES" --movie "$MOVIE" --state-hash-abi ) >"$OUT/zig_wav.log" 2>&1
    zrc=$?
    zig_wav_end=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/zig_wav.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    if [ "$zrc" -eq 0 ] && [ -s "$OUT/zig_wav/game.wav" ]; then
        cp "$OUT/zig_wav/game.wav" "$OUT/wav.zig.wav"
        if [ -n "$native_end" ] && [ "$zig_wav_end" = "$native_end" ]; then
            ok "Zig WAV run (audio enabled): $(grep -oE 'wrote game.wav \([0-9]+ samples\)' "$OUT/zig_wav.log" | tail -1); state hash $zig_wav_end == --no-audio baseline"
        else
            bad "Zig WAV run end hash $zig_wav_end != baseline $native_end"
        fi
    else
        bad "Zig WAV run failed (rc=$zrc)"; tail -4 "$OUT/zig_wav.log" >&2
    fi
    wav_ok=1
    declare -A wav_fnv=()
    for tier in zig wasm c ll; do
        wf="$OUT/wav.$tier.wav"
        if [ ! -s "$wf" ]; then
            bad "missing $tier WAV ($wf)"; wav_ok=0; continue
        fi
        python3 "$OUT/wav_check.py" "$wf" "$FRAMES" "$base_audio" >"$OUT/wav_$tier.log" 2>&1
        wrc=$?
        wout=$(cat "$OUT/wav_$tier.log")
        if [ "$wrc" -eq 0 ]; then
            ok "WAV $tier: $wout"
            wav_fnv[$tier]=$(echo "$wout" | grep -oE 'fnv=[0-9A-F]+' | head -1 | cut -d= -f2)
        else
            bad "WAV $tier check failed: $wout"; wav_ok=0
        fi
    done
    if [ "$wav_ok" -eq 1 ] && [ -s "$OUT/wav.wasm.wav" ] && [ -s "$OUT/wav.c.wav" ] && [ -s "$OUT/wav.ll.wav" ]; then
        if cmp -s "$OUT/wav.zig.wav" "$OUT/wav.wasm.wav" && cmp -s "$OUT/wav.zig.wav" "$OUT/wav.c.wav" && cmp -s "$OUT/wav.zig.wav" "$OUT/wav.ll.wav"; then
            ok "WAV 4-tier PCM identical: Zig = WASM = C AOT = LLVM AOT ($(stat -c%s "$OUT/wav.zig.wav") B, fnv=${wav_fnv[zig]:-?} == audio_hash=$base_audio)"
        else
            bad "WAV 4-tier PCM files differ"
        fi
    else
        bad "WAV 4-tier comparison skipped (missing/failed tier WAV)"
    fi
    # WAV sabotage: tamper the audio pull path (+1 LSB per sample) in a temp
    # copy of runtime/src, rebuild the runner, and assert the 60f WAV check fails.
    rm -rf "$OUT/sab_runtime"; mkdir -p "$OUT/sab_runtime"; cp -a runtime/src "$OUT/sab_runtime/src"
    python3 - "$OUT/sab_runtime/src/dom_2d.zig" >"$OUT/sab_wav.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
p = pathlib.Path(sys.argv[1]); base = p.read_bytes()
old = b"const iv: i32 = @intFromFloat(nf * 32768.0);"
new = b"const iv: i32 = @as(i32, @intFromFloat(nf * 32768.0)) + 1;"
assert base.count(old) == 1, "pullPcm anchor not unique/found"
txt = base.replace(old, new, 1); assert txt != base, "sabotage did not change bytes"
p.write_bytes(txt)
print("SABOTAGE audio path pullPcm +1 LSB sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(txt).hexdigest()[:16]))
PY
    if [ $? -eq 0 ] && ! cmp -s runtime/src/dom_2d.zig "$OUT/sab_runtime/src/dom_2d.zig"; then
        if "$ZIG" build-exe "$OUT/sab_runtime/src/runner.zig" -O ReleaseSafe -lc -femit-bin="$OUT/sab_runner" >"$OUT/sab_runner_build.log" 2>&1; then
            mkdir -p "$OUT/sab_wav"; rm -f "$OUT/sab_wav/game.wav"
            ( cd "$OUT/sab_wav" && "$OUT/sab_runner" "$CART" --noauto --frames 60 --movie "$MOVIE" --state-hash-abi ) >"$OUT/sab_wav_run.log" 2>&1
            srrc=$?
            python3 "$OUT/wav_check.py" "$OUT/sab_wav/game.wav" 60 "$base60_audio" >"$OUT/sab_wav_check.log" 2>&1
            src=$?
            if [ "$srrc" -eq 0 ] && [ -s "$OUT/sab_wav/game.wav" ] && [ "$src" -ne 0 ] \
               && grep -q 'match=0' "$OUT/sab_wav_check.log"; then
                ok "WAV audio-path sabotage landed: $(cat "$OUT/sab_wav.log"); tampered 60f WAV fails check vs base $base60_audio: $(cat "$OUT/sab_wav_check.log")"
            else
                bad "WAV audio-path sabotage did not fail the check (run rc=$srrc check rc=$src)"; tail -3 "$OUT/sab_wav_check.log" "$OUT/sab_wav_run.log" >&2
            fi
        else
            bad "sabotaged-runner build failed"; tail -5 "$OUT/sab_runner_build.log" >&2
        fi
    else
        bad "WAV audio-path sabotage did not land"
    fi

    # anti-vacuous: corrupt WASM input (bit0) on last frame
    node scripts/wasm_diff.mjs "$CART" "$FRAMES" "$SAMPLE" --movie "$MOVIE" --teeth >"$OUT/wasm_teeth.log" 2>&1
    trc=$?
    teeth_end=$(grep -oE "^END [^ ]+ frames=$FRAMES hash=0x[0-9A-F]+" "$OUT/wasm_teeth.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    if [ "$trc" -eq 0 ] && grep -q '^SABOTAGE input=0x1 at frame' "$OUT/wasm_teeth.log" \
       && [ -n "$teeth_end" ] && [ "$teeth_end" != "$native_end" ]; then
        ok "hash anti-vacuous: input mutation landed ($(grep '^SABOTAGE' "$OUT/wasm_teeth.log" | tail -1)); end hash moved $native_end -> $teeth_end"
    else
        bad "hash anti-vacuous: input corruption did not change end hash (teeth=$teeth_end native=$native_end)"
    fi
else
    bad "no built cart; skipping 4-tier differential"
fi

# ---------------------------------------------------------------------------
# 4. Rollback parity: WASM + native C ABI, save@0 -> 60 -> load -> 60 == 60
# ---------------------------------------------------------------------------
echo "-- [4] rollback restore parity (WASM + native C ABI)"
wasm_rb_log=""
if [ -s "$CART" ]; then
    cat > "$OUT/rollback.mjs" <<'MJS'
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
const [cart, sabotageArg] = process.argv.slice(2);
const sabotage = sabotageArg === "--sabotage";
const wasmPath = path.join(process.cwd(), "web/lila.wasm");
const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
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
# 5. Visual frames: 360 PPMs, none blank/white, >= 4 clusters, glyph check
# ---------------------------------------------------------------------------
echo "-- [5] visual frames (360 PPM captures + glyph pixel check on LILA)"
if [ -s "$CART" ]; then
    rm -rf "$OUT/frames"; mkdir -p "$OUT/frames"
    ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$FRAMES" --movie "$MOVIE" --ppm-dir "$OUT/frames" ) >"$OUT/ppm.log" 2>&1
    prc=$?
    if [ "$prc" -eq 0 ]; then
        python3 "$OUT/visual_check.py" full "$OUT/frames" "$FRAMES" >"$OUT/visual.log" 2>&1
        vrc=$?
        vstat=$(cat "$OUT/visual.log")
        if [ "$vrc" -eq 0 ]; then
            ok "visual: $vstat"
        else
            bad "visual frame/glyph check failed: $vstat"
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
echo "-- [6] RG10 parity (canvas-gradient WGSL fragment vs Zig @Vector(8,f32) probe)"
cat > "$OUT/dom_gradient_frag.glsl" <<'GLSL'
precision mediump float;
uniform vec3 uColor;
uniform float uGain;
varying vec3 vNormal;
varying vec3 vPos;
void main() {
  vec3 p = vPos;
  float t = clamp(p.x * 0.5 + 0.25, 0.0, 1.0);
  vec3 lin = mix(uColor, vec3(0.75, 0.5, 0.25), t);
  float d = sqrt(p.x * p.x + p.y * p.y);
  vec3 rad = mix(vec3(0.25, 0.5, 0.75), lin, clamp(d * 0.5, 0.0, 1.0));
  gl_FragColor = vec4(rad * uGain + abs(vNormal) * 0.125, 1.0);
}
GLSL
if "$LILAC" glsl "$OUT/dom_gradient_frag.glsl" --stage fragment --wgsl "$OUT/fs.wgsl" --nodes "$OUT/fs.nodes" >"$OUT/glsl.log" 2>&1 \
   && [ -s "$OUT/fs.wgsl" ] && [ -s "$OUT/fs.nodes" ]; then
    ok "canvas-gradient GLSL compiled to WGSL ($(wc -c < "$OUT/fs.wgsl") B, naga-validated) + nodes ($(wc -c < "$OUT/fs.nodes") B)"
else
    bad "lilac glsl gradient fragment failed"; tail -5 "$OUT/glsl.log" >&2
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
    python3 - "$OUT/fs.wgsl" "$OUT/fs_bad.wgsl" >"$OUT/sab_wgsl.log" 2>&1 <<'PY'
import hashlib, pathlib, sys
src = pathlib.Path(sys.argv[1]); dst = pathlib.Path(sys.argv[2])
base = src.read_bytes(); old = b"0.125"; new = b"0.25"
assert base.count(old) == 1, "WGSL literal 0.125 not unique/found"
txt = base.replace(old, new, 1); assert txt != base, "WGSL sabotage did not change bytes"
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
    python3 - "$RUNNER" "$CART" "$FRAMES" "$ROOT" "$OUT" "$MOVIE" >"$OUT/timing.log" 2>&1 <<'PY'
import statistics, subprocess, sys, time
runner, cart, frames, root, out, movie = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6]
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
    print("TIMING %s runs=%d median_ms=%.2f min_ms=%.2f max_ms=%.2f spread_ms=%.2f samples_ms=%s" % (
        label, len(samples), med, min(samples), max(samples), max(samples) - min(samples),
        ",".join("%.2f" % s for s in samples)))
    return med, min(samples), max(samples)
zig_cmd = [runner, cart, "--noauto", "--no-audio", "--frames", str(frames), "--movie", movie, "--state-hash-abi"]
wasm_cmd = ["node", root + "/scripts/wasm_diff.mjs", cart, str(frames), str(frames), "--movie", movie]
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

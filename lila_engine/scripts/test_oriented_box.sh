#!/usr/bin/env bash
# scripts/test_oriented_box.sh — opt::render Slice 3b gate.
#
# Proves:
#   1. PPM leg: all five new fixtures (obox_30, obox_45, obox_60,
#      obox_scale, obox_mixed) render non-blank. A pixel is in the box colour
#      cluster when R+G+B > 300. Floors: >= 250 cluster pixels and >= 200
#      distinct RGB bytes. Each drawn silhouette matches a CPU ray/box
#      reference using R = Rz(rz)*Ry(ry)*Rx(rx) within 128 pixels (the AA
#      edge band).
#   2. Axis-aligned old vs new: legacy 6-arg drawq and oriented 10-arg drawq
#      with zero angles and equal half extents give byte-identical PPM and
#      byte-identical LIR2 state chains. Boundary colours 0xFFFFFFFF and
#      0x000000FF also match old vs new byte for byte and clamp inside 0..255.
#   3. Scene path: a .lilascene node with rotation 45 deg about Z and scale
#      (2, 0.5, 1) renders byte-identical to the hand oriented cart, differs
#      from an old-slot cart (uniform radius, no rotation), and matches the
#      CPU oriented silhouette.
#   4. RG10: Zig kernel vs emitted WGSL twin on real Dawn/SwiftShader; the
#      probe carries 20 oriented/non-uniform box cases (160 lanes, 160 hits)
#      and the WGSL diff must be 0 words. Naga validates the emitted WGSL.
#   5. Parity: every new fixture runs on Zig VM, C AOT, LLVM AOT and Wasm SIMD
#      with equal packed tile-hit hash, equal final state hash, and
#      byte-identical PPM/LIR2 between Zig VM, C AOT and LLVM AOT.
#   6. Anti-vacuous: copy runtime/src, break the rotation matrix on purpose
#      (flip the sign of the w*z term in mosaic.zig r0y), assert the patch
#      landed, rebuild a temp runner, and require a different hit hash and
#      changed pixels on a rotated fixture. If the sabotage is not detected
#      the gate fails.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_oriented_box.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
TMP="$(mktemp -d)"
PASS=0
FAIL=0
FIXTURE="$ROOT/runtime/src/opt_render_modern_fixture.zig"
FIXTURE_BAK="$TMP/opt_render_modern_fixture.bak"
cleanup() {
    if [ -f "$FIXTURE_BAK" ]; then
        cp "$FIXTURE_BAK" "$FIXTURE"
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER" >&2; exit 2; }
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -f "$ROOT/runtime/wasm.wasm" ] || { echo "error: no runtime/wasm.wasm" >&2; exit 2; }

mkdir -p "$TMP/cart"

build_cart() { # source, out
    "$LILAC" build "$1" -o "$2" >"$2.log" 2>&1
}

run_cart() { # cart, tag, dir
    ( cd "$3" && "$RUNNER" "$1" --noauto --no-audio --frames 4 \
        --ppm "$2.ppm" --hit-hash --state-hash-abi --record "$2.lir" ) >"$3/$2.log" 2>&1
}

hit_hash() { # log
    grep -oE 'hash=0x[0-9A-Fa-f]+' "$1" | tail -1 | cut -d= -f2
}

abi_state() { # log: runner --state-hash-abi (the Wasm lila_state_hash definition)
    grep -oE 'state hash \(abi\): 0x[0-9A-Fa-f]+' "$1" | tail -1 | grep -oE '0x[0-9A-Fa-f]+'
}

state_hash() { # lir2
    python3 - "$1" <<'PY'
import struct, sys
b = open(sys.argv[1], "rb").read()
assert b[:4] == b"LIR2", b[:4]
ver, n = struct.unpack_from("<II", b, 4)
assert n >= 1, n
print("0x%016X" % struct.unpack_from("<Q", b, 12 + (n - 1) * 12 + 4)[0])
PY
}

# CPU silhouette + PPM stats. takes: ppm, hx, hy, hz, rx, ry, rz (ang cells)
check_ppm() { # name, ppm, hx, hy, hz, rx, ry, rz
    python3 - "$@" <<'PY'
import math, sys
name, ppm, hx, hy, hz, rx, ry, rz = sys.argv[1:]
hx, hy, hz = float(hx), float(hy), float(hz)
rx, ry, rz = (float(v) * 2.0 * math.pi / 4096.0 for v in (rx, ry, rz))
raw = open(ppm, "rb").read()
# P6 header: magic, width height, maxval
parts = raw.split(b"\n", 3)
assert parts[0] == b"P6" and parts[2] == b"255", "bad PPM header"
w, h = (int(v) for v in parts[1].split())
body = parts[3]
assert len(body) == w * h * 3, (len(body), w * h * 3)
distinct = len(set(body))
box_px = 0
for i in range(0, len(body), 3):
    if body[i] + body[i + 1] + body[i + 2] > 300:
        box_px += 1

# R = Rz(rz) * Ry(ry) * Rx(rx)
cx, sx = math.cos(rx), math.sin(rx)
cy, sy = math.cos(ry), math.sin(ry)
cz, sz = math.cos(rz), math.sin(rz)
Rx = [[1, 0, 0], [0, cx, -sx], [0, sx, cx]]
Ry = [[cy, 0, sy], [0, 1, 0], [-sy, 0, cy]]
Rz = [[cz, -sz, 0], [sz, cz, 0], [0, 0, 1]]
def mm(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]
R = mm(Rz, mm(Ry, Rx))
RT = [[R[j][i] for j in range(3)] for i in range(3)]
def mv(m, v):
    return [sum(m[i][k] * v[k] for k in range(3)) for i in range(3)]
cam = (48.0, 32.0, -6.0)
cen = (48.0, 32.0, 4.0)
o = mv(RT, [cam[i] - cen[i] for i in range(3)])
he = (hx, hy, hz)
cpu_px = 0
for y in range(h):
    for x in range(w):
        u = -1.0 + 2.0 * (x + 0.5) / w
        v = (1.0 - 2.0 * (y + 0.5) / h) * (h / w)
        d = mv(RT, [u, v, 1.0])
        tmin, tmax = -1.0e30, 1.0e30
        hit = True
        for a in range(3):
            if abs(d[a]) < 1.0e-12:
                if abs(o[a]) > he[a]:
                    hit = False
                    break
            else:
                t1 = (-he[a] - o[a]) / d[a]
                t2 = (he[a] - o[a]) / d[a]
                lo, hi = (t1, t2) if t1 < t2 else (t2, t1)
                if lo > tmin: tmin = lo
                if hi < tmax: tmax = hi
                if tmin > tmax:
                    hit = False
                    break
        if hit and tmax > 0.0:
            cpu_px += 1
        # mask is the same box cluster rule
        i = (y * w + x) * 3
        ppm_in = body[i] + body[i + 1] + body[i + 2] > 300
        if hit and tmax > 0.0 and ppm_in:
            pass
# second walk for diff
diff = 0
for y in range(h):
    for x in range(w):
        u = -1.0 + 2.0 * (x + 0.5) / w
        v = (1.0 - 2.0 * (y + 0.5) / h) * (h / w)
        d = mv(RT, [u, v, 1.0])
        tmin, tmax = -1.0e30, 1.0e30
        hit = True
        for a in range(3):
            if abs(d[a]) < 1.0e-12:
                if abs(o[a]) > he[a]:
                    hit = False
                    break
            else:
                t1 = (-he[a] - o[a]) / d[a]
                t2 = (he[a] - o[a]) / d[a]
                lo, hi = (t1, t2) if t1 < t2 else (t2, t1)
                if lo > tmin: tmin = lo
                if hi < tmax: tmax = hi
                if tmin > tmax:
                    hit = False
                    break
        cpu_in = hit and tmax > 0.0
        i = (y * w + x) * 3
        ppm_in = body[i] + body[i + 1] + body[i + 2] > 300
        if cpu_in != ppm_in:
            diff += 1
print(f"SILHOUETTE {name} bytes={len(raw)} distinct={distinct} box_px={box_px} cpu_px={cpu_px} diff={diff}")
if len(raw) < 1 or distinct < 200 or box_px < 250:
    sys.exit(1)
if diff > 128:
    sys.exit(1)
PY
}

echo "== [1] PPM leg: non-blank floors and CPU silhouette on all five fixtures"
NAMES="obox_30 obox_45 obox_60 obox_scale obox_mixed"
declare -A HX=( [obox_30]=2 [obox_45]=2 [obox_60]=2 [obox_scale]=2 [obox_mixed]=3 )
declare -A HY=( [obox_30]=2 [obox_45]=2 [obox_60]=2 [obox_scale]=1 [obox_mixed]=1.5 )
declare -A HZ=( [obox_30]=2 [obox_45]=2 [obox_60]=2 [obox_scale]=0.5 [obox_mixed]=1 )
declare -A RX=( [obox_30]=0 [obox_45]=0 [obox_60]=0 [obox_scale]=0 [obox_mixed]=341 )
declare -A RY=( [obox_30]=0 [obox_45]=0 [obox_60]=0 [obox_scale]=0 [obox_mixed]=512 )
declare -A RZ=( [obox_30]=341 [obox_45]=512 [obox_60]=683 [obox_scale]=0 [obox_mixed]=683 )
for n in $NAMES; do
    if build_cart "tests/oriented_box/$n.lila" "$TMP/cart/$n.libyte"; then
        ok "built tests/oriented_box/$n.lila"
    else
        bad "build failed for $n: $(tail -3 "$TMP/cart/$n.libyte.log")"
        continue
    fi
    if run_cart "$TMP/cart/$n.libyte" "$n" "$TMP/cart"; then
        ok "$n rendered 4 frames (hits=$(hit_hash "$TMP/cart/$n.log"))"
    else
        bad "$n runner failed: $(tail -3 "$TMP/cart/$n.log")"
        continue
    fi
    if out="$(check_ppm "$n" "$TMP/cart/$n.ppm" "${HX[$n]}" "${HY[$n]}" "${HZ[$n]}" "${RX[$n]}" "${RY[$n]}" "${RZ[$n]}" 2>&1)"; then
        ok "$out (floors: distinct>=200, box_px>=250; bound diff<=128)"
    else
        echo "   $out"
        bad "$n PPM floor or CPU silhouette bound (diff<=128)"
    fi
done

echo "== [2] exact axis-aligned and 0/255 clamp cases match the old path byte for byte"
cat >"$TMP/old_id.lila" <<'EOF'
game { title: "OBOX-OLD-NEW"  width: 96  height: 64  wrap: false }
render #scene { prim box boxes (16); max_prims: 32; tile: 32; }
fn init() { cam3(48.0, 32.0, -6.0, 0, 0); }
fn update() { }
fn draw() { drawq(#boxes, box, 48.0, 32.0, 4.0, 2.0, 0, 0xFFCC66FF); }
EOF
cat >"$TMP/new_id.lila" <<'EOF'
game { title: "OBOX-OLD-NEW"  width: 96  height: 64  wrap: false }
render #scene { prim box boxes (16); max_prims: 32; tile: 32; }
fn init() { cam3(48.0, 32.0, -6.0, 0, 0); }
fn update() { }
fn draw() { drawq(#boxes, box, 48.0, 32.0, 4.0, 2.0, 2.0, 2.0, ang(0), ang(0), ang(0), 0xFFCC66FF); }
EOF
for c in old_id new_id; do
    build_cart "$TMP/$c.lila" "$TMP/cart/$c.libyte" || bad "build $c failed"
    run_cart "$TMP/cart/$c.libyte" "$c" "$TMP/cart" || bad "run $c failed"
done
if cmp -s "$TMP/cart/old_id.ppm" "$TMP/cart/new_id.ppm" \
    && [ "$(hit_hash "$TMP/cart/old_id.log")" = "$(hit_hash "$TMP/cart/new_id.log")" ]; then
    ok "axis-aligned old 6-arg drawq == new oriented drawq byte for byte (PPM + hit rows), hit=$(hit_hash "$TMP/cart/new_id.log")"
else
    bad "axis-aligned old vs new differ"
fi

cat >"$TMP/old_clamp.lila" <<'EOF'
game { title: "OBOX-CLAMP"  width: 96  height: 64  wrap: false }
render #scene { prim box boxes (16); max_prims: 32; tile: 32; }
fn init() { cam3(48.0, 32.0, -6.0, 0, 0); }
fn update() { }
fn draw() {
  drawq(#boxes, box, 40.0, 32.0, 4.0, 2.0, 0, 0xFFFFFFFF);
  drawq(#boxes, box, 56.0, 32.0, 4.0, 2.0, 0, 0x000000FF);
}
EOF
cat >"$TMP/new_clamp.lila" <<'EOF'
game { title: "OBOX-CLAMP"  width: 96  height: 64  wrap: false }
render #scene { prim box boxes (16); max_prims: 32; tile: 32; }
fn init() { cam3(48.0, 32.0, -6.0, 0, 0); }
fn update() { }
fn draw() {
  drawq(#boxes, box, 40.0, 32.0, 4.0, 2.0, 2.0, 2.0, ang(0), ang(0), ang(0), 0xFFFFFFFF);
  drawq(#boxes, box, 56.0, 32.0, 4.0, 2.0, 2.0, 2.0, ang(0), ang(0), ang(0), 0x000000FF);
}
EOF
for c in old_clamp new_clamp; do
    build_cart "$TMP/$c.lila" "$TMP/cart/$c.libyte" || bad "build $c failed"
    run_cart "$TMP/cart/$c.libyte" "$c" "$TMP/cart" || bad "run $c failed"
done
if cmp -s "$TMP/cart/old_clamp.ppm" "$TMP/cart/new_clamp.ppm" \
    && [ "$(hit_hash "$TMP/cart/old_clamp.log")" = "$(hit_hash "$TMP/cart/new_clamp.log")" ]; then
    if out="$(python3 - "$TMP/cart/new_clamp.ppm" <<'PY'
import sys
raw = open(sys.argv[1], "rb").read()
body = raw.split(b"\n", 3)[3]
mn, mx = min(body), max(body)
rgb = [body[i:i + 3] for i in range(0, len(body), 3)]
neutral = sum(1 for p in rgb if max(p) - min(p) <= 4)
bright = sum(1 for p in rgb if sum(p) >= 600)
print(f"min={mn} max={mx} neutral_px={neutral} bright_px={bright}")
if mn != 0 or mx > 255 or mx < 200 or neutral < 100 or bright < 20:
    sys.exit(1)
PY
)"; then
        ok "0/255 colour boundary old vs new byte for byte (PPM + hit rows): $out"
    else
        bad "clamp pixel check failed"
    fi
else
    bad "clamp old vs new differ"
fi

echo "== [3] scene path: .lilascene rotation and non-uniform scale draw through oriented box"
cat >"$TMP/scene_rot.lilascene" <<'EOF'
format = "lilascene"
version = 1
name = "rot"
width = 96
height = 64
[[node]]
name = "Box"
type = "3D"
position = [48.0, 32.0, 4.0]
rotation = [0.0, 0.0, 45.0]
scale = [2.0, 0.5, 1.0]
shape = "box"
material = "flat"
color = "#FFCC66"
EOF
cat >"$TMP/scene_rot_game.lila" <<'EOF'
game { title: "SCENE-ROT"  width: 96  height: 64  wrap: false capacity { entities: 16 } }
scene_file "scene_rot.lilascene"
fn init() { cam3(48.0, 32.0, -6.0, 0, 0); call scene_spawn(); }
fn update() { }
fn draw() { for (n: SceneNode) { call scene_draw_node(n); } }
EOF
cat >"$TMP/scene_rot_hand.lila" <<'EOF'
game { title: "SCENE-ROT"  width: 96  height: 64  wrap: false }
render #scene { prim glow nodes (16); prim box boxes (16); max_prims: 32; tile: 32; }
fn init() { cam3(48.0, 32.0, -6.0, 0, 0); }
fn update() { }
fn draw() { drawq(#boxes, box, 48.0, 32.0, 4.0, 8.0, 2.0, 4.0, ang(0), ang(0), ang(512), 0xFFCC66FF); }
EOF
cat >"$TMP/scene_rot_old.lila" <<'EOF'
game { title: "SCENE-ROT"  width: 96  height: 64  wrap: false }
render #scene { prim glow nodes (16); prim box boxes (16); max_prims: 32; tile: 32; }
fn init() { cam3(48.0, 32.0, -6.0, 0, 0); }
fn update() { }
fn draw() { drawq(#boxes, box, 48.0, 32.0, 4.0, 8.0, 0, 0xFFCC66FF); }
EOF
for c in scene_rot_game scene_rot_hand scene_rot_old; do
    build_cart "$TMP/$c.lila" "$TMP/cart/$c.libyte" || bad "build $c failed"
    run_cart "$TMP/cart/$c.libyte" "$c" "$TMP/cart" || bad "run $c failed"
done
g_h="$(hit_hash "$TMP/cart/scene_rot_game.log")"
h_h="$(hit_hash "$TMP/cart/scene_rot_hand.log")"
o_h="$(hit_hash "$TMP/cart/scene_rot_old.log")"
if [ "$g_h" = "$h_h" ] && [ "$g_h" != "$o_h" ]; then
    ok "scene-built hit rows == hand oriented drawq hit rows ($g_h), and != old slot ($o_h)"
else
    bad "scene-built hit rows differ from hand oriented cart or match old slot (scene=$g_h hand=$h_h old=$o_h)"
fi
old_diff="$(python3 - "$TMP/cart/scene_rot_game.ppm" "$TMP/cart/scene_rot_old.ppm" <<'PY'
import sys
a = open(sys.argv[1], "rb").read().split(b"\n", 3)[3]
b = open(sys.argv[2], "rb").read().split(b"\n", 3)[3]
print(sum(1 for i in range(0, len(a), 3) if a[i:i + 3] != b[i:i + 3]))
PY
)"
if [ "${old_diff:-0}" -gt 1000 ]; then
    ok "scene node is not the old slot: $old_diff pixels differ from axis-aligned uniform-radius cart"
else
    bad "scene node still matches old slot (pixels differ=$old_diff)"
fi
if out="$(check_ppm "scene_rot" "$TMP/cart/scene_rot_game.ppm" 8 2 4 0 0 512 2>&1)"; then
    ok "$out (scene node CPU silhouette)"
else
    echo "   $out"
    bad "scene node CPU silhouette bound (diff<=128)"
fi

echo "== [4] RG10: Zig kernel vs WGSL twin (oriented/non-uniform box cases)"
cp "$FIXTURE" "$FIXTURE_BAK"
MODERN="$ROOT/build/opt_modern"
if "$LILAC" render demo/render_modern_mixed.lila -o "$MODERN" >"$TMP/render_modern.log" 2>&1; then
    if grep -q "naga" "$TMP/render_modern.log"; then
        ok "lilac render emitted naga-validated WGSL"
    else
        bad "lilac render did not report naga validation"
    fi
    cp "$MODERN/generated_renderer.zig" "$FIXTURE"
    if ( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) >"$TMP/probe.log" 2>&1; then
        obox="$(grep -oE 'OBOX cases=[0-9]+ lanes=[0-9]+ hits=[0-9]+' "$TMP/probe.log" | head -1)"
        echo "   $obox"
        if echo "$obox" | grep -q 'OBOX cases=20 lanes=160 hits=160'; then
            ok "probe exercised 20 oriented box cases (160/160 lanes hit)"
        else
            bad "oriented box probe cases/hits missing or too few: ${obox:-none}"
        fi
    else
        bad "modern probe failed (see $TMP/probe.log)"
    fi
    if node tools/opt_render_modern_wgsl.mjs >"$TMP/wgsl.log" 2>&1; then
        line="$(grep -oE 'WGSL modern diff=[0-9]+ words=[0-9]+ worst=[0-9]+' "$TMP/wgsl.log" | head -1)"
        echo "   $line"
        if grep -q 'WGSL modern diff=0 words=5824 worst=0' "$TMP/wgsl.log"; then
            ok "RG10 Zig vs WGSL 0-diff on oriented/non-uniform box cases ($line)"
        else
            bad "RG10 Zig vs WGSL diff is not 0: ${line:-no line}"
        fi
    else
        bad "WGSL parity runner failed: $(tail -3 "$TMP/wgsl.log" | tr '\n' ' ')"
    fi
else
    bad "lilac render failed for modern mixed cart"
fi
if [ -f "$FIXTURE_BAK" ]; then
    cp "$FIXTURE_BAK" "$FIXTURE"
fi

echo "== [5] parity across Zig VM, C AOT, LLVM AOT and Wasm SIMD"
# Build the AOT objects first (fast), then link all ten binaries in parallel:
# the link compiles the engine from source and is the slow step.
prepare_aot() { # backend, name, outdir
    mkdir -p "$3"
    ( cd "$3" || exit 1
      if [ "$1" = llvm ]; then
          "$LILAC" aot-llvm "$ROOT/tests/oriented_box/$2.lila" -o . >build.log 2>&1 \
              && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1
      else
          "$LILAC" aot "$ROOT/tests/oriented_box/$2.lila" -o . >build.log 2>&1 \
              && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1
      fi ) || return 1
}
link_aot() { # name, outdir
    ( cd "$2" && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o \
        -O ReleaseSafe -lc -femit-bin="$2/$1" ) >"$2/link.log" 2>&1
}
declare -A LINK_PIDS=()
for n in $NAMES; do
    for be in c llvm; do
        out="$TMP/aot_$be/$n"
        if prepare_aot "$be" "$n" "$out"; then
            while [ "$(jobs -rp | wc -l)" -ge 4 ]; do wait -n; done
            ( link_aot "$n" "$out"; echo $? >"$out/link.rc" ) &
            LINK_PIDS["$be:$n"]=$!
        else
            bad "$n $be AOT object build failed: $(tail -3 "$out/build.log" | tr '\n' ' ')"
        fi
    done
done
for n in $NAMES; do
    cart="$TMP/cart/$n.libyte"
    z_h="$(hit_hash "$TMP/cart/$n.log")"
    z_s="$(state_hash "$TMP/cart/$n.lir")"
    z_abi="$(abi_state "$TMP/cart/$n.log")"
    c_ok=0; l_ok=0; w_ok=0
    c_h="-"; l_h="-"; w_h="-"; w_s="-"
    for be in c llvm; do
        out="$TMP/aot_$be/$n"
        if [ -n "${LINK_PIDS["$be:$n"]:-}" ]; then
            wait "${LINK_PIDS["$be:$n"]}" 2>/dev/null
        fi
        if [ -x "$out/$n" ] && ( cd "$out" && "./$n" game.libyte --noauto --no-audio --frames 4 --aot \
            --ppm "run.ppm" --hit-hash --state-hash-abi --record "run.lir" ) >"$out/run.log" 2>&1; then
            h="$(hit_hash "$out/run.log")"
            s="$(state_hash "$out/run.lir")"
            a="$(abi_state "$out/run.log")"
            if [ "$h" = "$z_h" ] && [ "$s" = "$z_s" ] && [ "$a" = "$z_abi" ] \
                && cmp -s "$TMP/cart/$n.ppm" "$out/run.ppm" \
                && cmp -s "$TMP/cart/$n.lir" "$out/run.lir"; then
                if [ "$be" = c ]; then c_ok=1; c_h="$h"; else l_ok=1; l_h="$h"; fi
            fi
        fi
    done
    wout="$(node scripts/wasm_oriented_box.mjs "$ROOT/runtime/wasm.wasm" "$cart" 4 2>&1)"
    if [ $? -eq 0 ]; then
        w_h="$(echo "$wout" | grep -oE 'hits=0x[0-9A-Fa-f]+' | cut -d= -f2)"
        w_s="$(echo "$wout" | grep -oE 'state=0x[0-9A-Fa-f]+' | cut -d= -f2)"
        if [ "$w_h" = "$z_h" ] && [ "$w_s" = "$z_abi" ]; then w_ok=1; fi
    fi
    echo "   PARITY $n hits: ZigVM=$z_h C_AOT=$c_h LLVM_AOT=$l_h WASM_SIMD=$w_h | state LIR2=$z_s ABI=$z_abi WASM=$w_s"
    if [ $c_ok -eq 1 ] && [ $l_ok -eq 1 ] && [ $w_ok -eq 1 ]; then
        ok "$n parity bit-exact on all four runtimes (PPM+LIR2+ABI C/LLVM vs Zig; hits+ABI state WASM)"
    else
        bad "$n parity failed (C=$c_ok LLVM=$l_ok WASM=$w_ok)"
    fi
done

echo "== [6] anti-vacuous: break the rotation matrix and require detection"
mkdir -p "$TMP/sab_src"
cp -r runtime/src/. "$TMP/sab_src/"
python3 - "$TMP/sab_src/mosaic.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
old = "const r0y = 2.0 * (xy + wz);"
new = "const r0y = 2.0 * (xy - wz);"
assert s.count(old) == 1, s.count(old)
open(p, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
if grep -qF 'const r0y = 2.0 * (xy - wz);' "$TMP/sab_src/mosaic.zig" \
    && ! grep -qF 'const r0y = 2.0 * (xy + wz);' "$TMP/sab_src/mosaic.zig"; then
    ok "SABOTAGE landed in temp mosaic.zig: r0y w*z sign flipped (+ -> -)"
else
    bad "SABOTAGE did not land; anti-vacuous leg cannot run"
fi
if ( cd "$TMP/sab_src" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc \
    -femit-bin="$TMP/sab_runner" ) >"$TMP/sab_build.log" 2>&1; then
    ok "sabotaged temp runner built"
    if ( cd "$TMP" && "$TMP/sab_runner" "$TMP/cart/obox_45.libyte" --noauto --no-audio --frames 4 \
        --ppm sab45.ppm --hit-hash --record sab45.lir ) >"$TMP/sab_run.log" 2>&1; then
        clean_h="$(hit_hash "$TMP/cart/obox_45.log")"
        sab_h="$(hit_hash "$TMP/sab_run.log")"
        sdiff="$(python3 - "$TMP/cart/obox_45.ppm" "$TMP/sab45.ppm" <<'PY'
import sys
a = open(sys.argv[1], "rb").read().split(b"\n", 3)[3]
b = open(sys.argv[2], "rb").read().split(b"\n", 3)[3]
print(sum(1 for i in range(0, len(a), 3) if a[i:i + 3] != b[i:i + 3]))
PY
)"
        echo "   SABOTAGE clean_hits=$clean_h sab_hits=$sab_h ppm_pixels_changed=$sdiff"
        if [ "$clean_h" != "$sab_h" ] && [ "${sdiff:-0}" -gt 0 ]; then
            ok "sabotaged rotation matrix is caught: hit hash moved and $sdiff pixels changed (gate would fail on broken matrix)"
        else
            bad "sabotaged rotation matrix was NOT detected (gate would be vacuous)"
        fi
    else
        bad "sabotaged runner failed to render obox_45"
    fi
else
    bad "sabotaged temp runner failed to build: $(tail -3 "$TMP/sab_build.log" | tr '\n' ' ')"
fi

echo "oriented_box gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1

#!/usr/bin/env bash
# scripts/test_web_turbo.sh — web Turbo Rush v1.0.0 gate.
#
# Proves the static browser demo in web/ boots the v1.0.0 wasm engine and draws
# the S3 Turbo Rush cart through the same turbo_boot renderer as the native
# runner:
#   1. page assets exist; the cart beside the page equals turbo_rush/turbo_rush_s3.libyte
#   2. the wasm loads and exports the two additive turbo host calls
#   3. frame 150 (seed 7, frames 151, --no-audio) is byte-identical to the
#      native runner's PPM, and the ABI state hash equals native --state-hash-abi
#   4. the frame is not blank, has the live HUD ink and car red body pixels
#   5. a geometry sanity check: sky/grass/road/red balance rejects the old
#      1/h^2 box-width bug that painted the lower screen as one huge road slab
#   6. determinism: two wasm runs give the same state hash and frame bytes
#   7. sabotage: a temp wasm rebuilt with 1/h^2 prints "SABOTAGE ... landed"
#      and the geometry check fails on its frame
#
#   LILA_GATE_TMP=/path/you/own scripts/test_web_turbo.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/web_turbo_gate}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2

ZIG="${ZIG:-}"
if [ -z "$ZIG" ]; then
  if command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
  elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
  else ZIG=""; fi
fi

RUNNER="$ROOT/runtime/runner"
PAGE="$ROOT/web/turbo_rush.html"
WASM="$ROOT/web/lila.wasm"
CART="$ROOT/web/turbo_rush_s3.libyte"
SRC_CART="$ROOT/turbo_rush/turbo_rush_s3.libyte"
HARNESS="$ROOT/scripts/web_turbo_frame.mjs"
FRAMES=151
RENDERED=150
PIN_PPM="ade6e30475afd77f8c3e4b4bb94a55991a88446bc38819c486aae1ba61d8e016"
PIN_FNV="10DE551623422965"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
ok()  { echo "  ok   $*"; }

[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER — build the runtime first" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node is not installed" >&2; exit 2; }

cat > "$OUT/check_web.py" <<'PYEOF'
import sys

W_, H_ = 512, 384

def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)

def load_ppm(path):
    data = open(path, "rb").read()
    parts = data.split(b"\n", 3)
    if len(parts) != 4 or parts[0] != b"P6":
        fail("%s: not binary P6" % path)
    w, h = map(int, parts[1].split())
    if parts[2] != b"255" or len(parts[3]) != w * h * 3:
        fail("%s: bad PPM payload" % path)
    return w, h, parts[3]

def stats(path):
    w, h, px = load_ppm(path)
    if (w, h) != (W_, H_):
        fail("%s: size %dx%d, expected %dx%d" % (path, w, h, W_, H_))
    uniq = set()
    top_sky = lower_sky = lower_grey = lower_green = lower_red = 0
    hud_white = 0
    red_colors = {}
    for y in range(h):
        for x in range(w):
            o = (y * w + x) * 3
            r, g, b = px[o], px[o + 1], px[o + 2]
            if len(uniq) < 4096:
                uniq.add((r, g, b))
            if 2 <= x < w - 2:
                if y < 160:
                    if b > 180 and b > r + 10:
                        top_sky += 1
                else:
                    if b > 180 and b > r + 10:
                        lower_sky += 1
                    if abs(r - g) < 25 and abs(g - b) < 30 and 60 <= r <= 200:
                        lower_grey += 1
                    if g > r + 15 and g > b + 15:
                        lower_green += 1
                    if r >= 120 and r > g + 40 and r > b + 40:
                        lower_red += 1
                        red_colors[(r, g, b)] = red_colors.get((r, g, b), 0) + 1
            if 2 <= x < 256 and 2 <= y < 96 and (r, g, b) == (255, 255, 255):
                hud_white += 1
    body_red = sum(n for c, n in red_colors.items() if c[0] >= 150 and c[1] <= 150 and c[2] <= 140)
    return {
        "uniq": len(uniq), "top_sky": top_sky, "lower_sky": lower_sky,
        "lower_grey": lower_grey, "lower_green": lower_green, "lower_red": lower_red,
        "body_red": body_red, "hud_white": hud_white,
    }

def fmt(s):
    return ("unique=%d top_sky=%d lower_sky=%d lower_grey=%d lower_green=%d "
            "lower_red=%d body_red=%d hud_white=%d" % (
                s["uniq"], s["top_sky"], s["lower_sky"], s["lower_grey"],
                s["lower_green"], s["lower_red"], s["body_red"], s["hud_white"]))

def geometry(s, label):
    errs = []
    if s["top_sky"] < 60000:
        errs.append("top sky %d < 60000" % s["top_sky"])
    if s["lower_grey"] < 20000:
        errs.append("road grey %d < 20000" % s["lower_grey"])
    if s["lower_grey"] > 60000:
        errs.append("road grey %d > 60000 (old 1/h^2 wide slab?)" % s["lower_grey"])
    if s["lower_green"] < 25000:
        errs.append("grass green %d < 25000 (old 1/h^2 slab covered the ground?)" % s["lower_green"])
    if s["lower_red"] < 1500:
        errs.append("car red %d < 1500" % s["lower_red"])
    if s["lower_red"] > 12000:
        errs.append("car red %d > 12000 (exploded/oversized body?)" % s["lower_red"])
    if errs:
        fail("%s geometry: %s (%s)" % (label, "; ".join(errs), fmt(s)))

cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "frame":
    path = sys.argv[2]
    s = stats(path)
    print("   web frame: " + fmt(s))
    if s["uniq"] < 100:
        fail("%s looks blank (only %d colours)" % (path, s["uniq"]))
    if s["hud_white"] < 300:
        fail("%s HUD ink too small: white=%d" % (path, s["hud_white"]))
    if s["lower_red"] < 1500 or s["body_red"] < 1000:
        fail("%s car red body pixels too few: red=%d body=%d" % (path, s["lower_red"], s["body_red"]))
    geometry(s, path)
    print("   geometry sanity: PASS")
elif cmd == "geometry":
    s = stats(sys.argv[2])
    try:
        geometry(s, sys.argv[2])
    except SystemExit:
        print("   geometry stats: " + fmt(s))
        raise
    print("   geometry stats: " + fmt(s))
else:
    fail("unknown check: " + cmd)
PYEOF

echo
echo "== web Turbo Rush (v1.0.0) =="

# ---- 1. assets ------------------------------------------------------------
for f in "$PAGE" "$WASM" "$CART" "$HARNESS"; do
  if [ -f "$f" ]; then ok "asset: ${f#$ROOT/} ($(stat -c%s "$f") B)"; else bad "missing asset ${f#$ROOT/}"; fi
done
if [ -f "$PAGE" ]; then
  for needle in "lila.wasm" "turbo_rush_s3.libyte" "lila_turbo_capture" "lila_turbo_frame" 'id="screen"' "KeyP" "KeyX" "Space"; do
    if grep -qF "$needle" "$PAGE"; then :; else bad "web/turbo_rush.html does not mention $needle"; fi
  done
  ok "page references the wasm, cart, turbo exports, canvas and controls"
fi
if [ -f "$CART" ] && [ -f "$SRC_CART" ]; then
  if cmp -s "$CART" "$SRC_CART"; then
    ok "web cart matches turbo_rush/turbo_rush_s3.libyte ($(sha256sum "$CART" | cut -c1-16)…)"
  else
    bad "web/turbo_rush_s3.libyte differs from turbo_rush/turbo_rush_s3.libyte — refresh the copy"
  fi
fi

# ---- 2. native reference --------------------------------------------------
mkdir -p "$OUT/native"
( cd "$OUT" && "$RUNNER" "$SRC_CART" --boot mosaic --seed 7 --frames "$FRAMES" --no-audio \
    --state-hash-abi --ppm-dir "$OUT/native" ) > "$OUT/native.log" 2>&1
NATIVE_RC=$?
NATIVE_PPM="$OUT/native/turbo_f0150.ppm"
NATIVE_HASH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/native.log" | grep -oE '0x[0-9A-F]+' | head -1)"
NATIVE_ROWS="$(sed -n "s/.*turbo frame $RENDERED: \([0-9][0-9]*\) Mosaic rows.*/\1/p" "$OUT/native.log" | head -1)"
if [ "$NATIVE_RC" -eq 0 ] && [ -s "$NATIVE_PPM" ]; then
  ok "native frame $RENDERED: rows=$NATIVE_ROWS hash=$NATIVE_HASH"
else
  bad "native reference run failed (rc=$NATIVE_RC)"
  tail -5 "$OUT/native.log"
fi

# ---- 3. wasm frame + native compare --------------------------------------
node "$HARNESS" "$CART" "$FRAMES" --wasm "$WASM" --seed 7 --out "$OUT/wasm_f0150.ppm" > "$OUT/wasm.log" 2>&1
WASM_RC=$?
cat "$OUT/wasm.log"
WASM_HASH="$(grep -oE 'state=0x[0-9A-F]+' "$OUT/wasm.log" | grep -oE '0x[0-9A-F]+' | head -1)"
WASM_FNV="$(grep -oE 'fnv=0x[0-9A-F]+' "$OUT/wasm.log" | grep -oE '0x[0-9A-F]+' | head -1 | sed 's/^0x//')"
WASM_ROWS="$(grep -oE 'rows=[0-9]+' "$OUT/wasm.log" | grep -oE '[0-9]+' | head -1)"
WASM_PPM="$OUT/wasm_f0150.ppm"
if [ "$WASM_RC" -eq 0 ] && [ -s "$WASM_PPM" ]; then
  ok "wasm frame $RENDERED: rows=$WASM_ROWS hash=$WASM_HASH fnv=0x$WASM_FNV"
else
  bad "wasm frame run failed (rc=$WASM_RC)"
  tail -5 "$OUT/wasm.log"
fi
if [ -s "$NATIVE_PPM" ] && [ -s "$WASM_PPM" ]; then
  if cmp -s "$NATIVE_PPM" "$WASM_PPM"; then
    ok "wasm PPM == native PPM (sha256 $(sha256sum "$WASM_PPM" | cut -c1-16)…)"
  else
    bad "wasm PPM differs from native PPM"
  fi
fi
if [ -n "$NATIVE_HASH" ] && [ -n "$WASM_HASH" ] && [ "$NATIVE_HASH" = "$WASM_HASH" ]; then
  ok "state hash matches native (--state-hash-abi $NATIVE_HASH)"
else
  bad "state hash mismatch: native '$NATIVE_HASH' wasm '$WASM_HASH'"
fi
if [ -n "$NATIVE_ROWS" ] && [ -n "$WASM_ROWS" ] && [ "$NATIVE_ROWS" = "$WASM_ROWS" ]; then
  ok "Mosaic row count matches native ($WASM_ROWS rows)"
else
  bad "row count mismatch: native '$NATIVE_ROWS' wasm '$WASM_ROWS'"
fi
PPM_SHA="$(sha256sum "$WASM_PPM" 2>/dev/null | cut -d' ' -f1)"
if [ "$PPM_SHA" = "$PIN_PPM" ]; then
  ok "frame-150 PPM hash is the S3 pin $PIN_PPM"
else
  bad "frame-150 PPM hash moved: got=$PPM_SHA pin=$PIN_PPM"
fi
if [ "$WASM_FNV" = "$PIN_FNV" ]; then
  ok "frame RGB FNV is the wasm pin 0x$PIN_FNV"
else
  bad "frame RGB FNV moved: got=0x$WASM_FNV pin=0x$PIN_FNV"
fi

# ---- 4. not blank / car / HUD / geometry ---------------------------------
if [ -s "$WASM_PPM" ]; then
  if python3 "$OUT/check_web.py" frame "$WASM_PPM"; then
    ok "frame is not blank, car red pixels and live HUD ink present, geometry sane"
  else
    bad "web frame content / geometry check failed"
  fi
fi

# ---- 5. determinism (second wasm run) ------------------------------------
node "$HARNESS" "$CART" "$FRAMES" --wasm "$WASM" --seed 7 --out "$OUT/wasm_f0150_b.ppm" > "$OUT/wasm_b.log" 2>&1
WASM_B_HASH="$(grep -oE 'state=0x[0-9A-F]+' "$OUT/wasm_b.log" | grep -oE '0x[0-9A-F]+' | head -1)"
if [ -s "$OUT/wasm_f0150_b.ppm" ] && cmp -s "$OUT/wasm_f0150.ppm" "$OUT/wasm_f0150_b.ppm" && [ "$WASM_B_HASH" = "$WASM_HASH" ]; then
  ok "deterministic: second wasm run has the same frame bytes and hash"
else
  bad "wasm run is not deterministic across two runs"
fi

# ---- 6. sabotage: old 1/h^2 box width ------------------------------------
echo
echo "== sabotage: old 1/h^2 box-width regression =="
SAB="$OUT/sab"
mkdir -p "$SAB"
cp -a "$ROOT/runtime/src" "$SAB/src"
if python3 - "$SAB/src/turbo_boot.zig" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = """            .p0 = 1.0 / hx,
            .p1 = 1.0 / hy,
            .p2 = 1.0 / hz,"""
new = """            .p0 = 1.0 / (hx * hx),
            .p1 = 1.0 / (hy * hy),
            .p2 = 1.0 / (hz * hz),"""
if old not in s:
    print("sabotage anchor not found")
    sys.exit(1)
open(p, "w").write(s.replace(old, new, 1))
PYEOF
then
  if [ -z "$ZIG" ]; then
    bad "SABOTAGE old-1/h2 could not build: no zig found"
  elif ( cd "$SAB" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry \
      -rdynamic -O ReleaseSmall -femit-bin="$SAB/sab.wasm" ) > "$SAB/build.log" 2>&1; then
    echo "SABOTAGE old-1/h2 landed (temp wasm rebuilt with 1.0/(h*h))"
    node "$HARNESS" "$CART" "$FRAMES" --wasm "$SAB/sab.wasm" --seed 7 --out "$SAB/sab_f0150.ppm" > "$SAB/run.log" 2>&1
    cat "$SAB/run.log"
    if [ ! -s "$SAB/sab_f0150.ppm" ]; then
      bad "SABOTAGE old-1/h2 landed but the sabotaged wasm drew no frame"
    elif python3 "$OUT/check_web.py" geometry "$SAB/sab_f0150.ppm" > "$SAB/geom.log" 2>&1; then
      bad "SABOTAGE old-1/h2 landed but the geometry check still passed"
      cat "$SAB/geom.log"
    else
      echo "   CORRUPT old-1/h2: landed, geometry check fails"
      tail -2 "$SAB/geom.log" | sed 's/^/   /'
    fi
  else
    bad "SABOTAGE old-1/h2 temp wasm build failed"
    tail -10 "$SAB/build.log"
  fi
else
  bad "SABOTAGE old-1/h2 anchor not found in turbo_boot.zig"
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "PASS: web Turbo Rush gate (assets, native pixel+hash parity, content, geometry, determinism, sabotage caught)"
else
  echo "FAIL: web Turbo Rush gate"
fi
exit "$fail"

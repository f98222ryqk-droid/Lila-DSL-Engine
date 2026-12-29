#!/usr/bin/env bash
# scripts/test_C5_webgpu.sh — Lane C slice C5: native browser WebGPU parity
# against the real WebGL2 stream renderer.
#
# What runs:
#   * builds the browser engine Wasm (runtime/src/wasm.zig) and the
#     demo/web_probe.lila fixture cart from the current tree;
#   * drives web/editor.html in real headless Playwright Chromium with a
#     WebGPU adapter (SwiftShader Vulkan in this sandbox) and the WebGL2
#     renderer in the same browser page;
#   * checks 7 pinned frame/knob configs (A_f1, B_f1, C_f1, E_f1, F_f1,
#     A_f4, E_f4), the exact WebGL2 and WebGPU pixel hashes per frame, the
#     final state hash, max per-channel pixel delta <= 1, and the adapter;
#   * --sabotage moves one WebGPU stream vertex and requires the gate to
#     fail (nonzero exit from this script is the expected caught result;
#     exit 0 means the sabotage was NOT caught and the accept step fails).
#
# Pixel tolerance is 1 LSB: the three A/B frames have 11 gradient-quad
# pixels where f32 interpolation rounds one step differently between the
# GLSL and WGSL backends on SwiftShader; all integer-blend frames are
# bit-identical (maxDiff 0). The exact hashes are pinned below; anything
# above the tolerance fails the gate.
#
# Env: C5_TIMEOUT (default 180 s per browser run), LILA_PLAYWRIGHT_DIR.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
export PATH="$HOME/.cargo/bin:$HOME/.local/zig:$PATH"

TMO="${C5_TIMEOUT:-180}"
OUT="$ROOT/build/c5_webgpu"
mkdir -p "$OUT" "$ROOT/build/c5_pwlibs" "$ROOT/build/c5_fontcache"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
[ -x "$ZIG" ] || { echo "C5 FAIL: no zig at $ZIG"; exit 2; }
[ -x "$LILAC" ] || { echo "C5 FAIL: no lilac at $LILAC (build compiler release first)"; exit 2; }
command -v node >/dev/null 2>&1 || { echo "C5 FAIL: node is required"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "C5 FAIL: python3 is required"; exit 2; }

# ---- build the real engine wasm + fixture cart from this tree ---------------
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding \
    -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin="$OUT/lila.wasm" ) >"$OUT/wasm.log" 2>&1 \
  || { echo "C5 FAIL: engine wasm build (see $OUT/wasm.log)"; exit 2; }
[ -s "$OUT/lila.wasm" ] || { echo "C5 FAIL: wasm missing"; exit 2; }
"$LILAC" build demo/web_probe.lila -o "$OUT/web_probe.libyte" >"$OUT/cart.log" 2>&1 \
  || { echo "C5 FAIL: web_probe cart build (see $OUT/cart.log)"; exit 2; }
[ -s "$OUT/web_probe.libyte" ] || { echo "C5 FAIL: cart missing"; exit 2; }

# ---- Playwright + Chromium + the sandbox's unprivileged shared libraries ---
LIBDIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
if [ ! -d "$LIBDIR/node_modules/playwright" ]; then
  echo "C5: installing Playwright under $LIBDIR"
  LILA_PLAYWRIGHT_DIR="$LIBDIR" LILA_PLAYWRIGHT_TIMEOUT=240 bash scripts/preflight_playwright.sh \
    >"$OUT/preflight.log" 2>&1 || true
fi
if [ ! -d "$LIBDIR/node_modules/playwright" ]; then
  mkdir -p "$LIBDIR"
  ( cd "$LIBDIR" && ([ -f package.json ] || timeout 120 npm init -y) \
      && timeout 240 npm i playwright && timeout 240 npx playwright install chromium ) \
    >"$OUT/npm_playwright.log" 2>&1 \
    || { echo "C5 FAIL: Playwright install failed (see $OUT/preflight.log / $OUT/npm_playwright.log)"; exit 2; }
fi

# Chromium needs libglib/libX11/etc. that the base image lacks. Fetch the
# missing Debian bookworm debs once into build/c5_pwlibs (no root needed).
C5LIB="$ROOT/build/c5_pwlibs"
fetch_deb() { # pkg destdir
  local pkg="$1" dest="$2" url file
  [ -f "$dest/.$pkg.done" ] && return 0
  url="$(curl -sL "https://packages.debian.org/bookworm/amd64/$pkg/download" \
      | grep -oE 'href="[^"]*\.deb"' | head -1 | sed 's/href="//;s/"$//')"
  [ -n "$url" ] || { echo "C5 FAIL: no Debian page for $pkg"; return 1; }
  file="$dest/$(basename "$url")"
  [ -s "$file" ] || curl -sL -o "$file" "$url" || return 1
  dpkg-deb -x "$file" "$dest" || return 1
  touch "$dest/.$pkg.done"
}
for p in libglib2.0-0 libx11-6 libxext6 libxcb1 libxrender1 libxau6 libxdmcp6; do
  fetch_deb "$p" "$C5LIB" || { echo "C5 FAIL: could not fetch Chromium shared library $p"; exit 2; }
done
# Chromium's Skia needs fontconfig to find at least one font; the sandbox
# keeps Debian's DejaVu + fontconfig in ~/sysroot (fall back to system fonts).
SYSROOT="${LILA_SYSROOT:-$HOME/sysroot}"
FONTS=""
if [ -d "$SYSROOT/usr/share/fonts" ]; then FONTS="$SYSROOT/usr/share/fonts"; fi
if [ -z "$FONTS" ] && [ -d /usr/share/fonts ]; then FONTS="/usr/share/fonts"; fi
if [ -z "$FONTS" ]; then
  fetch_deb fonts-dejavu-core "$C5LIB" || { echo "C5 FAIL: could not fetch fallback fonts"; exit 2; }
  FONTS="$C5LIB/usr/share/fonts"
fi
cat > "$OUT/fonts.conf" <<EOF
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <dir>$FONTS</dir>
  <cachedir>$ROOT/build/c5_fontcache</cachedir>
</fontconfig>
EOF

export FONTCONFIG_FILE="$OUT/fonts.conf"
export LILA_PLAYWRIGHT_DIR="$LIBDIR"
export NODE_PATH="$LIBDIR/node_modules${NODE_PATH:+:$NODE_PATH}"
export LD_LIBRARY_PATH="$LIBDIR/libs/lib/x86_64-linux-gnu:$LIBDIR/libs/usr/lib/x86_64-linux-gnu:$LIBDIR/libs/usr/lib/x86_64-linux-gnu/nss:$C5LIB/usr/lib/x86_64-linux-gnu:$C5LIB/lib/x86_64-linux-gnu:$SYSROOT/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

run_harness() {
  timeout "$TMO" node "$ROOT/scripts/c5_webgpu_parity.mjs" \
    --wasm "$OUT/lila.wasm" --cart "$OUT/web_probe.libyte" --web "$ROOT/web" \
    --tol 1 --timeout 60000 >"$OUT/verdict.txt" 2>"$OUT/run.log"
}

# Exact pins from the SwiftShader WebGPU / WebGL2 run (see docs/WEBGPU_C5.md).
verify_verdict() { # verdict-file
  python3 - "$1" <<'PY'
import json, sys
path = sys.argv[1]
try:
    raw = open(path).read().strip()
    j = json.loads(raw[raw.index("{"):]) if raw else {}
except Exception as e:
    print(f"FAIL: verdict parse: {e}")
    sys.exit(1)
# (glPixelHash, gpuPixelHash, stateHash, maxDiff)
EXPECT = {
    "A_f1": ("b23ded943cf165d7", "61fd14c23545d256", "698aedff78f4af0a", 1),
    "B_f1": ("cd54e60f5f93e2ee", "b0fbe21e1252dc7b", "698aedff78f4af0a", 1),
    "C_f1": ("2c65970ab6a8a63e", "2c65970ab6a8a63e", "698aedff78f4af0a", 0),
    "E_f1": ("8006df079bb3d641", "8006df079bb3d641", "698aedff78f4af0a", 0),
    "F_f1": ("d1e1f614b57a0097", "d1e1f614b57a0097", "698aedff78f4af0a", 0),
    "A_f4": ("c7170c8802cdb717", "a4daab818ed14b16", "ca29596d57d13757", 1),
    "E_f4": ("3be4063c65657195", "3be4063c65657195", "ca29596d57d13757", 0),
}
passed = failed = 0
def check(ok, msg):
    global passed, failed
    if ok:
        passed += 1; print("PASS: " + msg)
    else:
        failed += 1; print("FAIL: " + msg)

ad = j.get("adapter") or {}
check(j.get("fail") == 0 and "error" not in j,
      f"overall verdict fail={j.get('fail')} error={j.get('error', 'none')}")
check(bool(ad) and bool(ad.get("vendor")) and bool(ad.get("architecture")),
      f"real WebGPU adapter: vendor={ad.get('vendor')} architecture={ad.get('architecture')} "
      f"device={ad.get('device')} description={ad.get('description')}")
res = {r.get("config"): r for r in (j.get("results") or [])}
check(set(res) == set(EXPECT), f"all {len(EXPECT)} fixture configs present (got {sorted(res)})")
for cfg, (egh, egp, est, emd) in EXPECT.items():
    r = res.get(cfg)
    if not r:
        check(False, f"{cfg}: missing result"); continue
    ok = (r.get("glPixelHash") == egh and r.get("gpuPixelHash") == egp
          and r.get("hash") == est and r.get("fail") == 0
          and r.get("diffCount") == 0 and r.get("parityPixels") is True
          and r.get("tol") == 1 and r.get("maxDiff") == emd
          and r.get("knobs") is not None and r.get("frame") in (1, 4))
    check(ok, f"{cfg}: frame={r.get('frame')} knobs={r.get('knobs')} "
              f"GL={r.get('glPixelHash')} GPU={r.get('gpuPixelHash')} "
              f"state={r.get('hash')} maxDiff={r.get('maxDiff')} tol={r.get('tol')} "
              f"diffCount={r.get('diffCount')} parityPixels={r.get('parityPixels')}")
print(f"C5 RESULT: {passed} passed, {failed} failed")
sys.exit(0 if failed == 0 else 1)
PY
}

if [ "${1:-}" = "--sabotage" ]; then
  # One-line fault: move ONE WebGPU stream vertex (first vertex of the first
  # triangle) 64 px sideways. The WebGL path is untouched, so the parity gate
  # must see a real pixel/hash change and fail. The file is restored on exit.
  BACKUP="$OUT/editor.html.bak"
  cp web/editor.html "$BACKUP" || { echo "sabotage setup failed"; exit 2; }
  trap 'cp "$BACKUP" web/editor.html; rm -f "$BACKUP"' EXIT
  python3 - <<'PY'
p = "web/editor.html"
s = open(p).read()
old = """    const grad = (c0 !== c1 || c1 !== c2) ? 1 : 0;
    const tri = { first: i, add: rAdd, zf: rZf, blend: rAdd, box: null };
    let tminx = 1e9, tminy = 1e9, tmaxx = -1e9, tmaxy = -1e9;
    for (let k = 0; k < 3; k++) {
      const o = (i + k) * 14, v = (i + k) * 9;
      V[v] = dv.getInt16(o, true);
"""
new = old.replace("      V[v] = dv.getInt16(o, true);",
                  "      V[v] = dv.getInt16(o, true) + ((i === 0 && k === 0) ? 64 : 0); // C5 SABOTAGE: one vertex moved")
if s.count(old) != 1:
    raise SystemExit(f"expected exactly one WebGPU vertex parse block, found {s.count(old)}")
open(p, "w").write(s.replace(old, new))
PY
  [ $? -eq 0 ] || { echo "sabotage patch failed"; exit 2; }
  grep -qF 'C5 SABOTAGE: one vertex moved' web/editor.html \
    || { echo "sabotage did not land"; exit 2; }
  echo "SABOTAGE landed: one WebGPU stream vertex moved by 64 px"
  run_harness; rc=$?
  if [ $rc -ne 0 ]; then
    echo "SABOTAGE FAILED: harness did not produce a verdict (rc=$rc); see $OUT/run.log"
    exit 2
  fi
  if python3 - "$OUT/verdict.txt" <<'PY'
import json, sys
raw = open(sys.argv[1]).read().strip()
j = json.loads(raw[raw.index("{"):]) if raw else {}
bad = j.get("fail", 0) > 0 or "error" in j
for r in j.get("results") or []:
    if r.get("fail") or not r.get("parityPixels") or r.get("diffCount", 0) > 0:
        bad = True
sys.exit(0 if bad else 1)
PY
  then
    echo "SABOTAGE caught: mutated WebGPU vertex failed the parity gate"
    exit 1
  else
    echo "SABOTAGE NOT CAUGHT: mutated WebGPU vertex still passed the gate"
    exit 0
  fi
fi

# ---- normal gate ------------------------------------------------------------
echo "== C5: real browser WebGPU vs WebGL2 parity (web_probe, 7 configs) =="
run_harness; rc=$?
if [ $rc -ne 0 ]; then
  echo "C5 FAIL: browser harness did not produce a verdict (rc=$rc)"
  tail -20 "$OUT/run.log" 2>/dev/null | sed 's/^/  /'
  exit 1
fi
verify_verdict "$OUT/verdict.txt"
PYRC=$?
if [ $PYRC -eq 0 ]; then
  echo "C5 OK: WebGPU adapter ran in the browser and every pinned frame/state parity check passed"
  exit 0
fi
echo "C5 FAIL: parity verdict failed (see $OUT/verdict.txt)"
cat "$OUT/run.log" 2>/dev/null | tail -10 | sed 's/^/  /'
exit 1

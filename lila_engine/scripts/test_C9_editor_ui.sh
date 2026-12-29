#!/usr/bin/env bash
# Slice C9 — visual studio editor: project open, build, run and frame preview;
# persistent WebGL2/WebGPU backend selector; headless Playwright gate.
#
# What this gate proves:
#   * builds the real browser engine Wasm (runtime/src/wasm.zig), the
#     demo/web_probe.lila C5 cart and a small c9_project.lila fixture cart from
#     the current tree;
#   * drives web/editor.html headless in two Chromium launches:
#       - default launch (no real WebGPU adapter): the backend selector shows
#         the no-adapter reason, stays on WebGL2, persists the requested
#         preference honestly and reports the fallback;
#       - C5 SwiftShader flags (real adapter): normal boot is still WebGL2,
#         selecting WebGPU switches the real renderer and persists across
#         reload, selecting WebGL2 switches back, and the WebGPU path draws
#         the stage canvas without state-hash changes;
#   * asserts the project and preview panels exist and render real values,
#     including the project open -> build-only -> run -> reset -> step flow;
#   * runs the same deterministic click sequence twice and checks the exact
#     pinned state hashes at frames 0, 5, 8 and 10;
#   * runs the C5 gate suite (?gate=web_probe&c5=1&suite=1) and one C5 single
#     gate path inside the same harness run with the same 7 pinned configs;
#   * fails on any pageerror or console error, and saves screenshots under
#     build/c9_editor_ui/.
#
# --sabotage patches web/editor.html twice and proves both patches land:
#   (a) silently fall back to WebGL2 even when a real adapter exists;
#   (b) drop the entities inspector panel tab.
# Both faults must be reported as FAIL lines and the harness must exit 1;
# this script exits 1 when the sabotage is caught (the accept step expects a
# non-zero gate exit for sabotage), 0 when it is NOT caught, 2 on setup errors.
# The shipped file is restored in an EXIT trap.
#
# Usage: bash lila_engine/scripts/test_C9_editor_ui.sh [--sabotage]
# Env: C9_TIMEOUT (default 240 s), LILA_PLAYWRIGHT_DIR, LILA_SYSROOT.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
export PATH="$HOME/.cargo/bin:$HOME/.local/zig:$PATH"

TMO="${C9_TIMEOUT:-240}"
OUT="$ROOT/build/c9_editor_ui"
mkdir -p "$OUT" "$ROOT/build/c5_pwlibs" "$ROOT/build/c5_fontcache"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
[ -x "$ZIG" ] || { echo "C9 FAIL: no zig at $ZIG"; exit 2; }
[ -x "$LILAC" ] || { echo "C9 FAIL: no lilac at $LILAC (build compiler release first)"; exit 2; }
command -v node >/dev/null 2>&1 || { echo "C9 FAIL: node is required"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "C9 FAIL: python3 is required"; exit 2; }

# ---- build the real engine wasm + fixtures from this tree -------------------
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding \
    -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin="$OUT/lila.wasm" ) >"$OUT/wasm.log" 2>&1 \
  || { echo "C9 FAIL: engine wasm build (see $OUT/wasm.log)"; exit 2; }
[ -s "$OUT/lila.wasm" ] || { echo "C9 FAIL: wasm missing"; exit 2; }
"$LILAC" build demo/web_probe.lila -o "$OUT/web_probe.libyte" >"$OUT/cart.log" 2>&1 \
  || { echo "C9 FAIL: web_probe cart build (see $OUT/cart.log)"; exit 2; }
[ -s "$OUT/web_probe.libyte" ] || { echo "C9 FAIL: cart missing"; exit 2; }

cat > "$OUT/c9_project.lila" <<'LILA'
// c9_project.lila — C9 project-open fixture (same shape as hello pulse).
game { title: "C9PROJECT"  width: 320  height: 240  wrap: false }

key { #left, #right, #up, #fire }
text { #label: "C9 PROJECT" }
sprite #box (4) { poly [ -40,-30, 40,-30, 40,30, -40,30 ] fill: 0x66CCFF grad: 0x3366AA }

global { score: u16 = 0  t: u16 = 0 }

fn update() {
  if (key(#fire)) { score = 0; }
  if (key(#right)) { score = score + 1; }
  t = t + 1;
}

fn draw() {
  draw(#box, 160.0, 120.0, 0, 1.0, 0xFFFFFFFF);
  draw_text(#label, 100.0, 110.0, 0x88CCFFFF);
  draw_num(score, 148.0, 130.0, 0xFFFFFFFF);
}
LILA
"$LILAC" build "$OUT/c9_project.lila" -o "$OUT/c9_project.libyte" >"$OUT/project_cart.log" 2>&1 \
  || { echo "C9 FAIL: c9_project fixture build (see $OUT/project_cart.log)"; exit 2; }
[ -s "$OUT/c9_project.libyte" ] || { echo "C9 FAIL: fixture cart missing"; exit 2; }

# ---- Playwright + Chromium + the sandbox's unprivileged shared libraries ---
LIBDIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
if [ ! -d "$LIBDIR/node_modules/playwright" ]; then
  echo "C9: installing Playwright under $LIBDIR"
  LILA_PLAYWRIGHT_DIR="$LIBDIR" LILA_PLAYWRIGHT_TIMEOUT=240 bash scripts/preflight_playwright.sh \
    >"$OUT/preflight.log" 2>&1 || true
fi
if [ ! -d "$LIBDIR/node_modules/playwright" ]; then
  mkdir -p "$LIBDIR"
  ( cd "$LIBDIR" && ([ -f package.json ] || timeout 120 npm init -y) \
      && timeout 240 npm i playwright && timeout 240 npx playwright install chromium ) \
    >"$OUT/npm_playwright.log" 2>&1 \
    || { echo "C9 FAIL: Playwright install failed (see $OUT/preflight.log / $OUT/npm_playwright.log)"; exit 2; }
fi

C9LIB="${LILA_PWLIBS:-$ROOT/build/c5_pwlibs}"
fetch_deb() { # pkg destdir
  local pkg="$1" dest="$2" url file
  [ -f "$dest/.$pkg.done" ] && return 0
  url="$(curl -sL "https://packages.debian.org/bookworm/amd64/$pkg/download" \
      | grep -oE 'href="[^"]*\.deb"' | head -1 | sed 's/href="//;s/"$//')"
  [ -n "$url" ] || { echo "C9 FAIL: no Debian page for $pkg"; return 1; }
  file="$dest/$(basename "$url")"
  [ -s "$file" ] || curl -sL -o "$file" "$url" || return 1
  dpkg-deb -x "$file" "$dest" || return 1
  touch "$dest/.$pkg.done"
}
for p in libglib2.0-0 libx11-6 libxext6 libxcb1 libxrender1 libxau6 libxdmcp6; do
  fetch_deb "$p" "$C9LIB" || { echo "C9 FAIL: could not fetch Chromium shared library $p"; exit 2; }
done
SYSROOT="${LILA_SYSROOT:-$HOME/sysroot}"
FONTS=""
if [ -d "$SYSROOT/usr/share/fonts" ]; then FONTS="$SYSROOT/usr/share/fonts"; fi
if [ -z "$FONTS" ] && [ -d /usr/share/fonts ]; then FONTS="/usr/share/fonts"; fi
if [ -z "$FONTS" ]; then
  fetch_deb fonts-dejavu-core "$C9LIB" || { echo "C9 FAIL: could not fetch fallback fonts"; exit 2; }
  FONTS="$C9LIB/usr/share/fonts"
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
export LD_LIBRARY_PATH="$LIBDIR/libs/lib/x86_64-linux-gnu:$LIBDIR/libs/usr/lib/x86_64-linux-gnu:$LIBDIR/libs/usr/lib/x86_64-linux-gnu/nss:$C9LIB/usr/lib/x86_64-linux-gnu:$C9LIB/lib/x86_64-linux-gnu:$SYSROOT/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

run_harness() {
  timeout "$TMO" node "$ROOT/scripts/c9_editor_ui.mjs" \
    --wasm "$OUT/lila.wasm" --cart "$OUT/web_probe.libyte" \
    --project "$OUT/c9_project.lila" --web "$ROOT/web" --out "$OUT" \
    --timeout 60000 >"$OUT/verdict.txt" 2>"$OUT/run.log"
}

# Exact pinned hashes for the C9 deterministic click sequence (see
# docs/EDITOR_UI_C9.md). Empty means unpinned (setup error, never a pass).
P_F0="0x8c4b939a4bf93871"
P_F5="0x8ab5c1f084f7f5d7"
P_F8="0x9efc8d1312ff3970"
P_F10="0xafec6041838e4f4"

if [ "${1:-}" = "--sabotage" ]; then
  BACKUP="$OUT/editor.html.bak"
  cp web/editor.html "$BACKUP" || { echo "sabotage setup failed"; exit 2; }
  trap 'cp "$BACKUP" web/editor.html; rm -f "$BACKUP"' EXIT
  python3 - <<'PY'
p = "web/editor.html"
s = open(p).read()
old_a = '  if (c9.adapter !== "present") {\n'
new_a = '  if (c9.adapter !== "present" || true) { // C9 SABOTAGE (a): silent WebGL2 fallback even with a real adapter\n'
if s.count(old_a) != 1:
    raise SystemExit(f"expected exactly one adapter-present guard, found {s.count(old_a)}")
s = s.replace(old_a, new_a)
old_b = '        <button data-tab="ents">entities</button>\n'
new_b = '        <!-- C9 SABOTAGE (b): entities panel tab dropped -->\n'
if s.count(old_b) != 1:
    raise SystemExit(f"expected exactly one entities tab button, found {s.count(old_b)}")
s = s.replace(old_b, new_b)
open(p, "w").write(s)
PY
  [ $? -eq 0 ] || { echo "sabotage patch failed"; exit 2; }
  grep -qF 'C9 SABOTAGE (a): silent WebGL2 fallback even with a real adapter' web/editor.html \
    || { echo "sabotage (a) did not land"; exit 2; }
  if grep -qF '<button data-tab="ents">entities</button>' web/editor.html \
     || ! grep -qF 'C9 SABOTAGE (b): entities panel tab dropped' web/editor.html; then
    echo "sabotage (b) did not land"; exit 2
  fi
  echo "SABOTAGE landed: (a) silent WebGL2 fallback with a real adapter, (b) entities panel tab dropped"
  run_harness; rc=$?
  if [ $rc -ne 1 ]; then
    echo "SABOTAGE NOT CAUGHT: harness exited $rc (expected gate-failure exit 1); see $OUT/verdict.txt / $OUT/run.log"
    tail -20 "$OUT/verdict.txt" 2>/dev/null | sed 's/^/  /'
    exit 0
  fi
  ca=0; cb=0
  grep -qF 'FAIL: adapter: selecting WebGPU switches the real backend' "$OUT/verdict.txt" && ca=1
  grep -qF 'FAIL: no-adapter: all panels exist' "$OUT/verdict.txt" && cb=1
  if [ "$ca" -eq 1 ] && [ "$cb" -eq 1 ]; then
    echo "SABOTAGE caught: (a) adapter WebGPU switch failed and was reported, (b) dropped entities panel was reported"
    grep -E '^FAIL:|^C9 RESULT:' "$OUT/verdict.txt" | head -8 | sed 's/^/  /'
    exit 1
  fi
  echo "SABOTAGE NOT CAUGHT: output missing expected fault lines (a=$ca b=$cb); see $OUT/verdict.txt"
  grep -E '^FAIL:|^C9 RESULT:' "$OUT/verdict.txt" | head -12 | sed 's/^/  /'
  exit 0
fi

# ---- normal gate ------------------------------------------------------------
echo "== C9: editor UI + backend selector + C5 gate in one Playwright run =="
if [ -z "$P_F0" ] || [ -z "$P_F5" ] || [ -z "$P_F8" ] || [ -z "$P_F10" ]; then
  echo "C9 FAIL: state hashes are not pinned in this script (measure first, then pin)"
  exit 2
fi
run_harness; rc=$?
cat "$OUT/verdict.txt"
if [ $rc -ne 0 ]; then
  echo "C9 FAIL: browser harness failed (rc=$rc); see $OUT/run.log"
  tail -20 "$OUT/run.log" 2>/dev/null | sed 's/^/  /'
  exit 1
fi

SHELL_PASS=0; SHELL_FAIL=0
check_line() { # grep fixed string
  if grep -qF "$1" "$OUT/verdict.txt"; then SHELL_PASS=$((SHELL_PASS+1)); echo "PASS: verdict contains $2";
  else SHELL_FAIL=$((SHELL_FAIL+1)); echo "FAIL: verdict missing $2"; fi
}
check_line "C9HASH run1 f0=$P_F0" "pinned state hash f0=$P_F0"
check_line "C9HASH run1 f5=$P_F5" "pinned state hash f5=$P_F5"
check_line "C9HASH run1 f8=$P_F8" "pinned state hash f8=$P_F8"
check_line "C9HASH run1 f10=$P_F10" "pinned state hash f10=$P_F10"
check_line "C9HASH run2 f0=$P_F0" "run2 pinned state hash f0=$P_F0"
check_line "C9HASH run2 f5=$P_F5" "run2 pinned state hash f5=$P_F5"
check_line "C9HASH run2 f8=$P_F8" "run2 pinned state hash f8=$P_F8"
check_line "C9HASH run2 f10=$P_F10" "run2 pinned state hash f10=$P_F10"
for f in shot_no_adapter.png shot_project_panel.png shot_preview_panel.png shot_webgpu_selected.png; do
  if [ -s "$OUT/$f" ]; then SHELL_PASS=$((SHELL_PASS+1)); echo "PASS: screenshot $f ($(stat -c%s "$OUT/$f") bytes)";
  else SHELL_FAIL=$((SHELL_FAIL+1)); echo "FAIL: screenshot $f missing or empty"; fi
done
if [ "$SHELL_FAIL" -eq 0 ]; then
  echo "C9 OK: editor UI, backend selector, deterministic hashes and the C5 gate passed in one run (shell pins $SHELL_PASS/$SHELL_PASS)"
  exit 0
fi
echo "C9 FAIL: shell pin checks failed ($SHELL_FAIL)"
exit 1

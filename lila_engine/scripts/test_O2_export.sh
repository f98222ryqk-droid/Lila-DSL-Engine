#!/usr/bin/env bash
# scripts/test_O2_export.sh — Lane A slice O2 gate.
#
# Proves the opt-in packed export path end to end:
#   1. `lilac export <cart> --soul-opt` runs the existing FORGE packer and the
#      existing soul-opt render bridge on the exported cart, and ships
#      game.lilapak + game.renderer.zig/.wgsl (with the SOUL-OPT LEDGER).
#   2. The default export (flag off) keeps its Slice 16 file set and manifest.
#   3. Playwright Chromium loads the packed bundle through the existing web
#      loader, verifies the sealed pack through lila_pak_* (asset + audio
#      regions), renders a non-blank frame, emits non-zero audio, and matches
#      the unpacked bundle on every one of 60 ABI state hashes (0 mismatches).
#   4. Named errors: --soul-opt with no mapping -> E_EXPORT_ASSETS;
#      --assets without --soul-opt -> E_EXPORT_OPTION.
#
# --sabotage:
#   * flip one byte in the packed game.lilapak; the same browser harness must
#     fail (lila_pak_load digest refusal), proving the pack is load-bearing;
#   * strip the SOUL-OPT LEDGER marker from game.renderer.wgsl; the same soul
#     artifact check must fail.
#   Both mutations are asserted to have landed; the script exits rc=107.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
export PATH="$HOME/.cargo/bin:$PATH"
source "$HOME/.lila_browser_env" 2>/dev/null || true
export LD_LIBRARY_PATH

LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
SOUL="$ROOT/tools/omniopt/soul/target/release/soul"
OUT="${LILA_GATE_TMP:-$ROOT/build/o2_export_gate}"
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1

if [ ! -x "$LILAC" ]; then
  echo "test_O2_export: no lilac at $LILAC (cd compiler && cargo build --release)" >&2
  exit 2
fi
command -v node >/dev/null 2>&1 || { echo "test_O2_export: node is required" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "test_O2_export: python3 is required" >&2; exit 2; }

# Build the existing soul tool when the fresh worktree has no release binary.
if [ ! -x "$SOUL" ]; then
  echo "-- building tools/omniopt/soul (release)"
  ( cd "$ROOT/tools/omniopt/soul" && cargo build --release ) > "$OUT.soul_build.log" 2>&1
  if [ ! -x "$SOUL" ]; then
    echo "test_O2_export: soul build failed (see $OUT.soul_build.log)" >&2
    tail -10 "$OUT.soul_build.log" >&2
    exit 2
  fi
fi

# Playwright/Chromium preflight through the existing script, then its env.
mkdir -p "$OUT" || exit 2
if ! bash "$ROOT/scripts/preflight_playwright.sh" > "$OUT/preflight.log" 2>&1; then
  echo "test_O2_export: playwright preflight failed" >&2
  tail -10 "$OUT/preflight.log" >&2
  exit 2
fi
export LILA_PLAYWRIGHT_DIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
if [ -f "$LILA_PLAYWRIGHT_DIR/env.sh" ]; then
  # shellcheck disable=SC1090
  source "$LILA_PLAYWRIGHT_DIR/env.sh"
  export LD_LIBRARY_PATH
fi
export NODE_PATH="$LILA_PLAYWRIGHT_DIR/node_modules${NODE_PATH:+:$NODE_PATH}"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

make_fixture() { # make_fixture <dir>
  local d="$1"
  rm -rf "$d"; mkdir -p "$d" || return 1
  cp "$ROOT/demo/forge_pak/tex8.ppm" "$d/tex8.ppm" || return 1
  python3 - "$d/ping.wav" <<'PY'
import math, struct, sys, wave
n = int(0.35 * 44100)
w = wave.open(sys.argv[1], "wb")
w.setnchannels(1); w.setsampwidth(2); w.setframerate(44100)
w.writeframes(b"".join(
    struct.pack("<h", int(9000 * math.sin(2 * math.pi * (200 + 800 * i / n) * i / 44100)))
    for i in range(n)))
w.close()
PY
  cat > "$d/o2_packed.lila" <<'EOF'
game { title: "O2 PACKED"  width: 320  height: 240  wrap: false }
sound { #ping }
sprite #quad (4) { poly [ -4,-4, 4,-4, 4,4, -4,4 ] fill: 0x777777 }
global { t: u16 = 0 }
sfx #ping { wave: square  freq: 660  sweep: -400  decay: 10  vol: 8 }
fn init() {}
fn update() { t = t + 1; if (t == 5) { sfx(#ping); } }
fn draw() { draw(#quad, 160.0, 120.0, 0, 1.0, 0xFFFFFFFF); }
render #scene { prim glow marker (64); }
EOF
  cat > "$d/assets.lilaforge" <<'EOF'
sprite #quad = tex8.ppm
sfx #ping = ping.wav
EOF
}

check_pack_file() { # check_pack_file <game.lilapak> <required tags...>
  python3 - "$@" <<'PY'
import hashlib, struct, sys
p = sys.argv[1]
want = sys.argv[2:]
b = open(p, "rb").read()
if len(b) < 48 or b[:4] != b"LPAK":
    print("pack: bad magic/header"); sys.exit(1)
magic, ver, flags, n, toff = struct.unpack_from("<4sHHII", b, 0)
if ver != 1 or flags != 0 or n < 2:
    print("pack: bad version/flags/region count", ver, flags, n); sys.exit(1)
if toff != 48 or toff + n * 48 > len(b):
    print("pack: bad TOC bounds"); sys.exit(1)
toc = b[toff:toff + n * 48]
tags = []
for i in range(n):
    tag, idx, off, ln = struct.unpack_from("<4sIII", toc, i * 48)
    digest = toc[i * 48 + 16:i * 48 + 48]
    if off + ln > len(b):
        print("pack: region out of bounds", tag, off, ln); sys.exit(1)
    payload = b[off:off + ln]
    if i == 0 and tag != b"LMAN":
        print("pack: region 0 is not LMAN"); sys.exit(1)
    tags.append(tag.decode("latin1"))
for t in want:
    if t not in tags:
        print("pack: missing tag", t, "have", ",".join(tags)); sys.exit(1)
print("pack: regions=%d tags=%s bytes=%d" % (n, ",".join(tags), len(b)))
PY
}

check_soul_files() { # check_soul_files <bundle dir>
  local d="$1"
  python3 - "$d" <<'PY'
import sys, os
d = sys.argv[1]
need = ["game.renderer.zig", "game.renderer.wgsl"]
for f in need:
    p = os.path.join(d, f)
    if not os.path.isfile(p):
        print("soul: missing", f); sys.exit(1)
    s = open(p, encoding="utf-8", errors="replace").read()
    for needle in ["SOUL-OPT LEDGER", "[renderTileVecCore]", "ACCEPTED",
                   "[shadeHit]", "no collapse candidate"]:
        if needle not in s:
            print("soul: %s lacks %r" % (f, needle)); sys.exit(1)
print("soul: both renderer artifacts carry the SOUL-OPT LEDGER (ACCEPTED + incumbent lines)")
PY
}

run_browser() { # run_browser <packed> <unpacked> <log> <expect-pack>
  node "$ROOT/scripts/o2_browser.mjs" \
    --packed "$1" --unpacked "$2" --frames 60 \
    --expect-tags ATL1,ADPC --expect-pack "$4" > "$3" 2>&1
}

build_bundles() { # build_bundles <base dir>
  local b="$1"
  make_fixture "$b/fixture" || { bad "fixture creation failed"; return 1; }
  ( cd "$ROOT" && "$LILAC" export "$b/fixture/o2_packed.lila" --target web \
      -o "$b/packed" --title "O2 Packed" --soul-opt ) > "$b/export_packed.log" 2>&1
  local prc=$?
  ( cd "$ROOT" && "$LILAC" export "$b/fixture/o2_packed.lila" --target web \
      -o "$b/unpacked" --title "O2 Packed" ) > "$b/export_unpacked.log" 2>&1
  local urc=$?
  if [ $prc -ne 0 ]; then bad "packed export failed rc=$prc: $(tail -2 "$b/export_packed.log" | tr '\n' ' ')"; fi
  if [ $urc -ne 0 ]; then bad "unpacked export failed rc=$urc: $(tail -2 "$b/export_unpacked.log" | tr '\n' ' ')"; fi
  [ $prc -eq 0 ] && [ $urc -eq 0 ]
}

if [ "$SABOTAGE" -eq 1 ]; then
  echo "== O2 SABOTAGE: pack byte corruption + stripped soul ledger must both be caught =="
  B="$OUT/sabotage"
  rm -rf "$B"; mkdir -p "$B"
  build_bundles "$B" || { echo "O2 SABOTAGE setup failed"; exit 2; }

  # 1. Corrupt one packed asset byte and prove it differs.
  mkdir -p "$B/badpack"
  cp -a "$B/packed/." "$B/badpack/"
  cp -a "$B/packed/game.lilapak" "$B/game.lilapak.orig"
  python3 - "$B/badpack/game.lilapak" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
off = 1856 + 4096  # inside the ATL1 atlas payload
b[off] ^= 0x01
open(p, "wb").write(b)
print("corrupted_offset=%d" % off)
PY
  if cmp -s "$B/packed/game.lilapak" "$B/badpack/game.lilapak"; then
    echo "O2 SABOTAGE NOT LANDED: game.lilapak unchanged"; exit 3
  fi
  echo "O2 SABOTAGE landed: flipped one byte inside ATL1 payload of game.lilapak ($(sha256sum "$B/badpack/game.lilapak" | cut -c1-16) != $(sha256sum "$B/packed/game.lilapak" | cut -c1-16))"
  if run_browser "$B/badpack" "$B/unpacked" "$B/badpack_browser.log" 1; then
    echo "O2 SABOTAGE NOT CAUGHT: browser harness accepted a corrupted pack"; exit 3
  fi
  if grep -Eiq 'pak refused|digest mismatch|pak region|O2_BROWSER FAIL' "$B/badpack_browser.log"; then
    echo "O2 SABOTAGE PROVEN (pack): $(grep -Eim1 'pak refused|digest mismatch|errors=' "$B/badpack_browser.log")"
  else
    echo "O2 SABOTAGE NOT CAUGHT: browser failed without a pack-refusal marker"; cat "$B/badpack_browser.log"; exit 3
  fi

  # 2. Strip the soul ledger marker; the same artifact check must fail.
  mkdir -p "$B/nosoul"
  cp -a "$B/packed/." "$B/nosoul/"
  python3 - "$B/nosoul/game.renderer.wgsl" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
assert "SOUL-OPT LEDGER" in s
s = s.replace("SOUL-OPT LEDGER", "REMOVED LEDGER")
open(p, "w", encoding="utf-8").write(s)
PY
  if grep -q 'SOUL-OPT LEDGER' "$B/nosoul/game.renderer.wgsl"; then
    echo "O2 SABOTAGE NOT LANDED: ledger marker still present"; exit 3
  fi
  echo "O2 SABOTAGE landed: stripped SOUL-OPT LEDGER from game.renderer.wgsl"
  if check_soul_files "$B/nosoul" > "$B/nosoul_check.log" 2>&1; then
    echo "O2 SABOTAGE NOT CAUGHT: soul artifact check accepted a ledger-less export"; exit 3
  fi
  echo "O2 SABOTAGE PROVEN (soul): $(head -1 "$B/nosoul_check.log")"
  echo "O2 SABOTAGE PROVEN: corrupted pack refused by lila_pak_load; missing soul ledger rejected; gate exits non-zero (rc=107)"
  exit 107
fi

rm -rf "$OUT"; mkdir -p "$OUT" || exit 2
B="$OUT/normal"
mkdir -p "$B"

echo "== [1] packed + unpacked web export"
if build_bundles "$B"; then
  ok "packed and unpacked exports both rc=0"
else
  echo "O2_EXPORT_GATE_FAIL ($FAIL failed)"; exit 1
fi

for f in index.html game.wasm loader.js manifest.json README.txt game.lilapak game.renderer.zig game.renderer.wgsl; do
  if [ -s "$B/packed/$f" ]; then ok "packed bundle has $f ($(stat -c%s "$B/packed/$f") B)"; else bad "packed bundle missing/empty $f"; fi
done
for f in index.html game.wasm loader.js manifest.json README.txt; do
  if [ -s "$B/unpacked/$f" ]; then ok "unpacked bundle has $f ($(stat -c%s "$B/unpacked/$f") B)"; else bad "unpacked bundle missing/empty $f"; fi
done
for f in game.lilapak game.renderer.zig game.renderer.wgsl; do
  if [ -e "$B/unpacked/$f" ]; then bad "default export unexpectedly contains $f"; else ok "default export omits $f"; fi
done
if python3 - "$B/unpacked/manifest.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
want = ["target", "cart_name", "cart_sha256", "engine_version", "git_commit", "build_id", "source_date_epoch"]
if list(d.keys()) != want:
    print("keys", list(d.keys())); sys.exit(1)
PY
then ok "default export manifest key order unchanged"; else bad "default export manifest keys changed"; fi

echo "== [2] sealed pack + soul artifacts"
if PACKLINE=$(check_pack_file "$B/packed/game.lilapak" LMAN ATL1 ADPC); then
  ok "$PACKLINE"
else
  bad "pack file structure/tags invalid"
fi
if SOULLINE=$(check_soul_files "$B/packed"); then
  ok "$SOULLINE"
else
  bad "soul ledger artifacts invalid"
fi

echo "== [3] real Chromium: packed vs unpacked (assets + audio + 60 frame hashes)"
if run_browser "$B/packed" "$B/unpacked" "$B/browser.log" 1; then
  cat "$B/browser.log" | sed 's/^/  /'
  if grep -q 'mismatches=0' "$B/browser.log" && grep -q 'O2_BROWSER OK' "$B/browser.log"; then
    ok "Chromium 60-frame parity: 0 mismatches ($(grep -m1 'packed_hash=' "$B/browser.log"))"
  else
    bad "browser harness passed without mismatches=0/O2_BROWSER OK"
  fi
  if grep -q 'pack_loaded=true' "$B/browser.log" && grep -q 'tags=.*ATL1' "$B/browser.log" && grep -q 'tags=.*ADPC' "$B/browser.log"; then
    ok "Chromium verified sealed pack with asset (ATL1) + audio (ADPC) regions via lila_pak_*"
  else
    bad "packed bundle did not load expected asset/audio regions in Chromium"
  fi
  if grep -Eq 'audio_abs=[1-9][0-9]* ' "$B/browser.log" && grep -q 'O2_BROWSER.*audio_digest=0x' "$B/browser.log"; then
    ok "Chromium pulled non-zero audio PCM (same digest packed/unpacked)"
  else
    bad "no non-zero audio in Chromium"
  fi
else
  cat "$B/browser.log" | sed 's/^/  /'
  bad "Chromium packed-vs-unpacked harness failed"
fi

echo "== [4] reproducible packed export"
( cd "$ROOT" && "$LILAC" export "$B/fixture/o2_packed.lila" --target web \
    -o "$B/packed2" --title "O2 Packed" --soul-opt ) > "$B/export_packed2.log" 2>&1
if [ $? -eq 0 ] && diff -r "$B/packed" "$B/packed2" > "$B/packed_diff.log" 2>&1; then
  ok "two clean --soul-opt packed exports byte-identical"
else
  bad "two packed exports differ (see $B/packed_diff.log)"
fi

echo "== [5] named errors"
mkdir -p "$B/nomap"
cp "$B/fixture/o2_packed.lila" "$B/nomap/o2_packed.lila"
eout=$( cd "$ROOT" && "$LILAC" export "$B/nomap/o2_packed.lila" --target web -o "$B/nomap/out" --soul-opt 2>&1 ); erc=$?
if [ $erc -ne 0 ] && printf '%s' "$eout" | grep -q 'E_EXPORT_ASSETS' && printf '%s' "$eout" | grep -q 'assets.lilaforge'; then
  ok "--soul-opt without mapping -> E_EXPORT_ASSETS (mapping named)"
else
  bad "missing mapping error wrong: rc=$erc out=$eout"
fi
eout=$( cd "$ROOT" && "$LILAC" export "$B/fixture/o2_packed.lila" --target web -o "$B/noopt/out" --assets "$B/fixture/assets.lilaforge" 2>&1 ); erc=$?
if [ $erc -ne 0 ] && printf '%s' "$eout" | grep -q 'E_EXPORT_OPTION'; then
  ok "--assets without --soul-opt -> E_EXPORT_OPTION"
else
  bad "--assets default error wrong: rc=$erc out=$eout"
fi

echo "O2 SIZE packed=$(du -sb "$B/packed" | cut -f1) B (lilapak $(stat -c%s "$B/packed/game.lilapak") B, renderer.zig $(stat -c%s "$B/packed/game.renderer.zig") B, renderer.wgsl $(stat -c%s "$B/packed/game.renderer.wgsl") B) unpacked=$(du -sb "$B/unpacked" | cut -f1) B"
echo
if [ "$FAIL" -eq 0 ]; then
  echo "O2_EXPORT_GATE_OK PASS=$PASS FAIL=0"
  exit 0
fi
echo "O2_EXPORT_GATE_FAIL PASS=$PASS FAIL=$FAIL"
exit 1

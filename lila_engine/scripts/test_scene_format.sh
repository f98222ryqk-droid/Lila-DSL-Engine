#!/usr/bin/env bash
# scripts/test_scene_format.sh — Slice 1: .lilascene format gate.
#
# Proves:
#   - canonical round-trip (load -> save -> load -> save byte-identical, tree same)
#   - baked load: a game naming demo/sample.lilascene compiles to the same
#     .libyte, state-hash chain and PPM pixels as the hand-built twin
#   - every named E_SCENE_* error fires on a broken copy of the sample with
#     file and line
#   - anti-vacuous: --corrupt-scene lands first and our comparisons fail
#   - tiny no-scene demo output and the runtime wasm match main head 990e444
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -x "$RUNNER" ] || { echo "FAIL: no runner at $RUNNER"; exit 2; }

# ---- 1. files and schema doc ------------------------------------------------
echo "-- [1] files and schema doc"
if [ -s demo/sample.lilascene ] && [ -s docs/SCENE_FORMAT.md ] && [ -s demo/scene_game.lila ] && [ -s demo/scene_hand.lila ]; then
    ok "demo/sample.lilascene + demo/scene_game.lila + demo/scene_hand.lila + docs/SCENE_FORMAT.md exist"
else
    bad "scene files/docs missing"
fi
if grep -q '^version = 1$' demo/sample.lilascene && grep -qi 'TOML' docs/SCENE_FORMAT.md && grep -q 'E_SCENE_UNKNOWN_TYPE' docs/SCENE_FORMAT.md; then
    ok "schema is versioned (version = 1) and docs state TOML and the named errors"
else
    bad "schema/doc version or TOML rationale missing"
fi

# ---- 2. round-trip ----------------------------------------------------------
echo "-- [2] round-trip: load -> save -> load -> save byte-identical, tree same"
if "$LILAC" scene check demo/sample.lilascene >"$TMP/check.log" 2>&1; then
    ok "scene check accepts demo/sample.lilascene ($(cat "$TMP/check.log"))"
else
    bad "scene check rejected demo/sample.lilascene: $(cat "$TMP/check.log")"
fi
if "$LILAC" scene save demo/sample.lilascene -o "$TMP/a.lilascene" >"$TMP/save.log" 2>&1 \
    && "$LILAC" scene save "$TMP/a.lilascene" -o "$TMP/b.lilascene" >>"$TMP/save.log" 2>&1; then
    if cmp -s "$TMP/a.lilascene" "$TMP/b.lilascene"; then
        ok "saved text is byte-identical after reload (a == b)"
    else
        bad "saved text differs after reload"
        diff -u "$TMP/a.lilascene" "$TMP/b.lilascene" | head -8 | sed 's/^/    /'
    fi
    if cmp -s demo/sample.lilascene "$TMP/a.lilascene"; then
        ok "demo/sample.lilascene is canonical (save matches the fixture byte for byte)"
    else
        bad "demo/sample.lilascene is not canonical"
        diff -u demo/sample.lilascene "$TMP/a.lilascene" | head -8 | sed 's/^/    /'
    fi
else
    bad "scene save failed: $(cat "$TMP/save.log")"
fi
"$LILAC" scene dump demo/sample.lilascene >"$TMP/d0.txt" 2>&1
"$LILAC" scene dump "$TMP/b.lilascene" >"$TMP/d1.txt" 2>&1
if cmp -s "$TMP/d0.txt" "$TMP/d1.txt" && [ -s "$TMP/d0.txt" ]; then
    ok "reloaded tree dump matches the original ($(wc -l < "$TMP/d0.txt") lines)"
else
    bad "reloaded tree differs from the original"
fi

# ---- 3. baked load vs hand-built twin --------------------------------------
echo "-- [3] baked load: scene-built cart == hand-built twin (hash + pixels)"
"$LILAC" build demo/scene_game.lila -o "$TMP/game.libyte" >"$TMP/game_build.log" 2>&1
grc=$?
"$LILAC" build demo/scene_hand.lila -o "$TMP/hand.libyte" >"$TMP/hand_build.log" 2>&1
hrc=$?
if [ $grc -eq 0 ] && [ $hrc -eq 0 ]; then
    ok "built demo/scene_game.lila (via scene_file) and demo/scene_hand.lila"
else
    bad "build failed (game rc=$grc hand rc=$hrc)"
    head -6 "$TMP/game_build.log" "$TMP/hand_build.log" | sed 's/^/    /'
fi
if cmp -s "$TMP/game.libyte" "$TMP/hand.libyte"; then
    ok "scene-built and hand-built .libyte are byte-identical ($(stat -c '%s' "$TMP/game.libyte") B)"
else
    bad "scene-built and hand-built .libyte differ"
fi
"$LILAC" build demo/sample.lilascene -o "$TMP/stand.libyte" >"$TMP/stand_build.log" 2>&1
"$LILAC" build --scene demo/sample.lilascene -o "$TMP/opt.libyte" >>"$TMP/stand_build.log" 2>&1
if cmp -s "$TMP/stand.libyte" "$TMP/game.libyte" && cmp -s "$TMP/opt.libyte" "$TMP/game.libyte"; then
    ok "lilac build sample.lilascene and lilac build --scene sample.lilascene bake the same cart"
else
    bad "standalone or --scene build differs from the game build"
    tail -6 "$TMP/stand_build.log" | sed 's/^/    /'
fi
for k in game hand; do
    ( cd "$TMP" && "$RUNNER" "$TMP/$k.libyte" --frames 8 --no-audio \
        --ppm "$TMP/$k.ppm" --record "$TMP/$k.lir" ) >"$TMP/$k.run.log" 2>&1
    kr=$?
    if [ $kr -eq 0 ]; then
        ok "runner: $k.libyte ran 8 frames (exit 0)"
    else
        bad "runner failed on $k.libyte (exit $kr): $(tail -3 "$TMP/$k.run.log")"
    fi
done
if cmp -s "$TMP/game.lir" "$TMP/hand.lir" && [ -s "$TMP/game.lir" ]; then
    HASH="$(python3 - "$TMP/game.lir" <<'PY'
import struct, sys
b = open(sys.argv[1], "rb").read()
assert b[:4] == b"LIR2", b[:4]
ver, n = struct.unpack_from("<II", b, 4)
assert n == 8, n
print("%016x" % struct.unpack_from("<Q", b, 12 + (n - 1) * 12 + 4)[0])
PY
)"
    ok "state-hash chain identical (8 frames), final state hash 0x$HASH"
else
    bad "state-hash chain differs between scene-built and hand-built carts"
fi
if cmp -s "$TMP/game.ppm" "$TMP/hand.ppm" && [ -s "$TMP/game.ppm" ]; then
    PX="$(python3 - "$TMP/game.ppm" <<'PY'
import sys
d = open(sys.argv[1], "rb").read()
body = d[d.find(b"255\n") + 4:]
print("bytes=%d distinct=%d nonzero=%d" % (len(d), len(set(body)), sum(1 for b in body if b)))
PY
)"
    ok "render output PPM byte-identical ($PX)"
else
    bad "render output PPM differs between scene-built and hand-built carts"
fi
if grep -q '^scene: parent type=0 slot=0 world=(8192,8192)' "$TMP/game.run.log" \
    && grep -q '^scene: parent type=0 slot=1 world=(11264,8192)' "$TMP/game.run.log"; then
    ok "parent transforms baked: Root world (8192,8192), Child world (11264,8192), Torch child linked"
else
    bad "parented scene transform lines missing or wrong"
fi
if grep -R -q 'lilascene' runtime/src 2>/dev/null; then
    bad "runtime source mentions lilascene (runtime must never parse scene text)"
else
    ok "runtime/src has no lilascene parser (baked load only)"
fi

# ---- 4. every named error code fires on a broken copy -----------------------
echo "-- [4] named E_SCENE_* errors on broken copies of demo/sample.lilascene"
if python3 - "$LILAC" "$ROOT/demo/sample.lilascene" "$TMP/errs" <<'PY'
import pathlib, subprocess, sys
lilac, sample_path, outdir = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3])
sample = pathlib.Path(sample_path).read_text()
outdir.mkdir(parents=True, exist_ok=True)

def rep(old, new, s=None, count=1):
    s = sample if s is None else s
    assert old in s, old
    return s.replace(old, new, count)

cases = {
    "E_SCENE_SYNTAX": rep("version = 1", "version 1"),
    "E_SCENE_MISSING_VERSION": rep("version = 1\n", ""),
    "E_SCENE_BAD_VERSION": rep("version = 1", "version = 2"),
    "E_SCENE_UNKNOWN_TYPE": rep('type = "2D"', 'type = "Sprite"'),
    "E_SCENE_DUP_NODE": rep('name = "Child"', 'name = "Root"'),
    "E_SCENE_UNKNOWN_PARENT": rep('parent = "Root"', 'parent = "Nope"'),
    "E_SCENE_CYCLE": rep('name = "Root"\n', 'name = "Root"\nparent = "Torch"\n', count=1),
    "E_SCENE_PARENT_ORDER": rep('parent = "Child"\n', '', s=rep('parent = "Root"', 'parent = "Torch"')),
    "E_SCENE_BAD_NUMBER": rep("position = [32.0, 32.0, 0.0]", "position = [32.0, nope, 0.0]"),
    "E_SCENE_MISSING_FIELD": rep('type = "2D"\n', "", count=1),
    "E_SCENE_BAD_FIELD": rep('name = "Root"\n', 'name = "Root"\nbogus = "x"\n', count=1),
    "E_SCENE_BAD_COLOR": rep('color = "#66CCFF"', 'color = "#GGGGGG"'),
    "E_SCENE_BAD_VISUAL": rep('shape = "box"\n', 'shape = "box"\nmesh = "m"\n', count=1),
    "E_SCENE_BAD_GAMEPLAY": rep('collider = "box"', 'collider = "triangle"'),
}
fails = 0
for code, text in cases.items():
    p = outdir / f"{code}.lilascene"
    p.write_text(text)
    r = subprocess.run([lilac, "scene", "check", str(p)], capture_output=True, text=True)
    err = r.stderr.strip()
    first = err.splitlines()[0] if err else ""
    # require non-zero exit, named code, the file path and a positive line number
    good = r.returncode != 0 and f"error[{code}]:" in first and f"{p}:" in first
    if good:
        after = first.split(f"{p}:", 1)[1]
        lineno = after.split(":", 1)[0]
        good = lineno.isdigit() and int(lineno) > 0
    if not good:
        fails += 1
        print(f"  broken copy {code} did not fire correctly: rc={r.returncode} {first}")
    else:
        print(f"  {code}: {first.split(': error[', 1)[1]}")
print(f"NAMED_ERRORS {len(cases) - fails}/{len(cases)}")
sys.exit(1 if fails else 0)
PY
then
    ok "all 14 named error codes fired with file:line on broken copies of the sample"
else
    bad "one or more named error codes did not fire"
fi

# ---- 5. anti-vacuous sabotage ----------------------------------------------
echo "-- [5] anti-vacuous: --corrupt-scene must land first and break the checks"
"$LILAC" scene save demo/sample.lilascene -o "$TMP/corrupt.lilascene" --corrupt-scene >"$TMP/corrupt_save.log" 2>&1
"$LILAC" scene dump "$TMP/corrupt.lilascene" >"$TMP/dcorrupt.txt" 2>&1
if grep -q '^CORRUPT scene: first node .Root. position x += 1.0 (sabotage landed)' "$TMP/corrupt_save.log"; then
    ok "sabotage landed first: $(grep -m1 '^CORRUPT scene:' "$TMP/corrupt_save.log")"
    if cmp -s demo/sample.lilascene "$TMP/corrupt.lilascene" || cmp -s "$TMP/d0.txt" "$TMP/dcorrupt.txt"; then
        bad "gate comparison did NOT fail on the corrupted tree"
    else
        ok "gate comparison fails on the corrupted tree (saved text and tree dump differ)"
    fi
else
    bad "scene save sabotage line did not land"
fi
"$LILAC" build demo/sample.lilascene -o "$TMP/corrupt.libyte" --corrupt-scene >"$TMP/corrupt_build.log" 2>&1
if grep -q '^CORRUPT scene: first node .Root. position x += 1.0 (sabotage landed)' "$TMP/corrupt_build.log"; then
    if cmp -s "$TMP/stand.libyte" "$TMP/corrupt.libyte"; then
        bad "baked twin comparison did NOT fail on the corrupted parsed tree"
    else
        ok "baked comparison fails on the corrupted parsed tree (.libyte differs)"
    fi
else
    bad "scene build sabotage line did not land"
fi

# ---- 6. no-scene path unchanged from head 990e444 ---------------------------
echo "-- [6] tiny demo without a scene + runtime wasm unchanged from 990e444"
cat >"$TMP/tiny.lila" <<'EOF'
game { title: "TINY"  width: 64  height: 64  wrap: false  capacity { entities: 16 } }
fn init() { }
fn update() { }
fn draw() { }
EOF
"$LILAC" build "$TMP/tiny.lila" -o "$TMP/tiny.libyte" >"$TMP/tiny.log" 2>&1
TINY_BYTES="$(stat -c '%s' "$TMP/tiny.libyte" 2>/dev/null || echo 0)"
TINY_SHA="$(sha256sum "$TMP/tiny.libyte" 2>/dev/null | cut -d' ' -f1)"
if [ "$TINY_BYTES" = "108" ] && [ "$TINY_SHA" = "d15544cbaa0bdb86101687ccb92de1354e96d6674c6b3a6fadb956731ddabbd5" ]; then
    ok "tiny demo without a scene: .libyte 108 B, sha256 ${TINY_SHA:0:16}... matches head 990e444"
else
    bad "tiny demo without a scene changed: ${TINY_BYTES} B sha ${TINY_SHA:-missing}"
fi
WB="$(stat -c '%s' web/lila.wasm 2>/dev/null || echo 0)"
RB="$(stat -c '%s' runtime/wasm.wasm 2>/dev/null || echo 0)"
WSHA="$(sha256sum web/lila.wasm 2>/dev/null | cut -d' ' -f1)"
if [ "$WB" = "983715" ] && [ "$RB" = "983715" ] && [ "$WSHA" = "cd8f103023376393a5c6d200415181d695d6799cfd2262cea61815f280a60d35" ]; then
    ok "runtime wasm unchanged from 990e444: web/lila.wasm + runtime/wasm.wasm 983,715 B, sha256 ${WSHA:0:16}..."
else
    bad "runtime wasm changed: web=$WB runtime=$RB sha=${WSHA:-missing}"
fi
if git -C "$ROOT/.." diff --quiet 990e444 -- lila_engine/web/lila.wasm lila_engine/runtime/wasm.wasm 2>/dev/null && ! grep -Rq 'lilascene\|scene_format' "$ROOT/runtime/src" 2>/dev/null; then
    ok "runtime wasm bytes match 990e444 and runtime/src has no scene-format code (Scene slice adds no runtime code; native runner may grow for later slices)"
else
    bad "runtime wasm bytes or runtime source changed vs 990e444 scene-off baseline"
fi

echo
echo "SCENE FORMAT GATE: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

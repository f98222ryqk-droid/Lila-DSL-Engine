#!/usr/bin/env bash
# ============================================================================
# v49_negtest.sh — the pack plane's gate + negative-test battery (P26.1)
# ============================================================================
# THE RUNG (.lilapak — the P26.1 named rung): the forge's sidecars sealed
# into ONE digest-locked container (LPAK1: the manifest as region 0 +
# every forgepack section as a region, byte-identical payloads), and the
# ENGINE as its runtime consumer — verify once at load, serve zero-copy
# views forever after. ZERO engine bytes on the hashed image (the plane
# is outside c.mem), ZERO wire changes. This script proves, in one run,
# on the committed tree:
#
#   GATE 0  the fixture regenerates byte-exact (gen_v49_fixture_pak.py
#           --check: beads.obj + game.lilapak + game.lilamanifest) and
#           the committed cart rebuilds from source byte-identical
#   GATE 1  the RUNTIME PACK PROBE (scripts/pakprobe.c, dlopen the
#           committed liblila_c.so): 71 checks — the region manifest,
#           the two-door byte-identity (every pak region == its FGP1
#           section), the served views (counts, tiling, ranges), the
#           dyadic dequant recipe on beads, the zero-copy bounds, the
#           27-code ledger, the tamper fires, the cart pairing, and the
#           cart-load reset
#   GATE 2  the BROWSER TIER'S DOOR (scripts/wasm_abi_test.mjs on the
#           committed web/lila.wasm): the address twins decode live —
#           the same committed pak into linear memory at a 16-aligned
#           page, region rows + views + the named fire through the
#           DataView (119 asserts)
#
# THE NEGATIVE BATTERY: the pack door's loud contract, each fire BY NAME
# through the ENGINE (a ctypes driver dlopens the committed .so — the
# corrupted files are constructed to PASS the shallow layers, digests
# recomputed, so the deep fires are the ones proven):
#   FGM1 contract (region 9 = beads, digests recomputed):
#     - an index out of range             (-15)
#     - meshlet tri ranges no longer tile (-17)
#     - meshlet vert ranges no longer tile (-18)
#     - a non-finite bbox                 (-14)
#     - an empty mesh (n_tris = 0)        (-13)
#     - the FGM1 magic lie                (-11)
#     - a trailing byte inside the region (-12, the exact-extent law)
#     - an inflated n_tris (extent lie)   (-12)
#     - a LOD id out of range             (-20)
#     - a non-finite LOD bound            (-22)
#   container:
#     - bad magic                         (-2)
#     - version 2                         (-3)
#     - a short file                      (-4)
#     - region count over the cap (257)   (-5)
#     - a tampered TOC byte               (-6)
#     - a tampered payload byte           (-8)
#     - a COHERENT bounds lie (offsets past EOF, TOC digest recomputed) (-7)
#     - a COHERENT overlap (two regions, one offset, TOC recomputed)    (-9)
#     - a COHERENT misalignment (offset 250, TOC recomputed)            (-10)
#     - a misaligned BUFFER (ptr+1)       (-27)
#     - the not-loaded query              (-1)
#
# Green re-runs: GATE 1 + GATE 2 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/target/debug/lilac"
[ -x "$LILAC" ] || { echo "v49_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_pak"
PY=python3
TMP=$(mktemp -d /tmp/lila_v49_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v49_negtest: FAILED: $*"; exit 1; }

fire() { # fire <name> <needle> <file> — a lie's named error
  local name="$1" needle="$2" errf="$3"
  if rg -qF -- "$needle" "$errf" 2>/dev/null; then
    echo "  FIRED  $name"
    FIRED=$((FIRED + 1))
  else
    echo "  MISS   $name — needle '$needle' not in output:"
    sed 's/^/         /' "$errf" | head -4
    fail "negative case did not fire by name"
  fi
}

pass() { echo "  PASS   $*"; GREEN=$((GREEN + 1)); }

echo "== GATE 0: the fixture regenerates byte-exact =="
"$PY" "$ROOT/scripts/gen_v49_fixture_pak.py" --check > "$TMP/regen.log" 2>&1 \
  || { cat "$TMP/regen.log"; fail "v49 fixture regen mismatch"; }
pass "beads.obj + game.lilapak + game.lilamanifest regen byte-exact"
( cd "$FIX" && "$LILAC" build pak_demo.lila ) > "$TMP/cart.log" 2>&1 \
  || { cat "$TMP/cart.log"; fail "pak_demo cart build"; }
sha256sum "$FIX/pak_demo.libyte" | cut -d' ' -f1 > "$TMP/cart.sha"
if [ ! -f "$FIX/pak_demo.libyte" ] || [ "$(cat "$TMP/cart.sha")" != "daf45ea26cb5379de3e0a7b3806c374fba6cc913a028378624e2a769b09082a8" ]; then
  fail "the committed cart drifted (expected the manifest's pinned sha256)"
fi
pass "the committed cart rebuilds byte-identical (the manifest's pinned sha256)"

echo "== GATE 1: the runtime pack probe (the C tier's door) =="
cc -O2 -Wall -Wextra -o "$TMP/pakprobe" "$ROOT/scripts/pakprobe.c" -lm -ldl \
  || fail "probe compile"
( cd "$ROOT" && "$TMP/pakprobe" . demo/forge_pak/pak_demo.libyte demo/forge_pak/game.lilapak ) \
  > "$TMP/probe.log" 2>&1 || { cat "$TMP/probe.log"; fail "the pack probe"; }
pass "pakprobe ALL GREEN ($(grep -c 'ok:' "$TMP/probe.log") checks)"

echo "== GATE 2: the browser tier's door (the wasm address twins) =="
( cd "$ROOT" && node scripts/wasm_abi_test.mjs ) > "$TMP/wasm.log" 2>&1 \
  || { cat "$TMP/wasm.log"; fail "wasm_abi_test (the pack twins section)"; }
# v52: 119 -> 143 — the quilt twins; v59: 143 -> 166 — the crate twins;
# v62: 166 -> 209 — the multirig twins; v63: 209 -> 241 — the typed rig
# views (the count pin moves WITH the battery, the v52 law)
# consumption door: the region table, the ladder bits, the atlas texels,
# the UV anchors, the quilt's own tamper/clear/reload contract)
rg -qF -- "wasm ABI 6 pool + pack addressing: 241 passed / 0 failed" "$TMP/wasm.log" \
  || fail "wasm_abi_test count drifted (want 241/0)"
pass "the committed web/lila.wasm loads and serves the pack (241 asserts)"

# ----------------------------------------------------------------------------
# THE NEGATIVE BATTERY — every corruption built in python, loaded through
# the ENGINE (ctypes on the committed .so), each firing BY NAME.
# ----------------------------------------------------------------------------

echo "== FGM1 + CONTAINER FIRES (through the engine, by name) =="
DRIVER_LOG="$TMP/driver.log"
"$PY" - "$ROOT" > "$DRIVER_LOG" 2>&1 << 'PYEOF'
import ctypes, hashlib, struct, sys

root = sys.argv[1]
pak = bytearray(open(f"{root}/demo/forge_pak/game.lilapak", "rb").read())

lib = ctypes.CDLL(f"{root}/runtime/liblila_c.so")
lib.lila_pak_load.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
lib.lila_pak_load.restype = ctypes.c_int
lib.lila_pak_error_name.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
lib.lila_pak_error_name.restype = ctypes.c_int
lib.lila_pak_region_count.restype = ctypes.c_int

def name_of(rc):
    buf = ctypes.create_string_buffer(128)
    lib.lila_pak_error_name(rc, buf, 128)
    return buf.value.decode()

def load(b):
    buf = ctypes.create_string_buffer(bytes(b), len(b))
    return lib.lila_pak_load(ctypes.c_void_p(ctypes.addressof(buf)), len(b))

def region_row(d, i):
    e = 48 + i * 48
    tag = bytes(d[e:e+4]).decode()
    idx, off, ln = struct.unpack_from("<III", d, e + 4)
    return tag, idx, off, ln, e

def reseal(d, i):
    _, _, off, ln, e = region_row(d, i)
    d[e+16:e+48] = hashlib.sha256(bytes(d[off:off+ln])).digest()
    n = struct.unpack_from("<I", d, 8)[0]
    d[16:48] = hashlib.sha256(bytes(d[48:48 + 48*n])).digest()

def emit(tag, d):
    rc = load(d)
    print(f"FIRE {tag} rc={rc} {name_of(rc)}")

print(f"FIRE notloaded rc={lib.lila_pak_region_count()} {name_of(lib.lila_pak_region_count())}")
d = bytearray(pak); d[0:4] = b"XPAK"; emit("badmagic", d)
d = bytearray(pak); struct.pack_into("<H", d, 4, 2); emit("version", d)
d = bytearray(pak); emit("short", d[:30])
d = bytearray(pak); struct.pack_into("<I", d, 8, 257); emit("regioncap", d)
d = bytearray(pak); d[48 + 48 + 8] ^= 1; emit("tocdigest", d)
d = bytearray(pak); d[528] ^= 0xFF; emit("regiondigest", d)
d = bytearray(pak)
e = 48 + 1 * 48
struct.pack_into("<I", d, e + 8, 60000)
reseal(d, 1); emit("bounds", d)
d = bytearray(pak)
struct.pack_into("<I", d, 48 + 2 * 48 + 8, 2048)
reseal(d, 2); emit("overlap", d)
d = bytearray(pak)
struct.pack_into("<I", d, e + 8, 250)
reseal(d, 1); emit("misalign", d)
buf = ctypes.create_string_buffer(bytes(pak), len(pak))
rc = lib.lila_pak_load(ctypes.c_void_p(ctypes.addressof(buf) + 1), len(pak))
print(f"FIRE bufferalign rc={rc} {name_of(rc)}")

R = 9
_, _, roff, rlen, _ = region_row(pak, R)
nv = struct.unpack_from("<I", pak, roff + 4)[0]
nt = struct.unpack_from("<I", pak, roff + 8)[0]
idx_off = roff + 36 + nv * 12
ml_off = idx_off + nt * 12
nml = struct.unpack_from("<I", pak, ml_off)[0]
lod_off = ml_off + 4 + nml * 32

def fgm1_case(tag, mutate):
    d = bytearray(pak)
    mutate(d)
    reseal(d, R)
    emit(tag, d)

fgm1_case("fgm1magic", lambda d: d.__setitem__(slice(roff, roff+4), b"XGM1"))
fgm1_case("fgm1empty", lambda d: struct.pack_into("<I", d, roff + 8, 0))
def nan_bbox(d):
    struct.pack_into("<I", d, roff + 12, 0x7FC00000)
fgm1_case("fgm1bbox", nan_bbox)
def bad_index(d):
    struct.pack_into("<I", d, idx_off, nv)
fgm1_case("fgm1index", bad_index)
def tri_tile(d):
    # row 1's tri_count - 1: still in bounds, but the ranges no longer
    # SUM to n_tris (the writer partitions — a gap is a tamper signature)
    at = ml_off + 4 + 32 + 4
    cnt = struct.unpack_from("<I", d, at)[0]
    struct.pack_into("<I", d, at, cnt - 1)
fgm1_case("fgm1tritile", tri_tile)
def vert_tile(d):
    at = ml_off + 4 + 32 + 12
    cnt = struct.unpack_from("<I", d, at)[0]
    struct.pack_into("<I", d, at, cnt - 1)
fgm1_case("fgm1verttile", vert_tile)
def inflate_nt(d):
    struct.pack_into("<I", d, roff + 8, 9999)
fgm1_case("fgm1extent", inflate_nt)
def trailing(d):
    d.append(0)
    e2 = 48 + R * 48
    struct.pack_into("<I", d, e2 + 12, rlen + 1)
fgm1_case("fgm1trail", trailing)
def lod_id(d):
    struct.pack_into("<I", d, lod_off + 4 + 4, nml + 3)
fgm1_case("fgm1lodid", lod_id)
def lod_bound(d):
    # the LOD row: n_ids, ids[n_ids], max_error, center[3], radius —
    # max_error sits AFTER the id list; derive the offset from n_ids
    nids = struct.unpack_from("<I", d, lod_off + 4)[0]
    at = lod_off + 4 + 4 + 4 * nids
    struct.pack_into("<I", d, at, 0x7F800000)
fgm1_case("fgm1lodbound", lod_bound)
PYEOF

fire "not-loaded query" "pak: not loaded" "$DRIVER_LOG"
fire "bad magic" "pak: bad magic (not LPAK)" "$DRIVER_LOG"
fire "version 2" "pak: unsupported version/flags/layout" "$DRIVER_LOG"
fire "short file" "pak: truncated header or TOC" "$DRIVER_LOG"
fire "region cap 257" "pak: region count exceeds the manifest cap (256)" "$DRIVER_LOG"
fire "TOC tamper" "pak: TOC digest mismatch (tampered region manifest)" "$DRIVER_LOG"
fire "payload tamper" "pak: region digest mismatch (tampered payload)" "$DRIVER_LOG"
fire "coherent bounds lie" "pak: region out of bounds" "$DRIVER_LOG"
fire "coherent overlap" "pak: regions overlap" "$DRIVER_LOG"
fire "coherent misalignment" "pak: region offset not 16-byte aligned" "$DRIVER_LOG"
fire "misaligned buffer" "pak: buffer not 16-byte aligned" "$DRIVER_LOG"
fire "FGM1 magic lie" "pak: FGM1 bad magic" "$DRIVER_LOG"
fire "FGM1 empty" "pak: FGM1 empty (no verts or no tris)" "$DRIVER_LOG"
fire "FGM1 non-finite bbox" "pak: FGM1 non-finite bbox" "$DRIVER_LOG"
fire "FGM1 index out of range" "pak: FGM1 index out of range" "$DRIVER_LOG"
fire "FGM1 tri tiling lie" "pak: FGM1 meshlet tri ranges do not tile the index stream" "$DRIVER_LOG"
fire "FGM1 vert tiling lie" "pak: FGM1 meshlet vert ranges do not tile the vertex buffer" "$DRIVER_LOG"
fire "FGM1 extent lie" "pak: FGM1 truncated (length arithmetic lies)" "$DRIVER_LOG"
fire "FGM1 trailing byte" "pak: FGM1 truncated (length arithmetic lies)" "$DRIVER_LOG"
fire "FGM1 LOD id out of range" "pak: FGM1 LOD id out of range" "$DRIVER_LOG"
fire "FGM1 non-finite LOD bound" "pak: FGM1 non-finite LOD bound" "$DRIVER_LOG"

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  ( cd "$ROOT" && "$TMP/pakprobe" . demo/forge_pak/pak_demo.libyte demo/forge_pak/game.lilapak ) \
    > "$TMP/probe$round.log" 2>&1 || fail "probe round $round"
  pass "pakprobe round $round"
  ( cd "$ROOT" && node scripts/wasm_abi_test.mjs ) > "$TMP/wasm$round.log" 2>&1 \
    || fail "wasm_abi round $round"
  pass "wasm pack twins round $round"
done

echo ""
echo "v49_negtest: FIRE $FIRED, gates $GREEN — ALL GREEN"

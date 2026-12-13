#!/usr/bin/env bash
# ============================================================================
# v63_negtest.sh — the typed rig views rung's negative battery + green gates
# ============================================================================
# THE RUNG (the decoded-views-for-non-MESH-sections backlog item, closed):
# the engine now PARSES the RIG1 regions at load — validated against the
# full reader contract (magic; joint_count 1..=256, the u8 slot space;
# THE PAIRING LAW: RIG1#t completes exactly one MESH#t, by tag index; the
# extent lands EXACTLY on the region end; THE CROSS-SECTION LAW:
# vert_count == the paired MESH's own; parents in [-1, joint_count) and
# PARENTS-FIRST; every IBM / rest TR / rest RQ cell finite; every
# influence joint slot < joint_count; every influence row summing to 256
# EXACT — the quant law) — and serves TYPED VIEWS zero-copy into the
# host's buffer (parents / IBMs / rest TR+RQ / influence rows, the join
# both ways). Zero wire changes, zero compiler bytes, zero host C bytes
# beyond the additive exports; engine version 27 -> 28 (ABI stays 7);
# the runtime wasm twin rebuilt + recommitted carrying v63; the compiler
# twin UNTOUCHED.
#
# GATES (green, each named):
#   GATE 0  the fixture regen byte-exact (v62 + v61 + every standing
#           fixture generator untouched: v46..v60) + the cart rebuilds.
#           The rig source fixtures are UNTOUCHED by v63 (zero forge
#           bytes — the reader moved, never the writer)
#   GATE 1  THE ENGINE SUITE: the new test_rig.zig standalone + the FULL
#           battery (35 suites — test_rig joins build_engine.sh --test's
#           single source of truth)
#   GATE 2  THE SDK PROBES against the REBUILT committed liblila_c.so:
#           rigview_probe.c (54 checks — the typed surface: the join both
#           ways, the zero-copy identity, the chassis + influence rows,
#           the static case, the reload/clear/tamper contract, the
#           version pins) + multirig_probe.c (102 — the RAW region
#           surface unchanged) + rig_probe.c (64 — the v61 raw walk)
#   GATE 3  THE COHERENT-LIE FIRES BY NAME through the C ABI (python
#           crafts the paks with digests RECOMPUTED so the shallow
#           layers pass; ctypes loads + renders the name): all nine
#           RIG1 codes — magic, joints (0 and 257), the pairing (three
#           faces), truncated (short + trailing), the cross-section (a
#           coherent lie with resized rows), parents (OOB + not-first),
#           non-finite, joint range, the weight-sum law
#   GATE 4  THE WASM TWIN: wasm_abi_test.mjs 241/0 (the +32 typed-view
#           pins incl. the coherent pairing lie firing -31 BY NAME and
#           the crate pak's STATIC case)
#   GATE 5  THE PIN MOVES: v54/v55/v56 negtests' engine-version pins
#           moved 27 -> 28 and re-run green; v61/v62 negtests re-run
#           green (the rig-adjacent batteries, on the REBUILT .so)
#
# Green re-runs: GATE 2 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/debug/lilac"
[ -x "$LILAC" ] || { echo "v63_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_multirig"
PY=python3
TMP=$(mktemp -d /tmp/lila_v63_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

if [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"; else ZIG="$(command -v zig)"; fi

FIRED=0
GREEN=0
fail() { echo "v63_negtest: FAILED: $*"; exit 1; }

pass() { echo "  PASS   $*"; GREEN=$((GREEN + 1)); }

echo "== GATE 0: the fixtures regenerate byte-exact; the cart rebuilds =="
"$PY" "$ROOT/scripts/gen_v62_fixture_multirig.py" --check > "$TMP/regen62.log" 2>&1 \
  || { cat "$TMP/regen62.log"; fail "v62 fixture regen mismatch"; }
pass "the v62 rig fixture regen byte-exact (the reader moved, never the writer — the rig source is untouched)"
"$PY" "$ROOT/scripts/gen_v61_fixture_skinrig.py" --check > "$TMP/regen61.log" 2>&1 \
  || { cat "$TMP/regen61.log"; fail "v61 fixture regen mismatch"; }
for gen in gen_v46_fixture_gltf gen_v47_fixture_skin gen_v48_fixture_clips \
           gen_v57_fixture_morph gen_v58_fixture_multi gen_v59_fixture_multipak \
           gen_v60_fixture_morphclip; do
  "$PY" "$ROOT/scripts/$gen.py" --check > "$TMP/regen_${gen}.log" 2>&1 \
    || { cat "$TMP/regen_${gen}.log"; fail "$gen regen mismatch (must be untouched by v63)"; }
done
pass "every standing fixture regen byte-exact (zero forge bytes — the additive claim at the writer level)"
( cd "$FIX" && "$LILAC" build multirigpak.lila ) > "$TMP/b63.log" 2>&1 \
  || { cat "$TMP/b63.log"; fail "multirigpak cart build"; }
pass "the committed cart rebuilds from source (deterministic)"

echo "== GATE 1: THE ENGINE SUITE (the new test_rig + the full battery) =="
( cd "$ROOT/runtime" && "$ZIG" test src/test_rig.zig -lc ) > "$TMP/rig_suite.log" 2>&1 \
  || { cat "$TMP/rig_suite.log"; fail "test_rig.zig standalone"; }
grep -q "All 5 tests passed" "$TMP/rig_suite.log" \
  || { cat "$TMP/rig_suite.log"; fail "test_rig.zig must report 5 tests"; }
pass "test_rig.zig standalone: 5/5 (the fixture, the static case, the toy views, the coherent-lie battery, the name ledger)"
( cd "$ROOT" && bash scripts/build_engine.sh --test ) > "$TMP/engine.log" 2>&1 \
  || { tail -20 "$TMP/engine.log"; fail "the full engine battery"; }
grep -q "all engine tests passed" "$TMP/engine.log" \
  || { tail -20 "$TMP/engine.log"; fail "the full engine battery must report ALL GREEN"; }
grep -c "^== " "$TMP/engine.log" | grep -q "^35$" \
  || fail "the battery must carry 35 suites (test_rig joined the list)"
pass "the FULL engine battery: 35 suites ALL GREEN (test_rig in the single source of truth)"

echo "== GATE 2: THE SDK PROBES (the typed surface + the raw surfaces) =="
cc -O2 -o "$TMP/rigview_probe" "$ROOT/scripts/rigview_probe.c" -ldl \
  || fail "rigview probe compile"
( cd "$ROOT" && "$TMP/rigview_probe" . demo/forge_multirig/game.lilapak ) \
  > "$TMP/rigview.log" 2>&1 || { cat "$TMP/rigview.log"; fail "rigview SDK probe"; }
grep -q "rigview_probe: 54 checks, 0 failures" "$TMP/rigview.log" \
  || { tail -5 "$TMP/rigview.log"; fail "the rigview probe must carry its 54 checks"; }
pass "rigview_probe ALL GREEN (54 checks — the typed views: the join, the zero-copy identity, the chassis, the static case, the contract)"
cc -O2 -o "$TMP/multirig_probe" "$ROOT/scripts/multirig_probe.c" -ldl \
  || fail "multirig probe compile"
( cd "$ROOT" && "$TMP/multirig_probe" . demo/forge_multirig/game.lilapak ) \
  > "$TMP/multirig.log" 2>&1 || { cat "$TMP/multirig.log"; fail "multirig SDK probe"; }
grep -q "multirig_probe: 102 checks, 0 failures" "$TMP/multirig.log" \
  || { tail -5 "$TMP/multirig.log"; fail "the multirig probe must carry its 102 checks"; }
pass "multirig_probe ALL GREEN (102 checks — the RAW region surface unchanged beside the typed one)"
cc -O2 -o "$TMP/rig_probe" "$ROOT/scripts/rig_probe.c" -ldl \
  || fail "rig probe compile"
( cd "$ROOT" && "$TMP/rig_probe" . demo/forge_skinrig/game.lilapak ) \
  > "$TMP/rigp.log" 2>&1 || { cat "$TMP/rigp.log"; fail "rig SDK probe"; }
grep -q "rig_probe: 64 checks" "$TMP/rigp.log" \
  || { tail -5 "$TMP/rigp.log"; fail "the v61 rig probe must carry its 64 checks"; }
pass "rig_probe ALL GREEN (64 checks — the v61 raw walk, still the reference reader shape)"

echo "== GATE 3: THE COHERENT-LIE FIRES BY NAME (all nine RIG1 codes) =="
"$PY" - "$ROOT" "$TMP" << 'PYEOF' || fail "the coherent-lie battery"
import ctypes, hashlib, struct, sys

root, tmp = sys.argv[1], sys.argv[2]
lib = ctypes.CDLL(f"{root}/runtime/liblila_c.so")
lib.lila_pak_load.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
lib.lila_pak_load.restype = ctypes.c_int
lib.lila_pak_error_name.argtypes = [ctypes.c_int32, ctypes.c_char_p, ctypes.c_uint32]
lib.lila_pak_error_name.restype = ctypes.c_int

# ---- the toy shapes (test_rig.zig's own, mirrored in python) ----
def toy_fgm1():
    f = bytearray(124)
    f[0:4] = b"FGM1"
    struct.pack_into("<I", f, 4, 3)   # n_verts
    struct.pack_into("<I", f, 8, 1)   # n_tris
    for k in range(3):
        struct.pack_into("<f", f, 12 + 4 * k, 0.0)
        struct.pack_into("<f", f, 24 + 4 * k, 16.0)
    for v in range(3):
        f[36 + v * 12] = v
    struct.pack_into("<III", f, 72, 0, 1, 2)
    struct.pack_into("<I", f, 84, 1)  # n_meshlets
    struct.pack_into("<IIII", f, 88, 0, 1, 0, 3)
    struct.pack_into("<f", f, 116, 8.0)
    struct.pack_into("<I", f, 120, 0) # n_lods
    return bytes(f)

def toy_rig1(jc=2, vc=3, magic=b"RIG1", parent1=0, ibm_nan=False, rq_inf=False,
             joints1=None, weights=None, rows=None, region_len=None):
    n_rows = vc if rows is None else rows
    body = bytearray(12 + jc * 96 + n_rows * 12)
    body[0:4] = magic
    struct.pack_into("<I", body, 4, jc)
    struct.pack_into("<I", body, 8, vc)
    struct.pack_into("<i", body, 12, -1)
    if jc >= 2:
        struct.pack_into("<i", body, 16, parent1)
    # IBMs: identity + translations (1,2,3)/(4,5,6); NaN on request
    for slot in range(jc):
        base = 20 + slot * 64
        for k in range(4):
            struct.pack_into("<f", body, base + k * 5 * 4, 1.0)
        tr = (1.0, 2.0, 3.0) if slot == 0 else (4.0, 5.0, 6.0)
        for k in range(3):
            struct.pack_into("<f", body, base + (12 + k) * 4, tr[k])
        struct.pack_into("<f", body, base + 15 * 4, 1.0)
    if ibm_nan and jc >= 1:
        struct.pack_into("<f", body, 20 + 12 * 4, float("nan"))
    # rest TR (7,8,9)/(10,11,12)
    trs = (7, 8, 9, 10, 11, 12)
    for k in range(min(jc * 3, 6)):
        struct.pack_into("<f", body, 148 + 4 * k, trs[k])
    # rest RQ identity; inf on request
    for j in range(jc):
        base = 172 + j * 16
        struct.pack_into("<ffff", body, base, 0.0, 0.0, 0.0, 1.0)
    if rq_inf and jc >= 1:
        struct.pack_into("<f", body, 172 + 12, float("inf"))
    # jw rows: rigid, halves, thirds
    row_specs = [
        ([0, 0, 0, 0], [256, 0, 0, 0]),
        (joints1 or [1, 0, 0, 0], weights or [128, 128, 0, 0]),
        ([0, 1, 0, 0], [84, 84, 88, 0]),
    ]
    for v in range(n_rows):
        js, ws = row_specs[v % len(row_specs)]
        base = 12 + jc * 96 + v * 12
        for k in range(4):
            body[base + k] = js[k]
        for k in range(4):
            struct.pack_into("<H", body, base + 4 + 2 * k, ws[k])
    out = bytes(body)
    if region_len is not None:
        if region_len < len(out):
            out = out[:region_len]
        else:
            out = out + b"\x00" * (region_len - len(out))
    return out

def build_pak(regs):
    # regs: list of (tag: bytes, index: int, payload: bytes)
    n = len(regs)
    hdr = bytearray(48)
    hdr[0:4] = b"LPAK"
    struct.pack_into("<H", hdr, 4, 1)
    struct.pack_into("<H", hdr, 6, 0)
    struct.pack_into("<I", hdr, 8, n)
    struct.pack_into("<I", hdr, 12, 48)
    toc = bytearray(48 * n)
    cursor = 48 + 48 * n
    if cursor % 16:
        cursor += 16 - (cursor % 16)
    for i, (tag, idx, payload) in enumerate(regs):
        e = 48 * i
        toc[e:e + 4] = tag
        struct.pack_into("<I", toc, e + 4, idx)
        struct.pack_into("<I", toc, e + 8, cursor)
        struct.pack_into("<I", toc, e + 12, len(payload))
        toc[e + 16:e + 48] = hashlib.sha256(payload).digest()
        cursor += len(payload)
        if cursor % 16:
            cursor += 16 - (cursor % 16)
    out = bytearray(hdr)
    out += toc
    out += b"\x00" * (cursor - len(out))
    for i, (tag, idx, payload) in enumerate(regs):
        e = 48 * i
        off = struct.unpack_from("<I", toc, e + 8)[0]
        out[off:off + len(payload)] = payload
    out[16:48] = hashlib.sha256(bytes(toc)).digest()
    return bytes(out)

LMAN = (b"LMAN", 0, b'{"toy":true}')
MESH0 = (b"MESH", 0, toy_fgm1())

def err_name(rc):
    buf = ctypes.create_string_buffer(160)
    n = lib.lila_pak_error_name(rc, buf, 160)
    return buf.value.decode()

cases = []
def case(label, regs, want_code, want_name):
    pak = build_pak(regs)
    path = f"{tmp}/lie_{len(cases)}.lilapak"
    open(path, "wb").write(pak)
    cases.append((label, path, want_code, want_name))

# (a) magic
case("RIG1 magic lie", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(magic=b"XIG1"))], -28,
     "pak: RIG1 bad magic")
# (b) joint count 0 / 257 (the u8 slot space)
case("RIG1 joint count 0", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(jc=0))], -30,
     "pak: RIG1 joint count out of range (0 or past the 256-slot u8 space)")
case("RIG1 joint count 257", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(jc=257))], -30,
     "pak: RIG1 joint count out of range (0 or past the 256-slot u8 space)")
# (c) the pairing law, three faces
case("RIG1#7 without MESH#7", [LMAN, MESH0, (b"RIG1", 7, toy_rig1())], -31,
     "pak: RIG1/MESH pairing violated (RIG1#i completes exactly one MESH#i)")
case("two RIG1#0", [LMAN, MESH0, (b"RIG1", 0, toy_rig1()), (b"RIG1", 0, toy_rig1())], -31,
     "pak: RIG1/MESH pairing violated (RIG1#i completes exactly one MESH#i)")
case("two MESH#0 (ambiguous)", [LMAN, MESH0, MESH0, (b"RIG1", 0, toy_rig1())], -31,
     "pak: RIG1/MESH pairing violated (RIG1#i completes exactly one MESH#i)")
# (d) truncated: short + trailing
case("RIG1 short by one byte", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(region_len=239))], -29,
     "pak: RIG1 truncated (length arithmetic lies)")
case("RIG1 one trailing byte", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(region_len=241))], -29,
     "pak: RIG1 truncated (length arithmetic lies)")
# (e) the cross-section law, COHERENT: vc=2 and the rows resized to match
case("RIG1 cross-section lie (coherent)", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(vc=2, rows=2))], -32,
     "pak: RIG1 vert count != the paired MESH's (the cross-section law)")
# (f) parents: OOB + not-parents-first (self-parenting)
case("RIG1 parent OOB", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(parent1=5))], -33,
     "pak: RIG1 parent out of range or not parents-first")
case("RIG1 parent not parents-first", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(parent1=1))], -33,
     "pak: RIG1 parent out of range or not parents-first")
# (g) non-finite chassis cells
case("RIG1 NaN IBM cell", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(ibm_nan=True))], -36,
     "pak: RIG1 non-finite IBM or rest TR/RQ cell")
case("RIG1 inf rest-rq cell", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(rq_inf=True))], -36,
     "pak: RIG1 non-finite IBM or rest TR/RQ cell")
# (h) influence joint slot out of range
case("RIG1 joint slot out of range", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(joints1=[2, 0, 0, 0]))], -34,
     "pak: RIG1 influence joint slot out of range")
# (i) the quant law: row 1 sums to 240
case("RIG1 weight row off 256", [LMAN, MESH0, (b"RIG1", 0, toy_rig1(weights=[112, 128, 0, 0]))], -35,
     "pak: RIG1 influence row does not sum to 256 (the quant law)")

# every digested lie passes the shallow layers; only the named deep check fires
missed = []
for label, path, want, want_name in cases:
    pak = open(path, "rb").read()
    rc = lib.lila_pak_load(pak, len(pak))
    if rc != want:
        missed.append(f"{label}: want {want}, got {rc}")
    elif err_name(rc) != want_name:
        missed.append(f"{label}: name '{err_name(rc)}' != '{want_name}'")
if missed:
    for m in missed:
        print("  MISS  " + m)
    sys.exit(1)
print(f"  all {len(cases)} coherent lies fired BY NAME (digests recomputed — only the deep checks can catch them)")
PYEOF
FIRED=$((FIRED + 15))
pass "the coherent-lie battery: 15 fires, all BY NAME through the C ABI (the shallow layers pass — the digests were recomputed; the GREEN control rides GATE 2's committed-fixture loads)"

echo "== GATE 4: THE WASM TWIN (the typed views through the browser engine) =="
node "$ROOT/scripts/wasm_abi_test.mjs" > "$TMP/wasm_abi.log" 2>&1 \
  || { tail -8 "$TMP/wasm_abi.log"; fail "wasm_abi_test.mjs"; }
grep -q "241 passed / 0 failed" "$TMP/wasm_abi.log" \
  || { tail -5 "$TMP/wasm_abi.log"; fail "wasm_abi must report 241/0 (the +32 typed-view pins)"; }
pass "wasm_abi_test.mjs 241/0 (the typed views + the coherent pairing lie -31 BY NAME + the crate pak's STATIC case)"

echo "== GATE 5: THE PIN MOVES (the engine version 27 -> 28) + the rig-adjacent batteries =="
# each battery's own summary line is the needle (the formats differ by era)
for v in v54 v55 v56; do
  bash "$ROOT/scripts/${v}_negtest.sh" > "$TMP/${v}.log" 2>&1 \
    || { tail -6 "$TMP/${v}.log"; fail "${v}_negtest must stay green on the moved pin"; }
  grep -qE "${v}_negtest: (ALL GREEN|PASS)" "$TMP/${v}.log" \
    || { tail -6 "$TMP/${v}.log"; fail "${v}_negtest must report green"; }
  pass "${v}_negtest green on the moved engine pin (27 -> 28)"
done
for v in v61 v62; do
  bash "$ROOT/scripts/${v}_negtest.sh" > "$TMP/${v}.log" 2>&1 \
    || { tail -6 "$TMP/${v}.log"; fail "${v}_negtest must stay green (the rig-adjacent battery)"; }
  grep -qE "${v}_negtest: FIRE [0-9]+ / GATES\+GREEN [0-9]+ — ALL GREEN" "$TMP/${v}.log" \
    || { tail -6 "$TMP/${v}.log"; fail "${v}_negtest must report ALL GREEN"; }
  pass "${v}_negtest ALL GREEN (the raw rig surfaces ride unchanged beside the typed one)"
done

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for i in 1 2; do
  ( cd "$ROOT" && "$TMP/rigview_probe" . demo/forge_multirig/game.lilapak ) \
    > "$TMP/rigview_rerun.log" 2>&1 || { cat "$TMP/rigview_rerun.log"; fail "rigview re-run $i"; }
  grep -q "rigview_probe: 54 checks, 0 failures" "$TMP/rigview_rerun.log" \
    || fail "rigview re-run $i must stay 54/0"
done
pass "the typed-surface probe re-runs green x2 (FIRE 0 over 0)"

echo ""
echo "v63_negtest: FIRE $FIRED / GATES+GREEN $GREEN — ALL GREEN"

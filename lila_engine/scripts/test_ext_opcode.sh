#!/usr/bin/env bash
# scripts/test_ext_opcode.sh — slice B gate: 0xFE two-byte escape prefix.
#
# Proves:
#   1. The spec-generated tables/cross-pins define OP_EXT 0xFE,
#      OP_EXT_BASE 0xFE00, SHADOW_CASTERS 0xFE00 and keep FUSE0 0xFF.
#   2. Old carts without extended ops stay byte-identical: demo/micro.lila
#      still compiles to version 1 with the pinned sha256.
#   3. A cart using SHADOW_CASTERS is wire v20, disassembles as
#      SHADOW_CASTERS, and the committed turbo_rush_s3 cart matches a
#      fresh deterministic build (source and web copy).
#   4. The runtime loads and executes the extended op (casters frame 30
#      PPM FNV matches the pinned E2 frame).
#   5. Sabotage: a temp runtime copy that decodes symbol 0xFE as a plain
#      single-byte op prints "SABOTAGE ... landed", and the gate check fails.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_ext_gate}"
mkdir -p "$OUT"; export TMPDIR="$OUT/tmp"; mkdir -p "$TMPDIR"
fail=0
ok()  { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

[ -x "$ZIG" ] || { echo "FAIL: no zig at $ZIG"; exit 2; }
[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -x "$RUNNER" ] || { echo "FAIL: no runner at $RUNNER"; exit 2; }

echo "== 1. generated spec pins"
if grep -q 'pub const OP_EXT: u16 = 0xFE;' compiler/src/gen_opcodes.rs \
   && grep -q 'pub const OP_EXT_BASE: u16 = 0xFE00;' compiler/src/gen_opcodes.rs \
   && grep -q 'pub const OP_SHADOW_CASTERS: u16 = 0xFE00;' compiler/src/gen_opcodes.rs \
   && grep -q 'pub const FUSE0: u16 = 0xFF;' runtime/src/core.zig \
   && grep -q 'pub const OP_EXT: u16 = 0xFE;' runtime/src/core.zig \
   && grep -q 'pub const OP_EXT_BASE: u16 = 0xFE00;' runtime/src/core.zig \
   && grep -q 'pub const OP_SHADOW_CASTERS: u16 = 0xFE00;' runtime/src/core.zig \
   && grep -q 'code: u16' compiler/src/gen_spec_registry.rs \
   && grep -q 'code: u16' runtime/src/gen_spec_registry.zig; then
    ok "OP_EXT 0xFE / OP_EXT_BASE 0xFE00 / SHADOW_CASTERS 0xFE00 / FUSE0 0xFF"
else
    bad "generated spec pins missing — regenerate via spec/render_spec.toml + cargo build"
fi

echo "== 2. old cart byte-identity"
"$LILAC" build demo/micro.lila -o "$OUT/micro.libyte" >"$OUT/micro.build.log" 2>&1 \
    || bad "micro build failed"
want="fe924fb5e5d1dec962f1f37ed1f3f887ce62841baaed44d99bc053026bf3d45f"
got="$(sha256sum "$OUT/micro.libyte" 2>/dev/null | cut -d' ' -f1)"
if [ "$got" = "$want" ]; then
    ok "demo/micro.lila byte-identical to pre-B (ver 1, sha256 ${want:0:12}…)"
else
    bad "demo/micro.lila changed: sha256 $got != $want"
fi
"$LILAC" disasm "$OUT/micro.libyte" >"$OUT/micro.disasm" 2>&1 \
    || bad "micro disasm failed"

echo "== 3. extended cart wire v20 + disassembly + committed carts"
"$LILAC" build demo/phys3d_casters.lila -o "$OUT/casters.libyte" >"$OUT/casters.build.log" 2>&1 \
    || bad "casters build failed"
ver="$(python3 - "$OUT/casters.libyte" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
print(struct.unpack('<H', d[4:6])[0])
PY
)"
if [ "$ver" = "20" ]; then ok "casters cart is wire v20"; else bad "casters cart version $ver != 20"; fi
"$LILAC" disasm "$OUT/casters.libyte" >"$OUT/casters.disasm" 2>&1 \
    || bad "casters disasm failed"
if grep -q 'SHADOW_CASTERS' "$OUT/casters.disasm"; then
    ok "disasm decodes SHADOW_CASTERS from the 0xFE escape stream"
else
    bad "disasm did not show SHADOW_CASTERS"
fi
tr_ver="$(python3 - turbo_rush/turbo_rush_s3.libyte <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
print(struct.unpack('<H', d[4:6])[0])
PY
)"
if [ "$tr_ver" = "20" ] && cmp -s turbo_rush/turbo_rush_s3.libyte web/turbo_rush_s3.libyte; then
    ok "turbo_rush_s3 (source and web copy) is wire v20"
else
    bad "turbo_rush_s3 wire copy/version mismatch (ver=$tr_ver)"
fi
"$LILAC" build turbo_rush/turbo_rush_s3.lila -o "$OUT/turbo_rush_s3.libyte" >"$OUT/tr.build.log" 2>&1 \
    || bad "turbo_rush_s3 rebuild failed"
if cmp -s "$OUT/turbo_rush_s3.libyte" turbo_rush/turbo_rush_s3.libyte; then
    ok "committed turbo_rush_s3 matches a fresh deterministic build"
else
    bad "committed turbo_rush_s3 is stale vs source"
fi

echo "== 4. runtime executes the extended op"
( cd "$OUT" && "$RUNNER" "$OUT/casters.libyte" --noauto --no-audio --frames 30 \
    --ppm casters.ppm --state-hash-abi > casters.run.log 2>&1 )
rc=$?
if [ "$rc" -ne 0 ]; then
    bad "runner exited $rc on casters cart"
else
    fnv="$(python3 - "$OUT/casters.ppm" <<'PY'
import sys
d = open(sys.argv[1], 'rb').read()
parts = d.split(b"\n", 3)
px = parts[3]
h = 0xCBF29CE484222325
for b in px:
    h ^= b
    h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
print("0x%016X" % h)
PY
)"
    if [ "$fnv" = "0x2DB1E38320ACDDA6" ]; then
        ok "casters frame 30 PPM FNV 0x2DB1E38320ACDDA6 (extended op executed)"
    else
        bad "casters frame 30 PPM FNV $fnv != 0x2DB1E38320ACDDA6"
    fi
fi

echo "== 5. sabotage: treat wire 0xFE as a plain single-byte op"
sab="$OUT/sab_runtime"
rm -rf "$sab"; mkdir -p "$sab"
cp -r "$ROOT/runtime/src" "$sab/src"
if ! python3 - "$sab/src/loader.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """        if (sym == c.OP_EXT) {
            // v20: 0xFE escape prefix + raw 8-bit sub-opcode
            if (ver < 20) return c.ERR_BAD_HEADER;"""
new = """        if (sym == c.OP_EXT) {
            std.debug.print("SABOTAGE ext-prefix-single-byte landed\\n", .{});
            // SABOTAGE: leave `op` as the plain symbol 0xFE; no sub-op read
        } else if (false) {
            // v20: 0xFE escape prefix + raw 8-bit sub-opcode
            if (ver < 28) return c.ERR_BAD_HEADER;"""
if old not in s:
    sys.exit("could not patch loader.zig")
open(p, "w").write(s.replace(old, new, 1))
PY
then
    bad "sabotage patch did not apply"
else
    if ! ( cd "$sab" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$sab/runner" ) \
        >"$OUT/sab.build.log" 2>&1; then
        bad "sabotage runner build failed"; tail -8 "$OUT/sab.build.log"
    else
        rm -f "$OUT/sab.ppm" "$OUT/sab.run.log"
        ( cd "$OUT" && "$sab/runner" "$OUT/casters.libyte" --noauto --no-audio --frames 30 \
            --ppm sab.ppm > sab.run.log 2>&1 )
        sbrc=$?
        landed="$(grep -m1 'SABOTAGE ext-prefix-single-byte landed' "$OUT/sab.run.log" || true)"
        if [ -n "$landed" ]; then
            ok "$landed"
        else
            bad "sabotage did not print that it landed"
        fi
        # The gate check (extended op executes / pinned frame) must fail:
        # either the run crashed, or the PPM moved away from the pin.
        sab_ok=0
        if [ "$sbrc" -eq 0 ] && [ -f "$OUT/sab.ppm" ]; then
            sfnv="$(python3 - "$OUT/sab.ppm" <<'PY'
import sys
d = open(sys.argv[1], 'rb').read()
parts = d.split(b"\n", 3)
px = parts[3]
h = 0xCBF29CE484222325
for b in px:
    h ^= b
    h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
print("0x%016X" % h)
PY
)"
            if [ "$sfnv" = "0x2DB1E38320ACDDA6" ]; then sab_ok=1; fi
        fi
        if [ "$sab_ok" -eq 1 ]; then
            bad "sabotage runner still produced the pinned frame (vacuous escape gate)"
        else
            ok "sabotage ext-prefix-single-byte: extended gate check failed as required"
        fi
    fi
fi

echo
if [ "$fail" -ne 0 ]; then
    echo "FAIL: ext opcode gate"; exit 1
fi
echo "PASS: ext opcode — 0xFE escape wire v20, old cart byte-identical, casters ext executed, sabotage landed"

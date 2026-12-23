#!/usr/bin/env bash
# Slice 14d-1 gate: Ogg Opus container/header parse and packet TOC scan only.
# Checks: default-off OPUS knob, fixture pins, native probe facts, forge opus
# --info facts and every named error fixture, opus_file bake cells, asserted
# anti-vacuous sabotage legs (skip TOC length, zero pre-skip, skip CRC),
# Wasm size/sha off/on with export/code strip, and state hash on all four
# runtimes (Zig, C AOT, LLVM AOT, Wasm) with OPUS off and on.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
GOOD="$ROOT/tests/audio/opus_music.opus"
ERRDIR="$ROOT/tests/audio/errors"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
sha_of(){ sha256sum "$1" | cut -d' ' -f1; }
abi_hash(){ grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$1" | tail -1 | awk '{print $NF}'; }
wasm_hash(){ node "$ROOT/scripts/wasm_oriented_box.mjs" "$1" "$2" "$3" 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2; }

GOOD_BYTES=7295
GOOD_SHA="34593252d36280a0676335c6fd613f60d5882ee4922a9239b3e316beca799f24"
OFF_WASM_BYTES=1081610
OFF_WASM_SHA="2d684f2fa3d18913df9f8555321ed13eee79b94bed0b844415aff31a4034dc20"
STATE_HASH="0x0EE8340D99DBA6FF"

# 0. Default knob state in source and profile generator.
grep -q 'pub const OPUS: bool = false;' "$ROOT/runtime/src/engine_config.zig" \
  && ok "OPUS defaults off in engine_config.zig" \
  || bad "OPUS default is not false in engine_config.zig"
if ( . "$ROOT/scripts/engine_profiles.sh"; load_profile default; [ "$P_opus" = "0" ] \
     && engine_write_config default "$TMP/ec_default.zig" \
     && grep -q 'pub const OPUS: bool = false;' "$TMP/ec_default.zig" \
     && apply_override opus=1 \
     && engine_write_config default "$TMP/ec_opus.zig" \
     && grep -q 'pub const OPUS: bool = true;' "$TMP/ec_opus.zig" ); then
  ok "engine_profiles.sh OPUS knob defaults off and opus=1 turns it on"
else bad "engine_profiles.sh OPUS knob wiring failed"; fi

# 1. Fixture pins (never trim/re-encode after the pin).
GOOD_N=$(stat -c '%s' "$GOOD")
[ "$GOOD_N" = "$GOOD_BYTES" ] && [ "$(sha_of "$GOOD")" = "$GOOD_SHA" ] \
  && ok "opus_music.opus pinned: $GOOD_N B, sha256 $GOOD_SHA (CC0 music.wav x4, soundfile/libopus OGG OPUS)" \
  || bad "opus_music.opus pin mismatch: bytes=$GOOD_N sha=$(sha_of "$GOOD")"
for pair in \
  "opus_bad_magic.opus:E_OPUS_BAD_MAGIC:98da7469cfe4c7920b81ab5d516352876c71ba431912a3789b2aa889abbf2b88" \
  "opus_bad_version.opus:E_OPUS_BAD_VERSION:1cb76538bc788df14d0d4176e87414413ebd47938820b96bd97f7f7d5ffe7ee9" \
  "opus_bad_channels.opus:E_OPUS_BAD_CHANNELS:085f34e58361a52277acb626fb0bf98717262a8cce3c3258cee6c89b0e0af9d7" \
  "opus_bad_mapping.opus:E_OPUS_BAD_MAPPING:95e17fcc8894e4b28ee05599ced075ee9170cee8bc5a3b4f3db2afb2a252ff54" \
  "opus_bad_tags.opus:E_OPUS_BAD_TAGS:b726f376c4e3ad67a95d795c2d0ac9d26b580cc55c39ec177352a4dae135a235" \
  "opus_truncated.opus:E_OPUS_TRUNCATED:f50c57f2b91fc39491e8fbd22d90b1927959aca0cad1efa669b5e5837fa5534f" \
  "opus_bad_packet.opus:E_OPUS_BAD_PACKET:f6449c17437f2e1be93c3f6e3e47395638ea6ca13a345a60df8a6c4e26f0895d" \
  "opus_bad_granule.opus:E_OPUS_BAD_GRANULE:eb619d4fc17b34368cd7c551f9b070ed5b2ee6fdde1a0b970d3b1cef37618434" \
  "opus_bad_crc.opus:E_OGG_BAD_CRC:ae736e18b7e67edbf823968c968aad6190a12b278471bb760ab42f0025613f9a"; do
  f=${pair%%:*}; rest=${pair#*:}; code=${rest%%:*}; want=${rest##*:}
  p="$ERRDIR/$f"
  if [ -f "$p" ] && [ "$(sha_of "$p")" = "$want" ]; then
    ok "error fixture pinned: $f ($code, $(stat -c '%s' "$p") B)"
  else bad "error fixture missing/moved: $f"; fi
done

# 2. Temp runtime trees: OPUS off (source default) and OPUS on.
mkdir -p "$TMP/rt_off" "$TMP/rt_on"
cp -r "$ROOT/runtime/src/." "$TMP/rt_off/"
cp -r "$TMP/rt_off/." "$TMP/rt_on/"
sed -i 's/pub const OPUS: bool = false;/pub const OPUS: bool = true;/' "$TMP/rt_on/engine_config.zig"
grep -q 'pub const OPUS: bool = true;' "$TMP/rt_on/engine_config.zig" \
  && ok "temp OPUS-on engine_config.zig rewritten" \
  || bad "temp OPUS-on config rewrite did not land"

if ( cd "$TMP/rt_off" && "$ZIG" build-exe opus_probe.zig -O ReleaseSafe -femit-bin="$TMP/opus_probe" ) >"$TMP/probe_build.log" 2>&1; then
  ok "built native Opus probe from runtime/src/opus.zig + ogg.zig"
else bad "Opus probe build failed: $(tail -3 "$TMP/probe_build.log")"; fi

# 3. Probe: good fixture header/TOC/granule facts.
if [ -x "$TMP/opus_probe" ]; then
  "$TMP/opus_probe" "$GOOD" >"$TMP/good.probe" 2>&1; rc=$?
  [ "$rc" -eq 0 ] && ok "probe parses opus_music.opus" || bad "probe failed on opus_music.opus rc=$rc: $(head -2 "$TMP/good.probe")"
  for kv in "version=1" "channels=2" "pre_skip=312" "input_sample_rate=48000" "output_gain=0" \
            "mapping_family=0" "stream_count=1" "coupled_count=0" "vendor_len=11" "comment_count=0" \
            "pages=4" "packets=21" "total_frames_48k=19680" "toc_config=31" \
            "first_granule=12480" "last_granule=19512"; do
    grep -qxF "$kv" "$TMP/good.probe" && ok "opus probe fact $kv" || bad "opus probe missing $kv"
  done
  for pair in \
    "opus_bad_magic.opus:E_OPUS_BAD_MAGIC" \
    "opus_bad_version.opus:E_OPUS_BAD_VERSION" \
    "opus_bad_channels.opus:E_OPUS_BAD_CHANNELS" \
    "opus_bad_mapping.opus:E_OPUS_BAD_MAPPING" \
    "opus_bad_tags.opus:E_OPUS_BAD_TAGS" \
    "opus_truncated.opus:E_OPUS_TRUNCATED" \
    "opus_bad_packet.opus:E_OPUS_BAD_PACKET" \
    "opus_bad_granule.opus:E_OPUS_BAD_GRANULE" \
    "opus_bad_crc.opus:E_OGG_BAD_CRC"; do
    f=${pair%%:*}; code=${pair##*:}
    "$TMP/opus_probe" "$ERRDIR/$f" >"$TMP/p.out" 2>&1; rc=$?
    if [ "$rc" -ne 0 ] && grep -qF "error[$code]" "$TMP/p.out"; then
      ok "probe rejects $f with exact $code"
    else bad "probe $f: rc=$rc want error[$code], got $(tr '\n' ' ' < "$TMP/p.out")"; fi
  done
else
  bad "missing native opus probe"
fi

# 4. forge opus --info: exact plain lines and exact named error fixtures.
if "$LILAC" forge opus --info "$GOOD" >"$TMP/info.txt" 2>"$TMP/info.err"; then
  cat >"$TMP/info.expected" <<'EOF'
channels=2
input_sample_rate=48000
pre_skip=312
packets=21
total_frames_48k=19680
toc_config=31
mapping_family=0
first_granule=12480
last_granule=19512
EOF
  if diff -u "$TMP/info.expected" "$TMP/info.txt" >"$TMP/info.diff"; then
    ok "forge opus --info prints channels/rate/pre-skip/packets/frames/toc/mapping/first+last granule"
  else bad "forge opus --info facts differ: $(tr '\n' ' ' < "$TMP/info.diff")"; fi
else bad "forge opus --info failed on opus_music.opus: $(cat "$TMP/info.err")"; fi

for pair in \
  "opus_bad_magic.opus:E_OPUS_BAD_MAGIC" \
  "opus_bad_version.opus:E_OPUS_BAD_VERSION" \
  "opus_bad_channels.opus:E_OPUS_BAD_CHANNELS" \
  "opus_bad_mapping.opus:E_OPUS_BAD_MAPPING" \
  "opus_bad_tags.opus:E_OPUS_BAD_TAGS" \
  "opus_truncated.opus:E_OPUS_TRUNCATED" \
  "opus_bad_packet.opus:E_OPUS_BAD_PACKET" \
  "opus_bad_granule.opus:E_OPUS_BAD_GRANULE" \
  "opus_bad_crc.opus:E_OGG_BAD_CRC"; do
  f=${pair%%:*}; code=${pair##*:}
  "$LILAC" forge opus --info "$ERRDIR/$f" >"$TMP/e.out" 2>&1; rc=$?
  if [ "$rc" -ne 0 ] && grep -qF "error[$code]" "$TMP/e.out"; then
    ok "forge opus rejects $f with exact $code"
  else bad "forge opus $f: rc=$rc want error[$code], got $(tr '\n' ' ' < "$TMP/e.out")"; fi
done
"$LILAC" forge opus --info "$ERRDIR/does_not_exist.opus" >"$TMP/e.out" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'error[E_OPUS_BAD_FILE]' "$TMP/e.out"; then
  ok "forge opus missing file trips E_OPUS_BAD_FILE"
else bad "forge opus missing file: rc=$rc output=$(tr '\n' ' ' < "$TMP/e.out")"; fi

# 5. Anti-vacuous legs. Each marker must land before compile, and each
#    sabotaged probe must break the gate's baseline expectation.
sab_leg() {
  local name="$1" fixture="$2" code="$3" file="$4" marker="$5" patch="$6" mode="$7"
  rm -rf "$TMP/rt_sab_$name"; cp -r "$TMP/rt_off/." "$TMP/rt_sab_$name/"
  if ! python3 "$ROOT/scripts/check_opus_parse_probe.py" "$patch" "$TMP/rt_sab_$name/$file" >"$TMP/patch_$name.log" 2>&1; then
    bad "SABOTAGE $name patch failed: $(cat "$TMP/patch_$name.log")"; return
  fi
  if grep -qF "$marker" "$TMP/rt_sab_$name/$file"; then
    echo "SABOTAGE $name landed"
    ok "SABOTAGE $name marker landed before compile/run ($marker)"
  else
    bad "SABOTAGE $name marker missing before compile/run"; return
  fi
  if ( cd "$TMP/rt_sab_$name" && "$ZIG" build-exe opus_probe.zig -O ReleaseSafe -femit-bin="$TMP/opus_probe_sab_$name" ) >"$TMP/sab_build_$name.log" 2>&1; then
    "$TMP/opus_probe_sab_$name" "$fixture" >"$TMP/sab_$name.out" 2>&1; local rc=$?
    local violated=0
    if [ "$mode" = "reject" ]; then
      if [ "$rc" -eq 0 ] || ! grep -qF "error[$code]" "$TMP/sab_$name.out"; then violated=1; fi
      if [ "$violated" -eq 1 ]; then
        ok "SABOTAGE $name caught: baseline reject $code does not hold on sabotaged probe (rc=$rc: $(head -1 "$TMP/sab_$name.out"))"
      else bad "SABOTAGE $name not caught: sabotaged probe still rejects with $code"; fi
    else
      if ! grep -qxF "$code" "$TMP/sab_$name.out"; then violated=1; fi
      if [ "$violated" -eq 1 ]; then
        ok "SABOTAGE $name caught: baseline fact '$code' missing on sabotaged probe ($(grep -E '^(pre_skip|channels)=' "$TMP/sab_$name.out" | tr '\n' ' '))"
      else bad "SABOTAGE $name not caught: sabotaged probe still prints '$code'"; fi
    fi
  else bad "SABOTAGE $name probe build failed: $(tail -3 "$TMP/sab_build_$name.log")"; fi
}
sab_leg "toc-len" "$ERRDIR/opus_bad_packet.opus" "E_OPUS_BAD_PACKET" "opus.zig" "SABOTAGE_TOC_LEN_LANDED" "patch_toc" "reject"
sab_leg "preskip-zero" "$GOOD" "pre_skip=312" "opus.zig" "SABOTAGE_PRESKIP_ZERO_LANDED" "patch_preskip" "fact"
sab_leg "crc-skip" "$ERRDIR/opus_bad_crc.opus" "E_OGG_BAD_CRC" "ogg.zig" "SABOTAGE_OPUS_CRC_OK_LANDED" "patch_crc" "reject"

# 6. Wasm size/sha off/on and export/code strip. OPUS off must match the
#    pinned default binary and export no Opus symbol or error strings; OPUS
#    on exports lila_opus_probe and its built-in parse probe returns 1.
for spec in "off:rt_off" "on:rt_on"; do
  name=${spec%%:*}; dir=${spec##*:}
  if ( cd "$TMP/$dir" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$TMP/w_$name.wasm" ) >"$TMP/wasm_$name.log" 2>&1; then
    ok "built Wasm SIMD engine (OPUS $name, $(stat -c '%s' "$TMP/w_$name.wasm") B)"
  else bad "Wasm OPUS $name build failed: $(tail -3 "$TMP/wasm_$name.log")"; fi
done
if [ -f "$TMP/w_off.wasm" ] && [ -f "$TMP/w_on.wasm" ]; then
  SZ_OFF=$(stat -c '%s' "$TMP/w_off.wasm"); SZ_ON=$(stat -c '%s' "$TMP/w_on.wasm")
  SHA_OFF=$(sha_of "$TMP/w_off.wasm"); SHA_ON=$(sha_of "$TMP/w_on.wasm")
  echo "WASM_SIZE OPUS off=$SZ_OFF on=$SZ_ON delta=$((SZ_ON - SZ_OFF)) sha_off=$SHA_OFF sha_on=$SHA_ON"
  [ "$SZ_OFF" = "$OFF_WASM_BYTES" ] && [ "$SHA_OFF" = "$OFF_WASM_SHA" ] \
    && ok "Wasm OPUS off matches pinned default ($SZ_OFF B, $SHA_OFF)" \
    || bad "Wasm OPUS off moved: $SZ_OFF B sha=$SHA_OFF"
  [ "$SZ_ON" -gt "$SZ_OFF" ] && [ "$SHA_ON" != "$SHA_OFF" ] \
    && ok "Wasm OPUS on is larger and distinct: +$((SZ_ON - SZ_OFF)) B, sha256 $SHA_ON" \
    || bad "Wasm OPUS on did not grow/distinct: off=$SZ_OFF on=$SZ_ON"
  if ! grep -a -q 'E_OPUS_' "$TMP/w_off.wasm"; then
    ok "Wasm OPUS off contains no E_OPUS_* parser error strings (dead-feature strip)"
  else bad "Wasm OPUS off contains E_OPUS_* strings"; fi
  node --input-type=module -e '
import fs from "node:fs";
const [p, want] = [process.argv[1], process.argv[2]];
const {instance} = await WebAssembly.instantiate(fs.readFileSync(p), {});
const keys = Object.keys(instance.exports);
const has = keys.includes("lila_opus_probe");
if (want === "no") {
  if (has) { console.error("unexpected lila_opus_probe export"); process.exit(1); }
} else {
  if (!has || instance.exports.lila_opus_probe() !== 1) { console.error("missing/bad lila_opus_probe"); process.exit(1); }
}
' "$TMP/w_off.wasm" no >"$TMP/exports_off.txt" 2>&1 \
    && ok "Wasm OPUS off exports no lila_opus_probe (no Opus code linked)" \
    || bad "Wasm OPUS off export strip failed: $(cat "$TMP/exports_off.txt")"
  node --input-type=module -e '
import fs from "node:fs";
const [p, want] = [process.argv[1], process.argv[2]];
const {instance} = await WebAssembly.instantiate(fs.readFileSync(p), {});
const keys = Object.keys(instance.exports);
const has = keys.includes("lila_opus_probe");
if (want === "no") {
  if (has) { console.error("unexpected lila_opus_probe export"); process.exit(1); }
} else {
  if (!has || instance.exports.lila_opus_probe() !== 1) { console.error("missing/bad lila_opus_probe"); process.exit(1); }
}
' "$TMP/w_on.wasm" yes >"$TMP/exports_on.txt" 2>&1 \
    && ok "Wasm OPUS on exports lila_opus_probe and built-in parse probe returns 1" \
    || bad "Wasm OPUS on export/probe failed: $(cat "$TMP/exports_on.txt")"
else
  bad "missing Wasm OPUS off/on build"
fi

# 7. opus_file bake: compile a cart and read __opus_data0 cells back through
#    the runner SRAM dump; bad fixture is rejected at build with its name.
cat >"$TMP/opus_bake.lila" <<EOF
game { title: "OPUS_BAKE"  width: 128  height: 96  wrap: false }
render #scene { prim box boxes (8); max_prims: 8; tile: 32; }
opus_file "$GOOD"
fn init() {
  save(0, __opus_data0[0]);
  save(1, __opus_data0[1]);
  save(2, __opus_data0[2]);
  save(3, __opus_data0[4]);
  save(4, __opus_data0[1824]);
}
fn update() {}
fn draw() {}
EOF
if "$LILAC" build "$TMP/opus_bake.lila" -o "$TMP/opus_bake.libyte" >"$TMP/bake.log" 2>&1; then
  ok "compiled opus_file cart (__opus_data0 baked)"
else bad "opus_file cart build failed: $(tail -3 "$TMP/bake.log")"; fi
cat >"$TMP/opus_bake_bad.lila" <<EOF
game { title: "OPUS_BAKE_BAD"  width: 128  height: 96  wrap: false }
render #scene { prim box boxes (8); max_prims: 8; tile: 32; }
opus_file "$ERRDIR/opus_bad_packet.opus"
fn init() {}
fn update() {}
fn draw() {}
EOF
"$LILAC" build "$TMP/opus_bake_bad.lila" -o "$TMP/opus_bake_bad.libyte" >"$TMP/bake_bad.log" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'error[E_OPUS_BAD_PACKET]' "$TMP/bake_bad.log"; then
  ok "opus_file rejects opus_bad_packet.opus at build with exact E_OPUS_BAD_PACKET"
else bad "opus_file bad fixture: rc=$rc output=$(tr '\n' ' ' < "$TMP/bake_bad.log" | cut -c1-200)"; fi

# 8. Gameplay state hash unchanged on all four runtimes (Zig, C AOT, LLVM AOT,
#    Wasm), with OPUS off and on; uses the 14b audio_fx cart as a fixed game.
"$LILAC" build "$ROOT/tests/audio/audio_fx.lila" -o "$TMP/audio_fx.libyte" >"$TMP/cart.log" 2>&1 \
  && ok "compiled tests/audio/audio_fx.lila for state-hash legs" \
  || bad "audio_fx cart build failed: $(tail -3 "$TMP/cart.log")"
for spec in "off:rt_off" "on:rt_on"; do
  name=${spec%%:*}; dir=${spec##*:}
  if ( cd "$TMP/$dir" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_$name" ) >"$TMP/runner_$name.log" 2>&1; then
    mkdir -p "$TMP/run_$name"
    ( cd "$TMP/run_$name" && "$TMP/runner_$name" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --state-hash-abi ) >"$TMP/run_$name.log" 2>&1
    h="$(abi_hash "$TMP/run_$name.log")"
    [ "$h" = "$STATE_HASH" ] && ok "Zig OPUS $name state hash unchanged at tick 5 ($h)" \
      || bad "Zig OPUS $name state hash moved: got '$h' want $STATE_HASH"
  else bad "runner ($name) build failed: $(tail -3 "$TMP/runner_$name.log")"; fi
done
if [ -x "$TMP/runner_off" ] && [ -f "$TMP/opus_bake.libyte" ]; then
  ( cd "$TMP" && "$TMP/runner_off" "$TMP/opus_bake.libyte" --noauto --no-audio --frames 1 --sram "$TMP/bake.sram" ) >"$TMP/bake.run.log" 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && python3 - "$GOOD" "$TMP/bake.sram" <<'PY'
import struct, sys
b = open(sys.argv[1], 'rb').read()
s = open(sys.argv[2], 'rb').read()
nwords = (len(b) + 3) // 4
cells = [len(b)] + [sum((b[4*w+j] if 4*w+j < len(b) else 0) << (8*j) for j in range(4)) for w in range(nwords)]
for slot, cell in [(0, 0), (1, 1), (2, 2), (3, 4), (4, 1824)]:
    got = struct.unpack_from('<i', s, slot * 4)[0]
    want = struct.unpack('<i', struct.pack('<I', cells[cell] & 0xffffffff))[0]
    if got != want:
        print(f"slot {slot} (cell {cell}): got {got} want {want}")
        sys.exit(1)
print("cells 0,1,2,4,1824 match")
PY
  then
    ok "baked __opus_data0 cells match opus_music.opus (length, OggS magic, interior, last cell)"
  else bad "baked __opus_data0 SRAM cells differ or runner failed: $(tail -2 "$TMP/bake.run.log")"; fi
else bad "missing runner_off or baked cart for SRAM check"; fi
for spec in "c:aot" "ll:aot-llvm"; do
  be=${spec%%:*}; sub=${spec##*:}
  mkdir -p "$TMP/$be"
  if ( cd "$TMP/$be" \
       && "$LILAC" "$sub" "$ROOT/tests/audio/audio_fx.lila" -o . >build.log 2>&1 \
       && if [ "$be" = "c" ]; then cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1; else "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1; fi \
       && "$ZIG" build-exe "$TMP/rt_on/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/$be/p" ) >"$TMP/$be/link.log" 2>&1; then
    ( cd "$TMP/$be" && ./p "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --aot --state-hash-abi ) >"$TMP/$be/run.log" 2>&1
    h="$(abi_hash "$TMP/$be/run.log")"
    [ "$h" = "$STATE_HASH" ] && ok "$be AOT (OPUS on) state hash unchanged at tick 5 ($h)" \
      || bad "$be AOT state hash moved: got '$h' want $STATE_HASH"
  else bad "$be AOT build failed: $(tail -3 "$TMP/$be/build.log" "$TMP/$be/link.log")"; fi
done
if [ -f "$TMP/w_off.wasm" ] && [ -f "$TMP/w_on.wasm" ] && [ -f "$TMP/audio_fx.libyte" ]; then
  for spec in "off:w_off" "on:w_on"; do
    name=${spec%%:*}; wasm=${spec##*:}
    h="$(wasm_hash "$TMP/$wasm.wasm" "$TMP/audio_fx.libyte" 5)"
    [ "$h" = "$STATE_HASH" ] && ok "Wasm SIMD OPUS $name state hash unchanged at tick 5 ($h)" \
      || bad "Wasm OPUS $name state hash moved: got '$h' want $STATE_HASH"
  done
else bad "missing Wasm artifacts for state hash"; fi

echo "opus_parse gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

#!/usr/bin/env bash
# Slice 14c-1 gate: Ogg container reader + Vorbis header parse (no PCM decode).
# Checks: default-off OGG knob, fixture pins, Ogg probe packet join (split page
# and mid-page ends), forge ogg --info facts, every named error fixture,
# asserted CRC sabotage, Wasm size/sha off/on + export strip, and gameplay
# state hash unchanged on all four runtimes.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
GOOD="$ROOT/tests/audio/birdsong.ogg"
SPLIT="$ROOT/tests/audio/ogg_split.ogg"
ERRDIR="$ROOT/tests/audio/errors"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
sha_of(){ sha256sum "$1" | cut -d' ' -f1; }
abi_hash(){ grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$1" | tail -1 | awk '{print $NF}'; }
wasm_hash(){ node "$ROOT/scripts/wasm_oriented_box.mjs" "$1" "$2" "$3" 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2; }

GOOD_SHA="9af0ae39f3886cec113a9723d96825c3bcb814eaef5e67dbea4faf79dc1b8513"
SPLIT_SHA="371e81d5f63c85a93a1bedbd7151ed993e83412f3a661a71b742e916d53645cd"
OFF_WASM_BYTES=1081610
OFF_WASM_SHA="2d684f2fa3d18913df9f8555321ed13eee79b94bed0b844415aff31a4034dc20"
STATE_HASH="0x0EE8340D99DBA6FF"

# 0. Default knob state in source and profile generator.
grep -q 'pub const OGG: bool = false;' "$ROOT/runtime/src/engine_config.zig" \
  && ok "OGG defaults off in engine_config.zig" \
  || bad "OGG default is not false in engine_config.zig"
if ( . "$ROOT/scripts/engine_profiles.sh"; load_profile default; [ "$P_ogg" = "0" ] \
     && engine_write_config default "$TMP/ec_default.zig" \
     && grep -q 'pub const OGG: bool = false;' "$TMP/ec_default.zig" \
     && apply_override ogg=1 \
     && engine_write_config default "$TMP/ec_ogg.zig" \
     && grep -q 'pub const OGG: bool = true;' "$TMP/ec_ogg.zig" ); then
  ok "engine_profiles.sh OGG knob defaults off and ogg=1 turns it on"
else bad "engine_profiles.sh OGG knob wiring failed"; fi

# 1. Fixture pins (never trim/re-encode after the pin).
GOOD_BYTES=$(stat -c '%s' "$GOOD")
[ "$GOOD_BYTES" = "27589" ] && [ "$GOOD_BYTES" -lt 40960 ] && [ "$(sha_of "$GOOD")" = "$GOOD_SHA" ] \
  && ok "birdsong.ogg pinned: $GOOD_BYTES B (<40 KB), sha256 $GOOD_SHA" \
  || bad "birdsong.ogg pin mismatch: bytes=$GOOD_BYTES sha=$(sha_of "$GOOD")"
[ "$(sha_of "$SPLIT")" = "$SPLIT_SHA" ] \
  && ok "ogg_split.ogg pinned: $(stat -c '%s' "$SPLIT") B, sha256 $SPLIT_SHA" \
  || bad "ogg_split.ogg pin mismatch: sha=$(sha_of "$SPLIT")"

# 2. Temp runtime trees: OGG off (source default) and OGG on.
mkdir -p "$TMP/rt_off" "$TMP/rt_on"
cp -r "$ROOT/runtime/src/." "$TMP/rt_off/"
cp -r "$TMP/rt_off/." "$TMP/rt_on/"
sed -i 's/pub const OGG: bool = false;/pub const OGG: bool = true;/' "$TMP/rt_on/engine_config.zig"
grep -q 'pub const OGG: bool = true;' "$TMP/rt_on/engine_config.zig" \
  && ok "temp OGG-on engine_config.zig rewritten" \
  || bad "temp OGG-on config rewrite did not land"

if ( cd "$TMP/rt_off" && "$ZIG" build-exe ogg_probe.zig -O ReleaseSafe -femit-bin="$TMP/ogg_probe" ) >"$TMP/probe_build.log" 2>&1; then
  ok "built native Ogg probe from runtime/src/ogg.zig"
else bad "Ogg probe build failed: $(tail -3 "$TMP/probe_build.log")"; fi

# 3. Probe: good fixture page/packet facts (packet ends mid-page).
if [ -x "$TMP/ogg_probe" ]; then
  "$TMP/ogg_probe" "$GOOD" >"$TMP/good.probe" 2>&1; rc=$?
  [ "$rc" -eq 0 ] && ok "probe parses birdsong.ogg" || bad "probe failed on birdsong.ogg rc=$rc: $(head -2 "$TMP/good.probe")"
  for kv in "pages=5" "continued_pages=0" "packets=146" "packet_bytes=27295" "max_packet=3460" "split_packets=0" "mid_page_ends=141" "first_lens=30,63,3460,1" "packet_fnv=18d1e9a40f81e404"; do
    grep -qxF "$kv" "$TMP/good.probe" && ok "birdsong probe fact $kv" || bad "birdsong probe missing $kv"
  done
  # Split fixture: two packets cross page boundaries; four packets end mid-page.
  "$TMP/ogg_probe" "$SPLIT" >"$TMP/split.probe" 2>&1; rc=$?
  [ "$rc" -eq 0 ] && ok "probe parses ogg_split.ogg" || bad "probe failed on ogg_split.ogg rc=$rc: $(head -2 "$TMP/split.probe")"
  for kv in "pages=3" "continued_pages=2" "packets=5" "packet_bytes=1062" "max_packet=510" "split_packets=2" "mid_page_ends=4" "first_lens=265,275,5,510" "packet_fnv=c6883e68479801ee"; do
    grep -qxF "$kv" "$TMP/split.probe" && ok "split probe fact $kv" || bad "split probe missing $kv"
  done
else
  bad "missing native probe"
fi

# 4. forge ogg --info: header facts as plain lines + named errors.
if "$LILAC" forge ogg --info "$GOOD" >"$TMP/info.txt" 2>"$TMP/info.err"; then
  cat >"$TMP/info.expected" <<'EOF'
channels=1
sample_rate=48000
codebooks=39
floor_types=1,1
residue_types=1,1
mode_count=2
EOF
  if diff -u "$TMP/info.expected" "$TMP/info.txt" >"$TMP/info.diff"; then
    ok "forge ogg --info birdsong.ogg prints channels=1 rate=48000 codebooks=39 floors=1,1 residues=1,1 modes=2"
  else bad "forge ogg --info facts differ: $(tr '\n' ' ' < "$TMP/info.diff")"; fi
else bad "forge ogg --info failed on birdsong.ogg: $(cat "$TMP/info.err")"; fi

for pair in \
  bad_capture:E_OGG_BAD_CAPTURE \
  bad_version:E_OGG_BAD_VERSION \
  bad_serial:E_OGG_BAD_SERIAL \
  truncated_page:E_OGG_TRUNCATED \
  bad_crc:E_OGG_BAD_CRC \
  cap_codebooks:E_VORBIS_CAP_CODEBOOKS \
  cap_floors:E_VORBIS_CAP_FLOORS \
  cap_residues:E_VORBIS_CAP_RESIDUES \
  cap_mappings:E_VORBIS_CAP_MAPPINGS; do
  f="${pair%%:*}"; code="${pair##*:}"
  "$LILAC" forge ogg --info "$ERRDIR/ogg_$f.ogg" >"$TMP/e.out" 2>&1; rc=$?
  if [ "$rc" -ne 0 ] && grep -q "$code" "$TMP/e.out"; then
    ok "forge ogg rejects $f with $code"
  else bad "forge ogg $f: rc=$rc output=$(tr '\n' ' ' < "$TMP/e.out")"; fi
done
"$LILAC" forge ogg --info "$ERRDIR/does_not_exist.ogg" >"$TMP/e.out" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -q 'E_OGG_BAD_FILE' "$TMP/e.out"; then
  ok "forge ogg missing input trips E_OGG_BAD_FILE"
else bad "forge ogg missing input: rc=$rc output=$(tr '\n' ' ' < "$TMP/e.out")"; fi

# Probe named Ogg container errors.
if [ -x "$TMP/ogg_probe" ]; then
  for pair in \
    bad_capture:E_OGG_BAD_CAPTURE \
    bad_version:E_OGG_BAD_VERSION \
    bad_serial:E_OGG_BAD_SERIAL \
    truncated_page:E_OGG_TRUNCATED \
    bad_crc:E_OGG_BAD_CRC; do
    f="${pair%%:*}"; code="${pair##*:}"
    "$TMP/ogg_probe" "$ERRDIR/ogg_$f.ogg" >"$TMP/p.out" 2>&1; rc=$?
    if [ "$rc" -ne 0 ] && grep -q "$code" "$TMP/p.out"; then
      ok "probe rejects $f with $code"
    else bad "probe $f: rc=$rc output=$(tr '\n' ' ' < "$TMP/p.out")"; fi
  done
fi

# 5. Asserted sabotage: break the page CRC check so it always returns OK,
#    confirm the marker landed, rebuild the probe, and show the bad-CRC fixture
#    no longer fails (the gate's baseline expectation fails).
cp -r "$TMP/rt_off/." "$TMP/rt_sab/"
python3 - "$TMP/rt_sab/ogg.zig" <<'PY'
import sys
p=sys.argv[1]
s=open(p).read()
old="const crc_enable: bool = true; // OGG_CRC_ENABLE"
new="const crc_enable: bool = false; // OGG_CRC_ENABLE // SABOTAGE_OGG_CRC_OK_LANDED"
if old not in s:
    sys.exit("CRC knob line not found")
s=s.replace(old,new,1)
open(p,'w').write(s)
PY
if grep -qF 'SABOTAGE_OGG_CRC_OK_LANDED' "$TMP/rt_sab/ogg.zig"; then
  echo "SABOTAGE ogg crc ok landed"
  ok "SABOTAGE Ogg CRC always OK landed (marker present before rebuild)"
else bad "Ogg CRC sabotage marker missing before rebuild"; fi
if ( cd "$TMP/rt_sab" && "$ZIG" build-exe ogg_probe.zig -O ReleaseSafe -femit-bin="$TMP/ogg_probe_sab" ) >"$TMP/sab_build.log" 2>&1; then
  ok "sabotaged Ogg probe compiles"
  "$TMP/ogg_probe_sab" "$ERRDIR/ogg_bad_crc.ogg" >"$TMP/sab_crc.out" 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && ! grep -q 'E_OGG_BAD_CRC' "$TMP/sab_crc.out"; then
    ok "baseline bad-CRC expectation fails on sabotaged probe (anti-vacuous): sabotage parsed bad_crc pages=$(grep '^pages=' "$TMP/sab_crc.out" | cut -d= -f2)"
  else bad "sabotaged probe still rejected bad-CRC fixture: rc=$rc output=$(tr '\n' ' ' < "$TMP/sab_crc.out")"; fi
else bad "sabotaged Ogg probe build failed: $(tail -3 "$TMP/sab_build.log")"; fi

# 6. Wasm size/sha off/on and export strip. OGG off must not export Ogg code;
#    OGG on exports lila_ogg_probe and its built-in page probe returns 1.
for spec in "off:rt_off" "on:rt_on"; do
  name=${spec%%:*}; dir=${spec##*:}
  if ( cd "$TMP/$dir" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$TMP/w_$name.wasm" ) >"$TMP/wasm_$name.log" 2>&1; then
    ok "built Wasm SIMD engine (OGG $name, $(stat -c '%s' "$TMP/w_$name.wasm") B)"
  else bad "Wasm OGG $name build failed: $(tail -3 "$TMP/wasm_$name.log")"; fi
done
if [ -f "$TMP/w_off.wasm" ] && [ -f "$TMP/w_on.wasm" ]; then
  SZ_OFF=$(stat -c '%s' "$TMP/w_off.wasm"); SZ_ON=$(stat -c '%s' "$TMP/w_on.wasm")
  SHA_OFF=$(sha_of "$TMP/w_off.wasm"); SHA_ON=$(sha_of "$TMP/w_on.wasm")
  echo "WASM_SIZE OGG off=$SZ_OFF on=$SZ_ON delta=$((SZ_ON - SZ_OFF)) sha_off=$SHA_OFF sha_on=$SHA_ON"
  [ "$SZ_OFF" = "$OFF_WASM_BYTES" ] && [ "$SHA_OFF" = "$OFF_WASM_SHA" ] \
    && ok "Wasm OGG off matches pinned default ($SZ_OFF B, $SHA_OFF)" \
    || bad "Wasm OGG off moved: $SZ_OFF B sha=$SHA_OFF"
  [ "$SZ_ON" -gt "$SZ_OFF" ] && [ "$SHA_ON" != "$SHA_OFF" ] \
    && ok "Wasm OGG on is larger and distinct: +$((SZ_ON - SZ_OFF)) B, sha256 $SHA_ON" \
    || bad "Wasm OGG on did not grow/distinct: off=$SZ_OFF on=$SZ_ON"
  node --input-type=module -e '
import fs from "node:fs";
const [p, want] = [process.argv[1], process.argv[2]];
const {instance} = await WebAssembly.instantiate(fs.readFileSync(p), {});
const keys = Object.keys(instance.exports);
const has = keys.includes("lila_ogg_probe");
if (want === "no") {
  if (has) { console.error("unexpected lila_ogg_probe export"); process.exit(1); }
} else {
  if (!has || instance.exports.lila_ogg_probe() !== 1) { console.error("missing/bad lila_ogg_probe"); process.exit(1); }
}
' "$TMP/w_off.wasm" no >"$TMP/exports_off.txt" 2>&1 \
    && ok "Wasm OGG off exports no lila_ogg_probe (no Ogg code linked)" \
    || bad "Wasm OGG off export strip failed: $(cat "$TMP/exports_off.txt")"
  node --input-type=module -e '
import fs from "node:fs";
const [p, want] = [process.argv[1], process.argv[2]];
const {instance} = await WebAssembly.instantiate(fs.readFileSync(p), {});
const keys = Object.keys(instance.exports);
const has = keys.includes("lila_ogg_probe");
if (want === "no") {
  if (has) { console.error("unexpected lila_ogg_probe export"); process.exit(1); }
} else {
  if (!has || instance.exports.lila_ogg_probe() !== 1) { console.error("missing/bad lila_ogg_probe"); process.exit(1); }
}
' "$TMP/w_on.wasm" yes >"$TMP/exports_on.txt" 2>&1 \
    && ok "Wasm OGG on exports lila_ogg_probe and built-in page probe returns 1" \
    || bad "Wasm OGG on export/probe failed: $(cat "$TMP/exports_on.txt")"
else
  bad "missing Wasm OGG off/on build"
fi

# 7. Gameplay state hash unchanged on all four runtimes (Zig, C AOT, LLVM AOT,
#    Wasm), with OGG off and on; uses the 14b audio_fx cart as a fixed game.
"$LILAC" build "$ROOT/tests/audio/audio_fx.lila" -o "$TMP/audio_fx.libyte" >"$TMP/cart.log" 2>&1 \
  && ok "compiled tests/audio/audio_fx.lila for state-hash legs" \
  || bad "audio_fx cart build failed: $(tail -3 "$TMP/cart.log")"
for spec in "off:rt_off" "on:rt_on"; do
  name=${spec%%:*}; dir=${spec##*:}
  if ( cd "$TMP/$dir" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_$name" ) >"$TMP/runner_$name.log" 2>&1; then
    mkdir -p "$TMP/run_$name"
    ( cd "$TMP/run_$name" && "$TMP/runner_$name" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --state-hash-abi ) >"$TMP/run_$name.log" 2>&1
    h="$(abi_hash "$TMP/run_$name.log")"
    [ "$h" = "$STATE_HASH" ] && ok "Zig OGG $name state hash unchanged at tick 5 ($h)" \
      || bad "Zig OGG $name state hash moved: got '$h' want $STATE_HASH"
  else bad "runner ($name) build failed: $(tail -3 "$TMP/runner_$name.log")"; fi
done
for spec in "c:aot" "ll:aot-llvm"; do
  be=${spec%%:*}; sub=${spec##*:}
  mkdir -p "$TMP/$be"
  if ( cd "$TMP/$be" \
       && "$LILAC" "$sub" "$ROOT/tests/audio/audio_fx.lila" -o . >build.log 2>&1 \
       && if [ "$be" = "c" ]; then cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1; else "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1; fi \
       && "$ZIG" build-exe "$TMP/rt_on/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/$be/p" ) >"$TMP/$be/link.log" 2>&1; then
    ( cd "$TMP/$be" && ./p "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --aot --state-hash-abi ) >"$TMP/$be/run.log" 2>&1
    h="$(abi_hash "$TMP/$be/run.log")"
    [ "$h" = "$STATE_HASH" ] && ok "$be AOT (OGG on) state hash unchanged at tick 5 ($h)" \
      || bad "$be AOT state hash moved: got '$h' want $STATE_HASH"
  else bad "$be AOT build failed: $(tail -3 "$TMP/$be/build.log" "$TMP/$be/link.log")"; fi
done
if [ -f "$TMP/w_off.wasm" ] && [ -f "$TMP/w_on.wasm" ] && [ -f "$TMP/audio_fx.libyte" ]; then
  for spec in "off:w_off" "on:w_on"; do
    name=${spec%%:*}; wasm=${spec##*:}
    h="$(wasm_hash "$TMP/$wasm.wasm" "$TMP/audio_fx.libyte" 5)"
    [ "$h" = "$STATE_HASH" ] && ok "Wasm SIMD OGG $name state hash unchanged at tick 5 ($h)" \
      || bad "Wasm OGG $name state hash moved: got '$h' want $STATE_HASH"
  done
else bad "missing Wasm artifacts for state hash"; fi

echo "ogg_parse gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0

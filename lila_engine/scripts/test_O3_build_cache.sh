#!/usr/bin/env bash
# O3 gate: .lilacache content-hash cache for wav fit, glTF import, NavMesh
# bake and WGSL validate.
#
# Covers:
#   1. cold -> wipe .lilacache (clean) -> warm: all produced files byte-
#      identical by sha256 and the 30-frame runner state hash matches.
#   2. path + mtime change (copy) still hits (content key only).
#   3. corrupt / truncated / checksum-flipped / wrong-format-version entry
#      is a miss, never an error, and rewrites a good output.
#   4. tool-version change and option change (nav --cell, wgsl --name) miss.
#   5. glTF external buffer change misses; --no-cache bypasses the cache.
#   6. --clean-cache wipes the cache; per-step cold/clean/warm timing table
#      is printed (wall clock, noisy; no speedup is asserted).
#   7. --sabotage: a wrapper simulates returning a stale baseline .linav
#      after a nav --cell option change; the inner gate must fail and the
#      wrapper must print its landed marker (outer exits 107).
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
GEN="$ROOT/scripts/gen_O3_fixtures.py"
PY="${PY:-python3}"
# Pinned from a measured clean run of the fixtures on this tree; if the state
# changes, the gate must fail until the change is understood.
PIN_STATE_HASH="0x82C138D696DFA04B"

if [ "${1:-}" = "--sabotage" ]; then
    if [ -n "${O3_CACHE_SABOTAGE_ACTIVE:-}" ]; then
        echo "FAIL: nested sabotage invocation"
        exit 2
    fi
    REAL_LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
    if [ ! -x "$REAL_LILAC" ]; then echo "FAIL: no lilac at '$REAL_LILAC'"; exit 2; fi
    SAB_DIR="$(mktemp -d "${TMPDIR:-/tmp}/o3cache.sab.XXXXXX")"
    WRAP="$SAB_DIR/lilac_sabotage"
    MARKER="$SAB_DIR/sabotage_landed"
    cat > "$WRAP" <<'EOF'
#!/usr/bin/env bash
# Sabotage: when invoked as `nav ... --cell ... --out X` and a baseline
# nav_base.linav exists next to X, pretend a stale cache hit returned the
# baseline after the option changed. Prints a landed marker and exits 0.
if [ "$1" = "nav" ]; then
    has_cell=0
    out=""
    prev=""
    for a in "$@"; do
        [ "$a" = "--cell" ] && has_cell=1
        if [ "$prev" = "--out" ] || [ "$prev" = "-o" ]; then out="$a"; fi
        prev="$a"
    done
    if [ "$has_cell" -eq 1 ] && [ -n "$out" ] && [ -f "$(dirname "$out")/nav_base.linav" ]; then
        printf 'SABOTAGE o3-stale-after-option landed\n' > "${O3_SAB_MARKER:?}"
        cp "$(dirname "$out")/nav_base.linav" "$out"
        echo "nav: stale baseline copied (sabotage)"
        exit 0
    fi
fi
exec "${O3_REAL_LILAC:?}" "$@"
EOF
    chmod +x "$WRAP"
    O3_SAB_MARKER="$MARKER" O3_SABOTAGE_ACTIVE=1 LILAC="$WRAP" O3_REAL_LILAC="$REAL_LILAC" \
        O3_SKIP_BENCH=1 bash "$0" >"$SAB_DIR/inner.log" 2>&1
    INNER_RC=$?
    if [ "$INNER_RC" -ne 0 ] && [ -s "$MARKER" ] && grep -q 'FAIL: option-change nav' "$SAB_DIR/inner.log"; then
        echo "SABOTAGE PROVEN: stale-after-option wrapper landed and inner gate failed (rc=$INNER_RC)"
        echo "  marker: $(cat "$MARKER")"
        echo "  inner:  $(grep -m1 'FAIL: option-change nav' "$SAB_DIR/inner.log")"
        rm -rf "$SAB_DIR"
        exit 107
    fi
    echo "FAIL: sabotage did not land or inner gate did not fail (rc=$INNER_RC marker=$([ -s "$MARKER" ] && echo yes || echo no))"
    tail -n 25 "$SAB_DIR/inner.log"
    rm -rf "$SAB_DIR"
    exit 1
fi

[ -x "$LILAC" ] || { echo "FAIL: no lilac at '$LILAC'"; exit 2; }
[ -x "$RUNNER" ] || { echo "FAIL: no runner at '$RUNNER'"; exit 2; }
[ -f "$GEN" ] || { echo "FAIL: no fixture generator at '$GEN'"; exit 2; }
command -v "$PY" >/dev/null 2>&1 || { echo "FAIL: no python3"; exit 2; }

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/o3cache.gate.XXXXXX")"
PROJ="$TMP/proj"
WORK="$PROJ/work"
mkdir -p "$PROJ/.git" "$WORK" "$TMP/logs" "$TMP/snaps/cold" "$TMP/snaps/clean" "$TMP/snaps/warm" "$TMP/runs"
trap 'rm -rf "$TMP"' EXIT

# lc <dir> <stdout-file> <stderr-file> <tool-version|-> -- <lilac args...>
lc() {
    local dir="$1" out="$2" err="$3" tv="$4"
    shift 4
    if [ "$tv" = "-" ]; then
        ( cd "$dir" && env LILAC_NAVMESH=1 LILA_CACHE_TRACE=1 "$LILAC" "$@" ) >"$out" 2>"$err"
    else
        ( cd "$dir" && env LILAC_NAVMESH=1 LILA_CACHE_TRACE=1 LILA_CACHE_TOOL_VERSION="$tv" "$LILAC" "$@" ) >"$out" 2>"$err"
    fi
}

sha() { "$PY" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }

cache_manifest() { # <project dir>
    ( cd "$1" && find .lilacache -type f -print0 2>/dev/null | sort -z | xargs -0 -r sha256sum 2>/dev/null | sha256sum | awk '{print $1}' )
}

run_phase() { # <phase>
    local phase="$1"
    local log="$TMP/logs/$phase.log"
    : > "$log"
    rm -f "$WORK/wavfit.txt" "$WORK/mesh.lilamesh" "$WORK/nav.linav" "$WORK/shader.wgsl" "$WORK/game.libyte"
    lc "$WORK" "$WORK/wavfit.txt" "$TMP/logs/$phase.wavfit.err" - wavfit tone.wav || { bad "$phase: wavfit failed"; return 1; }
    cat "$TMP/logs/$phase.wavfit.err" >> "$log"
    lc "$WORK" "$TMP/logs/$phase.gltf.out" "$TMP/logs/$phase.gltf.err" - gltf mesh.gltf -o mesh.lilamesh || { bad "$phase: gltf failed"; return 1; }
    cat "$TMP/logs/$phase.gltf.err" >> "$log"
    lc "$WORK" "$TMP/logs/$phase.nav.out" "$TMP/logs/$phase.nav.err" - nav nav.lilascene --out nav.linav || { bad "$phase: nav failed"; return 1; }
    cat "$TMP/logs/$phase.nav.err" >> "$log"
    lc "$WORK" "$TMP/logs/$phase.wgsl.out" "$TMP/logs/$phase.wgsl.err" - wgsl shader_in.wgsl -o shader.wgsl || { bad "$phase: wgsl failed"; return 1; }
    cat "$TMP/logs/$phase.wgsl.err" >> "$log"
    lc "$WORK" "$TMP/logs/$phase.build.out" "$TMP/logs/$phase.build.err" - build scene.lila -o game.libyte || { bad "$phase: build failed"; return 1; }
    cat "$TMP/logs/$phase.build.err" >> "$log"
    local snap="$TMP/snaps/$phase"
    cp "$WORK/wavfit.txt" "$snap/wavfit.txt"
    cp "$WORK/mesh.lilamesh" "$snap/mesh.lilamesh"
    cp "$WORK/nav.linav" "$snap/nav.linav"
    cp "$WORK/shader.wgsl" "$snap/shader.wgsl"
    cp "$WORK/game.libyte" "$snap/game.libyte"
    local rundir="$TMP/runs/$phase"
    mkdir -p "$rundir"
    cp "$WORK/game.libyte" "$rundir/game.libyte"
    ( cd "$rundir" && timeout 30 "$RUNNER" game.libyte --noauto --no-audio --frames 30 --state-hash >"$rundir/runner.out" 2>"$rundir/runner.err" )
    local rrc=$?
    if [ "$rrc" -ne 0 ]; then
        bad "$phase: runner rc=$rrc: $(tail -n 2 "$rundir/runner.err" | tr '\n' ' ')"
        return 1
    fi
    grep -oE 'state hash: 0x[0-9A-F]+' "$rundir/runner.err" | tail -1 | awk '{print $NF}' > "$snap/state_hash.txt"
    if [ ! -s "$snap/state_hash.txt" ]; then bad "$phase: no state hash line"; return 1; fi
    return 0
}

echo "== 0. fixtures: multi-asset scene (glTF + external bin, nav scene, wav, wgsl, cart)"
"$PY" "$GEN" "$WORK" || { echo "FAIL: fixture generator failed"; exit 1; }
for f in mesh.gltf mesh.bin nav.lilascene tone.wav shader_in.wgsl scene.lila; do
    [ -s "$WORK/$f" ] || { echo "FAIL: missing fixture $f"; exit 1; }
done
ok "fixtures generated in temp project with .git and no .lilacache"

echo "== 1. cold build (empty .lilacache)"
rm -rf "$PROJ/.lilacache"
if [ ! -e "$PROJ/.lilacache" ]; then ok "cold starts with no .lilacache"; else bad "cold: cache exists before cold"; fi
if run_phase cold; then
    if [ -d "$PROJ/.lilacache" ]; then ok "cold created .lilacache under project root"; else bad "cold: no .lilacache under project root"; fi
    for step in wavfit gltf nav wgsl; do
        if grep -q "^\[cache\] miss $step key=" "$TMP/logs/cold.log"; then ok "cold: $step miss"; else bad "cold: no '$step' miss trace"; fi
        if grep -q "^\[cache\] store $step key=" "$TMP/logs/cold.log"; then ok "cold: $step stored"; else bad "cold: no '$step' store trace"; fi
    done
fi

echo "== 2. clean build (wipe .lilacache, fresh compute)"
rm -rf "$PROJ/.lilacache"
if [ ! -e "$PROJ/.lilacache" ]; then ok "clean: cache wiped"; else bad "clean: cache not wiped"; fi
if run_phase clean; then
    for step in wavfit gltf nav wgsl; do
        if grep -q "^\[cache\] miss $step key=" "$TMP/logs/clean.log"; then ok "clean: $step miss"; else bad "clean: no '$step' miss trace"; fi
        if grep -q "^\[cache\] store $step key=" "$TMP/logs/clean.log"; then ok "clean: $step stored"; else bad "clean: no '$step' store trace"; fi
    done
fi

echo "== 3. warm build (cache kept from clean)"
BEFORE_MANIFEST="$(cache_manifest "$PROJ")"
if run_phase warm; then
    for step in wavfit gltf nav wgsl; do
        if grep -q "^\[cache\] hit $step key=" "$TMP/logs/warm.log"; then ok "warm: $step hit"; else bad "warm: no '$step' hit trace"; fi
    done
    if grep -q "^\[cache\] store .* key=" "$TMP/logs/warm.log"; then bad "warm: unexpected cache store during warm phase"; else ok "warm: no store lines (all steps hit)"; fi
    AFTER_MANIFEST="$(cache_manifest "$PROJ")"
    if [ "$BEFORE_MANIFEST" = "$AFTER_MANIFEST" ]; then ok "warm: cache entries unchanged by warm hits"; else bad "warm: cache entries changed by warm hits"; fi
fi

echo "== 4. cold == clean == warm byte identity (every produced file) + state hash"
for f in wavfit.txt mesh.lilamesh nav.linav shader.wgsl game.libyte state_hash.txt; do
    hc="$(sha "$TMP/snaps/cold/$f")"
    hcl="$(sha "$TMP/snaps/clean/$f")"
    hw="$(sha "$TMP/snaps/warm/$f")"
    if [ "$hc" = "$hcl" ] && [ "$hc" = "$hw" ]; then
        ok "byte-identical cold/clean/warm: $f sha256=$hc"
    else
        bad "identity mismatch $f: cold=$hc clean=$hcl warm=$hw"
    fi
done
COLD_HASH="$(cat "$TMP/snaps/cold/state_hash.txt")"
if [ "$COLD_HASH" = "$PIN_STATE_HASH" ]; then
    ok "30-frame state hash $COLD_HASH matches pinned clean hash"
else
    bad "state hash drift: got '$COLD_HASH' pinned '$PIN_STATE_HASH'"
fi

echo "== 5. copy to new path with old mtime still hits (path/mtime not in key)"
COPY="$PROJ/copy"
mkdir -p "$COPY"
cp "$WORK/mesh.gltf" "$WORK/mesh.bin" "$WORK/nav.lilascene" "$WORK/tone.wav" "$WORK/shader_in.wgsl" "$COPY/"
touch -t 200102030405 "$COPY"/* 2>/dev/null || true
lc "$COPY" "$TMP/logs/copy.gltf.out" "$TMP/logs/copy.gltf.err" - gltf mesh.gltf -o mesh.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] hit gltf ' "$TMP/logs/copy.gltf.err" && cmp -s "$COPY/mesh.lilamesh" "$TMP/snaps/cold/mesh.lilamesh"; then
    ok "copy gltf: hit with changed path+mtime, identical .lilamesh"
else
    bad "copy gltf: expected hit + identical output; $(head -n 2 "$TMP/logs/copy.gltf.err" | tr '\n' ' ')"
fi
lc "$COPY" "$TMP/logs/copy.nav.out" "$TMP/logs/copy.nav.err" - nav nav.lilascene --out nav.linav
if [ $? -eq 0 ] && grep -q '^\[cache\] hit nav ' "$TMP/logs/copy.nav.err" && cmp -s "$COPY/nav.linav" "$TMP/snaps/cold/nav.linav"; then
    ok "copy nav: hit with changed path+mtime, identical .linav"
else
    bad "copy nav: expected hit + identical output; $(head -n 2 "$TMP/logs/copy.nav.err" | tr '\n' ' ')"
fi
lc "$COPY" "$TMP/logs/copy.wgsl.out" "$TMP/logs/copy.wgsl.err" - wgsl shader_in.wgsl -o shader.wgsl
if [ $? -eq 0 ] && grep -q '^\[cache\] hit wgsl ' "$TMP/logs/copy.wgsl.err" && cmp -s "$COPY/shader.wgsl" "$TMP/snaps/cold/shader.wgsl"; then
    ok "copy wgsl: hit with changed path+mtime, identical shader copy"
else
    bad "copy wgsl: expected hit + identical output; $(head -n 2 "$TMP/logs/copy.wgsl.err" | tr '\n' ' ')"
fi
lc "$COPY" "$COPY/wavfit.txt" "$TMP/logs/copy.wavfit.err" - wavfit tone.wav
if [ $? -eq 0 ] && grep -q '^\[cache\] hit wavfit ' "$TMP/logs/copy.wavfit.err" && cmp -s "$COPY/wavfit.txt" "$TMP/snaps/cold/wavfit.txt"; then
    ok "copy wavfit: hit with changed path+mtime, identical report"
else
    bad "copy wavfit: expected hit + identical report; $(head -n 2 "$TMP/logs/copy.wavfit.err" | tr '\n' ' ')"
fi
if [ ! -e "$COPY/.lilacache" ] && [ -d "$PROJ/.lilacache" ]; then ok "copy: cache root stayed at project root (ancestor .git)"; else bad "copy: unexpected cache root"; fi

echo "== 6. corrupt / truncated / version-mismatched entries are misses, never errors"
CP="$TMP/corrupt"
mkdir -p "$CP/.git" "$CP/work"
cp "$WORK/mesh.gltf" "$WORK/mesh.bin" "$CP/work/"
lc "$CP/work" "$TMP/logs/cp.init.out" "$TMP/logs/cp.init.err" - gltf mesh.gltf -o mesh.lilamesh
if [ $? -eq 0 ] && cmp -s "$CP/work/mesh.lilamesh" "$TMP/snaps/cold/mesh.lilamesh"; then ok "corrupt fixture: baseline freshly built"; else bad "corrupt fixture: baseline failed"; fi
ENTRY="$(find "$CP/.lilacache/gltf" -name '*.entry' 2>/dev/null | head -1)"
if [ -n "$ENTRY" ] && [ -s "$ENTRY" ]; then ok "corrupt fixture: entry exists"; else bad "corrupt fixture: no entry found"; fi
# truncated entry
"$PY" -c 'import os,sys; os.truncate(sys.argv[1], 17)' "$ENTRY"
lc "$CP/work" "$TMP/logs/cp.trunc.out" "$TMP/logs/cp.trunc.err" - gltf mesh.gltf -o trunc.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] miss-invalid gltf ' "$TMP/logs/cp.trunc.err" && cmp -s "$CP/work/trunc.lilamesh" "$TMP/snaps/cold/mesh.lilamesh"; then
    ok "truncated entry: treated as miss, rc=0, output identical, bad entry replaced"
else
    bad "truncated entry: expected miss-invalid + identical output; $(head -n 3 "$TMP/logs/cp.trunc.err" | tr '\n' ' ')"
fi
lc "$CP/work" "$TMP/logs/cp.rebuilt.out" "$TMP/logs/cp.rebuilt.err" - gltf mesh.gltf -o rebuilt.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] hit gltf ' "$TMP/logs/cp.rebuilt.err" && cmp -s "$CP/work/rebuilt.lilamesh" "$TMP/snaps/cold/mesh.lilamesh"; then
    ok "truncated entry: recomputed entry hits next time"
else
    bad "truncated entry: next run did not hit"
fi
# checksum-flipped entry
"$PY" - "$ENTRY" <<'PY'
import sys
p=sys.argv[1]; b=bytearray(open(p,'rb').read()); b[len(b)//2] ^= 0x5A; open(p,'wb').write(b)
PY
lc "$CP/work" "$TMP/logs/cp.flip.out" "$TMP/logs/cp.flip.err" - gltf mesh.gltf -o flip.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] miss-invalid gltf ' "$TMP/logs/cp.flip.err" && cmp -s "$CP/work/flip.lilamesh" "$TMP/snaps/cold/mesh.lilamesh"; then
    ok "checksum-flipped entry: treated as miss, rc=0, output identical"
else
    bad "checksum-flipped entry: expected miss-invalid + identical output; $(head -n 3 "$TMP/logs/cp.flip.err" | tr '\n' ' ')"
fi
# entry format version mismatch
"$PY" - "$ENTRY" <<'PY'
import sys
p=sys.argv[1]; b=bytearray(open(p,'rb').read()); b[8:12]=(99).to_bytes(4,'little'); open(p,'wb').write(b)
PY
lc "$CP/work" "$TMP/logs/cp.ver.out" "$TMP/logs/cp.ver.err" - gltf mesh.gltf -o verfmt.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] miss-invalid gltf ' "$TMP/logs/cp.ver.err" && cmp -s "$CP/work/verfmt.lilamesh" "$TMP/snaps/cold/mesh.lilamesh"; then
    ok "wrong entry format version: treated as miss, rc=0, output identical"
else
    bad "wrong entry format version: expected miss-invalid + identical output; $(head -n 3 "$TMP/logs/cp.ver.err" | tr '\n' ' ')"
fi

echo "== 7. invalidation: tool version, options, external buffer, --no-cache, --clean-cache"
lc "$WORK" "$TMP/logs/tv1.out" "$TMP/logs/tv1.err" "9.9.9-o3test" gltf mesh.gltf -o tv1.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] miss gltf ' "$TMP/logs/tv1.err" && cmp -s "$WORK/tv1.lilamesh" "$TMP/snaps/cold/mesh.lilamesh"; then
    ok "tool-version change: miss, output identical"
else
    bad "tool-version change: expected miss + identical output; $(head -n 2 "$TMP/logs/tv1.err" | tr '\n' ' ')"
fi
lc "$WORK" "$TMP/logs/tv2.out" "$TMP/logs/tv2.err" "9.9.9-o3test" gltf mesh.gltf -o tv2.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] hit gltf ' "$TMP/logs/tv2.err" && cmp -s "$WORK/tv2.lilamesh" "$TMP/snaps/cold/mesh.lilamesh"; then
    ok "tool-version override entry: second run hits, output identical"
else
    bad "tool-version override entry: expected hit; $(head -n 2 "$TMP/logs/tv2.err" | tr '\n' ' ')"
fi

# option change: nav --cell changes bake output and must miss
cp "$WORK/nav.linav" "$WORK/nav_base.linav"
lc "$WORK" "$TMP/logs/navopt1.out" "$TMP/logs/navopt1.err" - nav nav.lilascene --out nav_opt.linav --cell 0.5
NAV_OPT_OK=0
if [ $? -eq 0 ] && grep -q '^\[cache\] miss nav ' "$TMP/logs/navopt1.err"; then
    if ! cmp -s "$WORK/nav_opt.linav" "$WORK/nav_base.linav"; then NAV_OPT_OK=1; fi
fi
if [ "$NAV_OPT_OK" -eq 1 ]; then
    ok "option-change nav --cell 0.5: miss and different .linav bytes (sha $(sha "$WORK/nav_opt.linav" | cut -c1-12)...)"
else
    bad "option-change nav --cell 0.5: expected miss + different output; $(head -n 2 "$TMP/logs/navopt1.err" | tr '\n' ' ')"
fi
lc "$WORK" "$TMP/logs/navopt2.out" "$TMP/logs/navopt2.err" - nav nav.lilascene --out nav_opt2.linav --cell 0.5
if [ $? -eq 0 ] && grep -q '^\[cache\] hit nav ' "$TMP/logs/navopt2.err" && cmp -s "$WORK/nav_opt2.linav" "$WORK/nav_opt.linav"; then
    ok "option-change nav --cell 0.5: second run hits same option, identical .linav"
else
    bad "option-change nav --cell 0.5: second run did not hit/identical; $(head -n 2 "$TMP/logs/navopt2.err" | tr '\n' ' ')"
fi

# option change: wgsl --name changes the key (and is in error messages)
lc "$WORK" "$TMP/logs/wgslopt.out" "$TMP/logs/wgslopt.err" - wgsl shader_in.wgsl -o shader_alt.wgsl --name alternate_name
if [ $? -eq 0 ] && grep -q '^\[cache\] miss wgsl ' "$TMP/logs/wgslopt.err" && cmp -s "$WORK/shader_alt.wgsl" "$TMP/snaps/cold/shader.wgsl"; then
    ok "option-change wgsl --name: miss, output identical source copy"
else
    bad "option-change wgsl --name: expected miss + identical output; $(head -n 2 "$TMP/logs/wgslopt.err" | tr '\n' ' ')"
fi

# external glTF buffer content change misses and changes the mesh bytes
EXP="$TMP/extproj"
mkdir -p "$EXP/.git" "$EXP/work"
cp "$WORK/mesh.gltf" "$WORK/mesh.bin" "$EXP/work/"
lc "$EXP/work" "$TMP/logs/ext0.out" "$TMP/logs/ext0.err" - gltf mesh.gltf -o base.lilamesh
lc "$EXP/work" "$TMP/logs/ext1.out" "$TMP/logs/ext1.err" - gltf mesh.gltf -o warm.lilamesh
"$PY" - "$EXP/work/mesh.bin" <<'PY'
import struct, sys
p=sys.argv[1]; b=bytearray(open(p,'rb').read()); v=struct.unpack_from('<f', b, 0)[0]; struct.pack_into('<f', b, 0, v + 1.0); open(p,'wb').write(b)
PY
lc "$EXP/work" "$TMP/logs/ext2.out" "$TMP/logs/ext2.err" - gltf mesh.gltf -o changed.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] miss gltf ' "$TMP/logs/ext2.err" && ! cmp -s "$EXP/work/changed.lilamesh" "$EXP/work/base.lilamesh"; then
    ok "external glTF buffer change: miss and changed .lilamesh bytes"
else
    bad "external glTF buffer change: expected miss + changed output; $(head -n 2 "$TMP/logs/ext2.err" | tr '\n' ' ')"
fi
lc "$EXP/work" "$TMP/logs/ext3.out" "$TMP/logs/ext3.err" - gltf mesh.gltf -o changed2.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] hit gltf ' "$TMP/logs/ext3.err" && cmp -s "$EXP/work/changed2.lilamesh" "$EXP/work/changed.lilamesh"; then
    ok "external glTF buffer change: second run hits changed entry"
else
    bad "external glTF buffer change: second run did not hit"
fi

# --no-cache bypass: no trace, no cache mutation, identical output
MANI_BEFORE="$(cache_manifest "$PROJ")"
lc "$WORK" "$TMP/logs/nc1.out" "$TMP/logs/nc1.err" - --no-cache gltf mesh.gltf -o nocache.lilamesh
NC1_OK=0
if [ $? -eq 0 ] && cmp -s "$WORK/nocache.lilamesh" "$TMP/snaps/cold/mesh.lilamesh" && ! grep -q '\[cache\]' "$TMP/logs/nc1.err"; then NC1_OK=1; fi
if [ "$NC1_OK" -eq 1 ]; then ok "--no-cache before verb: bypasses cache, identical output, no trace"; else bad "--no-cache before verb failed: $(head -n 2 "$TMP/logs/nc1.err" | tr '\n' ' ')"; fi
lc "$WORK" "$TMP/logs/nc2.out" "$TMP/logs/nc2.err" - gltf mesh.gltf -o nocache2.lilamesh --no-cache
if [ $? -eq 0 ] && cmp -s "$WORK/nocache2.lilamesh" "$TMP/snaps/cold/mesh.lilamesh" && ! grep -q '\[cache\]' "$TMP/logs/nc2.err"; then
    ok "--no-cache after verb: accepted anywhere, bypasses cache, identical output"
else
    bad "--no-cache after verb failed: $(head -n 2 "$TMP/logs/nc2.err" | tr '\n' ' ')"
fi
MANI_AFTER="$(cache_manifest "$PROJ")"
if [ "$MANI_BEFORE" = "$MANI_AFTER" ]; then ok "--no-cache: cache manifest unchanged"; else bad "--no-cache: cache changed"; fi

# --clean-cache wipes old entries before the command runs
CLP="$TMP/cleanproj"
mkdir -p "$CLP/.git" "$CLP/work"
cp "$WORK/mesh.gltf" "$WORK/mesh.bin" "$WORK/tone.wav" "$CLP/work/"
lc "$CLP/work" "$TMP/logs/cl0.out" "$TMP/logs/cl0.err" - gltf mesh.gltf -o mesh.lilamesh
lc "$CLP/work" "$TMP/logs/cl1.out" "$TMP/logs/cl1.err" - wavfit tone.wav
lc "$CLP/work" "$TMP/logs/cl2.out" "$TMP/logs/cl2.err" - --clean-cache gltf mesh.gltf -o clean.lilamesh
CL_OK=0
if [ $? -eq 0 ] && grep -q '^\[cache\] miss gltf ' "$TMP/logs/cl2.err"; then
    if [ ! -e "$CLP/.lilacache/wavfit" ] && [ -n "$(find "$CLP/.lilacache" -name '*.entry' 2>/dev/null | head -1)" ]; then CL_OK=1; fi
fi
if [ "$CL_OK" -eq 1 ]; then ok "--clean-cache: wiped old steps, current command misses and stores"; else bad "--clean-cache failed: $(head -n 2 "$TMP/logs/cl2.err" | tr '\n' ' ')"; fi
lc "$CLP/work" "$TMP/logs/cl3.out" "$TMP/logs/cl3.err" - gltf mesh.gltf -o clean2.lilamesh
if [ $? -eq 0 ] && grep -q '^\[cache\] hit gltf ' "$TMP/logs/cl3.err" && cmp -s "$CLP/work/clean2.lilamesh" "$CLP/work/mesh.lilamesh"; then
    ok "--clean-cache: entry from clean run hits next time"
else
    bad "--clean-cache: next run did not hit"
fi

if [ -z "${O3_SKIP_BENCH:-}" ]; then
    echo "== 8. per-step timing benchmark (wall clock, noisy; no speedup assertion)"
    "$PY" - "$LILAC" "$GEN" "$TMP/bench" <<'PY'
import os, shutil, statistics, subprocess, sys, time
L, GEN, base = sys.argv[1:4]
proj = os.path.join(base, 'proj')
work = os.path.join(proj, 'work')
os.makedirs(os.path.join(proj, '.git'), exist_ok=True)
os.makedirs(work, exist_ok=True)
subprocess.run([sys.executable, GEN, work], check=True)
env = dict(os.environ, LILAC_NAVMESH='1')
env.pop('LILA_CACHE_TRACE', None)
steps = [
    ('wavfit', ['wavfit', 'tone.wav']),
    ('gltf', ['gltf', 'mesh.gltf', '-o', 'mesh.lilamesh']),
    ('nav', ['nav', 'nav.lilascene', '--out', 'nav.linav']),
    ('wgsl', ['wgsl', 'shader_in.wgsl', '-o', 'shader.wgsl']),
]
N = 7
root = os.path.join(proj, '.lilacache')
for name, args in steps:
    cold, clean = [], []
    for arr in (cold, clean):
        for _ in range(N):
            shutil.rmtree(root, ignore_errors=True)
            t = time.perf_counter()
            p = subprocess.run([L] + args, cwd=work, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            dt = (time.perf_counter() - t) * 1000.0
            if p.returncode != 0:
                raise SystemExit('bench %s failed rc=%d' % (name, p.returncode))
            arr.append(dt)
    shutil.rmtree(root, ignore_errors=True)
    subprocess.run([L] + args, cwd=work, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    warm = []
    for _ in range(N):
        t = time.perf_counter()
        p = subprocess.run([L] + args, cwd=work, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        dt = (time.perf_counter() - t) * 1000.0
        if p.returncode != 0:
            raise SystemExit('bench warm %s failed rc=%d' % (name, p.returncode))
        warm.append(dt)
    med = statistics.median
    print('BENCH step=%s runs=%d cold_median_ms=%.3f clean_median_ms=%.3f warm_median_ms=%.3f delta_warm_minus_cold_ms=%+.3f cold_min_ms=%.3f warm_min_ms=%.3f'
          % (name, N, med(cold), med(clean), med(warm), med(warm) - med(cold), min(cold), min(warm)))
PY
    BRC=$?
    if [ "$BRC" -eq 0 ]; then ok "benchmark completed (wall-clock medians above; noisy, no speedup assertion)"; else bad "benchmark failed rc=$BRC"; fi
fi

echo "RESULT: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]

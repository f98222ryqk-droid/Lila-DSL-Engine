#!/usr/bin/env bash
# B3: particle tilemap/collider bounce-kill in OutArena (PARTICLES + TILEMAP).
#
# A particle falls into the free band y 48..79 px between two solid tile rows
# (bounce.lilatile: row 2 = px 32..47, row 5 = px 80..95). With collision on it
# bounces off the lower row, climbs, bounces off the upper row, and is killed
# on its third hit. With collision off it passes through the solid row.
#
# Contract (AGENTS.md 3.2): the gate without --sabotage exits 0 when every
# check passes; with --sabotage it disables the collision line on purpose,
# proves the break landed in the output, and exits NON-ZERO.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1

# 1. The committed baked grid matches the TOML source.
if "$LILAC" forge tilemap "$ROOT/tests/particles/bounce.toml" -o "$TMP/bounce.lilatile" >"$TMP/bake.log" 2>&1 \
   && cmp -s "$TMP/bounce.lilatile" "$ROOT/tests/particles/bounce.lilatile"; then
  ok "forge tilemap bake equals committed tests/particles/bounce.lilatile"
else bad "bake differs from tests/particles/bounce.lilatile: $(tail -2 "$TMP/bake.log")"; fi

# 2. Compile the bounce cart.
if "$LILAC" build "$ROOT/tests/particles/bounce.lila" -o "$TMP/bounce.libyte" >"$TMP/build.log" 2>&1; then
  ok "compiled bounce cart ($(stat -c '%s' "$TMP/bounce.libyte") B)"
else bad "bounce cart build failed: $(tail -3 "$TMP/build.log")"; fi

# 3. Temp runners from the same source tree (PARTICLES=true, TILEMAP=true).
#    on  : collision active (clean mode only)
#    sab : COLLIDE_ENABLE rewritten to false (sabotage mode, and the hash
#          reference for the clean mode)
mkdir -p "$TMP/rt"; cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const PARTICLES: bool = false;/pub const PARTICLES: bool = true;/; s/pub const TILEMAP: bool = false;/pub const TILEMAP: bool = true;/' "$TMP/rt/engine_config.zig"
if [ "$SAB" -eq 0 ]; then
  if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" ) >"$TMP/on.log" 2>&1; then
    ok "built runner (PARTICLES+TILEMAP on)"
  else bad "on runner build failed: $(tail -3 "$TMP/on.log")"; fi
fi
cp -r "$TMP/rt" "$TMP/sab"
python3 - "$TMP/sab/particles.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "const COLLIDE_ENABLE: bool = true; // PARTICLE_COLLIDE_ENABLE"
new = "const COLLIDE_ENABLE: bool = false; // SABOTAGE_PARTICLE_COLLIDE_OFF_LANDED"
if old not in s:
    raise SystemExit("collide sabotage patch failed: marker line not found")
open(p, "w").write(s.replace(old, new))
PY
if grep -qF 'SABOTAGE_PARTICLE_COLLIDE_OFF_LANDED' "$TMP/sab/particles.zig"; then
  echo "SABOTAGE particle collide-off landed"
  ok "SABOTAGE marker landed in the runtime copy before the build"
else bad "collide sabotage marker missing before run"; fi
if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab.log" 2>&1; then
  ok "built sabotaged (no-collision) runner"
else bad "sabotaged runner build failed: $(tail -3 "$TMP/sab.log")"; fi

# 4. Runs. Frame counts are fixed and deterministic.
run_one(){ # run_one <kind: on|sab> <frames>
  mkdir -p "$TMP/run_$1_$2"
  ( cd "$TMP/run_$1_$2" && "$TMP/runner_$1" "$TMP/bounce.libyte" --noauto --no-audio --frames "$2" --ppm x.ppm --state-hash-abi ) >"$TMP/run_$1_$2/log.txt" 2>&1
}
if [ "$SAB" -eq 0 ]; then
  for f in 6 20 90 110; do run_one on "$f"; done
  run_one sab 20
else
  run_one sab 6
  run_one sab 20
fi

col_py='
import sys
def col(p, x=32):
    b = open(p, "rb").read(); parts = b.split(b"\n", 3); w, h = map(int, parts[1].split()); px = parts[3]
    out = []
    for y in range(h):
        o = (y * w + x) * 3
        if px[o] > 200 and px[o+1] > 200 and px[o+2] > 200: out.append(y)
    return out
def band(ys, lo, hi): return [y for y in ys if lo <= y <= hi]
'

if [ "$SAB" -eq 1 ]; then
  # The no-collision run must pass straight into the solid row.
  python3 - "$TMP/run_sab_6/x.ppm" "$TMP/run_sab_20/x.ppm" <<PY
$col_py
f6, f20 = sys.argv[1], sys.argv[2]
c6, c20 = col(f6), col(f20)
print("SABOTAGE collide-off frame 6 lit rows at x=32:", c6)
print("SABOTAGE collide-off frame 20 lit rows in the free band 48..79:", band(c20, 48, 79))
ok6 = bool(band(c6, 82, 88))
ok20 = not band(c20, 48, 79)
if ok6 and ok20:
    print("SABOTAGE caught: the no-collision particle fell through the solid row and left the band")
    sys.exit(0)
print("SABOTAGE vacuous: the bounce probe still passed with collision off")
sys.exit(1)
PY
  if [ $? -eq 0 ]; then
    echo "SABOTAGE OK: collision-off run fails the bounce probe, the gate exits non-zero"
    exit 1
  fi
  exit 0
fi

# 5. Clean mode: the on run must bounce, climb, and be killed on hit three.
python3 - "$TMP/run_on_6/x.ppm" "$TMP/run_on_20/x.ppm" "$TMP/run_on_90/x.ppm" "$TMP/run_on_110/x.ppm" <<PY
$col_py
f6, f20, f90, f110 = sys.argv[1:5]
c6, c20, c90, c110 = col(f6), col(f20), col(f90), col(f110)
errs = []
b1 = band(c6, 73, 80)
if not b1: errs.append(f"bounce 1 missing at f=6: lit y at x=32 = {c6} (want 73..80)")
else: print(f"PASS: bounce 1: frame 6 lit rows {b1} just above the solid row 80..95")
up = band(c20, 60, 67)
if not up: errs.append(f"particle not climbing after bounce 1 at f=20: lit y = {c20} (want 60..67)")
else: print(f"PASS: climbed to rows {up} at frame 20 (no penetration into the solid band)")
alive = band(c90, 56, 80)
if not alive: errs.append(f"particle died before the third hit: lit y at f=90 = {c90}")
else: print(f"PASS: alive at frame 90, rows {alive}, before the third hit")
dead = band(c110, 48, 79)
if dead: errs.append(f"bounce-kill missing: particle still lit in the free band at f=110: {dead}")
else: print("PASS: bounce-kill: no particle left in the free band at frame 110")
if errs:
    for e in errs: print("FAIL:", e)
    sys.exit(1)
print("PROBE OK: bounce, climb, bounce-kill verified")
PY
[ $? -eq 0 ] && ok "pixel probe: bounce, climb, bounce-kill" || bad "pixel probe failed"

# 6. Hash isolation: collision state lives in OutArena only.
h_of(){ grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$1" | tail -1 | awk '{print $NF}'; }
H_ON="$(h_of "$TMP/run_on_20/log.txt")"
H_SAB="$(h_of "$TMP/run_sab_20/log.txt")"
[ -n "$H_ON" ] && ok "Zig collision-on state hash at frame 20 ($H_ON)" || bad "missing collision-on state hash"
[ -n "$H_ON" ] && [ "$H_ON" = "$H_SAB" ] && ok "bounce path hash equals no-collision path hash at frame 20 ($H_ON)" || bad "bounce path hash '$H_ON' != no-collision path hash '$H_SAB'"

echo "B3 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "B3 OK: particle bounce-kill against the tilemap works and stays out of the hash"
exit 0

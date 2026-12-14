
# ---- 4b. TEETH: break ONE twin's depth compare at a time --------------
echo "== 4b. teeth: the WGSL depth compare, then the Zig one"
cp build/opt_modern/zig.bin "$OUT/zig.clean.bin"
cp build/opt_modern/wgsl.bin "$OUT/wgsl.clean.bin"
cp "$MIXED/generated_renderer.wgsl" "$OUT/wgsl.clean"
cp "$FIXTURE" "$OUT/fixture.clean"
[ "$(grep -c 'if (pd <= d) {' "$MIXED/generated_renderer.wgsl")" = 1 ] || bad "teeth: expected one WGSL depth compare"
sed -i 's/if (pd <= d) {/if (pd <= d + 1.0) {/' "$MIXED/generated_renderer.wgsl"
grep -q 'if (pd <= d + 1.0) {' "$MIXED/generated_renderer.wgsl" || bad "teeth: the WGSL sabotage line is not there"
lnw="$(grep -n 'if (pd <= d + 1.0) {' "$MIXED/generated_renderer.wgsl" | head -1 | cut -d: -f1)"
echo "   SABOTAGE wgsl line $lnw: if (pd <= d + 1.0)  (was if (pd <= d))"
node tools/opt_render_modern_wgsl.mjs > "$OUT/teeth_wgsl.log" 2>&1
rc=$?
dw="$(grep -oE 'diff=[0-9]+' "$OUT/teeth_wgsl.log" | head -1 | cut -d= -f2)"
echo "   WGSL-only break -> parity exit $rc diff=$dw"
[ "$rc" -ne 0 ] || bad "teeth: a WGSL-only depth break was not caught"
( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) > "$OUT/teeth_probe_a.log" 2>&1
grep -q "RG1 arms=box+capsule rays=4096 diffs=0" "$OUT/teeth_probe_a.log" || bad "teeth: the Zig twin moved under a WGSL-only break"
cmp -s build/opt_modern/zig.bin "$OUT/zig.clean.bin" || bad "teeth: zig.bin moved under a WGSL-only break"
echo "   Zig twin under the WGSL break: RG1 diffs=0, zig.bin unchanged"
cp "$OUT/wgsl.clean" "$MIXED/generated_renderer.wgsl"
[ "$(grep -c 'if (pd <= d) lit += 1;' "$FIXTURE")" = 1 ] || bad "teeth: expected one Zig depth compare"
sed -i 's/if (pd <= d) lit += 1;/if (pd <= d + 1.0) lit += 1;/' "$FIXTURE"
grep -q 'if (pd <= d + 1.0) lit += 1;' "$FIXTURE" || bad "teeth: the Zig sabotage line is not there"
lnz="$(grep -n 'if (pd <= d + 1.0) lit += 1;' "$FIXTURE" | head -1 | cut -d: -f1)"
echo "   SABOTAGE zig line $lnz: if (pd <= d + 1.0)  (was if (pd <= d))"
( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) > "$OUT/teeth_probe_z.log" 2>&1
node tools/opt_render_modern_wgsl.mjs > "$OUT/teeth_zig.log" 2>&1
rc=$?
dz="$(grep -oE 'diff=[0-9]+' "$OUT/teeth_zig.log" | head -1 | cut -d= -f2)"
echo "   Zig-only break -> parity exit $rc diff=$dz"
[ "$rc" -ne 0 ] || bad "teeth: a Zig-only depth break was not caught"
cmp -s build/opt_modern/wgsl.bin "$OUT/wgsl.clean.bin" || bad "teeth: wgsl.bin moved under a Zig-only break"
echo "   WGSL twin under the Zig break: wgsl.bin unchanged"
cp "$OUT/fixture.clean" "$FIXTURE"

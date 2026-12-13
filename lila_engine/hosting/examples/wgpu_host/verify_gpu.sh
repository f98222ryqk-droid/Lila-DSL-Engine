#!/usr/bin/env bash
# verify_gpu.sh — the wgpu headless gate (verify.sh leg 7).
#
# Proves the v27 draw-list is consumable by a REAL GPU API, headlessly:
#   1. probe gate      — the analytic fixture (gpu_probe.lila): hand-derived
#                        probe points replicating the CPU oracle's exact
#                        integer algebra; opaque coverage exact, blend values
#                        within the documented floor-vs-blend-round tolerance;
#                        batch/draw-count asserts (6 draws -> 5 batches ->
#                        6 gpu draws: 4 instanced + 2 raw fallback groups
#                        for the mixed-token sprite)
#   2. determinism     — voidrunner 300 frames x 2 passes (fresh engine
#                        inits), identical per-frame readback hashes
#   3. cross-process   — two separate tool invocations, identical hash files
#   4. v29 atlas + PGX (the runtime-textures gate)
#   5. v33 textured-3D — gpu_probe_mesh: the mesh feed (lila_array_* geometry
#                        upload, ATLS-rect UV sampling, DEPTH-tested pass,
#                        oracle fallback for wire/rectless) + 300x2
#                        determinism on the ROTATING-camera fixture (the
#                        textured path under motion — REAL since v34: every
#                        cart load re-installs the atlas; the v33 flow
#                        re-inited without installing, so both passes ran
#                        the all-oracle path — the third vacuity catch) +
#                        mesh_tex 300x2 (animated all-oracle) + cross-process x2
#   6. v34 animated-geometry (the skeletal rung) — gpu_probe_skin: a 2-bone
#                        identity-quat rig walking +16 world/frame; the probe
#                        asserts frame-1 texels, then frame-4 texels ONLY the
#                        moved rig covers AND background where the old pose
#                        was — both directions fail on a frozen geometry
#                        cache (the one bug determinism can never catch:
#                        both passes would freeze identically). mesh_reuploads
#                        discriminates the tracker: exactly 1/frame for the
#                        rig, 0 for the static control. Then 300x2 determinism
#                        on the SAME fixture (textured re-upload under motion,
#                        rotating child from frame 5) + mesh_skin 300x2 (the
#                        2-bone crowd cart, all-oracle) + cross-process x2.
#   7. v35 sun + one cascade (see the fixture cart's header)
#   8. v50 the pack-plane renderer — --probe-pak on the committed
#                        demo/forge_pak/game.lilapak: the rig refresh (the
#                        gate rebuilds bench_default's engine .so — the
#                        staleness guard), the regen-exact pak check, the
#                        dequant + zero-copy-index-upload + depth-tested
#                        render (26 probes: the banked table, the engine-view
#                        f64 walk, and the GPU must all agree), cross-process
#                        hash identity, and the END-TO-END loud refusal (a
#                        tampered pak file exits nonzero, BY NAME).
#   9. v51 the pak's texture + LOD consumer legs — --probe-pak2 on the
#                        committed demo/forge_quilt/game.lilapak: the
#                        manifest's tex binding (the ATLS rect) + the ATL1
#                        page uploaded straight off the borrowed region view
#                        (NEAREST, texel-exact: the quilt's cell centers are
#                        texel centers, the quadrant-boundary cells are the
#                        off-by-one pins), the LOD ladder SELECTED between
#                        (every level's meshlet ranges drawn + coverage-pinned,
#                        the camera-driven err_px rule: near->LOD0 with real
#                        holes, mid->LOD4, far->the full fallback), the
#                        impossible-color scan on all 9 passes, cross-process
#                        hash identity, and the END-TO-END loud refusal (a
#                        tampered ATL1 payload exits nonzero, BY NAME — the
#                        renderer never samples unverified texels).
#  10. v59 the multi-mesh pak leg — --probe-pak3 on the committed
#                        demo/forge_multipak/game.lilapak: ONE glTF file
#                        (THREE meshes: 'lid', 'box', one unnamed — the
#                        selector filtered, mesh_count == 2 pinned) -> TWO
#                        #selected MESH regions -> ONE sealed pak, rendered
#                        BOTH ways: both meshes together DEPTH-TESTED (the
#                        near box wins the center square over the far lid
#                        drawn second; probes with covering-tri ordinals +
#                        the box-region leak scan) and each mesh ALONE
#                        textured (texel-exact through each mesh's own UV
#                        set; the two solo renders pixel-DIFFERENT — the
#                        per-mesh selection's non-vacuity), cross-process
#                        hash identity, and the END-TO-END loud refusal (a
#                        tampered MESH payload exits nonzero, BY NAME).
#  11. v64 the clip-driving leg — --probe-clip on the committed
#                        hosting/examples/wgpu_host/gpu_probe_clip.lila +
#                        gpu_probe_clip.glb (the glb regen-checked by
#                        scripts/gen_v64_fixture_gpuclip.py --check): the
#                        first GPU fixture whose geometry comes through
#                        the FORGE DOOR (a glb-imported rig whose 'swing'
#                        clip — the compiler-landed track arrays — drives
#                        the pose per LANGUAGE.md's documented recipe),
#                        drawn through draw3dit so the v34 content-tracked
#                        re-upload class carries the clip-driven pose end
#                        to end. The probe pins: the landed-track cells
#                        (the shared grid, the EXACT 180-degree quat cells
#                        (0,256,0,0), the parents-first rows, the constant
#                        rest rows), the pose at every exact frame (bind /
#                        mid-span dyadic lerp / the walk's apex / the
#                        180-degree spin — moved-in AND vacated texels in
#                        both directions, the UVs traveling with the verts),
#                        the re-upload discriminator (1/frame while the
#                        clip advances, 0 at the HOLD past the last key —
#                        the content-quiet face), the parent chain (j1's
#                        CONSTANT track riding the root's walk), f10's
#                        hash == f9's (the hold's pixel-level proof), the
#                        cold-cache red line, 300x2 determinism, and
#                        cross-process hash identity.
#
#  12. v75 the MOSAIC analytic-feed leg — --probe-mosaic: the v74 ABI 8
#                        surface consumed END TO END by the GPU. A 12-prim
#                        9-kind host-authored scene (occluder wall, rotated
#                        box + capsule, two overlapping glows, the far
#                        occluded ellipsoid) through lila_mosaic_build;
#                        frame/tiles/bins drive the CSR walk lists; hot/cold/
#                        prep upload packed for llvmpipe's 4-fragment-storage
#                        limit; the WGSL fragment shader is mosaic.zig's own
#                        SCALAR pixel law ported op-for-op (solveQuad/
#                        quadInside/zSlab/solidPick/tracePrim/shadeNormal);
#                        the readback is compared against lila_mosaic_
#                        render_tile — the CPU oracle — over the WHOLE frame
#                        (38400 px): winner id EXACT, zq <= 1 quantum, t /
#                        normals / glow within the MEASURED tolerances
#                        (llvmpipe contracts FMA — the v27 doctrine: coverage
#                        exact, floats documented). Plus the liveness asserts
#                        (the front-to-back skip fires, rejects fire, glow
#                        adds fire, rotated prims win, glow-over-solid and
#                        glow-only pixels both exist, the partial tile column
#                        serves 256 rows), the GPU self-determinism (two
#                        renders byte-identical), the oracle self-
#                        determinism, the hash-blind red line (the engine
#                        chain before == after the whole drive), and the
#                        refusal contract through the host — including the
#                        FOREIGN KIND BYTE the leg found trapping the
#                        pre-v75 bridge (lila.h promised -3 'bad-spec';
#                        fixed at the bridge, pinned by the ABI gate A6b
#                        and mosaic_host.c).
#
# ICD RESOLUTION (the sandbox-proof part): needs a Vulkan ICD.
#   - $VK_ICD_FILENAMES (+ LD_LIBRARY_PATH) if the caller set them
#   - ~/tools/lavapipe (the unprivileged deb extraction this sandbox uses)
#   - system ICDs (/usr/share/vulkan/icd.d, /usr/local/share/...)
#   - NONE -> loud SKIP with the exact install hint (never a silent pass)
#
# Usage: hosting/examples/wgpu_host/verify_gpu.sh [--rebuild]
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
export PATH="$HOME/.cargo/bin:$PATH"

# ---- ICD resolution ---------------------------------------------------------
ICD_DIRS=(
  "$HOME/tools/lavapipe/lvp/usr/share/vulkan/icd.d"
  /usr/share/vulkan/icd.d
  /usr/local/share/vulkan/icd.d
)
# pick_icd PATTERN — first ICD json under any ICD dir matching the glob.
# Match the BASENAME only — the install dir itself contains "/lvp/" so a
# full-path match would hit every ICD in the directory.
pick_icd() {
  for d in "${ICD_DIRS[@]}"; do
    [ -d "$d" ] || continue
    for icd in "$d"/*.json; do
      [ -f "$icd" ] || continue
      case "$(basename "$icd")" in
        $1) echo "$icd"; return 0 ;;
      esac
    done
  done
  return 1
}

FOUND=""
if [ -n "${VK_ICD_FILENAMES:-}" ] && [ -f "${VK_ICD_FILENAMES}" ]; then
  FOUND="$VK_ICD_FILENAMES"
  # trust the caller's LD_LIBRARY_PATH too
else
  # prefer a SOFTWARE ICD (lavaPIPE/swrast — deterministic, headless-proof);
  # fall back to any ICD at all (real machine). No nested-break traps.
  FOUND="$(pick_icd '*lvp*')" || FOUND="$(pick_icd '*lavapipe*')" \
    || FOUND="$(pick_icd '*swrast*')" || FOUND="$(pick_icd '*.json')" || true
fi
if [ -z "$FOUND" ]; then
  echo "GPU gate: SKIP — no Vulkan ICD found."
  echo "  (sandbox: apt-get download mesa-vulkan-drivers && dpkg-deb -x into ~/tools/lavapipe,"
  echo "   then VK_ICD_FILENAMES=$HOME/tools/lavapipe/lvp/usr/share/vulkan/icd.d/lvp_icd.json"
  echo "   LD_LIBRARY_PATH=$HOME/tools/lavapipe/lvp/usr/lib/x86_64-linux-gnu)"
  exit "${GPU_GATE_SKIP_CODE:-3}" # 3 = SKIP (verify.sh treats it as such)
fi
export VK_ICD_FILENAMES="$FOUND"
# the deb layout: <root>/usr/share/vulkan/icd.d/*.json + <root>/usr/lib/.../libvulkan_lvp.so
# three levels up from icd.d is <root>/usr — LD_LIBRARY_PATH points at its lib dir
LVP_DIR="$(cd "$(dirname "$FOUND")/../../.." && pwd)/lib/x86_64-linux-gnu"
if [ -d "$LVP_DIR" ]; then
  export LD_LIBRARY_PATH="$LVP_DIR:${LD_LIBRARY_PATH:-}"
fi
echo "GPU gate: ICD $FOUND"

# ---- build the fixture + the tool -------------------------------------------
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || { echo "GPU gate FAIL: $LILAC missing (run scripts/verify.sh step 1)"; exit 1; }
( cd "$ROOT" && "$LILAC" build hosting/examples/wgpu_host/gpu_probe.lila ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: fixture cart did not compile"; exit 1; }

BIN="$HERE/target/release/lila_wgpu_host"
if [ "${1:-}" = "--rebuild" ] || [ ! -x "$BIN" ]; then
  ( cd "$HERE" && cargo build --release ) >/dev/null 2>&1 \
    || { echo "GPU gate FAIL: cargo build"; exit 1; }
fi

# ---- 1. probe gate -----------------------------------------------------------
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe.libyte --probe ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe.libyte --probe ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: probe"; exit 1; }
echo "  probe gate ok (9/9 probes, both runs)"

# ---- 2. determinism (in-process) ---------------------------------------------
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/voidrunner.libyte --determinism --frames "${GPU_FRAMES:-300}" ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: determinism (see above)"; exit 1; }
echo "  determinism ok (${GPU_FRAMES:-300} frames x 2 passes)"

# ---- 3. cross-process determinism -------------------------------------------
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/voidrunner.libyte --determinism --frames 60 \
    --hashes-out "$HERE/target/hashes_a.txt" ) >/dev/null 2>&1
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/voidrunner.libyte --determinism --frames 60 \
    --hashes-out "$HERE/target/hashes_b.txt" ) >/dev/null 2>&1
cmp -s "$HERE/target/hashes_a.txt" "$HERE/target/hashes_b.txt" \
  || { echo "GPU gate FAIL: cross-process hashes differ"; exit 1; }
echo "  cross-process determinism ok"

# ---- 4. v29 atlas + PGX (the runtime-textures gate) -------------------------
# forge the fixture fresh (the committed sidecar + PPMs are deterministic),
# then the probe asserts: ATLS rects installed through the ENGINE's mapping
# ABI (values checked), PGX quads built from PGX1, textured sampling == the
# SOURCE texels, flat path untouched, and the hash red line (installs are
# inert; a fresh load clears the plane).
( cd "$ROOT" && "$LILAC" forge hosting/examples/wgpu_host/gpu_probe_tex.lila \
    --assets hosting/examples/wgpu_host/gpu_probe_tex.lilaforge \
    -o hosting/examples/wgpu_host ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: fixture forge"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_tex.libyte \
    --probe-atlas --atlas hosting/examples/wgpu_host/game.forgepack ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_tex.libyte \
    --probe-atlas --atlas hosting/examples/wgpu_host/game.forgepack ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: atlas probe"; exit 1; }
echo "  atlas+pgx probe ok (11/11 probes, both runs)"

# ---- 5. v33: the textured-3D mesh gate --------------------------------------
# forge the mesh fixture fresh, then the probe asserts: the array ABI
# (cells/ptr + the v32.1 raw-u32 doctrine), the mesh feed NON-VACUITY
# (mesh_count=4 — the lesson that caught the v32 demo cart), texel probes
# through the ATLS rect, the per-pixel DEPTH occlusion proof, the oracle
# fallback (flat depthShade + wire bands), and the hash red line. Then
# determinism: the rotating-camera fixture (textured path under motion)
# and mesh_tex (the animated all-oracle path) 300x2 each, cross-process x2.
( cd "$ROOT" && "$LILAC" forge hosting/examples/wgpu_host/gpu_probe_mesh.lila \
    --assets hosting/examples/wgpu_host/gpu_probe_mesh.lilaforge \
    -o hosting/examples/wgpu_host ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: mesh fixture forge"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_mesh.libyte \
    --probe-mesh --atlas hosting/examples/wgpu_host/game.forgepack ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_mesh.libyte \
    --probe-mesh --atlas hosting/examples/wgpu_host/game.forgepack ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: mesh probe"; exit 1; }
echo "  textured-3D probe ok (11/11 probes, both runs)"

( cd "$ROOT" && "$LILAC" build demo/mesh_tex.lila ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: mesh_tex build"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_mesh.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames "${GPU_FRAMES:-300}" ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: mesh determinism (textured, rotating camera)"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/mesh_tex.libyte --determinism --frames "${GPU_FRAMES:-300}" ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: mesh determinism (mesh_tex, oracle path)"; exit 1; }
echo "  mesh determinism ok (textured rotating + mesh_tex oracle, ${GPU_FRAMES:-300} frames x 2 passes each)"

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_mesh.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames 60 --hashes-out "$HERE/target/mesh_hashes_a.txt" ) >/dev/null 2>&1
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_mesh.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames 60 --hashes-out "$HERE/target/mesh_hashes_b.txt" ) >/dev/null 2>&1
cmp -s "$HERE/target/mesh_hashes_a.txt" "$HERE/target/mesh_hashes_b.txt" \
  || { echo "GPU gate FAIL: mesh cross-process hashes differ"; exit 1; }
echo "  mesh cross-process determinism ok"

# ---- 6. v34: the animated-geometry (skeletal) gate -------------------------
# forge the skin fixture fresh (same tex8.ppm carrier), then the probe
# asserts the STALENESS catch in both directions (moved-region + vacated-
# region texels), the re-upload discriminator (exactly 1/frame — the rig,
# never the static control), the engine-side pose proof (rig_v moved in the
# live arrays), and the cold-cache red line. Determinism: the same fixture
# 300x2 (textured re-upload under motion — the rotating child) and the
# mesh_skin crowd cart 300x2 (all-oracle), cross-process x2.
( cd "$ROOT" && "$LILAC" forge hosting/examples/wgpu_host/gpu_probe_skin.lila \
    --assets hosting/examples/wgpu_host/gpu_probe_skin.lilaforge \
    -o hosting/examples/wgpu_host ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: skin fixture forge"; exit 1; }
( cd "$ROOT" && "$LILAC" build hosting/examples/wgpu_host/gpu_probe_skin.lila ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: skin fixture build"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_skin.libyte \
    --probe-skin --atlas hosting/examples/wgpu_host/game.forgepack ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_skin.libyte \
    --probe-skin --atlas hosting/examples/wgpu_host/game.forgepack ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: skin probe"; exit 1; }
echo "  animated-geometry probe ok (12/12 probes, both runs — the staleness catch)"

( cd "$ROOT" && "$LILAC" build demo/mesh_skin.lila ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: mesh_skin build"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_skin.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames "${GPU_FRAMES:-300}" ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: skin determinism (textured re-upload under motion)"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/mesh_skin.libyte --determinism --frames "${GPU_FRAMES:-300}" ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: skin determinism (mesh_skin, oracle path)"; exit 1; }
echo "  skin determinism ok (textured re-upload + mesh_skin oracle, ${GPU_FRAMES:-300} frames x 2 passes each)"

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_skin.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames 60 --hashes-out "$HERE/target/skin_hashes_a.txt" ) >/dev/null 2>&1
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_skin.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames 60 --hashes-out "$HERE/target/skin_hashes_b.txt" ) >/dev/null 2>&1
cmp -s "$HERE/target/skin_hashes_a.txt" "$HERE/target/skin_hashes_b.txt" \
  || { echo "GPU gate FAIL: skin cross-process hashes differ"; exit 1; }
echo "  skin cross-process determinism ok"

# ---- 7. v35: the one-cascade sun+shadow gate --------------------------------
# forge the fixture fresh, then the probe asserts: the knob through the ABI
# (the oracle control renders the ENGINE's integer flat Lambert — if
# lila_set_light3d never took, it depthShades and S6 fails), the wall
# lit/shadow per-channel, the offset discriminator (a z-less light basis
# fails), the moved+vacated shadow bands at f6 (a frozen map fails both),
# and the shadow_updates discriminator (1 initial, 0 static, 0 through the
# camera spin, 1 at the slide). Determinism: the fixture 300x2 under light
# + mesh_tex (all-oracle) under the knob + cross-process x2.
( cd "$ROOT" && "$LILAC" forge hosting/examples/wgpu_host/gpu_probe_shadow.lila \
    --assets hosting/examples/wgpu_host/gpu_probe_shadow.lilaforge \
    -o hosting/examples/wgpu_host ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: shadow fixture forge"; exit 1; }
( cd "$ROOT" && "$LILAC" build hosting/examples/wgpu_host/gpu_probe_shadow.lila ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: shadow fixture build"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_shadow.libyte \
    --probe-shadow --atlas hosting/examples/wgpu_host/game.forgepack ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_shadow.libyte \
    --probe-shadow --atlas hosting/examples/wgpu_host/game.forgepack ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: shadow probe"; exit 1; }
echo "  sun+cascade probe ok (10 pixel probes + feed asserts, both runs)"

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_shadow.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --light3d --determinism --frames "${GPU_FRAMES:-300}" ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: shadow determinism (spin + the one slide, under light)"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/mesh_tex.libyte --light3d --determinism --frames "${GPU_FRAMES:-300}" ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: mesh_tex determinism under the light knob"; exit 1; }
echo "  shadow determinism ok (the fixture + mesh_tex under light, ${GPU_FRAMES:-300} frames x 2 passes each)"

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_shadow.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --light3d --determinism --frames 60 --hashes-out "$HERE/target/shadow_hashes_a.txt" ) >/dev/null 2>&1
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_shadow.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --light3d --determinism --frames 60 --hashes-out "$HERE/target/shadow_hashes_b.txt" ) >/dev/null 2>&1
cmp -s "$HERE/target/shadow_hashes_a.txt" "$HERE/target/shadow_hashes_b.txt" \
  || { echo "GPU gate FAIL: shadow cross-process hashes differ"; exit 1; }
echo "  shadow cross-process determinism ok"

# ---- 8. v50: the pack-plane renderer gate (the pak's FIRST renderer) ----
# THE RIG REFRESH FIRST (the staleness guard): this leg needs the CURRENT
# engine — the lila_pak_* surface is v49+. A stale rig .so dies loudly at
# dlopen ("missing export lila_pak_load"), which is exactly the tripwire:
# the GPU gate had been driving a v35-era engine since v35 (committed .so,
# no gate ever rebuilt it — found while landing this leg; the trio is
# recommitted battery-built this rung, and this line keeps it honest).
( cd "$ROOT" && ZIG="${ZIG:-$HOME/.local/zig/zig}" \
    bash scripts/build_engine.sh --so runtime/bench_default default ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: bench_default .so rebuild (the rig refresh)"; exit 1; }

# the committed pak is regen-exact (the v49 discipline — this leg consumes
# the committed bytes, so the bytes must be the forge's)
( cd "$ROOT" && python3 scripts/gen_v49_fixture_pak.py --check ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: gen_v49_fixture_pak --check (the committed pak drifted)"; exit 1; }

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_pak/pak_demo.libyte \
    --probe-pak --pak demo/forge_pak/game.lilapak ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_pak/pak_demo.libyte \
    --probe-pak --pak demo/forge_pak/game.lilapak ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: pak probe"; exit 1; }
echo "  pak render ok (26 probes: 9 indexed coverage/depth + 17 ladder color/walk, both runs)"

# cross-process determinism: the frame-hash lines must match exactly
PAK_H1="$( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_pak/pak_demo.libyte \
    --probe-pak --pak demo/forge_pak/game.lilapak 2>/dev/null | grep -o 'frame hash [0-9a-f]*' )"
PAK_H2="$( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_pak/pak_demo.libyte \
    --probe-pak --pak demo/forge_pak/game.lilapak 2>/dev/null | grep -o 'frame hash [0-9a-f]*' )"
[ -n "$PAK_H1" ] && [ "$PAK_H1" = "$PAK_H2" ] \
  || { echo "GPU gate FAIL: pak cross-process hash ($PAK_H1 vs $PAK_H2)"; exit 1; }

# THE LOUD REFUSAL, END TO END: a tampered pak file => the PROCESS exits
# nonzero with the NAMED code — the renderer never renders unverified bytes
TMP_PAK="$(mktemp /tmp/lila_pak_tampered.XXXXXX)"
cp "$ROOT/demo/forge_pak/game.lilapak" "$TMP_PAK"
printf '\x5a' | dd of="$TMP_PAK" bs=1 seek=54296 conv=notrunc 2>/dev/null
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_pak/pak_demo.libyte \
    --probe-pak --pak "$TMP_PAK" ) >/dev/null 2>/tmp/pak_refusal.log
PAK_RC=$?
if [ "$PAK_RC" -eq 0 ] || ! grep -q "region digest mismatch" /tmp/pak_refusal.log; then
  rm -f "$TMP_PAK"
  echo "GPU gate FAIL: tampered pak did not refuse loudly (rc=$PAK_RC)"
  exit 1
fi
rm -f "$TMP_PAK"
echo "  pak cross-process + refusal ok ($PAK_H1; a tampered pak exits loud, by name)"

# ---- 9. v51: the pak's texture + LOD consumer legs (the quilt) ----
# the committed quilt pak is regen-exact (the v51 discipline — this leg
# consumes the committed bytes, so the bytes must be the forge's)
( cd "$ROOT" && python3 scripts/gen_v51_fixture_pak.py --check ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: gen_v51_fixture_pak --check (the committed quilt pak drifted)"; exit 1; }

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_quilt/quilt.libyte \
    --probe-pak2 --pak demo/forge_quilt/game.lilapak ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_quilt/quilt.libyte \
    --probe-pak2 --pak demo/forge_quilt/game.lilapak ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: pak2 probe"; exit 1; }
echo "  pak2 textured+LOD render ok (50 probes: 15 texel-exact textured + 23 per-level LOD coverage + 12 selection, the scan clean on all 9 passes, both runs)"

# cross-process determinism: the combined frame-hash line must match exactly
PAK2_H1="$( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_quilt/quilt.libyte \
    --probe-pak2 --pak demo/forge_quilt/game.lilapak 2>/dev/null | grep -o 'frame hash [0-9a-f]*' )"
PAK2_H2="$( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_quilt/quilt.libyte \
    --probe-pak2 --pak demo/forge_quilt/game.lilapak 2>/dev/null | grep -o 'frame hash [0-9a-f]*' )"
[ -n "$PAK2_H1" ] && [ "$PAK2_H1" = "$PAK2_H2" ] \
  || { echo "GPU gate FAIL: pak2 cross-process hash ($PAK2_H1 vs $PAK2_H2)"; exit 1; }

# THE LOUD REFUSAL, END TO END: a tampered ATL1 payload => the PROCESS
# exits nonzero with the NAMED code — the renderer never samples
# unverified texels. The flipped byte (file offset 2300 = ATL1 region
# offset 2048 + 252) lands in the page's PADDING row — the region digest
# fires before any texel could be read, which is exactly the claim.
TMP_PAK2="$(mktemp /tmp/lila_quilt_tampered.XXXXXX)"
cp "$ROOT/demo/forge_quilt/game.lilapak" "$TMP_PAK2"
printf '\x5a' | dd of="$TMP_PAK2" bs=1 seek=2300 conv=notrunc 2>/dev/null
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_quilt/quilt.libyte \
    --probe-pak2 --pak "$TMP_PAK2" ) >/dev/null 2>/tmp/pak2_refusal.log
PAK2_RC=$?
if [ "$PAK2_RC" -eq 0 ] || ! grep -q "region digest mismatch" /tmp/pak2_refusal.log; then
  rm -f "$TMP_PAK2"
  echo "GPU gate FAIL: tampered quilt pak did not refuse loudly (rc=$PAK2_RC)"
  exit 1
fi
rm -f "$TMP_PAK2"
echo "  pak2 cross-process + refusal ok ($PAK2_H1; a tampered ATL1 payload exits loud, by name)"

# ---- 10. v59: the multi-mesh pak gate (ONE file -> TWO selected meshes) ----
# the committed crate pak is regen-exact (the v59 discipline — this leg
# consumes the committed bytes, so the bytes must be the forge's)
( cd "$ROOT" && python3 scripts/gen_v59_fixture_multipak.py --check ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: gen_v59_fixture_multipak --check (the committed crate pak drifted)"; exit 1; }

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_multipak/multipak.libyte \
    --probe-pak3 --pak demo/forge_multipak/game.lilapak ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_multipak/multipak.libyte \
    --probe-pak3 --pak demo/forge_multipak/game.lilapak ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: pak3 probe"; exit 1; }
echo "  pak3 multi-mesh render ok (13 depth probes with covering-tri ordinals + 12+10 texel-exact per-mesh probes, the selection's non-vacuity, both runs)"

# cross-process determinism: the combined three-pass frame-hash line must match
PAK3_H1="$( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_multipak/multipak.libyte \
    --probe-pak3 --pak demo/forge_multipak/game.lilapak 2>/dev/null | grep -o 'frame hash [0-9a-f]*' )"
PAK3_H2="$( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_multipak/multipak.libyte \
    --probe-pak3 --pak demo/forge_multipak/game.lilapak 2>/dev/null | grep -o 'frame hash [0-9a-f]*' )"
[ -n "$PAK3_H1" ] && [ "$PAK3_H1" = "$PAK3_H2" ] \
  || { echo "GPU gate FAIL: pak3 cross-process hash ($PAK3_H1 vs $PAK3_H2)"; exit 1; }

# THE LOUD REFUSAL, END TO END: a tampered MESH payload => the PROCESS
# exits nonzero with the NAMED code — the renderer never draws unverified
# bytes (region 8 = the Lid's MESH; offset +200, deep in the payload)
TMP_PAK3="$(mktemp /tmp/lila_crate_tampered.XXXXXX)"
cp "$ROOT/demo/forge_multipak/game.lilapak" "$TMP_PAK3"
TOFF3="$(python3 - "$TMP_PAK3" <<'PYEOF'
import struct, sys
d = open(sys.argv[1], "rb").read()
off = struct.unpack_from("<I", d, 48 + 8 * 48 + 8)[0]
print(off + 200)
PYEOF
)"
printf '\x5a' | dd of="$TMP_PAK3" bs=1 seek="$TOFF3" conv=notrunc 2>/dev/null
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart demo/forge_multipak/multipak.libyte \
    --probe-pak3 --pak "$TMP_PAK3" ) >/dev/null 2>/tmp/pak3_refusal.log
PAK3_RC=$?
if [ "$PAK3_RC" -eq 0 ] || ! grep -q "region digest mismatch" /tmp/pak3_refusal.log; then
  rm -f "$TMP_PAK3"
  echo "GPU gate FAIL: tampered crate pak did not refuse loudly (rc=$PAK3_RC)"
  exit 1
fi
rm -f "$TMP_PAK3"
echo "  pak3 cross-process + refusal ok ($PAK3_H1; a tampered MESH payload exits loud, by name)"

# ---- 11. v64: the clip-driving gate ----------------------------------------
# The first GPU fixture whose geometry comes through the FORGE DOOR: the
# glb regen check (the committed binary fixture is regenerable byte-exact),
# then forge + build FRESH from inside the fixture dir (the mesh import
# resolves the glb from the CWD — the v48 build convention), then the probe
# x2 (the landed-track integrity, the exact-frame pose pins through the
# walk and the 180-degree spin — moved-in AND vacated, both directions —
# the re-upload discriminator incl. the HOLD going quiet, the parent-chain
# proof, the hold/red-line hash identities), 300x2 determinism (the clip
# advancing f1-f9 then the held tail), and cross-process x2.
( cd "$ROOT" && python3 scripts/gen_v64_fixture_gpuclip.py --check ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: clip fixture glb regen"; exit 1; }
echo "  clip fixture glb regen ok (gen_v64 --check: byte-exact)"
( cd "$HERE" && "$LILAC" forge gpu_probe_clip.lila \
    --assets gpu_probe_clip.lilaforge -o . ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: clip fixture forge"; exit 1; }
( cd "$HERE" && "$LILAC" build gpu_probe_clip.lila ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: clip fixture build"; exit 1; }
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_clip.libyte \
    --probe-clip --atlas hosting/examples/wgpu_host/game.forgepack ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_clip.libyte \
    --probe-clip --atlas hosting/examples/wgpu_host/game.forgepack ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: clip probe"; exit 1; }
echo "  clip-driving probe ok (18 pixel probes + the landed-track integrity, both runs)"

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_clip.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames "${GPU_FRAMES:-300}" ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: clip determinism (the clip-driven re-upload under motion)"; exit 1; }
echo "  clip determinism ok (the clip-driven pose + the held tail, ${GPU_FRAMES:-300} frames x 2 passes)"

( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_clip.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames 60 --hashes-out "$HERE/target/clip_hashes_a.txt" ) >/dev/null 2>&1
( cd "$ROOT" && "$BIN" --engine runtime/bench_default \
    --cart hosting/examples/wgpu_host/gpu_probe_clip.libyte \
    --atlas hosting/examples/wgpu_host/game.forgepack \
    --determinism --frames 60 --hashes-out "$HERE/target/clip_hashes_b.txt" ) >/dev/null 2>&1
cmp -s "$HERE/target/clip_hashes_a.txt" "$HERE/target/clip_hashes_b.txt" \
  || { echo "GPU gate FAIL: clip cross-process hashes differ"; exit 1; }
echo "  clip cross-process determinism ok"

# 12. v75: the MOSAIC analytic feed (the ABI 8 surface, consumed)
( cd "$ROOT" && "$BIN" --engine runtime/bench_default --probe-mosaic ) 2>&1 | sed 's/^/  /'
( cd "$ROOT" && "$BIN" --engine runtime/bench_default --probe-mosaic ) >/dev/null 2>&1 \
  || { echo "GPU gate FAIL: mosaic probe"; exit 1; }
echo "  mosaic analytic-feed probe ok (full-frame oracle parity: id exact, floats in the documented tolerance, both runs)"

echo "VERDICT: GPU PASS (wgpu headless: probe + determinism + cross-process + atlas + textured-3D mesh + animated-geometry skin + the clip-driving leg + sun-cascade shadow + pack-plane render + pak textured/LOD legs + the multi-mesh pak leg + the MOSAIC analytic-feed leg)"

//! lila_wgpu_host — MOSAIC'S NATIVE GPU HOST (named v66), and the v33
//! textured-3D pipeline (the P25 ladder's second rung; v28 was the sprite
//! bootstrap, v29 the atlas). v66 doctrine: GPU-only — the minimum target
//! is integrated graphics, and with the CPU rasterizer retired this host
//! (with the WebGL host and the Unity/Unreal bridges) IS the renderer.
//!
//! THE CLAIM THIS TOOL PROVES (audit §9.2 / §9.1 doctrine):
//!   The v27 draw-list is not a paper API — a REAL GPU API consumes it.
//!   dlopen the engine trio, init a cartridge, tick frames, and render the
//!   frame's sprite draws as ONE INSTANCED DRAW PER BATCH:
//!
//!     * sprite vert tables upload ONCE per cart (the "static geometry"
//!       half of the upload contract — 14B local-space verts repacked to
//!       24B GPU rows; the hashed engine bytes are never touched);
//!     * per frame the host uploads only the 20B instances (repacked to a
//!       24B aligned GPU stride) — versus the raw stream's nv*14B;
//!     * the vertex shader expands each instance with the EXACT Q24.8
//!       oracle algebra in f32 (floor semantics preserved; sin/cos from
//!       the 12-bit brad angle — the engine's Q8 LUTs are a rounding of
//!       the same function, content-equal per §9.1, and EXACT-integer at
//!       rot=0 so the analytic gate is byte-tight on opaque probes);
//!     * MIXED-TOKEN sprites (#boss/#powbox shapes: flat body + additive
//!       core) cannot take the batch pipeline honestly — their batch
//!       token is first-vert-only per the lila.h contract — so those
//!       instances go through lila_drawlist_expand (the stream-authoritative
//!       oracle) and draw as pre-transformed triangles. Two pipelines,
//!       one honest contract.
//!
//! v33 — THE TEXTURED-3D PASS (the v32 mesh feed consumed):
//!   * mesh geometry uploads through the v32 lila_array_* ABI (verts Q24.8
//!     + uvs 0..65535 + indices), lazily per (v,uv,i) triple, deriving nv/ni
//!     EXACTLY the way expandMeshInstance does (capacity-based) so the
//!     record's lossless-encoding contract holds from the host chair too;
//!   * per frame the 48B mesh instances repack to 64B GPU rows (model
//!     transform + the baked camera state + the atlas rect resolved
//!     through lila_texture_rect at feed time — live-correct);
//!   * vs_mesh expands each instance with the EXACT draw3dit oracle
//!     algebra in f32 (mul256 floors, divF truncs, the analytic 12-bit
//!     brad trig — content-equal per §9.1, EXACT-integer at yaw=pitch=0,
//!     which is what the probe cart pins);
//!   * the mesh pass is DEPTH-TESTED (Depth24Plus, nearer wins — the
//!     engine's zbuf3d knob doctrine, proven per-pixel by the probe's
//!     near/far overlap); sprites render first without depth, meshes
//!     second against their own depth buffer (the composition choice is
//!     documented: the stream's sprite/mesh interleaving is preserved
//!     only by the oracle path);
//!   * instances that cannot take the textured path honestly — wireframe
//!     (alpha 0) draws, textures with no installed rect, geometry that
//!     failed upload — fall back to lila_drawlist_mesh_expand and draw as
//!     pre-transformed triangles (depth-test Always, write OFF: the
//!     oracle already painter-sorted them; the v28 mixed-token doctrine
//!     applied to meshes).
//!
//! v34 — ANIMATED GEOMETRY (the skeletal rung): the v32 record contract is
//! SAME-FRAME-LIVE — the arrays are game-writable, and a v12 skinv rig
//! (quat_aa/m4qt/m4mul/skinv) re-poses `verts` every frame — so the v33
//! "uploads ONCE per cart" cache was only honest for STATIC geometry: a
//! rigged cart would render FROZEN AT ITS FIRST POSE on the GPU while the
//! CPU raster animated. The fix is content-tracked re-upload in the host
//! chair: at feed time the geometry rows rebuild from the LIVE arrays and
//! memcmp against the last-uploaded snapshot — equal rows reuse the range
//! (static geometry: the v33 behavior, zero extra GPU traffic), changed
//! rows re-upload over the SAME range (capacities are comptime, so a
//! key's nv/ni never move). No engine ABI, no dirty bits, no hash
//! collisions — the compare is over the exact bytes that would upload.
//! A cart re-init clears the cache (array ids are reused across carts).
//! The staleness gate: gpu_probe_skin.lila walks a 2-bone identity-quat
//! rig +16 world units/frame; the probe asserts frame-1 texels, then
//! frame-4 texels in the region ONLY the moved rig covers AND background
//! where the old pose was — both directions fail on a frozen cache, which
//! is the one bug a determinism run can NEVER catch (both passes would
//! freeze identically). mesh_reuploads counts the discriminator: exactly
//! 1/frame (the rig) — 0 means the tracker never fired, 2 means it
//! over-fires on the static control quad.
//!
//! v64 — THE CLIP-DRIVING LEG (the queue's named head after v63): every
//! standing GPU mesh fixture fed HAND-AUTHORED arrays — the compiler-landed
//! clip arrays (the v47 rig + the v48/v60 tracks) had NO GPU consumer
//! (draw3di emits stream bytes only; the v32 feed carries draw3dit calls
//! exclusively). gpu_probe_clip closes the gap: a glb-imported rig whose
//! "swing" clip (shared grid + TRS tracks) poses the mesh per LANGUAGE.md's
//! documented recipe, drawn through draw3dit so the v34 content-tracked
//! re-upload class carries the clip-driven pose end to end. The probe pins
//! the landed-track cells (the shared grid, the EXACT 180-degree quat
//! cells (0,256,0,0), the parents-first rows), the pose at every exact
//! frame (bind / mid-span lerp / key apex / the 180-degree spin — moved-in
//! AND vacated texels in both directions, the UVs traveling with the
//! verts), the re-upload discriminator (1/frame while the clip advances,
//! 0 at the HOLD past the last key — the content-quiet face), the parent
//! chain (j1's CONSTANT track riding the root's walk), f10's hash == f9's
//! (the hold's pixel-level proof), and the cold-cache red line.
//!
//! WHAT THIS TOOL DOES NOT CLAIM (v33 additions):
//!   * depth is view-forward (fwd) linear in [0,1] over 512 units with
//!     w=1 — EXACT for constant-depth faces (the probe's case) and
//!     order-correct for separated geometry; tri-tri interpenetration
//!     resolves differently than a true perspective z (documented);
//!   * the near-clip band [0, PROJ_NEAR) is hardware-clipped at the view
//!     plane, not the engine's PROJ_NEAR=64 — probes avoid straddling
//!     tris; determinism covers them (hash-identity only);
//!   * a batch containing ANY wire/rectless instance goes wholly to the
//!     oracle path (conservative, honest: an instanced draw cannot skip
//!     single instances); the stream remains the renderer of record.
//!
//! WHAT THIS TOOL DOES NOT CLAIM:
//!   * pixel identity with the CPU raster — the raster is the renderer of
//!     record; the starfield, checker background and postprocess are
//!     raster service layers, NOT draw-list content, and additive /
//!     alpha-blend pixels differ by floor-vs-blend-unit rounding (the
//!     probe gate documents the exact tolerance per probe);
//!   * within-batch instance ORDER on the GPU — an instanced draw makes
//!     no ordering guarantee between instances; the draw-list keeps draw
//!     order within a batch for hosts that need it (the stream), and
//!     same-sprite self-overlap is the documented §9.1 caveat.
//!
//! MODES
//!   --probe        : the analytic gate (gpu_probe.lila): ~10 hand-derived
//!                    probe points, opaque probes EXACT, blend probes within
//!                    the documented tolerance, batch/draw-count asserts.
//!   --determinism  : N frames, hash every GPU readback; runs the whole
//!                    flow TWICE (fresh engine init + fresh buffers) and
//!                    requires identical hash sequences.
//!   --stats        : prints draws -> batches, upload bytes vs raw stream.
//!   --dump-ppm F   : writes the last frame as a binary PPM (eyeball path).
//!   --probe-atlas  : the v29 atlas/PGX gate (gpu_probe_tex.lila).
//!   --probe-mesh   : the v33 textured-3D gate (gpu_probe_mesh.lila):
//!                    texel probes through the mesh pipeline, the depth
//!                    occlusion proof, the oracle fallback (flat shade +
//!                    wire bands), and the mesh feed count asserts.
//!   --probe-skin  : the v34 animated-geometry gate (gpu_probe_skin.lila):
//!                   (see the v34 paragraph above — the staleness catch in
//!                   both directions, the re-upload discriminator, the
//!                   cold-cache red line).
//!   --probe-clip  : the v64 clip-driving gate (gpu_probe_clip.lila +
//!                   gpu_probe_clip.glb — the glb-imported rig whose
//!                   "swing" clip drives the pose): the landed-track
//!                   integrity, the exact-frame pose pins through the
//!                   walk and the 180-degree spin, the re-upload
//!                   discriminator incl. the HOLD going quiet, the
//!                   parent-chain proof, and the hold/red-line hash
//!                   identities.
//!   --probe-mosaic : the v75 MOSAIC analytic-feed gate (ABI 8 consumed
//!                    end to end): a 12-prim 9-kind scene through
//!                    lila_mosaic_build/frame/tiles/bins, hot/cold/prep
//!                    uploaded, the WGSL port of the engine's own scalar
//!                    pixel law renders the frame, the readback is
//!                    compared against lila_mosaic_render_tile over the
//!                    WHOLE frame (winner id EXACT; zq/t/normals/glow
//!                    within the MEASURED tolerances — llvmpipe contracts
//!                    FMA), the liveness asserts (skip/reject/glow/rotated
//!                    all fire), the refusal contract through the host,
//!                    and the hash-blind red line.
//!   --probe-pak    : the v50 pack-plane renderer gate (the committed
//!                    demo/forge_pak/game.lilapak through lila_pak_*):
//!                    the dequant recipe walked, both meshes uploaded
//!                    (indices straight off the borrowed views) and
//!                    rendered depth-tested on a dedicated 512x512
//!                    target, the three-way probe pin (file-derived
//!                    banked table == engine-view f64 walk == GPU
//!                    pixels, covering-tri ordinals included), the
//!                    impossible-color full-image scan, and the loud-
//!                    consumer red lines (-27/-8 by name, nothing
//!                    installed on failure, cart-load clears, reload
//!                    re-renders bit-identical).
//!
//! ENVIRONMENT: needs a Vulkan ICD. In the sandbox that is lavapipe
//! (~/tools/lavapipe, VK_ICD_FILENAMES=lvp_icd.json) — software Vulkan
//! 1.4.305, fully deterministic per run. On a real machine: whatever ICD
//! is installed; the tool prints the adapter it picked.

use std::collections::HashMap;
use std::env;
use std::fs;
use std::path::PathBuf;
use wgpu::util::DeviceExt as _;

// ---------------------------------------------------------------------------
// engine ABI (hosting/include/lila.h — the v27 draw-list contract)
// ---------------------------------------------------------------------------

/// 20-byte draw record, byte-compatible with LilaInstance (extern C).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct LilaInstance {
    bx: i32,
    by: i32,
    scale: i32,
    rgba: u32,
    sprite: u16,
    rot: i16,
}

/// 12-byte batch header, byte-compatible with LilaIBatch.
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct LilaIBatch {
    sprite: u16,
    token: u16,
    first: u32,
    count: u32,
}

// engine function pointer types
type FnInit = unsafe extern "C" fn(*const u8, usize) -> i32;
type FnFrame = unsafe extern "C" fn();
type FnStateHash = unsafe extern "C" fn(u32) -> u64;
type FnScreenW = unsafe extern "C" fn() -> i32;
type FnScreenH = unsafe extern "C" fn() -> i32;
type FnSpriteCount = unsafe extern "C" fn() -> i32;
type FnSpriteVertCount = unsafe extern "C" fn(u32) -> i32;
type FnSpriteVerts = unsafe extern "C" fn(u32) -> *const u8;
type FnDlCount = unsafe extern "C" fn() -> u32;
type FnDlInstances = unsafe extern "C" fn() -> *const LilaInstance;
type FnDlBatchCount = unsafe extern "C" fn() -> u32;
type FnDlBatches = unsafe extern "C" fn() -> *const LilaIBatch;
type FnDlSorted = unsafe extern "C" fn() -> *const LilaInstance;
type FnDlDroppedFrame = unsafe extern "C" fn() -> u32;
type FnDlExpand = unsafe extern "C" fn(u32, *mut u8, usize) -> usize;
// v48.1: FnDlDroppedTotal + FnInputSet REMOVED with their fields —
// loaded-never-called fn pointers (dead_code warning audit; the host
// validates exactly the ABI it calls — the dropped_total/input symbols
// stay covered by the c_host SDK gate and the wasm_abi battery).
type FnStreamCount = unsafe extern "C" fn() -> u32;
type FnTexInstall = unsafe extern "C" fn(u16, u16, u16, u16, u16) -> i32;
type FnTexRect = unsafe extern "C" fn(u16, *mut u32) -> i32;
type FnTexCount = unsafe extern "C" fn() -> u32;
// v33: the v32 mesh feed + array ABI (lila.h, LILA_MESH_INSTANCE_STRIDE=48)
type FnMeshCount = unsafe extern "C" fn() -> u32;
type FnMeshInstances = unsafe extern "C" fn() -> *const LilaMeshInstance;
type FnMeshBatchCount = unsafe extern "C" fn() -> u32;
type FnMeshBatches = unsafe extern "C" fn() -> *const LilaMBatch;
type FnMeshDropped = unsafe extern "C" fn() -> u32;
type FnMeshExpand = unsafe extern "C" fn(u32, *mut u8, usize) -> usize;
type FnArrayCount = unsafe extern "C" fn() -> u32;
type FnArrayCells = unsafe extern "C" fn(u32) -> i32;
type FnArrayPtr = unsafe extern "C" fn(u32) -> *const u8;
// v35: the v16 light3d knob from the host chair (the runner's --light3d)
type FnSetLight3d = unsafe extern "C" fn(u32);

// v50: the pack plane (lila_pak_* — ABI 7). Signatures mirror lila_c.zig's
// exports exactly; the probe's count/hash asserts are the wrong-signature
// catcher (the load_engine comment discipline).
type FnPakLoad = unsafe extern "C" fn(*const u8, usize) -> i32;
type FnPakClear = unsafe extern "C" fn();
type FnPakRegionCount = unsafe extern "C" fn() -> i32;
type FnPakRegion = unsafe extern "C" fn(u32, *mut u8, *mut u32, *mut u32) -> i32;
type FnPakRegionPtr = unsafe extern "C" fn(u32) -> *const u8;
type FnPakMeshCount = unsafe extern "C" fn() -> i32;
type FnPakMeshRegion = unsafe extern "C" fn(u32) -> i32;
type FnPakMeshVertCount = unsafe extern "C" fn(u32) -> i32;
type FnPakMeshVerts = unsafe extern "C" fn(u32) -> *const u8;
type FnPakMeshTriCount = unsafe extern "C" fn(u32) -> i32;
type FnPakMeshIndices = unsafe extern "C" fn(u32) -> *const u32;
type FnPakMeshMeshletCount = unsafe extern "C" fn(u32) -> i32;
type FnPakMeshMeshlets = unsafe extern "C" fn(u32) -> *const PakMeshletView;
type FnPakMeshLodCount = unsafe extern "C" fn(u32) -> i32;
type FnPakMeshLods = unsafe extern "C" fn(u32) -> *const PakLodView;
type FnPakMeshLodIds = unsafe extern "C" fn(u32) -> *const u32;
type FnPakMeshBbox = unsafe extern "C" fn(u32, *mut f32, *mut f32) -> i32;
type FnPakErrorName = unsafe extern "C" fn(i32, *mut u8, u32) -> i32;

// v75: the MOSAIC analytic feed (lila_mosaic_*, ABI 8) — the GPU host's
// leg consumes the v74 exports verbatim: build/frame/tiles/bins drive
// the scene, hot/cold/prep upload, render_tile is the oracle the readback
// is compared against. Signatures mirror lila_c.zig's exports exactly.
type FnMosReset = unsafe extern "C" fn();
type FnMosBuild = unsafe extern "C" fn(*const LilaPrimSpec, u32) -> i32;
type FnMosCount = unsafe extern "C" fn() -> u32;
type FnMosBadRow = unsafe extern "C" fn() -> i32;
type FnMosFrame = unsafe extern "C" fn(u32, u32, f32, f32, f32, f32, f32) -> i32;
type FnMosTiles = unsafe extern "C" fn(*mut u32, *mut u32);
type FnMosMarks = unsafe extern "C" fn() -> u32;
type FnMosBins = unsafe extern "C" fn(*mut u16, u32, *mut u32, u32, *mut u16, u32) -> i32;
type FnMosHotPtr = unsafe extern "C" fn() -> *const u8;
type FnMosColdPtr = unsafe extern "C" fn() -> *const u8;
type FnMosPrepPtr = unsafe extern "C" fn() -> *const u8;
type FnMosOrderPtr = unsafe extern "C" fn() -> *const u16;
type FnMosRenderTile = unsafe extern "C" fn(u32, u32, *mut u8, u32, *mut u64) -> i32;
type FnMosTrace = unsafe extern "C" fn(u32, f32, f32, f32, *mut f32, *mut u8) -> i32;
type FnMosErrorName = unsafe extern "C" fn(i32, *mut u8, u32) -> i32;

/// v75: the author-side input row, 60 B extern — mirrors lila.h's
/// LilaPrimSpec field-for-field (comptime-pinned on the engine side,
/// static-asserted in mosaic_host.c; this is the third independent
/// layout check, the dlopen consumer's).
#[repr(C)]
#[derive(Clone, Copy)]
struct LilaPrimSpec {
    cx: f32, cy: f32, cz: f32,
    qx: f32, qy: f32, qz: f32, qw: f32,
    a: f32, b: f32, c: f32,
    r1: f32,
    z0: f32, z1: f32,
    kind: u8,
    _pad: u8,
    token: u16,
    rgba: u32,
}

/// 48-byte textured-mesh draw record, byte-compatible with LilaMeshInstance
/// (lila.h). Camera state is BAKED at draw time (the v27 doctrine).
/// PartialEq: the oracle-expansion path locates a record's capture-order
/// index by value match — duplicate records (identical draws) expand
/// identically, so first-match is always correct.
#[repr(C)]
#[derive(Clone, Copy, PartialEq, bytemuck::Pod, bytemuck::Zeroable)]
struct LilaMeshInstance {
    v_arr: u16,
    uv_arr: u16,
    i_arr: u16,
    tex: u16,
    mx: i32,
    my: i32,
    mz: i32,
    yaw: i16,
    _pad: u16,
    rgba: u32,
    camx: i32,
    camy: i32,
    camz: i32,
    camyaw: i32,
    campitch: i32,
}

const _: () = assert!(std::mem::size_of::<LilaMeshInstance>() == 48);

/// 12-byte mesh batch header, byte-compatible with LilaMBatch.
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct LilaMBatch {
    key: u32, // (v_arr<<24)|(uv_arr<<16)|(i_arr<<8)|tex
    first: u32,
    count: u32,
}

const _: () = assert!(std::mem::size_of::<LilaMBatch>() == 12);

/// v50: the FGM1 meshlet row served zero-copy by the engine (32B, no pad —
/// byte-for-cell the region's own bytes; lila.h's LilaPakMeshlet).
#[repr(C)]
#[derive(Clone, Copy)]
struct PakMeshletView {
    tri_first: u32,
    tri_count: u32,
    vert_first: u32,
    vert_count: u32,
    center: [f32; 3],
    radius: f32,
}

const _: () = assert!(std::mem::size_of::<PakMeshletView>() == 32);

/// v50: one LOD level, repacked at load (28B — lila.h's LilaPakLod).
#[repr(C)]
#[derive(Clone, Copy)]
struct PakLodView {
    first_id: u32,
    n_ids: u32,
    max_error: f32,
    center: [f32; 3],
    radius: f32,
}

const _: () = assert!(std::mem::size_of::<PakLodView>() == 28);

struct Engine {
    init: FnInit,
    frame: FnFrame,
    state_hash: FnStateHash,
    screen_w: FnScreenW,
    screen_h: FnScreenH,
    sprite_count: FnSpriteCount,
    sprite_vert_count: FnSpriteVertCount,
    sprite_verts: FnSpriteVerts,
    dl_count: FnDlCount,
    dl_instances: FnDlInstances,
    dl_batch_count: FnDlBatchCount,
    dl_batches: FnDlBatches,
    dl_sorted: FnDlSorted,
    dl_dropped_frame: FnDlDroppedFrame,
    dl_expand: FnDlExpand,
    stream_count: FnStreamCount,
    tex_install: FnTexInstall,
    tex_rect: FnTexRect,
    tex_count: FnTexCount,
    // v33: the mesh feed + static geometry ABI
    mesh_count: FnMeshCount,
    mesh_instances: FnMeshInstances,
    mesh_sorted: FnMeshInstances,
    mesh_batch_count: FnMeshBatchCount,
    mesh_batches: FnMeshBatches,
    mesh_dropped_frame: FnMeshDropped,
    mesh_expand: FnMeshExpand,
    array_count: FnArrayCount,
    array_cells: FnArrayCells,
    array_ptr: FnArrayPtr,
    set_light3d: FnSetLight3d,
    // v50: the pack plane
    pak_load: FnPakLoad,
    pak_clear: FnPakClear,
    pak_region_count: FnPakRegionCount,
    pak_region: FnPakRegion,
    pak_region_ptr: FnPakRegionPtr,
    pak_mesh_count: FnPakMeshCount,
    pak_mesh_region: FnPakMeshRegion,
    pak_mesh_vert_count: FnPakMeshVertCount,
    pak_mesh_verts: FnPakMeshVerts,
    pak_mesh_tri_count: FnPakMeshTriCount,
    pak_mesh_indices: FnPakMeshIndices,
    pak_mesh_meshlet_count: FnPakMeshMeshletCount,
    pak_mesh_meshlets: FnPakMeshMeshlets,
    pak_mesh_lod_count: FnPakMeshLodCount,
    pak_mesh_lods: FnPakMeshLods,
    pak_mesh_lod_ids: FnPakMeshLodIds,
    pak_mesh_bbox: FnPakMeshBbox,
    pak_error_name: FnPakErrorName,
    // v75: the mosaic analytic feed (ABI 8)
    mos_reset: FnMosReset,
    mos_build: FnMosBuild,
    mos_count: FnMosCount,
    mos_bad_row: FnMosBadRow,
    mos_frame: FnMosFrame,
    mos_tiles: FnMosTiles,
    mos_marks: FnMosMarks,
    mos_bins: FnMosBins,
    mos_hot_ptr: FnMosHotPtr,
    mos_cold_ptr: FnMosColdPtr,
    mos_prep_ptr: FnMosPrepPtr,
    mos_order_ptr: FnMosOrderPtr,
    mos_render_tile: FnMosRenderTile,
    mos_trace: FnMosTrace,
    mos_error_name: FnMosErrorName,
}

unsafe fn sym<T>(lib: &libloading::Library, name: &[u8]) -> Result<T, String>
where
    T: Copy,
{
    // SAFETY: the engine .so exports a stable C ABI; the caller transmutes
    // to the declared signature. Wrong signatures are a host bug, caught
    // by the probe gate's count/hash asserts.
    let s: libloading::Symbol<'_, T> = lib
        .get(name)
        .map_err(|e| format!("missing export {}: {}", String::from_utf8_lossy(name), e))?;
    let t: T = *s;
    Ok(t)
}

unsafe fn load_engine(so_path: &str) -> Result<Engine, String> {
    let lib: libloading::Library = libloading::Library::new(so_path)
        .map_err(|e| format!("dlopen {}: {}", so_path, e))?;
    // The Library is leaked on purpose: the fn pointers must outlive it and
    // this is a process-lifetime proof tool.
    let lib = Box::leak(Box::new(lib));
    Ok(Engine {
        init: sym(lib, b"lila_init\0")?,
        frame: sym(lib, b"lila_frame\0")?,
        state_hash: sym(lib, b"lila_state_hash\0")?,
        screen_w: sym(lib, b"lila_screen_w\0")?,
        screen_h: sym(lib, b"lila_screen_h\0")?,
        sprite_count: sym(lib, b"lila_sprite_count\0")?,
        sprite_vert_count: sym(lib, b"lila_sprite_vert_count\0")?,
        sprite_verts: sym(lib, b"lila_sprite_verts\0")?,
        dl_count: sym(lib, b"lila_drawlist_count\0")?,
        dl_instances: sym(lib, b"lila_drawlist_instances\0")?,
        dl_batch_count: sym(lib, b"lila_drawlist_batch_count\0")?,
        dl_batches: sym(lib, b"lila_drawlist_batches\0")?,
        dl_sorted: sym(lib, b"lila_drawlist_sorted_ptr\0")?,
        dl_dropped_frame: sym(lib, b"lila_drawlist_dropped_frame\0")?,
        dl_expand: sym(lib, b"lila_drawlist_expand\0")?,
        stream_count: sym(lib, b"lila_stream_count\0")?,
        tex_install: sym(lib, b"lila_texture_install\0")?,
        tex_rect: sym(lib, b"lila_texture_rect\0")?,
        tex_count: sym(lib, b"lila_texture_count\0")?,
        mesh_count: sym(lib, b"lila_drawlist_mesh_count\0")?,
        mesh_instances: sym(lib, b"lila_drawlist_mesh_instances\0")?,
        mesh_sorted: sym(lib, b"lila_drawlist_mesh_sorted_ptr\0")?,
        mesh_batch_count: sym(lib, b"lila_drawlist_mesh_batch_count\0")?,
        mesh_batches: sym(lib, b"lila_drawlist_mesh_batches\0")?,
        mesh_dropped_frame: sym(lib, b"lila_drawlist_mesh_dropped_frame\0")?,
        mesh_expand: sym(lib, b"lila_drawlist_mesh_expand\0")?,
        array_count: sym(lib, b"lila_array_count\0")?,
        array_cells: sym(lib, b"lila_array_cells\0")?,
        array_ptr: sym(lib, b"lila_array_ptr\0")?,
        set_light3d: sym(lib, b"lila_set_light3d\0")?,
        pak_load: sym(lib, b"lila_pak_load\0")?,
        pak_clear: sym(lib, b"lila_pak_clear\0")?,
        pak_region_count: sym(lib, b"lila_pak_region_count\0")?,
        pak_region: sym(lib, b"lila_pak_region\0")?,
        pak_region_ptr: sym(lib, b"lila_pak_region_ptr\0")?,
        pak_mesh_count: sym(lib, b"lila_pak_mesh_count\0")?,
        pak_mesh_region: sym(lib, b"lila_pak_mesh_region\0")?,
        pak_mesh_vert_count: sym(lib, b"lila_pak_mesh_vert_count\0")?,
        pak_mesh_verts: sym(lib, b"lila_pak_mesh_verts\0")?,
        pak_mesh_tri_count: sym(lib, b"lila_pak_mesh_tri_count\0")?,
        pak_mesh_indices: sym(lib, b"lila_pak_mesh_indices\0")?,
        pak_mesh_meshlet_count: sym(lib, b"lila_pak_mesh_meshlet_count\0")?,
        pak_mesh_meshlets: sym(lib, b"lila_pak_mesh_meshlets\0")?,
        pak_mesh_lod_count: sym(lib, b"lila_pak_mesh_lod_count\0")?,
        pak_mesh_lods: sym(lib, b"lila_pak_mesh_lods\0")?,
        pak_mesh_lod_ids: sym(lib, b"lila_pak_mesh_lod_ids\0")?,
        pak_mesh_bbox: sym(lib, b"lila_pak_mesh_bbox\0")?,
        pak_error_name: sym(lib, b"lila_pak_error_name\0")?,
        mos_reset: sym(lib, b"lila_mosaic_reset\0")?,
        mos_build: sym(lib, b"lila_mosaic_build\0")?,
        mos_count: sym(lib, b"lila_mosaic_count\0")?,
        mos_bad_row: sym(lib, b"lila_mosaic_bad_row\0")?,
        mos_frame: sym(lib, b"lila_mosaic_frame\0")?,
        mos_tiles: sym(lib, b"lila_mosaic_tiles\0")?,
        mos_marks: sym(lib, b"lila_mosaic_marks\0")?,
        mos_bins: sym(lib, b"lila_mosaic_bins\0")?,
        mos_hot_ptr: sym(lib, b"lila_mosaic_hot_ptr\0")?,
        mos_cold_ptr: sym(lib, b"lila_mosaic_cold_ptr\0")?,
        mos_prep_ptr: sym(lib, b"lila_mosaic_prep_ptr\0")?,
        mos_order_ptr: sym(lib, b"lila_mosaic_order_ptr\0")?,
        mos_render_tile: sym(lib, b"lila_mosaic_render_tile\0")?,
        mos_trace: sym(lib, b"lila_mosaic_trace\0")?,
        mos_error_name: sym(lib, b"lila_mosaic_error_name\0")?,
    })
}

impl Engine {
    unsafe fn init_cart(&self, bytes: &[u8]) -> Result<(), String> {
        let rc = (self.init)(bytes.as_ptr(), bytes.len());
        if rc != 0 {
            return Err(format!("lila_init rc={}", rc));
        }
        Ok(())
    }
    /// The v33 mesh feed: (count, raw capture-order records, batch count,
    /// batches, sorted records). Mirrors the sprite drawlist() shape.
    unsafe fn meshlist(&self) -> (u32, Vec<LilaMeshInstance>, u32, Vec<LilaMBatch>, Vec<LilaMeshInstance>) {
        let nm = (self.mesh_count)();
        let raw = if nm > 0 {
            std::slice::from_raw_parts((self.mesh_instances)(), nm as usize).to_vec()
        } else {
            Vec::new()
        };
        let nb = (self.mesh_batch_count)();
        let batches = if nb > 0 {
            std::slice::from_raw_parts((self.mesh_batches)(), nb as usize).to_vec()
        } else {
            Vec::new()
        };
        let sorted = if nm > 0 {
            std::slice::from_raw_parts((self.mesh_sorted)(), nm as usize).to_vec()
        } else {
            Vec::new()
        };
        (nm, raw, nb, batches, sorted)
    }
    /// Resolve one texture id's atlas rect (x, y, w, h in page texels);
    /// None when no rect is installed for the id (the oracle-fallback case).
    unsafe fn tex_rect_of(&self, tex: u16) -> Option<[u32; 4]> {
        let mut out = [0u32; 4];
        let rc = (self.tex_rect)(tex, out.as_mut_ptr());
        if rc != 0 {
            return None;
        }
        Some(out)
    }
    unsafe fn drawlist(&self) -> (u32, Vec<LilaInstance>, u32, Vec<LilaIBatch>, Vec<LilaInstance>) {
        let ni = (self.dl_count)();
        let raw = if ni > 0 {
            std::slice::from_raw_parts((self.dl_instances)(), ni as usize).to_vec()
        } else {
            Vec::new()
        };
        let nb = (self.dl_batch_count)();
        let batches = if nb > 0 {
            std::slice::from_raw_parts((self.dl_batches)(), nb as usize).to_vec()
        } else {
            Vec::new()
        };
        let sorted = if ni > 0 {
            std::slice::from_raw_parts((self.dl_sorted)(), ni as usize).to_vec()
        } else {
            Vec::new()
        };
        (ni, raw, nb, batches, sorted)
    }
}

// ---------------------------------------------------------------------------
// GPU data layouts (repacks of engine bytes — hashed image never touched)
// ---------------------------------------------------------------------------

/// One sprite vert, GPU row: local-space x,y (px, exact ints), raw u,v
/// (the CPU-raster pattern coords; they ride for the v29 texture path),
/// raw vert rgba, raw token. 24B (wgpu strides must be 4-aligned; the
/// 14B wire format is the ABI, this padding is host-side).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct GpuVert {
    x: i32,
    y: i32,
    u: u32,
    v: u32,
    rgba: u32,
    tok: u32,
}

/// One instance, GPU row: the 20B ABI record widened (sprite u16->u32 for
/// the shader, rot sign-extended i32 — the shader masks &0xFFF exactly
/// like the engine's sinA/cosA).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct GpuInst {
    bx: i32,
    by: i32,
    scale: i32,
    rgba: u32,
    sprite: u32,
    rot: i32,
}

/// One PRE-TRANSFORMED vert (the expandInstance fallback path): x,y are the
/// oracle's screen-space ints (low 16 bits of sx), rgba already modulated.
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct RawVert {
    x: i32,
    y: i32,
    u: u32,
    v: u32,
    rgba: u32,
    tok: u32,
}

/// Frame uniform: the declared viewport (w,h) for px -> NDC, plus the v29
/// atlas page dims (pw,ph) for the textured pipelines' normalized sampling.
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct FrameU {
    w: i32,
    h: i32,
    pw: i32,
    ph: i32,
}

/// v33: one mesh vertex, GPU row — local-space Q24.8 x,y,z + the raw
/// sprite-local-normalized u,v (0..65535, the v29 convention). 20B stride
/// (4-aligned; the host maps u,v through the texture's ATLS rect in the
/// vertex shader, exactly the rewrite atlas sprites get at upload).
#[repr(C)]
#[derive(Clone, Copy, PartialEq, bytemuck::Pod, bytemuck::Zeroable)]
struct GpuMeshVert {
    x: i32,
    y: i32,
    z: i32,
    u: u32,
    v: u32,
}

/// v33: one mesh instance, GPU row — the 48B ABI record widened: yaw
/// sign-extended i32, the model translate, the BAKED camera state, the
/// rgba modulate, and the texture's atlas rect resolved through
/// lila_texture_rect at feed time (page texels; pw/ph ride FrameU).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct GpuMeshInst {
    mx: i32,
    my: i32,
    mz: i32,
    yaw: i32,
    rgba: u32,
    camx: i32,
    camy: i32,
    camz: i32,
    camyaw: i32,
    campitch: i32,
    rx: u32,
    ry: u32,
    rw: u32,
    rh: u32,
    _pad: u32,
}

/// v33: where one (v_arr, uv_arr, i_arr) triple's geometry lives in the
/// shared mesh buffers. nv/ni derived EXACTLY like expandMeshInstance:
/// capacity-based (the record's lossless-encoding domain).
#[derive(Clone, Copy)]
struct MeshRange {
    voff: u32, // first GpuMeshVert row
    nv: u32,
    ioff: u32, // first u32 index
    ni: u32,
}

/// v34: the geometry cache entry — the range PLUS the exact rows/indices
/// last uploaded. The v32 record contract is same-frame-live (the arrays
/// are game-writable; a skinv rig mutates `verts` every frame), so "uploads
/// ONCE per cart" was only honest for STATIC geometry. At feed time the
/// host rebuilds the rows from the LIVE arrays and compares against the
/// snapshot: changed content re-uploads over the SAME range (capacities
/// are comptime, so a key's nv/ni never move). memcmp-exact — no hash, no
/// engine-side dirty bits, no false staleness.
struct MeshGeo {
    range: MeshRange,
    vrows: Vec<GpuMeshVert>, // the exact 20B rows in the GPU buffer
    idx: Vec<u32>,           // the exact u32 indices in the GPU buffer
}

const CLEAR: [f32; 4] = [10.0 / 255.0, 14.0 / 255.0, 24.0 / 255.0, 1.0];

// The WGSL uber-shader: both entry points, both pipelines.
// - vs_inst: the EXACT Q24.8 oracle algebra in f32. mul256(a,b) = (a*b)>>8
//   becomes (a*b)/256.0; the CPU's >> on i64 is FLOOR, so every division
//   floors. At rot=0/scale=256 every intermediate is an exact f32 integer
//   and the floor is exact — the probe gate exploits that.
// - chanMul is bit-exact: va,ca are exact ints, product <= 255*255 exact,
//   floor(p/256), min 255 — replicating render.zig's modColor per channel.
// - vs_raw: x,y are already screen-space (expandInstance did the math on
//   the CPU with the oracle's integer semantics).
const WGSL: &str = r###"
struct FrameU { w: i32, h: i32, pw: i32, ph: i32 };
@group(0) @binding(0) var<uniform> frame: FrameU;
@group(1) @binding(0) var atlas_tex: texture_2d<f32>;
@group(1) @binding(1) var atlas_sampler: sampler;

fn chan_mul(va: u32, ca: u32) -> f32 {
    let p = va * ca;
    let v = min(p >> 8u, 255u);
    return f32(v) / 255.0;
}

fn modulate(vrgba: u32, irgba: u32) -> vec4f {
    return vec4f(
        chan_mul((vrgba >> 24u) & 0xFFu, (irgba >> 24u) & 0xFFu),
        chan_mul((vrgba >> 16u) & 0xFFu, (irgba >> 16u) & 0xFFu),
        chan_mul((vrgba >> 8u)  & 0xFFu, (irgba >> 8u)  & 0xFFu),
        chan_mul(vrgba & 0xFFu,         irgba & 0xFFu),
    );
}

fn to_ndc(sx: f32, sy: f32) -> vec2f {
    let w = f32(frame.w);
    let h = f32(frame.h);
    return vec2f(sx / w * 2.0 - 1.0, 1.0 - sy / h * 2.0);
}

struct VSOut {
    @builtin(position) pos: vec4f,
    @location(0) color: vec4f,
};

@vertex
fn vs_inst(
    @location(0) x: i32,
    @location(1) y: i32,
    @location(4) vrgba: u32,
    @builtin(instance_index) ii: u32,
) -> VSOut {
    let inst = instances[ii];
    // 12-bit brad angle; the engine's Q8 sin/cos LUTs are a rounding of
    // this same function — content-equal (§9.1), exact at rot=0.
    let ang = f32(u32(inst.rot) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let co = cos(ang) * 256.0;
    let s  = sin(ang) * 256.0;
    let pxq = f32(x) * 256.0;
    let pyq = f32(y) * 256.0;
    var rx = (co * pxq) / 256.0 - (s * pyq) / 256.0;
    var ry = (s * pxq) / 256.0 + (co * pyq) / 256.0;
    rx = rx * f32(inst.scale) / 256.0;
    ry = ry * f32(inst.scale) / 256.0;
    let sx = floor((f32(inst.bx) + rx) / 256.0);
    let sy = floor((f32(inst.by) + ry) / 256.0);
    let nd = to_ndc(sx, sy);
    var out: VSOut;
    out.pos = vec4f(nd.x, nd.y, 0.0, 1.0);
    out.color = modulate(vrgba, inst.rgba);
    return out;
}

@vertex
fn vs_raw(
    @location(0) x: i32,
    @location(1) y: i32,
    @location(4) rgba: u32,
) -> VSOut {
    let nd = to_ndc(f32(x), f32(y));
    var out: VSOut;
    out.pos = vec4f(nd.x, nd.y, 0.0, 1.0);
    // expandInstance already applied the modulate (modColor) — passthrough.
    out.color = vec4f(
        f32((rgba >> 24u) & 0xFFu) / 255.0,
        f32((rgba >> 16u) & 0xFFu) / 255.0,
        f32((rgba >> 8u)  & 0xFFu) / 255.0,
        f32(rgba & 0xFFu) / 255.0,
    );
    return out;
}

@fragment
fn fs_main(in: VSOut) -> @location(0) vec4f {
    return in.color;
}

// v29: the TEXTURED path. The uv bytes carried in the GPU-side vert-table
// copy are page-normalized coords (rewritten at upload from the sprite's
// local bbox and its ATLS rect — the cart's hashed uv bytes are untouched;
// on the CPU they still mean pattern coords). The texture REPLACES the
// flat fill; the instance rgba modulates per channel with the SAME Q8
// chan_mul the flat path uses, so white modulate behaves identically.
// The instance modulate rides a second vertex output (the fragment stage
// cannot read instance data directly) as /255-normalized bytes, round-
// tripped back to integers in the fragment — exact.
struct VSOutTex {
    @builtin(position) pos: vec4f,
    @location(0) uv: vec2f,
    @location(1) modc: vec4f,
};

@vertex
fn vs_tex(
    @location(0) x: i32,
    @location(1) y: i32,
    @location(2) uv_u: u32,
    @location(3) uv_v: u32,
    @builtin(instance_index) ii: u32,
) -> VSOutTex {
    let inst = instances[ii];
    let ang = f32(u32(inst.rot) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let co = cos(ang) * 256.0;
    let s  = sin(ang) * 256.0;
    let pxq = f32(x) * 256.0;
    let pyq = f32(y) * 256.0;
    var rx = (co * pxq) / 256.0 - (s * pyq) / 256.0;
    var ry = (s * pxq) / 256.0 + (co * pyq) / 256.0;
    rx = rx * f32(inst.scale) / 256.0;
    ry = ry * f32(inst.scale) / 256.0;
    let sx = floor((f32(inst.bx) + rx) / 256.0);
    let sy = floor((f32(inst.by) + ry) / 256.0);
    let nd = to_ndc(sx, sy);
    var out: VSOutTex;
    out.pos = vec4f(nd.x, nd.y, 0.0, 1.0);
    out.uv = vec2f(f32(uv_u) / 65535.0, f32(uv_v) / 65535.0);
    out.modc = vec4f(
        f32((inst.rgba >> 24u) & 0xFFu),
        f32((inst.rgba >> 16u) & 0xFFu),
        f32((inst.rgba >> 8u)  & 0xFFu),
        f32(inst.rgba & 0xFFu),
    );
    return out;
}

@fragment
fn fs_tex(in: VSOutTex) -> @location(0) vec4f {
    let t = textureSample(atlas_tex, atlas_sampler, in.uv);
    let m = floor(in.modc + 0.5);                 // instance bytes (raw)
    let tb = floor(t * 255.0 + 0.5);              // texel bytes (unorm -> int)
    return vec4f(
        chan_mul(u32(tb.x), u32(m.x)),
        chan_mul(u32(tb.y), u32(m.y)),
        chan_mul(u32(tb.z), u32(m.z)),
        chan_mul(u32(tb.w), u32(m.w)),
    );
}


// v33: the TEXTURED MESH pass. vs_mesh expands one indexed-mesh instance
// with the EXACT draw3dit oracle algebra in f32 — a literal transliteration
// of render3d.zig's per-vertex math:
//   mul256(a,b) = (i64 a*b)>>8  = FLOOR(a*b/256)   (arithmetic shift)
//   divF(a,b)   = trunc((a<<8)/b)                  (@divTrunc)
//   sinA/cosA   = the 12-bit brad LUTs; analytic cos/sin*256 here —
//                 content-equal per §9.1, EXACT-integer at angle 0
//   sxf = half_w + divF(mul256(right, half_w), fwd); sx = sxf >> 8
// (the projection identity floor((half_w+X)>>8) == w/2 + floor(a/fwd)
// holds for the exact-integer case; we keep the literal form anyway —
// transliteration beats cleverness in an oracle re-implementation).
// Model yaw around Z, view un-rotation by CAMERA yaw then pitch, the
// square-pixel focal (BOTH axes use half_w), y-down NDC.
// Depth: view-forward linear in [0,1] over 512 world units, w=1 — exact
// for constant-depth faces (the probe's case), order-correct for
// separated geometry (see the module doc's caveats).
//
// v35: the transform+project algebra lives in WGSL_MESH_HELPERS (spliced
// above the entry points) — one implementation, three consumers: vs_mesh
// (textured, the banked probes re-prove the refactor bit-identically),
// vs_mesh_lit (the sun+shadow path) and vs_shadow (the light pass, in the
// shadow module — the same helper source). The op ORDER inside each
// helper is the vs_mesh contract; do not reorder.
const MESH_FAR_Q: f32 = 512.0 * 256.0;

@vertex
fn vs_mesh(
    @location(0) x: i32,
    @location(1) y: i32,
    @location(2) z: i32,
    @location(3) uv_u: u32,
    @location(4) uv_v: u32,
    @builtin(instance_index) ii: u32,
) -> VSOutTex {
    let mi = minsts[ii];
    // model trig (12-bit brad, analytic)
    let mang = f32(u32(mi.yaw) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let msy = sin(mang) * 256.0;
    let mcy = cos(mang) * 256.0;
    // camera trig
    let cang = f32(u32(mi.camyaw) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let vsy = sin(cang) * 256.0;
    let vcy = cos(cang) * 256.0;
    let pang = f32(u32(mi.campitch) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let spit = sin(pang) * 256.0;
    let cpit = cos(pang) * 256.0;
    let world = mesh_world_pos(x, y, z, msy, mcy, mi);
    let rfu = mesh_view_rfu(world, mi, vsy, vcy, spit, cpit);
    // project (square-pixel focal: both axes use half_w)
    let hw = f32(frame.w / 2) * 256.0;
    let hh = f32(frame.h / 2) * 256.0;
    let px = mesh_screen_px(rfu, hw, hh);
    let nd = to_ndc(px.x, px.y);
    var out: VSOutTex;
    out.pos = vec4f(nd.x, nd.y, clamp(rfu.y / MESH_FAR_Q, 0.0, 1.0), 1.0);
    // UV: sprite-local normalized -> page texels through the ATLS rect
    // (the same rewrite atlas sprites get), then page-normalized
    let lu = f32(uv_u) / 65535.0;
    let lv = f32(uv_v) / 65535.0;
    let pxu = f32(mi.rx) + lu * f32(mi.rw);
    let pyv = f32(mi.ry) + lv * f32(mi.rh);
    out.uv = vec2f(pxu / f32(frame.pw), pyv / f32(frame.ph));
    out.modc = vec4f(
        f32((mi.rgba >> 24u) & 0xFFu),
        f32((mi.rgba >> 16u) & 0xFFu),
        f32((mi.rgba >> 8u)  & 0xFFu),
        f32(mi.rgba & 0xFFu),
    );
    return out;
}

// v35: the SUN + ONE SHADOW CASCADE lit path. Same transform/project as
// vs_mesh (the shared helpers), plus the world position and the baked
// camera ride the vertex outputs — the fragment needs both for the
// derivative flat normal (the camera-facing flip) and the light-space
// projection.
struct VSOutLit {
    @builtin(position) pos: vec4f,
    @location(0) uv: vec2f,
    @location(1) modc: vec4f,
    @location(2) wpos: vec3f,             // world position (derivative normal)
    @location(3) @interpolate(flat) cpos: vec3f, // the record's baked camera
};

@vertex
fn vs_mesh_lit(
    @location(0) x: i32,
    @location(1) y: i32,
    @location(2) z: i32,
    @location(3) uv_u: u32,
    @location(4) uv_v: u32,
    @builtin(instance_index) ii: u32,
) -> VSOutLit {
    let mi = minsts[ii];
    let mang = f32(u32(mi.yaw) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let msy = sin(mang) * 256.0;
    let mcy = cos(mang) * 256.0;
    let cang = f32(u32(mi.camyaw) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let vsy = sin(cang) * 256.0;
    let vcy = cos(cang) * 256.0;
    let pang = f32(u32(mi.campitch) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let spit = sin(pang) * 256.0;
    let cpit = cos(pang) * 256.0;
    let world = mesh_world_pos(x, y, z, msy, mcy, mi);
    let rfu = mesh_view_rfu(world, mi, vsy, vcy, spit, cpit);
    let hw = f32(frame.w / 2) * 256.0;
    let hh = f32(frame.h / 2) * 256.0;
    let px = mesh_screen_px(rfu, hw, hh);
    let nd = to_ndc(px.x, px.y);
    // THE PERSPECTIVE FORM (v35): w = the Q24.8 view depth. The v33
    // pipeline writes w=1 (the perspective was applied by hand in
    // mesh_screen_px) — fine for ITS outputs, but that makes every
    // @location attribute interpolate AFFINELY IN SCREEN SPACE, which is
    // only the true world position for CONSTANT-DEPTH triangles (the v33
    // module doc's own caveat; its fixtures are constant-depth). The
    // shadow projection needs the fragment's TRUE world position — with
    // w = fwd the GPU perspective-corrects wpos (and uv/modc), and after
    // the divide the position/depth are IDENTICAL to the v33 form.
    let w = rfu.y;
    var out: VSOutLit;
    out.pos = vec4f(nd.x * w, nd.y * w, clamp(rfu.y / MESH_FAR_Q, 0.0, 1.0) * w, w);
    let lu = f32(uv_u) / 65535.0;
    let lv = f32(uv_v) / 65535.0;
    let pxu = f32(mi.rx) + lu * f32(mi.rw);
    let pyv = f32(mi.ry) + lv * f32(mi.rh);
    out.uv = vec2f(pxu / f32(frame.pw), pyv / f32(frame.ph));
    out.modc = vec4f(
        f32((mi.rgba >> 24u) & 0xFFu),
        f32((mi.rgba >> 16u) & 0xFFu),
        f32((mi.rgba >> 8u)  & 0xFFu),
        f32(mi.rgba & 0xFFu),
    );
    out.wpos = world;
    out.cpos = vec3f(f32(mi.camx), f32(mi.camy), f32(mi.camz));
    return out;
}

// v35 constants — render3d.zig's v16 sun response, re-declared ON PURPOSE
// (the drawlist.zig two-implementation pin doctrine: a change on one side
// without the other shows up as a probe failure). The GPU ndl is
// 256*max(0,cos) where the engine's integer form is (n.L)/|n| with the
// Q24.8 sun's |L| ~ 255.5 — a ~0.2% scale difference, documented; each
// path is proven by its own hand-derived probes.
const AMB_R: f32 = 116.0; // dim neutral ambient — dusk shade
const AMB_G: f32 = 106.0;
const AMB_B: f32 = 102.0;
const SUN_R: f32 = 140.0; // warm strong sun — sunset gold on facing faces
const SUN_G: f32 = 114.0;
const SUN_B: f32 = 60.0;

@fragment
fn fs_mesh_lit(in: VSOutLit) -> @location(0) vec4f {
    let t = textureSample(atlas_tex, atlas_sampler, in.uv);
    let m = floor(in.modc + 0.5);                 // instance bytes (raw)
    let tb = floor(t * 255.0 + 0.5);              // texel bytes (unorm -> int)
    // flat two-sided Lambert: the geometric normal from screen-space
    // derivatives of the interpolated world position (both derivatives lie
    // IN the face plane, so the cross is normal-direction exact), flipped
    // to face the baked camera (cull_mode None renders both windings)
    var n = cross(dpdx(in.wpos), dpdy(in.wpos));
    if (dot(n, in.cpos - in.wpos) < 0.0) { n = -n; }
    n = normalize(n);
    let ndl = max(0.0, dot(n, light.sun.xyz)) * 256.0;
    // the ONE cascade: project the fragment into light space and hard-
    // compare against the map's stored depth (nearest-to-light wins; the
    // constant bias covers the per-texel depth slope of a wall vs this
    // sun — slope-scaled bias is the documented candidate)
    let ls = light.vp * vec4f(in.wpos, 1.0);
    // THE Y-FLIP: the pass renders NDC y=+1 to the map's TOP row (v=0 —
    // WebGPU's framebuffer origin), so the sampling uv must mirror it;
    // the first draft sampled (ndc.y+1)/2 and the shadow landed mirrored
    // (caught by the probe's first run: every shadow pixel probed LIT)
    let suv = vec2f(ls.x / ls.w * 0.5 + 0.5, 0.5 - ls.y / ls.w * 0.5);
    let sd = textureSampleLevel(shadow_tex, shadow_sampler, suv, 0i);
    // clip.z IS the depth (the Vulkan [0,1] z row — see light_rig)
    let sz = ls.z / ls.w;
    let shadow = select(0.0, 1.0, sz <= sd + light.params.x);
    // per-channel response — the ENGINE's Q8 form transliterated:
    // lt_c = min(AMB_c + ((SUN_c * ndl) >> 8), 256); the shadow gates the
    // sun lobe. (The >> 8 is the /256 INSIDE the min — the first draft had
    // it outside, saturating every lit face to lt=1.0: vacuous lighting,
    // caught by probe_shadow_calc.py before the GPU ever ran.)
    let lr = min(AMB_R + SUN_R * ndl * shadow / 256.0, 256.0) / 256.0;
    let lg = min(AMB_G + SUN_G * ndl * shadow / 256.0, 256.0) / 256.0;
    let lb = min(AMB_B + SUN_B * ndl * shadow / 256.0, 256.0) / 256.0;
    return vec4f(
        chan_mul(u32(tb.x), u32(m.x)) * lr,
        chan_mul(u32(tb.y), u32(m.y)) * lg,
        chan_mul(u32(tb.z), u32(m.z)) * lb,
        chan_mul(u32(tb.w), u32(m.w)),
    );
}

// v35: the light pass — depth-only (the pipeline has NO fragment stage).
// THE TRAP (characterized by bisect, llvmpipe/wgpu 30): USER FUNCTION
// CALLS from this entry point return garbage — mesh_world_pos, a fresh
// two-line helper, scalar or struct params, separate module or this one,
// fragment-less pipeline or a dummy-fragment one — EVERY helper call
// produced degenerate geometry (an empty map) while the IDENTICAL inline
// arithmetic rasterized correctly (proven by encoding each stage into
// the depth channel and reading the map back). vs_mesh/vs_mesh_lit call
// the same helpers without issue; only THIS entry point is affected.
// Hence: vs_shadow is FULLY INLINED — the body is op-for-op the helpers'
// algebra, and the drift pin is the shadow probe itself (a drift in this
// copy moves the shadow off the hand-derived probe pixels and the gate
// fails). Do not "simplify" this back into helper calls without a
// machine that can re-run the characterization.
struct ShadowOut {
    @builtin(position) pos: vec4f,
};

@vertex
fn vs_shadow(
    @location(0) x: i32,
    @location(1) y: i32,
    @location(2) z: i32,
    @builtin(instance_index) ii: u32,
) -> ShadowOut {
    let mi = minsts[ii];
    let mang = f32(u32(mi.yaw) & 0xFFFu) * 6.283185307179586 / 4096.0;
    let msy = sin(mang) * 256.0;
    let mcy = cos(mang) * 256.0;
    let world = mesh_world_pos(x, y, z, msy, mcy, mi);
    var out: ShadowOut;
    out.pos = light.vp * vec4f(world, 1.0);
    return out;
}
"###;
// v35: the shared mesh transform algebra — ONE source, spliced into BOTH
// the main module (vs_mesh / vs_mesh_lit) and the shadow module (vs_shadow).
// (WGSL has no includes; Rust string assembly is the include mechanism —
// the same pattern as WGSL_INSTANCE_BINDING / WGSL_MESH_BINDING.)
const WGSL_MESH_HELPERS: &str = r###"
fn mul256f(a: f32, b: f32) -> f32 { return floor(a * b / 256.0); }
fn divf(a: f32, b: f32) -> f32   { return trunc(a * 256.0 / b); }

// model -> world (yaw around Z + translate) — the exact draw3dit order
fn mesh_world_pos(x: i32, y: i32, z: i32, msy: f32, mcy: f32, mi: GpuMeshInst) -> vec3f {
    let wx = mul256f(f32(x), mcy) - mul256f(f32(y), msy) + f32(mi.mx);
    let wy = mul256f(f32(x), msy) + mul256f(f32(y), mcy) + f32(mi.my);
    let wz = f32(z) + f32(mi.mz);
    return vec3f(wx, wy, wz);
}

// world -> view (right / fwd / up), camera yaw then pitch un-rotation
fn mesh_view_rfu(world: vec3f, mi: GpuMeshInst, vsy: f32, vcy: f32, spit: f32, cpit: f32) -> vec3f {
    let dx = world.x - f32(mi.camx);
    let dy = world.y - f32(mi.camy);
    let dz = world.z - f32(mi.camz);
    let right = mul256f(dx, vcy) - mul256f(dy, vsy);
    let fwd0 = mul256f(dx, vsy) + mul256f(dy, vcy);
    let fwd = mul256f(fwd0, cpit) + mul256f(dz, spit);
    let up = mul256f(dz, cpit) - mul256f(fwd0, spit);
    return vec3f(right, fwd, up);
}

// view -> screen px (square-pixel focal: both axes use half_w)
fn mesh_screen_px(rfu: vec3f, hw: f32, hh: f32) -> vec2f {
    let sxf = hw + divf(mul256f(rfu.x, hw), rfu.y);
    let syf = hh - divf(mul256f(rfu.z, hw), rfu.y);
    return vec2f(floor(sxf / 256.0), floor(syf / 256.0));
}
"###;

// vs_inst reads the sorted instance array as a storage buffer (the draw's
// instance_index is GLOBAL — it addresses the sorted array directly, no
// per-batch rebasing needed). Declare it here (WGSL order: after the
// uniform is fine, but the storage must be declared before vs_inst uses
// it — splice it in).
const WGSL_INSTANCE_BINDING: &str = r###"
struct GpuInst { bx: i32, by: i32, scale: i32, rgba: u32, sprite: u32, rot: i32 };
@group(0) @binding(1) var<storage, read> instances: array<GpuInst>;
"###;

// v33: the mesh instance storage (vs_mesh indexes it with the same
// GLOBAL instance_index doctrine — batches append rows and draw slices).
const WGSL_MESH_BINDING: &str = r###"
struct GpuMeshInst { mx: i32, my: i32, mz: i32, yaw: i32, rgba: u32,
    camx: i32, camy: i32, camz: i32, camyaw: i32, campitch: i32,
    rx: u32, ry: u32, rw: u32, rh: u32, _pad: u32 };
@group(0) @binding(2) var<storage, read> minsts: array<GpuMeshInst>;
"###;

// v35: the sun + one shadow cascade — the light rig uniform and the map.
// MAIN module (group 2, the lit mesh pipeline): the light uniform + the
// shadow map + its non-filtering sampler (depth textures require
// non-filtering for textureSampleLevel).
const WGSL_LIGHT_BINDING: &str = r###"
struct LightU { vp: mat4x4<f32>, sun: vec4f, params: vec4f };
@group(2) @binding(0) var<uniform> light: LightU;
@group(2) @binding(1) var shadow_tex: texture_depth_2d;
@group(2) @binding(2) var shadow_sampler: sampler;
"###;


fn wgsl_source() -> String {
    // storage declarations must precede their users; insert after the uniform.
    WGSL.replace(
        "@group(0) @binding(0) var<uniform> frame: FrameU;",
        &format!(
            "@group(0) @binding(0) var<uniform> frame: FrameU;\n{}\n{}\n{}\n{}",
            WGSL_INSTANCE_BINDING,
            WGSL_MESH_BINDING,
            WGSL_LIGHT_BINDING,
            WGSL_MESH_HELPERS
        ),
    )
}


// ---------------------------------------------------------------------------
// v29: the FORGE atlas (forgepack parse — zero-parse-cost sections)
// ---------------------------------------------------------------------------

/// One parsed PGX1 payload: flat-art as rect quads + its palette.
struct Pgx {
    w: u16,
    h: u16,
    palette: Vec<[u8; 4]>,
    rects: Vec<(u16, u16, u16, u16, u8)>, // x, y, w, h, color idx
}

fn parse_pgx1(p: &[u8]) -> Result<Pgx, String> {
    let rd16 = |o: usize| -> Result<u16, String> {
        p.get(o..o + 2)
            .map(|b| u16::from_le_bytes([b[0], b[1]]))
            .ok_or_else(|| "pgx: truncated".to_string())
    };
    let w = rd16(0)?;
    let h = rd16(2)?;
    let pal_len = rd16(4)? as usize;
    if p.len() < 6 + pal_len * 4 + 2 {
        return Err("pgx: truncated palette".into());
    }
    let mut palette = Vec::with_capacity(pal_len);
    for i in 0..pal_len {
        let o = 6 + i * 4;
        palette.push([p[o], p[o + 1], p[o + 2], p[o + 3]]);
    }
    let mut q = 6 + pal_len * 4;
    let n = rd16(q)? as usize;
    q += 2;
    let mut rects = Vec::with_capacity(n);
    for _ in 0..n {
        if q + 9 > p.len() {
            return Err("pgx: truncated rect".into());
        }
        rects.push((rd16(q)?, rd16(q + 2)?, rd16(q + 4)?, rd16(q + 6)?, p[q + 8]));
        q += 9;
    }
    Ok(Pgx { w, h, palette, rects })
}

/// The v29 atlas feed: the forgepack's ATL1 page, ATLS sprite->rect rows,
/// and PGXS sprite->PGX1 rows. All zero-JSON — hosts slice the pack by
/// its directory, exactly like Unity/Unreal importers do.
struct AtlasInfo {
    page: Vec<u8>, // RGBA rows, pw * ph
    pw: u32,
    ph: u32,
    /// sprite -> (x, y, w, h) in the page
    rects: HashMap<u16, [u16; 4]>,
    /// sprite -> parsed PGX1 geometry (the texture IS geometry)
    pgx: HashMap<u16, Pgx>,
}

fn parse_forgepack(path: &str) -> Result<AtlasInfo, String> {
    let bytes = fs::read(path).map_err(|e| format!("read {}: {}", path, e))?;
    if bytes.len() < 8 || &bytes[0..4] != b"FGP1" {
        return Err("forgepack: bad magic".into());
    }
    let n = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]) as usize;
    if bytes.len() < 8 + n * 12 {
        return Err("forgepack: truncated directory".into());
    }
    // (tag, index, len, payload_off)
    let mut dir = Vec::with_capacity(n);
    let mut off = 8 + n * 12;
    for i in 0..n {
        let s = 8 + i * 12;
        let tag = [bytes[s], bytes[s + 1], bytes[s + 2], bytes[s + 3]];
        let idx = u32::from_le_bytes([bytes[s + 4], bytes[s + 5], bytes[s + 6], bytes[s + 7]]);
        let len = u32::from_le_bytes([bytes[s + 8], bytes[s + 9], bytes[s + 10], bytes[s + 11]]) as usize;
        if off + len > bytes.len() {
            return Err("forgepack: truncated payload".into());
        }
        dir.push((tag, idx, len, off));
        off += len;
    }
    let section = |tag: &[u8; 4], idx: u32| -> Option<&[u8]> {
        dir.iter()
            .find(|(t, i, _, _)| *t == *tag && *i == idx)
            .map(|(_, _, l, o)| &bytes[*o..*o + *l])
    };
    let atl1 = section(b"ATL1", u32::MAX).ok_or("forgepack: no ATL1 page section (forge the cart with a v29 lilac)")?;
    if atl1.len() < 8 {
        return Err("ATL1: truncated header".into());
    }
    let pw = u32::from_le_bytes([atl1[0], atl1[1], atl1[2], atl1[3]]);
    let ph = u32::from_le_bytes([atl1[4], atl1[5], atl1[6], atl1[7]]);
    if atl1.len() < 8 + (pw * ph * 4) as usize {
        return Err("ATL1: page bytes short".into());
    }
    let page = atl1[8..8 + (pw * ph * 4) as usize].to_vec();
    let mut rects = HashMap::new();
    if let Some(atls) = section(b"ATLS", u32::MAX) {
        if atls.len() >= 2 {
            let count = u16::from_le_bytes([atls[0], atls[1]]) as usize;
            if atls.len() < 2 + count * 12 {
                return Err("ATLS: truncated rows".into());
            }
            for r in 0..count {
                let o = 2 + r * 12;
                let rd = |k: usize| u16::from_le_bytes([atls[o + k], atls[o + k + 1]]);
                // row: sprite u16 @0, tex u16 @2, x @4, y @6, w @8, h @10
                rects.insert(rd(0), [rd(4), rd(6), rd(8), rd(10)]);
            }
        }
    }
    let mut pgx = HashMap::new();
    if let Some(pgxs) = section(b"PGXS", u32::MAX) {
        if pgxs.len() >= 2 {
            let count = u16::from_le_bytes([pgxs[0], pgxs[1]]) as usize;
            if pgxs.len() < 2 + count * 4 {
                return Err("PGXS: truncated rows".into());
            }
            for r in 0..count {
                let o = 2 + r * 4;
                let sprite = u16::from_le_bytes([pgxs[o], pgxs[o + 1]]);
                let tex = u16::from_le_bytes([pgxs[o + 2], pgxs[o + 3]]);
                let payload = section(b"PGX1", tex as u32)
                    .ok_or_else(|| format!("PGX1 section for tex {} missing", tex))?;
                pgx.insert(sprite, parse_pgx1(payload)?);
            }
        }
    }
    Ok(AtlasInfo { page, pw, ph, rects, pgx })
}

// ---------------------------------------------------------------------------
// GPU state
// ---------------------------------------------------------------------------

struct Gpu {
    device: wgpu::Device,
    queue: wgpu::Queue,
    bg: wgpu::BindGroup,
    verts: wgpu::Buffer,       // all sprite tables, concatenated GpuVert rows
    inst: wgpu::Buffer,        // sorted instances, GpuInst rows (rewritten per frame)
    raw: wgpu::Buffer,         // expandInstance fallback staging (grown on demand)
    target: wgpu::Texture,     // the offscreen frame (screen_w x screen_h)
    readback: wgpu::Buffer,    // copy target, row-aligned to 256
    pipe_alpha: wgpu::RenderPipeline, // instanced, alpha blend (token bit0 = 0)
    pipe_add: wgpu::RenderPipeline,   // instanced, additive
    pipe_raw_alpha: wgpu::RenderPipeline, // expandInstance path
    pipe_raw_add: wgpu::RenderPipeline,
    tex_bg: Option<wgpu::BindGroup>,   // v29: atlas page + sampler (None = flat cart)
    pipe_tex_alpha: Option<wgpu::RenderPipeline>, // v29 textured pipelines
    pipe_tex_add: Option<wgpu::RenderPipeline>,
    /// per sprite: true when an ATLS rect is installed (textured path)
    has_rect: Vec<bool>,
    /// per sprite: (first GpuVert row, nv) — the per-batch vertex slice
    sprite_base: Vec<(u32, u32)>,
    sw: u32,
    sh: u32,
    row_bytes: usize, // copy row pitch (256-aligned)
    inst_capacity: u32,
    // v48.1: raw_capacity / mesh_raw_capacity fields REMOVED — stored
    // bookkeeping nobody reads (dead_code audit); the buffer sizes are
    // decided at creation time from the locals/constants.
    // ---- v33: the textured-3D pass ----
    mesh_verts: wgpu::Buffer,  // shared mesh vertex rows (lazy per triple)
    mesh_idx: wgpu::Buffer,    // shared mesh index rows (u32)
    mesh_inst: wgpu::Buffer,   // mesh instance rows (storage, per frame)
    mesh_raw: wgpu::Buffer,    // oracle-expanded fallback rows (per frame)
    depth: wgpu::Texture,      // the mesh pass's Depth24Plus target
    /// textured mesh pipeline (vs_mesh + fs_tex, depth Less + write)
    pipe_mesh: Option<wgpu::RenderPipeline>,
    /// oracle fallback pipeline (vs_raw + fs_main, depth Always, no write)
    pipe_mraw: Option<wgpu::RenderPipeline>,
    /// (v_arr, uv_arr, i_arr) -> geometry range + the uploaded snapshot
    /// (v34: content-tracked — animated arrays re-upload, static ones don't)
    mesh_geo: HashMap<(u16, u16, u16), MeshGeo>,
    mesh_vert_cursor: u32,
    mesh_idx_cursor: u32,
    mesh_inst_capacity: u32,
    // ---- v35: the sun + one shadow cascade ----
    // v48.1: light_ubuf + shadow_tex FIELDS removed (dead_code audit) —
    // both resources stay alive for the process lifetime through their
    // bind groups / THE ONE VIEW (light2_bg, shadow_bg, shadow_view hold
    // the wgpu refs), so the struct copies were pure bookkeeping.
    /// group 2 of the shadow pass (the light uniform alone — no map!)
    light2_bg: wgpu::BindGroup,
    /// THE ONE VIEW: the sampling bind group and the render passes share a
    /// single view object — per-render create_view()s of the same texture
    /// read back correctly but SAMPLED stale data on this stack
    /// (llvmpipe/wgpu 30)
    shadow_view: wgpu::TextureView,
    /// group 2 of the lit mesh pass (light + shadow map + sampler)
    shadow_bg: Option<wgpu::BindGroup>,
    /// depth-only light pass (vs_shadow, no fragment stage)
    pipe_shadow: wgpu::RenderPipeline,
    /// the sun+shadow textured mesh pipeline (vs_mesh_lit + fs_mesh_lit)
    pipe_mesh_lit: Option<wgpu::RenderPipeline>,
    /// the last-RENDERED shadow signature: the draw ranges + each row's
    /// model transform (the baked camera deliberately EXCLUDED — the light
    /// rig is world-fixed, so a camera-only frame re-renders an identical
    /// map; updates stay 0, the over-fire discriminator). None = never
    /// rendered (the first light frame is dirty by construction).
    shadow_last_sig: Option<Vec<u8>>,
}

impl Gpu {
    /// v34: a fresh cart load invalidates the geometry cache. The cache is
    /// keyed by ARRAY IDS — a different cart reuses ids for different
    /// arrays, so stale entries would carry wrong capacities and corrupt
    /// ranges (the silent-stale class the repo keeps meeting). Even for
    /// the SAME cart (the determinism 2-pass flow re-inits between passes)
    /// a cold cache is the honest state: pass 2 re-uploads from scratch,
    /// exactly like a fresh host process would.
    fn reset_mesh_geo(&mut self) {
        self.mesh_geo.clear();
        self.mesh_vert_cursor = 0;
        self.mesh_idx_cursor = 0;
        // v35: the shadow map's inputs are cold too — a stale signature
        // would mark the next frame clean and skip the re-render (the
        // silent-stale class). The geometry cache rebuild forces initial
        // uploads anyway; this is the belt-and-suspenders mirror.
        self.shadow_last_sig = None;
    }
}

const MAX_SPRITE_VERTS: u32 = 128; // the engine's per-sprite budget (SPRITE_STRIDE)

// v33 mesh buffer sizing: generous for a proof tool; a triple that does
// not fit falls back to the oracle path (honest, never silent).
const MESH_VERT_CAP: u32 = 65536; // rows x 20B
const MESH_IDX_CAP: u32 = 65536;  // u32 indices
const MESH_INST_CAP: u32 = 4096;  // rows x 64B (engine MAX_INSTANCES is 1024..8192 by profile)
const MESH_RAW_CAP: u32 = 65536;  // RawVert rows (worst-case wire: 256 tris x 18 verts)

// v35: the ONE CASCADE. The engine's fixed v16 sun (render3d.zig
// SUN_X/Y/Z, re-declared on purpose — the two-implementation pin), the
// ortho box ±SHADOW_HALF world units centered at the world origin (the
// MESH_FAR_Q scene scale: everything a default-profile cart draws fits),
// and a SHADOW_RES^2 depth map — 1 texel = 1 world unit at this box. The
// constant bias covers the per-texel depth slope of a wall against this
// sun (the Python instrument derives the slope; slope-scaled bias is the
// documented candidate, not claimed here). Geometry outside the box gets
// NO shadow (the one-cascade trade-off, documented in INTEGRATION.md).
const SUN: (f32, f32, f32) = (-207.0, 124.0, 84.0); // Q24.8, |L| ~ 255.5
const SHADOW_HALF: f32 = 512.0;
const SHADOW_RES: u32 = 1024;
const SHADOW_BIAS: f32 = 3.0 / 1024.0;

/// repr(C) mirror of the WGSL LightU (96B, uniform-aligned).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct LightU {
    vp: [f32; 16],   // column-major world -> light clip (ortho, w=1)
    sun: [f32; 4],   // xyz = the unit sun direction (surface -> sun)
    params: [f32; 4], // x = the shadow bias; rest reserved
}

/// The fixed light rig: L points from the scene TOWARD the sun (faceLight's
/// convention); the light looks along -L. Basis: right = normalize(cross(Z,
/// fwd)), up = cross(fwd, right) — the standard look-at completion, all f32
/// (the probe instrument replicates the construction in f64; probe margins
/// dwarf the f32/f64 delta). Column-major ortho: clip = (p.r, p.u, p.f)/H,
/// w=1; NDC z in [-1,1] -> depth (z+1)/2 (the WebGPU depth convention).
fn light_rig() -> LightU {
    let len = (SUN.0 * SUN.0 + SUN.1 * SUN.1 + SUN.2 * SUN.2).sqrt();
    let l = (SUN.0 / len, SUN.1 / len, SUN.2 / len);
    let fwd = (-l.0, -l.1, -l.2);
    // cross((0,0,1), fwd) — world up is +Z (the engine's yaw-around-Z)
    let cx = -fwd.1;
    let cy = fwd.0;
    let cz = 0.0f32;
    let clen = (cx * cx + cy * cy + cz * cz).sqrt();
    let r = (cx / clen, cy / clen, cz / clen);
    let u = (
        fwd.1 * r.2 - fwd.2 * r.1,
        fwd.2 * r.0 - fwd.0 * r.2,
        fwd.0 * r.1 - fwd.1 * r.0,
    );
    // TWO SCALE RULES the first draft got wrong (both caught by the probe
    // + the map readback, both invisible to validation):
    //   (a) THE Q24.8 SCALE: mesh_world_pos returns Q24.8 (x256 — the
    //       exact draw3dit algebra), so the ortho half-extent must be
    //       Q24.8 too: clip = (p_q24.8 . axis)/(HALF*256) == the
    //       world-unit ls/HALF. (vs_mesh never hits this class: its
    //       projection divides by fwd IN Q24.8, so the scale cancels.)
    //   (b) THE VULKAN DEPTH CONVENTION: NDC z is [0,1] (0 = near) — NOT
    //       the OpenGL [-1,1] of textbook orthos. A GL-style z row maps
    //       the whole scene to z<0 and the near plane clips EVERYTHING:
    //       an empty map, everything lit, zero validation complaints.
    //       vs_mesh's clamp(fwd/MESH_FAR_Q, 0, 1) was the in-house [0,1]
    //       template all along. Baked here: depth = (ls_z/HALF + 1)/2,
    //       i.e. the z row halved and +0.5 in column 3 — clip.z IS the
    //       depth (w=1), on both the write and the sample side.
    let h = SHADOW_HALF * 256.0;
    // column i = the images of basis vector i (col-major mat4x4)
    let vp = [
        r.0 / h, u.0 / h, fwd.0 / (2.0 * h), 0.0, // column 0 (world x)
        r.1 / h, u.1 / h, fwd.1 / (2.0 * h), 0.0, // column 1 (world y)
        r.2 / h, u.2 / h, fwd.2 / (2.0 * h), 0.0, // column 2 (world z)
        0.0,     0.0,     0.5,               1.0, // column 3: depth + 0.5
    ];
    LightU {
        vp,
        sun: [l.0, l.1, l.2, 0.0],
        params: [SHADOW_BIAS, 0.0, 0.0, 0.0],
    }
}

unsafe fn build_gpu(
    device: wgpu::Device,
    queue: wgpu::Queue,
    eng: &Engine,
    n_sprites: u32,
    atlas: Option<&AtlasInfo>,
) -> Result<Gpu, String> {
    let sw = (eng.screen_w)().max(1) as u32;
    let sh = (eng.screen_h)().max(1) as u32;

    // ---- static sprite tables: one vertex buffer, per-sprite slices ----
    // v29 paths bake in HERE (host-side copies only; hashed bytes untouched):
    //   * ATLAS sprites: the uv bytes of the GPU copy are REWRITTEN to
    //     page-normalized coords from the sprite's local bbox and its
    //     ATLS rect — the "uv bytes finally carry meaning" form. On the
    //     CPU the same bytes still mean pattern coords (dual reading of
    //     the same wire format, documented).
    //   * PGX sprites: the cart's poly rows are REPLACED by rect quads
    //     built from the PGX1 payload, mapped onto the poly's local bbox
    //     — "the texture becomes geometry", literally.
    let mut vrows: Vec<GpuVert> = Vec::new();
    let mut sprite_base = Vec::new(); // (first_row, nv) per sprite
    let mut has_rect = vec![false; n_sprites as usize];
    for s in 0..n_sprites {
        let nv = (eng.sprite_vert_count)(s);
        if nv < 0 {
            return Err(format!("sprite_vert_count({}) = {}", s, nv));
        }
        let nv = nv as u32;
        sprite_base.push((vrows.len() as u32, nv));
        if nv == 0 {
            continue;
        }
        let src = (eng.sprite_verts)(s);
        // read the cart rows first (needed for bbox on every path)
        let mut cart: Vec<GpuVert> = Vec::with_capacity(nv as usize);
        for i in 0..nv {
            let b = src.add(i as usize * 14);
            let rd16 = |o: usize| u16::from_le_bytes([*b.add(o), *b.add(o + 1)]);
            let rd32 = |o: usize| {
                u32::from_le_bytes([*b.add(o), *b.add(o + 1), *b.add(o + 2), *b.add(o + 3)])
            };
            cart.push(GpuVert {
                x: rd16(0) as i16 as i32,
                y: rd16(2) as i16 as i32,
                u: rd16(4) as u32,
                v: rd16(6) as u32,
                rgba: rd32(8),
                tok: rd16(12) as u32,
            });
        }
        let (bx0, bx1, by0, by1) = cart.iter().fold(
            (i32::MAX, i32::MIN, i32::MAX, i32::MIN),
            |acc, v| {
                (
                    acc.0.min(v.x),
                    acc.1.max(v.x),
                    acc.2.min(v.y),
                    acc.3.max(v.y),
                )
            },
        );
        let spr_u16 = s as u16;
        if let Some(a) = atlas {
            if let Some(p) = a.pgx.get(&spr_u16) {
                // PGX: rect quads mapped onto the poly's local bbox
                let bw = (bx1 - bx0).max(1) as f64;
                let bh = (by1 - by0).max(1) as f64;
                let iw = p.w.max(1) as f64;
                let ih = p.h.max(1) as f64;
                let mapx = |x: u16| (bx0 as f64 + x as f64 / iw * bw).round() as i32;
                let mapy = |y: u16| (by0 as f64 + y as f64 / ih * bh).round() as i32;
                let mut nv_out = 0u32;
                for r in &p.rects {
                    let c = p.palette[r.4 as usize] as [u8; 4];
                    let rgba = ((c[0] as u32) << 24)
                        | ((c[1] as u32) << 16)
                        | ((c[2] as u32) << 8)
                        | c[3] as u32;
                    let x0 = mapx(r.0);
                    let y0 = mapy(r.1);
                    let x1 = mapx(r.0 + r.2);
                    let y1 = mapy(r.1 + r.3);
                    let q = [
                        (x0, y0),
                        (x1, y0),
                        (x1, y1),
                        (x0, y0),
                        (x1, y1),
                        (x0, y1),
                    ];
                    for (qx, qy) in q {
                        vrows.push(GpuVert {
                            x: qx,
                            y: qy,
                            u: 0,
                            v: 0,
                            rgba,
                            tok: 0,
                        });
                        nv_out += 1;
                    }
                }
                // the PGX path replaces the slice: fix the sprite_base entry
                let (first, _) = sprite_base.pop().unwrap();
                sprite_base.push((first, nv_out));
                continue;
            }
            if let Some(rect) = a.rects.get(&spr_u16) {
                // ATLAS: rewrite uv to page-normalized coords
                has_rect[s as usize] = true;
                let bw = (bx1 - bx0).max(1) as f64;
                let bh = (by1 - by0).max(1) as f64;
                let pw = a.pw as f64;
                let ph = a.ph as f64;
                for v in cart.iter_mut() {
                    let fx = (v.x - bx0) as f64 / bw;
                    let fy = (v.y - by0) as f64 / bh;
                    let px = rect[0] as f64 + fx * rect[2] as f64;
                    let py = rect[1] as f64 + fy * rect[3] as f64;
                    v.u = ((px / pw) * 65535.0).round().clamp(0.0, 65535.0) as u32;
                    v.v = ((py / ph) * 65535.0).round().clamp(0.0, 65535.0) as u32;
                }
                if std::env::var("LILA_GPU_DEBUG").is_ok() {
                    eprintln!(
                        "[dbg] sprite {} rect {:?} bbox x[{},{}] y[{},{}] uv[0]=({},{})",
                        s, rect, bx0, bx1, by0, by1, cart[0].u, cart[0].v
                    );
                }
            }
        }
        vrows.extend(cart);
    }
    let verts = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("sprite-verts"),
        contents: bytemuck::cast_slice(&vrows),
        usage: wgpu::BufferUsages::VERTEX,
    });
    // ------------------------------------------------------------------
    // uniform + instance + raw buffers
    // ------------------------------------------------------------------
    let (pw, ph) = match atlas {
        Some(a) => (a.pw, a.ph),
        None => (1, 1),
    };
    let frame_u = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("frame-u"),
        contents: bytemuck::bytes_of(&FrameU {
            w: sw as i32,
            h: sh as i32,
            pw: pw as i32,
            ph: ph as i32,
        }),
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
    });

    // instance buffer: worst case = engine MAX_INSTANCES for this profile.
    // Read the real ceiling from the feed itself is not exposed; allocate
    // generously (8192) and grow if a frame needs more.
    let inst_capacity: u32 = 8192;
    let inst = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("instances"),
        size: inst_capacity as u64 * std::mem::size_of::<GpuInst>() as u64,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });

    let raw_capacity: u32 = 4096 * MAX_SPRITE_VERTS; // worst-case fallback staging
    let raw = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("raw-expansion"),
        size: raw_capacity as u64 * std::mem::size_of::<RawVert>() as u64,
        usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });

    // ---- v33: the mesh pass resources ----
    // Shared geometry buffers (lazy per (v,uv,i) triple, once per cart);
    // instance storage (per frame); oracle fallback staging (per frame);
    // the depth target. All sized generously — overflow degrades to the
    // oracle path loudly (stats report it), never silently.
    let mesh_verts = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("mesh-verts"),
        size: MESH_VERT_CAP as u64 * std::mem::size_of::<GpuMeshVert>() as u64,
        usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let mesh_idx = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("mesh-idx"),
        size: MESH_IDX_CAP as u64 * 4,
        usage: wgpu::BufferUsages::INDEX | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let mesh_inst = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("mesh-insts"),
        size: MESH_INST_CAP as u64 * std::mem::size_of::<GpuMeshInst>() as u64,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let mesh_raw = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("mesh-raw"),
        size: MESH_RAW_CAP as u64 * std::mem::size_of::<RawVert>() as u64,
        usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let depth = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("mesh-depth"),
        size: wgpu::Extent3d { width: sw, height: sh, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Depth24Plus,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
        view_formats: &[],
    });

    let bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("bgl"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::VERTEX,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    // v29: FrameU grew to 16 bytes (w, h, pw, ph)
                    min_binding_size: wgpu::BufferSize::new(16),
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::VERTEX,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Storage { read_only: true },
                    has_dynamic_offset: false,
                    min_binding_size: None,
                },
                count: None,
            },
            // v33: the mesh instance storage (vs_mesh, same group as sprites)
            wgpu::BindGroupLayoutEntry {
                binding: 2,
                visibility: wgpu::ShaderStages::VERTEX,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Storage { read_only: true },
                    has_dynamic_offset: false,
                    min_binding_size: None,
                },
                count: None,
            },
        ],
    });
    let bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("bg"),
        layout: &bgl,
        entries: &[
            wgpu::BindGroupEntry {
                binding: 0,
                resource: frame_u.as_entire_binding(),
            },
            wgpu::BindGroupEntry {
                binding: 1,
                resource: inst.as_entire_binding(),
            },
            wgpu::BindGroupEntry {
                binding: 2,
                resource: mesh_inst.as_entire_binding(),
            },
        ],
    });

    // ---- shader + pipelines ----
    let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("uber"),
        source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Owned(wgsl_source())),
    });

    let vb_vert = wgpu::VertexBufferLayout {
        array_stride: 24,
        step_mode: wgpu::VertexStepMode::Vertex,
        attributes: &wgpu::vertex_attr_array![
            0 => Sint32,  // x
            1 => Sint32,  // y
            2 => Uint32,  // u (rides for v29)
            3 => Uint32,  // v
            4 => Uint32,  // rgba
            5 => Uint32,  // tok
        ],
    };
    let vb_raw = vb_vert.clone();

    let blend_alpha = wgpu::BlendState {
        color: wgpu::BlendComponent {
            src_factor: wgpu::BlendFactor::SrcAlpha,
            dst_factor: wgpu::BlendFactor::OneMinusSrcAlpha,
            operation: wgpu::BlendOperation::Add,
        },
        // the CPU raster never composites fb alpha (putPx writes RGB only);
        // replace keeps the readback deterministic (last draw's alpha).
        alpha: wgpu::BlendComponent::REPLACE,
    };
    let blend_add = wgpu::BlendState {
        color: wgpu::BlendComponent {
            src_factor: wgpu::BlendFactor::SrcAlpha,
            dst_factor: wgpu::BlendFactor::One,
            operation: wgpu::BlendOperation::Add,
        },
        alpha: wgpu::BlendComponent::REPLACE,
    };

    let mk = |entry: &str,
              fs_entry: &str,
              layouts: &[Option<wgpu::VertexBufferLayout>],
              blend: wgpu::BlendState,
              tex_bgl: Option<&wgpu::BindGroupLayout>,
              depth: Option<wgpu::DepthStencilState>| {
        device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some(entry),
            layout: Some(&device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some("pl"),
                bind_group_layouts: &[Some(&bgl), tex_bgl],
                immediate_size: 0,
            })),
            vertex: wgpu::VertexState {
                module: &module,
                entry_point: Some(entry),
                compilation_options: Default::default(),
                buffers: layouts,
            },
            fragment: Some(wgpu::FragmentState {
                module: &module,
                entry_point: Some(fs_entry),
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState {
                    format: wgpu::TextureFormat::Rgba8Unorm,
                    blend: Some(blend),
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            primitive: wgpu::PrimitiveState {
                // the CPU raster has no winding constraint (2x-space CCW
                // normalization is a fill-precision device, not a cull rule)
                cull_mode: None,
                ..Default::default()
            },
            depth_stencil: depth,
            multisample: Default::default(),
            multiview_mask: None,
            cache: None,
        })
    };

    let pipe_alpha = mk("vs_inst", "fs_main", &[Some(vb_vert.clone())], blend_alpha, None, None);
    let pipe_add = mk("vs_inst", "fs_main", &[Some(vb_vert.clone())], blend_add, None, None);
    let pipe_raw_alpha = mk("vs_raw", "fs_main", &[Some(vb_raw.clone())], blend_alpha, None, None);
    let pipe_raw_add = mk("vs_raw", "fs_main", &[Some(vb_raw)], blend_add, None, None);

    // v33: the mesh ORACLE fallback pipeline — atlas-independent (fs_main
    // is flat; the rows are pre-transformed screen-space tris). It must
    // exist even for flat carts: mesh instances without an installed rect
    // always take this path (the all-fallback case).
    let depth_mraw = wgpu::DepthStencilState {
        format: wgpu::TextureFormat::Depth24Plus,
        depth_write_enabled: Some(false),
        depth_compare: Some(wgpu::CompareFunction::Always),
        stencil: Default::default(),
        bias: Default::default(),
    };
    let pipe_mraw = mk(
        "vs_raw",
        "fs_main",
        &[Some(vb_vert.clone())],
        blend_alpha,
        None,
        Some(depth_mraw),
    );

    // ---- v29: the atlas page as a real GPU texture (one upload, whole run) ----
    let mut tex_bg = None;
    let mut pipe_tex_alpha = None;
    let mut pipe_tex_add = None;
    // v33: the mesh pipelines live inside the atlas arm — they need the
    // atlas texture binding (fs_tex samples the page). The ORACLE fallback
    // pipeline is atlas-independent (built above).
    let mut pipe_mesh: Option<wgpu::RenderPipeline> = None;

    // v29: the atlas bind group layout — atlas-INDEPENDENT (just binding
    // types), hoisted out of the atlas arm so the v35 shadow pipeline can
    // share the main module's 3-group structure (its group 1 binds the
    // atlas layout, unused in the depth-only pass)
    let tex_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("bgl-tex"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Float { filterable: true },
                    multisampled: false,
                    view_dimension: wgpu::TextureViewDimension::D2,
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                count: None,
            },
        ],
    });

    // ---- v35: the sun + one shadow cascade (atlas-independent resources) ----
    // The light rig is FIXED (the engine's v16 sun) — one uniform write at
    // build, never touched again. The shadow map is a render target AND a
    // sampled texture; the two passes that touch it are on one encoder in
    // a fixed order (light pass first, mesh pass samples), so the implicit
    // barriers cover the transition.
    let vb_mesh = wgpu::VertexBufferLayout {
        array_stride: 20,
        step_mode: wgpu::VertexStepMode::Vertex,
        attributes: &wgpu::vertex_attr_array![
            0 => Sint32,  // x (Q24.8 local)
            1 => Sint32,  // y
            2 => Sint32,  // z
            3 => Uint32,  // u (0..65535 sprite-local normalized)
            4 => Uint32,  // v
        ],
    };
    let light_ubuf = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("light-rig"),
        size: std::mem::size_of::<LightU>() as u64,
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let rig = light_rig();
    queue.write_buffer(&light_ubuf, 0, bytemuck::bytes_of(&rig));
    // the SHADOW pass's group 2: the light uniform ALONE (the main module
    // declares light at group 2 binding 0 — the shadow pipeline shares the
    // lit mesh pipeline's group structure, but its group 2 must NOT bind
    // the shadow map: this pass RENDERS to it, and a texture cannot be
    // sampled and attached in the same pass)
    let light2_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("bgl-light2"),
        entries: &[wgpu::BindGroupLayoutEntry {
            binding: 0,
            visibility: wgpu::ShaderStages::VERTEX,
            ty: wgpu::BindingType::Buffer {
                ty: wgpu::BufferBindingType::Uniform,
                has_dynamic_offset: false,
                min_binding_size: std::num::NonZeroU64::new(96),
            },
            count: None,
        }],
    });
    let light2_bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("bg-light2"),
        layout: &light2_bgl,
        entries: &[wgpu::BindGroupEntry {
            binding: 0,
            resource: light_ubuf.as_entire_binding(),
        }],
    });
    let shadow_tex = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("shadow-map"),
        size: wgpu::Extent3d {
            width: SHADOW_RES,
            height: SHADOW_RES,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        // Depth32Float: buffer-copyable (the debug readback) and the exact
        // f32 the shader's compare expects
        format: wgpu::TextureFormat::Depth32Float,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let shadow_view = shadow_tex.create_view(&wgpu::TextureViewDescriptor::default());
    // depth textures sample through NON-FILTERING samplers only
    let shadow_sampler = device.create_sampler(&wgpu::SamplerDescriptor {
        label: Some("shadow-nearest"),
        mag_filter: wgpu::FilterMode::Nearest,
        min_filter: wgpu::FilterMode::Nearest,
        mipmap_filter: wgpu::MipmapFilterMode::Nearest,
        ..Default::default()
    });
    // the LIT mesh pass's group 2 (main module declarations): the light
    // uniform (fs_mesh_lit projects the fragment), the map, the sampler
    let shadow_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("bgl-shadow"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: std::num::NonZeroU64::new(96),
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Depth,
                    multisampled: false,
                    view_dimension: wgpu::TextureViewDimension::D2,
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 2,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::NonFiltering),
                count: None,
            },
        ],
    });
    let shadow_bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("bg-shadow"),
        layout: &shadow_bgl,
        entries: &[
            wgpu::BindGroupEntry {
                binding: 0,
                resource: light_ubuf.as_entire_binding(),
            },
            wgpu::BindGroupEntry {
                binding: 1,
                resource: wgpu::BindingResource::TextureView(&shadow_view),
            },
            wgpu::BindGroupEntry {
                binding: 2,
                resource: wgpu::BindingResource::Sampler(&shadow_sampler),
            },
        ],
    });
    // the depth-only light pass: vertex-only pipeline (no fragment stage,
    // no color targets), same mesh vertex layout, SAME MODULE as vs_mesh
    // (the separate-module zero-attributes trap — see vs_shadow's comment).
    // Layout [bgl, tex_bgl, light2_bgl]: groups 0+2 carry the data, group 1
    // is the atlas (bound but unused — the layout exists to match the main
    // module's declaration set; the shadow pass only runs with an atlas).
    // Written DEPTH stays in the map (Store — the mesh pass samples after).
    let pipe_shadow = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("vs_shadow"),
        layout: Some(&device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("pl-shadow"),
            bind_group_layouts: &[Some(&bgl), Some(&tex_bgl), Some(&light2_bgl)],
            immediate_size: 0,
        })),
        vertex: wgpu::VertexState {
            module: &module,
            entry_point: Some("vs_shadow"),
            compilation_options: Default::default(),
            buffers: &[Some(vb_mesh.clone())],
        },
        fragment: None, // depth-only
        primitive: wgpu::PrimitiveState {
            cull_mode: None, // both windings cast (the mesh pass renders both)
            ..Default::default()
        },
        depth_stencil: Some(wgpu::DepthStencilState {
            format: wgpu::TextureFormat::Depth32Float,
            depth_write_enabled: Some(true),
            depth_compare: Some(wgpu::CompareFunction::Less),
            stencil: Default::default(),
            bias: Default::default(),
        }),
        multisample: Default::default(),
        multiview_mask: None,
        cache: None,
    });
    let mut pipe_mesh_lit: Option<wgpu::RenderPipeline> = None;

    if let Some(a) = atlas {
        if !a.rects.is_empty() && !a.page.is_empty() {
            let tex = device.create_texture_with_data(
                &queue,
                &wgpu::TextureDescriptor {
                    label: Some("atlas-page"),
                    size: wgpu::Extent3d {
                        width: a.pw,
                        height: a.ph,
                        depth_or_array_layers: 1,
                    },
                    mip_level_count: 1,
                    sample_count: 1,
                    dimension: wgpu::TextureDimension::D2,
                    format: wgpu::TextureFormat::Rgba8Unorm,
                    usage: wgpu::TextureUsages::TEXTURE_BINDING
                        | wgpu::TextureUsages::COPY_DST
                        | wgpu::TextureUsages::COPY_SRC,
                    view_formats: &[],
                },
                wgpu::util::TextureDataOrder::LayerMajor,
                &a.page,
            );
            let view = tex.create_view(&wgpu::TextureViewDescriptor::default());
            // NEAREST: the bootstrap is pixel-exact by design; bilinear
            // hosts grow the packer's pad (see forge/texture.rs)
            let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
                label: Some("atlas-nearest"),
                mag_filter: wgpu::FilterMode::Nearest,
                min_filter: wgpu::FilterMode::Nearest,
                mipmap_filter: wgpu::MipmapFilterMode::Nearest,
                ..Default::default()
            });
            let bg_tex = device.create_bind_group(&wgpu::BindGroupDescriptor {
                label: Some("bg-tex"),
                layout: &tex_bgl,
                entries: &[
                    wgpu::BindGroupEntry {
                        binding: 0,
                        resource: wgpu::BindingResource::TextureView(&view),
                    },
                    wgpu::BindGroupEntry {
                        binding: 1,
                        resource: wgpu::BindingResource::Sampler(&sampler),
                    },
                ],
            });
            pipe_tex_alpha = Some(mk(
                "vs_tex",
                "fs_tex",
                &[Some(vb_vert.clone())],
                blend_alpha,
                Some(&tex_bgl),
                None,
            ));
            pipe_tex_add = Some(mk(
                "vs_tex",
                "fs_tex",
                &[Some(vb_vert.clone())],
                blend_add,
                Some(&tex_bgl),
                None,
            ));

            // ---- v33: the mesh pipelines (same tex_bgl — fs_tex samples) ----
            // textured path: depth-tested (nearer wins, depth written),
            // the zbuf3d knob doctrine. The oracle fallback pipeline is
            // depth-Always/write-OFF: the expand oracle already painter-
            // sorted its rows; drawing them in order preserves that (the
            // v28 mixed-token doctrine, mesh edition).
            let depth_mesh = wgpu::DepthStencilState {
                format: wgpu::TextureFormat::Depth24Plus,
                depth_write_enabled: Some(true),
                depth_compare: Some(wgpu::CompareFunction::Less),
                stencil: Default::default(),
                bias: Default::default(),
            };
            pipe_mesh = Some(mk(
                "vs_mesh",
                "fs_tex",
                &[Some(vb_mesh.clone())],
                blend_alpha,
                Some(&tex_bgl),
                Some(depth_mesh.clone()),
            ));
            // v35: the SUN+SHADOW textured path — same vertex buffers, same
            // depth doctrine, one more bind group (the light rig + the map).
            // Selected per frame when the host runs with --light3d.
            pipe_mesh_lit = Some(
                device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                    label: Some("vs_mesh_lit"),
                    layout: Some(&device.create_pipeline_layout(
                        &wgpu::PipelineLayoutDescriptor {
                            label: Some("pl-mesh-lit"),
                            bind_group_layouts: &[Some(&bgl), Some(&tex_bgl), Some(&shadow_bgl)],
                            immediate_size: 0,
                        },
                    )),
                    vertex: wgpu::VertexState {
                        module: &module,
                        entry_point: Some("vs_mesh_lit"),
                        compilation_options: Default::default(),
                        buffers: &[Some(vb_mesh.clone())],
                    },
                    fragment: Some(wgpu::FragmentState {
                        module: &module,
                        entry_point: Some("fs_mesh_lit"),
                        compilation_options: Default::default(),
                        targets: &[Some(wgpu::ColorTargetState {
                            format: wgpu::TextureFormat::Rgba8Unorm,
                            blend: Some(blend_alpha),
                            write_mask: wgpu::ColorWrites::ALL,
                        })],
                    }),
                    primitive: wgpu::PrimitiveState {
                        cull_mode: None,
                        ..Default::default()
                    },
                    depth_stencil: Some(depth_mesh),
                    multisample: Default::default(),
                    multiview_mask: None,
                    cache: None,
                }),
            );
            tex_bg = Some(bg_tex);

            // probe discipline: verify the UPLOAD round-tripped before any
            // sampling gets blamed — copy the page back and compare bytes
            {
                let sz = a.page.len() as u64;
                let rb = device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some("atlas-verify"),
                    size: sz,
                    usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
                    mapped_at_creation: false,
                });
                let mut enc = device
                    .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
                enc.copy_texture_to_buffer(
                    tex.as_image_copy(),
                    wgpu::TexelCopyBufferInfo {
                        buffer: &rb,
                        layout: wgpu::TexelCopyBufferLayout {
                            offset: 0,
                            bytes_per_row: Some(a.pw * 4),
                            rows_per_image: Some(a.ph),
                        },
                    },
                    wgpu::Extent3d {
                        width: a.pw,
                        height: a.ph,
                        depth_or_array_layers: 1,
                    },
                );
                queue.submit([enc.finish()]);
                let slice = rb.slice(..);
                slice.map_async(wgpu::MapMode::Read, |_| {});
                device
                    .poll(wgpu::PollType::Wait {
                        submission_index: None,
                        timeout: None,
                    })
                    .map_err(|e| format!("atlas-verify poll: {:?}", e))?;
                let mapped = slice
                    .get_mapped_range()
                    .map_err(|e| format!("atlas-verify map: {:?}", e))?;
                if mapped.as_ref() != a.page.as_slice() {
                    let first = mapped
                        .iter()
                        .zip(a.page.iter())
                        .position(|(x, y)| x != y)
                        .unwrap_or(usize::MAX);
                    return Err(format!(
                        "atlas upload round-trip FAILED (first diff at byte {})",
                        first
                    ));
                }
                println!("[atlas] upload round-trip verified ({} bytes)", sz);
            }
        }
    }

    // ---- offscreen target + readback ----
    let target = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("target"),
        size: wgpu::Extent3d {
            width: sw,
            height: sh,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let row_bytes = ((sw as usize * 4 + 255) / 256) * 256;
    let readback = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("readback"),
        size: (row_bytes * sh as usize) as u64,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });

    Ok(Gpu {
        device,
        queue,
        bg,
        verts,
        inst,
        raw,
        target,
        readback,
        pipe_alpha,
        pipe_add,
        pipe_raw_alpha,
        pipe_raw_add,
        tex_bg,
        pipe_tex_alpha,
        pipe_tex_add,
        has_rect,
        sprite_base,
        sw,
        sh,
        row_bytes,
        inst_capacity,
        mesh_verts,
        mesh_idx,
        mesh_inst,
        mesh_raw,
        depth,
        pipe_mesh,
        pipe_mraw: Some(pipe_mraw),
        mesh_geo: HashMap::new(),
        mesh_vert_cursor: 0,
        mesh_idx_cursor: 0,
        mesh_inst_capacity: MESH_INST_CAP,
        // v35: the cascade
        light2_bg,
        shadow_view,
        shadow_bg: Some(shadow_bg),
        pipe_shadow,
        pipe_mesh_lit,
        shadow_last_sig: None,
    })
}


fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

// ---------------------------------------------------------------------------
// per-frame render
// ---------------------------------------------------------------------------

struct FrameOut {
    hash: u64,
    pixels: Vec<u8>, // packed RGBA rows, w*4 per row
    ni: u32,
    nb: u32,
    gpu_draws: u32,
    raw_batches: u32,
    dropped: u32,
    upload_inst: usize,  // bytes (24B-aligned rows)
    upload_raw: usize,
    stream_verts: u32,   // the raw stream's vert count (the 14B compatibility feed)
    // ---- v33: the mesh feed ----
    mesh_count: u32,
    mesh_batches: u32,
    mesh_gpu_draws: u32,     // textured instanced draw_indexed calls
    mesh_oracle_rows: u32,  // fallback RawVert rows expanded via the oracle
    mesh_dropped: u32,
    upload_mesh_inst: usize, // 64B rows
    /// v34: geometry ranges whose LIVE content differed from the snapshot
    /// this frame (the skinv-rig re-uploads; 0 = static frame)
    mesh_reuploads: u32,
    /// v35: instanced draws the light pass rendered this frame (the same
    /// mesh_draws the camera pass draws — every texturable batch casts)
    shadow_draws: u32,
    /// v35: 1 when the shadow map re-rendered this frame (first frame, a
    /// geometry upload, or a MODEL-transform change), 0 when content-
    /// tracked clean (a camera-only frame — the light rig is world-fixed).
    /// 0-forever = the vacuous shadow; 1-on-static = over-firing.
    shadow_updates: u32,
}

/// Token-uniformity per sprite, computed ONCE at build time from the same
/// vert tables the GPU consumes (mixed-token sprites = the honest fallback).
unsafe fn sprite_token_uniform(eng: &Engine, n_sprites: u32) -> Vec<bool> {
    let mut out = Vec::with_capacity(n_sprites as usize);
    for s in 0..n_sprites {
        let nv = (eng.sprite_vert_count)(s).max(0) as u32;
        let src = (eng.sprite_verts)(s);
        let mut uniform = true;
        if nv > 0 {
            let t0 = u16::from_le_bytes([*src.add(12), *src.add(13)]);
            for i in 1..nv {
                let b = src.add(i as usize * 14);
                let t = u16::from_le_bytes([*b.add(12), *b.add(13)]);
                if t != t0 {
                    uniform = false;
                    break;
                }
            }
        }
        out.push(uniform);
    }
    out
}

/// v33: upload one (v_arr, uv_arr, i_arr) triple's geometry (lazy on first
/// encounter; the arrays plane is the same one the expand oracle reads
/// live). nv/ni derive EXACTLY like expandMeshInstance — capacity-based —
/// so the host's geometry matches the oracle's view of the mesh (the 48B
/// record's lossless-encoding domain). None = the triple cannot be uploaded
/// (bad ids, empty mesh, buffer full) and the whole batch falls back to the
/// oracle path.
///
/// v34 sync — the same-frame-live contract honored from the host chair:
///   * unseen key            -> append at the cursors, upload, snapshot
///   * snapshot == live rows -> reuse the range (static geometry: the v33
///                              "upload once per cart" behavior, unchanged)
///   * snapshot != live rows -> write_buffer over the SAME range (the skinv
///                              case: the rig moved; a stale cache is the
///                              bug this sync exists to kill)
/// Returns (range, content_changed). None = the triple cannot upload at all
/// (short/failed buffers — the honest oracle fallback, never silent).
/// The content compare is memcmp-exact over the built rows — the same bytes
/// that would be uploaded — so there is no hash-collision class and no
/// engine-side dirty-bit ABI. Cost: O(cells) reads per mesh per frame
/// (768-vert worst case ~18KB — microseconds, and the host already repacks
/// every instance row per frame).
unsafe fn ensure_mesh_geo(
    gpu: &mut Gpu,
    eng: &Engine,
    v: u16,
    uv: u16,
    i: u16,
) -> Option<(MeshRange, bool)> {
    let key = (v, uv, i);
    // derive like the oracle: nv = min(768, cap_v/3, cap_uv/2); ni = cap_i floored to 3
    let cv = (eng.array_cells)(v as u32);
    let cuv = (eng.array_cells)(uv as u32);
    let ci = (eng.array_cells)(i as u32);
    if cv < 0 || cuv < 0 || ci < 0 {
        return None;
    }
    let cv = cv as u32;
    let cuv = cuv as u32;
    let ci = ci as u32;
    let mut nv = 768u32; // MAX3D_VERTS
    nv = nv.min(cv / 3).min(cuv / 2);
    let mut ni = ci;
    ni -= ni % 3;
    if nv < 3 || ni < 3 {
        return None; // empty mesh — nothing to upload, nothing to draw
    }
    let vptr = (eng.array_ptr)(v as u32);
    let uvptr = (eng.array_ptr)(uv as u32);
    let iptr = (eng.array_ptr)(i as u32);
    if vptr.is_null() || uvptr.is_null() || iptr.is_null() {
        return None;
    }
    let rd32 = |p: *const u8, o: usize| {
        u32::from_le_bytes([
            *p.add(o),
            *p.add(o + 1),
            *p.add(o + 2),
            *p.add(o + 3),
        ])
    };
    // the CURRENT rows, read from the live arrays (the rig's pose this frame)
    let mut rows: Vec<GpuMeshVert> = Vec::with_capacity(nv as usize);
    for k in 0..nv as usize {
        rows.push(GpuMeshVert {
            x: rd32(vptr, k * 12) as i32,
            y: rd32(vptr, k * 12 + 4) as i32,
            z: rd32(vptr, k * 12 + 8) as i32,
            u: rd32(uvptr, k * 8),
            v: rd32(uvptr, k * 8 + 4),
        });
    }
    let mut idx: Vec<u32> = Vec::with_capacity(ni as usize);
    for k in 0..ni as usize {
        idx.push(rd32(iptr, k * 4));
    }
    if let Some(g) = gpu.mesh_geo.get(&key) {
        if g.vrows == rows && g.idx == idx {
            return Some((g.range, false)); // static — the range stands
        }
        // ANIMATED content: re-upload over the same range (nv/ni are
        // capacity-derived and capacities are comptime — the range cannot
        // have moved for this key)
        let range = g.range;
        gpu.queue.write_buffer(
            &gpu.mesh_verts,
            range.voff as u64 * std::mem::size_of::<GpuMeshVert>() as u64,
            bytemuck::cast_slice(&rows),
        );
        gpu.queue.write_buffer(&gpu.mesh_idx, range.ioff as u64 * 4, bytemuck::cast_slice(&idx));
        gpu.mesh_geo.insert(
            key,
            MeshGeo {
                range,
                vrows: rows,
                idx,
            },
        );
        return Some((range, true));
    }
    if gpu.mesh_vert_cursor + nv > MESH_VERT_CAP || gpu.mesh_idx_cursor + ni > MESH_IDX_CAP {
        return None; // buffer full — honest fallback, never silent
    }
    let voff = gpu.mesh_vert_cursor;
    let ioff = gpu.mesh_idx_cursor;
    gpu.queue.write_buffer(
        &gpu.mesh_verts,
        voff as u64 * std::mem::size_of::<GpuMeshVert>() as u64,
        bytemuck::cast_slice(&rows),
    );
    gpu.queue.write_buffer(&gpu.mesh_idx, ioff as u64 * 4, bytemuck::cast_slice(&idx));
    gpu.mesh_vert_cursor += nv;
    gpu.mesh_idx_cursor += ni;
    let range = MeshRange { voff, nv, ioff, ni };
    gpu.mesh_geo.insert(
        key,
        MeshGeo {
            range,
            vrows: rows,
            idx,
        },
    );
    Some((range, false))
}

unsafe fn render_frame(
    gpu: &mut Gpu,
    eng: &Engine,
    uniform: &[bool],
    light: bool,
) -> Result<FrameOut, String> {
    let (ni, _raw_order, nb, batches, sorted) = eng.drawlist();
    let dropped = (eng.dl_dropped_frame)();

    if ni > gpu.inst_capacity {
        return Err(format!(
            "instance overflow: {} > capacity {} (grow inst_capacity for this profile)",
            ni, gpu.inst_capacity
        ));
    }

    // repack the sorted instances (20B ABI rows) into 24B GPU rows
    let mut rows: Vec<GpuInst> = Vec::with_capacity(ni as usize);
    for s in &sorted {
        rows.push(GpuInst {
            bx: s.bx,
            by: s.by,
            scale: s.scale,
            rgba: s.rgba,
            sprite: s.sprite as u32,
            rot: s.rot as i32,
        });
    }
    gpu.queue
        .write_buffer(&gpu.inst, 0, bytemuck::cast_slice(&rows));

    // pre-pass: expand mixed-token batches through the oracle, keeping
    // per-batch staging layout (batch painter order; stream order within a
    // token group; flat group first, glow group second — the documented
    // arcade case, see the module doc)
    let mut raw_alpha: Vec<RawVert> = Vec::new();
    let mut raw_add: Vec<RawVert> = Vec::new();
    let mut raw_batches = 0u32;
    // per MIXED batch, in batch order: (alpha_first, alpha_n, add_first, add_n)
    // indexing the concatenated group arrays
    let mut raw_layout: Vec<(u32, u32, u32, u32)> = Vec::new();
    for b in &batches {
        let spr = b.sprite as usize;
        if spr >= uniform.len() || uniform[spr] {
            continue;
        }
        raw_batches += 1;
        let a0 = raw_alpha.len() as u32;
        let d0 = raw_add.len() as u32;
        let mut an = 0u32;
        let mut dn = 0u32;
        for i in b.first..b.first + b.count {
            let mut buf = [0u8; MAX_SPRITE_VERTS as usize * 14];
            let n = (eng.dl_expand)(i, buf.as_mut_ptr(), buf.len());
            if n == 0 {
                return Err(format!("expandInstance({}) returned 0", i));
            }
            for vi in 0..(n / 14) {
                let p = vi * 14;
                let rd16 = |o: usize| u16::from_le_bytes([buf[p + o], buf[p + o + 1]]);
                let rd32 = |o: usize| {
                    u32::from_le_bytes([buf[p + o], buf[p + o + 1], buf[p + o + 2], buf[p + o + 3]])
                };
                let rv = RawVert {
                    x: rd16(0) as i16 as i32,
                    y: rd16(2) as i16 as i32,
                    u: rd16(4) as u32,
                    v: rd16(6) as u32,
                    rgba: rd32(8),
                    tok: rd16(12) as u32,
                };
                if (rv.tok & 1) == 1 {
                    raw_add.push(rv);
                    dn += 1;
                } else {
                    raw_alpha.push(rv);
                    an += 1;
                }
            }
        }
        raw_layout.push((a0, an, d0, dn));
    }
    let raw_alpha_count = raw_alpha.len() as u32;
    let raw_add_count = raw_add.len() as u32;
    if (raw_alpha_count + raw_add_count) as u64 * 24 > gpu.raw.size() {
        return Err("raw staging overflow".into());
    }
    if raw_alpha_count > 0 {
        gpu.queue
            .write_buffer(&gpu.raw, 0, bytemuck::cast_slice(&raw_alpha));
    }
    if raw_add_count > 0 {
        gpu.queue.write_buffer(
            &gpu.raw,
            (raw_alpha_count as u64) * 24,
            bytemuck::cast_slice(&raw_add),
        );
    }

    // ------------------------------------------------------------------
    // v33: the mesh FEED — built BEFORE the encoder (v35: the shadow pass
    // needs the draw list + instance rows before any pass is recorded;
    // queue write_buffers execute at submit time, so building the feed
    // early is semantically identical to the old between-the-passes spot).
    // Texturable batches draw instanced + depth-tested later; wire/rectless/
    // upload-failed instances become oracle-expanded pre-transformed rows.
    // ------------------------------------------------------------------
    let (nm, mesh_raw_order, mnb, mbatches, msorted) = eng.meshlist();
    let mesh_dropped = (eng.mesh_dropped_frame)();
    let mut mesh_gpu_draws = 0u32;
    let mut mesh_reuploads = 0u32;
    let mut mesh_geo_uploads = 0u32; // v35: initial + re-uploads (the shadow dirty input)
    let mut mesh_oracle_rows: Vec<RawVert> = Vec::new();
    let mut mesh_inst_rows: Vec<GpuMeshInst> = Vec::new();
    // per textured batch: (geo, inst_first_row, inst_count) in batch order
    let mut mesh_draws: Vec<(MeshRange, u32, u32)> = Vec::new();

    if nm > 0 {
        if gpu.pipe_mesh.is_none() {
            // no atlas installed: EVERY mesh instance goes through the
            // oracle (the textured path needs the page — flat carts are
            // the documented all-fallback case)
            for r in &mesh_raw_order {
                expand_mesh_oracle(eng, r, &mut mesh_oracle_rows)?;
            }
        } else if mnb == 0 {
            // batch table overflow (documented shape): raw capture order
            for r in &mesh_raw_order {
                expand_mesh_oracle(eng, r, &mut mesh_oracle_rows)?;
            }
        } else {
            for b in &mbatches {
                // key = (v<<24)|(uv<<16)|(i<<8)|tex
                let v = (b.key >> 24) as u16;
                let uv = ((b.key >> 16) & 0xFF) as u16;
                let i = ((b.key >> 8) & 0xFF) as u16;
                let tex = (b.key & 0xFF) as u16;
                // a batch is texturable iff: the tex has an installed rect
                // and NO instance is a wireframe draw (alpha 0 — an
                // instanced draw cannot skip instances, so a mixed batch
                // goes wholly to the oracle: conservative and honest).
                // v34: geometry syncs ONLY for texturable batches — an
                // oracle-bound batch never draws from the GPU geometry
                // buffers, so uploading (or re-uploading) for it was pure
                // waste; the oracle reads the LIVE arrays itself.
                let rect = eng.tex_rect_of(tex);
                let any_wire = (b.first..b.first + b.count)
                    .any(|k| (msorted[k as usize].rgba & 0xFF) == 0);
                // v35: only an UNSEEN triple (the initial append) or a
                // content re-upload dirties the shadow map — the static
                // reuse path syncs every frame but uploads nothing
                let was_unseen = !gpu.mesh_geo.contains_key(&(v, uv, i));
                match (rect, any_wire) {
                    (Some(rc), false) => match ensure_mesh_geo(gpu, eng, v, uv, i) {
                        Some((g, content_changed)) => {
                            if was_unseen || content_changed {
                                mesh_geo_uploads += 1;
                            }
                            if content_changed {
                                mesh_reuploads += 1; // the rig moved THIS frame
                            }
                            let first_row = mesh_inst_rows.len() as u32;
                            for k in b.first..b.first + b.count {
                                let r = &msorted[k as usize];
                                mesh_inst_rows.push(GpuMeshInst {
                                    mx: r.mx,
                                    my: r.my,
                                    mz: r.mz,
                                    yaw: r.yaw as i32,
                                    rgba: r.rgba,
                                    camx: r.camx,
                                    camy: r.camy,
                                    camz: r.camz,
                                    camyaw: r.camyaw,
                                    campitch: r.campitch,
                                    rx: rc[0],
                                    ry: rc[1],
                                    rw: rc[2],
                                    rh: rc[3],
                                    _pad: 0,
                                });
                            }
                            mesh_draws.push((g, first_row, b.count));
                        }
                        None => {
                            // upload failed — the honest oracle fallback
                            for k in b.first..b.first + b.count {
                                let r = &msorted[k as usize];
                                expand_mesh_oracle(eng, r, &mut mesh_oracle_rows)?;
                            }
                        }
                    },
                    _ => {
                        // oracle fallback for the WHOLE batch — draw order
                        // within a batch is capture order (the sort keeps it)
                        for k in b.first..b.first + b.count {
                            let r = &msorted[k as usize];
                            expand_mesh_oracle(eng, r, &mut mesh_oracle_rows)?;
                        }
                    }
                }
            }
        }
    }

    let mesh_row_count = mesh_oracle_rows.len() as u32;
    if mesh_inst_rows.len() as u32 > gpu.mesh_inst_capacity {
        return Err(format!(
            "mesh instance overflow: {} > capacity {}",
            mesh_inst_rows.len(),
            gpu.mesh_inst_capacity
        ));
    }
    if mesh_row_count as u64 * 24 > gpu.mesh_raw.size() {
        return Err("mesh oracle staging overflow".into());
    }
    if !mesh_inst_rows.is_empty() {
        gpu.queue.write_buffer(
            &gpu.mesh_inst,
            0,
            bytemuck::cast_slice(&mesh_inst_rows),
        );
    }
    if !mesh_oracle_rows.is_empty() {
        gpu.queue.write_buffer(
            &gpu.mesh_raw,
            0,
            bytemuck::cast_slice(&mesh_oracle_rows),
        );
    }

    // record the pass: batches in first-appearance (painter) order
    let mut encoder = gpu
        .device
        .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("frame") });
    let view = gpu.target.create_view(&wgpu::TextureViewDescriptor::default());

    // ------------------------------------------------------------------
    // v35: the SHADOW PASS — the light renders before the camera passes.
    // Content-tracked like the v34 geometry: the signature is the draw
    // ranges + each row's MODEL transform (the baked camera deliberately
    // EXCLUDED — the light rig is world-fixed, so a camera-only frame
    // re-renders an identical map and stays skipped; shadow_updates is the
    // discriminator: 0-forever = the map never rendered (the vacuous
    // shadow — every probe fails), 1-on-static = over-firing).
    // ------------------------------------------------------------------
    let mut shadow_updates = 0u32;
    let mut shadow_draws = 0u32;
    if light && gpu.pipe_mesh_lit.is_some() && !mesh_draws.is_empty() {
        let mut sig: Vec<u8> = Vec::with_capacity(16 + mesh_draws.len() * 24 + mesh_inst_rows.len() * 16);
        sig.extend_from_slice(&(mesh_draws.len() as u32).to_le_bytes());
        for (g, first_row, count) in &mesh_draws {
            sig.extend_from_slice(&g.voff.to_le_bytes());
            sig.extend_from_slice(&g.nv.to_le_bytes());
            sig.extend_from_slice(&g.ioff.to_le_bytes());
            sig.extend_from_slice(&g.ni.to_le_bytes());
            sig.extend_from_slice(&first_row.to_le_bytes());
            sig.extend_from_slice(&count.to_le_bytes());
        }
        for r in &mesh_inst_rows {
            sig.extend_from_slice(&r.mx.to_le_bytes());
            sig.extend_from_slice(&r.my.to_le_bytes());
            sig.extend_from_slice(&r.mz.to_le_bytes());
            sig.extend_from_slice(&r.yaw.to_le_bytes());
        }
        let dirty = mesh_geo_uploads > 0 || gpu.shadow_last_sig.as_deref() != Some(sig.as_slice());
        if dirty {
            let sview = gpu.shadow_view.clone();
            let mut spass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("shadow-pass"),
                color_attachments: &[], // depth-only
                depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                    view: &sview,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(1.0),
                        store: wgpu::StoreOp::Store, // sampled by the mesh pass
                    }),
                    stencil_ops: None,
                }),
                timestamp_writes: None,
                occlusion_query_set: None,
                multiview_mask: None,
            });
            spass.set_bind_group(0, &gpu.bg, &[]);
            // group 1 = the atlas (unused in this pass; the layout slot
            // exists to mirror the main module's declaration set)
            if let Some(tbg) = &gpu.tex_bg {
                spass.set_bind_group(1, tbg, &[]);
            }
            spass.set_bind_group(2, &gpu.light2_bg, &[]);
            for (g, first_row, count) in &mesh_draws {
                spass.set_pipeline(&gpu.pipe_shadow);
                let voff = g.voff as u64 * std::mem::size_of::<GpuMeshVert>() as u64;
                let vlen = g.nv as u64 * std::mem::size_of::<GpuMeshVert>() as u64;
                spass.set_vertex_buffer(0, gpu.mesh_verts.slice(voff..voff + vlen));
                let ioff = g.ioff as u64 * 4;
                let ilen = g.ni as u64 * 4;
                spass.set_index_buffer(
                    gpu.mesh_idx.slice(ioff..ioff + ilen),
                    wgpu::IndexFormat::Uint32,
                );
                spass.draw_indexed(0..g.ni, 0, *first_row..*first_row + *count);
                shadow_draws += 1;
            }
            drop(spass);
            shadow_updates = 1;
            gpu.shadow_last_sig = Some(sig);

        }
    }

    let mut rpass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
        label: Some("frame"),
        color_attachments: &[Some(wgpu::RenderPassColorAttachment {
            view: &view,
            resolve_target: None,
            ops: wgpu::Operations {
                load: wgpu::LoadOp::Clear(wgpu::Color {
                    r: CLEAR[0] as f64,
                    g: CLEAR[1] as f64,
                    b: CLEAR[2] as f64,
                    a: CLEAR[3] as f64,
                }),
                store: wgpu::StoreOp::Store,
            },
            depth_slice: None,
        })],
        depth_stencil_attachment: None,
        timestamp_writes: None,
        occlusion_query_set: None,
        multiview_mask: None,
    });
    rpass.set_bind_group(0, &gpu.bg, &[]);
    // v29: the atlas page binds once per pass; flat pipelines declare but
    // ignore it (wgpu allows unused layout entries — only usage validates)
    if let Some(tbg) = &gpu.tex_bg {
        rpass.set_bind_group(1, tbg, &[]);
    }

    let mut gpu_draws = 0u32;
    let mut raw_mixed_idx = 0usize; // walks raw_layout in batch order
    for b in &batches {
        let spr = b.sprite as usize;
        let uniform_b = spr < uniform.len() && uniform[spr];
        if uniform_b {
            let (base, nv) = gpu.sprite_base[spr];
            if nv == 0 {
                continue;
            }
            let additive = (b.token & 1) == 1;
            // v29: ATLS-installed sprites take the textured pipelines (the
            // GPU vert-table copy carries page-normalized uv); PGX and flat
            // sprites stay flat — their colors ARE their content
            let textured = gpu.has_rect.get(spr).copied().unwrap_or(false)
                && gpu.pipe_tex_alpha.is_some();
            let pipe = match (textured, additive) {
                (true, false) => gpu.pipe_tex_alpha.as_ref().unwrap(),
                (true, true) => gpu.pipe_tex_add.as_ref().unwrap(),
                (false, false) => &gpu.pipe_alpha,
                (false, true) => &gpu.pipe_add,
            };
            if std::env::var("LILA_GPU_DEBUG").is_ok() {
                eprintln!(
                    "[dbg] batch sprite {} tok {} textured {} additive {} nv {}",
                    spr, b.token, textured, additive, nv
                );
            }
            rpass.set_pipeline(pipe);
            let off = base as u64 * 24;
            let len = nv as u64 * 24;
            rpass.set_vertex_buffer(0, gpu.verts.slice(off..off + len));
            rpass.draw(0..nv, b.first..b.first + b.count);
            gpu_draws += 1;
        } else {
            let (a0, an, d0, dn) = raw_layout[raw_mixed_idx];
            raw_mixed_idx += 1;
            if an > 0 {
                rpass.set_pipeline(&gpu.pipe_raw_alpha);
                let s = a0 as u64 * 24;
                rpass.set_vertex_buffer(0, gpu.raw.slice(s..s + an as u64 * 24));
                rpass.draw(0..an, 0..1);
                gpu_draws += 1;
            }
            if dn > 0 {
                rpass.set_pipeline(&gpu.pipe_raw_add);
                let s = (raw_alpha_count as u64 + d0 as u64) * 24;
                rpass.set_vertex_buffer(0, gpu.raw.slice(s..s + dn as u64 * 24));
                rpass.draw(0..dn, 0..1);
                gpu_draws += 1;
            }
        }
    }
    drop(rpass);

    // ------------------------------------------------------------------
    // v33: the mesh pass — a SECOND render pass with its own depth buffer
    // (color LOAD keeps the sprite pass; depth clear 1.0). Textured
    // batches draw instanced + depth-tested; wire/rectless/upload-failed
    // instances draw as oracle-expanded pre-transformed triangles
    // (depth Always, no write — the oracle already painter-sorted them).
    // Composition order: sprites, then textured meshes, then oracle rows.
    // (v35: the FEED now builds before the encoder — see above — so the
    // shadow pass could render the light's view first.)
    // ------------------------------------------------------------------
    if nm > 0 && (!mesh_draws.is_empty() || mesh_row_count > 0) {
        let dview = gpu.depth.create_view(&wgpu::TextureViewDescriptor::default());
        let mut mpass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("mesh-pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &view,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Load, // keep the sprite pass
                    store: wgpu::StoreOp::Store,
                },
                depth_slice: None,
            })],
            depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                view: &dview,
                depth_ops: Some(wgpu::Operations {
                    load: wgpu::LoadOp::Clear(1.0),
                    store: wgpu::StoreOp::Discard,
                }),
                // Depth24Plus has no stencil aspect: stencil_ops MUST be
                // None (wgpu validation) — the stencil defaults live in the
                // pipeline state and are never exercised.
                stencil_ops: None,
            }),
            timestamp_writes: None,
            occlusion_query_set: None,
            multiview_mask: None,
        });
        mpass.set_bind_group(0, &gpu.bg, &[]);
        if let Some(tbg) = &gpu.tex_bg {
            mpass.set_bind_group(1, tbg, &[]);
        }
        // v35: the lit pipeline when the host runs with --light3d (the
        // group-2 light rig + shadow map bind group comes with it)
        let lit = light && gpu.pipe_mesh_lit.is_some();
        if lit {
            let sbg = gpu.shadow_bg.as_ref().unwrap();
            mpass.set_bind_group(2, sbg, &[]);
        }
        for (g, first_row, count) in &mesh_draws {
            let pipe = if lit {
                gpu.pipe_mesh_lit.as_ref().unwrap()
            } else {
                gpu.pipe_mesh.as_ref().unwrap()
            };
            mpass.set_pipeline(pipe);
            let voff = g.voff as u64 * std::mem::size_of::<GpuMeshVert>() as u64;
            let vlen = g.nv as u64 * std::mem::size_of::<GpuMeshVert>() as u64;
            mpass.set_vertex_buffer(0, gpu.mesh_verts.slice(voff..voff + vlen));
            let ioff = g.ioff as u64 * 4;
            let ilen = g.ni as u64 * 4;
            mpass.set_index_buffer(gpu.mesh_idx.slice(ioff..ioff + ilen), wgpu::IndexFormat::Uint32);
            mpass.draw_indexed(0..g.ni, 0, *first_row..*first_row + *count);
            mesh_gpu_draws += 1;
        }
        if mesh_row_count > 0 {
            let pipe = gpu.pipe_mraw.as_ref().unwrap();
            mpass.set_pipeline(pipe);
            mpass.set_vertex_buffer(0, gpu.mesh_raw.slice(..));
            mpass.draw(0..mesh_row_count, 0..1);
        }
        drop(mpass);
    }

    encoder.copy_texture_to_buffer(
        gpu.target.as_image_copy(),
        wgpu::TexelCopyBufferInfo {
            buffer: &gpu.readback,
            layout: wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(gpu.row_bytes as u32),
                rows_per_image: Some(gpu.sh),
            },
        },
        wgpu::Extent3d {
            width: gpu.sw,
            height: gpu.sh,
            depth_or_array_layers: 1,
        },
    );
    gpu.queue.submit([encoder.finish()]);

    // readback
    let slice = gpu.readback.slice(..);
    slice.map_async(wgpu::MapMode::Read, |_| {});
    gpu.device
        .poll(wgpu::PollType::Wait {
            submission_index: None,
            timeout: None,
        })
        .map_err(|e| format!("device.poll: {:?}", e))?;
    let mapped = slice.get_mapped_range().map_err(|e| format!("get_mapped_range: {:?}", e))?;
    let mut pixels = Vec::with_capacity(gpu.sw as usize * gpu.sh as usize * 4);
    for y in 0..gpu.sh as usize {
        let row = &mapped[y * gpu.row_bytes..y * gpu.row_bytes + gpu.sw as usize * 4];
        pixels.extend_from_slice(row);
    }
    drop(mapped);
    gpu.readback.unmap();

    let hash = fnv1a64(&pixels);
    let stream_verts = (eng.stream_count)();
    Ok(FrameOut {
        hash,
        pixels,
        ni,
        nb,
        gpu_draws,
        raw_batches,
        dropped,
        upload_inst: ni as usize * 24,
        upload_raw: (raw_alpha_count + raw_add_count) as usize * 24,
        stream_verts,
        mesh_count: nm,
        mesh_batches: mnb,
        mesh_gpu_draws,
        mesh_oracle_rows: mesh_row_count,
        mesh_dropped,
        upload_mesh_inst: mesh_inst_rows.len() * std::mem::size_of::<GpuMeshInst>(),
        mesh_reuploads,
        shadow_draws,
        shadow_updates,
    })
}

/// v33: expand one mesh instance through the stream-authoritative oracle
/// (lila_drawlist_mesh_expand) into pre-transformed RawVert rows — the
/// v28 mixed-token doctrine applied to meshes. Rows arrive painter-sorted
/// (the oracle re-sorts within the draw), so append order IS draw order.
/// The oracle indexes the RAW capture array; the caller may hold a sorted
/// copy, so the record's raw index is located by value match (identical
/// records expand identically — first-match is always correct).
unsafe fn expand_mesh_oracle(
    eng: &Engine,
    r: &LilaMeshInstance,
    out: &mut Vec<RawVert>,
) -> Result<(), String> {
    let nm = (eng.mesh_count)();
    let base = (eng.mesh_instances)();
    let mut idx: u32 = u32::MAX;
    for k in 0..nm {
        let p = &*base.add(k as usize);
        if p == r {
            idx = k;
            break;
        }
    }
    if idx == u32::MAX {
        return Err("mesh oracle: record not found in the raw capture array".into());
    }
    let mut buf = vec![0u8; 64512]; // the ABI's documented worst-case cap
    let n = (eng.mesh_expand)(idx, buf.as_mut_ptr(), buf.len());
    if n == 0 {
        return Err(format!(
            "mesh_expand({}) returned 0 (stale arrays? bad record?)",
            idx
        ));
    }
    for vi in 0..(n / 14) {
        let p = vi * 14;
        let rd16 = |o: usize| u16::from_le_bytes([buf[p + o], buf[p + o + 1]]);
        let rd32 = |o: usize| {
            u32::from_le_bytes([buf[p + o], buf[p + o + 1], buf[p + o + 2], buf[p + o + 3]])
        };
        out.push(RawVert {
            x: rd16(0) as i16 as i32,
            y: rd16(2) as i16 as i32,
            u: rd16(4) as u32,
            v: rd16(6) as u32,
            rgba: rd32(8),
            tok: rd16(12) as u32,
        });
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// probe gate: hand-derived expectations, replicating the CPU oracle's exact
// integer algebra (render.zig modColor + the stream's blend rules, as the
// retired CPU raster's putPx encoded them: default knobs, no dither,
// no gamma) — positions are exact at rot=0/scale=256, so INSIDE/OUTSIDE is
// bit-tight; blended VALUES differ by floor-vs-blend-unit rounding and
// get the documented tolerance.
// ---------------------------------------------------------------------------

fn chan_mul(va: u32, ca: u32) -> u32 {
    ((va * ca) >> 8).min(255)
}

/// the CPU putPx over known background bg, for the fixture's flat quads
fn cpu_blend(src: [u32; 4], bg: [u32; 4]) -> [u32; 3] {
    let a = src[3];
    if a == 255 {
        return [src[0], src[1], src[2]];
    }
    let na = 256 - a;
    let mut out = [0u32; 3];
    for ch in 0..3 {
        let v = (src[ch] * a + bg[ch] * na + 128) >> 8;
        out[ch] = v;
    }
    out
}

/// additive putPx over known background (clamped at 255 per channel,
/// exactly like the retired raster.zig putPx's additive branch — the
/// stream's additive token rule, now applied only by GPU hosts)
fn cpu_add(src: [u32; 4], bg: [u32; 4]) -> [u32; 3] {
    let a = src[3];
    [
        (bg[0] + ((src[0] * a) >> 8)).min(255),
        (bg[1] + ((src[1] * a) >> 8)).min(255),
        (bg[2] + ((src[2] * a) >> 8)).min(255),
    ]
}

const BG: [u32; 4] = [10, 14, 24, 255];

fn expect_px(pixels: &[u8], w: usize, x: usize, y: usize) -> [u32; 4] {
    let i = (y * w + x) * 4;
    [
        pixels[i] as u32,
        pixels[i + 1] as u32,
        pixels[i + 2] as u32,
        pixels[i + 3] as u32,
    ]
}

fn check(
    label: &str,
    got: [u32; 4],
    want_rgb: [u32; 3],
    tol: u32,
    fails: &mut Vec<String>,
) {
    let mut bad = 0u32;
    for ch in 0..3 {
        let d = if got[ch] > want_rgb[ch] {
            got[ch] - want_rgb[ch]
        } else {
            want_rgb[ch] - got[ch]
        };
        bad = bad.max(d);
    }
    if bad > tol {
        fails.push(format!(
            "probe {}: got rgba({},{},{},{}) want rgb({},{},{}) tol {}",
            label, got[0], got[1], got[2], got[3], want_rgb[0], want_rgb[1], want_rgb[2], tol
        ));
    }
}

fn run_probe(gpu: &mut Gpu, eng: &Engine, uniform: &[bool]) -> Result<(), String> {
    unsafe {
        (eng.frame)(); // frame 0
    }
    let f = unsafe { render_frame(gpu, eng, uniform, false)? };

    let mut fails: Vec<String> = Vec::new();

    // count asserts — the feed shape itself
    if f.dropped != 0 {
        fails.push(format!("dropped_frame = {} (feed must be complete)", f.dropped));
    }
    if f.ni != 6 {
        fails.push(format!("drawlist count = {} (want 6 draws)", f.ni));
    }
    if f.nb != 5 {
        fails.push(format!("drawlist batches = {} (want 5: sqred[2] sqgrn trblue sqcyan mix)", f.nb));
    }
    if f.raw_batches != 1 {
        fails.push(format!(
            "mixed-token batches = {} (want exactly 1: #mix)",
            f.raw_batches
        ));
    }
    // 4 uniform instanced draws + #mix's alpha group + additive group = 6
    if f.gpu_draws != 6 {
        fails.push(format!("gpu draws = {} (want 6: 4 instanced + 2 raw groups)", f.gpu_draws));
    }

    // pixel probes — expectations replicate the CPU oracle's algebra
    let px = &f.pixels;
    let w = gpu.sw as usize;

    // #sqred (fill FF0000, white modulate): vert (255,0,0,255) ->
    // modulate -> (253,0,0,253) -> alpha-blend over bg
    let red_mod = [chan_mul(255, 255), chan_mul(0, 255), chan_mul(0, 255), chan_mul(255, 255)];
    let red_out = cpu_blend(red_mod, BG);
    check("P1 sqred-a inside", expect_px(px, w, 12, 12), red_out, 2, &mut fails);
    check("P2 sqred-b inside", expect_px(px, w, 12, 30), red_out, 2, &mut fails);
    check("P3 background", expect_px(px, w, 60, 60), [BG[0], BG[1], BG[2]], 0, &mut fails);

    // #sqgrn additive: (0,253,0,253) added over bg
    let grn_mod = [chan_mul(0, 255), chan_mul(255, 255), chan_mul(0, 255), chan_mul(255, 255)];
    let grn_out = cpu_add(grn_mod, BG);
    check("P4 sqgrn additive", expect_px(px, w, 44, 12), grn_out, 2, &mut fails);

    // #trblue: inside the right tri, and OUTSIDE its left edge (exact
    // cover — pixel CENTERS decide; (43,41)'s center (43.5,41.5) is inside
    // the tri, (42,41)'s center is out)
    let blu_mod = [chan_mul(0, 255), chan_mul(0, 255), chan_mul(255, 255), chan_mul(255, 255)];
    let blu_out = cpu_blend(blu_mod, BG);
    check("P5 trblue inside", expect_px(px, w, 44, 47), blu_out, 2, &mut fails);
    check("P6 trblue outside", expect_px(px, w, 42, 41), [BG[0], BG[1], BG[2]], 0, &mut fails);

    // #sqcyan with modulate 0x80808080 (the alpha-blend + modulate path)
    let cya_mod = [
        chan_mul(0, 128),
        chan_mul(255, 128),
        chan_mul(255, 128),
        chan_mul(255, 128),
    ];
    let cya_out = cpu_blend(cya_mod, BG);
    check("P7 sqcyan modulated", expect_px(px, w, 12, 44), cya_out, 2, &mut fails);

    // #mix via the expandInstance fallback path: body flat, core additive
    let body_mod = [chan_mul(96, 255), chan_mul(96, 255), chan_mul(96, 255), chan_mul(255, 255)];
    let body_out = cpu_blend(body_mod, BG);
    check("P9 mix body (raw path)", expect_px(px, w, 25, 29), body_out, 2, &mut fails);
    let core_mod = [chan_mul(255, 255), chan_mul(51, 255), chan_mul(17, 255), chan_mul(255, 255)];
    // core additive over the BODY pixels (not bg)
    let core_over = [
        body_out[0].min(255),
        body_out[1].min(255),
        body_out[2].min(255),
        255,
    ];
    let core_out = cpu_add(core_mod, core_over);
    check("P8 mix core additive", expect_px(px, w, 28, 28), core_out, 2, &mut fails);

    if fails.is_empty() {
        println!("[probe] PASS — {} draws -> {} batches -> {} gpu draws, 9 probes, 0 fails", f.ni, f.nb, f.gpu_draws);
        println!("[probe] frame hash {:016x}", f.hash);
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe] FAIL {}", m);
        }
        Err(format!("probe gate: {} failures", fails.len()))
    }
}

// ---------------------------------------------------------------------------
// determinism + stats + args
// ---------------------------------------------------------------------------

fn run_probe_atlas(
    gpu: &mut Gpu,
    eng: &Engine,
    atlas: &AtlasInfo,
    uniform: &[bool],
    cart_bytes: &[u8],
) -> Result<(), String> {
    // the fixture's FORGE decisions: quad.ppm quadrant colors, art.ppm
    // PGX palette — probes derive expected pixels from the SOURCE texels
    // (same as the fixture generator writes).
    let mut fails: Vec<String> = Vec::new();

    // ---- the ABI install story, from the host's chair: ----
    // rects installed through lila_texture_install (the engine's mapping
    // plane), read back through lila_texture_rect + lila_texture_count
    let installed = unsafe { (eng.tex_count)() };
    if installed as usize != atlas.rects.len() {
        fails.push(format!(
            "lila_texture_count = {} (want {} — the ATLS rows)",
            installed,
            atlas.rects.len()
        ));
    }
    let mut rect_out = [0u32; 4];
    let rc = unsafe { (eng.tex_rect)(0, rect_out.as_mut_ptr()) };
    if rc != 0 {
        fails.push("lila_texture_rect(0) = none (install failed)".to_string());
    } else {
        // assert the VALUES round-tripped, not just the rc — a shifted-field
        // parse (tex read as x) slips through an rc-only check
        if let Some(rect) = atlas.rects.get(&0) {
            let want = [rect[0] as u32, rect[1] as u32, rect[2] as u32, rect[3] as u32];
            if rect_out != want {
                fails.push(format!(
                    "lila_texture_rect(0) = {:?} (want {:?} — ATLS values)",
                    rect_out, want
                ));
            }
        }
    }

    // run one frame + render
    unsafe { (eng.frame)(); }
    let f = unsafe { render_frame(gpu, eng, uniform, false)? };
    if f.dropped != 0 {
        fails.push(format!("dropped_frame = {}", f.dropped));
    }
    if f.ni != 4 {
        fails.push(format!("drawlist count = {} (want 4 draws)", f.ni));
    }
    if f.nb != 3 {
        fails.push(format!(
            "batches = {} (want 3: quad[2] art flat)",
            f.nb
        ));
    }

    let px = &f.pixels;
    let w = gpu.sw as usize;

    // helper: expected RGB for a TEXTURED probe — the source texel,
    // modulated white (Q8 chan_mul), alpha-blended over bg per putPx
    let texel_out = |t: [u32; 4]| -> [u32; 3] {
        let m = [chan_mul(t[0], 255), chan_mul(t[1], 255), chan_mul(t[2], 255), chan_mul(255, 255)];
        cpu_blend(m, BG)
    };
    // helper: expected RGB for a FLAT/PGX probe — the fill color modulated
    let flat_out = |fill: [u32; 4]| -> [u32; 3] {
        let m = [chan_mul(fill[0], 255), chan_mul(fill[1], 255), chan_mul(fill[2], 255), chan_mul(255, 255)];
        cpu_blend(m, BG)
    };

    // #quad A at (16,16): screen [12,20)^2, texel == screen-12 offset
    check("Q1 quad-A TL = red texel", expect_px(px, w, 13, 13), texel_out([255, 0, 0, 255]), 2, &mut fails);
    check("Q2 quad-A TR = green texel", expect_px(px, w, 18, 13), texel_out([0, 255, 0, 255]), 2, &mut fails);
    check("Q3 quad-A BL = blue texel", expect_px(px, w, 13, 18), texel_out([0, 0, 255, 255]), 2, &mut fails);
    check("Q4 quad-A BR = white texel", expect_px(px, w, 18, 18), texel_out([255, 255, 255, 255]), 2, &mut fails);
    // #quad B at (44,16): proves the SECOND instance of the textured batch
    check("Q5 quad-B TL = red texel", expect_px(px, w, 41, 13), texel_out([255, 0, 0, 255]), 2, &mut fails);
    // #art PGX at (28,44): screen [20,36)x[36,52), local == image coords
    // (image 16x16 == poly bbox 16x16): probe the accent block + both halves
    check("A1 art accent quad", expect_px(px, w, 23, 39), flat_out([0xFF, 0xB0, 0x30, 255]), 2, &mut fails);
    check("A2 art dark half", expect_px(px, w, 30, 40), flat_out([0x18, 0x24, 0x30, 255]), 2, &mut fails);
    check("A3 art teal half", expect_px(px, w, 22, 50), flat_out([0x20, 0xD0, 0xC0, 255]), 2, &mut fails);
    // #flat at (8,44): screen [5,11)x[41,47), the untouched flat path
    check("F1 flat orange", expect_px(px, w, 7, 43), flat_out([0xFF, 0x88, 0x00, 255]), 2, &mut fails);
    // background
    check("B1 background", expect_px(px, w, 60, 60), [BG[0], BG[1], BG[2]], 0, &mut fails);

    // ---- the hash red line, from the host's chair: the SAME cart re-run
    // WITHOUT installs (a fresh init clears the plane) must produce the
    // IDENTICAL hash chain — the mapping never touched simulation state
    let hash_with = unsafe { (eng.state_hash)(1) };
    unsafe { eng.init_cart(cart_bytes)? };
    gpu.reset_mesh_geo(); // v34: a re-init is a fresh cart load — cold cache
    let count_after_reinit = unsafe { (eng.tex_count)() };
    if count_after_reinit != 0 {
        fails.push(format!(
            "re-init left {} installs (the load must clear the plane)",
            count_after_reinit
        ));
    }
    unsafe { (eng.frame)(); }
    let hash_without = unsafe { (eng.state_hash)(1) };
    if hash_with != hash_without {
        fails.push("state hash differs with/without installs (the red line)".to_string());
    }

    if fails.is_empty() {
        println!(
            "[probe-atlas] PASS — {} installs, {} draws -> {} batches -> {} gpu draws, 11 probes, 0 fails",
            installed, f.ni, f.nb, f.gpu_draws
        );
        println!("[probe-atlas] page {}x{}, frame hash {:016x}", atlas.pw, atlas.ph, f.hash);
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe-atlas] FAIL {}", m);
        }
        Err(format!("atlas probe gate: {} failures", fails.len()))
    }
}

/// v34: the boot-install flow, factored — a real host installs the ATLS
/// rects after EVERY cart load (the plane is cart-local and a load clears
/// it), not just at process boot. Returns the count of successful installs.
unsafe fn install_atlas(eng: &Engine, atlas: &AtlasInfo) -> usize {
    let mut n_ok = 0;
    for (sprite, rect) in atlas.rects.iter() {
        let rc = (eng.tex_install)(*sprite, rect[0], rect[1], rect[2], rect[3]);
        if rc == 0 {
            n_ok += 1;
        }
    }
    n_ok
}

fn run_pass(
    gpu: &mut Gpu,
    eng: &Engine,
    uniform: &[bool],
    frames: u32,
    light: bool,
) -> Result<Vec<u64>, String> {
    let mut hashes = Vec::with_capacity(frames as usize);
    for f in 0..frames {
        unsafe {
            (eng.frame)();
        }
        let out = unsafe { render_frame(gpu, eng, uniform, light)? };
        let _ = f;
        hashes.push(out.hash);
    }
    Ok(hashes)
}

// ---------------------------------------------------------------------------
// v33: the textured-3D probe gate (gpu_probe_mesh.lila + forge sidecar)
//
// The fixture's camera is (0,-100,0) yaw 0 pitch 0 — every trig term is an
// exact integer (mcy=vcy=cpit=256, msy=vsy=spit=0), so the projections are
// pure integer math, replicated here exactly like the CPU oracle (the
// established probe discipline: expectations DERIVED, not observed):
//   mul256(a,b) = floor(a*b/256); divF(a,b) = trunc(a*256/b);
//   sx = (w/2) + floor(divF(mul256(right, half_w), fwd) / 256)
// The four draws (see the cart's header): textured near quad [24,71]² over
// the 8x8 quadrant texture, textured far quad [19,76]² at half modulate
// (the depth-occlusion + ring probes), an oracle flat quad [4,27]² (tex 1,
// no rect — depthShade'd flat), and an oracle wireframe [68,91]x[4,27]
// sharing the flat quad's batch key (the mixed-batch oracle contract).
// ---------------------------------------------------------------------------

/// the exact draw3di projection (yaw=pitch=0 fast path — right=wx-camx,
/// fwd=wy-camy, up=wz-camz; general angles are the determinism run's job)
fn proj0(wx: i32, wy: i32, wz: i32, w: i32) -> (i32, i32) {
    let camx = 0;
    let camy = -100 * 256;
    let camz = 0;
    let right = wx - camx;
    let up = wz - camz;
    let fwd = wy - camy;
    let hw = (w / 2) << 8;
    let a = ((right as i64 * hw as i64) >> 8) as i32; // mul256
    let sxf = hw + ((a as i64 * 256) / fwd as i64) as i32; // divF (trunc)
    let sx = sxf >> 8;
    let b = ((up as i64 * hw as i64) >> 8) as i32;
    let syf = hw - ((b as i64 * 256) / fwd as i64) as i32;
    let sy = syf >> 8;
    (sx, sy)
}

fn run_probe_mesh(
    gpu: &mut Gpu,
    eng: &Engine,
    atlas: &AtlasInfo,
    uniform: &[bool],
    cart_bytes: &[u8],
) -> Result<(), String> {
    let mut fails: Vec<String> = Vec::new();

    // ---- the feed shape (NON-VACUITY is the gate's first job — the v32.1
    // lesson: a differential that never emitted is not a differential) ----
    let installed = unsafe { (eng.tex_count)() };
    if installed as usize != atlas.rects.len() {
        fails.push(format!(
            "lila_texture_count = {} (want {} — the ATLS rows)",
            installed,
            atlas.rects.len()
        ));
    }
    // the tex ids: 0 must have a rect, 1 must NOT (the oracle leg's carrier)
    let rect0 = unsafe { eng.tex_rect_of(0) };
    if rect0.is_none() {
        fails.push("tex 0 has no rect (the fixture binds #tex0)".to_string());
    }
    let rect1 = unsafe { eng.tex_rect_of(1) };
    if rect1.is_some() {
        fails.push("tex 1 must have NO rect (the oracle-fallback carrier)".to_string());
    }
    // the array ABI: 5 arrays (3 quad + 3 big... 5 total), cells as declared
    let na = unsafe { (eng.array_count)() };
    if na != 6 {
        fails.push(format!("lila_array_count = {} (want 6: 2 sprites' worth? no — quad_v/uv/i + big_v/uv/i)", na));
    }
    let mut cells_ok = true;
    for (id, want) in [(0u32, 15i32), (1, 10), (2, 9), (3, 12), (4, 8), (5, 6)] {
        let got = unsafe { (eng.array_cells)(id) };
        if got != want {
            fails.push(format!("array_cells({}) = {} (want {})", id, got, want));
            cells_ok = false;
        }
    }
    if cells_ok {
        // the geometry feed spot-check: quad_v[0] = fixed(-48) = -12288 raw
        unsafe {
            let p = (eng.array_ptr)(0);
            if p.is_null() {
                fails.push("array_ptr(0) = NULL".to_string());
            } else {
                let v0 = i32::from_le_bytes([
                    *p,
                    *p.add(1),
                    *p.add(2),
                    *p.add(3),
                ]);
                if v0 != -48 * 256 {
                    fails.push(format!("quad_v[0] = {} (want {} = fixed(-48) raw)", v0, -48 * 256));
                }
                // quad_uv[2] = 65535 raw (the u32 doctrine — a fixed array
                // would store 16761600 here; the v32.1 trap, caught from the
                // host chair too)
                let uvp = (eng.array_ptr)(1);
                let u2 = u32::from_le_bytes([
                    *uvp.add(8),
                    *uvp.add(9),
                    *uvp.add(10),
                    *uvp.add(11),
                ]);
                if u2 != 65535 {
                    fails.push(format!("quad_uv[2] = {} (want 65535 raw — the v32.1 u32 doctrine)", u2));
                }
            }
        }
    }

    unsafe { (eng.frame)(); }
    let f = unsafe { render_frame(gpu, eng, uniform, false)? };

    if f.mesh_dropped != 0 {
        fails.push(format!("mesh_dropped_frame = {} (feed must be complete)", f.mesh_dropped));
    }
    if f.mesh_count != 4 {
        fails.push(format!("mesh_count = {} (want 4 draws — NON-VACUOUS; 0 means the v32.1 class is back)", f.mesh_count));
    }
    // batches: (quad,uv,idx,tex0) near + (big,uv,idx,tex0) far + (quad,uv,idx,tex1) oracle = 3
    if f.mesh_batches != 3 {
        fails.push(format!("mesh_batches = {} (want 3: near + far + oracle-mixed)", f.mesh_batches));
    }
    // 2 textured draws (near + far) + 1 oracle row group
    if f.mesh_gpu_draws != 2 {
        fails.push(format!("mesh gpu draws = {} (want 2 textured batches)", f.mesh_gpu_draws));
    }
    // the oracle leg: flat (2 tris = 6 verts) + wire (per-TRI edges: 2
    // tris x 3 edges x 6 band verts = 36; the diagonal draws twice — the
    // engine's wireframe vocabulary) = 42
    if f.mesh_oracle_rows != 42 {
        fails.push(format!(
            "mesh oracle rows = {} (want 42: flat 2 tris x 3 + wire 6 edges x 6)",
            f.mesh_oracle_rows
        ));
    }
    // the oracle expand itself is non-empty (the engine-side proof, from
    // the host chair): flat idx 2 -> 6 verts x 14B
    let mut buf = vec![0u8; 64512];
    let n = unsafe { (eng.mesh_expand)(2, buf.as_mut_ptr(), buf.len()) };
    if n != 6 * 14 {
        fails.push(format!("mesh_expand(2) = {} bytes (want {} = 2 flat tris x 3 verts x 14B)", n, 6 * 14));
    }

    // ---- pixel probes ----
    let px = &f.pixels;
    let w = gpu.sw as usize;

    // the fixture texture: TL red, TR green, BL blue, BR white (4x4 each)
    let texel_out = |t: [u32; 4], mod_rgba: u32| -> [u32; 3] {
        let m = [
            chan_mul(t[0], (mod_rgba >> 24) & 0xFF),
            chan_mul(t[1], (mod_rgba >> 16) & 0xFF),
            chan_mul(t[2], (mod_rgba >> 8) & 0xFF),
            chan_mul(t[3], mod_rgba & 0xFF),
        ];
        cpu_blend(m, BG)
    };
    let white = 0xFFFFFFFFu32;

    // near quad [24,71]² texel 5.75px: quadrant probes (derived positions —
    // proj0 confirms the span; centers land in texels (1,1) (6,1) (1,6) (6,6)).
    // Screen TL is world z=+48 (up maps to smaller sy — y grows down).
    let (x0, y0) = proj0(-48 * 256, 0, 48 * 256, 96); // TL = (24,24)
    let (x1, y1) = proj0(48 * 256, 0, -48 * 256, 96); // BR = (71,71)
    if (x0, y0) != (24, 24) || (x1, y1) != (71, 71) {
        fails.push(format!(
            "projection self-check: TL {:?} BR {:?} (want (24,24)/(71,71) — the fixture drifted)",
            (x0, y0), (x1, y1)
        ));
    }
    check("M1 near TL = red texel", expect_px(px, w, 30, 30), texel_out([255, 0, 0, 255], white), 2, &mut fails);
    check("M2 near TR = green texel", expect_px(px, w, 60, 30), texel_out([0, 255, 0, 255], white), 2, &mut fails);
    check("M3 near BL = blue texel", expect_px(px, w, 30, 60), texel_out([0, 0, 255, 255], white), 2, &mut fails);
    check("M4 near BR = white texel", expect_px(px, w, 60, 60), texel_out([255, 255, 255, 255], white), 2, &mut fails);

    // THE DEPTH PROOF: the center is the NEAR quad's texel — center u,v
    // (0.500, 0.521) -> texel (4,4) = the BR quadrant (white). The far
    // quad covers it too (fwd 160, drawn after near, alpha 0x80): a broken
    // depth test paints far OVER near and this probe fails; only the
    // per-pixel depth test rejecting the far fragments passes it.
    check("M5 depth: center = near white texel", expect_px(px, w, 47, 48), texel_out([255, 255, 255, 255], white), 2, &mut fails);

    // the far ring: half-modulated texels, alpha 0x80 over bg.
    // (22,48) -> texel (0,4) = BL = blue; (48,22) -> texel (4,0) = TR =
    // green; (74,48) -> texel (7,4) = BR = white — the v-flip means
    // TOP-of-screen samples the texture's TOP row (v=0), LEFT stays LEFT
    let half = 0x80808080u32;
    check("M6 ring-left = blue texel half-mod", expect_px(px, w, 22, 48), texel_out([0, 0, 255, 255], half), 2, &mut fails);
    check("M7 ring-top = green texel half-mod", expect_px(px, w, 48, 22), texel_out([0, 255, 0, 255], half), 2, &mut fails);
    check("M8 ring-right = white texel half-mod", expect_px(px, w, 74, 48), texel_out([255, 255, 255, 255], half), 2, &mut fails);

    // the oracle flat quad [4,27]²: depthShade(0xC04080FF, fwd 200) — the
    // exact curve replicated (X_DEPTH_* = the engine's constants)
    let shade_flat = {
        // depthShade: e = depth-256; fall = span*K/(K+e^2); shade = 96+fall
        let depth = 200i64 * 256;
        let e = (depth - 256).max(0);
        let k: i64 = 400 * 400 * 256 * 256;
        let span: i64 = 256 - 96;
        let fall = (span * k) / (k + e * e);
        let shade = (96 + fall) as u32;
        let cm = |x: u32| (x * shade) >> 8;
        [
            cm(0xC0).min(255),
            cm(0x40).min(255),
            cm(0x80).min(255),
        ]
    };
    check("M9 oracle flat depthShade", expect_px(px, w, 15, 15), shade_flat, 2, &mut fails);

    // the oracle wire band (bottom edge y in [27,29)): opaque stroke
    // 0xFFEE00 with alpha forced FF — passthrough blend
    check("M10 oracle wire band", expect_px(px, w, 79, 27), [255, 238, 0], 2, &mut fails);

    // background untouched (no draw-list geometry there)
    check("M11 background", expect_px(px, w, 5, 90), [BG[0], BG[1], BG[2]], 0, &mut fails);

    // ---- the hash red line (same shape as the atlas probe): the SAME cart
    // re-run WITHOUT installs must hash identically — the mesh feed never
    // touches simulation state ----
    let hash_with = unsafe { (eng.state_hash)(1) };
    unsafe { eng.init_cart(cart_bytes)? };
    gpu.reset_mesh_geo(); // v34: a re-init is a fresh cart load — cold cache
    let count_after_reinit = unsafe { (eng.tex_count)() };
    if count_after_reinit != 0 {
        fails.push(format!(
            "re-init left {} installs (the load must clear the plane)",
            count_after_reinit
        ));
    }
    unsafe { (eng.frame)(); }
    let hash_without = unsafe { (eng.state_hash)(1) };
    if hash_with != hash_without {
        fails.push("state hash differs with/without installs (the red line)".to_string());
    }

    if fails.is_empty() {
        println!(
            "[probe-mesh] PASS — {} mesh draws -> {} batches -> {} textured gpu draws + {} oracle rows, 11 probes, 0 fails",
            f.mesh_count, f.mesh_batches, f.mesh_gpu_draws, f.mesh_oracle_rows
        );
        println!("[probe-mesh] frame hash {:016x}", f.hash);
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe-mesh] FAIL {}", m);
        }
        Err(format!("mesh probe gate: {} failures", fails.len()))
    }
}

// ---------------------------------------------------------------------------
// v34: the animated-geometry probe gate (gpu_probe_skin.lila + forge sidecar)
//
// THE STALENESS CATCHER. A determinism run cannot catch a stale geometry
// cache (both passes freeze identically; cross-process too) — only PIXEL
// ASSERTS AT A KNOWN FRAME can. The fixture's rig re-poses every frame
// through the full v12 vocabulary (quat_aa/m4qt/m4mul/skinv — identity
// quats make skinv exact integer addition, so frame 1 and frame 4 are
// hand-derivable; scripts/probe_skin_calc.py is the derivation instrument):
//
//   frame 1 (DX=0):  rig [32,63]²      — the bind pose
//   frame 4 (DX=48): rig [55,86]²      — the rig WALKED right
//   static control:  [11,30]x[38,57]   — never moves, must never re-upload
//
// The proof fires in BOTH directions: the frame-4 probes sit in the region
// ONLY the moved rig covers (a frozen cache renders background there), and
// the vacated-region probe sits where ONLY frame 1's quad was (a frozen
// cache renders the old pose there). mesh_reuploads discriminates the
// tracker itself: 0 = never fired (the v33 freeze), 2 = over-firing on
// static geometry; exactly 1 is the honest rig-only re-upload.
// ---------------------------------------------------------------------------
fn run_probe_skin(
    gpu: &mut Gpu,
    eng: &Engine,
    atlas: &AtlasInfo,
    uniform: &[bool],
    cart_bytes: &[u8],
) -> Result<(), String> {
    let mut fails: Vec<String> = Vec::new();

    // ---- the feed shape ----
    let installed = unsafe { (eng.tex_count)() };
    if installed as usize != atlas.rects.len() {
        fails.push(format!(
            "lila_texture_count = {} (want {} — the ATLS rows)",
            installed,
            atlas.rects.len()
        ));
    }
    if unsafe { eng.tex_rect_of(0) }.is_none() {
        fails.push("tex 0 has no rect (the fixture binds #tex0)".to_string());
    }
    // 12 arrays: rig_v/uv/i + stat_v/uv/i + wm0/wm1/lm + lq0/lq1 + bind
    let na = unsafe { (eng.array_count)() };
    if na != 12 {
        fails.push(format!(
            "lila_array_count = {} (want 12: rig x3 + static x3 + wm0/wm1/lm + lq0/lq1 + bind)",
            na
        ));
    }
    let mut cells_ok = true;
    for (id, want) in [
        (0u32, 12i32),
        (1, 8),
        (2, 6),
        (3, 12),
        (4, 8),
        (5, 6),
        (6, 16),
        (7, 16),
        (8, 16),
        (9, 4),
        (10, 4),
        (11, 12),
    ] {
        let got = unsafe { (eng.array_cells)(id) };
        if got != want {
            fails.push(format!("array_cells({}) = {} (want {})", id, got, want));
            cells_ok = false;
        }
    }
    if cells_ok {
        // the fixture integrity check: bind[0] = fixed(-32) raw (the pose
        // source — rig_v itself is zeros until the first update runs)
        unsafe {
            let p = (eng.array_ptr)(11); // bind
            if p.is_null() {
                fails.push("array_ptr(11) = NULL".to_string());
            } else {
                let b0 = i32::from_le_bytes([*p, *p.add(1), *p.add(2), *p.add(3)]);
                if b0 != -32 * 256 {
                    fails.push(format!(
                        "bind[0] = {} (want {} = fixed(-32) bind raw)",
                        b0,
                        -32 * 256
                    ));
                }
            }
        }
    }

    // ---- frame 1: the bind pose (DX=0), cold cache ----
    unsafe { (eng.frame)(); }
    let f1 = unsafe { render_frame(gpu, eng, uniform, false)? };

    // projection self-check (the fixture-drift guard, derived values)
    let (x0, y1) = proj0(-32 * 256, 0, -32 * 256, 96); // f1 BL = (32,63)
    let (x1, y0) = proj0(32 * 256, 0, 32 * 256, 96); // f1 TR = (63,32)
    if (x0, y1) != (32, 63) || (x1, y0) != (63, 32) {
        fails.push(format!(
            "f1 projection self-check: BL {:?} TR {:?} (want (32,63)/(63,32))",
            (x0, y1),
            (x1, y0)
        ));
    }

    if f1.mesh_dropped != 0 {
        fails.push(format!("f1 mesh_dropped = {} (feed must be complete)", f1.mesh_dropped));
    }
    if f1.mesh_count != 2 {
        fails.push(format!(
            "f1 mesh_count = {} (want 2: the rig + the static control — NON-VACUOUS)",
            f1.mesh_count
        ));
    }
    if f1.mesh_batches != 2 {
        fails.push(format!("f1 mesh_batches = {} (want 2: rig triple + static triple)", f1.mesh_batches));
    }
    if f1.mesh_gpu_draws != 2 {
        fails.push(format!("f1 mesh gpu draws = {} (want 2 textured batches)", f1.mesh_gpu_draws));
    }
    if f1.mesh_oracle_rows != 0 {
        fails.push(format!(
            "f1 mesh oracle rows = {} (want 0 — both draws are textured, none fall back)",
            f1.mesh_oracle_rows
        ));
    }
    if f1.mesh_reuploads != 0 {
        fails.push(format!(
            "f1 mesh_reuploads = {} (want 0 — the first feed is an INITIAL upload, not a re-upload)",
            f1.mesh_reuploads
        ));
    }

    // the engine-side pose proof: after frame 1 (pose uses dx BEFORE the
    // increment — frame N poses with dx=(N-1)*16) rig_v[0] = bind + 0
    unsafe {
        let p = (eng.array_ptr)(0);
        if !p.is_null() {
            let v0 = i32::from_le_bytes([*p, *p.add(1), *p.add(2), *p.add(3)]);
            if v0 != -32 * 256 {
                fails.push(format!(
                    "f1 rig_v[0] = {} (want {} = the bind pose — skinv ran with dx=0)",
                    v0,
                    -32 * 256
                ));
            }
        }
    }

    // frame 1 pixels: the rig's bind pose + the static control
    let px1 = &f1.pixels;
    let w = gpu.sw as usize;
    let red = [255u32, 0, 0];
    let green = [0u32, 255, 0];
    let blue = [0u32, 0, 255];
    let white = [255u32, 255, 255];
    check("S1 f1 rig TL = red texel", expect_px(px1, w, 39, 39), red, 2, &mut fails);
    check("S2 f1 rig TR = green texel", expect_px(px1, w, 53, 39), green, 2, &mut fails);
    check("S3 f1 rig BL = blue texel", expect_px(px1, w, 39, 53), blue, 2, &mut fails);
    check("S4 f1 rig BR = white texel", expect_px(px1, w, 53, 53), white, 2, &mut fails);
    check("S8 f1 static left = blue texel", expect_px(px1, w, 15, 47), blue, 2, &mut fails);
    check("S9 f1 static right = white texel", expect_px(px1, w, 25, 47), white, 2, &mut fails);

    // ---- frames 2..=4: the rig walks +16/frame, rendered EVERY frame (the
    // cache must track every pose change) ----
    let mut f4: Option<FrameOut> = None;
    for fr in 2..=4u32 {
        unsafe { (eng.frame)(); }
        let f = unsafe { render_frame(gpu, eng, uniform, false)? };
        if f.mesh_count != 2 || f.mesh_batches != 2 || f.mesh_gpu_draws != 2 {
            fails.push(format!(
                "frame {}: feed changed (count={} batches={} draws={})",
                fr, f.mesh_count, f.mesh_batches, f.mesh_gpu_draws
            ));
        }
        if f.mesh_reuploads != 1 {
            fails.push(format!(
                "frame {}: mesh_reuploads = {} (want EXACTLY 1 — the rig re-poses; 0 = the v33 \
                 frozen-cache bug, 2 = the tracker over-fires on static geometry)",
                fr, f.mesh_reuploads
            ));
        }
        f4 = Some(f);
    }
    let f4 = f4.unwrap();

    // frame 4 projection self-check: the rig WALKED to [55,86]x[32,63]
    let (bx, by1) = proj0(16 * 256, 0, -32 * 256, 96); // f4 BL = (55,63)
    let (tx, ty0) = proj0(80 * 256, 0, 32 * 256, 96); // f4 TR = (86,32)
    if (bx, by1) != (55, 63) || (tx, ty0) != (86, 32) {
        fails.push(format!(
            "f4 projection self-check: BL {:?} TR {:?} (want (55,63)/(86,32) — the rig moved +48 world)",
            (bx, by1),
            (tx, ty0)
        ));
    }

    // the engine-side pose proof: after 4 frames the last pose used
    // dx=48 (frames pose with dx=(N-1)*16 — the increment lands after)
    unsafe {
        let p = (eng.array_ptr)(0);
        if !p.is_null() {
            let v0 = i32::from_le_bytes([*p, *p.add(1), *p.add(2), *p.add(3)]);
            let want = -32 * 256 + 48 * 256;
            if v0 != want {
                fails.push(format!(
                    "f4 rig_v[0] = {} (want {} = bind + 48 world — the rig MUST have moved \
                     in the engine's arrays; if it didn't, the fixture is vacuous)",
                    v0, want
                ));
            }
        }
    }

    // frame 4 pixels. S5/S6 sit at x=78 — OUTSIDE frame 1's span [32,63]:
    // a frozen cache renders BACKGROUND there and these fail. S7 sits where
    // ONLY frame 1's quad was: a frozen cache renders the OLD POSE (red)
    // there and it fails. Both directions catch the freeze.
    let px4 = &f4.pixels;
    check(
        "S5 f4 rig TR = green texel (MOVED — the re-upload proof)",
        expect_px(px4, w, 78, 39),
        green,
        2,
        &mut fails,
    );
    check(
        "S6 f4 rig BR = white texel (MOVED)",
        expect_px(px4, w, 78, 55),
        white,
        2,
        &mut fails,
    );
    check(
        "S7 f4 vacated region = background (the old pose is GONE)",
        expect_px(px4, w, 43, 47),
        [BG[0], BG[1], BG[2]],
        0,
        &mut fails,
    );
    check(
        "S10 f4 static left = blue texel (HELD — never re-posed)",
        expect_px(px4, w, 15, 47),
        blue,
        2,
        &mut fails,
    );
    check(
        "S11 f4 static right = white texel (HELD)",
        expect_px(px4, w, 25, 47),
        white,
        2,
        &mut fails,
    );

    // ---- the v34 red line: a re-init + COLD cache must reproduce frame 1's
    // pixels EXACTLY (the reset_mesh_geo path — a fresh host process would
    // upload the same rows and render the same frame). A real host
    // re-installs the atlas after a cart load (the boot flow: install at
    // BOOT, after init, before any frame) — the re-init cleared the plane.
    unsafe { eng.init_cart(cart_bytes)? };
    gpu.reset_mesh_geo();
    for (sprite, rect) in atlas.rects.iter() {
        unsafe { (eng.tex_install)(*sprite, rect[0], rect[1], rect[2], rect[3]) };
    }
    unsafe { (eng.frame)(); }
    let f1b = unsafe { render_frame(gpu, eng, uniform, false)? };
    if f1b.hash != f1.hash {
        fails.push(format!(
            "red line: cold-cache re-render hash {:016x} != frame 1's {:016x} \
             (the re-init must reset the geometry cache)",
            f1b.hash, f1.hash
        ));
    }
    check(
        "S12 red-line re-render: rig TL = red texel again",
        expect_px(&f1b.pixels, w, 39, 39),
        red,
        2,
        &mut fails,
    );
    if f1b.mesh_reuploads != 0 {
        fails.push(format!(
            "red-line re-render mesh_reuploads = {} (want 0 — fresh cache, initial upload)",
            f1b.mesh_reuploads
        ));
    }

    if fails.is_empty() {
        println!(
            "[probe-skin] PASS — rig walked [32,63]->[55,86] over 4 frames, re-uploads fired \
             for the rig ONLY ({} at frames 2-4, static held), 12 probes, 0 fails",
            f4.mesh_reuploads
        );
        println!("[probe-skin] f1 hash {:016x} | f4 hash {:016x}", f1.hash, f4.hash);
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe-skin] FAIL {}", m);
        }
        Err(format!("skin probe gate: {} failures", fails.len()))
    }
}

// ---------------------------------------------------------------------------
// v64: the clip-driving GPU probe gate (gpu_probe_clip.lila + glb + sidecar)
//
// THE GAP THIS LEG KILLS: every standing GPU mesh fixture feeds HAND-AUTHORED
// arrays — the compiler-landed clip arrays (the v47 rig + the v48/v60 clip
// tracks) had NO GPU consumer (draw3di emits stream bytes only; the v32 feed
// carries draw3dit calls exclusively, so the committed clip consumers
// clip_walk/morphclip render on the CPU raster and never here). The fixture
// plays the clip per LANGUAGE.md's documented recipe and draws through
// draw3dit — the GPU feed surface — so the v34 content-tracked re-upload
// class carries the clip-driven pose end to end.
//
// THE POSE (the fixture's "swing" clip, t = tick*0.25 — 4 frames per key,
// every probed frame EXACT: translations pure fixed lerp at dyadic alphas,
// rotations the nlerp of identical quats on span [0,1] and the EXACT unit
// cells (0,256,0,0) at key 2 — scripts/probe_clip_calc.py derives):
//   f1  t=0.0  T=(0,0,0)  R=I          the bind pose (key 0 == rest)
//   f3  t=0.5  T=(16,0,0) R=I          the mid-span lerp
//   f5  t=1.0  T=(32,0,0) R=I          key 1 (the walk's apex)
//   f9  t=2.0  T=(0,0,0)  R=180deg-Y   key 2 (the spin — facing held,
//                                       in-plane about the view axis)
//   f10 t=2.25 the HOLD (byte-identical pose to f9)
//
// Screen (camera LOCKED (0,-100,0), 96x96, fwd 100): quad A [55,71]x[32,63]
// at f1, walking right to [63,78] (f3) and [71,86] (f5), SPINNING to
// [24,40]x[32,63] at f9; quad B (rigid j1, solid-blue UVs, the parent-chain
// proof — j1's CONSTANT track rides the root's walk) [24,40]x[51,63] ->
// [32,48] -> [40,55] -> spun to [55,71]x[32,44]; the static control at
// [13,22]x[49,58] NEVER moves.
//
// The proof fires in BOTH directions per move (moved-in coverage AND
// vacated-region background — both fail on a frozen cache), plus:
//   * the re-upload discriminator: exactly 1/frame for the clip mesh at
//     f2..f9, 0 at f1 (initial upload), 0 at f10 (the HOLD — the tracker
//     spares unchanged rows; the content-quiet case the walk never had);
//   * the engine-side pose proof (the live `rig` cells at hand-derived
//     values — a vacuous fixture would fail it);
//   * the landed-track integrity (the shared grid, the EXACT 180-degree
//     quat cells, the parents-first rows, the constant rest rows);
//   * f10's frame hash == f9's (the hold's pixel-level proof);
//   * the cold-cache red line (re-init reproduces frame 1 bit-identically).
// ---------------------------------------------------------------------------
fn run_probe_clip(
    gpu: &mut Gpu,
    eng: &Engine,
    atlas: &AtlasInfo,
    uniform: &[bool],
    cart_bytes: &[u8],
) -> Result<(), String> {
    let mut fails: Vec<String> = Vec::new();

    // ---- the feed shape ----
    let installed = unsafe { (eng.tex_count)() };
    if installed as usize != atlas.rects.len() {
        fails.push(format!(
            "lila_texture_count = {} (want {} — the ATLS rows)",
            installed,
            atlas.rects.len()
        ));
    }
    if unsafe { eng.tex_rect_of(0) }.is_none() {
        fails.push("tex 0 has no rect (the fixture binds #tex0)".to_string());
    }
    // 20 arrays: the 10 HAND first (ids 0-9, declaration order: bind,
    // rig_uv, stat_v/uv/i, wm, lm, sk, s0, wq) + the 10 IMPORTED after
    // (ids 10-19, landing order: rig, rig_idx, rig_jw, rig_ibm, rig_par,
    // rig_rtr, rig_rqt, rig_c0_t/_tr/_rq) — the mesh synth runs after the
    // global declarations are collected
    let na = unsafe { (eng.array_count)() };
    if na != 20 {
        fails.push(format!(
            "lila_array_count = {} (want 20: the rig+clip imports + the hand arrays)",
            na
        ));
    }
    let mut cells_ok = true;
    for (id, want) in [
        (0u32, 24i32),
        (1, 16),
        (2, 12),
        (3, 8),
        (4, 6),
        (5, 32),
        (6, 16),
        (7, 16),
        (8, 3),
        (9, 4),
        (10, 24),
        (11, 12),
        (12, 64),
        (13, 32),
        (14, 2),
        (15, 6),
        (16, 8),
        (17, 3),
        (18, 18),
        (19, 24),
    ] {
        let got = unsafe { (eng.array_cells)(id) };
        if got != want {
            fails.push(format!("array_cells({}) = {} (want {})", id, got, want));
            cells_ok = false;
        }
    }
    // the landed-track integrity: read i32 cells off the array pointers
    let cell = |id: u32, idx: usize| -> Option<i32> {
        let p = unsafe { (eng.array_ptr)(id) };
        if p.is_null() {
            None
        } else {
            Some(i32::from_le_bytes([
                unsafe { *p.add(idx * 4) },
                unsafe { *p.add(idx * 4 + 1) },
                unsafe { *p.add(idx * 4 + 2) },
                unsafe { *p.add(idx * 4 + 3) },
            ]))
        }
    };
    if cells_ok {
        // rig_c0_t (17): the shared keyframe grid 0/1/2 s -> 0/256/512
        for (idx, want) in [(0usize, 0i32), (1, 256), (2, 512)] {
            let got = cell(17, idx);
            if got != Some(want) {
                fails.push(format!(
                    "rig_c0_t[{idx}] = {got:?} (want {want} — the shared grid)"
                ));
            }
        }
        // rig_c0_rq (19): key 2 j0 = the EXACT 180-degree cells (0,256,0,0)
        for (idx, want) in [(16usize, 0i32), (17, 256), (18, 0), (19, 0)] {
            let got = cell(19, idx);
            if got != Some(want) {
                fails.push(format!(
                    "rig_c0_rq[{idx}] = {got:?} (want {want} — the exact 180deg key)"
                ));
            }
        }
        // rig_par (14): parents-first rows, root -1
        if cell(14, 0) != Some(-256) || cell(14, 1) != Some(0) {
            fails.push(format!(
                "rig_par = {:?}/{:?} (want -256/0 — parents-first, j1 under j0)",
                cell(14, 0),
                cell(14, 1)
            ));
        }
        // rig_ibm (13): IBM1 (joint 1's block at cells 16..31) = T(0,-2,0)
        // — the ty cell at 16+13
        if cell(13, 29) != Some(-512) {
            fails.push(format!(
                "rig_ibm[29] = {:?} (want -512 — IBM1 = inv(T(0,2,0)))",
                cell(13, 29)
            ));
        }
        // rig_rtr (15): j1's rest ty = 2 -> 512 (the constant-row source)
        if cell(15, 4) != Some(512) {
            fails.push(format!(
                "rig_rtr[4] = {:?} (want 512 — j1 rest T=(0,2,0))",
                cell(15, 4)
            ));
        }
        // rig_jw (12): v0's active slot — joint 0, weight 256 (rigid)
        if cell(12, 0) != Some(0) || cell(12, 4) != Some(256) {
            fails.push(format!(
                "rig_jw[0]/[4] = {:?}/{:?} (want 0/256 — the rigid bind)",
                cell(12, 0),
                cell(12, 4)
            ));
        }
        // bind (10): the frozen bind copy — v0.x = 16 (pose-from-the-copy)
        if cell(10, 0) != Some(4096) {
            fails.push(format!(
                "bind[0] = {:?} (want 4096 = fixed(16) — the v47 law held)",
                cell(10, 0)
            ));
        }
    }

    // ---- frame 1: the bind pose (t=0, key 0 == rest), cold cache ----
    unsafe { (eng.frame)(); }
    let f1 = unsafe { render_frame(gpu, eng, uniform, false)? };

    // projection self-check (the fixture-drift guard, derived values —
    // probe_clip_calc.py's exact proj0 walk)
    let (x0, y1) = proj0(16 * 256, 0, -32 * 256, 96); // v0 (A's BL) -> (55,63)
    let (x1, y0) = proj0(48 * 256, 0, 32 * 256, 96); // v2 (A's TR) -> (71,32)
    if (x0, y1) != (55, 63) || (x1, y0) != (71, 32) {
        fails.push(format!(
            "f1 projection self-check: BL {:?} TR {:?} (want (55,63)/(71,32))",
            (x0, y1),
            (x1, y0)
        ));
    }

    if f1.mesh_dropped != 0 {
        fails.push(format!("f1 mesh_dropped = {} (feed must be complete)", f1.mesh_dropped));
    }
    if f1.mesh_count != 2 {
        fails.push(format!(
            "f1 mesh_count = {} (want 2: the clip mesh + the static control — NON-VACUOUS)",
            f1.mesh_count
        ));
    }
    if f1.mesh_batches != 2 {
        fails.push(format!(
            "f1 mesh_batches = {} (want 2: clip triple + static triple)",
            f1.mesh_batches
        ));
    }
    if f1.mesh_gpu_draws != 2 {
        fails.push(format!("f1 mesh gpu draws = {} (want 2 textured batches)", f1.mesh_gpu_draws));
    }
    if f1.mesh_oracle_rows != 0 {
        fails.push(format!(
            "f1 mesh oracle rows = {} (want 0 — both draws are textured, none fall back)",
            f1.mesh_oracle_rows
        ));
    }
    if f1.mesh_reuploads != 0 {
        fails.push(format!(
            "f1 mesh_reuploads = {} (want 0 — the first feed is an INITIAL upload)",
            f1.mesh_reuploads
        ));
    }

    // the engine-side pose proof: after frame 1 (key 0 == rest — the
    // disciplined export) the live rig cells (id 10, the IMPORTED verts
    // array the blend loop writes) ARE the bind cells
    if cell(10, 0) != Some(4096) {
        fails.push(format!(
            "f1 rig[0] = {:?} (want 4096 = fixed(16) — key 0 == rest, the pose loop ran \
             with alpha 0; anything else means the fixture is vacuous)",
            cell(10, 0)
        ));
    }

    // frame 1 pixels: A's quadrant corners + B solid blue + the static +
    // the no-bleed center column
    let px1 = &f1.pixels;
    let w = gpu.sw as usize;
    let red = [255u32, 0, 0];
    let green = [0u32, 255, 0];
    let blue = [0u32, 0, 255];
    let white = [255u32, 255, 255];
    check("C1 f1 A TL = red texel", expect_px(px1, w, 58, 35), red, 2, &mut fails);
    check("C2 f1 A TR = green texel", expect_px(px1, w, 68, 35), green, 2, &mut fails);
    check("C3 f1 A BL = blue texel", expect_px(px1, w, 58, 60), blue, 2, &mut fails);
    check("C4 f1 A BR = white texel", expect_px(px1, w, 68, 60), white, 2, &mut fails);
    check(
        "C5 f1 B = solid blue texel (j1-rigid, the parent chain)",
        expect_px(px1, w, 32, 57),
        blue,
        2,
        &mut fails,
    );
    check("C6 f1 static TL = red texel", expect_px(px1, w, 15, 51), red, 2, &mut fails);
    check("C7 f1 static BR = white texel", expect_px(px1, w, 20, 56), white, 2, &mut fails);
    check(
        "BG1 f1 center column = background (no bleed)",
        expect_px(px1, w, 46, 40),
        [BG[0], BG[1], BG[2]],
        0,
        &mut fails,
    );

    // ---- frames 2..=9: the clip advances; the re-upload fires for the
    // clip mesh ONLY (the static control never re-poses) ----
    let mut f3: Option<FrameOut> = None;
    let mut f5: Option<FrameOut> = None;
    let mut f9: Option<FrameOut> = None;
    for fr in 2..=9u32 {
        unsafe { (eng.frame)(); }
        let f = unsafe { render_frame(gpu, eng, uniform, false)? };
        if f.mesh_count != 2 || f.mesh_batches != 2 || f.mesh_gpu_draws != 2 {
            fails.push(format!(
                "frame {}: feed changed (count={} batches={} draws={})",
                fr, f.mesh_count, f.mesh_batches, f.mesh_gpu_draws
            ));
        }
        if f.mesh_reuploads != 1 {
            fails.push(format!(
                "frame {}: mesh_reuploads = {} (want EXACTLY 1 — the clip mesh re-poses; \
                 0 = the frozen-cache bug, 2 = the tracker over-fires on the static control)",
                fr, f.mesh_reuploads
            ));
        }
        // the engine-side pose proof at the exact frames (id 10 = rig)
        if fr == 5 && cell(10, 0) != Some(12288) {
            fails.push(format!(
                "f5 rig[0] = {:?} (want 12288 = fixed(16+32) — key 1's apex; if it didn't \
                 move, the clip track is not driving the pose)",
                cell(10, 0)
            ));
        }
        if fr == 9 {
            if cell(10, 0) != Some(-4096) || cell(10, 2) != Some(8192) {
                fails.push(format!(
                    "f9 rig[0]/[2] = {:?}/{:?} (want -4096/8192 — v0 (16,0,-32) spun by \
                     180deg-Y; anything else means the rotation key is not landing)",
                    cell(10, 0),
                    cell(10, 2)
                ));
            }
            // f9 projection self-check: the spun v0 -> (40,32) (A's TR now)
            let (sx, sy) = proj0(-16 * 256, 0, 32 * 256, 96);
            if (sx, sy) != (40, 32) {
                fails.push(format!(
                    "f9 projection self-check: spun v0 {:?} (want (40,32))",
                    (sx, sy)
                ));
            }
        }
        match fr {
            3 => f3 = Some(f),
            5 => f5 = Some(f),
            9 => f9 = Some(f),
            _ => {}
        }
    }
    let f3 = f3.unwrap();
    let f5 = f5.unwrap();
    let f9 = f9.unwrap();

    // f3 pins (the mid-span lerp, T=16 at alpha 0.5): A at [63,78]
    let px3 = &f3.pixels;
    check(
        "C8 f3 A moved-in = green texel (the exact dyadic lerp)",
        expect_px(px3, w, 75, 40),
        green,
        2,
        &mut fails,
    );
    check(
        "C9 f3 A vacated = background (a frozen cache renders f1's blue here)",
        expect_px(px3, w, 58, 40),
        [BG[0], BG[1], BG[2]],
        0,
        &mut fails,
    );

    // f5 pins (key 1's apex, T=32): A at [71,86], B (riding the root) at
    // [40,55]x[51,63] — B's motion is the PARENT-CHAIN proof (j1's own
    // track is CONSTANT; only the chain moves it)
    let px5 = &f5.pixels;
    check(
        "C10 f5 A moved-in = green texel (the walk's apex)",
        expect_px(px5, w, 82, 40),
        green,
        2,
        &mut fails,
    );
    check(
        "C11 f5 B moved-in = blue texel (the parent chain carries the root's walk)",
        expect_px(px5, w, 48, 56),
        blue,
        2,
        &mut fails,
    );

    // f9 pins (the 180-degree spin): A at [24,40]x[32,63] with its UVs
    // TRAVELING with the verts (A's screen-TL now samples the WHITE
    // quadrant — the flip's own proof); B spun to [55,71]x[32,44]; both
    // old footprints vacated; the static held; no bleed into the center
    let px9 = &f9.pixels;
    check(
        "C12 f9 A moved-in = white texel (the spin — the UVs travel with the verts)",
        expect_px(px9, w, 31, 40),
        white,
        2,
        &mut fails,
    );
    check(
        "C13 f9 B moved-in = blue texel (the spin flipped B; f1 covered this texel \
         WHITE via A — a frozen cache shows white)",
        expect_px(px9, w, 66, 35),
        blue,
        2,
        &mut fails,
    );
    check(
        "C14 f9 B vacated = background (B's f5 footprint is gone)",
        expect_px(px9, w, 48, 56),
        [BG[0], BG[1], BG[2]],
        0,
        &mut fails,
    );
    check(
        "C15 f9 A vacated = background (the walk's apex footprint is gone)",
        expect_px(px9, w, 82, 40),
        [BG[0], BG[1], BG[2]],
        0,
        &mut fails,
    );
    check(
        "C16 f9 static held = red texel (never re-posed)",
        expect_px(px9, w, 15, 51),
        red,
        2,
        &mut fails,
    );
    check(
        "BG2 f9 no-bleed column = background (the gap between the spun quads)",
        expect_px(px9, w, 46, 40),
        [BG[0], BG[1], BG[2]],
        0,
        &mut fails,
    );

    // ---- frame 10: the HOLD past the last key — the pose is
    // byte-identical to f9's (alpha stays 1), so the frame hash EQUALS and
    // the content tracker goes QUIET (the re-upload count's other face) ----
    unsafe { (eng.frame)(); }
    let f10 = unsafe { render_frame(gpu, eng, uniform, false)? };
    if f10.hash != f9.hash {
        fails.push(format!(
            "f10 hold hash {:016x} != f9's {:016x} (the pose must HOLD past the last key)",
            f10.hash, f9.hash
        ));
    }
    if f10.mesh_reuploads != 0 {
        fails.push(format!(
            "f10 mesh_reuploads = {} (want 0 — the held pose's rows are unchanged; a \
             non-zero count means the tracker fires on content-equal rows)",
            f10.mesh_reuploads
        ));
    }

    // ---- the v34 red line: a re-init + COLD cache must reproduce frame 1's
    // pixels EXACTLY (a fresh host process would upload the same rows and
    // render the same frame); a real host re-installs the atlas after every
    // cart load (the boot flow) ----
    unsafe { eng.init_cart(cart_bytes)? };
    gpu.reset_mesh_geo();
    for (sprite, rect) in atlas.rects.iter() {
        unsafe { (eng.tex_install)(*sprite, rect[0], rect[1], rect[2], rect[3]) };
    }
    unsafe { (eng.frame)(); }
    let f1b = unsafe { render_frame(gpu, eng, uniform, false)? };
    if f1b.hash != f1.hash {
        fails.push(format!(
            "red line: cold-cache re-render hash {:016x} != frame 1's {:016x} \
             (the re-init must reset the geometry cache)",
            f1b.hash, f1.hash
        ));
    }
    check(
        "R1 red-line re-render: static TL = red texel again",
        expect_px(&f1b.pixels, w, 15, 51),
        red,
        2,
        &mut fails,
    );
    if f1b.mesh_reuploads != 0 {
        fails.push(format!(
            "red-line re-render mesh_reuploads = {} (want 0 — fresh cache, initial upload)",
            f1b.mesh_reuploads
        ));
    }

    if fails.is_empty() {
        println!(
            "[probe-clip] PASS — the clip drove the pose bind->walk(+32)->180deg-spin over 9 \
             frames, re-uploads fired for the clip mesh ONLY (1/frame at f2-f9, 0 at the \
             hold), the static held, 18 pixel probes + the landed-track integrity, 0 fails"
        );
        println!(
            "[probe-clip] f1 hash {:016x} | f9 hash {:016x} | f10 (hold) hash {:016x}",
            f1.hash, f9.hash, f10.hash
        );
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe-clip] FAIL {}", m);
        }
        Err(format!("clip probe gate: {} failures", fails.len()))
    }
}

// ---------------------------------------------------------------------------
// v35: the one-cascade probe gate (gpu_probe_shadow.lila + forge sidecar)
//
// The fixture's camera is (-300,-100,40) yaw 0 pitch 0 — every trig term
// exact, so all projections are hand-derivable integer math; the receiver
// wall (normal -X) faces BOTH the camera and the engine's fixed v16 sun;
// the caster floats between them. scripts/probe_shadow_calc.py is the
// derivation instrument (the light rig in f64, the shadow test, the GPU
// lit path AND the engine's integer xFaceLight for the oracle control):
//   * the LIT wall: ndl = 256*|L.x|/|L| = 207.40 Q8 -> the gold lobe
//   * the SHADOW region: the caster's patch projected along the sun rays,
//     displaced (dx*124/207, dx*84/207) = (-59.9, -40.6) for dx=100
//   * the caster's camera face: BACKLIT (ndl clamped 0) -> ambient only
//   * the oracle control: the ENGINE's own light3d rows (xFaceLight
//     integer, ndl=207 exact) — the knob's non-vacuity proof: if
//     lila_set_light3d never took, this quad renders depthShade'd and
//     the probe fails
// The staleness catch in BOTH directions at f6 (the caster slides +36
// from frame 5): the newly-shadowed band AND the vacated band — a frozen
// map fails each way. shadow_updates discriminates the tracker: 1 on the
// first frame, 0 through the camera-only spin (the signature EXCLUDES the
// baked camera — the light rig is world-fixed), 1 again when the model
// moves (while mesh_reuploads stays 0: the CONTENT is static, only the
// transform moved — the two trackers see different things, asserted).
// ---------------------------------------------------------------------------
fn run_probe_shadow(
    gpu: &mut Gpu,
    eng: &Engine,
    atlas: &AtlasInfo,
    uniform: &[bool],
    cart_bytes: &[u8],
) -> Result<(), String> {
    let mut fails: Vec<String> = Vec::new();

    // fresh boot: the knob through the ABI, the atlas like a real host
    unsafe { eng.init_cart(cart_bytes)? };
    gpu.reset_mesh_geo();
    unsafe { (eng.set_light3d)(1) };
    let installed = unsafe { install_atlas(eng, atlas) };
    if installed != atlas.rects.len() {
        fails.push(format!("atlas installs = {} (want {})", installed, atlas.rects.len()));
    }
    // the array ABI: 9 arrays, (12, 8, 6) cells x3 (wall/cast/orac)
    let na = unsafe { (eng.array_count)() };
    if na != 9 {
        fails.push(format!("lila_array_count = {} (want 9: wall/cast/orac x v/uv/i)", na));
    }
    for (id, want) in [
        (0u32, 12i32), (1, 8), (2, 6), (3, 12), (4, 8), (5, 6), (6, 12), (7, 8), (8, 6),
    ] {
        let got = unsafe { (eng.array_cells)(id) };
        if got != want {
            fails.push(format!("array_cells({}) = {} (want {})", id, got, want));
        }
    }

    // ---- f1: the static frame (frame 0, camera yaw 0, cy = 220) ----
    unsafe { (eng.frame)(); }
    let f1 = unsafe { render_frame(gpu, eng, uniform, true)? };

    if f1.mesh_dropped != 0 {
        fails.push(format!("mesh_dropped_frame = {} (feed must be complete)", f1.mesh_dropped));
    }
    if f1.mesh_count != 3 {
        fails.push(format!("mesh_count = {} (want 3 — NON-VACUOUS)", f1.mesh_count));
    }
    if f1.mesh_batches != 3 {
        fails.push(format!("mesh_batches = {} (want 3: wall + cast + orac keys)", f1.mesh_batches));
    }
    if f1.mesh_gpu_draws != 2 {
        fails.push(format!("textured gpu draws = {} (want 2: wall + cast, tex 0)", f1.mesh_gpu_draws));
    }
    if f1.mesh_oracle_rows != 6 {
        fails.push(format!(
            "mesh oracle rows = {} (want 6: the control's 2 flat tris x 3)",
            f1.mesh_oracle_rows
        ));
    }
    if f1.shadow_draws != 2 {
        fails.push(format!(
            "shadow draws = {} (want 2 — every texturable batch casts; the oracle control does not)",
            f1.shadow_draws
        ));
    }
    if f1.shadow_updates != 1 {
        fails.push(format!(
            "f1 shadow_updates = {} (want 1 — the initial render; 0 = the map never rendered, the vacuous shadow)",
            f1.shadow_updates
        ));
    }
    if f1.mesh_reuploads != 0 {
        fails.push(format!(
            "f1 mesh_reuploads = {} (want 0 — initial uploads are not re-uploads)",
            f1.mesh_reuploads
        ));
    }

    let w = gpu.sw as usize;
    let px1 = &f1.pixels;
    // (the pinned expectations below are DERIVED, not observed — every value
    // from scripts/probe_shadow_calc.py, margins >= 4 world units verified;
    // the wall's v maps z=160 -> the texture's TOP row — the quadrant at
    // each pixel: (74,37) GREEN, (88,44)/(86,48) BLUE, (84,33) RED)
    check("S1 wall LIT green texel (the sun lobe)", expect_px(px1, w, 74, 37), [0, 197, 0], 2, &mut fails);
    check("S2 wall SHADOW deep (ambient only)", expect_px(px1, w, 88, 44), [0, 0, 101], 2, &mut fails);
    check("S3 wall SHADOW second point", expect_px(px1, w, 86, 48), [0, 0, 101], 2, &mut fails);
    // inside the caster's y-projection but ABOVE its z-range: LIT — a
    // z-less light basis shadows this pixel and fails here
    check("S4 offset discriminator (z outside, LIT)", expect_px(px1, w, 84, 33), [228, 0, 0], 2, &mut fails);
    // the caster's camera face is FRONTLIT — the camera at -X sees the -X
    // face, and the sun is at -X too (my first draft called this "backlit":
    // a fixture-design error the GPU corrected). The probe pins the lit
    // green on the CASTER's OWN batch. The ndl clamp (max(0,cos) — what a
    // genuinely backlit face exercises) is NOT probed by this fixture: no
    // camera-visible surface faces away from the sun — the not-claimed list.
    check("S5 caster frontlit (the second batch)", expect_px(px1, w, 62, 39), [0, 197, 0], 2, &mut fails);
    // the ENGINE's own light3d rows: xFaceLight(oracle control) = ndl 207
    // exact -> lt (229,198,150) -> 0xC04080FF modulate. If the knob never
    // took, this is depthShade'd (~150,~50,~96 at fwd 360) and FAILS —
    // the knob's non-vacuity proof, live from the host chair
    check("S6 oracle control = engine flat Lambert", expect_px(px1, w, 69, 37), [171, 49, 75], 2, &mut fails);
    check("S7 background", expect_px(px1, w, 5, 5), [10, 14, 24], 0, &mut fails);

    // ---- f2..f5: fully static frames — the map must NOT re-render ----
    // (the content track: nothing uploaded, nothing moved)
    for fi in 2..=5 {
        unsafe { (eng.frame)(); }
        let fx = unsafe { render_frame(gpu, eng, uniform, true)? };
        if fx.shadow_updates != 0 {
            fails.push(format!(
                "static frame f{} shadow_updates = {} (want 0 — nothing changed)",
                fi, fx.shadow_updates
            ));
        }
    }

    // ---- f6 (frame 5): the ONE slide — BOTH staleness directions ----
    unsafe { (eng.frame)(); }
    let f6 = unsafe { render_frame(gpu, eng, uniform, true)? };
    if f6.shadow_updates != 1 {
        fails.push(format!(
            "f6 shadow_updates = {} (want 1 — the model transform moved; 0 = a FROZEN map)",
            f6.shadow_updates
        ));
    }
    if f6.mesh_reuploads != 0 {
        fails.push(format!(
            "f6 mesh_reuploads = {} (want 0 — the arrays are static; only the transform moved: the two trackers disagree by design)",
            f6.mesh_reuploads
        ));
    }
    let px6 = &f6.pixels;
    // the newly-shadowed band (shadow walked +36 down the wall): a frozen
    // map leaves this LIT and the probe fails — the WHITE texel gives all
    // three ambient channels at once
    check("S8 moved shadow (new band, SHADOWED)", expect_px(px6, w, 78, 48), [115, 105, 101], 2, &mut fails);
    // the vacated band — the SAME pixels S2/S3 pinned at f1: a frozen map
    // leaves the OLD shadow here and the probe fails
    check("S9 vacated region 1 (was shadow, now LIT)", expect_px(px6, w, 88, 44), [0, 0, 149], 2, &mut fails);
    check("S10 vacated region 2 (was shadow, now LIT)", expect_px(px6, w, 86, 48), [0, 0, 149], 2, &mut fails);

    // ---- f7: static again — clean; f8: the camera SPINS (frame 7) and the
    // map must STILL not re-render: the baked camera is EXCLUDED from the
    // shadow signature (the light rig is world-fixed — the discriminator's
    // strongest form, live) ----
    let mut spin_updates_ok = true;
    for fi in 7..=8 {
        unsafe { (eng.frame)(); }
        let fx = unsafe { render_frame(gpu, eng, uniform, true)? };
        if fx.shadow_updates != 0 {
            fails.push(format!(
                "f{} (camera spinning) shadow_updates = {} (want 0 — the signature must exclude the camera)",
                fi, fx.shadow_updates
            ));
            spin_updates_ok = false;
        }
    }

    if fails.is_empty() {
        let spin = if spin_updates_ok { "camera-only frames stayed clean" } else { "SPIN DIRTY (see failures)" };
        println!(
            "[probe-shadow] PASS — wall lit vs shadow per-channel (green 197 vs 105, blue 149 vs 101); \
             caster frontlit; oracle control Lambert through the ABI; the shadow walked \
             +36 at f6 in both directions; {} — 10 pixel probes + feed asserts, 0 fails",
            spin
        );
        println!("[probe-shadow] f1 hash {:016x} | f6 hash {:016x}", f1.hash, f6.hash);
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe-shadow] FAIL {}", m);
        }
        Err(format!("shadow probe gate: {} failures", fails.len()))
    }
}

// ---------------------------------------------------------------------------
// v50: the pack-plane renderer probe gate (--probe-pak, demo/forge_pak)
//
// THE PAK'S FIRST RENDERER (P26.3's on-ramp): the consumer surface v49
// proved (verify + zero-copy views) finally WALKED by a real GPU — the
// host dequantizes through lila_pak_mesh_bbox (the manifest doctrine:
// presentation is the host's business), uploads the geometry, and renders
// both committed meshes depth-tested. The INDEX buffers upload straight
// from the engine's borrowed view (the host never copies them — wgpu's
// own staging allocator is its business; the 16-byte alignment law is
// what makes the borrow sound).
//
// THE CAMERA (fixed, hand-derived): a top-down ortho over world
// [0,256]^2 -> a dedicated 512x512 target (the cart's 96x96 screen is
// the draw-list's business, not the pak's); depth linear in [0,1] over
// 512 world units (the vs_mesh doctrine, w=1).
//   beads:  S=2048, T=(16,16,0)      -> world [16,144]^2, z in [0,48]
//   lattice: S=0.5,  T=(128,128,200) -> world [128,256]^2, z in [200,224]
// The two spans OVERLAP on [128,144]^2 with the beads nearer everywhere —
// beads draw FIRST, lattice SECOND, so a broken depth test paints the
// lattice over the beads and the overlap probes fail (the M5 shape).
//
// THE ORACLE (three-way pin): colors are FLAT per-triangle — the
// provoking vertex's (last-indexed, the Vulkan convention) RAW i16 z
// quant rides a flat i32 attribute, an EXACT integer through the whole
// pipeline. The 7-value ladder both fixtures quantize to (q =
// round(h/6*32767): 0, 5461, 10922, 16384, 21845, 27306, 32767) maps to
// 7 distinct colors; anything else renders MAGENTA (255,0,255) — an
// impossible color the full-image scan trips on. The banked probe table
// (below) was derived by scripts/probe_pak_calc.py — an INDEPENDENT
// pure-Python walk of the committed .lilapak — and the leg re-derives it
// LIVE from the engine's views in f64 before comparing the GPU output:
// file-side derivation, engine-side derivation, and the rendered pixels
// must all agree, cell by cell (covering-tri ordinal included — an index
// stream served from the wrong offset fails even if the pixels happen
// not to).
//
// THE DISCIPLINE RED LINES (the loud-consumer contract, through the
// renderer chair this time): a misaligned buffer fires -27 BY NAME; a
// tampered payload fires -8 BY NAME; a failed load installs NOTHING
// (every query still says -1); a cart re-init CLEARS the plane; a reload
// re-installs and re-renders the identical hash. A renderer that renders
// unverified bytes cannot pass this leg.
// ---------------------------------------------------------------------------

/// The dedicated 512x512 target's clear color (distinct from BG so a
/// probe meant for the cart's frame can never pass by accident).
const PAK_BG: [u32; 3] = [8, 12, 20];
const PAK_W: u32 = 512;
const PAK_H: u32 = 512;

/// The banked probe table (name, mesh 0=lattice 1=beads, px, py,
/// covering-tri ordinal or -1 for background, flat color).
/// Derived by scripts/probe_pak_calc.py from the committed
/// demo/forge_pak/game.lilapak; re-derived live by the leg.
const PAK_PROBES: &[(&str, u32, u32, u32, i32, [u32; 3])] = &[
    ("P1 beads c(0,0)", 1, 40, 36, 0, [40, 40, 200]),
    ("P2 beads c(1,0)", 1, 72, 36, 3, [40, 40, 200]),
    ("P3 beads c(2,3)", 1, 104, 132, 31, [40, 140, 160]),
    ("P4 beads c(5,2)", 1, 200, 100, 53, [170, 255, 110]),
    ("P5 beads c(7,7)", 1, 264, 260, 125, [40, 40, 200]),
    ("P6 beads c(3,6)", 1, 136, 228, 89, [60, 190, 140]),
    ("P7 beads c(0,4)", 1, 40, 164, 23, [110, 235, 120]),
    ("P8 lattice c(2,2)", 0, 291, 289, 15, [230, 255, 100]),
    ("P9 lattice c(3,3)", 0, 307, 305, 29, [60, 190, 140]),
    ("P10 lattice c(8,5)", 0, 387, 337, 158, [170, 255, 110]),
    ("P11 lattice c(15,15)", 0, 499, 497, 510, [170, 255, 110]),
    ("P12 lattice c(12,2)", 0, 451, 289, 151, [170, 255, 110]),
    ("P13 overlap: beads nearer", 1, 270, 264, 125, [40, 40, 200]),
    ("P14 overlap: beads nearer", 1, 262, 278, 125, [40, 40, 200]),
    ("P15 background", 1, 8, 8, -1, [8, 12, 20]),
    ("P16 background", 0, 400, 120, -1, [8, 12, 20]),
    ("P17 background", 0, 120, 400, -1, [8, 12, 20]),
];

/// The 7-value height ladder -> flat color (WGSL fs_pak mirrors this
/// EXACTLY; probe_pak_calc.py's PAL mirrors it a third time).
fn pak_palette(qz: i32) -> [u32; 3] {
    match qz {
        0 => [40, 40, 200],
        5461 => [40, 90, 180],
        10922 => [40, 140, 160],
        16384 => [60, 190, 140],
        21845 => [110, 235, 120],
        27306 => [170, 255, 110],
        32767 => [230, 255, 100],
        _ => [255, 0, 255], // the impossible marker
    }
}

/// One GPU vertex row: the dequantized position (f32, the upload path)
/// + the z quant as f32 (the exploded stream's per-tri color carrier —
/// SMOOTH, all three verts of each exploded tri carry the same value, so
/// interpolation is the constant; see WGSL_PAK's flat-trap note).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct PakVert {
    pos: [f32; 3],
    qz: f32,
}

/// repr(C) mirror of the WGSL PakU (80B: column-major model->clip + the
/// per-mesh tint for the indexed zero-copy render).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct PakU {
    m: [f32; 16],
    tint: [f32; 4],
}

/// The indexed zero-copy render's per-mesh tints — orange/cyan, distinct
/// from every ladder color, the background, and the magenta tripwire.
const PAK_TINTS: [[u32; 3]; 2] = [[0, 200, 255], [255, 130, 0]]; // [lattice, beads]

/// The indexed render's coverage/depth probes (px, py, want color).
const PAK_COVER: &[(&str, u32, u32, [u32; 3])] = &[
    ("T1 beads region (indexed, zero-copy idx)", 40, 36, [255, 130, 0]),
    ("T2 beads cell (5,2)", 200, 100, [255, 130, 0]),
    ("T3 lattice region (indexed, zero-copy idx)", 291, 289, [0, 200, 255]),
    ("T4 lattice cell (12,2)", 451, 289, [0, 200, 255]),
    ("T5 overlap: beads nearer (indexed depth)", 270, 264, [255, 130, 0]),
    ("T6 overlap: beads nearer (indexed depth)", 262, 278, [255, 130, 0]),
    ("T7 background", 8, 8, [8, 12, 20]),
    ("T8 background", 400, 120, [8, 12, 20]),
    ("T9 background", 120, 400, [8, 12, 20]),
];

/// A 16-byte-aligned whole-file buffer (the pointer contract). Vec's
/// allocator alignment is a Rust implementation detail, not a promise —
/// the engine's -27 fires on exactly this class, so the leg allocates
/// with the explicit alignment the ABI demands.
struct AlignedPak {
    ptr: *mut u8,
    len: usize,
}

impl AlignedPak {
    fn new(bytes: &[u8]) -> Result<Self, String> {
        let layout = std::alloc::Layout::from_size_align(bytes.len(), 16)
            .map_err(|e| format!("layout: {}", e))?;
        let ptr = unsafe { std::alloc::alloc(layout) };
        if ptr.is_null() {
            return Err("alloc failed".into());
        }
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len()) };
        Ok(Self { ptr, len: bytes.len() })
    }
    fn as_ptr(&self) -> *const u8 {
        self.ptr
    }
    fn len(&self) -> usize {
        self.len
    }
}

impl Drop for AlignedPak {
    fn drop(&mut self) {
        if let Ok(layout) = std::alloc::Layout::from_size_align(self.len, 16) {
            unsafe { std::alloc::dealloc(self.ptr, layout) };
        }
    }
}

/// The pak leg's own shader module (the group numbering of the uber
/// module belongs to the draw-list pipelines; this one is self-contained).
///
/// THE FLAT-INTERPOLATION TRAP (characterized by bisect on this stack —
/// llvmpipe / wgpu 30 — the vs_shadow helper-call trap's SIBLING): an
/// @interpolate(flat) i32 attribute came back tracking NO provoking
/// convention — the same pixel resolved to different vertices across two
/// builds whose only diff was the attribute's VALUE (a qz-keyed palette
/// said LAST-vertex, an ordinal-keyed palette said FIRST-vertex, and one
/// probe resolved to a vertex not in its covering tri at all). The route
/// around it: the host EXPLODES the index stream into per-triangle rows
/// carrying the tri's color value on ALL THREE verts — smooth
/// interpolation of three equal values IS the constant (error a few ulps,
/// snapped back by floor(q + 0.5) in the fragment), so the provoking
/// convention becomes HOST-side code (the last-indexed vertex — the
/// convention the banked table was derived under). The indexed draw
/// survives as its own tinted render (vs_pak_tint) — the ZERO-COPY
/// index-upload proof — with per-mesh constant colors.
// v75: the MOSAIC analytic-pass consumer — the engine's SCALAR pixel law
// (mosaic.zig's renderTileCore, the ABI oracle's own code path) ported to
// WGSL op-for-op, so the readback is comparable to lila_mosaic_render_tile
// BYTE FOR BYTE (all ten lanes: t bits, id, zq, nx/ny/nz bits, gr/gg/gb/ga
// bits). The tree is + - * / sqrt select only — the lila.h contract.
// Constants mirror the module verbatim: S_NEAR=0.5, S_FAR=50, EPS=2.5e-4,
// SKIP_R=1.001, SKIP_A=1e-4, tile edge 32.
const WGSL_MOSAIC: &str = r###"
// llvmpipe caps fragment-stage storage buffers at 4, so the feed packs
// into THREE storage buffers: the CSR bins (counts | offsets | flat, one
// u32 array), the per-prim table (hot 16 | cold 48 | prep 76 = 140 B =
// 35 u32 lanes, bitcast-read), and ONE read_write output (3 vec4<u32>
// rows per pixel: solid | normal bits | glow bits). The MATH is
// unchanged — mosaic.zig's scalar law op-for-op.
const MOS_NEAR: f32 = 0.5;
const MOS_FAR: f32 = 50.0;
const MOS_EPS: f32 = 2.5e-4;
const MOS_SKIP_R: f32 = 1.001;
const MOS_SKIP_A: f32 = 1.0e-4;
const MOS_NO_HIT: u32 = 0xFFFFFFFFu;
fn mos_inf() -> f32 { return bitcast<f32>(0x7F800000u); }
fn mos_ninf() -> f32 { return bitcast<f32>(0xFF800000u); }

struct MosUni {
    w: u32, h: u32, ntx: u32, nty: u32,
    ut: f32, vt: f32, ntile: u32, pad1: u32,
};
@group(0) @binding(0) var<uniform> mu: MosUni;
// bins layout: [0..ntile) counts | [ntile..2*ntile+1) offsets | [2*ntile+1..) flat ids
@group(0) @binding(1) var<storage> bins: array<u32>;
// table: 35 u32 lanes per prim —
//   0..3    hot row (cx, cy, cz, rb) — the contract's per-scene upload,
//           carried though the walk reads prep's oc/rb2 (the reject's own words)
//   4..7    quat (unused by the walk)
//   8..11   k0 k1 k2 k3
//   12..13  z0 z1
//   14      kind | flags<<8 | token<<16
//   15      rgba
//   16..22  ocx ocy ocz oc2 rb2 t_base ident
//   23..25  lx ly lz
//   26..34  r0x r0y r0z r1x r1y r1z r2x r2y r2z
@group(0) @binding(2) var<storage> tabs: array<u32>;
// output: 3 vec4<u32> rows per pixel — (id, zq, t_bits, det) | (nx, ny, nz, 0) bits | (gr, gg, gb, ga) bits
@group(0) @binding(3) var<storage, read_write> out_rows: array<vec4<u32>>;

struct MosQuad { has: bool, t0: f32, t1: f32 }
// solveQuad — mosaic.zig's stable form: q = -(h + copysign(s, h)) avoids
// the cancellation; exact copysign via select on h's sign.
fn mos_solveQuad(A: f32, h: f32, C: f32) -> MosQuad {
    if (A == 0.0) {
        if (h == 0.0) { return MosQuad(false, 0.0, 0.0); }
        let t = -C / (2.0 * h);
        return MosQuad(true, t, t);
    }
    let disc = h * h - A * C;
    if (disc < 0.0) { return MosQuad(false, 0.0, 0.0); }
    let s = sqrt(disc);
    let q = -(h + select(-s, s, h >= 0.0));
    if (q == 0.0) { return MosQuad(true, 0.0, 0.0); }
    let t1 = q / A;
    let t2 = C / q;
    return MosQuad(true, min(t1, t2), max(t1, t2));
}

struct MosQiv { n: u32, lo: array<f32, 2>, hi: array<f32, 2> }
// quadInside — the inside set (f < 0) along the ray, up to TWO ascending
// intervals. THE LAW: A>0 between roots; A<0 outside BOTH (two branches);
// A<0 & no roots: everywhere; A==0: one half-line (or everywhere iff C<0).
fn mos_quadInside(A: f32, h: f32, C: f32, rq: MosQuad) -> MosQiv {
    var out: MosQiv;
    out.n = 0u;
    if (A == 0.0) {
        if (h == 0.0) {
            if (C < 0.0) { out.n = 1u; out.lo[0] = mos_ninf(); out.hi[0] = mos_inf(); }
            return out;
        }
        let tr = -C / (2.0 * h);
        out.n = 1u;
        if (h > 0.0) { out.lo[0] = mos_ninf(); out.hi[0] = tr; }
        else { out.lo[0] = tr; out.hi[0] = mos_inf(); }
        return out;
    }
    if (!rq.has) {
        if (A < 0.0) { out.n = 1u; out.lo[0] = mos_ninf(); out.hi[0] = mos_inf(); }
        return out;
    }
    if (A > 0.0) { out.n = 1u; out.lo[0] = rq.t0; out.hi[0] = rq.t1; }
    else {
        out.n = 2u;
        out.lo[0] = mos_ninf(); out.hi[0] = rq.t0;
        out.lo[1] = rq.t1; out.hi[1] = mos_inf();
    }
    return out;
}

struct MosSlab { ok: bool, lo: f32, hi: f32, dlo: u32, dhi: u32 }
// zSlab — the local z-slab interval with cap identities (dz < 0 swaps them).
fn mos_zSlab(oz: f32, dz: f32, z0: f32, z1: f32) -> MosSlab {
    if (dz == 0.0) {
        if (oz < z0 || oz > z1) { return MosSlab(false, 0.0, 0.0, 0u, 0u); }
        return MosSlab(true, mos_ninf(), mos_inf(), 1u, 2u);
    }
    let rcp = 1.0 / dz;
    let ta = (z0 - oz) * rcp;
    let tb = (z1 - oz) * rcp;
    if (ta <= tb) { return MosSlab(true, ta, tb, 1u, 2u); }
    return MosSlab(true, tb, ta, 2u, 1u);
}

struct MosTrace { hit: bool, t: f32, detail: u32 }
// solidPick — clip the quadric's intervals to the slab, first visible
// entry (or exit when inside). detail names the winning bound by EXACT
// float equality, never a recompute.
fn mos_solidPick(q: MosQiv, s: MosSlab) -> MosTrace {
    for (var i: u32 = 0u; i < q.n; i = i + 1u) {
        let lo = max(q.lo[i], s.lo);
        let hi = min(q.hi[i], s.hi);
        if (lo > hi) { continue; }
        if (hi <= MOS_NEAR) { continue; }
        if (lo > MOS_NEAR) {
            if (lo > MOS_FAR) { return MosTrace(false, 0.0, 0u); }
            return MosTrace(true, lo, select(0u, s.dlo, s.lo > q.lo[i]));
        }
        if (hi > MOS_FAR) { return MosTrace(false, 0.0, 0u); }
        return MosTrace(true, hi, select(0u, s.dhi, s.hi < q.hi[i]));
    }
    return MosTrace(false, 0.0, 0u);
}

// tracePrim — the per-kind closed form, the scalar law verbatim.
// kind codes: 0=ellipsoid 1=cylinder 2=cone 3=paraboloid 4=hyperboloid
//             5=box 6=disc 8=capsule (7=glow handled on the world path)
fn mos_tracePrim(kind: u32, k0: f32, k1: f32, k2: f32, k3: f32,
                 z0: f32, z1: f32,
                 lx: f32, ly: f32, lz: f32,
                 dx: f32, dy: f32, dz: f32) -> MosTrace {
    if (kind == 0u) { // ellipsoid (self-bounded)
        let A = k0 * dx * dx + k1 * dy * dy + k2 * dz * dz;
        let h = k0 * lx * dx + k1 * ly * dy + k2 * lz * dz;
        let C = k0 * lx * lx + k1 * ly * ly + k2 * lz * lz - 1.0;
        return mos_solidPick(mos_quadInside(A, h, C, mos_solveQuad(A, h, C)),
                             MosSlab(true, mos_ninf(), mos_inf(), 1u, 2u));
    }
    if (kind == 1u) { // cylinder
        let A = k0 * dx * dx + k1 * dy * dy;
        let h = k0 * lx * dx + k1 * ly * dy;
        let C = k0 * lx * lx + k1 * ly * ly - 1.0;
        let s = mos_zSlab(lz, dz, z0, z1);
        if (!s.ok) { return MosTrace(false, 0.0, 0u); }
        return mos_solidPick(mos_quadInside(A, h, C, mos_solveQuad(A, h, C)), s);
    }
    if (kind == 2u) { // cone: f = k0 x^2 + k1 y^2 - (k2 z + k3)^2
        let rz = k2 * lz + k3;
        let rdz = k2 * dz;
        let A = k0 * dx * dx + k1 * dy * dy - rdz * rdz;
        let h = k0 * lx * dx + k1 * ly * dy - rz * rdz;
        let C = k0 * lx * lx + k1 * ly * ly - rz * rz;
        let s = mos_zSlab(lz, dz, z0, z1);
        if (!s.ok) { return MosTrace(false, 0.0, 0u); }
        return mos_solidPick(mos_quadInside(A, h, C, mos_solveQuad(A, h, C)), s);
    }
    if (kind == 3u) { // paraboloid: f = k0 x^2 + k1 y^2 - z
        let A = k0 * dx * dx + k1 * dy * dy;
        let h = k0 * lx * dx + k1 * ly * dy - 0.5 * dz;
        let C = k0 * lx * lx + k1 * ly * ly - lz;
        let s = mos_zSlab(lz, dz, z0, z1);
        if (!s.ok) { return MosTrace(false, 0.0, 0u); }
        return mos_solidPick(mos_quadInside(A, h, C, mos_solveQuad(A, h, C)), s);
    }
    if (kind == 4u) { // hyperboloid: f = k0 x^2 + k1 y^2 - k2 z^2 - 1
        let A = k0 * dx * dx + k1 * dy * dy - k2 * dz * dz;
        let h = k0 * lx * dx + k1 * ly * dy - k2 * lz * dz;
        let C = k0 * lx * lx + k1 * ly * ly - k2 * lz * lz - 1.0;
        let s = mos_zSlab(lz, dz, z0, z1);
        if (!s.ok) { return MosTrace(false, 0.0, 0u); }
        return mos_solidPick(mos_quadInside(A, h, C, mos_solveQuad(A, h, C)), s);
    }
    if (kind == 5u) { // box: unit-cube trick, 3 slabs, NaN-free
        let ox = lx * k0; let oy = ly * k1; let oz = lz * k2;
        let ddx = dx * k0; let ddy = dy * k1; let ddz = dz * k2;
        var lo = mos_ninf(); var hi = mos_inf();
        var dlo = 0u; var dhi = 0u;
        if (ddx == 0.0) {
            if (ox < -1.0 || ox > 1.0) { return MosTrace(false, 0.0, 0u); }
        } else {
            let rcp = 1.0 / ddx;
            let ta = (-1.0 - ox) * rcp;
            let tb = (1.0 - ox) * rcp;
            let ta2 = min(ta, tb); let tb2 = max(ta, tb);
            if (ta2 > lo) { lo = ta2; dlo = select(4u, 3u, ta <= tb); }
            if (tb2 < hi) { hi = tb2; dhi = select(3u, 4u, ta <= tb); }
        }
        if (ddy == 0.0) {
            if (oy < -1.0 || oy > 1.0) { return MosTrace(false, 0.0, 0u); }
        } else {
            let rcp = 1.0 / ddy;
            let ta = (-1.0 - oy) * rcp;
            let tb = (1.0 - oy) * rcp;
            let ta2 = min(ta, tb); let tb2 = max(ta, tb);
            if (ta2 > lo) { lo = ta2; dlo = select(6u, 5u, ta <= tb); }
            if (tb2 < hi) { hi = tb2; dhi = select(5u, 6u, ta <= tb); }
        }
        if (ddz == 0.0) {
            if (oz < -1.0 || oz > 1.0) { return MosTrace(false, 0.0, 0u); }
        } else {
            let rcp = 1.0 / ddz;
            let ta = (-1.0 - oz) * rcp;
            let tb = (1.0 - oz) * rcp;
            let ta2 = min(ta, tb); let tb2 = max(ta, tb);
            if (ta2 > lo) { lo = ta2; dlo = select(8u, 7u, ta <= tb); }
            if (tb2 < hi) { hi = tb2; dhi = select(7u, 8u, ta <= tb); }
        }
        if (lo > hi) { return MosTrace(false, 0.0, 0u); }
        if (lo > MOS_NEAR) {
            if (lo > MOS_FAR) { return MosTrace(false, 0.0, 0u); }
            return MosTrace(true, lo, dlo);
        }
        if (hi <= MOS_NEAR || hi > MOS_FAR) { return MosTrace(false, 0.0, 0u); }
        return MosTrace(true, hi, dhi);
    }
    if (kind == 6u) { // disc: plane z = z0 + the conic 2D coverage
        if (dz == 0.0) { return MosTrace(false, 0.0, 0u); }
        let t = (z0 - lz) * (1.0 / dz);
        if (t <= MOS_NEAR || t > MOS_FAR) { return MosTrace(false, 0.0, 0u); }
        let px = lx + t * dx;
        let py = ly + t * dy;
        if (k0 * px * px + k1 * py * py > 1.0) { return MosTrace(false, 0.0, 0u); }
        return MosTrace(true, t, 0u);
    }
    // capsule (8): the convex-union law — cylinder piece ∪ two cap spheres
    var t_in = mos_inf(); var t_out = mos_ninf();
    var det_in = 0u; var det_out = 0u;
    {
        let s = mos_zSlab(lz, dz, z0, z1);
        if (s.ok) {
            let A = k0 * (dx * dx + dy * dy);
            let h = k0 * (lx * dx + ly * dy);
            let C = k0 * (lx * lx + ly * ly) - 1.0;
            let q = mos_quadInside(A, h, C, mos_solveQuad(A, h, C));
            for (var bi: u32 = 0u; bi < q.n; bi = bi + 1u) {
                let lo = max(q.lo[bi], s.lo);
                let hi = min(q.hi[bi], s.hi);
                if (lo > hi) { continue; }
                if (lo < t_in) { t_in = lo; det_in = select(0u, s.dlo, s.lo > q.lo[bi]); }
                if (hi > t_out) { t_out = hi; det_out = select(0u, s.dhi, s.hi < q.hi[bi]); }
            }
        }
    }
    {
        let oz = lz - z0;
        let As = k0 * (dx * dx + dy * dy + dz * dz);
        let hs = k0 * (lx * dx + ly * dy + oz * dz);
        let Cs = k0 * (lx * lx + ly * ly + oz * oz) - 1.0;
        let rq = mos_solveQuad(As, hs, Cs);
        if (rq.has) {
            if (rq.t0 < t_in) { t_in = rq.t0; det_in = 9u; }
            if (rq.t1 > t_out) { t_out = rq.t1; det_out = 9u; }
        }
    }
    {
        let oz = lz - z1;
        let As = k0 * (dx * dx + dy * dy + dz * dz);
        let hs = k0 * (lx * dx + ly * dy + oz * dz);
        let Cs = k0 * (lx * lx + ly * ly + oz * oz) - 1.0;
        let rq = mos_solveQuad(As, hs, Cs);
        if (rq.has) {
            if (rq.t0 < t_in) { t_in = rq.t0; det_in = 10u; }
            if (rq.t1 > t_out) { t_out = rq.t1; det_out = 10u; }
        }
    }
    if (t_in > t_out) { return MosTrace(false, 0.0, 0u); }
    if (t_out <= MOS_NEAR) { return MosTrace(false, 0.0, 0u); }
    if (t_in > MOS_NEAR) {
        if (t_in > MOS_FAR) { return MosTrace(false, 0.0, 0u); }
        return MosTrace(true, t_in, det_in);
    }
    if (t_out > MOS_FAR) { return MosTrace(false, 0.0, 0u); }
    return MosTrace(true, t_out, det_out);
}

// shadeNormal — the winner's outward unit world normal: the analytic
// gradient of the kind's implicit at the hit point (detail selects cap/
// face gradients). To world via the prep rows column-wise, normalized.
fn mos_shadeNormal(tb: u32, dx: f32, dy: f32, dz: f32, t: f32, detail: u32) -> vec3<f32> {
    let kind = tabs[tb + 14u] & 0xFFu;
    let k0 = bitcast<f32>(tabs[tb + 8u]);
    let k1 = bitcast<f32>(tabs[tb + 9u]);
    let k2 = bitcast<f32>(tabs[tb + 10u]);
    let k3 = bitcast<f32>(tabs[tb + 11u]);
    let z0 = bitcast<f32>(tabs[tb + 12u]);
    let z1 = bitcast<f32>(tabs[tb + 13u]);
    let m0x = bitcast<f32>(tabs[tb + 26u]); let m0y = bitcast<f32>(tabs[tb + 27u]); let m0z = bitcast<f32>(tabs[tb + 28u]);
    let m1x = bitcast<f32>(tabs[tb + 29u]); let m1y = bitcast<f32>(tabs[tb + 30u]); let m1z = bitcast<f32>(tabs[tb + 31u]);
    let m2x = bitcast<f32>(tabs[tb + 32u]); let m2y = bitcast<f32>(tabs[tb + 33u]); let m2z = bitcast<f32>(tabs[tb + 34u]);
    let lx = bitcast<f32>(tabs[tb + 23u]); let ly = bitcast<f32>(tabs[tb + 24u]); let lz = bitcast<f32>(tabs[tb + 25u]);
    // local ray (shadeNormal ALWAYS rotates via the rows — no ident fast path)
    let ldx = m0x * dx + m0y * dy + m0z * dz;
    let ldy = m1x * dx + m1y * dy + m1z * dz;
    let ldz = m2x * dx + m2y * dy + m2z * dz;
    // local hit point
    let hx = lx + t * ldx;
    let hy = ly + t * ldy;
    let hz = lz + t * ldz;
    var nx = 0.0; var ny = 0.0; var nz = 0.0;
    if (kind == 0u) { // ellipsoid
        nx = k0 * hx; ny = k1 * hy; nz = k2 * hz;
    } else if (kind == 1u || kind == 2u || kind == 3u || kind == 4u) {
        // the slab'd quadrics share the cap rule
        if (detail == 1u) { nz = -1.0; }
        else if (detail == 2u) { nz = 1.0; }
        else if (kind == 1u) { nx = k0 * hx; ny = k1 * hy; }
        else if (kind == 2u) {
            let rz = k2 * hz + k3;
            nx = k0 * hx; ny = k1 * hy; nz = -rz * k2;
        } else if (kind == 3u) { nx = k0 * hx; ny = k1 * hy; nz = -0.5; }
        else { nx = k0 * hx; ny = k1 * hy; nz = -k2 * hz; }
    } else if (kind == 5u || kind == 6u) {
        // flat faces: the detail IS the normal (disc: plane, ray-facing)
        if (detail == 3u) { nx = -1.0; }
        else if (detail == 4u) { nx = 1.0; }
        else if (detail == 5u) { ny = -1.0; }
        else if (detail == 6u) { ny = 1.0; }
        else if (detail == 7u) { nz = -1.0; }
        else if (detail == 8u) { nz = 1.0; }
        else if (kind == 6u) { nz = select(1.0, -1.0, ldz > 0.0); }
    } else if (kind == 8u) { // capsule
        if (detail == 9u || detail == 10u) {
            let zc = select(z1, z0, detail == 9u);
            nx = hx; ny = hy; nz = hz - zc;
        } else { nx = hx; ny = hy; }
    }
    // to world (R rows column-wise), then normalize
    var wx = m0x * nx + m1x * ny + m2x * nz;
    var wy = m0y * nx + m1y * ny + m2y * nz;
    var wz = m0z * nx + m1z * ny + m2z * nz;
    let len = sqrt(wx * wx + wy * wy + wz * wz);
    if (len > 0.0) { wx = wx / len; wy = wy / len; wz = wz / len; }
    return vec3<f32>(wx, wy, wz);
}

@vertex
fn vs_mosaic(@builtin(vertex_index) vi: u32) -> @builtin(position) vec4<f32> {
    var p = array<vec2<f32>, 3>(vec2<f32>(-1.0, -1.0), vec2<f32>(3.0, -1.0), vec2<f32>(-1.0, 3.0));
    return vec4<f32>(p[vi], 0.0, 1.0);
}

// The pixel law — renderTileCore's walk verbatim: ray dirs from the
// uniform, the tile's CSR list near-to-far, the t_base skip, the world
// bounding-sphere reject, glow additive in list order, solids min-t
// first-wins. Output rows mirror mosaic.Hit (40 B) as bit-lanes.
@fragment
fn fs_mosaic(@builtin(position) pos: vec4<f32>) -> @location(0) vec4<f32> {
    let px = u32(pos.x);
    let py = u32(pos.y);
    let idx = py * mu.w + px;
    let tx = px / 32u;
    let ty = py / 32u;
    let ti = ty * mu.ntx + tx;
    let nt = mu.ntile;
    let cnt = bins[ti];
    let off = bins[nt + ti];
    let flat_base = 2u * nt + 1u;
    let du = 2.0 * mu.ut / f32(mu.w);
    let dv = 2.0 * mu.vt / f32(mu.h);
    let dx = -mu.ut + du * (f32(px) + 0.5);
    let dy = mu.vt - dv * (f32(py) + 0.5);
    let dz = 1.0;
    let d2 = dx * dx + dy * dy + 1.0;
    let inv_d2 = 1.0 / d2;
    let rcp_d = 1.0 / sqrt(d2);
    var best_t = MOS_FAR;
    var best_id = MOS_NO_HIT;
    var best_det = 0u;
    var best_tb = 0u;
    var gr = 0.0; var gg = 0.0; var gb = 0.0; var ga = 0.0;
    for (var i = 0u; i < cnt; i = i + 1u) {
        let id = bins[flat_base + off + i];
        let tb = id * 35u;
        let ocx = bitcast<f32>(tabs[tb + 16u]); let ocy = bitcast<f32>(tabs[tb + 17u]); let ocz = bitcast<f32>(tabs[tb + 18u]);
        let oc2 = bitcast<f32>(tabs[tb + 19u]); let rb2 = bitcast<f32>(tabs[tb + 20u]);
        let t_base = bitcast<f32>(tabs[tb + 21u]);
        let ident = tabs[tb + 22u] & 0xFFu;
        if (t_base * rcp_d > best_t * MOS_SKIP_R + MOS_SKIP_A) { continue; }
        let tca = ocx * dx + ocy * dy + ocz * dz;
        let dmin2 = oc2 - tca * tca * inv_d2;
        if (dmin2 > rb2) { continue; }
        let kind = tabs[tb + 14u] & 0xFFu;
        if (kind == 7u) {
            // glow: closest approach on the [S_NEAR, S_FAR] segment
            var tt = tca * inv_d2;
            var dd = dmin2;
            if (tt < MOS_NEAR) {
                tt = MOS_NEAR;
                let rx = ocx - tt * dx; let ry = ocy - tt * dy; let rz = ocz - tt * dz;
                dd = rx * rx + ry * ry + rz * rz;
            } else if (tt > MOS_FAR) {
                tt = MOS_FAR;
                let rx = ocx - tt * dx; let ry = ocy - tt * dy; let rz = ocz - tt * dz;
                dd = rx * rx + ry * ry + rz * rz;
            }
            var a = 1.0 - dd * bitcast<f32>(tabs[tb + 9u]); // k1 = 1/R^2
            if (a < 0.0) { a = 0.0; }
            a = a * a; // the C1 compact kernel
            if (a > 0.0) {
                let rgba = tabs[tb + 15u];
                let cr = f32((rgba >> 24u) & 0xFFu) * (1.0 / 255.0);
                let cg = f32((rgba >> 16u) & 0xFFu) * (1.0 / 255.0);
                let cb = f32((rgba >> 8u) & 0xFFu) * (1.0 / 255.0);
                let ca = f32(rgba & 0xFFu) * (1.0 / 255.0);
                gr = gr + a * cr; gg = gg + a * cg;
                gb = gb + a * cb; ga = ga + a * ca;
            }
            continue;
        }
        let lx = bitcast<f32>(tabs[tb + 23u]); let ly = bitcast<f32>(tabs[tb + 24u]); let lz = bitcast<f32>(tabs[tb + 25u]);
        let ldx = select(bitcast<f32>(tabs[tb + 26u]) * dx + bitcast<f32>(tabs[tb + 27u]) * dy + bitcast<f32>(tabs[tb + 28u]) * dz, dx, ident != 0u);
        let ldy = select(bitcast<f32>(tabs[tb + 29u]) * dx + bitcast<f32>(tabs[tb + 30u]) * dy + bitcast<f32>(tabs[tb + 31u]) * dz, dy, ident != 0u);
        let ldz = select(bitcast<f32>(tabs[tb + 32u]) * dx + bitcast<f32>(tabs[tb + 33u]) * dy + bitcast<f32>(tabs[tb + 34u]) * dz, dz, ident != 0u);
        let tr = mos_tracePrim(kind,
            bitcast<f32>(tabs[tb + 8u]), bitcast<f32>(tabs[tb + 9u]),
            bitcast<f32>(tabs[tb + 10u]), bitcast<f32>(tabs[tb + 11u]),
            bitcast<f32>(tabs[tb + 12u]), bitcast<f32>(tabs[tb + 13u]),
            lx, ly, lz, ldx, ldy, ldz);
        if (tr.hit) {
            if (tr.t < best_t) {
                best_t = tr.t; best_id = id; best_det = tr.detail; best_tb = tb;
            }
        }
    }
    var out_id = MOS_NO_HIT;
    var out_t = -1.0;
    var out_zq = 0u;
    var nx = 0.0; var ny = 0.0; var nz = 0.0;
    if (best_id != MOS_NO_HIT) {
        let n3 = mos_shadeNormal(best_tb, dx, dy, dz, best_t, best_det);
        out_id = best_id;
        out_t = best_t;
        out_zq = u32(floor(best_t / MOS_EPS));
        nx = n3.x; ny = n3.y; nz = n3.z;
    }
    let r0 = idx * 3u;
    out_rows[r0] = vec4<u32>(out_id, out_zq, bitcast<u32>(out_t), 0u);
    out_rows[r0 + 1u] = vec4<u32>(bitcast<u32>(nx), bitcast<u32>(ny), bitcast<u32>(nz), 0u);
    out_rows[r0 + 2u] = vec4<u32>(bitcast<u32>(gr), bitcast<u32>(gg), bitcast<u32>(gb), bitcast<u32>(ga));
    return vec4<f32>(0.0, 0.0, 0.0, 1.0);
}
"###;

const WGSL_PAK: &str = r###"
struct PakU { m: mat4x4<f32>, tint: vec4f };
@group(0) @binding(0) var<uniform> pak_m: PakU;

struct PakOut {
    @builtin(position) pos: vec4f,
    @location(0) qz: f32,
};

@vertex
fn vs_pak(
    @location(0) p: vec3f,
    @location(1) qz: f32,
) -> PakOut {
    var out: PakOut;
    out.pos = pak_m.m * vec4f(p, 1.0);
    out.qz = qz;
    return out;
}

@fragment
fn fs_pak(in: PakOut) -> @location(0) vec4f {
    // the 7-value ladder (q = round(h/6*32767) both fixtures share),
    // mirrored from pak_palette() — the exploded stream carries the tri's
    // value on all 3 verts, so interpolation is the constant + ulps; the
    // floor snaps it back to the exact integer. Anything off the ladder
    // renders MAGENTA — the impossible-color tripwire.
    let q = floor(in.qz + 0.5);
    var c: vec3f;
    if (q == 0.0)          { c = vec3f(40.0, 40.0, 200.0); }
    else if (q == 5461.0)  { c = vec3f(40.0, 90.0, 180.0); }
    else if (q == 10922.0) { c = vec3f(40.0, 140.0, 160.0); }
    else if (q == 16384.0) { c = vec3f(60.0, 190.0, 140.0); }
    else if (q == 21845.0) { c = vec3f(110.0, 235.0, 120.0); }
    else if (q == 27306.0) { c = vec3f(170.0, 255.0, 110.0); }
    else if (q == 32767.0) { c = vec3f(230.0, 255.0, 100.0); }
    else                     { c = vec3f(255.0, 0.0, 255.0); }
    return vec4f(c / 255.0, 1.0);
}

// the indexed zero-copy render: positions only, the per-mesh tint rides
// the uniform (coverage + depth proofs; constant colors — exact)
struct TintOut {
    @builtin(position) pos: vec4f,
};

@vertex
fn vs_pak_tint(@location(0) p: vec3f) -> TintOut {
    var out: TintOut;
    out.pos = pak_m.m * vec4f(p, 1.0);
    return out;
}

@fragment
fn fs_pak_tint(in: TintOut) -> @location(0) vec4f {
    return pak_m.tint;
}
"###;

/// The engine-side reference walk's mesh snapshot (f64 — the dequant
/// recipe in full precision; probe margins dwarf the f32 upload path).
struct WalkMesh {
    scale: f64,
    tx: f64,
    ty: f64,
    verts: Vec<[f64; 3]>,
    idx: Vec<u32>,
    qz: Vec<i32>,
}

impl WalkMesh {
    /// Which tri covers the pixel center, in index order (the covering
    /// tri of a strictly-inside point is unique — first match wins ties
    /// that cannot happen at the banked probes).
    fn cover(&self, px: u32, py: u32) -> Option<usize> {
        let wx = (px as f64 + 0.5) / 2.0;
        let wy = (py as f64 + 0.5) / 2.0;
        let sx = (wx - self.tx) / self.scale;
        let sy = (wy - self.ty) / self.scale;
        for t in 0..self.idx.len() / 3 {
            let a = self.verts[self.idx[t * 3] as usize];
            let b = self.verts[self.idx[t * 3 + 1] as usize];
            let c = self.verts[self.idx[t * 3 + 2] as usize];
            let d1 = (b[0] - a[0]) * (sy - a[1]) - (b[1] - a[1]) * (sx - a[0]);
            let d2 = (c[0] - b[0]) * (sy - b[1]) - (c[1] - b[1]) * (sx - b[0]);
            let d3 = (a[0] - c[0]) * (sy - c[1]) - (a[1] - c[1]) * (sx - c[0]);
            let pos = d1 >= 0.0 && d2 >= 0.0 && d3 >= 0.0;
            let neg = d1 <= 0.0 && d2 <= 0.0 && d3 <= 0.0;
            if pos || neg {
                return Some(t);
            }
        }
        None
    }
    /// The flat color at a pixel: the covering tri's provoking (last)
    /// vertex's raw z quant -> the shared palette.
    fn flat_color(&self, px: u32, py: u32) -> Option<([u32; 3], usize)> {
        let t = self.cover(px, py)?;
        let qz = self.qz[self.idx[t * 3 + 2] as usize];
        Some((pak_palette(qz), t))
    }
}

fn run_probe_pak(
    gpu: &Gpu,
    eng: &Engine,
    pak_path: &std::path::Path,
    cart_bytes: &[u8],
) -> Result<(), String> {
    let mut fails: Vec<String> = Vec::new();
    let device = &gpu.device;
    let queue = &gpu.queue;

    // ---- the load (aligned borrow, the pointer contract) ----
    let file = fs::read(pak_path).map_err(|e| format!("read {}: {}", pak_path.display(), e))?;
    let pak = AlignedPak::new(&file)?;
    let err_name = |code: i32| -> String {
        let mut buf = [0u8; 128];
        let n = unsafe { (eng.pak_error_name)(code, buf.as_mut_ptr(), buf.len() as u32) };
        if n < 0 {
            return format!("<unknown {}>", code);
        }
        let end = (n as usize).min(buf.len() - 1);
        String::from_utf8_lossy(&buf[..end]).into_owned()
    };

    let rc = unsafe { (eng.pak_load)(pak.as_ptr(), pak.len()) };
    if rc != 10 {
        return Err(format!(
            "lila_pak_load = {} ({}) — want 10 regions",
            rc,
            err_name(rc)
        ));
    }

    // ---- the feed shape (NON-VACUITY first, the standing lesson) ----
    let nreg = unsafe { (eng.pak_region_count)() };
    if nreg != 10 {
        fails.push(format!("region_count = {} (want 10)", nreg));
    }
    let mut tag = [0u8; 4];
    let mut ridx = 0u32;
    let mut rlen = 0u32;
    let r0 = unsafe { (eng.pak_region)(0, tag.as_mut_ptr(), &mut ridx, &mut rlen) };
    if r0 != 0 || &tag != b"LMAN" || rlen != 1516 {
        fails.push(format!(
            "region 0 = ({:?}, {}, rc {}) — want (LMAN, 1516)",
            &tag, rlen, r0
        ));
    }
    // the manifest bytes: the entity bindings + the cart pairing pin
    let lman_ptr = unsafe { (eng.pak_region_ptr)(0) };
    if lman_ptr.is_null() {
        fails.push("region_ptr(0) = NULL".into());
    } else {
        let lman = unsafe { std::slice::from_raw_parts(lman_ptr, rlen as usize) };
        let s = String::from_utf8_lossy(lman);
        for needle in ["Lattice", "Beads", "daf45ea26cb5379de3e0a7b3806c374fba6cc913a028378624e2a769b09082a8"] {
            if !s.contains(needle) {
                fails.push(format!("LMAN manifest missing {:?}", needle));
            }
        }
    }

    let nmesh = unsafe { (eng.pak_mesh_count)() };
    if nmesh != 2 {
        fails.push(format!("mesh_count = {} (want 2 — NON-VACUOUS)", nmesh));
    }
    // (region, verts, tris, meshlets, lods, bbox extent bits) — the banked
    // committed-fixture facts, bits compared (dyadic: exact in f32)
    let want: [(u32, u32, u32, u32, u32, [u32; 3]); 2] = [
        (8, 353, 512, 8, 0, [256.0f32.to_bits(), 256.0f32.to_bits(), 48.0f32.to_bits()]),
        (9, 88, 128, 2, 1, [0.0625f32.to_bits(), 0.0625f32.to_bits(), 0.0234375f32.to_bits()]),
    ];
    let mut bbox = [[0f32; 3]; 2];
    let mut bext = [[0f32; 3]; 2];
    for (i, w) in want.iter().enumerate() {
        let reg = unsafe { (eng.pak_mesh_region)(i as u32) };
        let nv = unsafe { (eng.pak_mesh_vert_count)(i as u32) };
        let nt = unsafe { (eng.pak_mesh_tri_count)(i as u32) };
        let nml = unsafe { (eng.pak_mesh_meshlet_count)(i as u32) };
        let nlod = unsafe { (eng.pak_mesh_lod_count)(i as u32) };
        let bbrc = unsafe { (eng.pak_mesh_bbox)(i as u32, bbox[i].as_mut_ptr(), bext[i].as_mut_ptr()) };
        if (reg, nv, nt, nml, nlod, bbrc) != (w.0 as i32, w.1 as i32, w.2 as i32, w.3 as i32, w.4 as i32, 0) {
            fails.push(format!(
                "mesh {} = (region {}, nv {}, nt {}, nml {}, nlod {}, bbox rc {}) — want {:?}",
                i, reg, nv, nt, nml, nlod, bbrc, w
            ));
        }
        let bits = [bext[i][0].to_bits(), bext[i][1].to_bits(), bext[i][2].to_bits()];
        if bits != w.5 {
            fails.push(format!(
                "mesh {} bbox extent bits {:?} (want {:?} — the dequant box drifted)",
                i, bits, w.5
            ));
        }
        if bbox[i] != [0.0, 0.0, 0.0] {
            fails.push(format!("mesh {} bbox min {:?} (want the origin)", i, bbox[i]));
        }
        // meshlet tiling: tri ranges tile [0,nt), vert ranges tile [0,nv)
        let ml_ptr = unsafe { (eng.pak_mesh_meshlets)(i as u32) };
        if ml_ptr.is_null() {
            fails.push(format!("meshlets({}) = NULL", i));
        } else {
            let mls = unsafe { std::slice::from_raw_parts(ml_ptr, nml.max(0) as usize) };
            let tri_sum: u32 = mls.iter().map(|m| m.tri_count).sum();
            let vert_sum: u32 = mls.iter().map(|m| m.vert_count).sum();
            if tri_sum != w.2 || vert_sum != w.1 {
                fails.push(format!(
                    "mesh {} meshlet tiling ({}, {}) — want ({}, {})",
                    i, tri_sum, vert_sum, w.2, w.1
                ));
            }
        }
    }
    // the LOD half of the consumer: beads carry ONE level over BOTH meshlets
    let lod_ptr = unsafe { (eng.pak_mesh_lods)(1) };
    let lod_ids_ptr = unsafe { (eng.pak_mesh_lod_ids)(1) };
    if lod_ptr.is_null() || lod_ids_ptr.is_null() {
        fails.push("beads LOD views = NULL".into());
    } else {
        let lods = unsafe { std::slice::from_raw_parts(lod_ptr, 1) };
        if lods[0].n_ids != 2 {
            fails.push(format!("beads LOD[0].n_ids = {} (want 2 — both meshlets)", lods[0].n_ids));
        }
        let ids = unsafe { std::slice::from_raw_parts(lod_ids_ptr.add(lods[0].first_id as usize), lods[0].n_ids as usize) };
        if ids.iter().any(|&id| id >= 2) {
            fails.push(format!("beads LOD ids {:?} out of meshlet range", ids));
        }
    }

    // ---- the reference walk + the GPU upload ----
    // meshes[0] = lattice (S=0.5, T=(128,128,200)); meshes[1] = beads
    // (S=2048, T=(16,16,0)). All matrix entries dyadic -> exact f32.
    let models: [(f64, f64, f64, f64); 2] = [(0.5, 128.0, 128.0, 200.0), (2048.0, 16.0, 16.0, 0.0)];
    let mut walks: Vec<WalkMesh> = Vec::new();
    let mut vbufs: Vec<wgpu::Buffer> = Vec::new();
    let mut xbufs: Vec<wgpu::Buffer> = Vec::new();
    let mut ibufs: Vec<wgpu::Buffer> = Vec::new();
    let mut ubufs: Vec<wgpu::Buffer> = Vec::new();
    let mut bgs: Vec<wgpu::BindGroup> = Vec::new();
    let mut total_vert_rows = 0usize;
    let mut total_exploded_rows = 0usize;
    let mut total_idx = 0usize;

    for i in 0..2usize {
        let nv = unsafe { (eng.pak_mesh_vert_count)(i as u32) }.max(0) as usize;
        let nt = unsafe { (eng.pak_mesh_tri_count)(i as u32) }.max(0) as usize;
        let vptr = unsafe { (eng.pak_mesh_verts)(i as u32) };
        let iptr = unsafe { (eng.pak_mesh_indices)(i as u32) };
        if vptr.is_null() || iptr.is_null() {
            return Err(format!("mesh {} views = NULL", i));
        }
        let rows = unsafe { std::slice::from_raw_parts(vptr, nv * 12) };
        let idx = unsafe { std::slice::from_raw_parts(iptr, nt * 3) };

        // THE DEQUANT RECIPE (host chair): pos = bb_min + q/32767 * extent.
        // f32 rows for the upload; f64 for the reference walk below.
        let mut gpu_rows = Vec::with_capacity(nv);
        let mut f64_verts = Vec::with_capacity(nv);
        let mut qzs = Vec::with_capacity(nv);
        for v in 0..nv {
            let r = &rows[v * 12..v * 12 + 12];
            let q = [
                i16::from_le_bytes([r[0], r[1]]),
                i16::from_le_bytes([r[2], r[3]]),
                i16::from_le_bytes([r[4], r[5]]),
            ];
            let mut p32 = [0f32; 3];
            let mut p64 = [0f64; 3];
            for a in 0..3 {
                p32[a] = bbox[i][a] + (q[a] as f32 / 32767.0) * bext[i][a];
                p64[a] = bbox[i][a] as f64 + (q[a] as f64 / 32767.0) * bext[i][a] as f64;
            }
            gpu_rows.push(PakVert { pos: p32, qz: q[2] as f32 });
            f64_verts.push(p64);
            qzs.push(q[2] as i32);
        }
        // the origin vert's q is EXACTLY zero on both meshes (the recipe
        // anchor: dequant(bb_min) is bb_min, bit-exact)
        if qzs.is_empty() || gpu_rows[0].pos != [bbox[i][0], bbox[i][1], bbox[i][2]] {
            fails.push(format!("mesh {} origin vert dequant != bb_min (the recipe anchor)", i));
        }

        // THE EXPLODED STREAM (the flat-trap route-around): each tri's 3
        // verts duplicated, ALL carrying the tri's LAST-INDEXED vertex's
        // qz — the provoking convention as HOST-side code. Interpolation
        // of three equal values is the constant; floor(+0.5) in fs_pak
        // snaps the ulps back.
        let mut exploded = Vec::with_capacity(nt * 3);
        for t in 0..nt {
            let provoking = qzs[idx[t * 3 + 2] as usize];
            for k in 0..3 {
                let v = idx[t * 3 + k] as usize;
                exploded.push(PakVert { pos: gpu_rows[v].pos, qz: provoking as f32 });
            }
        }

        let (s, tx, ty, _tz) = models[i];
        walks.push(WalkMesh { scale: s, tx, ty, verts: f64_verts, idx: idx.to_vec(), qz: qzs });

        // the model->clip matrix (column-major): clip.x = a*x + tx',
        // clip.y = -a*y + ty', clip.z = j*z + tz' — dyadic-exact f32
        let a = (s / 128.0) as f32;
        let j = (s / 512.0) as f32;
        let txc = (tx / 128.0 - 1.0) as f32;
        let tyc = (1.0 - ty / 128.0) as f32;
        let tzc = (_tz / 512.0) as f32;
        let tint = PAK_TINTS[i];
        let u = PakU {
            m: [
                a, 0.0, 0.0, 0.0,
                0.0, -a, 0.0, 0.0,
                0.0, 0.0, j, 0.0,
                txc, tyc, tzc, 1.0,
            ],
            tint: [
                tint[0] as f32 / 255.0,
                tint[1] as f32 / 255.0,
                tint[2] as f32 / 255.0,
                1.0,
            ],
        };
        let vbuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak-verts"),
            contents: bytemuck::cast_slice(&gpu_rows),
            usage: wgpu::BufferUsages::VERTEX,
        });
        let xbuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak-exploded"),
            contents: bytemuck::cast_slice(&exploded),
            usage: wgpu::BufferUsages::VERTEX,
        });
        // THE ZERO-COPY UPLOAD: the index stream slices the engine's
        // borrowed view directly — no host-side copy, no repack
        let ibuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak-idx"),
            contents: unsafe { std::slice::from_raw_parts(idx.as_ptr() as *const u8, idx.len() * 4) },
            usage: wgpu::BufferUsages::INDEX,
        });
        let ubuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak-u"),
            contents: bytemuck::bytes_of(&u),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        vbufs.push(vbuf);
        xbufs.push(xbuf);
        ibufs.push(ibuf);
        ubufs.push(ubuf);
        total_vert_rows += nv;
        total_exploded_rows += nt * 3;
        total_idx += nt * 3;
    }

    // ---- the pipelines (own module, own group) ----
    let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("pak"),
        source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Borrowed(WGSL_PAK)),
    });
    let bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("pak-bgl"),
        entries: &[wgpu::BindGroupLayoutEntry {
            binding: 0,
            visibility: wgpu::ShaderStages::VERTEX | wgpu::ShaderStages::FRAGMENT,
            ty: wgpu::BindingType::Buffer {
                ty: wgpu::BufferBindingType::Uniform,
                has_dynamic_offset: false,
                min_binding_size: wgpu::BufferSize::new(80),
            },
            count: None,
        }],
    });
    for i in 0..2usize {
        bgs.push(device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("pak-bg"),
            layout: &bgl,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: ubufs[i].as_entire_binding(),
            }],
        }));
    }
    let vb_full = wgpu::VertexBufferLayout {
        array_stride: 16,
        step_mode: wgpu::VertexStepMode::Vertex,
        attributes: &[
            wgpu::VertexAttribute {
                format: wgpu::VertexFormat::Float32x3,
                offset: 0,
                shader_location: 0,
            },
            wgpu::VertexAttribute {
                format: wgpu::VertexFormat::Float32,
                offset: 12,
                shader_location: 1,
            },
        ],
    };
    let vb_pos = wgpu::VertexBufferLayout {
        array_stride: 16,
        step_mode: wgpu::VertexStepMode::Vertex,
        attributes: &[wgpu::VertexAttribute {
            format: wgpu::VertexFormat::Float32x3,
            offset: 0,
            shader_location: 0,
        }],
    };
    let mk_pipe = |entry: &str,
                   fs_entry: &str,
                   vb: wgpu::VertexBufferLayout|
     -> wgpu::RenderPipeline {
        device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some(entry),
            layout: Some(&device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some("pak-pl"),
                bind_group_layouts: &[Some(&bgl)],
                immediate_size: 0,
            })),
            vertex: wgpu::VertexState {
                module: &module,
                entry_point: Some(entry),
                compilation_options: Default::default(),
                buffers: &[Some(vb)],
            },
            fragment: Some(wgpu::FragmentState {
                module: &module,
                entry_point: Some(fs_entry),
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState {
                    format: wgpu::TextureFormat::Rgba8Unorm,
                    blend: None, // opaque replace — the flat colors are exact
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            primitive: wgpu::PrimitiveState {
                cull_mode: None, // winding after vertex-cache reorder is unspecified
                ..Default::default()
            },
            depth_stencil: Some(wgpu::DepthStencilState {
                format: wgpu::TextureFormat::Depth24Plus,
                depth_write_enabled: Some(true),
                depth_compare: Some(wgpu::CompareFunction::Less),
                stencil: Default::default(),
                bias: Default::default(),
            }),
            multisample: Default::default(),
            multiview_mask: None,
            cache: None,
        })
    };
    let pipe = mk_pipe("vs_pak", "fs_pak", vb_full);
    let pipe_tint = mk_pipe("vs_pak_tint", "fs_pak_tint", vb_pos);

    // ---- the renders (beads FIRST — the depth proof needs the far
    // mesh drawn second so a broken depth test paints over the overlap).
    // mode=true: the INDEXED tinted render (the zero-copy index-upload
    // proof); mode=false: the EXPLODED ladder render (the height colors). ----
    let render = |fails: &mut Vec<String>, indexed: bool| -> Result<Vec<u8>, String> {
        let target = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("pak-target"),
            size: wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let depth = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("pak-depth"),
            size: wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Depth24Plus,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            view_formats: &[],
        });
        let row_bytes = (PAK_W as usize * 4 + 255) & !255; // 2048, already aligned
        let readback = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("pak-readback"),
            size: (row_bytes * PAK_H as usize) as u64,
            usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let tview = target.create_view(&wgpu::TextureViewDescriptor::default());
        let dview = depth.create_view(&wgpu::TextureViewDescriptor::default());
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("pak-enc") });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("pak-pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &tview,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color {
                            r: PAK_BG[0] as f64 / 255.0,
                            g: PAK_BG[1] as f64 / 255.0,
                            b: PAK_BG[2] as f64 / 255.0,
                            a: 1.0,
                        }),
                        store: wgpu::StoreOp::Store,
                    },
                    depth_slice: None,
                })],
                depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                    view: &dview,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(1.0),
                        store: wgpu::StoreOp::Discard,
                    }),
                    stencil_ops: None,
                }),
                timestamp_writes: None,
                occlusion_query_set: None,
                multiview_mask: None,
            });
            // draw order: beads (1, nearer) then lattice (0, farther)
            for i in [1usize, 0usize] {
                let nt = unsafe { (eng.pak_mesh_tri_count)(i as u32) }.max(0) as u32;
                if indexed {
                    pass.set_pipeline(&pipe_tint);
                    pass.set_bind_group(0, &bgs[i], &[]);
                    pass.set_vertex_buffer(0, vbufs[i].slice(..));
                    pass.set_index_buffer(ibufs[i].slice(..), wgpu::IndexFormat::Uint32);
                    pass.draw_indexed(0..nt * 3, 0, 0..1);
                } else {
                    pass.set_pipeline(&pipe);
                    pass.set_bind_group(0, &bgs[i], &[]);
                    pass.set_vertex_buffer(0, xbufs[i].slice(..));
                    pass.draw(0..nt * 3, 0..1);
                }
            }
            drop(pass);
        }
        encoder.copy_texture_to_buffer(
            target.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &readback,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(row_bytes as u32),
                    rows_per_image: Some(PAK_H),
                },
            },
            wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
        );
        queue.submit([encoder.finish()]);
        let slice = readback.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        device
            .poll(wgpu::PollType::Wait { submission_index: None, timeout: None })
            .map_err(|e| format!("device.poll: {:?}", e))?;
        let mapped = slice.get_mapped_range().map_err(|e| format!("get_mapped_range: {:?}", e))?;
        let mut pixels = vec![0u8; PAK_W as usize * PAK_H as usize * 4];
        for y in 0..PAK_H as usize {
            let src = &mapped[y * row_bytes..y * row_bytes + PAK_W as usize * 4];
            pixels[y * PAK_W as usize * 4..(y + 1) * PAK_W as usize * 4].copy_from_slice(src);
        }
        drop(mapped);
        readback.unmap();
        // the impossible-color tripwire: ANY magenta pixel means the flat
        // ladder leaked (a qz off the 7-value set reached the shader)
        let mut magenta = 0usize;
        for p in pixels.chunks(4) {
            if p[0] == 255 && p[1] == 0 && p[2] == 255 {
                magenta += 1;
            }
        }
        if magenta != 0 {
            fails.push(format!("{} magenta pixels (the flat ladder leaked — qz off the 7-value set)", magenta));
        }
        Ok(pixels)
    };

    let pixels_tint = render(&mut fails, true)?;
    let pixels = render(&mut fails, false)?;
    let hash1 = fnv1a64(&pixels);

    // ---- the indexed render's coverage/depth probes (the zero-copy
    // index-upload proof: the borrowed index stream + the dequantized
    // positions raster exactly the expected regions, depth included) ----
    let w = PAK_W as usize;
    for (name, px, py, want_col) in PAK_COVER {
        let got = expect_px(&pixels_tint, w, *px as usize, *py as usize);
        if [got[0], got[1], got[2]] != *want_col {
            fails.push(format!(
                "{}: GPU px ({},{}) = {:?} (want {:?})",
                name, px, py, [got[0], got[1], got[2]], want_col
            ));
        }
    }

    // ---- the exploded render's three-way probe pin ----
    for (name, mesh, px, py, want_tri, want_col) in PAK_PROBES {
        let walked = walks[*mesh as usize].flat_color(*px, *py);
        let (walk_tri, walk_col) = match walked {
            Some((c, t)) => (t as i32, Some(c)),
            None => (-1, None),
        };
        if walk_tri != *want_tri {
            fails.push(format!(
                "{}: engine-view walk found tri {} (want {} — the index stream drifted from the banked file walk)",
                name, walk_tri, want_tri
            ));
        }
        // background rows: the walk must find NO covering tri; color
        // rows: the walk's provoking-vertex color must be the banked one
        let col_ok = if *want_tri < 0 {
            walk_col.is_none()
        } else {
            walk_col == Some(*want_col)
        };
        if !col_ok {
            fails.push(format!(
                "{}: engine-view walk color {:?} (want {:?})",
                name, walk_col, if *want_tri < 0 { None } else { Some(*want_col) }
            ));
        }
        let got = expect_px(&pixels, w, *px as usize, *py as usize);
        if [got[0], got[1], got[2]] != *want_col {
            fails.push(format!(
                "{}: GPU px ({},{}) = {:?} (want {:?})",
                name, px, py, [got[0], got[1], got[2]], want_col
            ));
        }
    }
    if total_vert_rows != 353 + 88
        || total_exploded_rows != (512 + 128) * 3
        || total_idx != (512 + 128) * 3
    {
        fails.push(format!(
            "uploaded {} vert rows / {} exploded rows / {} indices (want 441 / 1920 / 1920)",
            total_vert_rows, total_exploded_rows, total_idx
        ));
    }

    // ---- the discipline red lines ----
    // (a) misaligned buffer: -27, BY NAME, nothing installed
    let rc27 = unsafe { (eng.pak_load)(pak.as_ptr().add(1), pak.len() - 1) };
    if rc27 != -27 {
        fails.push(format!("misaligned load = {} (want -27)", rc27));
    } else if !err_name(-27).contains("16-byte aligned") {
        fails.push(format!("-27 name = {:?} (want the 16-byte aligned text)", err_name(-27)));
    }
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("failed load left the plane installed (want NOTHING)".into());
    }

    // (b) tampered payload: -8, BY NAME, nothing installed (shallow tamper
    // here — the deep digest-resealed fires are v49_negtest's; this leg's
    // claim is the RENDERER never sees unverified bytes). The region 9
    // (beads MESH) offset comes straight from the file's own TOC row.
    let mut tampered = file.clone();
    let toff = u32::from_le_bytes([file[48 + 9 * 48 + 8], file[48 + 9 * 48 + 9], file[48 + 9 * 48 + 10], file[48 + 9 * 48 + 11]]) as usize;
    tampered[toff + 200] ^= 0xFF;
    {
        let tpak = AlignedPak::new(&tampered)?;
        let rc8 = unsafe { (eng.pak_load)(tpak.as_ptr(), tpak.len()) };
        if rc8 != -8 {
            fails.push(format!("tampered load = {} (want -8)", rc8));
        } else if !err_name(-8).contains("region digest mismatch") {
            fails.push(format!("-8 name = {:?} (want the region digest text)", err_name(-8)));
        }
    }
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("tampered load left the plane installed (want NOTHING)".into());
    }

    // (c) a cart load CLEARS the plane (the pairing rule); the reload
    // re-installs and re-renders the IDENTICAL hash
    unsafe { eng.init_cart(cart_bytes)? };
    if unsafe { (eng.pak_region_count)() } != -1 || unsafe { (eng.pak_mesh_count)() } != -1 {
        fails.push("cart re-init left the pak plane installed (the pairing rule)".into());
    }
    let rc2 = unsafe { (eng.pak_load)(pak.as_ptr(), pak.len()) };
    if rc2 != 10 {
        fails.push(format!("reload = {} (want 10)", rc2));
    }
    let pixels_tint2 = render(&mut fails, true)?;
    let pixels2 = render(&mut fails, false)?;
    let hash2 = fnv1a64(&pixels2);
    if hash1 != hash2 || fnv1a64(&pixels_tint2) != fnv1a64(&pixels_tint) {
        fails.push(format!(
            "re-render hashes ({:016x}, {:016x}) != ({:016x}, {:016x}) — the reload must render identically",
            hash2, fnv1a64(&pixels_tint2), hash1, fnv1a64(&pixels_tint)
        ));
    }

    // (d) the explicit clear drops the plane
    unsafe { (eng.pak_clear)() };
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("lila_pak_clear left the plane installed".into());
    }

    if fails.is_empty() {
        println!(
            "[probe-pak] PASS — 2 meshes (353+88 verts, 512+128 tris) dequantized; the INDEXED render (zero-copy index upload) + the EXPLODED ladder render (the flat-trap route-around), both depth-tested; \
             26 probes (9 indexed coverage/depth + 17 ladder color/walk), 0 fails; \
             refusals: -27 misaligned, -8 tampered, cart-load clears, reload re-renders bit-identical"
        );
        println!("[probe-pak] frame hash {:016x}", hash1);
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe-pak] FAIL {}", m);
        }
        Err(format!("pak probe gate: {} failures", fails.len()))
    }
}

// ---------------------------------------------------------------------------
// v51: the pak's texture + LOD consumer legs (--probe-pak2, demo/forge_quilt)
//
// THE NAMED PAK FOLLOW-UPS since v50's close: "textured pak rendering and
// LOD-selection draws." Until v51 the ATLS/ATL1 regions were verified bytes
// NO renderer sampled, and the LOD ladder was validated + counted but never
// SELECTED between. This leg is both consumers, through the SAME ABI (zero
// engine bytes this rung):
//
// THE TEXTURED RENDER: the manifest's mesh render block carries the v51
// `tex` binding (the forge mapping `mesh Quilt = quilt.obj tex #tex0` ->
// the ATLS row's rect); the host reads the binding, the ATLS row, and the
// ATL1 texels THROUGH THE ENGINE'S REGION VIEWS (never the file), uploads
// the page straight off the borrowed view (queue.write_texture, the 8B
// w/h header as the layout offset; bytes_per_row 4096 is 256-aligned by
// the page's own width — the alignment law is what makes the borrow
// sound), and draws the quilt's dequantized verts + u16 UVs
// NEAREST-SAMPLED through the rect transform. The quilt's UVs put every
// cell center EXACTLY on a texel center (uv=(i/16,j/16) -> texel
// (i//2,j//2), quarter-texel margins), so the probes are TEXEL-EXACT —
// the quadrant-boundary cells are the off-by-one pins (a rect lie of one
// texel flips them to the neighbor's solid color).
//
// THE LOD-SELECTION DRAWS: the ladder is a merge LOG (each level = the
// cluster one merge created; its ids are THE MESHLETS TO DRAW — the
// lila.h contract, "0 levels = full detail ('draw all meshlets')"). The
// per-level pass draws EVERY level's constituent meshlet ranges and pins
// the coverage cell by cell (a cell is SOLID iff both its tris ride the
// level's ranges, EMPTY iff neither — half cells are excluded, the cell
// center sits on the split diagonal). The selection pass then exercises
// the documented host policy: at camera scale S, err_px(level) =
// max_error * 2*S; draw the FIRST level that fits the card's 4px budget
// (lod_max_err_px — the same number the forge gated the ladder with),
// else the full mesh. Three cameras: S=128 picks LOD0 (93 of 256 cells —
// real holes), S=260 picks LOD4 (the terminal cluster, all meshlets),
// S=384 fits nothing (the fallback). The merge log's per-level errors
// are NOT monotone (each is its own merge's bound growth), so mid levels
// are unreachable by any budget walk on this fixture — the per-level
// pass draws them explicitly; the docs own this honestly.
//
// THE THREE-WAY PIN: scripts/probe_pak2_calc.py (an independent
// pure-Python walk of the committed file) derives the banked tables; the
// leg re-derives them LIVE from the engine's views in f64 (the cells'
// coverage from the meshlet ranges + the index stream, the colors from
// the u16 UV rule + the ATL1 region view's own bytes); the GPU pixels
// must match both. The ladder's ids + max_error BITS are banked too.
//
// THE DISCIPLINE RED LINES, through the textured chair: a misaligned
// buffer fires -27 BY NAME; a tampered ATL1 payload fires -8 BY NAME; a
// failed load installs NOTHING; a cart re-init CLEARS the plane; a
// reload re-renders every pass bit-identically; lila_pak_clear drops it.
// ---------------------------------------------------------------------------

/// The textured probe table: (name, cell i, cell j, px, py, want rgb).
/// Cell centers at the S=4096 camera are (32i+16, 32j+16); the colors
/// are the ATL1 page's own bytes (the forge decode's standing quadrant
/// layout — byte-identical to the v49 fixture's atlas family).
const PAK2_TEX_PROBES: &[(&str, u32, u32, u32, u32, [u32; 3])] = &[
    ("T1 TL corner cell", 0, 0, 16, 16, [255, 0, 0]),
    ("T2 TL interior cell", 1, 1, 48, 48, [255, 0, 0]),
    ("T3 BL-quad top cell", 0, 8, 16, 272, [0, 0, 255]),
    ("T4 BL-quad interior cell", 1, 9, 48, 304, [0, 0, 255]),
    ("T5 TL quadrant (red)", 2, 2, 80, 80, [255, 0, 0]),
    ("T6 TR quadrant (green)", 12, 2, 400, 80, [0, 255, 0]),
    ("T7 BL quadrant (blue)", 2, 12, 80, 400, [0, 0, 255]),
    ("T8 BR quadrant (white)", 12, 12, 400, 400, [255, 255, 255]),
    ("T9 x-boundary last-L", 7, 8, 240, 272, [0, 0, 255]),
    ("T10 x-boundary first-R", 8, 7, 272, 240, [0, 255, 0]),
    ("T11 y-boundary cell", 8, 8, 272, 272, [255, 255, 255]),
    ("T12 far corner", 15, 15, 496, 496, [255, 255, 255]),
    ("T13 left edge mid", 0, 5, 16, 176, [255, 0, 0]),
    ("T14 bottom edge mid", 5, 0, 176, 16, [255, 0, 0]),
    ("T15 center", 8, 8, 272, 272, [255, 255, 255]),
];

/// The per-level LOD probe table: (level, name, cell i, cell j, px, py,
/// want) — want None = background (the cell's meshlets were dropped).
/// Derived by scripts/probe_pak2_calc.py from the committed file;
/// re-derived live from the engine's views.
const PAK2_LOD_PROBES: &[(u32, &str, u32, u32, u32, u32, Option<[u32; 3]>)] = &[
    (0, "L0 SOLID (4,6)", 4, 6, 144, 208, Some([255, 0, 0])),
    (0, "L0 SOLID (11,3)", 11, 3, 368, 112, Some([0, 255, 0])),
    (0, "L0 SOLID (15,9)", 15, 9, 496, 304, Some([255, 255, 255])),
    (0, "L0 EMPTY (0,0)", 0, 0, 16, 16, None),
    (0, "L0 EMPTY (15,15)", 15, 15, 496, 496, None),
    (1, "L1 SOLID (3,15)", 3, 15, 112, 496, Some([0, 0, 255])),
    (1, "L1 SOLID (11,10)", 11, 10, 368, 336, Some([255, 255, 255])),
    (1, "L1 SOLID (15,15)", 15, 15, 496, 496, Some([255, 255, 255])),
    (1, "L1 EMPTY (0,0)", 0, 0, 16, 16, None),
    (1, "L1 EMPTY (15,9)", 15, 9, 496, 304, None),
    (2, "L2 SOLID (0,0)", 0, 0, 16, 16, Some([255, 0, 0])),
    (2, "L2 SOLID (2,14)", 2, 14, 80, 464, Some([0, 0, 255])),
    (2, "L2 SOLID (8,0)", 8, 0, 272, 16, Some([0, 255, 0])),
    (2, "L2 EMPTY (3,15)", 3, 15, 112, 496, None),
    (2, "L2 EMPTY (15,15)", 15, 15, 496, 496, None),
    (3, "L3 SOLID (0,0)", 0, 0, 16, 16, Some([255, 0, 0])),
    (3, "L3 SOLID (6,7)", 6, 7, 208, 240, Some([255, 0, 0])),
    (3, "L3 SOLID (15,9)", 15, 9, 496, 304, Some([255, 255, 255])),
    (3, "L3 EMPTY (3,15)", 3, 15, 112, 496, None),
    (3, "L3 EMPTY (15,15)", 15, 15, 496, 496, None),
    (4, "L4 SOLID (0,0)", 0, 0, 16, 16, Some([255, 0, 0])),
    (4, "L4 SOLID (8,0)", 8, 0, 272, 16, Some([0, 255, 0])),
    (4, "L4 SOLID (15,15)", 15, 15, 496, 496, Some([255, 255, 255])),
];

/// The selection probe table: (camera S, name, cell i, cell j, px, py,
/// want). Cells with i == u32::MAX are raw background pixels outside the
/// model block. The probe pixels were derived with >= 0.25px interior
/// margins (probe_pak2_calc.py asserts them).
const PAK2_SEL_PROBES: &[(f64, &str, u32, u32, u32, u32, Option<[u32; 3]>)] = &[
    (128.0, "near SOLID (4,6) LOD0", 4, 6, 4, 6, Some([255, 0, 0])),
    (128.0, "near SOLID (11,3) LOD0", 11, 3, 11, 3, Some([0, 255, 0])),
    (128.0, "near SOLID (15,9) LOD0", 15, 9, 15, 9, Some([255, 255, 255])),
    (128.0, "near EMPTY (0,0) hole", 0, 0, 0, 0, None),
    (128.0, "near EMPTY (15,15) hole", 15, 15, 15, 15, None),
    (128.0, "near EMPTY (8,12) hole", 8, 12, 8, 12, None),
    (260.0, "mid SOLID (8,8) LOD4", 8, 8, 17, 17, Some([255, 255, 255])),
    (260.0, "mid SOLID (2,14) LOD4", 2, 14, 5, 29, Some([0, 0, 255])),
    (260.0, "mid OUTSIDE block", u32::MAX, 0, 40, 40, None),
    (384.0, "far SOLID (8,8) FULL", 8, 8, 25, 25, Some([255, 255, 255])),
    (384.0, "far SOLID (0,15) FULL", 0, 15, 1, 46, Some([0, 0, 255])),
    (384.0, "far OUTSIDE block", u32::MAX, 0, 60, 60, None),
];

/// The banked ladder (scripts/probe_pak2_calc.py over the committed
/// file): per level (ids, max_error BITS, drawn tri count). The bits are
/// the pin — the engine's LodView rows are the file's own f32s, and any
/// repack drift fails the comparison.
const PAK2_LADDER: &[(&[u32], u32, u32)] = &[
    (&[1, 2], 0x3c08f630, 192),
    (&[4, 5], 0x3c14d268, 124),
    (&[0, 3], 0x3c7e3a0c, 196),
    (&[1, 2, 0, 3], 0x3c0645f0, 388),
    (&[4, 5, 1, 2, 0, 3], 0x3bd4eb90, 512),
];

/// The full-image scan's allowed colors: the clear color + the ATL1
/// rect's own four. Anything else in ANY pass = FAIL (a bilinear bleed,
/// a rect lie, a corrupted uv path — all render impossible colors).
fn pak2_allowed(c: [u32; 3]) -> bool {
    matches!(
        c,
        [8, 12, 20]
            | [255, 0, 0]
            | [0, 255, 0]
            | [0, 0, 255]
            | [255, 255, 255]
    )
}

/// repr(C) mirror of the WGSL Pak2U (80B: column-major model->clip + the
/// uv rect transform: xy = scale (rect.wh / page), zw = offset
/// (rect.xy / page)).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct Pak2U {
    m: [f32; 16],
    uv_xform: [f32; 4],
}

/// One GPU vertex row: the dequantized position + the u16 uv pair
/// (u = raw / 65535).
#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct Pak2Vert {
    pos: [f32; 3],
    uv: [f32; 2],
}

const WGSL_PAK2: &str = r###"
struct Pak2U { m: mat4x4<f32>, uv_xform: vec4f };
@group(0) @binding(0) var<uniform> pak2_m: Pak2U;
@group(0) @binding(1) var pak2_tex: texture_2d<f32>;
@group(0) @binding(2) var pak2_samp: sampler;

struct TexOut {
    @builtin(position) pos: vec4f,
    @location(0) uv: vec2f,
};

@vertex
fn vs_pak2(@location(0) p: vec3f, @location(1) uv: vec2f) -> TexOut {
    var out: TexOut;
    out.pos = pak2_m.m * vec4f(p, 1.0);
    out.uv = uv;
    return out;
}

@fragment
fn fs_pak2(in: TexOut) -> @location(0) vec4f {
    // NEAREST sampling through the atlas rect transform (the uniform's
    // xy scale + zw offset). The quilt's cell centers sit a quarter
    // texel from every texel boundary, so the f32 path is exact by
    // construction — the leg's probe table derives it.
    let auv = in.uv * pak2_m.uv_xform.xy + pak2_m.uv_xform.zw;
    return textureSample(pak2_tex, pak2_samp, auv);
}
"###;

fn run_probe_pak2(
    gpu: &Gpu,
    eng: &Engine,
    pak_path: &std::path::Path,
    cart_bytes: &[u8],
) -> Result<(), String> {
    let mut fails: Vec<String> = Vec::new();
    let device = &gpu.device;
    let queue = &gpu.queue;
    let w = PAK_W as usize;

    // ---- the load (aligned borrow, the pointer contract) ----
    let file = fs::read(pak_path).map_err(|e| format!("read {}: {}", pak_path.display(), e))?;
    let pak = AlignedPak::new(&file)?;
    let err_name = |code: i32| -> String {
        let mut buf = [0u8; 128];
        let n = unsafe { (eng.pak_error_name)(code, buf.as_mut_ptr(), buf.len() as u32) };
        if n < 0 {
            return format!("<unknown {}>", code);
        }
        let end = (n as usize).min(buf.len() - 1);
        String::from_utf8_lossy(&buf[..end]).into_owned()
    };
    let rc = unsafe { (eng.pak_load)(pak.as_ptr(), pak.len()) };
    if rc != 9 {
        return Err(format!(
            "lila_pak_load = {} ({}) — want 9 regions",
            rc,
            err_name(rc)
        ));
    }

    // ---- the feed shape (NON-VACUITY first, the standing lesson) ----
    let nreg = unsafe { (eng.pak_region_count)() };
    if nreg != 9 {
        fails.push(format!("region_count = {} (want 9)", nreg));
    }
    // the region walk THROUGH THE ENGINE: find ATL1/ATLS/MESH by tag
    let mut tag = [0u8; 4];
    let mut ridx = 0u32;
    let mut rlen = 0u32;
    let mut atl1_i = usize::MAX;
    let mut atls_i = usize::MAX;
    let mut mesh_i = usize::MAX;
    let mut lman_len = 0u32;
    for i in 0..nreg.max(0) as u32 {
        let r = unsafe { (eng.pak_region)(i, tag.as_mut_ptr(), &mut ridx, &mut rlen) };
        if r != 0 {
            fails.push(format!("region({}) rc = {}", i, r));
            continue;
        }
        match &tag {
            b"LMAN" => lman_len = rlen,
            b"ATL1" => atl1_i = i as usize,
            b"ATLS" => atls_i = i as usize,
            b"MESH" => mesh_i = i as usize,
            _ => {}
        }
    }
    if atl1_i == usize::MAX || atls_i == usize::MAX || mesh_i == usize::MAX {
        return Err("the region walk found no ATL1/ATLS/MESH (feed shape broken)".into());
    }
    // the manifest bytes: the entity binding + the v51 tex binding + the
    // cart pairing pin
    let lman_ptr = unsafe { (eng.pak_region_ptr)(0) };
    if lman_ptr.is_null() {
        fails.push("region_ptr(0) = NULL".into());
    } else {
        let lman = unsafe { std::slice::from_raw_parts(lman_ptr, lman_len as usize) };
        let s = String::from_utf8_lossy(lman);
        for needle in [
            "Quilt",
            "daf45ea26cb5379de3e0a7b3806c374fba6cc913a028378624e2a769b09082a8",
            "\"render\": {\"kind\":\"mesh\",\"tex\":0}",
        ] {
            if !s.contains(needle) {
                fails.push(format!("LMAN manifest missing {:?}", needle));
            }
        }
    }
    // the mesh's own feed shape (region ordinal, counts, bbox BITS — the
    // dequant box is dyadic: exact in f32)
    let nmesh = unsafe { (eng.pak_mesh_count)() };
    if nmesh != 1 {
        fails.push(format!("mesh_count = {} (want 1 — NON-VACUOUS)", nmesh));
    }
    let nv = unsafe { (eng.pak_mesh_vert_count)(0) }.max(0) as usize;
    let nt = unsafe { (eng.pak_mesh_tri_count)(0) }.max(0) as usize;
    let nml = unsafe { (eng.pak_mesh_meshlet_count)(0) }.max(0) as usize;
    let nlod = unsafe { (eng.pak_mesh_lod_count)(0) }.max(0) as usize;
    let mut bbmin = [0f32; 3];
    let mut bbext = [0f32; 3];
    let bbrc = unsafe { (eng.pak_mesh_bbox)(0, bbmin.as_mut_ptr(), bbext.as_mut_ptr()) };
    let reg = unsafe { (eng.pak_mesh_region)(0) };
    if (reg, nv, nt, nml, nlod, bbrc) != (mesh_i as i32, 343, 512, 6, 5, 0) {
        fails.push(format!(
            "mesh = (region {}, nv {}, nt {}, nml {}, nlod {}, bbox rc {}) — want ({}, 343, 512, 6, 5, 0)",
            reg, nv, nt, nml, nlod, bbrc, mesh_i
        ));
    }
    let ext_bits = [bbext[0].to_bits(), bbext[1].to_bits(), bbext[2].to_bits()];
    if ext_bits != [0x3d800000, 0x3d800000, 0x3cc00000] {
        fails.push(format!(
            "bbox extent bits {:08x?} (want [3d800000, 3d800000, 3cc00000] — the dequant box drifted)",
            ext_bits
        ));
    }
    if bbmin != [0.0, 0.0, 0.0] {
        fails.push(format!("bbox min {:?} (want the origin)", bbmin));
    }

    // ---- the ladder: the engine's views vs the banked file walk ----
    let ml_ptr = unsafe { (eng.pak_mesh_meshlets)(0) };
    let lod_ptr = unsafe { (eng.pak_mesh_lods)(0) };
    let lod_ids_ptr = unsafe { (eng.pak_mesh_lod_ids)(0) };
    if ml_ptr.is_null() || lod_ptr.is_null() || lod_ids_ptr.is_null() {
        return Err("the meshlet/LOD views = NULL".into());
    }
    let mls = unsafe { std::slice::from_raw_parts(ml_ptr, nml) };
    {
        // meshlet tiling: tri ranges tile [0,nt), vert ranges [0,nv)
        let tri_sum: u32 = mls.iter().map(|m| m.tri_count).sum();
        let vert_sum: u32 = mls.iter().map(|m| m.vert_count).sum();
        if tri_sum != nt as u32 || vert_sum != nv as u32 {
            fails.push(format!(
                "meshlet tiling ({}, {}) — want ({}, {})",
                tri_sum, vert_sum, nt, nv
            ));
        }
    }
    let lods = unsafe { std::slice::from_raw_parts(lod_ptr, nlod) };
    let mut level_ids: Vec<Vec<u32>> = Vec::with_capacity(nlod);
    for (k, want) in lods.iter().zip(PAK2_LADDER.iter()).enumerate() {
        let (lv, (w_ids, w_err_bits, w_tris)) = want;
        let ids: Vec<u32> = unsafe {
            std::slice::from_raw_parts(lod_ids_ptr.add(lv.first_id as usize), lv.n_ids as usize)
                .to_vec()
        };
        if ids.as_slice() != *w_ids {
            fails.push(format!(
                "LOD{} ids {:?} (want {:?} — the id arena drifted)",
                k, ids, w_ids
            ));
        }
        if ids.iter().any(|&id| id >= nml as u32) {
            fails.push(format!("LOD{} ids {:?} out of meshlet range", k, ids));
        }
        if lv.max_error.to_bits() != *w_err_bits {
            fails.push(format!(
                "LOD{} max_error bits {:08x} (want {:08x} — the selection's input drifted)",
                k,
                lv.max_error.to_bits(),
                w_err_bits
            ));
        }
        let tris: u32 = ids.iter().map(|&id| mls[id as usize].tri_count).sum();
        if tris != *w_tris {
            fails.push(format!(
                "LOD{} drawn tris {} (want {} — the constituent ranges drifted)",
                k, tris, w_tris
            ));
        }
        if !lv.center.iter().all(|c| c.is_finite()) || !lv.radius.is_finite() {
            fails.push(format!("LOD{} bounds not finite (tamper class)", k));
        }
        level_ids.push(ids);
    }
    // the terminal cluster covers EVERY meshlet (the last merge)
    if nlod > 0 && level_ids[nlod - 1].len() != nml {
        fails.push(format!(
            "the terminal level lists {} ids (want all {} meshlets)",
            level_ids[nlod - 1].len(),
            nml
        ));
    }

    // ---- the atlas family THROUGH THE ENGINE'S REGION VIEWS ----
    // ATLS: u16 count + rows {sprite u16, tex u16, x,y,w,h u16}
    let atls_ptr = unsafe { (eng.pak_region_ptr)(atls_i as u32) };
    let atl1_ptr = unsafe { (eng.pak_region_ptr)(atl1_i as u32) };
    if atls_ptr.is_null() || atl1_ptr.is_null() {
        return Err("the ATLS/ATL1 region views = NULL".into());
    }
    let (rect, page) = {
        let atls = unsafe { std::slice::from_raw_parts(atls_ptr, 14) };
        let cnt = u16::from_le_bytes([atls[0], atls[1]]) as usize;
        if cnt != 1 {
            fails.push(format!("ATLS rows = {} (want 1)", cnt));
        }
        let tex = u16::from_le_bytes([atls[4], atls[5]]);
        let x = u16::from_le_bytes([atls[6], atls[7]]);
        let y = u16::from_le_bytes([atls[8], atls[9]]);
        let rw = u16::from_le_bytes([atls[10], atls[11]]);
        let rh = u16::from_le_bytes([atls[12], atls[13]]);
        if (tex, x, y, rw, rh) != (0, 1, 1, 8, 8) {
            fails.push(format!(
                "ATLS row = (tex {}, rect {},{} {}x{}) — want (0, 1,1 8x8)",
                tex, x, y, rw, rh
            ));
        }
        // ATL1: u32 w, u32 h, then RGBA rows
        let atl1 = unsafe { std::slice::from_raw_parts(atl1_ptr, 40968) };
        let aw = u32::from_le_bytes([atl1[0], atl1[1], atl1[2], atl1[3]]);
        let ah = u32::from_le_bytes([atl1[4], atl1[5], atl1[6], atl1[7]]);
        if (aw, ah) != (1024, 10) {
            fails.push(format!("ATL1 page = {}x{} (want 1024x10)", aw, ah));
        }
        ((x, y, rw, rh), (aw, ah))
    };
    let (rx, ry, rw, rh) = (rect.0 as u32, rect.1 as u32, rect.2 as u32, rect.3 as u32);

    // ---- the LIVE reference walk (f64, the engine's own views) ----
    // verts: dequantized pos + uv; tris: their cells; levels: their tri
    // sets; the cell colors from the ATL1 view's own bytes.
    let vptr = unsafe { (eng.pak_mesh_verts)(0) };
    let iptr = unsafe { (eng.pak_mesh_indices)(0) };
    if vptr.is_null() || iptr.is_null() {
        return Err("the mesh vert/index views = NULL".into());
    }
    let rows = unsafe { std::slice::from_raw_parts(vptr, nv * 12) };
    let idx = unsafe { std::slice::from_raw_parts(iptr, nt * 3) };
    let mut gpu_rows = Vec::with_capacity(nv);
    let mut f64v: Vec<([f64; 3], [f64; 2])> = Vec::with_capacity(nv);
    for v in 0..nv {
        let r = &rows[v * 12..v * 12 + 12];
        let q = [
            i16::from_le_bytes([r[0], r[1]]),
            i16::from_le_bytes([r[2], r[3]]),
            i16::from_le_bytes([r[4], r[5]]),
        ];
        let uv = [
            u16::from_le_bytes([r[8], r[9]]),
            u16::from_le_bytes([r[10], r[11]]),
        ];
        let mut p32 = [0f32; 3];
        let mut p64 = [0f64; 3];
        for a in 0..3 {
            p32[a] = bbmin[a] + (q[a] as f32 / 32767.0) * bbext[a];
            p64[a] = bbmin[a] as f64 + (q[a] as f64 / 32767.0) * bbext[a] as f64;
        }
        gpu_rows.push(Pak2Vert {
            pos: p32,
            uv: [uv[0] as f32 / 65535.0, uv[1] as f32 / 65535.0],
        });
        f64v.push((p64, [uv[0] as f64 / 65535.0, uv[1] as f64 / 65535.0]));
    }
    // the origin vert: q == 0, uv == (0,0) — the recipe anchor
    if gpu_rows[0].pos != [0.0, 0.0, 0.0] || gpu_rows[0].uv != [0.0, 0.0] {
        fails.push("the origin vert dequant/uv != (bb_min, (0,0)) — the recipe anchor".into());
    }
    // per-tri cell (the 3 corners are 3 of the cell's 4 corners)
    let mut tri_cell: Vec<(u32, u32)> = Vec::with_capacity(nt);
    for t in 0..nt {
        let mut ii = [0u32; 3];
        let mut jj = [0u32; 3];
        for k in 0..3 {
            let (p, _uv) = &f64v[idx[t * 3 + k] as usize];
            ii[k] = ((p[0] * 256.0).round() as i32).max(0) as u32;
            jj[k] = ((p[1] * 256.0).round() as i32).max(0) as u32;
        }
        tri_cell.push((*ii.iter().min().unwrap(), *jj.iter().min().unwrap()));
    }
    // per level: the tri set -> the solid/empty cell grids
    let mut level_solid: Vec<Vec<bool>> = Vec::with_capacity(nlod);
    let mut level_empty: Vec<Vec<bool>> = Vec::with_capacity(nlod);
    for ids in &level_ids {
        let mut in_level = vec![false; nt];
        for &m in ids {
            for t in mls[m as usize].tri_first..mls[m as usize].tri_first + mls[m as usize].tri_count {
                in_level[t as usize] = true;
            }
        }
        let mut solid = vec![false; 256];
        let mut empty = vec![false; 256];
        let mut counts = vec![(0u8, 0u8); 256]; // (tris in level, tris total)
        for (t, &(ci, cj)) in tri_cell.iter().enumerate() {
            let c = &mut counts[(cj * 16 + ci) as usize];
            c.1 += 1;
            if in_level[t] {
                c.0 += 1;
            }
        }
        for (c, s) in counts.iter().zip(solid.iter_mut()) {
            *s = c.0 == c.1 && c.1 == 2; // both tris ride the level
        }
        for (c, e) in counts.iter().zip(empty.iter_mut()) {
            *e = c.0 == 0 && c.1 == 2; // neither tri rides the level
        }
        level_solid.push(solid);
        level_empty.push(empty);
    }
    // the cell color: uv (i/16, j/16) -> texel (i/2, j/2) -> the ATL1
    // view's own bytes (the engine-served ground truth)
    let atl1 = unsafe { std::slice::from_raw_parts(atl1_ptr, 40968) };
    let cell_color = |i: u32, j: u32| -> [u32; 3] {
        let (tx, ty) = (i / 2, j / 2);
        let o = 8 + (((ry + ty) * page.0 + rx + tx) * 4) as usize;
        [atl1[o] as u32, atl1[o + 1] as u32, atl1[o + 2] as u32]
    };
    // the LIVE selection rule (the documented host policy): the FIRST
    // level whose err_px fits the 4px budget at the camera, else full
    let pick_level = |s: f64| -> Option<usize> {
        let ppx = 2.0 * s;
        for (k, lv) in lods.iter().enumerate() {
            if (lv.max_error as f64) * ppx <= 4.0 {
                return Some(k);
            }
        }
        None
    };

    // ---- the GPU upload ----
    // the atlas page: straight off the engine's borrowed ATL1 view (the
    // 8B w/h header rides the layout offset; bytes_per_row = 4096 is
    // 256-aligned by the page's own width — the zero-copy borrow)
    let atlas = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("pak2-atlas"),
        size: wgpu::Extent3d { width: page.0, height: page.1, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    queue.write_texture(
        atlas.as_image_copy(),
        atl1,
        wgpu::TexelCopyBufferLayout {
            offset: 8,
            bytes_per_row: Some(page.0 * 4),
            rows_per_image: Some(page.1),
        },
        wgpu::Extent3d { width: page.0, height: page.1, depth_or_array_layers: 1 },
    );
    let atlas_view = atlas.create_view(&wgpu::TextureViewDescriptor::default());
    let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
        label: Some("pak2-samp"),
        address_mode_u: wgpu::AddressMode::ClampToEdge,
        address_mode_v: wgpu::AddressMode::ClampToEdge,
        address_mode_w: wgpu::AddressMode::ClampToEdge,
        mag_filter: wgpu::FilterMode::Nearest,
        min_filter: wgpu::FilterMode::Nearest,
        mipmap_filter: wgpu::MipmapFilterMode::Nearest,
        ..Default::default()
    });
    // the vertex rows + the ZERO-COPY index stream (the engine's borrowed
    // view sliced directly — the v50 doctrine)
    let vbuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("pak2-verts"),
        contents: bytemuck::cast_slice(&gpu_rows),
        usage: wgpu::BufferUsages::VERTEX,
    });
    let ibuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("pak2-idx"),
        contents: unsafe { std::slice::from_raw_parts(idx.as_ptr() as *const u8, idx.len() * 4) },
        usage: wgpu::BufferUsages::INDEX,
    });
    // four cameras: 4096 (the full-target pass) + the selection trio
    let cameras: [f64; 4] = [4096.0, 128.0, 260.0, 384.0];
    let mut bgs: Vec<wgpu::BindGroup> = Vec::with_capacity(4);
    let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("pak2"),
        source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Borrowed(WGSL_PAK2)),
    });
    let bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("pak2-bgl"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::VERTEX | wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: wgpu::BufferSize::new(80),
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Float { filterable: true },
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 2,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                count: None,
            },
        ],
    });
    for &s in &cameras {
        let a = (s / 128.0) as f32;
        let j = (s / 512.0) as f32;
        let u = Pak2U {
            // column-major: clip.x = a*x - 1, clip.y = -a*y + 1 (T=0)
            m: [
                a, 0.0, 0.0, 0.0, 0.0, -a, 0.0, 0.0, 0.0, 0.0, j, 0.0, -1.0, 1.0, 0.0, 1.0,
            ],
            // the atlas rect transform: uv -> (rect.xy + uv*rect.wh)/page
            uv_xform: [
                rw as f32 / page.0 as f32,
                rh as f32 / page.1 as f32,
                rx as f32 / page.0 as f32,
                ry as f32 / page.1 as f32,
            ],
        };
        let ubuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak2-u"),
            contents: bytemuck::bytes_of(&u),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        bgs.push(device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("pak2-bg"),
            layout: &bgl,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: ubuf.as_entire_binding(),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::TextureView(&atlas_view),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: wgpu::BindingResource::Sampler(&sampler),
                },
            ],
        }));
    }
    let pipe = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("pak2-pipe"),
        layout: Some(&device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("pak2-pl"),
            bind_group_layouts: &[Some(&bgl)],
            immediate_size: 0,
        })),
        vertex: wgpu::VertexState {
            module: &module,
            entry_point: Some("vs_pak2"),
            compilation_options: Default::default(),
            buffers: &[Some(wgpu::VertexBufferLayout {
                array_stride: 20,
                step_mode: wgpu::VertexStepMode::Vertex,
                attributes: &[
                    wgpu::VertexAttribute {
                        format: wgpu::VertexFormat::Float32x3,
                        offset: 0,
                        shader_location: 0,
                    },
                    wgpu::VertexAttribute {
                        format: wgpu::VertexFormat::Float32x2,
                        offset: 12,
                        shader_location: 1,
                    },
                ],
            })],
        },
        fragment: Some(wgpu::FragmentState {
            module: &module,
            entry_point: Some("fs_pak2"),
            compilation_options: Default::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: wgpu::TextureFormat::Rgba8Unorm,
                blend: None, // opaque replace — the sampled colors are exact
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        primitive: wgpu::PrimitiveState {
            cull_mode: None, // winding after the meshlet reorder is unspecified
            ..Default::default()
        },
        depth_stencil: Some(wgpu::DepthStencilState {
            format: wgpu::TextureFormat::Depth24Plus,
            depth_write_enabled: Some(true),
            depth_compare: Some(wgpu::CompareFunction::Less),
            stencil: Default::default(),
            bias: Default::default(),
        }),
        multisample: Default::default(),
        multiview_mask: None,
        cache: None,
    });

    // ---- the render closure (one pass = one camera + a tri-range set) ----
    let render = |cam: usize, ranges: &[(u32, u32)]| -> Result<Vec<u8>, String> {
        let target = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("pak2-target"),
            size: wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let depth = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("pak2-depth"),
            size: wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Depth24Plus,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            view_formats: &[],
        });
        let row_bytes = (PAK_W as usize * 4 + 255) & !255; // 2048
        let readback = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("pak2-readback"),
            size: (row_bytes * PAK_H as usize) as u64,
            usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let tview = target.create_view(&wgpu::TextureViewDescriptor::default());
        let dview = depth.create_view(&wgpu::TextureViewDescriptor::default());
        let mut encoder =
            device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("pak2-enc") });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("pak2-pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &tview,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color {
                            r: PAK_BG[0] as f64 / 255.0,
                            g: PAK_BG[1] as f64 / 255.0,
                            b: PAK_BG[2] as f64 / 255.0,
                            a: 1.0,
                        }),
                        store: wgpu::StoreOp::Store,
                    },
                    depth_slice: None,
                })],
                depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                    view: &dview,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(1.0),
                        store: wgpu::StoreOp::Discard,
                    }),
                    stencil_ops: None,
                }),
                timestamp_writes: None,
                occlusion_query_set: None,
                multiview_mask: None,
            });
            pass.set_pipeline(&pipe);
            pass.set_bind_group(0, &bgs[cam], &[]);
            pass.set_vertex_buffer(0, vbuf.slice(..));
            pass.set_index_buffer(ibuf.slice(..), wgpu::IndexFormat::Uint32);
            for &(tf, tc) in ranges {
                pass.draw_indexed(3 * tf..3 * (tf + tc), 0, 0..1);
            }
        }
        encoder.copy_texture_to_buffer(
            target.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &readback,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(row_bytes as u32),
                    rows_per_image: Some(PAK_H),
                },
            },
            wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
        );
        queue.submit([encoder.finish()]);
        let slice = readback.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        device
            .poll(wgpu::PollType::Wait { submission_index: None, timeout: None })
            .map_err(|e| format!("device.poll: {:?}", e))?;
        let mapped = slice.get_mapped_range().map_err(|e| format!("get_mapped_range: {:?}", e))?;
        let mut pixels = vec![0u8; PAK_W as usize * PAK_H as usize * 4];
        for y in 0..PAK_H as usize {
            let src = &mapped[y * row_bytes..y * row_bytes + PAK_W as usize * 4];
            pixels[y * PAK_W as usize * 4..(y + 1) * PAK_W as usize * 4].copy_from_slice(src);
        }
        drop(mapped);
        readback.unmap();
        Ok(pixels)
    };

    // ---- the pass schedule ----
    // (camera idx, ranges, the drawn-tri assert)
    let full_ranges: Vec<(u32, u32)> = vec![(0, nt as u32)];
    let level_ranges: Vec<Vec<(u32, u32)>> = level_ids
        .iter()
        .map(|ids| {
            ids.iter()
                .map(|&m| (mls[m as usize].tri_first, mls[m as usize].tri_count))
                .collect()
        })
        .collect();
    // the selection rule, LIVE + banked: (camera S, expected pick)
    let sel: [(f64, Option<usize>); 3] = [(128.0, Some(0)), (260.0, Some(4)), (384.0, None)];
    let mut sel_ranges: Vec<Vec<(u32, u32)>> = Vec::new();
    for (s, want) in &sel {
        let got = pick_level(*s);
        if got != *want {
            fails.push(format!(
                "selection at S={} picked {:?} (want {:?} — the rule or the ladder drifted)",
                s, got, want
            ));
        }
        sel_ranges.push(match got {
            Some(k) => level_ranges[k].clone(),
            None => full_ranges.clone(),
        });
    }
    // run: textured full + per-level + selection (9 passes)
    let mut passes: Vec<(String, Vec<u8>)> = Vec::new();
    passes.push(("textured-full".into(), render(0, &full_ranges)?));
    for (k, r) in level_ranges.iter().enumerate() {
        passes.push((format!("LOD{}", k), render(0, r)?));
    }
    for (ci, r) in sel_ranges.iter().enumerate() {
        passes.push((format!("sel-{}", ["near", "mid", "far"][ci]), render(ci + 1, r)?));
    }
    // the impossible-color scan on EVERY pass
    for (name, px) in &passes {
        let mut bad = 0usize;
        for p in px.chunks(4) {
            if !pak2_allowed([p[0] as u32, p[1] as u32, p[2] as u32]) {
                bad += 1;
            }
        }
        if bad != 0 {
            fails.push(format!(
                "{}: {} impossible pixels (bilinear bleed / rect lie / uv corruption)",
                name, bad
            ));
        }
    }

    // ---- the three-way probe pins ----
    // (a) the textured render: the walk's cell color + the GPU pixel
    let tex_pixels = &passes[0].1;
    for (name, ci, cj, px, py, want) in PAK2_TEX_PROBES {
        let walk = cell_color(*ci, *cj);
        if walk != *want {
            fails.push(format!(
                "{}: engine-view walk color {:?} (want {:?} — the uv rule or the page bytes drifted)",
                name, walk, want
            ));
        }
        let got = expect_px(tex_pixels, w, *px as usize, *py as usize);
        if [got[0], got[1], got[2]] != *want {
            fails.push(format!(
                "{}: GPU px ({},{}) = {:?} (want {:?})",
                name, px, py, [got[0], got[1], got[2]], want
            ));
        }
    }
    // (b) the per-level renders: the walk's coverage + the GPU pixel
    for (k, name, ci, cj, px, py, want) in PAK2_LOD_PROBES {
        let solid = level_solid[*k as usize][(cj * 16 + ci) as usize];
        let empty = level_empty[*k as usize][(cj * 16 + ci) as usize];
        // the banked row must be a clean cell (both tris or neither)
        let walk: Option<[u32; 3]> = if solid {
            Some(cell_color(*ci, *cj))
        } else if empty {
            None
        } else {
            Some([255, 0, 255]) // a half cell — the banked table must never pick one
        };
        if walk != *want {
            fails.push(format!(
                "{}: engine-view walk {:?} (want {:?} — the level's tri set drifted)",
                name, walk, want
            ));
        }
        let got = expect_px(&passes[1 + *k as usize].1, w, *px as usize, *py as usize);
        let gotc = if walk == Some([255, 0, 255]) {
            [got[0], got[1], got[2]]
        } else {
            [got[0], got[1], got[2]]
        };
        let wantc: [u32; 3] = want.unwrap_or(PAK_BG);
        if gotc != wantc {
            fails.push(format!(
                "{}: GPU px ({},{}) = {:?} (want {:?})",
                name, px, py, gotc, wantc
            ));
        }
    }
    // (c) the selection renders: the rule's pick already asserted; the
    // probes pin each camera's pixels
    for (s, name, ci, cj, px, py, want) in PAK2_SEL_PROBES {
        let cam = match *s {
            128.0 => 1,
            260.0 => 2,
            _ => 3,
        };
        let pixels = &passes[5 + cam].1;
        if *ci == u32::MAX {
            // a raw background pixel outside the model block
            let got = expect_px(pixels, w, *px as usize, *py as usize);
            if [got[0], got[1], got[2]] != PAK_BG {
                fails.push(format!(
                    "{}: GPU px ({},{}) = {:?} (want the background)",
                    name, px, py, [got[0], got[1], got[2]]
                ));
            }
            continue;
        }
        // the walk: at the picked level (or full), the cell's coverage
        let pick = pick_level(*s);
        let solid = match pick {
            Some(k) => level_solid[k][(cj * 16 + ci) as usize],
            None => true, // full: every cell draws
        };
        let walk: Option<[u32; 3]> = if solid { Some(cell_color(*ci, *cj)) } else { None };
        if walk != *want {
            fails.push(format!(
                "{}: engine-view walk {:?} (want {:?} — the selection's coverage drifted)",
                name, walk, want
            ));
        }
        let got = expect_px(pixels, w, *px as usize, *py as usize);
        let wantc: [u32; 3] = want.unwrap_or(PAK_BG);
        if [got[0], got[1], got[2]] != wantc {
            fails.push(format!(
                "{}: GPU px ({},{}) = {:?} (want {:?})",
                name, px, py, [got[0], got[1], got[2]], wantc
            ));
        }
    }
    // the drawn-row accounting (the upload path is the full mesh, once)
    if gpu_rows.len() != 343 || idx.len() != 512 * 3 {
        fails.push(format!(
            "uploaded {} vert rows / {} indices (want 343 / 1536)",
            gpu_rows.len(),
            idx.len()
        ));
    }

    // the combined frame hash (every pass; the cross-process pin)
    let hash1: u64 = {
        let mut acc = 0u64;
        for (_n, px) in &passes {
            acc ^= fnv1a64(px).rotate_left(13);
        }
        acc
    };

    // ---- the discipline red lines ----
    // (a) misaligned buffer: -27, BY NAME, nothing installed
    let rc27 = unsafe { (eng.pak_load)(pak.as_ptr().add(1), pak.len() - 1) };
    if rc27 != -27 {
        fails.push(format!("misaligned load = {} (want -27)", rc27));
    } else if !err_name(-27).contains("16-byte aligned") {
        fails.push(format!("-27 name = {:?} (want the 16-byte aligned text)", err_name(-27)));
    }
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("failed load left the plane installed (want NOTHING)".into());
    }

    // (b) tampered ATL1 payload: -8, BY NAME, nothing installed — the
    // renderer never samples unverified texels. The ATL1 region offset
    // comes straight from the file's own TOC row.
    let mut tampered = file.clone();
    let atl1_off = u32::from_le_bytes([
        file[48 + atl1_i * 48 + 8],
        file[48 + atl1_i * 48 + 9],
        file[48 + atl1_i * 48 + 10],
        file[48 + atl1_i * 48 + 11],
    ]) as usize;
    tampered[atl1_off + 200] ^= 0xFF;
    {
        let tpak = AlignedPak::new(&tampered)?;
        let rc8 = unsafe { (eng.pak_load)(tpak.as_ptr(), tpak.len()) };
        if rc8 != -8 {
            fails.push(format!("tampered ATL1 load = {} (want -8)", rc8));
        } else if !err_name(-8).contains("region digest mismatch") {
            fails.push(format!("-8 name = {:?} (want the region digest text)", err_name(-8)));
        }
    }
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("tampered load left the plane installed (want NOTHING)".into());
    }

    // (c) a cart load CLEARS the plane (the pairing rule); the reload
    // re-installs and re-renders EVERY pass bit-identically
    unsafe { eng.init_cart(cart_bytes)? };
    if unsafe { (eng.pak_region_count)() } != -1 || unsafe { (eng.pak_mesh_count)() } != -1 {
        fails.push("cart re-init left the pak plane installed (the pairing rule)".into());
    }
    let rc2 = unsafe { (eng.pak_load)(pak.as_ptr(), pak.len()) };
    if rc2 != 9 {
        fails.push(format!("reload = {} (want 9)", rc2));
    }
    {
        let mut hash2: u64 = 0;
        let mut p2: Vec<(String, Vec<u8>)> = Vec::new();
        p2.push(("textured-full".into(), render(0, &full_ranges)?));
        for r in &level_ranges {
            p2.push(("level".into(), render(0, r)?));
        }
        for (ci, r) in sel_ranges.iter().enumerate() {
            p2.push(("sel".into(), render(ci + 1, r)?));
        }
        for (_n, px) in &p2 {
            hash2 ^= fnv1a64(px).rotate_left(13);
        }
        if hash1 != hash2 {
            fails.push(format!(
                "re-render hashes ({:016x} != {:016x}) — the reload must render identically",
                hash2, hash1
            ));
        }
    }

    // (d) the explicit clear drops the plane
    unsafe { (eng.pak_clear)() };
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("lila_pak_clear left the plane installed".into());
    }

    if fails.is_empty() {
        println!(
            "[probe-pak2] PASS — the quilt textured from the ATL1 region (zero-copy page upload, NEAREST, texel-exact: 15 probes, the quadrant-boundary off-by-one pins) + the LOD ladder SELECTED between (5 per-level coverage pins x23, the camera-driven rule: S=128->LOD0 with holes, S=260->LOD4, S=384->full fallback) + the impossible-color scan clean on all 9 passes; \
             refusals: -27 misaligned, -8 tampered ATL1, cart-load clears, reload re-renders bit-identical"
        );
        println!("[probe-pak2] frame hash {:016x}", hash1);
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe-pak2] FAIL {}", m);
        }
        Err(format!("pak2 probe gate: {} failures", fails.len()))
    }
}

// ---------------------------------------------------------------------------
// v59: the multi-mesh pak gate (--probe-pak3, demo/forge_multipak)
//
// THE RUNG (the consumer-surface backlog's next named item after v58): ONE
// multi-mesh glTF file through the PAK door's gate legs. The forge door
// already lands two #mesh-name-selected MESH sections from one file (v58's
// GATE 3) and the pak builder packs any forgepack (v49) — what no gate leg
// ever proved is the COMPOSITION: a sealed .lilapak whose TWO meshes came
// out of ONE file, rendered per-mesh, depth-tested together, texel-exact
// through each mesh's own UV set.
//
// THE FIXTURE (demo/forge_multipak, gen_v59_fixture_multipak.py --check):
// crate.glb carries THREE meshes ('lid' 8x8-cell grid + 'box' 4x4-cell
// grid, both named, both UV-mapped onto the standing 8x8 four-quadrant
// art, plus one UNNAMED fin — unselectable, names are the only address);
// the mapping `mesh Lid = crate.glb#lid tex #tex0` + `mesh Box =
// crate.glb#box tex #tex0` lands TWO MESH regions (88+25 verts, 128+32
// tris) in ONE pak — the file's third mesh filtered OUT (the non-vacuity
// this leg pins as mesh_count == 2 while the file carries 3).
//
// THE CAMERA (fixed, hand-derived): a top-down ortho over the 512px
// target, per-mesh model matrices (the v50 doctrine — placement is the
// host's business):
//   PASS A (tinted, depth): lid S=16, T=(0,0,200)   -> the FULL viewport, FAR
//                           box S=8,  T=(64,64,0)   -> the CENTER [128,384)^2, NEAR
//   Drawn NEAR-FIRST (box, then lid) — a broken depth test paints the far
//   lid over the near box and the overlap probes fail (the v50 shape).
//   Per-mesh constant tints (cyan/orange) make the two meshes — and the
//   depth winner in the overlap — color-distinguishable.
//   PASS B (textured): the LID alone at S=16, T=(0,0) — its 8x8 cells are
//   EXACTLY one texel each (uv (i/8, j/8)): the full four-quadrant art,
//   boundaries at screen px 256.
//   PASS C (textured): the BOX alone at the same camera — its uv
//   ((1+i)/8, (1+j)/8) samples texels 1..4: the quadrant boundaries land
//   at screen px 384 — a pixel-DIFFERENT render (the per-mesh selection's
//   non-vacuity; a centered uv range would be quadrant-equivalent to the
//   lid's and render identically — the vacuous catch).
//
// THE ORACLE (three-way pin): scripts/probe_pak3_calc.py — an INDEPENDENT
// pure-Python walk of the committed .lilapak AND the source crate.glb —
// banks the tables below; the leg re-derives them LIVE from the engine's
// views in f64 (the covering-tri ordinals ride POINT-IN-TRI over the
// FGM1's own meshlet-reordered index stream, so an index stream served
// from the wrong offset fails even if the pixels happen not to; the cell
// colors ride the inferred cell grid + the cell's min-corner uv + half
// the uv step -> NEAREST texel, all from the live views) and the GPU
// pixels must agree with both.
//
// THE DISCIPLINE RED LINES: -27 misaligned BY NAME, -8 tampered-MESH BY
// NAME (the renderer never draws unverified bytes), a cart load CLEARS
// the plane, a reload re-renders all three passes bit-identically,
// lila_pak_clear drops it.
// ---------------------------------------------------------------------------

/// The fixture's per-mesh facts (region ordinal, verts, tris, meshlets,
/// LODs, the meshlet rows' (tri_first, tri_count) pairs) — banked by
/// scripts/probe_pak3_calc.py over the committed game.lilapak.
const PAK3_FACTS: [(u32, u32, u32, u32, u32, &[(u32, u32)]); 2] = [
    (8, 88, 128, 2, 0, &[(0, 99), (99, 29)]),  // Lid
    (9, 25, 32, 1, 0, &[(0, 32)]),             // Box
];

/// Pass A's per-mesh tints — cyan/orange, distinct from the background,
/// the art palette, and the magenta tripwire (the PAK_TINTS pair).
const PAK3_TINTS: [[u32; 3]; 2] = [[0, 200, 255], [255, 130, 0]];

/// Pass A's per-mesh model matrices (S, tx, ty, tz) — all dyadic -> exact.
const PAK3_CAM_A: [(f64, f64, f64, f64); 2] = [(16.0, 0.0, 0.0, 200.0), (8.0, 64.0, 64.0, 0.0)];

/// Pass A's probe table (name, mesh, px, py, covering-tri ordinal in the
/// FGM1's own index stream, the depth-winner's tint). Ring rows pin the
/// lid alone; overlap rows pin the box winning the depth test against the
/// far lid drawn SECOND; A13 rides the box's own screen edge. Banked by
/// probe_pak3_calc.py; re-derived live.
const PAK3_A_PROBES: &[(&str, u32, u32, u32, i32, [u32; 3])] = &[
    ("A1 lid ring c(0,0) q(.25,.25)", 0, 16, 16, 0, [0, 200, 255]),
    ("A2 lid ring c(0,0) q(.75,.75)", 0, 48, 48, 1, [0, 200, 255]),
    ("A3 lid ring c(7,7) q(.25,.25)", 0, 464, 464, 125, [0, 200, 255]),
    ("A4 lid ring c(7,0) q(.75,.75)", 0, 496, 48, 64, [0, 200, 255]),
    ("A5 lid ring c(1,3) q(.25,.25)", 0, 80, 208, 22, [0, 200, 255]),
    ("A6 lid ring c(5,1) q(.75,.75)", 0, 368, 112, 50, [0, 200, 255]),
    ("A7 box overlap c(0,0) q(.25,.25)", 1, 144, 144, 0, [255, 130, 0]),
    ("A8 box overlap c(3,3) q(.75,.75)", 1, 368, 368, 31, [255, 130, 0]),
    ("A9 box overlap c(1,2) q(.75,.75)", 1, 240, 304, 19, [255, 130, 0]),
    ("A10 box overlap c(2,1) q(.25,.25)", 1, 272, 208, 11, [255, 130, 0]),
    ("A11 box overlap c(3,0) q(.75,.75)", 1, 368, 176, 16, [255, 130, 0]),
    ("A12 box overlap c(0,3) q(.25,.25)", 1, 144, 336, 14, [255, 130, 0]),
    ("A13 box edge c(0,0) q(.125,.125)", 1, 136, 136, 0, [255, 130, 0]),
];

/// Pass B's probe table — the LID alone, textured (name, px, py, the
/// NEAREST texel color). Cell centers are texel centers exactly (uv
/// (i/8, j/8)); the quadrant-boundary pairs (B2/B3, B5/B6) are the
/// off-by-one rect pins. Banked by probe_pak3_calc.py; re-derived live.
const PAK3_B_PROBES: &[(&str, u32, u32, [u32; 3])] = &[
    ("B1 lid c(0,0) -> texel (0,0)", 32, 32, [255, 0, 0]),
    ("B2 lid c(3,0) x-boundary last-L", 224, 32, [255, 0, 0]),
    ("B3 lid c(4,0) x-boundary first-R", 288, 32, [0, 255, 0]),
    ("B4 lid c(7,0)", 480, 32, [0, 255, 0]),
    ("B5 lid c(0,3) y-boundary last-T", 32, 224, [255, 0, 0]),
    ("B6 lid c(0,4) y-boundary first-B", 32, 288, [0, 0, 255]),
    ("B7 lid c(4,4) both boundaries", 288, 288, [255, 255, 255]),
    ("B8 lid c(3,3) TL quadrant inner corner", 224, 224, [255, 0, 0]),
    ("B9 lid c(7,7) far corner", 480, 480, [255, 255, 255]),
    ("B10 lid c(2,6)", 160, 416, [0, 0, 255]),
    ("B11 lid c(6,2)", 416, 160, [0, 255, 0]),
    ("B12 lid c(5,5)", 352, 352, [255, 255, 255]),
];

/// Pass C's probe table — the BOX alone, textured. Its 4x4 cells sample
/// texels 1..4 of the art (uv ((1+i)/8, (1+j)/8) — the range [1/8, 5/8]
/// deliberately NOT centered at 0.5: its quadrant boundary lands at
/// screen px 384, the lid's at 256) — pixel-different from the lid's
/// render: the per-mesh selection's non-vacuity (a centered range is
/// quadrant-EQUIVALENT to the lid's map and renders identically — the
/// vacuous catch this fixture's first cut fell into).
const PAK3_C_PROBES: &[(&str, u32, u32, [u32; 3])] = &[
    ("C1 box c(0,0) -> texel (1,1)", 64, 64, [255, 0, 0]),
    ("C2 box c(1,0)", 192, 64, [255, 0, 0]),
    ("C3 box c(2,0) x-boundary last-L", 320, 64, [255, 0, 0]),
    ("C4 box c(3,0) x-boundary first-R", 448, 64, [0, 255, 0]),
    ("C5 box c(0,2) y-boundary last-T", 64, 320, [255, 0, 0]),
    ("C6 box c(2,2)", 320, 320, [255, 0, 0]),
    ("C7 box c(3,3) far corner", 448, 448, [255, 255, 255]),
    ("C8 box c(0,3) y-boundary first-B", 64, 448, [0, 0, 255]),
    ("C9 box c(1,2)", 192, 320, [255, 0, 0]),
    ("C10 box c(3,2)", 320, 192, [255, 0, 0]),
];

fn run_probe_pak3(
    gpu: &Gpu,
    eng: &Engine,
    pak_path: &std::path::Path,
    cart_bytes: &[u8],
) -> Result<(), String> {
    let mut fails: Vec<String> = Vec::new();
    let device = &gpu.device;
    let queue = &gpu.queue;
    let w = PAK_W as usize;

    // ---- the load (aligned borrow, the pointer contract) ----
    let file = fs::read(pak_path).map_err(|e| format!("read {}: {}", pak_path.display(), e))?;
    let pak = AlignedPak::new(&file)?;
    let err_name = |code: i32| -> String {
        let mut buf = [0u8; 128];
        let n = unsafe { (eng.pak_error_name)(code, buf.as_mut_ptr(), buf.len() as u32) };
        if n < 0 {
            return format!("<unknown {}>", code);
        }
        let end = (n as usize).min(buf.len() - 1);
        String::from_utf8_lossy(&buf[..end]).into_owned()
    };
    let rc = unsafe { (eng.pak_load)(pak.as_ptr(), pak.len()) };
    if rc != 10 {
        return Err(format!(
            "lila_pak_load = {} ({}) — want 10 regions",
            rc,
            err_name(rc)
        ));
    }

    // ---- the feed shape (NON-VACUITY first, the standing lesson) ----
    let nreg = unsafe { (eng.pak_region_count)() };
    if nreg != 10 {
        fails.push(format!("region_count = {} (want 10)", nreg));
    }
    let mut tag = [0u8; 4];
    let mut ridx = 0u32;
    let mut rlen = 0u32;
    let mut atl1_i = usize::MAX;
    let mut atls_i = usize::MAX;
    let mut mesh_i = [usize::MAX; 2];
    let mut lman_len = 0u32;
    let mut nmesh_regions = 0usize;
    for i in 0..nreg.max(0) as u32 {
        let r = unsafe { (eng.pak_region)(i, tag.as_mut_ptr(), &mut ridx, &mut rlen) };
        if r != 0 {
            fails.push(format!("region({}) rc = {}", i, r));
            continue;
        }
        match &tag {
            b"LMAN" => lman_len = rlen,
            b"ATL1" => atl1_i = i as usize,
            b"ATLS" => atls_i = i as usize,
            b"MESH" => {
                if nmesh_regions < 2 {
                    mesh_i[nmesh_regions] = i as usize;
                }
                nmesh_regions += 1;
            }
            _ => {}
        }
    }
    if atl1_i == usize::MAX || atls_i == usize::MAX || mesh_i[0] == usize::MAX || mesh_i[1] == usize::MAX {
        return Err("the region walk found no ATL1/ATLS/MESH x2 (feed shape broken)".into());
    }
    if nmesh_regions != 2 {
        fails.push(format!(
            "MESH regions = {} (want 2 — the multi-mesh pak's whole point)",
            nmesh_regions
        ));
    }
    // the manifest bytes: BOTH entity names + the tex binding needle +
    // the cart pairing pin
    let lman_ptr = unsafe { (eng.pak_region_ptr)(0) };
    if lman_ptr.is_null() {
        fails.push("region_ptr(0) = NULL".into());
    } else {
        let lman = unsafe { std::slice::from_raw_parts(lman_ptr, lman_len as usize) };
        let s = String::from_utf8_lossy(lman);
        for needle in [
            "Lid",
            "Box",
            "daf45ea26cb5379de3e0a7b3806c374fba6cc913a028378624e2a769b09082a8",
            "\"render\": {\"kind\":\"mesh\",\"tex\":0}",
        ] {
            if !s.contains(needle) {
                fails.push(format!("LMAN manifest missing {:?}", needle));
            }
        }
    }
    // THE NON-VACUITY: the file carries THREE meshes, the pak lands TWO —
    // the #mesh-name selector filtered (the unnamed fin is unselectable)
    let nmesh = unsafe { (eng.pak_mesh_count)() };
    if nmesh != 2 {
        fails.push(format!(
            "mesh_count = {} (want 2 — the file carries 3; the selector filtered)",
            nmesh
        ));
    }

    // ---- the per-mesh feed shapes (region ordinal, counts, bbox bits) ----
    let mut bbox = [[0f32; 3]; 2];
    let mut bext = [[0f32; 3]; 2];
    for i in 0..2usize {
        let (w_reg, w_nv, w_nt, w_nml, w_nlod, w_rows) = PAK3_FACTS[i];
        let reg = unsafe { (eng.pak_mesh_region)(i as u32) };
        let nv = unsafe { (eng.pak_mesh_vert_count)(i as u32) };
        let nt = unsafe { (eng.pak_mesh_tri_count)(i as u32) };
        let nml = unsafe { (eng.pak_mesh_meshlet_count)(i as u32) };
        let nlod = unsafe { (eng.pak_mesh_lod_count)(i as u32) };
        let bbrc = unsafe { (eng.pak_mesh_bbox)(i as u32, bbox[i].as_mut_ptr(), bext[i].as_mut_ptr()) };
        if (reg, nv, nt, nml, nlod, bbrc)
            != (w_reg as i32, w_nv as i32, w_nt as i32, w_nml as i32, w_nlod as i32, 0)
        {
            fails.push(format!(
                "mesh {} = (region {}, nv {}, nt {}, nml {}, nlod {}, bbox rc {}) — want {:?}",
                i, reg, nv, nt, nml, nlod, bbrc, PAK3_FACTS[i]
            ));
        }
        let ext_bits = [bext[i][0].to_bits(), bext[i][1].to_bits(), bext[i][2].to_bits()];
        if ext_bits != [0x41800000, 0x41800000, 0x3089705f] {
            fails.push(format!(
                "mesh {} bbox extent bits {:08x?} (want [41800000, 41800000, 3089705f] — the dequant box drifted)",
                i, ext_bits
            ));
        }
        if bbox[i] != [0.0, 0.0, 0.0] {
            fails.push(format!("mesh {} bbox min {:?} (want the origin)", i, bbox[i]));
        }
        // the meshlet rows, EXACTLY (the multi-mesh feeds are genuinely
        // different data — this is where a served-wrong-region class dies)
        let ml_ptr = unsafe { (eng.pak_mesh_meshlets)(i as u32) };
        if ml_ptr.is_null() {
            fails.push(format!("meshlets({}) = NULL", i));
        } else {
            let mls = unsafe { std::slice::from_raw_parts(ml_ptr, nml.max(0) as usize) };
            let tri_sum: u32 = mls.iter().map(|m| m.tri_count).sum();
            let vert_sum: u32 = mls.iter().map(|m| m.vert_count).sum();
            if tri_sum != w_nt || vert_sum != w_nv {
                fails.push(format!(
                    "mesh {} meshlet tiling ({}, {}) — want ({}, {})",
                    i, tri_sum, vert_sum, w_nt, w_nv
                ));
            }
            for (k, m) in mls.iter().enumerate() {
                let want_row = w_rows.get(k).copied().unwrap_or((u32::MAX, u32::MAX));
                if (m.tri_first, m.tri_count) != want_row {
                    fails.push(format!(
                        "mesh {} meshlet[{}] = ({}, {}) — want {:?}",
                        i, k, m.tri_first, m.tri_count, w_rows
                    ));
                }
            }
        }
    }

    // ---- the atlas family THROUGH THE ENGINE'S REGION VIEWS ----
    let atls_ptr = unsafe { (eng.pak_region_ptr)(atls_i as u32) };
    let atl1_ptr = unsafe { (eng.pak_region_ptr)(atl1_i as u32) };
    if atls_ptr.is_null() || atl1_ptr.is_null() {
        return Err("the ATLS/ATL1 region views = NULL".into());
    }
    let (rect, page) = {
        let atls = unsafe { std::slice::from_raw_parts(atls_ptr, 14) };
        let cnt = u16::from_le_bytes([atls[0], atls[1]]) as usize;
        if cnt != 1 {
            fails.push(format!("ATLS rows = {} (want 1)", cnt));
        }
        let tex = u16::from_le_bytes([atls[4], atls[5]]);
        let x = u16::from_le_bytes([atls[6], atls[7]]);
        let y = u16::from_le_bytes([atls[8], atls[9]]);
        let rw = u16::from_le_bytes([atls[10], atls[11]]);
        let rh = u16::from_le_bytes([atls[12], atls[13]]);
        if (tex, x, y, rw, rh) != (0, 1, 1, 8, 8) {
            fails.push(format!(
                "ATLS row = (tex {}, rect {},{} {}x{}) — want (0, 1,1 8x8)",
                tex, x, y, rw, rh
            ));
        }
        let atl1 = unsafe { std::slice::from_raw_parts(atl1_ptr, 40968) };
        let aw = u32::from_le_bytes([atl1[0], atl1[1], atl1[2], atl1[3]]);
        let ah = u32::from_le_bytes([atl1[4], atl1[5], atl1[6], atl1[7]]);
        if (aw, ah) != (1024, 10) {
            fails.push(format!("ATL1 page = {}x{} (want 1024x10)", aw, ah));
        }
        ((x, y, rw, rh), (aw, ah))
    };
    let (rx, ry, rw, rh) = (rect.0 as u32, rect.1 as u32, rect.2 as u32, rect.3 as u32);
    let atl1 = unsafe { std::slice::from_raw_parts(atl1_ptr, 40968) };
    let texel_at = |tx: u32, ty: u32| -> [u32; 3] {
        let o = (8 + (((ry + ty) * page.0 + rx + tx) * 4)) as usize;
        [atl1[o] as u32, atl1[o + 1] as u32, atl1[o + 2] as u32]
    };

    // ---- the LIVE per-mesh walk (f64, the engine's own views) ----
    // verts: dequantized pos + uv; the cell grid INFERRED from the live
    // verts (min positive delta of the sorted unique xs = the cell step);
    // per-tri cells; the cells' min-corner uvs.
    struct WalkMesh3 {
        verts: Vec<([f64; 3], [f64; 2])>,
        idx: Vec<u32>,
        step: f64,
        ncells: u32,
        uv_step: f64,
        tri_cell: Vec<(u32, u32)>, // (ci, cj) per tri (the min corner)
    }
    let mut walks: Vec<WalkMesh3> = Vec::with_capacity(2);
    let mut a_rows: Vec<Vec<PakVert>> = Vec::with_capacity(2); // pass A uploads
    let mut t_rows: Vec<Vec<Pak2Vert>> = Vec::with_capacity(2); // pass B/C uploads
    let mut idx_streams: Vec<Vec<u32>> = Vec::with_capacity(2);
    for i in 0..2usize {
        let nv = unsafe { (eng.pak_mesh_vert_count)(i as u32) }.max(0) as usize;
        let nt = unsafe { (eng.pak_mesh_tri_count)(i as u32) }.max(0) as usize;
        let vptr = unsafe { (eng.pak_mesh_verts)(i as u32) };
        let iptr = unsafe { (eng.pak_mesh_indices)(i as u32) };
        if vptr.is_null() || iptr.is_null() {
            return Err(format!("mesh {} views = NULL", i));
        }
        let rows = unsafe { std::slice::from_raw_parts(vptr, nv * 12) };
        let idx = unsafe { std::slice::from_raw_parts(iptr, nt * 3) };
        let mut verts = Vec::with_capacity(nv);
        let mut a = Vec::with_capacity(nv);
        let mut t = Vec::with_capacity(nv);
        for v in 0..nv {
            let r = &rows[v * 12..v * 12 + 12];
            let q = [
                i16::from_le_bytes([r[0], r[1]]),
                i16::from_le_bytes([r[2], r[3]]),
                i16::from_le_bytes([r[4], r[5]]),
            ];
            let uv = [
                u16::from_le_bytes([r[8], r[9]]),
                u16::from_le_bytes([r[10], r[11]]),
            ];
            let mut p32 = [0f32; 3];
            let mut p64 = [0f64; 3];
            for ax in 0..3 {
                p32[ax] = bbox[i][ax] + (q[ax] as f32 / 32767.0) * bext[i][ax];
                p64[ax] = bbox[i][ax] as f64 + (q[ax] as f64 / 32767.0) * bext[i][ax] as f64;
            }
            let uv64 = [uv[0] as f64 / 65535.0, uv[1] as f64 / 65535.0];
            a.push(PakVert { pos: p32, qz: q[2] as f32 });
            t.push(Pak2Vert {
                pos: p32,
                uv: [uv[0] as f32 / 65535.0, uv[1] as f32 / 65535.0],
            });
            verts.push((p64, uv64));
        }
        // the recipe anchor, per mesh: SOME vert sits at the bbox-min
        // corner (q == (0,0,0), dequant exact) and carries the mesh's own
        // min-corner uv — (0,0) for the lid, (1/8, 1/8) for the box (the
        // vert stream is meshlet-reordered; vert 0 is not necessarily it)
        {
            let want_uv = [[0.0f64, 0.0f64], [1.0 / 8.0, 1.0 / 8.0]][i];
            let anchor = verts.iter().find(|(p, _)| {
                (p[0] - bbox[i][0] as f64).abs() < 1e-9
                    && (p[1] - bbox[i][1] as f64).abs() < 1e-9
                    && (p[2] - bbox[i][2] as f64).abs() < 1e-9
            });
            match anchor {
                Some((_, uv)) if (uv[0] - want_uv[0]).abs() < 1e-4 && (uv[1] - want_uv[1]).abs() < 1e-4 => {}
                other => fails.push(format!(
                    "mesh {} bbox-min corner vert {:?} (want uv {:?} — the recipe anchor)",
                    i, other, want_uv
                )),
            }
        }
        // the inferred grid (the walk's own rule, live)
        let mut xs: Vec<f64> = verts.iter().map(|(p, _)| p[0]).collect();
        xs.sort_by(|a, b| a.partial_cmp(b).unwrap());
        xs.dedup_by(|a, b| (*a - *b).abs() < 1e-9);
        let step = xs
            .windows(2)
            .map(|w| w[1] - w[0])
            .filter(|d| *d > 1e-9)
            .fold(f64::INFINITY, f64::min);
        let mut us: Vec<f64> = verts.iter().map(|(_, u)| u[0]).collect();
        us.sort_by(|a, b| a.partial_cmp(b).unwrap());
        us.dedup_by(|a, b| (*a - *b).abs() < 1e-9);
        let uv_step = us
            .windows(2)
            .map(|w| w[1] - w[0])
            .filter(|d| *d > 1e-9)
            .fold(f64::INFINITY, f64::min);
        let ncells = (bext[i][0] as f64 / step).round() as u32;
        let want_ncells = [8u32, 4u32][i];
        if ncells != want_ncells {
            fails.push(format!(
                "mesh {} inferred grid ncells = {} (want {} — the live-view cell derivation)",
                i, ncells, want_ncells
            ));
        }
        // per-tri cell (the 3 corners are 3 of a cell's 4 corners)
        let mut tri_cell = Vec::with_capacity(nt);
        for t in 0..nt {
            let mut min_ci = u32::MAX;
            let mut min_cj = u32::MAX;
            for k in 0..3 {
                let (p, _) = &verts[idx[t * 3 + k] as usize];
                let ci = (p[0] / step).round() as i64;
                let cj = (p[1] / step).round() as i64;
                min_ci = min_ci.min(ci as u32);
                min_cj = min_cj.min(cj as u32);
            }
            tri_cell.push((min_ci, min_cj));
        }
        walks.push(WalkMesh3 {
            verts,
            idx: idx.to_vec(),
            step,
            ncells,
            uv_step,
            tri_cell,
        });
        a_rows.push(a);
        t_rows.push(t);
        idx_streams.push(idx.to_vec());
    }

    // the walk's probe helpers (the calc's math, live):
    // local coords from a probe pixel + a camera (S, tx, ty)
    let to_local = |px: f64, py: f64, s: f64, tx: f64, ty: f64| -> (f64, f64) {
        let a = s / 128.0;
        ((px / 256.0 - tx / 128.0) / a, (py / 256.0 - ty / 128.0) / a)
    };
    // the covering tri (position in the FGM1's own index stream) —
    // point-in-tri, inclusive edges, last wins (probes carry margins)
    let covering = |m: &WalkMesh3, px: f64, py: f64, s: f64, tx: f64, ty: f64| -> Option<usize> {
        let (lx, ly) = to_local(px, py, s, tx, ty);
        let mut best: Option<usize> = None;
        for t in 0..m.idx.len() / 3 {
            let (x1, y1) = (m.verts[m.idx[t * 3] as usize].0[0], m.verts[m.idx[t * 3] as usize].0[1]);
            let (x2, y2) = (m.verts[m.idx[t * 3 + 1] as usize].0[0], m.verts[m.idx[t * 3 + 1] as usize].0[1]);
            let (x3, y3) = (m.verts[m.idx[t * 3 + 2] as usize].0[0], m.verts[m.idx[t * 3 + 2] as usize].0[1]);
            let d = (y2 - y3) * (x1 - x3) + (x3 - x2) * (y1 - y3);
            if d.abs() < 1e-12 {
                continue;
            }
            let l1 = ((y2 - y3) * (lx - x3) + (x3 - x2) * (ly - y3)) / d;
            let l2 = ((y3 - y1) * (lx - x3) + (x1 - x3) * (ly - y3)) / d;
            let l3 = 1.0 - l1 - l2;
            if l1 >= -1e-9 && l2 >= -1e-9 && l3 >= -1e-9 {
                best = Some(t);
            }
        }
        best
    };
    // the cell color (the textured passes): pixel -> cell -> the cell's
    // min-corner uv + half the uv step -> NEAREST texel -> the ATL1 bytes
    let cell_color = |m: &WalkMesh3, px: f64, py: f64| -> Option<[u32; 3]> {
        let (lx, ly) = to_local(px, py, 16.0, 0.0, 0.0);
        let ci = (lx / m.step).floor();
        let cj = (ly / m.step).floor();
        if !(ci >= 0.0 && cj >= 0.0 && ci < m.ncells as f64 && cj < m.ncells as f64) {
            return None;
        }
        let (ci, cj) = (ci as u32, cj as u32);
        // the cell's tris -> the min-corner uv (min u, min v over the
        // cell's corner verts — the min-corner pair)
        let mut min_u = f64::INFINITY;
        let mut min_v = f64::INFINITY;
        for (t, &(tc_i, tc_j)) in m.tri_cell.iter().enumerate() {
            if tc_i != ci || tc_j != cj {
                continue;
            }
            for k in 0..3 {
                let (_, uv) = &m.verts[m.idx[t * 3 + k] as usize];
                min_u = min_u.min(uv[0]);
                min_v = min_v.min(uv[1]);
            }
        }
        if !min_u.is_finite() {
            return None;
        }
        let uc = min_u + m.uv_step / 2.0;
        let vc = min_v + m.uv_step / 2.0;
        let tx = (uc * 8.0).floor();
        let ty = (vc * 8.0).floor();
        if !(tx >= 0.0 && ty >= 0.0 && tx < 8.0 && ty < 8.0) {
            return None;
        }
        Some(texel_at(tx as u32, ty as u32))
    };

    // ---- PASS A: the tinted depth render (both meshes, near first) ----
    // per-mesh uniforms: matrix (S, T) + tint
    let module_a = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("pak3-a"),
        source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Borrowed(WGSL_PAK)),
    });
    let bgl_a = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("pak3-a-bgl"),
        entries: &[wgpu::BindGroupLayoutEntry {
            binding: 0,
            visibility: wgpu::ShaderStages::VERTEX | wgpu::ShaderStages::FRAGMENT,
            ty: wgpu::BindingType::Buffer {
                ty: wgpu::BufferBindingType::Uniform,
                has_dynamic_offset: false,
                min_binding_size: wgpu::BufferSize::new(80),
            },
            count: None,
        }],
    });
    let vb_pos = wgpu::VertexBufferLayout {
        array_stride: 16,
        step_mode: wgpu::VertexStepMode::Vertex,
        attributes: &[wgpu::VertexAttribute {
            format: wgpu::VertexFormat::Float32x3,
            offset: 0,
            shader_location: 0,
        }],
    };
    let pipe_a = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("pak3-a-pipe"),
        layout: Some(&device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("pak3-a-pl"),
            bind_group_layouts: &[Some(&bgl_a)],
            immediate_size: 0,
        })),
        vertex: wgpu::VertexState {
            module: &module_a,
            entry_point: Some("vs_pak_tint"),
            compilation_options: Default::default(),
            buffers: &[Some(vb_pos)],
        },
        fragment: Some(wgpu::FragmentState {
            module: &module_a,
            entry_point: Some("fs_pak_tint"),
            compilation_options: Default::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: wgpu::TextureFormat::Rgba8Unorm,
                blend: None,
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        primitive: wgpu::PrimitiveState {
            cull_mode: None,
            ..Default::default()
        },
        depth_stencil: Some(wgpu::DepthStencilState {
            format: wgpu::TextureFormat::Depth24Plus,
            depth_write_enabled: Some(true),
            depth_compare: Some(wgpu::CompareFunction::Less),
            stencil: Default::default(),
            bias: Default::default(),
        }),
        multisample: Default::default(),
        multiview_mask: None,
        cache: None,
    });
    let mut abufs: Vec<wgpu::Buffer> = Vec::with_capacity(2); // vert
    let mut aibufs: Vec<wgpu::Buffer> = Vec::with_capacity(2); // idx (zero-copy)
    let mut aubufs: Vec<wgpu::Buffer> = Vec::with_capacity(2); // uniform
    let mut abgs: Vec<wgpu::BindGroup> = Vec::with_capacity(2);
    for i in 0..2usize {
        let (s, tx, ty, tz) = PAK3_CAM_A[i];
        let tint = PAK3_TINTS[i];
        let a = (s / 128.0) as f32;
        let j = (s / 512.0) as f32;
        let txc = (tx / 128.0 - 1.0) as f32;
        let tyc = (1.0 - ty / 128.0) as f32;
        let tzc = (tz / 512.0) as f32;
        let u = PakU {
            m: [
                a, 0.0, 0.0, 0.0, 0.0, -a, 0.0, 0.0, 0.0, 0.0, j, 0.0, txc, tyc, tzc, 1.0,
            ],
            tint: [
                tint[0] as f32 / 255.0,
                tint[1] as f32 / 255.0,
                tint[2] as f32 / 255.0,
                1.0,
            ],
        };
        let vbuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak3-a-verts"),
            contents: bytemuck::cast_slice(&a_rows[i]),
            usage: wgpu::BufferUsages::VERTEX,
        });
        // THE ZERO-COPY UPLOAD: the index stream slices the engine's
        // borrowed view directly (the v50 doctrine)
        let idx_ref = unsafe {
            std::slice::from_raw_parts(idx_streams[i].as_ptr() as *const u8, idx_streams[i].len() * 4)
        };
        let ibuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak3-a-idx"),
            contents: idx_ref,
            usage: wgpu::BufferUsages::INDEX,
        });
        let ubuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak3-a-u"),
            contents: bytemuck::bytes_of(&u),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        let bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("pak3-a-bg"),
            layout: &bgl_a,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: ubuf.as_entire_binding(),
            }],
        });
        abufs.push(vbuf);
        aibufs.push(ibuf);
        aubufs.push(ubuf);
        abgs.push(bg);
    }
    let render_a = |fails: &mut Vec<String>| -> Result<Vec<u8>, String> {
        let target = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("pak3-a-target"),
            size: wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let depth = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("pak3-a-depth"),
            size: wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Depth24Plus,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            view_formats: &[],
        });
        let row_bytes = (PAK_W as usize * 4 + 255) & !255;
        let readback = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("pak3-a-readback"),
            size: (row_bytes * PAK_H as usize) as u64,
            usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let tview = target.create_view(&wgpu::TextureViewDescriptor::default());
        let dview = depth.create_view(&wgpu::TextureViewDescriptor::default());
        let mut encoder =
            device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("pak3-a-enc") });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("pak3-a-pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &tview,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color {
                            r: PAK_BG[0] as f64 / 255.0,
                            g: PAK_BG[1] as f64 / 255.0,
                            b: PAK_BG[2] as f64 / 255.0,
                            a: 1.0,
                        }),
                        store: wgpu::StoreOp::Store,
                    },
                    depth_slice: None,
                })],
                depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                    view: &dview,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(1.0),
                        store: wgpu::StoreOp::Discard,
                    }),
                    stencil_ops: None,
                }),
                timestamp_writes: None,
                occlusion_query_set: None,
                multiview_mask: None,
            });
            // draw order: box (1, NEAR) first, lid (0, FAR) second — a
            // broken depth test paints the far lid over the near box and
            // the overlap probes fail
            for i in [1usize, 0usize] {
                let nt = unsafe { (eng.pak_mesh_tri_count)(i as u32) }.max(0) as u32;
                pass.set_pipeline(&pipe_a);
                pass.set_bind_group(0, &abgs[i], &[]);
                pass.set_vertex_buffer(0, abufs[i].slice(..));
                pass.set_index_buffer(aibufs[i].slice(..), wgpu::IndexFormat::Uint32);
                pass.draw_indexed(0..nt * 3, 0, 0..1);
            }
        }
        encoder.copy_texture_to_buffer(
            target.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &readback,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(row_bytes as u32),
                    rows_per_image: Some(PAK_H),
                },
            },
            wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
        );
        queue.submit([encoder.finish()]);
        let slice = readback.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        device
            .poll(wgpu::PollType::Wait { submission_index: None, timeout: None })
            .map_err(|e| format!("device.poll: {:?}", e))?;
        let mapped = slice.get_mapped_range().map_err(|e| format!("get_mapped_range: {:?}", e))?;
        let mut pixels = vec![0u8; PAK_W as usize * PAK_H as usize * 4];
        for y in 0..PAK_H as usize {
            let src = &mapped[y * row_bytes..y * row_bytes + PAK_W as usize * 4];
            pixels[y * PAK_W as usize * 4..(y + 1) * PAK_W as usize * 4].copy_from_slice(src);
        }
        drop(mapped);
        readback.unmap();
        let _ = fails;
        Ok(pixels)
    };

    // ---- PASSES B/C: the per-mesh textured renders (S=16, T=(0,0)) ----
    let atlas = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("pak3-atlas"),
        size: wgpu::Extent3d { width: page.0, height: page.1, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    queue.write_texture(
        atlas.as_image_copy(),
        atl1,
        wgpu::TexelCopyBufferLayout {
            offset: 8,
            bytes_per_row: Some(page.0 * 4),
            rows_per_image: Some(page.1),
        },
        wgpu::Extent3d { width: page.0, height: page.1, depth_or_array_layers: 1 },
    );
    let atlas_view = atlas.create_view(&wgpu::TextureViewDescriptor::default());
    let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
        label: Some("pak3-samp"),
        address_mode_u: wgpu::AddressMode::ClampToEdge,
        address_mode_v: wgpu::AddressMode::ClampToEdge,
        address_mode_w: wgpu::AddressMode::ClampToEdge,
        mag_filter: wgpu::FilterMode::Nearest,
        min_filter: wgpu::FilterMode::Nearest,
        mipmap_filter: wgpu::MipmapFilterMode::Nearest,
        ..Default::default()
    });
    let module_t = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("pak3-t"),
        source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Borrowed(WGSL_PAK2)),
    });
    let bgl_t = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("pak3-t-bgl"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::VERTEX | wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: wgpu::BufferSize::new(80),
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Float { filterable: true },
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 2,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                count: None,
            },
        ],
    });
    let pipe_t = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("pak3-t-pipe"),
        layout: Some(&device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("pak3-t-pl"),
            bind_group_layouts: &[Some(&bgl_t)],
            immediate_size: 0,
        })),
        vertex: wgpu::VertexState {
            module: &module_t,
            entry_point: Some("vs_pak2"),
            compilation_options: Default::default(),
            buffers: &[Some(wgpu::VertexBufferLayout {
                array_stride: 20,
                step_mode: wgpu::VertexStepMode::Vertex,
                attributes: &[
                    wgpu::VertexAttribute {
                        format: wgpu::VertexFormat::Float32x3,
                        offset: 0,
                        shader_location: 0,
                    },
                    wgpu::VertexAttribute {
                        format: wgpu::VertexFormat::Float32x2,
                        offset: 12,
                        shader_location: 1,
                    },
                ],
            })],
        },
        fragment: Some(wgpu::FragmentState {
            module: &module_t,
            entry_point: Some("fs_pak2"),
            compilation_options: Default::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: wgpu::TextureFormat::Rgba8Unorm,
                blend: None, // opaque replace — the sampled colors are exact
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        primitive: wgpu::PrimitiveState {
            cull_mode: None, // winding after the meshlet reorder is unspecified
            ..Default::default()
        },
        depth_stencil: None, // one mesh alone — no depth attachment
        multisample: Default::default(),
        multiview_mask: None,
        cache: None,
    });
    // the shared solo camera S=16, T=(0,0): a = 1/8 (each 16-unit mesh
    // fills the 512px target exactly); the uv rect transform from ATLS
    let s_solo = 16.0f64;
    let a_s = (s_solo / 128.0) as f32;
    let j_s = (s_solo / 512.0) as f32;
    let u_t = Pak2U {
        m: [
            a_s, 0.0, 0.0, 0.0, 0.0, -a_s, 0.0, 0.0, 0.0, 0.0, j_s, 0.0, -1.0, 1.0, 0.0, 1.0,
        ],
        uv_xform: [
            rw as f32 / page.0 as f32,
            rh as f32 / page.1 as f32,
            rx as f32 / page.0 as f32,
            ry as f32 / page.1 as f32,
        ],
    };
    let ubuf_t = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("pak3-t-u"),
        contents: bytemuck::bytes_of(&u_t),
        usage: wgpu::BufferUsages::UNIFORM,
    });
    let bg_t = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("pak3-t-bg"),
        layout: &bgl_t,
        entries: &[
            wgpu::BindGroupEntry {
                binding: 0,
                resource: ubuf_t.as_entire_binding(),
            },
            wgpu::BindGroupEntry {
                binding: 1,
                resource: wgpu::BindingResource::TextureView(&atlas_view),
            },
            wgpu::BindGroupEntry {
                binding: 2,
                resource: wgpu::BindingResource::Sampler(&sampler),
            },
        ],
    });
    let mut tbufs: Vec<wgpu::Buffer> = Vec::with_capacity(2);
    let mut tibufs: Vec<wgpu::Buffer> = Vec::with_capacity(2);
    for i in 0..2usize {
        let vbuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak3-t-verts"),
            contents: bytemuck::cast_slice(&t_rows[i]),
            usage: wgpu::BufferUsages::VERTEX,
        });
        let idx_ref = unsafe {
            std::slice::from_raw_parts(idx_streams[i].as_ptr() as *const u8, idx_streams[i].len() * 4)
        };
        let ibuf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("pak3-t-idx"),
            contents: idx_ref,
            usage: wgpu::BufferUsages::INDEX,
        });
        tbufs.push(vbuf);
        tibufs.push(ibuf);
    }
    let render_t = |mesh: usize| -> Result<Vec<u8>, String> {
        let target = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("pak3-t-target"),
            size: wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let row_bytes = (PAK_W as usize * 4 + 255) & !255;
        let readback = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("pak3-t-readback"),
            size: (row_bytes * PAK_H as usize) as u64,
            usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let tview = target.create_view(&wgpu::TextureViewDescriptor::default());
        let mut encoder =
            device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("pak3-t-enc") });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("pak3-t-pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &tview,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color {
                            r: PAK_BG[0] as f64 / 255.0,
                            g: PAK_BG[1] as f64 / 255.0,
                            b: PAK_BG[2] as f64 / 255.0,
                            a: 1.0,
                        }),
                        store: wgpu::StoreOp::Store,
                    },
                    depth_slice: None,
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
                multiview_mask: None,
            });
            let nt = unsafe { (eng.pak_mesh_tri_count)(mesh as u32) }.max(0) as u32;
            pass.set_pipeline(&pipe_t);
            pass.set_bind_group(0, &bg_t, &[]);
            pass.set_vertex_buffer(0, tbufs[mesh].slice(..));
            pass.set_index_buffer(tibufs[mesh].slice(..), wgpu::IndexFormat::Uint32);
            pass.draw_indexed(0..nt * 3, 0, 0..1);
        }
        encoder.copy_texture_to_buffer(
            target.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &readback,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(row_bytes as u32),
                    rows_per_image: Some(PAK_H),
                },
            },
            wgpu::Extent3d { width: PAK_W, height: PAK_H, depth_or_array_layers: 1 },
        );
        queue.submit([encoder.finish()]);
        let slice = readback.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        device
            .poll(wgpu::PollType::Wait { submission_index: None, timeout: None })
            .map_err(|e| format!("device.poll: {:?}", e))?;
        let mapped = slice.get_mapped_range().map_err(|e| format!("get_mapped_range: {:?}", e))?;
        let mut pixels = vec![0u8; PAK_W as usize * PAK_H as usize * 4];
        for y in 0..PAK_H as usize {
            let src = &mapped[y * row_bytes..y * row_bytes + PAK_W as usize * 4];
            pixels[y * PAK_W as usize * 4..(y + 1) * PAK_W as usize * 4].copy_from_slice(src);
        }
        drop(mapped);
        readback.unmap();
        Ok(pixels)
    };

    // ---- run the three passes ----
    let pixels_a = render_a(&mut fails)?;
    let pixels_b = render_t(0)?;
    let pixels_c = render_t(1)?;

    // ---- PASS A's pins ----
    // (a) the impossible-color scan + the art counts (both meshes drew)
    {
        let mut bad = 0usize;
        let mut cyan = 0usize;
        let mut orange = 0usize;
        let allowed = |c: [u32; 3]| -> bool {
            c == PAK_BG || c == PAK3_TINTS[0] || c == PAK3_TINTS[1]
        };
        for p in pixels_a.chunks(4) {
            let c = [p[0] as u32, p[1] as u32, p[2] as u32];
            if !allowed(c) {
                bad += 1;
            }
            if c == PAK3_TINTS[0] {
                cyan += 1;
            }
            if c == PAK3_TINTS[1] {
                orange += 1;
            }
        }
        if bad != 0 {
            fails.push(format!("pass A: {} impossible pixels (blend/depth corruption)", bad));
        }
        if cyan == 0 || orange == 0 {
            fails.push(format!(
                "pass A vacuous: cyan {} / orange {} pixels (both meshes must draw)",
                cyan, orange
            ));
        }
        // (b) the leak scan: the box's tint only inside [126,386)^2
        let mut leak = 0usize;
        for y in 0..PAK_H as usize {
            for x in 0..PAK_W as usize {
                let i = (y * w + x) * 4;
                let c = [pixels_a[i] as u32, pixels_a[i + 1] as u32, pixels_a[i + 2] as u32];
                if c == PAK3_TINTS[1] && !(x >= 126 && x < 386 && y >= 126 && y < 386) {
                    leak += 1;
                }
            }
        }
        if leak != 0 {
            fails.push(format!(
                "pass A: {} box-tint pixels outside the center square (the box's placement drifted)",
                leak
            ));
        }
    }
    // (c) the three-way probes: the LIVE walk's covering ordinal + tint +
    // the GPU pixel (the depth winner: the near box in the overlap)
    for (name, mesh, px, py, want_tri, want_col) in PAK3_A_PROBES {
        let (s, tx, ty, _tz) = PAK3_CAM_A[*mesh as usize];
        let walked = covering(&walks[*mesh as usize], *px as f64, *py as f64, s, tx, ty);
        match walked {
            Some(t) if t as i32 == *want_tri => {}
            other => fails.push(format!(
                "{}: engine-view walk found tri {:?} (want {} — the index stream drifted from the banked file walk)",
                name, other, want_tri
            )),
        }
        let got = expect_px(&pixels_a, w, *px as usize, *py as usize);
        if [got[0], got[1], got[2]] != *want_col {
            fails.push(format!(
                "{}: GPU px ({},{}) = {:?} (want {:?} — the depth winner or the mesh draw drifted)",
                name, px, py, [got[0], got[1], got[2]], want_col
            ));
        }
    }

    // ---- PASSES B/C's pins ----
    let allowed_bc = |c: [u32; 3]| -> bool {
        c == PAK_BG || c == [255, 0, 0] || c == [0, 255, 0] || c == [0, 0, 255] || c == [255, 255, 255]
    };
    for (pass_name, pixels, mesh, probes) in [
        ("B (lid)", &pixels_b, 0usize, PAK3_B_PROBES),
        ("C (box)", &pixels_c, 1usize, PAK3_C_PROBES),
    ] {
        let mut bad = 0usize;
        let mut art = 0usize;
        for p in pixels.chunks(4) {
            let c = [p[0] as u32, p[1] as u32, p[2] as u32];
            if !allowed_bc(c) {
                bad += 1;
            }
            if c != PAK_BG {
                art += 1;
            }
        }
        if bad != 0 {
            fails.push(format!("pass {}: {} impossible pixels (uv corruption / rect lie)", pass_name, bad));
        }
        if art == 0 {
            fails.push(format!("pass {} vacuous: no art pixels", pass_name));
        }
        for (name, px, py, want_col) in probes {
            let walked = cell_color(&walks[mesh], *px as f64, *py as f64);
            if walked != Some(*want_col) {
                fails.push(format!(
                    "{}: engine-view walk color {:?} (want {:?} — the cell grid / uv rule / page bytes drifted)",
                    name, walked, want_col
                ));
            }
            let got = expect_px(pixels, w, *px as usize, *py as usize);
            if [got[0], got[1], got[2]] != *want_col {
                fails.push(format!(
                    "{}: GPU px ({},{}) = {:?} (want {:?})",
                    name, px, py, [got[0], got[1], got[2]], want_col
                ));
            }
        }
    }
    // THE MESH-SELECTION DISCRIMINANT: the two solo renders must differ
    // (the lid shows the full four-quadrant art, the box the center block
    // — rendering the same mesh twice would make them identical)
    if pixels_b == pixels_c {
        fails.push("passes B and C are pixel-identical (the per-mesh selection is vacuous)".into());
    }

    // the upload accounting
    if a_rows[0].len() + a_rows[1].len() != 88 + 25 {
        fails.push(format!(
            "uploaded {} + {} vert rows (want 88 + 25)",
            a_rows[0].len(),
            a_rows[1].len()
        ));
    }

    // ---- the combined frame hash (all three passes; the cross-process pin) ----
    let hash1: u64 = {
        let mut acc = 0u64;
        for px in [&pixels_a, &pixels_b, &pixels_c] {
            acc ^= fnv1a64(px).rotate_left(13);
        }
        acc
    };

    // ---- the discipline red lines ----
    // (a) misaligned buffer: -27, BY NAME, nothing installed
    let rc27 = unsafe { (eng.pak_load)(pak.as_ptr().add(1), pak.len() - 1) };
    if rc27 != -27 {
        fails.push(format!("misaligned load = {} (want -27)", rc27));
    } else if !err_name(-27).contains("16-byte aligned") {
        fails.push(format!("-27 name = {:?} (want the 16-byte aligned text)", err_name(-27)));
    }
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("failed load left the plane installed (want NOTHING)".into());
    }

    // (b) tampered MESH payload: -8, BY NAME, nothing installed — the
    // renderer never draws unverified bytes (region 8 = the Lid's MESH;
    // the offset comes straight from the file's own TOC row)
    let mut tampered = file.clone();
    let toff = u32::from_le_bytes([
        file[48 + 8 * 48 + 8],
        file[48 + 8 * 48 + 9],
        file[48 + 8 * 48 + 10],
        file[48 + 8 * 48 + 11],
    ]) as usize;
    tampered[toff + 200] ^= 0xFF;
    {
        let tpak = AlignedPak::new(&tampered)?;
        let rc8 = unsafe { (eng.pak_load)(tpak.as_ptr(), tpak.len()) };
        if rc8 != -8 {
            fails.push(format!("tampered MESH load = {} (want -8)", rc8));
        } else if !err_name(-8).contains("region digest mismatch") {
            fails.push(format!("-8 name = {:?} (want the region digest text)", err_name(-8)));
        }
    }
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("tampered load left the plane installed (want NOTHING)".into());
    }

    // (c) a cart load CLEARS the plane (the pairing rule); the reload
    // re-installs and re-renders all three passes bit-identically
    unsafe { eng.init_cart(cart_bytes)? };
    if unsafe { (eng.pak_region_count)() } != -1 || unsafe { (eng.pak_mesh_count)() } != -1 {
        fails.push("cart re-init left the pak plane installed (the pairing rule)".into());
    }
    let rc2 = unsafe { (eng.pak_load)(pak.as_ptr(), pak.len()) };
    if rc2 != 10 {
        fails.push(format!("reload = {} (want 10)", rc2));
    }
    {
        let pa2 = render_a(&mut fails)?;
        let pb2 = render_t(0)?;
        let pc2 = render_t(1)?;
        let hash2: u64 = {
            let mut acc = 0u64;
            for px in [&pa2, &pb2, &pc2] {
                acc ^= fnv1a64(px).rotate_left(13);
            }
            acc
        };
        if hash1 != hash2 {
            fails.push(format!(
                "re-render hashes ({:016x} != {:016x}) — the reload must render identically",
                hash2, hash1
            ));
        }
    }

    // (d) the explicit clear drops the plane
    unsafe { (eng.pak_clear)() };
    if unsafe { (eng.pak_region_count)() } != -1 {
        fails.push("lila_pak_clear left the plane installed".into());
    }

    if fails.is_empty() {
        println!(
            "[probe-pak3] PASS — the multi-mesh pak: ONE file (3 meshes) -> TWO #selected MESH regions (88+25 verts, 128+32 tris — the third mesh filtered) rendered BOTH ways: \
             pass A both meshes together DEPTH-TESTED (the near box wins the center square over the far lid drawn second; 13 probes with covering-tri ordinals + the leak scan), \
             passes B/C each mesh ALONE textured from the ATL1 region (NEAREST, texel-exact through each mesh's own UV set: 12+10 probes, the quadrant-boundary pins, the two renders pixel-DIFFERENT — the selection's non-vacuity); \
             refusals: -27 misaligned, -8 tampered MESH, cart-load clears, reload re-renders bit-identical"
        );
        println!("[probe-pak3] frame hash {:016x}", hash1);
        Ok(())
    } else {
        for m in &fails {
            eprintln!("[probe-pak3] FAIL {}", m);
        }
        Err(format!("pak3 probe gate: {} failures", fails.len()))
    }
}

// v75: the MOSAIC analytic-feed GPU leg (--probe-mosaic). The v74 ABI 8
// surface consumed END TO END by the real GPU API: build a 12-prim
// 9-kind scene through lila_mosaic_build, drive frame/tiles/bins, upload
// hot/cold/prep + the host-owned CSR walk lists, render the WHOLE frame
// with the WGSL port of the engine's own scalar pixel law (WGSL_MOSAIC —
// solveQuad/quadInside/zSlab/solidPick/tracePrim/shadeNormal op-for-op),
// read back all ten output lanes per pixel, and compare against
// lila_mosaic_render_tile — the CPU ORACLE — BYTE FOR BYTE on every
// pixel of every tile (t bits, id, zq, normal bits, glow bits). Plus the
// liveness asserts (the near-to-far skip fires, rejects fire, glow adds
// fire, rotated prims win somewhere, glow-over-solid and glow-only
// pixels both exist, the partial last tile column is served), the GPU
// self-determinism (two renders byte-identical), the oracle twice, and
// the loud refusal contract through the host (glow trace -10, bad-spec
// build -3 with the row, the post-wipe -1). The hash-blind red line:
// the engine state hash before the build == after the whole drive.
const MOSAIC_W: u32 = 200; // 6.25 tiles wide — the last tile column is PARTIAL (the npx path)
const MOSAIC_H: u32 = 192; // 6 tiles tall, all full
const MOSAIC_UT: f32 = 0.9;
const MOSAIC_VT: f32 = 0.9;

fn mos_scene() -> Vec<LilaPrimSpec> {
    let mut s = Vec::new();
    let id_q = [0.0f32, 0.0, 0.0, 1.0];
    let mut push = |mut p: LilaPrimSpec| {
        if p.qx == 0.0 && p.qy == 0.0 && p.qz == 0.0 && p.qw == 0.0 {
            p.qx = id_q[0]; p.qy = id_q[1]; p.qz = id_q[2]; p.qw = id_q[3];
        }
        p._pad = 0;
        s.push(p)
    };
    // 0: glow over the middle (soft blue, additive over whatever lands there)
    //    (the pack's generic law wants a,b,c ALL > 0 even where unused — 1.0 filler)
    push(LilaPrimSpec { cx: -0.6, cy: 0.55, cz: 5.2, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 0.9, b: 1.0, c: 2.6, r1: 0.0, z0: 0.0, z1: 0.0, kind: 7, _pad: 0, token: 0, rgba: 0x70A0FF60 });
    // 1: ellipsoid, left of center
    push(LilaPrimSpec { cx: -2.3, cy: 0.35, cz: 6.6, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 1.1, b: 0.7, c: 1.5, r1: 0.0, z0: 0.0, z1: 0.0, kind: 0, _pad: 0, token: 0, rgba: 0xC07040FF });
    // 2: cylinder, right-low
    push(LilaPrimSpec { cx: 1.7, cy: -0.85, cz: 5.6, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 0.45, b: 0.45, c: 1.0, r1: 0.0, z0: -1.2, z1: 1.2, kind: 1, _pad: 0, token: 0, rgba: 0x40C090FF });
    // 3: cone (point at the top), low-left
    push(LilaPrimSpec { cx: -0.7, cy: -1.25, cz: 4.3, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 0.55, b: 0.55, c: 1.0, r1: 0.0, z0: -1.0, z1: 1.0, kind: 2, _pad: 0, token: 0, rgba: 0xD0A050FF });
    // 4: paraboloid, upper-right
    push(LilaPrimSpec { cx: 2.4, cy: 1.15, cz: 7.2, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 0.6, b: 0.6, c: 1.0, r1: 0.0, z0: 0.0, z1: 1.5, kind: 3, _pad: 0, token: 0, rgba: 0x8050C0FF });
    // 5: hyperboloid, upper-left-far
    push(LilaPrimSpec { cx: -1.0, cy: 1.5, cz: 8.2, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 0.5, b: 0.5, c: 0.9, r1: 0.0, z0: -1.5, z1: 1.5, kind: 4, _pad: 0, token: 0, rgba: 0x5080C0FF });
    // 6: box ROTATED (the rotation-rows path — ident == 0)
    push(LilaPrimSpec { cx: -1.35, cy: -0.5, cz: 3.9, qx: 0.25, qy: 0.15, qz: 0.35, qw: 0.9,
        a: 0.7, b: 0.4, c: 0.9, r1: 0.0, z0: 0.0, z1: 0.0, kind: 5, _pad: 0, token: 0, rgba: 0xA0A0A0FF });
    // 7: box IDENT — the near WALL (occluder: forces the skip + min-winner)
    push(LilaPrimSpec { cx: 0.95, cy: 0.95, cz: 3.0, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 0.9, b: 0.55, c: 0.22, r1: 0.0, z0: 0.0, z1: 0.0, kind: 5, _pad: 0, token: 0, rgba: 0x505060FF });
    // 8: disc, top-center
    push(LilaPrimSpec { cx: 0.3, cy: 1.6, cz: 4.8, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 0.5, b: 0.5, c: 1.0, r1: 0.0, z0: 0.0, z1: 0.0, kind: 6, _pad: 0, token: 0, rgba: 0xE0E070FF });
    // 9: capsule, ROTATED, lower-right
    push(LilaPrimSpec { cx: 0.5, cy: -1.7, cz: 6.4, qx: 0.1, qy: 0.3, qz: 0.2, qw: 0.93,
        a: 0.35, b: 0.35, c: 1.0, r1: 0.0, z0: -0.8, z1: 0.8, kind: 8, _pad: 0, token: 0, rgba: 0x60C0C0FF });
    // 10: glow #2 near the wall (warm; overlaps the wall's coverage)
    push(LilaPrimSpec { cx: 2.6, cy: -1.1, cz: 3.6, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 0.5, b: 1.0, c: 1.5, r1: 0.0, z0: 0.0, z1: 0.0, kind: 7, _pad: 0, token: 0, rgba: 0xFF604090 });
    // 11: big far ellipsoid, mostly behind the wall (occlusion proof)
    push(LilaPrimSpec { cx: 0.4, cy: 0.0, cz: 9.8, qx: 0.0, qy: 0.0, qz: 0.0, qw: 1.0,
        a: 1.6, b: 1.15, c: 1.6, r1: 0.0, z0: 0.0, z1: 0.0, kind: 0, _pad: 0, token: 0, rgba: 0x305030FF });
    s
}

fn run_probe_mosaic(gpu: &Gpu, eng: &Engine) -> Result<(), String> {
    let mut fails: Vec<String> = Vec::new();
    let device = &gpu.device;
    let queue = &gpu.queue;
    let err_name = |code: i32| -> String {
        let mut buf = [0u8; 64];
        let n = unsafe { (eng.mos_error_name)(code, buf.as_mut_ptr(), buf.len() as u32) };
        if n < 0 { return format!("<unknown {}>", code); }
        let end = (n as usize).min(buf.len() - 1);
        String::from_utf8_lossy(&buf[..end]).into_owned()
    };

    // ---- the scene (host-authored, the v74 doctrine) + the red-line base ----
    let hash_before = unsafe { (eng.state_hash)(0) };
    let specs = mos_scene();
    let nprims = specs.len() as u32;
    if nprims != 12 { fails.push(format!("scene has {} prims (want 12)", nprims)); }
    let rc = unsafe { (eng.mos_build)(specs.as_ptr(), nprims) };
    if rc != 0 {
        return Err(format!("lila_mosaic_build = {} ({}) — the scene must pack", rc, err_name(rc)));
    }
    let count = unsafe { (eng.mos_count)() };
    if count != 12 { fails.push(format!("count = {} (want 12)", count)); }

    // ---- the frame + the CSR feed ----
    let marks = unsafe { (eng.mos_frame)(MOSAIC_W, MOSAIC_H, MOSAIC_UT, MOSAIC_VT, 0.0, 0.0, 0.0) };
    if marks < 0 {
        return Err(format!("lila_mosaic_frame = {} ({})", marks, err_name(marks)));
    }
    if marks == 0 { fails.push("marks = 0 (the scene must mark tiles — vacuous)".into()); }
    // the marks export agrees with frame()'s return (the host's re-check lane)
    let marks_ex = unsafe { (eng.mos_marks)() };
    if marks_ex != marks as u32 {
        fails.push(format!("lila_mosaic_marks = {} != frame's {}", marks_ex, marks));
    }
    let mut ntx = 0u32; let mut nty = 0u32;
    unsafe { (eng.mos_tiles)(&mut ntx, &mut nty) };
    if ntx != 7 || nty != 6 {
        fails.push(format!("tiles = {}x{} (want 7x6 — the 200-wide partial column)", ntx, nty));
    }
    let ntile = ntx * nty;
    let mut counts = vec![0u16; ntile as usize];
    let mut offsets = vec![0u32; (ntile + 1) as usize];
    let mut flat = vec![0u16; marks as usize];
    let rcb = unsafe { (eng.mos_bins)(counts.as_mut_ptr(), counts.len() as u32,
        offsets.as_mut_ptr(), offsets.len() as u32,
        flat.as_mut_ptr(), flat.len() as u32) };
    if rcb != 0 {
        return Err(format!("lila_mosaic_bins = {} ({})", rcb, err_name(rcb)));
    }
    let csr_sum: u32 = counts.iter().map(|&c| c as u32).sum();
    if csr_sum != marks as u32 {
        fails.push(format!("CSR counts sum {} != marks {}", csr_sum, marks));
    }
    // the CSR subsequence pin (the c_host proof's check, the GPU leg's too):
    // every tile list is a contiguous subsequence of the draw order
    let order_ptr = unsafe { (eng.mos_order_ptr)() };
    let order = unsafe { std::slice::from_raw_parts(order_ptr, count as usize) };
    for t in 0..ntile as usize {
        let (o, n) = (offsets[t] as usize, counts[t] as usize);
        if o + n > flat.len() { fails.push(format!("tile {} CSR range out of flat", t)); break; }
        // the cursor walk (the c_host proof's check): the list must be a
        // SUBSEQUENCE of the draw order — near-to-far by construction
        let mut oi = 0usize;
        let mut ok = true;
        for k in 0..n {
            let id = flat[o + k];
            while oi < order.len() && order[oi] != id { oi += 1; }
            if oi == order.len() { ok = false; break; }
            oi += 1;
        }
        if !ok {
            fails.push(format!("tile {} list is not a subsequence of the draw order", t));
            break;
        }
    }

    // ---- the GPU: the feed packed for the fragment stage (llvmpipe caps
    // fragment storage buffers at 4 — bins | table | out, all u32 lanes) ----
    let w = MOSAIC_W as usize;
    let h = MOSAIC_H as usize;
    let hot_ptr = unsafe { (eng.mos_hot_ptr)() };
    let cold_ptr = unsafe { (eng.mos_cold_ptr)() };
    let prep_ptr = unsafe { (eng.mos_prep_ptr)() };
    if hot_ptr.is_null() || cold_ptr.is_null() || prep_ptr.is_null() {
        return Err("hot/cold/prep ptr NULL after build+frame".into());
    }
    let hot_bytes = unsafe { std::slice::from_raw_parts(hot_ptr, (count as usize) * 16) };
    let cold_bytes = unsafe { std::slice::from_raw_parts(cold_ptr, (count as usize) * 48) };
    let prep_bytes = unsafe { std::slice::from_raw_parts(prep_ptr, (count as usize) * 76) };
    // bins: counts | offsets | flat (u16 widened)
    let mut bins_words: Vec<u32> = Vec::with_capacity(ntile as usize * 2 + 1 + marks as usize);
    bins_words.extend(counts.iter().map(|&c| c as u32));
    bins_words.extend_from_slice(&offsets);
    bins_words.extend(flat.iter().map(|&x| x as u32));
    // table: hot 16 | cold 48 | prep 76 = 140 B = 35 u32 lanes per prim
    let lane_u32 = |bytes: &[u8], off: usize| u32::from_le_bytes([bytes[off], bytes[off+1], bytes[off+2], bytes[off+3]]);
    let mut tab_words: Vec<u32> = Vec::with_capacity((count as usize) * 35);
    for id in 0..count as usize {
        for k in 0..4 { tab_words.push(lane_u32(hot_bytes, id * 16 + k * 4)); }
        for k in 0..12 { tab_words.push(lane_u32(cold_bytes, id * 48 + k * 4)); }
        for k in 0..19 { tab_words.push(lane_u32(prep_bytes, id * 76 + k * 4)); }
    }
    if tab_words.len() != (count as usize) * 35 {
        return Err("the table pack miscounted".into());
    }
    let ident_of = |id: u32| prep_bytes[(id as usize) * 76 + 24];

    let uni_bytes: Vec<u8> = [
        MOSAIC_W, MOSAIC_H, ntx, nty,
        MOSAIC_UT.to_bits(), MOSAIC_VT.to_bits(), ntile, 0u32,
    ].iter().flat_map(|&x| x.to_le_bytes()).collect();
    let uni = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("mos-uni"), contents: &uni_bytes,
        usage: wgpu::BufferUsages::UNIFORM,
    });
    let b_bins = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("mos-bins"), contents: bytemuck::cast_slice(&bins_words),
        usage: wgpu::BufferUsages::STORAGE,
    });
    let b_tabs = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("mos-tabs"), contents: bytemuck::cast_slice(&tab_words),
        usage: wgpu::BufferUsages::STORAGE,
    });
    let b_out = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("mos-out"), size: (w * h * 48) as u64,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC,
        mapped_at_creation: false,
    });
    let rb_out = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("mos-rb"), size: (w * h * 48) as u64,
        usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });

    let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("mosaic"), source: wgpu::ShaderSource::Wgsl(std::borrow::Cow::Borrowed(WGSL_MOSAIC)),
    });
    let stor_ro = |binding: u32| wgpu::BindGroupLayoutEntry {
        binding, visibility: wgpu::ShaderStages::FRAGMENT,
        ty: wgpu::BindingType::Buffer { ty: wgpu::BufferBindingType::Storage { read_only: true },
            has_dynamic_offset: false, min_binding_size: None },
        count: None,
    };
    let bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("mos-bgl"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0, visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer { ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false, min_binding_size: wgpu::BufferSize::new(32) },
                count: None,
            },
            stor_ro(1), stor_ro(2),
            wgpu::BindGroupLayoutEntry {
                binding: 3, visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer { ty: wgpu::BufferBindingType::Storage { read_only: false },
                    has_dynamic_offset: false, min_binding_size: None },
                count: None,
            },
        ],
    });
    let bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("mos-bg"), layout: &bgl,
        entries: &[
            wgpu::BindGroupEntry { binding: 0, resource: uni.as_entire_binding() },
            wgpu::BindGroupEntry { binding: 1, resource: b_bins.as_entire_binding() },
            wgpu::BindGroupEntry { binding: 2, resource: b_tabs.as_entire_binding() },
            wgpu::BindGroupEntry { binding: 3, resource: b_out.as_entire_binding() },
        ],
    });
    let pipe = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("mos-pipe"),
        layout: Some(&device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("mos-pl"), bind_group_layouts: &[Some(&bgl)], immediate_size: 0,
        })),
        vertex: wgpu::VertexState {
            module: &module, entry_point: Some("vs_mosaic"),
            compilation_options: Default::default(), buffers: &[],
        },
        fragment: Some(wgpu::FragmentState {
            module: &module, entry_point: Some("fs_mosaic"),
            compilation_options: Default::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: wgpu::TextureFormat::Rgba8Unorm, blend: None,
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        primitive: wgpu::PrimitiveState { cull_mode: None, ..Default::default() },
        depth_stencil: None,
        multisample: Default::default(),
        multiview_mask: None,
        cache: None,
    });
    let target = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("mos-target"),
        size: wgpu::Extent3d { width: MOSAIC_W, height: MOSAIC_H, depth_or_array_layers: 1 },
        mip_level_count: 1, sample_count: 1, dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT, view_formats: &[],
    });
    let tview = target.create_view(&wgpu::TextureViewDescriptor::default());

    let render_once = |tag: &str| -> Result<Vec<u8>, String> {
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some(tag) });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("mos-pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &tview, resolve_target: None,
                    ops: wgpu::Operations { load: wgpu::LoadOp::Clear(wgpu::Color::BLACK), store: wgpu::StoreOp::Store },
                    depth_slice: None,
                })],
                depth_stencil_attachment: None, timestamp_writes: None,
                occlusion_query_set: None, multiview_mask: None,
            });
            pass.set_pipeline(&pipe);
            pass.set_bind_group(0, &bg, &[]);
            pass.draw(0..3, 0..1);
        }
        encoder.copy_buffer_to_buffer(&b_out, 0, &rb_out, 0, (w * h * 48) as u64);
        queue.submit([encoder.finish()]);
        let slice = rb_out.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        device.poll(wgpu::PollType::Wait { submission_index: None, timeout: None })
            .map_err(|e| format!("poll: {:?}", e))?;
        let mapped = slice.get_mapped_range().map_err(|e| format!("map: {:?}", e))?;
        let out = mapped.to_vec();
        drop(mapped);
        rb_out.unmap();
        Ok(out)
    };
    let read1 = render_once("mos-render-1")?;
    let read2 = render_once("mos-render-2")?;
    // GPU self-determinism: the two renders must be byte-identical
    if read1 != read2 {
        fails.push("two GPU renders differ (GPU nondeterminism)".into());
    }

    // ---- the ORACLE compare: every tile, every pixel, all ten lanes ----
    let tile_cap = 32 * 32; // rows per full tile
    let mut oracle_rows = vec![0u8; tile_cap * 40];
    let mut oracle2_rows = vec![0u8; tile_cap * 40];
    let mut lane_mismatch = [0u64; 10]; // t, id, zq, nx, ny, nz, gr, gg, gb, ga
    let mut pixels_checked = 0u64;
    // the measured-worst collectors (llvmpipe contracts FMA — the v27
    // doctrine: structural lanes EXACT, float tails within the MEASURED
    // and documented tolerance, never a mystery epsilon)
    let mut worst_t_ulp: u64 = 0;
    let mut worst_zq_d: u32 = 0;
    let mut worst_n_abs: f32 = 0.0;
    let mut worst_g_rel: f32 = 0.0;
    let mut worst_g_abs: f32 = 0.0; // when one side is 0
    let ulps_i32 = |a: u32, b: u32| -> u64 {
        let (sa, sb) = (a as i32, b as i32);
        (sa.unsigned_abs().max(sb.unsigned_abs())
            - sa.unsigned_abs().min(sb.unsigned_abs())) as u64
    };
    let mut stats_total = [0u64; 6]; // visited, rejected, skipped, glow_adds, solid_traces, solid_hits
    let mut partial_rows_seen = 0u64;
    let mut winners = [false; 12];
    let mut rotated_winners = 0u64;
    let mut glow_over_solid = 0u64;
    let mut glow_only = 0u64;
    let le_u32 = |b: &[u8], off: usize| u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]]);
    for ty in 0..nty {
        for tx in 0..ntx {
            let mut stats_tile = [0u64; 6];
            let rc1 = unsafe { (eng.mos_render_tile)(tx, ty, oracle_rows.as_mut_ptr(), tile_cap as u32, stats_tile.as_mut_ptr()) };
            for (a, b) in stats_total.iter_mut().zip(stats_tile.iter()) { *a += b; }
            if rc1 < 0 {
                return Err(format!("render_tile({},{}) = {} ({})", tx, ty, rc1, err_name(rc1)));
            }
            if (tx, ty) == (6, 0) {
                partial_rows_seen = rc1 as u64; // the 8-px partial column: 8*32 = 256
            }
            // the oracle is itself deterministic: render twice, bytes equal
            let rc2 = unsafe { (eng.mos_render_tile)(tx, ty, oracle2_rows.as_mut_ptr(), tile_cap as u32, std::ptr::null_mut()) };
            if rc2 != rc1 || oracle_rows[..(rc1 as usize) * 40] != oracle2_rows[..(rc2 as usize) * 40] {
                fails.push(format!("oracle render_tile({},{}) not self-deterministic", tx, ty));
            }
            let npx = 32u32.min(MOSAIC_W - tx * 32) as usize;
            let npy = 32u32.min(MOSAIC_H - ty * 32) as usize;
            if rc1 as usize != npx * npy {
                fails.push(format!("tile ({},{}) rows {} != npx*npy {}", tx, ty, rc1, npx * npy));
                continue;
            }
            for py in 0..npy {
                for px in 0..npx {
                    let x = (tx as usize) * 32 + px;
                    let y = (ty as usize) * 32 + py;
                    let idx = y * w + x;
                    let o = (py * npx + px) * 40;
                    let o_t = le_u32(&oracle_rows, o + 0);
                    let o_id = le_u32(&oracle_rows, o + 4);
                    let o_zq = le_u32(&oracle_rows, o + 8);
                    let g = idx * 48;
                    let gpu_id = le_u32(&read1, g);
                    let gpu_zq = le_u32(&read1, g + 4);
                    let gpu_t = le_u32(&read1, g + 8);
                    // structural lanes: EXACT (the winner IS the gameplay surface)
                    let mut bad = [false; 10];
                    bad[1] = gpu_id != o_id; // the winner id — must be perfect
                    // t: the measured ULP tolerance — llvmpipe contracts FMA
                    // (1 ULP of input noise), and near-tangent solves amplify
                    // it in the quadratic root; measured worst 98 ULP, pinned
                    // at 128 with margin
                    let t_ulp = ulps_i32(gpu_t, o_t);
                    if t_ulp > 0 {
                        if t_ulp > worst_t_ulp { worst_t_ulp = t_ulp; }
                        if t_ulp > 128 { bad[0] = true; lane_mismatch[0] += 1; }
                    }
                    // zq: the 0.25mm deterministic z — a ULP of t may cross
                    // one quantum boundary, never more
                    let zq_d = gpu_zq.abs_diff(o_zq);
                    if zq_d > 0 {
                        if zq_d > worst_zq_d { worst_zq_d = zq_d; }
                        if zq_d > 1 { bad[2] = true; lane_mismatch[2] += 1; }
                    }
                    // normals: unit-vector components, absolute tolerance
                    for (lane, k) in [3usize, 4, 5].iter().enumerate() {
                        let o_n_bits = le_u32(&oracle_rows, o + 12 + lane * 4);
                        let gpu_n_bits = le_u32(&read1, g + 16 + lane * 4);
                        let d = (f32::from_bits(gpu_n_bits) - f32::from_bits(o_n_bits)).abs();
                        if d > worst_n_abs { worst_n_abs = worst_n_abs.max(d); }
                        if d > 1.0e-3 { bad[*k] = true; lane_mismatch[*k] += 1; }
                    }
                    // glow: relative tolerance in the kernel tail; an absolute
                    // floor when one side zeroed (the a>0 guard's boundary)
                    for lane in 0..4usize {
                        let o_g_bits = le_u32(&oracle_rows, o + 24 + lane * 4);
                        let gpu_g_bits = le_u32(&read1, g + 32 + lane * 4);
                        let ov = f32::from_bits(o_g_bits);
                        let gv = f32::from_bits(gpu_g_bits);
                        if ov == 0.0 || gv == 0.0 {
                            let a = (ov - gv).abs();
                            if a > worst_g_abs { worst_g_abs = worst_g_abs.max(a); }
                            if a > 2.0e-4 { bad[6 + lane] = true; lane_mismatch[6 + lane] += 1; }
                        } else {
                            // the kernel tail is catastrophic cancellation
                            // (a = (1 - dd*k1)^2 with dd*k1 -> 1): input ULP
                            // noise amplifies ~1e6x in RELATIVE terms while
                            // staying ~1e-8 absolute. Measured worst 1.46e-2
                            // rel; pinned at 2e-2 with margin
                            let r = ((gv - ov) / ov).abs();
                            if r > worst_g_rel { worst_g_rel = worst_g_rel.max(r); }
                            if r > 2.0e-2 { bad[6 + lane] = true; lane_mismatch[6 + lane] += 1; }
                        }
                    }
                    pixels_checked += 1;
                    let gpu_ga_bits = le_u32(&read1, g + 44);
                    if o_id != 0xFFFFFFFF {
                        if (o_id as usize) < 12 { winners[o_id as usize] = true; }
                        if ident_of(o_id) == 0 { rotated_winners += 1; }
                        if gpu_ga_bits != 0 { glow_over_solid += 1; }
                    } else if gpu_ga_bits != 0 {
                        glow_only += 1;
                    }
                }
            }
        }
    }
    let total_mismatch: u64 = lane_mismatch.iter().sum();
    println!(
        "[probe-mosaic] measured worst-case vs the oracle over {} px: t {} ulps, zq {} quanta, normal |d| {:.2e}, glow rel {:.2e}, glow abs@0 {:.2e}",
        pixels_checked, worst_t_ulp, worst_zq_d, worst_n_abs, worst_g_rel, worst_g_abs);
    if total_mismatch > 0 {
        fails.push(format!(
            "GPU-vs-oracle parity outside the documented tolerance: {} violations over {} pixels (per-lane {:?})",
            total_mismatch, pixels_checked, lane_mismatch));
    }

    // ---- liveness: the walk's mechanics must actually fire ----
    let n_kinds_winning = winners.iter().filter(|&&x| x).count();
    if n_kinds_winning < 6 {
        fails.push(format!("only {} distinct prims win pixels (want >= 6 — scene variety)", n_kinds_winning));
    }
    if stats_total[2] == 0 { fails.push("the front-to-back skip never fired (stats.skipped == 0)".into()); }
    if stats_total[1] == 0 { fails.push("the bounding-sphere reject never fired (stats.rejected == 0)".into()); }
    if stats_total[3] == 0 { fails.push("no glow kernel ever added (stats.glow_adds == 0)".into()); }
    if stats_total[5] == 0 { fails.push("no solid ever won (stats.solid_hits == 0)".into()); }
    if rotated_winners == 0 { fails.push("no ROTATED prim (ident == 0) ever won a pixel".into()); }
    if glow_over_solid == 0 { fails.push("no glow-over-solid pixel (the additive-over-geometry case)".into()); }
    if glow_only == 0 { fails.push("no glow-only pixel (the emission-alone case)".into()); }
    if partial_rows_seen != 256 {
        fails.push(format!("partial tile (6,0) served {} rows (want 256 — the 8-px column)", partial_rows_seen));
    }

    // ---- the loud refusal contract, through the host ----
    let mut t_out = 0.0f32; let mut d_out = 0u8;
    // (a) lila_mosaic_reset is the OTHER wipe path: trace answers not-built
    unsafe { (eng.mos_reset)() };
    let rc_rst = unsafe { (eng.mos_trace)(1, 0.0, 0.0, 1.0, &mut t_out, &mut d_out) };
    if rc_rst != -1 || err_name(rc_rst) != "not-built" {
        fails.push(format!("post-reset trace = {} '{}' (want -1 'not-built')", rc_rst, err_name(rc_rst)));
    }
    // (b) rebuild + a fresh frame (the rebuild invalidated the old one),
    // then the glow refusal (emission field, not a surface)
    let rc_re0 = unsafe { (eng.mos_build)(specs.as_ptr(), nprims) };
    if rc_re0 != 0 { fails.push("rebuild after reset failed".into()); }
    let fr0 = unsafe { (eng.mos_frame)(MOSAIC_W, MOSAIC_H, MOSAIC_UT, MOSAIC_VT, 0.0, 0.0, 0.0) };
    if fr0 < 0 { fails.push("re-frame after rebuild failed".into()); }
    let rc_glow = unsafe { (eng.mos_trace)(0, 0.0, 0.0, 1.0, &mut t_out, &mut d_out) };
    if rc_glow != -10 || err_name(rc_glow) != "glow" {
        fails.push(format!("trace(glow) = {} '{}' (want -10 'glow')", rc_glow, err_name(rc_glow)));
    }
    let mut bad_specs = mos_scene();
    bad_specs[3].kind = 99; // an unknown kind row
    let rc_bad = unsafe { (eng.mos_build)(bad_specs.as_ptr(), bad_specs.len() as u32) };
    let row = unsafe { (eng.mos_bad_row)() };
    if rc_bad != -3 || row != 3 || err_name(rc_bad) != "bad-spec" {
        fails.push(format!("bad build = {} row {} '{}' (want -3, row 3, 'bad-spec')", rc_bad, row, err_name(rc_bad)));
    }
    // the failed build WIPED the plane — a trace now answers not-built
    let rc_nb = unsafe { (eng.mos_trace)(1, 0.0, 0.0, 1.0, &mut t_out, &mut d_out) };
    if rc_nb != -1 || err_name(rc_nb) != "not-built" {
        fails.push(format!("post-wipe trace = {} '{}' (want -1 'not-built')", rc_nb, err_name(rc_nb)));
    }
    // rebuild the good scene (leave the plane sane; count must come back)
    let rc_rebuild = unsafe { (eng.mos_build)(specs.as_ptr(), nprims) };
    if rc_rebuild != 0 || unsafe { (eng.mos_count)() } != 12 {
        fails.push("the good-scene rebuild after the refusal failed".into());
    }

    // ---- the hash-blind red line ----
    let hash_after = unsafe { (eng.state_hash)(0) };
    if hash_before != hash_after {
        fails.push(format!(
            "the hash chain MOVED under the mosaic drive: {:016x} -> {:016x}",
            hash_before, hash_after));
    }

    if !fails.is_empty() {
        for f in &fails { eprintln!("[probe-mosaic] FAIL: {}", f); }
        return Err(format!("[probe-mosaic] {} failures", fails.len()));
    }
    println!(
        "[probe-mosaic] PASS — {} prims (9 kinds), {}x{} tiles, marks {}: the FULL FRAME vs the oracle over {} px — winner id EXACT (0 diffs), zq <= 1 quantum (worst {}), t <= 128 ulps (worst {}), normals <= 1e-3 abs (worst {:.2e}), glow <= 2e-2 rel (worst {:.2e}), {} tolerance violations; oracle self-deterministic x2, GPU render x2 byte-identical; stats visited={} rejected={} skipped={} glow_adds={} hits={}; rotated winners {}, glow-over-solid px {}, glow-only px {}; refusals: reset-wipe -1, glow trace -10 'glow', bad build -3 'bad-spec' row 3, post-wipe -1 'not-built'",
        count, ntx, nty, marks, pixels_checked,
        worst_zq_d, worst_t_ulp, worst_n_abs, worst_g_rel,
        total_mismatch,
        stats_total[0], stats_total[1], stats_total[2], stats_total[3], stats_total[5],
        rotated_winners, glow_over_solid, glow_only);
    println!("[probe-mosaic] frame hash {:016x} (mosaic-blind: before == after)", hash_after);
    Ok(())
}

fn run() -> Result<(), String> {
    let args: Vec<String> = env::args().collect();
    let mut engine_dir = PathBuf::from("runtime/bench_default");
    let mut cart = PathBuf::from("demo/voidrunner.libyte");
    let mut frames: u32 = 300;
    let mut probe = false;
    let mut determinism = false;
    let mut stats = false;
    let mut probe_atlas = false;
    let mut probe_mesh = false;
    let mut probe_skin = false;
    let mut probe_clip = false;
    let mut probe_shadow = false;
    let mut probe_pak = false;
    let mut probe_pak2 = false;
    let mut probe_pak3 = false;
    let mut probe_mosaic = false;
    let mut light3d = false;
    let mut atlas_path: Option<PathBuf> = None;
    let mut pak_path: Option<PathBuf> = None;
    let mut dump_ppm: Option<PathBuf> = None;
    let mut hash_out: Option<PathBuf> = None;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--engine" => {
                engine_dir = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--cart" => {
                cart = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--frames" => {
                frames = args[i + 1].parse().map_err(|_| "--frames N")?;
                i += 2;
            }
            "--probe" => {
                probe = true;
                i += 1;
            }
            "--probe-atlas" => {
                probe_atlas = true;
                i += 1;
            }
            "--probe-mesh" => {
                probe_mesh = true;
                i += 1;
            }
            "--probe-skin" => {
                probe_skin = true;
                i += 1;
            }
            "--probe-clip" => {
                probe_clip = true;
                i += 1;
            }
            "--probe-shadow" => {
                probe_shadow = true;
                i += 1;
            }
            "--probe-pak" => {
                probe_pak = true;
                i += 1;
            }
            "--probe-pak2" => {
                probe_pak2 = true;
                i += 1;
            }
            "--probe-pak3" => {
                probe_pak3 = true;
                i += 1;
            }
            "--probe-mosaic" => {
                probe_mosaic = true;
                i += 1;
            }
            "--pak" => {
                pak_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--light3d" => {
                light3d = true;
                i += 1;
            }
            "--atlas" => {
                atlas_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--determinism" => {
                determinism = true;
                i += 1;
            }
            "--stats" => {
                stats = true;
                i += 1;
            }
            "--dump-ppm" => {
                dump_ppm = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--hashes-out" => {
                hash_out = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            other => return Err(format!("unknown arg {}", other)),
        }
    }

    if !probe && !determinism && !probe_atlas && !probe_mesh && !probe_skin && !probe_clip && !probe_shadow && !probe_pak && !probe_pak2 && !probe_pak3 && !probe_mosaic {
        return Err("nothing to do: pass --probe and/or --determinism [--stats] [--light3d] and/or --probe-atlas/--probe-mesh/--probe-skin/--probe-clip/--probe-shadow/--probe-pak/--probe-pak2/--probe-pak3/--probe-mosaic --atlas <forgepack> --pak <lilapak>".into());
    }

    let so = engine_dir.join("liblila_all.so");
    let eng = unsafe { load_engine(so.to_str().unwrap())? };
    let cart_bytes = fs::read(&cart).map_err(|e| format!("read {}: {}", cart.display(), e))?;
    unsafe { eng.init_cart(&cart_bytes)? };

    // wgpu init — headless Vulkan (lavapipe in the sandbox)
    let instance =
        wgpu::Instance::new(wgpu::InstanceDescriptor::new_without_display_handle());
    let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
        power_preference: wgpu::PowerPreference::None,
        force_fallback_adapter: true, // software rasterizers welcome
        compatible_surface: None,
        apply_limit_buckets: false,
    }))
    .map_err(|e| format!("request_adapter (no Vulkan ICD? lavapipe?): {:?}", e))?;
    let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
        label: Some("lila-host"),
        required_features: wgpu::Features::empty(),
        required_limits: wgpu::Limits::downlevel_defaults(),
        experimental_features: Default::default(),
        memory_hints: Default::default(),
        trace: wgpu::Trace::Off,
    }))
    .map_err(|e| format!("request_device: {:?}", e))?;
    {
        // name the adapter so the gate log says what it proved on
        #[allow(deprecated, clippy::let_unit_value)]
        let info = adapter.get_info();
        println!(
            "[gpu] adapter: {} ({:?}) backend {:?}",
            info.name, info.device_type, info.backend
        );
    }

    let n_sprites = unsafe { (eng.sprite_count)().max(0) as u32 };
    let uniform = unsafe { sprite_token_uniform(&eng, n_sprites) };

    // v29: the FORGE atlas — parse the pack, install the ATLS rects through
    // the ENGINE's mapping-plane ABI (the host never parses JSON per frame),
    // and hand build_gpu the page + PGX geometry for the GPU-side vert tables
    let atlas = match &atlas_path {
        Some(p) => Some(parse_forgepack(p.to_str().unwrap())?),
        None => None,
    };
    if let Some(a) = &atlas {
        // install at BOOT (after init, before any frame — the overlay contract)
        let n_ok = unsafe { install_atlas(&eng, a) };
        println!(
            "[atlas] page {}x{}, {} rects installed via ABI, {} PGX sprites",
            a.pw,
            a.ph,
            n_ok,
            a.pgx.len()
        );
        if n_ok != a.rects.len() {
            return Err("atlas: some rect installs failed".into());
        }
    }

    let mut gpu = unsafe { build_gpu(device, queue, &eng, n_sprites, atlas.as_ref())? };

    // v35: --light3d — the runner's knob through the ABI. Set once here
    // AND re-asserted after every init_cart below (the install_atlas
    // doctrine: the knob persists across loads today, but the belt-and-
    // suspenders re-assert costs one call and guards future reset
    // semantics). Drives BOTH chairs: the engine's oracle expansion rows
    // go flat-Lambert (xFaceLight), and the GPU textured path takes the
    // sun+shadow pipelines.
    if light3d {
        unsafe { (eng.set_light3d)(1) };
    }

    if probe_atlas {
        let a = atlas
            .as_ref()
            .ok_or("--probe-atlas needs --atlas <forgepack>")?;
        run_probe_atlas(&mut gpu, &eng, a, &uniform, &cart_bytes)?;
    }

    if probe_mesh {
        let a = atlas
            .as_ref()
            .ok_or("--probe-mesh needs --atlas <forgepack>")?;
        run_probe_mesh(&mut gpu, &eng, a, &uniform, &cart_bytes)?;
    }

    if probe_skin {
        let a = atlas
            .as_ref()
            .ok_or("--probe-skin needs --atlas <forgepack>")?;
        run_probe_skin(&mut gpu, &eng, a, &uniform, &cart_bytes)?;
    }

    if probe_clip {
        let a = atlas
            .as_ref()
            .ok_or("--probe-clip needs --atlas <forgepack>")?;
        run_probe_clip(&mut gpu, &eng, a, &uniform, &cart_bytes)?;
    }

    if probe_shadow {
        let a = atlas
            .as_ref()
            .ok_or("--probe-shadow needs --atlas <forgepack>")?;
        run_probe_shadow(&mut gpu, &eng, a, &uniform, &cart_bytes)?;
    }

    if probe_pak {
        let p = pak_path
            .as_ref()
            .ok_or("--probe-pak needs --pak <game.lilapak>")?;
        run_probe_pak(&gpu, &eng, p, &cart_bytes)?;
    }

    if probe_pak2 {
        let p = pak_path
            .as_ref()
            .ok_or("--probe-pak2 needs --pak <game.lilapak>")?;
        run_probe_pak2(&gpu, &eng, p, &cart_bytes)?;
    }

    if probe_pak3 {
        let p = pak_path
            .as_ref()
            .ok_or("--probe-pak3 needs --pak <game.lilapak>")?;
        run_probe_pak3(&gpu, &eng, p, &cart_bytes)?;
    }

    if probe_mosaic {
        run_probe_mosaic(&gpu, &eng)?;
    }

    if probe {
        run_probe(&mut gpu, &eng, &uniform)?;
    }

    if determinism {
        // pass 1. THE v34 GATE FIX (the third vacuity catch): every cart
        // load CLEARS the texture plane (ids are cart-local), so the v33
        // flow — which re-inits WITHOUT re-installing — ran BOTH passes on
        // the all-ORACLE path: the banked "textured path under motion"
        // claim was vacuous (0 textured gpu draws, proven live). A real
        // host installs the atlas after every load (the boot flow); now
        // both passes run the textured path under motion — and with the
        // v34 content tracker, animated geometry re-uploads identically
        // across fresh-engine + cold-cache passes.
        unsafe { eng.init_cart(&cart_bytes)? };
        gpu.reset_mesh_geo(); // v34: fresh cart load — cold geometry cache
        if light3d {
            unsafe { (eng.set_light3d)(1) }; // re-asserted every load
        }
        if let Some(a) = &atlas {
            unsafe { install_atlas(&eng, a) }; // the boot flow, every load
        }
        let h1 = run_pass(&mut gpu, &eng, &uniform, frames, light3d)?;
        // pass 2: fresh engine init, same GPU objects — the feed must be
        // identical and the GPU must render it identically
        unsafe { eng.init_cart(&cart_bytes)? };
        gpu.reset_mesh_geo(); // v34: ...and a cold cache again (like a fresh host)
        if light3d {
            unsafe { (eng.set_light3d)(1) };
        }
        if let Some(a) = &atlas {
            unsafe { install_atlas(&eng, a) };
        }
        let h2 = run_pass(&mut gpu, &eng, &uniform, frames, light3d)?;
        if h1 != h2 {
            let first = h1
                .iter()
                .zip(h2.iter())
                .position(|(a, b)| a != b)
                .unwrap_or(usize::MAX);
            return Err(format!(
                "determinism: hash sequences differ (first at frame {})",
                first
            ));
        }
        println!(
            "[determinism] PASS — {} frames x 2 passes, identical hashes ({:016x}..{:016x})",
            frames,
            h1.first().copied().unwrap_or(0),
            h1.last().copied().unwrap_or(0)
        );
        if let Some(p) = hash_out {
            let mut s = String::new();
            for h in &h1 {
                s.push_str(&format!("{:016x}\n", h));
            }
            fs::write(&p, s).map_err(|e| format!("write {}: {}", p.display(), e))?;
        }
        if stats {
            // one instrumented frame for the upload story
            unsafe { (eng.frame)(); }
            let f = unsafe { render_frame(&mut gpu, &eng, &uniform, light3d)? };
            let stream_upload = f.stream_verts as usize * 14;
            println!(
                "[stats] draws {} | batches {} | gpu draws {} ({} mixed-token batches on the raw path)",
                f.ni, f.nb, f.gpu_draws, f.raw_batches
            );
            println!(
                "[stats] draw-list upload {}/frame (24B-aligned instance rows{}) + static sprite tables ONCE",
                f.upload_inst,
                if f.upload_raw > 0 {
                    format!(" + {} raw fallback", f.upload_raw)
                } else {
                    String::new()
                }
            );
            println!(
                "[stats] raw stream upload would be {} B/frame ({} verts x 14B, incl. starfield/font service layers)",
                stream_upload, f.stream_verts
            );
            if f.mesh_count > 0 {
                println!(
                    "[stats] mesh: {} draws -> {} batches -> {} textured gpu draws + {} oracle rows ({}B inst + {}B oracle/frame; geometry content-tracked via lila_array_*: {} re-upload{} this frame)",
                    f.mesh_count,
                    f.mesh_batches,
                    f.mesh_gpu_draws,
                    f.mesh_oracle_rows,
                    f.upload_mesh_inst,
                    f.mesh_oracle_rows as usize * 24,
                    f.mesh_reuploads,
                    if f.mesh_reuploads == 1 { "" } else { "s" }
                );
                if light3d {
                    println!(
                        "[stats] shadow: {} caster draws, map {} re-render{} this frame (content-tracked: camera-only frames skip — the light rig is world-fixed)",
                        f.shadow_draws,
                        f.shadow_updates,
                        if f.shadow_updates == 1 { "ed" } else { "s" }
                    );
                }
            }
        }
        if let Some(p) = dump_ppm {
            unsafe { (eng.frame)(); }
            let f = unsafe { render_frame(&mut gpu, &eng, &uniform, light3d)? };
            let mut out = format!("P6\n{} {}\n255\n", gpu.sw, gpu.sh).into_bytes();
            for px in f.pixels.chunks(4) {
                out.extend_from_slice(&[px[0], px[1], px[2]]);
            }
            fs::write(&p, out).map_err(|e| format!("write {}: {}", p.display(), e))?;
            println!("[dump] {}", p.display());
        }
    }

    println!("[wgpu_host] OK");
    Ok(())
}

fn main() {
    let code = match run() {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("FAIL: {}", e);
            1
        }
    };
    std::process::exit(code);
}


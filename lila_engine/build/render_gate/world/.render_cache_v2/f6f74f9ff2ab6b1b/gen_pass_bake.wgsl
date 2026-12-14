// gen_pass_bake.wgsl — opt::render v2 synthesis (v83), rule-derived kernel
// AUTO-GENERATED from /workspace/chats/09f994363958fd194c3a4579/lila_engine/build/render_gate/world_struct.lila's ::world/::entities/::lighting blocks — DO NOT EDIT.
// Structural hash f6f74f9ff2ab6b1b: gameplay/level edits reuse this artifact (the <50 ms loop).
// D2 PASS 0: the load-time bake of the static partition — 2048 rows
// (terrain) into the compressed visibility/albedo atlas. Runs at LOAD,
// never per frame: the per-frame graph starts at the first dynamic pass.
@group(0) @binding(0) var<storage, read> src_rows: array<f32>;
@group(0) @binding(1) var<storage, read_write> atlas: array<f32>;

const BAKE_ROWS: u32 = 2048u;
const ATLAS_STRIDE: u32 = 4u; // visibility + albedo rgb (the bake's product)

@compute @workgroup_size(64)
fn bake_main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let row = gid.x;
    if (row >= BAKE_ROWS) { return; }
    // the bake's compression pass: quantize the static row into the atlas
    // (the exact form the traversal kernels read back)
    let v = src_rows[row * 3u + 0u];
    let r = src_rows[row * 3u + 1u];
    let g = src_rows[row * 3u + 2u];
    atlas[row * ATLAS_STRIDE + 0u] = v;
    atlas[row * ATLAS_STRIDE + 1u] = r;
    atlas[row * ATLAS_STRIDE + 2u] = g;
    atlas[row * ATLAS_STRIDE + 3u] = 1.0;
}

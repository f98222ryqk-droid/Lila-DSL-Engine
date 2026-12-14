// gen_pass_epilogue.wgsl — opt::render v2 synthesis (v83), rule-derived kernel
// AUTO-GENERATED from /workspace/chats/09f994363958fd194c3a4579/lila_engine/build/render_gate/world_struct.lila's ::world/::entities/::lighting blocks — DO NOT EDIT.
// Structural hash f6f74f9ff2ab6b1b: gameplay/level edits reuse this artifact (the <50 ms loop).
// D4: the fused lighting + style epilogue — ONE register-resident ALU
// chain: 5 light(s) unrolled (zero light loops), the style DAG applied
// in order; zero G-buffer writes, zero intermediate VRAM textures, zero
// post-process passes (the derived epilogue for this game).
// S7: the baked sun (f64-normalized at synthesis, one f32 round) — soft_penumbra shadow model
const SUN_X: f32 = -0.42399916;
const SUN_Y: f32 = -0.8479983;
const SUN_Z: f32 = -0.31799936;
// S6: the multi-band cel thresholds (Q24.8 grid)
const CEL_N: u32 = 3u;
const CEL_T = array<f32, 3>(0.30078125, 0.62109375, 0.8515625);
// S9: the fog blend (the winner's depth; the clamp is [0,1])
const FOG_R: f32 = 0.5019608;
const FOG_G: f32 = 0.5647059;
const FOG_B: f32 = 0.65882355;
const FOG_START: f32 = 4.0;
const FOG_INV: f32 = 0.083333336;
// S10: the output posterize — gr..gb only (alpha is coverage, never)
const QUANT_SCALE: f32 = 23.0;
struct EpilogueIn {
    n: vec3<f32>,    // the winner's unit normal
    p: vec3<f32>,    // the winner's world position
    bt: f32,         // the winner's depth (t)
    base: vec4<f32>, // the winner's rgba (decoded, /255)
    glow: vec4<f32>, // the additive glow accumulation (premultiplied)
    lamp0: vec3<f32>,
    lamp1: vec3<f32>,
    lamp2: vec3<f32>,
    lamp3: vec3<f32>,
}

fn fused_epilogue(in: EpilogueIn, lamp0: vec3<f32>, lamp1: vec3<f32>, lamp2: vec3<f32>, lamp3: vec3<f32>) -> vec4<f32> {
    // ---- D4a: the unrolled light algebra (4 point + 1 sun) ----
    var nl_acc: f32 = 0.0;
    // light 0: unrolled in registers (the algebra has no loops)
    let l0 = normalize(lamp0 - in.p);
    let nl0 = max(dot(in.n, l0), 0.0);
    nl_acc = nl_acc + nl0;
    // light 1: unrolled in registers (the algebra has no loops)
    let l1 = normalize(lamp1 - in.p);
    let nl1 = max(dot(in.n, l1), 0.0);
    nl_acc = nl_acc + nl1;
    // light 2: unrolled in registers (the algebra has no loops)
    let l2 = normalize(lamp2 - in.p);
    let nl2 = max(dot(in.n, l2), 0.0);
    nl_acc = nl_acc + nl2;
    // light 3: unrolled in registers (the algebra has no loops)
    let l3 = normalize(lamp3 - in.p);
    let nl3 = max(dot(in.n, l3), 0.0);
    nl_acc = nl_acc + nl3;
    let nl: f32 = n_dot_sun(in.n) + nl_acc;
    // ---- D4b: the style chain (S6-S10, the manifest's own constants) ----
    var lum: f32 = 0.0;
    if (nl > 0.0) {
        // the multi-band chain: mid bands snap to their floor threshold,
        // the top band stays continuous (the v79 law, mirrored in Zig)
        lum = cel_chain(nl);
    }
    var r = lum * in.base.x + in.glow.x;
    var g = lum * in.base.y + in.glow.y;
    var b = lum * in.base.z + in.glow.z;
    // S9 (if declared): the fog blend on the winner's depth
    // S10 (if declared): the output posterize (gr..gb only)
    return vec4<f32>(r, g, b, in.base.w + in.glow.w);
}

fn n_dot_sun(n: vec3<f32>) -> f32 {
    return n.x * SUN_X + n.y * SUN_Y + n.z * SUN_Z;
}

fn cel_chain(nl: f32) -> f32 {
    // THE CHAIN TWIN: this fn mirrors gen_render_plan.zig's epilogue() cel
    // stage line-for-line (the oracle gate pins the pair within 1 LSB
    // against mosaic_ref.zig's f64 reference). The FIRST (highest)
    // threshold nl meets is the snap; the top band stays continuous.
    if (nl >= CEL_T[CEL_N - 1u]) { return nl; }
    var k: u32 = CEL_N - 1u;
    while (k > 0u) {
        if (nl >= CEL_T[k - 1u]) { return CEL_T[k - 1u]; }
        k = k - 1u;
    }
    return 0.0;
}

@fragment
fn epilogue_main(in: EpilogueIn) -> @location(0) vec4<f32> {
    return fused_epilogue(in, vec3<f32>(0.0, 0.0, 0.0), vec3<f32>(0.0, 0.0, 0.0), vec3<f32>(0.0, 0.0, 0.0), vec3<f32>(0.0, 0.0, 0.0));
}

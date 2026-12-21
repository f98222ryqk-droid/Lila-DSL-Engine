//! drawlist.zig — MOSAIC'S GPU FEED (v27 draw-list, named v66): captured
//! alongside the vert stream (audit §9.2: "the 14-byte stream stays as the
//! compatibility floor; a draw-list layer is added on top — token-batched
//! instanced quads with transform uniforms and texture handles, built on
//! the counting-sort batched feed that already exists for hosts").
//!
//! WHAT THIS IS
//! ============
//! Every render.drawSprite call emits nv 14-byte TRANSFORMED verts into the
//! hashed image (the oracle stream — v66: consumed by every Mosaic GPU
//! host; the CPU rasterizer that once rasterized it is retired). A host
//! uploading that stream re-uploads transformed
//! geometry at nv*14 bytes per draw and re-draws per vert. The draw-list
//! records the same call ONCE as a 20-byte INSTANCE:
//!
//!   { bx, by: i32 — the quad origin in Q24.8 SCREEN space, camera + shake
//!     already baked in at capture time (see below); scale: i32 Q24.8,
//!     bit-exact with drawSprite's argument; rgba: u32 modulate; sprite:
//!     u16 id; rot: i16 low 16 bits of the angle (sinA/cosA mask &0xFFF —
//!     sign extension cannot reach the masked bits) }
//!
//! A GPU host expands the quad in the vertex shader from the sprite's own
//! vert table (uploaded once per cart via the sprite manifest): the upload
//! drops from nv*14 to 20 bytes per draw and the CPU transform work rides
//! the GPU instead. Instanced draws come pre-grouped: buildBatches()
//! counting-sorts instances by SPRITE into first-appearance batches — the
//! same proven pattern as hostopt.zig's token feed — so a frame of N
//! sprite draws costs (#distinct sprites) instanced draws, not N.
//!
//! WHY THE RECORD CAN REPRODUCE THE STREAM BIT-EXACTLY
//! ===================================================
//! drawSprite computes, per vert:
//!     sx = ((x +% rx) >> 8) -% cam.x +% so.dx        (rx = rotated offset)
//! This module bakes c = cam.x -% so.dx (px) into the record at capture:
//!     bx = x -% (c << 8)      =>  expansion: sx = ((bx +% rx) >> 8)
//! For floor-shifts, floor((v - 256c)/256) == floor(v/256) - c holds for
//! ALL signs, so bx is lossless for any camera; even when (c<<8) wraps
//! i32, the wrapped difference is congruent mod 2^24 after the shift —
//! and appendVert keeps only the LOW 16 BITS of sx, which the mod-2^24
//! residue cannot touch. Camera and shake are read at CAPTURE time, so a
//! mid-frame camera() change between draws is handled per-instance, the
//! way the stream itself handles it. (A GPU shader computing in float
//! will not match the oracle's pixel BITS at absurd ranges — that is the
//! documented §9.1 doctrine: content equality, not pixel identity.)
//!
//! DETERMINISM CONTRACT (pinned by test_v27drawlist)
//! =================================================
//! The list lives in Zig statics OUTSIDE c.mem — the hash chain never
//! touches it, snapshots never carry it, rollback never replays it for
//! its own sake (resimmed frames refill it as a side effect, exactly the
//! way they refill the stream region). Because the capture sites are
//! render.drawSprite itself — interpreter AND both AOT backends call the
//! same engine function — the list is identical across every execution
//! tier by construction. The suite proves the strong form: for every
//! instance, an INDEPENDENT re-implementation of the transform here
//! (expandInstance) reproduces the oracle stream bytes it was captured
//! against. If render.zig's math and this file's math ever drift, that
//! test fails — the two implementations are the differential.
//!
//! FAILURE CONTRACT
//! ================
//! Budgets are the same discipline as the stream's: a draw that would
//! exceed the vert budget is NOT captured (the instance would claim a
//! draw the oracle dropped), a capture beyond MAX_INSTANCES is dropped
//! and counted. If lila_drawlist_dropped_frame() > 0 the list is NOT a
//! complete representation of the frame's sprite draws — the host MUST
//! fall back to the raw stream for that frame (mirrors the
//! lila_stream_batches fallback contract).

const std = @import("std");
const c = @import("core.zig");
const softshadow = @import("softshadow.zig"); // E2: the true mesh bound helper

/// One captured draw call. 20 bytes, extern-C layout.
pub const Instance = extern struct {
    bx: i32, // Q24.8 screen-space quad origin X (camera+shake baked)
    by: i32, // Q24.8 screen-space quad origin Y
    scale: i32, // Q24.8, bit-exact with drawSprite's argument
    rgba: u32, // color modulate (per-vert vrgba * this, per channel >>8)
    sprite: u16, // sprite table index
    rot: i16, // low 16 bits of the 12-bit angle (brads, 4096 = 360)
};

comptime {
    if (@sizeOf(Instance) != 20) @compileError("Instance must be 20 bytes (ABI-stable: lila.h promises LILA_INSTANCE_STRIDE=20)");
}

/// One instanced batch: instances [first, first+count) of the sorted array
/// all draw this sprite. Batches appear in FIRST-APPEARANCE (painter)
/// order; instances within a batch keep stream (stable) order. The token
/// is the sprite's first vert's token — the shader/blend picker; a sprite
/// whose verts carry mixed tokens is documented as stream-authoritative
/// (hosts that care fall back; FORGE-built sprites are uniform).
pub const IBatch = extern struct {
    sprite: u16,
    token: u16,
    first: u32,
    count: u32,
};

comptime {
    if (@sizeOf(IBatch) != 12) @compileError("IBatch must be 12 bytes (ABI-stable)");
}

// ---------------- capture state (all OUTSIDE c.mem) ----------------

var instances: [c.MAX_INSTANCES]Instance = undefined;
var n_instances: u32 = 0;
/// counting sort target (stable within sprite)
var sorted: [c.MAX_INSTANCES]Instance = undefined;
var batches: [c.MAX_SPRITES]IBatch = undefined;
var n_batches: u32 = 0;
var cached_frame: u32 = 0xFFFFFFFF;
var batches_valid: bool = false;

/// per-frame drop count — nonzero means "list incomplete: fall back to
/// the raw stream for this frame" (the host MUST honor this)
pub var dropped_frame: u32 = 0;
/// lifetime diagnostic (NOT snapshotted — the list is a render feed, not
/// timeline state; stream_drop_total lives in Scalars, this deliberately
/// does not)
pub var dropped_total: u32 = 0;

/// token histogram for the counting sort (sprite id space, direct index)
var spr_counts: [c.MAX_SPRITES]u32 = undefined;
/// per-sprite write cursor into `sorted`, valid only during the sort pass
var spr_cursor: [c.MAX_SPRITES]u32 = undefined;

// ---------------- lifecycle ----------------

/// Slice 13a: 2D lights, recorded outside c.mem. 16 * 20 = 320 bytes.
pub const Light2D = extern struct { x: i32, y: i32, radius: i32, intensity: i32, rgba: u32 };
var lights2d: [16]Light2D = undefined;
var n_lights2d: u32 = 0;
pub fn addLight2D(x: i32, y: i32, radius: i32, intensity: i32, rgba: u32) void {
    if (comptime !@import("engine_config.zig").LIGHTS_2D) return;
    if (n_lights2d >= 16) return;
    lights2d[n_lights2d] = .{ .x = x, .y = y, .radius = radius, .intensity = intensity, .rgba = rgba };
    n_lights2d += 1;
}
/// Integer 2D light law in Q12: att = intensity_q8 * 4096 / max(256, round(dist^2*256)).
/// Out of radius (dist^2 >= radius^2) gives zero, so the pixel is unchanged.
pub fn applyLight2D(px: i32, py: i32, rgba: u32) u32 {
    if (comptime !@import("engine_config.zig").LIGHTS_2D) return rgba;
    if (n_lights2d == 0) return rgba;
    const px8: i64 = (@as(i64, px) << 8) + 128;
    const py8: i64 = (@as(i64, py) << 8) + 128;
    var tr: i64 = 0; var tg: i64 = 0; var tb: i64 = 0;
    var i: u32 = 0;
    while (i < n_lights2d) : (i += 1) {
        const L = lights2d[i];
        const dx: i64 = px8 - @as(i64, L.x);
        const dy: i64 = py8 - @as(i64, L.y);
        const r2: i64 = dx * dx + dy * dy;
        const rr: i64 = @as(i64, L.radius) * @as(i64, L.radius);
        if (r2 >= rr) continue;
        const denom_q8: i64 = @max(256, (r2 + 128) >> 8);
        const inten: i64 = @max(0, @as(i64, L.intensity));
        const att_q12: i64 = @divTrunc(inten * 4096, denom_q8);
        tr += (@as(i64, (L.rgba >> 24) & 0xFF) * att_q12) >> 12;
        tg += (@as(i64, (L.rgba >> 16) & 0xFF) * att_q12) >> 12;
        tb += (@as(i64, (L.rgba >> 8) & 0xFF) * att_q12) >> 12;
    }
    const sr: i64 = (rgba >> 24) & 0xFF;
    const sg: i64 = (rgba >> 16) & 0xFF;
    const sb: i64 = (rgba >> 8) & 0xFF;
    const nr: u32 = @intCast(@min(255, sr + ((sr * @min(tr, 255)) >> 8)));
    const ng: u32 = @intCast(@min(255, sg + ((sg * @min(tg, 255)) >> 8)));
    const nb: u32 = @intCast(@min(255, sb + ((sb * @min(tb, 255)) >> 8)));
    return (nr << 24) | (ng << 16) | (nb << 8) | (rgba & 0xFF);
}

/// Per-frame reset — called by render.streamReset (frame start, init,
/// hot-swap). The batch cache dies with the frame. v32: the mesh list is
/// a per-frame sibling of the sprite list — same reset, same doctrine.
pub fn reset() void {
    n_lights2d = 0;
    n_instances = 0;
    dropped_frame = 0;
    n_batches = 0;
    batches_valid = false;
    cached_frame = 0xFFFFFFFF;
    meshReset();
}

/// Timetravel hook (Snapshot.restore): the pre-restore draws of a
/// partially-built frame are not part of the restored timeline. The next
/// frame() calls reset() anyway; this closes the window where a host
/// could read post-restore garbage between restore and the next frame.
pub fn invalidate() void {
    reset();
}

// ---------------- capture ----------------

/// Called by render.drawSprite AFTER it verified the whole draw fits the
/// vert budget (streamCount + nv <= MAX_VERTS) and nv > 0. bx/by arrive
/// pre-baked; scale/rgba are the draw call's own arguments, bit-exact.
/// Returns true if captured. On overflow the caller has ALREADY emitted
/// the verts (the stream is the oracle and stays complete); the miss is
/// counted and the host falls back to the stream for the frame.
pub fn append(bx: i32, by: i32, scale: i32, rgba: u32, sprite: u16, rot: i32) bool {
    if (sprite >= c.MAX_SPRITES or n_instances >= c.MAX_INSTANCES) {
        // the sprite bound is guaranteed by the drawSprite/loader chain
        // (three layers); this is the cheap fourth that keeps the array
        // index unconditionally safe for any future caller.
        dropped_frame +%= 1;
        dropped_total +%= 1;
        return false;
    }
    instances[n_instances] = .{
        .bx = bx,
        .by = by,
        .scale = scale,
        .rgba = rgba,
        .sprite = sprite,
        .rot = @truncate(rot),
    };
    n_instances += 1;
    return true;
}

// ---------------- batching (host request path) ----------------

fn spriteFirstVertToken(spr: u16) u16 {
    const base = c.ADDR_SPRITES + @as(u32, spr) * c.SPRITE_STRIDE;
    return c.rd16(base + 2 + 12);
}

fn ensureBatches() void {
    const f = c.rd32(c.ADDR_FRAME);
    if (batches_valid and cached_frame == f) return;
    cached_frame = f;
    batches_valid = true;
    n_batches = 0;
    const n = n_instances;
    if (n == 0) return;

    @memset(&spr_counts, 0);
    // pass 1: histogram + first-appearance batch order (painter's order
    // across batches; stable sort preserves it within)
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const spr = instances[i].sprite;
        spr_counts[spr] += 1;
        if (spr_counts[spr] == 1) {
            batches[n_batches] = .{
                .sprite = spr,
                .token = spriteFirstVertToken(spr),
                .first = 0,
                .count = 0,
            };
            n_batches += 1;
        }
    }
    // pass 2: assign each batch its slice of the sorted array
    var off: u32 = 0;
    var b: u32 = 0;
    while (b < n_batches) : (b += 1) {
        const spr = batches[b].sprite;
        batches[b].first = off;
        batches[b].count = spr_counts[spr];
        spr_cursor[spr] = off;
        off += spr_counts[spr];
    }
    // pass 3: stable scatter
    i = 0;
    while (i < n) : (i += 1) {
        const inst = instances[i];
        sorted[spr_cursor[inst.sprite]] = inst;
        spr_cursor[inst.sprite] += 1;
    }
}

/// Host read path: the raw capture in DRAW ORDER (what the content test
/// matches against the stream). Reading this does NOT trigger the sort.
pub fn count() u32 {
    return n_instances;
}

pub fn rawPtr() [*]const Instance {
    return &instances;
}

pub fn batchCount() u32 {
    ensureBatches();
    return n_batches;
}

pub fn batchPtr() [*]const IBatch {
    ensureBatches();
    return &batches;
}

pub fn sortedPtr() [*]const Instance {
    ensureBatches();
    return &sorted;
}

// ---------------- the expansion oracle ----------------
//
// An INDEPENDENT re-implementation of render.drawSprite's transform —
// same Q24.8 algebra, same truncation-to-stream-bytes packing, written
// from scratch so test_v27drawlist can prove the 20-byte record is a
// lossless encoding of the nv*14 stream bytes it was captured against.
// render.zig does NOT import this path to emit verts (the stream pipeline
// is untouched — goldens carry zero risk); agreement between the two is
// enforced by the suite, and any semantic change to either side must
// answer to it.

inline fn mul256(a: i32, b: i32) i32 {
    return @intCast((@as(i64, a) * @as(i64, b)) >> 8);
}

inline fn chanMul(x: u32, y: u32) u32 {
    return @min((x * y) >> 8, 255);
}

inline fn modColor(va: u32, ca: u32) u32 {
    return (chanMul((va >> 24) & 0xFF, (ca >> 24) & 0xFF) << 24) |
        (chanMul((va >> 16) & 0xFF, (ca >> 16) & 0xFF) << 16) |
        (chanMul((va >> 8) & 0xFF, (ca >> 8) & 0xFF) << 8) |
        chanMul(va & 0xFF, ca & 0xFF);
}

/// Pack one vert exactly the way render.appendVert does (little-endian
/// words, i32 screen coords truncated to their low 16 bits — the stream
/// keeps no more than that, and mod-2^24 wrap residue cannot reach those
/// bits).
inline fn packVert(dst: []u8, sx: i32, sy: i32, u: u32, v: u32, rgba: u32, tok: u32) void {
    std.mem.writeInt(u16, dst[0..2], @truncate(@as(u32, @bitCast(sx))), .little);
    std.mem.writeInt(u16, dst[2..4], @truncate(@as(u32, @bitCast(sy))), .little);
    std.mem.writeInt(u16, dst[4..6], @truncate(u), .little);
    std.mem.writeInt(u16, dst[6..8], @truncate(v), .little);
    std.mem.writeInt(u32, dst[8..12], rgba, .little);
    std.mem.writeInt(u16, dst[12..14], @truncate(tok), .little);
}

/// Expand instance `idx` into `dst` as nv packed 14-byte stream verts.
/// Returns bytes written (nv*14), or 0 if the instance/sprite is invalid
/// or `cap` is too small. This is the CPU-side oracle expansion — hosts
/// use it to verify their GPU path (the GPU does the same algebra in
/// float per §9.1's content-equality doctrine; this one answers in bits).
pub fn expandInstance(idx: u32, dst: []u8) usize {
    if (idx >= n_instances) return 0;
    const inst = instances[idx];
    if (inst.sprite >= c.n_sprites) return 0; // defensive: capture-time bound re-checked
    const base = c.ADDR_SPRITES + @as(u32, inst.sprite) * c.SPRITE_STRIDE;
    const nv: u32 = c.rd16(base);
    if (nv > c.MAX_SPR_VERTS) return 0;
    if (dst.len < nv * 14) return 0;

    const rot: i32 = inst.rot; // sign-extended; sinA/cosA mask &0xFFF
    const s = c.sinA(rot);
    const co = c.cosA(rot);
    var i: u32 = 0;
    while (i < nv) : (i += 1) {
        const vd = base + 2 + i * 14;
        const px: i32 = @as(i16, @bitCast(c.rd16(vd)));
        const py: i32 = @as(i16, @bitCast(c.rd16(vd + 2)));
        const u: u32 = c.rd16(vd + 4);
        const v: u32 = c.rd16(vd + 6);
        const vrgba = c.rd32(vd + 8);
        const tok: u32 = c.rd16(vd + 12);
        const pxq = px *% 256;
        const pyq = py *% 256;
        var rx = mul256(co, pxq) -% mul256(s, pyq);
        var ry = mul256(s, pxq) +% mul256(co, pyq);
        rx = mul256(rx, inst.scale);
        ry = mul256(ry, inst.scale);
        const sx = ((inst.bx +% rx) >> 8);
        const sy = ((inst.by +% ry) >> 8);
        packVert(dst[i * 14 ..][0..14], sx, sy, u, v, modColor(vrgba, inst.rgba), tok);
    }
    return nv * 14;
}

// ===========================================================================
// v32: the TEXTURED MESH instance feed
// ===========================================================================
// draw3dit (render3d) captures ONE record per call — the model transform,
// the texture id, the three array ids, and the CAMERA STATE AT DRAW TIME
// (a mid-frame camera3() change between mesh draws is handled per-instance,
// the same way the sprite record bakes camera+shake per capture). The GPU
// host expands triangles from ITS OWN uploaded copy of the mesh geometry
// (verts/uv/idx read once per cart via the array ABI) and samples the
// atlas page through the texture's rect — the v27/v29 doctrine exactly:
// the engine stores the mapping and the feed; the host owns the pixels.
//
// DETERMINISM CONTRACT (mirrors the sprite list, pinned by the suite):
// the mesh list lives in Zig statics OUTSIDE c.mem — never hashed, never
// snapshotted; resimmed frames refill it as a side effect. The capture is
// taken ONLY when the draw emitted stream bytes and nothing was dropped:
// a record claims a draw the oracle can reproduce, never more.
//
// THE EXPANSION ORACLE: expandMeshInstance re-implements the ENTIRE
// draw3dit pipeline (transform -> project -> cull -> near-clip with UV
// interpolation -> stable depth sort -> wire/lit/unlit emit) from scratch,
// reading the record + the LIVE arrays — same-frame exact (the arrays
// are game-writable; expand immediately after the frame, the way the
// content test and every host does). If render3d's math and this file's
// math ever drift, the suite differential fails. The shade spec constants
// (depth-cue curve, sun/ambient/fog colors) are re-declared here ON
// PURPOSE: a change on one side without the other shows up as a
// differential failure — the two implementations are the pin.
// ===========================================================================

/// One captured textured-mesh draw call. 48 bytes, extern-C layout.
pub const MeshInstance = extern struct {
    v_arr: u16, // vertex-buffer array id (3 cells per unique vertex)
    uv_arr: u16, // uv-buffer array id (2 cells per unique vertex)
    i_arr: u16, // index-buffer array id (1 cell per triangle corner)
    tex: u16, // texture id — the sprite-domain atlas rect (v29 texmap)
    mx: i32, // model translate X (Q24.8, bit-exact with the call)
    my: i32,
    mz: i32,
    yaw: i16, // low 16 bits of the 12-bit-model angle (sinA/cosA mask &0xFFF)
    _pad: u16 = 0,
    rgba: u32, // color modulate (alpha 0 = wireframe, same as draw3di)
    camx: i32, // camera position at draw time (Q24.8 — baked per capture)
    camy: i32,
    camz: i32,
    camyaw: i32, // full i32: games can write any ang register garbage
    campitch: i32,
};

comptime {
    if (@sizeOf(MeshInstance) != 48) @compileError("MeshInstance must be 48 bytes (ABI-stable: lila.h promises LILA_MESH_INSTANCE_STRIDE=48)");
}

/// One mesh batch: instances [first, first+count) of the sorted array all
/// draw the same (verts, uvs, idx, tex) geometry — bind once, draw count.
pub const MBatch = extern struct {
    key: u32, // (v_arr<<24)|(uv_arr<<16)|(i_arr<<8)|tex
    first: u32,
    count: u32,
};

comptime {
    if (@sizeOf(MBatch) != 12) @compileError("MBatch must be 12 bytes (ABI-stable)");
}

/// distinct (mesh, texture) keys per frame the sorted feed can carry. A
/// frame with MORE distinct keys reports batchCount 0 (with count > 0)
/// and the host falls back to raw draw order — the same honest fallback
/// shape as dropped_frame.
pub const MESH_BATCH_CAP: u32 = 1024;
/// open-addressing key table: 2x capacity, linear probe, 0xFFFFFFFF empty.
const MKEY_EMPTY: u32 = 0xFFFFFFFF;
const MKEY_SLOTS: u32 = MESH_BATCH_CAP * 2;

// ---------------- capture state (all OUTSIDE c.mem) ----------------
var mesh_instances: [c.MAX_INSTANCES]MeshInstance = undefined;
var n_mesh_instances: u32 = 0;
var mesh_sorted: [c.MAX_INSTANCES]MeshInstance = undefined;
var m_batches: [MESH_BATCH_CAP]MBatch = undefined;
var n_m_batches: u32 = 0;
var m_batches_valid: bool = false;
var m_cached_frame: u32 = 0xFFFFFFFF;
var mesh_batches_overflow: bool = false;
/// key -> batch index (+1; 0 = unseen). Insertion order = first appearance.
var mkey_slot: [MKEY_SLOTS]u32 = undefined; // slot holds key
var mkey_batch: [MKEY_SLOTS]u32 = undefined; // slot holds batch index
var mkey_cursor: [MESH_BATCH_CAP]u32 = undefined; // per-batch write cursor
/// per-frame capture misses (budget overflow / mid-draw stream drop):
/// nonzero means the mesh list is NOT a complete representation — the
/// host MUST fall back to the raw stream for the frame.
/// When true, the UNTEXTURED draw3d path also captures its instance (model
/// position + yaw + colour) into the mesh list. turbo_rush's Mosaic boot
/// turns this on: its whole world is draw3d calls, and the mesh list is the
/// scene. OFF by default, so every other cart's list is unchanged.
pub var capture_plain: bool = false;
pub var mesh_dropped_frame: u32 = 0;
pub var mesh_dropped_total: u32 = 0;

fn meshKey(v: u16, uv: u16, i: u16, tex: u16) u32 {
    return (@as(u32, v) << 24) | (@as(u32, uv) << 16) | (@as(u32, i) << 8) | tex;
}

/// capture site — called by render3d.draw3dit AFTER the draw emitted
/// stream bytes with zero drops. Camera is read HERE (the same register
/// values the pipeline used — no frame code runs between).
pub fn appendMesh(
    v_arr: u16,
    uv_arr: u16,
    i_arr: u16,
    tex: u16,
    mx: i32,
    my: i32,
    mz: i32,
    yaw: i32,
    rgba: u32,
) bool {
    if (n_mesh_instances >= c.MAX_INSTANCES) {
        mesh_dropped_frame += 1;
        mesh_dropped_total += 1;
        return false;
    }
    mesh_instances[n_mesh_instances] = .{
        .v_arr = v_arr,
        .uv_arr = uv_arr,
        .i_arr = i_arr,
        .tex = tex,
        .mx = mx,
        .my = my,
        .mz = mz,
        .yaw = @truncate(yaw),
        .rgba = rgba,
        .camx = @bitCast(c.rd32(c.ADDR_CAM3_X)),
        .camy = @bitCast(c.rd32(c.ADDR_CAM3_Y)),
        .camz = @bitCast(c.rd32(c.ADDR_CAM3_Z)),
        .camyaw = @bitCast(c.rd32(c.ADDR_CAM3_YAW)),
        .campitch = @bitCast(c.rd32(c.ADDR_CAM3_PITCH)),
    };
    n_mesh_instances += 1;
    return true;
}

/// mid-draw stream truncation: the draw is NOT captured (the record would
/// claim stream bytes the oracle dropped) — counted, host falls back.
pub fn missMesh() void {
    mesh_dropped_frame += 1;
    mesh_dropped_total += 1;
}

fn meshReset() void {
    n_mesh_instances = 0;
    mesh_dropped_frame = 0;
    n_m_batches = 0;
    m_batches_valid = false;
    m_cached_frame = 0xFFFFFFFF;
    mesh_batches_overflow = false;
}

// ---------------- mesh batching (host request path) ----------------

fn ensureMeshBatches() void {
    const f = c.rd32(c.ADDR_FRAME);
    if (m_batches_valid and m_cached_frame == f) return;
    m_cached_frame = f;
    m_batches_valid = true;
    n_m_batches = 0;
    mesh_batches_overflow = false;
    const n = n_mesh_instances;
    if (n == 0) return;
    @memset(&mkey_slot, MKEY_EMPTY);
    var overflow = false;
    // pass 1: first-appearance batch creation via the key table
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const mi = mesh_instances[i];
        const key = meshKey(mi.v_arr, mi.uv_arr, mi.i_arr, mi.tex);
        var slot: u32 = (key *% 2654435761) & (MKEY_SLOTS - 1);
        var found: ?u32 = null;
        while (true) {
            if (mkey_slot[slot] == MKEY_EMPTY) break; // unseen key
            if (mkey_slot[slot] == key) {
                found = mkey_batch[slot];
                break;
            }
            slot = (slot + 1) & (MKEY_SLOTS - 1);
        }
        if (found == null) {
            if (n_m_batches >= MESH_BATCH_CAP) {
                overflow = true;
                break;
            }
            m_batches[n_m_batches] = .{ .key = key, .first = 0, .count = 0 };
            mkey_slot[slot] = key;
            mkey_batch[slot] = n_m_batches;
            m_batches[n_m_batches].count = 0; // histogram below
            found = n_m_batches;
            n_m_batches += 1;
        }
    }
    if (overflow) {
        // MORE distinct meshes than the sorted feed carries: report NO
        // batches (batchCount 0 with count > 0) — the host falls back to
        // raw draw order, the same shape as the sprite fallback contract.
        n_m_batches = 0;
        mesh_batches_overflow = true;
        return;
    }
    // pass 2: histogram per batch (key lookup is now always a hit)
    i = 0;
    while (i < n) : (i += 1) {
        const mi = mesh_instances[i];
        const key = meshKey(mi.v_arr, mi.uv_arr, mi.i_arr, mi.tex);
        var slot: u32 = (key *% 2654435761) & (MKEY_SLOTS - 1);
        while (mkey_slot[slot] != key) slot = (slot + 1) & (MKEY_SLOTS - 1);
        m_batches[mkey_batch[slot]].count += 1;
    }
    // pass 3: assign sorted slices + cursors
    var off: u32 = 0;
    var b: u32 = 0;
    while (b < n_m_batches) : (b += 1) {
        m_batches[b].first = off;
        mkey_cursor[b] = off;
        off += m_batches[b].count;
    }
    // pass 4: stable scatter (first-appearance order across batches,
    // capture order within — the sprite sort's exact discipline)
    i = 0;
    while (i < n) : (i += 1) {
        const mi = mesh_instances[i];
        const key = meshKey(mi.v_arr, mi.uv_arr, mi.i_arr, mi.tex);
        var slot: u32 = (key *% 2654435761) & (MKEY_SLOTS - 1);
        while (mkey_slot[slot] != key) slot = (slot + 1) & (MKEY_SLOTS - 1);
        const bi = mkey_batch[slot];
        mesh_sorted[mkey_cursor[bi]] = mi;
        mkey_cursor[bi] += 1;
    }
}

pub fn meshCount() u32 {
    return n_mesh_instances;
}

/// E2: the true world-space AABB of one captured mesh instance, from its own
/// vertex array (3 Q24.8 cells per vertex) and its yaw/translation. The
/// extents are the yaw-rotated local AABB's world extents (exact for yaw 0,
/// conservative otherwise); the radius is the half-diagonal. The sabotage
/// lever forces the old 1.1 car-body clamp so the gate can prove the fix.
pub const MeshBound = struct {
    cx: i32,
    cy: i32,
    cz: i32,
    hx: i32,
    hy: i32,
    hz: i32,
    r: f32,
};

pub fn meshBound(idx: u32) ?MeshBound {
    if (idx >= n_mesh_instances) return null;
    const mi = mesh_instances[idx];
    const v_aid: u32 = mi.v_arr;
    if (v_aid >= c.n_arrs or c.arr_ent[v_aid] != 0xFF) return null;
    var nv: u32 = c.arr_cap[v_aid] / 3;
    if (nv > X_MAX3D_VERTS) nv = X_MAX3D_VERTS;
    if (nv < 3) return null;
    var cells: [X_MAX3D_VERTS * 3]i32 = undefined;
    const base = c.arr_base[v_aid];
    var i: u32 = 0;
    while (i < nv * 3) : (i += 1) cells[i] = @bitCast(c.rd32(base + i * 4));
    const b = softshadow.meshBoundQ24(cells[0 .. nv * 3]) orelse return null;
    if (softshadow.sabotage_mesh_radius) {
        softshadow.landed_mesh_radius = true;
        const one_one: i32 = 281; // 1.1 * 256, the old clamp
        return .{ .cx = b.cx, .cy = b.cy, .cz = b.cz, .hx = one_one, .hy = one_one, .hz = one_one, .r = 1.1 };
    }
    const msy = c.sinA(@as(i32, mi.yaw));
    const mcy = c.cosA(@as(i32, mi.yaw));
    const asa: i64 = @intCast(@abs(@as(i64, msy)));
    const aca: i64 = @intCast(@abs(@as(i64, mcy)));
    const hx: i64 = (aca * @as(i64, b.hx) + asa * @as(i64, b.hy)) >> 8;
    const hy: i64 = (asa * @as(i64, b.hx) + aca * @as(i64, b.hy)) >> 8;
    const hz: i64 = b.hz;
    const cx: i32 = mi.mx +% mul256(b.cx, mcy) -% mul256(b.cy, msy);
    const cy_depth: i32 = mi.my +% mul256(b.cx, msy) +% mul256(b.cy, mcy);
    const cz_height: i32 = mi.mz +% b.cz;
    // draw3d is Z-UP (local z = height, local y = depth); the analytic
    // Mosaic plane is Y-UP (y = height, z = depth). Swap the two here so the
    // mesh's visible box and its shadow row agree with the drawq ground.
    const hxf: f32 = @as(f32, @floatFromInt(hx)) / 256.0;
    const hyf: f32 = @as(f32, @floatFromInt(hy)) / 256.0;
    const hzf: f32 = @as(f32, @floatFromInt(hz)) / 256.0;
    return .{
        .cx = cx,
        .cy = cz_height,
        .cz = cy_depth,
        .hx = @intCast(hx),
        .hy = @intCast(hz),
        .hz = @intCast(hy),
        .r = @sqrt(hxf * hxf + hyf * hyf + hzf * hzf),
    };
}

pub fn meshRawPtr() [*]const MeshInstance {
    return &mesh_instances;
}

pub fn meshBatchCount() u32 {
    ensureMeshBatches();
    return n_m_batches;
}

pub fn meshBatchesPtr() [*]const MBatch {
    ensureMeshBatches();
    return &m_batches;
}

pub fn meshSortedPtr() [*]const MeshInstance {
    ensureMeshBatches();
    return &mesh_sorted;
}

pub fn meshDroppedFrame() u32 {
    return mesh_dropped_frame;
}

// ---------------- the mesh expansion oracle ----------------
//
// An INDEPENDENT re-implementation of render3d.draw3dit's whole pipeline
// for ONE captured record — written from scratch so the suite can prove
// the 48-byte record (+ the live arrays) is a lossless encoding of the
// stream bytes the draw emitted. render3d does NOT call into this path;
// agreement between the two is enforced by the test_v32 suite. The shade
// spec constants are re-declared here on purpose (see the header comment):
// drift on either side fails the differential.

// depth-cue spec (render3d's pub curve, re-declared to make drift visible)
const X_DEPTH_NEAR: i64 = 256; // 1 world unit (Q24.8)
const X_DEPTH_REF: i64 = 400;
const X_SHADE_FLOOR: u32 = 96;
const X_DS_K: i64 = X_DEPTH_REF * X_DEPTH_REF * 256 * 256;
const X_DS_SPAN: i64 = 256 - @as(i64, X_SHADE_FLOOR);
// sun + ambient spec
const X_SUN_X: i64 = -207;
const X_SUN_Y: i64 = 124;
const X_SUN_Z: i64 = 84;
const X_SUN_R: u32 = 140;
const X_SUN_G: u32 = 114;
const X_SUN_B: u32 = 60;
const X_AMB_R: u32 = 116;
const X_AMB_G: u32 = 106;
const X_AMB_B: u32 = 102;
// fog spec
const X_FOG_R: u32 = 247;
const X_FOG_G: u32 = 172;
const X_FOG_B: u32 = 104;
const X_FOG_MAX: u32 = 220;
const X_FOG_REF: i64 = 600;
const X_FOG_K: i64 = X_FOG_REF * X_FOG_REF * 256 * 256;
const X_MAX3D_VERTS: u32 = 768;

fn xShade(rgba: u32, depth: i32) u32 {
    var e: i64 = @as(i64, depth) - X_DEPTH_NEAR;
    if (e < 0) e = 0;
    const e2 = e * e;
    const fall: u32 = @intCast(@divTrunc(X_DS_SPAN * X_DS_K, X_DS_K + e2));
    const shade: u32 = X_SHADE_FLOOR + fall;
    const cm = struct {
        fn f(x: u32, y: u32) u32 {
            return @min((x * y) >> 8, 255);
        }
    }.f;
    return (cm((rgba >> 24) & 0xFF, shade) << 24) |
        (cm((rgba >> 16) & 0xFF, shade) << 16) |
        (cm((rgba >> 8) & 0xFF, shade) << 8) |
        (rgba & 0xFF);
}

fn xFogW(depth: i32) u32 {
    var e: i64 = @as(i64, depth) - X_DEPTH_NEAR;
    if (e < 0) e = 0;
    const e2 = e * e;
    return @intCast(@divTrunc(X_FOG_MAX * e2, X_FOG_K + e2));
}

fn xFogChan(base: u32, fog: u32, w: u32) u32 {
    return (base * (256 - w) + fog * w + 128) >> 8;
}

fn xFaceLight(ax: i32, ay: i32, az: i32, bx: i32, by: i32, bz: i32, cx_: i32, cy_: i32, cz_: i32, msy: i32, mcy: i32) [3]u32 {
    const ux: i64 = @as(i64, bx) - ax;
    const uy: i64 = @as(i64, by) - ay;
    const uz: i64 = @as(i64, bz) - az;
    const vx: i64 = @as(i64, cx_) - ax;
    const vy: i64 = @as(i64, cy_) - ay;
    const vz: i64 = @as(i64, cz_) - az;
    var nx: i64 = uy * vz - uz * vy;
    var ny: i64 = uz * vx - ux * vz;
    var nz: i64 = ux * vy - uy * vx;
    const m: u64 = @intCast(@max(@max(@abs(nx), @abs(ny)), @abs(nz)));
    if (m == 0) return .{ X_AMB_R, X_AMB_G, X_AMB_B };
    if (m > (1 << 20)) {
        const bl: u32 = 64 - @as(u32, @clz(m));
        const shift: u6 = @intCast(bl - 21);
        nx >>= shift;
        ny >>= shift;
        nz >>= shift;
    }
    const wnx: i32 = mul256(@as(i32, @intCast(nx)), mcy) - mul256(@as(i32, @intCast(ny)), msy);
    const wny: i32 = mul256(@as(i32, @intCast(nx)), msy) + mul256(@as(i32, @intCast(ny)), mcy);
    const wnz: i32 = @intCast(nz);
    const dot: i64 = @as(i64, wnx) * X_SUN_X + @as(i64, wny) * X_SUN_Y + @as(i64, wnz) * X_SUN_Z;
    const n2: u64 = @as(u64, @intCast(@as(i64, wnx) * wnx)) +
        @as(u64, @intCast(@as(i64, wny) * wny)) +
        @as(u64, @intCast(@as(i64, wnz) * wnz));
    const norm: u32 = c.isqrt64(n2);
    if (norm == 0) return .{ X_AMB_R, X_AMB_G, X_AMB_B };
    var ndl: i64 = @divTrunc(dot, @as(i64, norm));
    if (ndl < 0) ndl = 0;
    if (ndl > 256) ndl = 256;
    const l: u32 = @intCast(ndl);
    return .{
        @min(X_AMB_R + ((X_SUN_R * l) >> 8), 256),
        @min(X_AMB_G + ((X_SUN_G * l) >> 8), 256),
        @min(X_AMB_B + ((X_SUN_B * l) >> 8), 256),
    };
}

fn xTok3d(fwd: i32) u32 {
    if (!c.zbuf3d) return 0;
    var d: u32 = @intCast((fwd >> 5) + 1);
    if (d > 4095) d = 4095;
    return 0x8 | (d << 4);
}

fn xClampRange(v: i32) i32 {
    return @min(@max(v, -32000), 32000);
}

/// Pack one stream vert exactly the way render.appendVert does.
inline fn xPackVert(dst: []u8, sx: i32, sy: i32, u: u32, v: u32, rgba: u32, tok: u32) void {
    std.mem.writeInt(u16, dst[0..2], @truncate(@as(u32, @bitCast(sx))), .little);
    std.mem.writeInt(u16, dst[2..4], @truncate(@as(u32, @bitCast(sy))), .little);
    std.mem.writeInt(u16, dst[4..6], @truncate(u), .little);
    std.mem.writeInt(u16, dst[6..8], @truncate(v), .little);
    std.mem.writeInt(u32, dst[8..12], rgba, .little);
    std.mem.writeInt(u16, dst[12..14], @truncate(tok), .little);
}

/// Expand mesh instance `idx` into `dst` as the draw's packed 14-byte
/// stream verts, in the draw's own emit order. Returns bytes written, or
/// 0 when the instance/arrays are invalid or `cap` is too small. Callers
/// allocate for the worst case: 256 tris x 18 wire verts x 14B = 64512B.
/// Same-frame exact: the arrays are read LIVE (see the header contract).
pub fn expandMeshInstance(idx: u32, dst: []u8) usize {
    if (idx >= n_mesh_instances) return 0;
    const mi = mesh_instances[idx];
    const v_aid: u32 = mi.v_arr;
    const u_aid: u32 = mi.uv_arr;
    const i_aid: u32 = mi.i_arr;
    if (v_aid >= c.n_arrs or i_aid >= c.n_arrs or u_aid >= c.n_arrs) return 0;
    if (c.arr_ent[v_aid] != 0xFF or c.arr_ent[i_aid] != 0xFF or c.arr_ent[u_aid] != 0xFF) return 0;

    // operand clamps — identical to draw3diImpl's order and floors
    var nv: u32 = X_MAX3D_VERTS;
    const max_by_cells: u32 = c.arr_cap[v_aid] / 3;
    if (nv > max_by_cells) nv = max_by_cells;
    const max_by_uv: u32 = c.arr_cap[u_aid] / 2;
    if (nv > max_by_uv) nv = max_by_uv;
    if (nv < 3) return 0;
    var ni: u32 = c.arr_cap[i_aid];
    ni -= ni % 3;
    if (ni < 3) return 0;

    const msy = c.sinA(mi.yaw);
    const mcy = c.cosA(mi.yaw);
    const vsy = c.sinA(mi.camyaw);
    const vcy = c.cosA(mi.camyaw);
    const spit = c.sinA(mi.campitch);
    const cpit = c.cosA(mi.campitch);
    const half_w: i32 = @intCast((c.game_w / 2) << 8);
    const half_h: i32 = @intCast((c.game_h / 2) << 8);
    const vbase = c.arr_base[v_aid];
    const uvbase = c.arr_base[u_aid];
    const ibase = c.arr_base[i_aid];
    const rgba = mi.rgba;
    const wire = (rgba & 0xFF) == 0;

    // worst-case budget check up front: wire = 18 verts/tri, fill = 3
    const per_tri: usize = if (wire) 18 * 14 else 6 * 14;
    const worst: usize = @as(usize, ni / 3) * per_tri + 14;
    if (dst.len < worst) return 0;

    // per-unique-vertex transform + project (+ UV fetch, masked 0..65535)
    var xs: [X_MAX3D_VERTS]i32 = undefined;
    var ys: [X_MAX3D_VERTS]i32 = undefined;
    var fw: [X_MAX3D_VERTS]i32 = undefined;
    var ru: [X_MAX3D_VERTS][2]i32 = undefined;
    var uu: [X_MAX3D_VERTS]u16 = undefined;
    var vv: [X_MAX3D_VERTS]u16 = undefined;
    var vi: u32 = 0;
    while (vi < nv) : (vi += 1) {
        const lx: i32 = @bitCast(c.rd32(vbase + vi * 12));
        const ly: i32 = @bitCast(c.rd32(vbase + vi * 12 + 4));
        const lz: i32 = @bitCast(c.rd32(vbase + vi * 12 + 8));
        uu[vi] = @truncate(@as(u32, @bitCast(c.rd32(uvbase + vi * 8))));
        vv[vi] = @truncate(@as(u32, @bitCast(c.rd32(uvbase + vi * 8 + 4))));
        const wx = mul256(lx, mcy) -% mul256(ly, msy) +% mi.mx;
        const wy = mul256(lx, msy) +% mul256(ly, mcy) +% mi.my;
        const wz = lz +% mi.mz;
        const dx = wx -% mi.camx;
        const dy = wy -% mi.camy;
        const dz = wz -% mi.camz;
        const right = mul256(dx, vcy) -% mul256(dy, vsy);
        const fwd0 = mul256(dx, vsy) +% mul256(dy, vcy);
        const fwd = mul256(fwd0, cpit) +% mul256(dz, spit);
        const up = mul256(dz, cpit) -% mul256(fwd0, spit);
        fw[vi] = fwd;
        ru[vi][0] = right;
        ru[vi][1] = up;
        if (fwd < c.PROJ_NEAR) {
            xs[vi] = 0;
            ys[vi] = 0;
        } else {
            const sxf = half_w +% c.divF(mul256(right, half_w), fwd);
            const syf = half_h -% c.divF(mul256(up, half_w), fwd);
            xs[vi] = sxf >> 8;
            ys[vi] = syf >> 8;
        }
    }

    // per-tri cull + clip + depth keys (corners carried for the emit)
    const NT: u32 = X_MAX3D_VERTS / 3;
    var td: [NT]i32 = undefined;
    var to: [NT]u16 = undefined;
    var tc: [NT]u8 = undefined;
    var cx: [NT][4]i32 = undefined;
    var cy: [NT][4]i32 = undefined;
    var cf: [NT][4]i32 = undefined;
    var cu: [NT][4]u16 = undefined;
    var cv: [NT][4]u16 = undefined;
    var n_tris: u32 = 0;
    var t: u32 = 0;
    while (t < ni) : (t += 3) {
        const v0: u32 = @bitCast(c.rd32(ibase + t * 4));
        const v1: u32 = @bitCast(c.rd32(ibase + (t + 1) * 4));
        const v2: u32 = @bitCast(c.rd32(ibase + (t + 2) * 4));
        if (v0 >= nv or v1 >= nv or v2 >= nv) continue;
        const f0 = fw[v0];
        const f1 = fw[v1];
        const f2 = fw[v2];
        const all_front = f0 >= c.PROJ_NEAR and f1 >= c.PROJ_NEAR and f2 >= c.PROJ_NEAR;
        const any_front = f0 >= c.PROJ_NEAR or f1 >= c.PROJ_NEAR or f2 >= c.PROJ_NEAR;
        if (!any_front) continue;
        tc[n_tris] = 0;
        if (all_front) {
            const area = @as(i64, xs[v1] - xs[v0]) * @as(i64, ys[v2] - ys[v0]) -
                @as(i64, xs[v2] - xs[v0]) * @as(i64, ys[v1] - ys[v0]);
            if (area >= 0) continue;
            td[n_tris] = @intCast(@divTrunc(@as(i64, f0) + f1 + f2, 3));
        } else {
            // near-plane clip — the SAME walk (crossing + kept per edge),
            // with UVs interpolated on the crossing t16
            const NEAR = c.PROJ_NEAR;
            const fr = [3]i32{ ru[v0][0], ru[v1][0], ru[v2][0] };
            const fu = [3]i32{ ru[v0][1], ru[v1][1], ru[v2][1] };
            const ff = [3]i32{ f0, f1, f2 };
            const uvi = [3]i32{ uu[v0], uu[v1], uu[v2] };
            const vvi = [3]i32{ vv[v0], vv[v1], vv[v2] };
            var orr: [4]i32 = undefined;
            var ou: [4]i32 = undefined;
            var of: [4]i32 = undefined;
            var oc: [4]i32 = undefined;
            var od: [4]i32 = undefined;
            var n: u32 = 0;
            var ii: u32 = 0;
            while (ii < 3) : (ii += 1) {
                const j: u32 = (ii + 1) % 3;
                const a_in = ff[ii] >= NEAR;
                const b_in = ff[j] >= NEAR;
                if (a_in != b_in) {
                    const num: i64 = @as(i64, NEAR) - @as(i64, ff[ii]);
                    const den: i64 = @as(i64, ff[j]) - @as(i64, ff[ii]);
                    const t16: i64 = @divTrunc(num << 16, den);
                    orr[n] = @truncate(@as(i64, fr[ii]) + (((@as(i64, fr[j]) - @as(i64, fr[ii])) * t16) >> 16));
                    ou[n] = @truncate(@as(i64, fu[ii]) + (((@as(i64, fu[j]) - @as(i64, fu[ii])) * t16) >> 16));
                    oc[n] = @truncate(@as(i64, uvi[ii]) + (((@as(i64, uvi[j]) - @as(i64, uvi[ii])) * t16) >> 16));
                    od[n] = @truncate(@as(i64, vvi[ii]) + (((@as(i64, vvi[j]) - @as(i64, vvi[ii])) * t16) >> 16));
                    of[n] = NEAR;
                    n += 1;
                }
                if (b_in) {
                    orr[n] = fr[j];
                    ou[n] = fu[j];
                    oc[n] = uvi[j];
                    od[n] = vvi[j];
                    of[n] = ff[j];
                    n += 1;
                }
            }
            if (n < 3) continue;
            ii = 0;
            while (ii < n) : (ii += 1) {
                const sxf = half_w +% c.divF(mul256(orr[ii], half_w), of[ii]);
                const syf = half_h -% c.divF(mul256(ou[ii], half_w), of[ii]);
                cx[n_tris][ii] = xClampRange(sxf >> 8);
                cy[n_tris][ii] = xClampRange(syf >> 8);
                cf[n_tris][ii] = of[ii];
                cu[n_tris][ii] = @truncate(@as(u32, @bitCast(oc[ii])));
                cv[n_tris][ii] = @truncate(@as(u32, @bitCast(od[ii])));
            }
            tc[n_tris] = @intCast(n);
            const area = @as(i64, cx[n_tris][1] - cx[n_tris][0]) * @as(i64, cy[n_tris][2] - cy[n_tris][0]) -
                @as(i64, cx[n_tris][2] - cx[n_tris][0]) * @as(i64, cy[n_tris][1] - cy[n_tris][0]);
            if (area >= 0) continue;
            var dm: i64 = 0;
            var ci: u32 = 0;
            while (ci < n) : (ci += 1) dm += cf[n_tris][ci];
            td[n_tris] = @intCast(@divTrunc(dm, @as(i64, n)));
        }
        to[n_tris] = @intCast(t);
        n_tris += 1;
    }

    // painter's sort (far first, stable insertion — same shape as the impl)
    var i: u32 = 1;
    while (i < n_tris) : (i += 1) {
        const d = td[i];
        const o = to[i];
        var j: u32 = i;
        while (j > 0 and td[j - 1] < d) : (j -= 1) {
            td[j] = td[j - 1];
            to[j] = to[j - 1];
        }
        td[j] = d;
        to[j] = o;
    }

    // emit — wire / lit+fog / flat, all with the record's UV vocabulary
    var out: usize = 0;
    var k: u32 = 0;
    while (k < n_tris) : (k += 1) {
        const t0 = to[k];
        const v0: u32 = @bitCast(c.rd32(ibase + t0 * 4));
        const v1: u32 = @bitCast(c.rd32(ibase + (t0 + 1) * 4));
        const v2: u32 = @bitCast(c.rd32(ibase + (t0 + 2) * 4));
        const ztok = xTok3d(td[k]);
        // per-corner (or per-vertex) emit data
        var px: [3]i32 = undefined;
        var py: [3]i32 = undefined;
        var pu: [3]u32 = undefined;
        var pv: [3]u32 = undefined;
        var pf: [3]i32 = undefined;
        if (tc[k] != 0) {
            // near-clipped fan: slice (0,1,2), plus (0,2,3) when cn==4 —
            // the impl's exact split (emitClipTriI calls)
            const ns: u32 = if (tc[k] == 4) 2 else 1;
            var s: u32 = 0;
            while (s < ns) : (s += 1) {
                const cr = if (s == 0) [3]u32{ 0, 1, 2 } else [3]u32{ 0, 2, 3 };
                var q: u32 = 0;
                while (q < 3) : (q += 1) {
                    px[q] = cx[k][cr[q]];
                    py[q] = cy[k][cr[q]];
                    pu[q] = cu[k][cr[q]];
                    pv[q] = cv[k][cr[q]];
                    pf[q] = cf[k][cr[q]];
                }
                xEmitTri(dst, &out, px, py, pu, pv, pf, rgba, td[k], msy, mcy, vbase, v0, v1, v2, ztok, wire);
            }
            continue;
        }
        px[0] = xs[v0];
        py[0] = ys[v0];
        pu[0] = uu[v0];
        pv[0] = vv[v0];
        pf[0] = fw[v0];
        px[1] = xs[v1];
        py[1] = ys[v1];
        pu[1] = uu[v1];
        pv[1] = vv[v1];
        pf[1] = fw[v1];
        px[2] = xs[v2];
        py[2] = ys[v2];
        pu[2] = uu[v2];
        pv[2] = vv[v2];
        pf[2] = fw[v2];
        xEmitTri(dst, &out, px, py, pu, pv, pf, rgba, td[k], msy, mcy, vbase, v0, v1, v2, ztok, wire);
    }
    return out;
}

/// One tri's emit — the wire/lit/flat split, byte-identical to the impl's.
fn xEmitTri(
    dst: []u8,
    out: *usize,
    px: [3]i32,
    py: [3]i32,
    pu: [3]u32,
    pv: [3]u32,
    pf: [3]i32,
    rgba: u32,
    depth: i32,
    msy: i32,
    mcy: i32,
    vbase: u32,
    v0: u32,
    v1: u32,
    v2: u32,
    ztok: u32,
    wire: bool,
) void {
    const x0 = px[0];
    const y0 = py[0];
    const x1 = px[1];
    const y1 = py[1];
    const x2 = px[2];
    const y2 = py[2];
    if (wire) {
        xEdgeBand(dst, out, x0, y0, x1, y1, rgba, ztok);
        xEdgeBand(dst, out, x1, y1, x2, y2, rgba, ztok);
        xEdgeBand(dst, out, x2, y2, x0, y0, rgba, ztok);
    } else if (c.light3d or c.fog3d) {
        const lt: [3]u32 = if (c.light3d) xFaceLight(
            @bitCast(c.rd32(vbase + v0 * 12)),
            @bitCast(c.rd32(vbase + v0 * 12 + 4)),
            @bitCast(c.rd32(vbase + v0 * 12 + 8)),
            @bitCast(c.rd32(vbase + v1 * 12)),
            @bitCast(c.rd32(vbase + v1 * 12 + 4)),
            @bitCast(c.rd32(vbase + v1 * 12 + 8)),
            @bitCast(c.rd32(vbase + v2 * 12)),
            @bitCast(c.rd32(vbase + v2 * 12 + 4)),
            @bitCast(c.rd32(vbase + v2 * 12 + 8)),
            msy,
            mcy,
        ) else .{ 256, 256, 256 };
        const al = rgba & 0xFF;
        const br: u32 = @min(((rgba >> 24) & 0xFF) * lt[0] >> 8, 255);
        const bg: u32 = @min(((rgba >> 16) & 0xFF) * lt[1] >> 8, 255);
        const bb: u32 = @min(((rgba >> 8) & 0xFF) * lt[2] >> 8, 255);
        if (c.fog3d) {
            const w0 = xFogW(pf[0]);
            const w1 = xFogW(pf[1]);
            const w2 = xFogW(pf[2]);
            xPackVert(dst[out.*..][0..14], x0, y0, pu[0], pv[0], (xFogChan(br, X_FOG_R, w0) << 24) | (xFogChan(bg, X_FOG_G, w0) << 16) | (xFogChan(bb, X_FOG_B, w0) << 8) | al, ztok);
            out.* += 14;
            xPackVert(dst[out.*..][0..14], x1, y1, pu[1], pv[1], (xFogChan(br, X_FOG_R, w1) << 24) | (xFogChan(bg, X_FOG_G, w1) << 16) | (xFogChan(bb, X_FOG_B, w1) << 8) | al, ztok);
            out.* += 14;
            xPackVert(dst[out.*..][0..14], x2, y2, pu[2], pv[2], (xFogChan(br, X_FOG_R, w2) << 24) | (xFogChan(bg, X_FOG_G, w2) << 16) | (xFogChan(bb, X_FOG_B, w2) << 8) | al, ztok);
            out.* += 14;
        } else {
            const col = (br << 24) | (bg << 16) | (bb << 8) | al;
            xPackVert(dst[out.*..][0..14], x0, y0, pu[0], pv[0], col, ztok);
            out.* += 14;
            xPackVert(dst[out.*..][0..14], x1, y1, pu[1], pv[1], col, ztok);
            out.* += 14;
            xPackVert(dst[out.*..][0..14], x2, y2, pu[2], pv[2], col, ztok);
            out.* += 14;
        }
    } else {
        const col = xShade(rgba, depth);
        xPackVert(dst[out.*..][0..14], x0, y0, pu[0], pv[0], col, ztok);
        out.* += 14;
        xPackVert(dst[out.*..][0..14], x1, y1, pu[1], pv[1], col, ztok);
        out.* += 14;
        xPackVert(dst[out.*..][0..14], x2, y2, pu[2], pv[2], col, ztok);
        out.* += 14;
    }
}

/// One wireframe edge as a thin quad (the impl's edgeBand, mirrored):
/// extrude 1px along the dominant-axis perpendicular, 6 verts, u=v=0
/// (wire bands carry no texture vocabulary — documented + suite-pinned).
fn xEdgeBand(dst: []u8, out: *usize, x0: i32, y0: i32, x1: i32, y1: i32, rgba: u32, tok: u32) void {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const ox: i32 = if (@abs(dx) > @abs(dy)) 0 else 1;
    const oy: i32 = if (@abs(dx) > @abs(dy)) 1 else 0;
    const col = (rgba & 0xFFFFFF00) | 0xFF;
    const pts = [6][2]i32{
        .{ x0, y0 }, .{ x1, y1 }, .{ x1 + ox, y1 + oy },
        .{ x0, y0 }, .{ x1 + ox, y1 + oy }, .{ x0 + ox, y0 + oy },
    };
    inline for (pts) |pt| {
        xPackVert(dst[out.*..][0..14], pt[0], pt[1], 0, 0, col, tok);
        out.* += 14;
    }
}

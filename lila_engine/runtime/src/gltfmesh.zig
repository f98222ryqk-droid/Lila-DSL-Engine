//! Slice 10/11: runtime side of the baked `.lilamesh` mesh table.
//! Loads node and primitive data into a small static snapshot for the
//! Slice 11 triangle mesh draw path, and writes the Slice 10 load state.
const std = @import("std");
const c = @import("core.zig");

pub const MAX_NODES: usize = 32;
pub const STATE_WORDS: usize = 32;
pub const MAX_MESH_PRIMS: usize = 4;
pub const MAX_V: usize = 192;
pub const MAX_I: usize = 384;

pub const MeshPrim = struct {
    mesh: i32 = -1,
    material: i32 = 0,
    vc: usize = 0,
    ic: usize = 0,
    pos: [MAX_V][3]f32 = undefined,
    nrm: [MAX_V][3]f32 = undefined,
    idx: [MAX_I]u32 = undefined,
};

pub var prims: [MAX_MESH_PRIMS]MeshPrim = [_]MeshPrim{.{}} ** MAX_MESH_PRIMS;
pub var n_prims_cached: usize = 0;

var loaded: bool = false;
var data_arr: i32 = -1;
var state_arr: i32 = -1;

inline fn arrAddr(id: i32, idx: i32) u32 {
    const aid: u32 = @as(u32, @bitCast(id)) & 0xFF;
    return c.arr_base[aid] + c.arrIndex(aid, idx) * 4;
}
inline fn rdF(id: i32, idx: i32) f32 { return @bitCast(c.rd32(arrAddr(id, idx))); }
inline fn stF(idx: usize, v: f32) void { c.wr32(arrAddr(state_arr, @intCast(idx)), @bitCast(v)); }

pub fn reset() void {
    loaded = false;
    data_arr = -1;
    state_arr = -1;
    n_prims_cached = 0;
}

pub fn load(darr: i32, sarr: i32) i32 {
    const did: u32 = @as(u32, @bitCast(darr)) & 0xFF;
    const sid: u32 = @as(u32, @bitCast(sarr)) & 0xFF;
    if (did >= c.n_arrs or sid >= c.n_arrs) return -1;
    if (c.arr_ent[did] != 0xFF or c.arr_ent[sid] != 0xFF) return -1;
    data_arr = darr;
    state_arr = sarr;
    var p: i32 = 0;
    const n_nodes: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    const n_meshes: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    const n_prims: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    const n_tris: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    const n_mats: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    const n_images: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    const n_bones: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    const n_clips: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    var i: usize = 0;
    while (i < STATE_WORDS) : (i += 1) stF(i, 0.0);
    stF(0, @floatFromInt(n_nodes)); stF(1, @floatFromInt(n_meshes));
    stF(2, @floatFromInt(n_prims)); stF(3, @floatFromInt(n_tris));
    stF(10, @floatFromInt(n_mats)); stF(11, @floatFromInt(n_images));
    stF(12, @floatFromInt(n_bones)); stF(13, @floatFromInt(n_clips));

    var par: [MAX_NODES]i32 = [_]i32{0} ** MAX_NODES;
    var mesh: [MAX_NODES]i32 = [_]i32{-1} ** MAX_NODES;
    var world: [MAX_NODES][16]f32 = [_][16]f32{.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }} ** MAX_NODES;
    const nn: usize = if (n_nodes < 0) 0 else @min(@as(usize, @intCast(n_nodes)), MAX_NODES);
    var ni: usize = 0;
    while (ni < nn) : (ni += 1) {
        par[ni] = @intFromFloat(rdF(darr, p)); p += 1;
        mesh[ni] = @intFromFloat(rdF(darr, p)); p += 1;
        var k: usize = 0;
        while (k < 16) : (k += 1) { world[ni][k] = rdF(darr, p); p += 1; }
    }
    var skip: usize = nn;
    while (skip < @as(usize, @intCast(if (n_nodes > 0) n_nodes else 0))) : (skip += 1) p += 18;

    n_prims_cached = 0;
    var pi: i32 = 0;
    const np_i: i32 = if (n_prims > 0) n_prims else 0;
    while (pi < np_i) : (pi += 1) {
        const pm: i32 = @intFromFloat(rdF(darr, p)); p += 1;
        const mat: i32 = @intFromFloat(rdF(darr, p)); p += 1;
        const vc_i: i32 = @intFromFloat(rdF(darr, p)); p += 1;
        const ic_i: i32 = @intFromFloat(rdF(darr, p)); p += 1;
        const vc: usize = if (vc_i > 0) @intCast(vc_i) else 0;
        const ic: usize = if (ic_i > 0) @intCast(ic_i) else 0;
        var cache: ?*MeshPrim = null;
        if (n_prims_cached < MAX_MESH_PRIMS and vc <= MAX_V and ic <= MAX_I) {
            cache = &prims[n_prims_cached];
            cache.?.* = .{ .mesh = pm, .material = mat, .vc = vc, .ic = ic };
            n_prims_cached += 1;
        }
        var v: usize = 0;
        while (v < vc) : (v += 1) {
            const x = rdF(darr, p); p += 1;
            const y = rdF(darr, p); p += 1;
            const z = rdF(darr, p); p += 1;
            if (cache) |cp| cp.pos[v] = .{ x, y, z };
            if (pi == 0 and v == 0) {
                stF(4, x); stF(5, y); stF(6, z);
                // Slice 10: transform through the first node referencing this mesh.
                var chosen: usize = MAX_NODES;
                var nj: usize = 0;
                while (nj < nn) : (nj += 1) { if (mesh[nj] == pm) { chosen = nj; break; } }
                var tx = x; var ty = y; var tz = z;
                if (chosen < MAX_NODES) {
                    const w = world[chosen];
                    tx = w[0] * x + w[4] * y + w[8] * z + w[12];
                    ty = w[1] * x + w[5] * y + w[9] * z + w[13];
                    tz = w[2] * x + w[6] * y + w[10] * z + w[14];
                    stF(14, @floatFromInt(chosen));
                }
                stF(7, tx); stF(8, ty); stF(9, tz);
            }
        }
        v = 0;
        while (v < vc) : (v += 1) {
            const x = rdF(darr, p); p += 1;
            const y = rdF(darr, p); p += 1;
            const z = rdF(darr, p); p += 1;
            if (cache) |cp| cp.nrm[v] = .{ x, y, z };
        }
        p += @intCast(vc * 2 + vc * 4 + vc * 4);
        var ii: usize = 0;
        while (ii < ic) : (ii += 1) {
            const ix: i32 = @intFromFloat(rdF(darr, p)); p += 1;
            if (cache) |cp| cp.idx[ii] = if (ix < 0) 0 else @intCast(ix);
        }
    }
    loaded = true;
    return 0;
}

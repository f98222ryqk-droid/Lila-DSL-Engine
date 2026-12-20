//! Slice 10: runtime load of a baked `.lilamesh` mesh table.
//! Full mesh drawing belongs to Slice 11; this module loads the node table and
//! primitive data, bakes the first primitive's first vertex through its node
//! world transform into hashed `__gltf_state` in `c.mem`, and returns 0.

const std = @import("std");
const c = @import("core.zig");

pub const MAX_NODES: usize = 32;
pub const STATE_WORDS: usize = 32;

var loaded: bool = false;
var data_arr: i32 = -1;
var state_arr: i32 = -1;

inline fn arrAddr(id: i32, idx: i32) u32 {
    const aid: u32 = @as(u32, @bitCast(id)) & 0xFF;
    return c.arr_base[aid] + c.arrIndex(aid, idx) * 4;
}
inline fn rdF(id: i32, idx: i32) f32 {
    return @bitCast(c.rd32(arrAddr(id, idx)));
}
inline fn stF(idx: usize, v: f32) void {
    c.wr32(arrAddr(state_arr, @intCast(idx)), @bitCast(v));
}

pub fn reset() void {
    loaded = false;
    data_arr = -1;
    state_arr = -1;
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
    stF(0, @floatFromInt(n_nodes));
    stF(1, @floatFromInt(n_meshes));
    stF(2, @floatFromInt(n_prims));
    stF(3, @floatFromInt(n_tris));
    stF(10, @floatFromInt(n_mats));
    stF(11, @floatFromInt(n_images));
    stF(12, @floatFromInt(n_bones));
    stF(13, @floatFromInt(n_clips));

    var par: [MAX_NODES]i32 = [_]i32{0} ** MAX_NODES;
    var mesh: [MAX_NODES]i32 = [_]i32{-1} ** MAX_NODES;
    var world: [MAX_NODES][16]f32 = [_][16]f32{.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }} ** MAX_NODES;
    const nn: usize = if (n_nodes < 0) 0 else @min(@as(usize, @intCast(n_nodes)), MAX_NODES);
    i = 0;
    while (i < nn) : (i += 1) {
        par[i] = @intFromFloat(rdF(darr, p)); p += 1;
        mesh[i] = @intFromFloat(rdF(darr, p)); p += 1;
        var k: usize = 0;
        while (k < 16) : (k += 1) {
            world[i][k] = rdF(darr, p); p += 1;
        }
    }
    // skip remaining node records beyond MAX_NODES if any
    var skip: usize = nn;
    while (skip < @as(usize, @intCast(if (n_nodes > 0) n_nodes else 0))) : (skip += 1) {
        p += 18;
    }
    if (n_prims > 0) {
        const prim_mesh: i32 = @intFromFloat(rdF(darr, p)); p += 1;
        _ = @as(i32, @intFromFloat(rdF(darr, p))); p += 1; // material
        const vc: i32 = @intFromFloat(rdF(darr, p)); p += 1;
        _ = @as(i32, @intFromFloat(rdF(darr, p))); p += 1; // index count
        if (vc > 0) {
            const ox = rdF(darr, p); p += 1;
            const oy = rdF(darr, p); p += 1;
            const oz = rdF(darr, p); p += 1;
            stF(4, ox); stF(5, oy); stF(6, oz);
            var chosen: usize = MAX_NODES;
            var ni: usize = 0;
            while (ni < nn) : (ni += 1) {
                if (mesh[ni] == prim_mesh) {
                    chosen = ni;
                    break;
                }
            }
            var tx = ox; var ty = oy; var tz = oz;
            if (chosen < MAX_NODES) {
                const w = world[chosen];
                tx = w[0] * ox + w[4] * oy + w[8] * oz + w[12];
                ty = w[1] * ox + w[5] * oy + w[9] * oz + w[13];
                tz = w[2] * ox + w[6] * oy + w[10] * oz + w[14];
                stF(14, @floatFromInt(chosen));
            }
            stF(7, tx); stF(8, ty); stF(9, tz);
        }
    }
    loaded = true;
    return 0;
}

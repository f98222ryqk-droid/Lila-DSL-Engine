//! Slice 9: skeletal clip blending (Q24.8 integer pose channels) and 2-bone IK.
//! The skeleton and all .lilaanim clips are baked into global arrays by lilac;
//! the pose lives in hashed state (`__skel_state`) in SimArena `c.mem`.

const std = @import("std");
const c = @import("core.zig");

pub const MAX_BONES: usize = 8;
pub const MAX_CLIPS: usize = 8;
pub const MAX_TRACKS: usize = 4;
pub const MAX_KEYS: usize = 8;
pub const STATE_STRIDE: usize = 4;
pub const STATE_WORDS: usize = MAX_BONES * STATE_STRIDE;

pub const SKEL_OK: i32 = 0;
pub const SKEL_ERR_BAD: i32 = -1;

var loaded: bool = false;
var data_arr: i32 = -1;
var state_arr: i32 = -1;
var nbones: usize = 0;
var nclips: usize = 0;
var parents: [MAX_BONES]i32 = [_]i32{0} ** MAX_BONES;
var rest_raw: [MAX_BONES][3]i32 = [_][3]i32{.{ 0, 0, 0 }} ** MAX_BONES;
var clip_ntracks: [MAX_CLIPS]usize = [_]usize{0} ** MAX_CLIPS;
var track_target: [MAX_CLIPS][MAX_TRACKS]usize = [_][MAX_TRACKS]usize{.{ 0, 0, 0, 0 }} ** MAX_CLIPS;
var track_nkeys: [MAX_CLIPS][MAX_TRACKS]usize = [_][MAX_TRACKS]usize{.{ 0, 0, 0, 0 }} ** MAX_CLIPS;
var track_key_val: [MAX_CLIPS][MAX_TRACKS][MAX_KEYS]i32 = [_][MAX_TRACKS][MAX_KEYS]i32{.{.{ 0, 0, 0, 0, 0, 0, 0, 0 }} ** MAX_TRACKS} ** MAX_CLIPS;
var track_key_tick: [MAX_CLIPS][MAX_TRACKS][MAX_KEYS]i32 = [_][MAX_TRACKS][MAX_KEYS]i32{.{.{ 0, 0, 0, 0, 0, 0, 0, 0 }} ** MAX_TRACKS} ** MAX_CLIPS;

pub var sabotage: bool = false;
pub var sabotage_landed: bool = false;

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

inline fn ldF(idx: usize) f32 {
    return @bitCast(c.rd32(arrAddr(state_arr, @intCast(idx))));
}

inline fn fixedToF32(raw: i32) f32 {
    return @as(f32, @floatFromInt(raw)) / 256.0;
}

inline fn f32ToRaw(v: f32) i32 {
    const s = v * 256.0;
    const r = if (s >= 0.0) @floor(s + 0.5) else @ceil(s - 0.5);
    return @intFromFloat(r);
}

inline fn rawToF32(raw: i32) f32 {
    return @as(f32, @floatFromInt(raw)) / 256.0;
}

pub fn reset() void {
    loaded = false;
    data_arr = -1;
    state_arr = -1;
    nbones = 0;
    nclips = 0;
}

pub fn load(darr: i32, sarr: i32) i32 {
    const did: u32 = @as(u32, @bitCast(darr)) & 0xFF;
    const sid: u32 = @as(u32, @bitCast(sarr)) & 0xFF;
    if (did >= c.n_arrs or sid >= c.n_arrs) return SKEL_ERR_BAD;
    if (c.arr_ent[did] != 0xFF or c.arr_ent[sid] != 0xFF) return SKEL_ERR_BAD;
    data_arr = darr;
    state_arr = sarr;
    var p: i32 = 0;
    const nb: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    const nc: i32 = @intFromFloat(rdF(darr, p)); p += 1;
    if (nb <= 0 or nb > @as(i32, @intCast(MAX_BONES))) return SKEL_ERR_BAD;
    if (nc < 0 or nc > @as(i32, @intCast(MAX_CLIPS))) return SKEL_ERR_BAD;
    nbones = @intCast(nb);
    nclips = @intCast(nc);
    var i: usize = 0;
    while (i < nbones) : (i += 1) {
        parents[i] = @intFromFloat(rdF(darr, p)); p += 1;
        rest_raw[i][0] = @intFromFloat(rdF(darr, p)); p += 1;
        rest_raw[i][1] = @intFromFloat(rdF(darr, p)); p += 1;
        rest_raw[i][2] = @intFromFloat(rdF(darr, p)); p += 1;
    }
    var ci: usize = 0;
    while (ci < nclips) : (ci += 1) {
        const c_dur: i32 = @intFromFloat(rdF(darr, p)); _ = c_dur; p += 1; // duration
        const c_loop: i32 = @intFromFloat(rdF(darr, p)); _ = c_loop; p += 1; // looping
        const nt: i32 = @intFromFloat(rdF(darr, p)); p += 1;
        if (nt < 0 or nt > @as(i32, @intCast(MAX_TRACKS))) return SKEL_ERR_BAD;
        clip_ntracks[ci] = @intCast(nt);
        var ti: usize = 0;
        while (ti < clip_ntracks[ci]) : (ti += 1) {
            track_target[ci][ti] = @intFromFloat(rdF(darr, p)); p += 1;
            const nk: i32 = @intFromFloat(rdF(darr, p)); p += 1;
            if (nk < 1 or nk > @as(i32, @intCast(MAX_KEYS))) return SKEL_ERR_BAD;
            track_nkeys[ci][ti] = @intCast(nk);
            var ki: usize = 0;
            while (ki < track_nkeys[ci][ti]) : (ki += 1) {
                track_key_tick[ci][ti][ki] = @intFromFloat(rdF(darr, p)); p += 1;
                track_key_val[ci][ti][ki] = @intFromFloat(rdF(darr, p)); p += 1;
            }
        }
    }
    // Initial pose = rest pose (all channels Q24.8 integer -> f32).
    var bi: usize = 0;
    while (bi < MAX_BONES) : (bi += 1) {
        if (bi < nbones) {
            stF(bi * STATE_STRIDE + 0, rawToF32(rest_raw[bi][0]));
            stF(bi * STATE_STRIDE + 1, rawToF32(rest_raw[bi][1]));
            stF(bi * STATE_STRIDE + 2, rawToF32(rest_raw[bi][2]));
            stF(bi * STATE_STRIDE + 3, 1.0);
        } else {
            stF(bi * STATE_STRIDE + 0, 0.0);
            stF(bi * STATE_STRIDE + 1, 0.0);
            stF(bi * STATE_STRIDE + 2, 0.0);
            stF(bi * STATE_STRIDE + 3, 0.0);
        }
    }
    loaded = true;
    return SKEL_OK;
}

fn sampleClip(ci: usize, out: *[MAX_BONES][3]i32) void {
    var b: usize = 0;
    while (b < MAX_BONES) : (b += 1) out[b] = rest_raw[b];
    if (ci >= nclips) return;
    var ti: usize = 0;
    while (ti < clip_ntracks[ci]) : (ti += 1) {
        const target = track_target[ci][ti];
        const bone = target / 3;
        const axis = target % 3;
        if (bone < nbones and axis < 3 and track_nkeys[ci][ti] > 0) {
            // Clips are sampled at tick 0 (first keyframe; tick 0 is required).
            var ki: usize = 0;
            var val = track_key_val[ci][ti][0];
            while (ki < track_nkeys[ci][ti]) : (ki += 1) {
                if (track_key_tick[ci][ti][ki] <= 0) val = track_key_val[ci][ti][ki] else break;
            }
            out[bone][axis] = val;
        }
    }
}

inline fn clampWeight(w: i32) i32 {
    if (w < 0) return 0;
    if (w > 256) return 256;
    return w;
}

pub fn skelStep(mode: i32, ca: i32, cb: i32, w_raw: i32) i32 {
    if (!loaded) return SKEL_ERR_BAD;
    if (sabotage) {
        sabotage_landed = true;
        if (mode == 0 or mode == 1) {
            return skelStepRaw(mode, ca, cb, 0);
        }
        if (mode == 2) return skelStepRaw(mode, ca, cb, 0);
        return SKEL_OK;
    }
    return skelStepRaw(mode, ca, cb, clampWeight(w_raw));
}

fn skelStepRaw(mode: i32, ca: i32, cb: i32, w: i32) i32 {
    if (ca < 0 or ca >= @as(i32, @intCast(nclips))) return SKEL_ERR_BAD;
    if (mode == 2) {
        var add: [MAX_BONES][3]i32 = undefined;
        sampleClip(@intCast(ca), &add);
        var b: usize = 0;
        while (b < nbones) : (b += 1) {
            var ax: usize = 0;
            while (ax < 3) : (ax += 1) {
                const idx = b * STATE_STRIDE + ax;
                const cur_raw = f32ToRaw(ldF(idx));
                const delta = @divTrunc(@as(i64, add[b][ax]) * @as(i64, w), 256);
                const nr = cur_raw + @as(i32, @intCast(delta));
                stF(idx, rawToF32(nr));
            }
        }
        return SKEL_OK;
    }
    if (mode != 0 and mode != 1) return SKEL_ERR_BAD;
    if (cb < 0 or cb >= @as(i32, @intCast(nclips))) return SKEL_ERR_BAD;
    var pa: [MAX_BONES][3]i32 = undefined;
    var pb: [MAX_BONES][3]i32 = undefined;
    sampleClip(@intCast(ca), &pa);
    sampleClip(@intCast(cb), &pb);
    var b: usize = 0;
    while (b < nbones) : (b += 1) {
        var ax: usize = 0;
        while (ax < 3) : (ax += 1) {
            const num = @as(i64, pa[b][ax]) * @as(i64, 256 - w) + @as(i64, pb[b][ax]) * @as(i64, w);
            const nr: i32 = @intCast(@divTrunc(num, 256));
            stF(b * STATE_STRIDE + ax, rawToF32(nr));
        }
    }
    return SKEL_OK;
}

pub fn ikTwoBone(root: i32, mid: i32, end: i32, tx_raw: i32, ty_raw: i32, tz_raw: i32, w_raw: i32) i32 {
    _ = tz_raw;
    if (!loaded) return SKEL_ERR_BAD;
    if (root < 0 or mid < 0 or end < 0) return SKEL_ERR_BAD;
    if (root >= @as(i32, @intCast(nbones)) or mid >= @as(i32, @intCast(nbones)) or end >= @as(i32, @intCast(nbones))) return SKEL_ERR_BAD;
    if (root == mid or mid == end or root == end) return SKEL_ERR_BAD;
    const w = clampWeight(w_raw);
    if (sabotage) {
        sabotage_landed = true;
        return SKEL_OK;
    }
    if (w == 0) return SKEL_OK; // visual-only IK: weight 0 leaves hashed pose unchanged
    const ru: usize = @intCast(root);
    const mu: usize = @intCast(mid);
    const eu: usize = @intCast(end);
    const rx = ldF(ru * STATE_STRIDE + 0);
    const ry = ldF(ru * STATE_STRIDE + 1);
    const rz = ldF(ru * STATE_STRIDE + 2);
    const old_mx = ldF(mu * STATE_STRIDE + 0);
    const old_my = ldF(mu * STATE_STRIDE + 1);
    const old_mz = ldF(mu * STATE_STRIDE + 2);
    const old_ex = ldF(eu * STATE_STRIDE + 0);
    const old_ey = ldF(eu * STATE_STRIDE + 1);
    const old_ez = ldF(eu * STATE_STRIDE + 2);
    const l1 = @sqrt(fixedToF32(rest_raw[mu][0] - rest_raw[ru][0]) * fixedToF32(rest_raw[mu][0] - rest_raw[ru][0]) + fixedToF32(rest_raw[mu][1] - rest_raw[ru][1]) * fixedToF32(rest_raw[mu][1] - rest_raw[ru][1]));
    const l2 = @sqrt(fixedToF32(rest_raw[eu][0] - rest_raw[mu][0]) * fixedToF32(rest_raw[eu][0] - rest_raw[mu][0]) + fixedToF32(rest_raw[eu][1] - rest_raw[mu][1]) * fixedToF32(rest_raw[eu][1] - rest_raw[mu][1]));
    if (l1 <= 0.0001 or l2 <= 0.0001) return SKEL_ERR_BAD;
    var dx = fixedToF32(tx_raw) - rx;
    var dy = fixedToF32(ty_raw) - ry;
    var dist = @sqrt(dx * dx + dy * dy);
    if (dist < 0.00001) {
        dx = 1.0;
        dy = 0.0;
        dist = 1.0;
    }
    const ux = dx / dist;
    const uy = dy / dist;
    var d = dist;
    const max_reach = l1 + l2;
    const min_reach = if (l1 > l2) l1 - l2 else l2 - l1;
    if (d > max_reach) d = max_reach;
    if (d < min_reach) d = min_reach;
    var cos_a = (l1 * l1 - l2 * l2 + d * d) / (2.0 * d);
    if (cos_a > l1) cos_a = l1;
    if (cos_a < -l1) cos_a = -l1;
    var h2 = l1 * l1 - cos_a * cos_a;
    if (h2 < 0.0) h2 = 0.0;
    const h = @sqrt(h2);
    var px = -uy;
    var py = ux;
    if (py < 0.0) {
        px = -px;
        py = -py;
    }
    const ik_mx = rx + ux * cos_a + px * h;
    const ik_my = ry + uy * cos_a + py * h;
    const ik_ex = rx + ux * d;
    const ik_ey = ry + uy * d;
    const wf = @as(f32, @floatFromInt(w)) / 256.0;
    const nmx = old_mx + (ik_mx - old_mx) * wf;
    const nmy = old_my + (ik_my - old_my) * wf;
    const nex = old_ex + (ik_ex - old_ex) * wf;
    const ney = old_ey + (ik_ey - old_ey) * wf;
    stF(mu * STATE_STRIDE + 0, nmx);
    stF(mu * STATE_STRIDE + 1, nmy);
    stF(mu * STATE_STRIDE + 2, old_mz + (rz - old_mz) * wf);
    stF(eu * STATE_STRIDE + 0, nex);
    stF(eu * STATE_STRIDE + 1, ney);
    stF(eu * STATE_STRIDE + 2, old_ez + (rz - old_ez) * wf);
    return SKEL_OK;
}

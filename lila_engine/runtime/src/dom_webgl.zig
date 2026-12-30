//! Slice 4 — liblila_dom: deterministic WebGL -> Mosaic bridge.
//!
//! All persistent state lives in the hidden `__dom_state` f32 global array so
//! the state hash, snapshots and rollback cover the whole WebGL state machine
//! and framebuffer. Shader programs live in the hidden `__dom_prog` f32 global
//! array (compiled at build time by opt/glsl.rs). Scratch buffers are module
//! statics rebuilt from the hashed state on every draw/present call.
//!
//! Render path: geometry -> OutArena.stream 10-byte meshlets (meshlet.pack/
//! unpack/contains) -> Unit Rotor (rotor.normalize/applyPoint/applyNormal) ->
//! fixed-point CPU rasterizer -> fragment GLSL node eval -> SAT soft shadow
//! (sat.build/rectSum) -> bloom + ACES display epilogue (display_epilogue).

const std = @import("std");
const c = @import("core.zig");
const ff = @import("ffast.zig");
const rotor = @import("rotor.zig");
const meshlet = @import("meshlet.zig");
const sat = @import("sat.zig");
const out_arena = @import("out_arena.zig");
const epilogue = @import("display_epilogue.zig");
const dom_2d = @import("dom_2d.zig");
const dom_js = @import("dom_js.zig");
const ui_controls = @import("ui_controls.zig");

pub const W: u32 = 64;
pub const H: u32 = 48;
pub const FB_CELLS: u32 = W * H * 4; // 12288
pub const DEPTH_BASE: u32 = 12288;
pub const HDR: u32 = 15360;
pub const ATTRIB: u32 = 15400;
pub const SHADER: u32 = 15440;
pub const PROG: u32 = 15456;
pub const UNIFORM: u32 = 15472;
pub const BUF_META: u32 = 15728;
pub const BUF_DATA: u32 = 15740;
pub const BUF_STRIDE: u32 = 200;
pub const MAX_SHADERS: u32 = 4;
pub const MAX_PROGS: u32 = 4;
pub const MAX_BUFFERS: u32 = 3;
pub const MAX_UNIFORMS: u32 = 16;
pub const STATE_CAP: u32 = 16384;
pub const PROG_CAP: u32 = 4096;
pub const MAGIC: f32 = 208.0;

const H_MAGIC = 0;
const H_W = 1;
const H_H = 2;
const H_CLEAR = 3;
const H_DEPTH_ON = 7;
const H_CULL_ON = 8;
const H_VP = 9;
const H_PROG = 13;
const H_ARRAY_BUF = 14;
const H_ELEM_BUF = 15;
const H_FRAME = 16;
const H_SHADER_N = 17;
const H_PROG_N = 18;
const H_BUF_N = 19;
const H_PROG_ARR = 20;

pub fn argCount(sel: u8) usize {
    if (sel == 65) return 6;
    if (sel >= 66) return ui_controls.argCount(sel);
    if (sel >= 26) return dom_2d.argCount(sel);
    return switch (sel) {
        0, 2, 5, 6, 9, 17 => 1,
        1, 4, 7, 8, 11, 14, 15, 18, 23, 24 => 2,
        3, 22, 25 => 0,
        12, 16, 19, 20 => 4,
        13 => 5,
        10 => 6,
        21 => 3,
        else => 0,
    };
}

pub fn returnsInt(sel: u8) bool {
    if (sel == 65) return false;
    if (sel >= 66) return ui_controls.returnsInt(sel);
    if (sel >= 26) return dom_2d.returnsInt(sel);
    return switch (sel) {
        0, 3, 7, 8, 22 => true,
        else => false,
    };
}

pub fn returnsFloat(sel: u8) bool {
    if (sel == 65) return true;
    if (sel >= 66) return ui_controls.returnsFloat(sel);
    if (sel >= 26) return dom_2d.returnsFloat(sel);
    return false;
}

pub fn returnsValue(sel: u8) bool {
    return returnsInt(sel) or returnsFloat(sel);
}

inline fn af(raw: i32) f32 {
    return @bitCast(raw);
}
inline fn ai(raw: i32) i32 {
    return @intFromFloat(af(raw));
}

inline fn srd(sid: u32, i: u32) f32 {
    if (i >= STATE_CAP) return 0;
    return @bitCast(c.rd32(c.garrElem(sid, i)));
}
inline fn swr(sid: u32, i: u32, v: f32) void {
    if (i >= STATE_CAP) return;
    c.wr32(c.garrElem(sid, i), @bitCast(v));
}
inline fn sri(sid: u32, i: u32) i32 {
    return @intFromFloat(srd(sid, i));
}
fn initState(sid: u32) void {
    if (srd(sid, HDR + H_MAGIC) == MAGIC) return;
    swr(sid, HDR + H_MAGIC, MAGIC);
    swr(sid, HDR + H_W, @floatFromInt(W));
    swr(sid, HDR + H_H, @floatFromInt(H));
    swr(sid, HDR + H_CLEAR + 0, 0.035);
    swr(sid, HDR + H_CLEAR + 1, 0.045);
    swr(sid, HDR + H_CLEAR + 2, 0.075);
    swr(sid, HDR + H_CLEAR + 3, 1.0);
    swr(sid, HDR + H_DEPTH_ON, 0.0);
    swr(sid, HDR + H_CULL_ON, 0.0);
    swr(sid, HDR + H_VP + 0, 0.0);
    swr(sid, HDR + H_VP + 1, 0.0);
    swr(sid, HDR + H_VP + 2, @floatFromInt(W));
    swr(sid, HDR + H_VP + 3, @floatFromInt(H));
    swr(sid, HDR + H_PROG, 0.0);
    swr(sid, HDR + H_ARRAY_BUF, 0.0);
    swr(sid, HDR + H_ELEM_BUF, 0.0);
    swr(sid, HDR + H_FRAME, 0.0);
    swr(sid, HDR + H_SHADER_N, 0.0);
    swr(sid, HDR + H_PROG_N, 0.0);
    swr(sid, HDR + H_BUF_N, 0.0);
    swr(sid, HDR + H_PROG_ARR, 0.0);
    var i: u32 = 0;
    while (i < W * H) : (i += 1) {
        swr(sid, DEPTH_BASE + i, 1.0e9);
    }
}

fn pw(arr_id: u32, idx: u32) f32 {
    if (arr_id >= c.MAX_ARRS or idx >= PROG_CAP) return 0;
    if (idx >= @as(u32, c.arr_cap[arr_id])) return 0;
    // __dom_prog is a Fixed array filled by the injected init assignments:
    // decode Q24.8 -> f32 (exact for all op/ref/integer words and .0/.25/.5/.75).
    const raw = c.rd32(c.garrElem(arr_id, idx));
    return @bitCast(ff.fromFix(@bitCast(raw)));
}

fn srcVal(cc: u8, idx: u32) f32 {
    const id: u32 = cc & 63;
    const code: u32 = (cc >> 6) & 3;
    if (id >= c.MAX_ARRS or idx >= @as(u32, c.arr_cap[id])) return 0;
    const raw = c.rd32(c.garrElem(id, idx));
    return switch (code) {
        0 => @bitCast(raw), // f32 bits
        1 => @as(f32, @bitCast(ff.fromFix(@bitCast(raw)))),
        else => @as(f32, @bitCast(ff.fromI32(@bitCast(raw)))),
    };
}

// ---------------------------------------------------------------------------
// GLSL node program evaluator
// ---------------------------------------------------------------------------
const V4 = [4]f32;
const EvalCtx = struct {
    sid: u32,
    prog_arr: u32,
    base: u32,
    attrs: *const [8]V4,
    vary: *const [8]V4,
    frag: V4,
    n_nodes: u32,
};

const MAX_NODES = 664;
var memo_val: [MAX_NODES]V4 = undefined;
var memo_lanes: [MAX_NODES]u8 = undefined;
var memo_stamp: [MAX_NODES]u32 = [_]u32{0} ** MAX_NODES;
var cur_stamp: u32 = 0;

fn lanesOf(code: f32) u8 {
    const v: i32 = @intFromFloat(code);
    return switch (v) {
        1 => 2,
        2 => 3,
        3 => 4,
        else => 1,
    };
}
fn nodeWord(ctx: *const EvalCtx, node_idx: u32, field: u32) f32 {
    return pw(ctx.prog_arr, ctx.base + 16 + node_idx * 6 + field);
}
fn nodeOpF(ctx: *const EvalCtx, node_idx: u32) u32 {
    return @intFromFloat(nodeWord(ctx, node_idx, 0));
}
fn nodeRef(ctx: *const EvalCtx, node_idx: u32, field: u32) u32 {
    return @intFromFloat(nodeWord(ctx, node_idx, field));
}
fn lane(v: V4, lanes: u8, i: u32) f32 {
    if (lanes <= 1) return v[0];
    return v[@min(i, @as(u32, lanes) - 1)];
}
fn fsin(x: f32) f32 {
    return @bitCast(ff.sin32(@bitCast(x)));
}
fn fcos(x: f32) f32 {
    return @bitCast(ff.cos32(@bitCast(x)));
}
fn fpow(x: f32, y: f32) f32 {
    return @bitCast(ff.pow32(@bitCast(x), @bitCast(y)));
}

fn evalNode(ctx: *const EvalCtx, idx: u32, out: *V4, out_lanes: *u8) void {
    @setFloatMode(.strict);
    if (idx >= ctx.n_nodes or idx >= MAX_NODES) {
        out.* = .{ 0, 0, 0, 0 };
        out_lanes.* = 1;
        return;
    }
    if (memo_stamp[idx] == cur_stamp) {
        out.* = memo_val[idx];
        out_lanes.* = memo_lanes[idx];
        return;
    }
    const op = nodeOpF(ctx, idx);
    const lcode = lanesOf(nodeWord(ctx, idx, 1));
    var res: V4 = .{ 0, 0, 0, 0 };
    var lanes: u8 = 1;
    const a = nodeWord(ctx, idx, 2);
    const b = nodeWord(ctx, idx, 3);
    const cc = nodeWord(ctx, idx, 4);
    const d = nodeWord(ctx, idx, 5);
    switch (op) {
        0 => { // CONST1
            res[0] = a;
            lanes = 1;
        },
        1 => { // UCOMP: uniform slot a, cell b
            const slot: u32 = @intFromFloat(a);
            const cell: u32 = @intFromFloat(b);
            if (slot < MAX_UNIFORMS) res[0] = srd(ctx.sid, UNIFORM + slot * 16 + cell);
            lanes = 1;
        },
        2 => { // ATTRIB: slot
            const slot: u32 = @intFromFloat(a);
            if (slot < 8) res = ctx.attrs[slot];
            lanes = lcode;
        },
        3 => { // VARYING: slot
            const slot: u32 = @intFromFloat(a);
            if (slot < 8) res = ctx.vary[slot];
            lanes = lcode;
        },
        4, 5, 6, 7 => { // ADD SUB MUL DIV
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            evalNode(ctx, @intFromFloat(b), &bv, &bl);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(av, al, i);
                const y = lane(bv, bl, i);
                res[i] = switch (op) {
                    4 => x + y,
                    5 => x - y,
                    6 => x * y,
                    else => if (y != 0.0) x / y else 0.0,
                };
            }
        },
        8 => { // NEG
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) res[i] = -lane(av, al, i);
        },
        9 => { // DOT
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            evalNode(ctx, @intFromFloat(b), &bv, &bl);
            const n = @min(@as(u32, al), @as(u32, bl));
            var s: f32 = 0.0;
            var i: u32 = 0;
            while (i < n) : (i += 1) s += lane(av, al, i) * lane(bv, bl, i);
            res[0] = s;
            lanes = 1;
        },
        10 => { // NORMALIZE
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            lanes = lcode;
            const n = @max(@as(u32, al), 1);
            var s: f32 = 0.0;
            var i: u32 = 0;
            while (i < n) : (i += 1) { const x = lane(av, al, i); s += x * x; }
            const l = @sqrt(s);
            i = 0;
            while (i < lanes) : (i += 1) res[i] = if (l > 0.0) lane(av, al, i) / l else 0.0;
        },
        11 => { // LENGTH
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            const n = @max(@as(u32, al), 1);
            var s: f32 = 0.0;
            var i: u32 = 0;
            while (i < n) : (i += 1) { const x = lane(av, al, i); s += x * x; }
            res[0] = @sqrt(s);
            lanes = 1;
        },
        12, 13, 19 => { // MAX MIN POW
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            evalNode(ctx, @intFromFloat(b), &bv, &bl);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(av, al, i);
                const y = lane(bv, bl, i);
                res[i] = switch (op) {
                    12 => @max(x, y),
                    13 => @min(x, y),
                    else => fpow(x, y),
                };
            }
        },
        14 => { // CLAMP
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            var cv: V4 = undefined; var cl: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            evalNode(ctx, @intFromFloat(b), &bv, &bl);
            evalNode(ctx, @intFromFloat(cc), &cv, &cl);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                res[i] = @min(@max(lane(av, al, i), lane(bv, bl, i)), lane(cv, cl, i));
            }
        },
        15 => { // MIX
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            var tv: V4 = undefined; var tl: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            evalNode(ctx, @intFromFloat(b), &bv, &bl);
            evalNode(ctx, @intFromFloat(cc), &tv, &tl);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(av, al, i);
                const y = lane(bv, bl, i);
                const t = lane(tv, tl, i);
                res[i] = x * (1.0 - t) + y * t;
            }
        },
        16, 17, 18, 20, 21, 22 => { // SIN COS ABS SQRT FLOOR CEIL
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(av, al, i);
                res[i] = switch (op) {
                    16 => fsin(x),
                    17 => fcos(x),
                    18 => @abs(x),
                    20 => @sqrt(@max(x, 0.0)),
                    21 => @floor(x),
                    else => @ceil(x),
                };
            }
        },
        23 => { // COMP: node a, component b
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, @intFromFloat(a), &av, &al);
            const ci: u32 = @intFromFloat(b);
            res[0] = lane(av, al, ci);
            lanes = 1;
        },
        24 => { // VEC2
            lanes = 2;
            res[0] = childScalar(ctx, a);
            res[1] = childScalar(ctx, b);
        },
        25 => { // VEC3
            lanes = 3;
            res[0] = childScalar(ctx, a);
            res[1] = childScalar(ctx, b);
            res[2] = childScalar(ctx, cc);
        },
        26 => { // VEC4
            lanes = 4;
            res[0] = childScalar(ctx, a);
            res[1] = childScalar(ctx, b);
            res[2] = childScalar(ctx, cc);
            res[3] = childScalar(ctx, d);
        },
        27 => { // FRAGCOORD: a = component
            const ci: u32 = @intFromFloat(a);
            res[0] = if (ci < 4) ctx.frag[ci] else 0.0;
            lanes = 1;
        },
        else => {},
    }
    memo_val[idx] = res;
    memo_lanes[idx] = lanes;
    memo_stamp[idx] = cur_stamp;
    out.* = res;
    out_lanes.* = lanes;
}

fn childScalar(ctx: *const EvalCtx, node_f: f32) f32 {
    var v: V4 = undefined;
    var l: u8 = 1;
    evalNode(ctx, @intFromFloat(node_f), &v, &l);
    return v[0];
}

fn nextStamp() void {
    cur_stamp +%= 1;
    if (cur_stamp == 0) {
        @memset(&memo_stamp, 0);
        cur_stamp = 1;
    }
}

// ---------------------------------------------------------------------------
// Vertex / fragment pipeline
// ---------------------------------------------------------------------------
const Vert = struct {
    scr: [3]f32,
    vary: [8]V4,
};

const Tri = struct {
    scr: [3][3]f32,
    vary: [3][8]V4,
    ok: bool,
};
const MAX_TRIS = 96;
var tri_buf: [MAX_TRIS]Tri = undefined;
var attr_scratch: [8]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** 8;
var vary_scratch: [8]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** 8;

fn makeRotor(angle: f32) rotor.Rotor {
    const h = angle * 0.5;
    const s = fsin(h);
    const co = fcos(h);
    const ax: f32 = 0.35;
    const ay: f32 = 1.0;
    const az: f32 = 0.2;
    const l = @sqrt(ax * ax + ay * ay + az * az);
    return rotor.normalize(.{ co, ax * s / l, ay * s / l, az * s / l });
}

fn attrFloat(sid: u32, vi: u32, comp: u32, stride_f: u32, off_f: u32, buf_h: u32) f32 {
    if (buf_h < 1 or buf_h > MAX_BUFFERS) return 0;
    const bi = buf_h - 1;
    const len = sri(sid, BUF_META + bi * 4 + 1);
    if (len <= 0) return 0;
    const idx: u32 = off_f + vi * stride_f + comp;
    if (idx >= @as(u32, @intCast(len))) return 0;
    return srd(sid, BUF_DATA + bi * BUF_STRIDE + idx);
}

fn evalVertex(sid: u32, prog_arr: u32, vbase: u32, vi: u32, q: rotor.Rotor) Vert {
    @setFloatMode(.strict);
    var attrs: [8]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** 8;
    var s: u32 = 0;
    while (s < 8) : (s += 1) {
        const ab = ATTRIB + s * 5;
        if (srd(sid, ab + 0) != 0.0) {
            const size = @as(u32, @intCast(@max(sri(sid, ab + 1), 0)));
            const stride = @as(u32, @intCast(@max(sri(sid, ab + 2), 0)));
            const offb = @as(u32, @intCast(@max(sri(sid, ab + 3), 0)));
            const bufh = @as(u32, @intCast(@max(sri(sid, ab + 4), 0)));
            const stride_f = if (stride == 0) size else stride / 4;
            const off_f = offb / 4;
            var comp: u32 = 0;
            while (comp < 4) : (comp += 1) {
                if (comp < size) attrs[s][comp] = attrFloat(sid, vi, comp, stride_f, off_f, bufh);
            }
        }
    }
    // Mosaic model stage: Unit Rotor on position (slot 0) and normal (slot 1).
    {
        const p = rotor.applyPoint(q, attrs[0][0], attrs[0][1], attrs[0][2]);
        attrs[0][0] = p[0]; attrs[0][1] = p[1]; attrs[0][2] = p[2];
        const n = rotor.applyNormal(q, attrs[1][0], attrs[1][1], attrs[1][2]);
        attrs[1][0] = n[0]; attrs[1][1] = n[1]; attrs[1][2] = n[2];
    }
    var empty_v: [8]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** 8;
    var fctx = EvalCtx{
        .sid = sid,
        .prog_arr = prog_arr,
        .base = vbase,
        .attrs = &attrs,
        .vary = &empty_v,
        .frag = .{ 0, 0, 0, 1 },
        .n_nodes = @intFromFloat(pw(prog_arr, vbase + 2)),
    };
    nextStamp();
    var pos: V4 = undefined;
    var pl: u8 = 1;
    const root: u32 = @intFromFloat(pw(prog_arr, vbase + 4));
    evalNode(&fctx, root, &pos, &pl);

    var out: Vert = .{
        .scr = .{ 0, 0, 0 },
        .vary = [_]V4{.{ 0, 0, 0, 0 }} ** 8,
    };
    const w = if (pos[3] != 0.0) pos[3] else 1.0;
    const ndcx = pos[0] / w;
    const ndcy = pos[1] / w;
    const ndcz = pos[2] / w;
    const vpx = srd(sid, HDR + H_VP + 0);
    const vpy = srd(sid, HDR + H_VP + 1);
    const vpw = srd(sid, HDR + H_VP + 2);
    const vph = srd(sid, HDR + H_VP + 3);
    out.scr[0] = vpx + (ndcx * 0.5 + 0.5) * vpw;
    out.scr[1] = vpy + (0.5 - ndcy * 0.5) * vph;
    out.scr[2] = 0.5 - ndcz * 0.5;
    // varying roots in header slots 0..7 (words 5..12)
    var vs: u32 = 0;
    while (vs < 8) : (vs += 1) {
        const rw = pw(prog_arr, vbase + 5 + vs);
        if (rw != 0.0) {
            var vv: V4 = undefined;
            var vl: u8 = 1;
            evalNode(&fctx, @intFromFloat(rw), &vv, &vl);
            out.vary[vs] = vv;
        }
    }
    return out;
}

var sh_occ: [32 * 32]f32 = undefined;
var sh_cells: [(32 + 1) * (32 + 1)]f32 = undefined;
var sh_sat: sat.Sat = undefined;
var sh_valid: bool = false;

fn edgeFn(ax: f32, ay: f32, bx: f32, by: f32, px: f32, py: f32) f32 {
    return (px - ax) * (by - ay) - (py - ay) * (bx - ax);
}

fn bary(t: *const Tri, px: f32, py: f32, out: *[3]f32) bool {
    const area = edgeFn(t.scr[0][0], t.scr[0][1], t.scr[1][0], t.scr[1][1], t.scr[2][0], t.scr[2][1]);
    if (@abs(area) < 1.0e-7) return false;
    const w0 = edgeFn(t.scr[1][0], t.scr[1][1], t.scr[2][0], t.scr[2][1], px, py) / area;
    const w1 = edgeFn(t.scr[2][0], t.scr[2][1], t.scr[0][0], t.scr[0][1], px, py) / area;
    const w2 = 1.0 - w0 - w1;
    out.* = .{ w0, w1, w2 };
    return w0 >= -1.0e-4 and w1 >= -1.0e-4 and w2 >= -1.0e-4;
}

fn buildShadowMap(n: u32) void {
    @setFloatMode(.strict);
    @memset(&sh_occ, 0.0);
    var ti: u32 = 0;
    while (ti < n) : (ti += 1) {
        const t = &tri_buf[ti];
        if (!t.ok) continue;
        var mnx: f32 = @min(t.scr[0][0], @min(t.scr[1][0], t.scr[2][0]));
        var mxx: f32 = @max(t.scr[0][0], @max(t.scr[1][0], t.scr[2][0]));
        var mny: f32 = @min(t.scr[0][1], @min(t.scr[1][1], t.scr[2][1]));
        var mxy: f32 = @max(t.scr[0][1], @max(t.scr[1][1], t.scr[2][1]));
        mnx = @max(mnx, 0); mny = @max(mny, 0);
        mxx = @min(mxx, @as(f32, @floatFromInt(W)));
        mxy = @min(mxy, @as(f32, @floatFromInt(H)));
        const gx0: u32 = @intFromFloat(@max(@floor(mnx * 32.0 / @as(f32, @floatFromInt(W))), 0.0));
        const gx1f: f32 = @ceil(mxx * 32.0 / @as(f32, @floatFromInt(W)));
        const gx1: u32 = @intFromFloat(@max(@min(gx1f, 32.0), 0.0));
        const gy0: u32 = @intFromFloat(@max(@floor(mny * 32.0 / @as(f32, @floatFromInt(H))), 0.0));
        const gy1f: f32 = @ceil(mxy * 32.0 / @as(f32, @floatFromInt(H)));
        const gy1: u32 = @intFromFloat(@max(@min(gy1f, 32.0), 0.0));
        var gy = gy0;
        while (gy < gy1) : (gy += 1) {
            var gx = gx0;
            while (gx < gx1) : (gx += 1) {
                const sx = (@as(f32, @floatFromInt(gx)) + 0.5) * @as(f32, @floatFromInt(W)) / 32.0;
                const sy = (@as(f32, @floatFromInt(gy)) + 0.5) * @as(f32, @floatFromInt(H)) / 32.0;
                var bw: [3]f32 = undefined;
                if (bary(t, sx, sy, &bw)) sh_occ[gy * 32 + gx] = 1.0;
            }
        }
    }
    sh_sat = sat.build(sh_occ[0..], 32, 32, sh_cells[0..]) catch {
        sh_valid = false;
        return;
    };
    sh_valid = true;
}

fn shadowFactor(x: u32, y: u32) f32 {
    @setFloatMode(.strict);
    if (!sh_valid) return 1.0;
    const gxf = (@as(f32, @floatFromInt(x)) + 0.5) * 32.0 / @as(f32, @floatFromInt(W));
    const gyf = (@as(f32, @floatFromInt(y)) + 0.5) * 32.0 / @as(f32, @floatFromInt(H));
    const lx: i32 = @as(i32, @intFromFloat(gxf)) + 2;
    const ly: i32 = @as(i32, @intFromFloat(gyf)) - 2;
    const r0 = sat.clampRect(
        @as(u32, @intCast(@max(lx - 2, 0))),
        @as(u32, @intCast(@max(ly - 2, 0))),
        @as(u32, @intCast(@max(lx + 3, 0))),
        @as(u32, @intCast(@max(ly + 3, 0))),
        32, 32,
    );
    const area_f: f32 = @floatFromInt((r0.x1 - r0.x0) * (r0.y1 - r0.y0));
    if (area_f <= 0.0) return 1.0;
    const cov = sat.rectSum(sh_sat, r0.x0, r0.y0, r0.x1, r0.y1) / area_f;
    return @min(@max(1.0 - 0.35 * cov, 0.55), 1.0);
}

fn draw(sid: u32, indices: []const u32) void {
    @setFloatMode(.strict);
    const ph = sri(sid, HDR + H_PROG);
    if (ph < 1 or ph > 4) return;
    const ps: u32 = @intCast(ph - 1);
    const vsh = sri(sid, PROG + ps * 4 + 1);
    const fsh = sri(sid, PROG + ps * 4 + 2);
    if (vsh < 1 or vsh > 4 or fsh < 1 or fsh > 4) return;
    const vbase: u32 = @intFromFloat(srd(sid, SHADER + (@as(u32, @intCast(vsh)) - 1) * 4 + 2));
    const fbase: u32 = @intFromFloat(srd(sid, SHADER + (@as(u32, @intCast(fsh)) - 1) * 4 + 2));
    const prog_arr: u32 = @intFromFloat(srd(sid, HDR + H_PROG_ARR));
    if (prog_arr >= c.MAX_ARRS) return;
    if (vbase + 16 >= PROG_CAP or fbase + 16 >= PROG_CAP) return;
    if (pw(prog_arr, vbase + 0) != 7.0 or pw(prog_arr, fbase + 0) != 7.0) return;

    const frame = srd(sid, HDR + H_FRAME);
    const q = makeRotor(frame * 0.045);

    var ntri: u32 = 0;
    const nind = indices.len;
    const maxTris = nind / 3;
    out_arena.ensure(.stream, @max(maxTris, 1) * meshlet.ROW_BYTES) catch return;

    var ti: u32 = 0;
    while (ti < maxTris and ntri < MAX_TRIS) : (ti += 1) {
        const ia = indices[ti * 3 + 0];
        const ib = indices[ti * 3 + 1];
        const ic = indices[ti * 3 + 2];
        const v0 = evalVertex(sid, prog_arr, vbase, ia, q);
        const v1 = evalVertex(sid, prog_arr, vbase, ib, q);
        const v2 = evalVertex(sid, prog_arr, vbase, ic, q);
        const vs = [3][3]f32{ v0.scr, v1.scr, v2.scr };
        // 10-byte quantized meshlet into OutArena.stream
        const row = meshlet.pack(@intCast(ntri & 0xFFFF), 0, 3, 1, &vs);
        var rb: [meshlet.ROW_BYTES]u8 = undefined;
        @memcpy(&rb, std.mem.asBytes(&row));
        const off = @as(usize, ntri) * meshlet.ROW_BYTES;
        out_arena.put(.stream, off, &rb) catch break;
        var back_b: [meshlet.ROW_BYTES]u8 = undefined;
        out_arena.get(.stream, off, &back_b) catch break;
        var back: meshlet.Row10 = undefined;
        @memcpy(std.mem.asBytes(&back), &back_b);
        const bound = meshlet.unpack(back);
        const dcx = 32.0 - bound.center[0];
        const dcy = 24.0 - bound.center[1];
        const dist2 = dcx * dcx + dcy * dcy;
        const keep = meshlet.contains(back, .{ 32.0, 24.0, 0.0 }) or
            dist2 <= (bound.radius + 48.0) * (bound.radius + 48.0);
        var t = &tri_buf[ntri];
        t.ok = keep;
        if (keep) {
            t.scr = vs;
            t.vary[0] = v0.vary;
            t.vary[1] = v1.vary;
            t.vary[2] = v2.vary;
            ntri += 1;
        }
    }
    if (ntri == 0) return;
    buildShadowMap(ntri);

    const depth_on = srd(sid, HDR + H_DEPTH_ON) != 0.0;
    const cull_on = srd(sid, HDR + H_CULL_ON) != 0.0;
    const frag_root: u32 = @intFromFloat(pw(prog_arr, fbase + 4));
    const fnodes: u32 = @intFromFloat(pw(prog_arr, fbase + 2));

    var tix: u32 = 0;
    while (tix < ntri) : (tix += 1) {
        const t = &tri_buf[tix];
        if (!t.ok) continue;
        const area = edgeFn(t.scr[0][0], t.scr[0][1], t.scr[1][0], t.scr[1][1], t.scr[2][0], t.scr[2][1]);
        if (@abs(area) < 1.0e-7) continue;
        if (cull_on and area < 0.0) continue; // back face (clockwise in y-down screen)
        var mnx: f32 = @min(t.scr[0][0], @min(t.scr[1][0], t.scr[2][0]));
        var mxx: f32 = @max(t.scr[0][0], @max(t.scr[1][0], t.scr[2][0]));
        var mny: f32 = @min(t.scr[0][1], @min(t.scr[1][1], t.scr[2][1]));
        var mxy: f32 = @max(t.scr[0][1], @max(t.scr[1][1], t.scr[2][1]));
        mnx = @max(mnx, 0.0); mny = @max(mny, 0.0);
        mxx = @min(mxx, @as(f32, @floatFromInt(W)));
        mxy = @min(mxy, @as(f32, @floatFromInt(H)));
        if (mxx <= mnx or mxy <= mny) continue;
        const x0: u32 = @intFromFloat(@max(@floor(mnx - 0.5), 0.0));
        const x1f: f32 = @ceil(mxx + 0.5);
        const x1: u32 = @intFromFloat(@max(@min(x1f, @as(f32, @floatFromInt(W))), 0.0));
        const y0: u32 = @intFromFloat(@max(@floor(mny - 0.5), 0.0));
        const y1f: f32 = @ceil(mxy + 0.5);
        const y1: u32 = @intFromFloat(@max(@min(y1f, @as(f32, @floatFromInt(H))), 0.0));

        var py = y0;
        while (py < y1) : (py += 1) {
            var px = x0;
            while (px < x1) : (px += 1) {
                const sx = @as(f32, @floatFromInt(px)) + 0.5;
                const sy = @as(f32, @floatFromInt(py)) + 0.5;
                var bw: [3]f32 = undefined;
                if (!bary(t, sx, sy, &bw)) continue;
                const z = bw[0] * t.scr[0][2] + bw[1] * t.scr[1][2] + bw[2] * t.scr[2][2];
                const di = DEPTH_BASE + py * W + px;
                if (depth_on and z >= srd(sid, di)) continue;
                if (depth_on) swr(sid, di, z);
                var iv: [8]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** 8;
                var vs: u32 = 0;
                while (vs < 8) : (vs += 1) {
                    var lane_i: u32 = 0;
                    while (lane_i < 4) : (lane_i += 1) {
                        iv[vs][lane_i] = bw[0] * t.vary[0][vs][lane_i] +
                            bw[1] * t.vary[1][vs][lane_i] + bw[2] * t.vary[2][vs][lane_i];
                    }
                }
                var fctx = EvalCtx{
                    .sid = sid,
                    .prog_arr = prog_arr,
                    .base = fbase,
                    .attrs = &attr_scratch,
                    .vary = &iv,
                    .frag = .{ sx, sy, z, 1.0 },
                    .n_nodes = fnodes,
                };
                nextStamp();
                var col: V4 = undefined;
                var cl: u8 = 1;
                evalNode(&fctx, frag_root, &col, &cl);
                const sh = shadowFactor(px, py);
                const fi = (py * W + px) * 4;
                swr(sid, fi + 0, col[0] * sh);
                swr(sid, fi + 1, col[1] * sh);
                swr(sid, fi + 2, col[2] * sh);
                swr(sid, fi + 3, 1.0);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Bloom + ACES display epilogue
// ---------------------------------------------------------------------------
var bloom_buf: [64 * 48 * 3]f32 = undefined;
var tmp_buf: [64 * 48 * 3]f32 = undefined;

fn present(sid: u32) void {
    @setFloatMode(.strict);
    const npix = W * H;
    // 1. bright pass
    var i: u32 = 0;
    while (i < npix) : (i += 1) {
        const r = srd(sid, i * 4 + 0);
        const g = srd(sid, i * 4 + 1);
        const b = srd(sid, i * 4 + 2);
        const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        const wgt = if (lum > 0.25) (lum - 0.25) / @max(lum, 0.0001) else 0.0;
        bloom_buf[i * 3 + 0] = r * wgt;
        bloom_buf[i * 3 + 1] = g * wgt;
        bloom_buf[i * 3 + 2] = b * wgt;
    }
    // 2. separable 5x5 blur (deterministic f32)
    const inv5: f32 = 0.2;
    var y: u32 = 0;
    while (y < H) : (y += 1) {
        var x: u32 = 0;
        while (x < W) : (x += 1) {
            var acc: [3]f32 = .{ 0, 0, 0 };
            var k: i32 = -2;
            while (k <= 2) : (k += 1) {
                const xx: u32 = @intCast(std.math.clamp(@as(i32, @intCast(x)) + k, 0, @as(i32, W) - 1));
                const bi = (y * W + xx) * 3;
                acc[0] += bloom_buf[bi + 0];
                acc[1] += bloom_buf[bi + 1];
                acc[2] += bloom_buf[bi + 2];
            }
            const oi = (y * W + x) * 3;
            tmp_buf[oi + 0] = acc[0] * inv5;
            tmp_buf[oi + 1] = acc[1] * inv5;
            tmp_buf[oi + 2] = acc[2] * inv5;
        }
    }
    y = 0;
    while (y < H) : (y += 1) {
        var x: u32 = 0;
        while (x < W) : (x += 1) {
            var acc: [3]f32 = .{ 0, 0, 0 };
            var k: i32 = -2;
            while (k <= 2) : (k += 1) {
                const yy: u32 = @intCast(std.math.clamp(@as(i32, @intCast(y)) + k, 0, @as(i32, H) - 1));
                const bi = (yy * W + x) * 3;
                acc[0] += tmp_buf[bi + 0];
                acc[1] += tmp_buf[bi + 1];
                acc[2] += tmp_buf[bi + 2];
            }
            const oi = (y * W + x) * 3;
            bloom_buf[oi + 0] = acc[0] * inv5;
            bloom_buf[oi + 1] = acc[1] * inv5;
            bloom_buf[oi + 2] = acc[2] * inv5;
        }
    }
    // 3. composite + ACES/grade/dither/transfer epilogue (display_epilogue)
    var st = epilogue.Style{};
    st.exposure = 1.28;
    st.saturation = 1.22;
    st.contrast = 1.08;
    st.vignette = 0.22;
    st.dither = true;
    const ectx = epilogue.Ctx.init(W, H);
    i = 0;
    while (i < npix) : (i += 1) {
        const x = i % W;
        const yv = i / W;
        const r = srd(sid, i * 4 + 0) + bloom_buf[i * 3 + 0] * 0.85;
        const g = srd(sid, i * 4 + 1) + bloom_buf[i * 3 + 1] * 0.85;
        const b = srd(sid, i * 4 + 2) + bloom_buf[i * 3 + 2] * 0.85;
        const tr = epilogue.tonemap(r * st.exposure);
        const tg = epilogue.tonemap(g * st.exposure);
        const tb = epilogue.tonemap(b * st.exposure);
        const gr = epilogue.gradeCtx(tr, tg, tb, x, yv, ectx, &st);
        const d = epilogue.ditherAt(x, yv, &st);
        const qr = epilogue.clamp01(gr[0] + d / 255.0);
        const qg = epilogue.clamp01(gr[1] + d / 255.0);
        const qb = epilogue.clamp01(gr[2] + d / 255.0);
        swr(sid, i * 4 + 0, @floatFromInt(epilogue.quantize(epilogue.transfer(qr))));
        swr(sid, i * 4 + 1, @floatFromInt(epilogue.quantize(epilogue.transfer(qg))));
        swr(sid, i * 4 + 2, @floatFromInt(epilogue.quantize(epilogue.transfer(qb))));
        swr(sid, i * 4 + 3, 255.0);
    }
    swr(sid, HDR + H_FRAME, srd(sid, HDR + H_FRAME) + 1.0);
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------
pub fn exec(sel: u8, sid: u32, cc: u8, args: []const i32) i32 {
    if (sel == 65) return dom_js.exec(sel, sid, cc, args);
    if (sel < 26 and dom_js.new_path_active) return dom_js.legacyGL(sel, args);
    if (sel >= 66) return ui_controls.exec(sel, args);
    if (sel >= 26) return dom_2d.exec(sel, sid, cc, args);
    initState(sid);
    switch (sel) {
        0 => { // createShader(type)
            const n = sri(sid, HDR + H_SHADER_N);
            if (n < 0 or n >= 4) return 0;
            const slot: u32 = @intCast(n);
            const kind = ai(args[0]);
            swr(sid, SHADER + slot * 4 + 0, 1.0);
            swr(sid, SHADER + slot * 4 + 1, if (kind == 35633) 1.0 else 2.0);
            swr(sid, HDR + H_SHADER_N, @floatFromInt(n + 1));
            return n + 1;
        },
        1 => { // shaderSource(shader, prog_base)
            const sh = ai(args[0]);
            if (sh < 1 or sh > 4) return 0;
            const slot: u32 = @intCast(sh - 1);
            const base = ai(args[1]);
            swr(sid, SHADER + slot * 4 + 1, pw(cc, @intCast(@max(base, 0) + 1)));
            swr(sid, SHADER + slot * 4 + 2, @floatFromInt(base));
            swr(sid, HDR + H_PROG_ARR, @floatFromInt(cc));
            return 0;
        },
        2 => { // compileShader
            const sh = ai(args[0]);
            if (sh < 1 or sh > 4) return 0;
            swr(sid, SHADER + (@as(u32, @intCast(sh)) - 1) * 4 + 3, 1.0);
            return 0;
        },
        3 => { // createProgram
            const n = sri(sid, HDR + H_PROG_N);
            if (n < 0 or n >= 4) return 0;
            const slot: u32 = @intCast(n);
            swr(sid, PROG + slot * 4 + 0, 1.0);
            swr(sid, HDR + H_PROG_N, @floatFromInt(n + 1));
            return n + 1;
        },
        4 => { // attachShader(prog, shader)
            const ph = ai(args[0]);
            const sh = ai(args[1]);
            if (ph < 1 or ph > 4 or sh < 1 or sh > 4) return 0;
            const ps: u32 = @intCast(ph - 1);
            const ss: u32 = @intCast(sh - 1);
            const stage = sri(sid, SHADER + ss * 4 + 1);
            if (stage == 1) swr(sid, PROG + ps * 4 + 1, @floatFromInt(sh))
            else swr(sid, PROG + ps * 4 + 2, @floatFromInt(sh));
            return 0;
        },
        5 => { // linkProgram
            const ph = ai(args[0]);
            if (ph < 1 or ph > 4) return 0;
            swr(sid, PROG + (@as(u32, @intCast(ph)) - 1) * 4 + 3, 1.0);
            return 0;
        },
        6 => { // useProgram
            const ph = ai(args[0]);
            swr(sid, HDR + H_PROG, @floatFromInt(ph));
            return 0;
        },
        7, 8 => { // getAttribLocation / getUniformLocation(prog, slot)
            return ai(args[1]);
        },
        9 => { // enableVertexAttribArray(index)
            const idx = ai(args[0]);
            if (idx < 0 or idx >= 8) return 0;
            swr(sid, ATTRIB + @as(u32, @intCast(idx)) * 5 + 0, 1.0);
            return 0;
        },
        10 => { // vertexAttribPointer(index, size, type, norm, stride, offset)
            const idx = ai(args[0]);
            if (idx < 0 or idx >= 8) return 0;
            const ab = ATTRIB + @as(u32, @intCast(idx)) * 5;
            swr(sid, ab + 1, @floatFromInt(ai(args[1])));
            swr(sid, ab + 2, @floatFromInt(ai(args[4])));
            swr(sid, ab + 3, @floatFromInt(ai(args[5])));
            swr(sid, ab + 4, srd(sid, HDR + H_ARRAY_BUF));
            return 0;
        },
        11 => { // uniformMatrix4fv(loc, transpose)
            const loc = ai(args[0]);
            if (loc < 0 or loc >= MAX_UNIFORMS) return 0;
            var k: u32 = 0;
            while (k < 16) : (k += 1) {
                swr(sid, UNIFORM + @as(u32, @intCast(loc)) * 16 + k, srcVal(cc, k));
            }
            return 0;
        },
        12 => { // uniform3f(loc, x, y, z)
            const loc = ai(args[0]);
            if (loc < 0 or loc >= MAX_UNIFORMS) return 0;
            const base = UNIFORM + @as(u32, @intCast(loc)) * 16;
            swr(sid, base + 0, af(args[1]));
            swr(sid, base + 1, af(args[2]));
            swr(sid, base + 2, af(args[3]));
            return 0;
        },
        13 => { // uniform4f
            const loc = ai(args[0]);
            if (loc < 0 or loc >= MAX_UNIFORMS) return 0;
            const base = UNIFORM + @as(u32, @intCast(loc)) * 16;
            swr(sid, base + 0, af(args[1]));
            swr(sid, base + 1, af(args[2]));
            swr(sid, base + 2, af(args[3]));
            swr(sid, base + 3, af(args[4]));
            return 0;
        },
        14, 15 => { // uniform1f / uniform1i
            const loc = ai(args[0]);
            if (loc < 0 or loc >= MAX_UNIFORMS) return 0;
            swr(sid, UNIFORM + @as(u32, @intCast(loc)) * 16, af(args[1]));
            return 0;
        },
        16 => { // clearColor(r,g,b,a)
            swr(sid, HDR + H_CLEAR + 0, af(args[0]));
            swr(sid, HDR + H_CLEAR + 1, af(args[1]));
            swr(sid, HDR + H_CLEAR + 2, af(args[2]));
            swr(sid, HDR + H_CLEAR + 3, af(args[3]));
            return 0;
        },
        17 => { // clear(mask)
            const mask = ai(args[0]);
            if ((mask & 0x4000) != 0) {
                const r = srd(sid, HDR + H_CLEAR + 0);
                const g = srd(sid, HDR + H_CLEAR + 1);
                const b = srd(sid, HDR + H_CLEAR + 2);
                const a = srd(sid, HDR + H_CLEAR + 3);
                var i: u32 = 0;
                while (i < W * H) : (i += 1) {
                    swr(sid, i * 4 + 0, r);
                    swr(sid, i * 4 + 1, g);
                    swr(sid, i * 4 + 2, b);
                    swr(sid, i * 4 + 3, a);
                }
            }
            if ((mask & 0x0100) != 0) {
                var i: u32 = 0;
                while (i < W * H) : (i += 1) swr(sid, DEPTH_BASE + i, 1.0e9);
            }
            return 0;
        },
        18 => { // cap(cap, on)
            const cap_id = ai(args[0]);
            const on = ai(args[1]);
            if (cap_id == 2929) swr(sid, HDR + H_DEPTH_ON, if (on != 0) 1.0 else 0.0)
            else if (cap_id == 2884) swr(sid, HDR + H_CULL_ON, if (on != 0) 1.0 else 0.0);
            return 0;
        },
        19 => { // viewport(x,y,w,h)
            swr(sid, HDR + H_VP + 0, af(args[0]));
            swr(sid, HDR + H_VP + 1, af(args[1]));
            swr(sid, HDR + H_VP + 2, af(args[2]));
            swr(sid, HDR + H_VP + 3, af(args[3]));
            return 0;
        },
        20 => { // drawElements(mode, count, type, offset)
            const count = @max(ai(args[1]), 0);
            const etype = ai(args[2]);
            const offset = @max(ai(args[3]), 0);
            const eh = sri(sid, HDR + H_ELEM_BUF);
            if (eh < 1 or eh > MAX_BUFFERS) return 0;
            const bi: u32 = @intCast(eh - 1);
            const step: u32 = if (etype == 5123) 2 else 4;
            const start: u32 = @as(u32, @intCast(offset)) / step;
            var idxs: [512]u32 = undefined;
            const n: u32 = @min(@as(u32, @intCast(count)), 512);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                const v = srd(sid, BUF_DATA + bi * BUF_STRIDE + start + k);
                idxs[k] = if (v <= 0) 0 else @intFromFloat(v);
            }
            draw(sid, idxs[0..n]);
            return 0;
        },
        21 => { // drawArrays(mode, first, count)
            const first = @max(ai(args[1]), 0);
            const count = @max(ai(args[2]), 0);
            var idxs: [512]u32 = undefined;
            const n: u32 = @min(@as(u32, @intCast(count)), 512);
            var k: u32 = 0;
            while (k < n) : (k += 1) idxs[k] = @intCast(first + @as(i32, @intCast(k)));
            draw(sid, idxs[0..n]);
            return 0;
        },
        22 => { // createBuffer
            const n = sri(sid, HDR + H_BUF_N);
            if (n < 0 or n >= 3) return 0;
            const slot: u32 = @intCast(n);
            swr(sid, BUF_META + slot * 4 + 0, 1.0);
            swr(sid, HDR + H_BUF_N, @floatFromInt(n + 1));
            return n + 1;
        },
        23 => { // bindBuffer(target, handle)
            const target = ai(args[0]);
            const handle = ai(args[1]);
            if (target == 34962) swr(sid, HDR + H_ARRAY_BUF, @floatFromInt(handle))
            else if (target == 34963) swr(sid, HDR + H_ELEM_BUF, @floatFromInt(handle));
            return 0;
        },
        24 => { // bufferData(target, usage) with cc source array
            const target = ai(args[0]);
            const handle = if (target == 34963) sri(sid, HDR + H_ELEM_BUF) else sri(sid, HDR + H_ARRAY_BUF);
            if (handle < 1 or handle > MAX_BUFFERS) return 0;
            const bi: u32 = @intCast(handle - 1);
            const src_id: u32 = cc & 63;
            const cap: u32 = if (src_id < c.MAX_ARRS) @as(u32, c.arr_cap[src_id]) else 0;
            const n: u32 = @min(cap, BUF_STRIDE);
            swr(sid, BUF_META + bi * 4 + 0, 1.0);
            swr(sid, BUF_META + bi * 4 + 1, @floatFromInt(n));
            swr(sid, BUF_META + bi * 4 + 2, @floatFromInt(target));
            var k: u32 = 0;
            while (k < n) : (k += 1) swr(sid, BUF_DATA + bi * BUF_STRIDE + k, srcVal(cc, k));
            return 0;
        },
        25 => { // present
            present(sid);
            return 0;
        },
        else => return 0,
    }
}

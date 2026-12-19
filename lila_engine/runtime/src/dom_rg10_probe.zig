// Slice 4 — Zig @Vector(8, f32) SIMD shader-node probe for RG10 parity.
//
// Reads the raw f32 node packet emitted by `lilac glsl --nodes`, evaluates the
// fragment root over 8 samples in ONE @Vector(8, f32) value per component
// (lanes = samples), and writes 8 packed RG10 words (r10 | g10<<10 | b10<<20 |
// a2<<30) as little-endian u32. scripts/wgsl_frag_rg10.mjs evaluates the
// naga-validated WGSL from the same GLSL with the same fixed lattice; the gate
// asserts byte-exact equality and that a WGSL corruption breaks it.

const std = @import("std");
const Vec8 = @Vector(8, f32);

const V8 = struct { v: [4]Vec8, lanes: u8 };

const SAMPLES_N = [8][3]f32{
    .{ -0.5, -0.5, 0.5 },   .{ 0.5, -0.5, 0.5 },   .{ 0.5, 0.5, 0.5 },    .{ -0.5, 0.5, 0.5 },
    .{ 0.25, 0.5, 0.75 },   .{ -0.75, 0.25, 0.5 }, .{ 0.5, 0.75, 0.25 },  .{ -0.25, 0.5, 0.75 },
};
const SAMPLES_P = [8][3]f32{
    .{ -0.25, 0.5, 0.25 },  .{ 0.25, -0.5, 0.75 }, .{ 0.75, 0.25, -0.5 }, .{ -0.5, -0.25, 0.5 },
    .{ 0.125, 0.25, 0.5 },  .{ -0.75, 0.125, 0.25 }, .{ 0.5, 0.75, -0.25 }, .{ -0.125, 0.5, 0.25 },
};
// Turbo Rush FS mode (arg 3 = "turbo-fs"): vN vec3 + vD scalar, four uniforms.
const SAMPLES_D = [8]f32{ 1.0, 5.0, 10.0, 20.0, 40.0, 60.0, 80.0, 120.0 };

const Ctx = struct {
    words: []const f32,
    n_nodes: u32,
    root: u32,
    vary: [8][4]Vec8,
    uni: [32][4]Vec8,
};

fn pack8(a: [8]f32) Vec8 {
    return @bitCast(a);
}
fn splat(x: f32) Vec8 {
    return @splat(x);
}
fn laneMap(a: Vec8, comptime f: fn (f32) f32) Vec8 {
    var out: [8]f32 = undefined;
    inline for (0..8) |i| out[i] = f(a[i]);
    return pack8(out);
}
fn abs1(x: f32) f32 { return @abs(x); }
fn sqrt1(x: f32) f32 { return @sqrt(@max(x, 0.0)); }
fn floor1(x: f32) f32 { return @floor(x); }
fn ceil1(x: f32) f32 { return @ceil(x); }
fn sin1(x: f32) f32 { return @sin(x); }
fn cos1(x: f32) f32 { return @cos(x); }
fn divSafe(a: Vec8, b: Vec8) Vec8 {
    var out: [8]f32 = undefined;
    inline for (0..8) |i| out[i] = if (b[i] != 0.0) a[i] / b[i] else 0.0;
    return pack8(out);
}

fn lanesOf(code: f32) u8 {
    const v: i32 = @intFromFloat(code);
    return switch (v) { 1 => 2, 2 => 3, 3 => 4, else => 1 };
}
fn nw(ctx: *const Ctx, node: u32, field: u32) f32 {
    const at = 16 + @as(usize, node) * 6 + field;
    if (at >= ctx.words.len) return 0;
    return ctx.words[at];
}
fn child(ctx: *const Ctx, node: u32, field: u32) V8 {
    return evalNode(ctx, @intFromFloat(nw(ctx, node, field)));
}
fn getComp(a: V8, lanes: u8, i: u32) Vec8 {
    if (lanes <= 1) return a.v[0];
    return a.v[@min(i, @as(u32, lanes) - 1)];
}
fn childScalar(ctx: *const Ctx, node_f: f32) Vec8 {
    const c = evalNode(ctx, @intFromFloat(node_f));
    return c.v[0];
}

fn evalNode(ctx: *const Ctx, idx: u32) V8 {
    @setFloatMode(.strict);
    var res: V8 = .{ .v = .{ splat(0), splat(0), splat(0), splat(0) }, .lanes = 1 };
    if (idx >= ctx.n_nodes) return res;
    const op: u32 = @intFromFloat(nw(ctx, idx, 0));
    const lcode = lanesOf(nw(ctx, idx, 1));
    const a = nw(ctx, idx, 2);
    const b = nw(ctx, idx, 3);
    const cc = nw(ctx, idx, 4);
    const d = nw(ctx, idx, 5);
    switch (op) {
        0 => { // CONST1
            res.v[0] = splat(a);
            res.lanes = 1;
        },
        1 => { // UCOMP
            const slot: u32 = @intFromFloat(a);
            const cell: u32 = @intFromFloat(b);
            if (slot < 32) res.v[0] = ctx.uni[slot][cell];
            res.lanes = 1;
        },
        2 => { // ATTRIB (unused by fragment parity)
            res.lanes = lcode;
        },
        3 => { // VARYING
            const slot: u32 = @intFromFloat(a);
            res.lanes = lcode;
            if (slot < 8) {
                var i: u32 = 0;
                while (i < lcode) : (i += 1) res.v[i] = ctx.vary[slot][i];
            }
        },
        4, 5, 6, 7 => { // ADD SUB MUL DIV
            const av = child(ctx, idx, 2);
            const bv = child(ctx, idx, 3);
            res.lanes = lcode;
            var i: u32 = 0;
            while (i < lcode) : (i += 1) {
                const x = getComp(av, av.lanes, i);
                const y = getComp(bv, bv.lanes, i);
                res.v[i] = switch (op) {
                    4 => x + y,
                    5 => x - y,
                    6 => x * y,
                    else => divSafe(x, y),
                };
            }
        },
        8 => { // NEG
            const av = child(ctx, idx, 2);
            res.lanes = lcode;
            var i: u32 = 0;
            while (i < lcode) : (i += 1) res.v[i] = splat(0) - getComp(av, av.lanes, i);
        },
        9 => { // DOT
            const av = child(ctx, idx, 2);
            const bv = child(ctx, idx, 3);
            const n = @min(@as(u32, av.lanes), @as(u32, bv.lanes));
            var acc = splat(0);
            var i: u32 = 0;
            while (i < n) : (i += 1) acc = acc + (av.v[i] * bv.v[i]);
            res.v[0] = acc;
            res.lanes = 1;
        },
        10 => { // NORMALIZE
            const av = child(ctx, idx, 2);
            const n = @max(@as(u32, av.lanes), 1);
            var s = splat(0);
            var i: u32 = 0;
            while (i < n) : (i += 1) s = s + (av.v[i] * av.v[i]);
            const l = laneMap(s, sqrt1);
            res.lanes = lcode;
            i = 0;
            while (i < lcode) : (i += 1) res.v[i] = divSafe(getComp(av, av.lanes, i), l);
        },
        11 => { // LENGTH
            const av = child(ctx, idx, 2);
            var s = splat(0);
            var i: u32 = 0;
            while (i < @max(@as(u32, av.lanes), 1)) : (i += 1) s = s + (av.v[i] * av.v[i]);
            res.v[0] = laneMap(s, sqrt1);
            res.lanes = 1;
        },
        12, 13 => { // MAX MIN
            const av = child(ctx, idx, 2);
            const bv = child(ctx, idx, 3);
            res.lanes = lcode;
            var i: u32 = 0;
            while (i < lcode) : (i += 1) {
                const x = getComp(av, av.lanes, i);
                const y = getComp(bv, bv.lanes, i);
                res.v[i] = if (op == 12) @max(x, y) else @min(x, y);
            }
        },
        14 => { // CLAMP
            const av = child(ctx, idx, 2);
            const bv = child(ctx, idx, 3);
            const cv = child(ctx, idx, 4);
            res.lanes = lcode;
            var i: u32 = 0;
            while (i < lcode) : (i += 1) {
                const x = getComp(av, av.lanes, i);
                const lo = getComp(bv, bv.lanes, i);
                const hi = getComp(cv, cv.lanes, i);
                res.v[i] = @min(@max(x, lo), hi);
            }
        },
        15 => { // MIX
            const av = child(ctx, idx, 2);
            const bv = child(ctx, idx, 3);
            const tv = child(ctx, idx, 4);
            res.lanes = lcode;
            var i: u32 = 0;
            while (i < lcode) : (i += 1) {
                const x = getComp(av, av.lanes, i);
                const y = getComp(bv, bv.lanes, i);
                const t = getComp(tv, tv.lanes, i);
                res.v[i] = (x * (splat(1) - t)) + (y * t);
            }
        },
        16, 17, 18, 20, 21, 22 => { // SIN COS ABS SQRT FLOOR CEIL
            const av = child(ctx, idx, 2);
            res.lanes = lcode;
            var i: u32 = 0;
            while (i < lcode) : (i += 1) {
                const x = getComp(av, av.lanes, i);
                res.v[i] = switch (op) {
                    16 => laneMap(x, sin1),
                    17 => laneMap(x, cos1),
                    18 => laneMap(x, abs1),
                    20 => laneMap(x, sqrt1),
                    21 => laneMap(x, floor1),
                    else => laneMap(x, ceil1),
                };
            }
        },
        19 => { // POW (not in parity shader)
            res.lanes = lcode;
        },
        23 => { // COMP
            const av = child(ctx, idx, 2);
            const ci: u32 = @intFromFloat(b);
            res.v[0] = getComp(av, av.lanes, ci);
            res.lanes = 1;
        },
        24 => { // VEC2
            res.lanes = 2;
            res.v[0] = childScalar(ctx, a);
            res.v[1] = childScalar(ctx, b);
        },
        25 => { // VEC3
            res.lanes = 3;
            res.v[0] = childScalar(ctx, a);
            res.v[1] = childScalar(ctx, b);
            res.v[2] = childScalar(ctx, cc);
        },
        26 => { // VEC4
            res.lanes = 4;
            res.v[0] = childScalar(ctx, a);
            res.v[1] = childScalar(ctx, b);
            res.v[2] = childScalar(ctx, cc);
            res.v[3] = childScalar(ctx, d);
        },
        27 => { // FRAGCOORD
            res.lanes = 1;
        },
        else => {},
    }
    return res;
}

fn quant10(x: f32) u32 {
    const cl = @min(@max(x, 0.0), 1.0);
    const q = @floor((cl * 1023.0) + 0.5);
    return @intFromFloat(q);
}

pub fn main(init: std.process.Init) !void {
    @setFloatMode(.strict);
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        std.debug.print("usage: dom_rg10_probe <nodes.bin> <out.bin>\n", .{});
        return error.Usage;
    }
    const turbo_fs = args.len >= 4 and std.mem.eql(u8, args[3], "turbo-fs");
    const dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    var buf: [65536]u8 = undefined;
    const raw = dir.readFile(io, args[1], &buf) catch |e| {
        std.debug.print("dom_rg10_probe: read failed: {}\n", .{e});
        return e;
    };
    const nwords = raw.len / 4;
    if (nwords < 16) return error.ShortPacket;
    const words = try arena.alloc(f32, nwords);
    for (0..nwords) |i| {
        words[i] = @bitCast(std.mem.readInt(u32, raw[i * 4 ..][0..4], .little));
    }
    if (words[0] != 7.0 or words[1] != 2.0) {
        std.debug.print("dom_rg10_probe: not a fragment node packet\n", .{});
        return error.BadPacket;
    }
    const ctx = Ctx{
        .words = words,
        .n_nodes = @intFromFloat(words[2]),
        .root = @intFromFloat(words[4]),
        .vary = blk: {
            var v: [8][4]Vec8 = [_][4]Vec8{[_]Vec8{splat(0)} ** 4} ** 8;
            var ci: usize = 0;
            while (ci < 3) : (ci += 1) {
                var nc: [8]f32 = undefined;
                var pc: [8]f32 = undefined;
                var s2: usize = 0;
                while (s2 < 8) : (s2 += 1) {
                    nc[s2] = SAMPLES_N[s2][ci];
                    pc[s2] = SAMPLES_P[s2][ci];
                }
                v[0][ci] = pack8(nc);
                v[1][ci] = pack8(pc);
            }
            if (turbo_fs) {
                var ds: [8]f32 = undefined;
                for (0..8) |si| ds[si] = SAMPLES_D[si];
                v[1][0] = pack8(ds);
                v[1][1] = splat(0);
                v[1][2] = splat(0);
            }
            break :blk v;
        },
        .uni = blk: {
            var u: [32][4]Vec8 = [_][4]Vec8{[_]Vec8{splat(0)} ** 4} ** 32;
            if (turbo_fs) {
                const cols = [4][4]f32{
                    .{ 0.8, 0.35, 0.25, 0.0 }, // uColor
                    .{ 0.42, 0.8, 0.5, 0.0 }, // uLight
                    .{ 0.62, 0.85, 0.96, 0.0 }, // uFogC
                    .{ 20.0, 120.0, 0.0, 0.0 }, // uFog
                };
                for (0..4) |sl| for (0..4) |ci| { u[sl][ci] = splat(cols[sl][ci]); };
            } else {
                const color = [3]f32{ 0.5, 0.75, 0.25 };
                var ci: usize = 0;
                while (ci < 3) : (ci += 1) u[0][ci] = splat(color[ci]);
                u[1][0] = splat(0.5);
            }
            break :blk u;
        },
    };
    const out = evalNode(&ctx, ctx.root);
    var ob: [8 * 4]u8 = undefined;
    inline for (0..8) |si| {
        const r = out.v[0][si];
        const g = out.v[1][si];
        const b = out.v[2][si];
        const word: u32 = (quant10(r) & 1023) | ((quant10(g) & 1023) << 10) |
            ((quant10(b) & 1023) << 20) | (3 << 30);
        std.mem.writeInt(u32, ob[si * 4 ..][0..4], word, .little);
    }
    try dir.writeFile(io, .{ .sub_path = args[2], .data = &ob });
    const first = std.mem.readInt(u32, ob[0..4], .little);
    std.debug.print("dom_v8_rg10: samples=8 first=0x{X}\n", .{first});
}

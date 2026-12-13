//! ============================================================================
//! test_render_gen.zig — the OPT_RENDER gate (RG1–RG7).
//!
//! THE QUESTION THIS SUITE ANSWERS: does the AOT path (the emitter's
//! generated_renderer.zig, specialized for one manifest) produce the SAME
//! pixels as the interpreter path (runtime/src/mosaic.zig, the generic
//! analytic module every .lila cart has used) for the SAME render calls?
//!
//! Both modules expose the drop-in API (buildTable / prepFrame /
//! planFrameInto / buildBinsPlanned / renderTilePackedVec / traceWorld), so
//! this suite feeds each of them the SAME PrimSpec rows, camera and camera
//! position, renders the same tiles, and compares the Hit buffers:
//!
//!   RG1  geometry is BYTE-IDENTICAL: t, id, zq and the three normal lanes
//!        agree bit-for-bit over every pixel (plain and prims fixtures;
//!        styled fixtures compare geometry too — style may change colour,
//!        never the surface that produced it)
//!   RG2  bins coverage: every prim the generic trace can hit on a pixel is
//!        in that pixel's tile list of the AOT module (the specialized
//!        exact-conic bound is conservative)
//!   RG3  the style plane: a styled manifest's colour channels DIFFER from
//!        the generic glow accumulation BY DESIGN (the fused final colour);
//!        the suite pins that the difference is colour-only
//!   RG4  a no-style manifest's glow channels are bit-identical (the legacy
//!        accumulation)
//!   RG5  the manifest is the contract: a kind byte outside the declared
//!        set is a loud BadSpec, not a wrong pixel
//!   RG6  the extern row layouts cross-pin against mosaic.zig
//!   RG7  determinism: the AOT frame twice is byte-identical
//!
//! Run: (cd runtime && zig test src/test_render_gen.zig -lc)
//! ============================================================================
const std = @import("std");
const mosaic = @import("mosaic.zig");

// the eight committed fixtures (render_gate.sh step 4 copies them in)
const gen_plain = @import("render_gen_plain_fixture.zig");
const gen_prims = @import("render_gen_prims_fixture.zig");
const gen_style = @import("render_gen_fixture.zig");
const gen_w3 = @import("render_gen_w3_fixture.zig");
const gen_mat = @import("render_gen_mat_fixture.zig");
const gen_split = @import("render_gen_split_fixture.zig");
const gen_packed = @import("render_gen_packed_fixture.zig");
const gen_soa = @import("render_gen_soa_fixture.zig");

const MAXP = 64; // row capacity (every fixture's plane cap is larger)
const N_PLAIN = 13; // 9 spheres + 4 glows
const N_PRIMS = 13; // the same scene, first 3 rows replaced by capsule+2 boxes
const W = 64;
const H = 64;
const NTX = 2;
const NTY = 2;

/// One render call in a module-agnostic form. Both modules share the
/// PrimSpec field names (ABI-stable), so each side builds its own rows from
/// these descriptions: SAME render calls, two implementations.
const Desc = struct {
    kind: u8 = 0,
    cx: f32 = 0,
    cy: f32 = 0,
    cz: f32 = 0,
    a: f32 = 1,
    b: f32 = 1,
    c: f32 = 1,
    z0: f32 = -1,
    z1: f32 = 1,
    rgba: u32 = 0xFFFFFFFF,
};

/// prep + plan for one module (the tables are caller-owned).
fn listModule(comptime M: type, s: anytype) void {
    const tab = M.PrimTable{ .hot = s.hot[0..s.n], .cold = s.cold[0..s.n] };
    M.prepFrame(&tab, s.cam_pos, s.prep[0..s.n]);
    M.planFrameInto(&tab, s.prep[0..s.n], &s.cam, s.cam_pos, s.order[0..s.n], s.ranges[0..s.n]);
}

/// A whole frame through one module: build, prep, plan, bins, tiles.
fn Renderer(comptime M: type) type {
    return struct {
        const Self = @This();
        hot: [MAXP]M.HotRow = undefined,
        cold: [MAXP]M.ColdRow = undefined,
        prep: [MAXP]M.Prep = undefined,
        order: [MAXP]u16 = undefined,
        ranges: [MAXP]?M.TileRange = undefined,
        counts: [NTX * NTY]u16 = undefined,
        offsets: [NTX * NTY + 1]u32 = undefined,
        flat: [MAXP * NTX * NTY]u16 = undefined,
        cam: M.Camera = undefined,
        cam_pos: [3]f32 = .{ 0, 0, 0 },
        n: u32 = 0,

        fn init(descs: []const Desc, cam_pos: [3]f32) !Self {
            var s = Self{};
            s.n = @intCast(descs.len);
            s.cam = .{ .w = W, .h = H, .ut = 0.72, .vt = 0.72 };
            s.cam_pos = cam_pos;
            var specs: [MAXP]M.PrimSpec = undefined;
            for (descs, 0..) |d, i| {
                specs[i] = .{
                    .cx = d.cx,
                    .cy = d.cy,
                    .cz = d.cz,
                    // L4: a sphere's quaternion cannot change its geometry;
                    // the specialized prep stores identity rows, so both
                    // sides get the identity quat (the same render call).
                    .qw = 1,
                    .a = d.a,
                    .b = d.b,
                    .c = d.c,
                    .z0 = d.z0,
                    .z1 = d.z1,
                    .kind = @enumFromInt(d.kind),
                    .rgba = d.rgba,
                };
            }
            try M.buildTable(specs[0..s.n], s.hot[0..s.n], s.cold[0..s.n]);
            listModule(M, &s);
            return s;
        }

        /// A second instance over the same rows (the determinism arm).
        fn refill(self: *Self) !Self {
            var s = Self{};
            s.hot = self.hot;
            s.cold = self.cold;
            s.prep = self.prep;
            s.order = self.order;
            s.ranges = self.ranges;
            s.n = self.n;
            s.cam = self.cam;
            s.cam_pos = self.cam_pos;
            return s;
        }

        fn table(self: *Self) M.PrimTable {
            return .{ .hot = self.hot[0..self.n], .cold = self.cold[0..self.n] };
        }

        /// Build the CSR bins over the cached ranges (into THIS struct's
        /// buffers; the returned Bins holds slices, never copies).
        fn makeBins(self: *Self) M.Bins {
            var bins = M.Bins{ .counts = self.counts[0..], .offsets = self.offsets[0..], .flat = self.flat[0..] };
            const plan = M.DrawPlan{ .order = self.order[0..self.n], .ranges = self.ranges[0..self.n] };
            M.buildBinsPlanned(&plan, &self.cam, &bins) catch unreachable;
            return bins;
        }

        /// Render the whole W x H frame; out must hold W*H hits.
        fn render(self: *Self, out: []M.Hit) void {
            const tab = self.table();
            var bins = self.makeBins();
            @memset(out, M.Hit{});
            var ty: u32 = 0;
            while (ty < NTY) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < NTX) : (tx += 1) {
                    const t = ty * NTX + tx;
                    const npx = @min(@as(u32, 32), W - tx * 32);
                    const npy = @min(@as(u32, 32), H - ty * 32);
                    var tile: [32 * 32]M.Hit = undefined;
                    M.renderTilePackedVec(&tab, self.prep[0..self.n], &self.cam, tx, ty, bins.list(t), tile[0..], null);
                    var y: u32 = 0;
                    while (y < npy) : (y += 1) {
                        var x: u32 = 0;
                        while (x < npx) : (x += 1) {
                            out[(ty * 32 + y) * W + tx * 32 + x] = tile[y * npx + x];
                        }
                    }
                }
            }
        }
    };
}

fn eqBits(a: f32, b: f32) bool {
    return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
}

const Diff = struct {
    geometry: usize = 0,
    colour: usize = 0,
    first: ?struct { px: usize, what: []const u8, a: u64, b: u64 } = null,
};

fn compareHits(comptime M: type, ref: []const mosaic.Hit, got: []const M.Hit, diff: *Diff) void {
    for (ref, got, 0..) |r, g, px| {
        if (r.id != g.id or r.zq != g.zq or !eqBits(r.t, g.t) or
            !eqBits(r.nx, g.nx) or !eqBits(r.ny, g.ny) or !eqBits(r.nz, g.nz))
        {
            diff.geometry += 1;
            if (diff.first == null) {
                const what: []const u8 = if (r.id != g.id) "id" else if (r.zq != g.zq) "zq" else if (!eqBits(r.t, g.t)) "t" else "normal";
                const a: u64 = if (r.id != g.id) r.id else if (r.zq != g.zq) r.zq else @as(u64, @as(u32, @bitCast(r.t)));
                const b: u64 = if (r.id != g.id) g.id else if (r.zq != g.zq) g.zq else @as(u64, @as(u32, @bitCast(g.t)));
                diff.first = .{ .px = px, .what = what, .a = a, .b = b };
            }
        }
        if (!eqBits(r.gr, g.gr) or !eqBits(r.gg, g.gg) or !eqBits(r.gb, g.gb) or !eqBits(r.ga, g.ga)) {
            diff.colour += 1;
        }
    }
}

fn scenePlain() [MAXP]Desc {
    var d: [MAXP]Desc = .{Desc{}} ** MAXP;
    var n: usize = 0;
    var y: i32 = -1;
    while (y <= 1) : (y += 1) {
        var x: i32 = -1;
        while (x <= 1) : (x += 1) {
            d[n] = .{
                .kind = 0,
                .cx = @as(f32, @floatFromInt(x)) * 0.9,
                .cy = @as(f32, @floatFromInt(y)) * 0.9,
                .cz = 3.0 + @as(f32, @floatFromInt(x + y)) * 0.25,
                .a = 0.42,
                .b = 0.42,
                .c = 0.42,
                .rgba = 0xFF80C040,
            };
            n += 1;
        }
    }
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        d[n] = .{
            .kind = 7,
            .cx = -1.2 + @as(f32, @floatFromInt(i)) * 0.8,
            .cy = 0.4,
            .cz = 6.0,
            .a = 0.6,
            .b = 0.6,
            .c = 1.5,
            .rgba = 0x4020C0FF,
        };
        n += 1;
    }
    return d;
}

fn scenePrims() [MAXP]Desc {
    var d: [MAXP]Desc = scenePlain();
    // a capsule (kind 8, a == b enforced) + two boxes (kind 5) replace the
    // first three sphere rows, so the scene stays 16 prims
    d[0] = .{ .kind = 8, .cx = 0.0, .cy = -0.5, .cz = 4.0, .a = 0.25, .b = 0.25, .c = 0.25, .z0 = -0.8, .z1 = 0.8, .rgba = 0xFF40C0C0 };
    d[1] = .{ .kind = 5, .cx = -1.5, .cy = 1.1, .cz = 4.5, .a = 0.35, .b = 0.25, .c = 0.2, .rgba = 0xFFC04040 };
    d[2] = .{ .kind = 5, .cx = 1.5, .cy = 1.1, .cz = 4.5, .a = 0.3, .b = 0.3, .c = 0.3, .rgba = 0xFF40C040 };
    return d;
}

fn runPair(comptime AOT: type, descs: []const Desc, cam_pos: [3]f32, out_r: []mosaic.Hit, out_g: []AOT.Hit) !void {
    var r = try Renderer(mosaic).init(descs, cam_pos);
    var g = try Renderer(AOT).init(descs, cam_pos);
    r.render(out_r);
    g.render(out_g);
}

// ---------------------------------------------------------------------------
// RG6 — the extern layouts cross-pin to mosaic.zig
// ---------------------------------------------------------------------------
test "RG6 layout cross-pins (the ABI rows match mosaic.zig)" {
    comptime {
        if (@sizeOf(gen_plain.HotRow) != @sizeOf(mosaic.HotRow)) @compileError("HotRow size");
        if (@sizeOf(gen_plain.ColdRow) != @sizeOf(mosaic.ColdRow)) @compileError("ColdRow size");
        if (@sizeOf(gen_plain.Prep) != @sizeOf(mosaic.Prep)) @compileError("Prep size");
        if (@sizeOf(gen_plain.Hit) != @sizeOf(mosaic.Hit)) @compileError("Hit size");
        if (@sizeOf(gen_plain.Stats) != @sizeOf(mosaic.Stats)) @compileError("Stats size");
        if (@offsetOf(gen_plain.ColdRow, "kind") != @offsetOf(mosaic.ColdRow, "kind")) @compileError("ColdRow.kind");
        if (@offsetOf(gen_plain.HotRow, "rb") != @offsetOf(mosaic.HotRow, "rb")) @compileError("HotRow.rb");
        if (@offsetOf(gen_plain.Hit, "gr") != @offsetOf(mosaic.Hit, "gr")) @compileError("Hit.gr");
    }
    std.debug.print("RENDER RG6 layouts: HotRow={d} ColdRow={d} Prep={d} Hit={d} Stats={d} bytes (identical)\n", .{
        @sizeOf(gen_plain.HotRow),
        @sizeOf(gen_plain.ColdRow),
        @sizeOf(gen_plain.Prep),
        @sizeOf(gen_plain.Hit),
        @sizeOf(gen_plain.Stats),
    });
}

// ---------------------------------------------------------------------------
// RG1 / RG4 — no-style fixtures: FULL byte identity against the interpreter
// ---------------------------------------------------------------------------
test "RG1+RG4 plain manifest: geometry and glow channels are byte-identical" {
    const d = scenePlain();
    const n = N_PLAIN;
    var ref: [W * H]mosaic.Hit = undefined;
    var got: [W * H]gen_plain.Hit = undefined;
    try runPair(gen_plain, d[0..n], .{ 0, 0, 0 }, &ref, &got);
    var diff = Diff{};
    compareHits(gen_plain, &ref, &got, &diff);
    if (diff.first) |f| std.debug.print("RENDER DIFF plain px={d} lane={s} interp={x} aot={x}\n", .{ f.px, f.what, f.a, f.b });
    try std.testing.expectEqual(@as(usize, 0), diff.geometry);
    try std.testing.expectEqual(@as(usize, 0), diff.colour);
    std.debug.print("RENDER AOT vs INTERP draws={d} prims={d} bytes=equal (geometry+glow)\n", .{ W * H, n });
}

test "RG1 prims manifest: sphere+capsule+box+glow, geometry byte-identical" {
    const d = scenePrims();
    const n = N_PRIMS;
    var ref: [W * H]mosaic.Hit = undefined;
    var got: [W * H]gen_prims.Hit = undefined;
    try runPair(gen_prims, d[0..n], .{ 0, 0, 0 }, &ref, &got);
    var diff = Diff{};
    compareHits(gen_prims, &ref, &got, &diff);
    if (diff.first) |f| std.debug.print("RENDER DIFF prims px={d} lane={s} interp={x} aot={x}\n", .{ f.px, f.what, f.a, f.b });
    try std.testing.expectEqual(@as(usize, 0), diff.geometry);
    try std.testing.expectEqual(@as(usize, 0), diff.colour);
    std.debug.print("RENDER AOT vs INTERP draws={d} prims={d} kinds=sphere+capsule+box+glow bytes=equal\n", .{ W * H, n });
}

// ---------------------------------------------------------------------------
// RG3 — styled fixtures: geometry identical, colour differs by design
// ---------------------------------------------------------------------------
fn styledCase(comptime AOT: type, name: []const u8) !void {
    const d = scenePlain();
    const n = N_PLAIN;
    var ref: [W * H]mosaic.Hit = undefined;
    var got: [W * H]AOT.Hit = undefined;
    try runPair(AOT, d[0..n], .{ 0, 0, 0 }, &ref, &got);
    var diff = Diff{};
    compareHits(AOT, &ref, &got, &diff);
    if (diff.first) |f| std.debug.print("RENDER DIFF {s} px={d} lane={s} interp={x} aot={x}\n", .{ name, f.px, f.what, f.a, f.b });
    try std.testing.expectEqual(@as(usize, 0), diff.geometry);
    std.debug.print("RENDER AOT vs INTERP {s}: geometry=equal on {d} px, colour differs by design on {d} px (the fused style plane)\n", .{ name, W * H, diff.colour });
}

test "RG3 styled manifests: style changes colour only" {
    try styledCase(gen_style, "style/toon");
    try styledCase(gen_w3, "w3/fog+quantize");
    try styledCase(gen_mat, "mat/rim");
    try styledCase(gen_split, "split");
    try styledCase(gen_packed, "packed");
    try styledCase(gen_soa, "soa");
}

// ---------------------------------------------------------------------------
// RG2 — bins coverage: no interpolated hit is missing from the AOT list
// ---------------------------------------------------------------------------
test "RG2 bins coverage (every generic hit is in the AOT tile list)" {
    const d = scenePlain();
    const n = N_PLAIN;
    var g = try Renderer(gen_plain).init(d[0..n], .{ 0, 0, 0 });
    var gbins = g.makeBins();
    const gtab = g.table();
    var r = try Renderer(mosaic).init(d[0..n], .{ 0, 0, 0 });
    const rtab = r.table();
    _ = &gtab;
    var misses: usize = 0;
    var checked: usize = 0;
    var y: u32 = 0;
    while (y < H) : (y += 1) {
        var x: u32 = 0;
        while (x < W) : (x += 1) {
            const u = -g.cam.ut + (2.0 * g.cam.ut / @as(f32, W)) * (@as(f32, @floatFromInt(x)) + 0.5);
            const v = g.cam.vt - (2.0 * g.cam.vt / @as(f32, H)) * (@as(f32, @floatFromInt(y)) + 0.5);
            const t = (y / 32) * NTX + (x / 32);
            const list = gbins.list(t);
            var id: u32 = 0;
            while (id < n) : (id += 1) {
                if (rtab.cold[id].kind == .glow) continue; // additive, never a surface
                if (mosaic.traceWorld(&r.table(), r.prep[0..n], id, u, v, 1.0)) |tr| {
                    // the pixel loop's visible interval: a hit outside
                    // (S_NEAR, S_FAR) is culled BEFORE binning is even asked
                    // for the prim, so it is not a coverage miss
                    if (!(tr.t > mosaic.MOSAIC_S_NEAR and tr.t < mosaic.MOSAIC_S_FAR)) continue;
                    checked += 1;
                    var found = false;
                    for (list) |e| {
                        if (e == id) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) misses += 1;
                }
            }
        }
    }
    std.debug.print("RENDER RG2 bins: {d} hit pixels checked, {d} missing from the AOT lists\n", .{ checked, misses });
    try std.testing.expectEqual(@as(usize, 0), misses);
}

// ---------------------------------------------------------------------------
// RG7 — determinism: the AOT frame twice
// ---------------------------------------------------------------------------
test "RG7 determinism (the AOT frame twice is byte-identical)" {
    const d = scenePlain();
    const n = N_PLAIN;
    var a = try Renderer(gen_plain).init(d[0..n], .{ 0, 0, 0 });
    var b = try a.refill();
    var oa: [W * H]gen_plain.Hit = undefined;
    var ob: [W * H]gen_plain.Hit = undefined;
    a.render(&oa);
    b.render(&ob);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&oa), std.mem.sliceAsBytes(&ob));
    std.debug.print("RENDER RG7 determinism: {d} bytes identical on a second frame\n", .{W * H * @sizeOf(gen_plain.Hit)});
}

// ---------------------------------------------------------------------------
// RG5 — the manifest is the contract: a foreign kind byte is a loud BadSpec
// ---------------------------------------------------------------------------
test "RG5 a kind byte outside the manifest is refused" {
    var specs: [1]gen_plain.PrimSpec = .{.{ .kind = .cylinder, .a = 1, .b = 1, .c = 1 }};
    var hot: [1]gen_plain.HotRow = undefined;
    var cold: [1]gen_plain.ColdRow = undefined;
    try std.testing.expectError(error.BadSpec, gen_plain.buildTable(&specs, &hot, &cold));
    // the interpreter accepts it — the refusal is the MANIFEST's, not a bug
    var mspecs: [1]mosaic.PrimSpec = .{.{ .kind = .cylinder, .a = 1, .b = 1, .c = 1 }};
    var mh: [1]mosaic.HotRow = undefined;
    var mc: [1]mosaic.ColdRow = undefined;
    try mosaic.buildTable(&mspecs, &mh, &mc);
    std.debug.print("RENDER RG5 contract: AOT refuses cylinder (BadSpec), interpreter accepts it\n", .{});
}

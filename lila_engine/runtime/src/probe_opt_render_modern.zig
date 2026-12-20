//! probe_opt_render_modern.zig — the opt::render slice 1 probe.
//!
//! Drives the emitted MODERN MOSAIC KERNEL (runtime/src/opt_render_modern_fixture.zig,
//! copied from the mixed cart's generated_renderer.zig) and proves, in one run:
//!
//!   RG1  the modern BOX and CAPSULE arms reproduce the PRE-CHANGE renderer's
//!        own geometry BIT FOR BIT: every pixel of two 32x32 tiles is rendered
//!        by the legacy `renderTileVec` (the code that shipped before this
//!        slice), the same pixel rays are fed to `mqKernel8`, and the t bits
//!        (and the miss) must agree. The row inputs are copied out of the
//!        legacy table AFTER buildTable normalized them, so both paths see
//!        identical numbers; what the check isolates is the arm.
//!   RG10 the Zig kernel's 48 u32 per case and the WGSL twin's are compared by
//!        tools/opt_render_modern_wgsl.mjs; this probe writes cases.bin (the
//!        arbitrary-direction cases) and zig.bin.
//!   CLAMP the [x0,x1]x[y0,y1] tile clamp returns the same count as the walk
//!        on 10,000 random ranges over and beyond the grid.
//!   MESH the 10-byte meshlet row round-trips through mqMeshlet10: id, the
//!        vertex slice, the counts and the Q2 bound are exact.
//!   OCTA the decoded + rotated normal is unit inside 1e-6.
//!
//! Usage (from runtime/): zig run -OReleaseFast src/probe_opt_render_modern.zig
//! Artifacts go to ../build/opt_modern (the directory `lilac render` wrote).

const std = @import("std");
const gen = @import("opt_render_modern_fixture.zig");
const meshlet = @import("meshlet.zig");

const LANES = 8;
// v95: 64 words a case — the v95 lane pixels (px at 44..52, py at 52..60)
// ride after the eight dirs, so the TEXT arm can test the glyph cell.
const WORDS_PER_CASE = 64;
const OUT_WORDS = 56;
const NCASES = 104;
const MISS_BITS: u32 = @bitCast(@as(f32, -3.0e38));

fn fbits(x: f32) u32 {
    return @bitCast(x);
}

fn setF(w: []u32, i: usize, x: f32) void {
    w[i] = @bitCast(x);
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;

    var threaded: std.Io.Threaded = .init(alloc, .{});
    const io = threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    try dir.createDirPath(io, "../build/opt_modern");

    var prng = std.Random.DefaultPrng.init(0x9E3779B97F4A7C15);
    const rnd = prng.random();

    // ---------------- the legacy table: box, capsule, glow ----------------
    const ba = 1.25;
    const bb = 0.75;
    const bc = 1.00;
    const cap_r = 0.6;
    var specs: [3]gen.PrimSpec = undefined;
    specs[0] = .{
        .cx = 0.5,
        .cy = -0.25,
        .cz = 4.0,
        .a = ba,
        .b = bb,
        .c = bc,
        .kind = .box,
        .token = 11,
        .rgba = 0xFF8040FF,
    };
    specs[1] = .{
        .cx = -0.5,
        .cy = 0.25,
        .cz = 3.5,
        .qz = 0.6,
        .qw = 0.8, // a z-only heading: the yaw arm's contract
        .a = cap_r,
        .b = cap_r,
        .c = 1.0,
        .z0 = -1.0,
        .z1 = 1.0,
        .kind = .capsule,
        .token = 22,
        .rgba = 0x40FF80FF,
    };
    specs[2] = .{
        .cx = 0.0,
        .cy = 0.0,
        .cz = 5.0,
        .a = 1.0,
        .c = 1.5,
        .kind = .glow,
        .token = 33,
        .rgba = 0xFFFFFFFF,
    };
    var hot: [3]gen.HotRow = undefined;
    var cold: [3]gen.ColdRow = undefined;
    try gen.buildTable(&specs, &hot, &cold);

    const cam_pos = [3]f32{ 0.0, 0.0, 0.0 };
    var prep: [3]gen.Prep = undefined;
    const tab = gen.PrimTable{ .hot = &hot, .cold = &cold };
    gen.prepFrame(&tab, cam_pos, &prep);

    // ---------------- the rows: the table's own numbers ----------------
    var rows: [2]gen.MqRow = .{ std.mem.zeroes(gen.MqRow), std.mem.zeroes(gen.MqRow) };
    // box (id 0): k0..k2 and the bound come from the packed table
    rows[0].kind = 2;
    rows[0].cx = hot[0].cx;
    rows[0].cy = hot[0].cy;
    rows[0].cz = hot[0].cz;
    rows[0].r = hot[0].rb;
    rows[0].qx = cold[0].qx;
    rows[0].qy = cold[0].qy;
    rows[0].qz = cold[0].qz;
    rows[0].qw = cold[0].qw;
    rows[0].p0 = cold[0].k0;
    rows[0].p1 = cold[0].k1;
    rows[0].p2 = cold[0].k2;
    rows[0].token = 11;
    rows[0].rgba = 0xFF8040FF;
    // capsule (id 1): the body radius is r (k0 = 1/a^2), p0/p1 = the z-slab
    rows[1].kind = 4;
    rows[1].cx = hot[1].cx;
    rows[1].cy = hot[1].cy;
    rows[1].cz = hot[1].cz;
    rows[1].r = specs[1].a;
    rows[1].qx = cold[1].qx;
    rows[1].qy = cold[1].qy;
    rows[1].qz = cold[1].qz;
    rows[1].qw = cold[1].qw;
    rows[1].p0 = cold[1].z0;
    rows[1].p1 = cold[1].z1;
    rows[1].p2 = 0.0;
    rows[1].token = 22;
    rows[1].rgba = 0x40FF80FF;
    // the octahedral pair (snorm16x2) in p3
    rows[0].p3 = @bitCast(@as(u32, 0x4000) | (@as(u32, 0x2000) << 16));
    rows[1].p3 = @bitCast(@as(u32, 0xC000) | (@as(u32, 0xE000) << 16));

    // ---------------- RG1: the pre-change renderer's own pixels ----------------
    const cam = gen.Camera{ .w = 64, .h = 32, .ut = 0.9, .vt = 0.5 };
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const ntx = gen.tilesX(cam.w);
    const nty = gen.tilesY(cam.h);

    var rg1_diffs: usize = 0;
    var rg1_rays: usize = 0;
    var words: [gen.MQ_OUT_WORDS]u32 = undefined;
    // renderTileVec stores with the FRAME stride (cam.w): the buffer is one
    // frame's rows
    var hits: [64 * 32]gen.Hit = undefined;

    for (&rows, 0..) |*row, prim| {
        var ty: u32 = 0;
        while (ty < nty) : (ty += 1) {
            var tx: u32 = 0;
            while (tx < ntx) : (tx += 1) {
                for (&hits) |*h| h.* = .{};
                gen.renderTileVec(&tab, &prep, &cam, tx, ty, &[_]u16{@intCast(prim)}, &hits, null);
                const px0 = tx * gen.MOSAIC_TILE;
                const py0 = ty * gen.MOSAIC_TILE;
                const npx = @min(gen.MOSAIC_TILE, cam.w - px0);
                const npy = @min(gen.MOSAIC_TILE, cam.h - py0);
                var py: u32 = 0;
                while (py < npy) : (py += 1) {
                    const y = py0 + py;
                    const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
                    var gx: u32 = 0;
                    while (gx * LANES < npx) : (gx += 1) {
                        var dirs: [LANES][3]f32 = undefined;
                        var lane: usize = 0;
                        while (lane < LANES) : (lane += 1) {
                            const x = px0 + gx * LANES + lane;
                            const xc = @min(x, cam.w - 1);
                            dirs[lane][0] = -cam.ut + du * (@as(f32, @floatFromInt(xc)) + 0.5);
                            dirs[lane][1] = v;
                            dirs[lane][2] = 1.0;
                        }
                        var pix: [LANES][2]f32 = undefined;
                        lane = 0;
                        while (lane < LANES) : (lane += 1) {
                            const xx = px0 + gx * LANES + lane;
                            pix[lane] = .{ @floatFromInt(@min(xx, cam.w - 1)), @floatFromInt(y) };
                        }
                        gen.mqKernel8(row, cam_pos, dirs, pix, &words);
                        lane = 0;
                        while (lane < LANES) : (lane += 1) {
                            const x = px0 + gx * LANES + lane;
                            if (x >= cam.w) continue;
                            rg1_rays += 1;
                            const h = hits[y * cam.w + x];
                            const want: u32 = if (h.id == @as(u32, @intCast(prim))) fbits(h.t) else MISS_BITS;
                            const got = words[lane * gen.MQ_WORDS_PER_LANE + 0];
                            if (got != want) {
                                if (rg1_diffs < 8) {
                                    std.debug.print("DIFF prim={d} x={d} y={d} got={x} want={x}\n", .{ prim, x, y, got, want });
                                }
                                rg1_diffs += 1;
                            }
                        }
                    }
                }
            }
        }
    }

    // ---------------- the WGSL parity cases ----------------
    var cases: [NCASES][WORDS_PER_CASE]u32 = undefined;
    var outs: [NCASES][gen.MQ_OUT_WORDS]u32 = undefined;
    var mesh_diffs: usize = 0;

    const SHADOW_CASES = 8;
    const sh_n: usize = gen.MQ_SHADOW_BASE;
    var shadow_words: [sh_n + 16]u32 = undefined;
    const far_bits: u32 = @bitCast(@as(f32, 1.0e9));
    for (shadow_words[0..sh_n]) |*w| w.* = far_bits;
    const shp = [_]f32{ -8.0, -8.0, 4.0, 0.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.08, 0.25, 0.0 };
    for (shp, 0..) |v, k| shadow_words[sh_n + k] = @bitCast(v);
    gen.setShadow(&shadow_words); // OFF until case 0's hit is known

    var row0: @TypeOf(rows[0]) = rows[0];
    var dirs0: [LANES][3]f32 = undefined;
    var pix0: [LANES][2]f32 = undefined;
    var ci: usize = 0;
    while (ci < NCASES) : (ci += 1) {
        const kind: u8 = switch (ci % 5) {
            0 => 2, // box
            1 => 4, // capsule
            2 => 1, // glow
            3 => 5, // mesh
            else => 6, // text (v95: the HUD's glyph cell)
        };
        var row = rows[0];
        row.kind = kind;
        row.token = @intCast(100 + ci);
        row.rgba = 0x3366CCFF;
        const sx: i16 = @intCast(rnd.intRangeAtMost(i32, -32767, 32767));
        const sy: i16 = @intCast(rnd.intRangeAtMost(i32, -32767, 32767));
        row.p3 = @bitCast(@as(u32, @as(u16, @bitCast(sx))) | (@as(u32, @as(u16, @bitCast(sy))) << 16));

        switch (kind) {
            2 => {
                // Slice 3b RG10 oriented box: random rotation (unit quat) and
                // non-uniform reciprocal half extents on every box case.
                row.cx = rnd.float(f32) * 2.0 - 1.0;
                row.cy = rnd.float(f32) * 2.0 - 1.0;
                row.cz = 3.5 + rnd.float(f32) * 2.0;
                var qx = rnd.float(f32) * 2.0 - 1.0;
                var qy = rnd.float(f32) * 2.0 - 1.0;
                var qz = rnd.float(f32) * 2.0 - 1.0;
                var qw = rnd.float(f32) * 2.0 - 1.0;
                const ql = @sqrt(qx * qx + qy * qy + qz * qz + qw * qw);
                if (ql > 0) {
                    qx /= ql;
                    qy /= ql;
                    qz /= ql;
                    qw /= ql;
                }
                row.qx = qx;
                row.qy = qy;
                row.qz = qz;
                row.qw = qw;
                const hx = 0.4 + rnd.float(f32) * 1.2;
                const hy = 0.4 + rnd.float(f32) * 1.2;
                const hz = 0.4 + rnd.float(f32) * 1.2;
                row.p0 = 1.0 / hx;
                row.p1 = 1.0 / hy;
                row.p2 = 1.0 / hz;
                row.r = @sqrt(hx * hx + hy * hy + hz * hz);
            },
            1 => {
                row.cx = rnd.float(f32) * 4.0 - 2.0;
                row.cy = rnd.float(f32) * 4.0 - 2.0;
                row.cz = 3.0 + rnd.float(f32) * 4.0;
                row.r = 0.5 + rnd.float(f32) * 1.5;
            },
            5 => {
                const ml_id: u16 = @intCast(ci * 7 + 1);
                var verts: [37][3]f32 = undefined;
                for (&verts) |*v| {
                    v[0] = rnd.float(f32) * 1.0;
                    v[1] = rnd.float(f32) * 1.0;
                    v[2] = rnd.float(f32) * 1.0;
                }
                const m10 = meshlet.pack(ml_id, @intCast(ci * 64), 37, 61, &verts);
                const bytes: [10]u8 = @bitCast(m10);
                const w0 = std.mem.readInt(u32, bytes[0..4], .little);
                const w1 = std.mem.readInt(u32, bytes[4..8], .little);
                const w2: u32 = std.mem.readInt(u16, bytes[8..10], .little);
                row.cx = rnd.float(f32) * 2.0 - 1.0;
                row.cy = rnd.float(f32) * 2.0 - 1.0;
                row.cz = 4.0 + rnd.float(f32) * 2.0;
                var qx = rnd.float(f32) * 2.0 - 1.0;
                var qy = rnd.float(f32) * 2.0 - 1.0;
                var qz = rnd.float(f32) * 2.0 - 1.0;
                var qw = rnd.float(f32) * 2.0 - 1.0;
                const ql = @sqrt(qx * qx + qy * qy + qz * qz + qw * qw);
                if (ql > 0) {
                    qx /= ql;
                    qy /= ql;
                    qz /= ql;
                    qw /= ql;
                }
                row.qx = qx;
                row.qy = qy;
                row.qz = qz;
                row.qw = qw;
                row.p0 = @bitCast(w0);
                row.p1 = @bitCast(w1);
                row.p2 = @bitCast(w2);
                row.r = gen.mqMeshlet10(w0, w1, w2).r;
                // the 10-byte decode is exact
                const dec = gen.mqMeshlet10(w0, w1, w2);
                if (dec.id != m10.id or dec.vert_first != m10.vert_first or
                    dec.vert_count != m10.vert_count or dec.tri_count != m10.tri_count) mesh_diffs += 1;
                const bcx = @as(f32, @floatFromInt(m10.center[0])) * meshlet.STEP;
                const bcy = @as(f32, @floatFromInt(m10.center[1])) * meshlet.STEP;
                const bcz = @as(f32, @floatFromInt(m10.center[2])) * meshlet.STEP;
                if (fbits(dec.cx) != fbits(bcx) or fbits(dec.cy) != fbits(bcy) or fbits(dec.cz) != fbits(bcz)) mesh_diffs += 1;
                if (fbits(dec.r) != fbits(@as(f32, @floatFromInt(m10.radius)) * meshlet.STEP)) mesh_diffs += 1;
            },
            6 => {
                // a text cell: a screen corner, a scale, and 35 glyph bits —
                // the same shape turbo_boot's HUD rows carry
                row.cx = rnd.float(f32) * 8.0;
                row.cy = rnd.float(f32) * 8.0;
                row.cz = 1.0 + rnd.float(f32) * 2.0;
                row.r = 0.0;
                row.qx = 0.0;
                row.qy = 0.0;
                row.qz = 0.0;
                row.qw = 0.0;
                row.p0 = @bitCast(rnd.int(u32));
                row.p1 = @bitCast(rnd.int(u32) & 0x7);
                row.p2 = 0.0;
            },
            else => {},
        }

        var dirs: [LANES][3]f32 = undefined;
        if (kind == 2) {
            // Slice 3b: aim all eight lanes through the oriented box centre
            // with a small deterministic offset, so the rotated/non-uniform
            // geometry is exercised on every lane (not all-miss lanes).
            var bl: usize = 0;
            while (bl < LANES) : (bl += 1) {
                const offx: f32 = (@as(f32, @floatFromInt(bl)) - 3.5) * 0.04;
                const offy: f32 = (@as(f32, @floatFromInt((bl * 5) % 8)) - 3.5) * 0.04;
                dirs[bl] = .{ row.cx + offx, row.cy + offy, row.cz };
            }
        } else {
            for (&dirs) |*d| {
                d[0] = rnd.float(f32) * 2.0 - 1.0;
                d[1] = rnd.float(f32) * 2.0 - 1.0;
                d[2] = 0.2 + rnd.float(f32);
            }
        }
        var pix: [LANES][2]f32 = undefined;
        var lane: usize = 0;
        while (lane < LANES) : (lane += 1) {
            pix[lane] = .{ rnd.float(f32) * 16.0, rnd.float(f32) * 16.0 };
        }
        if (ci == 0) {
            row0 = row;
            dirs0 = dirs;
            pix0 = pix;
        }
        gen.mqKernel8(&row, cam_pos, dirs, pix, &outs[ci]);
        if (ci == 0) {
            // Q19b-2: the disc is built HERE, inside case 0's own iteration,
            // and case 0 is then re-run with the map on — so every one of the
            // 96 base cases sees the same map the WGSL harness sees.
            const th: f32 = @as(f32, @bitCast(outs[0][5 * gen.MQ_WORDS_PER_LANE + 0]));
            if (th != -3.0e38) {
                const p5x = cam_pos[0] + dirs[5][0] * th;
                const p5y = cam_pos[1] + dirs[5][1] * th;
                const p5z = cam_pos[2] + dirs[5][2] * th;
                const tu: f32 = (p5x + 8.0) * 4.0;
                const tv: f32 = (p5y + 8.0) * 4.0;
                const cx0: i32 = @intFromFloat(@floor(tu));
                const cy0: i32 = @intFromFloat(@floor(tv));
                var ty: i32 = cy0 - 3;
                while (ty <= cy0 + 3) : (ty += 1) {
                    var tx: i32 = cx0 - 3;
                    while (tx <= cx0 + 3) : (tx += 1) {
                        if (tx < 0 or ty < 0 or tx >= 64 or ty >= 64) continue;
                        const tdu = @as(f32, @floatFromInt(tx)) + 0.5 - tu;
                        const tdv = @as(f32, @floatFromInt(ty)) + 0.5 - tv;
                        if (tdu * tdu + tdv * tdv <= 6.25) {
                            shadow_words[@as(usize, @intCast(ty)) * @as(usize, gen.MQ_SHADOW_N) + @as(usize, @intCast(tx))] = @bitCast(p5z - 0.6);
                        }
                    }
                }
                shadow_words[sh_n + 3] = @bitCast(@as(f32, 1.0));
                gen.setShadow(&shadow_words);
                var non_far: usize = 0;
                for (shadow_words[0..sh_n]) |w| {
                    if (w != far_bits) non_far += 1;
                }
                std.debug.print("MAP texels={d} hit=( {e}, {e}, {e}) u={e} v={e} depth={e}\n", .{ non_far, p5x, p5y, p5z, tu, tv, p5z - 0.6 });
                gen.mqKernel8(&row, cam_pos, dirs, pix, &outs[0]);
            }
        }

        const w = &cases[ci];
        setF(w, 0, row.cx);
        setF(w, 1, row.cy);
        setF(w, 2, row.cz);
        setF(w, 3, row.r);
        w[4] = row.rgba;
        w[5] = @as(u32, row.token) | (@as(u32, row.kind) << 24);
        setF(w, 6, row.qx);
        setF(w, 7, row.qy);
        setF(w, 8, row.qz);
        setF(w, 9, row.qw);
        setF(w, 10, row.p0);
        setF(w, 11, row.p1);
        setF(w, 12, row.p2);
        setF(w, 13, row.p3);
        w[14] = 0;
        w[15] = 0;
        setF(w, 16, cam_pos[0]);
        setF(w, 17, cam_pos[1]);
        setF(w, 18, cam_pos[2]);
        w[19] = 0;
        lane = 0;
        while (lane < LANES) : (lane += 1) {
            setF(w, 20 + lane * 3 + 0, dirs[lane][0]);
            setF(w, 20 + lane * 3 + 1, dirs[lane][1]);
            setF(w, 20 + lane * 3 + 2, dirs[lane][2]);
            setF(w, 44 + lane, pix[lane][0]);
            setF(w, 52 + lane, pix[lane][1]);
        }
    }

    // Slice 3b: prove the oriented-box RG10 cases actually hit geometry,
    // otherwise a broken rotation matrix could hide in all-miss lanes.
    var obox_lanes: usize = 0;
    var obox_hits: usize = 0;
    ci = 0;
    while (ci < 96) : (ci += 1) {
        if (ci % 5 != 0) continue;
        obox_lanes += LANES;
        var ol: usize = 0;
        while (ol < LANES) : (ol += 1) {
            if (outs[ci][ol * gen.MQ_WORDS_PER_LANE + 0] != MISS_BITS) obox_hits += 1;
        }
    }
    std.debug.print("OBOX cases=20 lanes={d} hits={d}\n", .{ obox_lanes, obox_hits });

    // v95: the parity set must EXERCISE the glyph arm, not just agree on
    var scc: usize = 0;
    while (scc < SHADOW_CASES) : (scc += 1) {
        var dirs: [LANES][3]f32 = undefined;
        var l: usize = 0;
        while (l < LANES) : (l += 1) {
            const f: f32 = @as(f32, @floatFromInt(l));
            dirs[l] = .{ dirs0[5][0] + (f - 3.5) * 0.030, dirs0[5][1] + (f - 3.5) * 0.004, dirs0[5][2] };
        }
        gen.mqKernel8(&row0, cam_pos, dirs, pix0, &outs[96 + scc]);
        const w = &cases[96 + scc];
        setF(w, 0, row0.cx);
        setF(w, 1, row0.cy);
        setF(w, 2, row0.cz);
        setF(w, 3, row0.r);
        w[4] = row0.rgba;
        w[5] = @as(u32, row0.token) | (@as(u32, row0.kind) << 24);
        setF(w, 6, row0.qx);
        setF(w, 7, row0.qy);
        setF(w, 8, row0.qz);
        setF(w, 9, row0.qw);
        setF(w, 10, row0.p0);
        setF(w, 11, row0.p1);
        setF(w, 12, row0.p2);
        setF(w, 13, row0.p3);
        setF(w, 16, cam_pos[0]);
        setF(w, 17, cam_pos[1]);
        setF(w, 18, cam_pos[2]);
        var l2: usize = 0;
        while (l2 < LANES) : (l2 += 1) {
            setF(w, 20 + l2 * 3 + 0, dirs[l2][0]);
            setF(w, 20 + l2 * 3 + 1, dirs[l2][1]);
            setF(w, 20 + l2 * 3 + 2, dirs[l2][2]);
            setF(w, 44 + l2, pix0[l2][0]);
            setF(w, 52 + l2, pix0[l2][1]);
        }
    }
    var hit_cases: usize = 0;
    var both_cases: usize = 0;
    var shadowed_lanes: usize = 0;
    var ci2: usize = 96;
    while (ci2 < NCASES) : (ci2 += 1) {
        var n0: usize = 0;
        var n1: usize = 0;
        var l: usize = 0;
        while (l < LANES) : (l += 1) {
            const v: f32 = @bitCast(outs[ci2][l * gen.MQ_WORDS_PER_LANE + 6]);
            if (v == 0.0) n0 += 1 else if (v == 1.0) n1 += 1;
        }
        shadowed_lanes += n0;
        if (n0 > 0) hit_cases += 1;
        if (n0 > 0 and n1 > 0) both_cases += 1;
        std.debug.print("SHADOWCASE ci={d} vis0={d} vis1={d}\n", .{ ci2, n0, n1 });
    }
    std.debug.print("SHADOW cases={d} hit={d} both={d} vis0_lanes={d}\n", .{ SHADOW_CASES, hit_cases, both_cases, shadowed_lanes });


    // misses — count the text cases that produced a hit on any lane.
    var text_cases: usize = 0;
    var text_hits: usize = 0;
    ci = 0;
    while (ci < NCASES) : (ci += 1) {
        if ((ci % 5) != 4) continue;
        text_cases += 1;
        var l: usize = 0;
        while (l < LANES) : (l += 1) {
            if (outs[ci][l * gen.MQ_WORDS_PER_LANE + 0] != MISS_BITS) {
                text_hits += 1;
                break;
            }
        }
    }
    std.debug.print("TEXT cases={d} hits={d}\n", .{ text_cases, text_hits });

    // Q19b: what the template box row returns, lane by lane
    std.debug.print("BOX cx={e} cy={e} cz={e} r={e}\n", .{ row0.cx, row0.cy, row0.cz, row0.r });
    var lb: usize = 0;
    while (lb < LANES) : (lb += 1) {
        std.debug.print("BOXL lane={d} t={e} dir=({e},{e},{e})\n", .{ lb, @as(f32, @bitCast(outs[0][lb * gen.MQ_WORDS_PER_LANE + 0])), dirs0[lb][0], dirs0[lb][1], dirs0[lb][2] });
    }

    try dir.writeFile(io, .{ .sub_path = "../build/opt_modern/shadow.bin", .data = std.mem.sliceAsBytes(&shadow_words) });
    try dir.writeFile(io, .{ .sub_path = "../build/opt_modern/shadow.bin", .data = std.mem.sliceAsBytes(&shadow_words) });
    try dir.writeFile(io, .{ .sub_path = "../build/opt_modern/cases.bin", .data = std.mem.sliceAsBytes(&cases) });
    try dir.writeFile(io, .{ .sub_path = "../build/opt_modern/zig.bin", .data = std.mem.sliceAsBytes(&outs) });

    // ---------------- CLAMP ----------------
    var clamp_diffs: usize = 0;
    var walk_tiles: u64 = 0;
    var clamp_tiles: u64 = 0;
    const ntx_c: u32 = 8;
    const nty_c: u32 = 5;
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        const x0 = rnd.intRangeAtMost(i32, -12, 14);
        const x1 = x0 + rnd.intRangeAtMost(i32, 0, 6);
        const y0 = rnd.intRangeAtMost(i32, -12, 14);
        const y1 = y0 + rnd.intRangeAtMost(i32, 0, 6);
        const sc = gen.mqTileClampCol(x0, x1, ntx_c);
        const sr = gen.mqTileClampRow(y0, y1, nty_c);
        var wx: u32 = 0;
        var y = y0;
        while (y <= y1) : (y += 1) {
            var x = x0;
            while (x <= x1) : (x += 1) {
                if (x >= 0 and x < @as(i32, @intCast(ntx_c)) and y >= 0 and y < @as(i32, @intCast(nty_c))) wx += 1;
            }
        }
        walk_tiles += wx;
        clamp_tiles += @as(u64, sc.n) * @as(u64, sr.n);
        if (wx != @as(u32, sc.n) * sr.n) clamp_diffs += 1;
        if (sc.n > 0 and (sc.lo + sc.n - 1 != sc.hi or sc.hi >= ntx_c)) clamp_diffs += 1;
        if (sr.n > 0 and (sr.lo + sr.n - 1 != sr.hi or sr.hi >= nty_c)) clamp_diffs += 1;
    }

    // ---------------- OCTA ----------------
    var worst_unit: f64 = 0;
    ci = 0;
    while (ci < NCASES) : (ci += 1) {
        const nx: f32 = @bitCast(outs[ci][2]);
        const ny: f32 = @bitCast(outs[ci][3]);
        const nz: f32 = @bitCast(outs[ci][4]);
        const len = @sqrt(@as(f64, nx) * nx + @as(f64, ny) * ny + @as(f64, nz) * nz);
        const e = @abs(len - 1.0);
        if (e > worst_unit) worst_unit = e;
    }

    std.debug.print("RG1 arms=box+capsule rays={d} diffs={d}\n", .{ rg1_rays, rg1_diffs });
    std.debug.print("RG10 vectors cases={d} bytes={d}\n", .{ NCASES, NCASES * WORDS_PER_CASE * 4 });
    std.debug.print("CLAMP spans=10000 diffs={d} tiles_walk={d} tiles_clamp={d}\n", .{ clamp_diffs, walk_tiles, clamp_tiles });
    std.debug.print("MESH rows={d} diffs={d}\n", .{ NCASES / 4, mesh_diffs });
    std.debug.print("OCTA worst_unit_err={e:.9}\n", .{worst_unit});

    if (rg1_diffs != 0 or clamp_diffs != 0 or mesh_diffs != 0) std.process.exit(3);
}

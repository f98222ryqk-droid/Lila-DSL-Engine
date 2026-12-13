//! Mosaic slice 4 — the SAT corruption probe.
//!
//! Two sabotages must each be CAUGHT before the clean run:
//!   a corner read with the wrong SIGN, and a table built with a SKIPPED
//!   COLUMN. main() exits 3 when both are detected, 0 when either slips
//!   through (the gate treats 0 as vacuous and fails).

const std = @import("std");
const sat = @import("sat.zig");

fn fill(buf: []f32) void {
    var prng = std.Random.DefaultPrng.init(0xBAD_5A7);
    const rnd = prng.random();
    for (buf) |*v| v.* = rnd.float(f32) * 2.0 - 1.0;
}

fn setup(src: []f32, cells: []f32, w: u32, h: u32) sat.Sat {
    fill(src);
    return sat.build(src, w, h, cells) catch unreachable;
}

fn wrongSignSum(t: sat.Sat, x0: u32, y0: u32, x1: u32, y1: u32) f32 {
    const cw: usize = @as(usize, t.w) + 1;
    const a = t.cells[@as(usize, y1) * cw + x1];
    const b = t.cells[@as(usize, y0) * cw + x1];
    const c = t.cells[@as(usize, y1) * cw + x0];
    const d = t.cells[@as(usize, y0) * cw + x0];
    // one corner with the WRONG SIGN (the classic off-by-a-sign bug)
    return a - b - c - d;
}

// a table whose column 5 was never integrated
fn skippedColumnSum(src: []const f32, cells: []f32, w: u32, h: u32, x0: u32, y0: u32, x1: u32, y1: u32) f32 {
    const cw: usize = @as(usize, w) + 1;
    const ch: usize = @as(usize, h) + 1;
    @memset(cells[0 .. cw * ch], 0);
    var y: usize = 1;
    while (y < ch) : (y += 1) {
        var x: usize = 1;
        while (x < cw) : (x += 1) {
            const s: f32 = if (x == 5) 0 else src[(y - 1) * @as(usize, w) + (x - 1)];
            cells[y * cw + x] = s + cells[(y - 1) * cw + x] + cells[y * cw + (x - 1)] - cells[(y - 1) * cw + (x - 1)];
        }
    }
    const t = sat.Sat{ .w = w, .h = h, .cells = cells[0 .. cw * ch] };
    return sat.rectSum(t, x0, y0, x1, y1);
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    const w: u32 = 32;
    const h: u32 = 32;
    const src = try alloc.alloc(f32, @as(usize, w) * h);
    defer alloc.free(src);
    const cells = try alloc.alloc(f32, (@as(usize, w) + 1) * (@as(usize, h) + 1));
    defer alloc.free(cells);
    const t = setup(src, cells, w, h);

    // corruption 1: the sign
    var worst_sign: f64 = 0;
    var x: u32 = 0;
    while (x < w) : (x += 4) {
        var y: u32 = 0;
        while (y < h) : (y += 4) {
            const x1 = @min(x + 4, w);
            const y1 = @min(y + 4, h);
            const want = sat.bruteF64(src, w, h, x, y, x1, y1);
            const got: f64 = @floatCast(wrongSignSum(t, x, y, x1, y1));
            const d = @abs(got - want);
            if (d > worst_sign) worst_sign = d;
        }
    }
    std.debug.print("CORRUPT sat sign worst_abs={d:.6}\n", .{worst_sign});
    const sign_caught = worst_sign > 1e-3;

    // corruption 2: the skipped column
    var worst_col: f64 = 0;
    x = 0;
    while (x < w) : (x += 4) {
        var y: u32 = 0;
        while (y < h) : (y += 4) {
            const x1 = @min(x + 8, w); // crosses column 5
            const y1 = @min(y + 4, h);
            const want = sat.bruteF64(src, w, h, x, y, x1, y1);
            const got: f64 = @floatCast(skippedColumnSum(src, cells, w, h, x, y, x1, y1));
            const d = @abs(got - want);
            if (d > worst_col) worst_col = d;
        }
    }
    std.debug.print("CORRUPT sat column worst_abs={d:.6}\n", .{worst_col});
    const col_caught = worst_col > 1e-3;

    if (sign_caught and col_caught) {
        std.debug.print("CORRUPT sat both caught\n", .{});
        std.process.exit(3);
    }
    std.debug.print("CORRUPT sat NOT DETECTED sign={d} column={d}\n", .{ @intFromBool(sign_caught), @intFromBool(col_caught) });
}

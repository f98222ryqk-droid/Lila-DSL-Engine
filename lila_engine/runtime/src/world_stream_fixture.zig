//! C7 fixture world: an 8 x 8 grid of 16-unit chunks (128 x 128 world units),
//! 64 chunks, each with a declared placeholder record and a distinct full
//! content record. The camera path uses f64 ONLY for its transform accumulator
//! (angle -> world position) and rounds to f32 once, at the manager boundary.

const std = @import("std");
const ws = @import("world_stream.zig");

pub const CHUNK_SIZE: f32 = 16.0;
pub const WORLD_W: f32 = 128.0;
pub const WORLD_H: f32 = 128.0;
pub const GRID_W: u32 = 8;
pub const GRID_H: u32 = 8;
pub const N_CHUNKS: u32 = GRID_W * GRID_H;

pub const LOAD_RADIUS: f32 = 28.0;
pub const UNLOAD_RADIUS: f32 = 36.0;
pub const FRAME_BUDGET: u32 = 8;
pub const MAX_RESIDENT: u32 = 24;
pub const BUILD_COST: u32 = 16;

pub const options: ws.Options = .{
    .world_w = WORLD_W,
    .world_h = WORLD_H,
    .chunk_size = CHUNK_SIZE,
    .load_radius = LOAD_RADIUS,
    .unload_radius = UNLOAD_RADIUS,
    .frame_budget = FRAME_BUDGET,
    .max_resident = MAX_RESIDENT,
};

fn mix32(x: u32) u32 {
    var h = x;
    h ^= h >> 16;
    h *%= 0x7feb_352d;
    h ^= h >> 15;
    h *%= 0x846c_a68b;
    h ^= h >> 16;
    return h;
}

pub fn placeholderFor(id: u32) ws.VisibleChunk {
    return .{
        .terrain = 0xFFFF_0000 | id,
        .rgba = 0x2020_2020 ^ (id *% 0x0101_0101),
        .flags = 0,
        .height = 0,
        .features = [_]ws.Feature{.{}} ** 4,
    };
}

pub fn contentFor(id: u32) ws.VisibleChunk {
    const cx = id % GRID_W;
    const cy = id / GRID_W;
    const h = mix32(id *% 0x9E37_79B1 +% 0x1234_5678);
    const ox = @as(f32, @floatFromInt(cx)) * CHUNK_SIZE;
    const oy = @as(f32, @floatFromInt(cy)) * CHUNK_SIZE;
    var c = ws.VisibleChunk{
        .terrain = 1000 + id,
        .rgba = 0xFF00_0000 | (h & 0x00FF_FFFF),
        .flags = 1,
        .height = 1.0 + @as(f32, @floatFromInt(id % 7)) * 0.25,
        .features = [_]ws.Feature{.{}} ** 4,
    };
    var fi: u32 = 0;
    while (fi < 4) : (fi += 1) {
        const fh = mix32(id *% 0x85EB_CA77 +% fi *% 0xC2B2_AE3D +% 0x9E37_79B9);
        c.features[fi] = .{
            .x = ox + 3.0 + @as(f32, @floatFromInt(fi)) * 2.5,
            .y = oy + 4.0 + @as(f32, @floatFromInt((fh >> 8) & 7)) * 1.25,
            .kind = 10 + (fh % 5),
            .param = fh ^ (id << 8) ^ fi,
        };
    }
    return c;
}

fn makeSpecs() [N_CHUNKS]ws.ChunkSpec {
    var out: [N_CHUNKS]ws.ChunkSpec = undefined;
    var id: u32 = 0;
    while (id < N_CHUNKS) : (id += 1) {
        out[id] = .{
            .id = id,
            .build_cost = BUILD_COST,
            .placeholder = placeholderFor(id),
            .content = contentFor(id),
        };
    }
    return out;
}

/// Static fixture data. Never in c.mem and never in the state hash.
pub const specs: [N_CHUNKS]ws.ChunkSpec = makeSpecs();

// ---------------- camera paths ----------------

const CIRCLE_FRAMES: u32 = 240; // one loop; the gate runs 720 frames = 3 loops

/// f64 transform accumulator for the circular path. `next()` adds the angular
/// step in f64 and rounds (x, y) to f32 at the boundary.
pub const CircleCamera = struct {
    angle: f64 = 0.0,
    cx: f64 = 64.0,
    cy: f64 = 64.0,
    radius: f64 = 44.0,
    step: f64 = 2.0 * std.math.pi / @as(f64, CIRCLE_FRAMES),

    pub fn next(self: *CircleCamera) [2]f32 {
        self.angle += self.step; // f64 transform accumulator
        if (self.angle >= 2.0 * std.math.pi) self.angle -= 2.0 * std.math.pi;
        const x64 = self.cx + self.radius * @cos(self.angle);
        const y64 = self.cy + self.radius * @sin(self.angle);
        return .{ @floatCast(x64), @floatCast(y64) }; // round back to f32 at boundary
    }
};

/// Five dwell stations used by the budget-independence leg. The camera holds
/// each station for 160 ticks so even a 1-unit budget completes every desired
/// chunk before the next hop.
pub const DWELL_TICKS: u32 = 160;
pub const DWELL_STATIONS = [_][2]f32{
    .{ 24.0, 24.0 },
    .{ 104.0, 24.0 },
    .{ 104.0, 104.0 },
    .{ 24.0, 104.0 },
    .{ 24.0, 24.0 },
};

pub fn dwellCamera(tick_index: u32) [2]f32 {
    const station = @min(tick_index / DWELL_TICKS, @as(u32, DWELL_STATIONS.len - 1));
    return DWELL_STATIONS[station];
}

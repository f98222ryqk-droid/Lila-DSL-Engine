//! Slice 5 — liblila_hal: the clean, minimal hardware abstraction layer.
//!
//! Fifteen entry points cover a complete game/host loop:
//!   lifecycle    init, version
//!   simulation   step_tick, read_input, state_hash
//!   rollback     snapshot_size, snapshot_save, snapshot_load
//!   presentation submit_meshlets, submit_analytic, submit_hud_glyphs,
//!                submit_2d_quads, present_rgba
//!   audio        play_spatial_voice, pull_audio
//!
//! The simulation is the existing deterministic flat-memory engine (fixed
//! 60 Hz tick, LSA1 snapshots, incremental Merkle state hash). Presentation
//! and audio submissions live in fixed module queues; they are cleared by
//! init and at the start of every step_tick, never hashed and never
//! snapshotted. Rasterization and synthesis are integer-only (Q8.8 geometry,
//! 5x7 HUD bitmap from font5x7.zig, core.SIN_LUT audio), so every C, WASM
//! and AOT tier produces identical bytes. liblila_dom imports the shared
//! pure helpers below and stays layered on top of this module.
//!
//! See docs/LILA_HAL.md for the normative call contract.

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const tt = @import("timetravel.zig");
const font = @import("font5x7.zig");

pub const VERSION: i32 = 1;
pub const CANVAS_W: u32 = 64;
pub const CANVAS_H: u32 = 48;
pub const RGBA_BYTES: u32 = CANVAS_W * CANVAS_H * 4;
pub const MAX_COMMANDS: u32 = 256;
pub const MAX_VOICES: u32 = 16;

const Q8: i32 = 256;
const SAMPLE_RATE: i64 = 44100;

// ---- shared pure helpers (also used by liblila_dom/dom_2d.zig) ----

/// Decode one printable ASCII codepoint into the shared 5x7 glyph rows.
pub fn glyphRows(cp: u32) ?[7]u8 {
    if (cp < 32 or cp > 126) return null;
    return font.glyph5x7(@intCast(cp));
}

/// Decode the low 16 key bits of an input word.
pub fn inputDown(cur: u32) u16 {
    return @truncate(cur & 0xFFFF);
}

/// Decode a rising-edge key mask from current and previous input words.
pub fn inputPressed(cur: u32, prev: u32) u16 {
    return @truncate((cur ^ prev) & cur & 0xFFFF);
}

/// Integer Q8.8 weakness blend, shared with the DOM 2D rasterizer.
pub fn blendChannel(dst: u8, src: u8, a: u8) u8 {
    if (a == 255) return src;
    if (a == 0) return dst;
    return @intCast((@as(u32, dst) * (255 - @as(u32, a)) + @as(u32, src) * @as(u32, a)) / 255);
}

/// Fixed Q8.8 signed rounded pixel coordinate (matches the shared DOM 2D
/// fixed-to-pixel conversion used by gradients).
pub fn fixedToPixel(v: i32) i32 {
    return @intCast(@divFloor(v + 127, Q8));
}

// ---- submission queues ----

const Meshlet = struct {
    verts: [6]i32 = .{ 0, 0, 0, 0, 0, 0 },
    rgba: u32 = 0,
};

const Analytic = struct {
    kind: u32 = 0,
    a: i32 = 0,
    b: i32 = 0,
    c: i32 = 0,
    d: i32 = 0,
    rgba: u32 = 0,
};

const Glyph = struct {
    x: i32 = 0,
    y: i32 = 0,
    cp: u32 = 0,
    scale: u32 = 1,
    rgba: u32 = 0,
};

const Quad = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    rgba: u32 = 0,
};

const Cmd = union(enum) {
    meshlet: Meshlet,
    analytic: Analytic,
    glyph: Glyph,
    quad: Quad,
};

var cmds: [MAX_COMMANDS]Cmd = undefined;
var cmd_n: u32 = 0;

var blob_store: [1024 * 1024]u8 = undefined;

fn clearFrame() void {
    cmd_n = 0;
}

fn pushCmd(cmd: Cmd) i32 {
    if (cmd_n >= MAX_COMMANDS) return -1;
    cmds[cmd_n] = cmd;
    const idx: i32 = @intCast(cmd_n);
    cmd_n += 1;
    return idx;
}

fn readI32Le(b: []const u8) i32 {
    return @bitCast(std.mem.readInt(u32, b[0..4], .little));
}

fn readU32Le(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

// ---- lifecycle ----

/// Load a cartridge blob and initialize the deterministic engine + HAL
/// queues. Returns 0 on success, a loader error code otherwise.
pub fn init(blob: []const u8) i32 {
    if (blob.len == 0 or blob.len > blob_store.len) return c.ERR_TOO_BIG;
    @memcpy(blob_store[0..blob.len], blob);
    clearFrame();
    audioReset();
    c.stream_drop_total = 0;
    c.spawn_denied_total = 0;
    c.last_error = 0;
    return engine.init(blob_store[0..blob.len]);
}

/// HAL ABI version (1).
pub fn version() i32 {
    return VERSION;
}

// ---- presentation submissions ----

/// Submit `count` packed 28-byte meshlet records:
///   [6 x i32 Q8.8 vertex x,y][u32 RGBA8888]
pub fn submit_meshlets(bytes: []const u8, count: u32) i32 {
    if (count > MAX_COMMANDS) return -1;
    const need: usize = @as(usize, count) * 28;
    if (bytes.len < need) return -1;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const off: usize = @as(usize, i) * 28;
        const rec = Meshlet{
            .verts = .{
                readI32Le(bytes[off..]), readI32Le(bytes[off + 4 ..]),
                readI32Le(bytes[off + 8 ..]), readI32Le(bytes[off + 12 ..]),
                readI32Le(bytes[off + 16 ..]), readI32Le(bytes[off + 20 ..]),
            },
            .rgba = readU32Le(bytes[off + 24 ..]),
        };
        if (pushCmd(.{ .meshlet = rec }) < 0) return -1;
    }
    return @intCast(cmd_n);
}

/// Submit one analytic primitive. kind 0 = box (x0,y0,x1,y1), kind 1 =
/// circle (cx,cy,r). All coordinates are Q8.8; returns the queue index or -1.
pub fn submit_analytic(kind: i32, a: i32, b: i32, cc: i32, d: i32, rgba: u32) i32 {
    if (kind < 0 or kind > 1) return -1;
    return pushCmd(.{ .analytic = .{
        .kind = @intCast(kind), .a = a, .b = b, .c = cc, .d = d, .rgba = rgba,
    } });
}

/// Submit `count` packed 20-byte HUD glyph records:
///   [i32 x Q8.8][i32 y Q8.8][u32 codepoint][u32 pixel scale][u32 RGBA8888]
pub fn submit_hud_glyphs(bytes: []const u8, count: u32) i32 {
    if (count > MAX_COMMANDS) return -1;
    const need: usize = @as(usize, count) * 20;
    if (bytes.len < need) return -1;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const off: usize = @as(usize, i) * 20;
        const rec = Glyph{
            .x = readI32Le(bytes[off..]),
            .y = readI32Le(bytes[off + 4 ..]),
            .cp = readU32Le(bytes[off + 8 ..]),
            .scale = std.math.clamp(readU32Le(bytes[off + 12 ..]), 1, 8),
            .rgba = readU32Le(bytes[off + 16 ..]),
        };
        if (pushCmd(.{ .glyph = rec }) < 0) return -1;
    }
    return @intCast(cmd_n);
}

/// Submit `count` packed 20-byte 2D quad records:
///   [i32 x][i32 y][i32 w][i32 h Q8.8][u32 RGBA8888]
pub fn submit_2d_quads(bytes: []const u8, count: u32) i32 {
    if (count > MAX_COMMANDS) return -1;
    const need: usize = @as(usize, count) * 20;
    if (bytes.len < need) return -1;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const off: usize = @as(usize, i) * 20;
        const rec = Quad{
            .x = readI32Le(bytes[off..]),
            .y = readI32Le(bytes[off + 4 ..]),
            .w = readI32Le(bytes[off + 8 ..]),
            .h = readI32Le(bytes[off + 12 ..]),
            .rgba = readU32Le(bytes[off + 16 ..]),
        };
        if (pushCmd(.{ .quad = rec }) < 0) return -1;
    }
    return @intCast(cmd_n);
}

fn blendPx(fb: []u8, px: i32, py: i32, rgba: u32) void {
    if (px < 0 or py < 0 or px >= @as(i32, CANVAS_W) or py >= @as(i32, CANVAS_H)) return;
    const a: u32 = (rgba >> 24) & 0xFF;
    if (a == 0) return;
    const idx: usize = (@as(usize, @intCast(py)) * CANVAS_W + @as(usize, @intCast(px))) * 4;
    const sr: u8 = @intCast((rgba >> 16) & 0xFF);
    const sg: u8 = @intCast((rgba >> 8) & 0xFF);
    const sb: u8 = @intCast(rgba & 0xFF);
    const sa: u8 = @intCast(a);
    fb[idx] = blendChannel(fb[idx], sr, sa);
    fb[idx + 1] = blendChannel(fb[idx + 1], sg, sa);
    fb[idx + 2] = blendChannel(fb[idx + 2], sb, sa);
    fb[idx + 3] = 255;
}

fn fillPxRect(fb: []u8, x0: i32, y0: i32, w: i32, h: i32, rgba: u32) void {
    if (w <= 0 or h <= 0) return;
    const xa = @max(x0, 0);
    const ya = @max(y0, 0);
    const xb = @min(x0 + w, @as(i32, CANVAS_W));
    const yb = @min(y0 + h, @as(i32, CANVAS_H));
    var y = ya;
    while (y < yb) : (y += 1) {
        var x = xa;
        while (x < xb) : (x += 1) blendPx(fb, x, y, rgba);
    }
}

fn fillFixedRect(fb: []u8, fx: i32, fy: i32, fw: i32, fh: i32, rgba: u32) void {
    const x0 = @divFloor(fx, Q8);
    const y0 = @divFloor(fy, Q8);
    const x1 = @divFloor(fx + fw, Q8);
    const y1 = @divFloor(fy + fh, Q8);
    fillPxRect(fb, x0, y0, x1 - x0, y1 - y0, rgba);
}

fn fillCircleFixed(fb: []u8, cx: i32, cy: i32, r: i32, rgba: u32) void {
    if (r <= 0) return;
    const r2: i64 = @as(i64, r) * @as(i64, r);
    const x0: i32 = @max(0, @divFloor(cx - r, Q8) - 1);
    const x1: i32 = @min(@as(i32, CANVAS_W) - 1, @divFloor(cx + r, Q8) + 1);
    const y0: i32 = @max(0, @divFloor(cy - r, Q8) - 1);
    const y1: i32 = @min(@as(i32, CANVAS_H) - 1, @divFloor(cy + r, Q8) + 1);
    var py = y0;
    while (py <= y1) : (py += 1) {
        const sy: i64 = @as(i64, py) * Q8 + 128 - cy;
        var px = x0;
        while (px <= x1) : (px += 1) {
            const sx: i64 = @as(i64, px) * Q8 + 128 - cx;
            if (sx * sx + sy * sy <= r2) blendPx(fb, px, py, rgba);
        }
    }
}

fn fillTriangleFixed(fb: []u8, v: [6]i32, rgba: u32) void {
    const ax: i64 = @as(i64, v[0]) * Q8 + 128;
    const ay: i64 = @as(i64, v[1]) * Q8 + 128;
    const bx: i64 = @as(i64, v[2]) * Q8 + 128;
    const by: i64 = @as(i64, v[3]) * Q8 + 128;
    const cx: i64 = @as(i64, v[4]) * Q8 + 128;
    const cy: i64 = @as(i64, v[5]) * Q8 + 128;
    const minx: i32 = @max(0, fixedToPixel(@min(v[0], @min(v[2], v[4]))) - 1);
    const maxx: i32 = @min(@as(i32, CANVAS_W) - 1, fixedToPixel(@max(v[0], @max(v[2], v[4]))) + 1);
    const miny: i32 = @max(0, fixedToPixel(@min(v[1], @min(v[3], v[5]))) - 1);
    const maxy: i32 = @min(@as(i32, CANVAS_H) - 1, fixedToPixel(@max(v[1], @max(v[3], v[5]))) + 1);
    const area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
    if (area == 0) return;
    var py = miny;
    while (py <= maxy) : (py += 1) {
        var px = minx;
        while (px <= maxx) : (px += 1) {
            const sx: i64 = @as(i64, px) * Q8 + 128;
            const sy: i64 = @as(i64, py) * Q8 + 128;
            const w0 = (bx - ax) * (sy - ay) - (by - ay) * (sx - ax);
            const w1 = (cx - bx) * (sy - by) - (cy - by) * (sx - bx);
            const w2 = (ax - cx) * (sy - cy) - (ay - cy) * (sx - cx);
            const inside = if (area > 0) (w0 >= 0 and w1 >= 0 and w2 >= 0) else (w0 <= 0 and w1 <= 0 and w2 <= 0);
            if (inside) blendPx(fb, px, py, rgba);
        }
    }
}

fn drawGlyph(fb: []u8, g: Glyph) void {
    const rows = glyphRows(g.cp) orelse return;
    const x0 = fixedToPixel(g.x);
    const y0 = fixedToPixel(g.y);
    const sc: i32 = @intCast(std.math.clamp(g.scale, 1, 8));
    var row: usize = 0;
    while (row < 7) : (row += 1) {
        const bits = rows[row];
        var col: usize = 0;
        while (col < 5) : (col += 1) {
            if (((bits >> @intCast(4 - col)) & 1) == 0) continue;
            fillPxRect(fb, x0 + @as(i32, @intCast(col)) * sc, y0 + @as(i32, @intCast(row)) * sc, sc, sc, g.rgba);
        }
    }
}

/// Rasterize all current submissions into a 64x48 RGBA8888 buffer. Returns
/// RGBA_BYTES (12288) on success, -1 when out_len is too small.
pub fn present_rgba(out: []u8) i32 {
    if (out.len < RGBA_BYTES) return -1;
    const fb = out[0..RGBA_BYTES];
    var i: usize = 0;
    while (i < CANVAS_W * CANVAS_H) : (i += 1) {
        fb[i * 4 + 0] = 0;
        fb[i * 4 + 1] = 0;
        fb[i * 4 + 2] = 0;
        fb[i * 4 + 3] = 255;
    }
    var k: u32 = 0;
    while (k < cmd_n) : (k += 1) {
        switch (cmds[k]) {
            .meshlet => |m| fillTriangleFixed(fb, m.verts, m.rgba),
            .analytic => |a| switch (a.kind) {
                0 => fillFixedRect(fb, @min(a.a, a.c), @min(a.b, a.d), @intCast(@abs(a.c - a.a)), @intCast(@abs(a.d - a.b)), a.rgba),
                1 => fillCircleFixed(fb, a.a, a.b, a.c, a.rgba),
                else => {},
            },
            .glyph => |g| drawGlyph(fb, g),
            .quad => |q| fillFixedRect(fb, q.x, q.y, q.w, q.h, q.rgba),
        }
    }
    return @intCast(RGBA_BYTES);
}

// ---- deterministic spatial audio ----

const Voice = struct {
    active: bool = false,
    phase: u32 = 0,
    step: u32 = 0,
    wave: u32 = 0,
    gain_q8: i32 = 0,
    pan_q8: i32 = 0, // -256..256 (mono fold: 256 - abs(pan)/2)
    left: i64 = 0,
};

var voices: [MAX_VOICES]Voice = undefined;

fn audioReset() void {
    var i: usize = 0;
    while (i < MAX_VOICES) : (i += 1) voices[i] = .{};
}

fn isqrt64(v: u64) u64 {
    if (v == 0) return 0;
    var x: u64 = v;
    var y: u64 = (x + 1) / 2;
    var guard: u32 = 0;
    while (y < x and guard < 64) : (guard += 1) {
        x = y;
        y = (x + v / x) / 2;
    }
    return x;
}

/// Queue one deterministic spatial voice. Positions are Q8.8 world units;
/// gain_q8 is 0..256; wave 0 sine / 1 square / 2 saw / 3 triangle; freq_hz
/// 0..20000; duration_ms is the voice lifetime in milliseconds. Returns the
/// voice slot 0..15, or -1 when the voice table is full.
pub fn play_spatial_voice(src_x: i32, src_z: i32, listen_x: i32, listen_z: i32, gain_q8: i32, wave: i32, freq_hz: i32, duration_ms: i32) i32 {
    const dx: i64 = @as(i64, src_x) - @as(i64, listen_x);
    const dz: i64 = @as(i64, src_z) - @as(i64, listen_z);
    const dist_q8: i64 = @intCast(isqrt64(@intCast(dx * dx + dz * dz)));
    const dist_px: i64 = dist_q8 >> 8;
    const atten: i64 = @divTrunc(@as(i64, 256) * 256, 256 + dist_px);
    const g = std.math.clamp(gain_q8, 0, 256);
    const g_final: i32 = @intCast(@divTrunc(@as(i64, g) * atten, 256));
    const pan_raw: i64 = if (dist_q8 > 0) @divTrunc(dx * 256, dist_q8) else 0;
    const pan: i32 = @intCast(std.math.clamp(pan_raw, -256, 256));
    const fq = std.math.clamp(freq_hz, 0, 20000);
    const step: u32 = @intCast(@divTrunc(@as(i64, fq) * 4294967296, SAMPLE_RATE));
    const dur = std.math.clamp(duration_ms, 0, 10000);
    const samples: i64 = @divTrunc(@as(i64, dur) * SAMPLE_RATE, 1000);
    var slot: u32 = 0;
    while (slot < MAX_VOICES) : (slot += 1) {
        if (!voices[slot].active) {
            voices[slot] = .{
                .active = samples > 0 and g_final > 0,
                .phase = 0,
                .step = step,
                .wave = @intCast(std.math.clamp(wave, 0, 3)),
                .gain_q8 = g_final,
                .pan_q8 = pan,
                .left = samples,
            };
            return @intCast(slot);
        }
    }
    return -1;
}

fn voiceSample(v: *Voice) i32 {
    const idx: u32 = (v.phase >> 20) & 0xFFF;
    const raw: i32 = switch (v.wave) {
        0 => @as(i32, c.SIN_LUT[idx]),
        1 => if ((v.phase & 0x80000000) != 0) 30000 else -30000,
        2 => @as(i32, @intCast(v.phase >> 16)) - 32768,
        else => blk: {
            const t: i32 = @intCast(v.phase >> 16);
            break :blk if (t < 32768) (t * 2 - 32768) else (98304 - t * 2);
        },
    };
    v.phase +%= v.step;
    return raw;
}

/// Generate `samples` mono 16-bit deterministic PCM samples into `dst`.
/// Returns the number of samples written (== samples).
pub fn pull_audio(dst: []i16) i32 {
    var s: usize = 0;
    while (s < dst.len) : (s += 1) {
        var sum: i64 = 0;
        var i: usize = 0;
        while (i < MAX_VOICES) : (i += 1) {
            if (!voices[i].active) continue;
            const raw = voiceSample(&voices[i]);
            // spatial fold: gain x (256 - |pan|/2) / 256
            const spatial: i64 = 256 - @divTrunc(@as(i64, @intCast(@abs(voices[i].pan_q8))), 2);
            sum += @divTrunc(@as(i64, raw) * voices[i].gain_q8 * spatial, 65536);
            voices[i].left -= 1;
            if (voices[i].left <= 0) voices[i].active = false;
        }
        const clamped = std.math.clamp(sum, -32768, 32767);
        dst[s] = @intCast(clamped);
    }
    return @intCast(dst.len);
}

// ---- input / tick / deterministic state ----

/// Current input bitmask (low 16 key bits, touch fields above).
pub fn read_input() u32 {
    return c.rd32(c.ADDR_INPUT);
}

/// Clear presentation queues, advance one fixed 60 Hz engine tick, return the
/// new frame counter.
pub fn step_tick() i32 {
    clearFrame();
    engine.frame();
    return @intCast(c.rd32(c.ADDR_FRAME));
}

/// Incremental Merkle state hash after the f-th frame (same definition as
/// lila_state_hash / lila_state_hash_abi).
pub fn state_hash(frame: u32) u64 {
    return tt.stateHash(frame);
}

/// LSA1 snapshot image size (44 + flat memory + physics trailer).
pub fn snapshot_size() usize {
    return tt.imageSize();
}

/// Serialize the full deterministic engine state into `dst` as LSA1.
pub fn snapshot_save(dst: []u8) i32 {
    const extra = tt.extraSize();
    const need: usize = 44 + @as(usize, c.MEM_SIZE) + extra;
    if (dst.len < need) return -1;
    const out = dst[0..need];
    @memset(out[0..44], 0);
    std.mem.writeInt(u32, out[0..4], tt.SNAP_MAGIC, .little);
    std.mem.writeInt(u32, out[4..8], tt.SNAP_VERSION, .little);
    std.mem.writeInt(u32, out[8..12], c.rd32(c.ADDR_FRAME), .little);
    std.mem.writeInt(u32, out[12..16], c.MEM_SIZE, .little);
    std.mem.writeInt(u64, out[16..24], engine.computeSchemaSig(), .little);
    std.mem.writeInt(u32, out[24..28], @intCast(c.spawn_denied_total & 0xFFFFFFFF), .little);
    std.mem.writeInt(u32, out[28..32], @intCast(c.stream_drop_total & 0xFFFFFFFF), .little);
    std.mem.writeInt(u32, out[32..36], c.sram_dirty, .little);
    @memcpy(out[44 .. 44 + c.MEM_SIZE], c.mem[0..]);
    if (extra != 0) {
        if (tt.writeExtra(out[44 + c.MEM_SIZE ..]) != extra) return -1;
    }
    return 0;
}

/// Load an LSA1 image; returns the stored frame number (>= 0) or -1.
pub fn snapshot_load(src: []const u8) i32 {
    if (src.len < 44 + @as(usize, c.MEM_SIZE)) return -1;
    const f = tt.deserializeInto(src) catch |e| {
        c.last_error = switch (e) {
            tt.DeserError.BadMagic => c.ERR_SNAP_MAGIC,
            tt.DeserError.BadVersion => c.ERR_SNAP_VERSION,
            tt.DeserError.BadSize => c.ERR_SNAP_SIZE,
            tt.DeserError.BadSchema => c.ERR_SNAP_SCHEMA,
        };
        return -1;
    };
    clearFrame();
    return @intCast(f);
}

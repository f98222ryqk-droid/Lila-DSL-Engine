//! v93 slice 8 — FIXED-STEP ALPHA BLEND (draw position interpolation).
//!
//! The simulation runs at 60 Hz. The display may run at 120 or 240. To keep
//! motion smooth the draw positions are interpolated between the LAST TWO
//! frames' vertex streams:
//!
//!     out = prev + (cur - prev) * alpha
//!
//! `alpha` is the fraction of the way from the previous frame to the current
//! one at the moment the host presents. With a host rate of N Hz and a 60 Hz
//! step, the fraction is `60 / N`:
//!     120 Hz -> 0.5, 240 Hz -> 0.25.
//!
//! DEFAULT = OFF (`rate = 0`). The blend then returns BEFORE touching a
//! single byte, and the stream is exactly what the engine produced — today's
//! output, byte for byte, on every cart.
//!
//! The snapshot lives in STATIC memory (never c.mem), so no state hash and no
//! snapshot hash can see it. Only the 14-byte vertices move; u/v, colour and
//! token are copied through untouched.

const c = @import("core.zig");
const render = @import("render.zig");

/// Host display rate. 0 = off (today's output). Other values: 120, 240.
pub var rate: u16 = 0;
/// alpha in Q8 (0..256). 128 at 120 Hz, 64 at 240 Hz, 0 when off.
pub var alpha_q8: u16 = 0;
/// Frames blended since the last reset.
pub var blended_frames: u64 = 0;
/// Vertices moved by the last blend.
pub var last_moved: u32 = 0;
/// Largest |delta| in pixels seen by the last blend (diagnostic).
pub var last_max_delta: u32 = 0;

const SNAP_CAP: u32 = c.MAX_VERTS;
var snap: [SNAP_CAP][14]u8 = undefined;
var snap_n: u32 = 0;
var have_snap: bool = false;

pub fn off() bool {
    return rate == 0;
}

pub fn setRate(n: u16) void {
    if (n == 120) {
        rate = 120;
        alpha_q8 = 128;
    } else if (n == 240) {
        rate = 240;
        alpha_q8 = 64;
    } else {
        rate = 0;
        alpha_q8 = 0;
    }
    have_snap = false;
    snap_n = 0;
}

pub fn reset() void {
    have_snap = false;
    snap_n = 0;
    blended_frames = 0;
    last_moved = 0;
    last_max_delta = 0;
}

inline fn blendI16(prev: i16, cur: i16, a: u16) i16 {
    const d: i32 = @as(i32, cur) - @as(i32, prev);
    return @intCast(@as(i32, prev) + @divTrunc(d * @as(i32, @intCast(a)), 256));
}

/// End-of-frame hook. Called by the engine after the draw fns have filled the
/// stream. Copies the current stream into the snapshot, or — when a rate is
/// set — blends the live stream against the previous snapshot first.
pub fn frameEnd() void {
    const n = @min(render.streamCount(), SNAP_CAP);
    if (off()) {
        // today's path: nothing is written, only the snapshot is kept
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (render.vertBytes(i)) |v| snap[i] = v.*;
        }
        snap_n = n;
        have_snap = true;
        last_moved = 0;
        last_max_delta = 0;
        return;
    }
    if (!have_snap or snap_n == 0) {
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (render.vertBytes(i)) |v| snap[i] = v.*;
        }
        snap_n = n;
        have_snap = true;
        last_moved = 0;
        last_max_delta = 0;
        return;
    }
    const m = @min(n, snap_n);
    var moved: u32 = 0;
    var max_d: u32 = 0;
    var i: u32 = 0;
    while (i < m) : (i += 1) {
        const p = render.vertRaw(i) orelse continue;
        const prev = &snap[i];
        const px = @as(i16, @bitCast(@as(u16, @intCast(p[0])) | (@as(u16, @intCast(p[1])) << 8)));
        const py = @as(i16, @bitCast(@as(u16, @intCast(p[2])) | (@as(u16, @intCast(p[3])) << 8)));
        const qx = @as(i16, @bitCast(@as(u16, @intCast(prev[0])) | (@as(u16, @intCast(prev[1])) << 8)));
        const qy = @as(i16, @bitCast(@as(u16, @intCast(prev[2])) | (@as(u16, @intCast(prev[3])) << 8)));
        const nx = blendI16(qx, px, alpha_q8);
        const ny = blendI16(qy, py, alpha_q8);
        const dx = @abs(@as(i32, px) - @as(i32, qx));
        const dy = @abs(@as(i32, py) - @as(i32, qy));
        const dd: u32 = @intCast(@max(dx, dy));
        if (dd > max_d) max_d = dd;
        if (dd > 0) moved += 1;
        const ux: u16 = @bitCast(nx);
        const uy: u16 = @bitCast(ny);
        p[0] = @truncate(ux);
        p[1] = @truncate(ux >> 8);
        p[2] = @truncate(uy);
        p[3] = @truncate(uy >> 8);
    }
    // the blended frame becomes the new "previous"
    i = 0;
    while (i < n) : (i += 1) {
        if (render.vertBytes(i)) |v| snap[i] = v.*;
    }
    snap_n = n;
    have_snap = true;
    last_moved = moved;
    last_max_delta = max_d;
    blended_frames +%= 1;
}

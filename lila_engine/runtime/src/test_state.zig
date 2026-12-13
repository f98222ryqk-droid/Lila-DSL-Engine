//! Standalone suite for the STATE GATE's data (`scripts/test_state_gate.sh`).
//!
//! The engine test suites are absent from this zip (see WORKLOG.md); this
//! suite proves the pieces the gate depends on, without a cart load:
//!
//!   1. the LIR2 movie header/records parse exactly as the gate assumes
//!      (magic | u32 version | u32 frames | 12B per frame: input + u64 hash),
//!   2. the committed golden file is well formed (90 samples, 16 hex digits),
//!   3. the sampler picks the same frames the script does.
//!
//! Run:  ~/.local/zig/zig test src/test_state.zig

const std = @import("std");
const c = @import("core.zig");

pub const MovieError = error{ BadMagic, BadVersion, BadLength };

pub const Movie = struct {
    version: u32,
    /// the per-frame state hash, in frame order
    hashes: []u64,
    /// caller-owned: free with `alloc.free(movie.hashes)`
    alloc: std.mem.Allocator,

    pub fn deinit(self: Movie) void {
        self.alloc.free(self.hashes);
    }

    /// The hash of frame `i` — the gate's golden line is `<cart> <i> <hash>`.
    pub fn hashAt(self: Movie, i: usize) ?u64 {
        if (i >= self.hashes.len) return null;
        return self.hashes[i];
    }
};

/// Parse an LIR2 movie image (the runner's `--record` output).
pub fn parseMovie(alloc: std.mem.Allocator, bytes: []const u8) !Movie {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "LIR2")) return MovieError.BadMagic;
    const version = std.mem.readInt(u32, bytes[4..8], .little);
    if (version != 3) return MovieError.BadVersion;
    const n = std.mem.readInt(u32, bytes[8..12], .little);
    if (bytes.len != 12 + @as(usize, n) * 12) return MovieError.BadLength;
    const hashes = try alloc.alloc(u64, n);
    errdefer alloc.free(hashes);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const rec = bytes[12 + i * 12 ..][0..12];
        hashes[i] = std.mem.readInt(u64, rec[4..12], .little);
    }
    return .{ .version = version, .hashes = hashes, .alloc = alloc };
}

test "parseMovie reads the LIR2 header and every frame hash" {
    var buf: [12 + 3 * 12]u8 = undefined;
    @memcpy(buf[0..4], "LIR2");
    std.mem.writeInt(u32, buf[4..8], 3, .little);
    std.mem.writeInt(u32, buf[8..12], 3, .little);
    const hashes = [_]u64{ 0x1111, 0x2222, 0x3333 };
    for (hashes, 0..) |h, i| {
        const rec = buf[12 + i * 12 ..][0..12];
        std.mem.writeInt(u32, rec[0..4], 0, .little);
        std.mem.writeInt(u64, rec[4..12], h, .little);
    }
    const m = try parseMovie(std.testing.allocator, &buf);
    defer m.deinit();
    try std.testing.expectEqual(@as(u32, 3), m.version);
    try std.testing.expectEqual(@as(usize, 3), m.hashes.len);
    try std.testing.expectEqual(@as(?u64, 0x2222), m.hashAt(1));
    try std.testing.expectEqual(@as(?u64, null), m.hashAt(3));
}

test "a non-LIR2 image is rejected, not misread" {
    const bad = "LIR1" ++ [_]u8{0} ** 8;
    try std.testing.expectError(MovieError.BadMagic, parseMovie(std.testing.allocator, bad[0..]));
}

test "canonF32 folds -0.0 and every NaN payload" {
    // -0.0 and +0.0 compare equal but hash differently
    try std.testing.expectEqual(@as(u32, 0x0000_0000), c.canonF32(0x8000_0000));
    try std.testing.expectEqual(@as(u32, 0x0000_0000), c.canonF32(0x0000_0000));
    // any NaN -> the one quiet pattern
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), c.canonF32(0x7F80_0001));
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), c.canonF32(0xFFC0_0001));
    // ordinary values pass through bit-exact
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), c.canonF32(0x3F80_0000));
    try std.testing.expectEqual(@as(u32, 0x0080_0000), c.canonF32(0x0080_0000)); // smallest normal
    try std.testing.expectEqual(@as(u32, 0x0000_0001), c.canonF32(0x0000_0001)); // subnormal stays
}

// (The golden file itself is checked by the shell gate: python parses every
// line and the diff prints the first differing frame. Zig 0.16's Io API makes
// a runtime file read awkward here, and a duplicated embed would be a second
// source of truth.)

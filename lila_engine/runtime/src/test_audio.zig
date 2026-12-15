//! S2 audio unit pins: constants, distance/attenuation math and a raw PCM
//! resampler exact value.

const std = @import("std");
const audio = @import("audio.zig");

test "audio constants and frozen note table first entry are exact" {
    try std.testing.expectEqual(@as(u32, 44100), audio.SR);
    try std.testing.expectEqual(@as(u32, 248), audio.BLOCK);
    try std.testing.expectEqual(@as(u32, 128), audio.HALF_BYTES);
    try std.testing.expectEqual(@as(u32, 1592507), audio.NOTE_STEPS[0]);
    try std.testing.expectEqual(@as(i32, 256), audio.d2AttenQ8(256));
    try std.testing.expectEqual(@as(i32, 109), audio.d2AttenQ8(512));
    try std.testing.expectEqual(@as(i32, 36), audio.d2AttenQ8(1024));
    try std.testing.expectEqual(@as(i32, 0), audio.d2AttenQ8(2048));
}

test "audio distance, pan and resampler exact values" {
    try std.testing.expectEqual(@as(i64, 362), audio.d2DistRaw(256, 0, 256, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, 0), audio.d2DistRaw(0, 0, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i32, 181), audio.d2PanDotQ8(0, 0, 0, 256, 0, 256, 256, 0, 0, 362));
    try std.testing.expectEqual(@as(i32, 256), audio.d2PanTotal(200, 100));

    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{ 0, 64, 127, 0x80 }, 44100);
    try std.testing.expectEqual(@as(i32, 0), audio.d1InterpAt(0, false, 0));
    try std.testing.expectEqual(@as(i32, 64 << 8), audio.d1InterpAt(0, false, 1 << 32));
    try std.testing.expectEqual(@as(i32, 32 << 8), audio.d1InterpAt(0, false, 1 << 31));
    try std.testing.expectEqual(@as(i32, 24448), audio.d1InterpAt(0, false, (1 << 32) + (1 << 31)));
    try std.testing.expectEqual(@as(i32, -64 << 8), audio.d1InterpAt(0, true, (3 << 32) + (1 << 31)));

    audio.d1Reset();
    var bytes = [_]u8{127} ** 65;
    audio.d1LoadRaw(0, &bytes, 44100);
    try std.testing.expectEqual(@as(i32, 0), audio.d1Play(0, 256, 0, 0));
    audio.d1Mix(65);
    try std.testing.expectEqual(@as(i16, 508), audio.d1OutL()[1]);
    try std.testing.expectEqual(@as(i16, 32512), audio.d1OutL()[64]);
}

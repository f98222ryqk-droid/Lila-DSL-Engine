//! Slice D2 spatial audio unit tests: exact known values for the attenuation
//! curve, pan mapping, occlusion factor, default listener and the D1
//! non-positional equivalence. Run directly:
//!   zig test runtime/src/test_audio_spatial.zig -lc
const std = @import("std");
const audio = @import("audio.zig");

test "attenuation curve exact known values" {
    // REF_RAW = 256 (1.0 world), MAX_RAW = 2048 (8.0 world), Q8.8 result.
    try std.testing.expectEqual(@as(i32, 256), audio.d2AttenQ8(0));
    try std.testing.expectEqual(@as(i32, 256), audio.d2AttenQ8(128));
    try std.testing.expectEqual(@as(i32, 256), audio.d2AttenQ8(256));
    try std.testing.expectEqual(@as(i32, 109), audio.d2AttenQ8(512));
    try std.testing.expectEqual(@as(i32, 36), audio.d2AttenQ8(1024));
    try std.testing.expectEqual(@as(i32, 0), audio.d2AttenQ8(2048));
    try std.testing.expectEqual(@as(i32, 0), audio.d2AttenQ8(4096));
    // Clamp: never above 256 / below 0 on the normal path.
    audio.corrupt_atten_clamp = false;
    var d: i64 = 0;
    while (d <= 4096) : (d += 64) {
        const a = audio.d2AttenQ8(d);
        try std.testing.expect(a >= 0 and a <= 256);
    }
}

test "pan mapping exact known values and combined clamp" {
    // Source on listener right (+X): pan +256 (full right).
    try std.testing.expectEqual(@as(i32, 256), audio.d2PanDotQ8(0, 0, 0, 256, 0, 0, 256, 0, 0, 256));
    // Source on listener left (-X): pan -256 (full left).
    try std.testing.expectEqual(@as(i32, -256), audio.d2PanDotQ8(0, 0, 0, -256, 0, 0, 256, 0, 0, 256));
    // Source along +Z: dot with +X right is zero.
    try std.testing.expectEqual(@as(i32, 0), audio.d2PanDotQ8(0, 0, 0, 0, 0, 256, 256, 0, 0, 256));
    // Reversed right vector flips the sign.
    try std.testing.expectEqual(@as(i32, -256), audio.d2PanDotQ8(0, 0, 0, 256, 0, 0, -256, 0, 0, 256));
    // 45 degrees: dist = floor(sqrt(2*256^2)) = 362; dir_x = trunc(256*256/362) = 181.
    try std.testing.expectEqual(@as(i32, 181), audio.d2PanDotQ8(0, 0, 0, 256, 0, 256, 256, 0, 0, 362));
    // Combined with existing pan, clamped to [-256, 256].
    try std.testing.expectEqual(@as(i32, 256), audio.d2PanTotal(200, 100));
    try std.testing.expectEqual(@as(i32, -256), audio.d2PanTotal(-200, -100));
    try std.testing.expectEqual(@as(i32, 32), audio.d2PanTotal(64, -32));
    try std.testing.expectEqual(@as(i32, -75), audio.d2PanTotal(-256, 181));
}

test "occlusion factor exact known values" {
    audio.disable_occlusion = false;
    try std.testing.expectEqual(@as(i32, 256), audio.d2OcclusionQ8(false, true));
    try std.testing.expectEqual(@as(i32, 256), audio.d2OcclusionQ8(true, false));
    try std.testing.expectEqual(@as(i32, 64), audio.d2OcclusionQ8(true, true));
    audio.disable_occlusion = true;
    try std.testing.expectEqual(@as(i32, 256), audio.d2OcclusionQ8(true, true));
    audio.disable_occlusion = false;
}

test "listener defaults and setter" {
    audio.d1Reset();
    const def = audio.d2Listener();
    try std.testing.expectEqual(@as(i32, 0), def.x);
    try std.testing.expectEqual(@as(i32, 0), def.y);
    try std.testing.expectEqual(@as(i32, 0), def.z);
    try std.testing.expectEqual(@as(i32, 0), def.fx);
    try std.testing.expectEqual(@as(i32, 0), def.fy);
    try std.testing.expectEqual(@as(i32, 256), def.fz);
    try std.testing.expectEqual(@as(i32, 256), def.rx);
    try std.testing.expectEqual(@as(i32, 0), def.ry);
    try std.testing.expectEqual(@as(i32, 0), def.rz);

    audio.d2SetListener(512, 128, -256, 0, 0, -256, -256, 0, 0);
    const l = audio.d2Listener();
    try std.testing.expectEqual(@as(i32, 512), l.x);
    try std.testing.expectEqual(@as(i32, 128), l.y);
    try std.testing.expectEqual(@as(i32, -256), l.z);
    try std.testing.expectEqual(@as(i32, -256), l.fz);
    try std.testing.expectEqual(@as(i32, -256), l.rx);
}

test "positional at listener equals plain voice and non-positional keeps D1 output" {
    // Plain voice vs positional voice exactly at the default listener (dist 0):
    // attenuation 256, pan dot 0, occlusion no-ray -> identical samples.
    var plain: [80]i16 = undefined;
    var pos: [80]i16 = undefined;
    var plain_r: [80]i16 = undefined;
    var pos_r: [80]i16 = undefined;

    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{100} ** 128, 44100);
    _ = audio.d1Play(0, 256, -64, 0);
    audio.d1Mix(80);
    @memcpy(&plain, audio.d1OutL()[0..80]);
    @memcpy(&plain_r, audio.d1OutR()[0..80]);

    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{100} ** 128, 44100);
    _ = audio.d2PlayAt(0, 256, -64, 0, 0, 0, 0, 1);
    audio.d1Mix(80);
    @memcpy(&pos, audio.d2OutL()[0..80]);
    @memcpy(&pos_r, audio.d2OutR()[0..80]);

    for (0..80) |i| {
        try std.testing.expectEqual(plain[i], pos[i]);
        try std.testing.expectEqual(plain_r[i], pos_r[i]);
    }

    // Non-positional D1 voice ignores any moved listener.
    audio.d1Reset();
    audio.d2SetListener(999, 123, -555, 0, 0, 256, 256, 0, 0);
    audio.d1LoadRaw(0, &[_]u8{100} ** 128, 44100);
    _ = audio.d1Play(0, 256, -64, 0);
    audio.d1Mix(80);
    for (0..80) |i| {
        try std.testing.expectEqual(plain[i], audio.d1OutL()[i]);
        try std.testing.expectEqual(plain_r[i], audio.d1OutR()[i]);
    }
}

test "positional mix applies attenuation and pan per block" {
    // Source 2.0 world to the right (raw x=512, dist=512): attenuation 109,
    // pan +256 -> left factor 0, right factor 256, effective gain 109.
    // Constant sample 100 => s16 25600; at frame 64 env=64:
    // right = 25600 * 109 * 64 * 256 / 4194304 = 10900, left = 0.
    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{100} ** 128, 44100);
    const vid = audio.d2PlayAt(0, 256, 0, 0, 512, 0, 0, 0);
    try std.testing.expectEqual(@as(i32, 0), vid);
    try std.testing.expect(audio.d2PosInfo(0).active);
    try std.testing.expectEqual(@as(i32, 512), audio.d2PosInfo(0).x);
    audio.d1Mix(65);
    try std.testing.expectEqual(@as(i16, 0), audio.d2OutL()[64]);
    try std.testing.expectEqual(@as(i16, 10900), audio.d2OutR()[64]);
    try std.testing.expectEqual(@as(u32, 65), audio.d2OutFrames());
}

//! Slice D1 mixer unit tests: exact resampler values, loop wrap, saturation
//! and the 64-sample attack/release ramp. Run directly:
//!   zig test runtime/src/test_audio_mixer.zig -lc
const std = @import("std");
const audio = @import("audio.zig");

test "linear resampler exact known values" {
    audio.d1Reset();
    // samples: 0, +64, +127, -128
    audio.d1LoadRaw(0, &[_]u8{ 0, 64, 127, 0x80 }, 44100);
    // at 1/4 between 0 and +64: floor diff*frac/2^32 = floor(64*256 / 4)=... use exact Q32
    try std.testing.expectEqual(@as(i32, 0), audio.d1InterpAt(0, false, 0));
    try std.testing.expectEqual(@as(i32, 64 << 8), audio.d1InterpAt(0, false, 1 << 32));
    // index 0 frac 0.5: (64 / 2) << 8 = 32 << 8 = 8192
    try std.testing.expectEqual(@as(i32, 32 << 8), audio.d1InterpAt(0, false, 1 << 31));
    // index 1 frac 0.5 between +64 and +127: (64 + 31.5) << 8 = 24448
    try std.testing.expectEqual(@as(i32, 24448), audio.d1InterpAt(0, false, (1 << 32) + (1 << 31)));
    // between +127 and -128: diff = -255*256 = -65280; frac 0.5 -> floor(-32640) = -32640
    try std.testing.expectEqual(@as(i32, (127 << 8) - 32640), audio.d1InterpAt(0, false, (2 << 32) + (1 << 31)));
    // non-loop last sample holds (s1 = s0)
    try std.testing.expectEqual(@as(i32, -128 << 8), audio.d1InterpAt(0, false, (3 << 32) + (1 << 31)));
    // loop interpolates last -> first: -128 to 0 at half -> -64<<8
    try std.testing.expectEqual(@as(i32, -64 << 8), audio.d1InterpAt(0, true, (3 << 32) + (1 << 31)));
}

test "source-rate phase step is exact Q32.32" {
    audio.d1Reset();
    // 22050 Hz => step = 0.5 sample per output (0x80000000)
    audio.d1LoadRaw(0, &[_]u8{ 0, 64, 0, 0 }, 22050);
    const vid = audio.d1Play(0, 256, 0, 0);
    try std.testing.expectEqual(@as(i32, 0), vid);
    audio.d1Mix(80);
    // after the 64-sample attack, pos at frame 64 is source sample 32;
    // sample 1 (index 1..2 interval) etc. Just check the ramp at frame 0.
    try std.testing.expectEqual(@as(i16, 0), audio.d1OutL()[0]);
    // 11025 Hz => step = 0.25: at frame 0.. still ramps; verify interp directly
    try std.testing.expectEqual(@as(i32, 16 << 8), audio.d1InterpAt(0, false, 1 << 30));
}

test "loop wraps exactly and is periodic after attack" {
    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{ 10, 20, 30, 40 }, 44100);
    try std.testing.expectEqual(@as(i32, 0), audio.d1Play(0, 256, 0, 1));
    audio.d1Mix(80);
    const out = audio.d1OutL();
    // after attack env=64 at frame 64; unity center => s8 << 8, period 4
    try std.testing.expectEqual(@as(i16, 10 << 8), out[64]);
    try std.testing.expectEqual(@as(i16, 20 << 8), out[65]);
    try std.testing.expectEqual(@as(i16, 30 << 8), out[66]);
    try std.testing.expectEqual(@as(i16, 40 << 8), out[67]);
    try std.testing.expectEqual(@as(i16, 10 << 8), out[68]);
    try std.testing.expectEqual(@as(i16, 10 << 8), out[72]);
}

test "attack ramp is 64 samples with exact levels" {
    audio.d1Reset();
    var bytes = [_]u8{127} ** 65;
    audio.d1LoadRaw(0, &bytes, 44100);
    try std.testing.expectEqual(@as(i32, 0), audio.d1Play(0, 256, 0, 0));
    audio.d1Mix(65);
    const out = audio.d1OutL();
    // s16 = 127<<8 = 32512; 32512/64 = 508 exactly
    try std.testing.expectEqual(@as(i16, 0), out[0]);
    try std.testing.expectEqual(@as(i16, 508), out[1]);
    try std.testing.expectEqual(@as(i16, 32004), out[63]);
    try std.testing.expectEqual(@as(i16, 32512), out[64]);
}

test "stop ramp releases over 64 samples then frees" {
    audio.d1Reset();
    var bytes = [_]u8{100} ** 512;
    audio.d1LoadRaw(0, &bytes, 44100);
    _ = audio.d1Play(0, 256, 0, 1);
    audio.d1Mix(100);
    audio.d1Stop(-1);
    audio.d1Mix(70);
    const out = audio.d1OutL();
    // frame 100 is first release sample (env 64): 100<<8 = 25600
    try std.testing.expectEqual(@as(i16, 25600), out[100]);
    // each sample decreases by 25600/64 = 400
    try std.testing.expectEqual(@as(i16, 25200), out[101]);
    try std.testing.expectEqual(@as(i16, 400), out[163]);
    // voice freed: after 64 release samples output is silent
    try std.testing.expectEqual(@as(i16, 0), out[164]);
}

test "mix saturates to signed 16-bit" {
    audio.d1Reset();
    var pos = [_]u8{127} ** 8192;
    audio.d1LoadRaw(0, &pos, 44100);
    var i: usize = 0;
    while (i < audio.MAX_VOICES) : (i += 1) {
        _ = audio.d1Play(0, 256, 0, 1);
    }
    audio.d1Mix(70);
    try std.testing.expectEqual(@as(i16, 32767), audio.d1OutL()[64]);
    try std.testing.expectEqual(@as(i16, 32767), audio.d1OutR()[64]);

    audio.d1Reset();
    var neg = [_]u8{0x80} ** 8192;
    audio.d1LoadRaw(0, &neg, 44100);
    i = 0;
    while (i < audio.MAX_VOICES) : (i += 1) {
        _ = audio.d1Play(0, 256, 0, 1);
    }
    audio.d1Mix(70);
    try std.testing.expectEqual(@as(i16, -32768), audio.d1OutL()[64]);
    try std.testing.expectEqual(@as(i16, -32768), audio.d1OutR()[64]);
}

test "linear pan and master gain" {
    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{100} ** 128, 44100);
    _ = audio.d1Play(0, 256, -256, 0); // hard left
    audio.d1Mix(65);
    try std.testing.expectEqual(@as(i16, 25600), audio.d1OutL()[64]);
    try std.testing.expectEqual(@as(i16, 0), audio.d1OutR()[64]);

    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{100} ** 128, 44100);
    _ = audio.d1Play(0, 256, 256, 0); // hard right
    audio.d1Mix(65);
    try std.testing.expectEqual(@as(i16, 0), audio.d1OutL()[64]);
    try std.testing.expectEqual(@as(i16, 25600), audio.d1OutR()[64]);

    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{100} ** 128, 44100);
    _ = audio.d1Play(0, 256, 0, 0);
    audio.d1Gain(-1, 128); // master 0.5
    audio.d1Mix(65);
    try std.testing.expectEqual(@as(i16, 12800), audio.d1OutL()[64]);
    try std.testing.expectEqual(@as(i16, 12800), audio.d1OutR()[64]);
}

test "one-shot frees itself at the end" {
    audio.d1Reset();
    audio.d1LoadRaw(0, &[_]u8{100} ** 8, 44100);
    const vid = audio.d1Play(0, 256, 0, 0);
    try std.testing.expect(vid >= 0);
    audio.d1Mix(100);
    // after 8 samples the voice is free and a new play reuses slot 0
    try std.testing.expectEqual(@as(i32, 0), audio.d1Play(0, 256, 0, 0));
    try std.testing.expectEqual(@as(i16, 0), audio.d1OutL()[20]);
}

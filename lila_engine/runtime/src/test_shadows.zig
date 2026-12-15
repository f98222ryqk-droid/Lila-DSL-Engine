//! S2 shadows unit pins: Q16 conversion/rounding, caster caps, disc
//! footprint, exact mesh bounds and E2 cart config latches.

const std = @import("std");
const ss = @import("softshadow.zig");

test "shadow Q16 conversion and rounding exact values" {
    try std.testing.expectEqual(@as(i32, 65536), ss.toQ16(1.0));
    try std.testing.expectEqual(@as(i32, -32768), ss.toQ16(-0.5));
    try std.testing.expectEqual(@as(i32, 0), ss.toQ16(0.0));
    try std.testing.expectEqual(@as(i32, 0), ss.toQ16(std.math.nan(f32)));
    try std.testing.expectEqual(@as(i32, 0), ss.roundQ16(0));
    try std.testing.expectEqual(@as(i32, 0), ss.roundQ16(32767));
    try std.testing.expectEqual(@as(i32, 1), ss.roundQ16(32768));
    try std.testing.expectEqual(@as(i32, -1), ss.roundQ16(-32768));
    try std.testing.expectEqual(@as(i32, 2), ss.roundQ16(98304));
}

test "shadow caster caps, footprint and mesh bound exact values" {
    try std.testing.expectEqual(@as(i32, 4 * 65536), ss.casterCapQ16For(false));
    try std.testing.expectEqual(@as(i32, 32 * 65536), ss.casterCapQ16For(true));
    try std.testing.expectEqual(@as(i32, 80), ss.footprintTexelsQ16(5 * 65536, 16 * 65536));
    try std.testing.expectEqual(@as(i32, 512), ss.footprintTexelsQ16(32 * 65536, 16 * 65536));
    try std.testing.expectEqual(@as(i32, 0), ss.footprintTexelsQ16(0, 16 * 65536));
    const v = [_]i32{
        -1024, -384, -192,
        1024,  -384, -192,
        1024,  384,  -192,
        -1024, 384,  -192,
        -1024, -384, 192,
        1024,  -384, 192,
        1024,  384,  192,
        -1024, 384,  192,
    };
    const b = ss.meshBoundQ24(&v).?;
    try std.testing.expectEqual(@as(i32, 0), b.cx);
    try std.testing.expectEqual(@as(i32, 0), b.cy);
    try std.testing.expectEqual(@as(i32, 0), b.cz);
    try std.testing.expectEqual(@as(i32, 1024), b.hx);
    try std.testing.expectEqual(@as(i32, 384), b.hy);
    try std.testing.expectEqual(@as(i32, 192), b.hz);
    try std.testing.expectApproxEqAbs(@as(f32, 4.337338), ss.meshRadiusQ24(b), 0.00001);
    try std.testing.expect(ss.meshBoundQ24(&[_]i32{ 1, 2 }) == null);
}

test "shadow cart config reset and casters toggle are exact" {
    ss.resetCart();
    try std.testing.expect(!ss.allCastersActive());
    try std.testing.expectEqual(@as(i32, 4 * 65536), ss.casterCapQ16());
    ss.setCasters(1);
    try std.testing.expect(ss.allCastersActive());
    try std.testing.expect(ss.saw_casters_op);
    try std.testing.expectEqual(@as(i32, 32 * 65536), ss.casterCapQ16());
    ss.setLightRadiusRaw(12345);
    try std.testing.expectEqual(@as(i32, 12345), ss.cart_radius_raw);
    ss.setPcss(1);
    try std.testing.expect(ss.cart_pcss);
    ss.resetCart();
    try std.testing.expect(!ss.cart_pcss);
    try std.testing.expectEqual(@as(i32, 0), ss.cart_radius_raw);
    try std.testing.expect(!ss.allCastersActive());
}

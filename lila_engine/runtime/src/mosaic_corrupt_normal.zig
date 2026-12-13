//! Mosaic slice 2 — deliberate-corruption probe (octahedral normal).
//! The gate runs this FIRST and requires a NON-ZERO exit: one flipped normal
//! byte must move the decoded direction by more than the codec's 0.4 deg
//! bound. A clean exit means the corruption went unnoticed.
const std = @import("std");
const octa = @import("octa_normal.zig");

pub fn main() !void {
    const src = [3]f32{ 0.26726124, 0.5345225, 0.8017837 };
    var enc = octa.encode(src[0], src[1], src[2]);
    enc[1] ^= 0x01; // flip one normal byte
    const d = octa.decode(enc);
    const dot = @max(-1.0, @min(1.0, src[0] * d[0] + src[1] * d[1] + src[2] * d[2]));
    const deg = std.math.acos(dot) * 180.0 / std.math.pi;
    std.debug.print("CORRUPT normal flipped_byte_err_deg={d:.6}\n", .{deg});
    if (deg <= 0.4) {
        std.debug.print("CORRUPT normal NOT DETECTED\n", .{});
        return; // exit 0: vacuous
    }
    std.process.exit(3);
}

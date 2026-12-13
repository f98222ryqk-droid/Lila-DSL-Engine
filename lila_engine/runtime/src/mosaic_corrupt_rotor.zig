//! Mosaic slice 2 — deliberate-corruption probe (rotor sign).
//! The gate runs this FIRST and requires a NON-ZERO exit: flipping one rotor
//! component's sign must move the applied point. A clean exit means the
//! rotor check is vacuous.
const std = @import("std");
const rotor = @import("rotor.zig");

pub fn main() !void {
    const q = rotor.fromAxisAngle(0, 0, 1, 0.7);
    var bad = q;
    bad[3] = -bad[3]; // flip the rotor's nonzero rotation component sign
    const a = rotor.applyPoint(q, 1.0, 2.0, 3.0);
    const b = rotor.applyPoint(bad, 1.0, 2.0, 3.0);
    const dx = a[0] - b[0];
    const dy = a[1] - b[1];
    const dz = a[2] - b[2];
    const delta = @sqrt(dx * dx + dy * dy + dz * dz);
    std.debug.print("CORRUPT rotor flipped_sign_delta={d:.6}\n", .{delta});
    if (delta <= 1e-3) {
        std.debug.print("CORRUPT rotor NOT DETECTED\n", .{});
        return;
    }
    std.process.exit(3);
}

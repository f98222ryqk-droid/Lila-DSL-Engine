//! S2 physics unit pins: capsule-on-capsule rolling damping.
//! Exact values for the documented coefficient (8.0 /s) and the sabotage latch.

const std = @import("std");
const phys = @import("phys3d.zig");

test "capsule rolling damping coefficient and exact decay" {
    try std.testing.expectEqual(@as(f32, 8.0), phys.CAPSULE_ROLL_DAMPING);
    @setFloatMode(.strict);
    phys.reset();
    phys.cartSetGravity(phys.vec3(0.0, -9.8, 0.0));
    // Static support capsule along X, dynamic capsule lying parallel on top.
    phys.cartAddCapsule(phys.vec3(-3.0, 0.0, 0.0), phys.vec3(3.0, 0.0, 0.0), 0.25);
    const id = phys.cartAddBodyCapsule(phys.vec3(-0.5, 0.45, 0.0), phys.vec3(0.5, 0.45, 0.0), 0.25, 1.0, 0.0, 0.0);
    try std.testing.expectEqual(@as(i32, 0), id);
    phys.cartSetBodyAngVel(0, phys.vec3(4.0, 0.0, 0.0));
    const pts = phys.cartStep(1.0 / 60.0);
    try std.testing.expect(pts >= 2);
    const w = phys.cartBodyAngVel(0).?;
    // One substep: 4.0 / (1 + 8.0 / 60.0) = 3.5294118.
    try std.testing.expectApproxEqAbs(@as(f32, 3.5294118), w.x, 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), w.y, 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), w.z, 0.000001);
}

test "capsule rolling damping sabotage skips decay and latches" {
    @setFloatMode(.strict);
    phys.reset();
    phys.cartSetGravity(phys.vec3(0.0, -9.8, 0.0));
    phys.cartAddCapsule(phys.vec3(-3.0, 0.0, 0.0), phys.vec3(3.0, 0.0, 0.0), 0.25);
    _ = phys.cartAddBodyCapsule(phys.vec3(-0.5, 0.45, 0.0), phys.vec3(0.5, 0.45, 0.0), 0.25, 1.0, 0.0, 0.0);
    phys.cartSetBodyAngVel(0, phys.vec3(4.0, 0.0, 0.0));
    phys.corrupt_capsule_roll = true;
    _ = phys.cartStep(1.0 / 60.0);
    phys.corrupt_capsule_roll = false;
    try std.testing.expect(phys.sabotage_capsule_roll_landed);
    const w = phys.cartBodyAngVel(0).?;
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), w.x, 0.00001);
    // A fresh reset clears the sabotage latch.
    phys.reset();
    try std.testing.expect(!phys.sabotage_capsule_roll_landed);
}

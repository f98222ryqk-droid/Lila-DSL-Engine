//! A1 — standalone probe entry for the 3D collision world.
//!
//! Runs the same fixed world and query checksum as the runner's
//! `--phys-probe`. The gate builds this binary with `zig build-exe` to prove
//! the module compiles and its numbers, then also checks the runner flag.

const phys = @import("phys3d.zig");

pub fn main() void {
    phys.runProbe();
}

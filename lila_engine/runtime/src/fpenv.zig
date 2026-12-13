//! v93 slice 5 — the float environment lock.
//!
//! On x86/x86_64 the SSE control register (MXCSR) can be told to FLUSH
//! subnormals to zero (FTZ, bit 15) and to treat denormals as zero (DAZ,
//! bit 6). A host, a maths library or an audio driver may leave either bit
//! set; that silently changes float results and therefore the state hash.
//! `lock()` clears BOTH bits and returns the previous value; `restore()`
//! puts the old value back. The engine calls `lock()` on every native entry.
//!
//! WASM: not needed and not done. wasm32 has no FTZ/DAZ state — its float
//! operations are IEEE-754 with subnormals preserved, so there is nothing to
//! lock. `bits()` returns 0 there and `isLocked()` returns true.
//!
//! Non-x86 native: no such register is reachable from this tree, so the
//! module reports "not applicable" instead of guessing.
//!
//! Assembly notes (measured, not guessed):
//!   * Zig 0.16's internal x86 assembler rejects `stmxcsr`/`ldmxcsr` with a
//!     register operand, with `[%[p]]` and with `(%[p])`: only a memory
//!     CONSTRAINT works, and only in the `"=m"` form.
//!   * `"m"` as an INPUT constraint emits a bad encoding (register), which
//!     raises a general protection fault at run time in ReleaseSafe.
//! So the value to load is written through a *volatile* store into a static
//! slot, and the asm names that slot with an `"=m"` operand. The engine is
//! single-threaded at this entry point; the slots are static on purpose.

const std = @import("std");
const builtin = @import("builtin");

pub const FTZ_BIT: u32 = 1 << 15;
pub const DAZ_BIT: u32 = 1 << 6;
pub const MASK_BOTH: u32 = FTZ_BIT | DAZ_BIT;

var mx_in: u32 align(16) = 0;
var mx_out: u32 align(16) = 0;

pub const Saved = struct {
    applicable: bool,
    old: u32,
};

pub fn applicable() bool {
    return builtin.cpu.arch == .x86 or builtin.cpu.arch == .x86_64;
}

/// The live MXCSR value (0 when the register does not exist here).
pub fn bits() u32 {
    if (comptime applicable()) return bitsX86();
    return 0;
}

// Only reached when `applicable()` is true at comptime, so wasm and aarch64
// never instantiate this function (no asm in their code).
fn bitsX86() u32 {
    asm volatile ("stmxcsr %[m]"
        : [m] "=m" (mx_out),
    );
    return @as(*volatile u32, &mx_out).*;
}

fn write(v: u32) void {
    if (comptime applicable()) writeX86(v);
}

fn writeX86(v: u32) void {
    @as(*volatile u32, &mx_in).* = v;
    asm volatile ("ldmxcsr %[m]"
        : [m] "=m" (mx_in),
    );
}

/// Clear FTZ and DAZ. Idempotent; returns the previous value for restore().
pub fn lock() Saved {
    if (!applicable()) return .{ .applicable = false, .old = 0 };
    const old = bits();
    write(old & ~MASK_BOTH);
    return .{ .applicable = true, .old = old };
}

/// Put the saved value back (process exit, or a host that wants its own).
pub fn restore(s: Saved) void {
    if (!s.applicable) return;
    write(s.old);
}

/// True when the register exists and both bits are clear.
pub fn isLocked() bool {
    if (!applicable()) return true; // nothing to lock
    return (bits() & MASK_BOTH) == 0;
}

//! v93 slice 5 — the float environment lock. F1: RNE lock + ARM64 FPCR.
//!
//! On x86/x86_64 the SSE control register (MXCSR) can be told to FLUSH
//! subnormals to zero (FTZ, bit 15), to treat denormals as zero (DAZ,
//! bit 6), or to round toward zero/down/up (RC, bits 13..14). A host, a
//! maths library or an audio driver may leave any of them set; that
//! silently changes float results and therefore the state hash.
//!
//! `lock()` saves the host value, clears FTZ and DAZ, forces the rounding
//! mode to Round-to-Nearest-Even (RC = 00), and returns the previous value.
//! `restore()` puts the host value back. `guard()` is the RAII form used at
//! the engine entry points (`engine.frame`, `lila_init`, `lila_call_fn`).
//!
//! ARM64: the same lock on FPCR — FZ (bit 24) and FZ16 (bit 19) cleared,
//! RMode (bits 22..23) set to 00 (RNE). Bits are packed into the same u32
//! shape the x86 MXCSR functions return (the low 32 bits cover all of them).
//!
//! WASM: not needed and not done. wasm32 has no FTZ/DAZ state — its float
//! operations are IEEE-754 with subnormals preserved, so there is nothing to
//! lock. `bits()` returns 0 there and `isLocked()` returns true.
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
/// x86 MXCSR rounding-control bits (RC). RNE is 00.
pub const ROUND_MASK: u32 = 0x6000;
/// ARM64 FPCR: FZ16 (bit 19), RMode (bits 22..23), FZ (bit 24). RNE is 00.
pub const ARM_FZ16_BIT: u32 = 1 << 19;
pub const ARM_RMODE_MASK: u32 = 0x00C0_0000;
pub const ARM_FZ_BIT: u32 = 1 << 24;
pub const ARM_MASK: u32 = ARM_FZ16_BIT | ARM_RMODE_MASK | ARM_FZ_BIT;

var mx_in: u32 align(16) = 0;
var mx_out: u32 align(16) = 0;

pub const Saved = struct {
    applicable: bool,
    old: u32,
};

/// RAII guard: `var g = fpenv.guard(); defer g.restore();`
pub const Guard = struct {
    saved: Saved,
    pub fn restore(self: Guard) void {
        if (!self.saved.applicable) return;
        write(self.saved.old);
    }
};

fn isX86() bool {
    return builtin.cpu.arch == .x86 or builtin.cpu.arch == .x86_64;
}
fn isArm() bool {
    return builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .aarch64_be;
}

pub fn applicable() bool {
    return isX86() or isArm();
}

/// The live control register value (0 when the register does not exist).
/// ARM64 returns the low 32 bits of FPCR (all locked bits live there).
pub fn bits() u32 {
    if (comptime isX86()) return bitsX86();
    if (comptime isArm()) return bitsArm();
    return 0;
}

// Only reached when applicable() is true at comptime, so wasm never
// instantiates these functions (no asm in its code).
fn bitsX86() u32 {
    asm volatile ("stmxcsr %[m]"
        : [m] "=m" (mx_out),
    );
    return @as(*volatile u32, &mx_out).*;
}

fn bitsArm() u32 {
    var v: u64 = 0;
    asm volatile ("mrs %[r], fpcr"
        : [r] "=r" (v),
    );
    return @truncate(v);
}

fn write(v: u32) void {
    if (comptime isX86()) writeX86(v);
    if (comptime isArm()) writeArm(v);
}

fn writeX86(v: u32) void {
    @as(*volatile u32, &mx_in).* = v;
    asm volatile ("ldmxcsr %[m]"
        : [m] "=m" (mx_in),
    );
}

fn writeArm(v: u32) void {
    const w: u64 = v;
    asm volatile ("msr fpcr, %[r]"
        :
        : [r] "r" (w),
    );
}

/// Clear FTZ/DAZ and force RNE. Idempotent; returns the previous value for
/// restore(). On ARM64 clears FZ/FZ16 and forces RMode=00.
pub fn lock() Saved {
    if (!applicable()) return .{ .applicable = false, .old = 0 };
    const old = bits();
    const cleared = old & ~MASK_BOTH; // fp_rules pins this exact clear (FTZ|DAZ)
    const locked = if (comptime isArm()) old & ~ARM_MASK else cleared & ~ROUND_MASK;
    write(locked);
    return .{ .applicable = true, .old = old };
}

/// RAII form: saves the host control state now; restore() on scope exit.
pub fn guard() Guard {
    return .{ .saved = lock() };
}

/// Put the saved value back (process exit, or a host that wants its own).
pub fn restore(s: Saved) void {
    if (!s.applicable) return;
    write(s.old);
}

/// True when the register exists and FTZ/DAZ are clear and the rounding mode
/// is Round-to-Nearest-Even (ARM: FZ/FZ16 clear, RMode=00).
pub fn isLocked() bool {
    if (!applicable()) return true; // nothing to lock
    const v = bits();
    if (comptime isArm()) return (v & ARM_MASK) == 0;
    return (v & (MASK_BOTH | ROUND_MASK)) == 0;
}

/// TEST-ONLY sabotage hook for scripts/test_fp_native.sh's anti-vacuous leg.
/// The engine never calls it. It lets the gate leave FTZ/DAZ ON on purpose
/// and assert that the differential test catches the resulting mismatches.
pub fn testOnlySetFtz(on: bool) void {
    if (!applicable()) return;
    const v = if (on) bits() | MASK_BOTH else bits() & ~MASK_BOTH;
    write(v);
}

/// TEST-ONLY raw control write for the lock/restore leg (scripts/test_fp_native.sh).
pub fn testOnlyWrite(v: u32) void {
    if (!applicable()) return;
    write(v);
}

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
//! ARM64: the same policy on FPCR, which is a different register layout (the
//! low 32 bits are NOT bit-compatible with MXCSR). The locked policy is:
//!   * FZ (bit 24) = 0, FZ16 (bit 19) = 0  (subnormals preserved)
//!   * RMode (bits 22..23) = 00            (RNE)
//!   * DN (bit 25) = 1                     (default NaN = 0x7FC00000, canonical)
//!   * AHP (bit 26) = 0, trap enables bits 8..12 and 15 = 0
//! That matches the x86 X86_MXCSR_LOCKED = 0x1F80 policy (masks on, RNE, no
//! FTZ/DAZ, no traps). See docs/ARM64_FP_AUDIT.md and scripts/test_v3.sh.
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
/// The audited x86-64 MXCSR value after lock(): exception masks on, RC=00,
/// FTZ=0, DAZ=0. 0x1F80 is the power-on default and the lock's target.
pub const X86_MXCSR_LOCKED: u32 = 0x1F80;
/// ARM64 FPCR fields. RNE is RMode=00.
pub const ARM_FZ16_BIT: u32 = 1 << 19;
pub const ARM_RMODE_MASK: u32 = 0x00C0_0000;
pub const ARM_FZ_BIT: u32 = 1 << 24;
pub const ARM_DN_BIT: u32 = 1 << 25; // default NaN (canonical 0x7FC00000)
pub const ARM_AHP_BIT: u32 = 1 << 26; // alternative half-precision
/// Trap enables: IOE(8) DZE(9) OFE(10) UFE(11) IXE(12) IDE(15).
pub const ARM_TRAP_MASK: u32 = 0x0000_9F00;
/// Bits lock() clears on ARM64: FZ, FZ16, RMode, AHP, trap enables.
pub const ARM_CLEAR_MASK: u32 = ARM_FZ16_BIT | ARM_RMODE_MASK | ARM_FZ_BIT | ARM_AHP_BIT | ARM_TRAP_MASK;
/// Bits isLocked() requires to be clear on ARM64.
pub const ARM_MASK: u32 = ARM_CLEAR_MASK;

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

/// ARM64 locked FPCR value from a host value: clear FZ/FZ16/RMode/AHP/traps,
/// set DN so every NaN result is the canonical default NaN 0x7FC00000.
pub fn armLockedValue(old: u32) u32 {
    return (old & ~ARM_CLEAR_MASK) | ARM_DN_BIT;
}

/// True when an ARM64 FPCR value satisfies the locked policy.
pub fn armValueLocked(v: u32) bool {
    return (v & ARM_CLEAR_MASK) == 0 and (v & ARM_DN_BIT) != 0;
}

/// Clear FTZ/DAZ and force RNE. Idempotent; returns the previous value for
/// restore(). On ARM64 applies armLockedValue (FZ/FZ16/RMode/AHP/traps clear,
/// DN set).
pub fn lock() Saved {
    if (!applicable()) return .{ .applicable = false, .old = 0 };
    const old = bits();
    const cleared = old & ~MASK_BOTH; // fp_rules pins this exact clear (FTZ|DAZ)
    const locked = if (comptime isArm()) armLockedValue(old) else cleared & ~ROUND_MASK;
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
    if (comptime isArm()) return armValueLocked(v);
    return (v & (MASK_BOTH | ROUND_MASK)) == 0;
}

/// TEST-ONLY sabotage hook for scripts/test_fp_native.sh's anti-vacuous leg.
/// The engine never calls it. It lets the gate leave FTZ/DAZ ON on purpose
/// and assert that the differential test catches the resulting mismatches.
pub fn testOnlySetFtz(on: bool) void {
    if (!applicable()) return;
    const mask: u32 = if (comptime isArm()) ARM_FZ_BIT else MASK_BOTH;
    const v = if (on) bits() | mask else bits() & ~mask;
    write(v);
}

/// TEST-ONLY raw control write for the lock/restore leg (scripts/test_fp_native.sh).
pub fn testOnlyWrite(v: u32) void {
    if (!applicable()) return;
    write(v);
}

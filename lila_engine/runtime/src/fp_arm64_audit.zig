//! V3 — ARM64 FPCR audit and canonical-NaN execution proof.
//!
//! Builds for x86_64 and aarch64-linux-musl. On ARM64 it reads and writes the
//! real FPCR under QEMU or on hardware; on x86_64 it checks the MXCSR 0x1F80
//! reference and prints the same digest. scripts/test_v3.sh compares the two
//! digests and runs the sabotage legs on the ARM64 binary.
//!
//! Env: FP_ARM64_SABOTAGE = fz | dn | round | restore  (anti-vacuous legs)
const std = @import("std");
const builtin = @import("builtin");
const fpenv = @import("fpenv.zig");
const core = @import("core.zig");

const is_arm = builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .aarch64_be;
var checks: u32 = 0;
var failures: u32 = 0;

fn check(ok: bool, comptime what: []const u8, args: anytype) void {
    checks += 1;
    if (!ok) {
        failures += 1;
        std.debug.print("FP_ARM64 FAIL " ++ what ++ "\n", args);
    }
}

fn f32bits(v: f32) u32 {
    return @bitCast(v);
}
fn f64bits(v: f64) u64 {
    return @bitCast(v);
}
fn bf32(b: u32) f32 {
    return @bitCast(b);
}
fn mix32(h: *u64, v: u32) void {
    h.* ^= v;
    h.* *%= 0x0000_0100_0000_01B3;
}
fn mix64(h: *u64, v: u64) void {
    h.* ^= v;
    h.* *%= 0x0000_0100_0000_01B3;
}

pub fn main() void {
    const sab: []const u8 = if (std.c.getenv("FP_ARM64_SABOTAGE")) |s| std.mem.span(s) else "";
    const arm = is_arm;

    // ---- 1. register policy: dirty host value -> lock -> restore ----
    if (arm) {
        const orig = fpenv.bits();
        std.debug.print("FP_ARM64 register=FPCR orig=0x{x:0>8}\n", .{orig});

        // Every control bit the audit names should be readable back. QEMU 7.2
        // does not store the trap-enable bits (they read 0); report what is
        // writable so the audit names that gap instead of hiding it.
        const patterns = [_]u32{
            fpenv.ARM_FZ_BIT,
            fpenv.ARM_FZ16_BIT,
            1 << 22,
            1 << 23,
            (1 << 22) | (1 << 23),
            fpenv.ARM_DN_BIT,
            fpenv.ARM_AHP_BIT,
        };
        for (patterns) |p| {
            fpenv.testOnlyWrite(p);
            const got = fpenv.bits();
            check((got & p) == p, "FPCR write 0x{x:0>8} read 0x{x:0>8}", .{ p, got });
        }
        fpenv.testOnlyWrite(fpenv.ARM_TRAP_MASK);
        const trap_writable = fpenv.bits() & fpenv.ARM_TRAP_MASK;
        std.debug.print("FP_ARM64 traps writable=0x{x:0>8} requested=0x{x:0>8}\n", .{ trap_writable, fpenv.ARM_TRAP_MASK });

        const dirty: u32 = fpenv.ARM_FZ_BIT | fpenv.ARM_FZ16_BIT |
            (1 << 22) | fpenv.ARM_AHP_BIT | trap_writable;
        fpenv.testOnlyWrite(dirty);
        const before = fpenv.bits();
        check((before & fpenv.ARM_CLEAR_MASK) == dirty, "dirty FPCR read 0x{x:0>8}, wrote 0x{x:0>8}", .{ before, dirty });

        const saved = fpenv.lock();
        const locked = fpenv.bits();
        if (std.mem.eql(u8, sab, "fz")) {
            fpenv.testOnlyWrite(fpenv.bits() | fpenv.ARM_FZ_BIT);
            std.debug.print("FP_ARM64 SABOTAGE fz landed FPCR=0x{x:0>8}\n", .{fpenv.bits()});
        } else if (std.mem.eql(u8, sab, "dn")) {
            fpenv.testOnlyWrite(fpenv.bits() & ~fpenv.ARM_DN_BIT);
            std.debug.print("FP_ARM64 SABOTAGE dn landed FPCR=0x{x:0>8}\n", .{fpenv.bits()});
        } else if (std.mem.eql(u8, sab, "round")) {
            fpenv.testOnlyWrite((fpenv.bits() & ~fpenv.ARM_RMODE_MASK) | (1 << 22));
            std.debug.print("FP_ARM64 SABOTAGE round landed FPCR=0x{x:0>8}\n", .{fpenv.bits()});
        }
        const after = fpenv.bits();
        check((after & fpenv.ARM_CLEAR_MASK) == 0, "FPCR clear bits remain 0x{x:0>8} (locked=0x{x:0>8})", .{ after & fpenv.ARM_CLEAR_MASK, locked });
        check((after & fpenv.ARM_DN_BIT) != 0, "FPCR DN not set: 0x{x:0>8}", .{after});
        check(fpenv.isLocked(), "fpenv.isLocked false after lock", .{});
        std.debug.print("FP_ARM64 lock old=0x{x:0>8} locked=0x{x:0>8} isLocked={}\n", .{ before, locked, fpenv.isLocked() });

        fpenv.restore(saved);
        if (std.mem.eql(u8, sab, "restore")) {
            fpenv.testOnlyWrite(fpenv.bits() & ~fpenv.ARM_FZ_BIT);
            std.debug.print("FP_ARM64 SABOTAGE restore landed FPCR=0x{x:0>8}\n", .{fpenv.bits()});
        }
        const restored = fpenv.bits();
        check(restored == before, "restore wrote 0x{x:0>8}, expected 0x{x:0>8}", .{ restored, before });
        std.debug.print("FP_ARM64 restore value=0x{x:0>8}\n", .{restored});

        // guard() scopes the lock and restores the host value.
        fpenv.testOnlyWrite(dirty);
        {
            const g = fpenv.guard();
            defer g.restore();
            check(fpenv.isLocked(), "guard inside not locked", .{});
        }
        check(fpenv.bits() == dirty, "guard restore got 0x{x:0>8}, expected 0x{x:0>8}", .{ fpenv.bits(), dirty });
        fpenv.testOnlyWrite(orig);
    } else {
        // x86-64 reference: the locked value is MXCSR 0x1F80.
        const dirty: u32 = fpenv.X86_MXCSR_LOCKED | fpenv.FTZ_BIT | fpenv.DAZ_BIT | fpenv.ROUND_MASK;
        fpenv.testOnlyWrite(dirty);
        const before = fpenv.bits();
        check(before == dirty, "MXCSR dirty write 0x{x:0>8} read 0x{x:0>8}", .{ dirty, before });
        const saved = fpenv.lock();
        const locked = fpenv.bits();
        check(locked == fpenv.X86_MXCSR_LOCKED, "MXCSR locked 0x{x:0>8}, expected 0x1F80", .{locked});
        check(fpenv.isLocked(), "x86 isLocked false after lock", .{});
        std.debug.print("FP_ARM64 register=MXCSR orig=0x{x:0>8} locked=0x{x:0>8} isLocked={}\n", .{ before, locked, fpenv.isLocked() });
        fpenv.restore(saved);
        check(fpenv.bits() == before, "MXCSR restore got 0x{x:0>8}, expected 0x{x:0>8}", .{ fpenv.bits(), before });
    }

    // Everything below runs inside the lock on either architecture.
    const guard = fpenv.guard();
    defer guard.restore();

    // ---- 2. canonical NaN ----
    const qnan: f32 = bf32(0x7F81_2345);
    const snan: f32 = bf32(0x7F80_0001);
    const inf: f32 = std.math.inf(f32);
    const zero: f32 = 0.0;
    const one: f32 = 1.0;

    const nan_cases = [_]struct { name: []const u8, raw: u32 }{
        .{ .name = "0/0", .raw = f32bits(zero / zero) },
        .{ .name = "inf-inf", .raw = f32bits(inf - inf) },
        .{ .name = "sqrt(-1)", .raw = f32bits(@sqrt(-one)) },
        .{ .name = "qnan+1", .raw = f32bits(qnan + one) },
        .{ .name = "qnan*0", .raw = f32bits(qnan * zero) },
        .{ .name = "snan+1", .raw = f32bits(snan + one) },
    };
    for (nan_cases) |c| {
        const canon = core.canonF32(c.raw);
        check(canon == 0x7FC0_0000, "canonF32({s}) = 0x{x:0>8}, expected 0x7FC00000", .{ c.name, canon });
        std.debug.print("FP_ARM64 nan {s} raw=0x{x:0>8} canon=0x{x:0>8}\n", .{ c.name, c.raw, canon });
    }
    check(core.canonF32(0x7F80_0001) == 0x7FC0_0000, "sNaN payload not canonicalized", .{});
    check(core.canonF32(0xFFC0_0000) == 0x7FC0_0000, "negative QNaN not canonicalized", .{});
    check(core.canonF32(0x8000_0000) == 0, "-0.0 not folded", .{});

    const qnan64: f64 = @bitCast(@as(u64, 0x7FF8_1234_5678_9ABC));
    const nan64 = f64bits(qnan64 + @as(f64, 1.0));
    // The canonical form at the boundary is what goldens depend on. QEMU 7.2
    // ignores FPCR.DN for arithmetic and returns payload-propagating NaNs on
    // ARM64; core.canonF32/canonF64 fold every one to the single bit pattern.
    check(core.canonF64(nan64) == 0x7FF8_0000_0000_0000, "canonF64 = 0x{x:0>16}", .{core.canonF64(nan64)});
    check(fpenv.isLocked(), "lock lost after NaN cases", .{});
    std.debug.print("FP_ARM64 canonical_nan raw32=0x{x:0>8} raw64=0x{x:0>16} canon32=0x{x:0>8} canon64=0x{x:0>16}\n", .{ f32bits(inf - inf), nan64, core.canonF32(f32bits(inf - inf)), core.canonF64(nan64) });

    // ---- 3. subnormals preserved (FZ / FZ16 clear) ----
    const sub32: f32 = bf32(0x0000_0001);
    const sub32_double = f32bits(sub32 + sub32);
    check(sub32_double == 0x0000_0002, "f32 min subnormal doubled = 0x{x:0>8}, expected 0x00000002", .{sub32_double});
    const sub32_mul = f32bits(sub32 * bf32(0x4000_0000)); // * 2.0
    check(sub32_mul == 0x0000_0002, "f32 min subnormal * 2.0 = 0x{x:0>8}, expected 0x00000002", .{sub32_mul});
    const sub64: f64 = @bitCast(@as(u64, 0x0000_0000_0000_0001));
    const sub64_double = f64bits(sub64 + sub64);
    check(sub64_double == 0x0000_0000_0000_0002, "f64 min subnormal doubled = 0x{x:0>16}", .{sub64_double});
    std.debug.print("FP_ARM64 subnormal f32=0x{x:0>8} f64=0x{x:0>16}\n", .{ sub32_double, sub64_double });

    // ---- 4. rounding: RNE ties-to-even ----
    const half_ulp: f32 = bf32(0x3380_0000); // 2^-24
    const tie_even = f32bits(one + half_ulp); // tie between 1.0 (even) and 1+2^-23 -> 1.0
    check(tie_even == 0x3F80_0000, "RNE tie 1.0+2^-24 = 0x{x:0>8}, expected 0x3F800000", .{tie_even});
    const tie_odd = f32bits(bf32(0x3F80_0001) + half_ulp); // tie -> 0x3F800002
    check(tie_odd == 0x3F80_0002, "RNE tie odd = 0x{x:0>8}, expected 0x3F800002", .{tie_odd});
    std.debug.print("FP_ARM64 rounding tie_even=0x{x:0>8} tie_odd=0x{x:0>8}\n", .{ tie_even, tie_odd });

    // ---- 5. parity digest: same arithmetic on x86-64 and ARM64 ----
    const f32_cases = [_]u32{
        0x0000_0000, 0x8000_0000, 0x0000_0001, 0x007F_FFFF, 0x0080_0000,
        0x3F80_0000, 0xBF80_0000, 0x3F00_0000, 0x4000_0000, 0x4040_0000,
        0x7F7F_FFFF, 0x7F80_0000, 0xFF80_0000, 0x7FC0_0000, 0x7F81_2345,
        0x3F80_0001, 0x3380_0000, 0x4B00_0000, 0x4F00_0000, 0xFF7F_FFFF,
    };
    var h32: u64 = 0xCBF2_9CE4_8422_2325;
    for (f32_cases) |a| {
        for (f32_cases) |b| {
            const fa = bf32(a);
            const fb = bf32(b);
            mix32(&h32, core.canonF32(f32bits(fa + fb)));
            mix32(&h32, core.canonF32(f32bits(fa - fb)));
            mix32(&h32, core.canonF32(f32bits(fa * fb)));
            mix32(&h32, core.canonF32(f32bits(fa / fb)));
            if (fa >= 0.0) mix32(&h32, core.canonF32(f32bits(@sqrt(fa))));
        }
    }
    const f64_cases = [_]u64{
        0x0000_0000_0000_0000, 0x8000_0000_0000_0000, 0x0000_0000_0000_0001,
        0x000F_FFFF_FFFF_FFFF, 0x0010_0000_0000_0000, 0x3FF0_0000_0000_0000,
        0xBFF0_0000_0000_0000, 0x3FE0_0000_0000_0000, 0x4000_0000_0000_0000,
        0x7FEF_FFFF_FFFF_FFFF, 0x7FF0_0000_0000_0000, 0xFFF0_0000_0000_0000,
        0x7FF8_0000_0000_0000, 0x7FF8_1234_5678_9ABC,
    };
    var h64: u64 = 0xCBF2_9CE4_8422_2325;
    for (f64_cases) |a| {
        for (f64_cases) |b| {
            const da: f64 = @bitCast(a);
            const db: f64 = @bitCast(b);
            mix64(&h64, core.canonF64(f64bits(da + db)));
            mix64(&h64, core.canonF64(f64bits(da - db)));
            mix64(&h64, core.canonF64(f64bits(da * db)));
            mix64(&h64, core.canonF64(f64bits(da / db)));
            if (da >= 0.0) mix64(&h64, core.canonF64(f64bits(@sqrt(da))));
        }
    }
    std.debug.print("FP_ARM64 digest32=0x{x:0>16} digest64=0x{x:0>16}\n", .{ h32, h64 });

    if (failures == 0) {
        std.debug.print("FP_ARM64 PASS checks={d} failures=0\n", .{checks});
        return;
    }
    std.debug.print("FP_ARM64 FAIL failures={d} checks={d}\n", .{ failures, checks });
    std.process.exit(1);
}

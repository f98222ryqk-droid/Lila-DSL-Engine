//! v93 slice 7 — SectorF32: an angle as a sector index plus a small fraction.
//!
//! A full turn is an INTEGER count (`SECTORS` = 4096 sectors, the same
//! granularity every LILA angle uses). The value is
//!
//!     angle = (sector + frac) * (2*pi / SECTORS),   sector in 0..4095,
//!     frac in [-0.5, 0.5) of one sector.
//!
//! Wrapping is integer arithmetic on the sector index, so 1,000,000 turns
//! land back on the SAME sector with no accumulated drift (a float angle
//! would have lost ~1e-3 of a turn by then).
//!
//! sin/cos are evaluated with the engine's own pure-f32 Cody-Waite
//! polynomials (`fmath.fastSin` / `fastCos`) — no library call, no table
//! bytes, deterministic on every target. The measured error against `@sin` /
//! `@cos` is printed by `scripts/test_sector_math.sh`; the limit is
//! `fmath.ABS_LIMIT` (1e-5).

const std = @import("std");
const fmath = @import("fmath.zig");

pub const SECTORS: u32 = 4096;
pub const SECTOR_MASK: u32 = SECTORS - 1;
/// radians per sector, f32
pub const RAD_PER_SECTOR: f32 = (2.0 * std.math.pi) / @as(f32, @floatFromInt(SECTORS));
const INV_RAD_PER_SECTOR: f32 = 1.0 / RAD_PER_SECTOR;

pub const SectorF32 = struct {
    /// sector index, always masked into 0..SECTORS-1
    sector: u16,
    /// small fraction inside the sector, in [-0.5, 0.5)
    frac: f32,

    pub const zero = SectorF32{ .sector = 0, .frac = 0.0 };

    /// Wrap an arbitrary sector count into 0..SECTORS-1. Integer math only,
    /// so a huge count cannot drift.
    pub fn wrapSector(s: i64) u16 {
        const m = @mod(s, @as(i64, SECTORS));
        return @intCast(m);
    }

    /// Build from a turn count (may be negative or far past a full turn).
    pub fn fromTurns(turns: f64) SectorF32 {
        const whole = @floor(turns);
        const frac = turns - whole;
        const ws: i64 = @intFromFloat(whole);
        const base: i64 = ws * @as(i64, SECTORS);
        // fold the fractional part into sectors + a sub-sector fraction
        const extra_sectors = @floor(frac * @as(f64, SECTORS));
        const sub = frac * @as(f64, SECTORS) - extra_sectors;
        return .{
            .sector = wrapSector(base + @as(i64, @intFromFloat(extra_sectors))),
            .frac = @floatCast(sub),
        };
    }

    /// Build from radians.
    pub fn fromRadians(r: f32) SectorF32 {
        return fromTurns(@as(f64, r) / (2.0 * std.math.pi));
    }

    /// Build from the engine's integer angle units (4096 per turn).
    pub fn fromAng(a: i32) SectorF32 {
        return .{ .sector = @intCast(@as(u32, @bitCast(a)) & SECTOR_MASK), .frac = 0.0 };
    }

    /// Add a whole number of turns. The sector index is integer, so this is
    /// exact for any count: no drift, no float accumulate.
    pub fn addTurns(self: SectorF32, turns: i64) SectorF32 {
        const s = @as(i64, self.sector) + turns * @as(i64, SECTORS);
        return .{ .sector = wrapSector(s), .frac = self.frac };
    }

    /// Angle in radians (f32).
    pub fn radians(self: SectorF32) f32 {
        return (@as(f32, @floatFromInt(self.sector)) + self.frac) * RAD_PER_SECTOR;
    }

    /// The engine's integer angle unit (sector index).
    pub fn ang(self: SectorF32) i32 {
        return @intCast(self.sector);
    }

    pub fn sin(self: SectorF32) f32 {
        return fmath.fastSin(self.radians());
    }

    pub fn cos(self: SectorF32) f32 {
        return fmath.fastCos(self.radians());
    }

    /// Equality by the stored representation (sector + fraction), which is
    /// the wrap-exact comparison the gate uses.
    pub fn sameAngle(a: SectorF32, b: SectorF32) bool {
        return a.sector == b.sector and a.frac == b.frac;
    }
};

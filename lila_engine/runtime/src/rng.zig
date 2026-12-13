//! v93 slice 5 — SplitMix64 and WyRand, fixed seed, for NEW work only.
//!
//! Neither generator is reachable from a cartridge: the VM's random opcode
//! still uses `c.ADDR_RAND` (the LCG), so no existing cart's sequence can
//! change and no state hash can move. These are module-state generators for
//! hosts, tools and future opcodes.

const std = @import("std");

/// SplitMix64 (Steele, Lea & Flood). Period 2^64, seed = the whole state.
pub const SplitMix64 = struct {
    state: u64,

    pub fn init(seed: u64) SplitMix64 {
        return .{ .state = seed };
    }

    pub fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9E3779B97F4A7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    pub fn nextBelow(self: *SplitMix64, bound: u32) u32 {
        return @intCast(self.next() % bound);
    }
};

/// WyRand (wyrng). One add, one 128-bit multiply, one xor.
pub const WyRand = struct {
    state: u64,

    pub fn init(seed: u64) WyRand {
        return .{ .state = seed };
    }

    pub fn next(self: *WyRand) u64 {
        self.state +%= 0xA0761D6478BD642F;
        const m = @as(u128, self.state) * @as(u128, self.state ^ 0xE7037ED1A0B428DB);
        return @as(u64, @truncate(m)) ^ @as(u64, @truncate(m >> 64));
    }

    pub fn nextBelow(self: *WyRand, bound: u32) u32 {
        return @intCast(self.next() % bound);
    }
};

/// The seed the tests and the gate pin.
pub const TEST_SEED: u64 = 0x0123_4567_89AB_CDEF;

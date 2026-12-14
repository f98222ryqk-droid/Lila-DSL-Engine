//! v92 6.21: area latches/counters. Outside c.mem on purpose: the state-hash
//! goldens cover the 2 MB core image; entity x/y/vy stay in the hashed core.
const c = @import("core.zig");
const N = c.MAX_TYPES * c.MAX_ENT;
/// v97 Q9: ONE BIT PER AREA BOX (dense index in slot order, engine.areaCap()
/// bits), not one shared bit per candidate entity. Two boxes that overlap now
/// keep separate inside edges instead of fighting over a single bit.
pub var in_area: [N]u32 = .{0} ** N;
pub var enter_count: [N]i32 = .{0} ** N;
pub var leave_count: [N]i32 = .{0} ** N;
pub var area_last: [N]i32 = .{-1} ** N;

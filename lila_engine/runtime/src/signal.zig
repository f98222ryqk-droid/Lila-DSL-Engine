//! v92 6.21: area latches/counters. Outside c.mem on purpose: the state-hash
//! goldens cover the 2 MB core image; entity x/y/vy stay in the hashed core.
const c = @import("core.zig");
const N = c.MAX_TYPES * c.MAX_ENT;
pub var in_area: [N]u8 = .{0} ** N;
pub var enter_count: [N]i32 = .{0} ** N;
pub var leave_count: [N]i32 = .{0} ** N;
pub var area_last: [N]i32 = .{-1} ** N;

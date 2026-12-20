//! Slice 2a: host-side raw device input for the hidden `__InputRaw` pool.
//!
//! The action-map validation and the per-frame action math are baked into the
//! cart as ordinary LILA by `lilac` (compiler/src/input_format.rs). This
//! module is only the native host shim's bridge: it finds that hidden pool by
//! its magic pair and writes the raw device snapshot before each frame. The
//! Wasm build never imports this file, so feature-off runtime bytes stay
//! unchanged.

const c = @import("core.zig");

pub const RAW_WORDS: usize = 23;
pub const MAX_CONTROLLERS: usize = 4;

pub const MAGIC_HI: u16 = 0x494E; // "IN"
pub const MAGIC_LO: u16 = 0x5054; // "PT"
pub const RAW_FIELDS: u32 = 12;

const F_MAGIC_HI: u32 = 0;
const F_MAGIC_LO: u32 = 1;
const F_BTN: u32 = 2;
const F_AX0: u32 = 3;
const F_AX1: u32 = 4;
const F_AX2: u32 = 5;
const F_AX3: u32 = 6;
const F_KLO0: u32 = 7;
const F_KLO1: u32 = 8;
const F_KHI0: u32 = 9;
const F_KHI1: u32 = 10;
const F_TOUCH: u32 = 11;

/// Scan the loaded pools for the hidden raw-device schema (12 fields with the
/// `IN`/`PT` magic pair in cells 0 and 1 of row 0). Returns null for carts
/// without an `input_map`.
pub fn findRawPool() ?u32 {
    const np = @min(c.n_pools, c.MAX_POOLS);
    var p: u32 = 0;
    while (p < np) : (p += 1) {
        if (c.pool_nfields[p] != RAW_FIELDS) continue;
        const a0 = c.poolCellAddr(p, F_MAGIC_HI, 0, 0) orelse continue;
        const a1 = c.poolCellAddr(p, F_MAGIC_LO, 0, 0) orelse continue;
        if ((c.rd32(a0) & 0xffff) != MAGIC_HI) continue;
        if ((c.rd32(a1) & 0xffff) != MAGIC_LO) continue;
        return p;
    }
    return null;
}

fn writeCell(p: u32, f: u32, row: u32, v: u32) bool {
    const a = c.poolCellAddr(p, f, row, 0) orelse return false;
    c.wr32(a, v);
    return true;
}

/// Write one 23-word raw device frame into the hidden pool: words 0..2 are
/// keyboard/touch (row 0), then four controllers x (button mask, ax0..ax3).
pub fn writeRaw(pool: u32, words: *const [RAW_WORDS]u32) bool {
    const klo = words[0];
    const khi = words[1];
    const touch = words[2];
    if (!writeCell(pool, F_KLO0, 0, klo & 0xffff)) return false;
    if (!writeCell(pool, F_KLO1, 0, (klo >> 16) & 0xffff)) return false;
    if (!writeCell(pool, F_KHI0, 0, khi & 0xffff)) return false;
    if (!writeCell(pool, F_KHI1, 0, (khi >> 16) & 0xffff)) return false;
    if (!writeCell(pool, F_TOUCH, 0, touch & 0xffff)) return false;
    var r: usize = 0;
    while (r < MAX_CONTROLLERS) : (r += 1) {
        const base = 3 + r * 5;
        const row: u32 = @intCast(r);
        if (!writeCell(pool, F_BTN, row, words[base] & 0xffff)) return false;
        if (!writeCell(pool, F_AX0, row, words[base + 1])) return false;
        if (!writeCell(pool, F_AX1, row, words[base + 2])) return false;
        if (!writeCell(pool, F_AX2, row, words[base + 3])) return false;
        if (!writeCell(pool, F_AX3, row, words[base + 4])) return false;
    }
    return true;
}

/// DOM `KeyboardEvent.code` name -> bit index (same table as
/// compiler/src/input_format.rs and web/input_actions.js).
pub fn keyBit(name: []const u8) ?u7 {
    const names = [_][]const u8{
        "KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI", "KeyJ",
        "KeyK", "KeyL", "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR", "KeyS", "KeyT",
        "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ",
        "Digit1", "Digit2", "Digit3", "Digit4", "Digit5", "Digit6", "Digit7", "Digit8", "Digit9",
        "Digit0",
        "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown",
        "Space", "Enter", "Escape", "Tab", "Backspace",
        "ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight",
    };
    for (names, 0..) |n, i| {
        if (std.mem.eql(u8, n, name)) return @intCast(i);
    }
    return null;
}

const std = @import("std");

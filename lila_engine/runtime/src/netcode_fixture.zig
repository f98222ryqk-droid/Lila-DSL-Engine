//! C8 deterministic fixture simulation (f32 state only).
//!
//! Used by the probe/gate to exercise the transport-agnostic netcode core. It
//! is not imported by the engine runtime or the shipped Wasm module.

const std = @import("std");
const nc = @import("netcode.zig");

pub const PLAYER_COUNT: u8 = 2;
pub const BUTTON_LEFT: u8 = 1;
pub const BUTTON_RIGHT: u8 = 2;
pub const BUTTON_UP: u8 = 4;
pub const BUTTON_DOWN: u8 = 8;
pub const BUTTON_FIRE: u8 = 16;

pub const Player = struct {
    x: f32 = 0,
    y: f32 = 0,
    vx: f32 = 0,
    vy: f32 = 0,
    score: u32 = 0,
};

pub const State = struct {
    tick: u32 = 0,
    players: [nc.MAX_PLAYERS]Player = [_]Player{.{}} ** nc.MAX_PLAYERS,
};

/// 4-byte tick + MAX_PLAYERS * (4 f32 + u32 score) = 4 + 4*20 = 84 bytes.
pub const STATE_BYTES: usize = 4 + @as(usize, nc.MAX_PLAYERS) * 20;

pub const SimContext = struct {
    state: State = .{},
};

fn putF32(out: []u8, off: usize, v: f32) void {
    std.mem.writeInt(u32, out[off..][0..4], @bitCast(v), .little);
}
fn getF32(in: []const u8, off: usize) f32 {
    return @bitCast(std.mem.readInt(u32, in[off..][0..4], .little));
}
fn putU32(out: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, out[off..][0..4], v, .little);
}
fn getU32(in: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, in[off..][0..4], .little);
}

pub fn encodeState(st: *const State, out: []u8) usize {
    if (out.len < STATE_BYTES) return 0;
    putU32(out, 0, st.tick);
    var off: usize = 4;
    for (0..nc.MAX_PLAYERS) |p| {
        putF32(out, off + 0, st.players[p].x);
        putF32(out, off + 4, st.players[p].y);
        putF32(out, off + 8, st.players[p].vx);
        putF32(out, off + 12, st.players[p].vy);
        putU32(out, off + 16, st.players[p].score);
        off += 20;
    }
    return STATE_BYTES;
}

pub fn decodeState(bytes: []const u8, st: *State) bool {
    if (bytes.len != STATE_BYTES) return false;
    st.tick = getU32(bytes, 0);
    var off: usize = 4;
    for (0..nc.MAX_PLAYERS) |p| {
        st.players[p].x = getF32(bytes, off + 0);
        st.players[p].y = getF32(bytes, off + 4);
        st.players[p].vx = getF32(bytes, off + 8);
        st.players[p].vy = getF32(bytes, off + 12);
        st.players[p].score = getU32(bytes, off + 16);
        off += 20;
    }
    return true;
}

fn beginCb(ptr: *anyopaque, tick: u32) void {
    const self: *SimContext = @ptrCast(@alignCast(ptr));
    self.state.tick = tick;
}

fn inputCb(ptr: *anyopaque, cmd: nc.InputCmd) void {
    const self: *SimContext = @ptrCast(@alignCast(ptr));
    if (cmd.player >= nc.MAX_PLAYERS) return;
    const p = &self.state.players[cmd.player];
    const b = cmd.buttons;
    if ((b & BUTTON_LEFT) != 0) p.vx -= 0.25;
    if ((b & BUTTON_RIGHT) != 0) p.vx += 0.25;
    if ((b & BUTTON_UP) != 0) p.vy += 0.25;
    if ((b & BUTTON_DOWN) != 0) p.vy -= 0.25;
    if ((b & BUTTON_FIRE) != 0) p.score +%= 1 + (cmd.tick & 3);
}

fn endCb(ptr: *anyopaque) void {
    const self: *SimContext = @ptrCast(@alignCast(ptr));
    for (0..nc.MAX_PLAYERS) |pi| {
        const p = &self.state.players[pi];
        p.vx *= 0.98;
        p.vy *= 0.98;
        p.x += p.vx;
        p.y += p.vy;
        if (p.x < 0) {
            p.x = 0;
            p.vx = -p.vx * 0.5;
        }
        if (p.x > 63) {
            p.x = 63;
            p.vx = -p.vx * 0.5;
        }
        if (p.y < 0) {
            p.y = 0;
            p.vy = -p.vy * 0.5;
        }
        if (p.y > 63) {
            p.y = 63;
            p.vy = -p.vy * 0.5;
        }
    }
    self.state.tick +%= 1;
}

fn hashCb(ptr: *anyopaque) u64 {
    const self: *SimContext = @ptrCast(@alignCast(ptr));
    var buf: [STATE_BYTES]u8 = undefined;
    _ = encodeState(&self.state, &buf);
    return nc.hashBytes(&buf);
}

fn captureCb(ptr: *anyopaque, out: []u8) usize {
    const self: *SimContext = @ptrCast(@alignCast(ptr));
    return encodeState(&self.state, out);
}

fn restoreCb(ptr: *anyopaque, bytes: []const u8) bool {
    const self: *SimContext = @ptrCast(@alignCast(ptr));
    var next: State = .{};
    if (!decodeState(bytes, &next)) return false;
    self.state = next;
    return true;
}

pub fn sim(ctx: *SimContext) nc.Sim {
    return .{
        .ctx = @ptrCast(ctx),
        .beginFn = beginCb,
        .inputFn = inputCb,
        .endFn = endCb,
        .hashFn = hashCb,
        .captureFn = captureCb,
        .restoreFn = restoreCb,
    };
}

/// Deterministic scripted input for a player at a tick.
pub fn buttonsFor(player: u8, tick: u32) u8 {
    var h: u32 = 0x9E37_79B9;
    h ^= @as(u32, player) *% 0x85EB_CA6B;
    h ^= tick *% 0xC2B2_AE35;
    h ^= h >> 15;
    h *%= 0x2C1B_3C6D;
    h ^= h >> 12;
    var b: u8 = 0;
    const x = h & 7;
    if (x < 2) b |= BUTTON_LEFT else if (x < 4) b |= BUTTON_RIGHT;
    const y = (h >> 3) & 7;
    if (y < 2) b |= BUTTON_UP else if (y < 4) b |= BUTTON_DOWN;
    if (((h >> 6) & 15) == 3) b |= BUTTON_FIRE;
    return b;
}

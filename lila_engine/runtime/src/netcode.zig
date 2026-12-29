//! C8 — transport-agnostic multiplayer core.
//!
//! The core has NO socket dependency: it imports only `std.mem` / integer
//! helpers. The game state is reached through the `Sim` callback table, and
//! bytes leave through the `Transport.send` callback. The same file builds for
//! native tests and for `wasm32-freestanding`.
//!
//! Law:
//!   * one deterministic input command per player per tick (8-byte command
//!     encoding; duplicates for the same player+tick are ignored, conflicting
//!     duplicates are rejected);
//!   * the authority steps exactly one tick per `step()`: begin tick, apply
//!     each recorded command once, end tick;
//!   * state moves as versioned snapshots (`LC8S`, version 1) and deltas
//!     (`LC8D`, version 1) with hard size limits; a delta names its base tick
//!     and base state hash, so applying it to the wrong base fails loudly;
//!   * a client predicts ahead, and when authoritative state arrives it
//!     restores that state and REPLAYS its pending input commands through the
//!     same `stepTick` path used for prediction (the rollback replay path);
//!   * rollback depth is capped at MAX_ROLLBACK_DEPTH ticks: prediction stops
//!     advancing when the unconfirmed window reaches the cap.
//!
//! All fixture simulation math is f32. No new f64 state is added.

const std = @import("std");

// ---------------- hard limits ----------------

pub const MAX_PLAYERS: u8 = 4;
pub const MAX_STATE_BYTES: usize = 400;
pub const SNAPSHOT_HEADER: usize = 16;
pub const DELTA_HEADER: usize = 28;
pub const MAX_SNAPSHOT_BYTES: usize = 512;
pub const MAX_DELTA_BYTES: usize = 256;
pub const MAX_DELTA_ENTRIES: usize = 32;
pub const PKT_HEADER: usize = 16;
pub const MAX_PACKET_BYTES: usize = PKT_HEADER + MAX_SNAPSHOT_BYTES;
pub const MAX_CMD_BYTES: usize = 8;
pub const MAX_ROLLBACK_DEPTH: u32 = 16;
pub const MAX_JOIN_LEAD: u32 = 8;
pub const HISTORY_TICKS: usize = 64;

pub const FORMAT_VERSION: u16 = 1;
pub const SNAPSHOT_MAGIC: u32 = 0x5338_434C; // bytes "LC8S"
pub const DELTA_MAGIC: u32 = 0x4438_434C; // bytes "LC8D"
pub const PACKET_MAGIC: u32 = 0x4E38_434C; // bytes "LC8N"

// ---------------- error codes (named contract) ----------------

pub const ERR_OK: i32 = 0;
pub const ERR_BAD_ARG: i32 = -1;
pub const ERR_STATE_CAP: i32 = -2;
pub const ERR_SNAPSHOT_CAP: i32 = -3;
pub const ERR_SNAPSHOT_MAGIC: i32 = -4;
pub const ERR_SNAPSHOT_VERSION: i32 = -5;
pub const ERR_SNAPSHOT_SIZE: i32 = -6;
pub const ERR_DELTA_CAP: i32 = -7;
pub const ERR_DELTA_MAGIC: i32 = -8;
pub const ERR_DELTA_VERSION: i32 = -9;
pub const ERR_DELTA_SIZE: i32 = -10;
pub const ERR_DELTA_BASE: i32 = -11;
pub const ERR_DELTA_RANGE: i32 = -12;
pub const ERR_PACKET_CAP: i32 = -13;
pub const ERR_PACKET_MAGIC: i32 = -14;
pub const ERR_PACKET_VERSION: i32 = -15;
pub const ERR_PACKET_TYPE: i32 = -16;
pub const ERR_PACKET_SIZE: i32 = -17;
pub const ERR_BAD_PLAYER: i32 = -18;
pub const ERR_NOT_JOINED: i32 = -19;
pub const ERR_INPUT_CONFLICT: i32 = -20;
pub const ERR_TRANSPORT: i32 = -21;

pub fn errorName(code: i32) []const u8 {
    return switch (code) {
        ERR_OK => "netcode: ok",
        ERR_BAD_ARG => "netcode: bad argument or tick range",
        ERR_STATE_CAP => "netcode: state exceeds MAX_STATE_BYTES (400)",
        ERR_SNAPSHOT_CAP => "netcode: snapshot exceeds MAX_SNAPSHOT_BYTES (512) or output buffer",
        ERR_SNAPSHOT_MAGIC => "netcode: snapshot magic is not LC8S",
        ERR_SNAPSHOT_VERSION => "netcode: unsupported snapshot version (wants 1)",
        ERR_SNAPSHOT_SIZE => "netcode: snapshot length is invalid or does not match its header",
        ERR_DELTA_CAP => "netcode: delta exceeds MAX_DELTA_BYTES (256), MAX_DELTA_ENTRIES (32), or output buffer",
        ERR_DELTA_MAGIC => "netcode: delta magic is not LC8D",
        ERR_DELTA_VERSION => "netcode: unsupported delta version (wants 1)",
        ERR_DELTA_SIZE => "netcode: delta length is invalid, truncated, or has trailing bytes",
        ERR_DELTA_BASE => "netcode: delta base state hash or length does not match the supplied base",
        ERR_DELTA_RANGE => "netcode: delta entry range is out of bounds, empty, or not sorted",
        ERR_PACKET_CAP => "netcode: packet exceeds MAX_PACKET_BYTES (528) or output buffer",
        ERR_PACKET_MAGIC => "netcode: packet magic is not LC8N",
        ERR_PACKET_VERSION => "netcode: unsupported packet version (wants 1)",
        ERR_PACKET_TYPE => "netcode: unknown packet type",
        ERR_PACKET_SIZE => "netcode: packet length is invalid or payload is malformed",
        ERR_BAD_PLAYER => "netcode: player id or sender endpoint is out of range or mismatched",
        ERR_NOT_JOINED => "netcode: client has not joined / received its join snapshot",
        ERR_INPUT_CONFLICT => "netcode: conflicting duplicate input command for the same player+tick",
        ERR_TRANSPORT => "netcode: transport send callback missing or failed",
        else => "netcode: unknown error",
    };
}

// ---------------- little-endian helpers ----------------

fn putU16(out: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, out[off..][0..2], v, .little);
}
fn putU32(out: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, out[off..][0..4], v, .little);
}
fn getU16(in: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, in[off..][0..2], .little);
}
fn getU32(in: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, in[off..][0..4], .little);
}

pub fn hashBytes(bytes: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (bytes) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    return h;
}

pub fn hash32Bytes(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return h;
}

// ---------------- input command stream ----------------

/// One deterministic input command. `seq` is a per-client sequence number that
/// travels with the command; the authority dedupes by (player, tick), not seq.
pub const InputCmd = struct {
    tick: u32 = 0,
    player: u8 = 0,
    buttons: u8 = 0,
    seq: u16 = 0,
};

pub fn encodeCmd(cmd: InputCmd, out: *[MAX_CMD_BYTES]u8) usize {
    putU32(out, 0, cmd.tick);
    out[4] = cmd.player;
    out[5] = cmd.buttons;
    putU16(out, 6, cmd.seq);
    return MAX_CMD_BYTES;
}

pub fn decodeCmd(bytes: []const u8) ?InputCmd {
    if (bytes.len != MAX_CMD_BYTES) return null;
    return .{
        .tick = getU32(bytes, 0),
        .player = bytes[4],
        .buttons = bytes[5],
        .seq = getU16(bytes, 6),
    };
}

// ---------------- snapshot format (LC8S) ----------------

//  0 magic u32 "LC8S"   4 version u16 (1)   6 reserved u16
//  8 tick u32          12 state_len u32    16 state bytes
pub fn encodeSnapshot(tick: u32, state: []const u8, out: []u8) i32 {
    if (state.len > MAX_STATE_BYTES) return ERR_STATE_CAP;
    const need = SNAPSHOT_HEADER + state.len;
    if (need > MAX_SNAPSHOT_BYTES or out.len < need) return ERR_SNAPSHOT_CAP;
    putU32(out, 0, SNAPSHOT_MAGIC);
    putU16(out, 4, FORMAT_VERSION);
    putU16(out, 6, 0);
    putU32(out, 8, tick);
    putU32(out, 12, @intCast(state.len));
    @memcpy(out[SNAPSHOT_HEADER..need], state);
    return @intCast(need);
}

pub const SnapshotView = struct {
    tick: u32,
    state: []const u8,
};

pub fn parseSnapshot(bytes: []const u8, out: *SnapshotView) i32 {
    if (bytes.len < SNAPSHOT_HEADER) return ERR_SNAPSHOT_SIZE;
    if (getU32(bytes, 0) != SNAPSHOT_MAGIC) return ERR_SNAPSHOT_MAGIC;
    if (getU16(bytes, 4) != FORMAT_VERSION) return ERR_SNAPSHOT_VERSION;
    const state_len: usize = @intCast(getU32(bytes, 12));
    if (state_len > MAX_STATE_BYTES or SNAPSHOT_HEADER + state_len > MAX_SNAPSHOT_BYTES) return ERR_SNAPSHOT_SIZE;
    if (bytes.len != SNAPSHOT_HEADER + state_len) return ERR_SNAPSHOT_SIZE;
    out.* = .{ .tick = getU32(bytes, 8), .state = bytes[SNAPSHOT_HEADER .. SNAPSHOT_HEADER + state_len] };
    return ERR_OK;
}

// ---------------- delta format (LC8D) ----------------

//  0 magic u32 "LC8D"   4 version u16 (1)   6 reserved u16
//  8 base_tick u32     12 tick u32
// 16 base_hash u32      20 state_len u32
// 24 entry_count u16    26 reserved u16
// 28 entries: { offset u16, len u16, new bytes[len] } (sorted, non-overlapping)
pub fn makeDelta(base_tick: u32, base_state: []const u8, new_tick: u32, new_state: []const u8, out: []u8) i32 {
    if (base_state.len > MAX_STATE_BYTES) return ERR_STATE_CAP;
    if (base_state.len != new_state.len) return ERR_BAD_ARG;
    if (new_tick < base_tick) return ERR_BAD_ARG;
    if (out.len < DELTA_HEADER) return ERR_DELTA_CAP;
    var pos: usize = DELTA_HEADER;
    var entries: usize = 0;
    var i: usize = 0;
    while (i < new_state.len) {
        if (new_state[i] == base_state[i]) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < new_state.len and new_state[i] != base_state[i]) : (i += 1) {}
        const run = i - start;
        if (entries >= MAX_DELTA_ENTRIES) return ERR_DELTA_CAP;
        if (pos + 4 + run > MAX_DELTA_BYTES or pos + 4 + run > out.len) return ERR_DELTA_CAP;
        putU16(out, pos, @intCast(start));
        putU16(out, pos + 2, @intCast(run));
        @memcpy(out[pos + 4 .. pos + 4 + run], new_state[start..i]);
        pos += 4 + run;
        entries += 1;
    }
    putU32(out, 0, DELTA_MAGIC);
    putU16(out, 4, FORMAT_VERSION);
    putU16(out, 6, 0);
    putU32(out, 8, base_tick);
    putU32(out, 12, new_tick);
    putU32(out, 16, hash32Bytes(base_state));
    putU32(out, 20, @intCast(base_state.len));
    putU16(out, 24, @intCast(entries));
    putU16(out, 26, 0);
    return @intCast(pos);
}

pub const DeltaTicks = struct {
    base_tick: u32,
    tick: u32,
};

/// Validate a delta header and return its base/new ticks without applying it.
pub fn deltaTicks(delta: []const u8, out: *DeltaTicks) i32 {
    if (delta.len < DELTA_HEADER) return ERR_DELTA_SIZE;
    if (getU32(delta, 0) != DELTA_MAGIC) return ERR_DELTA_MAGIC;
    if (getU16(delta, 4) != FORMAT_VERSION) return ERR_DELTA_VERSION;
    if (@as(usize, getU16(delta, 24)) > MAX_DELTA_ENTRIES) return ERR_DELTA_CAP;
    out.* = .{ .base_tick = getU32(delta, 8), .tick = getU32(delta, 12) };
    return ERR_OK;
}

/// Apply a delta to `base_state`, writing the reconstructed state into
/// `out_state`. `out_state.len` must be >= the delta's state_len. Base hash and
/// length are checked; entry ranges must be sorted, non-empty and in bounds.
pub fn applyDelta(
    base_state: []const u8,
    delta: []const u8,
    out_state: []u8,
    out_base_tick: *u32,
    out_tick: *u32,
) i32 {
    if (delta.len < DELTA_HEADER) return ERR_DELTA_SIZE;
    if (getU32(delta, 0) != DELTA_MAGIC) return ERR_DELTA_MAGIC;
    if (getU16(delta, 4) != FORMAT_VERSION) return ERR_DELTA_VERSION;
    const base_tick = getU32(delta, 8);
    const tick = getU32(delta, 12);
    if (tick < base_tick) return ERR_DELTA_RANGE;
    const state_len: usize = @intCast(getU32(delta, 20));
    if (state_len > MAX_STATE_BYTES) return ERR_DELTA_SIZE;
    if (state_len != base_state.len) return ERR_DELTA_BASE;
    if (getU32(delta, 16) != hash32Bytes(base_state)) return ERR_DELTA_BASE;
    if (out_state.len < state_len) return ERR_DELTA_CAP;
    const entry_count: usize = getU16(delta, 24);
    if (entry_count > MAX_DELTA_ENTRIES) return ERR_DELTA_CAP;
    @memcpy(out_state[0..state_len], base_state);
    var pos: usize = DELTA_HEADER;
    var last_end: usize = 0;
    var ei: usize = 0;
    while (ei < entry_count) : (ei += 1) {
        if (pos + 4 > delta.len or pos + 4 > MAX_DELTA_BYTES) return ERR_DELTA_SIZE;
        const off: usize = getU16(delta, pos);
        const len: usize = getU16(delta, pos + 2);
        if (len == 0 or off < last_end or off + len > state_len) return ERR_DELTA_RANGE;
        if (pos + 4 + len > delta.len or pos + 4 + len > MAX_DELTA_BYTES) return ERR_DELTA_SIZE;
        @memcpy(out_state[off .. off + len], delta[pos + 4 .. pos + 4 + len]);
        last_end = off + len;
        pos += 4 + len;
    }
    if (pos != delta.len) return ERR_DELTA_SIZE;
    out_base_tick.* = base_tick;
    out_tick.* = tick;
    return ERR_OK;
}

// ---------------- net packet format (LC8N) ----------------

//  0 magic u32 "LC8N"   4 version u16 (1)   6 type u8
//  7 sender u8          8 recipient u8       9 reserved u8
// 10 payload_len u16   12 tick u32         16 payload bytes
pub const PKT_JOIN: u8 = 1;
pub const PKT_INPUT: u8 = 2;
pub const PKT_ACK: u8 = 3;
pub const PKT_SNAPSHOT: u8 = 4;
pub const PKT_DELTA: u8 = 5;

pub const AUTHORITY_ENDPOINT: u8 = 0;

pub fn playerEndpoint(player: u8) u8 {
    return player + 1;
}

fn playerFromEndpoint(endpoint: u8) ?u8 {
    if (endpoint >= 1 and endpoint <= MAX_PLAYERS) return endpoint - 1;
    return null;
}

pub fn encodePacket(kind: u8, sender: u8, recipient: u8, tick: u32, payload: []const u8, out: []u8) i32 {
    if (kind < PKT_JOIN or kind > PKT_DELTA) return ERR_PACKET_TYPE;
    const need = PKT_HEADER + payload.len;
    if (need > MAX_PACKET_BYTES or out.len < need) return ERR_PACKET_CAP;
    putU32(out, 0, PACKET_MAGIC);
    putU16(out, 4, FORMAT_VERSION);
    out[6] = kind;
    out[7] = sender;
    out[8] = recipient;
    out[9] = 0;
    putU16(out, 10, @intCast(payload.len));
    putU32(out, 12, tick);
    @memcpy(out[PKT_HEADER..need], payload);
    return @intCast(need);
}

pub const PacketView = struct {
    kind: u8,
    sender: u8,
    recipient: u8,
    tick: u32,
    payload: []const u8,
};

pub fn parsePacket(bytes: []const u8, out: *PacketView) i32 {
    if (bytes.len < PKT_HEADER) return ERR_PACKET_SIZE;
    if (getU32(bytes, 0) != PACKET_MAGIC) return ERR_PACKET_MAGIC;
    if (getU16(bytes, 4) != FORMAT_VERSION) return ERR_PACKET_VERSION;
    const kind = bytes[6];
    if (kind < PKT_JOIN or kind > PKT_DELTA) return ERR_PACKET_TYPE;
    const plen: usize = getU16(bytes, 10);
    if (PKT_HEADER + plen != bytes.len or bytes.len > MAX_PACKET_BYTES) return ERR_PACKET_SIZE;
    out.* = .{
        .kind = kind,
        .sender = bytes[7],
        .recipient = bytes[8],
        .tick = getU32(bytes, 12),
        .payload = bytes[PKT_HEADER .. PKT_HEADER + plen],
    };
    return ERR_OK;
}

fn sendPacket(
    transport: Transport,
    kind: u8,
    sender: u8,
    recipient: u8,
    tick: u32,
    payload: []const u8,
) i32 {
    var buf: [MAX_PACKET_BYTES]u8 = undefined;
    const n = encodePacket(kind, sender, recipient, tick, payload, &buf);
    if (n < 0) return n;
    const len: usize = @intCast(n);
    const rc = transport.send(sender, recipient, buf[0..len]);
    if (rc < 0) return rc;
    if (rc != n) return ERR_TRANSPORT;
    return ERR_OK;
}

// ---------------- simulation and transport interfaces ----------------

/// A game plugs into the core with these callbacks. `hashFn` must equal
/// `hashBytes(capture bytes)` so the core can compare predicted hashes with
/// hashes of authoritative state bytes without changing the sim.
pub const Sim = struct {
    ctx: *anyopaque,
    beginFn: *const fn (*anyopaque, u32) void,
    inputFn: *const fn (*anyopaque, InputCmd) void,
    endFn: *const fn (*anyopaque) void,
    hashFn: *const fn (*anyopaque) u64,
    captureFn: *const fn (*anyopaque, []u8) usize,
    restoreFn: *const fn (*anyopaque, []const u8) bool,
};

/// The deterministic tick path. Forward prediction, authority stepping and
/// rollback replay all call this one function.
pub fn stepTick(sim: Sim, tick: u32, cmds: []const InputCmd) void {
    sim.beginFn(sim.ctx, tick);
    for (cmds) |cmd| sim.inputFn(sim.ctx, cmd);
    sim.endFn(sim.ctx);
}

/// Socket-free transport callback. `sender` / `recipient` are endpoints:
/// 0 = authority, 1..=MAX_PLAYERS = client for player endpoint-1.
pub const Transport = struct {
    ctx: ?*anyopaque = null,
    sendFn: ?*const fn (?*anyopaque, u8, u8, []const u8) i32 = null,

    pub fn send(self: Transport, sender: u8, recipient: u8, bytes: []const u8) i32 {
        const f = self.sendFn orelse return ERR_TRANSPORT;
        return f(self.ctx, sender, recipient, bytes);
    }
};

// ---------------- authority ----------------

const SnapSlot = struct {
    tick: u32 = 0,
    len: u16 = 0,
    valid: bool = false,
    bytes: [MAX_SNAPSHOT_BYTES]u8 = undefined,
};

const InputSlot = struct {
    tick: u32 = 0,
    have: bool = false,
    cmd: InputCmd = .{},
};

const EMPTY_INPUT_ROW = [_]InputSlot{.{}} ** MAX_PLAYERS;

pub const Authority = struct {
    sim: Sim,
    transport: Transport = .{},
    tick: u32 = 0,
    initialized: bool = false,
    joined: [MAX_PLAYERS]bool = [_]bool{false} ** MAX_PLAYERS,
    ack_tick: [MAX_PLAYERS]u32 = [_]u32{0} ** MAX_PLAYERS,
    ack_valid: [MAX_PLAYERS]bool = [_]bool{false} ** MAX_PLAYERS,
    history: [HISTORY_TICKS]SnapSlot = [_]SnapSlot{.{}} ** HISTORY_TICKS,
    input_log: [HISTORY_TICKS][MAX_PLAYERS]InputSlot = [_][MAX_PLAYERS]InputSlot{EMPTY_INPUT_ROW} ** HISTORY_TICKS,

    // stats (not hashed state)
    inputs_recorded: u64 = 0,
    duplicates_ignored: u64 = 0,
    conflicts_rejected: u64 = 0,
    late_ignored: u64 = 0,
    joins: u32 = 0,
    snapshots_sent: u32 = 0,
    deltas_sent: u32 = 0,
};

pub fn initAuthority(self: *Authority, sim: Sim, transport: Transport) i32 {
    self.* = .{ .sim = sim, .transport = transport };
    var tmp: [MAX_STATE_BYTES]u8 = undefined;
    const len = sim.captureFn(sim.ctx, &tmp);
    if (len == 0 or len > MAX_STATE_BYTES) return ERR_STATE_CAP;
    const n = encodeSnapshot(0, tmp[0..len], &self.history[0].bytes);
    if (n < 0) return n;
    self.history[0].tick = 0;
    self.history[0].len = @intCast(n);
    self.history[0].valid = true;
    self.initialized = true;
    return ERR_OK;
}

pub fn authorityFindSnapshot(self: *const Authority, tick: u32) ?usize {
    var i: usize = 0;
    while (i < HISTORY_TICKS) : (i += 1) {
        if (self.history[i].valid and self.history[i].tick == tick) return i;
    }
    return null;
}

pub fn authorityHashAt(self: *const Authority, tick: u32) ?u64 {
    const si = authorityFindSnapshot(self, tick) orelse return null;
    var view: SnapshotView = undefined;
    if (parseSnapshot(self.history[si].bytes[0..self.history[si].len], &view) != ERR_OK) return null;
    return hashBytes(view.state);
}

fn recordInput(self: *Authority, cmd: InputCmd) i32 {
    if (cmd.player >= MAX_PLAYERS) return ERR_BAD_PLAYER;
    if (cmd.tick < self.tick) {
        self.late_ignored += 1;
        return ERR_OK;
    }
    if (cmd.tick >= self.tick + @as(u32, @intCast(HISTORY_TICKS))) return ERR_BAD_ARG;
    const ti: usize = @intCast(cmd.tick % @as(u32, @intCast(HISTORY_TICKS)));
    const slot = &self.input_log[ti][cmd.player];
    if (slot.have and slot.tick == cmd.tick) {
        if (slot.cmd.buttons == cmd.buttons and slot.cmd.seq == cmd.seq) {
            self.duplicates_ignored += 1;
            return ERR_OK;
        }
        self.conflicts_rejected += 1;
        return ERR_INPUT_CONFLICT;
    }
    slot.tick = cmd.tick;
    slot.have = true;
    slot.cmd = cmd;
    self.inputs_recorded += 1;
    return ERR_OK;
}

fn sendSnapshotTo(self: *Authority, player: u8) i32 {
    const si = authorityFindSnapshot(self, self.tick) orelse return ERR_BAD_ARG;
    const slot = &self.history[si];
    var view: SnapshotView = undefined;
    const pr = parseSnapshot(slot.bytes[0..slot.len], &view);
    if (pr != ERR_OK) return pr;
    const rc = sendPacket(self.transport, PKT_SNAPSHOT, AUTHORITY_ENDPOINT, playerEndpoint(player), self.tick, slot.bytes[0..slot.len]);
    if (rc == ERR_OK) self.snapshots_sent += 1;
    return rc;
}

fn sendDeltaOrSnapshot(self: *Authority, player: u8) i32 {
    const cur_i = authorityFindSnapshot(self, self.tick) orelse return ERR_BAD_ARG;
    var cur_view: SnapshotView = undefined;
    const cpr = parseSnapshot(self.history[cur_i].bytes[0..self.history[cur_i].len], &cur_view);
    if (cpr != ERR_OK) return cpr;
    if (self.ack_valid[player] and self.ack_tick[player] <= self.tick) {
        if (authorityFindSnapshot(self, self.ack_tick[player])) |base_i| {
            var base_view: SnapshotView = undefined;
            const bpr = parseSnapshot(self.history[base_i].bytes[0..self.history[base_i].len], &base_view);
            if (bpr != ERR_OK) return bpr;
            var dbuf: [MAX_SNAPSHOT_BYTES]u8 = undefined;
            const d = makeDelta(base_view.tick, base_view.state, self.tick, cur_view.state, &dbuf);
            if (d >= 0) {
                const dlen: usize = @intCast(d);
                const rc = sendPacket(self.transport, PKT_DELTA, AUTHORITY_ENDPOINT, playerEndpoint(player), self.tick, dbuf[0..dlen]);
                if (rc == ERR_OK) {
                    self.deltas_sent += 1;
                    return ERR_OK;
                }
                return rc;
            }
        }
    }
    return sendSnapshotTo(self, player);
}

/// Handle a packet addressed to the authority. `from` is the sender endpoint.
pub fn authorityOnPacket(self: *Authority, from: u8, data: []const u8) i32 {
    if (!self.initialized) return ERR_BAD_ARG;
    var pv: PacketView = undefined;
    const pr = parsePacket(data, &pv);
    if (pr != ERR_OK) return pr;
    if (pv.sender != from) return ERR_BAD_PLAYER;
    if (pv.recipient != AUTHORITY_ENDPOINT) return ERR_BAD_PLAYER;
    const player = playerFromEndpoint(from) orelse return ERR_BAD_PLAYER;
    switch (pv.kind) {
        PKT_JOIN => {
            const is_new = !self.joined[player];
            self.joined[player] = true;
            if (is_new) self.joins += 1;
            self.ack_valid[player] = false;
            return sendSnapshotTo(self, player);
        },
        PKT_INPUT => {
            if (!self.joined[player]) return ERR_NOT_JOINED;
            const cmd = decodeCmd(pv.payload) orelse return ERR_PACKET_SIZE;
            if (cmd.player != player) return ERR_BAD_PLAYER;
            if (cmd.tick != pv.tick) return ERR_BAD_ARG;
            return recordInput(self, cmd);
        },
        PKT_ACK => {
            if (!self.joined[player]) return ERR_NOT_JOINED;
            var t = pv.tick;
            if (t > self.tick) t = self.tick;
            if (!self.ack_valid[player] or t > self.ack_tick[player]) {
                self.ack_tick[player] = t;
                self.ack_valid[player] = true;
            }
            return ERR_OK;
        },
        else => return ERR_PACKET_TYPE,
    }
}

/// Authoritative step: apply the recorded commands for tick `self.tick`,
/// advance the sim, snapshot the new state, then send each joined client a
/// delta from its acknowledged base (or a full snapshot when no base exists or
/// the delta would not fit).
pub fn authorityStep(self: *Authority) i32 {
    if (!self.initialized) return ERR_BAD_ARG;
    const t = self.tick;
    var cmds: [MAX_PLAYERS]InputCmd = undefined;
    var n: usize = 0;
    for (0..MAX_PLAYERS) |p| {
        const slot = &self.input_log[@intCast(t % @as(u32, @intCast(HISTORY_TICKS)))][p];
        if (slot.have and slot.tick == t) {
            cmds[n] = slot.cmd;
            n += 1;
        }
    }
    stepTick(self.sim, t, cmds[0..n]);
    self.tick = t + 1;
    var tmp: [MAX_STATE_BYTES]u8 = undefined;
    const slen = self.sim.captureFn(self.sim.ctx, &tmp);
    if (slen == 0 or slen > MAX_STATE_BYTES) return ERR_STATE_CAP;
    const hi: usize = @intCast(self.tick % @as(u32, @intCast(HISTORY_TICKS)));
    const enc = encodeSnapshot(self.tick, tmp[0..slen], &self.history[hi].bytes);
    if (enc < 0) return enc;
    self.history[hi].tick = self.tick;
    self.history[hi].len = @intCast(enc);
    self.history[hi].valid = true;
    for (0..MAX_PLAYERS) |p| {
        if (self.joined[p]) {
            const rc = sendDeltaOrSnapshot(self, @intCast(p));
            if (rc != ERR_OK) return rc;
        }
    }
    return ERR_OK;
}

/// Send current state again to every joined client that has not acked the
/// current tick. Used by the test barrier to drain lossy links deterministically.
pub fn authorityResendState(self: *Authority) u32 {
    if (!self.initialized) return 0;
    var n: u32 = 0;
    for (0..MAX_PLAYERS) |p| {
        if (!self.joined[p]) continue;
        if (self.ack_valid[p] and self.ack_tick[p] >= self.tick) continue;
        if (sendDeltaOrSnapshot(self, @intCast(p)) == ERR_OK) n += 1;
    }
    return n;
}

pub fn authorityCurrentHash(self: *const Authority) u64 {
    return self.sim.hashFn(self.sim.ctx);
}

// ---------------- client ----------------

const PendingSlot = struct {
    tick: u32 = 0,
    valid: bool = false,
    buttons: u8 = 0,
};

const PredSlot = struct {
    tick: u32 = 0,
    valid: bool = false,
    hash: u64 = 0,
};

const StateSlot = struct {
    tick: u32 = 0,
    len: u16 = 0,
    valid: bool = false,
    state: [MAX_STATE_BYTES]u8 = undefined,
};

const EMPTY_PENDING = [_]PendingSlot{.{}} ** HISTORY_TICKS;
const EMPTY_PRED = [_]PredSlot{.{}} ** HISTORY_TICKS;
const EMPTY_STATES = [_]StateSlot{.{}} ** HISTORY_TICKS;

pub const Client = struct {
    sim: Sim,
    transport: Transport = .{},
    player: u8 = 0,
    joining: bool = false,
    joined: bool = false,
    has_confirm: bool = false,
    confirmed_tick: u32 = 0,
    confirmed_hash: u64 = 0,
    frontier: u32 = 0,
    join_lead: u32 = 0,
    seq: u16 = 0,
    pending: [HISTORY_TICKS]PendingSlot = EMPTY_PENDING,
    pred: [HISTORY_TICKS]PredSlot = EMPTY_PRED,
    snaps: [HISTORY_TICKS]StateSlot = EMPTY_STATES,

    // stats (not hashed state)
    rollbacks: u32 = 0,
    rollback_frames: u32 = 0,
    max_depth: u32 = 0,
    prediction_paused: u32 = 0,
    snapshots_applied: u32 = 0,
    deltas_applied: u32 = 0,
    stale_ignored: u32 = 0,
    delta_errors: u32 = 0,
};

pub fn initClient(self: *Client, sim: Sim, transport: Transport, player: u8) i32 {
    if (player >= MAX_PLAYERS) return ERR_BAD_PLAYER;
    self.* = .{ .sim = sim, .transport = transport, .player = player };
    return ERR_OK;
}

/// Set how many ticks the client fast-forwards with zero inputs when its first
/// join snapshot arrives. Use `2 * transport latency` so the client's first
/// command tick lines up with the authority step that will receive it. Capped
/// at MAX_JOIN_LEAD (8).
pub fn clientSetJoinLead(self: *Client, lead: u32) i32 {
    if (lead > MAX_JOIN_LEAD) return ERR_BAD_ARG;
    self.join_lead = lead;
    return ERR_OK;
}

pub fn clientRequestJoin(self: *Client) i32 {
    if (self.joined) return ERR_OK;
    self.joining = true;
    return sendPacket(self.transport, PKT_JOIN, playerEndpoint(self.player), AUTHORITY_ENDPOINT, 0, &.{});
}

pub fn clientHashAt(self: *const Client, tick: u32) ?u64 {
    var i: usize = 0;
    while (i < HISTORY_TICKS) : (i += 1) {
        if (self.snaps[i].valid and self.snaps[i].tick == tick) {
            return hashBytes(self.snaps[i].state[0..self.snaps[i].len]);
        }
    }
    return null;
}

fn clientFindState(self: *const Client, tick: u32) ?usize {
    var i: usize = 0;
    while (i < HISTORY_TICKS) : (i += 1) {
        if (self.snaps[i].valid and self.snaps[i].tick == tick) return i;
    }
    return null;
}

fn clientTrimPending(self: *Client, tick: u32) void {
    var i: usize = 0;
    while (i < HISTORY_TICKS) : (i += 1) {
        if (self.pending[i].valid and self.pending[i].tick < tick) self.pending[i].valid = false;
    }
}

fn clientSendAck(self: *Client) i32 {
    return sendPacket(self.transport, PKT_ACK, playerEndpoint(self.player), AUTHORITY_ENDPOINT, self.confirmed_tick, &.{});
}

/// Replay pending local commands from the current (restored) frontier up to
/// `target` through `stepTick`, the same deterministic path as prediction.
fn clientReplayTo(self: *Client, target: u32) u32 {
    var t = self.frontier;
    while (t < target) : (t += 1) {
        const pi: usize = @intCast(t % @as(u32, @intCast(HISTORY_TICKS)));
        var buttons: u8 = 0;
        if (self.pending[pi].valid and self.pending[pi].tick == t) buttons = self.pending[pi].buttons;
        const cmd = InputCmd{ .tick = t, .player = self.player, .buttons = buttons, .seq = @truncate(t) };
        stepTick(self.sim, t, &[_]InputCmd{cmd});
        self.frontier = t + 1;
        const hi: usize = @intCast(self.frontier % @as(u32, @intCast(HISTORY_TICKS)));
        self.pred[hi] = .{ .tick = self.frontier, .valid = true, .hash = self.sim.hashFn(self.sim.ctx) };
    }
    return self.frontier;
}

fn clientApplyState(self: *Client, tick: u32, state: []const u8) i32 {
    if (state.len == 0 or state.len > MAX_STATE_BYTES) return ERR_STATE_CAP;
    if (self.has_confirm and tick <= self.confirmed_tick) {
        self.stale_ignored += 1;
        // Re-ack duplicate state so a lost ACK cannot stall the authority.
        return clientSendAck(self);
    }
    const si: usize = @intCast(tick % @as(u32, @intCast(HISTORY_TICKS)));
    @memcpy(self.snaps[si].state[0..state.len], state);
    self.snaps[si].tick = tick;
    self.snaps[si].len = @intCast(state.len);
    self.snaps[si].valid = true;
    const new_hash = hashBytes(state);
    const prev_front = self.frontier;
    if (!self.has_confirm) {
        if (!self.sim.restoreFn(self.sim.ctx, state)) return ERR_STATE_CAP;
        self.has_confirm = true;
        self.joined = true;
        self.confirmed_tick = tick;
        self.confirmed_hash = new_hash;
        self.frontier = tick;
        self.pred[si] = .{ .tick = tick, .valid = true, .hash = new_hash };
        clientTrimPending(self, tick);
        // Fast-forward through the join lead with zero inputs: the authority
        // has already stepped these ticks without this client's commands.
        const lead: u32 = @min(self.join_lead, MAX_JOIN_LEAD);
        var t: u32 = tick;
        while (t < tick + lead) : (t += 1) {
            stepTick(self.sim, t, &[_]InputCmd{});
            self.frontier = t + 1;
            const hi: usize = @intCast(self.frontier % @as(u32, @intCast(HISTORY_TICKS)));
            self.pred[hi] = .{ .tick = self.frontier, .valid = true, .hash = self.sim.hashFn(self.sim.ctx) };
        }
        return clientSendAck(self);
    }
    self.confirmed_tick = tick;
    self.confirmed_hash = new_hash;
    clientTrimPending(self, tick);
    if (prev_front > tick) {
        const pi: usize = @intCast(tick % @as(u32, @intCast(HISTORY_TICKS)));
        const predicted_ok = self.pred[pi].valid and self.pred[pi].tick == tick and self.pred[pi].hash == new_hash;
        if (!predicted_ok) {
            const depth = prev_front - tick;
            self.rollbacks += 1;
            self.rollback_frames += depth;
            if (depth > self.max_depth) self.max_depth = depth;
            if (!self.sim.restoreFn(self.sim.ctx, state)) return ERR_STATE_CAP;
            self.frontier = tick;
            _ = clientReplayTo(self, prev_front);
        }
    } else {
        // Client is at or behind the authority: adopt authoritative state.
        if (!self.sim.restoreFn(self.sim.ctx, state)) return ERR_STATE_CAP;
        self.frontier = tick;
    }
    self.pred[si] = .{ .tick = tick, .valid = true, .hash = new_hash };
    return clientSendAck(self);
}

/// Handle a packet addressed to this client (snapshot or delta).
pub fn clientOnPacket(self: *Client, data: []const u8) i32 {
    var pv: PacketView = undefined;
    const pr = parsePacket(data, &pv);
    if (pr != ERR_OK) return pr;
    if (pv.recipient != playerEndpoint(self.player) or pv.sender != AUTHORITY_ENDPOINT) return ERR_BAD_PLAYER;
    switch (pv.kind) {
        PKT_SNAPSHOT => {
            var view: SnapshotView = undefined;
            const sr = parseSnapshot(pv.payload, &view);
            if (sr != ERR_OK) return sr;
            if (view.tick != pv.tick) return ERR_SNAPSHOT_SIZE;
            const rc = clientApplyState(self, view.tick, view.state);
            if (rc == ERR_OK and self.snaps[@intCast(view.tick % @as(u32, @intCast(HISTORY_TICKS)))].valid) {
                self.snapshots_applied += 1;
            }
            return rc;
        },
        PKT_DELTA => {
            var dt: DeltaTicks = undefined;
            const dtr = deltaTicks(pv.payload, &dt);
            if (dtr != ERR_OK) return dtr;
            if (dt.tick != pv.tick) return ERR_DELTA_SIZE;
            const bi = clientFindState(self, dt.base_tick) orelse {
                self.delta_errors += 1;
                return ERR_DELTA_BASE;
            };
            var new_state: [MAX_STATE_BYTES]u8 = undefined;
            var base_out: u32 = 0;
            var tick_out: u32 = 0;
            const rc = applyDelta(self.snaps[bi].state[0..self.snaps[bi].len], pv.payload, &new_state, &base_out, &tick_out);
            if (rc != ERR_OK) {
                self.delta_errors += 1;
                return rc;
            }
            if (tick_out != dt.tick or base_out != dt.base_tick) return ERR_DELTA_SIZE;
            const ar = clientApplyState(self, tick_out, new_state[0..self.snaps[bi].len]);
            if (ar == ERR_OK) self.deltas_applied += 1;
            return ar;
        },
        else => return ERR_PACKET_TYPE,
    }
}

/// Advance the client's prediction by one tick: store the local command,
/// step the local sim through `stepTick`, and send the command to the
/// authority. Refuses to advance once the unconfirmed window reaches
/// MAX_ROLLBACK_DEPTH (the rollback-depth bound).
pub fn clientPredict(self: *Client, buttons: u8) i32 {
    if (!self.has_confirm) return ERR_NOT_JOINED;
    if (self.frontier - self.confirmed_tick >= MAX_ROLLBACK_DEPTH) {
        self.prediction_paused += 1;
        return ERR_OK;
    }
    const t = self.frontier;
    const pi: usize = @intCast(t % @as(u32, @intCast(HISTORY_TICKS)));
    self.pending[pi] = .{ .tick = t, .valid = true, .buttons = buttons };
    const cmd = InputCmd{ .tick = t, .player = self.player, .buttons = buttons, .seq = self.seq };
    self.seq +%= 1;
    stepTick(self.sim, t, &[_]InputCmd{cmd});
    self.frontier = t + 1;
    const hi: usize = @intCast(self.frontier % @as(u32, @intCast(HISTORY_TICKS)));
    self.pred[hi] = .{ .tick = self.frontier, .valid = true, .hash = self.sim.hashFn(self.sim.ctx) };
    var cbuf: [MAX_CMD_BYTES]u8 = undefined;
    _ = encodeCmd(cmd, &cbuf);
    return sendPacket(self.transport, PKT_INPUT, playerEndpoint(self.player), AUTHORITY_ENDPOINT, t, cbuf[0..MAX_CMD_BYTES]);
}

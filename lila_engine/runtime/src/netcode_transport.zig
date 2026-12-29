//! C8 in-process reference transport.
//!
//! Simulates latency (in ticks), deterministic packet loss (hash of seed,
//! packet sequence, endpoints) and optional duplication of INPUT packets. This
//! file is used by the probe/gate only; the core (`netcode.zig`) knows nothing
//! about queues, sockets or this transport.

const nc = @import("netcode.zig");

pub const MAX_INFLIGHT: usize = 512;

const Queued = struct {
    deliver_at: u32 = 0,
    from: u8 = 0,
    to: u8 = 0,
    len: u16 = 0,
    bytes: [nc.MAX_PACKET_BYTES]u8 = undefined,
};

fn mix64(x: u64) u64 {
    var z = x;
    z ^= z >> 30;
    z *%= 0xBF58_476D_1CE4_E5B9;
    z ^= z >> 27;
    z *%= 0x94D0_49BB_1331_11EB;
    z ^= z >> 31;
    return z;
}

pub const SimNet = struct {
    now: u32 = 0,
    latency: u32 = 2,
    loss_percent: u8 = 0,
    duplicate_inputs: bool = true,
    seed: u64 = 0xC8C8_5EED_1234_5678,

    queue: [MAX_INFLIGHT]Queued = undefined,
    q_head: usize = 0,
    q_len: usize = 0,
    next_seq: u32 = 0,

    sent_packets: u64 = 0,
    sent_bytes: u64 = 0,
    input_packets: u64 = 0,
    state_packets: u64 = 0,
    ack_packets: u64 = 0,
    duplicated_packets: u64 = 0,
    dropped_packets: u64 = 0,
    delivered_packets: u64 = 0,
    delivered_bytes: u64 = 0,
    overflow_packets: u64 = 0,

    pub fn transport(self: *SimNet) nc.Transport {
        return .{ .ctx = @ptrCast(self), .sendFn = sendCb };
    }

    pub fn advance(self: *SimNet) void {
        self.now +%= 1;
    }

    fn enqueue(self: *SimNet, from: u8, to: u8, bytes: []const u8, deliver_at: u32) void {
        if (self.q_len >= MAX_INFLIGHT) {
            self.overflow_packets += 1;
            return;
        }
        const idx = (self.q_head + self.q_len) % MAX_INFLIGHT;
        const q = &self.queue[idx];
        q.deliver_at = deliver_at;
        q.from = from;
        q.to = to;
        q.len = @intCast(bytes.len);
        @memcpy(q.bytes[0..bytes.len], bytes);
        self.q_len += 1;
    }

    fn shouldDrop(self: *SimNet, seq: u32, from: u8, to: u8) bool {
        if (self.loss_percent == 0) return false;
        var h = self.seed;
        h ^= @as(u64, seq) *% 0x9E37_79B9_7F4A_7C15;
        h ^= @as(u64, from) << 40;
        h ^= @as(u64, to) << 48;
        const r = mix64(h) % 100;
        return r < self.loss_percent;
    }

    fn sendImpl(self: *SimNet, from: u8, to: u8, bytes: []const u8) i32 {
        if (from > nc.MAX_PLAYERS or to > nc.MAX_PLAYERS) return nc.ERR_BAD_PLAYER;
        if (bytes.len > nc.MAX_PACKET_BYTES) return nc.ERR_PACKET_CAP;
        if (bytes.len >= nc.PKT_HEADER) {
            if (bytes[6] == nc.PKT_INPUT) self.input_packets += 1;
            if (bytes[6] == nc.PKT_SNAPSHOT or bytes[6] == nc.PKT_DELTA) self.state_packets += 1;
            if (bytes[6] == nc.PKT_ACK) self.ack_packets += 1;
        }
        const copies: u32 = if (self.duplicate_inputs and bytes.len >= nc.PKT_HEADER and bytes[6] == nc.PKT_INPUT) 2 else 1;
        var c: u32 = 0;
        while (c < copies) : (c += 1) {
            const seq = self.next_seq;
            self.next_seq +%= 1;
            self.sent_packets += 1;
            self.sent_bytes += bytes.len;
            if (c > 0) self.duplicated_packets += 1;
            if (self.shouldDrop(seq, from, to)) {
                self.dropped_packets += 1;
                continue;
            }
            self.enqueue(from, to, bytes, self.now +% self.latency);
        }
        return @intCast(bytes.len);
    }

    /// Pop the next packet whose delivery time is at or before `now`.
    /// Caller owns the returned copy. FIFO ordering is deterministic.
    pub fn popDue(self: *SimNet) ?Queued {
        if (self.q_len == 0) return null;
        const q = self.queue[self.q_head];
        if (q.deliver_at > self.now) return null;
        self.q_head = (self.q_head + 1) % MAX_INFLIGHT;
        self.q_len -= 1;
        self.delivered_packets += 1;
        self.delivered_bytes += q.len;
        return q;
    }
};

fn sendCb(ctx: ?*anyopaque, from: u8, to: u8, bytes: []const u8) i32 {
    const p = ctx orelse return nc.ERR_TRANSPORT;
    if (@intFromPtr(p) == 0) return nc.ERR_TRANSPORT;
    const self: *SimNet = @ptrCast(@alignCast(p));
    return self.sendImpl(from, to, bytes);
}

/// Expose the queued packet type so the probe can name it.
pub const Packet = Queued;

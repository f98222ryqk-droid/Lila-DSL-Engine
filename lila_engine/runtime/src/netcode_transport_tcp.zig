//! C8b native TCP transport on localhost plus loopback UDP discovery.
//!
//! This file is native-only (it uses libc sockets through `@cImport`) and is
//! not imported by the engine runtime or the shipped Wasm module. The netcode
//! core stays socket-free; this module only moves framed `LC8N` packets
//! (`netcode_frame.zig`) between two OS processes over TCP.
//!
//! Discovery: a UDP responder on 127.0.0.1:<discovery port> answers a
//! 4-byte `LC8Q` probe with `LC8B` + the TCP port (u16 LE). This is loopback
//! discovery only; it is not LAN broadcast, multicast or NAT traversal.

const std = @import("std");
const nc = @import("netcode.zig");
const fr = @import("netcode_frame.zig");

const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
    @cInclude("unistd.h");
    @cInclude("poll.h");
    @cInclude("errno.h");
    @cInclude("fcntl.h");
});

pub const ERR_TCP_SOCKET: i32 = -40;
pub const ERR_TCP_BIND: i32 = -41;
pub const ERR_TCP_LISTEN: i32 = -42;
pub const ERR_TCP_ACCEPT: i32 = -43;
pub const ERR_TCP_CONNECT: i32 = -44;
pub const ERR_TCP_SEND: i32 = -45;
pub const ERR_TCP_CLOSED: i32 = -46;
pub const ERR_TCP_DISCOVERY: i32 = -47;

pub fn errorName(code: i32) []const u8 {
    return switch (code) {
        ERR_TCP_SOCKET => "tcp: socket failed",
        ERR_TCP_BIND => "tcp: bind failed",
        ERR_TCP_LISTEN => "tcp: listen failed",
        ERR_TCP_ACCEPT => "tcp: accept failed",
        ERR_TCP_CONNECT => "tcp: connect failed",
        ERR_TCP_SEND => "tcp: send failed",
        ERR_TCP_CLOSED => "tcp: peer closed the connection",
        ERR_TCP_DISCOVERY => "tcp: discovery failed",
        else => fr.nameFor(code),
    };
}

pub fn sleepMs(ms: u32) void {
    _ = c.usleep(ms * 1000);
}

fn closeFd(fd: c_int) void {
    if (fd >= 0) _ = c.close(fd);
}

fn makeAddr(port: u16) c.struct_sockaddr_in {
    var a: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
    a.sin_family = c.AF_INET;
    a.sin_port = c.htons(port);
    a.sin_addr.s_addr = c.inet_addr("127.0.0.1");
    return a;
}

fn bindInet(sock_type: c_int, port: u16) ?struct { fd: c_int, port: u16 } {
    const fd = c.socket(c.AF_INET, sock_type, 0);
    if (fd < 0) return null;
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
    const a = makeAddr(port);
    if (c.bind(fd, @ptrCast(&a), @sizeOf(c.struct_sockaddr_in)) != 0) {
        closeFd(fd);
        return null;
    }
    var got: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
    var sl: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
    if (c.getsockname(fd, @ptrCast(&got), &sl) != 0) {
        closeFd(fd);
        return null;
    }
    return .{ .fd = fd, .port = c.ntohs(got.sin_port) };
}

fn pollFd(fd: c_int, events: c_short, timeout_ms: i32) bool {
    var p: [1]c.struct_pollfd = .{.{
        .fd = fd,
        .events = events,
        .revents = 0,
    }};
    const r = c.poll(&p, 1, timeout_ms);
    if (r <= 0) return false;
    return (p[0].revents & (events | c.POLLHUP | c.POLLERR)) != 0;
}

fn writeAll(fd: c_int, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.send(fd, bytes.ptr + off, bytes.len - off, 0);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

// ---------------- framed connection ----------------

pub const Conn = struct {
    fd: c_int = -1,
    dec: fr.Decoder = .{},
    bytes_in: u64 = 0,
    bytes_out: u64 = 0,
    frames_in: u64 = 0,
    frames_out: u64 = 0,

    pub fn close(self: *Conn) void {
        closeFd(self.fd);
        self.fd = -1;
    }

    /// Frame and send one payload. Returns the payload length or a negative error.
    pub fn send(self: *Conn, payload: []const u8) i32 {
        var buf: [fr.MAX_FRAME_BYTES]u8 = undefined;
        const n = fr.encodeFrame(payload, &buf);
        if (n < 0) return n;
        const flen: usize = @intCast(n);
        if (!writeAll(self.fd, buf[0..flen])) return ERR_TCP_SEND;
        self.bytes_out += flen;
        self.frames_out += 1;
        return @intCast(payload.len);
    }

    /// Wait up to `timeout_ms` for the socket to be readable.
    pub fn waitReadable(self: *const Conn, timeout_ms: i32) bool {
        return pollFd(self.fd, c.POLLIN, timeout_ms);
    }

    /// Return the next complete frame payload:
    ///   > 0  payload length
    ///     0  nothing ready yet
    ///   < 0  frame error, EOF (ERR_TCP_CLOSED) or transport error
    pub fn recv(self: *Conn, out: *[fr.MAX_FRAME_PAYLOAD]u8) i32 {
        // serve buffered frames first
        const first = self.dec.next(out);
        if (first > 0) {
            self.frames_in += 1;
            return first;
        }
        if (first < 0) return first;
        if (!self.waitReadable(0)) return 0;
        const room = fr.DECODER_BUFFER - self.dec.pending();
        if (room == 0) return fr.ERR_FRAME_OVERFLOW;
        var tmp: [512]u8 = undefined;
        const want = @min(tmp.len, room);
        const n = c.recv(self.fd, &tmp, want, 0);
        if (n == 0) return ERR_TCP_CLOSED;
        if (n < 0) return ERR_TCP_CLOSED;
        const got: usize = @intCast(n);
        self.bytes_in += got;
        const fed = self.dec.feed(tmp[0..got]);
        if (fed < 0) return fed;
        const r = self.dec.next(out);
        if (r > 0) self.frames_in += 1;
        return r;
    }
};

// ---------------- TCP listener ----------------

pub const Listener = struct {
    fd: c_int = -1,
    port: u16 = 0,

    pub fn listen(port: u16) ?Listener {
        if (port == 0) {
            const b = bindInet(c.SOCK_STREAM, 0) orelse return null;
            if (c.listen(b.fd, 8) != 0) {
                closeFd(b.fd);
                return null;
            }
            return .{ .fd = b.fd, .port = b.port };
        }
        const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
        if (fd < 0) return null;
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
        const a = makeAddr(port);
        if (c.bind(fd, @ptrCast(&a), @sizeOf(c.struct_sockaddr_in)) != 0) {
            closeFd(fd);
            return null;
        }
        if (c.listen(fd, 8) != 0) {
            closeFd(fd);
            return null;
        }
        return .{ .fd = fd, .port = port };
    }

    pub fn accept(self: *Listener, timeout_ms: i32) ?Conn {
        if (!pollFd(self.fd, c.POLLIN, timeout_ms)) return null;
        const fd = c.accept(self.fd, null, null);
        if (fd < 0) return null;
        return .{ .fd = fd };
    }

    pub fn close(self: *Listener) void {
        closeFd(self.fd);
        self.fd = -1;
    }
};

/// Connect to 127.0.0.1:port, retrying until timeout_ms. Returns null on failure.
pub fn connect(port: u16, timeout_ms: i32) ?Conn {
    var waited: i32 = 0;
    while (waited <= timeout_ms) : (waited += 5) {
        const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
        if (fd < 0) return null;
        const a = makeAddr(port);
        if (c.connect(fd, @ptrCast(&a), @sizeOf(c.struct_sockaddr_in)) == 0) {
            return .{ .fd = fd };
        }
        closeFd(fd);
        _ = c.usleep(5_000);
    }
    return null;
}

// ---------------- loopback UDP discovery ----------------

pub const DISCOVERY_MAGIC: u32 = 0x4238_434C; // "LC8B"
pub const DISCOVERY_PROBE: u32 = 0x5138_434C; // "LC8Q"

fn encodeLe32(out: []u8, v: u32) void {
    std.mem.writeInt(u32, out[0..4], v, .little);
}
fn decodeLe32(in: []const u8) u32 {
    return std.mem.readInt(u32, in[0..4], .little);
}

pub const DiscoveryResponder = struct {
    fd: c_int = -1,
    port: u16 = 0,
    replies: u32 = 0,

    pub fn open(port: u16) ?DiscoveryResponder {
        const b = bindInet(c.SOCK_DGRAM, port) orelse return null;
        return .{ .fd = b.fd, .port = b.port };
    }

    /// Answer one probe if one is waiting within `timeout_ms`.
    /// Returns 1 if a reply was sent, 0 on timeout, < 0 on error.
    pub fn serveOne(self: *DiscoveryResponder, tcp_port: u16, timeout_ms: i32) i32 {
        if (!pollFd(self.fd, c.POLLIN, timeout_ms)) return 0;
        var buf: [16]u8 = undefined;
        var from: c.struct_sockaddr_in = undefined;
        var fl: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
        const n = c.recvfrom(self.fd, &buf, buf.len, 0, @ptrCast(&from), &fl);
        if (n < 4) return -1;
        if (decodeLe32(buf[0..4]) != DISCOVERY_PROBE) return -1;
        var reply: [8]u8 = undefined;
        encodeLe32(reply[0..4], DISCOVERY_MAGIC);
        std.mem.writeInt(u16, reply[4..6], tcp_port, .little);
        reply[6] = 0;
        reply[7] = 0;
        const s = c.sendto(self.fd, &reply, reply.len, 0, @ptrCast(&from), fl);
        if (s != reply.len) return -1;
        self.replies += 1;
        return 1;
    }

    pub fn close(self: *DiscoveryResponder) void {
        closeFd(self.fd);
        self.fd = -1;
    }
};

/// Send a probe to 127.0.0.1:discovery_port and wait for the TCP port reply.
/// Returns the discovered TCP port, or 0 on timeout or bad reply.
pub fn discover(discovery_port: u16, timeout_ms: i32) u16 {
    const fd = c.socket(c.AF_INET, c.SOCK_DGRAM, 0);
    if (fd < 0) return 0;
    defer closeFd(fd);
    const to = makeAddr(discovery_port);
    var probe: [4]u8 = undefined;
    encodeLe32(&probe, DISCOVERY_PROBE);
    if (c.sendto(fd, &probe, probe.len, 0, @ptrCast(&to), @sizeOf(c.struct_sockaddr_in)) != probe.len) return 0;
    var waited: i32 = 0;
    var resend: i32 = 0;
    while (waited < timeout_ms) : (waited += 5) {
        if (pollFd(fd, c.POLLIN, 5)) {
            var buf: [16]u8 = undefined;
            var from: c.struct_sockaddr_in = undefined;
            var fl: c.socklen_t = @sizeOf(c.struct_sockaddr_in);
            const n = c.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &fl);
            if (n >= 8 and decodeLe32(buf[0..4]) == DISCOVERY_MAGIC) {
                const p = std.mem.readInt(u16, buf[4..6], .little);
                if (p != 0) return p;
            }
        }
        if (resend >= 40) {
            resend = 0;
            _ = c.sendto(fd, &probe, probe.len, 0, @ptrCast(&to), @sizeOf(c.struct_sockaddr_in));
        }
        resend += 5;
    }
    return 0;
}

/// Name for every TCP/frame/core error code used by the C8b probes.
pub fn name(code: i32) []const u8 {
    if (code >= ERR_TCP_DISCOVERY and code <= ERR_TCP_SOCKET) return errorName(code);
    return fr.nameFor(code);
}

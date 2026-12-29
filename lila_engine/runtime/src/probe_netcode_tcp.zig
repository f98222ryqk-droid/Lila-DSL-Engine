//! C8b two-process probe: authority and clients talk over real TCP sockets on
//! 127.0.0.1 with `netcode_frame` framing and UDP loopback discovery.
//!
//! Usage:
//!   probe_netcode_tcp selftest
//!   probe_netcode_tcp server <discovery_port>
//!   probe_netcode_tcp client <discovery_port> <player 0|1>
//!
//! The scenario matches C8 (2 clients, client B joins mid-match at tick 24,
//! checkpoints at ticks 60 and 120, scripted inputs from the fixture) but the
//! packets cross two real OS processes. The authority ticks in lockstep: it
//! steps tick T once every joined player's input for T has arrived, so the
//! converged hashes are deterministic.

const std = @import("std");
const nc = @import("netcode.zig");
const fr = @import("netcode_frame.zig");
const fx = @import("netcode_fixture.zig");
const tcp = @import("netcode_transport_tcp.zig");

const CHECKPOINT_1: u32 = 60;
const CHECKPOINT_2: u32 = 120;
const JOIN_TICK: u32 = 24;
const CLIENT_COUNT: usize = 2;
const TICK_LIMIT: u32 = 20000;

const ClientNet = struct {
    conn: *tcp.Conn,
    ok: bool = true,

    fn sendCb(ctx: ?*anyopaque, sender: u8, recipient: u8, bytes: []const u8) i32 {
        _ = sender;
        _ = recipient;
        const p = ctx orelse return nc.ERR_TRANSPORT;
        const self: *ClientNet = @ptrCast(@alignCast(p));
        const r = self.conn.send(bytes);
        if (r < 0) {
            self.ok = false;
            return nc.ERR_TRANSPORT;
        }
        return r;
    }

    fn transport(self: *ClientNet) nc.Transport {
        return .{ .ctx = @ptrCast(self), .sendFn = sendCb };
    }
};

// ---------------- framing self-test ----------------

fn runSelftest() void {
    var ok: u32 = 0;
    var total: u32 = 0;
    const check = struct {
        fn f(o: *u32, t: *u32, name: []const u8, cond: bool) void {
            t.* += 1;
            if (cond) {
                o.* += 1;
            } else {
                std.debug.print("FRAME_MISMATCH {s}\n", .{name});
            }
        }
    }.f;

    var payload: [nc.PKT_HEADER + 8]u8 = undefined;
    const pn = nc.encodePacket(nc.PKT_INPUT, 1, 0, 7, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 }, &payload);
    const plen: usize = @intCast(pn);

    var fbuf: [fr.MAX_FRAME_BYTES]u8 = undefined;
    const fn_len = fr.encodeFrame(payload[0..plen], &fbuf);
    check(&ok, &total, "encode_len", fn_len == @as(i32, @intCast(fr.FRAME_HEADER + plen)));
    check(&ok, &total, "encode_empty", fr.encodeFrame(&.{}, &fbuf) == fr.ERR_FRAME_EMPTY);
    var big: [fr.MAX_FRAME_PAYLOAD + 1]u8 = [_]u8{0} ** (fr.MAX_FRAME_PAYLOAD + 1);
    check(&ok, &total, "encode_too_long", fr.encodeFrame(&big, &fbuf) == fr.ERR_FRAME_LENGTH);
    var tiny: [fr.FRAME_HEADER + 2]u8 = undefined;
    check(&ok, &total, "encode_cap", fr.encodeFrame(payload[0..plen], &tiny) == fr.ERR_FRAME_CAP);

    var dec: fr.Decoder = .{};
    var out: [fr.MAX_FRAME_PAYLOAD]u8 = undefined;
    const flen: usize = @intCast(fn_len);
    check(&ok, &total, "decode_need_more", dec.next(&out) == 0);
    check(&ok, &total, "feed_ok", dec.feed(fbuf[0..flen]) == fr.ERR_OK);
    const dn = dec.next(&out);
    check(&ok, &total, "decode_one", dn == @as(i32, @intCast(plen)) and std.mem.eql(u8, out[0..plen], payload[0..plen]));
    check(&ok, &total, "decode_stats", dec.frames == 1 and dec.length_errors == 0 and dec.checksum_errors == 0);

    // byte-by-byte feed of two frames in one stream
    dec.reset();
    var two: [2 * fr.MAX_FRAME_BYTES]u8 = undefined;
    @memcpy(two[0..flen], fbuf[0..flen]);
    @memcpy(two[flen .. 2 * flen], fbuf[0..flen]);
    var got: u32 = 0;
    for (two[0 .. 2 * flen]) |b| {
        _ = dec.feed(&[_]u8{b});
        while (true) {
            const r = dec.next(&out);
            if (r <= 0) break;
            got += 1;
        }
    }
    check(&ok, &total, "decode_bytewise_two", got == 2 and dec.frames == 3);

    // bad length: header says 0
    dec.reset();
    const badlen = [_]u8{ 0, 0, 0, 0 };
    _ = dec.feed(&badlen);
    check(&ok, &total, "decode_zero_length", dec.next(&out) == fr.ERR_FRAME_LENGTH and dec.length_errors == 1);
    dec.reset();
    var toolong = [_]u8{ 0, 0, 0, 0 };
    std.mem.writeInt(u16, toolong[0..2], @intCast(fr.MAX_FRAME_PAYLOAD + 1), .little);
    _ = dec.feed(&toolong);
    check(&ok, &total, "decode_too_long", dec.next(&out) == fr.ERR_FRAME_LENGTH);

    // bad checksum then a clean frame in the same buffer
    dec.reset();
    var corrupt: [fr.MAX_FRAME_BYTES]u8 = undefined;
    @memcpy(corrupt[0..flen], fbuf[0..flen]);
    corrupt[2] ^= 0xFF;
    @memcpy(corrupt[flen .. 2 * flen], fbuf[0..flen]);
    _ = dec.feed(corrupt[0 .. 2 * flen]);
    const bad = dec.next(&out);
    const good = dec.next(&out);
    check(&ok, &total, "decode_bad_checksum", bad == fr.ERR_FRAME_CHECKSUM and dec.checksum_errors == 1);
    check(&ok, &total, "decode_after_bad", good == @as(i32, @intCast(plen)));

    // overflow
    dec.reset();
    var over: [fr.DECODER_BUFFER + 1]u8 = [_]u8{0} ** (fr.DECODER_BUFFER + 1);
    check(&ok, &total, "decode_overflow", dec.feed(&over) == fr.ERR_FRAME_OVERFLOW and dec.pending() == 0);

    // output buffer too small for a complete frame
    dec.reset();
    _ = dec.feed(fbuf[0..flen]);
    var outsmall: [4]u8 = undefined;
    check(&ok, &total, "decode_out_cap", dec.next(&outsmall) == fr.ERR_FRAME_CAP);

    // error names are total
    var names_ok = true;
    var code: i32 = -35;
    while (code <= -30) : (code += 1) {
        const nm = fr.nameFor(code);
        if (nm.len == 0 or std.mem.eql(u8, nm, "frame: unknown error")) names_ok = false;
    }
    check(&ok, &total, "frame_error_names", names_ok);
    check(&ok, &total, "tcp_error_names", tcp.name(tcp.ERR_TCP_DISCOVERY).len > 0 and tcp.name(nc.ERR_BAD_ARG).len > 0);

    std.debug.print("FRAME ok={d} total={d}\n", .{ ok, total });
}

// ---------------- authority (server) ----------------

const ServerResult = struct {
    auth60: u64 = 0,
    auth120: u64 = 0,
    joinb: u32 = 0,
    ticks: u32 = 0,
    joins: u32 = 0,
    inputs: u64 = 0,
    dups: u64 = 0,
    conflicts: u64 = 0,
    late: u64 = 0,
    snapshots: u32 = 0,
    deltas: u32 = 0,
    perr: u32 = 0,
    frame_errs: u32 = 0,
    bytes_out: u64 = 0,
    bytes_in: u64 = 0,
    disc_replies: u32 = 0,
    b60: bool = false,
    b120: bool = false,
};

const ServerState = struct {
    res: ServerResult = .{},
    held_b_join: [nc.MAX_PACKET_BYTES]u8 = undefined,
    held_b_len: usize = 0,
    held_delivered: bool = false,
};

fn drainSlot(
    slot: usize,
    conns: *[CLIENT_COUNT]?tcp.Conn,
    eps: *[CLIENT_COUNT]u8,
    auth: *nc.Authority,
    frame: *[fr.MAX_FRAME_PAYLOAD]u8,
    st: *ServerState,
) void {
    const conn = if (conns[slot]) |*cn| cn else return;
    while (true) {
        const r = conn.recv(frame);
        if (r == 0) break;
        if (r < 0) {
            if (r == tcp.ERR_TCP_CLOSED) {
                st.res.bytes_in += conn.bytes_in;
                st.res.bytes_out += conn.bytes_out;
                conn.close();
                conns[slot] = null;
                eps[slot] = 0;
                break;
            }
            st.res.frame_errs += 1;
            continue;
        }
        const len: usize = @intCast(r);
        const payload = frame[0..len];
        var pv: nc.PacketView = undefined;
        const pr = nc.parsePacket(payload, &pv);
        // The endpoint is learned from the first valid JOIN on this connection,
        // so the accept order (which socket connected first) does not matter.
        if (eps[slot] == 0) {
            if (pr == nc.ERR_OK and pv.kind == nc.PKT_JOIN and pv.sender >= 1 and pv.sender <= CLIENT_COUNT and pv.recipient == nc.AUTHORITY_ENDPOINT) {
                eps[slot] = pv.sender;
            } else {
                st.res.perr += 1;
                continue;
            }
        }
        const ep = eps[slot];
        if (ep == 2 and !st.held_delivered and pr == nc.ERR_OK and pv.kind == nc.PKT_JOIN and auth.tick < JOIN_TICK) {
            @memcpy(st.held_b_join[0..len], payload);
            st.held_b_len = len;
            continue;
        }
        const rc = nc.authorityOnPacket(auth, ep, payload);
        if (rc != nc.ERR_OK) st.res.perr += 1;
    }
}

fn drainAll(
    conns: *[CLIENT_COUNT]?tcp.Conn,
    eps: *[CLIENT_COUNT]u8,
    auth: *nc.Authority,
    st: *ServerState,
    responder: *tcp.DiscoveryResponder,
    tcp_port: u16,
) void {
    var frame: [fr.MAX_FRAME_PAYLOAD]u8 = undefined;
    for (0..CLIENT_COUNT) |slot| {
        drainSlot(slot, conns, eps, auth, &frame, st);
    }
    const dr = responder.serveOne(tcp_port, 0);
    if (dr > 0) st.res.disc_replies += 1;
}

fn tickReady(auth: *const nc.Authority) bool {
    if (auth.joins == 0) return false;
    const t = auth.tick;
    const slot_idx: usize = @intCast(t % @as(u32, @intCast(nc.HISTORY_TICKS)));
    for (0..2) |p| {
        if (!auth.joined[p]) continue;
        const s = auth.input_log[slot_idx][p];
        if (!(s.have and s.tick == t)) return false;
    }
    return true;
}

fn allAcked(auth: *const nc.Authority, target: u32) bool {
    for (0..2) |p| {
        if (!auth.joined[p]) return false;
        if (!auth.ack_valid[p] or auth.ack_tick[p] < target) return false;
    }
    return true;
}

fn runServer(discovery_port: u16) void {
    var listener = tcp.Listener.listen(0) orelse {
        std.debug.print("SERVER_ERROR listen failed\n", .{});
        std.process.exit(2);
    };
    const tcp_port = listener.port;
    var responder = tcp.DiscoveryResponder.open(discovery_port) orelse {
        std.debug.print("SERVER_ERROR discovery bind failed\n", .{});
        std.process.exit(2);
    };
    std.debug.print("LISTEN discovery={d} tcp={d}\n", .{ responder.port, tcp_port });

    var conns: [CLIENT_COUNT]?tcp.Conn = .{ null, null };
    var accepted: usize = 0;
    var guard: u32 = 0;
    while (accepted < CLIENT_COUNT and guard < 400000) : (guard += 1) {
        _ = responder.serveOne(tcp_port, 0);
        if (accepted < CLIENT_COUNT) {
            if (listener.accept(2)) |cn| {
                conns[accepted] = cn;
                accepted += 1;
            }
        }
    }
    if (accepted < CLIENT_COUNT) {
        std.debug.print("SERVER_ERROR accepted={d}\n", .{accepted});
        std.process.exit(2);
    }

    var auth_fx: fx.SimContext = .{};
    var st: ServerState = .{};
    // Authority sends to each joined client through that client's connection.
    // The core takes one Transport, so route by recipient endpoint below.
    var eps = [_]u8{0} ** CLIENT_COUNT;
    var auth: nc.Authority = undefined;
    var router_ctx = Router{ .conns = &conns, .eps = &eps };
    _ = nc.initAuthority(&auth, fx.sim(&auth_fx), router_ctx.transport());

    var step_guard: u32 = 0;
    var checkpoint60 = false;
    var checkpoint120 = false;
    while (auth.tick <= CHECKPOINT_2 and step_guard < TICK_LIMIT) : (step_guard += 1) {
        drainAll(&conns, &eps, &auth, &st, &responder, tcp_port);

        if (auth.tick == JOIN_TICK and !st.held_delivered and st.held_b_len > 0) {
            const rc = nc.authorityOnPacket(&auth, 2, st.held_b_join[0..st.held_b_len]);
            if (rc != nc.ERR_OK) st.res.perr += 1;
            st.held_delivered = true;
            st.res.joinb = auth.tick;
        }

        if (auth.tick == CHECKPOINT_1 and !checkpoint60) {
            if (allAcked(&auth, CHECKPOINT_1)) {
                st.res.auth60 = nc.authorityHashAt(&auth, CHECKPOINT_1) orelse 0;
                st.res.b60 = true;
                checkpoint60 = true;
            }
            tcp.sleepMs(1);
            continue;
        }
        if (auth.tick == CHECKPOINT_2 and checkpoint60 and !checkpoint120) {
            if (allAcked(&auth, CHECKPOINT_2)) {
                st.res.auth120 = nc.authorityHashAt(&auth, CHECKPOINT_2) orelse 0;
                st.res.b120 = true;
                checkpoint120 = true;
                break;
            }
            tcp.sleepMs(1);
            continue;
        }
        if (!tickReady(&auth)) {
            tcp.sleepMs(1);
            continue;
        }
        const rc = nc.authorityStep(&auth);
        if (rc != nc.ERR_OK) st.res.perr += 1;
    }

    st.res.ticks = auth.tick;
    st.res.joins = auth.joins;
    st.res.inputs = auth.inputs_recorded;
    st.res.dups = auth.duplicates_ignored;
    st.res.conflicts = auth.conflicts_rejected;
    st.res.late = auth.late_ignored;
    st.res.snapshots = auth.snapshots_sent;
    st.res.deltas = auth.deltas_sent;
    for (0..CLIENT_COUNT) |slot| {
        if (conns[slot]) |*cn| {
            st.res.bytes_out += cn.bytes_out;
            st.res.bytes_in += cn.bytes_in;
            cn.close();
            conns[slot] = null;
        }
    }
    st.res.disc_replies = responder.replies;
    responder.close();
    listener.close();

    std.debug.print(
        "SERVER auth60=0x{x} auth120=0x{x} joinb={d} ticks={d} joins={d} inputs={d} dups={d} conflicts={d} late={d} " ++
            "snapshots={d} deltas={d} perr={d} frame_errs={d} bytes_out={d} bytes_in={d} disc_replies={d} b60={d} b120={d}\n",
        .{
            st.res.auth60,     st.res.auth120,     st.res.joinb,        st.res.ticks,
            st.res.joins,      st.res.inputs,      st.res.dups,         st.res.conflicts,
            st.res.late,       st.res.snapshots,   st.res.deltas,       st.res.perr,
            st.res.frame_errs, st.res.bytes_out,   st.res.bytes_in,     st.res.disc_replies,
            @intFromBool(st.res.b60), @intFromBool(st.res.b120),
        },
    );
    if (!(st.res.b60 and st.res.b120 and st.res.perr == 0 and st.res.frame_errs == 0)) std.process.exit(3);
}

/// Routes authority sends to the connection of the recipient endpoint.
const Router = struct {
    conns: *[CLIENT_COUNT]?tcp.Conn,
    eps: *[CLIENT_COUNT]u8,
    failed: bool = false,

    fn sendCb(ctx: ?*anyopaque, sender: u8, recipient: u8, bytes: []const u8) i32 {
        _ = sender;
        const p = ctx orelse return nc.ERR_TRANSPORT;
        const self: *Router = @ptrCast(@alignCast(p));
        if (recipient < 1 or recipient > CLIENT_COUNT) return nc.ERR_BAD_PLAYER;
        for (0..CLIENT_COUNT) |slot| {
            if (self.eps[slot] != recipient) continue;
            if (self.conns[slot]) |*cn| {
                const r = cn.send(bytes);
                if (r < 0) {
                    self.failed = true;
                    return nc.ERR_TRANSPORT;
                }
                return r;
            }
        }
        self.failed = true;
        return nc.ERR_TRANSPORT;
    }

    fn transport(self: *Router) nc.Transport {
        return .{ .ctx = @ptrCast(self), .sendFn = sendCb };
    }
};

// ---------------- client ----------------

const ClientResult = struct {
    player: u8 = 0,
    c60: u64 = 0,
    c120: u64 = 0,
    jointick: u32 = 0,
    ticks: u32 = 0,
    rollbacks: u32 = 0,
    maxdepth: u32 = 0,
    rollframes: u32 = 0,
    paused: u32 = 0,
    snaps: u32 = 0,
    deltas: u32 = 0,
    derr: u32 = 0,
    perr: u32 = 0,
    frame_errs: u32 = 0,
    bytes_in: u64 = 0,
    bytes_out: u64 = 0,
};

fn runClient(discovery_port: u16, player: u8) void {
    const tcp_port = tcp.discover(discovery_port, 5000);
    if (tcp_port == 0) {
        std.debug.print("CLIENT_ERROR discovery failed\n", .{});
        std.process.exit(2);
    }
    var conn = tcp.connect(tcp_port, 5000) orelse {
        std.debug.print("CLIENT_ERROR connect failed port={d}\n", .{tcp_port});
        std.process.exit(2);
    };

    var cli_fx: fx.SimContext = .{};
    var net = ClientNet{ .conn = &conn };
    var cli: nc.Client = undefined;
    _ = nc.initClient(&cli, fx.sim(&cli_fx), net.transport(), player);
    _ = nc.clientSetJoinLead(&cli, 0);
    if (nc.clientRequestJoin(&cli) != nc.ERR_OK) {
        std.debug.print("CLIENT_ERROR join send failed\n", .{});
        std.process.exit(2);
    }

    var res: ClientResult = .{ .player = player };
    var seen_join = false;
    var frame: [fr.MAX_FRAME_PAYLOAD]u8 = undefined;
    var guard: u32 = 0;
    while (guard < TICK_LIMIT) : (guard += 1) {
        while (true) {
            const r = conn.recv(&frame);
            if (r == 0) break;
            if (r < 0) {
                if (r == tcp.ERR_TCP_CLOSED) break;
                res.frame_errs += 1;
                continue;
            }
            const rc = nc.clientOnPacket(&cli, frame[0..@intCast(r)]);
            if (rc != nc.ERR_OK) res.perr += 1;
        }
        if (cli.joined and !seen_join) {
            seen_join = true;
            res.jointick = cli.confirmed_tick;
        }
        if (cli.joined) {
            while (cli.frontier < CHECKPOINT_2) {
                const before = cli.frontier;
                const rc = nc.clientPredict(&cli, fx.buttonsFor(player, cli.frontier));
                if (rc != nc.ERR_OK) {
                    res.perr += 1;
                    break;
                }
                if (cli.frontier == before) break; // prediction cap reached
            }
        }
        if (cli.confirmed_tick >= CHECKPOINT_2) break;
        if (!conn.waitReadable(2)) continue;
    }

    res.ticks = cli.confirmed_tick;
    res.c60 = nc.clientHashAt(&cli, CHECKPOINT_1) orelse 0;
    res.c120 = nc.clientHashAt(&cli, CHECKPOINT_2) orelse 0;
    res.rollbacks = cli.rollbacks;
    res.maxdepth = cli.max_depth;
    res.rollframes = cli.rollback_frames;
    res.paused = cli.prediction_paused;
    res.snaps = cli.snapshots_applied;
    res.deltas = cli.deltas_applied;
    res.derr = cli.delta_errors;
    res.bytes_in = conn.bytes_in;
    res.bytes_out = conn.bytes_out;
    conn.close();

    std.debug.print(
        "CLIENT player={d} c60=0x{x} c120=0x{x} jointick={d} ticks={d} rollbacks={d} maxdepth={d} rollframes={d} paused={d} " ++
            "snaps={d} deltas={d} derr={d} perr={d} frame_errs={d} bytes_in={d} bytes_out={d}\n",
        .{
            res.player,    res.c60,       res.c120,      res.jointick,
            res.ticks,     res.rollbacks, res.maxdepth,  res.rollframes,
            res.paused,    res.snaps,     res.deltas,    res.derr,
            res.perr,      res.frame_errs, res.bytes_in, res.bytes_out,
        },
    );
    if (res.ticks < CHECKPOINT_2 or res.c120 == 0 or res.c60 == 0 or res.perr != 0 or res.derr != 0) std.process.exit(3);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        std.debug.print("usage: probe_netcode_tcp selftest | server <disc_port> | client <disc_port> <player>\n", .{});
        std.process.exit(2);
    }
    if (std.mem.eql(u8, args[1], "selftest")) {
        runSelftest();
    } else if (std.mem.eql(u8, args[1], "server") and args.len >= 3) {
        const dp = std.fmt.parseInt(u16, args[2], 10) catch 0;
        runServer(dp);
    } else if (std.mem.eql(u8, args[1], "client") and args.len >= 4) {
        const dp = std.fmt.parseInt(u16, args[2], 10) catch 0;
        const pl = std.fmt.parseInt(u8, args[3], 10) catch 9;
        runClient(dp, pl);
    } else {
        std.debug.print("bad arguments\n", .{});
        std.process.exit(2);
    }
}

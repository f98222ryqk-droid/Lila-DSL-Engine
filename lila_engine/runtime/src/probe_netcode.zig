//! C8 probe: error-code legs + two-client scenarios under 0% and 10% packet
//! loss, with a mid-match join, checkpoint barriers and pinned hashes checked
//! by `scripts/test_C8_multiplayer.sh`.

const std = @import("std");
const nc = @import("netcode.zig");
const fx = @import("netcode_fixture.zig");
const tp = @import("netcode_transport.zig");

const CHECKPOINT_1: u32 = 60;
const CHECKPOINT_2: u32 = 120;
const JOIN_TICK: u32 = 24;
const CLIENT_COUNT: usize = 2;
const LATENCY_TICKS: u32 = 2;

const DrainState = struct {
    auth_errs: u32 = 0,
    client_errs: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    seen_b: bool = false,
    join_tick_b: u32 = 0,
};

fn drainDue(net: *tp.SimNet, auth: *nc.Authority, clients: *[CLIENT_COUNT]nc.Client, ds: *DrainState) void {
    while (net.popDue()) |pkt| {
        if (pkt.to == nc.AUTHORITY_ENDPOINT) {
            const rc = nc.authorityOnPacket(auth, pkt.from, pkt.bytes[0..pkt.len]);
            if (rc != nc.ERR_OK) ds.auth_errs += 1;
        } else if (pkt.to >= 1 and pkt.to <= 1 + fx.PLAYER_COUNT) {
            const ci: usize = pkt.to - 1;
            if (ci >= CLIENT_COUNT) continue;
            const rc = nc.clientOnPacket(&clients[ci], pkt.bytes[0..pkt.len]);
            if (rc != nc.ERR_OK) ds.client_errs[ci] += 1;
            if (ci == 1 and !ds.seen_b and clients[1].joined) {
                ds.seen_b = true;
                ds.join_tick_b = clients[1].confirmed_tick;
            }
        }
    }
}

fn clientAcked(auth: *nc.Authority, clients: *[CLIENT_COUNT]nc.Client, target: u32) bool {
    var i: usize = 0;
    while (i < CLIENT_COUNT) : (i += 1) {
        if (!clients[i].has_confirm or clients[i].confirmed_tick < target) return false;
        if (!auth.ack_valid[i] or auth.ack_tick[i] < target) return false;
    }
    return true;
}

fn barrierDrain(net: *tp.SimNet, auth: *nc.Authority, clients: *[CLIENT_COUNT]nc.Client, ds: *DrainState, target: u32) bool {
    var guard: u32 = 0;
    while (guard < 4000) : (guard += 1) {
        if (clientAcked(auth, clients, target)) return true;
        _ = nc.authorityResendState(auth);
        net.advance();
        drainDue(net, auth, clients, ds);
    }
    return false;
}

const Result = struct {
    loss: u8 = 0,
    ticks: u32 = 0,
    auth60: u64 = 0,
    auth120: u64 = 0,
    ca60: u64 = 0,
    ca120: u64 = 0,
    cb60: u64 = 0,
    cb120: u64 = 0,
    join_b: u32 = 0,
    rollbacks: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    max_depth: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    frames: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    paused: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    snaps: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    deltas: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    derr: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    auth_dups: u64 = 0,
    auth_conflicts: u64 = 0,
    auth_late: u64 = 0,
    auth_inputs: u64 = 0,
    auth_joins: u32 = 0,
    snapshots_sent: u32 = 0,
    deltas_sent: u32 = 0,
    sent_pkts: u64 = 0,
    sent_bytes: u64 = 0,
    dup_pkts: u64 = 0,
    drop_pkts: u64 = 0,
    delivered_pkts: u64 = 0,
    delivered_bytes: u64 = 0,
    overflow: u64 = 0,
    perr_auth: u32 = 0,
    perr_c: [CLIENT_COUNT]u32 = [_]u32{0} ** CLIENT_COUNT,
    b60: bool = false,
    b120: bool = false,
};

fn runScenario(loss: u8, res: *Result) void {
    res.* = .{ .loss = loss };
    var auth_fx: fx.SimContext = .{};
    var cli_fx: [CLIENT_COUNT]fx.SimContext = [_]fx.SimContext{.{}} ** CLIENT_COUNT;
    var net: tp.SimNet = .{
        .latency = LATENCY_TICKS,
        .loss_percent = loss,
        .duplicate_inputs = true,
        .seed = 0xC8C8_5EED_1234_5678,
    };
    var auth: nc.Authority = undefined;
    _ = nc.initAuthority(&auth, fx.sim(&auth_fx), net.transport());
    var clients: [CLIENT_COUNT]nc.Client = undefined;
    for (0..CLIENT_COUNT) |i| {
        _ = nc.initClient(&clients[i], fx.sim(&cli_fx[i]), net.transport(), @intCast(i));
        _ = nc.clientSetJoinLead(&clients[i], LATENCY_TICKS * 2);
    }
    var ds: DrainState = .{};
    var h60: u64 = 0;
    var h120: u64 = 0;
    var g: u32 = 0;
    while (g <= 400) : (g += 1) {
        drainDue(&net, &auth, &clients, &ds);
        for (0..CLIENT_COUNT) |i| {
            if (clients[i].joined) {
                const b = fx.buttonsFor(@intCast(i), clients[i].frontier);
                _ = nc.clientPredict(&clients[i], b);
            } else if (i == 0 or g >= JOIN_TICK) {
                _ = nc.clientRequestJoin(&clients[i]);
            }
        }
        if (g >= LATENCY_TICKS) {
            _ = nc.authorityStep(&auth);
            if (auth.tick == CHECKPOINT_1 and !res.b60) {
                res.b60 = barrierDrain(&net, &auth, &clients, &ds, CHECKPOINT_1);
                h60 = nc.authorityHashAt(&auth, CHECKPOINT_1) orelse 0;
                res.ca60 = nc.clientHashAt(&clients[0], CHECKPOINT_1) orelse 0;
                res.cb60 = nc.clientHashAt(&clients[1], CHECKPOINT_1) orelse 0;
            }
            if (auth.tick == CHECKPOINT_2 and !res.b120) {
                res.b120 = barrierDrain(&net, &auth, &clients, &ds, CHECKPOINT_2);
                h120 = nc.authorityHashAt(&auth, CHECKPOINT_2) orelse 0;
                res.ca120 = nc.clientHashAt(&clients[0], CHECKPOINT_2) orelse 0;
                res.cb120 = nc.clientHashAt(&clients[1], CHECKPOINT_2) orelse 0;
                break;
            }
        }
        net.advance();
    }
    res.ticks = auth.tick;
    res.auth60 = h60;
    res.auth120 = h120;
    res.join_b = ds.join_tick_b;
    for (0..CLIENT_COUNT) |i| {
        res.rollbacks[i] = clients[i].rollbacks;
        res.max_depth[i] = clients[i].max_depth;
        res.frames[i] = clients[i].rollback_frames;
        res.paused[i] = clients[i].prediction_paused;
        res.snaps[i] = clients[i].snapshots_applied;
        res.deltas[i] = clients[i].deltas_applied;
        res.derr[i] = clients[i].delta_errors;
        res.perr_c[i] = ds.client_errs[i];
    }
    res.auth_dups = auth.duplicates_ignored;
    res.auth_conflicts = auth.conflicts_rejected;
    res.auth_late = auth.late_ignored;
    res.auth_inputs = auth.inputs_recorded;
    res.auth_joins = auth.joins;
    res.snapshots_sent = auth.snapshots_sent;
    res.deltas_sent = auth.deltas_sent;
    res.sent_pkts = net.sent_packets;
    res.sent_bytes = net.sent_bytes;
    res.dup_pkts = net.duplicated_packets;
    res.drop_pkts = net.dropped_packets;
    res.delivered_pkts = net.delivered_packets;
    res.delivered_bytes = net.delivered_bytes;
    res.overflow = net.overflow_packets;
    res.perr_auth = ds.auth_errs;
}

fn printScenario(r: *const Result) void {
    std.debug.print(
        "SCENARIO loss={d} ticks={d} auth60=0x{x} auth120=0x{x} ca60=0x{x} ca120=0x{x} cb60=0x{x} cb120=0x{x} joinb={d} " ++
            "rollbacks0={d} rollbacks1={d} maxdepth0={d} maxdepth1={d} frames0={d} frames1={d} paused0={d} paused1={d} " ++
            "snaps0={d} snaps1={d} deltas0={d} deltas1={d} derr0={d} derr1={d} auth_dups={d} auth_conflicts={d} auth_late={d} " ++
            "auth_inputs={d} auth_joins={d} ",
        .{
            r.loss,         r.ticks,        r.auth60,       r.auth120,      r.ca60,         r.ca120,           r.cb60,         r.cb120,
            r.join_b,       r.rollbacks[0], r.rollbacks[1], r.max_depth[0],  r.max_depth[1], r.frames[0],       r.frames[1],    r.paused[0],
            r.paused[1],    r.snaps[0],     r.snaps[1],     r.deltas[0],    r.deltas[1],    r.derr[0],         r.derr[1],      r.auth_dups,
            r.auth_conflicts, r.auth_late,  r.auth_inputs,  r.auth_joins,
        },
    );
    std.debug.print(
        "snapshots_sent={d} deltas_sent={d} sent_pkts={d} sent_bytes={d} dup_pkts={d} drop_pkts={d} delivered_pkts={d} delivered_bytes={d} overflow={d} " ++
            "perr_auth={d} perr_c0={d} perr_c1={d} b60={d} b120={d}\n",
        .{
            r.snapshots_sent, r.deltas_sent, r.sent_pkts, r.sent_bytes, r.dup_pkts, r.drop_pkts, r.delivered_pkts, r.delivered_bytes, r.overflow,
            r.perr_auth, r.perr_c[0], r.perr_c[1], @intFromBool(r.b60), @intFromBool(r.b120),
        },
    );
}

fn errCheck(ok: *u32, total: *u32, name: []const u8, got: i32, want: i32) void {
    total.* += 1;
    if (got == want) {
        ok.* += 1;
    } else {
        std.debug.print("ERROR_MISMATCH {s} got={d} want={d}\n", .{ name, got, want });
    }
}

fn runErrorLegs() u32 {
    var ok: u32 = 0;
    var total: u32 = 0;

    var big: [nc.MAX_STATE_BYTES + 1]u8 = [_]u8{1} ** (nc.MAX_STATE_BYTES + 1);
    var snapbuf: [nc.MAX_SNAPSHOT_BYTES]u8 = [_]u8{0} ** nc.MAX_SNAPSHOT_BYTES;
    var tiny: [4]u8 = undefined;
    errCheck(&ok, &total, "snapshot_state_cap", nc.encodeSnapshot(0, &big, &snapbuf), nc.ERR_STATE_CAP);
    errCheck(&ok, &total, "snapshot_cap", nc.encodeSnapshot(0, big[0..4], &tiny), nc.ERR_SNAPSHOT_CAP);
    const state16 = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const sn = nc.encodeSnapshot(7, &state16, &snapbuf);
    var view: nc.SnapshotView = undefined;
    var bad: [nc.MAX_SNAPSHOT_BYTES]u8 = [_]u8{0} ** nc.MAX_SNAPSHOT_BYTES;
    @memcpy(bad[0..@intCast(sn)], snapbuf[0..@intCast(sn)]);
    bad[0] ^= 0xFF;
    errCheck(&ok, &total, "snapshot_magic", nc.parseSnapshot(bad[0..@intCast(sn)], &view), nc.ERR_SNAPSHOT_MAGIC);
    @memcpy(bad[0..@intCast(sn)], snapbuf[0..@intCast(sn)]);
    bad[4] = 2;
    errCheck(&ok, &total, "snapshot_version", nc.parseSnapshot(bad[0..@intCast(sn)], &view), nc.ERR_SNAPSHOT_VERSION);
    @memcpy(bad[0..@intCast(sn)], snapbuf[0..@intCast(sn)]);
    errCheck(&ok, &total, "snapshot_size", nc.parseSnapshot(bad[0 .. @as(usize, @intCast(sn)) - 1], &view), nc.ERR_SNAPSHOT_SIZE);

    var base: [16]u8 = [_]u8{0} ** 16;
    var next: [16]u8 = [_]u8{0} ** 16;
    next[1] = 7;
    var dbuf: [nc.MAX_DELTA_BYTES]u8 = [_]u8{0} ** nc.MAX_DELTA_BYTES;
    var out_state: [16]u8 = [_]u8{0} ** 16;
    const dn = nc.makeDelta(1, &base, 2, &next, &dbuf);
    var bto: u32 = 0;
    var tto: u32 = 0;
    errCheck(&ok, &total, "delta_cap", nc.makeDelta(1, &base, 2, &next, dbuf[0 .. nc.DELTA_HEADER - 1]), nc.ERR_DELTA_CAP);
    var dbad: [nc.MAX_DELTA_BYTES]u8 = [_]u8{0} ** nc.MAX_DELTA_BYTES;
    @memcpy(dbad[0..@intCast(dn)], dbuf[0..@intCast(dn)]);
    dbad[0] ^= 0xFF;
    errCheck(&ok, &total, "delta_magic", nc.applyDelta(&base, dbad[0..@intCast(dn)], &out_state, &bto, &tto), nc.ERR_DELTA_MAGIC);
    @memcpy(dbad[0..@intCast(dn)], dbuf[0..@intCast(dn)]);
    dbad[4] = 3;
    errCheck(&ok, &total, "delta_version", nc.applyDelta(&base, dbad[0..@intCast(dn)], &out_state, &bto, &tto), nc.ERR_DELTA_VERSION);
    @memcpy(dbad[0..@intCast(dn)], dbuf[0..@intCast(dn)]);
    errCheck(&ok, &total, "delta_size", nc.applyDelta(&base, dbad[0 .. @as(usize, @intCast(dn)) - 1], &out_state, &bto, &tto), nc.ERR_DELTA_SIZE);
    var wrong_base: [16]u8 = [_]u8{0} ** 16;
    wrong_base[0] = 9;
    errCheck(&ok, &total, "delta_base_hash", nc.applyDelta(&wrong_base, dbuf[0..@intCast(dn)], &out_state, &bto, &tto), nc.ERR_DELTA_BASE);
    errCheck(&ok, &total, "delta_base_len", nc.applyDelta(base[0..8], dbuf[0..@intCast(dn)], &out_state, &bto, &tto), nc.ERR_DELTA_BASE);
    @memcpy(dbad[0..@intCast(dn)], dbuf[0..@intCast(dn)]);
    dbad[nc.DELTA_HEADER] = 99;
    dbad[nc.DELTA_HEADER + 1] = 0;
    errCheck(&ok, &total, "delta_range", nc.applyDelta(&base, dbad[0..@intCast(dn)], &out_state, &bto, &tto), nc.ERR_DELTA_RANGE);

    var pbuf: [nc.MAX_PACKET_BYTES]u8 = [_]u8{0} ** nc.MAX_PACKET_BYTES;
    var bigpay: [nc.MAX_PACKET_BYTES]u8 = [_]u8{0} ** nc.MAX_PACKET_BYTES;
    errCheck(&ok, &total, "packet_cap", nc.encodePacket(nc.PKT_JOIN, 1, 0, 0, &bigpay, &pbuf), nc.ERR_PACKET_CAP);
    var pview: nc.PacketView = undefined;
    const pn = nc.encodePacket(nc.PKT_JOIN, 1, 0, 0, &.{}, &pbuf);
    var pbad: [nc.MAX_PACKET_BYTES]u8 = [_]u8{0} ** nc.MAX_PACKET_BYTES;
    @memcpy(pbad[0..@intCast(pn)], pbuf[0..@intCast(pn)]);
    pbad[0] ^= 0xFF;
    errCheck(&ok, &total, "packet_magic", nc.parsePacket(pbad[0..@intCast(pn)], &pview), nc.ERR_PACKET_MAGIC);
    @memcpy(pbad[0..@intCast(pn)], pbuf[0..@intCast(pn)]);
    pbad[4] = 2;
    errCheck(&ok, &total, "packet_version", nc.parsePacket(pbad[0..@intCast(pn)], &pview), nc.ERR_PACKET_VERSION);
    @memcpy(pbad[0..@intCast(pn)], pbuf[0..@intCast(pn)]);
    pbad[6] = 99;
    errCheck(&ok, &total, "packet_type", nc.parsePacket(pbad[0..@intCast(pn)], &pview), nc.ERR_PACKET_TYPE);
    @memcpy(pbad[0..@intCast(pn)], pbuf[0..@intCast(pn)]);
    errCheck(&ok, &total, "packet_size", nc.parsePacket(pbad[0 .. @as(usize, @intCast(pn)) - 1], &pview), nc.ERR_PACKET_SIZE);

    var fixture: fx.SimContext = .{};
    var cli: nc.Client = undefined;
    errCheck(&ok, &total, "bad_player", nc.initClient(&cli, fx.sim(&fixture), .{}, nc.MAX_PLAYERS), nc.ERR_BAD_PLAYER);
    _ = nc.initClient(&cli, fx.sim(&fixture), .{}, 0);
    errCheck(&ok, &total, "not_joined", nc.clientPredict(&cli, fx.BUTTON_FIRE), nc.ERR_NOT_JOINED);
    const missing = nc.Transport{};
    errCheck(&ok, &total, "transport_missing", missing.send(1, 0, &.{}), nc.ERR_TRANSPORT);

    // Input conflict on the authority: same player+tick, different payload.
    var auth_fx: fx.SimContext = .{};
    var net: tp.SimNet = .{ .latency = 0, .loss_percent = 0, .duplicate_inputs = false };
    var auth: nc.Authority = undefined;
    _ = nc.initAuthority(&auth, fx.sim(&auth_fx), net.transport());
    var joinbuf: [nc.MAX_PACKET_BYTES]u8 = undefined;
    const jn = nc.encodePacket(nc.PKT_JOIN, nc.playerEndpoint(0), nc.AUTHORITY_ENDPOINT, 0, &.{}, &joinbuf);
    _ = nc.authorityOnPacket(&auth, nc.playerEndpoint(0), joinbuf[0..@intCast(jn)]);
    var c1: [nc.MAX_CMD_BYTES]u8 = undefined;
    _ = nc.encodeCmd(.{ .tick = 0, .player = 0, .buttons = 1, .seq = 1 }, &c1);
    var inp1: [nc.MAX_PACKET_BYTES]u8 = undefined;
    const ip1 = nc.encodePacket(nc.PKT_INPUT, nc.playerEndpoint(0), nc.AUTHORITY_ENDPOINT, 0, &c1, &inp1);
    errCheck(&ok, &total, "input_first", nc.authorityOnPacket(&auth, nc.playerEndpoint(0), inp1[0..@intCast(ip1)]), nc.ERR_OK);
    var inp2: [nc.MAX_PACKET_BYTES]u8 = undefined;
    const ip2 = nc.encodePacket(nc.PKT_INPUT, nc.playerEndpoint(0), nc.AUTHORITY_ENDPOINT, 0, &c1, &inp2);
    errCheck(&ok, &total, "input_duplicate", nc.authorityOnPacket(&auth, nc.playerEndpoint(0), inp2[0..@intCast(ip2)]), nc.ERR_OK);
    var c2: [nc.MAX_CMD_BYTES]u8 = undefined;
    _ = nc.encodeCmd(.{ .tick = 0, .player = 0, .buttons = 2, .seq = 2 }, &c2);
    var inp3: [nc.MAX_PACKET_BYTES]u8 = undefined;
    const ip3 = nc.encodePacket(nc.PKT_INPUT, nc.playerEndpoint(0), nc.AUTHORITY_ENDPOINT, 0, &c2, &inp3);
    errCheck(&ok, &total, "input_conflict", nc.authorityOnPacket(&auth, nc.playerEndpoint(0), inp3[0..@intCast(ip3)]), nc.ERR_INPUT_CONFLICT);

    std.debug.print("ERRORS ok={d} total={d}\n", .{ ok, total });
    return total;
}

pub fn main() void {
    _ = runErrorLegs();
    var r0: Result = .{};
    runScenario(0, &r0);
    printScenario(&r0);
    var r10: Result = .{};
    runScenario(10, &r10);
    printScenario(&r10);
}

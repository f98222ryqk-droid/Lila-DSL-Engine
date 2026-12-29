//! C8b engine timetravel wiring probe.
//!
//! Drives the REAL engine VM (`engine.init` / `engine.frame`) with the
//! `timetravel` snapshot/restore/stateHash primitives and netcode INPUT
//! packets that travel through a real loopback TCP connection with C8b frame
//! encoding. The remote player's input arrives D frames late; the client
//! predicts hold-last, rolls back with `timetravel.Snapshot.restore()` and
//! re-simulates through the same `engine.frame()` path, then checks every
//! re-simulated frame hash against the full-information golden run.
//!
//! The snapshot/delta wire state of `netcode.zig` is limited to 400 bytes and
//! stays with the fixture simulation; this probe reuses the netcode INPUT
//! packet + C8b framing on real engine state and the engine's own 2 MB
//! timetravel snapshots for rollback.
//!
//! Usage: probe_net_engine <cart.libyte>
//! Env:    C8B_ENGINE_N (default 120), C8B_ENGINE_D (default 4)

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const tt = @import("timetravel.zig");
const nc = @import("netcode.zig");
const fr = @import("netcode_frame.zig");
const tcp = @import("netcode_transport_tcp.zig");
const vm = @import("vm.zig");

const MAX_FRAMES: u32 = 240;

fn p0Input(frame: u32) u32 {
    var m: u32 = 0;
    const phase = frame % 80;
    if (phase < 32) m |= 1 << 2; // up
    if ((frame / 15) % 2 == 0) m |= 1 << 0; // left
    if ((frame / 23) % 3 == 0) m |= 1 << 1; // right
    if (phase > 12 and (frame % 7) < 4) m |= 1 << 3; // fire
    return m;
}

/// Remote player script: holds each command for 40 frames (well above D), so
/// the last change lands at frame 80 for N=120 and the tail is convergent.
fn p1Input(frame: u32) u8 {
    const slot = (frame / 40) % 3;
    if (slot == 0) return 1 << 0; // key index 8 (left)
    if (slot == 1) return 1 << 1; // key index 9 (right)
    return 1 << 3; // key index 11 (fire)
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        std.debug.print("usage: probe_net_engine <cart.libyte>\n", .{});
        std.process.exit(2);
    }
    var n: u32 = 120;
    var d: u32 = 4;
    if (std.c.getenv("C8B_ENGINE_N")) |p| n = std.fmt.parseInt(u32, std.mem.span(p), 10) catch 120;
    if (std.c.getenv("C8B_ENGINE_D")) |p| d = std.fmt.parseInt(u32, std.mem.span(p), 10) catch 4;
    if (n == 0 or n > MAX_FRAMES or d == 0 or d > 16) {
        std.debug.print("ENGINE_ERROR bad env N={d} D={d}\n", .{ n, d });
        std.process.exit(2);
    }

    const blob = std.Io.Dir.cwd().readFileAlloc(init.io, args[1], alloc, .limited(16 * 1024 * 1024)) catch {
        std.debug.print("ENGINE_ERROR cannot read cart\n", .{});
        std.process.exit(2);
    };
    if (engine.init(blob) != c.ERR_OK) {
        std.debug.print("ENGINE_ERROR engine.init failed\n", .{});
        std.process.exit(2);
    }
    if (vm.luaErrorPending()) {
        std.debug.print("ENGINE_ERROR lua error after init\n", .{});
        std.process.exit(2);
    }

    const base = try tt.Snapshot.capture(alloc, 0);

    // ---- golden pass: both inputs known in advance ----
    const golden = try alloc.alloc(u64, n);
    var f: u32 = 0;
    while (f < n) : (f += 1) {
        const mask: u32 = p0Input(f) | (@as(u32, p1Input(f)) << 8);
        c.wr32(c.ADDR_INPUT, mask);
        engine.frame();
        if (vm.luaErrorPending()) {
            std.debug.print("ENGINE_ERROR lua error at golden frame {d}\n", .{f});
            std.process.exit(2);
        }
        golden[f] = tt.stateHash(f);
    }
    const golden_final = golden[n - 1];

    // determinism of the golden pass from a timetravel restore
    base.restore();
    f = 0;
    while (f < n) : (f += 1) {
        c.wr32(c.ADDR_INPUT, p0Input(f) | (@as(u32, p1Input(f)) << 8));
        engine.frame();
    }
    const redo_final = tt.stateHash(n - 1);
    const timetravel_exact = redo_final == golden_final;

    // ---- predictive pass: remote input arrives over loopback TCP, D late ----
    base.restore();

    var listener = tcp.Listener.listen(0) orelse {
        std.debug.print("ENGINE_ERROR listener failed\n", .{});
        std.process.exit(2);
    };
    var client_conn = tcp.connect(listener.port, 2000) orelse {
        std.debug.print("ENGINE_ERROR connect failed\n", .{});
        std.process.exit(2);
    };
    var server_conn = listener.accept(2000) orelse {
        std.debug.print("ENGINE_ERROR accept failed\n", .{});
        std.process.exit(2);
    };
    listener.close();

    const ring_mem = try alloc.alloc(u8, (d + 1) * c.MEM_SIZE);
    var ring: [17]tt.Snapshot = undefined;
    var ri: u32 = 0;
    while (ri < d + 1) : (ri += 1) {
        ring[ri] = .{ .frame = 0, .mem = ring_mem[ri * c.MEM_SIZE ..][0..c.MEM_SIZE] };
    }

    const arrived = try alloc.alloc(u8, n);
    @memset(arrived, 0);
    const have_arrived = try alloc.alloc(bool, n);
    @memset(have_arrived, false);
    const pred_used = try alloc.alloc(u8, n);
    @memset(pred_used, 0);
    var latest: u8 = 0; // hold-last of delivered remote inputs for frames <= pf

    var rollbacks: u32 = 0;
    var resim_frames: u64 = 0;
    var mismatches: u32 = 0;
    var tcp_frames_sent: u64 = 0;
    var tcp_frames_recv: u64 = 0;
    var tcp_errors: u32 = 0;
    var max_depth: u32 = 0;

    var pf: u32 = 0;
    while (pf < n) : (pf += 1) {
        // capture the pre-frame state for rollback
        const slot = &ring[@intCast(pf % (d + 1))];
        @memcpy(slot.mem, c.mem[0..]);
        slot.frame = pf;

        // send this frame's remote-side input command for tick pf
        var cmd_buf: [nc.MAX_CMD_BYTES]u8 = undefined;
        _ = nc.encodeCmd(.{ .tick = pf, .player = 1, .buttons = p1Input(pf), .seq = @truncate(pf) }, &cmd_buf);
        var pkt_buf: [nc.MAX_PACKET_BYTES]u8 = undefined;
        const pn = nc.encodePacket(nc.PKT_INPUT, nc.playerEndpoint(1), nc.AUTHORITY_ENDPOINT, pf, cmd_buf[0..], &pkt_buf);
        if (pn < 0) tcp_errors += 1;
        const sent = client_conn.send(pkt_buf[0..@intCast(pn)]);
        if (sent < 0) tcp_errors += 1 else tcp_frames_sent += 1;

        // pump whatever arrived on the TCP socket into arrived[tick]
        var frame_buf: [fr.MAX_FRAME_PAYLOAD]u8 = undefined;
        while (true) {
            const r = server_conn.recv(&frame_buf);
            if (r == 0) break;
            if (r < 0) {
                tcp_errors += 1;
                break;
            }
            tcp_frames_recv += 1;
            const len: usize = @intCast(r);
            var pv: nc.PacketView = undefined;
            if (nc.parsePacket(frame_buf[0..len], &pv) != nc.ERR_OK) {
                tcp_errors += 1;
                continue;
            }
            if (pv.kind != nc.PKT_INPUT or pv.sender != nc.playerEndpoint(1)) {
                tcp_errors += 1;
                continue;
            }
            const cmd = nc.decodeCmd(pv.payload) orelse {
                tcp_errors += 1;
                continue;
            };
            if (cmd.tick != pv.tick or cmd.tick >= n) {
                tcp_errors += 1;
                continue;
            }
            arrived[cmd.tick] = cmd.buttons;
            have_arrived[cmd.tick] = true;
        }

        // deliver remote input for tick pf - D (network delay)
        if (pf >= d) {
            const t = pf - d;
            if (have_arrived[t]) {
                const new_val = arrived[t];
                latest = new_val;
                if (new_val != pred_used[t]) {
                    // rollback to t and re-simulate t..pf-1 with corrected history
                    const depth = pf - t;
                    if (depth > max_depth) max_depth = depth;
                    rollbacks += 1;
                    ring[@intCast(t % (d + 1))].restore();
                    var k: u32 = t;
                    while (k < pf) : (k += 1) {
                        // refresh the ring with the corrected timeline
                        const ks = &ring[@intCast(k % (d + 1))];
                        @memcpy(ks.mem, c.mem[0..]);
                        ks.frame = k;
                        // ticks after t are not delivered yet: hold-last = new_val
                        pred_used[k] = new_val;
                        c.wr32(c.ADDR_INPUT, p0Input(k) | (@as(u32, new_val) << 8));
                        engine.frame();
                        if (vm.luaErrorPending()) {
                            std.debug.print("ENGINE_ERROR lua error at resim frame {d}\n", .{k});
                            std.process.exit(2);
                        }
                        resim_frames += 1;
                        if (tt.stateHash(k) != golden[k]) mismatches += 1;
                    }
                }
            }
        }

        // normal frame pf: local input immediate, remote input predicted hold-last
        pred_used[pf] = latest;
        c.wr32(c.ADDR_INPUT, p0Input(pf) | (@as(u32, latest) << 8));
        engine.frame();
        if (vm.luaErrorPending()) {
            std.debug.print("ENGINE_ERROR lua error at predictive frame {d}\n", .{pf});
            std.process.exit(2);
        }
    }
    const final_hash = tt.stateHash(n - 1);
    const converged = final_hash == golden_final and mismatches == 0;

    client_conn.close();
    server_conn.close();

    std.debug.print(
        "ENGINE frames={d} latency={d} rollbacks={d} resim_frames={d} maxdepth={d} mismatches={d} golden_final=0x{x} final=0x{x} " ++
            "timetravel_exact={s} converged={s} tcp_sent={d} tcp_recv={d} tcp_errors={d}\n",
        .{
            n,                                  d,                rollbacks,        resim_frames,
            max_depth,                          mismatches,       golden_final,     final_hash,
            if (timetravel_exact) "YES" else "NO",
            if (converged) "YES" else "NO",
            tcp_frames_sent,                    tcp_frames_recv,  tcp_errors,
        },
    );
    if (!timetravel_exact or !converged or tcp_errors != 0 or rollbacks == 0) std.process.exit(3);
}

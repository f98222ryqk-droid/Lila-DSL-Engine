//! Standalone probe for the Slice 14c-1 Ogg container reader.
//! Usage: ogg_probe <file.ogg>
//! Prints page/packet statistics and a FNV-1a 64 hash over all packet bytes.
//! On failure prints error[E_OGG_*] to stderr and exits 1.

const std = @import("std");
const ogg = @import("ogg.zig");

fn fail(err: ogg.Error) noreturn {
    std.debug.print("error[{s}]: {s}\n", .{ ogg.errorName(err), @errorName(err) });
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        std.debug.print("usage: ogg_probe <file.ogg>\n", .{});
        std.process.exit(2);
    }
    const dir = std.Io.Dir.cwd();
    const data = dir.readFileAlloc(io, args[1], alloc, .limited(16 * 1024 * 1024)) catch |e| {
        std.debug.print("error[E_OGG_BAD_FILE]: cannot read '{s}': {s}\n", .{ args[1], @errorName(e) });
        std.process.exit(1);
    };

    var r = ogg.Reader.init(data);
    var buf: [ogg.MAX_PACKET]u8 = undefined;
    var fnv: u64 = 0xcbf29ce484222325;
    var first_lens: [4]usize = [_]usize{0} ** 4;
    var nfirst: usize = 0;
    while (true) {
        const pkt = r.nextPacket(buf[0..]) catch |e| fail(e);
        const p = pkt orelse break;
        if (nfirst < first_lens.len) {
            first_lens[nfirst] = p.len;
            nfirst += 1;
        }
        for (p) |byte| {
            fnv ^= byte;
            fnv *%= 0x100000001b3;
        }
    }
    const st = r.stats;
    std.debug.print("pages={d}\n", .{st.pages});
    std.debug.print("continued_pages={d}\n", .{st.continued_pages});
    std.debug.print("packets={d}\n", .{st.packets});
    std.debug.print("packet_bytes={d}\n", .{st.packet_bytes});
    std.debug.print("max_packet={d}\n", .{st.max_packet});
    std.debug.print("split_packets={d}\n", .{st.split_packets});
    std.debug.print("mid_page_ends={d}\n", .{st.mid_page_ends});
    std.debug.print("first_lens={d},{d},{d},{d}\n", .{ first_lens[0], first_lens[1], first_lens[2], first_lens[3] });
    std.debug.print("packet_fnv={x:0>16}\n", .{fnv});
}

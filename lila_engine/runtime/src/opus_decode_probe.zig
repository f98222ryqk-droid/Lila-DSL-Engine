//! Slice 14d-2b probe: decode an Ogg Opus file (map family 0, mono/stereo,
//! CELT configs 16..31) packet by packet into a bounded PCM clip store and
//! write raw s16le interleaved PCM. Prints frames/channels on success.
//! Usage: opus_decode_probe <file.opus> <out.pcm>

const std = @import("std");
const opus = @import("opus.zig");
const ogg = @import("ogg.zig");
const celt = @import("opus_celt.zig");

const STORE_SAMPLES: usize = 131_072; // same bounded clip capacity as audio.zig

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 3) {
        std.debug.print("usage: opus_decode_probe <file.opus> <out.pcm>\n", .{});
        std.process.exit(2);
    }
    const dir = std.Io.Dir.cwd();
    const data = dir.readFileAlloc(io, args[1], alloc, .limited(16 * 1024 * 1024)) catch |e| {
        std.debug.print("error[E_OPUS_BAD_FILE]: cannot read '{s}': {s}\n", .{ args[1], @errorName(e) });
        std.process.exit(1);
    };
    const info = opus.parse(data) catch |e| {
        std.debug.print("error[{s}]: {s}\n", .{ opus.errorName(e), @errorName(e) });
        std.process.exit(1);
    };
    if (info.mapping_family != 0 or info.channels == 0 or info.channels > 2) {
        std.debug.print("error[E_OPUS_BAD_CHANNELS]: mapping family 0 channels 1..2 only\n", .{});
        std.process.exit(1);
    }
    const stop_frames: u64 = if (info.last_granule > info.pre_skip) info.last_granule - info.pre_skip else 0;
    var dec = celt.Decoder.init(info.channels, info.pre_skip, stop_frames);
    var store: [STORE_SAMPLES]i16 = undefined;
    var written: usize = 0;
    var r = ogg.Reader.init(data);
    var pkt_buf: [ogg.MAX_PACKET]u8 = undefined;
    var hi: usize = 0;
    while (hi < 2) : (hi += 1) {
        _ = r.nextPacket(pkt_buf[0..]) catch {
            std.debug.print("error[E_OGG_TRUNCATED]\n", .{});
            std.process.exit(1);
        };
    }
    while (true) {
        const pkt = (r.nextPacket(pkt_buf[0..]) catch {
            std.debug.print("error[E_OGG_TRUNCATED]\n", .{});
            std.process.exit(1);
        }) orelse break;
        const n = dec.decodePacket(pkt, store[written..]) catch |e| {
            var ebuf: [96]u8 = undefined;
            const msg = celt.errorMessage(e, dec.last_config, &ebuf);
            std.debug.print("error[{s}]\n", .{msg});
            std.process.exit(1);
        };
        written += n;
    }
    const out_bytes = std.mem.sliceAsBytes(store[0..written]);
    try dir.writeFile(io, .{ .sub_path = args[2], .data = out_bytes });
    std.debug.print("channels={d}\nframes={d}\nsamples={d}\n", .{ info.channels, written / info.channels, written });
}

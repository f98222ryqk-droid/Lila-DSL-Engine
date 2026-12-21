//! Standalone probe for the Slice 14d-1 Ogg Opus header/TOC parser.
//! Usage: opus_probe <file.opus>
//! Prints header, packet and granule facts as plain lines.
//! On failure prints error[E_OPUS_*|E_OGG_*] to stderr and exits 1.

const std = @import("std");
const opus = @import("opus.zig");

fn fail(err: anyerror) noreturn {
    std.debug.print("error[{s}]: {s}\n", .{ opus.errorName(err), @errorName(err) });
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        std.debug.print("usage: opus_probe <file.opus>\n", .{});
        std.process.exit(2);
    }
    const dir = std.Io.Dir.cwd();
    const data = dir.readFileAlloc(io, args[1], alloc, .limited(16 * 1024 * 1024)) catch |e| {
        std.debug.print("error[E_OPUS_BAD_FILE]: cannot read '{s}': {s}\n", .{ args[1], @errorName(e) });
        std.process.exit(1);
    };
    const r = opus.parse(data) catch |e| fail(e);
    std.debug.print("version={d}\n", .{r.version});
    std.debug.print("channels={d}\n", .{r.channels});
    std.debug.print("pre_skip={d}\n", .{r.pre_skip});
    std.debug.print("input_sample_rate={d}\n", .{r.input_rate});
    std.debug.print("output_gain={d}\n", .{r.output_gain});
    std.debug.print("mapping_family={d}\n", .{r.mapping_family});
    std.debug.print("stream_count={d}\n", .{r.stream_count});
    std.debug.print("coupled_count={d}\n", .{r.coupled_count});
    std.debug.print("vendor_len={d}\n", .{r.vendor_len});
    std.debug.print("comment_count={d}\n", .{r.comment_count});
    std.debug.print("pages={d}\n", .{r.pages});
    std.debug.print("packets={d}\n", .{r.packets});
    std.debug.print("total_frames_48k={d}\n", .{r.total_frames});
    std.debug.print("toc_config={d}\n", .{r.toc_config});
    std.debug.print("first_granule={d}\n", .{r.first_granule});
    std.debug.print("last_granule={d}\n", .{r.last_granule});
}

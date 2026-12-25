//! LILA native runner: loads a .libyte, runs the game with a scripted
//! autopilot (deterministic), dumps a WAV of the audio path.
//!
//! v66 — the CPU raster is RETIRED. Rendering is GPU-only (Mosaic hosts:
//! WebGL in the browser, wgpu native, Unity/Unreal bridges — the minimum
//! target is integrated graphics); this runner is a HEADLESS determinism
//! harness: state hashes, movies, WAV — no pixels. The four fb-only
//! fidelity knobs (gamma/sky/dither/vignette) are host-ABI state that GPU
//! hosts apply through their own shader arms (lila_render_knobs ABI); the
//! runner has no renderer to apply them, so it exposes no flags for them.
//!
//! v9 — the Deterministic Dream Stack. Because the whole engine state is
//! one flat memory image, these are all the SAME primitive at different
//! points in time:
//!   --rewind N        bit-exact time travel + timeline fork (Braid/GGPO)
//!   --record FILE     input + per-frame state-hash chain (a "movie")
//!   --replay FILE     re-simulate a movie, verify the hash chain (TAS/netcode)
//!   --patch FILE@F    deterministic mid-run hot-swap, state preserved (live coding)
//!   --snapshot F@F    full 2MB save-state file (save anywhere, instantly)
//!   --load FILE       boot from a save-state and continue
//!   --profile         per-system wall-clock profiler (Insights-lite)
//!   --watch           interactive polling hot-reload (unchanged)
//!   --zbuffer/--no-zbuffer   3D depth knob (painter's vs per-pixel Z)
//!   --light3d/--fog3d       v16 STREAM-content knobs (vertex colors)
//!   --preset cinematic|retro  stream-profile presets (light+fog on / off)
//!   --shadows         the sun casts a shadow (Q18 — OFF by default: it moves
//!                     every lit pixel law; --corrupt-shadow is the gate's teeth)
//!   --movie FILE      replay one hex input mask per frame (text; no autopilot)
//!   --state-hash-abi  the ABI's lila_state_hash() value (tt.stateHash(ADDR_FRAME))
//!   --no-audio        the host does not pull sound (the audio plane stays zero —
//!                     the wasm-tier comparison; --state-hash keeps frames-1)

const std = @import("std");
const Io = std.Io;
const c = @import("core.zig");
const cfg = @import("engine_config.zig");
const engine = @import("engine.zig");
const ent = @import("entity.zig");
const audio = @import("audio.zig");
const audio_sink = @import("audio_sink.zig");
const tt = @import("timetravel.zig");
const asset = @import("asset.zig"); // v24: the no-hash content plane (P24 plane split)
// v20 dream: the cartridge plays itself (self-play search + branch evidence)
const dream = @import("dream.zig");
const cover = @import("cover.zig");
const codec = @import("movie_codec.zig");
const input_actions = @import("input_actions.zig"); // Slice 2a: host raw-device shim
const tables = @import("tables.zig");
// v23.10 whole-game AOT: the bridge that installs compiled Tier-0 fn
// tables into the live VM (same module the .so hosts link).
const bridge = @import("lila_aot_bridge.zig");
// v78 OPT_RENDER Staged-B: the analytic draw plane (outside c.mem — the
// movie's hash chain deliberately does NOT cover it; --dump-drawq is the
// tier differential's plane leg: the interpreter and --aot runs dump
// byte-identical plane images).
const drawq_plane = @import("drawq_plane.zig");
// ...and the engine C API module — the AOT object references its exported
// leaf services (lila_global_read/write, ...). aot_all.zig compiles the
// same pair into the .so; here the pair lands in the game executable.
comptime {
    _ = @import("lila_c.zig");
}

// ---- v23.10 ABI v3: weak-linked AOT accessors ------------------------------
//
// A game binary built by scripts/build_game.sh links lila_aot.o (compiled
// Tier-0 fns) into THIS executable; the generic runner links nothing. The
// accessors are FUNCTION symbols — a weak-undefined function reliably
// reads as address 0 (a weak-undefined DATA symbol may land at a non-null
// .bss address, which the v23.10 link probe measured), so "absent" is a
// clean null check instead of a crash.
const aot_init_sym = @extern(*const fn () callconv(.c) void, .{ .name = "lila_aot_init", .linkage = .weak });
const aot_table_ptr_sym = @extern(*const fn () callconv(.c) ?[*]const ?bridge.LilaFn, .{ .name = "lila_aot_table_ptr", .linkage = .weak });
const aot_table_len_sym = @extern(*const fn () callconv(.c) u32, .{ .name = "lila_aot_table_len", .linkage = .weak });
const aot_cart_hash_sym = @extern(*const fn () callconv(.c) u64, .{ .name = "lila_aot_cart_hash", .linkage = .weak });

/// v26.5: the FNV-1a mirror moved to core.zig (c.fnv1a64) — the engine
/// stamps c.cart_hash at init, the bridge guard compares against it, and
/// this local copy was a third lockstep surface waiting to drift.

/// Human-readable loader error names (mirrors core.zig error codes).
fn checkLuaError() void {
    const vm = @import("vm.zig");
    if (vm.luaErrorPending()) {
        vm.reportUncaughtLuaError();
        std.process.exit(1);
    }
}

fn errName(rc: i32) []const u8 {
    return switch (rc) {
        0 => "ok",
        -1 => "bad magic (not a .libyte)",
        -2 => "unsupported .libyte version",
        -3 => "file larger than the staging buffer",
        -4 => "truncated file",
        -5 => "corrupt huffman stream",
        -6 => "bad header",
        -7 => "LIMIT: game needs more entity slots than this engine build provides (capacity > MAX_ENT)",
        -8 => "LIMIT: too many functions",
        -9 => "LIMIT: too many dispatch tables",
        -10 => "LIMIT: too many scenes",
        -11 => "LIMIT: too many texts",
        -12 => "LIMIT: too many sprites",
        -13 => "LIMIT: sprite too dense (>128 verts)",
        -14 => "LIMIT: too many music tracks",
        -15 => "LIMIT: too many sfx programs",
        -16 => "LIMIT: too many anims",
        -17 => "LIMIT: too many typed fields",
        -18 => "LIMIT: constant pool exhausted",
        -19 => "LIMIT: instruction budget exceeded",
        -20 => "LIMIT: spawn tf-list pool exhausted",
        -21 => "LIMIT: more entity types than this build provides (raise max_types)",
        -22 => "LIMIT: more FSM tables than this build carries (v8)",
        -23 => "LIMIT: arrays exceed this build's planes (v11)",
        else => "unknown error",
    };
}

const FPS: u32 = 60;
const SR: u32 = 44100;
const SAMPLES_PER_FRAME: u32 = SR / FPS; // 735

// G0.3: the raw movie is versioned. The magic "LIR2" denotes the versioned
// LAYOUT (magic | u32 version | u32 frames | 12B/frame); the version word
// discriminates generations:
//   v1 (magic "LIR1")  legacy pre-version layout (count at offset 4) — read
//                      forever via the compat shim
//   v2                  hashes are the v1-v24 FULL-IMAGE Wyhash
//                      (timetravel.stateHashLegacy)
//   v3 (current)       hashes are the v25 INCREMENTAL TWO-LEVEL MERKLE chain
//                      (timetravel.stateHash — write-tracked dirty pages).
// v25 moved the chain DEFINITION (a stream hash cannot be updated in place
// for scattered stores), so replay must verify old movies against the
// definition that recorded them: the G0.3 doctrine, applied to hashes.
const MOVIE_MAGIC = "LIR2";
const MOVIE_MAGIC_V1 = "LIR1"; // legacy: no version field
const MOVIE_VERSION = 3;
const MOVIE_VERSION_RAW = 4; // Slice 2a: v3 + 23 raw device words per frame
const MOVIE_VERSION_LEGACY_HASH = 2; // v1..v2: full-image Wyhash chains

const ScriptFn = *const fn (frame: u32) u32;

/// Autopilot: a plausible play session — thrust, rotate, fire in bursts,
/// venturing around the arena so waves spawn and kills happen.
fn autopilot(frame: u32) u32 {
    var m: u32 = 0;
    const phase = frame % 600;
    if (phase < 240) m |= 1 << 2; // up (thrust) for 4s
    if ((frame / 45) % 2 == 0) m |= 1 << 0; // left pulses
    if ((frame / 67) % 3 == 0) m |= 1 << 1; // right pulses
    if (phase > 60 and (frame % 9) < 5) m |= 1 << 3; // fire bursts
    return m;
}

/// "file@frame" -> { path, frame } (frame omitted -> null)
const AtArg = struct { path: []const u8, frame: ?u32 };
fn parseAt(arg: []const u8) AtArg {
    if (std.mem.lastIndexOfScalar(u8, arg, '@')) |at| {
        const f = std.fmt.parseInt(u32, arg[at + 1 ..], 10) catch null;
        return .{ .path = arg[0..at], .frame = f };
    }
    return .{ .path = arg, .frame = null };
}

/// Typed-field indices SHIFT whenever an entity gains/loses a field — the
/// runner used to hardcode score's tf index and silently read Particle.hue
/// after the schema grew. Look globals up by position instead: the first
/// global tf (ent==0xFF) is `score` by declaration order.
fn firstGlobalTf() u32 {
    var tf: u32 = 0;
    while (tf < c.n_tfs) : (tf += 1) {
        if (c.tfEnt(tf) == 0xFF) return tf;
    }
    return 0;
}

/// Nth typed field (declaration order) of entity type `t`. 0xFFFFFFFF if absent.
fn entTf(t: u32, ordinal: u32) u32 {
    var tf: u32 = 0;
    var n: u32 = 0;
    while (tf < c.n_tfs) : (tf += 1) {
        if (c.tfEnt(tf) == t) {
            if (n == ordinal) return tf;
            n += 1;
        }
    }
    return 0xFFFFFFFF;
}

/// Fixed fields in a wrap world are stored in the 17-bit wrap domain
/// (negative velocities appear as ~131000 unsigned). Sign-convert for
/// human-readable kinematics.
fn signed17(v: i32) i32 {
    if (v > 65535) return v - 131072;
    return v;
}

fn wavHeader(buf: []u8, n_samples: u32) void {
    @memset(buf, 0);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + n_samples * 2, .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, buf[22..24], 1, .little); // mono
    std.mem.writeInt(u32, buf[24..28], SR, .little);
    std.mem.writeInt(u32, buf[28..32], SR * 2, .little);
    std.mem.writeInt(u16, buf[32..34], 2, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], n_samples * 2, .little);
}

/// Slice D1: 44.1 kHz 16-bit STEREO WAV header (4 bytes per frame).
fn wavHeaderStereo(buf: []u8, n_frames: u32) void {
    @memset(buf, 0);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + n_frames * 4, .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, buf[22..24], 2, .little); // stereo
    std.mem.writeInt(u32, buf[24..28], SR, .little);
    std.mem.writeInt(u32, buf[28..32], SR * 4, .little);
    std.mem.writeInt(u16, buf[32..34], 4, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], n_frames * 4, .little);
}

fn wavHeaderStereo48(buf: []u8, n_frames: u32) void {
    @memset(buf, 0);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + n_frames * 4, .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little);
    std.mem.writeInt(u16, buf[22..24], 2, .little);
    std.mem.writeInt(u32, buf[24..28], 48000, .little);
    std.mem.writeInt(u32, buf[28..32], 48000 * 4, .little);
    std.mem.writeInt(u16, buf[32..34], 4, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], n_frames * 4, .little);
}

// Slice D2 live playback: dynamically load libasound.so.2 so the build has
// no link dependency on ALSA. Adds one WASAPI/ALSA-agnostic path here (open
// default playback, set 44.1 kHz stereo S16_LE params, write 512-frame stereo
// blocks with snd_pcm_writei). Missing library/symbol/device returns null so
// the caller prints the reason and falls back to out/mix.wav.
const LiveAudioOut = struct {
    lib: std.DynLib,
    handle: ?*anyopaque,
    writei: *const fn (?*anyopaque, [*]const u8, c_ulong) callconv(.c) c_long,
    prepare: ?*const fn (?*anyopaque) callconv(.c) c_int,
    drain: ?*const fn (?*anyopaque) callconv(.c) c_int,
    close_fn: *const fn (?*anyopaque) callconv(.c) c_int,
    sent: u32 = 0,
};

fn openLiveAudio() ?LiveAudioOut {
    var lib = std.DynLib.open("libasound.so.2") catch {
        std.debug.print("live audio: libasound.so.2 not found; falling back to out/mix.wav\n", .{});
        return null;
    };
    const OpenFn = *const fn ([*:0]const u8, *?*anyopaque, c_int, c_int) callconv(.c) c_int;
    const SetFn = *const fn (?*anyopaque, c_int, c_int, c_uint, c_uint, c_int, c_uint) callconv(.c) c_int;
    const WriteFn = *const fn (?*anyopaque, [*]const u8, c_ulong) callconv(.c) c_long;
    const CloseFn = *const fn (?*anyopaque) callconv(.c) c_int;
    const PrepFn = *const fn (?*anyopaque) callconv(.c) c_int;
    const StrFn = *const fn (c_int) callconv(.c) [*:0]const u8;
    const open_f = lib.lookup(OpenFn, "snd_pcm_open") orelse {
        std.debug.print("live audio: libasound has no snd_pcm_open; falling back to out/mix.wav\n", .{});
        lib.close();
        return null;
    };
    const set_f = lib.lookup(SetFn, "snd_pcm_set_params") orelse {
        std.debug.print("live audio: libasound has no snd_pcm_set_params; falling back to out/mix.wav\n", .{});
        lib.close();
        return null;
    };
    const write_f = lib.lookup(WriteFn, "snd_pcm_writei") orelse {
        std.debug.print("live audio: libasound has no snd_pcm_writei; falling back to out/mix.wav\n", .{});
        lib.close();
        return null;
    };
    const close_f = lib.lookup(CloseFn, "snd_pcm_close") orelse {
        std.debug.print("live audio: libasound has no snd_pcm_close; falling back to out/mix.wav\n", .{});
        lib.close();
        return null;
    };
    const err_f = lib.lookup(StrFn, "snd_strerror");
    var handle: ?*anyopaque = null;
    // SND_PCM_STREAM_PLAYBACK = 0, blocking mode = 0, device "default".
    const orc = open_f("default", &handle, 0, 0);
    if (orc < 0 or handle == null) {
        const msg: [*:0]const u8 = if (err_f) |ef| ef(orc) else "unknown";
        std.debug.print("live audio: snd_pcm_open(default) failed rc={d} ({s}); falling back to out/mix.wav\n", .{ orc, std.mem.span(msg) });
        lib.close();
        return null;
    }
    // SND_PCM_FORMAT_S16_LE = 2, SND_PCM_ACCESS_RW_INTERLEAVED = 3,
    // 2 channels, 44100 Hz, soft_resample = 1, latency 100 ms.
    const src = set_f(handle, 2, 3, 2, 44100, 1, 100000);
    if (src < 0) {
        const msg: [*:0]const u8 = if (err_f) |ef| ef(src) else "unknown";
        std.debug.print("live audio: snd_pcm_set_params failed rc={d} ({s}); falling back to out/mix.wav\n", .{ src, std.mem.span(msg) });
        _ = close_f(handle);
        lib.close();
        return null;
    }
    std.debug.print("live audio: ALSA default opened (44100 Hz stereo S16_LE, 512-frame blocks)\n", .{});
    return .{
        .lib = lib,
        .handle = handle,
        .writei = write_f,
        .prepare = lib.lookup(PrepFn, "snd_pcm_prepare"),
        .drain = lib.lookup(PrepFn, "snd_pcm_drain"),
        .close_fn = close_f,
    };
}

fn liveWriteFrames(l: *LiveAudioOut, lch: []const i16, rch: []const i16, start: u32, count: u32) bool {
    var buf: [512 * 2]i16 = undefined;
    var k: u32 = 0;
    while (k < count) : (k += 1) {
        const idx: usize = @as(usize, start) + @as(usize, k);
        buf[@as(usize, k) * 2] = lch[idx];
        buf[@as(usize, k) * 2 + 1] = rch[idx];
    }
    const base: [*]const u8 = @ptrCast(&buf);
    var done: u32 = 0;
    while (done < count) {
        const n = l.writei(l.handle, base + @as(usize, done) * 4, @intCast(count - done));
        if (n > 0) {
            done += @intCast(n);
        } else if (n == -32) { // -EPIPE: underrun, prepare and retry
            if (l.prepare) |pf| _ = pf(l.handle);
        } else {
            return false;
        }
    }
    return true;
}

fn feedLiveAudio(l: *LiveAudioOut, total: u32) bool {
    if (total <= l.sent) return true;
    while (total - l.sent >= 512) {
        if (!liveWriteFrames(l, audio.d2OutL(), audio.d2OutR(), l.sent, 512)) return false;
        l.sent += 512;
    }
    return true;
}

fn closeLiveAudio(l: *LiveAudioOut) void {
    if (l.drain) |df| _ = df(l.handle);
    _ = l.close_fn(l.handle);
    l.lib.close();
}

fn fnLabel(buf: []u8, i: u32) []const u8 {
    return switch (c.fnKind(i)) {
        c.FN_INIT => "init",
        c.FN_UPDATE0 => "update0 (global)",
        c.FN_UPDATEENT => std.fmt.bufPrint(buf, "update[type {d}]", .{c.fnEntity(i)}) catch "?",
        c.FN_DRAW0 => "draw0 (global)",
        c.FN_DRAWENT => std.fmt.bufPrint(buf, "draw[type {d}]", .{c.fnEntity(i)}) catch "?",
        else => "?",
    };
}

// B3: TEXBENCH uses the thread CPU clock so host scheduler preemption on the
// shared VM does not turn a 2 ms wall sample into a 4-6 ms outlier.  The
// thresholds are unchanged; this still times one renderFrame per sample and
// reports the median of 5 samples.
fn benchNowNs() u64 {
    if (comptime @import("builtin").target.cpu.arch.isWasm()) return 0;
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.THREAD_CPUTIME_ID, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn domStateArray() ?u32 {
    const dom = @import("dom_webgl.zig");
    const n = @min(c.n_arrs, c.MAX_ARRS);
    const mag: u32 = @bitCast(@as(f32, dom.MAGIC));
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (c.arr_ent[i] == 0xFF and c.arr_wide[i] == 1 and c.arr_cap[i] == dom.STATE_CAP) {
            if (c.rd32(c.garrElem(i, dom.HDR + 0)) == mag) return i;
        }
    }
    return null;
}

fn domAuxArray() ?u32 {
    const aux = @import("dom_2d.zig");
    const n = @min(c.n_arrs, c.MAX_ARRS);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (c.arr_ent[i] == 0xFF and c.arr_wide[i] == 1 and c.arr_cap[i] == aux.AUX_CAP) {
            if (c.rd32(c.garrElem(i, 0)) == @as(u32, @bitCast(aux.MAGIC)) and
                c.rd32(c.garrElem(i, 1)) == @as(u32, @bitCast(aux.MAGIC2))) return i;
        }
    }
    return null;
}

fn domFramePpm(arena: std.mem.Allocator, sid: u32) ![]u8 {
    const dom = @import("dom_webgl.zig");
    const w: u32 = dom.W;
    const h: u32 = dom.H;
    const rgb = try arena.alloc(u8, @as(usize, w) * h * 3);
    var i: u32 = 0;
    while (i < w * h) : (i += 1) {
        var ch: u32 = 0;
        while (ch < 3) : (ch += 1) {
            const raw = c.rd32(c.garrElem(sid, i * 4 + ch));
            const v: f32 = @bitCast(raw);
            const cl = std.math.clamp(v, 0.0, 255.0);
            rgb[@as(usize, i) * 3 + ch] = @intFromFloat(@round(cl));
        }
    }
    const hdr = try std.fmt.allocPrint(arena, "P6\n{d} {d}\n255\n", .{ w, h });
    return std.mem.concat(arena, u8, &.{ hdr, rgb });
}

const InputKeyEv = struct {
    frame: u32,
    bit: u7,
    down: bool,
};

fn parseDeviceWord(tok: []const u8) !u32 {
    if (tok.len == 0) return error.BadDeviceWord;
    if (tok[0] == '-') {
        const v = try std.fmt.parseInt(i64, tok, 10);
        if (v < -2147483648 or v > 2147483647) return error.BadDeviceWord;
        return @bitCast(@as(i32, @intCast(v)));
    }
    if (tok.len > 2 and tok[0] == '0' and (tok[1] == 'x' or tok[1] == 'X')) {
        return std.fmt.parseInt(u32, tok[2..], 16);
    }
    return std.fmt.parseInt(u32, tok, 10);
}

const JsEvent = struct {
    frame: u32 = 0,
    op: u8 = 0, // 0 click, 1 setvalue, 2 scroll
    sel: [64]u8 = [_]u8{0} ** 64,
    sel_len: usize = 0,
    val: [1024]u8 = [_]u8{0} ** 1024,
    val_len: usize = 0,
    delta: f32 = 0,
};
var js_events: [128]JsEvent = undefined;
var js_event_n: usize = 0;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena: std.mem.Allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var in_path: []const u8 = "game.libyte";
    var frames: u32 = 600;
    var audio_render_path: ?[]const u8 = null;
    var audio_sink_spec: ?[]const u8 = null;
    var ogg_decode_out: ?[]const u8 = null;
    var audio_render_samples: std.ArrayList(u8) = .empty;
    var coin_max_n: u32 = 0;
    var coin_max_f: u32 = 0;
    var watch = false;
    var sram_path: ?[]const u8 = null; // v7: persistence file (opt-in keeps traces deterministic)
    var rewind_n: u32 = 0;
    var record_path: ?[]const u8 = null;
    var hashes_path: ?[]const u8 = null;
    var replay_path: ?[]const u8 = null;
    var patch_path: ?[]const u8 = null;
    // --movie <path>: replay one input mask per frame from a human-readable
    // text file (hex u32 per line, '#' comments). The mask is written to
    // ADDR_INPUT verbatim — no autopilot, and NO seed mixing, so a guest that
    // reads the same file writes the same word. Unused past the last line.
    var movie_path: ?[]const u8 = null;
    // Slice 2a: native input shims — raw device stream (`--device`) and
    // scripted keyboard events (`--keys`). Both write the hidden raw pool.
    var device_path: ?[]const u8 = null;
    var keys_path: ?[]const u8 = null;
    // --probe-pixel X@Y: name the row, the world hit and the visibility of ONE
    // pixel (Q18's proof tool; composes the same rows the picture uses).
    var probe_pixel_on = false;
    var probe_pixel_at: u32 = 0;
    var patch_at: u32 = 0xFFFFFFFF;
    var snap_path: ?[]const u8 = null;
    var snap_at: u32 = 0xFFFFFFFF;
    var noauto = false;
    // --no-audio: the host does not pull the sound this frame. The audio plane
    // (A_DEC_LEN/A_DEC_POS/A_HALF, audio.zig) is INSIDE c.mem and therefore
    // inside the state hash, so a host that never pulls (the wasm tier, unless
    // the page asks lila_audio_fill) can only equal a runner that never pulls.
    // Default OFF: every existing gate and hash keeps the pull.
    var no_audio = false;
    var s3_no_textures = false;
    var s3_no_shadows = false;
    var s3_no_hud = false;
    var s3_off_audio = false;
    var s3_sab_tex = false;
    var s3_sab_shadow = false;
    var s3_sab_hud = false;
    var s3_sab_audio = false;
    var load_path: ?[]const u8 = null;
    var profile = false;
    // v23.10 whole-game AOT: install the linked-in compiled fn table after
    // the cart loads (guarded by the cart-hash + fn-count checks below)
    var aot_flag = false;
    // v69: A/B flag for the superoperator fusion — re-decode the loaded
    // cart UNFUSED after init (the debugger-parity decode; identical
    // semantics by the test_predecode differential, so this flag exists
    // for perf bisection and engine bring-up only).
    var decode_unfused = false;
    var aot_on = false;
    // v10: --threads 1 disables the parallel-group workers; --net2 runs the
    // GGPO-style rollback harness
    var net2_frames: u32 = 0;
    var threads_flag: ?u32 = null;
    // v19: forgepack tables (execution-as-data) + argument mining
    var tables_path: ?[]const u8 = null;
    var mine_list_path: ?[]const u8 = null;
    var mine_out_path: ?[]const u8 = null;
    // v20 dream: self-play search + entropy-coded replay
    var dream_path: ?[]const u8 = null;
    var replayz_path: ?[]const u8 = null;
    // v78: --dump-drawq FILE — serialize the LAST frame's analytic draw
    // plane (slot table + every row, raw 24 B each). The plane lives
    // outside c.mem, so the state-hash chain cannot pin it; this dump is
    // the byte-exact handle the --render tier differential compares.
    var dump_drawq_path: ?[]const u8 = null;
    var probe_flag = false; // v92: --probe prints animprobe/drawprobe/animdbg
    // v85: --ppm FILE — the LAST frame through the PRESENT tail (the
    // analytic coverage AA, the penumbra shadows, the glow-as-light
    // fill, the filmic ACES + Bayer dither): the game's own drawq plane
    // -> the bridge's tiles -> present.frame -> P6. THE SCREENSHOT.
    var ppm_path: ?[]const u8 = null;
    var js_ppm_path: ?[]const u8 = null;
    var js_ppm_at: u32 = 150;
    var js_ppm_sample_list: [32]u32 = undefined;
    var js_ppm_sample_n: usize = 0;
    var js_events_path: ?[]const u8 = null;
    var js_dom_dump = false;
    var js_dump_sample_list: [4096]u32 = undefined;
    var js_dump_sample_n: usize = 0;
    // B1/B2 textured-mesh gate knobs: --tex-ppm FILE renders the last captured
    // frame through the texture rasterizer; --tex-flat disables sampling;
    // --tex-bench times 5 renders; the corrupt switches are teeth.
    var tex_ppm_path: ?[]const u8 = null;
    var tex_flat = false;
    var tex_bench = false;
    var corrupt_uv = false;
    var corrupt_atlas_sample = false;
    var corrupt_perspective = false;
    var corrupt_mip_level = false;
    var corrupt_lod_tri = false;
    var corrupt_scene_tile = false;
    // Slice C1 dynamic-label gate knobs: --corrupt-str-len / --corrupt-str-int
    // are teeth; --hud-pin prints the glyph-plane checksum; --hud-bench times
    // drawLabelGlyphs on a static vs a dynamic label entity.
    var corrupt_str_len = false;
    var corrupt_str_int = false;
    // Slice 2b UI controls gate tooth: bypass the scroll clamp on purpose.
    var corrupt_ui_clamp = false;
    var hud_pin = false;
    var hud_bench = false;
    // Slice C2 text gate knobs: teeth + per-variant draw bench.
    var corrupt_hud_glyph = false;
    var corrupt_hud_scale = false;
    var hud_text_bench = false;
    // Slice C3 carhud gate knobs: HUD-off cost baseline + two teeth.
    var hud_off = false;
    var corrupt_carhud_speed = false;
    var corrupt_carhud_anchor = false;
    var carhud_bench = false;
    // Slice D1 audio mixer gate knobs: --mix-wav writes out/mix.wav,
    // --audio-bench times 5 one-second (60 x 735-frame) renders, and the
    // corrupt switches are the gate's sabotage teeth.
    var mix_wav = false;
    var audio_bench = false;
    var audio_spatial_bench = false;
    var corrupt_audio_gain = false;
    var corrupt_audio_loop = false;
    var corrupt_audio_listener_right = false;
    var corrupt_audio_atten = false;
    // Slice E1 soft-shadow opt-in, teeth and cost bench.
    var soft_shadows_flag = false;
    var all_casters_flag = false;
    var corrupt_caster_cap = false;
    var corrupt_mesh_radius = false;
    var casters_bench = false;
    var corrupt_softshadow_penumbra = false;
    var corrupt_softshadow_blocker = false;
    var corrupt_tile_cull = false;
    var corrupt_bbox_cull = false;
    var corrupt_tap_reuse = false;
    var softshadow_bench = false;
    var audio_no_occlusion = false;
    // Slice D2 live playback: --play-audio opens the default ALSA output and
    // streams the mix in 512-frame blocks while the cart runs. Failure to
    // open a device prints why and falls back to the WAV path (out/mix.wav).
    var live_audio = false;
    var tex_profile = false;
    var tex_mip_map_path: ?[]const u8 = null;
    var tex_sample_map_path: ?[]const u8 = null;
    var tex_dump_atlas_path: ?[]const u8 = null;
    // v93 slice 8: --stream-hash prints a digest of the LAST frame's draw
    // stream (count + FNV-1a over the 14-byte verts). It is the PICTURE
    // summary the alpha gate compares: two runs with the same flag must give
    // the same digest, and a blend rate must change it.
    var stream_hash_flag = false;
    // v94 slice 6: turbo_rush boots through MOSAIC only. `--boot` selects the
    // path; the old pass-through is a named refusal, never a fallback.
    var boot_opt: ?[]const u8 = null;
    var shade_probe_flag: bool = false;
    var phys_probe_flag: bool = false;
    // A2 physics gate knobs: --phys-cap N shrinks the world (1..=4096);
    // --corrupt-phys-normal / --corrupt-phys-order are the gate's sabotage
    // switches. The runner prints SABOTAGE <name> landed|missed after the run.
    var phys_cap: u32 = 0;
    var phys_cap_set = false;
    var corrupt_phys_normal = false;
    var corrupt_phys_order = false;
    var corrupt_phys_restitution = false;
    var corrupt_phys_sweep = false;
    var corrupt_phys_joint_limit = false;
    var corrupt_phys_manifold = false;
    var corrupt_phys_warmstart = false;
    var corrupt_phys_capsule_normal = false;
    var corrupt_phys_capsule_order = false;
    var corrupt_phys_suspension = false;
    var corrupt_phys_throttle = false;
    var corrupt_phys_capsule_roll = false;
    var corrupt_nav_avoid = false;
    var corrupt_skel_blend = false;
    var nav_probe_flag = false;
    var phys_body_cap: u32 = 0;
    var phys_body_cap_set = false;
    var row_probe_after_flag: bool = false;
    var seed: u64 = 0;
    var state_hash_flag = false;
    var hit_hash_flag = false;
    // --state-hash-abi: print the hash the ABI export `lila_state_hash`
    // returns — tt.stateHash(ADDR_FRAME), i.e. the POST-frame counter. The
    // --state-hash chain uses the pre-increment loop index instead
    // (tt.stateHash(frames-1)); both hash the same 2MB image and differ only
    // in that 4-byte argument, which is why a wasm guest (whose only readout
    // is the ABI export) needs this flag to compare equal.
    var state_hash_abi_flag = false;
    var timings_flag = false;
    var ppm_dir: ?[]const u8 = null;
    // R1: the render bench — compose EVERY frame and time the plane's stages.
    // Measurement only: it writes no PPM and no hashed byte (see
    // turbo_boot.printBench).
    var bench_render = false;
    var dump_rowids = false; // R3: write the winning row of every pixel
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--frames") and i + 1 < args.len) {
            i += 1;
            frames = std.fmt.parseInt(u32, args[i], 10) catch 600;
        } else if (std.mem.eql(u8, args[i], "--audio-render") and i + 1 < args.len) {
            i += 1;
            audio_render_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--audio-sink") and i + 1 < args.len) {
            i += 1;
            audio_sink_spec = args[i];
        } else if (std.mem.eql(u8, args[i], "--ogg-decode-out") and i + 1 < args.len) {
            i += 1;
            ogg_decode_out = args[i];
        } else if (std.mem.eql(u8, args[i], "--substeps") and i + 1 < args.len) {
            // v93 slice 7: N fixed update steps per frame (default 1).
            i += 1;
            const n = std.fmt.parseInt(u32, args[i], 10) catch 1;
            @import("substep.zig").substep(n);
        } else if (std.mem.eql(u8, args[i], "--handler-table") and i + 1 < args.len) {
            // v93 slice 8: choose the dispatch table ONCE, at load.
            i += 1;
            const t = @import("tailcall.zig");
            if (std.mem.eql(u8, args[i], "tail")) t.select(.tail) else t.select(.base);
        } else if (std.mem.eql(u8, args[i], "--alpha") and i + 1 < args.len) {
            // v93 slice 8: display rate for the fixed-step alpha blend.
            i += 1;
            const n = std.fmt.parseInt(u16, args[i], 10) catch 0;
            @import("alpha.zig").setRate(n);
        } else if (std.mem.eql(u8, args[i], "--audio-v2")) {
            // v93 slice 8: one-way sfx queue (the game never waits).
            @import("audio_queue.zig").enabled = true;
        } else if (std.mem.eql(u8, args[i], "--threads") and i + 1 < args.len) {
            i += 1;
            threads_flag = std.fmt.parseInt(u32, args[i], 10) catch 0;
        } else if (std.mem.eql(u8, args[i], "--net2") and i + 1 < args.len) {
            i += 1;
            net2_frames = std.fmt.parseInt(u32, args[i], 10) catch 300;
        } else if (std.mem.eql(u8, args[i], "--phys-cap") and i + 1 < args.len) {
            i += 1;
            phys_cap = std.fmt.parseInt(u32, args[i], 10) catch 0;
            phys_cap_set = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-normal")) {
            corrupt_phys_normal = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-order")) {
            corrupt_phys_order = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-restitution")) {
            corrupt_phys_restitution = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-sweep")) {
            corrupt_phys_sweep = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-nav-avoid")) {
            corrupt_nav_avoid = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-skel-blend")) {
            corrupt_skel_blend = true;
        } else if (std.mem.eql(u8, args[i], "--nav-probe")) {
            nav_probe_flag = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-joint-limit")) {
            corrupt_phys_joint_limit = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-manifold")) {
            corrupt_phys_manifold = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-warmstart")) {
            corrupt_phys_warmstart = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-capsule-normal")) {
            corrupt_phys_capsule_normal = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-capsule-order")) {
            corrupt_phys_capsule_order = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-suspension")) {
            corrupt_phys_suspension = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-throttle")) {
            corrupt_phys_throttle = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-phys-capsule-roll")) {
            corrupt_phys_capsule_roll = true;
        } else if (std.mem.eql(u8, args[i], "--phys-body-cap") and i + 1 < args.len) {
            i += 1;
            phys_body_cap = std.fmt.parseInt(u32, args[i], 10) catch 0;
            phys_body_cap_set = true;
        } else if (std.mem.eql(u8, args[i], "--probe")) {
            probe_flag = true;
        } else if (std.mem.eql(u8, args[i], "--watch")) {
            watch = true;
        } else if (std.mem.eql(u8, args[i], "--sram") and i + 1 < args.len) {
            i += 1;
            sram_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--rewind") and i + 1 < args.len) {
            i += 1;
            rewind_n = std.fmt.parseInt(u32, args[i], 10) catch 0;
        } else if (std.mem.eql(u8, args[i], "--device") and i + 1 < args.len) {
            i += 1;
            device_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--keys") and i + 1 < args.len) {
            i += 1;
            keys_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--movie") and i + 1 < args.len) {
            i += 1;
            movie_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--record") and i + 1 < args.len) {
            i += 1;
            record_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--hashes-out") and i + 1 < args.len) {
            i += 1;
            hashes_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--replay") and i + 1 < args.len) {
            i += 1;
            replay_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--patch") and i + 1 < args.len) {
            i += 1;
            const a = parseAt(args[i]);
            patch_path = a.path;
            patch_at = a.frame orelse 0xFFFFFFFF;
        } else if (std.mem.eql(u8, args[i], "--snapshot") and i + 1 < args.len) {
            i += 1;
            const a = parseAt(args[i]);
            snap_path = a.path;
            snap_at = a.frame orelse 0;
        } else if (std.mem.eql(u8, args[i], "--load") and i + 1 < args.len) {
            i += 1;
            load_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--dream") and i + 1 < args.len) {
            i += 1;
            dream_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--replay-z") and i + 1 < args.len) {
            i += 1;
            replayz_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--dump-drawq") and i + 1 < args.len) {
            i += 1;
            dump_drawq_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--shade-probe")) {
            shade_probe_flag = true;
        } else if (std.mem.eql(u8, args[i], "--phys-probe")) {
            // A1: build the small fixed 3D collision world, run the queries,
            // print counts + checksum. Never enters the frame or c.mem.
            phys_probe_flag = true;
        } else if (std.mem.eql(u8, args[i], "--stream-hash")) {
            stream_hash_flag = true;
        } else if (std.mem.eql(u8, args[i], "--boot") and i + 1 < args.len) {
            i += 1;
            boot_opt = args[i];
        } else if (std.mem.eql(u8, args[i], "--seed") and i + 1 < args.len) {
            i += 1;
            seed = std.fmt.parseInt(u64, args[i], 10) catch 0;
        } else if (std.mem.eql(u8, args[i], "--state-hash-abi")) {
            state_hash_abi_flag = true;
        } else if (std.mem.eql(u8, args[i], "--hit-hash")) {
            hit_hash_flag = true;
        } else if (std.mem.eql(u8, args[i], "--state-hash")) {
            state_hash_flag = true;
        } else if (std.mem.eql(u8, args[i], "--timings")) {
            timings_flag = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-no-hits")) {
            // the gate's corruption lever: the modern caller reports no hit,
            // so the frame must come out blank and the gate must catch it
            @import("turbo_boot.zig").corrupt_no_hits = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-shading")) {
            // the gate's lever: breaks the GGX denominator
            @import("turbo_boot.zig").corrupt_shading = true;
        } else if (std.mem.eql(u8, args[i], "--shade-probe")) {
            // run AFTER every flag is parsed, so --corrupt-shading counts
            shade_probe_flag = true;
        } else if (std.mem.eql(u8, args[i], "--dump-near")) {
            @import("turbo_boot.zig").dump_near = true;
        } else if (std.mem.eql(u8, args[i], "--dbg-rows")) {
            @import("turbo_boot.zig").dbg = true;
        } else if (std.mem.eql(u8, args[i], "--dump-rowids")) {
            // R3: the winning row of every pixel, a file pair a frame (works
            // with --dbg-rows, which fills the ids)
            dump_rowids = true;
        } else if (std.mem.eql(u8, args[i], "--probe-pixel") and i + 1 < args.len) {
            i += 1;
            // "x@y"
            const arg = args[i];
            if (std.mem.indexOfScalar(u8, arg, '@')) |at| {
                const px = std.fmt.parseInt(u32, arg[0..at], 10) catch 0;
                const py = std.fmt.parseInt(u32, arg[at + 1 ..], 10) catch 0;
                probe_pixel_at = (py << 16) | (px & 0xFFFF);
                probe_pixel_on = true;
            }
        } else if (std.mem.eql(u8, args[i], "--shadows")) {
            @import("turbo_boot.zig").shadows = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-shadow")) {
            @import("turbo_boot.zig").shadows = true;
            @import("turbo_boot.zig").corrupt_shadow = true;
        } else if (std.mem.eql(u8, args[i], "--ramp-probe")) {
            @import("turbo_boot.zig").ramp_probe = true;
        } else if (std.mem.eql(u8, args[i], "--coin-box")) {
            // Q14 teeth: the coin keeps its disc rows' colour, the frame draws
            // the OLD axis-aligned bound instead
            @import("turbo_boot.zig").coin_box = true;
        } else if (std.mem.eql(u8, args[i], "--coin-max")) {
            @import("turbo_boot.zig").coin_max = true;
        } else if (std.mem.eql(u8, args[i], "--census")) {
            @import("turbo_boot.zig").census = true;
        } else if (std.mem.eql(u8, args[i], "--car-probe")) {
            // Q15: the same face probe, aimed at the traffic bodies by TOKEN
            @import("turbo_boot.zig").ramp_probe = true;
            @import("turbo_boot.zig").probe_rgba = 0; // any colour: the 7-body palette
            @import("turbo_boot.zig").probe_name = "CAR";
            @import("turbo_boot.zig").probe_err = "E_CAR";
            @import("turbo_boot.zig").probe_token = @import("turbo_boot.zig").TOK_TRAFFIC;
            @import("turbo_boot.zig").probe_per = 0;
        } else if (std.mem.eql(u8, args[i], "--corrupt-car")) {
            @import("turbo_boot.zig").corrupt_car = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-coin")) {
            @import("turbo_boot.zig").corrupt_coin = true;
        } else if (std.mem.eql(u8, args[i], "--coin-probe")) {
            // Q13: the same face probe, aimed at the coin's colour
            @import("turbo_boot.zig").ramp_probe = true;
            @import("turbo_boot.zig").probe_rgba = 0xFFC93CFF;
            @import("turbo_boot.zig").probe_name = "COIN";
            @import("turbo_boot.zig").probe_err = "E_COIN";
            @import("turbo_boot.zig").probe_token = @import("turbo_boot.zig").TOK_COIN;
            @import("turbo_boot.zig").probe_per = 16; // the disc is 16 triangles
        } else if (std.mem.eql(u8, args[i], "--corrupt-ramp")) {
            @import("turbo_boot.zig").corrupt_ramp = true;
        } else if (std.mem.eql(u8, args[i], "--dbg-mesh1")) {
            // STEP 1 probe: mesh triangles vs primitives the arm emits
            @import("turbo_boot.zig").dbg_mesh1 = true;
        } else if (std.mem.eql(u8, args[i], "--mesh-probe")) {
            // measure the DRAWN shape of one coin, one traffic body, one ramp
            @import("turbo_boot.zig").mesh_probe = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-mesh-bound")) {
            // the revert lever: the mesh arm draws the meshlet BOUND again
            @import("turbo_boot.zig").corrupt_mesh_bound = true;
        } else if (std.mem.eql(u8, args[i], "--dbg-mesh-verts") and i + 1 < args.len) {
            i += 1;
            @import("turbo_boot.zig").dbg_mesh_verts = std.fmt.parseInt(i32, args[i], 10) catch -1;
        } else if (std.mem.eql(u8, args[i], "--row-probe-after")) {
            // simulate ONE frame, draw it, then shade the three real rows
            row_probe_after_flag = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-road-colour")) {
            // the gate's lever: every road row colour moves 8 codes
            @import("turbo_boot.zig").corrupt_road_colour = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-glyph")) {
            // v95 the gate's lever: every HUD glyph row still lands, with NO
            // ink in its bits — the text arm must draw nothing
            @import("turbo_boot.zig").corrupt_glyph = true;
        } else if (std.mem.eql(u8, args[i], "--stack-cap") and i + 1 < args.len) {
            // v97 Q8c the gate's lever: shrink the value stack for THIS run, so
            // a cart that passes must be refused BY NAME
            i += 1;
            c.stack_cap = std.fmt.parseInt(u32, args[i], 10) catch 0;
            std.debug.print("DIAG: value stack capped at {d} cells (--stack-cap; engine STACK_SIZE 512)\n", .{c.stack_cap});
        } else if (std.mem.eql(u8, args[i], "--max-solids") and i + 1 < args.len) {
            // v97 the gate's lever: shrink the flat solids cap for THIS run,
            // so a cart that passes at the real cap must be refused BY NAME
            i += 1;
            engine.max_solids_override = std.fmt.parseInt(u32, args[i], 10) catch 0;
            std.debug.print("DIAG: solids cap overridden to {d} (--max-solids; engine MaxSolids {d})\n", .{ engine.solidCap(), engine.MaxSolids });
            } else if (std.mem.eql(u8, args[i], "--area-cap") and i + 1 < args.len) {
            // v97 Q9 the gate's lever: shrink the area-box cap for THIS run, so
            // a cart that passes at the real cap must be refused BY NAME
            i += 1;
            engine.max_areas_override = std.fmt.parseInt(u32, args[i], 10) catch 0;
            std.debug.print("DIAG: area cap overridden to {d} (--area-cap; engine MAX_AREAS {d})\n", .{ engine.areaCap(), engine.MAX_AREAS });

        } else if (std.mem.eql(u8, args[i], "--no-cull")) {
            // R1b identity arm: every row is kept, the same frame otherwise
            @import("turbo_boot.zig").cull_off = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-cull")) {
            // R1b teeth: the row boxes are halved, so the picture must move
            @import("turbo_boot.zig").corrupt_cull = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-bucket")) {
            // R4 teeth: the group buckets lose one group on each side, so rows
            // that can paint are never tested. The picture must move.
            @import("turbo_boot.zig").corrupt_bucket = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-ident-rotor")) {
            // R5 teeth: box rows carry a real rotor and no identity bit, so the
            // general arm runs and the picture must move
            @import("turbo_boot.zig").corrupt_ident_rotor = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-occlusion")) {
            @import("turbo_boot.zig").occl_off = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-exact-box")) {
            // R8 teeth: the box screen box is built from half extents, so rows
            // are culled that can paint and the picture must move
            @import("turbo_boot.zig").corrupt_exact_box = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-blob-grid")) {
            // R7 teeth: every blob footprint loses one cell each side, so a body
            // is missing from a cell its blob reaches and pixels must move
            @import("turbo_boot.zig").corrupt_blob_grid = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-bloom-tiles")) {
            // R5 teeth: half the bloom points never enter a tile
            @import("turbo_boot.zig").corrupt_bloom_tiles = true;
        } else if (std.mem.eql(u8, args[i], "--bench-skip-winner")) {
            // R8 bench lever: the winner pick loop after the kernel call leaves
            @import("turbo_boot.zig").bench_skip_winner = true;
            std.debug.print("DIAG: winner loop skipped (--bench-skip-winner; the picture is not the cart's)\n", .{});
        } else if (std.mem.eql(u8, args[i], "--probe-quad")) {
            // R10 measurement: both quadratic root forms on the frame's real
            // rows and rays. Counts only; it never touches a pixel.
            @import("turbo_boot.zig").probe_quad = true;
        } else if (std.mem.eql(u8, args[i], "--probe-quad-same")) {
            // teeth for leg 2p: forces the two root forms equal, so the counts
            // must collapse to zero and the leg's criterion must reject it.
            @import("turbo_boot.zig").probe_quad = true;
            @import("turbo_boot.zig").probe_quad_same = true;
        } else if (std.mem.eql(u8, args[i], "--bench-render")) {
            bench_render = true;
            @import("turbo_boot.zig").bench_on = true;
        } else if (std.mem.eql(u8, args[i], "--bench-mesh-time")) {
            // R2: a clock pair around every mesh-arm call, so the arm can be
            // timed on its own (the pair is 150 ns against the call's 180)
            @import("turbo_boot.zig").bench_mesh_time = true;
        } else if (std.mem.eql(u8, args[i], "--bench-skip-mesh")) {
            // R2 bench lever: the mesh rows leave the paint loop, so the
            // kernel stage can be measured with and without them. The picture
            // is WRONG with this on; it is a measurement, not a mode.
            @import("turbo_boot.zig").bench_skip_mesh = true;
            std.debug.print("DIAG: mesh rows skipped in the paint loop (--bench-skip-mesh; the picture is not the cart's)\n", .{});
        } else if (std.mem.eql(u8, args[i], "--bench-skip-arm") and i + 1 < args.len) {
            // R4 bench lever: one row kind leaves the paint loop, so that arm's
            // share of the kernel stage is the difference against a full run.
            // The picture is WRONG with this on; it is a measurement.
            i += 1;
            const k = std.fmt.parseInt(i32, args[i], 10) catch -1;
            @import("turbo_boot.zig").bench_skip_arm = k;
            std.debug.print("DIAG: kind {d} rows skipped in the paint loop (--bench-skip-arm; the picture is not the cart's)\n", .{k});
        } else if (std.mem.eql(u8, args[i], "--bench-skip-shade") and i + 1 < args.len) {
            // R5 bench lever: one part of the shade stage leaves the pixel loop,
            // so each part's share of the stage is the difference. The picture
            // is WRONG with this on; it is a measurement.
            i += 1;
            const k = std.fmt.parseInt(i32, args[i], 10) catch -1;
            @import("turbo_boot.zig").bench_skip_shade = k;
            std.debug.print("DIAG: shade part {d} skipped (--bench-skip-shade; the picture is not the cart's)\n", .{k});
        } else if (std.mem.eql(u8, args[i], "--ppm-dir") and i + 1 < args.len) {
            i += 1;
            ppm_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--ppm") and i + 1 < args.len) {
            i += 1;
            ppm_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--js-ppm") and i + 1 < args.len) {
            i += 1;
            js_ppm_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--js-ppm-frame") and i + 1 < args.len) {
            i += 1;
            js_ppm_at = std.fmt.parseInt(u32, args[i], 10) catch 150;
        } else if (std.mem.eql(u8, args[i], "--js-ppm-samples") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |tok| {
                if (js_ppm_sample_n >= js_ppm_sample_list.len) break;
                const v = std.fmt.parseInt(u32, std.mem.trim(u8, tok, " "), 10) catch continue;
                js_ppm_sample_list[js_ppm_sample_n] = v;
                js_ppm_sample_n += 1;
            }
        } else if (std.mem.eql(u8, args[i], "--js-events") and i + 1 < args.len) {
            i += 1;
            js_events_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--js-dom-dump")) {
            js_dom_dump = true;
        } else if (std.mem.eql(u8, args[i], "--js-dom-dump-samples") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |tok| {
                if (js_dump_sample_n >= js_dump_sample_list.len) break;
                const v = std.fmt.parseInt(u32, std.mem.trim(u8, tok, " "), 10) catch continue;
                js_dump_sample_list[js_dump_sample_n] = v;
                js_dump_sample_n += 1;
            }
        } else if (std.mem.eql(u8, args[i], "--tex-ppm") and i + 1 < args.len) {
            i += 1;
            tex_ppm_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--tex-flat")) {
            tex_flat = true;
        } else if (std.mem.eql(u8, args[i], "--tex-bench")) {
            tex_bench = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-uv")) {
            corrupt_uv = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-atlas-sample")) {
            corrupt_atlas_sample = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-perspective")) {
            corrupt_perspective = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-mip-level")) {
            corrupt_mip_level = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-lod-tri")) {
            corrupt_lod_tri = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-scene-tile")) {
            corrupt_scene_tile = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-str-len")) {
            corrupt_str_len = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-ui-clamp")) {
            corrupt_ui_clamp = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-str-int")) {
            corrupt_str_int = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-hud-glyph")) {
            corrupt_hud_glyph = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-hud-scale")) {
            corrupt_hud_scale = true;
        } else if (std.mem.eql(u8, args[i], "--hud-off")) {
            hud_off = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-carhud-speed")) {
            corrupt_carhud_speed = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-carhud-anchor")) {
            corrupt_carhud_anchor = true;
        } else if (std.mem.eql(u8, args[i], "--carhud-bench")) {
            carhud_bench = true;
        } else if (std.mem.eql(u8, args[i], "--hud-pin")) {
            hud_pin = true;
        } else if (std.mem.eql(u8, args[i], "--hud-bench")) {
            hud_bench = true;
        } else if (std.mem.eql(u8, args[i], "--hud-text-bench")) {
            hud_text_bench = true;
        } else if (std.mem.eql(u8, args[i], "--tex-profile")) {
            tex_profile = true;
        } else if (std.mem.eql(u8, args[i], "--tex-mip-map") and i + 1 < args.len) {
            i += 1;
            tex_mip_map_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--tex-sample-map") and i + 1 < args.len) {
            i += 1;
            tex_sample_map_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--tex-dump-atlas") and i + 1 < args.len) {
            i += 1;
            tex_dump_atlas_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--profile")) {
            profile = true;
        } else if (std.mem.eql(u8, args[i], "--zbuffer")) {
            // v12: 3D depth knob — tokens carry a 12-bit view depth that GPU
            // hosts depth-test per pixel (the retired CPU raster read them
            // from the stream; the stream itself is unchanged)
            c.zbuf3d = true;
        } else if (std.mem.eql(u8, args[i], "--no-zbuffer")) {
            c.zbuf3d = false;
        } else if (std.mem.eql(u8, args[i], "--light3d")) {
            // v16: per-face directional lighting (dusk sun + colored ambient)
            c.light3d = true;
        } else if (std.mem.eql(u8, args[i], "--no-light3d")) {
            c.light3d = false;
        } else if (std.mem.eql(u8, args[i], "--fog3d")) {
            // v16: per-vertex distance fog (blend toward the horizon haze)
            c.fog3d = true;
        } else if (std.mem.eql(u8, args[i], "--no-fog3d")) {
            c.fog3d = false;
        } else if (std.mem.eql(u8, args[i], "--preset") and i + 1 < args.len) {
            // v16 quality presets, v66-rescoped to the STREAM knobs: the four
            // fb-only knobs are host-ABI state now (GPU hosts apply their own
            // shader arms), so a headless run has nothing to set on them.
            i += 1;
            if (std.mem.eql(u8, args[i], "cinematic")) {
                c.light3d = true;
                c.fog3d = true;
            } else if (std.mem.eql(u8, args[i], "retro")) {
                c.light3d = false;
                c.fog3d = false;
            } else {
                std.debug.print("unknown preset '{s}' (use cinematic|retro)\n", .{args[i]});
            }
        } else if (std.mem.eql(u8, args[i], "--tables") and i + 1 < args.len) {
            i += 1;
            tables_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--mine") and i + 1 < args.len) {
            i += 1;
            mine_list_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--mine-out") and i + 1 < args.len) {
            i += 1;
            mine_out_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--s3-off-textures")) {
            s3_no_textures = true;
        } else if (std.mem.eql(u8, args[i], "--s3-off-shadows")) {
            s3_no_shadows = true;
        } else if (std.mem.eql(u8, args[i], "--s3-off-hud")) {
            s3_no_hud = true;
        } else if (std.mem.eql(u8, args[i], "--s3-off-audio")) {
            s3_off_audio = true;
        } else if (std.mem.eql(u8, args[i], "--s3-off-all")) {
            s3_no_textures = true;
            s3_no_shadows = true;
            s3_no_hud = true;
            s3_off_audio = true;
            hud_off = true;
        } else if (std.mem.eql(u8, args[i], "--s3-sabotage-tex")) {
            s3_sab_tex = true;
        } else if (std.mem.eql(u8, args[i], "--s3-sabotage-shadow")) {
            s3_sab_shadow = true;
        } else if (std.mem.eql(u8, args[i], "--s3-sabotage-hud")) {
            s3_sab_hud = true;
        } else if (std.mem.eql(u8, args[i], "--s3-sabotage-audio")) {
            s3_sab_audio = true;
        } else if (std.mem.eql(u8, args[i], "--mix-wav")) {
            mix_wav = true;
        } else if (std.mem.eql(u8, args[i], "--audio-bench")) {
            audio_bench = true;
        } else if (std.mem.eql(u8, args[i], "--audio-spatial-bench")) {
            audio_spatial_bench = true;
        } else if (std.mem.eql(u8, args[i], "--soft-shadows")) {
            soft_shadows_flag = true;
        } else if (std.mem.eql(u8, args[i], "--all-casters")) {
            all_casters_flag = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-caster-cap")) {
            corrupt_caster_cap = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-mesh-radius")) {
            corrupt_mesh_radius = true;
        } else if (std.mem.eql(u8, args[i], "--casters-bench")) {
            casters_bench = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-softshadow-penumbra")) {
            corrupt_softshadow_penumbra = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-softshadow-blocker")) {
            corrupt_softshadow_blocker = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-tile-cull")) {
            corrupt_tile_cull = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-bbox-cull")) {
            corrupt_bbox_cull = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-tap-reuse")) {
            corrupt_tap_reuse = true;
        } else if (std.mem.eql(u8, args[i], "--softshadow-bench")) {
            softshadow_bench = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-audio-gain")) {
            corrupt_audio_gain = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-audio-loop")) {
            corrupt_audio_loop = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-audio-listener-right")) {
            corrupt_audio_listener_right = true;
        } else if (std.mem.eql(u8, args[i], "--corrupt-audio-atten")) {
            corrupt_audio_atten = true;
        } else if (std.mem.eql(u8, args[i], "--audio-no-occlusion")) {
            audio_no_occlusion = true;
        } else if (std.mem.eql(u8, args[i], "--play-audio")) {
            live_audio = true;
        } else if (std.mem.eql(u8, args[i], "--no-audio")) {
            no_audio = true;
        } else if (std.mem.eql(u8, args[i], "--noauto")) {
            // headless idle: zero input mask (game-side AI / attract demos)
            noauto = true;
        } else if (std.mem.eql(u8, args[i], "--aot")) {
            // v23.10: run the game on its compiled Tier-0 fns (build_game.sh)
            aot_flag = true;
        } else if (std.mem.eql(u8, args[i], "--decode-unfused")) {
            // v69: the debugger-parity decode (fusion off) — see the flag's
            // declaration comment
            decode_unfused = true;
        } else {
            in_path = args[i];
        }
    }

    // ---- the boot path (v94 slice 6) -------------------------------------
    const turbo_boot = @import("turbo_boot.zig");
    const turbo_cart = turbo_boot.isTurboCart(in_path);
    var mosaic_boot = turbo_cart; // no flag = Mosaic for this cart
    if (phys_probe_flag) {
        @import("phys3d.zig").runProbe();
        std.process.exit(0);
    }
    if (shade_probe_flag) {
        const worst = @import("turbo_boot.zig").shadeProbe();
        std.debug.print("SHADE probe worst={d}\n", .{worst});
        std.process.exit(0);
    }
    if (row_probe_after_flag) {
        @import("turbo_boot.zig").row_probe_after = true;
        frames = 1; // one frame builds the rows; the probe then measures them
    }
    if (boot_opt) |bo| {
        if (std.mem.eql(u8, bo, "mosaic")) {
            mosaic_boot = true;
        } else if (std.mem.eql(u8, bo, "legacy") or std.mem.eql(u8, bo, "pass") or
            std.mem.eql(u8, bo, "through") or std.mem.eql(u8, bo, "pass-through"))
        {
            turbo_boot.legacyRemoved();
        } else {
            std.debug.print("E_BAD_BOOT: unknown --boot '{s}' (only 'mosaic' exists; the old path was removed)\n", .{bo});
            std.process.exit(2);
        }
    }

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    // v24 plane split: carts may embed bulk assets (v11 ASSET trailer), so
    // the staging buffer scales with the asset plane instead of the old
    // 256KB fantasy-cart bound. Heap (arena) allocation — 256KB was a stack
    // array; the new bound would blow the stack.
    const blob_buf = try arena.alloc(u8, @as(usize, asset.PLANE_SIZE) + 1024 * 1024);
    const blob = dir.readFile(io, in_path, blob_buf) catch |e| {
        std.debug.print("cannot read {s}: {}\n", .{ in_path, e });
        std.process.exit(1);
        return;
    };

    // v7: restore SRAM before init (engine zeroing skips the SRAM range,
    // so saved values are visible to the game's init() via saved())
    if (sram_path) |sp| {
        var sram_buf: [c.SRAM_BYTES]u8 = undefined;
        const saved = dir.readFile(io, sp, &sram_buf) catch |e| blk: {
            std.debug.print("sram: no saved file '{s}' ({}) — starting fresh\n", .{ sp, e });
            break :blk sram_buf[0..0];
        };
        @memset(c.mem[c.ADDR_SRAM .. c.ADDR_SRAM + c.SRAM_BYTES], 0);
        @memcpy(c.mem[c.ADDR_SRAM .. c.ADDR_SRAM + saved.len], saved);
        std.debug.print("sram: restored {}B from {s}\n", .{ saved.len, sp });
    }

    if (threads_flag) |tn| {
        engine.threads_enabled = tn != 1;
        std.debug.print("threads: {s}\n", .{if (tn == 1) "disabled (--threads 1)" else "enabled (compile-proven groups only)"});
    }
    // v66: GPU-only doctrine — the runner no longer states a raster profile,
    // only which STREAM-content knobs a Mosaic GPU host will see in the
    // vertex stream it reads.
    std.debug.print("mosaic stream profile: zbuffer={} light3d={} fog3d={}\n", .{
        c.zbuf3d, c.light3d, c.fog3d,
    });
    if (mosaic_boot) {
        std.debug.print("{s}\n", .{turbo_boot.BOOT_LINE});
        // Q12: the ramp probe samples the LAST frame — the cart spawns its
        // first ramp at frame 900, so an early frame has no ramp to measure.
        turbo_boot.ramp_probe_frame = if (frames > 0) frames - 1 else 0;
        if (seed != 0) std.debug.print(
            "turbo seed: {d} (mixed into the first 8 input words — the engine has no RNG seed hook)\n",
            .{seed},
        );
    }
    // v93 slice 5: lock the float environment on this native entry (FTZ and
    // DAZ off) and restore the caller's value on exit. Wasm has no such
    // register, so the lock reports "not applicable" there.
    const fp_saved = @import("fpenv.zig").lock();
    defer @import("fpenv.zig").restore(fp_saved);
    // v93 slice 2c: reserve the OutArena STREAM overflow (address space only;
    // a cart that never passes MAX_VERTS touches no byte of it).
    @import("render.zig").reserveOverflow();
    // A2: install the physics capacity/sabotage knobs before cart init runs
    // (engine.init resets the world but keeps the capacity and corruption
    // switches; the reset clears the per-run landed flags).
    const strings = @import("strings.zig");
    const ui_controls = @import("ui_controls.zig");
    ui_controls.sabotage_clamp = corrupt_ui_clamp;
    ui_controls.sabotage_clamp_landed = false;
    strings.corrupt_len = corrupt_str_len;
    strings.corrupt_int = corrupt_str_int;
    audio.corrupt_gain = corrupt_audio_gain;
    audio.corrupt_loop = corrupt_audio_loop;
    audio.corrupt_listener_right = corrupt_audio_listener_right;
    audio.corrupt_atten_clamp = corrupt_audio_atten;
    audio.disable_occlusion = audio_no_occlusion;
    const softshadow = @import("softshadow.zig");
    softshadow.runner_casters = all_casters_flag;
    softshadow.sabotage_penumbra = corrupt_softshadow_penumbra;
    softshadow.sabotage_blocker_center = corrupt_softshadow_blocker;
    softshadow.sabotage_caster_cap = corrupt_caster_cap;
    softshadow.sabotage_mesh_radius = corrupt_mesh_radius;
    softshadow.sabotage_tile_cull = corrupt_tile_cull;
    softshadow.sabotage_bbox_cull = corrupt_bbox_cull;
    softshadow.sabotage_tap_reuse = corrupt_tap_reuse;
    softshadow.landed_penumbra = false;
    softshadow.landed_blocker_center = false;
    softshadow.landed_caster_cap = false;
    softshadow.landed_mesh_radius = false;
    softshadow.landed_tile_cull = false;
    softshadow.landed_bbox_cull = false;
    softshadow.landed_tap_reuse = false;
    @import("turbo_boot.zig").all_casters = all_casters_flag;
    {
        const tb3 = @import("turbo_boot.zig");
        tb3.s3_no_textures = s3_no_textures;
        tb3.s3_no_shadows = s3_no_shadows;
        tb3.s3_no_hud = s3_no_hud;
        tb3.s3_sab_tex = s3_sab_tex;
        tb3.s3_sab_shadow = s3_sab_shadow;
        tb3.s3_sab_hud = s3_sab_hud;
        tb3.s3_tex_landed = false;
        tb3.s3_shadow_landed = false;
        tb3.s3_hud_landed = false;
    }
    if (s3_sab_audio) audio.corrupt_gain = true;
    if (s3_off_audio) audio.bench_off = true;
    audio.sabotage_gain_landed = false;
    audio.sabotage_loop_landed = false;
    audio.sabotage_listener_right_landed = false;
    audio.sabotage_atten_landed = false;
    engine.sabotage_corrupt_glyph = corrupt_hud_glyph;
    engine.sabotage_scale = corrupt_hud_scale;
    engine.sabotage_glyph_landed = false;
    engine.sabotage_scale_landed = false;
    engine.hud_off = hud_off;
    engine.sabotage_carhud_speed = corrupt_carhud_speed;
    engine.sabotage_carhud_anchor = corrupt_carhud_anchor;
    engine.sabotage_carhud_speed_landed = false;
    engine.sabotage_carhud_anchor_landed = false;
    const phys = @import("phys3d.zig");
    if (phys_cap_set) {
        const got = phys.setCapForRun(phys_cap);
        std.debug.print("DIAG: phys capacity = {d} (--phys-cap)\n", .{got});
    }
    phys.corrupt_ray_normal = corrupt_phys_normal;
    phys.corrupt_overlap_order = corrupt_phys_order;
    phys.corrupt_restitution = corrupt_phys_restitution;
    phys.corrupt_sweep = corrupt_phys_sweep;
    phys.corrupt_joint_limit = corrupt_phys_joint_limit;
    phys.corrupt_manifold = corrupt_phys_manifold;
    phys.corrupt_warmstart = corrupt_phys_warmstart;
    phys.corrupt_capsule_normal = corrupt_phys_capsule_normal;
    phys.corrupt_capsule_order = corrupt_phys_capsule_order;
    phys.corrupt_suspension = corrupt_phys_suspension;
    phys.corrupt_throttle = corrupt_phys_throttle;
    phys.corrupt_capsule_roll = corrupt_phys_capsule_roll;
    if (comptime @import("engine_config.zig").NAVMESH) {
        const nav = @import("navmesh.zig");
        nav.sabotage_avoid = corrupt_nav_avoid;
        nav.sabotage_avoid_landed = false;
    }
    if (comptime @import("engine_config.zig").SKEL_ANIM) {
        const skel = @import("skel.zig");
        skel.sabotage = corrupt_skel_blend;
        skel.sabotage_landed = false;
    }
    if (phys_body_cap_set) {
        const got = phys.setBodyCapForRun(phys_body_cap);
        std.debug.print("DIAG: phys body capacity = {d} (--phys-body-cap)\n", .{got});
    }
    const texraster_setup = @import("texraster.zig");
    const tex_active = tex_ppm_path != null or tex_bench or corrupt_uv or corrupt_atlas_sample or
        corrupt_perspective or corrupt_mip_level or corrupt_lod_tri or corrupt_scene_tile or tex_profile or tex_mip_map_path != null or
        tex_sample_map_path != null or tex_dump_atlas_path != null;
    if (tex_active) texraster_setup.capture = true;
    if (tex_profile) texraster_setup.profile_mips = true;
    if (tex_flat) texraster_setup.disable_textures = true;
    if (corrupt_uv) texraster_setup.corrupt_uv = true;
    if (corrupt_atlas_sample) texraster_setup.corrupt_atlas_sample = true;
    if (corrupt_perspective) texraster_setup.corrupt_perspective = true;
    if (corrupt_mip_level) texraster_setup.corrupt_mip_level = true;
    if (corrupt_lod_tri) texraster_setup.corrupt_lod_tri = true;
    if (corrupt_scene_tile) texraster_setup.corrupt_scene_tile = true;
    if (tex_mip_map_path != null) texraster_setup.record_levels = true;
    if (tex_sample_map_path != null) texraster_setup.record_samples = true;
    if (ogg_decode_out) |op| {
        if (comptime @import("engine_config.zig").OGG and !@import("builtin").cpu.arch.isWasm()) {
            @import("vorbis_rt.zig").lila_ogg_set_out_path(op.ptr, @intCast(op.len));
        }
    }
    const rc = engine.init(blob);
    // v69: --decode-unfused swaps the fused pre-decode for the verbatim one
    // (same cache, same bytes, peephole off — the debugger's decode).
    if (decode_unfused and rc == 0) c.decodeCode(false);
    if (rc != 0) {
        std.debug.print("init failed: rc={d} ({s})\n", .{ rc, errName(rc) });
        if (rc <= -7) std.debug.print(
            "  this game outgrew the engine build profile. Rebuild the engine\n" ++
            "  with a bigger profile:  scripts/build_engine.sh big\n" ++
            "  (or custom: mem_mb=4 max_ent=2048 ...)\n", .{});
        std.process.exit(1);
        return;
    }
    engine.rememberSchema();
    checkLuaError();

    // ---------------- v23.10 whole-game AOT install -------------------------
    // Guarded three ways before the table touches the live VM:
    //   1. the binary must actually link an AOT object (weak symbol non-null)
    //   2. the loaded cart's FNV-1a hash must equal the compiler's stamp —
    //      fn indices / pool / typed-field ids are image-relative, so a
    //      table built for one image must NEVER run against another
    //   3. the fn count must match the cart's fn table size
    // Any failure is a hard exit: silent fallback would hide a stale build.
    if (aot_flag) {
        if (@intFromPtr(aot_table_ptr_sym) == 0) {
            std.debug.print("aot: this runner binary has NO AOT object linked in.\n" ++
                "  build a native game binary instead:\n" ++
                "    scripts/build_game.sh <game.lila>\n", .{});
            std.process.exit(2);
            return;
        }
        aot_init_sym.?(); // LLVM backend: populate the table; C backend: no-op
        const got_hash = c.cart_hash; // stamped by engine.init over these exact bytes
        const want_hash = aot_cart_hash_sym.?();
        if (got_hash != want_hash) {
            std.debug.print("aot: cartridge mismatch — loaded {s}\n" ++
                "  cart hash   {x:0>16}\n" ++
                "  compiled-for {x:0>16}\n" ++
                "  the linked-in fn table was emitted for a different image;\n" ++
                "  rebuild the game:  scripts/build_game.sh <game.lila>\n", .{ in_path, got_hash, want_hash });
            std.process.exit(2);
            return;
        }
        const table_n = aot_table_len_sym.?();
        if (table_n != c.n_fns) {
            std.debug.print("aot: fn-count mismatch (cart {d} vs table {d}) — rebuild the game\n", .{ c.n_fns, table_n });
            std.process.exit(2);
            return;
        }
        const tbl = aot_table_ptr_sym.?().?;
        var native: u32 = 0;
        var ti: u32 = 0;
        while (ti < table_n) : (ti += 1) {
            if (tbl[ti] != null) native += 1;
        }
        // v26.5: the guarded install (re-validates hash+count — the checks
        // above only produced the error messages — and stamps the pairing
        // so a future runner-side hot-swap would retire the table).
        const irc = bridge.lila_aot_install_for_cart(tbl, table_n, want_hash);
        if (irc < 0) {
            std.debug.print("aot: internal error — guarded install refused a verified pairing (rc={d})\n", .{irc});
            std.process.exit(2);
            return;
        }
        aot_on = true;
        std.debug.print("aot: {d}/{d} fns run as native code (cart hash {x:0>16} verified)\n", .{ native, table_n, want_hash });
    }
    const tfScore = firstGlobalTf();
    // how many globals does this game declare? (trace adapts: the shooter
    // prints score/lives/wave, other games print score + type census)
    var n_globals: u32 = 0;
    {
        var tf: u32 = 0;
        while (tf < c.n_tfs) : (tf += 1) {
            if (c.tfEnt(tf) == 0xFF) n_globals += 1;
        }
    }
    // chaos-metric field handles: Enemy vy(3)/vx(2)/behavior(5), Bullet kind(5)
    const tfEnemyVy = entTf(2, 3);
    const tfEnemyVx = entTf(2, 2);
    const tfEnemyBeh = entTf(2, 5);
    const tfBulletKind = entTf(1, 5);
    const metricsOk = tfEnemyVy != 0xFFFFFFFF and tfEnemyVx != 0xFFFFFFFF and
        tfEnemyBeh != 0xFFFFFFFF and tfBulletKind != 0xFFFFFFFF;
    std.debug.print("lila-engine profile '{s}': {d}MB flat mem | {d} ent slots/type | {d} types | {d} verts/frame | {d} instrs\n", .{
        cfg.PROFILE_NAME, cfg.MEM_MB, c.MAX_ENT, c.MAX_TYPES, c.MAX_VERTS, c.MAX_INSTR,
    });
    std.debug.print("lila-engine: {s} ({d}B) anims={d} — {d} instrs, {d} fns, {d} entities (score=tf[{d}])\n", .{
        in_path, blob.len, c.n_anims, c.instr_count, c.n_fns, c.n_entities, tfScore,
    });
    if (c.game_world_w > c.game_w or c.game_world_h > c.game_h) {
        std.debug.print("world: {d}x{d} (viewport {d}x{d} — scrolling world, camera active)\n", .{
            c.game_world_w, c.game_world_h, c.game_w, c.game_h,
        });
    }

    // ---------------- v19: execution-as-data (forgepack tables) ----------
    if (tables_path) |tp| {
        var pack_buf: [4 * 1024 * 1024]u8 = undefined;
        const pack = dir.readFile(io, tp, &pack_buf) catch |e| {
            std.debug.print("tables: cannot read {s}: {}\n", .{ tp, e });
            std.process.exit(1);
            return;
        };
        const t0 = engine.nowNs();
        const rc2 = tables.installPack(pack);
        const ns: u64 = engine.nowNs() -| t0;
        tables.setBakeNanos(ns);
        if (rc2 < 0) {
            std.debug.print("tables: pack rejected (rc={d}) — is this the pack THIS cartridge was forged with?\n", .{rc2});
            std.process.exit(1);
            return;
        }
        std.debug.print("tables: {d} installed from {s} (baked on the real VM, {d} us)\n", .{ rc2, tp, ns / 1000 });
    }
    if (mine_list_path) |mp| {
        // mining must see every call: force the sequential worker path
        engine.threads_enabled = false;
        var list_buf: [64 * 1024]u8 = undefined;
        const list_text = dir.readFile(io, mp, &list_buf) catch |e| {
            std.debug.print("mine: cannot read {s}: {}\n", .{ mp, e });
            std.process.exit(1);
            return;
        };
        var idxs: [tables.MAX_MINE_FNS]u16 = undefined;
        var n_mine: usize = 0;
        var it = std.mem.tokenizeScalar(u8, list_text, '\n');
        while (it.next()) |tok| {
            const t = std.mem.trim(u8, tok, " \r\t");
            if (t.len == 0) continue;
            const fi = std.fmt.parseInt(u16, t, 10) catch continue;
            if (n_mine < idxs.len) {
                idxs[n_mine] = fi;
                n_mine += 1;
            }
        }
        tables.setMining(idxs[0..n_mine]);
        std.debug.print("mine: recording argument domains for {d} fns (threads forced off)\n", .{n_mine});
    }

    // ---------------- replay verification mode (netcode primitive) ----------
    // ---------------- v20 DREAM: the cartridge plays itself ---------------
    // A graph search over game states (beam breadth + macro-mutation depth)
    // where every edge is one real simulated frame. Outputs a movie that
    // replays on THIS vanilla runner, its entropy-coded form, and the
    // branch-exact evidence map for `lilac dreamtrace`.
    if (dream_path) |dp| {
        var spec_buf: [8 * 1024]u8 = undefined;
        const spec_text = dir.readFile(io, dp, &spec_buf) catch |e| {
            std.debug.print("dream: cannot read {s}: {}\n", .{ dp, e });
            std.process.exit(1);
            return;
        };
        const spec = dream.parseSpec(spec_text) catch |e| {
            std.debug.print("dream: bad spec {s}: {}\n", .{ dp, e });
            std.process.exit(1);
            return;
        };
        std.debug.print("\n== dream: the cartridge plays itself ==\n", .{});
        std.debug.print("spec: reward global {d} {s} | horizon {d} | beam {d} | budget {d}f | explore {d}% | seed {d}\n", .{
            spec.reward_global, if (spec.minimize) "min" else "max",
            spec.horizon, spec.beam, spec.budget, spec.explore_pct, spec.seed,
        });
        const res = dream.run(arena, spec) catch |e| {
            std.debug.print("dream: failed: {}\n", .{e});
            std.process.exit(1);
            return;
        };
        const s = res.stats;
        const secs = @as(f64, @floatFromInt(s.wall_ns)) / 1e9;
        const fps_search = @as(f64, @floatFromInt(s.frames_simulated)) / secs;
        std.debug.print("explored: {d} frames simulated in {d:.2}s ({d:.0} frames/s = {d:.0}x realtime)\n", .{
            s.frames_simulated, secs, fps_search, fps_search / 60.0,
        });
        std.debug.print("states: {d} distinct timelines (wyhash closed set) | beam reached level {d}\n", .{
            s.distinct_states, s.levels_reached,
        });
        std.debug.print("coverage: {d}/{d} map slots | {d} control-flow sites ({d} both-sides, {d} one-sided)\n", .{
            s.coverage_slots, cover.MAP_SIZE, s.sites.sites, s.sites.both, s.sites.one,
        });
        std.debug.print("hill: {d} rollouts, {d} accepts\n", .{ s.hill_rollouts, s.hill_accepts });
        std.debug.print("reward: {d} (raw; global ordinal {d}) over {d} frames\n", .{
            s.best_reward, spec.reward_global, res.movie.len,
        });
        {
            // entropy floor vs achieved sizes
            const bits = codec.q16ToBits(s.entropy_q16);
            const floor_bytes = (s.entropy_q16 + 8 * 65536 - 1) / (8 * 65536); // ceil(Q16 bits / 8)
            std.debug.print("entropy: {d:.2} bits/frame — Shannon floor {d}B | lir1 {d}B | lir1z {d}B ({d:.1}x vs lir1)\n", .{
                if (res.movie.len > 0) bits / @as(f64, @floatFromInt(res.movie.len)) else 0.0,
                floor_bytes, s.lir1_bytes, s.liz1_bytes,
                @as(f64, @floatFromInt(s.lir1_bytes)) / @as(f64, @floatFromInt(@max(1, s.liz1_bytes))),
            });
        }
        // artifacts next to the spec
        var nbuf: [256]u8 = undefined;
        const base_name = blk: {
            const slash = std.mem.lastIndexOfScalar(u8, dp, '/');
            break :blk if (slash) |ix| dp[ix + 1 ..] else dp;
        };
        const stem = base_name[0 .. base_name.len - @min(base_name.len, ".dream".len)];
        // 1. LIR1 movie (LIR2 header since G0.3; legacy magic kept by the reader)
        {
            const name = std.fmt.bufPrint(&nbuf, "{s}.lir1", .{stem}) catch unreachable;
            var mov: std.ArrayList(u8) = .empty;
            try mov.appendSlice(arena, MOVIE_MAGIC);
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, MOVIE_VERSION, .little);
            try mov.appendSlice(arena, &b4);
            std.mem.writeInt(u32, &b4, @intCast(res.movie.len), .little);
            try mov.appendSlice(arena, &b4);
            for (res.movie, res.hashes) |inp, h| {
                var b: [12]u8 = undefined;
                std.mem.writeInt(u32, b[0..4], inp, .little);
                std.mem.writeInt(u64, b[4..12], h, .little);
                try mov.appendSlice(arena, &b);
            }
            try dir.writeFile(io, .{ .sub_path = name, .data = mov.items });
            std.debug.print("movie: wrote {s} ({d} frames — replay it: runner {s} --replay {s})\n", .{
                name, res.movie.len, in_path, name,
            });
        }
        // 2. LIZ1 entropy-coded movie
        {
            const name = std.fmt.bufPrint(&nbuf, "{s}.lir1z", .{stem}) catch unreachable;
            try dir.writeFile(io, .{ .sub_path = name, .data = res.liz1 });
            std.debug.print("movie: wrote {s} (entropy-coded — runner {s} --replay-z {s})\n", .{ name, in_path, name });
        }
        // 3. DRM1 branch evidence
        if (res.dreammap.len > 0) {
            const name = std.fmt.bufPrint(&nbuf, "{s}.dreammap", .{stem}) catch unreachable;
            try dir.writeFile(io, .{ .sub_path = name, .data = res.dreammap });
            std.debug.print("evidence: wrote {s} ({d}B — lilac dreamtrace {s} {s})\n", .{ name, res.dreammap.len, in_path, name });
        }
        std.debug.print("VERDICT: the found movie replays bit-identically on the vanilla engine (verify below)\n", .{});
        // re-verify through the exact --replay loop on a FRESH boot: the
        // external proof that the search's timeline is engine-legal
        var mism: u32 = 0;
        {
            const rc2 = engine.init(blob);
            if (rc2 != 0) {
                std.debug.print("dream: re-init failed rc={d}\n", .{rc2});
                std.process.exit(1);
                return;
            }
            var sink: [SAMPLES_PER_FRAME]i16 = undefined;
            var f: u32 = 0;
            while (f < res.movie.len) : (f += 1) {
                c.wr32(c.ADDR_INPUT, res.movie[f]);
                engine.frame(); checkLuaError();
                _ = audio.pull(&sink);
                if (tt.stateHash(f) != res.hashes[f]) mism += 1;
            }
        }
        if (mism == 0) {
            std.debug.print("  self-check: {d}/{d} frame hashes MATCH — legal timeline, replay-safe\n", .{ res.movie.len, res.movie.len });
        } else {
            std.debug.print("  self-check: {d} DIVERGED — search bug, do not ship\n", .{mism});
            std.process.exit(1);
            return;
        }
        return;
    }

    // ---------------- v20 replay-z: entropy-coded movie ------------------
    if (replayz_path) |zp| {
        var zbuf: [4 * 1024 * 1024]u8 = undefined;
        const z = dir.readFile(io, zp, &zbuf) catch |e| {
            std.debug.print("replay-z: cannot read {s}: {}\n", .{ zp, e });
            std.process.exit(1);
            return;
        };
        const hdr = codec.parseHeader(z) catch |e| {
            std.debug.print("replay-z: {s} rejected ({})\n", .{ zp, e });
            std.process.exit(1);
            return;
        };
        const masks = codec.decode(arena, z) catch |e| {
            std.debug.print("replay-z: decode failed ({}) — corrupt stream\n", .{e});
            std.process.exit(1);
            return;
        };
        std.debug.print("\n== replay-z (entropy-coded movie, {d}B for {d} frames — {d:.2} bits/frame) ==\n", .{
            z.len, hdr.n_frames,
            @as(f64, @floatFromInt(z.len * 8)) / @as(f64, @floatFromInt(@max(1, hdr.n_frames))),
        });
        var sink: [SAMPLES_PER_FRAME]i16 = undefined;
        var mism: u32 = 0;
        var first_bad: u32 = 0xFFFFFFFF;
        var f: u32 = 0;
        while (f < masks.len) : (f += 1) {
            c.wr32(c.ADDR_INPUT, masks[f]);
            engine.frame(); checkLuaError();
            _ = audio.pull(&sink);
        }
        if (masks.len > 0) {
            // v25: the file's version picks the chain definition its
            // final_hash was recorded with (v1 = legacy full-image Wyhash).
            const got = if (hdr.version <= codec.VERSION_LEGACY_HASH)
                tt.stateHashLegacy(@intCast(masks.len - 1))
            else
                tt.stateHash(@intCast(masks.len - 1));
            if (got != hdr.final_hash) {
                mism = 1;
                first_bad = @intCast(masks.len - 1);
                std.debug.print("  final hash: expected {x:0>16} got {x:0>16}\n", .{ hdr.final_hash, got });
            }
        }
        if (mism == 0) {
            std.debug.print("  final state hash: {d}/{d} MATCH — timeline legal ({d}B vs {d}B LIR2, {d:.1}x)\n", .{
                masks.len, masks.len, z.len, 12 + masks.len * 12,
                @as(f64, @floatFromInt(12 + masks.len * 12)) / @as(f64, @floatFromInt(@max(1, z.len))),
            });
            std.debug.print("  VERDICT: PASS — physics was the checksum\n", .{});
        } else {
            std.debug.print("  VERDICT: FAIL @ frame {d}\n", .{first_bad});
            std.process.exit(1);
            return;
        }
        return;
    }

    // Re-simulate the whole game from a recorded input log; the per-frame
    // state hash chain either matches bit-for-bit or names the first
    // divergent frame. This is exactly the guarantee lockstep/rollback
    // netcode needs — verified on the real state, not a subset.
    if (replay_path) |mp| {
        var mov_buf: [4 * 1024 * 1024]u8 = undefined;
        const m = dir.readFile(io, mp, &mov_buf) catch |e| {
            std.debug.print("replay: cannot read {s}: {}\n", .{ mp, e });
            std.process.exit(1);
            return;
        };
        if (m.len < 8) {
            std.debug.print("replay: {s} is not an LIR movie\n", .{mp});
            std.process.exit(1);
            return;
        }
        // G0.3 versioned movie header: LIR2 carries magic|version|frames;
        // legacy LIR1 is magic|frames (no version field) and reads forever.
        var n: u32 = 0;
        var payload: usize = 8; // where the per-frame records start
        var chain_legacy = true; // v1/v2: full-image Wyhash; v3+: Merkle
        var movie_ver: u32 = 1;
        if (std.mem.eql(u8, m[0..4], MOVIE_MAGIC)) {
            if (m.len < 12) {
                std.debug.print("replay: {s} is a truncated LIR movie\n", .{mp});
                std.process.exit(1);
                return;
            }
            const ver = std.mem.readInt(u32, m[4..8], .little);
            if (ver > MOVIE_VERSION_RAW) {
                std.debug.print("replay: {s} is movie format v{d}; this engine speaks v{d} — get the matching engine generation\n", .{ mp, ver, MOVIE_VERSION_RAW });
                std.process.exit(1);
                return;
            }
            movie_ver = ver;
            n = std.mem.readInt(u32, m[8..12], .little);
            payload = 12;
            chain_legacy = ver <= MOVIE_VERSION_LEGACY_HASH;
        } else if (std.mem.eql(u8, m[0..4], MOVIE_MAGIC_V1)) {
            n = std.mem.readInt(u32, m[4..8], .little); // legacy: count at 4
            chain_legacy = true;
            movie_ver = 1;
        } else {
            std.debug.print("replay: {s} is not an LIR1/LIR movie\n", .{mp});
            std.process.exit(1);
            return;
        }
        const has_raw = movie_ver >= MOVIE_VERSION_RAW;
        const stride: usize = if (has_raw) 12 + input_actions.RAW_WORDS * 4 else 12;
        if (has_raw) {
            if (input_actions.findRawPool() == null) {
                std.debug.print("replay: {s} is v{d} (raw device stream) but this cart has no input_map raw pool\n", .{ mp, movie_ver });
                std.process.exit(1);
                return;
            }
        }
        if (m.len < payload + @as(usize, n) * stride) {
            std.debug.print("replay: {s} is truncated ({d}B for {d} frames at {d}B/frame)\n", .{ mp, m.len, n, stride });
            std.process.exit(1);
            return;
        }
        std.debug.print("\n== replay verification (rollback-netcode primitive) ==\n", .{});
        std.debug.print("movie: {s} — {d} frames, {d}B ({d}B/frame: u32 input + u64 state hash{s}; chain: {s})\n", .{ mp, n, m.len, stride, if (has_raw) " + 23 raw device words" else "", if (chain_legacy) "v1-v24 full-image Wyhash" else "v25 incremental Merkle" });
        var sink: [SAMPLES_PER_FRAME]i16 = undefined;
        var mism: u32 = 0;
        var first_bad: u32 = 0xFFFFFFFF;
        var f: u32 = 0;
        while (f < n) : (f += 1) {
            const off = payload + f * stride;
            const inp = std.mem.readInt(u32, m[off..][0..4], .little);
            const hexp = std.mem.readInt(u64, m[off + 4 ..][0..8], .little);
            if (has_raw) {
                var raw: [input_actions.RAW_WORDS]u32 = undefined;
                var k: usize = 0;
                while (k < input_actions.RAW_WORDS) : (k += 1) {
                    raw[k] = std.mem.readInt(u32, m[off + 12 + k * 4 ..][0..4], .little);
                }
                const pool = input_actions.findRawPool() orelse {
                    std.debug.print("replay: raw pool vanished\n", .{});
                    std.process.exit(1);
                    return;
                };
                if (!input_actions.writeRaw(pool, &raw)) {
                    std.debug.print("replay: raw pool write failed at frame {d}\n", .{f});
                    std.process.exit(1);
                    return;
                }
            }
            c.wr32(c.ADDR_INPUT, inp);
            engine.frame(); checkLuaError();
            _ = audio.pull(&sink);
            const got = if (chain_legacy) tt.stateHashLegacy(f) else tt.stateHash(f);
            if (got != hexp) {
                mism += 1;
                if (first_bad == 0xFFFFFFFF) {
                    first_bad = f;
                    std.debug.print("  first divergence @ frame {d}: expected {x:0>16} got {x:0>16}\n", .{ f, hexp, got });
                }
            }
        }
        if (mism == 0) {
            std.debug.print("  hash chain: {d}/{d} frames MATCH — bit-identical timeline\n", .{ n, n });
            std.debug.print("  VERDICT: PASS — deterministic; safe for lockstep/rollback netcode\n", .{});
        } else {
            std.debug.print("  hash chain: {d}/{d} frames DIVERGED\n", .{ mism, n });
            std.debug.print("  VERDICT: FAIL — state is not a pure function of inputs\n", .{});
        }
        // v19: with tables installed, the MATCH above is the table proof —
        // every tabled call reproduced the real call's memory image exactly.
        if (tables.count() > 0) {
            const s = tables.stats();
            std.debug.print("  tables: {d} active, {d} hits, {d} misses, {d} spot-checks, {d} mismatches — hash chain proved them\n", .{
                s.active, s.hits, s.misses, s.spot_checks, s.spot_mismatches,
            });
            tables.printStats();
        }
        if (mine_out_path) |mo| {
            var out_buf: [tables.MAX_MINE_FNS * 64 + 64]u8 = undefined;
            const wn = tables.writeMine(&out_buf);
            dir.writeFile(io, .{ .sub_path = mo, .data = out_buf[0..wn] }) catch {
                std.debug.print("mine: cannot write {s}\n", .{mo});
                return;
            };
            std.debug.print("  mine: wrote {s} ({d}B, {d} fns) — re-run lilac forge --mine-file {s}\n", .{ mo, wn, tables.mineCount(), mo });
        }
        return;
    }

    // ---------------- save-state boot ---------------------------------------
    var start_frame: u32 = 0;
    if (load_path) |lp| {
        const lbuf = try arena.alloc(u8, 44 + c.MEM_SIZE);
        const image = dir.readFile(io, lp, lbuf) catch |e| {
            std.debug.print("save-state: cannot read {s}: {}\n", .{ lp, e });
            std.process.exit(1);
            return;
        };
        const f = tt.deserializeInto(image) catch |e| {
            std.debug.print("save-state: {s} rejected ({})\n", .{ lp, e });
            std.process.exit(1);
            return;
        };
        start_frame = f;
        std.debug.print("save-state: restored {s} @ frame {d} — resuming ({d} frames left)\n", .{ lp, f, frames -| f });
    }

    // audio staging (header written for the frames we will actually simulate)
    var pcm: [SAMPLES_PER_FRAME]i16 = undefined;
    var wav: std.ArrayList(u8) = .empty;
    defer wav.deinit(arena);
    const n_sim = frames -| start_frame; // v14: saturating — a save-state at frame >= frames simulates nothing, never underflows
    try wav.ensureTotalCapacity(arena, 44 + n_sim * SAMPLES_PER_FRAME * 2);
    var hdr: [44]u8 = undefined;
    wavHeader(&hdr, n_sim * SAMPLES_PER_FRAME);
    try wav.appendSlice(arena, &hdr);

    // time-travel staging: per-frame hashes (record/rewind) + snapshot ring
    const want_hashes = rewind_n > 0 or record_path != null or hashes_path != null;
    var main_hashes: std.ArrayList(u64) = .empty;
    defer main_hashes.deinit(arena);
    var abi_hashes: std.ArrayList(u64) = .empty;
    defer abi_hashes.deinit(arena);
    if (hashes_path != null) try abi_hashes.ensureTotalCapacity(arena, frames);
    var main_inputs: std.ArrayList(u32) = .empty;
    defer main_inputs.deinit(arena);
    if (want_hashes) try main_hashes.ensureTotalCapacity(arena, frames);
    const raw_pool: ?u32 = input_actions.findRawPool();
    const has_raw = raw_pool != null;
    var main_raw: std.ArrayList([input_actions.RAW_WORDS]u32) = .empty;
    defer main_raw.deinit(arena);
    if (record_path != null and has_raw) try main_raw.ensureTotalCapacity(arena, frames);

    const snap_every: u32 = @max(1, frames / 64);
    var snaps: []tt.Snapshot = &.{};
    if (rewind_n > 0) {
        const n_slots = frames / snap_every + 1;
        snaps = try arena.alloc(tt.Snapshot, n_slots);
        @memset(snaps, .{ .frame = 0, .mem = &.{} });
        std.debug.print("time travel: snapshot ring {d} slots x {d}KB = {d}MB resident\n", .{
            n_slots, c.MEM_SIZE / 1024, n_slots * c.MEM_SIZE / (1024 * 1024),
        });
    }

    // chaos metrics: concurrency ceilings + threat-speed sampling. These
    // numbers ARE the anti-chaos contract: readable bullet budgets, weaver
    // weave amplitude, hunter speed under the player's.
    var max_bullets: u32 = 0;
    var max_enemies: u32 = 0;
    var max_ebullets: u32 = 0;
    var weaver_vy_min: i32 = 32767;
    var weaver_vy_max: i32 = -32768;
    var hunter_axis_max: i32 = 0;

    engine.prof_on = profile;

    var patch_buf: [256 * 1024]u8 = undefined;

    // ---------------- rollback netcode harness (v10) ------------------------
    // GGPO-style 2-player simulation built ENTIRELY on engine determinism:
    //   p0 = local inputs (known immediately), p1 = remote (arrives D frames
    //   late; local predicts hold-last). When the real p1 differs from the
    //   prediction, the session rolls back to the divergence frame, injects
    //   the corrected input history and re-simulates — then every resimmed
    //   hash MUST equal the golden (full-information) run's hash. This is
    //   the whole algorithm; UE needs a replication graph, Unity needs
    //   third-party middleware; Lila needs @memcpy. Determinism is the
    //   netcode.
    if (net2_frames > 0) {
        const D: u32 = 4; // remote input latency in frames
        const N = @min(net2_frames, frames);
        var sink: [SAMPLES_PER_FRAME]i16 = undefined;
        std.debug.print("\n== rollback netcode harness (2 players, {d}f latency {d}, hold-last prediction) ==\n", .{ N, D });

        // p1 script: the remote player holds each command for 100 frames —
        // deliberate transitions every 100f (gap >> latency D) so prediction
        // errors are ISOLATED: after each rollback the timeline is provably
        // back on the golden path before the next error lands. p0 (autopilot)
        // bits 0-3, p1 bits 8-11.
        const p1input = struct {
            fn f(frame: u32) u32 {
                var m: u32 = 0;
                switch ((frame / 100) % 3) {
                    0 => m |= 1 << 0, // left
                    1 => m |= 1 << 1, // right
                    else => m |= 1 << 3, // fire
                }
                return m << 8;
            }
        }.f;

        // capture the INITIAL state before the golden run touches it — this
        // is the frame-0 base both sessions must start from
        const snap0 = try tt.Snapshot.capture(arena, 0);

        // ---- golden pass: both inputs known in advance ----
        var golden: std.ArrayList(u64) = .empty;
        defer golden.deinit(arena);
        try golden.ensureTotalCapacity(arena, N);
        var f: u32 = 0;
        while (f < N) : (f += 1) {
            c.wr32(c.ADDR_INPUT, autopilot(f) | p1input(f));
            engine.frame(); checkLuaError();
            _ = audio.pull(&sink);
            try golden.append(arena, tt.stateHash(f));
        }

        // ---- predictive pass: p1 arrives D frames late ----
        snap0.restore();
        // ring backing store on the arena (5 x 2MB would smash the stack)
        const ring_mem = try arena.alloc(u8, (D + 1) * c.MEM_SIZE);
        var ring: [D + 1]tt.Snapshot = undefined;
        for (0..D + 1) |k| ring[k] = .{ .frame = 0, .mem = ring_mem[k * c.MEM_SIZE ..][0..c.MEM_SIZE] };
        var rollbacks: u32 = 0;
        var resim_frames: u64 = 0;
        var resim_ns: u64 = 0;
        var mismatches: u32 = 0;
        var pf: u32 = 0;
        while (pf < N) : (pf += 1) {
            // capture pre-frame state (ring of D+1 covers the max rollback)
            @memcpy(ring[pf % (D + 1)].mem, c.mem[0..]);
            ring[pf % (D + 1)].frame = pf;

            const pred_p1: u32 = if (pf == 0) 0 else p1input(pf - 1); // hold-last
            if (pf >= D) {
                // the remote input for frame pf-D has now arrived
                const late_p1 = p1input(pf - D);
                const pred_late: u32 = if (pf - D == 0) 0 else p1input(pf - D - 1);
                if (late_p1 != pred_late) {
                    // ROLLBACK: restore frame pf-D, resim with the corrected
                    // remote history, verify every resimmed hash vs golden.
                    // With isolated errors the base state is golden, so the
                    // resim MUST land exactly on the golden timeline.
                    const rb_from = pf - D;
                    ring[rb_from % (D + 1)].restore();
                    const t0 = engine.nowNs();
                    var k: u32 = rb_from;
                    while (k < pf) : (k += 1) {
                        // refresh the ring with the corrected timeline
                        @memcpy(ring[k % (D + 1)].mem, c.mem[0..]);
                        ring[k % (D + 1)].frame = k;
                        c.wr32(c.ADDR_INPUT, autopilot(k) | p1input(k));
                        engine.frame(); checkLuaError();
                        _ = audio.pull(&sink);
                        resim_frames += 1;
                        if (tt.stateHash(k) != golden.items[k]) mismatches += 1;
                    }
                    resim_ns +%= engine.nowNs() -| t0;
                    rollbacks += 1;
                }
            }
            // normal frame: p0 immediate, p1 predicted (hold-last).
            // No golden hash check here: during the D-frame prediction
            // window the timeline intentionally deviates until the rollback
            // lands (that is the entire point of prediction).
            c.wr32(c.ADDR_INPUT, autopilot(pf) | pred_p1);
            engine.frame(); checkLuaError();
            _ = audio.pull(&sink);
        }
        const final_hash = tt.stateHash(N - 1);
        std.debug.print("  rollbacks: {d} | frames resimulated: {d} | resim cost {d}us total ({d}us/rollback avg)\n", .{
            rollbacks,                     resim_frames, resim_ns / 1000,
            if (rollbacks > 0) resim_ns / 1000 / rollbacks else 0,
        });
        std.debug.print("  post-rollback convergence: {s} | final state == golden: {s}\n", .{
            if (mismatches == 0) "MATCH" else "DIVERGED",
            if (final_hash == golden.items[N - 1]) "YES" else "NO",
        });
        if (mismatches == 0 and final_hash == golden.items[N - 1]) {
            std.debug.print("  VERDICT: PASS — rollback converges bit-exactly; lockstep-safe\n", .{});
        } else {
            std.debug.print("  VERDICT: FAIL\n", .{});
            std.process.exit(1);
            return;
        }
        return;
    }

    var sim_ns_total: u64 = 0;
    // the movie: one hex mask per line, '#' comments and blanks skipped
    var movie_masks: []u32 = &.{};
    if (movie_path) |mp| {
        var mbuf: [64 * 1024]u8 = undefined;
        const text = dir.readFile(io, mp, &mbuf) catch |e| {
            std.debug.print("movie: cannot read {s}: {}\n", .{ mp, e });
            return e;
        };
        var list: std.ArrayList(u32) = .empty;
        var it = std.mem.tokenizeAny(u8, text, "\r\n");
        while (it.next()) |line0| {
            const line = std.mem.trim(u8, line0, " \t");
            if (line.len == 0 or line[0] == '#') continue;
            var hex_s = line;
            if (hex_s.len > 2 and hex_s[0] == '0' and (hex_s[1] == 'x' or hex_s[1] == 'X')) hex_s = hex_s[2..];
            const v = std.fmt.parseInt(u32, hex_s, 16) catch {
                std.debug.print("movie: bad mask '{s}' in {s}\n", .{ line, mp });
                return error.BadMovie;
            };
            try list.append(arena, v);
        }
        movie_masks = list.items;
        std.debug.print("movie: {d} input masks from {s}\n", .{ movie_masks.len, mp });
    }

    // Slice 2a native shims: raw device stream (`--device`) and keyboard
    // event script (`--keys`). Both write the hidden `__InputRaw` pool that
    // the baked input map reads; a cart without an input map refuses them.
    var device_frames: [][input_actions.RAW_WORDS]u32 = &.{};
    if (device_path) |dp| {
        var dbuf: [256 * 1024]u8 = undefined;
        const text = dir.readFile(io, dp, &dbuf) catch |e| {
            std.debug.print("device: cannot read {s}: {}\n", .{ dp, e });
            std.process.exit(1);
            return;
        };
        var list: std.ArrayList([input_actions.RAW_WORDS]u32) = .empty;
        var lit = std.mem.splitScalar(u8, text, '\n');
        while (lit.next()) |line0| {
            const line = std.mem.trim(u8, line0, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var toks = std.mem.tokenizeAny(u8, line, " \t");
            var w: [input_actions.RAW_WORDS]u32 = [_]u32{0} ** input_actions.RAW_WORDS;
            var nw: usize = 0;
            while (toks.next()) |tk| {
                if (nw >= input_actions.RAW_WORDS) {
                    std.debug.print("device: more than {d} words in a frame line ({s})\n", .{ input_actions.RAW_WORDS, dp });
                    std.process.exit(1);
                    return;
                }
                w[nw] = parseDeviceWord(tk) catch {
                    std.debug.print("device: bad word '{s}' in {s}\n", .{ tk, dp });
                    std.process.exit(1);
                    return;
                };
                nw += 1;
            }
            if (nw != input_actions.RAW_WORDS) {
                std.debug.print("device: frame line has {d} words, expected {d} ({s})\n", .{ nw, input_actions.RAW_WORDS, dp });
                std.process.exit(1);
                return;
            }
            try list.append(arena, w);
        }
        device_frames = list.items;
        std.debug.print("device: {d} raw frame(s) from {s}\n", .{ device_frames.len, dp });
    }
    var key_events: []InputKeyEv = &.{};
    if (keys_path) |kp| {
        var kbuf: [64 * 1024]u8 = undefined;
        const text = dir.readFile(io, kp, &kbuf) catch |e| {
            std.debug.print("keys: cannot read {s}: {}\n", .{ kp, e });
            std.process.exit(1);
            return;
        };
        var list: std.ArrayList(InputKeyEv) = .empty;
        var lit = std.mem.splitScalar(u8, text, '\n');
        while (lit.next()) |line0| {
            const line = std.mem.trim(u8, line0, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var toks = std.mem.tokenizeAny(u8, line, " \t");
            const ft = toks.next() orelse continue;
            const kn = toks.next() orelse {
                std.debug.print("keys: line needs `<frame> <KeyName> down|up`: '{s}'\n", .{line});
                std.process.exit(1);
                return;
            };
            const at = toks.next() orelse {
                std.debug.print("keys: line needs `<frame> <KeyName> down|up`: '{s}'\n", .{line});
                std.process.exit(1);
                return;
            };
            if (toks.next() != null) {
                std.debug.print("keys: trailing tokens on '{s}'\n", .{line});
                std.process.exit(1);
                return;
            }
            const fr = std.fmt.parseInt(u32, ft, 10) catch {
                std.debug.print("keys: bad frame '{s}' in {s}\n", .{ ft, kp });
                std.process.exit(1);
                return;
            };
            const bit = input_actions.keyBit(kn) orelse {
                std.debug.print("keys: unknown key name '{s}' in {s}\n", .{ kn, kp });
                std.process.exit(1);
                return;
            };
            const down = if (std.mem.eql(u8, at, "down")) true else if (std.mem.eql(u8, at, "up")) false else {
                std.debug.print("keys: action must be down or up, got '{s}' in {s}\n", .{ at, kp });
                std.process.exit(1);
                return;
            };
            try list.append(arena, .{ .frame = fr, .bit = bit, .down = down });
        }
        key_events = list.items;
        std.debug.print("keys: {d} event(s) from {s}\n", .{ key_events.len, kp });
    }
    if (device_frames.len > 0 and key_events.len > 0) {
        std.debug.print("--device and --keys are mutually exclusive\n", .{});
        std.process.exit(1);
        return;
    }
    if ((device_frames.len > 0 or key_events.len > 0) and !has_raw) {
        std.debug.print("--device/--keys need a cart with an input_map raw pool\n", .{});
        std.process.exit(1);
        return;
    }
    var key_ev_i: usize = 0;
    var keys_lo: u32 = 0;
    var keys_hi: u32 = 0;

    // general browser test hooks: scripted DOM events (click / setvalue / scroll)
    if (js_events_path) |ep| {
        var ebuf: [64 * 1024]u8 = undefined;
        const text = dir.readFile(io, ep, &ebuf) catch |e| {
            std.debug.print("js-events: cannot read {s}: {}\n", .{ ep, e });
            return e;
        };
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line0| {
            const line = std.mem.trim(u8, line0, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (js_event_n >= js_events.len) break;
            var pos: usize = 0;
            while (pos < line.len and line[pos] != ' ' and line[pos] != '\t') : (pos += 1) {}
            const frame = std.fmt.parseInt(u32, line[0..pos], 10) catch {
                std.debug.print("js-events: bad frame in '{s}'\n", .{line});
                return error.BadJsEvents;
            };
            while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
            const op_st = pos;
            while (pos < line.len and line[pos] != ' ' and line[pos] != '\t') : (pos += 1) {}
            const op_s = line[op_st..pos];
            while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
            const sel_st = pos;
            while (pos < line.len and line[pos] != ' ' and line[pos] != '\t') : (pos += 1) {}
            const sel_s = line[sel_st..pos];
            while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
            const payload = line[pos..];
            var ev = JsEvent{ .frame = frame };
            if (std.mem.eql(u8, op_s, "click")) ev.op = 0
            else if (std.mem.eql(u8, op_s, "setvalue")) ev.op = 1
            else if (std.mem.eql(u8, op_s, "scroll")) ev.op = 2
            else {
                std.debug.print("js-events: bad op '{s}'\n", .{op_s});
                return error.BadJsEvents;
            }
            ev.sel_len = @min(sel_s.len, ev.sel.len);
            @memcpy(ev.sel[0..ev.sel_len], sel_s[0..ev.sel_len]);
            if (ev.op == 1) {
                var k: usize = 0;
                while (k < payload.len and ev.val_len < ev.val.len) : (k += 1) {
                    var ch = payload[k];
                    if (ch == '\\' and k + 1 < payload.len) {
                        const nx = payload[k + 1];
                        if (nx == 'n') { ch = '\n'; k += 1; }
                        else if (nx == 't') { ch = '\t'; k += 1; }
                        else if (nx == 'r') { ch = '\r'; k += 1; }
                        else if (nx == '\\') { ch = '\\'; k += 1; }
                    }
                    ev.val[ev.val_len] = ch; ev.val_len += 1;
                }
            } else if (ev.op == 2) {
                ev.delta = std.fmt.parseFloat(f32, payload) catch 0;
            }
            js_events[js_event_n] = ev; js_event_n += 1;
        }
        std.debug.print("js-events: {d} events from {s}\n", .{ js_event_n, ep });
    }

    // R1: one buffer for the bench, not one a frame (300 x 786,432 B would
    // grow the arena by 236 MB).
    var bench_rgba: []u8 = &[_]u8{};
    if (bench_render and c.game_w > 0 and c.game_h > 0) {
        bench_rgba = arena.alloc(u8, @as(usize, c.game_w) * @as(usize, c.game_h) * 4) catch return error.OutOfMemory;
    }

    // Slice C3: full-frame HUD cost leg. Same cart, same frames, HUD on vs
    // HUD off, 5 independent runs each (thread CPU clock, median + spread).
    // engine.init resets the cart between runs; a final re-init leaves the
    // normal run's state untouched.
    if (carhud_bench and start_frame == 0) {
        var runs_on: [5]u64 = undefined;
        var runs_off: [5]u64 = undefined;
        var run: usize = 0;
        while (run < 10) : (run += 1) {
            const off = (run % 2) == 1;
            engine.hud_off = off;
            const brc = engine.init(blob);
            if (brc != 0) {
                std.debug.print("carhud-bench: re-init failed rc={d}\n", .{brc});
                std.process.exit(1);
                return;
            }
            engine.rememberSchema();
            const t0 = benchNowNs();
            var bf: u32 = 0;
            while (bf < frames) : (bf += 1) {
                c.wr32(c.ADDR_INPUT, 0);
                engine.frame(); checkLuaError();
            }
            const dt = benchNowNs() - t0;
            if (off) runs_off[run / 2] = dt else runs_on[run / 2] = dt;
        }
        for (0..2) |which| {
            const runs = if (which == 0) &runs_on else &runs_off;
            for (runs, 0..) |_, ai| {
                var bi = ai;
                while (bi > 0 and runs[bi - 1] > runs[bi]) : (bi -= 1) {
                    const tmp = runs[bi];
                    runs[bi] = runs[bi - 1];
                    runs[bi - 1] = tmp;
                }
            }
            const fi: f64 = @floatFromInt(@max(frames, 1));
            std.debug.print("CARHUDBENCH hud={s} frames={d} runs=5 median_ns={d} min_ns={d} max_ns={d} per_frame_ns={d:.1}\n", .{
                if (which == 0) "on" else "off",
                frames, runs[2], runs[0], runs[4],
                @as(f64, @floatFromInt(runs[2])) / fi,
            });
        }
        engine.hud_off = false;
        const rrc = engine.init(blob);
        if (rrc != 0) {
            std.debug.print("carhud-bench: final re-init failed rc={d}\n", .{rrc});
            std.process.exit(1);
            return;
        }
        engine.rememberSchema();
    }

    var live_out: ?LiveAudioOut = null;
    var live_t0_ns: i96 = 0;
    // Slice 14c-3: 48 kHz mixer output sink (null / capture:<wav> / alsa).
    var mix_sink: ?audio_sink.AudioSink = null;
    if (audio_sink_spec) |spec| {
        const total_frames: u64 = @as(u64, n_sim) * 256;
        switch (audio_sink.open(io, spec, total_frames)) {
            .sink => |s| {
                mix_sink = s;
                std.debug.print("audio sink: {s} opened ({d} frames @ 48000 Hz stereo S16_LE, 256-frame blocks)\n", .{ spec, total_frames });
            },
            .err => |e| std.debug.print("audio sink: {s} for '{s}'; continuing without sink\n", .{ e, spec }),
        }
    }
    if (live_audio) {
        live_out = openLiveAudio();
        if (live_out == null) {
            mix_wav = true;
        } else {
            live_t0_ns = Io.Clock.awake.now(io).nanoseconds;
        }
    }

    var frame: u32 = start_frame;
    var js_ev_i: usize = 0;
    while (frame < frames) : (frame += 1) {
        if (@import("turbo_boot.zig").census and frame % 300 == 0) @import("turbo_boot.zig").printCensus(frame);
        // deterministic live coding: swap the bytecode mid-run; entity +
        // page-0 state survive when the schema hash matches
        if (frame == patch_at) {
            const fresh = dir.readFile(io, patch_path.?, &patch_buf) catch |e| {
                std.debug.print("patch: cannot read {s}: {}\n", .{ patch_path.?, e });
                std.process.exit(1);
                return;
            };
            const preserved = engine.hotSwap(fresh);
            // v23.10: the compiled table is pinned to the ORIGINAL image;
            // after a hot-swap the fn indices may point elsewhere. Uninstall
            // and continue on the interpreter — correctness over speed.
            if (aot_on) {
                bridge.lila_aot_uninstall();
                aot_on = false;
                std.debug.print("aot: uninstalled for hot-swap (patched image != compiled image) — interpreter continues\n", .{});
            }
            std.debug.print("patch: hot-swap @ frame {d}: state_preserved={} instrs={d}\n", .{ frame, preserved, c.instr_count });
        }
        // full save-state write
        if (frame == snap_at) {
            var snap = try tt.Snapshot.capture(arena, frame);
            snap.scalars = tt.readScalars();
            const image = try tt.serialize(arena, snap);
            try dir.writeFile(io, .{ .sub_path = snap_path.?, .data = image });
            std.debug.print("save-state: wrote {s} ({d}KB @ frame {d})\n", .{ snap_path.?, image.len / 1024, frame });
        }
        // snapshot ring capture (pre-frame state)
        if (rewind_n > 0 and frame % snap_every == 0) {
            snaps[frame / snap_every] = try tt.Snapshot.capture(arena, frame);
        }

        var input_word: u32 = if (noauto) 0 else autopilot(frame);
        // --movie: the file is the whole input stream. No autopilot, no seed
        // mixing (a guest replaying the same file writes the same word).
        if (movie_masks.len > 0) {
            input_word = if (frame < movie_masks.len) movie_masks[frame] else 0;
        }
        // v94: the seed enters the deterministic input stream (the engine has
        // no RNG hook); same seed -> same timeline, other seed -> other game
        if (movie_masks.len == 0 and mosaic_boot and seed != 0 and frame < 8) {
            const mix: u32 = @truncate(seed *% 0x9E3779B97F4A7C15);
            input_word ^= mix;
        }
        // Slice 2a: host raw device snapshot -> hidden `__InputRaw` pool.
        // The baked poll (running before the game update) turns it into
        // action values; zero raw state is neutral, never an error.
        var raw_words: [input_actions.RAW_WORDS]u32 = [_]u32{0} ** input_actions.RAW_WORDS;
        if (has_raw) {
            if (device_frames.len > 0) {
                if (frame < device_frames.len) raw_words = device_frames[frame];
            } else if (key_events.len > 0) {
                while (key_ev_i < key_events.len and key_events[key_ev_i].frame == frame) : (key_ev_i += 1) {
                    const ev = key_events[key_ev_i];
                    if (ev.bit < 32) {
                        const mask: u32 = @as(u32, 1) << @intCast(ev.bit);
                        if (ev.down) keys_lo |= mask else keys_lo &= ~mask;
                    } else {
                        const mask: u32 = @as(u32, 1) << @intCast(ev.bit - 32);
                        if (ev.down) keys_hi |= mask else keys_hi &= ~mask;
                    }
                }
                raw_words[0] = keys_lo;
                raw_words[1] = keys_hi;
            }
            if (!input_actions.writeRaw(raw_pool.?, &raw_words)) {
                std.debug.print("input: raw pool write failed at frame {d}\n", .{frame});
                std.process.exit(1);
                return;
            }
        }
        if (record_path != null and has_raw) try main_raw.append(arena, raw_words);
        c.wr32(c.ADDR_INPUT, input_word);
        while (js_ev_i < js_event_n and js_events[js_ev_i].frame == frame) : (js_ev_i += 1) {
            const ev = js_events[js_ev_i];
            const jsmod = @import("dom_js.zig");
            var ok = false;
            if (ev.op == 0) ok = jsmod.debugClick(ev.sel[0..ev.sel_len])
            else if (ev.op == 1) ok = jsmod.debugSetValue(ev.sel[0..ev.sel_len], ev.val[0..ev.val_len])
            else ok = jsmod.debugScroll(ev.sel[0..ev.sel_len], ev.delta);
            std.debug.print("js-event frame={d} op={d} selector={s} ok={}\n", .{ frame, ev.op, ev.sel[0..ev.sel_len], ok });
        }
        const frame_t0: u64 = if (timings_flag) engine.nowNs() else 0;
        engine.frame(); checkLuaError();
        if (nav_probe_flag) {
            if (comptime @import("engine_config.zig").NAVMESH) {
                const nav = @import("navmesh.zig");
                std.debug.print("navprobe frame={d} a0=({d},{d}) a1=({d},{d})\n", .{ frame, nav.agentRead(0, 0), nav.agentRead(0, 1), nav.agentRead(1, 0), nav.agentRead(1, 1) });
            }
        }
        if (js_dump_sample_n > 0) {
            for (js_dump_sample_list[0..js_dump_sample_n]) |df| {
                if (df == frame) {
                    const js = @import("dom_js.zig");
                    if (js.isActive()) {
                        std.debug.print("DOM_DUMP_SAMPLE frame={d}\n", .{frame});
                        js.debugDump();
                    }
                }
            }
        }
        if (js_ppm_path) |jp| {
            const single = frame == js_ppm_at;
            var sample = false;
            for (js_ppm_sample_list[0..js_ppm_sample_n]) |sf| {
                if (sf == frame) sample = true;
            }
            if (single or sample) {
                const js = @import("dom_js.zig");
                if (js.isActive()) {
                    const jw = js.frameWidth();
                    const jh = js.frameHeight();
                    const src = js.frameRGB();
                    const phdr = std.fmt.allocPrint(arena, "P6\n{d} {d}\n255\n", .{ jw, jh }) catch return error.OutOfMemory;
                    const whole = arena.alloc(u8, phdr.len + src.len) catch return error.OutOfMemory;
                    @memcpy(whole[0..phdr.len], phdr);
                    @memcpy(whole[phdr.len..], src);
                    if (single) {
                        try dir.writeFile(io, .{ .sub_path = jp, .data = whole });
                        std.debug.print("js-ppm frame={d} {d}x{d} -> {s} ({d}B)\n", .{ frame, jw, jh, jp, whole.len });
                    }
                    if (sample) {
                        const sp = std.fmt.allocPrint(arena, "{s}.f{d:0>4}", .{ jp, frame }) catch return error.OutOfMemory;
                        try dir.writeFile(io, .{ .sub_path = sp, .data = whole });
                        std.debug.print("js-ppm sample frame={d} {d}x{d} -> {s} ({d}B)\n", .{ frame, jw, jh, sp, whole.len });
                    }
                }
            }
        }
        const frame_dt: u64 = if (timings_flag) engine.nowNs() -| frame_t0 else 0;
        var live_dead = false;
        if (live_out) |*lv| {
            const total = audio.d2OutFrames();
            if (!feedLiveAudio(lv, total)) {
                std.debug.print("live audio: write failed at sent={d}/{d} frames; continuing with WAV fallback\n", .{ lv.sent, total });
                closeLiveAudio(lv);
                live_dead = true;
            } else {
                // Pace playback to 60 Hz (735 frames/frame at 44100 Hz) so the
                // blocks stream while the cart runs rather than all at once.
                const sim_frames: u64 = (frame + 1 - start_frame) * 735;
                const target_ns: i96 = @intCast(sim_frames * 1_000_000_000 / 44100);
                const now_ns = Io.Clock.awake.now(io).nanoseconds;
                const deadline = live_t0_ns + target_ns;
                if (now_ns < deadline) {
                    io.sleep(Io.Duration.fromNanoseconds(deadline - now_ns), .awake) catch {};
                }
            }
        }
        if (live_dead) {
            live_out = null;
            mix_wav = true;
        }
        if (timings_flag) sim_ns_total +|= frame_dt;
        if (@import("turbo_boot.zig").coin_max) {
            const cc = @import("turbo_boot.zig").coinInstances();
            if (cc > coin_max_n) {
                coin_max_n = cc;
                coin_max_f = frame;
            }
        }
        if (timings_flag and (frame == 0 or frame == frames / 2 or frame == frames - 1)) {
            const ms: f64 = @as(f64, @floatFromInt(frame_dt)) / 1e6;
            const dot_ns: u64 = engine.prof_opt_last_ns;
            std.debug.print("turbo timing f={d} ms={d:.3} opt_ms={d:.4}\n", .{
                frame, ms, @as(f64, @floatFromInt(dot_ns)) / 1e6,
            });
        }
        // the row colour probe: draw frame 0, then measure the rows it built.
        // The probe exits by itself: 0 clean, 3 when it finds under three
        // colour rows (a probe that measured nothing must never look green).
        if (row_probe_after_flag and frame == 0 and c.game_w > 0 and c.game_h > 0) {
            const gw0 = c.game_w;
            const gh0 = c.game_h;
            const rgba0 = arena.alloc(u8, @as(usize, gw0) * gh0 * 4) catch return error.OutOfMemory;
            @import("turbo_boot.zig").cur_frame = 0;
            _ = turbo_boot.renderFrame(arena, gw0, gh0, rgba0) catch 0;
            if (@import("turbo_boot.zig").probe_quad) @import("turbo_boot.zig").probeQuadFrame();
        }

        // pull exactly one frame of audio (--no-audio: silence, and the audio
        // plane stays at its initial zeroes — the wasm-tier comparison)
        if (!no_audio) _ = audio.pull(&pcm);
        for (pcm) |s| {
            var b: [2]u8 = undefined;
            std.mem.writeInt(i16, &b, s, .little);
            try wav.appendSlice(arena, &b);
        }
        if (audio_render_path != null or mix_sink != null) {
            var al: [256]i16 = undefined;
            var ar: [256]i16 = undefined;
            @import("audio.zig").copyLatestBlock(&al, &ar);
            if (mix_sink) |*sk| {
                if (!sk.writeBlock(io, &al, &ar)) {
                    std.debug.print("audio sink: E_AUDIO_SINK_WRITE ({s}); continuing without sink\n", .{sk.path});
                    sk.close(io);
                    mix_sink = null;
                }
            }
            if (audio_render_path != null) {
                var ab: [1024]u8 = undefined;
                var ak: usize = 0;
                while (ak < 256) : (ak += 1) {
                    std.mem.writeInt(i16, ab[ak * 4 ..][0..2], al[ak], .little);
                    std.mem.writeInt(i16, ab[ak * 4 + 2 ..][0..2], ar[ak], .little);
                }
                try audio_render_samples.appendSlice(arena, &ab);
            }
        }

        if (want_hashes) {
            try main_hashes.append(arena, tt.stateHash(frame));
            try main_inputs.append(arena, c.rd32(c.ADDR_INPUT));
            if (hashes_path != null) try abi_hashes.append(arena, tt.stateHash(c.rd32(c.ADDR_FRAME)));
        }
        if (ppm_dir) |pdd| {
            if (domStateArray()) |dsid| {
                dir.createDirPath(io, pdd) catch {};
                const db = domFramePpm(arena, dsid) catch return error.OutOfMemory;
                const dp = std.fmt.allocPrint(arena, "{s}/dom_f{d:0>4}.ppm", .{ pdd, frame }) catch return error.OutOfMemory;
                dir.writeFile(io, .{ .sub_path = dp, .data = db }) catch {};
            } else if (@import("ui_controls.zig").active()) {
                dir.createDirPath(io, pdd) catch {};
                const db = @import("ui_controls.zig").framePpm(arena) catch return error.OutOfMemory;
                const dp = std.fmt.allocPrint(arena, "{s}/ui_f{d:0>4}.ppm", .{ pdd, frame }) catch return error.OutOfMemory;
                dir.writeFile(io, .{ .sub_path = dp, .data = db }) catch {};
            }
        }
        // v94: the three pictures (frame 0, the middle, the last) through the
        // Mosaic plane — never through the old sprite pass-through
        // Q12: the ramp probe needs the LAST frame composed even when no PPM
        // directory is named (the ramp leg writes no picture it cannot use).
        const ramp_frame = @import("turbo_boot.zig").ramp_probe and frame + 1 == frames;
        // R1: --bench-render composes every frame; the picture flags keep their
        // three frames. The plane writes no hashed byte either way.
        const pic_frame = bench_render or frame == 0 or frame == frames / 2 or frame == frames - 1;
        if (mosaic_boot and (bench_render or ppm_dir != null or ramp_frame or probe_pixel_on or turbo_boot.shadows) and pic_frame) {
            const pd = ppm_dir;
            // the caller names the directory; create it (the gate's tmp dirs
            // do not exist yet, and a screenshot flag should not need mkdir)
            if (pd) |pdx| dir.createDirPath(io, pdx) catch {};
            if (c.game_w > 0 and c.game_h > 0) {
                const gw = c.game_w;
                const gh = c.game_h;
                const rgba = if (bench_render) bench_rgba else (arena.alloc(u8, @as(usize, gw) * gh * 4) catch return error.OutOfMemory);
                @import("turbo_boot.zig").cur_frame = frame;
                @import("turbo_boot.zig").cur_frame = frame;
                const np = turbo_boot.renderFrame(arena, gw, gh, rgba) catch 0;
                if (@import("turbo_boot.zig").probe_quad) @import("turbo_boot.zig").probeQuadFrame();
                // R3: the winning row of every pixel, so a pixel that moved can
                // be traced to the row that won it before and after (with
                // --dbg-rows, which fills dbg_ids)
                if (dump_rowids) {
                    dir.createDirPath(io, "build/rowids") catch {};
                    const idpath = std.fmt.allocPrint(arena, "build/rowids/ids_f{d:0>4}.bin", .{frame}) catch return error.OutOfMemory;
                    try dir.writeFile(io, .{ .sub_path = idpath, .data = std.mem.sliceAsBytes(@import("turbo_boot.zig").dbg_ids[0..]) });
                    const nr0 = @min(turbo_boot.last_rows, 4096);
                    var kb: [4096]u8 = undefined;
                    var ri: usize = 0;
                    while (ri < nr0) : (ri += 1) kb[ri] = turbo_boot.rowKind(ri);
                    const kpath = std.fmt.allocPrint(arena, "build/rowids/kinds_f{d:0>4}.bin", .{frame}) catch return error.OutOfMemory;
                    try dir.writeFile(io, .{ .sub_path = kpath, .data = kb[0..nr0] });
                }
                if (probe_pixel_on and c.game_w > 0 and c.game_h > 0) {
                    turbo_boot.cur_frame = frame;
                    turbo_boot.probePixelAt(probe_pixel_at & 0xFFFF, probe_pixel_at >> 16, gw, gh);
                }
                if (turbo_boot.shadows and !bench_render) {
                    std.debug.print("SHADOW f={d} casters={d} texels={d} corrupt={}\n", .{
                        frame, turbo_boot.shadow_casters, turbo_boot.shadow_texels, turbo_boot.corrupt_shadow,
                    });
                }
                if (np == 0) {
                    std.debug.print("turbo frame {d}: the Mosaic plane is empty (0 sprites drawn)\n", .{frame});
                } else if (pd) |pdd| {
                    const rgb = arena.alloc(u8, @as(usize, gw) * gh * 3) catch return error.OutOfMemory;
                    for (0..@as(usize, gw) * gh) |px| {
                        rgb[px * 3 + 0] = rgba[px * 4 + 0];
                        rgb[px * 3 + 1] = rgba[px * 4 + 1];
                        rgb[px * 3 + 2] = rgba[px * 4 + 2];
                    }
                    const phdr = std.fmt.allocPrint(arena, "P6\n{d} {d}\n255\n", .{ gw, gh }) catch return error.OutOfMemory;
                    const whole = std.mem.concat(arena, u8, &.{ phdr, rgb }) catch return error.OutOfMemory;
                    const path = std.fmt.allocPrint(arena, "{s}/turbo_f{d:0>4}.ppm", .{ pdd, frame }) catch return error.OutOfMemory;
                    try dir.writeFile(io, .{ .sub_path = path, .data = whole });
                    std.debug.print("turbo frame {d}: {d} Mosaic rows (box={d} capsule={d} sphere={d} mesh={d}, 0 discs), {d} hits -> {s} ({d}B)\n", .{ frame, np, turbo_boot.last_box, turbo_boot.last_capsule, turbo_boot.last_sphere, turbo_boot.last_mesh, turbo_boot.last_hits, path, whole.len });
                }
            }
        }

        if (@import("turbo_boot.zig").coin_max and frame + 1 == frames) {
            std.debug.print("COINMAX inst={d} at f={d}\n", .{ coin_max_n, coin_max_f });
        }
        // Q12: the ramp probe's verdict ends the run AFTER the picture landed
        if (ramp_frame and @import("turbo_boot.zig").ramp_rc != 0) std.process.exit(@import("turbo_boot.zig").ramp_rc);

        // periodic gameplay trace (score/lives/wave + entity census); adapts
        // to the game's schema instead of assuming the shooter's globals
        if (frame % 150 == 149) {
            if (n_globals >= 5) {
                // shooter-shaped schema (score/hi/wave/lives/over/...):
                // labeled trace. Fewer globals -> generic census below.
                std.debug.print("  f{d:0>4}: score={d} lives={d} wave={d} enemies={d} bullets={d}\n", .{
                    frame + 1, ent.globalLoad(tfScore),
                    ent.globalLoad(tfScore + 3),
                    ent.globalLoad(tfScore + 2),
                    ent.count(2), ent.count(1),
                });
            } else {
                var tbuf: [128]u8 = undefined;
                var ts: usize = 0;
                var t: u32 = 0;
                while (t < c.n_entities and ts + 16 < tbuf.len) : (t += 1) {
                    const w = std.fmt.bufPrint(tbuf[ts..], "t{d}={d} ", .{ t, ent.count(t) }) catch break;
                    ts += w.len;
                }
                if (n_globals >= 1) {
                    std.debug.print("  f{d:0>4}: score={d} {s}\n", .{ frame + 1, ent.globalLoad(tfScore), tbuf[0..ts] });
                } else {
                    std.debug.print("  f{d:0>4}: {s}\n", .{ frame + 1, tbuf[0..ts] });
                }
            }
        }

        // chaos-metric sampling (shooter schema only — other games skip)
        if (metricsOk) {
            var idx = ent.nextLive(2, 0);
            while (idx != 0xFFFFFFFF) {
                const h = idx | (@as(u32, ent.genOf(2, idx)) << 20);
                const beh = ent.fieldLoad(tfEnemyBeh, h);
                if (beh == 1) { // weaver: vy weave amplitude (raw Q24.8)
                    const vy = signed17(ent.fieldLoad(tfEnemyVy, h));
                    if (vy < weaver_vy_min) weaver_vy_min = vy;
                    if (vy > weaver_vy_max) weaver_vy_max = vy;
                } else if (beh == 2) { // hunter: per-axis speed ceiling
                    const vx = signed17(ent.fieldLoad(tfEnemyVx, h));
                    const vy = signed17(ent.fieldLoad(tfEnemyVy, h));
                    const sp = @max(if (vx < 0) -vx else vx, if (vy < 0) -vy else vy);
                    if (sp > hunter_axis_max) hunter_axis_max = sp;
                }
                idx = ent.nextLive(2, idx + 1);
            }
            var bidx = ent.nextLive(1, 0);
            var neb: u32 = 0;
            while (bidx != 0xFFFFFFFF) {
                const bh = bidx | (@as(u32, ent.genOf(1, bidx)) << 20);
                if (ent.fieldLoad(tfBulletKind, bh) == 1) neb += 1;
                bidx = ent.nextLive(1, bidx + 1);
            }
            if (neb > max_ebullets) max_ebullets = neb;
            if (ent.count(1) > max_bullets) max_bullets = ent.count(1);
            if (ent.count(2) > max_enemies) max_enemies = ent.count(2);
        }

        // snapshot frames of interest (v66: headless — the report is the
        // stream + sim state; pixels are a GPU host's job)
        if (frame == 0 or frame == 90 or frame == 300 or frame == frames - 1) {
            std.debug.print("  frame {d}: stream={d} verts player={d} enemy={d} bullet={d} score={d}\n", .{
                frame, @import("render.zig").streamCount(), ent.count(0), ent.count(2), ent.count(1),
                ent.globalLoad(tfScore),
            });
        }
        // v93 slice 2c: read the LAST vertex back through the one accessor —
        // this is the proof the overflow bytes landed where they should.
        // v93 slice 3: the 4 KiB dirty root vs its full recompute vs the
        // legacy streaming hash — measured on a REAL cart, printed once.
        if (probe_flag and frame == frames - 1) {
            const sr = @import("sim_root.zig");
            const fno = c.rd32(c.ADDR_FRAME);
            const tree = sr.root(fno);
            const full = sr.fullRoot(fno);
            const legacy = tt.stateHashLegacy(fno);
            std.debug.print("simroot: frame={d} windows={d} tree={X} full={X} legacy={X} tree_eq_full={} legacy_eq={}\n", .{
                fno, sr.windowCount(), tree, full, legacy, tree == full, tree == legacy,
            });
        }
        if (probe_flag and frame == frames - 1) {
            if (domAuxArray()) |asid| {
                const aux = @import("dom_2d.zig");
                const pr = aux.probe(asid);
                std.debug.print("domaux: audio_hash={X:0>8}{X:0>8} canvas_frame={d} quads={d} grads={d} audio_samples={d} audio_peak={d:.4} polls={d} tick={d} touch_starts={d} touch_moves={d} touch_ends={d} key_down={X} key_press={X} touch_phase={d} touch_x={d:.3} touch_y={d:.3}\n", .{
                    @as(u32, @truncate(pr.audio_hash >> 32)), @as(u32, @truncate(pr.audio_hash)),
                    pr.canvas_frame, pr.quads, pr.grad_n, pr.audio_samples, pr.audio_peak,
                    pr.polls, pr.tick, pr.touch_starts, pr.touch_moves, pr.touch_ends,
                    pr.key_down, pr.key_press, pr.touch_phase, pr.touch_x, pr.touch_y,
                });
            }
        }
        if (probe_flag and frame == frames - 1) {
            const render = @import("render.zig");
            const n = render.streamCount();
            if (n > 0) {
                if (render.vertBytes(n - 1)) |lb| {
                    const lx = std.mem.readInt(i16, lb[0..2], .little);
                    const ly = std.mem.readInt(i16, lb[2..4], .little);
                    std.debug.print("outarena: verts={d} window={d} overflow_bytes={d} last=({d},{d})\n", .{
                        n, render.streamCap(), @import("out_arena.zig").usedBytes(.stream), lx, ly,
                    });
                }
            }
        }
    }

    if (live_out) |*lv| {
        const total = audio.d2OutFrames();
        if (total > lv.sent) {
            _ = liveWriteFrames(lv, audio.d2OutL(), audio.d2OutR(), lv.sent, total - lv.sent);
        }
        closeLiveAudio(lv);
        live_out = null;
    }

    // v97 Q8c: the value-stack latch FAILS THE RUN. A refused push lost an
    // argument cell, so any entity spawned after it holds stale values — the
    // "tray arguments from nowhere" corruption. Nothing is drawn with them.
    if (c.stack_overflow != 0) {
        std.debug.print("stack: OVERFLOW latched (value stack full at {d} of {d} cells) — a statement spawn leaves its handle cell on the stack, so one call may leave at most {d} cells; every value pushed after that is gone\n", .{ c.stack_overflow, @import("vm.zig").STACK_SIZE, @import("vm.zig").STACK_SIZE });
        std.process.exit(6);
    }

    // v97: the flat solids list's overflow latch FAILS THE RUN, exactly like
    // the drawq ring below: a solid beyond the cap is dropped from collision
    // and from rays, and a silent drop is corruption, not degradation.
    if (c.solids_overflow != 0) {
        std.debug.print("solids list: OVERFLOW latched ({d} solids requested, cap {d}) — the flat solids list is full; a solid beyond the cap would be dropped from collision and rays\n", .{ c.solids_overflow, engine.solidCap() });
        std.process.exit(5);
    }

    // v97 Q9: an area box beyond the cap would NEVER fire enter/leave (the
    // inside latch is one bit per box), so the run fails by name, exit 7.
    if (c.area_overflow != 0) {
        std.debug.print("areas: OVERFLOW latched ({d} area boxes requested, cap {d}) — the inside latch is one bit per box, so a box above the cap would never fire enter/leave; a cart may declare at most {d} area box(es)\n", .{ c.area_overflow, engine.areaCap(), engine.areaCap() });
        std.process.exit(7);
    }

    // v78 STAGED-B: the overflow latch FAILS THE RUN (docs/OPT_RENDER.md
    // section 8 — dropped draws are corruption, not degradation; the
    // manifest's capacities are hard ring limits). The engine latched the
    // slot; a cart whose rings overflowed exits nonzero here (the flood
    // negative's contract). -3 is the bridge's own named path (a row the
    // module refused — ERR_LIMIT_DRAWQ's staging twin).
    if (c.drawq_overflow_slot >= 0 or c.drawq_bridge_rc < 0) {
        std.debug.print("drawq plane: OVERFLOW latched (slot {d}, bridge rc {d}) — the render manifest's ring cap was exceeded; dropped rows are corruption, not degradation\n", .{ c.drawq_overflow_slot, c.drawq_bridge_rc });
        // The DRAWQ WRITE stage's own numbers: what the draw fns submitted,
        // what landed, what the ring refused. A failing run must say where
        // the rows died instead of leaving the render path looking empty.
        var sub: u32 = 0;
        var acc: u32 = 0;
        var rej: u32 = 0;
        var bs: u32 = 0;
        const nsl = drawq_plane.slotCount_all();
        var sbuf: [512]u8 = undefined;
        var sw: usize = 0;
        while (bs < nsl) : (bs += 1) {
            const at = drawq_plane.slotAttempts(bs);
            const landed = drawq_plane.slotCount(bs);
            const refused = drawq_plane.slotRefusals(bs);
            sub += at;
            acc += landed;
            rej += refused;
            const piece = std.fmt.bufPrint(sbuf[sw..], " slot{d}={d}/{d}/{d}", .{ bs, at, landed, refused }) catch sbuf[sw..0];
            sw += piece.len;
        }
        std.debug.print("drawq plane: rows submitted {d}, accepted {d}, rejected {d} — per slot submitted/accepted/rejected:{s}\n", .{ sub, acc, rej, sbuf[0..sw] });
        std.process.exit(4);
    }

    // v78: the drawq plane dump — the LAST frame's rows in ring order.
    // Deterministic by construction (append order = the VM's execution
    // order; both tiers append through the one lila_drawq leaf), so an
    // interp dump vs an --aot dump comparing byte-identical is the PLANE
    // leg of the tier differential (the movie chain covers only c.mem).
    if (dump_drawq_path) |dp| {
        // format 2: header [DQPL][ver u32][row_abi u32][n_slots u32]
        // [total u32][overflow i32], then per slot [kind u8][count u32]
        // and per row [24 B full view][kind u8]. HEAP-ALLOCATED and sized
        // by the plane — a >10,000-row frame has no dump ceiling either.
        const n_slots = drawq_plane.slotCount_all();
        var total: u32 = 0;
        var s: u32 = 0;
        while (s < n_slots) : (s += 1) total += drawq_plane.slotCount(s);
        // v1 is the legacy shape (24 B rows, no kind byte) so the existing
        // DQPL readers keep working; only the 64 B row writes v2.
        const v2 = drawq_plane.rowBytes() == 64;
        const row_extra: usize = if (v2) 1 else 0;
        const head_bytes: usize = if (v2) 28 else 20;
        const need = head_bytes + @as(usize, n_slots) * 5 + @as(usize, total) * (24 + row_extra);
        const dbuf = std.heap.page_allocator.alloc(u8, need) catch return error.OutOfMemory;
        defer std.heap.page_allocator.free(dbuf);
        var dn: usize = 0;
        const put32 = struct {
            fn f(b: []u8, at: *usize, v: u32) void {
                std.mem.writeInt(u32, b[at.*..][0..4], v, .little);
                at.* += 4;
            }
        }.f;
        @memcpy(dbuf[0..4], "DQPL");
        dn = 4;
        put32(dbuf, &dn, if (v2) 2 else 1); // format version
        if (v2) put32(dbuf, &dn, drawq_plane.rowBytes());
        put32(dbuf, &dn, n_slots);
        put32(dbuf, &dn, total);
        put32(dbuf, &dn, @bitCast(drawq_plane.overflowSlot()));
        s = 0;
        while (s < n_slots) : (s += 1) {
            dbuf[dn] = drawq_plane.slotKind(s);
            dn += 1;
            put32(dbuf, &dn, drawq_plane.slotCount(s));
            var ri: u32 = 0;
            const nr = drawq_plane.slotCount(s);
            while (ri < nr) : (ri += 1) {
                // v87 R3 (v89 per-slot stride): the dump serializes the
                // FULL 24 B view (the folded slot's baked constants
                // re-injected, a varying field read from its 24 B row —
                // the bytes are the 24 B path's), plus the row's resolved
                // kind byte (v93: the six-kind round trip's proof).
                const full = drawq_plane.rowFullAt(s, ri);
                @memcpy(dbuf[dn..][0..24], std.mem.asBytes(&full));
                dn += 24;
                if (v2) {
                    dbuf[dn] = drawq_plane.kindAt(s, ri);
                    dn += 1;
                }
            }
        }
        try dir.writeFile(io, .{ .sub_path = dp, .data = dbuf[0..dn] });
        std.debug.print("drawq plane: {d} slots, {d} rows, {d} B rows, {d} B arena, {d} row capacity, overflow slot {d} -> {s} ({d}B)\n", .{ n_slots, total, drawq_plane.rowBytes(), drawq_plane.arenaBytes(), drawq_plane.arenaCapacityRows(), drawq_plane.overflowSlot(), dp, dn });
    }

    // v85: --ppm FILE — the LAST frame presented (THE SCREENSHOT). The
    // game's own drawq plane staged the bridge's table + frame at the
    // end of the run (engine.zig's update tail); here we render every
    // tile through the same ABI the hosts use, then present. Nothing
    // new is computed — the oracle bytes in, the filmic tail out.
    if (stream_hash_flag) {
        const render = @import("render.zig");
        const n = render.streamCount();
        var h: u64 = 0xcbf29ce484222325;
        var vi: u32 = 0;
        while (vi < n) : (vi += 1) {
            if (render.vertBytes(vi)) |v| {
                for (v) |byte| {
                    h ^= byte;
                    h *%= 0x100000001b3;
                }
            }
        }
        std.debug.print("stream: verts={d} hash=0x{X}\n", .{ n, h });
    }
    if (tex_active) {
        const tr = @import("texraster.zig");
        tr.renderFrame();
        if (tex_bench) {
            var runs: [5]u64 = undefined;
            var ri: usize = 0;
            while (ri < 5) : (ri += 1) {
                const t0 = benchNowNs();
                tr.renderFrame();
                runs[ri] = benchNowNs() -| t0;
            }
            // insertion sort the 5 samples; median = runs[2]
            var si: usize = 1;
            while (si < 5) : (si += 1) {
                const v = runs[si];
                var sj: usize = si;
                while (sj > 0 and runs[sj - 1] > v) : (sj -= 1) runs[sj] = runs[sj - 1];
                runs[sj] = v;
            }
            const bench_mode: []const u8 = if (tex_flat) "flat" else switch (tr.last_filter_mode) {
                1 => "bilinear",
                2 => "mips",
                3 => "mode3",
                else => "nearest",
            };
            std.debug.print("TEXBENCH mode={s} median_ns={d} runs_ns=", .{ bench_mode, runs[2] });
            var rk: usize = 0;
            while (rk < 5) : (rk += 1) std.debug.print("{d}{s}", .{ runs[rk], if (rk == 4) "\n" else "," });
        }
        if (tex_ppm_path) |pp| {
            const w = tr.frameWidth();
            const h = tr.frameHeight();
            const src = tr.fbSlice();
            if (w > 0 and h > 0 and src.len >= @as(usize, w) * h * 4) {
                const tex_hdr = std.fmt.allocPrint(arena, "P6\n{d} {d}\n255\n", .{ w, h }) catch return error.OutOfMemory;
                const whole = arena.alloc(u8, tex_hdr.len + @as(usize, w) * h * 3) catch return error.OutOfMemory;
                @memcpy(whole[0..tex_hdr.len], tex_hdr);
                const npx: usize = @as(usize, w) * h;
                var p: usize = 0;
                while (p < npx) : (p += 1) {
                    whole[tex_hdr.len + p * 3 + 0] = src[p * 4 + 0];
                    whole[tex_hdr.len + p * 3 + 1] = src[p * 4 + 1];
                    whole[tex_hdr.len + p * 3 + 2] = src[p * 4 + 2];
                }
                try dir.writeFile(io, .{ .sub_path = pp, .data = whole });
                std.debug.print("texppm {d}x{d} -> {s} ({d}B)\n", .{ w, h, pp, whole.len });
            }
        }
        const frame_np: usize = @as(usize, tr.frameWidth()) * tr.frameHeight();
        if (tex_mip_map_path) |mp| {
            const lm = tr.levelMap();
            if (lm.len >= frame_np and frame_np > 0) {
                try dir.writeFile(io, .{ .sub_path = mp, .data = lm[0..frame_np] });
            }
        }
        if (tex_sample_map_path) |sp| {
            const sm = tr.sampleMap();
            if (sm.len >= frame_np and frame_np > 0) {
                const mbuf = arena.alloc(u8, frame_np * 4) catch return error.OutOfMemory;
                var si: usize = 0;
                while (si < frame_np) : (si += 1) {
                    std.mem.writeInt(u32, mbuf[si * 4 ..][0..4], sm[si], .little);
                }
                try dir.writeFile(io, .{ .sub_path = sp, .data = mbuf });
            }
        }
        if (tex_dump_atlas_path) |ap| {
            const ta = @import("texatlas.zig");
            const abuf = arena.alloc(u8, ta.ATLAS_BYTES) catch return error.OutOfMemory;
            const n = ta.dumpBytes(abuf);
            try dir.writeFile(io, .{ .sub_path = ap, .data = abuf[0..n] });
        }
        std.debug.print("TEXFRAME checksum=0x{X:0>16} w={d} h={d} draws={d} tris={d} pixels={d} tex_samples={d}\n", .{
            tr.last_checksum, tr.frameWidth(), tr.frameHeight(), tr.last_draws, tr.last_tris,
            @as(u64, tr.frameWidth()) * tr.frameHeight(), tr.last_tex_samples,
        });
        std.debug.print("TEXMIP max_level={d} pixels_gt0={d}\n", .{ tr.last_mip_max_level, tr.last_mip_gt0_pixels });
        if (tex_profile) {
            const mp = tr.profileMips();
            std.debug.print("TEXPROFILE samples={d} passes={d} primary_uv_ns={d} derivative_ns={d} level_ns={d} fetch_hot_ns={d} cache_miss_ns={d} fetch_real_ns={d} math_ns={d} full_ns={d} sum_ns={d}\n", .{
                mp.samples, mp.passes, mp.primary_ns, mp.derivative_ns, mp.level_ns,
                mp.fetch_hot_ns, mp.cache_ns, mp.fetch_real_ns, mp.math_ns, mp.full_ns, mp.sum_ns,
            });
        }
        if (corrupt_uv) std.debug.print("SABOTAGE corrupt-uv {s}\n", .{if (tr.sabotage_uv_landed) "landed" else "missed"});
        if (corrupt_atlas_sample) std.debug.print("SABOTAGE corrupt-atlas-sample {s}\n", .{if (tr.sabotage_atlas_sample_landed) "landed" else "missed"});
        if (corrupt_perspective) std.debug.print("SABOTAGE corrupt-perspective {s}\n", .{if (tr.sabotage_perspective_landed) "landed" else "missed"});
        if (corrupt_mip_level) std.debug.print("SABOTAGE corrupt-mip-level {s}\n", .{if (tr.sabotage_mip_level_landed) "landed" else "missed"});
        if (corrupt_lod_tri) std.debug.print("SABOTAGE corrupt-lod-tri {s}\n", .{if (tr.sabotage_lod_tri_landed) "landed" else "missed"});
        if (corrupt_scene_tile) std.debug.print("SABOTAGE corrupt-scene-tile {s}\n", .{if (tr.sabotage_scene_tile_landed) "landed" else "missed"});
    }
    if (corrupt_str_len) std.debug.print("SABOTAGE str-len {s}\n", .{if (strings.sabotage_len_landed) "landed" else "missed"});
    if (corrupt_ui_clamp) std.debug.print("SABOTAGE ui-clamp {s}\n", .{if (@import("ui_controls.zig").sabotage_clamp_landed) "landed" else "missed"});
    if (corrupt_str_int) std.debug.print("SABOTAGE str-int {s}\n", .{if (strings.sabotage_int_landed) "landed" else "missed"});
    if (corrupt_audio_gain) std.debug.print("SABOTAGE audio-gain {s}\n", .{if (audio.sabotage_gain_landed) "landed" else "missed"});
    if (corrupt_audio_loop) std.debug.print("SABOTAGE audio-loop {s}\n", .{if (audio.sabotage_loop_landed) "landed" else "missed"});
    if (corrupt_audio_listener_right) std.debug.print("SABOTAGE audio-listener-right {s}\n", .{if (audio.sabotage_listener_right_landed) "landed" else "missed"});
    if (corrupt_audio_atten) std.debug.print("SABOTAGE audio-atten {s}\n", .{if (audio.sabotage_atten_landed) "landed" else "missed"});
    if (corrupt_hud_glyph) std.debug.print("SABOTAGE hud-glyph {s}\n", .{if (engine.sabotage_glyph_landed) "landed" else "missed"});
    if (corrupt_hud_scale) std.debug.print("SABOTAGE hud-scale {s}\n", .{if (engine.sabotage_scale_landed) "landed" else "missed"});
    if (corrupt_carhud_speed) std.debug.print("SABOTAGE carhud-speed {s}\n", .{if (engine.sabotage_carhud_speed_landed) "landed" else "missed"});
    if (corrupt_carhud_anchor) std.debug.print("SABOTAGE carhud-anchor {s}\n", .{if (engine.sabotage_carhud_anchor_landed) "landed" else "missed"});
    {
        const tb3 = @import("turbo_boot.zig");
        if (s3_sab_tex) std.debug.print("SABOTAGE s3-textures {s}\n", .{if (tb3.s3_tex_landed) "landed" else "missed"});
        if (s3_sab_shadow) std.debug.print("SABOTAGE s3-shadows {s}\n", .{if (tb3.s3_shadow_landed) "landed" else "missed"});
        if (s3_sab_hud) std.debug.print("SABOTAGE s3-hud {s}\n", .{if (tb3.s3_hud_landed) "landed" else "missed"});
        if (s3_sab_audio) std.debug.print("SABOTAGE s3-audio {s}\n", .{if (audio.sabotage_gain_landed) "landed" else "missed"});
        if (tb3.s3_seen) tb3.printS3();
    }
    if (hud_pin) {
        std.debug.print("HUDPIN checksum=0x{X:0>16} ink={d} w={d} h={d}\n", .{
            engine.uiTextChecksum(), engine.uiTextInk(), engine.ui_px_w, engine.ui_px_h,
        });
    }
    if (ppm_path) |pp| {
        if (@import("dom_js.zig").isActive()) {
            const js = @import("dom_js.zig");
            const jw = js.frameWidth();
            const jh = js.frameHeight();
            const src = js.frameRGB();
            const phdr = std.fmt.allocPrint(arena, "P6\n{d} {d}\n255\n", .{ jw, jh }) catch return error.OutOfMemory;
            const whole = arena.alloc(u8, phdr.len + src.len) catch return error.OutOfMemory;
            @memcpy(whole[0..phdr.len], phdr);
            @memcpy(whole[phdr.len..], src);
            try dir.writeFile(io, .{ .sub_path = pp, .data = whole });
            std.debug.print("js frame {d}x{d} -> {s} ({d}B)\n", .{ jw, jh, pp, whole.len });
        } else if (@import("ui_controls.zig").active()) {
            const whole = @import("ui_controls.zig").framePpm(arena) catch |e| return e;
            try dir.writeFile(io, .{ .sub_path = pp, .data = whole });
            std.debug.print("presented 64x48 ui frame -> {s} ({d}B)\n", .{ pp, whole.len });
        } else if (domStateArray()) |dsid| {
            const whole = domFramePpm(arena, dsid) catch |e| return e;
            try dir.writeFile(io, .{ .sub_path = pp, .data = whole });
            std.debug.print("presented 64x48 dom frame -> {s} ({d}B)\n", .{ pp, whole.len });
        } else if ((@import("engine_config.zig").MESH_DRAW or @import("engine_config.zig").LIGHTS) and @import("modal_mesh.zig").active()) {
            const mm = @import("modal_mesh.zig");
            const mw = c.game_w; const mh = c.game_h;
            const mrgb = arena.alloc(u8, @as(usize, mw) * mh * 4) catch |e| return e;
            mm.render(mw, mh, mrgb);
            const mphdr = std.fmt.allocPrint(arena, "P6\n{d} {d}\n255\n", .{ mw, mh }) catch |e| return e;
            const mwhole = arena.alloc(u8, mphdr.len + @as(usize, mw) * mh * 3) catch |e| return e;
            @memcpy(mwhole[0..mphdr.len], mphdr);
            var mpx: usize = 0;
            while (mpx < @as(usize, mw) * mh) : (mpx += 1) {
                mwhole[mphdr.len + mpx * 3 + 0] = mrgb[mpx * 4 + 0];
                mwhole[mphdr.len + mpx * 3 + 1] = mrgb[mpx * 4 + 1];
                mwhole[mphdr.len + mpx * 3 + 2] = mrgb[mpx * 4 + 2];
            }
            try dir.writeFile(io, .{ .sub_path = pp, .data = mwhole });
            std.debug.print("MESH DRAW mesh_tris={d} mesh_pixels={d} analytic_pixels={d} terrain_quads={d}\n", .{ mm.last_mesh_tris, mm.last_mesh_pixels, mm.last_analytic_pixels, mm.last_quads });
            std.debug.print("presented {d}x{d} mesh frame -> {s} ({d}B)\n", .{ mw, mh, pp, mwhole.len });
        } else {
        const mb = @import("lila_mosaic.zig");
        const present = @import("present.zig");
        const q = @import("mosaic.zig");
        const gw = c.game_w;
        const gh = c.game_h;
        if (gw > 0 and gh > 0 and mb.coldPtr() != null and mb.prepPtr() != null) {
            const ntx = blk: {
                var tx: u32 = 0;
                var ty: u32 = 0;
                mb.tiles(&tx, &ty);
                break :blk tx;
            };
            const nty = blk: {
                var tx: u32 = 0;
                var ty: u32 = 0;
                mb.tiles(&tx, &ty);
                break :blk ty;
            };
            const cold = mb.coldPtr().?[0..mb.count()];
            const prep = mb.prepPtr().?[0..mb.count()];
            const hits = arena.alloc(q.Hit, gw * gh) catch |e| return e;
            @memset(hits, .{});
            var hit_h: u64 = 0xcbf29ce484222325;
            var hit_bytes: usize = 0;
            var ty: u32 = 0;
            while (ty < nty) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < ntx) : (tx += 1) {
                    var tile: [1024]q.Hit = undefined;
                    const rows = mb.renderTile(tx, ty, &tile, 1024, null);
                    if (rows > 0) {
                        const tb = std.mem.sliceAsBytes(tile[0..@intCast(rows)]);
                        for (tb) |b| {
                            hit_h ^= b;
                            hit_h *%= 0x100000001b3;
                        }
                        hit_bytes += tb.len;
                        const px0 = tx * 32;
                        const py0 = ty * 32;
                        const npx = @min(32, gw - px0);
                        const npy = @min(32, gh - py0);
                        var r: u32 = 0;
                        while (r < npy) : (r += 1) {
                            var cc: u32 = 0;
                            while (cc < npx) : (cc += 1) {
                                // the bridge renders PACKED: row*npx + col
                                hits[(py0 + r) * gw + (px0 + cc)] = tile[r * npx + cc];
                            }
                        }
                    }
                }
            }
            if (hit_hash_flag) {
                std.debug.print("hits: tiles={d}x{d} bytes={d} hash=0x{X}\n", .{ ntx, nty, hit_bytes, hit_h });
            }
            const rgba = arena.alloc(u8, gw * gh * 4) catch |e| return e;
            const cam = q.Camera{ .w = gw, .h = gh, .ut = 1.0, .vt = @as(f32, @floatFromInt(gh)) / @as(f32, @floatFromInt(gw)) };
            var st = present.defaults();
            // Slice E1: apply the opt-in flag/opcode config. An old cart that
            // never touched either (and no --soft-shadows flag) leaves Style
            // at its exact legacy defaults (light_ang 0.075, pcss off).
            const eff_pcss = soft_shadows_flag or softshadow.cart_pcss;
            if (eff_pcss or softshadow.saw_radius_op) {
                st.pcss = eff_pcss;
                if (softshadow.saw_radius_op) {
                    st.light_radius_q = softshadow.cart_radius_raw;
                    st.light_ang = @as(f32, @floatFromInt(softshadow.cart_radius_raw)) / 256.0;
                } else {
                    st.light_radius_q = 0;
                    st.light_ang = 0.0; // default light size 0 = hard shadow
                }
            }
            // v87 SPATIAL: the style bins (the caster/light CSR) — the
            // per-pixel shadow/AO/glow-light loops walk the tile lists
            // (O(1..tens) per pixel) instead of the whole plane (O(N))
            var bins = present.buildStyleBinsAlloc(arena, cold, prep, &cam, &st) catch |e| return e;
            // E2: queue the engine's world-space label glyph blocks as extra
            // casters (screen-space HUD labels never enter this list).
            softshadow.beginExtras();
            var wi: u32 = 0;
            while (wi < engine.worldCasterCount()) : (wi += 1) {
                const wc = engine.worldCasterAt(wi);
                softshadow.addExtraCasterQ(wc.x, wc.y, wc.z, wc.r);
            }
            present.frameBinned(hits, cold, prep, &cam, &st, &bins, rgba);
            // v92 6.16: overlay the SPRITE draw list on the presented frame.
            // v94: NOT for the Mosaic boot — that is the old pass-through route.
            if (!mosaic_boot) {
            // Each instance is an axis-aligned quad: origin bx/by (Q24.8
            // screen), extent = sprite bbox (px) * scale (Q24.8). Texture
            // colour is the instance rgba (flat); rotation is ignored.
            {
                const dl = @import("drawlist.zig");
                const ho = @import("hostopt.zig");
                const n = dl.count();
                var ii: u32 = 0;
                while (ii < n) : (ii += 1) {
                    const inst = dl.rawPtr()[ii];
                    const nv = ho.spriteVertCount(inst.sprite);
                    const vp = ho.spriteVerts(inst.sprite);
                    if (nv <= 0 or vp == null) continue;
                    const verts = vp.?;
                    var minx: i32 = 0x7FFFFFFF; var maxx: i32 = -0x7FFFFFFF;
                    var miny: i32 = 0x7FFFFFFF; var maxy: i32 = -0x7FFFFFFF;
                    var k: i32 = 0;
                    while (k < nv) : (k += 1) {
                        const o: usize = @as(usize, @intCast(k)) * 14;
                        const px: i32 = @as(i16, @bitCast(@as(u16, verts[o]) | (@as(u16, verts[o + 1]) << 8)));
                        const py: i32 = @as(i16, @bitCast(@as(u16, verts[o + 2]) | (@as(u16, verts[o + 3]) << 8)));
                        minx = @min(minx, px); maxx = @max(maxx, px);
                        miny = @min(miny, py); maxy = @max(maxy, py);
                    }
                    const sc: f32 = @as(f32, @floatFromInt(inst.scale)) / 256.0;
                    const ox: f32 = @as(f32, @floatFromInt(inst.bx >> 8));
                    const oy: f32 = @as(f32, @floatFromInt(inst.by >> 8));
                    const x_start: i32 = @intFromFloat(ox + @as(f32, @floatFromInt(minx)) * sc);
                    const y_start: i32 = @intFromFloat(oy + @as(f32, @floatFromInt(miny)) * sc);
                    const w_px: i32 = @intFromFloat(@as(f32, @floatFromInt(maxx - minx)) * sc);
                    const h_px: i32 = @intFromFloat(@as(f32, @floatFromInt(maxy - miny)) * sc);
                    const colr: u32 = inst.rgba;
                    var yy: i32 = 0;
                    while (yy < h_px) : (yy += 1) {
                        const y = y_start + yy;
                        if (y < 0 or y >= @as(i32, @intCast(gh))) continue;
                        var xx: i32 = 0;
                        while (xx < w_px) : (xx += 1) {
                            const x = x_start + xx;
                            if (x < 0 or x >= @as(i32, @intCast(gw))) continue;
                            const o = (@as(usize, @intCast(y)) * gw + @as(usize, @intCast(x))) * 4;
                            const litcol = dl.applyLight2D(x, y, colr);
                            rgba[o] = @truncate(litcol >> 16);
                            rgba[o + 1] = @truncate(litcol >> 8);
                            rgba[o + 2] = @truncate(litcol);
                            rgba[o + 3] = 255;
                        }
                    }
                }
            }
            }
            // v92 6.18: overlay label glyph pixels from the engine's text plane.
            {
                const ep = @import("engine.zig");
                const tw = @min(ep.ui_px_w, gw);
                const th = @min(ep.ui_px_h, gh);
                var yy: u32 = 0;
                while (yy < th) : (yy += 1) {
                    var xx: u32 = 0;
                    while (xx < tw) : (xx += 1) {
                        const v = ep.ui_text_px[@as(usize, yy) * ep.ui_px_w + xx];
                        if (v == 0) continue;
                        const o = (@as(usize, yy) * gw + xx) * 4;
                        rgba[o] = @truncate(v >> 16);
                        rgba[o + 1] = @truncate(v >> 8);
                        rgba[o + 2] = @truncate(v);
                        rgba[o + 3] = 255;
                    }
                }
            }
            const rgb = arena.alloc(u8, gw * gh * 3) catch |e| return e;
            for (0..gw * gh) |px| {
                rgb[px * 3 + 0] = rgba[px * 4 + 0];
                rgb[px * 3 + 1] = rgba[px * 4 + 1];
                rgb[px * 3 + 2] = rgba[px * 4 + 2];
            }
            const ppm_hdr = std.fmt.allocPrint(arena, "P6\n{d} {d}\n255\n", .{ gw, gh }) catch |e| return e;
            const whole = std.mem.concat(arena, u8, &.{ ppm_hdr, rgb }) catch |e| return e;
            try dir.writeFile(io, .{ .sub_path = pp, .data = whole });
            std.debug.print("presented {d}x{d} frame -> {s} ({d}B, the v85 tail)\n", .{ gw, gh, pp, whole.len });

            // Slice E2 cost leg: the same built frame with the all-caster
            // opt-in OFF vs ON (9 interleaved renders each).
            if (casters_bench) {
                var st_on = st;
                st_on.pcss = true;
                if (st_on.light_radius_q <= 0) st_on.light_radius_q = 26; // 0.10 rad
                st_on.light_ang = @as(f32, @floatFromInt(st_on.light_radius_q)) / 256.0;
                const off_buf = arena.alloc(u8, @as(usize, gw) * gh * 4) catch |e| return e;
                const on_buf = arena.alloc(u8, @as(usize, gw) * gh * 4) catch |e| return e;
                var off_runs: [9]u64 = undefined;
                var on_runs: [9]u64 = undefined;
                const was_all = softshadow.runner_casters;
                const was_cart = softshadow.cart_casters;
                var run: usize = 0;
                while (run < 9) : (run += 1) {
                    softshadow.runner_casters = false;
                    softshadow.cart_casters = false;
                    const t0 = benchNowNs();
                    present.frameBinned(hits, cold, prep, &cam, &st_on, &bins, off_buf);
                    off_runs[run] = benchNowNs() -| t0;
                    softshadow.runner_casters = true;
                    softshadow.cart_casters = true;
                    const t1 = benchNowNs();
                    present.frameBinned(hits, cold, prep, &cam, &st_on, &bins, on_buf);
                    on_runs[run] = benchNowNs() -| t1;
                }
                softshadow.runner_casters = was_all;
                softshadow.cart_casters = was_cart;
                var changed: u32 = 0;
                var pix: usize = 0;
                while (pix < @as(usize, gw) * gh) : (pix += 1) {
                    if (off_buf[pix * 4 + 0] != on_buf[pix * 4 + 0] or
                        off_buf[pix * 4 + 1] != on_buf[pix * 4 + 1] or
                        off_buf[pix * 4 + 2] != on_buf[pix * 4 + 2])
                    {
                        changed += 1;
                    }
                }
                for ([_]*[9]u64{ &off_runs, &on_runs }) |arr| {
                    var a: usize = 1;
                    while (a < 9) : (a += 1) {
                        var b = a;
                        while (b > 0 and arr[b - 1] > arr[b]) : (b -= 1) {
                            const tmp = arr[b];
                            arr[b] = arr[b - 1];
                            arr[b - 1] = tmp;
                        }
                    }
                }
                std.debug.print("CASTERSBENCH runs=9 off_median_ns={d} off_min_ns={d} off_max_ns={d} on_median_ns={d} on_min_ns={d} on_max_ns={d} changed_pixels={d} total_pixels={d} tile_skips={d} bbox_skips={d} tap_reuse={d}\n", .{
                    off_runs[4], off_runs[0], off_runs[8], on_runs[4], on_runs[0], on_runs[8], changed, @as(usize, gw) * gh, softshadow.tile_cull_skips, softshadow.bbox_cull_skips, softshadow.tap_reuse_uses,
                });
            }
            // Slice E1 cost leg: hard vs soft on the same built frame,
            // 9 interleaved renders each (median + spread reported).
            if (softshadow_bench) {
                var st_hard = st;
                st_hard.pcss = false;
                st_hard.light_radius_q = 0;
                st_hard.light_ang = 0.0;
                var st_soft = st;
                st_soft.pcss = true;
                if (st_soft.light_radius_q <= 0) st_soft.light_radius_q = 64; // 0.25 rad fallback
                st_soft.light_ang = @as(f32, @floatFromInt(st_soft.light_radius_q)) / 256.0;
                const hard_buf = arena.alloc(u8, @as(usize, gw) * gh * 4) catch |e| return e;
                const soft_buf = arena.alloc(u8, @as(usize, gw) * gh * 4) catch |e| return e;
                var hard_runs: [9]u64 = undefined;
                var soft_runs: [9]u64 = undefined;
                var run: usize = 0;
                while (run < 9) : (run += 1) {
                    const t0 = benchNowNs();
                    present.frameBinned(hits, cold, prep, &cam, &st_hard, &bins, hard_buf);
                    hard_runs[run] = benchNowNs() -| t0;
                    const t1 = benchNowNs();
                    present.frameBinned(hits, cold, prep, &cam, &st_soft, &bins, soft_buf);
                    soft_runs[run] = benchNowNs() -| t1;
                }
                var changed: u32 = 0;
                var pix: usize = 0;
                while (pix < @as(usize, gw) * gh) : (pix += 1) {
                    if (hard_buf[pix * 4 + 0] != soft_buf[pix * 4 + 0] or
                        hard_buf[pix * 4 + 1] != soft_buf[pix * 4 + 1] or
                        hard_buf[pix * 4 + 2] != soft_buf[pix * 4 + 2])
                    {
                        changed += 1;
                    }
                }
                for ([_]*[9]u64{ &hard_runs, &soft_runs }) |arr| {
                    var a: usize = 1;
                    while (a < 9) : (a += 1) {
                        var b = a;
                        while (b > 0 and arr[b - 1] > arr[b]) : (b -= 1) {
                            const tmp = arr[b];
                            arr[b] = arr[b - 1];
                            arr[b - 1] = tmp;
                        }
                    }
                }
                std.debug.print("SOFTSHADOWBENCH runs=9 hard_median_ns={d} hard_min_ns={d} hard_max_ns={d} soft_median_ns={d} soft_min_ns={d} soft_max_ns={d} changed_pixels={d} total_pixels={d} radius_raw={d} tile_skips={d} bbox_skips={d} tap_reuse={d}\n", .{
                    hard_runs[4], hard_runs[0], hard_runs[8], soft_runs[4], soft_runs[0], soft_runs[8], changed, @as(usize, gw) * gh, st_soft.light_radius_q, softshadow.tile_cull_skips, softshadow.bbox_cull_skips, softshadow.tap_reuse_uses,
                });
            }
        } else {
            std.debug.print("--ppm: no analytic plane in this cart (nothing presented)\n", .{});
        }
        }
    }
    if (corrupt_softshadow_penumbra) std.debug.print("SABOTAGE softshadow-penumbra {s}\n", .{if (softshadow.landed_penumbra) "landed" else "missed"});
    if (corrupt_softshadow_blocker) std.debug.print("SABOTAGE softshadow-blocker {s}\n", .{if (softshadow.landed_blocker_center) "landed" else "missed"});
    if (corrupt_caster_cap) std.debug.print("SABOTAGE caster-cap {s}\n", .{if (softshadow.landed_caster_cap) "landed" else "missed"});
    if (corrupt_mesh_radius) std.debug.print("SABOTAGE mesh-radius {s}\n", .{if (softshadow.landed_mesh_radius) "landed" else "missed"});
    if (corrupt_tile_cull) std.debug.print("SABOTAGE tile-cull {s}\n", .{if (softshadow.landed_tile_cull) "landed" else "missed"});
    if (corrupt_bbox_cull) std.debug.print("SABOTAGE bbox-cull {s}\n", .{if (softshadow.landed_bbox_cull) "landed" else "missed"});
    if (corrupt_tap_reuse) std.debug.print("SABOTAGE tap-reuse {s}\n", .{if (softshadow.landed_tap_reuse) "landed" else "missed"});

    // Slice C1: time the actual label glyph draw on a static vs dynamic label.
    // 5 independent runs each; print medians (sorted middle) and min/max spread.
    if (hud_bench) {
        const sat = engine.findLabelEntity(false);
        const dat = engine.findLabelEntity(true);
        if (sat == null or dat == null) {
            std.debug.print("HUDBENCH missing static={} dynamic={}\n", .{ sat != null, dat != null });
        } else {
            const iters: u32 = 2000;
            var sr: [5]u64 = undefined;
            var dr: [5]u64 = undefined;
            var run: usize = 0;
            while (run < 5) : (run += 1) {
                var t0 = benchNowNs();
                var k: u32 = 0;
                while (k < iters) : (k += 1) _ = engine.drawLabelGlyphs(sat.?);
                sr[run] = benchNowNs() - t0;
                t0 = benchNowNs();
                k = 0;
                while (k < iters) : (k += 1) _ = engine.drawLabelGlyphs(dat.?);
                dr[run] = benchNowNs() - t0;
            }
            for (sr, 0..) |_, ai| {
                var bi = ai;
                while (bi > 0 and sr[bi - 1] > sr[bi]) : (bi -= 1) {
                    const tmp = sr[bi];
                    sr[bi] = sr[bi - 1];
                    sr[bi - 1] = tmp;
                }
            }
            for (dr, 0..) |_, ai| {
                var bi = ai;
                while (bi > 0 and dr[bi - 1] > dr[bi]) : (bi -= 1) {
                    const tmp = dr[bi];
                    dr[bi] = dr[bi - 1];
                    dr[bi - 1] = tmp;
                }
            }
            const smed = sr[2];
            const dmed = dr[2];
            const fi: f64 = @floatFromInt(iters);
            const delta_i: i64 = @as(i64, @intCast(dmed)) - @as(i64, @intCast(smed));
            std.debug.print("HUDBENCH iters={d} static_median_ns={d} static_min_ns={d} static_max_ns={d} dynamic_median_ns={d} dynamic_min_ns={d} dynamic_max_ns={d} delta_median_ns={d} static_ns_per_call={d:.2} dynamic_ns_per_call={d:.2} delta_ns_per_call={d:.2}\n", .{
                iters, smed, sr[0], sr[4], dmed, dr[0], dr[4], delta_i,
                @as(f64, @floatFromInt(smed)) / fi,
                @as(f64, @floatFromInt(dmed)) / fi,
                @as(f64, @floatFromInt(delta_i)) / fi,
            });
        }
    }

    // Slice C2: per-variant label draw cost (5 runs each, median + spread).
    if (hud_text_bench) {
        const Variant = struct { name: []const u8, scale: i32, screen: bool, kern: bool };
        const variants = [_]Variant{
            .{ .name = "scale1", .scale = 256, .screen = false, .kern = true },
            .{ .name = "scale2", .scale = 512, .screen = true, .kern = false },
            .{ .name = "scale3", .scale = 768, .screen = true, .kern = false },
            .{ .name = "screen", .scale = 256, .screen = true, .kern = false },
        };
        const iters: u32 = 2000;
        for (variants) |v| {
            const at = engine.findLabelForBench(v.scale, v.screen, v.kern);
            if (at == null) {
                std.debug.print("HUDTEXTBENCH label={s} missing\n", .{v.name});
            } else {
                var runs: [5]u64 = undefined;
                var run: usize = 0;
                while (run < 5) : (run += 1) {
                    const t0 = benchNowNs();
                    var k: u32 = 0;
                    while (k < iters) : (k += 1) _ = engine.drawLabelGlyphs(at.?);
                    runs[run] = benchNowNs() - t0;
                }
                for (runs, 0..) |_, ai| {
                    var bi = ai;
                    while (bi > 0 and runs[bi - 1] > runs[bi]) : (bi -= 1) {
                        const tmp = runs[bi];
                        runs[bi] = runs[bi - 1];
                        runs[bi - 1] = tmp;
                    }
                }
                const fi: f64 = @floatFromInt(iters);
                std.debug.print("HUDTEXTBENCH label={s} iters={d} median_ns={d} min_ns={d} max_ns={d} ns_per_call={d:.2}\n", .{
                    v.name, iters, runs[2], runs[0], runs[4],
                    @as(f64, @floatFromInt(runs[2])) / fi,
                });
            }
        }
    }

    // R1: the per-stage table (nothing prints without --bench-render)
    if (bench_render) turbo_boot.printBench();

    // v94: the final state hash (the determinism proof)
    if (state_hash_flag) {
        const last: u32 = if (frames > 0) frames - 1 else 0;
        std.debug.print("state hash: 0x{X:0>16}\n", .{tt.stateHash(last)});
    }
    if (state_hash_abi_flag) {
        std.debug.print("state hash (abi): 0x{X:0>16}\n", .{tt.stateHash(c.rd32(c.ADDR_FRAME))});
    }
    if (timings_flag) {
        const total_ms: f64 = @as(f64, @floatFromInt(sim_ns_total)) / 1e6;
        std.debug.print("turbo total frames={d} ms={d:.3} ms_per_frame={d:.3}\n", .{
            n_sim, total_ms, total_ms / @as(f64, @floatFromInt(@max(n_sim, 1))),
        });
    }

    {
        const js = @import("dom_js.zig");
        if (js.isActive()) {
            std.debug.print("js: error={d} heap_bytes={d} frames_presented={d} gl_calls={d} tris={d} polys={d} pix={d}\n", .{ js.errorCode(), js.heapUsed(), js.presentCalls(), js.glDrawCalls(), js.glDbgTris(), js.glDbgPolys(), js.glDbgPix() });
            if (js_dom_dump) js.debugDump();
        }
    }
    // Slice 14c-3: close the live/capture sink after the last frame.
    if (mix_sink) |*sk| {
        const sf = sk.frames;
        const sb = sk.bytes;
        const sp = sk.path;
        sk.close(io);
        mix_sink = null;
        std.debug.print("audio sink: closed {s} ({d} frames, {d} bytes)\n", .{ sp, sf, sb });
    }

    // Slice 14a: offline 48 kHz stereo mix render.
    if (audio_render_path) |arp| {
        const nfr: u32 = @intCast(audio_render_samples.items.len / 4);
        const total = 44 + audio_render_samples.items.len;
        const buf = try arena.alloc(u8, total);
        wavHeaderStereo48(buf[0..44], nfr);
        @memcpy(buf[44..], audio_render_samples.items);
        try dir.writeFile(io, .{ .sub_path = arp, .data = buf });
        std.debug.print("audio render: wrote {s} ({d} frames = {d} ticks x 256, 48000 Hz, 16-bit stereo, {d} bytes)\n", .{ arp, nfr, nfr / 256, total });
    }

    // WAV out
    try dir.writeFile(io, .{ .sub_path = "game.wav", .data = wav.items });
    std.debug.print("wrote game.wav ({d} samples)\n", .{n_sim * SAMPLES_PER_FRAME});

    // Slice D1: stereo mixer WAV -> out/mix.wav (44.1 kHz, 16-bit, stereo).
    if (mix_wav) {
        const nf = audio.d2OutFrames();
        const total: usize = 44 + @as(usize, nf) * 4;
        const mw = try arena.alloc(u8, total);
        wavHeaderStereo(mw[0..44], nf);
        const l = audio.d2OutL();
        const r = audio.d2OutR();
        var fi: u32 = 0;
        while (fi < nf) : (fi += 1) {
            std.mem.writeInt(i16, mw[44 + @as(usize, fi) * 4 ..][0..2], l[fi], .little);
            std.mem.writeInt(i16, mw[46 + @as(usize, fi) * 4 ..][0..2], r[fi], .little);
        }
        dir.createDirPath(io, "out") catch {};
        try dir.writeFile(io, .{ .sub_path = "out/mix.wav", .data = mw });
        std.debug.print("wrote out/mix.wav ({d} frames, {d} bytes)\n", .{ nf, total });
    }

    // Slice D1: pure mixer timing (5 x one second of audio = 60 x 735 frames).
    if (audio_bench) {
        var runs: [5]u64 = undefined;
        var ri: usize = 0;
        while (ri < 5) : (ri += 1) {
            audio.d1BenchSeed();
            const t0 = benchNowNs();
            var k: u32 = 0;
            while (k < 60) : (k += 1) audio.d1Mix(735);
            runs[ri] = benchNowNs() -| t0;
        }
        var a: usize = 1;
        while (a < 5) : (a += 1) {
            var b = a;
            while (b > 0 and runs[b - 1] > runs[b]) : (b -= 1) {
                const tmp = runs[b];
                runs[b] = runs[b - 1];
                runs[b - 1] = tmp;
            }
        }
        std.debug.print("AUDIOBENCH frames=44100 runs=5 median_ns={d} min_ns={d} max_ns={d} sample_bytes={d} voice_bytes={d} state_bytes={d} capture_bytes={d}\n", .{
            runs[2], runs[0], runs[4], audio.SAMPLE_BYTES, audio.d1VoiceBytes(), audio.d1StateBytes(), audio.OUT_CAP * 4,
        });
    }

    // Slice D2: positional vs plain voice cost per second of audio. One
    // looping voice, 5 interleaved runs each (median + min/max spread); each
    // timed run renders 5 seconds and reports per-second ns (larger timing
    // window, lower timer jitter).
    if (audio_spatial_bench) {
        var plain: [9]u64 = undefined;
        var pos: [9]u64 = undefined;
        var ri: usize = 0;
        while (ri < 9) : (ri += 1) {
            audio.d2BenchSeed(false);
            var t0 = benchNowNs();
            var sec: u32 = 0;
            while (sec < 5) : (sec += 1) {
                audio.d2BenchRewind();
                var k: u32 = 0;
                while (k < 60) : (k += 1) audio.d1Mix(735);
            }
            plain[ri] = (benchNowNs() -| t0) / 5;

            audio.d2BenchSeed(true);
            t0 = benchNowNs();
            sec = 0;
            while (sec < 5) : (sec += 1) {
                audio.d2BenchRewind();
                var k: u32 = 0;
                while (k < 60) : (k += 1) audio.d1Mix(735);
            }
            pos[ri] = (benchNowNs() -| t0) / 5;
        }
        for ([_]*[9]u64{ &plain, &pos }) |arr| {
            var a: usize = 1;
            while (a < 9) : (a += 1) {
                var b = a;
                while (b > 0 and arr[b - 1] > arr[b]) : (b -= 1) {
                    const tmp = arr[b];
                    arr[b] = arr[b - 1];
                    arr[b - 1] = tmp;
                }
            }
        }
        std.debug.print("AUDIOSPATIALBENCH frames=44100 runs=9 plain_median_ns={d} plain_min_ns={d} plain_max_ns={d} pos_median_ns={d} pos_min_ns={d} pos_max_ns={d} capture_bytes={d}\n", .{
            plain[4], plain[0], plain[8], pos[4], pos[0], pos[8], audio.d2CaptureBytes(),
        });
    }
    // v92 6.2f stack instrumentation: peak and last-frame depth. The
    // push-only spawn handle must not grow the VM stack frame on frame.
    std.debug.print("stack: peak {d} last {d}\n", .{ @import("vm.zig").peak_sp, @import("vm.zig").statePtr().sp });

    // v7: persist SRAM if the game saved anything (and a path was given)
    if (sram_path) |sp| {
        try dir.writeFile(io, .{ .sub_path = sp, .data = c.mem[c.ADDR_SRAM .. c.ADDR_SRAM + c.SRAM_BYTES] });
        std.debug.print("sram: wrote {d}B to {s}\n", .{ c.SRAM_BYTES, sp });
    }

    // the anti-chaos report: concurrency ceilings + threat kinematics
    if (metricsOk) {
        std.debug.print("chaos metrics: max_enemies={d} max_bullets={d} max_enemy_bullets={d}\n", .{ max_enemies, max_bullets, max_ebullets });
        std.debug.print("  weaver vy weave: [{d}..{d}] raw (expect ~[-512..512] = ±2px/frame)\n", .{ weaver_vy_min, weaver_vy_max });
        std.debug.print("  hunter axis speed max: {d} raw (expect <= 384 = 1.5px/frame; player 4px)\n", .{hunter_axis_max});
    }

    // budget diagnostics (v6): a production engine tells you when it hit a
    // ceiling instead of letting content silently vanish
    if (c.stream_drop_total > 0) {
        std.debug.print("DIAG: {d} vertices dropped (vertex budget {d}/frame exceeded — raise max_verts)\n", .{ c.stream_drop_total, c.MAX_VERTS });
    }
    if (c.spawn_denied_total > 0) {
        // v24: print the EFFECTIVE cap (min(cart declaration, profile)) —
        // printing MAX_ENT alone misled profiles that could host more: the
        // cart's own `capacity { entities: N }` is usually the real ceiling.
        const eff: u32 = if (c.n_entities > 0) c.maxLive(0) else c.MAX_ENT;
        std.debug.print("DIAG: {d} spawns denied (per-type cap {d} = min(cart capacity {d}, profile max_ent {d}) — raise the game's `capacity {{ entities: N }}` and/or build a bigger profile)\n", .{ c.spawn_denied_total, eff, if (c.n_entities > 0) c.rd16(c.ENT_SCHEMA_BASE + 4) else c.MAX_ENT, c.MAX_ENT });
    }
    if (c.dead_parent_total > 0) {
        std.debug.print("DIAG: {d} spawns had a dead parent (the child was kept as a root — parent handle is not live at spawn time)\n", .{c.dead_parent_total});
    }
    if (corrupt_skel_blend) {
        if (comptime @import("engine_config.zig").SKEL_ANIM) {
            const skel = @import("skel.zig");
            std.debug.print("SABOTAGE skel-blend {s}\n", .{if (skel.sabotage_landed) "landed" else "missed"});
        }
    }
    if (corrupt_nav_avoid) {
        if (comptime @import("engine_config.zig").NAVMESH) {
            const nav = @import("navmesh.zig");
            std.debug.print("SABOTAGE nav-avoid {s}\n", .{if (nav.sabotage_avoid_landed) "landed" else "missed"});
        }
    }
    if (corrupt_phys_normal or corrupt_phys_order or corrupt_phys_restitution or corrupt_phys_sweep or corrupt_phys_manifold or corrupt_phys_warmstart or corrupt_phys_capsule_normal or corrupt_phys_capsule_order or corrupt_phys_suspension or corrupt_phys_throttle or corrupt_phys_capsule_roll or corrupt_phys_joint_limit) {
        if (corrupt_phys_normal) {
            std.debug.print("SABOTAGE phys-normal {s}\n", .{if (phys.sabotage_normal_landed) "landed" else "missed"});
        }
        if (corrupt_phys_order) {
            std.debug.print("SABOTAGE phys-order {s}\n", .{if (phys.sabotage_order_landed) "landed" else "missed"});
        }
        if (corrupt_phys_restitution) {
            std.debug.print("SABOTAGE phys-restitution {s}\n", .{if (phys.sabotage_restitution_landed) "landed" else "missed"});
        }
        if (corrupt_phys_joint_limit) {
            std.debug.print("SABOTAGE phys-joint-limit {s}\n", .{if (phys.sabotage_joint_limit_landed) "landed" else "missed"});
        }
        if (corrupt_phys_sweep) {
            std.debug.print("SABOTAGE phys-sweep {s}\n", .{if (phys.sabotage_sweep_landed) "landed" else "missed"});
        }
        if (corrupt_phys_manifold) {
            std.debug.print("SABOTAGE phys-manifold {s}\n", .{if (phys.sabotage_manifold_landed) "landed" else "missed"});
        }
        if (corrupt_phys_warmstart) {
            std.debug.print("SABOTAGE phys-warmstart {s}\n", .{if (phys.sabotage_warmstart_landed) "landed" else "missed"});
        }
        if (corrupt_phys_capsule_normal) {
            std.debug.print("SABOTAGE phys-capsule-normal {s}\n", .{if (phys.sabotage_capsule_normal_landed) "landed" else "missed"});
        }
        if (corrupt_phys_capsule_order) {
            std.debug.print("SABOTAGE phys-capsule-order {s}\n", .{if (phys.sabotage_capsule_order_landed) "landed" else "missed"});
        }
        if (corrupt_phys_suspension) {
            std.debug.print("SABOTAGE phys-suspension {s}\n", .{if (phys.sabotage_suspension_landed) "landed" else "missed"});
        }
        if (corrupt_phys_throttle) {
            std.debug.print("SABOTAGE phys-throttle {s}\n", .{if (phys.sabotage_throttle_landed) "landed" else "missed"});
        }
        if (corrupt_phys_capsule_roll) {
            std.debug.print("SABOTAGE phys-capsule-roll {s}\n", .{if (phys.sabotage_capsule_roll_landed) "landed" else "missed"});
        }
    }
    if (c.stream_drop_total == 0 and c.spawn_denied_total == 0) {
        std.debug.print("budgets clean: 0 verts dropped, 0 spawns denied\n", .{});
    }
    _ = engine.dumpScene();
    if (probe_flag) engine.dumpUi();
    if (probe_flag) engine.dumpSlide();
    if (probe_flag) engine.dumpRay();
    if (probe_flag) engine.dumpArea();
    var ci: u32 = 0;
    while (ci < 32) : (ci += 1) {
        if (probe_flag and c.anim_probe_seen[ci]) {
            std.debug.print("animprobe: curve={d} t={d} v={d}\n", .{ ci, c.anim_probe_t[ci], c.anim_probe_v[ci] });
        }
    }
    if (probe_flag and c.n_anims > 0) {
        const ab = c.ADDR_ANIM;
        std.debug.print("animdbg: n={d} dur={d} nseg={d} t0={d} p0={d}\n", .{ c.n_anims, c.rd16(ab), c.mem[ab + 2], c.rd16(ab + 4), @as(i32, @bitCast(c.rd32(ab + 6))) });
    }
    if (probe_flag and (c.draw_probe[0] != 0 or c.draw_probe[1] != 0 or c.draw_probe[2] != 0 or c.draw_probe[3] != 0)) {
        std.debug.print("drawprobe: sprite=({d},{d}) text=({d},{d}) num=({d},{d}) scale={d}\n",
            .{ c.draw_probe[0], c.draw_probe[1], c.draw_probe[2], c.draw_probe[3], c.draw_probe[4], c.draw_probe[5], c.draw_probe[8] });
    }

    // v24 plane split: content scale report. The plane is OUTSIDE c.mem —
    // every byte here costs ZERO hash/snapshot/rollback per frame.
    if (asset.n_bytes > 0) {
        std.debug.print("asset plane: {d}KB embedded / {d}MB capacity (never hashed, never snapshotted, never rolled back — reads: asset(i))\n", .{ asset.n_bytes / 1024, asset.PLANE_SIZE / (1024 * 1024) });
    }

    if (hashes_path) |hp| {
        var hb: std.ArrayList(u8) = .empty;
        defer hb.deinit(arena);
        for (abi_hashes.items) |h| {
            const line = std.fmt.allocPrint(arena, "{x:0>16}\n", .{h}) catch return error.OutOfMemory;
            try hb.appendSlice(arena, line);
        }
        try dir.writeFile(io, .{ .sub_path = hp, .data = hb.items });
    }

    // ---------------- movie record ------------------------------------------
    if (record_path) |rp| {
        var mov: std.ArrayList(u8) = .empty;
        defer mov.deinit(arena);
        const raw_ver: u32 = if (has_raw) MOVIE_VERSION_RAW else MOVIE_VERSION;
        try mov.appendSlice(arena, MOVIE_MAGIC);
        var b4: [4]u8 = undefined;
        std.mem.writeInt(u32, &b4, raw_ver, .little);
        try mov.appendSlice(arena, &b4);
        std.mem.writeInt(u32, &b4, @intCast(main_inputs.items.len), .little);
        try mov.appendSlice(arena, &b4);
        for (main_inputs.items, main_hashes.items, 0..) |inp, h, fi| {
            var b: [12]u8 = undefined;
            std.mem.writeInt(u32, b[0..4], inp, .little);
            std.mem.writeInt(u64, b[4..12], h, .little);
            try mov.appendSlice(arena, &b);
            if (has_raw) {
                const raw = main_raw.items[fi];
                var rb: [input_actions.RAW_WORDS * 4]u8 = undefined;
                for (raw, 0..) |w, wi| {
                    std.mem.writeInt(u32, rb[wi * 4 ..][0..4], w, .little);
                }
                try mov.appendSlice(arena, &rb);
            }
        }
        try dir.writeFile(io, .{ .sub_path = rp, .data = mov.items });
        std.debug.print("movie: wrote {s} ({d} frames, {d}B — input log + state-hash chain{s})\n", .{ rp, main_inputs.items.len, mov.items.len, if (has_raw) " + raw device stream" else "" });
    }

    // ---------------- deterministic rewind + fork ---------------------------
    if (rewind_n > 0 and frames >= 16 and snaps.len > 0) {
        const K = snap_every;
        const T = (frames / 2 / K) * K; // rewind point with a ring snapshot
        if (T >= K and T / K < snaps.len) {
            std.debug.print("\n== time travel: deterministic rewind ==\n", .{});
            const si = T / K;
            std.debug.print("  rewinding {d} frames: frame {d} -> {d} (restore snapshot {d})\n", .{ frames - T, frames, T, si });
            var sink: [SAMPLES_PER_FRAME]i16 = undefined;
            snaps[si].restore();
            var match: u32 = 0;
            var first_bad: u32 = 0xFFFFFFFF;
            var f2: u32 = T;
            while (f2 < frames) : (f2 += 1) {
                c.wr32(c.ADDR_INPUT, autopilot(f2));
                engine.frame(); checkLuaError();
                _ = audio.pull(&sink);
                if (tt.stateHash(f2) == main_hashes.items[f2]) match += 1 else if (first_bad == 0xFFFFFFFF) first_bad = f2;
            }
            if (first_bad == 0xFFFFFFFF) {
                std.debug.print("  re-simulation: {d}/{d} frame hashes MATCH, final state == main timeline (bit-exact restore)\n", .{ match, frames - T });
            } else {
                std.debug.print("  re-simulation DIVERGED @ frame {d} ({d}/{d} match) — restore is not bit-exact!\n", .{ first_bad, match, frames - T });
            }
            // alternate timeline: same restore point, perturbed input
            snaps[si].restore();
            var diverged_at: u32 = 0xFFFFFFFF;
            f2 = T;
            while (f2 < frames) : (f2 += 1) {
                c.wr32(c.ADDR_INPUT, autopilot(f2) ^ (1 << 3)); // fire bit flipped
                engine.frame(); checkLuaError();
                _ = audio.pull(&sink);
                if (diverged_at == 0xFFFFFFFF and tt.stateHash(f2) != main_hashes.items[f2]) diverged_at = f2;
            }
            if (diverged_at != 0xFFFFFFFF) {
                std.debug.print("  fork: fire bit inverted @ frame {d} -> timeline diverged at frame {d} (zero re-init, zero reload)\n", .{ T, diverged_at });
            } else {
                std.debug.print("  fork: perturbation produced an identical timeline (game ignored the bit here)\n", .{});
            }
        }
    }

    // ---------------- per-system profiler ------------------------------------
    if (profile) {
        const Order = struct { ns: u64, calls: u64, idx: u32 };
        var rows: [c.MAX_FNS]Order = undefined;
        var n_rows: usize = 0;
        var total_ns: u64 = engine.prof_integ_ns;
        i = 0;
        while (i < c.n_fns) : (i += 1) {
            rows[n_rows] = .{ .ns = engine.prof_fn_ns[i], .calls = engine.prof_fn_calls[i], .idx = @intCast(i) };
            total_ns += engine.prof_fn_ns[i];
            n_rows += 1;
        }
        // insertion sort by ns desc (n <= 128)
        var a: usize = 1;
        while (a < n_rows) : (a += 1) {
            const key = rows[a];
            var b: usize = a;
            while (b > 0 and rows[b - 1].ns < key.ns) : (b -= 1) rows[b] = rows[b - 1];
            rows[b] = key;
        }
        std.debug.print("\n== profile (per-system wall clock, {d} frames) ==\n", .{frames -| start_frame});
        var lbuf: [48]u8 = undefined;
        const show = @min(n_rows, 14);
        i = 0;
        while (i < show) : (i += 1) {
            const r = rows[i];
            if (r.ns == 0) break;
            const lbl = fnLabel(&lbuf, r.idx);
            std.debug.print("  {s: <18} {d: >8} calls  {d: >9.2} ms  {d: >5.1}%\n", .{
                lbl, r.calls, @as(f64, @floatFromInt(r.ns)) / 1e6,
                @as(f64, @floatFromInt(r.ns)) / @as(f64, @floatFromInt(total_ns)) * 100.0,
            });
        }
        std.debug.print("  {s: <18} {d: >8} calls  {d: >9.2} ms  {d: >5.1}%\n", .{
            "integration", engine.prof_integ_calls, @as(f64, @floatFromInt(engine.prof_integ_ns)) / 1e6,
            @as(f64, @floatFromInt(engine.prof_integ_ns)) / @as(f64, @floatFromInt(total_ns)) * 100.0,
        });
        std.debug.print("  scheduled total: {d:.2} ms ({d:.3} ms/frame)\n", .{
            @as(f64, @floatFromInt(total_ns)) / 1e6,
            @as(f64, @floatFromInt(total_ns)) / 1e6 / @as(f64, @floatFromInt(frames -| start_frame)),
        });
        // Q11: the analytic plane's own cost (build + frame), outside the
        // scheduled fns. This is the number the incremental-cache decision
        // is made from.
        std.debug.print("  opt::render: {d} frames  {d:.2} ms  ({d:.3} ms/frame, {d:.1}% of scheduled)\n", .{
            engine.prof_opt_calls,
            @as(f64, @floatFromInt(engine.prof_opt_ns)) / 1e6,
            @as(f64, @floatFromInt(engine.prof_opt_ns)) / 1e6 / @as(f64, @floatFromInt(@max(engine.prof_opt_calls, 1))),
            @as(f64, @floatFromInt(engine.prof_opt_ns)) / @as(f64, @floatFromInt(total_ns)) * 100.0,
        });
        std.debug.print("  opt::render build: {d:.2} ms ({d:.3} ms/frame) | input hash: {d:.2} ms, same-as-previous {d}/{d} frames\n", .{
            @as(f64, @floatFromInt(engine.prof_opt_build_ns)) / 1e6,
            @as(f64, @floatFromInt(engine.prof_opt_build_ns)) / 1e6 / @as(f64, @floatFromInt(@max(engine.prof_opt_calls, 1))),
            @as(f64, @floatFromInt(engine.prof_opt_hash_ns)) / 1e6,
            engine.prof_opt_same, engine.prof_opt_calls,
        });
    }

    if (watch) {
        std.debug.print("watch mode: polling {s} for changes (Ctrl-C to stop)\n", .{in_path});
        var last_sig: u64 = 0;
        // stat-based polling
        var stat_buf: [128]u8 = undefined;
        _ = &stat_buf;
        var iter: u32 = 0;
        while (iter < 100000) : (iter += 1) {
            io.sleep(Io.Duration.fromMilliseconds(50), .boot) catch {};
            const fresh = dir.readFile(io, in_path, blob_buf) catch continue;
            // crude change detect: size + fnv hash
            var h: u64 = 1469598103934665603;
            for (fresh) |b| {
                h ^= b;
                h *%= 1099511628211;
            }
            if (h != last_sig and iter > 0) {
                if (last_sig != 0) {
                    std.debug.print("change detected ({d}B) — hot-swapping\n", .{fresh.len});
                    const preserved = engine.hotSwap(fresh);
                    // v23.10: the compiled table is pinned to the ORIGINAL
                    // image — same guard as --patch above.
                    if (aot_on) {
                        bridge.lila_aot_uninstall();
                        aot_on = false;
                        std.debug.print("  aot: uninstalled for hot-swap — interpreter continues\n", .{});
                    }
                    std.debug.print("  hot-swap ok (state preserved: {}) — {d} instrs\n", .{ preserved, c.instr_count });
                }
                last_sig = h;
            }
        }
    }
}

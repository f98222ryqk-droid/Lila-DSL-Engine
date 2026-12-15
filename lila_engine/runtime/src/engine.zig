//! LILA engine orchestration: init + 60Hz frame scheduling
//! (update0 -> per-entity updates -> draw0 -> per-entity draws).

const std = @import("std");
const c = @import("core.zig");
const sg = @import("signal.zig");
const drawq_plane = @import("drawq_plane.zig");
const drawlist = @import("drawlist.zig"); // v92 6.16: bars as sprite quads // v78: the analytic draw plane (Staged-B)
const loader = @import("loader.zig");
const vm = @import("vm.zig");
const ent = @import("entity.zig");
const layout = @import("layout.zig"); // v92 6.4: parent_ids row (scene tree)
const render = @import("render.zig");
const audio = @import("audio.zig");
const overlay = @import("overlay.zig");
// v26.5: the AOT bridge owns the installed-fn-table state; init/hotSwap
// stamp the image hash and retire a guarded table whose image changed.
// (The bridge imports core/vm/entity/render/audio — never engine — so
// this edge cannot cycle.)
const bridge = @import("lila_aot_bridge.zig");
const texatlas = @import("texatlas.zig");
const texraster = @import("texraster.zig");
const strings = @import("strings.zig");
const softshadow = @import("softshadow.zig"); // E2: opt-in world-label casters

// ---------------- optional per-system profiler ----------------
// Unreal Insights-lite: when prof_on, every scheduled fn and the auto-
// integration pass are wall-clock timed. Overhead when off: one branch
// per call site; when on: ~20 nanoTimestamp calls per frame (game logic
// itself is unmodified, so profiled frames stay bit-identical).
pub var prof_on: bool = false;
pub var prof_fn_ns: [c.MAX_FNS]u64 = [_]u64{0} ** c.MAX_FNS;
pub var prof_fn_calls: [c.MAX_FNS]u64 = [_]u64{0} ** c.MAX_FNS;
pub var prof_integ_ns: u64 = 0;
pub var prof_integ_calls: u64 = 0;
/// Q11: opt::render — the analytic plane's per-frame build (`buildFromDrawq`
/// / `buildFromSoa`) plus its frame (`frameFromDrawq` / `frameFromSoa`).
/// Wall clock, only accumulated when the profiler is on. Module state.
pub var prof_opt_ns: u64 = 0;
pub var prof_opt_calls: u64 = 0;
pub var prof_opt_build_ns: u64 = 0;
// Q11 measurement: does the build's INPUT repeat between frames? One hash of
// the drawq rows per frame, and a count of frames whose hash equalled the
// previous frame's. Profiled runs only; module state, never hashed.
pub var prof_opt_hash_ns: u64 = 0;
pub var prof_opt_same: u64 = 0;
pub var prof_opt_prev_hash: u64 = 0;
pub var prof_opt_last_ns: u64 = 0;

pub inline fn nowNs() u64 {
    // wasm32-freestanding has no clock: the profiler degrades to call
    // counts there (ns columns read 0). Native keeps wall-clock precision.
    if (@import("builtin").cpu.arch.isWasm()) return 0;
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

inline fn profEnter() u64 {
    return if (prof_on) nowNs() else 0;
}
inline fn profLeave(fi: u32, t0: u64) void {
    if (prof_on) {
        prof_fn_ns[fi] +%= nowNs() -| t0;
        prof_fn_calls[fi] +%= 1;
    }
}

pub fn init(blob: []const u8) i32 {
    // v7: SRAM survives re-init (hi-scores persist across in-game restarts
    // — the "battery-backed" region). Everything else resets to zero.
    @memset(c.mem[0..c.ADDR_SRAM], 0);
    @memset(c.mem[c.ADDR_SRAM + c.SRAM_BYTES ..], 0);
    // v23: a new cartridge means new interop layouts — drop installs (the
    // host pointers are host business, but no buffer may keep mirroring a
    // schema that no longer exists).
    overlay.reset();
    texatlas.reset();
    texraster.reset();
    strings.reset();
    const rc = loader.load(blob);
    if (rc != c.ERR_OK) return rc;
    // v26.5: stamp the pairing hash + retire a stale AOT table. Same-image
    // re-init keeps a guarded table (indices are identical); a different
    // image auto-uninstalls it (see bridge.imageChanged).
    c.cart_hash = c.fnv1a64(blob);
    bridge.imageChanged(c.cart_hash);
    @import("phys3d.zig").reset();
    @import("softshadow.zig").resetCart();
    vm.resetVm();
    render.streamReset();
    // (v78: the analytic plane's wipe rides INSIDE loader.load — the ring
    // config must SURVIVE the load, so the reset happens at load start)
    // v88 T1: a new cartridge invalidates the present tail's temporal tile
    // cache (module state OUTSIDE c.mem — the drawq_plane doctrine; a
    // stale cache would skip tiles against a different game's signature)
    @import("present.zig").clearTileHashes();
    audio.reset();
    var i: u32 = 0;
    while (i < c.n_fns) : (i += 1) {
        if (c.fnKind(i) == c.FN_INIT) vm.run(i);
    }
    // v10: persistent parallel-system workers (no-op without groups / wasm)
    Pool.start();
    return c.ERR_OK;
}

pub fn frame() void {
    // v17 INPUT EDGES: maintain the press/release registers for games that
    // use key_pressed()/key_released() (loader-detected). Legacy games skip
    // this entirely — their page-0 bytes 0x10..0x1C stay zero, hash chains
    // and recorded movies replay bit-identically. Two ANDs and three word
    // writes: nanoseconds, and ONLY when the feature is present in the game.
    if (c.uses_edges) {
        const inp = c.rd32(c.ADDR_INPUT);
        const prev = c.rd32(c.ADDR_INPUT_PREV);
        c.wr32(c.ADDR_INPUT_PRESS, inp & ~prev);
        c.wr32(c.ADDR_INPUT_REL, ~inp & prev);
        c.wr32(c.ADDR_INPUT_PREV, inp);
    }
    render.streamReset();
    texraster.beginFrame();
    drawq_plane.beginFrame(); // v78: the analytic plane is a per-frame sibling of the stream
    // engine background layer — behind all game draws. The v17 STARFIELD
    // knob compiles it out entirely for day scenes (a sunlit sky where a
    // drifting starfield reads as noise instead of depth).
    if (c.starfield) render.emitStarfield();

    // v93 slice 7: SUB-STEPS. The default is 1, and with N = 1 the update
    // phase below runs exactly once — the same instruction sequence, the same
    // bytes and the same state hashes as before this slice. Only a host that
    // calls substep(N) with N > 1 (runner --substeps N) changes the count, so
    // no existing cartridge can see a difference.
    const sub_n = @import("substep.zig").active();
    var sub_step: u32 = 0;
    var i: u32 = 0;
    var t: u32 = 0;
    while (sub_step < sub_n) : (sub_step += 1) {
    i = 0;
    while (i < c.n_fns) : (i += 1) {
        if (c.fnKind(i) == c.FN_UPDATE0) {
            const t0 = profEnter();
            vm.run(i);
            profLeave(i, t0);
        }
    }

    // ---------------- v10: per-entity updates ----------------
    // Without groups (or with threading disabled) this is the classic
    // sequential sweep. With compile-proven parallel groups (subsystem 10)
    // each disjoint group runs its members on concurrent workers: every
    // worker snapshots the interpreter state, runs its system's per-entity
    // loop, restores. The members touch disjoint field planes by PROOF, so
    // the merged result is bit-identical to any sequential order.
    const use_par = threads_enabled and c.n_par_groups > 0 and !@import("builtin").cpu.arch.isWasm();
    var done: [c.MAX_FNS]bool = [_]bool{false} ** c.MAX_FNS;
    t = 0;
    while (t < c.n_entities) : (t += 1) {
        i = 0;
        while (i < c.n_fns) : (i += 1) {
            if (c.fnKind(i) == c.FN_UPDATEENT and c.fnEntity(i) == t) {
                if (done[i]) continue;
                if (use_par and runGroupParallel(i, &done)) {
                    // group executed (possibly concurrently)
                } else {
                    const t0 = profEnter();
                    runPerEntity(i, t);
                    profLeave(i, t0);
                    done[i] = true;
                }
                break; // next type
            }
        }
    }

    // auto-integration pass: pos = (pos + vel) & wrap_mask — 2 ops/axis,
    // emitted per-entity by the compiler (context-driven physics).
    // v26: the axis descriptors (integPos/Vel/Mask + TF registry geometry)
    // are per-type constants — hoisted out of the per-entity loop, where
    // they cost ~3 schema reads + ~10 registry reads per fieldLoad call
    // (measured 63-74ns/read; the pass was 288ns/entity at 32K). idx comes
    // from nextLive and the handle's gen is read right here, so
    // fieldLoad's internal gen/alive re-checks are tautologies — the fast
    // path is bit-identical by construction.
    // v97 Q8c: the interpreter's value stack is a hard cap. A refused push
    // lost a value, so nothing this frame computed can be trusted: stop before
    // physics, rays and draw (no partial frame), and the runner fails by name.
    if (c.stack_overflow != 0) return;
    const t_integ: u64 = if (prof_on) nowNs() else 0;
    buildSolids();
    // v97: the solids list is a HARD cap. The solids that do not fit would be
    // dropped from collision and rays, so the frame stops before any of them
    // is used or drawn: no partial frame, and the runner fails the run by name.
    if (c.solids_overflow != 0) return;
    raycastPass();
    t = 0;
    while (t < c.n_entities) : (t += 1) {
        const n_integ = c.integCount(t);
        if (n_integ == 0) continue;
        var k: u32 = 0;
        while (k < n_integ) : (k += 1) {
            const pos_tf = c.integPos(t, k);
            const vel_tf = c.integVel(t, k);
            const mask = c.integMask(t, k);
            const pos_d = ent.resolveTf(pos_tf);
            const vel_d = ent.resolveTf(vel_tf);
            var idx = ent.nextLive(t, 0);
            while (idx != 0xFFFFFFFF) {
                const handle = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
                const cat = t * c.MAX_ENT + idx;
                if (c.ui_slide[cat] != 0) {
                    // v92 6.19: move_and_slide owns BOTH axes here (the
                    // generic integrator is skipped for this entity).
                    if (k == 0) moveAndSlide(t, idx);
                    idx = ent.nextLive(t, idx + 1);
                    continue;
                }
                var p = ent.fastLoad(pos_d, handle);
                const v = ent.fastLoad(vel_d, handle);
                p +%= v;
                if (mask != 0) p &= mask;
                ent.fastStore(pos_d, handle, p);
                idx = ent.nextLive(t, idx + 1);
            }
        }
    }
    if (prof_on) {
        prof_integ_ns +%= nowNs() -| t_integ;
        prof_integ_calls +%= 1;
    }
    } // sub-step loop

    areaPass();
    // v97 Q9: the area pass's cap is HARD. A box beyond it would never fire
    // enter/leave, so the frame stops here — no partial frame — and the runner
    // fails the run by name.
    if (c.area_overflow != 0) return;

    // ---------------- v92 6.4: world transform (OutArena plane) ----------------
    // Runs AFTER the position pass. Local positions in SimArena are never
    // touched: each entity's world x/y (sum of every live ancestor's local
    // position + its own) lands in `scene_world`, a static plane OUTSIDE
    // c.mem — never hashed, never snapshotted.
    sceneWorldPass();
    // Slice C3: --hud-off skips the whole UI/text pass (cost baseline).
    if (!hud_off) uiLayoutPass();

    i = 0;
    while (i < c.n_fns) : (i += 1) {
        if (c.fnKind(i) == c.FN_DRAW0) {
            const t0 = profEnter();
            vm.run(i);
            profLeave(i, t0);
        }
    }

    t = 0;
    while (t < c.n_entities) : (t += 1) {
        i = 0;
        while (i < c.n_fns) : (i += 1) {
            if (c.fnKind(i) == c.FN_DRAWENT and c.fnEntity(i) == t) {
                const t0 = profEnter();
                runPerEntity(i, t);
                profLeave(i, t0);
            }
        }
    }

    // ---------------- v78 OPT_RENDER: the analytic leg (Staged-B) ----------------
    // The draw fns streamed `drawq(#arch, ...)` rows into the analytic plane;
    // the plane's rows ARE this frame's prim table. One build + one frame +
    // one bins fill, all from the plane — the synthesized module is
    // host-visible through the EXISTING ABI (hot/cold/prep/bins exports)
    // with zero host changes. Overflow is LOUD: the named diagnostic latches
    // and a host that reads it fails the run (dropped draws are corruption,
    // not degradation — the manifest's capacities are hard ring limits).
    const mb = @import("lila_mosaic.zig");
    // Q11 measurement: hash the build's input (every drawq row's bytes) and
    // count the frames whose input equals the previous frame's.
    if (prof_on) {
        const h_t0 = nowNs();
        var h: u64 = 1469598103934665603;
        const nsl = drawq_plane.slotCount_all();
        var sl: u32 = 0;
        while (sl < nsl) : (sl += 1) {
            const k = drawq_plane.slotKind(sl);
            const c2 = drawq_plane.slotCount(sl);
            h = (h ^ k) *% 1099511628211;
            h = (h ^ c2) *% 1099511628211;
            for (drawq_plane.slotRows(sl)) |r| {
                const rb = std.mem.asBytes(&r);
                for (rb) |by| h = (h ^ by) *% 1099511628211;
            }
        }
        if (h == prof_opt_prev_hash) prof_opt_same +%= 1;
        prof_opt_prev_hash = h;
        prof_opt_hash_ns +%= nowNs() -| h_t0;
    }
    const opt_t0: u64 = profEnter();
    if (mb.soaBound()) {
        // v88 T4: the zero-copy path — the bound slots' rows read
        // straight from the DENSE entity plane (buildFromSoa), the
        // cam3 pinhole frames them. The unbound slots' drawq rows stage
        // through the same build (inside buildFromSoa). STRICTLY
        // read-only on c.mem (RG-T4: the state hash is untouched).
        const rf = mb.frameFromSoa();
        if (rf != mb.ERR_OK) {
            c.drawq_overflow_slot = -3;
            c.drawq_bridge_rc = rf;
        } else {
            c.drawq_bridge_rc = mb.ERR_OK;
            c.drawq_overflow_slot = -1;
        }
    } else if (drawq_plane.totalRows() > 0 or drawq_plane.overflowed()) {
        if (drawq_plane.overflowed()) {
            // latch the named diagnostic (module state, per-game; never
            // hashed) — lila_c surfaces it, the runner fails the run
            c.drawq_overflow_slot = drawq_plane.overflowSlot();
        } else {
            const b_t0: u64 = profEnter();
            const rc = mb.buildFromDrawq();
            if (prof_on) prof_opt_build_ns +%= nowNs() -| b_t0;
            if (rc != mb.ERR_OK) {
                c.drawq_overflow_slot = -3; // the bridge's named code path
                c.drawq_bridge_rc = rc;
            } else {
                const rf = mb.frameFromDrawq();
                if (rf != mb.ERR_OK) {
                    c.drawq_overflow_slot = -3;
                    c.drawq_bridge_rc = rf;
                } else {
                    c.drawq_bridge_rc = mb.ERR_OK;
                    c.drawq_overflow_slot = -1; // clean frame: the latch clears
                }
            }
        }
    } else {
        c.drawq_overflow_slot = -1;
        c.drawq_bridge_rc = 0;
    }
    // Q11: the opt::render stage's own wall clock (profiled frames only).
    if (prof_on) {
        prof_opt_last_ns = nowNs() -| opt_t0;
        prof_opt_ns +%= prof_opt_last_ns;
        prof_opt_calls +%= 1;
    }

    // decay screen-shake (bumped by the SHAKE opcode during updates)
    const amp = c.rd32(c.ADDR_SHAKE);
    if (amp > 0) {
        const na = (amp * 3) / 4;
        c.wr32(c.ADDR_SHAKE, if (na < 2) 0 else na);
    }
    // v93 slice 8 ALPHA BLEND: interpolate the draw positions between the
    // last two frames. With the rate at 0 (the default) this writes NOTHING —
    // the stream is exactly today's, byte for byte.
    @import("alpha.zig").frameEnd();
    // v93 slice 8 AUDIO v2: the mixer drains the one-way queue AFTER the draw
    // phase, so the game never waits on it. OFF by default (the queue stays
    // empty and the old immediate path is untouched).
    drainAudioV2();

    c.wr32(c.ADDR_FRAME, c.rd32(c.ADDR_FRAME) + 1);
}

fn runPerEntity(fi: u32, t: u32) void {
    var idx = ent.nextLive(t, 0);
    while (idx != 0xFFFFFFFF) {
        const handle = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
        vm.runEntity(fi, @bitCast(handle));
        idx = ent.nextLive(t, idx + 1);
    }
}

// ---------------- v10: compile-proven parallel group execution ----------------

/// v93 slice 8 audio v2: the mixer side. Takes at most `V2_PULL_PER_FRAME`
/// events per frame, so a burst backs up in the queue (and the queue itself
/// drops the oldest when it is full) instead of turning into a
/// 64-voices-at-once spike. Nothing here runs unless the host enabled v2.
const V2_PULL_PER_FRAME: u32 = 2;

fn drainAudioV2() void {
    const q = @import("audio_queue.zig");
    if (!q.enabled) return;
    var k: u32 = 0;
    while (k < V2_PULL_PER_FRAME) : (k += 1) {
        const e = q.pull() orelse break;
        @import("audio.zig").triggerSfx(e.prog);
    }
}

pub var threads_enabled: bool = true;

const builtin = @import("builtin");
// v17.1: the worker pool parks/wakes on Linux futex. Other native targets
// (a Windows/macOS host embedding liblila_c) build with the pool OFF and
// run the classic sequential sweep — bit-identical results by construction
// (the pool only picks lanes, it never changes them). Linux is unchanged.
const HAS_THREADS = !builtin.cpu.arch.isWasm() and builtin.os.tag == .linux;

/// Worker entry: each thread owns its interpreter state (threadlocal VM),
/// so a worker just resets and runs its system's per-entity loop. The
/// system was PROVEN (at build time) to touch only its own type's field
/// planes — no spawns, no engine registers — so concurrent execution
/// merges bit-identically with any sequential order.
const Job = struct {
    fi: u32,
    t: u32,
};

// ---- persistent worker pool (spawn ONCE, park on a condvar) ----
// Spawning a thread per frame costs ~100-400us/frame on some hosts — far
// more than the systems themselves. The pool pays the spawn cost once per
// PROCESS; per frame the main thread posts the group's jobs and workers
// steal them off an atomic cursor. Determinism is untouched: workers only
// execute proven-disjoint systems, so the merged memory is bit-identical
// whatever order the lanes land in.
const Pool = struct {
    // Linux futex sync primitives (Zig 0.16 dropped std.Thread.Mutex):
    //   epoch futex  — workers park until the main thread posts a batch
    //   done futex   — the last worker to finish wakes the main thread
    // All ordering is .release/.acquire through the atomics themselves.
    const linux = @import("std").os.linux;

    inline fn futexWait(addr: *std.atomic.Value(u32), expected: u32) void {
        const op = linux.FUTEX_OP{ .cmd = .WAIT, .private = true };
        _ = linux.futex_4arg(addr, op, expected, null);
        // EAGAIN (value changed) just means: re-check the loop condition
    }

    inline fn futexWakeAll(addr: *std.atomic.Value(u32)) void {
        const op = linux.FUTEX_OP{ .cmd = .WAKE, .private = true };
        _ = linux.futex_3arg(addr, op, c.PAR_MAX_MEMBERS);
    }

    inline fn futexWakeOne(addr: *std.atomic.Value(u32)) void {
        const op = linux.FUTEX_OP{ .cmd = .WAKE, .private = true };
        _ = linux.futex_3arg(addr, op, 1);
    }

    var jobs: [c.PAR_MAX_MEMBERS]Job = undefined;
    var n_jobs: u32 = 0;
    var cursor: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
    var remaining: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
    var epoch: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
    var done_flag: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
    var shutdown_flag: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
    var started: bool = false;
    var n_workers: u32 = 0;

    fn workerLoop() void {
        var my_epoch: u32 = epoch.load(.acquire);
        while (shutdown_flag.load(.acquire) == 0) {
            const cur = epoch.load(.acquire);
            if (cur == my_epoch) {
                futexWait(&epoch, cur); // parked — no work this frame
                continue;
            }
            my_epoch = cur;
            // steal jobs (fresh threadlocal VM per system) — ONE decrement
            // per stolen job, exactly mirroring the main thread's loop, so
            // `remaining` counts UNFINISHED jobs and the drain is exact
            while (true) {
                const j = cursor.fetchAdd(1, .monotonic);
                if (j >= n_jobs) break;
                vm.resetVm();
                runPerEntity(jobs[j].fi, jobs[j].t);
                if (remaining.fetchSub(1, .acq_rel) == 1) {
                    done_flag.store(1, .release);
                    futexWakeOne(&done_flag);
                }
            }
        }
    }

    fn start() void {
        // v23.5: honor threads_enabled (the --threads 1 off switch — and the
        // C-host .so path). Zig 0.16's std.Thread.spawn segfaults when called
        // from a non-Zig host process (a bare dlopen'd .so has no Zig start
        // code), so C hosts get single-threaded mode by default: LILA_NO_THREADS
        // is also honored for hosts that link the engine .so into their own
        // binaries. The Zig runner (a real exe) is unaffected.
        if (started or !HAS_THREADS) return;
        if (!threads_enabled) return;
        // std.c.getenv — libc is always linked on native Linux builds here
        if (std.c.getenv("LILA_NO_THREADS") != null) return;
        const cpus = @import("std").Thread.getCpuCount() catch 1;
        // always at least ONE worker: containers often misreport cpu count
        // (getCpuCount failing -> 1), and --threads 1 is the explicit off switch
        const want = @max(1, @min(@as(u32, @intCast(cpus)) -| 1, c.PAR_MAX_MEMBERS - 1));
        var i: u32 = 0;
        while (i < want) : (i += 1) {
            const t = @import("std").Thread.spawn(.{}, workerLoop, .{});
            if (t) |h| {
                h.detach();
                n_workers += 1;
            } else |_| break;
        }
        started = n_workers > 0;
    }

    /// Post ALL members to the shared cursor, then the main thread STEALS
    /// from the same cursor — every lane (main + workers) takes the next
    /// unclaimed system whenever it is free, so the split self-balances
    /// whatever the per-system cost. Falls back to fully sequential when
    /// the pool could not start. Returns after ALL members complete.
    fn runGroup(members: []const Job) void {
        if (!started or members.len < 2) {
            for (members) |j| {
                const t0 = profEnter();
                runPerEntity(j.fi, j.t);
                profLeave(j.fi, t0);
            }
            return;
        }
        // post members — ordering: jobs, then remaining/done reset, then
        // the epoch bump that releases the parked workers
        n_jobs = @intCast(members.len);
        for (members, 0..) |j, i| jobs[i] = j;
        done_flag.store(0, .monotonic);
        remaining.store(n_jobs, .release);
        cursor.store(0, .monotonic);
        _ = epoch.fetchAdd(1, .release);
        futexWakeAll(&epoch);
        // main thread steals from the same cursor as the workers
        while (true) {
            const j = cursor.fetchAdd(1, .monotonic);
            if (j >= n_jobs) break;
            const t0 = profEnter();
            runPerEntity(jobs[j].fi, jobs[j].t);
            profLeave(jobs[j].fi, t0);
            _ = remaining.fetchSub(1, .acq_rel);
        }
        // drain: wait for the workers' share. NOTE: main's own final
        // decrement must NOT block here — we wait on remaining hitting 0,
        // and the last WORKER out raises done_flag + wakes us. If main
        // itself took the last job, remaining is already 0 and the drain
        // falls straight through.
        while (remaining.load(.acquire) > 0) {
            futexWait(&done_flag, 0);
        }
    }
};

fn groupOf(fi: u32) ?u32 {
    var g: u32 = 0;
    while (g < c.n_par_groups) : (g += 1) {
        var m: u32 = 0;
        while (m < c.par_group_len[g]) : (m += 1) {
            if (c.parMember(g, m) == fi) return g;
        }
    }
    return null;
}

/// Execute `fi`'s group (persistent workers + main thread). Returns true if
/// the group ran; false if `fi` is not in any group (caller runs it alone).
fn runGroupParallel(fi: u32, done: *[c.MAX_FNS]bool) bool {
    if (!HAS_THREADS) return false;
    const g = groupOf(fi) orelse return false;
    const n = c.par_group_len[g];
    // WORTH HEURISTIC: waking a parked worker costs ~20-50us (futex + CFS
    // wakeup) — pointless when the group's own work is smaller. The work is
    // estimable at runtime from the bytecode itself: sum(fnLen x maxLive)
    // over the members. Calibrated on this host: ~1.1ns per instr-entity of
    // parallel savings vs a ~31us wake round trip -> break-even ~40k units.
    // Determinism is untouched either way — the decision only picks lanes,
    // never changes results.
    var work: u64 = 0;
    var m0: u32 = 0;
    while (m0 < n) : (m0 += 1) {
        const mfi: u32 = c.parMember(g, m0);
        work += @as(u64, c.fnLen(mfi)) * @as(u64, c.maxLive(c.fnEntity(mfi)));
    }
    if (work < 40_000) {
        m0 = 0;
        while (m0 < n) : (m0 += 1) {
            const mfi: u32 = c.parMember(g, m0);
            const t0 = profEnter();
            runPerEntity(mfi, c.fnEntity(mfi));
            profLeave(mfi, t0);
            done[mfi] = true;
        }
        return true;
    }
    var members: [c.PAR_MAX_MEMBERS]Job = undefined;
    var m: u32 = 0;
    while (m < n) : (m += 1) {
        const mfi: u32 = c.parMember(g, m);
        members[m] = .{ .fi = mfi, .t = c.fnEntity(mfi) };
    }
    Pool.runGroup(members[0..n]);
    m = 0;
    while (m < n) : (m += 1) {
        done[c.parMember(g, m)] = true;
    }
    return true;
}

pub fn startWorkers() void {
    if (threads_enabled and c.n_par_groups > 0) Pool.start();
}

/// Called after a hot-swap: the new binary may carry groups the old one
/// did not (or vice versa — the pool is harmless when idle).
pub fn ensureWorkers() void {
    Pool.start();
}

/// Hot-swap support: reload a new .libyte, preserving live entity state if
/// the entity/globals schema hash matches (manual Strategy 4).
var schema_sig: u64 = 0;

/// Entity-state backup region (meta + dense + cold + coldgen) — sized from
/// the build profile (was a hardcoded 0x60000 = the v1 default). Static, not
/// stack: sized for the profile, costs no wasm file bytes (bss).
const ENT_REGION: u32 = layout.ENTITY_BACKUP_LEN;
var hot_backup: [ENT_REGION]u8 = undefined;

/// v23.11: the mutable DATA TAIL — global arrays + entity arrays + every
/// pool plane, one contiguous span [arrays.base, MEM_SIZE). The loader
/// rewrites it on EVERY load (the pool plane is outright memset), so a
/// same-schema swap must back it up and restore it, exactly like the
/// entity region. Before this, live-editing a pool cart in the browser
/// editor emptied the pool on every rebuild (stars vanished) while the
/// swap still reported "state preserved" — pools/arrays are gameplay
/// state, not schema. Static bss: costs no wasm file bytes.
const DATA_TAIL: u32 = layout.DATA_TAIL_LEN;
var hot_backup_tail: [DATA_TAIL]u8 = undefined;

/// v9: page-0 scalars (input/frame/rand/scene/globals/shake/cam) ride
/// along — live-coding keeps your score, RNG phase and camera instead of
/// silently resetting them. The TF registry that types the globals block
/// is hashed into schema_sig, so a mismatched layout re-inits anyway.
const PAGE0_BYTES: u32 = layout.PAGE0_BYTES;
var hot_backup_page0: [PAGE0_BYTES]u8 = undefined;

pub fn computeSchemaSig() u64 {
    // hash of entity schema + typed field registry + globals
    var h: u64 = 1469598103934665603;
    var i: u32 = 0;
    while (i < c.n_entities) : (i += 1) {
        h = hashBytes(h, c.mem[c.ENT_SCHEMA_BASE + i * 6 .. c.ENT_SCHEMA_BASE + i * 6 + 6]);
    }
    h = hashBytes(h, c.mem[c.TF_BASE .. c.TF_BASE + c.n_tfs * c.TF_SIZE]);
    // v23.11: pools + arrays are part of the LAYOUT — a swap that adds,
    // removes, or resizes either must cold-reset. The old entity-only sig
    // let hello_pulse -> starfield (different globals + a 300-row pool)
    // report "state preserved" and draw stale planes.
    h = hashBytes(h, std.mem.asBytes(&c.n_pools));
    i = 0;
    while (i < c.n_pools) : (i += 1) {
        h = hashBytes(h, std.mem.asBytes(&c.pool_cap[i]));
        h = hashBytes(h, std.mem.asBytes(&c.pool_nfields[i]));
        var f: u32 = 0;
        while (f < c.pool_nfields[i]) : (f += 1) {
            h = hashBytes(h, std.mem.asBytes(&c.pool_fw[i][f]));
        }
    }
    h = hashBytes(h, std.mem.asBytes(&c.n_arrs));
    i = 0;
    while (i < c.n_arrs) : (i += 1) {
        h = hashBytes(h, std.mem.asBytes(&c.arr_cap[i]));
        h = hashBytes(h, std.mem.asBytes(&c.arr_wide[i]));
        h = hashBytes(h, std.mem.asBytes(&c.arr_ent[i]));
    }
    // v93 slice 3: a RUNTIME layout swap must invalidate snapshots taken
    // under the old map. The layout fingerprint is mixed in ONLY when the
    // live table is not the legacy one, so every legacy cart keeps the exact
    // signature (and therefore the exact snapshot bytes) it had before.
    if (!layout.isLegacy()) {
        const fp = layout.fingerprint(&layout.current);
        h = hashBytes(h, std.mem.asBytes(&fp));
    }
    return h;
}

fn hashBytes(seed: u64, bytes: []const u8) u64 {
    var h = seed;
    for (bytes) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    return h;
}

/// Snapshot of every schema global the loader mutates — the hotSwap
/// rollback needs all of them to truly restore the previous game.
const LoadCounts = struct {
    n_tfs: u32,
    n_entities: u32,
    n_fns: u32,
    n_tables: u32,
    n_scenes: u32,
    n_sprites: u32,
    n_tracks: u32,
    n_sfx: u32,
    n_anims: u32,
    n_texts: u32,
    n_keys: u32,
    n_fsms: u32,
    n_arrs: u32,
    n_par_groups: u32,
    n_pools: u32,
    pool_len: u32,
    instr_count: u32,
    game_w: u32,
    game_h: u32,
    game_wrap: bool,
    game_world_w: u32,
    game_world_h: u32,

    fn save() LoadCounts {
        return .{
            .n_tfs = c.n_tfs, .n_entities = c.n_entities, .n_fns = c.n_fns,
            .n_tables = c.n_tables, .n_scenes = c.n_scenes, .n_sprites = c.n_sprites,
            .n_tracks = c.n_tracks, .n_sfx = c.n_sfx, .n_anims = c.n_anims,
            .n_texts = c.n_texts, .n_keys = c.n_keys, .n_fsms = c.n_fsms,
            .n_arrs = c.n_arrs, .n_par_groups = c.n_par_groups,
            .n_pools = c.n_pools,
            .pool_len = c.pool_len, .instr_count = c.instr_count,
            .game_w = c.game_w, .game_h = c.game_h, .game_wrap = c.game_wrap,
            .game_world_w = c.game_world_w, .game_world_h = c.game_world_h,
        };
    }

    fn restore(s: LoadCounts) void {
        c.n_tfs = s.n_tfs; c.n_entities = s.n_entities; c.n_fns = s.n_fns;
        c.n_tables = s.n_tables; c.n_scenes = s.n_scenes; c.n_sprites = s.n_sprites;
        c.n_tracks = s.n_tracks; c.n_sfx = s.n_sfx; c.n_anims = s.n_anims;
        c.n_texts = s.n_texts; c.n_keys = s.n_keys; c.n_fsms = s.n_fsms;
        c.n_arrs = s.n_arrs; c.n_par_groups = s.n_par_groups;
        c.n_pools = s.n_pools;
        c.pool_len = s.pool_len; c.instr_count = s.instr_count;
        c.game_w = s.game_w; c.game_h = s.game_h; c.game_wrap = s.game_wrap;
        c.game_world_w = s.game_world_w; c.game_world_h = s.game_world_h;
    }
};

pub fn rememberSchema() void {
    schema_sig = computeSchemaSig();
}

/// Returns true if entity/globals state was preserved.
pub fn hotSwap(blob: []const u8) bool {
    // v88 T1: a swap changes the cartridge (and possibly the game's whole
    // scene feed) — the temporal tile cache must not survive it
    @import("present.zig").clearTileHashes();
    const old_sig = schema_sig;
    const saved: usize = ENT_REGION;
    // v93 slice 1: the backup and restore bases come from the live table.
    // The SIZES stay comptime (the buffers are bss); only the bases move.
    const meta_base = layout.addr(.meta);
    const garr_base = layout.addr(.garr);
    @memcpy(hot_backup[0..saved], c.mem[meta_base .. meta_base + saved]);
    @memcpy(hot_backup_page0[0..PAGE0_BYTES], c.mem[0..PAGE0_BYTES]);
    // v23.11: the data tail (arrays + pools) rides along — see the
    // hot_backup_tail doc above.
    @memcpy(hot_backup_tail[0..], c.mem[garr_base .. garr_base + layout.DATA_TAIL_LEN]);
    // the loader owns the schema globals; snapshot them so a FAILED swap
    // rolls the whole engine view back (counts zeroed by the transactional
    // load would otherwise freeze the previous game)
    const snap_counts = LoadCounts.save();
    // v20: pool + array schema (module state the loader rewrites) must roll
    // back with the counts — a failed swap that got past the pool/arrays
    // trailer would otherwise leave the OLD game addressing the NEW game's
    // bases. (The arrays half closes a latent v11 bug; pools ship correct.)
    const snap_pool_schema = .{
        .n_pools = c.n_pools,
        .pool_cap = c.pool_cap,
        .pool_nfields = c.pool_nfields,
        .pool_base = c.pool_base,
        .pool_defaults = c.pool_defaults,
    };
    const snap_arr_schema = .{
        .n_arrs = c.n_arrs,
        .arr_ent = c.arr_ent,
        .arr_cap = c.arr_cap,
        .arr_base = c.arr_base,
    };

    const rc = loader.load(blob);
    if (rc != c.ERR_OK) {
        // v14 hardening: the failed parse may have clobbered c.mem before
        // bailing (section writes precede validation failures). A watch-mode
        // host would keep calling frame() on the half-parsed state. Roll the
        // entity region + page-0 + schema back so the PREVIOUS game keeps
        // running deterministically; the host reads lila_last_error for the cause.
        LoadCounts.restore(snap_counts);
        c.n_pools = snap_pool_schema.n_pools;
        c.pool_cap = snap_pool_schema.pool_cap;
        c.pool_nfields = snap_pool_schema.pool_nfields;
        c.pool_base = snap_pool_schema.pool_base;
        c.pool_defaults = snap_pool_schema.pool_defaults;
        c.n_arrs = snap_arr_schema.n_arrs;
        c.arr_ent = snap_arr_schema.arr_ent;
        c.arr_cap = snap_arr_schema.arr_cap;
        c.arr_base = snap_arr_schema.arr_base;
        @memcpy(c.mem[meta_base .. meta_base + saved], hot_backup[0..saved]);
        @memcpy(c.mem[0..PAGE0_BYTES], hot_backup_page0[0..PAGE0_BYTES]);
        return false;
    }
    vm.resetVm();
    render.streamReset();
    // (v78: the analytic plane's wipe rides INSIDE loader.load — the ring
    // config must SURVIVE the load, so the reset happens at load start)
    // v88 T1: a new cartridge invalidates the present tail's temporal tile
    // cache (module state OUTSIDE c.mem — the drawq_plane doctrine; a
    // stale cache would skip tiles against a different game's signature)
    @import("present.zig").clearTileHashes();
    audio.reset();
    // v26.5: same stamp/retire contract as init — a hot-swap onto a
    // different image must never run the old image's compiled fns.
    c.cart_hash = c.fnv1a64(blob);
    bridge.imageChanged(c.cart_hash);
    const new_sig = computeSchemaSig();
    if (new_sig == old_sig and saved == ENT_REGION) {
        // schema unchanged: restore entity + globals state
        @memcpy(c.mem[meta_base .. meta_base + saved], hot_backup[0..saved]);
        // v9: page-0 (frame counter, RNG phase, globals block, camera,
        // shake) restores too — the swap is transparent to gameplay.
        @memcpy(c.mem[0..PAGE0_BYTES], hot_backup_page0[0..PAGE0_BYTES]);
        // v23.11: pools + arrays restore too (pool counts live in the
        // planes' first word, so they come back with the bytes).
        @memcpy(c.mem[garr_base .. garr_base + layout.DATA_TAIL_LEN], hot_backup_tail[0..]);
        rememberSchema();
        return true;
    }
    // schema changed: full re-init — a cart start begins with an empty
    // 3D collision world (same contract as engine.init)
    @import("phys3d.zig").reset();
    @import("softshadow.zig").resetCart();
    rememberSchema();
    var i: u32 = 0;
    while (i < c.n_fns) : (i += 1) {
        if (c.fnKind(i) == c.FN_INIT) vm.run(i);
    }
    return false;
}

// ---------------- v92 6.4: scene-tree world plane ----------------
/// ONE OutArena plane: two i32 cells (x, y, raw fixed) per (type, slot).
/// It lives OUTSIDE c.mem, so no SimArena byte moves and no hash can see it.
pub var scene_world: [c.MAX_TYPES * c.MAX_ENT][2]i32 =
    [_][2]i32{ .{ 0, 0 } } ** (c.MAX_TYPES * c.MAX_ENT);

/// The u16 parent cell for (type, slot): 0 = root, else ParentIdx packing.
pub inline fn sceneParentOf(t: u32, idx: u32) u16 {
    return c.rd16(layout.current.parent_ids.base + (t * 512 + idx) * 2);
}

pub fn sceneWorldPos(t: u32, idx: u32) [2]i32 {
    return scene_world[t * c.MAX_ENT + idx];
}

/// Sum the local positions of every live ancestor (16-level limit) and add
/// the entity's own local position. A dead or malformed link stops the walk.
// ---------------- v92 6.19: move_and_slide (Phase 6.2 first slice) ----------------
// Broad phase: a flat solids list rebuilt from the solid flags each frame
// (no spatial grid yet). Narrow phase: 1-px substeps along x, then y, so a
// mover never passes through a solid thinner than its per-frame speed.
// v97: 1024 (was 256). A 300-plate scene used to LOSE its 257th..300th
// solids with no message and exit 0 — a dropped solid is missing collision
// and missing ray hits, which is corruption, not degradation. The storage is
// module statics OUTSIDE c.mem (never hashed, never snapshotted), so raising
// it moves no hash: 1024 entries cost 28 KB (20 B box + 8 B the pair of
// identifying planes). 1024 = two full 512-slot types, and anything above it
// is REFUSED BY NAME — the latch below stops the frame and the runner exits
// non-zero (docs/ENGINE_MAP.md section 8 has the law).
pub const MaxSolids = 1024;
var solids: [MaxSolids][5]i32 = undefined; // x, y, w, h, rise in pixels
var n_solids: u32 = 0;
var solids_type: [MaxSolids]u32 = undefined;
var solids_slot: [MaxSolids]u32 = undefined;

/// v97: the runner's `--max-solids N` lever shrinks the effective cap for one
/// run, so a gate can prove the refusal fires on a cart that otherwise passes.
/// 0 = no override. Never hashed.
pub var max_solids_override: u32 = 0;

pub fn solidCap() u32 {
    return if (max_solids_override != 0 and max_solids_override < MaxSolids)
        max_solids_override
    else
        MaxSolids;
}

fn buildSolids() void {
    n_solids = 0;
    c.solids_overflow = 0;
    const cap = solidCap();
    var seen: u32 = 0;
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        if (c.integCount(t) < 2) continue;
        const x_d = ent.resolveTf(c.integPos(t, 0));
        const y_d = ent.resolveTf(c.integPos(t, 1));
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = t * c.MAX_ENT + idx;
            if (c.ui_solid[at] != 0) {
                seen += 1;
                if (n_solids < cap) {
                    const h = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
                    solids_type[n_solids] = t;
                    solids_slot[n_solids] = idx;
                    solids[n_solids] = .{
                        @divTrunc(ent.fastLoad(x_d, h), 256),
                        @divTrunc(ent.fastLoad(y_d, h), 256),
                        c.ui_w[at],
                        c.ui_h[at],
                        c.ui_slope[at],
                    };
                    n_solids += 1;
                }
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
    // the count requested, not the count kept: the host names the shortfall
    if (seen > cap) c.solids_overflow = seen;
}

/// Top surface of a (possibly sloped) solid at world x. A positive rise
/// lifts the RIGHT edge: surface(x) = y - rise*dx/w (left edge = y).
fn surfaceY(s: usize, x: i32) i32 {
    const b = solids[s];
    var dx = x - b[0];
    if (dx < 0) dx = 0;
    if (dx > b[2]) dx = b[2];
    return b[1] - @divTrunc(b[4] * dx, b[2]);
}

fn boxHits(px: i32, py: i32, w: i32, h: i32) ?usize {
    var s: u32 = 0;
    while (s < n_solids) : (s += 1) {
        const b = solids[s];
        if (px < b[0] + b[2] and px + w > b[0]) {
            if (b[4] > 0) {
                if (py < b[1] + b[3] and py + h >= surfaceY(s, px)) return s;
            } else if (py < b[1] + b[3] and py + h > b[1]) return s;
        }
    }
    return null;
}

fn moveAndSlide(t: u32, idx: u32) void {
    const at = t * c.MAX_ENT + idx;
    const h = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
    const x_d = ent.resolveTf(c.integPos(t, 0));
    const y_d = ent.resolveTf(c.integPos(t, 1));
    var px: i32 = @divTrunc(ent.fastLoad(x_d, h), 256);
    var py: i32 = @divTrunc(ent.fastLoad(y_d, h), 256);
    const vx_d = ent.resolveTf(c.integVel(t, 0));
    const vy_d = ent.resolveTf(c.integVel(t, 1));
    const vx: i32 = @divTrunc(ent.fastLoad(vx_d, h), 256);
    var vy_cells: i32 = ent.fastLoad(vy_d, h);
    if (c.ui_gravity[at] >= 256) {
        vy_cells +%= c.ui_gravity[at];
        ent.fastStore(vy_d, h, vy_cells);
    }
    const vy: i32 = @divTrunc(vy_cells, 256);
    const w = c.ui_w[at];
    const hh = c.ui_h[at];
    const limit_pct = c.ui_slope_limit[at];
    // x axis: 1-px substeps, flush stop against the face. A climbable slope
    // lifts the mover to the surface instead of stopping it.
    if (vx != 0) {
        const dir: i32 = if (vx > 0) 1 else -1;
        var n: i32 = 0;
        const total: i32 = if (vx > 0) vx else -vx;
        while (n < total) : (n += 1) {
            px += dir;
            if (boxHits(px, py, w, hh)) |si| {
                const b = solids[si];
                if (b[4] > 0 and b[4] * 100 <= limit_pct * b[2]) {
                    py = surfaceY(si, px) - hh;
                    continue;
                }
                px = if (dir > 0) b[0] - w else b[0] + b[2];
                break;
            }
        }
    }
    // y axis: same rule, using the x-resolved column.
    if (vy != 0) {
        const dir: i32 = if (vy > 0) 1 else -1;
        var n: i32 = 0;
        const total: i32 = if (vy > 0) vy else -vy;
        while (n < total) : (n += 1) {
            py += dir;
            if (boxHits(px, py, w, hh)) |si| {
                const b = solids[si];
                // v92 6.22: a falling mover lands ON the slope surface, not on
                // the solid's flat top (gravity + slope together).
                py = if (dir > 0)
                    (if (b[4] > 0) surfaceY(si, px) - hh else b[1] - hh)
                else
                    b[1] + b[3];
                if (dir < 0 or c.ui_gravity[at] >= 256) ent.fastStore(vy_d, h, 0); // ceiling kills vy; gravity landing zeroes it
                break;
            }
        }
    }
    // slope snap: stay glued to a climbable surface while walking it.
    {
        var si: u32 = 0;
        while (si < n_solids) : (si += 1) {
            const b = solids[si];
            if (b[4] > 0 and b[4] * 100 <= limit_pct * b[2] and
                px < b[0] + b[2] and px + w > b[0])
            {
                const top = surfaceY(si, px);
                if (py + hh >= top - 2 and py + hh <= top + 2) py = top - hh;
            }
        }
    }
    ent.fastStore(x_d, h, px * 256);
    ent.fastStore(y_d, h, py * 256);
    c.ui_grounded[at] = if (groundCheck(px, py, w, hh)) 1 else 0;
}

fn groundCheck(px: i32, py: i32, w: i32, h: i32) bool {
    var s: u32 = 0;
    while (s < n_solids) : (s += 1) {
        const b = solids[s];
        if (px < b[0] + b[2] and px + w > b[0]) {
            if (b[4] > 0) {
                if (surfaceY(s, px) == py + h) return true;
            } else if (b[1] == py + h) return true;
        }
    }
    return false;
}

/// v92 6.20: raycast against the solids list. Direction is in whole px
/// (an axis or a unit vector); the first solid whose AABB contains a sample
/// point is the hit. Writes packed (type*512+slot) and distance in px.
fn raycastPass() void {
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = t * c.MAX_ENT + idx;
            const r = c.ui_ray[at];
            const dist = r[4];
            if (dist > 0) {
                const ox = r[0]; const oy = r[1];
                const dx = r[2]; const dy = r[3];
                var hit: i32 = -1;
                var hd: i32 = -1;
                var step: i32 = 0;
                while (step <= dist) : (step += 1) {
                    const px = ox + dx * step;
                    const py = oy + dy * step;
                    var si: u32 = 0;
                    var found = false;
                    while (si < n_solids) : (si += 1) {
                        const b = solids[si];
                        if (px >= b[0] and px < b[0] + b[2] and py >= b[1] and py < b[1] + b[3]) {
                            hit = @intCast(solids_type[si] * 512 + solids_slot[si]);
                            hd = step;
                            found = true;
                            break;
                        }
                    }
                    if (found) break;
                }
                c.ui_ray_hit[at] = hit;
                c.ui_ray_dist[at] = hd;
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
}

/// v92 6.20: one line per ray request (gate parses these, --probe only).
pub fn dumpRay() void {
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = t * c.MAX_ENT + idx;
            if (c.ui_ray[at][4] > 0) {
                std.debug.print("ray: slot={d} hit={d} dist={d} o=({d},{d}) d=({d},{d}) max={d}\n", .{ idx, c.ui_ray_hit[at], c.ui_ray_dist[at], c.ui_ray[at][0], c.ui_ray[at][1], c.ui_ray[at][2], c.ui_ray[at][3], c.ui_ray[at][4] });
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
}

/// v97 Q9: the area pass's cap. The inside latch is a u32 bitmask, so a cart
/// may declare at most this many area boxes; the runner's `--area-cap N` lever
/// can only shrink it. Never hashed.
pub const MAX_AREAS: u32 = 32;
pub var max_areas_override: u32 = 0;
/// the dense area list for THIS frame (slot order). Module state, never hashed.
var area_slots: [MAX_AREAS]u32 = undefined;

pub fn areaCap() u32 {
    return if (max_areas_override != 0 and max_areas_override < MAX_AREAS)
        max_areas_override
    else
        MAX_AREAS;
}

/// v92 6.21: area signals. Per area entity, test every positioned entity's
/// AABB once per frame; call on_enter/on_leave only on a crossing.
///
/// v97 Q9: the inside latch is one BIT PER BOX (dense index in slot order),
/// not one shared bit per candidate. Several areas in one cart now each keep
/// their own inside edge; two overlapping boxes used to steal each other's
/// crossings every frame (measured: enter=1 leave=6 on one box, enter=5
/// leave=0 on the other, where both should read 1/1).
fn areaPass() void {
    c.area_overflow = 0;
    const cap = areaCap();
    // prepass: the dense area list. Order = type then slot, which is the order
    // `--probe` prints the `area:` lines in.
    var n_areas: u32 = 0;
    var at_t0: u32 = 0;
    while (at_t0 < c.n_entities) : (at_t0 += 1) {
        if (c.integCount(at_t0) < 2) continue;
        var aidx0 = ent.nextLive(at_t0, 0);
        while (aidx0 != 0xFFFFFFFF) {
            const aat0 = at_t0 * c.MAX_ENT + aidx0;
            if (c.ui_area_w[aat0] > 0 and c.ui_area_h[aat0] > 0) {
                if (n_areas < cap) area_slots[n_areas] = aat0;
                n_areas += 1;
            }
            aidx0 = ent.nextLive(at_t0, aidx0 + 1);
        }
    }
    if (n_areas > cap) {
        // the count requested, not the count kept: the host names the shortfall
        c.area_overflow = n_areas;
        return;
    }
    var k: u32 = 0;
    while (k < n_areas) : (k += 1) {
        const aat = area_slots[k];
        const at_t = aat / c.MAX_ENT;
        const aidx = aat - at_t * c.MAX_ENT;
        const aw = c.ui_area_w[aat] * 256;
        const ah = c.ui_area_h[aat] * 256;
        const ahd = (@as(u32, ent.genOf(at_t, @intCast(aidx))) << 20) | aidx;
        const bit: u32 = @as(u32, 1) << @intCast(k);
        const ax = ent.fastLoad(ent.resolveTf(c.integPos(at_t, 0)), ahd);
        const ay = ent.fastLoad(ent.resolveTf(c.integPos(at_t, 1)), ahd);
        var bt: u32 = 0;
        while (bt < c.n_entities) : (bt += 1) {
            if (c.integCount(bt) < 2 or bt == at_t) continue;
            var bidx = ent.nextLive(bt, 0);
            while (bidx != 0xFFFFFFFF) {
                const bat = bt * c.MAX_ENT + bidx;
                const bhd = (@as(u32, ent.genOf(bt, bidx)) << 20) | bidx;
                const bx = ent.fastLoad(ent.resolveTf(c.integPos(bt, 0)), bhd);
                const by = ent.fastLoad(ent.resolveTf(c.integPos(bt, 1)), bhd);
                const bw = c.ui_w[bat] * 256;
                const bh = c.ui_h[bat] * 256;
                const inside = bx < ax + aw and bx + bw > ax and by < ay + ah and by + bh > ay;
                const was_in = (sg.in_area[bat] & bit) != 0;
                if (inside and !was_in) {
                    sg.in_area[bat] |= bit;
                    sg.enter_count[aat] += 1;
                    sg.area_last[aat] = @bitCast(bhd);
                    if (c.ui_on_enter[aat] != 0) _ = callUser(c.ui_on_enter[aat] - 1, @bitCast(bhd));
                } else if (!inside and was_in) {
                    sg.in_area[bat] &= ~bit;
                    sg.leave_count[aat] += 1;
                    sg.area_last[aat] = @bitCast(bhd);
                    if (c.ui_on_leave[aat] != 0) _ = callUser(c.ui_on_leave[aat] - 1, @bitCast(bhd));
                }
                bidx = ent.nextLive(bt, bidx + 1);
            }
        }
    }
}

fn callUser(fi: i32, h: i32) bool {
    return vm.call_fn(@intCast(fi), &[_]i32{h});
}

/// v92 6.21: one line per area entity (gate parses these, --probe only).
pub fn dumpArea() void {
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = t * c.MAX_ENT + idx;
            if (c.ui_area_w[at] > 0 and c.ui_area_h[at] > 0) {
                std.debug.print("area: slot={d} enter={d} leave={d} last={d}\n", .{ idx, sg.enter_count[at], sg.leave_count[at], sg.area_last[at] });
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
}

fn sceneWorldPass() void {
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        if (c.integCount(t) < 2) continue; // no x/y pair: not a positioned type
        const x_d = ent.resolveTf(c.integPos(t, 0));
        const y_d = ent.resolveTf(c.integPos(t, 1));
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const h = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
            var x = ent.fastLoad(x_d, h);
            var y = ent.fastLoad(y_d, h);
            var pid = sceneParentOf(t, idx);
            var depth: u32 = 0;
            while (pid != layout.ParentIdx.ROOT and depth < 16) : (depth += 1) {
                const pt = layout.ParentIdx.typeOf(pid);
                const ps = layout.ParentIdx.slotOf(pid);
                if (pt >= c.n_entities or ps >= c.MAX_ENT) break;
                if (!ent.isAlive(pt, ps)) break;
                if (c.integCount(pt) < 2) break;
                const ph = (@as(u32, ent.genOf(pt, ps)) << 20) | ps;
                x +%= ent.fastLoad(ent.resolveTf(c.integPos(pt, 0)), ph);
                y +%= ent.fastLoad(ent.resolveTf(c.integPos(pt, 1)), ph);
                pid = sceneParentOf(pt, ps);
            }
            scene_world[t * c.MAX_ENT + idx] = .{ x, y };
            idx = ent.nextLive(t, idx + 1);
        }
    }
}

/// Print one line per parented entity (the gate script parses these).
/// Returns true when at least one entity has a parent.
pub fn dumpScene() bool {
    var any = false;
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const pid = sceneParentOf(t, idx);
            if (pid != layout.ParentIdx.ROOT) {
                any = true;
                const pt = layout.ParentIdx.typeOf(pid);
                const ps = layout.ParentIdx.slotOf(pid);
                const pw = scene_world[pt * c.MAX_ENT + ps];
                const cw = scene_world[t * c.MAX_ENT + idx];
                const ch = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
                const lx = ent.fastLoad(ent.resolveTf(c.integPos(t, 0)), ch);
                const ly = ent.fastLoad(ent.resolveTf(c.integPos(t, 1)), ch);
                std.debug.print("scene: parent type={d} slot={d} world=({d},{d}) | child type={d} slot={d} local=({d},{d}) world=({d},{d})\n",
                    .{ pt, ps, pw[0], pw[1], t, idx, lx, ly, cw[0], cw[1] });
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
    return any;
}

/// v92 6.11 UI layout, AFTER the world pass. Rule: vbox/hbox use a fixed
// gap and IGNORE the child's local x/y (the engine has no cell size); the
// i-th child in slot order sits at container world + i*gap along one axis.
/// v92 6.13: the UI bar pixel plane (module state, never hashed). Bars
/// rasterize real pixels here each frame; the gate counts them.
pub const UI_PX_MAX = 1024 * 768;
/// v92 6.18: label glyph pixels (5x7 bitmap font, module state).
pub var ui_text_px: [UI_PX_MAX]u32 = .{0} ** UI_PX_MAX;

/// Slice E2: world-space label glyph blocks captured for the shadow map.
/// Screen-space labels (`label_screen`) never enter this list. Q24.8 world
/// cells; module state outside c.mem (never hashed, never snapshotted).
pub const WorldCaster = struct { x: i32, y: i32, z: i32, r: i32 };
pub var world_casters: [2048]WorldCaster = undefined;
pub var world_caster_n: usize = 0;
var capture_world: bool = false;
var capture_yup: bool = false;
var capture_fwd: i32 = 0;

/// E2 opt-in world-label projection: the analytic Mosaic plane is Y-UP
/// (y = height, z = depth), so an all-caster cart's world labels use the
/// same pinhole instead of the legacy Z-UP proj3. Old carts never enter
/// this branch and keep proj3 byte-for-byte.
fn projLabelYUp(px: i32, py: i32, pz: i32) c.ProjResult {
    const camx: i32 = @bitCast(c.rd32(c.ADDR_CAM3_X));
    const camy: i32 = @bitCast(c.rd32(c.ADDR_CAM3_Y));
    const camz: i32 = @bitCast(c.rd32(c.ADDR_CAM3_Z));
    const dx = px -% camx;
    const dy = py -% camy;
    const dz = pz -% camz;
    if (dz < c.PROJ_NEAR) return .{ .sx = 0, .sy = 0, .scale = 0, .ok = false };
    const focal: i32 = @intCast((c.game_w / 2) << 8);
    const half_w: i32 = @intCast((c.game_w / 2) << 8);
    const half_h: i32 = @intCast((c.game_h / 2) << 8);
    const sx = half_w +% c.divF(c.mulF(dx, focal), dz);
    const sy = half_h -% c.divF(c.mulF(dy, focal), dz);
    const scale = c.divF(focal, dz);
    return .{ .sx = sx, .sy = sy, .scale = scale, .ok = true };
}

pub fn worldCasterCount() u32 {
    return @intCast(world_caster_n);
}

pub fn worldCasterAt(i: u32) WorldCaster {
    return world_casters[i];
}

fn recordGlyphCaster(sx: i32, sy: i32, block: i32) void {
    if (!capture_world or world_caster_n >= world_casters.len) return;
    if (block <= 0 or capture_fwd <= 0) return;
    const focal: i32 = @intCast((c.game_w / 2) << 8);
    if (focal <= 0) return;
    const half_w: i32 = @intCast((c.game_w / 2) << 8);
    const half_h: i32 = @intCast((c.game_h / 2) << 8);
    const sxq = (sx << 8) + 128;
    const syq = (sy << 8) + 128;
    const right = c.divF(c.mulF(sxq - half_w, capture_fwd), focal);
    const up = c.divF(c.mulF(half_h - syq, capture_fwd), focal);
    const camx: i32 = @bitCast(c.rd32(c.ADDR_CAM3_X));
    const camy: i32 = @bitCast(c.rd32(c.ADDR_CAM3_Y));
    const camz: i32 = @bitCast(c.rd32(c.ADDR_CAM3_Z));
    const world_block = c.divF(c.mulF(capture_fwd, block << 8), focal);
    const r = @divTrunc(world_block, 2);
    if (r <= 0) return;
    if (capture_yup) {
        // Mosaic Y-UP: x right, y height, z depth (no yaw/pitch).
        world_casters[world_caster_n] = .{
            .x = camx +% right,
            .y = camy +% up,
            .z = camz +% capture_fwd,
            .r = r,
        };
    } else {
        // Legacy proj3 is Z-UP; the shadow map is Y-UP. Swap y/z.
        const yaw: i32 = @bitCast(c.rd32(c.ADDR_CAM3_YAW));
        const pitch: i32 = @bitCast(c.rd32(c.ADDR_CAM3_PITCH));
        const syaw = c.sinA(yaw);
        const cyaw = c.cosA(yaw);
        const spit = c.sinA(pitch);
        const cpit = c.cosA(pitch);
        const fwd0 = c.mulF(capture_fwd, cpit) - c.mulF(up, spit);
        const dz = c.mulF(up, cpit) + c.mulF(capture_fwd, spit);
        const dx = c.mulF(right, cyaw) + c.mulF(fwd0, syaw);
        const dy = -c.mulF(right, syaw) + c.mulF(fwd0, cyaw);
        world_casters[world_caster_n] = .{
            .x = camx +% dx,
            .y = camz +% dz,
            .z = camy +% dy,
            .r = r,
        };
    }
    world_caster_n += 1;
}

/// 5x7 font: each row is 5 low bits, bit 4 = leftmost column.
/// v95: PUB — the modern plane's glyph arm (turbo_boot's HUD rows) reads
/// this ONE table. There is no second font.
/// Slice C2 gate teeth: runtime switches set by the runner before init.
pub var sabotage_corrupt_glyph: bool = false;
pub var sabotage_glyph_landed: bool = false;
pub var sabotage_scale: bool = false;
pub var sabotage_scale_landed: bool = false;
/// Slice C3 carhud gate knobs: HUD-off cost baseline + two teeth.
pub var hud_off: bool = false;
pub var sabotage_carhud_speed: bool = false;
pub var sabotage_carhud_speed_landed: bool = false;
pub var sabotage_carhud_anchor: bool = false;
pub var sabotage_carhud_anchor_landed: bool = false;

/// Small kerning pair table, in pixels at scale 1.
const KernPair = struct { a: u8, b: u8, px: i32 };
const KERN_PAIRS = [_]KernPair{
    .{ .a = 'A', .b = 'V', .px = -1 },
    .{ .a = 'A', .b = 'W', .px = -1 },
    .{ .a = 'A', .b = 'Y', .px = -1 },
    .{ .a = 'L', .b = 'T', .px = -1 },
    .{ .a = 'L', .b = 'V', .px = -1 },
    .{ .a = 'L', .b = 'W', .px = -1 },
    .{ .a = 'L', .b = 'Y', .px = -1 },
    .{ .a = 'P', .b = 'A', .px = -1 },
    .{ .a = 'F', .b = 'A', .px = -1 },
    .{ .a = 'T', .b = 'o', .px = -1 },
    .{ .a = 'T', .b = 'a', .px = -1 },
    .{ .a = 'T', .b = 'e', .px = -1 },
    .{ .a = 'Y', .b = 'o', .px = -1 },
    .{ .a = 'W', .b = 'a', .px = -1 },
    .{ .a = 'W', .b = 'o', .px = -1 },
};

/// Pair kerning in pixels at scale 1 (0 = no kern).
pub fn kernPairPx(a: u8, b: u8) i32 {
    for (KERN_PAIRS) |k| {
        if (k.a == a and k.b == b) return k.px;
    }
    return 0;
}

/// Full printable ASCII 5x7 font: 0x20..0x7E, 95 glyphs x 7 rows = 665 bytes.
/// Existing A-Z, 0-9, space, `.`, `-`, `:`, `%` shapes are byte-identical.
pub fn glyph5x7(ch: u8) ?[7]u8 {
    if (sabotage_corrupt_glyph and ch == 'M') {
        sabotage_glyph_landed = true;
        return .{ 0b11111, 0b10001, 0b10101, 0b10001, 0b10101, 0b10001, 0b11111 };
    }
    return switch (ch) {
        ' ' => .{ 0, 0, 0, 0, 0, 0, 0 },
        '!' => .{ 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0, 0b00100 },
        0x22 => .{ 0b01010, 0b01010, 0b01010, 0, 0, 0, 0 },
        '#' => .{ 0b01010, 0b01010, 0b11111, 0b01010, 0b11111, 0b01010, 0b01010 },
        '$' => .{ 0b00100, 0b01111, 0b10100, 0b01110, 0b00101, 0b11110, 0b00100 },
        '%' => .{ 0b11001, 0b11010, 0b00100, 0b01000, 0b10110, 0b00110, 0 },
        '&' => .{ 0b01100, 0b10010, 0b10100, 0b01000, 0b10101, 0b10010, 0b01101 },
        0x27 => .{ 0b00100, 0b00100, 0b01000, 0, 0, 0, 0 },
        '(' => .{ 0b00010, 0b00100, 0b01000, 0b01000, 0b01000, 0b00100, 0b00010 },
        ')' => .{ 0b01000, 0b00100, 0b00010, 0b00010, 0b00010, 0b00100, 0b01000 },
        '*' => .{ 0, 0b00100, 0b10101, 0b01110, 0b10101, 0b00100, 0 },
        '+' => .{ 0, 0b00100, 0b00100, 0b11111, 0b00100, 0b00100, 0 },
        ',' => .{ 0, 0, 0, 0, 0, 0b00100, 0b01000 },
        '-' => .{ 0, 0, 0, 0b11111, 0, 0, 0 },
        '.' => .{ 0, 0, 0, 0, 0, 0b01100, 0b01100 },
        '/' => .{ 0b00001, 0b00010, 0b00010, 0b00100, 0b01000, 0b01000, 0b10000 },
        '0' => .{ 0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110 },
        '1' => .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        '2' => .{ 0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0b01000, 0b11111 },
        '3' => .{ 0b11111, 0b00010, 0b00100, 0b00010, 0b00001, 0b10001, 0b01110 },
        '4' => .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 },
        '5' => .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 },
        '6' => .{ 0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110 },
        '7' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 },
        '8' => .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 },
        '9' => .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 },
        ':' => .{ 0, 0b01100, 0b01100, 0, 0b01100, 0b01100, 0 },
        ';' => .{ 0, 0b00110, 0b00110, 0, 0b00110, 0b00100, 0b01000 },
        '<' => .{ 0b00010, 0b00100, 0b01000, 0b10000, 0b01000, 0b00100, 0b00010 },
        '=' => .{ 0, 0, 0b11111, 0, 0b11111, 0, 0 },
        '>' => .{ 0b01000, 0b00100, 0b00010, 0b00001, 0b00010, 0b00100, 0b01000 },
        '?' => .{ 0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0, 0b00100 },
        '@' => .{ 0b01110, 0b10001, 0b10111, 0b10101, 0b10111, 0b10000, 0b01110 },
        'A' => .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'B' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10001, 0b10001, 0b11110 },
        'C' => .{ 0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110 },
        'D' => .{ 0b11110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b11110 },
        'E' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 },
        'F' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 },
        'G' => .{ 0b01110, 0b10001, 0b10000, 0b10111, 0b10001, 0b10001, 0b01110 },
        'H' => .{ 0b10001, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'I' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b11111 },
        'J' => .{ 0b00111, 0b00010, 0b00010, 0b00010, 0b00010, 0b10010, 0b01100 },
        'K' => .{ 0b10001, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010, 0b10001 },
        'L' => .{ 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111 },
        'M' => .{ 0b10001, 0b11011, 0b10101, 0b10101, 0b10001, 0b10001, 0b10001 },
        'N' => .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 },
        'O' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'P' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000 },
        'Q' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10101, 0b10010, 0b01101 },
        'R' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001 },
        'S' => .{ 0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110 },
        'T' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 },
        'U' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'V' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 },
        'W' => .{ 0b10001, 0b10001, 0b10001, 0b10101, 0b10101, 0b11011, 0b10001 },
        'X' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001, 0b10001 },
        'Y' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b00100, 0b00100, 0b00100 },
        'Z' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b10000, 0b11111 },
        '[' => .{ 0b01110, 0b01000, 0b01000, 0b01000, 0b01000, 0b01000, 0b01110 },
        0x5C => .{ 0b10000, 0b01000, 0b01000, 0b00100, 0b00010, 0b00010, 0b00001 },
        ']' => .{ 0b01110, 0b00010, 0b00010, 0b00010, 0b00010, 0b00010, 0b01110 },
        '^' => .{ 0b00100, 0b01010, 0b10001, 0, 0, 0, 0 },
        '_' => .{ 0, 0, 0, 0, 0, 0, 0b11111 },
        '`' => .{ 0b01000, 0b00100, 0b00010, 0, 0, 0, 0 },
        'a' => .{ 0, 0, 0b01110, 0b00001, 0b01111, 0b10001, 0b01111 },
        'b' => .{ 0b10000, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b11110 },
        'c' => .{ 0, 0, 0b01110, 0b10000, 0b10000, 0b10000, 0b01110 },
        'd' => .{ 0b00001, 0b00001, 0b01111, 0b10001, 0b10001, 0b10001, 0b01111 },
        'e' => .{ 0, 0, 0b01110, 0b10001, 0b11111, 0b10000, 0b01110 },
        'f' => .{ 0b00110, 0b01001, 0b01000, 0b11100, 0b01000, 0b01000, 0b01000 },
        'g' => .{ 0, 0b01111, 0b10001, 0b10001, 0b01111, 0b00001, 0b01110 },
        'h' => .{ 0b10000, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b10001 },
        'i' => .{ 0b00100, 0, 0b01100, 0b00100, 0b00100, 0b00100, 0b01110 },
        'j' => .{ 0b00010, 0, 0b00110, 0b00010, 0b00010, 0b10010, 0b01100 },
        'k' => .{ 0b10000, 0b10000, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010 },
        'l' => .{ 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        'm' => .{ 0, 0, 0b11010, 0b10101, 0b10101, 0b10101, 0b10101 },
        'n' => .{ 0, 0, 0b11110, 0b10001, 0b10001, 0b10001, 0b10001 },
        'o' => .{ 0, 0, 0b01110, 0b10001, 0b10001, 0b10001, 0b01110 },
        'p' => .{ 0, 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000 },
        'q' => .{ 0, 0b01111, 0b10001, 0b10001, 0b01111, 0b00001, 0b00001 },
        'r' => .{ 0, 0, 0b10110, 0b11001, 0b10000, 0b10000, 0b10000 },
        's' => .{ 0, 0, 0b01111, 0b10000, 0b01110, 0b00001, 0b11110 },
        't' => .{ 0b01000, 0b01000, 0b11100, 0b01000, 0b01000, 0b01001, 0b00110 },
        'u' => .{ 0, 0, 0b10001, 0b10001, 0b10001, 0b10011, 0b01101 },
        'v' => .{ 0, 0, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 },
        'w' => .{ 0, 0, 0b10001, 0b10101, 0b10101, 0b10101, 0b01010 },
        'x' => .{ 0, 0, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001 },
        'y' => .{ 0, 0b10001, 0b10001, 0b10001, 0b01111, 0b00001, 0b01110 },
        'z' => .{ 0, 0, 0b11111, 0b00010, 0b00100, 0b01000, 0b11111 },
        '{' => .{ 0b00010, 0b00100, 0b00100, 0b01000, 0b00100, 0b00100, 0b00010 },
        '|' => .{ 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 },
        '}' => .{ 0b01000, 0b00100, 0b00100, 0b00010, 0b00100, 0b00100, 0b01000 },
        '~' => .{ 0, 0, 0b01000, 0b10101, 0b00010, 0, 0 },
        else => null,
    };
}

fn cam3Active() bool {
    const any = c.rd32(c.ADDR_CAM3_X) | c.rd32(c.ADDR_CAM3_Y) | c.rd32(c.ADDR_CAM3_Z) |
        c.rd32(c.ADDR_CAM3_YAW) | c.rd32(c.ADDR_CAM3_PITCH);
    return any != 0;
}

fn labelScaleQ(at: usize) i32 {
    const raw = c.ui_label_scale[at];
    const s: i32 = if (raw <= 0) 256 else raw;
    return @min(s, 4096);
}

/// Scale a pixel offset by Q24.8 scale; fractional edges use floor.
fn scaleEdgePx(v: i32, scale_q: i32) i32 {
    return @intCast(@divFloor(@as(i64, v) * @as(i64, scale_q), 256));
}

fn emitGlyphScaled(g: [7]u8, gx: i32, gy: i32, scale_q: i32) void {
    // Scale 1 fast path keeps the legacy per-pixel loop and cost.
    if (scale_q == 256) {
        var r: usize = 0;
        while (r < 7) : (r += 1) {
            var col: usize = 0;
            while (col < 5) : (col += 1) {
                if (g[r] & (@as(u8, 1) << @intCast(4 - col)) != 0) {
                    const x = gx + @as(i32, @intCast(col));
                    const y = gy + @as(i32, @intCast(r));
                    if (x >= 0 and x < @as(i32, @intCast(ui_px_w)) and y >= 0 and y < @as(i32, @intCast(ui_px_h))) {
                        ui_text_px[@as(usize, @intCast(y)) * ui_px_w + @as(usize, @intCast(x))] = 0xFFFFFFFF;
                        recordGlyphCaster(x, y, 1);
                    }
                }
            }
        }
        return;
    }
    var r: usize = 0;
    while (r < 7) : (r += 1) {
        var col: usize = 0;
        while (col < 5) : (col += 1) {
            if (g[r] & (@as(u8, 1) << @intCast(4 - col)) != 0) {
                const x0 = gx + scaleEdgePx(@intCast(col), scale_q);
                const x1 = gx + scaleEdgePx(@intCast(col + 1), scale_q);
                const y0 = gy + scaleEdgePx(@intCast(r), scale_q);
                const y1 = gy + scaleEdgePx(@intCast(r + 1), scale_q);
                recordGlyphCaster(@divTrunc(x0 + x1, 2), @divTrunc(y0 + y1, 2), @max(x1 - x0, y1 - y0));
                var y = y0;
                while (y < y1) : (y += 1) {
                    if (y < 0 or y >= @as(i32, @intCast(ui_px_h))) continue;
                    var x = x0;
                    while (x < x1) : (x += 1) {
                        if (x < 0 or x >= @as(i32, @intCast(ui_px_w))) continue;
                        ui_text_px[@as(usize, @intCast(y)) * ui_px_w + @as(usize, @intCast(x))] = 0xFFFFFFFF;
                    }
                }
            }
        }
    }
}

/// Draw a label's glyphs into ui_text_px. Returns false when the text has a
/// character the font does not cover (caller falls back to the swatch).
pub fn drawLabelGlyphs(at: usize) bool {
    // Slice C3 cost baseline: --hud-off skips all label glyph work while the
    // scene, layout and state remain identical.
    if (hud_off) return true;
    capture_world = false;
    capture_yup = false;
    defer capture_world = false;
    // Static labels keep the exact baked-text path (positive label encoding);
    // dynamic label_str labels carry -(string_id + 1) and read the OutArena
    // string buffer instead (Slice C1).
    const lbl = c.ui_label[at];
    const flags = c.ui_label_flags[at];
    const kern_on = (flags & 1) != 0;
    const screen_space = (flags & 2) != 0;
    var gx: i32 = @divTrunc(scene_world[at][0], 256);
    var gy: i32 = @divTrunc(scene_world[at][1], 256);
    // Slice C2: labels without label_screen project their anchor through the
    // existing cam3 path when a camera is live. Legacy carts (cam3 all zero)
    // and label_screen labels stay on the raw screen-pixel path.
    if (!screen_space and cam3Active()) {
        const yup = softshadow.allCastersActive();
        const p = if (yup)
            projLabelYUp(scene_world[at][0], scene_world[at][1], 0)
        else
            c.proj3(scene_world[at][0], scene_world[at][1], 0);
        if (!p.ok) return true;
        gx = @divTrunc(p.sx, 256);
        gy = @divTrunc(p.sy, 256);
        const focal: i32 = @intCast((c.game_w / 2) << 8);
        if (p.scale > 0 and focal > 0) {
            capture_world = true;
            capture_yup = yup;
            capture_fwd = c.divF(focal, p.scale);
        }
    }
    // Slice C3 tooth: move every screen-space anchor one pixel right.
    if (screen_space and sabotage_carhud_anchor) {
        sabotage_carhud_anchor_landed = true;
        gx += 1;
    }
    var scale = labelScaleQ(at);
    if (sabotage_scale and scale != 256) {
        sabotage_scale_landed = true;
        scale += 128;
    }
    const adv_base = scaleEdgePx(6, scale);
    const dyn = lbl < 0;
    const sid: i32 = if (dyn) -lbl - 1 else 0;
    // Slice C3 tooth: freeze dynamic string 0 ("Speed ...") to a constant.
    const FROZEN_SPEED = "Speed 000";
    var freeze_speed = false;
    if (sabotage_carhud_speed and dyn and sid == 0) {
        sabotage_carhud_speed_landed = true;
        freeze_speed = true;
    }
    const row: u32 = if (!dyn) c.ADDR_TEXTS + @as(u32, @intCast(lbl - 1)) * c.TEXT_STRIDE else 0;
    const len: usize = if (freeze_speed) FROZEN_SPEED.len else if (dyn) strings.visibleLen(sid) else c.mem[row];
    var k: usize = 0;
    while (k < len) : (k += 1) {
        const ch = if (freeze_speed) FROZEN_SPEED[k] else if (dyn) strings.byteAt(sid, k) else c.mem[row + 1 + k];
        const g = glyph5x7(ch) orelse return false;
        emitGlyphScaled(g, gx, gy, scale);
        var adv = adv_base;
        if (kern_on and k + 1 < len) {
            const nch = if (freeze_speed) FROZEN_SPEED[k + 1] else if (dyn) strings.byteAt(sid, k + 1) else c.mem[row + 1 + k + 1];
            adv += scaleEdgePx(kernPairPx(ch, nch), scale);
        }
        gx += adv;
    }
    return true;
}
/// Slice C1 gate/bench helpers. A dynamic label is encoded negative in
/// c.ui_label (string id + 1); a static label is positive (text atom + 1).
/// Scan live entities for one of either kind.
pub fn findLabelEntity(want_dynamic: bool) ?usize {
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = @as(usize, t) * c.MAX_ENT + idx;
            const lbl = c.ui_label[at];
            if ((want_dynamic and lbl < 0) or (!want_dynamic and lbl > 0)) return at;
            idx = ent.nextLive(t, idx + 1);
        }
    }
    return null;
}

/// Slice C2: find a live label by normalized scale and flags (bench).
pub fn findLabelForBench(scale_q: i32, want_screen: bool, want_kern: bool) ?usize {
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = @as(usize, t) * c.MAX_ENT + idx;
            if (c.ui_label[at] != 0 and labelScaleQ(at) == scale_q) {
                const fl = c.ui_label_flags[at];
                if (((fl & 2) != 0) == want_screen and ((fl & 1) != 0) == want_kern) return at;
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
    return null;
}

/// FNV-1a over the label glyph plane (each pixel as LE u32), plus ink count.
pub fn uiTextChecksum() u64 {
    const w: usize = @min(ui_px_w, 1024);
    const h: usize = @min(ui_px_h, 768);
    var hash: u64 = 1469598103934665603;
    var n: usize = 0;
    while (n < w * h) : (n += 1) {
        const v = ui_text_px[n];
        var k: usize = 0;
        while (k < 4) : (k += 1) {
            hash ^= @as(u8, @truncate(v >> @intCast(8 * k)));
            hash *%= 1099511628211;
        }
    }
    return hash;
}

pub fn uiTextInk() u32 {
    const w: usize = @min(ui_px_w, 1024);
    const h: usize = @min(ui_px_h, 768);
    var n: usize = 0;
    var c0: u32 = 0;
    while (n < w * h) : (n += 1) {
        if (ui_text_px[n] != 0) c0 += 1;
    }
    return c0;
}

pub var ui_px: [UI_PX_MAX]u8 = .{0} ** UI_PX_MAX;
pub var ui_px_w: u32 = 0;
pub var ui_px_h: u32 = 0;

fn clearUiPx() void {
    ui_px_w = @min(c.game_w, 1024);
    ui_px_h = @min(c.game_h, 768);
    @memset(ui_px[0 .. ui_px_w * ui_px_h], 0);
}

fn fillRectPx(x0: i32, y0: i32, w: i32, h: i32) void {
    var yy: i32 = 0;
    while (yy < h) : (yy += 1) {
        const y = y0 + yy;
        if (y < 0 or y >= @as(i32, @intCast(ui_px_h))) continue;
        var xx: i32 = 0;
        while (xx < w) : (xx += 1) {
            const x = x0 + xx;
            if (x < 0 or x >= @as(i32, @intCast(ui_px_w))) continue;
            ui_px[@as(u32, @intCast(y)) * ui_px_w + @as(u32, @intCast(x))] = 1;
        }
    }
}

fn uiLayoutPass() void {
    clearUiPx();
    @memset(ui_text_px[0 .. ui_px_w * ui_px_h], 0);
    world_caster_n = 0;
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = t * c.MAX_ENT + idx;
            const kind = c.ui_kind[at];
            if (kind == 1 or kind == 2) {
                const base_world = scene_world[at];
                const step: i32 = c.ui_gap[at] * 256;
                var cursor: i32 = 0;
                var cidx = ent.nextLive(t, 0);
                while (cidx != 0xFFFFFFFF) {
                    if (sceneParentOf(t, cidx) == layout.ParentIdx.pack(t, idx)) {
                        const cat = t * c.MAX_ENT + cidx;
                        scene_world[cat] = if (kind == 1)
                            .{ base_world[0], base_world[1] + cursor }
                        else
                            .{ base_world[0] + cursor, base_world[1] };
                        const size = if (kind == 1) c.ui_h[cat] else c.ui_w[cat];
                        cursor += size * 256 + step;
                    }
                    cidx = ent.nextLive(t, cidx + 1);
                }
            } else if (kind == 4) {
                const wpx = @divTrunc(c.ui_w[at] * c.ui_bar[at], 256);
                const hpx = c.ui_h[at];
                fillRectPx(@divTrunc(scene_world[at][0], 256), @divTrunc(scene_world[at][1], 256), wpx, hpx);
                // v92 6.16: emit the bar into the SPRITE draw list (not
                // drawq): one quad per height-sized block, sprite 0, scale
                // chosen for a 2-unit quad so each block is h x h pixels.
                // The PPM writer rasterizes these instances directly.
                if (drawlist.count() < 200000 and hpx > 0 and wpx > 0) {
                    const x0: i32 = @divTrunc(scene_world[at][0], 256);
                    const y0: i32 = @divTrunc(scene_world[at][1], 256);
                    const sc: i32 = hpx * 128; // 2-unit quad -> h px
                    var bx: i32 = x0;
                    const x_end = x0 + wpx;
                    while (bx < x_end) {
                        _ = drawlist.append(bx * 256, y0 * 256, sc, 0xFF55DD88, 0, 0);
                        bx += hpx;
                    }
                }
            } else if (c.ui_label[at] != 0 and drawLabelGlyphs(at)) {
                // glyphs drawn into ui_text_px (the PPM writer overlays it)
            } else if (c.ui_label[at] != 0) {
                // fallback: a character the 5x7 font does not cover.
                const lw = if (c.ui_w[at] > 0) c.ui_w[at] else 10;
                const lh = if (c.ui_h[at] > 0) c.ui_h[at] else 4;
                const lx = @divTrunc(scene_world[at][0], 256);
                const ly = @divTrunc(scene_world[at][1], 256);
                var bx: i32 = lx;
                const xe = lx + lw;
                while (bx < xe) {
                    _ = drawlist.append(bx * 256, ly * 256, lh * 128, 0xFFDD8800, 0, 0);
                    bx += lh;
                }
            } else if (kind == 3) {
                const a: u32 = c.ui_anchor[at] % 9;
                const m: i32 = c.ui_margin[at] * 256;
                const w: i32 = @as(i32, @intCast(c.game_w)) * 256;
                const h: i32 = @as(i32, @intCast(c.game_h)) * 256;
                const col = a % 3;
                const row = a / 3;
                const x = if (col == 0) m else if (col == 1) @divTrunc(w, 2) else w - m;
                const y = if (row == 0) m else if (row == 1) @divTrunc(h, 2) else h - m;
                scene_world[at] = .{ x, y };
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
}

/// v92 6.19: one line per sliding entity (gate parses these, --probe only).
pub fn dumpSlide() void {
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = t * c.MAX_ENT + idx;
            if (c.ui_slide[at] != 0) {
                const w = scene_world[at];
                var vy: i32 = 0;
                if (c.integCount(t) >= 2) {
                    const h2 = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
                    vy = @divTrunc(ent.fastLoad(ent.resolveTf(c.integVel(t, 1)), h2), 256);
                }
                std.debug.print("slide: slot={d} pos=({d},{d}) grounded={d} vy={d}\n", .{ idx, w[0], w[1], c.ui_grounded[at], vy });
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
}

/// Print one line per UI entity (gate parses these, --probe only).
pub fn dumpUi() void {
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        var idx = ent.nextLive(t, 0);
        while (idx != 0xFFFFFFFF) {
            const at = t * c.MAX_ENT + idx;
            if (c.ui_kind[at] != 0) {
                const w = scene_world[at];
                if (c.ui_kind[at] == 4) {
                    var count: u32 = 0;
                    var yy: i32 = 0;
                    while (yy < c.ui_h[at]) : (yy += 1) {
                        const y = @divTrunc(scene_world[at][1], 256) + yy;
                        if (y < 0 or y >= @as(i32, @intCast(ui_px_h))) continue;
                        var xx: i32 = 0;
                        while (xx < @divTrunc(c.ui_w[at] * c.ui_bar[at], 256)) : (xx += 1) {
                            const x = @divTrunc(scene_world[at][0], 256) + xx;
                            if (x < 0 or x >= @as(i32, @intCast(ui_px_w))) continue;
                            count += ui_px[@as(u32, @intCast(y)) * ui_px_w + @as(u32, @intCast(x))];
                        }
                    }
                    std.debug.print("ui: slot={d} kind=4 bar size=({d},{d}) value={d} width_px={d} filled_px={d}\n", .{ idx, c.ui_w[at], c.ui_h[at], c.ui_bar[at], @divTrunc(c.ui_w[at] * c.ui_bar[at], 256), count });
                } else {
                    std.debug.print("ui: slot={d} kind={d} world=({d},{d})\n", .{ idx, c.ui_kind[at], w[0], w[1] });
                }
            }
            idx = ent.nextLive(t, idx + 1);
        }
    }
}

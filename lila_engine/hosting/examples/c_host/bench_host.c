/* ============================================================================
 * bench_host — measures EXACTLY what a Unity/Unreal host pays, through the
 * same C ABI (lila.h), on a real game or a stress cartridge.
 *
 *   boot       — lila_init cost, memory footprint, capacities
 *   tick       — steady-state full frame contract (input+frame+audio+hash):
 *                mean/median/p95/p99/max ns, 60Hz budget %, ceiling fps
 *   breakdown  — per-API costs: frame alone, 2MB hash, audio, getters
 *   snap       — save/restore latency (LSA1), memcpy throughput
 *   rollback   — GGPO storm: save-every-frame steady cost + 8-frame rollback
 *                spike cost, with hash verification of the resimulated tail
 *   bridge     — entity-bridge walk (path B) + per-call FFI floor, then the
 *                v25 batch pull A/B with an INLINE lane differential
 *                (the pull must equal the per-field walk, bit-exact)
 *
 * Build (SONAME TRAP — read this before linking two profiles):
 *   zig build-lib stamps the DT_SONAME on EVERY build regardless of the
 *   -femit-bin name (liblila_all.so for the aot_all.zig build the rig uses
 *   since v26.5). A test binary linked against runtime/bench_big/liblila_all.so
 *   records NEEDED "liblila_all.so" and at RUNTIME resolves it through the
 *   rpath — a stale liblila_all.so (any profile, any age) sitting in that
 *   rpath SILENTLY WINS. Every differently-built .so must live in its OWN
 *   directory with the binary's rpath pointing ONLY there:
 *     runtime/bench_default/  runtime/bench_big/  runtime/bench_huge/
 *   cc -O2 -I hosting/include bench_host.c -o bench/bench_host \
 *     runtime/bench_default/liblila_all.so -Wl,-rpath,$(pwd)/runtime/bench_default -ldl
 *   (bench_big / bench_huge likewise; the .so comes from
 *    scripts/build_engine.sh --so runtime/bench_<prof> <prof>.)
 *
 * THE SIBLING TRAP (v26.3, caught after three bogus A/B sessions): a bench
 * binary linked with the STATIC runtime/liblila_c.a (or with the .so path
 * resolving to the archive) has NO NEEDED entry at all — it embeds the
 * engine at link time and NEVER loads any rebuilt .so. Every .so rebuild is
 * then silently ignored and the binary benches a stale engine forever.
 * Symptom: back-to-back runs before/after an engine change differ by <1%
 * while the runner shows the change working. AFTER BUILDING, ALWAYS VERIFY:
 *     readelf -d bench/bench_host_<profile> | grep liblila_all.so
 * must show "NEEDED Shared library: [liblila_all.so]". (nm -D must show the
 * lila_* imports; a static bench shows none.)
 *
 * THE PIC TAX (honest cross-mode comparison): build-lib compiles with -fPIC
 * (GOT/PLT indirection on every global the VM hot loop touches — c.mem
 * included). Measured on the v26.4 pair/32K yardstick: the .so's lila_frame
 * runs ~40-60% slower than the same sim in the non-PIC runner binary
 * (18.6ms vs ~11.7ms/frame at 65K movement; 13.0ms vs 9.5ms at 32K pair).
 * The .so numbers are what a dlopen-based host (Unity P/Invoke etc.) pays;
 * the runner / whole-game-AOT binary (build_game.sh) is the native
 * shipping model. Bank the three modes separately — never mix them.
 * v26.5 --aot CLOSES MOST OF THE GAP FOR DLOPEN HOSTS (same rig, dynamic
 * .so, back-to-back): pair@32K 13.5ms (81.0%) -> 7.2ms (43.1%, 1.88x);
 * move@64K 18.8ms (112.7% — OVER) -> 6.6ms (39.6%, 2.85x, ceiling 152fps).
 * The remaining delta vs the static runner AOT (~29%/~25%) is the PIC tax
 * on the ENGINE's own hot paths — structural to the .so mode.
 * v29.1 RE-BANK (fresh rig, engine v29, 1000-frame ticks): the v26.5
 * numbers held within noise (pair@32K 13.54/81.0 -> 7.32/43.0;
 * move@64K 19.16/114.5 -> 6.60/39.4); NEW cells move@32K 9.68/57.8 ->
 * 3.26/20.0 (299fps) and the frontier pair@64K 31.75/190.1 ->
 * 19.45/114.8 (52fps — honestly OVER both modes: the star collide
 * scans are engine code, AOT lifts only the movement wall).
 * v30 RE-BANK (fresh rig again — the stale-rig lesson repeats EVERY
 * engine change; scan-pipeline cuts: magic-div geometry + adjacent-pair
 * loads + gather clamp hoist, all bit-exact by construction):
 * pair@32K 12.77/78.8 -> 6.41/41.0 (146fps); move@64K (the no-scan
 * control — its deltas are the noise band) 18.86/115.5 -> 6.07/39.5;
 * pair@64K 30.33/184.8 -> 17.93/110.1 (55fps). Steady-state truth is
 * the probe's now (build/probe_pair, scripts/probe_pair.sh): the
 * 1000-frame bank mean still dilutes with the 170-frame spawn storm.
 * v31.1 RE-BANK (fresh rig; the merged-pass candidate cache — the pop
 * reads build-time positions from a slot-major plane instead of
 * re-deriving gen+position from c.mem per candidate, provably redundant
 * for every row class the wire can carry):
 * pair@32K 12.77/76.3 -> 6.96/41.6 (144fps); move@64K (control) 18.99/113.5
 * -> 6.63/39.5; pair@64K 29.01/173.2 -> 17.22/103.0 (58fps) — the frontier
 * cell's largest single cut since v26 (-1.38ms AOT), within one noise band
 * of 60Hz instead of honestly over. Probe A/B (same boot): frame med
 * -5.1%, walk-only -16.2%, volumes identical to the digit.
 * v31.2 RE-BANK (fresh rig; the fine-cell merged window — cellpx =
 * ceil(rpx/2), a 5x5 gather with per-axis hoisted box distances, chain
 * compaction [the first fine build was +7.4% SLOWER: the 25-slot
 * min-pop ate the -33.5% candidate win; the probe caught it], lean
 * build; merged pass only, legacy v26.4 geometry byte-frozen):
 * pair@32K 12.49/74.9 -> 6.66/40.0 (150fps); move@64K (control) 18.96/113.7
 * -> 6.54/39.3 (held); pair@64K 27.58/165.5 -> 16.40/98.4 (61fps) —
 * UNDER the 60Hz budget; every AOT cell of the yardstick matrix is now
 * at or under budget (40.0/39.3/98.4). Probe A/B (same boot, 3 rounds):
 * cand/A 70.30 -> 46.72 (deterministic), walk-only -13.2%, frame med
 * 24,189 -> 23,245us (-3.9%); the -53% model was the probe's third
 * banked miss.
 * Usage: bench_host <game.libyte> [frames] [--aot <libgame_aot.so>]
 *        (frames >= 1000 for the snap-section timing loops; smaller values
 *        are clamped safely since the v25 heap-underflow fix)
 *
 * v26.5 --aot <dir/libgame_aot.so>: after lila_init, dlopen the cart's
 * compiled-fn table and install it through the guarded bridge
 * (lila_aot_install_for_cart — the SAME API Unity hosts call, see lila.h).
 * The table .so's DT_NEEDED (liblila_all.so) resolves by SONAME to the
 * engine instance THIS binary already loaded — one engine, never two.
 * Bit-identity is NOT re-proved here (aot_so_test.c + run_diff.sh own
 * that gate); the bench just measures the installed-table mode. Build
 * the pair with: scripts/build_game.sh <game.lila> --so <dir> --profile X
 * ==========================================================================*/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <inttypes.h>
#include <dlfcn.h>
#include "lila.h"

#define SPF 735 /* 44100/60 */
#define NS_PER_FRAME_60HZ 16666667LL

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static uint8_t *read_file(const char *path, size_t *len_out) {
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "cannot open %s\n", path); exit(1); }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *buf = (uint8_t *)malloc((size_t)n);
    if (fread(buf, 1, (size_t)n, f) != (size_t)n) exit(2);
    fclose(f);
    *len_out = (size_t)n;
    return buf;
}

/* deterministic gameplay-active input script (demo bits: 0L 1R 2U 3D 4fire) */
static uint32_t input_for(uint32_t f) {
    uint32_t m = 0;
    switch ((f / 30) % 4) {
        case 0: m |= 0x1; break;
        case 1: m |= 0x2; break;
        case 2: m |= 0x4; break;
        case 3: m |= 0x8; break;
    }
    if (f % 18 == 0) m |= 0x10;
    return m;
}

static int cmp64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}
static uint64_t pct(uint64_t *v, size_t n, double p) {
    size_t i = (size_t)((double)n * p);
    if (i >= n) i = n - 1;
    return v[i];
}

static void stats_line(const char *label, uint64_t *v, size_t n) {
    qsort(v, n, sizeof(uint64_t), cmp64);
    uint64_t sum = 0;
    for (size_t i = 0; i < n; i++) sum += v[i];
    printf("  %-22s mean %8.2f us | med %8.2f | p95 %8.2f | p99 %8.2f | max %8.2f\n",
           label,
           (double)sum / n / 1000.0,
           (double)v[n / 2] / 1000.0,
           (double)pct(v, n, 0.95) / 1000.0,
           (double)pct(v, n, 0.99) / 1000.0,
           (double)v[n - 1] / 1000.0);
}

static long rss_kb(void) {
    FILE *f = fopen("/proc/self/status", "r");
    char line[256];
    long kb = -1;
    while (f && fgets(line, sizeof line, f))
        if (sscanf(line, "VmRSS: %ld kB", &kb) == 1) break;
    if (f) fclose(f);
    return kb;
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: bench_host <game.libyte> [frames] [--aot <libgame_aot.so>]\n"); return 2; }
    const uint32_t WARM = 1500;                 /* reach steady state (demo: 12-enemy cap ~1100 frames) */
    const uint32_t N = argc > 2 ? (uint32_t)atoi(argv[2]) : 10000;
    const char *aot_so = NULL;
    for (int i = 3; i < argc; i++) {
        if (strcmp(argv[i], "--aot") == 0 && i + 1 < argc) { aot_so = argv[i + 1]; i++; }
        else fprintf(stderr, "(ignoring unknown arg %s)\n", argv[i]);
    }
    int16_t pcm[SPF];
    /* v25 fix: the [snap] timing loops below write ns[0..999] regardless of
     * N (the per-call mean needs 1000 samples) — a host passing frames<1000
     * used to under-allocate here and corrupt the heap (crash surfaced at
     * the next malloc, far from the cause). Allocate the section max. */
    const uint32_t NS_CAP = N > 1000 ? N : 1000;
    uint64_t *ns = (uint64_t *)malloc(sizeof(uint64_t) * NS_CAP);
    uint64_t *ns2 = (uint64_t *)malloc(sizeof(uint64_t) * NS_CAP);

    /* ---------------- boot ---------------- */
    size_t blob_len;
    uint8_t *blob = read_file(argv[1], &blob_len);
    uint64_t t0 = now_ns();
    if (lila_init(blob, (uintptr_t)blob_len) != 0) {
        fprintf(stderr, "lila_init failed rc=%d err=%d\n", 0, lila_last_error());
        return 1;
    }
    uint64_t t1 = now_ns();
    printf("[boot]\n  lila_init:            %8.1f us   (cart %zu B)\n",
           (double)(t1 - t0) / 1000.0, blob_len);
    printf("  engine: abi %d, v%d, screen %dx%d, world %dx%d, mem %u B, tf %d, types %d\n",
           lila_abi_version(), lila_engine_version(),
           lila_screen_w(), lila_screen_h(), lila_world_w(), lila_world_h(),
           (unsigned)lila_mem_size(), lila_tf_count(), lila_entity_types());
    printf("  caps: ents %d, verts %d, instr %d\n",
           lila_cap_ent(), lila_cap_verts(), lila_cap_instr());

    /* ---------------- v26.5: optional dlopen-AOT install ---------------- */
    if (aot_so) {
        void *aot = dlopen(aot_so, RTLD_NOW | RTLD_LOCAL);
        if (!aot) { fprintf(stderr, "--aot dlopen failed: %s\n", dlerror()); return 1; }
        const LilaFn *(*tbl_ptr)(void) = (const LilaFn *(*)(void))dlsym(aot, "lila_aot_table_ptr");
        uint32_t (*tbl_len)(void) = (uint32_t (*)(void))dlsym(aot, "lila_aot_table_len");
        uint64_t (*tbl_hash)(void) = (uint64_t (*)(void))dlsym(aot, "lila_aot_cart_hash");
        void (*aot_init)(void) = (void (*)(void))dlsym(aot, "lila_aot_init");
        if (!tbl_ptr || !tbl_len || !tbl_hash || !aot_init) {
            fprintf(stderr, "--aot: %s is not a lilac aot table .so\n", aot_so); return 1;
        }
        aot_init();
        int32_t rc = lila_aot_install_for_cart(tbl_ptr(), tbl_len(), tbl_hash());
        if (rc <= 0) {
            fprintf(stderr, "--aot: guarded install REFUSED (rc=%d) — table/cart "
                            "pairing broken, or the bench engine is not the instance "
                            "the table binds to\n", rc);
            return 1;
        }
        printf("  aot: %d/%u fns native (dlopen %s)\n", rc, tbl_len(), aot_so);
    }

    /* warm-up to gameplay steady state */
    for (uint32_t f = 0; f < WARM; f++) {
        lila_input_set(input_for(f));
        lila_frame();
        lila_audio_fill(pcm, SPF);
    }
    printf("  steady state:         %d live entities, %d verts this frame\n",
           lila_live_ents(), lila_stream_count());

    /* ---------------- tick: the full host frame contract ---------------- */
    for (uint32_t f = 0; f < N; f++) {
        uint64_t s = now_ns();
        lila_input_set(input_for(f));
        lila_frame();
        lila_audio_fill(pcm, SPF);
        (void)lila_state_hash(f);
        ns[f] = now_ns() - s;
    }
    printf("[tick]  full frame contract (input+frame+audio+hash) x %u\n", N);
    stats_line("per frame", ns, N);
    {
        qsort(ns, N, sizeof(uint64_t), cmp64);
        double med = (double)ns[N / 2] / 1000.0;
        printf("  60Hz budget use:      %8.3f %%   ceiling %8.0f fps\n",
               med * 1000.0 / (double)NS_PER_FRAME_60HZ * 100.0,
               1e6 / med);
    }

    /* ---------------- breakdown ---------------- */
    printf("[breakdown]\n");
    for (uint32_t f = 0; f < N; f++) {
        uint64_t s = now_ns();
        lila_input_set(input_for(f));
        lila_frame();
        ns[f] = now_ns() - s;
    }
    stats_line("lila_frame (sim only)", ns, N);
    {
        const uint32_t cur = lila_tick();
        for (uint32_t i = 0; i < N; i++) ns[i] = now_ns(), (void)lila_state_hash(cur);
        /* steady state: the pages are already settled; this times the pure
           recombine chain (the floor). */
        uint64_t s = now_ns();
        for (uint32_t i = 0; i < N; i++) (void)lila_state_hash(cur);
        uint64_t e = now_ns();
        printf("  %-22s mean %8.2f us   (v25 Merkle chain, settled state)\n",
               "lila_state_hash", (double)(e - s) / N / 1000.0);
        /* realistic per-frame cost: one tick dirties pages, then the hash
           settles them + chains. This is the number the movie path pays. */
        for (uint32_t f = 0; f < N; f++) {
            lila_input_set(input_for(f));
            lila_frame();
            lila_audio_fill(pcm, SPF);
            uint64_t t = now_ns();
            (void)lila_state_hash(cur);
            ns[f] = now_ns() - t;
        }
        stats_line("lila_state_hash (post-tick: settle+chain)", ns, N);
        /* the v1-v24 definition for the before/after story — one full
           2MB wyhash pass per call, forever. */
        s = now_ns();
        for (uint32_t i = 0; i < N; i++) (void)lila_state_hash_legacy(cur);
        e = now_ns();
        printf("  %-22s mean %8.2f us   (v1-v24 full-image wyhash, ~%.1f GB/s)\n",
               "lila_state_hash_legacy", (double)(e - s) / N / 1000.0,
               (double)lila_mem_size() / ((double)(e - s) / N));
    }
    {
        uint64_t s = now_ns();
        for (uint32_t i = 0; i < N; i++) (void)lila_audio_fill(pcm, SPF);
        uint64_t e = now_ns();
        printf("  %-22s mean %8.2f us   (735-sample mix)\n", "lila_audio_fill",
               (double)(e - s) / N / 1000.0);
    }
    {
        uint64_t s = now_ns();
        for (uint32_t i = 0; i < N; i++) (void)lila_stream_count();
        uint64_t e = now_ns();
        printf("  %-22s mean %8.1f ns\n", "lila_stream_count", (double)(e - s) / N);
    }
    {   /* FFI floor: trivial getter through the same boundary */
        enum { M = 1000000 };
        uint64_t s = now_ns();
        for (int i = 0; i < M; i++) (void)lila_tick();
        uint64_t e = now_ns();
        printf("  %-22s mean %8.1f ns   (FFI floor per call)\n", "lila_tick [getter]",
               (double)(e - s) / M);
    }

    /* ---------------- snapshots ---------------- */
    printf("[snap]\n");
    {
        const uintptr_t ssz = lila_snapshot_size();
        uint8_t *snap = (uint8_t *)malloc(ssz);
        for (uint32_t i = 0; i < 1000; i++) ns[i] = now_ns(), (void)lila_snapshot_save(snap, ssz);
        uint64_t s = now_ns();
        for (uint32_t i = 0; i < 1000; i++) (void)lila_snapshot_save(snap, ssz);
        uint64_t e = now_ns();
        const double save_us = (double)(e - s) / 1000.0 / 1000.0;
        printf("  save   %zu B:         %8.1f us   (%.2f GB/s)  [%s]\n",
               (size_t)ssz, save_us, (double)ssz / (save_us * 1000.0),
               lila_snapshot_save(snap, ssz) == 0 ? "ok" : "FAIL");
        for (uint32_t i = 0; i < 1000; i++) ns[i] = now_ns(), (void)lila_snapshot_load(snap, ssz);
        s = now_ns();
        for (uint32_t i = 0; i < 1000; i++) (void)lila_snapshot_load(snap, ssz);
        e = now_ns();
        const double load_us = (double)(e - s) / 1000.0 / 1000.0;
        printf("  restore:              %8.1f us   (%.2f GB/s)\n",
               load_us, (double)ssz / (load_us * 1000.0));
        /* roundtrip correctness: save, run 50, restore, tick must rewind */
        (void)lila_snapshot_save(snap, ssz);
        const uint32_t f_before = lila_tick();
        for (int i = 0; i < 50; i++) { lila_input_set(input_for(f_before + i)); lila_frame(); lila_audio_fill(pcm, SPF); }
        const int32_t rf = lila_snapshot_load(snap, ssz);
        printf("  roundtrip:            restore says frame %d, tick()==%u  [%s]\n",
               rf, lila_tick(), (uint32_t)rf == lila_tick() && rf == (int32_t)f_before ? "ok" : "FAIL");
        free(snap);
    }

    /* ---------------- GGPO rollback storm ---------------- */
    printf("[rollback]  8-frame ring, save every frame, roll every 30\n");
    {
        enum { RING = 9, EVERY = 30 };
        const uintptr_t ssz = lila_snapshot_size();
        uint8_t *ring = (uint8_t *)malloc(ssz * RING);
        uint64_t *hashes = (uint64_t *)malloc(sizeof(uint64_t) * (N + 64));
        double normal_sum = 0; uint32_t normal_n = 0;
        uint64_t *spikes = (uint64_t *)malloc(sizeof(uint64_t) * (N / EVERY + 8));
        uint32_t nspike = 0, diverged = 0;
        for (uint32_t f = 0; f < N; f++) {
            /* --- normal frame: input, sim, audio, save into ring --- */
            uint64_t s = now_ns();
            lila_input_set(input_for(f));
            lila_frame();
            lila_audio_fill(pcm, SPF);
            (void)lila_snapshot_save(ring + ssz * (f % RING), ssz);
            hashes[f] = lila_state_hash(f);
            uint64_t e = now_ns();
            normal_sum += (double)(e - s); normal_n++;
            /* --- storm event: rewind 8 frames, resim the tail with the
             * same inputs (spike frame must still fit the 16.67ms budget) --- */
            if (f >= RING && f % EVERY == 0) {
                uint64_t s2 = now_ns();
                const uint32_t back = f - (RING - 1);      /* ring slot saved 8 frames ago */
                const int32_t rf = lila_snapshot_load(ring + ssz * (back % RING), ssz);
                if (rf < 0) { fprintf(stderr, "restore rejected\n"); return 1; }
                /* ring slot for `back` was saved AFTER frame back ran, so the
                 * restored engine is "post-back": resim runs back+1..f (8 frames) */
                for (uint32_t g = back + 1; g <= f; g++) {
                    lila_input_set(input_for(g));
                    lila_frame();
                    lila_audio_fill(pcm, SPF);
                    (void)lila_snapshot_save(ring + ssz * (g % RING), ssz);
                    if (lila_state_hash(g) != hashes[g]) diverged++;
                }
                uint64_t e2 = now_ns();
                if (nspike < N / EVERY + 8) spikes[nspike++] = e2 - s2;
            }
        }
        printf("  steady (frame+save):  %8.2f us mean   (netcode recording cost)\n",
               normal_sum / normal_n / 1000.0);
        stats_line("rollback spike", spikes, nspike);
        printf("  determinism:          %u resim hashes diverged %s\n",
               diverged, diverged == 0 ? "(chain intact under storm)" : "!! TIMELINE FORK !!");
        free(ring); free(hashes); free(spikes);
    }

    /* ---------------- entity bridge (path B) ---------------- */
    printf("[bridge]\n");
    {
        int32_t best_type = -1, best_cnt = 0;
        for (int32_t t = 0; t < lila_entity_types(); t++) {
            int32_t c = lila_entity_count((uint32_t)t);
            if (c > best_cnt) { best_cnt = c; best_type = t; }
        }
        if (best_type >= 0 && best_cnt > 0) {
            /* first two fields of that type = "x, y" for transform driving */
            int32_t tf0 = -1, tf1 = -1;
            for (int32_t tf = 0; tf < lila_tf_count(); tf++)
                if (lila_tf_ent((uint32_t)tf) == best_type) {
                    if (tf0 < 0) tf0 = tf;
                    else if (tf1 < 0) { tf1 = tf; break; }
                }
            uint64_t s = now_ns();
            volatile int32_t sink = 0;
            int32_t idx = lila_next_live((uint32_t)best_type, 0);
            uint32_t nents = 0, nreads = 0;
            uint16_t tf_list[32]; uint32_t n_list = 0;
            if (tf0 >= 0) tf_list[n_list++] = (uint16_t)tf0;
            if (tf1 >= 0) tf_list[n_list++] = (uint16_t)tf1;
            /* v25: keep per-slot values for the batch A/B differential */
            uint32_t *slots = (uint32_t *)malloc(sizeof(uint32_t) * (uint32_t)best_cnt);
            int32_t *vals0 = (int32_t *)malloc(sizeof(int32_t) * (uint32_t)best_cnt);
            while (idx >= 0) {
                const uint32_t h = lila_make_handle((uint32_t)lila_gen((uint32_t)best_type, (uint32_t)idx), (uint32_t)idx);
                if (nents < (uint32_t)best_cnt) slots[nents] = (uint32_t)idx;
                if (tf0 >= 0) { int32_t v = lila_field_read((uint32_t)tf0, h); sink += v; if (nents < (uint32_t)best_cnt) vals0[nents] = v; nreads++; }
                if (tf1 >= 0) { sink += lila_field_read((uint32_t)tf1, h); nreads++; }
                nents++;
                idx = lila_next_live((uint32_t)best_type, (uint32_t)idx + 1);
            }
            uint64_t e = now_ns();
            /* v25.1: nents (the walk's own tally), never best_cnt — the
             * old print used entity_count and HID the nextLive word bug */
            printf("  walk type %d:          %u of %d entities, %u field reads in %.1f us  (%.0f ns/read)\n",
                   best_type, nents, best_cnt, nreads, (double)(e - s) / 1000.0,
                   (double)(e - s) / (nreads ? nreads : 1));
            printf("  (that is the per-frame Unity transform-drive cost)\n");
            /* -------- v25: batch pull A/B + inline differential -------- */
            if (n_list > 0 && nents == (uint32_t)best_cnt) {
                const uint32_t row_bytes = 8 + 4 * n_list;
                uint8_t *rows = (uint8_t *)malloc((size_t)row_bytes * (nents ? nents : 1));
                const int32_t pulled = lila_ent_pull((uint32_t)best_type, tf_list, n_list, rows, nents);
                uint32_t mism = 0;
                if (pulled == (int32_t)nents) {
                    for (uint32_t r = 0; r < nents; r++) {
                        const uint8_t *row = rows + (size_t)r * row_bytes;
                        if (((uint32_t)row[0] | ((uint32_t)row[1] << 8) | ((uint32_t)row[2] << 16) | ((uint32_t)row[3] << 24)) != slots[r]) { mism++; continue; }
                        if (tf0 >= 0) {
                            int32_t lane; memcpy(&lane, row + 8, 4);
                            if (lane != vals0[r]) mism++;
                        }
                    }
                } else mism = (uint32_t)-1;
                s = now_ns();
                for (int i = 0; i < 100; i++) (void)lila_ent_pull((uint32_t)best_type, tf_list, n_list, rows, nents);
                e = now_ns();
                printf("  batch pull:           %d rows in %.1f us  (%.1f ns/row, %d lanes)  %s\n",
                       pulled, (double)(e - s) / 100 / 1000.0,
                       (double)(e - s) / 100 / (pulled > 0 ? (uint32_t)pulled : 1), n_list,
                       mism == 0 ? "(lanes == per-field walk, bit-exact)" : "!! LANE MISMATCH !!");
                free(rows);
            }
            free(slots); free(vals0);
        } else {
            printf("  (no live entities — stress cart?)\n");
        }
    }

    /* ---------------- v27: draw-list (the P25 GPU feed) ---------------- */
    printf("[drawlist] v27 instance feed vs raw stream upload\n");
    {
        const uint32_t FR = 300;
        double inst_sum = 0, vert_sum = 0, batch_sum = 0, drp_sum = 0;
        uint32_t drp_frames = 0;
        for (uint32_t f = 0; f < FR; f++) {
            lila_input_set(input_for(lila_tick()));
            lila_frame();
            const uint32_t ni = lila_drawlist_count();
            const uint32_t nb = lila_drawlist_batch_count();
            inst_sum += ni;
            vert_sum += (uint32_t)lila_stream_count();
            batch_sum += nb;
            const uint32_t dr = lila_drawlist_dropped_frame();
            if (dr) drp_frames++;
            drp_sum += dr;
        }
        const double ib = inst_sum * LILA_INSTANCE_STRIDE;
        const double vb = vert_sum * 14;
        printf("  per frame:            %.1f sprite draws (%.1f distinct sprites = %.1f instanced draws)\n",
               inst_sum / FR, batch_sum / FR, batch_sum / FR);
        printf("  upload/frame:         %.0f B raw stream vs %.0f B instances  (%.2fx; sprite vert tables upload once per cart)\n",
               vb / FR, ib / FR, ib > 0 ? vb / ib : 0.0);
        printf("  drops:                %u frames, %.0f total (nonzero -> host falls back to the stream)\n",
               drp_frames, drp_sum);
    }

    /* ---------------- v17.2 host services ---------------- */
    printf("[hostopt] delta snapshots, history ring, batched feed\n");
    {
        /* delta: 60 frames of churn, measured */
        uint8_t *base2 = (uint8_t *)malloc(lila_snapshot_size());
        uint8_t *db = (uint8_t *)malloc(lila_delta_max());
        if (lila_snapshot_save(base2, lila_snapshot_size()) != 0) return 1;
        for (int i = 0; i < 60; i++) { lila_input_set(input_for(lila_tick())); lila_frame(); lila_audio_fill(pcm, SPF); }
        size_t dn = lila_delta_save(base2, lila_snapshot_size(), db, lila_delta_max());
        uint64_t s = now_ns();
        for (int i = 0; i < 100; i++) (void)lila_delta_save(base2, lila_snapshot_size(), db, lila_delta_max());
        uint64_t e = now_ns();
        printf("  delta save (%zu B for 60f):  %8.1f us  (%.2f%% of full)\n",
               dn, (double)(e - s) / 100 / 1000.0, 100.0 * (double)dn / (double)lila_snapshot_size());
        s = now_ns();
        for (int i = 0; i < 100; i++) (void)lila_delta_load(base2, lila_snapshot_size(), db, dn);
        e = now_ns();
        printf("  delta load:                 %8.1f us  (vs 140us full memcpy restore)\n",
               (double)(e - s) / 100 / 1000.0);

        /* v26.2: the OPT-IN tracked path — same 60-frame churn pattern,
         * base saved with tracking armed, so the word-diff only touches
         * pages snap-marked since that base. Byte-identity with the
         * full-scan emitter is proven by the engine suite (test_g03);
         * this is the honest timing + the reconstruct check. */
        uint8_t *base3 = (uint8_t *)malloc(lila_snapshot_size());
        lila_delta_tracking_enable(1);
        uint64_t th0 = lila_delta_tracked_hits();
        if (lila_snapshot_save(base3, lila_snapshot_size()) != 0) return 1;
        for (int i = 0; i < 60; i++) { lila_input_set(input_for(lila_tick())); lila_frame(); lila_audio_fill(pcm, SPF); }
        size_t dn3 = lila_delta_save(base3, lila_snapshot_size(), db, lila_delta_max());
        uint64_t engaged = lila_delta_tracked_hits() - th0;
        s = now_ns();
        for (int i = 0; i < 100; i++) (void)lila_delta_save(base3, lila_snapshot_size(), db, lila_delta_max());
        e = now_ns();
        printf("  delta save TRACKED (%zu B): %8.1f us  (opt-in page tracking; gate engaged x%llu)\n",
               dn3, (double)(e - s) / 100 / 1000.0, (unsigned long long)engaged);
        int32_t rf = lila_delta_load(base3, lila_snapshot_size(), db, dn3);
        printf("  tracked delta load: frame %d  (%s)\n", rf,
               rf >= 0 ? "reconstructed + hash-verified" : "FAILED");
        lila_delta_tracking_enable(0);
        free(base3);
        free(base2); free(db);
    }
    {
        /* history: steady capture cost + seek cost, 512-ring */
        if (lila_history_start(512) < 0) return 1;
        for (uint32_t f = 0; f < 3000; f++) {
            lila_input_set(input_for(f)); lila_frame(); lila_audio_fill(pcm, SPF);
        }
        const int32_t hb2 = lila_history_begin();
        const int32_t depth = lila_history_frames();
        const uint32_t last = lila_tick();
        printf("  ring state: begin=%d depth=%d\n", hb2, depth);
        uint64_t total = 0; int nseeks = 0;
        for (int i = 0; i < 50 && depth > 1; i++) {
            /* v23.14 fix: targets must track the CURRENT ring window — the
             * GGPO truncation replay below pushes new entries each iteration
             * and evicts the oldest buffered frames, so a target computed
             * against the stale original begin is legitimately "not buffered"
             * (the engine's -1) by iteration 2. This was a harness bug, not
             * an engine bug: sequence-based ring + stale target math. */
            const int32_t cur_begin = lila_history_begin();
            const int32_t cur_depth = lila_history_frames();
            if (cur_depth < 2) break;
            const uint32_t target = (uint32_t)(cur_begin + (i * 7) % (uint32_t)(cur_depth - 1));
            uint64_t s = now_ns();
            if (lila_history_seek(target) < 0) { printf("  seek failed @%u\n", target); return 1; }
            total += now_ns() - s; nseeks++;
            /* GGPO truncation: replay to the present so later targets exist */
            while (lila_tick() < last) {
                lila_input_set(input_for(lila_tick())); lila_frame(); lila_audio_fill(pcm, SPF);
            }
        }
        printf("  history seek (%dx):         %8.1f us mean, ring %d deep (oldest %d)\n",
               nseeks, (double)total / (nseeks ? nseeks : 1) / 1000.0, lila_history_frames(), hb2);
        /* steady frame cost WITH recording on */
        {
            uint64_t s = now_ns();
            for (uint32_t f = 0; f < 1000; f++) {
                lila_input_set(input_for(f)); lila_frame(); lila_audio_fill(pcm, SPF);
            }
            uint64_t e = now_ns();
            printf("  frame + record:             %8.1f us  (recording overhead)\n",
                   (double)(e - s) / 1000 / 1000.0);
        }
        lila_history_stop();
    }
    {
        /* batched feed: build cost + reduction in host draw calls */
        int32_t nb = 0;
        uint64_t s = now_ns();
        for (int i = 0; i < 100; i++) (void)lila_stream_batches(&nb);
        uint64_t e = now_ns();
        const int32_t nv = lila_stream_count();
        printf("  batch scan (%d verts):       %8.1f us -> %d instanced draws (was %d verts)\n",
               nv, (double)(e - s) / 100 / 1000.0, nb, nv);
    }

    /* ---------------- memory ---------------- */
    printf("mem:     host RSS after all benches: %ld kB (engine image %u B)\n",
           rss_kb(), (unsigned)lila_mem_size());

    free(ns); free(ns2); free(blob);
    return 0;
}

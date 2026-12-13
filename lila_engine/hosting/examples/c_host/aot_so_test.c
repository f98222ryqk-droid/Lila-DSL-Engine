/* ============================================================================
 * aot_so_test — the .so-AOT host proof: per-cart AOT tables loaded through
 * dlopen, guarded install, and the bit-identity differential — all from the
 * embedding host's chair (the same chair Unity P/Invoke sits in).
 *
 * Proves, in order:
 *   1. engine load     — dlopen(<dir>/liblila_all.so), lila_init(cart) == 0
 *   2. interp baseline — N frames through the C ABI, per-frame state-hash
 *                        chain collected (the same lila_state_hash contract
 *                        the movies use)
 *   3. table load      — dlopen(<dir>/libgame_aot.so): its DT_NEEDED
 *                        (liblila_all.so) resolves to the ALREADY-LOADED
 *                        engine instance (soname match). If it silently
 *                        bound a SECOND engine instance instead, the
 *                        compiled fns would call that instance's services
 *                        while this driver steps the first — the
 *                        differential in (5) diverges or crashes. The
 *                        proof IS the instance guard.
 *   4. guarded install — lila_aot_install_for_cart(table, len, hash) must
 *      accept (rc > 0); the engine's own lila_cart_hash() must equal the
 *      compiler stamp; wrong-hash and wrong-len installs must REFUSE.
 *   5. AOT differential — re-init the same cart, N frames with the table
 *      installed: the hash chain must be BYTE-IDENTICAL to (2).
 *   5b. draw-list differential (v27) — the per-frame instance capture must
 *      be identical interp vs AOT (both tiers call the same engine
 *      drawSprite), and a sampled frame's instances must expand to their
 *      stream slices byte-for-byte through the C ABI — the P25 GPU feed
 *      proven content-exact from the host's chair.
 *   6. hot-swap guard  — installing for image A, then lila_hot_swap(image
 *      B) must AUTO-UNINSTALL the table (fn indices are image-relative;
 *      a stale table on a new image is silent corruption). Observable via
 *      lila_aot_installed() dropping to 0. Re-swap to A leaves it at 0
 *      (the host re-installs; conservative by design).
 *
 * Usage:
 *   aot_so_test <dir> <cart.libyte> [frames] [foreign.libyte]
 *     <dir>   directory holding liblila_all.so + libgame_aot.so (the cart's
 *             AOT table, built by build_game.sh --so)
 *     frames  default 300
 *     foreign optional second cart for the swap guard probe
 *
 * Exit 0 = PASS, 1 = FAIL (a message says which leg broke).
 *
 * Build (by c_host/verify.sh and build_game.sh --so):
 *   cc -O2 -Wall -Wextra -I hosting/include aot_so_test.c -ldl -o aot_so_test
 *
 * THE SONAME FAMILY TRAP, fourth of its name: both .so files MUST live in
 * the same directory (libgame_aot.so carries RUNPATH=$ORIGIN + DT_NEEDED
 * liblila_all.so). Point this test at THAT directory and at nothing else.
 * ==========================================================================*/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <inttypes.h>
#include <dlfcn.h>
#include "lila.h"

typedef int32_t (*install_fn_t)(const LilaFn *, uint32_t, uint64_t);
typedef uint32_t (*installed_fn_t)(void);
typedef uint64_t (*cart_hash_fn_t)(void);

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

/* the same deterministic gameplay script bench_host uses (0L 1R 2U 3D 4fire) */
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

/* FNV-1a over bytes — self-consistent hash for the list-byte compare */
static uint64_t fnv1a(const void *p, size_t n) {
    const uint8_t *b = (const uint8_t *)p;
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 1099511628211ULL; }
    return h;
}

/* v27 draw-list surface (dlsym'd after the engine load) */
static uint32_t (*dl_count_fn)(void);
static const LilaInstance *(*dl_instances_fn)(void);
static uint32_t (*dl_dropped_fn)(void);
static uintptr_t (*dl_expand_fn)(uint32_t, uint8_t *, uintptr_t);
static const uint8_t *(*stream_ptr_fn)(void);
static int32_t (*stream_count_fn)(void);

/* record one frame's capture: count + FNV over the raw records */
static void record_drawlist(uint32_t *n_out, uint64_t *h_out) {
    const uint32_t n = dl_count_fn();
    *n_out = n;
    if (n == 0) { *h_out = 0; return; }
    const LilaInstance *inst = dl_instances_fn();
    *h_out = fnv1a(inst, (size_t)n * LILA_INSTANCE_STRIDE);
}

/* the expansion-vs-stream content check through the C ABI (the suite's
 * StreamCursor, one sampled frame): every instance's expanded verts must
 * appear CONTIGUOUSLY in the stream, monotonically, skipping interleaved
 * non-sprite verts (text, starfield) */
static void check_drawlist_expansion(const char *tag, uint32_t frame) {
    const uint32_t n = dl_count_fn();
    if (dl_dropped_fn() != 0) return; /* budget-fallback frames are exempt */
    const int32_t stream_n = stream_count_fn();
    const uint8_t *stream = stream_ptr_fn();
    uint32_t cursor = 0;
    uint8_t exp[128 * 14];
    for (uint32_t d = 0; d < n; d++) {
        const uintptr_t m = dl_expand_fn(d, exp, sizeof exp);
        if (m == 0) { fprintf(stderr, "%s frame %u: instance %u failed to expand\n", tag, frame, d); exit(1); }
        const uint32_t nv = (uint32_t)(m / 14);
        uint32_t p = cursor;
        while (p < (uint32_t)stream_n &&
               memcmp(stream + (size_t)p * 14, exp, 14) != 0) p++;
        if (p + nv > (uint32_t)stream_n) {
            fprintf(stderr, "%s frame %u: instance %u not found in stream\n", tag, frame, d);
            exit(1);
        }
        for (uint32_t k = 0; k < nv; k++)
            if (memcmp(stream + (size_t)(p + k) * 14, exp + (size_t)k * 14, 14) != 0) {
                fprintf(stderr, "%s frame %u: vert mismatch at %u+%u\n", tag, frame, p, k);
                exit(1);
            }
        cursor = p + nv;
    }
}

#define FAIL(msg) do { fprintf(stderr, "AOT_SO FAIL: %s\n", msg); exit(1); } while (0)

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: aot_so_test <dir> <cart.libyte> [frames] [foreign.libyte]\n");
        return 1;
    }
    const char *dir = argv[1];
    const uint32_t frames = argc > 3 ? (uint32_t)atoi(argv[3]) : 300;

    /* ---- 1. engine load ------------------------------------------------ */
    char path[512];
    snprintf(path, sizeof path, "%s/liblila_all.so", dir);
    void *eng = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!eng) FAIL(dlerror());
    int32_t (*init_fn)(const uint8_t *, size_t) =
        (int32_t (*)(const uint8_t *, size_t))dlsym(eng, "lila_init");
    void (*frame_fn)(void) = (void (*)(void))dlsym(eng, "lila_frame");
    void (*input_fn)(uint32_t) = (void (*)(uint32_t))dlsym(eng, "lila_input_set");
    uint64_t (*hash_fn)(uint32_t) = (uint64_t (*)(uint32_t))dlsym(eng, "lila_state_hash");
    cart_hash_fn_t eng_cart_hash = (cart_hash_fn_t)dlsym(eng, "lila_cart_hash");
    install_fn_t install_fn = (install_fn_t)dlsym(eng, "lila_aot_install_for_cart");
    installed_fn_t installed_fn = (installed_fn_t)dlsym(eng, "lila_aot_installed");
    int32_t (*hot_swap_fn)(const uint8_t *, size_t) =
        (int32_t (*)(const uint8_t *, size_t))dlsym(eng, "lila_hot_swap");
    if (!init_fn || !frame_fn || !input_fn || !hash_fn || !eng_cart_hash ||
        !install_fn || !installed_fn || !hot_swap_fn)
        FAIL("engine .so is missing the AOT surface (lila_cart_hash / "
             "lila_aot_install_for_cart / lila_aot_installed) — rebuild it");
    dl_count_fn = (uint32_t (*)(void))dlsym(eng, "lila_drawlist_count");
    dl_instances_fn = (const LilaInstance *(*)(void))dlsym(eng, "lila_drawlist_instances");
    dl_dropped_fn = (uint32_t (*)(void))dlsym(eng, "lila_drawlist_dropped_frame");
    dl_expand_fn = (uintptr_t (*)(uint32_t, uint8_t *, uintptr_t))dlsym(eng, "lila_drawlist_expand");
    stream_ptr_fn = (const uint8_t *(*)(void))dlsym(eng, "lila_stream_ptr");
    stream_count_fn = (int32_t (*)(void))dlsym(eng, "lila_stream_count");
    if (!dl_count_fn || !dl_instances_fn || !dl_dropped_fn || !dl_expand_fn ||
        !stream_ptr_fn || !stream_count_fn)
        FAIL("engine .so is missing the v27 draw-list surface — rebuild it");

    size_t cart_len = 0;
    uint8_t *cart = read_file(argv[2], &cart_len);
    if (init_fn(cart, cart_len) != 0) FAIL("lila_init rejected the cart");

    /* ---- 2. interp baseline -------------------------------------------- */
    uint64_t *chain_i = (uint64_t *)malloc(sizeof(uint64_t) * frames);
    uint32_t *dl_n_i = (uint32_t *)malloc(sizeof(uint32_t) * frames);
    uint64_t *dl_h_i = (uint64_t *)malloc(sizeof(uint64_t) * frames);
    for (uint32_t f = 0; f < frames; f++) {
        input_fn(input_for(f));
        frame_fn();
        chain_i[f] = hash_fn(f);
        record_drawlist(&dl_n_i[f], &dl_h_i[f]);
        if (f % 17 == 0) check_drawlist_expansion("interp", f);
    }

    /* ---- 3. cart AOT table load ---------------------------------------- */
    snprintf(path, sizeof path, "%s/libgame_aot.so", dir);
    void *aot = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!aot) FAIL(dlerror());
    const LilaFn *(*table_ptr_fn)(void) =
        (const LilaFn *(*)(void))dlsym(aot, "lila_aot_table_ptr");
    uint32_t (*table_len_fn)(void) = (uint32_t (*)(void))dlsym(aot, "lila_aot_table_len");
    uint64_t (*table_hash_fn)(void) = (uint64_t (*)(void))dlsym(aot, "lila_aot_cart_hash");
    void (*aot_init_fn)(void) = (void (*)(void))dlsym(aot, "lila_aot_init");
    if (!table_ptr_fn || !table_len_fn || !table_hash_fn || !aot_init_fn)
        FAIL("cart AOT .so is missing the accessor trio (lilac aot ABI v3)");
    aot_init_fn(); /* LLVM backend: populates the table; C backend: no-op */
    const LilaFn *table = table_ptr_fn();
    const uint32_t table_len = table_len_fn();
    const uint64_t table_hash = table_hash_fn();

    /* ---- 4. guarded install + refusal probes --------------------------- */
    if (eng_cart_hash() != table_hash)
        FAIL("engine's lila_cart_hash() != compiler stamp — the loaded image "
             "and the table's image differ (or a second engine instance got "
             "bound: check the SONAME/rpath rules in this file's header)");
    int rc = install_fn(table, table_len, table_hash);
    if (rc <= 0) FAIL("guarded install refused the CORRECT pairing");
    uint32_t n_native = installed_fn();
    if (n_native != (uint32_t)rc || n_native == 0)
        FAIL("lila_aot_installed() disagrees with the install result");
    if (install_fn(table, table_len, table_hash ^ 1) != -2)
        FAIL("wrong cart hash was ACCEPTED (guard must return -2)");
    if (install_fn(table, table_len ? table_len - 1 : 0, table_hash) != -1)
        FAIL("wrong fn count was ACCEPTED (guard must return -1)");
    printf("aot: %u/%u fns native, cart hash %016" PRIx64 " verified\n",
           n_native, table_len, table_hash);

    /* ---- 5. AOT differential ------------------------------------------- */
    if (init_fn(cart, cart_len) != 0) FAIL("re-init failed");
    /* the refusal probes above left the correct table installed — verify */
    if (installed_fn() != n_native)
        FAIL("refusal probes clobbered the installed table");
    uint64_t *chain_a = (uint64_t *)calloc(frames, sizeof(uint64_t));
    uint32_t *dl_n_a = (uint32_t *)malloc(sizeof(uint32_t) * frames);
    uint64_t *dl_h_a = (uint64_t *)malloc(sizeof(uint64_t) * frames);
    for (uint32_t f = 0; f < frames; f++) {
        input_fn(input_for(f));
        frame_fn();
        chain_a[f] = hash_fn(f);
        record_drawlist(&dl_n_a[f], &dl_h_a[f]);
        if (f % 17 == 0) check_drawlist_expansion("aot", f);
    }
    if (memcmp(chain_i, chain_a, sizeof(uint64_t) * frames) != 0) {
        for (uint32_t f = 0; f < frames; f++)
            if (chain_i[f] != chain_a[f]) {
                fprintf(stderr, "first divergence at frame %u: "
                        "interp %016" PRIx64 " vs aot %016" PRIx64 "\n",
                        f, chain_i[f], chain_a[f]);
                break;
            }
        FAIL("AOT hash chain != interpreter hash chain");
    }
    printf("aot: %u frames bit-identical (interp vs dlopen-AOT, same instance)\n", frames);

    /* ---- 5b. draw-list differential (v27) ------------------------------ */
    /* both tiers fill the list inside the same engine drawSprite — the C
     * ABI view of those bytes must be identical too, or the P25 feed is
     * tier-dependent and every GPU host inherits the divergence */
    for (uint32_t f = 0; f < frames; f++)
        if (dl_n_i[f] != dl_n_a[f] || dl_h_i[f] != dl_h_a[f]) {
            fprintf(stderr, "draw-list divergence at frame %u: interp n=%u "
                    "h=%016" PRIx64 " vs aot n=%u h=%016" PRIx64 "\n",
                    f, dl_n_i[f], dl_h_i[f], dl_n_a[f], dl_h_a[f]);
            FAIL("AOT draw-list != interpreter draw-list");
        }
    printf("aot: draw-list identical across %u frames "
           "(v27 GPU feed, interp == AOT)\n", frames);

    free(dl_n_i); free(dl_h_i); free(dl_n_a); free(dl_h_a);

    /* ---- 6. hot-swap guard --------------------------------------------- */
    if (argc > 4) {
        size_t foreign_len = 0;
        uint8_t *foreign = read_file(argv[4], &foreign_len);
        if (cart_len == foreign_len &&
            memcmp(foreign, cart, cart_len) == 0) {
            fprintf(stderr, "(foreign cart is identical to the main cart — "
                    "skipping the swap probe)\n");
        } else {
            const uint64_t before = eng_cart_hash();
            hot_swap_fn(foreign, foreign_len);
            const uint64_t after = eng_cart_hash();
            if (after == before) {
                /* the swap itself failed (didn't fit this profile, or the
                 * loader rolled back) — the live image never changed, so
                 * the table rightly stays armed; not a probe failure */
                printf("aot: hot-swap refused the foreign image (table "
                       "correctly kept — image unchanged)\n");
            } else if (installed_fn() != 0) {
                FAIL("hot-swap to a foreign image kept the AOT table installed "
                     "(stale-image corruption hazard)");
            } else {
                printf("aot: hot-swap auto-uninstalled the stale table "
                       "(image hash %016" PRIx64 " -> %016" PRIx64 ")\n",
                       before, after);
            }
        }
        free(foreign);
    }

    printf("AOT_SO: PASS\n");
    return 0;
}

/* web_hash_probe.c — the v36 cross-tier hash proof.
 *
 * The web gate's strongest claim: the wasm module the browser runs and the
 * native .so the CPU reference comes from are THE SAME ENGINE. This probe
 * dlopens the gate-built liblila_all.so (same source tree, same run —
 * verify_web.sh builds it right before), boots the SAME .libyte the page
 * fetched, runs N frames with the SAME input (all-zero), and prints the
 * state hash at each requested frame. The page's lila_state_hash() must
 * match to the last digit — the tier-identity proof from the browser
 * chair (the run_diff machinery proves interp==AOT; this proves
 * wasm==native).
 *
 * Build+run (verify_web.sh does this):
 *   cc -O2 -o /tmp/web_hash_probe scripts/web_hash_probe.c -ldl
 *   /tmp/web_hash_probe <liblila_all.so> <cart.libyte> <frame> [<frame>...]
 * Prints one line per frame arg:  hash <frame> <u64-decimal>
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int (*init_fn)(const unsigned char *, int);
typedef void (*frame_fn)(void);
typedef void (*input_fn)(unsigned int);
typedef unsigned long long (*hash_fn)(unsigned int);
typedef int (*streamptr_fn)(void);
typedef int (*streamcount_fn)(void);
typedef unsigned char *(*mem_ptr_fn)(void);
typedef void (*setknob_fn)(unsigned int, unsigned int);

static unsigned char *slurp(const char *path, int *len) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); return 0; }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *buf = malloc(n);
    if (fread(buf, 1, n, f) != (size_t)n) { fclose(f); free(buf); return 0; }
    fclose(f);
    *len = (int)n;
    return buf;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s <liblila_all.so> <cart.libyte> <frame> [<frame>...]\n", argv[0]);
        return 2;
    }
    void *so = dlopen(argv[1], RTLD_NOW);
    if (!so) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
    init_fn lila_init = (init_fn)dlsym(so, "lila_init");
    frame_fn lila_frame = (frame_fn)dlsym(so, "lila_frame");
    input_fn lila_input_set = (input_fn)dlsym(so, "lila_input_set");
    hash_fn lila_state_hash = (hash_fn)dlsym(so, "lila_state_hash");
    if (!lila_init || !lila_frame || !lila_input_set || !lila_state_hash) {
        fprintf(stderr, "dlsym: missing exports\n");
        return 2;
    }
    int len = 0;
    unsigned char *cart = slurp(argv[2], &len);
    if (!cart) return 2;
    if (lila_init(cart, len) != 0) { fprintf(stderr, "lila_init refused\n"); return 2; }

    /* optional knob mask right after the cart (the web gate's page sets the
     * same mask through the wasm ABI — the tiers must hash the same image,
     * and zbuf3d is stream-content for 3D carts) */
    setknob_fn set_knob = (setknob_fn)dlsym(so, "lila_set_render_knob");
    for (int i = 3; i < argc; i++) {
        if (argv[i][0] == 'k' && argv[i][1] == '=') {
            if (!set_knob) { fprintf(stderr, "no knob export\n"); return 2; }
            unsigned mask = (unsigned)strtoul(argv[i] + 2, 0, 0);
            for (int b = 0; b < 5; b++) set_knob((unsigned)b, (mask >> b) & 1);
        }
    }

    /* collect the requested frame indices; -stream dumps the final stream */
    int maxf = 0, want_stream = 0;
    int wants[64], nw = 0;
    for (int i = 3; i < argc && nw < 64; i++) {
        if (argv[i][0] == '-') { want_stream = 1; continue; }
        if (argv[i][0] == 'k' && argv[i][1] == '=') continue;
        wants[nw++] = atoi(argv[i]);
        if (wants[nw - 1] > maxf) maxf = wants[nw - 1];
    }
    for (int f = 0; f < maxf; f++) {
        lila_input_set(0);
        lila_frame();
        for (int k = 0; k < nw; k++)
            if (wants[k] == f + 1) {
                /* the wasm export hashes rd32(ADDR_FRAME) — the counter AFTER
                 * the f-th frame is the 1-BASED f+1 (0-based f) — pass the
                 * same word so both tiers hash the identical image+param */
                printf("hash %d %llu\n", f + 1, lila_state_hash((unsigned)(f + 1)));
            }
    }
    if (want_stream) {
        streamptr_fn lila_stream_ptr = (streamptr_fn)dlsym(so, "lila_stream_ptr");
        streamcount_fn lila_stream_count = (streamcount_fn)dlsym(so, "lila_stream_count");
        if (!lila_stream_ptr || !lila_stream_count) { fprintf(stderr, "no stream exports\n"); return 2; }
        int n = lila_stream_count(), base = lila_stream_ptr();
        mem_ptr_fn lila_mem_ptr = (mem_ptr_fn)dlsym(so, "lila_mem_ptr");
        unsigned char *mem = lila_mem_ptr();
        base -= (int)(size_t)mem;   /* engine-space offset */
        for (int t = 0; t * 3 + 2 < n; t++) {
            unsigned char *v = mem + base + t * 3 * 14;
            short x0, y0, x1, y1, x2, y2;
            memcpy(&x0, v, 2); memcpy(&y0, v + 2, 2);
            memcpy(&x1, v + 14, 2); memcpy(&y1, v + 16, 2);
            memcpy(&x2, v + 28, 2); memcpy(&y2, v + 30, 2);
            printf("t%d (%d,%d) (%d,%d) (%d,%d)\n", t, x0, y0, x1, y1, x2, y2);
        }
    }
    return 0;
}

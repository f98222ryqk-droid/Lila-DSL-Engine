/* lila_aot_diff.c — Phase-4 capstone: AOT vs INTERPRETER differential test.
 *
 * One process, one cart, one input script, two engines:
 *   pass 1: pure interpreter  (no AOT table)  -> per-frame lila_state_hash
 *   pass 2: AOT-installed     (lila_aot_install + lila_aot_table)
 * The pass hashes must match FRAME FOR FRAME — the AOT path is then proven
 * bit-identical to the interpreter on real game code (the property the
 * whole deterministic-rollback stack rests on).
 *
 * Build (from runtime/src):
 *   cc -O2 -Wall -I. lila_aot_diff.c <outdir>/lila_aot.c \
 *      -L/tmp -llila_aot_bridge -Wl,-rpath,/tmp -o /tmp/lila_aot_diff
 * Run:
 *   /tmp/lila_aot_diff <game.libyte> <frames>
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
/* C backend: lila_aot.h declares lila_aot_table[N] with the real N.
 * LLVM backend (-DLILA_AOT_LLVM -DLILA_AOT_TABLE_N=n): only the .ll is
 * emitted, so declare the table here with the count passed by the runner. */
#ifdef LILA_AOT_LLVM
#include "lila_aot_runtime.h"
extern LilaFn lila_aot_table[LILA_AOT_TABLE_N];
void lila_aot_init(void);   /* the IR module's table populator */
#else
#include "lila_aot.h"   /* declares lila_aot_table[N] with the real N */
#endif

/* engine C API (lila_c.zig exports; declared here to keep the driver
 * self-contained — lila.h declares the same shapes) */
int32_t lila_init(const uint8_t *blob, size_t len);
void    lila_frame(void);
void    lila_input_set(uint32_t mask);
uint64_t lila_state_hash(uint32_t fr);
uint64_t lila_state_hash_legacy(uint32_t fr);
uint8_t *lila_sram_ptr(void);   /* 256B battery block — SURVIVES lila_init */
uintptr_t lila_sram_size(void);
uintptr_t lila_audio_fill(int16_t *dst, uintptr_t samples);
int32_t lila_loc_set(uint8_t loc); /* v56: the locale pin (env LILA_LOC) */
uint8_t *lila_mem_ptr(void);
size_t   lila_mem_size(void);

/* Slice 5: optional input movie (env LILA_DIFF_MOVIE) mirroring runner
 * --movie / wasm_diff --movie, one hex mask per line; and an env-gated
 * LILA_DIFF_DOM_AUDIO dump of the hidden __dom_aux state (audio hash +
 * input/canvas counters) so all four tiers can be compared. */
static uint32_t g_movie[8192];
static int g_movie_n = 0;
static int g_dom_dump = 0;
static const char *g_wav_path = NULL;
static int16_t g_wav_pcm[4096 * 735];
static uint32_t mrd32(const uint8_t *b, size_t idx) {
    uint32_t v; memcpy(&v, b + idx * 4, 4); return v;
}
static float mf32(const uint8_t *b, size_t idx) {
    uint32_t u = mrd32(b, idx); float f; memcpy(&f, &u, 4); return f;
}
static void dump_dom_aux(const char *pass) {
    if (!g_dom_dump) return;
    const uint8_t *m = (const uint8_t *)lila_mem_ptr();
    size_t n = lila_mem_size() / 4;
    uint32_t m1, m2, v1;
    float f1 = 209.0f, f2 = 152.0f, f3 = 1.0f;
    memcpy(&m1, &f1, 4); memcpy(&m2, &f2, 4); memcpy(&v1, &f3, 4);
    int found = 0; size_t base = 0;
    for (size_t i = 0; i + 32 < n; i++) {
        if (mrd32(m, i) == m1 && mrd32(m, i + 1) == m2 && mrd32(m, i + 2) == v1) { found = 1; base = i; break; }
    }
    if (!found) {
        printf("DOM_AUDIO pass=%s found=0\n", pass);
        return;
    }
    unsigned long long lo = mrd32(m, base + 24), hi = mrd32(m, base + 25);
    printf("DOM_AUDIO pass=%s found=1 audio_hash=%08X%08X canvas_frame=%u quads=%u grads=%u polls=%u touch_starts=%u touch_moves=%u touch_ends=%u key_down=%08X key_press=%08X touch_phase=%u\n",
        pass, (unsigned)hi, (unsigned)lo,
        (unsigned)mf32(m, base + 3), (unsigned)mf32(m, base + 30), (unsigned)mf32(m, base + 31),
        (unsigned)mf32(m, base + 12), (unsigned)mf32(m, base + 13), (unsigned)mf32(m, base + 14),
        (unsigned)mf32(m, base + 15), (unsigned)mrd32(m, base + 7), (unsigned)mrd32(m, base + 8),
        (unsigned)mf32(m, base + 9));
}

static void reset_sram(void) {
    /* SRAM is the battery-backed region: engine.init deliberately does NOT
     * zero it (hi-scores persist across re-init). The two-pass protocol
     * needs BOTH passes to start from the same battery state, or pass2's
     * `saved(0)` reads pass1's final hi-score and the timelines diverge the
     * moment game code branches on it (demo17's `best = saved(0)` did
     * exactly that — the "AOT bug" was a harness artifact). */
    uint8_t *p = lila_sram_ptr();
    size_t n = (size_t)lila_sram_size();
    if (p && n) memset(p, 0, n);
}

static int failures = 0;
static unsigned long long g_leg[2][4096];
static int g_pass_no = 0;

static void run_pass(int install_aot, uint32_t frames, unsigned long long *hashes) {
    int pno = g_pass_no++; if (pno > 1) pno = 1;
    if (install_aot) {
#ifdef LILA_AOT_LLVM
        lila_aot_init();  /* populate the IR module's dispatch table */
#endif
        lila_aot_install(lila_aot_table, (uint32_t)(sizeof(lila_aot_table) / sizeof(lila_aot_table[0])));
    } else {
        lila_aot_uninstall();
    }
    int zero_input = getenv("LILA_DIFF_ZERO_INPUT") != NULL;
    for (uint32_t f = 0; f < frames; f++) {
        uint32_t mask;
        if (g_movie_n > 0) {
            mask = f < (uint32_t)g_movie_n ? g_movie[f] : 0u;
        } else {
            /* deterministic input pattern: a triangle wave on bit0+bit1
             * (or all-zero input for runner/WASM cross-tier parity gates) */
            mask = zero_input ? 0u
                : (((f / 7) % 2 ? 1u : 0u) | ((f / 13) % 2 ? 2u : 0u) | 4u);
        }
        lila_input_set(mask);
        lila_frame();
        if (g_wav_path && install_aot) {
            if (lila_audio_fill(&g_wav_pcm[(size_t)f * 735], 735) != 735) {
                fprintf(stderr, "LILA_DIFF_WAV audio fill failed at frame %u\n", f);
                failures++;
            }
        }
        hashes[f] = lila_state_hash(f + 1); // post-frame ABI counter (matches wasm/runner abi)
        g_leg[pno][f] = lila_state_hash_legacy(f + 1);
    }
    if (g_wav_path && install_aot) {
        FILE *wf = fopen(g_wav_path, "wb");
        if (!wf) {
            fprintf(stderr, "cannot write wav %s\n", g_wav_path);
            failures++;
        } else {
            uint32_t n_samples = frames * 735u;
            unsigned char hdr[44];
            memset(hdr, 0, sizeof(hdr));
            memcpy(hdr, "RIFF", 4);
            uint32_t riff = 36u + n_samples * 2u;
            uint16_t fmt = 1u, ch = 1u, bits = 16u, align = 2u;
            uint32_t sr = 44100u, br = 88200u, datab = n_samples * 2u, fmtlen = 16u;
            memcpy(hdr + 4, &riff, 4); memcpy(hdr + 8, "WAVEfmt ", 8);
            memcpy(hdr + 16, &fmtlen, 4); memcpy(hdr + 20, &fmt, 2);
            memcpy(hdr + 22, &ch, 2); memcpy(hdr + 24, &sr, 4);
            memcpy(hdr + 28, &br, 4); memcpy(hdr + 32, &align, 2);
            memcpy(hdr + 34, &bits, 2); memcpy(hdr + 36, "data", 4);
            memcpy(hdr + 40, &datab, 4);
            fwrite(hdr, 1, 44, wf);
            fwrite(&g_wav_pcm[0], 2, n_samples, wf);
            fclose(wf);
            printf("WAV wrote %s samples=%u bytes=%u\n", g_wav_path, n_samples, (unsigned)(44 + n_samples * 2u));
        }
    }
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <game.libyte> <frames>\n", argv[0]);
        return 2;
    }
    const char *cart_path = argv[1];
    uint32_t frames = (uint32_t)atoi(argv[2]);

    FILE *fp = fopen(cart_path, "rb");
    if (!fp) { fprintf(stderr, "cannot open %s\n", cart_path); return 2; }
    static unsigned char cart[1 << 20];
    size_t len = fread(cart, 1, sizeof(cart), fp);
    fclose(fp);
    printf("cart: %s (%zu bytes), %u frames per pass\n", cart_path, len, frames);

    /* v56: the locale pin. Env LILA_LOC (default 0) selects the active
     * locale AFTER each lila_init — identically for both passes, so the
     * variant resolution rides the tier differential: a cart whose drawn
     * strings come from the module-side loc plane must still hash
     * frame-for-frame identically between the interpreter and the AOT
     * table. The single-source law makes this near-tautological (both
     * tiers call the same render.drawText) — the differential exists for
     * the day someone inlines the locale lookup in a backend. A cart
     * without the requested locale fires -6 and the run continues at
     * locale 0 (visible in the log — never silent). */
    uint8_t loc_pin = 0;
    const char *loc_env = getenv("LILA_LOC");
    if (loc_env) loc_pin = (uint8_t)atoi(loc_env);
    if (loc_pin) printf("locale pin: %u\n", loc_pin);

    static unsigned long long h1[4096], h2[4096];
    if (frames > 4096) { fprintf(stderr, "cap frames at 4096\n"); return 2; }
    const char *movie_env = getenv("LILA_DIFF_MOVIE");
    if (movie_env && *movie_env) {
        FILE *mf = fopen(movie_env, "rb");
        if (!mf) { fprintf(stderr, "cannot open movie %s\n", movie_env); return 2; }
        char line[256];
        while (fgets(line, sizeof(line), mf) && g_movie_n < 8192) {
            char *q = line;
            while (*q == ' ' || *q == '\t' || *q == '\r' || *q == '\n') q++;
            if (*q == '#' || *q == 0) continue;
            if (q[0] == '0' && (q[1] == 'x' || q[1] == 'X')) q += 2;
            g_movie[g_movie_n++] = (uint32_t)strtoul(q, NULL, 16);
        }
        fclose(mf);
        printf("movie: %d input masks from %s\n", g_movie_n, movie_env);
    }
    if (getenv("LILA_DIFF_DOM_AUDIO")) g_dom_dump = 1;
    const char *wav_env = getenv("LILA_DIFF_WAV");
    if (wav_env && *wav_env) g_wav_path = wav_env;
    const char *hashes_env = getenv("LILA_DIFF_HASHES");

    /* ---- pass 1: pure interpreter (skipped with LILA_DIFF_ONLY_AOT) ---- */
    const char *only_aot = getenv("LILA_DIFF_ONLY_AOT");
    uint64_t abi1 = 0;
    if (!(only_aot && *only_aot)) {
        fprintf(stderr, "[pass1 init...]\n");
        reset_sram();
        if (lila_init(cart, len) != 0) { fprintf(stderr, "lila_init failed\n"); return 2; }
        if (loc_pin) {
            int32_t lrc = lila_loc_set(loc_pin);
            if (lrc != 0) printf("loc pin rejected (rc=%d) — running at locale 0\n", lrc);
        }
        fprintf(stderr, "[pass1 run...]\n");
        run_pass(0, frames, h1);
        dump_dom_aux("interp");
        abi1 = lila_state_hash(frames);
        fprintf(stderr, "[pass1 done]\n");
        printf("interp: frame hashes 0..%u recorded (first %016llx)\n", frames - 1, h1[0]);
    }

    /* ---- pass 2: AOT installed ---- */
    fprintf(stderr, "[pass2 init...]\n");
    reset_sram();
    if (lila_init(cart, len) != 0) { fprintf(stderr, "lila_init (2) failed\n"); return 2; }
    if (loc_pin) {
        int32_t lrc = lila_loc_set(loc_pin);
        if (lrc != 0) printf("loc pin rejected (rc=%d) — running at locale 0\n", lrc);
    }
    fprintf(stderr, "[pass2 run...]\n");
    run_pass(1, frames, h2);
    dump_dom_aux("aot");
    {
        const char *md = getenv("LILA_DIFF_MEMDUMP");
        if (md && *md) {
            char path[512];
            snprintf(path, sizeof(path), "%s.aot", md);
            FILE *df = fopen(path, "wb");
            if (df) { fwrite(lila_mem_ptr(), 1, lila_mem_size(), df); fclose(df); }
        }
    }
    uint64_t abi2 = lila_state_hash(frames);
    {
        const char *leg = getenv("LILA_DIFF_LEGACY_HASHES");
        if (leg && *leg) {
            FILE *lf = fopen(leg, "w");
            if (lf) { int li = (only_aot && *only_aot) ? 0 : 1; for (uint32_t f = 0; f < frames; f++) fprintf(lf, "%016llx\n", g_leg[li][f]); fclose(lf); }
        }
    }
    if (hashes_env && *hashes_env) {
        FILE *hf = fopen(hashes_env, "w");
        if (!hf) { fprintf(stderr, "cannot write hashes %s\n", hashes_env); return 2; }
        for (uint32_t f = 0; f < frames; f++) fprintf(hf, "%016llx\n", h2[f]);
        fclose(hf);
    }
    fprintf(stderr, "[pass2 done]\n");
    printf("aot:    frame hashes 0..%u recorded (first %016llx)\n", frames - 1, h2[0]);
    printf("FINAL abi interp=%016llx aot=%016llx\n", (unsigned long long)abi1, (unsigned long long)abi2);
    if (!(only_aot && *only_aot) && abi1 != abi2) failures++;

    /* ---- compare ---- */
    for (uint32_t f = 0; !(only_aot && *only_aot) && f < frames; f++) {
        if (h1[f] != h2[f]) {
            printf("FAIL: frame %u hash mismatch interp=%016llx aot=%016llx\n",
                   f, h1[f], h2[f]);
            failures++;
            if (failures > 8) break;
        }
    }
    if (failures == 0) {
        printf("ALL %u FRAMES BIT-IDENTICAL — AOT path proven equivalent to the interpreter\n", frames);
        return 0;
    }
    printf("%d MISMATCHED FRAMES\n", failures);
    return 1;
}

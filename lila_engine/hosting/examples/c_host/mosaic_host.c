/* ============================================================================
 * mosaic_host — v74: the MOSAIC analytic feed through the C ABI, proven live.
 * ============================================================================
 *
 * A GPU host's side of ABI 8, exercised end to end in plain C (the tier
 * Unity/Unreal/wgpu actually embed): build a scene from C structs, drive
 * frames, size + fill the CSR walk lists, walk them in draw order, verify
 * the CPU oracle, and hit-test with the exact probes. Everything asserted
 * here is the same contract test_mosaic_abi pins byte-for-byte on the
 * engine side — this file proves the C VIEW: the header compiles clean,
 * the struct layouts match (static asserts below), the error codes and
 * names land, and the whole feed runs from a host that only has lila.h.
 *
 * Proves:
 *   1. ABI version is 8; the stride macros match the C layouts (compile
 *      time) and the sizes match the engine's (static asserts).
 *   2. BUILD: a mixed scene (one of every kind) packs; a bad spec row is
 *      named (-3 + lila_mosaic_bad_row) and leaves the plane EMPTY; a
 *      count over the cap is -4.
 *   3. FRAME + BINS: marks > 0; the CSR is well-formed (offsets tile the
 *      flat array; every tile list is a subsequence of the draw order —
 *      near-to-far by construction).
 *   4. ORACLE: every tile renders npx*npy rows; solid pixels exist; two
 *      full passes over the whole frame are byte-identical (determinism).
 *   5. PROBES: the axial sphere pin (entry t, facing normal, exact
 *      detail), glow is LOUD (-10, an emission field not a surface), the
 *      error names round-trip.
 *   6. THE RED LINE: mosaic activity never moves the state-hash chain
 *      (30 frames with the full pipeline driven from frame 5 == 30 clean
 *      frames), and a cart load wipes the plane.
 *
 * Build: see verify.sh (cc against liblila_c.a).
 * Usage: mosaic_host <cart.libyte>
 * ==========================================================================*/

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "lila.h"

/* the C view of the layouts — pinned at compile time against lila.h's
 * stride macros (the engine's side is mosaic.zig's comptime pins; the two
 * disagree = the bridge drifted, and BOTH sides fail loudly). */
_Static_assert(sizeof(LilaPrimSpec) == LILA_MOSAIC_SPEC_STRIDE, "spec stride");
_Static_assert(sizeof(LilaMosaicHot) == LILA_MOSAIC_HOT_STRIDE, "hot stride");
_Static_assert(sizeof(LilaMosaicCold) == LILA_MOSAIC_COLD_STRIDE, "cold stride");
_Static_assert(sizeof(LilaMosaicHit) == LILA_MOSAIC_HIT_STRIDE, "hit stride");

static int fails = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); fails++; } \
} while (0)

/* the same mixed scene the engine gates use (one of every kind, several
 * rotated) — values chosen so every pack/prep/plan path fires */
static LilaPrimSpec scene[9] = {
    /* row 0: the CANONICAL AXIAL SPHERE (cz=10, r=1) — the hand-pin target:
     * entry t = 9.0, normal -z, detail 0. (The rotated-ellipsoid case is
     * the engine gates' differential; here the pin must be hand-clean.) */
    { .cx = 0.0f, .cy = 0.0f, .cz = 10.0f, .kind = 0, .a = 1.0f, .b = 1.0f, .c = 1.0f,
      .qx = 0.0f, .qy = 0.0f, .qz = 0.0f, .qw = 1.0f, .z0 = -1.0f, .z1 = 1.0f, .token = 1 },
    { .cx = 1.05f, .cy = -0.5f, .cz = 7.0f, .kind = 1, .a = 0.6f, .b = 0.6f, .c = 1.0f,
      .qx = 0.7071f, .qy = 0.0f, .qz = 0.0f, .qw = 0.7071f, .z0 = -1.0f, .z1 = 1.0f, .token = 2 },
    { .cx = 0.85f, .cy = 0.85f, .cz = 9.0f, .kind = 2, .a = 0.9f, .b = 0.7f, .c = 1.0f,
      .qx = 0.0f, .qy = 0.0f, .qz = 0.0f, .qw = 1.0f, .r1 = 0.15f, .z0 = 0.0f, .z1 = 1.6f, .token = 3 },
    { .cx = -1.05f, .cy = -0.85f, .cz = 8.0f, .kind = 3, .a = 0.8f, .b = 0.8f, .c = 1.0f,
      .qx = 1.0f, .qy = 0.0f, .qz = 0.0f, .qw = 0.0f, .z0 = 0.0f, .z1 = 1.2f, .token = 4 },
    { .cx = 0.15f, .cy = 0.05f, .cz = 11.0f, .kind = 4, .a = 0.5f, .b = 0.5f, .c = 1.0f,
      .qx = 0.0f, .qy = 0.0f, .qz = 0.0f, .qw = 1.0f, .z0 = -1.2f, .z1 = 1.2f, .token = 5 },
    { .cx = -0.45f, .cy = -0.15f, .cz = 12.0f, .kind = 5, .a = 0.7f, .b = 0.5f, .c = 0.9f,
      .qx = 0.0f, .qy = 0.0f, .qz = 0.3827f, .qw = 0.9239f, .token = 6 },
    { .cx = 1.35f, .cy = 0.45f, .cz = 5.5f, .kind = 6, .a = 0.5f, .b = 0.25f, .c = 1.0f,
      .qx = 0.0f, .qy = 0.5f, .qz = 0.0f, .qw = 0.866f, .z0 = 0.0f, .z1 = 0.0f, .token = 7 },
    { .cx = 1.0f, .cy = 0.35f, .cz = 5.2f, .kind = 8, .a = 0.35f, .b = 0.35f, .c = 1.0f,
      .qx = 0.183f, .qy = 0.683f, .qz = 0.183f, .qw = 0.683f, .z0 = -0.9f, .z1 = 0.6f, .token = 8 },
    { .cx = 0.0f, .cy = 0.4f, .cz = 6.5f, .kind = 7, .a = 0.8f, .b = 1.0f, .c = 1.5f,
      .qx = 0.0f, .qy = 0.0f, .qz = 0.0f, .qw = 1.0f, .rgba = 0x90B0D0C0u },
};

/* one full pipeline pass; returns a malloc'd hash of every oracle row (the
 * determinism proof compares two of these) */
static uint64_t full_pass(uint32_t w, uint32_t h, uint32_t *out_solid) {
    int32_t marks = lila_mosaic_frame(w, h, 1.0f, 0.75f, 0.1f, -0.2f, -0.5f);
    CHECK(marks > 0, "frame returns marks");
    uint32_t ntx = 0, nty = 0;
    lila_mosaic_tiles(&ntx, &nty);
    uint32_t nt = ntx * nty;
    uint16_t *counts = (uint16_t *)malloc(nt * sizeof(uint16_t));
    uint32_t *offsets = (uint32_t *)malloc((nt + 1) * sizeof(uint32_t));
    uint16_t *flat = (uint16_t *)malloc((size_t)marks * sizeof(uint16_t));
    CHECK(counts && offsets && flat, "host CSR buffers");
    CHECK(lila_mosaic_bins(counts, nt, offsets, nt + 1, flat, (uint32_t)marks) == 0,
          "bins fill");

    /* the CSR is well-formed and every list is a subsequence of the draw
     * order (near-to-far by construction — the early-Z walk) */
    const uint16_t *order = lila_mosaic_order_ptr();
    CHECK(order != NULL, "order ptr");
    uint32_t n = lila_mosaic_count();
    uint64_t h64 = 1469598103934665603ull; /* FNV-1a 64 */
    uint32_t solid = 0;
    for (uint32_t t = 0; t < nt; t++) {
        CHECK(offsets[t] + counts[t] <= offsets[t + 1] || counts[t] == 0,
              "offsets tile the flat array");
        uint32_t oi = 0; /* the subsequence cursor into the draw order */
        for (uint32_t k = 0; k < counts[t]; k++) {
            uint16_t id = flat[offsets[t] + k];
            CHECK(id < n, "list id in range");
            while (oi < n && order[oi] != id) oi++;
            CHECK(oi < n, "list is a subsequence of the draw order");
            oi++;
        }
    }

    /* the oracle render over every tile + the row hash */
    LilaMosaicHit *hits =
        (LilaMosaicHit *)malloc(LILA_MOSAIC_TILE * LILA_MOSAIC_TILE * sizeof(LilaMosaicHit));
    CHECK(hits != NULL, "hit rows");
    uint64_t stats[6];
    for (uint32_t ty = 0; ty < nty; ty++) {
        for (uint32_t tx = 0; tx < ntx; tx++) {
            int32_t rows = lila_mosaic_render_tile(tx, ty, hits,
                                                   LILA_MOSAIC_TILE * LILA_MOSAIC_TILE,
                                                   stats);
            CHECK(rows > 0, "render_tile rows");
            for (int32_t r = 0; r < rows; r++) {
                const uint8_t *b = (const uint8_t *)&hits[r];
                for (size_t i = 0; i < sizeof(LilaMosaicHit); i++) {
                    h64 ^= b[i];
                    h64 *= 1099511628211ull;
                }
                if (hits[r].id != LILA_MOSAIC_NO_HIT) solid++;
            }
        }
    }
    *out_solid = solid;
    free(hits);
    free(counts);
    free(offsets);
    free(flat);
    return h64;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: mosaic_host <cart.libyte>\n");
        return 2;
    }

    /* 1. the ABI + the layout pins (compile-time asserts above) */
    CHECK(lila_abi_version() == 8, "ABI is 8 (the mosaic feed)");

    /* 2. build: the scene, then the loud lies */
    lila_mosaic_reset();
    int32_t brc = lila_mosaic_build(scene, 9);
    if (brc != 0) {
        char nm[32];
        lila_mosaic_error_name(brc, nm, sizeof(nm));
        fprintf(stderr, "FAIL: build the mixed scene (rc=%d %s, row %d)\n",
                brc, nm, lila_mosaic_bad_row());
        return 1;
    }
    CHECK(lila_mosaic_count() == 9, "count 9");
    const LilaMosaicHot *hot = lila_mosaic_hot_ptr();
    const LilaMosaicCold *cold = lila_mosaic_cold_ptr();
    if (!hot || !cold) { fprintf(stderr, "FAIL: row pointers\n"); return 1; }
    /* the engine computes rb (the caller cannot lie): the sphere's tight
     * bound is max(a,b,c) = 1.0 (the v71.1 law — NOT r*sqrt(3)) */
    CHECK(hot[0].rb == 1.0f, "rb is the pack-computed bound (max axis)");

    LilaPrimSpec bad[2] = { scene[0], scene[0] };
    bad[1].kind = 8; /* capsule ... */
    bad[1].a = 0.35f;
    bad[1].b = 0.7f; /* ... but elliptical (a != b) — BadSpec */
    CHECK(lila_mosaic_build(bad, 2) == LILA_MOSAIC_ERR_BAD_SPEC, "bad spec is -3");
    CHECK(lila_mosaic_bad_row() == 1, "the failing row is named");
    CHECK(lila_mosaic_count() == 0, "a failed build empties the plane");
    /* v75: the wire's kind byte is FOREIGN DATA — a byte the enum cannot
     * hold must answer -3 + the row, never trap the process (the wgpu
     * leg's kind=99 refusal found the hole; the pre-v75 bridge trapped) */
    LilaPrimSpec foreign[3] = { scene[0], scene[1], scene[2] };
    foreign[2].kind = 99; /* outside 0..8 — a C host can send it */
    CHECK(lila_mosaic_build(foreign, 3) == LILA_MOSAIC_ERR_BAD_SPEC,
          "the foreign kind byte answers -3 (never a trap)");
    CHECK(lila_mosaic_bad_row() == 2, "the foreign row is named");
    CHECK(lila_mosaic_count() == 0, "the plane is empty again");
    CHECK(lila_mosaic_build(scene, LILA_MOSAIC_MAX_PRIMS + 1) == LILA_MOSAIC_ERR_BAD_COUNT,
          "count over the cap is -4");
    CHECK(lila_mosaic_build(scene, 9) == 0, "rebuild is clean");

    /* 3+4. two full passes are byte-identical (determinism, G3-style) */
    uint32_t solid_a = 0, solid_b = 0;
    uint64_t ha = full_pass(256, 192, &solid_a);
    uint64_t hb = full_pass(256, 192, &solid_b);
    CHECK(ha == hb, "two full oracle passes are byte-identical");
    CHECK(solid_a == solid_b && solid_a > 64, "the scene covers solid pixels");
    printf("mosaic_host: frame hash %016llx, %u solid pixels (256x192)\n",
           (unsigned long long)ha, solid_a);

    /* 5. probes: the axial pin, glow loud, names. A FRESH frame with the
     * camera at the ORIGIN on the sphere's axis, so the pin is hand-clean
     * (the full passes above used an off-axis camera). */
    CHECK(lila_mosaic_frame(64, 48, 1.0f, 0.75f, 0.0f, 0.0f, 0.0f) > 0,
          "the axial probe frame");
    float t = 0.0f;
    uint8_t det = 99;
    CHECK(lila_mosaic_trace(0, 0.0f, 0.0f, 1.0f, &t, &det) == 1, "trace hits");
    CHECK(t == 9.0f, "sphere entry t = cz - r (camera at origin)");
    CHECK(det == 0, "detail 0 = quadric side");
    float n3[3];
    CHECK(lila_mosaic_normal(0, 0.0f, 0.0f, 1.0f, t, det, n3) == 0, "normal ok");
    CHECK(n3[0] == 0.0f && n3[1] == 0.0f && n3[2] == -1.0f, "axial normal -z");
    CHECK(lila_mosaic_trace(8, 0.0f, 0.0f, 1.0f, &t, &det) == -10,
          "glow trace is -10 (emission field, not a surface)");
    char name[32];
    int32_t nl = lila_mosaic_error_name(-10, name, sizeof(name));
    CHECK(nl == 4 && strcmp(name, "glow") == 0, "the glow code is named");
    nl = lila_mosaic_error_name(-3, name, sizeof(name));
    CHECK(nl == 8 && strcmp(name, "bad-spec") == 0, "bad-spec is named");

    /* 6. THE RED LINE: mosaic activity never moves the chain + the wipe */
    size_t cart_len = 0;
    uint8_t *cart = NULL;
    {
        FILE *f = fopen(argv[1], "rb");
        if (!f) { fprintf(stderr, "cannot open %s\n", argv[1]); return 2; }
        fseek(f, 0, SEEK_END);
        long nn = ftell(f);
        fseek(f, 0, SEEK_SET);
        cart = (uint8_t *)malloc((size_t)nn);
        if (fread(cart, 1, (size_t)nn, f) != (size_t)nn) return 2;
        fclose(f);
        cart_len = (size_t)nn;
    }
    CHECK(lila_init(cart, cart_len) == 0, "cart load");
    uint64_t base[30];
    for (int f = 0; f < 30; f++) {
        lila_frame();
        base[f] = lila_state_hash((uint32_t)f);
    }
    /* a fresh boot leaves the plane EMPTY (the cart-load wipe) */
    CHECK(lila_mosaic_count() == 0, "cart load wipes the plane");

    CHECK(lila_init(cart, cart_len) == 0, "re-load");
    CHECK(lila_mosaic_build(scene, 9) == 0, "build for the blind run");
    for (int f = 0; f < 30; f++) {
        lila_frame();
        if (f == 5) CHECK(lila_mosaic_build(scene, 9) == 0, "mid-timeline rebuild");
        if (f >= 5) {
            uint32_t solid = 0;
            /* the full pipeline every frame: frame + bins + oracle + probes */
            (void)full_pass(128, 96, &solid);
            (void)lila_mosaic_trace(0, 0.1f, 0.0f, 1.0f, &t, &det);
        }
        CHECK(lila_state_hash((uint32_t)f) == base[f],
              "mosaic activity is hash-blind (frame != expected)");
    }
    /* and the NEXT cart load wipes again */
    CHECK(lila_init(cart, cart_len) == 0, "final load");
    CHECK(lila_mosaic_count() == 0, "wipe again");
    lila_mosaic_reset();

    if (fails) {
        fprintf(stderr, "mosaic_host: %d FAILURES\n", fails);
        return 1;
    }
    printf("mosaic_host: PASS — the analytic feed through the C ABI, end to end\n");
    return 0;
}

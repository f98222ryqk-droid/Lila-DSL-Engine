/* rigview_probe.c — the v63 TYPED RIG VIEWS SDK proof (the
 * decoded-views-for-non-MESH-sections backlog item, closed).
 *
 * THE CLAIM: the engine now PARSES the RIG1 regions at load — validated
 * against the full reader contract (magic, joint count, THE PAIRING LAW
 * by tag index, the exact extent, THE CROSS-SECTION LAW, parents in
 * range + PARENTS-FIRST, finite chassis cells, influence slots in
 * range, every row summing to 256 EXACT) — and serves TYPED VIEWS
 * zero-copy into the host's buffer, exactly like the FGM1 surface.
 * Proven against the COMMITTED liblila_c.so:
 *
 *   1. THE JOIN, both ways: rig_count / rig_region / rig_mesh /
 *      mesh_rig over the committed multirig pack (TWO rigs: the arm's
 *      3-joint chain + the leg's 1-joint foot), and the -1 "no answer"
 *      convention for OOB.
 *   2. THE ZERO-COPY IDENTITY: every typed pointer IS the raw region's
 *      own bytes at the layout's offset (parents/IBMs/rest TR/rest RQ/
 *      influence rows, both rigs) — the typed views add VALIDATION,
 *      never a copy.
 *   3. THE CONTENT: the arm's chassis (the v61 rigstrip verbatim — the
 *      emergent cross-check), the leg's DISTINCT translation IBM
 *      (0,0,-4) + rest TR (0,0,4) + identity rest RQ + 6 rigid rows,
 *      and the arm's post-weld influence table row for row.
 *   4. THE CROSS-SECTION LAW served as a view: rig_vert_count ==
 *      mesh_vert_count at BOTH ordinals.
 *   5. THE STATIC CASE: the v49 pack (MESH x2, no RIG1) reads
 *      rig_count == 0 and mesh_rig == -1 for every mesh — the
 *      mixed-file law's runtime face (a static mesh is NOT an error).
 *   6. THE LOUD CONTRACT + the reload law: a tampered RIG1 payload
 *      refuses the whole load (-8, BY NAME) and installs NOTHING; the
 *      good pak reloads with re-derived views; clear drops the plane.
 *   7. THE VERSION PINS: engine 28 / ABI 7 (the staleness pin's twin).
 *
 * Build+run from the repo root (the v63 negtest calls this):
 *   cc -O2 -o /tmp/rigview_probe scripts/rigview_probe.c -ldl \
 *     && /tmp/rigview_probe . demo/forge_multirig/game.lilapak
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdlib.h>

typedef int (*i32_fn)(void);
typedef int (*pak_load_fn)(const unsigned char *, size_t);
typedef void (*clear_fn)(void);
typedef int (*pak_region_fn)(uint32_t, unsigned char *, uint32_t *, uint32_t *);
typedef int (*errname_fn)(int32_t, char *, uint32_t);
typedef const unsigned char *(*ptr_fn_u32)(uint32_t);
typedef int (*u32_i32_fn)(uint32_t);
typedef const int32_t *(*ptr_i32_fn)(uint32_t);
typedef const float *(*ptr_f32_fn)(uint32_t);

/* the RIG1 influence row, byte-for-byte (lila.h's LilaPakInfluence) */
typedef struct {
    uint8_t joints[4];
    uint16_t weights[4];
} infl_row;

static int fails = 0;
static int checks = 0;

static void chk(int cond, const char *what, ...) {
    checks++;
    if (!cond) {
        printf("  FAIL: ");
        va_list ap;
        va_start(ap, what);
        vprintf(what, ap);
        va_end(ap);
        printf("\n");
        fails++;
    } else {
        printf("  ok: ");
        va_list ap;
        va_start(ap, what);
        vprintf(what, ap);
        va_end(ap);
        printf("\n");
    }
}

static unsigned char *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); return NULL; }
    /* 16-byte aligned (the pointer-overlay contract) */
    unsigned char *buf = aligned_alloc(16, ((size_t)n + 15) & ~(size_t)15);
    if (!buf || fread(buf, 1, (size_t)n, f) != (size_t)n) {
        fclose(f); free(buf); return NULL;
    }
    fclose(f);
    *out_len = (size_t)n;
    return buf;
}

static uint32_t u32le(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static int32_t i32le(const unsigned char *p) { return (int32_t)u32le(p); }
static uint16_t u16le(const unsigned char *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}
static float f32le(const unsigned char *p) {
    float f;
    memcpy(&f, p, 4);
    return f;
}

/* the arm rig's influence rows, as LANDED (post-weld order — the bytes
 * the typed views serve; the pure source table lives in the probe and
 * the gen --check) */
static const int ARM_WANT_J[8][4] = {
    {0, 2, 2, 2}, {0, 1, 2, 2}, {2, 0, 1, 2}, {1, 2, 2, 2},
    {0, 1, 2, 2}, {0, 2, 2, 2}, {2, 2, 2, 2}, {1, 2, 2, 2},
};
static const int ARM_WANT_W[8][4] = {
    {256, 0, 0, 0}, {128, 128, 0, 0}, {88, 84, 84, 0}, {128, 128, 0, 0},
    {84, 84, 88, 0}, {64, 192, 0, 0}, {256, 0, 0, 0}, {256, 0, 0, 0},
};

int main(int argc, char **argv) {
    const char *root = argc > 1 ? argv[1] : ".";
    const char *pak_rel = argc > 2 ? argv[2] : "demo/forge_multirig/game.lilapak";
    char so[512], pak_path[1024], static_path[1024];
    snprintf(so, sizeof so, "%s/runtime/liblila_c.so", root);
    snprintf(pak_path, sizeof pak_path, "%s/%s", root, pak_rel);
    snprintf(static_path, sizeof static_path, "%s/demo/forge_pak/game.lilapak", root);

    void *h = dlopen(so, RTLD_NOW);
    if (!h) { printf("dlopen failed: %s\n", dlerror()); return 2; }
    pak_load_fn pak_load = (pak_load_fn)dlsym(h, "lila_pak_load");
    clear_fn pak_clear = (clear_fn)dlsym(h, "lila_pak_clear");
    i32_fn region_count = (i32_fn)dlsym(h, "lila_pak_region_count");
    ptr_fn_u32 region_ptr = (ptr_fn_u32)dlsym(h, "lila_pak_region_ptr");
    i32_fn mesh_count = (i32_fn)dlsym(h, "lila_pak_mesh_count");
    u32_i32_fn mesh_vert_count = (u32_i32_fn)dlsym(h, "lila_pak_mesh_vert_count");
    errname_fn errname = (errname_fn)dlsym(h, "lila_pak_error_name");
    /* the v63 typed rig surface */
    i32_fn rig_count = (i32_fn)dlsym(h, "lila_pak_rig_count");
    u32_i32_fn rig_region = (u32_i32_fn)dlsym(h, "lila_pak_rig_region");
    u32_i32_fn rig_mesh = (u32_i32_fn)dlsym(h, "lila_pak_rig_mesh");
    u32_i32_fn mesh_rig = (u32_i32_fn)dlsym(h, "lila_pak_mesh_rig");
    u32_i32_fn rig_joint_count = (u32_i32_fn)dlsym(h, "lila_pak_rig_joint_count");
    u32_i32_fn rig_vert_count = (u32_i32_fn)dlsym(h, "lila_pak_rig_vert_count");
    ptr_i32_fn rig_parents = (ptr_i32_fn)dlsym(h, "lila_pak_rig_parents");
    ptr_f32_fn rig_ibms = (ptr_f32_fn)dlsym(h, "lila_pak_rig_ibms");
    ptr_f32_fn rig_rest_tr = (ptr_f32_fn)dlsym(h, "lila_pak_rig_rest_tr");
    ptr_f32_fn rig_rest_rq = (ptr_f32_fn)dlsym(h, "lila_pak_rig_rest_rq");
    typedef const infl_row *(*infl_fn)(uint32_t);
    infl_fn rig_influences = (infl_fn)dlsym(h, "lila_pak_rig_influences");
    i32_fn engine_version = (i32_fn)dlsym(h, "lila_engine_version");
    i32_fn abi_version = (i32_fn)dlsym(h, "lila_abi_version");
    if (!pak_load || !pak_clear || !region_count || !region_ptr ||
        !mesh_count || !mesh_vert_count || !errname ||
        !rig_count || !rig_region || !rig_mesh || !mesh_rig ||
        !rig_joint_count || !rig_vert_count || !rig_parents || !rig_ibms ||
        !rig_rest_tr || !rig_rest_rq || !rig_influences ||
        !engine_version || !abi_version) {
        printf("dlsym failed\n");
        return 2;
    }

    size_t pak_len = 0;
    unsigned char *pak = read_file(pak_path, &pak_len);
    if (!pak) { printf("cannot read %s\n", pak_path); return 2; }

    printf("== the load + the join (TWO rigs, ONE pak) ==\n");
    int rc = pak_load(pak, pak_len);
    chk(rc == 5, "lila_pak_load returns the region count (5), got %d", rc);
    chk(rig_count() == 2, "rig_count == 2 (RIG1#0 + RIG1#1 — the typed table)");
    chk(mesh_count() == 2, "mesh_count == 2 (the MESH table is unchanged)");
    chk(rig_region(0) == 2, "rig_region(0) == 2 (RIG1#0's TOC ordinal)");
    chk(rig_region(1) == 4, "rig_region(1) == 4 (RIG1#1's TOC ordinal)");
    chk(rig_mesh(0) == 0, "rig_mesh(0) == 0 (the arm's rig completes the arm's mesh)");
    chk(rig_mesh(1) == 1, "rig_mesh(1) == 1 (the leg's rig completes the leg's mesh)");
    chk(mesh_rig(0) == 0, "mesh_rig(0) == 0 (the join, mesh -> rig)");
    chk(mesh_rig(1) == 1, "mesh_rig(1) == 1 (the join, mesh -> rig)");
    chk(mesh_rig(7) == -1, "mesh_rig(OOB) == -1 (the mesh queries' no-answer convention)");

    /* the raw regions (for the zero-copy identity) */
    const unsigned char *rig0 = region_ptr(2), *rig1 = region_ptr(4);

    printf("== the counts + THE CROSS-SECTION LAW, served as a view ==\n");
    chk(rig_joint_count(0) == 3, "rig_joint_count(0) == 3 (the arm's chain)");
    chk(rig_joint_count(1) == 1, "rig_joint_count(1) == 1 (the leg's foot)");
    chk(rig_vert_count(0) == 8 && rig_vert_count(0) == mesh_vert_count(0),
        "rig_vert_count(0) == 8 == mesh_vert_count(0) (the cross-section law at ordinal 0)");
    chk(rig_vert_count(1) == 6 && rig_vert_count(1) == mesh_vert_count(1),
        "rig_vert_count(1) == 6 == mesh_vert_count(1) (the cross-section law at ordinal 1)");

    printf("== THE ZERO-COPY IDENTITY (every typed pointer IS the region's bytes) ==\n");
    /* arm: jc=3 -> parents 12..24, ibms 24..216, rest_tr 216..252,
       rest_rq 252..300, jw 300..396 (the chassis is 96 B/joint) */
    chk((const unsigned char *)rig_parents(0) == rig0 + 12,
        "arm parents == RIG1#0 + 12 (the layout's own offset)");
    chk((const unsigned char *)rig_ibms(0) == rig0 + 24,
        "arm IBMs == RIG1#0 + 12 + 3*4");
    chk((const unsigned char *)rig_rest_tr(0) == rig0 + 216,
        "arm rest TR == RIG1#0 + 12 + 3*(4+64)");
    chk((const unsigned char *)rig_rest_rq(0) == rig0 + 252,
        "arm rest RQ == RIG1#0 + 12 + 3*(4+64+12)");
    chk((const unsigned char *)rig_influences(0) == rig0 + 300,
        "arm influence rows == RIG1#0 + 12 + 3*96 (the chassis end)");
    /* leg: jc=1 -> parents 12..16, ibms 16..80, rest_tr 80..92,
       rest_rq 92..108, jw 108..180 */
    chk((const unsigned char *)rig_parents(1) == rig1 + 12, "leg parents == RIG1#1 + 12");
    chk((const unsigned char *)rig_ibms(1) == rig1 + 16, "leg IBMs == RIG1#1 + 16");
    chk((const unsigned char *)rig_rest_tr(1) == rig1 + 80, "leg rest TR == RIG1#1 + 80");
    chk((const unsigned char *)rig_rest_rq(1) == rig1 + 92, "leg rest RQ == RIG1#1 + 92");
    chk((const unsigned char *)rig_influences(1) == rig1 + 108,
        "leg influence rows == RIG1#1 + 108");
    /* typed reads == raw little-endian reads (the identity, by value) */
    chk(rig_parents(0)[1] == i32le(rig0 + 16),
        "arm parents[1]: the typed read == the raw i32le read");
    chk(rig_ibms(1)[14] == f32le(rig1 + 16 + 14 * 4),
        "leg IBM cell 14: the typed read == the raw f32le read");
    chk(rig_influences(0)[2].weights[2] == u16le(rig0 + 300 + 2 * 12 + 4 + 4),
        "arm row 2 weight cell 2: the typed read == the raw u16le read");

    printf("== the arm chassis (the v61 rigstrip verbatim) ==\n");
    const int32_t *ap = rig_parents(0);
    chk(ap[0] == -1 && ap[1] == 0 && ap[2] == 1,
        "arm parents == [-1, 0, 1] (the parents-first chain)");
    const float *ai = rig_ibms(0);
    chk(ai[0] == 1.0f && ai[12] == 0.0f && ai[13] == 0.0f && ai[14] == 0.0f,
        "arm IBM slot0 (node0 root): identity, translation (0,0,0)");
    chk(ai[16 + 12] == -2.0f && ai[16 + 13] == 0.0f && ai[16 + 14] == 0.0f,
        "arm IBM slot1 (node1): translation (-2,0,0)");
    chk(ai[32 + 12] == -2.0f && ai[32 + 13] == -2.0f && ai[32 + 14] == 0.0f,
        "arm IBM slot2 (node2): translation (-2,-2,0)");
    const float *arq = rig_rest_rq(0);
    int arm_quats = 1;
    for (int j = 0; j < 3; j++)
        if (arq[j * 4] != 0.0f || arq[j * 4 + 1] != 0.0f ||
            arq[j * 4 + 2] != 0.0f || arq[j * 4 + 3] != 1.0f) arm_quats = 0;
    chk(arm_quats, "arm rest RQs are identity quats (xyzw)");

    printf("== the leg rig (the per-mesh resolution's content pin) ==\n");
    chk(rig_parents(1)[0] == -1, "leg parent == [-1] (the foot is a root)");
    const float *li = rig_ibms(1);
    chk(li[12] == 0.0f && li[13] == 0.0f && li[14] == -4.0f,
        "leg IBM translation (0,0,-4) in cells 12/13/14 — the DISTINCT bind");
    const float *lt = rig_rest_tr(1);
    chk(lt[0] == 0.0f && lt[1] == 0.0f && lt[2] == 4.0f,
        "leg rest TR (0,0,4) — the foot's own rest translation");
    const float *lrq = rig_rest_rq(1);
    chk(lrq[0] == 0.0f && lrq[1] == 0.0f && lrq[2] == 0.0f && lrq[3] == 1.0f,
        "leg rest RQ is the identity quat (xyzw)");
    const infl_row *ljw = rig_influences(1);
    int leg_rows = 1;
    for (int v = 0; v < 6; v++) {
        if (ljw[v].joints[0] != 0 || ljw[v].joints[1] != 0 ||
            ljw[v].joints[2] != 0 || ljw[v].joints[3] != 0) leg_rows = 0;
        if (ljw[v].weights[0] != 256 || ljw[v].weights[1] != 0 ||
            ljw[v].weights[2] != 0 || ljw[v].weights[3] != 0) leg_rows = 0;
    }
    chk(leg_rows, "leg rows rigid on slot 0, weight cell 256 (the u16-width reason)");

    printf("== the arm influence table, row for row ==\n");
    const infl_row *ajw = rig_influences(0);
    int arm_rows = 1, arm_sums = 1;
    for (int v = 0; v < 8; v++) {
        for (int k = 0; k < 4; k++) {
            if (ajw[v].joints[k] != ARM_WANT_J[v][k]) arm_rows = 0;
            if (ajw[v].weights[k] != ARM_WANT_W[v][k]) arm_rows = 0;
        }
        int s = 0;
        for (int k = 0; k < 4; k++) s += ajw[v].weights[k];
        if (s != 256) arm_sums = 0;
    }
    chk(arm_rows, "the arm's 8 post-weld influence rows == the hand-derived table");
    chk(arm_sums, "arm every row sums to 256 EXACT (the shared Q0.8 law)");

    printf("== the static case (the v49 pack: MESH x2, no RIG1) ==\n");
    size_t spak_len = 0;
    unsigned char *spak = read_file(static_path, &spak_len);
    chk(spak != NULL, "the v49 pak reads (demo/forge_pak/game.lilapak)");
    if (spak) {
        rc = pak_load(spak, spak_len);
        chk(rc > 0, "the v49 pak loads (%d regions)", rc);
        chk(rig_count() == 0, "rig_count == 0 (a static-only pak — zero rigs)");
        chk(mesh_count() >= 1 && mesh_rig(0) == -1,
            "mesh_rig(0) == -1 — STATIC is not an error (the mixed-file law's runtime face)");
        int all_static = 1;
        for (int m = 0; m < mesh_count(); m++)
            if (mesh_rig((uint32_t)m) != -1) all_static = 0;
        chk(all_static, "every mesh in the static-only pak reads -1 (the additive claim)");
        free(spak);
    }

    printf("== the reload law + the loud contract + the clear ==\n");
    rc = pak_load(pak, pak_len);
    chk(rc == 5 && rig_count() == 2, "the multirig pak reloads with its rigs re-derived");
    chk(rig_ibms(1)[14] == -4.0f, "the re-derived leg IBM still carries (0,0,-4)");
    /* tamper the SECOND rig's chassis — the offset from the FILE's own
       TOC (row i at 48 + i*48, offset at +8: the v62 find — the API
       row's +8 field is the LENGTH, not the offset) */
    unsigned char *bad = read_file(pak_path, &pak_len);
    uint32_t leg_off = u32le(bad + 48 + 4 * 48 + 8);
    bad[leg_off + 100] ^= 0xFF;
    rc = pak_load(bad, pak_len);
    chk(rc == -8, "a tampered RIG1 payload refuses the whole load (-8), got %d", rc);
    chk(region_count() == -1, "the failed load installs NOTHING");
    char name[128];
    int nlen = errname(-8, name, sizeof name);
    name[nlen > 0 && nlen < (int)sizeof name ? nlen : 0] = 0;
    chk(strcmp(name, "pak: region digest mismatch (tampered payload)") == 0,
        "the -8 fire renders BY NAME: '%s'", name);
    free(bad);
    pak_clear();
    chk(rig_count() == -1, "clear drops the plane (rig_count == -1)");
    chk(rig_parents(0) == NULL && rig_ibms(0) == NULL && rig_influences(0) == NULL,
        "every rig view NULLs after the clear");
    chk(mesh_rig(0) == -1, "mesh_rig serves the no-answer -1 after the clear");

    printf("== the version pins (the staleness pin's twin) ==\n");
    chk(engine_version() == 28, "lila_engine_version == 28 (v63: the typed rig views)");
    chk(abi_version() == 8, "lila_abi_version == 8 (v74: the mosaic feed, additive)");

    free(pak);
    printf("rigview_probe: %d checks, %d failures\n", checks, fails);
    return fails == 0 ? 0 : 1;
}

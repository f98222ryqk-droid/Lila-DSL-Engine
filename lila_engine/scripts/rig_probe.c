/* rig_probe.c — the v61 skinned-FGM1 SDK proof (the consumer-surface
 * backlog's head after v60: the FGM1 forge door opened to skins).
 *
 * THE CLAIM: the sealed .lilapak the COMPILER emits for a SKINNED import
 * carries MESH#0 (the bind-pose strip, the standing FGM1 contract) +
 * RIG1#0 (the rig), and the ENGINE's raw region API serves the rig's
 * bytes with ZERO new engine surface — the runtime skips non-MESH
 * regions, lila_pak_region/lila_pak_region_ptr hand the sealed bytes to
 * any host that wants them (the Unity importer's C# twin reads the same
 * layout). Proven against the COMMITTED liblila_c.so:
 *
 *   1. THE REGION TABLE — 3 regions: LMAN#0, MESH#0, RIG1#0 (the pairing
 *      law: RIG1 rides the mesh's own ordinal, one forge, two sections).
 *   2. THE MESH HALF — 8 welded verts / 6 tris (nothing welds: all
 *      positions distinct), the FGM1 header + meshlet views served.
 *   3. THE CROSS-SECTION LAW — RIG1.vert_count == MESH.vert_count (8),
 *      read from BOTH regions' own headers.
 *   4. THE CHASSIS — 3 joints, parents [-1, 0, 1] (the parents-first
 *      chain), IBMs column-major with the translations in cells 12/13/14
 *      (identity / (-2,0,0) / (-2,-2,0)), rest TRS + unit quats.
 *   5. THE INFLUENCE ROWS — 8 rows of 12 B (4 u8 joint slots + 4 u16
 *      Q0.8-of-256 weight cells), every row summing to 256 EXACT; every
 *      row PAIRED to its MESH vert by the dequantized position (the
 *      construction law: row i rides vert i through the meshlet join
 *      order), the rigid binds landing cell 256 (the u16-width reason),
 *      the thirds row [84, 84, 88] carrying the residual absorption.
 *   6. THE LOUD CONTRACT — a tampered RIG1 payload refuses the whole
 *      load (-8, BY NAME); a failed load installs NOTHING.
 *
 * Build+run from the repo root (the v61 negtest calls this):
 *   cc -O2 -o /tmp/rig_probe scripts/rig_probe.c -ldl \
 *     && /tmp/rig_probe . demo/forge_skinrig/game.lilapak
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
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static int32_t i32le(const unsigned char *p) {
    return (int32_t)u32le(p);
}
static uint16_t u16le(const unsigned char *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}
static int16_t i16le(const unsigned char *p) {
    return (int16_t)u16le(p);
}
static float f32le(const unsigned char *p) {
    float f;
    memcpy(&f, p, 4);
    return f;
}

/* the hand-derived expectations (the fixture's own table; the pure-Python
 * walk probe_rig_calc.py re-derives them from the source .glb — the
 * three-way pin) */
static const float SRC_POS[8][3] = {
    {0, 0, 0}, {4, 0, 0}, {8, 0, 0}, {0, 4, 0},
    {4, 4, 0}, {8, 4, 0}, {2, 8, 0}, {6, 8, 0},
};
static const int WANT_J[8][4] = {
    {0, 2, 2, 2}, {0, 1, 2, 2}, {0, 1, 2, 2}, {2, 0, 1, 2},
    {1, 2, 2, 2}, {2, 2, 2, 2}, {0, 2, 2, 2}, {1, 2, 2, 2},
};
static const int WANT_W[8][4] = {
    {256, 0, 0, 0}, {128, 128, 0, 0}, {84, 84, 88, 0}, {88, 84, 84, 0},
    {128, 128, 0, 0}, {256, 0, 0, 0}, {64, 192, 0, 0}, {256, 0, 0, 0},
};

int main(int argc, char **argv) {
    const char *root = argc > 1 ? argv[1] : ".";
    const char *pak_rel = argc > 2 ? argv[2] : "demo/forge_skinrig/game.lilapak";
    char so[512], pak_path[1024];
    snprintf(so, sizeof so, "%s/runtime/liblila_c.so", root);
    snprintf(pak_path, sizeof pak_path, "%s/%s", root, pak_rel);

    void *h = dlopen(so, RTLD_NOW);
    if (!h) { printf("dlopen failed: %s\n", dlerror()); return 2; }
    pak_load_fn pak_load = (pak_load_fn)dlsym(h, "lila_pak_load");
    clear_fn pak_clear = (clear_fn)dlsym(h, "lila_pak_clear");
    i32_fn region_count = (i32_fn)dlsym(h, "lila_pak_region_count");
    pak_region_fn pak_region = (pak_region_fn)dlsym(h, "lila_pak_region");
    ptr_fn_u32 region_ptr = (ptr_fn_u32)dlsym(h, "lila_pak_region_ptr");
    i32_fn mesh_count = (i32_fn)dlsym(h, "lila_pak_mesh_count");
    typedef int (*u32_i32_fn)(uint32_t);
    u32_i32_fn mesh_vert_count = (u32_i32_fn)dlsym(h, "lila_pak_mesh_vert_count");
    u32_i32_fn mesh_tri_count = (u32_i32_fn)dlsym(h, "lila_pak_mesh_tri_count");
    ptr_fn_u32 mesh_verts = (ptr_fn_u32)dlsym(h, "lila_pak_mesh_verts");
    typedef int (*bbox_fn)(uint32_t, float *, float *);
    bbox_fn mesh_bbox = (bbox_fn)dlsym(h, "lila_pak_mesh_bbox");
    errname_fn errname = (errname_fn)dlsym(h, "lila_pak_error_name");
    if (!pak_load || !pak_clear || !region_count || !pak_region || !region_ptr ||
        !mesh_count || !mesh_vert_count || !mesh_tri_count || !mesh_verts ||
        !mesh_bbox || !errname) {
        printf("dlsym failed\n");
        return 2;
    }

    size_t pak_len = 0;
    unsigned char *pak = read_file(pak_path, &pak_len);
    if (!pak) { printf("cannot read %s\n", pak_path); return 2; }

    printf("== the load + the region table ==\n");
    int rc = pak_load(pak, pak_len);
    chk(rc == 3, "lila_pak_load returns the region count (3)");
    int n = region_count();
    chk(n == 3, "region_count == 3 (LMAN + MESH#0 + RIG1#0)");
    unsigned char tag[4];
    uint32_t idx, len;
    const unsigned char *mesh_payload = NULL, *rig_payload = NULL;
    size_t mesh_len = 0, rig_len = 0;
    int r_mesh = -1, r_rig = -1;
    for (int i = 0; i < n; i++) {
        rc = pak_region((uint32_t)i, tag, &idx, &len);
        chk(rc == 0, "pak_region(%d) served", i);
        const unsigned char *p = region_ptr((uint32_t)i);
        chk(p != NULL, "region_ptr(%d) served", i);
        if (i == 0) {
            chk(memcmp(tag, "LMAN", 4) == 0 && idx == 0, "region 0 = LMAN#0");
        } else if (i == 1) {
            chk(memcmp(tag, "MESH", 4) == 0 && idx == 0, "region 1 = MESH#0");
            mesh_payload = p; mesh_len = len; r_mesh = 1;
        } else if (i == 2) {
            chk(memcmp(tag, "RIG1", 4) == 0 && idx == 0,
                "region 2 = RIG1#0 — THE PAIRING LAW (the rig rides the mesh's own ordinal)");
            rig_payload = p; rig_len = len; r_rig = 1;
        }
    }
    chk(mesh_count() == 1, "mesh_count == 1 (RIG1 is NOT a MESH region — the runtime skips it)");
    chk(mesh_vert_count(0) == 8, "MESH vert count == 8 (nothing welds)");
    chk(mesh_tri_count(0) == 6, "MESH tri count == 6");

    printf("== the MESH half (the standing FGM1 contract) ==\n");
    chk(mesh_len >= 36 && memcmp(mesh_payload, "FGM1", 4) == 0, "FGM1 magic");
    uint32_t nv_mesh = u32le(mesh_payload + 4);
    chk(nv_mesh == 8, "FGM1 header vert count == 8");
    float bb_min[3], bb_ext[3];
    for (int k = 0; k < 3; k++) bb_min[k] = f32le(mesh_payload + 12 + 4 * k);
    for (int k = 0; k < 3; k++) bb_ext[k] = f32le(mesh_payload + 24 + 4 * k);
    float srv_min[3], srv_ext[3];
    chk(mesh_bbox(0, srv_min, srv_ext) == 0, "lila_pak_mesh_bbox served");
    chk(srv_min[0] == bb_min[0] && srv_min[1] == bb_min[1] && srv_ext[0] == bb_ext[0],
        "the served bbox matches the header");

    printf("== the RIG1 half ==\n");
    chk(rig_len >= 12 && memcmp(rig_payload, "RIG1", 4) == 0, "RIG1 magic");
    uint32_t nj = u32le(rig_payload + 4);
    uint32_t nv_rig = u32le(rig_payload + 8);
    chk(nj == 3, "joint count == 3");
    chk(nv_rig == nv_mesh, "THE CROSS-SECTION LAW: RIG1.vert_count == MESH.vert_count");
    const unsigned char *o = rig_payload + 12;
    /* the chassis */
    chk(i32le(o) == -1 && i32le(o + 4) == 0 && i32le(o + 8) == 1,
        "parents == [-1, 0, 1] (the parents-first chain)");
    o += 12;
    const float ibm_want[3][3] = {
        {0, 0, 0},    /* node0 root: identity */
        {-2, 0, 0},   /* node1: translate(-2,0,0) */
        {-2, -2, 0},  /* node2: translate(-2,-2,0) */
    };
    for (int j = 0; j < 3; j++) {
        const unsigned char *m = o + 64 * j;
        chk(f32le(m) == 1.0f && f32le(m + 20) == 1.0f && f32le(m + 40) == 1.0f && f32le(m + 60) == 1.0f,
            "IBM %d rotation block is identity (cells 0/5/10/15)", j);
        chk(f32le(m + 48) == ibm_want[j][0] && f32le(m + 52) == ibm_want[j][1] &&
                f32le(m + 56) == ibm_want[j][2],
            "IBM %d translation in cells 12/13/14 (column-major, no transpose)", j);
    }
    o += 3 * 64;
    const float rtr_want[3][3] = {{0, 0, 0}, {2, 0, 0}, {0, 2, 0}};
    for (int j = 0; j < 3; j++) {
        chk(f32le(o + 12 * j) == rtr_want[j][0] && f32le(o + 12 * j + 4) == rtr_want[j][1] &&
                f32le(o + 12 * j + 8) == rtr_want[j][2],
            "rest TR %d", j);
    }
    o += 3 * 12;
    for (int j = 0; j < 3; j++) {
        chk(f32le(o + 16 * j) == 0 && f32le(o + 16 * j + 4) == 0 && f32le(o + 16 * j + 8) == 0 &&
                f32le(o + 16 * j + 12) == 1,
            "rest RQ %d == (0,0,0,1)", j);
    }
    o += 3 * 16;
    chk((size_t)(o - rig_payload) + nv_rig * 12 == rig_len,
        "RIG1 exact length (the trailer-free layout)");

    printf("== the influence rows (the ride + the pairing) ==\n");
    const unsigned char *verts = mesh_verts(0);
    chk(verts != NULL, "mesh_verts served");
    for (uint32_t i = 0; i < nv_rig; i++) {
        const unsigned char *row = o + 12 * i;
        const unsigned char *v = verts + 12 * i;
        /* identify the packed vert by its dequantized position (the FGM1
         * recipe; the quantization error is ~1e-4 world, the verts are 2+
         * apart — unambiguous) */
        float p[3];
        int16_t q[3] = {i16le(v), i16le(v + 2), i16le(v + 4)};
        for (int k = 0; k < 3; k++)
            p[k] = bb_min[k] + (float)q[k] / 32767.0f * bb_ext[k];
        int best = -1;
        float bestd = 1e9;
        for (int s = 0; s < 8; s++) {
            float d = 0;
            for (int k = 0; k < 3; k++) {
                float dd = p[k] - SRC_POS[s][k];
                d += dd * dd;
            }
            if (d < bestd) { bestd = d; best = s; }
        }
        chk(bestd < 1e-3, "packed vert %u identified (src v%d, err %.2e)", i, best, bestd);
        int jj[4] = {row[0], row[1], row[2], row[3]};
        int ww[4] = {u16le(row + 4), u16le(row + 6), u16le(row + 8), u16le(row + 10)};
        int ok = 1;
        for (int k = 0; k < 4; k++) {
            if (jj[k] != WANT_J[best][k] || ww[k] != WANT_W[best][k]) ok = 0;
        }
        chk(ok, "row %u (src v%d) == the hand-derived influence (%d,%d,%d,%d | %d,%d,%d,%d)",
            i, best, jj[0], jj[1], jj[2], jj[3], ww[0], ww[1], ww[2], ww[3]);
        chk(ww[0] + ww[1] + ww[2] + ww[3] == 256, "row %u sums to 256 EXACT", i);
    }

    printf("== the loud contract (the tamper refusal) ==\n");
    /* flip one byte inside the RIG1 region of a COPY — the per-region
     * sha256 lock must refuse the WHOLE load, by name */
    unsigned char *tampered = malloc(pak_len);
    memcpy(tampered, pak, pak_len);
    /* region 2's payload offset: read from the TOC (row 2 at 48 + 2*48) */
    uint32_t roff = u32le(pak + 48 + 2 * 48 + 8);
    tampered[roff + 20] ^= 0xFF;
    rc = pak_load(tampered, pak_len);
    chk(rc == -8, "a tampered RIG1 payload refuses the load (-8), got %d", rc);
    char nm[128];
    errname(-8, nm, sizeof nm);
    chk(strstr(nm, "digest") != NULL, "the error renders BY NAME: %s", nm);
    chk(region_count() == -1, "a failed load installs NOTHING");
    free(tampered);
    /* the clean reload restores */
    rc = pak_load(pak, pak_len);
    chk(rc == 3, "the clean reload restores the views");
    pak_clear();

    free(pak);
    printf("rig_probe: %d checks, %d failures\n", checks, fails);
    return fails ? 1 : 0;
}

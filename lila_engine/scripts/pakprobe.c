/* pakprobe.c — the v49 runtime pack proof (the P26.1 rung).
 *
 * THE CLAIM: the .lilapak the COMPILER seals is consumable end-to-end
 * through the ENGINE's C ABI — verify, then serve — with zero host
 * parsing of the container, against the COMMITTED liblila_c.so:
 *
 *   1. THE REGION MANIFEST — 10 regions: LMAN + every forgepack
 *      section in directory order; region 0's bytes ARE the committed
 *      game.lilamanifest; every section region's bytes ARE the loose
 *      game.forgepack's payload (the two-door claim, runtime side:
 *      one forge, one set of section bytes, two containers).
 *   2. THE VIEWS — both meshes served with hand-derived counts
 *      (lattice 353/512/8 meshlets/0 LODs, beads 88/128/2/1), the
 *      meshlet tri/vert tiling sums, indices in range, finite bounds.
 *   3. THE DEQUANT RECIPE — beads is fully dyadic: bbox exact
 *      ((0,0,0) .. extent (1/16, 1/16, 6/256)), every dequantized
 *      vert q -> bb_min + q/32767 * bb_extent lands on a source OBJ
 *      position (i/128, j/128, ((i*j)%7)/256) within 1e-4, all 81
 *      source positions covered, the origin vert's q cells are
 *      EXACTLY (0,0,0).
 *   4. THE ZERO-COPY contract — every served pointer inside the
 *      borrowed buffer.
 *   5. THE LOUD CONTRACT — the 27-code ledger named; a tampered
 *      payload fires -8 BY NAME, a tampered TOC fires -6, a failed
 *      load installs NOTHING.
 *   6. THE PAIRING — the LMAN region pins the cart's sha256; the
 *      probe hashes the cart in C and finds its own hex inside the
 *      manifest bytes (the lock chain's last link, host-verified).
 *   7. THE CART-LOAD RESET — lila_init clears the plane (the texmap
 *      rule: the pak's manifest pins the PREVIOUS cart); a reload
 *      re-installs; lila_pak_clear drops it.
 *
 * Build+run from the repo root (the v49 negtest calls this):
 *   cc -O2 -o /tmp/pakprobe scripts/pakprobe.c -lm -ldl \
 *     && /tmp/pakprobe . demo/forge_pak/pak_demo.libyte \
 *          demo/forge_pak/game.lilapak
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdlib.h>

/* the served view rows (lila.h ABI 7 — byte-for-byte the FGM1 forms) */
typedef struct {
    uint32_t tri_first, tri_count, vert_first, vert_count;
    float center[3], radius;
} PakMeshlet; /* 32B */
typedef struct {
    uint32_t first_id, n_ids;
    float max_error, center[3], radius;
} PakLod; /* 28B */

typedef int (*init_fn)(const unsigned char *, size_t);
typedef int (*i32_fn)(void);
typedef int (*i32_fn_u32)(uint32_t);
typedef const unsigned char *(*ptr_fn_u32)(uint32_t);
typedef const uint32_t *(*u32ptr_fn_u32)(uint32_t);
typedef int (*pak_load_fn)(const unsigned char *, size_t);
typedef void (*clear_fn)(void);
typedef int (*pak_region_fn)(uint32_t, unsigned char *, uint32_t *, uint32_t *);
typedef int (*bbox_fn)(uint32_t, float *, float *);
typedef int (*errname_fn)(int32_t, char *, uint32_t);
typedef const PakMeshlet *(*ml_fn_u32)(uint32_t);
typedef const PakLod *(*lod_fn_u32)(uint32_t);

static int fails = 0;
static int checks = 0;

static void chk(int cond, const char *what) {
    checks++;
    if (!cond) {
        printf("  FAIL: %s\n", what);
        fails++;
    } else {
        printf("  ok: %s\n", what);
    }
}

/* ---- SHA-256 in C (the pairing link; mirrors pak.rs's raw form) ---- */
static const uint32_t K[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2 };

static uint32_t ror(uint32_t v, int n) { return (v >> n) | (v << (32 - n)); }

static void sha256_c(const unsigned char *p, size_t n, unsigned char out[32]) {
    uint32_t h[8] = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                     0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
    size_t len = n + 1;
    while (len % 64 != 56) len++;
    unsigned char *msg = calloc(len + 8, 1);
    memcpy(msg, p, n);
    msg[n] = 0x80;
    uint64_t bits = (uint64_t)n * 8;
    for (int i = 0; i < 8; i++) msg[len + i] = (unsigned char)(bits >> (56 - 8 * i));
    len += 8;
    for (size_t c = 0; c < len; c += 64) {
        uint32_t w[64];
        for (int i = 0; i < 16; i++)
            w[i] = ((uint32_t)msg[c + 4*i] << 24) | ((uint32_t)msg[c + 4*i + 1] << 16) |
                   ((uint32_t)msg[c + 4*i + 2] << 8) | (uint32_t)msg[c + 4*i + 3];
        for (int i = 16; i < 64; i++) {
            uint32_t s0 = ror(w[i-15], 7) ^ ror(w[i-15], 18) ^ (w[i-15] >> 3);
            uint32_t s1 = ror(w[i-2], 17) ^ ror(w[i-2], 19) ^ (w[i-2] >> 10);
            w[i] = w[i-16] + s0 + w[i-7] + s1;
        }
        uint32_t a=h[0], b=h[1], c2=h[2], d=h[3], e=h[4], f=h[5], g=h[6], hh=h[7];
        for (int i = 0; i < 64; i++) {
            uint32_t s1 = ror(e, 6) ^ ror(e, 11) ^ ror(e, 25);
            uint32_t ch = (e & f) ^ (~e & g);
            uint32_t t1 = hh + s1 + ch + K[i] + w[i];
            uint32_t s0 = ror(a, 2) ^ ror(a, 13) ^ ror(a, 22);
            uint32_t maj = (a & b) ^ (a & c2) ^ (b & c2);
            uint32_t t2 = s0 + maj;
            hh = g; g = f; f = e; e = d + t1; d = c2; c2 = b; b = a; a = t1 + t2;
        }
        h[0]+=a; h[1]+=b; h[2]+=c2; h[3]+=d; h[4]+=e; h[5]+=f; h[6]+=g; h[7]+=hh;
    }
    free(msg);
    for (int i = 0; i < 8; i++) {
        out[4*i]   = (unsigned char)(h[i] >> 24);
        out[4*i+1] = (unsigned char)(h[i] >> 16);
        out[4*i+2] = (unsigned char)(h[i] >> 8);
        out[4*i+3] = (unsigned char)(h[i]);
    }
}

static unsigned char *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); return NULL; }
    /* 16-byte aligned (the pointer-overlay contract; malloc'd blocks
     * qualify — exactly the host pattern the header documents) */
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

int main(int argc, char **argv) {
    const char *root = argc > 1 ? argv[1] : ".";
    const char *cart_rel = argc > 2 ? argv[2] : "demo/forge_pak/pak_demo.libyte";
    const char *pak_rel = argc > 3 ? argv[3] : "demo/forge_pak/game.lilapak";
    char so[512], cart_path[1024], pak_path[1024], man_path[1024], fgp_path[1024];
    snprintf(so, sizeof so, "%s/runtime/liblila_c.so", root);
    snprintf(cart_path, sizeof cart_path, "%s/%s", root, cart_rel);
    snprintf(pak_path, sizeof pak_path, "%s/%s", root, pak_rel);
    snprintf(man_path, sizeof man_path, "%s/demo/forge_pak/game.lilamanifest", root);
    snprintf(fgp_path, sizeof fgp_path, "%s/demo/forge_pak/game.forgepack", root);

    /* ---- boot the committed engine ---- */
    void *h = dlopen(so, RTLD_NOW);
    if (!h) { printf("dlopen failed: %s\n", dlerror()); return 2; }
    init_fn lila_init = (init_fn)dlsym(h, "lila_init");
    i32_fn abi = (i32_fn)dlsym(h, "lila_abi_version");
    pak_load_fn pak_load = (pak_load_fn)dlsym(h, "lila_pak_load");
    clear_fn pak_clear = (clear_fn)dlsym(h, "lila_pak_clear");
    i32_fn region_count = (i32_fn)dlsym(h, "lila_pak_region_count");
    pak_region_fn pak_region = (pak_region_fn)dlsym(h, "lila_pak_region");
    ptr_fn_u32 region_ptr = (ptr_fn_u32)dlsym(h, "lila_pak_region_ptr");
    i32_fn mesh_count = (i32_fn)dlsym(h, "lila_pak_mesh_count");
    i32_fn_u32 mesh_region = (i32_fn_u32)dlsym(h, "lila_pak_mesh_region");
    i32_fn_u32 mesh_vert_count = (i32_fn_u32)dlsym(h, "lila_pak_mesh_vert_count");
    ptr_fn_u32 mesh_verts = (ptr_fn_u32)dlsym(h, "lila_pak_mesh_verts");
    i32_fn_u32 mesh_tri_count = (i32_fn_u32)dlsym(h, "lila_pak_mesh_tri_count");
    u32ptr_fn_u32 mesh_indices = (u32ptr_fn_u32)dlsym(h, "lila_pak_mesh_indices");
    i32_fn_u32 mesh_meshlet_count = (i32_fn_u32)dlsym(h, "lila_pak_mesh_meshlet_count");
    ml_fn_u32 mesh_meshlets = (ml_fn_u32)dlsym(h, "lila_pak_mesh_meshlets");
    i32_fn_u32 mesh_lod_count = (i32_fn_u32)dlsym(h, "lila_pak_mesh_lod_count");
    lod_fn_u32 mesh_lods = (lod_fn_u32)dlsym(h, "lila_pak_mesh_lods");
    u32ptr_fn_u32 mesh_lod_ids = (u32ptr_fn_u32)dlsym(h, "lila_pak_mesh_lod_ids");
    bbox_fn mesh_bbox = (bbox_fn)dlsym(h, "lila_pak_mesh_bbox");
    errname_fn err_name = (errname_fn)dlsym(h, "lila_pak_error_name");
    if (!lila_init || !pak_load || !pak_clear || !region_count || !pak_region ||
        !region_ptr || !mesh_count || !mesh_region || !mesh_vert_count || !mesh_verts ||
        !mesh_tri_count || !mesh_indices || !mesh_meshlet_count || !mesh_meshlets ||
        !mesh_lod_count || !mesh_lods || !mesh_lod_ids || !mesh_bbox || !err_name || !abi) {
        printf("missing lila_pak_* ABI symbols (liblila_c.so predates v49?)\n");
        return 2;
    }
    chk(abi() == 8, "the committed .so carries ABI 8 (v74: the mosaic feed; 7 was the pak surface)");

    /* ---- the fixtures ---- */
    size_t pak_len = 0, man_len = 0, fgp_len = 0, cart_len = 0;
    unsigned char *pak = read_file(pak_path, &pak_len);
    unsigned char *man = read_file(man_path, &man_len);
    unsigned char *fgp = read_file(fgp_path, &fgp_len);
    unsigned char *cart = read_file(cart_path, &cart_len);
    if (!pak || !man || !fgp || !cart) {
        printf("cannot read fixtures (%s / %s / %s / %s — build the cart first)\n",
               pak_path, man_path, fgp_path, cart_path);
        return 2;
    }

    /* ---- 1. the load + the region manifest ---- */
    int rc = pak_load(pak, pak_len);
    chk(rc == 10, "lila_pak_load returns the region count (10)");
    static const char *TAGS[10] =
        {"LMAN","PALT","BANK","TSDF","TNRM","ATL1","ATLS","PGXS","MESH","MESH"};
    for (int i = 0; i < 10; i++) {
        unsigned char tag[4]; uint32_t idx = 0, len = 0;
        chk(pak_region((uint32_t)i, tag, &idx, &len) == 0, "region row served");
        char t[5] = {tag[0], tag[1], tag[2], tag[3], 0};
        char what[64];
        snprintf(what, sizeof what, "region %d tag %s (directory order)", i, TAGS[i]);
        chk(strcmp(t, TAGS[i]) == 0, what);
    }
    /* region 0 IS the committed manifest, byte for byte */
    {
        uint32_t idx = 0, len = 0; unsigned char tag[4];
        pak_region(0, tag, &idx, &len);
        const unsigned char *p = region_ptr(0);
        chk(len == (uint32_t)man_len && memcmp(p, man, len) == 0,
            "region 0 (LMAN) == the committed game.lilamanifest bytes");
    }
    /* the two-door claim, runtime side: every section region == the FGP1
     * section payload, walked independently here */
    {
        uint32_t n_sec = u32le(fgp + 4);
        chk(n_sec == 9, "the loose forgepack carries 9 sections");
        size_t data_off = 8 + (size_t)n_sec * 12;
        int all_eq = 1;
        for (uint32_t s = 0; s < n_sec; s++) {
            size_t to = 8 + (size_t)s * 12;
            size_t len = u32le(fgp + to + 8);
            unsigned char tag[4]; uint32_t idx = 0, rlen = 0;
            pak_region(s + 1, tag, &idx, &rlen);
            const unsigned char *p = region_ptr(s + 1);
            if (memcmp(tag, fgp + to, 4) != 0 || rlen != (uint32_t)len ||
                memcmp(p, fgp + data_off, len) != 0) {
                all_eq = 0;
            }
            data_off += len;
        }
        chk(all_eq, "every pak region 1..9 == its FGP1 section payload (two doors, one set of bytes)");
    }

    /* ---- 2. the served views: counts, tiling, ranges ---- */
    chk(mesh_count() == 2, "two MESH regions served as meshes");
    chk(mesh_region(0) == 8 && mesh_region(1) == 9, "mesh ordinals map to their regions");
    chk(mesh_vert_count(0) == 353, "lattice: 353 welded verts");
    chk(mesh_tri_count(0) == 512, "lattice: 512 tris");
    chk(mesh_meshlet_count(0) == 8, "lattice: 8 meshlets");
    chk(mesh_lod_count(0) == 0 && mesh_lods(0) == NULL && mesh_lod_ids(0) == NULL,
        "lattice: 0 LOD levels (full detail)");
    chk(mesh_vert_count(1) == 88, "beads: 88 welded verts (81 positions, normal-split)");
    chk(mesh_tri_count(1) == 128, "beads: 128 tris");
    chk(mesh_meshlet_count(1) == 2, "beads: 2 meshlets");
    chk(mesh_lod_count(1) == 1, "beads: 1 LOD level");

    for (int m = 0; m < 2; m++) {
        char what[80];
        uint32_t nt = (uint32_t)mesh_tri_count(m);
        uint32_t nv = (uint32_t)mesh_vert_count(m);
        uint32_t nml = (uint32_t)mesh_meshlet_count(m);
        const PakMeshlet *ml = mesh_meshlets((uint32_t)m);
        uint64_t tri_sum = 0, vert_sum = 0;
        int finite = 1, in_range = 1;
        for (uint32_t k = 0; k < nml; k++) {
            tri_sum += ml[k].tri_count;
            vert_sum += ml[k].vert_count;
            if (!isfinite(ml[k].center[0]) || !isfinite(ml[k].center[1]) ||
                !isfinite(ml[k].center[2]) || !isfinite(ml[k].radius) || ml[k].radius < 0)
                finite = 0;
            if ((uint64_t)ml[k].tri_first + ml[k].tri_count > nt) in_range = 0;
            if ((uint64_t)ml[k].vert_first + ml[k].vert_count > nv) in_range = 0;
        }
        snprintf(what, sizeof what, "mesh %d: meshlet tri ranges tile [%u]", m, nt);
        chk(tri_sum == nt, what);
        snprintf(what, sizeof what, "mesh %d: meshlet vert ranges tile [%u]", m, nv);
        chk(vert_sum == nv, what);
        snprintf(what, sizeof what, "mesh %d: meshlet bounds finite", m);
        chk(finite, what);
        snprintf(what, sizeof what, "mesh %d: meshlet ranges in bounds", m);
        chk(in_range, what);
        /* indices all < n_verts */
        const uint32_t *ix = mesh_indices((uint32_t)m);
        int ix_ok = 1;
        for (uint32_t t = 0; t < nt * 3; t++) if (ix[t] >= nv) ix_ok = 0;
        snprintf(what, sizeof what, "mesh %d: every index < n_verts", m);
        chk(ix_ok, what);
        /* zero-copy: the vert rows live inside the borrowed buffer */
        const unsigned char *vx = mesh_verts((uint32_t)m);
        snprintf(what, sizeof what, "mesh %d: vert table inside the borrowed buffer", m);
        chk(vx >= pak && vx + (size_t)nv * 12 <= pak + pak_len, what);
        snprintf(what, sizeof what, "mesh %d: meshlet table inside the borrowed buffer", m);
        chk((const unsigned char *)ml >= pak &&
            (const unsigned char *)(ml + nml) <= pak + pak_len, what);
    }

    /* ---- 3. the dequant recipe on beads (fully dyadic) ---- */
    {
        float bmin[3], bext[3];
        chk(mesh_bbox(1, bmin, bext) == 0, "beads bbox served");
        chk(bmin[0] == 0.0f && bmin[1] == 0.0f && bmin[2] == 0.0f,
            "beads bb_min == (0,0,0) exactly");
        chk(bext[0] == 0.0625f && bext[1] == 0.0625f && bext[2] == 0.0234375f,
            "beads bb_extent == (8/128, 8/128, 6/256) exactly");
        /* the 81 source positions: (i/128, j/128, ((i*j)%7)/256) */
        static float src[81][3];
        for (int j = 0; j <= 8; j++)
            for (int i = 0; i <= 8; i++) {
                src[j * 9 + i][0] = (float)i / 128.0f;
                src[j * 9 + i][1] = (float)j / 128.0f;
                src[j * 9 + i][2] = (float)((i * j) % 7) / 256.0f;
            }
        const unsigned char *vx = mesh_verts(1);
        uint32_t nv = (uint32_t)mesh_vert_count(1);
        int all_on_src = 1, covered[81] = {0}, origin_exact = 0;
        for (uint32_t v = 0; v < nv; v++) {
            const int16_t *q = (const int16_t *)(vx + (size_t)v * 12);
            float p[3];
            for (int k = 0; k < 3; k++)
                p[k] = bmin[k] + (float)q[k] / 32767.0f * bext[k];
            int hit = -1;
            for (int s = 0; s < 81; s++) {
                if (fabsf(p[0] - src[s][0]) < 1e-4f &&
                    fabsf(p[1] - src[s][1]) < 1e-4f &&
                    fabsf(p[2] - src[s][2]) < 1e-4f) { hit = s; break; }
            }
            if (hit < 0) all_on_src = 0;
            else covered[hit] = 1;
            if (q[0] == 0 && q[1] == 0 && q[2] == 0) origin_exact = 1;
        }
        chk(all_on_src, "every dequantized beads vert lands on a source position (<1e-4)");
        int all_cov = 1;
        for (int s = 0; s < 81; s++) if (!covered[s]) all_cov = 0;
        chk(all_cov, "all 81 source positions covered by the welded verts");
        chk(origin_exact, "the origin vert's q cells are EXACTLY (0,0,0)");
        /* the LOD ladder: one level, both meshlets, merge order */
        const PakLod *lods = mesh_lods(1);
        const uint32_t *ids = mesh_lod_ids(1);
        chk(lods[0].n_ids == 2 && ids[0] == 0 && ids[1] == 1,
            "beads LOD0 lists both meshlets in merge order");
        chk(lods[0].first_id == 0 && lods[0].max_error >= 0.0f &&
            isfinite(lods[0].radius) && lods[0].radius >= 0.0f,
            "beads LOD row well-formed (first_id 0, finite bounds)");
    }

    /* ---- 4. the loud contract: the ledger + the tamper fires ---- */
    {
        char buf[128];
        int all_named = 1;
        for (int32_t code = -1; code >= -27; code--)
            if (err_name(code, buf, sizeof buf) < 0) all_named = 0;
        chk(all_named, "all 27 error codes have names");
        err_name(-8, buf, sizeof buf);
        chk(strcmp(buf, "pak: region digest mismatch (tampered payload)") == 0,
            "code -8 renders its exact contract text");
        chk(err_name(0, buf, sizeof buf) == -1, "unknown codes render nothing (-1)");
    }
    {
        /* payload tamper -> region digest, NOTHING installed. The flip
         * lands inside region 1's payload (PALT) — offset derived from
         * the SERVED pointer, not hand-computed */
        unsigned char *bad = aligned_alloc(16, (pak_len + 15) & ~(size_t)15);
        memcpy(bad, pak, pak_len);
        size_t r1_off = (size_t)(region_ptr(1) - pak);
        bad[r1_off] ^= 0xFF;
        chk(pak_load(bad, pak_len) == -8, "a tampered payload byte fires -8 (region digest)");
        chk(region_count() == -1, "a failed load installs NOTHING (count -1)");
        free(bad);
        /* TOC tamper -> the header digest */
        unsigned char *bad2 = aligned_alloc(16, (pak_len + 15) & ~(size_t)15);
        memcpy(bad2, pak, pak_len);
        bad2[48 + 48 + 8] ^= 1; /* region 1's offset low byte, inside the TOC */
        chk(pak_load(bad2, pak_len) == -6, "a tampered TOC byte fires -6 (TOC digest)");
        chk(region_count() == -1, "the TOC fire also installs nothing");
        free(bad2);
        /* reload the good pak for the remaining proofs */
        chk(pak_load(pak, pak_len) == 10, "the good pak reloads");
    }

    /* ---- 5. the pairing: LMAN pins the cart's sha256 ---- */
    {
        unsigned char d[32];
        sha256_c(cart, cart_len, d);
        char hex[65];
        for (int i = 0; i < 32; i++) snprintf(hex + 2 * i, 3, "%02x", d[i]);
        const unsigned char *lm = region_ptr(0);
        uint32_t idx = 0, len = 0; unsigned char tag[4];
        pak_region(0, tag, &idx, &len);
        /* sha256_c self-check first (FIPS vector) */
        unsigned char vd[32];
        sha256_c((const unsigned char *)"abc", 3, vd);
        char vhex[65];
        for (int i = 0; i < 32; i++) snprintf(vhex + 2 * i, 3, "%02x", vd[i]);
        chk(strcmp(vhex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") == 0,
            "the probe's sha256 matches the FIPS vector");
        chk(memmem(lm, len, hex, 64) != NULL,
            "the manifest region carries THIS cart's sha256 hex (the pairing link)");
    }

    /* ---- 6. the cart-load reset (the texmap rule) ---- */
    {
        chk(lila_init(cart, cart_len) == 0, "the paired cart inits");
        chk(region_count() == -1, "a cart load CLEARS the pak plane (the texmap rule)");
        chk(pak_load(pak, pak_len) == 10, "the pak re-installs after the new cart");
        pak_clear();
        chk(region_count() == -1, "lila_pak_clear drops the load");
    }

    free(pak); free(man); free(fgp); free(cart);
    printf("\npakprobe: %d checks, %d failures — %s\n", checks, fails,
           fails ? "FAIL" : "ALL GREEN");
    return fails ? 1 : 0;
}

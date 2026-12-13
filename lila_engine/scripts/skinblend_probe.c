/* skinblend_probe.c — the v47 runtime cell proof (the skinned-door rung).
 *
 * THE CLAIM: the imported rig's posed cells are HAND-DERIVABLE — the
 * standing v12 vocabulary (quat_aa/m4qt/m4mul/skinv) plus the documented
 * DSL blend (a fixed mul per active influence, plain adds) reproduce the
 * exact Q24.8 algebra:
 *
 *   frame F (pose runs with tick = F-1; dx = tick * 64 cells on joint 0):
 *     verts 0,1 (w=256 on j0):   x = bind.x + 64*(F-1)   (rigid, exact add)
 *     verts 2,3 (w=128+128 j0/j1): x = bind.x + 32*(F-1)   (the BLEND class:
 *                                  (128*(bind+dx))>>8 + (128*bind)>>8)
 *     verts 4,5 (w=256 on j1):   x = bind.x               (the static control)
 *   y/z never move (the pose is a pure x translation).
 *
 * This proves the WHOLE chain at runtime: the glTF decode (JOINTS_0/
 * WEIGHTS_0/IBM), the Q0.8-of-256 landing (sum==256 exact), the IBM's
 * column-major cell-for-cell layout (m4mul/skinv consume it untransposed),
 * and the blend algebra — against the COMMITTED liblila_c.so, zero engine
 * bytes, zero host bytes.
 *
 * Build+run from the repo root (the v46 negtest calls this):
 *   cc -O2 -o /tmp/skinblend_probe scripts/skinblend_probe.c -ldl \
 *     && /tmp/skinblend_probe . demo/forge_skin/skin_blend.libyte
 */
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

typedef int (*init_fn)(const unsigned char *, size_t);
typedef void (*frame_fn)(void);
typedef unsigned (* u32_fn)(void);
typedef int (*i32_fn_u32)(unsigned);

static int fails = 0;

static void chk(int cond, const char *what) {
    if (!cond) {
        printf("  FAIL: %s\n", what);
        fails++;
    } else {
        printf("  ok: %s\n", what);
    }
}

int main(int argc, char **argv) {
    const char *root = argc > 1 ? argv[1] : ".";
    const char *cart = argc > 2 ? argv[2]
        : "demo/forge_skin/skin_blend.libyte";
    char so[512], cart_path[1024];
    snprintf(so, sizeof so, "%s/runtime/liblila_c.so", root);
    snprintf(cart_path, sizeof cart_path, "%s/%s", root, cart);

    void *h = dlopen(so, RTLD_NOW);
    if (!h) { printf("dlopen failed: %s\n", dlerror()); return 2; }
    init_fn lila_init = (init_fn)dlsym(h, "lila_init");
    frame_fn lila_frame = (frame_fn)dlsym(h, "lila_frame");
    u32_fn lila_array_count = (u32_fn)dlsym(h, "lila_array_count");
    i32_fn_u32 lila_array_cells = (i32_fn_u32)dlsym(h, "lila_array_cells");
    typedef const unsigned char *(*ptr_fn)(unsigned);
    ptr_fn lila_array_ptr = (ptr_fn)dlsym(h, "lila_array_ptr");
    if (!lila_init || !lila_frame || !lila_array_count ||
        !lila_array_cells || !lila_array_ptr) {
        printf("missing ABI symbols\n");
        return 2;
    }

    FILE *f = fopen(cart_path, "rb");
    if (!f) { printf("cannot open %s\n", cart_path); return 2; }
    static unsigned char buf[1 << 20];
    size_t n = fread(buf, 1, sizeof buf, f);
    fclose(f);
    if (lila_init(buf, n) != 0) { printf("lila_init rejected the cart\n"); return 2; }

    /* find the rig arrays by UNIQUE capacity:
     *   strip = 18 (6 verts x 3), strip_jw = 48 (6 x 8), strip_ibm = 32 */
    unsigned n_arrs = lila_array_count();
    int strip = -1, jw = -1;
    for (unsigned a = 0; a < n_arrs; a++) {
        int cells = lila_array_cells(a);
        if (cells == 18) strip = (int)a;
        if (cells == 48) jw = (int)a;
    }
    if (strip < 0 || jw < 0) {
        printf("rig arrays not found (n_arrs=%u)\n", n_arrs);
        return 2;
    }
    printf("rig: strip array id %d, jw array id %d (n_arrs=%u)\n", strip, jw, n_arrs);

    /* the baked jw row (never mutates): per-vertex [j0..j3, w0..w3] —
     * the Q0.8-of-256 landing, sum==256 exact, verts 2/3 the 128/128 blend */
    {
        const unsigned char *p = lila_array_ptr((unsigned)jw);
        const int *cells = (const int *)p;
        int v, ok = 1;
        for (v = 0; v < 6; v++) {
            int sum = cells[v * 8 + 4] + cells[v * 8 + 5]
                    + cells[v * 8 + 6] + cells[v * 8 + 7];
            if (sum != 256) { printf("  vert %d weights sum %d != 256\n", v, sum); ok = 0; }
        }
        chk(ok, "every vertex's weights sum to 256 exactly (Q0.8-of-256)");
        chk(cells[2 * 8 + 4] == 128 && cells[2 * 8 + 5] == 128,
            "vert 2 carries the 128/128 blend pair");
        chk(cells[0 * 8 + 0] == 0 && cells[0 * 8 + 4] == 256,
            "vert 0 rigid on joint 0 (w=256)");
        chk(cells[4 * 8 + 0] == 256 && cells[4 * 8 + 4] == 256,
            "vert 4 rigid on joint 1 (j cell = 1*256, w = 256)");
    }

    /* the posed cells at frames 1, 2, 5 — the hand-derived table:
     *   v0.x = -1024 + 64*(F-1)   v2.x = 32*(F-1)   v4.x = 1024
     * y/z stay at the bind values (v1.y=1024, v3.y=1024, v5.y=1024) */
    static const int frames[3] = { 1, 2, 5 };
    for (int fi = 0; fi < 3; fi++) {
        int F = frames[fi];
        /* run until frame F: F total lila_frame calls */
        static int done = 0;
        while (done < F) { lila_frame(); done++; }
        const unsigned char *p = lila_array_ptr((unsigned)strip);
        const int *cells = (const int *)p;
        int t = F - 1;                       /* tick during the pose */
        int x0 = -1024 + 64 * t;              /* rigid j0 */
        int x2 = 32 * t;                      /* the blend */
        int x4 = 1024;                        /* rigid j1 (static) */
        printf("frame %d:\n", F);
        chk(cells[0] == x0, "v0.x (rigid joint 0) exact");
        chk(cells[3] == x0, "v1.x (rigid joint 0) exact");
        chk(cells[6] == x2, "v2.x (the 128/128 blend) exact");
        chk(cells[9] == x2, "v3.x (the 128/128 blend) exact");
        chk(cells[12] == x4, "v4.x (joint 1 control) exact");
        chk(cells[15] == x4, "v5.x (joint 1 control) exact");
        chk(cells[1] == 0 && cells[2] == 0, "v0.y/z stay at bind");
        chk(cells[4] == 1024, "v1.y stays at bind (1024)");
        chk(cells[10] == 1024, "v3.y stays at bind (1024)");
        chk(cells[16] == 1024, "v5.y stays at bind (1024)");
        chk(cells[8] == 0 && cells[11] == 0 && cells[14] == 0 && cells[17] == 0,
            "the z plane stays at bind (0)");
    }

    printf(fails ? "SKINBLEND PROBE: %d FAILURES\n" : "SKINBLEND PROBE: ALL GREEN\n", fails);
    return fails ? 1 : 0;
}

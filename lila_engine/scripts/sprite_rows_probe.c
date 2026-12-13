/* sprite_rows_probe.c — the v42 PGX debug: dump the declared sprite rows
 * exactly as the browser's buildSpriteTab reads them (lila_sprite_count /
 * vert_count / verts), so the host-side bbox mapping and the batch token
 * can be checked against the derivation instrument's assumptions.
 *
 * Build+run:
 *   cc -O2 -o /tmp/sprite_rows_probe scripts/sprite_rows_probe.c -ldl
 *   /tmp/sprite_rows_probe <liblila_all.so> <cart.libyte>
 * Prints per sprite: nv, the vert rows (x,y,u,v,rgba,tok), the bbox, tok0.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

typedef int (*init_fn)(const unsigned char *, int);
typedef int (*count_fn)(void);
typedef int (*vcount_fn)(int);
typedef unsigned char *(*vptr_fn)(int);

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
    if (argc < 3) {
        fprintf(stderr, "usage: %s <liblila_all.so> <cart.libyte>\n", argv[0]);
        return 2;
    }
    void *so = dlopen(argv[1], RTLD_NOW);
    if (!so) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
    init_fn lila_init = (init_fn)dlsym(so, "lila_init");
    count_fn lila_sprite_count = (count_fn)dlsym(so, "lila_sprite_count");
    vcount_fn lila_sprite_vert_count = (vcount_fn)dlsym(so, "lila_sprite_vert_count");
    vptr_fn lila_sprite_verts = (vptr_fn)dlsym(so, "lila_sprite_verts");
    if (!lila_init || !lila_sprite_count || !lila_sprite_vert_count || !lila_sprite_verts) {
        fprintf(stderr, "dlsym: missing exports\n");
        return 2;
    }
    int len = 0;
    unsigned char *cart = slurp(argv[2], &len);
    if (!cart) return 2;
    if (lila_init(cart, len) != 0) { fprintf(stderr, "lila_init failed\n"); return 1; }
    int ns = lila_sprite_count();
    printf("sprites: %d\n", ns);
    for (int s = 0; s < ns; s++) {
        int nv = lila_sprite_vert_count(s);
        printf("sprite %d: nv=%d\n", s, nv);
        if (nv <= 0) continue;
        unsigned char *p = lila_sprite_verts(s);
        int bx0 = 32767, bx1 = -32768, by0 = 32767, by1 = -32768;
        for (int k = 0; k < nv; k++) {
            unsigned char *v = p + k * 14;
            short x = (short)(v[0] | (v[1] << 8));
            short y = (short)(v[2] | (v[3] << 8));
            unsigned u = v[4] | (v[5] << 8);
            unsigned vv = v[6] | (v[7] << 8);
            unsigned rgba = v[8] | (v[9] << 8) | (v[10] << 16) | ((unsigned)v[11] << 24);
            unsigned tok = v[12] | (v[13] << 8);
            printf("  [%d] x=%d y=%d u=%u v=%u rgba=%08x tok=%u\n", k, x, y, u, vv, rgba, tok);
            if (x < bx0) bx0 = x;
            if (x > bx1) bx1 = x;
            if (y < by0) by0 = y;
            if (y > by1) by1 = y;
        }
        unsigned tok0 = p[12] | (p[13] << 8);
        printf("  bbox: [%d,%d,%d,%d] bw=%d bh=%d tok0=%u (add=%u pat=%u)\n",
               bx0, by0, bx1, by1, bx1 - bx0, by1 - by0, tok0, tok0 & 1, (tok0 >> 1) & 3);
    }
    return 0;
}

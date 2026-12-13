/* tf_probe — dump the v23 fixture's typed-field registry + a spawn_from
 * scatter, to pin the REAL runtime order vs overlay_test.c's claim. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "lila.h"
#include "LilaInterop.h"

static uint8_t *read_file(const char *p, size_t *n) {
    FILE *f = fopen(p, "rb"); if (!f) return NULL;
    fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *b = malloc(sz); fread(b, 1, sz, f); fclose(f); *n = sz; return b;
}

int main(int argc, char **argv) {
    size_t len; uint8_t *blob = read_file(argv[1], &len);
    if (lila_init(blob, len) != 0) { printf("init failed\n"); return 1; }

    printf("TF registry (%d entries):\n", lila_tf_count());
    for (int i = 0; i < lila_tf_count(); i++) {
        printf("  tf %2d: ent=%d off=%2d bits=%2d vt=%d cold=%d\n", i,
               lila_tf_ent(i), lila_tf_off(i), lila_tf_bits(i),
               lila_tf_vt(i), lila_tf_cold(i));
    }

    /* spawn_from a fully-distinctive row, then read every tf */
    LilaDroneRow src = { .lila_meta = 0,
        .x = 64.0f, .y = -8.5f, .vx = 0.5f, .vy = 0.25f,
        .heat = -1234, .hp = 77, .wf = 3.25f,
        .kind = 5, .armed = 1, .spin = 4321 };
    if (lila_overlay_spawn_from(LILA_DRONE_TYPE, (const uint8_t *)&src, 1) != 1) {
        printf("spawn_from failed\n"); return 1;
    }
    int32_t idx = lila_next_live(0, 0);
    idx = lila_next_live(0, (uint32_t)idx + 1);
    idx = lila_next_live(0, (uint32_t)idx + 1);
    if (idx != 2) { printf("expected slot 2, got %d\n", idx); return 1; }
    const uint32_t h = lila_make_handle((uint32_t)lila_gen(0, 2), 2);
    for (int i = 0; i < 10; i++) {
        printf("  field_read(%d) = %d (0x%08X)\n", i, lila_field_read(i, h),
               (uint32_t)lila_field_read(i, h));
    }
    return 0;
}

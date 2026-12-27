/* Slice E7: AOT cart dispatcher + freestanding memcpy for wasm32.
 * lila_aot_call mirrors lila_aot_bridge.zig aot_invoke:
 *   - native table entry: run it and return 1 (caller pops the frame once);
 *   - Tier-1 / missing entry: lila_run_interpreted handles the frame pop
 *     itself, so return 0 and the caller must NOT pop again.
 */
#include <stdint.h>
#include <stddef.h>
#include "lila_aot.h"
#include "lila_aot_runtime.h"

void *memcpy(void *dst, const void *src, size_t n) {
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s = (const unsigned char *)src;
    while (n--) *d++ = *s++;
    return dst;
}

int lila_aot_call(int32_t fi, LilaState *st) {
    if (fi >= 0 && fi < (int32_t)lila_aot_table_len() && lila_aot_table[fi]) {
        lila_aot_table[fi](st);
        return 1;
    }
    lila_run_interpreted(st, fi);
    return 0;
}

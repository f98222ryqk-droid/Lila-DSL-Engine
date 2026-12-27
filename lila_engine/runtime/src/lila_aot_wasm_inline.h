/* Slice E7: inline hot leaf helpers for the wasm32 AOT cart build.
 *
 * The C emitter assumes a native toolchain can inline the tiny leaf helpers
 * behind its opcode macros.  In a wasm module each unresolved helper is an
 * out-of-line wasm call (no cross-language LTO), and the cart's hot JS
 * functions make millions of them per run.  These definitions mirror
 * ffast.zig / core.canonF32 exactly (NaN canonicalization, -0 fold for f32,
 * saturating conversions) so the bits are identical to the interpreter.
 * Included only by the wasm AOT build (see scripts/wasm_aot_build.py).
 */
#ifndef LILA_AOT_WASM_INLINE_H
#define LILA_AOT_WASM_INLINE_H
typedef union { float f; uint32_t u; } lila_f32_u;
typedef union { double f; uint64_t u; } lila_f64_u;

static inline uint32_t lila_i2f32(int32_t v) { lila_f32_u r; r.f = (float)v; return r.u; }
static inline int32_t lila_f322i(uint32_t b) { lila_f32_u x; x.u = b; float v = x.f; if (v != v) return 0; if (v >= 2147483648.0f) return 2147483647; if (v < -2147483648.0f) return (-2147483647 - 1); return (int32_t)v; }
static inline uint32_t lila_f32_add(uint32_t a, uint32_t b) { lila_f32_u x, y, r; x.u = a; y.u = b; r.f = x.f + y.f; if (r.f != r.f) return 0x7FC00000u; if (r.u == 0x80000000u) return 0; return r.u; }
static inline uint32_t lila_f32_sub(uint32_t a, uint32_t b) { lila_f32_u x, y, r; x.u = a; y.u = b; r.f = x.f - y.f; if (r.f != r.f) return 0x7FC00000u; if (r.u == 0x80000000u) return 0; return r.u; }
static inline uint32_t lila_f32_mul(uint32_t a, uint32_t b) { lila_f32_u x, y, r; x.u = a; y.u = b; r.f = x.f * y.f; if (r.f != r.f) return 0x7FC00000u; if (r.u == 0x80000000u) return 0; return r.u; }
static inline uint32_t lila_f32_div(uint32_t a, uint32_t b) { lila_f32_u x, y, r; x.u = a; y.u = b; r.f = x.f / y.f; if (r.f != r.f) return 0x7FC00000u; if (r.u == 0x80000000u) return 0; return r.u; }
static inline uint32_t lila_f32_sqrt(uint32_t a) { lila_f32_u x, r; x.u = a; r.f = __builtin_sqrtf(x.f); if (r.f != r.f) return 0x7FC00000u; if (r.u == 0x80000000u) return 0; return r.u; }
static inline int32_t lila_f32_eq(uint32_t a, uint32_t b) { lila_f32_u x, y; x.u = a; y.u = b; return x.f == y.f; }
static inline int32_t lila_f32_ne(uint32_t a, uint32_t b) { lila_f32_u x, y; x.u = a; y.u = b; return !(x.f == y.f); }
static inline int32_t lila_f32_lt(uint32_t a, uint32_t b) { lila_f32_u x, y; x.u = a; y.u = b; return x.f < y.f; }
static inline int32_t lila_f32_gt(uint32_t a, uint32_t b) { lila_f32_u x, y; x.u = a; y.u = b; return y.f < x.f; }
static inline int32_t lila_f32_le(uint32_t a, uint32_t b) { lila_f32_u x, y; x.u = a; y.u = b; return x.f <= y.f; }
static inline int32_t lila_f32_ge(uint32_t a, uint32_t b) { lila_f32_u x, y; x.u = a; y.u = b; return y.f <= x.f; }
static inline uint64_t lila_f64_add(uint64_t a, uint64_t b) { lila_f64_u x, y, r; x.u = a; y.u = b; r.f = x.f + y.f; if (r.f != r.f) return 0x7FF8000000000000ull; return r.u; }
static inline uint64_t lila_f64_sub(uint64_t a, uint64_t b) { lila_f64_u x, y, r; x.u = a; y.u = b; r.f = x.f - y.f; if (r.f != r.f) return 0x7FF8000000000000ull; return r.u; }
static inline uint64_t lila_f64_mul(uint64_t a, uint64_t b) { lila_f64_u x, y, r; x.u = a; y.u = b; r.f = x.f * y.f; if (r.f != r.f) return 0x7FF8000000000000ull; return r.u; }
static inline uint64_t lila_f64_div(uint64_t a, uint64_t b) { lila_f64_u x, y, r; x.u = a; y.u = b; r.f = x.f / y.f; if (r.f != r.f) return 0x7FF8000000000000ull; return r.u; }
static inline int32_t lila_f64_eq(uint64_t a, uint64_t b) { lila_f64_u x, y; x.u = a; y.u = b; return x.f == y.f; }
static inline int32_t lila_f64_ne(uint64_t a, uint64_t b) { lila_f64_u x, y; x.u = a; y.u = b; return !(x.f == y.f); }
static inline int32_t lila_f64_lt(uint64_t a, uint64_t b) { lila_f64_u x, y; x.u = a; y.u = b; return x.f < y.f; }
static inline int32_t lila_f64_gt(uint64_t a, uint64_t b) { lila_f64_u x, y; x.u = a; y.u = b; return y.f < x.f; }
static inline int32_t lila_f64_le(uint64_t a, uint64_t b) { lila_f64_u x, y; x.u = a; y.u = b; return x.f <= y.f; }
static inline int32_t lila_f64_ge(uint64_t a, uint64_t b) { lila_f64_u x, y; x.u = a; y.u = b; return y.f <= x.f; }
static inline uint64_t lila_i2f64(int32_t v) { lila_f64_u r; r.f = (double)v; return r.u; }
static inline int32_t lila_f642i(uint64_t b) { lila_f64_u x; x.u = b; double v = x.f; if (v != v) return 0; if (v >= 2147483648.0) return 2147483647; if (v <= -2147483649.0) return (-2147483647 - 1); return (int32_t)v; }
static inline uint64_t lila_f322f64(uint32_t b) { if ((b & 0x7F800000u) == 0x7F800000u && (b & 0x7FFFFFu) != 0) return (((uint64_t)(b >> 31)) << 63) | 0x7FF8000000000000ull; lila_f32_u x; lila_f64_u r; x.u = b; r.f = (double)x.f; return r.u; }
static inline int32_t lila_f642f32(uint64_t b) { if ((b & 0x7FFFFFFFFFFFFFFFull) > 0x7FF0000000000000ull) return (int32_t)(((uint32_t)(b >> 63)) << 31 | 0x7FC00000u); lila_f64_u x; lila_f32_u r; x.u = b; r.f = (float)x.f; return (int32_t)r.u; }
#endif /* LILA_AOT_WASM_INLINE_H */

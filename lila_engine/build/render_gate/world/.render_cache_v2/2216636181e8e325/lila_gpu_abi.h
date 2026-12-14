/* lila_gpu_abi.h — opt::render v2 synthesis (v83)
 * AUTO-GENERATED from 2216636181e8e325's ::world/::entities/::lighting blocks — DO NOT EDIT.
 * Structural hash 2.5D_isometric (gameplay/level edits reuse the cached artifacts).
 *
 * THE CONTRACT: the plan's derived pass graph + its exact buffer budget.
 * A GPU host binds the named buffers, dispatches the named kernels, and
 * reads the epilogue's output — nothing else exists to bind (the passes
 * the rules deleted are absent from this header, not disabled).
 */
#ifndef LILA_GPU_ABI_H
#define LILA_GPU_ABI_H
#include <stdint.h>

#define LILA_V2_SYNTH_VERSION "v83"
#define LILA_V2_STRUCTURAL_HASH 0x2216636181e8e325
#define LILA_V2_TOPOLOGY "2.5D_isometric"
#define LILA_V2_CAMERA_DOF "fixed_angle"
#define LILA_V2_DEPTH_BUFFER 0
#define LILA_V2_LIGHTS 5u
#define LILA_V2_BAKE_ROWS 2048u
#define LILA_V2_GRID_W 128u
#define LILA_V2_GRID_H 96u
#define LILA_V2_GRID_D 24u
#define LILA_V2_MOSAIC_PLANE 224u
#define LILA_V2_MOSAIC_TILE 32u

/* the plan's pass graph, in dispatch order (kernel name -> gen_pass_<name>.wgsl) */
#define LILA_V2_PASS_BAKE 1 /* dispatch: gen_pass_bake.wgsl */
#define LILA_V2_PASS_ANALYTIC 1 /* dispatch: gen_pass_analytic.wgsl */
#define LILA_V2_PASS_EPILOGUE 1 /* dispatch: gen_pass_epilogue.wgsl */
/* the fused epilogue's style constants (the v1 kernel's own numbers; the
 * oracle pins the pair within 1 LSB) */

/* the 24 B drawq row the analytic leg feeds (the Staged-B ABI — SPEC-3) */
typedef struct LilaDrawqRow {
    float cx, cy, cz, r;
    uint32_t rgba;
    uint16_t token;
    uint16_t _pad;
} LilaDrawqRow;
_Static_assert(sizeof(LilaDrawqRow) == 24, "the drawq row ABI is 24 B");
_Static_assert(offsetof(LilaDrawqRow, token) == 20, "the token sits at offset 20");

#endif /* LILA_GPU_ABI_H */

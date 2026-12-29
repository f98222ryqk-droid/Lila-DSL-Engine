/* ============================================================================
 * LILA AOT RUNTIME — C-side declarations for AOT-compiled functions
 * ============================================================================
 *
 * This header is the C-side contract for `lilac aot` output. It declares:
 *   - LilaState: the C view of the live interpreter state (vm.zig::State
 *     prefix — ABI v3 shared state, 64-bit stack cells, no mirror copying)
 *   - The runtime symbols the AOT code reads (lila_globals, lila_pool, etc.)
 *   - The runtime helper functions the AOT code calls (lila_sin, lila_dist,
 *     lila_draw, etc. — the full C ABI surface)
 *
 * The matching Zig-side definitions live in lila_aot_bridge.zig. Linking:
 *   cc -O2 -c lila_aot.c -o lila_aot.o
 *   zig build-lib src/lila_aot_bridge.zig -dynamic -O ReleaseFast
 *   cc lila_aot.o -llila_aot_bridge -o my_game
 *
 * See opt/cbackend.rs for the C source emitter and the full design.
 * ============================================================================ */

#ifndef LILA_AOT_RUNTIME_H
#define LILA_AOT_RUNTIME_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- LilaState: the C VIEW of the live interpreter state (vm.zig::State)
 * F4 ABI v3: stack cells, locals and ret_val are uint64_t (one VM cell holds
 * an i64/f64; a double-double uses two wide cells, hi then lo on top).
 * LilaState is a layout PREFIX of vm.State (extern struct, comptime-asserted
 * on the Zig side; offsets: stack 0, sp 4096, frames 4104, fp 12552, pc 12556,
 * ret_val 12560; Frame: ret_pc 0, fn_idx 4, locals 8, size 264; total 12568). AOT functions take a `LilaState*`
 * that IS the live interpreter state pointer (see lila_state_ptr) — reads
 * and writes land directly on the interpreter with NO mirror copying.
 * The pointer a compiled fn receives is exactly lila_state_ptr().
 */
typedef struct {
    uint64_t stack[512];
    uint32_t sp;
    struct {
        uint32_t ret_pc;
        uint32_t fn_idx;
        uint64_t locals[32];
    } frames[32];
    uint32_t fp;
    uint32_t pc;
    uint64_t ret_val; /* v17 return register, F4 ABI v3 wide cell */
} LilaState;

/* ---- Decoded instruction stream (mirrors core.zig::iOp/iA/iB/iC) ----
 * The AOT C reads `lila_code[pc].op/a/b/c` exactly like the interpreter.
 */
typedef struct {
    uint16_t op;
    uint16_t _pad;
    int32_t  a;
    int32_t  b;
    int32_t  c;
    uint32_t extra_off;
} LilaInstr;

/* ---- Runtime mirrors (accessed through functions, NOT extern data) -------
 * Exported mutable DATA symbols break under executable copy relocations
 * (the exe gets its own copy; the library writes its internal one — the
 * classic split-brain, verified by the v23.2 probe). Accessor functions
 * are immune; the macros below keep C sources reading naturally.
 */
LilaInstr* lila_code_ptr(void);
int32_t*   lila_pool_ptr(void);
int32_t*   lila_globals_ptr(void);
uint32_t   lila_input_read(void);
uint32_t   lila_frame_read(void);
int32_t    lila_cam_x_read(void);
int32_t    lila_cam_y_read(void);

/* v23.5 ABI v2: the shared live interpreter state (the same pointer the
 * dispatch hands to every compiled fn). Threadlocal on native builds —
 * each parallel worker sees its own. Hosts may read it for tooling; AOT
 * code should simply use the `st` argument it was passed. */
LilaState* lila_state_ptr(void);

/* Typed global access — the OP_LD_GLBL/OP_ST_GLBL handler bodies. `tf` is
 * a typed-field index in the bit-packed global plane (NOT a word index).
 * 32-bit fields only: f64 globals are Tier-1 and never reach AOT code. */
int32_t lila_global_read(int32_t tf);
void    lila_global_write(int32_t tf, int32_t value);

/* Mirror macros carry a trailing underscore so they can NEVER shadow the
 * engine API (lila_frame() steps a frame; lila_frame_ is the counter
 * mirror) — the first probe build caught the collision.
 * v23.2 note: the generated C reads the mirrors through these macros. */
#define lila_code_    (lila_code_ptr())
#define lila_pool_    (lila_pool_ptr())
#define lila_globals_ (lila_globals_ptr())
#define lila_input_   (lila_input_read())
#define lila_frame_   (lila_frame_read())
#define lila_cam_x_   (lila_cam_x_read())
#define lila_cam_y_   (lila_cam_y_read())

/* ---- Init + per-frame mirrors -------------------------------------------
 * v23.5 ABI v2: BOTH ARE NO-OPS kept for source compatibility. The image
 * accessors (lila_code_ptr/lila_pool_ptr/lila_globals_ptr) self-aim on
 * every call, and the input/frame/camera reads go LIVE to the image —
 * there is no init contract and no per-frame refresh contract anymore.
 */
void lila_bridge_init(void);
void lila_bridge_frame_sync(void);

/* ---- Loop machinery (branch decisions, jumps suppressed) ------------------
 * The AOT emitter branches on the returned flag; the interpreter's relative
 * jump inside these handlers is neutralized. Iterator state lives in the
 * live interpreter state across calls, so nested loops work unchanged.
 * (ABI v2: `st` is the shared state pointer — the parameter is kept for
 * source compatibility; the helpers operate on the live state directly.)
 */
int32_t lila_for_bgn(LilaState* st, int32_t type, int32_t slot, uint32_t pc);
int32_t lila_for_adv(LilaState* st, uint32_t pc);
int32_t lila_for_mask_bgn(LilaState* st, int32_t slot, int32_t type_base, uint32_t mask, uint32_t pc);
int32_t lila_for_mask_adv(LilaState* st, uint32_t pc);
int32_t lila_pl_for_bgn(LilaState* st, int32_t pool, int32_t slot, uint32_t pc);
int32_t lila_pl_for_adv(LilaState* st, uint32_t pc);
void    lila_iter_pop(LilaState* st);

/* ---- Direct leaf services (the exact calls the opcode handlers make) ----- */

/* Entity fields + lifecycle — HANDLE convention (gen<<20 | idx), not slots */
int32_t lila_ent_field(int32_t handle, int32_t tf_idx);
void    lila_ent_set_field(int32_t handle, int32_t tf_idx, int32_t value);
int32_t lila_count(int32_t type);
void    lila_kill(int32_t type, int32_t handle);

/* Trig + math (LUT-driven, integer-exact) */
int32_t lila_sin(int32_t ang);
int32_t lila_cos(int32_t ang);
/* v23.7: the scalar fixed divide contract (b == 0 soft-lands to 0) — the
 * LLVM backend's VEC4F_DIV lane lowering (IR select cannot guard an sdiv). */
int32_t lila_div_f(int32_t a, int32_t b);
int32_t lila_atan2(int32_t dx, int32_t dy);
int32_t lila_dist(int32_t x1, int32_t y1, int32_t x2, int32_t y2);
int32_t lila_rand_max(int32_t n);
int32_t lila_anim(int32_t anim_id, int32_t t);

/* Input edges */
int32_t lila_key_edge(int32_t bit, int32_t mode);

/* Audio + screen */
void    lila_sfx(int32_t atom);
void    lila_music(int32_t atom);
void    lila_stop_music(void);
void    lila_music_vol(int32_t v);
void    lila_shake(int32_t amp);
void    lila_camera(int32_t x, int32_t y);

/* Save/load (SRAM) */
void    lila_save(int32_t ix, int32_t value);
int32_t lila_saved(int32_t ix);

/* Draw calls (render stream emit) */
void    lila_draw(int32_t sprite, int32_t x, int32_t y, int32_t rot, int32_t scale, int32_t rgba);
void    lila_draw_text(int32_t atom, int32_t x, int32_t y, int32_t rgba);
void    lila_draw_num(int32_t v, int32_t x, int32_t y, int32_t rgba);
void    lila_draw_numz(int32_t v, int32_t digits, int32_t x, int32_t y, int32_t rgba);

/* 3D pipeline: proj3 stashes sx/sy/ok and RETURNS the scale. The full
 * draw3d/draw3di/cam3 pipeline stays behind lila_interpreter_step (it owns
 * cull/sort/raster engine state). */
int32_t lila_proj3(int32_t x, int32_t y, int32_t z);
int32_t lila_proj_x(void);
int32_t lila_proj_y(void);
int32_t lila_proj_ok(void);

/* Quat / mat4 rig math (pure register-plane transforms) */
void    lila_quat_aa(int32_t q_arr, int32_t off, int32_t ax, int32_t ay, int32_t az, int32_t ang);
void    lila_q_mul(int32_t d, int32_t doff, int32_t a, int32_t aoff, int32_t b, int32_t boff);
void    lila_m4_qt(int32_t m, int32_t moff, int32_t q, int32_t qoff, int32_t tx, int32_t ty, int32_t tz);
void    lila_m4_mul(int32_t d, int32_t doff, int32_t a, int32_t aoff, int32_t b, int32_t boff);
void    lila_skin3(int32_t v, int32_t voff, int32_t m, int32_t moff, int32_t x, int32_t y, int32_t z);
void    lila_m4_look(int32_t m, int32_t moff, int32_t ex, int32_t ey, int32_t ez, int32_t tx, int32_t ty, int32_t tz);
/* Mosaic slice 2 rotors: a rotor is a unit quaternion in four Q24.8 cells
 * (x,y,z,w — the quat_aa cell layout). ROTOR_MUL composes and renormalises in
 * one op; ROTOR_PT / ROTOR_NRM apply it to a point/normal (three Q24.8 cells
 * in, three out). All four tiers reach the same render3d leaves. */
void    lila_rotor_mul(int32_t d, int32_t doff, int32_t a, int32_t aoff, int32_t b, int32_t boff);
void    lila_rotor_pt(int32_t d, int32_t doff, int32_t q, int32_t qoff, int32_t x, int32_t y, int32_t z);
void    lila_rotor_nrm(int32_t d, int32_t doff, int32_t q, int32_t qoff, int32_t x, int32_t y, int32_t z);

/* FSM bit-plane transitions (image-only table read, soft-landed) */
int32_t lila_fsm_next(int32_t fsm_id, int32_t state, int32_t event_mask);

/* swept Minkowski interval test (OP_SWEPT) — pure i64 math, VM handler body
 * verbatim; pops are done by the generated code in VM order. */
int32_t lila_swept(int32_t hw, int32_t hh, int32_t ax, int32_t ay, int32_t avx, int32_t avy, int32_t bx, int32_t by);

/* v78 OPT_RENDER Staged-B: the ONE drawq leaf — the interpreter AND both AOT
 * tiers append through it (the analytic draw plane is tier-identical by
 * construction). x/y/z/r/tok arrive as raw Q24.8 fixed cells (the leaf
 * applies the exact /256 scale); tok clamps to the row's u16 payload
 * [0, 65535]; rgba is a u32 bit pattern in an int32_t cell. */
void    lila_drawq(int32_t slot, int32_t x, int32_t y, int32_t z, int32_t r, int32_t tok, int32_t rgba);
void    lila_drawq_obox(int32_t slot, int32_t x, int32_t y, int32_t z, int32_t hx, int32_t hy, int32_t hz, int32_t rx, int32_t ry, int32_t rz, int32_t rgba);
void    lila_drawq_tmesh(int32_t slot, int32_t x, int32_t y, int32_t z, int32_t mesh, int32_t mat, int32_t rx, int32_t ry, int32_t rz, int32_t rgba);
void    lila_drawq_terrain(int32_t slot, int32_t x, int32_t y, int32_t z, int32_t arr, int32_t mat, int32_t rx, int32_t ry, int32_t rz, int32_t rgba);
void    lila_drawq_light(int32_t slot, int32_t lk, int32_t x, int32_t y, int32_t z, int32_t fall, int32_t inten, int32_t rgba);
void    lila_drawq_spot(int32_t slot, int32_t lk, int32_t x, int32_t y, int32_t z, int32_t ax, int32_t ay, int32_t az, int32_t range, int32_t inner, int32_t outer, int32_t fall, int32_t inten, int32_t rgba);
void    lila_drawq_sun(int32_t slot, int32_t ax, int32_t ay, int32_t az, int32_t inten, int32_t rgba);

/* A2: the 3D collision world leaves. f32 args are raw IEEE bit patterns in
 * int32_t cells; a rotor is a global array id + offset over four Q24.8 cells
 * (x,y,z,w). Output arrays receive seven f32 cells (miss/out-of-range = -1.0
 * in cell 0). status: 0 ok, 1 full, 2 bad argument. */
void    lila_phys_reset(void);
/* B1 textured meshes: texture atlas + material binding leaves. */
void    lila_tex_set(int32_t tile, int32_t src_arr, int32_t off, int32_t w, int32_t h);
void    lila_mesh_tile(int32_t verts, int32_t tile, int32_t repeat);
/* Slice C1 dynamic text: OutArena string buffer leaves. */
void    lila_str_set(int32_t id, int32_t src, int32_t off, int32_t len);
void    lila_str_append(int32_t id, int32_t src, int32_t off, int32_t len);
void    lila_str_clear(int32_t id);
void    lila_str_int(int32_t id, int32_t value, int32_t slot, int32_t width);
/* Slice D1 deterministic audio mixer leaves */
void    lila_audio_reset(void);
void    lila_audio_load(int32_t id, int32_t src, int32_t off, int32_t len, int32_t rate);
int32_t lila_audio_play(int32_t sample, int32_t gain, int32_t pan, int32_t loop);
void    lila_audio_stop(int32_t voice);
void    lila_audio_gain(int32_t voice, int32_t gain);
void    lila_audio_mix(int32_t frames);
int32_t lila_audio_play_at(int32_t sample, int32_t gain, int32_t pan, int32_t loop, int32_t x, int32_t y, int32_t z, int32_t occlude);
void    lila_audio_listener(int32_t px, int32_t py, int32_t pz, int32_t fx, int32_t fy, int32_t fz, int32_t rx, int32_t ry, int32_t rz);
/* Slice E1: soft-shadow config leaves */
void    lila_light_radius(int32_t raw_q24_8);
void    lila_shadow_pcss(int32_t on);
void    lila_shadow_casters(int32_t on);
void    lila_phys_add_box(int32_t cx, int32_t cy, int32_t cz, int32_t hx, int32_t hy, int32_t hz, int32_t q, int32_t qoff);
void    lila_phys_add_sphere(int32_t cx, int32_t cy, int32_t cz, int32_t r);
void    lila_phys_add_capsule(int32_t ax, int32_t ay, int32_t az, int32_t bx, int32_t by, int32_t bz, int32_t r);
int32_t lila_phys_overlap(int32_t cx, int32_t cy, int32_t cz, int32_t r);
void    lila_phys_hit(int32_t out_arr, int32_t off, int32_t index);
int32_t lila_phys_ray(int32_t ox, int32_t oy, int32_t oz, int32_t dx, int32_t dy, int32_t dz, int32_t maxd);
void    lila_phys_ray_hit(int32_t out_arr, int32_t off);
int32_t lila_phys_status(void);
void    lila_phys_gravity(int32_t x, int32_t y, int32_t z);
int32_t lila_phys_add_body_box(int32_t cx, int32_t cy, int32_t cz, int32_t hx, int32_t hy, int32_t hz, int32_t q, int32_t qoff, int32_t mass, int32_t rest, int32_t fric);
int32_t lila_phys_add_body_sphere(int32_t cx, int32_t cy, int32_t cz, int32_t r, int32_t mass, int32_t rest, int32_t fric);
int32_t lila_phys_add_body_capsule(int32_t ax, int32_t ay, int32_t az, int32_t bx, int32_t by, int32_t bz, int32_t r, int32_t mass, int32_t rest, int32_t fric);
int32_t lila_phys_add_body_aabb(int32_t cx, int32_t cy, int32_t cz, int32_t hx, int32_t hy, int32_t hz, int32_t mass, int32_t rest, int32_t fric);
void    lila_phys_set_body_vel(int32_t id, int32_t vx, int32_t vy, int32_t vz);
void    lila_phys_get_body_pos(int32_t id, int32_t out_arr, int32_t off);
void    lila_phys_get_body_vel(int32_t id, int32_t out_arr, int32_t off);
int32_t lila_phys_body_grounded(int32_t id);
int32_t lila_phys_step(int32_t dt);
void    lila_phys_set_body_ang_vel(int32_t id, int32_t wx, int32_t wy, int32_t wz);
void    lila_phys_get_body_ang_vel(int32_t id, int32_t out_arr, int32_t off);
void    lila_phys_get_body_rot(int32_t id, int32_t out_arr, int32_t off);
void    lila_phys_apply_impulse(int32_t id, int32_t ix, int32_t iy, int32_t iz, int32_t px, int32_t py, int32_t pz);
void    lila_phys_apply_torque_impulse(int32_t id, int32_t tx, int32_t ty, int32_t tz);
void    lila_phys_set_solver(int32_t iterations, int32_t slop, int32_t threshold);
int32_t lila_phys_add_joint(int32_t kind, int32_t a, int32_t b, int32_t ax, int32_t ay, int32_t az, int32_t bx, int32_t by, int32_t bz, int32_t ux, int32_t uy, int32_t uz, int32_t lower, int32_t upper, int32_t motor_speed, int32_t motor_force, int32_t stiffness, int32_t damping);
int32_t lila_phys_joint_read(int32_t id, int32_t out_arr, int32_t off);
int32_t lila_phys_add_trigger(int32_t x, int32_t y, int32_t z, int32_t hx, int32_t hy, int32_t hz);
int32_t lila_phys_trigger_read(int32_t id, int32_t out_arr, int32_t off);
int32_t lila_nav_load(int32_t cols, int32_t rows, int32_t ox, int32_t oz, int32_t cell, int32_t radius, int32_t height, int32_t slope, int32_t n, int32_t cells_arr, int32_t state_arr);
int32_t lila_nav_agent_init(int32_t id, int32_t x, int32_t z);
int32_t lila_nav_set_goal(int32_t id, int32_t x, int32_t z);
int32_t lila_nav_path_len(int32_t id);
int32_t lila_nav_agent_read(int32_t id, int32_t k);
int32_t lila_nav_avoid_step(void);
int32_t lila_skel_load(int32_t data_arr, int32_t state_arr);
int32_t lila_skel_step(int32_t mode, int32_t ca, int32_t cb, int32_t w);
int32_t lila_ik_two_bone(int32_t root, int32_t mid, int32_t end, int32_t tx, int32_t ty, int32_t tz, int32_t w);
int32_t lila_gltf_load(int32_t data_arr, int32_t state_arr);
int32_t lila_tile_load(int32_t data_arr);
int32_t lila_tile_solid_at(int32_t x, int32_t y);
int32_t lila_tile_draw(int32_t ox, int32_t oy, int32_t rgba);
int32_t lila_emitter_setup(int32_t x, int32_t y, int32_t dir, int32_t spread, int32_t speed, int32_t rate, int32_t life, int32_t size0, int32_t size1, int32_t col0, int32_t col1, int32_t grav, int32_t max_count);
int32_t lila_audio14_clip_load(int32_t clip, int32_t data_arr);
int32_t lila_audio14_bus(int32_t bus, int32_t gain);
int32_t lila_audio14_play(int32_t bus, int32_t clip, int32_t gain, int32_t loop);
int32_t lila_audio14_stop(int32_t voice);
int32_t lila_audio14_fx_add(int32_t bus, int32_t kind, int32_t p0, int32_t p1);
int32_t lila_audio14_fx_clear(int32_t bus);
int32_t lila_ogg_decode_load(int32_t data_arr);

/* v11 ARRAYS (raw plane cells; the interpreter's mask/mod indexing lives in
 * these bridge calls — identical soft-land semantics). The 64-bit forms move
 * an f64 array element as one u64 (hi<<32|lo); the emitters pick the form by
 * the array's static element type. */
int32_t lila_ld_garr(int32_t arr, int32_t idx);
void    lila_st_garr(int32_t arr, int32_t idx, int32_t value);
int32_t lila_ld_earr(int32_t slot_handle, int32_t arr, int32_t idx);
void    lila_st_earr(int32_t slot_handle, int32_t arr, int32_t idx, int32_t value);
uint64_t lila_ld_garr64(int32_t arr, int32_t idx);
void    lila_st_garr64(int32_t arr, int32_t idx, uint64_t v);
uint64_t lila_ld_earr64(int32_t slot_handle, int32_t arr, int32_t idx);
void    lila_st_earr64(int32_t slot_handle, int32_t arr, int32_t idx, uint64_t v);

/* v21 sort + dicts + ray + astar (real grid dimensions are part of the ABI) */
void    lila_psort(int32_t pool, int32_t pfield, int32_t dir);
void    lila_m_put(int32_t dict, int32_t key, int32_t value);
int32_t lila_m_get(int32_t dict, int32_t key);
void    lila_m_del(int32_t dict, int32_t key);
int32_t lila_m_len(int32_t dict);
int32_t lila_m_next(int32_t dict, int32_t cursor);
int32_t lila_m_next_v(void);
int32_t lila_m_next_c(void);
int32_t lila_ray(int32_t grid, int32_t gw, int32_t gh, int32_t x, int32_t y, int32_t ang, int32_t maxd);
int32_t lila_ray_x(void);
int32_t lila_ray_y(void);
int32_t lila_astar(int32_t grid, int32_t path, int32_t gw, int32_t gh, int32_t sx, int32_t sy, int32_t tx, int32_t ty);

/* v22 queues + stacks + arrays + noise */
void    lila_qpush(int32_t arr, int32_t value);
int32_t lila_qpop(int32_t arr);
int32_t lila_qlen(int32_t arr);
void    lila_spush(int32_t arr, int32_t value);
int32_t lila_spop(int32_t arr);
int32_t lila_slen(int32_t arr);
int32_t lila_speek(int32_t arr);
void    lila_afill(int32_t arr, int32_t value);
void    lila_acopy(int32_t dst, int32_t src, int32_t n);
void    lila_ashuf(int32_t arr, int32_t n);
int32_t lila_afind(int32_t arr, int32_t value);
int32_t lila_acount(int32_t arr, int32_t value);
int32_t lila_noise1(int32_t t);
int32_t lila_noise2(int32_t x, int32_t y);

/* v20 f32 software-IEEE ops (softfloat.zig; F32 = raw bit pattern) */
uint32_t lila_f32_add(uint32_t a, uint32_t b);
uint32_t lila_f32_sub(uint32_t a, uint32_t b);
uint32_t lila_f32_mul(uint32_t a, uint32_t b);
uint32_t lila_f32_div(uint32_t a, uint32_t b);
uint32_t lila_f32_sqrt(uint32_t a);
int32_t  lila_f32_eq(uint32_t a, uint32_t b);
int32_t  lila_f32_ne(uint32_t a, uint32_t b);
int32_t  lila_f32_lt(uint32_t a, uint32_t b);
int32_t  lila_f32_gt(uint32_t a, uint32_t b);
int32_t  lila_f32_le(uint32_t a, uint32_t b);
int32_t  lila_f32_ge(uint32_t a, uint32_t b);
uint32_t lila_i2f32(int32_t v);
int32_t  lila_f322i(uint32_t f);
uint32_t lila_fix2f32(int32_t q);
int32_t  lila_f322fix(uint32_t f);

/* v23.6: schema-width-aware global access — an f64 global (tf bits > 32)
 * moves a (lo, hi) cell pair, exactly like the interpreter's LD/ST_GLBL */
uint64_t lila_global_read64(uint32_t tf);
void     lila_global_write64(uint32_t tf, uint64_t v);
/* v23.6: same for ENTITY fields (LD/ST_ENT width-aware forms) */
uint64_t lila_ent_field64(int32_t handle, int32_t tf);
void     lila_ent_set_field64(int32_t handle, int32_t tf, uint64_t v);

/* v23.6 f64 software-IEEE ops (softfloat.zig; F64 = raw u64 bit pattern,
 * (hi << 32) | lo — the SAME correctly-rounded binary64 routines the
 * interpreter runs, so native f64 math is bit-identical by construction) */
uint64_t lila_f64_add(uint64_t a, uint64_t b);
uint64_t lila_f64_sub(uint64_t a, uint64_t b);
uint64_t lila_f64_mul(uint64_t a, uint64_t b);
uint64_t lila_f64_div(uint64_t a, uint64_t b);
uint64_t lila_f64_sqrt(uint64_t a);
uint64_t lila_f64_sin(uint64_t a);
uint64_t lila_f64_cos(uint64_t a);
int32_t  lila_f64_eq(uint64_t a, uint64_t b);
int32_t  lila_f64_ne(uint64_t a, uint64_t b);
int32_t  lila_f64_lt(uint64_t a, uint64_t b);
int32_t  lila_f64_gt(uint64_t a, uint64_t b);
int32_t  lila_f64_le(uint64_t a, uint64_t b);
int32_t  lila_f64_ge(uint64_t a, uint64_t b);
uint64_t lila_i2f64(int32_t v);
int32_t  lila_f642i(uint64_t f);
uint64_t lila_fix2f64(int32_t q);
int32_t  lila_f642fix(uint64_t f);
uint64_t lila_f322f64(uint32_t x);
int32_t  lila_f642f32(uint64_t f);

/* F1: native hardware float bridge leaves (0xFE11 MATH_EXT + explicit FMA).
 * Without these prototypes C's implicit-int rule truncates a 64-bit f64
 * result to 32 bits (seen as a C-AOT frame-hash mismatch on f64 fma). */
uint32_t lila_f32_fma(uint32_t a, uint32_t b, uint32_t c);
uint32_t lila_f32_min(uint32_t a, uint32_t b);
uint32_t lila_f32_max(uint32_t a, uint32_t b);
uint32_t lila_f32_abs(uint32_t a);
uint32_t lila_f32_floor(uint32_t a);
uint32_t lila_f32_ceil(uint32_t a);
uint32_t lila_f32_trunc(uint32_t a);
uint32_t lila_f32_round(uint32_t a);
uint64_t lila_f64_fma(uint64_t a, uint64_t b, uint64_t c);
uint64_t lila_f64_min(uint64_t a, uint64_t b);
uint64_t lila_f64_max(uint64_t a, uint64_t b);
uint64_t lila_f64_abs(uint64_t a);
uint64_t lila_f64_floor(uint64_t a);
uint64_t lila_f64_ceil(uint64_t a);
uint64_t lila_f64_trunc(uint64_t a);
uint64_t lila_f64_round(uint64_t a);

/* F2: 0xFE11 MATH_EXT transcendental leaves (same Zig kernels in every
 * backend: interpreter VM, C AOT, LLVM AOT and Wasm). Raw IEEE bits in/out,
 * canonical NaN out. Prototypes are mandatory: implicit int truncates f64. */
uint32_t lila_f32_sin(uint32_t a);
uint32_t lila_f32_cos(uint32_t a);
uint32_t lila_f32_tan(uint32_t a);
uint32_t lila_f32_asin(uint32_t a);
uint32_t lila_f32_acos(uint32_t a);
uint32_t lila_f32_exp(uint32_t a);
uint32_t lila_f32_exp2(uint32_t a);
uint32_t lila_f32_log(uint32_t a);
uint32_t lila_f32_log2(uint32_t a);
uint32_t lila_f32_sinh(uint32_t a);
uint32_t lila_f32_cosh(uint32_t a);
uint32_t lila_f32_tanh(uint32_t a);
uint32_t lila_f32_cbrt(uint32_t a);
uint32_t lila_f32_atan2(uint32_t a, uint32_t b);
uint32_t lila_f32_pow(uint32_t a, uint32_t b);
uint32_t lila_f32_hypot(uint32_t a, uint32_t b);
uint32_t lila_f32_fmod(uint32_t a, uint32_t b);
uint64_t lila_f64_sin(uint64_t a);
uint64_t lila_f64_cos(uint64_t a);
uint64_t lila_f64_tan(uint64_t a);
uint64_t lila_f64_asin(uint64_t a);
uint64_t lila_f64_acos(uint64_t a);
uint64_t lila_f64_exp(uint64_t a);
uint64_t lila_f64_exp2(uint64_t a);
uint64_t lila_f64_log(uint64_t a);
uint64_t lila_f64_log2(uint64_t a);
uint64_t lila_f64_sinh(uint64_t a);
uint64_t lila_f64_cosh(uint64_t a);
uint64_t lila_f64_tanh(uint64_t a);
uint64_t lila_f64_cbrt(uint64_t a);
uint64_t lila_f64_atan2(uint64_t a, uint64_t b);
uint64_t lila_f64_pow(uint64_t a, uint64_t b);
uint64_t lila_f64_hypot(uint64_t a, uint64_t b);
uint64_t lila_f64_fmod(uint64_t a, uint64_t b);

/* F3: double-double bridge leaves. A dd value is two f64 bit patterns
 * (hi, lo) carried as LilaDD. Slot order on the 32-bit stack: the hi f64
 * pair (low cell, high cell) first, then the lo f64 pair. DD_KERNELS=false
 * builds link none of this. */
typedef struct { uint64_t hi; uint64_t lo; } LilaDD;
LilaDD   lila_dd_add(uint64_t ah, uint64_t al, uint64_t bh, uint64_t bl);
/* F6: single-rounded dd FMA + two-cell dd return low register. */
LilaDD   lila_dd_fma(uint64_t ah, uint64_t al, uint64_t bh, uint64_t bl, uint64_t ch, uint64_t cl);
void     lila_ret_dd_lo_set(uint64_t v);
uint64_t lila_ret_dd_lo_get(void);
LilaDD   lila_dd_sub(uint64_t ah, uint64_t al, uint64_t bh, uint64_t bl);
LilaDD   lila_dd_mul(uint64_t ah, uint64_t al, uint64_t bh, uint64_t bl);
LilaDD   lila_dd_div(uint64_t ah, uint64_t al, uint64_t bh, uint64_t bl);
LilaDD   lila_dd_sqrt(uint64_t ah, uint64_t al);
LilaDD   lila_dd_neg(uint64_t ah, uint64_t al);
LilaDD   lila_dd_abs(uint64_t ah, uint64_t al);
int32_t  lila_dd_cmp(uint64_t ah, uint64_t al, uint64_t bh, uint64_t bl);
LilaDD   lila_dd_from_f64(uint64_t a);
uint64_t lila_dd_to_f64(uint64_t ah, uint64_t al);
LilaDD   lila_dd_from_i64(int64_t v);
int64_t  lila_dd_to_i64(uint64_t ah, uint64_t al);
LilaDD   lila_dd_from_f32(uint32_t x);
uint32_t lila_dd_to_f32(uint64_t ah, uint64_t al);
void     lila_dd_print(uint64_t ah, uint64_t al);
/* F6c: direct dd <-> Q32.32 leaves. */
LilaDD   lila_dd_from_q32(int64_t raw);
int64_t  lila_q32_from_dd(uint64_t ah, uint64_t al);

/* F5b: Q32.32 fixed-point leaves (same functions the VM calls). */
int64_t  lila_q32_add(int64_t a, int64_t b);
int64_t  lila_q32_sub(int64_t a, int64_t b);
int64_t  lila_q32_mul(int64_t a, int64_t b);
int64_t  lila_q32_div(int64_t a, int64_t b);
int64_t  lila_q32_sqrt(int64_t a);
int32_t  lila_q32_eq(int64_t a, int64_t b);
int32_t  lila_q32_ne(int64_t a, int64_t b);
int32_t  lila_q32_lt(int64_t a, int64_t b);
int32_t  lila_q32_gt(int64_t a, int64_t b);
int32_t  lila_q32_le(int64_t a, int64_t b);
int32_t  lila_q32_ge(int64_t a, int64_t b);
// F5c: conversion-matrix leaves on 0xFE11 sub-ops 75..80.
int64_t  lila_conv_q32_from_i64(int64_t v);
int64_t  lila_conv_q32_to_i64(int64_t raw);
int64_t  lila_conv_q32_from_f64(uint64_t bits);
uint64_t lila_conv_q32_to_f64(int64_t raw);
int64_t  lila_conv_q32_from_fixed(int32_t v);
int32_t  lila_conv_q32_to_fixed(int64_t raw);

/* v54 (P26.4 rung 2): the i64/u64 family — the 64-bit integer scalars.
 * Semantics live in the engine's core.zig (single source): the interpreter
 * calls them, the AOT backends call these mirrors — bit-identical by
 * construction. Contracts: wrap-defined arithmetic; y==0 -> 0; i64::MIN /
 * -1 -> i64::MIN; i64::MIN % -1 -> 0; shift counts mask & 63; compares
 * signed (_S) or unsigned (_U) by the operand's type. */
uint64_t lila_i64_add(uint64_t a, uint64_t b);
uint64_t lila_i64_sub(uint64_t a, uint64_t b);
uint64_t lila_i64_mul(uint64_t a, uint64_t b);
uint64_t lila_i64_div_s(uint64_t a, uint64_t b);
uint64_t lila_i64_div_u(uint64_t a, uint64_t b);
uint64_t lila_i64_mod_s(uint64_t a, uint64_t b);
uint64_t lila_i64_mod_u(uint64_t a, uint64_t b);
uint64_t lila_i64_neg(uint64_t a);
uint64_t lila_i64_shl(uint64_t a, uint64_t n);
uint64_t lila_i64_shr_s(uint64_t a, uint64_t n);
uint64_t lila_i64_shr_u(uint64_t a, uint64_t n);
uint64_t lila_i64_and(uint64_t a, uint64_t b);
uint64_t lila_i64_or(uint64_t a, uint64_t b);
uint64_t lila_i64_xor(uint64_t a, uint64_t b);
int32_t  lila_i64_eq(uint64_t a, uint64_t b);
int32_t  lila_i64_ne(uint64_t a, uint64_t b);
int32_t  lila_i64_lt_s(uint64_t a, uint64_t b);
int32_t  lila_i64_lt_u(uint64_t a, uint64_t b);
int32_t  lila_i64_gt_s(uint64_t a, uint64_t b);
int32_t  lila_i64_gt_u(uint64_t a, uint64_t b);
int32_t  lila_i64_le_s(uint64_t a, uint64_t b);
int32_t  lila_i64_le_u(uint64_t a, uint64_t b);
int32_t  lila_i64_ge_s(uint64_t a, uint64_t b);
int32_t  lila_i64_ge_u(uint64_t a, uint64_t b);
uint64_t lila_i2i64(int32_t v);
uint64_t lila_i64_from_fixed(int32_t v);
int32_t  lila_i642i(uint64_t a);
uint64_t lila_u2i64(int32_t v);
uint64_t lila_f642i64(uint64_t f);
uint64_t lila_i642f64(int64_t v);
uint64_t lila_u642f64(uint64_t v);
uint64_t lila_f642u64(uint64_t f);

/* v23.7: whole-vector row pointers (vec4fixed fields, wire vt tag 7).
 * NEVER return NULL: a live field yields the 16-byte row window (lane 0 at
 * offset 0 — the layout guarantees 128-bit-aligned lane planes, one
 * contiguous 16-byte window); a stale/dead/out-of-registry access yields a
 * per-thread zeroed scratch, so a whole-vector load reads the interpreter's
 * stale contract (all lanes 0) and a store is a discarded no-op — with NO
 * branch in the generated code. Consume the pointer immediately: each stale
 * call re-zeroes the scratch. */
void* lila_ent_row_ptr(int32_t handle, int32_t tf);
void* lila_global_row_ptr(int32_t tf);

/* v25: STORE forms of the row pointers. Same pointer values, but they first
 * mark the target page dirty for the incremental chain hash (core.zig's
 * write tracking cannot see a raw store through a handed-out pointer).
 * Emitting code MUST call these for whole-vector STORES; loads keep the
 * plain forms above. A store through the stale scratch marks nothing. */
void* lila_ent_row_ptr_wr(int32_t handle, int32_t tf);
void* lila_global_row_ptr_wr(int32_t tf);

/* v23.7 M3: native inline pool addressing — the PL_* handler bodies with
 * the handle already dereferenced by the generated code. Stale handles
 * read 0 / write no-op; LD64/ST64 gate on the pool schema's field width
 * (f64 fields are two cell planes) and soft-land +0.0. `pf` is the full
 * pfield operand (pool << 4 | field). */
int32_t lila_pl_len(int32_t pool);
int32_t lila_pl_ld(int32_t pf, int32_t handle);
void    lila_pl_st(int32_t pf, int32_t handle, int32_t v);
uint64_t lila_pl_ld64(int32_t pf, int32_t handle);
void    lila_pl_st64(int32_t pf, int32_t handle, uint64_t v);
/* v23.7 part 3: whole-vector pool fields (schema fw 4) — four lane cells
 * move in ONE call; the stale/absent contract matches the VM (ld4 zeroes
 * out[], st4 is a no-op — the CALLER already popped the lanes). */
void    lila_pl_ld4(int32_t pf, int32_t handle, int32_t *out);
void    lila_pl_st4(int32_t pf, int32_t handle, int32_t x, int32_t y,
                    int32_t z, int32_t w);
/* OP_PL_PUSH — the FUSED push+init (count check + defaults + init list +
 * count++ in one call); `pc` aims the handler's listed-field list read.
 * OP_PL_REM — swap-remove with both generation bumps (handle dereferenced
 * by the generated code from the frame local). */
void    lila_pl_push(LilaState* st, int32_t pool, int32_t cells, int32_t nf_listed, uint32_t pc);
void    lila_pl_rem(int32_t handle, int32_t pool);

/* ---- AOT DISPATCH ----------------------------------------------------------
 * Install the generated table (lila_aot.c defines lila_aot_table); from
 * then on every fn call routes through it (NULL entries = interpreter).
 * lila_call_fn is what generated code emits for LILA->LILA calls: pops n
 * arg cells off the shared stack (guarded exactly like the interpreter's
 * OP_CALL_FN handler), runs the callee (compiled body or interpreter) to
 * completion, leaves the return value in st->ret_val. ABI v2: implemented
 * by running the REAL OP_CALL_FN handler through dispatch — zero drift.
 */
typedef void (*LilaFn)(LilaState*);
void lila_aot_install(const LilaFn* table, uint32_t len);
void lila_aot_uninstall(void);
void lila_call_fn(int32_t fi, int32_t n, LilaState* st);

/* ---- v23.10 WHOLE-GAME ACCESSORS (ABI v3) ----------------------------------
 * Emitted by BOTH backends (lila_aot.c / lila_aot.ll). A runner weak-links
 * these FUNCTION symbols — a weak-undefined function reads as a null
 * address (data symbols do not), so a runner built without an AOT object
 * gets a clean null check instead of a link error. lila_aot_init is a
 * no-op for the C backend (static table) and the populator for LLVM.
 * lila_aot_cart_hash returns the FNV-1a 64 of the packed game.libyte the
 * table was emitted from; the runner refuses any cart whose hash differs
 * (fn indices, pool and typed-field ids are all image-relative).
 */
void       lila_aot_init(void);
const LilaFn* lila_aot_table_ptr(void);
uint32_t   lila_aot_table_len(void);
uint64_t   lila_aot_cart_hash(void);

/* v23.10 stack-to-registers bodies: when the live sp is too close to the
 * 512-slot ceiling for a compiled body's unguarded pushes, the C prologue
 * re-runs the WHOLE fn here (frame already pushed) — the interpreter's
 * per-push guard is the soft-land, bit-identical by construction. */
void lila_run_interpreted(LilaState* st, int32_t fi);

/* ---- THE UNIVERSAL FALLBACK ----------------------------------------------
 * Execute the REAL decoded instruction at pc (spawn, swept, aggregates,
 * arrays, pools, signals, call_tbl/call_fn, dist_near, cam3, draw3d, ...
 * — the full table with per-opcode stack orders is documented in
 * lila_aot_bridge.zig) on the LIVE state. ABI v2: `st` is the shared state
 * pointer (nothing is copied); the AOT code owns its control flow and reads
 * results from st->stack. Tier-1 fns (try/catch, f64-heavy, thread) run
 * ENTIRELY through this: the AOT dispatch-table entry is NULL and the host
 * interprets the body one instruction at a time.
 */
void lila_interpreter_step(LilaState* st, uint32_t pc);

#ifdef __cplusplus
}
#endif

#endif /* LILA_AOT_RUNTIME_H */

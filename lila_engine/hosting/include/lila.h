#ifndef LILA_API
#  if defined(_WIN32)
#    define LILA_API /* declspec not needed for plain consumption */
#  else
#    define LILA_API
#  endif
#endif

/* ============================================================================
 * lila.h — LILA deterministic game console, native host ABI (v1)
 * ============================================================================
 *
 * THE MODEL
 *   LILA is a cartridge console. Your engine (Unity, Unreal, plain C, a
 *   server, a test rig) is the TV set. This header is the cartridge slot.
 *
 *   - The simulation: 100% integer (Q24.8), flat 2MB memory, one fixed
 *     60Hz tick, bit-identical on every platform forever. Rollback netcode,
 *     TAS replay, save-anywhere are memcpy-grade primitives here.
 *   - The presentation: YOUR renderer, YOUR asset pipeline, YOUR audio
 *     mixer. The engine hands you screen-space vertices / entity tables /
 *     i16 PCM; you turn them into GameObjects or UComponents or meshes.
 *
 * THE FRAME CONTRACT (mirror of the native runner)
 *     for (f = 0; ; f++) {
 *         lila_input_set(mask);          // BEFORE the frame
 *         lila_frame();                   // one tick
 *         lila_audio_fill(pcm, 735);      // exactly 44100/60 samples
 *         h = lila_state_hash(f);         // AFTER the f-th frame, pass f
 *     }
 *
 * DETERMINISM BOUNDARY RULES
 *   1. Convert Q24.8 to float ONLY at the render boundary. Never write a
 *      float back into simulation words (round-trip loss forks timelines).
 *   2. The host may write: input (0x00), camera regs (0x54..0x6C), SRAM
 *      (before init). Anything else diverges recorded movies — allowed,
 *      but then it's YOUR timeline, not the movie's.
 *   3. Fixed timestep always. Never scale simulation by wall-clock dt.
 *
 * Engine address map (word units, see docs/SPEC.md):
 *   0x0000 input bitmask        0x0004 frame counter     0x0008 RNG state
 *   0x000C scene domain+1       0x0010 input prev         0x0014 input press
 *   0x0018 input release        0x0050 screen-shake amp   0x0054 camera x (2D)
 *   0x0058 camera y (2D)        0x005C..0x6C camera3 pos+yaw+pitch (Q24.8/ang)
 *   0x0080 bit-packed globals   0x0100 entity metadata    dense/cold rows...
 *
 * Build (from runtime/ — the -lc is REQUIRED, see INTEGRATION.md "The -lc
 * lesson": the VM state is threadlocal and without libc Zig emits its
 * freestanding TLS model, which crashes inside a glibc/UCRT host process):
 *   zig build-lib src/lila_c.zig -dynamic -O ReleaseFast -lc   # .so/.dll
 *   zig build-lib src/lila_c.zig -O ReleaseFast -lc -fPIC      # .a/.lib
 * ==========================================================================*/

#ifndef LILA_H
#define LILA_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ----------------------------------------------------------------------------
// v19 ABI 3 - EXECUTION-AS-DATA (forged tables)
//
// The forgepack may carry TBL1 sections: pure-fn argument domains proven
// by the forge's interprocedural purity fixpoint. The host already holds
// the pack bytes (it parses them for graphics); hand them to the VM and
// every call inside a baked domain becomes a load instead of a program.
// The VALUES are baked by this very VM at install - there is no second
// implementation of the game's logic anywhere.
//
// Call AFTER lila_init, BEFORE the first lila_frame. Returns the number
// of tables installed; negative = the pack does not match this cartridge
// (stale pack / wrong game) or is malformed - treat it as a load error.
LILA_API int32_t lila_tables_install(const uint8_t* pack, uintptr_t len);

// Table telemetry (outside the hashed memory - diagnostics only):
// hits/misses of the bounds-checked probe, spot-checks (the first hits of
// small tables are re-run against the real fn; any mismatch RETIRES the
// table), and how many tables remain active.
LILA_API void lila_tables_stats(uint64_t* hits, uint64_t* misses,
                                uint64_t* spot_checks, uint64_t* mismatches,
                                uint32_t* active);

/* ============================================================================
 * v20 / ABI 4 — pools, reflection, memory tiers
 * ============================================================================
 * The C#/C++ parity round: dynamic side tables (List<T>), reflection names,
 * and the declared memory tier. Everything rides the same flat-image
 * contract (pools are INSIDE the hashed memory — snapshots and rollback
 * capture them with the standard memcpy).
 */

/* Reflection name for an id. kind: 0=entity(a=type) 1=field(a=tf)
 * 2=fn(a=fi) 3=pool(a=pi) 4=pool field(a=pi,b=field).
 * Copies into out (NUL-terminated, at most cap-1 bytes); returns the full
 * length, or -1 when unknown. Requires the cartridge to ship
 * `game { reflection: true }`. */
LILA_API int32_t lila_name(uint8_t kind, uint32_t a, uint32_t b,
                           char* out, uint32_t cap);

/* Dynamic pools declared by the cartridge (v20). */
LILA_API int32_t lila_pool_count(void);
LILA_API int32_t lila_pool_cap(int32_t pool);   /* declared capacity, -1 */
LILA_API int32_t lila_pool_len(int32_t pool);   /* live rows (flat image), -1 */

/* ============================================================================
 * v23.7 part 3 / ABI 6 — POOL CELL ADDRESSING (additive)
 * ============================================================================
 * v20 could only WATCH a pool (count/cap/len). These exports ADDRESS one:
 * schema-level metadata (field count, per-field width / vt tag / column)
 * plus checked per-cell read/write/addr. Both host tiers (this header and
 * the wasm ABI 5 exports of the same names) share ONE validator — a cell
 * write lands in the exact byte the game's next PL_LD/PL_LD4 reads.
 *
 *   widths: 1 scalar · 2 f64 (lo,hi cells) · 4 vec4fixed (x,y,z,w lanes)
 *   vt tags: 0=fixed 1=int 2=bool 3=ang 4=f32 5=f64 7=vec4fixed
 *
 * Cell addressing is LIVE-row only: row < lila_pool_len(pool) — the same
 * window `for (g: Pool)` walks. Metadata -1 on out-of-schema ids; cell
 * reads soft-land 0 (the stale-reads-zero contract); writes return 0 when
 * the value landed, -1 otherwise. Writes are legal between ticks.
 */
LILA_API int32_t lila_pool_fields(int32_t pool);              /* schema fields, -1 */
LILA_API int32_t lila_pool_fwidth(int32_t pool, int32_t f);   /* cells per row, -1 */
LILA_API int32_t lila_pool_fvt(int32_t pool, int32_t f);      /* schema vt tag, -1 */
LILA_API int32_t lila_pool_fcol(int32_t pool, int32_t f);     /* column prefix-sum, -1 */
LILA_API uint8_t* lila_pool_cell_addr(int32_t pool, int32_t f,
                                      int32_t row, int32_t lane); /* NULL if not live */
LILA_API int32_t lila_pool_cell_read(int32_t pool, int32_t f,
                                     int32_t row, int32_t lane);   /* 0 if not live */
LILA_API int32_t lila_pool_cell_write(int32_t pool, int32_t f,
                                      int32_t row, int32_t lane, int32_t v); /* 0 landed, -1 */

/* This engine build's flat-image size, in MB (the memory tier). */
LILA_API int32_t lila_mem_mb(void);

/* v35 — the v16 light3d knob from the host chair (the runner's --light3d).
 * Render-only STREAM policy: picks the 3D emit shading (flat Lambert vs the
 * default depth cue) for every Mosaic GPU host and every drawlist expansion
 * (the oracle rows a GPU host falls back to; the CPU raster that once
 * consumed this retired in v66). NOT hashed state: sim, snapshots,
 * rollback and replays are bit-identical either way. Persists across
 * lila_init/hot_swap; re-assert after every cart load if you want the boot
 * default (the install-atlas doctrine). lila_light3d reads it back (1/0). */
LILA_API void lila_set_light3d(uint32_t on);
LILA_API uint32_t lila_light3d(void);

/* ============================================================================
 * v23 / ABI 5 — POINTER OVERLAYS (zero-copy host memory)
 * ============================================================================
 *
 *   UNREAL (C++) / UNITY (C#)                LILA RUNTIME (Zig)
 *   +----------------------------+          +-------------------------+
 *   | Exposes Raw Memory Buffer  | =======> | Wraps Pointer Natively  |
 *   | (TArray / NativeArray)     | [No Copy]| (Reads Q24.8 SoA rows)  |
 *   +----------------------------+          +-------------------------+
 *                 ^                                         |
 *                 +=========================================+
 *                        Direct In-Place Lane Scatter
 *
 * The host allocates the entity arrays ITSELF — TArray<FLilaEnemyRow>,
 * NativeArray<LilaEnemyRow>(Allocator.Persistent), malloc — and hands the
 * raw pointer to LILA. Every tick, the entity bridge scatters the live
 * dense rows straight into that memory, lane by lane: no marshalling, no
 * per-field FFI calls, and nothing the C# GC ever tracks.
 *
 * THE LAYOUTS ARE GENERATED, not hand-written:
 *     lilac build game.lila --emit-bridges [dir]
 * emits LilaInterop.h (pack(1) structs + _Static_asserts + offsetof pins)
 * and LilaInterop.cs ([StructLayout(Pack = 1)] + a Validate() that throws
 * on drift). Row i mirrors entity slot i; lane 0 is always
 *     uint32_t lila_meta  (bit0 = alive, bits 4..15 = slot generation)
 * and the game's dense fields follow in access-density order — x/y/vx/vy
 * first, the same hot register window the SoA repacker computed.
 *
 * DETERMINISM BOUNDARY (both red lines hold):
 *   - the flush READS engine memory and WRITES host memory only: the wyhash
 *     chain, snapshots and rollback are bit-identical with overlays
 *     installed or not (pinned by runtime/src/test_v23.zig).
 *   - the import path (lila_overlay_spawn_from) quantizes host floats
 *     through the SAME truncating f*256 as lila_f_to_q below — a spawn is
 *     a hashed, snapshot-safe simulation event like any other.
 *
 * A dead row keeps its last lane bytes — check lila_meta bit0 before reading
 * lanes. Little-endian hosts only (UE/Unity targets are LE). Cold fields
 * stay behind the lila_field_read pull API: the interop row is the hot
 * register window, and it stays minimal.
 */

/* The loaded cartridge's interop layout hash — compare against
 * LILA_INTEROP_LAYOUT_HASH in the generated LilaInterop.h / .cs. */
LILA_API uint32_t lila_overlay_layout_hash(void);

/* Interop row size in bytes for entity type t (lila_meta included);
 * -1 = bad type. Equals sizeof(LilaXRow) in the generated files. */
LILA_API int32_t lila_overlay_row_bytes(uint32_t type);

/* Register a host buffer as type t's mirror surface.
 *   ptr     the host's row array (TArray data / NativeArray / malloc)
 *   stride  bytes per row; >= row_bytes (embed the row in a bigger host
 *           struct of your own if you like)
 *   cap     rows allocated; slots >= cap are simply not mirrored
 *   hash    LILA_INTEROP_LAYOUT_HASH from the generated file
 * Returns 0 ok; -1 bad type; -2 layout hash mismatch (REGENERATE the
 * interop files — a schema changed under you); -3 stride < row size;
 * -4 cap > MAX_ENT. */
LILA_API int32_t lila_overlay_install(uint32_t type, uint8_t *ptr,
                                       uint32_t stride, uint32_t cap,
                                       uint32_t layout_hash);

/* Flush every installed overlay NOW (after the last lila_frame of the
 * tick). Read-only on engine memory. */
LILA_API void lila_overlay_flush(void);

/* One tick + flush: lila_input_set BEFORE this, as with lila_frame. */
LILA_API void lila_overlay_tick(void);

/* The one-call pointer-overlay pipeline (single-entity-type games):
 * point type 0 at host_ptr (entity_count rows, canonical stride) and run
 * one full frame with the flush built in. Multi-type games: install per
 * type, then lila_overlay_tick / lila_overlay_flush. */
LILA_API void lila_tick_pipeline(uint8_t *host_ptr, uint32_t entity_count);

/* Rows written by the last flush (diagnostics). -1 = bad type. */
LILA_API int32_t lila_overlay_written(uint32_t type);

/* Spawn entities of type t from host interop rows (the import path —
 * boot/level loads): floats quantize through the lila_f_to_q truncation at
 * this boundary, so the result is bit-identical to the host calling
 * lila_field_write with lila_f_to_q itself. Returns rows spawned;
 * -1 = bad type. */
LILA_API int32_t lila_overlay_spawn_from(uint32_t type, const uint8_t *ptr,
                                          uint32_t count);

/* ---------------- identity ---------------- */

int32_t  lila_abi_version(void);   /* this header's ABI: 8 (v74: the mosaic analytic feed; 7: the pak surface) */
int32_t  lila_engine_version(void);/* engine release: 24 */

/* ---------------- lifecycle ---------------- */

/* Load a .libyte (v1..v4) and run init() fns. 0 = ok, else loader error
 * (see lila_last_error / docs/SPEC.md error codes). */
int32_t  lila_init(const uint8_t *blob, uintptr_t len);

/* Live reload preserving entity+globals state when the schema matches.
 * Returns 1 if state was preserved, 0 if full re-init. */
int32_t  lila_hot_swap(const uint8_t *blob, uintptr_t len);

/* ---------------- the frame ---------------- */

void     lila_frame(void);        /* one 60Hz simulation tick */
uint32_t lila_tick(void);         /* frame counter (word at 0x04) */

/* ---------------- input ---------------- */

/* Bitmask BEFORE lila_frame(). Bit i = key i as the game's key() queries
 * define (demo: 0=left 1=right 2=up 3=fire). Edge regs are automatic. */
void     lila_input_set(uint32_t mask);
uint32_t lila_input_get(void);

/* ---------------- determinism primitives ---------------- */

/* The CURRENT chain hash (v25: the incremental two-level Merkle chain —
 * write-tracked dirty pages, per-page cached Wyhash, in-order L1 roots;
 * a few us per frame instead of one full 2MB pass). Call AFTER stepping
 * the f-th frame, passing the same 0-based f. Movies the CURRENT engine
 * records (LIR version 3) store these values. */
uint64_t lila_state_hash(uint32_t frame);

/* The v1-v24 chain hash: Wyhash over (frame, full flat memory, scalars)
 * in one streaming pass. Movies recorded before v25 (LIR version 1/2)
 * store THESE values — when verifying an old movie, pick the definition
 * by the movie's version word (the runner and c_host do exactly that).
 * Slow by design; never call it per-frame for new recordings. */
uint64_t lila_state_hash_legacy(uint32_t frame);

/* LSA1 save states: the whole engine is one flat image, so saving IS a
 * memcpy. Sizes: 44 + lila_mem_size().
 *
 * G0.3 FORMAT CONTRACT — every persisted engine format is versioned:
 *   LSA1 save-states  magic "LSA1" | u32 version (1 today)
 *   LDL1 deltas       magic "LDL1" | u32 version (1 today)
 *   LIR2 movies       magic "LIR2" | u32 version (3 today — v3 = Merkle
 *                     chain hashes; v1/v2 = legacy full-image Wyhash, and
 *                     the replay path verifies old movies with
 *                     lila_state_hash_legacy) — legacy LIR1 files
 *                     (pre-version layout) still replay via the compat shim
 *   LIZ1 rANS movies  magic "LIZ1" | u32 version (2 today — v2 final_hash
 *                     = Merkle chain; v1 = legacy)
 * Files only migrate FORWARD: an engine walks an older file up its
 * registered migration chain; a file stamped by a NEWER engine rejects
 * cleanly rather than misparsing.
 *
 * A save-state saved by cartridge X loads ONLY while X (or an
 * identical-schema hot-swap of X) is the live cartridge — the restore is a
 * blind memcpy and the schema signature is its only defense. Rejections
 * return -1 here and set lila_last_error() to one of:
 *   -30 ERR_SNAP_MAGIC    not an LSA image
 *   -31 ERR_SNAP_VERSION  future format (or a missing migration step)
 *   -32 ERR_SNAP_SIZE     wrong memory tier / truncated image
 *   -33 ERR_SNAP_SCHEMA   saved by a DIFFERENT cartridge */
uintptr_t lila_snapshot_size(void);
int32_t   lila_snapshot_save(uint8_t *dst, uintptr_t len);      /* 0 = ok */
int32_t   lila_snapshot_load(const uint8_t *src, uintptr_t len); /* frame, -1 = reject */

/* ---------------- v26.5: AOT fn tables (the .so fast path) --------------- */

/* Compiled Tier-0 game functions — what `lilac aot` emits one of per fn.
 * The engine calls a compiled fn with a pointer to the LIVE interpreter
 * state (ABI v2: no mirror, no copies); NULL table entries mean "run this
 * fn under the interpreter" (Tier-1). Machinery opcodes inside a compiled
 * fn route back through the engine, so native code cannot drift from the
 * interpreter — the build differential proves it bit-for-bit. */
typedef void (*LilaFn)(void *st);

/* FNV-1a 64 over the loaded cart blob (0 before the first load). The
 * pairing stamp for guarded installs: a table is only valid for the exact
 * image it was emitted from (fn indices, pool layout, typed-field ids are
 * all image-relative). */
uint64_t lila_cart_hash(void);

/* THE RECIPE (dlopen hosts — Unity P/Invoke, Unreal modules, tooling):
 *
 *   scripts/build_game.sh game.lila --so outdir [--profile big] --frames N
 *
 * emits into outdir:
 *   game.libyte     the cartridge (load this)
 *   liblila_all.so  engine + AOT bridge in ONE shared object (the engine
 *                   must be THIS .so — the bridge state lives in it)
 *   libgame_aot.so  the cart's compiled fn table; DT_NEEDED liblila_all.so
 *                   + RUNPATH $ORIGIN — keep both .so files side by side
 *
 * Host flow (see hosting/examples/c_host/aot_so_test.c for a complete,
 * gated reference):
 *   1. engine = dlopen("<dir>/liblila_all.so", RTLD_NOW);
 *   2. lila_init(cart bytes) on the engine handle;
 *   3. aot = dlopen("<dir>/libgame_aot.so", RTLD_NOW);   // its NEEDED
 *      resolves to the ALREADY-LOADED engine instance (SONAME match —
 *      one engine, never two; keep one build per directory)
 *   4. dlsym the trio on the aot handle: lila_aot_init(),
 *      lila_aot_table_ptr(), lila_aot_table_len(), lila_aot_cart_hash();
 *   5. rc = lila_aot_install_for_cart(tbl, len, hash) on the ENGINE
 *      handle; rc > 0 = N fns now run as native code.
 *
 * Both .so files MUST come from the same build_game.sh --so output
 * directory (the SONAME family of traps: a mismatched pair silently binds
 * a second engine instance and the differential proof is the only thing
 * that catches it). */

/* Guarded install — validates the pairing before arming the VM hook:
 *   rc > 0   installed; rc = number of native (non-NULL) entries
 *   rc == 0  installed, but no native fns (harmless no-op table)
 *   rc = -1  fn-count mismatch (table len != the cart's fn count)
 *   rc = -2  cart-hash mismatch (table built for a DIFFERENT image)
 *   rc = -3  no image loaded
 * A refusal installs NOTHING. A guarded install is STAMPED: a later
 * lila_hot_swap() onto a different image auto-uninstalls the table
 * (watch lila_aot_installed() drop to 0); re-installing after the swap is
 * the host's call. Same-image reloads keep the table. */
int32_t  lila_aot_install_for_cart(const LilaFn *table, uint32_t len,
                                   uint64_t cart_hash);

/* Native fns armed right now (0 = pure interpreter). Poll to observe the
 * hot-swap auto-uninstall. */
uint32_t lila_aot_installed(void);

/* RAW install/uninstall — expert hosts that validate pairings themselves.
 * A raw install is NOT stamped: hot-swap will not auto-clear it. */
void     lila_aot_install(const LilaFn *table, uint32_t len);
void     lila_aot_uninstall(void);

/* ---------------- v24: the ASSET plane (P24 plane split) ---------------- */

/* Bulk content OUTSIDE the flat engine memory: never hashed, never
 * snapshotted, never rolled back. The cartridge's embedded asset blob
 * (lilac --embed-asset; v11 wire trailer) is copied here at load; a host
 * may stream its own content in through lila_asset_ptr BEFORE the first
 * frame (mid-timeline writes diverge recorded replays — the same contract
 * as lila_write32). Games read words with asset(i). Profile knob:
 * ASSET_MB (default 16, big 64, huge 128).
 *
 * This is the P24 structural rule: bulk content must never cost state —
 * the 2MB image, snapshot sizes, rollback copies and the per-frame hash
 * cost are all independent of how much content rides the plane. */
uint8_t *lila_asset_ptr(void);   /* plane base (host streaming: boot only) */
uintptr_t lila_asset_size(void); /* capacity in bytes (profile knob) */
uint32_t  lila_asset_len(void);  /* bytes installed by the cartridge */

/* ---------------- memory bridge ---------------- */

uint8_t *lila_mem_ptr(void);      /* flat engine memory (read by convention) */
uintptr_t lila_mem_size(void);
int32_t   lila_read32(uint32_t engine_addr);
void     lila_write32(uint32_t engine_addr, int32_t v); /* host-fed words only */

/* Q24.8 helpers (render boundary only — see boundary rule 1) */
static inline float    lila_q_to_f(int32_t q) { return (float)q / 256.0f; }
static inline int32_t  lila_f_to_q(float f)   { return (int32_t)(f * 256.0f); }

/* ---------------- render stream: path A (render the game's draws) -------- */

/* The game's own draw orders from this frame: lila_stream_count() verts of
 * 14 bytes each (int16 x, int16 y, uint16 uv, uint32 rgba, uint16 token),
 * screen-space pixels, already wrapped/projected by the engine. Turn them
 * into quads (Unity), dynamic meshes (Unreal), or a canvas like the wasm
 * host does. */
const uint8_t *lila_stream_ptr(void);
int32_t  lila_stream_count(void);

/* ---------- v17.2: batched feed (instancing-friendly path A+) ------------ */

/* The same verts, counting-sorted by token: one batch per distinct token,
 * batches in FIRST-APPEARANCE order (painter's algorithm preserved across
 * batches), verts stable within a batch (preserved for additive blending).
 * Render batches in order -> pixel-identical to the raw stream, but with
 * one instanced draw per sprite instead of per-vert host work.
 * *out_count == 0 -> no batches this frame; use the raw stream. */
typedef struct LilaBatch_ {
    uint16_t token;   /* domain token (sprite/text/... index)   */
    uint16_t _pad;
    uint32_t first;   /* first vert in the SORTED stream        */
    uint32_t count;   /* verts in this batch                    */
} LilaBatch;

const LilaBatch *lila_stream_batches(int32_t *out_count);
const uint8_t   *lila_stream_sorted_ptr(void); /* 14B verts, grouped    */

/* ------------- v27: DRAW-LIST (the P25 GPU instance feed) --------------- */

/* One 20-byte record per sprite DRAW CALL, captured alongside the stream
 * by drawSprite itself. The stream above stays the oracle and the
 * compatibility floor; this feed exists so a GPU host (wgpu/GL/WebGL2)
 * uploads 20 bytes per draw plus the cart's static sprite vert tables
 * (uploaded once via the sprite manifest) and expands quads in the vertex
 * shader — instead of re-uploading nv*14 transformed bytes per frame.
 *
 * The record carries the draw's BIT-EXACT transform inputs: bx/by are the
 * quad origin in Q24.8 screen space WITH camera + screen-shake already
 * baked in at capture time (a mid-frame camera() change between draws is
 * handled per instance, exactly the way the stream handles it); scale is
 * Q24.8 (256 = 1.0); rgba is the color modulate; rot is the low 16 bits of
 * the 12-bit angle (4096 = 360 degrees). Proof obligation met by the
 * engine suite: expanding any instance reproduces the nv*14 stream bytes
 * the same draw emitted, byte for byte.
 *
 * Reading order per frame: lila_frame() -> check dropped_frame -> take
 * count/instances (raw, in draw order) or batch_count/batches +
 * sorted_ptr (grouped by sprite for instanced draws, first-appearance
 * batch order, draw order kept within a batch).
 *
 * The list lives OUTSIDE the hashed engine image: it is never hashed,
 * never snapshotted, never rolled back, and reading it cannot move the
 * hash chain. Interpreter and AOT tiers produce the identical list (both
 * call the same engine drawSprite). */
#define LILA_INSTANCE_STRIDE 20
#define LILA_IBATCH_STRIDE   12

typedef struct LilaInstance_ {
    int32_t  bx;      /* Q24.8 screen-space quad origin X (camera+shake baked) */
    int32_t  by;      /* Q24.8 screen-space quad origin Y                       */
    int32_t  scale;   /* Q24.8, bit-exact with the draw call (256 = 1.0)        */
    uint32_t rgba;    /* color modulate                                        */
    uint16_t sprite;  /* sprite table index (expand from its vert table)       */
    int16_t  rot;     /* low 16 bits of the angle; 4096 = 360                   */
} LilaInstance;

typedef struct LilaIBatch_ {
    uint16_t sprite;  /* the instanced geometry                                 */
    uint16_t token;   /* the sprite's first-vert token (blend/pattern picker)   */
    uint32_t first;   /* first instance in the SORTED array                     */
    uint32_t count;   /* instances in this batch                               */
} LilaIBatch;

uint32_t lila_drawlist_count(void);            /* raw capture, in draw order   */
const LilaInstance *lila_drawlist_instances(void);
uint32_t lila_drawlist_batch_count(void);       /* distinct sprites this frame  */
const LilaIBatch  *lila_drawlist_batches(void);
const LilaInstance *lila_drawlist_sorted_ptr(void); /* grouped, stable within */
uint32_t lila_drawlist_dropped_frame(void);    /* !=0 -> fall back to the raw
                                                  stream: the list is missing
                                                  draws this frame            */
uint32_t lila_drawlist_dropped_total(void);     /* lifetime diagnostic          */
uintptr_t lila_drawlist_expand(uint32_t idx, uint8_t *dst, uintptr_t cap);
    /* The oracle expansion: instance idx -> nv packed 14-byte verts, byte-
     * identical to the stream slice that draw emitted. Returns bytes
     * written (nv*14) or 0 (bad index / cap too small). Verify your GPU
     * quad expansion against this. */


/* ------------- v32: TEXTURED MESH instance feed (draw3dit) -------------- */

/* One 48-byte record per draw3dit call: the three array ids (vertex
 * buffer, uv buffer, index buffer), the texture id (the sprite-domain
 * atlas rect — resolve through lila_texture_rect, the v29 texmap plane),
 * the model transform, and the CAMERA STATE baked at draw time (a
 * mid-frame camera3() change between mesh draws is handled per record).
 * Hosts read the static mesh geometry ONCE per cart through the
 * lila_array_* ABI below and expand triangles in the vertex shader;
 * sample the atlas page through the texture's rect exactly like sprite
 * atlas draws. v66: the CPU raster is retired — the
 * stream stays the oracle; this feed is the GPU path.
 *
 * Proof obligation met by the engine suite: expanding any mesh instance
 * reproduces the 14-byte stream bytes the same draw emitted, byte for
 * byte (wire/lit/flat + near-clip, all with the record's UV vocabulary).
 * Same-frame exact: the arrays are read LIVE — expand right after the
 * frame, the way the content test does.
 *
 * Reading order per frame: lila_frame() -> check mesh_dropped_frame ->
 * mesh_count/mesh_instances (raw, in draw order) or mesh_batch_count +
 * mesh_batches + mesh_sorted_ptr (grouped by (mesh, texture) for
 * instanced draws; first-appearance batch order, draw order kept within
 * a batch; batch_count 0 with count > 0 = more distinct meshes than the
 * sorted feed carries, use raw order). */
#define LILA_MESH_INSTANCE_STRIDE 48
#define LILA_MBATCH_STRIDE        12

typedef struct LilaMeshInstance_ {
    uint16_t v_arr;   /* vertex-buffer array id (3 cells per unique vertex)  */
    uint16_t uv_arr;  /* uv-buffer array id (2 cells per vertex, 0..65535)   */
    uint16_t i_arr;   /* index-buffer array id (1 cell per tri corner)       */
    uint16_t tex;     /* texture id — sprite-domain atlas rect (v29 plane)   */
    int32_t  mx;      /* model translate, Q24.8 (bit-exact with the call)     */
    int32_t  my;
    int32_t  mz;
    int16_t  yaw;     /* low 16 bits of the model angle (4096 = 360)         */
    uint16_t _pad;    /* zero                                              */
    uint32_t rgba;    /* color modulate (alpha 0 = wireframe, like draw3di)  */
    int32_t  camx;    /* camera position at draw time, Q24.8 (baked)        */
    int32_t  camy;
    int32_t  camz;
    int32_t  camyaw;  /* full i32 ang register values at draw time         */
    int32_t  campitch;
} LilaMeshInstance;

typedef struct LilaMBatch_ {
    uint32_t key;     /* (v_arr<<24)|(uv_arr<<16)|(i_arr<<8)|tex             */
    uint32_t first;   /* first instance in the SORTED array                 */
    uint32_t count;   /* instances in this batch                            */
} LilaMBatch;

uint32_t lila_drawlist_mesh_count(void);         /* raw capture, draw order  */
const LilaMeshInstance *lila_drawlist_mesh_instances(void);
uint32_t lila_drawlist_mesh_batch_count(void);   /* distinct (mesh,tex) keys  */
const LilaMBatch *lila_drawlist_mesh_batches(void);
const LilaMeshInstance *lila_drawlist_mesh_sorted_ptr(void);
uint32_t lila_drawlist_mesh_dropped_frame(void); /* !=0 -> fall back to the
                                                    raw stream: the mesh list
                                                    is missing draws         */
uintptr_t lila_drawlist_mesh_expand(uint32_t idx, uint8_t *dst, uintptr_t cap);
    /* The oracle expansion: mesh instance idx -> the draw's packed 14-byte
     * stream verts (all modes + clip, UVs included). Returns bytes written
     * or 0 (bad index / cap too small / stale arrays). Worst-case cap:
     * 256 tris x 18 wire verts x 14 = 64512. */

/* v32 mesh geometry ABI: the static array reads for the GPU upload (the
 * arrays plane lives inside the engine image; hosts are in-process, the
 * same doctrine as lila_sprite_verts). Mesh vocabulary: verts = 3 cells
 * per unique vertex (Q24.8 x,y,z), uvs = 2 cells per vertex (each 0..65535
 * sprite-local normalized — the host maps them through the texture's
 * atlas rect, the same rewrite atlas sprites get), idx = 1 cell per
 * triangle corner (vertex indices). */
uint32_t lila_array_count(void);                 /* declared arrays          */
int32_t  lila_array_cells(uint32_t id);          /* capacity in cells; -1=OOB */
const uint8_t *lila_array_ptr(uint32_t id);      /* cell plane; NULL=OOB      */


/* ============================================================================
 * v74 / ABI 8 — THE MOSAIC ANALYTIC FEED (the AWF slot, wired at last)
 * ============================================================================
 * The analytic pass of the Mosaic graphics layer: quadric solids (ellipsoid,
 * cylinder, cone, paraboloid, hyperboloid, oriented box, capsule), the disc
 * (flat conic coverage) and glow (compact additive kernel) — every
 * ray-vs-primitive a CLOSED FORM (a quadratic in t, stable Kahan roots,
 * analytic-gradient normals; NO marching, NO iteration, NO field).
 * Since v70 this layer existed as a measured, gated engine module with no
 * host surface; ABI 8 is the wire. The engine PRODUCES the analytic draw
 * data — the resident table, the per-frame constants, the near-to-far tile
 * walk lists — and YOUR GPU renders it by evaluating the same fixed
 * expression tree in your shader language (reject ~8 flops, solve ~45,
 * glow ~12; the tree is + - * / sqrt abs min max select ONLY, so it ports
 * to any shader and stays bit-exact). CPU-side the same surface gives you
 * EXACT raycast probes for gameplay and the ORACLE tile render to verify
 * your GPU against the engine's own math, byte for byte.
 *
 * THE FRAME CONTRACT (four calls + reads):
 *     // once per scene:
 *     lila_mosaic_build(specs, n);          // LilaPrimSpec[n] -> resident
 *     // once per frame:
 *     marks = lila_mosaic_frame(w, h, ut, vt, camx, camy, camz);
 *     lila_mosaic_tiles(&ntx, &nty);        // counts=ntx*nty, offsets=+1
 *     lila_mosaic_bins(counts, offsets, flat);  // flat = marks u16 ids
 *     // GPU: upload hot/cold once per scene, prep once per frame; walk
 *     // each tile's CSR list (already NEAR-TO-FAR — the early-Z order)
 *     // and solve. Verify with lila_mosaic_render_tile; hit-test with
 *     // lila_mosaic_trace / lila_mosaic_normal.
 *
 * DETERMINISM BOUNDARY: the whole plane lives OUTSIDE the hashed engine
 * image — never hashed, never snapshotted, never rolled back; installs
 * cannot move the hash chain (the texmap/drawlist doctrine; the engine
 * suite pins it). Every cart load (lila_init / lila_hot_swap) resets the
 * plane — reinstall your scene after a cart swap. The engine adds NO
 * second math: every call lands in the same module fns the engine suite's
 * G1-G13 gates pin, and the ABI gate (test_mosaic_abi) proves the whole
 * chain byte-for-byte against direct module use.
 *
 * MEMORY (the method's whole point, unchanged by the bridge): resident
 * 64 B/prim (hot 16 + cold 48 — one cache line), prep 76 B/prim per frame,
 * plan 22 B/prim per frame; the bins are YOURS, content-sized (marks u16).
 * Content cap 2048 prims (MOSAIC_MAX_PRIMS), tile edge 32 px.
 * ==========================================================================*/

/* The author-side input row: 60 bytes, extern layout (little-endian,
 * 4-byte aligned; one byte of padding after kind — zero on the wire).
 * kind codes (see below): 0=ellipsoid 1=cylinder 2=cone 3=paraboloid
 * 4=hyperboloid 5=box 6=disc 7=glow 8=capsule. */
#define LILA_MOSAIC_SPEC_STRIDE 60
#define LILA_MOSAIC_HOT_STRIDE  16
#define LILA_MOSAIC_COLD_STRIDE 48
#define LILA_MOSAIC_PREP_STRIDE 76
#define LILA_MOSAIC_HIT_STRIDE  40
#define LILA_MOSAIC_STATS_STRIDE 48
#define LILA_MOSAIC_MAX_PRIMS  2048
#define LILA_MOSAIC_TILE       32

/* v74: named error codes — every lie is loud (lila_mosaic_error_name
 * speaks them). A BadSpec names its row via lila_mosaic_bad_row. */
#define LILA_MOSAIC_OK           0
#define LILA_MOSAIC_ERR_NOT_BUILT  (-1)  /* lila_mosaic_build first        */
#define LILA_MOSAIC_ERR_NO_FRAME   (-2)  /* lila_mosaic_frame first        */
#define LILA_MOSAIC_ERR_BAD_SPEC   (-3)  /* validation failed (bad_row)    */
#define LILA_MOSAIC_ERR_BAD_COUNT  (-4)  /* n > LILA_MOSAIC_MAX_PRIMS      */
#define LILA_MOSAIC_ERR_BAD_CAMERA (-5)  /* w/h == 0 or ut/vt <= 0         */
#define LILA_MOSAIC_ERR_BAD_INDEX  (-6)  /* prim id / tile coords OOB      */
#define LILA_MOSAIC_ERR_CAP        (-7)  /* a host buffer was too small    */
#define LILA_MOSAIC_ERR_BAD_TILES  (-8)  /* counts/offsets lens wrong      */
#define LILA_MOSAIC_ERR_BAD_DETAIL (-9)  /* detail code OOB (normal)       */

typedef struct LilaPrimSpec_ {
    float    cx, cy, cz;      /* world center                                       */
    float    qx, qy, qz, qw;  /* orientation, local->world (any length; normalized  */
                               /* at pack; all-zero is a BadSpec)                    */
    float    a, b, c;         /* per-kind: semi-axes / box half-extents; glow:       */
                               /* a = falloff sigma, c = support radius R            */
    float    r1;              /* cone only: the top radius factor (0 = point at z1)  */
    float    z0, z1;          /* the z slab [z0,z1] (disc: the plane is z0; capsule:  */
                               /* the segment; z0==z1 capsule = a sphere, legal)     */
    uint8_t  kind;            /* 0..8 (the codes above); anything else is BadSpec   */
    uint8_t  _pad;            /* zero (ABI stability)                               */
    uint16_t token;           /* shading payload (your contract)                    */
    uint32_t rgba;            /* modulate/glow color                               */
} LilaPrimSpec;

/* The resident hot row (16 B): everything the reject + binning read.
 * rb is the COMPUTED bounding-sphere radius — the pack derives it per
 * kind, a caller cannot lie about it. */
typedef struct LilaMosaicHot_ {
    float cx, cy, cz, rb;
} LilaMosaicHot;

/* The resident cold row (48 B): the formula's own coefficients. Local
 * frame: +z is the kind's axis; q rotates local->world (unit quat).
 * k[] semantics per kind (the fixed expression tree consumes these):
 *   ellipsoid   k0=1/a^2 k1=1/b^2 k2=1/c^2        (self-bounded)
 *   cylinder    k0=1/a^2 k1=1/b^2                 slab [z0,z1]
 *   cone        k0,k1 as above; k2=m k3=b0        r(z)=m*z+b0 (semi-axes)
 *   paraboloid  k0=1/a^2 k1=1/b^2                 z=k0*x^2+k1*y^2, z1>0
 *   hyperboloid k0,k1,k2 = 1/a^2,1/b^2,1/c^2      throat at z=0
 *   box         k0,k1,k2 = 1/hx,1/hy,1/hz         (reciprocal half extents)
 *   disc        k0=1/a^2 k1=1/b^2                 plane z=z0
 *   glow        k0=1/sigma^2 k1=1/R^2             (support = rb)
 *   capsule     k0=1/a^2 (a==b enforced)          segment [z0,z1]        */
typedef struct LilaMosaicCold_ {
    float    qx, qy, qz, qw;
    float    k0, k1, k2, k3;
    float    z0, z1;
    uint8_t  kind;    /* 0..8                                */
    uint8_t  flags;   /* bit0: emissive (glow implies it)     */
    uint16_t token;   /* the spec's payload, verbatim        */
    uint32_t rgba;    /* the spec's color, verbatim          */
} LilaMosaicCold;

/* One output pixel of the oracle render (40 B): the solid winner (min
 * entry t, z-buffer semantics) + the additive glow accumulation
 * (unoccluded, sort-free). id 0xFFFFFFFF = no solid; t < 0 likewise. */
#define LILA_MOSAIC_NO_HIT 0xFFFFFFFFu
typedef struct LilaMosaicHit_ {
    float    t;       /* solid hit t; < 0 = no solid this pixel       */
    uint32_t id;      /* winning prim, or LILA_MOSAIC_NO_HIT          */
    uint32_t zq;      /* floor(t / 0.25 mm) — the deterministic z     */
    float    nx, ny, nz;  /* unit world normal of the winner          */
    float    gr, gg, gb, ga;  /* glow accumulation (premultiplied)    */
} LilaMosaicHit;

/* detail codes trace() reports / normal() takes back: 0 = quadric side
 * surface, 1 = slab z0 cap, 2 = slab z1 cap, 3..8 = box faces
 * (-x,+x,-y,+y,-z,+z), 9 = capsule z0-end sphere, 10 = z1-end sphere. */

/* ---- scene (once per content change) ---- */

LILA_API void   lila_mosaic_reset(void);  /* also on every cart load */
LILA_API int32_t lila_mosaic_build(const LilaPrimSpec *specs, uint32_t n);
    /* validate + pack: 0, or a named code. The bounding radius is
     * COMPUTED per kind — you cannot lie about it. n == 0 is legal. */
LILA_API uint32_t lila_mosaic_count(void);
LILA_API int32_t  lila_mosaic_bad_row(void);  /* -1 = last build passed */

/* ---- frame (once per render frame; the camera is YOURS) ---- */

LILA_API int32_t lila_mosaic_frame(uint32_t w, uint32_t h,
                                   float ut, float vt,       /* tan(fov/2) */
                                   float camx, float camy, float camz);
    /* prep + plan (the near-to-far draw order + one tile range per prim).
     * Returns the MARK COUNT (>= 0 — size `flat` to exactly this many
     * u16), or a named error. */
LILA_API void   lila_mosaic_tiles(uint32_t *out_ntx, uint32_t *out_nty);
LILA_API uint32_t lila_mosaic_marks(void);
LILA_API int32_t lila_mosaic_bins(uint16_t *counts, uint32_t counts_len,
                                  uint32_t *offsets, uint32_t offsets_len,
                                  uint16_t *flat, uint32_t flat_len);
    /* fill YOUR CSR walk lists (counts ntx*nty, offsets ntx*nty+1, flat
     * marks): every tile list near-to-far — walk it in your shader and
     * solve; the v71 front-to-back skip falls out for free (a prim whose
     * whole t-interval is provably beyond your current winner can be
     * skipped by the same 3-flop test the module uses). */

/* ---- the GPU upload (read pointers; layouts above) ---- */

LILA_API const LilaMosaicHot *lila_mosaic_hot_ptr(void);   /* 16 B x count  */
LILA_API const LilaMosaicCold *lila_mosaic_cold_ptr(void); /* 48 B x count  */
LILA_API const uint8_t *lila_mosaic_prep_ptr(void);        /* 76 B x count:
    reject/skip constants (oc, oc^2, rb^2, t_base, ident) then the local
    camera (lx,ly,lz) and the world->local rotation rows (r0x..r2z). A
    shader may recompute all of it from the cold row instead — the same
    fixed expressions. */
LILA_API const uint16_t *lila_mosaic_order_ptr(void);      /* the draw order */

/* ---- verification (the oracle) + gameplay (exact probes) ---- */

LILA_API int32_t lila_mosaic_render_tile(uint32_t tx, uint32_t ty,
                                         LilaMosaicHit *out, uint32_t cap,
                                         uint64_t *out_stats /* or NULL: 6
                                           u64 lanes — visited, rejected,
                                           skipped, glow_adds, solid_traces,
                                           solid_hits */);
    /* the CPU oracle: tile (tx,ty) -> packed rows (npx*npy, row-major
     * within the tile). The tile's list is assembled from the same plan
     * the bins were filled from — oracle and feed cannot disagree.
     * Returns rows written, or a named code. */
LILA_API int32_t lila_mosaic_trace(uint32_t id, float dx, float dy, float dz,
                                   float *out_t, uint8_t *out_detail);
    /* EXACT closed-form raycast vs prim id (origin = frame()'s camera;
     * dir need not be normalized — t is in the dir's units). Returns 1
     * hit / 0 miss / < 0 error. ~45 flops, no acceleration structure
     * beyond the resident table. */
LILA_API int32_t lila_mosaic_normal(uint32_t id, float dx, float dy, float dz,
                                   float t, uint8_t detail, float *out_n3);
    /* the hit's unit world normal (outward) — pass back what trace gave
     * you. Analytic gradient, one code path with the pixel loop. */
LILA_API int32_t lila_mosaic_error_name(int32_t code, char *out, uint32_t cap);
    /* NUL-terminated name of a lila_mosaic_* code (the pak discipline). */


/* ---------- v17.2: delta snapshots (rollback memory + netcode wire) ------ */

/* LDL1: a full LSA1 snapshot minus the unchanged words (regions of
 * differing u32s + the three host scalars). Pairs with the BASE full
 * snapshot it was saved against:
 *     lila_snapshot_save(base, sz);            // once
 *     ... frames ... ;
 *     n = lila_delta_save(base, sz, dst, max);// per frame, tiny
 *     ... later ...
 *     lila_delta_load(base, sz, dst, n);       // == snapshot_load at that
 *                                              //   frame, verified by hash
 * Invariant: hash(delta_load(base,d)) == recorded chain hash. The host
 * owns the base<->delta pairing. Typical cost: 1-4KB/frame vs 2MB. */
uintptr_t lila_delta_max(void);
uintptr_t lila_delta_save(const uint8_t *base, uintptr_t base_len,
                          uint8_t *dst, uintptr_t dst_len); /* 0 = no room */
int32_t   lila_delta_load(const uint8_t *base, uintptr_t base_len,
                          const uint8_t *delta, uintptr_t delta_len);

/* v26.2: OPT IN to page-tracked delta encoding (netcode hosts).
 * While enabled, every engine store marks a page bitmap that drains ONLY
 * when a full snapshot is captured — so lila_delta_save against the base
 * saved at the LAST capture compares only pages that actually changed:
 * O(changed pages) instead of O(image). At the 8MB profile a 60-frame
 * delta drops ~2.1ms -> microseconds-scale for per-frame deltas.
 * Deltas against any OTHER base (older checkpoint, interleaved ring
 * saves, post-restore state) automatically take the exact full-scan path
 * — never stale; the region format is byte-identical either way.
 * Cost: one byte store per engine store-span while ON, zero when OFF
 * (the default). Call BEFORE the capture that becomes your delta base. */
void lila_delta_tracking_enable(int on);
/* Diagnostics: count of delta saves that took the tracked fast path so
 * far — lets a host verify its save-base-then-delta flow actually arms
 * tracking (any other base pairing silently falls back to the exact
 * full scan: correct, but O(image)). */
uintptr_t lila_delta_tracked_hits(void);

/* ---------- v17.2: built-in history ring (instant rewind) ---------------- */

/* Opt-in recorder: when started, EVERY lila_frame() is delta-captured
 * into a 512-slot ring (keyframe every 64 frames). seek() restores any
 * buffered frame and truncates the future (GGPO semantics); recording
 * resumes from there. An external lila_snapshot_load is detected (frame
 * counter jump) and the ring restarts — a host can mix its own rollback
 * with the ring safely. Deterministic: capture is read-only. */
int32_t  lila_history_start(uint32_t frames); /* slots, <= 512; -1 if 0 */
void     lila_history_stop(void);
int32_t  lila_history_begin(void);  /* oldest buffered frame, -1 = empty */
int32_t  lila_history_frames(void); /* buffered count                  */
int32_t  lila_history_seek(uint32_t frame);    /* frame, -1 = not buffered */

/* ---------- v17.2: sprite manifest (path B asset discovery) -------------- */

/* The sprite table the loader placed in flat memory, in the SAME 14B
 * vert layout as the render stream (i16 x, i16 y, u16 uv, u32 rgba,
 * u16 token; coordinates sprite-local). Rasterize each sprite once at
 * boot into a Texture2D (or build a mesh) and you can render ANY
 * cartridge's path-B entities with zero game-specific host code. */
int32_t        lila_sprite_count(void);
int32_t        lila_sprite_vert_count(uint32_t i); /* -1 = OOB */
const uint8_t *lila_sprite_verts(uint32_t i);      /* NULL = OOB */

/* ------------- v29: TEXTURE MAPPING PLANE (FORGE atlas decisions) ---------
 *
 * The engine STORES render-interpretation metadata; the host OWNS the
 * pixels. FORGE packs every sprite-bound texture decision into ONE RGBA32
 * atlas page (forgepack section "ATL1": u32 w, u32 h, then rows) with the
 * per-sprite placements in "ATLS" (u16 count + rows {sprite u16, tex u16,
 * x,y,w,h u16}); PGX-decided sprites ride "PGXS" (u16 count + rows
 * {sprite u16, tex u16}) pointing at their PGX1 rect-quad geometry — the
 * texture IS geometry, no texels exist. The manifest carries a readable
 * "atlas" object mirroring all of it.
 *
 * The MAPPING lives in the engine, OUTSIDE the hashed image — the v23
 * pointer-overlay doctrine applied to textures: never hashed, never
 * snapshotted, never on the wire (test_v29texmap pins the red line: the
 * hash chain, snapshots, the render stream AND the draw-list are all
 * install-blind). The engine's own render path never consults it —
 * v66: the stream is the record and GPU hosts are the only renderers.
 *
 * HOST CONTRACT (the reference: hosting/examples/wgpu_host):
 *   1. lila_init(cart) FIRST; then install rects AT BOOT (before the
 *      first frame) from the forgepack's ATLS rows — lila_texture_install
 *      is for boot-time mapping, exactly like overlay installs;
 *   2. build your GPU-side sprite vert tables from lila_sprite_verts:
 *      for an installed sprite the uv bytes of YOUR COPY are the
 *      page-normalized sampling coords (map the sprite's local vert
 *      bbox onto the rect); the cart's hashed uv bytes keep their CPU
 *      meaning (pattern coords) — same wire format, two readings;
 *   3. per frame, render through the v27 draw-list as usual: a batch
 *      whose sprite has a rect takes your textured pipeline; PGX
 *      sprites draw as flat rect quads from PGX1 (their colors ARE
 *      the content); uninstalled sprites stay flat;
 *   4. a fresh cart load CLEARS the plane (sprite ids are cart-local —
 *      re-install from the new manifest);
 *   5. lila_texture_rect in the render loop replaces per-frame
 *      manifest parsing. */
int32_t  lila_texture_install(uint16_t sprite, uint16_t x, uint16_t y,
                              uint16_t w, uint16_t h); /* 0 ok, -1 bad id */
int32_t  lila_texture_rect(uint16_t sprite, uint32_t out[4]);
    /* out = x,y,w,h (u32s). 0 installed, -1 none (PGX geometry,
     * unpacked format, or plain flat sprite — render those your way) */
uint32_t lila_texture_count(void);   /* installed rects this cart */
void     lila_texture_clear(void);    /* host-side wipe without reload */

/* ------------- v55: THE DISPATCH-TABLE HOST SURFACE (wire v15) ---------
 *
 * The audit 26.4 line: "Dispatch tables grow runtime-resizable above
 * their 255-entry cap." The cart's tables now carry u16 keys (a key
 * above 255, or a 256th entry, forces the wire's v15 header + the wide
 * dispatch trailer); THIS surface is the runtime half — read, rebind,
 * and GROW the mapping between loads, the same doctrine as live-patched
 * globals (host-owned input, deterministic given identical host calls):
 *   - key <= 255 rebinds the direct-map slot IN the hashed flat image
 *     (a live-patch in the strict sense — snapshots and hashes see it);
 *   - key > 255 rebinds/extends the engine's module-side wide plane
 *     (never hashed — the texture-map doctrine; the SIMULATION effects
 *     are hashed through the fns that run, so two hosts making the same
 *     calls stay bit-identical);
 *   - a fresh cart load RESETS both planes to the cart's baked mapping.
 * MISS LAWS (v55, documented once here): an unmapped NARROW key calls
 * fn 0 (the legacy zero-fill law, frozen); an unmapped WIDE key skips
 * the dispatch and bumps the lila_table_misses() diagnostic. */
uint32_t lila_table_count(void);   /* dispatch tables this cart (0..8) */
int32_t  lila_table_get(uint16_t table, uint16_t key, uint16_t *out_fn);
    /* 0 ok (*out_fn written; 0xFFFF = unmapped), -6 table out of range */
int32_t  lila_table_set(uint16_t table, uint16_t key, uint16_t fn_idx);
    /* 0 ok; -6 table out of range; -8 fn_idx not this cart's fn;
     * -9 a NEW wide key exceeds the profile's MAX_WIDE_TBL */
uint32_t lila_table_misses(void);  /* unmapped WIDE-key dispatches since load */

/* ------------- v56: THE LOCALE SELECTION SURFACE ------------------------
 *
 * The audit's 26.4 line: "The Phase 24 string plane matures into a
 * loc-ready text table keyed by handle." The cart declares per-locale
 * overrides of a text handle (text { #a: "Hello", #a@1: "Bonjour" });
 * the variants ride the wire's locale trailer (v16, flags bit 8) into a
 * MODULE-SIDE plane — never hashed, never snapshotted (the texmap
 * doctrine: locale is PRESENTATION, not simulation). THIS surface picks
 * the active locale, between loads or mid-run:
 *   - the FALLBACK LAW holds at every locale: a handle the active
 *     locale does not override draws its locale-0 string — every handle
 *     resolves at every locale;
 *   - a locale switch writes NOTHING into engine memory — the state
 *     hash moves only through the different string a subsequent
 *     draw_text emits into the hashed vertex stream;
 *   - a fresh cart load RESETS the selection to locale 0.
 * The differential harness (scripts/lila_aot_diff.c) honors the LILA_LOC
 * env var through this same surface. */
uint32_t lila_loc_count(void);     /* locales this cart declares (>= 1;
                                      ids 0..count-1 are selectable) */
uint32_t lila_loc_get(void);       /* the active locale (0 after load) */
int32_t  lila_loc_set(uint8_t loc);
    /* 0 ok; -6 loc >= the cart's declared locale count (the cart knows
     * its locales — picking one it does not ship is loud by design) */

/* ------------- v49: THE PACK PLANE (.lilapak — P26.1) -------------------
 *
 * FORGE seals its sidecars into ONE container: game.lilapak (LPAK1) =
 * the JSON manifest as region 0 (tag "LMAN") + every forgepack section
 * as a region in directory order, byte-identical payloads, every
 * region sha256-locked in the TOC, the TOC digest-locked by the
 * header. THE ENGINE IS THE CONSUMER: lila_pak_load verifies the whole
 * lock chain + the FGM1 mesh contract once, then serves ZERO-COPY
 * views into YOUR buffer — the wgpu host and the editor ask the
 * engine and never parse a byte (the Unity/Unreal importers may keep
 * reading the loose game.forgepack; the pak is additive).
 *
 * THE POINTER CONTRACT (the v23 overlay doctrine): the buffer is
 * BORROWED, never copied. It must be 16-byte aligned (malloc'd blocks
 * and mapped files qualify) and stay valid until lila_pak_clear, the
 * next lila_pak_load, or the next lila_init — a cart load CLEARS the
 * plane (the pak's manifest pins the PREVIOUS cart's libyte sha256;
 * views into a stale pairing are a silent content bug). Install AFTER
 * lila_init, BEFORE the first frame (same discipline as the texture
 * plane). The plane is OUTSIDE the hashed image: never hashed, never
 * snapshotted, never on the wire.
 *
 * THE LOUD CONTRACT: every lie fires a NAMED negative code, and a
 * failed load installs NOTHING — lila_pak_error_name renders the
 * text (36 codes: tamper, truncation, bounds, overlap, alignment,
 * caps, the FGM1 mesh-contract classes, and the v63 RIG1 classes).
 *
 * THE DEQUANTIZATION RECIPE stays a HOST concern (presentation is
 * the host's business): pos = bb_min + q/32767 * bb_extent per axis,
 * octahedral i8x2 normals, u16 UVs — lila_pak_mesh_bbox serves the
 * box. scripts/pakprobe.c pins the whole walk in C. */

/* v63 - THE TYPED RIG VIEWS (the "decoded views for non-MESH sections"
 * backlog item, closed): a skinned import rides TWO regions at the SAME
 * index - MESH#i (the bind-pose FGM1) + RIG1#i (the rig). Until v63 the
 * engine parsed MESH regions only and RIG1 rode as a sealed region
 * served RAW (lila_pak_region/_ptr - a host hand-decoded it; the Unity
 * importer's DecodeRig was the reference). NOW the engine parses RIG1 at
 * load exactly like the FGM1 half - validated against the full reader
 * contract (magic; joint_count 1..=256, the u8 slot space; THE PAIRING
 * LAW: RIG1#t completes exactly one MESH#t, by tag index; the extent
 * lands EXACTLY on the region end; THE CROSS-SECTION LAW: vert_count ==
 * the paired MESH's own; parents in [-1, joint_count) and PARENTS-FIRST;
 * every IBM / rest TR / rest RQ cell finite; every influence joint slot
 * < joint_count; every influence row summing to 256 EXACT - the quant
 * law) - and serves the typed views below, zero-copy into your buffer.
 * Layout (emit_rig): magic "RIG1", u32 joint_count, u32 vert_count,
 * joint_count x i32 parent (-1 = no parent in this skin), joint_count x
 * 16 f32 IBM (column-major, cell-for-cell the LILA m4 order AND Unity's
 * Matrix4x4), joint_count x (3 f32 rest-tr + 4 f32 rest-rq xyzw), then
 * vert_count influence rows of 12 B. Row i pairs with MESH vert i. The
 * WEIGHTS->TRANSFORMS decode stays a HOST concern (the manifest
 * doctrine): the engine serves verified views, and the host skins.
 * scripts/rigview_probe.c pins the whole typed surface in C. */

/* The FGM1 meshlet row, byte-for-byte (32B, no padding — the table is
 * zero-copy into your buffer). Tri ranges tile [0, tri_count) and vert
 * ranges tile [0, vert_count) exactly (validated at load — the writer
 * partitions the streams); center/radius are world-space culling
 * bounds. */
typedef struct {
    uint32_t tri_first, tri_count;
    uint32_t vert_first, vert_count;
    float    center[3];
    float    radius;
} LilaPakMeshlet;

/* One LOD level, repacked at load (28B). first_id indexes THIS mesh's
 * flat id list (lila_pak_mesh_lod_ids); the ids are meshlet ordinals
 * in the forge's merge order; max_error is the measured bound growth
 * in world units. 0 levels = full detail ("draw all meshlets"). */
typedef struct {
    uint32_t first_id, n_ids;
    float    max_error;
    float    center[3];
    float    radius;
} LilaPakLod;

/* v63: one RIG1 influence row, byte-for-byte (12B, zero-copy into your
 * buffer). joints are the parents-first slot space; weights are
 * Q0.8-of-256 cells and every row sums to 256 EXACT (validated at load
 * - the quant law). Row i pairs with MESH vert i. */
typedef struct {
    uint8_t  joints[4];
    uint16_t weights[4];
} LilaPakInfluence;

int32_t        lila_pak_load(const uint8_t *ptr, uintptr_t len);
    /* verify + install; returns the region count, or a negative named
     * code. A failed load installs NOTHING. */
void           lila_pak_clear(void);
int32_t        lila_pak_region_count(void);    /* -1 = not loaded */
int32_t        lila_pak_region(uint32_t i, uint8_t out_tag[4],
                               uint32_t *out_index, uint32_t *out_len);
    /* 0 ok; -1 = not loaded / OOB. Region 0 is always LMAN — the JSON
     * manifest (entity-name bindings, atlas placements), host-read. */
const uint8_t *lila_pak_region_ptr(uint32_t i); /* verified bytes, NULL = none */

int32_t        lila_pak_mesh_count(void);      /* MESH regions, in file order */
int32_t        lila_pak_mesh_region(uint32_t i);/* region ordinal of mesh i */
int32_t        lila_pak_mesh_vert_count(uint32_t i);
const uint8_t *lila_pak_mesh_verts(uint32_t i);
    /* n rows x 12B packed: i16x3 pos + i8x2 octa normal + u16x2 uv */
int32_t        lila_pak_mesh_tri_count(uint32_t i);
const uint32_t *lila_pak_mesh_indices(uint32_t i); /* n_tris x 3, meshlet-grouped */
int32_t        lila_pak_mesh_meshlet_count(uint32_t i);
const LilaPakMeshlet *lila_pak_mesh_meshlets(uint32_t i);
int32_t        lila_pak_mesh_lod_count(uint32_t i);
const LilaPakLod     *lila_pak_mesh_lods(uint32_t i);
const uint32_t *lila_pak_mesh_lod_ids(uint32_t i);
int32_t        lila_pak_mesh_bbox(uint32_t i, float out_min[3],
                                  float out_extent[3]); /* the dequant box */

/* v63: THE TYPED RIG VIEWS — RIG1#i completes MESH#i (validated at load
 * against the full reader contract, served zero-copy). The joins work
 * both ways; every error is a load-time fire, query-time -1 is the
 * "no answer" convention the mesh queries already serve. */
int32_t        lila_pak_rig_count(void);       /* RIG1 regions, in file order */
int32_t        lila_pak_rig_region(uint32_t i);/* region ordinal of rig i */
int32_t        lila_pak_rig_mesh(uint32_t i);  /* the paired mesh ordinal */
int32_t        lila_pak_mesh_rig(uint32_t m);
    /* the rig completing mesh m; -1 = STATIC (no RIG1#m — the mixed-file
     * law's runtime face), the same "no answer" -1 as not-loaded/OOB */
int32_t        lila_pak_rig_joint_count(uint32_t i);
int32_t        lila_pak_rig_vert_count(uint32_t i);
    /* == the paired MESH's own vert_count (the cross-section law, served) */
const int32_t *lila_pak_rig_parents(uint32_t i);
    /* joint_count rows; -1 = no parent in this skin; PARENTS-FIRST */
const float    *lila_pak_rig_ibms(uint32_t i);
    /* joint_count x 16, column-major (Unity's Matrix4x4 layout; cells
     * 12/13/14 are the translation) */
const float    *lila_pak_rig_rest_tr(uint32_t i);  /* joint_count x 3 */
const float    *lila_pak_rig_rest_rq(uint32_t i);  /* joint_count x 4, xyzw */
const LilaPakInfluence *lila_pak_rig_influences(uint32_t i);
    /* vert_count rows; row i pairs with MESH vert i */

int32_t        lila_pak_error_name(int32_t code, char *out, uint32_t cap);
    /* NUL-terminated text, at most cap-1 bytes; returns the full
     * length, -1 unknown. The loud contract, consumable. */

/* ---------------- audio ---------------- */

/* Pull i16 mono PCM. Call ONCE per frame with 735 samples AFTER
 * lila_frame() (audio phase lives in the hashed memory — skipping it
 * forks the hash chain). Returns samples written. */
uintptr_t lila_audio_fill(int16_t *dst, uintptr_t samples);

/* ---------------- entity bridge: path B (read tables) ------------------- */

/* Walk the typed-field registry (SPEC.md "typed-field registry") to find
 * fields by schema, then per type: iterate live slots, read fields, drive
 * transforms. This is the data source when you render with YOUR sprites. */
int32_t  lila_entity_types(void);
int32_t  lila_entity_count(uint32_t type);
int32_t  lila_live_ents(void);

int32_t  lila_tf_count(void);
int32_t  lila_tf_ent(uint32_t tf);   /* 0xFF = global, else entity type */
int32_t  lila_tf_off(uint32_t tf);   /* byte offset in the 32B dense row */
int32_t  lila_tf_bits(uint32_t tf);  /* field width in bits */
int32_t  lila_tf_vt(uint32_t tf);   /* value type (0 = fixed Q24.8) */
int32_t  lila_tf_cold(uint32_t tf);  /* 1 = cold row (8B stride) */

int32_t  lila_next_live(uint32_t type, uint32_t from_idx); /* idx or -1 */
int32_t  lila_gen(uint32_t type, uint32_t idx);             /* slot generation */
uint32_t lila_make_handle(uint32_t gen, uint32_t idx);      /* (gen<<20)|idx */

int32_t  lila_field_read(uint32_t tf, uint32_t handle);
void     lila_field_write(uint32_t tf, uint32_t handle, int32_t v); /* next frame visible */
int32_t  lila_global_read(uint32_t tf);
void     lila_global_write(uint32_t tf, int32_t v);

/* v25: batched entity pull — ONE call per type per frame instead of
 * (1 + fields) FFI calls per entity. Walks live slots in slot order and
 * writes packed rows:
 *     row r = { uint32_t slot; uint32_t handle; int32_t lanes[n_tfs]; }
 *     row_bytes = 8 + 4*n_tfs  (little-endian, packed, no padding)
 * Each lane equals lila_field_read(tfs[k], handle) exactly — same soft-land
 * semantics (out-of-registry tf lanes read 0; dead/stale slots are never
 * walked). handle = (gen<<20)|slot: stable identity across respawns.
 * Returns rows written; return == cap_rows means MORE live entities exist
 * (compare lila_entity_count(type) and re-buffer). Returns negative on
 * error: -1 bad type, -2 n_tfs out of range (1..32), -3 a requested tf is
 * wider than 32 bits (f64/vec4 fields stay on the overlay / per-field
 * APIs — a loud refusal beats a silent truncation).
 * Measured at 2048-entity scale: ~3x the per-field walk; the bigger win is
 * determinism of layout — the host reads packed i32 lanes, not scattered
 * ABI returns. */
int32_t  lila_ent_pull(uint32_t type,
                       const uint16_t *tfs, uint32_t n_tfs,
                       uint8_t *dst, uint32_t cap_rows);

/* ---------------- SRAM persistence ---------------- */

uint8_t *lila_sram_ptr(void);      /* 256B battery block; copy BEFORE init */
uintptr_t lila_sram_size(void);
int32_t  lila_sram_dirty(void);    /* 1 once per change (poll + persist) */

/* ---------------- build profile + diagnostics ---------------- */

int32_t  lila_cap_types(void);
int32_t  lila_cap_ent(void);
int32_t  lila_cap_verts(void);
int32_t  lila_cap_instr(void);
int32_t  lila_screen_w(void);      /* declared viewport */
int32_t  lila_screen_h(void);
int32_t  lila_world_w(void);       /* simulation bounds */
int32_t  lila_world_h(void);
int32_t  lila_last_error(void);    /* loader rc of the last load attempt */
int32_t  lila_stream_dropped(void);/* cumulative budget drops */
int32_t  lila_spawn_denied(void);  /* cumulative pool-full denials */

/* ---------------- Slice 5: liblila_hal clean game/host ABI ----------------
 * 15 core calls: lifecycle/version, deterministic tick/input/hash/snapshots,
 * deterministic presentation (meshlets, analytic prims, HUD glyphs, 2D quads,
 * 64x48 RGBA present) and deterministic spatial audio. Full contract in
 * docs/LILA_HAL.md. WASM twins use the same names; pointer arguments become
 * linear-memory offsets for submit_*, present_rgba, pull_audio, snapshot_*. */
LILA_API int32_t  lila_hal_init(const uint8_t *blob, uintptr_t len);
LILA_API int32_t  lila_hal_version(void);
LILA_API int32_t  lila_hal_submit_meshlets(const uint8_t *records, uint32_t count);
LILA_API int32_t  lila_hal_submit_analytic(int32_t kind, int32_t a, int32_t b,
                                           int32_t c, int32_t d, uint32_t rgba);
LILA_API int32_t  lila_hal_submit_hud_glyphs(const uint8_t *records, uint32_t count);
LILA_API int32_t  lila_hal_submit_2d_quads(const uint8_t *records, uint32_t count);
LILA_API int32_t  lila_hal_present_rgba(uint8_t *out, uint32_t out_len);
LILA_API int32_t  lila_hal_play_spatial_voice(int32_t src_x, int32_t src_z,
                                              int32_t listen_x, int32_t listen_z,
                                              int32_t gain_q8, int32_t wave,
                                              int32_t freq_hz, int32_t duration_ms);
LILA_API int32_t  lila_hal_pull_audio(int16_t *dst, uint32_t samples);
LILA_API uint32_t lila_hal_read_input(void);
LILA_API int32_t  lila_hal_step_tick(void);
LILA_API uint64_t lila_hal_state_hash(uint32_t frame);
LILA_API uintptr_t lila_hal_snapshot_size(void);
LILA_API int32_t  lila_hal_snapshot_save(uint8_t *dst, uintptr_t len);
LILA_API int32_t  lila_hal_snapshot_load(const uint8_t *src, uintptr_t len);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* LILA_H */

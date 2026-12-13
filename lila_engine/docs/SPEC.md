# LILA Language Specification (v1, frozen)

LILA = **L**ightweight **I**nteger **L**anguage for **A**rcade.
A compile-time-compiled DSL for deterministic 2D arcade games. Strict Q24.8
fixed-point; no runtime strings; `#atom` resource symbols; bit-packed entities.

This is the internal working spec. User-facing doc: `docs/LANGUAGE.md`.

## Lexical
- Comments: `//` to end of line.
- Identifiers: `[A-Za-z_][A-Za-z0-9_]*`.
- Atoms: `#` + identifier, e.g. `#shoot`. Atoms are compile-time symbols
  (interned per domain table: sound, key, text, scene, sprite, music, anim, sfx).
  Raw string literals are ONLY allowed in `text {}` declarations — the language
  bans runtime strings everywhere else.
- Integer literals: decimal `42`, hex `0x3AF` (fits u32).
- Fixed literals: `0.25`, `-6.5` (compiled to Q24.8 i32; 8 fractional bits,
  2 decimals max).
- Keywords: game sound key text scene sprite music sfx anim entity global
  table fn let if else while for spawn kill sfx music stop_music goto draw
  draw_text draw_num call rand sin cos ang fixed call_count true false cold.
  (Note: `sfx`/`music` are both decl keywords and statement keywords —
  context disambiguates.)
- Operators: `+ - * / % & | ^ << >>` `== != < > <= >=` `&& || !` `= += -= *=`
  `( ) { } [ ] , ; : ?`
- No `?` ternary (keep parser small). Boolean ops are `&& || !`.

## Top-level declarations (in order)
1. `game { title: "..." (the only string outside text{}), width: 512, height: 512, wrap: true }`
   width/height must be power-of-two ints if wrap:true (compiler emits `& (w<<8 - 1)` masks).
2. `sound { #shoot, #explode, ... }` — declares sound-effect atoms.
3. `key { #left, #right, ... }` — input atoms → bits of the 4-byte input bitmask.
   First 32 keys map to bits 0..31 of the u32 at address 0.
4. `text { #score_label: "SCORE", #over: "GAME OVER" }` — the ONLY strings.
5. `scene { #play: start_play, #over: start_over }` — atom → 0-arg fn.
6. `sprite #ship (16) { poly [...] fill: 0x33AAFF; ... }` — vector sprites.
   `(16)` = hit radius in px (for compiler-side collision checks/documentation).
   `poly [ x0,y0, x1,y1, ... ]` = closed polygon, integer pixel coords,
   origin at sprite center. Modifiers: `fill: 0xRRGGBB`, optional
   `grad: 0xRRGGBB` (per-vertex color lerp), `add: true` (additive blend token),
   `pat: flat|noise` (uber-shader pattern token bits).
   Compiler: polygon → triangle fan → 14-byte quantized vertices
   (i16 pos, u16 uv, u32 rgba, u16 token).
7. `music #track1 { bpm: 150, square: [C4 - E4 - G4 ...], tri: [C2 ...], noise: [x . x .] }`
   16 steps per voice. Notes: `C4`..`B8` (semitone index), `-` = hold,
   `.` = silence, `x` = noise hit. Optional `vol: 0..15` per voice.
8. `sfx #shoot { wave: square, freq: 880, sweep: -400, decay: 12, vol: 12 }`
   wave ∈ square|tri|noise|saw. freq Hz, sweep Hz/sec, decay in 1/60s units, vol 0..15.
9. `anim #wave { keys: [ (0,0), (30,40), (60,10), (90,40) ] }`
   Compiler compresses keyframes → cubic Hermite control points (RDP simplify +
   Catmull-Rom tangents). Runtime O(1) evaluation. Values are fixed.
10. `entity Enemy { x: fixed, y: fixed, vx: fixed, vy: fixed, hp: u = 5, ... }`
    Field types: `fixed` (Q24.8 i32), `uN`/`sN` (N=1..16 bit ints), `bool`,
    `ang` (u16, 0..4095 = 0..360 degrees), plain `u`/`s` = width inferred from
    initializer (minimum 4 bits; no default → u8).
    `cold field: ...` marks seldom-used fields → sparse side-table storage.
    Default values after `=` (int or fixed literal; `true`/`false` for bool).
    Plain `u`/`s` width = inferred from initializer, minimum 4 bits
    (e.g. `hp: u = 3` → u4; range 0..15). Field names are globally unique
    across entities (enables direct field-id ops).
11. `global { score: u16 = 0, wave: u = 1, ... }` — same field types, no `cold`.
    Globals live at comptime-known offsets in the flat buffer (live-patchable
    from JS/native — "0-cost runtime tweaking").
12. `table behaviors { 0: enemy_drift, 1: enemy_sine, 2: enemy_chase }`
    u8-keyed fn dispatch (the Wasm-Table-style behavior registry).
13. `fn` declarations — kinds by shape (auto-run vs helper):
    - `fn init()` — runs once at startup (alias: `fn start()`).
    - `fn update()` — runs every frame, FIRST (global logic).
    - `fn update(e: T)` — runs once per live entity of T, logic pass,
      entity-declaration order.
    - `fn draw()` — runs every frame, LAST (HUD).
    - `fn draw(e: T)` — per live entity, render pass, declaration order.
      Draw fns may ONLY contain draw*/sfx/music statements (checker-enforced).
    - Any other name = helper: `call name;` / `call name(a1, a2);` 0-2 params
      of any simple type (fixed/int/bool/ang) or an entity ref.
    Scene fns (referenced by `scene {}`) are 0-arg helpers invoked by `goto`.
    Table fns are entity-helpers invoked via `call table[k](e);`.

## Statements
- `let name = expr;` — local (fixed/int/bool/ang/entity-ref typed by checker).
- `if cond { } else { }` / `else if` chains.
- `while cond { }`
- `for (b: Bullet) { }` — iterate live entities (bitmap ctz order = ascending index).
- `spawn Enemy { x: e.x, y: 16, vx: 0, vy: 0.5 };` or `spawn Enemy;` (defaults).
  Field init exprs evaluated in written order.
- `kill e;` — kill entity referenced by local/param (gen++ on its slot).
- `sfx(#shoot);` `music(#track1);` `stop_music();`
- `goto(#play);` — switch scene + call its fn.
- `draw(#ship, e.x, e.y, rot, scale, 0xRRGGBBAA);` — rot: ang expr, scale: fixed.
- `draw_text(#score_label, x, y, 0xRRGGBBAA);` `draw_num(expr, x, y, 0xRRGGBBAA);`
  (draw_num renders the integer part of a fixed value, or an int value).
- `call name;` / `call name(expr, expr);` — helper call (0-2 args).
- `call behaviors[e.behavior](e);` — table dispatch. Only indirect call form.
- `return;` — early return from current fn.
- Assignment: `target = expr;` `+=` `-=` `*=` for fixed/int targets.

## Expressions
- Literals: int (u32 range), fixed (Q24.8), `true`, `false`.
- Atoms in expression position: only as args to `key(#x)`, `sfx(#x)`, ...,
  `draw(#x,...)`, `anim(#x, t)`, `music(#x)`, `draw_text(#x,...)`, `goto(#x)`.
- `key(#left)` → bool (bitmask test).
- `sin(a)`, `cos(a)` — arg is `ang` (u16 0..4095); returns fixed. LUT-based.
- `ang(x)` — cast fixed/int → ang (scales: 360deg == 4096).
- `fixed(x)` / `int(x)` — explicit casts.
- `rand(N)` → u32 in 0..N-1 (deterministic LCG, seed in globals area).
- `anim(#id, t)` → fixed (t int frame counter; t wraps mod curve duration) —
  Hermite eval. RDP-simplified keys → control points.
- `count(Enemy)` → u16 number of live entities (int type).
- `self` is NOT a keyword; the entity param name is arbitrary (`e` by convention).
- Field access on entity locals/params: `e.hp`. On globals: bare name.
- Precedence (low→high): `||` < `&&` < comparisons < `& | ^` < `<< >>` <
  `+ -` < `* / %` < unary `- !` < postfix `.field` / calls / atoms.
- Type rules (checker): fixed⊕fixed→fixed; int⊕int→int (i32 internally,
  range-checked on store to bit-packed fields); **int widens to fixed
  implicitly in mixed arithmetic/comparison/assignment** (C int→double
  analogy); bool only with `&& || !` and comparisons; ang accepts int
  literals in +/- and passes to sin/cos/draw via explicit `ang()` cast or
  ang-typed exprs; comparisons yield bool; Q24.8 constants fold at compile time.
- Screen convention: rot 0 = facing UP; `vx = sin(rot)`, `vy = -cos(rot)`.

## Semantics / determinism
- All spatial state Q24.8 i32. World wrap = `& (dim<<8 - 1)` (auto-applied on
  stores to `fixed` fields when game.wrap — compiler injects mask).
- i32 overflow wraps (u32/i32 two's complement) — CPU-integer-native.
- Entity handles: u32 = (gen:12 << 20) | index:20. Kill → gen++.
- Iteration order: ascending slot index via 1-bit existence bitmap ctz scan.
- rand: LCG `x = x*1664525 + 1013904223 (mod 2^32)`.
- 60 fixed steps/sec; audio pulled separately (sample-accurate tracker).

## .libyte binary format (little-endian)
```
"LIBY" u8[4], version u16 (1 or 2), flags u16 (bit0: wrap)
game: width u16, height u16
[v2 only, present iff the game declared a capacity OR world dims:]
    capacity_entities u32,
    world u32  (v7: world_w | world_h<<16; 0/absent = world == screen)
counts: nsprites u16, nmusic u16, nsfx u16, nanim u16, nentities u8,
        nglobals u8, nfields u16, nfns u16, ntables u8, natoms_total u16
atom tables: for each domain (sound,key,text,scene,sprite,music,anim,sfx):
    count u16, then per atom: id u16 (+ for text: len u8 + utf8 bytes)
entity schemas: per entity: name_hash u32, nfields u8, max_live u16;
    per field: name_hash u32, ty u8 (0=fix,1=uN,2=sN,3=bool,4=ang),
    bits u8 (fixed=32,bool=1,ang=16), cold u8, default u32
globals: same field encoding (all dense)
sprites: per sprite: nverts u16, token_base u16; per vertex: 14B
    (i16 x, i16 y, u16 u, u16 v, u32 rgba, u16 tok)
music: per track: bpm u16, per voice(4): nsteps u8, vol u8, rows u16[]
    (note<<4 | vol nibble; 0xFFF note=off, 0xFFE=hold)
sfx: per program: wave u8, freq u16, sweep i16, decay u8, vol u8
anim: per curve: nkeys u8, per key: (t u16, p0 i32, m0 i32, p1 i32, m1 i32)
code section:
    fn table: per fn: entity_param u16 (0xFFFF=none), nlocals u8,
              code_offset u32, code_len u32
    table dispatch: per table: n u8, entries: (u8 key, u16 fn_idx)
    v55 wide dispatch trailer (v15 + flags bit 7 ONLY — rides between
              the table dispatch section and the scene map; a cart carries
              it iff any table has a key above 255 or more than 255
              entries, which is also what forces the v15 header):
              n_wide u8, then per wide table: table u8, n u16,
              entries: (key u16, fn u16). Narrow keys here route to the
              same direct-map slot the legacy section fills (the 256th
              entry — the u8 count cannot spell it). The loader enforces
              ver 15 <=> bit 7 in BOTH directions (tamper floor).
    scene map: per scene atom: fn_idx u16
    huffman table: nleaf u16, 256 entries of (symbol u8, len u8) canonical
    code stream: huffman-packed opcodes + fixed-width operands, bit-LSB-first
data pool: u32 constants
```
Opcode stream: each instruction = Huffman-coded opcode byte (canonical,
max code len 8 → single 256-entry decode LUT) followed by fixed-width operand
bytes (u8/u16/u32 immediates as declared per opcode). NOT byte-aligned —
operands are bit-packed LSB-first too (true bitstream compaction).

## Opcodes (u8 symbol space; typed ops)
```
0x00 NOP
0x01 PUSH_S8   s8          0x02 PUSH_S32  pool_idx u16
0x03 LD_LOCAL  u8          0x04 ST_LOCAL  u8
0x05 LD_GLBL   field u16   0x06 ST_GLBL   field u16
0x07 LD_ENT    slot u8, field u16   0x08 ST_ENT slot u8, field u16
0x09 ADD_F 0x0A SUB_F 0x0B MUL_F 0x0C DIV_F     (Q24.8)
0x0D ADD_I 0x0E SUB_I 0x0F MUL_I 0x10 DIV_I 0x11 MOD_I
0x12 AND_I 0x13 OR_I 0x14 XOR_I 0x15 SHL 0x16 SHR
0x17 AND_B 0x18 OR_B 0x19 NOT_B 0x1A NEG
0x1B EQ_F 0x1C NE_F 0x1D LT_F 0x1E GT_F 0x1F LE_F 0x20 GE_F
0x21 EQ_I 0x22 NE_I 0x23 LT_I 0x24 GT_I 0x25 LE_I 0x26 GE_I
0x27 SIN 0x28 COS                     (ang→fixed, LUT)
0x29 RAND_MAX s32                     (0..max-1)
0x2A ANIM curve u16                   (t on stack)
0x2B KEY atom u16                     (→bool)
0x2C JMP rel_s16  0x2D JZ rel_s16  0x2E JNZ rel_s16
0x2F FOR_BGN type u8, slot u8  0x30 FOR_ADV rel_s16
0x31 SPAWN type u8, ninit u8, (field u16 × ninit)  (inits popped R→L)
0x32 KILL slot u8
0x33 SFX atom u16   0x34 MUSIC atom u16   0x35 STOP_MUSIC
0x36 GOTO atom u16
0x37 DRAW spr u16   (x,y,rot,scale,rgba on stack)
0x38 DRAW_TEXT atom u16 (x,y,rgba)   0x39 DRAW_NUM (val,x,y,rgba)
0x3A CALL_TBL table u8, slot u8      (key from slot's field on stack)
0x3B COUNT type u8
0x3C RET
0x3D CALL_FN fn u16, nargs u8        (args popped into callee locals L-R)
0x40 SHAKE amp u8                    (world-layer offset, decays)
-- v7: camera / persistence / aim math / music volume --
0x41 CAMERA          (y,x on stack, fixed: viewport center, engine-clamped)
0x42 MUSIC_VOL vol u8 (0..16 master tracker volume, 16 = unity)
0x43 SAVE            (v,ix on stack: SRAM slot ix&63 <- raw 32-bit; sets dirty)
0x44 SAVED           (ix on stack -> push slot value, raw i32)
0x45 DIST            (x1,y1,x2,y2 fixed on stack -> Q24.8 distance, i64+isqrt)
0x46 ATAN2           (dy,dx fixed on stack -> screen-convention ang, CORDIC)
0x47 CAM_X           (-> viewport top-left x, fixed)   0x48 CAM_Y
```
(The spec above lists the v1/v7 core; v8..v16 appended 0x49 SWEPT through
0x5F DRAW3DI — optimizer physics/AI, arrays, 3D camera, mat4/quat rig math,
indexed meshes — see docs/LANGUAGE.md.)

-- v17: the expression language (v4 files only; appended, never renumbered) --
```
0x60 RET_V           (v on stack -> threadlocal ret register, then pop frame)
0x61 RET_GET         (-> push the threadlocal ret register)
0x62 ITER_POP        (pop one entity iterator — break out of a for-loop)
0x63 KEY_EDGE key u8, mode u8  (mode 0 = pressed edge, 1 = released edge -> bool)
0x64 DIST_NEAR type u8, extra [x_tf u16, y_tf u16]  (x,y fixed on stack ->
       Q24.8 distance to the nearest live entity of the type; 0x7FFFFFFF if none)
0x65 M4_LOOK         (m_aid, moff, ex, ey, ez, tx, ty, tz on stack ->
       M = aim(eye->target), +Z up, column-major at m[moff..moff+15])
```

### File format v4
Same layout as v3 (including the v2 capacity/world block and the v3
trailers). Emitted iff the bytecode contains any opcode > 0x5F. Loaders
must reject unknown versions loudly (`ERR_VERSION`); runtimes built before
v17 therefore refuse v4 files instead of misdecoding them.

### File format v5 (v20/v21 — pools, memory tier, dicts)
Same layout as v3/v4 plus, after the v2 capacity/world block in the
HEADER: `mem_mb u32` (the memory tier the game is built for; 0 = the
engine default 2 MB). Trailers after the v10 parallel-groups section, in
emission order: pool schema table (flags bit 4; per pool: cap u16,
field-count u8, then per field: cell-type u8 + default i32), names
trailer (flags bit 5; str8 reflection labels), dict schema table (flags
bit 6; one u16 slot count per dict). Loaders below v20 reject v5 loudly.

### File format v6 (v23.5 — baked cold data / mesh import)
Same layout as v5 plus a FINAL trailer after the dict schema table:
```
u16  baked_count                       (ALWAYS present in v6; 0 = none)
per entry:
  u16  array id                        (global-array order; id < n_arrs)
  u32  cell count                      (4-byte cells)
  i32  cells[count]                    (little-endian, raw plane bytes)
```
The loader copies each payload straight into the array's GARR plane base
after the schema tables assign bases and before init() runs — the exact
plane bytes the old per-cell init-store path produced, at zero
instruction cost. Bounds are checked loudly (bad array id ->
`ERR_BAD_HEADER`, cells beyond the array's capacity ->
`ERR_LIMIT_ARRAYS`, truncation -> `ERR_TRUNCATED`). This is what lifted
the mesh-import cap from ~150 triangles (data-as-code, 3 instructions per
cell against the 8192-instruction budget) to the GARR plane itself
(32768 cells = ~1819 triangles at the default memory tier). Runtimes
below v23.5 reject v6 by version, never by misdecode.

### File format v7 (v23.6 — f64 pool fields, width-aware pool push)
Two changes, both loud on purpose (runtimes below v23.6 reject v7 by
version byte):

1. **Pool schema vt tags gain 5 = f64** (a TWO-cell field). The trailer
   SHAPE is unchanged — the field width is DERIVED from the tag — but a
   v6 reader would silently treat tag 5 as a 1-cell int field and corrupt
   every pool row, so the version bump is the loud gate. Field columns
   are laid out as the prefix sum of the widths (a legacy all-scalar pool
   keeps `col[f] == f` and byte-identical addresses); `PL_LD64` (0xBC) /
   `PL_ST64` (0xBD) move the (lo, hi) pair with the same
   width-test-first-drain-exactly-what-was-pushed discipline as the wide
   array ops, and `PL_PUSH` / `PL_REM` / `psort` are width-aware (psort
   keys an f64 field in IEEE-754 total order, 8 radix passes).

2. **`OP_PL_PUSH` gains a third operand** (c = the listed-field count;
   b = total CELLS — f64 fields carry two). The operand-shape change is
   why ANY cart containing a push forces v7, even an all-scalar one: a
   pre-v7 loader reads the extra-list length from b and would desync the
   whole instruction stream. Legacy carts decode byte-identically.

### File format v8 (v23.7 — the multi-cell branchless select)
ONE new opcode, one loud bump (runtimes below v23.7 reject v8 by version
byte): **`OP_SEL_W` (0xBE)** — `a` = cells per value (2 = f64 lo/hi,
4 = vec4fixed x/y/z/w). Stack: cond, then(N), else(N) pushed in that
order; pops else(N), then(N), cond, pushes the N winner cells (cell-wise
paired, lane order preserved bit-exactly). A pre-v8 loader's
unknown-opcode arm would decode 0xBE as a no-operand op and desync the
whole instruction stream, so ANY cart containing a SEL_W forces v8 — the
same desync-hazard rule as the v7 PL_PUSH reshuffle. No other section,
shape, or trailer changes (a v8 header carries every earlier block; the
loader gates each trailer on its own ver floor).

### v23.7 vec4fixed return ABI (the hidden `__ret128` table)
The ret register stays ONE 32-bit cell; a vec4fixed result is four. A fn
whose inferred return type is vec4fixed rides a hidden global fixed array
`__ret128` — one 4-CELL slot per vec4-returning fn, in fn declaration
order (cap = 4 x count). The array is a plain 1-cell Fixed array, so it
rides every existing GARR machine (v3+ wire, snapshots/rollback, both AOT
backends' native LD/ST_GARR):
- `return e` lowers to: eval e (x,y,z,w); four `ST_GARR` stores into
  cells k+3, k+2, k+1, k+0 (descending lanes — each store pops idx+val);
  push 0; `RET_V` — the ret register carries a dummy 0.
- every expression-context call lowers to: `CALL_FN`; then four
  ascending `LD_GARR` loads (k+0 .. k+3, pushing x,y,z,w) — read
  immediately after the call, so per-fn slots make recursion and
  f()+g() reentrancy-safe (same discipline as `__ret64`).
- `return;` / fall-off-the-end yields (0,0,0,0) via four zero stores.
Forge table promotion SKIPS vec4-returning fns loudly (the probe cache
stores one ret cell per entry — a vec4 bake/probe channel is future
work); the real call path is the only path, which is always sound. The
ternary on f64/vec4fixed is lifted in the same release: `c ? a : b`
accepts same-wide-type arm pairs (the ternary stays branchy/lazy), and
pure-armed f64 if-diamonds rewrite to the 2-cell `OP_SEL_W` (branchless,
a=2).

### v23.6 f64 return ABI (the baked `__ret64` table)
The threadlocal return register stays ONE 32-bit cell. A fn whose
inferred return type is f64 rides a hidden global f64 array `__ret64`
(one slot per f64-returning fn, in fn declaration order; the array rides
the ordinary wide-array schema, snapshots and rollback):
- `return e` lowers to: push slot; eval e (lo, hi); `ST_GARR __ret64`;
  push 0; `RET_V` — the ret register carries a dummy 0.
- every expression-context call lowers to: `CALL_FN`; push slot;
  `LD_GARR __ret64` (pushes lo, hi) — read immediately after the call,
  so per-fn slots make even recursion reentrancy-safe.
`OP_CALL_TBL`'s forge probe serves table-promoted f64 fns by writing the
cached (lo, hi) pair into the same slot (the real call writes the same
cells — image-identical, hash-neutral; the post-bake pass zeroes the
slot back so the install-time bake leaves no residue).

### Input edge registers (v17, page 0 — written only when the game uses
KEY_EDGE, detected by the loader at decode time):
```
0x0010  u32 input from the previous frame (prev)
0x0014  u32 press  edge = input & ~prev   (maintained at frame start)
0x0018  u32 release edge = ~input & prev  (maintained at frame start)
```
Legacy games never execute KEY_EDGE, so these bytes stay zero and their
hash chains / recorded movies replay bit-identically on v17 runtimes.

## Runtime memory map (flat, profile-sized — default 2MB; wasm + native identical)
```
0x0000_0000  u32 input bitmask (JS writes keydown/keyup bits here)
0x0000_0004  u32 control: frame_no | audio_occupancy etc.
0x0000_0008  u32 rand_state
0x0000_000C  u32 scene_id
0x0000_0050  u32 screen-shake amplitude (decays ~25%/frame)
0x0000_0054  i32 camera top-left x (Q24.8, v7; 0 = v1 behavior)
0x0000_0058  i32 camera top-left y (Q24.8, v7)
0x0000_0010  globals block (bit-packed per schema)
0x0000_0100  entity meta: per type: gen[], bitmap u64[]  (dense)
0x0001_0000  dense SoA rows per entity type (row = slot index)
0x0007_0000  sparse cold storage (open-address u32->row)
0x0008_0000  vertex stream: u32 count + 14B vertices (max 6000)
0x0010_0000  audio: voices, tracker state, 256B ADPCM ring, decode staging
0x0011_0000  code+data loaded from .libyte (immutable after init)
0x0018_8000  SRAM: 64 x u32 save slots (v7; init's zeroing pass SKIPS it)
0x0020_0000  end (2MB)
```
Native-only: framebuffer 512×512×4 = separate static (not in 2MB budget,
web path renders the vertex stream via WebGL instead).

## Wasm ABI (wasm32-freestanding, exports)
```
memory                 (exported via -rdynamic recipe)
lila_init(ptr,len) -> i32        0 = ok, negative = typed error (below)
lila_frame() -> void             one 60Hz tick: systems + stream build
lila_version() -> i32            3 (v7 ABI — additive exports only)
lila_stream_ptr() -> i32         vertex stream address
lila_stream_count() -> i32
lila_audio_fill(dst,len) -> i32  decode ADPCM ring → i16 PCM, ret samples
lila_random_seed(s) -> void      (optional determinism control)
-- v6: build-profile introspection + diagnostics --
lila_mem_size() -> i32           total flat engine memory (bytes)
lila_cap_ent() -> i32            entity slots per type (build profile)
lila_cap_verts() -> i32          per-frame vertex budget
lila_cap_instr() -> i32          decoded instruction capacity
lila_live_ents() -> i32          live entities right now (all types)
lila_stream_dropped() -> i32     cumulative verts dropped (budget)
lila_spawn_denied() -> i32       cumulative spawns denied (pool full)
lila_last_error() -> i32         loader rc of the most recent load
-- v7: SRAM persistence + world introspection --
lila_sram_ptr() -> i32           SRAM block address (copy saved bytes here
                                 BEFORE lila_init; init's zeroing skips it)
lila_sram_dirty() -> i32         1 iff save() since last call (read-clear)
lila_cap_types() -> i32          entity types this build supports
lila_world_w() -> i32            loaded game's world width (px)
lila_world_h() -> i32            loaded game's world height (px)
-- v23.7 part 3 (ABI 5): POOL ADDRESSING (additive; mirrors C ABI 6) --
lila_pool_count() -> i32         pools declared by the cartridge
lila_pool_cap(p) -> i32          declared capacity, -1 outside the schema
lila_pool_len(p) -> i32          live rows (the same count word plen reads)
lila_pool_fields(p) -> i32       declared fields in p's schema, -1
lila_pool_fwidth(p,f) -> i32     cells per row: 1 scalar / 2 f64 / 4 vec4
lila_pool_fvt(p,f) -> i32        schema vt tag (0=fixed 1=int 2=bool 3=ang
                                 4=f32 5=f64 7=vec4fixed), -1
lila_pool_fcol(p,f) -> i32       column prefix-sum of field f, -1
lila_pool_cell_addr(p,f,r,l) -> i32   LINEAR address of one live cell, -1
lila_pool_cell_read(p,f,r,l) -> i32  cell value, 0 when not live (the
                                 stale-reads-zero contract)
lila_pool_cell_write(p,f,r,l,v) -> i32  0 landed / -1 not live; legal
                                 between frames, like every host poke
-- v23.7 part 3b (still ABI 5): SNAPSHOTS + SCREEN (additive) --
lila_snapshot_size() -> i32      44 + MEM_SIZE (the LSA1 image size)
lila_snapshot_save(dst,len) -> i32   0 ok / -1 too small or the buffer
                                 OVERLAPS the engine's flat window (a 2MB
                                 image cannot live inside the 2MB it
                                 images); wild pointers are the wasm
                                 trap's business. Hosts grow memory for
                                 the buffer (pages of 64KiB).
lila_snapshot_load(src,len) -> i32   stored frame number / -1 rejected
                                 (magic, version, size, schema, overlap)
lila_screen_w()/lila_screen_h() -> i32   the loaded game's screen dims
                                 (world dims are lila_world_w/h)
```

The F5/F9 gap the web-host session documented is closed: the wasm tier
moves whole-state LSA1 images (the C host tier's exact contract — same
header, same schema-sig gate, SRAM included), so browser hosts can
implement save states, rewind, and rollback without a native build.

### Pool cell addressing (v23.7 part 3 — the one layout, every tier)

A width-w pool field owns w COLUMNS (the loader's fcol prefix sum); lane l
of row r lives at `poolLaneBase(p, f, l) + r*4` = the field plane for
lane l plus the row offset. A host write through `lila_pool_cell_write`
lands in the exact byte the game's next PL_LD/PL_LD4/PL_ST64 reads —
the wasm ABI 5 exports, the C ABI 6 exports, and the VM share ONE
validator (`core.poolCellAddr`). Addressing is LIVE-row only: row <
`lila_pool_len(p)`, the same window `for (g: Pool)` walks; reads past it
soft-land 0, writes report -1.

v23.7 part 3 also FIXED two Gate-1 bugs this surface exposed (both
previously bit-identical across all three tiers, hence invisible to the
cross-tier diff gate — `demo/diff_pool.lila` + the wasm pins now hold the
semantics):
- the compiler counted a vec4fixed push field as ONE cell, not FOUR — the
  init block drained 3 cells past its end (stack garbage) and left 3 stale
  stack cells per push;
- wide-field LANES addressed `plane + lane*4` (row+lane of lane 0's
  column) instead of lane l's own column — row 7's lane 3 landed on row 2
  of the next lane's column (a live row), f64 hi cells read the next
  row's lo, psort/swap-remove left vec4 planes behind, and rows past
  cap-4 overran the column into the neighboring field's plane.

### Loader return codes
```
 0 ok            -1 bad magic    -2 bad version  -3 blob too big
-4 truncated     -5 bad huffman  -6 bad header
-7 LIMIT entities (game capacity > build MAX_ENT)   -8 LIMIT fns
-9 LIMIT tables  -10 LIMIT scenes -11 LIMIT texts -12 LIMIT sprites
-13 LIMIT sprite verts (>128) -14 LIMIT music -15 LIMIT sfx
-16 LIMIT anims  -17 LIMIT typed fields -18 LIMIT pool -19 LIMIT instrs
-20 LIMIT spawn tf-list pool -21 LIMIT entity types (> build max_types)
```
Every limit error is LOUD: the runner prints a readable name and exits
nonzero; the web host maps the code to an on-page message. v1 silently
clamped most of these — that behavior is gone by design.

### Engine build profiles (v6/v7; memory declarations fixed v26.3)

The flat memory map is derived at comptime from
`runtime/src/engine_config.zig` (generated by `scripts/build_engine.sh`):
profiles `default` (2MB / 16 types / 512 ent / 6000 verts / 8192 instrs —
the v1 values), `big` (8MB / 32 types / 2048 ent / 12000 verts / 12288
instrs …), `huge` (24MB / 64 types / 4096 ent / 24000 verts / 16384 instrs
…), or custom `key=value` overrides (knobs: `mem_mb max_types max_ent
max_verts max_instances max_instr max_sprites max_texts max_anims max_fns
max_pool max_tracks max_sfx asset_mb` + the fidelity switches `zbuffer3d
gamma_blend light3d fog3d sky_dusk dither vignette`). A
profile whose map outgrows its declared memory fails at compile time —
the comptime guard in `core.zig`, the same one that killed `big`/`huge`
DEAD ON ARRIVAL at v23.14: both presets shipped declaring 4MB/8MB against
derived maps of 7MB/23MB (the audit's first finding). The v26.3 fix
raised the declarations to 8MB/24MB (map load 76%/92%, pool plane riding
the tail); the live declarations are re-provable on the shipped rig via
`scripts/profile_mem_probe.c` (dlopen + `lila_mem_mb()` reads 2/8/24).
At the default profile the derived map is byte-identical to the v1 fixed
map (asserted in `runtime/src/test_map.zig`), except ADDR_COLDGEN:
0x50000 → 0x58000 (v1 reserved it inside the cold-rows region by a size
miscalculation; the fix is symbolic-access-safe) and the v7 SRAM
extension past audio (MAP_END 0x188000 → 0x188100 — additive, no prior
region moved; the v8 optimizer tail — FSM tables + fitted sfx — later
extended MAP_END to 0x1894C0, also additive).

## Demo game (wrap-shooter) acceptance criteria
- 512×512 wrap world; player ship rotates/thrusts (sin/cos LUT), fires bullets.
- Enemy waves (3 behaviors via table dispatch), anim-curve sine motion.
- Particles on kills; powerups (+score); lives; score draw via draw_num.
- Sounds: shoot/explosion/pickup (procedural sfx); music loop (tracker).
- Scenes: #play / #over; goto transitions; restart on fire.
- Determinism: same input script → identical PNG frames + WAV bytes.
```

FILE: /home/z/my-project/lila-engine/docs/SPEC.md (internal working spec)

### File format v9 (v23.7 — the lane-wise vec4 divide + whole-vector fields)
Two brand-new shapes force the bump (runtimes below v23.7 reject v9 by
version byte):

1. **`OP_VEC4F_DIV` (0xBF)** — lane-wise Q24.8 divide, pops 8 (a-vector
   then b-vector), pushes 4; every lane applies the scalar divF contract
   (b == 0 lane soft-lands to 0, quotient `trunc((i64(a) << 8) / b)`).
   Integer divide is not SSE-expressible, so all three AOT tiers lower it
   as 4 scalar divides (the C emitter guards with the ternary; LLVM calls
   the bridge's `lila_div_f`, because an IR select cannot guard an sdiv).
2. **Typed-field vt tag 7 = vec4fixed** (entity/global fields). The width
   byte carries ONE plane (32); the field's FOUR 32-bit lane planes live
   at off + 0/32/64/96, and the layout aligns the field start to a 128-bit
   boundary (`off % 128 == 0` — loader-validated) so the AOT backends move
   a whole vector as one unaligned SIMD load/store. The VM dispatches
   LD/ST_GLBL and LD/ST_ENT on tag 7 BEFORE the f64 width test (four cells
   move, x deepest — the v4f constructor order), and `SPAWN`'s tf walk
   consumes FOUR cells per vec4 field. `PL_LD4` (0xC0) / `PL_ST4` (0xC1)
   are reserved here for the pool forms (v10). Whole-vector stores also
   unlock the optimizer's select subsystem for vec4fixed: a pure-armed
   if-diamond over a vec4fixed target rewrites to the branchless 4-cell
   `OP_SEL_W` (class 4; the vec4 value builtins are the purity gate's one
   call carve-out — v4fdiv soft-lands, so unconditional arms are safe).

### File format v10 (v23.7 Gate 1 — vec4fixed pool fields)
The pool schema vt tags gain **7 = vec4fixed** (a FOUR-cell field), and
`OP_PL_LD4` (0xC0) / `OP_PL_ST4` (0xC1) move the four lane cells with the
same width-test-first drain discipline as `PL_LD64`. The width is DERIVED
from the tag (1/2/4) and the column prefix sum lays the planes out — a
pre-v10 loader would derive 1 cell per tag-7 field and misplace every
column after it (silent row corruption across the whole pool plane), so
ANY cart with a vec4 pool field or either opcode forces v10 and pre-v10
runtimes reject the header loudly. `PL_PUSH` / `PL_REM` are width-aware
(a vec4 field consumes four cells in the init walk and zeroes its own four
columns on swap-remove — a scalar field never touches its neighbors'
bytes), and `psort` rejects a vec4 key loudly (a four-lane value has no
scalar sort order).

### v23.7 Gate C ABI — f64 params in table promotion (list-domain tables)
An f64 param is two stack cells with no dense integer domain, so the old
(a0, a1)-keyed range probe would key half a value. Gate C adds a
**list-domain table**: the miner records the first 64 DISTINCT arg-cell
windows per mined fn (MINE v2: after each fn's range record, a
`u8 n_vals` + `n_vals x 4 x i32` zero-padded windows trailer), the forge
promotes a pure f64-param fn over the observed value list (keys sorted
cell-wise lexicographic as whole windows — the probe's binary search
depends on exactly this order), and the TBL1 payload gains a trailer:
`u8 list=1, u8 key_cells, u16 n_entries, n_entries x key_cells i32 keys`.
The payload carries NO values — the bake runs the REAL fn over each
observed window (capture the `__ret64` pair for f64-return fns, so f64
params + f64 return compose on one table). The probe binary-searches the
key list bit-exactly; a value the corpus never showed takes the real call
(always sound), and the spot-verify re-runs the real fn on the first 64
hits exactly like every other table.

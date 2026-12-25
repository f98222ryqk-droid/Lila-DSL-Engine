# Slice 6 general browser-JS runtime ABI (working design)

This is the contract between the general JS frontend (`scripts/js_front.mjs`)
and the general browser-runtime helper in `runtime/src/dom_js.zig`.
It is general: nothing in it is specific to one game.

## LILA intrinsic

`dom_js(op, a, b, c, d, e) -> f32` (six numeric f32 arguments, one f32 return).
The value carried by every LILA `f32` variable is an opaque 32-bit JS value
word (the VM stack cell is passed and returned unchanged; generated code never
does arithmetic directly on JS values, it calls this helper).
The intrinsic lowers to `DOM_OP` selector **65** with `argCount = 6`,
`returnsFloat = true`. `sid` in the DOM_OP encoding is the global array id of
`__dom_ro` (a `fixed[16384]` array emitted by the JS frontend), or 0 if absent.

`op` is the number below. Arguments are payload values unless noted. All
property-name / global-name arguments that say `str_id` are numeric compile-time
static string IDs, not JS values. Static strings are registered at init with
op 50; ID 0 is reserved/empty; IDs start at 1 in first-use order.

## JS value encoding

- Finite JS numbers: raw IEEE-754 f32 bits. (Bitwise ops produce an exact
  boxed integer when outside f32's exact-integer range.)
- `0x7FC00001` undefined, `0x7FC00002` null, `0x7FC00003` true,
  `0x7FC00004` false.
- Heap values: `0x7FC00000 | cell_index` (cell index >= 8) into the JS heap.
  Heap arena is inside `c.mem` at `ADDR_POOLPLANE` (size 700000 bytes, hashed
  and snapshotted). Record kinds are tagged in the record header.

## Operations

| op | name | payload | meaning |
|----|------|---------|---------|
| 0 | BIN | (kind, a, b) | binary op: 0 +,1 -,2 *,3 /,4 %,5 <,6 <=,7 >,8 >=,9 ==,10 !=,11 ===,12 !==,13 &,14 \|,15 ^,16 <<,17 >>,18 >>> |
| 1 | UN | (kind, a) | 0 neg, 1 pos, 2 !, 3 ~, 4 typeof, 5 void |
| 2 | TRUTHY | (a) | returns standard f32 0.0 or 1.0 |
| 3 | GET_PROP | (obj, str_id) | static property lookup / method value |
| 4 | SET_PROP | (obj, str_id, val) | static property store |
| 5 | GET_ELEM | (obj, key) | dynamic index / key lookup |
| 6 | SET_ELEM | (obj, key, val) | dynamic index / key store |
| 7 | NEW_OBJ | () | new plain object |
| 8 | NEW_ARR | () | new empty array |
| 9 | ARR_PUSH | (arr, val) | push |
| 10 | NEW_TYPED | (kind, len) | kind: 0 Float32Array, 1 Uint32Array, 2 Uint16Array, 3 Uint8Array |
| 11 | NEW_SET | () | new Set |
| 12 | NEW_MAP | () | new Map |
| 13 | MAKE_CLOSURE | (fid, env) | closure value (fid is 1-based numeric) |
| 14 | ENV_NEW | (n) | new env array value |
| 15 | ENV_SET | (env, idx, val) | |
| 16 | ENV_GET | (env, idx) | |
| 17 | CLOSURE_FID | (fn) | numeric fid or -1 for builtin/not closure |
| 18 | CLOSURE_ENV | (fn) | env value |
| 19 | CALL_BUILTIN | (fn, thisv, argc) | calls builtin using top `argc` args on runtime arg stack, does not pop |
| 20 | ARG_PUSH | (val) | push JS call argument |
| 21 | ARG_DROP | (n) | pop n args |
| 22 | ARG_GET | (argc, idx) | read arg idx of the top `argc` args |
| 23 | CONSTRUCT | (ctor, argc) | construct using top argc args; does not pop |
| 24 | GLOBAL_GET | (str_id) | browser/global builtin lookup |
| 25 | GLOBAL_SET | (str_id, val) | set global property |
| 26 | STR_REF | (str_id) | value of static string |
| 27 | SET_ITER | (set, val) | set.add |
| 28 | SET_HAS | (set, val) | |
| 29 | SET_DELETE | (set, val) | |
| 30 | MAP_SET | (map, k, v) | |
| 31 | MAP_GET | (map, k) | |
| 32 | MAP_HAS | (map, k) | |
| 33 | MAP_DELETE | (map, k) | |
| 34 | SPREAD | (iterable) | new array of iterable values |
| 35 | ITER_LEN | (iterable) | array/typed/string/set length |
| 36 | ITER_GET | (iterable, idx) | element at idx |
| 37 | TO_NUM | (v) | numeric coercion (Number/String/parseInt helpers callable via builtins too) |
| 38 | TO_STR | (v) | string coercion |
| 39 | MATH | (kind, a, b) | fast deterministic math ops: 0 abs,1 floor,2 ceil,3 round,4 min,5 max,6 sin,7 cos,8 tan,9 sqrt,10 hypot(a,b),11 exp,12 log,13 pow(a,b),14 atan2(a,b),15 sign |
| 40 | RANDOM | () | deterministic seeded RNG (`Math.random`) |
| 41 | TIME_MS | () | performance.now / frame clock ms |
| 42 | FRAME_BEGIN | () | called once per fixed tick before pump: tick++, input events queued, timers due |
| 43 | FRAME_END | () | called once per fixed tick after pump |
| 44 | PUMP_READY | () | pop next callback work item; push its args on arg stack; return f32 1.0 if ready else 0.0 |
| 45 | PUMP_CB | () | callback value for current pump item |
| 46 | PUMP_THIS | () | this value for current pump item |
| 47 | PUMP_ARGC | () | numeric argc for current pump item |
| 48 | RAISE_ERROR | (code, value) | code 0 clears exception state; code 1 records a loud legacy runtime error (value = static message id); code 2 throws a JS value into the exception slot (`H_ERRMSG`) if no exception is already pending |
| 49 | ERROR_GET | (which) | returns pending exception code (0 = none) or, with `which = 1`, returns the pending thrown JS value (0 bits if none) |
| 50 | RO_STRING | (id, word_off, byte_len) | define static string id from packed bytes in `__dom_ro` (4 bytes/cell little-endian) |
| 51 | SHADER_REG | (str_id, word_off, word_len) | register precompiled GLSL node words in `__dom_ro` keyed by static source string id |
| 52 | DOM_ADD | (id_id, tag_id, cls_id, parent_id) | define static element (empty id/parent id = none) |
| 53 | DOM_DEF_TEXT | (id_id, text_id) | initial textContent of static element |
| 54 | DOM_DEF_STYLE | (id_id, style_id) | initial computed CSS declarations string |
| 55 | CSS_RULE | (sel_id, decl_id) | register stylesheet rule (simple selectors #id/.class/tag) |
| 56 | STORAGE_SEED | (key_id, val_id) | seed localStorage before script init (host test hook) |
| 57 | PRESENT_OVERLAY | (w, h) | composite DOM overlay into the large frame capture buffer |
| 58 | DOM_DEBUG | (kind) | returns debug counter (0 visible HUD text extents etc; gate diagnostics) |
| 63 | HUD_TEXT | (index, out_kind) | return string/count for HUD diagnostics when out_kind=0 count,1 string index (not pixels) |

Values returned by operations that have no meaningful value are `undefined`.
`dom_js` never panics; bad handles/unsupported constructs set a loud error via
op 48 and return undefined.

Exception state uses the existing header cells `H_ERR` (code) and `H_ERRMSG`
(thrown value bits), so no new heap header slot is allocated. `op 48(2, v)`
stores `v` in `H_ERRMSG` and sets `H_ERR = 2` only when `H_ERR == 0`; the
frontend lowers `try`/`catch`/`finally` mechanically with statement/call/store
guards on `ERROR_GET(0)`, binds `catch` from `ERROR_GET(1)` before clearing
via `op 48(0, 0)`, and runs `finally` on normal, throw, and return paths.

Math additions are resolved lazily from `getProp` on the `Math` object when a
property is not in the script's heap layout, keeping existing script heap
hashes unchanged: `Math.imul`, `Math.clz32`, `Math.fround`, `Math.trunc`
(alongside `Math.hypot`, `Math.sign`, `Math.min/max`, `Math.sqrt`, etc.).
Number/string conversions cover hex/exponent `Number()`, `parseInt` radix
2..36 (radix 16 accepts optional `0x`), `parseFloat`, `String()`, and
`toString(radix)` for radix 2..36 (integer and fractional digits).

Array `sort` with a closure comparator validates that every comparator result
is a finite number (otherwise it raises a loud error) and uses a stable
insertion sort with a strict total-order contract: comparator ties preserve
input order, so there are no engine-dependent tie breaks. The same total-order
contract applies to deterministic `map`, `filter`, `forEach`, `reduce`,
`find`/`findIndex`, `some`, and `every` lowering.

## Real WebGL context (Slice D, `DOMJS_GLREAL`)

Build knob `DOMJS_GLREAL` (`runtime/src/engine_config.zig`, default `false`;
`scripts/engine_profiles.sh` knob `domjs_glreal`, default 0).
`scripts/build_web_js_wasm.sh --glreal web/lila_domjs_glreal.wasm` builds the
real-context variant on demand (imports `env.lila_gl_bridge(p0..p6) -> u32`,
exports `lila_js_glreal_set(on: i32)`); it is gitignored and the gate
(`scripts/test_browser_pages.sh`) builds it before each browser run. The
committed default `web/lila_domjs.wasm` (trace off, no bridge import) is
unchanged and stays the software default. Trace and real builds are separate:
the trace artifact `web/lila_domjs_trace.wasm` is also built on demand by the
gate and gitignored.

When the host loads the real build, calls `lila_js_glreal_set(1)` before
`lila_init` and supplies `env.lila_gl_bridge`, `dom_js.biGL` forwards each
WebGL call (33 ops: shader/program/buffer create/attach/link/use, source text,
compile/link status, info logs, attrib/uniform locations, attrib pointers,
buffer data f32/u16, uniforms 1f/1i/2f/3f/3fv/4fv/matrix4fv, clearColor,
clear, enable/disable, viewport, drawElements/drawArrays) to the host bridge
instead of the software raster. Pointers passed to the bridge are wasm memory
addresses; the bridge reads strings/bytes from `wasm.memory.buffer` at call
time and copies info-log text back into a wasm buffer. Serial/handle ids come
from the software path; compile/link results, logs, attrib locations and
uniform-location null/non-null come from the real driver; uniform locations use
one bridge handle per (program, name). `web/js_cart.html?gl=real` creates
`webgl2` (fallback `webgl`) with the original attributes (alpha, antialias,
preserveDrawingBuffer true, high-performance) and issues every op there,
skipping the 2D frame copy (canvas-only GL output, in-canvas DOM overlay off);
`?gl=soft` and no-param keep the 2D software present path. `readState()` adds
`glReal`; `web/turbo_compare.html?gl=real` opens the real right side.

## WebGL call-stream trace (Slice C, `DOMJS_TRACE`)

Build knob `DOMJS_TRACE` (`runtime/src/engine_config.zig`, default `false`;
`scripts/engine_profiles.sh` knob `domjs_trace`, default 0). `json`:

- `scripts/build_web_js_wasm.sh` builds the knob-off `web/lila_domjs.wasm`
  (no trace code emitted).
- `scripts/build_web_js_wasm.sh --trace web/lila_domjs_trace.wasm` builds the
  traced variant (profile `web_js+trace`); the compare page's transpiled side
  loads it via `js_cart.html?...&wasm=lila_domjs_trace.wasm`. Slice D: this
  artifact is built on demand by the gate and gitignored (not committed).

When on, every WebGL call that `dom_js.biGL` performs also calls a hook in
`runtime/src/dom_gl.zig` that appends one canonical JSON record to the
OutArena section `.gltrace` — a separate section outside `c.mem` and outside
the state hash (exists only when `DOMJS_TRACE` is true; `out_arena.zig` adds
`resetUsed`). Nothing in the trace affects GL results, the framebuffer or the
state hash.

Wasm getters (`runtime/src/wasm_domjs.zig`; inert zeros when the knob is off):

| export | meaning |
|---|---|
| `lila_js_gltrace_enabled() -> i32` | 1 when built with `DOMJS_TRACE` |
| `lila_js_gltrace_frame_reset()` | drop the current frame's records (handles/source-seen map persist) |
| `lila_js_gltrace_count() -> i32` | number of records in the current frame |
| `lila_js_gltrace_digest() -> i32` | FNV-1a-32 digest over the frame's record lines (each + `'\n'`) |
| `lila_js_gltrace_ptr() -> i32` | linear address of the current frame's JSON-lines stream |
| `lila_js_gltrace_len() -> i32` | byte length of that stream |

Host helpers (`web/js_cart.html`, exposed on `__JS_HOST__` and
`__JS_COMPARE__`): `glTrace()` -> `{enabled, count, digest, text}` and
`glTraceNext()` -> frame reset; `readState()` also reports `glTrace`,
`glCalls`, `glDigest`. A fresh session starts at `lila_init` (the trace resets
in `dom_js.resetSession`); the first frame stream contains the GL init calls
plus frame 0. The compare page captures count/digest every tick, and for a
measured tick also the full text, then calls `glTraceNext()` / the original's
`nextFrame()` so the next frame starts empty.

### Canonical record shape (identical on both sides)

One compact JSON object per call, fixed key order, no spaces, one line per
record. Integers are decimal; f32 scalar arguments are quoted 8-hex lowercase
bit patterns (`"3f800000"`); matrices and uniform arrays are quoted lowercase
hex of the concatenated little-endian f32 bytes (matrix 16×8 hex chars,
`uniform3fv` 3 floats, `uniform4fv` 4 or 16 floats); buffer data is byte
length + FNV-1a-32 over its bytes; shader source and info logs are byte length
+ FNV-1a-32 over their UTF-8 bytes. Handles are canonicalized:

- shader / program / buffer -> creation-order serial `1,2,...` (or `null`)
- uniform location -> `"u:<name as passed to getUniformLocation>"` or `null`
- attribute location -> `"a:<name>"` or `null`

Records (all use key `"m"` first):

```
{"m":"createShader","kind":K,"ret":S}
{"m":"shaderSource","sh":S,"len":N,"fnv":"H"[,"src":"<full UTF-8 text on first sight of H only>"]}
{"m":"compileShader","sh":S}
{"m":"getShaderParameter","sh":S,"pname":P,"ret":true|false}
{"m":"getShaderInfoLog","sh":S,"len":N,"fnv":"H"}
{"m":"createProgram","ret":S}
{"m":"attachShader","p":S,"sh":S}
{"m":"linkProgram","p":S}
{"m":"getProgramParameter","p":S,"pname":P,"ret":true|false}
{"m":"getProgramInfoLog","p":S,"len":N,"fnv":"H"}
{"m":"useProgram","p":S|null}
{"m":"getUniformLocation","p":S,"name":"N","ret":"u:N"|null}
{"m":"getAttribLocation","p":S,"name":"N","ret":"a:N"|null}
{"m":"enableVertexAttribArray","a":"a:N"|null}
{"m":"vertexAttribPointer","a":..,"size":I,"type":I,"norm":true|false,"stride":I,"offset":I}
{"m":"createBuffer","ret":S}
{"m":"bindBuffer","target":I,"b":S|null}
{"m":"bufferData","target":I,"usage":I,"bytes":N,"fnv":"H"}
{"m":"enable"|"disable","cap":I}
{"m":"clearColor","r":"H","g":"H","b":"H","a":"H"}
{"m":"clear","mask":I}
{"m":"viewport","x":I,"y":I,"w":I,"h":I}
{"m":"uniform1f","loc":..,"x":"H"}
{"m":"uniform1i","loc":..,"x":I}
{"m":"uniform2f","loc":..,"x":"H","y":"H"}
{"m":"uniform3f","loc":..,"x":"H","y":"H","z":"H"}
{"m":"uniform3fv","loc":..,"bytes":"<hex>"}
{"m":"uniform4fv","loc":..,"bytes":"<hex>"}
{"m":"uniformMatrix4fv","loc":..,"transpose":true|false,"bytes":"<hex>"}
{"m":"drawElements","mode":I,"count":I,"type":I,"offset":I}
{"m":"drawArrays","mode":I,"first":I,"count":I}
```

A method the original calls that the runtime does not wrap is still recorded
by the page-level tracer as `{"m":"<name>","unknown":true,"argc":N,"args":[...]}`
and shows up as a divergence instead of being skipped. Frame digest = FNV-1a-32
(offset `0x811c9dc5`, prime `0x01000193`) over the concatenated record lines,
each followed by `'\n'` (UTF-8 bytes). `getUniformLocation` on the runtime side
(Slice C fix) now returns `null` unless the linked program's shaders declare
that uniform, matching real WebGL.

## Builtins (CALL_BUILTIN / CONSTRUCT / GLOBAL_GET)

Global objects: `Math`, `document`, `window`, `localStorage`, `performance`,
`navigator`, `JSON`, `console`, `Array`, `Object`, `Set`, `Map`, `String`,
`Number`, `Boolean`, `parseInt`, `parseFloat`, `isFinite`, `isNaN`,
`requestAnimationFrame`, `setTimeout`, `clearTimeout`, `addEventListener`,
`removeEventListener`, `innerWidth`, `innerHeight`, `devicePixelRatio`,
`undefined`, `NaN`, `Infinity`, `AudioContext`, `webkitAudioContext`.

DOM: `getElementById`, `createElement`, `querySelectorAll`, `querySelector`,
`document.body`, `document.hidden`, `document.addEventListener`, element
properties `classList.add/remove/toggle/contains`, `style` (`setProperty`,
`width`, `left`, `top`, `background`, ...), `textContent`, `innerHTML`,
`value`, `appendChild`, `append`, `remove`, `addEventListener`,
`removeEventListener`, `dataset`, `offsetWidth`, `focus`, `select`, `click`,
`children`, `type`, `title`, `placeholder`, `href`, `download`, `files`,
`onload`, `result`, `preventDefault`, `stopPropagation`, `target`, `key`,
`repeat`, `pointerId`, `clientX`, `dataTransfer`.

Element create/append children; `querySelectorAll('.q-tile')` returns array-like
with `.forEach`; `innerHTML=''` clears children; textContent gets/sets text.

WebGL: context from `canvas.getContext('webgl', ...)`; methods delegate to
`dom_gl.zig` with the exact method names used by the unmodified source
(createShader/shaderSource/compileShader/createProgram/attachShader/
linkProgram/getShaderParameter/getShaderInfoLog/getProgramParameter/
getProgramInfoLog/useProgram/getAttribLocation/getUniformLocation/
enableVertexAttribArray/vertexAttribPointer/createBuffer/bindBuffer/
bufferData/uniformMatrix4fv/uniform3f/uniform3fv/uniform4fv/uniform2f/
uniform1f/uniform1i/clearColor/clear/enable/disable/viewport/drawElements/
drawArrays). `present` is invoked by the runner after each frame or at end of
each rAF frame (JS runtime calls `dom_gl.present()` at FRAME_END).

Canvas2D context from `canvas.getContext('2d')`: delegates to a small 2D
recorder for the 512x384 capture buffer (fillRect/strokeRect/fillText/arc/
roundRect/gradients/save/restore/translate/rotate/scale).

AudioContext: minimal deterministic node graph API used by the source
(createGain/createOscillator/createBiquadFilter/createBufferSource/createBuffer/
destination/sampleRate/currentTime/state/resume; node `.type`, `.frequency`,
`.gain` with `.value` and `.setTargetAtTime`, `.connect`, `.start`, `.stop`,
`.buffer`). It must not error; no host WAV output.

Globals/localStorage (`tr_best`, `tr_color`, `tr_mute`, `tr_name`,
`tr_heartmode`, `tr_quiz`, `tr_qmode`, `tr_questions`) are generic storage
keys; `getItem` returns null when absent, `setItem`/`removeItem` store string
values. Host STORAGE_SEED may preseed `tr_name`.

## Font / DOM overlay rendering

DOM/CSS overlay is drawn into the 512x384 RGB capture buffer using the shared
`font5x7.zig` glyphs (ASCII) and a small deterministic line-art heart for
U+2764; general subset of CSS boxes (position fixed/absolute, left/top/right/
bottom, width/height, padding, background, color, border/radius, font-size,
text-align, display none, opacity, z-index, transform translate/rotate).

## Slice E1 (2026-12-25): f64 promotion for transform/accumulator chains

- `scripts/js_front.mjs` runs a mechanical backward demand analysis from the
  WebGL float sinks (`uniformMatrix4fv`, `uniform2fv`/`3fv`/`4fv`/`uniform1f`/
  `2f`/`3f`, `bufferData` float payloads) through pure arithmetic
  (`+ - * /`, `sqrt`, unary negate, select/ternary, `Math.min/max`, `fabs`)
  to promoted source bindings and object fields. No variable-name patterns
  are used. Promoted bindings live in `arr f64 __qg`; promoted object fields
  live in hidden `arr f64[cap] __qf<idx>` arrays with sidecar u16 field ids;
  f64 temporaries use LILA local `qt_*`. Every sink casts back with `f32(...)`.
- General game logic stays f32. Unpromoted values read by a promoted chain
  are widened at the use boundary; false/nullish/boolean fallbacks use a safe
  numeric conversion, and bindings used as member objects/callees are never
  promoted.
- `F64_SIN` (`0xFE0F`) and `F64_COS` (`0xFE10`) are in `spec/render_spec.toml`
  and generated files; the one shared runtime implementation is
  `ffast.f64_sin`/`ffast.f64_cos` (f64 `@sin`/`@cos`). Measured necessity:
  without f64 trig, `uModel` frame 150 reaches 32.75 ULP (> 8); with it every
  field stays <= 8 ULP. All four tiers call the same runtime ops.
- Clock bridge: `dom_js.frameBegin` accumulates the JS shim's double
  millisecond clock (`vnow += 1000/60`) and splits it into three f32 cells
  passed with the rAF callback; `js_front` marks the `requestAnimationFrame`
  callback structurally and its promoted first parameter reconstructs the
  exact f64 sum. Runtime storage stays f32. This removes a 4e-8 s clock error
  that shifted `.9`-second lane-change countdowns by one frame at frame 150.
- LILA-SSA keeps f32 as its default numeric type but now maps LILA f64
  (type tag 8, 64-bit f64 constants, f64 casts, f64 arithmetic builtins,
  fsin/fcos) so `lilac ssa --verify` passes on promoted carts; ordinary
  f32-only modules are unchanged.

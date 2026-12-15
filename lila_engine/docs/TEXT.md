# Text (feature C, runtime strings, font and HUD)

## What it does

`runtime/src/strings.zig` holds 64 runtime strings in the OutArena section
`.strings`, outside `c.mem`. Carts write strings with four opcodes and bind a
dynamic string to a UI label with `label_str`. `runtime/src/engine.zig` draws
the label glyphs with a built-in 5 × 7 font. The font covers all printable
ASCII `0x20..0x7E`: 95 glyphs × 7 rows = 665 bytes. A character outside that
range draws the fallback swatch.

Labels also support optional kerning, Q24.8 scale and screen-space drawing.
These are spawn fields. They use pseudo typed-field ids, not new wire
opcodes.

## Opcodes

All four string opcodes are stack-form with no wire operand. Stack columns
are `pop → push`.

| Opcode | Hex | Stack | Language call | Meaning |
|---|---:|---|---|---|
| `STR_SET` | `0xF0` | 4 → 0 | `str_set(id,src,off,len);` | replace string `id` from source |
| `STR_APPEND` | `0xF1` | 4 → 0 | `str_append(id,src,off,len);` | append source bytes to string `id` |
| `STR_CLEAR` | `0xF2` | 1 → 0 | `str_clear(id);` | set string `id` length to 0 |
| `STR_INT` | `0xF3` | 4 → 0 | `str_int(id,value,slot,width);` | write signed decimal at byte `slot` |

Source selector for `str_set` / `str_append`:

- `src >= 0`: text atom handle in the cart text table (literal text).
- `src < 0`: global array id encoded as `-(arr_id + 1)`. Each u32 cell
  contributes its low byte.
- `off` is clamped to the source length. `len < 0` means "to the end".
  Negative or past-end lengths clamp to the available bytes.

`STR_INT` writes the sign, then zero-padding to `width` (width includes the
sign; for example `-12` with width 4 gives `-012`). If `slot` is past the
current length, the gap is filled with spaces. Bytes after the digits are
left unchanged.

## Spawn pseudo-fields (not opcodes)

These field ids are in `compiler/src/codegen.rs` and stored in `core.zig`
module arrays outside `c.mem`. They are not wire opcodes.

| Spawn key | Pseudo-tf | Values and default | Meaning |
|---|---:|---|---|
| `label_str` | `0x3FE8` (`UI_LABEL_STR_TF`) | string id `0..63` | read dynamic string `id` instead of baked text |
| `label_kern` | `0x3FE7` (`UI_LABEL_KERN_TF`) | `true`/`false`, default off | enable the 15-pair kerning table (`KERN_PAIRS`) |
| `label_scale` | `0x3FE6` (`UI_LABEL_SCALE_TF`) | positive fixed/int, Q24.8; `0`/absent = 1.0 | scale label; runtime cap 16× (`4096`) |
| `label_screen` | `0x3FE5` (`UI_LABEL_SCREEN_TF`) | `true`/`false`, default off | draw in raw screen pixels; no cam3 projection |

## Limits and clamps

Sources: `runtime/src/strings.zig` (`CAP`, `MAX_LEN`, `ROW`, `BYTES`),
`putInt`, `runtime/src/engine.zig` (`labelScaleQ`, `glyph5x7`, `KERN_PAIRS`),
`compiler/src/checker/stmt.rs`.

- String buffer: `CAP = 64` strings. `MAX_LEN = 48` bytes per string.
  `ROW = 49` bytes (`[len u8][48 bytes]`). Total `BYTES = 64 × 49 = 3,136`.
  The length byte is clamped to 48 on every write.
- String id outside `0..63` is a soft no-op. `label_str` is checked at compile
  time for id `0..63`.
- `STR_INT` ignores a slot `>= 48`; `width` is clamped to `12`; `INT_MIN` is
  handled through i64.
- Font: 95 glyphs, 7 rows per glyph, 5 columns. Missing byte -> fallback
  swatch. State byte is `ui_text_px` outside `c.mem`.
- Scale: `labelScaleQ` maps raw `<= 0` to `256` (1.0) and caps at `4096`
  (16×). Fractional edges and advances use floor division by 256. Kerning
  pairs are 15 entries in `KERN_PAIRS` (for example `A V` = −1 px at scale 1).
- Static `label:` labels keep the baked `ADDR_TEXTS` path. Dynamic labels use
  negative `c.ui_label` encoding `-(id + 1)`. `label_screen` labels never
  cast shadows (see [LIGHTING.md](LIGHTING.md)).
- Floating-point string formatting is not implemented. Only signed integer
  formatting exists.

## Demos and gates

| Slice | Demo cart | Gate script |
|---|---|---|
| C1 strings and dynamic labels | `demo/phys3d_hud.lila` | `scripts/test_hud.sh` (+ `check_hud_fb.py`, `wasm_hud_frame.mjs`) |
| C2 font, kerning, scale, screen labels | `demo/phys3d_hud_text.lila` | `scripts/test_hud_text.sh` (+ `check_hud_text_fb.py`) |
| C3 live HUD on the car scene | `demo/phys3d_carhud.lila` | `scripts/test_carhud.sh` (+ `check_carhud_fb.py`) |

The gates check glyph decode, frame pins, interp/AOT C/LLVM/wasm identity,
sabotage teeth (`--corrupt-str-len`, `--corrupt-str-int`,
`--corrupt-hud-glyph`, `--corrupt-hud-scale`, `--corrupt-carhud-speed`,
`--corrupt-carhud-anchor`) and timing benches.

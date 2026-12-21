# Slice 12a reset under the 3-strike rule

Gate: `scripts/test_lights_shadow.sh` (lights half).
Failing assertion: `FAIL: sabotage runner build failed`, after `PASS: SABOTAGE lights landed`.
Expected: the sabotaged temporary runner builds and then fails the lit probe check.
Real: the Zig build of the sabotaged runner failed, so the anti-vacuous leg could not run.

Root cause: the sabotage patch replaced `lit_q = lightSum(hp, best.n);` with `lit_q = 0; // SABOTAGE lights` inside a block that still declared `const hp = ...;`. In Zig an unused local constant is a compile error, so the temporary runner did not compile. The light law and the lit probe values were correct (sphere `(255,53,53)`, box `(47,205,62)`, mesh `(52,105,255)`, terrain `(210,195,60)`); the sabotage patch was wrong because it left `hp` unused.

Slice 12a is reset. The next attempt will be split into smaller slices.

# Slice 14c-2 — Vorbis PCM decode (native-only, fixed-point)

- Implemented `runtime/src/vorbis.zig` (streaming decoder, one packet at a
  time, overlap-add tail state, no whole-PCM buffer) and the checked-in
  fixed-point tables in `runtime/src/vorbis_twiddle.zig` (`COS_Q22[8192]`
  Q22, `FLOOR_DB_Q24[256]` Q24, `WINDOW_*_Q20` half-windows Q20). All decode
  arithmetic is integer: spectral/residue Q20, floor Q24, floor apply
  `(res*floor + 2^23) >> 24`, IMDCT Q20*Q22 accumulated i64 then
  `(acc + 2^26) >> 27` -> Q15, window/overlap `(a*w1 + b*w2 + 2^19) >> 20`
  -> Q15, clamp i16. 44.1 kHz returns `E_VORBIS_BAD_RATE`; unsupported
  features return named errors (`E_VORBIS_UNSUPPORTED_FLOOR0`,
  `E_VORBIS_UNSUPPORTED_CODEBOOK`, `E_VORBIS_UNSUPPORTED_FEATURE`, ...).
- `lilac forge ogg --decode <in.ogg> -o <out.wav>`: `runtime/src/vorbis_c.zig`
  is built by `compiler/build.rs` into a PIC static Zig library (`-O
  ReleaseFast -fPIC`) linked into `lilac`. Writes 16-bit PCM WAV at stream
  rate; birdsong -> 144,000 frames / 288,044 B / sha256 `2002c543...`; stereo
  fixture -> 4,800 frames / 19,244 B / sha256 `d21b0938...`.
- Added `ogg_file "file.ogg"` bake (`__ogg_dataN` GARR cells: cell 0 length
  then packed little-endian 4-byte words), Lila builtin `ogg_decode_load`
  using existing `OP_PHYS_BODY` selector 35 (VM + C AOT + LLVM AOT), native
  bridge `runtime/src/vorbis_rt.zig`, and `runner --ogg-decode-out`. No new
  opcode in `spec/render_spec.toml`; mixer/effects/`c.mem` untouched.
- Decoder is native-only behind `OGG and !isWasm()` inside the existing
  bridge comptime block; Wasm OGG off/on stay byte-identical at 14c-1 pins
  (`1,081,598 B / 32a23fd8...` and `1,082,237 B / b3169db6...`). Native OGG
  off links no decoder strings (gate checks absent `E_VORBIS_UNSUPPORTED_FLOOR0`).
- Fixture `tests/audio/stereo_couple.ogg`: 5,011 B sha256 `25593a4e...`,
  first 4,800 stereo frames of CC0 `tests/audio/music.wav`, soundfile/libvorbis
  Vorbis encode. Reference comparison soundfile 0.14.0 / libsndfile 1.2.2 /
  numpy 2.5.5: birdsong max abs 1, RMS 0.499229, corr 0.999999893411;
  stereo max abs 2, RMS 0.539869, corr 0.999999998328.
- `scripts/test_vorbis_decode.sh`: PASS=25 FAIL=0 SKIP=0, including cross-
  runtime Zig/C/LLVM hashes and 3 asserted sabotage legs (floor peak 0;
  overlap tail and stereo coupling skipped both change the WAV sha), all
  markers landed before compile.
- Root cause note: a separate new `comptime {}` block in `lila_aot_bridge.zig`
  changed the Wasm binary layout even when its branch was false; folding the
  native export selection into the existing 14c-1 comptime block restored
  both Wasm pins byte-for-byte.

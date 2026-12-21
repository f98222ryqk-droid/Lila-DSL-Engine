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

# Slice 14c-3 — Ogg playback through the mixer ABI + output sink

- `audio_clip_load` accepts baked `__ogg_dataN` blobs (cell 0 length + `OggS`
  magic) as well as `.lilawav`. Native Ogg load streams packets directly into
  the bounded mixer sample store via `vorbis.decodeOggToSamples()` (no whole
  PCM intermediate, no new opcode/wire version; existing `OP_PHYS_BODY`
  selector 32). Cap: `MIX_CLIP_SAMPLES = 131,072` i16 samples shared across
  8 clips (65,536 stereo frames / 131,072 mono frames); overflow returns -2
  and prints `E_AUDIO_CLIP_CAP`; decode failure returns -3 + `E_VORBIS_*`.
- `compiler/src/codegen.rs`: `audio_play` uses the 14a mixer selector 30 when
  the cart bakes `__wav_dataN` or `__ogg_dataN`; Ogg-only carts previously
  fell into the legacy D1 player (returned -1).
- Ogg goes through the same Q8.8 bus gains, low-pass, delay and soft clip.
  Fixture `tests/audio/audio_ogg_fx.lila` (stereo_couple.ogg on three FX
  buses) renders 15,360 stereo frames / 61,484 B, peak 25,331, sha256
  `c0879b7f2cd22430e6a31b94f1c9dc543cca1fd2a5ddc243a95d5755f302e4b1` on
  Zig = C AOT = LLVM AOT.
- `runtime/src/audio_sink.zig` + runner `--audio-sink null|capture:<wav>|alsa`
  (and `alsa:<device>`): consumes the exact 256-frame mixer block also fed to
  `--audio-render`. Capture sink writes byte-identical 48 kHz stereo WAV
  (same sha `c0879b7f...`). ALSA is dynamically loaded, 48 kHz S16_LE stereo,
  256-frame blocks, behind `AUDIO_SINK` profile knob (default off); missing
  lib/device prints `E_AUDIO_NO_DEVICE` and keeps the game running. Sink does
  not touch `c.mem`; state hash stays `0x0EE8340D99DBA6FF` with sink off, null,
  missing ALSA, and across Zig/C AOT/LLVM AOT/Wasm.
- Device sink leg is a named **not-verified** leg on this headless cloud CPU:
  no `/dev/snd`, no `libasound.so.2`; no listening test or real ALSA playback
  was possible. No-device error path and capture proof passed.
- Wasm with AUDIO+AUDIO_FX: OGG playback off 1,085,212 B, on 1,085,947 B
  (+735 B detection only; decoder is native-only). Existing default 14c-2
  Wasm pins unchanged. Playback-off native runner object links no `E_VORBIS_*`
  decoder strings (dead-feature strip).
- Timings 128x96, 60 frames, `audio_ogg_fx.lila`, 5 runs each: sink off median
  2.200 ms (min 2.133, max 4.047, spread 1.914); sink on (`--audio-sink null`)
  median 2.146 ms (min 2.109, max 2.185, spread 0.076). Delta -0.054 ms <
  last spread: no speedup claim.
- Gate `scripts/test_ogg_playback.sh`: PASS=41 FAIL=0, three asserted sabotage
  legs landed before compile/run and were caught: skip bus gain sha
  `9e7fd28a...`, skip FX stage sha `b990c7a4...`, byte-swapped sink capture
  sha `6703aeaa...` != offline `c0879b7f...`. Folded into `test_audio.sh`.
- Fixed root causes during bring-up (no strike reset needed): (1) Zig inferred
  `u9` for `@min(..., 256)` in the sink block count, so `n * 4` panicked with
  integer overflow; typed `n: usize`. (2) The sink capture writer was switched
  to streaming mode after that fix. (3) Wasm build pulled `std.debug.print`
  through `Io.Threaded`; guarded the WAV cap print behind `!isWasm()`. (4) The
  dead-strip check initially matched the shared WAV cap string
  `E_AUDIO_CLIP_CAP`; narrowed it to `E_VORBIS_*` decoder strings.
- Final gate run (one at a time): `cargo test --release` 446 + 195 passed,
  0 failed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_audio.sh` all green (D1 PASS, audio14 PASS=30, audio_fx PASS=48,
  Vorbis PASS=25, Ogg playback PASS=41, 0 FAIL); `test_ogg_parse.sh` PASS=58
  FAIL=0; Wasm-pin scripts: `test_input_actions.sh` 51/0,
  `test_scene_format.sh` 22/0, `test_editor_gizmo.sh` 19/0,
  `test_editor_shell.sh` 26/0, `test_time_travel.sh` 17/0,
  `test_dev_reload.sh` 20/0, all with engine Wasm `1,081,598 B` /
  `32a23fd8...` unchanged; no 3-strike reset needed.

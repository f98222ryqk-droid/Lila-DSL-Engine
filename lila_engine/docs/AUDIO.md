# Audio (feature D, integer mixer and spatial audio)

## What it does

`runtime/src/audio.zig` adds a deterministic integer mixer beside the old
tracker/ADPCM code. Its state is module statics outside `c.mem`. All tiers
call the same leaves, so interpreter, AOT C, LLVM and wasm produce the same
samples.

- Sample store: signed 8-bit mono PCM, 8 samples, 8,192 bytes each.
- Voices: 32 voices. Each has Q32.32 phase, Q8.8 gain, linear pan, a loop
  flag and a 64-sample attack/release ramp.
- Output: 16-bit stereo at 44,100 Hz, captured into a stereo buffer.
- D2 spatial mode: `audio_play_at` places a voice at a Q24.8 world point.
  `audio_listener` sets the listener position and basis. Gain uses the stated
  inverse-distance curve, pan uses the listener right vector, and optional
  occlusion uses the existing `phys3d.rayCast` from listener to voice.
- Runner `--play-audio` sends 512-frame blocks to ALSA through
  `libasound.so.2`, or writes a WAV fallback.

## Opcodes

All opcodes are stack-form with no wire operand. Stack columns are
`pop → push`.

| Opcode | Hex | Stack | Language call | Meaning |
|---|---:|---|---|---|
| `AUDIO_RESET` | `0xF4` | 0 → 0 | `audio_reset();` | clear samples, voices, master gain and capture |
| `AUDIO_LOAD` | `0xF5` | 5 → 0 | `audio_load(id,src,off,len,rate);` | load signed 8-bit PCM from global array `src` |
| `AUDIO_PLAY` | `0xF6` | 4 → 1 | `let v = audio_play(sample,gain,pan,loop);` | start voice; returns voice id or `-1` |
| `AUDIO_STOP` | `0xF7` | 1 → 0 | `audio_stop(voice);` | start 64-sample release; `-1` stops all |
| `AUDIO_GAIN` | `0xF8` | 2 → 0 | `audio_gain(voice,gain);` | set voice gain; `voice < 0` sets master gain |
| `AUDIO_MIX` | `0xF9` | 1 → 0 | `audio_mix(frames);` | render `frames` stereo frames into capture |
| `AUDIO_PLAY_AT` | `0xFA` | 8 → 1 | `let v = audio_play_at(sample,gain,pan,loop,x,y,z,occlude);` | start positional voice; returns voice id or `-1` |
| `AUDIO_LISTENER` | `0xFB` | 9 → 0 | `audio_listener(px,py,pz,fx,fy,fz,rx,ry,rz);` | set listener position and basis |

`AUDIO_LOAD` source is encoded as `-(arr_id + 1)` where each u32 cell
contributes its low byte. `AUDIO_PLAY_AT` position is Q24.8 raw world units;
`occlude != 0` requests the physics ray test. `AUDIO_LISTENER` position is
Q24.8 raw and the forward/right vectors are Q8.8 raw (256 = 1.0).

## Limits and clamps

Sources: `runtime/src/audio.zig` constants (`MAX_SAMPLES`, `SAMPLE_CAP`,
`MAX_VOICES`, `OUT_CAP`, `D2_CAP`, `RAMP_LEN`, `REF_RAW`, `MAX_RAW`,
`OCCLUDED_Q8`) and functions `d1Load`, `d1Play`, `d1Gain`, `d1Mix`,
`d2AttenQ8`, `d2PanDotQ8`, `d2SetListener`.

- Samples: `MAX_SAMPLES = 8`, `SAMPLE_CAP = 8,192` bytes each, total 65,536
  bytes. `audio_load` clamps `len` to the array remainder and then to 8,192.
  `rate <= 0` uses 44,100 Hz. Invalid id/source leaves the sample empty.
- Voices: `MAX_VOICES = 32`. `audio_play` returns `-1` for an empty/invalid
  sample or when all 32 voices are busy. Voice state is 1,024 bytes;
  `MixerState` is 1,096 bytes (reported by the gate).
- Phase is Q32.32. Step = `(rate << 32) / 44,100` (truncating). Linear
  interpolation is `s0 + (((s1 - s0) * frac) >> 32)`.
- Gain is Q8.8, clamped `0..256` (256 = unity), for both voice and master.
  Pan is linear integer `-256..256`: left = `256 - max(pan,0)`, right =
  `256 + min(pan,0)`. The envelope ramps linearly over `RAMP_LEN = 64`
  samples (0 on the first sample). Output saturates to signed 16-bit.
- Capture: D1 buffer is `OUT_CAP = 44,100` stereo frames (176,400 bytes).
  D2 buffer is `D2_CAP = 88,200` stereo frames (352,800 bytes). `audio_mix`
  stops at the capture cap; `frames <= 0` does nothing.
- Spatial gain uses `REF_RAW = 256` (1.0 world) and `MAX_RAW = 2048` (8.0
  world): unity at or below reference, zero at or beyond max, and
  `trunc(REF*(MAX-d)*256/(d*(MAX-REF)))` clamped `0..256` between them.
  Exact gate values: d=512 -> 109, d=1024 -> 36.
- Spatial pan dot is clamped `-256..256`; total pan (base + spatial) is
  clamped `-256..256`. Listener basis components are clamped `-256..256`.
  Default listener is position 0, forward +Z, right +X, which keeps D1
  non-positional voices byte-identical.
- Occlusion hit factor is `OCCLUDED_Q8 = 64` (0.25); no hit is 1.0. The ray
  runs listener to voice with the exact distance as `maxDist`.
- Spatial attenuation, pan and occlusion are computed once per active
  positional voice per `audio_mix` call, not per sample.

## Demos and gates

| Slice | Demo cart | Gate script |
|---|---|---|
| D1 integer mixer | `demo/audio_mixer.lila` | `scripts/test_audio.sh` (+ `check_audio_mix.py`, `wasm_audio_mix.mjs`) |
| D2 spatial audio | `demo/audio_spatial.lila` | `scripts/test_audio_spatial.sh` (+ `check_audio_spatial.py`) |

The gates pin WAV SHA-256 and state hashes, check RMS/pan/loop/ramp facts and
attenuation/occlusion values, and require byte-identical WAVs across
interpreter, AOT C, LLVM and wasm. Teeth: `--corrupt-audio-gain`,
`--corrupt-audio-loop`, `--corrupt-audio-listener-right`,
`--corrupt-audio-atten`.

## Known gap

This VM has no ALSA device. `--play-audio` falls back to `out/mix.wav`, and
real audio-device playback has not been exercised here. Live playback is kept
out of the deterministic gates.

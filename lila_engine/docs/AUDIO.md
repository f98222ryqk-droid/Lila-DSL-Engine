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

---

# Slice 14a — fixed 48 kHz Q1.15 mixer, buses, voices and offline render

This section describes the newer 48 kHz mixer (`AUDIO` knob, default off).
The D1/D2 44.1 kHz tracker and positional mixer above is unchanged and stays
compiled in; its `audio_play`/`audio_stop` semantics apply to carts that do
not bake `wav_file` clips. Carts with one or more `wav_file` directives use
the Slice 14a mixer for `audio_play`/`audio_stop` (see below).

## Bake format: `.lilawav` and `lilac forge wav`

`lilac forge wav <in.wav> -o <out.lilawav>` reads an uncompressed PCM WAV at
bake time and writes an all-integer little-endian `.lilawav`:

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | magic `LWA1` |
| 4 | 2 | version `u16` = 1 |
| 6 | 1 | channels `u8` (1 or 2) |
| 7 | 1 | source bits `u8` (8 or 16, informational) |
| 8 | 4 | sample rate `u32` = 48000 |
| 12 | 4 | frame count `u32` |
| 16 | `frames * channels * 2` | interleaved signed `i16` Q1.15 samples |

Supported input: RIFF/WAVE PCM tag 1, **8-bit unsigned or 16-bit signed**,
**mono or stereo**, **48,000 Hz only**. 16-bit PCM samples are already Q1.15
and are stored unchanged. 8-bit unsigned samples are converted at bake time
to Q1.15 as `(u8 - 128) << 8` (so an 8-bit amplitude of 40 becomes Q1.15
10,240). The 8-bit example fixture `tests/audio/sfx.wav` has peak 10,240.

Named bake/include errors (each has a failing fixture in
`tests/audio/errors/` and a Rust unit test; `E_WAV_BAD_FILE` covers a
missing/unreadable input or output):

- `E_WAV_BAD_RIFF` — not RIFF/WAVE (or bad `LWA1` magic on read)
- `E_WAV_BAD_FORMAT` — missing/short `fmt ` chunk (or unsupported `.lilawav` version)
- `E_WAV_COMPRESSED` — WAV format tag other than PCM tag 1
- `E_WAV_BAD_BITS` — bits per sample other than 8 or 16
- `E_WAV_BAD_CHANNELS` — channels other than 1 or 2
- `E_WAV_BAD_RATE` — sample rate other than 48,000 Hz
- `E_WAV_BAD_DATA` — missing/empty/misaligned data chunk, zero frames, or clip past the sample cap
- `E_WAV_BAD_FILE` — cannot read input or write output

`wav_file "clip.lilawav"` in Lila source bakes a clip into hidden global
arrays `__wav_dataN` (`[rate, channels, bits, frames, samples...]`). The
cells ride the existing v6 baked cold-data trailer (the mesh-import path),
so they cost **zero instructions**; a small generated `__wav_init()` calls
`audio_clip_load(N, __wav_dataN)` before user `init()`. Up to **8** clips.
The array cells live in the GARR plane (default 32,768 cells, so the
practical baked-total cap can bind before the 131,072-sample OutArena pool).

## Mixer law (`runtime/src/audio.zig`)

- Fixed sample rate **48,000 Hz**; one tick renders exactly one **256-frame**
  block. `engine.frame()` calls `mixTick()` once per fixed tick, after the
  draw phase and before the frame counter increments.
- Samples are signed Q1.15 `i16`. All mixing is integer (`i64` accumulators).
- Four buses, in order: **0 = master, 1 = music, 2 = sfx, 3 = ui**.
- Each bus gain is Q8.8 raw (a Lila fixed literal's raw value: `1.0 = 256`),
  clamped to **0..1024** (0.0..4.0). Default is 256 (unity) on every bus.
- Each voice also has a Q8.8 gain clamped to **0..1024**.
- **16 voices total.** There is no separate per-bus cap: the per-bus voice
  limit is the same **16** total voices (all 16 may sit on one bus). Voice
  allocation takes the lowest free slot. When all 16 are active, **voice 17
  steals the oldest voice** (the active voice with the smallest start
  sequence number). A new voice starts at sample position 0. A non-looping
  voice deactivates after its last frame; a looping voice wraps its position
  modulo the clip frame count. Mono clips feed left and right equally.

Per output frame:

```
bus_sum[b] = sum over active voices on bus b of (sample_i16 * voice_gain_q8)
pre  = bus_sum[0] * 256
     + bus_sum[1] * bus_gain[1]
     + bus_sum[2] * bus_gain[2]
     + bus_sum[3] * bus_gain[3]          (scale 2^16)
out  = clamp_i16( (pre * bus_gain[0]) >> 24 )
```

- **Round rule:** `>> 24` is an arithmetic right shift on `i64`: it floors
  toward negative infinity (no `+ 0.5` rounding term).
- **Clamp rule:** after the shift, each channel is clamped to
  `[-32768, 32767]` and stored as `i16`.
- **Master gain** (`bus_gain[0]`) is applied once to every bus, including
  voices placed on bus 0. Bus-0 voices are pre-master unity (`* 256`).
- With all gains at 1.0 and one voice, the output sample equals the input
  sample exactly.

## State placement and caps

All 14a mixer state lives in the OutArena `.audio` section, **outside
`c.mem` and outside the state hash** (the section count is 11; `.audio` is
contiguous on Wasm and mmap-backed on native):

- `MixStorage`: header (`magic "AUD1"`, ready, frames_rendered, next_seq,
  4 bus gains, 256-frame L/R output block), 8 clip headers, 16 voice records,
  and a pool of **131,072 `i16` samples** (~256 KiB).
- Caps: **8 clips**, **131,072 samples** in the clip pool, **16 voices**,
  **4 buses**, **256 frames/tick**; bus/voice gain clamp `0..1024`.
- `audio_bus(bus, gain)` sets a bus gain (returns 0, or -1 for bad bus).
- `audio_play(bus, clip, gain, loop)` returns voice `0..15` or `-1`
  (bad bus, unloaded/bad clip, no storage). On carts with `wav_file`, this
  and `audio_stop(voice)` lower to the 14a mixer; `audio_stop` clears the
  voice immediately (returns 0, or -1 for a bad voice index).
- `audio_clip_load(clip, global_array)` is the generated init hook and
  validates header, array id, and the pool cap.
- `AUDIO` knob: `pub const AUDIO: bool = false` in
  `runtime/src/engine_config.zig` and `scripts/engine_profiles.sh`; with the
  knob off the mixer, hooks, and builtin work compile out (builtins are
  no-ops).

## Offline render mode (gate listens without a sound card)

The native runner accepts `--audio-render <path>` together with the normal
`--frames N` tick count. After each `engine.frame()`, it captures the latest
256-frame mixed block into a stereo buffer and writes a real PCM `.wav` on
disk at exit:

- 48,000 Hz, 16-bit signed, stereo, standard 44-byte RIFF/WAVE header
- total frames = `N * 256` (for example 5 ticks = 1,280 frames = 5,164 bytes)
- `--no-audio` only suppresses the legacy D1 `game.wav` pull; the 14a mixer
  still runs and `--audio-render` still captures it
- The **Wasm** leg is state-hash only: `wasm32-freestanding` has no host file
  writer, so the Wasm run proves the equal state hash but cannot write a
  rendered WAV to host disk.

## Demo and probes

- Demo: `tests/audio/audio.lila` with `tests/audio/music.lilawav` (stereo
  16-bit 48 kHz, 4,800 frames, peak 12,000, looping on bus 1 music) and
  `tests/audio/sfx.lilawav` (mono 8-bit, 2,400 frames, peak 10,240, one-shot
  on bus 2 sfx). `init()` sets all four bus gains to 1.0 and starts both
  voices.
- Gate: `scripts/test_audio.sh` (legacy D1 checks preserved, then calls the
  Slice 14a gate `scripts/test_audio14.sh`) with
  `scripts/check_audio_probe.py`. Forge bake determinism and all eight named
  errors; 5-tick offline render; non-silence with peak inside the stated
  window **[10000, 30000]**; byte-identical render sha256 on Zig, C AOT and
  LLVM AOT; equal state hash across knob on, knob off, C, LLVM and Wasm;
  Wasm size on/off delta; anti-vacuous sabotage (marker landed before build,
  sabotaged build compiled, forced-zero mix is silent and the gate fails).
- Reference run values for the 5-tick demo: Zig render peak **19,546**,
  nonzero samples **2,554 / 2,560**, 1,280 frames, sha256
  `cd5f39ecb5dac4a8f799037fbe63b54d4149bd634eb0729b80c73e1127a05cae`;
  state hash **`0x622948A7EE4E8515`** at tick 5 (knob on, knob off, C AOT,
  LLVM AOT and Wasm agree).
- Bus proof: muting the music bus (`audio_bus(1, 1.0)` -> `audio_bus(1, 0.0)`)
  drops the rendered peak from **19,546** to **10,240**, which is exactly the
  sfx clip's Q1.15 peak `40 << 8` (the bus gain formula with gain 0 contributes
  nothing from bus 1).
- Anti-vacuous: `check_audio_probe.py patch` rewrites the marker line
  `const mix_enable: bool = true; // AUDIO_MIX_ENABLE` to `false` with
  `SABOTAGE_AUDIO_MIX_ZERO_LANDED`; the marker is checked before build, the
  sabotaged runner is compiled first, its render has peak 0, and the same
  `expect` probe that passed on the real render fails on this silence.

## Not done in Slice 14a

- No DSP effects yet (reverb/filter/compressor/EQ are Slice 14b).
- No Ogg/Opus streaming decoder and no live hardware device output yet
  (Slice 14c). The legacy D1/D2 live ALSA fallback above is not the 14a
  output path.
- No resampling, no 24/32-bit float WAV input, no >2 channels, and no
  non-48,000 Hz input (rejected with named errors).
- Wasm offline WAV file output is not provided (state-hash leg only).

## Measured 14a numbers (reference run)

- Wasm SIMD (ReleaseSmall, same source tree): knob **off** `1,081,194 B`
  (sha256 `672bdac7df80721f91e8bae9c922a272613e08e167ef8ed3cff33ca655a0f338`),
  knob **on** `1,083,503 B`, delta **+2,309 B**. The committed default engine
  pin moved from the Slice 13c value `1,080,416 B` to `1,081,194 B`; the six
  Wasm-pin scripts were updated to this value and all six were rerun.
- Frame time at 128x96, `tests/audio/audio.lila`, 60 frames, 7 runs each
  (native ReleaseSafe runner, `--frames 60 --timings`):
  off median **1.492 ms** (min 1.451, max 3.076, spread 1.625 ms); on median
  **1.651 ms** (min 1.621, max 3.815, spread 2.194 ms). Median delta
  **+0.159 ms** is smaller than the earlier off spread (1.625 ms), so there
  is **no speedup claim**.

# Slice 14b — per-bus DSP effects (`AUDIO_FX` knob)

Adds optional DSP effects to the Slice 14a 48 kHz Q1.15 mixer. Integer and
fixed-point arithmetic only; no floats anywhere in the effect or mix path.
`AUDIO_FX` defaults off in `runtime/src/engine_config.zig` and
`scripts/engine_profiles.sh`; with the knob off the mix and state layout are
the 14a path (byte-identical WAV for the 14a demo, see the measured section).

## API and selectors

New builtins:

- `audio_fx_add(bus, kind, p0, p1)` — append one effect slot to a bus.
  Kinds: **0 low-pass**, **1 delay**, **2 soft clip**. Returns `0` on success.
- `audio_fx_clear(bus)` — drop all effect slots and effect state on a bus.
  Returns `0` on success.

Both reuse the existing `OP_PHYS_BODY` selector space: **selector 33** is
`audio_fx_add` and **selector 34** is `audio_fx_clear` (14a uses selectors
29..32). No new opcode, wire version or `spec/render_spec.toml` row is added.
The interpreter, C AOT and LLVM AOT call the bridge exports
`lila_audio14_fx_add(bus, kind, p0, p1)` and `lila_audio14_fx_clear(bus)`.

Parameters are raw integers (the same raw-cell convention as `audio_bus`):

- **Low-pass (kind 0):** `p0` is the Q1.15 coefficient, raw **0..32767**;
  `p1` must be `0`. A Lila `fixed` literal is Q24.8 raw (`0.5` is raw `128`),
  so pass the Q1.15 raw integer (for 0.5 pass `16384`) as an `int`.
- **Delay (kind 1):** `p0` is the delay in frames, raw **1..4096**; `p1` is
  the feedback in Q1.15, raw **0..32767**.
- **Soft clip (kind 2):** `p0` and `p1` must both be `0`.
- **Bus:** 0..3 (0 master, 1 music, 2 sfx, 3 ui). At most **4 effect slots
  per bus**; effects run in the order they were added.

Named errors (negative return codes, each checked by the gate fixture
`tests/audio/audio_fx_errors.lila`):

| Code | Name | When |
|---:|---|---|
| `0` | success | add/clear applied |
| `-1` | `E_AUDIO_FX_BAD_BUS` | bus outside 0..3 (add or clear) |
| `-2` | `E_AUDIO_FX_BAD_KIND` | kind outside 0..2 |
| `-3` | `E_AUDIO_FX_BAD_PARAM` | out-of-range/missed parameter (see above) |
| `-4` | `E_AUDIO_FX_DELAY_CAP` | delay frames above 4096 |
| `-5` | `E_AUDIO_FX_NO_SLOT` | add to a bus that already has 4 slots |

A failed add validates before changing the bus, so the chain is unchanged.

## Effect laws and mix order

Effects run per bus, in bus order (0, 1, 2, 3), before the master sum. For a
bus that has at least one effect slot, the chain input is the voice mix in
Q1.15 units computed with an arithmetic floor shift:
`x = bus_sum[b] >> 8` (not clamped before the chain, so soft clip can see a
hot bus). Each effect maps `(l, r)` samples through the chain in slot order.
The chain output is then multiplied by that bus's Q8.8 gain (bus 0 is
pre-master unity), summed into the master pre-mix, and the master Q8.8 gain
is applied once with the 14a `(pre * bg0) >> 24` floor shift and Q1.15 clamp.
A bus with **zero** effect slots keeps the exact 14a bus term (no `>> 8`
truncation), so audio with no effects added is bit-identical to 14a.

All right shifts are arithmetic on signed integers: they floor toward
negative infinity, with no `+ 0.5` rounding term.

### Low-pass (kind 0)

One-pole integer state filter, **per bus, per channel** (each slot has its
own state, so two low-pass slots on one bus have independent state). State is
zero when the slot is added or the bus is cleared. For input `x` clamped to
i16 and previous state `prev`:

```
y = clamp_i16( prev + ( ((clamp_i16(x) - prev) * coeff_q15) >> 15 ) )
state = y
```

`coeff_q15` is `p0`. Coefficient 0 gives `y = prev = 0` forever (silence for
that bus). Coefficient 32767 is near pass-through.

### Delay (kind 1)

Integer ring buffer of **4096 frames** per channel in the slot. `w` starts
at 0. Read `d` at `(w + 4096 - delay_frames) & 4095` before writing:

```
y = clamp_i16( clamp_i16(x) + ((delayed * feedback_q15) >> 15) )
ring[w] = y
w = (w + 1) & 4095
```

Feedback 0 makes `y = clamp_i16(x)` (no echo tail). Frames above 4096 fail
with `E_AUDIO_FX_DELAY_CAP`. Add frames 0 fails with `E_AUDIO_FX_BAD_PARAM`.

### Soft clip (kind 2)

Per-sample symmetric integer saturation with constants `T = 24576` (0.75),
`K = 16384` (0.5), `R = 32767 - T = 8191`:

```
ax = |x|
if ax <= T:  |y| = ax
else:        d = ax - T
             |y| = T + floor(R * d / (d + K))      (integer division, trunc)
y = sign(x) * |y|, clamped to [-32768, 32767]
```

The law is monotonic and bounded for all integer `x`, including hot bus
values outside Q1.15. Example: hot bus input `40960` (sfx peak 10240 times
voice gain 4.0) maps to `28671`; bypassing soft clip leaves the hot value
and the final hard clamp reaches magnitude `32768`. `x = -32768` maps to
`-27306` under this law, not to `-32768`.

## State placement, caps and stripping

Effect state lives inside `MixStorage` (`MixStorageFx`) in the OutArena
`.audio` section, next to the 14a header/clips/voices/samples pool and
**outside `c.mem` and outside the state hash**. No effect can move the
gameplay state hash. Caps: **4 buses**, **4 slots per bus**, **4096 delay
frames per channel per delay slot**, delay ring 16 KiB per slot. `MixStorage`
includes the FX field only when `AUDIO_FX` is on; when off it is the exact
14a layout.

`AUDIO_FX` is a comptime knob in `engine_config.zig` and a knob/profile
override (`audio_fx`) in `engine_profiles.sh`, default off. With `AUDIO_FX`
off, `mixTick` takes the 14a loop and the effect functions/rings are not
referenced or linked (`audio_fx_add`/`audio_fx_clear` are no-op stubs).
The default engine (audio off, effects off) links neither audio effects nor
the 14a mixer.

## Fixtures and gate

- `tests/audio/audio.lila` (14a demo) is **unchanged**; its 5-tick render
  still has sha256 `cd5f39ecb5dac4a8f799037fbe63b54d4149bd634eb0729b80c73e1127a05cae`.
- New `tests/audio/audio_fx.lila` puts all three effects on different buses:
  bus 1 low-pass (`coeff 16384`, gain 0.25), bus 2 delay (1024 frames,
  feedback 16384, gain 0.5), bus 3 soft clip (hot sfx, gain 4.0, bus gain
  0.5). Isolated fixtures `audio_fx_lp.lila`, `audio_fx_delay.lila`,
  `audio_fx_clip.lila` each exercise one effect for the sabotage legs.
  `audio_fx_errors.lila` exercises all five named error codes via SRAM.
- Gate `scripts/test_audio_fx.sh` (folded into `scripts/test_audio.sh` after
  the old D1 and 14a legs; old assertions are not changed) with
  `scripts/check_audio_fx_probe.py`. Covers default-off config, fixtures,
  offline renders and peaks, 14a sha256, state hash on/off and all four
  runtimes, C/LLVM WAV byte identity, Wasm size points, FX error codes, and
  three anti-vacuous sabotages (marker landed before build, sabotaged build
  compiles, runs and fails the baseline expectation).

## Measured 14b numbers

- All-effects demo (`audio_fx.lila`, 5 ticks): peak **22,767**, 2,558
  nonzero samples, sha256
  `f75d84572ab04e112ec52aeb0b1ac565c1ac7b851c74840e37b2e86363138647`
  on Zig, C AOT and LLVM AOT; state hash at tick 5
  **`0x0EE8340D99DBA6FF`** on FX on, FX off, AUDIO off, C AOT, LLVM AOT and
  Wasm.
- Isolated effects: low-pass peak **11,961** (sabotage coeff 0 -> **0**);
  delay 15 ticks peak **12,160** with tail from frame 2400 peak **6,080**
  (sabotage feedback 0 -> tail **0**); soft clip peak **28,671** (sabotage
  bypass -> magnitude **32,768** hard clamp).
- FX error codes: `[-1,-2,-3,-3,-4,-3,-3,-3,0,0,0,0,-5,-1,0,0]`.
- Wasm SIMD size points (ReleaseSmall, same source tree): **audio off**
  `1,081,598 B` (sha256
  `5d656bf4beb2a6510087d8d1fe64358046ab401f9023994a1b11d56ee143f2d0`);
  **audio on, `AUDIO_FX` off** `1,083,915 B` (+2,317 B over off; this
  includes the 14a mixer plus two tiny no-op FX stub exports); **audio on,
  `AUDIO_FX` on / all three effects** `1,085,203 B` (+1,288 B over the
  no-FX build). The committed default engine pin moved from 14a's
  `1,081,194 B` / `672bdac7...` to the new `1,081,598 B` /
  `5d656bf4...`; all six Wasm-pin scripts were updated and rerun.
- Frame time at 128x96, `tests/audio/audio_fx.lila`, 60 frames, 7 runs each
  (native ReleaseSafe runner, `--frames 60 --timings`): **audio off** median
  **1.516 ms** (min 1.497, max 1.534, spread 0.037 ms); **audio on, no
  effects** median **1.746 ms** (min 1.723, max 1.791, spread 0.068 ms);
  **audio on, all three effects** median **2.031 ms** (min 2.015, max 2.061,
  spread 0.046 ms). Median deltas (+0.230 ms audio/no-FX over off, +0.285 ms
  all-FX over audio/no-FX) are larger than the earlier spreads, so these
  are measured increases, **not a speedup**.

## Not done in Slice 14b

- No reverb, compressor, EQ, chorus or per-voice effect sends; only the
  three stated per-bus effects, 4 slots per bus, delay capped at 4096 frames.
- No fractional delay, parameter automation or runtime knob visibility for a
  game; `AUDIO_FX` is a build profile knob.
- Wasm cannot write a rendered WAV file and its effect audio is not compared
  sample-for-sample; the Wasm leg checks the state hash and build size only.
- No live hardware playback (native ALSA/D1 fallback is not the 14a/14b
  output path). Ogg/Opus streaming decode and live output are Slice 14c.

## Slice 14c-1 — Ogg container reader + Vorbis header parse

Scope is the Ogg container and the three Vorbis header packets only. There is
no PCM decode (14c-2) and no live hardware output (14c-3).

### Source files and contracts

- `runtime/src/ogg.zig`: streaming, integer-only Ogg reader. It scans pages
  sequentially, reads the 27-byte header and lacing segment table, cuts the
  body into at-most-255-byte segments and joins them into packets. A lacing
  value of 255 continues a packet; a value below 255 ends it. Packets may span
  pages (`header_type & 0x01` continued flag) and may end mid-page. Every page
  is checked against the standard Ogg CRC32 polynomial `0x04c11db7`, initial
  value 0, MSB-first, with checksum bytes 22..26 treated as zero.
  Named errors: `E_OGG_BAD_CAPTURE`, `E_OGG_BAD_VERSION`, `E_OGG_BAD_SERIAL`,
  `E_OGG_TRUNCATED`, `E_OGG_BAD_CRC`; defensive `E_OGG_BAD_CONTINUATION` and
  `E_OGG_PACKET_CAP` (65,536-byte packet / caller-buffer cap).
- `compiler/src/vorbis_format.rs`: bake-side Ogg page scan (CRC on every page,
  stream serial binding, packet join) and Vorbis header parse. Identification
  requires version 0, channels 1 or 2, sample rate 48000 or 44100, block sizes
  from 64 to 8192 with short <= long, and the framing bit. Comment safely
  checks and skips vendor length/count/strings and the framing bit. Setup
  decodes codebooks (ordered and unordered, sync `0x564342`, lookup types 0/1/2
  with integer-root `lookup1_values`), time-domain placeholder, floor 1
  (partitions, classes, master/subclass books, multiplier, X list), residues
  0/1/2 (cascade bits and residue books), mappings (coupling, reserved, mux,
  submap time placeholder/floor/residue), modes and the framing bit. Malformed
  headers use `E_VORBIS_BAD_*`, `E_VORBIS_FLOOR_TYPE`,
  `E_VORBIS_RESIDUE_TYPE`, `E_VORBIS_MAPPING_TYPE`.
- Fixed-size header struct caps, each with its own named error:
  **64 codebooks** (`E_VORBIS_CAP_CODEBOOKS`), **4 floors**
  (`E_VORBIS_CAP_FLOORS`), **8 residues** (`E_VORBIS_CAP_RESIDUES`),
  **8 mappings** (`E_VORBIS_CAP_MAPPINGS`), **64 modes**
  (`E_VORBIS_CAP_MODES`). Codebooks, floors, residues, mappings and modes are
  stored in fixed arrays with counts in `VorbisHeader`; no `Vec` is used for
  the stored setup. (The mode field is 6 bits + 1, so its maximum count of 64
  equals the cap; the cap check is defensive. Overflow fixtures cover the
  reachable caps: codebooks, floors, residues and mappings.)
- `lilac forge ogg --info <file>` prints plain lines checked by the gate:
  `channels=...`, `sample_rate=...`, `codebooks=...`, `floor_types=...`,
  `residue_types=...`, `mode_count=...`. Bad input exits non-zero with the
  named error (missing file: `E_OGG_BAD_FILE`).

### Fixture pin and provenance

- `tests/audio/birdsong.ogg`: **27,589 B**, sha256
  `9af0ae39f3886cec113a9723d96825c3bcb814eaef5e67dbea4faf79dc1b8513`.
  Downloaded unmodified from
  `https://raw.githubusercontent.com/thestonefox/media-fixtures/main/audio/ogg/nature/birdsong-48000hz-mono.ogg`
  (thestonefox/media-fixtures, audio files CC0 1.0; README says libvorbis
  quality 4, 48 kHz). It is never trimmed or re-encoded after this pin.
  Parsed facts: Ogg version 0, 1 channel, 48,000 Hz, block sizes 256/2048,
  5 pages, 146 packets, codebooks=39, floor_types=1,1 (2 floors),
  residue_types=1,1 (2 residues), mappings=2, modes=2 (short mode 0 / long
  mode 1), vendor `Lavf62.9.101` length 12, 1 comment. Page 1 carries the
  63-byte comment and the 3,460-byte setup packet ending at the page end;
  packet ends occur mid-page (141 mid-page ends on this stream).
- `tests/audio/ogg_split.ogg`: synthetic container fixture **1,152 B**, sha256
  `371e81d5f63c85a93a1bedbd7151ed993e83412f3a661a71b742e916d53645cd`,
  3 pages, 5 packets (`265, 275, 5, 510, 7` bytes), 2 packets split across
  pages (including one ending via a 0-length lacing segment), 4 mid-page
  packet ends. Proves the page-crossing and mid-page join rules.
- `tests/audio/errors/ogg_*.ogg`: nine derived bad fixtures with valid page
  info except their named fault: `bad_capture`, `bad_version`, `bad_serial`
  (page 1 serial differs), `truncated_page` (last page cut), `bad_crc` (page 0
  stored checksum flipped only), `cap_codebooks` (65 > 64), `cap_floors`
  (5 > 4), `cap_residues` (9 > 8), `cap_mappings` (9 > 8).

### OGG knob, stripping and ABI

`OGG` is a comptime knob in `runtime/src/engine_config.zig` and
`scripts/engine_profiles.sh` (`ogg` knob/override), default off (`false` /
`P_ogg=0`). The runtime bridge exports `lila_ogg_probe` only under comptime
`if (OGG)`: it parses a built-in one-page Ogg stream through the real CRC/page/
packet path and returns 1. With OGG off, the probe export is absent and no Ogg
code is linked (Wasm size equals the prior 14b size); Zig still resolves the
comptime import source and adds name-section bytes, so the off Wasm sha changed
from 14b's `5d656bf4...` to `32a23fd8...`; all six Wasm-pin scripts were
updated and rerun. The mixer, effects and `c.mem` are untouched.

### Gate and measured 14c-1 numbers

- `scripts/test_ogg_parse.sh` (58 PASS, 0 FAIL): default-off knob checks,
  fixture pins, native `ogg_probe` facts for good and split fixtures, forge
  `--info` exact lines, all named error fixtures for forge and probe, missing
  file `E_OGG_BAD_FILE`, asserted CRC sabotage (marker landed before rebuild;
  sabotaged CRC-always-OK probe parses the bad-CRC fixture so the baseline
  expectation fails), Wasm size/sha off/on with export-strip and on-probe
  checks, and state hash on all four runtimes.
- Wasm SIMD (ReleaseSmall, same source tree): **OGG off** `1,081,598 B`,
  sha256 `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`;
  **OGG on** `1,082,237 B` (**+639 B**), sha256
  `b3169db62eaf7460017dfb5044533d5e7a6501682afe7db8a0c7ec2df92053e7`.
  Off exports no `lila_ogg_probe`; on exports it and returns 1.
- Gameplay state hash on `tests/audio/audio_fx.lila` at tick 5 is unchanged:
  **`0x0EE8340D99DBA6FF`** on Zig (OGG off and on), C AOT (OGG on), LLVM AOT
  (OGG on), and Wasm SIMD (OGG off and on).

### Not done in Slice 14c-1

- No Vorbis audio packet decode / PCM output (14c-2), no Opus, no live
  hardware output (14c-3), no Ogg asset embedding or runtime playback ABI, no
  seeking/gapless/multiplexed-stream selection or chained-stream handling.
- Runtime `ogg.zig` parses the container only; the Vorbis header parser lives
  in Rust for the bake side. No timing benchmark is claimed for this slice.

## Slice 14c-2 — integer/fixed-point Vorbis PCM decode (native-only)

### Files, scope and streaming contract

- `runtime/src/vorbis.zig`: new streaming decoder. It takes the Ogg packets
  from `ogg.zig` (header identification/comment/setup parsed in the same
  module), decodes one audio packet at a time into the current block, keeps
  the overlap-add tail and previous floor/window state across packets, writes
  PCM straight to the WAV writer, and never holds the whole PCM output in
  memory.
- Supported exactly as accepted by 14c-1 and required by the fixtures:
  Vorbis I, 48 kHz, mono or stereo; floor 1; residue types 0, 1 and 2;
  mappings with mono/stereo inverse coupling; codebook lookup types 0
  (scalar floor books) and 1/2 (VQ residue books, including sparse/ordered
  codebooks); mode block sizes 256, 512, 1024 and 2048. Unsupported input
  returns named errors: `E_VORBIS_UNSUPPORTED_FLOOR0`,
  `E_VORBIS_UNSUPPORTED_CODEBOOK`, `E_VORBIS_UNSUPPORTED_FEATURE`,
  `E_VORBIS_BAD_BLOCKSIZE`, plus the 14c-1 header/container errors.
- Resampling is out of scope. Only 48 kHz decodes to the 14a mixer/CLI; any
  other rate (including 44,100 Hz) returns `E_VORBIS_BAD_RATE` and writes no
  samples. No float path exists: no `f32`, `f64`, `@floatFromInt` or float
  arithmetic in `vorbis.zig` or `vorbis_twiddle.zig`.
- `runtime/src/vorbis_twiddle.zig`: checked-in fixed-point tables, generated
  once and committed, never computed at runtime with floats:
  - `COS_Q22[8192]`: Q22 cosine table (`TWIDDLE_BITS = 22`,
    `TWIDDLE_SCALE = 1 << 22`) for the direct IMDCT.
  - `FLOOR_DB_Q24[256]`: Q24 floor dB-to-amplitude curve (index 0..255).
  - `WINDOW_{256,512,1024,2048}_Q20`: Q20 sine-squared half-windows
    (128/256/512/1024 entries).
- `runtime/src/vorbis_c.zig`: C ABI wrapper used by
  `lilac forge ogg --decode <file.ogg> -o <out.wav>`; compiler/build.rs builds
  it as a PIC static Zig library (`-O ReleaseFast -fPIC`) and
  links it into `lilac`. The command writes a 16-bit PCM WAV at the stream
  rate (44-byte RIFF header, samples in order) and prints the frame/channel/
  rate summary. `--info` is unchanged.
- `runtime/src/vorbis_rt.zig`: native+OGG bridge (`lila_ogg_set_out_path`,
  `lila_ogg_decode_load`) that unpacks the raw bytes from the baked global
  array cell 0 (length) + cells 1.. (little-endian 4-byte words) and calls the
  same streaming decoder. `ogg_file "file.ogg"` bakes raw stream bytes into a
  hidden `__ogg_dataN` GARR array via the v6 baked trailer (cell 0 = byte
  length), and the Lila builtin `ogg_decode_load(data_arr)` dispatches through
  the existing `OP_PHYS_BODY` selector 35 in the VM and both AOT backends.
  `runner --ogg-decode-out <path>` sets the output WAV path before `init()`;
  `tests/audio/ogg_decode.lila` calls the builtin with its baked birdsong
  bytes. No new opcode was added to `spec/render_spec.toml`; the mixer,
  effects and `c.mem` are untouched.

### Sample format, shifts and rounding (all integer)

- Domain chain: residue/codebook values **Q20**; floor curve `FLOOR_DB_Q24`
  **Q24**; spectral coefficients **Q20**; audio samples **Q15** (same full
  scale as the 14a mixer, clamped to `i16`, written as 16-bit little-endian
  PCM). Raw 16-bit sample `s` represents `s / 32768` full scale.
- Floor apply: `spec_Q20 = (res_Q20 * floor_Q24 + 2^23) >> 24`.
- IMDCT: direct sum over `k` of `spec_Q20[k] * COS_Q22[t]` accumulated in
  `i64` (Q42), then `(acc + 2^26) >> 27` -> **Q15**.
- Window multiply / overlap-add: saved tail and current block are Q15; Q20
  half-window terms `a = y * w[j]` and `b = prev_win * w[plen-1-j]` (Q35),
  combined as `(a + b + 2^19) >> 20` -> **Q15**. The un-windowed right tail is
  saved as the next packet's `prev_win` (Q15).
- Output clamping: `clampSample` clamps Q15 values to the signed 16-bit range
  before writing; no scaling or extra rounding happens in the WAV writer.
- WAV length uses the last audio page's granule position; if the stream ends
  early it zero-fills to that count in whole frames; extra decoded samples
  beyond the granule count are dropped. Header is 44 bytes, little-endian.
- Decoder checks the framing bit, packet modes/blocksizes, codebook sync and
  lookup shapes, floor/residue/mapping caps and ranges, and returns a named
  error instead of guessing on malformed/unsupported input.

### Fixtures, reference comparison and measured numbers

Reference tool used (user-space venv): **Python soundfile 0.14.0**,
**libsndfile 1.2.2**, **numpy 2.5.5**, decoding the same `.ogg` to `int16`
and comparing element-by-element. Full-scale tolerance checked by the gate:
max absolute error < 2% of full scale (`< 655.36` in 16-bit units), RMS <
0.5% of full scale (`< 163.84`), correlation `>= 0.9999`.

- `tests/audio/birdsong.ogg` (mono, 48 kHz, 27,589 B, sha256
  `9af0ae39f3886cec113a9723d96825c3bcb814eaef5e67dbea4faf79dc1b8513`):
  144,000 frames, 288,044 B WAV. Our decoded WAV sha256
  `2002c5435b147211ec6712cc198832eef3a1cde6b55f61b44cb21a1350ae5794`.
  Reference WAV (soundfile PCM_16) sha256
  `4e08975b0da25d7a8dc6426ca2f06cc0f8d43bb11baf5f246c6d84845e1d2718`.
  Measured: **max absolute error 1** (LSB), **RMS 0.499229** (16-bit units),
  **correlation 0.999999893411**; our peak 11,904, reference peak 11,904.
  Error is far below tolerance (max 0.003% FS, RMS 0.0015% FS).
- `tests/audio/stereo_couple.ogg` (stereo coupling fixture, 48 kHz,
  **5,011 B** (< 20 KB), sha256
  `25593a4e222720bee1475335d4c83d52358a903f94c0b0e66e144f9a900f51aa`): made
  from the same CC0 `tests/audio/music.wav` source family — first 4,800 stereo
  frames encoded to Ogg Vorbis with soundfile/libvorbis. 4,800 frames,
  19,244 B WAV. Our decoded WAV sha256
  `d21b09381c5b7555f17c6d49d22d7710c560dab9a4acfe9f9e5ca7fcdf3898c9`.
  Reference WAV sha256
  `ae27e78e3db47f2e6e5b6d5b9271819acf1aa42c29d7ece3f7753e572fe39b69`.
  Measured: **max absolute error 2** (LSB), **RMS 0.539869** (16-bit units),
  **correlation 0.999999998328**; our peak 12,294, reference peak 12,294.
  Error is far below tolerance (max 0.006% FS, RMS 0.0016% FS).
- The reference comparison is re-run by the gate when soundfile+numpy are
  present; when absent it prints `SKIP: reference comparison — soundfile/numpy
  not present` and never silently passes. The pinned decoded WAV sha256 checks
  always run.

### Cross-runtime, OGG knob and Wasm

- Cross-runtime decoded WAV sha256 for `birdsong.ogg` via
  `tests/audio/ogg_decode.lila` + `ogg_file`: **Zig interpreter = C AOT =
  LLVM AOT = `2002c5435b147211ec6712cc198832eef3a1cde6b55f61b44cb21a1350ae5794`**,
  144,000 frames.
- The decoder is **native-only** this turn. The OGG knob
  (`engine_config.zig` / `engine_profiles.sh`, default off) gates
  `vorbis_rt.zig` inside the existing bridge comptime block behind
  `OGG and !isWasm()`; with OGG off a native stub keeps AOT link closure and
  returns -1, and no decoder strings/code link into the native runner (gate
  checks `E_VORBIS_UNSUPPORTED_FLOOR0` is absent). The Wasm build is
  byte-identical to 14c-1: **OGG off** `1,081,598 B`, sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`; **OGG on
  (parse only)** `1,082,237 B`, sha256
  `b3169db62eaf7460017dfb5044533d5e7a6501682afe7db8a0c7ec2df92053e7`. No Wasm
  decode export exists, so there is no third size point.
- Gameplay state hash on `tests/audio/audio_fx.lila` at tick 5 stays
  **`0x0EE8340D99DBA6FF`** on Zig (OGG off/on), C AOT, LLVM AOT and Wasm SIMD
  (OGG off/on); the mixer, effects and `c.mem` are unchanged.

### Gate and sabotage evidence

- `scripts/test_vorbis_decode.sh` (also invoked at the end of
  `scripts/test_audio.sh`): fixture pins, forge decode pins/WAV facts,
  reference tolerance or named SKIP, native OGG-off decoder-strip check,
  cross-runtime hashes, and three asserted sabotage legs (marker must land
  before compile; rebuilt tool must run and change the output):
  - **floor 1 curve zeroed** (spec product `* 0`): sabotaged output is silent
    (peak **0**) and its WAV sha256 differs from the baseline, so the gate
    fails.
  - **overlap-add tail zeroed**: sabotaged birdsong WAV sha256 differs from
    the baseline (frame-boundary samples jump).
  - **inverse coupling skipped** (`mapping.coupling_count * 0` on the stereo
    fixture): sabotaged stereo WAV sha256 differs from the baseline.
- Measured gate run: **`PASS=25 FAIL=0 SKIP=0`**. Sabotage output hashes:
  floor-zero `5cffdd4793d2c7986a33d893ef9f6e29f84420b47f145c3669ecc971581941e7`
  (peak 0); overlap-tail-zero
  `3531248dbdef3527f1f6fb090ddc5457064804efc2ba67fd39e2f6082fcf2f86`;
  inverse-coupling-skip
  `8f838ff8dceed7a98f4dd30efb0860951d443e9392624bbaf787f9373126b06f`.
- No timing benchmark is claimed for this slice.

## Slice 14c-3 — Ogg playback through the mixer ABI + output sink

### Runtime Ogg clip load (`audio_clip_load`)

- `audio_clip_load(clip, data_arr)` now accepts a baked `__ogg_dataN` blob as
  well as a `.lilawav` blob. Ogg blobs are detected by cell 0 byte length plus
  cell 1 capture magic `OggS` (`0x5367674F` little-endian); WAV blobs keep the
  existing `[rate, ch, bits, frames, samples...]` layout. No new opcode and no
  wire-version change: the existing `OP_PHYS_BODY` selector 32 is reused.
- Ogg load is **native-only** behind the `OGG` knob (`OGG and !isWasm`).
  `vorbis.decodeOggToSamples()` writes packets directly into the mixer's fixed
  `s.samples` region through a caller-owned bounded slice, with no intermediate
  PCM array or WAV file: the stream remains packet-streaming, and the mixer
  store itself is the bounded buffer. A Wasm build with `AUDIO`+`OGG` on keeps
  only the Ogg detection branch and returns `-3` (native decoder absent).
- **Clip cap:** `MIX_CLIP_SAMPLES = 131,072` `i16` samples (262,144 bytes,
  shared across all 8 clips); that is 65,536 stereo frames or 131,072 mono
  frames at 48 kHz. An Ogg or WAV clip that does not fit the remaining capacity
  fails with return **`-2`** and prints **`E_AUDIO_CLIP_CAP`**. Other bad
  index/array/header cases return `-1` (`E_AUDIO_BAD_CLIP`); an Ogg decode
  failure returns `-3` and prints the Vorbis error name (`E_VORBIS_*`).
  Example: `birdsong.ogg` (144,000 mono frames) does not fit and returns -2.
- `compiler/src/codegen.rs`: `audio_play` lowers to the 14a mixer selector 30
  when the cart bakes `__wav_dataN` **or** `__ogg_dataN`; legacy carts keep the
  D1 player opcode. The mixer case is unchanged.

### Ogg through buses and effects (pinned fixture)

- Decoded Ogg voices enter the same `mixTickFxImpl` path as WAV voices, so the
  same per-bus Q8.8 gains, low-pass, delay and soft clip apply unchanged.
- Fixture `tests/audio/audio_ogg_fx.lila`: loads `stereo_couple.ogg` (4,800
  stereo frames, 48 kHz) into clip 0 and loops it on three buses: bus 1 gain
  0.5 + low-pass 0.5; bus 2 gain 0.25 + 1024-frame delay feedback 0.5; bus 3
  gain 0.5 + soft clip (voice gain 4.0). Master bus gain 1.0. 128x96, 60 frames
  = 15,360 stereo frames (61,484 B WAV).
- Pinned result: peak **25,331**, non-zero samples **30,720**, sha256
  **`c0879b7f2cd22430e6a31b94f1c9dc543cca1fd2a5ddc243a95d5755f302e4b1`**.
  Zig interpreter = C AOT = LLVM AOT for both the WAV and its capture sink.

### Live output sink (48 kHz mixer)

- `runtime/src/audio_sink.zig` defines the sink interface. The runner flag is
  `--audio-sink <mode>` next to `--audio-render`:
  - `null`: consumes each 256-frame block and discards it; leaves
    `--audio-render` byte-identical.
  - `capture:<path>`: file-backed capture written incrementally per block with
    the same 44-byte 48 kHz stereo 16-bit WAV header as `--audio-render` and
    the same little-endian `i16` sample packing. Capture bytes equal the
    offline WAV sha256 **`c0879b7f...`** exactly.
  - `alsa` / `alsa:<device>`: dynamically loads `libasound.so.2` and opens
    `snd_pcm_open` + `snd_pcm_set_params` with `SND_PCM_FORMAT_S16_LE`,
    `SND_PCM_ACCESS_RW_INTERLEAVED`, 2 channels, 48,000 Hz, 100 ms latency;
    each block is written as 256-frame stereo interleaved samples via
    `snd_pcm_writei` (EPIPE retries after `snd_pcm_prepare`). The ALSA code is
    compiled only when the profile knob **`AUDIO_SINK`** is true (default
    false; `scripts/engine_profiles.sh` knob `audio_sink`, default 0).
- Missing `libasound.so.2`/symbol/device (including `alsa:lila_missing_device`)
  prints the named error **`E_AUDIO_NO_DEVICE`** and the game keeps running.
- The sink consumes the exact block copied from the mixer header that
  `--audio-render` receives; it never writes `c.mem`. State hash stays
  `0x0EE8340D99DBA6FF`: sink off, null sink and missing-device ALSA run all
  match on Zig, C AOT and LLVM AOT.
- **Not verified on this machine:** it is a headless cloud CPU with no sound
  card (`/dev/snd` absent) and no `libasound.so.2`. No listening test or real
  ALSA device playback/pacing was possible. The device sink leg is a named
  **not-verified** leg: hardware output/listening = NOT VERIFIED; the
  no-device error path and file-backed capture proof passed.

### Cross-runtime, Wasm and dead-feature stripping

- Gameplay state hash on `tests/audio/audio_fx.lila` at tick 5 stays
  **`0x0EE8340D99DBA6FF`** on Zig (OGG off and on; sink off/null/missing ALSA),
  C AOT, LLVM AOT and Wasm SIMD (OGG playback off/on).
- Wasm size with `AUDIO=true` + `AUDIO_FX=true` (playback off = OGG false,
  playback on = OGG true): **off `1,085,212 B`**, **on `1,085,947 B`**, delta
  **+735 B** (the Ogg detection branch only; the Vorbis decoder is native-only
  and has no Wasm export). Existing 14c-2 default Wasm pins stay unchanged:
  OGG off `1,081,598 B` sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`; OGG on
  parse-only `1,082,237 B` sha256 `b3169db6...`.
- Dead-feature stripping: the native playback-off runner object
  (`AUDIO=true`, `AUDIO_FX=true`, `OGG=false`) carries no `E_VORBIS_*` decoder
  error strings, so a build without OGG playback links no decode path.

### Timings (128x96, 60 frames, `audio_ogg_fx.lila`)

- Sink off (5 runs): `[2.775, 2.200, 4.047, 2.133, 2.151]` ms, median
  **2.200 ms**, min 2.133, max 4.047, spread **1.914 ms**.
- Sink on (`--audio-sink null`, 5 runs): `[2.185, 2.109, 2.146, 2.166, 2.145]`
  ms, median **2.146 ms**, min 2.109, max 2.185, spread **0.076 ms**.
- Median moved by -0.054 ms, less than the last spread (1.914 ms): **no
  speedup claim**.

### Gate and sabotage evidence

- `scripts/test_ogg_playback.sh` (folded into `scripts/test_audio.sh`):
  PASS=41 FAIL=0. It checks knob defaults, fixture pin, Ogg cap named error,
  Ogg+FX pinned WAV, capture == offline WAV, null sink, missing ALSA named
  error + state hash, cross-runtime state hash + AOT pinned WAV/capture,
  Wasm playback on/off state hash and sizes, dead-strip check, and three
  asserted anti-vacuous sabotage legs (marker must be in the patched source
  before compile/run, and each must fail the gate):
  - **skip bus gain** (`bg1` forced to 256): WAV sha
    `9e7fd28ae05be2042b1c6b8a0a018b6722f7ef3b92dfa972f60cac613ccba26a`
    != pinned -> caught.
  - **skip FX stage** (low-pass kind check disabled): WAV sha
    `b990c7a4b19d791afc61d03733b304a5850d3e80351905f807748a285b1f11b8`
    != pinned -> caught.
  - **byte-swapped sink write** (`@byteSwap` on left samples): captured sink
    sha `6703aeaa9d1271e2a82b54e8034fcb9f85f76645ba0e2569096aef585ba994bd`
    != offline pinned WAV -> caught.

## Slice 14d-1 — Ogg Opus container and header parse only

No Opus PCM decode is implemented in this slice. This is the parse layer that
14d-2 will consume; playback, mixer integration and listening tests are open.

### Parser (`runtime/src/opus.zig`)

- Uses the existing `runtime/src/ogg.zig` page reader for every page: capture
  magic, Ogg version, stream serial, full page CRC32 (`E_OGG_BAD_CRC` etc.),
  lacing and cross-page packet join. No second Ogg container reader exists.
- **OpusHead** (first packet): magic `OpusHead`; version 0..15; channels;
  pre-skip; input sample rate; output gain; mapping family 0/1/255. Family 0
  allows 1 or 2 channels; family 1/255 read stream count, coupled count and the
  channel mapping table, and validate stream/coupled/mapping bounds. Header
  pages must carry granule 0.
- **OpusTags** (second packet): magic `OpusTags`; little-endian vendor length
  and string; comment count and each comment length; trailing packet bytes are
  ignored per the container rule. Missing tags packet -> `E_OPUS_BAD_TAGS`.
- Named errors: `E_OPUS_BAD_MAGIC`, `E_OPUS_BAD_VERSION`,
  `E_OPUS_BAD_CHANNELS`, `E_OPUS_BAD_MAPPING`, `E_OPUS_BAD_TAGS`,
  `E_OPUS_TRUNCATED` (short header/tags/comment), `E_OPUS_BAD_PACKET` (TOC or
  packet length/frame-count mismatch), `E_OPUS_BAD_GRANULE` (granule/sum
  mismatch), plus the reused container names `E_OGG_BAD_CRC`,
  `E_OGG_BAD_CAPTURE`, `E_OGG_BAD_VERSION`, `E_OGG_BAD_SERIAL`,
  `E_OGG_TRUNCATED`, `E_OGG_BAD_CONTINUATION`, `E_OGG_PACKET_CAP`. The forge
  missing-file code is `E_OPUS_BAD_FILE`.
- **Packet TOC scan** (every packet after the two headers): config = `toc >> 3`
  (0..31), stereo flag = bit 2, frame-count code = bits 0..1. Frame duration
  at 48 kHz: configs 0..11 SILK-only = 10/20/40/60 ms by `config % 4` (480,
  960, 1920, 2880 samples); configs 12..15 Hybrid = 10/20 ms (480, 960);
  configs 16..31 CELT = 2.5/5/10/20 ms by `config % 4` (120, 240, 480, 960).
  Frame-count law: code 0 = 1 frame and at least 1 payload byte; code 1 = 2
  equal frames (payload must be even, >= 2 bytes); code 2 = 2 different
  frames (last payload byte gives one frame length, remainder the other, both
  >= 1); code 3 = second byte gives frame count 1..48, optional padding count
  and CBR/VBR flag, VBR length table bounded to the remaining bytes, CBR
  data must split evenly. Every packet must be <= 120 ms (5,760 samples at
  48 kHz). A length/frame-count mismatch returns `E_OPUS_BAD_PACKET`.
- **Granules:** the summed packet durations are compared with each audio
  page granule. Every audio page except the last must equal the summed
  duration of packets completed through that page; the last page may trim at
  most the last packet's duration (`total - granule <= last_packet_duration`)
  and must not exceed the sum. A mismatch returns `E_OPUS_BAD_GRANULE`.
- **Reported facts:** version, channels, pre-skip, input sample rate, output
  gain, mapping family, stream/coupled counts, vendor length, comment count,
  page count, audio packet count, summed 48 kHz frames, TOC config of the
  first audio packet, first audio-page granule and last audio-page granule.

### Fixture and derived error fixtures

- `tests/audio/opus_music.opus`: **7,295 B**, sha256
  `34593252d36280a0676335c6fd613f60d5882ee4922a9239b3e316beca799f24`.
  Built locally from the CC0 `tests/audio/music.wav` (48 kHz stereo PCM16,
  4,800 frames) repeated 4x with the existing user-space venv: Python
  soundfile 0.14.0 / libsndfile 1.2.2 (OGG subtype `OPUS`, libopus encoder).
  The command used (from `lila_engine/`):
  ```sh
  $HOME/venv/bin/python - <<'PY'
  import soundfile as sf, numpy as np
  data, sr = sf.read('tests/audio/music.wav', dtype='int16', always_2d=True)
  sf.write('tests/audio/opus_music.opus', np.tile(data, (4, 1)), sr, format='OGG', subtype='OPUS')
  PY
  ```
  libsndfile picks a random Ogg stream serial on each encode, so a rerun
  changes the serial/CRC bytes and sha256 while keeping the same 7,295 B size
  and audio; the committed file is pinned byte-for-byte by the gate.
  Parsed facts: version=1, channels=2, pre-skip=312, input sample rate 48000,
  output gain 0, mapping family 0, vendor_len=11, comment_count=0, pages=4,
  packets=21, total_frames_48k=19680, toc_config=31 (first audio packet),
  first_granule=12480, last_granule=19512 (19200 source frames + 312 pre-skip;
  intermediate audio page granule 12480 equals the cumulative duration there).
- Derived fixtures in `tests/audio/errors/` (all Ogg pages carry valid CRC
  except the deliberate CRC fixture): `opus_bad_magic.opus` (`OpusHeaX`),
  `opus_bad_version.opus` (version 16), `opus_bad_channels.opus` (channels 0),
  `opus_bad_mapping.opus` (mapping family 2), `opus_bad_tags.opus`
  (`OpusTagz`), `opus_truncated.opus` (12-byte OpusHead packet),
  `opus_bad_packet.opus` (audio TOC code 0 changed to code 1 on an odd
  payload), `opus_bad_granule.opus` (intermediate audio page granule +1),
  `opus_bad_crc.opus` (one page body byte flipped without recomputing CRC).

### Forge surface and bake

- `lilac forge opus --info <file.opus>` prints nine plain lines:
  `channels`, `input_sample_rate`, `pre_skip`, `packets`, `total_frames_48k`,
  `toc_config`, `mapping_family`, `first_granule`, `last_granule`. For
  `opus_music.opus`: `channels=2`, `input_sample_rate=48000`, `pre_skip=312`,
  `packets=21`, `total_frames_48k=19680`, `toc_config=31`,
  `mapping_family=0`, `first_granule=12480`, `last_granule=19512`. Bad files
  print `error[<named code>]: ...` and exit 1. The forge wrapper is
  `compiler/src/opus_format.rs`, linked to the shared Zig parser through
  `runtime/src/opus_c.zig` (static `libopus_parse.a`, built by
  `compiler/build.rs`) so forge and runtime use the same parser.
- `opus_file "file.opus"` bakes raw stream bytes into a hidden
  `__opus_dataN` GARR array with the same layout as `__ogg_dataN` (max 4
  files: cell 0 = byte length, cells 1.. = packed little-endian 4-byte
  words). The directive validates the file at build time with the parser.
  No new opcode and no wire-version change.

### Knob, size and stripping

- `OPUS` is a comptime knob in `runtime/src/engine_config.zig` and
  `scripts/engine_profiles.sh` (`opus` knob/override), default off
  (`false` / `P_opus=0`). With OPUS on, `lila_aot_bridge.zig` exports
  `lila_opus_probe`, a built-in 3-page stream that runs the real
  page/CRC/header/TOC/granule path and returns 1. With OPUS off the export is
  absent, no `E_OPUS_*` strings are in the Wasm image, and the default Wasm
  pin is unchanged.
- Wasm SIMD sizes: OPUS **off 1,081,598 B** sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda` (unchanged
  from 14c-2); OPUS **on 1,084,722 B** sha256
  `de12293031c6fb086d69ee6edcbe43f28ffa7c4d23d3f8cca7e40a268433d41c`, delta
  **+3,124 B**. Dead-feature strip: off Wasm has no `lila_opus_probe` export
  and no `E_OPUS_` error strings. Nothing in the mixer, effects, `c.mem` or
  the state hash changed; state hash stays `0x0EE8340D99DBA6FF` at tick 5 on
  Zig, C AOT, LLVM AOT and Wasm with OPUS off and on. No timings were taken
  (no run path changed).

### Gate and sabotage evidence

- `scripts/test_opus_parse.sh` (folded into `scripts/test_audio.sh`):
  PASS=74 FAIL=0. It checks knob defaults, fixture and error-fixture pins,
  native probe facts, all nine error fixtures by exact error name in both the
  probe and `forge opus --info`, missing-file `E_OPUS_BAD_FILE`, the
  `opus_file` bake cells through a runner SRAM dump, build-time rejection of
  a bad `opus_file`, three asserted anti-vacuous sabotage legs, Wasm off/on
  size/sha/export/string strip, and state hash on all four runtimes with OPUS
  off/on.
- Anti-vacuous legs (marker must be present in the patched source before the
  sabotaged probe compiles; each breaks the baseline expectation and is
  caught):
  - **skip TOC frame-length check** (drop the code-1 even-length check):
    `opus_bad_packet.opus` no longer returns `E_OPUS_BAD_PACKET` -> caught.
  - **force pre-skip to zero** (`const pre_skip: u16 = 0`): good fixture no
    longer prints `pre_skip=312` -> caught.
  - **skip CRC check** (`crc_enable = false` in `ogg.zig`) on the corrupted
    page fixture: `opus_bad_crc.opus` is accepted (rc=0) instead of
    `E_OGG_BAD_CRC` -> caught.
- Not verified: no Opus PCM decoder/playback exists in this slice; no audio
  was decoded or listened to. Wasm OPUS on carries the parser/probe only, not
  a decoder. Hardware playback was not tested (headless CPU). Opus decode,
  mixer routing and listening remain open for 14d-2.

## Slice 14d-2a — Opus entropy core

- `runtime/src/opus_range.zig` is the integer-only range decoder for Opus
  packets, matching libopus entropy decoding (`bitLogp`, `icdf`, `uint`, raw
  backward `bits`, Laplace, `tellFrac`).
- `runtime/src/opus_celt_tables.zig` holds the checked-in fixed-point CELT
  tables for 48 kHz, 21 bands: band edges/log widths/means, energy predictor
  and beta Q15, entropy model, allocation and cache tables, TF/spread/bit
  interleave tables, Q15 window/cosine tables, Q30 exp2 table and PVQ U table.
- `scripts/test_opus_celt_core.sh` (also run by `scripts/test_audio.sh`):
  PASS=6 FAIL=0. It reads `tests/audio/opus_music.opus`, extracts packet 2
  (469 B), pins its first 24 bytes, and compares the range decoder bit for
  bit against the pinned libopus trace (`tell 1 -> 14`, 12 bit results
  `111111001011`, spread `icdf=2`). Two sabotage legs (`icdf-short`,
  `bitlog-invert`) assert their markers land before compile and both fail the
  test.
- Not implemented in 14d-2a: CELT decode to PCM, SILK/hybrid
  `E_OPUS_UNSUPPORTED_MODE`, `scripts/test_opus_decode.sh`, mixer playback,
  timings and Wasm sizes (mixer routing and pins are 14d-2b).

## Slice 14d-2b — CELT decode to PCM (fixed-point)

- `runtime/src/opus_celt.zig` is the fixed-point CELT decoder: mapping family
  0, mono/stereo, configs 16..31, long/short blocks, transient TF, allocation,
  band energy/shape/PVQ, stereo merge, anti-collapse, denormalise, inverse
  MDCT (direct fixed `cosMdctQ15`, no float), window/overlap-add, postfilter
  comb, de-emphasis, pre-skip and stop trim, de-interleave. `Decoder.
  decodePacket()` writes one packet at a time into the caller's bounded `[]i16`
  clip-store slice; it keeps only overlap/postfilter/energy state and frame
  scratch, never whole-stream PCM.
- Configs 0..15 (SILK-only/hybrid) are refused with `error.UnsupportedMode`;
  `errorMessage` formats `E_OPUS_UNSUPPORTED_MODE(config=N)`. Real
  libopus-encoded fixtures cover all 16 configs:
  `tests/audio/errors/opus_silk_c00.opus` .. `opus_silk_c15.opus`.
- New `runtime/src/opus_decode_probe.zig` decodes Ogg Opus to raw s16le PCM
  through a 131,072-i16 bounded store. Reference PCM from Python soundfile
  0.14.0 / libsndfile 1.2.2 decoding `tests/audio/opus_music.opus` (19,200
  stereo frames, 48 kHz, 21 packets) is checked in as
  `tests/audio/opus_music_ref.pcm` (sha256 `31f18388...`). The soundfile
  reference already applies the same 312-sample pre-skip and 19512 granule
  end trim; output gain is 0; no gain/pre-skip tuning was applied.
- Exact comparison numbers (fixed-point residual only):
  - stereo `opus_music.opus`: frames **19200**, max abs diff **5**, RMS diff
    **1.374583**, correlation **0.999999989449**, first samples
    `[-107,-107,506,506]` vs ref `[-108,-108,504,504]`.
  - mono `tests/audio/opus_mono.opus` (libopus-encoded CELT 20 ms): frames
    **1608**, max abs **3**, RMS **1.303697**, corr **0.999999984583**.
  - transient stereo `tests/audio/opus_transient.opus` (low-bitrate CELT):
    frames **7368**, max abs **2**, RMS **0.444229**, corr **0.999999899807**.
- `scripts/test_opus_decode.sh` (folded into `scripts/test_audio.sh`):
  PASS=28 FAIL=0 using pure-stdlib `scripts/check_opus_decode.py`. Three
  sabotage legs patch a temp source copy, assert the marker lands before
  compile, require the sabotaged probe to run, and require the checker to
  reject its PCM: skip overlap-add tail (corr 0.9889), zero pre-skip trim
  (corr 0.6293), skip anti-collapse (transient RMS 0.9036 > 0.8 / max abs
  8 > 4). Not in this slice (14d-2c): `__opus_dataN` mixer/bus/FX wiring,
  `--audio-render`/`--audio-sink capture:<wav>`, three-runtime WAV pins,
  timings and Wasm size on/off.

## Slice 14d-2c — Opus mixer playback, WAV pins, timings, Wasm size

### Mixer wiring

- `runtime/src/opus_rt.zig` decodes an Ogg Opus stream straight into the
  bounded 131,072-i16 `MIX_CLIP_SAMPLES` store, one packet at a time, with
  no whole-stream PCM buffer. `audio_clip_load` detects baked
  `__opus_dataN` blobs (OggS plus first-packet `OpusHead`), returns **-2**
  with `E_AUDIO_CLIP_CAP` on overflow, and **-3** with the named `E_OPUS_*`
  error on decode failure (real SILK config 0 prints
  `E_OPUS_UNSUPPORTED_MODE(config=0)`). `compiler/src/codegen.rs` routes
  `audio_play` to the 14a mixer for `__opus_dataN` carts. Decoded clips use
  the same `audio_play`, four buses and 14b effects as WAV/Ogg clips.
- The Opus decode path is native-only, as with Vorbis. Wasm keeps only the
  detection branch and returns -3. New fixtures: `audio_opus_plain.lila`,
  `audio_opus_fx.lila` (low-pass/delay/soft-clip buses), `audio_opus_cap.lila`
  with `opus_cap.opus` (23,987 B sha256 `189e71a8...`, 72,000 stereo frames
  = 144,000 samples > cap), and `audio_opus_bad.lila` (real SILK config 0).

### Pinned WAVs

128x96, 60 frames = 15,360 stereo frames (61,484 B WAV):

| clip | peak | nonzero | sha256 (Zig = C AOT = LLVM AOT) |
|---|---|---|---|
| plain | 14,447 | 30,652 | `8c4ab503fbde5d5f6076c4d755b8dafafa3739e1a1ffe41c22ca12cb68127b55` |
| FX | 25,263 | 30,702 | `d0644ff0ffe2b0dc5adde8556f45b579d01a8ef668ecaad9c0b03929dd6c9797` |

No runtime differs. For both clips the `--audio-sink capture:<wav>` bytes
are identical to the offline `--audio-render` WAV bytes. Cap fixture returns
-2 `E_AUDIO_CLIP_CAP`; SILK config 0 returns -3
`E_OPUS_UNSUPPORTED_MODE(config=0)`.

### Gate and sabotage evidence

- `scripts/test_opus_decode.sh` (folded into `scripts/test_audio.sh`):
  **PASS=76 FAIL=0**. The three existing decode sabotage legs still pass.
  Two new asserted wiring legs patch a temp source copy, require the marker
  before compile/run, require the runner to finish, and require the WAV to
  leave the pinned FX hash: skip FX application
  (`2aed40cf7574a1c87a139095a3354c5875c74b7493ab85234826cf5c4fcd21d7`)
  and drop last partial block
  (`7347dafbe9d1c9b2101da5f2b3c050289869ffe1968e848b20585b97e3e93e1d`).

### Size, stripping, timings and state hash

- Wasm with AUDIO/AUDIO_FX: OPUS off **1,085,212 B**, on **1,088,690 B**,
  delta **+3,478 B**. Wasm on exports only `lila_opus_probe` (parse probe
  returns 1), has no `opus_decode` export and no CELT decoder error strings;
  Wasm off has no `E_OPUS_*` strings or probe export. Default pins unchanged:
  OPUS off 1,081,598 B `32a23fd8...`, on parser-only 1,084,722 B
  `de122930...`. Native OPUS-off runner object checked with `strings` and
  `nm -a`: no `E_OPUS_*` strings, no `lila_opus_probe`, no `opus_celt` or
  `opus_rt` symbols.
- Timings `audio_opus_fx.lila`, 128x96, 60 frames, 7 alternating runs,
  `turbo total` ms: OPUS off median **1.943** (min 1.912, max 2.124, spread
  0.212; samples `[1.932,2.124,1.943,1.916,1.960,1.912,2.016]`); OPUS on
  median **2.063** (min 2.022, max 3.441, spread 1.419; samples
  `[2.204,3.441,2.210,2.063,2.025,2.022,2.055]`). Delta +0.120 ms is below
  the on spread: no speedup claim.
- State hash stays `0x0EE8340D99DBA6FF` at tick 5 on Zig, C AOT, LLVM AOT
  and Wasm with OPUS off/on. No sound card here: listening was not possible.
  Slice 14 covers 14a mixer/output, 14b FX, 14c Ogg Vorbis playback/sink,
  14d Opus parse, entropy core, CELT PCM decode and mixer wiring. It   does not cover SILK/hybrid decode (configs 0..15 rejected), Opus Wasm decode,
  or hardware ALSA playback.
- Final 14d-2c gates, one at a time: compiler `cargo test --release` 449 lib
  + 195 bin pass (2 ignored); state 90/90 + 9/9; fp PASS; render strict ALL
  GREEN; full `test_audio.sh` rc=0 (D1, audio14 30/0, audio_fx 48/0, Vorbis
  25/0, Ogg playback 41/0, Opus parse 74/0, Opus celt core 6/0, Opus decode
  76/0); standalone ogg parse 58/0, ogg playback 41/0, opus parse 74/0,
  opus celt core 6/0, opus decode 76/0; six Wasm-pin scripts 51/0, 22/0,
  19/0, 26/0, 17/0, 20/0 with default Wasm pins unchanged. Existing golden
  hashes unchanged.


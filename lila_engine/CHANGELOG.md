# Changelog

All notable changes to LILA Engine are recorded here.

## [Unreleased] - 2026-12-17

### Changed

- SimArena carve complete: the v93 bump/transient scratch moved from the
  pool tail of `c.mem` to OutArena `.transients`; `code`, `extra`, `stream`,
  `spatial_grid` and `transients` are permanently outside the hashed 2 MB
  image. Carve gate covers all five with sabotage legs. Goldens re-blessed
  with zero hash change; `freeze_goldens.sh --check` verifies the manifest.

## [1.0.0] - 2026-12-15

### Added

- SimArena carve: `CODE`, `EXTRA` and `STREAM` moved to `OutArena`; only
  `SimArena[0..sim_used]` is hashed (`e718134`).
- Capsule rolling damping and wheel spin/steer visuals (`a60dc00`).
- `turbo_rush_s3` cart with textures, soft PCSS shadows, deterministic 3D
  audio and a live glyph HUD (`b7cb038`).
- Runtime test suites restored and extended (`a60dc00`, `b7cb038`).
- Release packaging: MIT licence, `.gitattributes`, this changelog and
  version 1.0.0.

### Known limits

- No `OP_EXT`: all 255 opcode bytes are used (`0x00`..`0xFE`; `0xFF` is
  `FUSE0`).
- Live ALSA playback is untested; this environment has no sound card.
- The car has no joints.

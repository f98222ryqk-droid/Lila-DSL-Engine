# Dev fast reload, live material preview, and live WGSL

Slice 5 adds a development-only fast-reload path on top of the editor shell.
Nothing in this path changes release output: no runtime/Wasm changes, no cart
format change, and the plain `lilac build` output is byte-identical to the
first artifact produced by `--dev`.

## Dev fast reload (`lilac build --dev`)

`lilac build <input> --dev -o <out.libyte> [--wgsl <file> --wgsl-live <file>
--status <status.json>]` watches the changed project's dependency set every
5 ms:

- the root `.lila` (or `.ts`/`.cs`) source and every `include` file;
- every `scene_file "..."` and `input_map "..."` file referenced by the source;
- a direct `.lilascene` input;
- a direct `.lilainput` input (validated and dumped canonically).

Only the changed cartridge is rebuilt. The output file is replaced atomically
(temp file + rename), and a failed build prints a `DEV_RELOAD ... error` line
and leaves the last good artifact untouched. On success the watcher prints
`DEV_RELOAD rev=N ok kind=... out=... bytes=... ms=...` and writes a small
JSON status file (revision, build time, artifact bytes, WGSL state, named WGSL
error, last-good WGSL hash).

The page side is `web/dev_reload.js`: it polls the status JSON, fetches the new
artifact only when the revision changes, and calls the editor host's
`reloadArtifact()` / `lila_hot_swap` bridge. The existing engine hot-swap
preserves the current frame counter, camera, entities, globals, and pools when
the schema matches, so the viewport continues without a full rebuild. In the
editor page this polling is opt-in with `?dev` (`window.__lilaDev`).

### Measured reload time

The gate script `scripts/test_dev_reload.sh` starts a real `lilac build --dev`
watcher and measures, in Node, from the file-change write to the moment the
new artifact has been applied through `lila_hot_swap` in the editor host. It
runs 7 single-file `.lila` edits per run, reports every run, the median, and
the spread, and prints the machine load average and CPU count before and after.
The measurement is not tuned to a threshold; if the median is above 100 ms the
honest number is reported with what dominates it.

Across gate runs on the 4-vCPU cloud VM at low host load (loadavg around
0.01–0.09):

- median 21.9–25.8 ms over 7 runs; min 19.3–21.4 ms, max 37.0–48.6 ms, spread
  15.6–28.4 ms (the exact numbers are printed by every gate run);
- per-run shape: `lilac` compile dominates (about 13–25 ms typical, up to
  ~40 ms under brief host load), plus the watcher's 5 ms poll interval and the
  Node poll/status/hot-swap path (a few ms). The reload target (<100 ms) is met
  with margin on this machine; a loaded machine can push individual runs
  higher, and the gate prints the measured numbers rather than hiding them.

The same harness proves that changing one `.lilascene` file and one
`.lilainput` file each trigger a rebuild and hot swap, and that every `.lila`
reload preserves the current frame and camera values (read from the engine's
`c.mem` page-0 registers before and after the swap).

## Live material and parameter preview

The editor panel now has live material controls: separate red, green, blue,
roughness, and intensity sliders (plus the labelled HTML controls in
`web/editor_app.html`). They drive existing LILA UI slider controls
(`dom_ui_slider_value(4..8)`) whose state lives in the OutArena `.ui` section,
outside `c.mem`. `demo/editor_kit.lila` draws a live material preview box for
the selected node using those values on the next frame.

Because the UI state is outside the hashed simulation image, editing material
parameters re-hashes 0 bytes of gameplay state. The gate records the before
and after `lila_state_hash`, snapshots `lila_sim_used()` bytes of `c.mem`, and
asserts both the hash is unchanged and the changed-byte count is 0 while the
viewport pixels do change. No rebuild and no cart reload occur.

## Live WGSL path

`lilac wgsl <shader.wgsl> [--name NAME] [-o OUT.wgsl]` validates a WGSL file
through naga (`compiler/src/opt/wgsl.rs`) and reports the compile time. Errors
carry stable named prefixes:

- `E_WGSL_PARSE: shader <name>: WGSL parse error: ...`
- `E_WGSL_VALIDATE: shader <name>: WGSL validation error: ...`

A failed validation never overwrites `-o`. With `lilac build --dev --wgsl
<file> --wgsl-live <live>` the watcher re-runs naga on every WGSL change,
prints the `DEV_RELOAD wgsl ok ... ms=...` or `DEV_RELOAD wgsl error ...`
line, and updates the `<live>` file only on success. On a broken shader the
named error is recorded, the `<live>` file keeps the last good shader, and the
`web/dev_reload.js` host keeps its last-good WGSL hash and result. The gate
injects a broken shader, asserts the named error (`E_WGSL_PARSE`), asserts the
live file hash and last-good hash did not change, and asserts the viewport
still renders the last good non-black frame (pixel-equal to the frame captured
just before the broken shader was written).

## Release isolation

The dev path is CLI/JS-only: no new Wasm exports, no runtime code changes, and
no cart bytes are added by `--dev`. The gate checks:

- plain `lilac build` of `demo/editor_kit.lila` equals the initial artifact
  built by `--dev` byte-for-byte;
- the shared engine Wasm is unchanged from before this slice
  (`1,019,799` B, sha256 `4ca62aa7...32f43d`) and matches `runtime/wasm.wasm`;
- a no-editor tiny cart is unchanged from before this slice (`108` B, sha256
  `d15544cb...ddabbd5`);
- `web/dev_reload.js` is a separate static asset, never linked into Wasm or a
  cart, so a release game that does not use the dev path carries 0 bytes of it.

The editor cart itself grows from 8,541 B to 9,045 B because the live material
preview sliders are part of the editor app (`demo/editor_kit.lila`), not
because of the dev watcher; `scripts/test_time_travel.sh`'s editor-cart size
pin was updated accordingly (8,541 -> 9,045).

## Why soul cannot enter this path yet

Soul cannot take our generated WGSL on this path today because it has no WGSL
input front end at all: its `gfx-synth` intake accepts `.ll` files or built-in
kernel ids, and WGSL is only used as a `--host` name for validation, not as a
source language, so wiring our generated shaders into soul first needs a real
WGSL front end that turns WGSL modules (types, bindings, entry points, control
flow, and resource layouts) into soul's own IR with round-trip and semantic
tests; separately, the LILA pair (`renderTileVecCore` and `shadeHit`) currently
lifts as `.ll` but soul reports "no collapse candidate — the incumbent stands"
because it lacks a Tier-1 collapse family that recognizes those tile-vector
and hit-shading loop/expression shapes and proves equivalence for them, so
that family needs pattern matchers plus a verified equivalence/synthesis gate
for the exact pair. A realistic estimate for one engineer familiar with the
codebase is about 2–4 weeks for a useful WGSL front end (parsing plus IR
lowering and conformance tests against naga) and another 2–4 weeks for the
Tier-1 collapse family and its proof/test harness for the LILA pair — roughly
1–2 months total, and it is a separate project rather than a small extension
of this dev-reload slice.

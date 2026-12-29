# Mosaic mesh and terrain draw paths (Slice 11)

## Draw path A: baked triangle mesh

- Opcode `DRAWQ_TMESH` = `0xFE09` in `spec/render_spec.toml`; generated files rebuilt with `cargo build`.
- Wire version 20 (extended `0xFE` opcode space). Operand `a` = drawq slot (low 4 bits) | mesh kind (high bits).
- Stack arguments, source order: `x, y, z, mesh_slot, material, rx, ry, rz, rgba`. `x/y/z` and `mesh_slot/material` are Q24.8 fixed; `rx/ry/rz` are `ang` cells; `rgba` is `0xRRGGBBAA`.
- LILA: `drawq(#slot, mesh, mesh_slot, x, y, z, rx, ry, rz, material, rgba);`.
- Row: 64 B drawq row, kind 5 (mesh), flags `0x80`, translation `cx/cy/cz`, Euler XYZ angles `qx/qy/qz`, mesh slot `p0`, material `p1`, colour `rgba`.
- Culling: Moller-Trumbore with `det > 1e-8`; back faces rejected by index winding `(v0, v1, v2)`.
- Normals: interpolated baked `.lilamesh` vertex normals in f32, rotated by the node Euler angles, used for flat directional shading.

## Draw path B: baked heightmap terrain

- Opcode `DRAWQ_TERRAIN` = `0xFE0A` in `spec/render_spec.toml`; generated files rebuilt with `cargo build`.
- Wire version 20. Operand `a` = drawq slot | terrain kind (high bits).
- Stack arguments, source order: `x, y, z, arr, material, rx, ry, rz, rgba`. `arr` is the hidden `__terrain_data` global array id (pushed as Q24.8 fixed and divided by 256 at the bridge).
- LILA: `terrain_file "file.toml"` bakes at compile time into `arr f32[N] __terrain_data` plus `__terrain_init`; `drawq(#slot, terrain, 0, x, y, z, rx, ry, rz, material, rgba);` draws it.
- TOML source fields: `columns`, `rows`, `cell`, `origin = [x, y, z]`, `heights = [ ... ]`. `heights` are Q24.8 integer samples, row-major, `(columns + 1) * (rows + 1)` values. Zero samples are omitted from the generated init code and stay zero in the global array.
- Cap: `1..=64` cells on each axis. Test fixture uses `64 x 64` cells, `cell = 0.05`, origin `(0.5, -1.40234375, 1.5)`, 4225 samples; 4096 quads are submitted.
- Row: kind 9 (mesh slot kind), flags `0x81`, translation `cx/cy/cz`, grid array id in `p0`, material `p1`, colour `rgba`.
- Runtime draws each cell as two triangles in the same `modal_mesh.zig` nearest-hit path as the mesh row. Per-cell normals come from the height samples: `normal = normalize(-dh/dx, 1, -dh/dz)`; shading uses that analytic normal.
- Overlap rule against the analytic box ground plane: every primitive shares one nearest-`t` test. A terrain hit is accepted only when `t < best_t - 1e-4`. At equal depth (within `1e-4`), the earlier analytic row wins. Terrain is drawn after the analytic ground plane, so a coplanar terrain cell resolves to the analytic ground plane colour.
- Test proof: terrain fixture cell near probe `(73,54)` is raised by Q24.8 `80/256 = 0.3125` and shows terrain yellow; probe `(70,54)` is a zero-height cell exactly on the ground-box top plane and shows analytic ground gray `(115,115,115)`. Zig VM, C AOT and LLVM AOT PPM pixels are byte-identical; Wasm SIMD matches the state hash `0xF0A5F14033C6F791` (Zig/C/LLVM/Wasm parity).

## WGSL parity

The mesh path (slice B1) now has a WGSL twin: `runtime/src/modal_mesh_twin.wgsl`. It runs the same law as the DRAWQ_TMESH branch of `modal_mesh.zig`: `xformRot` for the vertices and the normals, the front-face Moller-Trumbore of `hitTri`, the nearest `t`, the summed and normalised vertex normals, and `shadeMesh`. Every step is mul/add/div/sqrt in the same order, so the words must agree bit for bit.

The host keeps sin/cos: `rotFromAngles` builds the six basis numbers once per row, the Zig path and the WGSL twin both take those numbers. This is the one boundary of the parity law, and it is stated here rather than hidden.

`scripts/test_B1.sh` is the gate. The Zig reference is `runtime/src/probe_mesh_twin.zig`, which calls the shipped functions (not copies). It writes 512 rays and the Zig words; `tools/modal_mesh_wgsl.mjs` runs the twin on Dawn/SwiftShader and compares every word. Measured: diff 0 of 3,584 words (512 rays x 7 words), 150 of the 512 rays hit the octahedron. Two `--sabotage` legs are caught: the WGSL shading constant (0.65 -> 0.66) and the shipped Zig shading constant (0.35 -> 0.36), each giving diff 150.

The terrain path (slice B2) has its own twin: `runtime/src/modal_mesh_terrain.wgsl`, entry `mt_main`. It runs the same law as `modal_mesh.hitTerrain`: the conservative AABB reject, then two front-face Moller-Trumbore solves per cell over the height grid, nearest `t` wins, miss is -1, all mul/add/div/sqrt in the same order. There are no sin/cos in this path, so no boundary is needed.

`scripts/test_B2.sh` is the gate. The Zig reference is `runtime/src/probe_terrain_twin.zig`, which calls the shipped `hitTerrain` on a 32 x 32 heightmap and 512 rays; `tools/terrain_twin_wgsl.mjs` runs the twin on Dawn/SwiftShader and compares every word. Measured: diff 0 of 1,024 words (512 rays x 2 words), 106 of the 512 rays hit the heightmap. Two `--sabotage` legs are caught: the WGSL cell step on z (cell -> cell + 0.001) and the shipped Zig cell step (same bump), each giving diff 68.

Still open: neither path has a `@Vector(8,f32)` SIMD kernel, so no SIMD parity is claimed. The older analytic modern renderer keeps its own WGSL parity gate (RG10).

## Caps and numbers

- Mesh snapshot cap: 192 vertices, 384 indices, 4 primitives per cart. Larger primitives load but are not cached for drawing.
- Terrain cap: 64x64 cells, 65x65 height samples. Static grid buffer holds all samples.
- Mixed scene: 128x96, 4 frames; camera `(0,0,-10)`; sphere red, box green, mesh blue, terrain yellow, ground plane gray, background `(16,18,24)`.
- Probes: sphere `(54,41)`, box `(73,41)`, mesh `(55,55)`, terrain `(73,54)`, overlap `(70,54)`, background `(2,2)`.
- Mesh triangle count submitted = 1; terrain quad count submitted = 4096; mesh pixels = 10; terrain pixels = 25; ground-plane pixels = 18; analytic pixels total = 157.
- Timing (mixed scene, 128x96, 1 frame, 7 runs wall time): median 50.49 ms, spread 21.99 ms (min 45.17, max 67.16). No speedup claim.
- Gate: `scripts/test_mosaic_mesh.sh`.

## Not built / not verified

- No WGSL twin for mesh/terrain (stated above).
- Terrain rotation angles are carried in the row but the terrain raycast uses translation only; the test uses zero rotation.

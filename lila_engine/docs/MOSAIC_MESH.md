# Mosaic mesh draw path (Slice 11)

## Draw path A: baked triangle mesh

- Opcode `DRAWQ_TMESH` = `0xFE09` (byte from `spec/render_spec.toml`; generated files rebuilt with `cargo build`).
- Wire version 20 (extended opcode prefix `0xFE`). Operand `a` = drawq slot (low 4 bits) | mesh kind (high bits).
- Stack arguments, pushed in source order: `x, y, z, mesh_slot, material, rx, ry, rz, rgba`. `x/y/z` and `mesh_slot/material` are Q24.8 fixed; `rx/ry/rz` are `ang` cells; `rgba` is `0xRRGGBBAA`.
- LILA form: `drawq(#slot, mesh, mesh_slot, x, y, z, rx, ry, rz, material, rgba);`.
- The row is a 64 B drawq row: kind 5 (mesh), flags `0x80`, translation in `cx/cy/cz`, Euler XYZ angles in `qx/qy/qz`, mesh slot in `p0`, material index in `p1`, colour in `rgba`.
- Renderer: new `runtime/src/modal_mesh.zig` nearest-hit ray path, used only when a frame contains a `DRAWQ_TMESH` row. Old frames keep the existing analytic path, so no golden render hash changes.
- Depth: mesh and analytic sphere/box share one per-pixel nearest-`t` test. Smaller `t` wins. At equal `t`, the first row in draw order wins (`t < best.t` only).
- Culling: Moller-Trumbore with `det > 1e-8`; back faces are rejected by index winding (v0,v1,v2).
- Normals: interpolated vertex normals from the baked `.lilamesh` data in f32, rotated by the node Euler angles, used for flat directional shading.
- Material: the material index is carried per primitive; the draw colour is the row `rgba` (the test passes material 0).

## Draw path B: heightmap terrain

Not built this turn. The terrain bake, quad draw and overlap/tie-break rule against the analytic ground plane are still open. `terrain_quads` reports 0.

## Caps and numbers

- Mesh snapshot cap per primitive: 192 vertices, 384 indices, 4 primitives; larger primitives are not cached for drawing (load still succeeds).
- Test scene: 128x96, 4 frames; camera at (0,0,-10); sphere red, box green, mesh blue; background rgb(16,18,24).
- Probes: sphere (54,41), box (73,41), mesh (55,55). Mesh triangle count submitted = 1; mesh pixels = 10; analytic pixels = 139.
- Gate: `scripts/test_mosaic_mesh.sh`.

## Not verified / not built

- Terrain draw path B.
- SIMD `@Vector(8,f32)` vs WGSL RG10 0-diff for the new mesh path: not built; the new path is CPU raycast only, so no new WGSL twin exists.
- Frame-time numbers are process wall time of the runner, not isolated renderer time.

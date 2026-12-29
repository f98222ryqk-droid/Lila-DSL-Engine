# COORDINATION.md — lock table

Rules are in `AGENTS.md`. One row per active slice.

Claim format (one row, same fields everywhere):

```
<slice-id> | agent/<slice-id> | <Agent-A|Agent-B|Agent-C> | IN_PROGRESS | <files/globs>
```

- Add the row on `main` before you start coding.
- Status values: `IN_PROGRESS` (coding), `REVIEW` (pull request open).
- Agent A removes the row when the slice is merged, and marks the slice `[x]` in
  `BACKLOG.md`. On the self-merge fast path, the merging agent removes its own row.
- Never edit a file claimed by another `IN_PROGRESS` or `REVIEW` row.

| Slice | Branch | Agent | Status | Locked Files |
|---|---|---|---|---|
| F6 | agent/F6 | Agent-A | REVIEW | lila_engine/compiler/src/*, lila_engine/runtime/src/*, lila_engine/spec/render_spec.toml, lila_engine/tests/dd/*, lila_engine/scripts/test_f6_dd.sh, lila_engine/WORKLOG.md |
| B2 | agent/B2 | Agent-B | IN_PROGRESS | lila_engine/runtime/src/modal_mesh.zig, lila_engine/runtime/src/modal_mesh_terrain.wgsl, lila_engine/runtime/src/probe_terrain_twin.zig, lila_engine/tools/terrain_twin_wgsl.mjs, lila_engine/scripts/test_B2.sh, lila_engine/docs/MOSAIC_MESH.md, lila_engine/WORKLOG.md |
| V1 | agent/V1 | Agent-C | IN_PROGRESS | lila_engine/scripts/test_wasm_libyte_e2e.sh, lila_engine/scripts/wasm_libyte_browser.mjs, lila_engine/scripts/preflight_playwright.sh |

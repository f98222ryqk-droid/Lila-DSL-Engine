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
| V2 | agent/V2 | Agent-C | REVIEW | lila_engine/scripts/check_casters.py, test_lsp.sh, v62_negtest.sh, preflight_harness.sh, preflight_wgsl_tools.sh, fixture_pins.py, gen_v*.py, probe_multirig_calc.py, run_gates.sh, test_v2.sh |
| B2 | agent/B2 | Agent-B | IN_PROGRESS | lila_engine/runtime/src/modal_mesh.zig, lila_engine/runtime/src/modal_mesh_terrain.wgsl, lila_engine/runtime/src/probe_terrain_twin.zig, lila_engine/tools/terrain_twin_wgsl.mjs, lila_engine/scripts/test_B2.sh, lila_engine/docs/MOSAIC_MESH.md, lila_engine/WORKLOG.md |

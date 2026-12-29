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
| C7b | agent/C7b | Agent-C | IN_PROGRESS | lila_engine/runtime/src/world_stream.zig, lila_engine/runtime/src/world_stream_fixture.zig, lila_engine/runtime/src/probe_world_stream.zig, lila_engine/runtime/src/asset.zig, lila_engine/runtime/src/engine.zig, lila_engine/scripts/test_C7b_stream_wire.sh, lila_engine/docs/WORLD_STREAM_C7B.md, lila_engine/WORKLOG.md, lila_engine/BACKLOG.md |
| D1b | agent/D1b | Agent-A | IN_PROGRESS | lila_engine/compiler/src/lsp.rs, lila_engine/scripts/test_lsp.sh, lila_engine/docs/LSP_D1B.md |
| B10 | agent/B10 | Agent-B | IN_PROGRESS | lila_engine/scripts/test_B10.sh, lila_engine/scripts/b_twins_lavapipe.mjs, lila_engine/scripts/install_lavapipe.sh, lila_engine/docs/B10_SECOND_DRIVER.md, lila_engine/runtime/src/pbr_material.wgsl, lila_engine/runtime/src/pbr_material.zig, lila_engine/WORKLOG.md, lila_engine/BACKLOG.md |

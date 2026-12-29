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
| B4 | agent/B4 | Agent-B | IN_PROGRESS | lila_engine/runtime/src/pbr_material.zig, lila_engine/runtime/src/pbr_material.wgsl, lila_engine/runtime/src/probe_pbr_twin.zig, lila_engine/tools/pbr_twin_wgsl.mjs, lila_engine/scripts/test_B4.sh, lila_engine/docs/PBR_MATERIAL.md, lila_engine/WORKLOG.md |
| F6b | agent/F6b | Agent-A | IN_PROGRESS | lila_engine/compiler/src/*, lila_engine/spec/render_spec.toml, lila_engine/tests/fixed/*, lila_engine/scripts/test_f6b_i64fixed.sh, lila_engine/WORKLOG.md |

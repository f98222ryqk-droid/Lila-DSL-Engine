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
| B7 | agent/B7 | Agent-B | IN_PROGRESS | lila_engine/runtime/src/skinning.zig, lila_engine/runtime/src/probe_skinning.zig, lila_engine/scripts/test_B7.sh, lila_engine/docs/SKINNING.md, lila_engine/WORKLOG.md |
| F6b | agent/F6b | Agent-A | IN_PROGRESS | lila_engine/compiler/src/*, lila_engine/spec/render_spec.toml, lila_engine/tests/fixed/*, lila_engine/scripts/test_f6b_i64fixed.sh, lila_engine/WORKLOG.md |

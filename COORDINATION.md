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
| C7 | agent/C7 | Agent-C | IN_PROGRESS | lila_engine/runtime/src/world_stream*.zig, lila_engine/runtime/src/probe_world_stream.zig, lila_engine/scripts/test_C7_streaming.sh, lila_engine/docs/WORLD_STREAMING_C7.md, lila_engine/demo/world_stream*, lila_engine/WORKLOG.md, lila_engine/BACKLOG.md |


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
| C8b | agent/C8b | Agent-C | IN_PROGRESS | lila_engine/runtime/src/netcode_frame.zig, lila_engine/runtime/src/netcode_transport_tcp.zig, lila_engine/runtime/src/probe_netcode_tcp.zig, lila_engine/runtime/src/probe_net_engine.zig, lila_engine/web/netcode_ws.js, lila_engine/scripts/netcode_ws_test.mjs, lila_engine/scripts/test_C8b_transport.sh, lila_engine/docs/TRANSPORT_C8B.md, lila_engine/WORKLOG.md, lila_engine/BACKLOG.md, .gitignore |


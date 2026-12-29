# COORDINATION.md — lock table

Rules are in `AGENTS.md`. One row per active slice.

Claim format (one row, same fields everywhere):

```
<slice-id> | agent/<slice-id> | <Agent-A|Agent-B|Agent-C> | IN_PROGRESS | <files/globs>
```

- Add the row on `main` before you start coding.
- Status values: `IN_PROGRESS` (coding), `REVIEW` (pull request open).
- Agent A removes the row when the slice is merged, and marks the slice `[x]` in
  `BACKLOG.md`.
- Never edit a file claimed by another `IN_PROGRESS` or `REVIEW` row.

| Slice | Branch | Agent | Status | Locked Files |
|---|---|---|---|---|
| F5c | agent/F5c | Agent-A | IN_PROGRESS | lila_engine/runtime/src/*, lila_engine/compiler/src/*, lila_engine/scripts/test_abi_v3.sh, lila_engine/tests/abi_v3/*, lila_engine/WORKLOG.md |
| A0 | agent/a0-control-plane | Agent-A | REVIEW | AGENTS.md, COORDINATION.md, BACKLOG.md, lila_engine/scripts/agent_accept.sh |

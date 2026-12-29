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
| A7 | agent/A7 | Agent-A | IN_PROGRESS | lila_engine/compiler/src/include.rs, lila_engine/compiler/src/lib.rs, lila_engine/compiler/src/codegen.rs, lila_engine/compiler/src/diag.rs, lila_engine/compiler/src/front/**, lila_engine/compiler/src/forge/mesh.rs, lila_engine/compiler/src/main.rs, lila_engine/scripts/gen_A7_fixtures.py, lila_engine/scripts/test_A7_interop.sh, lila_engine/tests/a7/**, lila_engine/docs/HOST_INTEROP_A7.md, lila_engine/docs/FRONTENDS.md, lila_engine/WORKLOG.md |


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

| A8 | agent/A8 | Agent-A | IN_PROGRESS | lila_engine/compiler/src/main.rs, lila_engine/compiler/src/lila_ssa.rs, lila_engine/compiler/src/lib.rs, lila_engine/compiler/src/front/**, lila_engine/scripts/test_A8_codegen_verifier.sh, lila_engine/scripts/gen_A8_probes.py, lila_engine/tests/a8/**, lila_engine/docs/AI_CODEGEN_GATE_A8.md, lila_engine/WORKLOG.md |

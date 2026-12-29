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
| C4 | agent/C4 | Agent-C | IN_PROGRESS | lila_engine/editors/vscode-lila/**, lila_engine/scripts/test_C4_vscode_lsp.sh, lila_engine/scripts/c4_vscode_lsp_harness.mjs, lila_engine/docs/VSCODE_LSP_C4.md, lila_engine/WORKLOG.md |


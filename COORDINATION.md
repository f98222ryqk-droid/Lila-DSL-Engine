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
| O2 | agent/O2 | Agent-A | IN_PROGRESS | lila_engine/compiler/src/main.rs, lila_engine/compiler/src/export.rs, lila_engine/compiler/src/opt/render_soul.rs, lila_engine/compiler/src/forge/mod.rs, lila_engine/templates/export/web/*, lila_engine/templates/export/linux/*, lila_engine/scripts/test_O2_export.sh, lila_engine/scripts/o2_browser.mjs, lila_engine/docs/EXPORT_PACK.md, lila_engine/WORKLOG.md |

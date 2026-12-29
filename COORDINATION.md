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
| C9 | agent/C9 | Agent-C | IN_PROGRESS | lila_engine/web/editor.html, lila_engine/scripts/test_C9_editor_ui.sh, lila_engine/scripts/c9_editor_ui.mjs, lila_engine/docs/EDITOR_UI_C9.md, lila_engine/WORKLOG.md, lila_engine/BACKLOG.md |

| B9 | agent/B9 | Agent-B | IN_PROGRESS | lila_engine/scripts/test_B1.sh, lila_engine/scripts/test_B4.sh, lila_engine/scripts/test_B9.sh, lila_engine/scripts/b_twins_browser.mjs, lila_engine/tools/pbr_twin_wgsl.mjs, lila_engine/runtime/src/probe_skinning.zig, lila_engine/docs/B9_VERIFY.md, lila_engine/docs/B8_BATTERY.md, BACKLOG.md |

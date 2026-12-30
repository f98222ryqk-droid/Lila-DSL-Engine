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
| A11 | agent/A11 | Agent-A | IN_PROGRESS | lila_engine/runtime/src/dom_js.zig, lila_engine/runtime/src/wasm_domjs.zig, lila_engine/web/js_cart.html, lila_engine/web/vercel.json, lila_engine/web/turbo_rush_html.libyte, lila_engine/web/lila_domjs_glreal.wasm, lila_engine/turbo_rush/turbo_rush_html.lila, lila_engine/turbo_rush/turbo_rush_html.libyte, lila_engine/scripts/test_a11.sh, lila_engine/scripts/a11_live_test.mjs, lila_engine/WORKLOG.md, BACKLOG.md, COORDINATION.md, .gitignore |

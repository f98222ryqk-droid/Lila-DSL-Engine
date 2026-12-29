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
| O1 | agent/O1 | Agent-A | IN_PROGRESS | lila_engine/runtime/src/wasm_domjs_aot.zig, lila_engine/runtime/src/wasm_domjs.zig, lila_engine/runtime/src/lila_aot_wasm_entry.c, lila_engine/runtime/src/lila_aot_wasm_inline.h, lila_engine/runtime/src/engine_config.zig, lila_engine/runtime/src/aot_wasm_shim/*, lila_engine/scripts/wasm_aot_build.py, lila_engine/scripts/build_web_js_wasm.sh, lila_engine/scripts/engine_profiles.sh, lila_engine/scripts/test_O1_wasm_size.sh, lila_engine/docs/WASM_SIZE.md, lila_engine/WORKLOG.md |
| B8 | agent/B8 | Agent-B | IN_PROGRESS | lila_engine/scripts/test_B8.sh, lila_engine/docs/B8_BATTERY.md, .gitignore |

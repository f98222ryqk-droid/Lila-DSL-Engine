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

| D2a | agent/D2a | Agent-A | IN_PROGRESS | lila_engine/compiler/src/front/lua.rs lila_engine/compiler/src/front/lua_lower.rs lila_engine/compiler/src/lila_ssa.rs lila_engine/compiler/src/codegen.rs lila_engine/runtime/src/lua_rt.zig lila_engine/runtime/src/vm.zig lila_engine/scripts/test_D2a_lua_strings.sh lila_engine/tests/lua/ lila_engine/docs/LUA_STRINGS.md lila_engine/WORKLOG.md lila_engine/BACKLOG.md |

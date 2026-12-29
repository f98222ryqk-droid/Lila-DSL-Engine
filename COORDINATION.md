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

| O3 | agent/O3 | Agent-C | IN_PROGRESS | lila_engine/compiler/src/main.rs, lila_engine/compiler/src/lib.rs, lila_engine/compiler/src/cache.rs, lila_engine/compiler/src/opt/audio.rs, lila_engine/compiler/src/forge/gltf.rs, lila_engine/compiler/src/gltf_format.rs, lila_engine/compiler/src/forge/mod.rs, lila_engine/compiler/src/nav_format.rs, lila_engine/compiler/src/export.rs, lila_engine/scripts/test_O3_build_cache.sh, lila_engine/scripts/gen_O3_fixtures.py, lila_engine/tests/o3/**, lila_engine/docs/BUILD_CACHE_O3.md, lila_engine/WORKLOG.md |

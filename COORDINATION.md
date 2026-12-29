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
| B3 | agent/B3 | Agent-B | IN_PROGRESS | lila_engine/runtime/src/particles.zig, lila_engine/scripts/test_B3.sh, lila_engine/tests/particles/bounce.toml, lila_engine/tests/particles/bounce.lilatile, lila_engine/tests/particles/bounce.lila, lila_engine/docs/PARTICLES.md, lila_engine/WORKLOG.md |
| F6 | agent/F6 | Agent-A | REVIEW | lila_engine/compiler/src/*, lila_engine/runtime/src/*, lila_engine/spec/render_spec.toml, lila_engine/tests/dd/*, lila_engine/scripts/test_f6_dd.sh, lila_engine/WORKLOG.md |
| V3 | agent/V3 | Agent-C | IN_PROGRESS | lila_engine/runtime/src/fpenv.zig, lila_engine/runtime/src/fp_arm64_audit.zig, lila_engine/scripts/test_v3.sh, lila_engine/scripts/preflight_qemu.sh, lila_engine/docs/ARM64_FP_AUDIT.md, .github/workflows/arm64-fp.yml |

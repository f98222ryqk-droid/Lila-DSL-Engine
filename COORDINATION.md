# COORDINATION.md — lock table

Rules are in `AGENTS.md`. One row per active slice.

Claim format (one row, same fields everywhere):

```
<slice-id> | agent/<slice-id> | <Agent-A|Agent-B|Agent-C> | IN_PROGRESS | <files/globs>
```

- Add the row on `main` before you start coding.
- Status values: `IN_PROGRESS` (coding), `REVIEW` (pull request open).
- Agent A removes the row when the slice is merged, and marks the slice `[x]` in
  `BACKLOG.md`.
- Never edit a file claimed by another `IN_PROGRESS` or `REVIEW` row.

| Slice | Branch | Agent | Status | Locked Files |
|---|---|---|---|---|
| F6 | agent/F6 | Agent-A | IN_PROGRESS | lila_engine/compiler/src/*, lila_engine/spec/render_spec.toml, lila_engine/runtime/src/*, lila_engine/tests/dd/*, lila_engine/scripts/test_f6_dd.sh, lila_engine/WORKLOG.md |
| V2 | agent/V2 | Agent-C | REVIEW | lila_engine/scripts/test_casters.sh, lila_engine/scripts/check_casters.py, lila_engine/scripts/test_lsp.sh, lila_engine/scripts/v62_negtest.sh, lila_engine/scripts/preflight_harness.sh, lila_engine/scripts/test_mosaic_hdrp.sh, lila_engine/scripts/gen_v*.py, lila_engine/scripts/*_probe.c, lila_engine/scripts/run_gates.sh, lila_engine/scripts/test_gate_runner.sh |
| B1 | agent/B1 | Agent-B | REVIEW | lila_engine/runtime/src/modal_mesh.zig, lila_engine/runtime/src/modal_mesh_twin.wgsl, lila_engine/runtime/src/probe_mesh_twin.zig, lila_engine/tools/modal_mesh_wgsl.mjs, lila_engine/scripts/test_B1.sh, lila_engine/docs/MOSAIC_MESH.md, lila_engine/WORKLOG.md, .gitignore |
| V1 | agent/V1 | Agent-C | IN_PROGRESS | lila_engine/scripts/test_wasm_libyte_e2e.sh, lila_engine/scripts/wasm_libyte_e2e.mjs, lila_engine/scripts/wasm_libyte_browser.mjs, lila_engine/scripts/preflight_playwright.sh, lila_engine/scripts/run_gates.sh |
